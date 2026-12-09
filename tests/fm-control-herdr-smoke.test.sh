#!/usr/bin/env bash
# tests/fm-control-herdr-smoke.test.sh - real-herdr smoke test for the agent
# lifecycle control plane (bin/fm-control.sh).
#
# tmux is the control plane's reference backend and is covered hermetically in
# tests/fm-control.test.sh. herdr is the OTHER backend whose recovery-grade
# agent-state classifier the control plane is allowed to trust, so its
# behavior is pinned here against the REAL binary rather than a stub: whether
# an agent is running, and therefore whether a lifecycle verb may act at all,
# comes from herdr's own agent registry.
#
# No real harness is launched. herdr's `pane report-agent` is the same registry
# the adapter reads, and an executable named like a harness supplies the process
# identity the adapter proves through `pane process-info`, so registering an
# agent over a real agent-named process, over a plain shell, and not at all
# exercises exactly the classification the control plane gates on - including
# a registration over a shell-only pane (issue #4115).
#
# Always runs on a private, named, throwaway lab session, never the default
# one (tests/herdr-test-safety.sh; the 2026-07-02 incident). Skips cleanly
# when herdr or jq is missing.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
# shellcheck source=tests/sleeping-process-helpers.sh
. "$ROOT/tests/sleeping-process-helpers.sh"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ] && [ -n "${PANE_ID:-}" ]; then
    printf '# evidence: failed real Herdr pane\n' >&2
    fm_backend_herdr_capture "$SESSION:$PANE_ID" 60 >&2 || true
    herdr pane process-info --pane "$PANE_ID" --session "$SESSION" >&2 || true
  fi
  cleanup_all
  exit 1
}
pass() { printf 'ok - %s\n' "$1"; }

relaunch_evidence() {
  [ "${FM_TEST_EVIDENCE:-0}" = 1 ] || return 0
  printf '# evidence begin: real Herdr %s\n' "$1"
  printf '$ bin/fm-spawn.sh hsmoke --relaunch --harness codex\n%s\n' "$OUT"
  printf 'pane cwd=%s\n' "$(fm_backend_herdr_current_path "$SESSION:$PANE_ID")"
  printf 'saved task metadata:\n'
  cat "$HOME_DIR/state/hsmoke.meta"
  printf 'actual pane output:\n'
  fm_backend_herdr_capture "$SESSION:$PANE_ID" 30
  printf '\n# evidence end\n'
}

