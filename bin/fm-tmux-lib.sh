#!/usr/bin/env bash
# fm-tmux-lib.sh — shared tmux pane primitives for firstmate.
#
# ONE tmux source for delivery-busy detection, composer capture primitives,
# and verified submit.
# Both the away-mode daemon and bin/fm-send.sh reach these primitives through
# backend dispatch, while bin/fm-composer-lib.sh owns the shared verdict.
#
# Composer shapes and verdicts are owned by bin/fm-composer-lib.sh.
# This file owns only tmux's styled capture, cursor and Pi identity primitives,
# delivery busy read, and submit conversions that consume the shared verdict.
# Styled captures remain internal; fm-peek and every human-facing capture stay
# plain.
#
# OpenCode's busy-queued Enter conversion accepts only structurally proven
# pending text after retries, while the separate turn-started conversion accepts
# an unknown post-Enter composer only after this submit observed an idle baseline
# become busy.
# The queued-Enter policy itself lives in fm_composer_queued_enter_verdict
# (bin/fm-composer-lib.sh); this file supplies tmux's pane-busy primitive.
#
# FM_COMPOSER_IDLE_RE is interpreted by the shared classifier with its structural
# and styling safety gates.
# FM_BUSY_REGEX overrides the rendered delivery-busy matching used here.
#
# NOT a task-state source: task busy state is owned by bin/fm-busy-lib.sh's
# semantic contract. The matching below serves only delivery guards: the submit
# acknowledgement and the away-mode supervisor-pane busy guard. Both ask about
# the pane receiving input, not the state of a recorded worker task. Matching
# stays harness-scoped so one harness's output cannot make another read busy.
#
# All functions are `set -u` and `set -e` safe (guarded tmux calls, explicit
# returns) so they can be sourced into either context.
#
# Composer classification is NOT owned here: every shape, glyph, border
# family, geometry rule, and verdict decision lives in the shared
# bin/fm-composer-lib.sh (fm_composer_classify_screen), sourced below and
# reused by every backend adapter so the decision cannot drift. This file
# keeps only tmux's genuine capture-side primitives - the styled pane
# capture, the #{cursor_y} cursor read, the pi foreground-process identity
# probe, and the capability descriptor - plus the busy detection and submit
# cores that consume the shared verdict.

# shellcheck source=bin/fm-composer-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/fm-composer-lib.sh"
# shellcheck source=bin/fm-cursor-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/fm-cursor-lib.sh"


# fm_tmux_strip_ghost: thin adapter over the shared, fleet-wide ghost extractor
# fm_composer_strip_ghost (bin/fm-composer-lib.sh). It drops de-emphasised
# ghost/placeholder runs - dim/faint (SGR 2, claude's/codex's/cursor's ghost) AND a
# dark/muted truecolor foreground (grok's placeholder) - from one captured,
# styled composer line and prints the plain, real-typed text. Kept as a named
# tmux entry point (and for existing callers/tests) but owns no logic of its own,
# so the tmux and herdr adapters cannot drift apart on what counts as ghost text.
fm_tmux_strip_ghost() { fm_composer_strip_ghost; }

fm_tmux_no_server_error() {  # <diagnostic>
  case "$1" in
    "no server running on "*|"error connecting to "*" (No such file or directory)"|"error connecting to "*" (Connection refused)") return 0 ;;
    *) return 1 ;;
  esac
}

fm_tmux_read_failure_status() {  # <diagnostic>
  case "$1" in
    "can't find session:"*|"can't find window:"*|"can't find pane:"*) return 1 ;;
  esac
  if fm_tmux_no_server_error "$1"; then return 1; fi
  return 2
}

