#!/usr/bin/env bash
# Behavior tests for bin/fm-herdr-lab.sh using a stateful fake Herdr client.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-herdr-lab)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
FAKE_STATE="$TMP_ROOT/herdr-state"
FAKE_LOG="$TMP_ROOT/herdr.log"
TRIPWIRES="$TMP_ROOT/tripwires"
REAL_SLEEP=$(command -v sleep)
mkdir -p "$FAKE_STATE"
printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
: > "$FAKE_LOG"

cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FM_FAKE_HERDR_LOG"
state=$FM_FAKE_HERDR_STATE
last=
for arg in "$@"; do
  previous=$last
  last=$arg
done
[ "${previous:-}" = --session ] || { echo "fake herdr: missing trailing --session" >&2; exit 90; }
session=$last
default_socket=$(cat "$state/default-socket")
lab_state=absent
[ ! -f "$state/$session" ] || lab_state=$(cat "$state/$session")

case "$1 ${2:-}" in
  "session list")
    if [ "$lab_state" = absent ] || [ "$lab_state" = deleted ]; then
      jq -nc --arg socket "$default_socket" '{sessions:[{default:true,name:"default",running:true,socket_path:$socket}]}'
    else
      running=false
      [ "$lab_state" = running ] && running=true
      jq -nc --arg socket "$default_socket" --arg name "$session" --argjson running "$running" \
        '{sessions:[{default:true,name:"default",running:true,socket_path:$socket},{default:false,name:$name,running:$running,socket_path:("/tmp/" + $name + ".sock")}]}'
    fi
    ;;
  "server --session")
    if [ "${FM_FAKE_HERDR_SERVER_DELAY:-0}" != 0 ]; then
      "$FM_FAKE_HERDR_REAL_SLEEP" "$FM_FAKE_HERDR_SERVER_DELAY"
    fi
    printf '%s\n' running > "$state/$session"
    ;;
  "status --json")
    if [ "$lab_state" = running ]; then
      printf '%s\n' '{"server":{"running":true}}'
    else
      printf '%s\n' '{"server":{"running":false}}'
    fi
    ;;
  "session stop")
    [ "$3" = "$session" ] || exit 91
    printf '%s\n' stopped > "$state/$session"
    ;;
  "session delete")
    [ "$3" = "$session" ] || exit 92
    [ "${FM_FAKE_HERDR_DELETE_FAIL:-}" != 1 ] || exit 93
    printf '%s\n' deleted > "$state/$session"
    ;;
  "terminal title")
    [ "${FM_FAKE_HERDR_TITLE_FAIL:-}" != 1 ] || exit 94
    reason=no_foreground_client
    [ ! -f "$state/$session.foreground" ] || reason=$(cat "$state/$session.foreground")
    jq -nc --arg reason "$reason" '{result:{reason:$reason,type:"client_window_title"}}'
    ;;
  *)
    printf '%s\n' '{"ok":true}'
    ;;
esac
SH
chmod +x "$FAKEBIN/herdr"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-herdr-lab.sh"

run_with_fake() {
  PATH="$FAKEBIN:$PATH" \
    FM_FAKE_HERDR_STATE="$FAKE_STATE" \
    FM_FAKE_HERDR_LOG="$FAKE_LOG" \
    FM_FAKE_HERDR_REAL_SLEEP="$REAL_SLEEP" \
    FM_FAKE_HERDR_SERVER_DELAY="${FM_FAKE_HERDR_SERVER_DELAY:-0}" \
    FM_FAKE_HERDR_FAST_POLL="${FM_FAKE_HERDR_FAST_POLL:-}" \
    FM_FAKE_HERDR_DELETE_FAIL="${FM_FAKE_HERDR_DELETE_FAIL:-}" \
    FM_FAKE_HERDR_TITLE_FAIL="${FM_FAKE_HERDR_TITLE_FAIL:-}" \
    FM_HERDR_LAB_STATE_DIR="$TRIPWIRES" \
    "$@"
}

