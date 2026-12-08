#!/usr/bin/env bash
# fm-send typed-plane post-submit settle pause (FM_SEND_SETTLE).
#
# A typed-plane fm-send success only proves the composer cleared - the Enter
# landed and the text was submitted. The harness then takes a beat to spin up the
# turn before its busy footer appears, so an immediate peek after fm-send returns
# would see the stale idle pane. fm-send therefore pauses FM_SEND_SETTLE seconds
# (default 1, 0 disables) after a successful typed submit, so the receiving turn
# has time to visibly start. These tests use an explicit backend target to stay on
# that plane and pin the behavior hermetically (stubbed tmux + sleep, no real
# agent):
#   1. A successful typed text send pauses for the FM_SEND_SETTLE value (default 1).
#   2. FM_SEND_SETTLE=0 produces no pause at all (sleep is never invoked for it).
#   3. The pause is tunable (FM_SEND_SETTLE=7 pauses 7).
#   4. The --key path never pauses (it bypasses the submit/settle path entirely).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"

SEND="$ROOT/bin/fm-send.sh"

TMP_ROOT=$(fm_test_tmproot fm-send-settle)

# A fake tmux that lets fm-send's submit path reach a clean "empty" verdict, plus a
# fake sleep that records every requested duration (one per line) instead of
# sleeping. send-keys always succeeds; display-message yields a numeric cursor_y;
# capture-pane returns an empty bordered composer so fm_tmux_composer_state reads
# "empty" (submit landed) on the first Enter. The sleep log path comes from
# FM_SLEEP_LOG.
make_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    [ -z "${FM_TEST_KEYS:-}" ] || printf '%s\n' "${*: -1}" >> "$FM_TEST_KEYS"
    exit 0 ;;
  display-message)
    if fm_fake_tmux_submit_format "${*: -1}"; then exit 0; fi
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  # The live window inventory the exact-window reads confirm membership in.
  list-windows) printf '@1 sess:win\n' | fm_fake_tmux_window_ids "$@"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  fm_fake_tmux_submit_ps "$fb"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >> "$FM_SLEEP_LOG"
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

# run_send <fakebin> <sleep-log> [env-assignments...] -- <fm-send args...>
# Runs fm-send.sh with the stubs on PATH. FM_ROOT_OVERRIDE points at a non-repo
# temp dir so fm-guard's tangle check stays silent, and FM_HOME at an empty home so
# no in-flight task is seen; guard noise goes to stderr (discarded). Echoes nothing;
# returns fm-send's exit code.
run_send() {
  local fb=$1 log=$2 home; shift 2
  home="$TMP_ROOT/home-$RANDOM"; mkdir -p "$home/state"
  : > "$log"
  env "$@" PATH="$fb:$PATH" \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SLEEP_LOG="$log" \
    "$SEND" "sess:win" "hello captain" 2>/dev/null
}

test_default_send_pauses_one_second() {
  local dir fb log rc last
  dir="$TMP_ROOT/default"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/sleep.log"
  run_send "$fb" "$log"; rc=$?
  expect_code 0 "$rc" "default send should succeed"
  last=$(tail -1 "$log")
  [ "$last" = 1 ] || fail "default send: expected a trailing 1s settle pause, got '$last'"$'\n'"--- sleeps ---"$'\n'"$(cat "$log")"
  pass "fm-send: a successful text send pauses the default 1s after submit"
}

test_zero_disables_pause() {
  local dir fb log rc
  dir="$TMP_ROOT/zero"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/sleep.log"
  run_send "$fb" "$log" FM_SEND_SETTLE=0; rc=$?
  expect_code 0 "$rc" "FM_SEND_SETTLE=0 send should succeed"
  # The disable path must not invoke sleep with 0 at all - the only sleeps left are
  # the submit core's own settle/enter waits, none of which is "0".
  if grep -qx '0' "$log"; then
    fail "FM_SEND_SETTLE=0 still paused (a sleep 0 was recorded)"$'\n'"--- sleeps ---"$'\n'"$(cat "$log")"
  fi
  pass "fm-send: FM_SEND_SETTLE=0 produces no settle pause"
}

