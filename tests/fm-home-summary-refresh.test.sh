#!/usr/bin/env bash
# Behavioral coverage for per-home summary publication through the real
# producer, writer, watcher-carried status trigger, and snapshot ledger consumer.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRITER="$ROOT/bin/fm-home-summary-refresh.sh"
SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-home-summary-refresh)
HOME_DIR="$TMP_ROOT/mate-home"
CADENCE_HOME="$TMP_ROOT/cadence-home"
PARENT_HOME="$TMP_ROOT/parent-home"
LARGE_HOME="$TMP_ROOT/large-home"
STATELESS_HOME="$TMP_ROOT/stateless-home"
LARGE_CHILD_HOME="$TMP_ROOT/large-child-home"
LARGE_PARENT_HOME="$TMP_ROOT/large-parent-home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
WATCH_PID=
SLOW_WRITER_PID=
SLOW_WORKER_PGID=
SLOW_NM_PID=
LOCK_HOLDER_PID=

cleanup() {
  local pid
  case "$SLOW_WORKER_PGID" in
    ''|*[!0-9]*) ;;
    *) kill -KILL -- "-$SLOW_WORKER_PGID" >/dev/null 2>&1 || true ;;
  esac
  for pid in "$WATCH_PID" "$SLOW_WRITER_PID" "$SLOW_NM_PID" "$LOCK_HOLDER_PID"; do
    [ -n "$pid" ] || continue
    kill -KILL "$pid" >/dev/null 2>&1 || true
  done
  fm_test_cleanup
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

FM_TEST_REAL_PS=$(command -v ps)
export FM_TEST_REAL_PS
cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows)
    [ "${FM_TEST_MATE_MISSING:-0}" = 0 ] || exit 0
    [ ! -e "${FM_TEST_MATE_TTY_CLOSE_WINDOW_MARK:-}" ] || exit 0
    if [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ] && [ -e "${FM_TEST_MATE_EMPTY_PS_MARK:-}" ]; then
      case "$FM_TEST_MATE_WINDOW_AFTER_EMPTY_PS" in
        closed) exit 0 ;;
        unverified) printf 'no current client\n' >&2; exit 1 ;;
      esac
    fi
    {
      printf '@2 fmtest:fm-ledger-task\n'
      if [ -n "${FM_TEST_MATE_COMMAND:-}" ]; then printf '@1 fmtest:fm-local-mate\n'; fi
      if [ "${FM_TEST_FINAL_CHECKOUT_WORKERS:-0}" = 1 ]; then
        printf '@3 fmtest:fm-slow-peer\n@4 fmtest:fm-healthy-worker\n'
      fi
    } | fm_fake_tmux_window_ids "$@" ;;
  list-panes)
    if [ "${3:-}" = @2 ]; then printf '%%8\n'; exit 0; fi
    if [ "${3:-}" = @3 ]; then printf '%%9\n'; exit 0; fi
    if [ "${3:-}" = @4 ]; then printf '%%10\n'; exit 0; fi
    if [ -n "${FM_TEST_MATE_PRESENCE_LOG:-}" ] && [ "${3:-}" = @1 ]; then
      printf 'probe\n' >> "$FM_TEST_MATE_PRESENCE_LOG"
    fi
    if [ -n "${FM_TEST_MATE_PANE_ERROR:-}" ]; then
      printf '%s\n' "$FM_TEST_MATE_PANE_ERROR" >&2
      exit 1
    fi
    printf '%%1\n'
    if [ "${FM_TEST_MATE_SPLIT:-0}" = 1 ] || [ -e "${FM_TEST_MATE_SPLIT_AFTER_PS_MARK:-}" ]; then
      printf '%%2\n'
    fi ;;
  display-message)
    case "${*: -1}" in
      '#{pane_current_command}')
        if [ "${FM_TEST_MATE_ENDPOINT_DEAD:-0}" = 1 ] && [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ]; then
          printf 'bash\n'
        else
          printf '%s\n' "${FM_TEST_MATE_COMMAND:-}"
        fi ;;
      '#{pane_current_path}') printf '%s\n' "${FM_TEST_MATE_CWD:-${FM_TEST_MATE_HOME:-}}" ;;
      '#{pane_tty}')
        case "${4:-}" in %8|%9|%10) printf '/dev/fm-worker-fixture\n'; exit 0 ;; esac
        if [ -n "${FM_TEST_MATE_TTY_ERROR:-}" ]; then
          if [ -n "${FM_TEST_MATE_TTY_CLOSE_WINDOW_MARK:-}" ]; then
            : > "$FM_TEST_MATE_TTY_CLOSE_WINDOW_MARK"
          fi
          printf '%s\n' "$FM_TEST_MATE_TTY_ERROR" >&2
          exit 1
        fi
        if [ "${FM_TEST_MATE_SPLIT:-0}" = 1 ] && [ "$4" != '%1' ]; then
          printf '/dev/fm-local-shell\n'
        elif [ -n "${FM_TEST_MATE_COMMAND:-}" ]; then
          printf '/dev/fm-local-fixture\n'
        fi ;;
      *) printf '%%1\n' ;;
    esac ;;
  capture-pane)
    if [ -n "${FM_TEST_MATE_CAPTURE_MARK:-}" ]; then touch "$FM_TEST_MATE_CAPTURE_MARK"; fi
    printf 'fixture pane\n> \n'
    if [ -n "${FM_TEST_WORKER_FOOTER:-}" ]; then printf '%s\n' "$FM_TEST_WORKER_FOOTER"; fi ;;
esac
exit 0
SH
cat > "$FAKEBIN/ps" <<'SH'
#!/usr/bin/env bash
if [ "$1 ${2:-}" = '-t fm-worker-fixture' ]; then
  pid=${FM_TEST_WORKER_PID:-1101}
  [ -f "${FM_PROC_ROOT_OVERRIDE:-/nonexistent}/$pid/comm" ] || exit 1
  printf '%s %s %s\n' "$pid" "$pid" "$pid"
elif [ "$1 ${2:-}" = '-t fm-local-fixture' ] || [ "$1 ${2:-}" = '-t fm-local-shell' ]; then
  if [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ] && [ -n "${FM_TEST_MATE_EMPTY_PS_MARK:-}" ]; then
    : > "$FM_TEST_MATE_EMPTY_PS_MARK"
    exit 0
  fi
  if [ -n "${FM_TEST_MATE_PS_MARK:-}" ]; then touch "$FM_TEST_MATE_PS_MARK"; fi
  if [ -n "${FM_TEST_MATE_SPLIT_AFTER_PS_MARK:-}" ]; then touch "$FM_TEST_MATE_SPLIT_AFTER_PS_MARK"; fi
  if [ -f "${FM_TEST_MATE_RELAUNCH_META:-}" ]; then
    mv "$FM_TEST_MATE_RELAUNCH_META" "$FM_HOME/state/local-mate.meta" || exit 1
  fi
  pid=${FM_TEST_MATE_PID:-1001}
  if [ -n "${FM_TEST_MATE_HANDOFF_MARK:-}" ]; then
    mark="$FM_TEST_MATE_HANDOFF_MARK"
    if [ -e "$mark" ]; then
      if [ -n "${FM_TEST_MATE_HANDOFF_EXEC:-}" ]; then
        printf '%s\n' "$FM_TEST_MATE_HANDOFF_EXEC" > "$FM_PROC_ROOT_OVERRIDE/$pid/comm"
        printf '%s\0' "$FM_TEST_MATE_HANDOFF_EXEC" > "$FM_PROC_ROOT_OVERRIDE/$pid/cmdline"
      else
        pid=$FM_TEST_MATE_HANDOFF_PID
      fi
    else
      : > "$mark"
    fi
  fi
  if [ "${2:-}" = fm-local-shell ]; then pid=1000; fi
  if { [ "${FM_TEST_MATE_ENDPOINT_DEAD:-0}" = 1 ] && [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ]; }; then
    pid=1000
  fi
  printf '%s %s %s %s\n' "$pid" "$pid" "$pid" "$(cat "$FM_PROC_ROOT_OVERRIDE/$pid/comm")"
  if [ -n "${FM_TEST_MATE_BACKGROUND_PID:-}" ]; then
    if [ -z "${FM_TEST_MATE_BACKGROUND_MARK:-}" ] || [ -e "$FM_TEST_MATE_BACKGROUND_MARK" ]; then
      printf '%s %s %s\n' "$FM_TEST_MATE_BACKGROUND_PID" "$FM_TEST_MATE_BACKGROUND_PID" "$pid"
    else
      : > "$FM_TEST_MATE_BACKGROUND_MARK"
    fi
  fi
  if [ "${FM_TEST_MATE_PARTIAL_PS:-0}" = 1 ]; then exit 1; fi
elif [ "$1" = -p ] && [ -f "${FM_PROC_ROOT_OVERRIDE:-/nonexistent}/${2:-0}/cmdline" ]; then
  tr '\0' '\n' < "$FM_PROC_ROOT_OVERRIDE/$2/cmdline"
else
  exec "$FM_TEST_REAL_PS" "$@"
fi
SH
cat > "$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_ACTIVE_RUN_HEAD:-}" ]; then
  case "$1 $2" in
    'axi status')
      if [ -n "${FM_TEST_RUN_STATUS_STALL_MARK:-}" ]; then
        : > "$FM_TEST_RUN_STATUS_STALL_MARK"
        exec sleep 20
      fi
      if [ -n "${FM_TEST_STATUS_RELAUNCH_META:-}" ]; then
        mv "$FM_TEST_STATUS_RELAUNCH_META" "$FM_HOME/state/ledger-task.meta" || exit 1
      fi
      run_status=${FM_TEST_RUN_STATUS:-running}
      run_outcome=${FM_TEST_RUN_OUTCOME:-}
      printf 'run:\n  id: fixture-run\n  branch: %s\n  status: %s\n' "${FM_TEST_RUN_BRANCH:-fm/ledger-task}" "$run_status"
      printf '  head: "%s"\n' "$FM_TEST_ACTIVE_RUN_HEAD"
      if [ -n "${FM_TEST_RUN_PR:-}" ]; then printf '  pr: "%s"\n' "$FM_TEST_RUN_PR"; fi
      if [ -n "$run_outcome" ]; then printf '  outcome: %s\n' "$run_outcome"; fi
      if [ "${FM_TEST_RUN_RECENT:-0}" = 1 ]; then
        printf '  active_steps[1]{step,active_for,last_activity,agent_pid,round}:\n    review,1m,8s,44121,fixing\n'
      fi
      ;;
    'axi logs')
      if [ -n "${FM_TEST_CI_LOG_STALL_MARK:-}" ]; then
        : > "$FM_TEST_CI_LOG_STALL_MARK"
        sleep 20
      fi
      if [ "${FM_TEST_RUN_CI_GREEN:-0}" = 1 ]; then
        printf '%s\n' 'all CI checks passed - still monitoring until merged or closed'
      fi ;;
    'runs --limit') printf '%s' "${FM_TEST_RUNS_LIST:-}" ;;
    'daemon status')
      if [ -n "${FM_TEST_DAEMON_NEXT_HEAD:-}" ]; then
        git update-ref HEAD "$FM_TEST_DAEMON_NEXT_HEAD" "$FM_TEST_ACTIVE_RUN_HEAD" || exit 1
      fi
      if [ "${FM_TEST_DAEMON_DOWN:-0}" = 1 ]; then
        printf 'daemon is not running\n' >&2
        exit 1
      fi
      if [ "${FM_TEST_DAEMON_INCONCLUSIVE:-0}" = 1 ]; then
        printf 'daemon status unavailable\n' >&2
        exit 1
      fi
      if [ -n "${FM_TEST_DAEMON_PROBE_MARK:-}" ]; then
        : > "$FM_TEST_DAEMON_PROBE_MARK"
        sleep 20
      fi
      printf 'daemon running\n' ;;
  esac
  exit 0
fi
if [ -n "${FM_TEST_NM_MARKER:-}" ]; then
  printf '%s\n' "$$" > "$FM_TEST_NM_MARKER"
  sleep "${FM_TEST_NM_SLEEP:-30}"
fi
exit 0
SH
chmod +x "$FAKEBIN/tmux" "$FAKEBIN/ps" "$FAKEBIN/no-mistakes"

mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" \
  "$HOME_DIR/projects/task" "$HOME_DIR/bin"
HOME_DIR=$(cd "$HOME_DIR" && pwd -P)
printf '# Seeded Firstmate home\n' > "$HOME_DIR/AGENTS.md"
printf 'mate\n' > "$HOME_DIR/.fm-secondmate-home"
fm_git_init_commit "$HOME_DIR/projects/task"
git -C "$HOME_DIR/projects/task" checkout -q -b fm/ledger-task
WORKER_PROC="$TMP_ROOT/worker-proc"
fm_test_record_proc "$WORKER_PROC" 1101 claude "$HOME_DIR/projects/task"
fm_test_record_proc "$WORKER_PROC" 1102 bash "$HOME_DIR/projects/task"
fm_test_record_proc "$WORKER_PROC" 1105 claude "$HOME_DIR/projects/task"
cat > "$HOME_DIR/data/backlog.md" <<'EOF'
## In flight
- [ ] ledger-task - Publish the home ledger (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" ledger-task)
fm_write_meta "$HOME_DIR/state/ledger-task.meta" \
  "window=fmtest:fm-ledger-task" \
  "worktree=$HOME_DIR/projects/task" \
  "project=firstmate" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "spawn_gen=fm.ledger123456" "busy_gen=$busy_gen"
"$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" ledger-task busy \
  --gen "$busy_gen" --source claude-hook --event user-prompt-submit

NOW_ONE=2026-08-28T10:00:00Z
EPOCH_ONE=1787911200
NOW_TWO=2026-08-28T10:01:00Z
EPOCH_TWO=1787911260
NOW_THREE=2026-08-28T10:02:00Z
EPOCH_THREE=1787911320

run_writer() {  # <now> <epoch> [writer args...]
  local now=$1 epoch=$2
  shift 2
  PATH="$FAKEBIN:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_PROC_ROOT_OVERRIDE="$WORKER_PROC" \
    FM_SNAPSHOT_NOW="$now" FM_SNAPSHOT_NOW_EPOCH="$epoch" \
    "$WRITER" "$@"
}

run_producer() {  # <now> <epoch>
  PATH="$FAKEBIN:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_SNAPSHOT_NOW="$1" FM_SNAPSHOT_NOW_EPOCH="$2" \
    "$SNAPSHOT" --secondmate-home-summary
}

wait_for_ledger_generation() {  # <generated> [tenths]
  local want=$1 attempts=${2:-150} i=0 got
  while [ "$i" -lt "$attempts" ]; do
    got=$(jq -r '.generated // ""' "$HOME_DIR/state/home-summary.json" 2>/dev/null || true)
    [ "$got" = "$want" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

cat > "$TMP_ROOT/ancestor-watch-permissions.cjs" <<'JS'
const fs = require("node:fs");
const watch = fs.watch;
fs.watch = (directory, ...args) => {
  if (directory === process.env.FM_TEST_UNLISTABLE_ANCESTOR) {
    throw Object.assign(new Error("fixture ancestor is searchable only"), { code: "EACCES" });
  }
  return watch(directory, ...args);
};
require("node:module").syncBuiltinESMExports();
JS
tmux_worker_head=$(git -C "$HOME_DIR/projects/task" rev-parse HEAD)
cp "$HOME_DIR/data/backlog.md" "$TMP_ROOT/worker-unheld.backlog"
awk '/^## In flight$/ {
  print
  getline
  print $0 " (hold: waiting on deployment) (hold-kind: external)"
  next
} 1' "$TMP_ROOT/worker-unheld.backlog" > "$HOME_DIR/data/backlog.md"
NODE_OPTIONS="--require=$TMP_ROOT/ancestor-watch-permissions.cjs" FM_TEST_UNLISTABLE_ANCESTOR="$TMP_ROOT" \
  FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" run_writer "$NOW_ONE" "$EPOCH_ONE" \
  || fail "initial home-summary publication failed"
jq -e --arg home "$HOME_DIR" --arg now "$NOW_ONE" --argjson epoch "$EPOCH_ONE" '
  .schema == "fm-secondmate-home-summary.v1"
  and .home == $home
  and .generated == $now
  and .generated_epoch == $epoch
  and .valid == true and .reason == null and .invalidity == {kind:null,ids:[]}
  and .counts.decisions_open == 0 and all(.omitted[]; .surface != "decisions_open")
  and .state == "active_child_work"
  and .queued == [] and .holds == [] and .counts.queued == 0 and .counts.holds == 0
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step"
    and .doing == "validating (running)")
  and any(.endpoints[]; .id == "ledger-task" and .state == "working" and .endpoint.exists == true)
' "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "the writer lost the attributed worker or exposed its in-flight hold as queued"
cp "$HOME_DIR/state/home-summary.json" "$TMP_ROOT/verified-worker-summary.json"
cp "$HOME_DIR/state/ledger-task.meta" "$TMP_ROOT/retained-worker.meta"
ln -s "$TMP_ROOT/retained-worker.meta" "$TMP_ROOT/refused-during-probe.meta"
FM_TEST_STATUS_RELAUNCH_META="$TMP_ROOT/refused-during-probe.meta" FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" \
  run_writer "$NOW_ONE" "$EPOCH_ONE" || fail "metadata refusal during the worker probe prevented publication"
[ -L "$HOME_DIR/state/ledger-task.meta" ] || fail "the probe fixture did not replace the metadata with a symlink"
jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
  and .active_children == []
  and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .endpoint.target == null)' \
  "$HOME_DIR/state/home-summary.json" >/dev/null || fail "the writer lost a held worker refused during its probe"
unlink "$HOME_DIR/state/ledger-task.meta"
mv "$TMP_ROOT/retained-worker.meta" "$HOME_DIR/state/ledger-task.meta"
mv "$TMP_ROOT/worker-unheld.backlog" "$HOME_DIR/data/backlog.md"
mv "$HOME_DIR/data/backlog.md" "$TMP_ROOT/worker-backlog.md"
printf 'needs-decision [key=independent]: confirm the deployment window\n' > "$HOME_DIR/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" run_writer "$NOW_ONE" "$EPOCH_ONE" \
  || fail "missing backlog prevented publication"
jq -e '. as $ledger | .valid == false and .invalidity == {kind:"missing_backlog",ids:[]}
  and any(.endpoints[]; .id == "ledger-task" and .state == "working")
  and any(.decisions_open[]; .key == "independent" and .source == "status")
  and all(["active_children","decisions_open","holds","queued","landed"][];
    . as $surface | any($ledger.omitted[]; .surface == $surface and .count == null)
      and $ledger.counts[$surface] == null)' \
  "$HOME_DIR/state/home-summary.json" >/dev/null || fail "missing backlog lost independent rows or published exact inventory"
mv "$TMP_ROOT/worker-backlog.md" "$HOME_DIR/data/backlog.md"
unlink "$HOME_DIR/state/ledger-task.status"
mv "$TMP_ROOT/verified-worker-summary.json" "$HOME_DIR/state/home-summary.json"
"$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" ledger-task idle \
  --gen "$busy_gen" --source claude-hook --event stop

LOCAL_MATE="$TMP_ROOT/local-mate"
LOCAL_PARENT="$TMP_ROOT/local-parent"
mkdir -p "$LOCAL_MATE"/{bin,state,data,config,projects} "$LOCAL_PARENT"/{state,data,config,projects}
LOCAL_MATE=$(cd "$LOCAL_MATE" && pwd -P)
printf '# Seeded Firstmate home\n' > "$LOCAL_MATE/AGENTS.md"
printf 'local-mate\n' > "$LOCAL_MATE/.fm-secondmate-home"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$LOCAL_MATE/data/backlog.md"
cp "$LOCAL_MATE/data/backlog.md" "$LOCAL_PARENT/data/backlog.md"
printf -- '- local-mate - Fixture (home: %s; scope: local fixture; projects: firstmate; added 2026-08-28)\n' \
  "$LOCAL_MATE/." > "$LOCAL_PARENT/data/secondmates.md"
LOCAL_PROC="$TMP_ROOT/local-proc"
fm_test_record_proc "$LOCAL_PROC" 1000 bash "$LOCAL_MATE"
fm_test_record_proc "$LOCAL_PROC" 1001 codex-rs "$LOCAL_MATE"
fm_test_record_proc "$LOCAL_PROC" 1002 claude "$LOCAL_MATE"
fm_test_record_proc "$LOCAL_PROC" 1003 less "$LOCAL_MATE"
fm_test_record_proc "$LOCAL_PROC" 1004 codex "$LOCAL_PARENT"
fm_test_record_proc "$LOCAL_PROC" 1006 pi "$LOCAL_MATE"

record_local_mate() {
  fm_write_meta "$LOCAL_PARENT/state/local-mate.meta" "window=fmtest:fm-local-mate" \
    "kind=secondmate" "harness=${FM_TEST_META_HARNESS:-codex}" "$@"
}
record_local_herdr_mate() {
  fm_write_meta "$LOCAL_PARENT/state/local-mate.meta" "window=fmtest:w1:p1" \
    "backend=herdr" "kind=secondmate" "harness=${FM_TEST_META_HARNESS:-codex}" "worktree=$LOCAL_MATE" "$@"
}
publish_local_parent() {  # <endpoint-command> <now> <snapshot-epoch>
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LOCAL_PARENT" FM_TEST_MATE_COMMAND="$1" \
    FM_TEST_MATE_HOME="$LOCAL_MATE" FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" FM_SNAPSHOT_NOW="$2" FM_SNAPSHOT_NOW_EPOCH="$3" "$WRITER"
}
assert_local_parent_alive() {
  jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["local-mate"]}
    and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
      and .source == "none" and .endpoint.exists == true and .endpoint.agent_alive == "alive")' \
    "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
    || fail "verified endpoint liveness must leave launch-unbound state unknown"
}

record_local_mate "worktree=$LOCAL_MATE"
printf 'working [key=fixture]: child work started\n' > "$LOCAL_PARENT/state/local-mate.status"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_MATE/." FM_ROOT_OVERRIDE="$ROOT" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" "$WRITER" \
  || fail "child refresh could not publish using its home alias"
publish_local_parent codex 2026-08-28T09:59:59Z "$((EPOCH_ONE - 1))" \
  || fail "local parent refresh did not publish with a ledger newer than the snapshot clock"
assert_local_parent_alive
jq -e --arg alias "$LOCAL_MATE/." '.home == $alias' "$LOCAL_MATE/state/home-summary.json" >/dev/null \
  || fail "the writer did not publish the alias spelling under test"
read_local_mate() {
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LOCAL_PARENT" \
    FM_TEST_MATE_COMMAND=codex FM_TEST_MATE_HOME="$LOCAL_MATE" FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" \
    "$ROOT/bin/fm-crew-state.sh" local-mate "$@"
}
mate_state=$(FM_TEST_MATE_PS_MARK="$TMP_ROOT/mate-action-process" read_local_mate action)
assert_contains "$mate_state" 'state: unknown · source: none' "the local mate action verdict remains unknown"
[ ! -e "$TMP_ROOT/mate-action-process" ] || fail "the local mate action read inspected foreground processes"
no_status_capture_bin="$TMP_ROOT/no-status-capture-bin"
mkdir "$no_status_capture_bin"
real_status_node=$(command -v node)
cat > "$no_status_capture_bin/node" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = - ] && [ "${2:-}" = "$FM_TEST_REFUSE_STATUS_SOURCE" ]; then
  if [ -n "${FM_TEST_STATUS_CAPTURE_MARK:-}" ]; then : > "$FM_TEST_STATUS_CAPTURE_MARK"; fi
  exit 127
fi
exec "$FM_TEST_REAL_STATUS_NODE" "$@"
SH
chmod +x "$no_status_capture_bin/node"
mate_state=$(PATH="$no_status_capture_bin:$PATH" FM_TEST_MATE_PS_MARK="$TMP_ROOT/mate-report-process" \
  FM_TEST_REFUSE_STATUS_SOURCE="$LOCAL_PARENT/state/local-mate.status" FM_TEST_REAL_STATUS_NODE="$real_status_node" \
  FM_TEST_STATUS_CAPTURE_MARK="$TMP_ROOT/mate-report-status-capture" read_local_mate)
[ -e "$TMP_ROOT/mate-report-process" ] || fail "the local mate report omitted its foreground process read"
[ ! -e "$TMP_ROOT/mate-report-status-capture" ] || fail "the local mate report tried to capture status history"
assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available' \
  "direct read keeps an unbound receipt and a historical working event out of current state"
local_parent_snapshot() {
  PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_TEST_MATE_COMMAND=codex FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" \
    FM_TEST_MATE_HOME="$LOCAL_MATE" \
    FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$SNAPSHOT" --json
}
local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.agent_alive == "alive"
      and .paths.status_log.last_event.raw == "working [key=fixture]: child work started"
      and .current_state.state == "unknown" and .current_state.source == "none")
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .provenance.selected != "structured-home")
  ' >/dev/null || fail "fleet collection accepted an alias reserved for primary summary reads"

FM_TEST_MATE_ENDPOINT_DEAD=1 local_parent_snapshot | jq -e '
  any(.tasks[]; .id == "local-mate" and .current_state.state == "unknown"
    and .endpoint.exists == true and .endpoint.agent_alive == "dead"
    and .current_state.detail == "backend target gone: fmtest:fm-local-mate (agent gone, pane shell remains)")
' >/dev/null || fail "Fleet disagreed with its own dead endpoint observation"

for partial_pid in 1000 1001; do
  mate_state=$(FM_TEST_MATE_PID="$partial_pid" FM_TEST_MATE_PARTIAL_PS=1 read_local_mate)
  assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' \
    "a partial tmux process inventory cannot prove death or liveness"
  FM_TEST_MATE_PID="$partial_pid" FM_TEST_MATE_PARTIAL_PS=1 publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
    || fail "parent refresh failed after a partial process inventory"
  jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
    and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
      and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' \
    "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
    || fail "the writer lost confirmed pane presence or trusted a partial process inventory"
done

for background_mark in '' "$TMP_ROOT/background-at-recheck"; do
  mate_state=$(FM_TEST_MATE_PID=1000 FM_TEST_MATE_BACKGROUND_PID=1001 \
    FM_TEST_MATE_BACKGROUND_MARK="$background_mark" read_local_mate)
  assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' \
    "a separate TTY process group prevents a shell-only death verdict"
done
[ -e "$TMP_ROOT/background-at-recheck" ] || fail "the background fixture did not exercise the second sample"
FM_TEST_MATE_PID=1000 FM_TEST_MATE_BACKGROUND_PID=1001 publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
  || fail "the parent summary did not publish with a shell and a separate process group"
jq -e 'any(.endpoints[]; .id == "local-mate" and .state == "unknown"
  and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
  || fail "the writer reported a shell with a separate TTY process group as dead"

PATH="$FAKEBIN:$PATH" FM_TEST_MATE_COMMAND=codex FM_TEST_MATE_PARTIAL_PS=1 \
  FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
  bash -c '
    . "$1/bin/fm-backend.sh"
    [ "$(FM_TEST_MATE_PID=1000 fm_backend_agent_state tmux fmtest:fm-local-mate)" = alive ]
  ' bash "$ROOT" || fail "ordinary recovery lost its fallback"

for foreground_pid in 1000 1001; do
  next_foreground_pid=$((2001 - foreground_pid))
  handoff_mark="$TMP_ROOT/direct-handoff-$foreground_pid"
  mate_state=$(FM_TEST_MATE_PID="$foreground_pid" FM_TEST_MATE_HANDOFF_PID="$next_foreground_pid" \
    FM_TEST_MATE_HANDOFF_MARK="$handoff_mark" read_local_mate)
  [ -e "$handoff_mark" ] || fail "the direct fixture did not sample the original foreground"
  assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' \
    "a same-pane foreground handoff invalidates the direct liveness sample"
  handoff_mark="$TMP_ROOT/parent-handoff-$foreground_pid"
  FM_TEST_MATE_PID="$foreground_pid" FM_TEST_MATE_HANDOFF_PID="$next_foreground_pid" \
    FM_TEST_MATE_HANDOFF_MARK="$handoff_mark" publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
    || fail "a foreground handoff blocked publication"
  [ -e "$handoff_mark" ] || fail "the fleet did not sample the original foreground"
  jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
    and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
      and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' \
    "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
    || fail "the writer published liveness from before the foreground handoff"
done

for foreground_pid in 1000 1001; do
  case "$foreground_pid" in
    1000) original=bash; replacement=codex-rs ;;
    1001) original=codex-rs; replacement=bash ;;
  esac
  mate_state=$(FM_TEST_MATE_PID="$foreground_pid" FM_TEST_MATE_HANDOFF_EXEC="$replacement" \
    FM_TEST_MATE_HANDOFF_MARK="$TMP_ROOT/direct-exec-$foreground_pid" read_local_mate)
  [ "$(cat "$LOCAL_PROC/$foreground_pid/comm")" = "$replacement" ] \
    || fail "the same-PID fixture did not change executable during the foreground recheck"
  assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' \
    "a same-PID exec must invalidate either definitive liveness verdict"
  fm_test_record_proc "$LOCAL_PROC" "$foreground_pid" "$original" "$LOCAL_MATE"
