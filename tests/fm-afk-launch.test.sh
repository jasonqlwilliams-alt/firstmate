#!/usr/bin/env bash
# tests/fm-afk-launch.test.sh - the script-owned, backend-aware away-daemon
# launch (bin/fm-afk-launch.sh) and the away-mode stale-artifact lifecycle fixes
# (bin/fm-afk-start.sh). Two layers:
#
#   UNIT (always run, no backend): the session-scoped stale-artifact clear on a
#   fresh entry vs a refresh, and the correct-ordered stop (daemon SIGTERM'd
#   while state/.afk is still present, .afk cleared last).
#
#   E2E TOPOLOGY (per backend, skipped when its tool is absent): the anti-
#   regression for the pane split/shrink - entering AND exiting away mode leaves
#   the captain's active tab topology UNCHANGED, because the daemon lands in a
#   NON-VISIBLE separate terminal (a herdr dedicated workspace, a detached tmux
#   session), never a split of the captain's pane. The herdr path runs on a
#   throwaway, NEVER-default HERDR_SESSION and asserts the default session is
#   byte-identical via the fm-herdr-lab.sh fleet-state tripwire; the tmux path
#   uses uniquely-named throwaway sessions killed by exact name.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCH="$ROOT/bin/fm-afk-launch.sh"
START="$ROOT/bin/fm-afk-start.sh"
CONTRACT="$ROOT/bin/fm-afk-contract.sh"
# The daemon paths refuse on a Pi primary, so pin a daemon-running harness for
# every unit below; the Pi refusal has its own units (unit_pi_never_launches_the_daemon).
unset PI_CODING_AGENT FM_PI_HARNESS CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI ATLASSIAN_AGENT_TYPE ROVODEV_CLI
export CLAUDECODE=1 FM_POLL=1

FAILED=0
fail() { printf 'not ok - %s\n' "$1" >&2; FAILED=1; }
pass() { printf 'ok - %s\n' "$1"; }

TRACK_TMUX_SESSIONS=""
GLOBAL_CLEANUP() {
  local s
  for s in $TRACK_TMUX_SESSIONS; do
    tmux kill-session -t "$s" 2>/dev/null || true
  done
}
trap GLOBAL_CLEANUP EXIT

confirm_posture() {  # <home> [state]
  local state=${2:-"$1/state"}
  FM_HOME="$1" FM_STATE_OVERRIDE="$state" "$CONTRACT" propose >/dev/null 2>&1 \
    && FM_HOME="$1" FM_STATE_OVERRIDE="$state" "$CONTRACT" confirm >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# UNIT 0: the away-posture record is the entry. `propose` reads the mandate
# back, `confirm` records it and announces hold-for-return; on Pi the entry
# ends there, and every daemon path requires that confirmed record.
# ---------------------------------------------------------------------------
unit_propose_confirm_records_the_posture_without_a_daemon() {
  local st out rc
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-propose.XXXXXX")
  mkdir -p "$st/state"
  out=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" propose \
    --words 'merge the windows fix when green' --action merge --object 'task fix-windows PR' --when 'checks green' \
    --action merge --object regardless 2>&1)
  rc=$?
  if [ "$rc" -eq 3 ] && [ -f "$st/state/.afk-contract.proposed" ] \
    && printf '%s' "$out" | grep -F '1. merge task fix-windows PR when checks green' >/dev/null \
    && printf '%s' "$out" | grep -F '2. "action=merge object=regardless when=(none)" - refused: missing when' >/dev/null \
    && [ ! -e "$st/state/.afk-contract" ]; then
    pass "propose: the read-back lists accepted and refused clauses and writes only a proposal"
  else
    fail "propose: read-back or proposal wrong (rc=$rc): $out"
  fi
  out=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" confirm 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -f "$st/state/.afk-contract" ] && [ ! -e "$st/state/.afk-contract.proposed" ] \
    && [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-daemon-terminal" ] \
    && printf '%s' "$out" | grep -F 'hold-for-return only. No phone channel is configured; anything that needs you waits for your return.' >/dev/null; then
    pass "confirm: records the posture, announces hold-for-return only, and launches no daemon"
  else
    fail "confirm: record, announcement, or daemon state wrong (rc=$rc): $out"
  fi
  printf 'schema\tfm-afk-return.v1\nphase\tblocked\n' > "$st/state/.afk-return-catchup"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" propose --action merge --object 'task a PR' --when 'checks green' >/dev/null 2>&1; then
    fail "propose: accepted a new mandate while the prior return catch-up was pending"
  else
    pass "propose: refuses while the prior return catch-up is pending"
  fi
  rm -rf "$st"
}

unit_pi_never_launches_the_daemon() {
  local st harness out rc
  for harness in pi pi-signed; do
    st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-pi.XXXXXX")
    mkdir -p "$st/state"
    out=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_TEST_HARNESS="$harness" \
      FM_SUPERVISOR_TARGET=unused FM_SUPERVISOR_BACKEND=tmux \
      bash -c '. "$1"; fm_afk_launch_primary_harness() { printf "%s" "$FM_TEST_HARNESS"; }; fm_afk_launch_main start' _ "$LAUNCH" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -F "the away daemon is no longer launched on $harness" >/dev/null \
      && [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-daemon-terminal" ] && [ ! -e "$st/state/.afk-contract" ]; then
      pass "$harness: start refuses to launch the daemon and writes no state"
    else
      fail "$harness: start did not refuse cleanly (rc=$rc): $out"
    fi
    out=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_TEST_HARNESS="$harness" \
      bash -c '. "$1"; fm_afk_launch_primary_harness() { printf "%s" "$FM_TEST_HARNESS"; }; fm_afk_launch_main start-native' _ "$LAUNCH" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-daemon-terminal" ]; then
      pass "$harness: start-native refuses to prepare a daemon"
    else
      fail "$harness: start-native did not refuse (rc=$rc): $out"
    fi
    rm -rf "$st"
  done
}

unit_herdr_cursor_away_launch_refused() {
  local st verb out rc
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-cursor.XXXXXX")
  mkdir -p "$st/state"
  confirm_posture "$st" || { fail 'could not confirm the Cursor test posture'; return; }
  for verb in start start-native; do
    out=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_SUPERVISOR_TARGET=fixture:p1 FM_SUPERVISOR_BACKEND=herdr \
      bash -c '
        . "$1"
        fm_daemon_target_harness() { [ "$1:$2" = fixture:p1:herdr ] && printf cursor; }
        fm_afk_launch_main "$2"
      ' _ "$LAUNCH" "$verb" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && [[ $out = *'cannot supervise Cursor on Herdr'* ]] \
      && [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-daemon-terminal" ]; then
      pass "$verb refuses a Cursor supervisor on Herdr before preparing an away daemon"
    else
      fail "$verb did not refuse Cursor on Herdr cleanly (rc=$rc): $out"
    fi
  done
  rm -rf "$st"
}

unit_daemon_entry_requires_confirmation() {
  local st out rc
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-entry-record.XXXXXX")
  mkdir -p "$st/state"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$CONTRACT" propose --action merge --object 'task a PR' --when 'checks green' >/dev/null 2>&1
  out=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" start-native 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && [ -f "$st/state/.afk-contract.proposed" ] && [ ! -e "$st/state/.afk-contract" ] \
    && [ ! -e "$st/state/.afk" ] && printf '%s' "$out" | grep -F 'a confirmed away-posture record is required' >/dev/null; then
    pass "daemon entry: a pending proposal cannot bypass captain confirmation"
  else
    fail "daemon entry: pending proposal was promoted or refusal was unclear (rc=$rc): $out"
  fi
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$CONTRACT" confirm >/dev/null 2>&1
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" start-native >/dev/null 2>&1 \
    && [ -e "$st/state/.afk" ]; then
    pass "daemon entry: an explicitly confirmed record permits lifecycle preparation"
  else
    fail "daemon entry: rejected an explicitly confirmed record"
  fi
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1
  rm -rf "$st"
}

run_failed_tmux_launch() {
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_SUPERVISOR_TARGET=captain:0 FM_SUPERVISOR_BACKEND=tmux bash -c '
    . "$1"
    tmux() {
      case "$1" in
        display-message) printf "%%11:123:456\n" ;;
        new-session)
          if [ -s "$FM_AFK_LAUNCH_STATE/.afk" ] && [ -f "$FM_AFK_LAUNCH_STATE/.afk-daemon-terminal" ] &&
            [ ! -e "$FM_AFK_LAUNCH_STATE/.subsuper-escalations" ]; then
            : > "$FM_HOME/terminal-creation-attempted"
          fi
          return 1
          ;;
        *) return 1 ;;
      esac
    }
    export -f tmux
    fm_afk_launch_main start
  ' _ "$LAUNCH"
}

