#!/usr/bin/env bash
# tests/fm-session-lock-ancestry.test.sh - session-lock harness identity
# (bin/fm-session-lock-lib.sh).
#
# Two layers. The unit cases drive the library's own functions behind a
# deterministic fake ps, so both platforms' reporting semantics are covered from
# either host: macOS reports argv[0] in `ps -o comm=`, while procps on Linux
# reports the kernel exec name and ignores argv[0] entirely. The end-to-end cases
# run the REAL Stop auto-arm inside real process trees whose shapes differ only
# in how the per-session process is named and what its parent is. Those trees are
# orphaned before the hook fires, so the ancestry walk terminates inside the
# fixture and can never escape into the session running this suite.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME and $$ expand inside the fixture child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-lock-ancestry)
fm_git_identity fmtest fmtest@example.invalid

LIB="$ROOT/bin/fm-session-lock-lib.sh"

# Claude Code's native installer names the per-session executable by its version,
# so the harness identity has to survive a basename that says nothing.
CLAUDE_VERSION_DIR="$TMP_ROOT/claude-install/share/claude/versions"
mkdir -p "$CLAUDE_VERSION_DIR"
ln -s /bin/bash "$CLAUDE_VERSION_DIR/2.1.220"
VERSIONED_CLAUDE="$CLAUDE_VERSION_DIR/2.1.220"

FAKEBIN=$(fm_fakebin "$TMP_ROOT/harness-bin")
ln -s /bin/bash "$FAKEBIN/claude"
NAMED_CLAUDE="$FAKEBIN/claude"

# --- unit layer: identity behind a deterministic process table ---------------

# Run one library expression with <fakebin> shadowing ps. kill is stubbed so
# liveness questions are decided by the process table alone.
lib_eval() {  # <fakebin> <expression>
  local fakebin=$1 expr=$2
  PATH="$fakebin:$PATH" bash -c "
    . \"\$0\"
    kill() { return 0; }
    $expr
  " "$LIB"
}

test_version_named_session_is_identified_on_both_platforms() {
  local dir fakebin shape got
  dir="$TMP_ROOT/version-named"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_CLAUDE_SHAPE:-linux}" in
  700:comm=:linux) printf '%s\n' '2.1.220' ;;
  700:args=:linux) printf '%s\n' '/opt/claude/versions/2.1.220 --resume' ;;
  700:comm=:macos) printf '%s\n' '/Users/u/.local/share/claude/versions/2.1.220' ;;
  700:args=:macos) printf '%s\n' '/Users/u/.local/share/claude/versions/2.1.220 --resume' ;;
  700:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-claude-stop-autoarm.sh' ;;
  *:ppid=:*) printf '%s\n' 700 ;;
esac
SH
  chmod +x "$fakebin/ps"
  printf '700\n' > "$dir/state/.lock"

  for shape in linux macos; do
    got=$(FM_TEST_CLAUDE_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
      || fail "$shape: the version-named session was not found in the ancestry at all"
    [ "$got" = 700 ] || fail "$shape: ancestry resolved '$got', expected the version-named session pid 700"
    FM_TEST_CLAUDE_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_pid_alive 700' \
      || fail "$shape: a live version-named session was not recognized as a harness"
    FM_TEST_CLAUDE_SHAPE="$shape" lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
      || fail "$shape: the session holding the lock did not recognize itself as the owner"
  done
  pass "session-lock: a version-named Claude Code session is identified from its install path and argv[0]"
}

test_ordinary_paths_are_never_harness_processes() {
  local dir fakebin shape
  dir="$TMP_ROOT/ordinary-paths"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_PATH_SHAPE:-hookdir}" in
  810:comm=:hookdir) printf '%s\n' '/home/u/.claude/hooks/notify.sh' ;;
  810:args=:hookdir) printf '%s\n' '/home/u/.claude/hooks/notify.sh --quiet' ;;
  810:comm=:piprefix) printf '%s\n' '/opt/pipeline/bin/runner' ;;
  810:args=:piprefix) printf '%s\n' '/opt/pipeline/bin/runner --once' ;;
  810:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-watch-arm.sh' ;;
  *:ppid=:*) printf '%s\n' 810 ;;
esac
SH
  chmod +x "$fakebin/ps"
  printf '810\n' > "$dir/state/.lock"

  # Identity may be read from an executable path, but only from whole path
  # components: anything merely living under ~/.claude, and any component that
  # merely starts with a harness name, must stay outside the harness identity.
  for shape in hookdir piprefix; do
    if FM_TEST_PATH_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_ancestry_pid'; then
      fail "$shape: an ordinary script path was treated as a harness process"
    fi
    if FM_TEST_PATH_SHAPE="$shape" lib_eval "$fakebin" 'fm_harness_pid_alive 810'; then
      fail "$shape: an ordinary script path passed the harness-liveness predicate"
    fi
    if FM_TEST_PATH_SHAPE="$shape" lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'"; then
      fail "$shape: an ordinary script path claimed the home's session lock"
    fi
  done
  pass "session-lock: ordinary script paths under a harness directory are not harness processes"
}

test_harness_beyond_a_gap_never_owns_the_lock() {
  local dir fakebin got
  dir="$TMP_ROOT/gap"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  900:comm=) printf '%s\n' claude ;;
  900:args=) printf '%s\n' 'claude' ;;
  900:ppid=) printf '%s\n' 910 ;;
  910:comm=) printf '%s\n' bash ;;
  910:args=) printf '%s\n' 'bash tests/run.sh' ;;
  910:ppid=) printf '%s\n' 920 ;;
  920:comm=) printf '%s\n' claude ;;
  920:args=) printf '%s\n' 'claude' ;;
  920:ppid=) printf '%s\n' 1 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' bash ;;
  *:ppid=) printf '%s\n' 900 ;;
esac
SH
  chmod +x "$fakebin/ps"

  got=$(lib_eval "$fakebin" 'fm_harness_ancestry_pid') || fail "the contiguous harness run was not resolved"
  [ "$got" = 900 ] || fail "ancestry crossed a non-harness gap, resolved '$got' instead of 900"
  printf '920\n' > "$dir/state/.lock"
  if lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'"; then
    fail "an unrelated harness beyond a non-harness gap was accepted as this session's lock owner"
  fi
  printf '900\n' > "$dir/state/.lock"
  lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'" \
    || fail "the contiguous harness run did not recognize its own lock"
  pass "session-lock: ownership stops at the first non-harness gap above the contiguous run"
}

test_competing_version_named_session_is_seen_as_live() {
  local dir fakebin
  dir="$TMP_ROOT/competing"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field" in
  600:comm=) printf '%s\n' '2.1.220' ;;
  600:args=) printf '%s\n' '/opt/claude/versions/2.1.220' ;;
  600:ppid=) printf '%s\n' 1 ;;
  650:comm=) printf '%s\n' claude ;;
  650:args=) printf '%s\n' claude ;;
  650:ppid=) printf '%s\n' 1 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' bash ;;
  *:ppid=) printf '%s\n' 650 ;;
esac
SH
  chmod +x "$fakebin/ps"
  # pid 600 is a different live session that holds the lock; this process
  # descends from 650 instead. Treating 600 as dead would let this session
  # reclaim a live competitor's home.
  printf '600\n' > "$dir/state/.lock"
  if lib_eval "$fakebin" "fm_session_lock_owned_by_self '$dir/state'"; then
    fail "a lock held outside this ancestry was claimed as this session's own"
  fi
  lib_eval "$fakebin" 'fm_harness_pid_alive 600' \
    || fail "a live competing version-named session was classified as a dead lock owner"
  pass "session-lock: a live version-named session holding the lock is not mistaken for a stale owner"
}

# --- end-to-end layer: the real Stop auto-arm in real process trees ----------

install_autoarm_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$ROOT/bin/fm-session-lock-record-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# A primary home with one task in flight, so the hook's scope and supervision-need
# gates both pass and only identity decides the outcome.
make_primary_home() {  # <dir>
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/state/task.meta"
  install_autoarm_scripts "$dir"
  # The process that fires the hook records its own pid as the session lock
  # owner, exactly as a real session does at session start.
  cat > "$dir/session.sh" <<'SH'
#!/usr/bin/env bash
if [ "${FM_FIXTURE_ORPHAN_HERE:-0}" = 1 ]; then
  i=0
  while [ "$i" -lt 200 ] && [ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" = "$FM_FIXTURE_LAUNCH_PARENT" ]; do
    sleep 0.05
    i=$((i + 1))
  done
fi
printf '%s\n' "$$" > "$FM_HOME/state/session-pid"
printf '%s\n' "$$" > "$FM_HOME/state/.lock"
"$FM_HOME/bin/fm-claude-stop-autoarm.sh" </dev/null > "$FM_HOME/state/hook.out" 2>&1
printf '%s\n' "$?" > "$FM_HOME/state/hook.rc"
SH
  cat > "$dir/daemon.sh" <<'SH'
#!/usr/bin/env bash
i=0
while [ "$i" -lt 200 ] && [ "$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')" = "$FM_FIXTURE_LAUNCH_PARENT" ]; do
  sleep 0.05
  i=$((i + 1))
done
printf '%s\n' "$$" > "$FM_HOME/state/daemon-pid"
"$FM_SESSION_BIN" "$FM_HOME/session.sh"
exit 0
SH
  chmod +x "$dir/session.sh" "$dir/daemon.sh"
}

# Start the fixture tree detached from this suite's own process tree: the
# launcher exits immediately, so the tree is reparented to the OS reaper. Returns once the hook has recorded its exit
# code.
run_fixture_tree() {  # <dir> <session-bin> [<daemon-bin>]
  local dir=$1 session_bin=$2 daemon_bin=${3:-} i
  if [ -n "$daemon_bin" ]; then
    FM_HOME="$dir" FM_SESSION_BIN="$session_bin" FM_FIXTURE_ORPHAN_HERE=0 \
      bash -c 'export FM_FIXTURE_LAUNCH_PARENT=$$; "$0" "$1" &' "$daemon_bin" "$dir/daemon.sh"
  else
    FM_HOME="$dir" FM_FIXTURE_ORPHAN_HERE=1 \
      bash -c 'export FM_FIXTURE_LAUNCH_PARENT=$$; "$0" "$1" &' "$session_bin" "$dir/session.sh"
  fi
  i=0
  while [ "$i" -lt 400 ] && [ ! -s "$dir/state/hook.rc" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/state/hook.rc" ] || fail "the fixture hook never finished"
}

hook_rc() {
  tr -d '[:space:]' < "$1/state/hook.rc"
}

epoch_outcome() {
  sed -n 's/^.*outcome=\([a-z][a-z]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_e2e_version_named_session_claims_the_home() {
  local dir
  dir="$TMP_ROOT/e2e-version-named"
  make_primary_home "$dir"
  run_fixture_tree "$dir" "$VERSIONED_CLAUDE"
  expect_code 2 "$(hook_rc "$dir")" "a version-named session must claim its home and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "supervision never armed for a version-named session"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "no claim was recorded, got: $(epoch_outcome "$dir")"
  pass "session-lock e2e: a version-named session claims the home and arms supervision"
}

test_e2e_daemon_parented_session_claims_the_home() {
  local dir session_pid daemon_pid lock_after
  dir="$TMP_ROOT/e2e-daemon-parented"
  make_primary_home "$dir"
  run_fixture_tree "$dir" "$NAMED_CLAUDE" "$NAMED_CLAUDE"
  session_pid=$(tr -d '[:space:]' < "$dir/state/session-pid")
  daemon_pid=$(tr -d '[:space:]' < "$dir/state/daemon-pid")
  [ -n "$session_pid" ] && [ "$session_pid" != "$daemon_pid" ] \
    || fail "fixture did not produce a distinct daemon and session: session=$session_pid daemon=$daemon_pid"
  lock_after=$(cat "$dir/state/.lock")
  expect_code 2 "$(hook_rc "$dir")" "a session parented by a harness-named daemon must claim its home and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "supervision never armed for a daemon-parented session"
  [ "$lock_after" = "$session_pid" ] || fail "the session lock moved off the session: expected $session_pid, got $lock_after"
  pass "session-lock e2e: a session parented by a harness-named daemon claims the home and arms supervision"
}

test_e2e_daemon_parented_version_named_session_keeps_its_lock() {
  local dir session_pid daemon_pid lock_after
  dir="$TMP_ROOT/e2e-daemon-version-named"
  make_primary_home "$dir"
  run_fixture_tree "$dir" "$VERSIONED_CLAUDE" "$NAMED_CLAUDE"
  session_pid=$(tr -d '[:space:]' < "$dir/state/session-pid")
  daemon_pid=$(tr -d '[:space:]' < "$dir/state/daemon-pid")
  lock_after=$(cat "$dir/state/.lock")
  [ "$lock_after" != "$daemon_pid" ] \
    || fail "the live session's lock was reclaimed as stale and rewritten to the shared daemon pid $daemon_pid"
  [ "$lock_after" = "$session_pid" ] || fail "the session lock moved off the session: expected $session_pid, got $lock_after"
  expect_code 2 "$(hook_rc "$dir")" "a version-named session under a daemon must claim its home and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "supervision never armed for a version-named daemon-parented session"
  pass "session-lock e2e: a version-named session under a harness-named daemon keeps its own lock"
}

# --- owner record: start-time liveness and atomic publication ----------------
# These cases run the REAL bin/fm-lock.sh under a harness-named copy of bash, so
# the ancestry walk stops at that fixture process and never reaches this suite.

CODEX_FIXTURE="$FAKEBIN/codex"
ln -s /bin/bash "$CODEX_FIXTURE"

lock_home() {  # <name>
  local dir="$TMP_ROOT/owner-record/$1"
  mkdir -p "$dir/state"
  printf '%s' "$dir"
}

# Run fm-lock.sh with a harness-named parent; the trailing command keeps bash
# from exec-replacing the fixture process with the script.
fixture_start_time() {
  local pid=$1 start
  if [ -r "/proc/$pid/stat" ]; then
    awk '{print "proc:" $22}' "/proc/$pid/stat"
  else
    start=$(TZ=UTC0 LC_ALL=C /bin/ps -p "$pid" -o lstart=) || return 1
    printf 'lstart:%s\n' "$(printf '%s' "$start" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  fi
}
export -f fixture_start_time

lock_as_harness() {  # <home> [args...]
  local home=$1
  shift
  FM_HOME="$home" "$CODEX_FIXTURE" -c '
    printf "%s\n" "$$" > "$FM_HOME/harness-pid"
    fixture_start_time "$$" > "$FM_HOME/harness-start"
    "$0" "$@"; rc=$?; exit "$rc"
  ' "$ROOT/bin/fm-lock.sh" "$@"
}

start_live_harness() {  # sets LIVE_HARNESS_PID
  "$CODEX_FIXTURE" -c 'sleep 120; exit 0' </dev/null >/dev/null 2>&1 &
  LIVE_HARNESS_PID=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $LIVE_HARNESS_PID"
}

cleanup_owner_record() {
  local pid
  if [ -n "${OWNER_RECORD_STOPPED_PID:-}" ]; then
    kill -TERM "$OWNER_RECORD_STOPPED_PID" 2>/dev/null || true
    kill -CONT "$OWNER_RECORD_STOPPED_PID" 2>/dev/null || true
  fi
  for pid in ${OWNER_RECORD_PIDS:-}; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
}
trap 'cleanup_owner_record; fm_test_cleanup' EXIT

test_acquire_records_pid_and_start_time() {
  local home pid start out
  home=$(lock_home record)
  out=$(lock_as_harness "$home" 2>&1) || fail "a harness caller could not take a free lock: $out"
  pid=$(cat "$home/harness-pid")
  start=$(cat "$home/harness-start")
  cmp -s "$home/state/.lock" <(printf '%s\n' "$pid") || fail "the PID lock changed format"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$pid" "$start") \
    || fail "the sidecar did not record the fixture's PID and start time"
  if ls "$home/state"/.lock-write.* >/dev/null 2>&1; then fail "a temporary owner record was left behind"; fi
  pass "session lock: acquisition publishes one PID line and a separate start-time record"
}

test_reused_pid_with_other_start_time_is_not_an_owner() {
  local home out status start stale replacement_pid replacement_start
  home=$(lock_home reused)
  start_live_harness
  start=$(fixture_start_time "$LIVE_HARNESS_PID") || fail "no start time for the live fixture"
  stale=$(fm_test_stale_start_token "$start") || fail "no different start time in the fixture's format"
  # The recorded owner exited and the kernel gave its pid to an unrelated live
  # harness-named process: same pid, different start time.
  printf '%s\n' "$LIVE_HARNESS_PID" > "$home/state/.lock"
  printf '%s\nstart=%s\n' "$LIVE_HARNESS_PID" "$stale" > "$home/state/.lock.start"
  status=$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
  case "$status" in "lock: stale"*) ;; *) fail "a reused pid still reads as the live owner: $status" ;; esac
  out=$(lock_as_harness "$home" 2>&1) || fail "a reused owner pid kept the home refused: $out"
  replacement_pid=$(cat "$home/harness-pid")
  replacement_start=$(cat "$home/harness-start")
  cmp -s "$home/state/.lock" <(printf '%s\n' "$replacement_pid") || fail "takeover did not publish the replacement PID"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$replacement_pid" "$replacement_start") \
    || fail "takeover did not publish the replacement start time"
  pass "session lock: a reused pid with a different start time no longer holds the lock"
}

