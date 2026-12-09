#!/usr/bin/env bash
# tests/fm-secondmate-liveness.test.sh - the session-start secondmate liveness
# guarantee owned by bin/fm-backend.sh's detailed fm_backend_agent_state and
# bin/fm-bootstrap.sh's secondmate_liveness_sweep that acts on it.
#
# The gap under test (AGENTS.md "Session start"; evidence 2026-07-07): a
# secondmate agent that has exited leaves its backend endpoint alive as a bare
# shell. fm_backend_target_exists only checks pane PRESENCE, so it reports
# that shell "alive"; recovery only respawns endpoints reported dead, and the
# watcher deliberately exempts secondmates from stale-pane detection (an idle
# secondmate pane is healthy by design). A dead-shell secondmate was therefore
# invisible to every existing check and sat dead indefinitely.
#
# The guarantees under test:
#   - fm_backend_agent_state is the detailed owner that distinguishes alive,
#     dead, missing, ambiguous, unreadable, and unverified.
#   - The tmux classifier returns missing only after a readable session
#     inventory omits the exact window, regardless of display-message fallback.
#   - The Herdr classifier preserves the proven husk mapping while separating a
#     missing pane from an existing agent-less pane.
#   - fm_backend_agent_alive preserves the older three-state compatibility view.
#   - bin/fm-bootstrap.sh's secondmate_liveness_sweep recovers only dead or
#     missing endpoints, keeps successful recovery and already-live results
#     silent by default, and reports ambiguous and unreadable targets distinctly.
#   - A failed relaunch's liveness line names the refusal that stopped spawn,
#     never an earlier best-effort warning such as a skipped pre-launch sync.
#   - The sweep converges: once a secondmate reads alive, a later run never
#     re-touches it (idempotent by construction, not by remembering what it
#     already did).
#   - The sweep is skipped entirely under FM_BOOTSTRAP_DETECT_ONLY=1 (the
#     read-only session path), matching the other mutating sweeps.
#   - The sweep is naturally scoped to the primary: with no kind=secondmate
#     meta present (a secondmate's own state/ never holds one, since
#     secondmates never spawn secondmates), it is a silent no-op.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/remote-herdr-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/remote-herdr-fixture.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
fm_git_identity fmtest fmtest@example.com

TMP_ROOT=$(fm_test_tmproot fm-secondmate-liveness)

# --- unit level: fm_backend_tmux_agent_state --------------------------------

# make_probe_tmux <dir> <pane_current_command>: a fake tmux whose
# #{pane_current_command} display-message query answers with the fixed value;
# every other subcommand is a silent no-op success.
make_probe_tmux() {
  local dir=$1 comm=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    for a in "\$@"; do case "\$a" in *pane_current_command*) printf '%s\n' '$comm'; exit 0 ;; esac; done
    exit 0 ;;
  list-windows)
    case "\$*" in
      *window_id*) printf '%s\n' '@1 sess:win' | fm_fake_tmux_window_ids "\$@" ;;
      *) printf '%s\n' win ;;
    esac ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# make_failed_probe_tmux <dir> <inventory>: missing and present fail the pane
# read, while unreadable returns a misleading fallback node process but fails
# the inventory that must be authoritative.
make_failed_probe_tmux() {
  local dir=$1 inventory=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    [ '$inventory' = unreadable ] && { printf '%s\n' node; exit 0; }
    exit 1
    ;;
  list-windows)
    case '$inventory' in
      missing) name=main ;;
      missing-session) printf '%s\n' "can't find session: sess" >&2; exit 1 ;;
      missing-server) printf '%s\n' "no server running on /tmp/tmux-test/default" >&2; exit 1 ;;
      missing-socket) printf '%s\n' "error connecting to /tmp/tmux-test/default (No such file or directory)" >&2; exit 1 ;;
      present) name=fm-sm1 ;;
      *) printf '%s\n' "permission denied" >&2; exit 1 ;;
    esac
    printf '@1 sess:%s\n' "\$name" | fm_fake_tmux_window_ids "\$@"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

test_tmux_agent_state_classifies() {
  local fb out

  for harness in claude codex opencode grok kimi pi pi-signed pi-launcher Pi; do
    fb=$(make_probe_tmux "$TMP_ROOT/tmux-$harness" "$harness")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = alive ] || fail "a live $harness foreground process should classify as alive, got '$out'"
  done

  for shell in zsh bash -zsh; do
    fb=$(make_probe_tmux "$TMP_ROOT/tmux-${shell#-}" "$shell")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = dead ] || fail "a bare $shell foreground process should classify as dead, got '$out'"
  done

  fb=$(make_probe_tmux "$TMP_ROOT/tmux-node" node)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = ambiguous ] || fail "an existing node process should classify as ambiguous, got '$out'"
  [ "$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive tmux sess:win' "$ROOT")" = unknown ] \
    || fail "the compatibility view must keep an existing node process unknown"

  fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-missing" missing)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
  [ "$out" = missing ] || fail "a readable inventory omitting the target should classify as missing, got '$out'"
  [ "$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive tmux sess:fm-sm1' "$ROOT")" = dead ] \
    || fail "the compatibility view should treat an authoritatively missing target as dead"

  for inventory in present unreadable; do
    fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-$inventory" "$inventory")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
    [ "$out" = unreadable ] || fail "a $inventory inventory case should stay unreadable, got '$out'"
  done

  for inventory in missing-session missing-server missing-socket; do
    fb=$(make_failed_probe_tmux "$TMP_ROOT/tmux-$inventory" "$inventory")
    out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:fm-sm1' "$ROOT")
    [ "$out" = missing ] || fail "a confirmed $inventory inventory failure should classify as missing, got '$out'"
  done

  pass "fm_backend_tmux_agent_state: separates live, dead, missing, ambiguous, and unreadable"
}

