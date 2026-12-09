#!/usr/bin/env bash
# Public-interface regressions for primary cold boot and readiness. All terminal
# commands and process views are fakes; sleep processes provide live PIDs for
# the existing session-lock owner's kill-0 and start-time checks.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-primary-start)
CODE="$TMP_ROOT/code"
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$CODE" "$FAKEBIN"
cp -R "$ROOT/bin" "$CODE/"
cp "$ROOT/tests/primary-start-herdr-fixture.py" "$FAKEBIN/herdr"
cp "$ROOT/tests/primary-start-herdr-fixture.py" "$FAKEBIN/ps"
chmod +x "$FAKEBIN/herdr" "$FAKEBIN/ps" "$CODE/bin/fm-primary-start.sh"
printf '#!/bin/sh\nexit 99\n' > "$FAKEBIN/claude"
chmod +x "$FAKEBIN/claude"
sleep 240 &
FM_PRIMARY_TEST_PID=$!
export FM_PRIMARY_TEST_PID
live_primary_pid=$FM_PRIMARY_TEST_PID
cleanup() {
  local pid
  for pid in "$live_primary_pid" "${successor_pid:-}" "${FM_PRIMARY_TEST_RIVAL_PID:-}"; do
    [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  done
  fm_test_cleanup
}
trap cleanup EXIT
export PATH="$FAKEBIN:$PATH"
export FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1
export FM_PRIMARY_TEST_STATE="$TMP_ROOT/server.json"
export FM_PRIMARY_TEST_LOG="$TMP_ROOT/cli.jsonl"
BIN="$CODE/bin/fm-primary-start.sh"
HOME_FIXTURE="$TMP_ROOT/home with spaces"
mkdir -p "$HOME_FIXTURE/state" "$HOME_FIXTURE/data" "$HOME_FIXTURE/config" "$HOME_FIXTURE/.claude"
git -C "$HOME_FIXTURE" init -q
ln -s "$CODE/bin" "$HOME_FIXTURE/bin"
: > "$HOME_FIXTURE/AGENTS.md"
cp "$ROOT/.claude/settings.json" "$HOME_FIXTURE/.claude/settings.json"

reset_world() {
  python3 - "$HOME_FIXTURE" <<'PY'
from pathlib import Path
import json, os
home = Path(__import__('sys').argv[1])
for directory in ('state', 'config', 'data'):
    for entry in (home/directory).iterdir():
        if entry.is_file() or entry.is_symlink():
            entry.unlink()
Path(os.environ['FM_PRIMARY_TEST_STATE']).write_text(json.dumps({'workspaces': [], 'panes': []}))
Path(os.environ['FM_PRIMARY_TEST_LOG']).write_text('')
PY
}
world() { python3 - "$@" <<'PY'
import json, os, sys
from pathlib import Path
p=Path(os.environ['FM_PRIMARY_TEST_STATE']); s=json.loads(p.read_text())
for arg in sys.argv[1:]:
    key,value=arg.split('=',1)
    s[key]=json.loads(value)
p.write_text(json.dumps(s))
PY
}
helm() { "$BIN" "$1" --home "$HOME_FIXTURE" --backend herdr --harness claude --session fixture "${@:2}"; }
capture() {
  RC=0
  OUT=$(helm "$@" 2>&1) || RC=$?
}
expect_rc() { [ "$RC" = "$1" ] || fail "expected exit $1, got $RC: $OUT"; }
contains() { case "$OUT" in *"$1"*) ;; *) fail "missing '$1': $OUT" ;; esac; }
no_mutation() {
  python3 - <<'PY'
import json, os
rows=[json.loads(l)['args'] for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
assert not any(r[0]=='server' or r[:2] in [['workspace','create'],['tab','create'],['pane','run'],['agent','rename']] for r in rows), rows
PY
}
initialize_primary() {
  local identity start_token
  identity=$(FM_WAKE_NO_MKDIR=1 FM_HOME="$HOME_FIXTURE" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$FM_PRIMARY_TEST_PID")
  identity=$(printf '%s' "$identity" | base64 | tr -d '\r\n')
  if [ -r "/proc/$FM_PRIMARY_TEST_PID/stat" ]; then
    start_token=$(awk '{print "proc:" $22}' "/proc/$FM_PRIMARY_TEST_PID/stat")
  else
    start_token=$(LC_ALL=C TZ=UTC0 /bin/ps -p "$FM_PRIMARY_TEST_PID" -o lstart= | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    start_token="lstart:$start_token"
  fi
  printf '%s\n' "$FM_PRIMARY_TEST_PID" > "$HOME_FIXTURE/state/.lock"
  printf '%s\nstart=%s\n' "$FM_PRIMARY_TEST_PID" "$start_token" > "$HOME_FIXTURE/state/.lock.start"
  printf '%s\nstart=%s\n' "$FM_PRIMARY_TEST_PID" "$start_token" > "$HOME_FIXTURE/state/.session-start-complete"
  cat > "$HOME_FIXTURE/state/.startup-network.status" <<EOF
state=done
rc=0
locked=1
lock_pid=$FM_PRIMARY_TEST_PID
lock_identity=$identity
generation=fixture-generation
phases=probe,sweeps
report_published=1
EOF
  : > "$HOME_FIXTURE/state/.startup-network.report"
}

reset_world
capture start
expect_rc 0
contains 'agent_detected=true'
contains 'primary_initialized=false'
python3 - "$HOME_FIXTURE" <<'PY'
import json, os, shlex, sys
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
argv=shlex.split(s['submitted'])
assert sys.argv[1] in argv and 'FM_HOME='+sys.argv[1] in argv, argv
assert '--dangerously-skip-permissions' in argv and '--permission-mode' not in argv
assert '--resume' not in argv and not any(a.startswith('FM_FRESH_SESSION_NOTE=') for a in argv)
assert argv[-1].count('Take the primary role') == 1 and 'recovery_ready=true' in argv[-1]
assert 'FM_TASK_ID' in argv and 'CLAUDECODE' in argv and 'FM_ROOT_OVERRIDE' in argv
rows=[json.loads(l)['args'] for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
assert sum(r[:2]==['pane','run'] for r in rows)==1
assert any(r[:2]==['workspace','create'] and r[r.index('--label')+1]=='firstmate' for r in rows)
assert any(r[:2]==['agent','rename'] and r[-1]=='helm' for r in rows)
assert not any(r[:2] in [['agent','prompt'],['agent','send-keys'],['pane','send-keys']] for r in rows)
PY
pass 'fresh boot submits one environment-bound interactive Claude launch and distinguishes initialization'

: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 0
no_mutation
pass 'repeated start recognizes the live home primary without sending another prompt'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"unrelated\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true}]" \
  rename_fail_once=true
capture start
expect_rc 2
contains 'naming failed'
python3 - "$HOME_FIXTURE/state/.primary-start" <<'PY'
import sys
fields = dict(line.split('=', 1) for line in open(sys.argv[1]).read().splitlines())
assert fields['phase'] == 'detecting'
PY
capture start
expect_rc 0
python3 - "$HOME_FIXTURE/state/.primary-start" <<'PY'
import json, os, shlex, sys
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
rows=[json.loads(l)['args'] for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
fields=dict(line.split('=', 1) for line in open(sys.argv[1]).read().splitlines())
assert fields['phase']=='launched' and fields['pane']=='w1:p2'
assert len(s['panes'])==2 and s['panes'][0].get('agent_name') is None
assert s['panes'][1]['agent_name']=='helm'
assert sum(r[:2]==['pane','run'] for r in rows)==1
assert sum(r[:2]==['tab','create'] for r in rows)==1
assert [r[2] for r in rows if r[:2]==['agent','rename']]==['w1:p2','w1:p2']
assert shlex.split(s['submitted'])[-1].count('Take the primary role')==1
PY
pass 'retry finishes the pending helm name without relaunching or touching another agent'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"unrelated\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true}]"
capture ready
expect_rc 1
contains 'agent_detected=false'
no_mutation
capture start
expect_rc 0
python3 - <<'PY'
import json, os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
rows=[json.loads(l)['args'] for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
assert len(s['panes'])==2 and all(p['active'] for p in s['panes'])
assert s['panes'][0]['terminal_id']=='unrelated'
assert [r[2] for r in rows if r[:2] in (['pane','run'],['agent','rename'])]==['w1:p2','w1:p2']
PY
pass 'an unrelated home Claude is preserved while a fresh helm pane is launched'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"unrelated-busy\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true,\"process\":\"python\"}]"
capture ready
expect_rc 1
contains 'agent_detected=false'
no_mutation
capture start
expect_rc 0
python3 - <<'PY'
import json, os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
rows=[json.loads(l)['args'] for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
assert len(s['panes'])==2 and s['panes'][0]['active'] and s['panes'][0]['process']=='python'
assert s['panes'][1]['active']
assert [r[2] for r in rows if r[:2] in (['pane','run'],['agent','rename'])]==['w1:p2','w1:p2']
PY
pass 'an unrelated busy Claude is preserved while a fresh helm pane is launched'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"personal\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"personal-agent\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true}]"
capture start
expect_rc 0
python3 - <<'PY'
import json, os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
rows=[json.loads(l)['args'] for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
assert s['workspaces']==[{'workspace_id':'w1','label':'personal'},{'workspace_id':'w2','label':'firstmate'}]
assert s['panes'][0]['active'] and s['panes'][0]['terminal_id']=='personal-agent'
assert s['panes'][1]['active'] and s['panes'][1]['workspace_id']=='w2'
assert not any(r[:2]==['tab','create'] or r[:3]==['agent','rename','w1:p1'] for r in rows)
PY
pass 'a personal workspace at the primary home is not adopted'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"FirstMate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"renamed-utility\",\"cwd\":\"$HOME_FIXTURE\",\"active\":false}]"
capture start
expect_rc 0
python3 - <<'PY'
import json, os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
assert s['workspaces']==[{'workspace_id':'w1','label':'FirstMate'},{'workspace_id':'w2','label':'firstmate'}]
assert not s['panes'][0]['active'] and s['panes'][1]['active']
assert s['panes'][1]['workspace_id']=='w2'
PY
pass 'a display-renamed helm workspace does not collide or get adopted'

reset_world
world launch_process='"python"'
capture start
expect_rc 0
contains 'agent_detected=true'
contains 'primary_initialized=false'
: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 0
no_mutation
pass 'a terminal-bound launch receipt proves the new helm during a foreground tool'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"recycled\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true}]"
cat > "$HOME_FIXTURE/state/.primary-start" <<EOF
phase=launched
home=$HOME_FIXTURE
session=fixture
workspace=w1
pane=w1:p1
terminal=original
EOF
capture ready
expect_rc 1
contains 'agent_detected=false'
capture start
expect_rc 0
python3 - <<'PY'
import json, os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
assert len(s['panes'])==2 and s['panes'][0]['active'] and s['panes'][0]['terminal_id']=='recycled'
assert s['panes'][1]['active']
PY
pass 'a recycled pane id without the recorded terminal cannot prove primary identity'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"locked\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true}]"
initialize_primary
capture ready
expect_rc 0
contains 'agent_detected=true'
contains 'primary_initialized=true'
: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 0
no_mutation
pass 'a live session lock proves the exact primary pane without a launch receipt'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"locked-busy\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true,\"process\":\"python\"}]"
initialize_primary
capture ready
expect_rc 0
contains 'agent_detected=true'
contains 'primary_initialized=true'
contains 'recovery_ready=true'
: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 0
no_mutation
pass 'a lock-proven busy helm remains ready without another launch'

reset_world
printf 'auto\n' > "$HOME_FIXTURE/config/claude-permission-mode"
world running=false
capture start
expect_rc 0
python3 - <<'PY'
import json, os, shlex
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
a=shlex.split(s['submitted']); assert '--permission-mode' in a and 'auto' in a and '--dangerously-skip-permissions' not in a
r=[json.loads(l) for l in open(os.environ['FM_PRIMARY_TEST_LOG'])]
server=next(x for x in r if x['args']==['server'])
assert server['fm_home'] is None and server['claudecode'] is None,server
PY
pass 'auto mode and the existing cleaned server-start owner are used'

for invalid in nope empty dangling; do
  reset_world
  case "$invalid" in
    nope) printf 'nope\n' > "$HOME_FIXTURE/config/claude-permission-mode" ;;
    empty) : > "$HOME_FIXTURE/config/claude-permission-mode" ;;
    dangling) ln -s "$TMP_ROOT/absent" "$HOME_FIXTURE/config/claude-permission-mode" ;;
  esac
  capture start
  expect_rc 2
  no_mutation
done
pass 'invalid, empty and dangling permission policy refuse before terminal mutation'

reset_world
printf '%s\n' "$FM_PRIMARY_TEST_PID" > "$HOME_FIXTURE/state/.lock"
capture start
expect_rc 2
no_mutation
cmp -s "$HOME_FIXTURE/state/.lock" <(printf '%s\n' "$FM_PRIMARY_TEST_PID") || fail 'lock changed'
assert_absent "$HOME_FIXTURE/state/.lock.start" 'refused launch created a lock sidecar'
pass 'a live harness lock without a matching primary refuses and preserves ownership'

reset_world
printf 'invalid\n' > "$HOME_FIXTURE/state/.lock"
capture start
expect_rc 2
no_mutation
pass 'malformed session ownership fails closed'

reset_world
world compatible=false
capture start
expect_rc 2
no_mutation
pass 'an incompatible server is preserved without restart'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"old-utility\",\"cwd\":\"$HOME_FIXTURE\",\"active\":false}]"
capture start
expect_rc 0
python3 - <<'PY'
import json,os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
assert not s['panes'][0]['active'] and s['panes'][1]['active']
assert len(s['workspaces'])==1
PY
pass 'restored home workspace gets a fresh launch tab while its utility shell is preserved'

reset_world
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"}]"
capture start
expect_rc 0
python3 - <<'PY'
import json, os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
assert s['workspaces']==[{'workspace_id':'w1','label':'firstmate'},{'workspace_id':'w2','label':'firstmate'}]
assert len(s['panes'])==1 and s['panes'][0]['workspace_id']=='w2' and s['panes'][0]['active']
PY
pass 'a matching label without home evidence gets a fresh primary workspace'

reset_world
world change_terminal=true
capture start
expect_rc 2
python3 - <<'PY'
import json,os
s=json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))
assert 'submitted' not in s
PY
pass 'a changed terminal between creation and submission prevents command delivery'

reset_world
world lost_create=true
capture start
expect_rc 2
: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 2
no_mutation
contains 'prior create outcome is unknown'
pass 'a lost create response retains uncertainty and prevents duplicate creation on retry'

reset_world
world stall=true
export FM_PRIMARY_TEST_DATE_COUNT="$TMP_ROOT/date-count"
cat > "$FAKEBIN/date" <<'SH'
#!/bin/sh
if [ "$1" = '+%s' ]; then
  count=$(cat "$FM_PRIMARY_TEST_DATE_COUNT" 2>/dev/null || printf 0)
  count=$((count + 31))
  printf '%s\n' "$count" > "$FM_PRIMARY_TEST_DATE_COUNT"
  printf '%s\n' "$count"
else
  /bin/date "$@"
fi
SH
chmod +x "$FAKEBIN/date"
capture start
expect_rc 2
: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 2
no_mutation
contains 'prior launch may still be queued'
rm "$FAKEBIN/date"
pass 'a timed-out launch is not resubmitted into its retained shell'

reset_world
world running=false
capture ready
expect_rc 1
contains 'agent_detected=false'
no_mutation
pass 'ready never starts a stopped server'

reset_world
capture start
expect_rc 0
initialize_primary
: > "$FM_PRIMARY_TEST_LOG"
capture ready
expect_rc 0
contains 'primary_initialized=true'
contains 'recovery_ready=true'
contains 'supervision_healthy=true'
no_mutation
pass 'current initialized generation with no mates or supervision demand is ready'

printf '%s\n' "$FM_PRIMARY_TEST_PID" > "$HOME_FIXTURE/state/.session-start-complete"
capture ready
expect_rc 1
contains 'primary_initialized=false'
start_token=$(sed -n 's/^start=//p' "$HOME_FIXTURE/state/.lock.start")
stale_token=$(fm_test_stale_start_token "$start_token") || fail 'no different start time in the fixture format'
printf '%s\nstart=%s\n' "$FM_PRIMARY_TEST_PID" "$stale_token" > "$HOME_FIXTURE/state/.session-start-complete"
capture ready
expect_rc 1
contains 'primary_initialized=false'
initialize_primary
pass 'launcher readiness rejects PID-only completion and old start tokens'

printf 'kind=ship\n' > "$HOME_FIXTURE/state/ordinary.meta"
capture ready
expect_rc 0
contains 'recovery_ready=true'
contains 'supervision_healthy=false'
pass 'recovery readiness and first-Stop supervision health are independent'

for bad in running failed stale-owner probe-only recycled-pid; do
  initialize_primary
  case "$bad" in
    running) printf 'state=running\n' >> "$HOME_FIXTURE/state/.startup-network.status" ;;
    failed) printf 'state=failed\nrc=1\n' >> "$HOME_FIXTURE/state/.startup-network.status" ;;
    stale-owner) printf 'lock_pid=99999999\n' >> "$HOME_FIXTURE/state/.startup-network.status" ;;
    probe-only) printf 'locked=0\nphases=probe\n' >> "$HOME_FIXTURE/state/.startup-network.status" ;;
    recycled-pid) printf 'lock_identity=old-process\n' >> "$HOME_FIXTURE/state/.startup-network.status" ;;
  esac
  capture ready
  expect_rc 1
  contains 'recovery_ready=false'
