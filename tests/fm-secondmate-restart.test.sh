#!/usr/bin/env bash
# bin/fm-secondmate-restart.sh: persist-then-restart, and the honest fallback.
#
# What these pin, all through the real commands (real fm-send, real durable
# steering inbox, real parent-owned reply expectation, real fm-control
# transaction) against a lifecycle-modelling session-provider stub:
#
#   1. The persist request is a GATE. Nothing is stopped until that mate's own
#      correlated save receipt lands on the parent channel, a mate that
#      never answers keeps its agent and gets the re-read message instead, and a
#      mate whose answer is negative or unclear (local or remote) keeps its
#      agent untouched and is reported as stopped.
#   2. The order is persist THEN restart, observable in what reaches the pane.
#   3. The persist request is the task-subset of /stow: it asks for open records
#      and task status, and explicitly not for the memory, learnings, or
#      captain-preference sweeps.
#   4. Every unsafe case says what is known: pre-restart capability and persist
#      failures use the nudge path, while a failed relaunch is reported as an
#      unknown outcome; none is reported as a clean reload.
#   5. A remote mate restarts by running the SAME local control-plane relaunch on
#      its host, over the fm-on transport, with the profile resolved from the
#      PARENT's own pin rather than the remote home's copy of it.
#   6. End to end with bin/fm-update.sh: a live mate whose home needed no
#      fast-forward is still named for restart and genuinely restarted, and one
#      whose runtime cannot prove a restart keeps the honest re-read path with
#      its agent left running.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RESTART="$ROOT/bin/fm-secondmate-restart.sh"

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-secondmate-restart)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

# A session-provider stub that models the two things this pass depends on: the
# harness exit command stops the agent, a launch brief starts the replacement,
# and - when armed - the live mate ANSWERS a doorbell by doing what the persist
# request asks and reporting it on the parent channel with the correlation token
# the request carried. That answer is a real status append read by the real
# pending-reply machinery, not a stubbed verdict.
make_stub() {  # <case-dir>
  local fb="$1/fakebin" tool
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
target=
prev=
for a in "$@"; do
  if [ "$prev" = -t ]; then target=$a; break; fi
  prev=$a
done
case "$target" in
  %*)
    target=$(awk -v pane="$target" '"%" NR == pane { print "fmses:" $0 }' "$D/windows")
    [ -n "$target" ] || exit 1
    ;;
