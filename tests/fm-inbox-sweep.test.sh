#!/usr/bin/env bash
# tests/fm-inbox-sweep.test.sh - a pending captain inbox note must keep
# surfacing after its one wake is gone. The incident this pins: a note's single
# `inbox:<id>` check wake was acknowledged (or never appended) while the note
# stayed in state/inbox, and nothing ever woke firstmate for it again. Drives the
# real bin/fm-inbox.sh, bin/fm-wake-drain.sh, and bin/fm-watch.sh in disposable
# homes; no harness is involved.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

INBOX_BIN="$ROOT/bin/fm-inbox.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
WATCH="$ROOT/bin/fm-watch.sh"

TMP_ROOT=$(fm_test_tmproot fm-inbox-sweep-tests)
WATCH_TEST_BIN="$TMP_ROOT/watch-bin"
mkdir "$WATCH_TEST_BIN" || fail "could not prepare watcher fixture"
WATCH_TEST_SLEEP=$(command -v sleep)
cat > "$WATCH_TEST_BIN/sleep" <<'SH'
#!/usr/bin/env bash
if [ "$1" = 29 ]; then
  printf '\n' >> "$FM_HOME/watch-polled"
  exec "$WATCH_TEST_SLEEP" 0.2
fi
exec "$WATCH_TEST_SLEEP" "$@"
SH
chmod +x "$WATCH_TEST_BIN/sleep" || fail "could not prepare poll recorder"

assert_eq() {  # <actual> <expected> <msg>
  assert_equals "$2" "$1" "$3"
}

# A disposable home in $CASE_HOME with one note, saved through the real `note`
# path, whose id is in $NOTE_ID. Sets globals, so call it without $(...).
new_home() {  # <name>
  local home="$TMP_ROOT/$1" out
  mkdir -p "$home/state" "$home/data" "$home/config"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$INBOX_BIN" note "fixture note for $1") \
    || fail "$1: fm-inbox.sh note failed"
  NOTE_ID=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$NOTE_ID" ] || fail "$1: note printed no id"
  CASE_HOME=$home
}

inbox() {  # <home> <subcommand> [args...]
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$INBOX_BIN" "$@"
}

drain() {  # <home> [args...]
  local home=$1
  shift
  FM_STATE_OVERRIDE="$home/state" "$DRAIN" "$@"
}

# Present and acknowledge every queued row, the way a handling turn does.
ack_queue() {  # <home>
  local home=$1 err ack
  err="$home/.ack.err"
  drain "$home" > /dev/null 2> "$err" || fail "drain before ack failed"
  ack=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh //p' "$err")
  [ -n "$ack" ] || fail "drain printed no acknowledgement command"
  # shellcheck disable=SC2086 # The printed arguments are word-split on purpose.
  drain "$home" $ack 2>/dev/null || fail "acknowledgement failed"
}

inbox_rows() {  # <home> <id>
  awk -F '\t' -v key="inbox:$2" '$3 == "check" && $4 == key { n++ } END { print n + 0 }' \
    "$1/state/.wake-queue" 2>/dev/null
}

start_watcher() {  # <home> [handling-successor: 1 (default) or 0]
  local home=$1 successor=${2:-1}
  rm -f -- "$home/watch-polled"
  PATH="$WATCH_TEST_BIN:$PATH" WATCH_TEST_SLEEP="$WATCH_TEST_SLEEP" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_WATCH_HANDLING_SUCCESSOR="$successor" FM_POLL=29 FM_GUARD_GRACE=300 FM_WATCHER_STALE_GRACE=300 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$home/watch.out" 2> "$home/watch.err" &
  WATCH_TEST_PID=$!
}

watcher_exited() {
  local deadline=$((SECONDS + 12))
  while kill -0 "$WATCH_TEST_PID" 2>/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.05
  done
}

stop_watcher() {
  kill -TERM "$WATCH_TEST_PID" 2>/dev/null || true
  watcher_exited || kill -KILL "$WATCH_TEST_PID" 2>/dev/null || true
  wait "$WATCH_TEST_PID" 2>/dev/null || true
}

wait_for_poll() {
  local home=$1 polls=${2:-1} deadline=$((SECONDS + 12))
  until [ -f "$home/watch-polled" ] && [ "$(wc -l < "$home/watch-polled")" -ge "$polls" ]; do
    if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$WATCH_TEST_PID" 2>/dev/null; then
      return 1
    fi
    sleep 0.05
  done
}

