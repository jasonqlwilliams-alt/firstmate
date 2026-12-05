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

test_stranded_note_gets_exactly_one_rewake() {
  local home id out
  new_home stranded; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  [ "$(inbox_rows "$home" "$id")" -eq 0 ] || fail "stranded: setup left the original wake queued"
  [ -f "$home/state/inbox/$id.note" ] || fail "stranded: setup lost the pending note"

  out=$(inbox "$home" sweep) || fail "stranded: sweep failed"
  assert_eq "$out" "check: captain inbox note $id" \
    "stranded: sweep prints only the note identifier in the wake line"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "stranded: sweep must append exactly one wake"
  assert_contains "$(cat "$home/state/.wake-queue")" \
    "inbox:$id	check: captain inbox note $id" \
    "stranded: the re-wake must reuse the original key"
  assert_not_contains "$(cat "$home/state/.wake-queue")" 'fixture note for stranded' \
    "stranded: the re-wake must omit the note body"

  touch -t 200001010000 "$home/state/inbox/.rewake/$id" || fail "stranded: could not age re-wake"
  out=$(inbox "$home" sweep) || fail "stranded: second sweep failed"
  assert_eq "$out" "" "stranded: a queued re-wake must not be duplicated"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "stranded: still exactly one wake while one is queued"
  pass "a stranded note gets exactly one re-wake and no duplicate while it is queued"
}

test_original_wake_still_queued_is_not_duplicated() {
  local home id out
  new_home queued; home=$CASE_HOME; id=$NOTE_ID
  out=$(inbox "$home" sweep) || fail "queued: sweep failed"
  assert_eq "$out" "" "queued: the note's own wake is still queued"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "queued: no second row beside the original"
  pass "a note whose original wake is still queued gets no second row"
}

test_rewake_after_ack_waits_for_a_later_cycle() {
  local home id out
  new_home cadence; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  inbox "$home" sweep > /dev/null || fail "cadence: first sweep failed"
  ack_queue "$home"

  out=$(inbox "$home" sweep) || fail "cadence: early sweep failed"
  assert_eq "$out" "" "cadence: a just-acknowledged re-wake must not repeat inside the cadence"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "cadence: no row inside the cadence"

  touch -t 200001010000 "$home/state/inbox/.rewake/$id" || fail "cadence: could not age re-wake"
  out=$(inbox "$home" sweep) || fail "cadence: later sweep failed"
  assert_contains "$out" "captain inbox note $id" "cadence: a still-pending note re-wakes on a later cycle"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "cadence: exactly one row on the later cycle"

  pass "an acknowledged re-wake repeats only on a later cycle while the note is pending"
}

test_note_whose_wake_append_failed_is_swept() {
  local home id out
  home="$TMP_ROOT/lostwake"
  mkdir -p "$home/state/.wake-queue" || fail "lostwake: could not block the append"
  if out=$(inbox "$home" note 'note whose first append fails' 2>/dev/null); then
    fail "lostwake: initial append should fail"
  fi
  id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$id" ] && [ -f "$home/state/inbox/$id.note" ] || fail "lostwake: note did not survive append failure"
  rmdir "$home/state/.wake-queue" || fail "lostwake: could not restore the queue"
  out=$(inbox "$home" sweep) || fail "lostwake: sweep failed"
  assert_contains "$out" "captain inbox note $id" "lostwake: a note with no wake row must be woken"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "lostwake: exactly one row"
  pass "a note whose original wake was never queued is swept"
}