esac
case "${1:-}" in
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
      printf '%s\n' "$payload" > "$D/composer.$target"
      exit 0
    fi
    printf '%s\n' "$payload" >> "$D/keys"
    [ "$payload" = Enter ] && [ -f "$D/composer.$target" ] || exit 0
    payload=$(cat "$D/composer.$target")
    case "${FM_FAKE_DROP_SUBMIT:-}:$payload" in
      exit:/exit|exit:/quit|launch:*'encode launch-brief'*) exit 0 ;;
    esac
    rm -f "$D/composer.$target"
    printf '%s\n' "$payload" >> "$D/submitted"
    case "$payload" in
      /exit|/quit)
        if [ -e "$D/remote-relaunch-start" ] && [ ! -e "$D/remote-relaunch-end" ]; then
          : > "$D/local-relaunch-during-remote"
        fi
        printf 'zsh' > "$D/command.$target"
        ;;
      *'encode launch-brief'*) cat "$D/becomes" > "$D/command.$target" ;;
      ': Firstmate instruction waiting: list '*)
        if [ -x "$D/on-doorbell" ]; then
          "$D/on-doorbell" "$payload"
        fi
        if [ -f "$D/answer-inbox" ]; then
          inbox=$(cat "$D/answer-inbox")
          corr=$(cat "$inbox"/*.msg 2>/dev/null \
            | grep -oE 'corr=[0-9a-f]{16}' | head -1)
          if [ -n "$corr" ]; then
            header=${FM_FAKE_ANSWER_HEADER:-${FM_FAKE_ANSWER_VERB:-done} [$corr]}
            note=${FM_FAKE_ANSWER_NOTE:-Saved all open work.}
            printf '%s: %s\n' "${header//<corr>/$corr}" \
              "${note//<corr>/$corr}" \
              >> "$(cat "$D/answer-status")"
          fi
        fi
        ;;
    esac
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        '#{pane_id}') printf '%%%s\n' "${target#@}"; exit 0 ;;
        *pane_current_command*)
          # Exact-window reads arrive by window id; map it back to the name
          # the keyed state was written under.
          case "$target" in
            @*)
              wname=$(sed -n "${target#@}p" "$D/windows" 2>/dev/null)
              for f in "$D"/command.*:"$wname"; do [ -f "$f" ] && target=${f#"$D"/command.}; done
              ;;
          esac
          if [ -f "$D/command.$target" ]; then cat "$D/command.$target"; else cat "$D/command"; fi
          printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -n "${FM_FAKE_LOCAL_EXIT_DIALOG:-}" ] && mkdir "$D/delayed-dialog" 2>/dev/null; then
      /bin/sleep 8
      cat "$FM_FAKE_LOCAL_EXIT_DIALOG"
    else
      command=$(cat "$D/command.$target" 2>/dev/null || cat "$D/command")
      if [ "$command" = claude ]; then
        text=
        if [ -f "$D/composer.$target" ]; then text=$(cat "$D/composer.$target"); fi
        printf '────────────────────────\n❯ %s\n────────────────────────\n' "$text"
      else
        printf '> \n'
      fi
    fi
    exit 0 ;;
  list-windows)
    [ -f "$D/windows" ] || exit 0
    case "$*" in
      *window_id*) awk '{ print "@" NR " fmses:" $0 }' "$D/windows" | fm_fake_tmux_window_ids "$@" ;;
      *) cat "$D/windows" ;;
    esac
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -t ] && [ "${2:-}" = fakepane ]; then
  printf '%s %s %s zsh\n' "$FM_FAKE_PANE_PID" "$FM_FAKE_PANE_PID" "$FM_FAKE_PANE_PID"
  exit 0
fi
exec /bin/ps "$@"
SH
  chmod +x "$fb/ps"
  for tool in claude codex; do
    printf '#!/bin/sh\nexit 0\n' > "$fb/$tool"
    chmod +x "$fb/$tool"
  done
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  1) /bin/sleep 0.01 ;;
  0.3|1.2) ;;
  *) exec /bin/sleep "$@" ;;
esac
exit 0
SH
  chmod +x "$fb/sleep"
}

# new_case <name> -> a parent home with a stub session provider.
new_case() {
  local dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/fake"
  printf 'claude\n' > "$dir/home/config/secondmate-harness"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  : > "$dir/fake/submitted"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_stub "$dir"
  printf '%s\n' "$dir"
}

# add_local_mate <case-dir> <id> [harness] [backend-line]
# A live LOCAL second mate: a real git worktree for its home, plus the durable
# record this home keeps for it.
add_local_mate() {
  local dir=$1 id=$2 harness=${3:-claude} backend=${4:-}
  local home="$dir/home" smhome="$dir/$id-home"
  fm_git_worktree "$dir/$id-repo" "$smhome" "sm-$id"
  mkdir -p "$smhome/state" "$smhome/data" "$smhome/bin" "$home/data/$id"
  printf '%s\n' "$id" > "$smhome/.fm-secondmate-home"
  printf '# agents\n' > "$smhome/AGENTS.md"
  printf '# charter\n' > "$home/data/$id/brief.md"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$smhome"
    echo "project=$smhome"
    echo "harness=$harness"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$smhome"
    [ -z "$backend" ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" >> "$dir/fake/windows"
  printf '%s' "$smhome" > "$dir/fake/cwd"
}

# add_repo_backed_mate <case-dir> <id> [harness] [backend-line]
# Like add_local_mate, but the world is the one /updatefirstmate actually runs
# against: a bare origin, a firstmate repo clone on its default branch, and the
# mate's home as a DETACHED worktree of that repo already sitting on origin's tip.
# That "already current" home is the shape the old classifier skipped entirely.
add_repo_backed_mate() {  # <case-dir> <id> [harness] [backend]
  local dir=$1 id=$2 harness=${3:-claude} backend=${4:-}
  local home="$dir/home" repo="$dir/fmrepo" smhome="$dir/$id-home"
  if [ ! -d "$repo" ]; then
    git init -q --bare "$dir/origin.git"
    git -C "$dir/origin.git" symbolic-ref HEAD refs/heads/main
    git clone -q "$dir/origin.git" "$dir/seed" 2>/dev/null
    mkdir -p "$dir/seed/bin" "$dir/seed/.agents/skills"
    printf '# agents\n' > "$dir/seed/AGENTS.md"
    printf 'echo a\n' > "$dir/seed/bin/tool.sh"
    printf 's1\n' > "$dir/seed/.agents/skills/note.md"
    # The operational dirs a live home carries are gitignored in a real firstmate
    # checkout; without that the home would read as dirty and be skipped.
    printf '/data/\n/state/\n/config/\n/projects/\n/.no-mistakes/\n.fm-secondmate-home\n' \
      > "$dir/seed/.gitignore"
    git -C "$dir/seed" add -A
    git -C "$dir/seed" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm c1
    git -C "$dir/seed" push -q origin main
    git clone -q "$dir/origin.git" "$repo"
    git -C "$repo" remote set-head origin main >/dev/null 2>&1 || true
    touch "$home/state/.last-watcher-beat"
  fi
  git -C "$repo" worktree add -q --detach "$smhome" main
  mkdir -p "$smhome/state" "$smhome/data" "$home/data/$id"
  printf '%s\n' "$id" > "$smhome/.fm-secondmate-home"
  printf '# charter\n' > "$home/data/$id/brief.md"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$smhome"
    echo "project=$smhome"
    echo "harness=$harness"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$smhome"
    [ -z "$backend" ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" >> "$dir/fake/windows"
  printf '%s' "$smhome" > "$dir/fake/cwd"
}

# run_update_in_case <case-dir>: the real /updatefirstmate mechanics over that world.
run_update_in_case() {
  local dir=$1
  env PATH="$dir/fakebin:$PATH" FM_FAKE_DIR="$dir/fake" \
    FM_ROOT_OVERRIDE="$dir/fmrepo" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    FM_SSH_BIN="${FM_TEST_SSH_BIN:-ssh}" \
    "$ROOT/bin/fm-update.sh" 2>/dev/null
}

# arm_answer <case-dir> <id>: make the modelled mate answer the persist request.
arm_answer() {
  local dir=$1 id=$2
  printf '%s' "$dir/home/state/$id.inbox" > "$dir/fake/answer-inbox"
  printf '%s' "$dir/home/state/$id.status" > "$dir/fake/answer-status"
}

run_restart() {  # <case-dir> <args...>
  local dir=$1 pane_pid rc; shift
  # The preparation guard reads the foreground process's native environment.
  # Keep a real process with the fixture PATH alive until restart finishes.
  env PATH="$dir/fakebin:$PATH" /bin/sleep 120 >/dev/null 2>&1 &
  pane_pid=$!
  env FM_FAKE_PANE_PID="$pane_pid" \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_FAKE_DIR="$dir/fake" \
    FM_SPAWN_NO_GUARD=1 FM_SECONDMATE_PERSIST_POLL="${FM_TEST_PERSIST_POLL:-1}" \
    FM_SECONDMATE_PERSIST_WAIT="${FM_TEST_PERSIST_WAIT:-30}" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=2 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_SSH_BIN="${FM_TEST_SSH_BIN:-ssh}" \
    "$RESTART" "$@" 2>&1
  rc=$?
  kill "$pane_pid" 2>/dev/null || true
  wait "$pane_pid" 2>/dev/null || true
  return "$rc"
}

test_usage_includes_all_exit_statuses() {
  local help invalid rc
  help=$("$RESTART" --help); rc=$?
  expect_code 0 "$rc" "help must succeed without a mate argument"
  assert_contains "$help" 'itself is unusable; 2 invalid use.' \
    "help must include the complete exit status description"
  invalid=$("$RESTART" 2>&1); rc=$?
  expect_code 2 "$rc" "missing mate arguments must be reported as invalid use"
  [ "$invalid" = "$help" ] || fail "missing mate arguments must print the same full usage"
  pass "help and invalid invocation show all exit statuses"
}

# --- T1: the persist request is the task subset of /stow, and it gates --------
test_persist_gates_and_asks_only_for_open_records() {
  local dir out rc request corr rec recovery
  dir=$(new_case gate)
  add_local_mate "$dir" sm1 pi
  printf 'pi' > "$dir/fake/command"
  # No answer armed: the mate never confirms its open work is written down.
  out=$(FM_TEST_PERSIST_WAIT=0 run_restart "$dir" fm-sm1); rc=$?

  expect_code 3 "$rc" "an unconfirmed persist is a fallback, not a success"$'\n'"$out"
  assert_contains "$out" "nudged: sm1:" "an unconfirmed persist must fall back to the re-read message"
  assert_contains "$out" "its open work is written down" "the fallback must name the missing confirmation"
  assert_not_contains "$out" "restarted: sm1" "a mate that never confirmed must not be restarted"
  assert_contains "$out" "summary: 0 of 1 restarted" "the summary must not claim a reload"
  # The agent is untouched: nothing exited, nothing relaunched.
  ! grep -Eq '^/(exit|quit)$' "$dir/fake/literal" \
    || fail "the agent was stopped without a confirmed persist"
  assert_absent "$dir/home/state/sm1.control-relaunch" \
    "a restart transaction was opened without a confirmed persist"
  request=$(cat "$dir/home/state/sm1.inbox/001.msg")
  corr=$(printf '%s\n' "$request" | grep -oE 'corr=[0-9a-f]{16}' | head -1)
  rec="$dir/home/state/pending-replies/${corr#corr=}"
  grep -qx 'phase=awaiting_report' "$rec" \
    || fail "the timed-out persist expectation was closed instead of left to recovery"

  # The request the mate actually received is the open-record half of /stow only.
  assert_contains "$request" "Open-record persistence" "the request must reuse stow's open-record contract"
  assert_contains "$request" "file a task for each open record" "the request must ask for the unfiled open records"
  assert_contains "$request" "correct any task whose status" "the request must ask for stale task status"
  assert_contains "$request" "captain call you had formed but never registered" \
    "the request must flush an unregistered captain call"
  assert_contains "$request" "Do NOT run the memory, learnings, or captain-preference sweeps" \
    "the request must exclude the memory curation half of stow"
  assert_contains "$request" 'done [corr=<request id>]: Saved all open work.' \
    "the delivered request must tell the mate which receipt releases the gate"
  recovery=$(
    . "$ROOT/bin/fm-pending-reply-lib.sh"
    fm_pending_reply_recovery_message "$rec"
  )
  assert_contains "$recovery" 'done [corr=<request id>]: Saved all open work.' \
    "the emitted recovery prompt must preserve the required receipt"
  assert_not_contains "$request" "stop every background shell task" \
    "the running Pi mate must keep its background tasks when the replacement is Claude"
  pass "T1 persist is a gate, and asks for open records and task status only"
}

# --- T2: persist THEN restart, in that order --------------------------------
test_persist_precedes_restart() {
  local dir out rc doorbell_line exit_line
  dir=$(new_case order)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1

  out=$(run_restart "$dir" sm1); rc=$?

  expect_code 0 "$rc" "a confirmed persist should restart the mate"$'\n'"$out"
  assert_contains "$out" "restarted: sm1 (claude)" "the mate should be restarted on its pinned runtime"
  assert_contains "$out" "summary: 1 of 1 restarted, 0 nudged, 0 unreached" "the summary should report the reload"
  # The pane transcript orders the two phases: the instruction doorbell first,
  # the harness exit command only after it.
  doorbell_line=$(grep -n '^: Firstmate instruction waiting: ' "$dir/fake/submitted" | head -1 | cut -d: -f1)
  exit_line=$(grep -n '^/exit$' "$dir/fake/submitted" | head -1 | cut -d: -f1)
  [ -n "$doorbell_line" ] || fail "the persist request never reached the mate"
  [ -n "$exit_line" ] || fail "the mate was never stopped, so it was not restarted"
  [ "$doorbell_line" -lt "$exit_line" ] \
    || fail "the agent was stopped before it was asked to persist (persist line $doorbell_line, exit line $exit_line)"
  # The reply expectation is settled rather than left open behind the restart.
  grep -h '^phase=' "$dir/home/state/pending-replies"/* | grep -q '^phase=resolved$' \
    || fail "the persist answer did not settle its durable expectation"
  pass "T2 the mate persists before anything is stopped"
}

# --- T2b: an answer delivered at a zero-second bound still releases the gate -
test_arrived_answer_precedes_deadline_check() {
  local dir out rc
  dir=$(new_case arrived-at-bound)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1

  out=$(FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

  expect_code 0 "$rc" "an answer delivered with the request must beat the deadline check"$'\n'"$out"
  assert_contains "$out" "restarted: sm1" "the arrived persist answer was ignored at the deadline"
  pass "T2b an arrived persist answer is resolved before timeout"
}

# --- T2c: an answer arriving between resolution and timeout wins -------------
test_answer_between_resolution_and_timeout_wins() {
  local dir out rc
  dir=$(new_case answer-at-timeout-decision)
  add_local_mate "$dir" sm1

  : > "$dir/home/state/sm1.status"
  # Delay the modelled answer until the first status scan has already missed it.
  cat > "$dir/fakebin/grep" <<'SH'
#!/usr/bin/env bash
set -u
command -p grep "$@"
rc=$?
case "$rc:${1:-}:${3:-}" in
  1:-aE:*corr=*)
    corr=$(printf '%s\n' "$3" | command -p grep -oE '[0-9a-f]{16}') || exit "$rc"
    printf 'done [corr=%s]: Saved all open work. (via-helper)\n' "$corr" \
      >> "${FM_FAKE_DIR%/fake}/home/state/sm1.status"
    ;;
esac
exit "$rc"
SH
  chmod +x "$dir/fakebin/grep"

  out=$(FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

  expect_code 0 "$rc" "an answer already on disk at the timeout decision must release the gate"$'\n'"$out"
  assert_contains "$out" "restarted: sm1" "the reply that raced the timeout was ignored"
  assert_not_contains "$out" "nudged: sm1" "a confirmed mate must not take the timeout fallback"
  pass "T2c a reply between the preliminary scan and timeout decision wins"
}

install_poll_clock() {
  local dir=$1
  date +%s > "$dir/fake/started"
  printf '0\n' > "$dir/fake/elapsed"
  cat > "$dir/fakebin/date" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = +%s ]; then
  read -r started < "$FM_FAKE_DIR/started"
  read -r elapsed < "$FM_FAKE_DIR/elapsed"
  printf '%s\n' "$((started + elapsed))"
else
  exec /bin/date "$@"
fi
SH
  mv "$dir/fakebin/sleep" "$dir/fakebin/fixture-sleep"
  cat > "$dir/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = 7 ] || exec "${0%/*}/fixture-sleep" "$@"
read -r elapsed < "$FM_FAKE_DIR/elapsed"
printf '%s\n' "$((elapsed + 7))" > "$FM_FAKE_DIR/elapsed"
exec "$FM_FAKE_DIR/on-poll-sleep" "$elapsed"
SH
  chmod +x "$dir/fakebin/date" "$dir/fakebin/sleep" "$dir/fake/on-poll-sleep"
}

install_status_read_observer() {
  local dir=$1
  command -v python3 >/dev/null || fail 'python3 is required to observe status reads'
  cat > "$dir/fakebin/observe-status" <<'PY'
#!/usr/bin/env python3
import ctypes
import os
import struct
import subprocess
import sys
from pathlib import Path

IN_ACCESS, IN_CLOSE_WRITE, IN_OPEN = 0x01, 0x08, 0x20
fixture = Path(os.environ['FM_FAKE_DIR'])
status = Path(os.environ['FM_STATE_OVERRIDE']) / f'{sys.argv[1]}.status'
libc = ctypes.CDLL(None, use_errno=True)
fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
status_watch = libc.inotify_add_watch(fd, os.fsencode(status), IN_OPEN | IN_ACCESS)
clock_watch = libc.inotify_add_watch(fd, os.fsencode(fixture / 'elapsed'), IN_OPEN | IN_CLOSE_WRITE)
if min(fd, status_watch, clock_watch) < 0:
    raise OSError(os.strerror(ctypes.get_errno()))

result = subprocess.run([os.environ['FM_FAKE_RESTART'], *sys.argv[1:]])
reads_by_poll = [0]
for watch, mask, _, _ in struct.iter_unpack('iIII', os.read(fd, 65536)):
    if watch == status_watch and mask == IN_ACCESS:
        reads_by_poll[-1] += 1
    elif watch == clock_watch and mask == IN_CLOSE_WRITE:
        reads_by_poll.append(0)
(fixture / 'status-reads').write_text(' '.join(map(str, reads_by_poll)) + '\n')
sys.exit(result.returncode)
PY
  chmod +x "$dir/fakebin/observe-status"
}

# --- T2d: a silent mate's unchanged status log is scanned once per change ----
test_silent_unchanged_log_is_not_rescanned() {
  local dir out rc status real_restart="$RESTART"
  if [ "$(uname -s)" != Linux ]; then
    echo '# skipping T2d (requires Linux inotify)'
    return 0
  fi
  dir=$(new_case silent-unchanged-log)
  add_local_mate "$dir" sm1
  status="$dir/home/state/sm1.status"
  printf 'working: unrelated\n' > "$status"
  cat > "$dir/fake/on-poll-sleep" <<'SH'
#!/usr/bin/env bash
if [ "$1" -eq 7 ]; then
  printf 'working: still unrelated\n' >> "$FM_STATE_OVERRIDE/sm1.status"
fi
SH
  install_poll_clock "$dir"
  install_status_read_observer "$dir"

  out=$(FM_TEST_PERSIST_WAIT=28 FM_TEST_PERSIST_POLL=7 FM_FAKE_RESTART="$real_restart" \
    RESTART="$dir/fakebin/observe-status" run_restart "$dir" sm1); rc=$?

  expect_code 3 "$rc" "a silent mate must fall back at the deadline"$'\n'"$out"
  assert_contains "$out" "nudged: sm1" "a silent mate must take the timeout fallback"
  assert_equals '1 0 1 0 1' "$(cat "$dir/fake/status-reads")" \
    "expected one status read at the first poll, after the change, and at the deadline"
  pass "T2d an unchanged silent log is scanned once per change and again at the deadline"
}

# --- T3: a runtime that cannot prove a restart never gets one ----------------
test_unprovable_runtime_falls_back() {
  local dir out rc
  dir=$(new_case unprovable)
  # zellij has no recovery-grade agent-state classifier, so "the old agent
  # stopped and the replacement came up" can never be established there.
  add_local_mate "$dir" sm1 claude zellij

  out=$(run_restart "$dir" sm1); rc=$?

  expect_code 3 "$rc" "an unprovable runtime must not report a reload"$'\n'"$out"
  assert_contains "$out" "nudged: sm1:" "an unprovable runtime must fall back to the re-read message"
  assert_contains "$out" "cannot prove an agent stopped" "the fallback must name the runtime limit"
  assert_not_contains "$out" "restarted: sm1" "an unprovable runtime must not be reported as restarted"
  # It is never even asked to spend a turn persisting, because it could not be
  # restarted afterwards either way; the only thing it was handed is the nudge.
  assert_no_grep 'Open-record persistence' "$dir/home/state/sm1.inbox/001.msg" \
    "a mate that cannot be restarted should not be asked to persist first"
  assert_grep 're-read your AGENTS.md' "$dir/home/state/sm1.inbox/001.msg" \
    "the fallback should hand the mate the ordinary re-read message"
  pass "T3 a runtime that cannot prove a restart falls back to the re-read message"
}

# --- T4: a mate with no durable record in this home --------------------------
test_unknown_mate_is_accounted_for() {
  local dir out rc
  dir=$(new_case unknown)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1

  out=$(run_restart "$dir" sm1 ghost); rc=$?

  expect_code 3 "$rc" "an unknown mate must not pass silently"$'\n'"$out"
  assert_contains "$out" "restarted: sm1" "the known mate should still be restarted"
  assert_contains "$out" "ghost:" "the unknown mate must be accounted for by name"
  assert_contains "$out" "no durable record" "the unknown mate's reason must be concrete"
  assert_contains "$out" "summary: 1 of 2 restarted, 0 nudged, 1 unreached" "the summary must count both mates"
  pass "T4 every named mate is accounted for, including one this home does not know"
}

# --- T5: a refused restart leaves the mate running and says so ---------------
test_refused_restart_falls_back_without_claiming_a_reload() {
  local dir out rc before
  dir=$(new_case refused)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  # muse is a crewmate-only adapter, so the control plane refuses a secondmate
  # relaunch onto it BEFORE stopping anything.
  printf 'muse\n' > "$dir/home/config/secondmate-harness"
  before=$(cat "$dir/fake/command")

  out=$(run_restart "$dir" sm1); rc=$?

  expect_code 3 "$rc" "a refused restart must not be reported as a reload"$'\n'"$out"
  assert_contains "$out" "unreached: sm1:" "a failed restart must be reported as unknown"
  assert_contains "$out" "restart outcome is unknown" "the report must not attribute an ambiguous failure"
  assert_not_contains "$out" "nudged: sm1" "a failed restart must not claim the old agent was nudged"
  assert_not_contains "$out" "restarted: sm1" "a refused restart must not be reported as restarted"
  [ "$(cat "$dir/fake/command")" = "$before" ] \
    || fail "a refusal before the stop should leave the running agent exactly as it was"
  ! grep -Fxq -e /exit -e /quit "$dir/fake/literal" \
    || fail "a pre-stop refusal must not type an exit command"
  pass "T5 a refused restart leaves the mate running and reports an unknown outcome"
}

# --- T6: a remote mate restarts over the fm-on hop, on the parent's pin -------
# The seam decodes what fm-on.sh actually put on the wire, so this pins the
# host-local command and the profile the PARENT resolved, not a local shortcut.
# The far side also models the live mate: it answers the persist request that
# crossed the same hop, on the parent channel, with that request's own token.
setup_remote_case() {  # <case-dir> <id> <ssh-mode> [harness]
  local dir=$1 id=$2 mode=$3 harness=${4:-claude}
  local fb="$dir/fakebin"
  mkdir -p "$dir/$id-home"
  {
    echo "window=remote:$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$dir/$id-home"
    echo "project=$dir/$id-home"
    echo "harness=$harness"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/$id-home"
    echo "remote_host=remote-mac"
    echo "remote_backend=herdr"
    echo "remote_target=fm-remote:2ndmate-$id"
  } > "$dir/home/state/$id.meta"
  printf -- '- %s - remote domain (host: remote-mac; root: /srv/fm; home: /srv/%s; scope: things; projects: p; added 2026-09-03)\n' \
    "$id" "$id" > "$dir/home/data/secondmates.md"
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2  # host, fm-remote-entrypoint.sh
argv_b64=$4
decode() { printf '%s' "$1" | base64 --decode 2>/dev/null || printf '%s' "$1" | base64 -D; }
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done < <(decode "$argv_b64")
printf '%s\n' "${rargs[*]}" >> "$FM_FAKE_SSH_LOG"
sum() {
  local digest
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 "$1") || return 1
  else
    digest=$(sha256sum "$1") || return 1
  fi
  printf '%s\n' "${digest%% *}"
}
case "${FM_FAKE_SSH_MODE:-ok}" in
  unreachable) exit 255 ;;
esac
case "${rargs[1]:-}" in
  get)
    case "${FM_FAKE_SSH_MODE:-ok}" in
      mirror-failure) exit 255 ;;
      mirror-race)
        : > "$FM_FAKE_DIR/mirror-fetching"
        deadline=$((SECONDS + 35))
        until [ -e "$FM_FAKE_DIR/mirror-release" ]; do
          [ "$SECONDS" -lt "$deadline" ] || exit 255
          /bin/sleep 0.05
        done
        ;;
    esac
    printf '# gap\n'
    ;;
  observe)
    if [ "${FM_FAKE_SSH_MODE:-ok}" = slow-exit-dialog ] && [ "${rargs[3]:-}" = --exit-dialog ]; then
      /bin/sleep 8
      printf 'exit-confirm\n'
    fi
    ;;
  send)
    # Model the live remote mate: act on the instruction and report back on the
    # parent channel, carrying the correlation token the request embedded.
    if [[ "${FM_FAKE_SSH_MODE:-ok}" == mirror-* && "${rargs[3]:-}" == *'Open-record persistence'* ]]; then
      corr=$(printf '%s' "${rargs[3]:-}" | grep -oE 'corr=[0-9a-f]{16}' | head -1)
      [ -n "$corr" ] || exit 1
      payload="$FM_FAKE_DIR/mirror-payload"
      receipt="done [$corr]: Saved all open work."
      blocker="blocked [$corr]:"
      case "$FM_FAKE_SSH_MODE" in
        mirror-ambiguous-*) blocker="${FM_FAKE_SSH_MODE#mirror-ambiguous-} [corr=ffffffffffffffff] [$corr]:" ;;
        mirror-malformed-first) blocker="blocked [$corr] [source=retry:2]:" ;;
        mirror-malformed-source-key) blocker="blocked [source=retry:2] [$corr]:" ;;
        mirror-malformed-key) blocker="blocked [key=save backlog] [$corr]:" ;;
        mirror-malformed-note-key) blocker="blocked [$corr]: [key=save backlog]" ;;
        mirror-malformed-unclosed) blocker="blocked [source=retry [$corr]:" ;;
      esac
      status="$FM_HOME/state/${rargs[2]}.status"
      case "$FM_FAKE_SSH_MODE" in
        mirror-malformed-*)
          printf '%s one record was never written\n%s\n' "$blocker" "$receipt" > "$payload"
          ;;
        mirror-repeated-correction)
          correction="done [corr=ffffffffffffffff]: Audit complete. Save request $corr has an unwritten record."
          printf '%s\n%s\n%s\n' "$correction" "$receipt" "$correction" > "$payload"
          ;;
        mirror-torn-save|mirror-same-size)
          printf '%s\n' "$receipt" > "$payload"
          ;;
        *)
          printf '%s\n%s one record was never written, see data/save-gap.md\n' "$receipt" "$blocker" > "$payload"
          ;;
      esac
      case "$FM_FAKE_SSH_MODE" in
        mirror-torn-save) printf '%s' "$receipt" >> "$status" ;;
        mirror-torn-blocker) printf '%s\n%s' "$receipt" "$blocker" >> "$status" ;;
      esac
      : > "$FM_FAKE_DIR/empty"
      from=0
      from_hash=$(sum "$FM_FAKE_DIR/empty") || exit 1
      payload_hash=$(sum "$payload") || exit 1
      to_hash=$payload_hash
      bytes=$(wc -c < "$payload" | tr -d ' ')
      if [ "$FM_FAKE_SSH_MODE" = mirror-same-size ]; then
        prefix='working: '
        printf '%s%*s' "$prefix" "$((bytes - ${#prefix}))" '' > "$status"
        from=1
        printf '\n' > "$FM_FAKE_DIR/remote-prefix"
        from_hash=$(sum "$FM_FAKE_DIR/remote-prefix") || exit 1
        cat "$FM_FAKE_DIR/remote-prefix" "$payload" > "$FM_FAKE_DIR/remote-log"
        to_hash=$(sum "$FM_FAKE_DIR/remote-log") || exit 1
        mkdir -p "$FM_STATE_OVERRIDE/remote-replies"
        printf 'schema=fm-remote-reply-cursor.v1\noffset=%s\nprefix_sha256=%s\n' "$from" "$from_hash" \
          > "$FM_STATE_OVERRIDE/remote-replies/${rargs[2]}.cursor"
      fi
      {
        printf 'schema=fm-remote-delta.v1\nstatus=delta\npath=state/parent-replies.status\n'
        printf 'from_offset=%s\nto_offset=%s\n' "$from" "$((from + bytes))"
        printf 'from_prefix_sha256=%s\nto_prefix_sha256=%s\n' "$from_hash" "$to_hash"
        printf 'payload_sha256=%s\npayload_bytes=%s\nreason=\n\n' "$payload_hash" "$bytes"
        cat "$payload"
      } > "$FM_FAKE_DIR/mirror-result"
      [ "$FM_FAKE_SSH_MODE" != mirror-same-size ] || exit 0
      ( "$FM_FAKE_ROOT/bin/fm-procevent-remote-reply.sh" ingest "${rargs[2]}" "$FM_FAKE_DIR/mirror-result" \
          > "$FM_FAKE_DIR/mirror.log" 2>&1
        printf '%s\n' "$?" > "$FM_FAKE_DIR/mirror-done" ) < /dev/null > /dev/null 2>&1 &
      ready=mirror-done
      [ "$FM_FAKE_SSH_MODE" != mirror-race ] || ready=mirror-fetching
      deadline=$((SECONDS + 15))
      until [ -e "$FM_FAKE_DIR/$ready" ]; do
        [ "$SECONDS" -lt "$deadline" ] || exit 1
        /bin/sleep 0.05
      done
      if [ "${FM_FAKE_RETIRE_AFTER_INGEST:-0}" = 1 ]; then
        inbox="$FM_HOME/state/procevent-inbox"
        capture="$inbox/remote-reply-${rargs[2]}.1"
        mkdir -p "$inbox" || exit 1
        cp "$FM_FAKE_DIR/mirror-result" "$capture.result" || exit 1
        printf 'remote-reply\n' > "$capture.adapter" || exit 1
        "$FM_FAKE_ROOT/bin/fm-procevent-remote-reply.sh" retire "${rargs[2]}" --force \
          > "$FM_FAKE_DIR/mirror-retire.out" 2>&1 || exit 1
      fi
      exit 0
    fi
    if [ -n "${FM_FAKE_ANSWER_STATUS:-}" ]; then
      corr=$(printf '%s' "${rargs[3]:-}" | grep -oE 'corr=[0-9a-f]{16}' | head -1)
      [ -z "$corr" ] || printf '%s [%s]: %s\n' "${FM_FAKE_ANSWER_VERB:-done}" "$corr" \
        "${FM_FAKE_ANSWER_NOTE:-Saved all open work.}" \
        >> "$FM_FAKE_ANSWER_STATUS"
    fi
    ;;
  relaunch)
    case "${FM_FAKE_SSH_MODE:-ok}" in
      fail-relaunch)
        printf 'error: remote host-local relaunch failed\n' >&2
        exit 1
        ;;
      dialog-refusal|exit-timeout)
        reason='the agent did not stop within 30s'
        if [ "$FM_FAKE_SSH_MODE" = dialog-refusal ]; then
          reason='Claude is showing its background-tasks exit confirmation because the session still runs background tasks, and no key was sent to it'
        fi
        printf '%s\n' 'warning: ignoring an invalid configured effort token' \
          "error: exit-delivered ${rargs[2]} interrupt=not-needed exit-command=delivered agent-state=alive exit=unconfirmed; $reason" >&2
        exit 1
        ;;
      slow-relaunch)
        : > "$FM_FAKE_DIR/remote-relaunch-start"
        /bin/sleep 2
        : > "$FM_FAKE_DIR/remote-relaunch-end"
        ;;
      overlap-relaunch)
        : > "$FM_FAKE_DIR/remote-relaunch-start"
        deadline=$((SECONDS + 15))
        until [ -e "$FM_FAKE_DIR/local-relaunch-during-remote" ]; do
          [ "$SECONDS" -lt "$deadline" ] || exit 1
          /bin/sleep 0.05
        done
        : > "$FM_FAKE_DIR/remote-relaunch-end"
        ;;
    esac
    printf 'relaunched %s harness=%s from=claude model=%s effort=%s backend=herdr endpoint=fm-remote:2ndmate-%s worktree=/srv/%s\n' \
      "${rargs[2]}" "${rargs[3]}" "${rargs[4]}" "${rargs[5]}" "${rargs[2]}" "${rargs[2]}"
    ;;
esac
exit 0
SH
  chmod +x "$fb/fake-ssh"
  : > "$dir/ssh.log"
  export FM_FAKE_SSH_LOG="$dir/ssh.log"
  export FM_FAKE_SSH_MODE="$mode"
  export FM_TEST_SSH_BIN="$fb/fake-ssh"
}

test_remote_mate_restarts_over_the_transport_hop() {
  local dir out rc relaunch_line
  dir=$(new_case remote)
  setup_remote_case "$dir" sm2 ok
  export FM_FAKE_ANSWER_STATUS="$dir/home/state/sm2.status"
  # The parent's own pin is what the replacement must run on; the remote home's
  # copy of config/secondmate-harness is a different home's file.
  printf 'codex big-model high\n' > "$dir/home/config/secondmate-harness"

  out=$(run_restart "$dir" fm-sm2); rc=$?
  unset FM_FAKE_ANSWER_STATUS

  expect_code 0 "$rc" "a remote mate should restart over its transport hop"$'\n'"$out"
  assert_contains "$out" "restarted: sm2 on remote-mac (codex)" \
    "a remote restart should be reported with its host and the parent's pinned runtime"
  relaunch_line=$(grep '^fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" | head -1)
  [ -n "$relaunch_line" ] || fail "no relaunch crossed the transport hop"$'\n'"$(cat "$dir/ssh.log")"
  [ "$relaunch_line" = "fm-remote-secondmate-control.sh relaunch sm2 codex big-model high" ] \
    || fail "the host-local relaunch did not carry the parent's resolved profile: $relaunch_line"
  # The persist request crossed the SAME hop before the restart did.
  grep -q '^fm-remote-secondmate-control.sh send .*stop every background shell task you started' \
    "$dir/ssh.log" || fail "the running Claude mate must get the cleanup request when the replacement is Codex"
  [ "$(grep -n '^fm-remote-secondmate-control.sh send' "$dir/ssh.log" | head -1 | cut -d: -f1)" \
     -lt "$(grep -n '^fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" | head -1 | cut -d: -f1)" ] \
    || fail "the remote mate was restarted before it was asked to persist"$'\n'"$(cat "$dir/ssh.log")"
  assert_contains "$(cat "$dir/home/state/sm2.meta")" "harness=codex" \
    "remote restart must update harness in parent meta record"
  assert_contains "$(cat "$dir/home/state/sm2.meta")" "model=big-model" \
    "remote restart must update model in parent meta record"
  assert_contains "$(cat "$dir/home/state/sm2.meta")" "effort=high" \
    "remote restart must update effort in parent meta record"
  pass "T6 a remote mate restarts through the host-local control plane over the fm-on hop"
}

test_remote_exit_dialog_refusal_takes_priority_over_warning() {
  local dir out rc
  dir=$(new_case dialog-refusal)
  setup_remote_case "$dir" sm2 dialog-refusal

  out=$(FM_FAKE_ANSWER_STATUS="$dir/home/state/sm2.status" run_restart "$dir" sm2); rc=$?

  expect_code 3 "$rc" "the remote exit dialog should leave the mate unreached: $out"
  assert_contains "$out" 'unreached: sm2: the restart outcome is unknown: exit-delivered sm2' \
    "the summary must include the remote relaunch refusal"
  assert_contains "$out" 'Claude is showing its background-tasks exit confirmation' \
    "the summary must name the dialog even when a warning came first"
  pass "a remote restart reports the exit dialog refusal after a warning"
}

test_remote_exit_timeout_keeps_first_diagnostic() {
  local dir out rc
  dir=$(new_case exit-timeout)
  setup_remote_case "$dir" sm2 exit-timeout opencode

  out=$(FM_FAKE_ANSWER_STATUS="$dir/home/state/sm2.status" run_restart "$dir" sm2); rc=$?

  expect_code 3 "$rc" "an ordinary exit timeout should leave the mate unreached: $out"
  assert_contains "$out" 'unreached: sm2: the restart outcome is unknown: warning: ignoring an invalid configured effort token' \
    "a generic exit timeout must preserve the first diagnostic"
  pass "a remote restart preserves diagnostic order for an ordinary exit timeout"
}

# --- T7: an unreachable host is unknown, never a claimed reload --------------
test_unreachable_host_is_reported_unknown() {
  local dir out rc
  dir=$(new_case unreachable)
  setup_remote_case "$dir" sm3 unreachable

  out=$(run_restart "$dir" sm3); rc=$?

  expect_code 3 "$rc" "an unreachable host must not be reported as a reload"$'\n'"$out"
  assert_not_contains "$out" "restarted: sm3" "an unreachable host must not be claimed as restarted"
  assert_contains "$out" "sm3:" "the unreachable mate must still be named"
  assert_contains "$out" "could not be delivered" "an unreachable host must be reported as undelivered, not as reloaded"
  pass "T7 an unreachable host is reported honestly instead of claimed as reloaded"
}

test_slow_exit_dialog_observation_does_not_block_restart() {
  local dir out rc
  dir=$(new_case slow-exit-dialog)
  rm "$dir/fakebin/sleep"
  setup_remote_case "$dir" sm1 slow-exit-dialog
  add_local_mate "$dir" sm2
  printf -- '- sm2 - local domain (home: %s; scope: things; projects: p; added 2026-09-03)\n' \
    "$dir/sm2-home" >> "$dir/home/data/secondmates.md"
  arm_answer "$dir" sm2

  out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1 sm2); rc=$?

  expect_code 3 "$rc" "the mate without a save reply should fall back to a nudge: $out"
  [ "$(grep -Fxc 'fm-remote-secondmate-control.sh observe sm1 --exit-dialog' "$dir/ssh.log")" -eq 2 ] \
    || fail "the stalled remote dialog probe must run before both the save request and the fallback"
  assert_grep 'stop every background shell task you started' "$dir/ssh.log" \
    "the preflight timeout must allow the remote save request"
  assert_grep 're-read your AGENTS.md' "$dir/ssh.log" \
    "the fallback timeout must allow the remote nudge"
  assert_contains "$out" 'nudged: sm1: it did not confirm within 0s' \
    "a late dialog response must leave the normal fallback available"
  assert_contains "$out" 'restarted: sm2 (claude)' \
    "the later mate must still restart after confirming its save request"
  pass "a slow remote dialog observation does not suppress save requests or nudges"
}

test_slow_local_exit_dialog_observation_does_not_block_restart() {
  local dir out rc
  dir=$(new_case slow-local-exit-dialog)
  rm "$dir/fakebin/sleep"
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1

  out=$(FM_FAKE_LOCAL_EXIT_DIALOG="$ROOT/tests/fixtures/claude-exit/background-tasks.screen" \
    FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

  [ -d "$dir/fake/delayed-dialog" ] || fail "the local dialog probe did not reach the pane"
  expect_code 0 "$rc" "a late dialog response must leave the save and restart available: $out"
  assert_contains "$out" 'restarted: sm1 (claude)' \
    "the mate must restart after confirming its save request"
  pass "a slow local dialog observation does not suppress the restart"
}

# --- T8: a local restart lands on this home's durable pin, and says which -----
test_local_restart_uses_the_home_pin_and_reports_what_ran() {
  local dir out rc
  dir=$(new_case pin)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  printf 'codex\n' > "$dir/home/config/secondmate-harness"
  printf 'codex' > "$dir/fake/becomes"

  out=$(run_restart "$dir" sm1); rc=$?

  expect_code 0 "$rc" "a pinned local restart should succeed"$'\n'"$out"
  assert_contains "$out" "restarted: sm1 (codex)" \
    "the restart should land on this home's pin and report the runtime that actually came up"
  [ "$(grep '^harness=' "$dir/home/state/sm1.meta" | tail -1)" = "harness=codex" ] \
    || fail "the durable record did not follow the replacement onto the pinned runtime"
  pass "T8 a local restart re-resolves this home's pin and reports the runtime that came up"
}

test_native_ultra_restart_keeps_local_and_remote_profiles() {
  local dir out rc relaunch_line
  dir=$(new_case native-local)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  printf 'pi codex-native/gpt-6-astra ultra\n' > "$dir/home/config/secondmate-harness"
  printf 'pi' > "$dir/fake/becomes"
  printf '#!/usr/bin/env bash\nprintf "Options: --tui-mode\\n"\n' > "$dir/fakebin/pi"
  chmod +x "$dir/fakebin/pi"
  out=$(run_restart "$dir" sm1); rc=$?
  expect_code 0 "$rc" "native local restart failed: $out"
  assert_contains "$out" "restarted: sm1 (pi)" "native local restart did not complete"
  assert_contains "$(cat "$dir/home/state/sm1.meta")" "effort=ultra" "local restart dropped native effort"
  assert_contains "$(cat "$dir/fake/literal")" "--codex-effort 'ultra'" "local restart dropped native launch flag"

  dir=$(new_case native-remote)
  setup_remote_case "$dir" sm2 ok
  export FM_FAKE_ANSWER_STATUS="$dir/home/state/sm2.status"
  printf 'pi-signed codex-native/gpt-6-astra ultra\n' > "$dir/home/config/secondmate-harness"
  out=$(run_restart "$dir" sm2); rc=$?
  unset FM_FAKE_ANSWER_STATUS
  expect_code 0 "$rc" "native remote restart failed: $out"
  relaunch_line=$(grep '^fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" | head -1)
  [ "$relaunch_line" = "fm-remote-secondmate-control.sh relaunch sm2 pi-signed codex-native/gpt-6-astra ultra" ] \
    || fail "remote restart dropped native profile: $relaunch_line"
  pass "native Ultra survives local restart and the remote restart transport"
}

# --- T9: an unrelated concurrent reply cannot release the persist gate -------
assert_concurrent_reply_does_not_change_persist_outcome() {
  local note=$1 expected=$2 expected_code=$3 verb=${4:-} save_note=${5:-}
  local dir out rc state corr rec
  dir=$(new_case correlation)
  add_local_mate "$dir" sm1
  state="$dir/home/state"
  corr=ffffffffffffffff
  rec="$state/pending-replies/$corr"
  cat > "$dir/fake/on-doorbell" <<SH
#!/usr/bin/env bash
[ -n "\${FM_PENDING_REPLY_EXISTING_CORR:-}" ] || exit 0
mkdir -p "$state/pending-replies"
cat > "$rec" <<EOF
phase=awaiting_report
task_id=sm1
parent_status=$state/sm1.status
parent_status_scan_signature=
delivered_epoch=1
resolved_epoch=
resolved_via=
EOF
printf 'done [corr=$corr]: %s\n' "$note" >> "$state/sm1.status"
SH
  chmod +x "$dir/fake/on-doorbell"
  if [ -n "$verb" ]; then
    arm_answer "$dir" sm1
  fi

  out=$(FM_TEST_PERSIST_WAIT=0 FM_FAKE_ANSWER_VERB="$verb" FM_FAKE_ANSWER_NOTE="$save_note" \
    run_restart "$dir" sm1); rc=$?

  assert_grep "done [corr=$corr]:" "$state/sm1.status" \
    "the submitted persist request must have elicited the unrelated answer"
  expect_code "$expected_code" "$rc" "the save request's own reply must determine the result"$'\n'"$out"
  assert_contains "$out" "$expected" "the pass must report the save request's actual outcome"
  assert_not_contains "$out" "audit complete" "the unrelated answer must not be reported as the save reply"
  if [ -n "$verb" ]; then
    assert_not_contains "$out" "nudged: sm1" "an actual save reply must settle the gate before timeout"
  fi
  if [ "$expected_code" -eq 0 ]; then
    assert_grep '/exit' "$dir/fake/submitted" "a save receipt must release the restart"
  else
    ! grep -Fxq -e /exit -e /quit "$dir/fake/literal" \
      || fail "a mate without a save receipt received an exit command"
  fi
}

test_concurrent_reply_does_not_change_persist_outcome() {
  local cross_reference="audit complete; save request corr=\$FM_PENDING_REPLY_EXISTING_CORR is blocked"
  assert_concurrent_reply_does_not_change_persist_outcome 'unrelated request answered' \
    'nudged: sm1: it did not confirm within 0s' 3
  assert_concurrent_reply_does_not_change_persist_outcome "$cross_reference" \
    'nudged: sm1: it did not confirm within 0s' 3
  assert_concurrent_reply_does_not_change_persist_outcome "$cross_reference" \
    'restarted: sm1 (claude)' 0 'done' 'Saved all open work.'
  assert_concurrent_reply_does_not_change_persist_outcome "$cross_reference" \
    'stopped: sm1: it answered that its open work is not saved: task store refused the write' \
    3 blocked 'task store refused the write'
  pass "T9 an unrelated reply cannot release or mask the save request's own outcome"
}

# --- T10: one unanswered mate does not hold a confirmed mate behind it -------
test_persist_waits_are_polled_together() {
  local dir out rc exit_line nudge_line
  dir=$(new_case concurrent-waits)
  add_local_mate "$dir" sm1
  add_local_mate "$dir" sm2
  arm_answer "$dir" sm2

  out=$(FM_TEST_PERSIST_WAIT=3 run_restart "$dir" sm1 sm2); rc=$?

  expect_code 3 "$rc" "the unanswered mate should fall back after the confirmed mate restarts"$'\n'"$out"
  exit_line=$(grep -n '^/exit$' "$dir/fake/submitted" | head -1 | cut -d: -f1)
  nudge_line=$(grep -n '^: Firstmate instruction waiting: ' "$dir/fake/submitted" | tail -1 | cut -d: -f1)
  [ -n "$exit_line" ] && [ -n "$nudge_line" ] && [ "$exit_line" -lt "$nudge_line" ] \
    || fail "the first mate's timeout held the confirmed second mate behind it: $out"
  pass "T10 pending persist answers are polled as one fleet"
}

# --- T11: a failed post-stop relaunch is not described as a nudge ------------
test_post_stop_failure_is_reported_unreached() {
  local dir out rc
  dir=$(new_case post-stop)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  printf 'zsh' > "$dir/fake/becomes"

  out=$(run_restart "$dir" sm1); rc=$?

  expect_code 3 "$rc" "a post-stop relaunch failure must remain accounted for"$'\n'"$out"
  assert_contains "$out" "unreached: sm1:" "a stopped mate must be reported as unreached"
  assert_contains "$out" "restart outcome is unknown" "the report must not attribute the failed lifecycle operation"
  assert_not_contains "$out" "nudged: sm1" "a durable enqueue must not masquerade as a running mate's nudge"
  assert_contains "$out" "summary: 0 of 1 restarted, 0 nudged, 1 unreached" \
    "the summary must not claim that a stopped mate remains on older instructions with a message"
  pass "T11 post-stop restart failure is never misreported as a nudge"
}

test_lost_lifecycle_enter_cannot_complete_restart() {
  local phase dir out rc
  for phase in exit launch; do
    dir=$(new_case "lost-$phase-enter")
    add_local_mate "$dir" sm1
    arm_answer "$dir" sm1
    out=$(FM_FAKE_DROP_SUBMIT="$phase" run_restart "$dir" sm1); rc=$?

    expect_code 3 "$rc" "losing the $phase Enter should leave the restart unconfirmed: $out"
    assert_contains "$out" "unreached: sm1:" "losing the $phase Enter should report the mate unreached"
    case "$phase" in
      exit) assert_contains "$out" "the agent did not stop" "a typed /exit must leave the original agent running" ;;
      launch)
        assert_grep 'encode launch-brief' "$dir/fake/literal" "the launch command must have reached the pane"
        [ "$(cat "$dir/fake/command.fmses:fm-sm1")" = zsh ] \
          || fail "a typed launch must leave the pane stopped"
        ;;
    esac
  done
  pass "restart requires submitted exit and replacement commands"
}

# --- T12: relaunch work does not stop polling other persist answers ----------
test_relaunches_do_not_block_persist_polling() {
  local dir out rc
  dir=$(new_case relaunch-polling)
  setup_remote_case "$dir" sm1 overlap-relaunch
  add_local_mate "$dir" sm2
  printf -- '- sm2 - local domain (home: %s; scope: things; projects: p; added 2026-09-03)\n' \
    "$dir/sm2-home" >> "$dir/home/data/secondmates.md"
  export FM_FAKE_ANSWER_STATUS="$dir/home/state/sm1.status"
  arm_answer "$dir" sm2

  out=$(FM_TEST_PERSIST_WAIT=5 run_restart "$dir" sm1 sm2); rc=$?
  unset FM_FAKE_ANSWER_STATUS

  expect_code 0 "$rc" "both confirmed mates should restart independently"$'\n'"$out"
  assert_present "$dir/fake/local-relaunch-during-remote" \
    "the slow first relaunch blocked lifecycle progress for the second mate"
  assert_contains "$out" "summary: 2 of 2 restarted, 0 nudged, 0 unreached" \
    "parallel relaunches were not both accounted for"
  assert_grep 'fm-remote-secondmate-control.sh relaunch sm1 claude default default' "$dir/ssh.log" \
    "an absent remote model and effort pin were not expressed as explicit defaults"
  pass "T12 relaunch waits do not block fleet persistence polling"
}

# --- T13: a worker that cannot publish its result cannot hang the pass -------
test_unpublished_worker_result_is_accounted_for() {
  local dir out rc_file driver i result_dir
  dir=$(new_case worker-result)
  setup_remote_case "$dir" sm1 slow-relaunch
  export FM_FAKE_ANSWER_STATUS="$dir/home/state/sm1.status"
  out="$dir/restart.out"
  rc_file="$dir/restart.rc"

  ( run_restart "$dir" sm1 > "$out" 2>&1; printf '%s\n' "$?" > "$rc_file" ) &
  driver=$!
  result_dir=
  i=0
  while [ "$i" -lt 200 ]; do
    result_dir=$(find "$dir/home/state" -maxdepth 1 -type d -name '.secondmate-restart.*' -print -quit)
    [ -e "$dir/fake/remote-relaunch-start" ] && [ -n "$result_dir" ] && break
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -n "$result_dir" ] || { kill "$driver" 2>/dev/null || true; fail "restart result directory never appeared"; }
  rm -rf -- "$result_dir"
  i=0
  while kill -0 "$driver" 2>/dev/null && [ "$i" -lt 400 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  if kill -0 "$driver" 2>/dev/null; then
    kill "$driver" 2>/dev/null || true
    wait "$driver" 2>/dev/null || true
    fail "a terminated restart worker left the parent hung"
  fi
  wait "$driver" 2>/dev/null || true
  unset FM_FAKE_ANSWER_STATUS

  [ "$(cat "$rc_file")" = 3 ] || fail "an unpublished worker result did not fail as accounted"
  assert_contains "$(cat "$out")" "restart worker exited before publishing an outcome" \
    "the missing worker result was not reported"
  assert_contains "$(cat "$out")" "summary: 0 of 1 restarted, 0 nudged, 1 unreached" \
    "the missing worker result was not included in the summary"
  pass "T13 a dead restart worker cannot hang the parent"
}

# --- T14: result publication after the first probe remains authoritative -----
test_result_published_while_reaping_is_honored() {
  local dir out rc
  dir=$(new_case result-race)
  setup_remote_case "$dir" sm1 slow-relaunch
  export FM_FAKE_ANSWER_STATUS="$dir/home/state/sm1.status"
  cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ -e "$FM_FAKE_DIR/remote-relaunch-start" ] && [ ! -e "$FM_FAKE_DIR/result-race-injected" ]; then
  result=$(find "$FM_HOME/state" -maxdepth 2 -name '0.result' -print -quit)
  if [ -z "$result" ]; then
    result_dir=$(find "$FM_HOME/state" -maxdepth 1 -type d -name '.secondmate-restart.*' -print -quit)
    if [ -n "$result_dir" ]; then
      printf 'restarted: sm1 on remote-mac (claude)\n' > "$result_dir/0.result"
      : > "$FM_FAKE_DIR/result-race-injected"
      printf 'Z\n'
      exit 0
    fi
  fi
fi
exec /bin/ps "$@"
SH
  chmod +x "$dir/fakebin/ps"

  out=$(run_restart "$dir" sm1); rc=$?
  unset FM_FAKE_ANSWER_STATUS

  expect_code 0 "$rc" "a result published while the worker is reaped must remain authoritative"$'\n'"$out"
  assert_contains "$out" "restarted: sm1 on remote-mac (claude)" \
    "the result published during the reap window was replaced with a worker failure"
  assert_not_contains "$out" "exited before publishing" \
    "the parent failed to recheck the worker result after wait"
  pass "T14 a result published during reaping is honored"
}

# --- T15: an already-current mate still restarts, end to end -----------------
# The SSHHIP regression, driven through BOTH real commands rather than either
# one's own idea of the other. The mate's home needs no fast-forward at all, so
# the old instruction-diff classifier left it out of every action set and its
# agent kept running the launch-time wiring it started with. The update pass must
# now name it, and the restart pass must then persist its open records and only
# afterwards replace the agent.
test_already_current_mate_restarts_end_to_end() {
  local dir out restart_line ids rc head_before head_after doorbell_line exit_line
  dir=$(new_case already-current)
  add_repo_backed_mate "$dir" sm1
  arm_answer "$dir" sm1
  head_before=$(git -C "$dir/sm1-home" rev-parse HEAD)

  out=$(run_update_in_case "$dir")

  assert_contains "$out" "secondmate sm1: already current" \
    "the fixture must model a home that needs no advance"
  restart_line=$(printf '%s\n' "$out" | grep '^restart-secondmates:')
  assert_contains "$restart_line" "fm-sm1" \
    "an already-current live second mate must still be named for restart"
  assert_contains "$out" "nudge-secondmates: none" \
    "a mate named for restart must not also be steered"

  ids=${restart_line#restart-secondmates: }
  # shellcheck disable=SC2086
  out=$(run_restart "$dir" $ids); rc=$?

  expect_code 0 "$rc" "the mate named by the update pass did not restart"$'\n'"$out"
  assert_contains "$out" "restarted: sm1" "an already-current mate must actually be replaced"
  assert_contains "$out" "summary: 1 of 1 restarted, 0 nudged, 0 unreached" \
    "the pass must report the reload it performed"
  # Persist strictly before replace, read off the pane transcript.
  doorbell_line=$(grep -n '^: Firstmate instruction waiting: ' "$dir/fake/submitted" | head -1 | cut -d: -f1)
  exit_line=$(grep -n '^/exit$' "$dir/fake/submitted" | head -1 | cut -d: -f1)
  [ -n "$doorbell_line" ] || fail "the persist request never reached the already-current mate"
  [ -n "$exit_line" ] || fail "the already-current mate was never stopped, so it was not restarted"
  [ "$doorbell_line" -lt "$exit_line" ] \
    || fail "the agent was stopped before it was asked to persist (persist line $doorbell_line, exit line $exit_line)"
  # Nothing about the home's git state was touched to buy that restart.
  head_after=$(git -C "$dir/sm1-home" rev-parse HEAD)
  [ "$head_after" = "$head_before" ] || fail "the already-current home's checkout moved"
  [ -z "$(git -C "$dir/sm1-home" status --porcelain)" ] \
    || fail "the restart left the mate's home dirty"
  pass "T15 an already-current live mate is named by the update pass and genuinely restarted"
}

# --- T16: an already-current mate that cannot prove a restart stays honest ----
# Same already-current home, a runtime with no recovery-grade state classifier.
# Unconditional restart must not become an unconditional CLAIM of one: the update
# pass routes it to the re-read steer, and the restart pass reports a nudge with
# the agent still running.
test_already_current_unprovable_mate_stays_on_the_nudge_path() {
  local dir out rc restart_line nudge_line before
  dir=$(new_case already-current-unprovable)
  # zellij can never establish "the old agent stopped and the replacement came up".
  add_repo_backed_mate "$dir" sm1 claude zellij
  arm_answer "$dir" sm1
  before=$(cat "$dir/fake/command")

  out=$(run_update_in_case "$dir")

  assert_contains "$out" "secondmate sm1: already current" \
    "the fixture must model a home that needs no advance"
  restart_line=$(printf '%s\n' "$out" | grep '^restart-secondmates:')
  nudge_line=$(printf '%s\n' "$out" | grep '^nudge-secondmates:')
  assert_not_contains "$restart_line" "sm1" \
    "a mate whose restart cannot be proven must stay out of the restart set"
  assert_contains "$nudge_line" "fm-sm1" \
    "a live mate that cannot be restarted must keep the honest re-read steer"

  out=$(run_restart "$dir" sm1); rc=$?

  expect_code 3 "$rc" "an unprovable restart must not report success"$'\n'"$out"
  assert_contains "$out" "nudged: sm1:" "the fallback must be reported as a nudge"
  assert_not_contains "$out" "restarted: sm1" "an unprovable mate must never be reported as reloaded"
  [ "$(cat "$dir/fake/command")" = "$before" ] \
    || fail "the unprovable mate's agent was stopped anyway"
  ! grep -Fxq -e /exit -e /quit "$dir/fake/literal" \
    || fail "the nudge-only path must not type an exit command"
  pass "T16 an already-current mate with an unprovable runtime keeps the honest nudge path"
}

test_remote_secondmate_control_relaunch_updates_parent_record() {
  local dir out rc meta
  dir=$(new_case direct-control)
  setup_remote_case "$dir" sm2 ok
  meta="$dir/home/state/sm2.meta"

  assert_contains "$(cat "$meta")" "harness=claude" "setup should start with claude harness"
  assert_contains "$(cat "$meta")" "model=default" "setup should start with default model"
  assert_contains "$(cat "$meta")" "effort=default" "setup should start with default effort"

  out=$(PATH="$dir/fakebin:$PATH" FM_SSH_BIN="${FM_TEST_SSH_BIN:-ssh}" \
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-remote-secondmate-control.sh" \
    relaunch sm2 codex gpt-6-astra high 2>&1); rc=$?

  expect_code 0 "$rc" "direct remote relaunch should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched sm2 harness=codex" \
    "direct remote relaunch should output the confirmation line"

  assert_contains "$(cat "$meta")" "harness=codex" \
    "direct remote relaunch must update harness in parent meta record"
  assert_contains "$(cat "$meta")" "model=gpt-6-astra" \
    "direct remote relaunch must update model in parent meta record"
  assert_contains "$(cat "$meta")" "effort=high" \
    "direct remote relaunch must update effort in parent meta record"

  export FM_FAKE_SSH_MODE=fail-relaunch
  out=$(PATH="$dir/fakebin:$PATH" FM_SSH_BIN="${FM_TEST_SSH_BIN:-ssh}" \
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-remote-secondmate-control.sh" \
    relaunch sm2 cursor cursor-grok-4.6-high high 2>&1); rc=$?
  unset FM_FAKE_SSH_MODE

  [ "$rc" -ne 0 ] || fail "failed remote relaunch must exit non-zero"
  assert_contains "$out" "error: remote host-local relaunch failed" \
    "failed remote relaunch must surface the remote diagnostic on the parent side"
  assert_contains "$(cat "$meta")" "harness=codex" \
    "failed remote relaunch must leave harness untouched in parent meta record"
  assert_contains "$(cat "$meta")" "model=gpt-6-astra" \
    "failed remote relaunch must leave model untouched in parent meta record"
  assert_contains "$(cat "$meta")" "effort=high" \
    "failed remote relaunch must leave effort untouched in parent meta record"

  pass "T17 direct remote secondmate control relaunch updates parent record and preserves on failure"
}

# --- T18: only an explicit positive persist answer releases the restart -------
# A mate that answers that it could not write its open records down, or answers
# without the requested save receipt, keeps its agent and its conversation:
# nothing is stopped, no re-read message is sent on top of its answer, and the
# pass reports the stop in its output and exit status.
assert_persist_answer_stops_local() {  # <verb> <note> <expected-fragment> <label> [with-receipt] [header]
  local verb=$1 note=$2 fragment=$3 label=$4 initial=${5:-} header=${6:-} dir out rc
  dir=$(new_case "stop-$verb")
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  if [ "$initial" = with-receipt ]; then
    cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
printf 'done [corr=%s]: Saved all open work.\n' "$FM_PENDING_REPLY_EXISTING_CORR" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
SH
    chmod +x "$dir/fake/on-doorbell"
  fi

  out=$(FM_FAKE_ANSWER_VERB="$verb" FM_FAKE_ANSWER_NOTE="$note" FM_FAKE_ANSWER_HEADER="$header" \
    run_restart "$dir" fm-sm1); rc=$?

  if [ "$initial" = with-receipt ]; then
    assert_contains "$(head -1 "$dir/home/state/sm1.status")" ']: Saved all open work.' \
      "the mate must have sent the receipt before the correction"
  fi
  expect_code 3 "$rc" "$label must not count as a clean restart"$'\n'"$out"
  assert_contains "$out" "stopped: sm1: $fragment" "$label must stop the restart and say why"
  case "$note" in
    *'<corr>'*)
      note=${note#*'<corr>'}
      note=${note#']'}
      ;;
  esac
  assert_contains "$out" "$note" "$label must carry the mate's own words"
  assert_not_contains "$out" "restarted: sm1" "$label must not restart the mate"
  assert_not_contains "$out" "nudged: sm1" "$label must leave the mate untouched, without a re-read message"
  assert_contains "$out" "summary: 0 of 1 restarted, 0 nudged, 0 unreached, 1 stopped" \
    "$label must be counted as stopped"
  ! grep -Eq '^/(exit|quit)$' "$dir/fake/literal" \
    || fail "$label still stopped the agent"
  assert_absent "$dir/home/state/sm1.control-relaunch" \
    "$label still opened a restart transaction"
  [ "$(grep -c '^: Firstmate instruction waiting: ' "$dir/fake/submitted")" -eq 1 ] \
    || fail "$label must leave the mate with only the persist request"$'\n'"$(cat "$dir/fake/submitted")"
}

test_negative_persist_answer_stops_local_restart() {
  assert_persist_answer_stops_local blocked "could not write the open records" \
    "it answered that its open work is not saved" "a blocked answer"
  assert_persist_answer_stops_local failed "task store refused the write" \
    "it answered that its open work is not saved" "a failed answer"
  assert_persist_answer_stops_local needs-decision "which records to keep" \
    "it answered that its open work is not saved" "a needs-decision answer"
  pass "T18 a negative persist answer stops the local restart and reports it"
}

test_unclear_persist_answer_stops_local_restart() {
  assert_persist_answer_stops_local working "looking at it" \
    "its answer did not confirm that its open work is saved" "a working answer"
  assert_persist_answer_stops_local note "will get to it" \
    "its answer did not confirm that its open work is saved" "a note answer"
  assert_persist_answer_stops_local 'done' "saved one record; the other write failed" \
    "its answer did not confirm that its open work is saved" "a partial save"
  assert_persist_answer_stops_local 'done' "Saved all open work. One write failed." \
    "its answer did not confirm that its open work is saved" "a contradicted receipt"
  pass "T19 an unclear persist answer stops the local restart and reports it"
}

test_negative_persist_answer_stops_remote_restart() {
  local dir out rc
  dir=$(new_case remote-stop)
  setup_remote_case "$dir" sm2 ok
  export FM_FAKE_ANSWER_STATUS="$dir/home/state/sm2.status"
  out=$(FM_FAKE_ANSWER_VERB=failed FM_FAKE_ANSWER_NOTE="could not write the open records" \
    run_restart "$dir" fm-sm2); rc=$?
  unset FM_FAKE_ANSWER_STATUS

  expect_code 3 "$rc" "a remote negative answer must not count as a clean restart"$'\n'"$out"
  assert_contains "$out" "stopped: sm2: it answered that its open work is not saved" \
    "a remote negative answer must stop the restart and say why"
  assert_not_contains "$out" "restarted: sm2" "a remote negative answer must not restart the mate"
  ! grep -q '^fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" \
    || fail "a remote negative answer still crossed the hop to relaunch"$'\n'"$(cat "$dir/ssh.log")"
  [ "$(grep -c '^fm-remote-secondmate-control.sh send' "$dir/ssh.log")" -eq 1 ] \
    || fail "a remote negative answer must leave the mate with only the persist request"$'\n'"$(cat "$dir/ssh.log")"
  pass "T20 a negative persist answer stops the remote restart and reports it"
}

# A remote mate's receipt and its blocker arrive in one captured delta. The
# mirror appends them line by line and fetches the blocker's document between
# them, so the gate must not decide on the half-applied delta.
test_remote_blocker_in_same_delta_as_receipt_stops_restart() {
  local dir out rc restart_pid deadline local_exit=0
  dir=$(new_case remote-mirror-race)
  setup_remote_case "$dir" sm2 mirror-race
  add_local_mate "$dir" sm1
  printf -- '- sm1 - local domain (home: %s; scope: things; projects: p; added 2026-09-03)\n' \
    "$dir/sm1-home" >> "$dir/home/data/secondmates.md"
  arm_answer "$dir" sm1
  FM_FAKE_ROOT="$ROOT" FM_TEST_PERSIST_POLL=16 FM_TEST_PERSIST_WAIT=16 \
    run_restart "$dir" sm2 sm1 > "$dir/restart.out" &
  restart_pid=$!
  deadline=$((SECONDS + 15))
  until [ -e "$dir/fake/mirror-fetching" ] || [ "$SECONDS" -ge "$deadline" ]; do /bin/sleep 0.05; done
  assert_present "$dir/fake/mirror-fetching" "the mirror did not fetch the blocker's document"
  assert_grep 'Saved all open work.' "$dir/home/state/sm2.status" "the receipt must already be visible"
  assert_no_grep 'blocked [corr=' "$dir/home/state/sm2.status" "the blocker must still be withheld"
  deadline=$((SECONDS + 12))
  until [ "$SECONDS" -ge "$deadline" ]; do
    if grep -Fxq /exit "$dir/fake/submitted"; then
      local_exit=1
      break
    fi
    /bin/sleep 0.05
  done
  : > "$dir/fake/mirror-release"
  wait "$restart_pid"; rc=$?
  out=$(cat "$dir/restart.out")
  assert_equals 1 "$local_exit" "the confirmed local mate did not exit while the remote mirror was busy"$'\n'"$out"
  assert_equals 0 "$(cat "$dir/fake/mirror-done")" "the held mirror did not finish successfully"
  assert_grep 'blocked [corr=' "$dir/home/state/sm2.status" \
    "the mirror must have applied the captured blocker"$'\n'"$(cat "$dir/fake/mirror.log")"
  expect_code 3 "$rc" "a blocker captured with the receipt must stop the remote restart"$'\n'"$out"
  assert_contains "$out" "stopped: sm2: its answer did not confirm that its open work is saved" \
    "a blocker captured with the receipt must be reported"
  assert_contains "$out" "restarted: sm1" "the confirmed local mate must restart"
  ! grep -q '^fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" \
    || fail "the remote mate was relaunched on a half-mirrored reply"$'\n'"$(cat "$dir/ssh.log")"
  pass "a remote blocker captured with the save receipt stops the restart"
}

test_failed_remote_batch_cannot_release_restart() {
  local dir out rc
  dir=$(new_case remote-mirror-failure)
  setup_remote_case "$dir" sm2 mirror-failure
  FM_HOME="$dir/home" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    "$ROOT/bin/fm-procevent-remote-reply.sh" arm sm2 >/dev/null \
    || fail "could not arm the remote reply source"
  out=$(FM_FAKE_ROOT="$ROOT" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_FAKE_RETIRE_AFTER_INGEST=1 FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm2); rc=$?

  assert_grep 'remote transport was unavailable' "$dir/fake/mirror.log" \
    "the batch must fail while fetching the blocker's document"
  assert_grep 'Saved all open work.' "$dir/home/state/sm2.status" "the failed batch must have exposed its receipt"
  assert_no_grep 'blocked [corr=' "$dir/home/state/sm2.status" "the failed batch must have withheld its blocker"
  assert_grep 'retired: remote-reply-sm2' "$dir/fake/mirror-retire.out" "the reply source must be forcibly retired before the gate runs"
  assert_absent "$dir/home/state/procevent-inbox/remote-reply-sm2.1.result" "forced source retirement did not discard the capture"
  expect_code 3 "$rc" "a receipt in an uncommitted remote batch must not release the restart"$'\n'"$out"
  assert_contains "$out" 'nudged: sm2: it did not confirm within 0s' "the unfinished batch must stay undecided through the deadline"
  assert_no_grep 'fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" \
    "the failed batch sent a relaunch command"

  cat > "$dir/fakebin/tail" <<'SH'
#!/usr/bin/env bash
command -p tail "$@" || exit "$?"
case "${*: -1}" in */fake/mirror-result) exit 1 ;; esac
SH
  chmod +x "$dir/fakebin/tail"
  if PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_FAKE_SSH_MODE=ok FM_SSH_BIN="$FM_TEST_SSH_BIN" \
    "$ROOT/bin/fm-procevent-remote-reply.sh" ingest sm2 "$dir/fake/mirror-result" \
    > "$dir/read-error.out" 2>&1; then
    fail "replay committed after a failed payload read"
  fi
  assert_grep 'cannot read remote reply payload' "$dir/read-error.out" "replay did not report the payload read failure"
  assert_absent "$dir/home/state/remote-replies/sm2.cursor" "a failed payload read advanced the cursor"
  assert_no_grep 'blocked [corr=' "$dir/home/state/sm2.status" "a failed payload read published the blocker"

  printf 'blocked ' >> "$dir/home/state/sm2.status"
  FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" FM_FAKE_SSH_MODE=ok FM_SSH_BIN="$FM_TEST_SSH_BIN" \
    "$ROOT/bin/fm-procevent-remote-reply.sh" ingest sm2 "$dir/fake/mirror-result" \
    > "$dir/retry.out" 2>&1 || fail "the failed batch could not be replayed"$'\n'"$(cat "$dir/retry.out")"
  assert_contains "$(cat "$dir/retry.out")" 'ingested: sm2 appended=1' "replay must apply just the missing blocker"
  grep -Eq '^blocked \[corr=[0-9a-f]{16}\]: one record was never written, see data/remote-secondmates/sm2/data/save-gap\.md$' \
    "$dir/home/state/sm2.status" || fail "replay must publish the blocker as a complete status record"
  pass "an interrupted remote batch cannot authorize restart and can be replayed"
}

