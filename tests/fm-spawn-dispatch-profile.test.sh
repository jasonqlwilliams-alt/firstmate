#!/usr/bin/env bash
# Behavior tests for fm-spawn.sh concrete dispatch profile flags.
#
# These tests drive fm-spawn through meta writing and launch construction with a
# fake tmux pane and a real isolated git worktree. The fake tmux captures the
# literal launch command sent with `tmux send-keys -l`, so assertions pin the
# command firstmate would run without starting any real harness.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
unset FM_CLASSIFY_RESERVED_KEY_PREFIXES

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-dispatch-profile)

make_spawn_pi_probe() {
  local fakebin=$1 tool=$2
  cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --help ]; then
  if [ "${FM_FAKE_PI_VERSION:-0.84.0}" = 0.82.0 ]; then
    printf '%s\n' 'Pi 0.82.0' 'Options: --help'
  else
    printf '%s\n' "Pi ${FM_FAKE_PI_VERSION:-0.84.0}" 'Options: --help --tui-mode <mode>'
  fi
fi
exit 0
SH
  chmod +x "$fakebin/$tool"
}

make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$dir")
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in -k|-s) shift 2 ;; esac
shift
exec "$@"
SH
  cat > "$fakebin/cursor-agent" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --list-models ]; then
  [ "${FM_FAKE_CURSOR_LIST_STATUS:-0}" -eq 0 ] || exit "${FM_FAKE_CURSOR_LIST_STATUS}"
  printf '%b\n' "${FM_FAKE_CURSOR_MODELS:-Available models\ncursor-grok-4.5-high - Grok 4.5 High}"
fi
exit 0
SH
  chmod +x "$fakebin/timeout" "$fakebin/cursor-agent"
  make_spawn_pi_probe "$fakebin" pi
  make_spawn_pi_probe "$fakebin" pi-signed
  printf '%s\n' "$fakebin"
}

make_spawn_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  for id in "$@"; do
    fm_test_spawn_brief "$home" "$id"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog"
}

enable_dispatch_profile() {
  local home=$1
  printf '%s\n' '{"rules":[{"when":"current events","use":{"harness":"grok","model":"grok-4","effort":"high"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}' \
    > "$home/config/crew-dispatch.json"
}

make_seeded_secondmate_home() {
  local home=$1 id=$2
  mkdir -p "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$home/data/charter.md"
}

run_spawn() {
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  : > "$launchlog"
  # CLAUDE_CONFIG_DIR is forwarded onto claude launches by fm-spawn, so pin it
  # explicitly (empty by default) instead of leaking the invoking shell's value,
  # which would make launch assertions depend on the developer's environment.
  # A test opts in to the set case via FM_TEST_CLAUDE_CONFIG_DIR.
  CLAUDE_CONFIG_DIR="${FM_TEST_CLAUDE_CONFIG_DIR:-}" \
    FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PI_VERSION="${FM_TEST_PI_VERSION:-0.84.0}" \
    FM_FAKE_CURSOR_MODELS="${FM_TEST_CURSOR_MODELS:-}" \
    FM_FAKE_CURSOR_LIST_STATUS="${FM_TEST_CURSOR_LIST_STATUS:-0}" \
    GROK_HOME="$home/grok-home" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$@"
}

# Ship spawns carry an explicit delivery contract (AGENTS.md section 7); these
# tests are about profile resolution, so they pass a fixed valid one.
run_ship_spawn() {
  run_spawn "$@" --mode no-mistakes --yolo off
}

read_case_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

assert_meta_profile() {
  local meta=$1 harness=$2 model=$3 effort=$4
  assert_grep "harness=$harness" "$meta" "meta missing harness=$harness"
  assert_grep "model=$model" "$meta" "meta missing model=$model"
  assert_grep "effort=$effort" "$meta" "meta missing effort=$effort"
}

