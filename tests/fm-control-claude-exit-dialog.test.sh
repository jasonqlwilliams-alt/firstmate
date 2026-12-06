#!/usr/bin/env bash
# Claude's background-tasks exit confirmation must never receive a key.
# Lifecycle exit and the second-mate restart run against a compiled Claude
# stand-in on an isolated tmux server and against a stubbed styled Herdr
# transport; the steering doorbell runs against the same Herdr stub. Every
# write the stand-ins receive is logged, so a stray Enter or typed line fails
# the case. No vendor harness is launched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v cc >/dev/null || { echo 'skip: cc not found'; exit 0; }
command -v tmux >/dev/null || { echo 'skip: tmux not found'; exit 0; }
command -v jq >/dev/null || { echo 'skip: jq not found'; exit 0; }
command -v node >/dev/null || { echo 'skip: node not found'; exit 0; }
TMP_ROOT=$(fm_test_tmproot fm-claude-exit-dialog)
mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/home/state" "$TMP_ROOT/home/data" "$TMP_ROOT/home/config"
export FM_STATE_OVERRIDE="$TMP_ROOT/home/state"
printf 'claude default impossible\n' > "$TMP_ROOT/home/config/secondmate-harness"
fm_git_worktree "$TMP_ROOT/project" "$TMP_ROOT/worktree" fixture-task
printf 'exitdialog\n' > "$TMP_ROOT/worktree/.fm-secondmate-home"
mkdir -p "$TMP_ROOT/worktree/state"

# The real fm-send delivers the request, then the stand-in mate reads and
# acknowledges the inbox record. The replacement stub never launches an agent.
control_bin="$TMP_ROOT/control/bin"
mkdir -p "$control_bin"
for entry in "$ROOT/bin/"*; do
  case "${entry##*/}" in
    fm-spawn.sh) ;;
    *) ln -s "$entry" "$control_bin/${entry##*/}" ;;
  esac
done
cat > "$TMP_ROOT/ack-doorbell.sh" <<'SH'
#!/usr/bin/env bash
set -eu
root=$1 state=$2
. "$root/bin/fm-task-inbox-lib.sh"
inbox="$state/exitdialog.inbox"
request=$(fm_task_inbox_body "$inbox/001.msg")
[[ "$request" =~ corr=([0-9a-f]{16}) ]] || exit 1
corr=${BASH_REMATCH[1]}
mv "$inbox/001.msg" "$inbox/handled/001.msg"
"$root/bin/fm-status-append.sh" "$state/exitdialog.status" "done [corr=$corr]: Saved all open work."
SH
cat > "$control_bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
: > "$FM_CONTROL_RELAUNCH_PREPARE/ready"
while [ ! -f "$FM_CONTROL_RELAUNCH_PREPARE/continue" ]; do sleep 0.05; done
exit 1
SH
chmod +x "$TMP_ROOT/ack-doorbell.sh" "$control_bin/fm-spawn.sh"
ORIGINAL_PATH=$PATH
TMUX_BIN=$(command -v tmux)
SOCKET="fm-claude-exit-$$"
FIXTURE="$ROOT/tests/fixtures/claude-exit/background-tasks.screen"
LIVE_FIXTURE="$ROOT/tests/fixtures/claude-exit/claude-2.1.330.screen"
cleanup() {
  local rc=$?
  trap - EXIT
  "$TMUX_BIN" -f /dev/null -L "$SOCKET" kill-server 2>/dev/null || true
  rm -rf "$TMP_ROOT"
  fm_test_cleanup_exit "$rc" fm_test_cleanup
}
trap cleanup EXIT

if command -v perl >/dev/null 2>&1; then
  cat > "$TMP_ROOT/DelayForkChild.pm" <<'PL'
package DelayForkChild;
BEGIN {
  *CORE::GLOBAL::fork = sub () {
    my $pid = CORE::fork();
    select undef, undef, undef, 0.5 if defined($pid) && $pid == 0;
    return $pid;
  };
}
1;
PL
  rc=0
  out=$(PERL5LIB="$TMP_ROOT" PERL5OPT=-MDelayForkChild bash -c '
    . "$1"
    fm_timeout_mechanism() { printf "perl\n"; }
    fm_run_timed --kill 0.05 touch "$2"
  ' _ "$ROOT/bin/fm-timeout-lib.sh" "$TMP_ROOT/late-timeout-child") || rc=$?
  expect_code 124 "$rc" "Perl must report expiry while its child is starting: $out"
  assert_absent "$TMP_ROOT/late-timeout-child" 'the Perl timeout allowed its child to act after expiry'
  pass 'Perl timeout cancels the child even when it is delayed before exec'
fi

{
  head -n 1 "$FIXTURE"
  for ((task=1; task<=24; task++)); do printf '   · Bash(timer %s) · running\n' "$task"; done
  tail -n +2 "$FIXTURE"
} > "$TMP_ROOT/long.screen"
tail -n 24 "$TMP_ROOT/long.screen" > "$TMP_ROOT/clipped.screen"
tail -n 3 "$FIXTURE" > "$TMP_ROOT/choices.screen"
{
  printf 'Update now (runs npm install)\nSkip until next version\nesc skip\n\n'
  cat "$FIXTURE"
} > "$TMP_ROOT/picker-history.screen"

# The stand-in draws a bare Claude composer and echoes typed input. A submitted
# /exit exits (mode plain) or draws the fixture dialog with a per-mode
# mutation; mode initial-dialog starts on the dialog. On the dialog an Enter
# confirms the selected choice and exits, like the vendor dialog. Doorbell
# lines (they start with ':') are not logged, so the log holds lifecycle input.
cat > "$TMP_ROOT/stub.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
static const char *mode;
static void out(const char *s) { for (; *s; s++) { if (*s == '\n') fputs("\r\n", stdout); else putchar(*s); } }
static void composer(const char *typed) {
  printf("\033[2J\033[H");
  out("Claude stand-in transcript\n\n");
  out("────────────────────────\n");
  out("\xe2\x9d\xaf ");
  out(typed);
  out("\0337\n────────────────────────\0338");
  fflush(stdout);
}
static void dialog(const char *path) {
  FILE *f = fopen(path, "r"); char line[4096];
  if (!f) exit(2);
  printf("\033[2J\033[H");
  while (fgets(line, sizeof(line), f)) {
    if (!strcmp(mode, "changed-heading") && strstr(line, "will stop when you exit")) {
      out(" The following unrelated processes will stop when you exit\n"); continue;
    }
    if (!strcmp(mode, "no-list") && strstr(line, "Bash(")) continue;
    if (!strcmp(mode, "no-stay") && strstr(line, "3. Stay")) continue;
    if (!strcmp(mode, "selection-on-2")) {
      if (strstr(line, "1. Exit and stop tasks")) { out("   1. Exit and stop tasks\n"); continue; }
      if (strstr(line, "2. Move to background and exit")) { out(" \xe2\x9d\xaf 2. Move to background and exit\n"); continue; }
    }
    if (!strcmp(mode, "relabeled") && strstr(line, "2. Move to background and exit")) { out("   2. Keep tasks running and exit\n"); continue; }
    out(line);
    if (!strcmp(mode, "extra-choice") && strstr(line, "3. Stay")) out("   4. Unidentified action\n");
  }
  fclose(f);
  if (!strcmp(mode, "history")) out("\n\xe2\x9d\xaf ");
  if (!strcmp(mode, "history-plain")) out("\nPress Enter to continue\n");
  fflush(stdout);
}
int main(int argc, char **argv) {
  if (argc == 2 && !strcmp(argv[1], "--version")) { puts("claude fixture"); return 0; }
  if (argc != 8) return 2;
  const char *pid_path = argv[1], *keys_path = argv[2], *screen = argv[4];
  mode = argv[3];
  struct termios t;
  if (tcgetattr(0, &t) == 0) { t.c_lflag &= ~(ICANON | ECHO); t.c_iflag &= ~ICRNL; tcsetattr(0, TCSANOW, &t); }
  char buf[4096] = ""; size_t n = 0; int in_dialog = 0; char c;
  if (!strcmp(mode, "draft")) { strcpy(buf, "half-typed note"); n = strlen(buf); }
  if (!strcmp(mode, "initial-dialog")) { in_dialog = 1; dialog(screen); } else composer(buf);
  FILE *f = fopen(pid_path, "w"); if (!f) return 2;
  fprintf(f, "%d\n", getpid()); fclose(f);
  while (read(0, &c, 1) == 1) {
    if (in_dialog || (n == 0 && c != ':') || (n > 0 && buf[0] != ':')) {
      f = fopen(keys_path, "a"); if (!f) return 2; fputc(c, f); fclose(f);
    }
    if (in_dialog) {
      if (c == '\r') return 0;
      if (c == 27) { in_dialog = 0; n = 0; buf[0] = 0; composer(buf); }
      continue;
    }
    if (c == '\r') {
      if (!strcmp(buf, "/exit")) {
        if (!strcmp(mode, "plain")) return 0;
        in_dialog = 1; dialog(screen); continue;
      }
      if (!strncmp(buf, ": Firstmate instruction waiting: list ", sizeof(": Firstmate instruction waiting: list ") - 1)) {
        int status;
        pid_t child = fork();
        if (child == 0) {
          execl(argv[5], argv[5], argv[6], argv[7], (char *)NULL);
          _exit(127);
        }
        if (child < 0 || waitpid(child, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return 2;
      }
      n = 0; buf[0] = 0; composer(buf); continue;
    }
    if (n + 1 < sizeof(buf)) { buf[n++] = c; buf[n] = 0; }
    composer(buf);
  }
  return 0;
}
C
cc -o "$TMP_ROOT/bin/claude" "$TMP_ROOT/stub.c" || fail 'could not compile the Claude stand-in'
cat > "$TMP_ROOT/bin/tmux" <<EOF
#!/usr/bin/env bash
if [ "\${FM_DIALOG_DROP_ENTER:-0}" = 1 ] && [ "\$1" = send-keys ] && [ "\${*: -1}" = Enter ]; then
  exit 0
fi
exec "$TMUX_BIN" -f /dev/null -L "$SOCKET" "\$@"
EOF
chmod +x "$TMP_ROOT/bin/tmux"
stub_command() {  # <mode> [state-dir]
  local mode=$1 screen=$FIXTURE state=${2:-"$TMP_ROOT/home/state"}
  case "$mode" in
    picker-history) screen="$TMP_ROOT/picker-history.screen" ;;
    restart-live-open) mode='initial-dialog'; screen="$LIVE_FIXTURE" ;;
    restart|history-plain|extra-choice) screen="$LIVE_FIXTURE" ;;
    restart-initial|restart-clipped|initial-clipped|doorbell-clipped)
      mode='initial-dialog'
      screen="$TMP_ROOT/long.screen"
      ;;
    restart-narrow|initial-narrow|initial-busy|doorbell-narrow|doorbell-normal) mode='initial-dialog' ;;
    exit-clipped) screen="$TMP_ROOT/long.screen" ;;
  esac
  printf '%q %q %q %q %q %q %q %q; exec /bin/bash --noprofile --norc' \
    "$TMP_ROOT/bin/claude" "$TMP_ROOT/pid" "$TMP_ROOT/keys" "$mode" "$screen" \
    "$TMP_ROOT/ack-doorbell.sh" "$ROOT" "$state"
}
for session in fixture short narrow; do
  width=100
  height=40
  case "$session" in short) height=24 ;; narrow) width=44 ;; esac
  "$TMUX_BIN" -f /dev/null -L "$SOCKET" new-session -d -s "$session" -n sentinel -x "$width" -y "$height" \
    -c "$TMP_ROOT/worktree" /bin/bash --noprofile --norc -c \
    'printf "%s\n" SENTINEL-SCREEN; exec /bin/bash --noprofile --norc' || fail 'tmux fixture failed'