test_ambiguous_mirrored_replies_veto_save_receipt() {
  local dir out rc status verb mode
  for verb in blocked failed needs-decision working 'done'; do
    mode="mirror-ambiguous-$verb"
    dir=$(new_case "$mode")
    setup_remote_case "$dir" sm2 "$mode"
    out=$(FM_FAKE_ROOT="$ROOT" FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm2); rc=$?

    status="$dir/home/state/sm2.status"
    assert_equals 0 "$(cat "$dir/fake/mirror-done")" "the $verb batch must commit"
    assert_contains "$(head -1 "$status")" ']: Saved all open work.' \
      "the mirrored receipt must precede the $verb correction"
    assert_grep "$verb [corr=ffffffffffffffff] [corr=" "$status" \
      "the mirrored $verb correction must carry both header keys"
    expect_code 3 "$rc" "an ambiguous mirrored $verb reply must stop restart"$'\n'"$out"
    assert_contains "$out" 'stopped: sm2: its answer did not confirm that its open work is saved: one record was never written' \
      "the ambiguous mirrored $verb reply must be reported as an unclear answer"
    assert_no_grep 'fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" \
      "the ambiguous mirrored $verb reply must prevent relaunch"
  done
  pass "negative and unclear mirrored replies with two header keys veto an earlier save receipt"
}