unit_failed_daemon_launch_preserves_confirmed_record() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-failed-record.XXXXXX")
  mkdir -p "$st/state"
  confirm_posture "$st" || fail "failed start: could not confirm fixture posture"
  cp "$st/state/.afk-contract" "$st/confirmed"
  if ! run_failed_tmux_launch "$st" >/dev/null 2>&1 \
    && [ -e "$st/terminal-creation-attempted" ] \
    && cmp -s "$st/confirmed" "$st/state/.afk-contract" \
    && [ -f "$st/state/.afk-contract" ] && [ ! -e "$st/state/afk-contracts" ]; then
    pass "failed start: preserves the pre-confirmed posture record"
  else
    fail "failed start: changed the pre-confirmed posture record"
  fi
  rm -rf "$st"
}

unit_stop_archives_the_record_last() {
  local st epoch
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stop-archive.XXXXXX")
  mkdir -p "$st/state"
  confirm_posture "$st" || fail "stop archive: could not confirm fixture posture"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" start-native >/dev/null 2>&1 || fail "stop archive: native entry failed"
  epoch=$(FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$CONTRACT" field entered_epoch)
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1 \
    && [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-contract" ] \
    && [ -f "$st/state/afk-contracts/$epoch.afk-contract" ]; then
    pass "stop: clears the away flag and archives the posture record under its entry time"
  else
    fail "stop: the posture record was not archived (state: $(ls -a "$st/state"))"
  fi
  rm -rf "$st"
}

# ---------------------------------------------------------------------------
# UNIT 1: fm_afk_clear_stale_artifacts removes the session delivery artifacts.
# ---------------------------------------------------------------------------
unit_clear_stale() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-clear.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.subsuper-escalations"
  : > "$st/state/.subsuper-escalations.prepared"
  : > "$st/state/.subsuper-escalations.since"
  : > "$st/state/.subsuper-escalations.unconfirmed"
  : > "$st/state/.subsuper-inject-wedged"
  : > "$st/state/.wake-queue"          # durable queue must be untouched
  # Source fm-afk-start.sh inside a child bash (it sets `set -eu` and would
  # otherwise leak that into this test shell) and call the clear helper.
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" \
    bash -c '. "$1"; fm_afk_clear_stale_artifacts "$2"' _ "$START" "$st/state"
  if [ ! -e "$st/state/.subsuper-escalations" ] \
     && [ ! -e "$st/state/.subsuper-escalations.prepared" ] \
     && [ ! -e "$st/state/.subsuper-escalations.since" ] \
     && [ ! -e "$st/state/.subsuper-escalations.unconfirmed" ] \
     && [ ! -e "$st/state/.subsuper-inject-wedged" ]; then
    pass "clear-stale: removes escalations buffer, sidecar, and wedge marker"
  else
    fail "clear-stale: stale artifacts survived"
  fi
  if [ -e "$st/state/.wake-queue" ]; then
    pass "clear-stale: leaves the durable wake-queue intact (no pending work dropped)"
  else
    fail "clear-stale: removed the durable wake-queue"
  fi
  rm -rf "$st"
}

unit_relative_paths_are_absolute_before_daemon_launch() {
  local root home state out status linked_home
  root=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-relative-home.XXXXXX")
  mkdir -p "$root/home/state" "$root/cdpath/home/state"
  home=$(cd "$root/home" && pwd -P)
  state="$home/state"
  out=$(
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME=home FM_STATE_OVERRIDE=home/state \
      bash -c '. "$1"; printf "%s\n%s\n" "$FM_HOME" "$FM_AFK_LAUNCH_STATE"' _ "$LAUNCH"
  )
  if [ "$out" = "$home"$'\n'"$state" ]; then
    pass "launcher paths: relative home and state ignore CDPATH before daemon command construction"
  else
    fail "launcher paths: relative home or state remained cwd-dependent ($out)"
  fi
  linked_home="$root/home-link"
  ln -s "$root/home" "$linked_home"
  out=$(FM_HOME="$linked_home" FM_STATE_OVERRIDE="$linked_home/state" \
    bash -c '. "$1"; printf "%s\n%s\n" "$FM_HOME" "$FM_AFK_LAUNCH_STATE"' _ "$LAUNCH")
  if [ "$out" = "$linked_home"$'\n'"$linked_home/state" ]; then
    pass "launcher paths: absolute symlink spellings are preserved"
  else
    fail "launcher paths: absolute symlink spelling changed ($out)"
  fi
  out=$(
    cd "$root" || exit 1
    FM_HOME=missing-home "$LAUNCH" help 2>&1
  )
  status=$?
  if [ "$status" -ne 0 ] && printf '%s\n' "$out" | grep -F "FM_HOME directory cannot be resolved: missing-home" >/dev/null; then
    pass "launcher paths: unresolved relative FM_HOME fails loudly"
  else
    fail "launcher paths: unresolved relative FM_HOME did not name the bad input ($out)"
  fi
  out=$(
    cd "$root" || exit 1
    FM_HOME=home FM_STATE_OVERRIDE=missing-state "$LAUNCH" help 2>&1
  )
  status=$?
  if [ "$status" -ne 0 ] && printf '%s\n' "$out" | grep -F "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" >/dev/null; then
    pass "launcher paths: unresolved relative FM_STATE_OVERRIDE fails loudly"
  else
    fail "launcher paths: unresolved relative FM_STATE_OVERRIDE did not name the bad input ($out)"
  fi
  rm -rf "$root"
}

unit_detached_launch_carries_selected_target() {
  local st backend target expected
  for backend in tmux herdr; do
    st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-launch-harness.XXXXXX")
    mkdir -p "$st/active-state"
    confirm_posture "$st" "$st/active-state" || fail "$backend: could not confirm fixture posture"
    date +%s > "$st/active-state/.afk"
    printf '%s\n' 'acknowledged check awaiting delivery' > "$st/active-state/.subsuper-escalations"
    cat > "$st/entry" <<'SH'
#!/usr/bin/env bash
[ -z "${CLAUDECODE:-}" ] || exit 1
printf '%s %s %s\n' "$FM_SUPERVISOR_BACKEND" "$FM_SUPERVISOR_TARGET" "$FM_SUPERVISOR_BINDING" > "$FM_HOME/target"
[ -z "${FM_DAEMON_PRIMARY_HARNESS:-}" ] || exit 1
. "$FM_TEST_AFK_START"
fm_afk_flag_write() { return 1; }
FM_AFK_DAEMON=/bin/true
fm_afk_start_main
SH
    chmod +x "$st/entry"
    case "$backend" in
      tmux) target=captain:0; expected='tmux %11 %11:123:456' ;;
      herdr) target=lab:captain; expected='herdr lab:captain original-terminal' ;;
    esac
    if FM_HOME="$st" FM_STATE_OVERRIDE="$st/active-state" FM_AFK_LAUNCH_ENTRY="$st/entry" FM_TEST_AFK_START="$START" \
      FM_SUPERVISOR_TARGET="$target" FM_SUPERVISOR_BACKEND="$backend" CLAUDECODE=1 bash -c '
      . "$1"
      detached_entry() { env -u CLAUDECODE -u FM_DAEMON_PRIMARY_HARNESS -u FM_STATE_OVERRIDE bash -c "$1"; }
      fm_backend_source "$FM_SUPERVISOR_BACKEND" || exit 1
      tmux() {
        case "$1" in
          display-message)
            if [ -e "$FM_HOME/focus-changed" ]; then printf "%%12:123:456\n"; else printf "%%11:123:456\n"; fi ;;
          new-session)
            : > "$FM_HOME/focus-changed"
            detached_entry "$5"
            ;;
          *) return 1 ;;
        esac
      }
      fm_backend_herdr_server_ensure() { return 0; }
      fm_backend_herdr_cli() {
        case "$2 $3" in
          "pane get") printf "%s\n" '\''{"result":{"pane":{"pane_id":"captain","terminal_id":"original-terminal"}}}'\'' ;;
          "workspace create") printf "%s\n" '\''{"result":{"workspace":{"workspace_id":"ws"},"root_pane":{"pane_id":"daemon"}}}'\'' ;;
          "pane run") detached_entry "$5" ;;
          *) return 1 ;;
        esac
      }
      fm_supervisor_read_binding() {
        case "$1" in
          tmux) fm_tmux_pane_binding "$2" ;;
          herdr) fm_backend_herdr_live_terminal "$2" ;;
        esac
      }
      fm_afk_launch_commit_terminal() { return 0; }
      fm_afk_launch_main start
    ' _ "$LAUNCH" && [ "$(cat "$st/target" 2>/dev/null)" = "$expected" ] \
      && [ "$(cat "$st/active-state/.subsuper-escalations" 2>/dev/null)" = 'acknowledged check awaiting delivery' ]; then
      pass "$backend detached restart: child receives the target and preserves the active buffer"
    else
      fail "$backend detached restart: lost the supervisor target or the active buffer"
    fi
    rm -rf "$st"
  done
}