fm_tmux_window_filter_available() {
  local diagnostic
  diagnostic=$(
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$(dirname -- "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"
    fm_run_timed 3 tmux list-windows -a -f 0 2>&1 >/dev/null
  ) && return 0
  [ "$?" -ne 124 ] || return 1
  [ "$diagnostic" = 'no current target' ] || fm_tmux_no_server_error "$diagnostic"
}

# fm_tmux_format_literal: <text> escaped so a tmux format comparison such as
# #{==:...,<literal>} matches it literally rather than expanding `#`, `,`, `}`
# or a `#[` style sequence inside it.
fm_tmux_format_literal() {  # <text>
  local literal=${1:-}
  literal=${literal//#/##}
  literal=${literal//,/#,}
  literal=${literal//\}/#\}}
  literal=${literal//\#\#\[/\#\{a:35\}\[}
  printf '%s' "$literal"
}

# fm_tmux_exact_target: the read boundary for a recorded `session:window`
# target. tmux resolves a session or window NAME that is not an exact match by
# prefix (and, for a pane read, an absent window can fall back to another
# pane), so a closed `fm-mate` read by name silently returns a surviving
# `fm-mate2`. This confirms the exact session and window in a successful
# session inventory and prints its `@<id>` for the read. A window id cannot be
# prefix-matched and stays dot-safe where a `.`-bearing name would be parsed
# as a pane suffix.
#
# Unqualified targets (including stable window and pane IDs) and selectors
# explicitly supplied by a caller pass through unchanged.
#
# Status: 0 resolved (target printed); 1 the exact session or window is
# definitively absent; 2 the target is malformed or the inventory is
# inconclusive, including when it returns multiple distinct window IDs.
fm_tmux_exact_target() {  # <target> [explicit]
  local target=${1:-} session literal inventory id resolved=
  [ -n "$target" ] || return 2
  if [ "${2:-}" = explicit ]; then
    printf '%s' "$target"
    return 0
  fi
  case "$target" in
    *:*:*|:*|*:) return 2 ;;
    *:*) ;;
    *) printf '%s' "$target"; return 0 ;;
  esac
  session=${target%%:*}
  literal=$(fm_tmux_format_literal "$target")
  if ! inventory=$(tmux list-windows -t "=$session:" \
    -f "#{==:#{session_name}:#{window_name},$literal}" -F '#{window_id}' 2>&1); then
    fm_tmux_read_failure_status "$inventory"
    return $?
  fi
  [ -n "$inventory" ] || return 1
  while IFS= read -r id; do
    case "$id" in
      @*) case "${id#@}" in ''|*[!0-9]*) return 2 ;; esac ;;
      *) return 2 ;;
    esac
    [ -z "$resolved" ] || [ "$id" = "$resolved" ] || return 2
    resolved=$id
  done <<< "$inventory"
  printf '%s' "$resolved"
}

fm_tmux_pane_binding() {  # <target>
  local target=$1 binding
  if ! binding=$(tmux display-message -p -t "$target" '#{pane_id}:#{pid}:#{start_time}' 2>&1); then
    fm_tmux_read_failure_status "$binding"
    return $?
  fi
  [[ $binding =~ ^%[0-9]+:[1-9][0-9]*:[1-9][0-9]*$ ]] || return 2
  if [[ $target =~ ^%[0-9]+$ ]] && [ "${binding%%:*}" != "$target" ]; then return 1; fi
  printf '%s\n' "$binding"
}