test_live_owner_with_matching_start_time_keeps_the_lock() {
  local home start out
  home=$(lock_home live)
  start_live_harness
  start=$(fixture_start_time "$LIVE_HARNESS_PID") || fail "no start time for a live process"
  printf '%s\n' "$LIVE_HARNESS_PID" > "$home/state/.lock"
  printf '%s\nstart=%s\n' "$LIVE_HARNESS_PID" "$start" > "$home/state/.lock.start"
  if out=$(lock_as_harness "$home" 2>&1); then fail "a second session took a live owner's lock: $out"; fi
  cmp -s "$home/state/.lock" <(printf '%s\n' "$LIVE_HARNESS_PID") || fail "the live owner lost its lock"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$LIVE_HARNESS_PID" "$start") \
    || fail "a refused acquisition changed the live owner's start sidecar"
  pass "session lock: a live owner whose start time matches keeps its lock"
}

test_legacy_pid_only_record_keeps_pid_only_liveness() {
  local home out dead mismatched_pid
  home=$(lock_home legacy-live)
  start_live_harness
  printf '%s\n' "$LIVE_HARNESS_PID" > "$home/state/.lock"
  if out=$(lock_as_harness "$home" 2>&1); then fail "a legacy record naming a live harness was taken over: $out"; fi
  mismatched_pid=$((LIVE_HARNESS_PID + 1))
  printf '%s\nstart=proc:1\n' "$mismatched_pid" > "$home/state/.lock.start"
  if out=$(lock_as_harness "$home" 2>&1); then fail "an unrelated sidecar displaced the live owner: $out"; fi
  cmp -s "$home/state/.lock" <(printf '%s\n' "$LIVE_HARNESS_PID") || fail "the legacy owner lost its lock"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=proc:1\n' "$mismatched_pid") \
    || fail "a refused acquisition changed the unrelated sidecar"
  home=$(lock_home legacy-dead)
  "$CODEX_FIXTURE" -c 'exit 0' &
  dead=$!
  wait "$dead"
  printf '%s\n' "$dead" > "$home/state/.lock"
  out=$(lock_as_harness "$home" 2>&1) || fail "a legacy record naming a dead pid was not recovered: $out"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$(cat "$home/harness-pid")" "$(cat "$home/harness-start")") \
    || fail "legacy takeover did not publish the new owner's start sidecar"
  pass "session lock: a live legacy PID is honored with a missing or unrelated sidecar"
}

test_legacy_upgrade_during_own_sweep() {
  local home out
  home=$(lock_home legacy-upgrade)
  out=$(FM_HOME="$home" "$CODEX_FIXTURE" -ec '
    state="$FM_HOME/state"
    printf "%s\n" "$$" > "$state/.lock"
    ln "$state/.lock" "$state/lock-before"
    printf "%s\n" "$$" > "$FM_HOME/harness-pid"
    fixture_start_time "$$" > "$FM_HOME/harness-start"
    mkdir "$state/.lock.acquire"
    printf "%s\n" "$$" > "$state/.lock.acquire/pid"
    printf "pid=%s\n" "$$" > "$state/.startup-network.status"
    "$0"
    [ ! -e "$state/.lock.start" ] && [ "$state/.lock" -ef "$state/lock-before" ] || exit 1
    rm "$state/.lock.acquire/pid"
    rmdir "$state/.lock.acquire"
    "$0"; rc=$?; exit "$rc"
  ' "$ROOT/bin/fm-lock.sh" 2>&1) || fail "legacy renewal or upgrade failed: $out"
  [ "$home/state/.lock" -ef "$home/state/lock-before" ] || fail "upgrading the sidecar rewrote the owner file"
  cmp -s "$home/state/.lock" <(printf '%s\n' "$(cat "$home/harness-pid")") || fail "upgrading the legacy claim changed the owner"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$(cat "$home/harness-pid")" "$(cat "$home/harness-start")") \
    || fail "a known start time did not upgrade the legacy claim"
  pass "session lock: legacy renewal skips a held sweep and later adds a sidecar without rewriting the PID"
}

test_readers_see_only_complete_owner_lines() {
  local home fakebin old_owner new_owner observed writer_pid i
  home=$(lock_home atomic)
  fakebin=$(fm_fakebin "$home/publication")
  lock_as_harness "$home" >/dev/null 2>&1 || fail "seed acquisition failed"
  old_owner=$(cat "$home/harness-pid")
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
[ "${@: -1}" = "$FM_HOME/state/.lock" ] || exec /bin/mv "$@"
: > "$FM_HOME/publishing"
for ((i = 0; i < 500; i++)); do
  if [ -e "$FM_HOME/reader-sampled" ]; then
    /bin/mv "$@" || exit $?
    cat "$FM_HOME/state/.lock" > "$FM_HOME/owner-after-rename"
    exit $?
  fi
  sleep 0.01
done
exit 1
SH
  chmod +x "$fakebin/mv"
  PATH="$fakebin:$PATH" lock_as_harness "$home" >/dev/null 2>&1 &
  writer_pid=$!
  for ((i = 0; i < 500; i++)); do
    [ ! -e "$home/publishing" ] || break
    sleep 0.01
  done
  [ -e "$home/publishing" ] || fail "the replacement owner never reached publication"
  new_owner=$(cat "$home/harness-pid")
  [ "$old_owner" != "$new_owner" ] || fail "the replacement fixture reused the first fixture's PID"
  cmp -s "$home/state/.lock" <(printf '%s\n' "$old_owner") || fail "the pending rename changed the previous PID line"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$new_owner" "$(cat "$home/harness-start")") \
    || fail "the replacement sidecar was not published before the owner rename"
  : > "$home/reader-sampled"
  for ((i = 0; i < 500; i++)); do
    observed=$(cat "$home/state/.lock")
    case "$observed" in
      "$new_owner") break ;;
      "$old_owner") sleep 0.01 ;;
      *) fail "a reader saw an invalid owner line during publication: '$observed'" ;;
    esac
  done
  wait "$writer_pid" || fail "replacement acquisition failed"
  cmp -s "$home/owner-after-rename" <(printf '%s\n' "$new_owner") \
    || fail "the owner file did not contain the replacement PID at the rename boundary"
  [ "$observed" = "$new_owner" ] || fail "the reader never saw the replacement owner"
  pass "session lock: a reader across publication sees only complete fixture PIDs"
}

test_failed_start_lookup_preserves_only_legacy_liveness() {
  local home proc status out
  home=$(lock_home no-start)
  proc="$home/proc"
  start_live_harness
  mkdir -p "$proc/$LIVE_HARNESS_PID"
  printf 'unreadable start-time fixture\n' > "$proc/$LIVE_HARNESS_PID/stat"
  printf '%s\n' "$LIVE_HARNESS_PID" > "$home/state/.lock"
  printf '%s\nstart=%s\n' "$LIVE_HARNESS_PID" "$(fixture_start_time "$LIVE_HARNESS_PID")" > "$home/state/.lock.start"
  status=$(FM_PROC_ROOT_OVERRIDE="$proc" FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
  case "$status" in "lock: stale"*) ;; *) fail "a versioned record survived a failed start lookup: $status" ;; esac
  rm "$home/state/.lock.start"
  status=$(FM_PROC_ROOT_OVERRIDE="$proc" FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
  [ "$status" = "lock: held by live harness pid $LIVE_HARNESS_PID" ] || fail "legacy liveness changed: $status"
  rm "$home/state/.lock"
  out=$(FM_HOME="$home" FM_PROC_ROOT_OVERRIDE="$proc" "$CODEX_FIXTURE" -ec '
    mkdir -p "$FM_PROC_ROOT_OVERRIDE/$$"
    printf "malformed\n" > "$FM_PROC_ROOT_OVERRIDE/$$/stat"
    printf "%s\n" "$$" > "$FM_HOME/harness-pid"
    "$0" || exit 1
    mkdir "$FM_HOME/state/.lock.acquire"
    printf "%s\n" "$$" > "$FM_HOME/state/.lock.acquire/pid"
    printf "pid=%s\n" "$$" > "$FM_HOME/state/.startup-network.status"
    "$0"; rc=$?; exit "$rc"
  ' "$ROOT/bin/fm-lock.sh" 2>&1) || fail "legacy acquisition or renewal during a sweep failed: $out"
  [ "$(cat "$home/state/.lock")" = "$(cat "$home/harness-pid")" ] || fail "failed acquisition lookup did not publish a PID-only record"
  assert_absent "$home/state/.lock.start" "a failed lookup published a start sidecar"
  [ -d "$home/state/.lock.acquire" ] || fail "the legacy owner disturbed the running sweep's claim"
  pass "session lock: a failed lookup permits legacy acquisition and renewal during a sweep"
}

test_failed_renewal_preserves_recorded_start_time() {
  local home out pid start
  home=$(lock_home renewal-no-start)
  out=$(FM_HOME="$home" "$CODEX_FIXTURE" -ec '
    state="$FM_HOME/state"
    printf "%s\n" "$$" > "$FM_HOME/harness-pid"
    fixture_start_time "$$" > "$FM_HOME/harness-start"
    "$0"
    mkdir -p "$FM_HOME/proc/$$"
    printf "malformed\n" > "$FM_HOME/proc/$$/stat"
    if FM_PROC_ROOT_OVERRIDE="$FM_HOME/proc" "$0"; then
      exit 1
    fi
    "$0" status
  ' "$ROOT/bin/fm-lock.sh" 2>&1) || fail "an unverified renewal succeeded or the fixture failed: $out"
  pid=$(cat "$home/harness-pid")
  start=$(cat "$home/harness-start")
  assert_contains "$out" "cannot verify session lock owner's start time" "renewal did not refuse the failed lookup"
  assert_contains "$out" "lock: held by live harness pid $pid" "a restored lookup did not recognize the existing owner"
  cmp -s "$home/state/.lock" <(printf '%s\n' "$pid") || fail "a failed renewal changed the owner PID"
  cmp -s "$home/state/.lock.start" <(printf '%s\nstart=%s\n' "$pid" "$start") \
    || fail "a failed renewal changed the recorded start time"
  pass "session lock: a failed renewal preserves its existing start record"
}

test_ps_start_time_matches_across_timezones() {
  local home proc start status
  home=$(lock_home ps-timezones)
  proc="$home/proc"
  mkdir "$proc"
  start_live_harness
  start=$(TZ=UTC0 LC_ALL=C /bin/ps -p "$LIVE_HARNESS_PID" -o lstart= | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [ -n "$start" ] || fail "ps did not report the fixture's UTC start time"
  printf '%s\n' "$LIVE_HARNESS_PID" > "$home/state/.lock"
  printf '%s\nstart=lstart:%s\n' "$LIVE_HARNESS_PID" "$start" > "$home/state/.lock.start"
  status=$(TZ=PST8 FM_PROC_ROOT_OVERRIDE="$proc" FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
  [ "$status" = "lock: held by live harness pid $LIVE_HARNESS_PID" ] || fail "the ps fallback varied by timezone: $status"
  pass "session lock: ps start times match across reader timezones"
}

test_malformed_records_are_not_owned() {
  local dir status start extra
  dir="$TMP_ROOT/owner-record/malformed"
  mkdir -p "$dir/state"
  printf 'not-a-pid\nstart=proc:1\n' > "$dir/state/.lock"
  if bash -c '. "$0"; fm_session_lock_owned_by_self "$1"' "$LIB" "$dir/state"; then
    fail "a non-numeric owner line was treated as owned"
  fi
  status=$(FM_HOME="$dir" "$ROOT/bin/fm-lock.sh" status)
  case "$status" in "lock: stale"*) ;; *) fail "a non-numeric owner line was treated as a live owner: $status" ;; esac
  : > "$dir/state/.lock"
  status=$(FM_HOME="$dir" "$ROOT/bin/fm-lock.sh" status)
  case "$status" in "lock: stale"*) ;; *) fail "an empty owner record was treated as a live owner: $status" ;; esac
  start_live_harness
  start=$(fixture_start_time "$LIVE_HARNESS_PID") || fail "no start time for a live process"
  printf '%s\n' "$LIVE_HARNESS_PID" > "$dir/state/.lock"
  for extra in '' 'started=proc:123' 'start=' "start=$start"$'\nextra'; do
    printf '%s\n%s\n' "$LIVE_HARNESS_PID" "$extra" > "$dir/state/.lock.start"
    status=$(FM_HOME="$dir" "$ROOT/bin/fm-lock.sh" status)
    case "$status" in "lock: stale"*) ;; *) fail "a malformed owner record with a live PID was treated as live: $status" ;; esac
  done
  lock_as_harness "$dir" >/dev/null || fail "a malformed owner record blocked takeover"
  pass "session lock: malformed or empty owner records are never owned"
}

