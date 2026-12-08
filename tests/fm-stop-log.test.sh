#!/usr/bin/env bash
# Behavior tests for bin/fm-stop-log.py, run against a made-up home, transcript
# and watcher cycle log. All times below are Pacific.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-stop-log)
SESSION=11111111-2222-3333-4444-555555555555
STOP_LOG=("$ROOT/bin/fm-stop-log.py")

# Backfill accepts only the generator's own three dates. This runs the real
# generator with made-up ones in their place.
MADE_UP_SLOTS="$TMP_ROOT/made-up-slots.py"
cat > "$MADE_UP_SLOTS" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("stop_log", sys.argv[1])
stop_log = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stop_log)
stop_log.BACKFILL_SLOTS = {"2026-04-06": "21:00:00", "2026-04-07": "14:00:00", "2026-04-08": "20:00:00"}
sys.exit(stop_log.main(sys.argv[2:]))
PY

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
  mkdir -p "$FMHOME/state" "$FMHOME/bin" "$OUTDIR" "$TRANSCRIPTS" "$DIR/fakebin"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$DIR/fakebin/herdr"
  chmod +x "$DIR/fakebin/herdr"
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

cycle() {  # <start> <end> [beacon-age] [final holder]
  printf 'arm_pid=1\twatcher_pid=2\torigin=started\tstarted_at=%s\tended_at=%s\texit_code=0\treason=actionable-signal\tbeacon_age=%s\tlock_before=pid:2|identity:proc:123\tlock_after=%s\tsuccessor=none\n' \
    "$(pacific_epoch "$1")" "$(pacific_epoch "$2")" "${3:-0}" "${4:-pid:none|identity:none}" >> "$FMHOME/state/.watch-cycle-exits.log"
}

live_helm() {  # <session-id>
  local start
  start=$(bash -c '. "$1"; fm_pid_start_time "$2"' _ "$ROOT/bin/fm-session-lock-record-lib.sh" "$$") || fail "fixture helm start proof"
  mkdir -p "$DIR/claude/sessions"
  printf '%s\n' "$$" > "$FMHOME/state/.lock"
  printf '%s\nstart=%s\n' "$$" "$start" > "$FMHOME/state/.lock.start"
  printf '{"pid":%s,"sessionId":"%s","cwd":"%s","status":"waiting"}\n' \
    "$$" "$1" "$FMHOME" > "$DIR/claude/sessions/$$.json"
}

# Sets OUT and RC.
stop_log() {  # <now> [args...]
  local now=$1
  shift
  RC=0
  OUT=$(env PATH="$DIR/fakebin:$PATH" CLAUDE_CONFIG_DIR="$DIR/claude" XDG_STATE_HOME="$DIR/samples" FM_STOP_LOG_NOW="$(pacific_epoch "$now")" \
    "${STOP_LOG[@]}" --home "$FMHOME" --out-dir "$OUTDIR" "$@" 2>&1) || RC=$?
}

# Three days: a card left open overnight, a compact each day, a watcher gap.
make_history() {  # <name>
  make_world "$1"
  live_helm "$SESSION"
  stop_at '2026-03-02 08:00:00'
  compact_at '2026-03-02 21:00:00' 900000 90000
  stop_at '2026-03-02 23:50:00'
  compact_at '2026-03-03 14:00:00' 800000 80000
  stop_at '2026-03-03 16:00:00'
  card_at '2026-03-03 16:10:00' toolu_1 'Go|ahead'
  answer_at '2026-03-03 16:20:00' toolu_1
  card_at '2026-03-03 16:30:00' toolu_2 Budget
  answer_at '2026-03-04 07:00:00' toolu_2
  stop_at '2026-03-04 07:10:00'
  compact_at '2026-03-04 20:00:00' 700000 70000
  cycle '2026-03-02 00:00:00' '2026-03-03 11:00:00'
  cycle '2026-03-03 11:05:00' '2026-03-03 16:15:00'
  cycle '2026-03-04 07:10:00' '2026-03-04 23:59:59'
}

