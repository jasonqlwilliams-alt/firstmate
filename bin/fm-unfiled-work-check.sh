#!/usr/bin/env bash
# Stop-log check for work in data/ that has no backlog item after 30 minutes.
# The Claude primary's Stop hook runs it beside bin/fm-turn-gap-check.sh --stop.
# See docs/watcher-continuity.md#unfiled-work-alert for the contract.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
case "${1:-}" in
  --publish|--release-publication)
    [ "$#" -ge 2 ] || exit 1
    FM_STATE_OVERRIDE=$2
    # shellcheck source=bin/fm-wake-lib.sh
    FM_WAKE_NO_MKDIR=1 . "$SCRIPT_DIR/fm-wake-lib.sh"
    claim="$STATE/.lock.acquire"
    if [ "$1" = --release-publication ]; then
      fm_lock_release "$claim"
      exit $?
    fi
    [ "$#" -eq 7 ] || exit 1
    fm_lock_try_acquire "$claim" || exit 0
    if ! { fm_session_lock_matches_generation "$STATE" "$4" "$5" \
        && [ "$FM_SESSION_LOCK_START" = "$6" ] \
        && fm_session_lock_start_matches "$4" "$7"; }; then
      fm_lock_release "$claim"
      exit 0
    fi
    exec perl "$SCRIPT_DIR/fm-unfiled-work-check.pl" --publish "$STATE" "$3"
    ;;
esac

PAYLOAD=$(cat 2>/dev/null || true)
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
[ ! -L "${STATE%/}" ] || exit 0
# shellcheck source=bin/fm-wake-lib.sh
FM_WAKE_NO_MKDIR=1 . "$SCRIPT_DIR/fm-wake-lib.sh"
fm_session_hook_owns_lock "$STATE" || exit 0
owner_pid=$FM_SESSION_LOCK_PID
owner_generation=$FM_SESSION_LOCK_GENERATION
owner_recorded_start=$FM_SESSION_LOCK_START
owner_start=$owner_recorded_start
if [ -z "$owner_start" ]; then
  owner_start=$(fm_pid_start_time "$owner_pid") || exit 0
fi
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

home=$(fm_backlog_canonical_existing "$FM_HOME") || exit 0
state=$(fm_backlog_canonical_existing "$STATE") || exit 0
case "$state" in "$home"/*) ;; *) exit 0 ;; esac
data=
if [ ! -L "${DATA%/}" ]; then
  data=$(fm_backlog_data_absolute "$DATA" 2>/dev/null) || data=
  case "$data" in "$home"/*) ;; *) data= ;; esac
fi
root=
backend=
if [ -n "$data" ] && root=$(fm_backlog_root "$data") && fm_backlog_config_present "$root" "$home"; then
  if fm_backlog_backend_manual "${FM_CONFIG_OVERRIDE:-$home/config}"; then
    export TASKS_AXI_BACKEND=markdown
  fi
  backend=$(fm_tasks_axi_backend "$root" 2>/dev/null) || backend=
fi
backlog_bound=0
if [ "$backend" = markdown ] && fm_backlog_source_present "$data" "$data" "$root" "$home"; then
  backlog_bound=1
fi

secondmates=
registry="$data/secondmates.md"
if [ "$backlog_bound" = 1 ] && { [ -e "$registry" ] || [ -L "$registry" ]; }; then
  [ -f "$registry" ] && [ ! -L "$registry" ] && [ -r "$registry" ] || exit 0
  secondmates=$(
    while IFS= read -r line || [ -n "$line" ]; do
      if secondmate_registry_parse_line "$line"; then
        printf '%s\n' "$SECONDMATE_REGISTRY_ID"
      fi
    done < "$registry"
  ) || exit 0
fi

umask 077
lock="$state/.unfiled-work-seen.lock"
fm_lock_try_acquire "$lock" 2>/dev/null || exit 0
trap 'fm_lock_release "$lock" 2>/dev/null' EXIT
now=$(date +%s) || exit 0
FM_HOME="$home" FM_DATA_OVERRIDE="$data" perl "$SCRIPT_DIR/fm-unfiled-work-check.pl" \
  scan "$state" "$now" "$root" "$backend" "$backlog_bound" "$secondmates" \
  "$owner_pid" "$owner_generation" "$owner_recorded_start" "$owner_start" 2>/dev/null
exit 0