done
"$TMUX_BIN" -f /dev/null -L "$SOCKET" set-option -g automatic-rename off
"$TMUX_BIN" -f /dev/null -L "$SOCKET" set-option -g allow-rename off

run_fixture() {
  local command=$1
  shift
  PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$TMP_ROOT/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_CONTROL_POLL="${FM_CONTROL_POLL:-0.1}" FM_CONTROL_EXIT_WAIT="${FM_CONTROL_EXIT_WAIT:-2}" \
    FM_SECONDMATE_PERSIST_POLL=1 FM_SECONDMATE_PERSIST_WAIT=5 \
    "$control_bin/$command" "$@"
}

for mode in restart-live-open restart-initial restart-clipped restart-narrow initial-clipped initial-narrow exit-clipped exit-narrow \
    doorbell-normal doorbell-clipped doorbell-narrow restart-unsubmitted restart exit plain initial-dialog initial-busy picker-history \
    changed-heading no-list no-stay selection-on-2 relabeled extra-choice history history-plain draft; do
  session=fixture
  case "$mode" in *-clipped) session=short ;; *-narrow) session=narrow ;; esac
  target="$session:fm-exitdialog"
  state="$TMP_ROOT/home/state"
  if [ "$mode" = restart-unsubmitted ]; then
    state="$TMP_ROOT/unsubmitted-state"
    mkdir -p "$state"
  fi
  "$TMUX_BIN" -f /dev/null -L "$SOCKET" new-window -d -t "$session" -n fm-exitdialog \
    -c "$TMP_ROOT/worktree" /bin/bash --noprofile --norc -c "$(stub_command "$mode" "$state")" \
    || fail 'tmux fixture failed'
  i=0
  while [ ! -s "$TMP_ROOT/pid" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
  [ -s "$TMP_ROOT/pid" ] || fail 'stand-in never rendered its screen'
  pid=$(cat "$TMP_ROOT/pid")
  fm_write_meta "$state/exitdialog.meta" 'backend=tmux' "window=$target" \
    'endpoint_task_id=exitdialog' 'harness=claude' 'kind=secondmate' \
    "worktree=$TMP_ROOT/worktree" "project=$TMP_ROOT/project"
  if [ "$mode" = initial-busy ]; then
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" exitdialog) || fail 'could not arm a busy turn'
    printf 'busy_gen=%s\n' "$gen" >> "$state/exitdialog.meta"
  fi
  : > "$TMP_ROOT/keys"
  rc=0
  case "$mode" in
    restart-unsubmitted)
      out=$(FM_STATE_OVERRIDE="$state" FM_DIALOG_DROP_ENTER=1 run_fixture fm-secondmate-restart.sh exitdialog 2>&1) || rc=$? ;;
    restart*) out=$(run_fixture fm-secondmate-restart.sh exitdialog 2>&1) || rc=$? ;;
    doorbell-*)
      rec="$TMP_ROOT/001.msg"
      printf 'schema=fm-task-inbox.v1\n--\nreview the open records\n' > "$rec"
      out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" bash -c '. "$1"; fm_task_inbox_ring tmux "$2" "$3" fm-exitdialog "$4"' \
        _ "$ROOT/bin/fm-task-inbox-lib.sh" "$target" "$rec" "$state/exitdialog.meta" 2>&1) || rc=$?
      ;;
    *) out=$(run_fixture fm-control.sh exitdialog exit 2>&1) || rc=$? ;;
  esac
  printf '%s exit=%s: %s\n' "$mode" "$rc" "$out"
  keys=$(od -An -c "$TMP_ROOT/keys" | tr -s ' ' | sed 's/^ //')
  screen=$("$TMUX_BIN" -f /dev/null -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null || true)
  case "$mode" in
    restart-live-open|restart|history-plain|extra-choice)
      assert_contains "$screen" 'Enter to confirm · Esc to cancel' 'tmux did not render the captured footer'
      ;;
    *-clipped)
      assert_not_contains "$screen" 'The following will stop when you exit:' 'tmux did not clip the heading'
      assert_contains "$screen" 'Bash(timer 24)' 'tmux did not retain the bottom of the task list'
      ;;
    *-narrow)
      assert_contains "$screen" 'The following will stop when you exit:' 'the narrow pane lost the dialog heading'
      assert_contains "$screen" 'Bash(while true; do sleep 300;' 'the narrow pane lost the start of the task row'
      assert_contains "$screen" 'done) · running' 'the narrow pane lost the end of the task row'
      assert_not_contains "$screen" 'echo tick; done) · running' 'the task row did not wrap in the narrow pane'
      ;;
  esac
  case "$mode" in
    restart-unsubmitted)
      expect_code 3 "$rc" 'the unsubmitted save request must not restart the mate'
      assert_contains "$screen" ': Firstmate instruction waiting' 'the doorbell literal never reached the composer'
      assert_contains "$out" 'nudged: exitdialog:' 'the restart did not take its timeout fallback'
      assert_present "$state/exitdialog.inbox/001.msg" 'the undelivered save request must remain queued'
      assert_absent "$state/exitdialog.status" 'the stand-in replied without a submitted doorbell'
      [ -z "$keys" ] || fail "restart sent lifecycle input without a save reply: $keys"
      kill -TERM "$pid"
      ;;
    plain)
      [ "$rc" -eq 0 ] || fail "a plain exit failed: $out"
      [ "$keys" = '/ e x i t \r' ] || fail "a plain exit sent other keys: $keys"
      ! kill -0 "$pid" 2>/dev/null || fail 'stand-in survived a plain exit'
      ;;
    doorbell-*)
      expect_code 1 "$rc" "$mode should withhold the doorbell: $out"
      [ -z "$keys" ] || fail "$mode wrote into the dialog: $keys"
      assert_contains "$screen" '❯ 1. Exit and stop tasks' "$mode did not leave the dialog open"
      kill -0 "$pid" 2>/dev/null || fail 'the doorbell stopped the agent'
      kill -TERM "$pid"
      ;;
    draft)
      [ "$rc" -ne 0 ] || fail "exit reported success over an unsent draft: $out"
      assert_contains "$out" 'composer holds unsent text' 'the draft refusal did not name the unsent text'
      assert_contains "$out" 'fm-peek.sh exitdialog' 'the draft refusal did not name the operator step'
      assert_contains "$screen" 'half-typed note' 'the exit path changed the draft'
      [ -z "$keys" ] || fail "exit typed over an unsent draft: $keys"
      kill -0 "$pid" 2>/dev/null || fail 'the draft refusal stopped the agent'
      kill -TERM "$pid"
      ;;
    restart*|exit*|initial-*|picker-history|changed-heading|no-list)
      [ "$rc" -ne 0 ] || fail "$mode reported success with the dialog open"
      assert_contains "$out" 'background-tasks exit confirmation' "$mode did not name the open dialog"
      assert_contains "$screen" '❯ 1. Exit and stop tasks' "$mode did not leave the dialog open"
      expected='/ e x i t \r'
      case "$mode" in initial-*|restart-*) expected='' ;; esac
      [ "$keys" = "$expected" ] || fail "$mode expected '$expected', received '$keys'"
      kill -0 "$pid" 2>/dev/null || fail "$mode stopped the agent"
      if [[ "$mode" = initial-* ]]; then
        assert_contains "$out" 'exit-refused exitdialog interrupt=not-needed exit-command=not-sent' \
          'the open-dialog refusal claimed the exit command was sent'
      fi
      case "$mode" in
        restart-initial) assert_contains "$screen" 'Bash(timer 24)' 'tmux did not show the long dialog' ;;
        picker-history) assert_contains "$screen" 'esc skip' 'tmux did not retain the earlier picker text' ;;
        changed-heading) assert_contains "$screen" 'The following unrelated processes will stop when you exit' 'heading was not changed' ;;
        no-list) assert_not_contains "$screen" 'Bash(' 'task listing was not blinded' ;;
      esac
      if [[ "$mode" = restart* ]]; then
        expect_code 3 "$rc" 'the restart should report the mate unreached'
        assert_contains "$out" 'unreached: exitdialog:' 'the restart did not report the mate unreached'
      fi
      if [[ "$mode" = restart-* ]]; then
        assert_absent "$TMP_ROOT/home/state/exitdialog.inbox" 'the restart queued a steer into the already-open dialog'
      elif [ "$mode" = restart ]; then
        delivered="$TMP_ROOT/home/state/exitdialog.inbox/handled/001.msg"
        assert_present "$delivered" 'the stand-in mate did not handle the durable save request'
        assert_contains "$(sed '1,/^--$/d' "$delivered")" 'stop every background shell task you started' \
          'the save request did not ask the mate to stop its background tasks'
      fi
      kill -TERM "$pid"
      ;;
    *)
      # Prove each blinded element was really blinded on screen, so a near-miss
      # case cannot pass vacuously against the full dialog.
      case "$mode" in
        no-stay) assert_not_contains "$screen" '3. Stay' 'third choice was not blinded' ;;
        selection-on-2) assert_contains "$screen" '❯ 2. Move to background and exit' 'selection did not move' ;;
        relabeled) assert_not_contains "$screen" 'Move to background and exit' 'second choice was not relabeled' ;;
        extra-choice) assert_contains "$screen" '4. Unidentified action' 'extra choice was not drawn' ;;
        history) assert_contains "$screen" '3. Stay' 'history case lost the dialog' ;;
        history-plain) assert_contains "$screen" 'Press Enter to continue' 'later prompt was not drawn' ;;
      esac
      [ "$rc" -ne 0 ] || fail "$mode unexpectedly reported a stopped agent"
      assert_contains "$out" 'did not stop within' "$mode was recognized as the exact dialog"
      [ "$keys" = '/ e x i t \r' ] || fail "$mode received keys after the exit command: $keys"
      kill -0 "$pid" 2>/dev/null || fail "$mode stand-in was stopped"
      kill -TERM "$pid"
      ;;
  esac
  "$TMUX_BIN" -f /dev/null -L "$SOCKET" has-session -t "$session" || fail 'exit removed the terminal session'
  "$TMUX_BIN" -f /dev/null -L "$SOCKET" kill-window -t "$target"
  rm -f "$TMP_ROOT/pid" "$TMP_ROOT/keys" "$state/exitdialog.meta" "$state/exitdialog.busy-state" "$state/exitdialog.busy-gen"