test_version_named_session_is_identified_on_both_platforms
test_ordinary_paths_are_never_harness_processes
test_harness_beyond_a_gap_never_owns_the_lock
test_competing_version_named_session_is_seen_as_live
test_e2e_version_named_session_claims_the_home
test_e2e_daemon_parented_session_claims_the_home
test_e2e_daemon_parented_version_named_session_keeps_its_lock
test_acquire_records_pid_and_start_time
test_reused_pid_with_other_start_time_is_not_an_owner
test_live_owner_with_matching_start_time_keeps_the_lock
test_legacy_pid_only_record_keeps_pid_only_liveness
test_legacy_upgrade_during_own_sweep
test_readers_see_only_complete_owner_lines
test_failed_start_lookup_preserves_only_legacy_liveness
test_failed_renewal_preserves_recorded_start_time
test_ps_start_time_matches_across_timezones
test_malformed_records_are_not_owned

launch_owner_home() {
  local home
  home=$(lock_home "$1")
  mkdir -p "$home/config"
  printf 'launch-v1\n' > "$home/config/session-lock-owner"
  printf '%s\n' "$home"
}

owner_fixture_wait() {
  local file=$1 i
  for i in $(seq 1 300); do
    [ ! -e "$file" ] || return 0
    sleep 0.05
  done
  fail "timed out waiting for launch fixture: $file"
}

owner_fixture_wait_for_exit() {
  local pid=$1 state i
  for i in $(seq 1 300); do
    state=$(/bin/ps -p "$pid" -o stat= 2>/dev/null) || state=
    case "$state" in ''|Z*|X*) return 0 ;; esac
    sleep 0.05
  done
  fail "launch fixture pid $pid did not exit (state=$state)"
}

test_launch_binding_survives_exec_and_detachment() {
  local home generation
  home=$(launch_owner_home launch-detach)
  mkdir -p "$home/no-ps"
  printf '#!/bin/sh\nexit 1\n' > "$home/no-ps/ps"
  chmod +x "$home/no-ps/ps"
  cat > "$home/driver" <<'SH'
#!/bin/bash
set -eu
. "$FM_BIN/fm-session-lock-lib.sh"
/bin/ps -o pid=,ppid=,sid=,comm= -p "$$" > "$FM_HOME/ancestry"
if fm_harness_ancestry_pid > "$FM_HOME/unexpected-ancestry"; then exit 1; fi
"$FM_BIN/fm-lock.sh" > "$FM_HOME/acquire"
"$FM_BIN/fm-lock.sh" verify > "$FM_HOME/before"
exec /bin/bash "$FM_HOME/after-exec"
SH
  cat > "$home/after-exec" <<'SH'
set -eu
"$FM_BIN/fm-lock.sh" verify > "$FM_HOME/after"
PATH="$FM_HOME/no-ps:$PATH" setsid -f /bin/bash -c '
  "$FM_BIN/fm-lock.sh" verify > "$FM_HOME/detached"
  echo "$?" > "$FM_HOME/detached-status"
'
for _ in $(seq 1 200); do
  if [ -s "$FM_HOME/detached-status" ]; then : > "$FM_HOME/result"; exit 0; fi
  sleep 0.05
done
SH
  chmod +x "$home/driver"
  FM_BIN="$ROOT/bin" FM_HOME="$home" setsid -f "$ROOT/bin/fm-session-launch.sh" -- "$home/driver"     </dev/null >"$home/exec.log" 2>&1 || fail "detached launch failed"
  owner_fixture_wait "$home/result"
  awk '$1 == $3 && $2 != $1 && $4 !~ /(claude|codex)/ {ok=1} END {exit !ok}' "$home/ancestry"     || fail "T1 fixture did not detach from harness ancestry"
  [ ! -s "$home/unexpected-ancestry" ] || fail "detached fixture found a harness"
  [ "$(cat "$home/detached-status")" = 0 ] || fail "detached caller with denied ps lost the lock"
  generation=$(cat "$home/before")
  [[ "$generation" =~ ^[0-9a-f]{64}$ ]] || fail "the launch did not publish a versioned generation"
  cmp -s "$home/before" "$home/after" || fail "exec changed the owner generation"
  cmp -s "$home/before" "$home/detached" || fail "detached verification changed the owner generation"
  local verdict attempt
  for attempt in $(seq 1 100); do
    verdict=$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
    case "$verdict" in 'lock: stale'*) break ;; esac
    sleep 0.05
  done
  assert_contains "$verdict" "lock: stale" "exited launch remains live"
  pass "session lock: a true detached launch retains one generation across exec and detached tools with denied ps"
}

test_independent_launches_cannot_share_an_owner() {
  local home neighbor owner output owner_pid challenger launch="$ROOT/bin/fm-session-launch.sh"
  home=$(launch_owner_home competing-launches)
  neighbor=$(launch_owner_home second-home)
  FM_HOME="$home" FM_BIN="$ROOT/bin" FM_NEIGHBOR="$neighbor" "$launch" -- /bin/bash -ec '
    /bin/ps -o pid=,ppid=,sid= -p "$$" > "$FM_HOME/a.ps"
    "$FM_BIN/fm-lock.sh"
    "$FM_BIN/fm-lock.sh" verify > "$FM_HOME/a.generation"
    if FM_HOME="$FM_NEIGHBOR" "$FM_BIN/fm-lock.sh"; then exit 4; fi
    FM_HOME="$FM_NEIGHBOR" "$FM_BIN/fm-session-launch.sh" -- /bin/bash -ec '\''
      [ "$FM_SESSION_OWNER_HOME" = "$FM_HOME" ]
      "$FM_BIN/fm-lock.sh"
    '\''
    : > "$FM_HOME/owner-ready"
    while [ ! -e "$FM_HOME/owner-exit" ]; do sleep 0.05; done
    "$FM_BIN/fm-lock.sh" verify > "$FM_HOME/renewed"
  ' > "$home/a.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/owner-ready"
  printf '100\t1\tcheck\tfixture\tqueued\n' > "$home/state/.wake-queue"
  if FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" > "$home/unbound.out" 2>&1; then
    fail "an unbound caller could present the live owner's wake"
  fi
  assert_grep 'session launch no longer owns this home' "$home/unbound.out" "unbound wake drain did not hit the ownership fence"
  assert_absent "$home/state/.watch.lock" "unbound drain touched the watcher"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$launch" -- "$CODEX_FIXTURE" -c '
    /bin/ps -o pid=,ppid=,sid= -p "$$" > "$FM_HOME/b.ps"
    "$FM_BIN/fm-lock.sh"; rc=$?
    exit "$rc"
  ' > "$home/b.out" 2>&1 &
  challenger=$!
  if wait "$challenger"; then fail "two independent sibling launches acquired one home"; fi
  output=$(cat "$home/b.out")
  assert_contains "$output" "another live firstmate session holds the lock" "known name replaced a live launch"
  [ "$(awk '{print $2, $3}' "$home/a.ps")" = "$(awk '{print $2, $3}' "$home/b.ps")" ]     || fail "competitors did not share a live parent and SID"
  owner_pid=$(awk '{print $1}' "$home/a.ps")
  kill -STOP "$owner_pid" || fail "could not stop the disposable owner"
  assert_contains "$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)" "held by live launch" "a stopped owner was treated as stale"
  kill -CONT "$owner_pid" || fail "could not resume the disposable owner"
  if FM_HOME="$home" FM_BIN="$ROOT/bin" "$CODEX_FIXTURE" -c '"$FM_BIN/fm-lock.sh"; exit $?'; then
    fail "a transient harness name supplied launch authority"
  fi
  : > "$home/owner-exit"
  wait "$owner" || fail "owner fixture failed: $(cat "$home/a.out")"
  cmp -s "$home/a.generation" "$home/renewed" || fail "renewal changed the generation"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$launch" -- "$CODEX_FIXTURE" -ec '
    "$FM_BIN/fm-lock.sh"
    : > "$FM_HOME/known-ready"
    while [ ! -e "$FM_HOME/known-exit" ]; do sleep 0.05; done
  ' > "$home/known.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/known-ready"
  output=$(FM_HOME="$home" "$launch" -- "$ROOT/bin/fm-lock.sh" 2>&1) \
    && fail "an unnamed launch replaced a known-harness owner"
  assert_contains "$output" "another live firstmate session holds the lock" "known-harness ownership was not protected"
  : > "$home/known-exit"
  wait "$owner" || fail "known-harness owner fixture failed"
  output=$(FM_HOME="$home" "$launch" -- "$ROOT/bin/fm-lock.sh") || fail "acquisition failed after owner exit"
  assert_contains "$output" "lock acquired: launch pid" "a fresh launch did not acquire the stale lock"
  pass "session lock: sibling launches contend, stopped owners stay live and a nested home gets a fresh binding"
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_launch_binding_survives_exec_and_detachment
  test_independent_launches_cannot_share_an_owner
fi

test_unreadable_lifetime_does_not_allow_takeover() {
  local home proc owner verdict output
  home=$(launch_owner_home unreadable-lifetime)
  proc="$home/proc"
  mkdir -p "$proc/sys/kernel/random"
  ln -s /proc/sys/kernel/random/boot_id "$proc/sys/kernel/random/boot_id"
  FM_HOME="$home" FM_BIN="$ROOT/bin" FM_SUPERVISION_ACTOR=main "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
    "$FM_BIN/fm-lock.sh"
    "$FM_BIN/fm-lease.sh" claim fixture
    cp "$FM_HOME/state/.lease-fixture" "$FM_HOME/lease-original"
    mkdir "$FM_HOME/lease-bin"
    cat > "$FM_HOME/lease-bin/cat" <<'\''SH'\''
#!/bin/bash
case "${1:-}" in
  "$FM_HOME/state/.lock.owner.$FM_SESSION_OWNER_PID")
    if [ -e "$FM_HOME/lease-first-proof" ]; then exit 1; fi
    : > "$FM_HOME/lease-first-proof"
    ;;
esac
exec /bin/cat "$@"
SH
    chmod +x "$FM_HOME/lease-bin/cat"
    rc=0
    PATH="$FM_HOME/lease-bin:$PATH" FM_SUPERVISION_ACTOR=branch "$FM_BIN/fm-lease.sh" claim fixture || rc=$?
    [ "$rc" -eq 6 ]
    cmp -s "$FM_HOME/lease-original" "$FM_HOME/state/.lease-fixture"
    : > "$FM_HOME/owner-ready"
    while [ ! -e "$FM_HOME/owner-exit" ]; do sleep 0.05; done
  ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/owner-ready"
  verdict=$(FM_HOME="$home" FM_PROC_ROOT_OVERRIDE="$proc" "$ROOT/bin/fm-lock.sh" status)
  assert_contains "$verdict" "lock: uncertain" "an unavailable live start token was reported stale"
  verdict=$(FM_HOME="$home" FM_PROC_ROOT_OVERRIDE="$proc" FM_SUPERVISION_ACTOR=main "$ROOT/bin/fm-lease.sh" check fixture)
  assert_contains "$verdict" "uncertain" "a lease with uncheckable liveness was reported stale"
  output=$(FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
    mkdir -p "$FM_HOME/proc/$$"
    ln -s "/proc/$$/stat" "$FM_HOME/proc/$$/stat"
    FM_PROC_ROOT_OVERRIDE="$FM_HOME/proc" "$FM_BIN/fm-lock.sh"
  ' 2>&1) && fail "liveness uncertainty allowed a takeover"
  assert_contains "$output" "cannot verify liveness of recorded session owner" "the rejected contender did not reach the owner liveness probe"
  [ -f "$home/state/.lease-fixture" ] || fail "the active lease was removed"
  : > "$home/owner-exit"
  wait "$owner" || fail "disposable lease owner failed"
  pass "session lock: an unreadable live process remains occupied and preserves its lease"
}

install_publication_interrupter() {
  cat > "$1" <<'JS'
const fs = require("node:fs");
const path = require("node:path");
const originalRename = fs.renameSync;
fs.renameSync = (from, to) => {
  const phase = process.env.FM_TEST_RENAME_PHASE;
  const name = path.basename(to);
  const ownProof = ".lock.owner." + process.env.FM_SESSION_OWNER_PID;
  const oldProof = ".lock.owner." + process.env.FM_TEST_OLD_PID;
  if (!phase || !process.argv[1]?.endsWith("fm-session-owner-publish.mjs") ||
      !(phase === name || (phase === "new-proof" && name === ownProof) ||
        (phase === "legacy-proof" && name === oldProof))) {
    return originalRename(from, to);
  }
  if (process.env.FM_TEST_INTERRUPTION === "after") originalRename(from, to);
  fs.writeFileSync(process.env.FM_HOME + "/paused-publisher", String(process.pid) + "\n");
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20_000);
  if (process.env.FM_TEST_INTERRUPTION === "before") originalRename(from, to);
};
require("node:module").syncBuiltinESMExports();
JS
}

