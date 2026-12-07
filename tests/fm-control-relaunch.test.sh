#!/usr/bin/env bash
# fm-control.sh relaunch: the transactional replace-the-agent verb.
#
# Relaunch is the only control verb that changes durable records, so these
# tests pin the transaction itself, hermetically (stubbed session provider, no
# real agent):
#   1. A same-harness relaunch keeps every identity axis and reuses the SAME
#      endpoint and worktree - it replaces an agent, it never forks a task.
#   2. A harness switch is one ordinary relaunch: the record follows, the
#      previous harness's per-task wiring is cleared, and profile axes chosen
#      for the old harness do not silently carry to the new one.
#   3. The progress note is required where the replacement needs it, lands in
#      the instructions the replacement reads, and never rewrites a charter.
#   4. A refusal before the agent is stopped changes nothing.
#   5. A launch failure after the agent is stopped keeps the prior record,
#      reports the concrete state, and preserves the work.
#   6. fm-spawn --relaunch refuses on its own: a live agent, a contradicting
#      flag, an extra positional, or a backend that cannot prove the previous
#      agent exited.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-trace-context-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
X_LINK="$ROOT/bin/fm-x-link.sh"
TMP_ROOT=$(fm_test_tmproot fm-control-relaunch)

# The same lifecycle-modelling tmux stub as tests/fm-control.test.sh: the
# harness's exit command stops the agent, and a launch-brief literal starts the
# harness named in `becomes`.
make_tmux_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  fm_test_track_task_tmps "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  -V) printf 'tmux 3.2\n'; exit 0 ;;
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit)
          if [ -x "$D/before-exit" ]; then
            "$D/before-exit" || exit 1
          fi
          printf 'zsh' > "$D/command"
          [ ! -f "$D/exit-cwd" ] || cat "$D/exit-cwd" > "$D/cwd"
          [ -z "${FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP:-}" ] || exit 1
          ;;
        *'encode launch-brief'*|*' --auto')
          [ ! -x "$D/before-launch" ] || "$D/before-launch" || exit 1
          cat "$D/becomes" > "$D/command"
          [ -z "${FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START:-}" ] || exit 1
          ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      case "$payload" in
        'printf '*)
          pane_path=${FM_FAKE_PANE_PATH:-$PATH}
          [ ! -f "$D/path" ] || pane_path=$(cat "$D/path")
          cat "$D/cwd" > "$D/path-probe-cwd"
          ( set -C; export PATH="$pane_path"; eval "$payload" ) || exit 1
          ;;
        'cd -- '*)
          if [ ! -e "$D/refuse-cd" ]; then
            ( eval "$payload" && pwd -P ) > "$D/cwd"
            [ ! -x "$D/after-cd" ] || "$D/after-cd" || exit 1
          fi
          ;;
        'export GOTMPDIR='*)
          ( eval "$payload" && printf '%s\n' "$GOTMPDIR" ) > "$D/gotmpdir" || exit 1
          if [ -n "${FM_FAKE_TRACE_PREPARE:-}" ]; then
            : > "$FM_FAKE_TRACE_PREPARE"
            while [ ! -e "$FM_FAKE_TRACE_RELEASE" ]; do /bin/sleep 0.01; done
          fi
          ;;
        'export TRACEPARENT='*)
          [ -z "${FM_FAKE_TRACE_EXPORTED:-}" ] || : > "$FM_FAKE_TRACE_EXPORTED"
          ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*)
          if [ -n "${FM_FAKE_CWD_RACE_READY:-}" ]; then
            : > "$FM_FAKE_CWD_RACE_READY"
            /bin/sleep 1
          fi
          cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    printf '╭────╮\n│    │\n╰────╯\n'
    if [ "$(cat "$D/command")" = kimi ]; then
      printf 'Welcome to Kimi Code!\ncontext: 1%% (2k/256k)\n'
    fi
    exit 0 ;;
  list-windows)
    [ -f "$D/windows" ] || exit 0
    session=fmses
    [ ! -f "$D/session" ] || session=$(cat "$D/session")
    case "$*" in
      *window_id*) awk -v session="$session" '{ print "@" NR " " session ":" $0 }' "$D/windows" | fm_fake_tmux_window_ids "$@" ;;
      *) cat "$D/windows" ;;
    esac
    exit 0 ;;
  has-session|new-session|set-window-option) exit 0 ;;
  if-shell)
    # The guarded close (fm_backend_tmux_kill_created): window ids here are
    # "@<row>" in a single session, so translate rows into id-qualified
    # inventory lines for the shared fake.
    session=fmses
    [ ! -f "$D/session" ] || session=$(cat "$D/session")
    awk -v session="$session" '{ print "@" NR " " session ":" $0 }' "$D/windows" > "$D/windows.qualified"
    cp "$D/windows.qualified" "$D/windows.before-guard"
    fm_fake_tmux_if_shell_kill "$D/windows.qualified" "$@" || exit 1
    if ! cmp -s "$D/windows.qualified" "$D/windows.before-guard"; then
      awk -v session="$session" '{ sub("^@[0-9]+ " session ":", ""); print }' "$D/windows.qualified" > "$D/windows"
    fi
    exit 0 ;;
  kill-window)
    target=${*: -1}
    window=${target##*:=}
    awk -v target="$target" -v window="$window" '"@" NR != target && $0 != window' "$D/windows" > "$D/windows.remaining" || exit 1
    mv "$D/windows.remaining" "$D/windows"
    exit $? ;;
  new-window)
    name=
    cwd=
    session=
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        -n) name=$2; shift 2 ;;
        -c) cwd=$2; shift 2 ;;
        -t) session=${2%:}; session=${session#=}; shift 2 ;;
        -F) shift 2 ;;
        -dP|-d|-P) shift ;;
        *) shift ;;
      esac
    done
    [ -z "$name" ] || printf '%s\n' "$name" >> "$D/windows"
    [ -z "$cwd" ] || printf '%s' "$cwd" > "$D/cwd"
    [ -z "$session" ] || printf '%s\n' "$session" > "$D/session"
    awk 'END { print "@" NR }' "$D/windows"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -t ] && [ "${2:-}" = fakepane ]; then
  command_name=$(cat "$FM_FAKE_DIR/command")
  case "$command_name" in bash|zsh|sh) exit 0 ;; esac
  if [ -n "${FM_FAKE_PANE_CHILD_PID:-}" ]; then
    printf '%s %s %s %s\n' "$FM_FAKE_PANE_CHILD_PID" "$FM_FAKE_PANE_PID" "$FM_FAKE_PANE_PID" "$command_name"
  fi
  printf '%s %s %s %s\n' "$FM_FAKE_PANE_PID" "$FM_FAKE_PANE_PID" "$FM_FAKE_PANE_PID" "$command_name"
  exit 0
fi
exec /bin/ps "$@"
SH
  chmod +x "$fb/ps"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_LOCK_WAITING:-}" ] || : > "$FM_FAKE_LOCK_WAITING"
case "${1:-}" in 0.01|0.1) /bin/sleep 0.01 ;; esac
exit 0
SH
  chmod +x "$fb/sleep"
}

# new_case <name> [id] -> echoes a case dir with a live claude ship task.
new_case() {
  local id=${2:-t1} dir="$TMP_ROOT/$1-$RANDOM" tool
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  make_tmux_stub "$dir"
  for tool in claude codex opencode grok gemini pi; do
    printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/$tool"
    chmod +x "$dir/fakebin/$tool"
  done
  printf '%s\n' "$dir"
}

# add_ship_task <case-dir> <id> [harness]
add_ship_task() {
  local dir=$1 id=$2 harness=${3:-claude}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise relaunch behavior for $id.

## Firstmate spec
Preserve the task while replacing its agent process.
EOF
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=/tmp/fm-$id"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
}

run_control() {  # <case-dir> <args...>
  local dir=$1 pane_pid rc; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), and a relaunch reaches it through fm-control.sh, so this runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  if [ -n "${FM_FAKE_PANE_ARGS:-}" ]; then
    env PATH="${FM_FAKE_PANE_PATH:-$dir/fakebin:$PATH}" \
      "$(command -v python3)" -c 'import time; time.sleep(120)' "$FM_FAKE_PANE_ARGS" >/dev/null 2>&1 &
  else
    env PATH="${FM_FAKE_PANE_PATH:-$dir/fakebin:$PATH}" /bin/sleep 120 >/dev/null 2>&1 &
  fi
  pane_pid=$!
  env FM_FAKE_PANE_PID="$pane_pid" FM_FAKE_PANE_PATH="${FM_FAKE_PANE_PATH:-$dir/fakebin:$PATH}" \
    PATH="$dir/fakebin:$PATH" FM_HOME="${FM_FAKE_CONTROL_HOME:-$dir/home}" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.5 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_TEST_GIT_DELEGATE="${FM_TEST_GIT_DELEGATE:-}" FM_FAKE_GIT_FAILURE="${FM_FAKE_GIT_FAILURE:-}" \
    FM_REAL_MV="${FM_REAL_MV:-}" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL="${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" \
    FM_FAKE_META_PUBLISH_MV_FAIL="${FM_FAKE_META_PUBLISH_MV_FAIL:-}" \
    FM_FAKE_TRACE_PREPARE="${FM_FAKE_TRACE_PREPARE:-}" \
    FM_FAKE_TRACE_RELEASE="${FM_FAKE_TRACE_RELEASE:-}" \
    FM_FAKE_META_WRITER_READY="${FM_FAKE_META_WRITER_READY:-}" \
    FM_FAKE_TRACE_EXPORTED="${FM_FAKE_TRACE_EXPORTED:-}" \
    "$CONTROL" "$@" 2>&1
  rc=$?
  kill "$pane_pid" 2>/dev/null || true
  wait "$pane_pid" 2>/dev/null || true
  return "$rc"
}

run_spawn() {  # <case-dir> <args...>
  local dir=$1 pane_pid rc; shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so it runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$dir/user-home"
  env PATH="${FM_FAKE_PANE_PATH:-$dir/fakebin:$PATH}" /bin/sleep 120 >/dev/null 2>&1 &
  pane_pid=$!
  env FM_FAKE_PANE_PID="$pane_pid" FM_FAKE_PANE_PATH="${FM_FAKE_PANE_PATH:-$dir/fakebin:$PATH}" \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "$SPAWN" "$@" 2>&1
  rc=$?
  kill "$pane_pid" 2>/dev/null || true
  wait "$pane_pid" 2>/dev/null || true
  return "$rc"
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

journal_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.control-relaunch" | tail -1 | cut -d= -f2-
}

make_git_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "${FM_FAKE_GIT_FAILURE:-}:$*" in
  head:*' rev-parse --verify HEAD'|head:*' symbolic-ref -q HEAD') exit 128 ;;
  status:*' status --porcelain') exit 128 ;;
esac
exec "$FM_TEST_GIT_DELEGATE" "$@"
SH
  chmod +x "$1/fakebin/git"
}

make_mv_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" ]; then
  for path in "$@"; do
    if [ -f "$path" ] && grep -Fqx 'phase=complete' "$path"; then
      exit 1
    fi
  done
fi
if [ -n "${FM_FAKE_META_PUBLISH_MV_FAIL:-}" ]; then
  for path in "$@"; do
    [ "$path" != "$FM_FAKE_META_PUBLISH_MV_FAIL" ] || exit 1
  done
fi
source_path=
target_path=
for path in "$@"; do
  source_path=$target_path
  target_path=$path
done
if [ -n "${FM_FAKE_META_WRITER_TARGET:-}" ] \
   && [ "$target_path" = "$FM_FAKE_META_WRITER_TARGET" ] \
   && grep -q '^x_request=' "$source_path" 2>/dev/null; then
  : > "$FM_FAKE_META_WRITER_READY"
  while [ ! -e "$FM_FAKE_META_WRITER_RELEASE" ]; do /bin/sleep 0.01; done
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$1/fakebin/mv"
}

make_rm_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -n "${FM_FAKE_RM_FAIL_PATH:-}" ] && [ "$arg" = "$FM_FAKE_RM_FAIL_PATH" ]; then
    exit 1
  fi
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$1/fakebin/rm"
}

# Give a case home a real backlog carrying <id>, so the relaunch path's paired
# backlog transition (bin/fm-backlog-transition-lib.sh) is live rather than
# skipped for want of a backlog file.
seed_backlog() {  # <case-dir> <id> <queued|in_flight>
  local dir=$1 id=$2 want=$3 file="$1/home/data/backlog.md"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$file"
  tasks-axi add "$id" "relaunch fixture task" --kind ship --file "$file" >/dev/null
  [ "$want" != in_flight ] || tasks-axi start "$id" --file "$file" >/dev/null
}

backlog_state() {  # <case-dir> <id>
  tasks-axi show "$2" --file "$1/home/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

# Shadow tasks-axi so every `start` fails and every other verb is real. A
# relaunch that re-reads the row before acting never calls it; one that assumes
# it must re-run the transition trips over it.
break_tasks_axi_start() {  # <case-dir>
  local dir=$1 real
  real=$(command -v tasks-axi)
  cat > "$dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = start ]; then
  echo 'error: "start refused"' >&2
  exit 1
fi
exec "$real" "\$@"
SH
  chmod +x "$dir/fakebin/tasks-axi"
}

# --- 1. same-harness relaunch -----------------------------------------------

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint() {
  local dir id out rc gen_before gen_after tmp_before tmp_after
  tmp_before=$(mktemp -d /tmp/fm-rl1-XXXXXX) || fail "could not allocate the legacy temp root"
  FM_TEST_CLEANUP_DIRS+=("$tmp_before")
  id=${tmp_before#/tmp/fm-}
  mkdir "$tmp_before/gotmp" || fail "could not create the legacy Go temp directory"
  printf 'legacy build artifact\n' > "$tmp_before/gotmp/keep"
  dir=$(new_case same "$id")
  add_ship_task "$dir" "$id" claude
  gen_before=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" "$id")
  printf 'busy_gen=%s\n' "$gen_before" >> "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --note "stopped mid-refactor"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched $id harness=claude from=claude" "the outcome should name the transition"
  [ "$(meta_field "$dir" "$id" window)" = "fmses:fm-$id" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(meta_field "$dir" "$id" worktree)" = "$dir/wt" ] \
    || fail "the worktree must be reused, not reallocated"
  [ "$(meta_field "$dir" "$id" kind)" = ship ] || fail "kind must survive the relaunch"
  [ "$(meta_field "$dir" "$id" project)" = "$dir/proj" ] || fail "project must survive the relaunch"
  tmp_after=$(meta_field "$dir" "$id" tasktmp)
  [ -n "$tmp_after" ] && [ -d "$tmp_after/gotmp" ] && [ "$tmp_after" != "$tmp_before" ] \
    || fail "the replacement must record a fresh Go temp directory"
  assert_present "$tmp_before/gotmp/keep" "relaunch removed data from the legacy root"
  assert_grep "export GOTMPDIR=$tmp_after/gotmp" "$dir/fake/keys" \
    "the replacement pane did not receive the fresh Go temp directory"
  gen_after=$(meta_field "$dir" "$id" busy_gen)
  [ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] \
    || fail "a relaunch must arm a fresh busy generation, got '$gen_after'"
  [ "$(journal_field "$dir" "$id" phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/exit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "encode launch-brief" "$dir/fake/literal" "the replacement should have been launched"

  tmp_before=$tmp_after
  printf 'build artifact\n' > "$tmp_before/gotmp/keep"
  : > "$dir/fake/keys"
  out=$(run_control "$dir" "$id" relaunch --note "continue the refactor"); rc=$?
  expect_code 0 "$rc" "a second same-harness relaunch should succeed"$'\n'"$out"
  tmp_after=$(meta_field "$dir" "$id" tasktmp)
  [ "$tmp_after" = "$tmp_before" ] || fail "a relaunch must reuse the recorded private root"
  assert_present "$tmp_after/gotmp/keep" "the relaunch discarded the private root's contents"
  assert_grep "export GOTMPDIR=$tmp_after/gotmp" "$dir/fake/keys" \
    "the second replacement pane did not receive the recorded Go temp directory"
  pass "fm-control relaunch: a same-harness relaunch replaces the agent in the same endpoint and worktree"
}

test_relaunch_replaces_stale_task_temp_roots() {
  local dir id=rl-stale-tmp stale_root target variant out rc task_tmp
  for variant in missing symlink; do
    dir=$(new_case "temp-$variant" "$id")
    add_ship_task "$dir" "$id" claude
    stale_root="$dir/recorded-temp"
    target="$dir/other-temp"
    if [ "$variant" = symlink ]; then
      mkdir "$target"
      ln -s "$target" "$stale_root"
    fi
    printf 'tasktmp=%s\n' "$stale_root" >> "$dir/home/state/$id.meta"
    out=$(run_control "$dir" "$id" relaunch --note "continue after stale temp root"); rc=$?
    expect_code 0 "$rc" "relaunch with a $variant root should succeed: $out"
    task_tmp=$(meta_field "$dir" "$id" tasktmp)
    [ -n "$task_tmp" ] && [ "$task_tmp" != "$stale_root" ] && [ -d "$task_tmp/gotmp" ] \
      || fail "relaunch did not allocate a replacement for a $variant root"
    assert_absent "$stale_root/gotmp" "relaunch wrote beneath the $variant root"
    assert_grep "export GOTMPDIR=$task_tmp/gotmp" "$dir/fake/keys" \
      "the replacement pane did not receive the new Go temp directory"
  done
  pass "fm-control relaunch: a missing or symlinked temp root gets a fresh allocation"
}

test_relaunch_reuses_only_canonically_recorded_task_temp() {
  local dir id=rl-recorded-tmp variant parent recorded task_tmp gotmpdir expected_gotmpdir out rc
  local perl5lib perl5opt
  for variant in canonical trailing-slash racing-trailing-dot linked-parent newline-parent; do
    dir=$(new_case "$variant" "$id")
    add_ship_task "$dir" "$id" claude
    perl5lib=${PERL5LIB:-}
    perl5opt=${PERL5OPT:-}
    parent="$dir/scratch space"
    if [ "$variant" = newline-parent ]; then
      mkdir "$parent"
      parent+=$'\narchive'
    fi
    mkdir -p "$parent/task-root"
    recorded="$parent/task-root"
    case "$variant" in
      trailing-slash) recorded="$recorded/" ;;
      racing-trailing-dot)
        recorded="$recorded/."
        cat > "$dir/MoveExcludedTaskTmp.pm" <<'PL'
*CORE::GLOBAL::chdir = sub {
  my ($path) = @_;
  if (defined $path && $path eq $ENV{EXCLUDED_TASK_TMP}) {
    rename $path, "$path-moved" or die "could not move the fixture directory: $!";
  }
  return CORE::chdir($path);
};
1;
PL
        perl5lib=$dir
        perl5opt=-MMoveExcludedTaskTmp
        ;;
      linked-parent|newline-parent)
        ln -s "$parent" "$dir/tmp-link"
        recorded="$dir/tmp-link/task-root"
        ;;
    esac
    printf 'tasktmp=%s\n' "$recorded" >> "$dir/home/state/$id.meta"
    out=$(PERL5LIB="$perl5lib" PERL5OPT="$perl5opt" EXCLUDED_TASK_TMP="$parent/task-root" \
      run_control "$dir" "$id" relaunch --note "continue after temp root recovery"); rc=$?
    expect_code 0 "$rc" "relaunch with a $variant temp root should succeed: $out"
    task_tmp=$(meta_field "$dir" "$id" tasktmp)
    if [ "$variant" = canonical ]; then
      [ "$task_tmp" = "$recorded" ] || fail "relaunch rewrote the recorded spelling of the temp root"
      expected_gotmpdir="$parent/task-root/gotmp"
      assert_present "$expected_gotmpdir" "relaunch did not reuse the canonical private root"
    else
      case "$task_tmp" in
        /tmp/fm-"$id"+*) ;;
        *) fail "relaunch must record a fresh root for the $variant spelling: $task_tmp" ;;
      esac
      expected_gotmpdir="$task_tmp/gotmp"
      assert_present "$expected_gotmpdir" "relaunch did not create the fresh Go temp directory"
      assert_absent "$parent/task-root/gotmp" "relaunch reused a root recorded with the $variant spelling"
      assert_absent "$dir/scratch space/gotmp" "relaunch used the unrelated prefix of the physical path"
    fi
    if [ "$variant" = racing-trailing-dot ]; then
      assert_present "$parent/task-root" "relaunch entered a directory with a spelling ineligible for reuse"
    fi
    gotmpdir=$(cat "$dir/fake/gotmpdir")
    [ "$gotmpdir" -ef "$expected_gotmpdir" ] \
      || fail "the replacement pane did not receive the checked Go temp directory: $gotmpdir"
  done
  pass "fm-control relaunch: only canonically recorded private roots are reused"
}

test_relaunch_refuses_repointed_task_temp_alias() {
  local dir id legacy recorded out rc
  legacy=$(mktemp -d /tmp/fm-rl-swap-XXXXXX) || fail "could not allocate a shared legacy root"
  FM_TEST_CLEANUP_DIRS+=("$legacy")
  id=${legacy#/tmp/fm-}
  dir=$(new_case repointed-temp "$id")
  add_ship_task "$dir" "$id" claude
  mkdir -p "$dir/scratch/fm-$id"
  recorded="$dir/scratch/fm-$id"
  printf 'tasktmp=%s\n' "$recorded" >> "$dir/home/state/$id.meta"
  cp "$dir/home/state/$id.meta" "$dir/meta.before"
  cat > "$dir/fake/before-exit" <<'SH'
#!/usr/bin/env bash
parent="$FM_FAKE_DIR/../scratch"
mv "$parent" "$parent-moved" && ln -s /tmp "$parent"
SH
  chmod +x "$dir/fake/before-exit"
  out=$(run_control "$dir" "$id" relaunch --note "continue after temp root recovery"); rc=$?
  expect_code 1 "$rc" "relaunch should refuse a temp alias changed during stop: $out"
  assert_contains "$out" "temporary directory changed before metadata publication" "relaunch should identify the changed temp root"
  [ "$recorded" -ef "$legacy" ] || fail "the handoff fixture did not repoint the alias"
  cmp -s "$dir/meta.before" "$dir/home/state/$id.meta" || fail "relaunch published replacement metadata after the alias changed"
  assert_absent "$dir/fake/gotmpdir" "relaunch exported a Go temp directory after the alias changed"
  assert_absent "$legacy/gotmp" "relaunch touched the shared legacy directory"
  pass "fm-control relaunch: a repointed task temp alias blocks metadata publication and launch"
}

test_relaunch_replaces_nested_tmp_alias() {
  local dir id legacy parent_link recorded task_tmp gotmpdir out rc
  legacy=$(mktemp -d /tmp/fm-rl-nested-XXXXXX) || fail "could not reserve a unique task ID"
  FM_TEST_CLEANUP_DIRS+=("$legacy")
  id=${legacy#/tmp/fm-}
  dir=$(new_case nested-tmp-alias "$id")
  add_ship_task "$dir" "$id" claude
  mkdir -p "$dir/private/cde"
  parent_link="$legacy+ab"
  ln -s "$dir/private" "$parent_link" || fail "could not create the parent alias"
  FM_TEST_CLEANUP_DIRS+=("$parent_link")
  recorded="$parent_link/cde"
  printf 'tasktmp=%s\n' "$recorded" >> "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --note "continue with the existing temp root"); rc=$?
  expect_code 0 "$rc" "relaunch should replace the nested temp alias: $out"
  task_tmp=$(meta_field "$dir" "$id" tasktmp)
  assert_absent "$dir/private/cde/gotmp" "relaunch wrote under the nested alias"
  gotmpdir=$(cat "$dir/fake/gotmpdir")
  [ -n "$task_tmp" ] && [ "$gotmpdir" -ef "$task_tmp/gotmp" ] || fail "the pane did not receive the replacement Go temp directory"
  pass "fm-control relaunch: a nested /tmp alias gets a fresh root"
}

test_relaunch_does_not_touch_legacy_root_repointed_during_lookup() {
  local dir id legacy recorded out rc task_tmp
  legacy=$(mktemp -d /tmp/fm-rl-lookup-XXXXXX) || fail "could not allocate a shared legacy root"
  FM_TEST_CLEANUP_DIRS+=("$legacy")
  id=${legacy#/tmp/fm-}
  dir=$(new_case repointed-during-lookup "$id")
  add_ship_task "$dir" "$id" claude
  mkdir -p "$dir/scratch/fm-$id"
  recorded="$dir/scratch/fm-$id"
  if ! mv "$legacy" "$dir/prior-legacy" || ! ln -s "$dir/prior-legacy" "$legacy"; then
    fail "could not set up the legacy symlink"
  fi
  [ "$legacy" -ef "$dir/prior-legacy" ] && [ ! "$legacy" -ef "$recorded" ] \
    || fail "the legacy name must initially identify a different directory"
  printf 'tasktmp=%s\n' "$recorded" >> "$dir/home/state/$id.meta"
  cat > "$dir/RepointTaskTmp.pm" <<'PL'
*CORE::GLOBAL::chdir = sub {
  my ($path) = @_;
  if (defined $path && $path eq $ENV{REPOINT_TASK_TMP}) {
    my $legacy = $ENV{REPOINT_LEGACY_TMP};
    unless (readlink($legacy) eq $path) {
      unlink $legacy or die "cannot remove legacy symlink: $!";
      symlink $path, $legacy or die "cannot repoint legacy symlink: $!";
    }
  }
  return CORE::chdir($path);
};
1;
PL
  out=$(PERL5LIB="$dir" PERL5OPT=-MRepointTaskTmp REPOINT_TASK_TMP="$recorded" REPOINT_LEGACY_TMP="$legacy" \
    run_control "$dir" "$id" relaunch --note "continue after temp root recovery"); rc=$?
  [ "$recorded" -ef "$legacy" ] || fail "the lookup fixture did not repoint the alias"
  [ "$recorded" = "$(cd -P -- "$recorded" && pwd -P)" ] || fail "the lookup fixture changed the recorded spelling"
  assert_absent "$legacy/gotmp" "relaunch wrote beneath the shared legacy root during lookup"
  expect_code 0 "$rc" "relaunch should allocate a fresh root after resolving a shared root: $out"
  task_tmp=$(meta_field "$dir" "$id" tasktmp)
  [ -n "$task_tmp" ] && [ "$task_tmp/gotmp" -ef "$(cat "$dir/fake/gotmpdir")" ] \
    || fail "the replacement pane did not receive the new Go temp directory"
  pass "fm-control relaunch: a lookup-time alias change leaves the shared root untouched"
}

test_relaunch_does_not_reuse_legacy_root_by_another_spelling() {
  local dir id legacy variant recorded out rc task_tmp
  for variant in doubled-slash dot-segment trailing-dot linked-parent relative canonical-target; do
    legacy=$(mktemp -d /tmp/fm-rlsp-XXXXXX) || fail "could not allocate the legacy temp root"
    FM_TEST_CLEANUP_DIRS+=("$legacy")
    id=${legacy#/tmp/fm-}
    dir=$(new_case "legacy-$variant" "$id")
    add_ship_task "$dir" "$id" claude
    case "$variant" in
      doubled-slash) recorded="//tmp//fm-$id" ;;
      dot-segment) recorded="/tmp/./fm-$id" ;;
      trailing-dot) recorded="/tmp/fm-$id/." ;;
      linked-parent) ln -s /tmp "$dir/tmp-link"; recorded="$dir/tmp-link/fm-$id" ;;
      relative) recorded="fm-$id" ;;
      canonical-target)
        recorded="$dir/shared-target"
        if ! mv "$legacy" "$recorded" || ! ln -s "$recorded" "$legacy"; then
          fail "could not link the legacy name to the canonical target"
        fi
        [ "$recorded" = "$(cd -P -- "$recorded" && pwd -P)" ] && [ "$recorded" -ef "$legacy" ] \
          || fail "the recorded target is not the canonical directory behind the legacy name"
        ;;
    esac
    printf 'tasktmp=%s\n' "$recorded" >> "$dir/home/state/$id.meta"
    out=$( cd /tmp && run_control "$dir" "$id" relaunch --note "continue after legacy temp root" ); rc=$?
    expect_code 0 "$rc" "relaunch with a $variant legacy root should succeed: $out"
    task_tmp=$(meta_field "$dir" "$id" tasktmp)
    if [ -z "$task_tmp" ] || [ ! -d "$task_tmp/gotmp" ] || [ "$task_tmp" -ef "$legacy" ]; then
      fail "relaunch reused the shared legacy root through its $variant spelling ($task_tmp)"
    fi
    case "$task_tmp" in
      /tmp/fm-"$id"+*) ;;
      *) fail "relaunch recorded a non-canonical replacement root for $variant: $task_tmp" ;;
    esac
    assert_absent "$legacy/gotmp" "relaunch wrote beneath the shared legacy root through its $variant spelling"
  done
  pass "fm-control relaunch: another spelling of the shared legacy root still gets a fresh allocation"
}