done
pass 'tmux exit and restart leave the exact dialog untouched and report it; near misses stay unrecognized'

neighbor=fixture:fm-exitdialog-west
"$TMUX_BIN" -f /dev/null -L "$SOCKET" new-window -d -t fixture -n fm-exitdialog-west \
  -c "$TMP_ROOT/worktree" /bin/bash --noprofile --norc -c "$(stub_command initial-dialog)" \
  || fail 'tmux neighbor fixture failed'
i=0
while [ ! -s "$TMP_ROOT/pid" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
[ -s "$TMP_ROOT/pid" ] || fail 'neighbor stand-in never rendered its screen'
: > "$TMP_ROOT/keys"
mkdir -p "$TMP_ROOT/missing-state"
fm_write_meta "$TMP_ROOT/missing-state/exitdialog.meta" 'backend=tmux' 'window=fixture:fm-exitdialog' \
  'endpoint_task_id=exitdialog' 'harness=claude' 'kind=secondmate' \
  "worktree=$TMP_ROOT/worktree" "project=$TMP_ROOT/project"
rc=0
out=$(FM_STATE_OVERRIDE="$TMP_ROOT/missing-state" run_fixture fm-secondmate-restart.sh exitdialog 2>&1) || rc=$?
expect_code 3 "$rc" "the missing endpoint should not restart: $out"
assert_not_contains "$out" 'background-tasks exit confirmation' 'restart reported the dialog from the neighboring window'
[ ! -s "$TMP_ROOT/keys" ] || fail 'restart sent input to the neighboring window'

while read -r target expected; do
  verdict=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" bash -c \
    '. "$1"; fm_backend_guarded_composer_state tmux "$2" "" "" claude' \
    _ "$ROOT/bin/fm-backend.sh" "$target")
  [ "$verdict" = "$expected" ] || fail "$target should read $expected, got $verdict"
done <<'EOF'
fixture:fm-exitdialog-west exit-confirm
fixture:fm-exitdialog unknown
fix:fm-exitdialog-west unknown
fixture:fm-exitdialog-west.0 unknown
EOF
neighbor_window=$("$TMUX_BIN" -f /dev/null -L "$SOCKET" display-message -p -t "$neighbor" '#{window_id}')
[ -n "$neighbor_window" ] || fail 'could not identify the Claude dialog window'
"$TMUX_BIN" -f /dev/null -L "$SOCKET" rename-window -t "$neighbor" sentinel.0 || fail 'could not name the dotted window'
sentinel_window=$("$TMUX_BIN" -f /dev/null -L "$SOCKET" display-message -p -t 'fixture:=sentinel' '#{window_id}')
[ -n "$sentinel_window" ] && [ "$sentinel_window" != "$neighbor_window" ] \
  || fail 'could not identify a distinct undotted sentinel window'
"$TMUX_BIN" -f /dev/null -L "$SOCKET" capture-pane -p -t "$neighbor_window" | grep -Fq '1. Exit and stop tasks' \
  || fail 'the dotted window does not display the Claude exit dialog'
"$TMUX_BIN" -f /dev/null -L "$SOCKET" capture-pane -p -t "$sentinel_window" | grep -Fq SENTINEL-SCREEN \
  || fail 'the undotted window does not display the sentinel screen'
"$TMUX_BIN" -f /dev/null -L "$SOCKET" capture-pane -p -t fixture:sentinel.0 | grep -Fq SENTINEL-SCREEN \
  || fail 'precondition: native tmux capture must select the undotted sentinel'
verdict=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" bash -c \
  '. "$1"; fm_backend_guarded_composer_state tmux "$2" "" "" claude' \
  _ "$ROOT/bin/fm-backend.sh" fixture:sentinel.0)
[ "$verdict" = exit-confirm ] || fail "a dotted window name should resolve literally, got $verdict"
"$TMUX_BIN" -f /dev/null -L "$SOCKET" link-window -d -s "$neighbor_window" -t fixture:99 \
  || fail 'could not link the Claude dialog window to a second index'
verdict=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" bash -c \
  '. "$1"; fm_backend_guarded_composer_state tmux "$2" "" "" claude' \
  _ "$ROOT/bin/fm-backend.sh" fixture:sentinel.0)
[ "$verdict" = exit-confirm ] || fail "two links to one Claude dialog should still read exit-confirm, got $verdict"
kill -TERM "$(cat "$TMP_ROOT/pid")"
rm -f "$TMP_ROOT/pid" "$TMP_ROOT/keys"
pass 'Claude dialog reads use the exact tmux session and window'

# A styled Herdr transport, where the selected `❯ 1.` row is bold like typed
# composer text. Every send is logged before the stub decides its effect.
cat > "$TMP_ROOT/bin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
if [ "$FM_DIALOG_MODE" = submit-relaunching ] && [ ! -e "$FM_DIALOG_CASE/trigger" ]; then
  # The simulated relaunch finishes once the pane is first touched.
  : > "$FM_DIALOG_CASE/trigger"
  i=0
  while [ ! -e "$FM_DIALOG_CASE/released" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
fi
phase=$(cat "$FM_DIALOG_CASE/phase")
composer() {
  if [ "$FM_DIALOG_MODE" = submit-crlf ]; then
    printf '────────────────────────\r\n❯ %s\r\n────────────────────────\n' "${1:-}"
    return
  fi
  printf '────────────────────────\n❯ %s\n────────────────────────\n' "${1:-}"
}
case "$1 $2" in
  'status --json')
    printf '%s\n' '{"client":{"protocol":20,"version":"fixture"},"server":{"running":true,"protocol":20,"version":"fixture"}}'
    ;;
  'pane get')
    jq -cn --arg cwd "$FM_DIALOG_HOME" '{result:{pane:{pane_id:"p1",terminal_id:"term-claude",cwd:$cwd}}}'
    ;;
  'agent get')
    case "$phase:$FM_DIALOG_MODE" in
      dialog:dialog-slow-liveness) : > "$FM_DIALOG_CASE/liveness"; sleep 6 ;;
      composer:remote-send-slow-liveness) : > "$FM_DIALOG_CASE/liveness"; sleep 8 ;;
      composer:local-doorbell-slow-liveness)
        : > "$FM_DIALOG_CASE/read-started"; sleep 9; : > "$FM_DIALOG_CASE/read-completed" ;;
      stopped:slow-liveness-stop|retry:slow-liveness-retry) sleep 1.1 ;;
      submit-typed:submit-status-timeout*) sleep 8 ;;
      submit-stalled:submit-post-enter-stall) : > "$FM_DIALOG_CASE/read-started"; sleep 30 ;;
    esac
    case "$phase" in
      submit-working) printf '%s\n' '{"result":{"agent":{"agent_status":"working"}}}' ;;
      stopped)
        if [ "$FM_DIALOG_MODE" = single-stop ]; then
          printf 'stop-unreadable\n' > "$FM_DIALOG_CASE/phase"
        fi
        printf '%s\n' '{"error":{"code":"agent_not_found"}}'
        ;;
      stop-unreadable) exit 1 ;;
      *) printf '%s\n' '{"result":{"agent":{"agent_status":"idle"}}}' ;;
    esac
    ;;
  'pane process-info')
    case "$phase:$FM_DIALOG_MODE" in
      stopped:*) printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"p1","shell_pid":12345,"foreground_processes":[]}}}' ;;
      dialog:dialog-unreadable) exit 1 ;;
      *) printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"p1","shell_pid":12345,"foreground_processes":[{"pid":23456,"name":"claude","argv":["claude"],"cmdline":"claude"}]}}}' ;;
    esac
    ;;
  'pane read')
    if [ "$FM_DIALOG_MODE" = peek ]; then printf '%s\n' "$*" >> "$FM_DIALOG_CASE/reads"; fi
    case "$FM_DIALOG_MODE" in doorbell-slow|interrupt-slow) sleep 5.5 ;; esac
    case "$phase:$FM_DIALOG_MODE" in
      composer:remote-send-slow-before|doorbell-typed:remote-send-slow-after)
        : > "$FM_DIALOG_CASE/read-started"; sleep 8 ;;
      composer:local-doorbell-slow-before|doorbell-typed:local-doorbell-slow-after)
        : > "$FM_DIALOG_CASE/read-started"; sleep 9; : > "$FM_DIALOG_CASE/read-completed" ;;
    esac
    if [ "$phase:$FM_DIALOG_MODE" = submit-stalled:submit-post-enter-stall ]; then
      : > "$FM_DIALOG_CASE/read-started"
      sleep 30
    fi
    if [ "$phase:$FM_DIALOG_MODE" = doorbell-typed:doorbell-stalled ]; then
      : > "$FM_DIALOG_CASE/read-started"
      sleep 9
      : > "$FM_DIALOG_CASE/read-completed"
    fi
    if [ "$phase:$FM_DIALOG_MODE" = typed:guard-stalled ]; then
      : > "$FM_DIALOG_CASE/read-started"
      sleep 6
      : > "$FM_DIALOG_CASE/read-completed"
    fi
    if [ "$phase" = late-dialog ]; then
      # The first reader stalls across the redraw. A fresh viewport read
      # must still run after that reader times out and see the dialog.
      printf 'dialog\n' > "$FM_DIALOG_CASE/phase"
      sleep 9
      : > "$FM_DIALOG_CASE/read-completed"
      composer
      exit 0
    fi
    styled=0
    case " $* " in *' --format ansi '*) styled=1 ;; esac
    case "$phase" in
      dialog)
        [ "$FM_DIALOG_MODE:$styled" != doorbell-after-long-plain:1 ] || exit 1
        while IFS= read -r line; do
          case "$styled:$line" in
            1:*❯*) printf '\033[1m%s\033[0m\n' "$line" ;;
            *) printf '%s\n' "$line" ;;
          esac
        done < <(
          case " $* " in
            *' --source visible '*) cat "$FM_DIALOG_FIXTURE" ;;
            *) tail -n 3 "$FM_DIALOG_FIXTURE"; composer ;;
          esac
        )
        ;;
      typed|retry) composer /exit ;;
      captain-draft)
        : > "$FM_DIALOG_CASE/draft-read"
        composer 'existing captain draft' ;;
      doorbell-typed|submit-typed|submit-retry|submit-retry-once) composer "$(head -n 1 "$FM_DIALOG_CASE/input")" ;;
      submit-working) printf 'Redrawing viewport\n' ;;
      slow-stop)
        printf 'read\n' >> "$FM_DIALOG_CASE/reads"
        sleep 0.7
        node -p 'Date.now()' >> "$FM_DIALOG_CASE/read-times"
        composer
        ;;
      stalled-stop)
        printf 'read\n' >> "$FM_DIALOG_CASE/reads"
        printf 'stopped\n' > "$FM_DIALOG_CASE/phase"
        sleep 6
        : > "$FM_DIALOG_CASE/read-completed"
        cat "$FM_DIALOG_FIXTURE"
        ;;
      picker) printf 'Update now (runs npm install)\nSkip until next version\nesc skip\n' ;;
      unreadable) exit 1 ;;
      stopped) printf '$ \n' ;;
      *) composer ;;
    esac
    ;;
  'pane send-text')
    printf '%s\n' "$4" >> "$FM_DIALOG_CASE/input"
    case "$FM_DIALOG_MODE:$4" in
      submit-*:*) printf 'submit-typed\n' > "$FM_DIALOG_CASE/phase" ;;
      doorbell-after*:*|dialog-after-typing:/exit) printf 'dialog\n' > "$FM_DIALOG_CASE/phase" ;;
      doorbell-slow:*|doorbell-stalled:*|remote-send-slow-after:*|local-doorbell-slow-after:*|doorbell-relaunch-*:*)
        printf 'doorbell-typed\n' > "$FM_DIALOG_CASE/phase" ;;
      *:/exit) printf 'typed\n' > "$FM_DIALOG_CASE/phase" ;;
    esac
    ;;
  'pane send-keys')
    printf '%s\n' "$4" >> "$FM_DIALOG_CASE/input"
    [ "$4" = enter ] || exit 0
    case "$phase:$FM_DIALOG_MODE" in
      submit-typed:submit-native|submit-typed:submit-crlf|submit-typed:submit-skill-relaunch) printf 'submit-working\n' ;;
      submit-typed:submit-retry-success) printf 'submit-retry\n' ;;
      submit-typed:submit-post-enter-stall) printf 'submit-stalled\n' ;;
      submit-retry:submit-retry-success) printf 'submit-retry-once\n'; exit 1 ;;
      submit-retry-once:submit-retry-success) printf 'submit-working\n' ;;
      submit-typed:submit-first-failed) printf '%s\n' "$phase"; exit 1 ;;
      typed:retry|typed:slow-liveness-retry) printf 'retry\n' ;;
      typed:retry-stalled) printf 'retry\n' ;;
      retry:retry-stalled) sleep 6; : > "$FM_DIALOG_CASE/retry-completed"; printf 'stopped\n' ;;
      typed:retry-failure) printf 'retry\n'; exit 1 ;;
      typed:enter-failure) printf 'typed\n'; exit 1 ;;
      typed:dialog-after-failed-enter) printf 'dialog\n'; exit 1 ;;
      typed:single-stop|typed:slow-liveness-stop) printf 'stopped\n' ;;
      typed:slow-stop)
        node -p 'Date.now()' > "$FM_DIALOG_CASE/submitted-at"
        printf '%s\n' "$FM_DIALOG_MODE"
        ;;
      typed:late-dialog) printf 'late-dialog\n' ;;
      typed:stalled-stop) printf 'stalled-stop\n' ;;
      typed:*) printf 'dialog\n' ;;
      composer:*) printf 'composer\n' ;;
      *) printf 'stopped\n' ;;
    esac > "$FM_DIALOG_CASE/phase"
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$TMP_ROOT/bin/herdr"
meta="$TMP_ROOT/home/state/exitdialog.meta"
fm_write_meta "$meta" 'backend=herdr' 'window=fixture:p1' 'endpoint_task_id=exitdialog' \
  'harness=claude' 'kind=secondmate' "worktree=$TMP_ROOT/worktree" "project=$TMP_ROOT/project" \
  'herdr_session=fixture' 'herdr_workspace_id=w1' 'herdr_tab_id=t1' 'herdr_pane_id=p1' 'herdr_terminal_id=term-claude'
