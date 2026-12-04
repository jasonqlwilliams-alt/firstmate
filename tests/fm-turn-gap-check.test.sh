#!/usr/bin/env bash
# Drive the tracked Claude commands beneath a real lock-owning process.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOTE_TIME=946684800
NOTE_ID="$NOTE_TIME-Fixt01"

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
  shift 2
  [ -z "$(run_hook "$dir" UserPromptSubmit FM_TEST_NOW="$(( $(date +%s) - age ))" "$@")" ] \
    || fail "prompt submission must be silent"
}

record_autoarm() (
  local dir=$1 outcome=$2 at
  unset FM_STATE_OVERRIDE
  FM_HOME="$dir/home"
  STATE="$FM_HOME/state"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_autoarm_claim_next "$STATE" || return 1
  if [ "$outcome" = rewake ]; then
    at=$(( $(date +%s) - 120 ))
    PATH="$TMP_ROOT/clock:$PATH" FM_TEST_REAL_DATE="$REAL_DATE" FM_TEST_NOW="$at" \
      fm_autoarm_write_owned "$STATE" "$FM_AUTOARM_MY_GEN" rewake "" "$$" fixture || return 1
    fm_touch_epoch "$at" "$STATE/.claude-autoarm-epoch"
  fi
)

record_live_lock() {
  local lock=$1 pid=$2
  mkdir -p "$lock"
  printf '%s\n' "$pid" > "$lock/pid"
  fm_test_pid_identity "$pid" > "$lock/pid-identity"
}

seed_pending_work() {
  local dir=$1
  mkdir "$dir/home/state/inbox"
  printf 'id=%s\nat=2000-01-01T00:00:00Z\nsource=text\n--\ncaptain note\n' "$NOTE_ID" > "$dir/note.expected"
  cp "$dir/note.expected" "$dir/home/state/inbox/$NOTE_ID.note"
  printf '1\t%s\tcheck\tinbox:%s\tcheck: captain note\n' "$NOTE_TIME" "$NOTE_ID" > "$dir/queue.expected"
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
  record_autoarm "$dir" rewake || fail "could not publish the rewake ledger"
  [ -z "$(run_hook "$dir" PreToolUse FM_TEST_NOW="$(( $(date +%s) - 100 ))")" ] \
    || fail "the rewake turn is within grace at its first tool call"
  record_autoarm "$dir" arming || fail "could not rotate the ledger"
  assert_notice "$(run_hook "$dir" Stop FM_TURN_GAP_LOG="$log")"
  [ "$(wc -l < "$log")" -eq 2 ] && [ "$(head -n 1 "$log")" = "existing operator entry" ] \
    || fail "the configured stop log must append after the operator's existing entry"
  assert_absent "$dir/home/state/turn-gap.log" "the override must select the external log"
  assert_absent "$dir/home/state/.watch-triage.log" "the watcher debug log must not receive turn-gap events"
  pass "the rewake start survives auto-arm ledger rotation and Stop appends to the configured log"
}

test_queued_prompt_preserves_open_turn() {
  local dir payload log
  dir=$(make_case queued-prompt)
  log="$dir/home/state/turn-gap.log"
  payload='{"hook_event_name":"UserPromptSubmit","session_id":"turn-gap-test","prompt":"Queued during the turn"}'
  start_turn "$dir" 120
  HOOK_PAYLOAD="$payload" start_turn "$dir" 0
  assert_notice "$(run_hook "$dir" PreToolUse)"
  HOOK_PAYLOAD="$payload" start_turn "$dir" 0
  [ -z "$(run_hook "$dir" Stop FM_TEST_NOW="$(( $(date +%s) + 120 ))")" ] \
    || fail "the queued prompt must preserve the alert claim"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the queued prompts must leave one event for the turn"
  pass "queued prompts preserve the open turn's start and alert claim"
}

test_stop_log_failure_notifies() {
  local event dir out
  for event in PreToolUse Stop; do
    dir=$(make_case "log-failure-$event")
    start_turn "$dir" 120
    out=$(run_hook "$dir" "$event" FM_TURN_GAP_LOG="$dir") || fail "$event must remain nonblocking"
    assert_notice "$out"
    printf '%s\n' "$out" | jq -e '.systemMessage | contains("Could not append")' >/dev/null \
      || fail "$event must report the failed log append"
    assert_absent "$dir/home/state/turn-gap.log" "a failed external append must not use the default log"
  done
  pass "both alert checkpoints report failed appends without blocking"
}

