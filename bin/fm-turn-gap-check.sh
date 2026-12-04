#!/usr/bin/env bash
# Notify-only alert for a Claude primary turn past grace without a watcher.
# UserPromptSubmit records the owning session's turn start in
# state/.claude-turn-started. A session-bound auto-arm rewake is also a start
# signal. PreToolUse checks the elapsed time and Stop gives the ending turn a
# final check. Stop retires the start and resets the once-per-turn alert claim.
# The Stop fallback can miss a gap if auto-arm replaces the ledger or starts
# a watcher before the check runs.
# An Escape interrupt without a closing hook can leave the clock and alert
# claim in effect for the next prompt.
# A failed or suppressed auto-arm can start an untracked recovery turn
# without a prompt submission or a session PID in the ledger.
#
# FM_TURN_GAP_GRACE defaults to 600 seconds. FM_TURN_GAP_LOG selects the
# append-only stop log and defaults to state/turn-gap.log.
# The hook exits 0 and uses a Claude systemMessage for the operator notice.
# See docs/watcher-continuity.md for the checkpoint and supervision contract.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
WATCH="$SCRIPT_DIR/fm-watch.sh"
EPOCH="$STATE/.claude-autoarm-epoch"
TURN_STARTED="$STATE/.claude-turn-started"
TURN_ENDED="$STATE/.claude-turn-ended"
ALERTED="$STATE/.claude-turn-gap-alerted"
GAP_LOG="${FM_TURN_GAP_LOG:-$STATE/turn-gap.log}"

GAP_GRACE=${FM_TURN_GAP_GRACE:-600}
case "$GAP_GRACE" in ''|*[!0-9]*|??????????*) GAP_GRACE=600 ;; esac
GAP_GRACE=$((10#$GAP_GRACE))
[ "$GAP_GRACE" -gt 0 ] || GAP_GRACE=600

MODE=check
case "${1:-}" in
  '') ;;
  --start) MODE=start ;;
  --stop) MODE=stop ;;
  *) echo "usage: $(basename "$0") [--start|--stop]" >&2; exit 2 ;;
esac

PAYLOAD=$(cat 2>/dev/null || true)
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
# shellcheck source=bin/fm-wake-lib.sh
FM_WAKE_NO_MKDIR=1 . "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

turn_start() {
  local pid started
  started_at=
  cache_start=0
  if ! read -r pid started 2>/dev/null < "$TURN_STARTED" || [ "$pid" != "$FM_SESSION_LOCK_PID" ]; then
    [ "$EPOCH" -nt "$TURN_ENDED" ] || return 1
    fm_autoarm_ledger_read "$STATE" || return 1
    [ "$FM_AUTOARM_OUTCOME" = rewake ] && [ "$FM_AUTOARM_SESSION" = "$FM_SESSION_LOCK_PID" ] \
      && [ "$FM_AUTOARM_SESSION_GENERATION" = "$FM_SESSION_LOCK_GENERATION" ] || return 1
    started=$FM_AUTOARM_UPDATED_AT
    cache_start=1
  fi
  case "$started" in ''|*[!0-9]*|?????????????*) return 1 ;; esac
  started_at=$started
}

turn_gap_due() {
  [ -n "$started_at" ] && [ ! -e "$ALERTED" ] || return 1
  gap=$((now - 10#$started_at))
  [ "$gap" -ge "$GAP_GRACE" ]
}

now=$(date +%s)
if [ "$MODE" = check ]; then
  fm_session_lock_read "$STATE/.lock" && [ -n "$FM_SESSION_LOCK_PID" ] && turn_start || exit 0
  [ "$cache_start" -eq 1 ] || turn_gap_due || exit 0
fi
fm_session_lock_owned_by_self "$STATE" || exit 0
turn_start || started_at=
if [ "$cache_start" -eq 1 ] && [ -n "$started_at" ] && [ "$MODE" != stop ]; then
  { printf '%s %s\n' "$FM_SESSION_LOCK_PID" "$started_at" > "$TURN_STARTED"; } 2>/dev/null
fi
if [ "$MODE" = start ]; then
  [ -z "$started_at" ] || exit 0
  if { printf '%s %s\n' "$FM_SESSION_LOCK_PID" "$now" > "$TURN_STARTED"; } 2>/dev/null; then
    rm -f "$ALERTED" 2>/dev/null
  fi
  exit 0
fi
if [ "$MODE" = stop ]; then
  touch "$TURN_ENDED" 2>/dev/null
  trap 'rm -f "$TURN_STARTED" "$ALERTED" 2>/dev/null' EXIT
fi
turn_gap_due || exit 0

fm_afk_daemon_owns_supervision "$STATE" && exit 0
watcher_pid=$(cat "$STATE/.watch.lock/pid" 2>/dev/null || true)
if fm_pid_alive "$watcher_pid" && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$watcher_pid" "$FM_HOME"; then
  exit 0
fi

watcher_process_running() {
  local pid args interpreter script root home state entry root_override
  while read -r pid args; do
    interpreter=${args%% *}
    [ "${interpreter##*/}" = bash ] || continue
    script=${args#* }
    case "$script" in /*/bin/fm-watch.sh) ;; *) continue ;; esac
    root=${script%/bin/fm-watch.sh}
    home=
    state=
    if [ -r "/proc/$pid/environ" ]; then
      while IFS= read -r -d '' entry; do
        case "$entry" in
          FM_HOME=*) home=${entry#*=} ;;
          FM_ROOT_OVERRIDE=?*) root=${entry#*=} ;;
          FM_STATE_OVERRIDE=*) state=${entry#*=} ;;
        esac
      done 2>/dev/null < "/proc/$pid/environ" || continue
    elif [ "$_FM_UNAME" = Darwin ]; then
      {
        IFS= read -r -d '' home && IFS= read -r -d '' root_override && IFS= read -r -d '' state
      } < <(python3 "$SCRIPT_DIR/fm-process-path.py" --watcher-environment "$pid" 2>/dev/null) || continue
      root=${root_override:-$root}
    else
      continue
    fi
    home=${home:-$root}
    [ "$home" = "$FM_HOME" ] && [ "${state:-$home/state}" = "$STATE" ] || continue
    fm_pid_alive "$pid" && return 0
  done < <(ps -axww -o pid= -o args= 2>/dev/null)
  return 1
}

watcher_process_running && exit 0
(set -C; : > "$ALERTED") 2>/dev/null || exit 0

msg="Firstmate notice: this turn ran for ${gap} seconds and there is no watcher running."
if ! {
  printf '[%s] turn-gap: turn_started_at=%s elapsed=%ss grace=%ss checkpoint=%s no live watcher lock holder or watcher process\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$started_at" "$gap" "$GAP_GRACE" "$MODE" >> "$GAP_LOG"
} 2>/dev/null; then
  msg="$msg Could not append the watcher-gap event to the stop log."
fi
if [ "$MODE" = check ]; then
  msg="$msg End the turn when practical so monitoring can resume."
fi
printf '{"systemMessage":"%s"}\n' "$msg"
exit 0