test_refuses_unsafe_names() {
  local status=0 generated
  fm_herdr_lab_validate_name default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "literal default must be refused"
  status=0
  fm_herdr_lab_validate_name arbitrary-session >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "non-lab prefix must be refused"
  fm_herdr_lab_validate_name fm-lab-safe-123 || fail "valid lab session name was refused"
  generated=$(fm_herdr_lab_name fm-autodetect-smoke-concurrency-h3)
  fm_herdr_lab_validate_name "$generated" || fail "generated lab session name was refused"
  [ "${#generated}" -le 40 ] || fail "generated lab session name is too long for Herdr socket paths: $generated"
  pass "fm-herdr-lab: names fail closed and require the lab prefix"
}

test_provision_run_and_guarded_teardown() {
  local name='' line_count status=0 stop_line delete_line
  name="fm-lab-behavior-$$"
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "provision failed"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "provision did not start the named lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "provision did not record the fleet-state tripwire"

  run_with_fake fm_herdr_lab_cli "$name" workspace list >/dev/null || fail "safe run command failed"
  run_with_fake fm_herdr_lab_cli "$name" server >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "bare server start outside provision must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" server stop >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "server-global stop must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" session delete "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "direct session delete must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" status --session default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "caller-supplied session flag must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" status --session=default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "caller-supplied equals-form session flag must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --handoff server stop >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option shifting server stop past the guard must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --no-session session delete "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option shifting session delete past the guard must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --remote host workspace list >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option subverting session isolation must be refused"

  run_with_fake fm_herdr_lab_teardown "$name" || fail "guarded teardown failed"
  [ "$(cat "$FAKE_STATE/$name")" = deleted ] || fail "teardown did not delete the lab session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "successful teardown left its tripwire behind"

  while IFS= read -r line; do
    case "$line" in
      *"--session $name") : ;;
      *) fail "Herdr call lacks a trailing lab session: $line" ;;
    esac
  done < "$FAKE_LOG"
  line_count=$(wc -l < "$FAKE_LOG" | tr -d ' ')
  stop_line=$(grep -n "^session stop $name --json --session $name$" "$FAKE_LOG" | cut -d: -f1)
  delete_line=$(grep -n "^session delete $name --json --session $name$" "$FAKE_LOG" | cut -d: -f1)
  if [ -z "$stop_line" ] || [ -z "$delete_line" ] || [ "$line_count" -le "$delete_line" ]; then
    fail "teardown did not emit explicit stop/delete followed by the after tripwire"
  fi
  sed -n "$((stop_line - 1))p" "$FAKE_LOG" | grep -F "session list --json --session $name" >/dev/null \
    || fail "stop was not immediately preceded by a fresh refuse-default session list"
  sed -n "$((delete_line - 1))p" "$FAKE_LOG" | grep -F "session list --json --session $name" >/dev/null \
    || fail "delete was not immediately preceded by a fresh refuse-default session list"
  pass "fm-herdr-lab: provisioning, scoped calls, guarded teardown, and fleet tripwire are deterministic"
}

test_missing_tripwire_blocks_destruction() {
  local name="fm-lab-no-tripwire-$$" status=0 before after
  printf '%s\n' running > "$FAKE_STATE/$name"
  : > "$FAKE_LOG"
  before=$(wc -l < "$FAKE_LOG")
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "missing tripwire must refuse teardown"
  after=$(wc -l < "$FAKE_LOG")
  [ "$before" = "$after" ] || fail "missing tripwire reached Herdr instead of refusing before destructive calls"
  pass "fm-herdr-lab: missing tripwire refuses teardown before any Herdr call"
}

test_changed_default_trips_after_teardown() {
  local name="fm-lab-tripwire-change-$$" status=0
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "tripwire fixture provision failed"
  printf '%s\n' '/changed/default.sock' > "$FAKE_STATE/default-socket"
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "changed default fleet state must fail teardown"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed tripwire should retain evidence"
  printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
  run_with_fake fm_herdr_lab_acknowledge "$name" >/dev/null \
    || fail "the tripwire failure did not leave an acknowledgeable breach marker"
  rm -f "$TRIPWIRES/$name.fleet-state.json" "$TRIPWIRES/$name.owner"
  pass "fm-herdr-lab: changed default fleet state is a hard failure"
}

