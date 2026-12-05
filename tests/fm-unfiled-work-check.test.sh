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

run_guest_publish() {
  local dir=$1 epoch=$2 mode=$3 owner_pid=$4 owner_start=$5
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state"
  if [ "$mode" = shell ]; then
    "$ROOT/bin/fm-unfiled-work-check.sh" --publish "$FM_STATE_OVERRIDE" "$epoch" "$owner_pid" "" "" "$owner_start"
    return $?
  fi
  (
    # shellcheck source=bin/fm-wake-lib.sh
    FM_WAKE_NO_MKDIR=1 . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$FM_STATE_OVERRIDE/.lock.acquire" || exit 1
    exec perl "$ROOT/bin/fm-unfiled-work-check.pl" --publish "$FM_STATE_OVERRIDE" "$epoch" "$owner_pid" "" "" "$owner_start"
  )
}

case "${1:-}" in
  --guest)
    run_stop "$3" "$4"
    exit $?
    ;;
  --guest-publish)
    run_guest_publish "$2" "$3" "$4" "$5" "$6"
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
  if [ "${TEST_STOP_REPLACE_OWNER:-}" = 1 ]; then
    printf '%s\n' "$PPID" > "$FM_HOME/state/.replacement-owner"
    mv "$FM_HOME/state/.replacement-owner" "$FM_HOME/state/.lock"
  fi
  printf '%s\n' "$TEST_STOP_NOW"
else
  exec "$TEST_STOP_REAL_DATE" "$@"
fi
CLOCK
  chmod +x "$dir/fakebin/date"
  cat > "$dir/home/data/backlog.md" <<'MD'
# Backlog

## In flight
*   **live-task**   -   running (since 2026-12-04)
- [ ] flight-checkbox - running (since 2026-12-04)
## Queued
- [ ] queued-task - waiting (since 2026-12-04)
## Done(2026)
*  [X]   done-task   -  finished (done 2026-12-04)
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
    archived-body-path held-only archive-edge active-title active-hold-first active-hold-last \
    active-edge-first active-edge-last done-checklist archive-default-open _audit _flying _archived \
    -dash underscore-edge emphasized-default emphasized-configured "literal*" unmatched-emphasis unicode-archive-dir \
    adjacent-configured emphasis-dir; do
    mkdir "$data/$id"
  done
  for name in captain captain-shared learnings memory-archive note-archive projects system-state charter \
    status-report-2026-12-04 standalone file-id helm-mate bold-reference italic_reference \
    unicode-prefix unicode-punctuation unicode-configured adjacent-bold vendor-literal vendor-configured \
    vendor-single; do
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
## Done checklist
* [X] done-checklist - checked example in an unrelated section
## Notes
- [ ] notes-example - checkbox in an unrelated section
## Queued
- [ ] annotated-before - actual title data/active-title/report.md (hold: data/active-hold-first/report.md) (hold-kind: captain) blocked-by: rollout - see data/active-edge-last/report.md
- [ ] annotated-after - another title blocked-by: rollout - see data/active-edge-first/report.md (hold: data/active-hold-last/report.md) (hold-kind: captain)
- [ ] _audit - filed by its exact ID
- [ ] -dash - another valid task ID
- [ ] dependency-example - deployment prep blocked-by: _prep - see data/underscore-edge/report.md
- [ ] unicode-boundary - compare 旧data/unicode-prefix.md with the actual file —data/unicode-punctuation.md.
- [ ] emphasized-references - see **data/bold-reference.md** and **data/literal\*/report.md**
  参照**data/adjacent-bold.md**。
  A vendor path is literal: `vendor/foo**data/vendor-literal.md**`.
  Supporting record _data/italic_reference.md_ and unpaired marker data/unmatched-emphasis__.
## In flight
- **_flying** - in flight
MD
  printf '%s\n' '  Archived body references to data/default-body/archive.txt and 参照*data/emphasized-default/archive.txt*。' \
    '*  [ ]  archive-default-open  -  archived queued work' \
    '- [x] _archived - archived work' \
    '- [x] archived-annotation - past work blocked-by: rollout - see data/archive-edge/report.md' \
    '  An unrelated path is 旧data/unicode-archive-dir/report.md.' \
    '  Also see vendor/*data/emphasis-dir/report.md* and "vendor/foo*data/emphasis-dir/report.md*".' \
    '## Notes' '- [x] archived-example - example' \
    >> "$data/done-archive.md"
  printf '[ markdown ]\narchive = ""\narchive = "data/Done #1.md " # historical rows\n' > "$dir/home/.tasks.toml"
  printf '%s\n' '## Archived 2026-12-01' '*  [X]  cfg-archive  -  filed earlier' \
    '  Archive body references to data/custom-body and __data/emphasized-configured/archive.txt__' \
    '  An unrelated path is édata/unicode-configured.md. 参照***data/adjacent-configured/report.md***。' \
    '  The separate vendor path is <vendor/foo***data/vendor-configured.md***>.' \
    "  A single-quoted vendor path is 'vendor/foo**data/vendor-single.md**'." '## Notes' \
    '- [x] configured-example - example' > "$data/Done #1.md "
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
  assert_alerts "$dir" 27 data/indented data/invalid data/suffix data/prefix \
    data/preamble-example.md data/review.md data/review data/notes-example \
    data/done-open data/done-checklist data/archived-example data/configured-example data/held-only data/archive-edge \
    data/active-hold-first data/active-hold-last data/active-edge-first data/active-edge-last data/underscore-edge \
    data/unmatched-emphasis data/unicode-prefix.md data/unicode-archive-dir data/unicode-configured.md \
    data/vendor-literal.md data/emphasis-dir data/vendor-configured.md data/vendor-single.md
  pass "Markdown lookup respects the row grammar in the active backlog and both archives"
}