test_malformed_mirrored_blocker_precedes_receipt() {
  local dir out rc status mode
  for mode in mirror-malformed-first mirror-malformed-source-key mirror-malformed-key \
    mirror-malformed-note-key mirror-malformed-unclosed; do
    dir=$(new_case "$mode")
    setup_remote_case "$dir" sm2 "$mode"
    out=$(FM_FAKE_ROOT="$ROOT" FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm2); rc=$?

    status="$dir/home/state/sm2.status"
    assert_equals 0 "$(cat "$dir/fake/mirror-done")" "the complete reply batch must commit"
    assert_contains "$(head -1 "$status")" 'one record was never written' \
      "the malformed blocker must precede the receipt in the committed stream"
    assert_contains "$(sed -n '2p' "$status")" ']: Saved all open work.' \
      "the later receipt must also be visible to the restart scan"
    expect_code 3 "$rc" "$mode must stop restart despite the later receipt"$'\n'"$out"
    assert_contains "$out" 'stopped: sm2: its answer did not confirm that its open work is saved' \
      "the malformed blocker must produce an inconclusive verdict"
    assert_contains "$out" 'one record was never written' "the stop must report the blocker"
    assert_no_grep 'fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" \
      "the later save receipt must not release the relaunch"
  done
  pass "a malformed mirrored blocker vetoes a later save receipt"
}