test_relaunch_from_linked_home_preserves_recorded_worktree() {
  local dir out rc head fetch_head
  dir=$(new_case linked-home rl42)
  add_ship_task "$dir" rl42 claude
  git -C "$dir/proj" worktree add --quiet --detach "$dir/secondmate" HEAD
  sed "s|^project=.*|project=$dir/secondmate|" "$dir/home/state/rl42.meta" > "$dir/linked.meta"
  mv "$dir/linked.meta" "$dir/home/state/rl42.meta"
  printf 'committed task work\n' > "$dir/wt/task.txt"
  git -C "$dir/wt" add task.txt
  git -C "$dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm task-work
  head=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'unfinished task work\n' >> "$dir/wt/task.txt"
  fetch_head=$(git -C "$dir/wt" rev-parse --git-path FETCH_HEAD)

  out=$(run_control "$dir" rl42 relaunch --note "continue from linked home"); rc=$?
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# evidence begin: linked-home relaunch\n'
    printf '$ bin/fm-control.sh rl42 relaunch --note "continue from linked home"\n%s\nexit=%s\n' "$out" "$rc"
    printf 'worker HEAD before=%s after=%s\n' "$head" "$(git -C "$dir/wt" rev-parse HEAD)"
    printf 'saved task metadata:\n'; cat "$dir/home/state/rl42.meta"
    printf 'worker status:\n'; git -C "$dir/wt" status --short
    printf 'preserved task.txt:\n'; cat "$dir/wt/task.txt"
    if [ -e "$fetch_head" ]; then
      printf 'worker FETCH_HEAD:\n'; cat "$fetch_head"
    else
      printf 'worker FETCH_HEAD absent\n'
    fi
    printf '# evidence end\n'
  fi
  expect_code 0 "$rc" "a linked spawning home should relaunch its recorded copy"$'\n'"$out"
  [ "$(meta_field "$dir" rl42 worktree)" = "$dir/wt" ] || fail "relaunch replaced the recorded copy"
  [ "$(meta_field "$dir" rl42 project)" = "$dir/secondmate" ] || fail "relaunch replaced the linked spawning home"
  [ "$(git -C "$dir/wt" rev-parse HEAD)" = "$head" ] || fail "relaunch reset committed task work"
  assert_grep 'unfinished task work' "$dir/wt/task.txt" "relaunch discarded unfinished task work"
  [ ! -e "$fetch_head" ] || fail "relaunch fetched instead of preserving the recorded copy"
  pass "fm-control relaunch: a linked spawning home preserves committed and unfinished work in the recorded copy"
}

test_relaunch_preserves_registered_merge_poll() {
  local dir state id=rl-merge url=https://github.com/example/repo/pull/19
  local suffix before='' after='' out rc trace_mode
  for trace_mode in off on; do
    dir=$(new_case "merge-poll-$trace_mode" "$id")
    add_ship_task "$dir" "$id" claude
    state="$dir/home/state"
    printf '%s\n' "$$" > "$state/.lock"
    FM_TRACE_CONTEXT="$trace_mode" fm_trace_context_session_start \
      "$dir/home/config" "$state/.trace-context-effective" \
      || fail "could not configure the fixture session's trace context"
    mkdir -p "$dir/pollbin" "$dir/root/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/root/bin/fm-guard.sh"
    cat > "$dir/pollbin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_POLL_GH_LOG"
case "$*" in
  *headRefOid*) printf '0123456789abcdef0123456789abcdef01234567\n' ;;
  *'--json state'*) printf 'MERGED\n' ;;
  *) exit 2 ;;
esac
SH
    chmod +x "$dir/pollbin/gh" "$dir/root/bin/fm-guard.sh"
    printf 'BEGIN merge-poll relaunch trace=%s\n' "$trace_mode"
    env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" \
      FM_TEST_POLL_GH_LOG="$dir/gh.log" PATH="$dir/pollbin:$PATH" \
      "$ROOT/bin/fm-pr-check.sh" "$id" "$url" \
      > "$dir/arm.out" 2>&1 || fail "could not register the PR before relaunch"
    cat "$dir/arm.out"
    [ "$(tail -2 "$state/$id.meta")" = "pr=$url"$'\npr_head=0123456789abcdef0123456789abcdef01234567' ] \
      || fail "PR registration did not reproduce the original metadata ordering"
    fm_pr_poll_artifacts_valid "$state" "$id" "$ROOT/bin/fm-pr-poll.sh" \
      || fail "registered merge poll did not validate before relaunch"
    before=''
    for suffix in check.sh pr-poll pr-poll-registration; do
      before+="$suffix $(fm_pr_sha256 "$state/$id.$suffix") $(fm_pr_file_identity "$state/$id.$suffix")"$'\n'
    done

    out=$(FM_TRACE_CONTEXT="$trace_mode" run_control "$dir" "$id" relaunch --note 'Continue reviewing the recorded PR.'); rc=$?
    printf '%s\n' "$out"
    expect_code 0 "$rc" "registered PR relaunch should succeed"
    [ -n "$(meta_field "$dir" "$id" control_relaunch_tx)" ] \
      || fail "relaunch did not publish its transaction"
    if [ "$trace_mode" = on ]; then
      fm_trace_context_valid "$(meta_field "$dir" "$id" traceparent)" \
        || fail "trace-enabled relaunch did not publish its trace context"
    fi
    after=''
    for suffix in check.sh pr-poll pr-poll-registration; do
      after+="$suffix $(fm_pr_sha256 "$state/$id.$suffix") $(fm_pr_file_identity "$state/$id.$suffix")"$'\n'
    done
    [ "$before" = "$after" ] || fail "relaunch replaced or changed the armed poll artifacts"
    printf 'Armed poll SHA-256 and device:inode bindings unchanged:\n%s' "$after"
    sed -n '/^pr=/,$p' "$state/$id.meta"
    fm_pr_poll_artifacts_valid "$state" "$id" "$ROOT/bin/fm-pr-poll.sh" \
      || fail "real relaunch invalidated the registered merge poll"

    perl -e 'my $pid=fork; die unless defined $pid; if (!$pid) { exec @ARGV } local $SIG{ALRM}=sub { kill "TERM", $pid; waitpid $pid, 0; exit 124 }; alarm 15; waitpid $pid, 0; alarm 0; exit($? >> 8)' \
      env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
      FM_TEST_POLL_GH_LOG="$dir/gh.log" PATH="$dir/pollbin:/usr/bin:/bin:/usr/sbin:/sbin" \
      FM_CHECK_INTERVAL=0 FM_CHECK_TIMEOUT=2 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
      "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" 2> "$dir/watch.err" \
      || fail "watcher failed after real relaunch: $(cat "$dir/watch.err")"
    cat "$dir/watch.out"
    case "$(cat "$dir/watch.out")" in
      check:*"$id.check.sh: merged") ;;
      *) fail "watcher lost the merge notification after real relaunch" ;;
    esac
    assert_grep "$url" "$state/.wake-queue" "merge notification was not durably queued"
    cat "$state/.wake-queue"
    for suffix in check.sh pr-poll pr-poll-registration; do
      [ ! -e "$state/$id.$suffix" ] || fail "watcher did not retire the merged poll"
    done
    printf 'END merge-poll relaunch trace=%s\n' "$trace_mode"
  done
  pass "fm-control relaunch: registered PR polls retain their bindings and deliver durable merge wakes with tracing off and on"
}

test_relaunch_and_pr_replacement_during_closure() {
  local dir state setup=${1:-fresh} id=rl-close url=https://github.com/example/repo/pull/20
  local replacement=https://github.com/example/repo/pull/21 out rc watcher='' checksum='' i=0
  dir=$(new_case "closure-race-$setup" "$id")
  state="$dir/home/state"

  mkdir -p "$dir/root/bin" "$dir/pollbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/root/bin/fm-guard.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/pollbin/tmux"
  cat > "$dir/pollbin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'--json headRefOid'*) printf '0123456789abcdef0123456789abcdef01234567\n' ;;
  *'--json state'*)
    printf '%s\n' "$*" >> "$FM_HOME/forge-reads"
    touch "$FM_HOME/forge-ready"
    while [ ! -e "$FM_HOME/forge-release" ]; do
      [ "$SECONDS" -lt 120 ] || exit 75
      sleep 0.05
    done
    printf 'CLOSED\n'
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$dir/pollbin/gh" "$dir/pollbin/tmux" "$dir/root/bin/fm-guard.sh"
  add_ship_task "$dir" "$id" claude
  printf 'spawn_gen=s-original\n' >> "$state/$id.meta"
  if [ "$setup" = reused ]; then
    mv "$state/$id.meta" "$dir/replacement.meta"
    fm_write_meta "$state/$id.meta" "window=firstmate:fm-$id" "endpoint_task_id=$id" \
      "worktree=$dir/old-worktree" "project=$dir/old-project" 'kind=ship' 'mode=local-only' 'spawn_gen=s-retired'
    env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" PATH="$dir/pollbin:$PATH" \
      "$ROOT/bin/fm-pr-check.sh" "$id" "$url" > "$dir/register.log" 2>&1 \
      || fail "could not arm the retired task's PR: $(cat "$dir/register.log")"
    FM_HOME="$dir/home" PATH="$dir/pollbin:$PATH" "$ROOT/bin/fm-inactive-reconcile.sh" scan \
      || fail "could not prime the inactive-outcome scan"
    mkdir -p "$dir/retirebin"
    cp "$dir/pollbin/tmux" "$dir/retirebin/tmux"
    checksum=$(command -v shasum) || checksum=$(command -v sha256sum) || fail "no supported SHA-256 tool"
    cat > "$dir/pollbin/${checksum##*/}" <<'SH'
#!/usr/bin/env bash
if [ "${TEST_WATCH_CAPTURE:-0}" = 1 ] && [ "${*: -1}" = "$FM_HOME/state/rl-close.pr-poll" ] \
  && [ ! -e "$FM_HOME/replacement-armed" ]; then
  touch "$FM_HOME/capture-started"
  while [ ! -e "$FM_HOME/replacement-armed" ]; do
    [ "$SECONDS" -lt 120 ] || exit 75
    sleep 0.05
  done
fi
exec "$TEST_REAL_CHECKSUM" "$@"
SH
    chmod +x "$dir/pollbin/${checksum##*/}"
  else
    env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" PATH="$dir/pollbin:$PATH" \
      "$ROOT/bin/fm-pr-check.sh" "$id" "$url" > "$dir/register.log" 2>&1 \
      || fail "could not arm the observed PR: $(cat "$dir/register.log")"
    touch "$dir/home/capture-verified"
  fi
  printf '%s\n' "$$" > "$state/.lock"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$dir/pollbin/tmux"
  cat > "$state/z-cycle-end.check.sh" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$FM_HOME/capture-verified" ]; then
  touch "$FM_HOME/invalidated-sweep-finished"
  while [ ! -e "$FM_HOME/capture-verified" ]; do
    [ "$SECONDS" -lt 120 ] || exit 75
    sleep 0.05
  done
fi
if [ -e "$FM_HOME/forge-release" ]; then printf 'poll-cycle-end\n'; fi
SH
  chmod 0700 "$state/z-cycle-end.check.sh"
  FM_HOME="$dir/home" "$ROOT/bin/fm-check-register.sh" z-cycle-end >/dev/null \
    || fail "could not register the poll-cycle control check"
  touch "$state/home-summary.json"

  trap '
    touch "$dir/home/replacement-armed" "$dir/home/capture-verified" "$dir/home/forge-release"
    [ -z "$watcher" ] || wait "$watcher" || true
    fm_test_cleanup
  ' EXIT
  env FM_HOME="$dir/home" PATH="$dir/pollbin:/usr/bin:/bin:/usr/sbin:/sbin" \
    TEST_WATCH_CAPTURE=1 TEST_REAL_CHECKSUM="$checksum" FM_POLL=0.1 FM_CHECK_INTERVAL=0 FM_CHECK_TIMEOUT=30 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 40 > "$dir/watch.log" 2>&1 &
  watcher=$!
  if [ "$setup" = reused ]; then
    for ((i=0; i<200; i++)); do
      [ ! -e "$dir/home/capture-started" ] || break
      sleep 0.05
    done
    [ -e "$dir/home/capture-started" ] || fail "the watcher did not reach the checksum during capture"
    env FM_HOME="$dir/home" FM_TEARDOWN_GUARD_DONE=1 PATH="$dir/retirebin:$PATH" \
      "$ROOT/bin/fm-teardown.sh" "$id" --force > "$dir/teardown.log" 2>&1 \
      || fail "could not retire the previous task: $(cat "$dir/teardown.log")"
    [ ! -e "$state/$id.meta" ] && [ ! -e "$state/$id.check.sh" ] \
      || fail "the retired task still owned the ID or its poll"
    mv "$dir/replacement.meta" "$state/$id.meta"
    env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" TEST_REAL_CHECKSUM="$checksum" \
      PATH="$dir/pollbin:$PATH" "$ROOT/bin/fm-pr-check.sh" "$id" "$url" > "$dir/register.log" 2>&1 \
      || fail "could not arm the reused ID's poll: $(cat "$dir/register.log")"
    touch "$dir/home/replacement-armed"
    for ((i=0; i<200; i++)); do
      if [ -e "$dir/home/invalidated-sweep-finished" ] || [ -e "$dir/home/forge-ready" ]; then break; fi
      sleep 0.05
    done
    [ ! -s "$dir/home/forge-reads" ] || fail "the invalidated capture reached the forge"
    [ -e "$dir/home/invalidated-sweep-finished" ] || fail "the watcher did not finish the invalidated capture sweep"
    touch "$dir/home/capture-verified"
  fi
  i=0
  while [ ! -e "$dir/home/forge-ready" ] && [ "$i" -lt 150 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$dir/home/forge-ready" ] || fail "watcher did not enter the forge read: $(cat "$dir/watch.log")"

  out=$(run_control "$dir" "$id" relaunch --note 'Continue checking the registered PR.'); rc=$?
  expect_code 0 "$rc" "relaunch during a forge read should succeed"$'\n'"$out"
  [ -n "$(meta_field "$dir" "$id" spawn_gen)" ] \
    && [ "$(meta_field "$dir" "$id" spawn_gen)" != s-original ] \
    || fail "the relaunch did not change the worker generation"
  env FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" TEST_REAL_CHECKSUM="$checksum" PATH="$dir/pollbin:$PATH" \
    "$ROOT/bin/fm-pr-check.sh" "$id" "$replacement" > "$dir/register.log" 2>&1 \
    || fail "could not arm the replacement PR: $(cat "$dir/register.log")"
  touch "$dir/home/forge-release"
  wait "$watcher" || fail "watcher failed during relaunch and replacement: $(cat "$dir/watch.log")"
  trap fm_test_cleanup EXIT
  case "$(cat "$dir/watch.log")" in
    check:*z-cycle-end.check.sh:*poll-cycle-end) ;;
    *) fail "watcher missed the control check: $(cat "$dir/watch.log")" ;;
  esac
  [ "$(cat "$dir/home/forge-reads")" = "pr view $url --repo example/repo --json state -q .state" ] \
    || fail "watcher did not observe exactly the original PR once"
  [ "$(meta_field "$dir" "$id" pr)" = "$replacement" ] || fail "closure changed the registered PR"
  fm_pr_poll_artifacts_valid "$state" "$id" "$ROOT/bin/fm-pr-poll.sh" \
    || fail "closure did not leave the replacement poll armed"
  [ -f "$state/$id.pr-poll-closed" ] && [ "$(cat "$state/$id.pr-poll-closed")" = "$url" ] \
    || fail "relaunch and PR replacement lost the only observed closure for the original PR"
  pass "a closure survives relaunch and PR replacement during the forge read ($setup ID)"
}

test_relaunch_preserves_durable_task_metadata() {
  local dir out rc
  dir=$(new_case durable-meta rl19)
  add_ship_task "$dir" rl19 claude
  {
    printf '%s\n' 'pr=https://github.com/example/repo/pull/19'
    printf '%s\n' 'pr_head=feature/relaunch'
    printf '%s\n' 'x_request=request-19'
    printf '%s\n' 'decisions_reviewed=1'
  } >> "$dir/home/state/rl19.meta"

  out=$(run_control "$dir" rl19 relaunch --note "continuing review work"); rc=$?
  expect_code 0 "$rc" "relaunch should preserve durable metadata"$'\n'"$out"
  [ "$(meta_field "$dir" rl19 pr)" = "https://github.com/example/repo/pull/19" ] \
    || fail "the task PR must survive relaunch"
  [ "$(meta_field "$dir" rl19 pr_head)" = "feature/relaunch" ] \
    || fail "the task PR head must survive relaunch"
  [ "$(meta_field "$dir" rl19 x_request)" = "request-19" ] \
    || fail "the task X request must survive relaunch"
  [ "$(meta_field "$dir" rl19 decisions_reviewed)" = 1 ] \
    || fail "the task decision state must survive relaunch"
  pass "fm-control relaunch: durable task metadata survives replacement launch publication"
}

test_relaunch_serializes_concurrent_durable_metadata_publication() {
  local dir control_pid link_pid rc i=0 traceparent prepare launch_release waiting ready release
  dir=$(new_case metadata-race rl28)
  add_ship_task "$dir" rl28 claude
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  make_mv_failure_stub "$dir"
  prepare="$dir/trace-prepare"
  launch_release="$dir/trace-release"
  waiting="$dir/meta-writer-waiting"
  ready="$dir/meta-writer-ready"
  release="$dir/meta-writer-release"
  FM_REAL_MV=$(command -v mv) \
    FM_FAKE_TRACE_PREPARE="$prepare" \
    FM_FAKE_TRACE_RELEASE="$launch_release" \
    run_control "$dir" rl28 relaunch --note "continue after publication" > "$dir/control.out" &
  control_pid=$!
  # This checkpoint follows preparation, exit, and launch setup. Allow the
  # controller's 90-second preparation budget before judging it missing.
  while [ ! -e "$prepare" ] && [ "$i" -lt 10000 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$prepare" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach trace delivery"
  }
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_LOCK_WAITING="$waiting" \
    FM_FAKE_META_WRITER_TARGET="$dir/home/state/rl28.meta" \
    FM_FAKE_META_WRITER_READY="$ready" \
    FM_FAKE_META_WRITER_RELEASE="$release" \
    "$X_LINK" rl28 request-28 --carry-count 1 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 > "$dir/link.out" 2>&1 &
  link_pid=$!
  i=0
  while [ ! -e "$waiting" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$waiting" ] && [ ! -e "$ready" ] || {
    : > "$launch_release"
    : > "$release"
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "a durable metadata writer was not blocked during relaunch delivery"
  }
  : > "$launch_release"
  i=0
  while [ ! -e "$ready" ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$ready" ] || {
    kill "$link_pid" "$control_pid" 2>/dev/null || true
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "durable metadata writer did not resume after relaunch delivery committed"
  }
  : > "$release"
  wait "$link_pid"; rc=$?
  expect_code 0 "$rc" "concurrent X metadata publication should serialize"$'\n'"$(cat "$dir/link.out")"
  wait "$control_pid"; rc=$?
  expect_code 0 "$rc" "relaunch should complete before serialized metadata publication"$'\n'"$(cat "$dir/control.out")"
  [ "$(meta_field "$dir" rl28 x_request)" = request-28 ] \
    || fail "relaunch erased metadata published concurrently through the X interface"
  [ "$(meta_field "$dir" rl28 x_followups)" = 1 ] \
    || fail "relaunch erased the concurrent follow-up count"
  traceparent=$(meta_field "$dir" rl28 traceparent)
  fm_trace_context_valid "$traceparent" \
    || fail "concurrent metadata publication erased the replacement's trace carrier"
  pass "fm-control relaunch: delivery and concurrent task metadata publication serialize"
}

test_disabled_relaunch_clears_prior_trace_context() {
  local dir out rc
  dir=$(new_case trace-off rl33)
  add_ship_task "$dir" rl33 claude
  printf '%s\n' 'traceparent=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbbbbbbbbb-01' \
    >> "$dir/home/state/rl33.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s off\n' "$$" > "$dir/home/state/.trace-context-effective"

  out=$(run_control "$dir" rl33 relaunch --note "crossing trace boundary"); rc=$?
  expect_code 0 "$rc" "disabled relaunch should succeed"$'\n'"$out"
  [ -z "$(meta_field "$dir" rl33 traceparent)" ] \
    || fail "disabled relaunch must remove the prior trace carrier from metadata"
  grep -q '^unset TRACEPARENT; .*claude' "$dir/fake/literal" \
    || fail "disabled relaunch must clear the pane carrier before replacement launch"
  ! grep -q '^export TRACEPARENT=' "$dir/fake/literal" \
    || fail "disabled relaunch must not export a replacement trace carrier"
  pass "fm-control relaunch: disabling tracing clears metadata and pane context"
}

