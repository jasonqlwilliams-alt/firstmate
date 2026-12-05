#!/usr/bin/env bash
# Regression tests for cleanup endpoint and worktree-slot identity validation.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-endpoint-safety)
REAL_TMUX=$(command -v tmux || true)

make_case() {  # <name>
  local dir=$1
  mkdir -p "$TMP_ROOT/$dir/home/state" "$TMP_ROOT/$dir/home/data" \
    "$TMP_ROOT/$dir/home/config" "$TMP_ROOT/$dir/fakebin" \
    "$TMP_ROOT/$dir/worktree" "$TMP_ROOT/$dir/project"
  git init -q "$TMP_ROOT/$dir/project"
  : > "$TMP_ROOT/$dir/worktree/sentinel"
  : > "$TMP_ROOT/$dir/runtime.log"
  cat > "$TMP_ROOT/$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf 'tmux' >> "${FM_RUNTIME_LOG:?}"
printf ' <%s>' "$@" >> "${FM_RUNTIME_LOG:?}"
printf '\n' >> "${FM_RUNTIME_LOG:?}"
exit 0
SH
  cat > "$TMP_ROOT/$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse' >> "${FM_RUNTIME_LOG:?}"
printf ' <%s>' "$@" >> "${FM_RUNTIME_LOG:?}"
printf '\n' >> "${FM_RUNTIME_LOG:?}"
exit 0
SH
  chmod +x "$TMP_ROOT/$dir/fakebin/tmux" "$TMP_ROOT/$dir/fakebin/treehouse"
  printf '%s\n' "$TMP_ROOT/$dir"
}

mark_case_as_treehouse_pool() {  # <case>
  local dir=$1
  rm -rf "$dir/worktree"
  mkdir -p "$dir/pool/1"
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm pool-fixture
  git -C "$dir/project" worktree add -q --detach "$dir/pool/1/project"
  ln -s "pool/1/project" "$dir/worktree"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' \
    "$dir/pool/1/project" > "$dir/pool/treehouse-state.json"
  : > "$dir/worktree/sentinel"
}

claim_pool_slot() {  # <case> <task-id> [home]
  local dir=$1 id=$2 home=${3:-$1/home}
  printf 'task=%s\nhome=%s\n' "$id" "$home" > "$dir/pool/1/.fm-slot-owner"
}

run_case() {  # <case> <id>
  local dir=$1 id=$2
  run_teardown "$dir" "$id" --force
}

run_teardown() {  # <case> <id> [args...]
  local dir=$1 id=$2
  shift 2
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" "$@"
}

assert_refused_without_mutation() {  # <case> <id> <description>
  local dir=$1 id=$2 description=$3 rc
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "$description: teardown unexpectedly succeeded"
  assert_present "$dir/home/state/$id.meta" "$description: metadata changed before refusal"
  assert_present "$dir/worktree/sentinel" "$description: worktree changed before refusal"
  [ ! -s "$dir/runtime.log" ] || fail "$description: runtime command ran before refusal: $(cat "$dir/runtime.log")"
}

test_invalid_endpoint_records_refuse_before_mutation() {
  local dir id=endpoint-a

  dir=$(make_case missing)
  fm_write_meta "$dir/home/state/$id.meta" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "missing endpoint"

  dir=$(make_case empty)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=" "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "empty endpoint"

  dir=$(make_case malformed)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=ambient-current-window" "worktree=$dir/worktree" \
    "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "malformed endpoint"

  dir=$(make_case mismatched)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-other-task" "endpoint_task_id=other-task" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "task-mismatched endpoint"

  dir=$(make_case empty-binding)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "empty task binding"

  dir=$(make_case duplicate-binding)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  assert_refused_without_mutation "$dir" "$id" "duplicate task binding"

  pass "fm-teardown: missing, empty, malformed, ambiguous, and task-mismatched endpoints refuse before every mutation or runtime call"
}

test_control_lock_contention_refuses_before_mutation() {
  local dir id=locked-task lock holder i=0 rc
  dir=$(make_case control-lock)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  lock="$dir/home/state/.control-$id.lock"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "could not stage a held lifecycle lock"
  }
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=other-task" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown unexpectedly succeeded under lifecycle lock contention"
  assert_present "$dir/home/state/$id.meta" "contended teardown removed task metadata"
  assert_present "$dir/worktree/sentinel" "contended teardown changed the worktree"
  assert_present "$lock" "contended teardown removed another action's lock"
  [ ! -s "$dir/runtime.log" ] \
    || fail "contended teardown reached the runtime: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "another lifecycle action is already running" \
    "contended teardown should serialize before reading mutable task metadata"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "fm-teardown: a concurrent lifecycle action refuses before mutation"
}

test_non_pool_teardown_ignores_task_set_lock() {
  local dir id=non-pool-task lock ready holder i=0
  dir=$(make_case non-pool-task-set-lock)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/missing-worktree" "project=$dir/project" "kind=scout"
  lock="$dir/home/state/.task-set.lock"
  ready="$dir/task-set-lock-ready"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    : > "$ready"
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "could not stage an in-progress task publication"
  }

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "non-pool teardown was blocked by an unrelated task publication: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "non-pool teardown left task metadata"
  assert_present "$lock" "non-pool teardown removed the publisher's lock"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "fm-teardown: non-pool cleanup ignores unrelated task publication locks"
}

test_metadata_lock_serializes_destructive_cleanup() {
  local dir id=metadata-locked-task lock ready release holder teardown_pid i=0 rc
  dir=$(make_case metadata-lock)
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=isolated:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  lock="$dir/home/state/.meta-$id.lock"
  ready="$dir/meta-lock-ready"
  release="$dir/meta-lock-release"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    : > "$ready"
    while [ ! -e "$release" ]; do
      sleep 0.01
    done
  ) &
  holder=$!
  while [ ! -e "$ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "could not stage a held metadata lock"
  }

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" &
  teardown_pid=$!
  sleep 0.2
  if ! kill -0 "$teardown_pid" 2>/dev/null; then
    : > "$release"
    wait "$holder" 2>/dev/null || true
    wait "$teardown_pid" 2>/dev/null || true
    fail "teardown did not wait for the shared metadata writer lock"
  fi
  assert_present "$dir/home/state/$id.meta" "metadata-lock contention removed task metadata"
  assert_present "$dir/worktree/sentinel" "metadata-lock contention changed the worktree"
  [ ! -s "$dir/runtime.log" ] \
    || fail "metadata-lock contention reached the runtime: $(cat "$dir/runtime.log")"

  : > "$release"
  wait "$holder" || fail "metadata lock holder failed"
  wait "$teardown_pid"; rc=$?
  expect_code 0 "$rc" "teardown should complete after the metadata writer releases"
  assert_absent "$dir/home/state/$id.meta" \
    "serialized teardown left a task record that a completed writer could resurrect"
  pass "fm-teardown: destructive cleanup serializes with metadata writers"
}

test_supported_backend_endpoint_records_validate() {
  local dir id backend target
  dir=$(make_case valid-backends)
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"

  id=tmux-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$dir/worktree" "project=$dir/project"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid tmux endpoint refused"
  [ "$FM_BACKEND_VALIDATED_BACKEND:$FM_BACKEND_VALIDATED_TARGET" = "tmux:firstmate:fm-$id" ] || fail "tmux endpoint validation returned wrong identity"

  id=tmux-spaced-session
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=team work:fm-$id" "worktree=$dir/worktree" "project=$dir/project"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid tmux endpoint with a spaced session name refused"
  [ "$FM_BACKEND_VALIDATED_TARGET" = "team work:fm-$id" ] || fail "tmux validation changed the spaced session identity"

  id=herdr-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=lab:w1:p2" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=herdr" "herdr_session=lab" "herdr_workspace_id=w1" "herdr_tab_id=w1:t2" "herdr_pane_id=w1:p2"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid Herdr endpoint refused"

  id=zellij-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=lab:7" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=zellij" "zellij_session=lab" "zellij_tab_id=3" "zellij_pane_id=7"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid Zellij endpoint refused"

  id=orca-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "terminal=term-7" \
    "worktree=$dir/worktree" "project=$dir/project" "backend=orca" "orca_worktree_id=worktree-9"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid Orca endpoint refused"
  [ "$FM_BACKEND_VALIDATED_TARGET" = term-7 ] || fail "Orca validation did not select its terminal"

  id=cmux-task
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=workspace-1:surface-2" "endpoint_task_id=$id" "worktree=$dir/worktree" "project=$dir/project" \
    "backend=cmux" "cmux_workspace_id=workspace-1" "cmux_surface_id=surface-2"
  fm_backend_validate_task_endpoint "$dir/home/state/$id.meta" "$id" || fail "valid cmux endpoint refused"

  for backend in tmux herdr zellij orca cmux; do
    set +e
    fm_backend_kill "$backend" "" >/dev/null 2>&1
    target=$?
    set -e
    [ "$target" -ne 0 ] || fail "$backend generic kill accepted an empty target"
  done
  pass "cleanup identity: valid tmux, Herdr, Zellij, Orca, and cmux records validate while every empty backend target refuses"
}

test_tmux_empty_target_refuses_without_invocation() {
  local dir rc
  dir=$(make_case direct-empty)
  set +e
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_kill ""' _ "$ROOT" \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct empty tmux target unexpectedly succeeded"
  [ ! -s "$dir/runtime.log" ] || fail "direct empty tmux target invoked tmux"
  pass "tmux backend: direct empty target returns nonzero without invoking tmux"
}

