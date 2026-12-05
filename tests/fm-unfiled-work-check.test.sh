#!/usr/bin/env bash
# Drive the tracked Claude Stop command for the unfiled-work check beneath a
# real lock-owning process, against disposable homes only.
set -u

unset FM_SESSION_OWNER_ID FM_SESSION_OWNER_HOME FM_SESSION_OWNER_PID \
  FM_SESSION_OWNER_START FM_SESSION_OWNER_KIND

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

run_stop() {
  local dir=$1 command
  shift
  command=$(jq -er '
    [
      .hooks.Stop[]
      | .hooks[]
      | select(.type == "command")
      | select(.command | contains("/bin/fm-unfiled-work-check.sh"))
      | .command
    ]
    | if length != 1 then error("expected one unfiled-work Stop command") else .[0] end
  ' "$ROOT/.claude/settings.json") || return 1
  printf '%s\n' '{"hook_event_name":"Stop","session_id":"unfiled-work-test"}' \
    | env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_TURN_GAP_LOG -u TASKS_AXI_BACKEND \
      -u TASKS_AXI_FILE -u FM_UNFILED_WORK_GRACE -u GROK_AGENT -u GROK_HOOK_EVENT \
      HOME="$dir" CLAUDE_PROJECT_DIR="$ROOT" \
      FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" "$@" bash -c "$command"
}

case "${1:-}" in
  --guest)
    run_stop "$3"
    exit $?
    ;;
  --owner) TMP_ROOT=$2 ;;
  *)
    TMP_ROOT=$(fm_test_tmproot fm-unfiled-work-check) || exit 1
    ln -s /bin/bash "$TMP_ROOT/claude"
    "$TMP_ROOT/claude" "$0" --owner "$TMP_ROOT"
    exit $?
    ;;
esac

trap fm_test_cleanup EXIT

NOW=$(date +%s)
OLD=$((NOW - 1860))
FRESH=$((NOW - 1740))

make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/root/bin" "$dir/home/state" "$dir/home/data"
  git init -q "$dir/root" || fail "could not initialize primary fixture"
  printf '# lab\n' > "$dir/root/AGENTS.md"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  fm_touch_epoch "$((NOW - 600))" "$dir/home/state/.lock"
  cat > "$dir/home/data/backlog.md" <<'MD'
# Backlog

## In flight
- [ ] live-task - running (since 2026-12-04)
## Queued
- [ ] queued-task - waiting (since 2026-12-04) (hold: x) (hold-kind: captain)
## Done
- [x] done-task - finished (done 2026-12-04)
MD
  printf '## Archived 2026-12-01\n- [x] archived-task - old (done 2026-12-01)\n' > "$dir/home/data/done-archive.md"
  printf '%s\n' "$dir"
}

add_task_dir() {  # <dir> <id> <epoch> [file]
  local path="$1/home/data/$2"
  mkdir -p "$path"
  printf 'content\n' > "$path/${4:-brief.md}"
  fm_touch_epoch "$3" "$path/${4:-brief.md}" "$path"
}

snapshot_data() {
  (cd "$1/home/data" && find . | LC_ALL=C sort && find . -type f -exec cksum {} + | LC_ALL=C sort)
}

assert_notice_names() {  # <output> <id...>
  local out=$1 id
  shift
  printf '%s\n' "$out" | jq -se 'length == 1 and (.[0] | keys == ["systemMessage"])
    and (.[0].systemMessage | startswith("Firstmate notice: work absorbed into data/ has no backlog row after 30 minutes"))' \
    >/dev/null || fail "expected one notify-only unfiled-work notice, got: $out"
  for id in "$@"; do
    printf '%s\n' "$out" | jq -e --arg id "$id" '.systemMessage | contains($id)' >/dev/null \
      || fail "the notice must name $id, got: $out"
  done
}

log_count() {  # <dir> <id>
  grep -c "unfiled-work: id=$2 " "$1/home/state/turn-gap.log" 2>/dev/null || true
}