export FM_DIALOG_HOME="$TMP_ROOT/worktree"
for mode in dialog long-dialog picker-history dialog-unreadable dialog-slow-liveness dialog-after-typing dialog-after-failed-enter late-dialog guard-stalled \
    retry retry-failure slow-liveness-retry retry-stalled enter-failure single-stop slow-liveness-stop slow-stop stalled-stop doorbell-before doorbell-before-picker \
    doorbell-after doorbell-after-long doorbell-after-long-plain doorbell-after-clipped doorbell-slow doorbell-stalled interrupt-slow; do
  export FM_DIALOG_MODE="$mode" FM_DIALOG_CASE="$TMP_ROOT/herdr-$mode"
  case "$mode" in
    long-dialog|doorbell-after-long*) export FM_DIALOG_FIXTURE="$TMP_ROOT/long.screen" ;;
    doorbell-before|doorbell-after) export FM_DIALOG_FIXTURE="$LIVE_FIXTURE" ;;
    doorbell-after-clipped) export FM_DIALOG_FIXTURE="$TMP_ROOT/clipped.screen" ;;
    picker-history|doorbell-before-picker) export FM_DIALOG_FIXTURE="$TMP_ROOT/picker-history.screen" ;;
    *) export FM_DIALOG_FIXTURE="$FIXTURE" ;;
  esac
  mkdir "$FM_DIALOG_CASE"
  printf 'composer\n' > "$FM_DIALOG_CASE/phase"
  : > "$FM_DIALOG_CASE/input"
  rc=0
  case "$mode" in
    interrupt-slow)
      out=$(run_fixture fm-control.sh exitdialog interrupt 2>&1) || rc=$?
      expect_code 0 "$rc" "the slow empty composer should allow the recovery interrupt: $out"
      assert_contains "$out" 'interrupt-delivered exitdialog harness=claude backend=herdr verified=agent-alive' \
        'the recovery interrupt did not verify that Claude stayed alive'
      assert_equals escape "$(cat "$FM_DIALOG_CASE/input")" 'the recovery interrupt should send exactly one Escape'
      continue
      ;;
    doorbell-*)
      case "$mode" in doorbell-before*) printf 'dialog\n' > "$FM_DIALOG_CASE/phase" ;; esac
      rec="$FM_DIALOG_CASE/001.msg"
      printf 'schema=fm-task-inbox.v1\n--\nreview the open records\n' > "$rec"
      PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_BACKEND_HERDR_ENDPOINT_META="$meta" \
        bash -c '. "$1"; fm_task_inbox_ring herdr fixture:p1 "$2" fm-exitdialog "$3"' \
        _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec" "$meta" || rc=$?
      if [ "$mode" = doorbell-slow ]; then
        expect_code 0 "$rc" 'slow composer reads should allow normal doorbell delivery'
        assert_contains "$(cat "$FM_DIALOG_CASE/input")" 'Firstmate instruction waiting' 'the composer did not receive the doorbell text'
        [ "$(tail -n 1 "$FM_DIALOG_CASE/input")" = enter ] || fail 'the slow composer did not receive Enter'
      elif [[ "$mode" = doorbell-before* ]]; then
        expect_code 1 "$rc" 'the dialog should prevent typing the doorbell'
        [ ! -s "$FM_DIALOG_CASE/input" ] || fail "the doorbell wrote into the dialog: $(cat "$FM_DIALOG_CASE/input")"
      else
        expect_code 5 "$rc" 'the unreadable or unsafe screen should prevent submitting the doorbell'
        assert_contains "$(cat "$FM_DIALOG_CASE/input")" 'Firstmate instruction waiting' 'the composer did not receive the doorbell text'
        [ "$(wc -l < "$FM_DIALOG_CASE/input")" -eq 1 ] || fail "the doorbell sent another key after typing: $(cat "$FM_DIALOG_CASE/input")"
        if [ "$mode" = doorbell-stalled ]; then
          assert_present "$FM_DIALOG_CASE/read-started" 'the test did not reach the stalled viewport read'
          assert_absent "$FM_DIALOG_CASE/read-completed" 'the stalled viewport read held the lifecycle lock past its deadline'
          assert_absent "${meta%/*}/.control-exitdialog.lock" 'the timed-out doorbell did not release the lifecycle lock'
        fi
      fi
      continue
      ;;
  esac
  # Leave room for the fixture's helper processes on a loaded test host.
  exit_wait=8
  timeout_override=${FM_TIMEOUT_MECHANISM_OVERRIDE:-}
  case "$mode" in
    retry-stalled|slow-stop) exit_wait=4 ;;
    stalled-stop) exit_wait=4; timeout_override=bash ;;
  esac
  out=$(FM_TIMEOUT_MECHANISM_OVERRIDE="$timeout_override" FM_CONTROL_POLL=0.1 FM_CONTROL_EXIT_WAIT="$exit_wait" FM_CONTROL_EXIT_RETRIES=3 \
    run_fixture fm-control.sh exitdialog exit 2>&1) || rc=$?
  printf 'herdr %s exit=%s: %s\n' "$mode" "$rc" "$out"
  input=$(cat "$FM_DIALOG_CASE/input")
  case "$mode" in
    dialog|long-dialog|picker-history|dialog-unreadable|dialog-slow-liveness|late-dialog)
      [ "$rc" -ne 0 ] || fail 'the styled Herdr dialog reported a stopped agent'
      assert_contains "$out" 'background-tasks exit confirmation' 'the styled Herdr dialog was not recognized'
      assert_contains "$out" 'exit-delivered exitdialog' 'the dialog refusal lost the confirmed Enter'
      [ "$input" = $'/exit\nenter' ] || fail "the styled Herdr dialog received another key: $input"
      [ "$(cat "$FM_DIALOG_CASE/phase")" = dialog ] || fail 'the dialog did not stay open'
      if [ "$mode" = dialog-slow-liveness ]; then
        [ -f "$FM_DIALOG_CASE/liveness" ] || fail 'the slow liveness probe was never attempted'
      fi
      if [ "$mode" = late-dialog ]; then
        assert_absent "$FM_DIALOG_CASE/read-completed" 'the stale viewport read was not cancelled before observing the late dialog'
      fi
      if [ "$mode" = dialog-unreadable ] || [ "$mode" = dialog-slow-liveness ]; then
        assert_contains "$out" 'agent-state=unreadable' 'the dialog refusal lost the observed liveness'
      fi
      ;;
    dialog-after-typing|dialog-after-failed-enter)
      expect_code 1 "$rc" 'the exit should refuse the dialog after typing'
      assert_contains "$out" 'background-tasks exit confirmation' 'the dialog was not recognized after typing'
      assert_contains "$out" 'exit-typed exitdialog interrupt=not-needed exit-command=typed' \
        'the dialog refusal claimed an Enter was delivered'
      expected=/exit
      [ "$mode" != dialog-after-failed-enter ] || expected=$'/exit\nenter'
      [ "$input" = "$expected" ] || fail "the dialog received another key: $input"
      ;;
    guard-stalled)
      expect_code 1 "$rc" 'a stalled guard must refuse the first Enter'
      assert_contains "$out" 'the Claude viewport read timed out' 'the guard did not report its timeout'
      assert_present "$FM_DIALOG_CASE/read-started" 'the guard did not attempt the viewport read'
      assert_absent "$FM_DIALOG_CASE/read-completed" 'the guard allowed the stalled read to finish'
      [ "$input" = /exit ] || fail "a stalled guard sent unexpected input: $input"
      ;;
    retry|retry-failure|slow-liveness-retry)
      expect_code 0 "$rc" 'Herdr should retry a swallowed Enter while the composer still holds /exit'
      [ "$input" = $'/exit\nenter\nenter' ] || fail "the proven pending command should be submitted once more: $input"
      ;;
    retry-stalled)
      expect_code 1 "$rc" 'a stalled retry must return an unconfirmed exit'
      assert_contains "$out" "the agent did not stop within ${exit_wait}s" 'the stalled retry exceeded the exit budget'
      [ "$input" = $'/exit\nenter\nenter' ] || fail "a stalled retry sent unexpected input: $input"
      assert_absent "$FM_DIALOG_CASE/retry-completed" 'the retry finished beyond the exit budget'
      ;;
    enter-failure)
      expect_code 1 "$rc" 'the exit should fail after all Enter attempts fail'
      assert_contains "$out" 'exit-typed exitdialog interrupt=not-needed exit-command=typed agent-state=alive exit=unconfirmed' \
        'the timeout claimed an Enter was delivered'
      [ "$input" = $'/exit\nenter\nenter\nenter' ] || fail "the failed submits used the wrong attempt budget: $input"
      ;;
    single-stop)
      expect_code 0 "$rc" 'one verified stop should complete exit'
      [ "$(cat "$FM_DIALOG_CASE/phase")" = stop-unreadable ] || fail 'the one stop sample was not consumed'
      [ "$input" = $'/exit\nenter' ] || fail "the ordinary stop sent unexpected input: $input"
      ;;
    slow-liveness-stop)
      expect_code 0 "$rc" 'a slow positive liveness result should confirm the stop'
      [ "$input" = $'/exit\nenter' ] || fail "a slow stop sent unexpected input: $input"
      ;;
    slow-stop)
      expect_code 1 "$rc" 'the still-running agent should exhaust the stop budget'
      assert_contains "$out" "the agent did not stop within ${exit_wait}s" 'the stop budget did not expire'
      [ -s "$FM_DIALOG_CASE/reads" ] || fail 'no slow viewport read was attempted'
      submitted_at=$(cat "$FM_DIALOG_CASE/submitted-at")
      finished_at=$(node -p 'Date.now()')
      [ "$(( finished_at - submitted_at ))" -lt "$(( exit_wait * 1000 + 500 ))" ] \
        || fail 'the exit waited beyond the viewport deadline'
      if [ -s "$FM_DIALOG_CASE/read-times" ]; then
        last_read=$(tail -n 1 "$FM_DIALOG_CASE/read-times")
        [ "$(( last_read - submitted_at ))" -lt "$(( exit_wait * 1000 ))" ] \
          || fail 'a viewport read completed after the exit budget'
      fi
      [ "$input" = $'/exit\nenter' ] || fail "a slow read triggered unexpected input: $input"
      ;;
    stalled-stop)
      expect_code 0 "$rc" 'a stalled viewport read should not hide a verified stop'
      [ -s "$FM_DIALOG_CASE/reads" ] || fail 'the stalled viewport read was never attempted'
      assert_absent "$FM_DIALOG_CASE/read-completed" 'the stalled read finished beyond the exit budget'
      [ "$input" = $'/exit\nenter' ] || fail "a stalled read triggered unexpected input: $input"
      ;;
  esac
