#!/usr/bin/env bash
# Behavior tests for per-task GOTMPDIR support (fm-gotmp).
#
# fm-spawn gives each task a private temp root with Go's build temp nested at
# gotmp/, exports GOTMPDIR into the crewmate pane, and records tasktmp= in the task's
# meta. fm-teardown reads tasktmp= and removes the whole root on cleanup.
#
# These tests exercise fm-teardown directly as a subprocess against a fake FM_HOME/FM_ROOT
# built so the real script resolves into it, with stub helper scripts.
# The isolated fm-spawn subprocess in fm-kimi-harness.test.sh covers temp-root creation,
# metadata publication, and the pane environment export.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-gotmp-tests)
SLEEPER_PID=
SLEEPER_IDENTITY=
trap 'fm_test_stop_sleeper "$SLEEPER_PID" "$SLEEPER_IDENTITY"; fm_test_cleanup' EXIT

# Build a fake FM_HOME/FM_ROOT so the real fm-teardown.sh (symlinked in) resolves
# state and helper scripts inside it. Stub the helper scripts fm-teardown calls so no
# live tmux/treehouse/fleet state is touched. A nonexistent worktree path makes both
# `if [ -d "$WT" ]` guards skip, so teardown runs straight to the cleanup + state rm.
make_fake_root() {
  local id=$1 tasktmp=$2
  local fake="$TMP_ROOT/$id"
  mkdir -p "$fake/bin/backends" "$fake/state" "$fake/data"
  # Symlink the REAL teardown so the test exercises actual code, not a copy.
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  # fm-backend.sh is real, while its adapter is stubbed so this temp-cleanup
  # test cannot depend on or mutate a host tmux server.
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-cursor-lib.sh" "$fake/bin/fm-cursor-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  # fm-lock-lib.sh: teardown sources it for the shared lock-staleness proof.
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # fm-lease-lib.sh: teardown sources it for the supervision lease guard.
  ln -s "$ROOT/bin/fm-lease-lib.sh" "$fake/bin/fm-lease-lib.sh"
  # Lifecycle serialization, status presentation retirement, and shared adapter
  # ownership are sourced by teardown.
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  ln -s "$ROOT/bin/fm-timeout-lib.sh" "$fake/bin/fm-timeout-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-session-lock-record-lib.sh" "$fake/bin/fm-session-lock-record-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh it sources): teardown sources
  # it for the relay-activation gate on the promised-public-reply check. Neither
  # does anything in this fixture, which has no .env, but both are real siblings
  # teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  # Receiver-wake retirement sources the pending-reply library, which in turn
  # requires the marker helper even for this ordinary-task teardown fixture.
  ln -s "$ROOT/bin/fm-pending-reply-lib.sh" "$fake/bin/fm-pending-reply-lib.sh"
  ln -s "$ROOT/bin/fm-marker-lib.sh" "$fake/bin/fm-marker-lib.sh"
  ln -s "$ROOT/bin/fm-workset-lib.sh" "$fake/bin/fm-workset-lib.sh"
  ln -s "$ROOT/bin/fm-operational-input.sh" "$fake/bin/fm-operational-input.sh"
  # Ordinary teardown reports any final ledger outcome before removing records.
  ln -s "$ROOT/bin/fm-inactive-reconcile.sh" "$fake/bin/fm-inactive-reconcile.sh"
  ln -s "$ROOT/bin/fm-parent-channel-lib.sh" "$fake/bin/fm-parent-channel-lib.sh"
  # fm-repository-policy-lib.sh: teardown sources it at the top level for the
  # origin-repository identity that pins gh/gh-axi PR lookups to this project.
  ln -s "$ROOT/bin/fm-repository-policy-lib.sh" "$fake/bin/fm-repository-policy-lib.sh"
  # fm-guard.sh: stub (teardown calls it with `|| true`).
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  # fm-fleet-sync.sh: stub (called for non-scout/non-local-only teardowns).
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  # fm-tasks-axi-lib.sh: stub (teardown sources it). Report no backend so the
  # fused backlog close is skipped and the follow-up echo takes the plain-message
  # path; there is no tasks-axi and no backlog in this fixture.
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.4
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  ln -s "$ROOT/bin/fm-backlog-transition-lib.sh" "$fake/bin/fm-backlog-transition-lib.sh"
  # Meta with a nonexistent worktree so the dirty/treehouse blocks skip.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-worktree-$id
project=$TMP_ROOT/nonexistent-project-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$tasktmp
META
  printf '%s' "$fake"
}

# --- fm-teardown side (real subprocess) ---