command -v herdr >/dev/null 2>&1 || { echo "skip: herdr not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }

# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane

HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
SESSION=$("$HERDR_LAB_HELPER" name control-smoke)
HERDR_ORIGINAL_PATH=$PATH
export HERDR_LAB_HELPER HERDR_ORIGINAL_PATH HERDR_LAB_SESSION="$SESSION" HERDR_SESSION="$SESSION"
SCRATCH=
CLEANED_UP=0
cleanup_all() {
  local status=0
  [ "$CLEANED_UP" -eq 0 ] || return 0
  CLEANED_UP=1
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$SESSION" || status=$?
  [ -n "$SCRATCH" ] && rm -rf "$SCRATCH"
  fm_test_cleanup
  return "$status"
}
trap cleanup_all EXIT

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/fm-control-herdr.XXXXXX") || fail "could not create scratch directory"
SCRATCH=$(cd "$SCRATCH" && pwd)
HOME_DIR="$SCRATCH/home"
FAKEBIN="$SCRATCH/fakebin"
PANE_BIN="$SCRATCH/pane-bin"
mkdir -p "$FAKEBIN" "$PANE_BIN" || fail "could not create fixture directories"
cat > "$PANE_BIN/fm-smoke-shell" <<'SH' || fail "could not write the lab pane shell"
#!/bin/sh
unset ENV PROMPT_COMMAND PS0 PS1 PS2 PS4
HISTFILE= exec /bin/bash --norc "$@"
SH
{
  printf '#!/usr/bin/env bash\nscratch=%q\nherdr_cli=%q\n' "$SCRATCH" "$FAKEBIN/herdr"
  cat <<'SH'
: > "$scratch/codex-launched"
if [ -f "$scratch/codex-stay-alive" ] && [ -n "${HERDR_PANE_ID:-}" ] && [ -n "${HERDR_SESSION:-}" ]; then
  "$herdr_cli" pane report-agent "$HERDR_PANE_ID" --source codex --agent codex --state busy --session "$HERDR_SESSION" >/dev/null 2>&1 || true
  sleep 600 &
  child=$!
  trap 'kill "$child" 2>/dev/null || true; exit 0' TERM INT HUP
  wait "$child"
fi
SH
} > "$PANE_BIN/codex" || fail "could not write the Codex stand-in"
chmod +x "$PANE_BIN/fm-smoke-shell" "$PANE_BIN/codex" || fail "could not enable the pane fixtures"
cat > "$SCRATCH/herdr.toml" <<'TOML' || fail "could not write the lab config"
[terminal]
default_shell = "fm-smoke-shell"
shell_mode = "non_login"
TOML

provision_lab() {
  env -u BASH_ENV PATH="$PANE_BIN:$HERDR_ORIGINAL_PATH" HERDR_CONFIG_PATH="$SCRATCH/herdr.toml" \
    "$HERDR_LAB_HELPER" provision "$SESSION"
}

wait_for_codex_launch() {
  local attempt
  for ((attempt = 0; attempt < 20; attempt++)); do
    [ ! -e "$SCRATCH/codex-launched" ] || return 0
    sleep 0.1
  done
  [ -e "$SCRATCH/codex-launched" ]
}

fm_test_track_task_tmps "$FAKEBIN"
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
args=("$@")
last=$(("${#args[@]}" - 1))
if [ "$last" -ge 2 ] && [ "${args[$((last - 1))]}" = --session ]; then
  [ "${args[$last]}" = "$HERDR_LAB_SESSION" ] || exit 91
  unset 'args[last]' 'args[last-1]'
fi
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
SH
chmod +x "$FAKEBIN/herdr"
export PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data/hsmoke"
cat > "$HOME_DIR/data/hsmoke/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise Herdr lifecycle control safely.

## Firstmate spec
Keep the isolated endpoint and worktree intact.
EOF

# A real git worktree so the control plane's checkpoint has a real local copy.
PROJ="$SCRATCH/proj"
WT="$SCRATCH/wt"
mkdir -p "$PROJ"
git -C "$PROJ" init -q
printf '# proj\n' > "$PROJ/README.md"
git -C "$PROJ" add README.md
git -C "$PROJ" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
git -C "$PROJ" worktree add --quiet -b hsmoke "$WT"
PROJ_REAL=$(cd "$PROJ" && pwd -P)
WT_REAL=$(cd "$WT" && pwd -P)

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source herdr || fail "fm_backend_source herdr failed"
provision_lab || fail "could not provision isolated Herdr lab session"
env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" stop "$SESSION" >/dev/null \
  || fail "could not stop isolated session for absence check"
[ "$(fm_backend_herdr_server_running_state "$SESSION")" = stopped ] \
  || fail "a stopped lab session must report .server.running=false"
[ "$(fm_backend_agent_state herdr "$SESSION:w1:p2")" = missing ] \
  || fail "a stopped lab session should make the endpoint recoverable"
provision_lab || fail "could not restart isolated session"

CONTAINER_RAW=$(fm_backend_herdr_container_ensure "$WT") || fail "container_ensure failed"
CONTAINER=${CONTAINER_RAW%%$'\t'*}
SEEDED_TAB_ID=${CONTAINER_RAW#*$'\t'}
WORKSPACE_ID=${CONTAINER#*:}
TASK_IDS=$(fm_backend_herdr_create_task "$CONTAINER" "fm-hsmoke" "$WT" "$SEEDED_TAB_ID" bound) \
  || fail "create_task failed"
read -r TAB_ID PANE_ID TERMINAL_ID <<EOF
$TASK_IDS
EOF
[ -n "$TAB_ID" ] && [ -n "$PANE_ID" ] || fail "create_task did not return tab/pane ids"

{
  echo "window=$SESSION:$PANE_ID"
  echo "endpoint_task_id=hsmoke"
  echo "worktree=$WT"
  echo "project=$PROJ"
  echo "harness=claude"
  echo "kind=ship"
  echo "mode=no-mistakes"
  echo "yolo=off"
  echo "model=default"
  echo "effort=default"
  echo "backend=herdr"
  echo "herdr_session=$SESSION"
  echo "herdr_workspace_id=$WORKSPACE_ID"
  echo "herdr_tab_id=$TAB_ID"
  echo "herdr_pane_id=$PANE_ID"
  echo "herdr_terminal_id=$TERMINAL_ID"
} > "$HOME_DIR/state/hsmoke.meta"

run_control() {
  env FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.2 FM_CONTROL_EXIT_WAIT=2 \
    "$ROOT/bin/fm-control.sh" "$@" 2>&1
}

# --- no registered agent: the endpoint exists but hosts no agent ------------

OUT=$(run_control hsmoke exit) || fail "exit against an agent-free herdr pane should be idempotent success: $OUT"
case "$OUT" in
  "already-stopped hsmoke"*) : ;;
  *) fail "an agent-free herdr pane should report already-stopped, got: $OUT" ;;
esac
pass "real herdr: exit on a pane with no registered agent is idempotent success"

# --- the recovery-grade read, against the real binary ------------------------
#
# The classification that decides whether a task can be recovered at all is read
# out of what herdr actually answers, so a stub can only confirm the assumption
# already written into the stub. Its logic is pinned portably in
# tests/fm-backend-herdr.test.sh; this is the check that notices when the real
# client stops answering the way that logic expects, and it names the version so
# a release change is attributed rather than mysterious.
HERDR_VERSION=$(herdr status --json | jq -er '.client.version') || fail "could not read the lab client version"
version_fail() {  # <message>
  fail "$1 [herdr $HERDR_VERSION]"
}

STATE=$(fm_backend_agent_state herdr "$SESSION:$PANE_ID")
[ "$STATE" = dead ] \
  || version_fail "a real, present, agent-free pane reads '$STATE' rather than 'dead'; every relaunch would be refused"

# `status --json` is the second signal, and the only one that answers for a
# session whose operational calls cannot be reached at all. A release that drops
# or renames `.server.running` would silently make every gone endpoint
# unrecoverable again, so it is asserted by name on both a live and an absent
# session, including the stopped lab tested before the task was created.
[ "$(fm_backend_herdr_server_running_state "$SESSION")" = running ] \
  || version_fail "this run's own live lab session does not report .server.running=true through status --json"
# And the safety direction: an uninterpretable read must never license recovery.
[ "$(fm_backend_agent_state herdr "no-separator-here")" = unreadable ] \
  || version_fail "a malformed endpoint target does not stay unreadable"
pass "real herdr $HERDR_VERSION: a gone session reads recoverable while a live pane and a malformed target do not"

printf -v PROJ_Q '%q' "$PROJ"
fm_backend_herdr_send_text_line "$SESSION:$PANE_ID" "cd -- $PROJ_Q" \
  || fail "could not move the agent-free pane out of its recorded worktree"
for _ in $(seq 1 20); do
  [ "$(fm_backend_herdr_current_path "$SESSION:$PANE_ID" 2>/dev/null || true)" != "$PROJ_REAL" ] || break
  sleep 0.1
done
[ "$(fm_backend_herdr_current_path "$SESSION:$PANE_ID" 2>/dev/null || true)" = "$PROJ_REAL" ] \
  || fail "the real Herdr pane did not drift out of its recorded worktree"

OUT=$(env PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" FM_SPAWN_NO_GUARD=1 \
  "$ROOT/bin/fm-spawn.sh" hsmoke --relaunch --harness codex) \
  || fail "a drifted, agent-free Herdr pane should be re-homed and relaunched: $OUT"
wait_for_codex_launch || fail "the replacement harness was not launched"
[ "$(fm_backend_herdr_current_path "$SESSION:$PANE_ID" 2>/dev/null || true)" = "$WT_REAL" ] \
  || fail "the relaunched Herdr shell did not end up in its recorded worktree"
[ "$(sed -n 's/^window=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)" = "$SESSION:$PANE_ID" ] \
  || fail "the Herdr relaunch replaced its endpoint instead of reusing it"
herdr pane get "$PANE_ID" --session "$SESSION" >/dev/null 2>&1 \
  || fail "the Herdr relaunch removed the endpoint it was required to reuse"
relaunch_evidence 'exited-shell recovery'
awk -F= '$1 == "harness" {$0="harness=claude"} {print}' "$HOME_DIR/state/hsmoke.meta" \
  > "$HOME_DIR/state/hsmoke.meta.tmp"
mv "$HOME_DIR/state/hsmoke.meta.tmp" "$HOME_DIR/state/hsmoke.meta"
pass "real herdr: a drifted agent-free shell returns to its worktree and reuses the same endpoint"

if OUT=$(run_control hsmoke interrupt 2>&1); then
  fail "interrupt should refuse when herdr reports no agent on the pane: $OUT"
fi
case "$OUT" in
  *"nothing to interrupt"*) : ;;
  *) fail "the interrupt refusal should say there is no agent, got: $OUT" ;;
