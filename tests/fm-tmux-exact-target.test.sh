#!/usr/bin/env bash
# tests/fm-tmux-exact-target.test.sh - verify recorded pane targeting for
# capture, presence, input, and cleanup. Raw tmux targets can select a prefix
# neighbour, parse a dotted window name as a pane, or treat a session name
# as an ID. A saved binding must also reject removed links and recycled IDs.
#
# This suite uses a private tmux socket and disposable home with no harness
# or credentials.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
SLEEP_BIN=$(command -v sleep) || { echo "skip: sleep not found"; exit 0; }

REAL_TMUX=$(command -v tmux)
SOCKET="fm-exact-target-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-exact-target.XXXXXX") || exit 1
SESSION=fmlab

cleanup_all() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${LAB:-}" ] && rm -rf "$LAB"
}
trap cleanup_all EXIT

# A `tmux` shim on PATH so every bare `tmux` call reaches the private socket
# and never touches the host's real sessions.
mkdir -p "$LAB/shim" "$LAB/home/state" "$LAB/wt" "$LAB/base" "$LAB/neighbour"
worker_cwd=$(cd "$LAB/wt" && pwd -P) || fail "could not resolve the worker launch directory"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$LAB/shim/tmux"
PATH="$LAB/shim:$PATH"
export PATH
unset TMUX TMUX_PANE

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"

"$REAL_TMUX" -L "$SOCKET" -f /dev/null new-session -d -s "$SESSION" -n base -c "$LAB/base" \
  || fail "could not start the private tmux server"

# Each window prints a marker then idles, run directly as the window command so
# no case depends on interactive shell readiness.
new_window() {  # <session> <name> <marker>
  "$REAL_TMUX" -L "$SOCKET" new-window -d -t "$1:" -n "$2" -c "$LAB/wt" -- \
    sh -c "printf '%s\\n' '$3'; exec '$SLEEP_BIN' 600" \
    || fail "could not create window $1:$2"
}

wait_for_marker() {  # <raw-target> <marker>
  local i=0
  while [ "$i" -lt 100 ]; do
    "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$1" 2>/dev/null | grep -q "$2" && return 0
    sleep 0.05
    i=$((i + 1))
  done
  fail "window $1 never showed $2"
}

peek_lab() {
  FM_HOME="$LAB/home" FM_ROOT_OVERRIDE="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" "$ROOT/bin/fm-peek.sh" "$@"
}

split_pane=$(tmux split-window -d -P -F '#{pane_id}' -t "$SESSION:0" -c "$LAB/base" -- \
  sh -c "printf '%s\\n' SPLIT-PANE-MARKER; exec '$SLEEP_BIN' 600") \
  || fail "could not create the explicit split pane"
split_index=$(tmux display-message -p -t "$split_pane" '#{pane_index}')
explicit="$SESSION:0.$split_index"
wait_for_marker "$split_pane" SPLIT-PANE-MARKER
peek_lab "$explicit" 40 | grep -q SPLIT-PANE-MARKER \
  || fail "fm-peek should read the explicitly selected split pane"
fm_backend_target_exists tmux "$explicit" '' explicit \
  || fail "a live explicit split pane should pass the presence probe"
fm_backend_capture tmux "$split_index" 40 '' explicit | grep -q SPLIT-PANE-MARKER \
  || fail "the bare index must select the live split pane"
fm_backend_target_exists tmux "$split_index" '' explicit \
  || fail "the presence probe should accept the bare pane index"
if fm_backend_target_exists tmux "$SESSION:0.99" '' explicit; then
  fail "the presence probe must reject a missing split pane in a live window"
else
  [ "$?" -eq 1 ] || fail "a missing pane should report absence"
fi
pass "explicit tmux pane syntax works for capture and presence"

new_window "$SESSION" fm-mate MATE-ONE-MARKER
# shellcheck disable=SC2016 # The child shell expands its own positional parameters.
tmux new-window -d -t "$SESSION:" -n fm-mate2 -c "$LAB/neighbour" -- \
  sh -c 'printf "%s\n%s" "$1" "$2"; exec "$3" 600' sh NEIGHBOUR-TWO-MARKER '❯ visible draft' "$SLEEP_BIN" \
  || fail "could not create the neighbouring window with a draft"
wait_for_marker "=$SESSION:=fm-mate" MATE-ONE-MARKER
wait_for_marker "=$SESSION:=fm-mate2" NEIGHBOUR-TWO-MARKER

# Positive control: while the worker is open every read sees its own screen.
fm_backend_capture tmux "$SESSION:fm-mate" 40 | grep -q MATE-ONE-MARKER \
  || fail "an open worker window must capture its own screen"
fm_backend_target_exists tmux "$SESSION:fm-mate" \
  || fail "an open worker window must read as present"
[ "$(fm_backend_tmux_current_path "$SESSION:fm-mate")" = "$worker_cwd" ] \
  || fail "an open worker window must report its cwd"
mate_pane=$(tmux display-message -p -t "=$SESSION:=fm-mate" '#{pane_id}')
mate_window=$(tmux display-message -p -t "$mate_pane" '#{window_id}')
mate_index=$(tmux display-message -p -t "$mate_pane" '#{window_index}')
if ! fm_backend_target_exists tmux "$mate_pane" || ! fm_backend_target_exists tmux "$mate_window"; then
  fail "an open worker must read as present by pane and window ID"
fi
pass "open worker window reads its own screen"

"$REAL_TMUX" -L "$SOCKET" kill-window -t "=$SESSION:=fm-mate" \
  || fail "could not close the worker window"

# The masking condition: tmux itself still resolves the closed name by prefix.
"$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION:fm-mate" 2>/dev/null \
  | grep -q NEIGHBOUR-TWO-MARKER \
  || fail "precondition: a raw by-name read of the closed window must reach the prefix-named neighbour"
