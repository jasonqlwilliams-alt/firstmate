#!/usr/bin/env bash
# Behavior tests for bin/fm-stop-log.py, run against a made-up home, transcript
# and watcher cycle log. All times below are Pacific.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-stop-log)
SESSION=11111111-2222-3333-4444-555555555555

pacific_epoch() {  # <YYYY-MM-DD HH:MM:SS>
  TZ=America/Los_Angeles date -d "$1" +%s 2>/dev/null \
    || TZ=America/Los_Angeles date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s
}

iso() {  # <YYYY-MM-DD HH:MM:SS>
  local at
  at=$(pacific_epoch "$1")
  TZ=UTC0 date -d "@$at" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || TZ=UTC0 date -r "$at" +%Y-%m-%dT%H:%M:%S.000Z
}

# Sets DIR, FMHOME, OUTDIR and TRANSCRIPTS.
make_world() {  # <name>
  DIR="$TMP_ROOT/$1"
  FMHOME="$DIR/home"
  OUTDIR="$DIR/out"
  TRANSCRIPTS="$DIR/claude/projects/$(printf '%s' "$FMHOME" | sed 's/[^A-Za-z0-9]/-/g')"
  TRANSCRIPT="$TRANSCRIPTS/$SESSION.jsonl"
  mkdir -p "$FMHOME/state" "$OUTDIR" "$TRANSCRIPTS"
}

record() {  # <time> <rest-of-record>
  printf '{"isSidechain":false,"timestamp":"%s",%s}\n' "$(iso "$1")" "$2" >> "$TRANSCRIPT"
}

stop_at() { record "$1" '"type":"system","subtype":"stop_hook_summary"'; }

compact_at() {  # <time> <before> <after>
  record "$1" "\"type\":\"system\",\"subtype\":\"compact_boundary\",\"compactMetadata\":{\"preTokens\":$2,\"postTokens\":$3}"
}

card_at() {  # <time> <id> <header>
  record "$1" "\"type\":\"assistant\",\"message\":{\"id\":\"m-$2\",\"content\":[{\"type\":\"tool_use\",\"id\":\"$2\",\"name\":\"AskUserQuestion\",\"input\":{\"questions\":[{\"header\":\"$3\"}]}}]}"
}

answer_at() {  # <time> <id> [is_error]
  record "$1" "\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"$2\",\"is_error\":${3:-false}}]}"
}

cycle() {  # <start> <end>
  printf 'arm_pid=1\twatcher_pid=2\tstarted_at=%s\tended_at=%s\treason=x\n' \
    "$(pacific_epoch "$1")" "$(pacific_epoch "$2")" >> "$FMHOME/state/.watch-cycle-exits.log"
}

# Sets OUT and RC.
stop_log() {  # <now> [args...]
  local now=$1
  shift
  RC=0
  OUT=$(env CLAUDE_CONFIG_DIR="$DIR/claude" FM_STOP_LOG_NOW="$(pacific_epoch "$now")" \
    "$ROOT/bin/fm-stop-log.py" --home "$FMHOME" --out-dir "$OUTDIR" "$@" 2>&1) || RC=$?
}

# Three days: a card left open overnight, a compact each day, a watcher gap.
make_history() {  # <name>
  make_world "$1"
  stop_at '2026-03-02 08:00:00'
  compact_at '2026-03-02 21:03:38' 967335 74495
  stop_at '2026-03-02 23:50:00'
  compact_at '2026-03-03 14:17:11' 967418 77803
  stop_at '2026-03-03 16:07:51'
  card_at '2026-03-03 16:10:37' toolu_1 'Go|ahead'
  answer_at '2026-03-03 16:18:45' toolu_1
  card_at '2026-03-03 16:21:52' toolu_2 Budget
  answer_at '2026-03-04 07:12:59' toolu_2
  stop_at '2026-03-04 07:17:27'
  compact_at '2026-03-04 20:13:27' 967070 71497
  cycle '2026-03-02 00:00:00' '2026-03-03 11:00:00'
  cycle '2026-03-03 11:05:00' '2026-03-03 16:12:15'
  cycle '2026-03-04 07:17:27' '2026-03-04 23:59:59'
}