# ---------------------------------------------------------------------------
# UNIT 2: a FRESH entry clears; a REFRESH (daemon already alive) preserves the
# current session's buffered escalations.
# ---------------------------------------------------------------------------
unit_fresh_vs_refresh() {
  local st sleep_pid lock
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-refresh.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.subsuper-escalations"
  : > "$st/state/.subsuper-escalations.unconfirmed"
  : > "$st/state/.subsuper-inject-wedged"
  # A live "daemon": a real process whose identity the lock records, so
  # daemon_lock_held_by_live_daemon returns true (a refresh).
  sleep 600 &
  sleep_pid=$!
  lock="$st/state/.supervise-daemon.lock"
  mkdir -p "$lock"
  printf '%s' "$sleep_pid" > "$lock/pid"
  # shellcheck source=/dev/null
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$sleep_pid" > "$lock/pid-identity" 2>/dev/null ) || true
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$START" >/dev/null 2>&1
  if [ -e "$st/state/.subsuper-escalations" ] && [ -e "$st/state/.subsuper-inject-wedged" ] \
    && [ -e "$st/state/.subsuper-escalations.unconfirmed" ]; then
    pass "refresh: daemon already alive - stale artifacts preserved (current session's buffer kept)"
  else
    fail "refresh: incorrectly cleared the current session's buffered escalations"
  fi
  kill "$sleep_pid" 2>/dev/null || true
  wait "$sleep_pid" 2>/dev/null || true
  rm -rf "$st"
}

# ---------------------------------------------------------------------------
# UNIT 3: exit ordering - fm_afk_launch_stop SIGTERMs the daemon WHILE .afk is
# still present (so its flush is not a no-op), and clears .afk last.
# ---------------------------------------------------------------------------
unit_stop_ordering() {
  local st lock marker daemon_pid
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stop.XXXXXX")
  mkdir -p "$st/state"
  date '+%s' > "$st/state/.afk"
  marker="$st/afk-at-term"
  # A fake daemon: on SIGTERM, record whether .afk was still present, then exit.
  bash -c '
    trap "if [ -f \"$1/state/.afk\" ]; then echo present > \"$2\"; else echo absent > \"$2\"; fi; exit 0" TERM
    while :; do sleep 0.2; done
  ' _ "$st" "$marker" &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  daemon_pid=$!
  lock="$st/state/.supervise-daemon.lock"
  mkdir -p "$lock"
  printf '%s' "$daemon_pid" > "$lock/pid"
  # shellcheck source=/dev/null
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$daemon_pid" > "$lock/pid-identity" 2>/dev/null ) || true
  printf 'none\t-\tnative\n' > "$st/state/.afk-daemon-terminal"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1
  # shellcheck disable=SC2031 # The background daemon writes this shared file; no shell variable is reassigned.
  if [ "$(cat "$marker" 2>/dev/null || echo missing)" = present ]; then
    pass "stop-ordering: daemon SIGTERM'd while .afk still present (flush is not a no-op)"
  else
    fail "stop-ordering: .afk was already cleared when the daemon got SIGTERM"
  fi
  if [ ! -e "$st/state/.afk" ]; then
    pass "stop-ordering: .afk cleared last"
  else
    fail "stop-ordering: .afk not cleared"
  fi
  if [ ! -e "$st/state/.afk-daemon-terminal" ]; then
    pass "stop-ordering: daemon-terminal record removed"
  else
    fail "stop-ordering: record not removed"
  fi
  kill "$daemon_pid" 2>/dev/null || true
  wait "$daemon_pid" 2>/dev/null || true
  rm -rf "$st"
}

unit_stop_rejects_reused_pid() {
  local st lock sleeper_pid
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-pid-reuse.XXXXXX")
  mkdir -p "$st/state"
  date '+%s' > "$st/state/.afk"
  sleep 600 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  sleeper_pid=$!
  lock="$st/state/.supervise-daemon.lock"
  mkdir -p "$lock"
  printf '%s' "$sleeper_pid" > "$lock/pid"
  printf 'different-process-identity' > "$lock/pid-identity"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1
  if kill -0 "$sleeper_pid" 2>/dev/null; then
    pass "stop identity: stale lock cannot signal an unrelated live process"
  else
    fail "stop identity: stale lock signaled an unrelated live process"
  fi
  kill "$sleeper_pid" 2>/dev/null || true
  wait "$sleeper_pid" 2>/dev/null || true
  rm -rf "$st"
}

unit_failed_start_rolls_back_state() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-failed-start.XXXXXX")
  mkdir -p "$st/state"
  printf 'pending\n' > "$st/state/.subsuper-escalations"
  printf 'remainder\n' > "$st/state/.subsuper-escalations.prepared"
  : > "$st/state/.subsuper-escalations.unconfirmed"
  printf 'wedged\n' > "$st/state/.subsuper-inject-wedged"
  confirm_posture "$st" || fail "failed start: could not confirm fixture posture"
  if run_failed_tmux_launch "$st" >/dev/null 2>&1; then
    fail "failed start: terminal creation failure unexpectedly succeeded"
  elif [ -e "$st/terminal-creation-attempted" ] && [ ! -e "$st/state/.afk" ] \
    && [ "$(cat "$st/state/.subsuper-escalations")" = pending ] \
    && [ "$(cat "$st/state/.subsuper-escalations.prepared")" = remainder ] \
    && [ -e "$st/state/.subsuper-escalations.unconfirmed" ] \
    && [ "$(cat "$st/state/.subsuper-inject-wedged")" = wedged ]; then
    pass "failed start: away flag and delivery artifacts roll back"
  else
    fail "failed start: left false away state or discarded delivery artifacts"
  fi
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_record_write() { return 1; }
    ! fm_afk_launch_main start-native
  ' _ "$LAUNCH" && [ -e "$st/state/.subsuper-escalations.unconfirmed" ]; then
    pass "failed native start: restores the unconfirmed delivery note"
  else
    fail "failed native start: discarded the unconfirmed delivery note"
  fi
  rm -rf "$st"
}

unit_concurrent_start_serialized() {
  command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found (concurrent start)"; return 0; }
  local st cap_session cap_pane first second rec count
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-concurrent.XXXXXX")
  cap_session="fm-afk-concurrent-cap-$$"
  tmux new-session -d -s "$cap_session" 2>/dev/null || { fail "concurrent start: captain session creation failed"; rm -rf "$st"; return 0; }
  TRACK_TMUX_SESSIONS="$TRACK_TMUX_SESSIONS $cap_session"
  cap_pane=$(tmux display-message -p -t "$cap_session" '#{pane_id}')
  confirm_posture "$st" || fail "concurrent start: could not confirm fixture posture"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_SUPERVISOR_TARGET="$cap_pane" \
    FM_SUPERVISOR_BACKEND=tmux "$LAUNCH" start >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  first=$!
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_SUPERVISOR_TARGET="$cap_pane" \
    FM_SUPERVISOR_BACKEND=tmux "$LAUNCH" start >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  second=$!
  wait "$first"; wait "$second"
  rec=$(cut -f2 "$st/state/.afk-daemon-terminal" 2>/dev/null || true)
  count=$(tmux list-sessions -F '#{session_name}' 2>/dev/null | awk -v expected="$rec" '$0 == expected {n++} END{print n+0}')
  TRACK_TMUX_SESSIONS="$TRACK_TMUX_SESSIONS $rec"
  if [ -n "$rec" ] && tmux has-session -t "$rec" 2>/dev/null && [ "$count" -eq 1 ]; then
    pass "concurrent start: one serialized daemon terminal remains tracked"
  else
    fail "concurrent start: leaked or lost daemon terminal (count $count, record $rec)"
  fi
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1
  tmux kill-session -t "$cap_session" 2>/dev/null || true
  rm -rf "$st"
}

unit_lock_initialization_grace() {
  local st marker initializer
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-lock-init.XXXXXX")
  marker="$st/initialized"
  mkdir -p "$st/state/.afk-launch.lock"
  (
    sleep 0.15
    if [ -d "$st/state/.afk-launch.lock" ]; then
      printf '%s' "$$" > "$st/state/.afk-launch.lock/pid"
      # shellcheck source=/dev/null
      ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$$" > "$st/state/.afk-launch.lock/pid-identity" 2>/dev/null ) || true
      # shellcheck disable=SC2031 # The subshell writes the path value; it does not reassign the variable.
      : > "$marker"
      sleep 0.15
      rm -rf "$st/state/.afk-launch.lock"
    fi
  ) &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  initializer=$!
  # shellcheck disable=SC2031 # The initializer communicates through this shared file path.
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_lock_acquire
    fm_afk_launch_lock_release
  ' _ "$LAUNCH" && [ -e "$marker" ]; then
    pass "launcher lock: incomplete publication receives initialization grace"
  else
    fail "launcher lock: contender removed a lock during initialization"
  fi
  wait "$initializer" 2>/dev/null || true
  rm -rf "$st"
}