test_relaunch_appends_the_progress_note_to_the_instructions() {
  local dir out rc brief
  dir=$(new_case note rl2)
  add_ship_task "$dir" rl2 claude
  out=$(run_control "$dir" rl2 relaunch --note "reproduced the crash in parser.go"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2/brief.md"
  assert_grep "Exercise relaunch behavior for rl2." "$brief" "the original instructions must survive"
  assert_grep "## Progress note" "$brief" "the note should be a dated section in the instructions"
  assert_grep "reproduced the crash in parser.go" "$brief" "the note text should reach the replacement"
  assert_grep "reproduced the crash in parser.go" "$dir/home/state/rl2.control-relaunch.note" \
    "the note should also be preserved beside the transaction record"
  pass "fm-control relaunch: the progress note lands in the instructions the replacement reads"
}

test_relaunch_requires_a_note_for_a_ship_task() {
  local dir out rc before
  dir=$(new_case nonote rl3)
  add_ship_task "$dir" rl3 claude
  before=$(cat "$dir/home/data/rl3/brief.md")
  out=$(run_control "$dir" rl3 relaunch); rc=$?
  expect_code 1 "$rc" "a ship relaunch without a note should refuse"
  assert_contains "$out" "requires --note" "the refusal should name the missing note"
  [ "$(cat "$dir/home/data/rl3/brief.md")" = "$before" ] \
    || fail "a refused relaunch must not touch the instructions"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a ship task refuses without the progress note its replacement needs"
}

# --- 2. harness switch -------------------------------------------------------

test_harness_switch_moves_the_record_and_clears_prior_wiring() {
  local dir out rc
  dir=$(new_case switch rl4)
  add_ship_task "$dir" rl4 claude
  # Wiring the previous claude incarnation left in the worktree.
  mkdir -p "$dir/wt/.claude"
  printf '{"hooks":{}}\n' > "$dir/wt/.claude/settings.local.json"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl4 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  assert_contains "$out" "harness=codex from=claude" "the outcome should name both harnesses"
  [ "$(meta_field "$dir" rl4 harness)" = codex ] || fail "the record should follow the switch"
  [ ! -e "$dir/wt/.claude/settings.local.json" ] \
    || fail "the previous harness's per-task wiring must be cleared on a switch"
  assert_grep "codex" "$dir/fake/literal" "the replacement launch should be the new harness"
  [ "$(journal_field "$dir" rl4 from_harness)" = claude ] || fail "the journal should record the origin harness"
  [ "$(journal_field "$dir" rl4 to_harness)" = codex ] || fail "the journal should record the target harness"
  pass "fm-control relaunch: switching harness is one ordinary relaunch, and the old wiring goes with the old agent"
}

test_relaunch_reevaluates_codex_service_tier() (
  local dir out scenario login control_out
  local OPENAI_API_KEY='' CODEX_API_KEY='' CODEX_ACCESS_TOKEN='' OPENAI_BASE_URL='' QUOTA_AXI_SNAPSHOT=''
  export OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL QUOTA_AXI_SNAPSHOT
  fm_test_unset_codex_workload_identity
  for scenario in fast mismatch pane-credential secondmate-absent secondmate-worker; do
    dir=$(new_case "codex-tier-$scenario" rl-tier)
    add_ship_task "$dir" rl-tier claude
    mkdir -p "$dir/home/config"
    if [ "$scenario" != secondmate-absent ]; then
      printf 'fast\n' > "$dir/home/config/codex-service-tier"
    fi
    login=account-a
    [ "$scenario" != mismatch ] || login=account-b
    if [[ "$scenario" == secondmate-* ]]; then
      printf 'secondmate-fixture\n' > "$dir/home/.fm-secondmate-home"
    fi
    fm_test_fake_codex_tier "$dir/fakebin" 2026-12-06 fresh through_reset null oauth account-a "$login"
    if [ "$scenario" = pane-credential ]; then
      printf 'OPENAI_API_KEY\n' > "$dir/home/config/launch-env-allowlist"
    fi
    printf 'codex' > "$dir/fake/becomes"
    control_out=$(CODEX_HOME="$dir/user-home/.codex" run_control "$dir" rl-tier relaunch --harness codex --model gpt-6.2-sol --note "switching runtime")
    expect_code 0 "$?" "codex relaunch ($scenario) should succeed"$'\n'"$control_out"
    out=$(cd "$dir/wt" && HOME="$dir/pane-home" CODEX_HOME="$dir/pane-codex" PATH="$dir/fakebin:$PATH" \
      OPENAI_API_KEY=pane-key CODEX_API_KEY=pane-codex-key CODEX_ACCESS_TOKEN=pane-token OPENAI_BASE_URL=https://pane.example.test \
      OPENAI_FEDERATION_RULE_ID=pane-rule OPENAI_IDENTITY_TOKEN_FILE=pane-file OPENAI_IDENTITY_TOKEN_SOURCE=spiffe \
      OPENAI_SPIFFE_AUDIENCE=pane-audience OPENAI_SPIFFE_ID=pane-id SPIFFE_ENDPOINT_SOCKET=pane-socket \
      OPENAI_WORKLOAD_IDENTITY_CONTEXT=pane-context \
      bash -c "$(tail -n 1 "$dir/fake/literal")" 2>&1) || fail "replacement pane launch failed: $out"
    if [[ "$scenario" == secondmate-* ]]; then
      if [ "$scenario" = secondmate-worker ]; then
        assert_contains "$out" 'arg=service_tier="default"' "a secondmate replacement with an opt-in must select Standard"
      else
        assert_not_contains "$out" 'arg=service_tier=' "an absent opt-in must preserve the secondmate replacement's defaults"
      fi
      assert_absent "$dir/fakebin/quota-axi.log" "secondmate relaunch must bypass the Fast preflight"
      continue
    fi
    if [ "$scenario" = fast ]; then
      assert_contains "$out" 'arg=service_tier="fast"' "native quota without a balance permits date-only Fast"
      assert_contains "$out" 'arg=model_provider="openai"' "the replacement must pin the verified provider"
      assert_contains "$out" "codex_home=$dir/user-home/.codex" "the replacement must use the checked default Codex home"
      assert_contains "$out" $'arg=--model\narg=gpt-6.2-sol' "the replacement must launch the checked model explicitly"
      assert_contains "$out" 'credential_overrides=unset' "the Fast replacement must clear credential overrides"
    elif [ "$scenario" = pane-credential ]; then
      assert_contains "$out" 'arg=service_tier="default"' "the allowlisted key must select Standard"
      assert_contains "$control_out" 'OPENAI_API_KEY is retained by the launch environment allowlist' "the relaunch must report the retained key"
      assert_contains "$out" 'credential_overrides=present' "the replacement must receive its allowlisted key"
      assert_absent "$dir/fakebin/quota-axi.log" "the allowlisted key must bypass the Fast preflight"
      continue
    else
      assert_contains "$out" 'arg=service_tier="default"' "an account mismatch selects Standard"
      assert_contains "$control_out" "destination login" "fm-spawn should say why Fast was skipped"
      assert_contains "$out" "codex_home=$dir/pane-codex" "the Standard replacement must preserve the pane's Codex home"
      assert_contains "$out" 'credential_overrides=present' "the Standard replacement must preserve the pane's environment"
    fi
    assert_grep "$dir/user-home/.codex" "$dir/fakebin/quota-axi.log" "fm-spawn must preflight the replacement using its default Codex home"
  done
  pass "fm-control relaunch rechecks the Codex opt-in before sending the replacement command"
)

test_harness_switch_does_not_carry_the_old_profile_axes() {
  local dir out rc
  dir=$(new_case profile rl5)
  add_ship_task "$dir" rl5 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=xhigh/' \
    "$dir/home/state/rl5.meta" > "$dir/home/state/rl5.meta.tmp"
  mv "$dir/home/state/rl5.meta.tmp" "$dir/home/state/rl5.meta"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl5 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl5 model)" = default ] \
    || fail "a model chosen for the old harness must not carry to a different one"
  [ "$(meta_field "$dir" rl5 effort)" = default ] \
    || fail "an effort chosen for the old harness must not carry to a different one"
  pass "fm-control relaunch: a harness switch resets model and effort unless they are named too"
}

test_harness_switch_resolves_a_prefixed_recorded_harness() {
  local dir out rc auth
  dir=$(new_case prefixcontrol rl32)
  add_ship_task "$dir" rl32 grok-2
  printf 'grok-2' > "$dir/fake/command"
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl32.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl32.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/wt/.fm-grok-turnend"

  out=$(run_control "$dir" rl32 relaunch --harness claude --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "relaunch should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(sed -n '1p' "$dir/fake/literal")" = /exit ] \
    || fail "relaunch should stop a grok-prefixed task with grok's exit command"
  [ "$(meta_field "$dir" rl32 harness)" = claude ] \
    || fail "relaunch should publish the explicitly selected replacement harness"
  [ "$(journal_field "$dir" rl32 from_harness)" = grok-2 ] \
    || fail "relaunch should retain the recorded harness basename in its provenance"
  assert_contains "$out" "harness=claude from=grok-2" \
    "relaunch should report the recorded-to-selected harness transition"
  [ ! -e "$auth" ] && [ ! -e "$dir/home/state/rl32.grok-turnend-token" ] \
    && [ ! -e "$dir/wt/.fm-grok-turnend" ] \
    || fail "relaunch should retire wiring owned by the prefixed prior harness"
  pass "fm-control relaunch: a prefixed recorded harness can switch adapters transactionally"
}

test_prefixed_recorded_harness_requires_explicit_replacement() {
  local dir out rc meta brief
  dir=$(new_case prefixrefuse rl34)
  add_ship_task "$dir" rl34 grok-2
  printf 'grok-2' > "$dir/fake/command"
  meta="$dir/home/state/rl34.meta"
  brief="$dir/home/data/rl34/brief.md"
  cp "$meta" "$dir/meta.before"
  cp "$brief" "$dir/brief.before"

  out=$(run_control "$dir" rl34 relaunch --note "continue safely"); rc=$?
  expect_code 1 "$rc" "implicit relaunch from a prefixed command should refuse"
  assert_contains "$out" "original launch command cannot be reconstructed from its recorded basename" \
    "the refusal should name the missing launch identity"
  assert_contains "$out" "would substitute the canonical adapter 'grok'" \
    "the refusal should name the unsafe substitution"
  assert_contains "$out" "Pass an explicit --harness" \
    "the refusal should name the deliberate replacement path"
  cmp -s "$meta" "$dir/meta.before" \
    || fail "a refused prefixed relaunch must leave metadata byte-identical"
  cmp -s "$brief" "$dir/brief.before" \
    || fail "a refused prefixed relaunch must leave instructions byte-identical"
  [ "$(cat "$dir/fake/command")" = grok-2 ] \
    || fail "a refused prefixed relaunch must leave the original agent alive"
  [ -z "$(cat "$dir/fake/literal")" ] && [ -z "$(cat "$dir/fake/keys")" ] \
    || fail "a refused prefixed relaunch must deliver no lifecycle input"
  [ ! -e "$dir/home/state/rl34.control-relaunch" ] \
    || fail "a refused prefixed relaunch must not create a durable journal"
  pass "fm-control relaunch: a prefixed command requires an explicit replacement harness"
}

test_same_harness_relaunch_keeps_the_profile_axes() {
  local dir out rc
  dir=$(new_case keepprofile rl6)
  add_ship_task "$dir" rl6 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=high/' \
    "$dir/home/state/rl6.meta" > "$dir/home/state/rl6.meta.tmp"
  mv "$dir/home/state/rl6.meta.tmp" "$dir/home/state/rl6.meta"
  out=$(run_control "$dir" rl6 relaunch --note "same runtime"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl6 model)" = opus ] || fail "the model should carry across a same-harness relaunch"
  [ "$(meta_field "$dir" rl6 effort)" = high ] || fail "the effort should carry across a same-harness relaunch"
  pass "fm-control relaunch: a same-harness relaunch keeps the profile axes it was running with"
}

test_native_ultra_relaunch_preserves_profile_and_rejects_before_stop() {
  local dir out rc id=rl-ultra
  dir=$(new_case native-ultra "$id")
  add_ship_task "$dir" "$id" pi
  printf pi > "$dir/fake/command"
  printf pi > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  sed 's|^model=default$|model=codex-native/gpt-6-astra|; s/^effort=default$/effort=ultra/' \
    "$dir/home/state/$id.meta" > "$dir/home/state/$id.meta.tmp"
  mv "$dir/home/state/$id.meta.tmp" "$dir/home/state/$id.meta"
  out=$(run_control "$dir" "$id" relaunch --model openai-codex/gpt-6-astra --note "invalid native effort transfer"); rc=$?
  expect_code 1 "$rc" "Ultra transferred to ordinary Pi"
  assert_contains "$out" "ultra effort requires pi or pi-signed" "model-aware relaunch refusal missing"
  [ "$(cat "$dir/fake/command")" = pi ] || fail "invalid Ultra relaunch stopped the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "invalid Ultra relaunch sent lifecycle input"
  out=$(run_control "$dir" "$id" relaunch --note "preserve explicit native effort"); rc=$?
  expect_code 0 "$rc" "native Ultra relaunch failed: $out"
  [ "$(meta_field "$dir" "$id" effort)" = ultra ] || fail "relaunch lost Ultra metadata"
  [ "$(meta_field "$dir" "$id" model)" = codex-native/gpt-6-astra ] || fail "relaunch lost native model"
  assert_contains "$(cat "$dir/fake/literal")" "--codex-effort 'ultra'" "relaunch lost native flag"
  assert_not_contains "$(cat "$dir/fake/literal")" "--thinking 'ultra'" "relaunch used an invalid Pi level"
  pass "native Ultra relaunch preserves its profile and rejects an unsupported model before stopping"
}

test_explicit_model_wins_over_the_recorded_one() {
  local dir out rc
  dir=$(new_case explicit rl7)
  add_ship_task "$dir" rl7 claude
  out=$(run_control "$dir" rl7 relaunch --model sonnet --effort low --note "dialling down"); rc=$?
  expect_code 0 "$rc" "relaunch with explicit axes should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl7 model)" = sonnet ] || fail "an explicit model should be recorded"
  [ "$(meta_field "$dir" rl7 effort)" = low ] || fail "an explicit effort should be recorded"
  pass "fm-control relaunch: explicit model and effort win over the recorded ones"
}

test_relaunch_onto_an_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case badharness rl8)
  add_ship_task "$dir" rl8 claude
  out=$(run_control "$dir" rl8 relaunch --harness someagent --note "x"); rc=$?
  expect_code 1 "$rc" "an unverified target harness should refuse"
  assert_contains "$out" "not a verified harness" "the refusal should name the unverified adapter"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: refuses to relaunch onto an adapter with no verified mechanics"
}

test_prior_harness_turnend_registry_entry_is_cleared() {
  local dir auth
  dir=$(new_case grokauth rl9)
  add_ship_task "$dir" rl9 grok
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl9.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl9.turn-ended" > "$auth"
  printf 'grok' > "$dir/fake/command"
  printf 'grok' > "$dir/fake/becomes"
  run_control "$dir" rl9 relaunch --note "restart on the same runtime" >/dev/null
  [ ! -e "$auth" ] \
    || fail "the previous incarnation's turn-end registry entry must not outlive it"
  pass "fm-control relaunch: the retired incarnation's global turn-end token is revoked"
}

test_wiring_removal_failure_refuses_before_replacement_arm() {
  local dir hook out rc real_rm
  dir=$(new_case wiring-failure rl29)
  add_ship_task "$dir" rl29 claude
  hook="$dir/wt/.claude/settings.local.json"
  mkdir -p "${hook%/*}"
  printf '{}\n' > "$hook"
  real_rm=$(command -v rm)
  make_rm_failure_stub "$dir"
  out=$(FM_REAL_RM="$real_rm" FM_FAKE_RM_FAIL_PATH="$hook" \
    run_control "$dir" rl29 relaunch --note "retry after wiring cleanup"); rc=$?
  expect_code 1 "$rc" "an undeletable prior hook must fail closed"$'\n'"$out"
  assert_contains "$out" "could not retire claude wiring" \
    "the failure should identify prior wiring cleanup"
  [ -e "$hook" ] || fail "the fixture should retain the undeletable prior hook"
  assert_no_grep "encode launch-brief" "$dir/fake/literal" \
    "replacement launch must not be armed after wiring cleanup fails"
  [ "$(journal_field "$dir" rl29 phase)" = failed:launching ] \
    || fail "the transaction should record the partial launch failure"
  [ "$(journal_field "$dir" rl29 rollback)" = prior-record-kept ] \
    || fail "unpublished rollback should retain the live durable record"
  pass "fm-control relaunch: wiring cleanup failure refuses replacement arming"
}

test_turnend_auth_paths_are_owned_by_the_control_adapter() {
  local dir state grok_path kimi_path token_path
  dir=$(fm_test_tmproot fm-control-auth)
  state="$dir/state"
  mkdir -p "$state"
  printf 'fm.111111111111\n' > "$state/x.grok-turnend-token"
  printf 'fm.222222222222\n' > "$state/x.kimi-turnend-token"
  token_path=$(fm_control_harness_turnend_token_path grok "$state" x)
  [ "$token_path" = "$state/x.grok-turnend-token" ] \
    || fail "the grok token path should be computed without reading it"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok fm.111111111111)
  [ "$grok_path" = "$dir/gh/hooks/fm-turn-end.d/fm.111111111111" ] \
    || fail "grok's registry path should resolve under GROK_HOME, got '$grok_path'"
  kimi_path=$(HOME="$dir/kh" fm_control_harness_turnend_auth_path kimi fm.222222222222)
  [ "$kimi_path" = "$dir/kh/.kimi-code/fm-turn-end.d/fm.222222222222" ] \
    || fail "kimi's registry path should resolve under the home store, got '$kimi_path'"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok 'not a token/../..')
  [ -z "$grok_path" ] || fail "a malformed token must resolve to no path, got '$grok_path'"
  pass "fm-control-lib: one owner resolves each harness's turn-end registry entry, and refuses a malformed token"
}

test_secondmate_relaunch_picks_up_the_configured_harness_pin() {
  local dir home out rc
  dir=$(new_case smpin sm3)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'codex some-model high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm3"
  printf '# secondmate brief\n' > "$home/data/sm3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm3"
    echo "endpoint_task_id=sm3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm3.meta"
  printf '%s\n' "fm-sm3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm3 relaunch); rc=$?
  expect_code 0 "$rc" "a configured secondmate harness should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm3 to_harness)" = codex ] \
    || fail "a secondmate relaunch should pick up the configured harness pin, got '$(journal_field "$dir" sm3 to_harness)'"
  [ "$(journal_field "$dir" sm3 to_model)" = some-model ] \
    || fail "the configured model token should come with the pin"
  [ "$(journal_field "$dir" sm3 to_effort)" = high ] \
    || fail "the configured effort token should come with the pin"
  assert_not_contains "$out" "not a verified harness" "codex is a verified harness"
  pass "fm-control relaunch: a secondmate relaunch re-resolves its durable configured harness pin"
}

test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop() {
  local dir home out rc
  dir=$(new_case invalid-effort sm6)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm6"
  printf 'codex some-model impossible\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sm6/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "an invalid configured effort should be ignored before stop"$'\n'"$out"
  assert_contains "$out" "effort token 'impossible'" \
    "relaunch should surface the same warning as a normal secondmate spawn"
  [ "$(journal_field "$dir" sm6 to_effort)" = default ] \
    || fail "invalid configured effort should normalize to default"
  pass "fm-control relaunch: invalid configured effort is ignored before stop"
}

# muse is a verified adapter, but only for crewmates and scouts: it has no
# primary supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate.
# That refusal alone is not enough here, because the launch owner is reached
# only AFTER the running agent has been stopped - a secondmate would be left
# with no agent at all. The control plane asks the same capability question
# before it touches anything, so the refusal lands while the agent is still up.
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop() {
  local dir home out rc
  dir=$(new_case smkind sm7)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm7"
  printf '# secondmate brief\n' > "$home/data/sm7/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm7\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm7"
    echo "endpoint_task_id=sm7"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm7.meta"
  printf '%s\n' "fm-sm7" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm7 relaunch --harness muse); rc=$?
  expect_code 1 "$rc" "a crewmate-only adapter should refuse a secondmate relaunch"
  assert_contains "$out" "not verified to run a secondmate task" \
    "the refusal should name the kind the adapter cannot run"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "the refusal must land before the running agent is stopped"
  [ "$(meta_field "$dir" sm7 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an adapter unverified for this task kind refuses before the agent is stopped"
}

test_explicit_secondmate_harness_ignores_configured_profile_axes() {
  local dir home out rc
  dir=$(new_case smexplicit sm4)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude opus high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm4"
  printf '# secondmate brief\n' > "$home/data/sm4/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm4\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm4"
    echo "endpoint_task_id=sm4"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=opus"
    echo "effort=high"
    echo "home=$dir/smhome"
  } > "$home/state/sm4.meta"
  printf '%s\n' "fm-sm4" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm4 relaunch --harness codex); rc=$?
  expect_code 0 "$rc" "an explicit secondmate harness should relaunch"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 model)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured model"
  [ "$(meta_field "$dir" sm4 effort)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured effort"
  pass "fm-control relaunch: explicit secondmate harness resets unnamed profile axes"
}

test_ship_relaunch_ignores_the_crew_harness_config() {
  local dir out
  dir=$(new_case crewcfg rl20)
  add_ship_task "$dir" rl20 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  out=$(run_control "$dir" rl20 relaunch --note "same worker, same runtime")
  assert_contains "$out" "harness=claude from=claude" \
    "a ship relaunch must keep its recorded harness rather than re-reading crew config"
  [ "$(meta_field "$dir" rl20 harness)" = claude ] \
    || fail "a ship relaunch must not silently move onto the configured crew harness"
  pass "fm-control relaunch: a ship task keeps its recorded harness instead of re-reading crew config"
}

test_spawn_relaunch_without_a_harness_reuses_the_recorded_one() {
  local dir out
  dir=$(new_case spawnharness rl21)
  add_ship_task "$dir" rl21 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl21 --relaunch)
  [ "$(meta_field "$dir" rl21 harness)" = claude ] \
    || fail "fm-spawn --relaunch without --harness must reuse the recorded harness, got '$(meta_field "$dir" rl21 harness)'"
  assert_contains "$out" "spawned rl21 harness=claude" "the launch should report the recorded harness"
  pass "fm-spawn --relaunch: with no explicit harness it reuses the task's recorded one, never the crew default"
}

# fm-spawn arms per-task wiring on harness PREFIXES, because a task launched
# from a raw command records that command's basename rather than the exact
# adapter name. Retirement must resolve the same way, or a task recorded as
# `grok-2` would have its turn-end token and hook pointer armed and never
# retired - leaving a registry entry that outlives the agent that owned it.
test_prefixed_prior_harness_wiring_is_still_retired() {
  local dir auth
  dir=$(new_case prefixwiring rl30)
  add_ship_task "$dir" rl30 grok-2
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl30.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl30.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/wt/.fm-grok-turnend"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl30 --relaunch --harness claude >/dev/null
  [ ! -e "$auth" ] \
    || fail "a prefixed prior harness must still have its turn-end registry entry revoked"
  [ ! -e "$dir/home/state/rl30.grok-turnend-token" ] \
    || fail "a prefixed prior harness must still have its private token retired"
  [ ! -e "$dir/wt/.fm-grok-turnend" ] \
    || fail "a prefixed prior harness must still have its worktree hook pointer removed"
  pass "fm-spawn --relaunch: wiring armed under a prefixed harness name is still retired"
}

# muse installs no hook; its busy source is its own session event log, bound to
# the pane by two firstmate-owned sidecars. Relaunching AWAY from muse must
# retire that binding, or a retired incarnation's session pin outlives the agent
# that produced it.
test_muse_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case musewiring rl31)
  add_ship_task "$dir" rl31 muse
  printf 'sessions_root=/nonexistent\nworkspace_root=%s\nbinding_id=1.2.3\n' "$dir/wt" \
    > "$dir/home/state/rl31.muse-session"
  printf '/nonexistent/session.jsonl\n' > "$dir/home/state/rl31.muse-session-current"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl31 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl31.muse-session" ] \
    || fail "the retired muse incarnation's session binding must not outlive it"
  [ ! -e "$dir/home/state/rl31.muse-session-current" ] \
    || fail "the retired muse incarnation's resolved session pin must not outlive it"
  pass "fm-spawn --relaunch: switching away from muse retires its session binding"
}

test_cursor_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case cursorwiring rl35)
  add_ship_task "$dir" rl35 cursor
  printf 'workspace=%s\nprior_conversation=old-conversation\n' "$dir/wt" \
    > "$dir/home/state/rl35.cursor-session"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl35 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl35.cursor-session" ] \
    || fail "the retired cursor incarnation's session binding must not outlive it"
  pass "fm-spawn --relaunch: switching away from cursor retires its session binding"
}

# --- 3 and 4. refusals before the agent is touched ---------------------------