test_no_profile_keeps_claude_profile_defaults() {
  local rec id out status launch
  id=profile-off-z1
  rec=$(make_spawn_case profile-off claude "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn without profile flags should succeed"
  assert_contains "$out" "spawned $id harness=claude" "spawn did not report claude"
  assert_meta_profile "$HOME_DIR/state/$id.meta" claude default default

  launch=$(cat "$LAUNCH_LOG")
  assert_claude_launch "$launch" "$id" --dangerously-skip-permissions
  pass "no --model/--effort records defaults and types the claude launch instructions"
}

test_non_cursor_launch_clears_inherited_cursor_markers() {
  local rec id out status launch
  id=profile-claude-cursor-markers-z1b
  rec=$(make_spawn_case profile-claude-cursor-markers claude "$id")
  read_case_record "$rec"

  out=$(CURSOR_AGENT=1 CURSOR_INVOKED_AS=cursor-agent \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn under Cursor markers should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI" \
    "non-cursor launch must clear both inherited Cursor identity markers"
  pass "non-cursor launches clear inherited Cursor identity markers"
}

test_relative_home_overrides_launch_with_absolute_cross_process_paths() {
  local rec id out status launch home_real
  id=profile-relative-paths-z1b
  rec=$(make_spawn_case profile-relative-paths pi "$id")
  read_case_record "$rec"
  home_real=$(cd "$HOME_DIR" && pwd -P)
  mkdir -p "$CASE_DIR/cdpath/home/state" "$CASE_DIR/cdpath/home/data"
  : > "$LAUNCH_LOG"

  out=$(
    cd "$CASE_DIR" || exit 1
    CDPATH="$CASE_DIR/cdpath" FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE=home/state FM_DATA_OVERRIDE=home/data \
      FM_PROJECTS_OVERRIDE=home/projects FM_CONFIG_OVERRIDE=home/config \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME=home/grok-home PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with relative home overrides should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$home_real/state/$id.pi-ext.ts'" \
    "relative FM_STATE_OVERRIDE leaked into Pi's cross-process extension path"
  assert_contains "$launch" "< '$home_real/data/$id/launch-brief.md'" \
    "relative FM_DATA_OVERRIDE leaked into the cross-process brief path"
  pass "relative home overrides ignore CDPATH and become absolute before spawn launch construction"
}

test_home_defaults_preserve_absolute_or_resolve_relative_paths() {
  local rec relative_id absolute_id out status launch home_real linked_home
  relative_id=profile-relative-home-defaults-z1c
  absolute_id=profile-absolute-home-defaults-z1d
  rec=$(make_spawn_case profile-home-defaults pi "$relative_id" "$absolute_id")
  read_case_record "$rec"
  home_real=$(cd "$HOME_DIR" && pwd -P)

  : > "$LAUNCH_LOG"
  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
      FM_PROJECTS_OVERRIDE=home/projects FM_CONFIG_OVERRIDE=home/config \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME=home/grok-home PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$relative_id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with relative FM_HOME defaults should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$home_real/state/$relative_id.pi-ext.ts'" \
    "relative FM_HOME leaked into Pi's default cross-process extension path"
  assert_contains "$launch" "< '$home_real/data/$relative_id/launch-brief.md'" \
    "relative FM_HOME leaked into the default cross-process brief path"

  linked_home="$CASE_DIR/home-link"
  ln -s "$HOME_DIR" "$linked_home"
  : > "$LAUNCH_LOG"
  out=$(
    FM_ROOT_OVERRIDE='' FM_HOME="$linked_home" \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
      FM_PROJECTS_OVERRIDE="$linked_home/projects" FM_CONFIG_OVERRIDE="$linked_home/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME="$linked_home/grok-home" PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$absolute_id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with absolute symlink-spelled FM_HOME defaults should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$linked_home/state/$absolute_id.pi-ext.ts'" \
    "absolute FM_HOME spelling changed in Pi's default cross-process extension path"
  assert_contains "$launch" "< '$linked_home/data/$absolute_id/launch-brief.md'" \
    "absolute FM_HOME spelling changed in the default cross-process brief path"
  pass "FM_HOME defaults resolve relative paths and preserve absolute spellings"
}

test_absolute_override_spelling_is_preserved_in_launch_paths() {
  local rec id out status launch linked_home
  id=profile-absolute-paths-z1c
  rec=$(make_spawn_case profile-absolute-paths pi "$id")
  read_case_record "$rec"
  linked_home="$CASE_DIR/home-link"
  ln -s "$HOME_DIR" "$linked_home"
  : > "$LAUNCH_LOG"

  out=$(
    FM_ROOT_OVERRIDE='' FM_HOME="$linked_home" \
      FM_STATE_OVERRIDE="$linked_home/state" FM_DATA_OVERRIDE="$linked_home/data" \
      FM_PROJECTS_OVERRIDE="$linked_home/projects" FM_CONFIG_OVERRIDE="$linked_home/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME="$linked_home/grok-home" PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with absolute symlink-spelled overrides should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$linked_home/state/$id.pi-ext.ts'" \
    "absolute FM_STATE_OVERRIDE spelling changed in Pi's cross-process extension path"
  assert_contains "$launch" "< '$linked_home/data/$id/launch-brief.md'" \
    "absolute FM_DATA_OVERRIDE spelling changed in the cross-process brief path"
  pass "absolute override spellings are preserved in spawn launch paths"
}

test_unresolvable_relative_overrides_fail_loudly() {
  local rec id out status
  id=profile-unresolvable-paths-z1d
  rec=$(make_spawn_case profile-unresolvable-paths pi "$id")
  read_case_record "$rec"

  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=missing-home \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 1 "$status" "spawn with an unresolvable relative home should fail"
  assert_contains "$out" "FM_HOME directory cannot be resolved: missing-home" \
    "spawn did not name the unresolvable FM_HOME"

  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE=missing-state FM_DATA_OVERRIDE=home/data \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 1 "$status" "spawn with an unresolvable relative state override should fail"
  assert_contains "$out" "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" \
    "spawn did not name the unresolvable FM_STATE_OVERRIDE"

  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE=home/state FM_DATA_OVERRIDE=missing-data \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 1 "$status" "spawn with an unresolvable relative data override should fail"
  assert_contains "$out" "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" \
    "spawn did not name the unresolvable FM_DATA_OVERRIDE"
  pass "unresolvable relative spawn overrides fail with named diagnostics"
}

test_active_dispatch_profile_requires_explicit_harness_for_ship() {
  local rec id out status
  id=profile-required-ship-z11
  rec=$(make_spawn_case profile-required-ship claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "ship spawn without explicit harness should fail when dispatch profiles are active"
  assert_contains "$out" "config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules" \
    "spawn did not explain the dispatch-profile backstop"
  assert_absent "$HOME_DIR/state/$id.meta" "ship refusal should happen before meta is written"
  pass "active crew-dispatch profile requires an explicit harness for ship spawns"
}

test_active_dispatch_profile_requires_explicit_harness_for_scout() {
  local rec id out status
  id=profile-required-scout-z12
  rec=$(make_spawn_case profile-required-scout claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout)
  status=$?
  expect_code 1 "$status" "scout spawn without explicit harness should fail when dispatch profiles are active"
  assert_contains "$out" "config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules" \
    "scout refusal did not explain the dispatch-profile backstop"
  assert_absent "$HOME_DIR/state/$id.meta" "scout refusal should happen before meta is written"
  pass "active crew-dispatch profile requires an explicit harness for scout spawns"
}

test_active_dispatch_profile_allows_explicit_harness() {
  local rec id out status launch
  id=profile-explicit-z13
  rec=$(make_spawn_case profile-explicit claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "explicit harness should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report explicit codex harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "codex --model 'gpt-5' -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox" \
    "explicit harness launch did not thread model and effort"
  pass "active crew-dispatch profile allows an explicit resolved harness"
}

test_active_dispatch_profile_allows_positional_harness() {
  local rec id out status
  id=profile-positional-z14
  rec=$(make_spawn_case profile-positional claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "positional harness should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report positional codex harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  pass "active crew-dispatch profile allows the legacy positional harness form"
}

test_active_dispatch_profile_allows_raw_launch_command() {
  local rec id out status launch
  id=profile-raw-z15
  rec=$(make_spawn_case profile-raw claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --flag")
  status=$?
  expect_code 0 "$status" "raw launch command should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=custom-agent" "spawn did not report raw command harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" custom-agent default default
  launch=$(cat "$LAUNCH_LOG")
  cat > "$FAKEBIN_DIR/custom-agent" <<'SH'
#!/bin/sh
printf '%s\n' "${FM_CLASSIFY_RESERVED_KEY_PREFIXES-unset}" "$@"
SH
  chmod +x "$FAKEBIN_DIR/custom-agent"
  out=$(env -i HOME="$HOME_DIR" PATH="$FAKEBIN_DIR:/usr/bin:/bin" \
    FM_CLASSIFY_RESERVED_KEY_PREFIXES=stale- bash -c "$launch") || fail "captured raw launch failed"
  [ "$out" = $'pending-reply-\n--flag' ] || fail "raw launch delivered an unexpected environment or arguments: $out"
  pass "active crew-dispatch profile allows the raw launch-command escape hatch"
}

test_claude_threads_model_and_effort() {
  local rec id out status launch
  id=profile-claude-z2
  rec=$(make_spawn_case profile-claude claude "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model sonnet --effort high)
  status=$?
  expect_code 0 "$status" "claude spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" claude sonnet high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "claude --dangerously-skip-permissions --settings '{\"feedbackDrafts\":\"off\",\"attribution\":{\"commit\":\"\",\"pr\":\"\",\"sessionUrl\":false}}' --model 'sonnet' --effort 'high'" \
    "claude launch did not thread model and effort flags"
  assert_not_contains "$launch" "--tui-mode" "non-Pi launches must not receive Pi's TUI mode override"
  pass "claude receives --model and --effort profile flags"
}

test_codex_threads_model_and_effort() {
  local rec id out status launch
  id=profile-codex-z3
  rec=$(make_spawn_case profile-codex codex "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "codex spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "codex --model 'gpt-5' -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox" \
    "codex launch did not thread model and reasoning effort config"
  pass "codex receives --model and model_reasoning_effort profile flags"
}

test_codex_omits_invalid_max_effort() {
  local rec id out status launch
  id=profile-codex-max-z4
  rec=$(make_spawn_case profile-codex-max codex "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model gpt-5 --effort max)
  status=$?
  expect_code 0 "$status" "codex spawn with unsupported max effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "codex --model 'gpt-5' --dangerously-bypass-approvals-and-sandbox" \
    "codex launch did not preserve the model flag when max effort was omitted"
  assert_not_contains "$launch" "model_reasoning_effort" "codex launch must omit unsupported max reasoning effort"
  pass "codex omits unsupported max effort instead of passing a bad config value"
}

test_grok_threads_model_and_reasoning_effort() {
  local rec id out status launch
  id=profile-grok-z5
  rec=$(make_spawn_case profile-grok grok "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model grok-4 --effort high)
  status=$?
  expect_code 0 "$status" "grok spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" grok grok-4 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "grok --always-approve --model 'grok-4' --reasoning-effort 'high'" \
    "grok launch did not thread model and reasoning-effort flags"
  assert_not_contains "$launch" "--effort" "grok launch must use --reasoning-effort, not --effort"
  pass "grok receives --model and --reasoning-effort profile flags"
}

test_grok_omits_invalid_max_reasoning_effort() {
  local rec id out status launch
  id=profile-grok-max-z6
  rec=$(make_spawn_case profile-grok-max grok "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model grok-4 --effort max)
  status=$?
  expect_code 0 "$status" "grok spawn with unsupported max reasoning effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" grok grok-4 max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "grok --always-approve --model 'grok-4' \"\$('${ROOT}/bin/fm-operational-input.sh' encode launch-brief < " \
    "grok launch did not preserve the model flag and typed brief when max effort was omitted"
  assert_not_contains "$launch" "--reasoning-effort" "grok launch must omit unsupported max reasoning effort"
  assert_not_contains "$launch" "--effort" "grok launch must not fall back to --effort for reasoning effort"
  pass "grok omits unsupported max reasoning effort"
}

test_grok_omits_invalid_xhigh_reasoning_effort() {
  local rec id out status launch
  id=profile-grok-xhigh-z6b
  rec=$(make_spawn_case profile-grok-xhigh grok "$id")
  read_case_record "$rec"

  # grok 0.2.99 rejects xhigh (accepted set is only low|medium|high).
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model grok-4 --effort xhigh)
  status=$?
  expect_code 0 "$status" "grok spawn with unsupported xhigh reasoning effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" grok grok-4 xhigh
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "grok --always-approve --model 'grok-4' \"\$('${ROOT}/bin/fm-operational-input.sh' encode launch-brief < " \
    "grok launch did not preserve the model flag and typed brief when xhigh effort was omitted"
  assert_not_contains "$launch" "--reasoning-effort" "grok launch must omit unsupported xhigh reasoning effort"
  assert_not_contains "$launch" "--effort" "grok launch must not fall back to --effort for reasoning effort"
  pass "grok omits unsupported xhigh reasoning effort"
}

test_cursor_threads_model_workspace_and_omits_effort_axis() {
  local rec id out status launch
  id=profile-cursor-z6c
  rec=$(make_spawn_case profile-cursor cursor "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model cursor-grok-4.5-high --effort high)
  status=$?
  expect_code 0 "$status" "cursor spawn with a model-qualified reasoning class should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" cursor cursor-grok-4.5-high high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--trust --yolo --model 'cursor-grok-4.5-high' --workspace '$WT_DIR'" \
    "cursor launch did not carry trust, autonomy, model, and exact workspace flags"
  # The executable is RESOLVED, never named: `cursor` is not the CLI, so a
  # literal `cursor agent` command cannot run on a machine that has only the
  # real installed names.
  assert_not_contains "$launch" "cursor agent --trust" \
    "cursor launch must resolve its executable, not invoke a literal 'cursor agent'"
  assert_contains "$launch" "cursor-agent" "cursor launch did not resolve a cursor executable"
  # -w/--worktree would allocate a SECOND worktree under ~/.cursor/worktrees and
  # break the isolation contract the spawn assertion depends on.
  assert_not_contains "$launch" " --worktree" "cursor launch must never allocate a second worktree"
  assert_not_contains "$launch" " -w " "cursor launch must never allocate a second worktree"
  # An inherited CLAUDECODE would otherwise outrank cursor's own marker.
  assert_contains "$launch" "env -u CLAUDECODE" "cursor launch must clear foreign primary markers"
  assert_contains "$launch" "encode launch-brief" "cursor launch did not deliver the brief positionally"
  assert_not_contains "$launch" "--effort" "cursor launch must not invent a separate effort flag"
  assert_not_contains "$launch" "--reasoning-effort" "cursor launch must not invent a separate reasoning-effort flag"
  assert_grep 'harness=cursor' "$HOME_DIR/state/$id.meta" "cursor harness was not recorded in meta"
  assert_grep 'model=cursor-grok-4.5-high' "$HOME_DIR/state/$id.meta" "cursor model was recorded as default"
  pass "cursor receives its model-qualified reasoning class and exact task workspace"
}

test_cursor_refuses_model_absent_from_live_catalog() {
  local rec id out status
  id=profile-cursor-unsupported-z6d
  rec=$(make_spawn_case profile-cursor-unsupported cursor "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model cursor-grok-4.5)
  status=$?
  expect_code 1 "$status" "cursor spawn should refuse a model absent from a successful catalog"
  assert_contains "$out" "Cursor model 'cursor-grok-4.5' is not available" \
    "cursor model refusal did not identify the unavailable model"
  assert_contains "$out" "--list-models" \
    "cursor model refusal did not tell the caller how to find valid ids"
  [ ! -s "$LAUNCH_LOG" ] || fail "cursor model refusal must happen before launch"
  pass "cursor refuses model ids absent from its resolved binary's live catalog"
}

test_cursor_failed_catalog_probe_does_not_block_spawn() {
  local rec id out status launch
  id=profile-cursor-catalog-unreachable-z6e
  rec=$(make_spawn_case profile-cursor-catalog-unreachable cursor "$id")
  read_case_record "$rec"

  FM_TEST_CURSOR_LIST_STATUS=124 \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --model cursor-grok-4.5-high)
  status=$?
  expect_code 0 "$status" "cursor spawn should fail open when the bounded catalog query fails"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--model 'cursor-grok-4.5-high'" \
    "failed catalog lookup incorrectly removed the requested model"
  assert_meta_profile "$HOME_DIR/state/$id.meta" cursor cursor-grok-4.5-high default
  pass "cursor preserves an allowlisted model when its live catalog is unreachable"
}

cursor_blocked_catalog() {
  printf '%s\n' \
    'Available models' \
    'auto - Auto' \
    'composer-1.5 - Composer 1.5' \
    'claude-opus-4-6-thinking - Claude Opus 4.6 Thinking' \
    'gpt-5.4 - GPT 5.4' \
    'gemini-3-1-pro - Gemini 3.1 Pro' \
    'cursor-grok-4.5-high - Grok 4.5 High'
}

test_cursor_allowlist_refuses_catalog_ids_outside_default_glob() {
  local rec id out status model
  id=profile-cursor-allowlist-blocked
  rec=$(make_spawn_case profile-cursor-allowlist-blocked cursor "$id")
  read_case_record "$rec"

  for model in auto composer-1.5 claude-opus-4-6-thinking gpt-5.4 gemini-3-1-pro; do
    : > "$LAUNCH_LOG"
    FM_TEST_CURSOR_MODELS="$(cursor_blocked_catalog)" \
      out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
        --model "$model")
    status=$?
    expect_code 1 "$status" "cursor spawn should refuse catalog id $model"
    assert_contains "$out" "Cursor model '$model' is not allowed by config/cursor-model-allowlist" \
      "allowlist refusal did not identify $model"
    assert_contains "$out" "config/crew-dispatch.json cannot reintroduce" \
      "allowlist refusal did not say dispatch config cannot bypass the lock"
    [ ! -s "$LAUNCH_LOG" ] || fail "blocked cursor model $model must not launch"
    [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "blocked cursor model $model published a task"
  done
  pass "default cursor-grok-* allowlist refuses auto, Composer, Opus, GPT, and Gemini even when the catalog lists them"
}

test_cursor_allowlist_refuses_omitted_model() {
  local rec id out status
  id=profile-cursor-allowlist-omitted
  rec=$(make_spawn_case profile-cursor-allowlist-omitted cursor "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "cursor spawn without --model should refuse rather than let Cursor pick auto"
  assert_contains "$out" "Cursor launch requires a model matching config/cursor-model-allowlist" \
    "omitted-model refusal did not name the allowlist"
  assert_contains "$out" "omitting --model would let Cursor pick auto" \
    "omitted-model refusal did not explain the auto default"
  [ ! -s "$LAUNCH_LOG" ] || fail "omitted cursor model must not launch"
  pass "cursor spawn without --model is refused so Cursor cannot default to auto"
}

test_cursor_allowlist_refuses_auto_even_when_file_names_it() {
  local rec id out status
  id=profile-cursor-allowlist-auto-file
  rec=$(make_spawn_case profile-cursor-allowlist-auto-file cursor "$id")
  read_case_record "$rec"
  printf 'auto\n*\n' > "$HOME_DIR/config/cursor-model-allowlist"

  FM_TEST_CURSOR_MODELS="$(cursor_blocked_catalog)" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --model auto)
  status=$?
  expect_code 1 "$status" "cursor spawn should refuse auto even when the allowlist names it"
  assert_contains "$out" "Cursor model 'auto' is not allowed by config/cursor-model-allowlist" \
    "auto refusal did not identify the model"
  [ ! -s "$LAUNCH_LOG" ] || fail "auto must not launch even when the allowlist file names it"
  pass "auto is refused even when config/cursor-model-allowlist names auto or *"
}

test_cursor_allowlist_custom_file_can_widen_and_dispatch_cannot_bypass() {
  local rec id out status launch
  id=profile-cursor-allowlist-widen
  rec=$(make_spawn_case profile-cursor-allowlist-widen cursor "$id")
  read_case_record "$rec"
  printf '# Captain-widened lock\ncomposer-*\n' > "$HOME_DIR/config/cursor-model-allowlist"
  enable_dispatch_profile "$HOME_DIR"

  FM_TEST_CURSOR_MODELS="$(cursor_blocked_catalog)" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --harness cursor --model gpt-5.4)
  status=$?
  expect_code 1 "$status" "dispatch-active spawn should still refuse a non-allowlisted cursor model"
  assert_contains "$out" "config/crew-dispatch.json cannot reintroduce" \
    "dispatch-active refusal did not say the dispatch file cannot bypass the lock"
  [ ! -s "$LAUNCH_LOG" ] || fail "gpt-5.4 must not launch through dispatch config"

  FM_TEST_CURSOR_MODELS="$(cursor_blocked_catalog)" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --harness cursor --model composer-1.5)
  status=$?
  expect_code 0 "$status" "a widened allowlist should permit an allowlisted catalog id: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--model 'composer-1.5'" \
    "widened allowlist did not thread the requested model"
  pass "custom allowlist widens Cursor ids; crew-dispatch.json cannot reintroduce a blocked id"
}

test_cursor_allowlist_still_binds_when_catalog_probe_fails() {
  local rec id out status
  id=profile-cursor-allowlist-catalog-fail
  rec=$(make_spawn_case profile-cursor-allowlist-catalog-fail cursor "$id")
  read_case_record "$rec"

  FM_TEST_CURSOR_LIST_STATUS=124 \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --model composer-1.5)
  status=$?
  expect_code 1 "$status" "failed catalog lookup must not skip the allowlist"
  assert_contains "$out" "Cursor model 'composer-1.5' is not allowed by config/cursor-model-allowlist" \
    "allowlist refusal after a failed catalog probe did not identify composer-1.5"
  [ ! -s "$LAUNCH_LOG" ] || fail "non-allowlisted model must not launch when the catalog is unreachable"
  pass "allowlist still refuses non-Grok ids when the live catalog probe fails"
}

test_cursor_allowlist_invalid_file_refuses() {
  local rec id out status
  id=profile-cursor-allowlist-invalid
  rec=$(make_spawn_case profile-cursor-allowlist-invalid cursor "$id")
  read_case_record "$rec"
  printf 'cursor grok\n' > "$HOME_DIR/config/cursor-model-allowlist"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model cursor-grok-4.5-high)
  status=$?
  expect_code 1 "$status" "an invalid allowlist pattern must refuse the cursor spawn"
  assert_contains "$out" "config/cursor-model-allowlist holds invalid pattern" \
    "invalid allowlist refusal did not name the file"
  [ ! -s "$LAUNCH_LOG" ] || fail "invalid allowlist must not launch"
  pass "invalid config/cursor-model-allowlist refuses before launch"
}

test_cursor_allowlist_does_not_consult_quota_axi() {
  local rec id out status
  id=profile-cursor-allowlist-quota
  rec=$(make_spawn_case profile-cursor-allowlist-quota cursor "$id")
  read_case_record "$rec"
  cat > "$FAKEBIN_DIR/quota-axi" <<'SH'
#!/bin/sh
printf 'quota-axi invoked\n' >> "${FM_FAKE_QUOTA_LOG:-/dev/null}"
printf 'cursor,all_models exhausted_now\n'
exit 0
SH
  chmod +x "$FAKEBIN_DIR/quota-axi"

  # shellcheck disable=SC2034 # read by fake quota-axi script in subprocess
  FM_FAKE_QUOTA_LOG="$CASE_DIR/quota.log" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --model cursor-grok-4.5-high)
  status=$?
  expect_code 0 "$status" "allowlisted cursor-grok spawn should succeed while quota-axi reports exhausted: $out"
  [ ! -s "$CASE_DIR/quota.log" ] || fail "cursor spawn consulted quota-axi: $(cat "$CASE_DIR/quota.log")"
  pass "quota-axi cursor,all_models exhausted_now is not a spawn block for cursor-grok-*"
}

test_cursor_allowlist_inherited_by_secondmate() {
  local rec id sm out status
  id=cursor-allowlist-secondmate
  rec=$(make_spawn_case "$id" cursor "$id")
  read_case_record "$rec"
  printf 'cursor-grok-4.5-high\n' > "$HOME_DIR/config/cursor-model-allowlist"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" \
    --secondmate --model cursor-grok-4.5-high)
  status=$?
  expect_code 0 "$status" "cursor secondmate with an allowlist should spawn: $out"
  cmp -s "$HOME_DIR/config/cursor-model-allowlist" "$sm/config/cursor-model-allowlist" \
    || fail "secondmate did not inherit the cursor model allowlist"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-config-inherit-lib.sh"
    rm "$HOME_DIR/config/cursor-model-allowlist"
    propagate_secondmate_inheritance "$HOME_DIR" "$sm" >/dev/null
  ) || fail "cursor allowlist removal failed to converge"
  [ ! -e "$sm/config/cursor-model-allowlist" ] || fail "secondmate retained a removed cursor allowlist"
  pass "secondmate launch inherits config/cursor-model-allowlist"
}

# --- config/codex-service-tier --------------------------------------------

codex_tier_spawn() {
  local rec
  rec=$(make_spawn_case "$1" codex "$1")
  read_case_record "$rec"
  [ -z "$2" ] || printf '%b' "$2" > "$HOME_DIR/config/codex-service-tier"
}

run_codex_tier_pane() (
  cd "$1" || return 1
  CODEX_HOME="$CASE_DIR/pane-account" HOME="$CASE_DIR/pane-home" PATH="$FAKEBIN_DIR:$PATH" \
    OPENAI_API_KEY=pane-key CODEX_API_KEY=pane-codex-key CODEX_ACCESS_TOKEN=pane-token OPENAI_BASE_URL=https://pane.example.test \
    OPENAI_FEDERATION_RULE_ID=pane-rule OPENAI_IDENTITY_TOKEN_FILE=pane-file OPENAI_IDENTITY_TOKEN_SOURCE=spiffe \
    OPENAI_SPIFFE_AUDIENCE=pane-audience OPENAI_SPIFFE_ID=pane-id SPIFFE_ENDPOINT_SOCKET=pane-socket \
    OPENAI_WORKLOAD_IDENTITY_CONTEXT=pane-context \
    QUOTA_AXI_SNAPSHOT='' bash -c "$(cat "$LAUNCH_LOG")" 2>&1
)

test_codex_service_tier_absent_preserves_launch_defaults() {
  local id=tier-absent out
  codex_tier_spawn "$id" ''
  fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset 'null'
  run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex >/dev/null ||
    fail "Codex should spawn without the opt-in"
  out=$(run_codex_tier_pane "$WT_DIR") || fail "Codex pane launch failed: $out"
  assert_contains "$out" 'arg=--dangerously-bypass-approvals-and-sandbox' "Codex launch arguments must survive"
  assert_not_contains "$out" "service_tier" "absent opt-in must preserve the configured default tier"
  assert_contains "$out" "codex_home=$CASE_DIR/pane-account" "absent opt-in must preserve the pane's Codex home"
  assert_contains "$out" 'credential_overrides=present' "absent opt-in must preserve the pane's credential environment"
  assert_absent "$FAKEBIN_DIR/quota-axi.log" "absent opt-in must not read quota"
  pass "absent Codex opt-in preserves the launch defaults"
}

test_codex_service_tier_fast_launches_primary_workers() (
  local id out kind perl_bin
  local OPENAI_API_KEY='' CODEX_API_KEY='' CODEX_ACCESS_TOKEN='' OPENAI_BASE_URL='' QUOTA_AXI_SNAPSHOT=''
  export OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL QUOTA_AXI_SNAPSHOT
  fm_test_unset_codex_workload_identity
  perl_bin=$(command -v perl)
  for kind in ship scout; do
    id="tier-fast-$kind"
    codex_tier_spawn "$id" 'fast\ncredit-cap 100.25\n'
    fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh exhausted_now '{"remaining":899.76,"unlimited":false}'
    jq '.providers[0].windows += [
      {id:"spend_control",label:"Workspace credits",kind:"credits",remainingCredits:480,usedCredits:20,percentRemaining:96}
    ]' "$FAKEBIN_DIR/quota-axi.json" > "$FAKEBIN_DIR/workspace-quota.json"
    mv "$FAKEBIN_DIR/workspace-quota.json" "$FAKEBIN_DIR/quota-axi.json"
    (umask 077 && printf 'account-a a@example.test 1000\n' > "$HOME_DIR/state/codex-credit-baseline")
    cat > "$FAKEBIN_DIR/perl" <<SH
#!/bin/sh
printf '%s\\n' "\$@" >> "\${0%/*}/perl-argv"
exec '$perl_bin' "\$@"
SH
    chmod +x "$FAKEBIN_DIR/perl"
    if [ "$kind" = ship ]; then
      out=$(CODEX_HOME="$HOME_DIR/user-home/.codex" run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex --model gpt-6.2-sol)
    else
      out=$(CODEX_HOME="$HOME_DIR/user-home/.codex" run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout --harness codex --model gpt-6.2-sol)
    fi
    expect_code 0 "$?" "$kind spawn should succeed: $out"
    assert_grep "$HOME_DIR/user-home/.codex" "$FAKEBIN_DIR/quota-axi.log" "fm-spawn must check quota for its default Codex home"
    assert_grep "$HOME_DIR/user-home/.codex" "$FAKEBIN_DIR/codex-profile-home" "account verification must use the same Codex home as quota"
    assert_grep "$PROJ_DIR" "$FAKEBIN_DIR/codex-profile-project" "account verification must read the project's configuration"
    rm "$FAKEBIN_DIR/quota-axi.log"
    out=$(run_codex_tier_pane "$WT_DIR") || fail "$kind pane launch failed: $out"
    assert_contains "$out" 'arg=service_tier="fast"' "899.76 from a 1000-credit baseline permits overflow under the 100.25-credit cap"
    assert_contains "$out" 'arg=model_provider="openai"' "project trust must not switch the provider used by Fast"
    assert_contains "$out" $'arg=--enable\narg=fast_mode' "fast launch must enable the feature"
    assert_contains "$out" 'arg=--dangerously-bypass-approvals-and-sandbox' "the ordinary Codex flags must survive"
    assert_contains "$out" "codex_home=$HOME_DIR/user-home/.codex" "Fast must use the checked Codex home"
    assert_contains "$out" $'arg=--model\narg=gpt-6.2-sol' "Fast must launch the checked model explicitly"
    assert_contains "$out" 'credential_overrides=unset' "Fast must clear the pane's credential overrides"
    assert_absent "$FAKEBIN_DIR/quota-axi.log" "Codex startup must not run quota in the pane"
    assert_contains "$out" 'arg=notify=' "worker launch must retain its turn-end notification"
    assert_no_grep 'a@example.test' "$FAKEBIN_DIR/perl-argv" "subprocess arguments must keep the login private"
    assert_no_grep '899.76' "$FAKEBIN_DIR/perl-argv" "subprocess arguments must keep the balance private"
  done
  pass "primary workers launch with the checked Codex home and keep credit evidence private"
)

test_codex_service_tier_respects_model_bounds() (
  local selection id out spawn_out
  local CODEX_HOME OPENAI_API_KEY='' CODEX_API_KEY='' CODEX_ACCESS_TOKEN='' OPENAI_BASE_URL='' QUOTA_AXI_SNAPSHOT=''
  export CODEX_HOME OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL QUOTA_AXI_SNAPSHOT
  fm_test_unset_codex_workload_identity
  for selection in explicit configured configured-untrusted unresolved usable sol spark; do
    id="tier-model-$selection"
    codex_tier_spawn "$id" 'fast\n'
    CODEX_HOME="$HOME_DIR/user-home/.codex"
    fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
    jq --arg selection "$selection" '
      .providers[0] |= (
        .windows += [{id:"model:gpt-test:7d",kind:"model",label:"GPT Test week"} +
          (if $selection == "configured" then {} else {percentRemaining:0} end)] |
        .quotaSemantics.effectiveAvailability += [{scope:"model:gpt-test",boundedBy:["weekly","model:gpt-test:7d"]} +
          (if $selection == "configured" then {status:"unknown",runway:{status:"unknown"}}
           else {status:"known",effectivePercentRemaining:0,runway:{status:"exhausted_now"}} end)] |
        .windows += [{id:"model:gpt-other:7d",kind:"model",label:"GPT Other week",percentRemaining:50}] |
        .quotaSemantics.effectiveAvailability += [{scope:"model:gpt-other",status:"known",effectivePercentRemaining:40,
          runway:{status:"through_reset"},boundedBy:["weekly","model:gpt-other:7d"]}] |
        .windows += [{id:"model:codex_bengalfox:7d",kind:"model",label:"Spark week",percentRemaining:0}] |
        .quotaSemantics.effectiveAvailability += [{scope:"model:codex_bengalfox",status:"known",effectivePercentRemaining:0,
          runway:{status:"exhausted_now"},boundedBy:["weekly","model:codex_bengalfox:7d"]}])
    ' "$FAKEBIN_DIR/quota-axi.json" > "$FAKEBIN_DIR/model-quota.json"
    mv "$FAKEBIN_DIR/model-quota.json" "$FAKEBIN_DIR/quota-axi.json"
    case "$selection" in
      explicit)
        printf '%s\n' '{"id":2,"result":{"config":{"model_provider":"openai","model":"gpt-other"}}}' > "$FAKEBIN_DIR/codex-config.json"
        out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex --model gpt-test)
        ;;
      configured)
        printf '%s\n' '{"id":2,"result":{"config":{"model_provider":"openai","model":"gpt-other"},"layers":[]}}' > "$FAKEBIN_DIR/codex-config.json"
        out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout --harness codex)
        ;;
      configured-untrusted)
        printf '%s\n' '{"id":2,"result":{"config":{"model_provider":"openai","model":"gpt-other"},"layers":[{"name":{"type":"project"},"config":{"model":"gpt-test"},"disabledReason":"Project is untrusted"}]}}' > "$FAKEBIN_DIR/codex-config.json"
        out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout --harness codex)
        ;;
      unresolved)
        out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout --harness codex --model unknown-model)
        ;;
      sol)
        out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout --harness codex --model gpt-6.2-sol)
        ;;
      usable)
        out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex --model gpt-other)
        ;;
      spark)
        out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex --model gpt-5.3-codex-spark)
        ;;
    esac
    expect_code 0 "$?" "$selection model should spawn: $out"
    spawn_out=$out
    out=$(run_codex_tier_pane "$WT_DIR") || fail "$selection model pane launch failed: $out"
    if [ "$selection" = usable ] || [ "$selection" = sol ] || [ "$selection" = configured ]; then
      assert_contains "$out" 'arg=service_tier="fast"' "the known selected model may launch with usable quota"
      if [ "$selection" = configured ]; then
        assert_contains "$out" $'arg=--model\narg=gpt-other' "the checked configured model must be pinned for Fast"
      fi
    else
      assert_contains "$out" 'arg=service_tier="default"' "$selection model may not bypass an unusable named quota"
      if [ "$selection" = configured-untrusted ]; then
        assert_contains "$spawn_out" 'configured model could not be verified across project trust' "a pending project model must select Standard"
        assert_not_contains "$out" 'arg=--model' "Standard must leave the project trust model selection to Codex"
      else
        assert_contains "$spawn_out" 'model quota is exhausted or unresolved' "the notification must identify the model bound"
      fi
    fi
    if [ "$selection" = explicit ]; then
      assert_contains "$out" $'arg=--model\narg=gpt-test' "the explicit model must still reach Codex"
    fi
  done
  pass "Codex Fast respects named quota for explicit, configured, and unresolved models"
)