test_teardown_removes_tasktmp_dir() {
  local id=td-rm-z2 legacy
  if [ "${1:-}" = legacy-loop ]; then
    legacy=$(mktemp -d /tmp/fm-legacy-loop-XXXXXX) || fail "could not allocate legacy loop fixture"
    FM_TEST_CLEANUP_DIRS+=("$legacy")
    if ! rmdir "$legacy" || ! ln -s "$legacy" "$legacy"; then
      fail "could not create the legacy symlink loop"
    fi
    id=${legacy#/tmp/fm-}
  fi
  local task_tmp="$TMP_ROOT/fm-$id"
  mkdir -p "$task_tmp/gotmp"
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  # Sanity: dir + contents exist before teardown.
  [ -d "$task_tmp/gotmp" ] || fail "precondition: gotmp missing before teardown"
  # Run the REAL teardown against the fake root.
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero with a valid tasktmp"
  [ ! -e "$task_tmp" ] \
    || fail "teardown did not remove the tasktmp dir ($task_tmp still exists)"
  pass "fm-teardown removes the private tasktmp (${1:-ordinary})"
}

test_teardown_handles_tasktmp_parent_loop() {
  local phase=$1 id parent task_tmp fake rc=0
  id="td-parent-loop-$phase"
  parent="$TMP_ROOT/$id-parent"
  task_tmp="$parent/private"
  mkdir -p "$task_tmp"
  printf 'build output\n' > "$task_tmp/artifact"
  fake=$(make_fake_root "$id" "$task_tmp")
  cp "$fake/state/$id.meta" "$fake/meta.before"
  if [ "$phase" = initial ]; then
    if ! mv "$parent" "$parent-saved" || ! ln -s "$parent" "$parent"; then
      fail "could not create the parent loop"
    fi
  else
    cat > "$fake/bin/fm-remote-job-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
mv "$LOOP_PARENT" "$LOOP_PARENT-saved" && ln -s "$LOOP_PARENT" "$LOOP_PARENT"
SH
    chmod +x "$fake/bin/fm-remote-job-reap-orphans.sh"
  fi
  FM_HOME="$fake" LOOP_PARENT="$parent" bash "$fake/bin/fm-teardown.sh" "$id" > "$fake/teardown.log" 2>&1 || rc=$?
  [ "$(readlink "$parent")" = "$parent" ] || fail "the fixture did not create a parent loop"
  assert_present "$parent-saved/private/artifact" "teardown removed the original scratch"
  if [ "$phase" = initial ]; then
    expect_code 0 "$rc" "teardown should skip an initial parent loop: $(cat "$fake/teardown.log")"
    assert_absent "$fake/state/$id.meta" "teardown did not retire the task after skipping the loop"
  else
    expect_code 1 "$rc" "teardown should refuse a loop after capture: $(cat "$fake/teardown.log")"
    cmp -s "$fake/meta.before" "$fake/state/$id.meta" || fail "teardown changed or retired the task record"
  fi
  pass "fm-teardown handles a recorded temp parent loop ($phase)"
}

test_generated_tasktmp_accepts_system_tmp_alias() (
  local target="$TMP_ROOT/system-target" alias="$TMP_ROOT/system-tmp" leaf=fm-td-short+Ab12Cd
  mkdir -p "$target/$leaf" "$target/nested/$leaf"
  ln -s "$target" "$alias"
  # shellcheck source=bin/fm-backend.sh
  . "$ROOT/bin/fm-backend.sh"
  test() {
    if [[ "$1" == /tmp && "$2" == -ef ]]; then
      builtin test "$alias" -ef "$3"
    else
      builtin test "$@"
    fi
  }
  fm_task_tmp_has_canonical_spelling "/tmp/$leaf" "$target/$leaf" td-short \
    || fail "the generated spelling did not qualify through a system temp alias"
  if fm_task_tmp_has_canonical_spelling "/tmp/$leaf/" "$target/$leaf" td-short ||
     fm_task_tmp_has_canonical_spelling "$alias/$leaf" "$target/$leaf" td-short ||
     fm_task_tmp_has_canonical_spelling "/tmp/$leaf" "$target/nested/$leaf" td-short; then
    fail "a noncanonical spelling outside the generated system temp children qualified"
  fi
  pass "the exact generated spelling qualifies through a system temp alias"
)

test_teardown_checks_but_preserves_noncanonical_tasktmp() {
  local variant=$1 fixture_id task_tmp recorded_path fake resolution
  fixture_id="td-sp-$variant"
  task_tmp="$TMP_ROOT/fm-$fixture_id+private"
  mkdir -p "$task_tmp/gotmp"
  printf 'leftover\n' > "$task_tmp/gotmp/build-artifact"
  case "$variant" in
    doubled-slash) recorded_path="/${task_tmp//\//\/\/}" ;;
    trailing-slash) recorded_path="$task_tmp/" ;;
    trailing-dot) recorded_path="$task_tmp/." ;;
    dotdot-segment) recorded_path="$task_tmp/../${task_tmp##*/}" ;;
    linked-parent)
      ln -s "$TMP_ROOT" "$TMP_ROOT/root-link-$fixture_id"
      recorded_path="$TMP_ROOT/root-link-$fixture_id/${task_tmp##*/}"
      ;;
  esac
  [ "$recorded_path" -ef "$task_tmp" ] || fail "precondition: $recorded_path does not name $task_tmp"
  resolution=$(
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    fm_task_tmp_private_root "$recorded_path" "$fixture_id"
  ) || fail "ownership check rejected the $variant spelling"
  [ "${resolution#*$'\n'}" = "$task_tmp" ] || fail "ownership check returned the wrong physical root"
  fake=$(make_fake_root "$fixture_id" "$recorded_path")
  printf '#!/bin/sh\nexit 1\n' > "$fake/bin/lsof"
  chmod +x "$fake/bin/lsof"
  FM_HOME="$fake" PATH="$fake/bin:$PATH" bash "$fake/bin/fm-teardown.sh" "$fixture_id" > "$fake/teardown.log" 2>&1 \
    || fail "$variant teardown failed: $(cat "$fake/teardown.log")"
  assert_present "$task_tmp/gotmp/build-artifact" "teardown removed a root recorded with the $variant spelling"
  assert_absent "$fake/state/$fixture_id.meta" "teardown did not retire the task"
  pass "ownership checks recognise the $variant spelling and teardown preserves its files"
}