test_missing_worktree_refuses_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nowt rl10)
  add_ship_task "$dir" rl10 claude
  rm -rf "$dir/wt"
  out=$(run_control "$dir" rl10 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a missing worktree should refuse"
  assert_contains "$out" "recorded worktree" "the refusal should name the missing local copy"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  pass "fm-control relaunch: an unaccountable local copy refuses before the agent is touched"
}

test_missing_instructions_refuse_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nobrief rl11)
  add_ship_task "$dir" rl11 claude
  rm -f "$dir/home/data/rl11/brief.md"
  out=$(run_control "$dir" rl11 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "missing instructions should refuse"
  assert_contains "$out" "no instructions" "the refusal should name the missing instructions"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a worker with nothing to work from is never launched"
}

test_checkpoint_refusal_leaves_the_record_byte_identical() {
  local dir before after
  dir=$(new_case bytes rl12)
  add_ship_task "$dir" rl12 claude
  before=$(cat "$dir/home/state/rl12.meta")
  rm -rf "$dir/wt/.git"
  run_control "$dir" rl12 relaunch --note "x" >/dev/null 2>&1
  after=$(cat "$dir/home/state/rl12.meta")
  [ "$before" = "$after" ] || fail "a refused relaunch must leave the durable record byte-identical"
  pass "fm-control relaunch: a refusal before the agent is stopped leaves the durable record untouched"
}

test_checkpoint_refuses_uninspectable_head_and_status() {
  local dir out rc real_git
  # The delegate may itself be a delivery shim in an armed test environment.
  # Keep its FM_REAL_GIT intact; the fake uses a separate variable so it cannot
  # turn that delegate into a self-referencing shim.
  real_git=$(command -v git)

  dir=$(new_case badhead rl22)
  add_ship_task "$dir" rl22 claude
  make_git_failure_stub "$dir"
  out=$(FM_TEST_GIT_DELEGATE="$real_git" FM_FAKE_GIT_FAILURE=head \
    run_control "$dir" rl22 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable HEAD should refuse"
  assert_contains "$out" "HEAD cannot be inspected" "the refusal should name the failed HEAD proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "HEAD inspection failure must not stop the agent"

  dir=$(new_case badstatus rl23)
  add_ship_task "$dir" rl23 claude
  make_git_failure_stub "$dir"
  out=$(FM_TEST_GIT_DELEGATE="$real_git" FM_FAKE_GIT_FAILURE=status \
    run_control "$dir" rl23 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable worktree status should refuse"
  assert_contains "$out" "status cannot be inspected" "the refusal should name the failed dirty-state proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "status inspection failure must not stop the agent"
  pass "fm-control relaunch: checkpoint inspection failures refuse before stopping"
}

# --- 5. failure after the agent is stopped -----------------------------------

test_launch_failure_keeps_the_prior_record_and_reports_it() {
  local dir out rc before
  dir=$(new_case rollback rl13)
  add_ship_task "$dir" rl13 claude
  before=$(cat "$dir/home/state/rl13.meta")
  # A transport failure after stop remains a real launch-time failure:
  # preparation cannot predict a later shell that stops accepting commands.
  printf '%s' "$dir/proj" > "$dir/fake/exit-cwd"
  : > "$dir/fake/refuse-cd"
  out=$(run_control "$dir" rl13 relaunch --harness codex --note "carry this forward"); rc=$?
  expect_code 1 "$rc" "a failed launch should fail closed"$'\n'"$out"
  assert_contains "$out" "no agent is running" "the failure should say no agent is running"
  assert_contains "$out" "$dir/wt" "the failure should say where the work is preserved"
  [ "$(cat "$dir/home/state/rl13.meta")" = "$before" ] \
    || fail "a failed launch must keep the prior durable record"
  [ "$(journal_field "$dir" rl13 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed phase, got '$(journal_field "$dir" rl13 phase)'"
  [ "$(journal_field "$dir" rl13 rollback)" = "prior-record-kept" ] \
    || fail "the journal should record what the rollback did"
  assert_grep "carry this forward" "$dir/home/data/rl13/brief.md" \
    "the progress note must survive so a later recovery still has it"
  pass "fm-control relaunch: a launch failure after the stop keeps the prior record and reports the real state"
}

test_prepublication_failure_keeps_concurrent_durable_metadata() {
  local dir control_pid link_out rc i=0
  dir=$(new_case rollback-race rl30)
  add_ship_task "$dir" rl30 claude
  printf '%s' "$dir/proj" > "$dir/fake/exit-cwd"
  : > "$dir/fake/refuse-cd"
  FM_FAKE_CWD_RACE_READY="$dir/cwd-race-ready" \
    run_control "$dir" rl30 relaunch --harness codex --note "preserve concurrent metadata" \
      > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$dir/cwd-race-ready" ] && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$dir/cwd-race-ready" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach its pre-publication endpoint check"
  }
  link_out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    "$X_LINK" rl30 request-30 --carry-count 2 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 2>&1); rc=$?
  expect_code 0 "$rc" "concurrent durable metadata publication should succeed"$'\n'"$link_out"
  wait "$control_pid"; rc=$?
  expect_code 1 "$rc" "the staged pre-publication launch failure should fail closed"
  [ "$(meta_field "$dir" rl30 x_request)" = request-30 ] \
    || fail "rollback erased the concurrent X request"
  [ "$(meta_field "$dir" rl30 x_followups)" = 2 ] \
    || fail "rollback erased the concurrent follow-up count"
  [ "$(journal_field "$dir" rl30 rollback)" = prior-record-kept ] \
    || fail "pre-publication rollback should leave the live record untouched"
  pass "fm-control relaunch: unpublished rollback keeps concurrent durable metadata"
}

test_post_publication_launch_failure_keeps_the_new_record() {
  local dir out rc
  dir=$(new_case published rl24)
  add_ship_task "$dir" rl24 claude
  printf 'codex' > "$dir/fake/becomes"
  out=$(FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START=1 \
    run_control "$dir" rl24 relaunch --harness codex --note "keep the published record"); rc=$?
  expect_code 1 "$rc" "a post-publication launch failure should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl24 harness)" = codex ] \
    || fail "a published replacement record must not be rewritten to the prior harness"
  [ -n "$(meta_field "$dir" rl24 control_relaunch_tx)" ] \
    || fail "the published replacement record should identify its relaunch transaction"
  [ "$(journal_field "$dir" rl24 rollback)" = none-new-record-kept ] \
    || fail "the journal should record that the published replacement record was kept"
  pass "fm-control relaunch: post-publication failure keeps the new durable record"
}

test_stop_transport_failure_reconciles_a_dead_agent() {
  local dir out rc
  dir=$(new_case stopfail rl25)
  add_ship_task "$dir" rl25 claude
  out=$(FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP=1 \
    run_control "$dir" rl25 relaunch --note "preserve this after stop"); rc=$?
  expect_code 1 "$rc" "a stop transport failure should fail closed"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail "the fixture should stop the old agent before reporting transport failure"
  [ "$(journal_field "$dir" rl25 phase)" = failed:stopping ] \
    || fail "the journal should retain the pre-stop phase on a partial stop"
  [ "$(journal_field "$dir" rl25 rollback)" = prior-record-kept-agent-dead ] \
    || fail "rollback should reconcile the observed dead agent"
  assert_contains "$out" "no agent is running" "the failure should report the reconciled dead state"
  assert_grep "preserve this after stop" "$dir/home/data/rl25/brief.md" \
    "the progress note should survive once the old agent has stopped"
  pass "fm-control relaunch: partial stop reconciles actual agent state"
}

test_complete_journal_failure_rolls_back_from_durable_phase() {
  local dir out rc real_mv
  dir=$(new_case completejournal rl27)
  add_ship_task "$dir" rl27 claude
  printf 'codex' > "$dir/fake/becomes"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL=1 \
    run_control "$dir" rl27 relaunch --harness codex --note "keep durable phase honest"); rc=$?
  expect_code 1 "$rc" "a failed complete journal replacement should fail closed"$'\n'"$out"
  [ "$(journal_field "$dir" rl27 phase)" = failed:launching ] \
    || fail "rollback should start from the last durable launching phase"
  [ "$(journal_field "$dir" rl27 rollback)" = none-new-agent-confirmed ] \
    || fail "rollback should retain the confirmed-running replacement"
  [ "$(meta_field "$dir" rl27 harness)" = codex ] \
    || fail "journal failure must not rewrite the published replacement record"
  assert_contains "$out" "replacement is running" \
    "journal failure should report the confirmed-running replacement"
  assert_not_contains "$out" "no running agent could be confirmed" \
    "journal failure should not contradict the confirmed agent state"
  pass "fm-control relaunch: failed journal replacement preserves durable phase"
}

test_prepublication_abort_retires_replacement_wiring_and_busy_state() {
  local dir out rc real_mv meta
  dir=$(new_case prepublishcleanup rl28)
  add_ship_task "$dir" rl28 claude
  meta="$dir/home/state/rl28.meta"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" rl28 relaunch --note "clean partial replacement state"); rc=$?
  expect_code 1 "$rc" "a failed metadata publication should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl28 harness)" = claude ] \
    || fail "a failed publication should retain the prior durable record"
  [ ! -e "$dir/wt/.claude/settings.local.json" ] \
    || fail "an aborted replacement should remove its harness wiring"
  [ ! -e "$dir/home/state/rl28.busy-gen" ] \
    || fail "an aborted replacement should retire its busy generation"
  [ ! -e "$dir/home/state/rl28.busy-state" ] \
    || fail "an aborted replacement should remove its seeded busy record"
  [ "$(journal_field "$dir" rl28 rollback)" = prior-record-kept ] \
    || fail "the journal should record the unpublished replacement rollback"
  pass "fm-spawn relaunch: prepublication abort removes replacement state"
}

test_journal_records_the_checkpoint_it_proved() {
  local dir head
  dir=$(new_case journal rl14)
  add_ship_task "$dir" rl14 claude
  printf 'scratch\n' > "$dir/wt/uncommitted.txt"
  head=$(git -C "$dir/wt" rev-parse HEAD)
  run_control "$dir" rl14 relaunch --note "keeping the scratch file" >/dev/null
  [ "$(journal_field "$dir" rl14 worktree_head)" = "$head" ] \
    || fail "the checkpoint should record the head it preserved"
  [ "$(journal_field "$dir" rl14 worktree_dirty)" = yes ] \
    || fail "the checkpoint should record that uncommitted work was present"
  [ -f "$dir/wt/uncommitted.txt" ] || fail "uncommitted work must survive a relaunch"
  pass "fm-control relaunch: the checkpoint records the exact unlanded work it preserved"
}

# --- secondmate child-work safety -------------------------------------------

test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter() {
  local dir home out rc
  dir=$(new_case sm sm1)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  {
    echo "window=fmses:fm-sm1"
    echo "endpoint_task_id=sm1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm1.meta"
  printf '%s\n' "fm-sm1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  # No --note: a secondmate reconciles its own home's records at startup, so
  # the note is optional there.
  out=$(run_control "$dir" sm1 relaunch); rc=$?
  expect_code 0 "$rc" "a checkpointed secondmate should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm1 children)" = 2 ] \
    || fail "the checkpoint must account for the secondmate's child work, got '$(journal_field "$dir" sm1 children)'"
  assert_not_contains "$out" "requires --note" "a secondmate relaunch must not demand a progress note"
  [ "$(cat "$dir/smhome/data/charter.md")" = "# charter" ] \
    || fail "a secondmate's standing charter must never be rewritten by a relaunch"
  assert_present "$dir/smhome/state/c1.meta" "child records must survive the relaunch"
  assert_present "$dir/smhome/state/c2.meta" "child records must survive the relaunch"
  pass "fm-control relaunch: a secondmate's child work is accounted for and its charter is left alone"
}

test_secondmate_relaunch_refuses_an_unmarked_home() {
  local dir home out rc
  dir=$(new_case smbad sm2)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state"
  printf 'someone-else\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm2"
    echo "endpoint_task_id=sm2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
  } > "$home/state/sm2.meta"
  printf '%s\n' "fm-sm2" > "$dir/fake/windows"
  out=$(run_control "$dir" sm2 relaunch); rc=$?
  expect_code 1 "$rc" "a home marked for another secondmate should refuse"
  assert_contains "$out" "not marked as its own seeded secondmate home" \
    "the refusal should name the identity mismatch"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a secondmate home that is not this secondmate's is refused"
}

test_secondmate_checkpoint_refuses_unreadable_child_state() {
  local dir home out rc
  dir=$(new_case smchildren sm5)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state/bad.meta"
  printf 'sm5\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm5"
    echo "endpoint_task_id=sm5"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "home=$dir/smhome"
  } > "$home/state/sm5.meta"
  printf '%s\n' "fm-sm5" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "a non-readable child record should refuse"
  assert_contains "$out" "not a readable regular file" "the refusal should name the unreadable child record"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child record failure must not stop the secondmate"
  rmdir "$dir/smhome/state/bad.meta"
  cat > "$dir/fakebin/find" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$dir/fakebin/find"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "failed child-state traversal should refuse"
  assert_contains "$out" "child records cannot be traversed" \
    "the refusal should preserve a find traversal failure"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child traversal failure must not stop the secondmate"
  pass "fm-control relaunch: unreadable and untraversable child state fails checkpoint"
}

test_concurrent_relaunch_is_refused() {
  local dir out rc lock holder i
  dir=$(new_case lock rl19)
  add_ship_task "$dir" rl19 claude
  lock="$dir/home/state/.control-rl19.lock"
  # A live holder of this task's control lock, taken through the same lock
  # library fm-control uses.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  i=0
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || { kill "$holder" 2>/dev/null; fail "could not stage a held control lock"; }
  out=$(run_control "$dir" rl19 relaunch --note "concurrent"); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "a second concurrent control action should refuse"
  assert_contains "$out" "another lifecycle action is already running" \
    "the refusal should name the concurrent action"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused concurrent relaunch must not stop the agent"
  pass "fm-control relaunch: two control actions on one task serialize instead of interleaving"
}

# shellcheck disable=SC2031
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock() {
  local dir out rc lock holder i=0
  dir=$(new_case spawnlock rl26)
  add_ship_task "$dir" rl26 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.control-rl26.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the lifecycle lock"
  out=$(run_spawn "$dir" rl26 --relaunch --harness claude); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "direct relaunch spawn should refuse a held lifecycle lock"
  assert_contains "$out" "another lifecycle action is already running" \
    "direct relaunch spawn should name lifecycle contention"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "contended direct relaunch spawn must deliver no launch bytes"
  pass "fm-spawn relaunch: direct entry participates in lifecycle serialization"
}

# shellcheck disable=SC2031
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution() {
  local dir out rc lock holder i=0
  dir=$(new_case promotelock rl29)
  add_ship_task "$dir" rl29 claude
  lock="$dir/home/state/.control-rl29.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the promotion lifecycle lock"
  out=$(FM_HOME="$dir/home" "$PROMOTE" rl29 --mode direct-PR --yolo on 2>&1); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "promotion should refuse a concurrent lifecycle action"
  assert_contains "$out" "another lifecycle action is already running" \
    "promotion should lock before interpreting the task metadata"
  [ "$(meta_field "$dir" rl29 kind)" = ship ] \
    || fail "a contended promotion must leave task metadata unchanged"
  pass "fm-promote: promotion participates in lifecycle serialization"
}

# --- 6. fm-spawn --relaunch's own refusals -----------------------------------

# --- agy Gemini-only model guard ---------------------------------------------

# A fake agy whose account catalog lists Anthropic and OpenAI ids beside the
# Gemini ones, exactly as the real catalog does, so a refusal below comes from
# the Gemini-only rule and never from catalog validation.
add_fake_agy() {  # <case-dir>
  cat > "$1/fakebin/agy" <<'SH'
#!/usr/bin/env bash
case "$1" in
  models)
    printf 'gemini-4-argon-high\tGemini 4 Argon (High)\n'
    printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'
    printf 'claude-opus-5-5\tClaude Opus 5.5\n'
    printf 'gpt-6-sol\tGPT 6 Sol\n'
    ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/agy"
}

set_meta_model() {  # <case-dir> <id> <model>
  sed "s|^model=.*\$|model=$3|" "$1/home/state/$2.meta" > "$1/home/state/$2.meta.tmp"
  mv "$1/home/state/$2.meta.tmp" "$1/home/state/$2.meta"
}

# assert_agy_relaunch_refused_before_stop <case-dir> <id> <prior-cmd> <brief-before> <meta-before> <label>
assert_agy_relaunch_refused_before_stop() {
  local dir=$1 id=$2 prior=$3 brief_before=$4 meta_before=$5 label=$6
  [ "$(cat "$dir/fake/command")" = "$prior" ] || fail "$label: a refused relaunch must not stop the running agent"
  [ ! -s "$dir/fake/literal" ] || fail "$label: a refused relaunch must send nothing: $(cat "$dir/fake/literal")"
  [ "$(cat "$dir/home/data/$id/brief.md")" = "$brief_before" ] || fail "$label: a refused relaunch must not touch the instructions"
  [ "$(cat "$dir/home/state/$id.meta")" = "$meta_before" ] || fail "$label: a refused relaunch must leave the record byte-identical"
  [ ! -e "$dir/home/state/$id.control-relaunch" ] || fail "$label: a refused relaunch must open no transaction journal"
  [ ! -e "$dir/home/state/$id.agy-hooks" ] || fail "$label: a refused relaunch must write no agy hook root"
}

test_agy_relaunch_refuses_non_gemini_models_before_stop() {
  local model n=0 id dir out rc brief_before meta_before label
  # Switching a running task onto agy.
  for model in claude-opus-5-5 gpt-6-sol @none @empty; do
    n=$((n + 1))
    id="rl-agy-switch-$n"
    label="switch onto agy with model $model"
    dir=$(new_case agyswitch "$id")
    add_ship_task "$dir" "$id" claude
    add_fake_agy "$dir"
    printf agy > "$dir/fake/becomes"
    brief_before=$(cat "$dir/home/data/$id/brief.md")
    meta_before=$(cat "$dir/home/state/$id.meta")
    case "$model" in
      @none) out=$(run_control "$dir" "$id" relaunch --harness agy --note "move to agy"); rc=$? ;;
      @empty) out=$(run_control "$dir" "$id" relaunch --harness agy --model '' --note "move to agy"); rc=$? ;;
      *) out=$(run_control "$dir" "$id" relaunch --harness agy --model "$model" --note "move to agy"); rc=$? ;;
    esac
    expect_code 1 "$rc" "$label must refuse"$'\n'"$out"
    case "$model" in
      @none) assert_contains "$out" "agy runs Gemini models only and needs an explicit gemini-* model, but none was given" "$label: refusal missing" ;;
      @empty) assert_contains "$out" "--model requires a non-empty value" "$label: refusal missing" ;;
      *) assert_contains "$out" "agy runs Gemini models only; refusing model '$model'" "$label: refusal missing" ;;
    esac
    [ "$model" = @empty ] || assert_contains "$out" "use the claude harness for Anthropic models or the codex harness for OpenAI models" \
      "$label: the refusal did not point at each vendor's own harness"
    assert_agy_relaunch_refused_before_stop "$dir" "$id" claude "$brief_before" "$meta_before" "$label"
  done

  # Relaunching an agy task whose record carries a non-Gemini or no model.
  for model in claude-opus-5-5 gpt-6-sol default; do
    n=$((n + 1))
    id="rl-agy-same-$n"
    label="same-harness agy relaunch with recorded model $model"
    dir=$(new_case agysame "$id")
    add_ship_task "$dir" "$id" agy
    add_fake_agy "$dir"
    set_meta_model "$dir" "$id" "$model"
    printf agy > "$dir/fake/command"
    printf agy > "$dir/fake/becomes"
    brief_before=$(cat "$dir/home/data/$id/brief.md")
    meta_before=$(cat "$dir/home/state/$id.meta")
    out=$(run_control "$dir" "$id" relaunch --note "same runtime"); rc=$?
    expect_code 1 "$rc" "$label must refuse"$'\n'"$out"
    if [ "$model" = default ]; then
      assert_contains "$out" "none was given" "$label: refusal missing"
    else
      assert_contains "$out" "refusing model '$model'" "$label: refusal missing"
    fi
    assert_agy_relaunch_refused_before_stop "$dir" "$id" agy "$brief_before" "$meta_before" "$label"
  done
  pass "fm-control relaunch: agy refuses Anthropic, OpenAI, empty, and omitted models before the note, the journal, or the stop"
}

test_agy_relaunch_allows_gemini_models() {
  local dir out rc id
  id=rl-agy-allow-1
  dir=$(new_case agyallow "$id")
  add_ship_task "$dir" "$id" claude
  add_fake_agy "$dir"
  printf agy > "$dir/fake/becomes"
  out=$(run_control "$dir" "$id" relaunch --harness agy --model gemini-4-argon-high --note "move to agy"); rc=$?
  expect_code 0 "$rc" "a relaunch onto agy with a Gemini model should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" harness)" = agy ] || fail "the record should follow the switch onto agy"
  [ "$(meta_field "$dir" "$id" model)" = gemini-4-argon-high ] || fail "the Gemini model should be recorded"
  assert_contains "$(cat "$dir/fake/literal")" "--model 'gemini-4-argon-high' " "the agy launch did not carry the Gemini model"

  id=rl-agy-allow-2
  dir=$(new_case agyallow "$id")
  add_ship_task "$dir" "$id" agy
  add_fake_agy "$dir"
  set_meta_model "$dir" "$id" gemini-3.8-flash-high
  printf agy > "$dir/fake/command"
  printf agy > "$dir/fake/becomes"
  out=$(run_control "$dir" "$id" relaunch --note "same runtime"); rc=$?
  expect_code 0 "$rc" "a same-harness agy relaunch on its Gemini model should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" "$id" model)" = gemini-3.8-flash-high ] || fail "the recorded Gemini model should carry across"
  assert_contains "$(cat "$dir/fake/literal")" "--model 'gemini-3.8-flash-high' " "the agy relaunch did not carry its Gemini model"
  pass "fm-control relaunch: agy relaunches on explicit gemini-* models"
}

# fm-spawn --relaunch is also reachable directly; it refuses on its own,
# before anything is sent into the endpoint.
test_spawn_relaunch_refuses_non_gemini_agy_models() {
  local model n=0 id dir out rc meta_before
  for model in claude-opus-5-5 gpt-6-sol @none; do
    n=$((n + 1))
    id="rl-agy-spawn-$n"
    dir=$(new_case agyspawn "$id")
    add_ship_task "$dir" "$id" agy
    add_fake_agy "$dir"
    printf 'zsh' > "$dir/fake/command"
    meta_before=$(cat "$dir/home/state/$id.meta")
    if [ "$model" = @none ]; then
      out=$(run_spawn "$dir" "$id" --relaunch); rc=$?
      expect_code 1 "$rc" "a direct agy relaunch without a model must refuse"$'\n'"$out"
      assert_contains "$out" "none was given" "the direct relaunch refusal did not say no model was given"
    else
      out=$(run_spawn "$dir" "$id" --relaunch --model "$model"); rc=$?
      expect_code 1 "$rc" "a direct agy relaunch on $model must refuse"$'\n'"$out"
      assert_contains "$out" "refusing model '$model'" "the direct relaunch refusal did not name $model"
    fi
    [ ! -s "$dir/fake/literal" ] || fail "a refused direct relaunch must send nothing: $(cat "$dir/fake/literal")"
    [ "$(cat "$dir/home/state/$id.meta")" = "$meta_before" ] || fail "a refused direct relaunch must leave the record byte-identical"
    [ ! -e "$dir/home/state/$id.agy-hooks" ] || fail "a refused direct relaunch must write no agy hook root"
  done
  id=rl-agy-spawn-ok
  dir=$(new_case agyspawn "$id")
  add_ship_task "$dir" "$id" agy
  add_fake_agy "$dir"
  printf 'zsh' > "$dir/fake/command"
  printf agy > "$dir/fake/becomes"
  out=$(run_spawn "$dir" "$id" --relaunch --model gemini-4-argon-high); rc=$?
  expect_code 0 "$rc" "a direct agy relaunch on a Gemini model should launch"$'\n'"$out"
  assert_contains "$(cat "$dir/fake/literal")" "--model 'gemini-4-argon-high' " "the direct agy relaunch did not carry its Gemini model"
  pass "fm-spawn --relaunch: agy refuses non-Gemini and omitted models on its own and launches on a Gemini one"
}

test_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case live rl15)
  add_ship_task "$dir" rl15 claude
  out=$(run_spawn "$dir" rl15 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching into a live endpoint should refuse"
  assert_contains "$out" "positively agent-free endpoint" "the refusal should demand an agent-free endpoint"
  assert_contains "$out" "fm-control.sh rl15 exit" "the refusal should point at the way to stop it"
  pass "fm-spawn --relaunch: refuses to launch a second agent into a live endpoint"
}