expect_rewake() {
  local home=$1
  watcher_exited || { stop_watcher; fail "watcher did not wake for $home"; }
  wait "$WATCH_TEST_PID" || fail "watcher failed: $(cat "$home/watch.err")"
  assert_eq "$(cat "$home/watch.out")" "check: captain inbox notes pending" "watcher delivers one content-free reason"
}

expect_quiet_poll() {
  local home=$1
  start_watcher "$home"
  wait_for_poll "$home" || { stop_watcher; fail "watcher did not complete a quiet poll for $home"; }
  stop_watcher
  assert_eq "$(cat "$home/watch.out")" "" "quiet poll delivers no wake"
}

test_stranded_note_gets_exactly_one_rewake() {
  local home id
  new_home stranded; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  [ "$(inbox_rows "$home" "$id")" -eq 0 ] || fail "stranded: setup left the original wake queued"
  [ -f "$home/state/inbox/$id.note" ] || fail "stranded: setup lost the pending note"

  if inbox "$home" sweep >/dev/null 2>&1; then
    fail "stranded: the public CLI must not re-wake existing notes"
  fi
  assert_eq "$(inbox_rows "$home" "$id")" 0 "stranded: only the watcher may re-wake the note"

  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "stranded: sweep must append exactly one wake"
  assert_contains "$(cat "$home/state/.wake-queue")" \
    "inbox:$id	check: captain inbox note $id" \
    "stranded: the re-wake must reuse the original key"
  assert_not_contains "$(cat "$home/state/.wake-queue")" 'fixture note for stranded' \
    "stranded: the re-wake must omit the note body"

  touch -t 200001010000 "$home/state/inbox/.rewake/$id" || fail "stranded: could not age re-wake"
  expect_quiet_poll "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "stranded: still exactly one wake while one is queued"
  pass "a stranded note gets exactly one re-wake and no duplicate while it is queued"
}

test_original_wake_still_queued_is_not_duplicated() {
  local home id
  new_home queued; home=$CASE_HOME; id=$NOTE_ID
  assert_contains "$(cat "$home/state/.wake-queue")" \
    "inbox:$id	check: captain inbox note $id" "queued: the initial wake uses the same ID-only format"
  assert_not_contains "$(cat "$home/state/.wake-queue")" 'fixture note for queued' "queued: note text stays out of the wake"
  expect_quiet_poll "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "queued: no second row beside the original"
  pass "a note whose original wake is still queued gets no second row"
}

test_other_wake_append_does_not_need_to_read_the_tail() {
  local home fakebin real_tail out
  new_home append-only; home=$CASE_HOME
  fakebin="$home/fakebin"
  real_tail=$(command -v tail)
  mkdir "$fakebin" || fail "append-only: could not prepare fixture"
  cat > "$fakebin/tail" <<'SH'
#!/usr/bin/env bash
[ "${!#}" != "$FM_STATE_OVERRIDE/.wake-queue" ] || exit 1
exec "$INBOX_TEST_TAIL" "$@"
SH
  chmod +x "$fakebin/tail" || fail "append-only: could not prepare queue tail failure"

  PATH="$fakebin:$PATH" INBOX_TEST_TAIL="$real_tail" \
    append_wake "$home/state" check other-check 'external check completed' || fail "append-only: generic wake append failed"
  out=$(drain "$home" 2>/dev/null) || fail "append-only: drain failed"
  assert_eq "$(printf '%s\n' "$out" | awk -F '\t' '$3 == "check" && $4 == "other-check" { print $5 }')" \
    'external check completed' "append-only: drain presents the unrelated wake"
  pass "unrelated wakes append even when reading the queue tail fails"
}