test_daily_entry_fields() {
  local file
  make_history fields
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  expect_code 0 "$RC" "daily entry: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_equals "$file" "$OUT" "printed path"
  assert_equals 0o600 "$(python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$file")" "new report permissions"
  assert_grep '# FirstMate stop log, 2026-03-03' "$file" "title"
  assert_grep "| Helm session id | \`$SESSION\` |" "$file" "session id"
  assert_grep '| Total compact count | 2 |' "$file" "total compacts"
  assert_grep 'Prompt check unavailable.' "$file" "a missing prompt endpoint is reported"
  assert_grep '| New compacts since the last entry | 1 (no earlier entry, counted from midnight) |' "$file" "new compacts"
  assert_grep '| 2026-03-03 02:00:00 PM PT | 800,000 | 80,000 |' "$file" "compact row"
  assert_no_grep '900,000' "$file" "an older compact was listed as new"
  assert_grep '| Longest stretch with no Stop | 16h 10m 00s, from 2026-03-02 11:50:00 PM PT (Stop) to 2026-03-03 04:00:00 PM PT (Stop) |' \
    "$file" "longest stretch"
  assert_grep '| 2026-03-03 04:15:00 PM PT | 2026-03-04 07:10:00 AM PT | 14h 55m 00s |' "$file" "watcher gap"
  assert_no_grep '11:00:00 AM PT | 2026-03-03 11:05:00' "$file" "a gap of exactly 300 s was listed"
  assert_grep '| [withheld] | 2026-03-03 04:10:00 PM PT | 2026-03-03 04:20:00 PM PT | 10m 00s |' "$file" "answered card"
  assert_grep '| [withheld] | 2026-03-03 04:30:00 PM PT | 2026-03-04 07:00:00 AM PT | 14h 30m 00s |' "$file" "overnight card"
  assert_no_grep Budget "$file" "plain headers are withheld from the report"
  pass "daily entry records card timing without header text"
}

test_backfill_counts_from_the_last_entry() {
  local day
  make_history backfill
  stop_log '2026-03-05 09:00:00' --date 2026-03-02
  expect_code 0 "$RC" "first backfill day: $OUT"
  assert_grep '| New compacts since the last entry | 1 (no earlier entry, counted from midnight) |' \
    "$OUTDIR/firstmate-stop-log-20260302.md" "the first day counts from midnight"
  # A day is skipped; its compact is still new to the next entry.
  stop_log '2026-03-05 09:00:00'
  expect_code 0 "$RC" "default date: $OUT"
  day="$OUTDIR/firstmate-stop-log-20260304.md"
  assert_present "$day" "the default date is not yesterday"
  assert_grep '| Total compact count | 3 |' "$day" "total on the last day"
  assert_grep '| New compacts since the last entry | 2 (last entry ran to 2026-03-03 12:00:00 AM PT) |' "$day" "since the last entry"
  assert_grep '| 2026-03-03 02:00:00 PM PT |' "$day" "the skipped day's compact"
  assert_grep '| 2026-03-04 08:00:00 PM PT | 700,000 | 70,000 |' "$day" "the day's own compact"
  pass "new compacts are counted from the last entry, across a skipped day"
}

test_scheduled_run_fills_missed_days() {
  make_history catch-up
  stop_log '2026-03-02 15:00:00' --date 2026-03-02
  expect_code 0 "$RC" "a partial report: $OUT"
  stop_log '2026-03-05 00:10:00' --catch-up-from 2026-03-02
  expect_code 0 "$RC" "catch-up: $OUT"
  assert_grep '| 2026-03-02 09:00:00 PM PT | 900,000 | 90,000 |' \
    "$OUTDIR/firstmate-stop-log-20260302.md" "completed partial day"
  assert_grep '| 2026-03-03 02:00:00 PM PT | 800,000 | 80,000 |' \
    "$OUTDIR/firstmate-stop-log-20260303.md" "first missed day"
  assert_grep '| New compacts since the last entry | 1 (last entry ran to 2026-03-04 12:00:00 AM PT) |' \
    "$OUTDIR/firstmate-stop-log-20260304.md" "most recent missed day"
  assert_absent "$OUTDIR/firstmate-stop-log-20260305.md" "today is incomplete"
  stop_log '2026-03-05 00:15:00' --catch-up-from 2026-03-02
  expect_code 0 "$RC" "repeat catch-up: $OUT"
  assert_equals '' "$OUT" "catch-up must skip already complete days"
  pass "scheduled run fills each missed day and completes partial entries"
}

test_backfill_rejects_wrong_session_on_first_write() {
  local other=99999999-2222-3333-4444-555555555555 receipt
  local STOP_LOG=(python3 "$MADE_UP_SLOTS" "$ROOT/bin/fm-stop-log.py")
  make_world wrong-session
  live_helm "$SESSION"
  compact_at '2026-04-06 21:00:00' 900000 90000
  TRANSCRIPT="$TRANSCRIPTS/$other.jsonl" compact_at '2026-04-06 21:00:00' 200000 20000

  # The QA receipt identifies a single session even when two compacts share its timestamp.
  receipt="$DIR/qa-receipt.json"
  printf '{"2026-04-06":"%s","2026-04-07":"%s"}\n' "$SESSION" "$other" > "$receipt"
  stop_log '2026-04-09 09:00:00' --date 2026-04-06 --backfill-compact "$other" 2026-04-06T21:00:00 \
    --backfill-receipt "$receipt"
  expect_code 2 "$RC" "a different session at the receipt second cannot be selected first"
  assert_contains "$OUT" 'must match the QA receipt session for that date' "why the session was rejected"
  assert_absent "$OUTDIR/firstmate-stop-log-20260406.md" "the rejected session wrote a compact"

  stop_log '2026-04-09 09:00:00' --date 2026-04-06 --backfill-compact "$SESSION" 2026-04-06T21:00:00
  expect_code 2 "$RC" "even the live helm requires QA receipt evidence"
  assert_contains "$OUT" 'requires --backfill-receipt' "why the missing receipt was rejected"
  assert_absent "$OUTDIR/firstmate-stop-log-20260406.md" "a compact was written without a receipt"
  pass "backfill rejects the wrong session before the first write"
}