done
pass 'styled Herdr exit retries only a proven pending command, and exit and doorbell send no key to the dialog'

for mode in submit-native submit-crlf submit-retry-success submit-first-failed submit-status-timeout submit-status-timeout-opencode submit-post-enter-stall submit-trailing-space submit-relaunching; do
  export FM_DIALOG_MODE="$mode" FM_DIALOG_CASE="$TMP_ROOT/herdr-$mode"
  mkdir -p "$FM_DIALOG_CASE/state"
  cp "$meta" "$FM_DIALOG_CASE/state/exitdialog.meta"
  if [ "$mode" = submit-status-timeout-opencode ] || [ "$mode" = submit-post-enter-stall ]; then
    sed -i.bak 's/^harness=claude$/harness=opencode/' "$FM_DIALOG_CASE/state/exitdialog.meta"
  fi
  printf 'composer\n' > "$FM_DIALOG_CASE/phase"
  message=/help
  [ "$mode" != submit-trailing-space ] || message='/rename Release '
  holder=
  if [ "$mode" = submit-relaunching ]; then
    sed -i.bak 's/^harness=claude$/harness=codex/' "$FM_DIALOG_CASE/state/exitdialog.meta"
    bash -c '. "$1/bin/fm-wake-lib.sh"; lock="$2/state/.control-exitdialog.lock"
      fm_lock_try_acquire "$lock" || exit 1; : > "$2/held"
      i=0; while [ ! -e "$2/trigger" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
      sed -i.bak "s/^harness=codex\$/harness=claude/" "$2/state/exitdialog.meta"
      fm_lock_release "$lock"; : > "$2/released"' _ "$ROOT" "$FM_DIALOG_CASE" &
    holder=$!
    i=0
    while [ ! -e "$FM_DIALOG_CASE/held" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    assert_present "$FM_DIALOG_CASE/held" 'the simulated relaunch never took the lifecycle lock'
  fi
  rc=0
  started=$SECONDS
  out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$TMP_ROOT/home" FM_STATE_OVERRIDE="$FM_DIALOG_CASE/state" \
    FM_ROOT_OVERRIDE="$ROOT" FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0 \
    "$ROOT/bin/fm-send.sh" exitdialog "$message" 2>&1) || rc=$?
  elapsed=$((SECONDS - started))
  input=$(cat "$FM_DIALOG_CASE/input" 2>/dev/null || true)
  if [ -n "$holder" ]; then
    : > "$FM_DIALOG_CASE/trigger"
    wait "$holder" || fail 'the simulated relaunch failed'
    assert_contains "$(cat "$FM_DIALOG_CASE/state/exitdialog.meta")" 'harness=claude' 'the simulated relaunch did not switch the record'
    expect_code 1 "$rc" "a send that resolved the replaced harness should be refused: $out"
    assert_contains "$out" 'lifecycle lock is unavailable' 'the send during a relaunch did not report lock contention'
    [ -z "$input" ] || fail "the send during a relaunch wrote into the pane: $input"
    continue
  fi
  if [ "$mode" = submit-trailing-space ]; then
    expect_code 1 "$rc" "a Claude message ending in a space should be refused: $out"
    assert_contains "$out" 'text not typed' 'a trailing-space message was not refused before typing'
    [ -z "$input" ] || fail "a trailing-space message reached the composer: $input"
    continue
  fi
  corr=$(printf '%s\n' "$input" | sed -nE '1s/.*corr=([a-f0-9]{16}).*/\1/p')
  [ -n "$corr" ] || fail "$mode did not type the correlated request: $out"
  reply="$FM_DIALOG_CASE/state/pending-replies/$corr"
  case "$mode" in
    submit-native|submit-crlf)
      expect_code 0 "$rc" "native Herdr working state should confirm a turn during redraw: $out"
      [ "$(grep -c '^enter$' "$FM_DIALOG_CASE/input")" -eq 1 ] || fail 'a confirmed submit should send one Enter'
      grep -q '^delivered_epoch=[0-9]' "$reply" || fail 'the native acknowledgment did not commit reply delivery'
      ;;
    submit-retry-success)
      expect_code 0 "$rc" "a later Enter should land after a swallowed Enter and a failed retry: $out"
      [ "$(wc -l < "$FM_DIALOG_CASE/input")" -eq 4 ] && \
        [ "$(grep -c '^enter$' "$FM_DIALOG_CASE/input")" -eq 3 ] || fail 'the submit did not type once and retry Enter twice'
      grep -q '^delivered_epoch=[0-9]' "$reply" || fail 'the successful retry did not commit reply delivery'
      ;;
    submit-first-failed)
      expect_code 1 "$rc" "a failed first Enter should report delivery failure: $out"
      assert_absent "$reply" 'a failed first Enter retained a known-undelivered reply expectation'
      ;;
    submit-post-enter-stall)
      # Every post-Enter verification read stalls. Each runs under its
      # deadline, so the send ends unconfirmed and frees the lifecycle lock.
      expect_code 3 "$rc" "a stalled post-Enter read should end as unconfirmed delivery: $out"
      assert_present "$FM_DIALOG_CASE/read-started" 'the post-Enter verification read never stalled'
      [ "$elapsed" -lt 25 ] || fail "a stalled post-Enter read held the send for ${elapsed}s"
      [ "$(grep -c '^enter$' "$FM_DIALOG_CASE/input")" -eq 1 ] || fail 'a stalled read caused another Enter'
      bash -c '. "$1/bin/fm-wake-lib.sh"; lock="$2/state/.control-exitdialog.lock"
        fm_lock_try_acquire "$lock" && fm_lock_release "$lock"' _ "$ROOT" "$FM_DIALOG_CASE" \
        || fail 'the lifecycle lock stayed held after a stalled post-Enter read'
      ;;
    submit-status-timeout*)
      expect_code 1 "$rc" "a timed-out pre-Enter status read should fail the send: $out"
      assert_contains "$out" 'Enter was withheld' 'a timed-out pre-Enter status read did not report the typed draft'
      ! grep -q '^enter$' "$FM_DIALOG_CASE/input" || fail 'a timed-out pre-Enter status read still sent Enter'
      assert_absent "$reply" 'a withheld Enter retained a known-undelivered reply expectation'
      ;;
  esac
