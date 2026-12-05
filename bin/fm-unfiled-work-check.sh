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

PAYLOAD=$(cat 2>/dev/null || true)
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
[ -d "$DATA" ] && [ ! -L "${DATA%/}" ] && [ ! -L "${STATE%/}" ] || exit 0
# shellcheck source=bin/fm-wake-lib.sh
FM_WAKE_NO_MKDIR=1 . "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
fm_session_hook_owns_lock "$STATE" || exit 0
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

home=$(fm_backlog_canonical_existing "$FM_HOME") || exit 0
state=$(fm_backlog_canonical_existing "$STATE") || exit 0
data=$(fm_backlog_data_absolute "$DATA" 2>/dev/null) || exit 0
case "$state" in "$home"/*) ;; *) exit 0 ;; esac
case "$data" in "$home"/*) ;; *) exit 0 ;; esac
root=$(fm_backlog_root "$data") || exit 0
fm_backlog_config_present "$root" "$home" || exit 0
if fm_backlog_backend_manual "$home/config"; then
  export TASKS_AXI_BACKEND=markdown
fi
backend=$(fm_tasks_axi_backend "$root" 2>/dev/null) || exit 0
archive=
if [ "$backend" = markdown ]; then
  archive=$(fm_backlog_markdown_archive_file "$data" 2>/dev/null) || exit 0
fi
backlog_bound=0
fm_backlog_source_present "$data" "$data" "$root" "$home" && backlog_bound=1

secondmates=
registry="$data/secondmates.md"
if [ -e "$registry" ] || [ -L "$registry" ]; then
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
FM_HOME="$home" FM_DATA_OVERRIDE="$data" python3 "$SCRIPT_DIR/fm-unfiled-work-check.py" \
  "$state" "$now" "$backend" "$backlog_bound" "$archive" "$secondmates" 2>/dev/null
exit 0