esac
pass "real herdr: interrupt refuses when herdr's own agent registry reports no agent"

# --- a registered agent WITH a live process: classification flips ------------
#
# A registration alone no longer proves an agent (issue #4115): the adapter
# verifies the pane's processes through the real `pane process-info` view. So
# the registered agent is backed by a real foreground executable named `claude`.
AGENT_BIN="$SCRATCH/agentbin"
mkdir -p "$AGENT_BIN"
fm_test_make_sleeping_process "$AGENT_BIN/claude" || fail "could not build the Claude stand-in"
CLAUDE_FRAME_FORMAT='\033[2J\033[H────────────────────────\n❯\302\240\n────────────────────────\n'
printf -v AGENT_COMMAND "printf '%s'; %q 900" "$CLAUDE_FRAME_FORMAT" "$AGENT_BIN/claude"

wait_process_state() {  # <expected> <tries>
  local expected=$1 tries=$2 i=0
  while [ "$i" -lt "$tries" ]; do
    [ "$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE_ID")" != "$expected" ] || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

agent_process_pid() {
  local pid
  # Some Herdr versions report the foreground name and PID without argv.
  pid=$(herdr pane process-info --pane "$PANE_ID" --session "$SESSION" 2>/dev/null \
    | jq -r '.result.process_info.foreground_processes[] | select(.name == "claude") | .pid')
  [ -n "$pid" ] && [[ "$(ps -ww -p "$pid" -o args=)" == *'/claude 900' ]] || return 1
  printf '%s\n' "$pid"
}

start_agent_process() {
  fm_backend_herdr_send_text_line "$SESSION:$PANE_ID" "$AGENT_COMMAND" \
    || fail "could not start the agent-named foreground process in the task pane"
  wait_process_state agent 50 \
    || version_fail "a real agent-named foreground process reads '$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE_ID")' rather than 'agent' through pane process-info"
  AGENT_PID=$(agent_process_pid) \
    || fail "pane process-info did not identify the live Claude stand-in by PID and arguments"
}