done
pass 'Herdr native sends acknowledge working during redraw and retain reply tracking only after a delivered Enter'

export FM_DIALOG_MODE=submit-status-timeout-opencode FM_DIALOG_CASE="$TMP_ROOT/herdr-exit-status-timeout"
mkdir -p "$FM_DIALOG_CASE/state"
sed 's/^harness=claude$/harness=opencode/' "$meta" > "$FM_DIALOG_CASE/state/exitdialog.meta"
printf 'composer\n' > "$FM_DIALOG_CASE/phase"
rc=0
out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$TMP_ROOT/home" FM_STATE_OVERRIDE="$FM_DIALOG_CASE/state" \
  FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-control.sh" exitdialog exit 2>&1) || rc=$?
expect_code 1 "$rc" "a timed-out pre-Enter status read should fail the exit: $out"
assert_contains "$out" 'exit-command=typed' 'the exit did not report its draft'
assert_contains "$out" 'Enter was withheld' 'the exit did not report its withheld Enter'
assert_equals /exit "$(cat "$FM_DIALOG_CASE/input")" 'the exit sent input beyond its unsubmitted command'
pass 'Herdr exit reports a withheld Enter after a non-Claude status timeout'

cat > "$TMP_ROOT/bin/mktemp" <<'SH'
#!/usr/bin/env bash
case "${FM_DIALOG_MODE:-}:${*: -1}" in
  submit-*-relaunch:*/.control-exitdialog.lock.owner.*|doorbell-relaunch-*:*/.control-exitdialog.lock.owner.*)
    case "$FM_DIALOG_MODE" in
      doorbell-relaunch-*) [ -s "$FM_DIALOG_CASE/state/exitdialog.inbox/001.msg" ] || exit 1 ;;
    esac
    : > "$FM_DIALOG_CASE/trigger"
    for ((i=0; i<100; i++)); do
      [ ! -e "$FM_DIALOG_CASE/released" ] || break
      sleep 0.05
    done
    [ -e "$FM_DIALOG_CASE/released" ] || exit 1 ;;
esac
exec "$FM_DIALOG_MKTEMP" "$@"
SH
chmod +x "$TMP_ROOT/bin/mktemp"
FM_DIALOG_MKTEMP=$(command -v mktemp)
export FM_DIALOG_MKTEMP
for transition in skill slash doorbell-empty doorbell-unreadable; do
  send_options=()
  case "$transition" in
    skill)
      initial=opencode; final=codex; phase=composer; message="\$review"
      mode=submit-skill-relaunch; kind=ship ;;
    slash)
      initial=codex; final=claude; phase=captain-draft; message=/help
      mode=submit-slash-relaunch; kind=ship ;;
    doorbell-*)
      initial=opencode; final=claude; phase=composer; message='fire-and-forget handoff'
      mode="doorbell-relaunch-${transition#doorbell-}"; kind=secondmate
      [ "$transition" != doorbell-unreadable ] || phase=unreadable
      send_options=(--fire-and-forget 1234567890abcdef) ;;
  esac
  export FM_DIALOG_MODE="$mode" FM_DIALOG_CASE="$TMP_ROOT/$mode"
  mkdir -p "$FM_DIALOG_CASE/state"
  sed -e "s/^harness=claude$/harness=$initial/" -e "s/^kind=secondmate$/kind=$kind/" \
    "$meta" > "$FM_DIALOG_CASE/state/exitdialog.meta"
  printf '%s\n' "$phase" > "$FM_DIALOG_CASE/phase"
  bash -c '. "$1/bin/fm-wake-lib.sh"; lock="$2/state/.control-exitdialog.lock"
    fm_lock_try_acquire "$lock" || exit 1
    trap '\''fm_lock_release "$lock"'\'' EXIT
    : > "$2/held"
    for ((i=0; i<100; i++)); do
      [ ! -e "$2/trigger" ] || break
      sleep 0.05
    done
    [ -e "$2/trigger" ] || exit 1
    sed -i.bak "s/^harness=$3\$/harness=$4/" "$2/state/exitdialog.meta" || exit 1
    fm_lock_release "$lock" || exit 1
    trap - EXIT
    : > "$2/released"' _ "$ROOT" "$FM_DIALOG_CASE" "$initial" "$final" &
  holder=$!
  for ((i=0; i<100; i++)); do
    [ ! -e "$FM_DIALOG_CASE/held" ] || break
    sleep 0.05
  done
  assert_present "$FM_DIALOG_CASE/held" "the simulated $transition relaunch did not take the lifecycle lock"
  rc=0
  out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$TMP_ROOT/home" FM_STATE_OVERRIDE="$FM_DIALOG_CASE/state" \
    FM_ROOT_OVERRIDE="$ROOT" FM_SEND_SETTLE=0 FM_SEND_SLEEP=0 FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0 \
    "$ROOT/bin/fm-send.sh" exitdialog ${send_options[@]+"${send_options[@]}"} "$message" 2>&1) || rc=$?
  wait "$holder" || fail "the simulated $transition relaunch failed"
  assert_present "$FM_DIALOG_CASE/released" 'the send did not reach a completed relaunch handoff'
  case "$transition" in
    skill)
      assert_absent "$FM_DIALOG_CASE/state/exitdialog.inbox" 'the skill was incorrectly enqueued as chat'
      expect_code 0 "$rc" "the current Codex harness should receive its skill invocation: $out"
      [ "$(cat "$FM_DIALOG_CASE/input")" = $'$review\nenter' ] || fail 'the Codex skill was not typed and submitted' ;;
    slash)
      assert_absent "$FM_DIALOG_CASE/state/exitdialog.inbox" 'the command was incorrectly enqueued as chat'
      expect_code 1 "$rc" "the current Claude harness should refuse slash input with a draft: $out"
      assert_present "$FM_DIALOG_CASE/draft-read" 'the send failed without reading the Claude draft'
      assert_contains "$out" 'text not typed' 'the send did not report the refused input'
      assert_absent "$FM_DIALOG_CASE/input" 'the send touched the Claude draft after handoff' ;;
    doorbell-*)
      expect_code 0 "$rc" "the fire-and-forget steer should stay queued after handoff: $out"
      record="$FM_DIALOG_CASE/state/exitdialog.inbox/001.msg"
      assert_contains "$(cat "$record")" 'delivery=fire-and-forget' 'the send lost its fire-and-forget record'
      if [ "$transition" = doorbell-empty ]; then
        assert_present "$FM_DIALOG_CASE/input" 'the relaunch stranded the steer without a doorbell'
        assert_contains "$(head -n 1 "$FM_DIALOG_CASE/input")" 'Firstmate instruction waiting' 'the new Claude session did not receive the doorbell text'
        assert_equals enter "$(tail -n +2 "$FM_DIALOG_CASE/input")" 'the new Claude session should receive exactly one Enter'
      else
        assert_contains "$out" 'doorbell not typed' 'the new Claude guard did not report its refusal'
        assert_absent "$FM_DIALOG_CASE/input" 'the doorbell bypassed the new Claude guard on an unreadable composer'
      fi ;;
  esac