test_pause_is_tunable() {
  local dir fb log rc last
  dir="$TMP_ROOT/tunable"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/sleep.log"
  run_send "$fb" "$log" FM_SEND_SETTLE=7; rc=$?
  expect_code 0 "$rc" "FM_SEND_SETTLE=7 send should succeed"
  last=$(tail -1 "$log")
  [ "$last" = 7 ] || fail "FM_SEND_SETTLE=7: expected a trailing 7s settle pause, got '$last'"$'\n'"--- sleeps ---"$'\n'"$(cat "$log")"
  pass "fm-send: the settle pause is tunable via FM_SEND_SETTLE"
}

test_key_path_never_pauses() {
  local dir fb log rc home
  dir="$TMP_ROOT/key"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/sleep.log"
  home="$dir/home"; mkdir -p "$home/state"
  : > "$log"
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SLEEP_LOG="$log" \
    "$SEND" "sess:win" --key Escape 2>/dev/null; rc=$?
  expect_code 0 "$rc" "--key send should succeed"
  [ ! -s "$log" ] || fail "--key path paused but must not"$'\n'"--- sleeps ---"$'\n'"$(cat "$log")"
  pass "fm-send: the --key path never pauses (settle scoped to text submit)"
}

test_claude_escape_records_interrupt_idle() {
  local dir fb log rc home gen out
  dir="$TMP_ROOT/claude-interrupt"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/sleep.log"
  home="$dir/home"; mkdir -p "$home/state"
  fm_write_meta "$home/state/task.meta" \
    "window=sess:win" "worktree=$home/wt" "project=$home/project" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "yolo=off"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$home/state" task)
  printf 'busy_gen=%s\n' "$gen" >> "$home/state/task.meta"
  : > "$log"

  env PATH="$fb:$PATH" FM_HOME="$home" FM_SLEEP_LOG="$log" \
    "$SEND" task --key Escape 2>/dev/null; rc=$?
  expect_code 0 "$rc" "Claude Escape send should succeed"
  out=$(fm_busy_classify tmux sess:win claude task "$home/state")
  [ "$out" = "idle fm-interrupt" ] \
    || fail "Claude Escape must classify idle/fm-interrupt, got '$out'"
  pass "fm-send: a successful Claude Escape records the interrupt lifecycle edge"
}

test_escape_uses_harness_after_relaunch() {
  local dir fb home rc keys out
  dir="$TMP_ROOT/escape-relaunch"; mkdir -p "$dir"
  fb=$(make_stubs "$dir")
  home="$dir/home"; mkdir -p "$home/state"
  keys="$dir/keys"
  fm_write_meta "$home/state/task.meta" "window=sess:win" "harness=muse" "kind=ship"
  cat > "$fb/mktemp" <<'SH'
#!/usr/bin/env bash
set -eu
case "${*: -1}" in
  "$FM_HOME/state/.control-task.lock.owner."*)
    (
      export PATH="$FM_TEST_ORIGINAL_PATH"
      . "$FM_ROOT_OVERRIDE/bin/fm-wake-lib.sh"
      lock="$FM_HOME/state/.control-task.lock"
      fm_lock_try_acquire "$lock"
      trap 'fm_lock_release "$lock"' EXIT
      gen=$("$FM_ROOT_OVERRIDE/bin/fm-busy-event.sh" arm "$FM_HOME/state" task)
      printf 'window=sess:win\nharness=claude\nkind=ship\nbusy_gen=%s\n' "$gen" > "$FM_HOME/state/task.meta"
    )
    ;;
esac
exec "$FM_TEST_ORIGINAL_MKTEMP" "$@"
SH
  chmod +x "$fb/mktemp"
  rc=0
  out=$(env PATH="$fb:$PATH" FM_TEST_ORIGINAL_PATH="$PATH" FM_TEST_ORIGINAL_MKTEMP="$(command -v mktemp)" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_KEYS="$keys" "$SEND" task --key Escape 2>&1) || rc=$?
  expect_code 0 "$rc" "Escape after the Muse-to-Claude handoff should succeed: $out"
  [ "$(cat "$keys")" = Escape ] || fail "only Escape should reach the replacement Claude composer"
  out=$(fm_busy_classify tmux sess:win claude task "$home/state")
  [ "$out" = "idle fm-interrupt" ] || fail "the replacement Claude generation should record the interrupt: $out"
  pass "fm-send: Escape applies only the follow-up for the replacement harness"
}

test_default_send_pauses_one_second
test_zero_disables_pause
test_pause_is_tunable
test_key_path_never_pauses
test_claude_escape_records_interrupt_idle
test_escape_uses_harness_after_relaunch
