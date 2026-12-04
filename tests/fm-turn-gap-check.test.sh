#!/usr/bin/env bash
# Behavioral tests for bin/fm-turn-gap-check.sh, the notify-only alert for a
# Claude primary turn that runs past grace with no watcher.
#
# Each case builds a disposable primary root and home with a rewake auto-arm
# ledger bound to a live stand-in session process, then drives the real hook
# through its PreToolUse and Stop entry points.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-turn-gap-check)
CHECK="$ROOT/bin/fm-turn-gap-check.sh"
PAYLOAD='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"true"}}'
SESSION_PID=
SLEEPERS=()

stop_sleepers() {
  local pid
  for pid in ${SLEEPERS[@]+"${SLEEPERS[@]}"}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  SLEEPERS=()
}

# Sets SLEEPER to a new live stand-in process tracked for cleanup.
SLEEPER=
start_sleeper() {
  sleep 300 >/dev/null 2>&1 &
  SLEEPER=$!
  SLEEPERS+=("$SLEEPER")
}

# make_case <name>: a plain-checkout primary root and a home whose session lock
# names a live stand-in session, with one task in flight and a stale beacon.
make_case() {
  local name=$1 dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/root/bin" "$dir/home/state/inbox" "$dir/home/config"
  git init -q "$dir/root"
  printf '# lab\n' > "$dir/root/AGENTS.md"
  fm_write_meta "$dir/home/state/task.meta" "window=firstmate:fm-task" "kind=ship"
  printf '%s\n' "$SESSION_PID" > "$dir/home/state/.lock"
  printf 'captain note\n' > "$dir/home/state/inbox/1-note.md"
  printf '1\t1\tsignal\tk\tpayload\n' > "$dir/home/state/.wake-queue"
  fm_touch_epoch $(( $(date +%s) - 900 )) "$dir/home/state/.last-watcher-beat"
  printf '%s\n' "$dir"
}

# record_rewake <dir> <gen> <seconds-ago>: the ledger a Stop auto-arm writes
# when its watcher closed and it rewoke the session.
record_rewake() {
  local dir=$1 gen=$2 ago=$3 at
  at=$(( $(date +%s) - ago ))
  printf 'epoch=%s owner_pid=1 outcome=rewake updated_at=%s session_pid=%s recovery_generation=g\n' \
    "$gen" "$at" "$SESSION_PID" > "$dir/home/state/.claude-autoarm-epoch"
  fm_touch_epoch "$at" "$dir/home/state/.claude-autoarm-epoch"
}

record_watcher_lock() {
  local dir=$1 pid=$2 lock
  lock="$dir/home/state/.watch.lock"
  mkdir -p "$lock"
  printf '%s\n' "$pid" > "$lock/pid"
  printf '%s\n' "$dir/home" > "$lock/fm-home"
  printf '%s\n' "$ROOT/bin/fm-watch.sh" > "$lock/watcher-path"
  fm_test_pid_identity "$pid" > "$lock/pid-identity"
}

run_check() {
  local dir=$1
  shift
  printf '%s' "$PAYLOAD" | env -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_TURN_GAP_GRACE=60 "$@" "$CHECK"
}

run_stop() {
  local dir=$1
  printf '{"hook_event_name":"Stop"}' | env -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$dir/root" \
    FM_HOME="$dir/home" FM_TURN_GAP_GRACE=60 "$CHECK" --stop
}

protected_digest() {
  local dir=$1
  (cd "$dir/home/state" && cat inbox/1-note.md .wake-queue && ls -A inbox) | cksum
}

alert_count() {
  grep -c 'turn-gap:' "$1/home/state/.watch-triage.log" 2>/dev/null || printf '0\n'
}

test_fires_once_past_grace_without_watcher() {
  local dir out before rc
  dir=$(make_case fires)
  record_rewake "$dir" 7 120
  before=$(protected_digest "$dir")
  out=$(run_check "$dir"); rc=$?
  [ "$rc" -eq 0 ] || fail "the alert must never deny the tool call, rc=$rc"
  printf '%s' "$out" | jq -e '.systemMessage | test("no watcher running")' >/dev/null \
    || fail "past grace with no watcher must print one systemMessage, got: $out"
  printf '%s' "$out" | jq -e 'has("hookSpecificOutput") | not' >/dev/null \
    || fail "the alert must not carry a permission decision: $out"
  [ "$(alert_count "$dir")" -eq 1 ] || fail "expected one turn-gap triage line"
  grep -q 'rewake epoch 7 ' "$dir/home/state/.watch-triage.log" \
    || fail "the triage line must name the rewake generation"

  out=$(run_check "$dir")
  [ -z "$out" ] || fail "a second tool call in the same turn must stay silent, got: $out"
  [ "$(alert_count "$dir")" -eq 1 ] || fail "the same turn must log only once"
  [ "$(protected_digest "$dir")" = "$before" ] \
    || fail "the alert must not touch the captain inbox or the wake queue"
  pass "fm-turn-gap-check: fires once past grace with no watcher and leaves inbox and queue untouched"
}