test_teardown_leaves_sleeper_under_trailing_slash_tasktmp() {
  local id=td-reap-trailing task_tmp="$TMP_ROOT/reap-trailing" fake
  mkdir -p "$task_tmp"
  fake=$(make_fake_root "$id" "$task_tmp/")
  ( cd "$task_tmp" && exec sleep 300 ) &
  SLEEPER_PID=$!
  SLEEPER_IDENTITY=$(fm_test_cwd_sleeper_identity "$SLEEPER_PID") || fail "fixture sleeper did not start"
  cat > "$fake/bin/lsof" <<'SH'
#!/usr/bin/env bash
if kill -0 "$FIXTURE_PID" 2>/dev/null; then
  printf 'p%s\nfcwd\nn%s\n' "$FIXTURE_PID" "$FIXTURE_CWD"
fi
SH
  chmod +x "$fake/bin/lsof"
  FM_HOME="$fake" PATH="$fake/bin:$PATH" FIXTURE_PID="$SLEEPER_PID" FIXTURE_CWD="$task_tmp" \
    bash "$fake/bin/fm-teardown.sh" "$id" > "$fake/teardown.log" 2>&1 \
    || fail "trailing-slash teardown failed: $(cat "$fake/teardown.log")"
  fm_test_owner_is_alive "$SLEEPER_PID" "$SLEEPER_IDENTITY" || fail "teardown signalled the fixture sleeper"
  fm_test_stop_sleeper "$SLEEPER_PID" "$SLEEPER_IDENTITY"
  SLEEPER_PID=
  SLEEPER_IDENTITY=
  pass "fm-teardown leaves a detached process under a trailing-slash record running"
}

test_teardown_preserves_initially_noncanonical_tasktmp() {
  local id=td-parent-move original="$TMP_ROOT/original-parent" alias="$TMP_ROOT/parent-alias" fake
  mkdir -p "$original/task"
  printf 'original scratch\n' > "$original/task/keep"
  ln -s "$original" "$alias"
  [ "$alias/task" -ef "$original/task" ] || fail "the recorded path must initially use a parent alias"
  fake=$(make_fake_root "$id" "$alias/task")
  cat > "$fake/bin/lsof" <<'SH'
#!/usr/bin/env bash
: > "$FM_HOME/scanned"
SH
  cat > "$fake/bin/fm-remote-job-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
set -e
unlink "$TASK_TMP_ALIAS"
mv "$TASK_TMP_ORIGINAL" "$TASK_TMP_ALIAS"
SH
  chmod +x "$fake/bin/lsof" "$fake/bin/fm-remote-job-reap-orphans.sh"
  FM_HOME="$fake" PATH="$fake/bin:$PATH" TASK_TMP_ALIAS="$alias" TASK_TMP_ORIGINAL="$original" \
    bash "$fake/bin/fm-teardown.sh" "$id" > "$fake/teardown.log" 2>&1 \
    || fail "teardown failed when the recorded path became canonical: $(cat "$fake/teardown.log")"
  assert_absent "$fake/scanned" "teardown scanned a path recorded through a parent symlink"
  assert_absent "$original" "the fixture did not move the original directory"
  [ -d "$alias" ] && [ ! -L "$alias" ] || fail "the recorded parent did not become a real directory"
  assert_present "$alias/task/keep" "teardown removed an initially noncanonical root after skipping its scan"
  assert_absent "$fake/state/$id.meta" "teardown did not retire the task"
  pass "fm-teardown preserves scratch when the recorded path becomes canonical after the scan"
}