done

printf 'resolved [key=fixture]: decision closed\n' > "$LOCAL_PARENT/state/local-mate.status"
for path_fields in home both; do
  case "$path_fields" in
    home) record_local_mate "home=$LOCAL_MATE/." ;;
    both) record_local_mate "home=$LOCAL_MATE/." "worktree=$LOCAL_MATE" ;;
  esac
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "local parent $path_fields ledger did not publish"
  assert_local_parent_alive
done
cp "$LOCAL_MATE/state/home-summary.json" "$TMP_ROOT/idle-home-ledger.json"
cat > "$LOCAL_MATE/data/backlog.md" <<'MD'
## In flight

## Queued
- [ ] mate-hold - Choose deployment order (repo: firstmate) (kind: captain) (hold: captain choice pending) (hold-kind: captain)
- [ ] mate-queued - Prepare deployment (repo: firstmate) (kind: ship)

## Done
- [x] landed-before-launch - Prior work (repo: firstmate) (kind: ship) (merged 2026-08-28)
MD
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_MATE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" "$WRITER" \
  || fail "child refresh could not publish with the exact registered home"
jq '.decisions_open += [{id:"prior-child",key:"release",verb:"needs-decision",summary:"Choose a release",source:"status"}]
  | .counts.decisions_open += 1
  | .holds += [{id:"prior-child",title:"Prior child",blocked_by:null,blocked_by_ids:[],
                reason:"Parked at review gate",source:"child-state"}]
  | .counts.holds += 1' "$LOCAL_MATE/state/home-summary.json" > "$TMP_ROOT/valid-inventory-ledger.json"
cp "$TMP_ROOT/valid-inventory-ledger.json" "$LOCAL_MATE/state/home-summary.json"
local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .current_state.state == "unknown"
      and .current_state.source == "none" and .endpoint.agent_alive == "alive")
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .provenance.summary_source == "local-ledger" and .reconcile_inventory == null
      and [.decisions_open[] | [.id,.source]] == [["mate-hold","backlog"]]
      and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:1})
      and [.holds[] | [.id,.source]] == [["mate-hold","backlog"]]
      and .counts.holds == null and any(.omitted[]; . == {surface:"holds",count:1})
      and any(.queued[]; .id == "mate-queued") and .counts.queued == 2)
  ' >/dev/null || fail "fleet did not distinguish a readable ledger from launch-bound state"

jq --slurpfile worker "$HOME_DIR/state/home-summary.json" '
  .state = "active_child_work"
  | .active_children = $worker[0].active_children
  | .endpoints = $worker[0].endpoints
  | .counts.active_children = 3 | .counts.endpoints = 1
  | .omitted += [{surface:"active_children",count:2}]
' "$TMP_ROOT/valid-inventory-ledger.json" > "$LOCAL_MATE/state/home-summary.json"
local_parent_snapshot | jq -e '
  any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
    and .provenance.summary_source == "local-ledger" and .reconcile_inventory == null
    and .active_children == [] and .endpoints == []
    and .counts.active_children == null and .counts.endpoints == null
    and .counts.queued == null and .counts.holds == null
    and any(.omitted[]; . == {surface:"queued",count:null})
    and any(.omitted[]; . == {surface:"holds",count:null})
    and ([.queued[].id] | sort) == ["mate-hold","mate-queued"]
    and [.holds[].id] == ["mate-hold"]
    and any(.decisions_open[]; .id == "mate-hold" and .key == "mate-hold")
    and [.omitted[] | select(.surface == "active_children" or .surface == "endpoints")]
      == [{surface:"active_children",count:null},{surface:"endpoints",count:null}])
' >/dev/null || fail "fleet gave withheld live inventories a definitive count"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_MATE_COMMAND=codex \
  FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" FM_TEST_MATE_HOME="$LOCAL_MATE" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
  any(.omitted[]; .surface == "secondmate local-mate active_children inventory unavailable")
  and any(.omitted[]; .surface == "secondmate local-mate endpoints inventory unavailable")
  and any(.omitted[]; .surface == "secondmate local-mate decisions_open inventory incomplete"
    and .reveal == "inspect the publishing home decision history and ledger bounds")
  and any(.omitted[]; .surface == "secondmate local-mate holds inventory unavailable")
  and any(.omitted[]; .surface == "secondmate local-mate queued inventory unavailable")
  and all(.omitted[]; .surface != "secondmate local-mate active children omitted by snapshot bound: 2")
' >/dev/null || fail "Bearings treated withheld inventory as a snapshot cap"

mv "$LOCAL_PARENT/state/local-mate.meta" "$TMP_ROOT/before-incomplete-mate.meta"
fm_write_meta "$LOCAL_PARENT/state/local-mate.meta" "kind=secondmate" "mode=secondmate" \
  "harness=codex" "home=$LOCAL_MATE"
mate_state=$(read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · no backend target recorded' ] \
  || fail "the direct reader trusted current state without a recorded target"
local_parent_snapshot | jq -e '
  any(.tasks[]; .id == "local-mate" and .kind == "secondmate" and .spawn_gen == null
    and .endpoint.target == null and .current_state.state == "unknown")
  and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
    and .registered == true and .provenance.summary_source == "local-ledger"
    and .active_children == [] and .endpoints == [] and .reconcile_inventory == null
    and any(.queued[]; .id == "mate-queued")
    and any(.holds[]; .id == "mate-hold" and .source == "backlog")
    and any(.landed[]; .id == "landed-before-launch"))
' >/dev/null || fail "incomplete tracked metadata revived current ledger state or lost durable inventory"
publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "incomplete mate metadata prevented summary publication"
jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["local-mate"]}
  and any(.endpoints[]; .id == "local-mate" and .state == "unknown" and .endpoint.target == null)' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
  || fail "the writer treated the tracked mate without a target as current"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
  any(.secondmates[]; .id == "local-mate" and .state == "unknown")
  and all(.in_flight[]; .id != "local-mate/ledger-task")
  and any(.decisions_open[]; .id == "local-mate/mate-hold")
' >/dev/null || fail "Bearings reported stale child work or hid the durable captain hold"
unlink "$LOCAL_PARENT/state/local-mate.meta"
local_parent_snapshot | jq -e '
  all(.tasks[]; .id != "local-mate")
  and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "active_child_work"
    and .provenance.summary_valid == true
    and any(.active_children[]; .id == "ledger-task" and .state == "working"))
' >/dev/null || fail "a registry-only mate lost its validated legacy ledger state"
mv "$TMP_ROOT/before-incomplete-mate.meta" "$LOCAL_PARENT/state/local-mate.meta"

for diagnostic in '"unstructured current backlog row"' '42'; do
  case "$diagnostic" in 42) detail='unknown reason' ;; *) detail='unstructured current backlog row' ;; esac
  jq --argjson reason "$diagnostic" \
    '.valid = false | .invalidity = {kind:"unstructured_current",ids:[]} | .reason = $reason' \
    "$TMP_ROOT/valid-inventory-ledger.json" > "$LOCAL_MATE/state/home-summary.json"
  local_parent_snapshot | jq -e --arg detail "$detail" '
  any(.secondmate_current.records[]; . as $record | .id == "local-mate" and .current.state == "unknown"
    and .current.reason == ("structured home state invalid: " + $detail)
    and .invalidity.kind == "unstructured_current" and .reconcile_inventory == null
    and .queued == [] and .holds == [] and .decisions_open == []
    and all(["active_children","queued","holds","decisions_open"][]; . as $surface
      | any($record.omitted[]; .surface == $surface and .count == null) and $record.counts[$surface] == null)
    and any(.landed[]; .id == "landed-before-launch"))
  ' >/dev/null || fail "an invalid historical backlog supplied actionable inventory or lost landed history"
done
jq '.counts.decisions_open = null
  | .omitted += [{surface:"decisions_open",count:null}]' \
  "$LOCAL_MATE/state/home-summary.json" > "$TMP_ROOT/local-ledger-unavailable-decisions.json"
mv "$TMP_ROOT/local-ledger-unavailable-decisions.json" "$LOCAL_MATE/state/home-summary.json"
local_parent_snapshot | jq -e '
  any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
    and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
    and any(.landed[]; .id == "landed-before-launch"))
' >/dev/null || fail "an invalid historical ledger lost the decision-history omission or landed history"
mv "$LOCAL_PARENT/state/local-mate.meta" "$TMP_ROOT/before-invalid-reason.meta"
local_parent_snapshot | jq -e '
  any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
    and .current.reason == "structured home state invalid: unknown reason" and .queued == []
    and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
    and .counts.queued == null and .landed == [] and .counts.landed == null)
  and all(.secondmate_landed.records[]; .home_id != "local-mate")
' >/dev/null || fail "a rejected registry-only ledger lost its diagnostic or supplied landed history"
mv "$TMP_ROOT/before-invalid-reason.meta" "$LOCAL_PARENT/state/local-mate.meta"

mv "$LOCAL_MATE/data/backlog.md" "$TMP_ROOT/mate-backlog.md"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_MATE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" "$WRITER" \
  || fail "the secondmate could not publish with a missing backlog"
local_parent_snapshot | jq -e '
  any(.secondmate_current.records[]; . as $mate | .id == "local-mate" and .current.state == "unknown"
    and .invalidity.kind == "missing_backlog" and .landed == []
    and all(["queued","holds","decisions_open","landed"][]; . as $surface
      | any($mate.omitted[]; .surface == $surface and .count == null) and $mate.counts[$surface] == null))
' >/dev/null || fail "Fleet reported the missing secondmate backlog as empty"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
    . as $bearings
    | all(["queued","holds","decisions_open","landed"][]; . as $surface
      | any($bearings.omitted[]; .surface == ("secondmate local-mate " + $surface + " inventory unavailable")))
  ' >/dev/null || fail "Bearings hid unavailable backlog inventory"
mv "$TMP_ROOT/mate-backlog.md" "$LOCAL_MATE/data/backlog.md"

printf 'working [key=fixture]: recorded work observation\n' > "$LOCAL_PARENT/state/local-mate.status"
for refusal in missing oversized malformed; do
  max_bytes=262144
  expected='structured home ledger is missing, unreadable, or invalid'
  case "$refusal" in
    missing) unlink "$LOCAL_MATE/state/home-summary.json" ;;
    oversized)
      cp "$TMP_ROOT/valid-inventory-ledger.json" "$LOCAL_MATE/state/home-summary.json"
      max_bytes=128
      expected='structured home ledger exceeded byte limit'
      ;;
    malformed) printf '[]\n' > "$LOCAL_MATE/state/home-summary.json" ;;
  esac
  FM_TEST_MATE_CAPTURE_MARK="$TMP_ROOT/refused-ledger-capture" FM_SNAPSHOT_SECONDMATE_MAX_BYTES="$max_bytes" \
    local_parent_snapshot | jq -e --arg expected "$expected" '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == true)
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .current.reason == $expected and .provenance.selected == "parent-event-fallback"
      and .counts == {active_children:null,endpoints:null,decisions_open:null,holds:null,queued:null,landed:null}
      and ([.omitted[] | select(.count == null) | .surface] | sort)
        == ["active_children","decisions_open","endpoints","holds","landed","queued"]
      and .terminal_evidence.captured == false and .terminal_evidence.reason == $expected)
  ' >/dev/null || fail "a $refusal local ledger did not preserve its refusal"
done
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_MATE_COMMAND=codex \
  FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" FM_TEST_MATE_HOME="$LOCAL_MATE" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
  ([.omitted[].surface | select(startswith("secondmate local-mate ") and endswith(" inventory unavailable"))] | length) == 6
' >/dev/null || fail "Bearings did not disclose all six unavailable inventory surfaces for a refused ledger"
for damage in '.counts.holds = "2"' '.omitted += [{surface:"queued",count:"2"}]' \
  '.queued[0] = "invalid row"' '.landed[0].completion = "merged"' \
  'del(.decisions_open[0].id)' '.holds[0].id = ""' '.landed[0].id = false' \
  '.queued[0].blockers = [{title:"Missing blocker identity"}]'; do
  jq "$damage" "$TMP_ROOT/valid-inventory-ledger.json" > "$LOCAL_MATE/state/home-summary.json"
  malformed_snapshot=$(FM_TEST_MATE_CAPTURE_MARK="$TMP_ROOT/refused-ledger-capture" local_parent_snapshot) \
    || fail "a malformed child ledger aborted the fleet snapshot"
  printf '%s\n' "$malformed_snapshot" | jq -e '
    any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and (.current.reason | contains("missing, unreadable, or invalid"))
      and .provenance.selected == "parent-event-fallback" and .queued == []
      and .terminal_evidence.captured == false and .terminal_evidence.reason == .current.reason)
  ' >/dev/null || fail "a malformed local ledger bypassed the per-home fallback"
done
[ ! -e "$TMP_ROOT/refused-ledger-capture" ] || fail "a refused historical ledger authorized a terminal capture"
printf 'resolved [key=fixture]: decision closed\n' > "$LOCAL_PARENT/state/local-mate.status"
for damage in '.unresolved_blocker_ids = "broken"' '.id = null'; do
  jq ".queued[] |= (if .id == \"mate-queued\" then $damage else . end)" \
    "$TMP_ROOT/valid-inventory-ledger.json" > "$LOCAL_MATE/state/home-summary.json"
  PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEST_MATE_COMMAND=codex FM_PROC_ROOT_OVERRIDE="$LOCAL_PROC" FM_TEST_MATE_HOME="$LOCAL_MATE" \
    FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$ROOT/bin/fm-bearings-snapshot.sh" --json \
    | jq -e '
      any(.secondmates[]; .id == "local-mate" and .state == "unknown"
        and (.reason | contains("missing, unreadable, or invalid")))
      and all(.gates[]; .owner != "local-mate")
    ' >/dev/null || fail "Bearings did not isolate malformed queue evidence to its child ledger"
done
mv "$TMP_ROOT/valid-inventory-ledger.json" "$LOCAL_MATE/state/home-summary.json"

old_generation="s$((EPOCH_ONE - 1)).1001.1"
new_generation="s$EPOCH_TWO.1001.1"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mate_state=$(read_local_mate)
assert_contains "$mate_state" 'state: unknown · source: none' \
  "direct read withholds a receipt without launch proof"
publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "parent refresh after relaunch did not publish"
jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
  and any(.endpoints[]; .id == "local-mate" and .state == "unknown" and .endpoint.agent_alive == "alive")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "parent accepted a ledger without launch proof"
local_parent_snapshot | jq -e '
  any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
    and .reconcile_inventory == null and .active_children == [] and .endpoints == [])
  and any(.secondmate_landed.records[]; .home_id == "local-mate" and .id == "landed-before-launch")
' >/dev/null || fail "fleet accepted a ledger without launch proof or dropped landed history"
resampled_meta="$TMP_ROOT/relaunched-mate.meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
mate_state=$(FM_TEST_MATE_PID=1000 FM_TEST_MATE_RELAUNCH_META="$resampled_meta" read_local_mate)
[ ! -e "$resampled_meta" ] || fail "the mate did not relaunch during the direct endpoint probe"
assert_contains "$mate_state" 'state: unknown · source: none · task generation changed during state read' \
  "direct read must discard the old shell-only endpoint observation after relaunch"

record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
FM_TEST_MATE_RELAUNCH_META="$resampled_meta" local_parent_snapshot | jq -e --arg old "$old_generation" '
  any(.tasks[]; .id == "local-mate" and .spawn_gen == $old and .current_state.state == "unknown"
    and .endpoint.exists == null)
  and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
    and .reconcile_inventory == null and .active_children == [] and .endpoints == [])
  and any(.secondmate_landed.records[]; .home_id == "local-mate" and .id == "landed-before-launch")
' >/dev/null || fail "fleet published current evidence from the superseded sample or dropped landed history"
[ ! -e "$resampled_meta" ] || fail "the mate did not relaunch during the task probe"

late_probe_bin="$TMP_ROOT/late-probe-bin"
mkdir "$late_probe_bin"
cat > "$late_probe_bin/head" <<'SH'
#!/usr/bin/env bash
if [ "${*: -1}" = "${FM_TEST_MATE_LATE_LEDGER:-$FM_TEST_MATE_HOME/state/home-summary.json}" ] \
  && [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ] && [ -f "$FM_TEST_MATE_LATE_META" ]; then
  mv "$FM_TEST_MATE_LATE_META" "$FM_HOME/state/local-mate.meta" || exit 1
fi
exec "$FM_TEST_REAL_HEAD" "$@"
SH
chmod +x "$late_probe_bin/head"
real_head=$(command -v head)
cp "$LOCAL_PARENT/state/local-mate.status" "$TMP_ROOT/before-late-relaunch-status"
printf '%s\n' 'needs-decision [key=old]: Choose a release' \
  'working [key=old-pr]: Publishing https://github.com/example/fixture/pull/12' \
  > "$LOCAL_PARENT/state/local-mate.status"
mkdir -p "$LOCAL_PARENT/data/local-mate"
printf '%s\n' 'Report from selected generation' > "$LOCAL_PARENT/data/local-mate/report.md"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
FM_SNAPSHOT_PARENT_ACTIVITY_LINES=1 local_parent_snapshot | jq -e '
  any(.tasks[]; .id == "local-mate" and .pr.source == "status_event" and .paths.report.present
    and .hints.pending_decision and .paths.status_log.present)
  and any(.scout_reports[]; .id == "local-mate")
  and any(.secondmate_current.records[]; .id == "local-mate"
    and .parent_event.activity_scan.input_truncated and (.parent_event.open_activities | length) == 1)
' >/dev/null || fail "the selected task did not expose the mutable evidence before relaunch"
for prior_generation in absent "$old_generation"; do
  record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
  mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
  if [ "$prior_generation" != absent ]; then
    record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$prior_generation"
  fi
  PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_MATE_LATE_META="$resampled_meta" \
    FM_SNAPSHOT_PARENT_ACTIVITY_LINES=1 local_parent_snapshot | jq -e --arg prior "$prior_generation" \
      --arg report "$LOCAL_PARENT/data/local-mate/report.md" '
      ([.tasks[] | select(.id == "local-mate")] as $tasks
      | if $prior == "absent" then $tasks == [] else
        any($tasks[]; .spawn_gen == $prior and .current_state.state == "unknown"
          and .current_state.source == "none" and .endpoint.exists == null
          and .pr == {url:null,source:"absent"}
          and .paths.status_log.present == false and .paths.status_log.last_event == {state:"",note:"",raw:""}
          and .paths.report.present == false and .hints.scout_report_present == false
          and .hints.open_decisions == [] and .hints.last_event_text == "") end)
      and any(.scout_reports[]; .id == "local-mate" and .path == $report and .kind == "scout")
      and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
        and .reconcile_inventory == null and .active_children == [] and .endpoints == []
        and .parent_event.raw == "" and .parent_event.note == "" and .parent_event.age_seconds == null
        and .parent_event.open_activities == [] and .parent_event.open_decisions == []
        and (.parent_event.activity_scan | .available == false and .input_truncated == false
          and .retained_truncated == false and .reasons == ["read_failed"]
          and .records == [] and .lines_in_window == 0 and .records_in_window == 0)
        and any(.decisions_open[]; .id == "mate-hold" and .source == "backlog")
        and any(.holds[]; .id == "mate-hold" and .source == "backlog")
        and any(.queued[]; .id == "mate-queued") and .counts.queued == 2)
      and any(.secondmate_landed.records[]; .home_id == "local-mate" and .id == "landed-before-launch")
    ' >/dev/null || fail "fleet did not withhold superseded evidence for $prior_generation"
  [ ! -e "$resampled_meta" ] || fail "the mate did not launch during fleet ledger acquisition"
done

later_mate="$TMP_ROOT/zz-later-mate"
mkdir -p "$later_mate"/{bin,state,data,config,projects}
later_mate=$(cd "$later_mate" && pwd -P)
printf '# Firstmate fixture\n' > "$later_mate/AGENTS.md"
printf 'zz-later-mate\n' > "$later_mate/.fm-secondmate-home"
jq --arg home "$later_mate" '.home = $home' "$LOCAL_MATE/state/home-summary.json" > "$later_mate/state/home-summary.json"
initial_registry=$(cat "$LOCAL_PARENT/data/secondmates.md")
printf -- '- zz-later-mate - Fixture (home: %s; scope: local fixture; projects: firstmate; added 2026-08-28)\n' \
  "$later_mate" >> "$LOCAL_PARENT/data/secondmates.md"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation" "pr=https://github.com/example/fixture/pull/34"
PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_MATE_LATE_META="$resampled_meta" \
  FM_TEST_MATE_LATE_LEDGER="$later_mate/state/home-summary.json" local_parent_snapshot | jq -e '
    any(.secondmate_current.records[]; .id == "zz-later-mate" and .current.state == "captain_decision")
    and any(.tasks[]; .id == "local-mate" and .current_state.state == "unknown" and .endpoint.exists == null
      and .pr == {url:"https://github.com/example/fixture/pull/34",source:"meta"}
      and .paths.report.present == false and .paths.status_log.present == false)
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .reconcile_inventory == null and .endpoints == [] and .terminal_evidence.captured == false
      and .counts.active_children == null and .counts.endpoints == null
      and [.decisions_open[] | [.id,.source]] == [["mate-hold","backlog"]]
      and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:1})
      and [.holds[] | [.id,.source]] == [["mate-hold","backlog"]]
      and .counts.holds == null and any(.omitted[]; . == {surface:"holds",count:1})
      and .provenance.selected == "structured-home" and .provenance.summary_source == "local-ledger"
      and .freshness.status == "stale" and .freshness.age_seconds != null)
    and any(.secondmate_landed.records[]; .home_id == "local-mate" and .id == "landed-before-launch")
  ' >/dev/null || fail "fleet reused a mate sample superseded during the next ledger read"
[ ! -e "$resampled_meta" ] || fail "the mate did not relaunch during the later ledger read"

archived_meta="$TMP_ROOT/archived-mate.meta"
cp "$LOCAL_PARENT/state/local-mate.meta" "$archived_meta"
ln -s "$archived_meta" "$resampled_meta"
PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_MATE_LATE_META="$resampled_meta" \
  FM_TEST_MATE_LATE_LEDGER="$later_mate/state/home-summary.json" local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .kind == null and .endpoint.target == null and .endpoint.exists == null
      and .current_state.detail == "task metadata is not a regular file")
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .current.reason == "task metadata is not a regular file" and .active_children == [] and .endpoints == []
      and .terminal_evidence.captured == false and .terminal_evidence.reason == .current.reason)
  ' >/dev/null || fail "Fleet retained an observation after the live record became a symlink"
[ -L "$LOCAL_PARENT/state/local-mate.meta" ] || fail "the fixture did not replace the record with a symlink"
FM_TEST_MATE_PS_MARK="$TMP_ROOT/symlink-mate-process" local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .kind == null and .endpoint.target == null
      and .endpoint.exists == null and .current_state.state == "unknown"
      and .paths.status_log.available == false
      and .current_state.detail == "task metadata is not a regular file")
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .current.reason == "task metadata is not a regular file" and .active_children == [] and .endpoints == []
      and .parent_event.activity_scan.available == false
      and .terminal_evidence.captured == false and .terminal_evidence.reason == .current.reason)
    and .main_inventory.valid and .main_inventory.unowned_current == []
    and .main_inventory.refused_metadata == []
  ' >/dev/null || fail "Fleet lost the unavailable task or followed symlinked metadata"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$ROOT/bin/fm-bearings-snapshot.sh" --json --fields endpoints | jq -e '
    any(.endpoints[]; .id == "local-mate" and .exists == null and .agent == "unknown")
    and any(.secondmates[]; .id == "local-mate" and .state == "unknown"
      and .reason == "task metadata is not a regular file")
    and all(.in_flight[]; .id != "local-mate")
    and all(.reports[]; .id != "local-mate")
    and all(.gates[]; .id != "(main-inventory)")
  ' >/dev/null || fail "Bearings treated refused metadata as a live worker or lost its endpoint diagnostic"
cp "$LOCAL_PARENT/data/secondmates.md" "$TMP_ROOT/before-refused-mate-cap-registry"
printf -- '- aa-first-mate - Fixture (home: %s; scope: local fixture; projects: firstmate; added 2026-08-28)\n' \
  "$later_mate" >> "$LOCAL_PARENT/data/secondmates.md"
FM_SNAPSHOT_SECONDMATES=1 local_parent_snapshot | jq -e '
  all(.secondmate_current.records[]; .id != "local-mate")
  and .secondmate_current.truncated > 0 and (.main_inventory.valid | not)
  and .main_inventory.refused_metadata == ["local-mate"]
' >/dev/null || fail "the fleet cap suppressed the only refused mate diagnostic"
for cap in fleet bearings; do
  fleet_cap=20 bearings_cap=20
  case "$cap" in fleet) fleet_cap=1 ;; bearings) bearings_cap=1 ;; esac
  PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
    FM_SNAPSHOT_SECONDMATES="$fleet_cap" FM_BEARINGS_SECONDMATES="$bearings_cap" \
    FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
    "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
      all(.secondmates[]; .id != "local-mate")
      and all(.in_flight[]; .id != "local-mate")
      and any(.unhealthy_endpoints[]; .id == "local-mate" and .exists == null and .agent == "unknown"
        and .reason == "task metadata is not a regular file")
    ' >/dev/null || fail "the $cap cap hid the refused mate diagnostic in Bearings"
done
mv "$TMP_ROOT/before-refused-mate-cap-registry" "$LOCAL_PARENT/data/secondmates.md"
FM_TEST_MATE_PS_MARK="$TMP_ROOT/symlink-mate-process" publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
  || fail "refused metadata prevented the writer from publishing an unavailable summary"
jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["local-mate"]}
  and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
    and .endpoint.exists == null and .endpoint.agent_alive == "unknown")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "the writer omitted a child with refused metadata"