test_unclosed_local_blocker_precedes_receipt() {
  local dir out rc status
  dir=$(new_case unclosed-header-before-save)
  add_local_mate "$dir" sm1
  cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
corr=${FM_PENDING_REPLY_EXISTING_CORR:-}
[ -n "$corr" ] || exit 0
printf 'blocked [source=retry [corr=%s]: one record was never written\ndone [corr=%s]: Saved all open work.\n' \
  "$corr" "$corr" >> "$FM_STATE_OVERRIDE/sm1.status"
SH
  chmod +x "$dir/fake/on-doorbell"

  out=$(FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

  status="$dir/home/state/sm1.status"
  assert_contains "$(head -1 "$status")" 'blocked [source=retry [corr=' "the unclosed group must reach the parent"
  assert_contains "$(sed -n '2p' "$status")" ']: Saved all open work.' "the receipt must follow the blocker"
  expect_code 3 "$rc" "the save tag inside the unclosed group must stop the restart"$'\n'"$out"
  assert_contains "$out" 'stopped: sm1: its answer did not confirm that its open work is saved' \
    "the unclosed group must produce an inconclusive verdict"
  assert_contains "$out" 'one record was never written' "the stop must report the blocker"
  assert_no_grep '/exit' "$dir/fake/literal" "the later receipt must not stop the local mate"
  pass "a local blocker with a save tag in an unclosed group vetoes a later receipt"
}

test_remote_replay_discards_torn_replies() {
  local dir mode out rc
  for mode in mirror-torn-save mirror-torn-blocker; do
    dir=$(new_case "$mode")
    setup_remote_case "$dir" sm2 "$mode"
    out=$(FM_FAKE_ROOT="$ROOT" FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm2); rc=$?

    assert_equals 0 "$(cat "$dir/fake/mirror-done")" "the torn reply batch must commit on replay"
    if [ "$mode" = mirror-torn-save ]; then
      expect_code 0 "$rc" "replaying the complete save receipt must release restart"$'\n'"$out"
      assert_contains "$out" 'restarted: sm2' "the torn receipt must not overshadow the complete receipt"
    else
      expect_code 3 "$rc" "the replayed blocker must stop restart"$'\n'"$out"
      assert_contains "$out" 'its answer did not confirm that its open work is saved: one record was never written' \
        "the torn blocker must not obscure the mate's complete reason"
      assert_no_grep 'fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" "the replayed blocker still released restart"
    fi
  done
  pass "remote replay uses the complete save receipt or blocker after a torn append"
}

test_same_size_remote_reply_releases_next_poll() {
  local dir out rc first_reads quiet_reads real_restart="$RESTART"
  if [ "$(uname -s)" != Linux ]; then
    echo '# skipping same-size remote replay (requires the GNU stat fixture)'
    return 0
  fi
  dir=$(new_case remote-same-size-replay)
  setup_remote_case "$dir" sm2 mirror-same-size
  : > "$dir/home/state/sm2.status"
  cat > "$dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
if [ "${*: -1}" = "$FM_STATE_OVERRIDE/sm2.status" ]; then
  snapshot="$FM_FAKE_DIR/status-stat"
  if [ ! -f "$snapshot" ]; then
    command -p stat "$@" > "$snapshot" || exit "$?"
  fi
  cat "$snapshot"
else
  command -p stat "$@"
fi
SH
  cat > "$dir/fake/on-poll-sleep" <<'SH'
#!/usr/bin/env bash
set -eu
status="$FM_STATE_OVERRIDE/sm2.status"
case "$1" in
  7)
    wc -c < "$status" > "$FM_FAKE_DIR/before-size"
    "$FM_FAKE_ROOT/bin/fm-procevent-remote-reply.sh" ingest sm2 "$FM_FAKE_DIR/mirror-result" \
      > "$FM_FAKE_DIR/mirror.log" 2>&1
    cp "$status" "$FM_FAKE_DIR/mirrored-status"
    ;;
  14) : > "$status" ;;