test_interrupted_publication_leaves_a_recoverable_record() {
  local home phase timing attempt publisher old out competitor
  for timing in before after; do
    for phase in legacy-proof .lock.owner-format new-proof .lock; do
      home=$(launch_owner_home "crash-${timing}-${phase}")
      # Seed actual legacy ownership with an ended lifetime. Keep that PID
      # as the commit pointer until the publisher renames the new PID line.
      lock_as_harness_without_gate() { # <fixture home>
        mv "$1/config/session-lock-owner" "$1/gate"
        lock_as_harness "$1" >/dev/null || return 1
        mv "$1/gate" "$1/config/session-lock-owner"
      }
      lock_as_harness_without_gate "$home" || fail "could not establish a legacy record for crash test"
      old=$(cat "$home/state/.lock")
      install_publication_interrupter "$home/pause.cjs"
      FM_HOME="$home" FM_BIN="$ROOT/bin" FM_TEST_OLD_PID="$old" \
        FM_TEST_RENAME_PHASE="$phase" FM_TEST_INTERRUPTION="$timing" \
        NODE_OPTIONS="--require=\"$home/pause.cjs\"" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -c '
          "$FM_BIN/fm-lock.sh" && exit 4
          : > "$FM_HOME/interrupted"
          while [ ! -e "$FM_HOME/resume-driver" ]; do sleep 0.05; done
          "$FM_BIN/fm-lock.sh" verify
        ' > "$home/attempt.out" 2>&1 &
      attempt=$!
      OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $attempt"
      owner_fixture_wait "$home/paused-publisher"
      publisher=$(cat "$home/paused-publisher")
      out=$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
      case "$out" in 'lock: stale'*|'lock: held by live launch'*) ;; *) fail "torn status during $timing $phase: $out" ;; esac
      competitor=
      if [ "$phase:$timing" != .lock:after ]; then
        FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec \
          '"$FM_BIN/fm-lock.sh"; : > "$FM_HOME/competitor-admitted"' \
          > "$home/competitor.out" 2>&1 &
        competitor=$!
        OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $competitor"
        sleep 0.2
        [ ! -e "$home/competitor-admitted" ] || fail "an entrant bypassed the publication mutex"
      elif FM_HOME="$home" "$ROOT/bin/fm-session-launch.sh" -- "$ROOT/bin/fm-lock.sh"; then
        fail "another launch entered while the committed owner was live"
      fi
      if [ -n "$competitor" ]; then
        cmp -s "$home/state/.lock" <(printf '%s\n' "$old") || fail "publication exposed a partial PID line"
      fi
      kill -KILL "$publisher" || fail "could not stop disposable publisher at $timing $phase"
      owner_fixture_wait "$home/interrupted"
      if [ "$phase:$timing" = .lock:after ]; then
        cmp -s "$home/state/.lock" <(printf '%s\n' "$attempt") || fail "committed PID is torn"
        assert_contains "$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)" "held by live launch" "the committed owner disappeared"
        if FM_HOME="$home" "$ROOT/bin/fm-session-launch.sh" -- "$ROOT/bin/fm-lock.sh"; then fail "another launch entered after commit"; fi
        : > "$home/resume-driver"
        wait "$attempt" || fail "interrupted publisher's committed session could not renew"
      else
        wait "$competitor" || fail "interrupted replacement was not recoverable: $(cat "$home/competitor.out")"
        : > "$home/resume-driver"
        if wait "$attempt"; then fail "uncommitted launch obtained authority after takeover"; fi
      fi
    done
  done
  pass "session lock: a killed publisher at each different-PID commit boundary leaves one recoverable owner"
}

test_same_pid_reuse_commits_at_the_proof() {
  local home timing publisher attempt pid out
  for timing in before after; do
    home=$(launch_owner_home "same-pid-$timing")
    install_publication_interrupter "$home/pause.cjs"
    FM_HOME="$home" FM_BIN="$ROOT/bin" FM_TEST_INTERRUPTION="$timing" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
      "$FM_BIN/fm-lock.sh"
      proof="$FM_HOME/state/.lock.owner.$$"
      awk -F "\t" '\''BEGIN {OFS="\t"} {sub(/:[0-9]+$/, ":0", $3); print}'\'' "$proof" > "$proof.fixture"
      mv "$proof.fixture" "$proof"
      export FM_TEST_RENAME_PHASE=new-proof NODE_OPTIONS="--require=\"$FM_HOME/pause.cjs\""
      if "$FM_BIN/fm-lock.sh"; then exit 4; fi
      : > "$FM_HOME/interrupted"
      while [ ! -e "$FM_HOME/resume-driver" ]; do sleep 0.05; done
      unset FM_TEST_RENAME_PHASE NODE_OPTIONS
      "$FM_BIN/fm-lock.sh"
      "$FM_BIN/fm-lock.sh" verify
    ' > "$home/attempt.out" 2>&1 &
    attempt=$!
    OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $attempt"
    owner_fixture_wait "$home/paused-publisher"
    publisher=$(cat "$home/paused-publisher")
    pid=$(cat "$home/state/.lock")
    [ "$attempt" = "$pid" ] || fail "same-PID fixture changed the PID line"
    out=$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)
    if [ "$timing" = before ]; then
      assert_contains "$out" "lock: stale" "the fixture start mismatch was not proof of PID reuse"
    else
      assert_contains "$out" "held by live launch" "an atomically replaced same-PID proof was not visible"
    fi
    kill -KILL "$publisher" || fail "could not stop disposable same-PID publisher"
    owner_fixture_wait "$home/interrupted"
    : > "$home/resume-driver"
    wait "$attempt" || fail "the current launch could not resume same-PID recovery: $(cat "$home/attempt.out")"
  done
  pass "session lock: same-PID takeover commits at the proof rename and survives an interrupted publisher"
}

test_reused_publication_claimant_does_not_block_acquisition() {
  local home claim boot
  home=$(launch_owner_home reused-publication-claimant)
  claim="$home/state/.lock.acquire"
  mkdir "$claim"
  boot=$(cat /proc/sys/kernel/random/boot_id)
  printf '%s\n' "$$" > "$claim/pid"
  printf 'linux:%s:0\n' "$boot" > "$claim/start"
  FM_HOME="$home" timeout 5 "$ROOT/bin/fm-session-launch.sh" -- "$ROOT/bin/fm-lock.sh" \
    || fail "a different lifetime at the claimant PID blocked publication"
  assert_absent "$claim" "publisher left its acquisition claim behind"
  pass "session lock: PID reuse cannot pin the publication mutex"
}

test_paused_legacy_writer_cannot_cross_cutover() {
  local home fakebin legacy active
  home=$(lock_home paused-legacy-cutover)
  fakebin=$(fm_fakebin "$home/publication")
  mkdir -p "$home/config"
  cat > "$fakebin/ps" <<'SH'
#!/bin/bash
if [ -e "$FM_HOME/hold-legacy" ] && [ "$*" = "-o comm= -p $FM_TEST_LEGACY_PID" ]; then
  : > "$FM_HOME/legacy-in-flight"
  while [ -e "$FM_HOME/hold-legacy" ]; do sleep 0.05; done
fi
exec /bin/ps "$@"
SH
  chmod +x "$fakebin/ps"
  : > "$home/hold-legacy"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_FIXTURE_LOCK="$ROOT/bin/fm-lock.sh" "$CODEX_FIXTURE" -c '
    export FM_TEST_LEGACY_PID=$$
    "$FM_FIXTURE_LOCK"; exit $?
  ' > "$home/legacy-log" 2>&1 &
  legacy=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $legacy"
  owner_fixture_wait "$home/legacy-in-flight"
  printf 'launch-v1\n' > "$home/config/session-lock-owner"
  FM_HOME="$home" FM_FIXTURE_LOCK="$ROOT/bin/fm-lock.sh" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
    "$FM_FIXTURE_LOCK"
    "$FM_FIXTURE_LOCK" verify > "$FM_HOME/active-generation"
    while [ ! -e "$FM_HOME/owner-exit" ]; do sleep 0.05; done
    test "$(cat "$FM_HOME/active-generation")" = "$("$FM_FIXTURE_LOCK" verify)"
  ' > "$home/active-log" 2>&1 &
  active=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $active"
  owner_fixture_wait "$home/active-generation"
  rm "$home/hold-legacy"
  if wait "$legacy"; then fail 'in-flight legacy writer acquired after versioned cutover'; fi
  : > "$home/owner-exit"
  wait "$active" || fail 'in-flight legacy writer damaged the live versioned record'
  pass 'session lock: a legacy writer paused before cutover cannot replace a versioned owner'
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_unreadable_lifetime_does_not_allow_takeover
  test_interrupted_publication_leaves_a_recoverable_record
  test_same_pid_reuse_commits_at_the_proof
  test_reused_publication_claimant_does_not_block_acquisition
  test_paused_legacy_writer_cannot_cross_cutover
fi

test_dead_launch_cannot_authorize_its_detached_child() {
  local home owner
  home=$(launch_owner_home orphaned-tool)
  cat > "$home/executor" <<'SH'
#!/bin/bash
set -eu
: > "$FM_HOME/executor-present"
for _ in $(seq 1 300); do [ ! -e "$FM_HOME/run-executor" ] || break; sleep 0.05; done
for tool in fm-watch-arm.sh fm-watch-checkpoint.sh; do
  args=()
  [ "$tool" != fm-watch-checkpoint.sh ] || args=(--seconds 1)
  rc=0
  "$FM_BIN/$tool" ${args[@]+"${args[@]}"} > "$FM_HOME/$tool.out" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || exit 1
done
: > "$FM_HOME/tools-finished"
SH
  chmod +x "$home/executor"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
    "$FM_BIN/fm-lock.sh"
    setsid -f "$FM_HOME/executor" </dev/null >/dev/null 2>&1
    while :; do sleep 0.05; done
  ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/executor-present"
  kill -KILL "$owner" || fail "could not kill the disposable launch anchor"
  wait "$owner" 2>/dev/null || true
  FM_HOME="$home" "$ROOT/bin/fm-session-launch.sh" -- "$ROOT/bin/fm-lock.sh" || fail "SIGKILL did not release the dead launch"
  : > "$home/run-executor"
  owner_fixture_wait "$home/tools-finished"
  assert_grep "session launch no longer owns this home" "$home/fm-watch-arm.sh.out" "detached arm did not hit the ownership fence"
  assert_grep "session launch no longer owns this home" "$home/fm-watch-checkpoint.sh.out" "detached checkpoint did not hit the ownership fence"
  assert_absent "$home/state/.last-watcher-beat" "detached watcher published a beacon after losing its launch anchor"
  pass "session lock: a reparented executor loses mutation authority on anchor SIGKILL"
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_dead_launch_cannot_authorize_its_detached_child
fi

test_daemon_adapter_binds_the_continuing_process() {
  local home wrapper
  home=$(launch_owner_home daemon-adapter)
  cat > "$home/engine.mjs" <<'JS'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
const lock = process.env.FM_BIN + "/fm-lock.sh";
const call = (...args) => spawnSync(lock, args, { encoding: "utf8" });
assert.notEqual(process.env.FM_SESSION_OWNER_PID, String(process.pid));
assert.notEqual(call("verify").status, 0, "the foreground wrapper has exited");
const initial = process.env.FM_SESSION_OWNER_ID;
const result = call("bind-engine", String(process.pid));
assert.equal(result.status, 0, result.stderr);
const fields = ["HOME", "PID", "START", "ID", "KIND"];
result.stdout.trimEnd().split("\n").forEach((value, i) => {
  process.env["FM_SESSION_OWNER_" + fields[i]] = value;
});
assert.equal(process.env.FM_SESSION_OWNER_KIND, "native");
assert.notEqual(process.env.FM_SESSION_OWNER_ID, initial);
const acquired = call();
assert.equal(acquired.status, 0, acquired.stderr);
const verified = call("verify", String(process.pid));
assert.equal(verified.status, 0, verified.stderr);
writeFileSync(process.env.FM_HOME + "/native-generation", verified.stdout);
JS
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
    "$FM_BIN/fm-lock.sh"
    "$FM_BIN/fm-lock.sh" verify > "$FM_HOME/wrapper-generation"
    setsid -f /bin/bash -c '\''
      for _ in $(seq 1 300); do [ ! -e "$FM_HOME/parent-exited" ] || break; sleep 0.05; done
      exec node "$FM_HOME/engine.mjs"
    '\'' </dev/null > "$FM_HOME/engine.out" 2>&1
  ' > "$home/wrapper.out" 2>&1 &
  wrapper=$!
  wait "$wrapper" || fail "foreground wrapper fixture failed"
  : > "$home/parent-exited"
  owner_fixture_wait "$home/native-generation"
  if cmp -s "$home/wrapper-generation" "$home/native-generation"; then
    fail "the daemonizing adapter inherited its finished wrapper generation"
  fi
  pass "session lock: a daemonizing adapter binds the continuing engine on its ready callback"
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_daemon_adapter_binds_the_continuing_process
fi

# Unbound recovery acts only while no owner is live, so a launch that arrives
# during its action must wait for the hold rather than publish underneath it.
test_unbound_recovery_holds_the_claim_through_its_action() {
  local home unbound launcher launch="$ROOT/bin/fm-session-launch.sh"
  home=$(launch_owner_home unbound-hold)
  cat > "$home/unbound" <<'SH'
#!/bin/bash
. "$FM_BIN/fm-wake-lib.sh"
fm_session_mutation_allowed fixture || exit 3
/bin/bash -c '. "$FM_BIN/fm-wake-lib.sh"; fm_session_mutation_allowed fixture-child' || exit 4
: > "$FM_HOME/authorized"
for _ in $(seq 1 300); do [ ! -e "$FM_HOME/act" ] || break; sleep 0.05; done
"$FM_BIN/fm-lock.sh" status > "$FM_HOME/at-action"
[ -e "$FM_HOME/release" ] || exit 0
fm_session_mutation_release
: > "$FM_HOME/released"
for _ in $(seq 1 300); do [ ! -e "$FM_HOME/exit" ] || break; sleep 0.05; done
SH
  chmod +x "$home/unbound"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$home/unbound" > "$home/unbound.out" 2>&1 &
  unbound=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $unbound"
  owner_fixture_wait "$home/authorized"
  FM_HOME="$home" "$launch" -- "$ROOT/bin/fm-lock.sh" > "$home/launch.out" 2>&1 &
  launcher=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $launcher"
  sleep 0.5
  kill -0 "$launcher" 2>/dev/null || fail "a launch published while unbound recovery was acting: $(cat "$home/launch.out")"
  : > "$home/act"
  wait "$unbound" || fail "unbound recovery or its descendant was refused: $(cat "$home/unbound.out")"
  assert_contains "$(cat "$home/at-action")" "lock: free" "unbound recovery acted under a live owner"
  wait "$launcher" || fail "the launch did not acquire after the unbound hold ended: $(cat "$home/launch.out")"
  assert_contains "$(cat "$home/launch.out")" "lock acquired: launch pid" "the waiting launch did not publish"

  for _ in $(seq 1 100); do
    case "$(FM_HOME="$home" "$ROOT/bin/fm-lock.sh" status)" in 'lock: stale'*) break ;; esac
    sleep 0.05
  done
  rm -f "$home/authorized" "$home/act" "$home/at-action"
  : > "$home/release"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$home/unbound" > "$home/unbound.out" 2>&1 &
  unbound=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $unbound"
  owner_fixture_wait "$home/authorized"
  : > "$home/act"
  owner_fixture_wait "$home/released"
  FM_HOME="$home" "$launch" -- "$ROOT/bin/fm-lock.sh" > "$home/launch.out" 2>&1 \
    || fail "an explicit release still blocked the launch: $(cat "$home/launch.out")"
  assert_contains "$(cat "$home/at-action")" "lock: stale" "unbound recovery acted under a live owner"
  : > "$home/exit"
  wait "$unbound" || fail "released unbound recovery failed: $(cat "$home/unbound.out")"
  pass "session lock: unbound recovery holds acquisition through its action and its descendants act within the hold"
}

assert_watcher_waits_for_shutdown_proof() {
  local home=$1 arm=$2 i
  for i in $(seq 1 300); do
    if grep -qF 'shutdown unproven for pid' "$home/arm.out"; then break; fi
    sleep 0.05
  done
  assert_grep 'Stop that watcher manually' "$home/arm.out" 'the arm did not report unproven shutdown'
  kill -TERM "$arm" || fail 'the arm exited before shutdown was proven'
  sleep 1
  kill -0 "$arm" || fail 'a follow-up signal released the shutdown claim'
  assert_absent "$home/state/.lock" 'a replacement acquired the home before shutdown was proven'
}

test_unbound_watch_arm_holds_claim_until_confirmed() {
  local mode=${1:-confirm} confirm_timeout=10 rc=0 expected_rc=1
  local home fakebin real_ln real_mv real_touch real_stat real_rm arm launcher paused_watcher i state predecessor= wake_reason=
  local request_handoff=0 child_arm claim_probe=0
  local -a arm_command
  home=$(launch_owner_home "watch-arm-$mode")
  case "$mode" in timeout|overdue) confirm_timeout=1 ;; esac
  fakebin=$(fm_fakebin "$home")
  real_ln=$(command -v ln)
  real_mv=$(command -v mv)
  real_touch=$(command -v touch)
  real_stat=$(command -v stat)
  real_rm=$(command -v rm)
  cat > "$fakebin/ln" <<'SH'
#!/bin/bash
case "${0##*/}:${!#}" in
  ln:"$FM_HOME/state/.watch.lock") phase=singleton ;;
  mv:"$FM_HOME/state/.last-watcher-beat") phase=beacon ;;
  touch:"$FM_HOME/state/.last-watcher-beat") phase=beacon ;;
  ln:"$FM_HOME/state/.watch-deliveries.lock")
    phase=
    [ ! -e "$FM_HOME/downtime-case" ] || phase=recovery
    ;;
  stat:"$FM_HOME/state/home-summary.json")
    [ ! -e "$FM_HOME/downtime-case" ] || : > "$FM_HOME/periodic-polling"
    phase=
    ;;
  rm:*/awaiting-handling)
    phase=
    [ ! -e "$FM_HOME/empty-handoff" ] || phase=handoff
    ;;
  *) phase= ;;
