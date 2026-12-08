#!/usr/bin/env bash
# Behavior tests for the Claude Stop-owned watcher auto-arm
# (bin/fm-claude-stop-autoarm.sh, docs/watcher-continuity.md).
#
# The hook fires as a Claude asyncRewake Stop hook. These tests run it hermetically
# as a child of a fake harness (a bash symlink named "claude") whose pid is
# written into the fixture home's state/.lock for ordinary owned-lock cases.
# Stale-owner cases instead leave a dead recorded pid for the hook to reclaim
# through the real fm-lock.sh path. Most cases stub the arm wrapper. Integration
# cases run the real watcher and arm entirely inside their fixture homes.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child, and grep needles are literal strings
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-stop-autoarm)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
export FAKE_CLAUDE

# Copy the hook and its sourced dependencies into a fixture checkout.
install_autoarm_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-session-lock-record-lib.sh" "$dir/bin/fm-session-lock-record-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh"
}

make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-autoarm-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked git worktree: the shape every crewmate/scout task worktree
# has (git-dir != git-common-dir), which must keep the hook inert.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/autoarm-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

# Run the hook as a child of the fake harness holding the fixture home's
# session lock. $1 = fixture dir. Any extra env assignments must be exported
# before invocation. Captures stdout+stderr; exit code on stdout of the caller.
run_autoarm() {
  local dir=$1 rc=0
  printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1 || rc=$?
  printf 'RC=%s\n' "$rc" >&2
  return "$rc"
}

# Arm fixture variants, installed per test as <dir>/bin/fm-watch-arm.sh.
write_arm_fixture() {
  local dir=$1 kind=$2
  case "$kind" in
    actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    clean)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    benign-live)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    reset-boundary)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
: > "$FM_HOME/state/arm-waiting"
while [ ! -e "$FM_HOME/state/arm-release" ]; do sleep 0.02; done
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    slow-actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
sleep 2
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: slow fixture\n'
exit 0
SH
      ;;
    blocking-actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
sleep 6
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    supersede-then-fail)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'epoch=999 owner_pid=1 outcome=arming updated_at=%s\nfixture-superseder-identity\n' "$(date +%s)" \
  > "$FM_HOME/state/.claude-autoarm-epoch"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    meta-vanishes)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
rm -f "$FM_HOME/state/task.meta"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: fixture\n'
exit 0
SH
      ;;
    afk-appears)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
: > "$FM_HOME/state/.afk"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    records-grace)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf '%s\n' "${FM_GUARD_GRACE:-unset}" > "$FM_HOME/state/arm-received-grace"
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    *)
      echo "unknown arm fixture: $kind" >&2
      return 2
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

epoch_outcome() {
  sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

# Run the hook in the background under the fake harness, output captured to a
# file. Sets RUN_AUTOARM_BG_PID (a direct child of the calling shell, so the
# caller can `wait` on it for the hook's exit status).
RUN_AUTOARM_BG_PID=
run_autoarm_bg() {
  local dir=$1 out=$2
  printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$dir
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

# --- registration contract ----------------------------------------------------

# --- scope and gates ----------------------------------------------------------

test_inert_in_child_worktree() {
  local base dir out status
  base="$TMP_ROOT/crew-base"
  dir="$TMP_ROOT/crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stay inert in a child task worktree"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed inside a child worktree"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch inside a child worktree"
  pass "auto-arm: inert in a linked child worktree even when in-flight"
}

test_inert_without_session_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/no-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # No state/.lock: run the hook directly (no fake harness, no lock file).
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" bash "$dir/bin/fm-claude-stop-autoarm.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must stay inert when no session holds the home lock"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed without a session lock"
  pass "auto-arm: inert with no session lock"
}

test_reclaims_stale_session_lock_before_arming() {
  local dir out status expected_owner actual_owner
  dir=$(make_primary_dir "$TMP_ROOT/stale-lock")
  : > "$dir/state/task.meta"
  printf '9999999\n' > "$dir/state/.lock"
  write_arm_fixture "$dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/expected-owner"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1); status=$?
  expect_code 2 "$status" "a dead recorded session owner must be reclaimed before the actionable rewake"
  expected_owner=$(cat "$dir/state/expected-owner")
  actual_owner=$(cat "$dir/state/.lock")
  [ "$actual_owner" = "$expected_owner" ] || fail "stale session lock was not claimed by the current harness: expected $expected_owner, got $actual_owner"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm after reclaiming the stale session lock"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "stale-lock recovery must record outcome=rewake"
  pass "auto-arm: a demonstrably dead recorded session owner is reclaimed through fm-lock.sh before arming"
}

test_inert_when_lock_held_by_other_harness() {
  local dir other out status
  dir=$(make_primary_dir "$TMP_ROOT/other-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # The trailing no-op keeps the fake harness process alive instead of allowing
  # bash to exec the final sleep into a non-harness process.
  "$FAKE_CLAUDE" -c 'sleep 60; :' &
  other=$!
  printf '%s\n' "$other" > "$dir/state/.lock"
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  expect_code 0 "$status" "hook must stay inert when another live harness holds the session lock"
  cmp -s "$dir/state/.lock" <(printf '%s\n' "$other") || fail "hook replaced another live harness owner"
  assert_absent "$dir/state/.lock.start" "competing Stop hook created another owner's start sidecar"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while another session owned the lock"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch while another session owned the lock"
  pass "auto-arm: inert without arm, rewake, or lock replacement when another live harness owns the home"
}

test_inert_when_afk() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk")
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must never arm or rewake while away mode owns triage"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while state/.afk existed"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "AFK without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "AFK without positive recovery reset the attended alarm"
  pass "auto-arm: inert while AFK owns supervision"
}

test_stale_lock_recovery_preserves_afk_and_need_gates() {
  local afk_dir idle_dir out status
  afk_dir=$(make_primary_dir "$TMP_ROOT/stale-afk")
  : > "$afk_dir/state/task.meta"
  : > "$afk_dir/state/.afk"
  printf '9999999\n' > "$afk_dir/state/.lock"
  write_arm_fixture "$afk_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-afk"}' | FM_HOME="$afk_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the AFK gate"
  cmp -s "$afk_dir/state/.lock" <(printf '9999999\n') || fail "AFK stale lock was reclaimed despite away ownership"
  assert_absent "$afk_dir/state/.lock.start" "stale AFK home gained a start sidecar"
  [ ! -e "$afk_dir/state/arm-ran" ] || fail "stale AFK home armed"

  idle_dir=$(make_primary_dir "$TMP_ROOT/stale-idle")
  printf '9999999\n' > "$idle_dir/state/.lock"
  write_arm_fixture "$idle_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-idle"}' | FM_HOME="$idle_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the supervision-need gate"
  cmp -s "$idle_dir/state/.lock" <(printf '9999999\n') || fail "idle stale lock was reclaimed without supervision need"
  assert_absent "$idle_dir/state/.lock.start" "stale IDLE home gained a start sidecar"
  [ ! -e "$idle_dir/state/arm-ran" ] || fail "stale idle home armed"
  pass "auto-arm: stale-owner recovery leaves the AFK and supervision-need gates unchanged"
}

test_resolves_outermost_claude_pid_in_nested_bgspare_chain() {
  local dir out status inner_pid lock_pid
  dir=$(make_primary_dir "$TMP_ROOT/nested-chain")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # A genuine multi-level contiguous claude-named ancestry: the hook fires
  # inside an inner fake-claude process (its recorded pid is distinct from its
  # own parent, a second, outer fake-claude process holding the session lock -
  # the bg-spare shape). Only the outer pid may own the lock; a
  # first-match-wins walk would resolve to the inner pid instead and leave the
  # hook inert. The inner process records its own pid before running the hook
  # so bash cannot tail-exec-collapse it into the outer pid, which would
  # collapse the two-hop chain this test depends on down to one hop.
  out=$(printf '%s\n' '{"session_id":"nested"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FAKE_CLAUDE" -c "
          printf \"%s\n\" \"\$\$\" > \"\$FM_HOME/state/inner-pid\"
          \"\$FM_HOME/bin/fm-claude-stop-autoarm.sh\"
        "
      ' 2>&1); status=$?
  inner_pid=$(cat "$dir/state/inner-pid" 2>/dev/null || true)
  lock_pid=$(cat "$dir/state/.lock" 2>/dev/null || true)
  [ -n "$inner_pid" ] && [ "$inner_pid" != "$lock_pid" ] \
    || fail "test setup did not produce a genuine two-hop claude chain: inner=$inner_pid lock=$lock_pid"
  expect_code 2 "$status" "a nested contiguous claude ancestry must resolve to the outer lock-owning pid and arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not resolve past the inner claude-named process to the outer lock owner"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "nested-chain arm must record outcome=rewake"
  pass "auto-arm: resolves the outermost pid of a nested contiguous claude ancestry (bg-spare chain)"
}

test_inert_when_fleet_idle() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/idle")
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must exit 0 in an idle home with no X-mode poll"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed an idle home"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "idle state without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "idle state without positive recovery reset the attended alarm"
  pass "auto-arm: inert with nothing in flight and no X-mode need"
}

# --- the armed cycle ----------------------------------------------------------

test_actionable_close_rewakes_with_reason() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/actionable")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an actionable arm close must exit 2 so Claude rewakes"
  assert_contains "$out" "firstmate watcher wake" "rewake must carry the wake banner"
  assert_contains "$out" "stale: fixture-win actionable" "rewake must carry the arm's reason line"
  assert_contains "$out" "bin/fm-wake-drain.sh" "rewake must direct the drain-first protocol"
  assert_contains "$out" "do NOT run bin/fm-watch-arm.sh" "rewake must forbid a duplicate model re-arm"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" session_pid)" = "$(cat "$dir/state/.lock")" ] \
    || fail "rewake epoch must bind the lock-owning Claude session"
  [ "$(epoch_field "$dir" recovery_generation)" = fixture-generation ] \
    || fail "rewake epoch must bind the watcher recovery generation"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "owner lock must be released after the cycle"
  [ -e "$dir/state/arm-ran" ] || fail "hook never foregrounded the arm wrapper"
  pass "auto-arm: actionable close translates to exactly one exit-2 rewake with reason"
}

