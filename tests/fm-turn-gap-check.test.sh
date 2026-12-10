#!/usr/bin/env bash
# Drive the tracked Claude commands beneath a real lock-owning process.
set -u

unset FM_SESSION_OWNER_ID FM_SESSION_OWNER_HOME FM_SESSION_OWNER_PID \
  FM_SESSION_OWNER_START FM_SESSION_OWNER_KIND

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

NOTE_TIME=946684800
NOTE_ID="$NOTE_TIME-Fixt01"

run_hook() {
  local dir=$1 event=$2 command payload
  shift 2
  case "$event" in
    PreToolUse) payload='{"hook_event_name":"PreToolUse","session_id":"turn-gap-test","tool_name":"Read","tool_input":{"file_path":"AGENTS.md"}}' ;;
    *) payload="{\"hook_event_name\":\"$event\",\"session_id\":\"turn-gap-test\"}" ;;
  esac
  payload=${HOOK_PAYLOAD:-$payload}
  command=$(jq -er --arg event "$event" '
    [
      .hooks[$event][]
      | .matcher as $matcher
      | .hooks[]
      | select(.type == "command")
      | select(.command | contains("/bin/fm-turn-gap-check.sh"))
      | {command, matcher: $matcher, condition: .if}
    ]
    | if length != 1 then error("expected one watcher-gap command for " + $event) else .[0] end
    | if $event == "PreToolUse" and ((.matcher | IN(null, "", "*", ".*") | not) or .condition != null)
      then error("the watcher-gap PreToolUse hook must run for every tool")
      else .command end
  ' "$ROOT/.claude/settings.json") || return 1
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
  fm_touch_epoch "$(( $(date +%s) - 600 ))" "$dir/home/state/.lock"
  printf '%s\n' "$dir"
}

start_turn() {
  local dir=$1 age=$2
  shift 2
  assert_hook_silent "$dir" UserPromptSubmit FM_TEST_NOW="$(( $(date +%s) - age ))" "$@"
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
    at=${3:-$(( $(date +%s) - 120 ))}
    PATH="$TMP_ROOT/clock:$PATH" FM_TEST_REAL_DATE="$REAL_DATE" FM_TEST_NOW="$at" \
      fm_autoarm_write_owned "$STATE" "$FM_AUTOARM_MY_GEN" rewake "" "$$" fixture || return 1
    fm_touch_epoch "$at" "$STATE/.claude-autoarm-epoch"
  fi
)