test_spawn_relaunch_recreates_a_missing_endpoint() {
  local dir out rc window_after
  dir=$(new_case missing-spawn rl-missing)
  add_ship_task "$dir" rl-missing claude
  : > "$dir/fake/windows"
  printf 'zsh' > "$dir/fake/command"
  out=$(TMUX='' run_spawn "$dir" rl-missing --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "relaunching a missing endpoint should recreate it"$'\n'"$out"
  window_after=$(meta_field "$dir" rl-missing window)
  [ -n "$window_after" ] || fail "missing-endpoint relaunch published no endpoint"
  case "$window_after" in
    *:fm-rl-missing) ;;
    *) fail "missing-endpoint relaunch published $window_after, not a recreated fm-rl-missing endpoint" ;;
  esac
  [ "$(meta_field "$dir" rl-missing worktree)" = "$dir/wt" ] \
    || fail "missing-endpoint relaunch replaced the recorded copy"
  grep -Fxq -- "fm-rl-missing" "$dir/fake/windows" \
    || fail "missing-endpoint relaunch did not create a replacement window"
  assert_grep "encode launch-brief" "$dir/fake/literal" \
    "the replacement should have been launched into the new endpoint"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "the recreated endpoint did not launch the replacement agent"
  pass "fm-spawn --relaunch: a missing endpoint is recreated into the recorded copy"
}