# The 2026-09-21 near miss reached nobody because the breaching script wrapped its
# teardown in `>/dev/null 2>&1 || true`. An exit status is the one signal a caller
# can throw away, so the breach must also be durable.
test_suppressed_tripwire_breach_stays_durable() {
  local name="fm-lab-tripwire-suppressed-$$" later="fm-lab-after-breach-$$" status=0 out
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "suppressed-breach fixture provision failed"
  printf '%s\n' '/changed/default.sock' > "$FAKE_STATE/default-socket"

  # Verbatim incident suppression: stderr discarded, exit status discarded.
  status=0
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || true
  expect_code 0 "$status" "the suppression fixture must observe a clean status, as the incident did"
  assert_present "$TRIPWIRES/$name.tripwire-breach" \
    "a suppressed tripwire failure left no durable breach marker"

  # A later step now cannot miss it: every lab operation refuses, including one
  # for an unrelated session, and including the name command a suite would start
  # its next lab with.
  printf '%s\n' '/home/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
  status=0
  out=$(run_with_fake fm_herdr_lab_provision "$later" 2>&1) || status=$?
  expect_code 1 "$status" "an unacknowledged breach must refuse a later provision"
  assert_contains "$out" "unacknowledged fleet-state tripwire breach" \
    "the refusal did not name the unacknowledged breach"
  assert_absent "$TRIPWIRES/$later.fleet-state.json" \
    "the refused provision still recorded a tripwire for a new lab"
  status=0
  run_with_fake fm_herdr_lab_name after-breach >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "an unacknowledged breach must refuse a new lab name"

  # The reporting command a later step wires in exits non-zero and prints the marker.
  status=0
  out=$(run_with_fake fm_herdr_lab_breaches 2>&1) || status=$?
  expect_code 1 "$status" "breaches must exit non-zero while a breach is open"
  assert_contains "$out" "$name" "breaches did not name the breached session"

  # Acknowledging is explicit, per session, and restores normal operation.
  status=0
  run_with_fake fm_herdr_lab_acknowledge "$later" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "acknowledge must refuse a session with no recorded breach"
  run_with_fake fm_herdr_lab_acknowledge "$name" >/dev/null \
    || fail "acknowledge did not retire the recorded breach"
  assert_absent "$TRIPWIRES/$name.tripwire-breach" "acknowledge left the breach marker behind"
  run_with_fake fm_herdr_lab_breaches >/dev/null \
    || fail "breaches still reported a breach after it was acknowledged"

  rm -f "$TRIPWIRES/$name.fleet-state.json" "$TRIPWIRES/$name.owner"
  pass "fm-herdr-lab: a suppressed tripwire breach survives as a durable marker that blocks later lab work"
}

# The lab-owner record is what lets bin/backends/herdr.sh recognize a lab caller,
# so its lifecycle is part of this helper's contract.
# End to end across the two files the near miss spanned: a lab provisioned by the
# EXECUTED helper - the scaffolded shape, so the caller never carries the
# sourced-shell signal - must be recognized by bin/backends/herdr.sh, which then
# refuses to resolve an unset HERDR_SESSION to the live default session.
test_provisioned_lab_is_recognized_by_the_backend() {
  local name="fm-lab-backend-context-$$" out
  : > "$FAKE_LOG"
  run_with_fake "$ROOT/bin/fm-herdr-lab.sh" provision "$name" >/dev/null \
    || fail "backend-context fixture provision failed"

  # The resolver runs in a child that sources only the adapter. Its ancestors
  # include this shell, which is the recorded lab owner.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u HERDR_SESSION -u FM_HERDR_LAB_SHELL FM_HERDR_LAB_STATE_DIR="$TRIPWIRES" \
    bash -c '. "$0/bin/fm-backend.sh" && fm_backend_source herdr; fm_backend_herdr_session || printf REFUSED' \
    "$ROOT" 2>/dev/null)
  [ "$out" = REFUSED ] \
    || fail "a lab provisioned through the helper did not stop the adapter falling back to the live default session, got '$out'"

  run_with_fake "$ROOT/bin/fm-herdr-lab.sh" teardown "$name" >/dev/null \
    || fail "backend-context fixture teardown failed"
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u HERDR_SESSION -u FM_HERDR_LAB_SHELL FM_HERDR_LAB_STATE_DIR="$TRIPWIRES" \
    bash -c '. "$0/bin/fm-backend.sh" && fm_backend_source herdr; fm_backend_herdr_session || printf REFUSED' \
    "$ROOT" 2>/dev/null)
  [ "$out" = default ] \
    || fail "the ambient default fallback did not return after the lab was torn down, got '$out'"
  pass "fm-herdr-lab: a provisioned lab makes the herdr adapter refuse the live default session"
}

