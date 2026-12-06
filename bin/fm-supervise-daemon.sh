#!/usr/bin/env bash
# fm-supervise-daemon.sh — presence-gated sub-supervisor (closes #27's P2).
#
# Wraps bin/fm-watch.sh: runs it as a child, classifies the wakes presented by
# the durable drain after an actionable close, acknowledges after routing, and
# either SELF-HANDLES the routine majority in bash (no firstmate turn) or
# ESCALATES a batched, distilled digest to the supervisor pane on
# captain-relevant events plus bounded declared-wait rechecks. This is the
# token-efficient replacement for the prior always-inject daemon: routine
# signal/stale/heartbeat wakes cost zero firstmate context; only done/
# needs-decision/blocked/failed/persistent-wedge/check-output events and a
# declared-wait recheck reach the LLM, and even then as one pre-read digest per
# batch window.
#
# PRESENCE-GATING (the /afk contract). The daemon is the away-mode engine: it
# injects ONLY when the durable away-mode flag state/.afk is present. Invoking
# the /afk skill sets that flag and starts this daemon; any real (unmarked)
# user message clears it and firstmate resumes full responsiveness.
# When afk is off, normal fm-watch.sh always-on triage is the active mechanism.
# Any buffered daemon escalations that remain while afk is off survive in
# state/.subsuper-escalations and are flushed on the next "while you were out"
# catch-up or when afk is re-entered.
#
# IN-BAND OPERATIONAL INPUT. bin/fm-operational-input.sh constructs every
# current daemon injection as the typed away-supervisor kind after the stable
# FM_OPERATIONAL_PREFIX. A human cannot type its leading U+2063 from a normal
# keyboard at the start of a message, and Herdr transports it as text.
# Firstmate's contract: a message that starts with the current prefix, or a
# legacy bare-marker daemon escalation, is internal (stay afk); an unmarked
# message means the captain is back (exit afk, flush catch-up, resume per-wake
# responsiveness). The prefix and busy-guard solve the same problem - the
# daemon and the human share one input channel - so they live together under
# /afk.
#
# Reliability model (see the /afk skill):
#   - While state/.afk exists, the watcher enqueues wakes to state/.wake-queue
#     before advancing its suppression markers, so they survive a restart.
#     See docs/watcher-continuity.md#recorded-endpoint-loss for stale and loss
#     row selection during recovery.
#   - Fail-safe-to-escalate: any wake the classifier cannot confidently mark
#     routine is escalated.
#   - Housekeeping rechecks ordinary stale wakes at STALE_ESCALATE_SECS and
#     uses PAUSE_RESURFACE_SECS for declared waits, whether idle or busy.
#     See docs/watcher-continuity.md#recorded-endpoint-loss for ownership and
#     the routing of endpoint losses and already-queued wedge alerts.
#     A captain-held transfer is not rechecked at all while
#     the away-posture record (state/.afk-contract) exists: nobody is there to
#     answer it, and the return brief lists it.
#     Crewmates are autonomous, so a delayed stale response does not stall a
#     healthy crewmate's own progress.
#     See docs/wedge-alarm.md for the max-defer alarm trigger and limits.
#   - Cheap heartbeat catch-all: every HEARTBEAT_SCAN_SECS the daemon greps all
#     state/*.status for a captain-relevant line the per-wake classifier might
#     have missed (e.g. a status verb outside CAPTAIN_RE) and escalates it.
#
# The robustness shell from the prior always-inject version is preserved:
# single-instance lock (portable helper, no flock dependency), crash-loop
# backoff, pane-gone guard, and a signal-trapped shutdown that preserves an
# unconfirmed digest for recovery.
#
# Usage: fm-supervise-daemon.sh
#          Long-lived background loop. Normally started by the /afk skill, which
#          sets state/.afk first. Env knobs:
#          FM_SUPERVISOR_TARGET     supervisor pane target (override; otherwise
#                                   auto-discovered per backend - $TMUX_PANE
#                                   under tmux, "<session>:<pane-id>" from
#                                   $HERDR_PANE_ID under herdr - then
#                                   firstmate:0 fallback). Accepts either a
#                                   tmux target or a herdr "<session>:<pane-id>"
#                                   target; which one it's read as is decided by
#                                   FM_SUPERVISOR_BACKEND (below), independently.
#          FM_SUPERVISOR_BACKEND    supervisor pane BACKEND (tmux|herdr;
#                                   override; otherwise auto-discovered the same
#                                   way bin/fm-backend.sh's fm_backend_detect
#                                   resolves the runtime firstmate itself is
#                                   executing inside - $TMUX_PANE selects tmux,
#                                   $HERDR_ENV=1 selects herdr - falling back to
#                                   tmux). zellij, orca, and cmux are not yet
#                                   supported as supervisor backends; the daemon
#                                   refuses loudly at startup rather than trying
#                                   tmux primitives against a non-tmux pane.
#          FM_INJECT_SKIP           |-prefixes force-self-handle bypassing
#                                   classification (default "heartbeat"); empty
#                                   disables. Use sparingly: it overrides the
#                                   captain-relevant escalation for matching
#                                   kinds.
#          FM_STALE_ESCALATE_SECS   idle seconds before a stale pane escalates
#                                   as a possible wedge (default 240)
#          FM_PAUSE_RESURFACE_SECS  seconds a declared wait stays declared,
#                                   idle or busy, before it re-surfaces as a
#                                   recheck (default 14400, four hours); an
#                                   `until` time cannot extend this bound, and a
#                                   captain-held transfer is never rechecked
#                                   while the away-posture record exists
#          FM_ESCALATE_BATCH_SECS   buffer window for batched escalation
#                                   digests; 0 = flush immediately (default 90)
#          FM_HEARTBEAT_SCAN_SECS   cadence for the catch-all status scan
#                                   (default 300)
#          FM_HOUSEKEEPING_TICK     seconds between housekeeping passes while
#                                   the watcher is mid-cycle (default 15)
#          FM_BUSY_REGEX            optional rendered busy-signature override
#                                   for delivery guards and Grok's fallback
#          FM_COMPOSER_IDLE_RE      optional shared classifier override; see
#                                   docs/configuration.md for its safety gates
#          FM_MAX_DEFER_SECS        buffer age threshold for the max-defer check
#                                   (default 300; 0 disables)
#          FM_WEDGE_ALARM_CHANNEL   override config/wedge-alarm with a single
#                                   active-alert directive for that wedge alarm
#                                   (off|auto|osascript|herdr|command:<cmd>). An
#                                   absent file/var means auto: on macOS that is
#                                   an OS-level notification. See
#                                   docs/wedge-alarm.md.
#          FM_WEDGE_ALARM_EXEC      notifier seam: when set, every notifier
#                                   channel routes through this command as
#                                   `<cmd> <channel> <summary>` instead of
#                                   invoking its real notifier; "discard" fires
#                                   nothing. Unset in production. When SOURCED the
#                                   daemon defaults this to "discard" so no test
#                                   can post a real notification (wedge_alarm_emit
#                                   and the library-mode guard at the foot).
#          FM_WEDGE_ALARM_TIMEOUT_SECS seconds allowed for each notifier before
#                                   its watchdog terminates it and continues to the
#                                   next channel (default 10; invalid/zero uses the
#                                   default).
#          FM_INJECT_CONFIRM_RETRIES Enter-retry attempts on a swallowed Enter
#                                   (default 3); the digest is typed once, only
#                                   Enter is retried. Composer-empty detection is
#                                   structural and style-aware (bin/fm-tmux-lib.sh):
#                                   it drops dim/faint ghost text and strips the
#                                   harness's box borders before deciding, so a
#                                   ghost-only or bordered-but-empty composer is
#                                   not misread as pending input.
#          FM_INJECT_CONFIRM_SLEEP  seconds between daemon submit checks
#                                   (default 0.5)
#          FM_LOG_MAX_BYTES / FM_LOG_KEEP_LINES / FM_CRASH_*  log + crash guards
#          FM_STATE_OVERRIDE        alternate state dir (testing)
#          Logs each wake to state/.supervise-daemon.log (size-capped). Single
#          instance via portable lock on state/.supervise-daemon.lock. Trapped
#          SIGTERM/SIGINT allow wake handling or an in-flight flush to finish
#          before shutdown releases the lock. See docs/herdr-backend.md
#          "Away-mode supervisor support" for final flush behavior.
#          A crashing fm-watch.sh is logged and restarted; a tight
#          crash-restart spin is detected and backed off.
set -u

FM_DAEMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_DAEMON_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# Shared tmux pane primitives for supervisor injection (busy/composer detection
# + verify-retry submit). Sourced at top level so BOTH the executed daemon and
# the unit tests (which source this file for its pure functions) get the
# corrected composer detection. Stale task rechecks use fm-backend.sh below.
# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_DAEMON_DIR/fm-tmux-lib.sh"

# shellcheck source=bin/fm-backend.sh
. "$FM_DAEMON_DIR/fm-backend.sh"

# Canonical construction and parsing for every Firstmate operational input.
# shellcheck source=bin/fm-operational-input.sh
. "$FM_DAEMON_DIR/fm-operational-input.sh"

# Shared wake classifier (last_status_line, status_is_captain_relevant,
# window_to_task, and the status-span reader). The SAME library backs the
# always-on watcher's triage, so the captain-relevant verb set and the
# classification predicates have exactly one definition.
# shellcheck source=bin/fm-classify-lib.sh
. "$FM_DAEMON_DIR/fm-classify-lib.sh"
# The away-posture record owner: while state/.afk-contract exists an item held
# for the captain is never rechecked (the watcher applies the same rule).
# shellcheck source=bin/fm-afk-contract.sh
. "$FM_DAEMON_DIR/fm-afk-contract.sh"

# Supervisor-pane discovery (FM_SUPERVISOR_TARGET_DEFAULT,
# FM_SUPERVISOR_BACKEND_DEFAULT, discover_supervisor_target,
# discover_supervisor_backend). Shared with the script-owned away launcher
# (bin/fm-afk-launch.sh) so the captain-pane resolution has exactly one owner.
# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$FM_DAEMON_DIR/fm-supervisor-target-lib.sh"

# The single owner of semantic busy state for recorded tasks
# (fm_busy_classify).
# shellcheck source=bin/fm-busy-lib.sh
. "$FM_DAEMON_DIR/fm-busy-lib.sh"
# The harness family rule that selects Claude's guarded injection.
# shellcheck source=bin/fm-control-lib.sh
. "$FM_DAEMON_DIR/fm-control-lib.sh"

# --- tunables ---------------------------------------------------------------
# Supervisor backends this daemon knows how to inject into today. zellij, orca,
# and cmux are real backends elsewhere in firstmate (bin/fm-backend.sh) but this
# daemon has no verified composer/busy primitives wired up for them yet - see
# docs/herdr-backend.md and AGENTS.md section 4's
# harness-verification discipline. Selecting one refuses loudly at startup
# instead of silently running tmux primitives against a pane that is not a tmux
# pane.
FM_SUPERVISOR_SUPPORTED_BACKENDS="tmux herdr"
INJECT_SKIP_DEFAULT="heartbeat"
STALE_ESCALATE_SECS_DEFAULT=240
ESCALATE_BATCH_SECS_DEFAULT=90
HEARTBEAT_SCAN_SECS_DEFAULT=300
HOUSEKEEPING_TICK_DEFAULT=15
# Max time a buffered escalation may sit undelivered before the daemon retries
# the normal flush path and, if that cannot confirm a submit, raises a loud wedge
# alarm. The escape hatch makes a guard false-positive visible instead of silent.
MAX_DEFER_SECS_DEFAULT=300
WEDGE_ALARM_TIMEOUT_SECS_DEFAULT=10
WEDGE_ALARM_LAST_EPOCH=0
WEDGE_ALARM_NOTIFIER_PID=
# The captain-relevant verb set and the status classifiers (last_status_line,
# status_is_captain_relevant, window_to_task, and the status-span reader) now
# live in bin/fm-classify-lib.sh, shared with the always-on watcher.
# Composer-empty detection, submit acknowledgement, and the harness-scoped
# supervisor-pane busy guard live in bin/fm-tmux-lib.sh.
# FM_BUSY_REGEX also overrides Grok's isolated task-state fallback.
INJECT_FAIL_SLEEP_DEFAULT=30
INJECT_CONFIRM_RETRIES_DEFAULT=3
INJECT_CONFIRM_SLEEP_DEFAULT=0.5
CRASH_THRESHOLD_DEFAULT=10
CRASH_WINDOW_DEFAULT=60
CRASH_BACKOFF_DEFAULT=60
CRASH_NORMAL_SLEEP_DEFAULT=5
LOG_MAX_BYTES_DEFAULT=1048576
LOG_KEEP_LINES_DEFAULT=2000

# --- presence-gating --------------------------------------------------------
# bin/fm-operational-input.sh owns the U+2063 FIRSTMATE_OP bytes and typed
# away-supervisor construction. The away-exit predicate intentionally retains
# its landed leading-U+2063 compatibility behavior.
AFK_FLAG_NAME=".afk"

# Resolve the effective state dir. FM_STATE_OVERRIDE wins (testing); otherwise
# $FM_HOME/state. Kept as a function so the pure
# classifiers can take an explicit state arg without depending on globals.
_state_root() { printf '%s' "${FM_STATE_OVERRIDE:-$FM_HOME/state}"; }