mate_state=$(FM_TEST_MATE_PS_MARK="$TMP_ROOT/symlink-mate-process" read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · task metadata is not a regular file' ] \
  || fail "standalone crew-state did not refuse a symlinked task record"
[ ! -e "$TMP_ROOT/symlink-mate-process" ] || fail "symlinked task metadata authorized a process inspection"
mv "$archived_meta" "$LOCAL_PARENT/state/local-mate.meta"

cp "$LOCAL_PARENT/data/backlog.md" "$TMP_ROOT/before-refused-worker-backlog"
cat > "$LOCAL_PARENT/data/backlog.md" <<'MD'
## In flight
- [ ] refused-worker - Tracked ship (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
MD
ln -s "$TMP_ROOT/missing-refused-worker.meta" "$LOCAL_PARENT/state/refused-worker.meta"
printf '%s\n' 'needs-decision [key=release]: choose a release date' > "$LOCAL_PARENT/state/refused-worker.status"
local_parent_snapshot | jq -e '
  any(.tasks[]; .id == "refused-worker" and .kind == null and .current_state.state == "unknown"
    and .paths.status_log.available == false and .paths.status_log.last_event.raw == "")
  and (.main_inventory.valid | not)
  and .main_inventory.orphan_in_flight == ["refused-worker"]
  and .main_inventory.refused_metadata == []
' >/dev/null || fail "refused worker metadata covered an in-flight inventory gap"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" \
  FM_TEST_MATE_MISSING=1 FM_BEARINGS_UNHEALTHY=1 \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
    [.unhealthy_endpoints[].id] == ["local-mate"] and .unhealthy_endpoints[0].exists == false
    and all(.in_flight[]; .id != "refused-worker")
    and any(.gates[]; .id == "(main-inventory)"
      and (.title | contains("in-flight backlog item has no child metadata")
        and contains("task metadata is not a regular file for refused-worker")))
    and any(.omitted[]; .surface == "unhealthy_endpoints showing 1 of 2" and .reveal == "--all-unhealthy")
  ' >/dev/null || fail "the endpoint cap hid the refused worker from the Bearings inventory diagnostic"
publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "refused worker metadata prevented summary publication"
jq -e '(.valid | not) and .invalidity == {kind:"orphan_in_flight",ids:["refused-worker"]}
  and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
  and all(.decisions_open[]; .id != "refused-worker")
  and any(.endpoints[]; .id == "refused-worker" and .state == "unknown" and .endpoint.exists == null)' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "the writer treated refused worker metadata as usable"
sed '/^- \[ \] refused-worker /s/$/ (hold: captain choice pending) (hold-kind: captain)/' \
  "$LOCAL_PARENT/data/backlog.md" > "$TMP_ROOT/held-refused-worker-backlog"
mv "$TMP_ROOT/held-refused-worker-backlog" "$LOCAL_PARENT/data/backlog.md"
local_parent_snapshot | jq -e '
  any(.backlog.records[]; .id == "refused-worker" and .state == "in_flight" and .requires_child_metadata == false)
  and (.main_inventory.valid | not)
  and .main_inventory.orphan_in_flight == [] and .main_inventory.refused_metadata == ["refused-worker"]
' >/dev/null || fail "an in-flight hold hid the refused metadata without an orphan warning"
sed '/^- \[ \] refused-worker /d' "$LOCAL_PARENT/data/backlog.md" > "$TMP_ROOT/no-refused-worker-backlog"
mv "$TMP_ROOT/no-refused-worker-backlog" "$LOCAL_PARENT/data/backlog.md"
local_parent_snapshot | jq -e '
  (.main_inventory.valid | not)
  and .main_inventory.refused_metadata == ["refused-worker"]
  and .main_inventory.orphan_in_flight == [] and .main_inventory.unowned_current == []
  and any(.tasks[]; .id == "refused-worker" and .kind == null and .endpoint.exists == null)
' >/dev/null || fail "Fleet omitted refused metadata without an in-flight owner"
PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_MATE_MISSING=1 \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
    all(.in_flight[]; .id != "refused-worker")
    and .unhealthy_endpoints[0].id == "local-mate" and .unhealthy_endpoints[0].exists == false
    and (.unhealthy_endpoints[0] | has("reason") and .reason == null)
    and any(.unhealthy_endpoints[]; .id == "refused-worker" and .exists == null and .agent == "unknown"
      and .reason == "task metadata is not a regular file")
    and any(.gates[]; .id == "(main-inventory)" and (.title | contains("refused-worker")))
    and any(.omitted[]; .surface == "main status decision history unavailable")
  ' >/dev/null || fail "Bearings hid the unresolved metadata diagnostic or invented a live worker"
refused_bearings=$(PATH="$FAKEBIN:$PATH" FM_HOME="$LOCAL_PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_MATE_MISSING=1 \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$ROOT/bin/fm-bearings-snapshot.sh")
assert_contains "$refused_bearings" 'unhealthy_endpoints[2]{id,backend,target,exists,agent,reason}:' \
  "default Bearings includes the reason column after an ordinary endpoint"
assert_contains "$refused_bearings" 'refused-worker,unknown,"-",null,unknown,task metadata is not a regular file' \
  "default Bearings preserves the refused endpoint reason"
publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "unowned refused metadata prevented summary publication"
jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
  and (.invalidity.ids | index("refused-worker") != null)
  and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
  and all(.decisions_open[]; .id != "refused-worker")
  and any(.endpoints[]; .id == "refused-worker" and .state == "unknown" and .endpoint.exists == null)' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "the writer lost the refused child invalidity"
unlink "$LOCAL_PARENT/state/refused-worker.meta"
unlink "$LOCAL_PARENT/state/refused-worker.status"
mv "$TMP_ROOT/before-refused-worker-backlog" "$LOCAL_PARENT/data/backlog.md"

mv "$LOCAL_MATE/state/home-summary.json" "$TMP_ROOT/before-legacy-ledger-race.json"
jq '.counts.holds = "2"' "$TMP_ROOT/before-legacy-ledger-race.json" > "$LOCAL_MATE/state/home-summary.json"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
local_parent_snapshot | jq -e '
    any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "captain_decision"
      and .provenance.summary_source == "local-ledger" and .counts.holds == "2")
  ' >/dev/null || fail "durable-only validation rejected a baseline local ledger"
PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_MATE_LATE_META="$resampled_meta" \
  FM_TEST_MATE_LATE_LEDGER="$later_mate/state/home-summary.json" local_parent_snapshot | jq -e '
    any(.secondmate_current.records[]; .id == "local-mate"
      and .current == {state:"unknown",reason:"task generation changed during snapshot"}
      and .provenance.selected == "unknown" and .reconcile_inventory == null
      and .counts == {active_children:null,endpoints:null,decisions_open:null,holds:null,queued:null,landed:null}
      and .holds == [] and .queued == [] and .landed == [])
    and any(.secondmate_current.records[]; .id == "zz-later-mate" and .current.state == "captain_decision")
  ' >/dev/null || fail "late generation downgrade projected unusable inventory from a baseline ledger"
[ ! -e "$resampled_meta" ] || fail "the mate did not launch during the baseline ledger race"
mv "$TMP_ROOT/before-legacy-ledger-race.json" "$LOCAL_MATE/state/home-summary.json"

mv "$LOCAL_MATE/state/home-summary.json" "$TMP_ROOT/before-fallback-race.json"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
local_parent_snapshot | jq -e '
    any(.secondmate_current.records[]; .id == "local-mate"
      and .provenance.selected == "parent-event-fallback" and .freshness.status == "historical-event"
      and .freshness.age_seconds != null and .parent_event.note != "")
  ' >/dev/null || fail "the fixture did not select a historical parent event without a ledger"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_MATE_LATE_META="$resampled_meta" \
  FM_TEST_MATE_LATE_LEDGER="$later_mate/state/home-summary.json" local_parent_snapshot | jq -e '
    any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and .current.reason == "task generation changed during snapshot"
      and .counts == {active_children:null,endpoints:null,decisions_open:null,holds:null,queued:null,landed:null}
      and .parent_event.raw == "" and .provenance.selected == "unknown"
      and .freshness.status == "unknown" and .freshness.age_seconds == null)
  ' >/dev/null || fail "the fleet retained provenance or age from a superseded parent event"
[ ! -e "$resampled_meta" ] || fail "the mate did not relaunch during the fallback observation"
mv "$TMP_ROOT/before-fallback-race.json" "$LOCAL_MATE/state/home-summary.json"
printf '%s\n' "$initial_registry" > "$LOCAL_PARENT/data/secondmates.md"
mv "$TMP_ROOT/before-late-relaunch-status" "$LOCAL_PARENT/state/local-mate.status"
unlink "$LOCAL_PARENT/data/local-mate/report.md"

cat > "$late_probe_bin/jq" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_READ_BACKLOG:-}" ] && [ "${3:-}" = path ] \
  && [ "${4:-}" = "$FM_HOME/data/backlog.md" ]; then
  reads=0
  if [ -f "$FM_TEST_READ_BACKLOG" ]; then
    IFS= read -r reads < "$FM_TEST_READ_BACKLOG" || exit 1
  fi
  reads=$((reads + 1))
  printf '%s\n' "$reads" > "$FM_TEST_READ_BACKLOG"
  if [ "$reads" = "${FM_TEST_BACKLOG_RELAUNCH_READ:-2}" ]; then
    if [ -f "${FM_TEST_BACKLOG_REPLACEMENT:-}" ]; then
      mv -- "$FM_TEST_BACKLOG_REPLACEMENT" "$4" || exit 1
      "$FM_TEST_REAL_JQ" "$@" > "$FM_TEST_BACKLOG_OLD_PARSE" || exit 1
      exec cat "$FM_TEST_BACKLOG_OLD_PARSE"
    fi
    if [ -f "${FM_TEST_BACKLOG_RELAUNCH_META:-}" ] || [ -d "${FM_TEST_BACKLOG_RELAUNCH_META:-}" ]; then
      live_meta="$FM_HOME/state/${FM_TEST_LATE_TASK_ID:-local-mate}.meta"
      if [ -d "$FM_TEST_BACKLOG_RELAUNCH_META" ]; then unlink "$live_meta" || exit 1; fi
      mv "$FM_TEST_BACKLOG_RELAUNCH_META" "$live_meta" || exit 1
    fi
    if [ -n "${FM_TEST_FINAL_BACKLOG_DELAY:-}" ]; then sleep "$FM_TEST_FINAL_BACKLOG_DELAY"; fi
  fi
fi
exec "$FM_TEST_REAL_JQ" "$@"
SH
chmod +x "$late_probe_bin/jq"
real_jq=$(command -v jq)
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" \
  FM_TEST_BACKLOG_RELAUNCH_META="$resampled_meta" FM_TEST_READ_BACKLOG="$TMP_ROOT/first-backlog-read" \
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "late relaunch prevented summary publication"
[ ! -e "$resampled_meta" ] || fail "the mate did not relaunch during the summary's trailing backlog read"
jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
  and any(.endpoints[]; .id == "local-mate" and .state == "unknown" and .source == "none"
    and .endpoint.exists == null and .endpoint.agent_alive == "unknown")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "home summary published a superseded endpoint"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"

cp "$LOCAL_PARENT/data/backlog.md" "$TMP_ROOT/before-watch-backlog"
cat > "$LOCAL_PARENT/data/backlog.md" <<'MD'
## In flight
- [ ] watch - Standing check (repo: firstmate) (kind: watch)

## Queued

## Done
MD
printf '#!/usr/bin/env bash\nexit 0\n' > "$LOCAL_PARENT/state/watch.check.sh"
chmod 700 "$LOCAL_PARENT/state/watch.check.sh"
FM_HOME="$LOCAL_PARENT" "$ROOT/bin/fm-check-register.sh" watch >/dev/null || fail "cannot register the late check fixture"
real_hash=$(command -v shasum || command -v sha256sum)
cat > "$late_probe_bin/${real_hash##*/}" <<'SH'
#!/usr/bin/env bash
if [ "${*: -1}" = "$FM_HOME/state/watch.check.sh" ] && [ -f "$FM_TEST_MATE_LATE_META" ]; then
  mv "$FM_TEST_MATE_LATE_META" "$FM_HOME/state/${FM_TEST_LATE_TASK_ID:-local-mate}.meta" || exit 1
fi
if [ "${*: -1}" = "$FM_HOME/state/watch.check.sh" ] && [ -n "${FM_TEST_CHECK_NEXT_HEAD:-}" ] \
  && [ "$(git -C "$FM_TEST_CHECK_WORKTREE" rev-parse HEAD)" = "$FM_TEST_ACTIVE_RUN_HEAD" ]; then
  git -C "$FM_TEST_CHECK_WORKTREE" update-ref HEAD "$FM_TEST_CHECK_NEXT_HEAD" "$FM_TEST_ACTIVE_RUN_HEAD" || exit 1
fi
if [ "${*: -1}" = "$FM_HOME/state/watch.check.sh" ] && [ -n "${FM_TEST_FINAL_CHECKOUT_TRIGGER:-}" ]; then
  : > "$FM_TEST_FINAL_CHECKOUT_TRIGGER"
fi
exec "$FM_TEST_REAL_HASH" "$@"
SH
chmod +x "$late_probe_bin/${real_hash##*/}"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$new_generation"
mv "$LOCAL_PARENT/state/local-mate.meta" "$resampled_meta"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"
PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" \
  FM_TEST_REAL_HASH="$real_hash" FM_TEST_MATE_LATE_META="$resampled_meta" \
  FM_TEST_MATE_LATE_LEDGER="$TMP_ROOT/no-trigger-ledger" \
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "relaunch during check validation prevented publication"
[ ! -e "$resampled_meta" ] || fail "the mate did not relaunch during the registered check hash"
jq -e '.invalidity == {kind:"child_current_unavailable",ids:["local-mate"]}
  and any(.endpoints[]; .id == "local-mate" and .endpoint.exists == null and .endpoint.agent_alive == "unknown")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "home summary kept an endpoint superseded during check validation"
mv "$TMP_ROOT/before-watch-backlog" "$LOCAL_PARENT/data/backlog.md"
record_local_mate "worktree=$LOCAL_MATE" "spawn_gen=$old_generation"

local_registry="$LOCAL_PARENT/data/secondmates.md"
registry_line=$(cat "$local_registry")
for registry_case in missing foreign; do
  if [ "$registry_case" = missing ]; then
    : > "$local_registry"
  else
    printf -- '- local-mate - Other route (home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' \
      "$later_mate" > "$local_registry"
  fi
  unbound_process="$TMP_ROOT/unbound-$registry_case-process"
  mate_state=$(FM_TEST_MATE_PS_MARK="$unbound_process" read_local_mate)
  assert_contains "$mate_state" 'state: unknown · source: none' "direct read with a $registry_case registry binding"
  FM_TEST_MATE_PS_MARK="$unbound_process" local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == true and .endpoint.agent_alive == "unknown")
  ' >/dev/null || fail "fleet trusted a process without its registered home"
  [ ! -e "$unbound_process" ] || fail "a $registry_case registry binding authorized a process inspection"
done
printf '%s\n' "$registry_line" > "$local_registry"
registry_bytes=$(LC_ALL=C wc -c < "$local_registry")
FM_SNAPSHOT_REGISTRY_BYTES="$((registry_bytes))" local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.agent_alive == "alive")
  ' >/dev/null || fail "fleet rejected a registry exactly at the byte limit"
printf '# prose beyond the first complete route\n' >> "$local_registry"
FM_TEST_MATE_PS_MARK="$TMP_ROOT/oversized-registry-process" \
  FM_SNAPSHOT_REGISTRY_BYTES="$((registry_bytes + 1))" local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .current_state.state == "unknown"
      and .current_state.source == "none" and .endpoint.agent_alive == "unknown")
    and any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "unknown"
      and (.current.reason | contains("cannot verify a unique local route"))
      and .provenance.summary_source == null and .queued == [])
    and (.secondmate_current.registry.reasons | index("byte_limit") != null)
  ' >/dev/null || fail "Fleet projected a local ledger without proof of a unique route"
[ ! -e "$TMP_ROOT/oversized-registry-process" ] || fail "an oversized registry authorized a process inspection"
mate_state=$(FM_TEST_MATE_PS_MARK="$TMP_ROOT/oversized-direct-registry-process" \
  FM_SNAPSHOT_REGISTRY_BYTES="$((registry_bytes + 1))" read_local_mate)
assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available' \
  "the direct read keeps an unbound receipt unknown"
[ ! -e "$TMP_ROOT/oversized-direct-registry-process" ] || fail "an oversized registry authorized a direct process inspection"
mv "$LOCAL_PARENT/state/local-mate.meta" "$TMP_ROOT/before-registry-cap.meta"
for termination in newline eof blank; do
  case "$termination" in
    newline) printf '%s\n' "$registry_line"; max_lines=1 ;;
    eof) printf '%s' "$registry_line"; max_lines=1 ;;
    blank) printf '%s\n\n' "$registry_line"; max_lines=2 ;;
  esac > "$local_registry"
  max_bytes=$(LC_ALL=C wc -c < "$local_registry")
  FM_SNAPSHOT_REGISTRY_BYTES="$((max_bytes))" FM_SNAPSHOT_REGISTRY_LINES="$max_lines" \
    local_parent_snapshot | jq -e --argjson lines "$max_lines" '
    any(.secondmate_current.records[]; .id == "local-mate" and .current.state == "captain_decision"
      and .provenance.summary_source == "local-ledger" and any(.queued[]; .id == "mate-queued"))
    and .secondmate_current.registry.complete
    and .secondmate_current.registry.lines_in_window == $lines
  ' >/dev/null || fail "a complete bounded registry lost its baseline local ledger with $termination termination"
done
printf '%s\n' "$registry_line" > "$local_registry"
printf -- '- local-mate - Conflicting route (home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' \
  "$later_mate" >> "$local_registry"
cp "$TMP_ROOT/before-registry-cap.meta" "$resampled_meta"
mv "$LOCAL_PARENT/state/local-mate.status" "$TMP_ROOT/before-registry-cap.status"
printf 'working [key=fixture]: recorded work observation\n' > "$LOCAL_PARENT/state/local-mate.status"
cp "$TMP_ROOT/before-registry-cap.meta" "$LOCAL_PARENT/state/local-mate.meta"
for bound in byte_limit line_limit; do
  case "$bound" in
    byte_limit) max_bytes=$registry_bytes; max_lines=2 ;;
    line_limit) max_bytes=$(LC_ALL=C wc -c < "$local_registry"); max_lines=1 ;;
  esac
  PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" \
    FM_TEST_MATE_LATE_META="$resampled_meta" \
    FM_TEST_MATE_LATE_LEDGER="$LOCAL_MATE/state/home-summary.json" \
    FM_TEST_MATE_CAPTURE_MARK="$TMP_ROOT/refused-route-capture" \
    FM_SNAPSHOT_REGISTRY_BYTES="$((max_bytes))" FM_SNAPSHOT_REGISTRY_LINES="$max_lines" local_parent_snapshot \
    | jq -e --arg bound "$bound" '
      any(.secondmate_current.records[]; .id == "local-mate" and .registered and .current.state == "unknown"
        and (.current.reason | contains("cannot verify a unique local route"))
        and .provenance.summary_source == null and .reconcile_inventory == null
        and .provenance.selected == "parent-event-fallback"
        and .terminal_evidence.captured == false and .terminal_evidence.reason == .current.reason
        and .decisions_open == [] and .holds == [] and .queued == [] and .landed == [])
      and (.secondmate_current.registry.reasons | index($bound) != null)
    ' >/dev/null || fail "an unseen conflicting route authorized local ledger data at $bound"
  [ -f "$resampled_meta" ] || fail "Fleet opened a local ledger before proving a unique route at $bound"
done
printf '# clipped before the local route\n%s\n' "$registry_line" > "$local_registry"
FM_TEST_MATE_CAPTURE_MARK="$TMP_ROOT/refused-route-capture" FM_SNAPSHOT_REGISTRY_LINES=1 \
  local_parent_snapshot | jq -e '
    any(.secondmate_current.records[]; .id == "local-mate" and .registered == null
      and .provenance.selected == "parent-event-fallback"
      and (.current.reason | contains("registry read is incomplete"))
      and .terminal_evidence.captured == false and .terminal_evidence.reason == .current.reason)
  ' >/dev/null || fail "an incomplete registry hiding the tracked route did not preserve its refusal"
[ ! -e "$TMP_ROOT/refused-route-capture" ] || fail "a refused local route authorized a terminal capture"
unlink "$resampled_meta"
mv "$TMP_ROOT/before-registry-cap.meta" "$LOCAL_PARENT/state/local-mate.meta"
mv "$TMP_ROOT/before-registry-cap.status" "$LOCAL_PARENT/state/local-mate.status"
printf '%s\n' "$registry_line" > "$local_registry"

partial_registry_bin="$TMP_ROOT/partial-registry-bin"
mkdir "$partial_registry_bin"
cat > "$partial_registry_bin/head" <<'SH'
#!/usr/bin/env bash
if [ "${*: -1}" = "$FM_TEST_REGISTRY_FILE" ]; then
  "$FM_TEST_REAL_HEAD" -n 1 "$FM_TEST_REGISTRY_FILE"
  touch "$FM_TEST_REGISTRY_FAILED"
  exit 1
fi
exec "$FM_TEST_REAL_HEAD" "$@"
SH
chmod +x "$partial_registry_bin/head"
PATH="$partial_registry_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" \
  FM_TEST_REGISTRY_FILE="$local_registry" FM_TEST_REGISTRY_FAILED="$TMP_ROOT/action-registry-read" \
  read_local_mate action >/dev/null
[ ! -e "$TMP_ROOT/action-registry-read" ] || fail "the local mate action read validated the reporting registry"
mate_state=$(PATH="$partial_registry_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" \
  FM_TEST_REGISTRY_FILE="$local_registry" FM_TEST_REGISTRY_FAILED="$TMP_ROOT/registry-read-failed" \
  FM_TEST_MATE_PS_MARK="$TMP_ROOT/partial-registry-process" \
  read_local_mate)
[ -f "$TMP_ROOT/registry-read-failed" ] || fail "the direct reader did not encounter the registry read failure"
[ ! -e "$TMP_ROOT/partial-registry-process" ] || fail "a partial registry read authorized a process inspection"
assert_contains "$mate_state" 'state: unknown · source: none' \
  "a complete route in the prefix cannot survive a registry producer failure"

record_local_mate "worktree=$LOCAL_MATE"
validator_tmp="$TMP_ROOT/validator-tmp"
mkdir "$validator_tmp"
cat > "$TMP_ROOT/stall-registry.bash" <<'SH'
cd() {
  if [ -n "${FM_BACKEND_HERDR_ENDPOINT_META:-}" ] && [ "${1:-}" = "$FM_TEST_MATE_HOME/." ]; then
    touch "$FM_TEST_REGISTRY_STALL_MARKER"
    sleep 20
  fi
  builtin cd "$@"
}
SH
TMPDIR="$validator_tmp" BASH_ENV="$TMP_ROOT/stall-registry.bash" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_PRESENCE_LOG="$TMP_ROOT/stalled-registry-presence" \
  local_parent_snapshot > "$TMP_ROOT/stalled-registry-snapshot.json" \
  || fail "the snapshot failed when resolving a registered home stalled"
[ -f "$TMP_ROOT/registry-stalled" ] || fail "the snapshot did not reach the stalled registry resolver"
[ "$(cat "$TMP_ROOT/stalled-registry-presence")" = probe ] || fail "Fleet repeated the tmux presence check before reading the registry"
jq -e 'any(.tasks[]; .id == "local-mate" and .endpoint.exists == true and .endpoint.agent_alive == "unknown"
  and .current_state.state == "unknown" and .current_state.source == "none"
  and .current_state.detail == "no current-state source available (endpoint present, agent unverified)")' \
  "$TMP_ROOT/stalled-registry-snapshot.json" >/dev/null \
  || fail "the timed-out registry read lost confirmed endpoint presence or reported a live agent"
if compgen -G "$validator_tmp/fm-secondmate-registry.*" >/dev/null; then
  fail "the timed-out registry read left a private registry copy"
fi

cat > "$TMP_ROOT/stall-unrelated-registry.bash" <<'SH'
cd() {
  if [ "${1:-}" = "$FM_TEST_STALLED_HOME" ]; then
    touch "$FM_TEST_REGISTRY_STALL_MARKER"
    sleep 20
  fi
  builtin cd "$@"
}
SH
printf -- '- zz-later-mate - Unrelated home (home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' \
  "$later_mate" >> "$local_registry"
started=$(date +%s)
mate_state=$(BASH_ENV="$TMP_ROOT/stall-unrelated-registry.bash" FM_TEST_STALLED_HOME="$later_mate" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/direct-registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_PS_MARK="$TMP_ROOT/stalled-direct-registry-process" read_local_mate)
[ -e "$TMP_ROOT/direct-registry-stalled" ] || fail "the standalone reader did not resolve the unrelated home"
[ "$(( $(date +%s) - started ))" -lt 15 ] || fail "the standalone registry read ran past its observation deadline"
[ ! -e "$TMP_ROOT/stalled-direct-registry-process" ] || fail "a timed-out registry read authorized a direct process inspection"
[ "$mate_state" = 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' ] \
  || fail "the standalone registry timeout lost confirmed endpoint presence"
BASH_ENV="$TMP_ROOT/stall-unrelated-registry.bash" FM_TEST_STALLED_HOME="$later_mate" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/fleet-registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_SNAPSHOT_REGISTRY_RECORDS=1 local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == true and .endpoint.agent_alive == "unknown"
      and .current_state.state == "unknown")
  ' >/dev/null || fail "the fleet registry timeout lost confirmed endpoint presence"
[ -e "$TMP_ROOT/fleet-registry-stalled" ] || fail "the fleet fixture did not stall registry resolution"
mate_state=$(BASH_ENV="$TMP_ROOT/stall-unrelated-registry.bash" FM_TEST_STALLED_HOME="$later_mate" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/missing-mate-registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_MISSING=1 read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · backend target gone: fmtest:fm-local-mate' ] \
  || fail "the standalone read lost exact absence when a registry route would stall"
BASH_ENV="$TMP_ROOT/stall-unrelated-registry.bash" FM_TEST_STALLED_HOME="$later_mate" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/missing-mate-registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_MISSING=1 FM_SNAPSHOT_REGISTRY_RECORDS=1 local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == false and .endpoint.agent_alive == "dead"
      and .current_state.state == "unknown" and .current_state.detail == "backend target gone: fmtest:fm-local-mate")
  ' >/dev/null || fail "the fleet read lost exact absence when a registry route would stall"
[ ! -e "$TMP_ROOT/missing-mate-registry-stalled" ] || fail "an absent endpoint triggered registry resolution"
FM_TEST_META_HARNESS='exec' record_local_mate "worktree=$LOCAL_MATE"
mate_state=$(BASH_ENV="$TMP_ROOT/stall-unrelated-registry.bash" FM_TEST_STALLED_HOME="$later_mate" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/raw-mate-registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_PS_MARK="$TMP_ROOT/raw-mate-registry-process" read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' ] \
  || fail "the standalone raw mate read lost confirmed pane presence"
BASH_ENV="$TMP_ROOT/stall-unrelated-registry.bash" FM_TEST_STALLED_HOME="$later_mate" \
  FM_TEST_REGISTRY_STALL_MARKER="$TMP_ROOT/raw-mate-registry-stalled" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_PS_MARK="$TMP_ROOT/raw-mate-registry-process" FM_SNAPSHOT_REGISTRY_RECORDS=1 \
  local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == true and .endpoint.agent_alive == "unknown"
      and .current_state.state == "unknown")
  ' >/dev/null || fail "Fleet lost the raw mate pane presence verdict"
[ ! -e "$TMP_ROOT/raw-mate-registry-stalled" ] || fail "raw mate observation resolved an unrelated registry home"
[ ! -e "$TMP_ROOT/raw-mate-registry-process" ] || fail "raw mate observation inspected a foreground process"
record_local_mate "worktree=$LOCAL_MATE"
printf '%s\n' "$registry_line" > "$local_registry"

pane_error="can't find window: @1"
mate_state=$(FM_TEST_MATE_PANE_ERROR="$pane_error" read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · backend target gone: fmtest:fm-local-mate' ] \
  || fail "the standalone reader lost definitive absence after a successful window inventory"
FM_TEST_MATE_PANE_ERROR="$pane_error" local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == false and .endpoint.agent_alive == "dead")
  ' >/dev/null || fail "the fleet reader lost definitive absence after a successful window inventory"