touch_fixture_subsecond() {
  python3 - "$@" <<'PY'
import os
import sys

seconds, fraction = map(int, sys.argv[1:3])
timestamp = seconds * 1_000_000_000 + fraction
for path in sys.argv[3:]:
    os.utime(path, ns=(timestamp, timestamp))
PY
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

assert_hook_notice() {
  local out
  out=$(run_hook "$@") || fail "$2 must exit 0 when it reports a watcher gap"
  assert_notice "$out"
}

assert_hook_silent() {
  local out
  out=$(run_hook "$@") || fail "$2 must exit 0 when it stays silent"
  [ -z "$out" ] || fail "expected $2 to stay silent, got: $out"
}

assert_file_mode() {
  local path=$1 expected=$2 mode
  mode=$(stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path" 2>/dev/null) \
    || fail "could not read permissions for $path"
  [ "$mode" = "$expected" ] || fail "$path has mode $mode, expected $expected"
}

assert_gap_log_entry() {
  local log=$1 start=$2 elapsed=$3 grace=$4 checkpoint=$5
  tail -n 1 "$log" | grep -Eq \
    "^\[[0-9T:+-]+\] turn-gap: turn_started_at=$start elapsed=${elapsed}s grace=${grace}s checkpoint=$checkpoint no live watcher lock holder or watcher process$" \
    || fail "$checkpoint must log the fixture's exact turn start, elapsed time, and grace"
}

assert_timed_hook_notice() {
  local dir=$1 event=$2 start=$3 checkpoint_time=$4 checkpoint=$5 grace=$6 out elapsed
  shift 6
  elapsed=$((checkpoint_time - start))
  out=$(run_hook "$dir" "$event" FM_TEST_NOW="$checkpoint_time" "$@") || fail "$event must exit 0 when reporting a watcher gap"
  assert_notice "$out"
  printf '%s\n' "$out" | jq -e --arg elapsed "$elapsed" \
    '.systemMessage | contains("this turn ran for " + $elapsed + " seconds")' >/dev/null \
    || fail "$event must report the fixture's exact elapsed time of $elapsed seconds"
  assert_gap_log_entry "$dir/home/state/turn-gap.log" "$start" "$elapsed" "$grace" "$checkpoint"
}

test_prompt_turns() {
  local dir log probe ps_log claim
  local -a probe_env
  dir=$(make_case prompt)
  seed_pending_work "$dir"
  log="$dir/home/state/turn-gap.log"
  probe="$dir/probe"
  ps_log="$dir/ps.log"
  mkdir "$probe"
  cat > "$probe/ps" <<'SH'
#!/usr/bin/env bash
printf 'ps\n' >> "$FM_TEST_PS_LOG"
exec "$FM_TEST_REAL_PS" "$@"
SH
  chmod +x "$probe/ps"
  probe_env=(PATH="$probe:$TMP_ROOT/clock:$PATH" FM_TEST_PS_LOG="$ps_log" FM_TEST_REAL_PS="$(command -v ps)")

  assert_hook_silent "$dir" UserPromptSubmit FM_TEST_NOW=946685000
  assert_file_mode "$dir/home/state/.claude-turn-started" 600
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW=946685059 "${probe_env[@]}"
  assert_absent "$ps_log" "a turn inside grace must not query processes"
  assert_absent "$log" "a turn inside grace must not log"
  assert_timed_hook_notice "$dir" PreToolUse 946685000 946685060 check 60
  assert_file_mode "$log" 600
  for claim in "$dir/home/state"/.claude-turn-gap-alerted.*; do
    assert_file_mode "$claim" 600
  done
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW=946685061 "${probe_env[@]}"
  assert_absent "$ps_log" "a turn that already alerted must not query processes"
  assert_hook_silent "$dir" Stop FM_TEST_NOW=946685062
  assert_file_mode "$dir/home/state/.claude-turn-ended" 600
  assert_hook_silent "$dir" PreToolUse "${probe_env[@]}"
  assert_absent "$ps_log" "a checkpoint without a turn start must not query processes"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the fresh session's first turn must append one event"
  assert_pending_work "$dir"

  assert_hook_silent "$dir" UserPromptSubmit FM_TEST_NOW=946685200
  assert_timed_hook_notice "$dir" Stop 946685200 946685311 stop 60
  assert_hook_silent "$dir" Stop
  [ "$(wc -l < "$log")" -eq 2 ] || fail "Stop must append one event after a long turn without tools"
  assert_pending_work "$dir"
  pass "fresh Claude turns notify once at tool use or Stop and preserve the inbox and queue"
}

test_default_grace_boundary() {
  local dir
  dir=$(make_case default-grace)
  assert_hook_silent "$dir" UserPromptSubmit FM_TEST_NOW=946685000 env -u FM_TURN_GAP_GRACE
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW=946685599 env -u FM_TURN_GAP_GRACE
  assert_absent "$dir/home/state/turn-gap.log" "the default grace must not log at 599 seconds"
  assert_timed_hook_notice "$dir" PreToolUse 946685000 946685600 check 600 env -u FM_TURN_GAP_GRACE
  pass "an unset grace first reports the watcher gap at 600 seconds"
}

test_rewake_stop_and_external_log() {
  local dir log rewake_at state
  dir=$(make_case rewake)
  state="$dir/home/state"
  log="$dir/operator stop.log"
  printf 'existing operator entry\n' > "$log"
  chmod 640 "$log" || fail "could not set the fixture's operator-selected log mode"
  rewake_at=$(( $(date +%s) - 120 ))
  record_autoarm "$dir" rewake "$rewake_at" || fail "could not publish the rewake ledger"
  touch "$state/.claude-turn-ended" || fail "could not record the previous turn end"
  touch_fixture_subsecond "$rewake_at" 500000000 "$state/.claude-autoarm-epoch" || fail "could not set rewake time"
  touch_fixture_subsecond "$rewake_at" 800000000 "$state/.claude-turn-ended" || fail "could not set later turn end"
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW="$((rewake_at + 60))"
  assert_absent "$state/.claude-turn-started" "a later same-second turn end must retire the rewake"
  touch_fixture_subsecond "$rewake_at" 100000000 "$state/.claude-turn-ended" || fail "could not set earlier turn end"
  touch_fixture_subsecond "$rewake_at" 800000000 "$state/.lock" || fail "could not set later session lock"
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW="$((rewake_at + 60))"
  assert_absent "$state/.claude-turn-started" "a later same-second session lock must reject the rewake"
  touch_fixture_subsecond "$rewake_at" 100000000 "$state/.lock" || fail "could not set earlier session lock"
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW="$((rewake_at + 20))"
  assert_file_mode "$dir/home/state/.claude-turn-started" 600
  record_autoarm "$dir" arming || fail "could not rotate the ledger"
  assert_hook_notice "$dir" Stop FM_TEST_NOW="$((rewake_at + 60))" FM_TURN_GAP_LOG="$log"
  assert_gap_log_entry "$log" "$rewake_at" 60 60 stop
  assert_file_mode "$log" 640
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
  assert_hook_notice "$dir" PreToolUse
  HOOK_PAYLOAD="$payload" start_turn "$dir" 0
  assert_hook_silent "$dir" Stop FM_TEST_NOW="$(( $(date +%s) + 120 ))"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the queued prompts must leave one event for the turn"
  pass "queued prompts preserve the open turn's start and alert claim"
}

set_fixture_incarnation() {
  local dir=$1 ticks=$2
  mkdir -p "$dir/proc/$$"
  {
    printf '%s (claude) S' "$$"
    printf ' 0%.0s' {1..18}
    printf ' %s\n' "$ticks"
  } > "$dir/proc/$$/stat"
  printf '%s\nstart=proc:%s\n' "$$" "$ticks" > "$dir/home/state/.lock.start"
}

test_reused_pid_starts_a_new_turn() {
  local dir rewake_at state
  dir=$(make_case reused-pid)
  state="$dir/home/state"
  rewake_at=$(( $(date +%s) - 120 ))
  set_fixture_incarnation "$dir" 100
  record_autoarm "$dir" rewake "$rewake_at" || fail "could not publish the first incarnation's rewake"
  touch_fixture_subsecond "$rewake_at" 100000000 "$state/.lock.start" || fail "could not set earlier lock proof"
  touch_fixture_subsecond "$rewake_at" 500000000 "$state/.claude-autoarm-epoch" || fail "could not set rewake time"
  assert_hook_notice "$dir" PreToolUse FM_PROC_ROOT_OVERRIDE="$dir/proc"

  set_fixture_incarnation "$dir" 200
  touch_fixture_subsecond "$rewake_at" 800000000 "$state/.lock.start" || fail "could not set later lock proof"
  assert_hook_silent "$dir" PreToolUse FM_PROC_ROOT_OVERRIDE="$dir/proc"
  start_turn "$dir" 0 FM_PROC_ROOT_OVERRIDE="$dir/proc"
  assert_hook_silent "$dir" PreToolUse FM_PROC_ROOT_OVERRIDE="$dir/proc"
  assert_hook_notice "$dir" PreToolUse FM_PROC_ROOT_OVERRIDE="$dir/proc" FM_TEST_NOW="$(( $(date +%s) + 120 ))"
  [ "$(wc -l < "$dir/home/state/turn-gap.log")" -eq 2 ] || fail "each incarnation must report its own overdue turn"
  pass "a reused PID inherits neither the previous rewake nor its notice"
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

test_alert_claim_failure_notifies() {
  local event dir out log checkpoint
  for event in PreToolUse Stop; do
    dir=$(make_case "claim-failure-$event")
    log="$dir/operator stop.log"
    : > "$log"
    assert_hook_silent "$dir" UserPromptSubmit FM_TEST_NOW=946685000
    ln -s "$dir/missing/claim" "$dir/home/state/.claude-turn-gap-alerted.$$.legacy" \
      || fail "could not obstruct creation of the fixture's claim"
    out=$(run_hook "$dir" "$event" FM_TEST_NOW=946685060 FM_TURN_GAP_LOG="$log") \
      || fail "$event must remain nonblocking when the claim write fails"
    assert_notice "$out"
    printf '%s\n' "$out" | jq -e '.systemMessage | contains("Could not record the once-per-turn alert claim")' >/dev/null \
      || fail "$event must report the failed claim write"
    checkpoint=check
    [ "$event" != Stop ] || checkpoint=stop
    assert_gap_log_entry "$log" 946685000 60 60 "$checkpoint"
  done
  pass "both alert checkpoints report failed claims and append to a writable stop log"
}

test_turn_start_write_failure_notifies() {
  local dir out rewake_at probe
  dir=$(make_case turn-start-write-failure)
  mkdir "$dir/home/state/.claude-turn-started" || fail "could not obstruct the fixture's turn-start write"
  out=$(run_hook "$dir" UserPromptSubmit) || fail "a failed prompt start write must remain nonblocking"
  printf '%s\n' "$out" | jq -se '. == [{"systemMessage":"Firstmate notice: Could not record the watcher-gap turn start."}]' >/dev/null \
    || fail "the prompt hook must report the failed start write"

  rewake_at=$(( $(date +%s) - 120 ))
  record_autoarm "$dir" rewake "$rewake_at" || fail "could not publish the fixture's rewake"
  out=$(run_hook "$dir" PreToolUse FM_TEST_NOW="$((rewake_at + 59))") \
    || fail "a failed rewake cache write must remain nonblocking"
  printf '%s\n' "$out" | jq -se '. == [{"systemMessage":"Firstmate notice: Could not record the watcher-gap turn start."}]' >/dev/null \
    || fail "the tool hook must report the failed cache write inside grace"
  assert_absent "$dir/home/state/turn-gap.log" "a failed cache write inside grace must not log a gap"

  probe="$dir/probe"
  mkdir "$probe" || fail "could not set up the overlapping hook fixture"
  cat > "$probe/ps" <<'SH'
#!/usr/bin/env bash
if [ "$1" = -axww ]; then
  PATH="$FM_TEST_WINNER_PATH" "$CLAUDE_PROJECT_DIR/bin/fm-turn-gap-check.sh" </dev/null > "$FM_TEST_WINNER_OUTPUT" \
    || : > "$FM_TEST_WINNER_OUTPUT"
else
  exec "$FM_TEST_REAL_PS" "$@"
fi
SH
  chmod +x "$probe/ps"
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW="$((rewake_at + 60))" \
    PATH="$probe:$TMP_ROOT/clock:$PATH" FM_TEST_REAL_PS="$(command -v ps)" \
    FM_TEST_WINNER_PATH="$TMP_ROOT/clock:$PATH" FM_TEST_WINNER_OUTPUT="$dir/winner-output"
  out=$(cat "$dir/winner-output") || fail "the overlapping hook must run during watcher discovery"
  assert_notice "$out"
  printf '%s\n' "$out" | jq -e '.systemMessage | contains("Could not record the watcher-gap turn start")' >/dev/null \
    || fail "the gap notice must include the failed cache write"
  assert_gap_log_entry "$dir/home/state/turn-gap.log" "$rewake_at" 60 60 check
  assert_hook_silent "$dir" PreToolUse FM_TEST_NOW="$((rewake_at + 61))"
  assert_hook_silent "$dir" UserPromptSubmit FM_TEST_NOW="$((rewake_at + 62))"
  [ "$(wc -l < "$dir/home/state/turn-gap.log")" -eq 1 ] || fail "the claimed turn must log only one gap"
  pass "turn-start write failures notify without blocking or discarding a known overdue rewake"
}

test_macos_withheld_watcher_environment() {
  local dir probe event
  local -a native_env
  dir=$(make_case withheld-watcher-environment)
  probe="$dir/probe"
  mkdir "$probe"
  cat > "$probe/uname" <<'SH'
#!/usr/bin/env bash
printf 'Darwin\n'
SH
  cat > "$probe/ps" <<'SH'
#!/usr/bin/env bash
if [ "$1" = -axww ]; then
  printf '%s 4000 bash /sibling/bin/fm-watch.sh\n' "$FM_TEST_WATCHER_PID"
else
  exec "$FM_TEST_REAL_PS" "$@"
fi
SH
  cat > "$probe/python3" <<'SH'
#!/usr/bin/env bash
if [ "${1##*/}" != fm-process-path.py ]; then
  exec "$FM_TEST_REAL_PYTHON" "$@"
fi
exec "$FM_TEST_REAL_PYTHON" - "$@" <<'PY'
import os
import runpy
import struct
import sys

main = runpy.run_path(sys.argv[1])["main"]
sys.platform = "darwin"
packet = struct.pack("@i", 2) + b"/bin/bash\0\0bash\0/sibling/bin/fm-watch.sh\0"
if os.environ["FM_TEST_ENV_VISIBLE"] == "yes":
    packet += b"FM_HOME=/sibling\0\0"
parser = main.__globals__["parse_darwin_process"]
main.__globals__["darwin_process"] = lambda pid: parser(packet)
sys.exit(main(sys.argv[1:]))
PY
SH
  chmod +x "$probe/uname" "$probe/ps" "$probe/python3"
  native_env=(PATH="$probe:$TMP_ROOT/clock:$PATH" FM_TEST_REAL_PS="$(command -v ps)"
    FM_TEST_REAL_PYTHON="$(command -v python3)" FM_TEST_WATCHER_PID="$$")
  start_turn "$dir" 120
  for event in PreToolUse Stop; do
    assert_hook_silent "$dir" "$event" "${native_env[@]}" FM_TEST_ENV_VISIBLE=no
  done
  assert_absent "$dir/home/state/turn-gap.log" "a watcher with a withheld environment must suppress logging"
  start_turn "$dir" 120
  assert_hook_notice "$dir" PreToolUse "${native_env[@]}" FM_TEST_ENV_VISIBLE=yes
  pass "macOS treats withheld watcher paths as unknown and visible sibling paths as unrelated"
}

start_fixture_process() {
  local gate=$1
  shift
  rm -f "$gate.ready"
  (
    cd "${WATCHER_CWD:-$PWD}" || exit 1
    exec env -u FM_HOME -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE \
      WATCHER_GATE="$gate" WATCHER_READY="$gate.ready" "$@"
  ) &
  # shellcheck disable=SC2031 # Capture the background job started immediately above in this shell.
  WATCHER_PID=$!
  PIDS+=("$WATCHER_PID")
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ ! -f "$gate.ready" ] || break
    sleep 0.1
  done
  [ -f "$gate.ready" ] || fail "the fixture process must be running before the hook check"
}

fixture_watcher_visibility() {
  local pid=$1 script=$2 gate=$3 observed
  if [ "$(uname -s)" = Darwin ]; then
    observed=$(LC_ALL=C /bin/ps -Eww -p "$pid" -o command=) || return 1
    [[ " $observed " = *" $script "* ]] || return 1
    if [[ " $observed " != *" WATCHER_GATE=$gate "* ]]; then
      printf 'no\n'
      return 0
    fi
  fi
  printf 'yes\n'
}

test_current_supervision() {
  local dir lock pid script gate diagnostic variable home state out cwd sibling orphan worker
  local watcher_env_visible
  local -a watcher_env
  dir=$(make_case watcher)
  start_turn "$dir" 120
  lock="$dir/home/state/.watch.lock"
  cwd=$PWD
  cd "$dir/home" || fail "could not enter the watcher fixture directory"
  sleep 300 &
  # shellcheck disable=SC2031 # Capture the background job started immediately above in this shell.
  pid=$!
  PIDS+=("$pid")
  record_live_lock "$lock" "$pid"
  printf '%s\n' "$dir/home" > "$lock/fm-home"
  printf '%s\n' "$ROOT/bin/fm-watch.sh" > "$lock/watcher-path"
  assert_hook_silent "$dir" PreToolUse FM_HOME=. FM_STATE_OVERRIDE=./state
  printf '.\n' > "$lock/fm-home"
  assert_hook_silent "$dir" PreToolUse
  kill "$pid" && wait "$pid" 2>/dev/null
  PIDS=()
  cd "$cwd" || fail "could not leave the watcher fixture directory"
  touch "$dir/home/state/.last-watcher-beat"

  script="$TMP_ROOT/watch fixture/bin/fm-watch.sh"
  gate="$TMP_ROOT/watcher-gate"
  mkdir -p "${script%/*}"
  mkfifo "$gate"
  cat > "$script" <<'SH'
#!/usr/bin/env bash
exec 3<>"$WATCHER_GATE"
if [ -n "${WATCHER_WORKER_FILE:-}" ]; then
  (read -r -t "$FM_TEST_STUB_MAX_BLOCK_SECONDS" unused <&3) &
  printf '%s\n' "$!" > "$WATCHER_WORKER_FILE"
fi
: > "$WATCHER_READY"
read -r -t "$FM_TEST_STUB_MAX_BLOCK_SECONDS" unused <&3
SH
  chmod +x "$script"
  start_fixture_process "$gate" FM_HOME="$dir/home" "$script"
  (
    cd "$dir/home" || exit 1
    assert_hook_silent "$dir" PreToolUse FM_HOME=. FM_STATE_OVERRIDE=./state
  ) || fail "an absolute watcher home must match a relative hook home"
  kill "$WATCHER_PID" && wait "$WATCHER_PID" 2>/dev/null
  PIDS=()

  orphan=$(make_case orphan-worker)
  start_turn "$orphan" 120
  start_fixture_process "$gate" FM_HOME="$orphan/home" WATCHER_WORKER_FILE="$orphan/worker" "$script"
  IFS= read -r worker < "$orphan/worker" || fail "the watcher must have forked a worker"
  PIDS+=("$worker")
  assert_hook_silent "$orphan" PreToolUse
  kill -KILL "$WATCHER_PID" || fail "could not terminate the fixture watcher"
  wait "$WATCHER_PID" 2>/dev/null || true
  PIDS=("$worker")
  out=$(ps -ww -p "$worker" -o args=) || fail "the forked worker must survive the watcher"
  case "$out" in
    *" $script") ;;
    *) fail "the surviving worker must retain the watcher's arguments" ;;
  esac
  assert_hook_notice "$orphan" PreToolUse
  kill "$worker" || fail "could not terminate the fixture worker"
  PIDS=()

  WATCHER_CWD="$dir/home" start_fixture_process "$gate" FM_HOME=. FM_STATE_OVERRIDE=./state "$script"
  watcher_env_visible=$(fixture_watcher_visibility "$WATCHER_PID" "$script" "$gate") \
    || fail "the system process listing must show the relative watcher fixture"
  assert_hook_silent "$dir" PreToolUse
  sibling=$(make_case relative-sibling)
  (
    cd "$sibling/home" || exit 1
    start_turn "$sibling" 120 FM_HOME=. FM_STATE_OVERRIDE=./state
    if [ "$watcher_env_visible" = yes ]; then
      assert_hook_notice "$sibling" Stop FM_HOME=. FM_STATE_OVERRIDE=./state
    else
      assert_hook_silent "$sibling" Stop FM_HOME=. FM_STATE_OVERRIDE=./state
    fi
  ) || fail "matching relative spellings in different working directories must not suppress the alert"
  kill "$WATCHER_PID" && wait "$WATCHER_PID" 2>/dev/null
  PIDS=()

  diagnostic="$dir/diagnostic.sh"
  cp "$script" "$diagnostic"
  start_fixture_process "$gate" FM_HOME="$dir/home" "$diagnostic" "$script"
  if [ "$(uname -s)" = Darwin ]; then
    if python3 "$ROOT/bin/fm-process-path.py" --watcher-process "$WATCHER_PID" \
        > "$dir/native-watcher-paths" 2>/dev/null || [ -s "$dir/native-watcher-paths" ]; then
      fail "the native reader must reject a Bash diagnostic without returning any fields"
    fi
  fi
  assert_hook_notice "$dir" Stop
  kill "$WATCHER_PID" && wait "$WATCHER_PID" 2>/dev/null
  PIDS=()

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
    start_fixture_process "$gate" "${watcher_env[@]}" "$script"
    watcher_env_visible=$(fixture_watcher_visibility "$WATCHER_PID" "$script" "$gate") \
      || fail "the system process listing must show the watcher fixture for $variable"
    if [ "$variable" = FM_ROOT_OVERRIDE ] && [ "$(uname -s)" = Darwin ]; then
      python3 "$ROOT/bin/fm-process-path.py" --watcher-process "$WATCHER_PID" > "$dir/native-watcher-paths" \
        || fail "the native reader must accept an absolute Bash watcher"
      if [ "$watcher_env_visible" = yes ]; then
        cmp -s "$dir/native-watcher-paths" <(printf '%s\0' '' "$home" '') \
          || fail "the native reader must return only the three watcher path fields"
        out=$(python3 "$ROOT/bin/fm-process-path.py" "$WATCHER_PID" WATCHER_GATE) \
          || fail "the existing single-field mode must still read explicit names"
        [ "$out" = "$gate" ] || fail "the single-field mode must return the requested value"
      else
        cmp -s "$dir/native-watcher-paths" <(printf '\0\0\0') \
          || fail "the native reader must report withheld watcher paths as unknown"
      fi
      if python3 "$ROOT/bin/fm-process-path.py" --watcher-process "$WATCHER_PID" WATCHER_GATE >/dev/null 2>&1; then
        fail "the watcher process mode must reject caller-selected fields"
      fi
    fi
    start_turn "$dir" 120 FM_HOME="$home" FM_STATE_OVERRIDE="$state"
    assert_hook_silent "$dir" PreToolUse FM_HOME="$home" FM_STATE_OVERRIDE="$state"
    start_turn "$dir" 120
    if [ "$watcher_env_visible" = yes ]; then
      assert_hook_notice "$dir" Stop
    else
      assert_hook_silent "$dir" Stop
    fi
    kill "$WATCHER_PID" && wait "$WATCHER_PID" 2>/dev/null
    PIDS=()
    assert_hook_notice "$dir" PreToolUse FM_HOME="$home" FM_STATE_OVERRIDE="$state"
    [ -s "$state/turn-gap.log" ] || fail "the event must be logged in the same overridden state"
  done
  pass "supervision requires an executed watcher with matching home and state paths"
}