fm_tmux_terminal_binding() {  # <target> [explicit]
  local target binding pane_process
  target=$(fm_tmux_exact_target "$@") || return 1
  binding=$(fm_tmux_pane_binding "$target") || return 1
  pane_process=$(tmux display-message -p -t "${binding%%:*}" '#{pane_pid}' 2>/dev/null) || return 1
  [[ $pane_process =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n%s\n' "$binding" "$pane_process"
}

fm_tmux_submit_identity() {  # <target> [explicit]
  local terminal foreground
  terminal=$(fm_tmux_terminal_binding "$@") || return 1
  foreground=$(fm_backend_tmux_foreground_submit_identity "${terminal%%:*}") || return 1
  printf '%s\n%s\n' "$terminal" "$foreground"
}

fm_tmux_read_submit_identity() {  # <target> [explicit]
  fm_backend_timed_adapter=tmux \
    fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" fm_tmux_submit_identity "$@"
}

fm_tmux_submit_same_pane() {  # <target>
  local actual
  [ -n "${submit_identity:-}" ] || return 0
  actual=$(fm_tmux_read_submit_identity "$1") || return "$?"
  [ "$actual" = "$submit_identity" ]
}

fm_tmux_pane_binding_matches() {  # <pane-id> <binding>
  local actual
  [ -n "$2" ] || return 1
  actual=$(fm_tmux_pane_binding "$1") || return $?
  [ "$actual" = "$2" ]
}

# --- tmux composer capture and capability primitives ------------------------

# fm_tmux_composer_caps: the tmux capability descriptor - static data, not
# logic (see the capability model in bin/fm-composer-lib.sh).
fm_tmux_composer_caps() {
  printf 'styled=1\ncursor=1\nidentity=1\nrows=0\n'
}

# fm_tmux_composer_identity: the tmux agent-identity probe backing the
# separated (pi) composer shape, tmux's analogue of herdr's native
# `agent get`. It answers only for pi, from two live signals:
#   - identity: the pane tty's FOREGROUND process group (pgid = tpgid, the
#     same scoping as fm_backend_tmux_foreground_comms) contains a pi-family
#     process (pi, pi-signed, pi-launcher - docs/verification/
#     runtime-backends.md "Agent liveness name sources"), falling back to
#     tmux's own foreground-derived #{pane_current_command}. A pane whose
#     agent died to a shell has no pi foreground process and gets NO identity,
#     which is exactly what keeps the strict blank-row rule honest: a blank
#     row between two stale rules stays unknown.
#   - status: pi's verified busy footer via fm_tmux_resolved_busy_state,
#     mapped onto the idle/working vocabulary herdr's probe reports natively.
# Prints "pi<TAB>idle" or "pi<TAB>working"; exits 1 when the pane is not a
# live pi.
fm_tmux_composer_identity() {  # <resolved-target>
  local target=$1 tty pgid tpgid comm found=0 status
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || tty=
  case "$tty" in
    /dev/*)
      while read -r _ pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        case "${comm##*/}" in
          pi|pi-signed|pi-launcher|Pi) found=1 ;;
        esac
      done <<EOF
$(LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null)
EOF
      ;;
  esac
  if [ "$found" -ne 1 ]; then
    comm=$(tmux display-message -p -t "$target" '#{pane_current_command}' 2>/dev/null) || comm=
    case "${comm##*/}" in
      pi|pi-signed|pi-launcher) found=1 ;;
    esac
  fi
  [ "$found" -eq 1 ] || return 1
  status=$(fm_tmux_resolved_busy_state "$target" pi)
  case "$status" in
    busy) printf 'pi\tworking' ;;
    idle) printf 'pi\tidle' ;;
    *) return 1 ;;
  esac
}

# fm_tmux_composer_state: the tmux composer verdict - a thin adapter over the
# shared screen classifier. The verdict contract (empty | pending |
# pending-unproven | unknown, positive proof required for empty, unrecognized
# future verdicts failing safe) is owned by bin/fm-composer-lib.sh. Identity
# is fetched lazily, only when the classifier reports the verdict depends on
# it (a pi separator pair under the cursor), so the common read never pays
# for the process probe.
fm_tmux_composer_state() {  # <target> [explicit] -> empty|pending|pending-unproven|unknown
  fm_tmux_composer_snapshot "$@" || { printf 'unknown'; return 0; }
  fm_tmux_composer_classify_snapshot
}

# fm_tmux_composer_snapshot: the cursor row and styled screen of one composer
# read, into the snapshot globals (bin/fm-composer-lib.sh "Composer
# SNAPSHOT"); fails when either read fails or the cursor row is not numeric.
fm_tmux_composer_snapshot() {  # <target> [explicit]
  local target cy pane
  FM_COMPOSER_SNAPSHOT_TMUX_TARGET=
  # Resolve once so the cursor row and the screen come from the same window.
  target=$(fm_tmux_exact_target "$@") || return 1
  cy=$(tmux display-message -p -t "$target" '#{cursor_y}' 2>/dev/null) || return 1
  case "$cy" in ''|*[!0-9]*) return 1 ;; esac
  pane=$(tmux capture-pane -e -p -t "$target" -S 0 -E - 2>/dev/null) || return 1
  FM_COMPOSER_SNAPSHOT_TMUX_TARGET=$target
  FM_COMPOSER_SNAPSHOT_CURSOR=$cy
  FM_COMPOSER_SNAPSHOT_SCREEN=$pane
  FM_COMPOSER_SNAPSHOT_CAPS=$(fm_tmux_composer_caps)
}

