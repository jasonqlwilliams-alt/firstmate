#!/usr/bin/env bash
# tests/fm-wake-daemon-lifecycle-e2e.test.sh - the watcher + supervise-daemon
# lifecycle, end to end, over one shared state root and a shimmed tmux:
#
#   routine status -> self-handled, queued
#   terminal status written while the watcher is DOWN -> caught on restart (catch-up)
#   drain queued records -> exactly ONE captain-relevant digest is buffered
#   housekeeping catch-all scan -> NO duplicate digest
#   buffered digest flushes to the supervisor pane as exactly ONE submission
#   stale working-pane: transient (self + marker) -> persistent (escalates once,
#     clears its marker) -> resumed/busy (clears without escalating)
#
# This proves the operator-visible routing/queueing/dedupe behavior through real
# fm-watch.sh runs plus the daemon's own functions. The captain-relevant
# status-phrase matrix and the lock-primitive races stay as focused units
# (fm-daemon.test.sh, fm-watcher-lock.test.sh) - an e2e cannot deterministically
# cover a race, and the phrase list is a product contract worth a dedicated test.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
DAEMON="$ROOT/bin/fm-supervise-daemon.sh"

# Source the daemon's pure functions (its main loop is guarded out under sourcing).
if [ -z "${FM_TEST_DAEMON_SOURCED:-}" ]; then
  export FM_TEST_DAEMON_SOURCED=1
  # shellcheck source=/dev/null
  . "$DAEMON"
fi

TMP_ROOT=$(fm_test_tmproot fm-wake-daemon-e2e)

# Run the daemon-managed watcher once: under the supervise-daemon (away mode) the
# watcher is one-shot - it exits with a single reason line on EVERY wake and the
# daemon does the triage. This e2e exercises exactly that path, so it runs with
# state/.afk present (which the daemon owns) to keep the watcher one-shot; the
# always-on standalone triage is covered by fm-watch-triage.test.sh. fakebin
# shadows tmux. Echoes nothing; the caller reads $out.
run_watcher_once() {
  local state=$1 fakebin=$2 out=$3
  mkdir -p "$state"
  date '+%s' > "$state/.afk"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 50
}