test_spawn_relaunch_closes_recreated_endpoint_on_temp_refusal() {
  local dir id=rl-missing-temp meta out rc
  dir=$(new_case missing-temp "$id")
  add_ship_task "$dir" "$id" claude
  : > "$dir/fake/windows"
  printf 'zsh' > "$dir/fake/command"
  mkdir "$dir/private-temp"
  meta="$dir/home/state/$id.meta"
  printf 'tasktmp=%s\n' "$dir/private-temp" >> "$meta"
  cp "$meta" "$dir/meta.before"
  cat > "$dir/fakebin/mkdir" <<'SH'
#!/usr/bin/env bash
base=${FM_FAKE_DIR%/*}
/bin/mkdir "$@" || exit
if [ "${*: -1}" = "$base/private-temp/gotmp" ]; then
  [ -s "$FM_FAKE_DIR/windows" ] || exit 1
  mv "$base/private-temp" "$base/moved-temp"
fi
SH
  chmod +x "$dir/fakebin/mkdir"
  out=$(TMUX='' run_spawn "$dir" "$id" --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "recreated endpoint relaunch should refuse the changed temp root: $out"
  assert_contains "$out" "temporary directory changed before metadata publication" \
    "relaunch did not reach the temp publication check"
  cmp -s "$dir/meta.before" "$meta" || fail "the refusal did not preserve the prior task record"
  [ ! -s "$dir/fake/windows" ] || fail "the refusal leaked the recreated window"
  pass "fm-spawn closes an unpublished replacement endpoint after temp-root refusal"
}

test_control_relaunch_recreates_a_missing_endpoint() {
  local dir out rc window_after
  dir=$(new_case missing-control rl-missctl)
  add_ship_task "$dir" rl-missctl claude
  : > "$dir/fake/windows"
  printf 'zsh' > "$dir/fake/command"
  out=$(TMUX='' run_control "$dir" rl-missctl relaunch --note "pane was closed; continue"); rc=$?
  expect_code 0 "$rc" "control relaunch of a missing endpoint should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl-missctl harness=claude from=claude" \
    "the outcome should name the missing-endpoint relaunch"
  window_after=$(meta_field "$dir" rl-missctl window)
  [ -n "$window_after" ] || fail "control relaunch published no endpoint"
  case "$window_after" in
    *:fm-rl-missctl) ;;
    *) fail "control relaunch published $window_after, not a recreated fm-rl-missctl endpoint" ;;
  esac
  [ "$(meta_field "$dir" rl-missctl worktree)" = "$dir/wt" ] \
    || fail "control relaunch replaced the recorded copy"
  ! grep -Fq "/exit" "$dir/fake/literal" \
    || fail "a missing endpoint must not be sent an exit command"
  assert_grep "encode launch-brief" "$dir/fake/literal" \
    "the replacement should have been launched into the recreated endpoint"
  [ "$(journal_field "$dir" rl-missctl phase)" = complete ] \
    || fail "the transaction journal should end complete"
  pass "fm-control relaunch: a missing endpoint is recreated instead of becoming a one-way door"
}

test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher() {
  local scenario=${1:-normal} dir out rc task_tmp=/tmp/fm-rl-hmiss meta shell_pid='' shell_survived=0 ps_bin=ps
  dir=$(new_case "missing-herdr-$scenario" rl-hmiss)
  add_ship_task "$dir" rl-hmiss claude
  meta="$dir/home/state/rl-hmiss.meta"
  if [ "$scenario" != normal ]; then
    task_tmp="$dir/private-temp"
    mkdir "$task_tmp"
  fi
  {
    echo "window=fmses:w1:p2"
    echo "endpoint_task_id=rl-hmiss"
    echo "worktree=$dir/wt"
    echo "project=$dir/proj"
    echo "harness=claude"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=$task_tmp"
    echo "model=default"
    echo "effort=default"
    echo "backend=herdr"
    echo "herdr_session=fmses"
    echo "herdr_workspace_id=w1"
    echo "herdr_tab_id=w1:t2"
    echo "herdr_pane_id=w1:p2"
    echo "herdr_terminal_id=term-old"
  } > "$meta"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
WT_DIR=${D%/fake}/wt
cmd="${1:-} ${2:-}"
scenario=${FM_HERDR_ABORT_CASE:-}
if [ "$cmd" = 'pane get' ] && [ "${3:-}" = w2:p3 ] && [ -e "$D/signaled" ]; then
  if [ ! -e "$D/poll-started" ]; then
    : > "$D/poll-started"
    case "$scenario" in
      signal-timeout)
        jq 'map(.focused = (.workspace_id == "w4"))' "$D/workspaces" > "$D/focus" &&
          mv "$D/focus" "$D/workspaces" || exit 1
        /bin/sleep 12
        ;;
      unsafe-kill|escalated-focus)
        jq 'map(.focused = (.workspace_id == "w3"))' "$D/workspaces" > "$D/focus" &&
          mv "$D/focus" "$D/workspaces" || exit 1
        ;;
    esac
  fi
  case "$scenario" in
    escalated-focus|workspace-timeout|workspace-survives)
      if [ -e "$D/herdr-created" ] && ! kill -0 "$FM_FIXTURE_SHELL_PID" 2>/dev/null; then
        jq --arg scenario "$scenario" '
          if $scenario == "workspace-survives" then (.[] | select(.workspace_id == "w2")).active_tab_id = "w2:t4"
          else map(select(.workspace_id != "w2")) end
        ' "$D/workspaces" > "$D/focus" &&
          mv "$D/focus" "$D/workspaces" && unlink "$D/herdr-created" || exit 1
      fi
      ;;
  esac
fi
if [ -e "$D/workspaces" ] && [ ! -e "$D/read-started" ] && [ ! -e "$D/read-failed" ]; then
  stall=
  case "${FM_HERDR_ABORT_CASE:-}:$cmd" in
    failed-workspace-read:workspace\ list|failed-tab-read:tab\ list)
      printf '%s\n' "$cmd" > "$D/read-failed"
      exit 1
      ;;
    hung-workspace-read:workspace\ list|hung-tab-read:tab\ list) stall=1 ;;
    workspace-timeout:workspace\ list)
      [ -e "$D/herdr-created" ] || stall=1 ;;
    confirmed-after-timeout:tab\ list)
      [ "${4:-}" != w2 ] || stall=1 ;;
    hung-target-read:pane\ get)
      [ "${3:-}" != w2:p3 ] || [ ! -e "$D/focus-tab-listed" ] || stall=1 ;;
    failed-target-read:pane\ get)
      if [ "${3:-}" = w2:p3 ] && [ -e "$D/focus-tab-listed" ]; then
        printf '%s\n' "$cmd" > "$D/read-failed"
        exit 1
      fi
      ;;
  esac
  if [ -n "$stall" ]; then
    printf '%s\n' "$cmd" > "$D/read-started"
    /bin/sleep 12
    : > "$D/read-returned"
  fi
fi
case "$cmd" in
  "status --json")
    if [ -e "$D/workspaces" ]; then
      printf '{"client":{"version":"0.7.5","protocol":16},"server":{"running":true}}\n'
      exit 0
    fi
    printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n'
    exit 0 ;;
  "api schema")
    # shellcheck disable=SC2016
    printf '%s\n' '{"schemas":{"request":{"oneOf":[{"properties":{"method":{"const":"workspace.move"}}}],"$defs":{"WorkspaceMoveParams":{"required":["workspace_id","insert_index"],"properties":{"insert_index":{"type":"integer"}}}}}}}'
    exit 0 ;;
  "session list")
    printf '{"sessions":[{"name":"fmses","running":true,"socket_path":"%s/herdr.sock"}]}\n' "$D"
    exit 0 ;;
  "terminal title")
    printf '{"result":{"reason":"no_foreground_client"}}\n'
    exit 0 ;;
  "agent get")
    pane=${3:-}
    if [ "$pane" = "w2:p3" ] && [ -e "$D/herdr-launched" ]; then
      printf '{"result":{"agent":{"agent_status":"working"}}}\n'
      exit 0
    fi
    if [ "$pane" = "w2:p3" ] && [ -e "$D/herdr-created" ]; then
      printf '{"error":{"code":"agent_not_found","message":"no agent registered for %s"}}\n' "$pane"
      exit 1
    fi
    printf '{"error":{"code":"pane_not_found","message":"pane target %s not found"}}\n' "$pane"
    exit 1 ;;
  "pane get")
    pane=${3:-}
    if [ "$pane" = "w2:p1" ]; then
      printf '{"result":{"pane":{"pane_id":"w2:p1","tab_id":"w2:t1","workspace_id":"w2","foreground_cwd":"%s"}}}\n' "$WT_DIR"
      exit 0
    fi
    if [ "$pane" = "w2:p3" ] && [ -e "$D/herdr-created" ]; then
      if [ -e "$D/pane-relocated" ]; then
        printf '{"result":{"pane":{"pane_id":"w2:p3","tab_id":"w1:t1","workspace_id":"w1","terminal_id":"term-new"}}}\n'
        exit 0
      fi
      printf '{"result":{"pane":{"pane_id":"w2:p3","tab_id":"w2:t3","workspace_id":"w2","terminal_id":"term-new","foreground_cwd":"%s"}}}\n' "$WT_DIR"
      exit 0
    fi
    printf '{"error":{"code":"pane_not_found","message":"pane target %s not found"}}\n' "$pane"
    exit 1 ;;
  "tab get")
    tab=${3:-}
    if [ "$tab" = "w3:t1" ] && [ -e "$D/workspaces" ]; then
      printf '{"result":{"tab":{"tab_id":"w3:t1","workspace_id":"w3"}}}\n'
      exit 0
    fi
    if [ "$tab" = "w1:t1" ] && [ -e "$D/workspaces" ]; then
      printf '{"result":{"tab":{"tab_id":"w1:t1","workspace_id":"w1"}}}\n'
      exit 0
    fi
    if [ "$tab" = "w2:t1" ]; then
      printf '{"result":{"tab":{"tab_id":"w2:t1","workspace_id":"w2"}}}\n'
      exit 0
    fi
    if [ "$tab" = "w2:t3" ] && [ -e "$D/herdr-created" ]; then
      printf '{"result":{"tab":{"tab_id":"w2:t3","workspace_id":"w2"}}}\n'
      exit 0
    fi
    printf '{"error":{"code":"tab_not_found","message":"tab target %s not found"}}\n' "$tab"
    exit 1 ;;
  "pane process-info")
    if [ -n "${FM_FIXTURE_SHELL_PID:-}" ] && [ -e "$D/workspaces" ]; then
      case "$scenario" in
        signal-timeout|unsafe-hup)
          jq 'map(.focused = (.workspace_id == "w3"))' "$D/workspaces" > "$D/focus" &&
            mv "$D/focus" "$D/workspaces" || exit 1
          ;;
      esac
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w2:p3","shell_pid":%s,"foreground_process_group_id":%s,"foreground_processes":[{"pid":%s,"name":"bash","argv":["bash"]}]}}}\n' \
        "$FM_FIXTURE_SHELL_PID" "$FM_FIXTURE_SHELL_PID" "$FM_FIXTURE_SHELL_PID"
      exit 0
    fi
    if [ "${FM_HERDR_ABORT_CASE:-}" = slow-proof ] && [ -e "$D/workspaces" ]; then
      /bin/sleep 0.8
      printf '%s\n' sample >> "$D/proof-replies"
    fi
    if [ -e "$D/herdr-launched" ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w2:p3","shell_pid":2,"foreground_processes":[{"pid":123,"name":"claude","argv":["claude"],"cmdline":"claude"}]}}}\n'
    else
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w2:p3","shell_pid":2,"foreground_processes":[{"pid":100,"name":"bash","argv":["bash"],"cmdline":"bash"}]}}}\n'
    fi
    exit 0 ;;
  "workspace list")
    if [ -e "$D/workspaces" ]; then
      jq '{result: {workspaces: .}}' "$D/workspaces"
      exit $?
    fi
    printf '{"result":{"workspaces":[{"workspace_id":"w2","label":"firstmate"}]}}\n'
    exit 0 ;;
  "tab list")
    if [ -e "$D/workspaces" ]; then
      [ "$4" != w1 ] || : > "$D/focus-tab-listed"
      jq --arg workspace "$4" '{result: {tabs: [.[] | select(.workspace_id == $workspace) |
        {tab_id: .active_tab_id, workspace_id, focused}]}}' "$D/workspaces"
      exit $?
    fi
    printf '{"result":{"tabs":[{"tab_id":"w2:t1","label":"super","workspace_id":"w2","pane_id":"w2:p1"}]}}\n'
    exit 0 ;;
  "tab create")
    : > "$D/herdr-created"
    printf '{"result":{"tab":{"tab_id":"w2:t3"},"root_pane":{"pane_id":"w2:p3","terminal_id":"term-new"}}}\n'
    exit 0 ;;
  "pane list")
    if [ -e "$D/workspaces" ]; then
      [ "$scenario" != stale-membership ] || : > "$D/pane-relocated"
      case "$scenario" in
        stale-membership|hung-close|close-confirmed|confirmed-after-timeout|close-rejected|restore-rejected)
          printf '{"result":{"panes":[{"pane_id":"w2:p3","tab_id":"w2:t3"},{"pane_id":"w2:p4","tab_id":"w2:t3"}]}}\n' ;;
        workspace-survives)
          if [ -e "$D/herdr-created" ]; then
            printf '{"result":{"panes":[{"pane_id":"w2:p3","tab_id":"w2:t3"}]}}\n'
          else
            printf '{"result":{"panes":[{"pane_id":"w2:p4","tab_id":"w2:t4"}]}}\n'
          fi ;;
        *) printf '{"result":{"panes":[{"pane_id":"w2:p3","tab_id":"w2:t3"}]}}\n' ;;
      esac
      exit 0
    fi
    printf '{"result":{"panes":[{"pane_id":"w2:p1","tab_id":"w2:t1"},{"pane_id":"w2:p3","tab_id":"w2:t3"}]}}\n'
    exit 0 ;;
  "pane close")
    [ "${3:-}" = w2:p3 ] && [ -e "$D/workspaces" ] || exit 1
    cp "$D/workspaces" "$D/close-started"
    case "$scenario" in
      close-confirmed|confirmed-after-timeout)
        unlink "$D/herdr-created"
        exit $? ;;
      close-rejected)
        : > "$D/close-returned"
        exit 1 ;;
      singleton|slow-proof|hung-move|hung-rollback)
        jq 'map(select(.workspace_id != "w2") | .focused = (.workspace_id == "w3"))' \
          "$D/workspaces" > "$D/focus" && mv "$D/focus" "$D/workspaces" && unlink "$D/herdr-created"
        exit $? ;;
    esac
    jq 'map(.focused = (.workspace_id == "w3"))' "$D/workspaces" > "$D/focus" &&
      mv "$D/focus" "$D/workspaces" || exit 1
    if [ "${FM_HERDR_ABORT_CASE:-}" = hung-close ]; then
      /bin/sleep 12
    fi
    : > "$D/close-returned"
    exit 1 ;;
  "tab focus")
    [ "${FM_HERDR_ABORT_CASE:-}" != restore-rejected ] || exit 1
    jq --arg tab "$3" 'map(.focused = (.active_tab_id == $tab))' "$D/workspaces" > "$D/focus" &&
      mv "$D/focus" "$D/workspaces"
    exit $? ;;
  "pane send-text"|"pane run")
    payload=${4:-}
    printf '%s\n' "$payload" >> "$D/literal"
    case "$payload" in
      'printf '*)
        pane_path=${FM_FAKE_PANE_PATH:-$PATH}
        ( set -C; export PATH="$pane_path"; eval "$payload" ) || exit 1
        ;;
      *'encode launch-brief'*) : > "$D/herdr-launched" ;;
    esac
    exit 0 ;;
  "pane send-keys")
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/herdr"

  if [ "$scenario" != normal ]; then
    cp "$meta" "$dir/meta.before"
    printf '%s\n' '[{"workspace_id":"w2","active_tab_id":"w2:t3","focused":false},{"workspace_id":"w1","active_tab_id":"w1:t1","focused":true},{"workspace_id":"w3","active_tab_id":"w3:t1","focused":false}]' > "$dir/fake/original-workspaces"
    if [ "$scenario" = active-target ]; then
      jq 'map(.focused = (.workspace_id == "w2"))' "$dir/fake/original-workspaces" > "$dir/active-workspaces"
      mv "$dir/active-workspaces" "$dir/fake/original-workspaces"
    fi
    case "$scenario" in
      signal-timeout|unsafe-hup|unsafe-kill|escalated-focus|workspace-timeout|workspace-survives)
        if [ "$scenario" != workspace-timeout ] && [ "$scenario" != workspace-survives ]; then
          jq --arg scenario "$scenario" '
            (sort_by(.workspace_id) + [{"workspace_id":"w4","active_tab_id":"w4:t1","focused":false}])
            | if $scenario == "signal-timeout" or $scenario == "escalated-focus"
              then [.[0], .[2], .[3], .[1]] else . end
          ' "$dir/fake/original-workspaces" > "$dir/signal-workspaces"
          mv "$dir/signal-workspaces" "$dir/fake/original-workspaces"
        fi
        /bin/bash -c 'trap '"'"': > "$1/signaled"; case "$2" in unsafe-kill|escalated-focus) ;; *) exit 0 ;; esac'"'"' HUP
          : > "$1/shell-ready"
          for ((i=0; i<750; i++)); do /bin/sleep 0.02; done' _ "$dir/fake" "$scenario" >/dev/null 2>&1 &
        shell_pid=$!
        local attempt
        for ((attempt=0; attempt<100; attempt++)); do
          [ ! -e "$dir/fake/shell-ready" ] || break
          /bin/sleep 0.01
        done
        assert_present "$dir/fake/shell-ready" "the signal fixture did not start"
        ps_bin="$dir/fakebin/herdr-ps"
        cat > "$ps_bin" <<'SH'
#!/bin/sh
case "$*" in
  "-axo pid=,ppid=") printf '%s 1\n' "$FM_FIXTURE_SHELL_PID" ;;
  "-p $FM_FIXTURE_SHELL_PID -o stat=") printf 'S\n' ;;
  "-p $FM_FIXTURE_SHELL_PID -o comm=") printf 'bash\n' ;;
  *) exit 1 ;;
esac
SH
        chmod +x "$ps_bin"
        ;;
    esac
    cat > "$dir/fakebin/mkdir" <<'SH'
#!/usr/bin/env bash
base=${FM_FAKE_DIR%/*}
/bin/mkdir "$@" || exit
if [ "${*: -1}" = "$base/private-temp/gotmp" ]; then
  mv "$base/private-temp" "$base/moved-temp" &&
    cp "$FM_FAKE_DIR/original-workspaces" "$FM_FAKE_DIR/workspaces"
fi
SH
    cat > "$dir/fakebin/workspace-move" <<'SH'
#!/usr/bin/env bash
set -e
workspaces="$FM_FAKE_DIR/workspaces"
jq --arg id "$2" --argjson at "$3" '
  (.[] | select(.workspace_id == $id)) as $target |
  map(select(.workspace_id != $id)) |
  .[:$at] + [$target] + .[$at:]
' "$workspaces" > "$workspaces.moved"
mv "$workspaces.moved" "$workspaces"
: > "$FM_FAKE_DIR/move-$3-started"
case "$FM_HERDR_ABORT_CASE:$3" in
  hung-move:3|hung-rollback:0) /bin/sleep 12 ;;
esac
: > "$FM_FAKE_DIR/move-$3-returned"
jq '{result: {type: "workspace_list", workspaces: .}}' "$workspaces"
SH
    chmod +x "$dir/fakebin/mkdir" "$dir/fakebin/workspace-move"
    out=$(unset HERDR_PANE_ID HERDR_SOCKET_PATH
      HERDR_SESSION=fmses FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=10 FM_BACKEND_HERDR_DEATH_CLOSE_POLLS=5 FM_HERDR_ABORT_CASE="$scenario" \
        FM_HERDR_PS_BIN="$ps_bin" FM_FIXTURE_SHELL_PID="$shell_pid" \
        FM_BACKEND_HERDR_WORKSPACE_MOVER="$dir/fakebin/workspace-move" \
        run_spawn "$dir" rl-hmiss --relaunch --harness claude); rc=$?
    if [ -n "$shell_pid" ]; then
      if kill -0 "$shell_pid" 2>/dev/null; then
        shell_survived=1
        kill "$shell_pid" 2>/dev/null || true
      fi
      wait "$shell_pid" 2>/dev/null || true
    fi
    expect_code 1 "$rc" "Herdr relaunch should refuse the changed temp root: $out"
    assert_contains "$out" "temporary directory changed before metadata publication" "relaunch did not reach scratch refusal"
    case "$scenario" in
      hung-move|hung-rollback|slow-proof|singleton)
        assert_absent "$dir/fake/close-started" "relaunch explicitly closed the last pane in a workspace"
        assert_present "$dir/fake/herdr-created" "relaunch did not retain the workspace's last pane"
        ;;
    esac
    case "$scenario" in
      hung-*-read|failed-*-read|active-target|stale-membership)
        assert_absent "$dir/fake/close-started" "relaunch attempted an unsafe close ($scenario)"
        assert_present "$dir/fake/herdr-created" "relaunch did not retain the replacement pane"
        if [ "$scenario" = stale-membership ]; then
          assert_present "$dir/fake/pane-relocated" "the fixture did not move the replacement into the active tab"
          assert_absent "$dir/fake/move-3-started" "relaunch moved a workspace after the replacement pane left it"
        fi
        ;;
      close-rejected)
        assert_present "$dir/fake/close-returned" "the fixture did not reject the close"
        assert_present "$dir/fake/herdr-created" "relaunch did not leave the rejected pane open"
        ;;
      signal-timeout)
        assert_present "$dir/fake/signaled" "relaunch did not signal the verified idle shell"
        assert_present "$dir/fake/poll-started" "the fixture did not stall the post-signal confirmation"
        assert_absent "$dir/fake/close-started" "relaunch attempted an unsafe close after the signal"
        ;;
      unsafe-hup|unsafe-kill|escalated-focus|workspace-timeout|workspace-survives)
        assert_absent "$dir/fake/close-started" "relaunch explicitly closed the last pane in a workspace"
        case "$scenario" in
          unsafe-hup)
            assert_absent "$dir/fake/signaled" "relaunch sent SIGHUP after the layout became unsafe"
            assert_present "$dir/fake/herdr-created" "relaunch did not retain the replacement pane"
            ;;
          unsafe-kill)
            assert_present "$dir/fake/poll-started" "the fixture did not switch workspaces after SIGHUP"
            expect_code 1 "$shell_survived" "relaunch sent SIGKILL after the layout became unsafe"
            ;;
          escalated-focus|workspace-timeout|workspace-survives)
            assert_present "$dir/fake/signaled" "relaunch did not signal the verified idle shell"
            assert_absent "$dir/fake/herdr-created" "the replacement pane did not close"
            assert_not_contains "$out" "warning: Herdr abort cleanup" "a confirmed close produced an abort warning"
            if [ "$scenario" = workspace-timeout ]; then
              assert_present "$dir/fake/move-3-returned" "the fixture did not reposition the workspace before removal"
              assert_present "$dir/fake/read-started" "the fixture did not stall workspace verification"
              assert_absent "$dir/fake/read-returned" "relaunch waited for stalled workspace verification"
              assert_absent "$dir/fake/move-0-started" "relaunch tried to move a workspace after confirming its last pane gone"
              assert_contains "$out" "did not confirm removal of the repositioned workspace" "relaunch hid the workspace warning"
            elif [ "$scenario" = workspace-survives ]; then
              assert_present "$dir/fake/move-3-returned" "the fixture did not reposition the workspace before pane removal"
              assert_not_contains "$out" "did not confirm removal of the repositioned workspace" "relaunch misreported the surviving workspace"
            fi
            ;;
        esac
        ;;
      close-confirmed|confirmed-after-timeout)
        assert_present "$dir/fake/close-started" "relaunch did not close its unpublished pane"
        assert_absent "$dir/fake/herdr-created" "the replacement pane is still open"
        if [ "$scenario" = confirmed-after-timeout ]; then
          assert_present "$dir/fake/read-started" "the fixture did not stall a planning read"
          assert_absent "$dir/fake/read-returned" "relaunch did not time out the planning read"
        fi
        ;;
      hung-move|hung-rollback)
        assert_present "$dir/fake/move-3-started" "the fixture did not move the workspace"
        assert_present "$dir/fake/move-0-started" "relaunch did not attempt to roll back the workspace move"
        if [ "$scenario" = hung-move ]; then
          assert_absent "$dir/fake/move-3-returned" "relaunch waited for stalled workspace repositioning"
          assert_present "$dir/fake/move-0-returned" "rollback did not have its own deadline"
        else
          assert_absent "$dir/fake/move-0-returned" "relaunch waited for stalled workspace rollback"
          assert_contains "$out" "could not restore the original workspace order after a failed removal" \
            "relaunch hid the workspace rollback warning"
        fi
        ;;
      hung-close)
        assert_present "$dir/fake/close-started" "relaunch did not attempt to close its unpublished pane"
        assert_absent "$dir/fake/close-returned" "relaunch waited for the stalled Herdr close"
        ;;
      slow-proof|singleton)
        assert_present "$dir/fake/move-0-returned" "relaunch did not roll back the preparatory move"
        if [ "$scenario" = slow-proof ]; then
          assert_present "$dir/fake/proof-replies" "the fixture did not return a slow proof sample"
          [ "$(grep -c '^sample$' "$dir/fake/proof-replies")" -le 5 ] || fail "slow proof samples exhausted the retry count"
        fi
        ;;
    esac
    case "$scenario" in
      hung-*-read)
        assert_present "$dir/fake/read-started" "the fixture did not stall a Herdr read"
        assert_absent "$dir/fake/read-returned" "relaunch waited for the stalled Herdr read"
        ;;
      failed-*-read)
        assert_present "$dir/fake/read-failed" "the fixture did not fail a Herdr read"
        ;;
    esac
    if [ "$scenario" != hung-rollback ]; then
      assert_not_contains "$out" "could not restore the original workspace order after a failed removal" \
        "relaunch reported an order failure without a failed order rollback"
    fi
    if [ "$scenario" = close-confirmed ] || [ "$scenario" = confirmed-after-timeout ]; then
      jq -e --slurpfile original "$dir/fake/original-workspaces" '. == $original[0]' \
        "$dir/fake/workspaces" >/dev/null || fail "closing the replacement pane disturbed focus or the remaining order"
      assert_not_contains "$out" "warning: Herdr abort cleanup" "a confirmed close produced a warning"
    elif [ "$scenario" = signal-timeout ] || [ "$scenario" = unsafe-hup ] || [ "$scenario" = escalated-focus ]; then
      jq -e 'map(select(.focused).active_tab_id) == ["w3:t1"]' "$dir/fake/workspaces" >/dev/null \
        || fail "relaunch did not preserve focus on the tab selected during cleanup"
    elif [ "$scenario" = workspace-timeout ]; then
      jq -e --slurpfile original "$dir/fake/original-workspaces" '. == ($original[0] | map(select(.workspace_id != "w2")))' \
        "$dir/fake/workspaces" >/dev/null || fail "pane removal disturbed focus or the remaining workspace order"
    elif [ "$scenario" = workspace-survives ]; then
      jq -e --slurpfile original "$dir/fake/original-workspaces" '
        . == ($original[0] | (.[] | select(.workspace_id == "w2")).active_tab_id = "w2:t4")
      ' "$dir/fake/workspaces" >/dev/null || fail "relaunch did not restore workspace order while preserving the added tab and focus"
    elif [ "$scenario" = restore-rejected ]; then
      jq -e 'map(select(.focused).active_tab_id) == ["w3:t1"]' "$dir/fake/workspaces" >/dev/null \
        || fail "the fixture did not leave focus on the neighboring tab"
      assert_contains "$out" "exact-tab restoration failed" "relaunch hid the rejected focus restoration"
      assert_not_contains "$out" "Herdr abort cleanup timed out" "a rejected focus restore was reported as a timeout"
    else
      jq -e --slurpfile original "$dir/fake/original-workspaces" '. == $original[0]' "$dir/fake/workspaces" >/dev/null \
        || fail "relaunch did not restore workspace order and the exact focused tab"
    fi
    case "$scenario" in
      failed-*-read|active-target|stale-membership|singleton|close-rejected|restore-rejected|unsafe-hup|unsafe-kill)
        expect_code 1 "$(printf '%s\n' "$out" | grep -Fc 'warning: Herdr abort cleanup could not confirm pane fmses:w2:p3 closed for rl-hmiss.')" \
          "relaunch should warn once that the pane close was unconfirmed"
        assert_not_contains "$out" "Herdr abort cleanup timed out" "an unconfirmed close was reported as a timeout"
        ;;
      close-confirmed|confirmed-after-timeout|escalated-focus|workspace-timeout|workspace-survives) ;;
      *)
        expect_code 1 "$(printf '%s\n' "$out" | grep -Fc 'warning: Herdr abort cleanup timed out for rl-hmiss at fmses:w2:p3.')" \
          "relaunch should warn once about the timed-out Herdr cleanup"
        assert_not_contains "$out" "Herdr abort cleanup could not confirm" "relaunch warned twice about the timeout"
        ;;
    esac
    cmp -s "$dir/meta.before" "$meta" || fail "the refusal did not preserve the prior Herdr record"
    assert_absent "${meta%/*}/.meta-rl-hmiss.lock" "relaunch retained the metadata lock after the Herdr request timed out"
    pass "fm-spawn protects Herdr presentation during abort cleanup ($scenario)"
    return 0
  fi

  # 1. Stale launcher pane refuses without mutating metadata.
  out=$(HERDR_SESSION=fmses HERDR_PANE_ID=w99:p99 HERDR_SOCKET_PATH="$dir/fake/herdr.sock" \
    run_control "$dir" rl-hmiss relaunch --note "stale launcher"); rc=$?
  expect_code 1 "$rc" "relaunch from a stale Herdr launcher pane should refuse"
  assert_contains "$out" "herdr launcher pane 'w99:p99' could not be read" \
    "stale launcher refusal should name w99:p99"
  [ "$(meta_field "$dir" rl-hmiss herdr_pane_id)" = "w1:p2" ] \
    || fail "stale launcher refusal mutated herdr_pane_id"

  # 2. Live launcher pane recreates the missing worker endpoint into w2:p3.
  out=$(HERDR_SESSION=fmses HERDR_PANE_ID=w2:p1 HERDR_SOCKET_PATH="$dir/fake/herdr.sock" \
    run_control "$dir" rl-hmiss relaunch --note "recover gone pane"); rc=$?
  expect_code 0 "$rc" "control relaunch of a missing Herdr endpoint from live launcher should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl-hmiss window)" = "fmses:w2:p3" ] \
    || fail "missing-endpoint Herdr relaunch did not publish fmses:w2:p3"
  [ "$(meta_field "$dir" rl-hmiss herdr_workspace_id)" = "w2" ] \
    || fail "missing-endpoint Herdr relaunch did not bind launcher workspace w2"
  [ "$(meta_field "$dir" rl-hmiss herdr_pane_id)" = "w2:p3" ] \
    || fail "missing-endpoint Herdr relaunch did not bind recreated pane w2:p3"
  [ "$(meta_field "$dir" rl-hmiss herdr_terminal_id)" = term-new ] \
    || fail "missing-endpoint Herdr relaunch did not publish the replacement terminal identity"
  [ "$(meta_field "$dir" rl-hmiss worktree)" = "$dir/wt" ] \
    || fail "missing-endpoint Herdr relaunch replaced the recorded worktree"

  # 3. Unset launcher env also recreates a missing Herdr endpoint without
  #    feeding the vanished worker pane into fm_backend_herdr_launcher_identity.
  rm -f "$dir/fake/herdr-created" "$dir/fake/herdr-launched"
  out=$(unset HERDR_PANE_ID HERDR_SOCKET_PATH; HERDR_SESSION=fmses \
    run_spawn "$dir" rl-hmiss --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "spawn relaunch of a missing Herdr endpoint without launcher env should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl-hmiss herdr_pane_id)" = "w2:p3" ] \
    || fail "spawn relaunch without launcher env did not recreate w2:p3"
  pass "fm-control/fm-spawn relaunch: Herdr missing endpoint is recreated without confusing worker pane for launcher"
}

test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection() {
  local dir meta target out rc
  dir=$(new_case symlink-meta rl37)
  add_ship_task "$dir" rl37 claude
  meta="$dir/home/state/rl37.meta"
  target="$dir/foreign-task-record"
  mv "$meta" "$target"
  ln -s "$target" "$meta"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
: > "$dir/relaunch-endpoint-inspected"
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl37 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching from symlinked metadata should refuse"
  assert_contains "$out" "task record resolves outside its authorized directory" \
    "relaunch did not identify the unsafe task record"
  [ -L "$meta" ] || fail "relaunch replaced or removed the symlinked record"
  assert_present "$target" "relaunch removed the foreign record target"
  assert_absent "$dir/relaunch-endpoint-inspected" \
    "relaunch inspected or acted on an endpoint from unsafe metadata"
  pass "fm-spawn --relaunch: symlinked records refuse before inspection"
}

test_spawn_relaunch_keeps_its_early_meta_lock_continuous() {
  local dir lock out rc
  dir=$(new_case continuous-meta-lock rl38)
  add_ship_task "$dir" rl38 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.meta-rl38.lock"
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux-real"
  cat > "$dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ -d "$lock" ]; then
  if [ ! -e "$dir/lock-observation-started" ]; then
    : > "$dir/lock-observation-started"
    : > "$lock/continuity-sentinel"
  elif [ ! -e "$lock/continuity-sentinel" ]; then
    : > "$dir/meta-lock-was-recreated"
  fi
fi
exec "$dir/fakebin/tmux-real" "\$@"
SH
  chmod +x "$dir/fakebin/tmux"

  out=$(run_spawn "$dir" rl38 --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "relaunch with one continuous meta lock should succeed"$'\n'"$out"
  assert_present "$dir/lock-observation-started" \
    "test did not observe the relaunch-held meta lock"
  assert_absent "$dir/meta-lock-was-recreated" \
    "relaunch released or recreated its already-held meta lock"
  pass "fm-spawn --relaunch: keeps its early meta lock continuous"
}

test_spawn_relaunch_refuses_a_pending_authoritative_close() {
  local dir meta marker out rc
  dir=$(new_case pending-close rl36)
  add_ship_task "$dir" rl36 claude
  meta="$dir/home/state/rl36.meta"
  printf 'spawn_gen=spawn-pending\n' >> "$meta"
  cp "$meta" "$dir/meta.before"
  mkdir -p "$dir/wt/.claude"
  printf 'prior wiring\n' > "$dir/wt/.claude/settings.local.json"
  marker="$dir/home/state/rl36.backlog-close"
  printf 'id=rl36\ndata=%s\nspawn_gen=spawn-pending\narg=--note\narg=local%%20main\n' \
    "$dir/home/data" > "$marker"
  printf 'zsh' > "$dir/fake/command"

  out=$(run_spawn "$dir" rl36 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching over a pending close should refuse"
  assert_contains "$out" "pending authoritative backlog close" \
    "the refusal should identify the close that still owns the task"
  cmp -s "$dir/meta.before" "$meta" \
    || fail "pending-close refusal replaced the task incarnation"
  assert_grep 'prior wiring' "$dir/wt/.claude/settings.local.json" \
    "pending-close refusal cleared the prior worker wiring"
  assert_present "$marker" "pending-close refusal discarded the authoritative close"
  pass "fm-spawn --relaunch: pending closes refuse before replacement begins"
}

test_spawn_relaunch_refuses_contradicting_flags() {
  local dir out rc
  dir=$(new_case flags rl16)
  add_ship_task "$dir" rl16 claude
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl16 --relaunch --backend herdr); rc=$?
  expect_code 1 "$rc" "--backend should be refused alongside --relaunch"
  assert_contains "$out" "recorded backend" "the refusal should name the recorded backend rule"
  out=$(run_spawn "$dir" rl16 --relaunch --scout); rc=$?
  expect_code 1 "$rc" "--scout should be refused alongside --relaunch"
  assert_contains "$out" "recorded kind" "the refusal should name the recorded kind rule"
  out=$(run_spawn "$dir" rl16 "$dir/proj" --relaunch); rc=$?
  expect_code 1 "$rc" "a project positional should be refused alongside --relaunch"
  assert_contains "$out" "takes the task id only" "the refusal should name the positional rule"
  pass "fm-spawn --relaunch: every identity axis comes from the record, and a contradicting flag refuses"
}

test_spawn_relaunch_refuses_an_unrecorded_task() {
  local dir out rc
  dir=$(new_case norecord rl17)
  add_ship_task "$dir" rl17 claude
  out=$(run_spawn "$dir" nosuchtask --relaunch); rc=$?
  expect_code 1 "$rc" "an unrecorded task should refuse"
  assert_contains "$out" "needs an existing task record" "the refusal should name the missing record"
  pass "fm-spawn --relaunch: an unrecorded task is refused"
}

test_spawn_relaunch_refuses_a_shell_that_cannot_return() {
  local dir out rc
  dir=$(new_case wrongcwd rl18)
  add_ship_task "$dir" rl18 claude
  printf 'zsh' > "$dir/fake/command"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  : > "$dir/fake/refuse-cd"
  out=$(run_spawn "$dir" rl18 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a pane outside the worktree should refuse"
  assert_contains "$out" "did not return to its recorded worktree" "the refusal should name the failed return"
  [ "$(grep -c '^cd -- ' "$dir/fake/keys")" = 1 ] \
    || fail "the shell should be told exactly once to return"
  [ ! -s "$dir/fake/literal" ] || fail "a failed return must deliver no launch bytes"
  pass "fm-spawn --relaunch: refuses to start a replacement outside the copy holding its work"
}

test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  dir=$(new_case reverify rl40)
  add_ship_task "$dir" rl40 claude
  seed_backlog "$dir" rl40 in_flight
  break_tasks_axi_start "$dir"

  out=$(run_control "$dir" rl40 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch must not re-run a transition the row already reflects"$'\n'"$out"
  [ "$(backlog_state "$dir" rl40)" = in_flight ] \
    || fail "a relaunch changed an already In-flight item to $(backlog_state "$dir" rl40)"
  pass "relaunch re-reads the backlog item instead of blindly re-running the transition"
}

test_relaunch_moves_a_drifted_item_back_in_flight() {
  local dir out rc=0
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed, so the backlog transition is inert"
    return 0
  }
  dir=$(new_case drifted rl41)
  add_ship_task "$dir" rl41 claude
  seed_backlog "$dir" rl41 queued

  out=$(run_control "$dir" rl41 relaunch --note "picking the work back up") || rc=$?
  expect_code 0 "$rc" "a relaunch onto a drifted item should succeed"$'\n'"$out"
  [ "$(backlog_state "$dir" rl41)" = in_flight ] \
    || fail "a relaunch left its item at $(backlog_state "$dir" rl41)"
  pass "relaunch heals an item that drifted out of In flight while the task stayed live"
}

test_relaunch_from_guarded_path() {
  local dir out rc real_git line result expected tool
  real_git=${FM_REAL_GIT:-$(command -v git)}
  dir=$(new_case guardedpath rl-guarded)
  add_ship_task "$dir" rl-guarded claude
  mkdir -p "$dir/home/config" "$dir/real-tools"
  printf '{}\n' > "$dir/home/config/repository-policy.json"
  for tool in gh gh-axi; do
    printf '#!/bin/sh\nexit 0\n' > "$dir/real-tools/$tool"
    chmod +x "$dir/real-tools/$tool"
  done
  ln -s "$real_git" "$dir/real-tools/git"
  out=$(PATH="$ROOT/bin/fm-delivery-shims:$dir/real-tools:$PATH" \
    FM_REAL_GIT="$real_git" FM_REAL_GH="$dir/real-tools/gh" \
    FM_REAL_GH_AXI="$dir/real-tools/gh-axi" FM_DELIVERY_GUARD_ROOT="$ROOT" \
    run_control "$dir" rl-guarded relaunch --note 'Continue guarded work.'); rc=$?
  expect_code 0 "$rc" "relaunch under guarded PATH should succeed: $out"
  line=$(sed -n '/^export FM_DELIVERY_GUARD_ROOT=/p' "$dir/fake/keys")
  [ -n "$line" ] || fail "relaunch did not export the delivery environment"
  result=$(/bin/bash -c "$line"'; printf "%s\n" "$FM_REAL_GIT" "$FM_REAL_GH" "$FM_REAL_GH_AXI"')
  expected=$(printf '%s\n' "$dir/real-tools/git" "$dir/real-tools/gh" "$dir/real-tools/gh-axi")
  [ "$result" = "$expected" ] || fail "relaunch recorded a shim instead of real tools: $result"
  # Replay the historical failing checkpoint fixture in the same armed PATH.
  PATH="$ROOT/bin/fm-delivery-shims:$PATH" FM_REAL_GIT="$real_git" \
    test_checkpoint_refuses_uninspectable_head_and_status
  pass "fm-control relaunch: armed PATH exports real tools and checkpoint fixtures preserve shim delegates"
}

test_relaunch_recovers_an_exited_shell() {
  local dir out rc scenario
  for scenario in home pool-parent unwind-on-exit quoted-path; do
    dir=$(new_case "exited-$scenario" rl-exited)
    if [ "$scenario" = quoted-path ]; then
      dir=$(new_case "exited-worker's copy" rl-exited)
    fi
    add_ship_task "$dir" rl-exited claude
    case "$scenario" in
      home|quoted-path) printf 'zsh' > "$dir/fake/command"; printf '%s' "$dir/home" > "$dir/fake/cwd" ;;
      pool-parent) printf 'zsh' > "$dir/fake/command"; printf '%s' "$dir" > "$dir/fake/cwd" ;;
      unwind-on-exit) printf '%s' "$dir/home" > "$dir/fake/exit-cwd" ;;
    esac
    out=$(run_control "$dir" rl-exited relaunch --note 'Continue preserved work.'); rc=$?
    expect_code 0 "$rc" "relaunch should recover $scenario shell"$'\n'"$out"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "replacement is absent"
    [ "$(cat "$dir/fake/cwd")" = "$dir/wt" ] || fail "replacement is outside recorded worktree"
    [ "$(meta_field "$dir" rl-exited worktree)" = "$dir/wt" ] || fail "worktree identity changed"
  done
  pass "fm-control relaunch: exited and unwinding shells return to their recorded worktree"
}

test_relaunch_preparation_refuses_before_stop() {
  local dir out rc scenario expected
  for scenario in config brief worktree live-cwd pending-close; do
    dir=$(new_case "bad-prepare-$scenario" rl-preflight)
    add_ship_task "$dir" rl-preflight claude
    case "$scenario" in
      config)
        mkdir -p "$dir/home/config"
        printf 'invalid\n' > "$dir/home/config/claude-permission-mode"
        expected='claude-permission-mode'
        ;;
      brief)
        printf '# Task\nContinue a legacy task.\n' > "$dir/home/data/rl-preflight/brief.md"
        expected='legacy mixed # Task brief has no provenance-marked captain words'
        ;;
      worktree)
        sed "s|^worktree=.*|worktree=$dir/proj|" "$dir/home/state/rl-preflight.meta" > "$dir/new.meta"
        mv "$dir/new.meta" "$dir/home/state/rl-preflight.meta"
        expected='did not yield an isolated worktree'
        ;;
      live-cwd)
        printf '%s' "$dir/home" > "$dir/fake/cwd"
        expected='refusing before stop'
        ;;
      pending-close)
        printf 'pending\n' > "$dir/home/state/rl-preflight.backlog-close"
        expected='pending authoritative backlog close'
        ;;
    esac
    cp "$dir/home/state/rl-preflight.meta" "$dir/meta.before"
    cp "$dir/home/data/rl-preflight/brief.md" "$dir/brief.before"
    out=$(run_control "$dir" rl-preflight relaunch --note 'Do not lose the worker.'); rc=$?
    expect_code 1 "$rc" "invalid replacement $scenario must refuse"$'\n'"$out"
    assert_contains "$out" "$expected" "refusal should identify $scenario"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "preparation refusal stopped the old agent"
    [ ! -s "$dir/fake/literal" ] || fail "preparation refusal sent lifecycle or launch bytes"
    [ ! -s "$dir/fake/keys" ] || fail "preparation refusal sent shell commands"
    cmp -s "$dir/meta.before" "$dir/home/state/rl-preflight.meta" || fail "preparation refusal changed metadata"
    cmp -s "$dir/brief.before" "$dir/home/data/rl-preflight/brief.md" || fail "preparation refusal changed instructions"
  done
  pass "fm-control relaunch: replacement refusals preserve the running agent, metadata, and instructions"
}

test_relaunch_rejects_unlaunchable_replacement_before_stop() {
  local dir out rc scenario target expected path_dir executable
  local -a path_dirs
  for scenario in plugin-directory missing-executable nonexecutable; do
    dir=$(new_case "unlaunchable-$scenario" rl-launchable)
    add_ship_task "$dir" rl-launchable claude
    printf zsh > "$dir/fake/command"
    out=$(run_spawn "$dir" rl-launchable --relaunch --harness claude); rc=$?
    expect_code 0 "$rc" "seed the original live wiring"$'\n'"$out"
    cp "$dir/wt/.claude/settings.local.json" "$dir/hook.before"
    cp "$dir/home/state/rl-launchable.busy-gen" "$dir/gen.before"
    cp "$dir/home/state/rl-launchable.busy-state" "$dir/busy.before"
    cp "$dir/home/state/rl-launchable.meta" "$dir/meta.before"
    cp "$dir/home/data/rl-launchable/brief.md" "$dir/brief.before"
    : > "$dir/fake/literal"
    : > "$dir/fake/keys"
    target=codex
    expected='codex executable not found'
    if [ "$scenario" = plugin-directory ]; then
      target=opencode
      expected='.opencode/plugins'
      mkdir -p "$dir/wt/.opencode"
      printf 'project-owned file\n' > "$dir/wt/.opencode/plugins"
      out=$(run_control "$dir" rl-launchable relaunch --harness "$target" --note 'Keep the current worker.'); rc=$?
    else
      mkdir -p "$dir/dependencies"
      IFS=: read -r -a path_dirs <<< "$PATH"
      for path_dir in "${path_dirs[@]}"; do
        [ -d "$path_dir" ] || continue
        path_dir=$(cd "$path_dir" && pwd -P)
        for executable in "$path_dir"/*; do
          [ -f "$executable" ] && [ -x "$executable" ] || continue
          [ "${executable##*/}" != codex ] || continue
          [ -e "$dir/dependencies/${executable##*/}" ] || ln -s "$executable" "$dir/dependencies/${executable##*/}"
        done
      done
      rm "$dir/fakebin/codex"
      if [ "$scenario" = nonexecutable ]; then
        printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/codex"
        chmod 600 "$dir/fakebin/codex"
      fi
      out=$(PATH="$dir/dependencies" run_control "$dir" rl-launchable relaunch --harness "$target" --note 'Keep the current worker.'); rc=$?
    fi
    expect_code 1 "$rc" "$scenario must refuse before stop"$'\n'"$out"
    assert_contains "$out" "$expected" "refusal should name the invalid prerequisite"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "$scenario stopped the original agent"
    [ ! -s "$dir/fake/literal" ] && [ ! -s "$dir/fake/keys" ] || fail "$scenario sent lifecycle bytes"
    cmp -s "$dir/hook.before" "$dir/wt/.claude/settings.local.json" || fail "$scenario changed the old hook"
    cmp -s "$dir/gen.before" "$dir/home/state/rl-launchable.busy-gen" || fail "$scenario retired the old generation"
    cmp -s "$dir/busy.before" "$dir/home/state/rl-launchable.busy-state" || fail "$scenario changed busy state"
    cmp -s "$dir/meta.before" "$dir/home/state/rl-launchable.meta" || fail "$scenario changed metadata"
    cmp -s "$dir/brief.before" "$dir/home/data/rl-launchable/brief.md" || fail "$scenario changed instructions"
    if [ "$scenario" = plugin-directory ]; then
      [ "$(cat "$dir/wt/.opencode/plugins")" = 'project-owned file' ] || fail "plugin blocker was overwritten"
    fi
  done
  pass "fm-control relaunch: invalid plugin paths and unavailable executables preserve the running worker"
}

