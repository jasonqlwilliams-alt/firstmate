#!/usr/bin/env bash
# fm-watcher-liveness.sh - outside-the-helm check that a home's main watcher is
# alive and its helm is not stuck on a human prompt.
#
# Read and alert only. It never arms, restarts, drains, acknowledges or answers
# anything, and writes nothing under the checked home. A systemd user timer
# runs it every five minutes; bin/fm-watcher-liveness-timer.sh owns that timer.
#
# Usage:
#   fm-watcher-liveness.sh [--home <dir>]
#
#   --home  the home to check (default: FM_HOME)
#
# It sends at most two alerts, each through bin/fm-urgent-alert.sh using the
# checked home's config/packet-router-inbox:
#   watcher down  fm_watcher_healthy (bin/fm-wake-lib.sh) says no, and the
#                 watcher beacon is more than 14 minutes old. With a tick every
#                 five minutes the alert lands 14 to 19 minutes after the last
#                 beat.
#   human prompt  the recorded Herdr helm has been observed blocked on input
#                 for more than 60 minutes.
#
# One outage alerts once. The last alerted episode is remembered in
# ${XDG_STATE_HOME:-~/.local/state}/firstmate-watcher-liveness: the beacon time
# names a watcher outage, and the endpoint and first observation name a wait.
# An alert that was not delivered is tried again on the next tick.
#
# Environment:
#   FM_LIVENESS_NOW  epoch seconds to use as the current time, for replays.
#
# Exit: 0 every check ran and every due alert is delivered, 1 a check could not
# run or an alert was not delivered (the reason is on stderr), 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BEACON_MAX=840
PROMPT_MAX=3600

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail_usage() {
  printf 'fm-watcher-liveness: %s\n' "$*" >&2
  exit 2
}

home=${FM_HOME:-}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --home) shift; home=${1:-} ;;
    -h|--help) usage; exit 0 ;;
    *) fail_usage "unknown argument: $1" ;;
  esac
  [ "$#" -eq 0 ] || shift
done

[ -n "$home" ] || fail_usage "name the home to check with --home or FM_HOME"
home=$(cd "$home" 2>/dev/null && pwd -P) || fail_usage "the home does not exist"
[ -d "$home/state" ] || fail_usage "the home has no state directory"

now=${FM_LIVENESS_NOW:-$(date +%s)}
case "$now" in ''|*[!0-9]*) fail_usage "FM_LIVENESS_NOW must be epoch seconds" ;; esac

memo=$(python3 - "$home" "${XDG_STATE_HOME:-$HOME/.local/state}/firstmate-watcher-liveness" <<'PY'
import os
import sys

home, memo = map(os.path.realpath, sys.argv[1:])
if os.path.commonpath([home, memo]) == home:
    sys.exit(1)
for name in ("watcher-down", "helm-card", "helm-wait"):
    path = os.path.join(memo, name)
    if os.path.islink(path) or (os.path.exists(path) and
                               (not os.path.isfile(path) or os.stat(path).st_nlink != 1)):
        sys.exit(1)
print(memo)
PY
) || fail_usage "the alert memory must be outside the checked home in unaliased files"

# Nothing inherited may point the checks at another home.
unset FM_ROOT FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE STATE
export FM_HOME="$home"
# shellcheck source=bin/fm-wake-lib.sh
FM_WAKE_NO_MKDIR=1 . "$SCRIPT_DIR/fm-wake-lib.sh"

rc=0

pacific() {  # <epoch>
  TZ=America/Los_Angeles date -d "@$1" '+%Y-%m-%d %I:%M %p PT' 2>/dev/null \
    || TZ=America/Los_Angeles date -r "$1" '+%Y-%m-%d %I:%M %p PT'
}

alert() {  # <kind> <episode> <why> <blocked> <ask> <action-hint>
  local kind=$1 episode=$2 sent
  if [ "$(cat "$memo/$kind" 2>/dev/null)" = "$episode" ]; then
    printf '%s: already alerted for this episode\n' "$kind"
    return 0
  fi
  sent=$("$SCRIPT_DIR/fm-urgent-alert.sh" --task-id "main-$kind-${episode//[^A-Za-z0-9._-]/-}" \
    --why "$3" --blocked "$4" --ask "$5" --action-hint "$6") || sent=''
  if [ -z "$sent" ]; then
    printf '%s: alert NOT delivered; check config/packet-router-inbox in the checked home\n' "$kind" >&2
    rc=1
    return 0
  fi
  printf '%s: alert sent\n' "$kind"
  if ! { mkdir -p "$memo" && printf '%s\n' "$episode" > "$memo/$kind"; }; then
    printf '%s: alert sent but not remembered; it will repeat\n' "$kind" >&2
    rc=1
  fi
}