test_actionable_close_with_live_successor_rewakes_once() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/actionable-live-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live successor for actionable close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"

  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  write_arm_fixture "$dir" benign-live
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?

  expect_code 2 "$status" "an actionable close must rewake when a live successor already exists"
  expect_code 0 "$status2" "a repeated non-actionable close with the live successor must stay quiet"
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "actionable close with a live successor did not emit exactly one wake banner: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^stale: fixture-win actionable')" -eq 1 ] \
    || fail "actionable close with a live successor did not surface its reason exactly once: $out"
  [ -z "$out2" ] || fail "repeated hook duplicated the delivered actionable result: $out2"
  kill -0 "$pid" 2>/dev/null || fail "actionable delivery stopped or replaced the live successor"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "the later benign close must record outcome=clean"

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: actionable close survives a healthy successor without duplicate delivery"
}

test_failed_close_rewakes_with_failure_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/failed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a typed watcher failure must rewake as an alarm"
  assert_contains "$out" "automatic supervision mechanism is broken" "failure rewake must describe the automatic mechanism failure"
  assert_contains "$out" "watcher: FAILED" "failure rewake must carry the arm's typed failure"
  assert_not_contains "$out" "bin/fm-watch-arm.sh" "failure rewake must not create a manual arm loop"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "failure must exhaust exactly two bounded arm attempts"
  pass "auto-arm: bounded failure verification emits one automatic-mechanism alarm"
}

test_failed_cycles_notify_once_and_keep_retrying() {
  local dir out1 out2 status1 status2
  dir=$(make_primary_dir "$TMP_ROOT/failed-dedup")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  expect_code 2 "$status1" "the first exhausted failure must notify"
  expect_code 2 "$status2" "a consecutive exhausted failure must force another Stop-owned retry"
  [ -n "$out1" ] || fail "the first exhausted failure did not notify"
  [ -z "$out2" ] || fail "consecutive exhausted failure repeated an operator notice: $out2"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "each cycle must retain bounded automatic retries"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "failure episode marker was not recorded"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "second failure must record failed-suppressed"
  pass "auto-arm: consecutive failures keep Stop-owned retry without repeating notice"
}

test_failure_notice_marker_write_refuses_delivery_and_retries() {
  local dir marker out1 out2 out3 status1 status2 status3 gen1 delivered
  dir=$(make_primary_dir "$TMP_ROOT/failed-marker-refusal")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  marker="$dir/state/.claude-autoarm-failure-notified"
  ln -s "$dir/state/missing/notice" "$marker"

  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  expect_code 0 "$status1" "an unrecordable failure notice must refuse delivery"
  [ -L "$marker" ] || fail "the failed marker write unexpectedly replaced its dangling symlink"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "the refused generation must leave its terminal ledger outcome"
  gen1=$(epoch_field "$dir" epoch)

  rm -f "$marker"
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  out3=$(run_autoarm "$dir" 2>/dev/null); status3=$?
  expect_code 2 "$status2" "a successor must retry and deliver after the marker path is restored"
  expect_code 2 "$status3" "a later failure must retain the Stop-owned retry"
  [ "$(epoch_field "$dir" epoch)" -gt "$gen1" ] || fail "the successor did not supersede the refused terminal entry"
  assert_present "$marker" "the successful successor did not record the failure notice"
  assert_contains "$out2" "automatic supervision mechanism is broken" "the successful successor did not deliver the failure notice"
  [ -z "$out3" ] || fail "the firing after the successful marker commit repeated the notice: $out3"
  delivered=$(printf '%s\n%s\n' "$out2" "$out3" | grep -c 'automatic supervision mechanism is broken' || true)
  [ "$delivered" -eq 1 ] || fail "the restored episode delivered $delivered failure notices instead of one"
  pass "auto-arm: marker-write refusal defers delivery until one successor commits the notice"
}

test_unverified_clean_close_exhausts_retries() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/clean")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" clean
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a non-actionable close without a healthy watcher must fail closed"
  assert_contains "$out" "automatic supervision mechanism is broken" "unverified close must report automatic failure"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "unverified close must exhaust exactly two bounded attempts"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  pass "auto-arm: unverified clean close exhausts retries and fails closed"
}

test_post_alarm_actionable_close_is_suppressed() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/post-alarm-actionable")
  : > "$dir/state/task.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable result after attended fail-open must not continue"
  [ -z "$out" ] || fail "post-alarm actionable result produced continuation output: $out"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "post-alarm actionable result cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "post-alarm actionable result cleared the attended alarm"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "post-alarm actionable result must record failed-suppressed"
  pass "auto-arm: post-alarm actionable outcomes cannot continue or reset failure state"
}

test_benign_cycle_end_with_live_watcher_is_silent() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/benign-live")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" benign-live
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for benign close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a failed-looking cycle with a live fresh watcher must be benign"
  expect_code 0 "$status2" "the next Stop-owned cycle must remain benign with the live watcher"
  [ -z "$out" ] || fail "benign live cycle produced an operator notice: $out"
  [ -z "$out2" ] || fail "next benign live cycle produced an operator notice: $out2"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "benign live cycle must record outcome=clean, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "the next Stop-owned cycle must run its own bounded arm"
  [ ! -e "$dir/state/.turnend-claude-blocks" ] || fail "benign live cycle must clear the prior block budget"
  [ ! -e "$dir/state/.claude-autoarm-failure-notified" ] || fail "benign live cycle must not leave a failure-notice marker"
  [ ! -e "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "benign live cycle must not leave an attended-alarm marker"
  pass "auto-arm: benign cycle end with a live watcher and fresh beacon stays silent across the next cycle"
}

test_positive_recovery_budget_contention_preserves_episode() {
  local dir out status pid identity holder
  dir=$(make_primary_dir "$TMP_ROOT/recovery-budget-contention")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" benign-live
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for recovery contention"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a healthy auto-arm must continue when the episode reset lock is busy"
  [ -z "$out" ] || fail "recovery contention produced an operator notice: $out"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "recovery contention must not record ordinary clean recovery"
  assert_present "$dir/state/.turnend-claude-blocks" "recovery contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "recovery contention partially cleared the failure notice"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a later healthy auto-arm must complete the episode reset"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful retry left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful retry left the failure notice"
  pass "auto-arm: budget contention preserves the episode and forces a reset retry"
}

test_owner_mutex_contention_preserves_failure_episode_reset() {
  local dir out hook_pid status watcher watcher_id holder i
  dir=$(make_primary_dir "$TMP_ROOT/reset-owner-contention")
  : > "$dir/state/task.meta"
  : > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" reset-boundary
  sleep 60 &
  watcher=$!
  watcher_id=$(watcher_identity "$dir" "$watcher") || fail "could not identify reset-contention watcher"
  record_watcher_lock "$dir" "$watcher" "$watcher_id"
  touch "$dir/state/.last-watcher-beat"
  out="$dir/state/hook.out"
  run_autoarm_bg "$dir" "$out"
  hook_pid=$RUN_AUTOARM_BG_PID
  i=0
  while [ ! -e "$dir/state/arm-waiting" ]; do
    [ "$i" -lt 50 ] || fail "healthy owner never reached the reset boundary"
    sleep 0.05
    i=$((i + 1))
  done
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$holder" > "$dir/state/.claude-autoarm.lock/pid"
  : > "$dir/state/arm-release"
  wait "$hook_pid"; status=$?
  expect_code 0 "$status" "owner-mutex contention at reset must close quietly"
  [ ! -s "$out" ] || fail "owner-mutex contention at reset produced output: $(cat "$out")"
  assert_present "$dir/state/.turnend-claude-blocks" "contended reset deleted the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "contended reset deleted the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "contended reset deleted the attended alarm"
  kill "$holder" "$watcher" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  rm -rf "$dir/state/.claude-autoarm.lock"
  pass "auto-arm: owner-mutex contention preserves successor episode state"
}

test_arms_for_x_mode_poll_need_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/x-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/x-watch.check.sh"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an X-mode relay poll need must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the X-mode poll need"
  pass "auto-arm: X-mode poll need arms the cycle even with no tasks in flight"
}

test_arms_for_registered_custom_check_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/check-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/issue-comments.check.sh"
  chmod 700 "$dir/state/issue-comments.check.sh"
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-check-register.sh" issue-comments >/dev/null \
    || fail "fm-check-register.sh could not register the custom check"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a registered custom check must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the registered custom check"
  pass "auto-arm: a registered custom check arms the cycle even with no tasks in flight"
}

test_single_flight_admits_exactly_one_owner() {
  local dir rc1 rc2 count
  dir=$(make_primary_dir "$TMP_ROOT/single-flight")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" slow-actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err1" &
    p1=$!
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err2" &
    p2=$!
    wait "$p1"; echo $? > "$FM_HOME/state/rc1"
    wait "$p2"; echo $? > "$FM_HOME/state/rc2"
  '
  rc1=$(cat "$dir/state/rc1")
  rc2=$(cat "$dir/state/rc2")
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "concurrent firings must foreground exactly one arm, saw $count"
  { [ "$rc1" = 2 ] && [ "$rc2" = 0 ]; } || { [ "$rc1" = 0 ] && [ "$rc2" = 2 ]; } \
    || fail "exactly one firing must translate the close (rc 2) and the other must no-op (rc 0), got rc1=$rc1 rc2=$rc2"
  pass "auto-arm: concurrent firings admit one owner and one rewake translation"
}

# --- abandoned single-flight claim recovery (legacy shim) ----------------------
# The 2026-08-14 lapse: one cycle armed, beat its beacon, delivered a single
# rewake, and exited, leaving its owner lock behind with a live pid. The single
# flight gate then turned every later firing into exit 0, so with two tasks in
# flight and a beacon 40 minutes cold nothing re-armed and both workers' reports
# sat unread until an operator drained the queue by hand. The lock alone is not
# enough to prove that: the ledger naming that same pid with a finished outcome,
# or a recorded pid-identity the live pid no longer matches, is what distinguishes
# an abandoned claim from one still deciding.
#
# These fixtures fabricate the LOCK-HOLDING claim shape a pre-generation build
# leaves behind, so this section pins the legacy shim: a live legacy owner
# still defers the gate, and an abandoned one is reclaimed once so the home
# re-arms - with an identity-verified live owner retired via TERM first, and
# an identityless one reclaimed without any signalling. The generation-claim
# section below pins the current contract.