unit_slow_launcher_identity_serializes_start_and_stop() {
  local st launcher lock first second i first_result=0 second_result=0
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-slow-identity.XXXXXX")
  lock="$st/state/.afk-launch.lock"
  # shellcheck disable=SC2016 # The launcher runs in a child shell.
  launcher='
    . "$1"
    fm_afk_launch_timed() {
      if [ "$action" = start ] && [ "$1" = fm_pid_identity ]; then
        : > "$FM_HOME/reading-identity"
        for ((poll=0; poll<100; poll++)); do
          [ ! -e "$FM_HOME/resume-identity" ] || break
          sleep 0.05
        done
        [ -e "$FM_HOME/resume-identity" ] || return 1
      elif [ "$action" = start ] && [ "$1" = fm_afk_launch_lock_owned ]; then
        : > "$FM_HOME/start-waiting"
      fi
      "$@"
    }
    fm_afk_launch_start() { printf "start\n" >> "$FM_HOME/events"; }
    fm_afk_launch_stop() {
      printf "stop entered\n" >> "$FM_HOME/events"
      for ((poll=0; poll<100; poll++)); do
        [ ! -e "$FM_HOME/resume-stop" ] || break
        sleep 0.05
      done
      [ -e "$FM_HOME/resume-stop" ] || return 1
      printf "stop finished\n" >> "$FM_HOME/events"
    }
    action=$2
    fm_afk_launch_main "$action"
  '

  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c "$launcher" _ "$LAUNCH" start &
  first=$!
  for ((i=0; i<100; i++)); do
    [ ! -e "$st/reading-identity" ] || break
    sleep 0.05
  done
  [ -e "$st/reading-identity" ] || fail "slow launcher never reached the identity read"
  if [ -e "$lock" ] || [ -L "$lock" ]; then
    fail "slow launcher published a lock before its identity was ready"
  fi

  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c "$launcher" _ "$LAUNCH" stop &
  second=$!
  for ((i=0; i<100; i++)); do
    [ ! -s "$st/events" ] || break
    sleep 0.05
  done
  : > "$st/resume-identity"
  for ((i=0; i<100; i++)); do
    [ ! -e "$st/start-waiting" ] || break
    sleep 0.05
  done
  if [ ! -e "$st/start-waiting" ] ||
    [ "$(cat "$lock/pid" 2>/dev/null)" != "$second" ] ||
    [ ! -s "$lock/pid-identity" ]; then
    fail "start did not wait for stop to release its complete lock"
  fi
  : > "$st/resume-stop"
  wait "$first" || first_result=$?
  wait "$second" || second_result=$?
  if [ "$first_result" = 0 ] && [ "$second_result" = 0 ] &&
    cmp -s "$st/events" <(printf 'stop entered\nstop finished\nstart\n') &&
    [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    pass "launcher lock: slow identity read cannot expose or reclaim another command's lock"
  else
    fail "launcher lock: start and stop overlapped or left a lock behind"
  fi
  rm -rf "$st"
}

unit_signal_exits_with_lock_cleanup() {
  local st marker child
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-signal.XXXXXX")
  marker="$st/resumed"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_start() { sleep 30; }
    fm_afk_launch_main start
    : > "$2"
  ' _ "$LAUNCH" "$marker" &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  child=$!
  # Signal only once the lifecycle actually holds its lock. Killing before the
  # lock exists tests nothing, and on a loaded machine it used to race: the
  # lock could be created just after the kill and outlive the process.
  local locked=0 _
  for _ in $(seq 1 100); do
    if [ -d "$st/state/.afk-launch.lock" ]; then locked=1; break; fi
    sleep 0.05
  done
  [ "$locked" = 1 ] || fail "launcher signal: lifecycle never acquired its lock to interrupt"
  kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  # The signal handler releases the lock as it exits; give that removal a
  # bounded settle rather than sampling the instant `wait` returns.
  for _ in $(seq 1 100); do
    [ -e "$st/state/.afk-launch.lock" ] || break
    sleep 0.05
  done
  if [ ! -e "$marker" ] && [ ! -e "$st/state/.afk-launch.lock" ]; then
    pass "launcher signal: TERM exits and releases the lifecycle lock"
  else
    fail "launcher signal: interrupted lifecycle resumed or retained its lock"
  fi
  rm -rf "$st"
}

unit_herdr_partial_create_recovery() {
  local st recorded
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-herdr-partial.XXXXXX")
  recorded="$st/recorded"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_AFK_LAUNCH_ENTRY=/bin/true \
    FM_AFK_LAUNCH_LABEL=afk-exact-label RECORDED="$recorded" bash -c '
    . "$1"
    fm_backend_source() { return 0; }
    fm_backend_herdr_server_ensure() { return 0; }
    fm_backend_herdr_cli() {
      if [ "$2 $3" = "workspace create" ]; then
        printf %s '\''truncated'\''
        return 1
      elif [ "$2 $3" = "workspace list" ]; then
        printf %s '\''{"result":{"workspaces":[{"workspace_id":"ws-partial","label":"afk-exact-label"}]}}'\''
      else
        printf %s '\''{"result":{"panes":[{"pane_id":"pane-exact"}]}}'\''
      fi
    }
    fm_afk_launch_record_write() { printf "%s:%s:%s" "$1" "$2" "$3" > "$RECORDED"; }
    fm_afk_launch_wait_ready() { return 0; }
    fm_afk_launch_create_herdr lab:captain original-terminal
  ' _ "$LAUNCH"
  if [ "$(cat "$recorded" 2>/dev/null || true)" = "herdr:lab:pane-exact:ws-partial" ]; then
    pass "herdr create: malformed response recovers durable exact ownership"
  else
    fail "herdr create: malformed response left terminal ownership unknown"
  fi
  rm -rf "$st"
}

unit_herdr_error_with_exact_ids_closes_exact() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-herdr-error-exact.XXXXXX")
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_backend_source() { return 0; }
    fm_backend_herdr_server_ensure() { return 0; }
    fm_afk_launch_timed() { "$@"; }
    fm_backend_herdr_cli() {
      if [ "$2 $3" = "workspace create" ]; then
        printf %s '\''{"result":{"workspace":{"workspace_id":"ws-exact"},"root_pane":{"pane_id":"pane-exact"}}}'\''
        return 1
      elif [ "$2 $3" = "pane get" ]; then
        printf %s '\''{"error":{"code":"transport_error"}}'\''
        return 2
      fi
      return 2
    }
    ! fm_afk_launch_create_herdr lab:captain original-terminal
  ' _ "$LAUNCH"
  if [ "$(cut -f2 "$st/state/.afk-daemon-terminal" 2>/dev/null || true)" = "lab:pane-exact" ]; then
    pass "herdr create error: unconfirmed exact id is persisted for reconciliation"
  else
    fail "herdr create error: unconfirmed exact cleanup id was discarded"
  fi
  rm -rf "$st"
}

unit_herdr_run_failure_preserves_unconfirmed_record() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-herdr-run-fail.XXXXXX")
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_backend_source() { return 0; }
    fm_backend_herdr_server_ensure() { return 0; }
    fm_afk_launch_timed() { "$@"; }
    fm_backend_herdr_cli() {
      if [ "$2 $3" = "workspace create" ]; then
        printf %s '\''{"result":{"workspace":{"workspace_id":"ws-exact"},"root_pane":{"pane_id":"pane-exact"}}}'\''
        return 0
      elif [ "$2 $3" = "pane run" ]; then
        return 1
      elif [ "$2 $3" = "pane get" ]; then
        printf %s '\''{"error":{"code":"transport_error"}}'\''
        return 2
      fi
      return 2
    }
    ! fm_afk_launch_create_herdr lab:captain original-terminal
  ' _ "$LAUNCH"
  if [ "$(cut -f2 "$st/state/.afk-daemon-terminal" 2>/dev/null || true)" = "lab:pane-exact" ]; then
    pass "herdr run failure: unconfirmed exact id remains reconcilable"
  else
    fail "herdr run failure: unconfirmed exact id was discarded"
  fi
  rm -rf "$st"
}

unit_record_failure_closes_terminal() {
  local st closed
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-record-fail.XXXXXX")
  closed="$st/closed"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" CLOSED="$closed" bash -c '
    . "$1"
    fm_afk_launch_record_write() { return 1; }
    fm_afk_launch_close_terminal() { printf "%s:%s" "$1" "$2" > "$CLOSED"; }
    ! fm_afk_launch_commit_terminal tmux exact-session ""
  ' _ "$LAUNCH"
  if [ "$(cat "$closed" 2>/dev/null || true)" = "tmux:exact-session" ]; then
    pass "record failure: newly created terminal is closed by exact id"
  else
    fail "record failure: newly created terminal leaked"
  fi
  rm -rf "$st"
}

unit_readiness_failure_rolls_back_terminal() {
  local st closed
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-not-ready.XXXXXX")
  closed="$st/closed"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" CLOSED="$closed" bash -c '
    . "$1"
    fm_afk_launch_wait_ready() { return 1; }
    fm_afk_launch_close_terminal() { printf "%s:%s" "$1" "$2" > "$CLOSED"; }
    fm_afk_launch_terminal_absent() { [ -e "$CLOSED" ]; }
    ! fm_afk_launch_commit_terminal tmux exact-session ""
  ' _ "$LAUNCH"
  if [ "$(cat "$closed" 2>/dev/null || true)" = "tmux:exact-session" ] \
    && [ ! -e "$st/state/.afk-daemon-terminal" ]; then
    pass "readiness failure: exact terminal and durable record roll back"
  else
    fail "readiness failure: terminal or record survived"
  fi
  rm -rf "$st"
}