# --- portable stat (same trap as fm-watch.sh: no `stat -f || stat -c`) -------
if [ "$(uname)" = Darwin ]; then
  _stat_file_mtime() { /usr/bin/stat -f %m "$1" 2>/dev/null; }
else
  _stat_file_mtime() { stat -c %Y "$1" 2>/dev/null; }
fi
_now() { date +%s; }
_file_age() {  # seconds since mtime; very large if missing
  local f=$1 m
  m=$(_stat_file_mtime "$f") || { echo 999999; return; }
  echo $(( $(_now) - m ))
}

_hash_text() {
  if command -v md5 >/dev/null 2>&1; then printf '%s' "$1" | md5 -q
  else printf '%s' "$1" | md5sum | cut -d ' ' -f1; fi
}

# --- presence-gating helpers (PURE-ish: side-effect-free reads of state) -----
# afk_active: 0 if the durable away-mode flag exists, 1 otherwise.
afk_active() {  # <state>
  [ -e "$1/$AFK_FLAG_NAME" ]
}

# afk_enter / afk_exit: write/clear the away-mode flag. Called by the /afk
# skill (enter) and by firstmate on user return (exit). Durable: a plain file,
# so recovery (§5) re-enters afk if it is present after a restart.
afk_enter() {  # <state>
  mkdir -p "$1"
  date '+%s' > "$1/$AFK_FLAG_NAME"
}

afk_exit() {  # <state>
  rm -f "$1/$AFK_FLAG_NAME"
}

# should_exit_afk: encodes firstmate's afk-exit contract as a testable function.
#   away posture inactive   -> 1 (nothing to exit; the posture is the record
#                              bin/fm-afk-contract.sh owns, or the legacy flag)
#   message has marker      -> 1 (internal escalation; stay afk)
#   message is /afk command -> 1 (re-entering/extending afk; stay afk)
#   anything else           -> 0 (captain is back; exit afk)
# Bias toward exit: only the marker and an explicit /afk invocation keep afk
# alive. A false exit is self-correcting (the captain re-runs /afk).
should_exit_afk() {  # <state> <message-text>
  local state=$1 msg=$2
  afk_active "$state" || fm_afk_contract_present "$state" || return 1
  message_is_injection "$msg" && return 1
  case "$msg" in
    /afk*) return 1 ;;
  esac
  return 0
}

# message_is_injection: 0 if the given message text starts with the sentinel
# marker (a daemon escalation), 1 otherwise (a real user message). Firstmate's
# afk-exit contract uses this: marker present -> stay afk; absent -> captain is
# back. Bias ambiguous cases toward exit (a false exit is self-correcting).
message_is_injection() {  # <message-text>
  local msg=$1
  [ -n "$msg" ] || return 1
  case "$msg" in
    "$FM_INJECT_MARK"*) return 0 ;;
  esac
  return 1
}

# strip_injection_marker: remove a current typed away envelope, the landed
# untyped FIRSTMATE_OP prefix, or the legacy bare sentinel. Current grammar is
# delegated to its owner rather than reimplemented here.
strip_injection_marker() {  # <message-text>
  local msg=$1 body
  if fm_operational_input_body "$msg" body; then
    printf '%s' "$body"
    return
  fi
  case "$msg" in
    "$FM_OPERATIONAL_PREFIX"*) msg=${msg#"$FM_OPERATIONAL_PREFIX"} ;;
    "$FM_INJECT_MARK"*) msg=${msg#"$FM_INJECT_MARK"} ;;
  esac
  printf '%s' "$msg"
}

# Collapse all newlines to a literal " - " separator so the injected digest is
# a single line. Submission via send-keys + Enter is then unambiguous regardless
# of how the target TUI handles embedded newlines in its composer.
_collapse_newlines() {  # <text>
  local s=$1
  s=${s//$'\n'/ - }
  printf '%s' "$s"
}

# discover_supervisor_target / discover_supervisor_backend are owned by
# bin/fm-supervisor-target-lib.sh (sourced above). fm_super_main below calls
# them exactly as before; the away launcher reuses the identical resolution to
# pass the captain pane in as FM_SUPERVISOR_TARGET.

# --- classification helpers (PURE: no side effects, testable) ---------------
# last_status_line, status_is_captain_relevant, window_to_task, and the
# status-span reader come from bin/fm-classify-lib.sh (sourced above),
# the single classifier shared with bin/fm-watch.sh. The decision-string wrappers
# and dedup state below layer the daemon's escalation-digest concerns on top.
#
# Decision protocol: every classifier prints exactly one line on stdout of the
# form "<action>|<distilled>" where action is "self" or "escalate". The distilled
# field for "self" is informational (logged); for "escalate" it is the pre-read
# summary firstmate would otherwise have to re-read.

classify_signal() {  # <reason-after-colon> <state>
  local reason=$1 state=$2 f last event record rest endpoint ident rc distilled="" rel="" seen_rel="" task sig marker
  for f in $reason; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -e "$f" ] || [ -L "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    record=$(status_span_first_actionable_record "$f" \
      "$(status_seen_offset "$state" "$task")")
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      sig=$(status_observed_signature "$f")
      marker=$(_seen_status_path "$state" "$task")
      status_presentation_marker_reported_matches "$marker" "$sig" && continue
      distilled="${distilled}$(basename "$f"): unreadable status span | "
      [ -n "${FM_STATUS_SPAN_ENDPOINT_FILE:-}" ] \
        && printf 'ERROR\t%s\t%s\n' "$task" "$sig" >> "$FM_STATUS_SPAN_ENDPOINT_FILE"
      rel=1
      continue
    fi
    endpoint=${record%%$'\t'*}
    rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    [ -n "${FM_STATUS_SPAN_ENDPOINT_FILE:-}" ] \
      && printf '%s\t%s\t%s\n' "$task" "$endpoint" "$ident" >> "$FM_STATUS_SPAN_ENDPOINT_FILE"
    if [ "$rc" -eq 0 ]; then
      event=${rest#*$'\t'}
      distilled="${distilled}$(basename "$f"): ${event} | "
      rel=1
      continue
    fi
    last=$(last_status_line "$f")
    [ -n "$last" ] || continue
    distilled="${distilled}$(basename "$f"): ${last} | "
    # Nothing captain-relevant is left ahead of the recorded offset. When the log
    # nonetheless ends on a captain-relevant line, this signal is a re-notification
    # of something already escalated, not a routine one; position is the whole
    # dedupe, so no separate seen-marker comparison is needed.
    status_is_captain_relevant "$last" && seen_rel=1
  done
  # strip a trailing " | " separator so the distilled line is clean
  distilled="${distilled% | }"
  if [ -n "$rel" ]; then
    printf 'escalate|%s' "$distilled"
  elif [ -n "$seen_rel" ]; then
    # Already escalated by the per-wake path or the catch-all scan; self-handle
    # to avoid a duplicate entry in the digest.
    printf 'self|signal already escalated (catch-all scan): %s' "$distilled"
  else
    printf 'self|routine signal: %s' "$distilled"
  fi
}

# classify_stale decides the WAKE itself (one-shot per distinct hash). On a
# first sight of a non-terminal stale it returns "self" and the caller records a
# timestamp marker; persistence is escalated by housekeeping's recheck, not here.
classify_stale() {  # <window> <state> <task> <span-record> <span-status>
  local win=$1 state=$2 task=$3 record=$4 rc=$5 last event rest
  last=$(last_status_line "$state/$task.status")
  if [ "$rc" -eq 2 ]; then
    printf 'escalate|unreadable status span for %s' "$task"
    return
  fi
  if [ "$rc" -eq 0 ]; then
    rest=${record#*$'\t'}
    event=${rest#*$'\t'}
    printf 'escalate|stale + actionable status: %s' "$event"
    return
  fi
  if [ -n "$last" ] && status_is_paused_or_captain_held "$last"; then
    # A DECLARED external-wait pause or a verified captain-held transfer
    # (fm-classify-lib.sh owns which declarations qualify): an idle pane is
    # EXPECTED, so this is not a wedge. The caller records a pause marker (long
    # re-surface cadence in housekeeping) rather than a wedge stale marker. Cheap:
    # reuses the status line already read, no fm-crew-state.sh call, mirroring the
    # daemon's existing status-log classification.
    printf 'pause|paused (awaiting external), rechecked on a long cadence: %s' "$last"
    return
  fi
  if [ -n "$last" ] && status_is_captain_relevant "$last"; then
    # Independent of free-text captain-relevant matching: a nonterminal progress
    # verb (working:) must never take the terminal stale path. Seen-status dedupe
    # must not permanently suppress or clear possible-wedge aging merely because
    # prose once looked captain-relevant. Real terminal verbs and legacy free-text
    # captain lines without those verbs keep the terminal escalate/dedupe path.
    if ! status_is_terminal_verb "$last"; then
      case "$(status_line_verb "$last")" in
        working|resolved|captain-held)
          printf 'self|transient stale (%s): %s' "$win" "$last"
          return
          ;;
      esac
    fi
    printf 'self|stale + terminal (already escalated by signal): %s' "$last"
    return
  fi
  # Non-terminal (or no status): defer to the persistence recheck. The caller
  # records/refreshes the stale marker so housekeeping can age it.
  printf 'self|transient stale (%s): %s' "$win" "${last:-no status}"
}

classify_check() {  # <full reason>  — check scripts print only when firstmate should wake
  printf 'escalate|%s' "$1"
}

classify_heartbeat() {
  # The wake itself is routine; the catch-all scan runs separately in
  # housekeeping on the HEARTBEAT_SCAN_SECS cadence.
  printf 'self|heartbeat (catch-all scan runs in housekeeping)'
}

# Anything unrecognized is escalated (fail-safe).
classify_unknown() {  # <reason>
  printf 'escalate|unknown wake: %s' "$1"
}

# --- stale marker + escalation buffer (stateful, but via explicit state dir) -
# Marker:   state/.subsuper-stale-<key>   contains the epoch first seen idle.
# Buffer:   state/.subsuper-escalations    one distilled line per escalation.
# Seen:     state/.subsuper-seen-status-<task>  last reported file signature and
#           classified byte offset, so failures and events do not re-fire while
#           unread bytes remain recoverable.

_stale_key() { printf '%s' "$1" | tr ':/.' '___'; }

stale_herdr_endpoint_is_present() {  # <window> <task> <meta>
  local win=$1 task=$2 meta=$3
  [ "$(FM_BACKEND_HERDR_ENDPOINT_META="$meta" \
    fm_backend_endpoint_state herdr "$win" "fm-$task" 2>/dev/null)" = present ]
}

# stale_owner_task: the task record and backend a window-keyed stale wake judges.
# A Herdr or Zellij target can stay named by several task records after pane
# reuse. Among those, the one record whose recorded terminal identity matches
# the live endpoint (the same per-record check the watcher's loss path uses)
# owns the pane. A scoped Zellij title takes precedence over a bare legacy
# label that happens to spell the same title.
stale_owner_task() {  # <window> <state>
  local win=$1 state=$2 target task backend recorded='' owner='' needs_verification=0
  local match legacy_owner='' legacy_ambiguous=0
  while IFS=$'\t' read -r target task backend; do
    [ "$target" = "$win" ] || continue
    case "$backend" in
      herdr)
        needs_verification=1
        stale_herdr_endpoint_is_present "$win" "$task" "$state/$task.meta" || continue
        [ -z "$owner" ] || return 1
        owner="$task"$'\t'"$backend"
        ;;
      zellij)
        needs_verification=1
        fm_backend_source zellij || continue
        match=$(fm_backend_zellij_endpoint_label_match "$win" "fm-$task") || continue
        case "$match" in
          scoped)
            [ -z "$owner" ] || return 1
            owner="$task"$'\t'"$backend"
            ;;
          legacy)
            [ -z "$legacy_owner" ] || legacy_ambiguous=1
            legacy_owner="$task"$'\t'"$backend"
            ;;
        esac
        ;;
      *) [ -n "$recorded" ] || recorded="$task"$'\t'"$backend" ;;
    esac
  done < <(fm_backend_recorded_local_endpoints "$state")
  if [ "$needs_verification" -eq 1 ]; then
    if [ -n "$owner" ]; then
      printf '%s' "$owner"
    elif [ -n "$legacy_owner" ] && [ "$legacy_ambiguous" -eq 0 ]; then
      printf '%s' "$legacy_owner"
    else
      return 1
    fi
  elif [ -n "$recorded" ]; then
    printf '%s' "$recorded"
  else
    case "$win" in
      *:fm-?*) printf '%s\ttmux' "${win##*:fm-}" ;;
      *) return 1 ;;
    esac
  fi
}

stale_zellij_owner_matches() {  # <window> <state> <task>
  [ "$(stale_owner_task "$1" "$2")" = "$3"$'\t'zellij ]
}