test_backfills_only_the_verified_events() {
  local day1 day2 day3 prior receipt
  local STOP_LOG=(python3 "$MADE_UP_SLOTS" "$ROOT/bin/fm-stop-log.py")
  make_world qa
  receipt="$DIR/qa-receipt.json"
  printf '{"2026-04-06":"%s","2026-04-07":"%s","2026-04-08":"%s"}\n' \
    "$SESSION" "$SESSION" "$SESSION" > "$receipt"
  compact_at '2026-04-06 21:00:00' 900000 90000
  compact_at '2026-04-06 21:00:10' 100000 10000
  compact_at '2026-04-07 14:00:00' 800000 80000
  compact_at '2026-04-08 20:00:00' 700000 70000

  day1="$OUTDIR/firstmate-stop-log-20260406.md"
  day2="$OUTDIR/firstmate-stop-log-20260407.md"
  day3="$OUTDIR/firstmate-stop-log-20260408.md"
  stop_log '2026-04-06 15:00:00' --date 2026-04-06
  expect_code 0 "$RC" "existing partial report"
  prior=$(cat "$day1")
  stop_log '2026-04-09 09:00:00' --date 2026-04-06 --backfill-compact "$SESSION" 2026-04-06T21:00:10 \
    --backfill-receipt "$receipt"
  expect_code 2 "$RC" "a different compact in the same minute cannot be selected first"
  assert_equals "$prior" "$(cat "$day1")" "the rejected compact leaves the partial entry intact"
  stop_log '2026-04-09 09:00:00' --date 2026-04-06 --backfill-compact "$SESSION" 2026-04-06T21:00:00 \
    --backfill-receipt "$receipt"
  expect_code 0 "$RC" "backfill the first compact: $OUT"
  assert_equals "$prior" "$(sed '/^### Backfilled compacts/,$d' "$day1")" "backfill preserves the partial report"
  assert_grep '| 2026-04-06 09:00:00 PM PT | 900,000 | 90,000 |' "$day1" "exact first compact"
  assert_no_grep 100,000 "$day1" "a second compact in the same minute is not imported"
  stop_log '2026-04-09 09:00:00' --date 2026-04-06 --backfill-compact "$SESSION" 2026-04-06T21:00:00 \
    --backfill-receipt "$receipt"
  expect_code 0 "$RC" "repeated backfill"
  assert_equals '' "$OUT" "the already backfilled row is left alone"
  stop_log '2026-04-09 09:00:00' --date 2026-04-07 --backfill-compact "$SESSION" 2026-04-06T21:00:00 \
    --backfill-receipt "$receipt"
  expect_code 2 "$RC" "a compact cannot be assigned to another date"

  stop_log '2026-04-09 09:00:00' --date 2026-04-07 --backfill-compact "$SESSION" 2026-04-07T14:00:00 \
    --backfill-receipt "$receipt"
  expect_code 0 "$RC" "backfill the second compact"
  assert_grep '| 2026-04-07 02:00:00 PM PT | 800,000 | 80,000 |' "$day2" "exact second compact"
  assert_no_grep 900,000 "$day2" "the first compact does not repeat on the next date"

  live_helm "$SESSION"
  stop_log '2026-04-09 09:00:00' --date 2026-04-08
  expect_code 0 "$RC" "daily mode records the third compact normally"
  assert_grep '| 2026-04-08 08:00:00 PM PT | 700,000 | 70,000 |' "$day3" "third compact already reported"
  stop_log '2026-04-09 09:00:00' --date 2026-04-08 --backfill-compact "$SESSION" 2026-04-08T20:00:00 \
    --backfill-receipt "$receipt"
  expect_code 0 "$RC" "already reported compact"
  assert_equals '' "$OUT" "backfill leaves the ordinary compact row alone"

  stop_log '2026-04-09 09:00:00' --date 2026-04-06
  expect_code 0 "$RC" "daily regeneration without a backfill flag"
  assert_equals 1 "$(grep -Fc '2026-04-06 09:00:00 PM PT | 900,000 | 90,000' "$day1")" \
    "the archived compact is retained without duplicating it in the ordinary table"
  pass "backfill selects exact dated compacts and leaves existing rows in place"
}