test_teardown_preserves_replacement_tasktmp() {
  local phase=$1 id task_tmp fake hook
  local perl5lib=${PERL5LIB:-} perl5opt=${PERL5OPT:-}
  id="td-move-$phase"
  task_tmp="$TMP_ROOT/$id-original/task-root"
  mkdir -p "$task_tmp"
  printf 'original data\n' > "$task_tmp/original"
  fake=$(make_fake_root "$id" "$task_tmp")
  hook="$fake/bin/fm-remote-job-reap-orphans.sh"
  if [ "$phase" = scan ]; then
    hook="$fake/bin/lsof"
  else
    printf '#!/bin/sh\nexit 0\n' > "$fake/bin/lsof"
    chmod +x "$fake/bin/lsof"
    if [ "$phase" = capture ] || [ "$phase" = bound-capture ]; then
      hook="$fake/replace-task-tmp"
      cp "$fake/state/$id.meta" "$fake/meta.before"
      cat > "$fake/ReplaceTaskTmp.pm" <<'PL'
*CORE::GLOBAL::chdir = sub {
  my ($path) = @_;
  if ($path eq $ENV{MOVE_TASK_TMP} && !-e "$path-new") {
    my $move_after_entry = $ENV{MOVE_TASK_TMP_PHASE} eq "bound-capture";
    return 0 if $move_after_entry && !CORE::chdir($path);
    my $hook = $ENV{MOVE_TASK_TMP_HOOK};
    system($hook, $path) == 0 or die "could not replace the fixture directory: $?";
    return 1 if $move_after_entry;
  }
  return CORE::chdir($path);
};
1;
PL
      perl5lib=$fake
      perl5opt=-MReplaceTaskTmp
    fi
  fi
  cat > "$hook" <<'SH'
#!/usr/bin/env bash
set -e
mv "$MOVE_TASK_TMP" "$MOVE_TASK_TMP-new"
mkdir "$MOVE_TASK_TMP"
printf 'unrelated data\n' > "$MOVE_TASK_TMP/keep"
SH
  chmod +x "$hook"
  local rc=0
  FM_HOME="$fake" PATH="$fake/bin:$PATH" MOVE_TASK_TMP="$task_tmp" MOVE_TASK_TMP_HOOK="$hook" \
    MOVE_TASK_TMP_PHASE="$phase" PERL5LIB="$perl5lib" PERL5OPT="$perl5opt" \
    bash "$fake/bin/fm-teardown.sh" "$id" > "$fake/teardown.log" 2>&1 || rc=$?
  assert_present "$task_tmp/keep" "teardown removed a replacement directory it did not own"
  [ "$task_tmp" = "$(cd -P -- "$task_tmp" && pwd -P)" ] && [ ! "$task_tmp" -ef "$task_tmp-new" ] \
    || fail "the fixture did not replace the directory at the same canonical pathname"
  if [ "$phase" = capture ] || [ "$phase" = bound-capture ]; then
    expect_code 1 "$rc" "teardown should refuse a root move during $phase: $(cat "$fake/teardown.log")"
    assert_contains "$(cat "$fake/teardown.log")" "cannot inspect task temporary directory $task_tmp" \
      "teardown did not report the identity failure during initial capture"
    cmp -s "$fake/meta.before" "$fake/state/$id.meta" || fail "teardown changed or retired the task record"
  elif [ "$phase" = scan ]; then
    expect_code 1 "$rc" "teardown should refuse a root move during process enumeration: $(cat "$fake/teardown.log")"
    assert_contains "$(cat "$fake/teardown.log")" "temporary directory changed during the process scan" \
      "teardown did not detect the directory identity change during enumeration"
    assert_present "$fake/state/$id.meta" "teardown retired a task after an incomplete scan"
  else
    expect_code 0 "$rc" "teardown should finish after the original root moves: $(cat "$fake/teardown.log")"
    assert_absent "$fake/state/$id.meta" "teardown did not retire the task after preserving the replacement"
  fi
  assert_present "$task_tmp-new/original" "teardown removed the moved original root"
  pass "fm-teardown preserves a replacement directory when the task root moves during $phase"
}