ack_handled_wakes() {  # <state> <drain-stderr>
  local state=$1 drain_err=$2 sequence generation
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$drain_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$drain_err")
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# --- Phase 1: routine self-handled, queued; terminal caught after restart ---
test_routine_then_terminal_after_restart() (
  fm_daemon_target_harness() { printf 'opencode'; }
  local dir state fakebin out drain_out drain_err status_file
  dir=$(make_supercase wd-lifecycle)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  drain_err="$dir/drain.err"
  status_file="$state/task-w1.status"

  # A routine status fires a signal; the watcher queues it and exits.
  printf 'working: building\n' > "$status_file"
  run_watcher_once "$state" "$fakebin" "$out" || fail "watcher did not exit for the routine signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not report the routine signal"

  # Drain it and route through the daemon: a routine status self-handles.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2> "$drain_err" \
    || fail "drain after routine signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "routine signal was not queued"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $status_file" "$state"
  ack_handled_wakes "$state" "$drain_err" || fail "routine wake acknowledgement failed"
  [ ! -s "$state/.subsuper-escalations" ] || fail "routine status was escalated by the daemon"

  # The watcher is now DOWN (one-shot exit). A terminal status lands while it is
  # down; the next watcher run must catch it up (losslessness across restart).
  printf 'done: PR https://example.test/pr/900\n' >> "$status_file"
  : > "$out"
  run_watcher_once "$state" "$fakebin" "$out" || fail "restarted watcher did not exit for the terminal signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "terminal signal written while watcher down was not caught on restart"

  # Drain and route the terminal: exactly ONE digest is buffered.
  : > "$drain_out"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2> "$drain_err" \
    || fail "drain after terminal signal failed"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $status_file" "$state"
  ack_handled_wakes "$state" "$drain_err" || fail "terminal wake acknowledgement failed"
  [ -s "$state/.subsuper-escalations" ] || fail "captain-relevant terminal status was not buffered"
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" -eq 1 ] \
    || fail "expected exactly one buffered digest after the terminal signal"

  # The catch-all heartbeat scan must NOT re-escalate the same status (no dup).
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" -eq 1 ] \
    || fail "catch-all scan duplicated the already-buffered digest"

  # With afk active, the buffered digest flushes to the supervisor pane as ONE
  # submission (one typed line + one Enter), then the buffer clears.
  local sent
  sent="$dir/sent.log"; : > "$sent"
  printf '❯\n' > "$dir/pane.txt"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=%1 FM_SUPERVISOR_BINDING=%1:123:456 \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
    || fail "escalate_flush failed for the buffered digest"
  [ "$(grep -c '\[ENTER\]' "$sent")" -eq 1 ] || fail "buffered digest was not submitted exactly once"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after a successful flush"
  pass "lifecycle: routine self-handles, terminal survives a watcher restart, buffers once, no dup, injects once"
)

# --- Phase 2: stale working-pane transient -> persistent -> resumed ----------
test_stale_pane_transient_persistent_resume() {
  local dir state fakebin win key resumed_gen aged
  dir=$(make_supercase wd-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-stale-w2"
  key=$(printf '%s' "stale-w2" | tr ':/.' '___')
  printf 'working: compiling\n' > "$state/stale-w2.status"

  # Transient: first stale observation self-handles and records a marker.
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state" \
    || fail "transient stale could not be handled"
  [ ! -s "$state/.subsuper-escalations" ] || fail "transient stale did not self-handle"
  [ -e "$state/.subsuper-stale-$key" ] || fail "transient stale did not record a persistence marker"

  # Persistent: the marker ages past the threshold and the pane is still idle, so
  # housekeeping escalates exactly once and clears the marker.
  printf 'idle prompt $\n' > "$dir/pane.txt"
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  : > "$state/.subsuper-escalations" 2>/dev/null || true
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state" \
    2>"$dir/housekeeping.err"
  [ ! -s "$dir/housekeeping.err" ] \
    || fail "missing task metadata leaked a raw read error: $(cat "$dir/housekeeping.err")"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent stale did not escalate"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "stale marker not cleared after escalation"
  : > "$state/.subsuper-escalations"

  # Resumed: a fresh transient marker but the crew is provably working again ->
  # housekeeping clears the marker without escalating. The proof is the crew's
  # own semantic busy-state record (bin/fm-busy-lib.sh), not rendered pane text.
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state" \
    || fail "resumed stale could not be handled"
  [ -s "$state/.subsuper-stale-$key" ] || fail "resumed stale did not record a fresh persistence marker"
  [ ! -s "$state/.subsuper-escalations" ] || fail "resumed stale escalated before its persistence recheck"
  fm_write_meta "$state/stale-w2.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  aged=$(( $(date +%s) - 500 ))
  printf '%s\n' "$aged" > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  assert_contains "$(cat "$state/.subsuper-escalations")" "possible wedge" "the control pane did not escalate without the busy event"
  assert_absent "$state/.subsuper-stale-$key" "the control escalation kept its timer"
  : > "$state/.subsuper-escalations"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state" \
    || fail "resumed stale could not restart the timer after the control"
  [ -s "$state/.subsuper-stale-$key" ] || fail "resumed stale did not restart the persistence timer"
  [ ! -s "$state/.subsuper-escalations" ] || fail "the restarted timer escalated before its recheck"
  printf '%s\n' "$aged" > "$state/.subsuper-stale-$key"
  resumed_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" stale-w2)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" stale-w2 busy --gen "$resumed_gen" \
    --source pi-ext --event agent-start || fail "could not publish the resumed busy event"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "resumed stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "resumed (busy) stale was escalated"
  pass "lifecycle: stale pane transient self-handles, persistent escalates once and clears, resumed clears quietly"
}

test_busy_held_herdr_worker_does_not_queue_wedges_while_away() (
  local scenario=$1 dir state fakebin out reads gen i find_bin pid='' win=shared:w1:p2 min_captures=3 marker
  local hold='captain-held [key=route]: tracked by task-decision-route'
  dir=$(make_supercase "held-herdr-wedge-$scenario")
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watcher.out"; reads="$dir/captures"
  trap ': > "$dir/scan-release"; if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi' EXIT
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'pane get w1:p2 --session shared')
    printf '%s\n' '{"result":{"pane":{"pane_id":"w1:p2","terminal_id":"held-worker"}}}' ;;
  'pane read w1:p2 --source recent --lines 200 --session shared')
    printf '%s\n' captured >> "$FM_TEST_CAPTURE_LOG"
    printf '%s\n' 'pane awaiting the captain' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/herdr"
  if [ "$scenario" != held-before-scan ]; then
    find_bin=$(command -v find) || fail "could not locate find for the scan fixture"
    cat > "$fakebin/find" <<'SH'
#!/usr/bin/env bash
[ "$1" = "$FM_TEST_SCAN_DIR/worktree" ] || exec "$FM_TEST_FIND_BIN" "$@"
[ ! -e "$FM_TEST_SCAN_DIR/scan-release" ] || exit 0
: > "$FM_TEST_SCAN_DIR/scan-started"
while [ ! -e "$FM_TEST_SCAN_DIR/scan-release" ]; do sleep 0.1; done
if [ "$FM_TEST_SCAN_RESULT" = with-write ]; then
  printf '%s\n' "$1/changed"
fi
SH
    chmod +x "$fakebin/find"
    export FM_TEST_SCAN_DIR="$dir" FM_TEST_SCAN_RESULT="$scenario" FM_TEST_FIND_BIN="$find_bin"
  fi
  : > "$reads"
  mkdir "$dir/worktree"
  fm_write_meta "$state/held.meta" "window=$win" "worktree=$dir/worktree" backend=herdr kind=ship harness=pi \
    herdr_terminal_id=held-worker spawn_gen=first
  if [ "$scenario" = held-before-scan ]; then
    printf '%s\n' "$hold" > "$state/held.status"
  else
    printf 'working: preparing notes\n' > "$state/held.status"
  fi
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_wake_status_mark_current "$state" "$state/held.status" || fail "could not prime the reported status"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" held)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" held busy --gen "$gen" \
    --source pi-ext --event agent-start || fail "could not publish the held worker's busy state"
  "$ROOT/bin/fm-afk-contract.sh" propose >/dev/null || fail "could not propose the away posture"
  "$ROOT/bin/fm-afk-contract.sh" confirm >/dev/null || fail "could not enter the away posture"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_TEST_CAPTURE_LOG="$reads" FM_WORKTREE_WRITE_TIMEOUT=20 FM_PAUSE_RESURFACE_SECS=1 \
    FM_BACKEND_HERDR_EVENTS_FORCE=0 FM_BUSY_TURN_MAX_SECS=0 FM_STALE_ESCALATE_SECS=0 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" & pid=$!

  if [ "$scenario" != held-before-scan ]; then
    for ((i=0; i<150; i++)); do
      is_live_non_zombie "$pid" || fail "the watcher exited before reaching the worktree scan: $(cat "$out")"
      [ -e "$dir/scan-started" ] && break
      sleep 0.1
    done
    [ "$i" -lt 150 ] || fail "the watcher never reached the worktree scan"
    printf '2\n' > "$state/.wedge-escalations-shared_w1_p2"
    touch -t 200001010000 "$state/.writing-since-shared_w1_p2" "$state/.writing-resurfaced-shared_w1_p2"
    fm_wake_status_append_self_announced "$state" "$state/held.status" "$hold" \
      || fail "could not record the hold during the worktree scan"
    min_captures=$(( $(wc -l < "$reads") + 1 ))
    : > "$dir/scan-release"
  fi
  for ((i=0; i<150; i++)); do
    is_live_non_zombie "$pid" || fail "the watcher woke for the held worker while away: $(cat "$out")"
    [ "$(wc -l < "$reads")" -ge "$min_captures" ] && break
    sleep 0.1
  done
  [ "$i" -lt 150 ] || fail "the watcher did not repeatedly capture the held worker"
  [ ! -s "$out" ] && [ ! -s "$state/.wake-queue" ] || fail "the held worker produced a wake while away"
  for marker in stale-since wedge-escalations writing-since writing-resurfaced; do
    assert_absent "$state/.$marker-shared_w1_p2" "the held worker kept $marker tracking while away"
  done

  "$ROOT/bin/fm-afk-contract.sh" archive >/dev/null \
    || fail "could not archive the away posture"
  wait_for_exit "$pid" 150 || fail "the same busy worker did not wedge-escalate after return"
  pid=''
  assert_contains "$(cat "$out")" "stale: $win" "the post-return wedge did not name the held worker's pane"
  assert_contains "$(cat "$state/.wake-queue")" "possible wedge" "the same busy worker did not queue a wedge after return"
  pass "the watcher defers fresh wedges for a busy captain-held Herdr worker until return ($scenario)"
)