test_stop_ends_turn_and_next_generation_alerts_again() {
  local dir out
  dir=$(make_case stop-rearm)
  record_rewake "$dir" 7 120
  out=$(run_check "$dir")
  [ -n "$out" ] || fail "setup: the first long turn must alert"
  run_stop "$dir" >/dev/null
  assert_absent "$dir/home/state/.claude-turn-gap-alerted" "Stop must clear the once-per-turn marker"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "after Stop the old rewake must not alert again, got: $out"

  # The next rewake follows that Stop; backdate the Stop so the new turn is
  # already past grace.
  fm_touch_epoch $(( $(date +%s) - 100 )) "$dir/home/state/.claude-turn-ended"
  record_rewake "$dir" 8 90
  out=$(run_check "$dir")
  [ -n "$out" ] || fail "a later rewake turn past grace must alert again"
  [ "$(alert_count "$dir")" -eq 2 ] || fail "expected one triage line per long turn"
  pass "fm-turn-gap-check: Stop ends the turn, and the next long rewake turn alerts again"
}

test_live_watcher_or_fresh_turn_stays_silent() {
  local dir out wpid
  dir=$(make_case live-watcher)
  record_rewake "$dir" 7 120
  start_sleeper
  wpid=$SLEEPER
  record_watcher_lock "$dir" "$wpid"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "a live identity-matched watcher holding the lock must stay silent, got: $out"

  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true
  out=$(run_check "$dir")
  [ -n "$out" ] || fail "a lock left by a dead watcher is no watcher and must alert"

  dir=$(make_case within-grace)
  record_rewake "$dir" 7 20
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "a turn inside grace must stay silent, got: $out"

  dir=$(make_case new-cycle)
  record_rewake "$dir" 7 120
  touch "$dir/home/state/.last-watcher-beat"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "a watcher beacon newer than the rewake means monitoring resumed, got: $out"
  [ "$(alert_count "$dir")" -eq 0 ] || fail "silent cases must not log"
  pass "fm-turn-gap-check: a live watcher, a turn inside grace, or a newer beacon stays silent"
}

test_out_of_scope_homes_stay_silent() {
  local dir out
  dir=$(make_case arming)
  printf 'epoch=7 owner_pid=1 outcome=arming updated_at=1\nid\n' > "$dir/home/state/.claude-autoarm-epoch"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "an arming ledger means a watcher cycle is in progress, got: $out"

  dir=$(make_case afk)
  record_rewake "$dir" 7 120
  : > "$dir/home/state/.afk"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "away mode owns supervision and must stay silent, got: $out"

  dir=$(make_case idle)
  record_rewake "$dir" 7 120
  rm -f "$dir/home/state/task.meta" "$dir/home/state/.wake-queue" "$dir/home/state/inbox/1-note.md"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "a home that no longer needs supervision must stay silent, got: $out"

  dir=$(make_case other-session)
  record_rewake "$dir" 7 120
  start_sleeper
  printf '%s\n' "$SLEEPER" > "$dir/home/state/.lock"
  out=$(run_check "$dir")
  [ -z "$out" ] || fail "a rewake bound to another session must stay silent, got: $out"

  dir=$(make_case cursor-host)
  record_rewake "$dir" 7 120
  out=$(printf '%s' '{"cursor_version":"1.0","hook_event_name":"preToolUse"}' \
    | env -u FM_STATE_OVERRIDE FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_TURN_GAP_GRACE=60 "$CHECK")
  [ -z "$out" ] || fail "a foreign host duplicate must stay silent, got: $out"
  pass "fm-turn-gap-check: arming, away, idle, foreign-session, and foreign-host cases stay silent"
}

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
start_sleeper
SESSION_PID=$SLEEPER
test_fires_once_past_grace_without_watcher
test_stop_ends_turn_and_next_generation_alerts_again
test_live_watcher_or_fresh_turn_stays_silent
test_out_of_scope_homes_stay_silent
stop_sleepers