test_scheduled_run_revisits_overnight_card() {
  local file
  make_world "overnight-$1"
  live_helm "$SESSION"
  if [ "$1" = recorded ]; then
    stop_at '2026-03-03 08:00:00'
  fi
  cycle '2026-03-03 00:00:00' '2026-03-03 10:00:00'
  cycle '2026-03-03 10:12:00' '2026-03-04 00:00:00'
  stop_log '2026-03-04 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "midnight report: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_no_grep Overnight "$file" "a card still missing from the transcript"
  printf '\nOriginal note.\n' >> "$file"
  card_at '2026-03-03 23:45:00' toolu_overnight Overnight
  answer_at '2026-03-04 07:00:00' toolu_overnight
  card_at '2026-03-03 23:48:00' toolu_credential 'db_key xy2'
  answer_at '2026-03-04 07:02:00' toolu_credential
  live_helm '99999999-2222-3333-4444-555555555555'
  rm "$FMHOME/state/.watch-cycle-exits.log"
  stop_log '2026-03-05 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "report after the card was answered: $OUT"
  assert_grep '| [withheld] | 2026-03-03 11:45:00 PM PT | 2026-03-04 07:00:00 AM PT | 7h 15m 00s |' "$file" "card appears on the opening day"
  assert_no_grep Overnight "$file" "late reconciliation withholds header text"
  assert_no_grep xy2 "$file" "late reconciliation withholds credential text"
  assert_grep '| [withheld] | 2026-03-03 11:48:00 PM PT |' "$file" "late credential label with an underscore"
  assert_grep '| 2026-03-03 10:00:00 AM PT | 2026-03-03 10:12:00 AM PT | 12m 00s |' "$file" "historical watcher evidence survived the card update"
  assert_grep 'Original note.' "$file" "original note survived the card update"
  stop_log '2026-03-05 00:15:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "repeat after late card: $OUT"
  assert_equals '' "$OUT" "late card should update the opening day once"
  pass "scheduled reports reconcile delayed cards on their opening day"
}

test_scheduled_run_finalizes_overnight_gap() {
  local file before
  make_world gap-recovery
  live_helm "$SESSION"
  stop_at '2026-03-03 08:00:00'
  cycle '2026-03-03 00:00:00' '2026-03-03 16:15:00'
  stop_log '2026-03-04 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "report during the outage: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_grep '| 2026-03-03 04:15:00 PM PT | recovery unverified as of 2026-03-04 12:10:00 AM PT | 7h 55m 00s |' \
    "$file" "overnight gap before recovery"
  before=$(sed '/^| 2026-03-03 04:15:00 PM PT | /d' "$file")
  cycle '2026-03-04 07:10:00' '2026-03-04 23:59:59'
  stop_log '2026-03-05 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "report after the watcher recovered: $OUT"
  assert_grep '| 2026-03-03 04:15:00 PM PT | 2026-03-04 07:10:00 AM PT | 14h 55m 00s |' \
    "$file" "overnight gap after recovery"
  assert_equals "$before" "$(sed '/^| 2026-03-03 04:15:00 PM PT | /d' "$file")" \
    "recovery must preserve the rest of the report"
  pass "scheduled reports close overnight watcher gaps using verified recovery"
}

test_catch_up_records_an_unsampled_tail() {
  local file
  make_world unsampled-tail
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 18:00:00')" y 0
  stop_log '2026-03-04 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "daily timer runs before sampling resumes: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_grep '| after 2026-03-03 06:00:00 PM PT (start unverified) | recovery unverified as of 2026-03-04 12:10:00 AM PT | up to 6h 10m 00s |' \
    "$file" "healthy last sample leaves a tail with unknown coverage"
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-04 00:12:00')" y 0
  stop_log '2026-03-04 00:13:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "daily reconciliation after sampling resumes: $OUT"
  assert_grep '| after 2026-03-03 06:00:00 PM PT (start unverified) | by 2026-03-04 12:12:00 AM PT (next sample) | up to 6h 12m 00s |' \
    "$file" "the next sample closes the prior day's observation interval"
  assert_no_grep 'recovery unverified' "$file" "the report replaced the unresolved tail"
  pass "catch-up retains observation gaps before the first resumed tick"
}

