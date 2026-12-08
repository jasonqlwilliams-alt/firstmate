#!/usr/bin/env bash
# Opt-in drift guard for bin/fm_helm_transcript.py against the installed Claude
# Code. It opens a real AskUserQuestion card in a private tmux server and proves
# the card reads as open while it waits and as closed once answered, and that
# the card, the turn end and a compact are recorded the way the stop log reads
# them. Claude keeps its existing sign-in; the home, tmux server and session are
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
  tmux -L "$SOCKET" capture-pane -p -t helm >&2 2>/dev/null || true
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

card_is_open() { [ -n "$(open_card)" ]; }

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
tmux -L "$SOCKET" display-message -p -t helm '#{pane_pid}' > "$FMHOME/state/.lock"

wait_for 120 'an open card was never recognized' card_is_open
opened=$(open_card)
sleep 5
assert_equals "${opened%$'\t'*}" "$(open_card | cut -f1,2)" "Claude $VERSION: the waiting card changed on its own"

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
