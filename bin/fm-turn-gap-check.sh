#!/usr/bin/env bash
# Notify-only alert for a Claude primary turn past grace without a watcher.
# UserPromptSubmit records the owning session's turn start in
# state/.claude-turn-started. A session-bound auto-arm rewake is also a start
# signal. PreToolUse checks the elapsed time and Stop gives the ending turn a
# final check. Stop retires the start and resets the once-per-turn alert claim.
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
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
fm_session_lock_owned_by_self "$STATE" || exit 0

now=$(date +%s)
if [ "$MODE" = start ]; then
  if { printf '%s %s\n' "$FM_SESSION_LOCK_PID" "$now" > "$TURN_STARTED"; } 2>/dev/null; then
    rm -f "$ALERTED" 2>/dev/null
  fi
  exit 0
fi

turn_start() {
  local pid started ledger
  if ! { read -r pid started < "$TURN_STARTED"; } 2>/dev/null || [ "$pid" != "$FM_SESSION_LOCK_PID" ]; then
    [ "$EPOCH" -nt "$TURN_ENDED" ] || return 1
    { IFS= read -r ledger < "$EPOCH"; } 2>/dev/null || return 1
    [[ " $ledger " = *" outcome=rewake "* && " $ledger " = *" session_pid=$FM_SESSION_LOCK_PID "* ]] || return 1
    started=${ledger#* updated_at=}
    started=${started%% *}
    case "$started" in ''|*[!0-9]*|?????????????*) return 1 ;; esac
    if [ "$MODE" = check ]; then
      { printf '%s %s\n' "$FM_SESSION_LOCK_PID" "$started" > "$TURN_STARTED"; } 2>/dev/null
    fi
  fi
  case "$started" in ''|*[!0-9]*|?????????????*) return 1 ;; esac
  printf '%s\n' "$started"
}

started_at=$(turn_start) || started_at=
if [ "$MODE" = stop ]; then
  touch "$TURN_ENDED" 2>/dev/null
  trap 'rm -f "$TURN_STARTED" "$ALERTED" 2>/dev/null' EXIT
fi
[ -n "$started_at" ] || exit 0
gap=$((now - 10#$started_at))
[ "$gap" -ge "$GAP_GRACE" ] && [ ! -e "$ALERTED" ] || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
fm_afk_daemon_owns_supervision "$STATE" && exit 0
watcher_pid=$(cat "$STATE/.watch.lock/pid" 2>/dev/null || true)
if fm_pid_alive "$watcher_pid" && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$watcher_pid" "$FM_HOME"; then
  exit 0
fi

watcher_process_running() {
  local pid args interpreter script root home state entry envline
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
      done < "/proc/$pid/environ" 2>/dev/null
      home=${home:-$root}
      [ "$home" = "$FM_HOME" ] && [ "${state:-$home/state}" = "$STATE" ] || continue
    elif [ "$_FM_UNAME" = Darwin ]; then
      envline=$(ps -Eww -p "$pid" -o command= 2>/dev/null) || continue
      case " $envline " in
        *" FM_HOME=$FM_HOME "*) ;;
        *" FM_HOME="[![:space:]]*) continue ;;
        *" FM_ROOT_OVERRIDE=$FM_HOME "*) ;;
        *" FM_ROOT_OVERRIDE="[![:space:]]*) continue ;;
        *) [ "$root" = "$FM_HOME" ] || continue ;;
      esac
      case " $envline " in
        *" FM_STATE_OVERRIDE=$STATE "*) ;;
        *" FM_STATE_OVERRIDE="[![:space:]]*) continue ;;
        *) [ "$FM_HOME/state" = "$STATE" ] || continue ;;
      esac
    else
      continue
    fi
    fm_pid_alive "$pid" && return 0
  done < <(ps -axww -o pid= -o args= 2>/dev/null)
  return 1
}

watcher_process_running && exit 0
(set -C; : > "$ALERTED") 2>/dev/null || exit 0

{
  printf '[%s] turn-gap: turn_started_at=%s elapsed=%ss grace=%ss checkpoint=%s no live watcher lock holder or watcher process\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$started_at" "$gap" "$GAP_GRACE" "$MODE" >> "$GAP_LOG"
} 2>/dev/null

msg="Firstmate notice: this turn ran for ${gap} seconds and there is no watcher running."
if [ "$MODE" = check ]; then
  msg="$msg End the turn when practical so monitoring can resume."
fi
printf '{"systemMessage":"%s"}\n' "$msg"
exit 0