test_sampled_recovery_is_a_bound_until_restart_is_verified() {
  local file
  make_world sampled-recovery
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 10:00:00')" y 0
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 10:05:00')" n 120
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 10:10:00')" y 0
  stop_log '2026-03-04 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "report with sampled recovery only: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_grep '| 2026-03-03 10:03:00 AM PT | by 2026-03-03 10:10:00 AM PT (first healthy sample) | up to 7m 00s |' \
    "$file" "a healthy sample bounds when the watcher recovered"

  cycle '2026-03-03 10:06:00' '2026-03-04 00:20:00'
  stop_log '2026-03-04 00:25:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "reconcile after a confirmed restart becomes available: $OUT"
  assert_no_grep '10:03:00 AM PT |' "$file" "the cycle proves a three-minute interruption"
  stop_log '2026-03-04 00:25:00' --date 2026-03-03
  expect_code 0 "$RC" "rebuild with a confirmed restart: $OUT"
  assert_no_grep '10:03:00 AM PT |' "$file" "a freshly rendered report also omits the short interruption"
  pass "verified restarts refine sampled recovery bounds and remove short gaps"
}

test_card_revision_applies_to_overlapping_days() {
  local file
  make_world "overlap-$1"
  live_helm "$SESSION"
  card_at '2026-03-02 23:30:00' toolu_overlap Approval
  stop_log '2026-03-04 00:10:00' --catch-up-from 2026-03-02
  expect_code 0 "$RC" "reports while the prompt was open"
  assert_grep '| [withheld] | 2026-03-02 11:30:00 PM PT | still open |' \
    "$OUTDIR/firstmate-stop-log-20260303.md" "second-day report while the card stays open"
  if [ "$1" = answer ]; then
    answer_at '2026-03-04 02:00:00' toolu_overlap
  else
    stop_at '2026-03-04 02:00:00'
  fi
  stop_log '2026-03-05 00:10:00' --catch-up-from 2026-03-02
  expect_code 0 "$RC" "reports after the card closed"
  for file in "$OUTDIR"/firstmate-stop-log-2026030{2,3,4}.md; do
    assert_grep " | $2""2026-03-04 02:00:00 AM PT |" "$file" "each overlapping report has the final outcome"
    assert_no_grep '| still open |' "$file" "the outdated open row was replaced"
  done
  pass "scheduled reports reconcile $1 on each overlapping day"
}

test_prompt_withheld_from_transcript() {
  local file
  make_world withheld
  live_helm "$SESSION"
  cat > "$DIR/fakebin/herdr" <<SH
#!/usr/bin/env bash
case "\$*" in
  'session list --json --session default') echo '{"sessions":[{"name":"lab","running":true}]}' ;;
  'pane list --session lab') echo '{"result":{"panes":[{"pane_id":"w1:p1","terminal_id":"term-1"}]}}' ;;
  'pane process-info --pane w1:p1 --session lab')
    echo '{"result":{"process_info":{"pane_id":"w1:p1","shell_pid":$$}}}' ;;
  'pane get w1:p1 --session lab') echo '{"result":{"pane":{"pane_id":"w1:p1","terminal_id":"term-1"}}}' ;;
  'agent get w1:p1 --session lab') echo '{"result":{"agent":{"agent_status":"blocked","title":"PrivateValue"}}}' ;;
  *) exit 1 ;;