# Exercise the crew shape with a nested foreground shell. Herdr can clean up
# registrations at the pane's own prompt, so keep that top-level shell waiting
# on the nested shell throughout the live and stale registration cases.
fm_backend_herdr_send_text_line "$SESSION:$PANE_ID" "/bin/bash --noprofile --norc -i" \
  || fail "could not start the nested fixture shell"
for ((attempt = 0; attempt < 50; attempt++)); do
  NESTED_PID=$(herdr pane process-info --pane "$PANE_ID" --session "$SESSION" 2>/dev/null \
    | jq -r '.result.process_info | .shell_pid as $shell
      | .foreground_processes[] | select(.name == "bash" and .pid != $shell) | .pid')
  [ -z "$NESTED_PID" ] || break
  sleep 0.1
done
[ -n "$NESTED_PID" ] || fail "the nested Bash shell did not take the foreground"

start_agent_process
pass "real herdr: pane process-info identifies the live stand-in by PID and arguments"
herdr pane report-agent "$PANE_ID" --source fm-control-smoke --agent fm-control-smoke-agent \
  --state idle --session "$SESSION" >/dev/null 2>&1 \
  || fail "could not register a live agent on the task pane"

STATE=$(fm_backend_agent_state herdr "$SESSION:$PANE_ID")
[ "$STATE" = alive ] || fail "herdr should classify a registered agent with a live process as alive, got '$STATE'"

OUT=$(run_control hsmoke interrupt) || fail "interrupt against a registered agent should succeed: $OUT"
case "$OUT" in
  *"interrupt-delivered hsmoke harness=claude backend=herdr verified=agent-alive cancel=unconfirmed"*) : ;;
  *) fail "interrupt should report the agent-alive proof on herdr, got: $OUT" ;;
