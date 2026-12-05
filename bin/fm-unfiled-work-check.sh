#!/usr/bin/env bash
# Notify-only Stop check for task-shaped data/<id>/ directories with no backlog row.
# The Claude primary's Stop hook runs it beside bin/fm-turn-gap-check.sh --stop.
# See docs/watcher-continuity.md#unfiled-work-alert for the contract.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="$FM_HOME/config"
GAP_LOG="${FM_TURN_GAP_LOG:-$STATE/turn-gap.log}"
LEDGER="$STATE/.unfiled-work-flagged"

GRACE=${FM_UNFILED_WORK_GRACE:-1800}
case "$GRACE" in ''|*[!0-9]*|??????????*) GRACE=1800 ;; esac
GRACE=$((10#$GRACE))
[ "$GRACE" -gt 0 ] || GRACE=1800

# Top-level files that make a data/<id>/ directory task-shaped.
TASK_FILES='brief.md launch-brief.md report.md note.md notes.md'
NOTICE_IDS_MAX=5

PAYLOAD=$(cat 2>/dev/null || true)
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
[ -d "$DATA" ] && [ ! -L "$DATA" ] || exit 0
# shellcheck source=bin/fm-wake-lib.sh
FM_WAKE_NO_MKDIR=1 . "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
fm_session_hook_owns_lock "$STATE" || exit 0
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

# Print the ids of markdown backlog rows, open or closed, in the given files.
markdown_row_ids() {
  local file
  for file in "$@"; do
    [ -f "$file" ] || continue
    LC_ALL=C sed -nE 's/^[[:space:]]*- \[[^]]\][[:space:]]+([A-Za-z0-9._-]+).*/\1/p' "$file" 2>/dev/null
  done
}

# Print the markdown archive path a home's root .tasks.toml configures, if any.
markdown_archive_from_toml() {  # <toml>
  [ -f "$1" ] || return 0
  LC_ALL=C awk '
    {
      line=$0
      sub(/[[:space:]]*#.*/, "", line)
      if (line ~ /^[[:space:]]*\[[^]]+\][[:space:]]*$/) {
        section=line
        gsub(/[[:space:]\[\]]/, "", section)
        next
      }
      if (section == "markdown" && line ~ /^[[:space:]]*archive[[:space:]]*=/) {
        sub(/^[[:space:]]*archive[[:space:]]*=[[:space:]]*/, "", line)
        sub(/[[:space:]]+$/, "", line)
        if (line ~ /^".*"$/ || line ~ /^\047.*\047$/) print substr(line, 2, length(line) - 2)
        exit
      }
    }
  ' "$1" 2>/dev/null
}

# Collect every backlog row id, open or Done, including archived Done rows.
# Returns 1 when this home keeps no readable backlog to compare against.
backlog_ids() {
  local data root backend archive out
  data=$(fm_backlog_data_absolute "$DATA" 2>/dev/null) || return 1
  root=$(fm_backlog_root "$data" 2>/dev/null) || return 1
  if fm_backlog_backend_manual "$CONFIG"; then
    backend=markdown
  else
    backend=$(fm_tasks_axi_backend "$root" 2>/dev/null) || return 1
  fi
  if [ "$backend" = markdown ]; then
    [ -f "$data/backlog.md" ] || return 1
    archive=$(markdown_archive_from_toml "$root/.tasks.toml")
    case "$archive" in
      '') archive= ;;
      /*) ;;
      *) archive="$root/$archive" ;;
    esac
    markdown_row_ids "$data/backlog.md" "$data/done-archive.md" ${archive:+"$archive"}
    return 0
  fi
  command -v tasks-axi >/dev/null 2>&1 || return 1
  out=$(FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-10} fm_backlog_row_list "$data" --limit 1000000) || return 1
  printf '%s\n' "$out" | LC_ALL=C sed -nE 's/^  ([A-Za-z0-9._-]+),.*/\1/p'
}

# Registered secondmates keep a charter brief in data/<id>/ but are never backlog items.
secondmate_ids() {
  [ -f "$DATA/secondmates.md" ] || return 0
  LC_ALL=C sed -nE 's/^- ([A-Za-z0-9._-]+) - .*/\1/p' "$DATA/secondmates.md" 2>/dev/null
}

in_list() {  # <id> <newline-list>
  case $'\n'"$2"$'\n' in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  return 1
}

known=$(backlog_ids) || exit 0
known="$known"$'\n'"$(secondmate_ids)"
ledger_old=$(cat "$LEDGER" 2>/dev/null || true)
now=$(date +%s)

ledger_new=
flagged=
flagged_count=0
log_failed=0
for dir in "$DATA"/*/; do
  dir=${dir%/}
  [ -d "$dir" ] && [ ! -L "$dir" ] || continue
  id=${dir##*/}
  case "$id" in
    .*|*[!A-Za-z0-9._-]*) continue ;;
  esac
  in_list "$id" "$known" && continue
  files=
  oldest=
  for name in $TASK_FILES; do
    [ -f "$dir/$name" ] && [ ! -L "$dir/$name" ] || continue
    files="${files:+$files,}$name"
    m=$(fm_path_mtime "$dir/$name") || continue
    if [ -z "$oldest" ] || [ "$m" -lt "$oldest" ]; then oldest=$m; fi
  done
  [ -n "$files" ] && [ -n "$oldest" ] || continue
  age=$((now - oldest))
  [ "$age" -ge "$GRACE" ] || continue

  # The signature is the newest mtime of the directory and its top-level
  # entries, so adding, removing, or rewriting a file re-arms the flag.
  sig=$(fm_path_mtime "$dir") || continue
  for entry in "$dir"/* "$dir"/.[!.]*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    m=$(fm_path_mtime "$entry") || continue
    [ "$m" -le "$sig" ] || sig=$m
  done
  if in_list "$id $sig" "$ledger_old"; then
    ledger_new="$ledger_new$id $sig"$'\n'
    continue
  fi

  if { printf '[%s] unfiled-work: id=%s files=%s age=%ss grace=%ss no backlog row for this data directory\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$id" "$files" "$age" "$GRACE" >> "$GAP_LOG"; } 2>/dev/null; then
    ledger_new="$ledger_new$id $sig"$'\n'
  else
    log_failed=1
  fi
  flagged_count=$((flagged_count + 1))
  [ "$flagged_count" -gt "$NOTICE_IDS_MAX" ] || flagged="${flagged:+$flagged, }$id"
done

# Keep only entries for directories that are still unfiled, so a directory
# filed and later unfiled again is flagged afresh.
if [ "$ledger_new" != "${ledger_old:+$ledger_old$'\n'}" ]; then
  umask 077
  if [ -z "$ledger_new" ]; then
    rm -f "$LEDGER" 2>/dev/null
  else
    tmp="$LEDGER.tmp.$$"
    if printf '%s' "$ledger_new" > "$tmp" 2>/dev/null; then
      mv -f "$tmp" "$LEDGER" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    else
      rm -f "$tmp" 2>/dev/null
    fi
  fi
fi

[ "$flagged_count" -gt 0 ] || exit 0
more=
[ "$flagged_count" -le "$NOTICE_IDS_MAX" ] || more=" and $((flagged_count - NOTICE_IDS_MAX)) more"
if [ $((GRACE % 60)) -eq 0 ]; then span="$((GRACE / 60)) minutes"; else span="$GRACE seconds"; fi
msg="work absorbed into data/ has no backlog row after ${span}: ${flagged}${more}. File it on the backlog or note why it stays off."
if [ "$log_failed" -eq 1 ]; then
  msg="$msg Could not append the unfiled-work event to the stop log."
fi
printf '{"systemMessage":"Firstmate notice: %s"}\n' "$msg"
exit 0
