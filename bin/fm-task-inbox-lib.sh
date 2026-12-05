#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the doorbell notices, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the terminal carries only
# a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# typed into, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be refused by fm_task_inbox_ring's per-harness screen
# gate (pending text, a recognized modal, or an unproven screen on a Claude,
# Codex, Rovo, or agy pane) or by Claude lifecycle contention. Every refusal counts
# as an attempt. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: a busy pane waits,
# while a positively dead or missing endpoint skips delivery and the ladder and
# escalates directly. This library owns only the schedule and escalation marker.
# If attempt bookkeeping cannot be persisted while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below); the
# other helpers are dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh,
# and tests. No side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation

_FM_TASK_INBOX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# These dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$_FM_TASK_INBOX_LIB_DIR/fm-dod-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-control-lib.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    printf -- '--\n'
    printf '%s' "$text"
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body already exists - unhandled or already acknowledged in handled/ - no new
# record is written and the existing record's path is printed instead.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock want have f rec='' status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if want=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    if printf '%s' "$text" > "$want"; then
      for f in "$dir"/*.msg "$dir/handled"/*.msg; do
        if [ ! -e "$f" ]; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              [ -e "$f" ] || continue
              ;;
            *) continue ;;
          esac
        fi
        if [ "$delivery_mode" = fire-and-forget ]; then
          fm_task_inbox_is_fire_and_forget "$f" || continue
        elif fm_task_inbox_is_fire_and_forget "$f"; then
          continue
        fi
        if ! fm_task_inbox_body "$f" > "$have" 2>/dev/null; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              fm_task_inbox_body "$f" > "$have" 2>/dev/null || continue
              ;;
            *) continue ;;
          esac
        fi
        cmp -s "$want" "$have" || continue
        [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
        rec=$f
        break
      done
    else
      status=1
    fi
    rm -f "$want" "$have"
  else
    rm -f "${want:-}" 2>/dev/null || true
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record.
fm_task_inbox_body() {  # <record-path>
  local line
  [ -f "$1" ] || return 1
  while IFS= read -r line; do
    if [ "$line" = -- ]; then
      cat
      return 0
    fi
  done < "$1"
  return 1
}

_fm_task_inbox_brief_names_inbox() {  # <inbox-dir>
  local inbox=$1 task=${1##*/} data=${FM_DATA_OVERRIDE:-${FM_HOME:+$FM_HOME/data}} brief section locator
  local prefix="Firstmate steers you through durable message files in '" suffix="'." escaped_quote="'\\''"
  [ -n "$data" ] || return 1
  brief="$data/${task%.inbox}/launch-brief.md"
  if [ ! -e "$brief" ] && [ ! -L "$brief" ]; then
    brief="$data/${task%.inbox}/brief.md"
  fi
  section=$(fm_brief_heading_body "$brief" '# Firstmate instruction inbox' 2>/dev/null) || return 1
  locator=${section%%$'\n'*}
  case "$locator" in
    "$prefix"/*"$suffix") ;;
    *) return 1 ;;
  esac
  locator=${locator#"$prefix"}
  locator=${locator%"$suffix"}
  [[ ${locator//"$escaped_quote"/} != *"'"* ]] || return 1
  locator=${locator//"$escaped_quote"/"'"}
  [ -d "$locator" ] && [ "$locator" -ef "$inbox" ]
}

# The path-bearing doorbell supplies the inbox location to workers whose
# briefs omit it. agy can use a shorter line for its one-row composer when
# the brief identifies the inbox. The printable ASCII check applies to the
# embedded path so terminal control bytes cannot reach the pane through the
# notice. Both notices start with the POSIX shell no-op `: ` to protect a bare
# shell from a complete line typed after the worker exits.
FM_TASK_INBOX_AGY_DOORBELL=': Firstmate message waiting: read your inbox, act, mv to handled/.'
fm_task_inbox_doorbell_line() {  # <record-path> [harness]
  local dir=${1%/*} abs quoted
  if [ "${2:-}" = agy ] && _fm_task_inbox_brief_names_inbox "$dir"; then
    printf '%s' "$FM_TASK_INBOX_AGY_DOORBELL"
    return 0
  fi
  local LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  case "$abs" in
    *[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$abs" | sed "s/'/'\\\\''/g")
  printf ": Firstmate instruction waiting: list '%s'/*.msg and, in numeric order, read and act on each, then mv each handled file to '%s'/handled/." \
    "$quoted" "$quoted"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one guarded
# screen read (fm_backend_guarded_composer_state in bin/fm-backend.sh, which
# recognizes Codex's global-update picker before it trusts any composer
# verdict and applies the recorded harness's own placeholder rule), the literal
# doorbell text, a second guarded read, and one Enter.
# The screen gate is per harness:
#   - Every harness: the update picker gets no keystroke and no Enter, at
#     either read, and a composer proven to hold pending text gets nothing
#     typed, because our Enter could submit someone's half-typed content.
#   - A recorded task's ring takes its lifecycle lock across both reads and
#     writes, and refuses when the record no longer names the backend, target,
#     and harness the caller resolved (fm_control_with_input_lock in
#     bin/fm-control-lib.sh), so the screen gate is never chosen from a tool a
#     relaunch has replaced. For Claude's exit confirmation, see
#     docs/agent-control.md.
#   - [budget-ms] bounds a Claude ring's liveness and screen reads in total, so
#     a caller with its own acknowledgement window, such as the remote steer
#     leg, gets an answer inside it. A spent budget refuses before typing or
#     withholds the Enter after it.
#   - A pane recorded as Claude, Codex, Rovo, or agy
#     additionally needs a proven-empty composer before typing and a composer
#     proven to hold the doorbell before its Enter, rechecked briefly while
#     the typed line renders. Rovo's idle placeholder chip and agy's `>` row
#     read empty only through their harness-scoped rules (bin/fm-composer-lib.sh
#     "ROVO PLACEHOLDER CHIP" and "AGY COMPOSER"); an agy pane is also refused
#     when the doorbell would wrap its one composer row.
#   - Every other harness keeps ringing on pending-unproven and unknown
#     verdicts, because some verified harnesses' idle screens never classify
#     empty (grok 1.0.5; docs/verification), and refusing them would starve
#     steering; each tightens as a follow-up once its idle verdict is proven.
# Why: a doorbell Enter once confirmed Codex's update picker, which the plain
# composer read as unknown (or pending, with the cursor on the selection
# row), and the interrupted global install broke the shared Codex.
# Returns:
#   0 rang: typed and one Enter sent
#   1 refused before typing: the screen, the lifecycle lock, a changed record, or
#     a spent budget did not allow typing
#   2 the notice could not be built or the backend send failed
#   3 the endpoint is positively dead or missing (nothing typed; recovery owns
#     the record)
#   4 refused: the Codex global-update picker is on screen; no Enter was sent
#     (nothing was typed when the picker was seen before typing)
#   5 typed, but the screen did not allow an Enter (Claude's exit confirmation
#     appeared, a Claude, Codex, Rovo, or agy composer never proved it
#     holds the doorbell, or a Claude ring's budget ran out)
# No return value is delivery proof; the acknowledgement move is the only
# delivery signal, and every refusal leaves the durable record for the
# watcher's ladder, which counts it as an attempt and escalates a record that
# stays unread as a stuck steer (fm_task_inbox_due_action).
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label] [harness] [meta] [budget-ms]
  local harness=${5:-} deadline=''
  [ "$(fm_control_harness_family "$harness" || true)" != claude ] || harness=claude
  if [ "$harness" = claude ] && [ -n "${7:-}" ]; then
    declare -F fm_monotonic_ms >/dev/null || . "$_FM_TASK_INBOX_LIB_DIR/fm-timeout-lib.sh" || return 1
    deadline=$(fm_monotonic_ms) || return 1
    deadline=$((deadline + $7))
  fi
  fm_control_with_input_lock "${6:-}" "$1" "$2" "${5:-}" \
    _fm_task_inbox_ring "$1" "$2" "$3" "${4:-}" "$harness" "$deadline"
}

# The time one Claude read may take: the per-read deadline, capped by what is
# left of the ring's total budget when the caller set one. Fails once the
# budget is spent.
_fm_task_inbox_ring_read_ms() {  # [deadline-ms]
  local left
  if [ -z "${1:-}" ]; then
    printf '%s' "$FM_COMPOSER_CLAUDE_READ_MS"
    return 0
  fi
  left=$(fm_monotonic_ms) || return 1
  left=$(( $1 - left ))
  [ "$left" -gt 0 ] || return 1
  [ "$left" -le "$FM_COMPOSER_CLAUDE_READ_MS" ] || left=$FM_COMPOSER_CLAUDE_READ_MS
  printf '%s' "$left"
}

_fm_task_inbox_ring() {
  local backend=$1 target=$2 rec=$3 label=${4:-} harness=${5:-} deadline=${6:-}
  local line screen state i=0 strict=0 read_ms=''
  local -a probe=(fm_backend_agent_state)
  case "$harness" in claude|codex|rovo|agy) strict=1 ;; esac
  if [ "$harness" = claude ]; then
    read_ms=$(_fm_task_inbox_ring_read_ms "$deadline") || return 1
    probe=(fm_backend_run_timed "$read_ms" "${probe[@]}")
  fi
  state=$("${probe[@]}" "$backend" "$target" 2>/dev/null) || [ "$harness" != claude ] || return 1
  case "$state" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec" "$harness"); then
    return 2
  fi
  if [ "$harness" = claude ]; then
    read_ms=$(_fm_task_inbox_ring_read_ms "$deadline") || return 1
  fi
  screen=$(fm_backend_guarded_composer_state "$backend" "$target" "$label" '' "$harness" "$read_ms" automatic "$line" 2>/dev/null) \
    || screen=unknown
  case "$screen" in
    empty) ;;
    update-picker) return 4 ;;
    exit-confirm|pending) return 1 ;;
    *) [ "$strict" = 0 ] || return 1 ;;
  esac
  # Terminal input and Enter are separate steps. The lifecycle lock excludes
  # Firstmate lifecycle commands, while an external exit can still race a
  # write. The `: ` prefix protects complete lines only.
  fm_backend_send_literal "$backend" "$target" "$line" "$label" >/dev/null 2>&1 || return 2
  # Reread before Enter in case the screen changed during the literal send.
  while :; do
    sleep 0.3
    if [ "$harness" = claude ]; then
      read_ms=$(_fm_task_inbox_ring_read_ms "$deadline") || return 5
    fi
    screen=$(fm_backend_guarded_composer_state "$backend" "$target" "$label" "$line" "$harness" "$read_ms" automatic 2>/dev/null) \
      || screen=unknown
    case "$screen" in
      update-picker) return 4 ;;
      exit-confirm|timeout) return 5 ;;
      pending) break ;;
    esac
    [ "$strict" = 1 ] || break
    i=$((i + 1))
    [ "$i" -lt 5 ] || return 5
  done
  fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
  return 0
}

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local rec=$1
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || return 1
  fi
  awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$rec"
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    rm -f "$dir/.ring-state" "$dir/.escalated" 2>/dev/null || true
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    # A different oldest message: the previous ladder is stale. An absent
    # ladder is left alone so a dead-pane escalation, which never rings and so
    # never writes one, keeps its marker (the marker check below still ignores
    # a marker naming some other message).
    count=0
    last=0
    rm -f "$dir/.escalated" 2>/dev/null || true
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a refused one
# (fm_task_inbox_ring returns 1, 4, or 5) still consumes budget, so neither an
# unreadable pane, a parked update picker, an unproven Codex screen, nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}
