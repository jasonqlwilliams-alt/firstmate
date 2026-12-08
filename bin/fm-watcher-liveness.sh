#!/usr/bin/env bash
# fm-watcher-liveness.sh - outside-the-helm check that a home's main watcher is
# alive and its helm is not stuck on a human card.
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
#   human card    the helm has waited on an AskUserQuestion, or another prompt
#                 only a human can answer, for more than 60 minutes.
#                 bin/fm_helm_transcript.py owns how that is recognized.
#
# One outage alerts once. The last alerted episode is remembered in
# ${XDG_STATE_HOME:-~/.local/state}/firstmate-watcher-liveness: the beacon time
# names a watcher outage, and the helm session plus the time it began waiting
# names a card. A new beat or a new card is a new episode. An alert that was not delivered is not remembered, so
# the next tick tries again.
#
# Environment:
#   FM_LIVENESS_NOW  epoch seconds to use as the current time, for replays.
#
# Exit: 0 every check ran and every due alert is delivered, 1 a check could not
# run or an alert was not delivered (the reason is on stderr), 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BEACON_MAX=840
CARD_MAX=3600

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
home=$(cd "$home" 2>/dev/null && pwd) || fail_usage "the home does not exist"
[ -d "$home/state" ] || fail_usage "the home has no state directory"

now=${FM_LIVENESS_NOW:-$(date +%s)}
case "$now" in ''|*[!0-9]*) fail_usage "FM_LIVENESS_NOW must be epoch seconds" ;; esac

memo="${XDG_STATE_HOME:-$HOME/.local/state}/firstmate-watcher-liveness"
case "$memo/" in "$home"/*) fail_usage "the alert memory must be outside the checked home" ;; esac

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
    beat=never
    since='it has left no beat at all'
  fi
  alert watcher-down "$beat" \
    "No healthy main watcher: $since." \
    'Wakes, inbox notes and worker events are not reaching the helm.' \
    'Open the helm terminal and see what is holding its turn open.' \
    'Check the helm terminal'
}

check_card() {
  local found id opened header
  if ! found=$(python3 "$SCRIPT_DIR/fm_helm_transcript.py" open-card --home "$home"); then
    printf 'helm-card: could not check for an open human card\n' >&2
    rc=1
    return 0
  fi
  if [ -z "$found" ]; then
    rm -f -- "${memo:?}/helm-card"
    printf 'helm-card: no open card\n'
    return 0
  fi
  IFS=$'\t' read -r id opened header <<< "$found"
  if [ "$((now - opened))" -le "$CARD_MAX" ]; then
    printf 'helm-card: open, not yet 60 minutes\n'
    return 0
  fi
  alert helm-card "$id" \
    "Helm blocked on a human card${header:+ ($header)} since $(pacific "$opened"), $(((now - opened) / 60)) minutes ago." \
    'The helm turn cannot end until that card is answered.' \
    'Answer the open card in the helm terminal.' \
    'Answer the card in the helm terminal'
}

check_watcher
check_card
exit "$rc"