esac
SH
  chmod +x "$dir/fakebin/stat"
  install_poll_clock "$dir"
  install_status_read_observer "$dir"

  out=$(FM_FAKE_ROOT="$ROOT" FM_TEST_PERSIST_WAIT=28 FM_TEST_PERSIST_POLL=7 FM_FAKE_RESTART="$real_restart" \
    RESTART="$dir/fakebin/observe-status" run_restart "$dir" sm2); rc=$?

  assert_present "$dir/fake/status-stat" "the initial poll must have sampled the coarse metadata"
  assert_grep 'ingested: sm2 appended=1' "$dir/fake/mirror.log" "ingest must commit the save receipt"
  grep -Fxq "offset=$(wc -c < "$dir/fake/remote-log")" "$dir/home/state/remote-replies/sm2.cursor" \
    || fail 'ingest must advance the committed cursor over the save receipt'
  cmp -s "$dir/fake/mirror-payload" "$dir/fake/mirrored-status" \
    || fail 'the complete save receipt must replace the unrelated torn line'
  assert_equals "$(cat "$dir/fake/before-size")" "$(wc -c < "$dir/fake/mirrored-status")" \
    'the committed replacement must keep the same byte count'
  expect_code 0 "$rc" "the save receipt must release restart on the next poll"$'\n'"$out"
  assert_contains "$out" 'restarted: sm2' 'the reply available for only one poll must release restart'
  read -r first_reads quiet_reads _ < "$dir/fake/status-reads" || fail 'could not read remote poll counts'
  assert_equals '1 0' "$first_reads $quiet_reads" 'only the first remote poll should read before ingest'
  pass 'an unchanged remote log is skipped and a committed reply releases the next poll'
}