unit_readiness_requires_matching_pid() {
  local st owner
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-ready-pid.XXXXXX")
  mkdir -p "$st/state/.supervise-daemon.lock"
  sleep 30 &
  owner=$!
  printf '%s\n' "$owner" > "$st/state/.supervise-daemon.lock/pid"
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$owner" > "$st/state/.supervise-daemon.lock/pid-identity" )
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" OWNER="$owner" bash -c '
    . "$1"
    polls=0
    fm_afk_launch_terminal_probe() { return 0; }
    sleep() {
      polls=$((polls + 1))
      case "$polls" in
        1) printf "%s\n" "$$" > "$FM_AFK_STATE/.supervise-daemon.pid" ;;
        2) printf "%s\n" "$OWNER" > "$FM_AFK_STATE/.supervise-daemon.pid" ;;
      esac
    }
    fm_afk_launch_commit_terminal tmux exact-session "" && [ "$polls" -eq 2 ]
  ' _ "$LAUNCH"; then
    pass "readiness waits for the live lock owner to publish its own PID"
  else
    fail "readiness accepted a lock without the matching ready PID"
  fi
  kill "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  rm -rf "$st"
}

unit_readiness_failure_preserves_unconfirmed_record() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-not-ready-unconfirmed.XXXXXX")
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_wait_ready() { return 1; }
    fm_afk_launch_close_terminal() { return 1; }
    fm_afk_launch_terminal_absent() { return 1; }
    ! fm_afk_launch_commit_terminal tmux exact-session ""
  ' _ "$LAUNCH"
  if [ "$(cut -f2 "$st/state/.afk-daemon-terminal" 2>/dev/null || true)" = exact-session ]; then
    pass "readiness failure: unconfirmed terminal retains its reconciliation id"
  else
    fail "readiness failure: unconfirmed terminal lost its reconciliation id"
  fi
  rm -rf "$st"
}

unit_tmux_absence_distinguishes_probe_failure() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-tmux-probe.XXXXXX")
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    tmux() { printf "%s" "can'\''t find session: exact-session" >&2; return 1; }
    export -f tmux
    fm_afk_launch_terminal_absent tmux exact-session || exit 1
    tmux() { printf "%s" "error connecting to /tmp/tmux.sock" >&2; return 1; }
    ! fm_afk_launch_terminal_absent tmux exact-session
  ' _ "$LAUNCH"; then
    pass "tmux absence: clean missing differs from transport probe failure"
  else
    fail "tmux absence: probe failure was treated as confirmed absence"
  fi
  rm -rf "$st"
}

unit_stalled_terminal_probe_releases_launcher_lock() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stalled-terminal.XXXXXX")
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -ec '
    . "$1"
    set -e
    FM_COMPOSER_CLAUDE_READ_MS=600
    fm_afk_launch_start() { fm_afk_launch_commit_terminal tmux exact-session ""; }
    tmux() {
      case "$1" in
        has-session)
          if [ "${PROBE_STALL:-1}" = 1 ]; then sleep 3; return 0; fi
          printf "%s\n" "can'\''t find session: exact-session" >&2
          return 1 ;;
        kill-session)
          [ "$3" = exact-session ] || return 1
          if [ "${PROBE_STALL:-1}" = 0 ]; then
            sleep 1
            : > "$FM_HOME/close-completed"
          fi ;;
        *) return 1 ;;
      esac
    }
    export -f tmux
    if fm_afk_launch_main start; then exit 1; fi
    record=$(cat "$FM_AFK_LAUNCH_RECORD")
    [ "$(cut -f2 <<< "$record")" = exact-session ]
    [ ! -e "$FM_AFK_LAUNCH_LOCK" ]
    if fm_afk_launch_main stop; then exit 1; fi
    [ "$(cat "$FM_AFK_LAUNCH_RECORD")" = "$record" ]
    [ ! -e "$FM_AFK_LAUNCH_LOCK" ]
    PROBE_STALL=0 fm_afk_launch_main stop
    [ ! -e "$FM_AFK_LAUNCH_RECORD" ]
    [ -e "$FM_HOME/close-completed" ]
  ' _ "$LAUNCH"; then
    pass "readiness and stop release the lock after a stalled terminal probe"
  else
    fail "a stalled terminal probe lost the record or blocked lifecycle recovery"
  fi
  rm -rf "$st"
}

unit_readiness_timeout_preserves_live_delivery() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-live-delivery.XXXXXX")
  confirm_posture "$st" || fail "readiness timeout: could not confirm the fixture posture"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=%1 bash -ec '
    . "$1"
    set -e
    FM_COMPOSER_CLAUDE_READ_MS=600
    fm_supervisor_read_binding() { printf "%%1:123:456"; }
    tmux() {
      case "$1" in
        new-session)
          [ -e "$FM_AFK_LAUNCH_STATE/.afk" ] || return 1
          printf "acknowledged wake\n" > "$FM_AFK_LAUNCH_STATE/.subsuper-escalations"
          printf "delivery uncertain\n" > "$FM_AFK_LAUNCH_STATE/.subsuper-escalations.unconfirmed" ;;
        has-session) sleep 3 ;;
        *) return 1 ;;
      esac
    }
    export -f tmux
    if fm_afk_launch_main start; then exit 1; fi
    [ -e "$FM_AFK_LAUNCH_RECORD" ]
    [ ! -e "$FM_AFK_LAUNCH_LOCK" ]
    [ -e "$FM_AFK_LAUNCH_STATE/.afk" ]
    [ "$(cat "$FM_AFK_LAUNCH_STATE/.subsuper-escalations")" = "acknowledged wake" ]
    [ "$(cat "$FM_AFK_LAUNCH_STATE/.subsuper-escalations.unconfirmed")" = "delivery uncertain" ]
  ' _ "$LAUNCH"; then
    pass "readiness timeout preserves the active daemon's delivery state"
  else
    fail "readiness timeout discarded delivery state while the terminal was still recorded"
  fi
  rm -rf "$st"
}

unit_native_lifecycle() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-native.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.subsuper-escalations"
  : > "$st/state/.subsuper-escalations.unconfirmed"
  confirm_posture "$st" || fail "native lifecycle: could not confirm fixture posture"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" start-native >/dev/null 2>&1 \
    && [ "$(cut -f1 "$st/state/.afk-daemon-terminal")" = none ] \
    && [ -e "$st/state/.afk" ] \
    && [ ! -e "$st/state/.subsuper-escalations" ] \
    && [ ! -e "$st/state/.subsuper-escalations.unconfirmed" ]; then
    pass "native lifecycle: launcher owns state with no terminal"
  else
    fail "native lifecycle: state preparation or no-terminal record failed"
  fi
  printf '%s\n' 'acknowledged check awaiting delivery' > "$st/state/.subsuper-escalations"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" start-native >/dev/null 2>&1 \
    && [ "$(cat "$st/state/.subsuper-escalations" 2>/dev/null)" = 'acknowledged check awaiting delivery' ]; then
    pass "native restart: an active session preserves the acknowledged check"
  else
    fail "native restart: cleared the active session's buffer"
  fi
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1
  if [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-daemon-terminal" ]; then
    pass "native lifecycle: uniform stop clears state without closing a terminal"
  else
    fail "native lifecycle: uniform stop retained state"
  fi
  rm -rf "$st"
}

unit_native_entry_preserves_prepared_state() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-native-entry.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.afk"
  : > "$st/state/.subsuper-escalations"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_AFK_STATE_PREPARED=1 bash -c '
    . "$1"
    FM_AFK_DAEMON=/bin/true
    fm_afk_start_main
  ' _ "$START" >/dev/null 2>&1
  if [ -e "$st/state/.afk" ] && [ -e "$st/state/.subsuper-escalations" ]; then
    pass "native entry: launcher-prepared lifecycle state is not rewritten"
  else
    fail "native entry: launcher-prepared lifecycle state was mutated"
  fi
  rm -rf "$st"
}

unit_close_failure_preserves_record() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-close-fail.XXXXXX")
  mkdir -p "$st/state"
  printf 'tmux\texact-session\towned\n' > "$st/state/.afk-daemon-terminal"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_close_terminal() { return 1; }
    fm_afk_launch_terminal_absent() { return 1; }
    ! fm_afk_launch_reconcile
  ' _ "$LAUNCH"
  if [ -e "$st/state/.afk-daemon-terminal" ]; then
    pass "teardown failure: exact terminal record is preserved"
  else
    fail "teardown failure: exact terminal record was discarded"
  fi
  rm -rf "$st"
}