test_tmux_liveness_rejects_malformed_targets_before_probe() {
  local fakebin marker probe target out
  fakebin=$(fm_fakebin "$TMP_ROOT/tmux-malformed")
  marker="$TMP_ROOT/tmux-malformed-called"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf 'called\n' > "$FM_TEST_TMUX_MARKER"
printf 'bash\n'
SH
  chmod +x "$fakebin/tmux"

  for probe in fm_backend_agent_state fm_backend_endpoint_state; do
    for target in sess sess: :win sess:win:extra; do
      out=$(PATH="$fakebin:$BASE_PATH" FM_TEST_TMUX_MARKER="$marker" \
        bash -c '. "$0/bin/fm-backend.sh"; "$1" tmux "$2"' "$ROOT" "$probe" "$target")
      [ "$out" = unreadable ] || fail "$probe should classify malformed target '$target' as unreadable, got '$out'"
      [ ! -e "$marker" ] || fail "$probe invoked tmux for malformed target '$target'"
    done
  done

  pass "tmux liveness probes reject malformed targets before invoking tmux"
}

# --- unit level: fm_backend_herdr_agent_state -------------------------------

test_herdr_agent_state_preserves_husk_classifier() {
  local pane_state expected out

  for row in 'dead missing' 'no-agent dead' 'live alive' 'unknown unreadable'; do
    pane_state=${row%% *}
    expected=${row#* }
    out=$(FM_TEST_PANE_STATE="$pane_state" bash -c '. "$0/bin/fm-backend.sh" && fm_backend_source herdr; fm_backend_herdr_pane_agent_state() { printf "%s" "$FM_TEST_PANE_STATE"; }; fm_backend_herdr_server_running_state() { printf "unknown"; }; fm_backend_herdr_agent_state "sess:p1"' "$ROOT")
    [ "$out" = "$expected" ] || fail "Herdr pane state $pane_state should map to $expected, got '$out'"
  done

  out=$(bash -c '. "$0/bin/fm-backend.sh" && fm_backend_source herdr; fm_backend_herdr_agent_state "no-colon-target"' "$ROOT")
  [ "$out" = unreadable ] || fail "an unparseable Herdr target should classify as unreadable, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh" && fm_backend_source herdr; fm_backend_herdr_pane_agent_state() { printf "no-agent"; }; fm_backend_herdr_agent_alive "sess:p1"' "$ROOT")
  [ "$out" = dead ] || fail "the Herdr compatibility view should keep a no-agent husk dead, got '$out'"

  pass "fm_backend_herdr_agent_state: preserves missing/no-agent/live/unknown husk behavior"
}

# --- unit level: the generic dispatchers ------------------------------------

test_agent_state_dispatcher_and_compatibility() {
  local fb out

  fb=$(make_probe_tmux "$TMP_ROOT/dispatch-tmux" claude)
  out=$(PATH="$fb:$BASE_PATH" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = alive ] || fail "detailed dispatcher should route tmux, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source herdr; fm_backend_herdr_pane_agent_state() { printf "live"; }; fm_backend_agent_state herdr sess:p1' "$ROOT")
  [ "$out" = alive ] || fail "detailed dispatcher should route Herdr, got '$out'"

  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state zellij sess:7' "$ROOT")
  [ "$out" = unverified ] || fail "Zellij should remain unverified, got '$out'"
  out=$(bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_alive zellij sess:7' "$ROOT")
  [ "$out" = unknown ] || fail "the compatibility dispatcher should map unverified to unknown, got '$out'"

  pass "fm_backend_agent_state: routes tmux/Herdr and keeps Zellij unverified"
}

# --- sweep level: bin/fm-bootstrap.sh's secondmate_liveness_sweep -----------

# make_toolchain <dir>: the fixed set of stubs bin/fm-bootstrap.sh's read-only
# diagnostics need to stay quiet (mirrors tests/fm-secondmate-sync.test.sh's
# make_fake_toolchain), MINUS tmux - callers add their own controllable tmux.
make_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi pi-signed
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.72.0 (fake)'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "--version ") printf '%s\n' '0.2.4' ;;
  "update --help") printf '%s\n' 'usage: tasks-axi update <id> [flags]' '  --archive-body' ;;
  "mv --help") printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
esac
exit 0
SH
  chmod +x "$fakebin/tasks-axi"
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/quota-axi"
  printf '%s\n' "$fakebin"
}