test_save_reason_is_terminal_safe() {
  local dir out rc
  dir=$(new_case display-safe)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  out=$(FM_FAKE_ANSWER_VERB=blocked FM_FAKE_ANSWER_NOTE=$'diagnostic \033[2Krow\rend\177' run_restart "$dir" sm1); rc=$?

  expect_code 3 "$rc" "the terminal-formatted blocker must still stop restart"
  assert_contains "$out" 'stopped: sm1: it answered that its open work is not saved: diagnostic ?[2Krow?end?' \
    "the stop should report printable diagnostic text"
  assert_not_contains "$out" $'\033' "the report must not emit terminal escapes"
  pass "the restart stop reason is safe to print in a terminal"
}

test_negative_or_unclear_reply_vetoes_save_receipt() {
  local verb
  assert_persist_answer_stops_local blocked 'one record was never written' \
    'its answer did not confirm that its open work is saved' 'a blocked correction' with-receipt
  assert_persist_answer_stops_local blocked 'pending-reply-delivery-unknown: one record was unwritten' \
    'its answer did not confirm that its open work is saved: pending-reply-delivery-unknown: one record was unwritten' \
    'a correlated blocker with ledger vocabulary in its note' with-receipt
  assert_persist_answer_stops_local blocked 'one record was never written' \
    'its answer did not confirm that its open work is saved' 'a recovery correction with repeated correlation' \
    with-receipt 'blocked <corr> <corr> [key=save]'
  for verb in blocked failed needs-decision working 'done'; do
    assert_persist_answer_stops_local "$verb" 'one record was never written' \
      'its answer did not confirm that its open work is saved' "a $verb correction with conflicting header keys" \
      with-receipt "$verb corr=ffffffffffffffff <corr> [key=save]"
  done
  assert_persist_answer_stops_local blocked 'one record was never written' \
    'its answer did not confirm that its open work is saved' 'a correction with a bare header correlation' \
    with-receipt 'blocked <corr> [key=save]'
  assert_persist_answer_stops_local blocked 'one record was never written' \
    'its answer did not confirm that its open work is saved' 'a correction with intervening tags' \
    with-receipt 'blocked [key=save] [source=recovery] [<corr>]'
  assert_persist_answer_stops_local blocked 'one record was never written' \
    'its answer did not confirm that its open work is saved' 'a correction with brackets inside a source tag' \
    with-receipt 'blocked [<corr>] [source=retry[2]]'
  assert_persist_answer_stops_local blocked 'one record was never written' \
    'its answer did not confirm that its open work is saved' 'a correction with a colon inside a source tag' \
    with-receipt 'blocked [<corr>] [source=retry:2]'
  assert_persist_answer_stops_local blocked 'the audit found corr=<corr> still has an unwritten record' \
    'its answer did not confirm that its open work is saved' 'a correction carrying the save key only in prose' \
    with-receipt 'blocked [corr=ffffffffffffffff]'
  assert_persist_answer_stops_local blocked 'one record was unwritten for _<corr>_ in the backlog' \
    'its answer did not confirm that its open work is saved' 'a correction with a Markdown-delimited save key' \
    with-receipt blocked
  assert_persist_answer_stops_local blocked '[<corr>] one record could not be written (see corr=ffffffffffffffff)' \
    'its answer did not confirm that its open work is saved' 'a correction with a bracketed note-head correlation' \
    with-receipt blocked
  assert_persist_answer_stops_local blocked '[<corr>]: one record could not be written (see corr=ffffffffffffffff)' \
    'its answer did not confirm that its open work is saved' 'a note-head correlation followed by a colon' \
    with-receipt blocked
  assert_persist_answer_stops_local blocked '<corr> one record could not be written' \
    'its answer did not confirm that its open work is saved' 'a correction with a bare note-head correlation' \
    with-receipt blocked
  assert_persist_answer_stops_local blocked '[key=save] [<corr>] one record was never written (see corr=ffffffffffffffff)' \
    'its answer did not confirm that its open work is saved' 'a bracketed correlation after a note-head key' \
    with-receipt blocked
  assert_persist_answer_stops_local blocked '[key=save] <corr> one record was never written' \
    'its answer did not confirm that its open work is saved' 'a bare correlation after a note-head key' \
    with-receipt blocked
  assert_persist_answer_stops_local note 'I may have missed a record' \
    'its answer did not confirm that its open work is saved' 'an unclear correction' with-receipt
  pass "a negative or unclear correction vetoes an earlier save receipt"
}

test_ideographic_space_correction_vetoes_save_receipt() {
  local utf8_locale space=$'\343\200\200'
  while IFS= read -r utf8_locale; do
    if (export LC_ALL="$utf8_locale"; [[ "$space" == [[:space:]] ]]); then
      LC_ALL="$utf8_locale" assert_persist_answer_stops_local blocked \
        "${space}[<corr>] one record was never written" \
        'it answered that its open work is not saved' 'a correction after an ideographic space' \
        '' blocked
      LC_ALL="$utf8_locale" assert_persist_answer_stops_local blocked \
        'one record was never written' \
        'it answered that its open work is not saved' 'a bare header key surrounded by ideographic spaces' \
        '' "blocked$space<corr>${space}[key=save]"
      pass "ideographic spaces separate correlation keys in the status grammar"
      return 0
    fi
  done < <(locale -a)
  printf 'ok - no locale classifies ideographic space as whitespace # SKIP\n'
}

test_non_utf8_correction_vetoes_save_receipt() {
  local utf8_locale
  utf8_locale=$(locale -a | awk 'tolower($0) ~ /utf-?8$/ { print; exit }')
  LC_ALL="${utf8_locale:-C}" assert_persist_answer_stops_local blocked \
    $'one record was never written: caf\351' \
    'its answer did not confirm that its open work is saved' 'a non-UTF-8 correction' with-receipt
  pass "a non-UTF-8 correction vetoes an earlier save receipt"
}

test_incomplete_save_evidence_stops_restart() {
  local mode dir out rc expected
  for mode in unterminated torn-unrelated-after-save scan-error; do
    dir=$(new_case "$mode")
    add_local_mate "$dir" sm1
    cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
corr=${FM_PENDING_REPLY_EXISTING_CORR:-}
[ -n "$corr" ] || exit 0
status="${FM_FAKE_DIR%/fake}/home/state/sm1.status"
printf 'done [corr=%s]: Saved all open work.' "$corr" >> "$status"
case "$FM_FAKE_SAVE_MODE" in
  torn-unrelated-after-save)
    printf '\ndone [corr=ffffffffffffffff]: Audit complete. Correction for save request corr=%s: one record was unwritten.' \
      "$corr" >> "$status"
    ;;
  scan-error) printf '\nblocked [corr=%s]: one record was never written\n' "$corr" >> "$status" ;;
esac
SH
    chmod +x "$dir/fake/on-doorbell"

    if [ "$mode" = scan-error ]; then
      cat > "$dir/fakebin/grep" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${3:-}" in
  -aE:*corr=*)
    head -1 "${FM_FAKE_DIR%/fake}/home/state/sm1.status"
    exit 2
    ;;
esac
command -p grep "$@"
SH
      chmod +x "$dir/fakebin/grep"
      expected='the parent status scan failed'
    else
      expected='unterminated status line'
    fi

    out=$(FM_FAKE_SAVE_MODE="$mode" FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

    if [ "$mode" = scan-error ]; then
      assert_grep 'one record was never written' "$dir/home/state/sm1.status" \
        "the status file must contain the correction hidden by the scan error"
    else
      [ "$(tail -c 1 "$dir/home/state/sm1.status")" = . ] \
        || fail "the partial status fixture must end before a newline"
      if [ "$mode" = torn-unrelated-after-save ]; then
        assert_contains "$(head -1 "$dir/home/state/sm1.status")" ']: Saved all open work.' \
          "the fragment must follow a complete save receipt"
        assert_contains "$out" 'one record was unwritten' "the stop must report the truncated correction"
      fi
    fi
    expect_code 3 "$rc" "$mode save evidence must not release the restart"$'\n'"$out"
    if [ "$mode" = scan-error ]; then
      assert_contains "$out" 'stopped: sm1: Firstmate could not read the evidence of whether its open work is saved' \
        "a failed status scan must be reported as unreadable evidence, not as the mate's answer"
      assert_not_contains "$out" 'its answer did not confirm' \
        "a failed status scan must not claim an answer was observed"
    else
      assert_contains "$out" 'stopped: sm1: its answer did not confirm that its open work is saved' \
        "$mode save evidence must be reported as unclear"
    fi
    assert_contains "$out" "$expected" "the pass must report why $mode save evidence was inconclusive"
    ! grep -Eq '^/(exit|quit)$' "$dir/fake/literal" \
      || fail "$mode save evidence sent an exit command"
  done
  pass "a partial line or failed status scan cannot release the restart"
}