# Fabricate a held owner lock: <dir> <pid> <role>. Plain-dir shape on purpose -
# the hook must reclaim whatever a crashed or blocked owner left behind.
record_autoarm_owner() {
  local dir=$1 pid=$2 role=${3:-autoarm}
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf '%s\n' "$role" > "$dir/state/.claude-autoarm.lock/role"
}

# Record the pid-identity a claim leaves inside its own lock: <dir> <pid>. The
# claim writes the identity of the process that took the lock, so passing a pid
# OTHER than the lock's own reproduces pid reuse - the recorded claimant is gone
# and an unrelated live process now answers to its number.
record_autoarm_owner_identity() {
  local dir=$1 pid=$2 identity
  identity=$(fm_test_pid_identity "$pid") || return 1
  [ -n "$identity" ] || return 1
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
}

# <dir> <epoch-seq> <owner-pid> <outcome>, aged well past any freshness window.
record_autoarm_epoch() {
  local dir=$1 seq=$2 owner=$3 outcome=$4
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n' "$seq" "$owner" "$outcome" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
}

epoch_field() {
  local dir=$1 field=$2
  sed -n "s/^.*[[:space:]]\{0,1\}$field=\([A-Za-z0-9_-]*\).*\$/\1/p" \
    "$dir/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_abandoned_owner_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "an identityless abandoned owner must be reclaimed without being signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose ledger outcome is already terminal must be reclaimed, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "abandoned claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "reclaimed ledger still names the abandoned owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: an abandoned owner claim is reclaimed so a lapsed cycle re-arms"
}

test_arming_claim_with_fresh_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # An owner foregrounds the arm for the whole watcher cycle, so an old "arming"
  # entry is still in progress while its watcher keeps beating the beacon.
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a legacy claim still arming under a fresh beacon must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an arming claim lost its owner lock"
  pass "auto-arm: a legacy owner still arming is never reclaimed while its watcher keeps beating"
}

# The other legitimate legacy arming shape: a claim that JUST started arming
# after a real lapse, so the beacon is long stale but the entry is fresh. The
# arm's bounded startup window must never be stolen out from under it.
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/fresh-arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=%s\n' "$pid" "$(date +%s)" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a freshly arming legacy claim must keep the single-flight gate closed even after a long lapse"
  [ -z "$out" ] || fail "deferring to a fresh arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a fresh arming claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a fresh arming claim lost its owner lock"
  pass "auto-arm: a fresh legacy arming claim is never reclaimed while its startup window is still open"
}

test_claim_not_named_by_the_ledger_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/unnamed-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # A fresh claimant holds the lock before it writes "arming", so until it does
  # the ledger still names the PREVIOUS owner. Requiring the two pids to match is
  # what keeps that window from being mistaken for abandonment.
  record_autoarm_epoch "$dir" 464 999 rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live claim the ledger does not name is unproven and must be left alone"
  [ -z "$out" ] || fail "deferring to an unnamed claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a claim the ledger does not name was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "an unproven claim lost its owner lock"
  pass "auto-arm: a live claim the ledger does not name is never reclaimed"
}

# The same unrecoverable lapse, reached where the ledger cannot prove it: a session
# teardown kills the claim's whole process group before it records any outcome, so
# the entry still reads "arming" while the recorded pid is later handed to an
# unrelated live process. Only the identity the claim recorded inside its own lock
# separates that from a real arm in progress, so keep the beacon fresh here: this
# case must reclaim on the identity leg alone, not the stuck-arming leg. The
# reclaim must not signal the unrelated live process that inherited the number.
test_pid_reused_arming_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-arming")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live process inheriting the number must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must be reclaimed, arming entry or not"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: a claim whose pid was reused is reclaimed even while its ledger entry still reads arming"
}

# The other ledger-blind shape: no ledger at all (a fresh or hand-cleared home)
# plus a reused pid. Without the recorded identity nothing proves abandonment, so
# every later firing exits at the lock and the home never re-arms.
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-no-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  assert_absent "$dir/state/.claude-autoarm-epoch" "this case must start with no ledger at all"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a reused-pid claim with no ledger to consult must still be reclaimed"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim with no ledger left the home unarmed"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  pass "auto-arm: a reused-pid claim is reclaimed even with no ledger entry to prove it"
}

# The negative control for the identity leg: a claim whose recorded identity still
# matches the process holding the lock is genuinely in flight, so an arm that has
# legitimately been running for hours - its watcher beating the whole time - must
# keep the single-flight gate closed.
test_identity_matched_arming_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/identity-matched-arming")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "an identity-matched claim still arming must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an identity-matched arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an identity-matched arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an identity-matched arming claim lost its owner lock"
  pass "auto-arm: an identity-matched owner still arming is never reclaimed"
}

test_terminal_check_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/terminal-check-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  # The synchronous guard takes the same lock under its own role while it decides
  # the attended fail-open. Reclaiming that would race the guard's own decision.
  record_autoarm_owner "$dir" "$pid" terminal-check
  record_autoarm_epoch "$dir" 464 "$pid" failed-suppressed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the guard's own terminal-check claim must never be reclaimed by the arm hook"
  [ -z "$out" ] || fail "deferring to a terminal-check claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a terminal-check claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a terminal-check claim lost its owner lock"
  pass "auto-arm: the guard's terminal-check claim is never reclaimed"
}

# A proven-stuck legacy owner that is still ALIVE and identity-verified is
# retired with TERM before its lock is removed, because old-build code cannot
# re-check generations and would otherwise resume and act after supersession.
test_stuck_live_legacy_owner_is_retired_and_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a proven-stuck identity-verified live legacy owner must be retired and reclaimed"
  kill -0 "$pid" 2>/dev/null && fail "the stuck legacy owner was reclaimed without being retired"
  wait "$pid" 2>/dev/null || true
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the legacy owner lock behind"
  pass "auto-arm: a stuck live legacy owner is retired via TERM and its lock reclaimed"
}

# The SIGSTOP counterfactual: a stopped legacy owner survives the bounded
# retirement wait with TERM queued, and the reclaim must proceed anyway - a
# pending TERM on the verified owner is retirement-safe because delivery
# precedes any further user code when the process continues.
test_stopped_legacy_owner_is_reclaimed_with_term_pending() {
  local dir out status pid i
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term-stopped")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  kill -STOP "$pid" 2>/dev/null || fail "could not stop the legacy owner fixture"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a stopped legacy owner with TERM queued must not block the reclaim forever"
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm past the stopped owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the stopped owner's lock behind"
  kill -CONT "$pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 40 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null && fail "the queued TERM did not retire the owner on continue"
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: a SIGSTOPped legacy owner is reclaimed with TERM pending and dies on continue"
}

# --- generation claims: optimistic single-flight and supersession --------------
# The current claim is the two-line ledger entry itself (line 1 the classic
# epoch record, line 2 the owner's MANDATORY pid-identity); no lock is held
# across arming or output. A live open claim defers every firing; a stuck,
# dead, identity-mismatched, identityless, or finished claim is superseded by
# taking the next generation; a superseded owner goes completely silent.

# Fabricate a v2 generation claim: <dir> <gen> <owner-pid> <outcome>
# <identity-pid>. The identity of <identity-pid> is recorded as line 2 (the
# claim's own pid for a matched claim, another pid to reproduce pid reuse).
record_autoarm_v2_claim() {
  local dir=$1 gen=$2 owner=$3 outcome=$4 identity_pid=$5 identity
  identity=$(fm_test_pid_identity "$identity_pid") || return 1
  [ -n "$identity" ] || return 1
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n%s\n' \
    "$gen" "$owner" "$outcome" "$identity" > "$dir/state/.claude-autoarm-epoch"
}

# A live open generation claim needs no lock to keep the gate closed: the
# ledger alone defers a concurrent firing, however old the entry, while the
# watcher keeps beating the beacon.
test_open_generation_claim_defers_without_any_lock() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-open-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_v2_claim "$dir" 464 "$pid" arming "$pid" || fail "could not record a v2 claim"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  assert_absent "$dir/state/.claude-autoarm.lock" "this case must start with no owner lock at all"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live open generation claim must keep the single-flight gate closed with no lock held"
  [ -z "$out" ] || fail "deferring to an open generation claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an open generation claim was superseded and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the open claim's ledger entry"
  pass "auto-arm: a live open generation claim defers concurrent firings with no lock held"
}

# The 2026-08-26 watcher flap in the generation model: a live, identity-matched
# owner whose ledger entry and watcher beacon are both older than grace is
# stuck, and the next firing supersedes it by taking the next generation.
test_stuck_generation_claim_is_superseded_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-stuck-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_v2_claim "$dir" 464 "$pid" arming "$pid" || fail "could not record a v2 claim"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a beacon just as stale must be superseded, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "a stuck generation claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the superseding generation must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "superseding claim did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "superseding claim left the stuck owner on the ledger"
  assert_absent "$dir/state/.claude-autoarm.lock" "the generation claim left a lock held after finishing"
  pass "auto-arm: a hung generation owner with no watcher beat is superseded so re-arming self-heals"
}

# Identity is mandatory at read time: a bare identityless one-line arming
# ledger naming an unrelated live pid is NOT an open claim - it must neither
# defer the hook nor survive as the current entry, whatever the beacon says.
test_identityless_ledger_never_defers() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-identityless-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live pid on an identityless ledger must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an identityless arming ledger must be superseded, never deferred to"
  [ -e "$dir/state/arm-ran" ] || fail "an identityless ledger left the home unarmed"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "the identityless entry was not superseded: $(epoch_field "$dir" epoch)"
  pass "auto-arm: an identityless arming ledger never defers the gate (reused-pid loophole closed)"
}

