#!/usr/bin/env bash
# Drive the tracked Claude commands beneath a real lock-owning process.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOTE_ID=1796399369-2mE2nr

run_hook() {
  local dir=$1 event=$2 command payload
  shift 2
  command=$(jq -er --arg event "$event" '
    .hooks[$event][].hooks[].command | select(contains("/bin/fm-turn-gap-check.sh"))
  ' "$ROOT/.claude/settings.json") || return 1
  payload=${HOOK_PAYLOAD:-"{\"hook_event_name\":\"$event\",\"session_id\":\"turn-gap-test\"}"}
  printf '%s\n' "$payload" | env -u FM_STATE_OVERRIDE -u FM_TURN_GAP_LOG \
    -u GROK_AGENT -u GROK_HOOK_EVENT CLAUDE_PROJECT_DIR="$ROOT" \
    FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_TURN_GAP_GRACE=60 \
    PATH="$TMP_ROOT/clock:$PATH" FM_TEST_REAL_DATE="$REAL_DATE" \
    FM_TEST_NOW="$(date +%s)" "$@" bash -c "$command"
}

case "${1:-}" in
  --guest)
    TMP_ROOT=$2
    REAL_DATE=$(command -v date)
    run_hook "$3" "$4"
    exit $?
    ;;
  --owner) TMP_ROOT=$2 ;;
  *)
    TMP_ROOT=$(fm_test_tmproot fm-turn-gap-check) || exit 1
    mkdir -p "$TMP_ROOT/clock"
    ln -s /bin/bash "$TMP_ROOT/claude"
    cat > "$TMP_ROOT/clock/date" <<'SH'
#!/usr/bin/env bash
if [ "$*" = +%s ]; then
  printf '%s\n' "$FM_TEST_NOW"
else
  exec "$FM_TEST_REAL_DATE" "$@"
fi
SH
    chmod +x "$TMP_ROOT/clock/date"
    "$TMP_ROOT/claude" "$0" --owner "$TMP_ROOT"
    exit $?
    ;;
esac

REAL_DATE=$(command -v date)
PIDS=()
cleanup() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  fm_test_cleanup
}
trap cleanup EXIT

make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/root/bin" "$dir/home/state"
  git init -q "$dir/root" || fail "could not initialize primary fixture"
  printf '# lab\n' > "$dir/root/AGENTS.md"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s\n' "$dir"
}

start_turn() {
  local dir=$1 age=$2
  [ -z "$(run_hook "$dir" UserPromptSubmit FM_TEST_NOW="$(( $(date +%s) - age ))")" ] \
    || fail "prompt submission must be silent"
}

record_rewake() {
  local dir=$1 at
  at=$(( $(date +%s) - 120 ))
  printf 'epoch=7 owner_pid=1 outcome=rewake updated_at=%s session_pid=%s recovery_generation=g\n' \
    "$at" "$$" > "$dir/home/state/.claude-autoarm-epoch"
  fm_touch_epoch "$at" "$dir/home/state/.claude-autoarm-epoch"
}

record_live_lock() {
  local lock=$1 pid=$2
  mkdir -p "$lock"
  printf '%s\n' "$pid" > "$lock/pid"
  fm_test_pid_identity "$pid" > "$lock/pid-identity"
}

seed_pending_work() {
  local dir=$1
  mkdir "$dir/home/state/inbox"
  printf 'id=%s\nat=2026-12-04T16:00:00Z\nsource=text\n--\ncaptain note\n' "$NOTE_ID" > "$dir/note.expected"
  cp "$dir/note.expected" "$dir/home/state/inbox/$NOTE_ID.note"
  printf '1\t1796399369\tcheck\tinbox:%s\tcheck: captain note\n' "$NOTE_ID" > "$dir/queue.expected"
  cp "$dir/queue.expected" "$dir/home/state/.wake-queue"
}