pass "precondition: raw tmux resolves the closed name to the surviving neighbour"

export FM_TMUX_EXPLICIT_TARGET="$SESSION:fm-mate"
out=$(fm_backend_capture tmux "$SESSION:fm-mate" 40 2>/dev/null) \
  && fail "capture of a closed worker window must fail, got: $out"
case "$out" in *NEIGHBOUR-TWO-MARKER*) fail "capture of a closed worker returned the neighbour's screen" ;; esac
pass "capture: closed worker window reads as missing, not the neighbour's screen"

for closed_target in "$SESSION:fm-mate" "$mate_pane" "$mate_window"; do
  rc=0
  fm_backend_target_exists tmux "$closed_target" || rc=$?
  [ "$rc" -eq 1 ] || fail "closed worker target $closed_target should report absence, got status $rc"
done
rc=0
fm_backend_target_exists tmux "$SESSION:$mate_index" '' explicit || rc=$?
[ "$rc" -eq 1 ] || fail "closed worker index $mate_index should report absence, got status $rc"
[ -z "$(fm_backend_tmux_current_path "$SESSION:fm-mate")" ] \
  || fail "a closed worker must not report its neighbour's cwd"
pass "liveness: closed worker window reads as missing"

state=$(fm_backend_agent_state tmux "$SESSION:fm-mate")
[ "$state" = missing ] || fail "agent state of a closed worker must be missing, got $state"
pass "agent state: closed worker window is missing"

[ "$(fm_backend_composer_state tmux "$SESSION:fm-mate2")" = pending ] \
  || fail "the surviving neighbour's visible draft must classify as pending"
fm_backend_composer_snapshot tmux "$SESSION:fm-mate" \
  && fail "composer snapshot of a closed worker window must fail"
[ "$(fm_backend_composer_state tmux "$SESSION:fm-mate")" = unknown ] \
  || fail "composer state of a closed worker window must be unknown"
[ "$(fm_pane_busy_state "$SESSION:fm-mate")" = unknown ] \
  || fail "busy read of a closed worker window must be unknown"
[ -z "$(fm_backend_tmux_current_command "$SESSION:fm-mate")" ] \
  || fail "current command of a closed worker window must be empty"
[ -z "$(fm_backend_tmux_foreground_comms "$SESSION:fm-mate")" ] \
  || fail "foreground process read of a closed worker window must be empty"
pass "composer, busy, and process reads: closed worker window reads nothing"
unset FM_TMUX_EXPLICIT_TARGET

# End to end through fm-peek with a recorded task in a disposable home.
printf 'window=%s:fm-mate\n' "$SESSION" > "$LAB/home/state/mate.meta"
out=$(peek_lab mate 40 2>&1) \
  && fail "fm-peek of a closed recorded worker must fail, got: $out"
case "$out" in
  *NEIGHBOUR-TWO-MARKER*) fail "fm-peek of a closed recorded worker showed the neighbour's screen" ;;
  *"window $SESSION:fm-mate not found"*) ;;
  *) fail "fm-peek did not report the closed recorded window missing: $out" ;;
esac
pass "fm-peek: closed recorded worker reads as missing"

test_multiline_decoy() {
  local target="$SESSION:fm-multiline-worker" name window stored_name raw_inventory out
  name=$'fm-multiline-decoy\n'"$target"
  if ! window=$(tmux new-window -dP -F '#{window_id}' -t "$SESSION:" -n "$name" -c "$LAB/neighbour" -- \
    sh -c "printf '%s\n' MULTILINE-DECOY-MARKER; exec '$SLEEP_BIN' 600" 2>&1); then
    case "$window" in
      *'invalid window name:'*) printf 'skip: tmux rejects multiline window names\n'; return 0 ;;
      *) fail "could not create the multiline decoy window: $window" ;;
    esac
  fi
  stored_name=$(tmux display-message -p -t "$window" '#{window_name}') \
    || fail "could not read the decoy name by its window ID"
  if [ "$stored_name" != "$name" ]; then
    printf 'skip: tmux does not preserve literal newlines in window names\n'
    return 0
  fi
  raw_inventory=$(tmux list-windows -t "=$SESSION:" -F '#{session_name}:#{window_name}') \
    || fail "could not read the raw multiline window inventory"
  grep -Fxq -- "$target" <<< "$raw_inventory" \
    || fail "raw tmux inventory did not expose the misleading worker line"
  wait_for_marker "$window" MULTILINE-DECOY-MARKER
  printf 'window=%s\n' "$target" > "$LAB/home/state/multiline-worker.meta"
  if out=$(peek_lab multiline-worker 40 2>&1); then
    fail "fm-peek read the multiline decoy as the recorded worker: $out"
  fi
  case "$out" in
    *MULTILINE-DECOY-MARKER*) fail "fm-peek returned the decoy screen" ;;
    *"window $target not found"*) ;;
    *) fail "fm-peek did not report the recorded worker missing: $out" ;;
  esac
  pass "fm-peek leaves the worker missing beside a multiline decoy"
}
test_multiline_decoy

# The surviving neighbour is still read exactly as itself.
fm_backend_capture tmux "$SESSION:fm-mate2" 40 | grep -q NEIGHBOUR-TWO-MARKER \
  || fail "the surviving neighbour must still capture its own screen"
pass "surviving neighbour still reads its own screen"

tmux link-window -s "$SESSION:fm-mate2" -t "$SESSION:99" \
  || fail "could not link the surviving window to a second index"
fm_backend_capture tmux "$SESSION:fm-mate2" 40 | grep -q NEIGHBOUR-TWO-MARKER \
  || fail "two links to the same window must still capture its screen"
fm_backend_target_exists tmux "$SESSION:fm-mate2" \
  || fail "two links to the same live window must still prove presence"