# A superseded owner must not start or attach another watcher: when its claim
# is superseded between arm attempts, the retry boundary goes silent instead
# of invoking the arm again.
test_superseded_owner_never_reinvokes_the_arm() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-arm-boundary")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" supersede-then-fail
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an owner superseded between arm attempts must exit 0 silently"
  [ -z "$out" ] || fail "a superseded owner produced output at the arm boundary: $out"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "a superseded owner re-invoked the arm, saw $count arms"
  [ "$(epoch_field "$dir" epoch)" = 999 ] || fail "a superseded owner rewrote its successor's ledger entry: $(epoch_field "$dir" epoch)"
  pass "auto-arm: a superseded owner never re-invokes the arm and leaves its successor's claim untouched"
}

# End-to-end regression for all three concurrency edge classes at once, with a
# REAL hook process hung mid-arm:
#   1. no mutex across blocking steps - while owner A is mid-arm, a concurrent
#      firing B defers promptly instead of queueing on any lock;
#   2. stuck-owner supersession - once A's claim and the beacon age past grace
#      while A is still alive arming, firing C takes the next generation and
#      translates its own close (exit 2);
#   3. no double-translation - when A's arm finally returns, A finds itself
#      superseded and goes completely silent (exit 0, no banner, no ledger
#      write), so one supersession episode produces exactly one translation.
test_superseded_owner_goes_silent_and_never_double_translates() {
  local dir a_out a_pid b_out b_status c_out c_status a_status i count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-silence")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  run_autoarm_bg "$dir" "$a_out"
  a_pid=$RUN_AUTOARM_BG_PID
  i=0
  while [ "$(epoch_outcome "$dir")" != arming ] || [ ! -e "$dir/state/arm-ran" ]; do
    [ "$i" -lt 50 ] || fail "owner A never published its arming claim"
    sleep 0.1
    i=$((i + 1))
  done
  b_out=$(run_autoarm "$dir" 2>/dev/null); b_status=$?
  expect_code 0 "$b_status" "a firing during a live open claim must defer promptly (no mutex is held across arming)"
  [ -z "$b_out" ] || fail "deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "deferring firing must not arm, saw $count arms"
  # A is still alive mid-arm; make its claim stuck-shaped.
  kill -0 "$a_pid" 2>/dev/null || fail "owner A finished before the supersession could be exercised"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  c_out=$(run_autoarm "$dir" 2>/dev/null); c_status=$?
  expect_code 2 "$c_status" "the superseding generation must translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the superseding generation must carry the rewake banner"
  wait "$a_pid"
  a_status=$?
  expect_code 0 "$a_status" "the superseded owner must exit 0 instead of double-translating"
  [ ! -s "$a_out" ] || fail "the superseded owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "the superseded owner advanced the ledger past its successor: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the superseding generation's outcome was overwritten: $(epoch_outcome "$dir")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the owner and superseder arms, saw $count"
  pass "auto-arm: a superseded owner goes silent - one supersession episode, one translation, no held mutex"
}

# A dead owner cannot defer even with a freshly updated claim and beacon.
# This is the state left by a hook-tree timeout, followed by an actual Stop.
test_dead_generation_reclaims_promptly() {
  local dir pid out status
  dir=$(make_primary_dir "$TMP_ROOT/v2-dead-fresh")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_v2_claim "$dir" 37 "$pid" arming "$pid" || fail "could not record claim"
  : > "$dir/state/.last-watcher-beat"
  kill "$pid"
  wait "$pid" 2>/dev/null || true
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "dead owner must be reclaimed at the next Stop without waiting for grace"
  [ "$(epoch_field "$dir" epoch)" = 38 ] || fail "next Stop must claim generation 38"
  assert_contains "$out" "firstmate watcher wake" "new generation must translate"
  pass "auto-arm: the next Stop supersedes a dead generation immediately despite fresh ledger and beacon"
}

# The real inbox, watcher, arm, and exact queue acknowledgement share one
# isolated home, with no task metadata, poll registration, or event source.
test_inbox_only_real_watch_and_exact_ack() {
  local dir out status id sequence generation
  dir=$(make_primary_dir "$TMP_ROOT/inbox-only-real")
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/data"
  printf '## Queued\n\n- [ ] parked-review - Parked review (repo: fixture) (kind: task) (since 2026-09-10) (hold: awaiting a decision) (hold-kind: parked)\n' > "$dir/data/backlog.md"
  cp "$ROOT/.tasks.toml" "$dir/.tasks.toml"
  out=$(FM_HOME="$dir" "$dir/bin/fm-inbox.sh" note inbox-only-real) || fail "note append failed"
  id=$(printf '%s\n' "$out" | sed -n 's/^queued //p')
  [ -n "$id" ] || fail "missing saved note id"
  out=$(FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "inbox-only home must arm a real watcher and rewake"
  assert_contains "$out" 'check: rearm-resurface' "real watcher must surface the persisted note wake"
  [ -f "$dir/state/inbox/$id.note" ] || fail "notification must not acknowledge the note"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "note wake must not be duplicated"
  FM_HOME="$dir" "$dir/bin/fm-wake-drain.sh" >"$dir/drain.out" 2>"$dir/drain.err" || fail "wake drain failed"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/drain.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain.err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "missing exact acknowledgement boundary"
  FM_HOME="$dir" "$dir/bin/fm-inbox.sh" drain --ack "$id" >/dev/null || fail "note ack failed"
  FM_HOME="$dir" "$dir/bin/fm-wake-drain.sh" --ack-through "$sequence" --recovery-generation "$generation" >/dev/null || fail "queue ack failed"
  [ ! -s "$dir/state/.wake-queue" ] || fail "handled wake remained queued"
  [ -f "$dir/state/inbox/handled/$id.note" ] || fail "exact note missing from handled inbox"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "held work alone must not start another cycle after exact acknowledgement"
  [ -z "$out" ] || fail "idle held home produced another continuation"
  [ "$(epoch_field "$dir" epoch)" = 1 ] || fail "idle held home advanced the generation"
  pass "auto-arm: real inbox-only wake handles once, exact acknowledgements retire demand, held work does not spin"
}

test_need_vanished_mid_cycle_closes_quietly() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/vanished")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" meta-vanishes
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable close after the fleet went idle must not rewake"
  [ -z "$out" ] || fail "vanished-need close produced output: $out"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "epoch must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: need vanishing mid-cycle closes without a rewake"
}

test_afk_mid_cycle_suppresses_rewake() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk-mid")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" afk-appears
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "AFK appearing mid-cycle must suppress the primary rewake"
  [ -z "$out" ] || fail "AFK-suppressed close produced output: $out"
  [ "$(epoch_outcome "$dir")" = afk ] || fail "epoch must record outcome=afk, got: $(epoch_outcome "$dir")"
  pass "auto-arm: mid-cycle AFK hands triage to the daemon with no rewake"
}

test_active_in_marked_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/secondmate")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a marked secondmate home must get the same active auto-arm as the main primary"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm in a marked secondmate home"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "secondmate epoch must record outcome=rewake"
  pass "auto-arm: active in a marked secondmate home"
}

test_long_poll_grace_reaches_arm_wrapper() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/long-poll-grace")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" records-grace
  out=$(unset FM_GUARD_GRACE; FM_POLL=900 run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an unverified close without a healthy watcher must still fail closed"
  [ -e "$dir/state/arm-received-grace" ] || fail "arm wrapper never recorded FM_GUARD_GRACE"
  [ "$(cat "$dir/state/arm-received-grace")" = 960 ] || fail "arm wrapper must see the poll-derived grace (900+60), got: $(cat "$dir/state/arm-received-grace")"
  pass "auto-arm: a long FM_POLL with FM_GUARD_GRACE unset reaches fm-watch-arm.sh with the derived grace"
}

test_fm_lock_status_still_works_with_shared_lib() {
  local out
  out=$(FM_HOME="$TMP_ROOT/lock-status-home" bash "$ROOT/bin/fm-lock.sh" status 2>&1)
  assert_contains "$out" "lock: free" "fm-lock.sh status must keep working after the session-lock lib extraction"
  pass "fm-lock: shared session-lock lib preserves the status path"
}

# Real bounded process lifetime, with a quiet arm and controlled changes to
# demand/authority while it is parked. No actual fleet processes are touched.
test_quiet_lease_renewal_gates() {
  local mode dir out status runner check_term_cleanup=0
  runner=$(
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$ROOT/bin/fm-timeout-lib.sh"
    fm_timeout_mechanism
  )
  if [[ "$runner" = timeout || "$runner" = gtimeout ]] \
    && LC_ALL=C "$runner" --version 2>/dev/null | grep -Fq '(GNU coreutils)'; then
    check_term_cleanup=1
  fi
  for mode in demand held afk superseded alarm; do
    dir=$(make_primary_dir "$TMP_ROOT/lease-$mode")
    : > "$dir/state/task.meta"
    cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_HOME/state/arm-ran"
case "${LEASE_TEST_MODE}" in
  demand)
    if [ "$LEASE_TEST_TERM_CLEANUP" = 1 ]; then
      arm_parent=$PPID
      trap '
        sleep 0.35
        parent=$(ps -o ppid= -p "$$") || exit 1
        [ "${parent//[[:space:]]/}" = "$arm_parent" ] || exit 1
        : > "$FM_HOME/state/arm-term-cleanup"
        exit 143
      ' TERM
    fi
    ;;
  held) rm "$FM_HOME/state/task.meta" ;;
  afk) touch "$FM_HOME/state/.afk" ;;
  superseded) sed -i 's/epoch=1 /epoch=2 /' "$FM_HOME/state/.claude-autoarm-epoch" ;;
  alarm) touch "$FM_HOME/state/.claude-autoarm-failure-alarmed" ;;