start_watcher() {
  local script=$1 gate=$2 attempt
  shift 2
  rm -f "$gate.ready"
  env -u FM_HOME -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE \
    WATCHER_GATE="$gate" WATCHER_READY="$gate.ready" "$@" "$script" &
  WATCHER_PID=$!
  PIDS+=("$WATCHER_PID")
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    [ ! -f "$gate.ready" ] || break
    sleep 0.1
  done
  [ -f "$gate.ready" ] || fail "the watcher process must be running before it acquires a lock"
}

test_current_supervision() {
  local dir lock pid script gate variable home state out native_home native_root native_state
  local -a watcher_env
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
  start_watcher "$script" "$gate" FM_HOME="$dir/home"
  [ -z "$(run_hook "$dir" PreToolUse)" ] || fail "a running same-home watcher must suppress the alert before lock acquisition"
  kill "$WATCHER_PID" && wait "$WATCHER_PID" 2>/dev/null
  PIDS=()
  assert_notice "$(run_hook "$dir" Stop)"

  for variable in FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE; do
    dir=$(make_case "watcher-$variable")
    case "$variable" in
      FM_HOME|FM_ROOT_OVERRIDE)
        home="$dir/home Copy"
        state="$home/state"
        watcher_env=("$variable=$home")
        ;;
      FM_STATE_OVERRIDE)
        home="$dir/home"
        state="$home/state Copy"
        watcher_env=("FM_HOME=$home" "FM_STATE_OVERRIDE=$state")
        ;;
    esac
    mkdir -p "$state"
    cp "$dir/home/state/.lock" "$state/.lock"
    start_watcher "$script" "$gate" "${watcher_env[@]}"
    if [ "$variable" = FM_ROOT_OVERRIDE ]; then
      {
        IFS= read -r -d '' native_home && IFS= read -r -d '' native_root && IFS= read -r -d '' native_state
      } < <(python3 "$ROOT/bin/fm-process-path.py" --watcher-environment "$WATCHER_PID") \
        || fail "the native reader must return three watcher path fields"
      [ -z "$native_home" ] && [ "$native_root" = "$home" ] && [ -z "$native_state" ] \
        || fail "the native reader must preserve the complete root path and empty fields"
      if python3 "$ROOT/bin/fm-process-path.py" --watcher-environment "$WATCHER_PID" WATCHER_GATE >/dev/null 2>&1; then
        fail "the watcher environment mode must reject caller-selected fields"
      fi
      out=$(python3 "$ROOT/bin/fm-process-path.py" "$WATCHER_PID" WATCHER_GATE) \
        || fail "the existing single-field mode must still read explicit names"
      [ "$out" = "$gate" ] || fail "the single-field mode must return the requested value"
    fi
    start_turn "$dir" 120 FM_HOME="$home" FM_STATE_OVERRIDE="$state"
    out=$(run_hook "$dir" PreToolUse FM_HOME="$home" FM_STATE_OVERRIDE="$state") \
      || fail "the supervised checkpoint must remain nonblocking"
    [ -z "$out" ] || fail "the watcher must supervise the full path from $variable"
    start_turn "$dir" 120
    assert_notice "$(run_hook "$dir" Stop)"
    kill "$WATCHER_PID" && wait "$WATCHER_PID" 2>/dev/null
    PIDS=()
    out=$(run_hook "$dir" PreToolUse FM_HOME="$home" FM_STATE_OVERRIDE="$state") \
      || fail "the unsupervised checkpoint must remain nonblocking"
    assert_notice "$out"
    [ -s "$state/turn-gap.log" ] || fail "the event must be logged in the same overridden state"
  done
  pass "watcher supervision matches complete home, root fallback, and state paths"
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
test_queued_prompt_preserves_open_turn
test_stop_log_failure_notifies
test_current_supervision
test_away_daemon
test_only_owner_changes_turn