# make_liveness_tmux <dir>: a controllable tmux stub. FM_TEST_PANE_CMD may be
# a foreground command, `missing` (readable inventory omits the window), or
# `unreadable` (both pane and inventory reads fail).
make_liveness_tmux() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_test_track_task_tmps "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_TEST_PANE_CMD:-zsh}
case "${1:-}" in
  -V) printf '%s\n' 'tmux 3.2'; exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_current_command*)
          case "$mode" in
            missing) printf '%s\n' node; exit 0 ;;
            unreadable) exit 1 ;;
            *) printf '%s\n' "$mode"; exit 0 ;;
          esac
          ;;
      esac
    done
    exit 0
    ;;
  list-windows)
    if [[ "$*" = *window_id* ]] && [ -f "$0.windows" ]; then
      fm_fake_tmux_window_ids "$@" < "$0.windows"
      exit 0
    fi
    case "$mode" in
      missing) name=main ;;
      unreadable) exit 1 ;;
      *) [ ! -e "${FM_TMUX_CALL_LOG:?}.killed" ] || exit 0; name=fm-sm1 ;;
    esac
    case "$*" in
      *window_id*) printf '@1 firstmate:%s\n' "$name" | fm_fake_tmux_window_ids "$@" ;;
      *) printf '%s\n' "$name" ;;
    esac
    exit 0
    ;;
  new-window|kill-window)
    printf '%s\n' "$*" >> "${FM_TMUX_CALL_LOG:?}"
    [ "${1:-}" = kill-window ] && : > "${FM_TMUX_CALL_LOG}.killed"
    if [ "${1:-}" = new-window ]; then
      case "${FM_TEST_FAIL_NEW_WINDOW:-0}" in
        1) printf 'errno=EACCES\ncreate window failed: fixture refused new-window\n\n \t\n' >&2; exit 1 ;;
        silent) exit 1 ;;
      esac
      rm -f "${FM_TMUX_CALL_LOG}.killed"
      fm_fake_tmux_new_window "$0.windows" @1 "$@"
    else
      rm -f "$0.windows"
    fi
    exit 0
    ;;
  send-keys)
    if [ "${FM_TEST_FAIL_LAUNCH:-0}" = 1 ]; then
      for a in "$@"; do
        if [ "$a" = -l ]; then
          printf '%s\n' 'error: fixture rejected launch text' 'error: fixture could not restore terminal state' >&2
          exit 1
        fi
      done
    fi
    ;;
  has-session) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# new_world <name>: a scratch firstmate HOME (state/, watcher beacon, pinned
# harness) with no kind=secondmate meta yet. FM_ROOT is left to resolve
# naturally to the real checkout under test ($ROOT), exactly as production
# always has it - this sweep's own fm-spawn.sh invocation resolves the
# secondmate harness through $FM_ROOT/bin/fm-harness.sh, which only exists in
# the real tree. The harness is pinned because ambient own-harness detection is
# environment-dependent: interactive harness sessions expose markers or parent
# process names, while a plain pipeline shell can fall through to "unknown",
# which has no fm-spawn.sh launch template.
new_world() {
  local name=$1 w
  w="$TMP_ROOT/$name"
  mkdir -p "$w/home/state" "$w/home/config"
  touch "$w/home/state/.last-watcher-beat"
  printf 'codex\n' > "$w/home/config/crew-harness"
  printf '%s\n' "$w"
}

# add_sm_home <w> <id> <window>: a plain (non-git) secondmate home - the
# probe/respawn machinery under test never requires the home to be a real
# worktree; a non-git home just makes the unrelated fast-forward sweep log a
# harmless "not a git repo" skip.
add_sm_home() {
  local w=$1 id=$2 window=$3 harness=${4:-claude}
  local home="$w/$id"
  mkdir -p "$home/bin" "$home/data" "$home/state" "$home/config" "$home/projects"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf 'charter\n' > "$home/data/charter.md"
  {
    printf 'window=%s\n' "$window"
    printf 'kind=secondmate\n'
    printf 'harness=%s\n' "$harness"
    printf 'home=%s\n' "$home"
  } > "$w/home/state/$id.meta"
}

run_bootstrap() {  # <fakebin> <home> <pane-cmd> <call-log> [extra env...] -> stdout
  local fb=$1 home=$2 cmd=$3 log=$4; shift 4
  PATH="$fb:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$home" \
    FM_TEST_PANE_CMD="$cmd" FM_TMUX_CALL_LOG="$log" \
    env "$@" "$ROOT/bin/fm-bootstrap.sh" 2>&1
}

test_sweep_respawns_confirmed_dead_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-dead)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawned" \
    "a successfully respawned secondmate should be handled silently"
  assert_contains "$(cat "$log")" "kill-window -t =firstmate:=fm-sm1" \
    "the stale endpoint must be killed before respawn (tmux refuses a same-named window over a live one)"
  assert_contains "$(cat "$log")" "new-window" \
    "a confirmed-dead secondmate should actually be relaunched"
  pass "sweep: a confirmed-dead secondmate endpoint is killed and respawned"
}

test_sweep_leaves_alive_secondmate_untouched() {
  local w fb tmuxfb log out
  w=$(new_world sweep-alive)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: already-live" \
    "an already-live secondmate should be handled silently"
  [ ! -s "$log" ] || fail "an already-live secondmate must never be killed or respawned: $(cat "$log")"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log" FM_BOOTSTRAP_VERBOSE_FACTS=1)
  assert_contains "$out" "BOOTSTRAP_INFO: secondmate sm1 already live (backend=tmux)" \
    "verbose diagnostics should identify the already-live outcome"
  [ ! -s "$log" ] || fail "verbose reporting must not touch an already-live secondmate: $(cat "$log")"
  pass "sweep: an already-live secondmate is untouched and distinguishable in verbose diagnostics"
}