unit_record_publication_atomic() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-record-atomic.XXXXXX")
  mkdir -p "$st/state"
  printf 'tmux\told-session\towned\n' > "$st/state/.afk-daemon-terminal"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    mv() { return 1; }
    ! fm_afk_launch_record_write tmux new-session owned
  ' _ "$LAUNCH" \
    && [ "$(cat "$st/state/.afk-daemon-terminal")" = $'tmux\told-session\towned' ] \
    && ! find "$st/state" -name '.afk-daemon-terminal.pending.*' -print -quit | grep -q .; then
    pass "record publication: failed atomic rename preserves the complete prior record"
  else
    fail "record publication: failed write truncated or replaced the prior record"
  fi
  rm -rf "$st"
}

unit_malformed_record_fails_closed() {
  local st acted
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-record-malformed.XXXXXX")
  mkdir -p "$st/state"
  printf 'tmux\tonly-two-fields\n' > "$st/state/.afk-daemon-terminal"
  acted="$st/acted"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" ACTED="$acted" bash -c '
    . "$1"
    fm_afk_launch_close_terminal() { : > "$ACTED"; }
    ! fm_afk_launch_reconcile
  ' _ "$LAUNCH" \
    && [ ! -e "$acted" ] && [ -e "$st/state/.afk-daemon-terminal" ]; then
    pass "record read: malformed record fails closed without acting on a partial id"
  else
    fail "record read: malformed record was acted on or discarded"
  fi
  rm -rf "$st"
}

unit_stop_malformed_record_fails_closed() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stop-malformed.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.afk"
  printf 'tmux\tonly-two-fields\n' > "$st/state/.afk-daemon-terminal"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    ! fm_afk_launch_stop
  ' _ "$LAUNCH" && [ -e "$st/state/.afk" ] && [ -e "$st/state/.afk-daemon-terminal" ]; then
    pass "stop: malformed terminal record preserves away state and fails closed"
  else
    fail "stop: malformed terminal record cleared protected lifecycle state"
  fi
  rm -rf "$st"
}

unit_tmux_planned_record_and_collision() {
  local st first second
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-tmux-plan.XXXXXX")
  mkdir -p "$st/state"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    tmux() {
      if [ "$1" = new-session ]; then
        [ -s "$FM_AFK_LAUNCH_RECORD" ] || return 9
        printf "%s" "$4" > "$FM_HOME/created-name"
        return 1
      fi
      [ "$1" != kill-session ] || : > "$FM_HOME/killed"
      return 1
    }
    ! fm_afk_launch_create_tmux %11 %11:123:456
  ' _ "$LAUNCH" && [ ! -e "$st/state/.afk-daemon-terminal" ] && [ ! -e "$st/killed" ]; then
    pass "tmux launch: planned exact target is recorded before creation and removed on failure"
  else
    fail "tmux launch: creation began before exact target publication"
  fi
  first=$(cat "$st/created-name")
  rm -rf "$st"

  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-tmux-unique.XXXXXX")
  mkdir -p "$st/state"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    tmux() {
      [ "$1" != new-session ] || { printf "%s" "$4" > "$FM_HOME/created-name"; return 1; }
      [ "$1" != kill-session ] || : > "$FM_HOME/killed"
      return 1
    }
    ! fm_afk_launch_create_tmux %11 %11:123:456
  ' _ "$LAUNCH" && [ ! -e "$st/killed" ]; then
    second=$(cat "$st/created-name")
    if [ "$first" != "$second" ]; then
      pass "tmux launch: unique names eliminate collision teardown"
    else
      fail "tmux launch: consecutive launches reused a session name"
    fi
  else
    fail "tmux launch: creation failure attempted session teardown"
  fi
  rm -rf "$st"
}

unit_stop_validates_before_signal() {
  local st sleeper_pid
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stop-validate.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.afk"
  printf 'tmux\tonly-two-fields\n' > "$st/state/.afk-daemon-terminal"
  sleep 30 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  sleeper_pid=$!
  mkdir -p "$st/state/.supervise-daemon.lock"
  printf '%s' "$sleeper_pid" > "$st/state/.supervise-daemon.lock/pid"
  # shellcheck source=/dev/null
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$sleeper_pid" > "$st/state/.supervise-daemon.lock/pid-identity" )
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" "$LAUNCH" stop >/dev/null 2>&1 || true
  if kill -0 "$sleeper_pid" 2>/dev/null && [ -e "$st/state/.afk" ]; then
    pass "stop validation: malformed record causes no daemon or state side effects"
  else
    fail "stop validation: malformed record signaled daemon or cleared state"
  fi
  kill "$sleeper_pid" 2>/dev/null || true
  wait "$sleeper_pid" 2>/dev/null || true
  rm -rf "$st"
}

unit_lock_requires_complete_metadata() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-lock-metadata.XXXXXX")
  mkdir -p "$st/state"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_timed() { return 1; }
    ! fm_afk_launch_lock_acquire
  ' _ "$LAUNCH" && [ ! -e "$st/state/.afk-launch.lock" ]; then
    pass "launcher lock: incomplete metadata fails acquisition and releases lock"
  else
    fail "launcher lock: incomplete metadata was accepted"
  fi
  rm -rf "$st"
}

unit_stop_surfaces_afk_removal_failure() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stop-remove.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.afk"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    rm() { local last=${!#}; [ "$last" != "$FM_AFK_LAUNCH_STATE/.afk" ]; }
    ! fm_afk_launch_stop
  ' _ "$LAUNCH"; then
    pass "stop state: away-flag removal failure is surfaced"
  else
    fail "stop state: away-flag removal failure reported success"
  fi
  rm -rf "$st"
}

unit_stop_confirms_daemon_exit() {
  local st daemon_pid
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-stop-live.XXXXXX")
  mkdir -p "$st/state/.supervise-daemon.lock"
  : > "$st/state/.afk"
  printf 'none\t-\tnative\n' > "$st/state/.afk-daemon-terminal"
  bash -c 'trap "" TERM; while :; do sleep 1; done' &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  daemon_pid=$!
  printf '%s' "$daemon_pid" > "$st/state/.supervise-daemon.lock/pid"
  # shellcheck source=/dev/null
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$daemon_pid" > "$st/state/.supervise-daemon.lock/pid-identity" )
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    seq() { printf "1\n"; }
    sleep() { :; }
    kill() {
      command kill "$@"
      if [ "$1" = -TERM ]; then
        rm -rf "$FM_AFK_LAUNCH_STATE/.supervise-daemon.lock"
      fi
    }
    ! fm_afk_launch_stop
  ' _ "$LAUNCH" && kill -0 "$daemon_pid" 2>/dev/null \
    && [ ! -e "$st/state/.supervise-daemon.lock" ] \
    && [ -e "$st/state/.afk" ] && [ -e "$st/state/.afk-daemon-terminal" ]; then
    pass "stop liveness: captured live daemon preserves lifecycle state after lock release"
  else
    fail "stop liveness: lock release was mistaken for captured daemon exit"
  fi
  kill -KILL "$daemon_pid" 2>/dev/null || true
  wait "$daemon_pid" 2>/dev/null || true
  rm -rf "$st"
}

unit_refresh_validates_record() {
  local st daemon_pid
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-refresh-record.XXXXXX")
  mkdir -p "$st/state/.supervise-daemon.lock"
  printf 'tmux\tonly-two-fields\n' > "$st/state/.afk-daemon-terminal"
  sleep 30 &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  daemon_pid=$!
  printf '%s' "$daemon_pid" > "$st/state/.supervise-daemon.lock/pid"
  # shellcheck source=/dev/null
  ( . "$ROOT/bin/fm-wake-lib.sh"; fm_pid_identity "$daemon_pid" > "$st/state/.supervise-daemon.lock/pid-identity" )
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" FM_SUPERVISOR_TARGET=unused \
    FM_SUPERVISOR_BACKEND=tmux bash -c '
      . "$1"
      ! fm_afk_launch_start && ! fm_afk_launch_start_native
    ' _ "$LAUNCH" && [ ! -e "$st/state/.afk" ]; then
    pass "refresh record: malformed terminal identity fails closed"
  else
    fail "refresh record: malformed terminal identity was accepted"
  fi
  kill "$daemon_pid" 2>/dev/null || true
  wait "$daemon_pid" 2>/dev/null || true
  rm -rf "$st"
}

unit_clear_failure_aborts_entry() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-clear-fail.XXXXXX")
  mkdir -p "$st/state"
  : > "$st/state/.subsuper-escalations"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_reconcile() { return 0; }
    fm_afk_clear_stale_artifacts() { return 1; }
    ! fm_afk_launch_start_native
  ' _ "$LAUNCH" && [ ! -e "$st/state/.afk" ] && [ -e "$st/state/.subsuper-escalations" ]; then
    pass "clear failure: native entry aborts and restores prior state"
  else
    fail "clear failure: native entry proceeded or lost prior state"
  fi
  rm -rf "$st"
}