esac
sleep 30
SH
    chmod +x "$dir/bin/fm-watch-arm.sh"
    out=$(LEASE_TEST_MODE="$mode" LEASE_TEST_TERM_CLEANUP="$check_term_cleanup" \
      FM_CLAUDE_AUTOARM_LEASE_SECONDS=3 run_autoarm "$dir" 2>/dev/null); status=$?
    if [ "$mode" = demand ]; then
      expect_code 2 "$status" "quiet live demand needs an owned renewal"
      assert_contains "$out" 'check: claude-lease-renewal' "lease maintenance reason"
      if [ "$check_term_cleanup" = 1 ]; then
        assert_present "$dir/state/arm-term-cleanup" "GNU lease ended before the arm could finish TERM cleanup"
      fi
      grep -q '^pending:handling:' "$dir/state/.watcher-down" || fail "renewal did not publish an acknowledgeable handling episode"
      assert_grep "session_pid=$(cat "$dir/state/.lock")" "$dir/state/.claude-autoarm-epoch" \
        "renewal did not bind the current owning session"
      assert_grep "recovery_generation=$(sed 's/.*://' "$dir/state/.watcher-down")" \
        "$dir/state/.claude-autoarm-epoch" "renewal did not bind its handling generation"
      [ "$(printf '%s' "$out" | grep -c '^check: claude-lease-renewal')" = 1 ] || fail "duplicate maintenance event"
    else
      expect_code 0 "$status" "$mode must suppress lease renewal"
      [ -z "$out" ] || fail "$mode emitted lease feedback: $out"
    fi
    [ -s "$dir/state/arm-ran" ] || fail "lease fixture never parked an arm"
    ! kill -0 "$(cat "$dir/state/arm-ran")" 2>/dev/null || fail "bounded arm survived lease"
  done
  pass "auto-arm: quiet lease renews once only with demand and authority; bounded arm is reaped"
}

# The lease may retire a dead lock, but a live PID remains protected even when
# its identity no longer matches. Exercise the real lock/identity helpers.
test_quiet_lease_preserves_live_lock() {
  local mode dir out status pid identity lock_same live
  for mode in live mismatched dead; do
    dir=$(make_primary_dir "$TMP_ROOT/lease-lock-$mode")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" blocking-actionable
    sleep 60 &
    pid=$!
    identity=$(watcher_identity "$dir" "$pid") || fail "could not identify fixture holder"
    [ "$mode" != mismatched ] || identity="identity-mismatch"
    record_watcher_lock "$dir" "$pid" "$identity"
    cp -R "$dir/state/.watch.lock" "$dir/expected-lock"
    touch "$dir/state/.last-watcher-beat"
    if [ "$mode" = dead ]; then
      kill "$pid"
      wait "$pid" 2>/dev/null || true
    fi
    out=$(FM_CLAUDE_AUTOARM_LEASE_SECONDS=3 run_autoarm "$dir" 2>/dev/null); status=$?
    lock_same=0
    diff -r "$dir/expected-lock" "$dir/state/.watch.lock" >/dev/null 2>&1 && lock_same=1
    live=0
    kill -0 "$pid" 2>/dev/null && live=1
    if [ "$mode" != dead ]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      [ "$live" = 1 ] || fail "lease retirement signalled a $mode holder"
      [ "$lock_same" = 1 ] || fail "lease retirement changed a $mode holder's lock"
    else
      [ ! -e "$dir/state/.watch.lock" ] && [ ! -L "$dir/state/.watch.lock" ] || fail "lease left dead watcher lock for successor to reclaim"
    fi
    expect_code 2 "$status" "$mode lease outcome must use the owned handoff"
    if [ "$mode" = mismatched ]; then
      assert_contains "$out" 'auto-arm FAILED' "unverified live lock must fail closed"
    else
      assert_contains "$out" 'check: claude-lease-renewal' "verified lease handoff"
      grep -q '^pending:handling:' "$dir/state/.watcher-down" || fail "lease gap is not acknowledgeable"
    fi
  done
  pass "auto-arm: lease retires only dead watcher locks and preserves live or identity-mismatched live holders"
}

