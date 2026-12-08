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
#   human prompt  the live Herdr helm has been sampled blocked for more than
#                 60 minutes without a missed, failed or unblocked tick.
#
# One outage alerts once. The last alerted episode is remembered in
# ${XDG_STATE_HOME:-~/.local/state}/firstmate-watcher-liveness: the beacon time
# names a watcher outage, and the endpoint and first observation name a wait.
# An alert that was not delivered is tried again on the next tick.
# Every tick also records watcher health and beacon age there.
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
PROMPT_TICK_MAX=420
PROMPT_PROBE_TIMEOUT=30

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
state = os.path.realpath(os.path.join(home, "state"))
if any(os.path.commonpath([root, memo]) == root for root in (home, state)):
    sys.exit(1)
for name in ("watcher-down", "helm-waiting-on-human", "helm-wait"):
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
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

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
  local watch="$home/bin/fm-watch.sh" beat age=-1 since healthy=n
  if fm_watcher_healthy "$home/state" "$watch" "$BEACON_MAX" "$home"; then
    healthy=y
  fi
  if beat=$(fm_path_mtime "$home/state/.last-watcher-beat"); then
    age=$((now - beat))
  fi
  python3 "$SCRIPT_DIR/fm_watcher_samples.py" "$home" "$now" "$healthy" "$age" || rc=1
  if [ "$healthy" = y ]; then
    rm -f -- "${memo:?}/watcher-down"
    printf 'watcher-down: no, the main watcher is healthy\n'
    return 0
  fi
  if [ -n "$beat" ]; then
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

reset_prompt() {
  rm -f -- "$memo/helm-wait" "$memo/helm-waiting-on-human"
}

check_prompt() {
  local identity previous opened
  if ! identity=$(fm_run_timed "$PROMPT_PROBE_TIMEOUT" "$SCRIPT_DIR/fm-watcher-liveness-probe.sh" "$home" 2>/dev/null); then
    reset_prompt
    printf 'helm-waiting-on-human: could not read the helm prompt state\n' >&2
    rc=1
    return 0
  fi
  if [ -z "$identity" ]; then
    reset_prompt
    printf 'helm-waiting-on-human: no human prompt\n'
    return 0
  fi
  previous='' opened=''
  if [ -f "$memo/helm-wait" ]; then
    if python3 "$SCRIPT_DIR/fm_watcher_samples.py" --recent "$home" "$now" "$PROMPT_TICK_MAX"; then
      read -r previous opened < "$memo/helm-wait"
    else
      reset_prompt
    fi
  fi
  case "$opened" in ''|*[!0-9]*|?????????????*) previous='' ;; esac
  if [ "$identity" != "$previous" ]; then
    opened=$now
    if ! { mkdir -p "$memo" && (umask 077; printf '%s %s\n' "$identity" "$opened" > "$memo/helm-wait"); }; then
      printf 'helm-waiting-on-human: could not remember the blocked observation\n' >&2
      rc=1
      return 0
    fi
  fi
  if [ "$((now - 10#$opened))" -le "$PROMPT_MAX" ]; then
    printf 'helm-waiting-on-human: blocked, not yet over 60 minutes\n'
    return 0
  fi
  alert helm-waiting-on-human "$identity-$opened" \
    'Helm waiting on a human prompt.' \
    'The helm is waiting on a human.' \
    'Check the prompt in the helm terminal.' \
    'Check the helm terminal'
}

check_prompt
check_watcher
exit "$rc"