esac
case "${0##*/}" in
  ln) tool=$FM_REAL_LN ;;
  mv) tool=$FM_REAL_MV ;;
  touch) tool=$FM_REAL_TOUCH ;;
  stat) tool=$FM_REAL_STAT ;;
  rm) tool=$FM_REAL_RM ;;
esac
if [ "$phase" = beacon ] && [ -e "$FM_HOME/fail-periodic-beacon" ]; then
  [ "${0##*/}" != touch ] || printf 'touch\n' >> "$FM_HOME/failed-periodic-touches"
  exit 1
fi
if [ -n "$phase" ]; then
  if [ "$phase" = singleton ]; then
    printf '%s\n' "$PPID" > "$FM_HOME/initializing-watcher-pid"
  fi
  : > "$FM_HOME/watcher-$phase"
  for _ in $(seq 1 400); do
    if [ -e "$FM_HOME/allow-$phase" ]; then
      if [ "$phase" = singleton ]; then
        "$tool" "$@" || exit $?
        : > "$FM_HOME/singleton-write-finished"
        exit 0
      fi
      exec "$tool" "$@"
    fi
    sleep 0.05
  done
  exit 1
fi
exec "$tool" "$@"
SH
  chmod +x "$fakebin/ln"
  ln -s ln "$fakebin/mv"
  ln -s ln "$fakebin/touch"
  ln -s ln "$fakebin/stat"
  ln -s ln "$fakebin/rm"
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  printf 'predecessor beacon\n' > "$home/state/.last-watcher-beat"
  case "$mode" in
    handling-queued|handling-abandoned*)
      predecessor=$$
      printf 'pending:handling:fixture\n' > "$home/state/.watcher-down"
      wake_reason='check: process-event result captured: procevent:fixture:result'
      ;;
    handling-retirement)
      predecessor=$$
      printf 'pending:downtime:fixture\n' > "$home/state/.watcher-down"
      printf 'invalid retirement receipt\n' > "$home/state/demo.pr-poll-retirement"
      wake_reason='check: rejected unauthenticated PR poll retirement receipts'
      ;;
    handling-empty)
      predecessor=$$
      : > "$home/empty-handoff"
      printf 'acked:downtime:fixture\n' > "$home/state/.watcher-down"
      wake_reason='check: process-event result captured: procevent:fixture:result'
      ;;
    downtime|queued|late-queued|ordinary-retry)
      [ "$mode" != ordinary-retry ] || predecessor=$$
      [ "$mode" = late-queued ] || printf 'pending:downtime:fixture\n' > "$home/state/.watcher-down"
      if [ "$mode" = queued ]; then
        FM_HOME="$home" bash -ec '. "$1/fm-wake-lib.sh"; fm_wake_append check procevent:fixture:result "check: fixture result"' _ "$ROOT/bin" \
          || fail 'could not queue a process-event result'
      fi
      if [ "$mode" = queued ] || [ "$mode" = late-queued ]; then
        printf 'check: process-event result captured: procevent:fixture:result\n' > "$home/downtime-case"
      else
        printf 'check: rearm-resurface\n' > "$home/downtime-case"
      fi
      ;;
  esac
  case "$mode" in handling-*) request_handoff=1 ;; esac
  case "$mode" in confirm|handling-*) claim_probe=1 ;; esac
  if [ "$mode" = legacy ]; then
    rm "$home/config/session-lock-owner"
    rm "$home/state/.last-watcher-beat"
    : > "$home/allow-singleton"
    : > "$home/allow-beacon"
    : > "$home/fail-periodic-beacon"
    PATH="$fakebin:$PATH" FM_REAL_LN="$real_ln" FM_REAL_MV="$real_mv" FM_REAL_TOUCH="$real_touch" FM_REAL_STAT="$real_stat" FM_REAL_RM="$real_rm" \
      FM_HOME="$home" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$ROOT/bin/fm-watch.sh" > "$home/watcher.out" 2>&1 &
    paused_watcher=$!
    OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $paused_watcher"
    owner_fixture_wait "$home/failed-periodic-touches"
    rm "$home/fail-periodic-beacon"
    owner_fixture_wait "$home/state/.last-watcher-beat"
    kill -TERM "$paused_watcher" || fail "legacy watcher exited after the first failed beacon"
    owner_fixture_wait_for_exit "$paused_watcher"
    wait "$paused_watcher" || [ "$?" -eq 1 ] || fail "legacy watcher failed: $(cat "$home/watcher.out")"
    pass "session lock: a legacy watcher can publish after its first beacon fails"
    return
  fi
  arm_command=("$ROOT/bin/fm-watch-arm.sh")
  if [[ "$mode" = handling-abandoned* ]]; then
    arm_command=(bash -c '
      "$1" &
      printf "%s\n" "$!" > "$FM_HOME/child-arm"
      wait "$!"
    ' _ "${arm_command[0]}")
  fi
  PATH="$fakebin:$PATH" FM_REAL_LN="$real_ln" FM_REAL_MV="$real_mv" FM_REAL_TOUCH="$real_touch" FM_REAL_STAT="$real_stat" FM_REAL_RM="$real_rm" \
    FM_HOME="$home" FM_ARM_CONFIRM_TIMEOUT="$confirm_timeout" \
    FM_WATCH_PREDECESSOR_ARM_PID="$predecessor" FM_WATCH_REQUEST_HANDOFF="$request_handoff" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "${arm_command[@]}" > "$home/arm.out" 2>&1 &
  arm=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $arm"
  if [[ "$mode" = handling-abandoned* ]]; then
    owner_fixture_wait "$home/child-arm"
    read -r child_arm < "$home/child-arm"
    OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $child_arm"
  fi
  owner_fixture_wait "$home/watcher-singleton"
  FM_HOME="$home" FM_BIN="$ROOT/bin" FM_TEST_CLAIM_PROBE="$claim_probe" "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
    : > "$FM_HOME/launch-entered"
    if [ "$FM_TEST_CLAIM_PROBE" = 1 ]; then
      . "$FM_BIN/fm-wake-lib.sh"
      fm_lock_acquire_wait "$STATE/.lock.acquire"
      : > "$FM_HOME/claim-opened"
      trap '\''fm_lock_release "$STATE/.lock.acquire"'\'' EXIT
    else
      "$FM_BIN/fm-lock.sh"
    fi
    test -e "$FM_HOME/singleton-write-finished"
    if [ -e "$FM_HOME/downtime-case" ]; then
      grep -qF -f "$FM_HOME/downtime-case" "$FM_HOME/state/.watch-deliveries.log"
    fi
    if [ -e "$FM_HOME/state/demo.pr-poll-retirement" ]; then
      grep -qF "rejected unauthenticated PR poll retirement receipts" "$FM_HOME/state/.wake-queue"
    fi
    if [ -e "$FM_HOME/empty-handoff" ]; then
      test ! -e "$FM_HOME/state/.watch.lock/awaiting-handling"
    fi
    : > "$FM_HOME/launch-published"
  ' > "$home/launch.out" 2>&1 &
  launcher=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $launcher"
  owner_fixture_wait "$home/launch-entered"
  if [ "$mode" != confirm ] && [ -z "$predecessor" ] && [ ! -e "$home/downtime-case" ]; then
    if [ "$mode" = stopped ]; then
      paused_watcher=$(cat "$home/initializing-watcher-pid")
      OWNER_RECORD_STOPPED_PID=$paused_watcher
      kill -STOP "$paused_watcher" || fail "could not suspend the initializing watcher"
    fi
    if [ "$mode" != timeout ] && [ "$mode" != overdue ]; then
      expected_rc=143
      kill -TERM "$arm" || fail "could not cancel the initializing arm"
    fi
    for i in $(seq 1 60); do
      assert_absent "$home/state/.lock" "a launch published during a $mode startup cancellation"
      sleep 0.05
    done
    if [ "$mode" = overdue ]; then
      assert_watcher_waits_for_shutdown_proof "$home" "$arm"
    fi
    : > "$home/allow-singleton"
    owner_fixture_wait "$home/launch-published"
    owner_fixture_wait_for_exit "$arm"
    wait "$arm" || rc=$?
    [ "$rc" -eq "$expected_rc" ] || fail "unexpected $mode cancellation result: $(cat "$home/arm.out")"
    owner_fixture_wait_for_exit "$launcher"
    wait "$launcher" || fail "launch acquired before the singleton writer finished after $mode"
    if [ "$mode" = stopped ]; then
      owner_fixture_wait_for_exit "$paused_watcher"
      OWNER_RECORD_STOPPED_PID=
    fi
    assert_absent "$home/watcher-beacon" "the cancelled watcher reached beacon publication"
    pass "session lock: $mode cancellation retains the claim through the singleton write"
    return
  fi
  for i in $(seq 1 20); do
    assert_absent "$home/state/.lock" "a launch published while the watcher was initializing"
    assert_absent "$home/claim-opened" "the acquisition claim opened while the watcher was initializing"
    sleep 0.05
  done
  : > "$home/allow-singleton"
  owner_fixture_wait "$home/watcher-beacon"
  FM_HOME="$home" FM_BIN="$ROOT/bin" bash -ec '
    . "$FM_BIN/fm-wake-lib.sh"
    pid=$(cat "$STATE/.watch.lock/pid")
    fm_watcher_lock_matches_pid "$STATE" "$FM_BIN/fm-watch.sh" "$pid"
  ' || fail "the initializing watcher cannot be authenticated for restart"
  for i in $(seq 1 20); do
    assert_absent "$home/state/.lock" "a launch published using the predecessor's beacon"
    assert_absent "$home/claim-opened" "the acquisition claim opened using the predecessor's beacon"
    sleep 0.05
  done
  if [[ "$mode" = late-queued || "$mode" = handling-queued || "$mode" = handling-abandoned* ]]; then
    FM_HOME="$home" bash -ec '. "$1/fm-wake-lib.sh"; fm_wake_append check procevent:fixture:result "check: fixture result"' _ "$ROOT/bin" \
      || fail 'could not queue a process-event result before readiness'
  fi
  : > "$home/allow-beacon"
  if [ "$mode" = handling-empty ]; then
    owner_fixture_wait "$home/watcher-handoff"
    for i in $(seq 1 20); do
      assert_absent "$home/claim-opened" 'the acquisition claim opened while handoff removal was blocked'
      sleep 0.05
    done
    : > "$home/allow-handoff"
  fi
  if [ -e "$home/downtime-case" ]; then
    owner_fixture_wait "$home/watcher-recovery"
    assert_absent "$home/periodic-polling" "periodic polling ran before startup recovery delivery"
    for i in $(seq 1 20); do
      assert_absent "$home/state/.lock" "a launch published before startup recovery delivery"
      sleep 0.05
    done
    : > "$home/allow-recovery"
    owner_fixture_wait "$home/launch-published"
    owner_fixture_wait_for_exit "$arm"
    wait "$arm" || fail "the watcher failed to deliver startup recovery: $(cat "$home/arm.out")"
    assert_grep "$(cat "$home/downtime-case")" "$home/arm.out" 'the arm lost the prioritized startup wake'
    owner_fixture_wait_for_exit "$launcher"
    wait "$launcher" || fail 'the launch completed before the recovery delivery was recorded'
    pass 'session lock: a launch waits for the pending startup recovery wake'
    return
  fi
  owner_fixture_wait "$home/launch-published"
  owner_fixture_wait_for_exit "$launcher"
  wait "$launcher" || fail "launch failed after watcher confirmation: $(cat "$home/launch.out")"
  for i in $(seq 1 100); do
    if grep -q '^watcher: started pid=' "$home/arm.out"; then break; fi
    sleep 0.05
  done
  grep -q '^watcher: started pid=' "$home/arm.out" || fail "arm did not confirm its watcher: $(cat "$home/arm.out")"
  if [[ "$mode" = handling-abandoned* ]]; then
    read -r paused_watcher < "$home/state/.watch.lock/pid"
    OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $paused_watcher"
    if [ "$mode" = handling-abandoned-at-release ]; then
      OWNER_RECORD_STOPPED_PID=$paused_watcher
      kill -STOP "$paused_watcher" || fail 'could not suspend the waiting successor'
    fi
    kill -KILL "$arm" || fail 'could not kill the handling caller'
    wait "$arm" 2>/dev/null || true
    if [ "$mode" = handling-abandoned-at-release ]; then
      rm "$home/state/.watch.lock/awaiting-handling"
      kill -CONT "$paused_watcher" || fail 'could not resume the waiting successor'
      OWNER_RECORD_STOPPED_PID=
    fi
    owner_fixture_wait_for_exit "$paused_watcher"
    owner_fixture_wait_for_exit "$child_arm"
    assert_absent "$home/state/.watch-deliveries.log" 'the abandoned watcher delivered without confirmation'
    assert_grep 'check: fixture result' "$home/state/.wake-queue" 'the abandoned watcher lost the queued result'
    pass 'session lock: a handling successor exits when the original caller dies'
    return
  fi
  if [ -n "$predecessor" ]; then
    if [ "$mode" = handling-empty ]; then
      assert_no_grep 'recovery-generation=' "$home/arm.out" 'the arm requested confirmation for an acknowledged generation'
      FM_HOME="$home" bash -ec '. "$1/fm-wake-lib.sh"; fm_wake_append check procevent:fixture:result "check: fixture result"' _ "$ROOT/bin" \
        || fail 'could not queue a process-event result for the ready watcher'
    else
      assert_grep 'recovery-generation=fixture' "$home/arm.out" 'the arm did not report a ready handling successor'
      for i in $(seq 1 20); do
        assert_absent "$home/state/.watch-deliveries.log" 'the handling successor delivered before handling was confirmed'
        sleep 0.05
      done
      read -r paused_watcher < "$home/state/.watch.lock/pid"
      FM_HOME="$home" "$ROOT/bin/fm-watch-arm.sh" --handling-delivered fixture --watcher-pid "$paused_watcher" \
        || fail 'could not confirm handling for the ready watcher'
    fi
    owner_fixture_wait_for_exit "$arm"
    wait "$arm" || fail 'the handling successor did not deliver its queued result'
    assert_grep "$wake_reason" "$home/arm.out" 'the handling successor lost the pending wake'
    pass "session lock: a handling successor waits for confirmation before delivering $mode"
    return
  fi
  : > "$home/fail-periodic-beacon"
  for i in $(seq 1 100); do
    if [ -f "$home/failed-periodic-touches" ] && [ "$(wc -l < "$home/failed-periodic-touches")" -ge 2 ]; then break; fi
    sleep 0.05
  done
  [ -n "$(sed -n '2p' "$home/failed-periodic-touches")" ] || fail "a failed periodic beacon ended the watcher cycle"
  paused_watcher=$(cat "$home/state/.watch.lock/pid")
  OWNER_RECORD_STOPPED_PID=$paused_watcher
  kill -STOP "$paused_watcher" || fail "could not suspend the confirmed watcher"
  kill -TERM "$arm" || fail "arm exited before the waiting launch acquired"
  sleep 7
  state=$(/bin/ps -p "$paused_watcher" -o stat= 2>/dev/null) || state=
  case "$state" in T*) ;; *) fail "the arm resumed a confirmed watcher during cancellation" ;; esac
  kill -0 "$arm" 2>/dev/null || fail "the arm exited before its confirmed watcher"
  kill -TERM "$arm" || fail "could not interrupt the arm's shutdown wait"
  owner_fixture_wait_for_exit "$arm"
  wait "$arm" || [ "$?" -eq 143 ] || fail "arm did not honor the follow-up TERM"
  kill -CONT "$paused_watcher" || fail "could not resume the confirmed watcher"
  owner_fixture_wait_for_exit "$paused_watcher"
  OWNER_RECORD_STOPPED_PID=
  pass "session lock: the acquisition claim opens after watcher startup and confirmation"
}