mate_state=$(FM_TEST_MATE_PANE_ERROR='no current client' read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · backend unreachable (tmux endpoint state unverified)' ] \
  || fail "an inconclusive pane query proved endpoint presence or absence"

tty_error="can't find pane: %1"
mate_state=$(FM_TEST_MATE_TTY_ERROR="$tty_error" read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' ] \
  || fail "the standalone reader treated selected pane loss as loss of a surviving window"
FM_TEST_MATE_TTY_ERROR="$tty_error" publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
  || fail "selected pane loss blocked summary publication"
jq -e '(.valid | not) and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
  and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
  || fail "the parent summary treated selected pane loss as loss of a surviving window"
mate_state=$(FM_TEST_MATE_TTY_ERROR="$tty_error" \
  FM_TEST_MATE_TTY_CLOSE_WINDOW_MARK="$TMP_ROOT/direct-tty-window-closed" read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · backend target gone: fmtest:fm-local-mate' ] \
  || fail "the standalone reader lost definitive window absence during TTY lookup"
FM_TEST_MATE_TTY_ERROR="$tty_error" FM_TEST_MATE_TTY_CLOSE_WINDOW_MARK="$TMP_ROOT/fleet-tty-window-closed" \
  local_parent_snapshot | jq -e '
    any(.tasks[]; .id == "local-mate" and .endpoint.exists == false and .endpoint.agent_alive == "dead"
      and .current_state.detail == "backend target gone: fmtest:fm-local-mate")
  ' >/dev/null || fail "the fleet reader lost definitive window absence during TTY lookup"
mate_state=$(FM_TEST_MATE_TTY_ERROR='no current client' read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · backend unreachable (tmux endpoint state unverified)' ] \
  || fail "the standalone reader treated an inconclusive TTY lookup as an endpoint verdict"

mate_state=$(FM_TEST_MATE_SPLIT=1 FM_TEST_MATE_PS_MARK="$TMP_ROOT/split-mate-process" read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' ] \
  || fail "the standalone read attributed a split window to its active shell"
FM_TEST_MATE_SPLIT=1 FM_TEST_MATE_PS_MARK="$TMP_ROOT/split-mate-process" \
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "a split window blocked summary publication"
jq -e '(.valid | not) and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
  and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
  || fail "the parent summary attributed a split window to its active shell"
[ ! -e "$TMP_ROOT/split-mate-process" ] || fail "a split window authorized a foreground process read"

for pid in 1000 1001; do
  split_mark="$TMP_ROOT/direct-split-after-$pid"
  mate_state=$(FM_TEST_MATE_PID="$pid" FM_TEST_MATE_SPLIT_AFTER_PS_MARK="$split_mark" read_local_mate)
  [ -e "$split_mark" ] || fail "the direct split fixture did not reach the foreground probe"
  [ "$mate_state" = 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' ] \
    || fail "the standalone read published liveness from before the window split"
done
FM_TEST_MATE_PID=1000 FM_TEST_MATE_SPLIT_AFTER_PS_MARK="$TMP_ROOT/parent-split-after-ps" \
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" || fail "an intervening split blocked publication"
[ -e "$TMP_ROOT/parent-split-after-ps" ] || fail "the parent split fixture did not reach the foreground probe"
jq -e '(.valid | not) and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
  and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
  || fail "the parent summary published liveness from before the window split"

for outcome in closed unverified; do
  case "$outcome" in
    closed) expected_exists=false; expected_agent=dead; expected_detail='backend target gone: fmtest:fm-local-mate' ;;
    unverified) expected_exists=null; expected_agent=unknown; expected_detail='backend unreachable (tmux endpoint state unverified)' ;;
  esac
  mate_state=$(FM_TEST_MATE_WINDOW_AFTER_EMPTY_PS="$outcome" \
    FM_TEST_MATE_EMPTY_PS_MARK="$TMP_ROOT/direct-empty-ps-$outcome" read_local_mate)
  [ -e "$TMP_ROOT/direct-empty-ps-$outcome" ] || fail "the standalone reader skipped the empty foreground probe"
  [ "$mate_state" = "state: unknown · source: none · $expected_detail" ] \
    || fail "the standalone reader retained stale presence after a $outcome window check"
  FM_TEST_MATE_WINDOW_AFTER_EMPTY_PS="$outcome" FM_TEST_MATE_EMPTY_PS_MARK="$TMP_ROOT/fleet-empty-ps-$outcome" \
    local_parent_snapshot | jq -e --argjson exists "$expected_exists" --arg agent "$expected_agent" '
      any(.tasks[]; .id == "local-mate" and .endpoint.exists == $exists and .endpoint.agent_alive == $agent)
    ' >/dev/null || fail "Fleet retained stale presence after a $outcome window check"
  [ -e "$TMP_ROOT/fleet-empty-ps-$outcome" ] || fail "Fleet skipped the empty foreground probe"
done

cat > "$FAKEBIN/zellij" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'list-sessions --no-formatting')
    case "${FM_TEST_ZELLIJ_SESSIONS:-live}" in
      failed) printf '%s\n' 'Error occurred: PermissionDenied' >&2; exit 1 ;;
      empty) printf '%s\n' 'No active zellij sessions found.' >&2; exit 1 ;;
      absent) printf '%s\n' 'other-session [Created 2m ago] ' ;;
      exited) printf '%s\n' 'fixture-zellij [Created 2m ago] (EXITED - attach to resurrect)' ;;
      live)
        if [ "${FM_TEST_ZELLIJ_CLOSE_DURING:-}" = tabs ] && [ -e "${FM_TEST_ZELLIJ_CLOSE_MARK:-}" ]; then
          printf '%s\n' 'fixture-zellij [Created 2m ago] (EXITED - attach to resurrect)'
        else
          printf '%s\n' 'fixture-zellij [Created 2m ago] '
        fi ;;
    esac ;;
  '--session fixture-zellij action list-panes --json')
    if [ -e "${FM_TEST_ZELLIJ_CLOSE_MARK:-}" ]; then
      [ "${FM_TEST_ZELLIJ_CLOSE_DURING:-}" != tabs ] || exit 1
      printf '[]\n'
      [ "${FM_TEST_ZELLIJ_RECHECK_FAIL:-0}" = 0 ]
    else
      printf '%s\n' '[{"id":7,"is_plugin":false,"tab_id":3}]'
    fi
    ;;
  '--session fixture-zellij action list-tabs --json')
    case "${FM_TEST_ZELLIJ_CLOSE_DURING:-}" in
      tabs) : > "$FM_TEST_ZELLIJ_CLOSE_MARK"; exit 1 ;;
      vanished-tab) : > "$FM_TEST_ZELLIJ_CLOSE_MARK"; printf '[]\n'; exit 0 ;;
      ghost-tab) : > "$FM_TEST_ZELLIJ_CLOSE_MARK" ;;
    esac
    printf '[{"tab_id":3,"name":"%s"}]\n' "$FM_TEST_ZELLIJ_TAB"
    [ "${FM_TEST_ZELLIJ_TABS_FAIL:-0}" = 0 ] ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKEBIN/zellij"
fm_write_meta "$LOCAL_PARENT/state/local-mate.meta" "window=fixture-zellij:7" \
  "backend=zellij" "kind=secondmate" "harness=codex" "worktree=$LOCAL_MATE"
for observation in matching foreign query-failed session-absent session-exited inventory-empty sessions-failed closed-during-tabs vanished-tab; do
  tab=unrelated-task tabs_fail=0 sessions=live closing=
  case "$observation" in
    matching)
      tab=fm-local-mate
      expected_exists=true
      expected_detail='no current-state source available (endpoint present, agent unverified)' ;;
    foreign|session-absent|session-exited|inventory-empty)
      case "$observation" in
        session-absent) sessions=absent ;;
        session-exited) sessions=exited ;;
        inventory-empty) sessions=empty ;;
      esac
      expected_exists=false
      expected_detail='backend target gone: fixture-zellij:7' ;;
    query-failed|sessions-failed)
      if [ "$observation" = query-failed ]; then tabs_fail=1; else sessions=failed; fi
      expected_exists=null
      expected_detail='backend unreachable (zellij endpoint state unverified)' ;;
    closed-during-tabs|vanished-tab)
      if [ "$observation" = closed-during-tabs ]; then closing='tabs'; else closing=vanished-tab; fi
      expected_exists=false
      expected_detail='backend target gone: fixture-zellij:7' ;;
  esac
  mate_state=$(FM_TEST_ZELLIJ_TAB="$tab" FM_TEST_ZELLIJ_TABS_FAIL="$tabs_fail" \
    FM_TEST_ZELLIJ_CLOSE_DURING="$closing" FM_TEST_ZELLIJ_CLOSE_MARK="$TMP_ROOT/zellij-mate-direct-$observation" \
    FM_TEST_ZELLIJ_SESSIONS="$sessions" read_local_mate)
  [ "$mate_state" = "state: unknown · source: none · $expected_detail" ] \
    || fail "the standalone read did not respect label-bound Zellij presence"
  FM_TEST_ZELLIJ_TAB="$tab" FM_TEST_ZELLIJ_TABS_FAIL="$tabs_fail" \
    FM_TEST_ZELLIJ_CLOSE_DURING="$closing" FM_TEST_ZELLIJ_CLOSE_MARK="$TMP_ROOT/zellij-mate-writer-$observation" \
    FM_TEST_ZELLIJ_SESSIONS="$sessions" publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
    || fail "the Zellij endpoint blocked summary publication"
  jq -e --argjson exists "$expected_exists" '
    any(.endpoints[]; .id == "local-mate" and .state == "unknown"
      and .endpoint.exists == $exists and .endpoint.agent_alive == "unknown")
  ' "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
    || fail "agent uncertainty replaced the Zellij pane ownership verdict"
done

printf 'working [key=fixture]: child work started\n' > "$LOCAL_PARENT/state/local-mate.status"
LOCAL_HERDR_BIN="$TMP_ROOT/herdr-bin"
mkdir -p "$LOCAL_HERDR_BIN"
cat > "$LOCAL_HERDR_BIN/herdr" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_MATE_STALL_OBSERVATION:-}" = "$1 $2" ] && [ -z "${FM_CREW_STATE_META_OVERRIDE:-}" ]; then
  touch "$FM_TEST_MATE_STALL_MARKER"
  sleep 20
fi
case "$1 $2" in
  'pane get')
    if [ "$3" = w1:p7 ] && [ -n "${FM_TEST_WORKER_PANE_MARK:-}" ]; then
      if ! mkdir "$FM_TEST_WORKER_PANE_MARK" 2>/dev/null; then
        : > "$FM_TEST_WORKER_PANE_MARK.duplicate"
        sleep 20
      fi
      if [ -n "${FM_TEST_RUN_STATUS_STALL_MARK:-}" ]; then
        while [ ! -f "$FM_TEST_RUN_STATUS_STALL_MARK" ]; do sleep 0.05; done
      fi
    fi
    if [ "$3" = w1:p7 ] && [ "${FM_TEST_WORKER_HERDR_STOPPED:-0}" = 1 ]; then
      printf '{"error":{"code":"transport_unavailable"}}\n'
      exit 1
    fi
    if [ "$3" = w1:p7 ] && [ "${FM_TEST_WORKER_HERDR_MISSING:-0}" = 1 ]; then
      printf '{"error":{"code":"pane_not_found"}}\n'
      exit 1
    fi
    if [ "$*" = 'pane get w1:p1 --session fmtest' ] && [ "${FM_TEST_MATE_HERDR_MISSING:-0}" = 1 ]; then
      if [ -n "$FM_TEST_MATE_HERDR_ABSENCE_MARK" ] && [ -z "$FM_CREW_STATE_META_OVERRIDE" ]; then
        if [ -e "$FM_TEST_MATE_HERDR_ABSENCE_MARK" ]; then sleep 20; fi
        : > "$FM_TEST_MATE_HERDR_ABSENCE_MARK"
      fi
      printf '{"error":{"code":"pane_not_found"}}\n'
      exit 1
    fi
    if [ "$*" = 'pane get w1:p1 --session fmtest' ] && [ -n "$FM_TEST_MATE_HERDR_SERVER" ]; then
      printf '{"error":{"code":"transport_unavailable"}}\n'
      exit 1
    fi
    terminal=fixture-terminal
    [ "$3" != w1:p7 ] || terminal=${FM_TEST_WORKER_TERMINAL:-fixture-terminal}
    jq -cn --arg pane "$3" --arg terminal "$terminal" --arg cwd "${FM_TEST_MATE_PANE_CWD:-$FM_TEST_MATE_HOME}" \
      --arg current "${FM_TEST_MATE_CWD:-$FM_TEST_MATE_HOME}" \
      '{result:{pane:{pane_id:$pane,terminal_id:$terminal,cwd:$cwd,foreground_cwd:$current}}}' ;;
  'pane read')
    if [ -n "${FM_TEST_MATE_READ_MARK:-}" ]; then : > "$FM_TEST_MATE_READ_MARK"; fi
    printf 'fixture pane\n%s\n' "${FM_TEST_WORKER_FOOTER:-}" ;;
  'status --json')
    [ "$*" = 'status --json --session fmtest' ] || exit 1
    if [ "${FM_TEST_WORKER_HERDR_STOPPED:-0}" = 1 ]; then
      printf '{"server":{"running":false}}\n'
      exit 0
    fi
    case "$FM_TEST_MATE_HERDR_SERVER" in
      stopped) printf '{"server":{"running":false}}\n' ;;
      running) printf '{"server":{"running":true}}\n' ;;
      *) exit 1 ;;
    esac ;;
  'agent get')
    if [ -n "${FM_TEST_MATE_DETAILS_MARK:-}" ]; then touch "$FM_TEST_MATE_DETAILS_MARK"; fi
    if [ "${FM_TEST_MATE_AGENT_STATUS:-idle}" = unregistered ]; then
      printf '{"error":{"code":"agent_not_found"}}\n'
      exit 1
    fi
    printf '{"result":{"agent":{"agent":"%s","agent_status":"%s"}}}\n' \
      "${FM_TEST_MATE_REGISTERED_HARNESS:-codex}" "${FM_TEST_MATE_AGENT_STATUS:-idle}" ;;
  'pane process-info')
    if [ -n "${FM_TEST_MATE_DETAILS_MARK:-}" ]; then touch "$FM_TEST_MATE_DETAILS_MARK"; fi
    if [ "$4" = w1:p7 ] && [ -n "${FM_TEST_WORKER_PROCESS_MARK:-}" ]; then : > "$FM_TEST_WORKER_PROCESS_MARK"; fi
    jq -cn --arg pane "$4" --arg name "$FM_TEST_MATE_COMMAND" --argjson pid "${FM_TEST_MATE_PID:-1001}" '
      {result:{type:"pane_process_info",process_info:{pane_id:$pane,shell_pid:1000,
        foreground_processes:[{pid:$pid,name:$name,argv0:$name}]}}}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$LOCAL_HERDR_BIN/herdr"

rendered_home="$TMP_ROOT/rendered-worker-home"
mkdir -p "$rendered_home"/{data,state,config,projects}
printf '# Seeded Firstmate home\n' > "$rendered_home/AGENTS.md"
cp "$HOME_DIR/data/backlog.md" "$rendered_home/data/backlog.md"
printf '%s\n' 'needs-decision [key=api]: choose an API shape' \
  'blocked [key=access]: waiting on access' 'working: prior process was working' \
  > "$rendered_home/state/ledger-task.status"
run_rendered_fixture() {
  PATH="$LOCAL_HERDR_BIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$rendered_home" \
    FM_PROC_ROOT_OVERRIDE="$WORKER_PROC" \
    FM_TEST_MATE_HOME="$HOME_DIR/projects/task" FM_TEST_MATE_HERDR_SERVER=running \
    FM_TEST_WORKER_FOOTER="${footer:-}" FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$@"
}
for launch in before-relaunch after-relaunch; do
  tmux_busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$rendered_home/state" ledger-task)
  if [ "$launch" = after-relaunch ]; then
    "$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task busy \
      --gen "$tmux_busy_gen" --source claude-hook --event user-prompt-submit
    stale_busy_state=$(run_rendered_fixture "$ROOT/bin/fm-crew-state.sh" ledger-task)
    assert_contains "$stale_busy_state" "state: unknown · source: pane · harness turn evidence is not bound to the current launch" \
      "the replacement hook cannot supply work for the prior metadata generation"
  fi
  fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:fm-ledger-task" \
    "backend=tmux" "harness=claude" "kind=ship" "project=firstmate" \
    "worktree=$HOME_DIR/projects/task" "spawn_gen=$launch" "busy_gen=$tmux_busy_gen"
  if [ "$launch" = before-relaunch ]; then
    run_rendered_fixture "$WRITER" || fail "the writer did not publish during tmux launch"
    jq -e '.valid == false and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
      and .active_children == [] and [.decisions_open[].key] == ["api","access"]' \
      "$rendered_home/state/home-summary.json" >/dev/null || fail "a matching launch seed supplied current work"
  fi
done
"$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task idle \
  --gen "$tmux_busy_gen" --source claude-hook --event stop
run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .spawn_gen == "after-relaunch"
    and .current_state.state == "unknown" and .current_state.source == "pane"
    and .paths.status_log.last_event.raw == "working: prior process was working"
    and [.hints.open_decisions[].key] == ["api","access"])
' >/dev/null || fail "an idle tmux replacement revived previous work or lost open decisions"
run_rendered_fixture "$WRITER" || fail "the writer did not publish after the idle tmux replacement"
jq -e '.valid == false and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
  and .active_children == [] and [.decisions_open[].key] == ["api","access"]' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer republished previous tmux work"
cp "$rendered_home/state/ledger-task.status" "$TMP_ROOT/before-tmux-run-status"
green_event='done: PR https://github.com/example/fixture/pull/4 checks green'
socket_event='blocked [key=pipeline]: no-mistakes daemon: no-mistakes daemon socket refused connections'
printf '%s\n' "$green_event" >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" run_rendered_fixture "$SNAPSHOT" --json | jq -e --arg event "$green_event" '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and .paths.status_log.last_event.raw == $event and [.hints.open_decisions[].key] == ["api","access"])
' >/dev/null || fail "a previous green event overrode the attributed tmux run or cleared an open key"
cp "$rendered_home/state/ledger-task.meta" "$TMP_ROOT/before-unverified-run.meta"
sed '/^spawn_gen=/d' "$TMP_ROOT/before-unverified-run.meta" > "$rendered_home/state/ledger-task.meta"
unverified_ledger_row="failed fm/ledger-task ${tmux_worker_head:0:7} 2026-07-30 22:05"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_RUN_BRANCH=fm/other-worker FM_TEST_DAEMON_DOWN=1 \
  FM_TEST_RUNS_LIST="$unverified_ledger_row" run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .current_state.state == "unknown"
      and .current_state.source == "run-step" and (.current_state.detail | endswith("failed - unverified"))
      and [.hints.open_decisions[].key] == ["api","access"])
' >/dev/null || fail "Fleet cleared independent decisions on an unverified run"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_RUN_BRANCH=fm/other-worker FM_TEST_DAEMON_DOWN=1 \
  FM_TEST_RUNS_LIST="$unverified_ledger_row" run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish the unverified run"
jq -e '.invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
  and [.decisions_open[].key] == ["api","access"]
  and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .source == "run-step")' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer cleared independent decisions on an unverified run"
mv "$TMP_ROOT/before-unverified-run.meta" "$rendered_home/state/ledger-task.meta"
printf '%s\n' "$socket_event" >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_RUN_RECENT=1 FM_TEST_DAEMON_INCONCLUSIVE=1 \
  run_rendered_fixture "$SNAPSHOT" --json | jq -e --arg event "$socket_event" '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and .paths.status_log.last_event.raw == $event and [.hints.open_decisions[].key] == ["api","access","pipeline"]
    and (.current_state.detail | contains("not a daemon failure") | not))
' >/dev/null || fail "an inconclusive daemon probe overrode the attributed tmux run, cleared a key, or claimed health"
vendor_event='blocked [key=vendor]: daemon is not running'
printf '%s\n' "$vendor_event" >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_DAEMON_DOWN=1 run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish the confirmed daemon outage"
jq -e '.active_children == [] and [.decisions_open[].key] == ["api","access","pipeline","vendor"]
  and any(.holds[]; .id == "ledger-task" and (.reason | startswith("no-mistakes daemon: no-mistakes daemon socket refused connections")))
  and any(.endpoints[]; .id == "ledger-task" and .state == "blocked" and .source == "status-log")' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer ignored a confirmed outage for an attributed tmux run"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_RUN_RECENT=1 run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish the recovered tmux run"
jq -e '.valid and [.decisions_open[].key] == ["api","access","vendor"]
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step"
    and (.doing | contains("not a daemon failure") | not))' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer retained the recovered socket blocker or lost unrelated keys"
[ "$(tail -n 2 "$rendered_home/state/ledger-task.status")" = "$socket_event"$'\n'"$vendor_event" ] \
  || fail "the writer rewrote the open socket blocker"
printf '%s\n' 'resolved [key=pipeline]: connectivity restored' >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_DAEMON_DOWN=1 run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and [.hints.open_decisions[].key] == ["api","access","vendor"])
' >/dev/null || fail "a resolved outage overrode the attributed tmux run"
mv "$TMP_ROOT/before-tmux-run-status" "$rendered_home/state/ledger-task.status"
"$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task busy \
  --gen "$tmux_busy_gen" --source claude-hook --event user-prompt-submit
for worker_pid in 1102 1105; do
  FM_TEST_WORKER_PID="$worker_pid" run_rendered_fixture "$WRITER" \
    || fail "the writer could not publish after observing an unverified tmux worker"
  jq -e '.valid == false and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
    and .active_children == [] and [.decisions_open[].key] == ["api","access"]
    and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .endpoint.exists == true)' \
    "$rendered_home/state/home-summary.json" >/dev/null \
    || fail "a retained hook validated work for a surviving shell or an unbound worker"
done
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" FM_TEST_WORKER_PID=1105 run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish the attributed tmux run"
jq -e '.valid and .invalidity == {kind:null,ids:[]} and [.decisions_open[].key] == ["api","access"]
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step"
    and (.doing | startswith("validating (running)")))' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer lost the attributed tmux work or open decisions"

parked_mark="$rendered_home/state/ledger-task.parked-retained"
(
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_endpoint_park_identity "$rendered_home/state/ledger-task.meta"
) > "$parked_mark" || fail "could not mark the retained checkout fixture"
FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish the parked checkout's attributed run"
jq -e '.valid and .invalidity == {kind:null,ids:[]}
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")
  and any(.endpoints[]; .id == "ledger-task" and .endpoint.exists != true)' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "parking the endpoint hid independently attributed work"
rm -f "$parked_mark"

cp "$rendered_home/data/backlog.md" "$TMP_ROOT/before-worker-check-backlog"
awk '/^## In flight$/ {print; print "- [ ] watch - Standing check (repo: firstmate) (kind: watch)"; next} 1' \
  "$TMP_ROOT/before-worker-check-backlog" > "$rendered_home/data/backlog.md"
cp "$LOCAL_PARENT/state/watch.check.sh" "$rendered_home/state/watch.check.sh"
FM_HOME="$rendered_home" "$ROOT/bin/fm-check-register.sh" watch >/dev/null || fail "cannot register the worker check fixture"
cp "$rendered_home/state/ledger-task.meta" "$TMP_ROOT/before-worker-relaunch.meta"
worker_report="$rendered_home/data/ledger-task/report.md"
mkdir -p "$(dirname "$worker_report")"
printf 'Durable scout report\n' > "$worker_report"
for projection in fleet writer bearings; do
  cp "$TMP_ROOT/before-worker-relaunch.meta" "$rendered_home/state/ledger-task.meta"
  sed 's/^spawn_gen=.*/spawn_gen=late-worker-relaunch/' "$TMP_ROOT/before-worker-relaunch.meta" > "$resampled_meta"
  case "$projection" in
    fleet) projection_args=("$SNAPSHOT" --json) ;;
    writer) projection_args=("$WRITER") ;;
    bearings) projection_args=("$ROOT/bin/fm-bearings-snapshot.sh" --json) ;;
  esac
  PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" \
    FM_TEST_REAL_HASH="$real_hash" FM_TEST_MATE_LATE_META="$resampled_meta" FM_TEST_LATE_TASK_ID=ledger-task \
    FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" run_rendered_fixture "${projection_args[@]}" > "$TMP_ROOT/worker-projection.json" \
    || fail "a late worker relaunch prevented $projection publication"
  [ ! -e "$resampled_meta" ] || fail "the worker did not relaunch during the registered check hash"
  if [ "$projection" = fleet ]; then
    jq -e 'any(.tasks[]; .id == "ledger-task" and .current_state.state == "unknown"
      and .current_state.detail == "task generation changed during snapshot"
      and .endpoint.exists == null and .hints.open_decisions == [] and .paths.report.present == false
      and .hints.scout_report_present == false)' \
      "$TMP_ROOT/worker-projection.json" >/dev/null || fail "Fleet retained a superseded worker observation"
  elif [ "$projection" = writer ]; then
    jq -e '.invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]} and .active_children == []
      and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .endpoint.exists == null)' \
      "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer retained a superseded worker observation"
  else
    jq -e --arg path "$worker_report" 'any(.reports[]; .id == "ledger-task" and .path == $path)' \
      "$TMP_ROOT/worker-projection.json" >/dev/null || fail "default Bearings hid a durable report after the worker relaunched"
  fi
done
unlink "$worker_report"
mv "$TMP_ROOT/before-worker-relaunch.meta" "$rendered_home/state/ledger-task.meta"

cancelled_worktree="$rendered_home/projects/cancelled"
mkdir -p "$cancelled_worktree"
fm_git_init_commit "$cancelled_worktree"
git -C "$cancelled_worktree" checkout -q -b fm/ledger-task
fixture_pr=https://github.com/example/fixture/pull/4
mv "$rendered_home/state/ledger-task.status" "$TMP_ROOT/before-cancelled-pr.status"
printf 'done: PR %s checks green\n' "$fixture_pr" > "$rendered_home/state/ledger-task.status"
git -C "$cancelled_worktree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m replacement
cancelled_head=$(git -C "$cancelled_worktree" rev-parse HEAD)
fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:fm-ledger-task" \
  "backend=tmux" "harness=claude" "kind=ship" "project=firstmate" \
  "worktree=$cancelled_worktree" "spawn_gen=cancelled-relaunch" "pr=$fixture_pr" "pr_head=$cancelled_head"
FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_RUN_PR="$fixture_pr" FM_TEST_RUN_STATUS=cancelled \
  run_rendered_fixture "$WRITER" || fail "the writer did not publish the newer cancelled run"
jq -e '.valid == false and .invalidity == {kind:"terminal_in_flight",ids:["ledger-task"]}
  and any(.endpoints[]; .id == "ledger-task" and .state == "failed" and .source == "run-step")' \
  "$rendered_home/state/home-summary.json" >/dev/null || fail "an older green event exempted a newer cancelled head"
FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_RUN_PR="$fixture_pr" \
  FM_TEST_RUN_STATUS=completed FM_TEST_RUN_OUTCOME=checks-passed run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish the historical green run"
jq -e '(.valid | not) and .invalidity == {kind:"terminal_in_flight",ids:["ledger-task"]}
  and any(.endpoints[]; .id == "ledger-task" and .state == "done" and .source == "run-step")' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "the writer exempted terminal work using saved PR evidence"

cp "$rendered_home/state/ledger-task.meta" "$TMP_ROOT/before-live-monitor.meta"
sed '/^pr=/d; /^pr_head=/d' "$TMP_ROOT/before-live-monitor.meta" > "$rendered_home/state/ledger-task.meta"
FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_RUN_STATUS=ci FM_TEST_RUN_CI_GREEN=1 \
  run_rendered_fixture "$WRITER" || fail "the writer did not publish the live CI monitor"
jq -e '.valid and .invalidity == {kind:null,ids:[]}
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step"
    and .doing == "checks green in attributed run (CI monitor running)")' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "the writer did not keep the live monitor in flight after checks passed"

fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:w1:p7" "backend=herdr" \
  "herdr_terminal_id=fixture-terminal" "harness=claude" "kind=ship" "project=firstmate" \
  "worktree=$cancelled_worktree" "spawn_gen=cancelled-relaunch"
ci_log_stall_mark="$TMP_ROOT/ci-log-stall-started"
FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_RUN_STATUS=ci FM_SNAPSHOT_CREW_STATE_TIMEOUT=8 \
  FM_TEST_CI_LOG_STALL_MARK="$ci_log_stall_mark" run_rendered_fixture "$WRITER" \
  || fail "a stalled CI log prevented Home Summary publication"
[ -f "$ci_log_stall_mark" ] || fail "the fixture did not attempt to read the stalled CI log"
jq -e '.valid and .invalidity == {kind:null,ids:[]}
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step" and .doing == "ci running")
  and any(.endpoints[]; .id == "ledger-task" and .endpoint.exists == true)' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "a stalled CI log hid the attributed monitor or its endpoint"
for projection in fleet writer; do
  status_stall_mark="$TMP_ROOT/run-status-stall-$projection"
  pane_mark="$TMP_ROOT/run-status-pane-$projection"
  if [ "$projection" = fleet ]; then projection_args=("$SNAPSHOT" --json); else projection_args=("$WRITER"); fi
  FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 FM_CREW_STATE_NM_TIMEOUT=6 \
    FM_TEST_RUN_STATUS_STALL_MARK="$status_stall_mark" FM_TEST_WORKER_PANE_MARK="$pane_mark" \
    run_rendered_fixture "${projection_args[@]}" > "$TMP_ROOT/status-stall-snapshot.json" \
    || fail "$projection did not publish when the primary run lookup stalled"
  [ -f "$status_stall_mark" ] && [ -d "$pane_mark" ] && [ ! -e "$pane_mark.duplicate" ] \
    || fail "$projection did not observe the endpoint once during the run lookup stall"
  if [ "$projection" = fleet ]; then
    jq -e 'any(.tasks[]; .id == "ledger-task" and .current_state.state == "unknown"
      and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' \
      "$TMP_ROOT/status-stall-snapshot.json" >/dev/null || fail "Fleet lost endpoint presence during the run lookup stall"
  else
    jq -e '.invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]} and .active_children == []
      and any(.endpoints[]; .id == "ledger-task" and .state == "unknown"
        and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' \
      "$rendered_home/state/home-summary.json" >/dev/null || fail "Home Summary lost endpoint presence during the run lookup stall"
  fi
done
mv "$TMP_ROOT/before-live-monitor.meta" "$rendered_home/state/ledger-task.meta"

git -C "$cancelled_worktree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m next
next_head=$(git -C "$cancelled_worktree" rev-parse HEAD)
FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_RUN_PR="$fixture_pr" \
  FM_TEST_RUN_STATUS=awaiting_approval \
  FM_TEST_RUNS_LIST="running fm/ledger-task ${next_head:0:7} 2026-07-30 22:05" \
  run_rendered_fixture "$WRITER" || fail "the writer did not publish the newer ledger run"
jq -e '.valid and .invalidity == {kind:null,ids:[]}
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step"
    and .doing == "validating (background run)")' "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "the writer used the previous commit review gate instead of the attributed ledger run"

printf '%s\n' "$socket_event" 'needs-decision [key=api]: choose an API shape' "$vendor_event" \
  >> "$rendered_home/state/ledger-task.status"
