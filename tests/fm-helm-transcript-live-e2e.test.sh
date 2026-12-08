#!/usr/bin/env bash
# Opt-in drift guard for bin/fm_helm_transcript.py against the installed Claude
# Code. It opens a real AskUserQuestion card in a private tmux server and checks
# the report against Claude's transcript while the card waits and once answered.
# The guard also checks the resulting Stop and a compact. Claude keeps its
# existing sign-in; the home, tmux server and session are
# this test's own.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate opt-in FM_HELM_TRANSCRIPT_LIVE_E2E claude tmux python3

VERSION=$(claude --version)
SOCKET="fm-helm-transcript-$$"
# Inside the checkout, so its existing workspace trust covers the session.
LAB="$ROOT/.fm-helm-transcript-live.$$"
FMHOME="$LAB/home"
OUTDIR="$LAB/out"
SESSION=$(python3 -c 'import uuid; print(uuid.uuid4())')
KEPT="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$(printf '%s' "$FMHOME" | sed 's/[^A-Za-z0-9]/-/g')"

cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  rm -rf -- "${LAB:?}"
  rm -rf -- "${KEPT:?}/${SESSION:?}.jsonl" "${KEPT:?}/${SESSION:?}"
  rmdir "$KEPT" 2>/dev/null || true
}
trap 'fm_test_cleanup_exit "$?" fm_test_cleanup_after cleanup' EXIT

live_fail() {
  fail "Claude $VERSION: $*"
}

open_card() {
  python3 "$ROOT/bin/fm_helm_transcript.py" open-card --home "$FMHOME" 2>/dev/null
}

wait_for() {  # <seconds> <what> <command...>
  local limit=$1 what=$2 i
  shift 2
  for ((i = 0; i < limit; i++)); do
    "$@" && return 0
    sleep 1
  done
  live_fail "$what"
}

card_is_waiting() {
  python3 - "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions/$pid.json" "$SESSION" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as stream:
        record = json.load(stream)
except (OSError, ValueError):
    sys.exit(1)
sys.exit(record.get("sessionId") != sys.argv[2] or record.get("status") != "waiting")
PY
}

no_card_is_open() { local found; found=$(open_card) && [ -z "$found" ]; }

log_has() {  # <extended-regex>
  "$ROOT/bin/fm-stop-log.py" --home "$FMHOME" --out-dir "$OUTDIR" \
    --date "$(TZ=America/Los_Angeles date +%Y-%m-%d)" >/dev/null 2>&1 || return 1
  grep -hEq -- "$1" "$OUTDIR"/firstmate-stop-log-*.md
}

# Run as a standalone session even when this test is started by another one.
while IFS= read -r name; do
  [ "$name" = CLAUDE_CONFIG_DIR ] || unset "$name"
done < <(compgen -e | grep '^CLAUDE')

mkdir -p "$FMHOME/state" "$OUTDIR"
env -u TMUX -u TMUX_PANE tmux -f /dev/null -L "$SOCKET" new-session -d -s helm -x 140 -y 45 -c "$FMHOME" \
  claude --session-id "$SESSION" --model haiku --setting-sources user --tools AskUserQuestion \
  --settings '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"true"}]}]}}' \
  'Call the AskUserQuestion tool exactly once, with one question whose header is exactly Probe and whose options are Left and Right. After the answer, reply with only OK.' \
  || live_fail 'could not start the private session'
pid=$(tmux -L "$SOCKET" display-message -p -t helm '#{pane_pid}')
start=$(bash -c '. "$1"; fm_pid_start_time "$2"' _ "$ROOT/bin/fm-session-lock-record-lib.sh" "$pid") ||
  live_fail 'could not read the live session start proof'
printf '%s\n' "$pid" > "$FMHOME/state/.lock"
printf '%s\nstart=%s\n' "$pid" "$start" > "$FMHOME/state/.lock.start"

wait_for 120 'the live card never reached waiting' card_is_waiting
opened=$(open_card) || live_fail 'the live session could not be verified'
if [ -n "$opened" ]; then
  log_has '^\| Probe \| .* PT \| still open \|$' || live_fail 'missing confirmed open card in the log'
fi

tmux -L "$SOCKET" send-keys -t helm Enter
wait_for 60 'the answered card was not recognized in the transcript' \
  log_has '^\| Probe \| .* PT \| [0-9-]+ [0-9:]+ [AP]M PT \|$'
wait_for 60 'no Stop was recognized after the turn ended' \
  log_has '^\| Longest stretch with no Stop \| .*\(Stop\)'
wait_for 10 'the answered card still reads as open' no_card_is_open

tmux -L "$SOCKET" send-keys -t helm -l /compact
sleep 1
tmux -L "$SOCKET" send-keys -t helm Enter
wait_for 120 'a compact was not recognized with its token counts' \
  log_has '^\| [0-9-]+ [0-9:]+ [AP]M PT \| [0-9,]+ \| [0-9,]+ \|$'

pass "Claude $VERSION: cards, Stops and compacts are read from a real transcript"