test_handled_notes_are_ignored() {
  local home id out
  new_home handled; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  inbox "$home" sweep > /dev/null || fail "handled: setup sweep failed"
  ack_queue "$home"
  [ -f "$home/state/inbox/.rewake/$id" ] || fail "handled: setup recorded no re-wake time"
  inbox "$home" drain --ack "$id" > /dev/null || fail "handled: drain --ack failed"

  out=$(inbox "$home" sweep) || fail "handled: sweep failed"
  assert_eq "$out" "" "handled: an acknowledged note must never be swept"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "handled: no row for a handled note"
  [ ! -e "$home/state/inbox/.rewake/$id" ] || fail "handled: the re-wake time outlived its note"
  out=$(drain "$home" 2>/dev/null) || fail "handled: drain failed"
  assert_not_contains "$out" "PENDING CAPTAIN NOTES" "handled: the drain must not list a handled note"
  pass "handled notes are ignored by the sweep and the drain"
}

test_note_transitions_serialize_with_the_queue() (
  local home id fakebin note_pid ack_pid attempt new_id
  new_home locked; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  fakebin="$home/fakebin"
  mkdir "$fakebin" || fail "locked: could not prepare fixture"
  export REAL_SLEEP
  REAL_SLEEP=$(command -v sleep)
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
: > "$LOCK_WAITING"
exec "$REAL_SLEEP" "$@"
SH
  chmod +x "$fakebin/sleep" || fail "locked: could not prepare wait recorder"

  export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || fail "locked: could not hold queue lock"
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT

  PATH="$fakebin:$PATH" LOCK_WAITING="$home/note.waiting" "$INBOX_BIN" note 'new note' > "$home/note.out" &
  note_pid=$!
  PATH="$fakebin:$PATH" LOCK_WAITING="$home/ack.waiting" "$INBOX_BIN" drain --ack "$id" > "$home/ack.out" &
  ack_pid=$!
  for ((attempt = 0; attempt < 50; attempt++)); do
    [ ! -f "$home/note.waiting" ] || [ ! -f "$home/ack.waiting" ] || break
    sleep 0.1
  done
  set -- "$home/state/inbox"/*.note
  assert_eq "$*" "$home/state/inbox/$id.note" "locked: publication and acknowledgment wait behind the queue lock"
  [ -f "$home/note.waiting" ] && [ -f "$home/ack.waiting" ] || fail "locked: both operations must wait"

  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  wait "$note_pid" && wait "$ack_pid" || fail "locked: a note transition failed"
  new_id=$(sed -n 's/^queued //p' "$home/note.out")
  [ -f "$home/state/inbox/$new_id.note" ] || fail "locked: new note was not published"
  [ -f "$home/state/inbox/handled/$id.note" ] || fail "locked: old note was not acknowledged"
  assert_eq "$(inbox_rows "$home" "$new_id")" 1 "locked: the new note has exactly one row"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "locked: no row was appended for the handled note"
  pass "publication and acknowledgment serialize with the queue"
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
  local home id second out pid
  new_home watcher; home=$CASE_HOME; id=$NOTE_ID
  out=$(inbox "$home" note 'another private note') || fail "watcher: extra note failed"
  second=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$second" ] || fail "watcher: extra note printed no id"
  ack_queue "$home"
  out="$home/watch.out"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fail "watcher: never woke for the stranded note"; }
  assert_eq "$(cat "$out")" "check: captain inbox notes pending" \
    "watcher: a single content-free reason covers both stranded notes"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "watcher: exactly one durable row for the first note"
  assert_eq "$(inbox_rows "$home" "$second")" 1 "watcher: exactly one durable row for the second note"
  pass "the watcher re-wakes stranded notes through the durable queue"
}

wait_for_exit() {  # <pid> <ticks>
  local pid=$1 limit=$2 i=0
  while [ "$i" -lt "$limit" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_stranded_note_gets_exactly_one_rewake
test_original_wake_still_queued_is_not_duplicated
test_rewake_after_ack_waits_for_a_later_cycle
test_note_whose_wake_append_failed_is_swept
test_handled_notes_are_ignored
test_note_transitions_serialize_with_the_queue || exit 1
test_drain_lists_pending_notes_on_an_empty_queue
test_drain_lists_every_pending_note
test_watcher_rewakes_a_stranded_note