esac
pass "real herdr: interrupt delivers the harness's key and proves the agent survived it"

herdr pane get "$PANE_ID" --session "$SESSION" >/dev/null 2>&1 \
  || fail "the control plane must never remove the endpoint it was operating on"
[ -d "$WT" ] || fail "the control plane must never remove the task's local copy"
pass "real herdr: no control verb removed the endpoint or the task's local copy"

# --- the stale registration (issue #4115): the agent process is gone, the ---
# --- record is not, and recovery must proceed anyway ------------------------
#
# Stopping the agent-named process leaves the pane a plain shell.
# A registration over that shell must still allow recovery after agent exit.
# This runs BEFORE the fail-closed exit case below, whose typed exit command
# stays buffered in the pane's tty while the stand-in ignores it and would be
# replayed into the shell the moment the stand-in died.
[ "$(agent_process_pid)" = "$AGENT_PID" ] \
  || fail "the agent-named process changed before the stale registration check"
kill "$AGENT_PID" 2>/dev/null || fail "could not stop the agent-named process"
wait_process_state shell 50 \
  || version_fail "after the agent process exited the pane reads '$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE_ID")' rather than 'shell' through pane process-info. Raw process-info: $(herdr pane process-info --pane "$PANE_ID" --session "$SESSION" 2>&1 | tr -d '\n')"

# The sleep stand-in never reads the Escape sent by the interrupt test. Clear
# that fixture-only input after proving the process is gone, so it cannot
# corrupt the next shell command's bracketed-paste prefix.
fm_backend_herdr_send_key "$SESSION:$PANE_ID" C-c \
  || fail "could not clear the exited stand-in's unread terminal input"

# Report the registration after the shell is back so agent-exit cleanup cannot
# make the case depend on whether Herdr retains the live agent's record.
herdr pane report-agent "$PANE_ID" --source fm-control-smoke --agent fm-control-smoke-agent \
  --state idle --session "$SESSION" >/dev/null 2>&1 \
  || fail "could not seed a stale registration over the shell-only pane"

# Require the registration before asserting the process-level verdict.
REGISTERED=$(herdr agent get "$PANE_ID" --session "$SESSION" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
[ "$REGISTERED" = idle ] \
  || version_fail "the shell-only pane should have the seeded idle registration, got '$REGISTERED'"

PANE_STATE=$(fm_backend_herdr_pane_agent_state "$SESSION" "$PANE_ID")
[ "$PANE_STATE" = stale-agent ] \
  || version_fail "a registration over a shell-only pane reads '$PANE_STATE' rather than 'stale-agent'"
STATE=$(fm_backend_agent_state herdr "$SESSION:$PANE_ID")
[ "$STATE" = dead ] \
  || version_fail "a registration over a shell-only pane recovers as '$STATE' rather than 'dead'; every relaunch would be refused"
pass "real herdr $HERDR_VERSION: a registration over a shell-only pane reads stale-agent and recovers as dead"

OUT=$(run_control hsmoke exit) || fail "exit against a stale-registration pane should be idempotent success: $OUT"
case "$OUT" in
  "already-stopped hsmoke"*) : ;;
  *) fail "a stale-registration pane should report already-stopped, got: $OUT" ;;
esac
pass "real herdr: exit on a pane with a stale registration is idempotent success"