test_recorded_process_identity_cleanup_is_exact() {
  local dir target_pid control_pid target_record control_record live_command
  dir=$(make_case recorded-process)
  sleep 30 &
  control_pid=$!
  sleep 30 &
  target_pid=$!
  printf '%s\n' "$control_pid" > "$dir/control.pid"
  printf '%s\n' "$target_pid" > "$dir/target.pid"
  target_record=$(cat "$dir/target.pid")
  control_record=$(cat "$dir/control.pid")
  [ "$target_record" = "$target_pid" ] && [ "$control_record" = "$control_pid" ] \
    || fail "recorded process identity changed before cleanup"
  live_command=$(ps -p "$target_record" -o comm= 2>/dev/null | tr -d '[:space:]')
  case "$live_command" in sleep) ;; *) fail "recorded target pid no longer belongs to the expected child" ;; esac
  kill -TERM "$target_record"
  wait "$target_record" 2>/dev/null || true
  kill -0 "$target_record" 2>/dev/null && fail "exact target pid survived cleanup"
  kill -0 "$control_record" 2>/dev/null || fail "independent control process was disturbed"
  kill -TERM "$control_record"
  wait "$control_record" 2>/dev/null || true
  pass "process cleanup: creation-time PID identity removes only the exact child and preserves the control child"
}

isolated_tmux_window_exists() {  # <dir> <socket> <session> <window>
  ( cd "$1" && "$REAL_TMUX" -S "$2" list-windows -t "=$3:" -F '#{window_name}' 2>/dev/null ) \
    | grep -Fqx "$4"
}

stub_case_ps() {  # <dir>
  local dir=$1 real_ps
  real_ps=$(command -v ps)
  cat > "$dir/fakebin/ps" <<SH
#!/usr/bin/env bash
if [ "\${FM_TEST_PS_BLIND:-}" = 1 ] && [ "\$*" = '-A -o pid= -o ppid=' ]; then
  exit 1
fi
if [ -n "\${FM_TEST_LAUNCH_TTY:-}" ] && [ "\$1 \$2" = '-o tty=' ]; then
  printf '%s\n' "\${FM_TEST_LAUNCH_TTY}"
  exit 0
fi
exec '$real_ps' "\$@"
SH
  chmod +x "$dir/fakebin/ps"
}

write_tmux_server_job() {  # <dir>
  cat > "$1/server-job.sh" <<'SH'
#!/usr/bin/env bash
unset TMUX TMUX_PANE
export FM_HOME="$PWD/home" FM_ROOT_OVERRIDE=$1 FM_RUNTIME_LOG="$PWD/runtime.log"
export PATH="$PWD/fakebin:$PATH" FM_TEST_TMUX_SOCKET="$PWD/dedicated.sock"
ps -o sid= -o tty= -p "$$" > server.identity
"$1/bin/fm-teardown.sh" "$2" --force > server.out 2> server.err
printf '%s\n' "$?" > server.status
SH
}

test_foreground_tmux_server_launched_cleanup() (
  local dir socket=dedicated.sock session=foreground target=fm-target control=control
  local leader_pid server_pid job_sid job_tty waited=0
  [ "$(uname -s)" = Linux ] && [ -n "$REAL_TMUX" ] || return 0
  dir=$(make_case foreground-tmux)
  cd "$dir" || exit 1
  unset TMUX TMUX_PANE
  perl -MPOSIX=setsid -e 'setsid() > 0 or die; exec @ARGV' \
    bash -c '"$@" & wait "$!"' _ "$REAL_TMUX" -f /dev/null -S "$socket" -D &
  leader_pid=$!
  trap '
    "$REAL_TMUX" -S "$socket" kill-server 2>/dev/null || kill "$leader_pid" 2>/dev/null || true
    wait "$leader_pid" 2>/dev/null || true
  ' EXIT
  while [ ! -S "$socket" ] && [ "$waited" -lt 100 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
  "$REAL_TMUX" -S "$socket" new-session -ds "$session" -n "$control" 'exec sleep 60' \
    || fail "could not start foreground tmux fixture"
  server_pid=$("$REAL_TMUX" -S "$socket" display-message -p '#{pid}')
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
cd '$dir' || exit 1
exec '$REAL_TMUX' -S '$socket' "\$@"
SH
  write_tmux_server_job "$dir"
  fm_write_meta "$dir/home/state/target.meta" \
    "window=$session:$target" "worktree=$dir/missing" "project=$dir/missing" "kind=scout"
  # shellcheck disable=SC2016
  "$REAL_TMUX" -S "$socket" new-window -d -t "$session:" -n "$target" bash -c '
    "$2" -S dedicated.sock run-shell -b -t "$TMUX_PANE" "bash \"$PWD/server-job.sh\" \"$1\" target"
    exec sleep 60
  ' _ "$ROOT" "$REAL_TMUX" || fail "could not launch teardown from the target pane"
  waited=0
  while [ ! -s server.status ] && [ "$waited" -lt 150 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_present server.status "the foreground-server job did not finish"
  read -r job_sid job_tty < server.identity
  [ "$job_sid" = "$leader_pid" ] && [ "$job_sid" != "$server_pid" ] && [ "$job_tty" = '?' ] \
    || fail "foreground run-shell did not inherit a separate headless session leader"
  expect_code 0 "$(cat server.status)" "foreground-server teardown should finish remaining cleanup"
  assert_contains "$(cat server.err)" "teardown was launched by the target tmux server" \
    "foreground-server teardown did not warn about the originating window"
  assert_absent "$dir/home/state/target.meta" "foreground-server teardown did not retire its record"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    || fail "foreground-server teardown closed its originating window"
  pass "fm-teardown: a foreground-server job leaves its originating window open"

  fm_write_meta "$dir/home/state/target.meta" \
    "window=$session:$target" "worktree=$dir/missing" "project=$dir/missing" "kind=scout"
  rm -f server.status
  "$REAL_TMUX" -S "$socket" respawn-pane -k -t "$session:$control" \
    "bash '$dir/server-job.sh' '$ROOT' target; exec sleep 60" \
    || fail "could not launch teardown from the control pane"
  waited=0
  while [ ! -s server.status ] && [ "$waited" -lt 150 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_present server.status "teardown from the control pane did not finish"
  expect_code 0 "$(cat server.status)" "teardown from the control pane should succeed"
  if isolated_tmux_window_exists "$dir" "$socket" "$session" "$target"; then
    fail "teardown kept the target when launched from a separate pane session: $(cat server.err)"
  fi
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" \
    || fail "teardown closed the control window"
  pass "fm-teardown: a different pane session can close the recorded target"
)

test_isolated_tmux_invalid_and_valid_cleanup() (
  local dir socket socket_id session target_id=target control=control target=fm-target
  local prefix_target=fm-prefix prefix_survivor=fm-prefix2 rc caller_pane window_id waited=0 control_tty real_uname
  local race child_home child changed_window server_pid job_sid job_tty client_pid client_name session_name_arg
  local duplicate_id missing_row
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }
  dir=$(make_case isolated-real)
  socket=dedicated.sock
  socket_id="$dir/$socket"
  cd "$dir" || exit 1
  unset TMUX TMUX_PANE
  trap '"$REAL_TMUX" -S "$socket" kill-server 2>/dev/null || true' EXIT
  session_name_arg='endpoint.v2 ##S,} #[blue] safety'
  session=$("$REAL_TMUX" -f /dev/null -S "$socket" new-session -dP -F '#{session_name}' \
    -s "$session_name_arg" -n "$control" 'exec sleep 180') || fail "could not start private tmux session"
  control_tty=$("$REAL_TMUX" -S "$socket" display-message -p -t "$session:$control" '#{pane_tty}')
  [ -n "$control_tty" ] || fail "test control pane has no terminal"
  window_id=$("$REAL_TMUX" -S "$socket" new-window -dP -F '#{window_id}' \
    -t "$session:" -n "$target" 'exec sleep 180')
  printf '%s\n' "$socket_id" > "$dir/socket.identity"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
set -eu
[ -z "\${TMUX:-}" ] || exit 91
[ "\${FM_TEST_TMUX_SOCKET:-}" = '$socket_id' ] || exit 92
[ "\$(cat '$dir/socket.identity')" = '$socket_id' ] || exit 93
printf 'tmux' >> "\${FM_RUNTIME_LOG:?}"
printf ' <%s>' "\$@" >> "\${FM_RUNTIME_LOG:?}"
printf '\n' >> "\${FM_RUNTIME_LOG:?}"
cd '$dir'
if [ "\${1:-}" = list-windows ]; then
  if [ "\${FM_TEST_TMUX_DIRECT_KILL:-}" != 1 ]; then
    for arg in "\$@"; do
      [ "\$arg" != -f ] || exit 1
    done
  fi
  if [ -n "\${FM_TEST_TMUX_BLANK_WINDOW:-}" ]; then
    inventory=\$('$REAL_TMUX' -S '$socket' "\$@")
    awk -v id="\$FM_TEST_TMUX_BLANK_WINDOW" '
      index(\$0, id ":") == 1 { print ""; blanked++; next }
      { print }
      END { if (blanked != 1) exit 1 }
    ' <<< "\$inventory" || exit 95
    printf '%s\n' "\$FM_TEST_TMUX_BLANK_WINDOW" > '$dir/blank-window.injected'
    exit 0
  fi
  if [ "\${FM_TEST_TMUX_MISSING_PANE_PID:-}" = 1 ]; then
    inventory=\$('$REAL_TMUX' -S '$socket' "\$@")
    pane=\$('$REAL_TMUX' -S '$socket' display-message -p -t '$window_id' '#{pane_pid}:#{pane_id}')
    pane_entry=":\$pane:"
    [[ -n "\$pane" && "\$inventory" == *"\$pane_entry"* ]] || exit 94
    missing_pid="::\${pane#*:}:"
    printf '%s\n' "\${inventory/"\$pane_entry"/"\$missing_pid"}" | tee '$dir/missing-pid.snapshot'
    exit 0
  fi
fi
if [ "\${1:-}" = if-shell ] && [ "\${4##*:}" = "\${FM_TEST_RACE_WINDOW:-}" ]; then
  case "\${FM_TEST_TMUX_RACE:-}" in
    split) '$REAL_TMUX' -S '$socket' split-window -d -t "\$4" 'exec sleep 180' ;;
    rename) '$REAL_TMUX' -S '$socket' rename-window -t "\$4" fm-renamed ;;
    move) '$REAL_TMUX' -S '$socket' move-window -s "\$4" -t relocated: ;;
    link) '$REAL_TMUX' -S '$socket' link-window -s "\$FM_TEST_TMUX_LINK_WINDOW" -t '=$session:' ;;
    session-rename) '$REAL_TMUX' -S '$socket' rename-session -t '=$session:' renamed-session ;;
  esac