wait_for_liveness_fixture() {
  local pid=$1 attempts=$2 i
  for ((i=0; i<attempts; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid"
      return $?
    fi
    sleep 0.05
  done
  return 124
}

stop_liveness_fixture() {
  local pid=$1
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  if wait_for_liveness_fixture "$pid" 60 2>/dev/null; then
    return 0
  elif [ "$?" -eq 124 ]; then
    kill -KILL "$pid" 2>/dev/null || true
    wait_for_liveness_fixture "$pid" 60 2>/dev/null || true
  fi
}

test_slow_check_sweep_liveness() (
  local mode=$1 dir state id i hook_rc
  local arm_pid='' watcher_pid='' stopped=0 RUN_AUTOARM_BG_PID=''
  dir=$(make_primary_dir "$TMP_ROOT/sweep-$mode")
  state="$dir/state"
  cp -R "$ROOT/bin/." "$dir/bin/" || fail "could not install watcher scripts"
  cp "$ROOT/.tasks.toml" "$dir/.tasks.toml" || fail "could not install backlog configuration"
  # shellcheck disable=SC2030 # These exports apply only to the fixture and its children.
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" \
    FM_GUARD_GRACE=8 FM_WATCHER_STALE_GRACE=+07 FM_CHECK_INTERVAL=0 FM_CHECK_TIMEOUT=35 \
    FM_POLL=1 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=4 \
    FM_CLAUDE_AUTOARM_ATTEMPTS=1 FM_CLAUDE_AUTOARM_LEASE_SECONDS=24

  # shellcheck disable=SC2329 # The fixture invokes this through its EXIT trap.
  cleanup_sweep() {
    if [ "$stopped" -eq 1 ]; then kill -CONT "$watcher_pid" 2>/dev/null || true; fi
    touch "$state/finish"
    stop_liveness_fixture "$arm_pid"
    stop_liveness_fixture "$RUN_AUTOARM_BG_PID"
  }
  trap cleanup_sweep EXIT
  trap 'exit 1' HUP INT TERM

  # Each silent check is shorter than the grace window, but together they
  # carry the cycle past it. Hold the final actionable check for the probe.
  printf 'sleep 5\n' > "$state/a.check.sh"
  cp "$state/a.check.sh" "$state/b.check.sh" || fail "could not install silent check"
  cat > "$state/c.check.sh" <<'SH'
touch "$FM_HOME/state/ready"
until [ -f "$FM_HOME/state/finish" ]; do sleep 0.1; done
echo completed-slow-sweep
SH
  for id in a b c; do
    chmod 700 "$state/$id.check.sh"
    "$dir/bin/fm-check-register.sh" "$id" >/dev/null || fail "could not register $id"
  done
  "$dir/bin/fm-watch-arm.sh" > "$dir/outer.out" 2>&1 &
  arm_pid=$!
  for ((i=0; i<300; i++)); do
    [ ! -e "$state/ready" ] || break
    kill -0 "$arm_pid" 2>/dev/null || break
    sleep 0.1
  done
  [ -f "$state/ready" ] || fail "sweep did not reach final check: $(cat "$dir/outer.out")"
  watcher_pid=$(cat "$state/.watch.lock/pid") || fail "original watcher did not hold the lock"
  assert_grep "watcher: started pid=$watcher_pid " "$dir/outer.out" "the original arm must own the watcher"
  if [ "$mode" = stalled ]; then
    kill -STOP "$watcher_pid" || fail "could not stop the watcher during the final check"
    stopped=1
    sleep "$((FM_GUARD_GRACE + 1))"
  fi
  "$dir/bin/fm-guard.sh" --read-only > "$dir/guard.out" 2>&1
  run_autoarm_bg "$dir" "$dir/hook.out"
  if [ "$mode" = healthy ]; then
    assert_not_contains "$(cat "$dir/guard.out")" 'WATCHER DOWN' "a progressing sweep must stay fresh"
    for ((i=0; i<120; i++)); do
      grep -qsF "watcher: attached pid=$watcher_pid " "$state"/.claude-autoarm-output.* && break
      kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
      sleep 0.1
    done
    grep -qsF "watcher: attached pid=$watcher_pid " "$state"/.claude-autoarm-output.* \
      || fail "Stop hook did not attach to the original watcher: $(cat "$dir/hook.out")"
  else
    assert_grep 'WATCHER DOWN' "$dir/guard.out" "a stopped watcher must become stale"
    wait_for_liveness_fixture "$RUN_AUTOARM_BG_PID" 300
    hook_rc=$?
    [ "$hook_rc" -ne 124 ] || fail "Stop hook did not finish: $(cat "$dir/hook.out")"
    RUN_AUTOARM_BG_PID=
    expect_code 2 "$hook_rc" "the Stop hook must report the stalled watcher"
    assert_grep 'auto-arm FAILED' "$dir/hook.out" "the stalled watcher must trigger the ordinary failure"
    assert_grep 'heartbeat is stale' "$dir/hook.out" "the live lock must fail on beacon age"
    kill -CONT "$watcher_pid" || fail "stalled watcher disappeared while it still held the lock"
    stopped=0
  fi
  [ "$(cat "$state/.watch.lock/pid")" = "$watcher_pid" ] || fail "Stop hook replaced the original watcher"
  touch "$state/finish"
  wait_for_liveness_fixture "$arm_pid" 300 || fail "original watcher cycle did not succeed: $(cat "$dir/outer.out")"
  arm_pid=
  assert_grep 'completed-slow-sweep' "$dir/outer.out" "original watcher must deliver the final check"
  [ "$(wc -l < "$state/.wake-queue" | tr -d ' ')" = 1 ] || fail "final check must queue exactly one wake"
  if [ "$mode" = healthy ]; then
    wait_for_liveness_fixture "$RUN_AUTOARM_BG_PID" 300
    hook_rc=$?
    [ "$hook_rc" -ne 124 ] || fail "Stop hook did not finish: $(cat "$dir/hook.out")"
    RUN_AUTOARM_BG_PID=
    expect_code 2 "$hook_rc" "the attached Stop hook must request a handling turn"
    assert_grep 'completed-slow-sweep' "$dir/hook.out" "Stop hook must relay the original check output"
    assert_not_contains "$(cat "$dir/hook.out")" 'auto-arm FAILED' "healthy sweep must never report arm failure"
  fi
  pass "auto-arm: $mode watcher during a long check sweep preserves singleton and wake delivery"
)

# One pass over several tasks, each with a status call shorter than the grace
# window, carries the pass past that window. Every surface that walks tasks with
# those calls must keep the beacon fresh between them, while a single call that
# never returns must still age it out.
test_slow_status_pass_liveness() (
  local surface=$1 mode=$2 dir state id i hook_rc real_date wake
  local arm_pid='' watcher_pid='' RUN_AUTOARM_BG_PID=''
  real_date=$(command -v date) || fail "could not locate the real clock"
  dir=$(make_primary_dir "$TMP_ROOT/status-pass-$surface-$mode")
  state="$dir/state"
  cp -R "$ROOT/bin/." "$dir/bin/" || fail "could not install watcher scripts"
  cp "$ROOT/.tasks.toml" "$dir/.tasks.toml" || fail "could not install backlog configuration"
  mkdir -p "$dir/config" "$dir/fakebin"
  # shellcheck disable=SC2030,SC2031 # These exports apply only to the fixture and its children.
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" \
    FM_GUARD_GRACE=24 FM_WATCHER_STALE_GRACE=24 FM_CHECK_INTERVAL=999999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_HEARTBEAT=999999 FM_ARM_CONFIRM_TIMEOUT=4 \
    FM_CLAUDE_AUTOARM_ATTEMPTS=1 FM_CLAUDE_AUTOARM_LEASE_SECONDS=90 \
    FM_CREW_STATE_BIN="$dir/crew-state" FM_FAKE_STATUS=working \
    FM_STATUS_PASS_MODE="$mode" FM_STATUS_REAL_DATE="$real_date" PATH="$dir/fakebin:$PATH"

  # shellcheck disable=SC2329 # The fixture invokes this through its EXIT trap.
  cleanup_status_pass() {
    touch "$dir/finish"
    stop_liveness_fixture "$arm_pid"
    stop_liveness_fixture "$RUN_AUTOARM_BG_PID"
  }
  trap cleanup_status_pass EXIT
  trap 'exit 1' HUP INT TERM

  # The last task's call holds the pass open for the probe and then reports no
  # proof of work, so the pass ends in one actionable wake.
  cat > "$dir/crew-state" <<'SH'
#!/usr/bin/env bash
set -e
printf '%s\n' "$1" >> "$FM_HOME/calls"
if [ "$1" = e ]; then
  if [ "$FM_STATUS_PASS_MODE" = healthy ]; then
    printf '%s\n' "$(( $(date +%s) + 17 ))" > "$FM_HOME/next-probe-time"
    mv "$FM_HOME/next-probe-time" "$FM_HOME/probe-time"
  fi
  touch "$FM_HOME/ready"
  until [ -f "$FM_HOME/finish" ]; do sleep 0.1; done
  echo 'state: unknown · source: none · fixture'
else
  if [ "$1" = d ] && [ "$FM_STATUS_PASS_MODE" = healthy ]; then
    . "$FM_HOME/bin/fm-wake-lib.sh"
    previous_beat=$(fm_path_mtime "$STATE/.last-watcher-beat")
    sleep 9
    printf '%s\n' "$((previous_beat + 9))" > "$FM_HOME/probe-time"
  fi
  echo "state: $FM_FAKE_STATUS · source: run-step · fixture"
fi
SH
  cat > "$dir/fakebin/date" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = +%s ] && [ -s "$FM_HOME/probe-time" ] && [ ! -f "$FM_HOME/finish" ]; then
  exec cat "$FM_HOME/probe-time"
fi
exec "$FM_STATUS_REAL_DATE" "$@"
SH
  chmod 700 "$dir/crew-state" "$dir/fakebin/date"
  # Pane-churn proof re-reads every task once any of them lacks proof.
  if [ "$surface" = churn ]; then
    touch "$dir/config/turnend-churn-absorb"
    FM_FAKE_STATUS=unknown
  fi
  for id in a b c d e; do
    fm_write_meta "$state/$id.meta" "window=test:fm-$id" 'kind=ship'
    touch "$state/$id.turn-ended"
  done

  "$dir/bin/fm-watch-arm.sh" > "$dir/outer.out" 2>&1 &
  arm_pid=$!
  for ((i=0; i<600; i++)); do
    [ ! -e "$dir/ready" ] || break
    kill -0 "$arm_pid" 2>/dev/null || break
    sleep 0.1
  done
  [ -f "$dir/ready" ] || fail "$surface pass did not reach its final status call: $(cat "$dir/outer.out")"
  for id in a b c d; do
    assert_grep "$id" "$dir/calls" "the $surface pass must read each task's status in turn"
  done
  watcher_pid=$(cat "$state/.watch.lock/pid") || fail "original watcher did not hold the lock"
  [ "$mode" != stuck ] || sleep "$((FM_GUARD_GRACE + 1))"
  kill -0 "$watcher_pid" || fail "the watcher must stay alive throughout the status pass"
  "$dir/bin/fm-guard.sh" --read-only > "$dir/guard.out" 2>&1
  run_autoarm_bg "$dir" "$dir/hook.out"
  if [ "$mode" = healthy ]; then
    assert_not_contains "$(cat "$dir/guard.out")" 'WATCHER DOWN' "a progressing $surface pass must stay fresh"
    for ((i=0; i<120; i++)); do
      grep -qsF "watcher: attached pid=$watcher_pid " "$state"/.claude-autoarm-output.* && break
      kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
      sleep 0.1
    done
    grep -qsF "watcher: attached pid=$watcher_pid " "$state"/.claude-autoarm-output.* \
      || fail "Stop hook did not attach during a progressing $surface pass: $(cat "$dir/hook.out")"
  else
    assert_grep 'WATCHER DOWN' "$dir/guard.out" "a stuck status call must become stale"
    wait_for_liveness_fixture "$RUN_AUTOARM_BG_PID" 300
    hook_rc=$?
    [ "$hook_rc" -ne 124 ] || fail "Stop hook did not finish: $(cat "$dir/hook.out")"
    RUN_AUTOARM_BG_PID=
    expect_code 2 "$hook_rc" "the Stop hook must report the stuck status call"
    assert_grep 'auto-arm FAILED' "$dir/hook.out" "a stuck status call must trigger the ordinary failure"
    assert_grep 'heartbeat is stale' "$dir/hook.out" "the live lock must fail on beacon age"
  fi
  [ "$(cat "$state/.watch.lock/pid")" = "$watcher_pid" ] || fail "Stop hook replaced the original watcher"
  touch "$dir/finish"
  wait_for_liveness_fixture "$arm_pid" 600 || fail "original watcher cycle did not succeed: $(cat "$dir/outer.out")"
  arm_pid=
  wake=$(grep -m 1 '^signal: ' "$dir/outer.out") || fail "original watcher must deliver the signal batch"
  if [ "$mode" = healthy ]; then
    wait_for_liveness_fixture "$RUN_AUTOARM_BG_PID" 300
    hook_rc=$?
    [ "$hook_rc" -ne 124 ] || fail "Stop hook did not finish: $(cat "$dir/hook.out")"
    RUN_AUTOARM_BG_PID=
    expect_code 2 "$hook_rc" "the attached Stop hook must request a handling turn"
    grep -Fxq -- "$wake" "$dir/hook.out" \
      || fail "Stop hook did not relay the original signal batch: $(cat "$dir/hook.out")"
    assert_not_contains "$(cat "$dir/hook.out")" 'auto-arm FAILED' "a progressing $surface pass must never report arm failure"
  fi
  pass "auto-arm: $mode status calls during a long $surface pass keep beacon freshness meaning progress"
)

test_stalled_remote_observation_liveness() (
  local mode=${1:-poll} dir state corr rec i watcher_pid hook_rc ssh_pid='' transport_pid=''
  local arm_pid='' RUN_AUTOARM_BG_PID='' cleanup_signal=TERM
  if [ "$mode" != lease-no-gnu ] \
    && ! { LC_ALL=C timeout --version || true; LC_ALL=C gtimeout --version || true; } 2>/dev/null \
      | grep -F '(GNU coreutils)' >/dev/null; then
    printf 'ok - auto-arm: remote observation %s # SKIP GNU timeout unavailable\n' "$mode"
    return 0
  fi
  dir=$(make_primary_dir "$TMP_ROOT/stalled-observation-$mode")
  state="$dir/state"
  cp -R "$ROOT/bin/." "$dir/bin/" || fail "could not install watcher scripts"
  cp "$ROOT/.tasks.toml" "$dir/.tasks.toml" || fail "could not install backlog configuration"
  git -C "$dir" add bin/fm-remote-secondmate-control.sh || fail "could not track the remote observation command"
  mkdir -p "$dir/data"
  printf '%s\n' "- mate - fixture (host: remote-mac; root: $dir; home: $dir/mate; scope: fixture; projects: alpha; added 2026-08-02)" \
    > "$dir/data/secondmates.md"
  fm_write_meta "$state/mate.meta" 'kind=secondmate' 'remote_host=remote-mac'
  # shellcheck disable=SC2030,SC2031 # This fixture exports its own environment.
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" \
    FM_GUARD_GRACE=+8 FM_POLL=15 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    FM_ARM_CONFIRM_TIMEOUT=4 FM_CLAUDE_AUTOARM_ATTEMPTS=1 FM_CLAUDE_AUTOARM_LEASE_SECONDS=30
  export FM_SSH_BIN="$dir/fixture-ssh"
  if [ "$mode" = lease-no-gnu ]; then
    mkdir "$dir/no-gnu" || fail "could not create the no-GNU fixture"
    printf '%s\n' '#!/bin/sh' 'exit 127' > "$dir/no-gnu/timeout"
    chmod 700 "$dir/no-gnu/timeout" || fail "could not mask timeout"
    ln -s timeout "$dir/no-gnu/gtimeout" || fail "could not mask gtimeout"
    # shellcheck disable=SC2030,SC2031 # The PATH override and Bash timeout selection stay in this fixture's subshell and its children.
    export PATH="$dir/no-gnu:$PATH" FM_TIMEOUT_MECHANISM_OVERRIDE=bash
    export FM_FIXTURE_SSH_IGNORES_TERM=1
    cleanup_signal=KILL
  fi

  # shellcheck source=/dev/null
  . "$dir/bin/fm-pending-reply-lib.sh"
  corr=$(fm_pending_reply_create "$dir" "$state" mate observe) || fail "could not create reply expectation"
  fm_pending_reply_mark_delivered "$state" "$corr" || fail "could not record delivery"
  rec=$(fm_pending_reply_path "$state" "$corr")

  cat > "$FM_SSH_BIN" <<'SH'
#!/usr/bin/env bash
if [ "${FM_FIXTURE_CAPTURE_MODE:-}" = cleanup-checkpoint ] && [ ! -e "$FM_HOME/state/first-observation" ]; then
  : > "$FM_HOME/state/first-observation" || exit 1
  printf 'busy'
  exit 0
fi
if [ ! -e "$FM_HOME/state/observing" ]; then
  if [ "${FM_FIXTURE_SSH_IGNORES_TERM:-0}" = 1 ]; then
    trap '' TERM
  fi
  sleep 30 &
  transport_pid=$!
  if [ "${FM_FIXTURE_SSH_IGNORES_TERM:-0}" != 1 ]; then
    trap 'wait "$transport_pid" 2>/dev/null; exit 1' TERM
  fi
  printf '%s %s\n' "$$" "$transport_pid" > "$FM_HOME/state/observing"
  printf 'idle'
  wait "$transport_pid" && : > "$FM_HOME/state/observation-completed"
  exit
fi
printf 'busy'
SH
  cat > "$state/ready.check.sh" <<'SH'
touch "$FM_HOME/state/checked"
if [ -e "$FM_HOME/state/finish" ]; then echo completed-after-observation; fi
SH
  chmod 700 "$FM_SSH_BIN" "$state/ready.check.sh"
  "$dir/bin/fm-check-register.sh" ready >/dev/null || fail "could not register the check"

  # shellcheck disable=SC2329 # The fixture invokes this through its EXIT trap.
  cleanup_observation() {
    stop_liveness_fixture "$arm_pid"
    stop_liveness_fixture "$RUN_AUTOARM_BG_PID"
    if [ -n "$ssh_pid" ]; then kill "-$cleanup_signal" "$ssh_pid" 2>/dev/null || true; fi
    if [ -n "$transport_pid" ]; then kill "-$cleanup_signal" "$transport_pid" 2>/dev/null || true; fi
  }
  trap cleanup_observation EXIT
  trap 'exit 1' HUP INT TERM

  assert_capture_process_stopped() {
    local pid=$1 message=$2 process_status
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || fail "invalid capture PID: $pid"
    if process_status=$(ps -o stat= -p "$pid" 2>/dev/null); then
      case "${process_status//[[:space:]]/}" in Z*) return 0 ;; esac
    fi
    ! kill -0 "$pid" 2>/dev/null || fail "$message"
  }

  if [[ "$mode" = cleanup-* ]]; then
    cat > "$dir/capture-failure.bash" <<'SH'
if [ "$0" = "$FM_HOME/bin/fm-watch.sh" ]; then
  fixture_capture_survives() {
    [ "$FM_FIXTURE_CAPTURE_MODE" != cleanup-checkpoint ] || [ -s "$FM_HOME/state/observing" ]
  }
  kill() {
    if [ "$*" = "-0 -- -${FM_ACTIVE_CHECK_PGID:-}" ] && fixture_capture_survives; then
      return 0
    fi
    builtin kill "$@"
  }
  ps() {
    if [ "$*" = '-ax -o pgid= -o stat=' ] && fixture_capture_survives; then
      printf '%s D\n' "$FM_ACTIVE_CHECK_PGID"
    else
      command ps "$@"
    fi
  }
  awk() {
    if [ "$FM_FIXTURE_CAPTURE_MODE" = cleanup-unverified ] && [ "${1:-}" = -v ] \
      && [ "${2:-}" = "group=${FM_ACTIVE_CHECK_PGID:-}" ]; then
      : > "$FM_HOME/state/process-state-check-failed"
      return 127
    fi
    command awk "$@"
  }
fi
SH
    export FM_FIXTURE_CAPTURE_MODE="$mode" BASH_ENV="$dir/capture-failure.bash"
  fi

  if [ "$mode" = cleanup-checkpoint ]; then
    ln -s /bin/bash "$dir/codex" || fail "could not install fake Codex ancestry"
    hook_rc=0
    FM_GUARD_GRACE=120 FM_WATCHER_STALE_GRACE=120 FM_POLL=1 FM_SUPERVISION_MODEL=persistent \
      "$dir/codex" -c '
        unset CLAUDECODE CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI PI_CODING_AGENT GROK_AGENT FM_OMP_HARNESS ANTIGRAVITY_AGENT
        unset ATLASSIAN_AGENT_TYPE ROVODEV_CLI
        printf "%s\n" "$$" > "$FM_HOME/state/.lock" || exit 1
        "$FM_HOME/bin/fm-watch-checkpoint.sh" --seconds 12
        status=$?
        "$FM_HOME/bin/fm-guard.sh" > "$FM_HOME/guard.out" 2>&1
        exit "$status"
      ' > "$dir/outer.out" 2> "$dir/outer.err" || hook_rc=$?
    expect_code 124 "$hook_rc" "failed shutdown must preserve the checkpoint deadline status"
    [ "$(fm_pending_reply_get "$rec" turn_seen_busy)" = 1 ] || fail "checkpoint did not process the first observation"
    [ -s "$state/observing" ] || fail "checkpoint expired before it started the second observation"
    assert_grep 'checkpoint: no actionable wake within 12s' "$dir/outer.out" "checkpoint lost the deadline line"
    assert_grep 'watcher: active capture cleanup failed during shutdown' "$dir/outer.err" "checkpoint lost the cleanup diagnostic"
    [ -f "$state/.last-checkpoint-return" ] || fail "checkpoint did not recognize the owning Codex session"
    [ ! -s "$state/.last-checkpoint-return" ] || fail "failed cleanup recorded a clean checkpoint return"
    assert_absent "$state/.watch.lock" "checkpoint shutdown did not release its lock"
    assert_grep 'WATCHER DOWN' "$dir/guard.out" "failed cleanup hid the watcher-down warning"
    [ ! -s "$state/.wake-queue" ] || fail "checkpoint shutdown queued a wake"
    pass "checkpoint: failed cleanup preserves the deadline and watcher-down warning"
    return 0
  fi

  if [ "$mode" = cleanup-failure ] || [ "$mode" = cleanup-unverified ]; then
    touch "$state/finish" || fail "could not arrange an actionable check after observation"
    hook_rc=0
    "$dir/bin/fm-watch-checkpoint.sh" --seconds 20 \
      > "$dir/outer.out" 2>&1 || hook_rc=$?
    if [ "$mode" = cleanup-unverified ]; then
      [ -e "$state/process-state-check-failed" ] || fail "process-state check error was not exercised"
    fi
    expect_code 1 "$hook_rc" "checkpoint must fail when remote capture cleanup fails ($(cat "$dir/outer.out"))"
    assert_grep 'watcher: remote observation capture cleanup failed' "$dir/outer.out" "checkpoint must explain the capture failure"
    [ ! -s "$state/.wake-queue" ] || fail "failed cleanup must not queue an actionable wake"
    pass "checkpoint: $mode returns an error without a wake"
    return 0
  fi

  if [ "$mode" = lease ] || [ "$mode" = lease-no-gnu ]; then
    export FM_GUARD_GRACE=60 FM_CLAUDE_AUTOARM_LEASE_SECONDS=5
    run_autoarm_bg "$dir" "$dir/hook.out"
    wait_for_liveness_fixture "$RUN_AUTOARM_BG_PID" 300
    hook_rc=$?
    [ "$hook_rc" -ne 124 ] || fail "lease did not finish: $(cat "$dir/hook.out")"
    RUN_AUTOARM_BG_PID=
    read -r ssh_pid transport_pid < "$state/observing" || fail "lease ended before the watcher entered the remote observation"
    expect_code 2 "$hook_rc" "an active home must receive the lease renewal wake"
    assert_grep 'check: claude-lease-renewal' "$dir/hook.out" "expiry must use the ordinary lease handoff"
    assert_capture_process_stopped "$ssh_pid" "SSH survived the watcher's lease"
    assert_capture_process_stopped "$transport_pid" "SSH transport survived the watcher's lease"
    ssh_pid=
    transport_pid=
    [ ! -e "$state/.watch.lock" ] || fail "lease expiry left a watcher lock behind"
    [ -z "$(fm_pending_reply_get "$rec" request_turn_completed_epoch)" ] \
      || fail "a cancelled observation must not prove the mate was idle"
    pass "auto-arm: $mode expiry terminates the in-flight remote observation"
    return 0
  fi

  if [ "$mode" = stop ] || [ "$mode" = cleanup-stop ]; then
    # shellcheck disable=SC2031 # Stop mode sets its own stale grace.
    export FM_GUARD_GRACE=120 FM_WATCHER_STALE_GRACE=120
  fi
  "$dir/bin/fm-watch-arm.sh" > "$dir/outer.out" 2>&1 &
  arm_pid=$!
  if [ "$mode" = stop ] || [ "$mode" = cleanup-stop ]; then
    for ((i=0; i<160; i++)); do
      [ ! -s "$state/observing" ] || break
      kill -0 "$arm_pid" 2>/dev/null || break
      sleep 0.05
    done
    read -r ssh_pid transport_pid < "$state/observing" || fail "the watcher did not enter the remote observation"
    kill -TERM "$arm_pid" || fail "could not stop the arm"
    wait_for_liveness_fixture "$arm_pid" 300
    hook_rc=$?
    [ "$hook_rc" -ne 124 ] || fail "arm did not stop: $(cat "$dir/outer.out")"
    arm_pid=
    assert_capture_process_stopped "$ssh_pid" "SSH survived watcher stop"
    assert_capture_process_stopped "$transport_pid" "SSH transport survived watcher stop"
    [ ! -e "$state/observation-completed" ] || fail "SSH finished naturally before the watcher stopped it"
    ssh_pid=
    transport_pid=
    [ ! -e "$state/.watch.lock" ] || fail "a normally stopped watcher did not release its lock"
    if [ "$mode" = cleanup-stop ]; then
      expect_code 143 "$hook_rc" "cleanup failure must preserve the arm's TERM status"
      assert_grep 'watcher: active capture cleanup failed during shutdown' "$dir/outer.out" "arm lost the cleanup diagnostic"
    fi
    pass "auto-arm: a normally stopped watcher reaps its remote observation"
    return 0
  fi
  for ((i=0; i<160; i++)); do
    [ ! -e "$state/checked" ] || break
    kill -0 "$arm_pid" 2>/dev/null || break
    sleep 0.05
  done
  read -r ssh_pid transport_pid < "$state/observing" || fail "watcher never entered the remote observation"
  [ -e "$state/checked" ] || fail "the remote observation stalled the watcher past grace"
  assert_capture_process_stopped "$ssh_pid" "timed-out observation left the SSH wrapper running"
  assert_capture_process_stopped "$transport_pid" "timed-out observation left the transport running"
  ssh_pid=
  transport_pid=
  [ -z "$(fm_pending_reply_get "$rec" request_turn_completed_epoch)" ] \
    || fail "incomplete observation output was accepted as idle"
  watcher_pid=$(cat "$state/.watch.lock/pid") || fail "original watcher did not hold the lock"

  sleep 10
  "$dir/bin/fm-guard.sh" --read-only > "$dir/guard.out" 2>&1
  assert_not_contains "$(cat "$dir/guard.out")" 'WATCHER DOWN' "the terminal wait must stay fresh past grace"
  [ "$(fm_pending_reply_get "$rec" turn_seen_busy)" = 0 ] || fail "beacon refresh shortened the configured poll"
  run_autoarm_bg "$dir" "$dir/hook.out"
  for ((i=0; i<120; i++)); do
    grep -qsF "watcher: attached pid=$watcher_pid " "$state"/.claude-autoarm-output.* && break
    kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
    sleep 0.05
  done
  grep -qsF "watcher: attached pid=$watcher_pid " "$state"/.claude-autoarm-output.* \
    || fail "Stop hook did not attach to the original watcher: $(cat "$dir/hook.out")"
  touch "$state/finish"
  wait_for_liveness_fixture "$arm_pid" 300 || fail "original watcher cycle did not succeed: $(cat "$dir/outer.out")"
  arm_pid=
  wait_for_liveness_fixture "$RUN_AUTOARM_BG_PID" 300
  hook_rc=$?
  [ "$hook_rc" -ne 124 ] || fail "Stop hook did not finish: $(cat "$dir/hook.out")"
  RUN_AUTOARM_BG_PID=
  expect_code 2 "$hook_rc" "the attached Stop hook must request a handling turn"
  assert_grep 'completed-after-observation' "$dir/hook.out" "Stop hook must relay the original watcher's check"
  [ "$(fm_pending_reply_get "$rec" turn_seen_busy)" = 1 ] || fail "the watcher did not retry the remote observation"
  [ "$(wc -l < "$state/.wake-queue" | tr -d ' ')" = 1 ] || fail "the check must queue exactly one wake"
  pass "auto-arm: stalled remote observation and long poll preserve singleton liveness and wake delivery"
)