assert_pending_work() {
  local dir=$1 listed
  listed=$(env -u FM_STATE_OVERRIDE FM_HOME="$dir/home" "$ROOT/bin/fm-inbox.sh" list)
  [ "$listed" = "$NOTE_ID"$'\n    captain note' ] || fail "the valid note must remain pending"
  cmp -s "$dir/note.expected" "$dir/home/state/inbox/$NOTE_ID.note" || fail "the pending note changed"
  [ "$(ls -A "$dir/home/state/inbox")" = "$NOTE_ID.note" ] || fail "the inbox acquired extra entries"
  cmp -s "$dir/queue.expected" "$dir/home/state/.wake-queue" || fail "the wake queue changed"
}

assert_notice() {
  printf '%s\n' "$1" | jq -se \
    'length == 1 and (.[0] | keys == ["systemMessage"] and (.systemMessage | contains("no watcher running")))' \
    >/dev/null || fail "expected one notify-only message, got: $1"
}

test_prompt_turns() {
  local dir out log
  dir=$(make_case prompt)
  seed_pending_work "$dir"
  log="$dir/home/state/turn-gap.log"

  start_turn "$dir" 20
  [ -z "$(run_hook "$dir" PreToolUse)" ] || fail "a turn inside grace must stay silent"
  assert_absent "$log" "a turn inside grace must not log"
  assert_notice "$(run_hook "$dir" PreToolUse FM_TEST_NOW="$(( $(date +%s) + 120 ))")"
  [ -z "$(run_hook "$dir" PreToolUse FM_TEST_NOW="$(( $(date +%s) + 120 ))")" ] \
    || fail "the same turn must not alert twice"
  [ -z "$(run_hook "$dir" Stop FM_TEST_NOW="$(( $(date +%s) + 120 ))")" ] \
    || fail "Stop must not repeat an in-turn notice"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the fresh session's first turn must append one event"
  assert_pending_work "$dir"

  start_turn "$dir" 120
  out=$(run_hook "$dir" Stop)
  assert_notice "$out"
  [ -z "$(run_hook "$dir" Stop)" ] || fail "a retired turn must not alert again"
  [ "$(wc -l < "$log")" -eq 2 ] || fail "Stop must append one event after a long turn without tools"
  tail -n 1 "$log" | grep -Eq '^\[[0-9T:+-]+\] turn-gap: turn_started_at=[0-9]+ elapsed=[0-9]+s grace=60s checkpoint=stop no live watcher lock holder or watcher process$' \
    || fail "the stop log must record its timestamp, turn start, grace, checkpoint, and both absences"
  assert_pending_work "$dir"
  pass "fresh Claude turns notify once at tool use or Stop and preserve the inbox and queue"
}

test_rewake_stop_and_external_log() {
  local dir log
  dir=$(make_case rewake)
  log="$dir/operator stop.log"
  printf 'existing operator entry\n' > "$log"
  record_rewake "$dir"
  [ -z "$(run_hook "$dir" PreToolUse FM_TEST_NOW="$(( $(date +%s) - 100 ))")" ] \
    || fail "the rewake turn is within grace at its first tool call"
  printf 'epoch=8 owner_pid=1 outcome=arming updated_at=%s\n' "$(date +%s)" > "$dir/home/state/.claude-autoarm-epoch"
  assert_notice "$(run_hook "$dir" Stop FM_TURN_GAP_LOG="$log")"
  [ "$(wc -l < "$log")" -eq 2 ] && [ "$(head -n 1 "$log")" = "existing operator entry" ] \
    || fail "the configured stop log must append after the operator's existing entry"
  assert_absent "$dir/home/state/turn-gap.log" "the override must select the external log"
  assert_absent "$dir/home/state/.watch-triage.log" "the watcher debug log must not receive turn-gap events"
  pass "the rewake start survives auto-arm ledger rotation and Stop appends to the configured log"
}