test_relaunch_stages_wiring_until_stop() {
  local dir out rc target old_gen hook_cmd
  for target in claude opencode; do
    dir=$(new_case "staged-$target" rl-staging)
    add_ship_task "$dir" rl-staging claude
    printf zsh > "$dir/fake/command"
    out=$(run_spawn "$dir" rl-staging --relaunch --harness claude); rc=$?
    expect_code 0 "$rc" "seed the original live wiring"$'\n'"$out"
    cp "$dir/wt/.claude/settings.local.json" "$dir/hook.before"
    cp "$dir/home/state/rl-staging.busy-gen" "$dir/gen.before"
    cp "$dir/home/state/rl-staging.busy-state" "$dir/busy.before"
    old_gen=$(cat "$dir/gen.before")
    printf '%s' "$target" > "$dir/fake/becomes"
    printf '%s' "$target" > "$dir/fake/target"
    cat > "$dir/fake/before-exit" <<'SH'
#!/usr/bin/env bash
set -eu
D=$FM_FAKE_DIR
CASE=${D%/*}
STATE="$CASE/home/state"
cmp -s "$CASE/hook.before" "$CASE/wt/.claude/settings.local.json"
cmp -s "$CASE/gen.before" "$STATE/rl-staging.busy-gen"
cmp -s "$CASE/busy.before" "$STATE/rl-staging.busy-state"
set -- "$STATE"/.rl-staging.relaunch-prepare.*
[ "$#" = 1 ] && [ -f "$1/ready" ]
[ -s "$1/busy/rl-staging.busy-state" ]
[ "$(cat "$1/busy/rl-staging.busy-gen")" != "$(cat "$CASE/gen.before")" ]
if [ "$(cat "$D/target")" = claude ]; then
  set -- "$CASE/wt/.claude"/.fm-rl-staging.relaunch.*
else
  [ ! -e "$CASE/wt/.opencode/plugins/fm-busy-state.js" ]
  set -- "$CASE/wt/.opencode/plugins"/.fm-rl-staging.relaunch.*
fi
[ "$#" = 1 ] && [ -s "$1" ]
cp "$1" "$CASE/staged-hook"
hook_cmd=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["Stop"][0]["hooks"][0]["command"])' "$CASE/hook.before")
bash -c "$hook_cmd"
: > "$CASE/old-wiring-proven-at-stop"
SH
    chmod +x "$dir/fake/before-exit"
    out=$(run_control "$dir" rl-staging relaunch --harness "$target" --note 'Activate the staged replacement.'); rc=$?
    expect_code 0 "$rc" "staged $target relaunch should succeed"$'\n'"$out"
    assert_present "$dir/old-wiring-proven-at-stop" "the stop did not observe intact old wiring and staged replacement"
    [ "$(cat "$dir/fake/command")" = "$target" ] || fail "replacement did not start"
    [ "$(cat "$dir/home/state/rl-staging.busy-gen")" != "$old_gen" ] || fail "replacement reused the old generation"
    "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" rl-staging idle --gen "$old_gen" --source test --event stale >/dev/null 2>&1
    rc=$?
    expect_code 1 "$rc" "the replacement must reject an old agent's late event"
    if [ "$target" = claude ]; then
      cmp -s "$dir/staged-hook" "$dir/wt/.claude/settings.local.json" || fail "the prepared hook was not installed"
      hook_cmd=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["Stop"][0]["hooks"][0]["command"])' "$dir/wt/.claude/settings.local.json")
      bash -c "$hook_cmd" || fail "replacement hook could not run"
    else
      cmp -s "$dir/staged-hook" "$dir/wt/.opencode/plugins/fm-busy-state.js" || fail "the prepared plugin was not installed"
      assert_absent "$dir/wt/.claude/settings.local.json" "old hook survived the switch"
      node --input-type=module - "$dir/wt/.opencode/plugins/fm-busy-state.js" <<'JS'
import { pathToFileURL } from 'node:url';
const { FmBusyState } = await import(pathToFileURL(process.argv[2]));
const plugin = await FmBusyState();
await plugin.event({ event: { type: 'session.status', properties: { sessionID: 'main', status: { type: 'busy' } } } });
await plugin.event({ event: { type: 'session.idle', properties: { sessionID: 'main' } } });
JS
      expect_code 0 "$?" "replacement plugin could not run"
    fi
    assert_grep ' state=idle ' "$dir/home/state/rl-staging.busy-state" "replacement wiring did not update its activated generation"
  done
  pass "fm-control relaunch: hook and plugin staging preserves old wiring through stop and activates functional replacements"
}

test_relaunch_discards_staging_when_exit_refuses() {
  local dir out rc path
  dir=$(new_case refused-stop rl-stage-abort)
  add_ship_task "$dir" rl-stage-abort claude
  printf zsh > "$dir/fake/command"
  out=$(run_spawn "$dir" rl-stage-abort --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "seed the original live wiring"$'\n'"$out"
  cp "$dir/wt/.claude/settings.local.json" "$dir/hook.before"
  cp "$dir/home/state/rl-stage-abort.busy-gen" "$dir/gen.before"
  printf '#!/bin/sh\nexit 1\n' > "$dir/fake/before-exit"
  chmod +x "$dir/fake/before-exit"
  out=$(run_control "$dir" rl-stage-abort relaunch --note 'Preserve wiring if exit refuses.'); rc=$?
  expect_code 1 "$rc" "an exit refusal must abort replacement"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "exit refusal stopped the worker"
  cmp -s "$dir/hook.before" "$dir/wt/.claude/settings.local.json" || fail "abort changed the original hook"
  cmp -s "$dir/gen.before" "$dir/home/state/rl-stage-abort.busy-gen" || fail "abort changed the original generation"
  for path in "$dir/wt/.claude"/.fm-rl-stage-abort.relaunch.* "$dir/home/state"/.rl-stage-abort.relaunch-prepare.*; do
    assert_absent "$path" "aborted relaunch left prepared wiring behind"
  done
  pass "fm-control relaunch: an exit refusal discards staged wiring and preserves the running worker"
}

test_relaunch_validates_retirement_inputs_before_stop() {
  local dir harness scenario registry token out rc
  for harness in grok kimi; do
    for scenario in empty-token malformed-token missing-token token-directory registry-directory registry-parent-file inaccessible-registry valid; do
      dir=$(new_case "retirement-$harness-$scenario" rl-retire)
      add_ship_task "$dir" rl-retire "$harness"
      printf '%s' "$harness" > "$dir/fake/command"
      printf codex > "$dir/fake/becomes"
      if [ "$harness" = grok ]; then
        registry="$dir/grokhome/hooks/fm-turn-end.d"
      else
        registry="$dir/user-home/.kimi-code/fm-turn-end.d"
      fi
      mkdir -p "$registry"
      token="$dir/home/state/rl-retire.$harness-turnend-token"
      printf 'fm.retired' > "$token"
      printf 'token=fm.retired\n' > "$dir/wt/.fm-$harness-turnend"
      printf '%s\n' "$dir/home/state/rl-retire.turn-ended" > "$registry/fm.retired"
      case "$scenario" in
        empty-token) : > "$token" ;;
        malformed-token) printf '../other\n' > "$token" ;;
        missing-token) rm "$token" ;;
        token-directory) rm "$token"; mkdir "$token" ;;
        registry-directory) rm "$registry/fm.retired"; mkdir "$registry/fm.retired" ;;
        registry-parent-file) rm -r "$registry"; printf blocked > "$registry" ;;
        inaccessible-registry)
          [ "$(id -u)" != 0 ] || continue
          chmod 500 "$registry"
          ;;
      esac
      cp "$dir/home/state/rl-retire.meta" "$dir/meta.before"
      out=$(run_control "$dir" rl-retire relaunch --harness codex --note 'Keep the worker until retirement is safe.'); rc=$?
      [ "$scenario" != inaccessible-registry ] || chmod 700 "$registry"
      if [ "$scenario" = valid ]; then
        expect_code 0 "$rc" "valid $harness retirement should succeed: $out"
        assert_absent "$registry/fm.retired" "old registry entry survived retirement"
        assert_absent "$token" "old token survived retirement"
        [ "$(cat "$dir/fake/command")" = codex ] || fail "replacement did not start"
      else
        expect_code 1 "$rc" "$harness $scenario must refuse before stop: $out"
        [ "$(cat "$dir/fake/command")" = "$harness" ] || fail "$scenario stopped the old worker"
        [ ! -s "$dir/fake/literal" ] && [ ! -s "$dir/fake/keys" ] || fail "$scenario sent lifecycle bytes"
        cmp -s "$dir/meta.before" "$dir/home/state/rl-retire.meta" || fail "$scenario changed metadata"
        assert_present "$dir/wt/.fm-$harness-turnend" "preparation removed the old pointer"
      fi
    done
  done
  pass "fm-control relaunch: shared retirement validation preserves workers with invalid token or registry inputs"
}

test_relaunch_uses_the_pane_executable() {
  local dir scenario state out rc launch
  for state in alive dead; do
    for scenario in different-install pane-only controller-only; do
      dir=$(new_case "pane-path-$state-$scenario" rl-pane-path)
      add_ship_task "$dir" rl-pane-path claude
      [ "$state" != dead ] || printf zsh > "$dir/fake/command"
      mkdir -p "$dir/pane-bin"
      cat > "$dir/pane-bin/codex" <<SH
#!/bin/sh
printf pane > '$dir/executable-ran'
SH
      chmod +x "$dir/pane-bin/codex"
      cat > "$dir/fakebin/codex" <<SH
#!/bin/sh
printf controller > '$dir/executable-ran'
SH
      chmod +x "$dir/fakebin/codex"
      case "$scenario" in
        pane-only) rm "$dir/fakebin/codex" ;;
        controller-only) rm "$dir/pane-bin/codex" ;;
      esac
      printf codex > "$dir/fake/becomes"
      out=$(FM_FAKE_PANE_PATH="$dir/pane-bin" run_control "$dir" rl-pane-path relaunch --harness codex --note 'Use the pane installation.'); rc=$?
      if [ "$scenario" = controller-only ]; then
        expect_code 1 "$rc" "controller binary must not substitute for absent pane binary: $out"
        assert_contains "$out" 'codex executable not found' "missing pane executable was not reported"
        [ "$state" != alive ] || [ "$(cat "$dir/fake/command")" = claude ] || fail "missing pane binary stopped worker"
      else
        expect_code 0 "$rc" "pane binary should launch for $state/$scenario: $out"
        launch=$(tail -n 1 "$dir/fake/literal")
        bash -c "$launch" || fail "generated launch command failed"
        [ "$(cat "$dir/executable-ran")" = pane ] || fail "generated launch selected the controller binary"
      fi
    done
  done
  pass "fm-control relaunch: live and exited panes resolve their own executable rather than the controller installation"
}

test_raw_relaunch_validates_the_selected_executable() {
  local dir scenario out rc launch
  for scenario in available missing nonexecutable quoted pi; do
    dir=$(new_case "raw-$scenario" rl-raw)
    add_ship_task "$dir" rl-raw claude
    printf zsh > "$dir/fake/command"
    mkdir -p "$dir/explicit install"
    cat > "$dir/explicit install/codex" <<SH
#!/bin/sh
printf '%s' "\$1" > '$dir/raw-ran'
printf '%s' "\${FM_PI_HARNESS:-}" > '$dir/raw-harness'
SH
    chmod +x "$dir/explicit install/codex"
    if [ "$scenario" != quoted ]; then
      mv "$dir/explicit install" "$dir/explicit"
      launch="$dir/explicit/codex --flag"
    else
      launch="'$dir/explicit install/codex' --flag"
    fi
    case "$scenario" in
      missing) rm "$dir/explicit/codex" ;;
      nonexecutable) chmod 600 "$dir/explicit/codex" ;;
      pi) mv "$dir/explicit/codex" "$dir/explicit/pi"; launch="$dir/explicit/pi --flag" ;;
    esac
    out=$(FM_FAKE_PANE_PATH="$dir/missing-bin" run_spawn "$dir" rl-raw --relaunch --harness "$launch"); rc=$?
    case "$scenario" in
      missing|nonexecutable)
        expect_code 1 "$rc" "raw $scenario executable should refuse: $out"
        [ ! -s "$dir/fake/literal" ] || fail "unavailable raw executable was sent to the pane"
        ;;
      *)
        expect_code 0 "$rc" "explicit executable should not require canonical PATH entry: $out"
        launch=$(tail -n 1 "$dir/fake/literal")
        bash -c "$launch" || fail "generated raw launch failed"
        [ "$(cat "$dir/raw-ran")" = --flag ] || fail "raw executable or arguments changed"
        if [ "$scenario" = pi ]; then
          [ "$(cat "$dir/raw-harness")" = pi ] || fail "raw Pi lost its adapter environment"
        fi
        ;;
    esac
  done
  pass "fm-spawn --relaunch: raw commands validate and execute the explicitly selected binary"
}

test_secondmate_preparation_holds_inheritance_until_stop() {
  local dir scenario home out rc lock dead_pid
  for scenario in state-unwritable config-unwritable destination-directory locked stale-lock success exit-refused; do
    dir=$(new_case "sm-prepare-$scenario" sm-prepare)
    home="$dir/smhome"
    fm_git_worktree "$dir/proj" "$home" sm-branch
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/bin" "$dir/home/config"
    printf 'state/\nconfig/\ndata/\n' >> "$(git -C "$home" rev-parse --git-path info/exclude)"
    printf 'sm-prepare\n' > "$home/.fm-secondmate-home"
    printf '# agents\n' > "$home/AGENTS.md"
    printf '# charter\n' > "$home/data/charter.md"
    printf claude > "$home/config/crew-harness"
    printf codex > "$dir/home/config/crew-harness"
    : > "$dir/home/config/trace-context"
    {
      echo 'window=fmses:fm-sm-prepare'
      echo 'endpoint_task_id=sm-prepare'
      echo "worktree=$home"
      echo "project=$home"
      echo 'harness=claude'
      echo 'kind=secondmate'
      echo 'mode=secondmate'
      echo 'yolo=off'
      echo 'model=default'
      echo 'effort=default'
      echo "home=$home"
    } > "$dir/home/state/sm-prepare.meta"
    printf '%s' "$home" > "$dir/fake/cwd"
    lock="$home/state/.fm-inherited-config.lock"
    case "$scenario" in
      state-unwritable|config-unwritable)
        [ "$(id -u)" != 0 ] || continue
        chmod 500 "$home/${scenario%-unwritable}"
        ;;
      destination-directory) rm "$home/config/crew-harness"; mkdir "$home/config/crew-harness" ;;
      locked) mkdir "$lock"; printf '%s\n' "$$" > "$lock/pid" ;;
      stale-lock|success|exit-refused)
        if [ "$scenario" = stale-lock ]; then
          dead_pid=$(bash -c 'printf "%s\n" "$$"')
          mkdir "$lock"
          printf '%s\n' "$dead_pid" > "$lock/pid"
        fi
        printf '%s' "$scenario" > "$dir/fake/scenario"
        cat > "$dir/fake/before-exit" <<'SH'
#!/usr/bin/env bash
set -eu
CASE=${FM_FAKE_DIR%/*}
SM="$CASE/smhome"
[ "$(cat "$SM/config/crew-harness")" = claude ]
[ ! -e "$SM/config/trace-context" ]
owner=$(cat "$SM/state/.fm-inherited-config.lock/pid")
kill -0 "$owner"
: > "$CASE/inheritance-proven-at-stop"
[ "$(cat "$FM_FAKE_DIR/scenario")" != exit-refused ]
SH
        chmod +x "$dir/fake/before-exit"
        ;;
    esac
    out=$(run_control "$dir" sm-prepare relaunch --harness claude); rc=$?
    case "$scenario" in
      state-unwritable|config-unwritable) chmod 700 "$home/${scenario%-unwritable}" ;;
    esac
    if [ "$scenario" = success ] || [ "$scenario" = stale-lock ]; then
      expect_code 0 "$rc" "prepared secondmate should relaunch: $out"
      assert_present "$dir/inheritance-proven-at-stop" "inheritance or lock was not proven at stop"
      [ "$(cat "$home/config/crew-harness")" = codex ] || fail "inheritance was not published after stop"
      assert_present "$home/config/trace-context" "session config was not published after stop"
    else
      expect_code 1 "$rc" "invalid secondmate $scenario should refuse: $out"
      [ "$(cat "$dir/fake/command")" = claude ] || fail "$scenario stopped secondmate"
      assert_absent "$home/config/trace-context" "$scenario inherited session config before stop"
      if [ "$scenario" = exit-refused ]; then
        assert_present "$dir/inheritance-proven-at-stop" "exit refusal did not see the prepared inheritance lock"
        [ "$(cat "$home/config/crew-harness")" = claude ] || fail "exit refusal changed inherited config"
      else
        [ ! -s "$dir/fake/literal" ] && [ ! -s "$dir/fake/keys" ] || fail "$scenario sent lifecycle bytes"
      fi
    fi
    if [ "$scenario" = locked ]; then
      [ "$(cat "$lock/pid")" = "$$" ] || fail "preparation stole the inheritance lock"
    else
      assert_absent "$lock" "preparation leaked the inheritance lock"
    fi
  done
  pass "fm-control relaunch: secondmate access and lock are proven before stop, with inheritance deferred and abort cleanup"
}

test_native_process_path_preserves_entry_boundaries() {
  python3 - "$ROOT/bin/fm-process-path.py" <<'PYTHON'
import ctypes
import errno
import importlib.util
import os
import struct
import subprocess
import sys
import types
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("fm_process_path", sys.argv[1])
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)
expected = b"/real install FLAG=1/bin:/usr/bin"
arguments = [b"claude", b"", b"Prompt: PATH=/wrong/bin FLAG=1", b"PATH=/another/bin"]

def packet(environment):
    return (struct.pack("@i", len(arguments)) + b"/usr/bin/claude\0\0\0"
            + b"\0".join(arguments) + b"\0"
            + b"\0".join(environment) + b"\0\0PATH=/trailing/apple/string\0")

payload = packet([b"OTHER=PATH=/wrong/env FLAG=1", b"PATH=" + expected, b"FLAG=2"])
calls = []

def sysctl(names, count, output, length, new_value, new_length):
    mib = list(names[:count])
    calls.append(mib)
    assert new_value is None and new_length == 0
    if mib == [1, 8]:
        data = struct.pack("@i", 4096)
    else:
        assert mib == [1, 49, 4242], mib
        data = payload
    size = ctypes.cast(length, ctypes.POINTER(ctypes.c_size_t))
    assert size.contents.value >= len(data)
    ctypes.memmove(output, data, len(data))
    size.contents.value = len(data)
    return 0

with patch.object(reader.sys, "platform", "darwin"), patch.object(
        reader.ctypes, "CDLL", return_value=types.SimpleNamespace(sysctl=sysctl)):
    assert reader.process_path(4242) == expected
    assert calls == [[1, 8], [1, 49, 4242]], calls
    for payload in (
        packet([b"OTHER=PATH=/not-path"]),
        packet([b"PATH=/one", b"PATH=/two"]),
        packet([b"PATH="]),
        struct.pack("@i", 3) + b"/claude\0\0claude\0unfinished",
        struct.pack("@i", -1) + b"/claude\0",
    ):
        try:
            reader.process_path(4242)
        except ValueError:
            pass
        else:
            raise AssertionError("accepted missing, ambiguous, or malformed environment")

    def denied(*args):
        ctypes.set_errno(errno.EACCES)
        return -1

    with patch.object(reader.ctypes, "CDLL", return_value=types.SimpleNamespace(sysctl=denied)):
        try:
            reader.process_path(4242)
        except OSError as error:
            assert error.errno == errno.EACCES
        else:
            raise AssertionError("accepted an unreadable native environment")

environment = dict(os.environ, PATH=os.fsdecode(expected), OTHER="PATH=/wrong/env FLAG=1")
with subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)",
                       "Prompt: PATH=/wrong/bin FLAG=1"], env=environment) as process:
    try:
        result = subprocess.run([sys.executable, sys.argv[1], str(process.pid)], capture_output=True)
        assert result.returncode == 0, result.stderr
        assert result.stdout == expected, result.stdout
    finally:
        process.terminate()
        process.wait()
result = subprocess.run([sys.executable, sys.argv[1], str(process.pid)], capture_output=True)
assert result.returncode != 0 and not result.stdout
PYTHON
  expect_code 0 "$?" "native PATH reader must preserve process environment boundaries"
  pass "native process PATH: argument text, other entries, and trailing strings cannot replace the environment PATH"
}

test_relaunch_ignores_path_assignments_in_arguments() {
  local dir out rc launch
  dir=$(new_case argument-path rl-argument-path)
  add_ship_task "$dir" rl-argument-path claude
  mkdir -p "$dir/real install" "$dir/prompt-bin"
  cat > "$dir/real install/codex" <<SH
#!/bin/sh
printf environment > '$dir/executable-ran'
SH
  cat > "$dir/prompt-bin/codex" <<SH
#!/bin/sh
printf arguments > '$dir/executable-ran'
SH
  chmod +x "$dir/real install/codex" "$dir/prompt-bin/codex"
  printf codex > "$dir/fake/becomes"
  out=$(FM_FAKE_PANE_PATH="$dir/real install" \
    FM_FAKE_PANE_ARGS="Prompt: PATH=$dir/prompt-bin FLAG=1" \
    run_control "$dir" rl-argument-path relaunch --harness codex --note 'Use only the process environment.'); rc=$?
  expect_code 0 "$rc" "PATH text in process arguments must not affect executable selection: $out"
  launch=$(tail -n 1 "$dir/fake/literal")
  bash -c "$launch" || fail "generated launch command failed"
  [ "$(cat "$dir/executable-ran")" = environment ] || fail "process arguments selected the executable"
  pass "fm-control relaunch: PATH text in live process arguments cannot select another installation"
}

test_live_relaunch_reads_path_from_the_group_leader() {
  local dir out rc launch child_pid
  dir=$(new_case group-leader-path rl-leader-path)
  add_ship_task "$dir" rl-leader-path claude
  mkdir -p "$dir/leader-bin" "$dir/child-bin"
  cat > "$dir/leader-bin/codex" <<SH
#!/bin/sh
printf leader > '$dir/executable-ran'
SH
  cat > "$dir/child-bin/codex" <<SH
#!/bin/sh
printf child > '$dir/executable-ran'
SH
  chmod +x "$dir/leader-bin/codex" "$dir/child-bin/codex"
  printf codex > "$dir/fake/becomes"
  env PATH="$dir/child-bin:/usr/bin:/bin" /bin/sleep 120 >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  child_pid=$!
  out=$(FM_FAKE_PANE_PATH="$dir/leader-bin" FM_FAKE_PANE_CHILD_PID="$child_pid" \
    run_control "$dir" rl-leader-path relaunch --harness codex --note 'Use the agent process environment.'); rc=$?
  kill "$child_pid" 2>/dev/null || true
  wait "$child_pid" 2>/dev/null || true
  expect_code 0 "$rc" "a same-group child with another PATH must not block relaunch: $out"
  launch=$(tail -n 1 "$dir/fake/literal")
  bash -c "$launch" || fail "generated launch command failed"
  [ "$(cat "$dir/executable-ran")" = leader ] || fail "a same-group child PATH selected the executable"
  pass "fm-control relaunch: a live pane PATH comes from the process-group leader, not same-group children"
}

test_exited_relaunch_resolves_path_after_worktree_return() {
  local dir entry scenario out rc launch
  for entry in control spawn; do
    for scenario in parent-missing parent-install; do
      dir=$(new_case "directory-path-$entry-$scenario" rl-directory-path)
      add_ship_task "$dir" rl-directory-path claude
      mkdir -p "$dir/worktree-bin" "$dir/parent-bin"
      cat > "$dir/worktree-bin/codex" <<SH
#!/bin/sh
printf worktree > '$dir/executable-ran'
SH
      chmod +x "$dir/worktree-bin/codex"
      if [ "$scenario" = parent-install ]; then
        cat > "$dir/parent-bin/codex" <<SH
#!/bin/sh
printf parent > '$dir/executable-ran'
SH
        chmod +x "$dir/parent-bin/codex"
      fi
      cat > "$dir/fake/after-cd" <<SH
#!/bin/sh
printf '%s' '$dir/worktree-bin' > '$dir/fake/path'
SH
      chmod +x "$dir/fake/after-cd"
      printf zsh > "$dir/fake/command"
      printf codex > "$dir/fake/becomes"
      printf '%s' "$dir/home" > "$dir/fake/cwd"
      if [ "$entry" = control ]; then
        out=$(FM_FAKE_PANE_PATH="$dir/parent-bin" run_control "$dir" rl-directory-path relaunch --harness codex --note 'Load the worktree environment.'); rc=$?
      else
        out=$(FM_FAKE_PANE_PATH="$dir/parent-bin" run_spawn "$dir" rl-directory-path --relaunch --harness codex); rc=$?
      fi
      expect_code 0 "$rc" "$entry should return before resolving the worktree-only executable: $out"
      [ "$(cat "$dir/fake/path-probe-cwd")" = "$dir/wt" ] || fail "PATH was captured before worktree return"
      launch=$(tail -n 1 "$dir/fake/literal")
      bash -c "$launch" || fail "generated launch command failed"
      [ "$(cat "$dir/executable-ran")" = worktree ] || fail "parent directory selected the executable"
      [ "$(meta_field "$dir" rl-directory-path worktree)" = "$dir/wt" ] || fail "recorded worktree changed"
    done
  done
  pass "fm-control and fm-spawn relaunch: returning to the worktree precedes directory-dependent executable resolution"
}

test_relaunch_preserves_ampersands_in_executable_paths() {
  local dir out rc launch
  dir=$(new_case ampersand-path rl-ampersand-path)
  add_ship_task "$dir" rl-ampersand-path claude
  mkdir -p "$dir/R&D"
  cat > "$dir/R&D/codex" <<SH
#!/bin/sh
printf replacement > '$dir/executable-ran'
SH
  chmod +x "$dir/R&D/codex"
  printf codex > "$dir/fake/becomes"
  out=$(
    shopt -s patsub_replacement 2>/dev/null || true
    export BASHOPTS
    FM_FAKE_PANE_PATH="$dir/R&D" run_control "$dir" rl-ampersand-path relaunch --harness codex --note 'Preserve the executable path.'
  ); rc=$?
  expect_code 0 "$rc" "an executable path containing & should relaunch: $out"
  launch=$(tail -n 1 "$dir/fake/literal")
  bash -c "$launch" || fail "generated launch corrupted the executable path containing &"
  [ "$(cat "$dir/executable-ran")" = replacement ] || fail "replacement executable did not run"
  pass "fm-control relaunch: executable paths containing & survive template substitution"
}

test_exited_relaunch_normalizes_relative_cursor_executable() {
  local dir entry out rc launch
  for entry in control spawn; do
    dir=$(new_case "relative-cursor-$entry" rl-relative-cursor)
    add_ship_task "$dir" rl-relative-cursor claude
    mkdir -p "$dir/wt/bin"
    cat > "$dir/wt/bin/cursor-agent" <<SH
#!/bin/sh
if [ "\$1" = --list-models ]; then
  printf '%s\n' 'Available models' 'cursor-grok-4.5-high - Grok 4.5 High'
  exit 0
fi
printf cursor > '$dir/executable-ran'
SH
    chmod +x "$dir/wt/bin/cursor-agent"
    printf zsh > "$dir/fake/command"
    printf cursor-agent > "$dir/fake/becomes"
    printf '%s' "$dir/home" > "$dir/fake/cwd"
    if [ "$entry" = control ]; then
      out=$(FM_FAKE_PANE_PATH='./bin:/usr/bin:/bin' run_control "$dir" rl-relative-cursor relaunch --harness cursor --model cursor-grok-4.5-high --note 'Use the worktree Cursor installation.'); rc=$?
    else
      out=$(FM_FAKE_PANE_PATH='./bin:/usr/bin:/bin' run_spawn "$dir" rl-relative-cursor --relaunch --harness cursor --model cursor-grok-4.5-high); rc=$?
    fi
    expect_code 0 "$rc" "$entry should resolve Cursor from the worktree's relative PATH: $out"
    launch=$(tail -n 1 "$dir/fake/literal")
    ( cd "$dir/home" && bash -c "$launch" ) || fail "generated Cursor launch depends on the controller directory"
    [ "$(cat "$dir/executable-ran")" = cursor ] || fail "worktree Cursor executable did not run"
    [ "$(meta_field "$dir" rl-relative-cursor harness)" = cursor ] || fail "Cursor relaunch did not publish its harness"
  done
  pass "fm-control and fm-spawn relaunch: relative PATH entries resolve Cursor to an absolute launcher"
}

test_relaunch_executable_token_table() {
  local dir scenario token out rc launch
  for scenario in tilde relative-dot bare absolute ampersand missing; do
    dir=$(new_case "token-$scenario" rl-token)
    add_ship_task "$dir" rl-token claude
    printf zsh > "$dir/fake/command"
    printf codex > "$dir/fake/becomes"
    mkdir -p "$dir/user-home/bin" "$dir/wt/bin" "$dir/abs bin" "$dir/R&D"
    case "$scenario" in
      tilde)
        cat > "$dir/user-home/bin/codex" <<SH
#!/bin/sh
printf $scenario > '$dir/executable-ran'
SH
        chmod +x "$dir/user-home/bin/codex"
        token=\~'/bin/codex --token'
        ;;
      relative-dot)
        cat > "$dir/wt/bin/codex" <<SH
#!/bin/sh
printf $scenario > '$dir/executable-ran'
SH
        chmod +x "$dir/wt/bin/codex"
        token='./bin/codex --token'
        ;;
      bare)
        cat > "$dir/abs bin/codex" <<SH
#!/bin/sh
printf $scenario > '$dir/executable-ran'
SH
        chmod +x "$dir/abs bin/codex"
        token=codex
        ;;
      absolute)
        cat > "$dir/abs bin/codex" <<SH
#!/bin/sh
printf $scenario > '$dir/executable-ran'
SH
        chmod +x "$dir/abs bin/codex"
        token="'$dir/abs bin/codex' --token"
        ;;
      ampersand)
        cat > "$dir/R&D/codex" <<SH
#!/bin/sh
printf $scenario > '$dir/executable-ran'
SH
        chmod +x "$dir/R&D/codex"
        token="'$dir/R&D/codex' --token"
        ;;
      missing)
        token="'$dir/missing-bin/codex' --token"
        ;;
    esac
    case "$scenario" in
      bare) out=$(FM_FAKE_PANE_PATH="$dir/abs bin" run_spawn "$dir" rl-token --relaunch --harness "$token"); rc=$? ;;
      *) out=$(FM_FAKE_PANE_PATH="$dir/missing-bin" run_spawn "$dir" rl-token --relaunch --harness "$token"); rc=$? ;;
    esac
    if [ "$scenario" = missing ]; then
      expect_code 1 "$rc" "missing executable token must refuse: $out"
      [ ! -s "$dir/fake/literal" ] || fail "missing token still launched"
    else
      expect_code 0 "$rc" "$scenario token should relaunch: $out"
      launch=$(tail -n 1 "$dir/fake/literal")
      bash -c "$launch" || fail "$scenario generated launch failed"
      [ "$(cat "$dir/executable-ran")" = "$scenario" ] || fail "$scenario resolved the wrong executable"
    fi
  done
  pass "fm-spawn relaunch: one resolver covers tilde, relative, bare, absolute, ampersand, and missing tokens"
}

test_relaunch_normalizes_control_paths() {
  local dir scenario out rc
  for scenario in relative-home relative-state; do
    dir=$(new_case "$scenario" rl-relative-control)
    add_ship_task "$dir" rl-relative-control claude
    out=$(
      cd "$dir/home" || exit 1
      if [ "$scenario" = relative-home ]; then
        FM_FAKE_CONTROL_HOME=. run_control "$dir" rl-relative-control relaunch --note 'Continue in this home.'
      else
        FM_STATE_OVERRIDE=./state run_control "$dir" rl-relative-control relaunch --note 'Use the relative state directory.'
      fi
    ); rc=$?
    expect_code 0 "$rc" "$scenario should complete the preparation handshake: $out"
    [ "$(journal_field "$dir" rl-relative-control phase)" = complete ] || fail "$scenario did not complete"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "$scenario left no replacement"
    assert_grep 'encode launch-brief' "$dir/fake/literal" "$scenario never launched the replacement"
  done
  pass "fm-control relaunch: relative home and state paths share the absolute preparation directory"
}

test_relaunch_proves_recorded_pool_slot_ownership() {
  local dir scenario wt lock out rc
  for scenario in mine mine-live stolen-at-stop reassigned absent unsafe locked live-reassigned direct-reassigned; do
    dir=$(new_case "slot-$scenario" rl-slot)
    add_ship_task "$dir" rl-slot claude
    wt="$dir/pool/1/proj"
    mkdir -p "$dir/pool/1"
    git -C "$dir/proj" worktree move "$dir/wt" "$wt" || fail "could not move fixture into a pool slot"
    printf '{}\n' > "$dir/pool/treehouse-state.json"
    sed "s|^worktree=.*|worktree=$wt|" "$dir/home/state/rl-slot.meta" > "$dir/slot.meta"
    mv "$dir/slot.meta" "$dir/home/state/rl-slot.meta"
    lock=$(
      FM_HOME="$dir/home"
      STATE="$FM_HOME/state"
      # shellcheck source=/dev/null
      . "$ROOT/bin/fm-wake-lib.sh"
      fm_treehouse_slot_owner_claim "$wt" rl-slot "$FM_HOME" || exit 1
      fm_treehouse_project_lock_path "$dir/proj"
    ) || fail "could not seed pool ownership"
    printf zsh > "$dir/fake/command"
    printf '%s' "$dir/home" > "$dir/fake/cwd"
    printf 'successor wiring\n' > "$wt/.fm-slot-fixture"
    case "$scenario" in
      reassigned|live-reassigned|direct-reassigned)
        printf 'task=successor\nhome=%s\n' "$dir/home" > "$dir/pool/1/.fm-slot-owner"
        ;;
      absent) rm "$dir/pool/1/.fm-slot-owner" ;;
      unsafe) rm "$dir/pool/1/.fm-slot-owner"; mkdir "$dir/pool/1/.fm-slot-owner" ;;
      locked) mkdir "$lock"; printf '%s\n' "$$" > "$lock/pid" ;;
    esac
    printf '%s\n' "$ROOT/bin/fm-wake-lib.sh" > "$dir/wake-lib"
    printf '%s\n' "$lock" > "$dir/project-lock"
    printf '%s\n' "$wt" > "$dir/slot-worktree"
    case "$scenario" in
      mine|mine-live)
        cat > "$dir/fake/after-cd" <<'SH'
#!/usr/bin/env bash
set -eu
CASE=${FM_FAKE_DIR%/*}
FM_HOME="$CASE/home"
STATE="$FM_HOME/state"
# shellcheck source=/dev/null
. "$(cat "$CASE/wake-lib")"
lock=$(cat "$CASE/project-lock")
if fm_lock_try_acquire "$lock"; then
  fm_lock_release "$lock"
  exit 1
fi
kill -0 "$FM_LOCK_HELD_PID"
printf 'held\n' >> "$CASE/slot-lock-proven"
SH
        chmod +x "$dir/fake/after-cd"
        ;;
    esac
    case "$scenario" in
      mine-live)
        cat > "$dir/fake/before-exit" <<'SH'
#!/usr/bin/env bash
set -eu
CASE=${FM_FAKE_DIR%/*}
FM_HOME="$CASE/home"
STATE="$FM_HOME/state"
# shellcheck source=/dev/null
. "$(cat "$CASE/wake-lib")"
lock=$(cat "$CASE/project-lock")
fm_lock_try_acquire "$lock"
fm_lock_release "$lock"
: > "$CASE/slot-lock-free-at-stop"
SH
        chmod +x "$dir/fake/before-exit"
        ;;
      stolen-at-stop)
        cat > "$dir/fake/before-exit" <<'SH'
#!/usr/bin/env bash
set -eu
CASE=${FM_FAKE_DIR%/*}
FM_HOME="$CASE/home"
STATE="$FM_HOME/state"
# shellcheck source=/dev/null
. "$(cat "$CASE/wake-lib")"
lock=$(cat "$CASE/project-lock")
fm_lock_try_acquire "$lock"
printf 'task=successor\nhome=%s\n' "$FM_HOME" > "$CASE/pool/1/.fm-slot-owner"
fm_lock_release "$lock"
SH
        chmod +x "$dir/fake/before-exit"
        ;;
    esac
    case "$scenario" in
      live-reassigned|mine-live|stolen-at-stop)
        printf claude > "$dir/fake/command"
        printf '%s' "$wt" > "$dir/fake/cwd"
        [ "$scenario" = live-reassigned ] || printf '%s' "$dir/home" > "$dir/fake/exit-cwd"
        ;;
    esac
    cp "$dir/home/state/rl-slot.meta" "$dir/meta.before"
    cp "$dir/fake/cwd" "$dir/cwd.before"
    cp "$dir/fake/command" "$dir/command.before"
    if [ "$scenario" = direct-reassigned ]; then
      out=$(run_spawn "$dir" rl-slot --relaunch --harness claude); rc=$?
    else
      out=$(run_control "$dir" rl-slot relaunch --note 'Recover the recorded slot.'); rc=$?
    fi
    case "$scenario" in
      mine|mine-live|absent)
        expect_code 0 "$rc" "an owned or unclaimed slot should relaunch: $out"
        [ "$(cat "$dir/fake/cwd")" = "$wt" ] || fail "$scenario slot was not re-entered"
        [ "$(cat "$dir/fake/command")" = claude ] || fail "$scenario slot did not launch"
        if [ "$scenario" != absent ]; then
          [ "$(wc -l < "$dir/slot-lock-proven")" -eq 1 ] || fail "project lock did not cover $scenario re-entry"
        fi
        if [ "$scenario" = mine-live ]; then
          assert_present "$dir/slot-lock-free-at-stop" "project lock was still held during the stop wait"
        fi
        ;;
      stolen-at-stop)
        expect_code 1 "$rc" "a slot reassigned during stop must refuse the post-stop return: $out"
        assert_contains "$out" Treehouse "post-stop refusal should identify the pool ownership boundary"
        [ "$(cat "$dir/fake/cwd")" = "$dir/home" ] || fail "relaunch returned into a reassigned slot"
        [ "$(cat "$dir/fake/command")" = zsh ] || fail "relaunch launched into a reassigned slot"
        ! grep -q '^cd -- ' "$dir/fake/keys" || fail "relaunch sent a return command toward a reassigned slot"
        [ "$(sed -n 's/^task=//p' "$dir/pool/1/.fm-slot-owner")" = successor ] || fail "relaunch changed the successor claim"
        ;;
      *)
        expect_code 1 "$rc" "$scenario must refuse before entry or stop: $out"
        assert_contains "$out" Treehouse "refusal should identify the pool ownership boundary"
        cmp -s "$dir/cwd.before" "$dir/fake/cwd" || fail "$scenario entered the recorded slot"
        cmp -s "$dir/command.before" "$dir/fake/command" || fail "$scenario stopped or launched an agent"
        cmp -s "$dir/meta.before" "$dir/home/state/rl-slot.meta" || fail "$scenario changed the task record"
        [ ! -s "$dir/fake/literal" ] && [ ! -s "$dir/fake/keys" ] || fail "$scenario sent lifecycle bytes"
        ;;
    esac
    [ "$(cat "$wt/.fm-slot-fixture")" = 'successor wiring' ] || fail "relaunch changed unrelated slot wiring"
    if [ "$scenario" = locked ]; then
      [ "$(cat "$lock/pid")" = "$$" ] || fail "relaunch stole the allocation lock"
    else
      assert_absent "$lock" "relaunch leaked the allocation lock"
    fi
  done
  pass "relaunch: pool ownership is proven under the allocation lock before entry and again before the post-stop return"
}

test_kimi_relaunch_preserves_concurrent_config_edits() {
  local dir scenario config out rc token inode pane_path
  for scenario in installed install-needed fallback-install; do
    dir=$(new_case "kimi-config-$scenario" rl-kimi-config)
    add_ship_task "$dir" rl-kimi-config claude
    pane_path="$dir/fakebin:$PATH"
    if [ "$scenario" = fallback-install ]; then
      mkdir -p "$dir/user-home/.kimi-code/bin"
      printf '#!/bin/sh\nexit 0\n' > "$dir/user-home/.kimi-code/bin/kimi"
      chmod +x "$dir/user-home/.kimi-code/bin/kimi"
      pane_path="$dir/fakebin:/usr/bin:/bin"
    else
      printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/kimi"
      chmod +x "$dir/fakebin/kimi"
    fi
    mkdir -p "$dir/user-home/.kimi-code"
    config="$dir/user-home/.kimi-code/config.toml"
    printf '# Preserve user settings.\ndefault_model = "original"\n' > "$config"
    if [ "$scenario" = installed ]; then
      HOME="$dir/user-home" "$ROOT/bin/fm-kimi-turnend-hook.sh" install || fail "could not seed Kimi wiring"
    fi
    cp "$config" "$dir/config.before"
    printf kimi > "$dir/fake/becomes"
    cat > "$dir/fake/before-exit" <<'SH'
#!/usr/bin/env bash
set -eu
CASE=${FM_FAKE_DIR%/*}
config="$HOME/.kimi-code/config.toml"
cmp -s "$CASE/config.before" "$config"
set -- "$CASE/home/state"/.rl-kimi-config.relaunch-prepare.*
[ "$#" = 1 ] && [ -f "$1/ready" ]
[ -x "$1/kimi-home/.kimi-code/fm-turn-end.sh" ]
printf '\n[concurrent]\nvalue = "preserved"\n' >> "$config"
cp "$config" "$CASE/config.at-stop"
python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$config" > "$CASE/config.inode"
: > "$CASE/kimi-staging-proven"
SH
    chmod +x "$dir/fake/before-exit"
    out=$(FM_FAKE_PANE_PATH="$pane_path" run_control "$dir" rl-kimi-config relaunch --harness kimi --note 'Keep concurrent configuration edits.'); rc=$?
    expect_code 0 "$rc" "Kimi $scenario relaunch should succeed: $out"
    assert_present "$dir/kimi-staging-proven" "Kimi preparation changed live config or failed to stage wiring"
    [ "$(cat "$dir/fake/command")" = kimi ] || fail "Kimi did not launch"
    if [ "$scenario" = fallback-install ]; then
      assert_contains "$(cat "$dir/fake/literal")" "$dir/user-home/.kimi-code/bin/kimi" \
        "an off-PATH Kimi install did not launch from its owner fallback"
    fi
    python3 - "$config" <<'PY'
import sys
import tomllib

with open(sys.argv[1], "rb") as stream:
    config = tomllib.load(stream)
assert config["default_model"] == "original"
assert config["concurrent"]["value"] == "preserved"
assert len(config["hooks"]) == 1
assert config["hooks"][0]["event"] == "Stop"
PY
    expect_code 0 "$?" "Kimi activation lost concurrent settings or the Stop hook"
    if [ "$scenario" = installed ]; then
      cmp -s "$dir/config.at-stop" "$config" || fail "unchanged Kimi config was altered"
      inode=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$config")
      [ "$inode" = "$(cat "$dir/config.inode")" ] || fail "unchanged Kimi config was replaced"
    fi
    token=$(cat "$dir/home/state/rl-kimi-config.kimi-turnend-token")
    [ "$(cat "$dir/user-home/.kimi-code/fm-turn-end.d/$token")" = "$dir/home/state/rl-kimi-config.turn-ended" ] \
      || fail "Kimi registry does not point to the relaunched task"
    jq -cn --arg cwd "$dir/wt" '{hook_event_name:"Stop",cwd:$cwd}' \
      | HOME="$dir/user-home" bash "$dir/user-home/.kimi-code/fm-turn-end.sh"
    assert_present "$dir/home/state/rl-kimi-config.turn-ended" "Kimi replacement hook did not deliver turn end"
  done
  pass "fm-control relaunch: Kimi activation preserves concurrent settings, avoids unchanged config replacement, and keeps off-PATH installs"
}

test_relaunch_normalizes_control_paths
test_relaunch_proves_recorded_pool_slot_ownership
test_kimi_relaunch_preserves_concurrent_config_edits
test_relaunch_preserves_ampersands_in_executable_paths
test_relaunch_executable_token_table
test_exited_relaunch_normalizes_relative_cursor_executable
test_native_process_path_preserves_entry_boundaries
test_relaunch_ignores_path_assignments_in_arguments
test_live_relaunch_reads_path_from_the_group_leader
test_exited_relaunch_resolves_path_after_worktree_return

test_relaunch_validates_retirement_inputs_before_stop
test_relaunch_uses_the_pane_executable
test_raw_relaunch_validates_the_selected_executable
test_secondmate_preparation_holds_inheritance_until_stop

test_relaunch_recovers_an_exited_shell
test_relaunch_preparation_refuses_before_stop
test_relaunch_rejects_unlaunchable_replacement_before_stop
test_relaunch_stages_wiring_until_stop
test_relaunch_discards_staging_when_exit_refuses

test_relaunch_from_guarded_path

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint
test_relaunch_replaces_stale_task_temp_roots
test_relaunch_reuses_only_canonically_recorded_task_temp
test_relaunch_refuses_repointed_task_temp_alias
test_relaunch_does_not_touch_legacy_root_repointed_during_lookup
test_relaunch_replaces_nested_tmp_alias
test_relaunch_does_not_reuse_legacy_root_by_another_spelling
test_relaunch_from_linked_home_preserves_recorded_worktree
test_relaunch_preserves_registered_merge_poll
test_relaunch_and_pr_replacement_during_closure
test_relaunch_and_pr_replacement_during_closure reused
test_relaunch_preserves_durable_task_metadata
test_relaunch_serializes_concurrent_durable_metadata_publication
test_disabled_relaunch_clears_prior_trace_context
test_relaunch_appends_the_progress_note_to_the_instructions
test_relaunch_requires_a_note_for_a_ship_task
test_harness_switch_moves_the_record_and_clears_prior_wiring
test_relaunch_reevaluates_codex_service_tier || exit $?
test_harness_switch_does_not_carry_the_old_profile_axes
test_harness_switch_resolves_a_prefixed_recorded_harness
test_prefixed_recorded_harness_requires_explicit_replacement
test_same_harness_relaunch_keeps_the_profile_axes
test_native_ultra_relaunch_preserves_profile_and_rejects_before_stop
test_explicit_model_wins_over_the_recorded_one
test_relaunch_onto_an_unverified_harness_is_refused
test_prior_harness_turnend_registry_entry_is_cleared
test_wiring_removal_failure_refuses_before_replacement_arm
test_turnend_auth_paths_are_owned_by_the_control_adapter
test_secondmate_relaunch_picks_up_the_configured_harness_pin
test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop
test_explicit_secondmate_harness_ignores_configured_profile_axes
test_ship_relaunch_ignores_the_crew_harness_config
test_spawn_relaunch_without_a_harness_reuses_the_recorded_one
test_prefixed_prior_harness_wiring_is_still_retired
test_muse_session_binding_is_retired_on_a_harness_switch
test_cursor_session_binding_is_retired_on_a_harness_switch
test_missing_worktree_refuses_before_stopping_anything
test_missing_instructions_refuse_before_stopping_anything
test_checkpoint_refusal_leaves_the_record_byte_identical
test_checkpoint_refuses_uninspectable_head_and_status
test_launch_failure_keeps_the_prior_record_and_reports_it
test_prepublication_failure_keeps_concurrent_durable_metadata
test_post_publication_launch_failure_keeps_the_new_record
test_stop_transport_failure_reconciles_a_dead_agent
test_complete_journal_failure_rolls_back_from_durable_phase
test_prepublication_abort_retires_replacement_wiring_and_busy_state
test_journal_records_the_checkpoint_it_proved
test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter
test_secondmate_relaunch_refuses_an_unmarked_home
test_secondmate_checkpoint_refuses_unreadable_child_state
test_concurrent_relaunch_is_refused
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution
test_agy_relaunch_refuses_non_gemini_models_before_stop
test_agy_relaunch_allows_gemini_models
test_spawn_relaunch_refuses_non_gemini_agy_models
test_spawn_relaunch_refuses_a_live_agent
test_spawn_relaunch_recreates_a_missing_endpoint
test_spawn_relaunch_closes_recreated_endpoint_on_temp_refusal
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher hung-close
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher hung-workspace-read
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher hung-tab-read
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher failed-workspace-read
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher failed-tab-read
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher hung-target-read
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher failed-target-read
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher active-target
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher close-rejected
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher close-confirmed
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher confirmed-after-timeout
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher stale-membership
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher singleton
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher signal-timeout
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher unsafe-hup
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher unsafe-kill
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher escalated-focus
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher workspace-timeout
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher workspace-survives
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher slow-proof
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher hung-move
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher hung-rollback
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher restore-rejected
test_control_relaunch_recreates_a_missing_endpoint
test_herdr_relaunch_recreates_missing_endpoint_without_confusing_worker_pane_for_launcher
test_spawn_relaunch_refuses_a_symlinked_task_record_before_inspection
test_spawn_relaunch_keeps_its_early_meta_lock_continuous
test_spawn_relaunch_refuses_a_pending_authoritative_close
test_spawn_relaunch_refuses_contradicting_flags
test_spawn_relaunch_refuses_an_unrecorded_task
test_spawn_relaunch_refuses_a_shell_that_cannot_return
test_relaunch_reverifies_an_already_in_flight_item_instead_of_rewriting_it
test_relaunch_moves_a_drifted_item_back_in_flight