test_watcher_keeps_operation_budgets() (
  local dir state corr rec
  dir=$(make_primary_dir "$TMP_ROOT/operation-budgets")
  state="$dir/state"
  cp -R "$ROOT/bin/." "$dir/bin/" || fail "could not install watcher scripts"
  # shellcheck disable=SC2031 # This fixture exports its own environment.
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" \
    FM_GUARD_GRACE=12 FM_POLL=1 FM_CHECK_INTERVAL=0 FM_CHECK_TIMEOUT=15
  export FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS=10 FM_PROCEVENT_CLAIM_ROOT="$dir/claims"
  export FM_PENDING_REPLY_GRACE_SECS=0
  unset FM_SEND_REMOTE_BUDGET

  fm_write_meta "$state/mate.meta" 'kind=secondmate' 'remote_host=remote-mac'
  # shellcheck source=/dev/null
  . "$dir/bin/fm-pending-reply-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$dir/bin/fm-timeout-lib.sh"
  corr=$(fm_pending_reply_create "$dir" "$state" mate 'missing report') || fail "could not create reply expectation"
  fm_pending_reply_mark_delivered "$state" "$corr" || fail "could not record delivery"
  fm_pending_reply_mark_turn_completed "$state" "$corr" request || fail "could not record turn completion"
  fm_pending_reply_note_remote_channel_caught_up "$state" mate || fail "could not record mirror progress"
  rec=$(fm_pending_reply_path "$state" "$corr")

  cat > "$dir/bin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
case "$3" in
  observe) printf idle ;;
  send)
    sleep 8
    printf '%s\n' "$5" > "$FM_HOME/reposted"
    ;;
  *) exit 1 ;;