rm -f "$SCRATCH/codex-launched"
OUT=$(env PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" FM_SPAWN_NO_GUARD=1 \
  "$ROOT/bin/fm-spawn.sh" hsmoke --relaunch --harness codex) \
  || fail "a stale-registration Herdr pane should be relaunched: $OUT"
wait_for_codex_launch || fail "the replacement harness was not launched after the stale registration"
[ "$(sed -n 's/^window=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)" = "$SESSION:$PANE_ID" ] \
  || fail "the relaunch replaced its endpoint instead of reusing it"
herdr pane get "$PANE_ID" --session "$SESSION" >/dev/null 2>&1 \
  || fail "the relaunch removed the endpoint it was required to reuse"
[ -d "$WT" ] || fail "the relaunch must never remove the task's local copy"
relaunch_evidence 'stale-registration recovery'
awk -F= '$1 == "harness" {$0="harness=claude"} {print}' "$HOME_DIR/state/hsmoke.meta" \
  > "$HOME_DIR/state/hsmoke.meta.tmp"
mv "$HOME_DIR/state/hsmoke.meta.tmp" "$HOME_DIR/state/hsmoke.meta"
pass "real herdr: a stale registration no longer blocks relaunch, and the endpoint and local copy survive"

# Last, because it deliberately types a harness command into a foreground
# process that ignores it: the registered agent cannot actually be stopped
# that way, and the control plane must say so rather than report a stop it
# did not achieve.
start_agent_process
herdr pane report-agent "$PANE_ID" --source fm-control-smoke --agent fm-control-smoke-agent \
  --state idle --session "$SESSION" >/dev/null 2>&1 \
  || fail "could not re-register the live agent on the task pane"
if OUT=$(run_control hsmoke exit 2>&1); then
  fail "exit should fail closed when the agent does not stop: $OUT"
fi
case "$OUT" in
  *"did not stop"*) : ;;
  *) fail "the exit failure should say the agent did not stop, got: $OUT" ;;
esac
pass "real herdr: an agent that does not stop fails closed instead of being reported as stopped"

fm_backend_herdr_kill "$SESSION:$PANE_ID" 2>/dev/null || true

# --- missing-endpoint relaunch (RELAUNCH_RECREATE=1): recreate into recorded -
# --- copy without confusing the missing worker pane for the launcher ---------
STATE=$(fm_backend_agent_state herdr "$SESSION:$PANE_ID")
[ "$STATE" = missing ] \
  || version_fail "after closing the task pane, the endpoint reads '$STATE' rather than 'missing'"

SUP_RAW=$(herdr workspace create --label fm-supervisor --session "$SESSION") \
  || fail "could not create launcher workspace in Herdr lab session"
SUP_WS=$(printf '%s\n' "$SUP_RAW" | jq -r '.result.workspace.workspace_id // empty')
SUP_PANE=$(printf '%s\n' "$SUP_RAW" | jq -r '.result.root_pane.pane_id // empty')
SOCKET_PATH=$(fm_backend_herdr_presentation_session_socket_path "$SESSION")
[ -n "$SUP_WS" ] && [ -n "$SUP_PANE" ] && [ -n "$SOCKET_PATH" ] \
  || fail "could not resolve Herdr launcher workspace/pane/socket"

# 1. Stale launcher pane must fail closed without mutating metadata.
if OUT=$(env PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" \
  HERDR_PANE_ID="w999:p999" HERDR_SOCKET_PATH="$SOCKET_PATH" \
  FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.2 FM_CONTROL_EXIT_WAIT=2 FM_CONTROL_LAUNCH_WAIT=5 \
  "$ROOT/bin/fm-control.sh" hsmoke relaunch --harness codex --note "stale launcher check" 2>&1); then
  fail "relaunch with a stale launcher pane should refuse: $OUT"
fi
case "$OUT" in
  *"herdr launcher pane 'w999:p999' could not be read"*) : ;;
  *) fail "stale launcher refusal should name w999:p999, got: $OUT" ;;
esac
[ "$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)" = "$PANE_ID" ] \
  || fail "stale launcher refusal mutated herdr_pane_id"
[ "${FM_TEST_EVIDENCE:-0}" != 1 ] || printf '# evidence: stale launcher refused: %s\n' "$OUT"

# 2. Foreign socket launcher must fail closed without mutating metadata.
if OUT=$(env PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" \
  HERDR_PANE_ID="$SUP_PANE" HERDR_SOCKET_PATH="$SCRATCH/foreign.sock" \
  FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.2 FM_CONTROL_EXIT_WAIT=2 FM_CONTROL_LAUNCH_WAIT=5 \
  "$ROOT/bin/fm-control.sh" hsmoke relaunch --harness codex --note "foreign socket check" 2>&1); then
  fail "relaunch with a foreign launcher socket should refuse: $OUT"
fi
case "$OUT" in
  *"herdr launcher pane '$SUP_PANE' belongs to the server at"*) : ;;
  *) fail "foreign-socket refusal should name launcher socket mismatch, got: $OUT" ;;