test_unrelated_headers_do_not_veto_save_receipt() {
  local dir out rc
  dir=$(new_case tag-first)
  add_local_mate "$dir" sm1
  arm_answer "$dir" sm1
  cat > "$dir/fakebin/openssl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' abcdef0123456789
SH
  chmod +x "$dir/fakebin/openssl"
  cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
corr=${FM_PENDING_REPLY_EXISTING_CORR:-}
[ -n "$corr" ] || exit 0
printf '[key=save] blocked corr=%s: still writing\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked [corr=ffffffffffffffff]: [corr=%s] another request is blocked\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked [corr=ffffffffffffffff] [source=retry[corr=%s]]: another request is blocked\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked: the audit is blocked; the save request is corr=%s\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked corr=ffffffffffffffff: [key=audit] corr=%s is a separate request\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked [key=audit]: [key=save] [corr=%s] is a separate request\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked [source=retry [corr=ffffffffffffffff]: audit stalled while save [corr=%s] runs separately\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'done [corr=ffffffffffffffff]: Audit complete. Save request corr=%s was mentioned.\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'done [corr=%s]: Saved all open work.\n' "$corr" "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'done [corr=ffffffffffffffff]: Audit complete.\n' \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked [corr=%s]: a different correlation\n' "$(printf '%s' "$corr" | tr 'a-f' 'A-F')" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
printf 'blocked: a different correlation in prose (_corr=%s0_)\n' "$corr" \
  >> "$(cat "$FM_FAKE_DIR/answer-status")"
SH
  chmod +x "$dir/fake/on-doorbell"

  out=$(run_restart "$dir" sm1); rc=$?

  assert_grep '[key=save] blocked corr=' "$dir/home/state/sm1.status" \
    "the tag-first status must be present on the parent channel"
  assert_grep 'blocked [corr=ABCDEF0123456789]' "$dir/home/state/sm1.status" \
    "the case-changed reply must be present on the parent channel"
  assert_grep 'blocked [corr=ffffffffffffffff]: [corr=abcdef0123456789]' "$dir/home/state/sm1.status" \
    "the reply with conflicting header and note correlations must be present on the parent channel"
  assert_grep 'blocked [corr=ffffffffffffffff] [source=retry[corr=abcdef0123456789]]' \
    "$dir/home/state/sm1.status" "the reply with a nested correlation must reach the parent channel"
  assert_grep 'blocked: the audit is blocked; the save request is corr=abcdef0123456789' \
    "$dir/home/state/sm1.status" "the reply with a prose mention must reach the parent channel"
  assert_grep 'blocked corr=ffffffffffffffff: [key=audit] corr=abcdef0123456789' \
    "$dir/home/state/sm1.status" "the reply with conflicting bare keys must reach the parent channel"
  assert_grep 'audit stalled while save [corr=abcdef0123456789] runs separately' \
    "$dir/home/state/sm1.status" "an unclosed audit header must leave the save mention in the note"
  assert_grep '_corr=abcdef01234567890_' "$dir/home/state/sm1.status" \
    "the reply with a longer Markdown-delimited key must reach the parent channel"
  assert_grep 'Audit complete. Save request corr=abcdef0123456789 was mentioned.' "$dir/home/state/sm1.status" \
    "the unrelated success must mention the exact save key"
  expect_code 0 "$rc" "earlier unrelated lines and later different correlations must allow the restart"$'\n'"$out"
  assert_contains "$out" 'restarted: sm1' "the pass must report the restart"
  assert_grep '/exit' "$dir/fake/submitted" "the mate must receive the exit command"
  pass "earlier unrelated lines and later different correlations leave the save receipt valid"
}

test_operator_close_does_not_count_as_a_save_reply() {
  local dir out rc
  dir=$(new_case operator-close)
  add_local_mate "$dir" sm1
  cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
corr=${FM_PENDING_REPLY_EXISTING_CORR:-}
[ -n "$corr" ] || exit 0
printf 'resolved [key=pending-reply-%s]: pending-reply-resolved: task=sm1 pending-reply-id=%s via=operator-resolve-key\n' \
  "$corr" "$corr" >> "${FM_FAKE_DIR%/fake}/home/state/sm1.status"
SH
  chmod +x "$dir/fake/on-doorbell"

  out=$(FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

  assert_grep 'via=operator-resolve-key' "$dir/home/state/sm1.status" \
    "the operator close must be present on the parent channel"
  expect_code 3 "$rc" "an operator close does not confirm a save"$'\n'"$out"
  assert_contains "$out" 'nudged: sm1: it did not confirm within 0s' \
    "an operator close without a mate reply follows the timeout path"
  assert_not_contains "$out" 'stopped: sm1' "an operator close is not a mate reply"
  ! grep -Eq '^/(exit|quit)$' "$dir/fake/literal" \
    || fail "an operator close released the restart"
  pass "an operator closure leaves the save request unanswered at the restart gate"
}

test_parent_bookkeeping_does_not_veto_save_receipt() {
  local dir out rc status
  dir=$(new_case save-with-parent-bookkeeping)
  add_local_mate "$dir" sm1
  status="$dir/home/state/sm1.status"
  printf 'needs-decision [key=audit]: can the audit proceed?\n' > "$status"
  cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
set -eu
corr=${FM_PENDING_REPLY_EXISTING_CORR:-}
[ -n "$corr" ] || exit 0
unset FM_PENDING_REPLY_EXISTING_CORR
status="$FM_STATE_OVERRIDE/sm1.status"
printf 'done [corr=%s]: Saved all open work.\n' "$corr" >> "$status"
"$FM_FAKE_ROOT/bin/fm-send.sh" sm1 --resolve-key audit "Proceed after save request corr=$corr." \
  > "$FM_FAKE_DIR/audit-send.log" 2>&1
printf 'blocked [key=pending-reply-ffffffffffffffff]: pending-reply-delivery-unknown: task=sm1 pending-reply-id=ffffffffffffffff request=Check save request corr=%s\n' \
  "$corr" >> "$status"
SH
  chmod +x "$dir/fake/on-doorbell"

  out=$(FM_FAKE_ROOT="$ROOT" run_restart "$dir" sm1); rc=$?

  assert_contains "$(sed -n '2p' "$status")" ']: Saved all open work.' "the mate must have saved first"
  assert_contains "$(sed -n '3p' "$status")" 'resolved [key=audit]: answered: Proceed after save request corr=' \
    "fm-send must append the audit answer after the save receipt"
  assert_contains "$(sed -n '4p' "$status")" 'request=Check save request corr=' \
    "the parent escalation must also be present after the receipt"
  expect_code 0 "$rc" "parent bookkeeping must not veto the save receipt"$'\n'"$out"
  assert_contains "$out" 'restarted: sm1' "the confirmed save must release the restart"
  pass "parent answers and escalation notices cannot veto a mate's save receipt"
}

test_repeated_mirrored_correction_vetoes_receipt() {
  local dir out rc status
  dir=$(new_case remote-repeated-correction)
  setup_remote_case "$dir" sm2 mirror-repeated-correction
  status="$dir/home/state/sm2.status"
  out=$(FM_FAKE_ROOT="$ROOT" FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm2); rc=$?

  assert_equals 0 "$(cat "$dir/fake/mirror-done")" "the mirror must commit the batch"
  assert_equals "$(sed -n '1p' "$status")" "$(sed -n '3p' "$status")" \
    "both occurrences of the correction must surround the receipt"
  assert_grep 'has an unwritten record' "$status" "the correction must be mirrored"
  assert_contains "$(sed -n '2p' "$status")" ']: Saved all open work.' "the receipt must remain between the corrections"
  expect_code 3 "$rc" "the correction after the receipt must stop the restart"$'\n'"$out"
  assert_contains "$out" 'has an unwritten record' "the final correction must explain the stop"
  assert_no_grep 'fm-remote-secondmate-control.sh relaunch' "$dir/ssh.log" "the remote mate still relaunched"

  cp "$status" "$dir/status-before-replay"
  rm -f "$dir/home/state/remote-replies/sm2.cursor"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    "$ROOT/bin/fm-procevent-remote-reply.sh" ingest sm2 "$dir/fake/mirror-result" \
    || fail "the same range must remain replayable after losing the cursor"
  cmp -s "$dir/status-before-replay" "$status" || fail "replaying the range duplicated its source occurrences"
  pass "distinct mirrored occurrences retain their restart order across replay"
}

test_escalation_preserves_torn_save_blocker() {
  local mode dir out rc status correction escalation expected
  for mode in header-after note-head-before colonless-before unrelated-done-after; do
    dir=$(new_case "save-blocker-$mode")
    add_local_mate "$dir" sm1
    status="$dir/home/state/sm1.status"
    cat > "$dir/fake/on-doorbell" <<'SH'
#!/usr/bin/env bash
set -eu
corr=${FM_PENDING_REPLY_EXISTING_CORR:-}
[ -n "$corr" ] || exit 0
. "$FM_FAKE_ROOT/bin/fm-pending-reply-lib.sh"
status="$FM_STATE_OVERRIDE/sm1.status"
audit=$(fm_pending_reply_create "$FM_HOME" "$FM_STATE_OVERRIDE" sm1 "Check the audit")
fm_pending_reply_mark_delivery_unknown "$FM_STATE_OVERRIDE" "$audit"
receipt="done [corr=$corr]: Saved all open work."
case "$FM_FAKE_SAVE_MODE" in
  header-after) printf '%s\nblocked [corr=%s]: one record was never written' "$receipt" "$corr" >> "$status" ;;
  note-head-before) printf 'blocked: [corr=%s]' "$corr" >> "$status" ;;
  colonless-before) printf 'blocked [corr=%s]' "$corr" >> "$status" ;;
  unrelated-done-after)
    printf '%s\ndone [corr=ffffffffffffffff]: Audit complete. Save correction corr=%s says one record was never written' \
      "$receipt" "$corr" >> "$status"
    ;;
esac
fm_pending_reply_maybe_escalate "$FM_STATE_OVERRIDE" "$audit"
case "$FM_FAKE_SAVE_MODE" in
  *-before) printf '%s\n' "$receipt" >> "$status" ;;
esac
SH
    chmod +x "$dir/fake/on-doorbell"

    out=$(FM_FAKE_ROOT="$ROOT" FM_FAKE_SAVE_MODE="$mode" FM_TEST_PERSIST_WAIT=0 run_restart "$dir" sm1); rc=$?

    if [[ "$mode" == *-before ]]; then
      correction=$(sed -n '1p' "$status")
      escalation=$(sed -n '2p' "$status")
      case "$mode:$correction" in
        'note-head-before:blocked: [corr='*']') expected='it answered that its open work is not saved' ;;
        'colonless-before:blocked [corr='*']') expected='its answer did not confirm that its open work is saved' ;;
        *) fail "the append must preserve the empty blocker for $mode" ;;
      esac
      assert_contains "$(sed -n '3p' "$status")" ']: Saved all open work.' \
        "the mate must send a later save receipt"
    else
      correction=$(sed -n '2p' "$status")
      escalation=$(sed -n '3p' "$status")
      assert_contains "$correction" 'one record was never written' "the append must preserve the save correction"
      assert_contains "$out" 'one record was never written' "the restart must report the save correction"
      expected='its answer did not confirm that its open work is saved'
    fi
    assert_not_contains "$correction" 'pending-reply-delivery-unknown' "the escalation must be a separate record"
    assert_contains "$escalation" 'pending-reply-delivery-unknown:' \
      "the unrelated escalation must be written after the blocker"
    expect_code 3 "$rc" "$mode must stop the restart after another append"$'\n'"$out"
    assert_contains "$out" "$expected" "the restart must report the save verdict"
    ! grep -Eq '^/(exit|quit)$' "$dir/fake/literal" || fail "the mate received an exit command"
  done
  pass "an unrelated escalation preserves the blocker and the restart stops"
}

test_usage_includes_all_exit_statuses
test_persist_gates_and_asks_only_for_open_records
test_persist_precedes_restart
test_arrived_answer_precedes_deadline_check
test_answer_between_resolution_and_timeout_wins
test_silent_unchanged_log_is_not_rescanned
test_unprovable_runtime_falls_back
test_unknown_mate_is_accounted_for
test_refused_restart_falls_back_without_claiming_a_reload
test_local_restart_uses_the_home_pin_and_reports_what_ran
test_native_ultra_restart_keeps_local_and_remote_profiles
test_remote_mate_restarts_over_the_transport_hop
test_remote_exit_dialog_refusal_takes_priority_over_warning
test_remote_exit_timeout_keeps_first_diagnostic
test_unreachable_host_is_reported_unknown
test_slow_exit_dialog_observation_does_not_block_restart
test_slow_local_exit_dialog_observation_does_not_block_restart
test_concurrent_reply_does_not_change_persist_outcome
test_persist_waits_are_polled_together
test_post_stop_failure_is_reported_unreached
test_lost_lifecycle_enter_cannot_complete_restart
test_relaunches_do_not_block_persist_polling
test_unpublished_worker_result_is_accounted_for
test_result_published_while_reaping_is_honored
test_already_current_mate_restarts_end_to_end
test_already_current_unprovable_mate_stays_on_the_nudge_path
test_remote_secondmate_control_relaunch_updates_parent_record
test_negative_persist_answer_stops_local_restart
test_unclear_persist_answer_stops_local_restart
test_negative_persist_answer_stops_remote_restart
test_remote_blocker_in_same_delta_as_receipt_stops_restart
test_ambiguous_mirrored_replies_veto_save_receipt
test_malformed_mirrored_blocker_precedes_receipt
test_unclosed_local_blocker_precedes_receipt
test_failed_remote_batch_cannot_release_restart
test_remote_replay_discards_torn_replies
test_same_size_remote_reply_releases_next_poll
test_save_reason_is_terminal_safe
test_negative_or_unclear_reply_vetoes_save_receipt
test_non_utf8_correction_vetoes_save_receipt
test_ideographic_space_correction_vetoes_save_receipt
test_incomplete_save_evidence_stops_restart
test_unrelated_headers_do_not_veto_save_receipt
test_operator_close_does_not_count_as_a_save_reply
test_parent_bookkeeping_does_not_veto_save_receipt
test_repeated_mirrored_correction_vetoes_receipt
test_escalation_preserves_torn_save_blocker

echo "# all fm-secondmate-restart tests passed"