test_daily_entry_fields() {
  local file
  make_history fields
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  expect_code 0 "$RC" "daily entry: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_equals "$file" "$OUT" "printed path"
  assert_grep '# FirstMate stop log, 2026-03-03' "$file" "title"
  assert_grep "| Helm session id | \`$SESSION\` |" "$file" "session id"
  assert_grep '| Total compact count | 2 |' "$file" "total compacts"
  assert_grep '| New compacts since the last entry | 1 (no earlier entry, counted from midnight) |' "$file" "new compacts"
  assert_grep '| 2026-03-03 02:17:11 PM PT | 967,418 | 77,803 |' "$file" "compact row"
  assert_no_grep '74,495' "$file" "an older compact was listed as new"
  assert_grep '| Longest stretch with no Stop | 16h 17m 51s, from 2026-03-02 11:50:00 PM PT (Stop) to 2026-03-03 04:07:51 PM PT (Stop) |' \
    "$file" "longest stretch"
  assert_grep '| 2026-03-03 04:12:15 PM PT | 2026-03-04 07:17:27 AM PT | 15h 05m 12s |' "$file" "watcher gap"
  assert_no_grep '11:00:00 AM PT | 2026-03-03 11:05:00' "$file" "a gap of exactly 300 s was listed"
  assert_grep '| Go\|ahead | 2026-03-03 04:10:37 PM PT | 2026-03-03 04:18:45 PM PT |' "$file" "answered card"
  assert_grep '| Budget | 2026-03-03 04:21:52 PM PT | 2026-03-04 07:12:59 AM PT |' "$file" "overnight card"
  pass "daily entry holds every field"
}

test_backfill_counts_from_the_last_entry() {
  local day
  make_history backfill
  stop_log '2026-03-05 09:00:00' --date 2026-03-02 --since 2026-03-02T07:51
  expect_code 0 "$RC" "first backfill day: $OUT"
  assert_grep '| New compacts since the last entry | 1 (counted from 2026-03-02 07:51:00 AM PT) |' \
    "$OUTDIR/firstmate-stop-log-20260302.md" "--since"
  # A day is skipped; its compact is still new to the next entry.
  stop_log '2026-03-05 09:00:00'
  expect_code 0 "$RC" "default date: $OUT"
  day="$OUTDIR/firstmate-stop-log-20260304.md"
  assert_present "$day" "the default date is not yesterday"
  assert_grep '| Total compact count | 3 |' "$day" "total on the last day"
  assert_grep '| New compacts since the last entry | 2 (last entry ran to 2026-03-03 12:00:00 AM PT) |' "$day" "since the last entry"
  assert_grep '| 2026-03-03 02:17:11 PM PT |' "$day" "the skipped day's compact"
  assert_grep '| 2026-03-04 08:13:27 PM PT | 967,070 | 71,497 |' "$day" "the day's own compact"
  pass "new compacts are counted from the last entry, across a skipped day"
}

test_existing_file_is_kept_and_rerun_replaces_the_entry() {
  local file first
  make_history keep
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  printf '# FirstMate stop log, 2026-03-03\n\nWritten by hand.\n' > "$file"
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  assert_equals 'Written by hand.' "$(sed -n 3p "$file")" "the hand-written text was lost"
  assert_equals 1 "$(grep -c '^# FirstMate' "$file")" "a second title was added"
  printf '\nAdded below by hand.\n' >> "$file"
  first=$(cat "$file")
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  assert_equals "$first" "$(cat "$file")" "a rerun did not leave the same file"
  pass "hand-written text is kept and a rerun replaces only the entry"
}

test_open_problems_are_reported_as_open() {
  local file="$TMP_ROOT/open/out/firstmate-stop-log-20260303.md"
  make_world open
  stop_at '2026-03-03 08:00:00'
  card_at '2026-03-03 09:00:00' toolu_a Dismissed
  answer_at '2026-03-03 09:05:00' toolu_a true
  card_at '2026-03-03 09:10:00' toolu_b Abandoned
  stop_at '2026-03-03 09:20:00'
  card_at '2026-03-03 10:00:00' toolu_c Waiting
  cycle '2026-03-03 00:00:00' '2026-03-03 09:30:00'
  stop_log '2026-03-03 12:00:00' --date 2026-03-03
  expect_code 0 "$RC" "a day in progress: $OUT"
  assert_grep 'Covers 2026-03-03 12:00:00 AM PT to 2026-03-03 12:00:00 PM PT.' "$file" "partial day"
  assert_grep '| Dismissed | 2026-03-03 09:00:00 AM PT | dismissed without an answer, 2026-03-03 09:05:00 AM PT |' "$file" "dismissed card"
  assert_grep '| Abandoned | 2026-03-03 09:10:00 AM PT | never answered, its turn ended 2026-03-03 09:20:00 AM PT |' "$file" "abandoned card"
  assert_grep '| Waiting | 2026-03-03 10:00:00 AM PT | still open |' "$file" "open card"
  assert_grep '2h 40m 00s, from 2026-03-03 09:20:00 AM PT (Stop) to 2026-03-03 12:00:00 PM PT (still open when this was written)' \
    "$file" "open stretch"
  assert_grep '| 2026-03-03 09:30:00 AM PT | still open when this was written | 2h 30m 00s |' "$file" "open gap"

  # A watcher that is running now has no cycle row yet, but did end the gap.
  mkdir "$FMHOME/state/.watch.lock"
  fm_touch_epoch "$(pacific_epoch '2026-03-03 11:00:00')" "$FMHOME/state/.watch.lock"
  : > "$FMHOME/state/.last-watcher-beat"
  fm_touch_epoch "$(pacific_epoch '2026-03-03 11:59:00')" "$FMHOME/state/.last-watcher-beat"
  stop_log '2026-03-03 12:00:00' --date 2026-03-03
  assert_grep '| 2026-03-03 09:30:00 AM PT | 2026-03-03 11:00:00 AM PT | 1h 30m 00s |' "$file" "gap ended by a running watcher"

  # A waiting card is normally not in the transcript yet, only in the status.
  answer_at '2026-03-03 10:30:00' toolu_c
  mkdir -p "$DIR/claude/sessions"
  printf '%s\n' "$$" > "$FMHOME/state/.lock"
  printf '{"sessionId":"%s","cwd":"%s","status":"waiting","statusUpdatedAt":%s000}\n' \
    "$SESSION" "$FMHOME" "$(pacific_epoch '2026-03-03 11:30:00')" > "$DIR/claude/sessions/$$.json"
  stop_log '2026-03-03 12:00:00' --date 2026-03-03
  assert_grep '| Waiting | 2026-03-03 10:00:00 AM PT | 2026-03-03 10:30:00 AM PT |' "$file" "the answered card"
  assert_grep '| (header not recorded until it is answered) | 2026-03-03 11:30:00 AM PT | still open |' "$file" \
    "a card only the helm status shows"
  pass "open cards, stretches and gaps say they are open"
}