check_watcher() {
  local watch="$home/bin/fm-watch.sh" beat age since
  [ -e "$watch" ] || watch="$SCRIPT_DIR/fm-watch.sh"
  if fm_watcher_healthy "$home/state" "$watch" "$BEACON_MAX" "$home"; then
    rm -f -- "${memo:?}/watcher-down"
    printf 'watcher-down: no, the main watcher is healthy\n'
    return 0
  fi
  if beat=$(fm_path_mtime "$home/state/.last-watcher-beat"); then
    age=$((now - beat))
    if [ "$age" -le "$BEACON_MAX" ]; then
      printf 'watcher-down: not yet, last beat %s seconds ago\n' "$age"
      return 0
    fi
    since="its last beat was $(pacific "$beat"), $((age / 60)) minutes ago"
  else
    printf 'watcher-down: last beat unavailable\n'
    return 0
  fi
  alert watcher-down "$beat" \
    "No healthy main watcher: $since." \
    'Wakes, inbox notes and worker events are not reaching the helm.' \
    'Open the helm terminal and see what is holding its turn open.' \
    'Check the helm terminal'
}

helm_status() (
  local receipt="$STATE/.primary-start" session pane terminal client status identity
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-fresh-session-lib.sh
  . "$SCRIPT_DIR/fm-fresh-session-lib.sh"
  [ "$(fm_backend_meta_exact_value "$receipt" home)" = "$FM_HOME" ] || return 1
  case "$(fm_backend_meta_exact_value "$receipt" phase)" in detecting|launched) ;; *) return 1 ;; esac
  session=$(fm_backend_meta_exact_value "$receipt" session) || return 1
  case "$session" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  pane=$(fm_backend_meta_exact_value "$receipt" pane) || return 1
  terminal=$(fm_backend_meta_exact_value "$receipt" terminal) || return 1
  client=$(fm_meta_get "$receipt" herdr_bin)
  if [ -n "$client" ]; then
    fm_primary_herdr_path_valid "$client" || return 1
    export FM_BACKEND_HERDR_BIN="$client" FM_BACKEND_HERDR_CLIENT_SESSION="$session"
  fi
  fm_backend_source herdr &&
    fm_session_lock_read "$STATE/.lock" && [ -n "$FM_SESSION_LOCK_START" ] &&
    [ "$FM_SESSION_LOCK_KIND" != startup ] &&
    fm_session_owner_liveness "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_START" &&
    fm_primary_herdr_pid_in_pane "$session" "$pane" "$FM_SESSION_LOCK_PID" || return 1
  status=$(FM_BACKEND_HERDR_SPAWN_TARGET="$session:$pane" FM_BACKEND_HERDR_SPAWN_TERMINAL="$terminal" \
    fm_backend_herdr_agent_status_raw "$session" "$pane") || return 1
  case "$status" in
    blocked)
      identity=$(printf '%s\n' "$session" "$terminal" "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_START" \
        "$FM_SESSION_LOCK_GENERATION" | fm_session_owner_hash) || return 1
      printf '%s\n' "$identity" ;;
    idle|working|done) return 0 ;;
    *) return 1 ;;
  esac
)

check_prompt() {
  local identity previous opened
  if ! identity=$(helm_status 2>/dev/null); then
    printf 'helm-card: could not read the recorded helm prompt state\n' >&2
    rc=1
    return 0
  fi
  if [ -z "$identity" ]; then
    rm -f -- "$memo/helm-wait" "$memo/helm-card"
    printf 'helm-card: no human prompt\n'
    return 0
  fi
  previous='' opened=''
  if [ -f "$memo/helm-wait" ]; then
    read -r previous opened < "$memo/helm-wait"
  fi
  case "$opened" in ''|*[!0-9]*|?????????????*) previous='' ;; esac
  if [ "$identity" != "$previous" ]; then
    opened=$now
    if ! { mkdir -p "$memo" && (umask 077; printf '%s %s\n' "$identity" "$opened" > "$memo/helm-wait"); }; then
      printf 'helm-card: could not remember the blocked observation\n' >&2
      rc=1
      return 0
    fi
  fi
  if [ "$((now - 10#$opened))" -le "$PROMPT_MAX" ]; then
    printf 'helm-card: blocked, not yet over 60 minutes\n'
    return 0
  fi
  alert helm-card "$identity-$opened" \
    'Helm waiting on a human prompt.' \
    'The helm is waiting on a human.' \
    'Check the prompt in the helm terminal.' \
    'Check the helm terminal'
}

check_watcher
check_prompt
exit "$rc"