done
pass 'after lifecycle handoff, the send routes a Codex skill and preserves a Claude draft'
pass 'after enqueue and relaunch, fire-and-forget doorbells use the new Claude composer guard'

for stage in liveness before after; do
  export FM_DIALOG_MODE="local-doorbell-slow-$stage" FM_DIALOG_CASE="$TMP_ROOT/local-doorbell-$stage"
  mkdir -p "$FM_DIALOG_CASE/state"
  sed 's/^harness=claude$/harness=opencode/' "$meta" > "$FM_DIALOG_CASE/state/exitdialog.meta"
  printf 'composer\n' > "$FM_DIALOG_CASE/phase"
  out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$TMP_ROOT/home" FM_STATE_OVERRIDE="$FM_DIALOG_CASE/state" \
    FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-send.sh" exitdialog "local probe slow $stage" 2>&1) \
    || fail "the local send did not preserve the enqueue during a slow $stage probe: $out"
  assert_present "$FM_DIALOG_CASE/read-started" "the slow local $stage probe was not attempted"
  assert_absent "$FM_DIALOG_CASE/read-completed" "the slow local $stage probe outlived its deadline"
  assert_absent "$FM_DIALOG_CASE/state/.control-exitdialog.lock" "the slow local $stage probe retained the lifecycle lock"
  assert_contains "$(cat "$FM_DIALOG_CASE/state/exitdialog.inbox/001.msg")" "local probe slow $stage" 'the local steer did not remain queued'
  case "$stage" in
    after)
      assert_contains "$out" 'its Enter was withheld' 'the timed-out read did not report the withheld Enter'
      [ "$(wc -l < "$FM_DIALOG_CASE/input")" -eq 1 ] || fail 'the timed-out read sent more than the doorbell text' ;;
    *)
      assert_contains "$out" 'doorbell not typed' "the slow $stage probe did not report the refusal"
      assert_absent "$FM_DIALOG_CASE/input" "the slow $stage probe allowed typing" ;;
  esac
done
pass 'local OpenCode doorbells release the lifecycle lock on timeout while keeping the steer queued'

cat > "$TMP_ROOT/bin/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$1" = -o ]; do shift 2; done
shift 3
decode() { printf '%s' "$1" | base64 --decode 2>/dev/null || printf '%s' "$1" | base64 -D; }
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(decode "$4")
printf '%s\n' "${args[*]}" >> "$FM_DIALOG_CASE/remote"
FM_HOME="$FM_DIALOG_HOME" FM_STATE_OVERRIDE="$FM_DIALOG_HOME/state" \
  "$FM_ROOT_OVERRIDE/bin/${args[0]}" "${args[@]:1}"
SH
chmod +x "$TMP_ROOT/bin/fake-ssh"
export FM_DIALOG_MODE=remote-restart FM_DIALOG_CASE="$TMP_ROOT/remote-restart" FM_DIALOG_FIXTURE="$LIVE_FIXTURE"
mkdir "$FM_DIALOG_CASE" "$FM_DIALOG_HOME/bin" "$FM_DIALOG_HOME/state/parent-route"
: > "$FM_DIALOG_HOME/AGENTS.md"
printf 'dialog\n' > "$FM_DIALOG_CASE/phase"
fm_write_meta "$FM_DIALOG_HOME/state/parent-route/exitdialog.meta" 'backend=herdr' 'window=fm-remote:p1' \
  'endpoint_task_id=exitdialog' 'harness=claude' 'kind=secondmate' "worktree=$FM_DIALOG_HOME" "project=$FM_DIALOG_HOME" \
  'herdr_session=fm-remote' 'herdr_workspace_id=w1' 'herdr_tab_id=t1' 'herdr_pane_id=p1' 'herdr_terminal_id=term-claude'
fm_write_meta "$meta" 'window=remote:exitdialog' 'endpoint_task_id=exitdialog' 'harness=claude' \
  'kind=secondmate' 'remote_host=fixture-host' 'remote_backend=herdr' "worktree=$FM_DIALOG_HOME" "project=$FM_DIALOG_HOME"
printf -- '- exitdialog - fixture (host: fixture-host; root: %s; home: %s; scope: test; projects: fixture; added 2026-09-03)\n' \
  "$ROOT" "$FM_DIALOG_HOME" > "$TMP_ROOT/home/data/secondmates.md"
rc=0
out=$(FM_SSH_BIN="$TMP_ROOT/bin/fake-ssh" run_fixture fm-secondmate-restart.sh exitdialog 2>&1) || rc=$?
expect_code 3 "$rc" "the remote restart should report the mate unreached: $out"
assert_contains "$out" 'unreached: exitdialog: Claude is showing its background-tasks exit confirmation' \
  'the remote restart did not name the open dialog'
assert_absent "$FM_DIALOG_HOME/state/parent-route/exitdialog.inbox" 'remote restart queued a steer into the already-open dialog'
assert_absent "$FM_DIALOG_CASE/input" 'remote restart sent terminal input into the dialog'
pass 'remote restart observes the already-open dialog on its bound host and reports the mate unreached'

export FM_DIALOG_FIXTURE="$TMP_ROOT/clipped.screen"
for phase in dialog composer typed picker unreadable; do
  printf '%s\n' "$phase" > "$FM_DIALOG_CASE/phase"
  PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$FM_DIALOG_HOME" FM_STATE_OVERRIDE="$FM_DIALOG_HOME/state" \
    "$ROOT/bin/fm-remote-secondmate-control.sh" observe exitdialog --exit-dialog > "$FM_DIALOG_CASE/observation" \
    || fail "remote exit-dialog observation failed on $phase"
  case "$phase" in
    dialog)
      [ "$(cat "$FM_DIALOG_CASE/observation")" = exit-confirm ] || fail 'remote observation did not report the exact dialog'
      ;;
    *)
      [ ! -s "$FM_DIALOG_CASE/observation" ] || fail "remote exit-dialog observation leaked a verdict on $phase"
      ;;
  esac
done
out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$FM_DIALOG_HOME" FM_STATE_OVERRIDE="$FM_DIALOG_HOME/state" \
  "$ROOT/bin/fm-remote-secondmate-control.sh" observe exitdialog) || fail 'ordinary remote observation failed'
[ "$out" = idle ] || fail "ordinary remote observation did not report the native idle state: $out"
pass 'remote exit-dialog observation emits only a positive match'

remote_state="$FM_DIALOG_HOME/state/parent-route"
export FM_DIALOG_MODE=remote-send
for phase in unreadable composer; do
  printf '%s\n' "$phase" > "$FM_DIALOG_CASE/phase"
  out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_HOME="$FM_DIALOG_HOME" FM_STATE_OVERRIDE="$FM_DIALOG_HOME/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    if [ "$2" = composer ]; then
      lock="$FM_HOME/state/parent-route/.control-exitdialog.lock"
      fm_lock_try_acquire "$lock" || exit 91
      trap '\''fm_lock_release "$lock"'\'' EXIT
    fi
    "$1/bin/fm-remote-secondmate-control.sh" send exitdialog "remote probe $2"
  ' _ "$ROOT" "$phase" 2>&1) || fail "the remote refusal should still enqueue: $out"
  assert_contains "$out" 'prevented typing the doorbell' 'the remote send did not report a refused doorbell'
  assert_absent "$FM_DIALOG_CASE/input" 'the remote refusal sent terminal input'