test_away_daemon_reports_closed_paused_window_once() (
  local tmux_bin socket dir state win marker buffer notifications tick current i pid=''
  tmux_bin=$(command -v tmux) || { echo "skip: tmux is required for the away endpoint regression"; return 0; }
  socket="fm-away-gone-$$-$RANDOM"
  dir=$(fm_test_tmproot fm-away-gone) || fail "could not create the away endpoint fixture"
  state="$dir/state"
  trap 'rm -f "$state/.afk"; if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait_for_exit "$pid" 100 || true; fi; "$tmux_bin" -L "$socket" kill-server 2>/dev/null || true' EXIT
  mkdir -p "$dir/bin" "$state"
  printf '#!/usr/bin/env bash\nexec %q -L %q "$@"\n' "$tmux_bin" "$socket" > "$dir/bin/tmux"
  chmod +x "$dir/bin/tmux"
  "$dir/bin/tmux" -f /dev/null new-session -d -s away -n supervisor -c "$dir" \
    || fail "could not start the private supervisor session"
  "$dir/bin/tmux" new-window -d -t away: -n fm-paused -- bash --noprofile --norc -i \
    || fail "could not start the paused fixture window"
  win=away:fm-paused
  marker="$state/.subsuper-paused-paused"
  buffer="$state/.subsuper-escalations"
  fm_write_meta "$state/paused.meta" "window=$win" backend=tmux kind=ship harness=codex spawn_gen=first
  printf 'paused: waiting for an external dependency\n' > "$state/paused.status"
  afk_enter "$state"
  PATH="$dir/bin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=away:supervisor FM_INJECT_SKIP=heartbeat \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_HOUSEKEEPING_TICK=1 FM_PAUSE_RESURFACE_SECS=999999 FM_HEARTBEAT_SCAN_SECS=999999 \
    FM_ESCALATE_BATCH_SECS=999999 FM_MAX_DEFER_SECS=0 "$DAEMON" > "$dir/daemon.out" 2>&1 &
  # shellcheck disable=SC2031 # This subshell launched the daemon immediately above.
  pid=$!

  for ((i=0; i<150; i++)); do
    [ -e "$marker" ] && [ -e "$state/.subsuper-last-housekeep" ] && [ ! -s "$state/.wake-queue" ] && break
    sleep 0.1
  done
  [ "$i" -lt 150 ] || fail "the away daemon did not track the live pause: $(cat "$dir/daemon.out")"
  [ ! -s "$buffer" ] || fail "the live pause unexpectedly escalated"
  "$dir/bin/tmux" kill-window -t "$win" || fail "could not close the paused fixture window"

  for ((i=0; i<150; i++)); do
    [ -s "$buffer" ] && [ ! -s "$state/.wake-queue" ] && break
    sleep 0.1
  done
  [ "$i" -lt 150 ] || fail "the away daemon did not escalate and acknowledge the closed endpoint"
  tick=$(date +%s)
  for ((i=0; i<150; i++)); do
    current=$(cat "$state/.subsuper-last-housekeep")
    [ "${current:-0}" -gt "$((tick + 1))" ] && break
    sleep 0.1
  done
  [ "$i" -lt 150 ] || fail "the away daemon did not run later housekeeping"
  notifications=$(fm_afk_escalation_text < "$buffer") || fail "could not read the buffered endpoint-loss notification"
  [ "$notifications" = "$win (the recorded endpoint is gone)" ] \
    || fail "expected exactly one endpoint-loss escalation: $notifications"
  [ ! -e "$marker" ] || fail "the unchanged pause declaration restarted tracking after closure"
  pass "away daemon escalates a closed paused window once and retires pause tracking"
)

test_routine_then_terminal_after_restart
test_stale_pane_transient_persistent_resume
test_busy_held_herdr_worker_does_not_queue_wedges_while_away held-before-scan || exit 1
test_busy_held_herdr_worker_does_not_queue_wedges_while_away no-write || exit 1
test_busy_held_herdr_worker_does_not_queue_wedges_while_away with-write || exit 1
test_away_daemon_reports_closed_paused_window_once || exit 1