esac
SH
  stop_log '2026-03-04 00:10:00' --catch-up-from 2026-03-03
  expect_code 0 "$RC" "report during a withheld prompt: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_grep 'A prompt is open now (card timing is unavailable).' "$file" "open prompt without transcript"
  assert_no_grep PrivateValue "$file" "terminal title is private"
  stop_at '2026-03-03 22:00:00'
  stop_log '2026-03-04 00:10:00' --date 2026-03-03
  expect_code 0 "$RC" "report with a transcript that lacks the card: $OUT"
  assert_grep 'A prompt is open now (card timing is unavailable).' "$file" "open prompt without a card record"
  pass "an open prompt is reported even while Claude withholds the card"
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
  live_helm "$SESSION"
  stop_at '2026-03-03 08:00:00'
  card_at '2026-03-03 09:00:00' toolu_a Dismissed
  answer_at '2026-03-03 09:05:00' toolu_a true
  card_at '2026-03-03 09:10:00' toolu_b Abandoned
  stop_at '2026-03-03 09:20:00'
  card_at '2026-03-03 10:00:00' toolu_c 'Password: fake-secret-value'
  cycle '2026-03-03 00:00:00' '2026-03-03 09:30:00'
  stop_log '2026-03-03 12:00:00' --date 2026-03-03
  expect_code 0 "$RC" "a day in progress: $OUT"
  assert_grep 'Covers 2026-03-03 12:00:00 AM PT to 2026-03-03 12:00:00 PM PT.' "$file" "partial day"
  assert_grep '| [withheld] | 2026-03-03 09:00:00 AM PT | dismissed without an answer, 2026-03-03 09:05:00 AM PT |' "$file" "dismissed card"
  assert_grep '| [withheld] | 2026-03-03 09:10:00 AM PT | never answered, its turn ended 2026-03-03 09:20:00 AM PT |' "$file" "abandoned card"
  assert_grep '| [withheld] | 2026-03-03 10:00:00 AM PT | still open | 2h 00m 00s |' "$file" "redacted open card"
  assert_no_grep fake-secret-value "$file" "secret in the private report"
  assert_grep '2h 40m 00s, from 2026-03-03 09:20:00 AM PT (Stop) to 2026-03-03 12:00:00 PM PT (still open when this was written)' \
    "$file" "open stretch"
  assert_grep '| 2026-03-03 09:30:00 AM PT | recovery unverified as of 2026-03-03 12:00:00 PM PT | 2h 30m 00s |' "$file" "gap with no confirmed recovery"

  mkdir "$FMHOME/state/.watch.lock"
  printf '%s\n' "$$" > "$FMHOME/state/.watch.lock/pid"
  printf '%s\n' "$FMHOME" > "$FMHOME/state/.watch.lock/fm-home"
  printf '%s\n' "$FMHOME/bin/fm-watch.sh" > "$FMHOME/state/.watch.lock/watcher-path"
  printf '%s\n' 'stale identity' > "$FMHOME/state/.watch.lock/pid-identity"
  fm_touch_epoch "$(pacific_epoch '2026-03-03 11:00:00')" "$FMHOME/state/.watch.lock"
  : > "$FMHOME/state/.last-watcher-beat"
  stop_log '2026-03-03 12:00:00' --date 2026-03-03
  assert_grep 'recovery unverified as of' "$file" "fresh beacon from an unverified lock owner"
  FM_WAKE_NO_MKDIR=1 bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$$" > "$FMHOME/state/.watch.lock/pid-identity"

  answer_at '2026-03-03 10:30:00' toolu_c
  card_at '2026-03-03 10:45:00' toolu_pin 'PIN 4751'
  answer_at '2026-03-03 10:46:00' toolu_pin
  card_at '2026-03-03 10:47:00' toolu_key 'Key xy2'
  answer_at '2026-03-03 10:48:00' toolu_key
  card_at '2026-03-03 10:49:00' toolu_code 'Code=31a'
  answer_at '2026-03-03 10:50:00' toolu_code
  card_at '2026-03-03 10:51:00' toolu_underscore 'key_x4'
  answer_at '2026-03-03 10:52:00' toolu_underscore
  card_at '2026-03-03 10:53:00' toolu_compound 'DBPassword=badvalue'
  answer_at '2026-03-03 10:54:00' toolu_compound
  card_at '2026-03-03 10:55:00' toolu_unlabeled 'x7y9'
  answer_at '2026-03-03 10:56:00' toolu_unlabeled
  card_at '2026-03-03 10:57:00' toolu_bearer 'Bearer abcd'
  answer_at '2026-03-03 10:58:00' toolu_bearer
  stop_log '2026-03-03 12:00:00' --date 2026-03-03
  assert_grep '| 2026-03-03 09:30:00 AM PT | 2026-03-03 11:00:00 AM PT | 1h 30m 00s |' "$file" "gap ended by the verified watcher"
  assert_grep '| [withheld] | 2026-03-03 10:00:00 AM PT | 2026-03-03 10:30:00 AM PT |' "$file" "the answered card"
  assert_grep '| [withheld] | 2026-03-03 10:45:00 AM PT |' "$file" "short PIN"
  assert_grep '| [withheld] | 2026-03-03 10:47:00 AM PT |' "$file" "short key"
  assert_grep '| [withheld] | 2026-03-03 10:49:00 AM PT |' "$file" "short code"
  assert_grep '| [withheld] | 2026-03-03 10:51:00 AM PT |' "$file" "underscore-delimited key"
  assert_no_grep badvalue "$file" "a compound credential label cannot disclose its value"
  assert_no_grep x7y9 "$file" "a short opaque header is withheld"
  assert_no_grep abcd "$file" "a bearer credential is withheld"
  assert_no_grep '| still open |' "$file" "waiting status alone is not a card"
  pass "open cards, stretches and gaps say they are open"
}

test_failed_cycles_do_not_split_a_gap() {
  local file
  make_world failed-cycle
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  cycle '2026-03-03 00:00:00' '2026-03-03 10:00:00'
  printf 'watcher_pid=2\torigin=started\tstarted_at=%s\tended_at=%s\treason=confirmation-timeout\tlock_before=pid:2|identity:proc:456\n' \
    "$(pacific_epoch '2026-03-03 10:05:00')" "$(pacific_epoch '2026-03-03 10:06:00')" >> "$FMHOME/state/.watch-cycle-exits.log"
  printf 'watcher_pid=2\torigin=attached\tstarted_at=%s\tended_at=%s\treason=arm-interrupted\tlock_before=pid:2|identity:proc:789\n' \
    "$(pacific_epoch '2026-03-03 10:07:00')" "$(pacific_epoch '2026-03-03 10:08:00')" >> "$FMHOME/state/.watch-cycle-exits.log"
  cycle '2026-03-03 10:12:00' '2026-03-04 00:00:00'
  stop_log '2026-03-04 00:10:00' --date 2026-03-03
  expect_code 0 "$RC" "gap report: $OUT"
  assert_grep '| 2026-03-03 10:00:00 AM PT | 2026-03-03 10:12:00 AM PT | 12m 00s |' "$file" "confirmed cycle boundaries"
  pass "failed arms and interrupted observers cannot establish coverage"
}