esac
SH
  mv "$dir/bin/fm-procevent.sh" "$dir/bin/fm-procevent-real.sh" || fail "could not wrap process-event CLI"
  cat > "$dir/bin/fm-procevent.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in
  reconcile) exec "$FM_HOME/bin/fm-procevent-real.sh" "$@" > "$FM_HOME/reconcile.out" ;;
  _start) sleep 7 ;;
esac
exec "$FM_HOME/bin/fm-procevent-real.sh" "$@"
SH
  cat > "$state/slow.check.sh" <<'SH'
sleep 7
echo check-kept-its-budget
SH
  chmod 700 "$dir/bin/fm-on.sh" "$dir/bin/fm-procevent.sh" "$state/slow.check.sh"
  fm_test_track_procevent_home "$dir" "$FM_PROCEVENT_CLAIM_ROOT"
  "$dir/bin/fm-procevent.sh" register lavish slow-start -- bash -c 'exit 1' >/dev/null \
    || fail "could not register the delayed process-event source"
  "$dir/bin/fm-check-register.sh" slow >/dev/null || fail "could not register the slow check"

  fm_run_timed 35 "$dir/bin/fm-watch.sh" > "$dir/outer.out" 2>&1 \
    || fail "watcher did not finish the cycle: $(cat "$dir/outer.out")"
  assert_grep "corr=$corr" "$dir/reposted" "the delayed repost must reach the remote transport"
  [ "$(fm_pending_reply_get "$rec" phase)" = recovery_sent ] || fail "the delayed repost was not confirmed"
  assert_grep 'started=1' "$dir/reconcile.out" "the slow launch did not confirm: $(cat "$dir/reconcile.out")"
  assert_grep 'failed=0' "$dir/reconcile.out" "the slow launch reported a failure: $(cat "$dir/reconcile.out")"
  assert_grep 'check-kept-its-budget' "$dir/outer.out" "the slow check must run within its own timeout"
  assert_not_contains "$(cat "$state/.wake-queue")" 'launch-failed' "a confirmed launch must not queue a false failure"
  pass "auto-arm: a short grace preserves repost, launch confirmation, and check budgets"
)

test_watcher_keeps_operation_budgets || exit $?
test_stalled_remote_observation_liveness cleanup-failure || exit $?
test_stalled_remote_observation_liveness cleanup-unverified || exit $?
test_stalled_remote_observation_liveness cleanup-checkpoint || exit $?
test_stalled_remote_observation_liveness cleanup-stop || exit $?
test_quiet_lease_renewal_gates
test_stalled_remote_observation_liveness lease || exit $?
test_stalled_remote_observation_liveness lease-no-gnu || exit $?
test_stalled_remote_observation_liveness stop || exit $?
test_stalled_remote_observation_liveness || exit $?
test_slow_check_sweep_liveness healthy || exit $?
test_slow_check_sweep_liveness stalled || exit $?
test_slow_status_pass_liveness signals healthy || exit $?
test_slow_status_pass_liveness signals stuck || exit $?
test_slow_status_pass_liveness churn healthy || exit $?
test_inert_in_child_worktree
test_inert_without_session_lock
test_reclaims_stale_session_lock_before_arming
test_inert_when_lock_held_by_other_harness
test_inert_when_afk
test_stale_lock_recovery_preserves_afk_and_need_gates
test_resolves_outermost_claude_pid_in_nested_bgspare_chain
test_inert_when_fleet_idle
test_actionable_close_rewakes_with_reason
test_actionable_close_with_live_successor_rewakes_once
test_failed_close_rewakes_with_failure_banner
test_failed_cycles_notify_once_and_keep_retrying
test_failure_notice_marker_write_refuses_delivery_and_retries
test_unverified_clean_close_exhausts_retries
test_post_alarm_actionable_close_is_suppressed
test_benign_cycle_end_with_live_watcher_is_silent
test_positive_recovery_budget_contention_preserves_episode
test_owner_mutex_contention_preserves_failure_episode_reset
test_arms_for_x_mode_poll_need_without_inflight
test_arms_for_registered_custom_check_without_inflight
test_single_flight_admits_exactly_one_owner
test_abandoned_owner_claim_is_reclaimed_and_rearms
test_arming_claim_with_fresh_beacon_is_never_reclaimed
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed
test_claim_not_named_by_the_ledger_is_never_reclaimed
test_pid_reused_arming_claim_is_reclaimed_and_rearms
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms
test_identity_matched_arming_claim_is_never_reclaimed
test_terminal_check_claim_is_never_reclaimed
test_stuck_live_legacy_owner_is_retired_and_reclaimed
test_stopped_legacy_owner_is_reclaimed_with_term_pending
test_open_generation_claim_defers_without_any_lock
test_stuck_generation_claim_is_superseded_and_rearms
test_identityless_ledger_never_defers
test_superseded_owner_never_reinvokes_the_arm
test_superseded_owner_goes_silent_and_never_double_translates
test_dead_generation_reclaims_promptly
test_inbox_only_real_watch_and_exact_ack
test_need_vanished_mid_cycle_closes_quietly
test_afk_mid_cycle_suppresses_rewake
test_active_in_marked_secondmate_home
test_long_poll_grace_reaches_arm_wrapper
test_fm_lock_status_still_works_with_shared_lib

test_quiet_lease_preserves_live_lock