test_damaged_rows_do_not_hide_pending_notes() {
  local home invalid truncated out
  new_home damaged; home=$CASE_HOME; invalid=$NOTE_ID
  out=$(inbox "$home" note 'note with a truncated wake') || fail "damaged: second note failed"
  truncated=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$truncated" ] || fail "damaged: second note printed no id"
  ack_queue "$home"
  printf '1\tinvalid\tcheck\tinbox:%s\tinvalid sequence\n1\t2\tcheck\tinbox:%s' \
    "$invalid" "$truncated" > "$home/state/.wake-queue"

  start_watcher "$home"
  expect_rewake "$home"
  out=$(drain "$home" 2>/dev/null) || fail "damaged: drain failed"
  assert_eq "$(printf '%s\n' "$out" | awk -F '\t' -v key="inbox:$invalid" '$3 == "check" && $4 == key { print $5 }')" \
    "check: captain inbox note $invalid" "damaged: an invalid sequence must not suppress a wake"
  assert_eq "$(printf '%s\n' "$out" | awk -F '\t' -v key="inbox:$truncated" '$3 == "check" && $4 == key { print $5 }')" \
    "check: captain inbox note $truncated" "damaged: the new wake must be separate from the fragment"
  ack_queue "$home"
  assert_eq "$(inbox_rows "$home" "$invalid")" 0 "damaged: the replacement for the invalid row was acknowledged"
  assert_eq "$(inbox_rows "$home" "$truncated")" 0 "damaged: the replacement for the fragment was acknowledged"
  pass "the drain presents and acknowledges replacements for damaged wakes"
}

test_rewake_after_ack_waits_for_a_later_cycle() {
  local home id
  new_home cadence; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  start_watcher "$home"
  expect_rewake "$home"
  ack_queue "$home"

  expect_quiet_poll "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "cadence: no row inside the cadence"

  touch -t 200001010000 "$home/state/inbox/.rewake/$id" || fail "cadence: could not age re-wake"
  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "cadence: exactly one row on the later cycle"

  ack_queue "$home"
  touch -t 209901010000 "$home/state/inbox/.rewake/$id" || fail "cadence: could not future-date the re-wake"
  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "cadence: a future-dated record must allow one re-wake immediately"

  pass "recent re-wakes delay recovery while expired and future records allow it"
}

test_cadence_bookkeeping_does_not_block_inbox() {
  local home id mark seq out
  new_home record; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  mark="$home/state/inbox/.rewake/$id"
  seq="$home/state/.wake-queue.seq"
  mv "$seq" "$home/saved.seq" || fail "record: could not save the queue sequence"
  mkdir "$seq" || fail "record: could not block the queue append"
  expect_quiet_poll "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "record: the failed append left no wake"
  [ ! -e "$mark" ] || fail "record: the failed append left a cooldown"
  rmdir "$seq" || fail "record: could not remove the queue sequence blocker"
  mv "$home/saved.seq" "$seq" || fail "record: could not restore the queue sequence"

  mkdir -p "$mark" || fail "record: could not block marker creation"
  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "record: the first eligible poll published one wake"
  assert_contains "$(cat "$home/state/.watch-triage.log")" 're-wake time could not be recorded' "record: watcher reports the marker failure"
  expect_quiet_poll "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "record: a queued wake prevents a duplicate even without a cadence record"

  ack_queue "$home"
  out=$(inbox "$home" drain --ack "$id" 2> "$home/note-ack.err") || fail "record: marker cleanup blocked note acknowledgment"
  assert_eq "$out" "acked $id" "record: the acknowledgment reports the completed move"
  assert_contains "$(cat "$home/note-ack.err")" 'could not clear re-wake time' "record: acknowledgment reports the cleanup failure"
  [ -f "$home/state/inbox/handled/$id.note" ] && [ ! -e "$home/state/inbox/$id.note" ] \
    || fail "record: acknowledgment did not move the note"
  out=$(inbox "$home" drain --ack "$id" 2> "$home/note-ack.err") || fail "record: cleanup blocked repeat acknowledgment"
  assert_eq "$out" "already-acked $id" "record: a repeat acknowledgment preserves the handled result"
  pass "wake delivery and acknowledgment succeed despite cadence bookkeeping failures"
}

test_note_whose_wake_append_failed_is_swept() {
  local home id out
  home="$TMP_ROOT/lostwake"
  mkdir -p "$home/state/.wake-queue.seq" || fail "lostwake: could not block the append"
  if out=$(inbox "$home" note 'note whose first append fails' 2>/dev/null); then
    fail "lostwake: initial append should fail"
  fi
  id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$id" ] && [ -f "$home/state/inbox/$id.note" ] || fail "lostwake: note did not survive append failure"
  rmdir "$home/state/.wake-queue.seq" || fail "lostwake: could not restore the queue sequence"
  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "lostwake: exactly one row"
  pass "a note whose original wake was never queued is swept"
}