test_flags_unfiled_once_and_rearms_on_change() {
  local dir out before
  dir=$(make_case flag)
  add_task_dir "$dir" absorbed-scout "$OLD" report.md
  printf 'operator entry\n' > "$dir/home/state/turn-gap.log"
  before=$(snapshot_data "$dir")
  out=$(run_stop "$dir") || fail "Stop must exit 0 when it flags unfiled work"
  assert_notice_names "$out" absorbed-scout
  [ "$(head -n 1 "$dir/home/state/turn-gap.log")" = "operator entry" ] \
    || fail "the stop log must keep the operator's existing entry"
  tail -n 1 "$dir/home/state/turn-gap.log" | grep -Eq \
    '^\[[0-9T:+-]+\] unfiled-work: id=absorbed-scout files=report\.md age=18[0-9][0-9]s grace=1800s no backlog row for this data directory$' \
    || fail "the stop log must record the unfiled directory, its files, age, and grace"
  [ "$(snapshot_data "$dir")" = "$before" ] || fail "the check must not change the backlog or data files"

  out=$(run_stop "$dir") || fail "a repeat Stop must exit 0"
  [ -z "$out" ] || fail "an unchanged directory must be flagged only once, got: $out"
  [ "$(log_count "$dir" absorbed-scout)" = 1 ] || fail "an unchanged directory must log only once"

  printf 'more\n' > "$dir/home/data/absorbed-scout/notes.md"
  fm_touch_epoch "$((NOW - 5))" "$dir/home/data/absorbed-scout/notes.md"
  out=$(run_stop "$dir") || fail "Stop after a change must exit 0"
  assert_notice_names "$out" absorbed-scout
  [ "$(log_count "$dir" absorbed-scout)" = 2 ] || fail "a changed unfiled directory must re-arm the flag"
  pass "an unfiled task directory is flagged once and re-armed only by a change"
}

test_grace_and_exclusions() {
  local dir out
  dir=$(make_case exclusions)
  add_task_dir "$dir" fresh-task "$FRESH"
  add_task_dir "$dir" live-task "$OLD"
  add_task_dir "$dir" queued-task "$OLD"
  add_task_dir "$dir" done-task "$OLD" report.md
  add_task_dir "$dir" archived-task "$OLD" report.md
  add_task_dir "$dir" helm-mate "$OLD"
  printf '%s\n' '- helm-mate - owns helm work (home: /x; scope: helm; projects: none; added 2026-12-01)' \
    > "$dir/home/data/secondmates.md"
  add_task_dir "$dir" stow-receipts "$OLD" 20261201-abc.md
  mkdir -p "$dir/home/data/.hidden" && printf 'x\n' > "$dir/home/data/.hidden/brief.md"
  fm_touch_epoch "$OLD" "$dir/home/data/.hidden/brief.md"
  mkdir -p "$TMP_ROOT/elsewhere/linked-task"
  printf 'x\n' > "$TMP_ROOT/elsewhere/linked-task/brief.md"
  fm_touch_epoch "$OLD" "$TMP_ROOT/elsewhere/linked-task/brief.md"
  ln -s "$TMP_ROOT/elsewhere/linked-task" "$dir/home/data/linked-task"
  out=$(run_stop "$dir") || fail "Stop must exit 0 when nothing is unfiled"
  [ -z "$out" ] || fail "filed, fresh, secondmate, non-task, hidden, and linked directories must stay silent, got: $out"
  assert_absent "$dir/home/state/turn-gap.log" "nothing must be logged when nothing is unfiled"
  assert_absent "$dir/home/state/.unfiled-work-flagged" "nothing must be recorded when nothing is unfiled"
  pass "the grace period and backlog, archive, secondmate, and non-task exclusions hold"
}

test_filing_retires_the_flag() {
  local dir out
  dir=$(make_case filing)
  add_task_dir "$dir" later-filed "$OLD"
  out=$(run_stop "$dir") || fail "Stop must exit 0"
  assert_notice_names "$out" later-filed
  printf '%s\n' '- [ ] later-filed - filed now (since 2026-12-04)' >> "$dir/home/data/backlog.md"
  out=$(run_stop "$dir") || fail "Stop must exit 0 after filing"
  [ -z "$out" ] || fail "a filed directory must stay silent, got: $out"
  assert_absent "$dir/home/state/.unfiled-work-flagged" "filing must retire the once-only record"
  sed -i.bak '/later-filed/d' "$dir/home/data/backlog.md"
  out=$(run_stop "$dir") || fail "Stop must exit 0 after the row is removed"
  assert_notice_names "$out" later-filed
  pass "filing a directory retires its flag and a later unfiling flags it afresh"
}