test_current_supervision() {
  local dir lock pid script gate attempt other_home
  dir=$(make_case watcher)
  start_turn "$dir" 120
  lock="$dir/home/state/.watch.lock"
  sleep 300 &
  pid=$!
  PIDS+=("$pid")
  record_live_lock "$lock" "$pid"
  printf '%s\n' "$dir/home" > "$lock/fm-home"
  printf '%s\n' "$ROOT/bin/fm-watch.sh" > "$lock/watcher-path"
  [ -z "$(run_hook "$dir" PreToolUse)" ] || fail "an identity-matched live lock holder must suppress the alert"
  kill "$pid" && wait "$pid" 2>/dev/null
  PIDS=()
  touch "$dir/home/state/.last-watcher-beat"

  script="$TMP_ROOT/watch fixture/bin/fm-watch.sh"
  gate="$TMP_ROOT/watcher-gate"
  mkdir -p "${script%/*}"
  mkfifo "$gate"
  cat > "$script" <<'SH'
#!/usr/bin/env bash
exec 3<>"$WATCHER_GATE"
: > "$WATCHER_READY"
read -r unused <&3
SH
  chmod +x "$script"
  env -u FM_STATE_OVERRIDE FM_HOME="$dir/home" WATCHER_GATE="$gate" WATCHER_READY="$gate.ready" "$script" &
  pid=$!
  PIDS+=("$pid")
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    [ ! -f "$gate.ready" ] || break
    sleep 0.1
  done
  [ -f "$gate.ready" ] || fail "the watcher process must be running before it acquires a lock"
  [ -z "$(run_hook "$dir" PreToolUse)" ] || fail "a running same-home watcher must suppress the alert before lock acquisition"
  [ -z "$(run_hook "$dir" PreToolUse FM_STATE_OVERRIDE="$dir/home/state")" ] \
    || fail "an explicit override to the same state must still see the running watcher"
  other_home=$(make_case other-home)
  start_turn "$other_home" 120
  assert_notice "$(run_hook "$other_home" Stop)"
  kill "$pid" && wait "$pid" 2>/dev/null
  PIDS=()
  assert_notice "$(run_hook "$dir" PreToolUse)"
  pass "live lock and process checks suppress alerts only for the supervised home"
}

test_away_daemon() {
  local dir pid
  dir=$(make_case away)
  start_turn "$dir" 120
  touch "$dir/home/state/.afk"
  sleep 300 &
  pid=$!
  PIDS+=("$pid")
  record_live_lock "$dir/home/state/.supervise-daemon.lock" "$pid"
  [ -z "$(run_hook "$dir" PreToolUse)" ] || fail "a live away daemon owns supervision"
  kill "$pid" && wait "$pid" 2>/dev/null
  PIDS=()
  assert_notice "$(run_hook "$dir" Stop)"
  pass "an away marker with a dead daemon still permits the Stop notice"
}

test_only_owner_changes_turn() {
  local dir event out
  dir=$(make_case owned)
  start_turn "$dir" 120
  for event in UserPromptSubmit PreToolUse Stop; do
    out=$(bash -c '"$@"; rc=$?; exit "$rc"' _ "$TMP_ROOT/claude" "$0" --guest "$TMP_ROOT" "$dir" "$event")
    [ -z "$out" ] || fail "the non-owner's $event must be silent"
  done
  assert_absent "$dir/home/state/.claude-turn-ended" "the non-owner's Stop must not retire the turn"
  assert_absent "$dir/home/state/turn-gap.log" "the non-owner must not log"
  [ -z "$(HOOK_PAYLOAD='{"cursor_version":"1.0","hook_event_name":"preToolUse"}' run_hook "$dir" PreToolUse)" ] \
    || fail "the Cursor compatibility hook must stay silent"
  assert_notice "$(run_hook "$dir" PreToolUse)"
  pass "the current lock owner alone may record, report, and retire a turn"
}

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
test_prompt_turns
test_rewake_stop_and_external_log
test_current_supervision
test_away_daemon
test_only_owner_changes_turn