pass "repeated links to one window resolve to that window"

new_window "$SESSION" fm-duplicate FIRST-DUPLICATE
new_window "$SESSION" fm-duplicate SECOND-DUPLICATE
[ "$(fm_backend_agent_state tmux "$SESSION:fm-duplicate")" = unreadable ] \
  || fail "two identically named windows must leave agent state unreadable"
if fm_backend_target_exists tmux "$SESSION:fm-duplicate"; then
  fail "two identically named windows must not establish presence"
else
  [ "$?" -eq 2 ] || fail "duplicate windows must report unreadable presence"
fi
pass "duplicate worker names leave the endpoint unresolved"

new_window "$SESSION" %worker2 PERCENT-NEIGHBOUR
fm_backend_capture tmux "$SESSION:%worker" 40 >/dev/null 2>&1 \
  && fail "a missing percent-prefixed window name must not capture its neighbour"
pass "a qualified percent-prefixed name reads exactly"

new_window "$SESSION" fm-café ACCENTED-WINDOW-MARKER
accented_pane=$(tmux display-message -p -t "=$SESSION:=fm-café" '#{pane_id}')
wait_for_marker "$accented_pane" ACCENTED-WINDOW-MARKER
LC_ALL=C fm_backend_capture tmux "$SESSION:fm-café" 40 | grep -q ACCENTED-WINDOW-MARKER \
  || fail "an accented window name must remain readable from a C locale"
LC_ALL=C fm_backend_target_exists tmux "$SESSION:fm-caf_" \
  && fail "an accented window name must not establish presence under its ASCII replacement"
"$REAL_TMUX" -L "$SOCKET" new-session -d -s équipe -n fm-mate -c "$LAB/wt" \
  || fail "could not create the accented session"
LC_ALL=C fm_backend_target_exists tmux 'équipe:fm-mate' \
  || fail "an accented session name must remain readable from a C locale"
pass "inventory preserves non-ASCII names from a C locale"

literal_name='fm-#[bold],#{window_id}'
new_window "$SESSION" 'fm-#{a:35}[bold],#{a:35}{window_id}' LITERAL-WINDOW-MARKER
wait_for_marker "=$SESSION:=$literal_name" LITERAL-WINDOW-MARKER
fm_backend_capture tmux "$SESSION:$literal_name" 40 | grep -q LITERAL-WINDOW-MARKER \
  || fail "tmux format punctuation in a window name must remain literal"
pass "inventory matches format punctuation in window names literally"

"$REAL_TMUX" -L "$SOCKET" new-session -d -s 'semicolon\;' -n fm-mate -c "$LAB/wt" -- \
  sh -c "printf '%s\n' SEMICOLON-SESSION-MARKER; exec '$SLEEP_BIN' 600" \
  || fail "could not create a session with a terminal semicolon"
wait_for_marker '=semicolon;:=fm-mate' SEMICOLON-SESSION-MARKER
fm_backend_capture tmux 'semicolon;:fm-mate' 40 | grep -q SEMICOLON-SESSION-MARKER \
  || fail "a recorded session with a terminal semicolon must remain readable"
pass "inventory reads a session with a terminal semicolon"

# Session names are matched exactly too: a closed recorded session must not
# resolve to a prefix-named surviving session.
"$REAL_TMUX" -L "$SOCKET" new-session -d -s "${SESSION}2" -n fm-mate -c "$LAB/wt" -- \
  sh -c "printf '%s\\n' OTHER-SESSION-MARKER; exec '$SLEEP_BIN' 600" \
  || fail "could not create the prefix-named session"
"$REAL_TMUX" -L "$SOCKET" new-session -d -s fmla -n fm-solo -c "$LAB/wt" \
  || fail "could not create the short session"
wait_for_marker "=${SESSION}2:=fm-mate" OTHER-SESSION-MARKER
"$REAL_TMUX" -L "$SOCKET" kill-session -t "=$SESSION" || fail "could not close the recorded session"
"$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION:fm-mate" 2>/dev/null \
  | grep -q OTHER-SESSION-MARKER \
  || fail "precondition: a raw by-name read of the closed session must reach the prefix-named session"
fm_backend_capture tmux "$SESSION:fm-mate" 40 >/dev/null 2>&1 \
  && fail "capture in a closed recorded session must fail"
[ "$(fm_backend_agent_state tmux "$SESSION:fm-mate")" = missing ] \
  || fail "agent state in a closed recorded session must be missing"
pass "closed recorded session reads as missing despite a prefix-named session"

# A window name carrying a dot is read exactly rather than parsed as a pane.
new_window fmla fm-dot.0 DOTTED-MARKER
new_window fmla fm-dot DECOY-MARKER
dotted_inventory=$(tmux list-windows -t fmla -F '#{window_name} #{window_id}') \
  || fail "could not list the dotted worker and its decoy"
dotted_window=$(awk '$1 == "fm-dot.0" {print $2}' <<< "$dotted_inventory")
decoy_window=$(awk '$1 == "fm-dot" {print $2}' <<< "$dotted_inventory")
[ -n "$dotted_window" ] && [ -n "$decoy_window" ] && [ "$dotted_window" != "$decoy_window" ] \
  || fail "could not identify two distinct windows for the dotted target"
wait_for_marker "$dotted_window" DOTTED-MARKER
wait_for_marker "$decoy_window" DECOY-MARKER
tmux capture-pane -p -t fmla:fm-dot.0 | grep -Fq DECOY-MARKER \
  || fail "precondition: native tmux capture must select the undotted decoy"
fm_backend_capture tmux fmla:fm-dot.0 40 | grep -Fq DOTTED-MARKER \
  || fail "a dotted worker window name must capture its own screen"
pass "dotted window name reads exactly beside a live decoy"