test_notice_bounds_and_configured_archive() {
  local dir out i
  dir=$(make_case bounds)
  for i in 1 2 3 4 5 6 7; do add_task_dir "$dir" "bulk-$i" "$OLD"; done
  add_task_dir "$dir" custom-archived "$OLD" report.md
  printf '[markdown]\npath = "data/backlog.md"\narchive = "archive/old.md"\n' > "$dir/home/.tasks.toml"
  mkdir -p "$dir/home/archive"
  printf -- '- [x] custom-archived - old (done 2026-11-01)\n' > "$dir/home/archive/old.md"
  out=$(run_stop "$dir") || fail "Stop must exit 0"
  assert_notice_names "$out"
  printf '%s\n' "$out" | jq -e '.systemMessage | contains("and 2 more") and (contains("custom-archived") | not)' >/dev/null \
    || fail "the notice must bound its id list and honor the configured archive, got: $out"
  [ "$(grep -c 'unfiled-work: ' "$dir/home/state/turn-gap.log")" = 7 ] \
    || fail "every unfiled directory must get its own stop-log line"
  pass "one notice summarizes many directories while each gets a stop-log line"
}

test_non_markdown_backend() {
  local dir out
  dir=$(make_case adapter)
  rm -f "$dir/home/data/backlog.md" "$dir/home/data/done-archive.md"
  printf 'backend = "beads"\n' > "$dir/home/.tasks.toml"
  mkdir -p "$dir/fakebin"
  cat > "$dir/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "$1" = list ] || exit 2
printf 'count: 1\ntasks[1]{id,state,kind,repo,title}:\n  closed-bead,done,task,"-",closed\n'
SH
  chmod +x "$dir/fakebin/tasks-axi"
  add_task_dir "$dir" closed-bead "$OLD"
  add_task_dir "$dir" loose-bead "$OLD"
  out=$(run_stop "$dir" PATH="$dir/fakebin:$PATH") || fail "Stop must exit 0"
  assert_notice_names "$out" loose-bead
  printf '%s\n' "$out" | jq -e '.systemMessage | contains("closed-bead") | not' >/dev/null \
    || fail "a row the adapter lists must not be flagged, got: $out"
  pass "a non-markdown adapter's listed rows count as filed"
}

test_inert_without_backlog_or_ownership() {
  local dir out
  dir=$(make_case nobacklog)
  rm -f "$dir/home/data/backlog.md"
  add_task_dir "$dir" orphan "$OLD"
  out=$(run_stop "$dir") || fail "Stop must exit 0"
  [ -z "$out" ] || fail "a home with no backlog has nothing to compare against, got: $out"

  dir=$(make_case guest)
  add_task_dir "$dir" orphan "$OLD"
  out=$(bash -c '"$@"; rc=$?; exit "$rc"' _ "$TMP_ROOT/claude" "$0" --guest "$TMP_ROOT" "$dir") \
    || fail "the non-owner's Stop must exit 0"
  [ -z "$out" ] || fail "only the session lock owner may run the check, got: $out"
  assert_absent "$dir/home/state/turn-gap.log" "the non-owner must not log"
  pass "the check stays inert without a backlog or session ownership"
}

test_stop_log_failure_notifies() {
  local dir out
  dir=$(make_case logfail)
  add_task_dir "$dir" absorbed "$OLD"
  mkdir "$dir/home/state/turn-gap.log"
  out=$(run_stop "$dir") || fail "Stop must exit 0 when the stop log is unwritable"
  assert_notice_names "$out" absorbed
  printf '%s\n' "$out" | jq -e '.systemMessage | contains("Could not append the unfiled-work event to the stop log.")' \
    >/dev/null || fail "the notice must report the stop-log failure, got: $out"
  assert_absent "$dir/home/state/.unfiled-work-flagged" "an unlogged flag must stay re-armed"
  pass "a stop-log failure is reported and the flag stays armed"
}

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
test_flags_unfiled_once_and_rearms_on_change
test_grace_and_exclusions
test_filing_retires_the_flag
test_notice_bounds_and_configured_archive
test_non_markdown_backend
test_inert_without_backlog_or_ownership
test_stop_log_failure_notifies
