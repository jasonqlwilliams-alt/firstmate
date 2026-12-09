#!/usr/bin/env bash
# tests/fm-startup-network.test.sh - behavior tests for bin/fm-startup-network.sh,
# the deferred startup stage a session start launches instead of running its
# network work or inactive-outcome scan on the blocking path.
#
# The session-start suite proves the digest no longer waits and that the deferred
# sweeps still land. This suite pins the stage's own contract, whose whole job is
# to make deferral safe:
#   - `start` returns immediately and does not hold the caller's stdout open,
#     which is what would strand a session-open hook behind the worker
#   - a durable acknowledgement after harvest prints a finished result suppresses
#     the wake, while an unacknowledged result always produces one
#   - mutating sweeps are refused when the fleet lock no longer names the session
#     that requested them, and the refusal is reported rather than silent
#   - the aggregate bound turns a wedged sweep into an actionable line
#   - an abandoned `running` record is reported as needing a rerun rather than
#     staying "in progress" forever
#   - phase-aware single-flight: a covering worker is reused, while a later
#     locked request supersedes an in-flight probe-only worker
#
# Running this suite requires perl on PATH and, on macOS, /usr/bin/ruby for
# fixture session lookup.
set -u

# Keep reaper records outside the runner's temporary tree, which can disappear
# after a timeout. Executable fixtures still use the caller's TMPDIR.
reaper_dir=$(mktemp -d "${FM_TEST_FIXTURE_CHILDREN:-/tmp}/fm-startup-network-reaper.XXXXXX") || exit 1
export FM_TEST_FIXTURE_CHILDREN="$reaper_dir/children"

# shellcheck source=tests/lib.sh
FM_TEST_REGISTRY_DIR="$reaper_dir" . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Arm before building any fixture worlds. See the detached fixture cleanup
# contract in tests/lib.sh.
fm_test_arm_fixture_reaper "$reaper_dir" || fail "could not arm fixture reaper"
TMP_ROOT=$(fm_test_tmproot fm-startup-network-tests)
DRAIN="$ROOT/bin/fm-wake-drain.sh"

# new_world <name>: an FM_HOME plus a fake code root whose bin/ is a real
# firstmate bin/ except for fm-bootstrap.sh, which is replaced by a scriptable
# stand-in. The stage's contract is about WHEN and WHETHER the network half runs
# and how its result is published; bin/fm-bootstrap.sh's own behavior is owned by
# tests/fm-bootstrap.test.sh, so pinning it here would duplicate that owner and
# make these assertions depend on unrelated tool detection.
new_world() {
  export -f build_world
  fm_test_run_fixture bash -uc 'build_world "$@"' _ "$1" "$TMP_ROOT" "$ROOT"
}