test_codex_service_tier_respects_custom_store_allowlist() {
  local id=tier-custom-store out
  codex_tier_spawn "$id" 'fast\n'
  fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
  : > "$HOME_DIR/config/launch-env-allowlist"
  out=$(CODEX_HOME="$CASE_DIR/alternate" run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --scout --harness codex --model gpt-6.2-sol) || fail "Codex should spawn with an alternate caller store: $out"
  assert_contains "$out" 'Fast requires the default Codex home' "an alternate caller store selects Standard"
  assert_absent "$FAKEBIN_DIR/quota-axi.log" "an alternate store cannot qualify for a Fast preflight"
  out=$(run_codex_tier_pane "$WT_DIR") || fail "Codex pane launch failed: $out"
  assert_contains "$out" 'arg=service_tier="default"' "the launch must use Standard"
  assert_contains "$out" $'codex_home=\n' "an empty allowlist must not pass an alternate Codex store"
  id=tier-allowed-store
  codex_tier_spawn "$id" 'fast\n'
  fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
  printf 'CODEX_HOME\n' > "$HOME_DIR/config/launch-env-allowlist"
  out=$(CODEX_HOME="$HOME_DIR/user-home/.codex" run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --scout --harness codex --model gpt-6.2-sol) || fail "Codex should spawn with an allowlisted pane store: $out"
  assert_contains "$out" 'CODEX_HOME is retained by the launch environment allowlist' "an allowlisted pane store selects Standard"
  assert_absent "$FAKEBIN_DIR/quota-axi.log" "Fast must not probe or pin the caller's store when the pane store is allowlisted"
  out=$(run_codex_tier_pane "$WT_DIR") || fail "Codex pane launch failed: $out"
  assert_contains "$out" 'arg=service_tier="default"' "the launch must use Standard"
  assert_contains "$out" "codex_home=$CASE_DIR/pane-account" "the explicitly retained pane store must reach Codex"
  pass "Codex Fast cannot grant a custom store across the launch environment allowlist"
}

test_codex_service_tier_respects_pane_credential_allowlist() {
  local name id out
  for name in OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL \
    OPENAI_FEDERATION_RULE_ID OPENAI_IDENTITY_TOKEN_FILE OPENAI_IDENTITY_TOKEN_SOURCE \
    OPENAI_SPIFFE_AUDIENCE OPENAI_SPIFFE_ID SPIFFE_ENDPOINT_SOCKET OPENAI_WORKLOAD_IDENTITY_CONTEXT; do
    id="tier-allowed-$(printf '%s' "$name" | tr '[:upper:]_' '[:lower:]-')"
    codex_tier_spawn "$id" 'fast\n'
    fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
    printf '%s\n' "$name" > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" --scout --harness codex --model gpt-6.2-sol) || fail "Codex should spawn: $out"
    assert_contains "$out" "$name is retained by the launch environment allowlist" "the fallback must identify the retained setting"
    assert_absent "$FAKEBIN_DIR/quota-axi.log" "the retained setting must bypass the Fast preflight"
    out=$(run_codex_tier_pane "$WT_DIR") || fail "Codex pane launch failed: $out"
    assert_contains "$out" 'arg=service_tier="default"' "the launch must use Standard"
    assert_contains "$out" 'credential_overrides=present' "the allowlisted setting must reach Codex"
  done
  pass "Codex preserves allowlisted pane credentials and endpoints"
}