fi
exec '$REAL_TMUX' -S '$socket' "\$@"
SH
  chmod +x "$dir/fakebin/tmux"
  stub_case_ps "$dir"
  real_uname=$(command -v uname)
  cat > "$dir/fakebin/uname" <<SH
#!/usr/bin/env bash
if [ "\${FM_TEST_NON_LINUX:-}" = 1 ] && [ "\${1:-}" = -s ]; then
  printf 'Darwin\n'
  exit 0
fi
exec '$real_uname' "\$@"
SH
  chmod +x "$dir/fakebin/uname"

  fm_write_meta "$dir/home/state/invalid.meta" \
    "window=" "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  set +e
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_SOCKET="$socket_id" \
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" "$TEARDOWN" invalid --force \
    > "$dir/invalid.out" 2> "$dir/invalid.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "isolated invalid endpoint unexpectedly succeeded"
  [ ! -s "$dir/runtime.log" ] || fail "isolated invalid endpoint reached tmux"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" || fail "invalid cleanup removed control window"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" || fail "invalid cleanup removed target window"

  set +e
  # shellcheck disable=SC2016 # $1 expands inside the isolated child shell.
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_SOCKET="$socket_id" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" bash -c \
    '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_kill ""' _ "$ROOT" \
    > "$dir/empty.out" 2> "$dir/empty.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "isolated direct empty target unexpectedly succeeded"
  [ ! -s "$dir/runtime.log" ] || fail "isolated direct empty target reached tmux"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" || fail "direct empty cleanup removed control window"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" || fail "direct empty cleanup removed target window"

  "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "$prefix_survivor" 'exec sleep 60'
  # shellcheck disable=SC2016 # $1 and $2 expand inside the isolated child shell.
  env -u TMUX -u TMUX_PANE FM_TEST_TMUX_DIRECT_KILL=1 FM_TEST_TMUX_SOCKET="$socket_id" FM_RUNTIME_LOG="$dir/runtime.log" \
    PATH="$dir/fakebin:$PATH" bash -c \
    '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_backend_tmux_kill "$2"' _ "$ROOT" "$session:$prefix_target"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$prefix_survivor" \
    || fail "missing exact target cleanup removed its prefix-matched neighbor"

  fm_write_meta "$dir/home/state/prefix.meta" \
    "window=$session:$prefix_target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  export FM_TEST_TMUX_SOCKET="$socket_id"
  : > "$dir/runtime.log"
  run_case "$dir" prefix > "$dir/prefix.out" 2> "$dir/prefix.err" \
    || fail "cleanup with an absent exact target failed: $(cat "$dir/prefix.err")"
  assert_contains "$(cat "$dir/prefix.err")" "cannot verify the exact window and its pane inventory" \
    "missing exact window did not produce a warning"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$prefix_survivor" \
    || fail "teardown removed the prefix-matched neighbor"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "endpoint_task_id=$target_id" \
    "worktree=$dir/nonexistent-worktree" "project=$dir/nonexistent-project" \
    "kind=scout" "mode=no-mistakes"

  : > "$dir/runtime.log"
  FM_TEST_TMUX_MISSING_PANE_PID=1 run_case "$dir" "$target_id" > "$dir/blind.out" 2> "$dir/blind.err" \
    || fail "cleanup with unreadable pane PIDs failed: $(cat "$dir/blind.err")"
  [ -s "$dir/missing-pid.snapshot" ] || fail "fixture did not remove a PID from the live tmux snapshot"
  assert_contains "$(cat "$dir/blind.err")" "cannot verify the exact window and its pane inventory" \
    "unreadable pane PIDs did not produce a warning"
  if grep -Eq '^tmux <(if-shell|kill-window)>' "$dir/runtime.log"; then
    fail "teardown requested a window close with a missing pane PID"
  fi
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    || fail "teardown closed a window with unreadable pane PIDs"
  assert_absent "$dir/home/state/$target_id.meta" "refusing the window close interrupted record cleanup"
  pass "fm-teardown: missing exact windows and unreadable pane PIDs prevent the tmux close"

  duplicate_id=$("$REAL_TMUX" -S "$socket" new-window -dP -F '#{window_id}' \
    -t "=$session:" -n "$target" 'exec sleep 60') || fail "could not stage a duplicate window"
  for missing_row in "$window_id" "$duplicate_id"; do
    fm_write_meta "$dir/home/state/$target_id.meta" \
      "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
      "project=$dir/nonexistent-project" "kind=scout"
    FM_TEST_TMUX_BLANK_WINDOW=$missing_row FM_TEST_LAUNCH_TTY=$control_tty \
      run_case "$dir" "$target_id" > "$dir/blank.out" 2> "$dir/blank.err" \
      || fail "cleanup with an unreadable window row failed: $(cat "$dir/blank.err")"
    [ "$(cat "$dir/blank-window.injected")" = "$missing_row" ] \
      || fail "fixture did not blank the intended window row"
    assert_contains "$(cat "$dir/blank.err")" "cannot verify the exact window and its pane inventory" \
      "an unreadable window row did not produce a warning"
    [ "$("$REAL_TMUX" -S "$socket" list-windows -t "=$session:" -F '#{window_name}' | grep -Fxc "$target")" = 2 ] \
      || fail "teardown closed a same-named window with an incomplete inventory"
  done
  "$REAL_TMUX" -S "$socket" kill-window -t "$duplicate_id"
  pass "fm-teardown: blank inventory rows cannot hide a same-named window"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  FM_TEST_PS_BLIND=1 run_case "$dir" "$target_id" > "$dir/ps.out" 2> "$dir/ps.err" \
    || fail "cleanup with unreadable ancestry failed: $(cat "$dir/ps.err")"
  assert_contains "$(cat "$dir/ps.err")" "cannot verify teardown caller ancestry" \
    "unreadable ancestry did not produce a warning"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    || fail "teardown closed a window with unreadable caller ancestry"
  pass "fm-teardown: unreadable caller ancestry prevents the tmux close"

  # Start as a background job from the inactive split, without tmux's
  # environment markers. The caller shell records completion before sleeping.
  cat > "$dir/caller.sh" <<'SH'
#!/usr/bin/env bash
origin=$TMUX_PANE
unset TMUX TMUX_PANE
export FM_HOME="$PWD/home" FM_ROOT_OVERRIDE=$1 FM_RUNTIME_LOG="$PWD/runtime.log"
export PATH="$PWD/fakebin:$PATH" FM_TEST_TMUX_SOCKET="$PWD/dedicated.sock"
"$1/bin/fm-teardown.sh" "$2" --force > self.out 2> self.err &
wait "$!"
printf '%s\n' "$?" > self.status
while [ ! -e reparent.start ]; do sleep 0.1; done
bash -c 'bash reparented.sh "$@" </dev/null >/dev/null 2>&1 &' _ "$1" "$2" "$$"
: > reparent.go
if [ "$(uname -s)" = Linux ]; then
  while [ ! -e server.start ]; do sleep 0.1; done
  "$3" -S dedicated.sock run-shell -b -t "$origin" "bash '$PWD/server-job.sh' '$1' '$2'"
fi
exec sleep 180
SH
  cat > "$dir/reparented.sh" <<'SH'
#!/usr/bin/env bash
while [ ! -e reparent.go ]; do sleep 0.1; done
ps -A -o pid= -o ppid= | awk -v child="$$" -v pane="$3" '
  { parent[$1] = $2 }
  END {
    for (pid = child; pid > 0; pid = parent[pid]) {
      if (pid == pane || !(pid in parent)) exit 1
    }
  }