cp "$rendered_home/state/ledger-task.status" "$TMP_ROOT/before-checkout-race.status"
cp "$rendered_home/state/ledger-task.meta" "$TMP_ROOT/before-checkout-race.meta"
for phase in daemon-probe daemon-outage registered-check herdr-daemon-probe; do
  git -C "$cancelled_worktree" update-ref HEAD "$cancelled_head" "$next_head"
  daemon_next_head='' check_next_head='' pane_mark='' daemon_down=0
  case "$phase" in
    daemon-probe) daemon_next_head=$next_head ;;
    daemon-outage) daemon_next_head=$next_head; daemon_down=1 ;;
    registered-check) check_next_head=$next_head ;;
    herdr-daemon-probe)
      daemon_next_head=$next_head pane_mark="$TMP_ROOT/herdr-checkout-race-pane"
      {
        sed 's/^window=.*/window=fmtest:w1:p7/; s/^backend=tmux$/backend=herdr/' "$TMP_ROOT/before-checkout-race.meta"
        printf 'herdr_terminal_id=fixture-terminal\n'
      } > "$rendered_home/state/ledger-task.meta" ;;
  esac
  PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" FM_TEST_REAL_HASH="$real_hash" \
    FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_RUN_PR="$fixture_pr" FM_TEST_RUN_STATUS=completed \
    FM_TEST_RUN_OUTCOME=checks-passed FM_TEST_DAEMON_NEXT_HEAD="$daemon_next_head" \
    FM_TEST_DAEMON_DOWN="$daemon_down" \
    FM_TEST_CHECK_WORKTREE="$cancelled_worktree" FM_TEST_CHECK_NEXT_HEAD="$check_next_head" \
    FM_TEST_WORKER_PANE_MARK="$pane_mark" \
    FM_SNAPSHOT_CREW_STATE_TIMEOUT=5 run_rendered_fixture "$WRITER" || fail "the writer did not publish during $phase"
  [ "$(git -C "$cancelled_worktree" rev-parse HEAD)" = "$next_head" ] \
    || fail "the worker HEAD differed from the fixture checkout for $phase"
  if [ -n "$pane_mark" ]; then
    [ -e "$pane_mark" ] && [ ! -e "$pane_mark.duplicate" ] \
      || fail "the writer did not make one Herdr presence check after withholding the run"
  fi
  if [ "$phase" = daemon-outage ]; then
    jq -e '.active_children == [] and [.decisions_open[].key] == ["pipeline","api","vendor"]
      and any(.holds[]; .id == "ledger-task" and (.reason | endswith("daemon socket down")))
      and any(.endpoints[]; .id == "ledger-task" and .state == "blocked" and .source == "status-log")' \
      "$rendered_home/state/home-summary.json" >/dev/null || fail "a checkout change erased the confirmed outage or its open blocker"
  else
    jq -e '.valid == false and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
      and .active_children == [] and [.decisions_open[].key] == ["api","vendor"]
      and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .source == "none"
        and .endpoint.exists == true)' "$rendered_home/state/home-summary.json" >/dev/null \
      || fail "the writer kept stale checks, resurfaced recovered outage, or lost independent evidence during $phase"
  fi
  cmp -s "$rendered_home/state/ledger-task.status" "$TMP_ROOT/before-checkout-race.status" \
    || fail "revalidating the checkout rewrote the source status log"
done
mv "$TMP_ROOT/before-checkout-race.meta" "$rendered_home/state/ledger-task.meta"

git -C "$cancelled_worktree" update-ref HEAD "$cancelled_head" "$next_head"
cp "$rendered_home/state/ledger-task.meta" "$TMP_ROOT/before-final-checkout.meta"
for daemon_down in 0 1; do
  cp "$TMP_ROOT/before-final-checkout.meta" "$rendered_home/state/ledger-task.meta"
  relaunch_meta="$TMP_ROOT/standalone-relaunch.meta"
  sed 's/^spawn_gen=.*/spawn_gen=standalone-relaunch/' "$TMP_ROOT/before-final-checkout.meta" > "$relaunch_meta"
  state=$(FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_STATUS_RELAUNCH_META="$relaunch_meta" \
    FM_TEST_DAEMON_DOWN="$daemon_down" run_rendered_fixture "$ROOT/bin/fm-crew-state.sh" ledger-task)
  [ ! -e "$relaunch_meta" ] || fail "the worker did not relaunch during the standalone status read"
  [ "$state" = "state: unknown · source: none · task generation changed during state read" ] \
    || fail "the standalone reader reported run or outage evidence from the superseded launch"
done
git clone -q "$cancelled_worktree" "$rendered_home/projects/slow-peer"
git clone -q "$cancelled_worktree" "$TMP_ROOT/healthy-repo"
git -C "$TMP_ROOT/healthy-repo" worktree add --force -q "$rendered_home/projects/healthy-worker" fm/ledger-task
git -C "$TMP_ROOT/healthy-repo" pack-refs --all
for worker in slow-peer healthy-worker; do
  fm_write_meta "$rendered_home/state/$worker.meta" "window=fmtest:fm-$worker" \
    "backend=tmux" "harness=claude" "kind=ship" "project=firstmate" \
    "worktree=$rendered_home/projects/$worker" "spawn_gen=final-checkout-fixture"
done
awk '/^## In flight$/ {
  print
  print "- [ ] slow-peer - Slow checkout peer (repo: firstmate) (kind: ship)"
  print "- [ ] healthy-worker - Healthy checkout worker (repo: firstmate) (kind: ship)"
  next
} 1' "$rendered_home/data/backlog.md" > "$TMP_ROOT/checkout-workers.backlog"
cp "$TMP_ROOT/checkout-workers.backlog" "$rendered_home/data/backlog.md"

real_git=$(command -v git)
real_checkout_node=$(command -v node)
healthy_worktree="$rendered_home/projects/healthy-worker"
healthy_git_dir=$(git -C "$healthy_worktree" rev-parse --absolute-git-dir)
cat > "$TMP_ROOT/stalled-checkout-stat.cjs" <<'JS'
const { existsSync, renameSync, unlinkSync, writeFileSync } = require("node:fs");
const fs = require("node:fs/promises");
const { execFileSync } = require("node:child_process");
const { syncBuiltinESMExports } = require("node:module");
const stat = fs.stat;
const mark = process.env.FM_TEST_GIT_STALL_MARK;
const teardown = process.env.FM_TEST_CHECKOUT_TEARDOWN_BACKLOG;
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
fs.stat = async (path, ...args) => {
  if (path === `${process.env.FM_TEST_EARLY_WORKTREE}/.git` && !process.env.FM_TEST_METADATA_PHASE
      && (!teardown || existsSync(teardown))) {
    while (!existsSync(`${mark}.early`)) await delay(10);
    const next = process.env.FM_TEST_PEER_NEXT_HEAD;
    if (next) {
      execFileSync(process.env.FM_TEST_REAL_GIT, [
        "-C", process.env.FM_TEST_HEALTHY_WORKTREE, "update-ref", "HEAD", next, process.env.FM_TEST_ACTIVE_RUN_HEAD,
      ]);
      writeFileSync(`${mark}.advanced`, "");
    }
    if (teardown) {
      unlinkSync(`${process.env.FM_HOME}/state/ledger-task.meta`);
      renameSync(teardown, `${process.env.FM_HOME}/data/backlog.md`);
    }
    writeFileSync(`${mark}.acceptance`, "");
    if (process.env.FM_TEST_CHECKOUT_CAN_FINISH !== "1") await delay(30000);
  }
  try {
    return await stat(path, ...args);
  } finally {
    if (path === `${process.env.FM_TEST_HEALTHY_GIT_DIR}/config.worktree`) {
      setImmediate(() => writeFileSync(`${mark}.early`, ""));
    }
  }
};
syncBuiltinESMExports();
JS
cat > "$TMP_ROOT/metadata-interrupted.sh" <<'SH'
if [ "$0" = fm-report-metadata ] && [ "${7:-}" = "$FM_HOME/state/ledger-task.meta" ]; then
  unset FM_TIMEOUT_MECHANISM_OVERRIDE
  timeout() {
    : > "$FM_TEST_GIT_STALL_MARK.metadata"
  }
fi
SH
cat > "$late_probe_bin/node" <<'SH'
#!/usr/bin/env bash
if [ "${1##*/}" = fm-checkout-observation.mjs ] && [ "${2:-}" = confirm ]; then
  for receipt in "${@:3}"; do
    if [ -f "$FM_TEST_ACCEPTANCE_META" ] && [[ "${receipt##*/}" == ledger-task.checkout* ]]; then
      mv "$FM_TEST_ACCEPTANCE_META" "$FM_HOME/state/ledger-task.meta" || exit 1
    fi
  done
  if [ "$FM_TEST_METADATA_PHASE" = metadata-interrupted ]; then
    export BASH_ENV="$FM_TEST_METADATA_ENV"
  fi
  if [ -n "$FM_TEST_CHECKOUT_STALL_MODULE" ]; then
    exec "$FM_TEST_REAL_CHECKOUT_NODE" --require "$FM_TEST_CHECKOUT_STALL_MODULE" "$@"
  fi
fi
exec "$FM_TEST_REAL_CHECKOUT_NODE" "$@"
SH
chmod +x "$late_probe_bin/node"
real_checkout_sed=$(command -v sed)
cat > "$late_probe_bin/sed" <<'SH'
#!/usr/bin/env bash
if [ "$FM_TEST_METADATA_PHASE" = metadata-unreadable ] && [ "${*: -1}" = "$FM_HOME/state/ledger-task.meta" ] \
  && [ ! -e "$FM_TEST_GIT_STALL_MARK.metadata" ]; then
  : > "$FM_TEST_GIT_STALL_MARK.metadata"
  exit 2
fi
if [ -f "$FM_TEST_GIT_STALL_MARK.early" ] && [ "${*: -1}" = "$FM_HOME/state/ledger-task.meta" ] \
  && [ ! -e "$FM_TEST_GIT_STALL_MARK.metadata" ]; then
  case "$FM_TEST_METADATA_PHASE" in
    metadata-head-change)
      "$FM_TEST_REAL_GIT" -C "$FM_TEST_HEALTHY_WORKTREE" update-ref HEAD "$FM_TEST_METADATA_HEAD" "$FM_TEST_ACTIVE_RUN_HEAD" \
        || exit 1
      : > "$FM_TEST_GIT_STALL_MARK.metadata" ;;
    metadata-stall)
      : > "$FM_TEST_GIT_STALL_MARK.metadata"
      exec sleep 30 ;;
    pr-metadata)
      prior=$("$FM_TEST_REAL_CHECKOUT_SED" "$@") || exit 1
      mv "$FM_TEST_METADATA_PR" "$FM_HOME/state/ledger-task.meta" || exit 1
      : > "$FM_TEST_GIT_STALL_MARK.metadata"
      printf '%s\n' "$prior"
      exit 0 ;;
  esac
fi
exec "$FM_TEST_REAL_CHECKOUT_SED" "$@"
SH
chmod +x "$late_probe_bin/sed"
cat > "$late_probe_bin/git" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_TEST_FINAL_CHECKOUT_TRIGGER" ] && [ "${1:-}" = -C ] && [ "${3:-}" = for-each-ref ] \
  && [ -z "$FM_TEST_PEER_NEXT_HEAD" ] && [ -z "$FM_TEST_ACCEPTANCE_META" ] && [ -z "$FM_TEST_CHECKOUT_STALL_MODULE" ]; then
  worker=${2##*/}
  if [ "$worker" = cancelled ] || [ "$worker" = slow-peer ]; then
    peer=cancelled
    if [ "$worker" = cancelled ]; then peer=slow-peer; fi
    printf '%s\n' "$$" > "$FM_TEST_GIT_STALL_MARK.$worker"
    if [ -s "$FM_TEST_GIT_STALL_MARK.$peer" ] \
      && kill -0 "$(cat "$FM_TEST_GIT_STALL_MARK.$peer")" 2>/dev/null; then
      : > "$FM_TEST_GIT_STALL_MARK.overlap"
    fi
    if [ "$FM_TEST_SERIAL_CHECKOUT_BUDGET" = 1 ] && [ "$worker" = slow-peer ]; then
      sleep 2
      : > "$FM_TEST_GIT_STALL_MARK.restarted"
    fi
    sleep 30
  fi
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod +x "$late_probe_bin/git"
for phase in final-relaunch pr-metadata acceptance-stall \
    simultaneous-timeouts serial-budget peer-head-change peer-head-change-same-batch peer-head-change-later-batch \
    metadata-head-change metadata-stall metadata-interrupted metadata-unreadable; do
  for projection in fleet writer; do
    cp "$TMP_ROOT/before-final-checkout.meta" "$rendered_home/state/ledger-task.meta"
    checkout_mark="$TMP_ROOT/$phase-$projection"
    acceptance_meta='' peer_next_head='' metadata_head='' metadata_phase='' metadata_pr='' stall_module=''
    serial_budget=0 checkout_concurrency=3 daemon_down=0 can_finish=0 backlog_reads='' backlog_delay=''
    verified_peer=healthy-worker ledger_state=unknown
    if [ "$phase" = final-relaunch ]; then
      acceptance_meta="$checkout_mark.meta"
      daemon_down=1
      sed 's/^spawn_gen=.*/spawn_gen=final-checkout-relaunch/' "$TMP_ROOT/before-final-checkout.meta" > "$acceptance_meta"
      unavailable='["ledger-task"]'
      decisions='[]'
      endpoint_exists=null
      unavailable_detail="task generation changed during snapshot"
    else
      decisions='["api","vendor"]'
      endpoint_exists=true
      unavailable_detail="worktree checkout could not be revalidated"
      if [[ "$phase" == metadata-* || "$phase" == pr-metadata ]]; then
        sed '/^spawn_gen=/d' "$TMP_ROOT/before-final-checkout.meta" > "$rendered_home/state/ledger-task.meta"
        git -C "$healthy_worktree" update-ref HEAD "$cancelled_head"
        metadata_phase=$phase stall_module="$TMP_ROOT/stalled-checkout-stat.cjs"
        case "$phase" in
          metadata-head-change)
            metadata_head=$next_head
            unavailable='["healthy-worker"]' ledger_state=working verified_peer=slow-peer ;;
          metadata-stall|metadata-interrupted|metadata-unreadable)
            checkout_concurrency=1 unavailable='["ledger-task"]' verified_peer=slow-peer
            endpoint_exists=null unavailable_detail="task generation could not be revalidated during snapshot"
            [ "$phase" != metadata-unreadable ] || decisions='[]' ;;
          pr-metadata)
            metadata_pr="$checkout_mark.meta"
            sed -e 's@^pr=.*@pr=https://github.com/example/fixture/pull/52@' -e "s/^pr_head=.*/pr_head=$next_head/" \
              "$rendered_home/state/ledger-task.meta" > "$metadata_pr" ;;
        esac
      elif [[ "$phase" == acceptance-stall || "$phase" == peer-head-change* ]]; then
        stall_module="$TMP_ROOT/stalled-checkout-stat.cjs"
        checkout_concurrency=2
        unavailable='["ledger-task"]'
        if [ "$phase" = acceptance-stall ]; then
          backlog_reads="$checkout_mark.reads"
          backlog_delay=2
        fi
        if [[ "$phase" == peer-head-change* ]]; then
          git -C "$healthy_worktree" update-ref HEAD "$cancelled_head"
          peer_next_head=$next_head verified_peer=slow-peer
          unavailable='["healthy-worker"]'
          if [ "$phase" != peer-head-change-same-batch ]; then checkout_concurrency=1; fi
          if [ "$phase" = peer-head-change ]; then
            daemon_down=1 ledger_state=blocked decisions='["pipeline","api","vendor"]'
          else
            can_finish=1 ledger_state=working
          fi
        fi
      else
        unavailable='["ledger-task","slow-peer"]'
        if [ "$phase" = serial-budget ]; then serial_budget=1; checkout_concurrency=1; fi
      fi
    fi
    if [ "$projection" = fleet ]; then
      projection_args=("$SNAPSHOT" --json)
    else
      projection_args=("$WRITER")
    fi
    PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" FM_TEST_REAL_HASH="$real_hash" \
      FM_TEST_REAL_GIT="$real_git" FM_TEST_FINAL_CHECKOUT_TRIGGER="$checkout_mark.trigger" \
      FM_TEST_ACCEPTANCE_META="$acceptance_meta" FM_TEST_GIT_STALL_MARK="$checkout_mark" FM_TEST_FINAL_CHECKOUT_WORKERS=1 \
      FM_TEST_REAL_CHECKOUT_NODE="$real_checkout_node" FM_TEST_CHECKOUT_STALL_MODULE="$stall_module" \
      FM_TEST_REAL_CHECKOUT_SED="$real_checkout_sed" FM_TEST_METADATA_HEAD="$metadata_head" \
      FM_TEST_METADATA_PHASE="$metadata_phase" FM_TEST_METADATA_PR="$metadata_pr" \
      FM_TEST_METADATA_ENV="$TMP_ROOT/metadata-interrupted.sh" \
      FM_TEST_EARLY_WORKTREE="$cancelled_worktree" FM_TEST_PEER_NEXT_HEAD="$peer_next_head" \
      FM_TEST_CHECKOUT_CAN_FINISH="$can_finish" \
      FM_TEST_HEALTHY_WORKTREE="$healthy_worktree" FM_TEST_HEALTHY_GIT_DIR="$healthy_git_dir" \
      FM_TEST_SERIAL_CHECKOUT_BUDGET="$serial_budget" FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" FM_TEST_DAEMON_DOWN="$daemon_down" \
      FM_TEST_READ_BACKLOG="$backlog_reads" FM_TEST_BACKLOG_RELAUNCH_READ=3 FM_TEST_FINAL_BACKLOG_DELAY="$backlog_delay" \
      FM_SNAPSHOT_CREW_STATE_TIMEOUT=5 FM_SNAPSHOT_LOCAL_READ_CONCURRENCY="$checkout_concurrency" \
      run_rendered_fixture "${projection_args[@]}" > "$TMP_ROOT/checkout-projection.json" \
      || fail "$projection did not publish during $phase"
    if [ -n "$acceptance_meta" ]; then
      [ ! -e "$acceptance_meta" ] || fail "the task metadata did not change during final acceptance"
    elif [ -n "$metadata_phase" ]; then
      [ -f "$checkout_mark.metadata" ] || fail "the $phase boundary was not reached"
    elif [ "$phase" = acceptance-stall ]; then
      [ -f "$checkout_mark.acceptance" ] || fail "the checkout did not stall during final acceptance"
      [ "$(<"$backlog_reads")" = 3 ] || fail "the fixture did not delay the final backlog read"
    elif [ "$phase" = simultaneous-timeouts ]; then
      [ -f "$checkout_mark.overlap" ] || fail "the final Git reads did not stall concurrently"
    elif [ "$phase" = serial-budget ]; then
      [ -f "$checkout_mark.cancelled" ] && [ ! -f "$checkout_mark.restarted" ] \
        || fail "the later checkout batch received a fresh timeout"
    else
      [ -f "$checkout_mark.advanced" ] || fail "the delayed peer did not advance the earlier checkout"
    fi
    if [ "$phase" = pr-metadata ]; then
      if [ "$projection" = fleet ]; then
        jq -e 'any(.tasks[]; .id == "ledger-task" and .current_state.state == "working"
          and .current_state.source == "run-step" and .endpoint.exists == true
          and [.hints.open_decisions[].key] == ["api","vendor"])' \
          "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet invalidated a run after a PR metadata edit"
      else
        jq -e '.valid and .invalidity == {kind:null,ids:[]} and [.decisions_open[].key] == ["api","vendor"]
          and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")' \
          "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer invalidated a run after a PR metadata edit"
      fi
    elif [ "$projection" = fleet ]; then
      jq -e --argjson unavailable "$unavailable" --argjson decisions "$decisions" \
        --argjson exists "$endpoint_exists" --arg detail "$unavailable_detail" --arg phase "$phase" \
        --arg peer "$verified_peer" --arg ledger_state "$ledger_state" '
        [.tasks[] | select(.current_state.state == "unknown") | .id] == $unavailable
        and any(.tasks[]; .id == "ledger-task" and .current_state.state == $ledger_state
          and (if $ledger_state == "blocked" then .current_state.source == "status-log"
               and (.current_state.detail | endswith("daemon socket down"))
               elif $ledger_state == "working" then .current_state.source == "run-step"
               else .current_state.detail == $detail end)
          and .endpoint.exists == $exists and [.hints.open_decisions[].key] == $decisions
          and (if $phase == "metadata-unreadable" then .paths.status_log.available == false else true end))
        and any(.tasks[]; .id == $peer and .current_state.state == "working"
          and .current_state.source == "run-step" and .endpoint.exists == true)
      ' "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet mishandled final revalidation during $phase"
    else
      jq -e --argjson unavailable "$unavailable" --argjson decisions "$decisions" --argjson exists "$endpoint_exists" --arg phase "$phase" \
        --arg peer "$verified_peer" --arg ledger_state "$ledger_state" '
        .valid == false and .invalidity == {kind:"child_current_unavailable",ids:$unavailable}
        and [.decisions_open[].key] == $decisions
        and (if $phase == "metadata-unreadable" then
               .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
             else true end)
        and any(.endpoints[]; .id == "ledger-task" and .state == $ledger_state and .endpoint.exists == $exists)
        and (if $ledger_state == "blocked" then
               any(.holds[]; .id == "ledger-task" and (.reason | endswith("daemon socket down")))
             elif $ledger_state == "working" then
               any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")
             else all(.holds[]; .id != "ledger-task") end)
        and any(.active_children[]; .id == $peer and .state == "working" and .source == "run-step")
      ' "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer mishandled final revalidation during $phase"
    fi
  done
done
cmp -s "$rendered_home/state/ledger-task.status" "$TMP_ROOT/before-checkout-race.status" \
  || fail "final checkout revalidation rewrote the source status log"

git -C "$healthy_worktree" update-ref HEAD "$cancelled_head"
for metadata_change in relaunch pr-only symlink directory; do
  for projection in fleet writer bearings; do
    if [ "$projection" = bearings ] && [[ "$metadata_change" != symlink && "$metadata_change" != directory ]]; then continue; fi
    worker_meta="$rendered_home/state/ledger-task.meta"
    cp "$TMP_ROOT/before-final-checkout.meta" "$worker_meta"
    checkout_mark="$TMP_ROOT/backlog-$metadata_change-$projection"
    if [[ "$metadata_change" = symlink || "$metadata_change" = directory ]]; then
      if [ "$metadata_change" = directory ]; then
        mkdir "$checkout_mark.meta"
      else
        ln -s "$TMP_ROOT/before-final-checkout.meta" "$checkout_mark.meta"
      fi
      sed '/^- \[ \] ledger-task - /s/$/ (hold: waiting on deployment) (hold-kind: external)/' \
        "$TMP_ROOT/checkout-workers.backlog" > "$rendered_home/data/backlog.md"
    elif [ "$metadata_change" = relaunch ]; then
      sed 's/^spawn_gen=.*/spawn_gen=trailing-backlog-relaunch/' "$worker_meta" > "$checkout_mark.meta"
    else
      sed '/^spawn_gen=/d' "$TMP_ROOT/before-final-checkout.meta" > "$worker_meta"
      sed -e 's@^pr=.*@pr=https://github.com/example/fixture/pull/52@' -e "s/^pr_head=.*/pr_head=$next_head/" \
        "$worker_meta" > "$checkout_mark.meta"
    fi
    case "$projection" in
      fleet) projection_args=("$SNAPSHOT" --json) ;;
      writer) projection_args=("$WRITER") ;;
      bearings) projection_args=("$ROOT/bin/fm-bearings-snapshot.sh" --json) ;;
    esac
    PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" FM_TEST_REAL_HASH="$real_hash" \
      FM_TEST_REAL_CHECKOUT_NODE="$real_checkout_node" FM_TEST_REAL_CHECKOUT_SED="$real_checkout_sed" FM_TEST_REAL_GIT="$real_git" \
      FM_TEST_READ_BACKLOG="$checkout_mark.reads" FM_TEST_BACKLOG_RELAUNCH_READ=3 \
      FM_TEST_FINAL_CHECKOUT_WORKERS=1 \
      FM_TEST_BACKLOG_RELAUNCH_META="$checkout_mark.meta" FM_TEST_LATE_TASK_ID=ledger-task FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" \
      run_rendered_fixture "${projection_args[@]}" > "$TMP_ROOT/checkout-projection.json" \
      || fail "$projection did not publish after a $metadata_change edit during the final backlog read"
    [ ! -e "$checkout_mark.meta" ] && [ "$(<"$checkout_mark.reads")" = 3 ] \
      || fail "the metadata edit did not occur during the third backlog read"
    if [[ "$metadata_change" = symlink || "$metadata_change" = directory ]]; then
      if [ "$metadata_change" = directory ]; then
        [ -d "$worker_meta" ] || fail "the held worker did not become a directory during final acceptance"
      else
        [ -L "$worker_meta" ] && [ ! -L "$checkout_mark.meta" ] \
          || fail "the held worker did not become a symlink during final acceptance"
      fi
      case "$projection" in
        fleet)
          jq -e '(.main_inventory.valid | not) and .main_inventory.refused_metadata == ["ledger-task"]
            and any(.tasks[]; .id == "ledger-task" and .backlog.current_role == "held"
              and .kind == null and .endpoint.target == null and .paths.status_log.available == false
              and .current_state.detail == "task metadata is not a regular file")' \
            "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet lost the held worker's late refusal" ;;
        writer)
          jq -e '.invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
            and all(.decisions_open[]; .id != "ledger-task")
            and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .endpoint.target == null)' \
            "$rendered_home/state/home-summary.json" >/dev/null || fail "Home Summary lost the held worker's late refusal" ;;
        bearings)
          jq -e 'all(.in_flight[]; .id != "ledger-task")
            and any(.unhealthy_endpoints[]; .id == "ledger-task" and .exists == null
              and .reason == "task metadata is not a regular file")' \
            "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "default Bearings hid the held worker's late refusal" ;;
      esac
      if [ "$metadata_change" = directory ]; then
        if [ "$projection" = fleet ]; then
          state=$(run_rendered_fixture "$ROOT/bin/fm-crew-state.sh" ledger-task)
          [ "$state" = 'state: unknown · source: none · task metadata is not a regular file' ] \
            || fail "direct Crew State did not refuse the nonregular record"
        fi
        rmdir "$worker_meta"
      else
        unlink "$worker_meta"
      fi
      cp "$TMP_ROOT/checkout-workers.backlog" "$rendered_home/data/backlog.md"
    elif [ "$projection" = fleet ]; then
      jq -e 'any(.tasks[]; .id == "healthy-worker" and .current_state.state == "working"
        and .current_state.source == "run-step" and .endpoint.exists == true)' \
        "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet lost the healthy peer during the final backlog read"
      if [ "$metadata_change" = relaunch ]; then
        jq -e 'any(.tasks[]; .id == "ledger-task" and .current_state.state == "unknown" and .endpoint.exists == null
          and .current_state.detail == "task generation changed during snapshot"
          and .paths.status_log.present == false and .hints.open_decisions == [])' \
          "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet retained evidence from the superseded launch"
      else
        jq -e 'any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .endpoint.exists == true
          and .current_state.source == "run-step" and [.hints.open_decisions[].key] == ["api","vendor"])' \
          "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet lost independent evidence after a PR-only edit"
      fi
    elif [ "$metadata_change" = relaunch ]; then
      jq -e '.invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
        and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .endpoint.exists == null)
        and all(.decisions_open[]; .id != "ledger-task")
        and any(.active_children[]; .id == "healthy-worker" and .state == "working" and .source == "run-step")' \
        "$rendered_home/state/home-summary.json" >/dev/null || fail "Home Summary retained stale evidence or lost the healthy peer"
    else
      jq -e '.valid and .invalidity == {kind:null,ids:[]}
        and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")
        and any(.endpoints[]; .id == "ledger-task" and .endpoint.exists == true)
        and [.decisions_open[] | select(.id == "ledger-task") | .key] == ["api","vendor"]' \
        "$rendered_home/state/home-summary.json" >/dev/null || fail "Home Summary lost independent evidence after a PR-only edit"
    fi
  done
done