# Real input consumers make a wrong send observable, independently of the
# adapter's return status or capture targeting.
# shellcheck disable=SC2016 # The pane shell expands its own marker and input.
input_loop='stty -echo || exit 1; printf "%s\n" "$1"; while IFS= read -r line; do printf "received: %s\n" "$line"; done'
input_window() {  # <session-id> <name> <marker>
  tmux new-window -dP -F '#{pane_id}' -t "$1:" -n "$2" -c "$LAB/wt" -- \
    sh -c "$input_loop" sh "$3"
}
probe_input() {
  local pane=$1 probe=$2
  if ! tmux send-keys -t "$pane" -l "$probe" || ! tmux send-keys -t "$pane" Enter; then
    fail "could not submit the probe to $pane"
  fi
  wait_for_marker "$pane" "received: $probe"
  tmux capture-pane -p -t "$pane" | grep -Fxq "received: $probe" \
    || fail "the probe in $pane did not receive exactly the expected bytes"
}
fmla_id=$(tmux display-message -p -t fmla: '#{session_id}')
input_pane=$(input_window "$fmla_id" fm-input.0 INPUT-WORKER) || fail "could not create dotted input window"
input_decoy=$(input_window "$fmla_id" fm-input INPUT-DECOY) || fail "could not create decoy input window"
wait_for_marker "$input_pane" INPUT-WORKER
wait_for_marker "$input_decoy" INPUT-DECOY
tmux send-keys -t fmla:fm-input.0 precondition Enter || fail "raw key send failed"
wait_for_marker "$input_decoy" 'received: precondition'
fm_backend_send_literal tmux fmla:fm-input.0 'literal-write' || fail "literal send to dotted worker failed"
fm_backend_send_key tmux fmla:fm-input.0 Enter || fail "key send to dotted worker failed"
wait_for_marker "$input_pane" 'received: literal-write'
probe_input "$input_decoy" dotted-decoy-probe
pass "literal text and Enter reach the exact dotted worker"

first_line="-- # literal \"' \$(unexpanded) \\ ;"
second_line='   # indented line'
payload="$first_line"$'\n'"$second_line"
if ! fm_backend_send_literal tmux fmla:fm-input.0 "$payload" ||
   ! fm_backend_send_key tmux fmla:fm-input.0 Enter; then
  fail "could not send literal tmux punctuation"
fi
wait_for_marker "$input_pane" 'received: -- # literal'
wait_for_marker "$input_pane" 'received:    # indented line'
screen=$(tmux capture-pane -p -t "$input_pane")
if ! grep -Fxq -- "received: $first_line" <<< "$screen" ||
   ! grep -Fxq -- "received: $second_line" <<< "$screen"; then
  fail "the nested tmux command changed the literal payload: $screen"
fi
pass "tmux preserves punctuation and indentation in multiline input"

printf 'window=fmla:fm-input.0\n' > "$LAB/home/state/input.meta"
fm_backend_send_literal tmux fmla:fm-input.0 'recorded-key' || fail "could not prepare the recorded key fixture"
FM_GATE_REFUSE_BYPASS=1 FM_HOME="$LAB/home" FM_ROOT_OVERRIDE="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" \
  "$ROOT/bin/fm-send.sh" input --key Enter || fail "fm-send rejected the recorded key target"
wait_for_marker "$input_pane" 'received: recorded-key'
pass "fm-send uses the recorded dotted name for named keys"