' || exit 1
FM_TEST_NON_LINUX=1 "$1/bin/fm-teardown.sh" "$2" --force > reparent.out 2> reparent.err
printf '%s\n' "$?" > reparent.status
SH
  write_tmux_server_job "$dir"
  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  # shellcheck disable=SC2016 # $1 and $2 are arguments to the pane shell.
  caller_pane=$("$REAL_TMUX" -S "$socket" split-window -dP -F '#{pane_id}' \
    -c "$dir" -t "$window_id" bash -c '
      while [ ! -e self.start ]; do sleep 0.1; done
      exec bash caller.sh "$@"
    ' _ "$ROOT" "$target_id" "$REAL_TMUX")
  [ "$("$REAL_TMUX" -S "$socket" display-message -p -t "$caller_pane" '#{pane_active}')" = 0 ] \
    || fail "caller fixture did not start in the inactive split"
  : > "$dir/self.start"
  while [ ! -s "$dir/self.status" ] && [ "$waited" -lt 150 ]; do
    isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
      || fail "background teardown closed its own window"
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_present "$dir/self.status" "caller did not survive to record teardown completion"
  expect_code 0 "$(cat "$dir/self.status")" "background teardown should finish remaining cleanup"
  assert_contains "$(cat "$dir/self.err")" "is teardown or its ancestor" \
    "background teardown did not identify the caller pane"
  assert_absent "$dir/home/state/$target_id.meta" "protecting caller window interrupted record cleanup"
  pass "fm-teardown: a background caller in the inactive tmux pane survives and cleanup finishes"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  : > "$dir/reparent.start"
  waited=0
  while [ ! -s "$dir/reparent.status" ] && [ "$waited" -lt 150 ]; do
    isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
      || fail "reparented teardown closed its launch window"
    sleep 0.1
    waited=$((waited + 1))
  done
  assert_present "$dir/reparent.status" "reparented teardown did not finish with the pane outside its ancestry"
  expect_code 0 "$(cat "$dir/reparent.status")" "reparented teardown should finish remaining cleanup"
  assert_contains "$(cat "$dir/reparent.err")" "uses teardown's controlling terminal" \
    "reparented teardown did not identify the pane terminal"
  assert_absent "$dir/home/state/$target_id.meta" "protecting the reparented caller interrupted record cleanup"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    || fail "the reparented caller window did not survive teardown"
  pass "fm-teardown: the controlling terminal protects a reparented background caller"

  if [ "$(uname -s)" = Linux ]; then
    fm_write_meta "$dir/home/state/$target_id.meta" \
      "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
      "project=$dir/nonexistent-project" "kind=scout"
    : > "$dir/server.start"
    waited=0
    while [ ! -s "$dir/server.status" ] && [ "$waited" -lt 150 ]; do
      sleep 0.1
      waited=$((waited + 1))
    done
    assert_present "$dir/server.status" "the server-launched job did not finish"
    server_pid=$("$REAL_TMUX" -S "$socket" display-message -p '#{pid}')
    read -r job_sid job_tty < "$dir/server.identity"
    [ "$job_sid" = "$server_pid" ] && [ "$job_tty" = '?' ] \
      || fail "run-shell fixture did not inherit the tmux server's headless session"
    expect_code 0 "$(cat "$dir/server.status")" "server-launched teardown should finish remaining cleanup"
    assert_contains "$(cat "$dir/server.err")" "teardown was launched by the target tmux server" \
      "server-launched teardown did not warn about the originating window"
    assert_absent "$dir/home/state/$target_id.meta" "server-launched teardown did not retire its record"
    isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
      || fail "server-launched teardown closed its originating window"
    pass "fm-teardown: a server-launched job leaves its originating window open"
  fi

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  TMUX_PANE=$caller_pane FM_TEST_LAUNCH_TTY=$control_tty run_case "$dir" "$target_id" \
    > "$dir/marked.out" 2> "$dir/marked.err" \
    || fail "cleanup with a launch pane marker failed: $(cat "$dir/marked.err")"
  assert_contains "$(cat "$dir/marked.err")" "contains teardown's launch pane $caller_pane" \
    "teardown did not identify the launch pane marker"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    || fail "teardown closed the window containing its launch pane marker"
  pass "fm-teardown: the launch pane marker protects a pane outside caller ancestry"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  FM_TEST_TMUX_RACE=split FM_TEST_RACE_WINDOW=$window_id FM_TEST_LAUNCH_TTY=$control_tty \
    run_case "$dir" "$target_id" > "$dir/race.out" 2> "$dir/race.err" \
    || fail "cleanup with a late pane split failed: $(cat "$dir/race.err")"
  assert_contains "$(cat "$dir/race.err")" "close could not be confirmed against the verified window and pane snapshot" \
    "pane inventory change did not produce a warning"
  [ "$("$REAL_TMUX" -S "$socket" display-message -p -t "$window_id" '#{window_panes}')" = 3 ] \
    || fail "teardown closed a window whose panes changed before the close"
  pass "fm-teardown: tmux refuses a close when the verified pane inventory changes"

  "$REAL_TMUX" -S "$socket" new-session -d -s relocated -n relocated-control 'exec sleep 180'
  for race in rename move; do
    fm_write_meta "$dir/home/state/$target_id.meta" \
      "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
      "project=$dir/nonexistent-project" "kind=scout"
    FM_TEST_TMUX_RACE=$race FM_TEST_RACE_WINDOW=$window_id FM_TEST_LAUNCH_TTY=$control_tty \
      run_case "$dir" "$target_id" > "$dir/$race.out" 2> "$dir/$race.err" \
      || fail "cleanup during window $race failed: $(cat "$dir/$race.err")"
    assert_contains "$(cat "$dir/$race.err")" "close could not be confirmed against the verified window and pane snapshot" \
      "window $race did not produce a warning"
    if [ "$race" = rename ]; then
      isolated_tmux_window_exists "$dir" "$socket" "$session" fm-renamed || fail "teardown closed the renamed window"
      "$REAL_TMUX" -S "$socket" rename-window -t "$window_id" "$target"
    else
      isolated_tmux_window_exists "$dir" "$socket" relocated "$target" || fail "teardown closed the relocated window"
      "$REAL_TMUX" -S "$socket" move-window -s "relocated:$window_id" -t "=$session:"
    fi
  done
  pass "fm-teardown: tmux refuses a close after a window rename or session move"

  duplicate_id=$("$REAL_TMUX" -S "$socket" new-window -dP -F '#{window_id}' \
    -t relocated: -n "$target" 'exec sleep 180') || fail "could not stage a duplicate in the other session"
  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  FM_TEST_TMUX_RACE=link FM_TEST_RACE_WINDOW=$window_id FM_TEST_TMUX_LINK_WINDOW=$duplicate_id \
    FM_TEST_LAUNCH_TTY=$control_tty run_case "$dir" "$target_id" > "$dir/link.out" 2> "$dir/link.err" \
    || fail "cleanup during a window link failed: $(cat "$dir/link.err")"
  assert_contains "$(cat "$dir/link.err")" "close could not be confirmed against the verified window and pane snapshot" \
    "late duplicate window did not produce a warning"
  [ "$("$REAL_TMUX" -S "$socket" list-windows -t "=$session:" -F '#{window_name}' | grep -Fxc "$target")" = 2 ] \
    || fail "teardown did not preserve both same-named windows in the recorded session"
  "$REAL_TMUX" -S "$socket" unlink-window -t "=$session:$duplicate_id" \
    || fail "could not remove the late link from the recorded session"
  pass "fm-teardown: tmux refuses a close when a second exact-name window is linked before it"

  "$REAL_TMUX" -S "$socket" select-window -t "$window_id"
  mkfifo "$dir/attached.in"
  "$REAL_TMUX" -S "$socket" -C attach-session -t "=$session:" \
    < "$dir/attached.in" > "$dir/attached.out" 2> "$dir/attached.err" &
  client_pid=$!
  exec 9>"$dir/attached.in"
  waited=0
  until [ "$("$REAL_TMUX" -S "$socket" list-clients -F '#{session_name}:#{window_id}')" = "$session:$window_id" ]; do
    [ "$waited" -lt 50 ] || fail "control client did not attach to the target window"
    sleep 0.1
    waited=$((waited + 1))
  done
  client_name=$("$REAL_TMUX" -S "$socket" list-clients -F '#{client_name}')
  isolated_tmux_window_exists "$dir" "$socket" "$client_name" "$target" \
    || fail "tmux did not resolve the fixture client name to its session"
  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$client_name:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  run_case "$dir" "$target_id" > "$dir/alias.out" 2> "$dir/alias.err" \
    || fail "cleanup with a client name as its recorded session failed: $(cat "$dir/alias.err")"
  assert_contains "$(cat "$dir/alias.err")" "cannot verify the exact window and its pane inventory" \
    "client-name lookup did not report an unverifiable session"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" || fail "teardown closed a window through a client alias"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  FM_TEST_TMUX_RACE=session-rename FM_TEST_RACE_WINDOW=$window_id \
    run_case "$dir" "$target_id" > "$dir/session-rename.out" 2> "$dir/session-rename.err" \
    || fail "cleanup during a session rename failed: $(cat "$dir/session-rename.err")"
  assert_contains "$(cat "$dir/session-rename.err")" "close could not be confirmed against the verified window and pane snapshot" \
    "session rename did not produce a warning"
  [ "$("$REAL_TMUX" -S "$socket" list-clients -F '#{session_name}:#{window_id}')" = "renamed-session:$window_id" ] \
    || fail "the attached client did not retain the target after its session was renamed"
  "$REAL_TMUX" -S "$socket" rename-session -t '=renamed-session' "$session_name_arg"
  exec 9>&-
  wait "$client_pid"
  pass "fm-teardown: tmux preserves the attached window when its recorded session name is wrong or changes"

  fm_write_meta "$dir/home/state/$target_id.meta" \
    "window=$session:$target" "worktree=$dir/nonexistent-worktree" \
    "project=$dir/nonexistent-project" "kind=scout"
  FM_TEST_LAUNCH_TTY=$control_tty run_case "$dir" "$target_id" > "$dir/valid.out" 2> "$dir/valid.err" \
    || fail "isolated valid endpoint teardown failed: $(cat "$dir/valid.err")"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$target" \
    && fail "valid cleanup did not remove the exact target window"
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" \
    || fail "valid cleanup removed the independent control window"
  isolated_tmux_window_exists "$dir" "$socket" relocated "$target" \
    || fail "valid cleanup removed the same-named window in the other session"
  pass "fm-teardown: exact tmux cleanup preserves invalid and prefix-matched neighbors while removing only the recorded target"

  child_home="$dir/secondmate"
  mkdir -p "$child_home/state" "$child_home/data"
  printf 'owner\n' > "$child_home/.fm-secondmate-home"
  printf '%s\n' "- owner - fixture (home: $child_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n fm-owner 'exec sleep 180'
  fm_write_meta "$dir/home/state/owner.meta" \
    "window=$session:fm-owner" "endpoint_task_id=owner" "kind=secondmate" "mode=secondmate" \
    "home=$child_home" "worktree=$child_home" "project=$child_home" "projects=project"
  for child in changed unchanged; do
    "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "fm-$child" 'exec sleep 180'
    fm_write_meta "$child_home/state/$child.meta" \
      "window=$session:fm-$child" "endpoint_task_id=$child" "kind=scout" \
      "worktree=$dir/nonexistent-$child" "project=$dir/nonexistent-project"
  done
  changed_window=$("$REAL_TMUX" -S "$socket" display-message -p -t "$session:fm-changed" '#{window_id}')
  FM_TEST_TMUX_RACE=split FM_TEST_RACE_WINDOW=$changed_window FM_TEST_LAUNCH_TTY=$control_tty \
    run_case "$dir" owner > "$dir/forced.out" 2> "$dir/forced.err" \
    || fail "forced secondmate teardown failed: $(cat "$dir/forced.err")"
  assert_contains "$(cat "$dir/forced.err")" "tmux window $session:fm-changed close could not be confirmed" \
    "forced teardown did not warn about the changed child"
  isolated_tmux_window_exists "$dir" "$socket" "$session" fm-changed || fail "forced teardown closed the changed child"
  [ "$("$REAL_TMUX" -S "$socket" display-message -p -t "$changed_window" '#{window_panes}')" = 2 ] \
    || fail "the changed child did not retain its late split"
  if isolated_tmux_window_exists "$dir" "$socket" "$session" fm-unchanged; then
    fail "forced teardown did not close the verified child"
  fi
  isolated_tmux_window_exists "$dir" "$socket" "$session" "$control" || fail "forced teardown closed the control window"
  assert_absent "$child_home" "forced teardown left the retired secondmate home"
  pass "fm-teardown: forced cleanup preserves a changed child and closes the unchanged child"
)