test_unreadable_queue_defers_inbox_wakes() {
  local home original id out fakebin real_awk
  new_home unreadable; home=$CASE_HOME; original=$NOTE_ID
  fakebin="$home/fakebin"
  real_awk=$(command -v awk)
  mkdir "$fakebin" || fail "unreadable: could not prepare fixture"
  cat > "$fakebin/awk" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_STATE_OVERRIDE/.wake-queue" ]; then
  exit 2
fi
exec "$INBOX_TEST_AWK" "$@"
SH
  chmod +x "$fakebin/awk" || fail "unreadable: could not prepare queue reader"

  if out=$(PATH="$fakebin:$PATH" INBOX_TEST_AWK="$real_awk" inbox "$home" note 'captured while reads fail' 2> "$home/note.err"); then
    fail "unreadable: note must report an unreadable queue"
  fi
  id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$id" ] && [ -f "$home/state/inbox/$id.note" ] || fail "unreadable: note did not survive read failure"
  assert_contains "$(cat "$home/note.err")" 'could not read the wake queue' "unreadable: note reports the read failure"
  assert_contains "$(cat "$home/note.err")" 'Wake delivery could not be confirmed' "unreadable: capture reports uncertainty about delivery"

  PATH="$fakebin:$PATH" INBOX_TEST_AWK="$real_awk" expect_quiet_poll "$home"
  assert_contains "$(cat "$home/state/.watch-triage.log")" 'could not read the wake queue' "unreadable: the watcher reports the read failure"
  assert_eq "$(inbox_rows "$home" "$original")" 1 "unreadable: the watcher must not duplicate the existing row"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "unreadable: neither producer may append under uncertainty"

  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$original")" 1 "unreadable: the original row is still queued"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "unreadable: normal reads let the watcher restore the missing wake"
  pass "capture and the watcher defer wakes when the queue cannot be read"
}

test_handled_notes_are_ignored() {
  local home id out
  new_home handled; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  start_watcher "$home"
  expect_rewake "$home"
  ack_queue "$home"
  [ -f "$home/state/inbox/.rewake/$id" ] || fail "handled: setup recorded no re-wake time"
  inbox "$home" drain --ack "$id" > /dev/null || fail "handled: drain --ack failed"
  [ ! -e "$home/state/inbox/.rewake/$id" ] || fail "handled: acknowledgment left a re-wake marker"

  expect_quiet_poll "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "handled: no row for a handled note"
  out=$(drain "$home" 2>/dev/null) || fail "handled: drain failed"
  assert_not_contains "$out" "PENDING CAPTAIN NOTES" "handled: the drain must not list a handled note"
  pass "handled notes are ignored by the sweep and the drain"
}

test_queue_lock_creation_failure_keeps_notes_pending() (
  local home id new_id recovery_home recovery_id fakebin real_mktemp note_pid ack_pid recovery_pid
  local note_rc=0 ack_rc=0 recovery_rc=0
  new_home deadline; home=$CASE_HOME; id=$NOTE_ID
  fakebin="$home/fakebin"
  real_mktemp=$(command -v mktemp)
  mkdir "$fakebin" || fail "deadline: could not prepare fixture"
  cat > "$fakebin/mktemp" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  */."$INBOX_TEST_LOCK".lock.owner.*) exit 1 ;;