# fm_tmux_composer_classify_snapshot: the verdict for the captured tmux
# snapshot. The exact window the snapshot was read from supplies the lazy
# identity probe and the Cursor process check below; [fit-text] is forwarded
# to the shared screen classifier.
fm_tmux_composer_classify_snapshot() {  # [fit-text] [footer-harness]
  local target=${FM_COMPOSER_SNAPSHOT_TMUX_TARGET:-} fit=${1:-} footer_harness=${2:-} verdict identity
  [ -n "$target" ] || { printf 'unknown'; return 0; }
  local cy=$FM_COMPOSER_SNAPSHOT_CURSOR pane=$FM_COMPOSER_SNAPSHOT_SCREEN
  local caps=$FM_COMPOSER_SNAPSHOT_CAPS
  verdict=$(fm_composer_classify_screen "$caps" "$pane" "$cy" '' "$fit" '' "$footer_harness")
  if [ "$verdict" = need-identity ]; then
    if ! identity=$(fm_tmux_composer_identity "$target") || [ -z "$identity" ]; then
      identity=probe-absent
    fi
    verdict=$(fm_composer_classify_screen "$caps" "$pane" "$cy" "$identity" '' '' "$footer_harness")
    [ "$verdict" != need-identity ] || verdict=unknown
  fi
  # Cursor Agent CLI parks its terminal cursor OUTSIDE its composer, below the
  # footer, with #{cursor_flag} 0 - so on a Cursor pane tmux's cursor row is not
  # a composer locator and the cursor-anchored read can only ever answer
  # `unknown`. Reclassify that pane the way every cursorless backend already
  # classifies it, letting the bottom-most shape win, which is the same rule
  # herdr, zellij, cmux, and orca use for every harness including this one.
  # Gated on Cursor's own structural process identity, never on the verdict
  # alone, so the strict blank-row posture that owns `unknown` for every other
  # harness is untouched.
  if [ "$verdict" = unknown ] && [[ $'\n'"$caps"$'\n' != *$'\nharness=agy\n'* ]] &&
     fm_tmux_pane_is_cursor "$target"; then
    verdict=$(fm_composer_classify_screen "$caps" "$pane" '' '' '' '' "$footer_harness")
  fi
  printf '%s' "$verdict"
}