test_bare_relative_origin_shares_project_lock_with_clone() {
  local dir second_project primary_lock clone_lock
  dir=$(make_case bare-relative-origin-lock)
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm lock-fixture
  mkdir -p "$dir/project/remotes"
  git clone -q --bare "$dir/project" "$dir/project/remotes/origin.git"
  git -C "$dir/project" remote add origin remotes/origin.git
  second_project="$dir/second-project"
  git clone -q "$dir/project/remotes/origin.git" "$second_project"

  primary_lock=$(FM_HOME="$dir/home" bash -c \
    '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$dir/project") \
    || fail "could not resolve the primary project's bare-origin lock"
  clone_lock=$(FM_HOME="$dir/home" bash -c \
    '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$second_project") \
    || fail "could not resolve the clone project's absolute-origin lock"
  [ "$primary_lock" = "$clone_lock" ] \
    || fail "bare and absolute forms of the same local origin resolved different project locks"

  pass "Treehouse locking resolves a bare local origin against its source project, matching the provisioned clone"
}

test_reused_pool_slot_refuses_before_touching_the_other_task() {
  local dir id=stale-task other=live-task worker rc

  dir=$(make_case slot-reuse)
  mark_case_as_treehouse_pool "$dir"
  # The reuse collision: the pool slot recorded for a finished task has already
  # been handed to another task, whose worker is live in it right now.
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  # Staged in this shell, not a command substitution: a background child of a
  # $(...) subshell does not outlive it, and the point of this worker is to be
  # alive in the slot while teardown runs.
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot a second task record still holds"
  kill -0 "$worker" 2>/dev/null || fail "teardown killed the worker holding the reused pool slot"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot a second task record still holds"
  assert_present "$dir/home/state/$other.meta" "teardown removed the live task's record"
  assert_present "$dir/home/state/$id.meta" "teardown removed the stale task's record before refusing"
  [ ! -s "$dir/runtime.log" ] \
    || fail "teardown reached the runtime on a contested pool slot: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "refusal should name the other task holding the slot"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  # The same collision recorded on a secondmate home field rather than a task
  # worktree is the same slot, and refuses the same way.
  dir=$(make_case slot-reuse-home)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "home=$dir/worktree" \
    "project=$dir/project" "kind=secondmate"
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot a secondmate home record still holds"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot a secondmate home record still holds"
  assert_present "$dir/home/state/$other.meta" "teardown removed the secondmate record"
  [ ! -s "$dir/runtime.log" ] \
    || fail "teardown reached the runtime on a slot held by a secondmate home: $(cat "$dir/runtime.log")"

  pass "fm-teardown: a pool slot named by a second task record is never returned, killed, or reset"
}

test_retire_stale_record_drops_the_unheld_copy_without_touching_the_slot() {
  local dir id=stale-task other=live-task worker rc

  dir=$(make_case slot-retire-stale)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other" "$dir/home"
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  run_teardown "$dir" "$id" --force --retire-stale-record \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "retiring a stale colliding record failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "stale-record retire killed the worker in the shared slot"
  assert_absent "$dir/home/state/$id.meta" "stale-record retire left the stale task's record"
  assert_present "$dir/home/state/$other.meta" "stale-record retire removed the live task's record"
  assert_present "$dir/worktree/sentinel" "stale-record retire reset the shared slot"
  assert_present "$dir/pool/1/.fm-slot-owner" "stale-record retire removed the live task's slot claim"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "task=$other" \
    "stale-record retire rewrote the live task's slot claim"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "stale-record retire returned the shared slot: $(cat "$dir/runtime.log")"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  : > "$dir/runtime.log"
  run_case "$dir" "$other" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of the remaining sole record after stale retire failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$other.meta" "the remaining record was not removed after stale retire"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "the remaining record did not return its slot after stale retire: $(cat "$dir/runtime.log")"

  dir=$(make_case slot-retire-stale-force-alone-still-refuses)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other" "$dir/home"
  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "--force without --retire-stale-record returned a colliding slot"
  assert_present "$dir/home/state/$id.meta" "--force alone removed the stale record"
  assert_present "$dir/worktree/sentinel" "--force alone reset the colliding slot"
  assert_contains "$(cat "$dir/stderr")" "--retire-stale-record" \
    "the collision refusal should name the supported retire flag"

  dir=$(make_case slot-retire-stale-owner-claim)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$id" "$dir/home"
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  run_teardown "$dir" "$id" --force --retire-stale-record \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "retiring a claiming dead record whose slot is occupied failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "claiming-record retire killed the worker in the shared slot"
  assert_absent "$dir/home/state/$id.meta" "claiming-record retire left the dead task's record"
  assert_present "$dir/home/state/$other.meta" "claiming-record retire removed the occupying record"
  assert_present "$dir/worktree/sentinel" "claiming-record retire reset the shared slot"
  assert_present "$dir/pool/1/.fm-slot-owner" "claiming-record retire dropped the slot claim"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "task=$other" \
    "claiming-record retire did not transfer the slot claim to the occupant"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "claiming-record retire returned the shared slot: $(cat "$dir/runtime.log")"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  dir=$(make_case slot-retire-stale-owner-claim-alive)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$id" "$dir/home"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
fm_fake_tmux_dispatch "\$@"
printf 'tmux' >> "\${FM_RUNTIME_LOG:?}"
printf ' <%s>' "\$@" >> "\${FM_RUNTIME_LOG:?}"
printf '\\n' >> "\${FM_RUNTIME_LOG:?}"
case "\${1:-}" in
  list-windows)
    case "\$*" in
      *window_id*) printf '@1 firstmate:fm-$id\\n' | fm_fake_tmux_window_ids "\$@" ;;
      *) printf 'fm-$id\\n' ;;
    esac ;;
  display-message)
    for a in "\$@"; do
      case "\$a" in
        *pane_current_command*) [[ "\${3:-}" = %1 || "\${4:-}" = @1 ]] || exit 1; printf 'claude\\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  [ "$(PATH="$dir/fakebin:$PATH" FM_RUNTIME_LOG="$dir/runtime.log" bash -c '
    . "$1"
    fm_backend_agent_state tmux "$2"
  ' _ "$ROOT/bin/fm-backend.sh" "firstmate:fm-$id")" = alive ] \
    || fail "the live claimer fixture must report a live agent"
  set +e
  run_teardown "$dir" "$id" --force --retire-stale-record \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "--retire-stale-record retired a claiming record whose agent is still alive"
  assert_present "$dir/home/state/$id.meta" "alive-claimer retire removed the claiming record"
  assert_present "$dir/worktree/sentinel" "alive-claimer retire reset the slot"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "task=$id" \
    "alive-claimer retire rewrote the live claimer's slot claim"
  assert_contains "$(cat "$dir/stderr")" "still owns the slot claim" \
    "alive-claimer refusal should say this record still holds the slot"

  dir=$(make_case slot-retire-stale-checked-out)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other" "$dir/home"
  git -C "$dir/worktree" checkout -q -b "fm/$id"
  set +e
  run_teardown "$dir" "$id" --force --retire-stale-record \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "--retire-stale-record retired a record whose copy has fm/$id checked out"
  assert_present "$dir/home/state/$id.meta" "checked-out retire removed the stale record"
  assert_present "$dir/worktree/sentinel" "checked-out retire reset the slot"
  assert_contains "$(cat "$dir/stderr")" "fm/$id" \
    "checked-out refusal should name this task's branch"

  dir=$(make_case slot-retire-stale-no-collision)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other" "$dir/other-home"
  set +e
  run_teardown "$dir" "$id" --force --retire-stale-record \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "--retire-stale-record ran without a colliding record"
  assert_present "$dir/home/state/$id.meta" "no-collision retire removed the only record"
  assert_contains "$(cat "$dir/stderr")" "not named by any other live record" \
    "no-collision refusal should send the caller to ordinary teardown"

  pass "fm-teardown --retire-stale-record drops an unheld colliding record and never returns the slot"
}

