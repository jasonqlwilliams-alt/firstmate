#!/usr/bin/env bash
# Notify-only alert for a Claude primary turn past grace without a watcher.
# UserPromptSubmit passes --start, PreToolUse passes no flag, and Stop passes --stop.
# See docs/watcher-continuity.md#claude-watcher-gap-alert for the checkpoint contract.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
WATCH="$SCRIPT_DIR/fm-watch.sh"
EPOCH="$STATE/.claude-autoarm-epoch"
SESSION_LOCK="$STATE/.lock"
TURN_STARTED="$STATE/.claude-turn-started"
TURN_ENDED="$STATE/.claude-turn-ended"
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
  local pid started recorded_incarnation epoch_path newer_epoch
  local -a newer_than
  incarnation=${FM_SESSION_LOCK_GENERATION:-${FM_SESSION_LOCK_START:-legacy}}
  ALERTED="$STATE/.claude-turn-gap-alerted.$FM_SESSION_LOCK_PID.${incarnation//[^a-zA-Z0-9]/_}"
  started_at=
  cache_start=0
  if ! read -r pid started recorded_incarnation 2>/dev/null < "$TURN_STARTED" \
    || [ "$pid" != "$FM_SESSION_LOCK_PID" ] || [ "$recorded_incarnation" != "$incarnation" ]; then
    case "$EPOCH" in /*) epoch_path=$EPOCH ;; *) epoch_path=./$EPOCH ;; esac
    newer_than=(-newer "$SESSION_LOCK")
    [ ! -e "$TURN_ENDED" ] || newer_than+=(-newer "$TURN_ENDED")
    if [ -z "$FM_SESSION_LOCK_GENERATION" ] && [ -n "$FM_SESSION_LOCK_START" ]; then
      newer_than+=(-newer "$SESSION_LOCK.start")
    fi
    newer_epoch=$(find -H "$epoch_path" -prune -type f "${newer_than[@]}" -print 2>/dev/null) || return 1
    [ -n "$newer_epoch" ] || return 1
    fm_autoarm_ledger_read "$STATE" || return 1
    [ "$FM_AUTOARM_OUTCOME" = rewake ] && [ "$FM_AUTOARM_SESSION" = "$FM_SESSION_LOCK_PID" ] \
      && [ "$FM_AUTOARM_SESSION_GENERATION" = "$FM_SESSION_LOCK_GENERATION" ] || return 1
    started=$FM_AUTOARM_UPDATED_AT
    [ -e "$ALERTED" ] || cache_start=1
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
  fm_session_lock_read "$SESSION_LOCK" && [ -n "$FM_SESSION_LOCK_PID" ] && turn_start || exit 0
  [ "$cache_start" -eq 1 ] || turn_gap_due || exit 0
fi
fm_session_hook_owns_lock "$STATE" || exit 0
umask 077
turn_start || started_at=
msg=
gap_reported=0
start_to_record=
if [ "$MODE" = start ] && [ -z "$started_at" ]; then
  start_to_record=$now
elif [ "$cache_start" -eq 1 ] && [ "$MODE" != stop ]; then
  start_to_record=$started_at
fi
if [ -n "$start_to_record" ]; then
  if { printf '%s %s %s\n' "$FM_SESSION_LOCK_PID" "$start_to_record" "$incarnation" > "$TURN_STARTED"; } 2>/dev/null; then
    [ -n "$started_at" ] || rm -f "$ALERTED" 2>/dev/null
  else
    msg="Could not record the watcher-gap turn start."
  fi
fi
if [ "$MODE" = stop ]; then
  touch "$TURN_ENDED" 2>/dev/null
  trap 'rm -f "$TURN_STARTED" "$ALERTED" 2>/dev/null' EXIT
fi
watcher_cwd() {
  local pid=$1 cwd
  if [ -L "/proc/$pid/cwd" ]; then
    cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null) || return 1
  elif [ "$_FM_UNAME" = Darwin ]; then
    cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
  else
    return 1
  fi
  case "$cwd" in /*) printf '%s\n' "$cwd" ;; *) return 1 ;; esac
}

watcher_lock_live() {
  local pid lock_home home cwd
  pid=$(cat "$STATE/.watch.lock/pid" 2>/dev/null) || return 1
  fm_pid_alive "$pid" || return 1
  lock_home=$(cat "$STATE/.watch.lock/fm-home" 2>/dev/null) || return 1
  case "$lock_home" in
    '') return 1 ;;
    /*) home=$lock_home ;;
    *)
      cwd=$(watcher_cwd "$pid") || return 1
      home="$cwd/$lock_home"
      ;;
  esac
  [ "$home" -ef "$FM_HOME" ] && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$pid" "$lock_home"
}

watcher_process_running() {
  local pid flags args interpreter script root home state entry root_override cwd
  local darwin_exec=0x4000 procps_fork_noexec=1
  while read -r pid flags args; do
    case "$args" in */bin/fm-watch.sh*) ;; *) continue ;; esac
    home=
    state=
    root_override=
    root=
    if [ "$_FM_UNAME" = Darwin ]; then
      [[ "$flags" =~ ^[[:xdigit:]]+$ ]] || continue
      (( (16#$flags & darwin_exec) != 0 )) || continue
      {
        IFS= read -r -d '' home && IFS= read -r -d '' root_override && IFS= read -r -d '' state
      } < <(python3 "$SCRIPT_DIR/fm-process-path.py" --watcher-process "$pid" 2>/dev/null) || continue
      if [ -z "$home$root_override$state" ]; then
        fm_pid_alive "$pid" && return 0
        continue
      fi
    elif [ -r "/proc/$pid/cmdline" ] && [ -r "/proc/$pid/environ" ]; then
      [[ "$flags" =~ ^[0-9]+$ ]] || continue
      (( (10#$flags & procps_fork_noexec) == 0 )) || continue
      {
        IFS= read -r -d '' interpreter && IFS= read -r -d '' script
      } 2>/dev/null < "/proc/$pid/cmdline" || continue
      [ "${interpreter##*/}" = bash ] || continue
      case "$script" in /*/bin/fm-watch.sh) ;; *) continue ;; esac
      root=${script%/bin/fm-watch.sh}
      while IFS= read -r -d '' entry; do
        case "$entry" in
          FM_HOME=*) home=${entry#*=} ;;
          FM_ROOT_OVERRIDE=*) root_override=${entry#*=} ;;
          FM_STATE_OVERRIDE=*) state=${entry#*=} ;;
        esac
      done 2>/dev/null < "/proc/$pid/environ" || continue
    else
      continue
    fi
    home=${home:-${root_override:-$root}}
    state=${state:-$home/state}
    if [[ "$home" != /* || "$state" != /* ]]; then
      cwd=$(watcher_cwd "$pid") || continue
      [[ "$home" = /* ]] || home="$cwd/$home"
      [[ "$state" = /* ]] || state="$cwd/$state"
    fi
    [ "$home" -ef "$FM_HOME" ] && [ "$state" -ef "$STATE" ] || continue
    fm_pid_alive "$pid" && return 0
  done < <(LC_ALL=C ps -axww -o pid= -o flags= -o args= 2>/dev/null)
  return 1
}

report_turn_gap() {
  local claim_failure=
  turn_gap_due || return 0
  fm_afk_daemon_healthy "$STATE" && return 0
  if watcher_lock_live || watcher_process_running; then
    return 0
  fi

  if ! (set -C; : > "$ALERTED") 2>/dev/null; then
    [ ! -e "$ALERTED" ] || return 0
    claim_failure=" Could not record the once-per-turn alert claim."
  fi
  gap_reported=1
  msg="this turn ran for ${gap} seconds and there is no watcher running.${msg:+ $msg}$claim_failure"
  if ! {
    printf '[%s] turn-gap: turn_started_at=%s elapsed=%ss grace=%ss checkpoint=%s no live watcher lock holder or watcher process\n' \
      "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$started_at" "$gap" "$GAP_GRACE" "$MODE" >> "$GAP_LOG"
  } 2>/dev/null; then
    msg="$msg Could not append the watcher-gap event to the stop log."
  fi
}

[ "$MODE" = start ] || report_turn_gap
[ -n "$msg" ] || exit 0
if [ "$gap_reported" -eq 0 ] && [ -n "$started_at" ] && [ -e "$ALERTED" ]; then
  exit 0
fi
printf '{"systemMessage":"Firstmate notice: %s"}\n' "$msg"
exit 0