# fm_tmux_pane_is_cursor: true when the pane's FOREGROUND process group contains
# a genuine Cursor Agent CLI process. Cursor runs as a bundled node script, so
# tmux's own #{pane_current_command} reports a bare `node`; identity therefore
# comes from Cursor's name or install tree in the command path or argv[0], whose
# single owner is bin/fm-cursor-lib.sh. The foreground scoping (pgid = tpgid)
# matches fm_tmux_composer_identity, so a pane whose agent exited to a shell has
# no Cursor foreground process and gets no reclassification.
fm_tmux_pane_is_cursor() {  # <resolved-target>
  local target=$1 tty pid pgid tpgid comm args argv0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 1
  case "$tty" in /dev/*) ;; *) return 1 ;; esac
  while read -r pid pgid tpgid comm; do
    [ -n "$comm" ] || continue
    [ "$pgid" = "$tpgid" ] || continue
    args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || args=
    args=${args#"${args%%[![:space:]]*}"}
    argv0=${args%%[[:space:]]*}
    fm_cursor_process_matches "$comm" '' "$argv0" && return 0
  done <<EOF
$(LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null)
EOF
  return 1
}

# fm_pane_input_pending: 0 when the composer is not proven empty, so pending
# text, ambiguous structure, unreadable state, and future verdicts all defer.
fm_pane_input_pending() {  # <target>
  [ "$(fm_tmux_composer_state "$1")" != empty ]
}

# fm_pane_is_busy: 0 if the pane's last few non-blank lines show a busy footer
# (an agent mid-turn). Scans a 40-line tail like fm-watch.sh.
fm_pane_busy_state() {  # <target> [harness] -> busy|idle|unknown
  local target
  target=$(fm_tmux_exact_target "$1") || { printf 'unknown'; return 0; }
  fm_tmux_resolved_busy_state "$target" "${2:-}"
}

fm_tmux_resolved_busy_state() {  # <resolved-target> <harness>
  local target=$1 harness=$2 tail40 visible
  tail40=$(tmux capture-pane -p -t "$target" -S -40 2>/dev/null) \
    || { printf 'unknown'; return 0; }
  visible=$(printf '%s' "$tail40" | grep -v '^[[:space:]]*$' | tail -12)
  [ -n "$visible" ] || { printf 'unknown'; return 0; }
  if printf '%s' "$visible" | fm_busy_lines_match "$harness"; then
    printf 'busy'
  else
    printf 'idle'
  fi
}

fm_pane_is_busy() {  # <target> [harness]
  [ "$(fm_pane_busy_state "$@")" = busy ]
}

fm_tmux_submit_busy_state() {  # <target> [explicit] [harness]
  local target state
  if [ "${fm_submit_timed_backend:-}" = tmux ] || [ "${fm_submit_claude_backend:-}" = tmux ]; then
    if state=$(fm_backend_timed_adapter=tmux \
      fm_backend_run_timed "$FM_COMPOSER_CLAUDE_READ_MS" fm_tmux_submit_busy_state "$@"); then
      printf '%s' "$state"
    else
      case "$?" in 124) printf 'timeout' ;; *) printf 'unknown' ;; esac
    fi
    return 0
  fi
  target=$(fm_tmux_exact_target "$1" "${2:-}") || { printf 'unknown'; return 0; }
  fm_tmux_resolved_busy_state "$target" "${3:-}"
}

# fm_tmux_submit_core: type <text> into <target> ONCE, then submit with Enter,
# verifying the composer cleared. Retries Enter ONLY — never retypes, because a
# swallowed Enter leaves our text in the composer and retyping would duplicate
# it. Echoes the final proof-carrying verdict on stdout so callers can require
# exact `empty` before treating submission as confirmed.
# Busy-queued Enter (opencode 1.18.4): the harness accepts Enter while mid-turn
# and queues it for after the current turn, but keeps the typed text visible in
# the composer. Once the Enter-retry budget is spent and a structurally proven
# composer still reads "pending", the submit core falls back to
# `fm_tmux_submit_busy_state`: a busy pane means the Enter was accepted and
# queued (report `empty` so the caller does not re-send), while an idle pane
# keeps `pending` as a genuine swallow. Pending-unproven receives the same
# Enter retry budget but never reaches this exception.
# Turn-started confirmation (the strict blank-row posture's counterpart): a
# harness whose mid-turn screen the classifier cannot positively identify (pi
# replaces its separated composer while working) reads `unknown` right after a
# successful submit. When and only when the pane was IDLE before the text was
# typed, an idle-to-busy transition across our Enter is proof the harness
# accepted the submission - the same semantic signal herdr's native
# agent-state confirmation uses, read from the pane's verified busy footer.
# The busy read is polled across the remaining retry budget because the turn
# takes a beat to render. Without the baseline (a direct
# fm_tmux_submit_enter_core caller, or a pane already busy before typing), an
# `unknown` readback supplies no acknowledgement. Busy conversion without
# the transition evidence could mark an undelivered message delivered.
fm_tmux_submit_enter_core() {  # <target> <retries> <enter-sleep> [baseline-idle] [explicit] [expected-text]
  local verdict
  verdict=$(_fm_tmux_submit_enter_observe "$@")
  # Confirmation binds to the pane's full identity. A pane ID reused by a
  # replacement process can show its own empty composer after our Enter, so
  # an empty verdict counts only while the bound identity still matches.
  if [ "$verdict" = empty ] && ! fm_tmux_submit_same_pane "$1"; then
    verdict=unconfirmed:unknown
  fi
  printf '%s' "$verdict"
}

_fm_tmux_submit_enter_observe() {  # <target> <retries> <enter-sleep> [baseline-idle] [explicit] [expected-text]
  local target=$1 retries=$2 sleep_s=$3 baseline_idle=${4:-} mode=${5:-} i=0 j state=pending enter_sent=0 check
  local away=${fm_submit_away_harness:-} expected_text=${6:-}
  while :; do
    if [ -z "$away" ] || [ "$state" = pending ]; then
      if check=$(fm_composer_submit_check_input "$target" pending "$enter_sent"); then
        if ! fm_tmux_submit_same_pane "$target"; then
          if [ "$enter_sent" -eq 0 ]; then printf 'enter-withheld'; else printf 'unconfirmed:unknown'; fi
          return 0
        fi
        if tmux send-keys -t "$target" Enter 2>/dev/null; then
          enter_sent=1
        elif [ -n "$away" ] && [ "$enter_sent" -eq 0 ]; then
          printf 'send-failed'
          return 0
        fi
      else
        case "$away:$check" in
          ?*:unconfirmed:empty|?*:unconfirmed:unknown|?*:unconfirmed:pending-unproven) ;;
          *) printf '%s' "$check"; return 0 ;;
        esac
      fi
    fi
    sleep "$sleep_s"
    if [ -n "$away" ]; then
      if state=$(fm_composer_submit_read _fm_backend_guarded_composer_state tmux "$target" \
        '' "$expected_text" "$away" automatic '' away-readback); then :; else
        case "$?" in 124) state=timeout ;; *) state=unknown ;; esac
      fi
      case "$state" in
        busy)
          if [ "$baseline_idle" = 1 ]; then printf 'empty'; else printf 'unconfirmed:busy'; fi
          return 0
          ;;
        empty|unknown|pending|pending-unproven) ;;
        *) fm_composer_submit_result "$state" "$enter_sent"; return 0 ;;
      esac
    else
      state=$(fm_composer_submit_state "$target" fm_tmux_composer_state "$mode")
      case "$state" in
        pending|pending-unproven) ;;
        unknown)
          if [ "$baseline_idle" = 1 ]; then
            j=0
            while [ "$j" -lt "$retries" ]; do
              case "$(fm_tmux_submit_busy_state "$target" "$mode")" in
                busy) fm_composer_submit_result empty "$enter_sent"; return 0 ;;
                timeout) fm_composer_submit_result timeout "$enter_sent"; return 0 ;;
              esac
              j=$((j + 1))
              [ "$j" -ge "$retries" ] || sleep "$sleep_s"
            done
          fi
          fm_composer_submit_result "$state" "$enter_sent"
          return 0
          ;;
        *) fm_composer_submit_result "$state" "$enter_sent"; return 0 ;;
      esac
    fi
    i=$((i + 1))
    [ "$i" -lt "$retries" ] || break
  done
  if [ "$state" != pending ] || [ -n "$away" ]; then
    fm_composer_submit_result "$state" "$enter_sent"
    return 0
  fi
  # Retries exhausted, composer still shows proven pending.
  # Busy conversion is owned by fm_composer_queued_enter_verdict.
  fm_composer_submit_result "$(fm_composer_queued_enter_verdict "$state" "$(fm_tmux_submit_busy_state "$target" "$mode")")" "$enter_sent"
}

fm_tmux_submit_core() {  # <target> <text> <retries> <enter-sleep> <settle> [explicit]
  local target=$1 text=$2 retries=$3 sleep_s=$4 settle=$5 mode=${6:-} baseline_idle='' baseline_state
  local submit_identity='' binding
  if [ "${fm_submit_timed_backend:-}" = tmux ]; then
    submit_identity=$(fm_tmux_read_submit_identity "$target" "$mode") || { printf 'send-failed'; return 0; }
    binding=${submit_identity%%$'\n'*}
    if [ -n "${fm_submit_tmux_pane_binding:-}" ] &&
      [[ $submit_identity != "$fm_submit_tmux_pane_binding"$'\n'* ]]; then
      printf 'send-failed'
      return 0
    fi
    target=${binding%%:*}
  fi
  # The turn-started baseline must predate our own typing: a pane already
  # busy before the text lands can turn "busy" for reasons unrelated to our
  # Enter, so only a clean idle-to-busy transition may confirm a submit.
  baseline_state=$(fm_tmux_submit_busy_state "$target" "$mode" "${fm_submit_away_harness:-}")
  case "$baseline_state" in
    idle) baseline_idle=1 ;;
    timeout) fm_composer_submit_result timeout 0; return 0 ;;
  esac
  if [ "${fm_submit_enter_only:-}" = 1 ]; then
    # An earlier attempt already typed this text; submit it with Enter only.
    fm_tmux_submit_enter_core "$target" "$retries" "$sleep_s" "$baseline_idle" "$mode" "$text"
    return 0
  fi
  fm_composer_submit_check_input "$target" empty || return 0
  if ! fm_tmux_submit_same_pane "$target"; then
    printf 'send-failed'
    return 0
  fi
  if [ -n "${fm_submit_before_literal:-}" ] && ! "$fm_submit_before_literal" "$text"; then
    printf 'send-failed'
    return 0
  fi
  tmux send-keys -t "$target" -l "$text" 2>/dev/null || { printf 'send-failed'; return 0; }
  sleep "$settle"
  fm_tmux_submit_enter_core "$target" "$retries" "$sleep_s" "$baseline_idle" "$mode" "$text"
}