test_retire_stale_record_transfers_a_cross_home_claiming_dead_record() {
  local dir id=stranded-scout other=live-occupant second_home worker rc claim

  dir=$(make_case slot-retire-claiming-cross-home)
  mark_case_as_treehouse_pool "$dir"
  second_home="$dir/secondmate-home"
  mkdir -p "$second_home/state" "$second_home/data"
  printf '%s\n' "- mate - fixture (home: $second_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$second_home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$id" "$dir/home"
  claim=$(cat "$dir/pool/1/.fm-slot-owner")
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" --release-orphaned-slot-claim "$dir/worktree" \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "released a claim whose named owner still has a live record"
  [ "$(cat "$dir/pool/1/.fm-slot-owner")" = "$claim" ] \
    || fail "orphaned-claim release rewrote a still-live owner's claim"
  assert_contains "$(cat "$dir/stderr")" "still has a live record" \
    "orphaned-claim release should refuse a claiming record that still exists"

  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
fm_fake_tmux_dispatch "\$@"
replacement='$dir/replacement-window'
case "\${1:-}" in
  list-windows)
    if [ -f "\$replacement" ]; then
      : > '$dir/replacement-lookup'
      printf '%s\n' '@29:1:\$1:fm-$id:2147483647:%29:/dev/ttys029:|1'
    else
      : > "\$replacement"
    fi
    ;;
  if-shell|kill-window)
    rm -f -- "\$replacement"
    ;;
esac
SH
  : > "$dir/runtime.log"
  set +e
  run_teardown "$dir" "$id" --force --retire-stale-record \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "retiring a claiming dead record occupied by another home failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "cross-home claiming-record retire killed the occupying worker"
  assert_present "$dir/replacement-window" "retiring the absent owner closed a replacement with the same window name"
  assert_absent "$dir/replacement-lookup" "retiring the absent owner re-resolved its window name for closing"
  assert_absent "$dir/home/state/$id.meta" "cross-home claiming-record retire left the dead record"
  assert_present "$second_home/state/$other.meta" \
    "cross-home claiming-record retire removed the occupying home's record"
  assert_present "$dir/worktree/sentinel" "cross-home claiming-record retire reset the shared slot"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "task=$other" \
    "cross-home claiming-record retire did not transfer the claim to the occupant"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "home=" \
    "cross-home claiming-record retire wrote a claim without a home"
  grep -Fq -- "home=$second_home" "$dir/pool/1/.fm-slot-owner" \
    || fail "cross-home claiming-record retire did not name the occupant's home: $(cat "$dir/pool/1/.fm-slot-owner")"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "cross-home claiming-record retire returned the shared slot: $(cat "$dir/runtime.log")"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  pass "fm-teardown --retire-stale-record transfers a dead record's leftover claim to the live occupant"
}

test_release_orphaned_slot_claim_drops_a_claim_whose_owner_is_gone() {
  local dir id=stale-task other=live-task gone=gone-owner worker rc claim

  dir=$(make_case slot-release-orphaned-with-occupant)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$gone" "$dir/home"
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" --release-orphaned-slot-claim "$dir/worktree" \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "releasing an orphaned claim beside a live occupant failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "orphaned-claim release killed the worker in the shared slot"
  assert_present "$dir/home/state/$other.meta" \
    "orphaned-claim release removed the live occupant's record"
  assert_present "$dir/worktree/sentinel" "orphaned-claim release reset the shared slot"
  [ ! -e "$dir/pool/1/.fm-slot-owner" ] && [ ! -L "$dir/pool/1/.fm-slot-owner" ] \
    || fail "orphaned-claim release left the leftover claim: $(cat "$dir/pool/1/.fm-slot-owner" 2>/dev/null || true)"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "orphaned-claim release returned the shared slot: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$gone" \
    "orphaned-claim release should name the gone owner"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  dir=$(make_case slot-release-orphaned-owner-still-live)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$id" "$dir/home"
  claim=$(cat "$dir/pool/1/.fm-slot-owner")
  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" --release-orphaned-slot-claim "$dir/worktree" \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "released a claim whose named owner still has a live record"
  assert_present "$dir/home/state/$id.meta" \
    "live-owner refusal removed the claiming record"
  assert_present "$dir/pool/1/.fm-slot-owner" \
    "live-owner refusal removed the live owner's claim"
  [ "$(cat "$dir/pool/1/.fm-slot-owner")" = "$claim" ] \
    || fail "live-owner refusal rewrote the live owner's claim: $(cat "$dir/pool/1/.fm-slot-owner")"
  assert_present "$dir/worktree/sentinel" "live-owner refusal reset the slot"
  assert_contains "$(cat "$dir/stderr")" "still has a live record" \
    "live-owner refusal should say the named owner is not gone"

  dir=$(make_case slot-release-orphaned-absent)
  mark_case_as_treehouse_pool "$dir"
  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" --release-orphaned-slot-claim "$dir/worktree" \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "releasing an already-absent claim failed: $(cat "$dir/stderr")"
  [ ! -e "$dir/pool/1/.fm-slot-owner" ] && [ ! -L "$dir/pool/1/.fm-slot-owner" ] \
    || fail "absent-claim release created a claim file"
  assert_present "$dir/worktree/sentinel" "absent-claim release reset the slot"

  pass "fm-teardown --release-orphaned-slot-claim drops a gone owner's leftover claim and never returns the slot"
}

test_cross_home_pool_slot_collision_refuses() {
  local dir id=stale-task other=secondmate-task second_home second_project rc
  dir=$(make_case slot-reuse-cross-home)
  mark_case_as_treehouse_pool "$dir"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  second_home="$dir/secondmate-home"
  second_project="$second_home/projects/project"
  mkdir -p "$second_home/projects" "$second_home/state" "$second_home/data"
  git clone -q "$dir/project" "$second_project"
  printf '%s\n' "- mate - fixture (home: $second_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$second_home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$second_project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot held by another firstmate home"
  assert_present "$dir/home/state/$id.meta" "cross-home collision removed stale metadata"
  assert_present "$second_home/state/$other.meta" "cross-home collision removed live metadata"
  assert_present "$dir/worktree/sentinel" "cross-home collision reset the shared slot"
  [ ! -s "$dir/runtime.log" ] \
    || fail "cross-home collision reached the runtime: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "cross-home refusal should name the task holding the slot"
  pass "fm-teardown: a pool slot held by another firstmate home is never returned"
}

test_sole_slot_record_still_tears_down() {
  local dir id=sole-task worker

  dir=$(make_case slot-sole)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  # A neighbouring task on its OWN slot must not look like a collision.
  mkdir -p "$dir/other-worktree"
  fm_write_meta "$dir/home/state/neighbour.meta" \
    "window=firstmate:fm-neighbour" "endpoint_task_id=neighbour" \
    "worktree=$dir/other-worktree" "project=$dir/project" "kind=scout"
  ( cd "$dir/other-worktree" && exec sleep 30 ) &
  worker=$!

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of a task that solely holds its slot failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "uncontested teardown left the task record"
  assert_present "$dir/home/state/neighbour.meta" "uncontested teardown removed the neighbour's record"
  kill -0 "$worker" 2>/dev/null || fail "uncontested teardown killed a worker in a different slot"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "uncontested teardown did not return its own pool slot: $(cat "$dir/runtime.log")"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true
  pass "fm-teardown: a task that solely holds its slot still returns it"
}