build_world() {
  local name=$1 tmp_root=$2 repo_root=$3 w home root f
  w="$tmp_root/$name"
  home="$w/home"
  root="$w/root"
  mkdir -p "$home/state" "$root/bin"
  for f in "$repo_root"/bin/*.sh; do
    ln -s "$f" "$root/bin/$(basename "$f")"
  done
  rm -f "$root/bin/fm-bootstrap.sh"
  cat > "$root/bin/fm-bootstrap.sh" <<'SH'
#!/usr/bin/env bash
# Scriptable stand-in: records how it was invoked, then behaves as the test asks.
set -u
printf 'network=%s detect_only=%s\n' \
  "${FM_BOOTSTRAP_NETWORK:-all}" "${FM_BOOTSTRAP_DETECT_ONLY:-0}" \
  >> "${FM_FAKE_BOOTSTRAP_LOG:?}"
# The real sweeps record their elapsed times through fm-timing-lib.sh, which
# reaches them as an exported FM_TIMING_LOG. Recording the same way here proves
# the stage actually hands that channel to its child and publishes what the child
# wrote - the part of the contract this suite owns. What the real sweeps measure
# is owned by tests/fm-bootstrap.test.sh.
if [ -n "${FM_TIMING_LOG:-}" ]; then
  . "$(dirname "$0")/fm-timing-lib.sh"
  fm_timing_record phase "${FM_FAKE_TIMING_PHASE:-gh-auth}" \
    "$(( $(fm_timing_now_ms) - 1500 ))" "${FM_FAKE_TIMING_DETAIL:-}"
fi
if [ -n "${FM_FAKE_BOOTSTRAP_SLEEP:-}" ]; then
  sleep "$FM_FAKE_BOOTSTRAP_SLEEP"
fi
[ -z "${FM_FAKE_BOOTSTRAP_OUT:-}" ] || printf '%s\n' "$FM_FAKE_BOOTSTRAP_OUT"
exit "${FM_FAKE_BOOTSTRAP_RC:-0}"
SH
  chmod +x "$root/bin/fm-bootstrap.sh"
  cat > "$root/bin/ps" <<'SH'
#!/usr/bin/env bash
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then
  case "$*" in
    *comm=*) printf '/usr/local/bin/claude\n' ;;
    *args=*) printf 'claude\n' ;;
    *) /bin/ps "$@" ;;
  esac
else
  /bin/ps "$@"
fi
SH
  chmod +x "$root/bin/ps"
  printf '%s|%s|%s\n' "$home" "$root" "$w/bootstrap.log"
}

# The detached worker records itself a moment after `start` returns - that gap is
# the whole point of not blocking - so a test that wants to observe the worker
# waits for its record rather than assuming instant publication.
await_worker_record() {  # <home>
  local home=$1 waited=0
  while [ ! -s "$home/state/.startup-network.status" ] && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -s "$home/state/.startup-network.status" ] || fail "the detached worker never recorded itself"
}

test_wait_fails_without_a_published_stage() {
  local rec home root log
  rec=$(new_world wait-without-stage)
  IFS='|' read -r home root log <<EOF
$rec
EOF

  if run_stage "$home" "$root" wait 1 >/dev/null; then
    fail "wait reported success even though no deferred stage had published"
  fi

  pass "fm-startup-network: wait fails when no deferred stage publishes before its deadline"
}

run_stage() {  # <home> <root> <args...>
  local home=$1 root=$2
  shift 2
  PATH="$root/bin:$PATH" FM_FAKE_HARNESS_PID="${FM_FAKE_HARNESS_PID_OVERRIDE:-$$}" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" fm_test_run_fixture "$root/bin/fm-startup-network.sh" "$@"
}

wait_for_startup_network_wake() {  # <home> [tenths]
  local home=$1 limit=${2:-50} waited=0
  while ! grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null \
    && [ "$waited" -lt "$limit" ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null
}

# --- tests -------------------------------------------------------------------

# `start` is called from inside a session-open hook whose stdout the harness
# reads to EOF. A worker that inherited that pipe would hold the session open for
# exactly as long as the network work it was supposed to get off the critical
# path, so this asserts both halves: start returns fast, AND the pipe closes
# while the worker is still running.
test_start_returns_without_holding_the_callers_stdout() {
  local rec home root log started elapsed pending
  rec=$(new_world start-nonblocking)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  started=$(date +%s)
  # Command substitution reads to EOF, exactly like a hook harvesting hook output.
  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=10 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$ >/dev/null
  elapsed=$(( $(date +%s) - started ))

  [ "$elapsed" -lt 4 ] || fail "start blocked for ${elapsed}s behind a 10s worker"
  await_worker_record "$home"
  pending=$(run_stage "$home" "$root" report)
  [ "$(printf '%s\n' "$pending" | head -1)" = "IN PROGRESS - the deferred network checks have not finished yet." ] \
    || fail "the worker was not actually still running: $pending"
  assert_contains "$pending" "Only a FAILED or otherwise actionable result arrives as a \`check: startup-network\` wake; a clean success stays silent." \
    "the pending guidance still promised a wake for clean success"
  assert_contains "$pending" "$root/bin/fm-startup-network.sh report" \
    "the pending guidance omitted the durable on-demand report path"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the worker never published"
  assert_grep 'network=only' "$log" "the worker did not run bootstrap's network-only phase"
  pass "fm-startup-network: start returns immediately and never holds the caller's stdout open"
}

test_harvest_acknowledgement_suppresses_the_wake_and_no_claim_produces_it() {
  local rec home root log claimant output waited=0 worker_pid
  rec=$(new_world claim-handshake)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  fm_test_start_fixture sleep 30 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID
  FM_SESSION_START_TIMEOUT=15 FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_OUT='acknowledged result' \
    run_stage "$home" "$root" start --locked 0 --harvest-pid "$claimant"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the claimed worker never published"
  worker_pid=$(sed -n 's/^pid=//p' "$home/state/.startup-network.status")
  output=$(run_stage "$home" "$root" harvest --pid "$claimant")
  assert_contains "$output" "acknowledged result" \
    "harvest did not print the finished result it acknowledged"
  [ -s "$home/state/.startup-network.delivered" ] \
    || fail "harvest did not durably acknowledge the result it printed"
  kill "$claimant" 2>/dev/null || true
  wait "$claimant" 2>/dev/null || true
  while kill -0 "$worker_pid" 2>/dev/null && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  ! kill -0 "$worker_pid" 2>/dev/null \
    || fail "the worker did not settle after harvest acknowledged its result"
  [ ! -s "$home/state/.wake-queue" ] \
    || fail "a result harvest acknowledged also queued a wake: $(cat "$home/state/.wake-queue")"

  # Harvest releases that claim, so the NEXT publication has nobody to print it.
  # An actionable result (not a clean success) is used here so the assertion
  # stays about the claim mechanism; test_a_successful_result_never_queues_a_wake
  # below owns the separate "a clean success never wakes" contract.
  assert_absent "$home/state/.startup-network.claim" "harvest did not release its own claim"
  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_OUT='MISSING: some-tool (install: brew install some-tool)' \
    run_stage "$home" "$root" run --locked 0
  assert_grep 'check	startup-network' "$home/state/.wake-queue" \
    "an unclaimed actionable result never reached the wake queue"

  : > "$home/state/.wake-queue"
  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_OUT='MISSING: some-tool (install: brew install some-tool)' \
    run_stage "$home" "$root" start --locked 0 --harvest-pid 999999999
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the dead-claim worker never published"
  wait_for_startup_network_wake "$home" || fail "the dead-claim worker never settled delivery"
  assert_grep 'check	startup-network' "$home/state/.wake-queue" \
    "a dead session's stale claim swallowed the result"
  assert_absent "$home/state/.startup-network.claim" "a dead claim was not reaped"
  pass "fm-startup-network: exactly one of the digest and the wake reports each actionable result"
}

test_a_claimant_crash_after_publish_still_queues_the_wake() {
  local rec home root log claimant
  rec=$(new_world claimant-crash)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  fm_test_start_fixture sleep 10 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID
  # Actionable output: a clean success in this same crash window must stay
  # silent (test_a_successful_result_never_queues_a_wake owns that case).
  FM_SESSION_START_TIMEOUT=4 FM_FAKE_BOOTSTRAP_LOG="$log" \
    FM_FAKE_BOOTSTRAP_OUT='MISSING: some-tool (install: brew install some-tool)' \
    run_stage "$home" "$root" start --locked 0 --harvest-pid "$claimant"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the crash-window worker never published"
  kill -0 "$claimant" 2>/dev/null \
    || fail "the claimant died before the worker published"
  kill "$claimant" 2>/dev/null || true
  wait "$claimant" 2>/dev/null || true
  wait_for_startup_network_wake "$home" || fail "the crash-window worker never settled delivery"
  assert_grep 'check	startup-network' "$home/state/.wake-queue" \
    "a claimant crash after publication silently lost the result"
  assert_absent "$home/state/.startup-network.delivered" \
    "an unharvested result was recorded as delivered"
  pass "fm-startup-network: a claimant crash after publication still surfaces the result"
}

test_a_report_publication_failure_is_failed_and_still_wakes() {
  local rec home root log claimant output state
  rec=$(new_world report-publication-failure)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  mkdir "$home/state/.startup-network.report"
  chmod 500 "$home/state/.startup-network.report"
  fm_test_start_fixture sleep 10 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID

  FM_SESSION_START_TIMEOUT=4 FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_OUT='unpublishable result' \
    run_stage "$home" "$root" start --locked 0 --harvest-pid "$claimant"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the report-publication failure never settled"
  state=$(sed -n 's/^state=//p' "$home/state/.startup-network.status")
  [ "$state" = failed ] || fail "a report-publication failure was published as $state"

  output=$(run_stage "$home" "$root" report)
  assert_contains "$output" "NETWORK_CHECKS: could not publish the deferred check report" \
    "report did not surface the report-publication failure: $output"
  output=$(run_stage "$home" "$root" harvest --pid "$claimant")
  assert_contains "$output" "NETWORK_CHECKS: could not publish the deferred check report" \
    "harvest did not surface the report-publication failure: $output"
  assert_absent "$home/state/.startup-network.delivered" \
    "harvest acknowledged a result whose report was not published"
  wait_for_startup_network_wake "$home" || fail "the report-publication failure suppressed the wake"
  assert_grep 'check	startup-network' "$home/state/.wake-queue" \
    "the report-publication failure did not reach the wake queue"

  kill "$claimant" 2>/dev/null || true
  wait "$claimant" 2>/dev/null || true
  chmod 700 "$home/state/.startup-network.report"
  pass "fm-startup-network: a report-publication failure is failed, diagnosed, and still wakes"
}

# A clean success is not captain-facing progress (AGENTS.md section 8): it must
# never become a main-blocking wake row, whether or not a session was there to
# claim and harvest it inline. The result stays durable and readable through
# `report` either way.
test_a_successful_result_never_queues_a_wake() {
  local rec home root log claimant report
  rec=$(new_world successful-result-silent)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  fm_test_start_fixture sleep 10 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID
  FM_SESSION_START_TIMEOUT=4 FM_FAKE_BOOTSTRAP_LOG="$log" \
    run_stage "$home" "$root" start --locked 0 --harvest-pid "$claimant"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the unclaimed successful worker never published"
  kill "$claimant" 2>/dev/null || true
  wait "$claimant" 2>/dev/null || true

  # Give the same settling window the crash-window test uses, then confirm no
  # wake ever lands - not a race that just hasn't finished yet.
  sleep 1
  [ ! -s "$home/state/.wake-queue" ] \
    || fail "a clean successful network-checks result queued a main-blocking wake: $(cat "$home/state/.wake-queue")"
  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" "(silent - no problems found)" \
    "a successful result was not durably readable through report: $report"

  # Bootstrap itself explicitly types completed benign work as BOOTSTRAP_INFO.
  # That producer-owned no-action record is durable but must remain just as
  # quiet as a fully silent success.
  FM_FAKE_BOOTSTRAP_LOG="$log" \
    FM_FAKE_BOOTSTRAP_OUT='BOOTSTRAP_INFO: fixture completed benign work' \
    run_stage "$home" "$root" run --locked 0
  [ ! -s "$home/state/.wake-queue" ] \
    || fail "a BOOTSTRAP_INFO-only success queued a main-blocking wake: $(cat "$home/state/.wake-queue")"
  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" "BOOTSTRAP_INFO: fixture completed benign work" \
    "the completed no-action fact was not retained in the durable report"

  pass "fm-startup-network: silent and explicitly informational successes never queue a main-blocking wake"
}

# The FAILED/actionable half of the same contract, paired with the success
# test above: an actionable report (here, a MISSING: line bootstrap-diagnostics
# would load a skill for) still reaches the wake queue even when unclaimed.
test_an_actionable_successful_result_still_queues_a_wake() {
  local rec home root log claimant
  rec=$(new_world actionable-result-wakes)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  fm_test_start_fixture sleep 10 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID
  FM_SESSION_START_TIMEOUT=4 FM_FAKE_BOOTSTRAP_LOG="$log" \
    FM_FAKE_BOOTSTRAP_OUT='MISSING: some-tool (install: brew install some-tool)' \
    run_stage "$home" "$root" start --locked 0 --harvest-pid "$claimant"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the unclaimed actionable worker never published"
  kill "$claimant" 2>/dev/null || true
  wait "$claimant" 2>/dev/null || true

  wait_for_startup_network_wake "$home" \
    || fail "an actionable successful (state=done) result never queued a wake"
  assert_grep 'check	startup-network' "$home/state/.wake-queue" \
    "an actionable result did not reach the wake queue"

  pass "fm-startup-network: an actionable state=done report still queues a wake"
}

test_deferred_invalid_secondmate_markers_queue_durable_findings() {
  local kind rec home root log target report err seq generation
  for kind in malformed symlink; do
    rec=$(new_world "deferred-invalid-marker-$kind")
    IFS='|' read -r home root log <<EOF
$rec
EOF
    printf '%s\n' $$ > "$home/state/.lock"
    if [ "$kind" = malformed ]; then
      printf '../other-home\n' > "$home/.fm-secondmate-home"
    else
      target="$TMP_ROOT/deferred-invalid-marker-$kind/marker-target"
      printf 'mate\n' > "$target"
      ln -s "$target" "$home/.fm-secondmate-home"
    fi

    FM_FAKE_BOOTSTRAP_LOG="$log" run_stage "$home" "$root" run --locked 1
    assert_grep $'check\tinactive-reconcile-diagnostic:invalid-secondmate-home\t' "$home/state/.wake-queue" \
      "$kind marker finding was swallowed by the deferred startup stage"
    report=$(run_stage "$home" "$root" report)
    assert_contains "$report" "(silent - no problems found)" \
      "$kind marker fixture unexpectedly depended on the network report"

    err="$home/drain.err"
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" fm_test_run_fixture "$DRAIN" >/dev/null 2> "$err"
    seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$err")
    generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
    [ -n "$seq" ] && [ -n "$generation" ] \
      || fail "$kind marker wake did not issue a durable acknowledgement"
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" fm_test_run_fixture "$DRAIN" \
      --ack-through "$seq" --recovery-generation "$generation" >/dev/null
    assert_no_grep 'inactive-reconcile-diagnostic:invalid-secondmate-home' "$home/state/.wake-queue" \
      "$kind marker wake could not be acknowledged"
  done
  pass "fm-startup-network: deferred invalid secondmate markers produce durable wakes"
}

# The worker outlives the command that launched it. If another session took the
# lock meanwhile, running the mutating sweeps would sweep underneath that
# session, so they are refused - and the refusal is reported, not silent.
test_mutating_sweeps_are_refused_when_the_lock_changed_hands() {
  local rec home root log report
  rec=$(new_world lock-changed)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '222222\n' > "$home/state/.lock"

  FM_FAKE_BOOTSTRAP_LOG="$log" run_stage "$home" "$root" run --locked 1 --lock-pid 111111
  assert_grep 'network=only detect_only=1' "$log" \
    "the worker ran mutating sweeps for a lock it no longer held"
  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" "NETWORK_CHECKS: the fleet lock was no longer held" \
    "the downgrade to a read-only probe was not reported"

  # A detached start captures the lock itself and may run the mutating phase.
  : > "$log"
  printf '%s\n' $$ > "$home/state/.lock"
  FM_FAKE_BOOTSTRAP_LOG="$log" run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the lock-authorized worker never published"
  assert_grep 'network=only detect_only=0' "$log" \
    "the worker refused sweeps for the very session that still holds the lock"
  pass "fm-startup-network: manual callers cannot forge mutation authority"
}

# The unbounded per-call network work is exactly what could wedge a startup. The
# stage carries one aggregate bound, and hitting it is an actionable line.
test_the_stage_bound_is_reported_not_swallowed() {
  local rec home root log report
  rec=$(new_world stage-bound)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=20 FM_STARTUP_NETWORK_TIMEOUT=2 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  run_stage "$home" "$root" harvest --pid $$ >/dev/null
  FM_STARTUP_NETWORK_TIMEOUT=2 run_stage "$home" "$root" wait 10 >/dev/null \
    || fail "the bounded worker never settled"
  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" "NETWORK_CHECKS: hit the 2s bound before finishing" \
    "a wedged deferred stage was not reported: $report"
  assert_contains "$report" "fm-startup-network.sh run --locked 1" \
    "the timeout line did not say how to rerun the stage"
  wait_for_startup_network_wake "$home" || fail "the timed-out worker never settled delivery"
  assert_grep 'check	startup-network' "$home/state/.wake-queue" \
    "a timed-out stage did not surface to the agent"
  pass "fm-startup-network: an aggregate bound turns a wedged sweep into an actionable line"
}

# A worker killed before publication leaves a `running` record behind.
# That record must read as work to redo, not as work still in flight.
test_an_abandoned_run_reads_as_needing_a_rerun() {
  local rec home root log report
  rec=$(new_world abandoned)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  cat > "$home/state/.startup-network.status" <<EOF
state=running
pid=999999999
started=$(date +%s)
locked=1
phases=probe,sweeps
EOF

  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" "NETWORK_CHECKS: the deferred check worker stopped before publishing" \
    "an abandoned run still read as in progress: $report"
  assert_contains "$report" "dead-secondmate relaunch" \
    "the abandoned run did not name the checks that never completed"

  # A record older than the whole aggregate bound is abandoned even when its pid
  # happens to be alive again, so "in progress" can never become permanent.
  cat > "$home/state/.startup-network.status" <<EOF
state=running
pid=$$
started=$(( $(date +%s) - 400 ))
locked=1
phases=probe,sweeps
EOF
  assert_contains "$(FM_STARTUP_NETWORK_TIMEOUT=10 run_stage "$home" "$root" report)" \
    "NETWORK_CHECKS: the deferred check worker stopped before publishing" \
    "a record that outlived the stage bound still read as in progress"
  pass "fm-startup-network: an abandoned run reports as needing a rerun, never as in progress forever"
}

test_locked_start_is_not_satisfied_by_an_inflight_probe() {
  local rec home root log waited=0
  rec=$(new_world probe-then-locked)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"
  printf '../other-home\n' > "$home/.fm-secondmate-home"

  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=6 \
    run_stage "$home" "$root" start --locked 0 --harvest-pid $$
  while ! grep -Fq 'detect_only=1' "$log" 2>/dev/null && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_grep 'network=only detect_only=1' "$log" \
    "the probe-only worker was not in flight before the locked request"

  FM_FAKE_BOOTSTRAP_LOG="$log" \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  run_stage "$home" "$root" wait 30 >/dev/null \
    || fail "the locked request never published"
  assert_grep 'network=only detect_only=0' "$log" \
    "the in-flight probe-only worker suppressed the locked sweeps"
  assert_grep $'check\tinactive-reconcile-diagnostic:invalid-secondmate-home\t' "$home/state/.wake-queue" \
    "the in-flight probe-only worker suppressed the locked inactive scan"
  pass "fm-startup-network: locked requests supersede in-flight probe-only workers"
}

# Two session opens in quick succession must not run the same mutating sweeps
# concurrently against each other.
test_start_is_single_flight() {
  local rec home root log runs
  rec=$(new_world single-flight)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=6 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  await_worker_record "$home"
  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=6 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  run_stage "$home" "$root" wait 40 >/dev/null || fail "the worker never published"

  runs=$(grep -c 'network=only' "$log" || true)
  [ "$runs" -eq 1 ] || fail "a second start launched a competing worker ($runs runs): $(cat "$log")"
  pass "fm-startup-network: a second start never launches a competing worker"
}

test_start_reserves_its_generation_before_returning() {
  local rec home root log report
  rec=$(new_world generation-reservation)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  cat > "$home/state/.startup-network.status" <<EOF
state=done
pid=999999999
started=1
finished=2
rc=0
locked=0
phases=probe
generation=old
lock_pid=
EOF
  printf 'old result\n' > "$home/state/.startup-network.report"

  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=5 \
    run_stage "$home" "$root" start --locked 0 --harvest-pid $$
  report=$(run_stage "$home" "$root" harvest --pid $$)
  assert_contains "$report" "IN PROGRESS" \
    "harvest exposed the previous generation after a new start returned: $report"
  assert_not_contains "$report" "old result" \
    "harvest printed a stale generation's report"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the reserved generation never published"
  pass "fm-startup-network: start atomically reserves the generation harvest observes"
}

test_new_lock_owner_does_not_reuse_the_previous_owners_worker() {
  local rec home root log generation_one generation_two next_owner
  rec=$(new_world owner-handoff)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"
  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=6 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  generation_one=$(sed -n 's/^generation=//p' "$home/state/.startup-network.status")

  next_owner=$(/bin/ps -o ppid= -p $$ | tr -d ' ')
  printf '%s\n' "$next_owner" > "$home/state/.lock"
  FM_FAKE_HARNESS_PID_OVERRIDE="$next_owner" FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=1 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  generation_two=$(sed -n 's/^generation=//p' "$home/state/.startup-network.status")
  [ "$generation_one" != "$generation_two" ] \
    || fail "the new lock owner reused the previous owner's generation"
  run_stage "$home" "$root" wait 30 >/dev/null || fail "the new owner's generation never published"
  pass "fm-startup-network: a new lock owner gets a distinct worker generation"
}

test_lock_takeover_stays_read_only_while_a_sweep_holds_the_lease() {
  local rec home root log next_owner out rc started elapsed waited=0
  rec=$(new_world sweep-lease)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"
  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=6 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$
  while [ ! -s "$log" ] && [ "$waited" -lt 200 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -s "$log" ] || fail "the mutating sweep never started: $(cat "$home/state/.startup-network.status" 2>/dev/null)"

  # The claimant must be a real fixture harness, not an ancestor of the test
  # runner whose contiguous harness chain can include the developer session.
  cp /bin/bash "$root/bin/codex-fixture"
  started=$(date +%s)
  rc=0
  # shellcheck disable=SC2016 # Expand the home and PID in the fixture harness.
  out=$(PATH="$root/bin:$PATH" FM_FAKE_HARNESS_PID='' FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    fm_test_run_fixture "$root/bin/codex-fixture" -c '
      "$FM_ROOT_OVERRIDE/bin/fm-lock.sh"; exit $?
    ' 2>&1) || rc=$?
  elapsed=$(( $(date +%s) - started ))
  [ "$rc" -ne 0 ] || fail "lock takeover succeeded while the prior sweep was mutating"
  [ "$elapsed" -lt 4 ] || fail "lock takeover blocked ${elapsed}s behind deferred network work"
  assert_contains "$out" "operate read-only" \
    "a lease-blocked takeover did not fail closed to read-only: $out"
  cmp -s "$home/state/.lock" <(printf '%s\n' "$$") \
    || fail "the lease-blocked takeover replaced the prior owner"
  assert_absent "$home/state/.lock.start" "the lease-blocked takeover created a sidecar"

  run_stage "$home" "$root" wait 30 >/dev/null || fail "the leased sweep never settled"
  # shellcheck disable=SC2016 # Expand the home and PID in the fixture harness.
  out=$(PATH="$root/bin:$PATH" FM_FAKE_HARNESS_PID='' FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    fm_test_run_fixture "$root/bin/codex-fixture" -c '
      printf "%s\n" "$$" > "$FM_HOME/next-owner"
      "$FM_ROOT_OVERRIDE/bin/fm-lock.sh"; exit $?
    ' 2>&1) \
    || fail "lock takeover still failed after the sweep released its lease: $out"
  next_owner=$(cat "$home/next-owner")
  assert_contains "$out" "lock acquired: harness pid $next_owner" \
    "acquisition did not report the fixture's next owner"
  [ "$(cat "$home/state/.lock")" = "$next_owner" ] \
    || fail "the fleet lock did not record the fixture's next owner"
  pass "fm-startup-network: fleet-lock takeover cannot overlap a mutating sweep"
}

# Every record carries a start offset from ONE origin, so the artifact reads as a
# timeline and not just a bag of durations. The origin is normally exported by the
# stage, but a process that starts recording without one has to adopt an origin
# and KEEP it: recomputing it per record would silently flatten every offset to
# zero and lose the ordering the artifact exists to show. Driven with explicit
# start stamps so the assertion does not depend on the host clock's resolution.
test_records_share_one_origin_so_offsets_form_a_timeline() {
  local dir log offsets count second third
  dir="$TMP_ROOT/timing-origin"
  mkdir -p "$dir"
  log="$dir/timings.tsv"

  (
    # shellcheck source=bin/fm-timing-lib.sh
    . "$ROOT/bin/fm-timing-lib.sh"
    unset FM_TIMING_EPOCH_MS
    FM_TIMING_LOG=$log
    export FM_TIMING_LOG
    base=$(fm_timing_now_ms)
    fm_timing_record phase first "$base"
    fm_timing_record phase second "$(( base + 5000 ))"
    fm_timing_record phase third "$(( base + 9000 ))"
  )

  # The origin lands within the first record, so that record's own offset rounds
  # to zero; what proves the origin was KEPT is that the later records are spaced
  # by exactly the interval they were given. Recomputing the origin per record
  # would report every one of them as zero.
  offsets=$(awk -F'\t' '$1 == "v1" { print $4 }' "$log")
  count=$(printf '%s\n' "$offsets" | grep -c .)
  second=$(printf '%s\n' "$offsets" | sed -n 2p)
  third=$(printf '%s\n' "$offsets" | sed -n 3p)
  [ "$count" -eq 3 ] || fail "expected three records, got: $offsets"
  [ "$second" -gt 0 ] && [ "$third" -gt "$second" ] \
    || fail "records did not share one origin - offsets were: $offsets"
  [ "$(( third - second ))" -eq 4000 ] \
    || fail "offsets did not preserve the interval between records: $offsets"
  pass "fm-startup-network: timing records share one origin so their offsets form a timeline"
}

# The whole point of the artifact is that it is FREE until someone asks for it.
# `harvest` is what composes a session start's NETWORK CHECKS section, so a
# timing line leaking into it would be a change to every startup's output; only
# the on-demand `report` may print them.
test_timings_are_published_and_only_the_on_demand_report_prints_them() {
  local rec home root log report_out harvest_out
  rec=$(new_world timings-published)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_OUT='sweep finding' \
    FM_FAKE_TIMING_PHASE=fleet-sync FM_FAKE_TIMING_DETAIL=dotfiles-private \
    run_stage "$home" "$root" run --locked 1

  assert_present "$home/state/.startup-network.timings" \
    "a finished run published no timing record"
  assert_grep 'fleet-sync' "$home/state/.startup-network.timings" \
    "the stage did not publish what the sweep recorded"
  assert_grep 'stage	network-checks' "$home/state/.startup-network.timings" \
    "the stage did not record its own bounded total"

  report_out=$(run_stage "$home" "$root" report)
  assert_contains "$report_out" "sweep finding" "report stopped printing the sweep result"
  assert_contains "$report_out" "TIMINGS" "report did not print the per-step timings"
  assert_contains "$report_out" "fleet-sync dotfiles-private" \
    "report did not attribute the elapsed time to the clone that spent it"
  assert_contains "$report_out" "slowest:" "report did not surface the slowest steps"

  harvest_out=$(run_stage "$home" "$root" harvest --pid $$)
  assert_contains "$harvest_out" "sweep finding" "harvest stopped printing the sweep result"
  assert_not_contains "$harvest_out" "TIMINGS" \
    "the timings leaked into the session-start digest section"
  assert_not_contains "$harvest_out" "slowest:" \
    "the timings leaked into the session-start digest section"
  pass "fm-startup-network: timings are durable and printed only on demand"
}

# A run that hit the bound is exactly the run worth attributing, so whatever the
# killed sweeps managed to record must survive rather than being discarded with
# them.
test_a_bounded_run_still_publishes_the_timings_it_managed_to_record() {
  local rec home root log report_out
  rec=$(new_world timings-partial)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  # Leave setup headroom before the deliberate 20-second sweep stall; a
  # one-second bound can expire before the fixture records its first sample.
  FM_STARTUP_NETWORK_TIMEOUT=5 FM_SESSION_START_TIMEOUT=2 \
    FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=20 \
    FM_FAKE_TIMING_PHASE=secondmate-liveness FM_FAKE_TIMING_DETAIL='mate-a@host-one' \
    run_stage "$home" "$root" run --locked 1

  [ "$(sed -n 's/^state=//p' "$home/state/.startup-network.status")" = timeout ] \
    || fail "the bounded run did not record itself as timed out"
  report_out=$(run_stage "$home" "$root" report)
  assert_contains "$report_out" "hit the 5s bound" "the bound stopped being reported"
  assert_contains "$report_out" "secondmate-liveness mate-a@host-one" \
    "a timed-out run discarded the partial timings its sweeps had already recorded"
  pass "fm-startup-network: a timed-out run still publishes the partial timings it recorded"
}

# The artifact is read by a human looking at a slow startup, so it must be
# incapable of carrying an argv or a credential out of a sweep, and incapable of
# being broken by one either: a detail with tabs or newlines would otherwise
# forge extra records.
test_the_timing_artifact_cannot_carry_a_command_line_or_forge_records() {
  local rec home root log lines report_out
  rec=$(new_world timings-sanitized)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"

  FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_TIMING_PHASE=secondmate-sync \
    FM_FAKE_TIMING_DETAIL="ssh -i /key host	v1	forged	0	9999
GITHUB_TOKEN=ghp_supersecretvalue" \
    run_stage "$home" "$root" run --locked 1

  assert_no_grep 'ghp_supersecretvalue' "$home/state/.startup-network.timings" \
    "the timing artifact carried a credential-shaped value through"
  assert_no_grep 'forged' "$home/state/.startup-network.timings" \
    "a detail containing tabs forged an extra timing record"
  assert_no_grep 'ssh' "$home/state/.startup-network.timings" \
    "the timing artifact carried a command line through"
  assert_grep 'unrecordable' "$home/state/.startup-network.timings" \
    "free text was silently dropped instead of being marked unrecordable"
  lines=$(grep -c . "$home/state/.startup-network.timings")
  [ "$lines" -eq 2 ] \
    || fail "one sweep record plus the stage total should be 2 lines, got $lines"

  # The step itself is still measured - only its untrustworthy label is refused,
  # so a sweep that mislabels itself still shows up as time spent.
  assert_grep 'secondmate-sync' "$home/state/.startup-network.timings" \
    "refusing the label also discarded the measurement"

  report_out=$(run_stage "$home" "$root" report)
  assert_not_contains "$report_out" "ghp_supersecretvalue" \
    "the rendered report printed a credential-shaped value"
  pass "fm-startup-network: the timing artifact cannot carry a command line or forge records"
}

reap_probe=${FM_STARTUP_NETWORK_REAP_PROBE:-}
if [ "$reap_probe" = outer ]; then
  TMPDIR="$TMP_ROOT" TMP="$TMP_ROOT" FM_STARTUP_NETWORK_REAP_PROBE=inner \
    fm_test_start_fixture bash "$0" ||
    fail "could not start inner reap probe"
  wait "$FM_TEST_FIXTURE_PID"
  exit $?
fi

# A nested copy of this file, used only to prove cleanup. It arms the same
# reaper as the suite, starts a claimant and detached worker, then waits to be killed.
if [ "$reap_probe" = 1 ] || [ "$reap_probe" = inner ]; then
  [ -n "${FM_STARTUP_NETWORK_REAP_INFO:-}" ] || exit 2
  rec=$(new_world reap-probe)
  IFS='|' read -r home root log <<EOF
$rec
EOF
  printf '%s\n' $$ > "$home/state/.lock"
  printf '%s\n' "$TMP_ROOT" > "$FM_STARTUP_NETWORK_REAP_INFO"
  fm_test_start_fixture sleep 30 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID
  printf '%s\n' "$claimant" "$$" >> "$FM_STARTUP_NETWORK_REAP_INFO"
  cat > "$root/bin/late-parent.sh" <<'SH'
#!/usr/bin/env bash
set -m
(
  trap '' TERM
  exec sleep 60
) &
printf '%s\n' "$$" "$!" > "$1"
wait "$!"
SH
  chmod +x "$root/bin/late-parent.sh"
  fm_test_start_fixture "$root/bin/late-parent.sh" "$root/late-ready" ||
    fail "could not start fixture parent"
  while [ ! -s "$root/late-ready" ]; do sleep 0.1; done
  cat "$root/late-ready" >> "$FM_STARTUP_NETWORK_REAP_INFO"
  if ! FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=60 \
    run_stage "$home" "$root" start --locked 1 --harvest-pid $$; then
    printf 'start-failed\n' >> "$FM_STARTUP_NETWORK_REAP_INFO"
    exit 1
  fi
  worker=$(sed -n 's/^pid=//p' "$home/state/.startup-network.status")
  printf '%s\n' "$FM_TEST_FIXTURE_PID" "$worker" ready >> "$FM_STARTUP_NETWORK_REAP_INFO"
  wait "$claimant"
  exit 1
fi

fixture_groups_in_sessions() {
  local snapshot
  snapshot=$(fm_test_fixture_process_snapshot) || return 1
  awk -v sessions="$*" '
    BEGIN {
      n = split(sessions, sid, " ")
      for (i = 1; i <= n; i++) owned[sid[i]] = 1
    }
    $4 !~ /^Z/ && ($3 in owned) { groups[$2] = 1 }
    END { for (group in groups) print group }
  ' <<< "$snapshot"
}

# kill -0 is true for a zombie, so a process that already exited still looks
# alive until it is reaped. ps state is the distinction the assertion needs.
process_is_running() {  # <pid>
  local stat
  stat=$(ps -p "$1" -o stat= 2>/dev/null || true)
  case "$stat" in
    ''|Z*) return 1 ;;
  esac
  return 0
}

test_killing_the_suite_reaps_detached_fixture_processes() {
  local info probe_stderr runner_tmp probe root claimant inner fixture_parent sleeper parent_group sleeper_group
  local stage_session worker i test_case mode survivors status expected
  info="$TMP_ROOT/reap-probe-info"
  probe_stderr="$TMP_ROOT/reap-probe-stderr"
  runner_tmp="$TMP_ROOT/runner-tmp"
  for test_case in timeout term outer; do
    : > "$info"
    mkdir "$runner_tmp"
    mode=1
    if [ "$test_case" = outer ]; then
      mode=outer
    fi
    TMPDIR="$runner_tmp" TMP="$runner_tmp" \
      FM_STARTUP_NETWORK_REAP_PROBE="$mode" FM_STARTUP_NETWORK_REAP_INFO="$info" \
      fm_test_start_fixture bash "$ROOT/tests/fm-startup-network.test.sh" 2>"$probe_stderr" ||
      fail "could not launch the reap probe ($test_case)"
    probe=$FM_TEST_FIXTURE_PID
    i=0
    while [ "$i" -lt 150 ] && ! grep -qx ready "$info"; do
      process_is_running "$probe" ||
        fail "the reap probe exited early ($test_case): $(cat "$info" "$probe_stderr")"
      sleep 0.1
      i=$((i + 1))
    done
    grep -qx ready "$info" ||
      fail "the reap probe never became ready ($test_case): $(cat "$probe_stderr")"
    {
      IFS= read -r root
      IFS= read -r claimant
      IFS= read -r inner
      IFS= read -r fixture_parent
      IFS= read -r sleeper
      IFS= read -r stage_session
      IFS= read -r worker
    } < "$info"
    case "$root" in
      "$runner_tmp"/*) ;;
      *) fail "the reap probe put its fixtures outside TMPDIR ($test_case): $root" ;;
    esac
    if ! process_is_running "$worker" || ! process_is_running "$claimant" ||
      ! process_is_running "$inner" || ! process_is_running "$sleeper"; then
      fail "the reap probe did not start all fixtures ($test_case)"
    fi
    parent_group=$(ps -p "$fixture_parent" -o pgid=)
    sleeper_group=$(ps -p "$sleeper" -o pgid=)
    [ -n "$parent_group" ] && [ -n "$sleeper_group" ] && [ "$parent_group" != "$sleeper_group" ] ||
      fail "the sleeping fixture child did not have its own process group ($test_case)"
    expected=143
    if [ "$test_case" = timeout ]; then
      kill -KILL "$probe"
      rm -rf "$runner_tmp"
      expected=137
    else
      kill -TERM "$probe"
    fi
    status=0
    wait "$probe" 2>/dev/null || status=$?
    [ "$status" -eq "$expected" ] || fail "the reap probe exited with $status ($test_case)"
    i=0
    while :; do
      survivors=$(fixture_groups_in_sessions "$claimant" "$fixture_parent" "$stage_session") ||
        fail "could not inspect fixture process groups ($test_case)"
      if [ -z "$survivors" ] && ! process_is_running "$worker" && ! process_is_running "$claimant" &&
        ! process_is_running "$inner" && ! process_is_running "$sleeper" && [ ! -d "$root" ]; then
        break
      fi
      if [ "$test_case" != timeout ] || [ "$i" -ge 149 ]; then
        fail "fixtures outlived the suite ($test_case): groups=$survivors worker=$worker claimant=$claimant suite=$inner sleeper=$sleeper $(cat "$probe_stderr")"
      fi
      sleep 0.1
      i=$((i + 1))
    done
    rm -rf "$runner_tmp"
  done
  pass "fm-startup-network: timeout and interruption reap detached fixture processes"
}

test_launch_owner_startup_and_bounded_worker_handoff() {
  local rec home root log launcher startup bare old new phase gen held_pid coordinator i out
  rec=$(new_world launch-owner-handoff)
  IFS='|' read -r home root log <<< "$rec"
  mkdir -p "$home/config"
  printf 'launch-v1\n' > "$home/config/session-lock-owner"
  printf 'manual\n' > "$home/config/backlog-backend"
  ln -s "$ROOT/bin/fm-session-owner-publish.mjs" "$root/bin/fm-session-owner-publish.mjs"
  ln -s "$ROOT/bin/fm-session-owner-darwin.py" "$root/bin/fm-session-owner-darwin.py"
  ln -s "$ROOT/docs" "$root/docs"
  for phase in fm-herdr-session-cleanup.sh fm-inactive-reconcile.sh fm-home-summary-refresh.sh; do
    unlink "$root/bin/$phase"
    printf '#!/bin/sh\nexit 0\n' > "$root/bin/$phase"
    chmod +x "$root/bin/$phase"
  done
  cat > "$root/bin/fm-bootstrap.sh" <<'SH'
#!/bin/bash
set -eu
generation=${FM_BOOTSTRAP_NETWORK_LOCK_GEN:-}
if [ "${FM_BOOTSTRAP_NETWORK:-}" = skip ] && [ "${FM_BOOTSTRAP_DETECT_ONLY:-0}" = 0 ]; then
  generation=$("${0%/*}/fm-lock.sh" verify)
fi
printf '%s %s %s\n' "${FM_BOOTSTRAP_NETWORK:-}" "${FM_BOOTSTRAP_DETECT_ONLY:-0}" \
  "${generation:-none}" >> "$FM_FAKE_BOOTSTRAP_LOG"
if [ "${FM_BOOTSTRAP_NETWORK:-}" = only ] && [ -e "$FM_HOME/hold-sweep" ]; then
  : > "$FM_HOME/sweep-running"
  for _ in $(seq 1 300); do
    if [ -e "$FM_HOME/release-sweep" ]; then
      : > "$FM_HOME/sweep-finished"
      exit 0
    fi
    sleep 0.05
  done
  exit 1
fi
SH
  launcher="$root/bin/fm-session-launch.sh"
  startup="$root/bin/fm-session-start.sh"

  printf '100\t1\tcheck\tfixture\tqueued\n' > "$home/state/.wake-queue"
  : > "$home/hold-sweep"
  # shellcheck disable=SC2016
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_BOOTSTRAP_LOG="$log" FM_FIXTURE_STARTUP="$startup" \
    fm_test_start_fixture /bin/bash -ec '
      "$FM_FIXTURE_STARTUP" > "$FM_HOME/bare-digest"
      : > "$FM_HOME/bare-returned"
    '
  bare=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 300); do [ ! -e "$home/sweep-running" ] || break; sleep 0.05; done
  [ -e "$home/sweep-running" ] || fail 'bare startup did not start the bounded sweep'
  sleep 0.25
  assert_absent "$home/bare-returned" 'bare startup left a mutating worker behind'
  : > "$home/release-sweep"
  wait "$bare" || fail 'bare startup failed after sweep release'
  [ -e "$home/sweep-finished" ] || fail 'bare startup returned before sweep completion'
  out=$(cat "$home/bare-digest")
  assert_contains "$out" 'STARTUP-ONLY' 'bare startup implied a continuing session'
  assert_contains "$out" 'skipped (startup-only)' 'bare startup attempted wake handling'
  assert_grep $'100\t1\tcheck\tfixture\tqueued' "$home/state/.wake-queue" 'bare startup removed a pending wake'
  if compgen -G "$home/state/.session-start-complete*" > /dev/null; then
    fail 'bare startup advertised a continuing session'
  fi
  run_stage "$home" "$root" wait 1 >/dev/null || fail 'bare startup returned before publishing the network result'
  grep -E '^only 0 [a-f0-9]{64}$' "$log" >/dev/null || fail 'bounded worker did not carry the bare owner generation'
  rm "$home/sweep-running" "$home/release-sweep" "$home/sweep-finished"

  : > "$home/hold-sweep"
  # shellcheck disable=SC2016 # The script uses the fixture's home and binding.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_BOOTSTRAP_LOG="$log" FM_FIXTURE_STARTUP="$startup" \
    fm_test_start_fixture "$launcher" -- /bin/bash -ec '
      "$FM_FIXTURE_STARTUP" > "$FM_HOME/first-digest"
      "$FM_ROOT_OVERRIDE/bin/fm-lock.sh" verify > "$FM_HOME/owner-gen"
      : > "$FM_HOME/digest-finished"
      while [ ! -e "$FM_HOME/owner-exit" ]; do sleep 0.05; done
    '
  old=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 300); do
    [ ! -e "$home/digest-finished" ] || [ ! -e "$home/sweep-running" ] || break
    sleep 0.05
  done
  [ -e "$home/digest-finished" ] && [ -e "$home/sweep-running" ] || fail "digest blocked or sweep did not start: $(cat "$log")"
  gen=$(cat "$home/owner-gen")
  assert_grep "skip 0 $gen" "$log" 'bootstrap missed the launch generation'
  assert_grep "only 0 $gen" "$log" 'worker missed the launch generation'
  assert_contains "$(cat "$home/first-digest")" 'lock acquired: launch pid' 'first launch did not hold mutating startup'

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_BOOTSTRAP_LOG="$log" \
    "$launcher" -- "$startup" 2>&1) || fail "read-only startup did not print its digest"
  assert_contains "$out" 'READ-ONLY SESSION' 'a second live launch ran mutating startup'
  [ "$(grep -c '^skip 0 ' "$log")" -eq 2 ] || fail 'a refused launch ran mutating bootstrap'

  # A competing session cannot gain authority while the first launch's worker
  # is still writing, even after that launch exits.
  held_pid=$(cat "$home/state/.lock")
  coordinator=$(sed -n 's/^pid=//p' "$home/state/.startup-network.status")
  kill -KILL "$coordinator" || fail 'could not stop the disposable network coordinator'
  : > "$home/owner-exit"
  wait "$old" || fail 'the launch fixture could not exit'
  # shellcheck disable=SC2016 # The script uses the fixture's home and binding.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_BOOTSTRAP_LOG="$log" FM_FIXTURE_STARTUP="$startup" \
    fm_test_start_fixture "$launcher" -- /bin/bash -ec '
      : > "$FM_HOME/second-entered"
      "$FM_FIXTURE_STARTUP" > "$FM_HOME/second-digest"
    '
  new=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 200); do [ ! -e "$home/second-entered" ] || break; sleep 0.05; done
  [ -e "$home/second-entered" ] || fail 'next launcher never started'
  sleep 0.35
  [ "$(cat "$home/state/.lock")" = "$held_pid" ] || fail 'new launch took over during the prior bounded sweep'
  if out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" "$root/bin/fm-wake-drain.sh" 2>&1); then
    fail 'unbound wake drain entered during the prior generation sweep'
  fi
  assert_contains "$out" 'session launch no longer owns this home' 'wake drain missed the active acquisition claim'
  : > "$home/release-sweep"
  wait "$new" || fail 'next launcher failed after prior sweep release'
  [ -e "$home/sweep-finished" ] || fail 'the old bounded sweep did not finish'
  assert_contains "$(cat "$home/second-digest")" 'lock acquired: launch pid' 'next launch did not recover the home'
  [ "$(cat "$home/state/.lock")" != "$held_pid" ] || fail 'next launch retained the previous owner'
  run_stage "$home" "$root" wait 30 >/dev/null || fail 'the next launch worker did not settle'
  pass 'fm-startup-network: startup-only scope and continuing sessions carry the generation through a fenced handoff'
}

test_bare_startup_reaps_the_waiting_inactive_scan() {
  local rec home root log out scan_pid startup_pid status=0 i
  rec=$(new_world bare-scan-deadline)
  IFS='|' read -r home root log <<< "$rec"
  mkdir -p "$home/config" "$home/state/.inactive-outcome-reconcile.lock"
  printf 'launch-v1\n' > "$home/config/session-lock-owner"
  printf 'manual\n' > "$home/config/backlog-backend"
  printf '%s\n' "$$" > "$home/state/.inactive-outcome-reconcile.lock/pid"
  ln -s "$ROOT/bin/fm-session-owner-publish.mjs" "$root/bin/fm-session-owner-publish.mjs"
  ln -s "$ROOT/docs" "$root/docs"
  unlink "$root/bin/fm-home-summary-refresh.sh"
  printf '#!/bin/sh\nexit 0\n' > "$root/bin/fm-home-summary-refresh.sh"
  unlink "$root/bin/fm-inactive-reconcile.sh"
  cat > "$root/bin/fm-inactive-reconcile.sh" <<'SH'
#!/bin/bash
export FM_TEST_SCAN_ACTIVE=1
exec "$FM_TEST_REAL_SCAN" "$@"
SH
  cat > "$root/bin/sleep" <<'SH'
#!/bin/bash
if [ "${FM_TEST_SCAN_ACTIVE:-0}" = 1 ] && [ "$1" = 0.1 ] && [ ! -e "$FM_HOME/scan-waiter" ]; then
  printf '%s\n' "$PPID" > "$FM_HOME/scan-waiter"
  /bin/bash -c 'trap "" TERM; printf "%s\n" "$$" > "$1"; exec /bin/sleep 30' _ "$FM_HOME/scan-child"
  exit $?
fi
exec /bin/sleep "$@"
SH
  mv "$root/bin/fm-bootstrap.sh" "$root/bin/fm-bootstrap-fixture.sh"
  cat > "$root/bin/fm-bootstrap.sh" <<'SH'
#!/bin/bash
if [ "${FM_BOOTSTRAP_NETWORK:-}" = only ]; then
  read -r scan_pid < "$FM_HOME/scan-child" || exit 1
  case "$(/bin/ps -p "$scan_pid" -o stat=)" in
    ''|Z*|X*) ;;
    *) printf 'inactive scan survived into bootstrap\n'; exit 1 ;;
  esac
fi
exec "${0%/*}/fm-bootstrap-fixture.sh" "$@"
SH
  chmod +x "$root/bin/fm-home-summary-refresh.sh" "$root/bin/fm-inactive-reconcile.sh" \
    "$root/bin/fm-bootstrap.sh" "$root/bin/sleep"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=3 \
    FM_TEST_REAL_SCAN="$ROOT/bin/fm-inactive-reconcile.sh" FM_FAKE_BOOTSTRAP_LOG="$log" \
    PATH="$root/bin:$PATH" "$root/bin/fm-session-start.sh" 2>&1) || fail "bare startup failed: $out"
  assert_contains "$out" 'hit the 3s bound' 'the scan did not reach the common startup deadline'
  scan_pid=$(cat "$home/scan-waiter") || fail 'the inactive scan never waited on the held lock'
  case "$(/bin/ps -p "$scan_pid" -o stat=)" in
    ''|Z*|X*) ;;
    *) fail "inactive scan pid $scan_pid survived the startup deadline" ;;
  esac
  rm "$home/scan-waiter" "$home/scan-child"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=8 \
    FM_INACTIVE_RECONCILE_BUDGET_SECS=1 \
    FM_TEST_REAL_SCAN="$ROOT/bin/fm-inactive-reconcile.sh" FM_FAKE_BOOTSTRAP_LOG="$log" \
    PATH="$root/bin:$PATH" "$root/bin/fm-session-start.sh" 2>&1) || fail "bare startup failed: $out"
  [ -s "$home/scan-child" ] || fail 'no scan descendant waited during the local deadline fixture'
  assert_contains "$out" 'completed during this startup' 'the local scan deadline did not leave time for bootstrap'
  assert_not_contains "$out" 'hit the 8s bound' 'the waiting scan consumed the entire startup sweep'
  assert_grep 'network=only detect_only=0' "$log" 'bootstrap did not run after the local scan deadline'
  rm "$home/scan-waiter" "$home/scan-child"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=20 \
    FM_TEST_REAL_SCAN="$ROOT/bin/fm-inactive-reconcile.sh" FM_FAKE_BOOTSTRAP_LOG="$log" \
    PATH="$root/bin:$PATH" fm_test_start_fixture "$root/bin/fm-session-start.sh" > "$home/canceled-digest" 2>&1
  startup_pid=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 200); do [ ! -s "$home/scan-child" ] || break; sleep 0.05; done
  scan_pid=$(cat "$home/scan-child") || fail 'no scan descendant waited during the cancellation fixture'
  kill -TERM "$startup_pid" || fail 'bare startup exited before cancellation'
  wait "$startup_pid" || status=$?
  [ "$status" -eq 143 ] || fail "canceled startup returned $status"
  assert_absent "$home/state/.lock.acquire" 'canceled startup retained its sweep claim'
  case "$(/bin/ps -p "$scan_pid" -o stat=)" in
    ''|Z*|X*) ;;
    *) fail "inactive scan pid $scan_pid survived startup cancellation" ;;
  esac
  rm -rf "$home/state/.inactive-outcome-reconcile.lock"
  FM_HOME="$home" "$root/bin/fm-session-launch.sh" -- "$root/bin/fm-lock.sh" >/dev/null \
    || fail 'the expired sweep still blocked the next launch'
  pass 'fm-startup-network: bare startup enforces both local and enclosing scan deadlines'
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_launch_owner_startup_and_bounded_worker_handoff
  test_bare_startup_reaps_the_waiting_inactive_scan
fi

test_wait_fails_without_a_published_stage
test_start_returns_without_holding_the_callers_stdout
test_harvest_acknowledgement_suppresses_the_wake_and_no_claim_produces_it
test_a_claimant_crash_after_publish_still_queues_the_wake
test_a_report_publication_failure_is_failed_and_still_wakes
test_a_successful_result_never_queues_a_wake
test_an_actionable_successful_result_still_queues_a_wake
test_deferred_invalid_secondmate_markers_queue_durable_findings
test_mutating_sweeps_are_refused_when_the_lock_changed_hands
test_the_stage_bound_is_reported_not_swallowed
test_an_abandoned_run_reads_as_needing_a_rerun
test_locked_start_is_not_satisfied_by_an_inflight_probe
test_start_is_single_flight
test_start_reserves_its_generation_before_returning
test_new_lock_owner_does_not_reuse_the_previous_owners_worker
test_lock_takeover_stays_read_only_while_a_sweep_holds_the_lease
test_records_share_one_origin_so_offsets_form_a_timeline
test_timings_are_published_and_only_the_on_demand_report_prints_them
test_a_bounded_run_still_publishes_the_timings_it_managed_to_record
test_the_timing_artifact_cannot_carry_a_command_line_or_forge_records
test_killing_the_suite_reaps_detached_fixture_processes
echo "# fm-startup-network.test.sh: all assertions passed"

# A best-effort side-band publication must still expose failure through the
# deferred report and ordinary wake transport, rather than implying freshness.
test_summary_failure_is_reported() {
  local rec home root log report claimant
  rec=$(new_world summary-failure)
  IFS='|' read -r home root log <<< "$rec"
  printf '%s\n' $$ > "$home/state/.lock"
  rm "$root/bin/fm-home-summary-refresh.sh"
  cat > "$root/bin/fm-home-summary-refresh.sh" <<'SHFAIL'
#!/usr/bin/env bash
printf 'fixture summary deadline exceeded\n' >&2
exit 124
SHFAIL
  chmod +x "$root/bin/fm-home-summary-refresh.sh"
  fm_test_start_fixture sleep 30 || fail "could not start claimant"
  claimant=$FM_TEST_FIXTURE_PID
  FM_SESSION_START_TIMEOUT=4 FM_FAKE_BOOTSTRAP_LOG="$log" \
    run_stage "$home" "$root" start --locked 1 --harvest-pid "$claimant" >/dev/null
  await_worker_record "$home"
  run_stage "$home" "$root" wait 30 >/dev/null || fail 'summary failure did not publish a report'
  kill "$claimant" 2>/dev/null || true
  wait "$claimant" 2>/dev/null || true
  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" 'HOME_SUMMARY: deferred publication failed' 'summary failure was swallowed'
  assert_contains "$report" 'fixture summary deadline exceeded' 'summary producer diagnostic was lost'
  wait_for_startup_network_wake "$home" || fail 'late summary failure did not wake'
  pass 'fm-startup-network: summary publication failure is durable and wakes'
}
test_summary_failure_is_reported

test_summary_publishes_before_a_sweep_exhausts_its_deadline() {
  local rec home root log report
  rec=$(new_world summary-before-sweep-timeout)
  IFS='|' read -r home root log <<< "$rec"
  printf '%s\n' $$ > "$home/state/.lock"
  rm "$root/bin/fm-home-summary-refresh.sh"
  cat > "$root/bin/fm-home-summary-refresh.sh" <<'SHSUMMARY'
#!/usr/bin/env bash
sleep 3
printf 'published\n' > "$FM_HOME/state/home-summary.json"
SHSUMMARY
  chmod +x "$root/bin/fm-home-summary-refresh.sh"

  FM_HOME_SUMMARY_TIMEOUT=5 FM_STARTUP_NETWORK_TIMEOUT=2 \
    FM_FAKE_BOOTSTRAP_LOG="$log" FM_FAKE_BOOTSTRAP_SLEEP=20 \
    run_stage "$home" "$root" run --locked 1

  [ "$(cat "$home/state/home-summary.json" 2>/dev/null)" = published ] \
    || fail 'a timed-out sweep starved home-summary publication'
  [ "$(sed -n 's/^state=//p' "$home/state/.startup-network.status")" = timeout ] \
    || fail 'the sweep did not exhaust its own deadline'
  report=$(run_stage "$home" "$root" report)
  assert_contains "$report" 'NETWORK_CHECKS: hit the 2s bound' \
    'the sweep timeout was not reported after summary publication'
  pass 'fm-startup-network: summary publishes before a slow sweep exhausts its deadline'
}
test_summary_publishes_before_a_sweep_exhausts_its_deadline

test_deadline_runner_accepts_cancellation_during_spawn() {
  local preload="$TMP_ROOT/cancel-during-spawn.cjs" pid_file="$TMP_ROOT/cancelled-runner-pid" rc=0 pid
  cat > "$preload" <<'JS'
const fs = require("node:fs");
const childProcess = require("node:child_process");
const spawn = childProcess.spawn;
childProcess.spawn = (...args) => {
  const child = spawn(...args);
  fs.writeFileSync(process.env.FM_TEST_CANCELLED_RUNNER_PID, String(child.pid) + "\n");
  process.emit("SIGTERM");
  return child;
};
JS
  # shellcheck disable=SC2016 # The fixture shell expands its positional argument.
  NODE_OPTIONS="--require=$preload" FM_TEST_CANCELLED_RUNNER_PID="$pid_file" \
    fm_test_run_fixture bash -uc '
      . "$1/bin/fm-timeout-lib.sh"
      fm_run_startup_interruptible fm_run_startup_deadline --deadline-only --network-budget 3 3 bash -c "echo >&3; exec 3>&-; exec sleep 10"
    ' _ "$ROOT" || rc=$?
  [ "$rc" -eq 143 ] || fail "cancellation during spawn returned $rc instead of 143"
  read -r pid < "$pid_file" || fail 'the deadline runner did not spawn the fixture'
  if process_is_running "$pid"; then
    kill "$pid" 2>/dev/null || true
    fail 'the deadline runner returned before the cancelled child stopped'
  fi
  pass 'fm-startup-network: the deadline runner joins a child cancelled during spawn'
}

test_deadline_runner_allows_rollback() {
  local mode=${1:-normal} parent="$TMP_ROOT/rollback-parent" nested="$TMP_ROOT/rollback-nested"
  local home="$TMP_ROOT/deadline-rollback-$mode" preload="$TMP_ROOT/delay-rollback.cjs" rc=0 fixture i
  mkdir -p "$home"
  cat > "$nested" <<'SH'
#!/bin/bash
trap 'sleep 0.1; rm -f "$FM_TEST_ROLLBACK/unfinished-nested"; exit 0' TERM
: > "$FM_TEST_ROLLBACK/unfinished-nested"
: > "$FM_TEST_ROLLBACK/nested-started"
while :; do sleep 1; done
SH
  cat > "$parent" <<'SH'
#!/bin/bash
echo >&3
exec 3>&-
set -m
rollback() {
  (
    sleep 0.2
    rm -f "$FM_TEST_ROLLBACK/unfinished-parent"
  ) &
  wait "$!"
  exit 0
}
trap rollback TERM
: > "$FM_TEST_ROLLBACK/unfinished-parent"
bash "$1" &
wait "$!"
SH
  cat > "$preload" <<'JS'
const fs = require("node:fs");
const childProcess = require("node:child_process");
const scan = childProcess.execFileSync;
let scans = 0;
childProcess.execFileSync = (file, args, ...options) => {
  if (process.env.FM_TEST_ROLLBACK_MODE === "late" &&
      fs.existsSync(process.env.FM_TEST_ROLLBACK + "/nested-started")) {
    if (++scans === 1) throw Object.assign(new Error("scanner unavailable"), { code: "EAGAIN" });
    if (scans === 2) {
      const snapshot = scan(file, args, ...options);
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5200);
      return snapshot;
    }
  }
  return scan(file, args, ...options);
};
JS
  # shellcheck disable=SC2016 # The fixture shell expands its positional arguments.
  FM_TEST_ROLLBACK="$home" FM_TEST_ROLLBACK_MODE="$mode" NODE_OPTIONS="--require=$preload" fm_test_start_fixture bash -uc '
    . "$1/bin/fm-timeout-lib.sh"
    fm_run_startup_interruptible fm_run_startup_deadline --deadline-only --network-budget 2 3 bash "$2" "$3"
  ' _ "$ROOT" "$parent" "$nested" || fail 'could not start the deadline rollback fixture'
  fixture=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 260); do
    process_is_running "$fixture" || break
    sleep 0.05
  done
  ! process_is_running "$fixture" || fail 'the reaper stayed parked after the process groups stopped'
  wait "$fixture" || rc=$?
  [ "$rc" -eq 124 ] || fail "deadline rollback returned $rc instead of 124"
  [ -e "$home/nested-started" ] || fail 'the nested rollback fixture did not start'
  assert_absent "$home/unfinished-parent" 'the main group missed its rollback'
  assert_absent "$home/unfinished-nested" 'the nested group missed its rollback'
  pass "fm-startup-network: deadline cancellation waits for both process groups to roll back ($mode scan)"
}

test_unavailable_startup_scanner_prevents_work() {
  local fakebin ran="$TMP_ROOT/unscanned-startup" scope rc
  local -a options
  fakebin=$(fm_fakebin "$TMP_ROOT/unavailable-startup-scanner")
  printf '#!/bin/sh\nexit 127\n' > "$fakebin/ps"
  chmod +x "$fakebin/ps"
  for scope in startup deadline; do
    options=()
    [ "$scope" != deadline ] || options=(--deadline-only)
    rc=0
    # shellcheck disable=SC2016 # Each child shell expands its own script.
    PATH="$fakebin:$PATH" FM_TEST_STARTUP_UNSCANNED="$ran" fm_test_run_fixture bash -uc '
      . "$1/bin/fm-timeout-lib.sh"
      shift
      fm_run_startup_interruptible fm_run_startup_deadline "$@" --network-budget 2 2 bash -c '\''
        echo >&3
        : > "$FM_TEST_STARTUP_UNSCANNED"
      '\''
    ' _ "$ROOT" ${options[@]+"${options[@]}"} > "$fakebin/output" 2>&1 || rc=$?
    [ "$rc" -eq 127 ] || fail "$scope did not fail promptly when the scanner was unavailable"
    assert_absent "$ran" "$scope started work without a functioning process scanner"
    assert_grep 'startup process scanner is unavailable' "$fakebin/output" 'the scanner failure was not reported'
  done
  pass 'fm-startup-network: unavailable process scanning prevents both startup sweep modes'
}

test_startup_only_group_timeout_preserves_claim() {
  local home=$1 root=$2 log=$3 startup refresh scan_failure="$1/startup-scan-failure" contender i
  rm -f "$home/refresh-pid"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_SESSION_START_TIMEOUT=30 FM_STARTUP_NETWORK_TIMEOUT=20 \
    FM_FAKE_CLONE_REFRESH=group FM_FAKE_BOOTSTRAP_LOG="$log" \
    NODE_OPTIONS="--require=$home/fail-scan.cjs" FM_TEST_SWEEP_SCAN_FAILED="$scan_failure" \
    PATH="$root/bin:$PATH" fm_test_start_fixture "$root/bin/fm-session-start.sh" > "$home/hard-kill-digest" 2>&1
  startup=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 200); do
    [ ! -s "$home/refresh-pid" ] || break
    sleep 0.05
  done
  read -r refresh < "$home/refresh-pid" || fail "startup-only digest did not start refresh: $(cat "$home/hard-kill-digest")"
  kill -TERM -- "-$startup" || fail 'could not cancel the startup process group'
  for i in $(seq 1 60); do
    [ ! -s "$scan_failure" ] || break
    sleep 0.05
  done
  [ -s "$scan_failure" ] || fail 'startup cancellation did not reach the sweep reaper'
  kill -KILL -- "-$startup" || fail 'the startup group exited before the hard-kill fixture'
  wait "$startup" 2>/dev/null || true
  # shellcheck disable=SC2016 # The successor shell expands its launch environment.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" fm_test_start_fixture "$root/bin/fm-session-launch.sh" -- bash -ec '
    : > "$FM_HOME/digest-successor-entered"
    "$FM_ROOT_OVERRIDE/bin/fm-lock.sh"
    : > "$FM_HOME/digest-successor-published"
  ' || fail 'could not start a replacement after killing the startup caller'
  contender=$FM_TEST_FIXTURE_PID
  for i in $(seq 1 40); do
    [ ! -e "$home/digest-successor-entered" ] || break
    sleep 0.05
  done
  [ -e "$home/digest-successor-entered" ] || fail 'the replacement did not attempt acquisition'
  sleep 0.5
  if [ -e "$home/digest-successor-published" ] || ! process_is_running "$refresh"; then
    kill -TERM "$refresh" 2>/dev/null || true
    fail 'startup hard kill broke the live refresh claim fixture'
  fi
  : > "$scan_failure.resolved"
  for i in $(seq 1 100); do
    [ ! -e "$home/digest-successor-published" ] || break
    sleep 0.05
  done
  [ -e "$home/digest-successor-published" ] || fail 'the reaper did not finish and release the claim'
  wait "$contender" || fail 'the replacement failed to acquire after cleanup'
  ! process_is_running "$refresh" || fail 'a nested refresh group survived the claim release'
  pass 'fm-startup-network: startup hard kill leaves the claim held until refresh cleanup'
}

# A continuing sweep on a launch-bound home is bounded by the acquisition claim
# holder itself. When the deadline fires, local refresh work must stop before the
# claim can be reclaimed. Recovered terminal servers survive sweep cleanup.
test_continuing_sweep_cannot_outlive_its_claim() {
  local rec home root log daemon daemon_state deadline summary_sleep summary_limit clone object i budget began elapsed herdr_pid_file
  local scan_failure claim_owner command output rc attempts contender failure base_home attempts_file reason survivor rollback
  local cases=(inner outer long-summary fleet fleet-tight fleet-stopped fleet-stubborn fleet-orphan fleet-clean-scan fleet-initial-scan)
  rec=$(new_world continuing-sweep-claim)
  IFS='|' read -r home root log <<< "$rec"
  mkdir -p "$home/config"
  printf 'launch-v1\n' > "$home/config/session-lock-owner"
  printf 'manual\n' > "$home/config/backlog-backend"
  ln -s "$ROOT/bin/fm-session-owner-publish.mjs" "$root/bin/fm-session-owner-publish.mjs"
  ln -s "$ROOT/bin/fm-session-owner-darwin.py" "$root/bin/fm-session-owner-darwin.py"
  ln -s "$ROOT/docs" "$root/docs"
  unlink "$root/bin/fm-inactive-reconcile.sh"
  printf '#!/bin/sh\nexit 0\n' > "$root/bin/fm-inactive-reconcile.sh"
  unlink "$root/bin/fm-home-summary-refresh.sh"
  cat > "$root/bin/fm-home-summary-refresh.sh" <<'SH'
#!/bin/sh
sleep "${FM_FAKE_SUMMARY_SLEEP:-0}"
SH
  git init -q "$home/remote" || fail 'could not create the refresh remote'
  {
    git -C "$home/remote" config maintenance.autoDetach true &&
      git -C "$home/remote" config gc.autoDetach true
  } || fail 'could not set ordinary Git defaults'
  git -C "$home/remote" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false -c maintenance.auto=false commit -qm initial --allow-empty \
    || fail 'could not populate the refresh remote'
  cat > "$home/hold-maintenance" <<'SH'
#!/bin/sh
[ -z "${FM_TEST_SWEEP_SURVIVOR:-}" ] || trap '' TERM
case "${FM_TEST_FLEET_MODE:-}" in
  fleet-clean-scan)
    printf '%s\n' "$$" > "$FM_HOME/refresh-pid"
    exit 0
    ;;
  fleet-stubborn|fleet-orphan)
    trap ': > "$FM_HOME/refresh-term"' TERM
    printf '%s\n' "$$" > "$FM_HOME/refresh-pid"
    while :; do sleep 1; done
    ;;
esac
if [ "${FM_TEST_SWEEP_ROLLBACK:-0}" = 1 ]; then
  delay=0.2
  [ "${FM_TEST_FLEET_MODE:-}" != fleet-tight ] || delay=1.5
  trap 'sleep "$delay"; : > "$FM_HOME/refresh-rollback"; exit 0' TERM
  printf '%s\n' "$$" > "$FM_HOME/refresh-pid"
  while :; do sleep 1; done
fi
printf '%s\n' "$$" > "$FM_HOME/refresh-pid"
exec sleep 30
SH
  chmod +x "$home/hold-maintenance"
  mkdir -p "$home/projects"
  unlink "$root/bin/fm-fleet-sync.sh"
  cat > "$root/bin/fm-fleet-sync.sh" <<'SH'
#!/bin/bash
trap 'exit 0' TERM
"$FM_HOME/hold-maintenance" &
case "${FM_TEST_FLEET_MODE:-}" in
  fleet-stopped|fleet-orphan)
    for _ in $(seq 1 100); do
      [ ! -s "$FM_HOME/refresh-pid" ] || break
      sleep 0.02
    done
    [ -s "$FM_HOME/refresh-pid" ] || exit 1
    if [ "$FM_TEST_FLEET_MODE" = fleet-orphan ]; then
      exit 0
    fi
    printf '%s\n' "$$" > "$FM_HOME/stopped-fleet-pid"
    kill -STOP "$$"
    ;;
esac
wait "$!"
SH
  cat > "$root/bin/git" <<'SH'
#!/bin/bash
case "${FM_TEST_FLEET_MODE:-}:${3:-}" in
  fleet:symbolic-ref|fleet-stubborn:symbolic-ref|fleet-orphan:symbolic-ref|fleet-clean-scan:symbolic-ref|fleet-initial-scan:symbolic-ref)
    : > "$FM_HOME/secondmate-check-started"
    for _ in $(seq 1 160); do
      [ ! -e "$FM_HOME/allow-secondmate-check" ] || break
      sleep 0.05
    done
    : > "$FM_HOME/secondmate-check-finished"
    ;;
esac
exec "$FM_TEST_REAL_GIT" "$@"
SH
  printf '#!/bin/sh\nexit 0\n' > "$root/bin/gh"
  chmod +x "$root/bin/fm-fleet-sync.sh" "$root/bin/gh" "$root/bin/git"
  if command -v jq >/dev/null 2>&1; then
    cat > "$root/bin/herdr" <<'SH'
#!/bin/bash
case "$1" in
  status)
    running=false
    if read -r pid < "$FM_FAKE_HERDR_PID_FILE" 2>/dev/null && kill -0 "$pid" 2>/dev/null; then
      running=true
    fi
    printf '{"server":{"running":%s}}\n' "$running"
    ;;
  server)
    printf '%s\n' "$$" > "$FM_FAKE_HERDR_PID_FILE"
    exec sleep 30
    ;;
esac
SH
    chmod +x "$root/bin/herdr"
  fi
  cat > "$root/bin/fm-bootstrap.sh" <<'SH'
#!/bin/bash
if [ "${FM_FAKE_CLONE_REFRESH:-}" = fleet ]; then
  PATH="${0%/*}:$PATH" exec "$FM_TEST_REPO_ROOT/bin/fm-bootstrap.sh"
fi
if [ -n "${FM_FAKE_HERDR_PID_FILE:-}" ]; then
  . "$FM_TEST_REPO_ROOT/bin/fm-backend.sh"
  fm_backend_source herdr &&
    FM_HOME="$FM_HOME/secondmate" PATH="${0%/*}:$PATH" fm_backend_herdr_server_ensure sweep-fixture || exit 1
fi
if [ "${FM_BOOTSTRAP_NETWORK:-}" = only ] && [ -n "${FM_FAKE_CLONE_REFRESH:-}" ]; then
  if [ "${FM_TEST_SWEEP_ROLLBACK:-0}" = 1 ]; then
    trap 'sleep 0.2; : > "$FM_HOME/bootstrap-rollback"; exit 0' TERM
  fi
  set -m
  if [ "$FM_FAKE_CLONE_REFRESH" = group ]; then
    "$FM_HOME/hold-maintenance" &
  else
    . "${0%/*}/fm-session-lock-record-lib.sh"
    fm_session_sweep_git -C "$FM_FAKE_CLONE_REFRESH" fetch "$FM_HOME/remote" HEAD:refs/remotes/origin/main &
  fi
  wait "$!"
  exit $?
fi
if [ -n "${FM_FAKE_DAEMON:-}" ]; then
  bash -ec '
    maintenance=$(git -C "$FM_HOME/remote" config --bool --get maintenance.autoDetach)
    gc=$(git -C "$FM_HOME/remote" config --bool --get gc.autoDetach)
    printf "%s %s\n" "$maintenance" "$gc" > "$FM_HOME/daemon-git-settings"
    exec sleep 30
  ' </dev/null >/dev/null 2>&1 &
  printf '%s\n' "$!" > "$FM_HOME/daemon-pid"
fi
SH
  chmod +x "$root/bin/fm-inactive-reconcile.sh" "$root/bin/fm-home-summary-refresh.sh" "$root/bin/fm-bootstrap.sh"
  cat > "$home/owner" <<'SH'
#!/bin/bash
"$FM_ROOT_OVERRIDE/bin/fm-lock.sh" > /dev/null || exit 1
if [ -n "${FM_FAKE_CLONE_REFRESH:-}" ]; then
  "$FM_ROOT_OVERRIDE/bin/fm-startup-network.sh" run --locked 1 &
  for _ in $(seq 1 400); do
    [ ! -s "$FM_HOME/refresh-pid" ] || exit 0
    sleep 0.05
  done
  exit 1
fi
"$FM_ROOT_OVERRIDE/bin/fm-startup-network.sh" run --locked 1
SH
  chmod +x "$home/owner"
  cat > "$home/fail-scan.cjs" <<'JS'
const fs = require("node:fs");
const childProcess = require("node:child_process");
const execFileSync = childProcess.execFileSync;
const failure = process.env.FM_TEST_SWEEP_SCAN_FAILED;
const survivor = process.env.FM_TEST_SWEEP_SURVIVOR;
const fleetMode = process.env.FM_TEST_FLEET_MODE;
if (survivor) {
  const kill = process.kill.bind(process);
  process.kill = (pid, signal) => {
    const refresh = process.env.FM_HOME + "/refresh-pid";
    if (signal === "SIGKILL" && pid < 0 && fs.existsSync(refresh)
        && pid === -Number(fs.readFileSync(refresh, "utf8"))) {
      fs.appendFileSync(survivor, "SIGKILL\n");
      return true;
    }
    return kill(pid, signal);
  };
}
childProcess.execFileSync = (file, args, ...options) => {
  const home = process.env.FM_HOME;
  const cloneScanTrigger = ["fleet-clean-scan", "fleet-initial-scan", "fleet-orphan"].includes(fleetMode)
    ? "refresh-pid" : fleetMode === "fleet-stubborn" ? "refresh-term" : null;
  if (cloneScanTrigger && /\/(ps|python3)$/.test(file) && fs.existsSync(home + "/" + cloneScanTrigger)
      && !fs.existsSync(home + "/clone-scan-failed")) {
    fs.writeFileSync(home + "/clone-scan-failed", "");
    throw Object.assign(new Error("clone process scan temporarily unavailable"), { code: "EAGAIN" });
  }
  if (failure && !fs.existsSync(failure + ".resolved")
      && fs.existsSync(process.env.FM_HOME + "/refresh-pid") && /\/(ps|python3)$/.test(file)) {
    fs.appendFileSync(failure, "EAGAIN\n");
    throw Object.assign(new Error("process scan temporarily unavailable"), { code: "EAGAIN" });
  }
  return execFileSync(file, args, ...options);
};
JS

  if git help --config | grep -Fxi 'gc.recentObjectsHook' >/dev/null; then
    cases+=(maintenance)
  fi
  for deadline in "${cases[@]}"; do
    summary_sleep=0
    summary_limit=12
    budget=4
    herdr_pid_file=
    scan_failure=
    rollback=0
    if [ "$deadline" = inner ]; then
      scan_failure="$home/sweep-scan-failed"
      rollback=1
    fi
    if [ "$deadline" = outer ]; then
      summary_sleep=18
      summary_limit=1
      budget=10
      [ ! -x "$root/bin/herdr" ] || herdr_pid_file="$home/herdr-pid"
    elif [ "$deadline" = long-summary ]; then
      # Model a one-second refresh followed by seven seconds of failure cleanup.
      summary_sleep=8
      summary_limit=1
      budget=10
      [ ! -x "$root/bin/herdr" ] || herdr_pid_file="$home/herdr-pid"
    fi
    clone=group
    if [[ "$deadline" = fleet* ]]; then
      clone=fleet
      budget=12
      [ "$deadline" != fleet-tight ] || budget=3
      rollback=1
      rm -f "$home/refresh-rollback" "$home/refresh-term" "$home/secondmate-check-started" "$home/allow-secondmate-check"
      rm -f "$home/clone-scan-failed" "$home/secondmate-check-finished"
    fi
    if [ "$deadline" = maintenance ]; then
      clone="$home/clone"
      git init -q "$clone" || fail 'could not create the clone refresh fixture'
      # shellcheck disable=SC2016 # Git's hook shell expands FM_HOME at runtime.
      {
        git -C "$clone" config maintenance.strategy gc &&
          git -C "$clone" config maintenance.auto true &&
          git -C "$clone" config maintenance.autoDetach true &&
          git -C "$clone" config gc.autoDetach true &&
          git -C "$clone" config gc.autoPackLimit 1 &&
          git -C "$clone" config gc.cruftPacks true &&
          git -C "$clone" config gc.recentObjectsHook 'exec "$FM_HOME/hold-maintenance"'
      } || fail 'could not configure maintenance in the refresh fixture'
      for object in first second; do
        {
          object=$(printf '%s\n' "$object" | git -C "$clone" hash-object -w --stdin) &&
            printf '%s\n' "$object" | git -C "$clone" pack-objects .git/objects/pack/pack >/dev/null
        } || fail 'could not seed a pack for automatic maintenance'
      done
      {
        git -C "$clone" prune-packed &&
          touch -t 200001010000 "$clone"/.git/objects/pack/*.pack
      } || fail 'could not age the unreachable fixture objects'
    fi
    rm -f "$home/refresh-pid"
    began=$SECONDS
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT="$budget" FM_HOME_SUMMARY_TIMEOUT="$summary_limit" \
      FM_TEST_REPO_ROOT="$ROOT" FM_FAKE_HERDR_PID_FILE="$herdr_pid_file" \
      NODE_OPTIONS="--require=$home/fail-scan.cjs" FM_TEST_SWEEP_SCAN_FAILED="$scan_failure" \
      FM_TEST_SWEEP_ROLLBACK="$rollback" \
      FM_TEST_FLEET_MODE="$deadline" FM_TEST_REAL_GIT="$(type -P git)" \
      FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT=2 \
      FM_FAKE_SUMMARY_SLEEP="$summary_sleep" FM_FAKE_CLONE_REFRESH="$clone" \
      fm_test_run_fixture "$root/bin/fm-session-launch.sh" -- "$home/owner" \
      || fail "the $deadline timeout launch fixture failed"
    case "$deadline" in
      fleet|fleet-stubborn|fleet-orphan|fleet-clean-scan|fleet-initial-scan)
        for i in $(seq 1 120); do
          if [ -e "$home/secondmate-check-started" ] && ! process_is_running "$(cat "$home/refresh-pid")"; then
            [ "$deadline" = fleet-clean-scan ] && [ ! -e "$home/clone-scan-failed" ] || break
          fi
          sleep 0.05
        done
        assert_present "$home/secondmate-check-started" 'the secondmate check did not overlap clone refresh'
        case "$deadline" in
          fleet|fleet-initial-scan) assert_present "$home/refresh-rollback" 'the clone deadline did not cancel refresh while the secondmate check was blocked' ;;
          fleet-stubborn|fleet-orphan) assert_present "$home/refresh-term" 'the reaper did not send TERM before escalation' ;;
        esac
        ! process_is_running "$(cat "$home/refresh-pid")" \
          || fail "the $deadline refresh survived while the secondmate check was blocked"
        case "$deadline" in
          fleet-stubborn|fleet-clean-scan|fleet-initial-scan|fleet-orphan)
            assert_present "$home/clone-scan-failed" 'the clone scan did not exercise a transient failure'
            output=$(run_stage "$home" "$root" report) || fail 'could not report pending checks'
            assert_not_contains "$output" 'claim held' 'clone-only reaping published a whole-sweep hold'
            ;;
        esac
        : > "$home/allow-secondmate-check"
        ;;
    esac
    if [ "$deadline" = fleet-stopped ]; then
      for i in $(seq 1 50); do
        [ ! -s "$home/stopped-fleet-pid" ] || break
        sleep 0.02
      done
      assert_present "$home/stopped-fleet-pid" 'the clone refresh did not exercise a stopped shell'
    fi
    if [ -n "$scan_failure" ]; then
      for i in $(seq 1 150); do
        [ ! -s "$home/state/.lock.acquire/reap-error" ] || break
        sleep 0.05
      done
      [ -s "$scan_failure" ] || fail 'the deadline did not exercise a failed process scan'
      run_stage "$home" "$root" report > "$log" || fail 'could not read the pending network report'
      assert_grep 'startup cleanup unproven, claim held' "$log" 'the scanner failure was hidden while the claim was held'
      : > "$scan_failure.resolved"
    fi
    # shellcheck disable=SC2016
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
      fm_test_run_fixture "$root/bin/fm-session-launch.sh" -- bash -ec '
        "$FM_ROOT_OVERRIDE/bin/fm-lock.sh"
        refresh_pid=$(cat "$FM_HOME/refresh-pid")
        state=$(/bin/ps -p "$refresh_pid" -o stat=) || state=
        case "$state" in
          ""|Z*|X*) ;;
          *) kill "$refresh_pid"; exit 1 ;;
        esac
      ' || fail "the successor could not acquire a clean claim after the $deadline timeout"
    elapsed=$((SECONDS - began))
    if [ -n "$herdr_pid_file" ]; then
      daemon=$(cat "$herdr_pid_file") || fail 'the sweep did not start its terminal server'
      daemon_state=$(/bin/ps -p "$daemon" -o stat=) || daemon_state=
      case "$daemon_state" in
        ""|Z*|X*) fail 'the continuing sweep killed its recovered terminal server' ;;
      esac
      kill "$daemon"
    fi
    if [ "$deadline" = outer ]; then
      [ "$elapsed" -ge "$((budget + 1))" ] &&
        [ "$elapsed" -lt "$((summary_sleep + budget))" ] \
        || fail "successor acquired after ${elapsed}s, outside the aggregate deadline window"
    elif [ "$deadline" = long-summary ]; then
      [ "$elapsed" -ge "$((summary_sleep + budget - 1))" ] &&
        [ "$elapsed" -le "$((summary_sleep + budget + 5))" ] \
        || fail "successor acquired after ${elapsed}s, outside the network deadline window after summary cleanup"
    elif [[ "$deadline" != fleet* ]]; then
      [ "$elapsed" -ge "$budget" ] && [ "$elapsed" -le "$((budget + 5))" ] \
        || fail "successor acquired after ${elapsed}s, outside the $deadline network deadline window"
    fi
    run_stage "$home" "$root" wait 15 >/dev/null || fail "the $deadline timeout sweep never settled"
    if [ -n "$scan_failure" ]; then
      assert_present "$home/bootstrap-rollback" 'the inner deadline killed bootstrap before rollback'
      assert_present "$home/refresh-rollback" 'the reaper killed a late-discovered group before rollback'
      for command in report harvest; do
        output=$(run_stage "$home" "$root" "$command") || fail "could not read completed output via $command"
        assert_contains "$output" 'startup cleanup confirmed after a temporary scan failure' "$command lost the resolved scan diagnostic"
        assert_not_contains "$output" 'claim held' "$command still reported a held claim after cleanup"
        assert_not_contains "$output" 'restart the host' "$command still advised a host restart after cleanup"
      done
    fi
    if [[ "$deadline" = fleet* ]]; then
      case "$deadline" in
        fleet-stubborn|fleet-orphan|fleet-clean-scan)
          assert_present "$home/secondmate-check-finished" 'clone cleanup cut off the secondmate check'
          ;;
        *) assert_present "$home/refresh-rollback" "the $deadline cleanup cut off a refresh after TERM" ;;
      esac
      assert_equals 'done' "$(sed -n 's/^state=//p' "$home/state/.startup-network.status")" \
        'a clone-only timeout marked the whole stage incomplete'
      assert_equals 0 "$(sed -n 's/^rc=//p' "$home/state/.startup-network.status")" \
        'a clone-only timeout published an unsuccessful stage'
      [ "$deadline" = fleet-tight ] || [ "$elapsed" -lt "$budget" ] \
        || fail "the clone-refresh timeout waited for the network deadline"
      if [[ "$deadline" = fleet-orphan || "$deadline" = fleet-clean-scan ]]; then
        assert_no_grep 'bootstrap refresh timed out' "$home/state/.startup-network.report" \
          'the reaper falsely reported a clone timeout after successful shell exit'
      else
        assert_grep 'bootstrap refresh timed out (timeout=2s' "$home/state/.startup-network.report" \
          'the real bootstrap clone-refresh timeout did not fire'
      fi
    else
      assert_equals timeout "$(sed -n 's/^state=//p' "$home/state/.startup-network.status")" \
        "the sweep did not reach its $deadline timeout"
    fi
  done

  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_DAEMON=1 \
    fm_test_run_fixture "$root/bin/fm-session-launch.sh" -- "$home/owner" \
    || fail 'the second continuing launch fixture failed'
  [ "$(sed -n 's/^state=//p' "$home/state/.startup-network.status")" = 'done' ] \
    || fail "the bounded sweep did not finish: $(cat "$home/state/.startup-network.report" 2>/dev/null)"
  for i in $(seq 1 100); do
    [ ! -s "$home/daemon-git-settings" ] || break
    sleep 0.05
  done
  assert_equals 'true true' "$(cat "$home/daemon-git-settings")" 'the launched service inherited sweep-only Git settings'
  daemon=$(cat "$home/daemon-pid")
  daemon_state=$(/bin/ps -p "$daemon" -o stat=) || daemon_state=
  case "$daemon_state" in
    ""|Z*|X*) fail 'a finished continuing sweep reaped a process it started' ;;
  esac
  kill "$daemon"
  pass 'fm-startup-network: deadlines stop local refresh before releasing the claim and preserve the terminal server'

  test_startup_only_group_timeout_preserves_claim "$home" "$root" "$log"

  base_home=$home
  for failure in scanner survivor; do
    home="$base_home/$failure"
    mkdir -p "$home/state"
    cp -R "$base_home/config" "$home/config"
    ln -s "$base_home/owner" "$base_home/hold-maintenance" "$home/"
    scan_failure=
    survivor=
    attempts_file="$home/cleanup-attempts"
    case "$failure" in
      scanner) scan_failure=$attempts_file; reason='process scan: EAGAIN' ;;
      survivor) survivor=$attempts_file; reason='process groups still running' ;;
    esac
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=2 FM_HOME_SUMMARY_TIMEOUT=12 \
      NODE_OPTIONS="--require=$base_home/fail-scan.cjs" FM_TEST_SWEEP_SCAN_FAILED="$scan_failure" \
      FM_TEST_SWEEP_SURVIVOR="$survivor" FM_FAKE_CLONE_REFRESH=group \
      fm_test_run_fixture "$root/bin/fm-session-launch.sh" -- "$home/owner" \
      || fail "the $failure fixture did not start its refresh"
    for i in $(seq 1 240); do
      [ ! -s "$home/state/.lock.acquire/reap-error" ] || break
      sleep 0.05
    done
    claim_owner=$(readlink "$home/state/.lock.acquire") || fail 'the stalled cleanup lost the acquisition claim'
    if [ "$failure" = survivor ]; then
      process_is_running "$(cat "$home/refresh-pid")" || fail 'the surviving process was absent during the cleanup hold'
    fi
    [ -z "$scan_failure" ] || sleep 6
    attempts=$(wc -l < "$attempts_file") || fail 'the reaper did not attempt cleanup'
    for command in report harvest start run wait; do
      rc=0
      output=$(run_stage "$home" "$root" "$command" 2>&1) || rc=$?
      case "$command" in
        report|harvest) [ "$rc" -eq 0 ] || fail "$command failed to report the hold" ;;
        *) [ "$rc" -eq 1 ] || fail "$command did not refuse the held claim" ;;
      esac
      case "$output" in
        *$'\n'*|'') fail "$command did not report a single cleanup diagnostic: $output" ;;
      esac
      assert_contains "$output" 'startup cleanup unproven, claim held' "$command lost the cleanup state"
      assert_contains "$output" "$reason" "$command did not report the cause of the held claim"
      assert_contains "$output" 'restart the host' "$command did not name the manual recovery"
    done
    # shellcheck disable=SC2016 # The replacement shell expands its launch environment.
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" fm_test_start_fixture "$root/bin/fm-session-launch.sh" -- bash -ec '
      : > "$FM_HOME/replacement-entered"
      "$FM_ROOT_OVERRIDE/bin/fm-lock.sh"
      : > "$FM_HOME/replacement-published"
    ' || fail 'could not start a competing launch'
    contender=$FM_TEST_FIXTURE_PID
    for i in $(seq 1 100); do
      [ ! -e "$home/replacement-entered" ] || break
      sleep 0.05
    done
    [ -e "$home/replacement-entered" ] || fail 'the competing launch never entered'
    sleep 1
    assert_absent "$home/replacement-published" 'a competing launch acquired without proof of cleanup'
    assert_equals "$attempts" "$(wc -l < "$attempts_file")" 'cleanup kept retrying after the bound'
    assert_equals "$claim_owner" "$(readlink "$home/state/.lock.acquire")" 'the stalled cleanup no longer held the same claim'
    kill -TERM "$contender" 2>/dev/null || true
    if [ "$failure" = survivor ]; then
      kill -KILL "$(cat "$home/refresh-pid")" 2>/dev/null || true
    fi
    pass "fm-startup-network: stalled cleanup ($failure) stops retries and refuses replacement work"
  done
}
if command -v node >/dev/null 2>&1; then
  test_deadline_runner_accepts_cancellation_during_spawn
test_deadline_runner_allows_rollback
test_deadline_runner_allows_rollback late
  test_unavailable_startup_scanner_prevents_work
  test_continuing_sweep_cannot_outlive_its_claim
fi