for projection in fleet writer; do
  cp "$TMP_ROOT/before-final-checkout.meta" "$rendered_home/state/ledger-task.meta"
  cp "$TMP_ROOT/checkout-workers.backlog" "$rendered_home/data/backlog.md"
  checkout_mark="$TMP_ROOT/final-teardown-$projection"
  awk '/^- \[ \] ledger-task - / {next}
    {print}
    /^## Done$/ {print "- [x] ledger-task - Publish the home ledger (repo: firstmate) (kind: ship) (merged 2026-08-28)"}' \
    "$TMP_ROOT/checkout-workers.backlog" > "$checkout_mark.backlog"
  if [ "$projection" = fleet ]; then projection_args=("$SNAPSHOT" --json); else projection_args=("$WRITER"); fi
  PATH="$late_probe_bin:$PATH" FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" FM_TEST_REAL_HASH="$real_hash" \
    FM_TEST_REAL_CHECKOUT_NODE="$real_checkout_node" FM_TEST_REAL_CHECKOUT_SED="$real_checkout_sed" \
    FM_TEST_REAL_GIT="$real_git" FM_TEST_GIT_STALL_MARK="$checkout_mark" FM_TEST_ACTIVE_RUN_HEAD="$cancelled_head" \
    FM_TEST_CHECKOUT_STALL_MODULE="$TMP_ROOT/stalled-checkout-stat.cjs" FM_TEST_CHECKOUT_TEARDOWN_BACKLOG="$checkout_mark.backlog" \
    FM_TEST_EARLY_WORKTREE="$rendered_home/projects/slow-peer" FM_TEST_HEALTHY_GIT_DIR="$healthy_git_dir" \
    FM_SNAPSHOT_CREW_STATE_TIMEOUT=5 FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=3 \
    run_rendered_fixture "${projection_args[@]}" > "$TMP_ROOT/checkout-projection.json" \
    || fail "$projection did not publish after teardown during final acceptance"
  [ -f "$checkout_mark.acceptance" ] && [ ! -e "$checkout_mark.backlog" ] \
    || fail "the teardown did not complete during the blocked peer checkout"
  if [ "$projection" = fleet ]; then
    jq -e '.main_inventory.valid and all(.tasks[]; .id != "ledger-task")
      and any(.backlog.records[]; .id == "ledger-task" and .state == "done")' \
      "$TMP_ROOT/checkout-projection.json" >/dev/null || fail "Fleet kept the old inventory after final acceptance"
  else
    jq -e '.valid and .invalidity == {kind:null,ids:[]} and all(.endpoints[]; .id != "ledger-task")
      and any(.landed[]; .id == "ledger-task")' \
      "$rendered_home/state/home-summary.json" >/dev/null || fail "Home Summary kept the old inventory after final acceptance"
  fi
done
cp "$TMP_ROOT/before-final-checkout.meta" "$rendered_home/state/ledger-task.meta"
rm -f "$rendered_home/state/slow-peer.meta" "$rendered_home/state/healthy-worker.meta"
mv "$TMP_ROOT/before-worker-check-backlog" "$rendered_home/data/backlog.md"
mv "$TMP_ROOT/before-cancelled-pr.status" "$rendered_home/state/ledger-task.status"
"$ROOT/bin/fm-busy-event.sh" retire "$rendered_home/state" ledger-task --gen "$tmux_busy_gen"

cat > "$FAKEBIN/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = 'terminal read --terminal fixture-terminal --limit 1 --json' ] || exit 1
printf '%s\n' '{"result":{"terminal":{"tail":["fixture pane"]}}}'
SH
cat > "$FAKEBIN/cmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'workspace list --json --id-format uuids')
    printf '{"workspaces":[{"id":"fixture-workspace","title":"%s"}]}\n' "$FM_TEST_CMUX_TITLE" ;;
  'list-panes --workspace fixture-workspace --json --id-format uuids')
    printf '%s\n' '{"panes":[{"surface_ids":["fixture-surface"]}]}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKEBIN/orca" "$FAKEBIN/cmux"
fixture_hometag=$(FM_ROOT="$ROOT" FM_HOME="$rendered_home" bash -c '
  . "$1/bin/fm-backend-hometag-lib.sh"
  fm_backend_hometag
' bash "$ROOT")
retained_busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$rendered_home/state" ledger-task)
"$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task busy \
  --gen "$retained_busy_gen" --source claude-hook --event user-prompt-submit
for backend in zellij orca cmux; do
  case "$backend" in
    zellij) endpoint_meta=window=fixture-zellij:7 ;;
    orca) endpoint_meta=terminal=fixture-terminal ;;
    cmux) endpoint_meta=window=fixture-workspace:fixture-surface ;;
  esac
  fm_write_meta "$rendered_home/state/ledger-task.meta" "$endpoint_meta" \
    "backend=$backend" "harness=claude" "kind=ship" "project=firstmate" \
    "worktree=$HOME_DIR/projects/task" "spawn_gen=fixture-launch" "busy_gen=$retained_busy_gen"
  FM_TEST_ZELLIJ_TAB=fm-ledger-task FM_TEST_CMUX_TITLE="fm-$fixture_hometag-ledger-task" \
    run_rendered_fixture "$WRITER" || fail "the writer did not publish the $backend observation"
  jq -e '.valid == false and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
    and .active_children == [] and [.decisions_open[].key] == ["api","access"]
    and any(.endpoints[]; .id == "ledger-task" and .state == "unknown"
      and .source == "pane" and .endpoint.exists == true)' \
    "$rendered_home/state/home-summary.json" >/dev/null || fail "a retained $backend hook supplied current work or hid open keys"
  FM_TEST_ZELLIJ_TAB=fm-ledger-task FM_TEST_CMUX_TITLE="fm-$fixture_hometag-ledger-task" \
    FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" run_rendered_fixture "$WRITER" \
    || fail "the writer did not publish the attributed $backend run"
  jq -e '.valid and .invalidity == {kind:null,ids:[]} and [.decisions_open[].key] == ["api","access"]
    and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")' \
    "$rendered_home/state/home-summary.json" >/dev/null || fail "the writer lost attributed $backend work or open keys"
  if [ "$backend" = zellij ]; then
    for recheck_fail in 0 1; do
      if [ "$recheck_fail" = 0 ]; then exists=false; else exists=null; fi
      FM_TEST_ZELLIJ_CLOSE_DURING=ghost-tab FM_TEST_ZELLIJ_CLOSE_MARK="$TMP_ROOT/zellij-worker-closed-$recheck_fail" \
        FM_TEST_ZELLIJ_TAB=fm-ledger-task FM_TEST_ZELLIJ_RECHECK_FAIL="$recheck_fail" FM_TEST_ACTIVE_RUN_HEAD="$tmux_worker_head" \
        run_rendered_fixture "$WRITER" || fail "the writer did not publish the Zellij session observation"
      jq -e --argjson exists "$exists" 'any(.endpoints[]; .id == "ledger-task"
        and .state == "working" and .source == "run-step"
        and .endpoint.exists == $exists and .endpoint.agent_alive == "unknown")' \
        "$rendered_home/state/home-summary.json" >/dev/null || fail "the worker report misclassified a Zellij session query"
    done
  fi
done
"$ROOT/bin/fm-busy-event.sh" retire "$rendered_home/state" ledger-task --gen "$retained_busy_gen"

for harness in grok rovo; do
  case "$harness" in
    grok) busy_footer='Ctrl+c:cancel' ;;
    rovo) busy_footer='Rovo is thinking...' ;;
  esac
  fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:fm-ledger-task" \
    "backend=tmux" "harness=$harness" "kind=ship" "project=firstmate" \
    "worktree=$HOME_DIR/projects/task" "spawn_gen=rendered-relaunch"
  footer="$busy_footer" run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .endpoint.exists == true
      and .current_state.state == "unknown" and .current_state.source == "pane"
      and [.hints.open_decisions[].key] == ["api","access"])
  ' >/dev/null || fail "a retained tmux footer supplied $harness work"
  fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:w1:p7" \
    "backend=herdr" "herdr_terminal_id=fixture-terminal" "harness=$harness" "kind=ship" \
    "project=firstmate" "worktree=$HOME_DIR/projects/task"
  for footer in '' "$busy_footer"; do
    run_rendered_fixture "$WRITER" \
      || fail "the writer could not publish for a reachable Herdr $harness worker"
    jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
      and any(.endpoints[]; .id == "ledger-task" and .state == "unknown"
        and .source == "pane" and .endpoint.exists == true)
      and all(.active_children[]; .id != "ledger-task" or .state != "working")
      and any(.decisions_open[]; .id == "ledger-task" and .key == "api" and .verb == "needs-decision")
      and any(.decisions_open[]; .id == "ledger-task" and .key == "access" and .verb == "blocked")' \
      "$rendered_home/state/home-summary.json" >/dev/null \
      || fail "the writer reported stale $harness work or hid an open decision or blocker"
  done
done
footer=''
run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "unknown"
    and .hints.pending_decision == true and .hints.blocked_event == true
    and (.hints.open_decisions | length) == 2)
' >/dev/null || fail "the fleet snapshot hid pending status from a worker with unknown turn state"
printf 'resolved [key=api]: chose the API shape\n' >> "$rendered_home/state/ledger-task.status"
run_rendered_fixture "$WRITER" || fail "the writer could not publish after a keyed resolution"
jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
  and [.decisions_open[] | select(.id == "ledger-task") | [.key,.verb]] == [["access","blocked"]]' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "a keyed resolution did not clear only the resolved decision"

fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:w1:p7" \
  "backend=herdr" "herdr_terminal_id=fixture-terminal" "harness=claude" "kind=ship" \
  "project=firstmate" "worktree=$HOME_DIR/projects/task" "spawn_gen=before-relaunch"
"$ROOT/bin/fm-busy-event.sh" arm "$rendered_home/state" ledger-task >/dev/null
printf 'working: work from the previous launch\n' >> "$rendered_home/state/ledger-task.status"
replacement_busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$rendered_home/state" ledger-task)
fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:w1:p7" \
  "backend=herdr" "herdr_terminal_id=fixture-terminal" "harness=claude" "kind=ship" \
  "project=firstmate" "worktree=$HOME_DIR/projects/task" "spawn_gen=after-relaunch"
"$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task busy \
  --gen "$replacement_busy_gen" --source claude-hook --event user-prompt-submit
for observation in registered unregistered recycled missing stopped; do
  registration=idle terminal=fixture-terminal absent=0 stopped=0 alive=unknown exists=true
  pane_mark="$TMP_ROOT/guarded-herdr-pane-$observation"
  case "$observation" in
    unregistered) registration=unregistered ;;
    recycled) terminal='replacement-terminal'; exists=null ;;
    missing) absent=1; exists=false; alive=dead ;;
    stopped) stopped=1; exists=false; alive=dead ;;
  esac
  FM_TEST_MATE_COMMAND=claude FM_TEST_MATE_AGENT_STATUS="$registration" \
    FM_TEST_WORKER_TERMINAL="$terminal" FM_TEST_WORKER_HERDR_MISSING="$absent" \
    FM_TEST_WORKER_HERDR_STOPPED="$stopped" FM_TEST_WORKER_PANE_MARK="$pane_mark" \
    FM_TEST_WORKER_PROCESS_MARK="$TMP_ROOT/guarded-herdr-process-read" FM_TEST_MATE_READ_MARK="$TMP_ROOT/guarded-herdr-pane-read" \
    run_rendered_fixture "$WRITER" || fail "the writer could not publish for a $observation Herdr worker"
  [ ! -e "$TMP_ROOT/guarded-herdr-pane-read" ] && [ ! -e "$TMP_ROOT/guarded-herdr-process-read" ] \
    || fail "a guarded report read terminal content or process arguments for a $observation Herdr worker"
  [ -e "$pane_mark" ] && [ ! -e "$pane_mark.duplicate" ] \
    || fail "a guarded report did not use a single pane read for a $observation Herdr worker"
  jq -e --argjson exists "$exists" --arg alive "$alive" '
    (.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
    and .active_children == []
    and any(.endpoints[]; .id == "ledger-task" and .state == "unknown"
      and .endpoint.exists == $exists and .endpoint.agent_alive == $alive)
    and [.decisions_open[] | select(.id == "ledger-task") | [.key,.verb]] == [["access","blocked"]]
  ' "$rendered_home/state/home-summary.json" >/dev/null \
    || fail "the writer misreported a $observation Herdr worker or erased the keyed blocker"
done
"$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task idle \
  --gen "$replacement_busy_gen" --source claude-hook --event stop
run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .spawn_gen == "after-relaunch"
    and .current_state.state == "unknown" and .current_state.source == "pane"
    and .paths.status_log.last_event.state == "working"
    and [.hints.open_decisions[] | [.key,.verb]] == [["access","blocked"]])
' >/dev/null || fail "Fleet revived work from the previous launch or lost the keyed blocker"
for event in 'done' failed paused; do
  printf '%s: previous launch\n' "$event" >> "$rendered_home/state/ledger-task.status"
  run_rendered_fixture "$WRITER" || fail "the writer could not publish after retained $event evidence"
  jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
    and .active_children == [] and .holds == []
    and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .endpoint.exists == true)
    and [.decisions_open[] | select(.id == "ledger-task") | [.key,.verb]] == [["access","blocked"]]' \
    "$rendered_home/state/home-summary.json" >/dev/null \
    || fail "the writer used a retained $event event as current state or lost the keyed blocker"
done
run_rendered_fixture "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
  any(.in_flight[]; .id == "ledger-task" and .state == "unknown"
    and .doing == "harness turn evidence is not bound to the current launch")
' >/dev/null || fail "Bearings treated the unbound idle receipt or pause as current"

printf '%s\n' 'needs-decision [key=storage]: choose a storage engine' \
  'resolved [key=access]: access restored' >> "$rendered_home/state/ledger-task.status"
FM_TEST_MATE_COMMAND=bash FM_TEST_MATE_PID=1000 run_rendered_fixture "$WRITER" \
  || fail "the writer could not publish after a key was resolved"
jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
  and .active_children == []
  and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .source == "pane" and .endpoint.exists)
  and [.decisions_open[] | select(.id == "ledger-task") | [.key,.verb]] == [["storage","needs-decision"]]' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "resolving a key validated a retained idle receipt or closed another decision"
unlink "$rendered_home/state/ledger-task.status"
FM_TEST_MATE_COMMAND=bash FM_TEST_MATE_PID=1000 run_rendered_fixture "$WRITER" \
  || fail "the writer could not publish without a status log"
jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
  and .active_children == [] and .decisions_open == []
  and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .source == "pane" and .endpoint.exists)' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "a readable shell and a retained idle receipt without a status log validated the summary"

active_run_head=$(git -C "$HOME_DIR/projects/task" rev-parse HEAD)
printf '%s\n' 'needs-decision [key=release]: choose a release date' \
  'blocked [key=package]: waiting for the package' \
  'blocked: daemon is not running' > "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_DAEMON_DOWN=1 run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and [.hints.open_decisions[].key] == ["release","package","default"]
    and .paths.status_log.last_event.raw == "blocked: daemon is not running")
' >/dev/null || fail "an ambiguous historical blocker overrode the run or disappeared from the decision fold"
printf '%s\n' 'needs-decision [key=release]: choose a release date' \
  'blocked [key=package]: waiting for the package' \
  'blocked [key=validation]: no-mistakes daemon: daemon is not running' > "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_RUN_RECENT=1 run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and .endpoint.exists == true and .endpoint.agent_alive == "unknown"
    and (.current_state.detail | contains("not a daemon failure"))
    and .hints.pending_decision and .hints.blocked_event
    and [.hints.open_decisions[] | [.key,.verb,.summary]] ==
      [["release","needs-decision","choose a release date"],["package","blocked","waiting for the package"]]
    and .paths.status_log.last_event.raw == "blocked [key=validation]: no-mistakes daemon: daemon is not running")
' >/dev/null || fail "reconciling a historical socket event lost unrelated keys or the source event"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_RUN_RECENT=1 FM_SNAPSHOT_CREW_STATE_TIMEOUT=5 \
  FM_TEST_DAEMON_PROBE_MARK="$TMP_ROOT/daemon-confirmation-started" run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish while daemon confirmation stalled"
[ -e "$TMP_ROOT/daemon-confirmation-started" ] || fail "the fixture did not start supplementary daemon confirmation"
jq -e '.valid and .invalidity == {kind:null,ids:[]} and .holds == []
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step"
    and (.doing | contains("not a daemon failure") | not))
  and [.decisions_open[] | select(.id == "ledger-task") | [.key,.verb]] ==
    [["release","needs-decision"],["package","blocked"],["validation","blocked"]]' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "a stalled daemon probe lost the attributed run or an unresolved decision"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_RUN_RECENT=1 FM_TEST_DAEMON_INCONCLUSIVE=1 \
  run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and (.current_state.detail | contains("not a daemon failure") | not)
    and [.hints.open_decisions[].key] == ["release","package","validation"])
' >/dev/null || fail "an inconclusive daemon probe hid an unresolved pipeline blocker"

printf '%s\n' 'blocked [key=container]: Docker daemon connection refused' \
  'note: documented the release steps' >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" run_rendered_fixture "$SNAPSHOT" --json | jq -e '
  any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
    and .hints.pending_decision and .hints.blocked_event
    and [.hints.open_decisions[] | [.key,.verb,.summary]] ==
      [["release","needs-decision","choose a release date"],["package","blocked","waiting for the package"],
       ["container","blocked","Docker daemon connection refused"]]
    and .paths.status_log.last_event.raw == "note: documented the release steps")
' >/dev/null || fail "a later note masked unrelated decisions or a Docker error was treated as a pipeline blocker"

FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_DAEMON_DOWN=1 run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish during a confirmed outage"
jq -e '.valid and .invalidity == {kind:null,ids:[]} and .active_children == []
  and any(.holds[]; .id == "ledger-task" and (.reason | contains("daemon is not running")))
  and any(.endpoints[]; .id == "ledger-task" and .state == "blocked" and .source == "status-log")
  and [.decisions_open[] | select(.id == "ledger-task") | .key] == ["release","package","validation","container"]' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "a later note hid the confirmed outage or removed an unresolved decision"

printf '%s\n' 'resolved [key=validation]: daemon recovered' >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" run_rendered_fixture "$WRITER" \
  || fail "the writer did not publish after the validation key was resolved"
jq -e '.valid and .invalidity == {kind:null,ids:[]} and .holds == []
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")
  and [.decisions_open[] | select(.id == "ledger-task") | [.key,.verb]] ==
    [["release","needs-decision"],["package","blocked"],["container","blocked"]]' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "resolving the validation key lost the attributed run or unrelated open decisions"

FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_RUN_STATUS=completed \
  run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .current_state.state == "done" and .current_state.source == "run-step"
      and [.hints.open_decisions[].key] == ["release","package","container"])
  ' >/dev/null || fail "completion after outage resolution lost unrelated decision keys"

printf '%s\n' 'needs-decision [key=release]: choose a release date' \
  'blocked [key=registry]: connection refused by artifact registry' \
  'resolved [key=registry]: restored artifact access' \
  'blocked [key=container]: Docker daemon connection refused' > "$rendered_home/state/ledger-task.status"
for run_status in running completed failed; do
  expected_state=$run_status
  case "$run_status" in
    running) expected_state=working ;;
    completed) expected_state='done' ;;
  esac
  FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_RUN_STATUS="$run_status" \
    run_rendered_fixture "$SNAPSHOT" --json | jq -e --arg state "$expected_state" '
      any(.tasks[]; .id == "ledger-task" and .current_state.state == $state and .current_state.source == "run-step"
        and .hints.open_decisions == [] and (.hints.pending_decision | not) and (.hints.blocked_event | not)
        and .paths.status_log.last_event.raw == "blocked [key=container]: Docker daemon connection refused")
    ' >/dev/null || fail "a Herdr run without outage history retained stale decisions or lost the status event"
done

printf '%s\n' 'blocked [key=pipeline]: no-mistakes daemon: connection refused' \
  >> "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_RUN_STATUS=completed \
  run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .current_state.state == "done" and .current_state.source == "run-step"
      and [.hints.open_decisions[].key] == ["release","container"])
  ' >/dev/null || fail "a terminal run with a superseded socket blocker lost unrelated open keys"

mv "$rendered_home/state/ledger-task.status" "$TMP_ROOT/foreign-status"
printf '%s\n' 'note: other home event' >> "$TMP_ROOT/foreign-status"
ln -s "$TMP_ROOT/foreign-status" "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_DAEMON_DOWN=1 run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
      and (.paths.status_log.present | not) and .paths.status_log.last_event.raw == ""
      and .paths.status_log.available == false
      and .hints.open_decisions == [])
  ' >/dev/null || fail "Fleet attributed a foreign status log to the task"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_DAEMON_DOWN=1 run_rendered_fixture "$WRITER" \
  || fail "the writer failed when the status log was refused"
jq -e '.valid and .invalidity == {kind:null,ids:[]} and .holds == [] and .decisions_open == []
  and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
  and any(.active_children[]; .id == "ledger-task" and .state == "working" and .source == "run-step")' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "the writer published evidence from a foreign status log"
unlink "$rendered_home/state/ledger-task.status"
FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .paths.status_log.present == false and .paths.status_log.available == true)
  ' >/dev/null || fail "Fleet reported an absent status log as a failed capture"

printf '%s\n' 'needs-decision [key=release]: choose a release date' \
  'blocked [key=pipeline]: daemon is not running' > "$rendered_home/state/ledger-task.status"
PATH="$no_status_capture_bin:$PATH" FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_DAEMON_DOWN=1 \
  FM_TEST_REFUSE_STATUS_SOURCE="$rendered_home/state/ledger-task.status" FM_TEST_REAL_STATUS_NODE="$real_status_node" \
  run_rendered_fixture "$SNAPSHOT" --json | jq -e '
    any(.tasks[]; .id == "ledger-task" and .current_state.state == "working" and .current_state.source == "run-step"
      and (.paths.status_log.present | not) and .paths.status_log.available == false and .hints.open_decisions == [])
  ' >/dev/null || fail "an unavailable status capture masked the independently attributed run"
PATH="$no_status_capture_bin:$PATH" FM_TEST_ACTIVE_RUN_HEAD="$active_run_head" FM_TEST_DAEMON_DOWN=1 \
  FM_TEST_REFUSE_STATUS_SOURCE="$rendered_home/state/ledger-task.status" FM_TEST_REAL_STATUS_NODE="$real_status_node" \
  run_rendered_fixture "$WRITER" || fail "unavailable status capture prevented publication"
jq -e '.valid and .invalidity == {kind:null,ids:[]} and .decisions_open == [] and .holds == []
  and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
  and any(.active_children[]; .id == "ledger-task" and .source == "run-step")' \
  "$rendered_home/state/home-summary.json" >/dev/null \
  || fail "publication lost independent evidence when status capture was unavailable"

fm_write_meta "$rendered_home/state/ledger-task.meta" "window=fmtest:fm-ledger-task" "backend=tmux" \
  "harness=claude" "kind=ship" "project=firstmate" "worktree=$HOME_DIR/projects/task"
printf 'needs-decision [key=storage]: choose a storage engine\n' > "$rendered_home/state/ledger-task.status"
legacy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$rendered_home/state" ledger-task)
for observation in busy idle; do
  if [ "$observation" = busy ]; then event=user-prompt-submit; else event=stop; fi
  "$ROOT/bin/fm-busy-event.sh" apply "$rendered_home/state" ledger-task "$observation" \
    --gen "$legacy_gen" --source claude-hook --event "$event"
  run_rendered_fixture "$WRITER" || fail "the writer did not publish the legacy tmux observation"
  jq -e '(.valid | not) and .invalidity == {kind:"child_current_unavailable",ids:["ledger-task"]}
    and .active_children == []
    and [.decisions_open[] | [.key,.summary]] == [["storage","choose a storage engine"]]
    and any(.endpoints[]; .id == "ledger-task" and .state == "unknown" and .source == "pane" and .endpoint.exists == true)' \
    "$rendered_home/state/home-summary.json" >/dev/null || fail "a legacy tmux receipt supplied current state or hid a decision"
done
"$ROOT/bin/fm-busy-event.sh" retire "$rendered_home/state" ledger-task --gen "$legacy_gen"

fm_write_meta "$LOCAL_PARENT/state/local-mate.meta" "window=fmtest:w1:p1" \
  "backend=herdr" "kind=secondmate" "harness=codex" "worktree=$TMP_ROOT/missing-mate-home"
mate_state=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_HERDR_MISSING=1 read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · backend target gone: fmtest:w1:p1' ] \
  || fail "an unavailable home masked definitive Herdr pane absence in the standalone read"
PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_HERDR_MISSING=1 FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 \
  FM_TEST_MATE_HERDR_ABSENCE_MARK="$TMP_ROOT/confirmed-herdr-absence" \
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
  || fail "Herdr pane absence prevented summary publication"
[ -e "$TMP_ROOT/confirmed-herdr-absence" ] || fail "Fleet did not observe the Herdr pane absence"
jq -e 'any(.endpoints[]; .id == "local-mate" and .state == "unknown"
  and .endpoint.exists == false and .endpoint.agent_alive == "dead")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "Fleet masked definitive Herdr pane absence"
record_local_herdr_mate
herdr_status_details="$TMP_ROOT/herdr-status-process-details"
for server in stopped running unknown; do
  case "$server" in
    stopped) expected_exists=false; expected_agent=dead; expected_detail='backend target gone: fmtest:w1:p1' ;;
    *) expected_exists=null; expected_agent=unknown; expected_detail='backend unreachable (herdr endpoint state unverified)' ;;
  esac
  mate_state=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_HERDR_SERVER="$server" \
    FM_TEST_MATE_DETAILS_MARK="$herdr_status_details" read_local_mate)
  [ "$mate_state" = "state: unknown · source: none · $expected_detail" ] \
    || fail "standalone did not distinguish a $server Herdr session"
  PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_HERDR_SERVER="$server" \
    FM_TEST_MATE_DETAILS_MARK="$herdr_status_details" publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
    || fail "a $server Herdr session prevented summary publication"
  jq -e --argjson exists "$expected_exists" --arg agent "$expected_agent" '
    (.valid | not) and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
      and .endpoint.exists == $exists and .endpoint.agent_alive == $agent)
  ' "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "Fleet did not distinguish a $server Herdr session"
done
[ ! -e "$herdr_status_details" ] || fail "the Herdr status observation requested process details"
record_local_herdr_mate "home=$LOCAL_PARENT"
for pane_home in "$LOCAL_MATE" "$LOCAL_PARENT"; do
  mate_state=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_PANE_CWD="$pane_home" read_local_mate)
  assert_contains "$mate_state" 'state: unknown · source: none · backend unreachable (herdr endpoint state unverified)' \
    "direct Herdr observation must reject conflicting recorded paths"
  PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_PANE_CWD="$pane_home" publish_local_parent codex-rs "$NOW_TWO" "$EPOCH_TWO" \
    || fail "conflicting recorded paths prevented summary publication"
  jq -e '(.valid | not) and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
    and .endpoint.exists == null and .endpoint.agent_alive == "unknown")' \
    "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "fleet inferred Herdr presence from one of two conflicting paths"
done
record_local_herdr_mate
foreign_details="$TMP_ROOT/foreign-pane-inspected"
mate_state=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_PANE_CWD="$LOCAL_PARENT" \
  FM_TEST_MATE_DETAILS_MARK="$foreign_details" FM_TEST_MATE_AGENT_STATUS=unregistered read_local_mate)
assert_contains "$mate_state" 'state: unknown · source: none' \
  "direct Herdr observation rejects a pane from another home"
PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_PANE_CWD="$LOCAL_PARENT" \
  FM_TEST_MATE_DETAILS_MARK="$foreign_details" FM_TEST_MATE_AGENT_STATUS=unregistered \
  publish_local_parent codex-rs "$NOW_TWO" "$EPOCH_TWO" || fail "foreign pane prevented summary publication"
jq -e '(.valid | not) and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
  and .endpoint.exists == false)' "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
  || fail "parent summary did not reject the foreign Herdr pane"
[ ! -e "$foreign_details" ] || fail "an observation requested the foreign Herdr pane's details"
recovery=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_COMMAND=less FM_TEST_MATE_HOME="$LOCAL_MATE" \
  FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 FM_BACKEND_HERDR_ENDPOINT_META="$LOCAL_PARENT/state/local-mate.meta" \
  bash -c '. "$1/bin/fm-backend.sh"; fm_backend_agent_state herdr fmtest:w1:p1' bash "$ROOT")
[ "$recovery" = alive ] || fail "a pager with a lingering Herdr registration must remain unsafe to replace"
assert_local_parent_unverified() {
  jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
    and .invalidity.ids == ["local-mate"]
    and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
      and .endpoint.exists == true and .endpoint.agent_alive == "unknown")' \
    "$LOCAL_PARENT/state/home-summary.json" >/dev/null \
    || fail "$1 vouched for the child ledger"
}
herdr_process_details="$TMP_ROOT/herdr-process-details"
for registration in working unregistered; do
  mate_state=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_DETAILS_MARK="$herdr_process_details" \
    FM_TEST_MATE_AGENT_STATUS="$registration" read_local_mate)
  assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' \
    "direct read withholds the Herdr ledger for a $registration registration"
  PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_DETAILS_MARK="$herdr_process_details" \
    FM_TEST_MATE_AGENT_STATUS="$registration" publish_local_parent codex-rs "$NOW_TWO" "$EPOCH_TWO" \
    || fail "Herdr pane with $registration registration prevented summary publication"
  assert_local_parent_unverified "Herdr pane with $registration registration"
  [ ! -e "$herdr_process_details" ] || fail "the Herdr ledger observer requested unbound process details"
done
stall_marker="$TMP_ROOT/pane-get.stalled"
PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_STALL_OBSERVATION='pane get' \
  FM_TEST_MATE_STALL_MARKER="$stall_marker" FM_SNAPSHOT_CREW_STATE_TIMEOUT=3 FM_HOME_SUMMARY_TIMEOUT=12 \
  publish_local_parent codex-rs "$NOW_TWO" "$EPOCH_TWO" \
  || fail "a stalled Herdr pane lookup prevented the parent refresh from publishing"