test_away_daemon() {
  local dir pid beat
  dir=$(make_case away)
  start_turn "$dir" 120
  touch "$dir/home/state/.afk"
  sleep 300 &
  # shellcheck disable=SC2031 # Capture the background job started immediately above in this shell.
  pid=$!
  PIDS+=("$pid")
  record_live_lock "$dir/home/state/.supervise-daemon.lock" "$pid"
  beat="$dir/home/state/.last-watcher-beat"
  fm_touch_epoch "$(( $(date +%s) - 320 ))" "$beat"
  assert_hook_silent "$dir" PreToolUse FM_POLL=300 FM_GUARD_GRACE=
  fm_touch_epoch "$(( $(date +%s) - 500 ))" "$beat"
  assert_hook_notice "$dir" PreToolUse FM_POLL=300 FM_GUARD_GRACE=
  assert_hook_silent "$dir" Stop

  start_turn "$dir" 120
  rm -f "$beat"
  assert_hook_notice "$dir" Stop

  start_turn "$dir" 120
  touch "$beat"
  kill "$pid" && wait "$pid" 2>/dev/null
  PIDS=()
  assert_hook_notice "$dir" Stop
  pass "away supervision needs both a live daemon and a fresh watcher beacon"
}

assert_guest_hook_silent() {
  local dir=$1 event=$2 out
  out=$(bash -c '"$@"; rc=$?; exit "$rc"' _ "$TMP_ROOT/claude" "$0" --guest "$TMP_ROOT" "$dir" "$event") \
    || fail "the non-owner's $event must exit 0"
  [ -z "$out" ] || fail "the non-owner's $event must be silent"
}