test_failed_watcher_lock_cannot_confirm_old_beacon() {
  local home record fakebin real_cat real_ln watcher consumer rc
  home=$(launch_owner_home failed-watcher-readiness)
  record=$(mktemp -d "$home/state/.watch.lock.owner.XXXXXX")
  fakebin=$(fm_fakebin "$home")
  real_cat=$(command -v cat)
  real_ln=$(command -v ln)
  sleep 30 &
  watcher=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $watcher"
  printf '%s\n' "$watcher" > "$record/pid"
  printf '%s\n' "$home" > "$record/fm-home"
  printf '%s\n' "$ROOT/bin/fm-watch.sh" > "$record/watcher-path"
  FM_HOME="$home" bash -ec '. "$1/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT/bin" "$watcher" \
    > "$record/pid-identity" || fail "could not record fixture watcher identity"
  printf 'predecessor beacon\n' > "$home/state/.last-watcher-beat"
  printf 'pending:downtime:fixture\n' > "$home/state/.watcher-down"
  cat > "$fakebin/cat" <<'SH'
#!/bin/bash
[ "$FM_TEST_WATCH_CONSUMER" != handling-commit ] || exec "$FM_TEST_REAL_CAT" "$@"
case "${1:-}" in
  "$FM_HOME/state/.watch.lock/pid-identity"|"$FM_TEST_WATCH_RECORD/pid-identity")
    "$FM_TEST_REAL_CAT" "$@" || exit $?
    if [[ "$FM_TEST_WATCH_CONSUMER" = *expired ]]; then
      touch -t 200001010000 "$FM_HOME/state/.last-watcher-beat"
    else
      rm -f "$FM_HOME/state/.watch.lock" "$FM_TEST_WATCH_RECORD/starting"
    fi
    ;;
  *) exec "$FM_TEST_REAL_CAT" "$@" ;;
esac
SH
  cat > "$fakebin/ln" <<'SH'
#!/bin/bash
"$FM_TEST_REAL_LN" "$@" || exit $?
if [ "$FM_TEST_WATCH_CONSUMER" = handling-commit ] && [ "${!#}" = "$FM_HOME/state/.watcher-down.lock" ]; then
  rm -f "$FM_HOME/state/.watch.lock"
fi
SH
  chmod +x "$fakebin/cat" "$fakebin/ln"
  for consumer in health handling handling-commit expired handling-expired; do
    case "$consumer" in health|handling) : > "$record/starting" ;; esac
    touch "$home/state/.last-watcher-beat"
    ln -s "$record" "$home/state/.watch.lock"
    rc=0
    PATH="$fakebin:$PATH" FM_HOME="$home" FM_TEST_WATCH_RECORD="$record" FM_TEST_REAL_CAT="$real_cat" \
      FM_TEST_REAL_LN="$real_ln" FM_TEST_WATCH_CONSUMER="$consumer" \
      bash -uc '
        case "$1" in
          health|expired) . "$2/fm-wake-lib.sh"; fm_watcher_healthy "$STATE" "$2/fm-watch.sh" ;;
          handling*) exec "$2/fm-watch-arm.sh" --handling-delivered fixture --watcher-pid "$3" ;;
        esac
      ' _ "$consumer" "$ROOT/bin" "$watcher" || rc=$?
    [ "$rc" -eq 1 ] || fail "$consumer accepted stale watcher readiness"
    if [[ "$consumer" = *expired ]]; then
      [ -L "$home/state/.watch.lock" ] || fail "expiry also removed the fixture watcher lock"
      rm "$home/state/.watch.lock"
    else
      [ ! -L "$home/state/.watch.lock" ] || fail "$consumer did not exercise watcher lock removal during confirmation"
    fi
  done
  assert_equals pending:downtime:fixture "$(cat "$home/state/.watcher-down")" \
    'the failed watch startup advanced recovery handling'
  kill "$watcher"
  wait "$watcher" 2>/dev/null || true
  pass "session lock: watcher readiness rejects a vanished initializing lock"
}

test_bound_watcher_keeps_verified_owner() {
  local mode=$1 home fakebin owner watcher replacement
  home=$(launch_owner_home "bound-watcher-$mode")
  fakebin=$(fm_fakebin "$home")
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  cat > "$fakebin/cat" <<'SH'
#!/bin/bash
case "$1" in
  "/proc/$FM_SESSION_OWNER_PID/stat") : > "$FM_HOME/owner-token-read" ;;
  "$FM_HOME/state/.lock")
    if [ -e "$FM_HOME/owner-token-read" ] && [ ! -e "$FM_HOME/resume-watcher" ]; then
      : > "$FM_HOME/watcher-paused"
      for ((i = 0; i < 300; i++)); do
        [ ! -e "$FM_HOME/resume-watcher" ] || exec "$FM_TEST_REAL_CAT" "$@"
        sleep 0.05
      done
      exit 1
    fi ;;
esac
exec "$FM_TEST_REAL_CAT" "$@"
SH
  chmod +x "$fakebin/cat"
  FM_HOME="$home" FM_BIN="$ROOT/bin" FM_TEST_FAKEBIN="$fakebin" FM_TEST_REAL_CAT="$(command -v cat)" \
    "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
      "$FM_BIN/fm-lock.sh"
      PATH="$FM_TEST_FAKEBIN:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$FM_BIN/fm-watch.sh" > "$FM_HOME/watcher.out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/watcher-pid"
      for ((i = 0; i < 300; i++)); do
        [ ! -e "$FM_HOME/owner-exit" ] || exit 0
        sleep 0.05
      done
      exit 1
    ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/watcher-pid"
  read -r watcher < "$home/watcher-pid"
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $watcher"
  owner_fixture_wait "$home/watcher-paused"
  if [ "$mode" != live ]; then
    : > "$home/owner-exit"
    wait "$owner" || fail 'the original launch did not exit cleanly'
  fi
  if [ "$mode" = replaced ]; then
    FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
      "$FM_BIN/fm-lock.sh"
      : > "$FM_HOME/replacement-ready"
      for ((i = 0; i < 300; i++)); do
        [ ! -e "$FM_HOME/replacement-exit" ] || exit 0
        sleep 0.05
      done
      exit 1
    ' > "$home/replacement.out" 2>&1 &
    replacement=$!
    OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $replacement"
    owner_fixture_wait "$home/replacement-ready"
  fi
  : > "$home/resume-watcher"
  if [ "$mode" = live ]; then
    FM_HOME="$home" FM_BIN="$ROOT/bin" bash -ec '
      . "$FM_BIN/fm-wake-lib.sh"
      for ((i = 0; i < 200; i++)); do
        if fm_watcher_healthy "$STATE" "$FM_BIN/fm-watch.sh"; then
          [ "$FM_WATCHER_HEALTHY_PID" = "$1" ]
          exit $?
        fi
        sleep 0.05
      done
      exit 1
    ' _ "$watcher" || fail 'the watcher was not healthy under its verified live owner'
    kill -TERM "$watcher" || fail 'the healthy watcher exited early'
    owner_fixture_wait_for_exit "$watcher"
    : > "$home/owner-exit"
    wait "$owner" || fail 'the live launch did not exit cleanly'
  else
    owner_fixture_wait_for_exit "$watcher"
    assert_absent "$home/state/.last-watcher-beat" 'the watcher published under a dead or replaced launch'
    assert_absent "$home/state/.watch.lock" 'the watcher retained its singleton after losing its launch'
  fi
  if [ "$mode" = replaced ]; then
    : > "$home/replacement-exit"
    wait "$replacement" || fail 'the replacement launch did not exit cleanly'
  fi
  pass "session lock: a bound watcher checks its verified owner ($mode)"
}

test_stale_bound_arm_preserves_replacement_watcher() {
  local home fakebin owner stale_arm replacement watcher rc=0 i
  home=$(launch_owner_home stale-bound-arm)
  fakebin=$(fm_fakebin "$home")
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  cat > "$fakebin/cat" <<'SH'
#!/bin/bash
if [ "$1" = "/proc/$FM_SESSION_OWNER_PID/stat" ] && [ ! -e "$FM_HOME/arm-paused" ]; then
  "$FM_TEST_REAL_CAT" "$@" || exit "$?"
  : > "$FM_HOME/arm-paused"
  for ((i = 0; i < 300; i++)); do
    [ ! -e "$FM_HOME/resume-arm" ] || exit 0
    sleep 0.05
  done
  exit 1
fi
exec "$FM_TEST_REAL_CAT" "$@"
SH
  chmod +x "$fakebin/cat"
  FM_HOME="$home" FM_BIN="$ROOT/bin" FM_TEST_FAKEBIN="$fakebin" FM_TEST_REAL_CAT="$(command -v cat)" \
    "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
      "$FM_BIN/fm-lock.sh"
      PATH="$FM_TEST_FAKEBIN:$PATH" "$FM_BIN/fm-watch-arm.sh" --restart > "$FM_HOME/stale-arm.out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/stale-arm-pid"
      for ((i = 0; i < 300; i++)); do
        [ ! -e "$FM_HOME/owner-exit" ] || exit 0
        sleep 0.05
      done
      exit 1
    ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/stale-arm-pid"
  read -r stale_arm < "$home/stale-arm-pid"
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $stale_arm"
  owner_fixture_wait "$home/arm-paused"
  : > "$home/owner-exit"
  wait "$owner" || fail 'the original launch did not exit cleanly'

  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
    "$FM_BIN/fm-lock.sh"
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$FM_BIN/fm-watch-arm.sh" > "$FM_HOME/replacement-arm.out" 2>&1 &
    arm=$!
    trap '\''kill -TERM "$arm" 2>/dev/null || true; wait "$arm" 2>/dev/null || true'\'' EXIT
    for ((i = 0; i < 400; i++)); do
      [ ! -e "$FM_HOME/replacement-exit" ] || exit 0
      sleep 0.05
    done
    exit 1
  ' > "$home/replacement.out" 2>&1 &
  replacement=$!
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $replacement"
  for ((i = 0; i < 200; i++)); do
    grep -qs '^watcher: started pid=' "$home/replacement-arm.out" && break
    sleep 0.05
  done
  assert_grep 'watcher: started pid=' "$home/replacement-arm.out" 'the replacement did not start its watcher'
  read -r watcher < "$home/state/.watch.lock/pid"
  : > "$home/resume-arm"
  owner_fixture_wait_for_exit "$stale_arm"
  FM_HOME="$home" FM_BIN="$ROOT/bin" bash -ec '
    . "$FM_BIN/fm-wake-lib.sh"
    fm_watcher_healthy "$STATE" "$FM_BIN/fm-watch.sh"
    [ "$FM_WATCHER_HEALTHY_PID" = "$1" ]
  ' _ "$watcher" || fail 'the stale restart stopped or displaced the replacement watcher'
  : > "$home/replacement-exit"
  wait "$replacement" || rc=$?
  [ "$rc" -eq 0 ] || fail 'the replacement launch did not exit cleanly'
  pass 'session lock: a stale restart cannot stop the replacement watcher'
}