[ -e "$stall_marker" ] || fail "the snapshot did not reach the stalled Herdr pane lookup"
jq -e '(.valid | not) and .invalidity.kind == "child_current_unavailable"
  and any(.endpoints[]; .id == "local-mate" and .state == "unknown"
    and .endpoint.exists == null and .endpoint.agent_alive == "unknown")' \
  "$LOCAL_PARENT/state/home-summary.json" >/dev/null || fail "a stalled Herdr pane lookup was not reported as unknown"

record_local_mate "worktree=$LOCAL_MATE"
FM_TEST_MATE_PID=1002 publish_local_parent claude "$NOW_TWO" "$EPOCH_TWO" || fail "tmux parent refresh with Claude did not publish"
assert_local_parent_unverified "tmux Claude process in the recorded Codex window"
mate_state=$(FM_TEST_MATE_PID=1002 read_local_mate)
assert_contains "$mate_state" 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' \
  "direct tmux observation must preserve pane presence without attributing the agent"
cat > "$TMP_ROOT/watch-proc-read.bash" <<'SH'
read() {
  if [[ /dev/fd/0 -ef "$FM_TEST_PROC_ARGS_FILE" ]]; then
    touch "$FM_TEST_PROC_ARGS_MARK"
    if [ -n "${FM_TEST_PROC_NEW_CWD:-}" ]; then
      ln -sfn "$FM_TEST_PROC_NEW_CWD" "${FM_TEST_PROC_ARGS_FILE%/*}/cwd"
    fi
  fi
  builtin read "$@"
}
SH
BASH_ENV="$TMP_ROOT/watch-proc-read.bash" FM_TEST_PROC_ARGS_FILE="$LOCAL_PROC/1001/cmdline" \
  FM_TEST_PROC_ARGS_MARK="$TMP_ROOT/owned-tmux-args" publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
  || fail "tmux parent refresh with an owned process did not publish"
assert_local_parent_alive
[ -e "$TMP_ROOT/owned-tmux-args" ] || fail "the fixture did not detect the owned process's cmdline read"
BASH_ENV="$TMP_ROOT/watch-proc-read.bash" FM_TEST_PROC_ARGS_FILE="$LOCAL_PROC/1004/cmdline" \
  FM_TEST_MATE_PID=1004 FM_TEST_PROC_ARGS_MARK="$TMP_ROOT/foreign-tmux-args" \
  publish_local_parent codex "$NOW_TWO" "$EPOCH_TWO" \
  || fail "tmux parent refresh with a foreign cwd did not publish"
assert_local_parent_unverified "tmux Codex running from a foreign home"
[ ! -e "$TMP_ROOT/foreign-tmux-args" ] || fail "tmux inspected a foreign foreground process's arguments"
for pid in 1000 1001; do
  cwd_mark="$TMP_ROOT/cwd-changed-$pid"
  mate_state=$(BASH_ENV="$TMP_ROOT/watch-proc-read.bash" FM_TEST_MATE_PID="$pid" \
    FM_TEST_PROC_ARGS_FILE="$LOCAL_PROC/$pid/cmdline" FM_TEST_PROC_ARGS_MARK="$cwd_mark" \
    FM_TEST_PROC_NEW_CWD="$LOCAL_PARENT" read_local_mate)
  [ -e "$cwd_mark" ] || fail "the cwd fixture did not reach process identification"
  assert_contains "$mate_state" 'endpoint present, agent unverified' \
    "a process that changed cwd must leave the pane's liveness unverified"
  ln -sfn "$LOCAL_MATE" "$LOCAL_PROC/$pid/cwd"
done
fm_test_record_proc "$LOCAL_PROC" 1008 codex-aarch64-a "$LOCAL_MATE"
printf '%s\0' /fixture/codex-aarch64-apple-darwin > "$LOCAL_PROC/1008/cmdline"
FM_TEST_MATE_PID=1008 publish_local_parent codex-aarch64-a "$NOW_TWO" "$EPOCH_TWO" \
  || fail "tmux parent refresh with target-suffixed Codex did not publish"
assert_local_parent_alive
printf '%s\0' /fixture/codex-aarch64-apple-darwin-helper > "$LOCAL_PROC/1008/cmdline"
FM_TEST_MATE_PID=1008 publish_local_parent codex-aarch64-a "$NOW_TWO" "$EPOCH_TWO" \
  || fail "tmux parent refresh with a similarly named process did not publish"
assert_local_parent_unverified "tmux process with truncated Codex name and unrelated argv0"
FM_TEST_META_HARNESS='exec' record_local_mate "worktree=$LOCAL_MATE"
mate_state=$(FM_TEST_MATE_PID=1000 read_local_mate)
[ "$mate_state" = 'state: unknown · source: none · no current-state source available (endpoint present, agent unverified)' ] \
  || fail "the standalone read attributed raw launch liveness to a shell supervisor"
FM_TEST_MATE_PID=1000 publish_local_parent bash "$NOW_TWO" "$EPOCH_TWO" \
  || fail "raw tmux launch prevented summary publication"
assert_local_parent_unverified "raw tmux launch with a shell supervisor"
while read -r harness command verdict; do
  fm_test_record_proc "$LOCAL_PROC" 1010 "${command##*/}" "$LOCAL_MATE"
  printf '%s\0' "$command" > "$LOCAL_PROC/1010/cmdline"
  FM_TEST_META_HARNESS="$harness" record_local_mate "worktree=$LOCAL_MATE"
  FM_TEST_MATE_PID=1010 publish_local_parent "${command##*/}" "$NOW_TWO" "$EPOCH_TWO" \
    || fail "parent refresh with $command did not publish"
  if [ "$verdict" = valid ]; then
    assert_local_parent_alive
  else
    assert_local_parent_unverified "$command registered as $harness"
  fi
done <<'CASES'
claude claude valid
claude /fixture/.local/share/claude/versions/2.1.220 valid
claude /fixture/claude/01-check unknown
claude /fixture/.local/share/claude/versions/2.1.220-helper unknown
claude claude-helper unknown
opencode opencode valid
opencode opencode-helper unknown
grok grok valid
grok grok-helper unknown
CASES
FM_TEST_META_HARNESS=pi record_local_mate "worktree=$LOCAL_MATE"
env_mark="$TMP_ROOT/pi-environment-read"
printf 'FM_PI_HARNESS=pi\0' > "$LOCAL_PROC/1006/environ"
BASH_ENV="$TMP_ROOT/watch-proc-read.bash" FM_TEST_PROC_ARGS_FILE="$LOCAL_PROC/1006/environ" \
  FM_TEST_PROC_ARGS_MARK="$env_mark" FM_TEST_MATE_PID=1006 \
  publish_local_parent pi "$NOW_TWO" "$EPOCH_TWO" || fail "parent refresh for Pi on tmux did not publish"
assert_local_parent_unverified "unsupported Pi process"
[ ! -e "$env_mark" ] || fail "tmux observation read the Pi process environment"
FM_TEST_META_HARNESS=pi record_local_herdr_mate
recovery=$(PATH="$LOCAL_HERDR_BIN:$PATH" FM_TEST_MATE_COMMAND=pi FM_TEST_MATE_HOME="$LOCAL_MATE" \
  FM_TEST_MATE_PID=1006 FM_TEST_MATE_REGISTERED_HARNESS=pi FM_TEST_MATE_AGENT_STATUS=unknown \
  FM_BACKEND_HERDR_ENDPOINT_META="$LOCAL_PARENT/state/local-mate.meta" \
  bash -c '. "$1/bin/fm-backend.sh"; fm_backend_agent_state herdr fmtest:w1:p1' bash "$ROOT")
[ "$recovery" = unreadable ] || fail "Herdr recovery accepted an unknown agent turn status"
pass "tmux liveness requires registered process ownership and Herdr withholds unbound observations"

darwin_mate_home_probe() {
  FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proc" bash -c '
    . "$1/bin/fm-agent-process-lib.sh"
    fixture_home=$2
    fixture_executable=$4
    foreign_home=$5
    uname() { printf "Darwin\n"; }
    ps() {
      [[ " $* " = *" -p 1006 "* ]] || return 1
      case "${*: -1}" in
        lstart=) printf "Thu Dec 10 08:00:00 2026\n" ;;
        ucomm=|comm=)
          if [ -n "${FM_TEST_MATE_CWD_MARK:-}" ]; then touch "$FM_TEST_MATE_CWD_MARK"; fi
          printf "%s\n" "$fixture_executable" ;;
        args=) touch "$FM_TEST_MATE_ARGS_MARK"; printf "%s\n" "$fixture_executable" ;;
        *) return 1 ;;
      esac
    }
    lsof() {
      [ "$3" = 1006 ] || return 1
      if [ -e "${FM_TEST_MATE_CWD_MARK:-}" ]; then
        printf "n%s\n" "$foreign_home"
      else
        printf "n%s\n" "${FM_TEST_MATE_CWD:-$fixture_home}"
      fi
    }
    python3() { touch "$FM_TEST_MATE_ENV_MARK"; return 1; }
    fm_agent_process_state_at_home 1006 "$3" "$fixture_home"
  ' bash "$ROOT" "$LOCAL_MATE" "$1" "$2" "$LOCAL_PARENT"
}
export FM_TEST_MATE_ARGS_MARK="$TMP_ROOT/darwin-process-args" \
  FM_TEST_MATE_ENV_MARK="$TMP_ROOT/darwin-process-env"
[ "$(darwin_mate_home_probe codex codex)" = agent ] || fail "Darwin Codex executable did not match its recorded home"
[ "$(darwin_mate_home_probe claude zsh)" = shell ] || fail "Darwin shell in the recorded home was not identified"
[ -z "$(FM_TEST_MATE_CWD_MARK="$TMP_ROOT/darwin-shell-cwd-changed" darwin_mate_home_probe claude zsh)" ] \
  || fail "Darwin returned a shell verdict after the process left its recorded home"
[ -z "$(FM_TEST_MATE_CWD="$LOCAL_PARENT" darwin_mate_home_probe codex codex)" ] \
  || fail "Darwin Codex executable matched a foreign home"
[ -z "$(FM_TEST_MATE_CWD_MARK="$TMP_ROOT/darwin-cwd-changed" darwin_mate_home_probe codex codex)" ] \
  || fail "Darwin Codex executable matched after leaving its home"
[ -e "$TMP_ROOT/darwin-cwd-changed" ] || fail "Darwin cwd fixture did not reach process identification"
[ -z "$(darwin_mate_home_probe pi pi)" ] || fail "Darwin reported liveness for the unsupported Pi harness"
[ ! -e "$FM_TEST_MATE_ARGS_MARK" ] || fail "Darwin observation requested a private argument snapshot"
[ ! -e "$FM_TEST_MATE_ENV_MARK" ] || fail "Darwin observation requested a private environment snapshot"
unset FM_TEST_MATE_ARGS_MARK FM_TEST_MATE_ENV_MARK
pass "Darwin liveness uses executable identity without private process snapshots"

PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/watch.out" 2> "$TMP_ROOT/watch.err" &
WATCH_PID=$!
i=0
while [ ! -e "$HOME_DIR/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$HOME_DIR/state/.last-watcher-beat" ] \
  || fail "the real watcher did not begin polling: $(cat "$TMP_ROOT/watch.err" 2>/dev/null)"
printf 'blocked [key=fixture-dependency]: waiting for the fixture dependency\n' \
  >> "$HOME_DIR/state/ledger-task.status"
wait_for_ledger_generation "$NOW_TWO" \
  || fail "a status append did not refresh the ledger within the watcher cadence"
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=

run_producer "$NOW_TWO" "$EPOCH_TWO" > "$TMP_ROOT/fresh-summary.json" \
  || fail "fresh secondmate-home-summary production failed"
jq -S 'del(.generated, .generated_epoch)' "$HOME_DIR/state/home-summary.json" \
  > "$TMP_ROOT/published-normalized.json"
jq -S 'del(.generated, .generated_epoch)' "$TMP_ROOT/fresh-summary.json" \
  > "$TMP_ROOT/fresh-normalized.json"
cmp -s "$TMP_ROOT/published-normalized.json" "$TMP_ROOT/fresh-normalized.json" \
  || fail "the status-triggered ledger differed from the real fresh producer"
pass "watcher-carried status append publishes the real home summary"

# A structured in-flight inventory above Linux MAX_ARG_STRLEN must remain
# publishable through both fleet snapshot modes and the real home-summary writer.
mkdir -p "$LARGE_HOME/state" "$LARGE_HOME/data" "$LARGE_HOME/config" \
  "$LARGE_HOME/projects"
printf '# Seeded Firstmate home\n' > "$LARGE_HOME/AGENTS.md"
printf 'large\n' > "$LARGE_HOME/.fm-secondmate-home"
large_id_suffix=$(printf 'i%.0s' $(seq 1 110))
{
  printf '%s\n' '## In flight'
  i=1
  while [ "$i" -le 1200 ]; do
    printf '%s\n' "- [ ] orphan-$i-$large_id_suffix - Missing metadata (repo: firstmate) (kind: ship)"
    i=$((i + 1))
  done
  printf '%s\n' '' '## Queued' '' '## Done'
} > "$LARGE_HOME/data/backlog.md"
[ "$(wc -c < "$LARGE_HOME/data/backlog.md")" -gt 131072 ] \
  || fail "large in-flight fixture did not exceed the per-argument limit"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --json > "$TMP_ROOT/large-snapshot.json" \
  || fail "fleet snapshot json mode failed for a large backlog"
jq -e '.schema == "fm-fleet-snapshot.v1"
  and (.backlog.records | length) == 1200
  and (.main_inventory.orphan_in_flight | length) == 1200' \
  "$TMP_ROOT/large-snapshot.json" >/dev/null \
  || fail "large fleet snapshot did not preserve the orphan inventory"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --secondmate-home-summary > "$TMP_ROOT/large-summary.json" \
  || fail "secondmate home-summary mode failed for a large backlog"
jq -e '.schema == "fm-secondmate-home-summary.v1"' "$TMP_ROOT/large-summary.json" \
  >/dev/null || fail "large secondmate home-summary output was not valid"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "home-summary writer failed for a large backlog"
jq -e '.schema == "fm-secondmate-home-summary.v1"' \
  "$LARGE_HOME/state/home-summary.json" >/dev/null \
  || fail "large secondmate home-summary was not published"
pass "large backlog snapshots and home-summary publication stay within exec limits"

atomic_home="$TMP_ROOT/atomic-home"
mkdir -p "$atomic_home/data"
for projection in fleet writer; do
  atomic_read="$TMP_ROOT/atomic-$projection"
  printf '%s\n' '## In flight' '' '## Queued' \
    '- [ ] initial-row - Initial task (repo: firstmate) (kind: ship)' '' '## Done' \
    > "$atomic_home/data/backlog.md"
  sed 's/initial-row - Initial task/atomic-update - Replacement task/' "$atomic_home/data/backlog.md" \
    > "$atomic_home/data/backlog.next"
  if [ "$projection" = fleet ]; then projection_args=("$SNAPSHOT" --json); else projection_args=("$WRITER"); fi
  PATH="$late_probe_bin:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$atomic_home" \
    FM_TEST_REAL_HEAD="$real_head" FM_TEST_REAL_JQ="$real_jq" FM_TEST_REAL_HASH="$real_hash" \
    FM_TEST_REAL_CHECKOUT_NODE="$real_checkout_node" FM_TEST_REAL_CHECKOUT_SED="$real_checkout_sed" FM_TEST_REAL_GIT="$real_git" \
    NODE_OPTIONS="--require=$TMP_ROOT/ancestor-watch-permissions.cjs" FM_TEST_UNLISTABLE_ANCESTOR="$TMP_ROOT" \
    FM_TEST_READ_BACKLOG="$atomic_read.reads" FM_TEST_BACKLOG_RELAUNCH_READ=3 \
    FM_TEST_BACKLOG_REPLACEMENT="$atomic_home/data/backlog.next" FM_TEST_BACKLOG_OLD_PARSE="$atomic_read.old.json" \
    "${projection_args[@]}" > "$atomic_read.json" || fail "$projection failed during atomic backlog replacement"
  jq -e '[.records[].id] == ["initial-row"]' "$atomic_read.old.json" >/dev/null \
    || fail "the final $projection parse did not read the open descriptor of the old backlog"
  if [ "$projection" = fleet ]; then
    jq -e '.main_inventory.valid and [.backlog.records[].id] == ["atomic-update"]' "$atomic_read.json" >/dev/null \
      || fail "Fleet published stale backlog inventory after atomic replacement"
  else
    jq -e '.valid and [.queued[].id] == ["atomic-update"]' "$atomic_home/state/home-summary.json" >/dev/null \
      || fail "Home Summary published stale backlog inventory after atomic replacement"
  fi
done
pass "Fleet and Home Summary resample an atomically replaced backlog under a searchable ancestor"

mkdir -p "$STATELESS_HOME/data" "$STATELESS_HOME/config" \
  "$STATELESS_HOME/projects"
printf '%s\n' '## In flight' '' '## Queued' '' '## Done' \
  > "$STATELESS_HOME/data/backlog.md"
printf -- '- local-mate - Fixture (home: %s; scope: local fixture; projects: firstmate; added 2026-08-28)\n' \
  "$LOCAL_MATE" > "$STATELESS_HOME/data/secondmates.md"
(cd "$STATELESS_HOME" && PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME=. \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$SNAPSHOT" --json) > "$TMP_ROOT/stateless-snapshot.json" \
  || fail "fleet snapshot with a relative home failed without a state directory"
jq -e '.schema == "fm-fleet-snapshot.v1" and (.tasks | length) == 0
  and any(.secondmate_current.records[]; .id == "local-mate" and .registered
    and .current.state == "captain_decision" and .provenance.summary_valid == true
    and any(.decisions_open[]; .id == "mate-hold" and .source == "backlog"))' \
  "$TMP_ROOT/stateless-snapshot.json" >/dev/null \
  || fail "stateless fleet snapshot output was not valid"
[ ! -e "$STATELESS_HOME/state" ] \
  || fail "fleet snapshot created operational state for transport files"
pass "fleet snapshot transport does not require or mutate operational state"

mkdir -p "$LARGE_CHILD_HOME/state" "$LARGE_CHILD_HOME/data" \
  "$LARGE_CHILD_HOME/config" "$LARGE_CHILD_HOME/projects" "$LARGE_CHILD_HOME/bin"
printf '# Seeded Firstmate home\n' > "$LARGE_CHILD_HOME/AGENTS.md"
printf 'large-child\n' > "$LARGE_CHILD_HOME/.fm-secondmate-home"
{
  printf '%s\n' '## In flight'
  i=1
  while [ "$i" -le 600 ]; do
    printf '%s\n' "- [ ] orphan-$i-$large_id_suffix - Missing metadata (repo: firstmate) (kind: ship)"
    i=$((i + 1))
  done
  printf '%s\n' '' '## Queued' '' '## Done'
} > "$LARGE_CHILD_HOME/data/backlog.md"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_CHILD_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "large child home-summary publication failed"
large_child_bytes=$(wc -c < "$LARGE_CHILD_HOME/state/home-summary.json")
[ "$large_child_bytes" -gt 131072 ] && [ "$large_child_bytes" -le 262144 ] \
  || fail "large child ledger did not cross only the per-argument limit: $large_child_bytes"
mkdir -p "$LARGE_PARENT_HOME/state" "$LARGE_PARENT_HOME/data" \
  "$LARGE_PARENT_HOME/config" "$LARGE_PARENT_HOME/projects"
printf -- '- large-child - fixture domain (home: %s; scope: fixture work; projects: firstmate; added 2026-08-28)\n' \
  "$LARGE_CHILD_HOME" > "$LARGE_PARENT_HOME/data/secondmates.md"
printf '%s\n' '## In flight' '' '## Queued' '' '## Done' \
  > "$LARGE_PARENT_HOME/data/backlog.md"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_PARENT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --json > "$TMP_ROOT/large-parent-snapshot.json" \
  || fail "parent fleet snapshot failed for a large child ledger"
jq -e '.secondmate_current.records[0]
  | .provenance.summary_source == "local-ledger"
    and .invalidity.kind == "orphan_in_flight"
    and (.invalidity.ids | length) == 600' \
  "$TMP_ROOT/large-parent-snapshot.json" >/dev/null \
  || fail "parent fleet snapshot did not preserve the large child invalidity"
pass "parent snapshot consumes large child ledgers without argument transport"

mkdir -p "$CADENCE_HOME/state" "$CADENCE_HOME/data" "$CADENCE_HOME/config" \
  "$CADENCE_HOME/projects"
printf '# Seeded Firstmate home\n' > "$CADENCE_HOME/AGENTS.md"
printf 'cadence\n' > "$CADENCE_HOME/.fm-secondmate-home"
cat > "$CADENCE_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CADENCE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$WRITER" || fail "could not seed the cadence ledger"
touch -t 203801010000 "$CADENCE_HOME/state/home-summary.json"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CADENCE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=1 FM_SIGNAL_GRACE=0 \
  FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/cadence-watch.out" 2> "$TMP_ROOT/cadence-watch.err" &
WATCH_PID=$!
i=0
while [ ! -e "$CADENCE_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$CADENCE_HOME/state/.last-watcher-beat" ] \
  || fail "the cadence watcher did not complete its initial cycle"
python3 - "$CADENCE_HOME/data/backlog.md" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
path.write_text(text.replace("## Queued\n\n## Done", "## Queued\n- [ ] cadence-task - Publish without a status signal (repo: firstmate) (kind: ship)\n\n## Done"))
PY
i=0
while ! jq -e 'any(.queued[]; .id == "cadence-task")' \
  "$CADENCE_HOME/state/home-summary.json" >/dev/null 2>&1; do
  kill -0 "$WATCH_PID" 2>/dev/null \
    || fail "the cadence watcher exited before publishing the backlog-only change"
  [ "$i" -lt 80 ] \
    || fail "a backlog-only change did not refresh within the configured watcher cadence"
  sleep 0.1
  i=$((i + 1))
done
kill "$WATCH_PID" >/dev/null 2>&1 || true
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
pass "live watcher cadence bounds publication staleness without signals"

run_writer "$NOW_TWO" "$EPOCH_TWO" || fail "could not settle the ledger before the consumer check"
jq '.landed += [{id:"published-only",title:"Published ledger sentinel",kind:"ship",
                 completion:{verb:"merged",date:"2026-08-28"}}] | .counts.landed += 1
    | .counts.decisions_open = null | .omitted += [{surface:"decisions_open",count:null}]' \
  "$HOME_DIR/state/home-summary.json" > "$HOME_DIR/state/home-summary.with-landed-fixture"
mv -f "$HOME_DIR/state/home-summary.with-landed-fixture" "$HOME_DIR/state/home-summary.json"
mkdir -p "$PARENT_HOME/state" "$PARENT_HOME/data" "$PARENT_HOME/config" "$PARENT_HOME/projects"
printf -- '- mate - fixture domain (home: %s; scope: fixture work; projects: firstmate; added 2026-08-28)\n' \
  "$HOME_DIR" > "$PARENT_HOME/data/secondmates.md"
cat > "$PARENT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
fm_write_secondmate_meta "$PARENT_HOME/state/mate.meta" "$HOME_DIR" \
  "fmtest:fm-mate" firstmate claude
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$PARENT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$SNAPSHOT" --json > "$TMP_ROOT/parent-snapshot.json" \
  || fail "parent fleet snapshot failed"
jq -e '
  .secondmate_current.records[0].provenance.selected == "structured-home"
  and .secondmate_current.records[0].provenance.summary_source == "local-ledger"
  and .secondmate_current.records[0].current.state == "unknown"
  and .secondmate_current.records[0].reconcile_inventory == null
  and (.secondmate_current.records[0].active_children | length) == 0
  and (.secondmate_current.records[0].holds | length) == 0
  and .secondmate_current.records[0].counts.decisions_open == null
  and any(.secondmate_current.records[0].omitted[]; . == {surface:"decisions_open",count:null})
  and any(.secondmate_current.records[0].landed[]; .id == "published-only"
    and .title == "Published ledger sentinel" and .completion == {verb:"merged",date:"2026-08-28"})
  and any(.secondmate_landed.records[]; .home_id == "mate" and .id == "published-only")
' "$TMP_ROOT/parent-snapshot.json" >/dev/null \
  || fail "fleet snapshot did not consume the published local ledger: $(jq -c '.secondmate_current.records[0]' "$TMP_ROOT/parent-snapshot.json")"
pass "fleet snapshot reads the local ledger and withholds launch-unbound state"

# Restore the established ledger, then stop a real writer while its real producer
# is blocked in a current-state read. The prior ledger must remain byte-identical
# and valid because no partial producer output is ever published at its path.
run_writer "$NOW_TWO" "$EPOCH_TWO" || fail "could not restore the real ledger"
printf 'working: replacement summary is being computed\n' \
  >> "$HOME_DIR/state/ledger-task.status"
cp "$HOME_DIR/state/home-summary.json" "$TMP_ROOT/prior-ledger.json"
SLOW_MARKER="$TMP_ROOT/slow-no-mistakes.pid"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_TEST_NM_MARKER="$SLOW_MARKER" FM_TEST_NM_SLEEP=30 \
  "$WRITER" > "$TMP_ROOT/killed-writer.out" 2> "$TMP_ROOT/killed-writer.err" &
SLOW_WRITER_PID=$!
i=0
while [ ! -s "$SLOW_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$SLOW_WRITER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -s "$SLOW_MARKER" ] || fail "the real producer did not reach the controlled slow current-state read"
SLOW_NM_PID=$(cat "$SLOW_MARKER" 2>/dev/null || true)
writer_pgid=$(ps -o pgid= -p "$SLOW_WRITER_PID" 2>/dev/null | tr -d '[:space:]')
ancestor=$SLOW_NM_PID
child_pgid=
i=0
while [ "$i" -lt 20 ]; do
  ancestor_pgid=$(ps -o pgid= -p "$ancestor" 2>/dev/null | tr -d '[:space:]')
  parent=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d '[:space:]')
  if [ "$parent" = "$SLOW_WRITER_PID" ]; then
    if [ "$ancestor_pgid" != "$writer_pgid" ]; then
      SLOW_WORKER_PGID=$ancestor_pgid
    else
      SLOW_WORKER_PGID=$child_pgid
    fi
    break
  fi
  child_pgid=$ancestor_pgid
  ancestor=$parent
  i=$((i + 1))
done
case "$SLOW_WORKER_PGID" in
  ''|*[!0-9]*) fail "the bounded writer did not expose its worker process group" ;;
esac
[ "$SLOW_WORKER_PGID" != "$writer_pgid" ] \
  || fail "the bounded worker did not have an isolated process group"
kill -KILL -- "-$SLOW_WORKER_PGID" >/dev/null 2>&1 \
  || fail "the bounded writer process group could not be terminated"
wait "$SLOW_WRITER_PID" >/dev/null 2>&1 || true
SLOW_WRITER_PID=
SLOW_WORKER_PGID=
SLOW_NM_PID=
jq -e . "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "killing the writer exposed invalid JSON at the ledger path"
cmp -s "$TMP_ROOT/prior-ledger.json" "$HOME_DIR/state/home-summary.json" \
  || fail "killing the writer replaced the prior complete ledger"

# Observe the ledger continuously through one successful replacement. Every read
# must parse, and the final document must be the newly computed complete summary.
READER_FAILURE="$TMP_ROOT/reader-failure"
SUCCESS_MARKER="$TMP_ROOT/success-no-mistakes.pid"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_TEST_NM_MARKER="$SUCCESS_MARKER" FM_TEST_NM_SLEEP=1 \
  "$WRITER" > "$TMP_ROOT/success-writer.out" 2> "$TMP_ROOT/success-writer.err" &
SLOW_WRITER_PID=$!
while kill -0 "$SLOW_WRITER_PID" 2>/dev/null; do
  if ! jq -e . "$HOME_DIR/state/home-summary.json" >/dev/null 2>&1; then
    : > "$READER_FAILURE"
    break
  fi
done
if ! wait "$SLOW_WRITER_PID"; then
  SLOW_WRITER_PID=
  fail "successful atomic replacement failed: $(cat "$TMP_ROOT/success-writer.err" 2>/dev/null)"
fi
SLOW_WRITER_PID=
[ ! -e "$READER_FAILURE" ] || fail "a reader observed torn JSON during atomic replacement"
jq -e --arg now "$NOW_THREE" --argjson epoch "$EPOCH_THREE" '
  .generated == $now and .generated_epoch == $epoch
' "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "the successful replacement did not publish the new complete document"
pass "writer kill and replacement preserve an atomic JSON ledger"