unit_confirmed_absence_succeeds() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-confirmed-absent.XXXXXX")
  mkdir -p "$st/state"
  printf 'tmux\texact-session\towned\n' > "$st/state/.afk-daemon-terminal"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_close_terminal() { return 1; }
    fm_afk_launch_terminal_absent() { return 0; }
    fm_afk_launch_reconcile
  ' _ "$LAUNCH" && [ ! -e "$st/state/.afk-daemon-terminal" ]; then
    pass "confirmed absence: cleanup succeeds and removes the stale record"
  else
    fail "confirmed absence: close error incorrectly failed reconciliation"
  fi
  rm -rf "$st"
}

unit_timed_verification_arguments_stay_private() {
  local st secret
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-private-verification.XXXXXX")
  mkdir -p "$st/state" "$st/bin"
  cat > "$st/bin/timeout" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$FM_TEST_TIMEOUT_ARGV"
[ "$1 $2" = '-s KILL' ] || exit 1
shift 3
exec "$@"
SH
  chmod +x "$st/bin/timeout"
  secret=$'PRIVATE-VERIFICATION-FIXTURE\nsecond line\\\n'
  printf '%s\0' '' "$secret" '' > "$st/expected"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" PATH="$st/bin:$PATH" \
    FM_TEST_TIMEOUT_ARGV="$st/argv" FM_TIMEOUT_MECHANISM_OVERRIDE='' bash -c '
      . "$1"
      fm_backend_run_timed 1000 printf "%s\0" "" "$2" "" > "$3/backend" &&
        fm_afk_launch_timed printf "%s\0" "" "$2" "" > "$3/launcher"
    ' _ "$LAUNCH" "$secret" "$st" && [ -s "$st/argv" ] \
      && cmp -s "$st/expected" "$st/backend" && cmp -s "$st/expected" "$st/launcher" \
      && ! grep -Fq 'PRIVATE-VERIFICATION-FIXTURE' "$st/argv"; then
    pass 'timed backend and launcher reads keep exact input out of the timeout process arguments'
  else
    fail 'timed backend or launcher reads lost input or exposed it in process arguments'
  fi
  rm -rf "$st"
}

unit_restore_keeps_wedge_report_private() {
  local st backup marker mode
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-wedge-restore.XXXXXX")
  mkdir -p "$st/state"
  backup=$(mktemp -d "$st/state/.afk-launch-backup.XXXXXX")
  marker=.subsuper-inject-wedged
  printf 'private wake retained during a wedge\n' > "$backup/$marker"
  chmod 644 "$backup/$marker"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    umask 022
    . "$1"
    fm_afk_launch_restore_backup "$2" 0
  ' _ "$LAUNCH" "$backup" && [ "$(cat "$st/state/$marker")" = 'private wake retained during a wedge' ]; then
    mode=$(stat -c %a "$st/state/$marker" 2>/dev/null || stat -f %Lp "$st/state/$marker")
    if [ "$mode" = 600 ]; then
      pass 'rollback restores a legacy wedge report at mode 0600'
    else
      fail "rollback restored a wedge report at mode $mode"
    fi
  else
    fail 'rollback did not restore the wedge report'
  fi
  rm -rf "$st"
}

unit_incomplete_restore_retains_backup() {
  local st backup
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-restore-fail.XXXXXX")
  mkdir -p "$st/state"
  backup=$(mktemp -d "$st/state/.afk-launch-backup.XXXXXX")
  printf 'prior\n' > "$backup/.afk"
  if FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    cp() { return 1; }
    ! fm_afk_launch_restore_backup "$2" 1
  ' _ "$LAUNCH" "$backup" && [ -d "$backup" ] && [ -e "$backup/.afk" ]; then
    pass "rollback restore: incomplete restoration retains its recovery backup"
  else
    fail "rollback restore: incomplete restoration discarded its backup"
  fi
  rm -rf "$st"
}

unit_flag_write_failure_aborts() {
  local st
  st=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-flag-fail.XXXXXX")
  mkdir -p "$st/state"
  FM_HOME="$st" FM_STATE_OVERRIDE="$st/state" bash -c '
    . "$1"
    fm_afk_launch_flag_write() { return 1; }
    ! fm_afk_launch_start_native
  ' _ "$LAUNCH"
  if [ ! -e "$st/state/.afk" ] && [ ! -e "$st/state/.afk-daemon-terminal" ]; then
    pass "flag failure: lifecycle aborts without active state"
  else
    fail "flag failure: lifecycle reported active state"
  fi
  rm -rf "$st"
}

# ---------------------------------------------------------------------------
# E2E herdr: topology invariant.
# ---------------------------------------------------------------------------
e2e_herdr() {
  command -v herdr >/dev/null 2>&1 || { echo "skip: herdr not found (herdr e2e)"; return 0; }
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (herdr e2e)"; return 0; }
  # shellcheck source=tests/herdr-test-safety.sh
  . "$ROOT/tests/herdr-test-safety.sh"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"

  local SESSION home_tmp cap_ws cap_tab cap_pane target
  local before during after ws_before ws_during ws_after out dtgt dtab
  SESSION="fm-lab-afk-launch-e2e-$$"
  export HERDR_SESSION="$SESSION"
  home_tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-e2e-home.XXXXXX")
  E2E_HERDR_CLEANUP() {
    # shellcheck disable=SC2031 # Cleanup reads the caller's resolved target; it does not reassign it.
    FM_HOME="$home_tmp" FM_STATE_OVERRIDE="$home_tmp/state" \
      FM_SUPERVISOR_TARGET="$target" FM_SUPERVISOR_BACKEND=herdr "$LAUNCH" stop >/dev/null 2>&1 || true
    herdr_safe_stop_and_delete "$SESSION" >/dev/null 2>&1 || true
    rm -rf "$home_tmp" 2>/dev/null || true
  }
  fm_herdr_lab_prepare "$SESSION" || { fail "herdr e2e: could not prepare isolated lab session"; return 0; }
  fm_backend_source herdr || { E2E_HERDR_CLEANUP; fail "herdr e2e: fm_backend_source herdr failed"; return 0; }
  fm_backend_herdr_server_ensure "$SESSION" || { E2E_HERDR_CLEANUP; fail "herdr e2e: lab server did not start"; return 0; }

  out=$(fm_backend_herdr_cli "$SESSION" workspace create --cwd "$ROOT" --label captain --no-focus 2>/dev/null)
  cap_ws=$(printf '%s' "$out" | jq -r '.result.workspace.workspace_id // empty')
  cap_tab=$(printf '%s' "$out" | jq -r '.result.tab.tab_id // empty')
  cap_pane=$(printf '%s' "$out" | jq -r '.result.root_pane.pane_id // empty')
  if [ -z "$cap_ws" ] || [ -z "$cap_pane" ]; then E2E_HERDR_CLEANUP; fail "herdr e2e: could not create captain workspace"; return 0; fi
  target="$SESSION:$cap_pane"
  confirm_posture "$home_tmp" || fail "herdr e2e: could not confirm fixture posture"
  before=$(fm_backend_herdr_cli "$SESSION" pane list --workspace "$cap_ws" 2>/dev/null | jq --arg t "$cap_tab" '[.result.panes[]?|select(.tab_id==$t)]|length')
  ws_before=$(fm_backend_herdr_cli "$SESSION" workspace list 2>/dev/null | jq '[.result.workspaces[]?]|length')

  FM_HOME="$home_tmp" FM_STATE_OVERRIDE="$home_tmp/state" \
    FM_SUPERVISOR_TARGET="$target" FM_SUPERVISOR_BACKEND=herdr \
    "$LAUNCH" start >/dev/null 2>&1

  during=$(fm_backend_herdr_cli "$SESSION" pane list --workspace "$cap_ws" 2>/dev/null | jq --arg t "$cap_tab" '[.result.panes[]?|select(.tab_id==$t)]|length')
  ws_during=$(fm_backend_herdr_cli "$SESSION" workspace list 2>/dev/null | jq '[.result.workspaces[]?]|length')
  dtgt=$(cut -f2 "$home_tmp/state/.afk-daemon-terminal" 2>/dev/null || true)
  dtab=$(fm_backend_herdr_cli "$SESSION" pane get "${dtgt#*:}" 2>/dev/null | jq -r '.result.pane.tab_id // empty')

  if [ "$before" = "$during" ]; then pass "herdr e2e: captain tab pane count unchanged after start (no split)"; else fail "herdr e2e: captain tab pane count changed ($before -> $during)"; fi
  if [ "$ws_during" -gt "$ws_before" ]; then pass "herdr e2e: daemon launched in a separate non-visible workspace"; else fail "herdr e2e: no separate daemon workspace created"; fi
  if [ -n "$dtab" ] && [ "$dtab" != "$cap_tab" ]; then pass "herdr e2e: daemon pane is NOT in the captain's tab"; else fail "herdr e2e: daemon pane shares the captain tab ($dtab)"; fi
  case "$dtgt" in "$SESSION":*) pass "herdr e2e: daemon terminal scoped to the lab session" ;; *) fail "herdr e2e: daemon terminal not in the lab session ($dtgt)" ;; esac

  FM_HOME="$home_tmp" FM_STATE_OVERRIDE="$home_tmp/state" \
    FM_SUPERVISOR_TARGET="$target" FM_SUPERVISOR_BACKEND=herdr "$LAUNCH" stop >/dev/null 2>&1

  after=$(fm_backend_herdr_cli "$SESSION" pane list --workspace "$cap_ws" 2>/dev/null | jq --arg t "$cap_tab" '[.result.panes[]?|select(.tab_id==$t)]|length')
  ws_after=$(fm_backend_herdr_cli "$SESSION" workspace list 2>/dev/null | jq '[.result.workspaces[]?]|length')
  if [ "$after" = "$before" ]; then pass "herdr e2e: captain tab pane count restored after stop"; else fail "herdr e2e: captain tab pane count not restored ($before -> $after)"; fi
  if [ "$ws_after" = "$ws_before" ]; then pass "herdr e2e: daemon workspace removed by exact id on stop"; else fail "herdr e2e: daemon workspace leaked ($ws_before -> $ws_after)"; fi
  if [ ! -e "$home_tmp/state/.afk-daemon-terminal" ] && [ ! -e "$home_tmp/state/.afk" ]; then pass "herdr e2e: record + .afk cleared on stop"; else fail "herdr e2e: record or .afk not cleared"; fi

  E2E_HERDR_CLEANUP
}