test_only_owner_changes_turn() {
  local dir
  dir=$(make_case owned)
  assert_guest_hook_silent "$dir" UserPromptSubmit
  assert_absent "$dir/home/state/.claude-turn-started" "the non-owner's prompt must not start a turn"
  start_turn "$dir" 120
  assert_guest_hook_silent "$dir" PreToolUse
  assert_guest_hook_silent "$dir" Stop
  assert_absent "$dir/home/state/.claude-turn-ended" "the non-owner's Stop must not retire the turn"
  assert_absent "$dir/home/state/turn-gap.log" "the non-owner must not log"
  HOOK_PAYLOAD='{"cursor_version":"1.0","hook_event_name":"preToolUse","tool_name":"Read"}' assert_hook_silent "$dir" PreToolUse
  assert_hook_notice "$dir" PreToolUse
  pass "the current lock owner alone may record, report, and retire a turn"
}

command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
test_prompt_turns
test_default_grace_boundary
test_rewake_stop_and_external_log
test_queued_prompt_preserves_open_turn
test_reused_pid_starts_a_new_turn
test_stop_log_failure_notifies
test_alert_claim_failure_notifies
test_turn_start_write_failure_notifies
test_macos_withheld_watcher_environment
test_current_supervision
test_away_daemon
test_only_owner_changes_turn