test_recorded_endpoint_that_changed_directory_still_tears_down() (
  local dir id=moved-task socket=dedicated.sock session control_tty waited=0
  [ -n "$REAL_TMUX" ] || { echo "skip - tmux not installed"; return 0; }

  dir=$(make_case slot-endpoint-moved)
  mark_case_as_treehouse_pool "$dir"
  mkdir -p "$dir/other-directory"
  cd "$dir" || exit 1
  unset TMUX TMUX_PANE
  trap '"$REAL_TMUX" -S "$socket" kill-server 2>/dev/null || true' EXIT
  session=$("$REAL_TMUX" -f /dev/null -S "$socket" new-session -dP -F '#{session_name}' \
    -s 'firstmate\;' -n control 'exec sleep 60') \
    || fail "could not start private tmux server"
  control_tty=$("$REAL_TMUX" -S "$socket" display-message -p -t "=$session:=control" '#{pane_tty}')
  [ -n "$control_tty" ] || fail "test control pane has no terminal"
  # shellcheck disable=SC2016 # $1 is the pane shell's destination.
  "$REAL_TMUX" -S "$socket" new-window -d -t "=$session:" -n "fm-$id" -c "$dir/worktree" \
    bash -c 'cd "$1" && : > ready && exec sleep 60' _ "$dir/other-directory" \
    || fail "could not start the recorded pane"
  while [ ! -e "$dir/other-directory/ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ "$("$REAL_TMUX" -S "$socket" display-message -p -t "=$session:=fm-$id" '#{pane_current_path}')" = "$(cd "$dir/other-directory" && pwd -P)" ] \
    || fail "recorded pane did not leave its original worktree"

  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
cd '$dir' || exit 1
exec '$REAL_TMUX' -S '$socket' "\$@"
SH
  chmod +x "$dir/fakebin/tmux"
  stub_case_ps "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=$session:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  FM_TEST_LAUNCH_TTY=$control_tty run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown refused its recorded endpoint after it changed directory: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "moved-endpoint teardown left the task record"
  if isolated_tmux_window_exists "$dir" "$socket" "$session" "fm-$id"; then
    fail "moved-endpoint teardown did not close the recorded window: $(cat "$dir/stderr")"
  fi
  isolated_tmux_window_exists "$dir" "$socket" "$session" control \
    || fail "moved-endpoint teardown closed the independent control window"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "moved-endpoint teardown did not return its uncontested pool slot: $(cat "$dir/runtime.log")"

  pass "fm-teardown: an exact recorded endpoint still tears down after changing cwd outside its worktree"
)

# --- Treehouse project-lock anchoring across home layouts --------------------
#
# The lock is anchored at the local root home, so every home on this machine
# that can reach the same pool must derive the identical file. A remote parent
# binding terminates that walk at the home holding it: its parent is on another
# machine and can neither hold nor observe a lock taken here.

write_local_parent_record() {  # <home> <parent-home>
  cat > "$1/.fm-secondmate-parent" <<REC
schema=fm-secondmate-parent.v1
route=local
parent_home=$2
REC
}

write_remote_parent_record() {  # <home>
  cat > "$1/.fm-secondmate-parent" <<'REC'
schema=fm-secondmate-parent.v1
route=remote
parent_host=machine-a
REC
}

make_home() {  # <path>
  mkdir -p "$1/state" "$1/data" "$1/config" "$1/projects"
}

resolve_project_lock() {  # <home> <project>
  FM_HOME="$1" bash -c '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$2"
}

test_project_lock_anchors_at_the_local_root_across_home_layouts() {
  local dir main_home main_project local_mate remote_mate remote_child
  local main_lock mate_lock remote_lock child_lock orphan_lock rc
  dir=$(make_case project-lock-anchoring)
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm anchor-fixture

  # Main-home layout: a root home and a local secondmate beneath it.
  main_home="$dir/home"
  main_project="$main_home/projects/project"
  make_home "$main_home"
  git clone -q "$dir/project" "$main_project"
  local_mate="$dir/local-mate"
  make_home "$local_mate"
  write_local_parent_record "$local_mate" "$main_home"
  git clone -q "$dir/project" "$local_mate/projects/project"

  # Remote layout: a home seeded from another machine, plus its own local child.
  remote_mate="$dir/remote-mate"
  make_home "$remote_mate"
  write_remote_parent_record "$remote_mate"
  git clone -q "$dir/project" "$remote_mate/projects/project"
  remote_child="$dir/remote-mate-child"
  make_home "$remote_child"
  write_local_parent_record "$remote_child" "$remote_mate"
  git clone -q "$dir/project" "$remote_child/projects/project"

  main_lock=$(resolve_project_lock "$main_home" "$main_project") \
    || fail "the root home could not resolve its project lock"
  mate_lock=$(resolve_project_lock "$local_mate" "$local_mate/projects/project") \
    || fail "a local secondmate home could not resolve its project lock"
  remote_lock=$(resolve_project_lock "$remote_mate" "$remote_mate/projects/project") \
    || fail "a remote-seeded secondmate home could not resolve its project lock"
  child_lock=$(resolve_project_lock "$remote_child" "$remote_child/projects/project") \
    || fail "a local child of a remote-seeded home could not resolve its project lock"

  [ "$main_lock" = "$mate_lock" ] \
    || fail "the root home and its local secondmate derived different project locks"
  [ "$remote_lock" = "$child_lock" ] \
    || fail "a remote-seeded home and its local child derived different project locks"
  case "$remote_lock" in
    "$remote_mate/state/"*) ;;
    *) fail "a remote-seeded home anchored its project lock outside its own state: $remote_lock" ;;
  esac

  # An origin-less local-only project still resolves, keyed on its worktree top.
  git init -q "$remote_mate/projects/local-only"
  orphan_lock=$(resolve_project_lock "$remote_mate" "$remote_mate/projects/local-only") \
    || fail "an origin-less local-only project could not resolve its lock in a remote-seeded home"
  [ "$orphan_lock" != "$remote_lock" ] \
    || fail "an origin-less project shared the lock identity of an unrelated origin"

  # Everything other than a remote route still fails closed.
  printf 'schema=fm-secondmate-parent.v1\nroute=sideways\n' \
    > "$remote_child/.fm-secondmate-parent"
  set +e
  resolve_project_lock "$remote_child" "$remote_child/projects/project" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unsupported parent route resolved a project lock instead of refusing"

  pass "Treehouse project locking anchors at the local root for main-home, local-secondmate, and remote-seeded layouts"
}

test_remote_seeded_home_returns_its_uncontested_slot() {
  local dir id=remote-task rc
  dir=$(make_case remote-home-teardown)
  mark_case_as_treehouse_pool "$dir"
  write_remote_parent_record "$dir/home"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "teardown in a remote-seeded home refused its own uncontested slot: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "remote-seeded teardown left the task record"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "remote-seeded teardown did not return its own pool slot: $(cat "$dir/runtime.log")"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# remote-seeded Treehouse teardown command\n'
    printf '$ FM_HOME=%s bin/fm-teardown.sh %s --force\n' "$dir/home" "$id"
    printf 'stdout:\n'; cat "$dir/stdout"
    printf 'stderr:\n'; cat "$dir/stderr"
    printf 'exit=%s\nruntime calls:\n' "$rc"; cat "$dir/runtime.log"
    printf 'task metadata=%s\nslot sentinel=%s\n' \
      "$([ -e "$dir/home/state/$id.meta" ] && printf present || printf removed)" \
      "$([ -e "$dir/worktree/sentinel" ] && printf present || printf removed)"
  fi

  pass "fm-teardown: a remote-seeded secondmate home returns its own uncontested pool slot"
}

test_remote_seeded_home_still_refuses_a_slot_its_child_holds() {
  local dir id=remote-stale other=child-task child_home child_project rc
  dir=$(make_case remote-home-collision)
  mark_case_as_treehouse_pool "$dir"
  write_remote_parent_record "$dir/home"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  child_home="$dir/child-home"
  child_project="$child_home/projects/project"
  make_home "$child_home"
  write_local_parent_record "$child_home" "$dir/home"
  git clone -q "$dir/project" "$child_project"
  printf '%s\n' "- mate - fixture (home: $child_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$child_home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$child_project" "kind=scout"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] \
    || fail "a remote-seeded home returned a pool slot its own local child still holds"
  assert_present "$dir/home/state/$id.meta" "remote-layout collision removed stale metadata"
  assert_present "$child_home/state/$other.meta" "remote-layout collision removed live metadata"
  assert_present "$dir/worktree/sentinel" "remote-layout collision reset the shared slot"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "remote-layout refusal should name the task holding the slot"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# remote-seeded cross-home collision command\n'
    printf '$ FM_HOME=%s bin/fm-teardown.sh %s --force\n' "$dir/home" "$id"
    printf 'stderr:\n'; cat "$dir/stderr"
    printf 'exit=%s\nruntime calls=%s\n' "$rc" \
      "$([ -s "$dir/runtime.log" ] && cat "$dir/runtime.log" || printf none)"
    printf 'remote metadata=%s\nchild metadata=%s\nslot sentinel=%s\n' \
      "$([ -e "$dir/home/state/$id.meta" ] && printf preserved || printf removed)" \
      "$([ -e "$child_home/state/$other.meta" ] && printf preserved || printf removed)" \
      "$([ -e "$dir/worktree/sentinel" ] && printf preserved || printf removed)"
  fi

  pass "fm-teardown: slot ownership across a remote-seeded home and its local child still refuses"
}

test_remote_layout_homes_serialize_on_one_project_lock() {
  local dir id=remote-serialize child_home child_project lock holder rc waited=0
  dir=$(make_case remote-lock-exclusion)
  mark_case_as_treehouse_pool "$dir"
  write_remote_parent_record "$dir/home"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  child_home="$dir/child-home"
  child_project="$child_home/projects/project"
  make_home "$child_home"
  write_local_parent_record "$child_home" "$dir/home"
  git clone -q "$dir/project" "$child_project"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  # The local child takes the lock its own home derives and stays alive holding
  # it, standing in for a slot allocation running in that home right now.
  lock=$(resolve_project_lock "$child_home" "$child_project") \
    || fail "the local child could not resolve the shared project lock"
  FM_HOME="$child_home" bash -c \
    '. "$1"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; exec sleep 30' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$lock" "$dir/lock-held" &
  holder=$!
  while [ ! -e "$dir/lock-held" ] && [ "$waited" -lt 100 ]; do
    kill -0 "$holder" 2>/dev/null || break
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -e "$dir/lock-held" ] || fail "the local child never took the shared project lock"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  [ "$rc" -ne 0 ] \
    || fail "a remote-seeded home returned a pool slot while its local child held the shared lock"
  assert_present "$dir/home/state/$id.meta" "contended remote-layout teardown removed the task record"
  assert_present "$dir/worktree/sentinel" "contended remote-layout teardown reset the slot"
  [ ! -s "$dir/runtime.log" ] \
    || fail "contended remote-layout teardown reached the runtime: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "another Treehouse slot allocation or return is in progress" \
    "the refusal should name the shared project lock, not some unrelated check"

  pass "Treehouse project locking still serializes two homes across the remote-seeded boundary"
}