esac
exec "$INBOX_TEST_MKTEMP" "$@"
SH
  chmod +x "$fakebin/mktemp" || fail "deadline: could not prepare lock creation failure"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"

  # shellcheck disable=SC2030,SC2031 # Each test subshell exports its own fixture home.
  export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
  PATH="$fakebin:$PATH" INBOX_TEST_MKTEMP="$real_mktemp" INBOX_TEST_LOCK=wake-queue \
    fm_run_timed 16 "$INBOX_BIN" note 'captured without a lock' > "$home/note.out" 2> "$home/note.err" &
  note_pid=$!
  PATH="$fakebin:$PATH" INBOX_TEST_MKTEMP="$real_mktemp" INBOX_TEST_LOCK=wake-queue \
    fm_run_timed 16 "$INBOX_BIN" drain --ack "$id" > "$home/ack.out" 2> "$home/ack.err" &
  ack_pid=$!
  recovery_home="$home/recovery"
  mkdir -p "$recovery_home/state" || fail "deadline: could not prepare recovery fixture"
  FM_HOME="$recovery_home" FM_STATE_OVERRIDE="$recovery_home/state" \
    PATH="$fakebin:$PATH" INBOX_TEST_MKTEMP="$real_mktemp" INBOX_TEST_LOCK=watcher-down \
    fm_run_timed 16 "$INBOX_BIN" note 'captured without a recovery lock' > "$home/recovery.out" 2> "$home/recovery.err" &
  recovery_pid=$!
  wait "$note_pid" || note_rc=$?
  wait "$ack_pid" || ack_rc=$?
  wait "$recovery_pid" || recovery_rc=$?
  assert_eq "$note_rc" 1 "deadline: capture fails before the test deadline"
  assert_eq "$ack_rc" 1 "deadline: acknowledgment fails before the test deadline"
  assert_contains "$(cat "$home/note.err")" 'Wake delivery could not be confirmed' "deadline: capture reports uncertainty about delivery"
  assert_contains "$(cat "$home/ack.err")" 'Pending notes remain' "deadline: acknowledgment reports that the note remains pending"
  new_id=$(sed -n 's/^queued //p' "$home/note.out")
  [ -n "$new_id" ] && [ -f "$home/state/inbox/$new_id.note" ] || fail "deadline: capture was not saved"
  [ -f "$home/state/inbox/$id.note" ] || fail "deadline: acknowledgment moved the note"
  assert_eq "$(inbox_rows "$home" "$new_id")" 0 "deadline: capture could not append without the lock"
  assert_eq "$recovery_rc" 1 "deadline: nested recovery lock failure returns before the test deadline"
  assert_contains "$(cat "$home/recovery.err")" 'Wake delivery could not be confirmed' "deadline: nested lock failure reports uncertainty about delivery"
  recovery_id=$(sed -n 's/^queued //p' "$home/recovery.out")
  [ -n "$recovery_id" ] && [ -f "$recovery_home/state/inbox/$recovery_id.note" ] \
    || fail "deadline: nested lock failure lost the saved note"
  [ ! -s "$recovery_home/state/.wake-queue" ] || fail "deadline: capture appended without the recovery lock"
  [ ! -e "$recovery_home/state/.wake-queue.lock" ] && [ ! -L "$recovery_home/state/.wake-queue.lock" ] \
    || fail "deadline: capture held the queue lock after the recovery deadline"
  pass "capture and acknowledgment leave notes pending after a lock deadline"
)

test_note_transitions_serialize_with_the_queue() (
  local disposition=$1 home id fakebin note_pid ack_pid attempt new_id
  new_home "locked-$disposition"; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  fakebin="$home/fakebin"
  mkdir "$fakebin" || fail "locked: could not prepare fixture"
  export REAL_SLEEP REAL_MV REAL_AWK
  REAL_SLEEP=$(command -v sleep)
  REAL_MV=$(command -v mv)
  REAL_AWK=$(command -v awk)
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ -n "${LOCK_WAITING:-}" ]; then
  : > "$LOCK_WAITING"
fi
exec "$REAL_SLEEP" "$@"
SH
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
"$REAL_MV" "$@" || exit $?
case "$1" in
  */inbox/.staging-*)
    : > "$FM_HOME/note.published"
    until [ -e "$FM_HOME/note.resume" ]; do
      "$REAL_SLEEP" 0.05
    done
    ;;
esac
SH
  cat > "$fakebin/awk" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_STATE_OVERRIDE/.wake-queue" ] && [ -f "$FM_HOME/refuse-queue-read" ]; then
  exit 2