done
assert_present "$remote_state/exitdialog.inbox/001.msg" 'the unreadable remote screen lost the durable record'
assert_present "$remote_state/exitdialog.inbox/002.msg" 'the held remote lifecycle lock lost the durable record'
pass 'remote steering preserves delivery while an unreadable screen or host-local lifecycle lock blocks the doorbell'

for stage in liveness before after; do
  export FM_DIALOG_MODE="remote-send-slow-$stage"
  printf 'composer\n' > "$FM_DIALOG_CASE/phase"
  rm -f "$FM_DIALOG_CASE/read-started"
  harness=codex
  [ "$stage" != after ] || harness=claude
  sed -i.bak "s/^harness=.*/harness=$harness/" "$remote_state/exitdialog.meta"
  rc=0
  out=$(FM_SSH_BIN="$TMP_ROOT/bin/fake-ssh" FM_SEND_REMOTE_BUDGET=6 \
    run_fixture fm-send.sh exitdialog "remote probe slow $stage" 2>&1) || rc=$?
  expect_code 0 "$rc" "the parent should acknowledge a durable enqueue during a slow $stage probe: $out"
  case "$stage" in
    liveness)
      assert_present "$FM_DIALOG_CASE/liveness" 'the slow liveness probe was not attempted'
      assert_contains "$out" 'prevented typing the doorbell' 'the slow liveness probe did not report a refusal'
      assert_absent "$FM_DIALOG_CASE/input" 'a timed-out liveness probe allowed typing' ;;
    before)
      assert_present "$FM_DIALOG_CASE/read-started" 'the slow initial screen read was not attempted'
      assert_contains "$out" 'prevented typing the doorbell' 'the slow initial screen did not report a refusal'
      assert_absent "$FM_DIALOG_CASE/input" 'a timed-out initial screen read allowed typing' ;;
    after)
      assert_present "$FM_DIALOG_CASE/read-started" 'the slow post-typing screen read was not attempted'
      assert_contains "$out" 'its Enter was withheld' 'the slow post-typing screen did not report the withheld Enter'
      [ "$(wc -l < "$FM_DIALOG_CASE/input")" -eq 1 ] || fail 'the slow post-typing read sent more than the doorbell text' ;;
  esac
  record=$(grep -l "remote probe slow $stage" "$remote_state/exitdialog.inbox/"*.msg)
  assert_present "$record" "the slow $stage probe lost the durable record"
  corr=$(sed -nE 's/.*corr=([a-f0-9]{16}).*/\1/p' "$record")
  grep -q '^delivered_epoch=[0-9]' "$TMP_ROOT/home/state/pending-replies/$corr" \
    || fail "the parent did not commit reply delivery after the slow $stage probe"
done
rm -f "$FM_DIALOG_CASE/input"
pass 'remote liveness and screen reads leave time for the parent to confirm delivery'

cat > "$TMP_ROOT/bin/viewport-stub" <<'SH'
#!/usr/bin/env bash
set -eu
viewport() {
  if [ "${FM_DIALOG_PHASE:-}" = after ] && [ ! -s "$FM_DIALOG_CASE/input" ]; then
    printf '────────────────────────\n❯ \n────────────────────────\n'
  else
    cat "$FM_DIALOG_FIXTURE"
  fi
}

scrollback() {
  viewport
  printf '\nClaude stand-in transcript\n❯ \n'
}

case "${0##*/}:$1" in
  cmux:list-panes) printf '%s\n' '{"panes":[{"surface_ids":["surface"]}]}' ;;
  cmux:read-screen)
    if [ "$FM_DIALOG_MODE" = peek ]; then printf '%s\n' "$*" >> "$FM_DIALOG_CASE/reads"; fi
    case " $* " in
      *' --scrollback '*) scrollback | tail -n 3 ;;
      *) viewport ;;
    esac | jq -Rs '{text: .}'
    ;;
  zellij:list-sessions) printf 'fixture\n' ;;
  zellij:--session)
    case "$4" in
      list-panes) printf '%s\n' '[{"id":1,"is_plugin":false}]' ;;
      dump-screen)
        case "$FM_DIALOG_MODE: $* " in zellij-plain:*' --ansi '*) exit 1 ;; esac
        case " $* " in
          *' --full '*) scrollback ;;
          *) viewport ;;
        esac
        ;;
      paste|send-keys) printf '%s\n' "$*" >> "$FM_DIALOG_CASE/input" ;;
      *) exit 1 ;;
    esac
    ;;
  orca:terminal)
    case "$2" in
      read)
        if [ "$FM_DIALOG_MODE" = peek ]; then printf '%s\n' "$*" >> "$FM_DIALOG_CASE/reads"; fi
        if [ "$5" = --screen ]; then
          viewport | jq -Rs '{result:{terminal:{source:"screen",tail:split("\n")}}}'
        else
          case "$6" in ''|*[!0-9]*) exit 2 ;; esac
          scrollback | tail -n "$6" | jq -Rs '{result:{terminal:{source:"stream",tail:split("\n")}}}'
        fi
        ;;
      send) printf '%s\n' "$*" >> "$FM_DIALOG_CASE/input"; printf '%s\n' '{"ok":true}' ;;
      *) exit 1 ;;
    esac
    ;;
  cmux:send|cmux:send-key) printf '%s\n' "$*" >> "$FM_DIALOG_CASE/input" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$TMP_ROOT/bin/viewport-stub"
for backend in cmux zellij orca; do ln -s viewport-stub "$TMP_ROOT/bin/$backend"; done
for mode in cmux zellij zellij-plain orca; do
  export FM_DIALOG_MODE="$mode"
  capture_lines=20
  case "$mode" in
    cmux) backend=cmux; target=workspace:surface ;;
    zellij*) backend=zellij; target=fixture:1 ;;
    orca) backend=orca; target=term-claude ;;
  esac
  [ "$mode" != zellij-plain ] || capture_lines=80
  for scenario in long:before long:after clipped:before clipped:after choices:after; do
    when=${scenario#*:}
    export FM_DIALOG_CASE="$TMP_ROOT/capture-$mode-${scenario/:/-}"
    export FM_DIALOG_FIXTURE="$TMP_ROOT/${scenario%:*}.screen"
    mkdir "$FM_DIALOG_CASE"
    rec="$FM_DIALOG_CASE/001.msg"
    printf 'schema=fm-task-inbox.v1\n--\nreview the open records\n' > "$rec"
    stub_meta="$FM_DIALOG_CASE/exitdialog.meta"
    fm_write_meta "$stub_meta" "backend=$backend" "window=$target" 'harness=claude'
    rc=0
    PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_DIALOG_PHASE="$when" FM_COMPOSER_CAPTURE_LINES="$capture_lines" \
      bash -c '. "$1"; fm_task_inbox_ring "$2" "$3" "$4" "" "$5"' \
      _ "$ROOT/bin/fm-task-inbox-lib.sh" "$backend" "$target" "$rec" "$stub_meta" || rc=$?
    if [ "$when" = before ]; then
      expect_code 1 "$rc" "$mode $scenario should block typing when the dialog is already open"
      assert_absent "$FM_DIALOG_CASE/input" "$mode $scenario typed into the dialog"
    else
      expect_code 5 "$rc" "$mode $scenario should withhold Enter when the dialog appears after typing"
      assert_contains "$(cat "$FM_DIALOG_CASE/input")" 'Firstmate instruction waiting' "$mode did not type the doorbell"
      [ "$(wc -l < "$FM_DIALOG_CASE/input")" -eq 1 ] || fail "$mode sent another write after the dialog opened"
    fi
  done
done
pass 'cmux, styled and plain Zellij, and Orca refuse doorbell input into full and clipped dialogs'

export FM_DIALOG_MODE=peek FM_DIALOG_CASE="$TMP_ROOT/peek" FM_DIALOG_FIXTURE="$TMP_ROOT/peek.screen"
mkdir "$FM_DIALOG_CASE"
printf 'composer\n' > "$FM_DIALOG_CASE/phase"
for ((row=1; row<=60; row++)); do printf 'row %s\n' "$row"; done > "$FM_DIALOG_FIXTURE"
for backend in herdr cmux zellij orca; do
  case "$backend" in
    herdr) target=fm-remote:p1 ;;
    cmux) target=workspace:surface ;;
    zellij) target=fixture:1 ;;
    orca) target=term-claude ;;
  esac
  : > "$FM_DIALOG_CASE/reads"
  rc=0
  out=$(PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" FM_BACKEND_HERDR_ENDPOINT_META="$FM_DIALOG_HOME/state/parent-route/exitdialog.meta" \
    bash -c '. "$1"; fm_backend_capture "$2" "$3" visible' _ "$ROOT/bin/fm-backend.sh" "$backend" "$target") || rc=$?
  case "$backend" in
    herdr|cmux)
      expect_code 0 "$rc" "$backend should use its default bounded read for a nonnumeric count"
      case "$backend" in herdr) option='--source recent --lines 200' ;; cmux) option='--scrollback --lines 200' ;; esac
      assert_contains "$(cat "$FM_DIALOG_CASE/reads")" "$option" "$backend used its full-pane read for an ordinary capture"
      ;;
    zellij)
      expect_code 0 "$rc" 'Zellij should use its default bounded read for a nonnumeric count'
      [ "$out" = "$(tail -n 40 "$FM_DIALOG_FIXTURE")" ] || fail 'Zellij used its full-pane read for an ordinary capture'
      ;;
    orca)
      expect_code 1 "$rc" 'Orca ordinary capture should fail after the CLI rejects a nonnumeric count'
      assert_contains "$(cat "$FM_DIALOG_CASE/reads")" '--limit visible' 'Orca used its full-pane read for an ordinary capture'
      ;;
  esac
done
pass 'ordinary captures keep their line-count behavior and expose no full-pane alias'