test_bound_arm_waits_then_releases_before_readiness() {
  local home fakebin owner i
  home=$(launch_owner_home bound-arm-waits)
  fakebin=$(fm_fakebin "$home")
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  cat > "$fakebin/sleep" <<'SH'
#!/bin/bash
if [ "$1" = 0.1 ] && [ ! -e "$FM_HOME/release-sweep" ]; then
  : > "$FM_HOME/arm-waiting"
fi
exec "$FM_REAL_SLEEP" "$@"
SH
  cat > "$fakebin/rm" <<'SH'
#!/bin/bash
if [ "${!#}" = "$FM_HOME/state/.lock.acquire" ]; then
  : > "$FM_HOME/arm-releasing"
  for ((i = 0; i < 100; i++)); do
    [ ! -e "$FM_HOME/release-arm" ] || break
    "$FM_REAL_SLEEP" 0.05
  done
fi
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$fakebin/sleep" "$fakebin/rm"
  FM_HOME="$home" FM_BIN="$ROOT/bin" FM_FAKEBIN="$fakebin" FM_REAL_RM="$(command -v rm)" FM_REAL_SLEEP="$(command -v sleep)" \
    "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
      "$FM_BIN/fm-lock.sh"
      . "$FM_BIN/fm-wake-lib.sh"
      (
        fm_lock_try_acquire "$STATE/.lock.acquire"
        trap '\''fm_lock_release "$STATE/.lock.acquire"'\'' EXIT
        : > "$FM_HOME/sweep-holding"
        for ((i = 0; i < 300; i++)); do
          [ ! -e "$FM_HOME/release-sweep" ] || exit 0
          sleep 0.05
        done
        exit 1
      ) &
      for ((i = 0; i < 100; i++)); do
        [ ! -e "$FM_HOME/sweep-holding" ] || break
        sleep 0.05
      done
      [ -e "$FM_HOME/sweep-holding" ]
      PATH="$FM_FAKEBIN:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        "$FM_BIN/fm-watch-arm.sh" --restart > "$FM_HOME/arm.out" 2>&1 &
      arm=$!
      trap '\''kill -TERM "$arm" 2>/dev/null || true; wait "$arm" 2>/dev/null || true'\'' EXIT
      for ((i = 0; i < 300; i++)); do
        [ ! -e "$FM_HOME/owner-exit" ] || exit 0
        sleep 0.05
      done
      exit 1
    ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/arm-waiting"
  assert_absent "$home/state/.watch.lock" 'the arm started a watcher while the sweep held the claim'
  : > "$home/release-sweep"
  owner_fixture_wait "$home/arm-releasing"
  assert_no_grep 'watcher: started pid=' "$home/arm.out" 'the arm reported readiness before releasing its claim'
  : > "$home/release-arm"
  for ((i = 0; i < 100; i++)); do
    grep -qs '^watcher: started pid=' "$home/arm.out" && break
    sleep 0.05
  done
  assert_grep 'watcher: started pid=' "$home/arm.out" 'the original arm did not recover after the sweep released its claim'
  assert_absent "$home/state/.lock.acquire" 'the ready arm still held the acquisition claim'
  : > "$home/owner-exit"
  wait "$owner" || fail 'the waiting arm fixture did not exit cleanly'
  pass 'session lock: a tracked arm waits out contention and releases the claim before readiness'
}

test_bound_arm_contention_and_owner_exit() {
  local home owner arm watcher i
  home=$(launch_owner_home bound-arm-contention)
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
    "$FM_BIN/fm-lock.sh"
    . "$FM_BIN/fm-wake-lib.sh"
    export FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
    printf "pending:downtime:fixture\n" > "$STATE/.watcher-down"
    FM_WATCH_REQUEST_HANDOFF=1 "$FM_BIN/fm-watch-arm.sh" > "$FM_HOME/arm.out" 2>&1 &
    printf "%s\n" "$!" > "$FM_HOME/arm-pid"
    for ((i = 0; i < 200; i++)); do
      if grep -qs "^watcher: started pid=" "$FM_HOME/arm.out" && [ ! -L "$STATE/.lock.acquire" ]; then break; fi
      sleep 0.05
    done
    [ "$i" -lt 200 ]
    read -r watcher < "$STATE/.watch.lock/pid"
    printf "%s\n" "$watcher" > "$FM_HOME/watcher-pid"
    (
      fm_lock_try_acquire "$STATE/.lock.acquire"
      trap '\''fm_lock_release "$STATE/.lock.acquire"'\'' EXIT
      : > "$FM_HOME/claim-held"
      while [ ! -e "$FM_HOME/checks-finished" ]; do sleep 0.05; done
    ) &
    holder=$!
    trap '\''touch "$FM_HOME/checks-finished"; wait "$holder"'\'' EXIT
    for ((i = 0; i < 100; i++)); do
      [ ! -e "$FM_HOME/claim-held" ] || break
      sleep 0.05
    done
    [ -e "$FM_HOME/claim-held" ]
    rc=0
    timeout 3 "$FM_BIN/fm-watch-arm.sh" --handling-delivered fixture --watcher-pid "$watcher" > "$FM_HOME/confirm.out" 2>&1 || rc=$?
    [ "$rc" = 75 ]
    [ "$(cat "$STATE/.watcher-down")" = announced:downtime:fixture ]
    [ "$(cat "$STATE/.watch.lock/awaiting-handling")" = "$watcher" ]
    rc=0
    FM_WATCH_ARM_CLAIM_WAIT_SECONDS=1 timeout 3 "$FM_BIN/fm-watch-arm.sh" --restart > "$FM_HOME/restart.out" 2>&1 || rc=$?
    [ "$rc" = 75 ]
    "$FM_BIN/fm-watch-arm.sh" > "$FM_HOME/attach.out" 2>&1 &
    attached=$!
    for ((i = 0; i < 100; i++)); do
      grep -qs "^watcher: attached pid=$watcher " "$FM_HOME/attach.out" && break
      sleep 0.05
    done
    kill -TERM "$attached" 2>/dev/null || true
    wait "$attached" || true
    [ "$i" -lt 100 ]
    kill -STOP "$watcher"
  ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/arm-pid"
  read -r arm < "$home/arm-pid"
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $arm"
  owner_fixture_wait "$home/watcher-pid"
  read -r watcher < "$home/watcher-pid"
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $watcher"
  OWNER_RECORD_STOPPED_PID=$watcher
  wait "$owner" || fail "bound arm did not handle contention: $(cat "$home/"{confirm,restart,attach}.out 2>/dev/null)"
  assert_grep 'acquisition claim is busy' "$home/confirm.out" 'confirmation did not report contention'
  assert_grep 'acquisition claim is busy' "$home/restart.out" 'restart did not report contention'
  kill -TERM "$arm" || fail 'the owning arm exited early'
  for ((i = 0; i < 100; i++)); do
    awk '/^ShdPnd:/ && substr($2, length($2)-3, 1) ~ /[4567cdef]/ { found=1 } END { exit !found }' "/proc/$watcher/status" && break
    sleep 0.05
  done
  [ "$i" -lt 100 ] || fail 'the arm did not forward TERM to its child after the owner exited'
  kill -CONT "$watcher"
  OWNER_RECORD_STOPPED_PID=
  owner_fixture_wait_for_exit "$watcher"
  owner_fixture_wait_for_exit "$arm"
  awk -F '\t' -v arm="arm_pid=$arm" '$1 == arm && $8 == "reason=arm-interrupted" { found=1 } END { exit !found }' \
    "$home/state/.watch-cycle-exits.log" || fail 'the ledger dropped the arm exit after owner loss'
  pass 'session lock: contention permits attachment and owner exit preserves child cleanup and its ledger row'
}

test_bound_restart_finishes_after_owner_exit() {
  local home owner watcher arm i
  home=$(launch_owner_home bound-arm-shutdown)
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
    "$FM_BIN/fm-lock.sh"
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$FM_BIN/fm-watch.sh" > "$FM_HOME/watcher.out" 2>&1 &
    printf "%s\n" "$!" > "$FM_HOME/watcher-pid"
    for ((i = 0; i < 300; i++)); do
      [ ! -e "$FM_HOME/restart" ] || break
      sleep 0.05
    done
    [ -e "$FM_HOME/restart" ]
    "$FM_BIN/fm-watch-arm.sh" --restart > "$FM_HOME/arm.out" 2>&1 &
    printf "%s\n" "$!" > "$FM_HOME/arm-pid"
    for ((i = 0; i < 300; i++)); do
      [ ! -e "$FM_HOME/owner-exit" ] || exit 0
      sleep 0.05
    done
    exit 1
  ' > "$home/owner.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/watcher-pid"
  read -r watcher < "$home/watcher-pid"
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $watcher"
  owner_fixture_wait "$home/state/.last-watcher-beat"
  kill -STOP "$watcher"
  OWNER_RECORD_STOPPED_PID=$watcher
  : > "$home/restart"
  owner_fixture_wait "$home/arm-pid"
  read -r arm < "$home/arm-pid"
  OWNER_RECORD_PIDS="$OWNER_RECORD_PIDS $arm"
  for ((i = 0; i < 80; i++)); do
    awk '/^ShdPnd:/ && substr($2, length($2)-3, 1) ~ /[4567cdef]/ { found=1 } END { exit !found }' "/proc/$watcher/status" && break
    sleep 0.05
  done
  [ "$i" -lt 80 ] || fail 'the restart did not send TERM before the owner exited'
  : > "$home/owner-exit"
  wait "$owner" || fail 'the original launch did not exit cleanly'
  owner_fixture_wait_for_exit "$watcher"
  OWNER_RECORD_STOPPED_PID=
  owner_fixture_wait_for_exit "$arm"
  FM_HOME="$home" timeout 3 "$ROOT/bin/fm-session-launch.sh" -- "$ROOT/bin/fm-lock.sh" \
    || fail 'the finished shutdown left the claim held'
  pass 'session lock: an authorized predecessor stop completes after owner exit'
}

test_away_watcher_holds_claim_across_owner_exit() {
  local mode=$1 home fakebin real_mv daemon owner old_pid launcher i
  home=$(launch_owner_home "away-watcher-claim-$mode")
  fakebin=$(fm_fakebin "$home")
  real_mv=$(command -v mv)
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json" "$home/state/.afk"
  printf 'pending:downtime:fixture\n' > "$home/state/.watcher-down"
  cat > "$fakebin/mv" <<'SH'
#!/bin/bash
if [ "${!#}" = "$FM_HOME/state/.watcher-down" ]; then
  : > "$FM_HOME/recovery-entered"
  for _ in $(seq 1 300); do
    [ ! -e "$FM_HOME/allow-recovery" ] || exec "$FM_TEST_REAL_MV" "$@"
    sleep 0.05
  done
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  cat > "$home/daemon" <<'SH'
#!/bin/bash
set -eu
. "$FM_BIN/fm-wake-lib.sh"
lock="$STATE/.supervise-daemon.lock"
fm_lock_try_acquire "$lock"
trap 'fm_lock_release "$lock"' EXIT
fm_pid_identity "$$" > "$lock/pid-identity"
printf '%s\n' "$$" > "$FM_HOME/daemon-ready"
for _ in $(seq 1 300); do
  [ ! -e "$FM_HOME/start-away-watcher" ] || break
  sleep 0.05
done
[ -e "$FM_HOME/start-away-watcher" ] || exit 1
"$FM_BIN/fm-watch.sh"
SH
  chmod +x "$fakebin/mv" "$home/daemon"
  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" FM_HOME="$home" FM_BIN="$ROOT/bin" \
    "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
      "$FM_BIN/fm-lock.sh"
      "$FM_HOME/daemon" > "$FM_HOME/daemon.out" 2>&1 &
      for _ in $(seq 1 100); do
        [ ! -e "$FM_HOME/owner-exit-requested" ] || exit 0
        sleep 0.05
      done
      exit 1
    ' &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/daemon-ready"
  read -r daemon < "$home/daemon-ready"
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $daemon"
  read -r old_pid < "$home/state/.lock"
  if [ "$mode" = before ]; then
    : > "$home/owner-exit-requested"
    owner_fixture_wait_for_exit "$owner"
    wait "$owner" || fail 'the old session did not exit cleanly'
  fi
  : > "$home/start-away-watcher"
  owner_fixture_wait "$home/recovery-entered"
  if [ "$mode" = during ]; then
    kill -0 "$old_pid" || fail 'the old session exited before watcher recovery'
    : > "$home/owner-exit-requested"
    owner_fixture_wait_for_exit "$owner"
    wait "$owner" || fail 'the old session did not exit cleanly'
  fi
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
    : > "$FM_HOME/replacement-entered"
    "$FM_BIN/fm-lock.sh"
    grep -qF "check: rearm-resurface" "$FM_HOME/state/.watch-deliveries.log"
  ' > "$home/replacement.out" 2>&1 &
  launcher=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $launcher"
  owner_fixture_wait "$home/replacement-entered"
  for i in $(seq 1 20); do
    assert_equals "$old_pid" "$(cat "$home/state/.lock")" 'a replacement published during away watcher recovery'
    sleep 0.05
  done
  : > "$home/allow-recovery"
  owner_fixture_wait_for_exit "$launcher"
  wait "$launcher" || fail "replacement failed after away watcher recovery: $(cat "$home/replacement.out")"
  assert_grep 'check: rearm-resurface' "$home/daemon.out" 'the away watcher lost the pending recovery wake'
  pass "session lock: away watcher recovery fences a replacement when the original owner exits $mode startup"
}

test_unbound_watch_restart_waits_for_predecessor() {
  local mode=${1:-slow} assertions=70 home fakebin real_mv real_mktemp real_sleep predecessor arm launcher i poll=1 reader=
  home=$(launch_owner_home "watch-restart-$mode")
  fakebin=$(fm_fakebin "$home")
  real_mv=$(command -v mv)
  real_mktemp=$(command -v mktemp)
  real_sleep=$(command -v sleep)
  cat > "$fakebin/mv" <<'SH'
#!/bin/bash
if [ "${!#}" = "$FM_HOME/state/.watcher-down" ]; then
  : > "$FM_HOME/predecessor-cleaning"
  for _ in $(seq 1 400); do
    [ ! -e "$FM_HOME/finish-cleanup" ] || exec "$FM_REAL_MV" "$@"
    sleep 0.05
  done
  exit 1
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$fakebin/mv"
  if [[ "$mode" = herdr* ]]; then
    poll=15
    reader="$fakebin/event-reader"
    cat > "$fakebin/herdr" <<'SH'
#!/bin/bash
case " $* " in
  *' session list '*) printf '{"sessions":[{"name":"fixture","socket_path":"/unused.sock"}]}\n' ;;
  *' pane get '*) printf '{"result":{"pane":{"pane_id":"pane","terminal_id":"terminal"}}}\n' ;;
  *) exit 1 ;;
esac
SH
    cat > "$reader" <<'SH'
#!/bin/bash
printf '%s\n' "$$" > "$FM_HOME/event-reader-pid"
printf '@subscribed\n'
exec sleep "$2"
SH
    chmod +x "$fakebin/herdr" "$reader"
    printf '%s\n' 'window=fixture:pane' 'backend=herdr' 'kind=ship' 'herdr_terminal_id=terminal' > "$home/state/crew.meta"
    assertions=10
  fi
  if [ "$mode" = sleep ] || [ "$mode" = herdr-fallback ] || [ "$mode" = herdr-output ]; then
    poll=15
    assertions=10
    [ "$mode" != herdr-output ] || : > "$home/refuse-open"
    cat > "$fakebin/mktemp" <<'SH'
#!/bin/bash
case "${!#}" in
  */.fm-check-output.*)
    : > "$FM_HOME/capture-refused"
    [ -e "$FM_HOME/refuse-open" ] || exit 1
    dir=$("$FM_REAL_MKTEMP" "$@") || exit 1
    mkdir "$dir/output" || exit 1
    printf '%s\n' "$dir"
    exit 0
    ;;
esac
exec "$FM_REAL_MKTEMP" "$@"
SH
    cat > "$fakebin/sleep" <<'SH'
#!/bin/bash
if [ "$1" = 15 ]; then
  printf '%s\n' "$$" > "$FM_HOME/plain-sleep-pid"