test_archive_fallback_and_backlog_relative_paths() {
  local dir data
  dir=$(make_case relocated)
  data="$dir/home/instance/records"
  mkdir -p "$data/encoded dir" "$data/relative-dir" "$data/old-task" "$dir/.tasks-axi"
  mkdir "$data/audit" "$data/audit(v2)" "$data/audit((v3))" "$data/plain" "$data/plain(v2)" \
    "$data/comma" "$data/ready!" "$data/report" "$data/unlinked" \
    "$data/home-relative" "$data/home-relative-quoted" "$data/home-relative-link" \
    "$data/valid-parent" "$data/missing-parent" "$data/symlink-parent" "$dir/link-target"
  ln -s "$dir/link-target" "$data/link"
  touch "$data/encoded file.md" "$data/relative.md" "$data/unfiled.md" "$data/anchor.md" \
    "$data/query#name.md" "$data/url-only.md" "$data/link-title-only.md" "$data/wrong-alias.md" "$data/absolute.md" \
    "$data/results(v2).md" "$data/plain-report(v2).md" "$data/comma,final.md" \
    "$data/report[draft].md" "$data/angle>report.md" "$data/bare[draft].md" "$data/nested([draft]).md"
  printf '[markdown]\npath = "records/wrong.md"\n' > "$dir/home/instance/.tasks.toml"
  cat > "$dir/user-config.toml" <<'TOML'
[ markdown ]
archive = 'records/unused.md'
archive = 'records/relative-dir/../User History \u0020 #1.md '
TOML
  ln -s "$dir/user-config.toml" "$dir/.tasks-axi/config.toml"
  printf '## Archived 2026-12-01\n- [x] old-task - archived\n' > "$data/"'User History \u0020 #1.md '
  cat > "$data/backlog.md" <<'MD'
## Queued
- [ ] references - files [records/relative.md](records/relative.md) and [the report](records/encoded%20dir/report.md)
  Includes [encoded file](records/encoded%20file.md) and records/relative-dir/report.md.
  See [[records/anchor.md]](records/anchor.md#findings "records/link-title-only.md") and [the review](records/query%23name.md?view=full#summary).
  Older path data/wrong-alias.md and remote URL https://tracker.example/?file=records/url-only.md.
  The remote link [records/url-only.md](https://tracker.example/?file=records/url-only.md) is also unrelated.
  These paths point elsewhere: instance/records/home-relative/report.md,
  "instance/records/home-relative-quoted/report.md", and [report](instance/records/home-relative-link/report.md).
  See [the audit](records/audit(v2)/report.md#findings) and [the nested audit](records/audit((v3))/report.md).
  The [results](records/results\(v2\).md) are available.
  The bare references are records/plain(v2)/report.md and records/plain-report(v2).md.
  See [report](records/report\[draft\].md), [angle](<records/angle\>report.md>), and [nested](records/nested(\[draft\]).md).
  See also records/bare\[draft\].md and the missing records/unlinked\].
  See records/relative-dir/../valid-parent/report.md.
  These do not resolve locally: records/missing/../missing-parent/report.md and records/link/../symlink-parent/report.md.
  See records/comma,final.md. Related material lives at records/ready!.
MD
  printf '  The absolute address is <%s>.\n' "$data/absolute.md" >> "$data/backlog.md"
  stop_silently "$dir" "$NOW" FM_DATA_OVERRIDE="$data"
  stop_silently "$dir" "$DUE" FM_DATA_OVERRIDE="$data"
  assert_alerts "$dir" 14 instance/records/unfiled.md instance/records/url-only.md instance/records/link-title-only.md \
    instance/records/wrong-alias.md instance/records/audit instance/records/plain \
    instance/records/missing-parent instance/records/symlink-parent instance/records/comma \
    instance/records/report instance/records/unlinked instance/records/home-relative \
    instance/records/home-relative-quoted instance/records/home-relative-link
  pass "symlinked user config selects the archive and complete home-local paths file their work"
}

test_escaped_archive_settings_preserve_alerts() {
  local dir scope config archive
  for scope in project user; do
    dir=$(make_case "escaped-archive-$scope")
    archive="$dir/home/data/"'History "Notes"\📁.md'
    mkdir "$dir/home/data/archived-report" "$dir/home/data/unfiled-report" "$dir/.tasks-axi"
    if [ "$scope" = project ]; then
      config="$dir/home/.tasks.toml"
    else
      config="$dir/.tasks-axi/config.toml"
    fi
    cat > "$config" <<'TOML'
[markdown]
archive = "data/History\u0020\"Notes\"\\\U0001F4C1.md"
TOML
    printf '## Archived 2026-12-01\n- [x] archived-report - filed earlier\n' > "$archive"
    stop_silently "$dir" "$NOW"
    assert_alerts "$dir" 0
    stop_silently "$dir" "$DUE"
    assert_alerts "$dir" 1 data/unfiled-report
  done
  pass "escaped project and user archive paths preserve overdue alerts"
}

test_path_matching_follows_volume_case_rules() {
  local dir data alias_dir archive_root
  dir=$(make_case 'case-aliases-Équipe')
  alias_dir="${dir%/*}/case-aliases-équipe"
  data="$dir/home/data"
  mkdir "$data/Bundle" "$data/CaseID" "$data/SymlinkTarget" "$data/archive-filed"
  touch "$data/Report.md" "$data/Bare.md" "$data/Absolute.md" "$data/Default-Report.md" \
    "$data/Résumé.md" "$data/Already-Filed.md" "$data/Déjà.md"
  ln "$data/Résumé.md" "$data/Unlinked.md"
  ln -s "$data/SymlinkTarget" "$data/MixedLink"
  mv "$data/done-archive.md" "$data/.archive-case"
  mv "$data/.archive-case" "$data/Done-Archive.md"
  {
    cat <<'MD'
## Queued
- [ ] caseid - an ID with different case
- [ ] path-aliases - [report](DATA/report.md) and DATA/bare.md.
  A descendant [of the bundle](DATA/bundle/missing.md) and [a symlink](DATA/mixedlink/report.md).
  Also [a named hard link](DATA/résum%C3%A9.md) and data/Already-Filed.md.
MD
    printf '  See <%s/HOME/DATA/absolute.md>.\n' "$alias_dir"
    printf '  See "%s/home/data/Déjà.md".\n' "$dir"
  } >> "$data/backlog.md"
  printf '%s\n' '  See [the default archive report](DATA/default-report.md).' >> "$data/Done-Archive.md"
  archive_root="$dir/home"
  [ ! -d "$alias_dir" ] || archive_root="$alias_dir/HOME"
  printf '[markdown]\narchive = "%s/DATA/history.md"\n' "$archive_root" > "$dir/home/.tasks.toml"
  printf '## Archived 2026-12-01\n- [x] archive-filed - archived\n' > "$data/History.md"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE"
  if [ -f "$data/report.md" ]; then
    assert_alerts "$dir" 3 data/CaseID data/SymlinkTarget data/Unlinked.md
    pass "case-insensitive paths use on-disk names across references and archives"
  else
    assert_alerts "$dir" 12 data/CaseID data/SymlinkTarget data/Unlinked.md data/Report.md data/Bare.md \
      data/Bundle data/Absolute.md data/Default-Report.md data/History.md data/Done-Archive.md \
      'data/R\u00e9sum\u00e9.md' data/archive-filed
    pass "case-sensitive paths and IDs retain their distinct spellings"
  fi
}

test_configured_home_alias_resolves_filing_evidence() {
  local layout=$1 dir data alias_parent configured_home case_variant separate_link=
  dir=$(make_case "configured-home-alias-$layout")
  data="$dir/home/data"
  alias_parent="$dir"
  if [ "$layout" = nested ]; then
    alias_parent="$dir/home"
  fi
  configured_home="$alias_parent/packet-link"
  ln -s "$dir/home" "$configured_home"
  case_variant="$alias_parent/Packet-Link"
  if [ ! -L "$case_variant" ]; then
    ln -P "$configured_home" "$case_variant" || fail "could not create a second spelling of the same symlink"
    separate_link="$alias_parent/PACKET-LINK"
    ln -s "$dir/home" "$separate_link"
  fi
  mkdir "$data/archive-filed" "$data/symlink-target" "$dir/.tasks-axi"
  ln -s symlink-target "$data/linked-dir"
  touch "$data/bare.md" "$data/code.md" "$data/double.md" "$data/single.md" \
    "$data/angle.md" "$data/link.md" "$data/unfiled.md"
  {
    # shellcheck disable=SC2016 # Keep the Markdown backticks literal.
    printf '\n## Queued\n- [ ] alias-paths - See %s/data/bare.md and `%s/data/code.md`.\n' "$case_variant" "$case_variant"
    printf '  Also see "%s/data/double.md", \047%s/data/single.md\047, and <%s/data/angle.md>.\n' \
      "$case_variant" "$case_variant" "$case_variant"
    printf '  See [the link](%s/data/link.md) and [the symlink](%s/data/linked-dir/report.md).\n' \
      "$case_variant" "$case_variant"
    printf '  This reference steps outside the home: [outside](%s/../home/data/unfiled.md).\n' "$case_variant"
    if [ -n "$separate_link" ]; then
      printf '  This link uses a separate symlink: [other](%s/data/unfiled.md).\n' "$separate_link"
    fi
  } >> "$data/backlog.md"
  printf '[markdown]\narchive = "%s/data/history.md"\n' "$case_variant" > "$dir/home/.tasks.toml"
  printf '## Archived 2026-12-01\n- [x] archive-filed - archived\n' > "$data/history.md"
  stop_silently "$dir" "$NOW" FM_HOME="$configured_home"
  assert_alerts "$dir" 0
  mv "$dir/home/.tasks.toml" "$dir/.tasks-axi/config.toml"
  stop_silently "$dir" "$DUE" FM_HOME="$configured_home"
  assert_alerts "$dir" 2 data/unfiled.md data/symlink-target
  pass "$layout home aliases resolve filing references and both archive settings"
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

test_full_markdown_rows_leave_unrelated_alerts_enabled() {
  local dir data
  dir=$(make_case long-markdown)
  data="$dir/home/data"
  touch "$data/by-long-title.md" "$data/by-long-body.md" "$data/unrelated.md"
  printf '\n## Queued\n- [ ] long-text - %090d data/by-long-title.md\n  %0520d data/by-long-body.md\n' \
    0 0 >> "$data/backlog.md"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 1 data/unrelated.md
  pass "the full Markdown title and body file their references while unrelated work ages"
}

test_code_examples_leave_alerts_enabled() {
  local dir data
  dir=$(make_case fenced-markdown)
  data="$dir/home/data"
  mkdir "$data/backlog-example" "$data/default-example" "$data/configured-example" \
    "$data/queued-after-fence" "$data/archived-after-fence" "$data/configured-filed" "$data/indented-folder"
  touch "$data/backlog-path.md" "$data/default-path.md" "$data/configured-path.md" \
    "$data/body-example.md" "$data/after-body.md" "$data/after-default.md" "$data/after-configured.md" \
    "$data/backlog-quoted.md" "$data/default-quoted.md" "$data/configured-quoted.md" \
    "$data/backlog-indented.md" "$data/default-indented.md" "$data/configured-indented.md" \
    "$data/deep-prose.md" "$data/after-indented-code.md" "$data/lazy-quote.md" \
    "$data/after-heading-code.md" "$data/after-break-code.md" "$data/after-setext-code.md" \
    "$data/after-quote-code.md" "$data/after-fence-code.md"
  cat >> "$data/backlog.md" <<'MD'
## Queued

    ```markdown

````markdown
```
~~~
```` still an example
    ````
- [ ] backlog-example - See [the example](data/backlog-path.md).
## Notes
`````
- ```sh
  echo "A list fence without an explicit closer"
- [ ] queued-after-fence - An actual task after a fenced example
- [ ] body - An actual task with a fenced example in its body
  ~~~markdown
  > ~~~
  See [the example](data/body-example.md).
  ~~~
      cat data/after-fence-code.md
  - An example from a list
      > > ~~~markdown
      > > > ~~~
      > >     ~~~
      > > See [the quoted example](data/backlog-quoted.md).
      > > ~~~
  See [a filed report](data/after-body.md).
      This paragraph continues with [a filed report](data/deep-prose.md).

      ~~~sh
      cat data/backlog-indented.md
      ~~~

      cat data/indented-folder/report.md
  See [a filed report](data/after-indented-code.md).
  ### Shell example
      cat data/after-heading-code.md
MD
  cat >> "$data/done-archive.md" <<'MD'
 ~~~markdown
	~~~
- [x] default-example - See data/default-path.md.
 ~~~
- [x] archived-after-fence - An actual archived task
  1. > ```
     > See data/default-quoted.md.
  See data/after-default.md.
  > Shell example:
  >
  >     cat data/default-indented.md
  > * * *
  >     cat data/after-break-code.md
MD
  printf '[markdown]\narchive = "data/history.md"\n' > "$dir/home/.tasks.toml"
  cat > "$data/history.md" <<'MD'
## Archived 2026-12-01
- [x] configured-filed - An actual archived task before an unclosed fence
  > + ~~~
  >   See `data/configured-quoted.md`.
  > See [a filed report](data/after-configured.md).
      The quoted paragraph continues with [a filed report](data/lazy-quote.md).
  > ### Shell example
      cat data/after-quote-code.md
  Another shell example
  =====================
      cat data/after-setext-code.md

		cat data/configured-indented.md
```
- [x] configured-example - See `data/configured-path.md`.
MD
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 19 data/backlog-example data/backlog-path.md data/body-example.md \
    data/default-example data/default-path.md data/configured-example data/configured-path.md \
    data/backlog-quoted.md data/default-quoted.md data/configured-quoted.md \
    data/backlog-indented.md data/indented-folder data/default-indented.md data/configured-indented.md \
    data/after-heading-code.md data/after-break-code.md data/after-setext-code.md \
    data/after-quote-code.md data/after-fence-code.md
  pass "fenced and indented code in the backlog and archives cannot file work"
}

test_long_artifact_names_leave_alerts_enabled() {
  local dir data long_directory long_markdown
  dir=$(make_case long-artifact-names)
  data="$dir/home/data"
  long_directory=$(printf '%0255d' 0)
  long_markdown=$(printf '%0252d.md' 0)
  mkdir "$data/$long_directory" || fail "could not create long directory fixture"
  touch "$data/$long_markdown" "$data/ordinary.md" || fail "could not create Markdown fixtures"
  stop_silently "$dir" "$NOW"
  assert_alerts "$dir" 0
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 3 "data/$long_directory" "data/$long_markdown" data/ordinary.md
  pass "artifacts with filesystem-length names and their siblings all age and alert"
}

test_non_utf8_artifact_names_leave_alerts_enabled() {
  local dir data
  dir=$(make_case non-utf8-artifact-names)
  data="$dir/home/data"
  mkdir "$data/"$'directory-\377' || fail "could not create non-UTF-8 directory fixture"
  touch "$data/"$'report-\377.md' "$data/ordinary.md" || fail "could not create Markdown fixtures"
  stop_silently "$dir" "$NOW"
  assert_alerts "$dir" 0
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 1 data/ordinary.md
  pass "non-UTF-8 filenames leave ordinary work eligible for alerts"
}

test_unsupported_backend_does_not_query_or_time_work() {
  local dir log
  dir=$(make_case unsupported)
  log="$dir/home/state/turn-gap.log"
  printf 'partially written diagnostic' > "$log"
  chmod 600 "$log"
  printf 'backend = "beads"\n' > "$dir/home/.tasks.toml"
  cat > "$dir/fakebin/tasks-axi" <<'ADAPTER'
#!/usr/bin/env bash
printf 'called\n' >> "$FM_HOME/adapter-calls"
exit 2
ADAPTER
  chmod +x "$dir/fakebin/tasks-axi"
  stop_silently "$dir" "$NOW"
  mkdir "$dir/home/data/unfiled"
  stop_silently "$dir" "$DUE"
  assert_absent "$dir/home/adapter-calls" "the hook must not query an unsupported backend"
  assert_absent "$dir/home/state/.unfiled-work-seen" "the hook must not time work with an unsupported backend"
  assert_present "$log" "the hook must log why it skipped the unsupported backend"
  assert_equals 3 "$(wc -l < "$log" | tr -d ' ')" "each skipped Stop must append one diagnostic after the partial line"
  assert_equals 2 "$(grep -Ec '^\[[^]]+\] unfiled-work check skipped: unsupported backlog backend$' "$log")" \
    "each diagnostic must have its own complete log line"
  assert_private_log "$log"
  pass "an unsupported backend receives one diagnostic per Stop and no adapter queries"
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
  local dir ledger log alert_record inbox
  dir=$(make_case interrupted)
  ledger="$dir/home/state/.unfiled-work-seen"
  log="$dir/home/state/turn-gap.log"
  inbox="$dir/inbox/new"
  alert_record='^\[[^]]+\] unfiled-work: path="data/(absorbed|later)" first_seen=[0-9]+ age=[0-9]+s( packet=pending)?$'
  mkdir "$dir/home/data/absorbed" "$dir/home/config"
  printf '%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  stop_silently "$dir" "$NOW"
  mkdir "$dir/home/data/later"
  stop_silently "$dir" "$((NOW + 1))"
  cp -p "$ledger" "$dir/before-append"
  printf '[2026-12-04T00:00:00+0000] unfiled-work: path="data/absorbed" first_seen=%s age=1800s' "$NOW" > "$log"
  chmod 600 "$log"
  stop_silently "$dir" "$DUE"
  assert_equals 1 "$(grep -Ec "$alert_record" "$log")" "retry must write exactly one complete alert after the short append"
  mkdir -p "$inbox"
  cp -p "$dir/before-append" "$ledger"
  stop_silently "$dir" "$((DUE + 1))"
  assert_equals 2 "$(grep -Ec "$alert_record" "$log")" "replay must recover the retried alert and append only newly overdue work"
  assert_equals 1 "$(grep -Ec '^\[[^]]+\] unfiled-work: path="data/absorbed" .*age=[0-9]+s( packet=pending)?$' "$log")" \
    "the partially written alert must not be counted or logged twice"
  assert_equals 1 "$(grep -Ec '^\[[^]]+\] unfiled-work: path="data/later" .*age=[0-9]+s( packet=pending)?$' "$log")" \
    "newly overdue work must appear once"
  assert_equals 2 "$(packet_count "$inbox")" "replayed and newly appended alerts must both reach Eleusis"
  pass "a Stop separates a short append and replays the completed retry exactly once"
}

test_unavailable_sources_block_alerts() {
  local dir data ledger log
  dir=$(make_case unavailable)
  data="$dir/home/data"
  ledger="$dir/home/state/.unfiled-work-seen"
  log="$dir/home/state/turn-gap.log"
  mkdir "$data/orphan" "$dir/outside"
  stop_silently "$dir" "$NOW"
  cp "$ledger" "$dir/before-unavailable"
  stop_silently "$dir" "$DUE" FM_DATA_OVERRIDE="$dir/outside"
  stop_silently "$dir" "$DUE" FM_DATA_OVERRIDE="$dir/missing-data"
  mv "$data/backlog.md" "$dir/outside/backlog.md"
  stop_silently "$dir" "$DUE"
  ln -s "$dir/outside/backlog.md" "$data/backlog.md"
  stop_silently "$dir" "$DUE"
  rm "$data/backlog.md"
  mv "$dir/outside/backlog.md" "$data/backlog.md"
  ln -s "$dir/outside" "$dir/home/archive-dir"
  printf '[markdown]\narchive = "archive-dir/not-created.md"\n' > "$dir/home/.tasks.toml"
  stop_silently "$dir" "$DUE"
  printf '## Archived 2026-12-04\n- [x] orphan - archive reached only after erasing a path component\n' > "$data/history.md"
  printf '[markdown]\narchive = "data/absent/../history.md"\n' > "$dir/home/.tasks.toml"
  stop_silently "$dir" "$DUE"
  printf '[markdown]\narchive = "archive-dir/../data/history.md"\n' > "$dir/home/.tasks.toml"
  stop_silently "$dir" "$DUE"
  rm "$data/history.md"
  printf '[markdown]\narchive = "data/configured.md"\n' > "$dir/home/.tasks.toml"
  mkdir "$data/configured.md"
  stop_silently "$dir" "$DUE"
  rmdir "$data/configured.md"
  printf '\377\n' >> "$data/done-archive.md"
  stop_silently "$dir" "$DUE"
  assert_equals 9 "$(grep -c 'unfiled-work check skipped:' "$log")" "each unavailable source must produce one diagnostic"
  assert_equals 9 "$(wc -l < "$log" | tr -d ' ')" "an unavailable source must not produce an alert"
  cmp "$ledger" "$dir/before-unavailable" || fail "an unavailable source changed the observation ledger"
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
  exec 9< "$log"
  stop_silently "$dir" "$((DUE + 1))" FM_TURN_GAP_LOG="$outside"
  assert_equals "operator entry" "$(cat <&9)" "a reader of the permissive inode received task details"
  exec 9<&-
  mv "$log" "$dir/old-turn-gap.log"
  stop_silently "$dir" "$((DUE + 2))" FM_TURN_GAP_LOG="$outside"
  assert_equals "external log" "$(cat "$outside")" "an external override received task details"
  assert_equals "operator entry" "$(cat "$dir/old-turn-gap.log")" "the hook modified the permissive inode"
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

test_nonowner_cannot_invoke_publication() {
  local dir ledger owner_start mode payload out
  dir=$(make_case guest-publication)
  ledger="$dir/home/state/.unfiled-work-seen"
  mkdir "$dir/home/data/orphan"
  stop_silently "$dir" "$NOW"
  cp "$ledger" "$dir/before-guest"
  owner_start=$(
    # shellcheck source=bin/fm-session-lock-record-lib.sh
    . "$ROOT/bin/fm-session-lock-record-lib.sh"
    fm_pid_start_time "$$"
  ) || fail "the fixture must obtain the live owner's start identity"

  for mode in shell perl; do
    for payload in '{"diagnostic":"nonowner fixture"}' '{"unfiled":[]}'; do
      out=$(printf '%s\n' "$payload" | bash -c '"$@"; rc=$?; exit "$rc"' _ \
        "$TMP_ROOT/claude" "$0" --guest-publish "$dir" "$DUE" "$mode" "$$" "$owner_start") \
        || fail "the nonowner $mode publisher must exit without writing"
      assert_equals "" "$out" "the nonowner $mode publisher must stay silent"
      assert_alerts "$dir" 0
      cmp "$ledger" "$dir/before-guest" || fail "the nonowner $mode publisher changed the ledger"
      assert_absent "$dir/home/state/.lock.acquire" "the publication mutex must be released"
    done
  done
  pass "the live owner's record and a publication mutex cannot authorize another session"
}

packet_count() {  # <inbox>
  find "$1" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '
}

assert_eleusis_packet() {  # <packet file> <age in minutes> [<created Pacific time>] [<home label>]
  perl -MFile::Basename=basename -MJSON::PP - "$@" <<'PERL' || fail "invalid Eleusis packet: $1"
use strict;
use warnings;
my ($path, $age, $created, $home) = @ARGV;
$home //= 'home';
open(my $file, '<:raw', $path) or die "Cannot read packet: $!\n";
my $packet = do { local $/; <$file> };
die "Expected ASCII packet bytes\n" if $packet =~ /[^\x20-\x7e\n]/;
my ($front, $body) = $packet =~ /\A---\n(.*?)\n---\n(.*)\z/s;
die "Missing packet front matter\n" unless defined $front;
my %fields;
for my $line (split /\n/, $front) {
    my ($key, $value) = $line =~ /\A([a-z_]+): (.+)\z/;
    die "Malformed or duplicate packet field\n" if !defined($key) || exists($fields{$key});
    $fields{$key} = $value;
}
my %expected = (
    type => 'continuum-packet', schema => 'packet-router/v1', kind => 'note',
    role_target => 'eleusis', ask_of => 'eleusis', from => 'firstmate', read_only => 'true',
    priority => 'normal', status => 'new',
);
my %allowed = map { $_ => 1 } keys(%expected), qw(id created_at_pt dedupe_key);
for my $key (keys %fields) {
    die "Unexpected packet field: $key\n" unless $allowed{$key};
}
for my $key (keys %expected) {
    die "Wrong $key in front matter\n" unless ($fields{$key} // '') eq $expected{$key};
}
my $timestamp = decode_json($fields{created_at_pt} // 'null');
die "Invalid packet creation time\n" unless defined($timestamp) && $timestamp =~ /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\z/;
die "Wrong packet creation time\n" if length($created // '') && $timestamp ne $created;
my ($event) = ($fields{id} // '') =~ /\Apkt-unfiled-work-([a-f0-9]{24})(?:-[1-9][0-9]*)?\z/;
die "Expected an opaque packet ID and filename\n" unless defined($event) && basename($path) eq "$fields{id}.md";
die "Expected an opaque dedupe key\n" unless decode_json($fields{dedupe_key}) eq "fm:unfiled-work:$event";
die "Unexpected advisory body\n" unless $body eq <<"BODY";

# Intent

Work absorbed into a FirstMate home data directory has no backlog row after 30 minutes.

# Evidence

- home: $home
- entry: unfiled data note
- age_minutes: $age
BODY
PERL
}

test_overdue_alert_drops_one_eleusis_packet() {
  local dir data inbox packet ledger partial_dir partial picked_up retry_epoch retry_stamp TEST_STOP_CP
  TEST_STOP_CP=$(command -v cp) || fail "test host must provide cp"
  export TEST_STOP_CP
  dir=$(make_case packet)
  data="$dir/home/data"
  ledger="$dir/home/state/.unfiled-work-seen"
  inbox="$dir/inbox/new"
  mkdir -p "$inbox" "$dir/home/config" "$data/absorbed-scout" "$data/queued-task"
  printf '# local\n%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  printf 'report\n' > "$data/absorbed-scout/report.md"
  printf 'brief\n' > "$data/queued-task/brief.md"
  cat > "$dir/fakebin/cp" <<'COPY'
#!/usr/bin/env bash
set -eu
[ "$#" -eq 4 ] && [ "$1" = -n ] && [ "$2" = -- ] && [ -s "$3" ] || exit 1
staging=$(cd -P -- "$(dirname -- "$3")" && pwd -P)
[ "$staging" = "$(cd -P -- "$FM_HOME/state" && pwd -P)" ]
printf 'copy\n' >> "$FM_HOME/packet-copies"
"$TEST_STOP_CP" -p "$FM_HOME/state/.unfiled-work-seen" "$FM_HOME/before-packet-copy"
if [ "${TEST_STOP_PARTIAL_COPY:-}" = 1 ]; then
  set -C
  head -c 32 < "$3" > "$4"
  exit 1
fi
if [ "${TEST_STOP_EARLY_PICKUP:-}" = 1 ]; then
  set -C
  exec 3> "$4"
  head -c 32 < "$3" >&3
  mv -- "$4" "$FM_HOME/router-pickup/"
  "$TEST_STOP_CP" "$FM_HOME/router-pickup/${4##*/}" "$FM_HOME/router-read"
  tail -c +33 < "$3" >&3
  exit 0
fi
exec "$TEST_STOP_CP" "$@"
COPY
  chmod +x "$dir/fakebin/cp"
  stop_silently "$dir" "$NOW"
  assert_equals 0 "$(packet_count "$inbox")" "a first observation must not drop a packet"
  jq 'map_values(.[0:2])' "$ledger" > "$dir/legacy-ledger" || fail "could not prepare a legacy observation ledger"
  mv "$dir/legacy-ledger" "$ledger"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 1 data/absorbed-scout
  assert_equals 1 "$(packet_count "$inbox")" "one overdue entry must drop exactly one packet"
  packet=$(find "$inbox" -mindepth 1 -maxdepth 1 -type f)
  assert_eleusis_packet "$packet" 30
  assert_equals copy "$(cat "$dir/home/packet-copies")" "the packet must be published using cp -n"
  assert_equals "" "$(find "$dir/home/state" -maxdepth 1 -name '.fm-unfiled-work.*')" "the staging file must be removed"

  cp -p "$dir/home/before-packet-copy" "$ledger"
  stop_silently "$dir" "$((DUE + 60))"
  assert_equals 1 "$(packet_count "$inbox")" "a replay must recognize the existing packet"
  assert_eleusis_packet "$packet" 30
  assert_equals copy "$(cat "$dir/home/packet-copies")" "a replay must not copy again"
  rm -- "$packet"
  stop_silently "$dir" "$((DUE + 120))"
  assert_equals 0 "$(packet_count "$inbox")" "a repeat Stop must respect delivery after the router takes the packet"
  assert_alerts "$dir" 1 data/absorbed-scout

  partial_dir=$(make_case packet-partial-copy)
  inbox="$partial_dir/inbox/new"
  mkdir -p "$inbox" "$partial_dir/home/config" "$partial_dir/home/data/absorbed-scout"
  printf '%s\n' "$inbox" > "$partial_dir/home/config/packet-router-inbox"
  cp "$dir/fakebin/cp" "$partial_dir/fakebin/cp"
  stop_silently "$partial_dir" "$NOW"
  stop_silently "$partial_dir" "$((DUE + 79))" TEST_STOP_PARTIAL_COPY=1
  assert_equals 1 "$(packet_count "$inbox")" "the failed copy must leave one partial packet"
  partial=$(find "$inbox" -mindepth 1 -maxdepth 1 -type f)
  assert_equals 32 "$(wc -c < "$partial" | tr -d ' ')" "the failed copy must leave truncated bytes"
  cp "$partial" "$partial_dir/before-retry"
  stop_silently "$partial_dir" "$((DUE + 120))"
  stop_silently "$partial_dir" "$((DUE + 180))"
  assert_alerts "$partial_dir" 1 data/absorbed-scout
  assert_equals 2 "$(packet_count "$inbox")" "retry must leave the partial packet and add exactly one complete packet"
  cmp "$partial" "$partial_dir/before-retry" || fail "retry changed the partial packet"
  assert_eleusis_packet "${partial%.md}-1.md" 31

  dir=$(make_case packet-early-pickup)
  inbox="$dir/inbox/new"
  mkdir -p "$inbox" "$dir/home/config" "$dir/home/data/absorbed-scout" "$dir/home/router-pickup"
  printf '%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  cp "$partial_dir/fakebin/cp" "$dir/fakebin/cp"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE" TEST_STOP_EARLY_PICKUP=1
  assert_equals 32 "$(wc -c < "$dir/home/router-read" | tr -d ' ')" "the router must see a truncated packet"
  assert_equals 0 "$(packet_count "$inbox")" "the router must take the packet before the copy returns"
  picked_up=$(find "$dir/home/router-pickup" -mindepth 1 -maxdepth 1 -type f)
  assert_eleusis_packet "$picked_up" 30
  stop_silently "$dir" "$((DUE + 60))"
  stop_silently "$dir" "$((DUE + 120))"
  assert_alerts "$dir" 1 data/absorbed-scout
  assert_equals 1 "$(packet_count "$inbox")" "the unverified copy must be retried exactly once"
  assert_eleusis_packet "$inbox/$(basename "${picked_up%.md}")-1.md" 30

  dir=$(make_case packet-unconfigured)
  inbox="$dir/inbox/new"
  ledger="$dir/home/state/.unfiled-work-seen"
  mkdir -p "$inbox" "$dir/home/config" "$dir/home/data/absorbed-scout"
  printf 'report\n' > "$dir/home/data/absorbed-scout/report.md"
  stop_silently "$dir" "$NOW" FM_UNFILED_PACKET_INBOX="$inbox"
  cp -p "$ledger" "$dir/before-append"
  stop_silently "$dir" "$DUE" FM_UNFILED_PACKET_INBOX="$inbox"
  assert_alerts "$dir" 1 data/absorbed-scout
  assert_equals 0 "$(packet_count "$inbox")" "an inherited inbox must leave an unconfigured home log-only"
  printf '%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  stop_silently "$dir" "$((DUE + 60))"
  assert_equals 0 "$(packet_count "$inbox")" "configuring an inbox must not deliver an old log-only alert"
  cp -p "$dir/before-append" "$ledger"
  stop_silently "$dir" "$((DUE + 120))"
  assert_equals 0 "$(packet_count "$inbox")" "recovering a log-only append must not queue delivery"
  assert_alerts "$dir" 1 data/absorbed-scout

  dir=$(make_case packet-missing-inbox)
  inbox="$dir/inbox/new"
  ledger="$dir/home/state/.unfiled-work-seen"
  mkdir -p "$dir/home/config" "$dir/home/data/absorbed-scout"
  printf '%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  printf 'report\n' > "$dir/home/data/absorbed-scout/report.md"
  cp "$partial_dir/fakebin/cp" "$dir/fakebin/cp"
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE"
  assert_alerts "$dir" 1 data/absorbed-scout
  grep -Fq 'unfiled-work packet not written: inbox directory is missing' "$dir/home/state/turn-gap.log" \
    || fail "a missing inbox must be reported in the Stop log"
  mkdir -p "$inbox"
  retry_epoch=$((DUE + 119))
  retry_stamp=$(TZ=America/Los_Angeles "$REAL_DATE" -d "@$retry_epoch" +%Y-%m-%dT%H:%M:%S 2>/dev/null) \
    || retry_stamp=$(TZ=America/Los_Angeles "$REAL_DATE" -r "$retry_epoch" +%Y-%m-%dT%H:%M:%S) \
    || fail "could not format the expected retry time"
  stop_silently "$dir" "$retry_epoch"
  assert_alerts "$dir" 1 data/absorbed-scout
  assert_equals 1 "$(packet_count "$inbox")" "restoring the inbox must deliver exactly one pending packet"
  packet=$(find "$inbox" -mindepth 1 -maxdepth 1 -type f)
  assert_eleusis_packet "$packet" 30 "$retry_stamp"
  cp -p "$dir/home/before-packet-copy" "$ledger"
  stop_silently "$dir" "$((retry_epoch + 1))"
  assert_equals 1 "$(packet_count "$inbox")" "recovery must recognize the exact packet created at retry time"
  rm -- "$packet"
  stop_silently "$dir" "$((retry_epoch + 2))"
  assert_equals 0 "$(packet_count "$inbox")" "recovering a retry must commit delivery"
  assert_alerts "$dir" 1 data/absorbed-scout
  pass "Eleusis receives one advisory note by no-clobber copy, including after inbox recovery"
}

test_stop_saves_local_batch_before_inbox_lookup() {
  local dir inbox ledger packet
  dir=$(make_case packet-local-batch)
  inbox="$dir/inbox/new"
  ledger="$dir/home/state/.unfiled-work-seen"
  mkdir -p "$inbox" "$dir/home/config" "$dir/home/data/first-report" "$dir/home/data/second-report"
  printf '%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  cat > "$dir/fakebin/InterruptInboxLookup.pm" <<'PERL'
use strict;
use warnings;

BEGIN {
    *CORE::GLOBAL::lstat = sub ($) {
        my ($path) = @_;
        if (index($path, "$ENV{TEST_STOP_INBOX}/") == 0) {
            open my $marker, '>', $ENV{TEST_STOP_INBOX_FAILURE} or die "Cannot record the lookup\n";
            close $marker or die "Cannot close the lookup record\n";
            die "Simulated inbox lookup failure\n";
        }
        return CORE::lstat($path);
    };
}

1;
PERL
  stop_silently "$dir" "$NOW"
  stop_silently "$dir" "$DUE" PERL5LIB="$dir/fakebin" PERL5OPT=-MInterruptInboxLookup \
    TEST_STOP_INBOX="$inbox" TEST_STOP_INBOX_FAILURE="$dir/first-inbox-lookup"
  assert_present "$dir/first-inbox-lookup" "the first inbox lookup must have failed"
  assert_alerts "$dir" 2 data/first-report data/second-report
  jq -e '[.["data/first-report"], .["data/second-report"]] |
    all(.[1] == true and (.[2] | type == "array"))' "$ledger" >/dev/null \
    || fail "both alerts must be logged and pending when inbox preparation fails"
  assert_equals 0 "$(packet_count "$inbox")" "a failed lookup must leave the inbox empty"
  stop_silently "$dir" "$((DUE + 60))"
  assert_alerts "$dir" 2 data/first-report data/second-report
  assert_equals 2 "$(packet_count "$inbox")" "both pending alerts must reach the inbox on the next Stop"
  for packet in "$inbox/"*.md; do
    assert_eleusis_packet "$packet" 30
  done
  pass "the complete local alert batch survives a failed first inbox lookup"
}

test_eleusis_packets_hide_private_artifact_names() {
  local dir inbox data packet name long_name configured_home
  dir=$(make_case packet-private-artifacts)
  inbox="$dir/inbox/new"
  data="$dir/home/data"
  long_name=$(printf 'p%064d' 0)
  local -a private_dirs=('private directory' "$long_name" acquisition-target)
  local -a private_files=(private-report.md private-é.md private-è.md)
  configured_home="$dir/packet-link"
  ln -s home "$configured_home"
  mkdir -p "$inbox" "$dir/home/config"
  for name in "${private_dirs[@]}"; do
    mkdir "$data/$name"
  done
  printf '%s\n' "$inbox" > "$dir/home/config/packet-router-inbox"
  for name in "${private_files[@]}"; do
    touch "$data/$name"
  done
  stop_silently "$dir" "$NOW" FM_HOME="$configured_home"
  stop_silently "$dir" "$DUE" FM_HOME="$configured_home"
  assert_alerts "$dir" 6 data/private-report.md 'data/private directory' "data/$long_name" data/acquisition-target
  assert_equals 6 "$(packet_count "$inbox")" "each private artifact must get a distinct packet"
  for packet in "$inbox"/*; do
    assert_eleusis_packet "$packet" 30 '' packet-link
    for name in "${private_dirs[@]}" "${private_files[@]}"; do
      if LC_ALL=C grep -Fq -- "$name" "$packet"; then
        fail "a serialized packet includes the private entry name $name"
      fi
    done
  done
  mv "$inbox" "$dir/first-packets"
  mkdir "$inbox"
  mv "$dir/home/state/.unfiled-work-seen" "$dir/first-observations"
  mv "$dir/home/state/turn-gap.log" "$dir/first-stop-log"
  stop_silently "$dir" "$NOW" FM_HOME="$configured_home"
  stop_silently "$dir" "$DUE" FM_HOME="$configured_home"
  assert_equals 6 "$(packet_count "$inbox")" "a fresh episode must produce a packet for each artifact"
  for packet in "$inbox"/*; do
    assert_eleusis_packet "$packet" 30 '' packet-link
    assert_absent "$dir/first-packets/${packet##*/}" "identical paths and times must produce fresh event IDs"
  done
  pass "private artifact names stay local and each artifact has its own opaque packet identifier"
}

test_registry_ids_stay_off_the_process_arguments() {
  local dir private_id=registered-visibility-fixture
  dir=$(make_case registry-visibility)
  mkdir "$dir/home/data/$private_id" "$dir/home/data/unfiled"
  printf -- '- %s - charter (home: /x; scope: helm; projects: none; added 2026-12-01)\n' "$private_id" \
    > "$dir/home/data/secondmates.md"
  cat > "$dir/fakebin/perl" <<'PERL_SHIM'
#!/usr/bin/env bash
if [ "${2:-}" = scan ]; then
  printf '%s\n' "$@" > "$FM_HOME/scan-args"
  if [ "${secondmates+x}" = x ]; then
    printf '%s\n' "$secondmates" > "$FM_HOME/scan-inherited-registry"
  fi
fi
exec "$TEST_STOP_PERL" "$@"
PERL_SHIM
  chmod +x "$dir/fakebin/perl"
  stop_silently "$dir" "$NOW" secondmates=ambient TEST_STOP_PERL="$(command -v perl)"
  stop_silently "$dir" "$DUE" secondmates=ambient TEST_STOP_PERL="$(command -v perl)"
  assert_present "$dir/home/scan-args" "the fixture must observe the launched scanner"
  if grep -Fq -- "$private_id" "$dir/home/scan-args"; then
    fail "the scanner exposed the private registry ID in its arguments"
  fi
  assert_absent "$dir/home/scan-inherited-registry" "the scanner must not inherit the registry IDs in its environment"
  assert_alerts "$dir" 1 data/unfiled
  pass "registered secondmates stay excluded with no registry IDs in scanner arguments or environment"
}

test_replaced_owner_cannot_publish_stop_results() {
  local dir ledger
  dir=$(make_case replaced-owner)
  ledger="$dir/home/state/.unfiled-work-seen"
  mkdir "$dir/home/data/orphan"
  stop_silently "$dir" "$NOW"
  cp "$ledger" "$dir/before-replacement"

  mkdir "$dir/home/data/incoming"
  stop_silently "$dir" "$DUE" TEST_STOP_REPLACE_OWNER=1
  [ "$(cat "$dir/home/state/.lock")" != "$$" ] || fail "the test must replace the admitted owner"
  assert_alerts "$dir" 0
  cmp "$ledger" "$dir/before-replacement" || fail "a replaced owner published updated observation state"

  printf '%s\n' "$$" > "$dir/home/state/.lock"
  rmdir "$dir/home/data/orphan" "$dir/home/data/incoming"
  stop_silently "$dir" "$DUE" TEST_STOP_REPLACE_OWNER=1
  cmp "$ledger" "$dir/before-replacement" || fail "a replaced owner retired observation state"

  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf 'backend = "beads"\n' > "$dir/home/.tasks.toml"
  stop_silently "$dir" "$DUE" TEST_STOP_REPLACE_OWNER=1
  assert_alerts "$dir" 0
  pass "owner replacement prevents alert, diagnostic, and observation writes"
}

test_stop_shares_the_session_publication_mutex() {
  local dir state ledger
  dir=$(make_case session-publication)
  state="$dir/home/state"
  ledger="$state/.unfiled-work-seen"
  mkdir "$dir/home/data/overdue"
  stop_silently "$dir" "$NOW"
  cp "$ledger" "$dir/before-contention"
  (
    FM_HOME="$dir/home"
    FM_STATE_OVERRIDE="$state"
    # shellcheck source=bin/fm-wake-lib.sh
    FM_WAKE_NO_MKDIR=1 . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$state/.lock.acquire" || fail "the fixture must hold the session publication mutex"
    trap 'fm_lock_release "$state/.lock.acquire"' EXIT
    stop_silently "$dir" "$DUE"
    assert_alerts "$dir" 0
    cmp "$ledger" "$dir/before-contention" || fail "Stop changed the ledger during session publication"
  ) || fail "Stop must leave all writes pending while the owner publisher holds the mutex"

  cat > "$dir/fakebin/perl" <<'PERL_SHIM'
#!/usr/bin/env bash
if [ "${2:-}" = --publish ]; then
  (
    FM_STATE_OVERRIDE="$3"
    FM_WAKE_NO_MKDIR=1 . "$TEST_STOP_ROOT/bin/fm-wake-lib.sh"
    if fm_lock_try_acquire "$STATE/.lock.acquire"; then
      fm_lock_release "$STATE/.lock.acquire"
      printf 'free\n' > "$FM_HOME/mutex-observation"
    else
      printf 'held\n' > "$FM_HOME/mutex-observation"
    fi
  )
fi
exec "$TEST_STOP_PERL" "$@"
PERL_SHIM
  chmod +x "$dir/fakebin/perl"
  stop_silently "$dir" "$DUE" TEST_STOP_ROOT="$ROOT" TEST_STOP_PERL="$(command -v perl)"
  assert_present "$dir/home/mutex-observation" "the fixture must observe contention at publication"
  assert_equals held "$(cat "$dir/home/mutex-observation")" "the mutex must remain held during the commit"
  assert_alerts "$dir" 1 data/overdue
  assert_absent "$state/.lock.acquire" "the Stop must release the session publication mutex"
  pass "Stop serializes its writes with session-owner publication"
}

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
command -v perl >/dev/null 2>&1 || fail "test host must provide perl"
test_clock_and_once_only
test_overdue_alert_drops_one_eleusis_packet
test_stop_saves_local_batch_before_inbox_lookup
test_eleusis_packets_hide_private_artifact_names
test_markdown_sources_and_exclusions
test_archive_fallback_and_backlog_relative_paths
test_escaped_archive_settings_preserve_alerts
test_path_matching_follows_volume_case_rules
test_configured_home_alias_resolves_filing_evidence sibling
test_configured_home_alias_resolves_filing_evidence nested
test_indeterminate_archive_logs_diagnostic
test_filing_and_disappearance_retire_seen_record
test_full_markdown_rows_leave_unrelated_alerts_enabled
test_code_examples_leave_alerts_enabled
test_long_artifact_names_leave_alerts_enabled
if [ "$(uname -s)" = Linux ]; then
  test_non_utf8_artifact_names_leave_alerts_enabled
fi
test_unsupported_backend_does_not_query_or_time_work
test_effective_manual_config
test_committed_alert_survives_interrupted_ledger_update
test_unavailable_sources_block_alerts
test_stop_log_is_local_and_private
test_nonowner_is_inert
test_nonowner_cannot_invoke_publication
test_registry_ids_stay_off_the_process_arguments
test_replaced_owner_cannot_publish_stop_results
test_stop_shares_the_session_publication_mutex