esac
[ "$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)" = "$PANE_ID" ] \
  || fail "foreign-socket refusal mutated herdr_pane_id"
[ "${FM_TEST_EVIDENCE:-0}" != 1 ] || printf '# evidence: foreign socket refused: %s\n' "$OUT"

# 3. Live launcher pane: missing worker pane is recreated in launcher workspace
#    and re-bound to the same recorded worktree. Select the long-running
#    stand-in through a fixture file because the new pane inherits the server
#    environment, which does not include the invoking client's variables.
rm -f "$SCRATCH/codex-launched"
: > "$SCRATCH/codex-stay-alive"
OUT=$(env PATH="$FAKEBIN:$PATH" \
  FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" \
  HERDR_PANE_ID="$SUP_PANE" HERDR_SOCKET_PATH="$SOCKET_PATH" \
  FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.2 FM_CONTROL_EXIT_WAIT=2 FM_CONTROL_LAUNCH_WAIT=5 \
  "$ROOT/bin/fm-control.sh" hsmoke relaunch --harness codex --note "recreate missing pane" 2>&1) \
  || fail "missing-endpoint Herdr relaunch from live launcher should succeed: $OUT"
rm -f "$SCRATCH/codex-stay-alive"
[ -e "$SCRATCH/codex-launched" ] || fail "the recreated Herdr pane did not launch the Codex stand-in"
NEW_PANE_ID=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)
NEW_WS_ID=$(sed -n 's/^herdr_workspace_id=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)
[ -n "$NEW_PANE_ID" ] && [ "$NEW_PANE_ID" != "$PANE_ID" ] \
  || fail "missing-endpoint Herdr relaunch did not publish a recreated pane id (got '$NEW_PANE_ID')"
[ "$NEW_WS_ID" = "$SUP_WS" ] \
  || fail "missing-endpoint Herdr relaunch placed pane in workspace '$NEW_WS_ID', expected launcher workspace '$SUP_WS'"
[ "$(sed -n 's/^worktree=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)" = "$WT" ] \
  || fail "missing-endpoint Herdr relaunch changed the recorded worktree"
if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
  printf '# evidence begin: recreated Herdr worker endpoint\n'
  printf 'control result: %s\n' "$OUT"
  printf 'old pane: %s; new pane: %s; launcher workspace: %s\n' "$PANE_ID" "$NEW_PANE_ID" "$SUP_WS"
  printf 'saved task endpoint and copy:\n'
  sed -n '/^window=/p; /^worktree=/p; /^herdr_workspace_id=/p; /^herdr_tab_id=/p; /^herdr_pane_id=/p' "$HOME_DIR/state/hsmoke.meta"
  printf 'Herdr pane record:\n'
  herdr pane get "$NEW_PANE_ID" --session "$SESSION"
  printf '# evidence end\n'
fi
pass "real herdr: missing-endpoint control relaunch recreates the pane in the launcher workspace while refusing stale or foreign launchers"

# 4. Unset launcher: missing worker pane is recreated without leaking the dead
#    worker's herdr_pane_id into fm_backend_herdr_launcher_identity.
fm_backend_herdr_kill "$SESSION:$NEW_PANE_ID" 2>/dev/null || true
rm -f "$SCRATCH/codex-launched"
OUT=$(env -u HERDR_PANE_ID -u HERDR_SOCKET_PATH \
  PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" HERDR_SESSION="$SESSION" \
  FM_SPAWN_NO_GUARD=1 \
  "$ROOT/bin/fm-spawn.sh" hsmoke --relaunch --harness codex 2>&1) \
  || fail "missing-endpoint Herdr spawn relaunch without launcher env should succeed: $OUT"
wait_for_codex_launch || fail "the Herdr pane recreated without a launcher did not launch the Codex stand-in"
THIRD_PANE_ID=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/hsmoke.meta" | tail -1)
[ -n "$THIRD_PANE_ID" ] && [ "$THIRD_PANE_ID" != "$NEW_PANE_ID" ] \
  || fail "missing-endpoint Herdr spawn relaunch without launcher env did not publish a new pane id"
fm_backend_herdr_kill "$SESSION:$THIRD_PANE_ID" 2>/dev/null || true
pass "real herdr: missing-endpoint spawn relaunch without a launcher pane recreates cleanly"