test_sweep_respawns_authoritatively_missing_pi_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-pi)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "a successful missing-window recovery should stay silent by default"
  assert_contains "$(cat "$log")" "new-window" "an authoritatively missing Pi secondmate should be relaunched"
  assert_not_contains "$(cat "$log")" "kill-window" "an absent window should not need a destructive pre-kill"
  pass "sweep: an authoritatively missing Pi secondmate window is relaunched"
}

test_sweep_respawns_authoritatively_missing_pi_signed_secondmate() {
  local w fb tmuxfb log out
  w=$(new_world sweep-missing-pi-signed)
  printf '%s\n' pi-signed > "$w/home/config/secondmate-harness"
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi-signed
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")

  assert_not_contains "$out" "unverified for recovery" \
    "a recorded pi-signed secondmate should be verified for recovery"
  assert_contains "$(cat "$log")" "new-window" \
    "an authoritatively missing pi-signed secondmate should be relaunched"
  assert_not_contains "$(cat "$log")" "kill-window" \
    "an absent pi-signed window should not need a destructive pre-kill"
  pass "sweep: an authoritatively missing pi-signed secondmate window is relaunched"
}

test_sweep_never_acts_on_ambiguous_existing_process() {
  local w fb tmuxfb log out
  w=$(new_world sweep-ambiguous)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" node "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: existing endpoint has ambiguous agent process" \
    "an existing Pi-shaped node process should be reported as ambiguous"
  [ ! -s "$log" ] || fail "an ambiguous existing process must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: an existing ambiguous Pi process prevents duplicate recovery"
}

test_sweep_never_acts_on_transient_unreadability() {
  local w fb tmuxfb log out
  w=$(new_world sweep-unreadable)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" unreadable "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: endpoint probe unreadable" \
    "a transiently unreadable target should be distinguished from an absent one"
  [ ! -s "$log" ] || fail "an unreadable target must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: transient target unreadability never licenses recovery"
}

test_sweep_reports_missing_endpoint_relaunch_failure() {
  local w fb tmuxfb log out raw prefs
  w=$(new_world sweep-missing-failure)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"
  prefs="$w/sm1/data/captain-shared.md"
  printf 'drifted preferences\n' > "$prefs"

  raw=$(PATH="$tmuxfb:$fb:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w/home" \
    FM_TEST_PANE_CMD=missing FM_TMUX_CALL_LOG="$log" FM_SPAWN_NO_GUARD=1 FM_TEST_FAIL_NEW_WINDOW=1 \
    "$ROOT/bin/fm-spawn.sh" sm1 --secondmate 2>&1) && fail "fixture drift: spawn unexpectedly succeeded"
  case "$raw" in
    *"SECONDMATE_SYNC: secondmate home $w/sm1: quarantined data/captain-shared.md drift at "*$'\n'*$'errno=EACCES\ncreate window failed: fixture refused new-window'*) ;;
    *) fail "fixture drift: expected a spawn quarantine advisory before the tmux refusal: $raw" ;;
  esac

  printf 'drifted preferences\n' > "$prefs"
  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_TEST_FAIL_NEW_WINDOW=1)

  assert_absent "$prefs" "fixture drift: inheritance did not quarantine the local preferences"
  assert_equals "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing: create window failed: fixture refused new-window" \
    "$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed')" \
    "a failure with no error: line should report only the final nonblank line"
  assert_not_contains "$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed')" \
    "sync skipped before launch" "a best-effort advisory displaced the actionable refusal"
  pass "sweep: failed relaunch diagnostics distinguish a confidently missing endpoint"
}

test_sweep_reports_exit_status_without_output() {
  local w fb tmuxfb log out
  w=$(new_world sweep-silent-failure)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_SKIP_SECONDMATE_SYNC=1 FM_TEST_FAIL_NEW_WINDOW=silent)

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing: no diagnostic (spawn exit status 1)" \
    "a silent spawn failure should report its exit status"
  pass "sweep: a silent relaunch reports the spawn exit status"
}

test_sweep_reports_home_traversal_failure() {
  local w fb tmuxfb log out line dir context
  w=$(new_world sweep-inaccessible-directory)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  for dir in "$w/sm1" "$w/sm1/projects"; do
    chmod u-x "$dir" || fail "could not remove traversal permission from $dir"
    if (cd "$dir") 2>/dev/null; then
      chmod u+x "$dir"
      printf '%s\n' 'ok - sweep: directory traversal failure # SKIP current user can bypass directory permissions'
      return
    fi
    out=$(LC_ALL=C run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")
    chmod u+x "$dir"

    line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)
    case "$dir" in
      */projects) context='could not resolve secondmate projects directory' ;;
      *) context='could not resolve firstmate home' ;;
    esac
    assert_contains "$line" "error: $context $dir:" "the traversal failure needs an error line so a remote wrapper cannot hide it"
    assert_contains "$line" "cd: $dir: Permission denied" "recovery should report the shell's permission error"
    [ ! -s "$log" ] || fail "recovery acted on the endpoint despite the inaccessible directory $dir"
  done
  pass "sweep: inaccessible secondmate home and projects directories report the permission error"
}