stale_marker_task() {  # <key> <state>
  local key=$1 state=$2 meta task owner=''
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    task=${meta##*/}; task=${task%.meta}
    [ "$(_stale_key "$task")" = "$key" ] || continue
    [ -z "$owner" ] || return 1
    owner=$task
  done
  printf '%s' "$owner"
}

# stale_marker_owner: "<task>\t<target>" for a task-derived marker key.
stale_marker_owner() {  # <key> <state>
  local key=$1 state=$2 task win
  task=$(stale_marker_task "$key" "$state") || return 1
  if [ -n "$task" ] && win=$(fm_backend_target_of_meta "$state/$task.meta"); then
    printf '%s\t%s' "$task" "$win"
    return
  fi
  # Legacy markers that predate metadata lookup resolve through the live tmux list.
  win=$(legacy_tmux_window_for_task "$key" "$state") || return 0
  printf '%s\t%s' "$(window_to_task "$win" "$state")" "$win"
}

stale_marker_record() {  # <task> <state> - create if absent
  local task=$1 state=$2 key marker
  key=$(_stale_key "$task")
  marker="$state/.subsuper-stale-$key"
  [ -e "$marker" ] || _now > "$marker"
}

stale_marker_remove() {  # <task> <state>
  local task=$1 state=$2 key
  key=$(_stale_key "$task")
  rm -f "$state/.subsuper-stale-$key"
}

# The pause marker uses the task-derived key and holds the epoch when the wait
# was first observed, whether its pane read idle or busy. Recording is
# create-if-absent so pane redraws cannot reset the recheck interval.
pause_marker_record() {  # <task> <state> - create if absent
  local task=$1 state=$2 key marker
  key=$(_stale_key "$task")
  marker="$state/.subsuper-paused-$key"
  [ -e "$marker" ] || _now > "$marker"
}

pause_marker_remove() {  # <task> <state>
  local task=$1 state=$2 key
  key=$(_stale_key "$task")
  rm -f "$state/.subsuper-paused-$key" "$state/.subsuper-pause-until-due-$key"
}

clear_task_pause_tracking() {  # <task> <state>
  local task=$1 state=$2 key
  key=$(_stale_key "$task")
  rm -f "$state/.subsuper-paused-$key" "$state/.subsuper-pause-until-due-$key" "$state/.subsuper-stale-$key"
}

clear_pause_tracking() {  # <window> <state> <task>
  local win=$1 state=$2 task=$3 meta="$2/$3.meta" backend watcher_key
  clear_task_pause_tracking "$task" "$state"
  backend=$(fm_backend_of_meta "$meta")
  case "$backend" in
    herdr)
      [ "$(fm_backend_target_of_meta "$meta")" = "$win" ] || return 0
      stale_herdr_endpoint_is_present "$win" "$task" "$meta" || return 0
      ;;
    zellij)
      stale_zellij_owner_matches "$win" "$state" "$task" || return 0
      ;;
    tmux)
      case "$win" in *:fm-?*) ;; *) [ -f "$meta" ] || return 0 ;; esac
      ;;
  esac
  watcher_key=$(_stale_key "$win")
  rm -f "$state/.paused-$watcher_key" "$state/.paused-rechecked-$watcher_key" "$state/.paused-resurfaced-$watcher_key" \
    "$state/.stale-$watcher_key" "$state/.stale-since-$watcher_key" "$state/.wedge-escalations-$watcher_key" \
    "$state/.writing-since-$watcher_key" "$state/.writing-resurfaced-$watcher_key"
}

task_has_current_endpoint_loss() {  # <task> <state>
  local task=$1 state=$2 incarnation marker="$2/$1.missing-endpoint"
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -s "$marker" ] \
    && incarnation=$(fm_backend_endpoint_incarnation "$state/$task.meta") \
    && [ "$incarnation" = "$(cat "$marker" 2>/dev/null)" ]
}

reconcile_pause_tracking() {  # <window> <state> <last-status-line> <task>
  local win=$1 state=$2 last=$3 task=$4 key marker watcher_key
  key=$(_stale_key "$task")
  marker="$state/.subsuper-paused-$key"
  watcher_key=$(_stale_key "$win")
  if task_has_current_endpoint_loss "$task" "$state"; then
    case "$(fm_backend_of_meta "$state/$task.meta")" in
      herdr) clear_task_pause_tracking "$task" "$state" ;;
      *) clear_pause_tracking "$win" "$state" "$task" ;;
    esac
  elif status_is_paused_or_captain_held "$last"; then
    stale_marker_remove "$task" "$state"
    pause_marker_record "$task" "$state"
  elif [ -e "$marker" ] || [ -e "$state/.paused-$watcher_key" ]; then
    clear_pause_tracking "$win" "$state" "$task"
  fi
}

migrate_watcher_pause_markers() {  # <state>
  local state=$1 meta win task key last watcher_key
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    win=$(fm_backend_target_of_meta "$meta")
    [ -n "$win" ] || continue
    task=$(basename "$meta"); task=${task%.meta}
    key=$(_stale_key "$task")
    watcher_key=$(_stale_key "$win")
    last=$(last_status_line "$state/$task.status")
    if status_is_paused_or_captain_held "$last" || [ -e "$state/.subsuper-paused-$key" ] || [ -e "$state/.paused-$watcher_key" ]; then
      stale_marker_task "$key" "$state" >/dev/null || continue
      reconcile_pause_tracking "$win" "$state" "$last" "$task"
    fi
  done
}

sync_pause_markers_from_signal() {  # <state> <signal files>
  local state=$1 paths=$2 f last task win
  local -a files
  read -r -a files <<<"$paths"
  for f in "${files[@]}"; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -e "$f" ] || continue
    last=$(last_status_line "$f")
    task=$(basename "$f"); task=${task%.status}
    win=$(fm_backend_target_of_meta "$state/$task.meta") \
      || win=$(legacy_tmux_window_for_task "$(_stale_key "$task")" "$state") \
      || continue
    reconcile_pause_tracking "$win" "$state" "$last" "$task"
  done
}

_seen_status_path() {  # <state> <task>
  status_daemon_seen_marker_path "$1" "$2"
}

# The byte offset in <task>'s status log through which this daemon has
# successfully classified content, or 0 when it has no usable position.
# A position rather than an event line prevents both a later routine append from
# hiding earlier events and repeated event text from suppressing a new occurrence.
# An absent, malformed, identity-mismatched, or legacy marker reads 0, so the
# whole log is classified and uncertainty prefers a duplicate over event loss.
status_seen_offset() {  # <state> <task>
  status_presentation_marker_offset "$(_seen_status_path "$1" "$2")" "$1/$2.status"
}

# Commit <task>'s successfully classified endpoint, so the heartbeat catch-all
# scan does not re-read events already handled by the per-wake or scan path.
mark_status_seen() {  # <state> <task> <captured-end-offset> <captured-identity>
  status_presentation_marker_commit "$(_seen_status_path "$1" "$2")" \
    "$1/$2.status" "$3" "$4"
}

# Advance the offset for every task a per-wake classification escalated, so the
# catch-all scan does not re-escalate the same events within HEARTBEAT_SCAN_SECS.
# An ERROR row names a task whose log could not be classified and carries the
# observed file signature.
# Recording that signature bounds the report while leaving its classification
# position unchanged, so readable recovery resumes from the last proven byte.
mark_escalated_seen() {  # <state> <captured-endpoint-file>
  local state=$1 capture=$2 task endpoint ident rc=0
  [ -f "$capture" ] || return 1
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    if [ "$task" = ERROR ]; then
      status_presentation_marker_report "$(_seen_status_path "$state" "$endpoint")" "$ident" || rc=1
      continue
    fi
    mark_status_seen "$state" "$task" "$endpoint" "$ident" || rc=1
  done < "$capture"
  return "$rc"
}

# Busy and composer-empty detection form the injection boundary.
# These thin wrappers keep the daemon's call sites and unit tests stable.
#
# pane_input_pending returns 0 unless the composer is positively proven empty.
# This includes real unsubmitted text, ambiguous structure, unreadable state,
# blank or otherwise unidentified rows (the strict container-proof rule owned
# by bin/fm-composer-lib.sh), and future verdicts. The detector drops
# dim/faint ghost text and strips the harness's composer box borders, so an
# aligned ghost-only or idle bordered claude composer ("│ > … │") is correctly
# proven empty while a modal dialog or dead shell never is.
# pane_is_busy / pane_input_pending: BACKEND-AWARE (dispatch goes through
# bin/fm-backend.sh's generic per-backend primitives rather than a hand-rolled
# case statement here).
#
# This rendered reader applies only to the supervisor pane during away-mode
# injection. It never classifies a recorded worker task. The detected primary
# harness selects exactly one signature, so output from another harness cannot
# make the primary read busy.
#
fm_daemon_supervisor_present() {  # <backend> <target>
  case "$1" in
    tmux)
      fm_backend_timed_adapter=tmux fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" \
        fm_tmux_pane_binding_matches "$2" "${FM_SUPERVISOR_BINDING:-}"
      ;;
    herdr)
      [ -n "${FM_SUPERVISOR_BINDING:-}" ] || return 1
      FM_BACKEND_HERDR_SPAWN_TARGET="$2" FM_BACKEND_HERDR_SPAWN_TERMINAL="$FM_SUPERVISOR_BINDING" \
        fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" fm_backend_target_exists herdr "$2" '' explicit
      ;;
  esac
}