fi
exec "$FM_REAL_SLEEP" "$@"
SH
    chmod +x "$fakebin/mktemp" "$fakebin/sleep"
  fi
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  PATH="$fakebin:$PATH" FM_REAL_MV="$real_mv" FM_REAL_MKTEMP="$real_mktemp" FM_REAL_SLEEP="$real_sleep" FM_HOME="$home" FM_POLL="$poll" \
    FM_BACKEND_HERDR_EVENTS_FORCE=1 FM_BACKEND_HERDR_EVENT_READER="$reader" \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$home/predecessor.out" 2>&1 &
  predecessor=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $predecessor"
  owner_fixture_wait "$home/state/.watch.lock/pid-identity"
  for i in $(seq 1 100); do
    [ -e "$home/state/.lock.acquire" ] || break
    sleep 0.05
  done
  assert_absent "$home/state/.lock.acquire" "predecessor held its startup claim into the poll cycle"
  if [ "$mode" = herdr ]; then
    owner_fixture_wait "$home/event-reader-pid"
    reader=$(cat "$home/event-reader-pid")
    OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $reader"
    rm "$home/state/crew.meta"
  elif [ "$mode" = sleep ]; then
    owner_fixture_wait "$home/plain-sleep-pid"
    reader=$(cat "$home/plain-sleep-pid")
    OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $reader"
  elif [[ "$mode" = herdr-* ]]; then
    owner_fixture_wait "$home/plain-sleep-pid"
    [ -e "$home/capture-refused" ] || fail 'Herdr polling did not exercise the scratch setup failure'
    assert_absent "$home/event-reader-pid" 'a Herdr reader started despite failed scratch setup'
    reader=$(cat "$home/plain-sleep-pid")
    OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $reader"
    rm "$home/state/crew.meta"
  fi
  if [ "$mode" = stopped ]; then
    OWNER_RECORD_STOPPED_PID=$predecessor
    kill -STOP "$predecessor" || fail "could not suspend the predecessor"
    assertions=15
  fi
  FM_HOME="$home" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-arm.sh" --restart > "$home/arm.out" 2>&1 &
  arm=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $arm"
  owner_fixture_wait "$home/predecessor-cleaning"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- bash -ec '
    : > "$FM_HOME/launch-entered"
    "$FM_BIN/fm-lock.sh"
    : > "$FM_HOME/launch-published"
  ' > "$home/launch.out" 2>&1 &
  launcher=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $launcher"
  owner_fixture_wait "$home/launch-entered"
  if [ "$mode" = overdue ]; then
    assert_watcher_waits_for_shutdown_proof "$home" "$arm"
    assertions=10
  fi
  for i in $(seq 1 "$assertions"); do
    assert_absent "$home/state/.lock" "a launch published before the signaled predecessor finished cleanup"
    sleep 0.1
  done
  : > "$home/finish-cleanup"
  owner_fixture_wait "$home/launch-published"
  owner_fixture_wait_for_exit "$launcher"
  wait "$launcher" || fail "launch failed after the predecessor stopped"
  owner_fixture_wait_for_exit "$predecessor"
  wait "$predecessor" || [ "$?" -eq 1 ] || fail "predecessor failed to stop: $(cat "$home/predecessor.out")"
  if [ -n "$reader" ]; then
    owner_fixture_wait_for_exit "$reader"
  fi
  OWNER_RECORD_STOPPED_PID=
  if [ "$mode" = overdue ]; then
    owner_fixture_wait_for_exit "$arm"
    wait "$arm" && fail 'the overdue arm restarted the watcher'
  else
    kill -TERM "$arm" 2>/dev/null || true
    owner_fixture_wait_for_exit "$arm"
    wait "$arm" || [ "$?" -eq 143 ] || fail "restart failed after the predecessor stopped: $(cat "$home/arm.out")"
  fi
  pass "session lock: a launch waits for predecessor cleanup across a $mode watcher restart"
}

test_unbound_watch_restart_accepts_exited_zombie() {
  local mode=$1 home fakebin real_cat parent predecessor arm
  home=$(launch_owner_home "watch-zombie-$mode")
  fakebin=$(fm_fakebin "$home")
  real_cat=$(command -v cat)
  printf 'manual\n' > "$home/config/backlog-backend"
  touch "$home/state/home-summary.json"
  FM_HOME="$home" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 perl -e '
    $SIG{CHLD} = "DEFAULT";
    my $child = fork();
    die "could not fork watcher" unless defined $child;
    if (!$child) { exec @ARGV or die "could not start watcher"; }
    for (;;) { sleep 60; }
  ' "$ROOT/bin/fm-watch.sh" > "$home/predecessor.out" 2>&1 &
  parent=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $parent"
  owner_fixture_wait "$home/state/.last-watcher-beat"
  predecessor=$(cat "$home/state/.watch.lock/pid") || fail 'the predecessor did not record its PID'
  for _ in $(seq 1 100); do
    [ -e "$home/state/.lock.acquire" ] || break
    sleep 0.05
  done
  assert_absent "$home/state/.lock.acquire" 'the predecessor did not finish arming'
  if [ "$mode" = initial ]; then
    OWNER_RECORD_STOPPED_PID=$predecessor
    kill -STOP "$predecessor" || fail 'could not suspend the predecessor'
  fi
  cat > "$fakebin/cat" <<'SH'
#!/bin/bash
if [ "${1:-}" = "/proc/$FM_TEST_WATCHER_PID/stat" ]; then
  if [ ! -e "$FM_HOME/watcher-identity-read" ]; then
    : > "$FM_HOME/watcher-identity-read"
    if [ "$FM_TEST_ZOMBIE_MODE" = initial ]; then
      : > "$FM_HOME/token-probe-exercised"
      exit 1
    fi
  elif [ ! -e "$FM_HOME/token-probe-exercised" ]; then
    if [ "$FM_TEST_ZOMBIE_MODE" = transient ]; then
      : > "$FM_HOME/token-probe-exercised"
      exit 1
    fi
    kill -KILL "$FM_TEST_WATCHER_PID" || exit 1
    for _ in $(seq 1 100); do
      case "$(/bin/ps -p "$FM_TEST_WATCHER_PID" -o stat=)" in
        Z*) : > "$FM_HOME/token-probe-exercised"; break ;;
      esac
      sleep 0.02
    done
    [ -e "$FM_HOME/token-probe-exercised" ] || exit 1
    [ "$FM_TEST_ZOMBIE_MODE" != unavailable ] || exit 1
  fi
fi
exec "$FM_TEST_REAL_CAT" "$@"
SH
  chmod +x "$fakebin/cat"
  PATH="$fakebin:$PATH" FM_TEST_REAL_CAT="$real_cat" FM_TEST_WATCHER_PID="$predecessor" FM_TEST_ZOMBIE_MODE="$mode" \
    FM_HOME="$home" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-arm.sh" --restart > "$home/arm.out" 2>&1 &
  arm=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $arm"
  owner_fixture_wait "$home/token-probe-exercised"
  owner_fixture_wait_for_exit "$arm"
  wait "$arm" || fail "restart did not recognize the exited predecessor: $(cat "$home/arm.out")"
  if [ "$mode" = initial ]; then
    case "$(/bin/ps -p "$predecessor" -o stat= 2>/dev/null)" in
      ''|Z*|X*) ;;
      *) fail 'restart replaced the singleton before the predecessor exited' ;;
    esac
    OWNER_RECORD_STOPPED_PID=
  fi
  assert_grep 'check: rearm-resurface' "$home/arm.out" 'restart did not reclaim the exited watcher'
  ! grep -qF 'shutdown unproven' "$home/arm.out" || fail 'the arm reported that a zombie needed manual shutdown'
  FM_HOME="$home" "$ROOT/bin/fm-session-launch.sh" -- "$ROOT/bin/fm-lock.sh" >/dev/null \
    || fail 'the zombie still prevented publication of a new owner'
  kill -TERM "$parent"
  wait "$parent" 2>/dev/null || true
  pass "session lock: restart handles a $mode start-token read"
}

# The worker identity is readable state; only the worker's own descendants may
# use it.
test_network_worker_identity_requires_worker_ancestry() {
  local home owner rc=0
  home=$(launch_owner_home network-worker-ancestry)
  cat > "$home/worker" <<'SH'
#!/bin/bash
set -eu
"$FM_BIN/fm-lock.sh" > /dev/null
. "$FM_BIN/fm-wake-lib.sh"
. "$FM_BIN/fm-session-lock-lib.sh"
fm_lock_try_acquire "$STATE/.lock.acquire" startup-network
fm_session_lock_read "$STATE/.lock"
fm_session_owner_clear
export FM_BOOTSTRAP_NETWORK_LOCK_PID=$FM_SESSION_LOCK_PID FM_BOOTSTRAP_NETWORK_LOCK_GEN=$FM_SESSION_LOCK_GENERATION
export FM_BOOTSTRAP_NETWORK_WORKER_PID=$$ FM_BOOTSTRAP_NETWORK_WORKER_START
FM_BOOTSTRAP_NETWORK_WORKER_START=$(cat "$STATE/.lock.acquire/start")
/bin/bash -c '. "$FM_BIN/fm-wake-lib.sh"; fm_session_mutation_allowed worker-child' > "$FM_HOME/child.out" 2>&1 \
  || echo "worker child refused" >> "$FM_HOME/child.out"
: > "$FM_HOME/worker-ready"
for _ in $(seq 1 300); do [ ! -e "$FM_HOME/worker-exit" ] || break; sleep 0.05; done
SH
  cat > "$home/forger" <<'SH'
#!/bin/bash
. "$FM_BIN/fm-wake-lib.sh"
fm_session_lock_read "$STATE/.lock"
export FM_BOOTSTRAP_NETWORK_LOCK_PID=$FM_SESSION_LOCK_PID FM_BOOTSTRAP_NETWORK_LOCK_GEN=$FM_SESSION_LOCK_GENERATION
FM_BOOTSTRAP_NETWORK_WORKER_PID=$(cat "$STATE/.lock.acquire/pid")
FM_BOOTSTRAP_NETWORK_WORKER_START=$(cat "$STATE/.lock.acquire/start")
export FM_BOOTSTRAP_NETWORK_WORKER_PID FM_BOOTSTRAP_NETWORK_WORKER_START
if [ "${1:-}" = git ]; then
  fm_session_sweep_git init -q "$FM_HOME/unauthorized-git"
  exit $?
fi
fm_session_mutation_allowed forged
SH
  chmod +x "$home/worker" "$home/forger"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$ROOT/bin/fm-session-launch.sh" -- "$home/worker" > "$home/worker.out" 2>&1 &
  owner=$!
  OWNER_RECORD_PIDS="${OWNER_RECORD_PIDS:-} $owner"
  owner_fixture_wait "$home/worker-ready"
  if FM_HOME="$home" FM_BIN="$ROOT/bin" "$home/forger" > "$home/forger.out" 2>&1; then
    fail "a process outside the worker used the worker's readable identity"
  fi
  assert_grep 'session launch no longer owns this home' "$home/forger.out" "the forged worker identity was not fenced"
  FM_HOME="$home" FM_BIN="$ROOT/bin" "$home/forger" git || rc=$?
  [ "$rc" -eq 75 ] || fail "a Git writer with invalid sweep ancestry did not refuse"
  assert_absent "$home/unauthorized-git" "invalid sweep authority fell back to ordinary Git"
  : > "$home/worker-exit"
  wait "$owner" || fail "the worker fixture failed: $(cat "$home/worker.out")"
  [ ! -s "$home/child.out" ] || fail "the worker's own descendant was refused: $(cat "$home/child.out")"
  FM_HOME="$home" FM_BIN="$ROOT/bin" /bin/bash -ec '
    . "$FM_BIN/fm-wake-lib.sh"
    fm_session_mutation_allowed fixture-recovery
    if "$FM_HOME/forger" > "$FM_HOME/recovery-child.out" 2>&1; then exit 1; fi
    fm_session_sweep_git init -q "$FM_HOME/ordinary-git"
  ' || fail "unbound recovery was not fenced from sweep authority or ordinary Git failed"
  assert_grep 'session launch no longer owns this home' "$home/recovery-child.out" "ordinary recovery claim was accepted as a network worker"
  git -C "$home/ordinary-git" rev-parse --git-dir >/dev/null || fail "ordinary Git did not create its repository"
  pass "session lock: only descendants of a startup-network claimant can use sweep authority"
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_unbound_recovery_holds_the_claim_through_its_action
  test_unbound_watch_arm_holds_claim_until_confirmed
  test_unbound_watch_arm_holds_claim_until_confirmed signal
  test_unbound_watch_arm_holds_claim_until_confirmed timeout
  test_unbound_watch_arm_holds_claim_until_confirmed overdue
  test_unbound_watch_arm_holds_claim_until_confirmed stopped
  test_unbound_watch_arm_holds_claim_until_confirmed legacy
  test_unbound_watch_arm_holds_claim_until_confirmed downtime
  test_unbound_watch_arm_holds_claim_until_confirmed queued
  test_unbound_watch_arm_holds_claim_until_confirmed late-queued
  test_unbound_watch_arm_holds_claim_until_confirmed ordinary-retry
  test_unbound_watch_arm_holds_claim_until_confirmed handling-queued
  test_unbound_watch_arm_holds_claim_until_confirmed handling-abandoned
  test_unbound_watch_arm_holds_claim_until_confirmed handling-abandoned-at-release
  test_unbound_watch_arm_holds_claim_until_confirmed handling-retirement
  test_unbound_watch_arm_holds_claim_until_confirmed handling-empty
  test_bound_watcher_keeps_verified_owner live
  test_bound_watcher_keeps_verified_owner dead
  test_bound_watcher_keeps_verified_owner replaced
  test_stale_bound_arm_preserves_replacement_watcher
  test_bound_arm_waits_then_releases_before_readiness
  test_bound_arm_contention_and_owner_exit
  test_bound_restart_finishes_after_owner_exit
  test_away_watcher_holds_claim_across_owner_exit before
  test_away_watcher_holds_claim_across_owner_exit during
  test_failed_watcher_lock_cannot_confirm_old_beacon
  test_unbound_watch_restart_waits_for_predecessor
  test_unbound_watch_restart_waits_for_predecessor stopped
  test_unbound_watch_restart_waits_for_predecessor overdue
  test_unbound_watch_restart_waits_for_predecessor sleep
  test_unbound_watch_restart_accepts_exited_zombie exited
  test_unbound_watch_restart_accepts_exited_zombie unavailable
  test_unbound_watch_restart_accepts_exited_zombie transient
  test_unbound_watch_restart_accepts_exited_zombie initial
  if command -v jq >/dev/null 2>&1; then
    test_unbound_watch_restart_waits_for_predecessor herdr
    test_unbound_watch_restart_waits_for_predecessor herdr-fallback
    test_unbound_watch_restart_waits_for_predecessor herdr-output
  fi
  test_network_worker_identity_requires_worker_ancestry
fi