test_sweep_reports_task_temp_creation_failure() {
  local w fb tmuxfb log out line task_tmp real_mkdir cause
  real_mkdir=$(PATH=$BASE_PATH type -P mkdir) || fail "could not locate mkdir on the test PATH"
  w=$(new_world sweep-temp-creation-failure)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  task_tmp="$w/worker-temp"
  mkdir -p "$task_tmp"
  : > "$task_tmp/gotmp"
  if cause=$(LC_ALL=C "$real_mkdir" -- "$task_tmp/gotmp" 2>&1 >/dev/null) || [ -z "$cause" ]; then
    fail "mkdir did not report the blocked Go temp directory"
  fi
  printf 'tasktmp=%s\n' "$task_tmp" >> "$w/home/state/sm1.meta"
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(LC_ALL=C run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")
  line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)

  assert_contains "$line" "respawn failed after recorded endpoint confidently missing: error: $cause" \
    "recovery failure should preserve mkdir's diagnostic"
  pass "sweep: a blocked Go temp directory reports the mkdir error"
}

test_sweep_reports_vanished_brief_directory() {
  local w fb tmuxfb log out line
  w=$(new_world sweep-vanished-brief)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"
  cat > "$fb/dirname" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = "$FM_TEST_VANISH_BRIEF/charter.md" ]; then
  mv "$FM_TEST_VANISH_BRIEF" "$FM_TEST_VANISH_BRIEF.old"
fi
exec /usr/bin/dirname "$@"
SH
  chmod +x "$fb/dirname"

  out=$(LC_ALL=C run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_TEST_VANISH_BRIEF="$w/sm1/data")
  line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)

  assert_present "$w/sm1/data.old/charter.md" "the brief directory was not moved before spawn entered it"
  assert_contains "$line" "error: could not resolve brief directory for $w/sm1/data/charter.md:" \
    "the directory failure needs an error line so a remote launch wrapper cannot hide it"
  assert_contains "$line" "cd: $w/sm1/data: No such file or directory" "the liveness line lost the shell's error"
  [ ! -s "$log" ] || fail "recovery created an endpoint despite the missing brief directory"
  pass "sweep: a brief directory that vanishes during launch reports the underlying directory error"
}

test_traced_spawn_preserves_secondmate_path() {
  local w fb tmuxfb log
  w=$(new_world 'traced spawn')
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  PATH="$tmuxfb:$fb:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w/home" \
    FM_TEST_PANE_CMD=missing FM_TMUX_CALL_LOG="$log" FM_SPAWN_NO_GUARD=1 \
    bash -x "$ROOT/bin/fm-spawn.sh" sm1 --secondmate > "$w/spawn.out" 2> "$w/spawn.trace" \
    || fail "traced secondmate spawn failed: $(tail -n 15 "$w/spawn.trace")"
  assert_equals "$w/sm1" "$(sed -n 's/^home=//p' "$w/home/state/sm1.meta")" \
    "the published home must contain only the resolved path"
  assert_contains "$(cat "$w/spawn.out")" "worktree=$w/sm1" "spawn did not report the resolved secondmate worktree"
  pass "spawn: shell tracing preserves the resolved secondmate path"
}