pane_is_busy() {  # <target> <backend> <harness>
  local target=$1 backend=$2 harness=$3 native tail40
  native=$(fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" fm_backend_busy_state "$backend" "$target") || return 2
  case "$native" in
    busy) return 0 ;;
  esac
  tail40=$(fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" fm_backend_capture "$backend" "$target" 40 '' explicit) || return 2
  [[ $tail40 = *[![:space:]]* ]] || return 2
  printf '%s' "$tail40" | grep -v '^[[:space:]]*$' | tail -12 \
    | fm_busy_lines_match "$harness"
}

# pane_input_pending dispatches through fm_backend_composer_state and treats
# every verdict except exact empty as unsafe. inject_msg reads the full verdict
# directly and applies the same positive-proof boundary.
pane_input_pending() {  # <target> [backend]
  local target=$1 backend=${2:-tmux}
  [ "$(fm_backend_composer_state "$backend" "$target" 2>/dev/null)" != empty ]
}

# stale_window_is_busy: 0 when the task is PROVABLY working through the
# semantic busy-state contract (bin/fm-busy-lib.sh), 1 when it is not, and 2
# when the endpoint could not be read at all. Only an exact busy verdict is
# working: unknown semantic state never becomes busy and never becomes a
# silent idle, so a stale pane whose state cannot be proven surfaces.
stale_window_is_busy() {  # <window> <state> <task>
  local win=$1 state=$2 task=$3 meta backend harness label tail40 verdict
  meta="$state/$task.meta"
  backend=$(fm_backend_of_meta "$meta")
  harness=$(grep '^harness=' "$meta" 2>/dev/null | cut -d= -f2- || true)
  label="fm-$task"
  local FM_BACKEND_HERDR_ENDPOINT_META="$meta"
  if [ "$backend" = zellij ]; then
    stale_zellij_owner_matches "$win" "$state" "$task" || return 2
  fi
  tail40=$(fm_backend_capture "$backend" "$win" 40 "$label" 2>/dev/null) || return 2
  verdict=$(fm_busy_classify "$backend" "$win" "$harness" "$task" "$state" "$tail40")
  [ "${verdict%% *}" = busy ]
}

escalate_private_file() {  # <path>
  (umask 077; : >> "$1") && chmod 600 "$1"
}

escalate_install_prepared() {  # <state>
  local state=$1 buf="$1/.subsuper-escalations" prepared="$1/.subsuper-escalations.prepared"
  local staged="$buf.staged" held=0
  if [ "${escalation_observed_state:-}" = "$state" ]; then
    if ! rm -f "$buf.unconfirmed" || ! mv -f "$staged" "$prepared"; then
      log "could not record the observed escalation submission; delivery remains blocked"
      return 1
    fi
    escalation_observed_state=
  elif [ -e "$staged" ]; then
    rm -f "$staged" || return 1
  fi
  [ -e "$prepared" ] || return 0
  if fm_afk_has_held_escalations "$prepared"; then
    held=1
  elif [ -s "$prepared" ]; then
    _now > "${buf}.since" || return 1
  else
    rm -f "${buf}.since" || return 1
  fi
  if ! chmod 600 "$prepared" || ! mv -f "$prepared" "$buf"; then
    log "escalation buffer replacement failed; delivery remains blocked until the prepared remainder is installed"
    return 1
  fi
  [ "$held" -eq 1 ] || rm -f "$state/.subsuper-inject-wedged" || true
}

escalate_add() {  # <state> <distilled-item> [wake-sequence]
  local state=$1 item=$2 sequence=${3:-} buf prefix=''
  buf="$state/.subsuper-escalations"
  escalate_install_prepared "$state" || return 1
  if [ -n "$sequence" ]; then
    prefix="@wake:$sequence"$'\t'
    if [ -s "$buf" ] && grep -Fxq -f - "$buf" <<< "$prefix$item"$'\n'"$FM_AFK_HELD_PREFIX$prefix$item"; then
      return 0
    fi
  fi
  [ -s "$buf" ] || _now > "${buf}.since"
  escalate_private_file "$buf" || return 1
  printf '%s%s\n' "$prefix" "$item" >> "$buf"
}

escalate_record_unconfirmed() {  # <state> <typed-digest> <buffered-items>
  local marker="$1/.subsuper-escalations.unconfirmed"
  escalate_private_file "$marker.$$" \
    && printf '%s\n' "$2" "$3" > "$marker.$$" \
    && mv -f "$marker.$$" "$marker" && return 0
  rm -f "$marker.$$"
  return 1
}

escalate_reserve_retry() {  # <typed-digest>
  escalate_record_unconfirmed "$fm_away_retry_state" "$1" "$fm_away_retry_items"
}

escalate_stage_unconfirmed() {  # <marker> <buffer> [prefix]
  awk -v prefix="${3:-}" '
    FILENAME == ARGV[1] { if (FNR > 1) sent[$0]++; next }
    sent[$0] > 0 { sent[$0]--; if (prefix != "") print prefix $0; next }
    { print }
  ' "$1" "$2"
}

# Flush the escalation buffer as ONE batched, single-line digest to the
# supervisor pane. Returns 0 for confirmed delivery or an empty buffer,
# 2 for an unconfirmed submission, or 1 to leave it buffered.
# A batch is never retired after Enter without a confirmed submit. An
# unconfirmed batch stays buffered, and the marker records the exact typed
# digest followed by the items it carried. The next flush submits only Enter
# when the composer still holds exactly that digest, and otherwise allows one
# re-delivery under the may-repeat header.
escalate_flush() {  # <state>
  local state=$1 buf queue staged items n msg rc=0 flush_in_progress=0 marker prev previous_body had_marker=0 retry_marker=/dev/null
  buf="$state/.subsuper-escalations"
  marker="${buf}.unconfirmed"
  staged="$buf.staged"
  escalate_install_prepared "$state" || return 1
  [ -s "$buf" ] || return 0
  [ ! -e "$marker" ] || had_marker=1
  if [ -s "$marker" ]; then
    IFS= read -r prev < "$marker" || return 1
    if ! escalate_private_file "$staged" || ! escalate_stage_unconfirmed "$marker" "$buf" > "$staged"; then
      rm -f "$staged"
      return 1
    fi
    flush_in_progress=1
    inject_msg "$prev" "$state" enter-only || rc=$?
    if [ "$rc" -eq 0 ]; then
      escalation_observed_state=$state
      escalate_install_prepared "$state" || rc=1
    else
      rm -f "$staged"
    fi
    flush_in_progress=0
    if [ "${shutdown_pending:-0}" -eq 1 ]; then cleanup; fi
    # 3: the composer no longer holds that digest, so re-deliver it below.
    [ "$rc" -eq 3 ] || return "$rc"
    if fm_operational_input_body "$prev" previous_body; then
      case "$previous_body" in
        "$FM_AFK_UNCONFIRMED_REPEAT_HEADER "*)
          escalate_private_file "$staged" \
            && escalate_stage_unconfirmed "$marker" "$buf" "$FM_AFK_HELD_PREFIX" > "$staged" \
            && mv -f "$staged" "$buf" && rm -f "$marker" || return 1
          had_marker=0
          ;;
      esac
    fi
    [ "$had_marker" -eq 0 ] || retry_marker=$marker
    rc=0
  fi
  queue="${FM_WAKE_QUEUE:-$state/.wake-queue}"
  [ -e "$queue" ] || queue=/dev/null
  escalate_private_file "$staged" && : > "$staged" || return 1
  if ! items=$(awk -F '\t' -v retained="$staged" -v held="$FM_AFK_HELD_PREFIX" '
    FILENAME == ARGV[2] {
      if (FNR > 1) { retry[$0]++; remaining++ }
      only_retry=1
      next
    }
    FILENAME == ARGV[1] { queued["@wake:" $2] = 1; next }
    index($0, held) == 1 { print > retained; next }
    $1 ~ /^@wake:[0-9]+$/ && $1 in queued { print > retained; next }
    only_retry && retry[$0] <= 0 { print > retained; next }
    only_retry { retry[$0]--; remaining-- }
    { print }
    END { if (remaining > 0) exit 1 }
  ' "$queue" "$retry_marker" "$buf") || [ -z "$items" ]; then
    rm -f "$staged"
    return 1
  fi
  flush_in_progress=1
  n=$(printf '%s\n' "$items" | awk 'END {print NR}')
  # Join buffered items with the literal " | " separator into one digest line.
  msg=$(fm_afk_escalation_text <<< "$items" | awk 'NR>1{printf " | "} {printf "%s",$0} END{print ""}')
  # Single-line wrapper: no embedded newlines (inject_msg also collapses as a
  # safety net, but keeping the source single-line makes the intent explicit).
  msg=$(printf 'Supervisor escalate (%s event(s)): %s (pre-read, watcher daemon-managed, re-arm not needed)' "$n" "$msg")
  if [ "$had_marker" -eq 1 ]; then
    msg="$FM_AFK_UNCONFIRMED_REPEAT_HEADER $msg"
  fi
  inject_typed_text=
  if [ "$had_marker" -eq 1 ]; then
    inject_msg "$msg" "$state" '' "$items" || rc=$?
  else
    inject_msg "$msg" "$state" || rc=$?
  fi
  case "$rc" in
    0)
      escalation_observed_state=$state
      escalate_install_prepared "$state" || rc=1 ;;
    2)
      rm -f "$staged"
      if [ "$had_marker" -eq 0 ] \
        && { [ -z "$inject_typed_text" ] || ! escalate_record_unconfirmed "$state" "$inject_typed_text" "$items"; }; then
        { escalate_private_file "$marker" && : > "$marker"; } 2>/dev/null || true
        log "could not record the unconfirmed digest; it stays buffered for re-delivery under the may-repeat header"
      fi ;;
    *) rm -f "$staged" ;;
  esac
  flush_in_progress=0
  if [ "${shutdown_pending:-0}" -eq 1 ]; then cleanup; fi
  return "$rc"
}

# --- backend-independent active wedge alert ---------------------------------
# The tmux status-line flash in inject_wedge_alarm below is a cosmetic,
# client-side OSD with no cross-backend equivalent, so a wedged non-tmux primary
# (the 2026-07-10 overnight incident: a claude-on-herdr primary) got NO active
# signal - only the passive state/.subsuper-inject-wedged marker, which nothing
# surfaces until the next fleet action (that night, 20 escalations sat buffered
# for 8.5h). These helpers add a configurable active alert that does not depend
# on any pane or its backend status-line: an OS-level macOS notification, a
# herdr notification, or a captain-supplied command (push to a phone, etc.).
# Every channel is best-effort - a missing or failing channel logs and is
# skipped, never crashing the daemon loop - and the durable marker plus the tmux
# flash stay exactly as before.
#
# Config: config/wedge-alarm (local, gitignored), one channel directive per
# non-empty, non-comment line. FM_WEDGE_ALARM_CHANNEL overrides the file with a
# single directive. Directives:
#   off              disable the active alert entirely, regardless of position
#                    (marker + flash remain)
#   auto | default   platform default: macOS -> osascript; otherwise none
#   osascript        macOS Notification Center banner (backend-independent)
#   herdr            herdr UI notification (herdr notification show)
#   command:<cmd>    run <cmd> via `sh -c`, summary on $1 and on stdin
# An absent config means auto, i.e. default-ON on macOS: the alarm's whole
# purpose is to never be silent, so the reachable OS channel fires unless the
# captain explicitly disables it.

# Print the configured channel directives, one per line. FM_WEDGE_ALARM_CHANNEL
# wins (a single directive); else each non-empty, non-comment line of
# config/wedge-alarm; else "auto".
wedge_alarm_configured_channels() {
  local cfg line found=
  if [ -n "${FM_WEDGE_ALARM_CHANNEL:-}" ]; then
    printf '%s\n' "$FM_WEDGE_ALARM_CHANNEL"
    return 0
  fi
  cfg="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/wedge-alarm"
  if [ -f "$cfg" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [ -n "$line" ] || continue
      case "$line" in '#'*) continue ;; esac
      printf '%s\n' "$line"
      found=1
    done < "$cfg"
  fi
  [ -n "$found" ] || printf 'auto\n'
}

# Resolve the platform's default OS-level channel for `auto`. macOS reaches the
# captain via an osascript Notification Center banner; other platforms have no
# built-in OS channel (the captain wires a command: directive), so this prints
# nothing and wedge_alarm_notify logs that the marker is the only signal.
wedge_alarm_platform_default() {
  case "$(uname)" in
    Darwin) command -v osascript >/dev/null 2>&1 && printf 'osascript' ;;
    *) : ;;
  esac
}

wedge_alarm_run_bounded() {
  local channel=$1 timeout monitor_was_on=0 pid start elapsed rc
  shift
  timeout=${FM_WEDGE_ALARM_TIMEOUT_SECS:-$WEDGE_ALARM_TIMEOUT_SECS_DEFAULT}
  case "$timeout" in
    ''|*[!0-9]*) timeout=$WEDGE_ALARM_TIMEOUT_SECS_DEFAULT ;;
    *) [ "$timeout" -gt 0 ] 2>/dev/null || timeout=$WEDGE_ALARM_TIMEOUT_SECS_DEFAULT ;;
  esac
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  case $- in
    *m*) ;;
    *) log "wedge alarm: ${channel} notifier skipped because its watchdog could not start"; return 125 ;;
  esac
  "$@" &
  pid=$!
  WEDGE_ALARM_NOTIFIER_PID=$pid
  start=$SECONDS
  while kill -0 "-$pid" 2>/dev/null; do
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$timeout" ]; then
      wedge_alarm_stop_active_notifier
      [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
      log "wedge alarm: ${channel} notifier timed out after ${elapsed}s (limit ${timeout}s)"
      return 124
    fi
    sleep 0.1
  done
  if wait "$pid"; then rc=0; else rc=$?; fi
  WEDGE_ALARM_NOTIFIER_PID=
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  return "$rc"
}

wedge_alarm_stop_active_notifier() {
  local pid=${WEDGE_ALARM_NOTIFIER_PID:-}
  [ -n "$pid" ] || return 0
  WEDGE_ALARM_NOTIFIER_PID=
  kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  sleep 0.2
  kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# The single execution seam for every configured notifier channel.
# FM_WEDGE_ALARM_EXEC, when set, REPLACES the real notifier: the resolved channel
# name and summary are handed to that command instead of ever invoking osascript
# or herdr or a captain-supplied command. This is the one injection point the test harness forces to a recorder
# so no test can post a real desktop notification - the library-mode guard at the
# foot of this file defaults it to "discard" whenever the daemon is SOURCED
# rather than executed, which is the only way a test reaches these functions. The
# special value "discard" fires nothing; unset means production (the executed
# daemon), so the real channels fire.
wedge_alarm_os_notifier_override() {  # <channel> <summary>
  local channel=$1 summary=$2 rc exec_override=${FM_WEDGE_ALARM_EXEC:-}
  case "$exec_override" in
    '') return 2 ;;
    discard) return 0 ;;
    *)
      wedge_alarm_run_bounded "$channel" "$exec_override" "$channel" "$summary" >/dev/null 2>&1
      rc=$?
      [ "$rc" -eq 0 ] && return 0
      log "wedge alarm: notifier override exited $rc for channel '$channel'"
      return 1 ;;
  esac
}

# Post a macOS Notification Center banner. `display notification` is OS-level,
# independent of any terminal pane or multiplexer status-line. The summary is
# passed as an argv item (never interpolated into the AppleScript source) so its
# text can never break the script. Best-effort: logs and returns 1 on failure.
wedge_alarm_via_osascript() {  # <summary>
  local summary=$1 rc
  wedge_alarm_os_notifier_override osascript "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  command -v osascript >/dev/null 2>&1 || {
    log "wedge alarm: osascript not found; cannot post a macOS notification"; return 1; }
  wedge_alarm_run_bounded osascript osascript -e 'on run argv' \
    -e 'display notification (item 1 of argv) with title "firstmate: away-mode escalations WEDGED" sound name "Basso"' \
    -e 'end run' "$summary" >/dev/null 2>&1 && return 0
  log "wedge alarm: osascript notification failed"
  return 1
}

# Post a herdr UI notification - herdr's own surface, separate from the pane and
# its status-line. Best-effort: logs and returns 1 on failure.
wedge_alarm_via_herdr() {  # <summary>
  local summary=$1 rc
  wedge_alarm_os_notifier_override herdr "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  command -v herdr >/dev/null 2>&1 || {
    log "wedge alarm: herdr not found; cannot post a herdr notification"; return 1; }
  wedge_alarm_run_bounded herdr herdr notification show "firstmate: away-mode escalations WEDGED" \
    --body "$summary" --sound request >/dev/null 2>&1 && return 0
  log "wedge alarm: herdr notification failed"
  return 1
}

# Run a captain-supplied command with the summary on $1 and on stdin, so an
# alert can reach a phone/pager (ntfy, Slack, SMS) even when the captain is away
# from the machine entirely. Best-effort: logs and returns 1 on failure.
wedge_alarm_via_command() {  # <cmd> <summary>
  local cmd=$1 summary=$2 rc
  if [ "${WEDGE_ALARM_EMIT_ACTIVE:-}" != 1 ]; then
    wedge_alarm_emit command "$summary" "$cmd"
    return $?
  fi
  [ -n "$cmd" ] || { log "wedge alarm: empty command: channel; nothing to run"; return 1; }
  wedge_alarm_run_bounded command sh -c "$cmd" fm-wedge-alarm "$summary" \
    <<< "$summary" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && return 0
  log "wedge alarm: command channel exited $rc (command redacted)"
  return 1
}