test_teardown_handles_uninspectable_tasktmp() {
  local phase=$1 scope=$2 spelling=${3:-canonical} id task_tmp recorded restricted fake rc=0
  local perl5lib=${PERL5LIB:-} perl5opt=${PERL5OPT:-}
  id="td-inspect-$phase-$scope-$spelling"
  task_tmp="$TMP_ROOT/$id-parent/private"
  restricted=$task_tmp
  [ "$scope" != parent ] || restricted=${task_tmp%/*}
  mkdir -p "$task_tmp/gotmp"
  printf 'build output\n' > "$task_tmp/gotmp/artifact"
  chmod 600 "$restricted"
  if (cd "$task_tmp") 2>/dev/null; then
    chmod 700 "$restricted"
    printf 'skip: task temp inspection test requires directory permissions to restrict this user\n'
    return 0
  fi
  recorded=$task_tmp
  [ "$spelling" != trailing-slash ] || recorded+=/
  fake=$(make_fake_root "$id" "$recorded")
  cp "$fake/state/$id.meta" "$fake/meta.before"
  if [ "$phase" = bound ]; then
    chmod 700 "$restricted"
    cat > "$fake/RestrictTaskTmp.pm" <<'PL'
*CORE::GLOBAL::chdir = sub {
  my ($path) = @_;
  return 0 unless CORE::chdir($path);
  if ($path eq $ENV{INSPECTION_TEST_TASK_TMP}) {
    chmod 0600, $ENV{INSPECTION_TEST_ROOT} or die "cannot restrict task tmp parent: $!";
  }
  return 1;
};
1;
PL
    perl5lib=$fake
    perl5opt=-MRestrictTaskTmp
  elif [ "$phase" = removal ]; then
    chmod 700 "$restricted"
    cat > "$fake/bin/fm-remote-job-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
chmod 600 "$INSPECTION_TEST_ROOT"
SH
    chmod +x "$fake/bin/fm-remote-job-reap-orphans.sh"
  fi
  FM_HOME="$fake" INSPECTION_TEST_ROOT="$restricted" INSPECTION_TEST_TASK_TMP="$task_tmp" \
    PERL5LIB="$perl5lib" PERL5OPT="$perl5opt" \
    bash "$fake/bin/fm-teardown.sh" "$id" > "$fake/teardown.log" 2>&1 || rc=$?
  if [ "$phase" = bound ] && (cd "$task_tmp") 2>/dev/null; then
    fail "the lookup fixture did not restrict the parent after entry"
  fi
  chmod 700 "$restricted"
  assert_present "$task_tmp/gotmp/artifact" "teardown removed the build artifact"
  if [ "$spelling" = trailing-slash ]; then
    expect_code 0 "$rc" "teardown should skip an unreadable temp path recorded with a trailing slash: $(cat "$fake/teardown.log")"
    assert_absent "$fake/state/$id.meta" "teardown did not retire the task after skipping scratch"
    pass "fm-teardown skips uninspectable scratch recorded with a trailing slash"
  else
    expect_code 1 "$rc" "teardown should refuse a $scope inspection failure during $phase: $(cat "$fake/teardown.log")"
    assert_grep "cannot inspect task temporary directory $task_tmp" "$fake/teardown.log" \
      "teardown did not identify the unreadable directory"
    cmp -s "$fake/meta.before" "$fake/state/$id.meta" || fail "teardown changed or retired the task record"
    pass "fm-teardown retains the task record when temp $scope inspection fails during $phase"
  fi
}

test_teardown_preserves_tasktmp_when_legacy_alias_is_uninspectable() {
  local phase=$1 legacy id fake task_tmp restricted rc=0
  legacy=$(mktemp -d /tmp/fm-legacy-inspect-XXXXXX) || fail "could not allocate legacy alias fixture"
  FM_TEST_CLEANUP_DIRS+=("$legacy")
  id=${legacy#/tmp/fm-}
  restricted="$TMP_ROOT/$id-archive"
  task_tmp="$TMP_ROOT/$id-private"
  mkdir -p "$restricted/legacy" "$task_tmp/gotmp"
  if ! rmdir "$legacy" || ! ln -s "$restricted/legacy" "$legacy"; then
    fail "could not link the legacy alias"
  fi
  printf 'build output\n' > "$task_tmp/gotmp/artifact"
  chmod 600 "$restricted"
  if (cd "$legacy") 2>/dev/null; then
    chmod 700 "$restricted"
    printf 'skip: legacy alias inspection test requires directory permissions to restrict this user\n'
    return 0
  fi

  fake=$(make_fake_root "$id" "$task_tmp")
  if [ "$phase" != capture ]; then
    chmod 700 "$restricted"
  fi
  if [ "$phase" = scan ]; then
    ( cd "$task_tmp/gotmp" && exec sleep 300 ) &
    SLEEPER_PID=$!
    SLEEPER_IDENTITY=$(fm_test_cwd_sleeper_identity "$SLEEPER_PID") || fail "fixture sleeper did not start"
  fi
  cat > "$fake/bin/lsof" <<'SH'
#!/usr/bin/env bash
set -e
: > "$FM_HOME/scanned"
if [ "$INSPECTION_PHASE" = scan ]; then
  chmod 600 "$INSPECTION_ARCHIVE"
  if kill -0 "$FIXTURE_PID" 2>/dev/null; then
    printf 'p%s\nfcwd\nn%s\n' "$FIXTURE_PID" "$FIXTURE_CWD"
  fi
fi
SH
  cat > "$fake/bin/fm-remote-job-reap-orphans.sh" <<'SH'
#!/usr/bin/env bash
case "$INSPECTION_PHASE" in
  scan) chmod 700 "$INSPECTION_ARCHIVE" ;;
  removal) chmod 600 "$INSPECTION_ARCHIVE" ;;
esac
SH
  chmod +x "$fake/bin/lsof" "$fake/bin/fm-remote-job-reap-orphans.sh"
  FM_HOME="$fake" PATH="$fake/bin:$PATH" INSPECTION_ARCHIVE="$restricted" INSPECTION_PHASE="$phase" \
    FIXTURE_PID="$SLEEPER_PID" FIXTURE_CWD="$task_tmp/gotmp" \
    bash "$fake/bin/fm-teardown.sh" "$id" > "$fake/teardown.log" 2>&1 || rc=$?
  chmod 700 "$restricted"

  expect_code 0 "$rc" "teardown should finish when the legacy alias lookup fails during $phase: $(cat "$fake/teardown.log")"
  assert_present "$task_tmp/gotmp/artifact" "teardown removed scratch without ruling out legacy ownership"
  assert_absent "$fake/state/$id.meta" "teardown did not retire the task after preserving scratch"
  expect_code 1 "$(grep -Fc "warning: cannot inspect legacy task temporary directory $legacy;" "$fake/teardown.log")" \
    "teardown should warn once about the inaccessible alias"
  if [ "$phase" = capture ]; then
    assert_absent "$fake/scanned" "teardown scanned scratch after the alias inspection failed"
  else
    assert_present "$fake/scanned" "the fixture did not start the process scan"
  fi
  if [ "$phase" = scan ]; then
    fm_test_owner_is_alive "$SLEEPER_PID" "$SLEEPER_IDENTITY" || fail "teardown signalled the fixture sleeper"
    fm_test_stop_sleeper "$SLEEPER_PID" "$SLEEPER_IDENTITY"
    SLEEPER_PID=
    SLEEPER_IDENTITY=
  fi
  pass "fm-teardown preserves scratch when the legacy alias becomes uninspectable during $phase"
}

test_teardown_preserves_shared_tasktmp() {
  local variant=$1 id fake legacy_task_tmp task_tmp
  legacy_task_tmp=$(mktemp -d /tmp/fm-legacy-XXXXXX) || fail "could not allocate legacy fixture"
  FM_TEST_CLEANUP_DIRS+=("$legacy_task_tmp")
  id=${legacy_task_tmp#/tmp/fm-}
  mkdir "$legacy_task_tmp/gotmp"
  printf 'another home still needs this\n' > "$legacy_task_tmp/gotmp/keep"
  task_tmp=$legacy_task_tmp
  case "$variant" in
    symlink)
      task_tmp="$TMP_ROOT/tasktmp-link"
      ln -s "$legacy_task_tmp" "$task_tmp"
      ;;
    # Equivalent spellings of the shared legacy root that a literal string
    # comparison with /tmp/fm-<id> does not recognise.
    symlink-dot)
      ln -s "$legacy_task_tmp" "$TMP_ROOT/tasktmp-link-dot"
      task_tmp="$TMP_ROOT/tasktmp-link-dot/."
      ;;
    doubled-slash) task_tmp="//tmp//fm-$id" ;;
    dot-segment) task_tmp="/tmp/./fm-$id" ;;
    dotdot-segment) task_tmp="/tmp/../tmp/fm-$id" ;;
    trailing-dot) task_tmp="/tmp/fm-$id/." ;;
    linked-parent)
      ln -s /tmp "$TMP_ROOT/tmp-link-$id"
      task_tmp="$TMP_ROOT/tmp-link-$id/fm-$id"
      ;;
    canonical-target)
      task_tmp="$TMP_ROOT/shared-target"
      if ! mv "$legacy_task_tmp" "$task_tmp" || ! ln -s "$task_tmp" "$legacy_task_tmp"; then
        fail "could not link the legacy name to the canonical target"
      fi
      [ "$task_tmp" = "$(cd -P -- "$task_tmp" && pwd -P)" ] || fail "the recorded target is not canonical"
      ;;
    relative)
      task_tmp="../../../../../../../../../../../../../../../../tmp/fm-$id"
      ;;
  esac
  [ "$variant" = relative ] || [ "$task_tmp" -ef "$legacy_task_tmp" ] \
    || fail "precondition: $variant spelling $task_tmp does not name the shared root"
  fake=$(make_fake_root "$id" "$task_tmp")
  if command -v lsof >/dev/null; then
    ( cd "$legacy_task_tmp/gotmp" && exec sleep 300 ) &
    SLEEPER_PID=$!
    SLEEPER_IDENTITY=$(fm_test_cwd_sleeper_identity "$SLEEPER_PID") \
      || fail "legacy sleeper did not start inside the shared root"
  else
    printf 'skip: %s task temp process preservation requires lsof\n' "$variant"
  fi
  ( cd "$fake" && FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" ) > "$fake/teardown.log" 2>&1 \
    || fail "$variant teardown failed: $(cat "$fake/teardown.log")"
  [ ! -e "$fake/state/$id.meta" ] || fail "$variant teardown left the task record"
  [ -f "$legacy_task_tmp/gotmp/keep" ] || fail "$variant teardown removed a potentially shared temp root"
  [ "$variant" != symlink ] || [ -L "$task_tmp" ] || fail "symlink teardown removed the recorded link"
  if [ -n "$SLEEPER_IDENTITY" ]; then
    fm_test_owner_is_alive "$SLEEPER_PID" "$SLEEPER_IDENTITY" \
      || fail "$variant teardown signalled a process in the shared temp root"
    fm_test_stop_sleeper "$SLEEPER_PID" "$SLEEPER_IDENTITY"
    SLEEPER_PID=''
    SLEEPER_IDENTITY=''
  fi
  pass "fm-teardown leaves the $variant task temp path alone"
}

test_teardown_skips_gracefully_without_tasktmp() {
  # Backward compat: a meta from a pre-fix task has no tasktmp= line. Teardown must
  # not error and must not remove anything.
  local id=td-absent-z3
  local fake="$TMP_ROOT/$id-root"
  mkdir -p "$fake/bin/backends" "$fake/state" "$fake/data"
  ln -s "$TEARDOWN" "$fake/bin/fm-teardown.sh"
  ln -s "$ROOT/bin/fm-backend.sh" "$fake/bin/fm-backend.sh"
  cat > "$fake/bin/backends/tmux.sh" <<'SH'
fm_backend_tmux_kill() { return 0; }
SH
  ln -s "$ROOT/bin/fm-tmux-lib.sh" "$fake/bin/fm-tmux-lib.sh"
  ln -s "$ROOT/bin/fm-cursor-lib.sh" "$fake/bin/fm-cursor-lib.sh"
  ln -s "$ROOT/bin/fm-composer-lib.sh" "$fake/bin/fm-composer-lib.sh"
  ln -s "$ROOT/bin/fm-nm-run-lib.sh" "$fake/bin/fm-nm-run-lib.sh"
  ln -s "$ROOT/bin/fm-lock-lib.sh" "$fake/bin/fm-lock-lib.sh"
  # fm-lease-lib.sh: teardown sources it for the supervision lease guard.
  ln -s "$ROOT/bin/fm-lease-lib.sh" "$fake/bin/fm-lease-lib.sh"
  ln -s "$ROOT/bin/fm-control-lib.sh" "$fake/bin/fm-control-lib.sh"
  ln -s "$ROOT/bin/fm-classify-lib.sh" "$fake/bin/fm-classify-lib.sh"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  ln -s "$ROOT/bin/fm-timeout-lib.sh" "$fake/bin/fm-timeout-lib.sh"
  ln -s "$ROOT/bin/fm-wake-lib.sh" "$fake/bin/fm-wake-lib.sh"
  ln -s "$ROOT/bin/fm-session-lock-record-lib.sh" "$fake/bin/fm-session-lock-record-lib.sh"
  # fm-gate-refuse-lib.sh: teardown sources it before any fleet mutation.
  ln -s "$ROOT/bin/fm-gate-refuse-lib.sh" "$fake/bin/fm-gate-refuse-lib.sh"
  # fm-pr-lib.sh: teardown uses its canonical task-ID validator for poll cleanup.
  ln -s "$ROOT/bin/fm-pr-lib.sh" "$fake/bin/fm-pr-lib.sh"
  # fm-public-followup-lib.sh (and the fm-x-lib.sh it sources): teardown sources
  # it for the relay-activation gate on the promised-public-reply check. Neither
  # does anything in this fixture, which has no .env, but both are real siblings
  # teardown now requires.
  ln -s "$ROOT/bin/fm-public-followup-lib.sh" "$fake/bin/fm-public-followup-lib.sh"
  ln -s "$ROOT/bin/fm-x-lib.sh" "$fake/bin/fm-x-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-registry-lib.sh" "$fake/bin/fm-secondmate-registry-lib.sh"
  ln -s "$ROOT/bin/fm-secondmate-parent-lib.sh" "$fake/bin/fm-secondmate-parent-lib.sh"
  ln -s "$ROOT/bin/fm-pending-reply-lib.sh" "$fake/bin/fm-pending-reply-lib.sh"
  ln -s "$ROOT/bin/fm-marker-lib.sh" "$fake/bin/fm-marker-lib.sh"
  ln -s "$ROOT/bin/fm-workset-lib.sh" "$fake/bin/fm-workset-lib.sh"
  ln -s "$ROOT/bin/fm-operational-input.sh" "$fake/bin/fm-operational-input.sh"
  ln -s "$ROOT/bin/fm-inactive-reconcile.sh" "$fake/bin/fm-inactive-reconcile.sh"
  ln -s "$ROOT/bin/fm-parent-channel-lib.sh" "$fake/bin/fm-parent-channel-lib.sh"
  # fm-repository-policy-lib.sh: teardown sources it at the top level for the
  # origin-repository identity that pins gh/gh-axi PR lookups to this project.
  ln -s "$ROOT/bin/fm-repository-policy-lib.sh" "$fake/bin/fm-repository-policy-lib.sh"
  cat > "$fake/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-guard.sh"
  cat > "$fake/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake/bin/fm-fleet-sync.sh"
  cat > "$fake/bin/fm-tasks-axi-lib.sh" <<'SH'
FM_TASKS_AXI_MIN=0.2.4
fm_tasks_axi_backend() { printf 'markdown\n'; }
fm_tasks_axi_backend_available() { return 1; }
fm_tasks_axi_compatible() { return 1; }
fm_backlog_backend_manual() { return 1; }
SH
  ln -s "$ROOT/bin/fm-backlog-transition-lib.sh" "$fake/bin/fm-backlog-transition-lib.sh"
  # No tasktmp= line at all.
  cat > "$fake/state/$id.meta" <<META
window=fakeses:fm-$id
worktree=$TMP_ROOT/nonexistent-wt-$id
project=$TMP_ROOT/nonexistent-proj-$id
harness=claude
kind=ship
mode=no-mistakes
yolo=off
META
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp= was absent"
  pass "fm-teardown skips gracefully when tasktmp= is absent (backward compat)"
}

test_teardown_skips_gracefully_when_dir_missing() {
  # tasktmp= points to a path that does not exist. Teardown must not error.
  local id=td-missing-z4
  local task_tmp="$TMP_ROOT/never-created-fm-$id"
  # Intentionally do NOT create $task_tmp.
  [ ! -e "$task_tmp" ] || fail "precondition: task_tmp should not exist yet"
  local fake
  fake=$(make_fake_root "$id" "$task_tmp")
  FM_HOME="$fake" bash "$fake/bin/fm-teardown.sh" "$id" >/dev/null 2>&1 \
    || fail "teardown exited non-zero when tasktmp dir was missing"
  [ ! -e "$task_tmp" ] || fail "teardown created/left the tasktmp dir unexpectedly"
  pass "fm-teardown skips gracefully when tasktmp= points to a nonexistent dir"
}

test_teardown_removes_tasktmp_dir
test_teardown_removes_tasktmp_dir legacy-loop
test_teardown_handles_tasktmp_parent_loop initial
test_teardown_handles_tasktmp_parent_loop removal
test_generated_tasktmp_accepts_system_tmp_alias
for variant in doubled-slash trailing-slash trailing-dot dotdot-segment linked-parent; do
  test_teardown_checks_but_preserves_noncanonical_tasktmp "$variant"
done
test_teardown_leaves_sleeper_under_trailing_slash_tasktmp
test_teardown_preserves_initially_noncanonical_tasktmp
test_teardown_preserves_replacement_tasktmp capture
test_teardown_preserves_replacement_tasktmp bound-capture
test_teardown_preserves_replacement_tasktmp scan
test_teardown_preserves_replacement_tasktmp cleanup
for scope in leaf parent; do
  test_teardown_handles_uninspectable_tasktmp capture "$scope"
  test_teardown_handles_uninspectable_tasktmp removal "$scope"
done
test_teardown_handles_uninspectable_tasktmp bound parent
test_teardown_handles_uninspectable_tasktmp capture parent trailing-slash
for phase in capture scan removal; do
  test_teardown_preserves_tasktmp_when_legacy_alias_is_uninspectable "$phase"
done
test_teardown_preserves_shared_tasktmp legacy
test_teardown_preserves_shared_tasktmp symlink
for variant in symlink-dot doubled-slash dot-segment dotdot-segment trailing-dot linked-parent relative canonical-target; do
  test_teardown_preserves_shared_tasktmp "$variant"
done
test_teardown_skips_gracefully_without_tasktmp
test_teardown_skips_gracefully_when_dir_missing