test_missing_data_is_said_not_invented() {
  local file="$TMP_ROOT/missing/out/firstmate-stop-log-20260303.md"
  make_world missing
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  expect_code 0 "$RC" "no data at all: $OUT"
  assert_grep 'No helm session transcript covers this day' "$file" "missing transcript"
  assert_grep 'The watcher cycle log holds no usable rows' "$file" "missing cycle log"
  assert_no_grep 'Total compact count' "$file" "a count was given with no transcript"

  stop_at '2026-03-03 08:00:00'
  record '2026-03-03 09:00:00' '"type":"system","subtype":"compact_boundary"'
  cycle '2026-03-03 06:00:00' '2026-03-04 06:00:00'
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  assert_grep '| 2026-03-03 09:00:00 AM PT | not recorded | not recorded |' "$file" "compact without counts"
  assert_grep 'The watcher cycle log starts at 2026-03-03 06:00:00 AM PT, so earlier gaps cannot be derived.' \
    "$file" "cycle log coverage"
  pass "missing data is reported as missing"
}

test_two_sessions_in_one_day() {
  local file="$TMP_ROOT/two/out/firstmate-stop-log-20260303.md"
  make_world two
  stop_at '2026-03-03 08:00:00'
  stop_at '2026-03-03 09:00:00'
  TRANSCRIPT="$TRANSCRIPTS/99999999-2222-3333-4444-555555555555.jsonl"
  stop_at '2026-03-03 10:00:00'
  compact_at '2026-03-03 11:00:00' 900 90
  stop_at '2026-03-03 12:00:00'
  cycle '2026-03-03 00:00:00' '2026-03-04 00:00:00'
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  assert_grep "\`$SESSION\`" "$file" "first session"
  assert_grep "\`99999999-2222-3333-4444-555555555555\`" "$file" "second session"
  assert_grep '1h 00m 00s, from 2026-03-03 08:00:00 AM PT (Stop) to 2026-03-03 09:00:00 AM PT (Stop)' "$file" "first session stretch"
  pass "a day with a helm restart reports both sessions"
}

test_bad_arguments_write_nothing() {
  make_history bad
  stop_log '2026-03-05 09:00:00' --date 2026-03-06
  expect_code 2 "$RC" "a future date"
  RC=0
  "$ROOT/bin/fm-stop-log.py" --home "$FMHOME" --out-dir "$FMHOME/state" >/dev/null 2>&1 || RC=$?
  expect_code 2 "$RC" "an output directory inside the home's state"
  RC=0
  "$ROOT/bin/fm-stop-log.py" --home "$OUTDIR" --out-dir "$OUTDIR" >/dev/null 2>&1 || RC=$?
  expect_code 2 "$RC" "a home with no state"
  assert_equals '' "$(ls "$OUTDIR")" "a refused run wrote a file"
  assert_equals .watch-cycle-exits.log "$(ls -A "$FMHOME/state")" "the home's state changed"
  pass "bad arguments write nothing"
}

test_daily_entry_fields
test_backfill_counts_from_the_last_entry
test_existing_file_is_kept_and_rerun_replaces_the_entry
test_open_problems_are_reported_as_open
test_missing_data_is_said_not_invented
test_two_sessions_in_one_day
test_bad_arguments_write_nothing