fi
exec "$REAL_AWK" "$@"
SH
  chmod +x "$fakebin/sleep" "$fakebin/mv" "$fakebin/awk" || fail "locked: could not prepare fixture commands"

  # shellcheck disable=SC2030,SC2031 # Each test subshell exports its own fixture home.
  export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || fail "locked: could not hold queue lock"

  PATH="$fakebin:$PATH" "$INBOX_BIN" note 'new note' > "$home/note.out" 2> "$home/note.err" &
  note_pid=$!
  PATH="$fakebin:$PATH" LOCK_WAITING="$home/ack.waiting" "$INBOX_BIN" drain --ack "$id" > "$home/ack.out" &
  ack_pid=$!
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"; : > "$home/note.resume"; wait "$note_pid" "$ack_pid" 2>/dev/null || true' EXIT
  for ((attempt = 0; attempt < 50; attempt++)); do
    [ ! -f "$home/note.published" ] || [ ! -f "$home/ack.waiting" ] || break
    sleep 0.1
  done
  set -- "$home/state/inbox"/*.note
  assert_eq "$#" 2 "locked: capture publishes the new note while the queue is locked"
  [ -f "$home/state/inbox/$id.note" ] || fail "locked: acknowledgment moved the old note before acquiring the lock"
  [ ! -s "$home/state/.wake-queue" ] || fail "locked: publication must not append while the queue is locked"
  [ -f "$home/note.published" ] && [ -f "$home/ack.waiting" ] || fail "locked: both operations must reach the fixture barriers"

  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  wait "$ack_pid" || fail "locked: acknowledgment failed"
  set -- "$home/state/inbox"/*.note
  [ "$#" -eq 1 ] && [ -f "$1" ] || fail "locked: expected exactly one pending new note"
  new_id=${1##*/}
  new_id=${new_id%.note}
  assert_contains "$(inbox "$home" list)" 'new note' "locked: readers can see the complete note while capture is paused"
  [ -f "$home/state/inbox/handled/$id.note" ] || fail "locked: old note was not acknowledged"
  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$new_id")" 1 "locked: the watcher re-woke the newly published note"
  ack_queue "$home"
  if [ "$disposition" != pending ]; then
    inbox "$home" drain --ack "$new_id" >/dev/null || fail "locked: new note could not be handled"
  fi
  if [ "$disposition" = handled ]; then
    : > "$home/refuse-queue-read"
  elif [ "$disposition" = handled-timeout ]; then
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || fail "locked: could not hold the queue lock through capture's deadline"
  fi
  : > "$home/note.resume"
  wait "$note_pid" || fail "locked: capture failed after the watcher delivered its wake"
  assert_eq "$(sed -n 's/^queued //p' "$home/note.out")" "$new_id" "locked: delayed capture preserves the queued receipt"
  assert_eq "$(inbox_rows "$home" "$new_id")" 0 "locked: delayed capture must not add another wake"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "locked: no row was appended for the handled note"
  if [ "$disposition" != pending ]; then
    assert_contains "$(cat "$home/note.out")" 'firstmate already handled this note.' "locked: capture reports the handled note"
    [ ! -s "$home/note.err" ] || fail "locked: capture reported a failure for the handled note"
    pass "delayed capture reports the handled note with the $disposition fixture"
  else
    pass "delayed capture honors the wake already delivered by the watcher"
  fi
)

test_watcher_retries_busy_locks() (
  local home id recovery_lock polls
  new_home busy; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  mv "$home/state/inbox/$id.note" "$home/stranded.note" || fail "busy: could not stage the stranded note"
  # shellcheck disable=SC2030,SC2031 # Each test subshell exports its own fixture home.
  export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  recovery_lock="$STATE/.watcher-down.lock"
  start_watcher "$home"
  trap 'fm_lock_release "$recovery_lock"; fm_lock_release "$FM_WAKE_QUEUE_LOCK"; stop_watcher' EXIT

  wait_for_poll "$home" || fail "busy: the watcher did not finish starting: $(cat "$home/watch.err")"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || fail "busy: could not hold queue lock"
  mv "$home/stranded.note" "$home/state/inbox/$id.note" || fail "busy: could not publish the stranded note"
  polls=$(wc -l < "$home/watch-polled")
  wait_for_poll "$home" "$((polls + 1))" || fail "busy: the watcher stalled while the queue was locked"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "busy: the watcher must not append without the lock"

  fm_lock_acquire_wait "$recovery_lock" || fail "busy: could not hold recovery lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  polls=$(wc -l < "$home/watch-polled")
  wait_for_poll "$home" "$((polls + 1))" || fail "busy: the watcher stalled while the recovery record was locked"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "busy: the watcher must not append without updating recovery"

  fm_lock_release "$recovery_lock"
  expect_rewake "$home"
  trap - EXIT
  assert_eq "$(inbox_rows "$home" "$id")" 1 "busy: the next available poll re-wakes the pending note once"
  pass "the watcher polls through contention and retries on the next cycle"
)

test_drain_lists_pending_notes_on_an_empty_queue() {
  local home id out
  new_home drainview; home=$CASE_HOME; id=$NOTE_ID
  out=$(drain "$home" 2>/dev/null) || fail "drainview: drain failed"
  assert_contains "$out" "PENDING CAPTAIN NOTES" "drainview: section header"
  assert_eq "$(printf '%s\n' "$out" | awk '/^PENDING CAPTAIN NOTES / { getline; print }')" \
    "$id" "drainview: the pending row contains only the ID"
  ack_queue "$home"
  : > "$home/state/.wake-queue"
  out=$(drain "$home" 2>/dev/null) || fail "drainview: empty-queue drain failed"
  assert_contains "$out" "PENDING CAPTAIN NOTES" "drainview: listed even when the queue is empty"
  assert_eq "$(printf '%s\n' "$out" | awk '/^PENDING CAPTAIN NOTES / { getline; print }')" \
    "$id" "drainview: the pending row contains only the ID on an empty queue"
  pass "the drain lists pending captain note IDs even on an empty queue"
}