test_codex_service_tier_rechecks_after_endpoint_setup() (
  local scenario id out
  local OPENAI_API_KEY='' CODEX_API_KEY='' CODEX_ACCESS_TOKEN='' OPENAI_BASE_URL='' QUOTA_AXI_SNAPSHOT=''
  export OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL QUOTA_AXI_SNAPSHOT
  fm_test_unset_codex_workload_identity
  for scenario in rollback expiry; do
    id="tier-late-$scenario"
    codex_tier_spawn "$id" 'fast\n'
    fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
    mv "$FAKEBIN_DIR/tmux" "$FAKEBIN_DIR/tmux-stub"
    cat > "$FAKEBIN_DIR/tmux" <<'SH'
#!/bin/sh
dir=${0%/*}
if [ "$1" = new-window ]; then
  [ -s "$dir/codex-profile-project" ] || exit 1
  case "$FM_TEST_CODEX_RECHECK" in
    rollback) rm "$FM_HOME/config/codex-service-tier" || exit 1 ;;
    expiry) printf '2027-01-01\n' > "$dir/date-after-quota" || exit 1 ;;
  esac
fi
exec "$dir/tmux-stub" "$@"
SH
    chmod +x "$FAKEBIN_DIR/tmux"
    out=$(FM_TEST_CODEX_RECHECK="$scenario" CODEX_HOME="$HOME_DIR/user-home/.codex" \
      run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --scout --harness codex --model gpt-6.2-sol) || fail "$scenario should still launch: $out"
    if [ "$scenario" = rollback ]; then
      assert_contains "$out" 'changed or was removed' "removing the approved opt-in before delivery must revoke Fast"
    else
      assert_contains "$out" 'expired after 2026-12-31' "crossing the cutoff before delivery must revoke Fast"
    fi
    out=$(run_codex_tier_pane "$WT_DIR") || fail "$scenario pane launch failed: $out"
    assert_contains "$out" 'arg=service_tier="default"' "$scenario must launch with Standard"
  done
  pass "Codex checks quota before endpoint creation and rechecks before launch"
)

test_codex_service_tier_secondmate_defaults() {
  local scenario id out target pane
  for scenario in secondmate-absent secondmate-stale worker-absent worker-stale; do
    id="tier-$scenario"
    codex_tier_spawn "$id" 'fast\n'
    fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
    if [[ "$scenario" == secondmate-* ]]; then
      target="$CASE_DIR/secondmate-home"
      pane="$target"
      make_seeded_secondmate_home "$target" "$id"
      if [ "$scenario" = secondmate-stale ]; then
        mkdir -p "$target/config/codex-service-tier"
      fi
      out=$(run_spawn "$HOME_DIR" "$pane" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$target" --secondmate --harness codex)
      expect_code 0 "$?" "secondmate must launch: $out"
      if [ "$scenario" = secondmate-stale ]; then
        [ -d "$target/config/codex-service-tier" ] || fail "inheritance must leave the stale tier directory alone"
      else
        assert_absent "$target/config/codex-service-tier" "the primary opt-in must not be inherited"
      fi
    else
      pane="$WT_DIR"
      printf 'secondmate-fixture\n' > "$HOME_DIR/.fm-secondmate-home"
      if [ "$scenario" = worker-absent ]; then
        rm "$HOME_DIR/config/codex-service-tier"
      fi
      out=$(run_ship_spawn "$HOME_DIR" "$pane" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex)
      expect_code 0 "$?" "secondmate worker must spawn despite the stale opt-in: $out"
    fi
    if [[ "$scenario" == *-stale ]]; then
      assert_contains "$out" 'the rollout is primary-home only' "the spawn must explain the Standard override"
    else
      assert_not_contains "$out" 'codex fast mode skipped' "defaults need no fallback notice"
    fi
    out=$(run_codex_tier_pane "$pane") || fail "$scenario pane launch failed: $out"
    if [[ "$scenario" == *-stale ]]; then
      assert_contains "$out" 'arg=service_tier="default"' "a secondmate opt-in must select Standard"
    else
      assert_not_contains "$out" 'arg=service_tier=' "a secondmate with no opt-in must keep Codex defaults"
    fi
    assert_not_contains "$out" 'arg=--disable' "a Standard launch must preserve the session feature settings"
    assert_absent "$FAKEBIN_DIR/quota-axi.log" "secondmate Codex launches must bypass the Fast preflight"
  done
  pass "secondmates and their workers preserve defaults unless a local opt-in selects Standard"
}

run_codex_tier_preflight() (
  cd "$WT_DIR" || exit 1
  local config="$HOME_DIR/config/codex-service-tier"
  fm_test_unset_codex_workload_identity
  if [ -n "${3:-}" ]; then
    export "$3="
  fi
  OPENAI_API_KEY="${1:-}" CODEX_API_KEY='' CODEX_ACCESS_TOKEN='' OPENAI_BASE_URL='' \
    QUOTA_AXI_SNAPSHOT="${2:-}" CODEX_HOME="$CASE_DIR/pane-account" PATH="$FAKEBIN_DIR:$PATH" \
    FM_TEST_CODEX_OPT_IN="$config" "$ROOT/bin/fm-codex-tier-launch.sh" "$config" "$HOME_DIR/state" gpt-6.2-sol codex 2>&1
)

test_codex_service_tier_rejects_workload_identity() {
  local name out
  codex_tier_spawn tier-workload-identity 'fast\n'
  fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset null
  for name in OPENAI_FEDERATION_RULE_ID OPENAI_IDENTITY_TOKEN_FILE OPENAI_IDENTITY_TOKEN_SOURCE \
    OPENAI_SPIFFE_AUDIENCE OPENAI_SPIFFE_ID SPIFFE_ENDPOINT_SOCKET OPENAI_WORKLOAD_IDENTITY_CONTEXT; do
    out=$(run_codex_tier_preflight '' '' "$name") || fail "preflight with $name failed: $out"
    assert_contains "$out" 'inference credential could not be verified' "$name being set must select Standard"
  done
  assert_absent "$FAKEBIN_DIR/codex-profile-home" "an ambiguous credential must not start the app-server probe"
  pass "Caller workload identity variables block Fast even when set to empty values"
}

test_codex_service_tier_falls_back_to_standard() {
  local scenario id out config expect today status runway credits source account email baseline snapshot api_key
  for scenario in stale unknown rate-limited failed-fresh exhausted workspace-empty workspace-unmeasured spend-cap spend-cap-no-balance wrong-workspace-spend wrong-workspace-spend-no-balance after-hard-stop midnight-policy cap-reached no-cap spend-no-cap spend-no-balance invalid-balance top-up wrong-baseline public-baseline other-account other-user pi-source custom-provider endpoint api-key managed-provider managed-definition managed-endpoint managed-runtime managed-agent-identity managed-fast-off missing-config capability snapshot rollback replacement malformed padded blank comment legacy-baseline; do
    id="tier-skip-$scenario"
    config='fast\ncredit-cap 100.25\n'
    today=2026-12-31 status=fresh runway=through_reset credits='{"remaining":900}'
    source=oauth account=account-a email=a@example.test baseline='account-a a@example.test 1000'
    case "$scenario" in
      stale) status=stale; expect='quota unknown' ;;
      unknown) runway=unknown; expect='availability is unresolved' ;;
      rate-limited) status=rate_limited; expect='rate-limited' ;;
      failed-fresh) expect='native quota-axi probe failed' ;;
      exhausted) runway=exhausted_now; credits='{"remaining":0}'; baseline='account-a a@example.test 0'; expect='no verified credits' ;;
      workspace-empty|workspace-unmeasured) runway=exhausted_now; expect='workspace credit allowance is exhausted or unresolved' ;;
      spend-cap) expect='credit cap reached' ;;
      spend-cap-no-balance) credits=null; expect='credit cap reached' ;;
      wrong-workspace-spend) baseline='account-b a@example.test 1000'; expect='baseline missing, invalid, or not private' ;;
      wrong-workspace-spend-no-balance) baseline='account-b a@example.test 1000'; credits=null; expect='balance unknown' ;;
      after-hard-stop) today=2027-01-01; config='fast\n'; expect='expired after 2026-12-31' ;;
      midnight-policy) config='fast\n'; credits=null; expect='expired after 2026-12-31' ;;
      cap-reached) credits='{"remaining":899.75}'; expect='credit cap reached' ;;
      no-cap) config='fast\n'; expect='without a configured credit cap' ;;
      spend-no-cap) config='fast\n'; credits=null; expect='without a configured credit cap' ;;
      spend-no-balance) credits=null; expect='balance unknown' ;;
      invalid-balance) config='fast\n'; credits='{"remaining":"broken"}'; expect='balance unknown' ;;
      top-up) credits='{"remaining":1000.01}'; expect='exceeds the baseline' ;;
      wrong-baseline) baseline='account-b a@example.test 1000'; expect='baseline missing, invalid, or not private' ;;
      public-baseline) expect='not private' ;;
      other-account) account='account-b'; expect='destination login' ;;
      other-user) email=b@example.test; expect='destination login' ;;
      pi-source) source=pi:openai-codex; expect='destination login' ;;
      managed-fast-off) expect='managed policy disables Fast' ;;
      custom-provider|endpoint|api-key|managed-*|missing-config) expect='inference credential could not be verified' ;;
      rollback) credits='{"remaining":1000.01}'; expect='changed or was removed during preflight' ;;
      replacement) credits='{"remaining":880}'; expect='changed or was removed during preflight' ;;
      capability) expect='quota-axi 0.1.44 or later' ;;
      snapshot) expect='native quota-axi probe failed' ;;
      malformed) config='ultrafast\n'; expect='malformed' ;;
      padded) config='fast\ncredit-cap  100.25\n'; expect='malformed' ;;
      blank) config='fast\n\n'; expect='malformed' ;;
      comment) config='# opt-in\nfast\n'; expect='malformed' ;;
      legacy-baseline) config='fast\ncredit-baseline 1000\n'; expect='malformed' ;;
    esac
    codex_tier_spawn "$id" "$config"
    fm_test_fake_codex_tier "$FAKEBIN_DIR" "$today" "$status" "$runway" "$credits" "$source" "$account" account-a "$email"
    (umask 077 && printf '%s\n' "$baseline" > "$HOME_DIR/state/codex-credit-baseline")
    snapshot='' api_key=''
    case "$scenario" in
      rate-limited|failed-fresh) : > "$FAKEBIN_DIR/quota-axi-failed" ;;
      midnight-policy) printf '2027-01-01\n' > "$FAKEBIN_DIR/date-after-quota" ;;
      spend-no-cap|spend-no-balance|workspace-empty|workspace-unmeasured|spend-cap*|wrong-workspace-spend*)
        jq --arg scenario "$scenario" '
          .providers[0].windows += [{id:"spend_control",label:"Spend control",kind:"credits",creditUnit:"credit"} +
            (if $scenario == "workspace-empty" then
              {usedCredits:40,remainingCredits:0,limitCredits:40,percentRemaining:0}
            elif $scenario == "workspace-unmeasured" then {}
            elif ($scenario | startswith("spend-cap") or startswith("wrong-workspace-spend")) then
              {usedCredits:101,remainingCredits:399,limitCredits:500}
            else {usedCredits:0,remainingCredits:500,limitCredits:500} end)]
        ' "$FAKEBIN_DIR/quota-axi.json" > "$FAKEBIN_DIR/spend.json"
        mv "$FAKEBIN_DIR/spend.json" "$FAKEBIN_DIR/quota-axi.json"
        ;;
      custom-provider)
        printf '%s\n' '{"id":2,"result":{"config":{"model_provider":"proxy","model_providers":{"proxy":{"requires_openai_auth":true,"env_key":"PROXY_API_KEY"}}}}}' > "$FAKEBIN_DIR/codex-config.json"
        ;;
      endpoint)
        printf '%s\n' '{"id":2,"result":{"config":{"model_provider":"openai","openai_base_url":"https://proxy.example.test/v1"}}}' > "$FAKEBIN_DIR/codex-config.json"
        ;;
      api-key) api_key=fake-api-key ;;
      managed-provider)
        printf '%s\n' '{"id":3,"result":{"requirements":{"modelProvider":"proxy"}}}' > "$FAKEBIN_DIR/codex-requirements.json"
        ;;
      managed-definition)
        printf '%s\n' '{"id":3,"result":{"requirements":{"modelProviders":{"openai":{"env_key":"PROXY_API_KEY"}}}}}' > "$FAKEBIN_DIR/codex-requirements.json"
        ;;
      managed-endpoint)
        printf '%s\n' '{"id":3,"result":{"requirements":{"chatgptBaseUrl":"https://proxy.example.test/backend-api/"}}}' > "$FAKEBIN_DIR/codex-requirements.json"
        ;;
      managed-runtime)
        printf '%s\n' '{"id":3,"result":{"requirements":{"featureRequirements":{"runtime_agent_instances":true}}}}' > "$FAKEBIN_DIR/codex-requirements.json"
        ;;
      managed-agent-identity)
        printf '%s\n' '{"id":3,"result":{"requirements":{"featureRequirements":{"use_agent_identity":true}}}}' > "$FAKEBIN_DIR/codex-requirements.json"
        ;;
      managed-fast-off)
        printf '%s\n' '{"id":3,"result":{"requirements":{"featureRequirements":{"fast_mode":false}}}}' > "$FAKEBIN_DIR/codex-requirements.json"
        ;;
      public-baseline) chmod 0644 "$HOME_DIR/state/codex-credit-baseline" ;;
      rollback) : > "$FAKEBIN_DIR/remove-opt-in" ;;
      replacement) printf 'fast\ncredit-cap 500\n' > "$FAKEBIN_DIR/replace-opt-in" ;;
      missing-config) printf '%s\n' '{"id":2,"error":{"code":-32601,"message":"Method not found"}}' > "$FAKEBIN_DIR/codex-config.json" ;;
      capability) : > "$FAKEBIN_DIR/quota-axi-unsupported" ;;
      snapshot) snapshot="$CASE_DIR/snapshot.json" ;;
    esac
    out=$(run_codex_tier_preflight "$api_key" "$snapshot") || fail "$scenario preflight failed: $out"
    assert_contains "$out" "$expect" "$scenario must return the reason to select Standard"
    case "$scenario" in
      malformed|padded|blank|comment|legacy-baseline|after-hard-stop)
        assert_absent "$FAKEBIN_DIR/quota-axi.log" "$scenario must select Standard before a quota query"
        ;;
      midnight-policy|rollback|replacement|capability)
        assert_grep "$CASE_DIR/pane-account" "$FAKEBIN_DIR/quota-axi.log" "$scenario must attempt the profile-only query"
        if [ "$scenario" = rollback ] || [ "$scenario" = replacement ]; then
          assert_absent "$HOME_DIR/state/codex-credit-rollout-stopped" "a stale opt-in must not stop the rollout"
        fi
        if [ "$scenario" = replacement ]; then
          out=$(run_codex_tier_preflight) || fail "replacement preflight failed: $out"
          [ "$out" = $'fast\ncredit-cap 500' ] || fail "the current 500-credit cap must allow a 120-credit draw: $out"
        fi
        ;;
      wrong-workspace-spend*)
        assert_absent "$HOME_DIR/state/codex-credit-rollout-stopped" "another workspace's spend must leave the rollout open"
        ;;
      spend-cap*|top-up|cap-reached)
        [ -d "$HOME_DIR/state/codex-credit-rollout-stopped" ] || fail "$scenario must record the permanent credit stop"
        jq '.providers[0].credits.remaining = 950' "$FAKEBIN_DIR/quota-axi.json" > "$FAKEBIN_DIR/updated-quota.json"
        mv "$FAKEBIN_DIR/updated-quota.json" "$FAKEBIN_DIR/quota-axi.json"
        out=$(run_codex_tier_preflight) || fail "$scenario repeat preflight failed: $out"
        assert_contains "$out" 'Codex credit rollout was stopped earlier' "the rollout stop must survive subsequent launches"
        printf 'fast\n' > "$HOME_DIR/config/codex-service-tier"
        jq '.providers[0].credits = null' "$FAKEBIN_DIR/quota-axi.json" > "$FAKEBIN_DIR/updated-quota.json"
        mv "$FAKEBIN_DIR/updated-quota.json" "$FAKEBIN_DIR/quota-axi.json"
        out=$(run_codex_tier_preflight) || fail "$scenario date-only preflight failed: $out"
        assert_contains "$out" 'Codex credit rollout was stopped earlier' "missing spend data must not reopen a stopped rollout"
        ;;
    esac
  done
  pass "Codex preflight explains Standard decisions and records only current stops"
}

test_claude_launch_ignores_codex_service_tier() {
  local id rec out status launch config n=0
  for config in 'fast\n' 'not a valid opt-in\n'; do
    n=$((n + 1))
    id=tier-claude-$n
    rec=$(make_spawn_case "tier-claude-$n" claude "$id")
    read_case_record "$rec"
    fm_test_fake_codex_tier "$FAKEBIN_DIR" 2026-12-31 fresh through_reset 'null'
    printf '%b' "$config" > "$HOME_DIR/config/codex-service-tier"
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
    status=$?
    expect_code 0 "$status" "claude spawn must ignore config/codex-service-tier: $out"
    launch=$(cat "$LAUNCH_LOG")
    assert_claude_launch "$launch" "$id" --dangerously-skip-permissions
    assert_not_contains "$out" "codex fast mode" "claude spawn must print no codex notice"
    assert_absent "$FAKEBIN_DIR/quota-axi.log" "claude spawn must not read Codex quota"
  done
  pass "config/codex-service-tier leaves claude launches unchanged"
}

test_opencode_threads_model_and_ignores_effort_axis() {
  local rec id out status launch
  id=profile-opencode-z7
  rec=$(make_spawn_case profile-opencode opencode "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model anthropic/claude-sonnet-4-5 --effort high)
  status=$?
  expect_code 0 "$status" "opencode spawn with model and ignored effort should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" opencode anthropic/claude-sonnet-4-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "opencode --model 'anthropic/claude-sonnet-4-5' --prompt" \
    "opencode launch did not thread model"
  assert_not_contains "$launch" "--effort" "opencode launch must not pass unsupported --effort"
  assert_not_contains "$launch" "--variant" "opencode launch must not pass run-only --variant"
  assert_not_contains "$launch" "--thinking" "opencode launch must not pass pi thinking flag"
  pass "opencode receives --model and omits the unsupported effort axis"
}

test_native_effort_validator_keeps_axes_separate() {
  local harness
  for harness in pi pi-signed; do
    "$ROOT/bin/fm-harness.sh" validate-native-effort "$harness" codex-native/gpt-6-astra ultra \
      || fail "native validator refused supported harness $harness"
  done
  if "$ROOT/bin/fm-harness.sh" validate-native-effort 'pi:codex-native/forged' '' ultra 2>/dev/null; then
    fail "native validator accepted a model prefix embedded in the harness axis"
  fi
  pass "native effort validator checks harness and model as separate axes"
}

test_native_pi_ultra_is_explicit_and_model_scoped() {
  local rec id out launch harness mode native_profile model
  for harness in pi pi-signed; do
    for mode in no-mistakes direct-PR; do
      id="ultra-$harness-$mode"
      rec=$(make_spawn_case "$id" "$harness" "$id")
      read_case_record "$rec"
      out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
        --harness "$harness" --model codex-native/gpt-6-astra --effort ultra --mode "$mode" --yolo off)
      expect_code 0 "$?" "native Ultra spawn failed: $out"
      assert_meta_profile "$HOME_DIR/state/$id.meta" "$harness" codex-native/gpt-6-astra ultra
      launch=$(cat "$LAUNCH_LOG")
      assert_contains "$launch" "--model 'codex-native/gpt-6-astra' --codex-effort 'ultra'" "native Ultra flag missing"
      assert_not_contains "$launch" "--thinking" "native Ultra was converted into Pi thinking"
      assert_not_contains "$launch" "'max'" "native Ultra was aliased to max"
    done
  done
  for native_profile in 'claude:codex-native/gpt-6-astra' 'codex:codex-native/gpt-6-astra' 'pi:openai-codex/gpt-6-astra' 'pi:default' 'pi:codex-native/'; do
    harness=${native_profile%%:*}; model=${native_profile#*:}; id="ultra-refused-$RANDOM"
    rec=$(make_spawn_case "$id" "$harness" "$id")
    read_case_record "$rec"
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --harness "$harness" --model "$model" --effort ultra 2>&1)
    expect_code 1 "$?" "unsupported Ultra profile should refuse: $native_profile"
    assert_contains "$out" "ultra effort requires pi or pi-signed" "native-only refusal missing"
    [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "unsupported Ultra published metadata"
    [ ! -e "$HOME_DIR/state/$id.busy-gen" ] || fail "unsupported Ultra provisioned lifecycle wiring"
    [ ! -s "$LAUNCH_LOG" ] || fail "unsupported Ultra launched an agent"
  done
  id=ultra-raw-refused
  rec=$(make_spawn_case "$id" pi "$id")
  read_case_record "$rec"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    'pi --offline' --model codex-native/gpt-6-astra --effort ultra 2>&1)
  expect_code 1 "$?" "raw launch silently omitted the native Ultra flag"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "raw Ultra launch published metadata"
  assert_contains "$out" "canonical --harness pi or pi-signed" "raw launch refusal was not actionable"
  pass "Ultra is explicit for native Pi and Pi-signed, including direct-PR, and refuses unsupported profiles before provisioning"
}

test_batch_preserves_native_ultra() {
  local rec id1=ultra-batch-a id2=ultra-batch-b out launch
  rec=$(make_spawn_case ultra-batch pi "$id1" "$id2")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness pi --model codex-native/gpt-6-astra --effort ultra)
  expect_code 0 "$?" "native Ultra batch failed: $out"
  assert_meta_profile "$HOME_DIR/state/$id1.meta" pi codex-native/gpt-6-astra ultra
  assert_meta_profile "$HOME_DIR/state/$id2.meta" pi codex-native/gpt-6-astra ultra
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--codex-effort 'ultra'" "batch dropped native effort"
  assert_not_contains "$launch" "--thinking 'ultra'" "batch passed an invalid Pi level"
  pass "batch dispatch preserves native Ultra in metadata and launch flags"
}

test_pi_threads_model_and_max_effort() {
  local rec id out status launch
  id=profile-pi-z8
  rec=$(make_spawn_case profile-pi pi "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-sol --effort max)
  status=$?
  expect_code 0 "$status" "pi spawn with max effort should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi openai-codex/gpt-5.6-sol max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "FM_PI_HARNESS=pi '$FAKEBIN_DIR/pi' --tui-mode regular --model 'openai-codex/gpt-5.6-sol' --thinking 'max' -e" \
    "pi launch did not force the regular TUI while threading the requested model and max thinking level"
  assert_not_contains "$launch" "FM_FIRSTMATE_PI_LAUNCH_BRIEF=" \
    "pi launch still exports the removed Calm input-reroute binding"
  assert_contains "$launch" "fm-operational-input.sh' encode launch-brief" \
    "pi launch lost the canonical typed launch-brief envelope"
  pass "pi receives --model and --thinking max profile flags"
}

test_pi_signed_threads_shared_pi_profile_and_preserves_identity() {
  local rec id out status launch
  id=profile-pi-signed-z8b
  rec=$(make_spawn_case profile-pi-signed pi-signed "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-sol --effort max)
  status=$?
  expect_code 0 "$status" "pi-signed spawn with max effort should succeed"
  assert_contains "$out" "spawned $id harness=pi-signed" "pi-signed spawn did not preserve its visible identity"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi-signed openai-codex/gpt-5.6-sol max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "FM_PI_HARNESS=pi-signed '$FAKEBIN_DIR/pi-signed' --tui-mode regular --model 'openai-codex/gpt-5.6-sol' --thinking 'max' -e" \
    "pi-signed launch did not force the regular TUI with Pi's model, thinking, and extension semantics"
  assert_contains "$launch" "fm-operational-input.sh' encode launch-brief" \
    "pi-signed launch lost the canonical typed launch-brief envelope"
  assert_present "$HOME_DIR/state/$id.pi-ext.ts" "pi-signed launch did not install Pi's turn-end extension"
  assert_present "$HOME_DIR/state/$id.busy-gen" "pi-signed spawn did not arm the busy-state contract"
  assert_contains "$(cat "$HOME_DIR/state/$id.busy-state")" "state=busy source=fm-spawn" \
    "pi-signed spawn did not seed the busy-state record from the launch brief"
  local ext gen
  ext=$(cat "$HOME_DIR/state/$id.pi-ext.ts")
  gen=$(cat "$HOME_DIR/state/$id.busy-gen")
  assert_contains "$ext" 'pi.on("agent_start"' "pi extension lost the semantic agent_start busy edge"
  assert_contains "$ext" 'pi.on("agent_settled"' "pi extension lost the semantic agent_settled idle edge"
  assert_contains "$ext" 'ctx.isIdle()' "pi extension no longer confirms idle with ctx.isIdle()"
  assert_contains "$ext" "\"--gen\", \"$gen\"" "pi extension does not carry the armed incarnation gen"
  assert_contains "$ext" '"--source", "pi-ext"' "pi extension does not attribute its semantic source"
  assert_contains "$ext" 'pi.on("turn_end"' "pi extension lost the turn-end notification touch"
  pass "pi-signed shares Pi launch semantics while preserving its configured and recorded identity"
}

test_pi_tui_mode_probe_is_safe_for_old_and_new_pi() {
  local harness version rec id out status launch
  for harness in pi pi-signed; do
    for version in 0.82.0 0.84.0; do
      id="profile-${harness}-tui-${version//./}-z8d"
      rec=$(make_spawn_case "profile-__MODELFLAG__-${harness}-tui-${version//./}" "$harness" "$id")
      read_case_record "$rec"

      out=$(FM_TEST_PI_VERSION="$version" \
        run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
        "$id" "$PROJ_DIR")
      status=$?
      expect_code 0 "$status" "$harness $version spawn should succeed"
      launch=$(cat "$LAUNCH_LOG")
      assert_contains "$launch" "'$FAKEBIN_DIR/$harness'" \
        "$harness $version launch must use the executable selected for probing"
      assert_not_contains "$launch" "FM_PI_HARNESS=$harness $harness" \
        "$harness $version launch must not re-resolve a bare executable in the worker"
      if [ "$version" = 0.82.0 ]; then
        assert_not_contains "$launch" "--tui-mode" \
          "$harness $version launch must omit unsupported --tui-mode"
      else
        assert_contains "$launch" "'$FAKEBIN_DIR/$harness' --tui-mode regular" \
          "$harness $version launch must preserve the regular TUI"
      fi
    done
  done
  pass "Pi launch probing omits --tui-mode on older Pi and preserves it on supporting Pi"
}

test_pi_signed_missing_binary_refuses_before_endpoint_or_metadata() {
  local rec id out status
  id=profile-pi-signed-missing-z8c
  rec=$(make_spawn_case profile-pi-signed-missing pi-signed "$id")
  read_case_record "$rec"
  rm -f "$FAKEBIN_DIR/pi-signed"
  : > "$LAUNCH_LOG"

  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" PATH="$FAKEBIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 1 "$status" "a missing pi-signed executable should refuse the spawn"
  assert_contains "$out" "pi-signed executable not found on PATH" \
    "missing pi-signed refusal did not name the actionable requirement"
  assert_absent "$HOME_DIR/state/$id.meta" "missing pi-signed refusal wrote task metadata"
  [ ! -s "$LAUNCH_LOG" ] || fail "missing pi-signed refusal typed a launch command"
  pass "pi-signed refuses safely and actionably when the selected executable is unavailable"
}

test_pi_signed_persistent_secondmate_uses_pi_extensions_and_identity() {
  local rec id sm out status launch
  id=profile-pi-signed-secondmate-z8d
  rec=$(make_spawn_case profile-pi-signed-secondmate codex "$id")
  read_case_record "$rec"
  printf '%s\n' pi-signed > "$HOME_DIR/config/secondmate-harness"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  sm=$(cd "$sm" && pwd -P)
  cp "$ROOT/AGENTS.md" "$sm/AGENTS.md"
  cp "$sm/data/charter.md" "$CASE_DIR/charter-before"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "pi-signed persistent secondmate spawn should succeed"
  assert_contains "$out" "spawned $id harness=pi-signed kind=secondmate" \
    "pi-signed secondmate spawn did not preserve its runtime identity"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi-signed default default
  cmp -s "$ROOT/AGENTS.md" "$sm/AGENTS.md" || fail "secondmate launch rewrote the supervisor contract"
  cmp -s "$CASE_DIR/charter-before" "$sm/data/charter.md" || fail "secondmate launch rewrote the charter"
  assert_absent "$HOME_DIR/data/$id/launch-brief.md" "secondmate launch received a worker overlay"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "< '$sm/data/charter.md'" "secondmate launch lost its original charter"
  assert_contains "$launch" "FM_PI_HARNESS=pi-signed '$FAKEBIN_DIR/pi-signed' --tui-mode regular -e '$sm/.pi/extensions/fm-primary-turnend-guard.ts' -e '$sm/.pi/extensions/fm-primary-pi-watch.ts'" \
    "pi-signed secondmate did not force the regular TUI with Pi's primary extension launch shape"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# evidence begin: persistent secondmate\n%s\n' "$out"
    printf 'launch command:\n%s\noriginal charter:\n' "$launch"
    cat "$sm/data/charter.md"
    printf 'supervisor AGENTS.md and charter remain byte-identical; no worker overlay created\n# evidence end\n'
  fi
  pass "pi-signed is a distinct persistent secondmate runtime with shared Pi supervision semantics"
}

test_batch_forwards_shared_profile_flags() {
  local rec id1 id2 out status
  id1=profile-batch-a-z9
  id2=profile-batch-b-z10
  rec=$(make_spawn_case profile-batch claude "$id1" "$id2")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "batch spawn with shared profile flags should succeed"
  assert_contains "$out" "spawned $id1 harness=codex" "first batch task did not use shared harness"
  assert_contains "$out" "spawned $id2 harness=codex" "second batch task did not use shared harness"
  assert_meta_profile "$HOME_DIR/state/$id1.meta" codex gpt-5 high
  assert_meta_profile "$HOME_DIR/state/$id2.meta" codex gpt-5 high
  pass "batch dispatch forwards shared --harness, --model, and --effort to every pair"
}

test_claude_forwards_firstmate_config_dir_when_set() {
  local rec id out status launch
  id=profile-claude-cfgdir-z17
  rec=$(make_spawn_case profile-claude-cfgdir claude "$id")
  read_case_record "$rec"

  # A creatable path: this spawn now pre-registers workspace trust in that store
  # (bin/fm-claude-trust.sh), so an unwritable directory is a genuine blocker.
  # The forwarding assertion below is what this case proves and is unchanged.
  out=$(FM_TEST_CLAUDE_CONFIG_DIR="$CASE_DIR/claude-work" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn with CLAUDE_CONFIG_DIR set should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "CLAUDE_CONFIG_DIR='$CASE_DIR/claude-work' env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --dangerously-skip-permissions --settings '{\"feedbackDrafts\":\"off\",\"attribution\":{\"commit\":\"\",\"pr\":\"\",\"sessionUrl\":false}}'" \
    "claude launch did not forward firstmate's CLAUDE_CONFIG_DIR to the crewmate pane"
  pass "claude forwards firstmate's CLAUDE_CONFIG_DIR so the crewmate uses the same credential store"
}

test_claude_omits_config_dir_prefix_when_unset() {
  local rec id out status launch
  id=profile-claude-nocfgdir-z18
  rec=$(make_spawn_case profile-claude-nocfgdir claude "$id")
  read_case_record "$rec"

  # run_spawn pins CLAUDE_CONFIG_DIR empty by default, exercising the single-store
  # default path where fm-spawn adds no prefix.
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn without CLAUDE_CONFIG_DIR should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "CLAUDE_CONFIG_DIR=" \
    "claude launch must not add a config-dir prefix when firstmate has no CLAUDE_CONFIG_DIR set"
  pass "claude omits the config-dir prefix when firstmate runs with the single-store default"
}

test_non_claude_harness_ignores_config_dir() {
  local rec id out status launch
  id=profile-codex-nocfgdir-z19
  rec=$(make_spawn_case profile-codex-nocfgdir codex "$id")
  read_case_record "$rec"

  out=$(FM_TEST_CLAUDE_CONFIG_DIR="/opt/test/claude-work" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "codex spawn with CLAUDE_CONFIG_DIR set should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "CLAUDE_CONFIG_DIR=" \
    "non-claude harness launch must not receive the claude-specific config-dir prefix"
  pass "non-claude harnesses do not receive the claude CLAUDE_CONFIG_DIR prefix"
}

# The captain's attribution policy lives in the `user` settings scope, which a
# spawned worker's settings sources are not guaranteed to load. Every claude
# launch must therefore carry the policy itself, or a spawned worker writes
# Co-Authored-By and Claude-Session trailers into commits and PR bodies.
assert_attribution_policy() {  # <launch-command> <what>
  local launch=$1 what=$2
  assert_contains "$launch" '"attribution":' "$what launch carries no attribution policy"
  assert_contains "$launch" '"commit":""' "$what launch does not silence the commit trailer"
  assert_contains "$launch" '"pr":""' "$what launch does not silence the PR-body attribution"
  assert_contains "$launch" '"sessionUrl":false' "$what launch does not silence the session URL"
}

test_claude_crewmate_launch_carries_the_attribution_policy() {
  local rec id out status launch
  id=profile-claude-attribution-z22
  rec=$(make_spawn_case profile-claude-attribution claude "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude crewmate spawn should succeed"$'\n'"$out"
  launch=$(cat "$LAUNCH_LOG")
  assert_attribution_policy "$launch" "claude crewmate"
  pass "a claude crewmate launch carries the attribution-off policy in its own settings"
}

test_claude_secondmate_launch_carries_the_attribution_policy() {
  local rec id sm out status launch
  id=profile-secondmate-attribution-z23
  rec=$(make_spawn_case profile-secondmate-attribution claude "$id")
  read_case_record "$rec"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"

  out=$(FM_TEST_CLAUDE_CONFIG_DIR="$CASE_DIR/claude-work" \
    run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate claude spawn should succeed"$'\n'"$out"
  launch=$(cat "$LAUNCH_LOG")
  assert_attribution_policy "$launch" "claude secondmate"
  pass "a claude secondmate launch carries the attribution-off policy too"
}

test_active_dispatch_profile_does_not_block_secondmate_launch() {
  local rec id sm out status
  id=profile-secondmate-z16
  rec=$(make_spawn_case profile-secondmate codex "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate spawn should be exempt from the dispatch-profile explicit harness requirement"
  assert_contains "$out" "spawned $id harness=codex kind=secondmate" "secondmate launch did not use secondmate harness resolution"
  assert_grep "kind=secondmate" "$HOME_DIR/state/$id.meta" "secondmate meta missing kind=secondmate"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex default default
  pass "active crew-dispatch profile does not block secondmate launches"
}

# Execute the actual emitted command in a synthetic pane environment: the
# fake backend records delivery, while real shells exercise the env boundary.
# No developer environment or credential values are inspected by these probes.
test_launch_environment_allowlist() {
  local setting rec id out status probe result expected launch value pane_shell pane_path
  local status_file
  # shellcheck disable=SC2016
  value='synthetic value; $(touch SHOULD_NOT_EXIST) `false` "quoted"'
  for setting in absent missing-config enabled empty; do
    id="env-$setting"
    rec=$(make_spawn_case "$id" codex "$id")
    read_case_record "$rec"
    case "$setting" in
      missing-config) rm "$HOME_DIR/config/crew-harness"; rmdir "$HOME_DIR/config" ;;
      enabled) printf '# Synthetic credential name\nFM_TEST_ALLOWED\nFM_TEST_EMPTY\nFM_TEST_UNSET\n' > "$HOME_DIR/config/launch-env-allowlist" ;;
      empty) : > "$HOME_DIR/config/launch-env-allowlist" ;;
    esac
    probe="$CASE_DIR/probe.sh"
    status_file="$CASE_DIR/worker.status"
    cat > "$probe" <<'SH'
#!/bin/sh
if "$1" "$2" 'needs-decision [key=ops-release]: choose a date' 2>"$2.err"; then exit 1; fi
grep -Fq "reserved prefix 'ops-'" "$2.err" || exit 1
"$1" "$2" 'needs-decision [key=stale-release]: plan the rollout' || exit 1
printf '%s\n' "${FM_TEST_AMBIENT_SENTINEL-unset}" "${FM_TEST_ALLOWED-unset}" \
  "${FM_TEST_EMPTY-unset}" "${FM_TEST_UNSET-unset}" "$HOME" "$PATH" "$TERM" "$TMUX" "$GOTMPDIR"
SH
    out=$(FM_TEST_AMBIENT_SENTINEL=synthetic-unrelated FM_CLASSIFY_RESERVED_KEY_PREFIXES='pending-reply- ops-' \
      run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" --harness "/bin/sh '$probe' '$ROOT/bin/fm-status-append.sh' '$status_file'")
    status=$?
    expect_code 0 "$status" "allowlist=$setting spawn should succeed: $out"
    launch=$(cat "$LAUNCH_LOG")
    for pane_shell in /bin/sh /bin/bash /bin/zsh; do
      [ -x "$pane_shell" ] || continue
      pane_path=$(env -i HOME="$HOME_DIR/user-home" PATH=/usr/bin:/bin TERM=xterm \
        TMUX=synthetic-pane GOTMPDIR=/synthetic/gotmp \
        "$pane_shell" -c "printf %s \"\$PATH\"") \
        || fail "could not read $pane_shell startup PATH"
      : > "$status_file"
      result=$(env -i HOME="$HOME_DIR/user-home" PATH=/usr/bin:/bin TERM=xterm \
      TMUX=synthetic-pane GOTMPDIR=/synthetic/gotmp \
      FM_CLASSIFY_RESERVED_KEY_PREFIXES=stale- \
      FM_TEST_AMBIENT_SENTINEL=synthetic-unrelated FM_TEST_ALLOWED="$value" FM_TEST_EMPTY='' \
      "$pane_shell" -c "$launch") || fail "allowlist=$setting emitted launch failed in $pane_shell"
      case "$setting" in
        absent|missing-config) expected=$(printf '%s\n' synthetic-unrelated "$value" '' unset) ;;
        enabled) expected=$(printf '%s\n' unset "$value" '' unset) ;;
        empty) expected=$(printf '%s\n' unset unset unset unset) ;;
      esac
      expected="$expected"$'\n'"$HOME_DIR/user-home"$'\n'"$pane_path"$'\nxterm\nsynthetic-pane\n/synthetic/gotmp'
      [ "$result" = "$expected" ] || fail "allowlist=$setting worker environment mismatch: $result"
      cmp -s "$status_file" <(printf 'needs-decision [key=stale-release]: plan the rollout\n') \
        || fail "allowlist=$setting did not use the launching supervisor's status key policy"
    done
    pass "allowlist=$setting preserves the operational floor and filters only when opted in"
  done
}

test_launch_environment_invalid_config_refuses() {
  local rec id bad out status
  id=env-invalid
  rec=$(make_spawn_case "$id" codex "$id")
  read_case_record "$rec"
  for bad in 'FM_TEST_ALLOWED=value' 'NAME;false' '1INVALID' '*'; do
    printf '%s\n' "$bad" > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
    status=$?
    expect_code 1 "$status" "invalid allowlist must refuse spawn"
    assert_contains "$out" 'launch-env-allowlist' "refusal must identify the config file"
    [ ! -s "$LAUNCH_LOG" ] || fail "invalid allowlist delivered a launch command"
    [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "invalid allowlist published a task"
  done
  pass "invalid allowlist names refuse before launch or task publication"
}

test_launch_environment_inaccessible_config_refuses() {
  local setting presence rec id blocked out status
  if [ "$(id -u)" = 0 ]; then
    printf '# skip - inaccessible launch configuration requires a non-root user\n'
    return
  fi
  for setting in config ancestor; do
    for presence in present absent; do
      id="env-inaccessible-$setting-$presence"
      rec=$(make_spawn_case "$id" codex "$id")
      read_case_record "$rec"
      if [ "$presence" = present ]; then
        printf 'FM_TEST_ALLOWED\n' > "$HOME_DIR/config/launch-env-allowlist"
      fi
      blocked="$HOME_DIR/config"
      if [ "$setting" = ancestor ]; then
        blocked="$HOME_DIR/config-parent"
        mkdir "$blocked"
        mv "$HOME_DIR/config" "$blocked/config"
        ln -s config-parent/config "$HOME_DIR/config"
      fi
      chmod 600 "$blocked" || fail "could not remove configuration search permission"
      out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
        "$id" "$PROJ_DIR" --harness codex --backend tmux)
      status=$?
      chmod 700 "$blocked" || fail "could not restore configuration search permission"
      expect_code 1 "$status" "inaccessible $setting with $presence allowlist must refuse spawn: $out"
      assert_contains "$out" 'launch-env-allowlist' "refusal must identify the launch configuration"
      [ ! -s "$LAUNCH_LOG" ] || fail "inaccessible configuration delivered a launch command"
      [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "inaccessible configuration published a task"
      pass "inaccessible $setting with $presence allowlist refuses before launch or task publication"
    done
  done
}

test_launch_environment_inherited_by_secondmate() {
  local rec id sm out status result
  id=env-secondmate
  rec=$(make_spawn_case "$id" codex "$id")
  read_case_record "$rec"
  printf 'FM_TEST_ALLOWED\n' > "$HOME_DIR/config/launch-env-allowlist"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  out=$(FM_CLASSIFY_RESERVED_KEY_PREFIXES='pending-reply- ops-' \
    run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate with an allowlist should spawn: $out"
  cmp -s "$HOME_DIR/config/launch-env-allowlist" "$sm/config/launch-env-allowlist" \
    || fail "secondmate did not inherit the launch environment contract"
  cat > "$FAKEBIN_DIR/codex" <<'SH'
#!/bin/sh
printf '%s\n' "${FM_TEST_AMBIENT_SENTINEL-unset}" "$FM_TEST_ALLOWED" "$FM_HOME" "${FM_STATE_OVERRIDE-unset}"
printf '%s\n' "${FM_CLASSIFY_RESERVED_KEY_PREFIXES-unset}"
SH
  chmod +x "$FAKEBIN_DIR/codex"
  result=$(env -i HOME="$HOME_DIR/user-home" PATH="$FAKEBIN_DIR:$PATH" \
    FM_TEST_AMBIENT_SENTINEL=synthetic-unrelated FM_TEST_ALLOWED=synthetic-provider \
    /bin/sh -c "$(cat "$LAUNCH_LOG")") || fail "secondmate's emitted command failed"
  [ "$result" = "unset"$'\nsynthetic-provider\n'"$sm"$'\n\npending-reply- ops-' ] \
    || fail "secondmate's environment lost filtering or explicit home assignments: $result"
  # Exercise the same inheritance owner used by local and remote transfers;
  # removal must restore absence downstream as well as copying an opt-in.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-config-inherit-lib.sh"
    rm "$HOME_DIR/config/launch-env-allowlist"
    propagate_secondmate_inheritance "$HOME_DIR" "$sm" >/dev/null
  ) || fail "allowlist removal failed to converge"
  [ ! -e "$sm/config/launch-env-allowlist" ] || fail "secondmate retained a removed allowlist"
  pass "secondmate launch inherits the allowlist for subsequent worker launches"
}

run_launch_environment_inheritance() {
  local route=$1 home=$2 dest=$3 fakebin=$4 generation=$5
  if [ "$route" = local ]; then
    (
      # shellcheck source=/dev/null
      . "$ROOT/bin/fm-config-inherit-lib.sh"
      FM_INHERITABLE_CONFIG=launch-env-allowlist \
        propagate_inheritable_config "$home/config" "$dest/config"
    )
  else
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_CONFIG_OVERRIDE="$home/config" \
      FM_DATA_OVERRIDE="$home/data" FM_INHERITABLE_CONFIG=launch-env-allowlist \
      FM_SSH_BIN="$fakebin/inherit-ssh" \
      "$ROOT/bin/fm-remote-inherit-push.sh" inherited-env "$generation"
  fi
}

test_launch_environment_inheritance_preserves_on_source_errors() {
  local route rec id dest out status
  if [ "$(id -u)" = 0 ]; then
    printf '# skip - inaccessible inheritance sources require a non-root user\n'
    return
  fi
  for route in local remote; do
    id="env-inherit-$route"
    rec=$(make_spawn_case "$id" codex "$id")
    read_case_record "$rec"
    dest="$CASE_DIR/inherited-home"
    mkdir -p "$dest/config"
    printf 'FM_TEST_ALLOWED\n' > "$HOME_DIR/config/launch-env-allowlist"
    printf -- '- inherited-env - Test route (host: inherit-host; root: %s; home: %s; scope: test; projects: ; added 2026-09-05)\n' \
      "$ROOT" "$dest" > "$HOME_DIR/data/secondmates.md"
    cat > "$FAKEBIN_DIR/inherit-ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$#" -eq 6 ] && [ "$1" = inherit-host ] && [ "$2" = fm-remote-entrypoint.sh ] && [ "$3" = 1 ] || exit 91
remote_root=$(printf '%s' "$4" | base64 --decode)
remote_home=$(printf '%s' "$5" | base64 --decode)
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(printf '%s' "$6" | base64 --decode)
[ "${args[0]}" = fm-remote-inherit.sh ] || exit 92
FM_HOME="$remote_home" FM_STATE_OVERRIDE="$remote_home/state" \
  exec "$remote_root/bin/${args[0]}" "${args[@]:1}"
SH
    chmod +x "$FAKEBIN_DIR/inherit-ssh"
    out=$(run_launch_environment_inheritance "$route" "$HOME_DIR" "$dest" "$FAKEBIN_DIR" 1 2>&1)
    status=$?
    expect_code 0 "$status" "$route allowlist inheritance should succeed: $out"
    [ "$(cat "$dest/config/launch-env-allowlist")" = FM_TEST_ALLOWED ] \
      || fail "$route inheritance did not publish the allowlist"

    chmod 600 "$HOME_DIR/config" || fail "could not remove source search permission"
    out=$(run_launch_environment_inheritance "$route" "$HOME_DIR" "$dest" "$FAKEBIN_DIR" 2 2>&1)
    status=$?
    chmod 700 "$HOME_DIR/config" || fail "could not restore source search permission"
    expect_code 1 "$status" "$route inheritance must refuse an inaccessible source: $out"
    assert_contains "$out" launch-env-allowlist "$route inspection error must identify the allowlist"
    [ "$(cat "$dest/config/launch-env-allowlist")" = FM_TEST_ALLOWED ] \
      || fail "$route inheritance removed or changed the allowlist after an inspection error"

    rm "$HOME_DIR/config/launch-env-allowlist"
    ln -s missing-allowlist "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_launch_environment_inheritance "$route" "$HOME_DIR" "$dest" "$FAKEBIN_DIR" 3 2>&1)
    status=$?
    expect_code 1 "$status" "$route inheritance must refuse a dangling source link: $out"
    [ "$(cat "$dest/config/launch-env-allowlist")" = FM_TEST_ALLOWED ] \
      || fail "$route inheritance treated a dangling source link as absence"

    rm "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_launch_environment_inheritance "$route" "$HOME_DIR" "$dest" "$FAKEBIN_DIR" 4 2>&1)
    status=$?
    expect_code 0 "$status" "$route inheritance should mirror proven absence: $out"
    [ ! -e "$dest/config/launch-env-allowlist" ] || fail "$route inheritance retained a removed allowlist"
    pass "$route inheritance preserves the allowlist on source errors and mirrors proven absence"
  done
}

test_launch_environment_allowlist
test_launch_environment_invalid_config_refuses
test_launch_environment_inaccessible_config_refuses
test_launch_environment_inherited_by_secondmate
test_launch_environment_inheritance_preserves_on_source_errors

test_worker_launch_delivers_role_scope() {
  local rec id out launch kind prompt brief_kind brief content
  for brief_kind in heading legacy scaffold; do
  for kind in no-mistakes direct-PR local-only scout; do
    [ "$brief_kind" = heading ] && [ "$kind" != no-mistakes ] && continue
    id="role-launch-$brief_kind-$kind"
    rec=$(make_spawn_case "$id" codex)
    read_case_record "$rec"
    if [ "$brief_kind" != scaffold ]; then
      fm_test_spawn_brief "$HOME_DIR" "$id"
      if [ "$brief_kind" = heading ]; then
        printf '\n# Worker role\nFollow the project instructions.\n' >> "$HOME_DIR/data/$id/brief.md"
      fi
    else
      if [ "$kind" = scout ]; then
        FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" "$id" arbitrary-project-name --scout >/dev/null || fail "scout scaffold failed"
      else
        FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" "$id" arbitrary-project-name --mode "$kind" >/dev/null || fail "$kind scaffold failed"
      fi
      brief="$HOME_DIR/data/$id/brief.md"
      content=$(cat "$brief")
      content=${content//'{TASK}'/brief for $id}
      content=${content//'{FIRSTMATE_SPEC}'/Exercise the spawn behavior under test.}
      printf '%s\n' "$content" > "$brief"
    fi
    cp "$HOME_DIR/data/$id/brief.md" "$CASE_DIR/brief-before"
    cat > "$FAKEBIN_DIR/codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_ROLE_PROMPT"
SH
    chmod +x "$FAKEBIN_DIR/codex"
    if [ "$kind" = scout ]; then
      out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout)
    else
      out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --mode "$kind" --yolo off)
    fi
    expect_code 0 "$?" "$kind worker spawn failed: $out"
    launch=$(cat "$LAUNCH_LOG")
    prompt="$CASE_DIR/prompt"
    FM_ROLE_PROMPT="$prompt" PATH="$FAKEBIN_DIR:$PATH" bash -c "$launch" || fail "could not consume $kind launch command"
    # The final prompt delivered to the harness is the generated interface.
    # An authored role heading must neither suppress nor duplicate the current
    # worker contract; the launch section is its single, superseding owner.
    assert_grep 'follow this brief instead of that supervisor contract' "$prompt" "$kind command did not deliver the role correction"
    assert_grep 'brief for' "$prompt" "$kind command lost the task"
    [ "$(grep -c '^# Current worker role contract$' "$prompt")" -eq 1 ] ||
      fail "$brief_kind $kind duplicated the delivered worker contract"
    if [ "$brief_kind" = heading ]; then
      assert_grep 'Follow the project instructions' "$prompt" "$kind command dropped the authored role section"
    fi
    cmp -s "$CASE_DIR/brief-before" "$HOME_DIR/data/$id/brief.md" || fail "spawn rewrote the authored brief"
    if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
      printf '# evidence begin: %s %s worker\n%s\n' "$brief_kind" "$kind" "$out"
      printf 'launch command executed with an argv-capture harness:\n%s\nreceived arguments and final prompt:\n' "$launch"
      cat "$prompt"
      printf 'authored brief remains byte-identical\n# evidence end\n'
    fi
  done
  done
  pass "fm-spawn: actual ship/scout launch commands deliver the worker role contract"
}

assert_claude_launch() {
  local launch=$1 id=$2 brief
  shift 2
  cat > "$FAKEBIN_DIR/claude" <<'SH'
#!/bin/sh
printf '%s\0' "${FM_CLASSIFY_RESERVED_KEY_PREFIXES-unset}" \
  "${CURSOR_AGENT-unset}" "${CURSOR_INVOKED_AS-unset}" "${GEMINI_CLI-unset}" \
  "${CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION-unset}" "${CLAUDE_CODE_SEND_FEEDBACK-unset}" "$@"
SH
  chmod +x "$FAKEBIN_DIR/claude"
  brief=$("$ROOT/bin/fm-operational-input.sh" encode launch-brief < "$HOME_DIR/data/$id/launch-brief.md") \
    || fail "could not encode the generated Claude brief"
  env -i HOME="$HOME_DIR" PATH="$FAKEBIN_DIR:/usr/bin:/bin" FM_CLASSIFY_RESERVED_KEY_PREFIXES=stale- \
    CURSOR_AGENT=1 CURSOR_INVOKED_AS=cursor-agent GEMINI_CLI=1 bash -c "$launch" > "$CASE_DIR/claude.argv" \
    || fail "captured Claude launch failed"
  cmp -s "$CASE_DIR/claude.argv" <(printf '%s\0' pending-reply- unset unset unset false 0 "$@" \
    --settings '{"feedbackDrafts":"off","attribution":{"commit":"","pr":"","sessionUrl":false}}' "$brief") \
    || fail "Claude launch delivered an unexpected environment or arguments"
}

test_claude_permission_mode_bypass_matches_absent_launch() {
  local rec id out status launch
  id=permmode-bypass-z19
  rec=$(make_spawn_case permmode-bypass claude "$id")
  read_case_record "$rec"
  printf 'bypass\n' > "$HOME_DIR/config/claude-permission-mode"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn with claude-permission-mode=bypass should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_claude_launch "$launch" "$id" --dangerously-skip-permissions
  pass "config/claude-permission-mode=bypass launches exactly as an absent file does"
}

test_claude_permission_mode_auto_swaps_only_the_permission_flag() {
  local rec id out status launch
  id=permmode-auto-z20
  rec=$(make_spawn_case permmode-auto claude "$id")
  read_case_record "$rec"
  # Surrounding whitespace is trimmed, so an editor's trailing newline or indent is fine.
  printf '  auto\n' > "$HOME_DIR/config/claude-permission-mode"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn with claude-permission-mode=auto should succeed"
  assert_contains "$out" "spawned $id harness=claude" "auto spawn did not report claude"
  launch=$(cat "$LAUNCH_LOG")
  assert_claude_launch "$launch" "$id" --permission-mode auto
  pass "config/claude-permission-mode=auto replaces --dangerously-skip-permissions with --permission-mode auto"
}

test_claude_permission_mode_auto_reaches_scout_launch() {
  local rec id out status launch
  id=permmode-scout-z21
  rec=$(make_spawn_case permmode-scout claude "$id")
  read_case_record "$rec"
  printf 'auto\n' > "$HOME_DIR/config/claude-permission-mode"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout)
  status=$?
  expect_code 0 "$status" "claude scout spawn with claude-permission-mode=auto should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_claude_launch "$launch" "$id" --permission-mode auto
  pass "config/claude-permission-mode=auto reaches scout launches too"
}

test_claude_permission_mode_invalid_refuses_before_endpoint_or_metadata() {
  local rec id out status
  id=permmode-invalid-z22
  rec=$(make_spawn_case permmode-invalid claude "$id")
  read_case_record "$rec"
  printf 'yolo\n' > "$HOME_DIR/config/claude-permission-mode"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "an unrecognized claude-permission-mode token must refuse the spawn"
  assert_contains "$out" "config/claude-permission-mode holds 'yolo'" "refusal must name the file and the offending token"
  assert_contains "$out" "bypass" "refusal must list bypass as an accepted value"
  assert_contains "$out" "--permission-mode auto" "refusal must list auto as an accepted value"
  [ ! -s "$LAUNCH_LOG" ] || fail "an invalid permission mode must launch nothing (got: $(cat "$LAUNCH_LOG"))"
  assert_absent "$HOME_DIR/state/$id.meta" "refusal must happen before meta is written"
  pass "an unrecognized config/claude-permission-mode token refuses before any endpoint or metadata"
}

test_non_claude_harness_ignores_claude_permission_mode() {
  local rec id out status launch
  id=permmode-codex-z23
  rec=$(make_spawn_case permmode-codex codex "$id")
  read_case_record "$rec"
  printf 'auto\n' > "$HOME_DIR/config/claude-permission-mode"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness codex)
  status=$?
  expect_code 0 "$status" "codex spawn under claude-permission-mode=auto should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "codex " "codex launch did not run codex"
  assert_not_contains "$launch" "--permission-mode" "the claude permission flag must not leak into a codex launch"
  pass "config/claude-permission-mode changes claude launches only"
}

test_worker_launch_delivers_role_scope
# Exercise the emitted command in a real shell with a harmless probe. The fake
# session provider records launch delivery; no model or backend is started.
test_guarded_path_resolves_real_tools() {
  local variant rec id out rc prefix tool launch result expected real_git
  real_git=${FM_REAL_GIT:-$(command -v git)}
  for variant in fresh armed directory-link executable-link other-checkout; do
    id="guarded-path-$variant"
    rec=$(make_spawn_case "$id" codex "$id")
    read_case_record "$rec"
    # The standard spawn fixture bypasses repository-policy setup, while this
    # presence marker exercises the real guarded environment construction.
    printf '{}\n' > "$HOME_DIR/config/repository-policy.json"
    for tool in gh gh-axi; do
      printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN_DIR/$tool"
      chmod +x "$FAKEBIN_DIR/$tool"
    done
    ln -s "$real_git" "$FAKEBIN_DIR/git"
    mkdir -p "$CASE_DIR/aliases" "$CASE_DIR/other/bin/fm-delivery-shims"
    cp "$ROOT"/bin/fm-delivery-shims/{git,gh,gh-axi} "$CASE_DIR/other/bin/fm-delivery-shims/"
    ln -s "$ROOT/bin/fm-delivery-shims" "$CASE_DIR/shims-link"
    for tool in git gh gh-axi; do
      ln -s "$ROOT/bin/fm-delivery-shims/$tool" "$CASE_DIR/aliases/$tool"
    done
    case "$variant" in
      fresh) prefix="$FAKEBIN_DIR" ;;
      armed) prefix="$ROOT/bin/fm-delivery-shims:$FAKEBIN_DIR" ;;
      directory-link) prefix="$CASE_DIR/shims-link:$FAKEBIN_DIR" ;;
      executable-link) prefix="$CASE_DIR/aliases:$FAKEBIN_DIR" ;;
      other-checkout) prefix="$CASE_DIR/other/bin/fm-delivery-shims:$FAKEBIN_DIR" ;;
    esac
    cat > "$CASE_DIR/probe.sh" <<'SH'
#!/bin/sh
printf '%s\n' "$FM_REAL_GIT" "$FM_REAL_GH" "$FM_REAL_GH_AXI"
SH
    out=$(FM_REAL_GIT="$real_git" FM_REAL_GH="$FAKEBIN_DIR/gh" \
      FM_REAL_GH_AXI="$FAKEBIN_DIR/gh-axi" FM_DELIVERY_GUARD_ROOT="$ROOT" \
      run_spawn "$HOME_DIR" "$WT_DIR" "$prefix" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" --mode local-only --yolo off --harness "/bin/sh '$CASE_DIR/probe.sh'"); rc=$?
    expect_code 0 "$rc" "$variant guarded spawn should succeed: $out"
    launch=$(cat "$LAUNCH_LOG")
    result=$(/bin/bash -c "$launch") || fail "$variant launch probe failed"
    expected=$(printf '%s\n' "$FAKEBIN_DIR/git" "$FAKEBIN_DIR/gh" "$FAKEBIN_DIR/gh-axi")
    [ "$result" = "$expected" ] || fail "$variant spawn recorded a shim instead of the real tools: $result"
    pass "spawn delivery: $variant PATH records real Git, gh and gh-axi"
  done
}

test_guarded_path_resolves_real_tools

test_no_profile_keeps_claude_profile_defaults
test_non_cursor_launch_clears_inherited_cursor_markers
test_relative_home_overrides_launch_with_absolute_cross_process_paths
test_home_defaults_preserve_absolute_or_resolve_relative_paths
test_absolute_override_spelling_is_preserved_in_launch_paths
test_unresolvable_relative_overrides_fail_loudly
test_active_dispatch_profile_requires_explicit_harness_for_ship
test_active_dispatch_profile_requires_explicit_harness_for_scout
test_active_dispatch_profile_allows_explicit_harness
test_active_dispatch_profile_allows_positional_harness
test_active_dispatch_profile_allows_raw_launch_command
test_raw_ship_and_scout_keep_their_leading_command() {
  local kind rec id out
  for kind in ship scout; do
    id="profile-shell-$kind"
    rec=$(make_spawn_case "raw-shell-$kind" codex "$id")
    read_case_record "$rec"
    if [ "$kind" = ship ]; then
      out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
        "$id" "$PROJ_DIR" 'exec codex --example') || fail "$kind raw launch failed: $out"
    else
      out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
        "$id" "$PROJ_DIR" 'exec codex --example' --scout) || fail "$kind raw launch failed: $out"
    fi
    assert_contains "$out" "spawned $id harness=exec" "$kind raw launch changed its leading command"
  done
  pass "legacy ship and scout raw launches preserve their leading shell command"
}
test_raw_ship_and_scout_keep_their_leading_command
test_legacy_raw_secondmate_keeps_its_leading_command() {
  local rec id=profile-legacy-raw-mate sm out launch
  rec=$(make_spawn_case legacy-raw-mate codex "$id")
  read_case_record "$rec"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  cat > "$FAKEBIN_DIR/claude" <<'SH'
#!/bin/bash
printf '%s\n' "$FM_HOME" "$FM_SUPERVISION_MODEL" "${CLAUDE_CONFIG_DIR-unset}"
SH
  chmod +x "$FAKEBIN_DIR/claude"
  out=$(FM_TEST_CLAUDE_CONFIG_DIR="$CASE_DIR/primary-claude-config" \
    run_spawn "$HOME_DIR" "$sm" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate --harness 'exec claude') \
    || fail "legacy raw secondmate spawn failed: $out"
  assert_contains "$out" "spawned $id harness=exec" "legacy secondmate changed its recorded adapter"
  launch=$(cat "$LAUNCH_LOG")
  out=$(env -u CLAUDE_CONFIG_DIR PATH="$FAKEBIN_DIR:$PATH" bash -c "$launch") \
    || fail "legacy raw secondmate command did not execute directly"
  [ "$out" = "$(printf '%s\npersistent\nunset' "$sm")" ] \
    || fail "legacy raw secondmate changed its home, supervision, or Claude config: $out"
  pass "a default-off raw secondmate keeps the legacy adapter and environment"
}
test_legacy_raw_secondmate_keeps_its_leading_command
test_claude_threads_model_and_effort
test_codex_threads_model_and_effort
test_codex_omits_invalid_max_effort
test_grok_threads_model_and_reasoning_effort
test_grok_omits_invalid_max_reasoning_effort
test_grok_omits_invalid_xhigh_reasoning_effort
test_cursor_threads_model_workspace_and_omits_effort_axis
test_cursor_refuses_model_absent_from_live_catalog
test_cursor_failed_catalog_probe_does_not_block_spawn
test_cursor_allowlist_refuses_catalog_ids_outside_default_glob
test_cursor_allowlist_refuses_omitted_model
test_cursor_allowlist_refuses_auto_even_when_file_names_it
test_cursor_allowlist_custom_file_can_widen_and_dispatch_cannot_bypass
test_cursor_allowlist_still_binds_when_catalog_probe_fails
test_cursor_allowlist_invalid_file_refuses
test_cursor_allowlist_does_not_consult_quota_axi
test_cursor_allowlist_inherited_by_secondmate
test_opencode_threads_model_and_ignores_effort_axis
test_native_effort_validator_keeps_axes_separate
test_native_pi_ultra_is_explicit_and_model_scoped
test_batch_preserves_native_ultra
test_pi_threads_model_and_max_effort
test_pi_tui_mode_probe_is_safe_for_old_and_new_pi
test_pi_signed_threads_shared_pi_profile_and_preserves_identity
test_pi_signed_missing_binary_refuses_before_endpoint_or_metadata
test_pi_signed_persistent_secondmate_uses_pi_extensions_and_identity
test_batch_forwards_shared_profile_flags
test_claude_forwards_firstmate_config_dir_when_set
test_claude_omits_config_dir_prefix_when_unset
test_claude_permission_mode_bypass_matches_absent_launch
test_claude_permission_mode_auto_swaps_only_the_permission_flag
test_claude_permission_mode_auto_reaches_scout_launch
test_claude_permission_mode_invalid_refuses_before_endpoint_or_metadata
test_non_claude_harness_ignores_claude_permission_mode
test_codex_service_tier_absent_preserves_launch_defaults
test_codex_service_tier_fast_launches_primary_workers || exit $?
test_codex_service_tier_respects_model_bounds || exit $?
test_codex_service_tier_respects_custom_store_allowlist
test_codex_service_tier_respects_pane_credential_allowlist
test_codex_service_tier_rechecks_after_endpoint_setup || exit $?
test_codex_service_tier_rejects_workload_identity
test_codex_service_tier_secondmate_defaults
test_codex_service_tier_falls_back_to_standard
test_claude_launch_ignores_codex_service_tier
test_non_claude_harness_ignores_config_dir
test_claude_crewmate_launch_carries_the_attribution_policy
test_claude_secondmate_launch_carries_the_attribution_policy
test_active_dispatch_profile_does_not_block_secondmate_launch

test_terminal_creation_drops_launch_binding() (
  local dir="$TMP_ROOT/terminal-binding" fakebin name boundary
  local -a binding_names=(
    FM_SESSION_OWNER_ID FM_SESSION_OWNER_HOME FM_SESSION_OWNER_PID FM_SESSION_OWNER_START FM_SESSION_OWNER_KIND
    FM_BOOTSTRAP_NETWORK_LOCK_PID FM_BOOTSTRAP_NETWORK_LOCK_GEN FM_BOOTSTRAP_NETWORK_WORKER_PID
    FM_BOOTSTRAP_NETWORK_WORKER_START FM_TIMEOUT_STARTUP_SCOPE
  )
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/home/config"
  # shellcheck disable=SC2030 # The fake terminal tools are scoped to this subshell.
  export PATH="$fakebin:$PATH" FM_HOME="$dir/home" FM_TEST_TERMINAL_ENV="$dir" FM_ZELLIJ_SESSION=firstmate
  unset TMUX
  for name in "${binding_names[@]}"; do export "$name=fixture-binding"; done

  cat > "$fakebin/tmux" <<'SH'
#!/bin/bash
case "$1" in
  -V) printf 'tmux 3.2\n' ;;
  list-windows|set-window-option) exit 0 ;;
  has-session) exit 1 ;;
  new-session|new-window)
    env > "$FM_TEST_TERMINAL_ENV/tmux-$1"
    if [ "$1" = new-window ]; then printf '@1\n'; fi
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/zellij" <<'SH'
#!/bin/bash
case "$1" in
  --version) printf 'zellij 0.44.0\n' ;;
  list-sessions)
    if [ -f "$FM_TEST_TERMINAL_ENV/zellij-started" ]; then printf 'firstmate\n'; fi
    ;;
  attach)
    env > "$FM_TEST_TERMINAL_ENV/zellij-attach"
    : > "$FM_TEST_TERMINAL_ENV/zellij-started"
    ;;
  --session)
    case "$4" in
      list-tabs) printf '[]\n' ;;
      new-tab) env > "$FM_TEST_TERMINAL_ENV/zellij-new-tab"; printf '3\n' ;;
      list-panes) printf '[{"id":7,"tab_id":3,"is_plugin":false}]\n' ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/tmux" "$fakebin/zellij"
  # shellcheck source=bin/fm-backend.sh
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source tmux || fail 'could not load tmux adapter'
  [ "$(fm_backend_tmux_container_ensure)" = firstmate ] || fail 'could not start the fake tmux server'
  [ "$(fm_backend_tmux_create_task firstmate fm-fixture "$FM_HOME")" = @1 ] || fail 'could not create a fake tmux window'
  fm_backend_source zellij || fail 'could not load Zellij adapter'
  [ "$(fm_backend_zellij_container_ensure)" = firstmate ] || fail 'could not start the fake Zellij server'
  [ "$(fm_backend_zellij_create_task firstmate fm-fixture "$FM_HOME")" = '3 7' ] || fail 'could not create a fake Zellij tab'

  for boundary in tmux-new-session tmux-new-window zellij-attach zellij-new-tab; do
    assert_grep "FM_HOME=$dir/home" "$dir/$boundary" "$boundary did not receive the fixture environment"
    for name in "${binding_names[@]}"; do
      ! grep -q "^$name=" "$dir/$boundary" || fail "$boundary inherited $name"
      [ "${!name}" = fixture-binding ] || fail "$boundary cleared the caller's $name"
    done
  done
  pass 'cold terminal servers and worker windows do not inherit launch bindings'
)

test_terminal_creation_drops_launch_binding || exit 1

echo "# all fm-spawn-dispatch-profile tests passed"

test_secondmate_relaunch_rebinds_the_target_home() {
  local mode=$1 rec id sm out launch first second
  local -a harness_args=()
  if [ "$mode" = raw ]; then harness_args=(--harness 'exec -- codex'); fi
  id=profile-secondmate-owner-$mode
  rec=$(make_spawn_case "owner-relaunch-$mode" codex "$id")
  read_case_record "$rec"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  mkdir -p "$sm/config"
  printf 'launch-v1\n' > "$sm/config/session-lock-owner"
  printf 'launch-v1\n' > "$HOME_DIR/config/session-lock-owner"
  for file in fm-session-launch.sh fm-lock.sh fm-session-lock-lib.sh fm-session-lock-record-lib.sh     fm-session-owner-publish.mjs fm-cursor-lib.sh fm-wake-lib.sh; do
    ln -s "$ROOT/bin/$file" "$sm/bin/$file"
  done
  mv "$FAKEBIN_DIR/tmux" "$FAKEBIN_DIR/tmux-base"
  cat > "$FAKEBIN_DIR/tmux" <<'SH'
#!/bin/bash
case "$*" in
  *'#{pane_current_command}'*) printf 'bash\n'; exit 0 ;;
  *'#{pane_tty}'*) exit 1 ;;
esac
if [ "$1" = send-keys ] && [ "${2:-}" = -t ] && [ "${5:-}" = Enter ]; then
  payload=$4
  case "$payload" in
    'printf '*'.relaunch-path.'*) (set -C; eval "$payload"); exit $? ;;
  esac
fi
exec "${0%/*}/tmux-base" "$@"
SH
  chmod +x "$FAKEBIN_DIR/tmux"
  cat > "$FAKEBIN_DIR/codex" <<'SH'
#!/bin/bash
set -eu
test "$FM_HOME" = "$FM_TEST_SECOND_HOME"
test "$FM_SESSION_OWNER_HOME" = "$FM_HOME"
test "$FM_TEST_PARENT_OWNER" != "$FM_SESSION_OWNER_ID"
"$FM_HOME/bin/fm-lock.sh" >&2
"$FM_HOME/bin/fm-lock.sh" verify > "$FM_HOME/current-generation"
printf '%s\n' "$$" > "$FM_HOME/harness-pid"
setsid -f /bin/bash -c '
  "$FM_HOME/bin/fm-lock.sh" verify > "$FM_HOME/detached-generation"
  printf "%s\n" "$?" > "$FM_HOME/detached-return"
'
for _ in $(seq 1 300); do
  [ ! -s "$FM_HOME/detached-return" ] || break
  sleep 0.05
done
test "$(cat "$FM_HOME/detached-return")" = 0
cmp "$FM_HOME/current-generation" "$FM_HOME/detached-generation"
SH
  chmod +x "$FAKEBIN_DIR/codex"
  out=$(run_spawn "$HOME_DIR" "$sm" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate "${harness_args[@]}") \
    || fail "secondmate fixture spawn failed: $out"
  launch=$(cat "$LAUNCH_LOG")
  run_fake_pane() {
    # The launch binding is read by the fake pane, which uses its own fakebin prefix.
    # shellcheck disable=SC2016,SC2031
    PATH="$FAKEBIN_DIR:$PATH" FM_HOME="$HOME_DIR" FM_TEST_SECOND_HOME="$sm" FM_TEST_PANE_LAUNCH="$1" \
      "$ROOT/bin/fm-session-launch.sh" -- /bin/bash -ec '
        export FM_TEST_PARENT_OWNER=$FM_SESSION_OWNER_ID
        /bin/bash -c "$FM_TEST_PANE_LAUNCH"
      '
  }
  run_fake_pane "$launch" || fail "the first secondmate launch did not acquire its own home"
  first=$(cat "$sm/detached-generation")
  [ "$(cat "$sm/state/.lock")" = "$(cat "$sm/harness-pid")" ] || fail "lock did not bind to the secondmate harness"
  unlink "$sm/detached-return"
  # The fake endpoint disappeared after the first launcher exited.
  unlink "$FAKEBIN_DIR/tmux-base.windows"
  out=$(run_spawn "$HOME_DIR" "$sm" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" --relaunch "${harness_args[@]}") \
    || fail "secondmate fixture relaunch failed: $out"
  launch=$(cat "$LAUNCH_LOG")
  run_fake_pane "$launch" || fail "the relaunched secondmate did not acquire its isolated home"
  second=$(cat "$sm/detached-generation")
  [ -n "$first" ] && [ -n "$second" ] && [ "$first" != "$second" ] || fail "relaunch reused the secondmate generation"
  assert_absent "$HOME_DIR/state/.lock" "secondmate launch used the primary home lock"
  pass "secondmate spawn and relaunch bind a fresh target-home owner with no inherited primary identity"
}

if command -v node >/dev/null 2>&1 && [ "$(uname -s)" = Linux ]; then
  test_secondmate_relaunch_rebinds_the_target_home managed
  test_secondmate_relaunch_rebinds_the_target_home raw
fi