done
pass 'unfinished, failed, stale-owner, recycled-pid and probe-only generations do not satisfy the gate'

initialize_primary
mkdir -p "$TMP_ROOT/mate"
printf -- '- mate - Test (home: %s; scope: tests; projects: none; added 2026-11-14)\n' "$TMP_ROOT/mate" > "$HOME_FIXTURE/data/secondmates.md"
# Explicitly model an older backend without the optional home-binding API.
printf '%s\n' 'unset -f fm_backend_herdr_pane_home_state' >> "$CODE/bin/backends/herdr.sh"
capture ready
expect_rc 1
contains 'no valid route metadata'
cat > "$HOME_FIXTURE/state/mate.meta" <<EOF
kind=secondmate
harness=claude
backend=herdr
window=fixture:w2:p1
herdr_session=fixture
herdr_pane_id=w2:p1
herdr_tab_id=w2:t1
home=$TMP_ROOT/mate
herdr_workspace_id=w2
EOF
capture ready
expect_rc 1
contains 'home-bound secondmate recovery support is not installed'
contains 'recovery unverified'
contains 'primary_initialized=true'
contains 'supervision_healthy=false'
pass 'registered missing mates and unavailable home-binding support keep layout gated'

# Supply the binding API in the fixture to drive both readiness outcomes.
cat >> "$CODE/bin/backends/herdr.sh" <<'SH'
fm_backend_herdr_pane_home_state() { printf '%s' "${FM_PRIMARY_TEST_HOME_STATE:-match}"; }
SH
world "workspaces=[{\"workspace_id\":\"w1\",\"label\":\"firstmate\"},{\"workspace_id\":\"w2\",\"label\":\"mate\"}]" \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"primary\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true},{\"pane_id\":\"w2:p1\",\"workspace_id\":\"w2\",\"tab_id\":\"w2:t1\",\"terminal_id\":\"mate\",\"cwd\":\"$TMP_ROOT/mate\",\"active\":true}]"
capture ready
expect_rc 0
FM_PRIMARY_TEST_HOME_STATE=mismatch capture ready
expect_rc 1
contains 'recovery_ready=false'
pass 'only the existing home-binding owner can establish a recovered mate endpoint'