wedge_alarm_emit() {  # <channel> <summary>
  local channel=$1 summary=$2 cmd=${3:-} rc exec_override=${FM_WEDGE_ALARM_EXEC:-} WEDGE_ALARM_EMIT_ACTIVE=1
  case "$exec_override" in
    '') ;;
    discard) return 0 ;;
    *)
      wedge_alarm_run_bounded "$channel" "$exec_override" "$channel" "$summary" >/dev/null 2>&1
      rc=$?
      [ "$rc" -eq 0 ] && return 0
      log "wedge alarm: notifier override exited $rc for channel '$channel'"
      return 1 ;;
  esac
  case "$channel" in
    osascript) wedge_alarm_via_osascript "$summary" ;;
    herdr) wedge_alarm_via_herdr "$summary" ;;
    command) wedge_alarm_via_command "$cmd" "$summary" ;;
  esac
}

# Fire every configured active-alert channel, best-effort. Always returns 0: a
# channel failure can never abort inject_wedge_alarm or the daemon loop. Any
# `off` directive disables the alert, regardless of position; an unresolvable
# `auto` (no OS channel on this platform) logs that the durable marker is the
# only signal. Every notifier routes through the test-forced recorder seam.
wedge_alarm_notify() {  # <summary> <marker>
  local summary=$1 marker=$2 ch
  local -a channels=()
  while IFS= read -r ch; do
    [ -n "$ch" ] || continue
    channels+=("$ch")
  done < <(wedge_alarm_configured_channels)
  for ch in "${channels[@]}"; do
    [ "$ch" = off ] && return 0
  done
  for ch in "${channels[@]}"; do
    case "$ch" in auto|default) ch=$(wedge_alarm_platform_default) ;; esac
    case "$ch" in
      '') log "wedge alarm: no OS-level alert channel on $(uname); durable marker $marker is the only signal - set config/wedge-alarm (e.g. a command: directive)" ;;
      osascript|herdr) wedge_alarm_emit "$ch" "$summary" || true ;;
      command:*) wedge_alarm_emit command "$summary" "${ch#command:}" || true ;;
      *) log "wedge alarm: unrecognized active-alert channel directive (redacted); marker still written" ;;
    esac
  done
  return 0
}

# Keep the escalation buffer and wake queue available for recovery while
# reporting the stall through the channels in docs/wedge-alarm.md.
inject_wedge_alarm() {  # <state> <age-seconds>
  local state=$1 age=$2 marker target backend max_defer now notify=1
  marker="$state/.subsuper-inject-wedged"
  max_defer="${FM_MAX_DEFER_SECS:-$MAX_DEFER_SECS_DEFAULT}"
  # Re-alarm at most once per max-defer window so a long wedge does not spam.
  if [ "$(_file_age "$marker")" -lt "$max_defer" ]; then
    return 0
  fi
  now=$(_now)
  if [ "$WEDGE_ALARM_LAST_EPOCH" -gt 0 ] && [ $((now - WEDGE_ALARM_LAST_EPOCH)) -lt "$max_defer" ]; then
    notify=0
  else
    WEDGE_ALARM_LAST_EPOCH=$now
    log "ERROR: away-mode escalation undelivered ${age}s; check wake acknowledgement and supervisor pane readiness. Buffer + wake-queue preserved; alarm marker written."
  fi
  if escalate_private_file "$marker" 2>/dev/null; then
    {
      printf 'fm away-mode inject WEDGED: %ss undelivered as of %s\n' "$age" "$(date '+%Y-%m-%dT%H:%M:%S%z')"
      printf 'Away escalations still buffered:\n'
      fm_afk_escalation_text < "$state/.subsuper-escalations"
    } 2>/dev/null > "$marker" || true
  fi
  target="${FM_SUPERVISOR_TARGET:-$FM_SUPERVISOR_TARGET_DEFAULT}"
  backend="${FM_SUPERVISOR_BACKEND:-$FM_SUPERVISOR_BACKEND_DEFAULT}"
  # Best-effort status-line flash. tmux's display-message is a client-side OSD
  # with no herdr equivalent; the log line + durable marker above are already
  # the primary, backend-independent signal, so a non-tmux backend just skips
  # this cosmetic extra rather than attempting an unsupported call.
  if [ "$backend" = tmux ] && fm_daemon_supervisor_present "$backend" "$target"; then
    tmux display-message -t "$target" "fm: away-mode escalations WEDGED ${age}s — see $marker" 2>/dev/null || true
  fi
  # Backend-independent active alert. Unlike the tmux flash above (skipped on
  # every non-tmux backend), this can reach the captain even when every pane and
  # its backend status-line is unreadable - the gap the 2026-07-10 overnight
  # incident fell through. Configurable and best-effort; the marker above stays
  # the durable record whether or not any channel fires.
  if [ "$notify" -eq 1 ]; then
    wedge_alarm_notify "away-mode escalations WEDGED ${age}s undelivered - see $marker" "$marker"
  fi
}

_oldest_line_age() {  # <buf> -> seconds since the oldest buffered item first arrived (sidecar epoch)
  local f=$1 since
  [ -s "$f" ] || { echo 999999; return; }
  since="${f}.since"
  if [ -r "$since" ]; then
    echo $(( $(_now) - $(cat "$since" 2>/dev/null || echo 0) ))
  else
    echo 999999
  fi
}