# Best-effort mode is the contract used by every lifecycle trigger. A failed
# producer records the failure and returns success without touching the ledger.
FAILBIN="$TMP_ROOT/failbin"
mkdir -p "$FAILBIN"
cat > "$FAILBIN/jq" <<'SH'
#!/usr/bin/env bash
exit 7
SH
chmod +x "$FAILBIN/jq"
cp "$HOME_DIR/state/home-summary.json" "$TMP_ROOT/before-best-effort.json"
PATH="$FAILBIN:$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" --best-effort \
  || fail "best-effort refresh propagated its producer failure"
cmp -s "$TMP_ROOT/before-best-effort.json" "$HOME_DIR/state/home-summary.json" \
  || fail "failed best-effort refresh changed the prior ledger"
grep -F 'summary producer failed' "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "best-effort refresh did not log its failure"
pass "best-effort publication logs and continues"

LOCK_MARKER="$TMP_ROOT/lock-held"
rm -f "$HOME_DIR/state/.home-summary-refresh.log"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 30
' _ "$ROOT" "$HOME_DIR" "$LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$LOCK_MARKER" ] || fail "could not hold the publication lock for timeout coverage"
started=$(date +%s)
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_HOME_SUMMARY_TIMEOUT=1 "$WRITER" --best-effort \
  || fail "lock timeout changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 4 ] || fail "best-effort refresh waited $elapsed seconds on its lock"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_HOME_SUMMARY_TIMEOUT=1 "$WRITER" --best-effort \
  || fail "repeated lock timeout changed the best-effort caller result"
[ "$(grep -c 'refresh exceeded its 1-second deadline' "$HOME_DIR/state/.home-summary-refresh.log" 2>/dev/null || true)" -ge 2 ] \
  || fail "repeated publication lock timeouts vanished from failure reporting"
kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
pass "best-effort refresh bounds publication lock acquisition"

HANGBIN="$TMP_ROOT/hangbin"
REAL_JQ=$(command -v jq)
mkdir -p "$HANGBIN"
cat > "$HANGBIN/jq" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.home-summary.json.*) sleep 30 ;;
  esac
done
exec "$FM_TEST_REAL_JQ" "$@"
SH
chmod +x "$HANGBIN/jq"
started=$(date +%s)
PATH="$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=1 \
  "$WRITER" --best-effort \
  || fail "validation timeout changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 4 ] || fail "best-effort refresh waited $elapsed seconds on validation"
grep -F 'refresh exceeded its 1-second deadline' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "publication validation timeout was not logged"
pass "best-effort refresh bounds validation and publication"

MKBIN="$TMP_ROOT/mkdir-hangbin"
REAL_MKDIR=$(command -v mkdir)
mkdir -p "$MKBIN"
cat > "$MKBIN/mkdir" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_TEST_STALLED_STATE" ]; then
    sleep 30
  fi
done
exec "$FM_TEST_REAL_MKDIR" "$@"
SH
chmod +x "$MKBIN/mkdir"
started=$(date +%s)
PATH="$MKBIN:$FAKEBIN:$PATH" FM_TEST_REAL_MKDIR="$REAL_MKDIR" \
  FM_TEST_STALLED_STATE="$HOME_DIR/state" FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=1 \
  "$WRITER" --best-effort >/dev/null 2>"$TMP_ROOT/stalled-state.err" \
  || fail "state initialization timeout changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 6 ] \
  || fail "best-effort refresh waited $elapsed seconds before bounded state initialization"
pass "best-effort refresh bounds state initialization"

SIGNALBIN="$TMP_ROOT/signalbin"
SIGNAL_MARKER="$TMP_ROOT/worker-signaled"
REAL_ENV=$(command -v env)
mkdir -p "$SIGNALBIN"
cat > "$SIGNALBIN/env" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$FM_TEST_SIGNAL_MARKER" ]; then
  : > "$FM_TEST_SIGNAL_MARKER"
  exit 143
fi
exec "$FM_TEST_REAL_ENV" "$@"
SH
chmod +x "$SIGNALBIN/env"
rm -f "$HOME_DIR/state/.home-summary-refresh.log"
PATH="$SIGNALBIN:$FAKEBIN:$PATH" FM_TEST_REAL_ENV="$REAL_ENV" \
  FM_TEST_SIGNAL_MARKER="$SIGNAL_MARKER" FM_TIMEOUT_MECHANISM_OVERRIDE=bash \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" "$WRITER" --best-effort \
  || fail "worker termination changed the best-effort caller result"
grep -F 'refresh worker failed with exit 143' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "worker termination was not logged at the parent boundary"
pass "best-effort refresh logs worker termination"

rm -f "$SIGNAL_MARKER" "$HOME_DIR/state/.home-summary-refresh.log"
mkdir "$HOME_DIR/state/.home-summary-refresh.log"
if ! PATH="$SIGNALBIN:$FAKEBIN:$PATH" FM_TEST_REAL_ENV="$REAL_ENV" \
  FM_TEST_SIGNAL_MARKER="$SIGNAL_MARKER" FM_TIMEOUT_MECHANISM_OVERRIDE=bash \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" WRITER="$WRITER" python3 - <<'PY'
import os
import subprocess
import time

read_fd, write_fd = os.pipe()
os.set_blocking(write_fd, False)
try:
    while True:
        os.write(write_fd, b"x" * 4096)
except BlockingIOError:
    pass
os.set_blocking(write_fd, True)
started = time.monotonic()
try:
    result = subprocess.run(
        [os.environ["WRITER"], "--best-effort"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=write_fd,
        env=os.environ,
        timeout=7,
    )
finally:
    os.close(write_fd)
    os.close(read_fd)
elapsed = time.monotonic() - started
if result.returncode != 0:
    raise SystemExit(f"blocked failure logger changed caller result: {result.returncode}")
if elapsed >= 6:
    raise SystemExit(f"blocked failure logger exceeded its bound: {elapsed:.2f}s")
PY
then
  fail "best-effort failure reporting was not fully bounded"
fi
pass "best-effort refresh bounds failure reporting fallback"

PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "an unavailable failure record blocked valid publication"
jq -e --arg now "$NOW_ONE" '.generated == $now' \
  "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "valid publication did not replace the ledger with an unavailable failure record"
rmdir "$HOME_DIR/state/.home-summary-refresh.log"
pass "valid publication ignores an unavailable failure record"

# --- publication cost, beacon isolation, and failure discoverability ---------
#
# The three regressions below all came from one live incident: in a real home
# whose tasks had accumulated ordinary status history, the producer needed
# minutes, so publication burned its whole deadline on every attempt, never
# published, starved the watcher's liveness beacon while it did, and said
# nothing about any of it because --best-effort is deliberately non-fatal.

# Publication cost must scale with what a home actually accumulates. Status
# history is append-only and unbounded, and the producer folds every task's
# whole stream, so an ordinary long-lived home is the real input - not the
# one-line log a freshly seeded fixture has. This home carries a status log of
# realistic width and depth and must still publish inside a deadline well under
# the default one.
COST_HOME="$TMP_ROOT/cost-home"
mkdir -p "$COST_HOME/state" "$COST_HOME/data" "$COST_HOME/config" \
  "$COST_HOME/projects/task"
printf '# Seeded Firstmate home\n' > "$COST_HOME/AGENTS.md"
printf 'cost\n' > "$COST_HOME/.fm-secondmate-home"
fm_git_init_commit "$COST_HOME/projects/task"
cat > "$COST_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] cost-task - Publish from an accumulated home (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
fm_write_meta "$COST_HOME/state/cost-task.meta" \
  "window=fmtest:fm-cost-task" \
  "worktree=$COST_HOME/projects/task" \
  "project=firstmate" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "spawn_gen=fm.cost123456"
cost_busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$COST_HOME/state" cost-task)
"$ROOT/bin/fm-busy-event.sh" apply "$COST_HOME/state" cost-task idle \
  --gen "$cost_busy_gen" --source claude-hook --event stop
python3 - "$COST_HOME/state/cost-task.status" <<'PY'
import sys
note = ("the crewmate ran validation and reported checks on the branch "
        "after review ") * 25
with open(sys.argv[1], "w") as handle:
    for i in range(300):
        handle.write(f"working: {note}({i})\n")
    handle.write("needs-decision [key=cost-gate]: which base to rebuild from\n")
PY
for cost_index in $(seq 2 32); do
  cp "$COST_HOME/state/cost-task.meta" "$COST_HOME/state/cost-$cost_index.meta"
  cp "$COST_HOME/state/cost-task.status" "$COST_HOME/state/cost-$cost_index.status"
  sed -i.bak "/^## Queued/i\\
- [ ] cost-$cost_index - Fixture worker (repo: firstmate) (kind: ship) (since 2026-08-28)" "$COST_HOME/data/backlog.md"
  rm -f "$COST_HOME/data/backlog.md.bak"
done
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$COST_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  FM_HOME_SUMMARY_TIMEOUT=45 "$WRITER" --best-effort \
  || fail "accumulated-home publication changed the best-effort caller result"
[ -f "$COST_HOME/state/home-summary.json" ] \
  || fail "an accumulated home did not publish within a 45-second deadline: $(cat "$COST_HOME/state/.home-summary-refresh.log" 2>/dev/null)"
jq -e --arg home "$COST_HOME" '
  .schema == "fm-secondmate-home-summary.v1"
  and .home == $home
  and .counts.endpoints == 32
  and any(.decisions_open[]; .key == "cost-gate")
' "$COST_HOME/state/home-summary.json" >/dev/null \
  || fail "the accumulated home published a ledger missing its open decision"
pass "publication completes on a home carrying accumulated status history"

# One unreachable home must not extend publication without limit. A remote
# secondmate's current state is read over ssh, and ssh's own dead-peer detection
# deliberately never kills a slow-but-alive remote command, so nothing under the
# producer bounds that read on its own. Point the transport at a stub that never
# answers and require the producer to return anyway, reporting that home as
# unknown rather than waiting on it.
REMOTE_HOME="$TMP_ROOT/remote-home"
mkdir -p "$REMOTE_HOME/state" "$REMOTE_HOME/data" "$REMOTE_HOME/config" \
  "$REMOTE_HOME/projects" "$TMP_ROOT/sshbin"
printf '# Seeded Firstmate home\n' > "$REMOTE_HOME/AGENTS.md"
printf 'remote\n' > "$REMOTE_HOME/.fm-secondmate-home"
cat > "$REMOTE_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] rsm - Read remote current state (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
cat > "$REMOTE_HOME/data/secondmates.md" <<'EOF'
- rsm - remote test domain (host: remote-mac; root: /remote/root; home: /remote/home; scope: remote testing; projects: alpha; added 2026-08-02)
EOF
fm_write_meta "$REMOTE_HOME/state/rsm.meta" \
  "window=remote:rsm" \
  "endpoint_task_id=rsm" \
  "worktree=/remote/home/never-locally-present" \
  "harness=claude" \
  "kind=secondmate" \
  "mode=secondmate" \
  "home=/remote/home" \
  "remote_host=remote-mac" \
  "remote_root=/remote/root" \
  "remote_backend=herdr" \
  "remote_herdr_session=fm-remote" \
  "remote_target=fm-remote:w1:p1"
cat > "$TMP_ROOT/sshbin/stalled-ssh" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_SSH_CALLED"
cat > /dev/null
sleep 60
SH
chmod +x "$TMP_ROOT/sshbin/stalled-ssh"
started=$(date +%s)
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REMOTE_HOME" \
  FM_SSH_BIN="$TMP_ROOT/sshbin/stalled-ssh" FM_TEST_SSH_CALLED="$TMP_ROOT/stalled-ssh.called" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  FM_SNAPSHOT_CREW_STATE_TIMEOUT=2 \
  "$SNAPSHOT" --secondmate-home-summary > "$TMP_ROOT/stalled-summary.json" \
  || fail "an unreachable remote home failed the whole producer"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 40 ] \
  || fail "the producer waited $elapsed seconds despite skipping remote endpoint state"
[ ! -e "$TMP_ROOT/stalled-ssh.called" ] \
  || fail "the producer issued a remote per-task state probe"
jq -e '
  .schema == "fm-secondmate-home-summary.v1"
  and .valid == false
  and .state == "unknown"
  and .invalidity.kind == "child_current_unavailable"
  and (.invalidity.ids == ["rsm"])
  and any(.endpoints[]; .id == "rsm" and .state == "unknown")
' "$TMP_ROOT/stalled-summary.json" >/dev/null \
  || fail "an unreachable remote task was not reported as unknown"
pass "producer skips remote per-task state probes"

remote_registry="$REMOTE_HOME/data/secondmates.md"
remote_registry_bytes=$(LC_ALL=C wc -c < "$remote_registry")
printf '# prose beyond the complete remote route\n' >> "$remote_registry"
remote_summary="$TMP_ROOT/remote-ledger.json"
jq -e 'select(.valid) | .home = "/remote/home"
  | .counts.decisions_open = null | .omitted += [{surface:"decisions_open",count:null}]' \
  "$TMP_ROOT/idle-home-ledger.json" > "$remote_summary" || fail "could not prepare a remote ledger fixture"
cat > "$TMP_ROOT/sshbin/ledger-ssh" <<'SH'
#!/usr/bin/env bash
exec cat "$FM_TEST_REMOTE_SUMMARY"
SH
chmod +x "$TMP_ROOT/sshbin/ledger-ssh"
for expected_source in remote-ledger remote-ledger-cache; do
  for registry_limit in "$remote_registry_bytes" "$((remote_registry_bytes + 1))"; do
    PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REMOTE_HOME" \
      FM_SSH_BIN="$TMP_ROOT/sshbin/ledger-ssh" FM_TEST_REMOTE_SUMMARY="$remote_summary" \
      FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
      FM_SNAPSHOT_REGISTRY_BYTES="$registry_limit" "$SNAPSHOT" --json \
      | jq -e --arg source "$expected_source" '
          (.secondmate_current.registry.reasons | index("byte_limit") != null)
          and any(.secondmate_current.records[]; .id == "rsm" and .remote
            and .current.state == "no_active_work" and .provenance.summary_source == $source
            and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null}))
        ' >/dev/null || fail "registry byte limit $registry_limit excluded the complete route from $expected_source"
  done
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REMOTE_HOME" \
    FM_SSH_BIN="$TMP_ROOT/sshbin/ledger-ssh" FM_TEST_REMOTE_SUMMARY="$remote_summary" \
    FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
    "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
      any(.secondmates[]; .id == "rsm" and .state == "no_active_work")
      and any(.omitted[]; .surface == "secondmate rsm decisions_open inventory unavailable")
    ' >/dev/null || fail "Bearings lost remote decision-history availability from $expected_source"
  if [ "$expected_source" = remote-ledger ]; then rm "$remote_summary"; fi
done
pass "a complete remote route retains collection and cache eligibility"

jq -e 'select(.valid) | .home = "/remote/home"
  | .valid = false | .state = "unknown"
  | .invalidity = {kind:"unstructured_current",ids:[]} | .reason = "unstructured current backlog row"
  | .landed += [{id:"rejected-landed",title:"Rejected landed row",repo:"firstmate",kind:"ship",
                 completion:{verb:"merged",date:"2026-08-28"}}] | .counts.landed += 1
  | .counts.decisions_open = null | .omitted += [{surface:"decisions_open",count:null}]' \
  "$TMP_ROOT/idle-home-ledger.json" > "$remote_summary" || fail "could not prepare an invalid remote ledger fixture"
for expected_source in remote-ledger remote-ledger-cache; do
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REMOTE_HOME" \
    FM_SSH_BIN="$TMP_ROOT/sshbin/ledger-ssh" FM_TEST_REMOTE_SUMMARY="$remote_summary" \
    FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" "$SNAPSHOT" --json | jq -e '
      any(.secondmate_current.records[]; .id == "rsm" and .remote and .current.state == "unknown"
        and .reconcile_inventory.kind == "unstructured_current" and .decisions_open == []
        and .counts.decisions_open == null and any(.omitted[]; . == {surface:"decisions_open",count:null})
        and .landed == [] and .counts.landed == null and any(.omitted[]; . == {surface:"landed",count:null}))
      and all(.secondmate_landed.records[]; .id != "rejected-landed")
    ' >/dev/null || fail "Fleet lost inventory omissions or admitted landed rows from $expected_source"
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REMOTE_HOME" \
    FM_SSH_BIN="$TMP_ROOT/sshbin/ledger-ssh" FM_TEST_REMOTE_SUMMARY="$remote_summary" \
    FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
    "$ROOT/bin/fm-bearings-snapshot.sh" --json | jq -e '
      any(.secondmates[]; .id == "rsm" and .state == "unknown")
      and any(.omitted[]; .surface == "secondmate rsm decisions_open inventory unavailable")
    ' >/dev/null || fail "Bearings lost the invalid ledger decision-history omission from $expected_source"
  if [ "$expected_source" = remote-ledger ]; then unlink "$remote_summary"; fi
done

# The watcher's beacon is what the rest of supervision reads as proof it is
# alive. Publication is side-band, so no matter how long it takes, the beacon
# must keep advancing. Hold the publication lock for the whole observation
# window, then require the beacon to keep ticking anyway.
BEAT_HOME="$TMP_ROOT/beat-home"
mkdir -p "$BEAT_HOME/state" "$BEAT_HOME/data" "$BEAT_HOME/config" \
  "$BEAT_HOME/projects"
printf '# Seeded Firstmate home\n' > "$BEAT_HOME/AGENTS.md"
printf 'beat\n' > "$BEAT_HOME/.fm-secondmate-home"
cat > "$BEAT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
BEAT_LOCK_MARKER="$TMP_ROOT/beat-lock-held"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BEAT_HOME" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 120
' _ "$ROOT" "$BEAT_HOME" "$BEAT_LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$BEAT_LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$BEAT_LOCK_MARKER" ] || fail "could not stall publication for beacon coverage"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BEAT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=1 FM_HOME_SUMMARY_TIMEOUT=90 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/beat-watch.out" 2> "$TMP_ROOT/beat-watch.err" &
WATCH_PID=$!
i=0
while [ ! -e "$BEAT_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 200 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$BEAT_HOME/state/.last-watcher-beat" ] \
  || fail "the stalled-publication watcher never beat: $(cat "$TMP_ROOT/beat-watch.err" 2>/dev/null)"
beat_mtime() { python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime)' "$1"; }
seen=0
last=$(beat_mtime "$BEAT_HOME/state/.last-watcher-beat")
i=0
while [ "$seen" -lt 3 ] && [ "$i" -lt 200 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null \
    || fail "the stalled-publication watcher exited: $(cat "$TMP_ROOT/beat-watch.err" 2>/dev/null)"
  sleep 0.1
  now=$(beat_mtime "$BEAT_HOME/state/.last-watcher-beat")
  if [ "$now" != "$last" ]; then
    seen=$((seen + 1))
    last=$now
  fi
  i=$((i + 1))
done
[ "$seen" -ge 3 ] \
  || fail "the beacon advanced only $seen time(s) in 20 seconds while publication was stalled"
kill "$WATCH_PID" >/dev/null 2>&1 || true
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
pass "a stalled publication does not delay the watcher liveness beacon"

RESTART_HOME="$TMP_ROOT/restart-home"
mkdir -p "$RESTART_HOME/state" "$RESTART_HOME/data" "$RESTART_HOME/config" \
  "$RESTART_HOME/projects/task"
printf '# Seeded Firstmate home\n' > "$RESTART_HOME/AGENTS.md"
printf 'restart\n' > "$RESTART_HOME/.fm-secondmate-home"
fm_git_init_commit "$RESTART_HOME/projects/task"
cat > "$RESTART_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] restart-task - Preserve publication single flight (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
fm_write_meta "$RESTART_HOME/state/restart-task.meta" \
  "window=fmtest:fm-restart-task" \
  "worktree=$RESTART_HOME/projects/task" \
  "project=firstmate" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "spawn_gen=fm.restart123456"
RESTART_LOCK_MARKER="$TMP_ROOT/restart-lock-held"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 30
' _ "$ROOT" "$RESTART_HOME" "$RESTART_LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$RESTART_LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_LOCK_MARKER" ] || fail "could not hold the publication lock for restart coverage"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=999999 FM_HOME_SUMMARY_TIMEOUT=2 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/restart-watch-one.out" 2> "$TMP_ROOT/restart-watch-one.err" &
WATCH_PID=$!
i=0
while [ ! -e "$RESTART_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_HOME/state/.last-watcher-beat" ] \
  || fail "the first restart watcher did not begin polling"
printf 'needs-decision [key=restart-gate]: restart the watcher\n' \
  > "$RESTART_HOME/state/restart-task.status"
i=0
while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
  sleep 0.05
  i=$((i + 1))
done
kill -0 "$WATCH_PID" 2>/dev/null \
  && fail "the first restart watcher did not surface its actionable signal"
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
rm -f "$RESTART_HOME/state/.last-watcher-beat"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=999999 FM_HOME_SUMMARY_TIMEOUT=2 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/restart-watch-two.out" 2> "$TMP_ROOT/restart-watch-two.err" &
WATCH_PID=$!
i=0
while [ ! -e "$RESTART_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_HOME/state/.last-watcher-beat" ] \
  || fail "the replacement restart watcher did not begin polling"
sleep 4
[ ! -s "$RESTART_HOME/state/.home-summary-refresh.log" ] \
  || fail "watcher restart queued refreshes behind a live publication lock: $(cat "$RESTART_HOME/state/.home-summary-refresh.log")"
if ! kill -0 "$WATCH_PID" 2>/dev/null; then
  wait "$WATCH_PID" >/dev/null 2>&1 || true
  rm -f "$RESTART_HOME/state/.last-watcher-beat"
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
    FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=999999 FM_HOME_SUMMARY_TIMEOUT=2 \
    FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
    "$WATCH" > "$TMP_ROOT/restart-watch-three.out" 2> "$TMP_ROOT/restart-watch-three.err" &
  WATCH_PID=$!
  i=0
  while [ ! -e "$RESTART_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
    kill -0 "$WATCH_PID" 2>/dev/null || break
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$RESTART_HOME/state/.last-watcher-beat" ] \
    || fail "the recovery replacement watcher did not begin polling"
fi
kill -KILL "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
  FM_HOME_SUMMARY_IF_IDLE=1 "$WRITER" --best-effort \
  || fail "stale-lock recovery changed the best-effort caller result"
i=0
while [ ! -e "$RESTART_HOME/state/home-summary.json" ] && [ "$i" -lt 200 ]; do
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_HOME/state/home-summary.json" ] \
  || fail "a dead publication lock wedged publication"
kill "$WATCH_PID" >/dev/null 2>&1 || true
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
pass "publication remains single-flight across watcher restart"

# A publication that keeps failing is deliberately non-fatal to its caller, so
# the only way an operator learns about it is a session start saying so. Seed
# the home-local failure record a real failing home would have, and require the
# check a session start already runs to name it - then go quiet once the ledger
# is published again.
REPORT_HOME="$TMP_ROOT/report-home"
mkdir -p "$REPORT_HOME/state" "$REPORT_HOME/data" "$REPORT_HOME/config" \
  "$REPORT_HOME/projects"
printf '# Seeded Firstmate home\n' > "$REPORT_HOME/AGENTS.md"
printf 'report\n' > "$REPORT_HOME/.fm-secondmate-home"
cat > "$REPORT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
cat > "$REPORT_HOME/state/.home-summary-refresh.log" <<'EOF'
[2026-08-28T09:58:00Z] refresh exceeded its 60-second deadline
[2026-08-28T09:59:00Z] refresh exceeded its 60-second deadline
EOF
run_bootstrap_detect() {
  local threshold=${2:-2}
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" \
    FM_HOME_SUMMARY_FAILURE_REPORT="$threshold" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null
}

COMPAT_HOME="$TMP_ROOT/compat-home"
mkdir -p "$COMPAT_HOME/state" "$COMPAT_HOME/data" "$COMPAT_HOME/config" \
  "$COMPAT_HOME/projects"
printf '# Seeded Firstmate home\n' > "$COMPAT_HOME/AGENTS.md"
printf 'compat\n' > "$COMPAT_HOME/.fm-secondmate-home"
cat > "$COMPAT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$COMPAT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "could not seed the compatibility ledger"
cat > "$COMPAT_HOME/state/.home-summary-refresh.log" <<'EOF'
[2026-08-28T09:58:00Z] historical failure before publication
[2026-08-28T09:59:00Z] historical failure before publication
[2026-08-28T10:01:00Z] first failure after publication
EOF
compat_out=$(run_bootstrap_detect "$COMPAT_HOME")
case "$compat_out" in
  *HOME_SUMMARY:*)
    fail "historical failures satisfied the current publication threshold: $compat_out"
    ;;
esac
printf '[2026-08-28T10:02:00Z] second failure after publication\n' \
  >> "$COMPAT_HOME/state/.home-summary-refresh.log"
compat_out=$(run_bootstrap_detect "$COMPAT_HOME")
printf '%s\n' "$compat_out" | grep -F '2 failed attempt(s)' >/dev/null \
  || fail "current publication failures did not satisfy the report threshold: $compat_out"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$COMPAT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  "$WRITER" || fail "could not republish the compatibility ledger"
compat_out=$(run_bootstrap_detect "$COMPAT_HOME")
case "$compat_out" in
  *HOME_SUMMARY:*)
    fail "republishing did not scope retained failure history: $compat_out"
    ;;
esac
pass "bootstrap scopes retained failures to the current publication"

# A timed-out attempt can finish recording after a newer ledger is published.
# Its record must retain the attempt's ordering rather than look like a failure
# of the newer publication and keep the session-start diagnostic active.
ORDER_HOME="$TMP_ROOT/order-home"
ORDER_DATE_BIN="$TMP_ROOT/order-date-bin"
mkdir -p "$ORDER_HOME/state" "$ORDER_HOME/data" "$ORDER_HOME/config" \
  "$ORDER_HOME/projects" "$ORDER_DATE_BIN"
printf '# Seeded Firstmate home\n' > "$ORDER_HOME/AGENTS.md"
printf 'order\n' > "$ORDER_HOME/.fm-secondmate-home"
cat > "$ORDER_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
REAL_DATE=$(command -v date)
cat > "$ORDER_DATE_BIN/date" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 2 ] && [ "$1" = -u ] && [ "$2" = +%Y-%m-%dT%H:%M:%SZ ]; then
  python3 - "$FM_TEST_ORDER_START" "$FM_TEST_ORDER_EARLY" "$FM_TEST_ORDER_LATE" <<'PY'
import sys
import time

started = float(sys.argv[1])
print(sys.argv[2] if time.time() - started < 1 else sys.argv[3])
PY
  exit 0
fi
exec "$FM_TEST_REAL_DATE" "$@"
SH
chmod +x "$ORDER_DATE_BIN/date"
ORDER_LOCK_MARKER="$TMP_ROOT/order-lock-held"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$ORDER_HOME" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 30
' _ "$ROOT" "$ORDER_HOME" "$ORDER_LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$ORDER_LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$ORDER_LOCK_MARKER" ] || fail "could not hold the publication lock for ordering coverage"
order_started=$(python3 -c 'import time; print(time.time())')
PATH="$ORDER_DATE_BIN:$FAKEBIN:$PATH" FM_TEST_REAL_DATE="$REAL_DATE" \
  FM_TEST_ORDER_START="$order_started" FM_TEST_ORDER_EARLY="$NOW_ONE" \
  FM_TEST_ORDER_LATE="$NOW_THREE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$ORDER_HOME" FM_HOME_SUMMARY_TIMEOUT=2 \
  "$WRITER" --best-effort \
  || fail "ordered timeout changed the best-effort caller result"
kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$ORDER_HOME" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$WRITER" || fail "could not publish after the ordered timeout"
order_out=$(run_bootstrap_detect "$ORDER_HOME" 1)
case "$order_out" in
  *HOME_SUMMARY:*)
    fail "a pre-publication attempt was reported after the newer ledger: $order_out"
    ;;
esac
pass "failure records preserve refresh attempt ordering"

report_out=$(run_bootstrap_detect "$REPORT_HOME")
printf '%s\n' "$report_out" \
  | grep -F 'HOME_SUMMARY: this home has never published state/home-summary.json' \
    >/dev/null \
  || fail "a home that never published its ledger was reported as silent: $report_out"
printf '%s\n' "$report_out" \
  | grep -F '2 failed attempt(s)' >/dev/null \
  || fail "the publication report omitted the recorded failure count: $report_out"
printf '%s\n' "$report_out" \
  | grep -F 'refresh exceeded its 60-second deadline' >/dev/null \
  || fail "the publication report omitted the recorded reason: $report_out"

PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REPORT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  "$WRITER" || fail "could not publish the ledger that clears the report"
report_out=$(run_bootstrap_detect "$REPORT_HOME")
case "$report_out" in
  *HOME_SUMMARY:*)
    fail "a published ledger still reported stale publication failures: $report_out"
    ;;
esac
pass "repeated publication failure is reported at session start until it clears"