test_owned_renewal_retains_coverage() {
  make_world renewal
  cycle '2026-03-03 00:00:00' '2026-03-03 06:00:00'
  printf 'watcher_pid=2\torigin=started\tstarted_at=%s\tended_at=%s\treason=arm-interrupted\tbeacon_age=30\tlock_before=pid:2|identity:proc:456\tlock_after=pid:none|identity:none\tsuccessor=none\n' \
    "$(pacific_epoch '2026-03-03 06:01:00')" "$(pacific_epoch '2026-03-03 12:00:00')" >> "$FMHOME/state/.watch-cycle-exits.log"
  cycle '2026-03-03 12:01:00' '2026-03-04 00:00:00'
  stop_log '2026-03-04 00:10:00' --date 2026-03-03
  expect_code 0 "$RC" "owned renewal: $OUT"
  assert_equals "$OUTDIR/firstmate-stop-log-20260303.md" "$OUT" "printed renewal report path"
  assert_grep 'None found in the watcher cycle log.' "$OUTDIR/firstmate-stop-log-20260303.md" "one-minute lease renewal is not a gap"
  pass "terminating a confirmed owned watcher retains the cycle coverage"
}

test_normal_exit_with_a_fresh_beacon_is_not_a_gap() {
  make_world normal-exit
  cycle '2026-03-03 00:00:00' '2026-03-03 10:00:00'
  cycle '2026-03-03 10:00:00' '2026-03-03 10:03:40' 220
  cycle '2026-03-03 10:05:09' '2026-03-04 00:00:00'
  stop_log '2026-03-04 00:10:00' --date 2026-03-03
  expect_code 0 "$RC" "the normal exit report: $OUT"
  assert_grep 'None found in the watcher cycle log.' "$OUTDIR/firstmate-stop-log-20260303.md" \
    "an 89-second handoff is below the gap limit"
  pass "a normal exit with a fresh beacon bounds the pre-ledger handoff"
}

test_sample_gap_survives_a_watcher_resuming() {
  local file
  make_world resumed
  cycle '2026-03-03 00:00:00' '2026-03-04 00:00:00'
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 12:00:00')" y 0
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 12:10:00')" y 0
  XDG_STATE_HOME="$DIR/samples" python3 "$ROOT/bin/fm_watcher_samples.py" "$FMHOME" \
    "$(pacific_epoch '2026-03-03 12:15:12')" y 0
  stop_log '2026-03-04 00:10:00' --date 2026-03-03
  expect_code 0 "$RC" "report after watching resumed: $OUT"
  file="$OUTDIR/firstmate-stop-log-20260303.md"
  assert_grep '| after 2026-03-03 12:00:00 PM PT (start unverified) | by 2026-03-03 12:10:00 PM PT (next sample) | up to 10m 00s |' \
    "$file" "healthy samples cannot erase the unobserved suspension"
  assert_no_grep 'up to 5m 12s' "$file" "timer accuracy does not create a false suspension"
  assert_grep 'Gaps before sample collection are inferred' "$file" "earlier coverage is marked as inferred"
  pass "observations retain an interior gap even after the same watcher resumes"
}

test_watcher_exit_does_not_hide_stale_beacon() {
  make_world stale-beacon
  cycle '2026-03-03 00:00:00' '2026-03-03 11:00:00' 3600
  cycle '2026-03-03 11:01:00' '2026-03-03 12:00:00' 0 'pid:3|identity:proc:456'
  cycle '2026-03-03 12:01:00' '2026-03-04 00:00:00'
  stop_log '2026-03-04 00:10:00' --date 2026-03-03
  expect_code 0 "$RC" "stale beacon report: $OUT"
  assert_equals "$OUTDIR/firstmate-stop-log-20260303.md" "$OUT" "printed stale beacon report path"
  assert_grep '| 2026-03-03 10:00:00 AM PT | 2026-03-03 11:01:00 AM PT | 1h 01m 00s |' \
    "$OUTDIR/firstmate-stop-log-20260303.md" "last own heartbeat, rather than process exit, establishes coverage"
  assert_grep '| after 2026-03-03 11:01:00 AM PT (start unverified) | 2026-03-03 12:01:00 PM PT | up to 1h 00m 00s |' \
    "$OUTDIR/firstmate-stop-log-20260303.md" "a different lock holder's beacon cannot confirm a gap start"
  pass "stale and foreign beacons cannot extend confirmed watcher coverage"
}