test_drain_lists_every_pending_note() {
  local home out i id ids
  new_home many; home=$CASE_HOME; ids=$NOTE_ID
  for i in {1..10}; do
    out=$(inbox "$home" note "extra note $i") || fail "many: extra note failed"
    id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
    [ -n "$id" ] || fail "many: extra note printed no id"
    ids="$ids"$'\n'"$id"
  done
  out=$(drain "$home" 2>/dev/null) || fail "many: drain failed"
  while IFS= read -r id; do
    grep -qxF -- "$id" <<< "$out" || fail "many: drain did not list $id"
  done <<< "$ids"
  pass "the pending-notes section lists all eleven IDs"
}

test_watcher_rewakes_a_stranded_note() {
  local home id second out
  new_home watcher; home=$CASE_HOME; id=$NOTE_ID
  out=$(inbox "$home" note 'another private note') || fail "watcher: extra note failed"
  second=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$second" ] || fail "watcher: extra note printed no id"
  ack_queue "$home"
  start_watcher "$home"
  expect_rewake "$home"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "watcher: exactly one durable row for the first note"
  assert_eq "$(inbox_rows "$home" "$second")" 1 "watcher: exactly one durable row for the second note"
  pass "the watcher re-wakes stranded notes through the durable queue"
}

test_sweep_logs_recovery_marker_failure() {
  local home id real_mktemp
  new_home markerfailure; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  real_mktemp=$(command -v mktemp)
  mkdir "$home/fakebin" || fail "markerfailure: could not prepare fixture"
  cat > "$home/fakebin/mktemp" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  "$FM_STATE_OVERRIDE"/.watcher-down.tmp.*)
    if [ ! -e "$FM_HOME/marker-write-failed" ]; then
      : > "$FM_HOME/marker-write-failed"
      exit 1
    fi
    ;;
esac
exec "$INBOX_TEST_MKTEMP" "$@"
SH
  chmod +x "$home/fakebin/mktemp" || fail "markerfailure: could not prepare marker writer"

  PATH="$home/fakebin:$PATH" INBOX_TEST_MKTEMP="$real_mktemp" start_watcher "$home" 0
  expect_rewake "$home"
  [ -f "$home/marker-write-failed" ] || fail "markerfailure: the fixture did not fail marker publication"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "markerfailure: the committed row survives"
  assert_contains "$(cat "$home/state/.watch-triage.log")" 'could not publish its recovery marker' \
    "markerfailure: the publication failure survives in the watcher log"
  pass "the watcher delivers a committed wake and logs a recovery marker failure"
}

# A sweep append that fails must not open a recovery episode: the note stays
# pending for the next cycle, and an ordinary (non-successor) watcher must not
# then announce "check: rearm-resurface" for a queue that holds nothing.
test_failed_sweep_append_opens_no_recovery_episode() {
  local fault home id marker marker_before marker_after seq same_bytes real_cat queue seq_before polls_ok
  for fault in directory full queue; do
    [ "$fault" != full ] || [ -c /dev/full ] || continue
    new_home "failedappend-$fault"; home=$CASE_HOME; id=$NOTE_ID
    ack_queue "$home"
    marker="$home/state/.watcher-down"
    case "$(cat "$marker")" in
      acked:*) ;;
      *) fail "failedappend-$fault: the fixture must start with an acknowledged recovery record" ;;
    esac
    if ! cp "$marker" "$home/recovery-before" || ! touch -t 200001010000 "$marker"; then
      fail "failedappend-$fault: could not save the original recovery record"
    fi
    if [ "$(uname)" = Darwin ]; then
      marker_before=$(/usr/bin/stat -f '%i:%m' "$marker") || fail "failedappend-$fault: could not stat the recovery record"
    else
      marker_before=$(stat -c '%i:%Y' "$marker") || fail "failedappend-$fault: could not stat the recovery record"
    fi

    seq="$home/state/.wake-queue.seq"
    queue="$home/state/.wake-queue"
    if [ "$fault" != queue ]; then
      rm -f -- "$seq" || fail "failedappend-$fault: could not remove the sequence file"
    fi
    if [ "$fault" = directory ]; then
      mkdir "$seq" || fail "failedappend-directory: could not block sequence writes"
      start_watcher "$home" 0
    elif [ "$fault" = full ]; then
      real_cat=$(command -v cat)
      if ! mkdir "$home/fakebin" || ! ln -s /dev/full "$seq"; then
        fail "failedappend-full: could not prepare the full device"
      fi
      cat > "$home/fakebin/cat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "$FM_STATE_OVERRIDE/.wake-queue.seq" ]; then
  exit 1