test_lab_ownership_record_tracks_the_lab() {
  local name="fm-lab-ownership-$$" record
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "ownership fixture provision failed"
  record="$TRIPWIRES/$name.owner"
  assert_present "$record" "provision did not record lab ownership"
  [ "$(sed -n 's/^pid=//p' "$record" | head -n 1)" = "$$" ] \
    || fail "a sourced helper must record the sourcing shell as the lab owner"
  [ -n "$(sed -n 's/^start=//p' "$record" | head -n 1)" ] \
    || fail "the ownership record has no start-time binding, so a reused pid would match"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "ownership fixture teardown failed"
  assert_absent "$record" "a verified teardown left the lab ownership record behind"
  pass "fm-herdr-lab: lab ownership is recorded for the asking shell and released by a verified teardown"
}

test_codex_guard_cleans_up_only_its_own_lab() {
  local scenario name out status guard_helper="$FAKEBIN/guard-lab-helper" guard_log="$TMP_ROOT/guard.log"
  cat > "$FAKEBIN/codex" <<'SH'
#!/usr/bin/env bash
exit 99
SH
  cat > "$guard_helper" <<'SH'
#!/usr/bin/env bash
set -eu
case "$1" in
  name) printf '%s\n' "$FM_TEST_GUARD_SESSION" ;;
  provision)
    printf 'provision\n' >> "$FM_TEST_GUARD_LOG"
    . "$FM_TEST_REAL_LAB_HELPER"
    if [ "$FM_TEST_GUARD_SCENARIO" = partial ]; then
      FM_HERDR_LAB_OWNER_PID=$PPID
    fi
    fm_herdr_lab_prepare "$2"
    printf 'running\n' > "$FM_FAKE_HERDR_STATE/$2"
    exit 1
    ;;
  teardown)
    printf 'teardown\n' >> "$FM_TEST_GUARD_LOG"
    exec "$FM_TEST_REAL_LAB_HELPER" "$@"
    ;;
  *) exec "$FM_TEST_REAL_LAB_HELPER" "$@" ;;
esac
SH
  chmod +x "$FAKEBIN/codex" "$guard_helper"

  for scenario in running stopped collision partial; do
    name="fm-lab-codex-guard-$scenario-$$"
    if [ "$scenario" = running ] || [ "$scenario" = stopped ]; then
      run_with_fake fm_herdr_lab_prepare "$name" || fail "could not prepare the pre-existing lab fixture"
      printf '%s\n' "$scenario" > "$FAKE_STATE/$name"
    fi
    : > "$guard_log"
    status=0
    out=$(FM_CODEX_HERDR_BUSY_LIVE=1 HERDR_LAB_HELPER="$guard_helper" \
      FM_TEST_REAL_LAB_HELPER="$ROOT/bin/fm-herdr-lab.sh" FM_TEST_GUARD_LOG="$guard_log" \
      FM_TEST_GUARD_SESSION="$name" FM_TEST_GUARD_SCENARIO="$scenario" \
      run_with_fake "$ROOT/tests/fm-codex-herdr-busy-live-e2e.test.sh" 2>&1) || status=$?
    expect_code 1 "$status" "guard must fail closed for $scenario"
    case "$scenario" in
      running|stopped)
        assert_contains "$out" "generated Herdr session is already present" "guard must reject an existing session"
        [ ! -s "$guard_log" ] && [ "$(cat "$FAKE_STATE/$name")" = "$scenario" ] \
          || fail "guard modified a pre-existing $scenario lab"
        ;;
      collision)
        [ "$(cat "$guard_log")" = provision ] && [ "$(cat "$FAKE_STATE/$name")" = running ] \
          || fail "guard tried to tear down a lab claimed by another process during provisioning"
        ;;
      partial)
        [ "$(cat "$guard_log")" = $'provision\nteardown' ] && [ "$(cat "$FAKE_STATE/$name")" = deleted ] \
          || fail "guard did not clean up a lab it claimed before provisioning failed"
        assert_absent "$TRIPWIRES/$name.fleet-state.json" "owned cleanup did not verify the default-session tripwire"
        ;;
    esac
    if [ "$scenario" != partial ]; then
      run_with_fake fm_herdr_lab_teardown "$name" || fail "could not remove the simulated $scenario lab"
    fi
  done
  pass "Codex live guard refuses lab collisions and tears down only its own partially provisioned lab"
}