test_missing_data_is_said_not_invented() {
  local file="$TMP_ROOT/missing/out/firstmate-stop-log-20260303.md"
  make_world missing
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  expect_code 0 "$RC" "no data at all: $OUT"
  assert_grep 'No helm session transcript covers this day' "$file" "missing transcript"
  assert_grep 'The watcher cycle log holds no usable rows' "$file" "missing cycle log"
  assert_no_grep 'Total compact count' "$file" "a count was given with no transcript"

  live_helm "$SESSION"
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
  live_helm "$SESSION"
  stop_at '2026-03-03 08:00:00'
  stop_at '2026-03-03 09:00:00'
  stop_log '2026-03-03 09:30:00' --date 2026-03-03
  expect_code 0 "$RC" "record the first verified helm: $OUT"
  TRANSCRIPT="$TRANSCRIPTS/77777777-2222-3333-4444-555555555555.jsonl"
  stop_at '2026-03-03 09:45:00'
  compact_at '2026-03-03 09:46:00' 888 88
  card_at '2026-03-03 09:47:00' toolu_foreign ForeignCase
  TRANSCRIPT="$TRANSCRIPTS/99999999-2222-3333-4444-555555555555.jsonl"
  live_helm '99999999-2222-3333-4444-555555555555'
  compact_at '2026-03-03 11:00:00' 900 90
  card_at '2026-03-03 12:00:00' toolu_early 'Before first Stop'
  cycle '2026-03-03 00:00:00' '2026-03-04 00:00:00'
  stop_log '2026-03-05 09:00:00' --date 2026-03-03
  assert_grep "\`$SESSION\`" "$file" "first session"
  assert_grep "\`99999999-2222-3333-4444-555555555555\`" "$file" "second session"
  assert_grep '1h 00m 00s, from 2026-03-03 08:00:00 AM PT (Stop) to 2026-03-03 09:00:00 AM PT (Stop)' "$file" "first session stretch"
  assert_grep '| 2026-03-03 11:00:00 AM PT | 900 | 90 |' "$file" "compact before first Stop"
  assert_grep '| [withheld] | 2026-03-03 12:00:00 PM PT | still open |' "$file" "card before first Stop"
  assert_no_grep '77777777-2222-3333-4444-555555555555' "$file" "same-directory transcript without ownership proof"
  assert_no_grep ForeignCase "$file" "foreign card header"
  pass "a day with a helm restart reports both sessions"
}

test_bad_arguments_write_nothing() {
  local state_before
  make_history bad
  state_before=$(ls -A "$FMHOME/state")
  stop_log '2026-03-05 09:00:00' --date 2026-03-06
  expect_code 2 "$RC" "a future date"
  RC=0
  "$ROOT/bin/fm-stop-log.py" --home "$FMHOME" --out-dir "$FMHOME/state" >/dev/null 2>&1 || RC=$?
  expect_code 2 "$RC" "an output directory inside the home's state"
  RC=0
  "$ROOT/bin/fm-stop-log.py" --home "$OUTDIR" --out-dir "$OUTDIR" >/dev/null 2>&1 || RC=$?
  expect_code 2 "$RC" "a home with no state"
  assert_equals '' "$(ls "$OUTDIR")" "a refused run wrote a file"
  assert_equals "$state_before" "$(ls -A "$FMHOME/state")" "the home's state changed"
  stop_log '2026-03-05 09:00:00' --transcript "$TRANSCRIPT"
  expect_code 2 "$RC" "arbitrary transcript override"
  pass "bad arguments write nothing"
}

test_backfill_rejects_wrong_session_on_first_write
test_daily_entry_fields
test_backfill_counts_from_the_last_entry
test_scheduled_run_fills_missed_days
test_backfills_only_the_verified_events
test_scheduled_run_revisits_overnight_card recorded
test_scheduled_run_revisits_overnight_card missing
test_scheduled_run_finalizes_overnight_gap
test_catch_up_records_an_unsampled_tail
test_sampled_recovery_is_a_bound_until_restart_is_verified
test_card_revision_applies_to_overlapping_days answer ''
test_card_revision_applies_to_overlapping_days abandon 'never answered, its turn ended '
test_prompt_withheld_from_transcript
test_existing_file_is_kept_and_rerun_replaces_the_entry
test_open_problems_are_reported_as_open
test_failed_cycles_do_not_split_a_gap
test_owned_renewal_retains_coverage
test_normal_exit_with_a_fresh_beacon_is_not_a_gap
test_sample_gap_survives_a_watcher_resuming
test_watcher_exit_does_not_hide_stale_beacon
test_missing_data_is_said_not_invented
test_two_sessions_in_one_day
test_bad_arguments_write_nothing