# awk is an ambiguous foreground process, so the inbox uses its normal
# non-strict composer path. A receipt records the bytes submitted by Enter.
doorbell_pane=$(tmux new-window -dP -F '#{pane_id}' -t "$fmla_id:" -n fm-doorbell.0 \
  -- awk -v receipt="$LAB/doorbell.received" '
    BEGIN {print "DOORBELL-WORKER"; fflush()}
    {print >> receipt; fflush(receipt)}
  ') || fail "could not create the doorbell worker"
doorbell_decoy=$(input_window "$fmla_id" fm-doorbell DOORBELL-DECOY) || fail "could not create the doorbell decoy"
wait_for_marker "$doorbell_pane" DOORBELL-WORKER
wait_for_marker "$doorbell_decoy" DOORBELL-DECOY
printf 'window=fmla:fm-doorbell.0\nharness=pi\n' > "$LAB/home/state/doorbell.meta"
FM_GATE_REFUSE_BYPASS=1 FM_HOME="$LAB/home" FM_ROOT_OVERRIDE="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" \
  "$ROOT/bin/fm-send.sh" doorbell 'regression test steer' || fail "fm-send rejected the doorbell fixture"
doorbell_inbox=$(cd "$LAB/home/state/doorbell.inbox" && pwd) || fail "fm-send did not create the test inbox"
expected_bell=": Firstmate instruction waiting: list '$doorbell_inbox'/*.msg and, in numeric order, read and act on each, then mv each handled file to '$doorbell_inbox'/handled/."
for ((attempt=0; attempt<50; attempt++)); do
  [ ! -s "$LAB/doorbell.received" ] || break
  sleep 0.05
done
grep -Fxq "$expected_bell" "$LAB/doorbell.received" || fail "the recorded worker did not receive its doorbell"
probe_input "$doorbell_decoy" doorbell-decoy-probe
if tmux capture-pane -p -t "$doorbell_decoy" | grep -Fq 'received: : Firstmate instruction waiting'; then
  fail "the decoy received the doorbell"
fi
pass "the inbox doorbell reaches the recorded dotted worker only"

original_pane=$(fm_tmux_exact_target fmla:fm-input.0) || fail "could not bind the original active pane"
second_pane=$(tmux split-window -dP -F '#{pane_id}' -t "$input_pane" -- \
  sh -c "$input_loop" sh SECOND-PANE) || fail "could not create a split pane"
wait_for_marker "$second_pane" SECOND-PANE
tmux select-pane -t "$second_pane" || fail "could not change the active pane"
expected_geometry=$(tmux display-message -p -t "$input_pane" '#{cursor_x} #{cursor_y} #{pane_width}x#{pane_height}')
fm_tmux_composer_snapshot "$original_pane" '' geometry || fail "could not capture the bound geometry snapshot"
if [ "$FM_COMPOSER_SNAPSHOT_TMUX_GEOMETRY" != "$expected_geometry" ] ||
   [[ "$FM_COMPOSER_SNAPSHOT_SCREEN" != *'received: recorded-key'* ]]; then
  fail "geometry snapshot did not use the original pane"
fi
fm_tmux_composer_snapshot "$second_pane" explicit geometry || fail "could not capture the explicit geometry snapshot"
[[ "$FM_COMPOSER_SNAPSHOT_SCREEN" == *SECOND-PANE* ]] || fail "geometry snapshot ignored the explicit pane"
if ! fm_backend_send_literal tmux "$original_pane" 'binding-kept' ||
   ! fm_backend_send_key tmux "$original_pane" Enter; then
  fail "the original pane binding did not deliver"
fi
wait_for_marker "$input_pane" 'received: binding-kept'
probe_input "$second_pane" active-split-probe
tmux select-pane -t "$input_pane" || fail "could not restore the active pane"
pass "changing the active pane cannot retarget an existing binding"

input_window_id=$(tmux display-message -p -t "$input_pane" '#{window_id}')
tmux move-window -s "$fmla_id:$input_window_id" -t "$fmla_id:87" \
  || fail "could not change the bound window's index"
if ! fm_backend_send_literal tmux "$original_pane" 'window-index-changed' ||
   ! fm_backend_send_key tmux "$original_pane" Enter; then
  fail "window renumbering invalidated the binding"
fi
wait_for_marker "$input_pane" 'received: window-index-changed'
pane_index=$(tmux display-message -p -t "$input_pane" '#{pane_index}')
tmux set-window-option -t "$input_pane" pane-base-index 7 || fail "could not change the pane base index"
[ "$(tmux display-message -p -t "$input_pane" '#{pane_index}')" != "$pane_index" ] \
  || fail "precondition: the bound pane index must change"
if ! fm_backend_send_literal tmux "$original_pane" 'pane-index-changed' ||
   ! fm_backend_send_key tmux "$original_pane" Enter; then
  fail "pane renumbering invalidated the binding"
fi
wait_for_marker "$input_pane" 'received: pane-index-changed'
pass "a pane binding survives changes to window and pane indices"

prefix_pane=$(input_window "$fmla_id" fm-prefix2 INPUT-PREFIX-NEIGHBOUR) || fail "could not create prefix neighbour"
wait_for_marker "$prefix_pane" INPUT-PREFIX-NEIGHBOUR
fm_backend_send_literal tmux fmla:fm-prefix 'missing-worker-write' >/dev/null 2>&1 \
  && fail "literal text send accepted a missing worker beside a prefix neighbour"
probe_input "$prefix_pane" prefix-neighbour-probe
pass "a missing worker receives no input through its prefix neighbour"

shadow_name=$fmla_id
shadow_id=$(tmux new-session -dP -F '#{session_id}' -s "$shadow_name" -n base -c "$LAB/base") \
  || fail "could not create a session literally named $shadow_name"
shadow_pane=$(input_window "$shadow_id" fm-session-id INPUT-LITERAL-SESSION) || fail "could not create literal-session worker"
id_decoy=$(input_window "$fmla_id" fm-session-id INPUT-ID-DECOY) || fail "could not create ID-session decoy"
wait_for_marker "$shadow_pane" INPUT-LITERAL-SESSION
wait_for_marker "$id_decoy" INPUT-ID-DECOY
tmux capture-pane -p -t "$shadow_name:fm-session-id" | grep -q INPUT-ID-DECOY \
  || fail "precondition: native tmux must interpret the literal session name as an ID"
fm_backend_capture tmux "$shadow_name:fm-session-id" 40 | grep -q INPUT-LITERAL-SESSION \
  || fail "the recorded session name must win over the matching session ID"
(
  fm_tmux_use_relaunch_routing
  target="$shadow_name:fm-session-id"
  [ "$(fm_backend_agent_state tmux "$target")" = missing ] || exit 1
  [ "$(fm_backend_run_timed 2000 fm_backend_agent_state tmux "$target")" = missing ] || exit 1
  fm_backend_tmux_current_path "$target" >/dev/null && exit 1
  status=0
  fm_backend_target_exists tmux "$target" || status=$?
  [ "$status" -eq 1 ]
) || fail "relaunch must recreate when main's session-scoped lookup cannot admit the recorded worker"
pass "relaunch admission treats a session-ID collision as missing"
if ! fm_backend_send_literal tmux "$shadow_name:fm-session-id" 'session-write' ||
   ! fm_backend_send_key tmux "$shadow_name:fm-session-id" Enter; then
  fail "could not send to literal session name"
fi
wait_for_marker "$shadow_pane" 'received: session-write'
probe_input "$id_decoy" session-decoy-probe
shadow_target="$shadow_name:fm-session-id"
shadow_binding=$(fm_tmux_exact_target "$shadow_target") || fail "could not bind the literal-session worker"
shadow_snapshot=$(fm_backend_tmux_close_snapshot "$shadow_target" "$shadow_binding") \
  || fail "could not take a close inventory from the bound literal session"
[ "$(fm_backend_tmux_close_snapshot "$shadow_target")" = "$shadow_snapshot" ] \
  || fail "closing without a prior pane binding must inventory the same literal window"
fm_backend_tmux_close_if_unchanged "$shadow_target" "$shadow_snapshot" "$shadow_binding" \
  || fail "could not close the recorded literal-session worker"
if tmux display-message -p -t "$shadow_id:fm-session-id" '#{pane_id}' | grep -Fxq "$shadow_pane"; then
  fail "recorded cleanup left the worker in the literal session running"
fi
wait_for_marker "$id_decoy" INPUT-ID-DECOY
pass "reads, writes, and cleanup honor literal ID-shaped session names"

linked_index=$(tmux display-message -p -t "$input_pane" '#{window_index}')
tmux link-window -s "$fmla_id:$linked_index" -t "$shadow_id:99" || fail "could not link worker into another session"
linked_binding=$(fm_tmux_exact_target fmla:fm-input.0) || fail "could not bind the recorded linked pane"
fm_backend_target_exists tmux "$linked_binding" || fail "linked pane should be present before unlink"
tmux select-window -t "$shadow_id:99" || fail "could not select the alternate link"
[ "$(tmux display-message -p -t "$input_pane" '#{session_id}')" = "$shadow_id" ] \
  || fail "precondition: the bare pane ID must resolve through the alternate session"
tmux set-hook -t "$fmla_id" after-send-keys "set-option -t '$fmla_id' @linked-send recorded" \
  || fail "could not install the recorded session hook"
tmux set-hook -t "$shadow_id" after-send-keys "set-option -t '$shadow_id' @linked-send alternate" \
  || fail "could not install the alternate session hook"
[ "$(fm_tmux_pane_command "$linked_binding" display-message -p '#{session_id}')" = "$fmla_id" ] \
  || fail "guarded read used the alternate session context"
fm_backend_send_literal tmux "$linked_binding" 'linked-session-probe' || fail "could not send to the linked pane"
[ "$(tmux show-options -qv -t "$fmla_id" @linked-send)" = recorded ] \
  && [ -z "$(tmux show-options -qv -t "$shadow_id" @linked-send)" ] \
  || fail "guarded send did not run only the recorded session hook"
tmux set-hook -u -t "$fmla_id" after-send-keys || fail "could not clear the recorded session hook"
tmux set-hook -u -t "$shadow_id" after-send-keys || fail "could not clear the alternate session hook"
tmux send-keys -t "$input_pane" Enter || fail "could not submit the linked pane probe"
wait_for_marker "$input_pane" 'received: linked-session-probe'
pass "guarded reads and writes use the recorded session of a linked window"
tmux unlink-window -t "$fmla_id:$linked_index" || fail "could not unlink worker from its recorded session"
wait_for_marker "$input_pane" 'received: pane-index-changed'
fm_backend_target_exists tmux "$linked_binding" && fail "the old link still proved presence"
fm_backend_capture tmux "$linked_binding" 40 2>/dev/null && fail "the old link still returned a screen"
fm_tmux_composer_snapshot "$linked_binding" '' geometry && fail "the old link still returned a geometry snapshot"
[[ -z "$FM_COMPOSER_SNAPSHOT_TMUX_TARGET" && -z "$FM_COMPOSER_SNAPSHOT_TMUX_GEOMETRY" ]] ||
  fail "a refused geometry snapshot retained its preceding target or geometry"
fm_backend_send_literal tmux "$linked_binding" 'unlinked-write' 2>/dev/null && fail "the old link still accepted text"
fm_backend_send_key tmux "$linked_binding" Enter 2>/dev/null && fail "the old link still accepted Enter"
fm_backend_kill tmux "$linked_binding" || fail "stale link cleanup must remain best-effort"
probe_input "$input_pane" surviving-link-probe
pass "a bound worker becomes unavailable when its recorded session link is removed"

move_source=$(input_window "$fmla_id" fm-move-source MOVE-SOURCE) || fail "could not create move source"
move_destination=$(input_window "$fmla_id" fm-move-destination MOVE-DESTINATION) || fail "could not create move destination"
wait_for_marker "$move_source" MOVE-SOURCE
wait_for_marker "$move_destination" MOVE-DESTINATION
move_binding=$(fm_tmux_exact_target fmla:fm-move-source) || fail "could not bind move source"
move_sibling=$(tmux split-window -dP -F '#{pane_id}' -t "$move_source" -- sh -c "$input_loop" sh MOVE-SIBLING) ||
  fail "could not create a sibling in the source window"
tmux select-pane -t "$move_source" || fail "could not make the moving pane active"
(
  tmux() {
    command tmux "$@" || return "$?"
    if [ "$1" = list-windows ]; then
      command tmux join-pane -d -s "$move_source" -t "$move_destination"
    fi
  }
  [ "$(fm_backend_endpoint_state tmux fmla:fm-move-source fm-move-source)" = present ]
) || fail "watcher must report a recorded window present when only its active split moves"
[ "$(tmux display-message -p -t "$move_source" '#{window_name}')" = fm-move-destination ] \
  || fail "the formerly active pane did not move to the destination window"
fm_backend_capture tmux "$move_binding" 40 2>/dev/null && fail "stale binding read the moved pane"
fm_backend_send_literal tmux "$move_binding" 'moved-pane-write' 2>/dev/null &&
  fail "stale binding accepted input on the moved pane"
fm_backend_kill tmux "$move_binding" || fail "moving a pane must leave cleanup best-effort"
probe_input "$move_source" moved-pane-probe
probe_input "$move_destination" destination-pane-probe
fm_backend_target_exists tmux fmla:fm-move-source || fail "stale cleanup closed the source window"
pass "a binding cannot access a pane moved to another window"

fm_backend_tmux_kill_created fmla:fm-move-source "$move_binding" || true
probe_input "$move_sibling" abort-source-split-probe
probe_input "$move_source" abort-moved-pane-probe
probe_input "$move_destination" abort-destination-probe
pass "fresh abort cleanup leaves both windows open after the bound pane moves"

park_pane=$(input_window "$fmla_id" fm-park-split PARK-WORKER) || fail "could not create the park fixture window"
park_sibling=$(tmux split-window -dP -F '#{pane_id}' -t "$park_pane" -- sh -c "$input_loop" sh PARK-SIBLING) \
  || fail "could not create the surviving split"
tmux select-pane -t "$park_pane" || fail "could not select the pane to remove"
printf 'window=fmla:fm-park-split\nbackend=tmux\nkind=ship\nspawn_gen=first\n' > "$LAB/home/state/park-split.meta"
park_lab() {
  FM_GATE_REFUSE_BYPASS=1 FM_HOME="$LAB/home" FM_ROOT_OVERRIDE="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" \
    "$ROOT/bin/fm-park-retained.sh" park-split mark
}
if out=$(
  tmux() {
    command tmux "$@" || return "$?"
    if [ "$1" = list-windows ]; then
      command tmux kill-pane -t "$park_pane"
    fi
  }
  export -f tmux
  export park_pane
  park_lab 2>&1
); then
  fail "park accepted a window whose active pane disappeared"
fi
[[ "$out" = *'could not be confirmed missing (present)'* ]] || fail "unexpected park refusal: $out"
[ ! -e "$LAB/home/state/park-split.parked-retained" ] || fail "park recorded a mark for a surviving window"
[ "$(tmux list-panes -t fmla:fm-park-split -F '#{pane_id}')" = "$park_sibling" ] \
  || fail "the park fixture must leave only the surviving split in the recorded window"
tmux kill-window -t "$park_sibling" || fail "could not close the park fixture window"
park_lab >/dev/null || fail "park refused the missing window"
[ "$(cat "$LAB/home/state/park-split.parked-retained")" = $'tmux:fmla:fm-park-split\tfirst' ] \
  || fail "park did not mark the missing window's recorded incarnation"
pass "park refuses a surviving tmux window and marks it once it is gone"

tmux new-session -d -s firstmate-lab -n fm-detached -c "$LAB/neighbour" \
  || fail "could not create the prefix-named session"
detached_session=$(fm_backend_tmux_container_ensure) || fail "could not ensure the detached session"
[ "$detached_session" = firstmate ] || fail "unexpected detached session $detached_session"
detached_window=$(fm_backend_tmux_create_task "$detached_session" fm-detached "$worker_cwd") \
  || fail "a matching window in the prefix-named session must not block creation"
[ "$(fm_tmux_pane_command "$detached_window" display-message -p '#{session_name}')" = firstmate ] \
  || fail "the detached worker must belong to the literal firstmate session"
[ "$(fm_backend_tmux_container_ensure)" = firstmate ] \
  || fail "the literal firstmate session should be reusable"
fm_backend_kill tmux "$detached_window" \
  || fail "bound spawn cleanup failed"
fm_backend_target_exists tmux "$detached_session:fm-detached" \
  && fail "bound spawn cleanup did not close its own window"
fm_backend_target_exists tmux firstmate-lab:fm-detached \
  || fail "bound spawn cleanup closed the neighboring window"
pass "detached spawn creates and reuses the literal firstmate session"

# Restart the private server twice so both its old and replacement windows
# have the same names, indices and pane/window IDs.
restart_server() {  # <marker>
  local attempt=0
  tmux kill-server || fail "could not stop the private tmux server"
  while tmux list-sessions >/dev/null 2>&1; do
    [ "$attempt" -lt 100 ] || fail "the old private server did not stop"
    sleep 0.05
    attempt=$((attempt + 1))
  done
  tmux -f /dev/null new-session -d -s reuse -n fm-reuse -c "$LAB/wt" -- \
    sh -c "$input_loop" sh "$1" \
    || fail "could not start the replacement private tmux server"
  wait_for_marker reuse:fm-reuse "$1"
}
restart_server BEFORE-RESTART
before=$(fm_tmux_exact_target reuse:fm-reuse) || fail "could not bind the original server's pane"
restart_server AFTER-RESTART
after=$(fm_tmux_exact_target reuse:fm-reuse) || fail "could not bind the replacement server's pane"
[ "$before" != "$after" ] && [ "${before#*:*:*:}" = "${after#*:*:*:}" ] \
  || fail "precondition: the replacement server must reuse the window and pane identities"
fm_backend_target_exists tmux "$before" && fail "a binding from the stopped server still proved presence"
fm_backend_send_literal tmux "$before" 'stale-server-write' 2>/dev/null \
  && fail "a binding from the stopped server still accepted text"
fm_backend_send_key tmux "$before" Enter 2>/dev/null \
  && fail "a binding from the stopped server still accepted Enter"
fm_backend_kill tmux "$before" || fail "stale spawn cleanup must remain best-effort"
wait_for_marker reuse:fm-reuse AFTER-RESTART
replacement_pane=$(tmux display-message -p -t reuse:fm-reuse '#{pane_id}') || fail "could not identify the replacement pane"
probe_input "$replacement_pane" restarted-server-probe
if ! fm_backend_send_literal tmux "$after" replacement-write ||
   ! fm_backend_send_key tmux "$after" Enter; then
  fail "the fresh binding could not write to the replacement server"
fi
wait_for_marker reuse:fm-reuse 'received: replacement-write'
pass "a restarted tmux server cannot inherit a stale pane binding"

# An aborted spawn closes the window it created by that window's id. Window ids
# are unique only within one tmux server lifetime, so after a server restart
# the recorded id can name another home's window. The guarded close must leave
# that window open and still close the task's own window. tmux display-message
# succeeds silently for a missing target, so presence is read from the inventory.
window_present() { tmux list-windows -a -F '#{window_id} #{session_name}:#{window_name}' 2>/dev/null | grep -Fxq -- "$1"; }
# A server just killed can still be exiting on the socket, so a restart retries.
restart_cleanup_server() {  # <session> <window> <dir>
  local attempt
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    "$REAL_TMUX" -L "$SOCKET" -f /dev/null new-session -d -s "$1" -n "$2" -c "$3" >/dev/null 2>&1 && return 0
    "$SLEEP_BIN" 0.3
  done
  return 1
}
for replacement_session in reuse decoy; do
  restart_cleanup_server reuse fm-original "$LAB/wt" || fail "could not start the spawn fixture server"
  original_session_id=$(tmux display-message -p -t reuse: '#{session_id}')
  (
    tmux() {
      if [ "$1" = new-window ]; then
        restart_cleanup_server "$replacement_session" fm-survivor "$LAB/wt" || exit 1
      fi
      command tmux "$@"
    }
    status=0
    out=$(fm_backend_tmux_create_task reuse fm-refused "$worker_cwd" 2>&1) || status=$?
    [ "$status" -ne 0 ] && [[ "$out" = *"session changed while creating window"* ]]
  ) || fail "spawn must reject creation on the replacement tmux server"
  [ "$(tmux display-message -p -t "$replacement_session:" '#{session_id}')" = "$original_session_id" ] \
    || fail "the replacement server must reuse the destination session ID"
  [ "$(tmux list-windows -a -F '#{session_name}:#{window_name}')" = "$replacement_session:fm-survivor" ] \
    || fail "refused spawn must remove only the new window"
done
pass "fresh spawn refuses a reused session ID and closes only its new window"

restart_cleanup_server reuse fm-survivor "$LAB/wt" || fail "could not start the rename fixture server"
(
  tmux() {
    if [ "$1" = new-window ]; then
      command tmux rename-session -t reuse moved || exit 1
    fi
    command tmux "$@"
  }
  status=0
  out=$(fm_backend_tmux_create_task reuse fm-refused "$worker_cwd" 2>&1) || status=$?
  [ "$status" -ne 0 ] && [[ "$out" = *"session changed while creating window"* ]]
) || fail "spawn must refuse to publish the old session name after a rename"
[ "$(tmux list-windows -a -F '#{session_name}:#{window_name}')" = moved:fm-survivor ] \
  || fail "refused spawn must leave the renamed session's original window open"
pass "fresh spawn rejects a session renamed before window creation"

restart_cleanup_server reuse fm-reuse "$LAB/wt" || fail "could not start the close fixture server"
original_server=$(tmux display-message -p -t reuse: '#{pid}')
(
  tmux() {
    if [ "$1" = list-windows ]; then
      restart_cleanup_server reuse fm-reuse "$LAB/wt" || exit 1
    fi
    command tmux "$@"
  }
  ! fm_backend_tmux_close_snapshot reuse:fm-reuse >/dev/null
) || fail "teardown must refuse inventory from an identically named replacement session"
[ "$(tmux display-message -p -t reuse: '#{pid}')" != "$original_server" ] \
  && [ "$(tmux list-windows -a -F '#{session_name}:#{window_name}')" = reuse:fm-reuse ] \
  || fail "the identically named replacement window must survive"
pass "teardown inventory rejects a session ID reused on a replacement server"

fm_backend_tmux_container_ensure >/dev/null || fail "could not recreate the firstmate session"
created=$(fm_backend_tmux_create_task firstmate fm-created "$worker_cwd") \
  || fail "could not create the task window"
fm_backend_tmux_kill_created firstmate:fm-created "$created" || true
remaining_windows=$(tmux list-windows -a -F '#{session_name}:#{window_name}') \
  || fail "could not read the window inventory after the guarded close"
grep -Fxq firstmate:fm-created <<< "$remaining_windows" \
  && fail "the guarded close must close the task's own window"
pass "guarded close closes the window the task created"

own=$(fm_backend_tmux_create_task firstmate fm-renamed "$worker_cwd") \
  || fail "could not create the window to rename"
own_window=${own%:*}
own_window=${own_window##*:}
tmux rename-window -t "$own_window" fm-other-task || fail "could not rename the window"
fm_backend_tmux_kill_created firstmate:fm-renamed "$own" || true
window_present "$own_window firstmate:fm-other-task" \
  || fail "the guarded close must leave a window that no longer carries the task name"
pass "guarded close leaves a window whose name no longer matches"

restart_cleanup_server firstmate fm-reused "$LAB/wt" \
  || fail "could not start the task's tmux server"
reused_id=$(tmux display-message -p -t '=firstmate:=fm-reused' '#{window_id}') \
  || fail "could not read the task window id"
restart_cleanup_server other-home fm-other "$LAB/neighbour" \
  || fail "could not restart the tmux server for another home"
window_present "$reused_id other-home:fm-other" \
  || fail "precondition: the restarted server must reuse the recorded window id $reused_id"
fm_backend_tmux_kill_created firstmate:fm-reused "$reused_id" || true
window_present "$reused_id other-home:fm-other" \
  || fail "the guarded close closed another home's window that reused the id"
pass "guarded close leaves another home's window that reused the id after a restart"

restart_cleanup_server firstmate fm-reused "$LAB/wt" \
  || fail "could not start the first private server"
before=$(fm_tmux_exact_target firstmate:fm-reused) || fail "could not bind the first window"
restart_cleanup_server firstmate fm-reused "$LAB/neighbour" \
  || fail "could not start the second private server"
after=$(fm_tmux_exact_target firstmate:fm-reused) || fail "could not bind the replacement window"
[ "$before" != "$after" ] && [ "${before#*:*:*:}" = "${after#*:*:*:}" ] \
  || fail "precondition: an identically named replacement must reuse the window and pane IDs"
fm_backend_tmux_kill_created firstmate:fm-reused "$before" || true
fm_backend_target_exists tmux "$after" || fail "guarded close closed the identically named replacement"
pass "fresh spawn cleanup rejects a replacement server even when names match"