fi
exec "$INBOX_TEST_CAT" "$@"
SH
      chmod +x "$home/fakebin/cat" || fail "failedappend-full: could not prepare the sequence reader"
      PATH="$home/fakebin:$PATH" INBOX_TEST_CAT="$real_cat" LC_ALL=C start_watcher "$home" 0
    else
      seq_before=$(cat "$seq") || fail "failedappend-queue: could not read the original sequence"
      if [ ! -f "$queue" ] || [ -s "$queue" ] || ! chmod 0400 "$queue"; then
        fail "failedappend-queue: could not prepare an empty read-only queue"
      fi
      [ -r "$queue" ] && [ ! -w "$queue" ] || fail "failedappend-queue: permissions must block only writes"
      start_watcher "$home" 0
    fi
    polls_ok=1
    wait_for_poll "$home" 3 || polls_ok=0
    same_bytes=0
    cmp -s "$home/recovery-before" "$marker" && same_bytes=1
    if [ "$(uname)" = Darwin ]; then
      marker_after=$(/usr/bin/stat -f '%i:%m' "$marker" 2>/dev/null)
    else
      marker_after=$(stat -c '%i:%Y' "$marker" 2>/dev/null)
    fi
    stop_watcher
    if [ "$fault" = queue ]; then
      chmod 0600 "$queue" || fail "failedappend-queue: could not restore queue permissions"
      [ "$(cat "$seq")" -gt "$seq_before" ] || fail "failedappend-queue: the sequence write must succeed"
      [ ! -s "$queue" ] || fail "failedappend-queue: the rejected write must leave the queue empty"
    fi
    [ "$polls_ok" -eq 1 ] \
      || fail "failedappend-$fault: the watcher stopped polling after the failed append: $(cat "$home/watch.out") $(cat "$home/watch.err")"
    if [ "$fault" = full ]; then
      assert_contains "$(cat "$home/watch.err")" 'No space left on device' 'failedappend-full: the append hit ENOSPC'
    fi
    assert_contains "$(cat "$home/state/.watch-triage.log")" 'captain inbox sweep failed' "failedappend-$fault: the watcher attempted the append"
    assert_eq "$same_bytes" 1 "failedappend-$fault: the original recovery marker bytes must survive"
    assert_eq "$marker_after" "$marker_before" "failedappend-$fault: the recovery marker inode and mtime must survive"
    assert_eq "$(cat "$home/watch.out")" "" "failedappend-$fault: no rearm-resurface wake follows the failed append"
    assert_eq "$(inbox_rows "$home" "$id")" 0 "failedappend-$fault: the failed append queued no row"
    [ -f "$home/state/inbox/$id.note" ] || fail "failedappend-$fault: the note must stay pending for a later cycle"
  done
  pass "a failed sweep append opens no recovery episode and causes no rearm-resurface"
}

test_stranded_note_gets_exactly_one_rewake
test_original_wake_still_queued_is_not_duplicated
test_other_wake_append_does_not_need_to_read_the_tail
test_damaged_rows_do_not_hide_pending_notes
test_rewake_after_ack_waits_for_a_later_cycle
test_cadence_bookkeeping_does_not_block_inbox
test_note_whose_wake_append_failed_is_swept
test_unreadable_queue_defers_inbox_wakes
test_handled_notes_are_ignored
test_queue_lock_creation_failure_keeps_notes_pending || exit 1
test_note_transitions_serialize_with_the_queue pending || exit 1
test_note_transitions_serialize_with_the_queue handled || exit 1
test_note_transitions_serialize_with_the_queue handled-timeout || exit 1
test_watcher_retries_busy_locks || exit 1
test_drain_lists_pending_notes_on_an_empty_queue
test_drain_lists_every_pending_note
test_watcher_rewakes_a_stranded_note
test_sweep_logs_recovery_marker_failure
test_failed_sweep_append_opens_no_recovery_episode