# The slot-reuse sequence with only ONE discoverable record: the finished task's
# worker exited, its slot was granted to another task, and that task leaves no
# record this home can enumerate. Nothing in the record scan contradicts the
# stale worktree= line, so the slot's own owner claim is the only evidence that
# it was reassigned. The slot is no longer this task's, so teardown finishes the
# task's own cleanup and leaves the slot - its worker, its copy, its claim -
# exactly as it found it.
assert_reassigned_slot_left_alone() {  # <case> <id> <other> <description>
  local dir=$1 id=$2 other=$3 description=$4
  assert_absent "$dir/home/state/$id.meta" "$description: the stale task's own record was not removed"
  assert_present "$dir/pool/1/.fm-slot-owner" "$description: another task's slot claim was removed"
  assert_contains "$(cat "$dir/pool/1/.fm-slot-owner")" "task=$other" \
    "$description: another task's slot claim was rewritten"
  assert_present "$dir/pool/1/project/.git" "$description: the reassigned slot's checkout was removed"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "$description: the reassigned slot was returned to the pool: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$other" \
    "$description: the warning should name the task the slot was reassigned to"
  assert_contains "$(cat "$dir/stderr")" "reassigned" \
    "$description: the warning should name the reassignment as the cause"
}

test_reassigned_pool_slot_finishes_own_cleanup_without_touching_the_slot() {
  local dir id=stale-task other=reassigned-task worker rc

  # Dirty slot, --force, and a live worker inside it: --force authorizes
  # discarding this task's unlanded work, which is already gone with the slot,
  # never the other task's live work.
  dir=$(make_case slot-reassigned)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$other" "$dir/other-home"
  # Staged in this shell, not a command substitution: a background child of a
  # $(...) subshell does not outlive it, and the point of this worker is to be
  # alive in the slot while teardown runs.
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e

  [ "$rc" -eq 0 ] || fail "teardown of a task whose slot was reassigned failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "teardown killed the worker holding the reassigned pool slot"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot another task had claimed"
  assert_reassigned_slot_left_alone "$dir" "$id" "$other" "dirty reassigned slot with --force"
  assert_contains "$(cat "$dir/stderr")" "$dir/other-home" \
    "the warning should name the claimant's home"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  # The same reassignment on a CLEAN slot: a landed ship task torn down without
  # --force, which is the shape of the real incident. A clean, fully landed copy
  # passes every unlanded-work check, so only the ownership determination can
  # keep this slot out of the pool; a guard keyed off dirtiness would return it
  # and destroy the live task's copy.
  dir=$(make_case slot-reassigned-clean)
  mark_case_as_treehouse_pool "$dir"
  rm -f "$dir/worktree/sentinel"
  [ -z "$(git -C "$dir/worktree" status --porcelain)" ] \
    || fail "clean-slot fixture is not clean: $(git -C "$dir/worktree" status --porcelain)"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=ship"
  claim_pool_slot "$dir" "$other" "$dir/other-home"
  ( cd "$dir/worktree" && exec sleep 30 ) &
  worker=$!

  set +e
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "teardown of a clean ship task whose slot was reassigned failed: $(cat "$dir/stderr")"
  kill -0 "$worker" 2>/dev/null || fail "teardown killed the worker holding the clean reassigned pool slot"
  assert_reassigned_slot_left_alone "$dir" "$id" "$other" "clean reassigned slot without --force"
  kill "$worker" 2>/dev/null || true
  wait "$worker" 2>/dev/null || true

  # A claim that exists but cannot be read as a claim proves nothing either way,
  # so it refuses rather than guessing the slot is still this task's.
  dir=$(make_case slot-claim-unreadable)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  printf 'not-a-claim\n' > "$dir/pool/1/.fm-slot-owner"

  set +e
  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown returned a pool slot whose claim could not be read"
  assert_present "$dir/worktree/sentinel" "teardown reset a pool slot whose claim could not be read"
  assert_present "$dir/pool/1/.fm-slot-owner" "teardown removed an unreadable slot claim"
  assert_present "$dir/home/state/$id.meta" "teardown removed the task record on an unreadable claim"
  [ ! -s "$dir/runtime.log" ] \
    || fail "teardown reached the runtime on an unreadable slot claim: $(cat "$dir/runtime.log")"
  assert_contains "$(cat "$dir/stderr")" "$dir/pool/1/.fm-slot-owner" \
    "unreadable-claim refusal should name the claim file to inspect"

  pass "fm-teardown: a pool slot claimed by another task is left alone while the task's own cleanup finishes"
}

# The two states that must never become a false refusal: the task's own claim,
# and no claim at all (a slot taken before claims existed, or already returned).
test_own_and_absent_slot_claims_still_tear_down() {
  local dir id=owned-task

  dir=$(make_case slot-claim-own)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  claim_pool_slot "$dir" "$id"

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of a task holding its own slot claim failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "own-claim teardown left the task record"
  assert_absent "$dir/pool/1/.fm-slot-owner" "own-claim teardown left its spent slot claim behind"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "own-claim teardown did not return its own pool slot: $(cat "$dir/runtime.log")"

  dir=$(make_case slot-claim-absent)
  mark_case_as_treehouse_pool "$dir"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"

  run_case "$dir" "$id" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "teardown of an unclaimed slot failed: $(cat "$dir/stderr")"
  assert_absent "$dir/home/state/$id.meta" "unclaimed-slot teardown left the task record"
  grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "unclaimed-slot teardown did not return its pool slot: $(cat "$dir/runtime.log")"

  pass "fm-teardown: a task's own slot claim, and an unclaimed slot, both still tear down"
}

test_cross_clone_pool_slot_recognized_and_exclusivity_enforced() {
  local dir id=secondmate-task other=primary-task second_home second_project rc
  dir=$(make_case slot-cross-clone-exclusivity)
  mark_case_as_treehouse_pool "$dir"
  printf 'fixture\n' > "$dir/project/tracked"
  git -C "$dir/project" add tracked
  git -C "$dir/project" -c user.name=test -c user.email=test@example.invalid commit -qm fixture
  second_home="$dir/secondmate-home"
  second_project="$second_home/projects/project"
  make_home "$second_home"
  write_local_parent_record "$second_home" "$dir/home"
  git clone -q "$dir/project" "$second_project"
  printf '%s\n' "- mate - fixture (home: $second_home; scope: test; projects: project; added 2026-01-01)" \
    > "$dir/home/data/secondmates.md"

  # 1. Cross-clone pool slot is recognized by fm_treehouse_pool_slot for $second_project.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_treehouse_pool_slot "$second_project" "$dir/worktree"
  ) || fail "fm_treehouse_pool_slot rejected a cross-clone pool slot sharing repository identity"

  # 2. Teardown from $second_home (whose project=$second_project differs in common-dir from $dir/worktree)
  # still recognizes the pool slot and refuses to return it while $dir/home's record occupies it.
  fm_write_meta "$dir/home/state/$other.meta" \
    "window=firstmate:fm-$other" "endpoint_task_id=$other" \
    "worktree=$dir/worktree" "project=$dir/project" "kind=scout"
  fm_write_meta "$second_home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$dir/worktree" "project=$second_project" "kind=scout"
  set +e
  FM_HOME="$second_home" FM_ROOT_OVERRIDE="$ROOT" \
  FM_RUNTIME_LOG="$dir/runtime.log" PATH="$dir/fakebin:$PATH" \
    "$TEARDOWN" "$id" --force > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "cross-clone teardown returned a pool slot still held by primary home"
  ! grep -Fq "treehouse <return>" "$dir/runtime.log" \
    || fail "cross-clone teardown invoked treehouse return on a collided slot: $(cat "$dir/runtime.log")"
  pass "fm-teardown: cross-clone pool slots are recognized and protected by slot exclusivity"
}

test_invalid_endpoint_records_refuse_before_mutation
test_control_lock_contention_refuses_before_mutation
test_non_pool_teardown_ignores_task_set_lock
test_metadata_lock_serializes_destructive_cleanup
test_supported_backend_endpoint_records_validate
test_tmux_empty_target_refuses_without_invocation
test_recorded_process_identity_cleanup_is_exact
test_foreground_tmux_server_launched_cleanup
test_isolated_tmux_invalid_and_valid_cleanup
test_bare_relative_origin_shares_project_lock_with_clone
test_reused_pool_slot_refuses_before_touching_the_other_task
test_retire_stale_record_drops_the_unheld_copy_without_touching_the_slot
test_retire_stale_record_transfers_a_cross_home_claiming_dead_record
test_release_orphaned_slot_claim_drops_a_claim_whose_owner_is_gone
test_cross_home_pool_slot_collision_refuses
test_sole_slot_record_still_tears_down
test_reassigned_pool_slot_finishes_own_cleanup_without_touching_the_slot
test_own_and_absent_slot_claims_still_tear_down
test_cross_clone_pool_slot_recognized_and_exclusivity_enforced
test_recorded_endpoint_that_changed_directory_still_tears_down
test_project_lock_anchors_at_the_local_root_across_home_layouts
test_remote_seeded_home_returns_its_uncontested_slot
test_remote_seeded_home_still_refuses_a_slot_its_child_holds
test_remote_layout_homes_serialize_on_one_project_lock