reset_world
capture start --harness codex
expect_rc 2
capture start --backend tmux
expect_rc 2
for option in --workspace-label --agent-name --timeout; do
  capture start "$option" unused
  expect_rc 2
  contains "unknown option $option"
done
no_mutation
pass 'unsupported primary harnesses and backends refuse before mutation'

reset_world
world delay_create=1
helm start > "$TMP_ROOT/first-start.out" 2>&1 &
first_start=$!
for _ in $(seq 1 200); do
  [ ! -f "$HOME_FIXTURE/state/.primary-start.lock/pid" ] || break
  sleep 0.01
done
capture start
expect_rc 2
contains 'another primary launch is in progress'
wait "$first_start" || fail 'first concurrent start failed'
pass 'simultaneous starts serialize before workspace creation'

reset_world
capture start
expect_rc 0
initialize_primary
cat > "$CODE/bin/fm-on.sh" <<'SH'
#!/bin/sh
case "$3" in
  state) [ "${FM_PRIMARY_TEST_REMOTE_BINDING:-supported}" = supported ] && [ "$5" = --bound-home ] || exit 2; printf '%s\n' "${FM_PRIMARY_TEST_REMOTE_STATE:-alive}" ;;
  route) printf 'backend=herdr\ntarget=%s\nharness=claude\n' "${FM_PRIMARY_TEST_REMOTE_TARGET:-fm-remote:w9:p1}" ;;
  *) exit 2 ;;
esac
SH
chmod +x "$CODE/bin/fm-on.sh"
printf '%s\n' '- remote-mate - Test (host: fixture-remote; root: /remote/code; home: /remote/mate; scope: tests; projects: none; added 2026-11-14)' > "$HOME_FIXTURE/data/secondmates.md"
cat > "$HOME_FIXTURE/state/remote-mate.meta" <<'EOF'
kind=secondmate
harness=claude
backend=herdr
window=fm-remote:w9:p1
remote_host=fixture-remote
EOF
capture ready
expect_rc 0
FM_PRIMARY_TEST_REMOTE_BINDING=unsupported capture ready
expect_rc 1
contains 'home-bound state check is unavailable; recovery unverified'
contains 'primary_initialized=true'
contains 'supervision_healthy=false'
FM_PRIMARY_TEST_REMOTE_STATE=unreadable capture ready
expect_rc 1
FM_PRIMARY_TEST_REMOTE_TARGET=fm-remote:foreign capture ready
expect_rc 1
pass 'remote readiness requires home-bound liveness and a matching parent endpoint'

snapshot_state() {
  python3 - "$HOME_FIXTURE/state" <<'PY'
import hashlib, sys
from pathlib import Path
for p in sorted(Path(sys.argv[1]).rglob('*')):
    if p.is_file():
        print(str(p),hashlib.sha256(p.read_bytes()).hexdigest())
PY
}
before=$(snapshot_state)
capture ready
expect_rc 0
[ "$before" = "$(snapshot_state)" ] || fail 'ready changed private state'
pass 'ready leaves all durable private-state bytes unchanged'

[ ! -e "$HOME_FIXTURE/state/.watch.lock" ] || fail 'watcher lock unexpectedly exists'
touch "$HOME_FIXTURE/state/.last-watcher-beat"
capture ready
expect_rc 0
contains 'supervision_healthy=true'
contains 'recovery_ready=true'
FM_SUPERVISION_MODEL=persistent capture ready
expect_rc 0
contains 'supervision_healthy=true'
pass 'Claude autoarm accepts a fresh beacon after the watcher exits'

python3 - "$HOME_FIXTURE/state/.last-watcher-beat" <<'PY'
import os, sys
os.utime(sys.argv[1], (1, 1))
PY
capture ready
expect_rc 0
contains 'supervision_healthy=false'
contains 'supervision_reason=stale-beacon'
contains 'recovery_ready=true'
rm "$HOME_FIXTURE/state/.last-watcher-beat"
capture ready
expect_rc 0
contains 'supervision_healthy=false'
contains 'supervision_reason=stale-beacon'
contains 'recovery_ready=true'
pass 'stale and absent Claude autoarm evidence remain unhealthy without blocking recovery'

RC=0
FM_HOME="$TMP_ROOT/absent-home" "$CODE/bin/fm-startup-network.sh" ready "$FM_PRIMARY_TEST_PID" || RC=$?
[ "$RC" = 1 ] && [ ! -e "$TMP_ROOT/absent-home" ] || fail 'network ready created a missing state directory'
pass 'the public startup-generation readiness probe creates no state even for an absent home'

reset_world
sleep 240 &
successor_pid=$!
export FM_PRIMARY_TEST_SUCCESSOR_PID="$successor_pid"
sleep 240 &
FM_PRIMARY_TEST_RIVAL_PID=$!
export FM_PRIMARY_TEST_RIVAL_PID
lock_as() {
  FM_HOME="${3:-$HOME_FIXTURE}" FM_PRIMARY_TEST_LOCK_CLAIMANT="$1" FM_FRESH_SESSION_NOTE="${2:-}" \
    "$CODE/bin/fm-lock.sh"
}
checkpoint="$HOME_FIXTURE/data/checkpoints/brief.json"
prepare() {
  TASKS_AXI_BACKEND="${2:-markdown}" FM_PRIMARY_TEST_LOCK_CLAIMANT="$1" "$BIN" prepare-fresh --home "$HOME_FIXTURE" \
    --brief sample --checkpoint "${3:-$checkpoint}"
}
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
world running=false
capture start
expect_rc 2
contains 'a prepared brief handoff is required'
contains 'prepare-fresh'
contains 'claude --resume'
no_mutation
alternate_config="$TMP_ROOT/alternate-config"
mkdir "$alternate_config"
printf '%s\n' 999999999 > "$HOME_FIXTURE/state/.lock"
RC=0
OUT=$(FM_CONFIG_OVERRIDE="$alternate_config" lock_as "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 1
contains 'a prepared brief handoff is required'
contains 'claude --resume'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = 999999999 ] \
  && [ ! -e "$HOME_FIXTURE/state/.lock.start" ] || fail 'unprepared SessionStart replaced the stale owner'
rm "$HOME_FIXTURE/config/fresh-session-per-brief"
world running=true
: > "$alternate_config/fresh-session-per-brief"
FM_CONFIG_OVERRIDE="$alternate_config" lock_as "$FM_PRIMARY_TEST_PID" >/dev/null \
  || fail 'an override enabled fresh mode for a flag-off home'
pass 'lock acquisition uses the home flag even with a separate config directory'

