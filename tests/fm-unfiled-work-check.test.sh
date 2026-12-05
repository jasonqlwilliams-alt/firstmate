#!/usr/bin/env bash
# Drive the tracked Claude Stop command for the unfiled-work check beneath a
# real lock-owning process, against disposable homes only.
set -u

unset FM_SESSION_OWNER_ID FM_SESSION_OWNER_HOME FM_SESSION_OWNER_PID \
  FM_SESSION_OWNER_START FM_SESSION_OWNER_KIND

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REAL_DATE=$(command -v date)
run_stop() {
  local dir=$1 epoch=$2 command
  shift 2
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
    | env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_TURN_GAP_LOG -u TASKS_AXI_BACKEND \
      -u TASKS_AXI_FILE -u GROK_AGENT -u GROK_HOOK_EVENT \
      HOME="$dir" CLAUDE_PROJECT_DIR="$ROOT" PATH="$dir/fakebin:$PATH" \
      FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
      TEST_STOP_NOW="$epoch" TEST_STOP_REAL_DATE="$REAL_DATE" "$@" bash -c "$command"
}

case "${1:-}" in
  --guest)
    run_stop "$3" "$4"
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
DUE=$((NOW + 1800))

make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/root/bin" "$dir/home/state" "$dir/home/data" "$dir/fakebin"
  git init -q "$dir/root" || fail "could not initialize primary fixture"
  printf '# lab\n' > "$dir/root/AGENTS.md"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  fm_touch_epoch "$((NOW - 600))" "$dir/home/state/.lock"
  cat > "$dir/fakebin/date" <<'CLOCK'
#!/usr/bin/env bash
if [ "$*" = +%s ]; then
  printf '%s\n' "$TEST_STOP_NOW"
else
  exec "$TEST_STOP_REAL_DATE" "$@"
fi
CLOCK
  chmod +x "$dir/fakebin/date"
  cat > "$dir/home/data/backlog.md" <<'MD'
# Backlog

## In flight
- **live-task** - running (since 2026-12-04)
- [ ] flight-checkbox - running (since 2026-12-04)
## Queued
- [ ] queued-task - waiting (since 2026-12-04)
## Done(2026)
- [x] done-task - finished (done 2026-12-04)
MD
  printf '## Archived 2026-12-01\n- [x] archived-task - old (done 2026-12-01)\n' > "$dir/home/data/done-archive.md"
  printf '%s\n' "$dir"
}

stop_silently() {
  local out
  out=$(run_stop "$@" 2>&1) || fail "the unfiled-work Stop must exit 0: $out"
  assert_equals "" "$out" "the unfiled-work Stop must stay silent"
}

assert_alerts() {  # <fixture> <total alert count> [<required path>...]
  local dir=$1 count=$2 path log="$1/home/state/turn-gap.log"
  shift 2
  if [ "$count" -eq 0 ]; then
    assert_absent "$log" "the Stop unexpectedly created a log"
    return
  fi
  assert_present "$log" "missing Stop log under $dir"
  assert_equals "$count" "$(grep -c 'unfiled-work:' "$log")" "wrong alert count under $dir"
  for path in "$@"; do
    grep -Fq "path=\"$path\" " "$log" || fail "missing alert for $path"
  done
}

assert_private_log() {
  assert_equals "0600" "$(perl -e 'printf "%04o", (stat($ARGV[0]))[2] & 0777' "$1")" \
    "the stop log must be private"
}