test_stopped_owned_lab_can_reprovision() {
  local name="fm-lab-reprovision-$$"
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "initial provision failed"
  run_with_fake fm_herdr_lab_stop "$name" || fail "guarded stop failed"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "guarded stop did not stop the lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "stop removed the lab ownership tripwire"
  run_with_fake fm_herdr_lab_provision "$name" || fail "re-provision after guarded stop failed"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "re-provision did not restart the stopped lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "re-provision removed the lab ownership tripwire"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after re-provision failed"
  pass "fm-herdr-lab: an owned stopped lab can re-provision safely"
}

test_failed_delete_retains_tripwire() {
  local name="fm-lab-delete-failure-$$" status=0
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "delete-failure fixture provision failed"
  FM_FAKE_HERDR_DELETE_FAIL=1 run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "failed delete must fail teardown"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "failed delete unexpectedly removed the lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed delete removed the ownership tripwire"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "retry after failed delete did not clean up the lab session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "successful retry left the ownership tripwire behind"
  pass "fm-herdr-lab: failed deletion retains ownership until absence is confirmed"
}

test_timed_out_provision_cancels_late_launch() {
  local name="fm-lab-late-launch-$$" status=0
  cat > "$FAKEBIN/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${FM_FAKE_HERDR_FAST_POLL:-}" = 1 ]; then
  while [ -n "${FM_FAKE_HERDR_WAIT_MARKER:-}" ] && [ ! -f "$FM_FAKE_HERDR_WAIT_MARKER" ]; do
    "$FM_FAKE_HERDR_REAL_SLEEP" 0.01
  done
  exit 0
fi
exec "$FM_FAKE_HERDR_REAL_SLEEP" "$@"
SH
  chmod +x "$FAKEBIN/sleep"
  : > "$FAKE_LOG"
  FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_SERVER_DELAY=30 \
    run_with_fake fm_herdr_lab_provision "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "timed-out provision must fail"
  assert_present "$TRIPWIRES/$name.fleet-state.json" \
    "timed-out provision must retain its tripwire until teardown"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after timed-out provision failed"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" \
    "teardown after timed-out provision did not remove its tripwire"
  "$REAL_SLEEP" 1.1
  if [ -f "$FAKE_STATE/$name" ] && [ "$(cat "$FAKE_STATE/$name")" = running ]; then
    fail "timed-out provision left a late-starting lab session after teardown"
  fi
  pass "fm-herdr-lab: timed-out provisioning cancels the launch before teardown"
}