# ---------------------------------------------------------------------------
# E2E tmux: topology invariant (captain window untouched; daemon in a separate
# detached session).
# ---------------------------------------------------------------------------
e2e_tmux() {
  command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found (tmux e2e)"; return 0; }
  local cap_session home_tmp cap_pane before during after rec
  cap_session="fm-afk-launch-cap-$$"
  home_tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-tmux-home.XXXXXX")
  tmux new-session -d -s "$cap_session" 2>/dev/null || { fail "tmux e2e: could not create captain session"; rm -rf "$home_tmp"; return 0; }
  TRACK_TMUX_SESSIONS="$TRACK_TMUX_SESSIONS $cap_session"
  cap_pane=$(tmux display-message -p -t "$cap_session" '#{pane_id}')
  confirm_posture "$home_tmp" || fail "tmux e2e: could not confirm fixture posture"
  before=$(tmux list-panes -t "$cap_session" | wc -l | tr -d ' ')

  FM_HOME="$home_tmp" FM_STATE_OVERRIDE="$home_tmp/state" \
    FM_SUPERVISOR_TARGET="$cap_pane" FM_SUPERVISOR_BACKEND=tmux \
    "$LAUNCH" start >/dev/null 2>&1

  during=$(tmux list-panes -t "$cap_session" | wc -l | tr -d ' ')
  rec=$(cut -f2 "$home_tmp/state/.afk-daemon-terminal" 2>/dev/null || true)
  TRACK_TMUX_SESSIONS="$TRACK_TMUX_SESSIONS $rec"
  if [ "$before" = "$during" ]; then pass "tmux e2e: captain window pane count unchanged after start (no split-window)"; else fail "tmux e2e: captain window pane count changed ($before -> $during)"; fi
  if [ -n "$rec" ] && tmux has-session -t "$rec" 2>/dev/null && [ "$rec" != "$cap_session" ]; then pass "tmux e2e: daemon launched in a separate detached session"; else fail "tmux e2e: no separate daemon session ($rec)"; fi

  FM_HOME="$home_tmp" FM_STATE_OVERRIDE="$home_tmp/state" \
    FM_SUPERVISOR_TARGET="$cap_pane" FM_SUPERVISOR_BACKEND=tmux "$LAUNCH" stop >/dev/null 2>&1

  after=$(tmux list-panes -t "$cap_session" | wc -l | tr -d ' ')
  if [ "$after" = "$before" ]; then pass "tmux e2e: captain window pane count unchanged after stop"; else fail "tmux e2e: captain window changed ($before -> $after)"; fi
  if [ -n "$rec" ] && ! tmux has-session -t "$rec" 2>/dev/null; then pass "tmux e2e: daemon session killed by exact id on stop"; else fail "tmux e2e: daemon session leaked ($rec)"; fi
  if [ ! -e "$home_tmp/state/.afk-daemon-terminal" ] && [ ! -e "$home_tmp/state/.afk" ]; then pass "tmux e2e: record + .afk cleared on stop"; else fail "tmux e2e: record or .afk not cleared"; fi

  tmux kill-session -t "$cap_session" 2>/dev/null || true
  rm -rf "$home_tmp" 2>/dev/null || true
}

unit_clear_stale
unit_away_drain_with_and_without_launch_ownership() {
  local home mode out
  for mode in legacy launch-v1; do
    home=$(mktemp -d "${TMPDIR:-/tmp}/fm-afk-wake.XXXXXX")
    mkdir -p "$home/config" "$home/state"
    if [ "$mode" = launch-v1 ]; then
      printf 'launch-v1\n' > "$home/config/session-lock-owner"
    fi
    confirm_posture "$home" || fail "$mode away wake fixture could not confirm posture"
    # shellcheck disable=SC2016
    if out=$(FM_HOME="$home" FM_TEST_BIN="$ROOT/bin" FM_TEST_MODE="$mode" \
      "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
        if [ "$FM_TEST_MODE" = launch-v1 ]; then "$FM_TEST_BIN/fm-lock.sh"; fi
        "$FM_TEST_BIN/fm-afk-launch.sh" start-native
        . "$FM_TEST_BIN/fm-wake-lib.sh"
        fm_wake_append check fixture "fixture wake delegated to away"
        (
          . "$FM_TEST_BIN/fm-session-lock-lib.sh"
          fm_session_owner_clear
          "$FM_TEST_BIN/fm-branch-outcome.sh" list
          if [ "$FM_TEST_MODE" = launch-v1 ]; then
            if "$FM_TEST_BIN/fm-wake-drain.sh"; then exit 4; fi
          fi
          . "$FM_TEST_BIN/fm-supervise-daemon.sh"
          lock="$STATE/.supervise-daemon.lock"
          fm_lock_try_acquire "$lock"
          printf -v cleanup "fm_lock_release %q" "$lock"
          trap "$cleanup" EXIT
          fm_current_pid daemon_pid
          fm_pid_identity "$daemon_pid" > "$lock/pid-identity"
          handle_wake() { printf "%s\n" "$1" > "$FM_HOME/classified"; }
          handle_durable_wakes "missing wake payload" "$STATE"
        )
        test "$(cat "$FM_HOME/classified")" = "fixture wake delegated to away"
        test ! -s "$STATE/.wake-queue"
      ' 2>&1); then
      pass "$mode away entry delegates wake presentation and acknowledgement"
    else
      fail "$mode away entry could not classify and acknowledge a wake: $out"
    fi
    rm -rf "$home"
  done
}

unit_propose_confirm_records_the_posture_without_a_daemon
if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  unit_away_drain_with_and_without_launch_ownership
fi
unit_pi_never_launches_the_daemon
unit_herdr_cursor_away_launch_refused
unit_daemon_entry_requires_confirmation
unit_failed_daemon_launch_preserves_confirmed_record
unit_stop_archives_the_record_last
unit_relative_paths_are_absolute_before_daemon_launch
unit_detached_launch_carries_selected_target
unit_fresh_vs_refresh
unit_stop_ordering
unit_stop_rejects_reused_pid
unit_failed_start_rolls_back_state
unit_concurrent_start_serialized
unit_lock_initialization_grace
unit_slow_launcher_identity_serializes_start_and_stop
unit_signal_exits_with_lock_cleanup
unit_herdr_partial_create_recovery
unit_herdr_error_with_exact_ids_closes_exact
unit_herdr_run_failure_preserves_unconfirmed_record
unit_record_failure_closes_terminal
unit_readiness_failure_rolls_back_terminal
unit_readiness_requires_matching_pid
unit_readiness_failure_preserves_unconfirmed_record
unit_tmux_absence_distinguishes_probe_failure
unit_stalled_terminal_probe_releases_launcher_lock
unit_readiness_timeout_preserves_live_delivery
unit_native_lifecycle
unit_native_entry_preserves_prepared_state
unit_close_failure_preserves_record
unit_record_publication_atomic
unit_malformed_record_fails_closed
unit_stop_malformed_record_fails_closed
unit_tmux_planned_record_and_collision
unit_stop_validates_before_signal
unit_lock_requires_complete_metadata
unit_stop_surfaces_afk_removal_failure
unit_stop_confirms_daemon_exit
unit_refresh_validates_record
unit_clear_failure_aborts_entry
unit_confirmed_absence_succeeds
unit_timed_verification_arguments_stay_private
unit_restore_keeps_wedge_report_private
unit_incomplete_restore_retains_backup
unit_flag_write_failure_aborts
e2e_herdr
e2e_tmux

[ "$FAILED" -eq 0 ] || exit 1