test_clock_and_once_only() {
  local dir data log
  dir=$(make_case clock)
  data="$dir/home/data"
  log="$dir/home/state/turn-gap.log"
  mkdir "$data/absorbed-scout"
  printf 'old copied report\n' > "$data/absorbed-scout/report.md"
  printf 'old markdown artifact\n' > "$data/routing audit.md"
  if [ "$(uname -s)" = Linux ]; then
    printf '#!/usr/bin/env bash\nexit 127\n' > "$dir/fakebin/python3"
    chmod +x "$dir/fakebin/python3"
  fi
  fm_touch_epoch "$((NOW - 86400))" "$data/absorbed-scout/report.md" "$data/routing audit.md"
  stop_silently "$dir" "$NOW" FM_UNFILED_WORK_GRACE=1
  assert_alerts "$dir" 0

  printf 'revised report\n' >> "$data/absorbed-scout/report.md"
  printf 'revised artifact\n' >> "$data/routing audit.md"
  fm_touch_epoch "$((NOW + 1200))" "$data/absorbed-scout/report.md" "$data/routing audit.md"
  stop_silently "$dir" "$((DUE - 1))"
  assert_alerts "$dir" 0
  stop_silently "$dir" "$DUE" FM_UNFILED_WORK_GRACE=3600
  assert_alerts "$dir" 2 data/absorbed-scout "data/routing audit.md"
  assert_equals 2 "$(grep -c 'age=1800s$' "$log")" "alert age must use the first Stop"
  assert_private_log "$log"

  printf 'another edit\n' >> "$data/absorbed-scout/report.md"
  stop_silently "$dir" "$((DUE + 60))"
  assert_alerts "$dir" 2
  assert_equals $'old markdown artifact\nrevised artifact' "$(cat "$data/routing audit.md")" "unexpected artifact contents"
  assert_equals $'old copied report\nrevised report\nanother edit' "$(cat "$data/absorbed-scout/report.md")" "unexpected report contents"
  pass "both artifact types get one alert at 30 minutes from first observation"
}

test_markdown_sources_and_exclusions() {
  local dir data id name
  dir=$(make_case scope)
  data="$dir/home/data"
  for id in live-task flight-checkbox queued-task done-task archived-task cfg-archive default-body custom-body \
    directory-ref helm-mate draft-mate meta-mate extensions handoff remote-secondmates \
    session-handoffs .hidden indented invalid suffix prefix review "review notes" notes-example \
    done-open archived-example configured-example archived-open archived-flying archived-title-path \
    archived-body-path held-only; do
    mkdir "$data/$id"
  done
  for name in captain captain-shared learnings memory-archive note-archive projects system-state charter \
    status-report-2026-12-04 standalone file-id helm-mate; do
    printf 'content\n' > "$data/$name.md"
  done
  ln -s "$data/indented" "$data/symlink"
  printf '%s\n' '- helm-mate - charter (home: /x; scope: helm; projects: none; added 2026-12-01)' > "$data/secondmates.md"
  printf 'You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.\n' \
    > "$data/draft-mate/brief.md"
  cp "$data/draft-mate/brief.md" "$data/preamble-example.md"
  touch "$data/review.md" "$data/review.md notes.md"
  printf 'kind=secondmate\n' > "$dir/home/state/meta-mate.meta"
  cat >> "$data/backlog.md" <<'MD'
- [x] finished - inspect data/directory-ref/output.txt and data/standalone.md.
  - [ ] indented - an example, never a backlog ID
- [?] invalid - invalid checkbox
- [ ] suffix: - an invalid ID
- [ ] prefix-other - references data/prefix-more/file.md
- [x] file-id - records the standalone file by ID
- [x] longer-references - files only `data/review.md notes.md` and [the report](<data/review notes/report.md>)
- [ ] done-open - an open example under Done
## Notes
- [ ] notes-example - checkbox in an unrelated section
MD
  printf '  Archived body reference to data/default-body/archive.txt\n## Notes\n- [x] archived-example - example\n' \
    >> "$data/done-archive.md"
  printf '[ markdown ]\narchive = ""\narchive = "data/Done #1.md" # historical rows\n' > "$dir/home/.tasks.toml"
  printf '%s\n' '## Archived 2026-12-01' '- [x] cfg-archive - filed earlier' \
    '  Archive body reference to data/custom-body' '## Notes' \
    '- [x] configured-example - example' > "$data/Done #1.md"
  cat > "$dir/home/prunable.md" <<'MD'
## In flight
- **archived-flying** - In flight work
## Queued
- [ ] archived-open - title (see data/archived-title-path/report.md) (hold: waiting on data/held-only/report.md) (hold-kind: captain)
  Supporting record data/archived-body-path/report.md
MD
  (
    cd "$dir/home" || exit 1
    export HOME="$dir" TASKS_AXI_BACKEND=markdown TASKS_AXI_FILE="$dir/home/prunable.md"
    tasks-axi prune --state queued --keep 0 >/dev/null &&
      tasks-axi prune --state in_flight --keep 0 >/dev/null
  ) || fail "tasks-axi must produce both archive row types"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 12 data/indented data/invalid data/suffix data/prefix \
    data/preamble-example.md data/review.md data/review data/notes-example \
    data/done-open data/archived-example data/configured-example data/held-only
  pass "Markdown lookup respects the row grammar in the active backlog and both archives"
}