mv "$HOME_FIXTURE/config" "$HOME_FIXTURE/local-config"
ln -s "$alternate_config" "$HOME_FIXTURE/config"
printf '%s\n' 999999999 > "$HOME_FIXTURE/state/.lock"
rm -f "$HOME_FIXTURE/state/.lock.start"
RC=0
OUT=$(lock_as "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 0
contains 'warning: ignoring config/fresh-session-per-brief'
[ "$(printf '%s\n' "$OUT" | grep -c '^warning:')" -eq 1 ] || fail 'the foreign config link did not produce exactly one warning'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$FM_PRIMARY_TEST_PID" ] || fail 'the foreign config link prevented ordinary lock acquisition'
[ -f "$alternate_config/fresh-session-per-brief" ] || fail 'lock acquisition changed the foreign flag'
RC=0
OUT=$("$BIN" disable-fresh --home "$HOME_FIXTURE" 2>&1) || RC=$?
expect_rc 2
contains 'expected start, ready, or prepare-fresh'
[ -f "$alternate_config/fresh-session-per-brief" ] || fail 'the rejected command removed the foreign flag'
rm "$HOME_FIXTURE/config"
ln -s local-config "$HOME_FIXTURE/config"
: > "$HOME_FIXTURE/local-config/fresh-session-per-brief"
capture start --brief sample
expect_rc 2
contains 'a prepared brief handoff is required'
rm "$HOME_FIXTURE/config" "$HOME_FIXTURE/local-config/fresh-session-per-brief" "$alternate_config/fresh-session-per-brief"
mv "$HOME_FIXTURE/local-config" "$HOME_FIXTURE/config"
pass 'fresh mode honors an in-home config link and ignores a foreign config link'

mkdir -p "${checkpoint%/*}"
cat > "$checkpoint" <<'EOF'
{
  "goal": "Coordinate delivery",
  "completed_work": "Collected the worker's report",
  "current_state": "Review received",
  "next_step": "Read the reply before steering the worker",
  "evidence_paths": ["data/sample/report.md"],
  "fences": ["Wait for approval before merging"],
  "decisions": [{"at": "2026-12-04T01:02:03Z", "decision": "Keep the rollout gated"}]
}
EOF
cat > "$HOME_FIXTURE/data/backlog.md" <<'EOF'
## In flight
- [ ] sample - Coordinate delivery (blocked-by: approval)
## Queued
- [ ] approval - Approve rollout (hold: rollout approval) (hold-kind: captain) (hold-until: 2000-01-01)
- [ ] vendor - Await vendor (hold: Vendor team must confirm) (hold-kind: external)
- [ ] unrelated - Unrelated queued work
## Done
- [x] answered - Already answered (hold: historical answer) (hold-kind: captain)
EOF
printf '%s\n' 'window=fixture:w2:p3' 'backend=herdr' 'model=fixture-private-model' \
  'traceparent=fixture-private-trace' > "$HOME_FIXTURE/state/sample.meta"
printf '%s\n' 'needs-decision [key=sample-review]: review the result' > "$HOME_FIXTURE/state/sample.status"
printf '%s\n' 'progress: unrelated status detail' >> "$HOME_FIXTURE/state/sample.status"
printf '123\t4\tsignal\tsample\tnew status\n' > "$HOME_FIXTURE/state/.wake-queue"
wakes=$(cat "$HOME_FIXTURE/state/.wake-queue")

RC=0
OUT=$(prepare "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 2
contains 'fresh-session-per-brief is disabled'
[ ! -e "$HOME_FIXTURE/data/session-handoffs" ] || fail 'disabled preparation created a handoff directory'
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
incomplete_checkpoint="$HOME_FIXTURE/data/incomplete-checkpoint.json"
jq 'del(.completed_work)' "$checkpoint" > "$incomplete_checkpoint"
RC=0
OUT=$(prepare "$successor_pid" markdown "$incomplete_checkpoint" 2>&1) || RC=$?
expect_rc 2
contains 'requires the current verified Claude lock owner'
RC=0
OUT=$(prepare "$FM_PRIMARY_TEST_PID" markdown "$incomplete_checkpoint" 2>&1) || RC=$?
expect_rc 2
contains 'checkpoint requires goal, completed_work'
invalid_evidence_checkpoint="$HOME_FIXTURE/data/invalid-evidence.json"
for evidence in '[]' '["none"]' '["none - "]' '["none -No artifact"]' \
    '["data/sample/report.md","none - No artifact"]' '["data/sample/report.md","none -No artifact"]'; do
  jq --argjson evidence "$evidence" '.evidence_paths = $evidence' "$checkpoint" > "$invalid_evidence_checkpoint"
  RC=0
  OUT=$(prepare "$FM_PRIMARY_TEST_PID" markdown "$invalid_evidence_checkpoint" 2>&1) || RC=$?
  expect_rc 2
  contains 'nonempty evidence_paths'
done

foreign_data="$TMP_ROOT/other-home/data"
mkdir -p "$foreign_data"
cp "$checkpoint" "$foreign_data/checkpoint.json"
ln -s "$foreign_data/checkpoint.json" "$HOME_FIXTURE/data/foreign-checkpoint.json"
ln -s "$foreign_data" "$HOME_FIXTURE/data/foreign-data"
for candidate in "$foreign_data/checkpoint.json" "$HOME_FIXTURE/data/foreign-checkpoint.json" \
    "$HOME_FIXTURE/data/foreign-data/checkpoint.json"; do
  RC=0
  OUT=$(prepare "$FM_PRIMARY_TEST_PID" markdown "$candidate" 2>&1) || RC=$?
  expect_rc 2
  contains "checkpoint resolves outside this home's private data directory"
done
[ ! -e "$HOME_FIXTURE/state/.fresh-session" ] && [ ! -e "$HOME_FIXTURE/data/session-handoffs" ] \
  || fail 'a refused checkpoint published handoff state'
pass 'preparation requires the verified owner and a complete local checkpoint'

mv "$HOME_FIXTURE/data/backlog.md" "$HOME_FIXTURE/foreign-backlog.md"
ln -s ../foreign-backlog.md "$HOME_FIXTURE/data/backlog.md"
RC=0
OUT=$(prepare "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 2
contains 'backlog file resolves outside'
[ ! -e "$HOME_FIXTURE/state/.fresh-session" ] || fail 'a linked foreign backlog authorized a handoff'
rm "$HOME_FIXTURE/data/backlog.md"
mv "$HOME_FIXTURE/foreign-backlog.md" "$HOME_FIXTURE/data/backlog.md"

foreign_wakes="$TMP_ROOT/foreign-wakes"
foreign_wake_lock="$TMP_ROOT/foreign-wake.lock"
printf '123\t5\tsignal\tsecondmate\tforeign queue payload\n' > "$foreign_wakes"
mkdir "$foreign_wake_lock"
printf '%s\n' "$successor_pid" > "$foreign_wake_lock/pid"
mv "$HOME_FIXTURE/state/.wake-queue" "$HOME_FIXTURE/state/local-queue.fixture"
ln -s "$foreign_wakes" "$HOME_FIXTURE/state/.wake-queue"
RC=0
OUT=$(prepare "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 2
contains 'unsafe wake queue'
[ ! -e "$HOME_FIXTURE/state/.fresh-session" ] || fail 'a linked foreign wake queue authorized a handoff'
rm "$HOME_FIXTURE/state/.wake-queue"
mv "$HOME_FIXTURE/state/local-queue.fixture" "$HOME_FIXTURE/state/.wake-queue"

ln -s "$foreign_wake_lock" "$HOME_FIXTURE/state/.wake-queue.lock"
RC=0
OUT=$(prepare "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 2
contains 'unsafe wake queue mutex'
[ -L "$HOME_FIXTURE/state/.wake-queue.lock" ] || fail 'preparation touched a foreign mutex link'
rm "$HOME_FIXTURE/state/.wake-queue.lock"

mkdir "$HOME_FIXTURE/state/.wake-queue.lock"
printf '%s\n' "$successor_pid" > "$HOME_FIXTURE/state/.wake-queue.lock/pid"
RC=0
OUT=$(FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 prepare "$FM_PRIMARY_TEST_PID" 2>&1) || RC=$?
expect_rc 2
contains 'cannot snapshot the wake queue within 1s'
[ ! -e "$HOME_FIXTURE/state/.fresh-session" ] || fail 'a contended wake queue authorized a handoff'
rm -r "$HOME_FIXTURE/state/.wake-queue.lock"

mv "$HOME_FIXTURE/state/.wake-queue" "$HOME_FIXTURE/state/local-queue.fixture"
: > "$HOME_FIXTURE/state/.wake-queue"
printf 'needs-decision [key=write-limit]: %016384d\n' 0 > "$HOME_FIXTURE/state/write-limit.status"
RC=0
OUT=$(
  trap '' XFSZ
  ulimit -f 8 || exit 99
  LC_ALL=C prepare "$FM_PRIMARY_TEST_PID" 2>&1
) || RC=$?
expect_rc 2
contains 'File too large'
contains 'cannot publish the handoff note'
[ ! -e "$HOME_FIXTURE/state/.fresh-session" ] || fail 'a failed snapshot published a handoff receipt'
rmdir "$HOME_FIXTURE/data/session-handoffs" || fail 'a failed snapshot left a staged or published note'
rm "$HOME_FIXTURE/state/write-limit.status"
mv "$HOME_FIXTURE/state/local-queue.fixture" "$HOME_FIXTURE/state/.wake-queue"
pass 'a write error during decision output leaves no handoff note or receipt'

ln -s checkpoints/brief.json "$HOME_FIXTURE/data/local-checkpoint.json"
OUT=$(FM_WAKE_QUEUE="$foreign_wakes" FM_WAKE_QUEUE_LOCK="$foreign_wake_lock" \
  FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 prepare "$FM_PRIMARY_TEST_PID" markdown "$HOME_FIXTURE/data/local-checkpoint.json") \
  || fail 'owner could not prepare with a local checkpoint link and foreign wake overrides'
note=${OUT#handoff_note=}
[ -f "$note" ] || fail 'prepare did not publish the note'
case "$note" in "$HOME_FIXTURE/data/session-handoffs/"*) ;; *) fail 'prepare did not use the private handoff directory' ;; esac
[ "$(cat "$HOME_FIXTURE/state/.wake-queue")" = "$wakes" ] || fail 'prepare changed the unacknowledged wake queue'
for content in 'Brief handoff: sample' 'Coordinate delivery' '## Completed work' "Collected the worker's report" \
    'Review received' 'data/sample/report.md' \
    'Read the reply before steering the worker' 'Wait for approval before merging' \
    '2026-12-04T01:02:03Z Keep the rollout gated' 'approval - Approve rollout (hold: rollout approval) (hold-kind: captain)' 'fixture:w2:p3' \
    'Hold owner: captain. Reason: rollout approval' 'Hold owner: external. Reason: Vendor team must confirm' \
    "Source: $HOME_FIXTURE/state/sample.meta" "Evidence: $HOME_FIXTURE/state/sample.status" \
    '## Open decision events' 'review the result' 'new status'; do
  grep -Fq -- "$content" "$note" || fail "handoff note omitted $content"
done
if grep -Eq 'Unrelated queued work|Already answered|unrelated status detail|fixture-private-(model|trace)|foreign queue payload' "$note"; then
  fail 'handoff note included unrelated backlog or status history'
fi
pass 'opted-in lock owner publishes the complete private brief handoff before launch'

cat > "$FAKEBIN/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "$TASKS_AXI_BACKEND" = beads ] && [ -z "${TASKS_AXI_FILE:-}" ] && [ "$1" = list ] || exit 2
mode=all
while [ "$#" -gt 1 ]; do
  shift
  case "$1" in --state) shift; mode=$1 ;; esac
done
printf 'tasks[5]{id,state,kind,repo,title,blocked_by,hold_reason,hold_until,held,hold_kind}:\n'
if [ "$mode" = all ] || [ "$mode" = in_flight ]; then
  printf '%s\n' '  active,in_flight,task,sample,Build the brief,none,"-","-",no,"-"'
fi
if [ "$mode" = all ] || [ "$mode" = queued ]; then
  printf '%s\n' '  due,queued,task,sample,Due call,none,"Approve delivery, then hand off",2000-01-01,no,captain' \
    '  vendor,queued,task,sample,Vendor handover,none,"Vendor team must confirm, then reply","-",yes,external' \
    '  plain,queued,task,sample,Unrelated queue entry,none,"-","-",no,"-"'
fi
if [ "$mode" = all ]; then
  printf '%s\n' '  closed,done,task,sample,Previously closed,none,Old call,"-",no,captain'
fi
SH
chmod +x "$FAKEBIN/tasks-axi"
printf 'backend = "beads"\n' > "$TMP_ROOT/foreign-tasks.toml"
ln -s "$TMP_ROOT/foreign-tasks.toml" "$HOME_FIXTURE/.tasks.toml"
RC=0
OUT=$(prepare "$FM_PRIMARY_TEST_PID" beads 2>&1) || RC=$?
expect_rc 2
contains 'handoff backlog configuration is a symlink'
[ "$(tail -1 "$HOME_FIXTURE/state/.fresh-session")" = "$note" ] || fail 'linked adapter config replaced the prepared handoff'
rm "$HOME_FIXTURE/.tasks.toml"
no_evidence_checkpoint="$HOME_FIXTURE/data/no-evidence.json"
jq '.evidence_paths = ["none - review has no saved artifact"]' "$checkpoint" > "$no_evidence_checkpoint"
OUT=$(prepare "$FM_PRIMARY_TEST_PID" beads "$no_evidence_checkpoint") || fail 'owner could not snapshot the non-Markdown backlog'
beads_note=${OUT#handoff_note=}
grep -Fxq -- '- none - review has no saved artifact' "$beads_note" || fail 'handoff omitted the reason no evidence exists'
grep -Fq 'Build the brief' "$beads_note" || fail 'non-Markdown handoff omitted in-flight work'
grep -Fq 'Due call,none,"Approve delivery, then hand off",2000-01-01,no,captain' "$beads_note" \
  || fail 'non-Markdown handoff omitted a due captain call or its owner'
grep -Fq 'Hold owner: external. Reason: "Vendor team must confirm, then reply"' "$beads_note" \
  || fail 'non-Markdown handoff omitted the external owner or its reason'
if grep -Eq 'Unrelated queue entry|Previously closed' "$beads_note"; then
  fail 'non-Markdown handoff included unrelated or closed work'
fi
rm "$FAKEBIN/tasks-axi"
note=$beads_note
pass 'non-Markdown handoff retains due captain calls and excludes closed or unrelated work'

world 'workspaces=[{"workspace_id":"w1","label":"firstmate"}]' \
  "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"outgoing\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true}]"
capture start
expect_rc 0
contains 'agent_detected=true'
no_mutation
capture start --brief sample
expect_rc 2
contains 'outgoing Claude still holds the lock'
no_mutation
if lock_as "$successor_pid" "$note" >/dev/null 2>&1; then fail 'successor displaced the live outgoing owner'; fi
kill "$FM_PRIMARY_TEST_PID"
wait "$FM_PRIMARY_TEST_PID" 2>/dev/null || true
live_primary_pid=''
world 'panes=[]' "launch_pid=$successor_pid"
if lock_as "$FM_PRIMARY_TEST_RIVAL_PID" "$note" >/dev/null 2>&1; then
  fail 'a note path alone admitted a claimant before the launcher ran'
fi
capture start --brief other
expect_rc 2
contains 'pending handoff requires --brief sample'
no_mutation
if lock_as "$FM_PRIMARY_TEST_RIVAL_PID" >/dev/null 2>&1; then fail 'unbound claimant took a reserved lock'; fi
world lost_run_response=true
capture start --brief sample
expect_rc 2
contains 'launch outcome is unknown; receipt retained'
python3 - "$note" <<'PY'
import json, os, shlex, sys
argv = shlex.split(json.load(open(os.environ['FM_PRIMARY_TEST_STATE']))['submitted'])
assert 'FM_FRESH_SESSION_NOTE='+sys.argv[1] in argv and '--resume' not in argv, argv
PY
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$FM_PRIMARY_TEST_PID" ] || fail 'launcher replaced the lock before SessionStart'
cp "$HOME_FIXTURE/state/.primary-start" "$HOME_FIXTURE/data/interrupted-launch-receipt"
pass 'fresh start binds the note before submitting a launch whose acknowledgement may be lost'

predecessor_start=$(cat "$HOME_FIXTURE/state/.lock.start")
RC=0
OUT=$(lock_as "$FM_PRIMARY_TEST_RIVAL_PID" "$note" 2>&1) || RC=$?
expect_rc 1
contains 'claimant does not match the recorded Herdr launch'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$FM_PRIMARY_TEST_PID" ] \
  && [ "$(cat "$HOME_FIXTURE/state/.lock.start")" = "$predecessor_start" ] \
  || fail 'the refused rival changed the stale predecessor lock'
pass 'the correct note alone cannot claim the stale predecessor lock from outside the recorded pane'

cp "$FM_PRIMARY_TEST_STATE" "$TMP_ROOT/before-claimant-exit.json"
sleep 15 &
exiting_claimant=$!
jq --argjson old "$successor_pid" --argjson new "$exiting_claimant" '
  .gets = 0 | .exit_claimant_during_final_read = $new |
  (.panes[] | select(.process_pid == $old) | .process_pid) = $new
' "$TMP_ROOT/before-claimant-exit.json" > "$FM_PRIMARY_TEST_STATE"
RC=0
FM_PRIMARY_TEST_SUCCESSOR_PID="$exiting_claimant" lock_as "$exiting_claimant" "$note" \
  > "$TMP_ROOT/claimant-exit.log" 2>&1 &
exiting_claim=$!
wait "$exiting_claimant" 2>/dev/null && fail 'the successor survived the final pane read'
wait "$exiting_claim" || RC=$?
OUT=$(cat "$TMP_ROOT/claimant-exit.log")
expect_rc 1
contains 'new Claude session lifetime ended'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$FM_PRIMARY_TEST_PID" ] \
  && [ "$(cat "$HOME_FIXTURE/state/.lock.start")" = "$predecessor_start" ] \
  || fail 'a successor that exited during pane verification consumed the handoff'
mv "$TMP_ROOT/before-claimant-exit.json" "$FM_PRIMARY_TEST_STATE"
pass 'a successor that exits during final pane verification leaves the predecessor eligible for handoff'

successor_bin="$TMP_ROOT/successor-bin"
mkdir "$successor_bin"
printf '#!/bin/sh\nexit 99\n' > "$successor_bin/herdr"
chmod +x "$successor_bin/herdr"
cat > "$FAKEBIN/mv" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_HOME/state/.lock" ]; then
  kill -KILL "$PPID"
  exit 99
fi
exec "$FM_PRIMARY_TEST_REAL_MV" "$@"
SH
export FM_PRIMARY_TEST_REAL_MV
FM_PRIMARY_TEST_REAL_MV=$(command -v mv)
chmod +x "$FAKEBIN/mv"
if lock_as "$successor_pid" "$note" >/dev/null 2>&1; then fail 'crash fixture did not interrupt the lock writer'; fi
rm "$FAKEBIN/mv"
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$FM_PRIMARY_TEST_PID" ] || fail 'interrupted handoff lost the lock record'
[ "$(head -1 "$HOME_FIXTURE/state/.lock.start")" = "$successor_pid" ] || fail 'crash did not occur between the two renames'
if lock_as "$FM_PRIMARY_TEST_RIVAL_PID" >/dev/null 2>&1; then fail 'interrupted handoff lost the reservation'; fi

PATH="$successor_bin:$PATH" lock_as "$successor_pid" "$note" > "$HOME_FIXTURE/data/first-claim" 2>&1 &
first_claim=$!
lock_as "$FM_PRIMARY_TEST_RIVAL_PID" "$note" > "$HOME_FIXTURE/data/second-claim" 2>&1 &
second_claim=$!
wait "$first_claim" || fail "recorded-pane successor was refused: $(cat "$HOME_FIXTURE/data/first-claim")"
if wait "$second_claim"; then fail 'rival presenting the same note took the lock'; fi
winner=$(cat "$HOME_FIXTURE/state/.lock")
[ "$winner" = "$successor_pid" ] || fail 'lock belongs to a process outside the recorded pane'
[ "$(head -1 "$HOME_FIXTURE/state/.lock.start")" = "$winner" ] || fail 'winning PID is missing its verified start token'
lock_as "$winner" "$note" >/dev/null || fail 'the winning session did not recognize its lock'
pass 'the recorded-pane successor wins a concurrent retry after interrupted publication even with a different Herdr on PATH'

launch_receipt="$HOME_FIXTURE/state/.primary-start"
for unsettled_phase in creating detecting; do
  sed "s/^phase=prepared$/phase=$unsettled_phase/" "$HOME_FIXTURE/data/interrupted-launch-receipt" > "$launch_receipt"
  RC=0
  OUT=$(prepare "$winner" 2>&1) || RC=$?
  expect_rc 2
  contains 'prior primary launch is unsettled'
  contains 'retry fm-primary-start.sh start without --brief'
  [ "$(tail -1 "$HOME_FIXTURE/state/.fresh-session")" = "$note" ] || fail "$unsettled_phase receipt lost its handoff binding"
done
sed 's/^terminal=.*/terminal=unverified/' "$HOME_FIXTURE/data/interrupted-launch-receipt" > "$launch_receipt"
RC=0
OUT=$(prepare "$winner" 2>&1) || RC=$?
expect_rc 2
contains 'prior primary launch is unsettled'
[ "$(tail -1 "$HOME_FIXTURE/state/.fresh-session")" = "$note" ] || fail 'unverified prepared receipt lost its handoff binding'
cp "$HOME_FIXTURE/data/interrupted-launch-receipt" "$launch_receipt"
pass 'preparation preserves the old binding until the previous launch is settled'

: > "$FM_PRIMARY_TEST_LOG"
capture start
expect_rc 0
contains 'agent_detected=true'
grep -Fxq 'phase=launched' "$launch_receipt" || fail 'verified live start left the prepared receipt unresolved'
grep -Fxq "handoff_note=$note" "$launch_receipt" || fail 'settling the receipt lost its original handoff'
no_mutation
cp "$HOME_FIXTURE/data/interrupted-launch-receipt" "$launch_receipt"
OUT=$(PATH="$successor_bin:$PATH" prepare "$winner") || fail 'the verified owner could not prepare its next brief'
next_note=${OUT#handoff_note=}
[ -f "$next_note" ] && [ "$next_note" != "$note" ] || fail 'next preparation did not produce a new note'
grep -Fxq 'phase=launched' "$launch_receipt" || fail 'next preparation left the old receipt unresolved'
grep -Fxq "handoff_note=$note" "$launch_receipt" || fail 'next preparation rebound the previous launch'
pass 'live start and next preparation settle a proven interrupted launch without resubmitting'

cat > "$CODE/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FM_PRIMARY_TEST_LOCK_CLAIMANT" >> "$FM_HOME/data/armed-by"
printf 'pending:downtime:fixture-handoff\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'signal: sample handoff wake\n'
SH
stop_as() {
  FM_HOME="$HOME_FIXTURE" FM_ROOT_OVERRIDE="$HOME_FIXTURE" FM_PRIMARY_TEST_LOCK_CLAIMANT="$1" \
    FM_CONFIG_OVERRIDE="$alternate_config" FM_FRESH_SESSION_NOTE="${2-$note}" "$CODE/bin/fm-claude-stop-autoarm.sh" <<< '{}'
}
guard_as() {
  FM_HOME="$HOME_FIXTURE" FM_ROOT_OVERRIDE="$HOME_FIXTURE" FM_PRIMARY_TEST_LOCK_CLAIMANT="$1" \
    FM_CONFIG_OVERRIDE="$alternate_config" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 FM_FRESH_SESSION_NOTE="${2:-}" \
    "$CODE/bin/fm-turnend-guard.sh" --claude \
    <<< "{\"session_id\":\"$1\",\"stop_hook_active\":false}"
}
loser=$FM_PRIMARY_TEST_RIVAL_PID
state="$HOME_FIXTURE/state"
printf 'epoch=1 owner_pid=%s outcome=rewake updated_at=%s session_pid=%s\n' \
  "$loser" "$(date +%s)" "$FM_PRIMARY_TEST_PID" > "$state/.claude-autoarm-epoch"
stop_rc=0
guard_as "$winner" > "$HOME_FIXTURE/data/stop-output" 2>&1 || stop_rc=$?
[ "$stop_rc" = 2 ] || fail 'the owner guard did not block with missing supervision'
budget=$(cat "$state/.turnend-claude-blocks")
guard_as "$loser" || fail 'nonowner guard blocked with missing supervision'
[ "$(cat "$state/.turnend-claude-blocks")" = "$budget" ] || fail 'nonowner guard replaced the owner budget'
stop_as "$loser" || fail 'nonowner Stop hook should stay silent'
[ ! -e "$HOME_FIXTURE/data/armed-by" ] || fail 'nonowner Stop hook armed'

mkdir "$state/.watch.lock"
printf '%s\n' "$winner" > "$state/.watch.lock/pid"
printf '%s\n' "$HOME_FIXTURE" > "$state/.watch.lock/fm-home"
printf '%s\n' "$CODE/bin/fm-watch.sh" > "$state/.watch.lock/watcher-path"
FM_WAKE_NO_MKDIR=1 FM_HOME="$HOME_FIXTURE" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' \
  _ "$CODE" "$winner" > "$state/.watch.lock/pid-identity"
touch "$state/.last-watcher-beat" "$state/.claude-autoarm-failure-notified" "$state/.claude-autoarm-failure-alarmed"
guard_as "$loser" || fail 'nonowner guard blocked with verified supervision'
[ -e "$state/.claude-autoarm-failure-notified" ] && [ -e "$state/.claude-autoarm-failure-alarmed" ] \
  || fail 'nonowner guard cleared the owner failure markers'
guard_as "$winner" || fail 'owner guard blocked with verified supervision'
[ ! -e "$state/.claude-autoarm-failure-notified" ] && [ ! -e "$state/.claude-autoarm-failure-alarmed" ] \
  || fail 'owner guard failed to clear the failure episode'
rm -r "$state/.watch.lock"

{
  printf 'epoch=2 owner_pid=%s outcome=arming updated_at=%s session_pid=%s\n' \
    "$loser" "$(date +%s)" "$FM_PRIMARY_TEST_PID"
  FM_WAKE_NO_MKDIR=1 FM_HOME="$HOME_FIXTURE" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' \
    _ "$CODE" "$loser"
} > "$state/.claude-autoarm-epoch"
stop_rc=0
stop_as "$winner" > "$HOME_FIXTURE/data/stop-output" 2>&1 || stop_rc=$?
[ "$stop_rc" = 2 ] && [ "$(cat "$HOME_FIXTURE/data/armed-by")" = "$winner" ] \
  || fail "new lock owner did not take over the Stop hook (exit $stop_rc): $(cat "$HOME_FIXTURE/data/stop-output")"
guard_as "$winner" || fail 'the owner guard rejected its own fresh rewake'
pass 'both Claude Stop hooks protect the new owner from a competing session'

owner_start=$(sed -n 's/^start=//p' "$state/.lock.start")
previous_start='lstart:Fri Dec  4 12:00:00 1999'
[ -n "$owner_start" ] && [ "$owner_start" != "$previous_start" ] || fail 'PID-reuse fixture needs distinct start tokens'
{
  printf 'epoch=9 owner_pid=%s outcome=rewake updated_at=%s session_pid=%s\n' \
    "$loser" "$(date +%s)" "$winner"
  printf 'prior-hook-identity\nstart=%s\n' "$previous_start"
} > "$state/.claude-autoarm-epoch"
stop_rc=0
guard_as "$winner" > "$HOME_FIXTURE/data/stop-output" 2>&1 || stop_rc=$?
[ "$stop_rc" = 2 ] || fail 'the guard accepted a rewake from an earlier process with the same PID'

touch "$state/.claude-autoarm-failure-notified" "$state/.claude-autoarm-failure-alarmed"
printf '#!/bin/sh\nexit 1\n' > "$CODE/bin/fm-watch-arm.sh"
stop_rc=0
FM_CLAUDE_AUTOARM_ATTEMPTS=1 stop_as "$winner" > "$HOME_FIXTURE/data/stop-output" 2>&1 || stop_rc=$?
[ "$stop_rc" = 2 ] || fail 'the new owner inherited the old process failure alarm'
grep -Fq 'watcher auto-arm FAILED' "$HOME_FIXTURE/data/stop-output" || fail 'the new owner failure notice was suppressed'
[ ! -e "$state/.claude-autoarm-failure-alarmed" ] || fail 'the prior process alarm survived the new owner claim'
grep -Fxq "start=$owner_start" "$state/.claude-autoarm-epoch" || fail 'the failed outcome lost the new owner start token'
pass 'a reused PID gets its own Stop recovery and failure episode'

next_owner_start=$(FM_WAKE_NO_MKDIR=1 FM_HOME="$HOME_FIXTURE" bash -c \
  '. "$1/bin/fm-session-lock-record-lib.sh"; fm_pid_start_time "$2"' _ "$CODE" "$loser")
printf '%s\n' "$loser" > "$state/next-owner.fixture"
printf '%s\nstart=%s\n' "$loser" "$next_owner_start" > "$state/next-owner-start.fixture"
export FM_PRIMARY_TEST_REAL_MKTEMP
FM_PRIMARY_TEST_REAL_MKTEMP=$(command -v mktemp)
cat > "$FAKEBIN/mktemp" <<'SH'
#!/usr/bin/env bash
case "$1" in
  "$FM_HOME/state/.claude-autoarm-output.XXXXXX")
    mv "$FM_HOME/state/next-owner-start.fixture" "$FM_HOME/state/.lock.start" || exit 99
    mv "$FM_HOME/state/next-owner.fixture" "$FM_HOME/state/.lock" || exit 99
    ;;
esac
exec "$FM_PRIMARY_TEST_REAL_MKTEMP" "$@"
SH
chmod +x "$FAKEBIN/mktemp"
cat > "$CODE/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'armed\n' > "$FM_HOME/data/armed-after-owner-change"
SH
stop_as "$winner" || fail 'stale Stop hook should return silently'
rm "$FAKEBIN/mktemp"
[ "$(cat "$state/.lock")" = "$loser" ] || fail 'fixture did not change the lock owner before watcher admission'
[ "$(sed -n 's/^start=//p' "$state/.lock.start")" = "$next_owner_start" ] || fail 'fixture did not publish the successor start token'
[ ! -e "$HOME_FIXTURE/data/armed-after-owner-change" ] || fail 'stale Stop hook admitted a watcher'
pass 'a Stop hook whose lock owner changed before watcher admission stays silent'

reset_world
lock_as "$successor_pid" >/dev/null || fail 'could not start the rollback fixture lock'
OUT=$(prepare "$successor_pid" 2>&1) && fail 'preparation should require the flag'
case "$OUT" in *'fresh-session-per-brief is disabled'*) ;; *) fail "$OUT" ;; esac
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
OUT=$(prepare "$successor_pid") || fail 'could not prepare the rollback fixture'
rollback_note=${OUT#handoff_note=}
predecessor_pid=$successor_pid
predecessor_start=$(cat "$HOME_FIXTURE/state/.lock.start")
kill "$successor_pid"
wait "$successor_pid" 2>/dev/null || true
successor_pid=''
world stall=true lost_run_response=true
capture start --brief sample
expect_rc 2
contains 'launch outcome is unknown; receipt retained'
rm "$HOME_FIXTURE/config/fresh-session-per-brief"
python3 - "$rollback_note" "$FM_PRIMARY_TEST_RIVAL_PID" <<'PY'
import json, os, shlex, sys
from pathlib import Path
fixture = Path(os.environ['FM_PRIMARY_TEST_STATE'])
state = json.loads(fixture.read_text())
assert 'FM_FRESH_SESSION_NOTE='+sys.argv[1] in shlex.split(state['submitted']), state
pane, = state['panes']
assert not pane['active'], state
pane.update(active=True, process_pid=int(sys.argv[2]))
fixture.write_text(json.dumps(state))
PY
RC=0
OUT=$(lock_as "$FM_PRIMARY_TEST_RIVAL_PID" "$rollback_note" 2>&1) || RC=$?
expect_rc 1
contains 'this fresh launch cannot take the session lock'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$predecessor_pid" ] \
  && [ "$(cat "$HOME_FIXTURE/state/.lock.start")" = "$predecessor_start" ] || fail 'queued launch changed the lock after opt-out'
sleep 240 &
successor_pid=$!
export FM_PRIMARY_TEST_SUCCESSOR_PID="$successor_pid"
# Herdr replaced the launch terminal when the queued command started. Leave
# the refused Claude open as an ordinary start advances to the naming step.
jq '(.panes[0].terminal_id) = "refused-fresh-terminal"' "$FM_PRIMARY_TEST_STATE" > "$TMP_ROOT/rollback-world.json"
mv "$TMP_ROOT/rollback-world.json" "$FM_PRIMARY_TEST_STATE"
world stall=false lost_run_response=false rename_fail_once=true "launch_pid=$successor_pid"
capture start
expect_rc 2
contains 'naming failed'
grep -Fxq 'phase=detecting' "$HOME_FIXTURE/state/.primary-start" || fail 'the ordinary start did not replace the launch receipt'
if grep -q '^handoff_note=' "$HOME_FIXTURE/state/.primary-start"; then fail 'ordinary receipt still binds the fresh handoff'; fi
jq -e --argjson refused "$FM_PRIMARY_TEST_RIVAL_PID" \
  'any(.panes[]; .active and .process_pid == $refused)' "$FM_PRIMARY_TEST_STATE" >/dev/null \
  || fail 'the refused fresh pane went away before retry'
handoff_dir="$HOME_FIXTURE/data/session-handoffs"
ln -s "$HOME_FIXTURE" "$TMP_ROOT/rollback-home"
mv "$handoff_dir" "$TMP_ROOT/archived-handoffs"
RC=0
OUT=$(lock_as "$FM_PRIMARY_TEST_RIVAL_PID" "$rollback_note" "$TMP_ROOT/rollback-home" 2>&1) || RC=$?
expect_rc 1
contains 'this fresh launch cannot take the session lock'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$predecessor_pid" ] \
  && [ "$(cat "$HOME_FIXTURE/state/.lock.start")" = "$predecessor_start" ] || fail 'the retry changed the stale lock'
mv "$TMP_ROOT/archived-handoffs" "$handoff_dir"
pass 'a failed ordinary start does not let the still-open fresh launch retry its refused lock claim'

mkdir -p "$TMP_ROOT/other-home/data/session-handoffs" "$handoff_dir/nested"
ln -s "$handoff_dir" "$TMP_ROOT/handoff-alias"
nested_note="$handoff_dir/nested/sample-nested.md"
aliased_note="$TMP_ROOT/handoff-alias/${rollback_note##*/}"
foreign_note="$TMP_ROOT/other-home/data/session-handoffs/sample-foreign.md"
: > "$nested_note"
: > "$foreign_note"
cp "$launch_receipt" "$TMP_ROOT/ordinary-launch-receipt"
printf 'handoff_note=%s\n' "$foreign_note" >> "$launch_receipt"
for inherited_note in "$nested_note" "$aliased_note" "$foreign_note"; do
  printf '%s\n' "$predecessor_pid" > "$HOME_FIXTURE/state/.lock"
  printf '%s\n' "$predecessor_start" > "$HOME_FIXTURE/state/.lock.start"
  lock_as "$successor_pid" "$inherited_note" >/dev/null || fail "inherited note refused a flag-off claim: $inherited_note"
  [ "$(cat "$HOME_FIXTURE/state/.lock")" = "$successor_pid" ] || fail 'normal startup did not restore lock ownership'
done
mv "$TMP_ROOT/ordinary-launch-receipt" "$launch_receipt"
printf '%s\n' "$predecessor_pid" > "$HOME_FIXTURE/state/.lock"
printf '%s\n' "$predecessor_start" > "$HOME_FIXTURE/state/.lock.start"
env -u FM_FRESH_SESSION_NOTE FM_HOME="$HOME_FIXTURE" FM_PRIMARY_TEST_LOCK_CLAIMANT="$successor_pid" \
  "$CODE/bin/fm-lock.sh" >/dev/null || fail 'the note-free resumed session did not acquire the lock'
[ "$(cat "$HOME_FIXTURE/state/.lock")" = "$successor_pid" ] || fail 'the note-free resume did not restore lock ownership'
[ -f "$HOME_FIXTURE/state/.fresh-session" ] || fail 'flag-off acquisition deleted the handoff receipt'
pass 'turning off the flag refuses the submitted fresh launch and lets the resumed session acquire'

: > "$state/rollback-work.meta"
stop_rc=0
guard_as "$successor_pid" > "$HOME_FIXTURE/data/stop-output" 2>&1 || stop_rc=$?
[ "$stop_rc" = 2 ] || fail 'the resumed owner did not block with missing supervision'
budget=$(cat "$state/.turnend-claude-blocks")
OUT=$(guard_as "$FM_PRIMARY_TEST_RIVAL_PID" "$rollback_note" 2>&1) || fail "refused fresh session blocked Stop: $OUT"
[ -z "$OUT" ] || fail "refused fresh session printed a Stop notice: $OUT"
[ "$(cat "$state/.turnend-claude-blocks")" = "$budget" ] || fail 'refused fresh session replaced the resumed owner budget'
pass 'the refused fresh launch leaves the resumed session Stop budget intact after opt-out'

: > "$FM_PRIMARY_TEST_LOG"
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
capture start --brief sample
expect_rc 2
contains 'a prepared brief handoff is required'
kill "$successor_pid"
wait "$successor_pid" 2>/dev/null || true
successor_pid=''
kill "$FM_PRIMARY_TEST_RIVAL_PID"
wait "$FM_PRIMARY_TEST_RIVAL_PID" 2>/dev/null || true
FM_PRIMARY_TEST_RIVAL_PID=''
capture start
expect_rc 2
contains 'a prepared brief handoff is required'
no_mutation
pass 'a consumed receipt cannot report or launch a fresh brief'

reset_world
sleep 240 &
live_primary_pid=$!
export FM_PRIMARY_TEST_PID=$live_primary_pid
sleep 240 &
FM_PRIMARY_TEST_RIVAL_PID=$!
lock_as "$live_primary_pid" >/dev/null || fail 'could not lock the acknowledged launch fixture'
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
OUT=$(prepare "$live_primary_pid") || fail 'could not prepare the acknowledged launch fixture'
refused_note=${OUT#handoff_note=}
kill "$live_primary_pid"
wait "$live_primary_pid" 2>/dev/null || true
live_primary_pid=''
world "launch_pid=$FM_PRIMARY_TEST_RIVAL_PID" registration_pending_once=true
capture start --brief sample
expect_rc 0
contains 'pane=w1:p1'
python3 - <<'PY'
import json, os
with open(os.environ['FM_PRIMARY_TEST_LOG']) as log:
    calls = [json.loads(line)['args'] for line in log]
assert sum(call[:2] == ['pane', 'run'] for call in calls) == 1, calls
PY
pass 'the fresh launcher waits for agent registration without resubmitting the pane'
world registration_pending_once=false
capture ready
expect_rc 1
contains 'agent_detected=true'
rm "$HOME_FIXTURE/config/fresh-session-per-brief"
if lock_as "$FM_PRIMARY_TEST_RIVAL_PID" "$refused_note" >/dev/null 2>&1; then
  fail 'the acknowledged launch took the lock after opt-out'
fi
sleep 240 &
successor_pid=$!
export FM_PRIMARY_TEST_SUCCESSOR_PID=$successor_pid
lock_as "$successor_pid" >/dev/null || fail 'the resumed session could not take the lock'
FM_PRIMARY_TEST_PID="$successor_pid" initialize_primary
resumed_pane="{\"pane_id\":\"w1:p2\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t2\",\"terminal_id\":\"resumed\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true,\"process_pid\":$successor_pid}"
world "panes=[{\"pane_id\":\"w1:p1\",\"workspace_id\":\"w1\",\"tab_id\":\"w1:t1\",\"terminal_id\":\"term-1\",\"cwd\":\"$HOME_FIXTURE\",\"active\":true,\"agent_name\":\"helm\",\"process_pid\":$FM_PRIMARY_TEST_RIVAL_PID},
              $resumed_pane]"
capture ready
expect_rc 2
contains 'multiple live primary candidates'
pass 'readiness refuses an ambiguous rollback while both panes stay open'

kill "$FM_PRIMARY_TEST_RIVAL_PID"
wait "$FM_PRIMARY_TEST_RIVAL_PID" 2>/dev/null || true
FM_PRIMARY_TEST_RIVAL_PID=''
world "panes=[$resumed_pane]"
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
OUT=$(TASKS_AXI_BACKEND=markdown FM_PRIMARY_TEST_LOCK_CLAIMANT="$successor_pid" "$BIN" prepare-fresh \
  --home "$HOME_FIXTURE" --brief after-rollback --checkpoint "$checkpoint") \
  || fail 'the resumed owner could not prepare a different brief'
next_note=${OUT#handoff_note=}
kill "$successor_pid"
wait "$successor_pid" 2>/dev/null || true
successor_pid=''
sleep 240 &
live_primary_pid=$!
export FM_PRIMARY_TEST_PID=$live_primary_pid
world 'panes=[]' "launch_pid=$live_primary_pid"
capture start --brief after-rollback
expect_rc 0
contains 'pane=w2:p1'
grep -Fxq "handoff_note=$next_note" "$state/.primary-start" || fail 'start returned the prior brief instead of launching the prepared one'
grep -Fxq 'phase=launched' "$state/.primary-start" || fail 'the next launch did not finish naming'
kill "$live_primary_pid"
wait "$live_primary_pid" 2>/dev/null || true
live_primary_pid=''
pass 'a different brief launches after the previous refused pane closes'

reset_world
sleep 240 &
live_primary_pid=$!
export FM_PRIMARY_TEST_PID=$live_primary_pid
lock_as "$live_primary_pid" >/dev/null || fail 'could not start the prior session'
: > "$HOME_FIXTURE/config/fresh-session-per-brief"
OUT=$(prepare "$live_primary_pid") || fail 'could not prepare the fresh alarm fixture'
note=${OUT#handoff_note=}
kill "$live_primary_pid"
wait "$live_primary_pid" 2>/dev/null || true
live_primary_pid=''
bash -c 'trap "exit 0" TERM; while :; do sleep 1; done' &
successor_pid=$!
export FM_PRIMARY_TEST_SUCCESSOR_PID=$successor_pid
world "launch_pid=$successor_pid"
capture start --brief sample
expect_rc 0
lock_as "$successor_pid" "$note" >/dev/null || fail 'fresh session could not take the prepared lock'
: > "$state/rollback-work.meta"
printf '#!/bin/sh\nexit 1\n' > "$CODE/bin/fm-watch-arm.sh"

assert_stop_alarm_as() {
  local turn result
  for turn in 1 2 3; do
    result=0
    OUT=$(FM_CLAUDE_TURNEND_BLOCK_BUDGET=1 FM_CLAUDE_AUTOARM_EPOCH_FRESH=300 guard_as "$1" 2>&1) || result=$?
    if [ "$result" = 0 ] && [ -f "$state/.claude-autoarm-failure-alarmed" ]; then
      contains 'SUPERVISION IS GENUINELY DOWN'
      return 0
    fi
  done
  fail "session $1 did not raise its own Stop alarm: $OUT"
}

RC=0
OUT=$(FM_CLAUDE_AUTOARM_ATTEMPTS=1 stop_as "$successor_pid" 2>&1) || RC=$?
expect_rc 2
contains 'watcher auto-arm FAILED'
assert_stop_alarm_as "$successor_pid"
budget=$(cat "$state/.turnend-claude-blocks")
kill -TERM "$successor_pid"
wait "$successor_pid" || fail 'the fresh session did not exit normally'
successor_pid=''
rm "$HOME_FIXTURE/config/fresh-session-per-brief"

sleep 240 &
FM_PRIMARY_TEST_RIVAL_PID=$!
export FM_PRIMARY_TEST_RIVAL_PID
lock_as "$FM_PRIMARY_TEST_RIVAL_PID" >/dev/null || fail 'the resumed session did not acquire the lock'
RC=0
OUT=$(FM_CLAUDE_AUTOARM_EPOCH_FRESH=300 guard_as "$FM_PRIMARY_TEST_RIVAL_PID" 2>&1) || RC=$?
expect_rc 2
[ "$(cat "$state/.turnend-claude-blocks")" = "$budget" ] || fail 'the guard charged the departed session budget'
RC=0
OUT=$(FM_CLAUDE_AUTOARM_ATTEMPTS=1 stop_as "$FM_PRIMARY_TEST_RIVAL_PID" '' 2>&1) || RC=$?
expect_rc 2
contains 'watcher auto-arm FAILED'
[ ! -e "$state/.claude-autoarm-failure-alarmed" ] && [ ! -e "$state/.turnend-claude-blocks" ] \
  || fail 'the resumed session inherited the departed session alarm or budget'
assert_stop_alarm_as "$FM_PRIMARY_TEST_RIVAL_PID"
pass 'rollback starts a new Stop failure episode after the fresh owner exits'

reset_world
printf 'launch-v1\n' > "$HOME_FIXTURE/config/session-lock-owner"
: > "$state/launch-owner-work.meta"
cat > "$CODE/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${FM_PRIMARY_TEST_ARM_FAIL:-0}" != 1 ] || exit 1
cp "$FM_HOME/state/.claude-autoarm-epoch" "$FM_HOME/data/arming-epoch"
printf 'pending:downtime:fixture-launch-owner\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'signal: launch owner wake\n'
SH
OUT=$(FM_HOME="$HOME_FIXTURE" "$CODE/bin/fm-session-launch.sh" -- bash -eu -s "$CODE/bin" "$checkpoint" <<'SH'
bin=$1
export FM_PRIMARY_TEST_PID=$$ FM_PRIMARY_TEST_LOCK_CLAIMANT=$$
"$bin/fm-lock.sh" >&2
: > "$FM_HOME/config/fresh-session-per-brief"
TASKS_AXI_BACKEND=markdown "$bin/fm-primary-start.sh" prepare-fresh \
  --home "$FM_HOME" --brief sample --checkpoint "$2"
SH
) || fail 'the launch-v1 predecessor could not prepare the handoff'
launch_note=${OUT#handoff_note=}
[ -f "$launch_note" ] || fail 'the launch-v1 predecessor did not publish a handoff'

FM_HOME="$HOME_FIXTURE" FM_ROOT_OVERRIDE="$HOME_FIXTURE" "$CODE/bin/fm-session-launch.sh" \
  -- bash -eu -s "$CODE/bin" "$launch_note" <<'SH'
bin=$1
export FM_PRIMARY_TEST_PID=$$ FM_PRIMARY_TEST_LOCK_CLAIMANT=$$
export FM_FRESH_SESSION_NOTE=$2
state="$FM_HOME/state"
predecessor=$(cat "$state/.lock")
case "$("$bin/fm-lock.sh" status)" in
  'lock: stale '*) ;;
  *) echo 'launch-v1 predecessor must be stale before admission' >&2; exit 1 ;;
esac
python3 - "$FM_PRIMARY_TEST_STATE" "$$" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
state = json.loads(path.read_text())
state["launch_pid"] = int(sys.argv[2])
path.write_text(json.dumps(state))
PY
"$bin/fm-primary-start.sh" start --home "$FM_HOME" --backend herdr --harness claude --session fixture --brief sample

refuse_rival() {
  local rc=0 output
  output=$("$bin/fm-session-launch.sh" -- bash -eu -s "$bin" 2>&1 <<'RIVAL'
export FM_PRIMARY_TEST_RIVAL_PID=$$
python3 - "$FM_PRIMARY_TEST_STATE" "$FM_HOME" "$$" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
state = json.loads(path.read_text())
pid = int(sys.argv[3])
state["panes"].append({
    "pane_id": f"rival:p{pid}", "workspace_id": "rival", "tab_id": f"rival:t{pid}",
    "terminal_id": f"rival-{pid}", "cwd": sys.argv[2], "process_pid": pid, "active": True,
})
path.write_text(json.dumps(state))
PY
"$1/fm-lock.sh"
RIVAL
  ) || rc=$?
  if [ "$rc" != 1 ] || [[ "$output" != *"$1"* ]]; then
    printf 'unexpected launch-v1 rival result (exit %s): %s\n' "$rc" "$output" >&2
    return 1
  fi
}

refuse_rival 'claimant does not match the recorded Herdr launch'
[ "$(cat "$state/.lock")" = "$predecessor" ]
"$bin/fm-lock.sh"
generation=$("$bin/fm-lock.sh" verify-hook "$$")
[ "$generation" != legacy ]
refuse_rival 'another live firstmate session holds the lock'
[ "$("$bin/fm-lock.sh" verify-hook "$$")" = "$generation" ]
printf '%s\n' 'ok - the recorded-pane launch-v1 claimant alone can replace the stale predecessor'

run_guard() {
  FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 "$bin/fm-turnend-guard.sh" --claude \
    <<< '{"session_id":"launch-owner","stop_hook_active":false}'
}

rc=0
guard_output=$(run_guard 2>&1) || rc=$?
if [ "$rc" != 2 ]; then
  printf 'launch-bound guard should block before rewake (exit %s): %s\n' "$rc" "$guard_output" >&2
  exit 1
fi

rc=0
"$bin/fm-claude-stop-autoarm.sh" <<< '{}' || rc=$?
[ "$rc" = 2 ]
arming="$FM_HOME/data/arming-epoch"
epoch="$FM_HOME/state/.claude-autoarm-epoch"
grep -Fq 'outcome=arming ' "$arming"
grep -Fq 'outcome=rewake ' "$epoch"
for record in "$arming" "$epoch"; do
  grep -Fq "session_generation=$generation" "$record"
  if grep -q '^start=' "$record"; then
    echo "launch-bound ledger carried a duplicate start token: $record" >&2
    exit 1
  fi
done
if grep -q ' session_pid=' "$arming"; then
  echo 'launch-bound arming claim carried a duplicate session PID' >&2
  exit 1
fi
grep -Fq "session_pid=$$ " "$epoch"
run_guard

rc=0
FM_PRIMARY_TEST_ARM_FAIL=1 FM_CLAUDE_AUTOARM_ATTEMPTS=1 "$bin/fm-claude-stop-autoarm.sh" <<< '{}' || rc=$?
[ "$rc" = 2 ]
grep -Fq 'outcome=failed ' "$epoch"
if grep -q ' session_pid=' "$epoch"; then
  echo 'launch-bound failure outcome carried a duplicate session PID' >&2
  exit 1
fi
SH
pass 'launch-bound Stop blocks before rewake and keeps the session PID only on rewake'
