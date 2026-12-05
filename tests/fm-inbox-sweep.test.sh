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

  out=$(FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep) || fail "stranded: sweep failed"
  assert_eq "$out" "check: captain inbox note $id - fixture note for stranded" \
    "stranded: sweep must print the same wake line note appends"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "stranded: sweep must append exactly one wake"
  assert_contains "$(cat "$home/state/.wake-queue")" \
    "inbox:$id	check: captain inbox note $id - fixture note for stranded" \
    "stranded: the re-wake must reuse note's key and text"

  out=$(FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep) || fail "stranded: second sweep failed"
  assert_eq "$out" "" "stranded: a queued re-wake must not be duplicated"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "stranded: still exactly one wake while one is queued"
  pass "a stranded note gets exactly one re-wake and no duplicate while it is queued"
}

test_original_wake_still_queued_is_not_duplicated() {
  local home id out
  new_home queued; home=$CASE_HOME; id=$NOTE_ID
  out=$(FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep) || fail "queued: sweep failed"
  assert_eq "$out" "" "queued: the note's own wake is still queued"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "queued: no second row beside the original"
  pass "a note whose original wake is still queued gets no second row"
}

test_rewake_after_ack_waits_for_a_later_cycle() {
  local home id out
  new_home cadence; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep > /dev/null || fail "cadence: first sweep failed"
  ack_queue "$home"

  out=$(FM_INBOX_REWAKE_SECS=300 inbox "$home" sweep) || fail "cadence: early sweep failed"
  assert_eq "$out" "" "cadence: a just-acknowledged re-wake must not repeat inside the cadence"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "cadence: no row inside the cadence"

  out=$(FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep) || fail "cadence: later sweep failed"
  assert_contains "$out" "captain inbox note $id" "cadence: a still-pending note re-wakes on a later cycle"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "cadence: exactly one row on the later cycle"

  # Default cadence: a freshly saved note whose append failed is not re-woken
  # inside the window, so sweep never races note's own wake.
  ack_queue "$home"
  rm -rf "$home/state/inbox/.rewake"
  touch "$home/state/inbox/$id.note"
  out=$(inbox "$home" sweep) || fail "cadence: default sweep failed"
  assert_eq "$out" "" "cadence: default cadence waits on a fresh note"
  pass "an acknowledged re-wake repeats only on a later cycle while the note is pending"
}

test_note_whose_wake_append_failed_is_swept() {
  local home id out
  new_home lostwake; home=$CASE_HOME; id=$NOTE_ID
  # The note was saved, but its one wake never reached the queue.
  : > "$home/state/.wake-queue"
  out=$(FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep) || fail "lostwake: sweep failed"
  assert_contains "$out" "captain inbox note $id" "lostwake: a note with no wake row must be woken"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "lostwake: exactly one row"
  pass "a note whose original wake was never queued is swept"
}

test_handled_notes_are_ignored() {
  local home id out
  new_home handled; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep > /dev/null || fail "handled: setup sweep failed"
  ack_queue "$home"
  [ -f "$home/state/inbox/.rewake/$id" ] || fail "handled: setup recorded no re-wake time"
  inbox "$home" drain --ack "$id" > /dev/null || fail "handled: drain --ack failed"

  out=$(FM_INBOX_REWAKE_SECS=0 inbox "$home" sweep) || fail "handled: sweep failed"
  assert_eq "$out" "" "handled: an acknowledged note must never be swept"
  assert_eq "$(inbox_rows "$home" "$id")" 0 "handled: no row for a handled note"
  [ ! -e "$home/state/inbox/.rewake/$id" ] || fail "handled: the re-wake time outlived its note"
  out=$(drain "$home" 2>/dev/null) || fail "handled: drain failed"
  assert_not_contains "$out" "PENDING CAPTAIN NOTES" "handled: the drain must not list a handled note"
  pass "handled notes are ignored by the sweep and the drain"
}

test_drain_lists_pending_notes_on_an_empty_queue() {
  local home id out
  new_home drainview; home=$CASE_HOME; id=$NOTE_ID
  out=$(drain "$home" 2>/dev/null) || fail "drainview: drain failed"
  assert_contains "$out" "PENDING CAPTAIN NOTES" "drainview: section header"
  assert_contains "$out" "$id age=" "drainview: id and age"
  assert_contains "$out" "s wake queued" "drainview: a queued wake is named"
  assert_not_contains "$out" "no wake queued" "drainview: the queued wake is not reported missing"
  ack_queue "$home"
  : > "$home/state/.wake-queue"
  out=$(drain "$home" 2>/dev/null) || fail "drainview: empty-queue drain failed"
  assert_contains "$out" "PENDING CAPTAIN NOTES" "drainview: listed even when the queue is empty"
  assert_contains "$out" "$id age=" "drainview: id and age on the empty queue"
  assert_contains "$out" "no wake queued" "drainview: a stranded note is named as having no wake"
  pass "the drain lists pending captain notes with id and age even on an empty queue"
}

test_drain_section_is_bounded() {
  local home out i
  new_home bounded; home=$CASE_HOME
  for i in 1 2 3; do
    inbox "$home" note "extra note $i" > /dev/null || fail "bounded: extra note failed"
  done
  out=$(FM_DRAIN_INBOX_LIMIT=2 drain "$home" 2>/dev/null) || fail "bounded: drain failed"
  assert_eq "$(printf '%s\n' "$out" | grep -c ' age=')" 2 "bounded: at most the limit is listed"
  assert_contains "$out" "PENDING CAPTAIN NOTES: 2 more not shown" "bounded: the remainder is counted"
  pass "the pending-notes section is bounded"
}

test_watcher_rewakes_a_stranded_note() {
  local home id out pid fakebin
  new_home watcher; home=$CASE_HOME; id=$NOTE_ID
  ack_queue "$home"
  fakebin="$home/fakebin"
  mkdir -p "$fakebin"
  out="$home/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_INBOX_REWAKE_SECS=0 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fail "watcher: never woke for the stranded note"; }
  assert_eq "$(cat "$out")" "check: captain inbox note $id - fixture note for watcher" \
    "watcher: the wake line names the stranded note"
  assert_eq "$(inbox_rows "$home" "$id")" 1 "watcher: exactly one durable row"
  pass "the watcher re-wakes a stranded note through the durable queue"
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
test_drain_lists_pending_notes_on_an_empty_queue
test_drain_section_is_bounded
test_watcher_rewakes_a_stranded_note