test_archive_fallback_and_backlog_relative_paths() {
  local dir data
  dir=$(make_case relocated)
  data="$dir/home/instance/records"
  mkdir -p "$data/encoded dir" "$data/relative-dir" "$data/home-relative" "$data/old-task" "$dir/.tasks-axi"
  touch "$data/encoded file.md" "$data/relative.md" "$data/unfiled.md" "$data/anchor.md" \
    "$data/query#name.md" "$data/url-only.md" "$data/wrong-alias.md" "$data/absolute.md"
  printf '[markdown]\npath = "records/wrong.md"\n' > "$dir/home/instance/.tasks.toml"
  printf "[ markdown ]\narchive = 'records/unused.md'\narchive = 'records/User History #1.md'\n" \
    > "$dir/.tasks-axi/config.toml"
  printf '## Archived 2026-12-01\n- [x] old-task - archived\n' > "$data/User History #1.md"
  cat > "$data/backlog.md" <<'MD'
## Queued
- [ ] references - files records/relative.md and [the report](records/encoded%20dir/report.md)
  Includes [encoded file](records/encoded%20file.md) and records/relative-dir/report.md.
  See [the findings](records/anchor.md#findings) and [the review](records/query%23name.md?view=full#summary).
  Older path data/wrong-alias.md and remote URL https://tracker.example/?file=records/url-only.md.
  Also see instance/records/home-relative/report.md.
MD
  printf '  The absolute address is <%s>.\n' "$data/absolute.md" >> "$data/backlog.md"
  stop_silently "$dir" "$NOW" FM_DATA_OVERRIDE="$data"
  stop_silently "$dir" "$DUE" FM_DATA_OVERRIDE="$data"
  assert_alerts "$dir" 3 instance/records/unfiled.md instance/records/url-only.md instance/records/wrong-alias.md
  pass "the user archive fallback and backlog-relative link destinations file their work"
}

test_indeterminate_archive_logs_diagnostic() {
  local dir log config scope
  for scope in project user; do
    dir=$(make_case "indeterminate-archive-$scope")
    log="$dir/home/state/turn-gap.log"
    mkdir "$dir/home/data/unfiled" "$dir/.tasks-axi"
    if [ "$scope" = project ]; then
      config="$dir/home/.tasks.toml"
    else
      config="$dir/.tasks-axi/config.toml"
    fi
    printf '[ markdown ]\narchive = "data/history.md"\narchive = " "\n' > "$config"
    stop_silently "$dir" "$NOW"
    assert_absent "$dir/home/state/.unfiled-work-seen" "an indeterminate archive must prevent timing"
    assert_present "$log" "the stop log must record why the check was skipped"
    assert_equals 1 "$(wc -l < "$log" | tr -d ' ')" "the skipped Stop must append one diagnostic"
    assert_grep 'cannot resolve the Markdown archive' "$log" "the diagnostic must name the archive lookup"
    assert_private_log "$log"
  done
  pass "an explicitly blank project or user archive records one diagnostic and skips the scan"
}

test_filing_and_disappearance_retire_seen_record() {
  local dir data
  dir=$(make_case retirement)
  data="$dir/home/data"
  mkdir "$data/later-filed" "$data/removed"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 2 data/later-filed data/removed
  printf '\n## Queued\n- [ ] later-filed - filed now\n' >> "$data/backlog.md"
  rmdir "$data/removed"
  stop_silently "$dir" "$((DUE + 1))"
  assert_absent "$dir/home/state/.unfiled-work-seen" "filing and disappearance must retire both records"

  sed -i.bak '/later-filed/d' "$data/backlog.md"
  mkdir "$data/removed"
  stop_silently "$dir" "$((DUE + 2))"
  assert_alerts "$dir" 2
  stop_silently "$dir" "$((DUE + 1802))"
  assert_alerts "$dir" 4 data/later-filed data/removed
  pass "after filing or removal, a reappearance starts a new grace period"
}

test_adapter_confirms_first_observation() {
  local dir data truncated
  dir=$(make_case adapter)
  data="$dir/home/data"
  rm "$data/backlog.md" "$data/done-archive.md"
  printf 'backend = "beads"\n' > "$dir/home/.tasks.toml"
  cat > "$dir/fakebin/tasks-axi" <<'ADAPTER'
#!/usr/bin/env bash
printf 'called\n' >> "$FM_HOME/adapter-calls"
[ "$PWD" = "$FM_HOME" ] && [ -z "${TASKS_AXI_FILE+x}" ] || exit 2
[ "$#" -eq 3 ] && [ "$1" = list ] && [ "$2" = --fields ] && [ "$3" = body,links ] || exit 2
if [ ! -f "$FM_HOME/rows" ]; then
  printf 'count: 1 of 2 total\n'
  exit 0
fi
count=$(wc -l < "$FM_HOME/rows" | tr -d ' ')
printf 'count: %s\ntasks[%s]{id,state,kind,repo,title,body,links}:\n' "$count" "$count"
cat "$FM_HOME/rows"
ADAPTER
  chmod +x "$dir/fakebin/tasks-axi"
  stop_silently "$dir" "$NOW"
  assert_absent "$dir/home/adapter-calls" "an empty scan must skip the adapter"
  mkdir "$data/closed-bead" "$data/by-link"
  touch "$data/loose-bead.md" "$data/by-body.md" "$data/by-body.md notes.md" \
    "$data/by-long-title.md" "$data/by-long-body.md"
  stop_silently "$dir" "$NOW" TASKS_AXI_FILE="$dir/other-home.md"
  assert_absent "$dir/home/state/.unfiled-work-seen" "a partial listing must never start the clock"
  cat > "$dir/home/rows" <<'ROWS'
  closed-bead,done,task,"-",closed,"",none
  linked-notes,queued,task,"-","a title, with commas","a note\n`data/by-body.md notes.md`",none
  record,queued,task,"-",body,"","report:data/by-link/report.md"
ROWS
  truncated='\n... (truncated, %s chars total - use show long-text --full to see complete text)'
  {
    printf '  long-text,queued,task,"-","%080d' 0
    printf '%s' "${truncated//%s/107}"
    printf '","%0500d' 0
    printf '%s",none\n' "${truncated//%s/526}"
  } >> "$dir/home/rows"
  stop_silently "$dir" "$NOW" TASKS_AXI_FILE="$dir/other-home.md"
  assert_absent "$dir/home/state/.unfiled-work-seen" "truncated data must never establish absence"
  assert_equals 2 "$(wc -l < "$dir/home/adapter-calls" | tr -d ' ')" "each eligible Stop must list only once"
  sed -i.bak '/long-text/d' "$dir/home/rows"
  printf '%s\n' '  complete-text,queued,task,"-",data/by-long-title.md,data/by-long-body.md,none' >> "$dir/home/rows"
  stop_silently "$dir" "$((NOW + 1))" TASKS_AXI_FILE="$dir/other-home.md"
  sed -i.bak '/closed-bead/d' "$dir/home/rows"
  stop_silently "$dir" "$DUE" TASKS_AXI_FILE="$dir/other-home.md"
  assert_alerts "$dir" 0
  stop_silently "$dir" "$((DUE + 1))" TASKS_AXI_FILE="$dir/other-home.md"
  assert_alerts "$dir" 2 data/loose-bead.md data/by-body.md
  stop_silently "$dir" "$((DUE + 1800))" TASKS_AXI_FILE="$dir/other-home.md"
  assert_alerts "$dir" 3 data/closed-bead
  pass "one uncapped home-bound listing establishes absence only from complete evidence"
}

test_adapter_timeout_logs_diagnostic() {
  local dir log
  dir=$(make_case adapter-timeout)
  log="$dir/home/state/turn-gap.log"
  printf 'backend = "beads"\n' > "$dir/home/.tasks.toml"
  mkdir "$dir/home/data/unfiled"
  cat > "$dir/fakebin/tasks-axi" <<'ADAPTER'
#!/usr/bin/env bash
printf 'called\n' >> "$FM_HOME/adapter-calls"
exec sleep 30
ADAPTER
  chmod +x "$dir/fakebin/tasks-axi"
  stop_silently "$dir" "$NOW"
  assert_absent "$dir/home/state/.unfiled-work-seen" "a timed out Stop must skip the observation update"
  assert_equals 1 "$(wc -l < "$dir/home/adapter-calls" | tr -d ' ')" "a timed out Stop must attempt one list"
  assert_present "$log" "the stop log must record the timeout"
  assert_equals 1 "$(wc -l < "$log" | tr -d ' ')" "a timed out Stop must append one diagnostic"
  assert_grep 'backlog list timed out' "$log" "the diagnostic must name the timed out lookup"
  assert_private_log "$log"
  pass "the adapter deadline skips the Stop with one private diagnostic"
}

test_effective_manual_config() {
  local dir
  dir=$(make_case effective-config)
  mkdir "$dir/config-override" "$dir/home/data/archived-task" "$dir/home/data/unfiled"
  printf 'backend = "beads"\n' > "$dir/home/.tasks.toml"
  printf 'manual\n' > "$dir/config-override/backlog-backend"
  stop_silently "$dir" "$NOW" FM_CONFIG_OVERRIDE="$dir/config-override"
  stop_silently "$dir" "$DUE" FM_CONFIG_OVERRIDE="$dir/config-override"
  assert_alerts "$dir" 1 data/unfiled
  pass "manual Markdown selection follows the effective config directory"
}

test_committed_alert_survives_interrupted_ledger_update() {
  local dir ledger
  dir=$(make_case interrupted)
  ledger="$dir/home/state/.unfiled-work-seen"
  mkdir "$dir/home/data/absorbed"
  stop_silently "$dir" "$NOW"
  cp -p "$ledger" "$dir/before-append"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 1 data/absorbed
  cp -p "$dir/before-append" "$ledger"
  stop_silently "$dir" "$((DUE + 1))"
  assert_alerts "$dir" 1 data/absorbed
  pass "an append committed before ledger publication still counts exactly once"
}

test_unavailable_sources_block_alerts() {
  local dir data
  dir=$(make_case unavailable)
  data="$dir/home/data"
  mkdir "$data/orphan" "$dir/outside"
  stop_silently "$dir" "$NOW"
  mv "$data/backlog.md" "$dir/outside/backlog.md"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 0
  ln -s "$dir/outside/backlog.md" "$data/backlog.md"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 0
  rm "$data/backlog.md"
  mv "$dir/outside/backlog.md" "$data/backlog.md"
  printf '[markdown]\narchive = "data/configured.md"\n' > "$dir/home/.tasks.toml"
  mkdir "$data/configured.md"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 0
  rmdir "$data/configured.md"
  printf '\377\n' >> "$data/done-archive.md"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 0
  rm "$data/done-archive.md"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 1 data/orphan
  pass "missing, foreign, or unreadable Markdown sources cannot establish an absence"
}

test_stop_log_is_local_and_private() {
  local dir log outside
  dir=$(make_case local-log)
  log="$dir/home/state/turn-gap.log"
  outside="$dir/other-home.log"
  mkdir "$dir/home/data/absorbed"
  printf 'external log\n' > "$outside"
  ln -s "$outside" "$log"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE" FM_TURN_GAP_LOG="$outside"
  assert_equals "external log" "$(cat "$outside")" "an external log received task details"

  rm "$log"
  printf 'operator entry\n' > "$log"
  chmod 644 "$log"
  stop_silently "$dir" "$((DUE + 1))" FM_TURN_GAP_LOG="$outside"
  assert_equals "external log" "$(cat "$outside")" "an external override received task details"
  assert_equals "operator entry" "$(head -n 1 "$log")" "the check replaced an existing log line"
  assert_alerts "$dir" 1 data/absorbed
  assert_private_log "$log"
  pass "task details stay in the private home-local stop log"
}

test_nonowner_is_inert() {
  local dir out
  dir=$(make_case guest)
  mkdir "$dir/home/data/orphan"
  stop_silently "$dir" "$NOW"
  out=$(bash -c '"$@"; rc=$?; exit "$rc"' _ "$TMP_ROOT/claude" "$0" --guest "$TMP_ROOT" "$dir" "$DUE") \
    || fail "the non-owner's Stop must exit 0"
  assert_equals "" "$out" "the non-owner must stay silent"
  assert_alerts "$dir" 0
  pass "only the lock-owning session may log overdue work"
}

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
command -v perl >/dev/null 2>&1 || fail "test host must provide perl"
test_clock_and_once_only
test_markdown_sources_and_exclusions
test_archive_fallback_and_backlog_relative_paths
test_indeterminate_archive_logs_diagnostic
test_filing_and_disappearance_retire_seen_record
test_adapter_confirms_first_observation
test_adapter_timeout_logs_diagnostic
test_effective_manual_config
test_committed_alert_survives_interrupted_ledger_update
test_unavailable_sources_block_alerts
test_stop_log_is_local_and_private
test_nonowner_is_inert