# --- housekeeping (runs every tick while the watcher is mid-cycle) ----------
# Four cheap jobs, each guarded so an empty/quiet fleet costs near zero:
#  1) batch flush: if the escalation buffer's oldest content is older than
#     ESCALATE_BATCH_SECS (or batching is disabled), inject one digest.
#  1b) max-defer escape: if the buffer is STILL undelivered past MAX_DEFER_SECS,
#     attempt one normal delivery and raise the wedge alarm if still buffered.
#     Never silently defer forever.
#  2) stale recheck: for each pending stale marker past STALE_ESCALATE_SECS,
#     re-peek the pane; still idle -> escalate (wedge); resumed -> clear marker.
#  2b) pause re-surface: for each declared-wait marker past PAUSE_RESURFACE_SECS,
#     re-peek; gone -> clear; still declaring the wait, on an idle OR a busy pane
#     -> escalate a recheck digest naming which human the wait is on, and reset
#     the window (repeating bounded re-surface, never a wedge).
#  3) heartbeat scan: every HEARTBEAT_SCAN_SECS, grep state/*.status for a
#     captain-relevant line the per-wake classifier missed and escalate it.
housekeeping() {  # <state>
  local state=$1 now due f key task win marker age last max_defer oldest flush_rc pause_secs marker_epoch until bounded_until pause_reason owner
  local buffer="$1/.subsuper-escalations"
  now=$(_now)
  migrate_watcher_pause_markers "$state"
  escalate_install_prepared "$state" || true

  # (1) batch flush
  if [ "${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}" -le 0 ]; then
    escalate_flush "$state" || true
  else
    due=$(_oldest_line_age "$buffer")
    if [ "$due" -ge "${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}" ]; then
      escalate_flush "$state" || true
    fi
  fi

  # (1b) max-defer escape. If anything is still buffered past MAX_DEFER_SECS,
  # retry the normal delivery path. If the batch stays buffered, raise a loud
  # wedge alarm while preserving the buffer.
  max_defer=${FM_MAX_DEFER_SECS:-$MAX_DEFER_SECS_DEFAULT}
  if afk_active "$state" \
    && [ "$max_defer" -gt 0 ] && [ -s "$buffer" ] && [ ! -e "$buffer.prepared" ] \
    && [ "${escalation_observed_state:-}" != "$state" ]; then
    oldest=$(_oldest_line_age "$buffer")
    # Throttle the alarm to once per max-defer window (the wedge marker doubles
    # as the throttle). A successful flush clears the buffer; a failed one alarms
    # and waits.
    if [ "$oldest" -ge "$max_defer" ] \
       && [ "$(_file_age "$state/.subsuper-inject-wedged")" -ge "$max_defer" ]; then
      flush_rc=0
      escalate_flush "$state" || flush_rc=$?
      if [ -s "$buffer" ]; then
        age=$(_oldest_line_age "$buffer")
        if [ ! -e "$buffer.prepared" ] && [ "${escalation_observed_state:-}" != "$state" ] \
          && [ "$age" -ge "$max_defer" ]; then
          inject_wedge_alarm "$state" "$age"
        fi
      elif [ "$flush_rc" -eq 0 ]; then
        log "inject recovered: max-defer flush succeeded after ${oldest}s undelivered"
      fi
    fi
  fi

  # (2) stale persistence recheck
  for marker in "$state"/.subsuper-stale-*; do
    [ -e "$marker" ] || continue
    key="${marker##*.subsuper-stale-}"
    # The marker key names its task record, so a pane shared by several records
    # is judged by the record that owns this marker.
    owner=$(stale_marker_owner "$key" "$state") || continue
    if [ -z "$owner" ]; then
      # Window gone (task torn down): drop the marker, nothing to escalate.
      rm -f "$marker"; continue
    fi
    task=${owner%%$'\t'*}; win=${owner#*$'\t'}
    last=$(last_status_line "$state/$task.status")
    if [ -n "$last" ] && status_is_paused_or_captain_held "$last"; then
      reconcile_pause_tracking "$win" "$state" "$last" "$task"
      continue
    fi
    age=$(( now - $(cat "$marker" 2>/dev/null || echo "$now") ))
    [ "$age" -ge "${FM_STALE_ESCALATE_SECS:-$STALE_ESCALATE_SECS_DEFAULT}" ] || continue
    stale_window_is_busy "$win" "$state" "$task"
    case "$?" in
      0) rm -f "$marker" ;;
      2) rm -f "$marker" ;;
      *) if escalate_add "$state" "stale persisted ${age}s (possible wedge): $win"; then
           stale_marker_remove "$task" "$state"
         fi ;;
    esac
  done

  # (2b) pause re-surface recheck. A declared wait is waiting, not wedged (fm-classify-lib.sh's
  # status_is_paused_or_captain_held owns which declarations qualify), so it is
  # rechecked on a much longer cadence than a wedge (PAUSE_RESURFACE_SECS) and never
  # escalated as one - but it MUST re-surface, so neither a forgotten pause nor a
  # forgotten captain hold can rot invisibly. Past the window: gone -> drop; still
  # declaring the wait -> escalate a recheck digest and reset the marker so the window
  # repeats. The digest names WHICH human the wait is on, because the captain is the
  # one reading it: an external dependency for a paused: declaration, and the captain
  # themself for a verified hold transfer.
  # Pane busy state does NOT end the wait. A declared wait can legitimately hold a
  # pane busy - a worker parked on a long foreground call it keeps live for as long
  # as the wait lasts - so reading busy as "the crew resumed" retires the window of
  # exactly the declaration that needs it. The crew's own latest status line is the
  # authority for the declaration. Earlier reconciliation also drops the marker
  # when a confirmed loss still matches this recorded endpoint.
  pause_secs=${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
  for marker in "$state"/.subsuper-paused-*; do
    [ -e "$marker" ] || continue
    key="${marker##*.subsuper-paused-}"
    owner=$(stale_marker_owner "$key" "$state") || continue
    if [ -z "$owner" ]; then
      rm -f "$marker"; continue
    fi
    task=${owner%%$'\t'*}; win=${owner#*$'\t'}
    last=$(last_status_line "$state/$task.status")
    if [ -z "$last" ] || ! status_is_paused_or_captain_held "$last"; then
      reconcile_pause_tracking "$win" "$state" "$last" "$task"
      continue
    fi
    marker_epoch=$(cat "$marker" 2>/dev/null || echo "$now")
    case "$marker_epoch" in ''|*[!0-9]*) marker_epoch=$now ;; esac
    age=$(( now - marker_epoch ))
    due="$state/.subsuper-pause-until-due-$key"
    until=
    bounded_until=0
    if status_is_captain_held "$last" && fm_afk_contract_present "$state"; then
      continue
    fi
    if until=$(status_paused_until "$last"); then
      if [ "$now" -lt "$until" ] && [ "$age" -lt "$pause_secs" ]; then
        continue
      elif [ "$now" -lt "$until" ]; then
        bounded_until=1
      elif [ "$(cat "$due" 2>/dev/null || true)" = "$until" ]; then
        [ "$age" -ge "$pause_secs" ] || continue
      fi
    else
      [ "$age" -ge "$pause_secs" ] || continue
    fi
    # Endpoint-readability probe only: exit code 2 means this recheck could not
    # read the recorded task's pane. The busy/idle verdict is deliberately
    # discarded here. Do NOT reinstate a `0)` arm dropping the marker
    # on busy: migrate_watcher_pause_markers recreates it with a fresh timestamp on
    # the very next tick while the declaration still stands, so the window would
    # restart forever and the wait would never mature into its one recheck.
    stale_window_is_busy "$win" "$state" "$task"
    case "$?" in
      2) rm -f "$marker" ;;
      *)
        last=$(last_status_line "$state/$task.status")
        if [ -n "$last" ] && status_is_captain_held "$last"; then
          if escalate_add "$state" "captain-held ${age}s (awaiting the captain, answer the held decision or release the hold): $win"; then
            _now > "$marker"
          fi
        elif [ -n "$last" ] && status_is_paused "$last"; then
          if [ "$bounded_until" -eq 1 ]; then
            pause_reason="paused ${age}s (awaiting external, the declared time is beyond the recheck cadence; confirm the wait still holds): $win"
          else
            pause_reason="paused ${age}s (awaiting external, recheck whether the wait still holds): $win"
          fi
          if escalate_add "$state" "$pause_reason"; then
            _now > "$marker"
            if [ -n "$until" ] && [ "$now" -ge "$until" ]; then
              printf '%s\n' "$until" > "$due"
            fi
          fi
        else
          rm -f "$marker"
        fi
        ;;
    esac
  done

  # (3) heartbeat scan (catch-all for a captain-relevant status the per-wake
  #     classifier may have missed). Cheap: status files only, no tmux. It walks
  #     every log rather than only those whose LAST line looks captain-relevant,
  #     because the event this backstop most needs to catch is precisely one a
  #     later routine append has already moved past; fm-classify-lib.sh's span
  #     read decides relevance, and the classified-through offset is the dedup.
  if [ "$(_file_age "$state/.subsuper-last-scan")" -ge "${FM_HEARTBEAT_SCAN_SECS:-$HEARTBEAT_SCAN_SECS_DEFAULT}" ]; then
    _now > "$state/.subsuper-last-scan"
    local event record rest endpoint ident rc
    for f in "$state"/*.status; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      task=$(basename "$f"); task="${task%.status}"
      record=$(status_span_first_actionable_record "$f" \
        "$(status_seen_offset "$state" "$task")")
      rc=$?
      if [ "$rc" -eq 2 ]; then
        ident=$(status_observed_signature "$f")
        status_presentation_marker_reported_matches "$(_seen_status_path "$state" "$task")" "$ident" \
          && continue
        if escalate_add "$state" "$(basename "$f"): unreadable status span (catch-all scan)"; then
          status_presentation_marker_report "$(_seen_status_path "$state" "$task")" "$ident" || true
        fi
        continue
      fi
      [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
      endpoint=${record%%$'\t'*}
      rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
      if [ "$rc" -eq 0 ]; then
        event=${rest#*$'\t'}
        if escalate_add "$state" "$(basename "$f"): $event (catch-all scan)"; then
          mark_status_seen "$state" "$task" "$endpoint" "$ident" || true
        fi
      elif ! mark_status_seen "$state" "$task" "$endpoint" "$ident"; then
        escalate_add "$state" "$(basename "$f"): status position commit failed (catch-all scan)"
      fi
    done
  fi
}

# Find a recorded or live window target whose task id matches the marker key.
legacy_tmux_window_for_task() {  # <task-key> <state>
  local key=$1 state=$2 w t
  for w in $(tmux list-windows -a -F '#{session_name}:#{window_name}' 2>/dev/null | grep ':fm-' || true); do
    t=$(window_to_task "$w" "$state")
    [ "$(_stale_key "$t")" = "$key" ] && { printf '%s' "$w"; return 0; }
  done
  return 1
}

# --- injection --------------------------------------------------------------
fm_daemon_inject_composer() {  # <backend> <target>
  fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" fm_backend_composer_state "$1" "$2" '' explicit
}

# inject_msg: send one escalation digest to the supervisor pane.
# Returns 0 for confirmed delivery, 2 for an unconfirmed outcome after Enter,
# or 1 to defer the digest. inject_typed_text holds the exact text typed.
# With enter-only, <message> is that exact text from an earlier unconfirmed
# attempt: a Claude composer proven to hold exactly it gets Enter only, an
# empty composer returns 3 so the caller re-delivers, and anything else defers.
#
# Submit model:
#   - TYPE ONCE, then submit with Enter. Never retype the digest: a swallowed
#     Enter leaves our text in the composer, and retyping would concatenate two
#     sentinel-prefixed digests into one corrupted turn.
#   - SUBMIT ACK = the backend submit primitive reports `empty` after Enter.
#     tmux checks the busy footer in the same pane and process. Herdr checks
#     native agent-state for a turn start.
#   - COMPOSER GUARD before typing: if the cursor line already has real content
#     after dim/faint ghost text and borders are ignored (a human's half-typed
#     line, or a previous injection's unsent text), defer entirely - injecting
#     would merge with the human's text.
inject_msg() {  # <message> [state] [enter-only] [retry-items]
  local msg=$1 state target backend harness retries sleep_s verdict composer encoded submit_mode guard_error enter_only=${3:-}
  local fm_away_retry_state fm_away_retry_items=${4:-} before_literal=''
  state="${2:-$(_state_root)}"
  # (1) Presence-gate: inject ONLY when afk is active. When afk is off, the
  # daemon self-handles and stays quiet; firstmate drives the normal always-on
  # watcher triage. Escalations buffer and survive for the next catch-up flush.
  afk_active "$state" || { log "inject deferred: afk inactive"; return 1; }
  target=${FM_SUPERVISOR_TARGET:-}
  backend=${FM_SUPERVISOR_BACKEND:-}
  local FM_BACKEND_HERDR_SPAWN_TARGET='' FM_BACKEND_HERDR_SPAWN_TERMINAL='' fm_submit_tmux_pane_binding=''
  case "$backend" in
    tmux)
      [[ $target =~ ^%[0-9]+$ ]] && fm_daemon_supervisor_present tmux "$target" || return 1
      fm_submit_tmux_pane_binding=$FM_SUPERVISOR_BINDING
      ;;
    herdr)
      [ -n "${FM_SUPERVISOR_BINDING:-}" ] || return 1
      FM_BACKEND_HERDR_SPAWN_TARGET=$target
      FM_BACKEND_HERDR_SPAWN_TERMINAL=$FM_SUPERVISOR_BINDING
      ;;
    *) return 1 ;;
  esac
  if ! harness=$(fm_daemon_target_harness "$target" "$backend" 2>/dev/null) \
    || ! harness=$(fm_control_harness_family "$harness"); then
    log "inject deferred: could not identify the foreground harness in $backend pane $target; verify FM_SUPERVISOR_TARGET or return that pane to Firstmate"
    return 1
  fi
  if ! guard_error=$(fm_supervisor_away_harness_allowed "$backend" "$harness" 2>&1); then
    log "$guard_error"
    return 1
  fi
  # (2) Single-line digest: collapse any embedded newlines so submission via
  # send-keys + Enter is unambiguous regardless of how the TUI composer treats
  # them. Then use the canonical typed envelope so downstream consumers retain
  # the exact away-supervisor kind without interpreting this payload's prose.
  submit_mode=explicit
  [ "$harness" != claude ] || submit_mode=claude
  if [ -z "$enter_only" ]; then
    msg=$(_collapse_newlines "$msg")
    fm_composer_normalize_spaces_var msg
    msg=$(printf '%s' "$msg" | LC_ALL=C sed -E $'s/[\x01-\x1f\x7f]/ /g; s/[\xc2-\xf4][\x80-\xbf]+/?/g; s/[^ -~]/?/g') || return 1
    fm_operational_input_encode away-supervisor "$msg" encoded || return 1
    msg=$encoded
  elif [ "$submit_mode" != claude ]; then
    # Enter-only recovery requires the complete Claude composer frame.
    composer=$(fm_daemon_inject_composer "$backend" "$target") || composer=unknown
    if [ "$composer" = empty ]; then return 3; fi
    log "inject deferred: the unconfirmed digest may still be in the composer (state=${composer:-unknown}); submit or clear it in the pane"
    return 1
  fi
  # (3) Busy-guard: never inject into an in-use supervisor pane.
  if pane_is_busy "$target" "$backend" "$harness"; then
    log "inject deferred: supervisor pane busy (agent mid-turn)"
    return 1
  elif [ "$?" -ne 1 ]; then
    log "inject deferred: could not verify whether the supervisor pane is busy"
    return 1
  fi
  if [ -n "$enter_only" ]; then
    composer=$(fm_backend_guarded_composer_state "$backend" "$target" '' "$msg" claude '' automatic 2>/dev/null)
    case "$composer" in
      pending) ;;
      empty) return 3 ;;
      *)
        log "inject deferred: the composer does not hold exactly the unconfirmed digest (state=${composer:-unknown})"
        return 1 ;;
    esac
  fi
  # (4) Type the digest ONCE, then submit with Enter (retry Enter only, never
  # retype) via the shared submit primitive.
  # Dispatches through fm_backend_send_text_submit (bin/fm-backend.sh): for
  # backend=tmux this calls fm_backend_tmux_send_text_submit, a verbatim
  # re-export of fm_tmux_submit_core - byte-identical to calling it directly.
  retries=${FM_INJECT_CONFIRM_RETRIES:-$INJECT_CONFIRM_RETRIES_DEFAULT}
  sleep_s=${FM_INJECT_CONFIRM_SLEEP:-$INJECT_CONFIRM_SLEEP_DEFAULT}
  local fm_submit_away_harness=$harness
  inject_typed_text=$msg
  if [ -n "$fm_away_retry_items" ]; then
    fm_away_retry_state=$state
    before_literal=escalate_reserve_retry
  fi
  if [ -n "$enter_only" ]; then
    verdict=$(fm_backend_submit_pending_text "$backend" "$target" "$msg" "$retries" "$sleep_s")
  else
    verdict=$(fm_submit_before_literal="$before_literal" \
      fm_backend_send_text_submit "$backend" "$target" "$msg" "$retries" "$sleep_s" "$sleep_s" '' "$submit_mode")
  fi
  case "$verdict" in
    unconfirmed:*|pending)
      log "inject delivery unconfirmed after Enter (verdict=$verdict)"
      return 2 ;;
  esac
  case "$verdict" in
    empty) return 0 ;;
    input-refused) log "inject deferred: supervisor composer not confirmed-empty by the submit guard" ;;
    enter-withheld) log "inject deferred: Enter was withheld because the pre-submit check did not pass" ;;
    *) log "inject failed: submit unconfirmed after $retries retries (verdict=$verdict, text may be in composer)" ;;
  esac
  return 1
}

# --- INJECT_SKIP prefix match (literal prefixes, no regex) ------------------
should_force_self() {  # <reason>
  local reason=$1 skip="${FM_INJECT_SKIP:-$INJECT_SKIP_DEFAULT}" prefix
  [ -n "$skip" ] || return 1
  local -a prefixes
  IFS='|' read -ra prefixes <<<"$skip"
  for prefix in "${prefixes[@]}"; do
    [ -n "$prefix" ] || continue
    [ "$reason" != "${reason#"$prefix"}" ] && return 0
  done
  return 1
}

# A real watcher WAKE reason starts with one of these prefixes. Anything else on
# the watcher child's stdout (e.g. "watcher: already running" on a singleton-lock
# collision, reachable if the daemon was SIGKILL'd and its orphaned watcher child
# still holds the #29 singleton lock) is a STATUS line, not a wake: handling it
# as an unknown wake would flood the escalation buffer and restart the child with
# no crash backoff. The main loop treats a non-wake line as idle (log + sleep +
# continue), so a singleton collision cannot hot-loop escalations.
is_wake_reason() {  # <reason>
  local reason=$1
  case "$reason" in
    signal:*|stale:*|check:*|heartbeat|heartbeat:*) return 0 ;;
  esac
  return 1
}

# --- dispatch one wake reason to self-handle or escalate --------------------
# Side effects: logging, marker records, escalation buffer appends.
# A decision-owned queued row arrives as needs-decision:<files> rather than
# signal:<files> (bin/fm-watch.sh). Classify it as a signal so the capture file
# is populated, suppression markers commit, and the digest names the decision
# instead of "unknown wake:".
handle_wake() {  # <reason> <state> [wake-sequence]
  local reason=$1 state=$2 decision='' action distilled owner task backend last stale_detail target
  local capture="$state/.subsuper-classified-end.$$" span_record='' span_rc='' endpoint ident rest sig marker
  local kind="" arg="" classification_failed=0 span_failure_repeat=0
  : > "$capture" || return 1
  if should_force_self "$reason"; then
    log "wake force-self (FM_INJECT_SKIP): $reason"
    rm -f "$capture"
    return
  fi
  case "$reason" in
    signal:*|needs-decision:*)
              kind=signal
              case "$reason" in
                needs-decision:*) arg="${reason#needs-decision: }" ;;
                *) arg="${reason#signal: }" ;;
              esac
              decision=$(FM_STATUS_SPAN_ENDPOINT_FILE="$capture" classify_signal "$arg" "$state") ;;
    stale:\ *" ($FM_RECORDED_ENDPOINT_GONE)")
              arg=${reason#stale: }
              decision="escalate|$arg"
              arg=${arg%" ($FM_RECORDED_ENDPOINT_GONE)"}
              task=$(window_to_task "$arg" "$state")
              if task_has_current_endpoint_loss "$task" "$state" \
                && [ "$(fm_backend_target_of_meta "$state/$task.meta")" = "$arg" ]; then
                clear_task_pause_tracking "$task" "$state"
              fi ;;
    stale:\ *" ($FM_RECORDED_ENDPOINT_GONE for task "*")")
              arg=${reason#stale: }
              task=${arg##*" ($FM_RECORDED_ENDPOINT_GONE for task "}
              task=${task%)}
              # The watcher owns shared pane tracking. The named record can
              # be gone even though another worker still owns this pane.
              if task_has_current_endpoint_loss "$task" "$state"; then
                clear_task_pause_tracking "$task" "$state"
              fi
              decision="escalate|$arg" ;;
    stale:\ *" (herdr: agent blocked - waiting on human, escalated immediately, not via wedge timer)")
              decision="escalate|${reason#stale: }" ;;
    stale:*)  arg="${reason#stale: }"; stale_detail="${arg#"$arg"}"
              case "$arg" in *" ("*) stale_detail="${arg#*" ("}"; arg="${arg%% \(*}" ;; esac
              case "$stale_detail" in
                "unread firstmate instruction: "*")"|"steering-inbox ladder bookkeeping unwritable: "*")")
                  while IFS=$'\t' read -r target _ backend; do
                    [ "$target" = "$arg" ] || continue
                    case "$backend" in
                      herdr|zellij) decision="escalate|${reason#stale: }" ;;
                    esac
                    break
                  done < <(fm_backend_recorded_local_endpoints "$state")
                  ;;
              esac
              if [ -z "$decision" ]; then
                kind=stale
                owner=$(stale_owner_task "$arg" "$state") || owner=''
                task=${owner%%$'\t'*}; backend=${owner#*$'\t'}
                if [ -n "$task" ]; then
                  span_record=$(status_span_first_actionable_record "$state/$task.status" \
                    "$(status_seen_offset "$state" "$task")")
                  span_rc=$?
                  case "$span_rc" in
                    0|1)
                      if [ -n "$span_record" ]; then endpoint=${span_record%%$'\t'*}; rest=${span_record#*$'\t'}; ident=${rest%%$'\t'*}; printf '%s\t%s\t%s\n' "$task" "$endpoint" "$ident" > "$capture"; fi
                      ;;
                    *)
                      sig=$(status_observed_signature "$state/$task.status")
                      marker=$(_seen_status_path "$state" "$task")
                      if status_presentation_marker_reported_matches "$marker" "$sig"; then
                        span_failure_repeat=1
                      else
                        printf 'ERROR\t%s\t%s\n' "$task" "$sig" > "$capture"
                      fi
                      ;;
                  esac
                fi
                if [ -z "$task" ]; then
                  decision="escalate|${reason#stale: } (task owner unverified)"
                elif [ "$span_failure_repeat" -eq 1 ]; then
                  decision="self|unreadable status span already reported for $task"
                else
                  decision=$(classify_stale "$arg" "$state" "$task" "$span_record" "$span_rc")
                fi
                case "$stale_detail" in
                  idle\ *s,\ possible\ wedge,\ escalation\ *)
                    if [ -n "$task" ]; then
                      if [ "$backend" = herdr ] || [ "$backend" = zellij ] \
                        || { [ "${decision%%|*}" != pause ] \
                          && ! status_is_paused_or_captain_held "$(last_status_line "$state/$task.status")"; }; then
                        case "$decision" in
                          escalate\|*) decision="escalate|${reason#stale: }; ${decision#*|}" ;;
                          *) decision="escalate|${reason#stale: }" ;;
                        esac
                      fi
                    fi
                    ;;
                esac
              fi ;;
    check:*)  decision=$(classify_check "$reason") ;;
    heartbeat|heartbeat:*) decision=$(classify_heartbeat) ;;
    *)        decision=$(classify_unknown "$reason") ;;
  esac
  action=${decision%%|*}
  distilled=${decision#*|}
  [ "$kind" = signal ] && sync_pause_markers_from_signal "$state" "$arg"
  if [ "$kind" = stale ] && [ "$action" = escalate ] && [ -n "$task" ]; then
    last=$(last_status_line "$state/$task.status")
    reconcile_pause_tracking "$arg" "$state" "$last" "$task"
  fi
  case "$action" in
    escalate)
      log "escalate: $reason -> $distilled"
      if escalate_add "$state" "$distilled" "${3:-}"; then
        # A terminal-stale escalate must not leave a persistence marker behind, or
        # housekeeping re-escalates the same pane as a false wedge later.
        [ "$kind" = "stale" ] && [ -n "$task" ] && stale_marker_remove "$task" "$state"
        mark_escalated_seen "$state" "$capture" || classification_failed=1
      else
        classification_failed=1
      fi
      ;;
    pause)
      # Declared wait, an external-wait pause or a verified captain-held transfer:
      # record a pause marker (long re-surface cadence in housekeeping) and drop any
      # wedge stale marker, so a pane that transitioned working->declared-wait is not
      # still wedge-aged. Only stale produces this action.
      if [ "$kind" = "stale" ]; then
        last=$(last_status_line "$state/$task.status")
        reconcile_pause_tracking "$arg" "$state" "$last" "$task"
      fi
      log "self-handle (paused): $reason -> $distilled"
      ;;
    *)
      # Transient (non-terminal) stale: record/refresh the wedge marker so
      # housekeeping can age it, and drop any pause marker (a crew that left its
      # pause reverts to normal wedge aging). The persistence recheck, not this
      # wake, escalates a wedge.
      if [ "$kind" = "stale" ]; then
        last=$(last_status_line "$state/$task.status")
        # Clear wedge aging only for terminal (or legacy free-text) captain lines.
        # Nonterminal progress verbs keep possible-wedge markers even if free text
        # once looked captain-relevant or was written into a seen marker.
        _clear_wedge=0
        if [ -n "$last" ] && status_is_captain_relevant "$last"; then
          if status_is_terminal_verb "$last"; then
            _clear_wedge=1
          else
            case "$(status_line_verb "$last")" in
              working|resolved|captain-held) _clear_wedge=0 ;;
              *) _clear_wedge=1 ;;
            esac
          fi
        fi
        if [ "$_clear_wedge" = 1 ]; then
          stale_marker_remove "$task" "$state"
        else
          pause_marker_remove "$task" "$state"
          stale_marker_record "$task" "$state"
        fi
      fi
      log "self-handle: $reason -> $distilled"
      ;;
  esac
  if [ "$action" = self ] && { [ "$kind" = signal ] || [ "$kind" = stale ]; }; then
    mark_escalated_seen "$state" "$capture" || classification_failed=1
  fi
  rm -f "$capture"
  [ "$classification_failed" -eq 0 ]
}

handle_durable_wakes() {  # <watcher-reason> <state>
  local fallback_reason=$1 state=$2 out err tab epoch sequence kind key payload rest
  local handled=0 failed=0 ack_through ack_generation
  out=$(mktemp "$state/.subsuper-wake-drain.XXXXXX") || return 1
  err=$(mktemp "$state/.subsuper-wake-drain.XXXXXX") || { rm -f "$out"; return 1; }
  if ! "$FM_DAEMON_DIR/fm-wake-drain.sh" > "$out" 2> "$err"; then
    cat "$err" >&2
    rm -f "$out" "$err"
    return 1
  fi

  tab=$(printf '\t')
  while IFS="$tab" read -r epoch sequence kind key payload rest; do
    case "$epoch" in ''|*[!0-9]*) continue ;; esac
    case "$sequence" in ''|*[!0-9]*) continue ;; esac
    case "$kind" in signal|stale|check|heartbeat) ;; *) continue ;; esac
    handle_wake "$payload" "$state" "$sequence" || failed=1
    handled=$((handled + 1))
  done < "$out"
  ack_through=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err" | tail -1)
  ack_generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err" | tail -1)
  grep -v '^WAKE_ACK_REQUIRED:' "$err" >&2 || true
  rm -f "$out" "$err"
  if [ "$handled" -eq 0 ] && [ ! -s "${FM_WAKE_QUEUE:-$state/.wake-queue}" ]; then
    handle_wake "$fallback_reason" "$state" || failed=1
    if [ -z "$ack_through" ] && [ -z "$ack_generation" ]; then
      [ "$failed" -eq 0 ]
      return
    fi
  fi
  if [ "$failed" -ne 0 ]; then
    log "wake classification failed; retaining durable wakes"
    return 1
  fi
  if [ -z "$ack_through" ] || [ -z "$ack_generation" ]; then
    log "wake drain omitted its generation-bound acknowledgement; retaining durable wakes"
    return 1
  fi
  "$FM_DAEMON_DIR/fm-wake-drain.sh" --ack-through "$ack_through" \
    --recovery-generation "$ack_generation"
}

# --- log --------------------------------------------------------------------
# Uses LOG set by fm_super_main; harmless no-op-ish if unset (tests source fns
# directly and pass state explicitly, so they do not call log).
log() { [ -n "${LOG:-}" ] && printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >> "$LOG"; }

trim_log() {
  local sz tmp
  [ -n "${LOG:-}" ] || return 0
  sz=$(wc -c < "$LOG" 2>/dev/null) || return 0
  [ "$sz" -ge "${FM_LOG_MAX_BYTES:-$LOG_MAX_BYTES_DEFAULT}" ] || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-daemon-log.XXXXXX") || return 0
  tail -n "${FM_LOG_KEEP_LINES:-$LOG_KEEP_LINES_DEFAULT}" "$LOG" >"$tmp" 2>/dev/null && mv -f "$tmp" "$LOG"
}

# ============================================================================
# Everything below runs only when the script is EXECUTED, not sourced. The pure
# classifiers above are sourceable for unit tests (tests/fm-daemon.test.sh).
# ============================================================================

fm_super_main() {
  local STATE
  STATE="$(_state_root)"
  mkdir -p "$STATE"

  # Source the portable lock helpers (works on macOS where flock is absent).
  # Export FM_STATE_OVERRIDE so the lib resolves the same state dir.
  # shellcheck source=bin/fm-wake-lib.sh
  FM_STATE_OVERRIDE="$STATE" . "$FM_DAEMON_DIR/fm-wake-lib.sh"

  local WATCH="$FM_DAEMON_DIR/fm-watch.sh"
  local LOG="$STATE/.supervise-daemon.log"
  local WATCH_ERR="$STATE/.supervise-daemon.watcher.err"
  local LOCK="$STATE/.supervise-daemon.lock"
  local PIDFILE="$STATE/.supervise-daemon.pid"
  local INJECT_FAIL_SLEEP=${FM_INJECT_FAIL_SLEEP:-$INJECT_FAIL_SLEEP_DEFAULT}
  local CRASH_THRESHOLD=${FM_CRASH_THRESHOLD:-$CRASH_THRESHOLD_DEFAULT}
  local CRASH_WINDOW=${FM_CRASH_WINDOW:-$CRASH_WINDOW_DEFAULT}
  local CRASH_BACKOFF=${FM_CRASH_BACKOFF:-$CRASH_BACKOFF_DEFAULT}
  local CRASH_NORMAL_SLEEP=${FM_CRASH_NORMAL_SLEEP:-$CRASH_NORMAL_SLEEP_DEFAULT}

  [ -x "$WATCH" ] || { echo "error: watcher not found or not executable: $WATCH" >&2; exit 1; }

  # --- single instance (portable lock, no flock dependency) ------------------
  if ! fm_lock_try_acquire "$LOCK"; then
    if [ -n "${FM_LOCK_HELD_PID:-}" ]; then
      echo "error: another fm-supervise-daemon is already running (pid $FM_LOCK_HELD_PID, lock $LOCK held)" >&2
    else
      echo "error: another fm-supervise-daemon is already running (lock $LOCK held)" >&2
    fi
    exit 1
  fi
  if ! rm -f "$PIDFILE"; then
    fm_lock_release "$LOCK" 2>/dev/null || true
    exit 1
  fi
  # The recorded identity is what proves this daemon still owns supervision after
  # its watcher child exits (fm_afk_daemon_owns_supervision, read by the turn-end
  # guard). Startup continues without it - a supervising daemon must not refuse to
  # run because ps was unreadable - but say so, because the guard then keeps
  # treating away-mode turn boundaries as unsupervised.
  if ! fm_pid_identity "${BASHPID:-$$}" > "$LOCK/pid-identity" 2>/dev/null; then
    rm -f "$LOCK/pid-identity" 2>/dev/null || true
    log "warn: could not record this daemon's process identity; the turn-end guard cannot recognize away-mode supervision"
  fi

  # --- auto-discover the supervisor BACKEND (tmux vs herdr) first -----------
  # Priority: FM_SUPERVISOR_BACKEND override > $TMUX_PANE (tmux) > $HERDR_ENV=1
  # (herdr) > tmux fallback. Resolved before the target below, since target
  # discovery composes a herdr "<session>:<pane-id>" string using the same
  # $HERDR_PANE_ID/$HERDR_SESSION markers this checks. Exporting the result
  # into FM_SUPERVISOR_BACKEND makes inject_msg/pane_is_busy/pane_input_pending
  # (which read that env var) dispatch through the right backend without an
  # extra global thread-through.
  local discovered_backend backend_source
  backend_source="FM_SUPERVISOR_BACKEND"
  if [ -z "${FM_SUPERVISOR_BACKEND:-}" ]; then
    if [ -n "${TMUX_PANE:-}" ]; then
      backend_source="TMUX_PANE"
    elif [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
      backend_source="HERDR_ENV"
    else
      backend_source="FALLBACK($FM_SUPERVISOR_BACKEND_DEFAULT)"
    fi
  fi
  discovered_backend=$(discover_supervisor_backend) || true
  FM_SUPERVISOR_BACKEND="$discovered_backend"
  local BACKEND="$FM_SUPERVISOR_BACKEND"

  # --- refuse an unsupported supervisor backend loudly, before ever trying a
  # tmux/herdr-specific call against it (zellij, orca, and cmux have no verified
  # composer/busy primitives wired up for this daemon yet - AGENTS.md section 4
  # harness-verification discipline). This is the clear refusal the task calls
  # for, instead of a confusing "does not resolve to a tmux pane" error.
  if ! fm_backend_list_contains "$FM_SUPERVISOR_SUPPORTED_BACKENDS" "$BACKEND"; then
    echo "error: away-mode daemon does not support supervisor backend '$BACKEND' yet (supported: $FM_SUPERVISOR_SUPPORTED_BACKENDS); set FM_SUPERVISOR_BACKEND=tmux|herdr and FM_SUPERVISOR_TARGET to run firstmate's own pane under a supported backend" >&2
    log "startup failed: unsupported supervisor backend '$BACKEND' (source=$backend_source)"
    fm_lock_release "$LOCK" 2>/dev/null || true
    exit 1
  fi

  # --- auto-discover the supervisor target (the pane running firstmate) -----
  # Priority: FM_SUPERVISOR_TARGET override > $TMUX_PANE (tmux; inherited from
  # the pane that launched the daemon, normally firstmate's own) >
  # $HERDR_PANE_ID (herdr, composed into "<session>:<pane-id>") > firstmate:0
  # fallback. Exporting the result into FM_SUPERVISOR_TARGET makes inject_msg
  # (which reads that env var) use the discovered pane without an extra global.
  local discovered target_source supervisor_harness
  target_source="FM_SUPERVISOR_TARGET"
  if [ -z "${FM_SUPERVISOR_TARGET:-}" ]; then
    if [ -n "${TMUX_PANE:-}" ]; then
      target_source="TMUX_PANE"
    elif [ "${HERDR_ENV:-}" = "1" ] && [ -n "${HERDR_PANE_ID:-}" ]; then
      target_source="HERDR_ENV(HERDR_PANE_ID)"
    else
      target_source="FALLBACK(firstmate:0)"
    fi
  fi
  if discovered=$(discover_supervisor_target); then
    : # resolved cleanly
  else
    echo "warn: could not auto-discover supervisor pane (no FM_SUPERVISOR_TARGET, TMUX_PANE, or HERDR_ENV/HERDR_PANE_ID); falling back to '$discovered' — verify this is firstmate's pane" >&2
  fi
  local TARGET="$discovered"

  # --- validate supervisor target at startup (a missing target is a typo) ---
  local expected_binding=${FM_SUPERVISOR_BINDING-} binding_supplied=${FM_SUPERVISOR_BINDING+x}
  local FM_SUPERVISOR_BINDING='' target_rc=0
  if fm_backend_source "$BACKEND"; then
    FM_SUPERVISOR_BINDING=$(fm_supervisor_read_binding "$BACKEND" "$TARGET") || target_rc=$?
  else
    target_rc=$?
  fi
  if [ "$target_rc" -eq 0 ] && [ "$binding_supplied" = x ] && [ "$FM_SUPERVISOR_BINDING" != "$expected_binding" ]; then
    echo "error: supervisor target '$TARGET' no longer matches its $BACKEND binding" >&2
    target_rc=1
  fi
  if [ "$target_rc" -ne 0 ]; then
    if [ "$target_rc" -eq 124 ]; then
      echo "error: supervisor target '$TARGET' binding read timed out" >&2
      log "startup failed: supervisor binding read timed out (backend=$BACKEND)"
    elif [ "$target_rc" -eq 2 ] && [ "$BACKEND" = tmux ]; then
      echo "error: could not verify supervisor target '$TARGET' as a $BACKEND pane; check FM_SUPERVISOR_TARGET" >&2
      log "startup failed: could not verify target '$TARGET' (backend=$BACKEND)"
    else
      echo "error: supervisor target '$TARGET' does not resolve to a $BACKEND pane; set FM_SUPERVISOR_TARGET" >&2
      log "startup failed: target '$TARGET' not found (backend=$BACKEND)"
    fi
    fm_lock_release "$LOCK" 2>/dev/null || true
    exit 1
  fi
  if [ "$BACKEND" = tmux ]; then TARGET=${FM_SUPERVISOR_BINDING%%:*}; fi
  if [ "$BACKEND" = herdr ]; then
    if supervisor_harness=$(FM_BACKEND_HERDR_SPAWN_TARGET="$TARGET" FM_BACKEND_HERDR_SPAWN_TERMINAL="$FM_SUPERVISOR_BINDING" \
      fm_daemon_target_harness "$TARGET" "$BACKEND" 2>/dev/null); then
      if ! fm_supervisor_away_harness_allowed "$BACKEND" "$supervisor_harness"; then
        fm_lock_release "$LOCK" 2>/dev/null || true
        exit 1
      fi
    elif [ "$?" -eq 124 ]; then
      echo "error: supervisor target '$TARGET' foreground identification timed out" >&2
      log "startup failed: supervisor foreground identification timed out (backend=$BACKEND)"
      fm_lock_release "$LOCK" 2>/dev/null || true
      exit 1
    fi
  fi
  FM_SUPERVISOR_TARGET=$TARGET

  local afk_status="off"
  afk_active "$STATE" && afk_status="on"
  migrate_watcher_pause_markers "$STATE"

  # --- shutdown: flush buffered escalations, reap child, release lock -------
  local WATCHER_PID="" CUR_TMP="" shutdown_pending=0 handling_wake=0
  local escalation_observed_state=''
  cleanup() {
    if [ "${flush_in_progress:-0}" -eq 1 ] || [ "$handling_wake" -eq 1 ]; then
      shutdown_pending=1
      return
    fi
    trap - TERM INT
    shutdown_pending=0
    wedge_alarm_stop_active_notifier
    # An unconfirmed digest needs fresh verification reads before it can be
    # submitted or repeated; it stays buffered for the next daemon instead of
    # holding shutdown through those reads.
    if [ ! -e "$STATE/.subsuper-escalations.unconfirmed" ]; then
      escalate_flush "$STATE" 2>/dev/null || true
    fi
    if [ -n "${WATCHER_PID:-}" ]; then
      kill "$WATCHER_PID" 2>/dev/null || true
      wait "$WATCHER_PID" 2>/dev/null || true
    fi
    if [ -n "${CUR_TMP:-}" ]; then
      rm -f "$CUR_TMP" 2>/dev/null || true
    fi
    rm -f "$PIDFILE" 2>/dev/null || true
    fm_lock_release "$LOCK" 2>/dev/null || true
    log "daemon shutting down"
    exit 0
  }
  trap cleanup TERM INT
  escalate_install_prepared "$STATE" || true
  if ! printf '%s\n' "${BASHPID:-$$}" > "$PIDFILE"; then
    trap - TERM INT
    fm_lock_release "$LOCK" 2>/dev/null || true
    exit 1
  fi
  log "daemon starting (pid $$); target=$TARGET; target_source=$target_source; backend=$BACKEND; backend_source=$backend_source; afk=$afk_status; inject_skip='${FM_INJECT_SKIP:-$INJECT_SKIP_DEFAULT}'; stale_escalate=${FM_STALE_ESCALATE_SECS:-$STALE_ESCALATE_SECS_DEFAULT}s; batch=${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}s"

  # --- crash-loop guard -----------------------------------------------------
  local crash_times=() backoff_secs=$CRASH_NORMAL_SLEEP
  record_crash() {
    local now t
    now=$(_now)
    local -a keep=()
    for t in "${crash_times[@]:-}"; do
      [ -n "$t" ] && [ $((now - t)) -lt "$CRASH_WINDOW" ] && keep+=("$t")
    done
    keep+=("$now")
    crash_times=("${keep[@]}")
    if [ "${#crash_times[@]}" -gt "$CRASH_THRESHOLD" ]; then
      log "ERROR: watcher crashed ${#crash_times[@]} times within ${CRASH_WINDOW}s; backing off ${CRASH_BACKOFF}s"
      crash_times=()
      backoff_secs=$CRASH_BACKOFF
    else
      backoff_secs=$CRASH_NORMAL_SLEEP
    fi
  }

  start_watcher() {
    CUR_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-watch.XXXXXX") || { log "error: mktemp failed; retrying in 5s"; sleep 5; return 1; }
    "$WATCH" >"$CUR_TMP" 2>>"$WATCH_ERR" &
    WATCHER_PID=$!
  }

  local rc reason
  while true; do
    # --- pane-gone guard (preserved) ---------------------------------------
    # With the #29 watcher's enqueue-before-suppress, a wake is no longer
    # swallowed by running the watcher with no injection target. We still back
    # off while the pane is gone: self-handling needs no pane, but escalation
    # has nowhere to go, and firstmate itself is the consumer of escalations.
    # Catch-up signals persist in state/*.status and flow on the next run, so
    # this delays rather than loses work.
    fm_daemon_supervisor_present "$BACKEND" "$TARGET" || {
      if [ "$?" -eq 2 ] && [ "$BACKEND" = tmux ]; then
        log "warn: supervisor target '$TARGET' unavailable; backing off ${INJECT_FAIL_SLEEP}s, will retry"
      else
        log "warn: supervisor target '$TARGET' gone; backing off ${INJECT_FAIL_SLEEP}s, will retry"
      fi
      # Flush is pointless with no pane; preserve any buffered escalations.
      sleep "$INJECT_FAIL_SLEEP"
      continue
    }

    # --- (re)start watcher if it has exited --------------------------------
    if [ -z "${WATCHER_PID:-}" ] || ! kill -0 "${WATCHER_PID:-}" 2>/dev/null; then
      if [ -n "${WATCHER_PID:-}" ]; then
        # child exited: reap + classify its wake reason
        if wait "${WATCHER_PID}"; then rc=0; else rc=$?; fi
        reason=""
        if [ -n "${CUR_TMP:-}" ] && [ -e "${CUR_TMP:-}" ]; then
          reason=$(<"${CUR_TMP}")
        fi
        if [ -n "${CUR_TMP:-}" ]; then
          rm -f "${CUR_TMP}" 2>/dev/null || true
        fi
        CUR_TMP=""
        if [ "$rc" -ne 0 ] || [ -z "$reason" ]; then
          record_crash
          log "watcher exited rc=$rc reason='$reason'; restarting after ${backoff_secs}s"
          WATCHER_PID=""
          sleep "$backoff_secs"
          continue
        fi
        # Non-wake stdout (e.g. a watcher singleton-collision "already running"
        # status line) is NOT a wake: idling here prevents an escalation flood
        # and a backoff-less child restart. record_crash is intentionally
        # skipped (rc=0, this is normal idle, not a crash).
        if ! is_wake_reason "$reason"; then
          log "watcher non-wake stdout, idling: $reason"
          WATCHER_PID=""
          sleep "${HOUSEKEEPING_TICK:-$HOUSEKEEPING_TICK_DEFAULT}"
          continue
        fi
        log "wake: $reason"
        handling_wake=1
        if ! handle_durable_wakes "$reason" "$STATE"; then
          log "durable wake handling was not acknowledged; restarting for recovery"
        fi
        handling_wake=0
        if [ "$shutdown_pending" -eq 1 ]; then cleanup; fi
        if [ "${FM_ESCALATE_BATCH_SECS:-$ESCALATE_BATCH_SECS_DEFAULT}" -le 0 ]; then
          escalate_flush "$STATE" || true
        fi
        trim_log
      fi
      start_watcher || continue
    fi

    # --- one housekeeping tick (gated to HOUSEKEEPING_TICK), then poll -------
    # The watcher child runs on its own FM_POLL cadence internally; we only need
    # to detect its exit (the kill -0 above) promptly and run housekeeping often
    # enough that batch flushes, stale rechecks, and the catch-all scan fire on
    # cadence. Gating keeps a large fleet cheap between ticks.
    sleep 1
    if [ "$(_file_age "$STATE/.subsuper-last-housekeep")" -ge "${FM_HOUSEKEEPING_TICK:-$HOUSEKEEPING_TICK_DEFAULT}" ]; then
      _now > "$STATE/.subsuper-last-housekeep"
      housekeeping "$STATE"
    fi
  done
}

# Run only when executed, not when sourced (tests source the classifiers).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  fm_super_main "$@"
else
  # Library mode: these functions were SOURCED (only tests do this - production
  # execs the daemon, see bin/fm-afk-start.sh). Make it structurally impossible
  # for a sourced context to fire a real desktop notification from the wedge
  # alarm: default the FM_WEDGE_ALARM_EXEC notifier seam to "discard" unless the
  # embedder already wired one (e.g. a recorder in tests/wake-helpers.sh). It is
  # exported so a real daemon a test later spawns inherits the safe default too.
  # The executed branch above never runs this, so production is untouched.
  : "${FM_WEDGE_ALARM_EXEC:=discard}"
  export FM_WEDGE_ALARM_EXEC
fi