# The pty attachment itself needs a real Herdr client, so the live guard
# tests/fm-herdr-attached-viewer-live-e2e.test.sh owns that proof. What is
# portable is who the helper will ever attach to, and who it will signal.
test_viewer_refuses_unowned_sessions() {
  local name="fm-lab-viewer-guard-$$" status=0 out
  : > "$FAKE_LOG"
  out=$(run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  expect_code 1 "$status" "a session without an ownership tripwire must not be attached to"
  assert_contains "$out" "does not own" \
    "the viewer refusal did not name the missing ownership record"
  [ ! -s "$FAKE_LOG" ] \
    || fail "the unowned-session refusal reached Herdr instead of refusing first"

  status=0
  run_with_fake fm_herdr_lab_viewer_start default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "the default session must never be attached to"
  pass "fm-herdr-lab: the viewer attaches only to a session this lab owns"
}

start_viewer_fixture() {
  local pair=$1
  (
    "$REAL_SLEEP" 20 &
    printf '%s\n' "$!" > "$pair"
    wait
  ) &
  FIXTURE_LAUNCHER_PID=$!
  while [ ! -s "$pair" ]; do
    "$REAL_SLEEP" 0.01
  done
  FIXTURE_VIEWER_PID=$(cat "$pair")
}

write_viewer_record() {
  local record=$1 launcher_pid=$2 viewer_pid=$3 launcher_start viewer_start
  launcher_start=$(fm_herdr_lab_process_start "$launcher_pid") || fail "could not identify launcher fixture process"
  viewer_start=$(fm_herdr_lab_process_start "$viewer_pid") || fail "could not identify viewer fixture process"
  printf 'launcher_pid=%s\nlauncher_start=%s\nviewer_pid=%s\nviewer_start=%s\n' \
    "$launcher_pid" "$launcher_start" "$viewer_pid" "$viewer_start" > "$record"
}

test_viewer_start_cancels_an_unrecorded_launcher() {
  local name="fm-lab-viewer-late-$$" out status=0 launcher_pid
  local started="$TMP_ROOT/viewer-launcher-started"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-late fixture provision failed"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_VIEWER_STARTED"
exec "$FM_FAKE_HERDR_REAL_SLEEP" 20
SH
  chmod +x "$FAKEBIN/python3"
  out=$(FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_WAIT_MARKER="$started" \
    FM_FAKE_VIEWER_STARTED="$started" run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  rm -f "$FAKEBIN/python3"
  expect_code 1 "$status" "an unrecorded launcher must not outlive viewer start"
  assert_present "$started" "delayed viewer launcher did not start"
  launcher_pid=$(cat "$started")
  kill -0 "$launcher_pid" 2>/dev/null && fail "timed-out viewer launcher remained alive"
  assert_contains "$out" "did not become the foreground client" "launcher timeout was unclear"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-late fixture teardown failed"
  pass "fm-herdr-lab: timed-out viewer startup cancels its exact launcher"
}

test_viewer_timeout_allows_launcher_escalation() {
  local launcher_pid started="$TMP_ROOT/viewer-grace-started"
  local terminating="$TMP_ROOT/viewer-grace-terminating" completed="$TMP_ROOT/viewer-grace-completed"
  cat > "$FAKEBIN/viewer-launcher" <<'SH'
#!/usr/bin/env bash
trap 'printf "" > "$FM_FAKE_VIEWER_TERMINATING"; "$FM_FAKE_HERDR_REAL_SLEEP" 1.2; printf "" > "$FM_FAKE_VIEWER_COMPLETED"; exit 0' TERM
printf '' > "$FM_FAKE_VIEWER_STARTED"
while :; do
  "$FM_FAKE_HERDR_REAL_SLEEP" 0.1
done
SH
  chmod +x "$FAKEBIN/viewer-launcher"
  FM_FAKE_HERDR_REAL_SLEEP="$REAL_SLEEP" FM_FAKE_VIEWER_STARTED="$started" \
    FM_FAKE_VIEWER_TERMINATING="$terminating" FM_FAKE_VIEWER_COMPLETED="$completed" \
    "$FAKEBIN/viewer-launcher" &
  launcher_pid=$!
  while [ ! -f "$started" ]; do
    "$REAL_SLEEP" 0.01
  done
  run_with_fake fm_herdr_lab_cancel_viewer_launcher "$launcher_pid"
  assert_present "$terminating" "timed-out viewer launcher did not receive TERM"
  assert_present "$completed" "viewer launcher was killed before completing child escalation"
  pass "fm-herdr-lab: startup timeout allows launcher child escalation"
}

test_viewer_start_requires_its_owned_process() {
  local name="fm-lab-viewer-ownership-$$" out status=0 marker="$TMP_ROOT/viewer-launched"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-ownership fixture provision failed"
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
: > "$FM_FAKE_VIEWER_MARKER"
exit 0
SH
  chmod +x "$FAKEBIN/python3"
  out=$(FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_VIEWER_MARKER="$marker" \
    run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  rm -f "$FAKEBIN/python3"
  expect_code 1 "$status" "a foreign foreground client must not satisfy viewer start"
  assert_present "$marker" "viewer ownership fixture did not launch"
  assert_contains "$out" "did not become the foreground client" "ownership failure did not time out clearly"
  assert_not_contains "$out" "viewer attached" "start claimed a foreign foreground client as its own"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-ownership fixture teardown failed"
  pass "fm-herdr-lab: viewer start requires an identity-matched owned process"
}

test_viewer_stop_only_signals_owned_processes() {
  local name="fm-lab-viewer-stop-$$" record status=0 holder_pid pair="$TMP_ROOT/viewer-stop-pair"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-stop fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")

  # No record: a client attached by someone else is not ours to kill.
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" \
    || fail "stopping with no recorded viewer must succeed without touching a foreign client"
  [ "$(cat "$FAKE_STATE/$name.foreground")" = cleared ] \
    || fail "an unrecorded foreground client was detached by the lab helper"

  # A recorded viewer is signalled until it exits and the session reports no
  # foreground client again.
  start_viewer_fixture "$pair"
  write_viewer_record "$record" "$FIXTURE_LAUNCHER_PID" "$FIXTURE_VIEWER_PID"
  status=0
  FM_FAKE_HERDR_FAST_POLL=1 run_with_fake fm_herdr_lab_viewer_stop "$name" \
    >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "stop must fail while the session still reports a foreground client"
  wait "$FIXTURE_LAUNCHER_PID" 2>/dev/null || true
  kill -0 "$FIXTURE_VIEWER_PID" 2>/dev/null && fail "stop left the recorded viewer process running"
  assert_present "$record" "a failed detach discarded the viewer record it still needs"

  sleep 20 &
  holder_pid=$!
  printf 'launcher_pid=%s\nlauncher_start=not-this-process\nviewer_pid=%s\nviewer_start=not-this-process\n' \
    "$holder_pid" "$holder_pid" > "$record"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "stop rejected a stale process record"
  kill -0 "$holder_pid" 2>/dev/null || fail "stop signalled a PID whose recorded identity did not match"
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "stop failed once the client had detached"
  assert_absent "$record" "a confirmed detach left the viewer record behind"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after viewer stop failed"
  pass "fm-herdr-lab: viewer stop signals only recorded processes and confirms the detach"
}

test_viewer_stop_requires_the_recorded_parent() {
  local name="fm-lab-viewer-parent-$$" record launcher_pid viewer_pid
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-parent fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  sleep 20 &
  launcher_pid=$!
  sleep 20 &
  viewer_pid=$!
  write_viewer_record "$record" "$launcher_pid" "$viewer_pid"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "parent-mismatch stop failed"
  kill -0 "$launcher_pid" 2>/dev/null || fail "stop signalled a launcher without its recorded child"
  kill -0 "$viewer_pid" 2>/dev/null || fail "stop signalled a viewer outside the recorded launcher"
  kill "$launcher_pid" "$viewer_pid" 2>/dev/null || true
  wait "$launcher_pid" 2>/dev/null || true
  wait "$viewer_pid" 2>/dev/null || true
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-parent fixture teardown failed"
  pass "fm-herdr-lab: viewer ownership requires the recorded parent"
}

test_interrupted_viewer_start_cancels_launcher() {
  local name="fm-lab-viewer-interrupt-$$" command_pid launcher_pid status=0
  local started="$TMP_ROOT/viewer-interrupt-started" attached="$TMP_ROOT/viewer-interrupt-attached"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-interrupt fixture provision failed"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_VIEWER_STARTED"
"$FM_FAKE_HERDR_REAL_SLEEP" 0.5
: > "$FM_FAKE_VIEWER_ATTACHED"
printf '%s\n' cleared > "$FM_FAKE_HERDR_STATE/$FM_FAKE_VIEWER_SESSION.foreground"
exec "$FM_FAKE_HERDR_REAL_SLEEP" 20
SH
  chmod +x "$FAKEBIN/python3"
  FM_FAKE_VIEWER_STARTED="$started" FM_FAKE_VIEWER_ATTACHED="$attached" \
    FM_FAKE_VIEWER_SESSION="$name" run_with_fake exec "$ROOT/bin/fm-herdr-lab.sh" \
    viewer start "$name" >/dev/null 2>&1 &
  command_pid=$!
  while [ ! -f "$started" ]; do
    "$REAL_SLEEP" 0.01
  done
  launcher_pid=$(cat "$started")
  kill -TERM "$command_pid"
  wait "$command_pid" || status=$?
  rm -f "$FAKEBIN/python3"
  [ "$status" -ne 0 ] || fail "interrupted viewer start unexpectedly succeeded"
  "$REAL_SLEEP" 0.6
  kill -0 "$launcher_pid" 2>/dev/null && fail "interrupted viewer start left its launcher running"
  assert_absent "$attached" "interrupted viewer start attached after its command exited"
  [ ! -f "$FAKE_STATE/$name.foreground" ] || fail "interrupted viewer start left a foreground client"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-interrupt fixture teardown failed"
  pass "fm-herdr-lab: interrupted viewer start cancels its launcher"
}

test_teardown_refuses_while_viewer_attached() {
  local name="fm-lab-viewer-teardown-$$" record status=0 pair="$TMP_ROOT/viewer-teardown-pair"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-teardown fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  start_viewer_fixture "$pair"
  write_viewer_record "$record" "$FIXTURE_LAUNCHER_PID" "$FIXTURE_VIEWER_PID"
  : > "$FAKE_LOG"
  FM_FAKE_HERDR_FAST_POLL=1 run_with_fake fm_herdr_lab_teardown "$name" \
    >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "teardown must refuse while an owned viewer is still attached"
  [ "$(cat "$FAKE_STATE/$name")" = running ] \
    || fail "the refused teardown stopped the lab session anyway"
  assert_no_grep "session delete $name" "$FAKE_LOG" \
    "the refused teardown still reached the destructive delete"

  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after the viewer detached failed"
  pass "fm-herdr-lab: teardown refuses to destroy a session an attached viewer still holds"
}

test_viewer_stop_retains_record_when_detach_is_unreadable() {
  local name="fm-lab-viewer-unreadable-$$" record status=0
  run_with_fake fm_herdr_lab_provision "$name" || fail "unreadable-detach fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  printf 'launcher_pid=99999999\nlauncher_start=stale\nviewer_pid=99999999\nviewer_start=stale\n' > "$record"
  FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_TITLE_FAIL=1 \
    run_with_fake fm_herdr_lab_viewer_stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "an unreadable detach result on a running session must fail closed"
  assert_present "$record" "an unreadable detach result discarded the ownership record"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after a confirmed detach failed"
  pass "fm-herdr-lab: unreadable detach results fail closed on running sessions"
}

test_viewer_launcher_refuses_unsafe_arguments() {
  local launcher="$ROOT/bin/fm-herdr-lab-viewer.py" status=0
  command -v python3 >/dev/null 2>&1 || { pass "fm-herdr-lab: viewer launcher argument guard (skipped, no python3)"; return; }
  python3 "$launcher" default "$TMP_ROOT/pid" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse the default session"
  status=0
  python3 "$launcher" arbitrary-session "$TMP_ROOT/pid" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse a non-lab session name"
  status=0
  python3 "$launcher" fm-lab-args relative-pidfile >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse a relative pidfile path"
  assert_absent "$TMP_ROOT/pid" "a refused launch still wrote a pid record"
  pass "fm-herdr-lab: the viewer launcher refuses unsafe sessions and pidfiles"
}

test_refuses_unsafe_names
test_provision_run_and_guarded_teardown
test_missing_tripwire_blocks_destruction
test_changed_default_trips_after_teardown
test_suppressed_tripwire_breach_stays_durable
test_lab_ownership_record_tracks_the_lab
test_codex_guard_cleans_up_only_its_own_lab
test_provisioned_lab_is_recognized_by_the_backend
test_stopped_owned_lab_can_reprovision
test_failed_delete_retains_tripwire
test_timed_out_provision_cancels_late_launch
test_viewer_refuses_unowned_sessions
test_viewer_start_cancels_an_unrecorded_launcher
test_viewer_timeout_allows_launcher_escalation
test_viewer_start_requires_its_owned_process
test_viewer_stop_only_signals_owned_processes
test_viewer_stop_requires_the_recorded_parent
test_interrupted_viewer_start_cancels_launcher
test_teardown_refuses_while_viewer_attached
test_viewer_stop_retains_record_when_detach_is_unreadable
test_viewer_launcher_refuses_unsafe_arguments