test_traced_herdr_spawn_reuses_workspace() {
  local w fb jq_bin fixture state log
  jq_bin=$(type -P jq) || fail "jq is required for the Herdr liveness fixture"
  case "$jq_bin" in /*) ;; *) jq_bin="$PWD/$jq_bin" ;; esac
  w=$(new_world 'traced herdr spawn')
  add_sm_home "$w" sm1 fmtest:w1:p9 pi
  printf 'backend=herdr\n' >> "$w/home/state/sm1.meta"
  fb=$(make_toolchain "$w")
  fixture="$w/herdr"
  state="$fixture/state.json"
  log="$fixture/calls.log"
  install_remote_herdr_fixture "$fixture" "$state" "$log" "$fixture/send-fail" "$fixture/socket"
  ln -s "$jq_bin" "$fixture/bin/jq" || fail "could not expose jq to the Herdr liveness fixture"
  jq -n --arg cwd "$w/sm1" '{next:2, tabs:[], typed:{}, working:{}, composer:{},
    workspaces:[{workspace_id:"w1", label:"2ndmate-sm1", cwd:$cwd}]
  }' > "$state" || fail "could not seed the Herdr workspace"

  PATH="$fixture/bin:$fb:$BASE_PATH" TMUX='' HERDR_ENV='' HERDR_PANE_ID='' HERDR_SESSION=fmtest \
    FM_BACKEND=herdr FM_HOME="$w/home" FM_SPAWN_NO_GUARD=1 \
    bash -x "$ROOT/bin/fm-spawn.sh" sm1 --secondmate > "$w/spawn.out" 2> "$w/spawn.trace" \
    || fail "traced Herdr secondmate spawn failed: $(grep '^error:' "$w/spawn.trace" || tail -n 15 "$w/spawn.trace")"

  assert_equals w1 "$(sed -n 's/^herdr_workspace_id=//p' "$w/home/state/sm1.meta")" \
    "the secondmate should retain its existing workspace"
  assert_not_contains "$(cat "$log")" 'workspace create' "spawn created a duplicate workspace"
  jq -e '.tabs | any(.workspace_id == "w1" and .label == "fm-sm1")' "$state" >/dev/null \
    || fail "the secondmate tab should be created in its existing workspace"
  pass "spawn: traced Herdr launch reuses the existing secondmate workspace"
}

test_sweep_reports_state_directory_failure() {
  local mode w fb tmuxfb log state out line real_mkdir cause
  real_mkdir=$(PATH=$BASE_PATH type -P mkdir) || fail "could not locate mkdir on the test PATH"
  for mode in replaced vanished; do
    w=$(new_world "sweep-state-$mode")
    add_sm_home "$w" sm1 firstmate:fm-sm1
    fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
    log="$w/calls.log"; : > "$log"
    state="$w/home/state"
    cat > "$fb/mkdir" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "$#" -eq 2 ] && [ "$1" = -p ] && [ "$2" = "$FM_TEST_STATE" ] &&
  [ -d "$FM_TEST_STATE" ] && grep -q '^new-window ' "$FM_TMUX_CALL_LOG"; then
  mv "$FM_TEST_STATE" "$FM_TEST_STATE.old"
  case "$FM_TEST_STATE_FAILURE" in
    replaced) : > "$FM_TEST_STATE" ;;
    vanished) exit 0 ;;
  esac
fi
exec "$FM_TEST_REAL_MKDIR" "$@"
SH
    chmod +x "$fb/mkdir"

    out=$(LC_ALL=C run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" \
      FM_TEST_REAL_MKDIR="$real_mkdir" FM_TEST_STATE="$state" FM_TEST_STATE_FAILURE="$mode")
    line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)

    assert_present "$state.old/sm1.meta" "the original state directory was not moved during launch"
    case "$mode" in
      replaced)
        if cause=$(LC_ALL=C "$real_mkdir" -p "$state" 2>&1 >/dev/null) || [ -z "$cause" ]; then
          fail "mkdir did not report the replaced state directory"
        fi
        assert_contains "$line" "error: could not create secondmate state directory $state: $cause" \
          "the state creation failure should preserve mkdir's diagnostic on the error line"
        ;;
      vanished)
        assert_contains "$line" "error: could not resolve secondmate state directory $state:" \
          "the state directory resolution failure needs an error line so a remote launch wrapper cannot hide it"
        assert_contains "$line" "cd: $state: No such file or directory" "the liveness line lost the shell's error"
        ;;
    esac
  done
  pass "sweep: a state directory lost during launch reports the underlying mkdir or cd error"
}

test_sweep_reports_retained_temp_root_after_failed_recovery() {
  local w fb tmuxfb log out line meta task_tmp
  w=$(new_world sweep-retained-tasktmp)
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  meta="$w/home/state/sm1.meta"
  task_tmp="$w/worker-temp"
  mkdir -p "$task_tmp/gotmp"
  printf 'saved artifact\n' > "$task_tmp/gotmp/keep"
  printf 'tasktmp=%s\n' "$task_tmp" >> "$meta"
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log" FM_TEST_FAIL_LAUNCH=1)
  line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)

  assert_absent "$meta" "failed recovery should roll back its task record"
  assert_present "$task_tmp/gotmp/keep" "failed recovery removed the reused temp root"
  assert_contains "$line" "confidently missing: error: fixture rejected launch text (error: fixture could not restore terminal state)" \
    "recovery should preserve the launch refusal and the trailing failure context"
  assert_contains "$line" ") (warning: task sm1's temporary directory remains at $task_tmp;" \
    "recovery failure summary omitted the retained temp root"
  pass "sweep: failed recovery reports the launch refusal, context, and retained temp root"
}

test_sweep_names_spawn_error_over_earlier_advisory() {
  local w fb tmuxfb log out line raw
  w=$(new_world 'sweep  spawn-error')
  add_sm_home "$w" sm1 firstmate:fm-sm1 pi
  rm -f "$w/sm1/data/charter.md"
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" missing "$log")
  line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)

  assert_equals "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing: error: task sm1 has no brief at inaccessible data path $w/home/data/sm1/brief.md" \
    "$line" "the liveness line should name spawn's own refusal once"

  raw=$(PATH="$tmuxfb:$fb:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w/home" \
    FM_TEST_PANE_CMD=missing FM_TMUX_CALL_LOG="$log" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" sm1 --secondmate 2>&1) && fail "fixture drift: spawn unexpectedly succeeded"
  case "$raw" in
    *'warning: secondmate sm1 sync skipped before launch: '*$'\n'*'error: task sm1 has no brief'*) ;;
    *) fail "fixture drift: expected a sync advisory before the missing-brief refusal: $raw" ;;
  esac
  pass "sweep: failed relaunch names spawn's error over an earlier advisory"
}

# make_refusing_herdr <world>: a herdr stub whose recorded pane is confidently
# gone and whose tab create refuses with Herdr's own JSON error on stderr
# (the shape herdr 0.9.5 writes), so a Herdr relaunch fails inside the adapter.
make_refusing_herdr() {
  local fb="$1/herdr-fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "status --json") printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n' ;;
  "workspace list") printf '{"result":{"workspaces":[{"workspace_id":"w1","label":"2ndmate-sm1"}]}}\n' ;;
  "tab list") printf '{"result":{"tabs":[]}}\n' ;;
  "pane get") printf '{"error":{"code":"pane_not_found","message":"pane not found"}}\n'; exit 1 ;;
  "tab create")
    printf '{"id":"cli:tab:create","error":{"code":"workspace_not_found","message":"fixture refused tab create"}}\n' >&2
    exit 1 ;;
  *) printf 'unexpected herdr call: %s\n' "$*" >&2; exit 1 ;;
esac
SH
  chmod +x "$fb/herdr"
  printf '%s\n' "$fb"
}

test_sweep_names_herdr_tab_create_refusal_over_earlier_advisory() {
  local w fb herdrfb jq_bin out line raw
  jq_bin=$(type -P jq) || fail "jq is required for the Herdr liveness fixture"
  case "$jq_bin" in /*) ;; *) jq_bin="$PWD/$jq_bin" ;; esac
  w=$(new_world 'sweep herdr-refusal')
  add_sm_home "$w" sm1 fmtest:w1:p9
  printf 'backend=herdr\n' >> "$w/home/state/sm1.meta"
  git -C "$w/sm1" init -q || fail "could not initialize the secondmate fixture repository"
  printf 'claude\n' > "$w/sm1/config/crew-harness"
  git -C "$w/sm1" add -f config/crew-harness || fail "could not track the local harness config"
  mkdir "$w/home/config/cursor-model-allowlist"
  fb=$(make_toolchain "$w"); herdrfb=$(make_refusing_herdr "$w")
  ln -s "$jq_bin" "$herdrfb/jq" || fail "could not expose jq to the Herdr liveness fixture"

  raw=$(PATH="$herdrfb:$fb:$BASE_PATH" TMUX='' HERDR_ENV='' HERDR_PANE_ID='' HERDR_SESSION=fmtest \
    FM_BACKEND=herdr FM_HOME="$w/home" FM_SPAWN_NO_GUARD=1 "$ROOT/bin/fm-spawn.sh" sm1 --secondmate 2>&1) \
    && fail "fixture drift: spawn unexpectedly succeeded"
  assert_contains "$raw" "fm-config-inherit: warning: skipped crew-harness for $w/sm1/config" \
    "fixture should exercise the tracked destination warning"
  assert_contains "$raw" "fm-config-inherit: error: primary source is not a regular file cursor-model-allowlist at $w/home/config/cursor-model-allowlist" \
    "fixture should exercise the failed inheritance diagnostic"

  out=$(PATH="$herdrfb:$fb:$BASE_PATH" TMUX='' HERDR_ENV='' HERDR_PANE_ID='' HERDR_SESSION=fmtest \
    FM_BACKEND=herdr FM_HOME="$w/home" "$ROOT/bin/fm-bootstrap.sh" 2>&1)
  line=$(printf '%s\n' "$out" | grep '^SECONDMATE_LIVENESS: secondmate sm1: respawn failed' || true)

  assert_equals "SECONDMATE_LIVENESS: secondmate sm1: respawn failed after recorded endpoint confidently missing: error: herdr tab create for 'fm-sm1' in workspace w1 (session fmtest) failed: workspace_not_found: fixture refused tab create" \
    "$line" "the liveness line should name Herdr's tab-create refusal"
  pass "sweep: failed Herdr relaunch names the tab-create refusal over inheritance diagnostics"
}

test_sweep_never_acts_on_unverified_harness_dead_reading() {
  local w fb tmuxfb log out
  w=$(new_world sweep-unverified-harness)
  add_sm_home "$w" sm1 firstmate:fm-sm1 custom-agent
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_contains "$out" "SECONDMATE_LIVENESS: secondmate sm1: skipped: recorded harness 'custom-agent' is unverified for recovery" \
    "an unverified harness should not let a dead endpoint become actionable"
  [ ! -s "$log" ] || fail "an unverified harness must never trigger kill or relaunch: $(cat "$log")"
  pass "sweep: an unverified harness blocks recovery with a concrete diagnostic"
}

test_sweep_converges_no_retouch_once_alive() {
  local w fb tmuxfb log out1 out2
  w=$(new_world sweep-idempotent)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  # Round 1: dead -> respawned silently (kill + new-window logged).
  out1=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")
  assert_not_contains "$out1" "SECONDMATE_LIVENESS: secondmate sm1: respawned" "round 1 should handle the successful respawn silently"
  [ -s "$log" ] || fail "round 1 should have logged the kill+respawn window operations"

  # Round 2: the (now-respawned) secondmate is genuinely alive - a second
  # sweep must converge to a pure no-op, not respawn again.
  : > "$log"
  out2=$(run_bootstrap "$tmuxfb:$fb" "$w/home" claude "$log")
  assert_not_contains "$out2" "SECONDMATE_LIVENESS: secondmate sm1: already-live" "round 2 should handle the already-live secondmate silently"
  [ ! -s "$log" ] || fail "round 2 must not re-kill or re-respawn an already-live secondmate: $(cat "$log")"
  pass "sweep: idempotent by construction - a live secondmate is never re-touched on a later run"
}

test_sweep_skipped_under_detect_only() {
  local w fb tmuxfb log out
  w=$(new_world sweep-detect-only)
  add_sm_home "$w" sm1 firstmate:fm-sm1
  mkdir -p "$w/home/config"
  printf 'codex\n' > "$w/home/config/crew-harness"
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log" FM_BOOTSTRAP_DETECT_ONLY=1)

  assert_not_contains "$out" "CREW_HARNESS_OVERRIDE:" \
    "detect-only should keep routine harness facts silent"
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" \
    "the read-only detect-only path must never run the mutating liveness sweep"
  [ ! -s "$log" ] || fail "detect-only must never touch any endpoint: $(cat "$log")"
  pass "sweep: skipped entirely under FM_BOOTSTRAP_DETECT_ONLY=1, exactly like the other mutating sweeps"
}

test_sweep_noop_with_no_secondmate_meta() {
  local w fb tmuxfb log out
  w=$(new_world sweep-no-secondmates)
  # No add_sm_home call: this state/ dir looks exactly like what a
  # secondmate's OWN home always has (secondmates never spawn secondmates),
  # proving the sweep's primary-only scoping falls out naturally.
  fb=$(make_toolchain "$w"); tmuxfb=$(make_liveness_tmux "$w")
  log="$w/calls.log"; : > "$log"

  out=$(run_bootstrap "$tmuxfb:$fb" "$w/home" zsh "$log")

  assert_not_contains "$out" "SECONDMATE_LIVENESS:" \
    "with no kind=secondmate meta present, the sweep must print nothing"
  [ ! -s "$log" ] || fail "with no secondmate meta, no endpoint should ever be touched: $(cat "$log")"
  pass "sweep: a silent no-op with no kind=secondmate meta present (a secondmate home's own natural scoping)"
}

test_herdr_secondmate_home_binding() {
  local expected foreign alias state shape out
  expected="$TMP_ROOT/expected-home"
  foreign="$TMP_ROOT/foreign-home"
  alias="$TMP_ROOT/home-alias"
  mkdir -p "$expected" "$foreign"
  ln -s "$expected" "$alias"
  for state in live no-agent stale-agent; do
    for shape in match alias foreign empty malformed wrong-pane error; do
      out=$(FM_TEST_HOME="$expected" FM_TEST_ALIAS="$alias" FM_TEST_FOREIGN="$foreign" \
        FM_TEST_SHAPE="$shape" FM_TEST_PANE_STATE="$state" bash -c '
          . "$1/bin/fm-backend.sh"
          fm_backend_source herdr
          fm_backend_herdr_pane_agent_state() { printf "%s" "$FM_TEST_PANE_STATE"; }
          fm_backend_herdr_cli() {
            local cwd=$FM_TEST_HOME pane=p1
            case "$FM_TEST_SHAPE" in
              alias) cwd=$FM_TEST_ALIAS ;;
              foreign) cwd=$FM_TEST_FOREIGN ;;
              empty) cwd= ;;
              malformed) printf "not json"; return ;;
              wrong-pane) pane=p2 ;;
              error) printf "{\"error\":{\"code\":\"unavailable\"}}"; return 1 ;;
            esac
            jq -nc --arg cwd "$cwd" --arg pane "$pane" --arg foreground "$FM_TEST_FOREIGN" \
              "{result:{pane:{pane_id:\$pane,cwd:\$cwd,foreground_cwd:\$foreground}}}"
          }
          fm_backend_agent_state herdr sess:p1 "$FM_TEST_HOME"
        ' _ "$ROOT")
      case "$shape" in
        match|alias)
          if [ "$state" = live ]; then
            [ "$out" = alive ] || fail "matching $shape home lost its live agent: $out"
          else
            [ "$out" = dead ] || fail "matching $shape shell should remain recoverable: $out"
          fi
          ;;
        foreign) [ "$out" = missing ] || fail "foreign $state endpoint must be missing, never killed or accepted alive: $out" ;;
        *) [ "$out" = unreadable ] || fail "unreadable $shape identity must preserve endpoint: $out" ;;
      esac
    done
  done
  pass "Herdr home binding: canonical creation cwd owns identity; foreign is missing, unreadable is preserved"
}

test_herdr_secondmate_home_binding
test_tmux_agent_state_classifies
test_tmux_liveness_rejects_malformed_targets_before_probe
test_herdr_agent_state_preserves_husk_classifier
test_agent_state_dispatcher_and_compatibility
test_sweep_respawns_confirmed_dead_secondmate
test_sweep_leaves_alive_secondmate_untouched
test_sweep_respawns_authoritatively_missing_pi_secondmate
test_sweep_respawns_authoritatively_missing_pi_signed_secondmate
test_sweep_never_acts_on_ambiguous_existing_process
test_sweep_never_acts_on_transient_unreadability
test_sweep_reports_missing_endpoint_relaunch_failure
test_sweep_reports_exit_status_without_output
test_sweep_reports_home_traversal_failure
test_sweep_reports_task_temp_creation_failure
test_sweep_reports_vanished_brief_directory
test_traced_spawn_preserves_secondmate_path
test_traced_herdr_spawn_reuses_workspace
test_sweep_reports_state_directory_failure
test_sweep_reports_retained_temp_root_after_failed_recovery
test_sweep_names_spawn_error_over_earlier_advisory
test_sweep_names_herdr_tab_create_refusal_over_earlier_advisory
test_sweep_never_acts_on_unverified_harness_dead_reading
test_sweep_converges_no_retouch_once_alive
test_sweep_skipped_under_detect_only
test_sweep_noop_with_no_secondmate_meta

echo "# all fm-secondmate-liveness tests passed"
