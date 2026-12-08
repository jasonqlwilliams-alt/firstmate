#!/usr/bin/env bash
# Behavior tests for bin/fm-watcher-liveness.sh and its timer helper.
#
# Every case runs the real check inside a throwaway home. Except where a case
# says otherwise, that home's bin/ holds only the check and the libraries it
# needs: fm-urgent-alert.sh records its arguments instead of alerting, and
# every other fm-*.sh records that it was run, which no case may ever see.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watcher-liveness)
REAL_PATH=$PATH
NOW=$(date +%s)
WATCHER_PID=''

pacific_epoch() {  # <YYYY-MM-DD HH:MM:SS>
  TZ=America/Los_Angeles date -d "$1" +%s 2>/dev/null \
    || TZ=America/Los_Angeles date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s
}

# Sets DIR, FMHOME, ALERTS and FORBIDDEN.
make_world() {  # <name>
  local script name start
  DIR="$TMP_ROOT/$1"
  FMHOME="$DIR/home"
  ALERTS="$DIR/alerts"
  FORBIDDEN="$DIR/forbidden"
  mkdir -p "$FMHOME/bin/backends" "$FMHOME/state" "$FMHOME/config" "$DIR/user" "$DIR/fakebin" "$DIR/claude"
  : > "$ALERTS"
  : > "$FORBIDDEN"
  for script in "$ROOT"/bin/fm-*.sh; do
    name=${script##*/}
    # shellcheck disable=SC2016 # expanded by the stub, not here
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %s >> "$FM_TEST_FORBIDDEN"\n' "$name" > "$FMHOME/bin/$name"
  done
  for name in fm-watcher-liveness.sh fm-watcher-liveness-probe.sh fm-wake-lib.sh fm-session-lock-record-lib.sh fm-backend.sh \
    fm-fresh-session-lib.sh fm-composer-lib.sh fm-transition-lib.sh fm-agent-process-lib.sh \
    fm-herdr-lab-lib.sh fm-session-lock-lib.sh fm-gemini-lib.sh fm-cursor-lib.sh fm-timeout-lib.sh; do
    cp "$ROOT/bin/$name" "$FMHOME/bin/$name"
  done
  cp "$ROOT/bin/backends/herdr.sh" "$FMHOME/bin/backends/"
  cp "$ROOT/bin/fm_watcher_samples.py" "$FMHOME/bin/"
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "home=%s %s\n" "$FM_HOME" "$*" >> "$FM_TEST_ALERTS"' \
    'printf "recorded\n"' > "$FMHOME/bin/fm-urgent-alert.sh"
  chmod +x "$FMHOME"/bin/*
  start=$(bash -c '. "$1"; fm_pid_start_time "$2"' _ "$ROOT/bin/fm-session-lock-record-lib.sh" "$$") || fail "fixture helm start proof"
  printf '%s\n' "$$" > "$FMHOME/state/.lock"
  printf '%s\nstart=%s\n' "$$" "$start" > "$FMHOME/state/.lock.start"
  printf 'phase=launched\nhome=%s\nsession=lab\nworkspace=w1\npane=w1:p1\nterminal=term-1\nherdr_bin=%s\n' \
    "$FMHOME" "$DIR/fakebin/herdr" > "$FMHOME/state/.primary-start"
  printf '%s\n' term-1 > "$DIR/terminal"
  printf '%s\n' term-1 > "$DIR/inventory-terminal"
  cat > "$DIR/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'session list --json --session lab'|'session list --json --session default')
    printf '{"sessions":[{"running":true,"name":"lab"}]}\n' ;;
  'pane list --session lab')
    if [ -e "$FM_TEST_BACKEND/no-mapping" ]; then
      printf '{"result":{"panes":[]}}\n'
    else
      printf '{"result":{"panes":[{"pane_id":"w1:p1","terminal_id":"%s"},{"pane_id":"w1:p2","terminal_id":"term-old"}]}}\n' \
        "$(cat "$FM_TEST_BACKEND/inventory-terminal")"
    fi ;;
  'pane get w1:p1 --session lab')
    printf '{"result":{"pane":{"pane_id":"w1:p1","workspace_id":"w1","terminal_id":"%s","cwd":"%s"}}}\n' \
      "$(cat "$FM_TEST_BACKEND/terminal")" "$FM_TEST_BACKEND/home" ;;
  'pane get w1:p2 --session lab')
    printf '{"result":{"pane":{"pane_id":"w1:p2","workspace_id":"w1","terminal_id":"term-old","cwd":"%s"}}}\n' \
      "$FM_TEST_BACKEND/home" ;;
  'pane process-info --pane w1:p1 --session lab')
    if [ -e "$FM_TEST_BACKEND/no-mapping" ]; then
      shell_pid=$FM_TEST_OWNER
      [ ! -e "$FM_TEST_BACKEND/foreign-owner" ] || shell_pid=2147483647
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p1","shell_pid":%s,"foreground_processes":[{"pid":%s,"name":"claude","argv":["claude"]}]}}}\n' \
        "$shell_pid" "$FM_TEST_OWNER"
    else
      printf '{"result":{"process_info":{"pane_id":"w1:p1","shell_pid":%s}}}\n' "$FM_TEST_OWNER"
    fi ;;
  'pane process-info --pane w1:p2 --session lab')
    printf '{"result":{"process_info":{"pane_id":"w1:p2","shell_pid":2147483647}}}\n' ;;
  'agent get w1:p1 --session lab')
    if [ -e "$FM_TEST_BACKEND/replaced-during-read" ]; then
      printf '%s\n' 2147483647 > "$FM_TEST_BACKEND/home/state/.lock"
    fi
    printf '{"result":{"agent":{"agent_status":"%s","title":"PrivateCase"}}}\n' "$(cat "$FM_TEST_BACKEND/status")" ;;
  'agent get w1:p2 --session lab')
    printf '{"result":{"agent":{"agent_status":"working"}}}\n' ;;
  *) printf 'herdr %s\n' "$*" >> "$FM_TEST_FORBIDDEN"; exit 1 ;;
esac
SH
  chmod +x "$DIR/fakebin/herdr"
  helm idle
}

helm() { printf '%s\n' "$1" > "$DIR/status"; }

beat() {  # <epoch>
  : > "$FMHOME/state/.last-watcher-beat"
  fm_touch_epoch "$1" "$FMHOME/state/.last-watcher-beat"
}

# A live process holding the home's watcher lock, as the real watcher records it.
start_watcher() {
  local lock="$FMHOME/state/.watch.lock" identity='' i
  sleep 120 &
  WATCHER_PID=$!
  for ((i = 0; i < 50; i++)); do
    case "$(ps -p "$WATCHER_PID" -o command= 2>/dev/null)" in *'sleep 120'*) break ;; esac
    sleep 0.1
  done
  identity=$(FM_WAKE_NO_MKDIR=1 bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$WATCHER_PID")
  mkdir -p "$lock"
  printf '%s\n' "$WATCHER_PID" > "$lock/pid"
  printf '%s\n' "$FMHOME" > "$lock/fm-home"
  printf '%s\n' "$FMHOME/bin/fm-watch.sh" > "$lock/watcher-path"
  printf '%s\n' "$identity" > "$lock/pid-identity"
}

stop_watcher() {
  kill "$WATCHER_PID" 2>/dev/null || fail "the fixture watcher was no longer running"
  wait "$WATCHER_PID" 2>/dev/null
  WATCHER_PID=''
}

# Sets OUT and RC. Overrides pointing at another home must not matter.
tick() {  # [epoch]
  RC=0
  OUT=$(env PATH="$DIR/fakebin:$REAL_PATH" HOME="$DIR/user" XDG_STATE_HOME="$DIR/memory" \
    FM_HOME="$DIR/elsewhere" FM_STATE_OVERRIDE="$DIR/elsewhere/state" FM_ROOT_OVERRIDE="$DIR/elsewhere" \
    FM_CONFIG_OVERRIDE="$DIR/elsewhere/config" FM_LIVENESS_NOW="${1:-$NOW}" \
    FM_TEST_ALERTS="$ALERTS" FM_TEST_FORBIDDEN="$FORBIDDEN" FM_TEST_BACKEND="$DIR" FM_TEST_OWNER="$$" \
    "$FMHOME/bin/fm-watcher-liveness.sh" --home "$FMHOME" 2>&1) || RC=$?
  [ ! -s "$FORBIDDEN" ] || fail "the check ran a script it must never run: $(cat "$FORBIDDEN")"
}

tick_range() {
  local at
  for ((at = $1; at <= $2; at += 300)); do
    tick "$at"
    expect_code 0 "$RC" "scheduled tick at $at: $OUT"
  done
}

alerts() {  # <kind>
  grep -c -- "--task-id main-$1-" "$ALERTS" || true
}

expect_alerts() {  # <watcher-down> <helm-waiting-on-human> <message>
  assert_equals "$1" "$(alerts watcher-down)" "$3: watcher alerts"
  assert_equals "$2" "$(alerts helm-waiting-on-human)" "$3: card alerts"
}

# Every path under the home with its type, mode, size, times and content.
fingerprint() {  # <dir>
  python3 - "$1" <<'PY'
import hashlib, os, sys
for base, dirs, files in os.walk(sys.argv[1]):
    dirs.sort()
    for name in [""] + sorted(files):
        path = os.path.join(base, name) if name else base
        info = os.lstat(path)
        body = hashlib.sha256(open(path, "rb").read()).hexdigest() if name else ""
        print(path, oct(info.st_mode), info.st_size if name else "", info.st_mtime_ns, body)
PY
}

test_healthy_is_silent() {
  make_world healthy
  start_watcher
  beat "$NOW"
  tick
  expect_code 0 "$RC" "healthy tick: $OUT"
  expect_alerts 0 0 "a healthy watcher and no card"
  stop_watcher
  pass "healthy: no alert"
}

test_watcher_down_alerts_once_per_outage() {
  make_world down
  beat "$((NOW - 600))"
  tick
  expect_alerts 0 0 "no watcher but a ten minute old beat"
  beat "$((NOW - 1200))"
  tick
  expect_code 0 "$RC" "watcher-down tick: $OUT"
  expect_alerts 1 0 "no watcher and a twenty minute old beat"
  assert_grep "home=$FMHOME " "$ALERTS" "the alert did not use the checked home"
  assert_grep '20 minutes ago' "$ALERTS" "the alert did not say how long"
  tick "$((NOW + 300))"
  tick "$((NOW + 36000))"
  expect_alerts 1 0 "later ticks of the same outage"
  beat "$((NOW - 1000))"
  tick
  expect_alerts 2 0 "a second outage after a new beat"
  pass "watcher down: one alert per outage"
}

test_beating_lock_holder_is_required() {
  make_world hung
  start_watcher
  beat "$((NOW - 1200))"
  tick
  expect_alerts 1 0 "a lock holder that stopped beating"
  stop_watcher

  make_world dead-holder
  start_watcher
  stop_watcher
  beat "$((NOW - 1200))"
  tick
  expect_alerts 1 0 "a lock left by a dead watcher"

  make_world no-beat
  tick
  expect_alerts 0 0 "a home that never left a beat"
  pass "watcher down: stale beats from hung or dead watchers alert"
}

test_card_and_watcher_down_alert_both() {
  make_world both
  beat "$((NOW - 1200))"
  helm blocked
  tick_range "$((NOW - 3900))" "$NOW"
  expect_code 0 "$RC" "both tick: $OUT"
  expect_alerts 1 1 "an old prompt and no watcher"
  tick "$((NOW + 300))"
  expect_alerts 1 1 "the next tick of the same two problems"
  pass "human prompt plus watcher down: both alerts"
}

test_card_only_alerts_card_only() {
  make_world card
  start_watcher
  beat "$NOW"
  helm blocked
  tick_range "$((NOW - 3600))" "$NOW"
  expect_alerts 0 0 "a prompt observed blocked for exactly 60 minutes"
  tick "$((NOW + 60))"
  expect_code 0 "$RC" "prompt tick: $OUT"
  expect_alerts 0 1 "a prompt observed for 61 minutes with a healthy watcher"
  assert_grep 'Helm waiting on a human prompt.' "$ALERTS" "generic prompt alert"
  assert_no_grep PrivateCase "$ALERTS" "prompt title in alert arguments"
  assert_no_grep PrivateCase <(printf '%s\n' "$OUT") "prompt title in check output"
  tick "$((NOW + 360))"
  expect_alerts 0 1 "the same prompt on a later tick"
  helm working
  tick "$((NOW + 700))"
  expect_alerts 0 1 "a helm that went back to work"
  helm blocked
  tick "$((NOW + 800))"
  tick_range "$((NOW + 1100))" "$((NOW + 4400))"
  expect_alerts 0 1 "a newer prompt that is not yet 60 minutes old"
  tick "$((NOW + 4500))"
  expect_alerts 0 2 "a second prompt past 60 minutes"
  stop_watcher
  pass "recorded terminal supplies card or permission waits without a transcript"
}

test_poll_outage_resets_wait_and_dedupe() {
  local outage already_alerted
  for outage in failed missed; do
    make_world "prompt-read-$outage"
    helm blocked
    if [ "$outage" = failed ]; then
      tick_range "$NOW" "$((NOW + 3900))"
      already_alerted=1
      helm unknown
      tick "$((NOW + 4200))"
      expect_code 1 "$RC" "the read between two prompts failed"
    else
      tick_range "$NOW" "$((NOW + 3600))"
      already_alerted=0
    fi
    expect_alerts 0 "$already_alerted" "alerts before the second prompt"
    helm blocked
    tick "$((NOW + 4500))"
    expect_alerts 0 "$already_alerted" "the second prompt must start its own clock"
    tick_range "$((NOW + 4800))" "$((NOW + 8100))"
    expect_alerts 0 "$already_alerted" "the second prompt reached exactly 60 minutes"
    tick "$((NOW + 8400))"
    expect_alerts 0 "$((already_alerted + 1))" "the old episode cannot suppress the second prompt"
  done
  pass "a failed or missed tick separates two prompts on the same helm"
}

test_prompt_requires_verified_owner_and_endpoint() {
  local proof token
  make_world identity
  helm blocked
  tick "$((NOW - 7200))"
  printf '%s\nstart=invalid\n' "$$" > "$FMHOME/state/.lock.start"
  tick
  expect_code 1 "$RC" "a recycled PID without matching start proof"
  expect_alerts 0 0 "a prompt attributed to the wrong process"

  proof="$FMHOME/state/.lock.owner.$$"
  token=$(bash -c '. "$1"; fm_session_owner_token "$2"' _ "$ROOT/bin/fm-session-lock-record-lib.sh" "$$") ||
    fail "fixture launch owner token"
  printf 'v1\n' > "$FMHOME/state/.lock.owner-format"
  printf 'v1\t%s\t%s\tnative\t%s\t%064d\n' "$$" "${token%:*}:1" "$FMHOME" 0 > "$proof"
  tick
  expect_code 1 "$RC" "a launch-bound owner with stale proof"
  expect_alerts 0 0 "stale launch proof cannot authorize a prompt alert"

  printf 'v1\t%s\t%s\tnative\t%s\t%064d\n' "$$" "$token" "$FMHOME" 0 > "$proof"
  tick "$((NOW + 300))"
  printf '%s\n' term-replaced > "$DIR/terminal"
  tick "$((NOW + 4000))"
  expect_code 1 "$RC" "replaced endpoint"
  expect_alerts 0 0 "replacement pane cannot supply the helm prompt"
  pass "waiting requires the current owner and the recorded terminal"
}

test_unreadable_helm_status_is_loud() {
  make_world unreadable
  beat "$((NOW - 1200))"
  helm unknown
  tick
  expect_code 1 "$RC" "an unknown status"
  assert_contains "$OUT" 'could not read the helm prompt state' "an unreadable helm state was not reported"
  expect_alerts 1 0 "the watcher half still runs"
  pass "an unreadable terminal status never supplies a prompt"
}

test_direct_launch_and_stale_receipt_use_lock_holder() {
  make_world direct
  # shellcheck disable=SC2016
  printf '%s\n' '#!/usr/bin/env bash' 'printf "stale client was used\n" >> "$FM_TEST_FORBIDDEN"; exit 1' \
    > "$DIR/stale-herdr"
  chmod +x "$DIR/stale-herdr"
  printf 'phase=launched\nhome=%s\nsession=lab\nworkspace=w1\npane=w1:p2\nterminal=term-old\nherdr_bin=%s\n' \
    "$FMHOME" "$DIR/stale-herdr" > "$FMHOME/state/.primary-start"
  helm blocked
  tick "$((NOW - 3900))"
  expect_code 0 "$RC" "probe with a receipt for the wrong pane: $OUT"
  python3 -c 'import os, sys; os.unlink(sys.argv[1])' "$FMHOME/state/.primary-start"
  tick_range "$((NOW - 3600))" "$NOW"
  expect_code 0 "$RC" "probe with no receipt: $OUT"
  expect_alerts 0 1 "the two checks observe the same lock holder's wait"
  pass "stale and missing launch receipts follow the live lock holder"
}

test_live_receipt_is_fallback() {
  make_world receipt
  : > "$DIR/no-mapping"
  helm blocked
  cp "$FMHOME/state/.lock" "$DIR/original-lock"
  printf '%s\n' 2147483647 > "$FMHOME/state/.lock"
  tick "$((NOW - 4500))"
  expect_code 1 "$RC" "a receipt and agent without a live owner cannot supply prompt state"
  cp "$DIR/original-lock" "$FMHOME/state/.lock"
  : > "$DIR/foreign-owner"
  tick "$((NOW - 4400))"
  expect_code 1 "$RC" "the receipt pane does not contain the live owner"
  rm "$DIR/foreign-owner"
  tick "$((NOW - 4200))"
  expect_code 0 "$RC" "live receipt when mapping is unavailable: $OUT"
  : > "$DIR/replaced-during-read"
  tick
  expect_code 1 "$RC" "the lock changed while the prompt was read"
  expect_alerts 0 0 "a replaced owner cannot send a prompt alert"
  rm "$DIR/replaced-during-read"
  cp "$DIR/original-lock" "$FMHOME/state/.lock"
  tick
  expect_code 0 "$RC" "the restored lock owner can be observed again"
  expect_alerts 0 0 "a failed read resets the fallback prompt clock too"
  tick_range "$((NOW + 300))" "$((NOW + 3900))"
  expect_alerts 0 1 "live receipt can establish the endpoint without inventory"
  pass "the recorded pane is used only when live mapping is unavailable"
}

test_check_never_arms_restarts_or_acks() {
  local before ledger
  make_world readonly
  start_watcher
  beat "$((NOW - 1200))"
  helm blocked
  mkdir -p "$FMHOME/state/inbox"
  printf 'note\n' > "$FMHOME/state/inbox/note-1"
  printf '1\tsignal\tpending\n' > "$FMHOME/state/.wake-queue"
  printf 'pending:downtime\n' > "$FMHOME/state/.watcher-down"
  printf 'started_at=1\tended_at=2\n' > "$FMHOME/state/.watch-cycle-exits.log"
  before=$(fingerprint "$DIR/home"; fingerprint "$DIR/claude")
  tick_range "$((NOW - 3900))" "$NOW"
  tick "$((NOW + 300))"
  expect_alerts 1 1 "the read-only case must really have alerted"
  ledger=$(printf '%s\n' "$DIR/memory/firstmate-watcher-liveness"/watcher-samples-*.tsv)
  assert_grep "$NOW"$'\tn\t1200' "$ledger" "a down tick records the independent beacon age"
  assert_equals 15 "$(grep -c $'\t' "$ledger")" "every scheduled tick is recorded"
  assert_equals "$before" "$(fingerprint "$DIR/home"; fingerprint "$DIR/claude")" \
    "the check changed the home or the transcript"
  # tick already fails if anything but the alert ran; stop_watcher fails if
  # the lock holder was killed.
  stop_watcher
  printf 'protected ledger target\n' > "$FMHOME/state/ledger-target"
  ln -sf "$FMHOME/state/ledger-target" "$ledger"
  tick "$((NOW + 600))"
  expect_code 1 "$RC" "a sample ledger alias into the checked home"
  assert_equals 'protected ledger target' "$(cat "$FMHOME/state/ledger-target")" "the ledger alias cannot write into the home"

  make_world inside
  RC=0
  OUT=$(XDG_STATE_HOME="$FMHOME/state" "$FMHOME/bin/fm-watcher-liveness.sh" --home "$FMHOME" 2>&1) || RC=$?
  expect_code 2 "$RC" "alert memory inside the checked home"
  ln -s "$FMHOME/state" "$DIR/memo-alias"
  RC=0
  OUT=$(XDG_STATE_HOME="$DIR/memo-alias" "$FMHOME/bin/fm-watcher-liveness.sh" --home "$FMHOME" 2>&1) || RC=$?
  expect_code 2 "$RC" "a symlinked memo directory inside the checked home"
  mkdir -p "$DIR/memory/firstmate-watcher-liveness"
  printf 'private\n' > "$FMHOME/state/protected"
  ln -s "$FMHOME/state/protected" "$DIR/memory/firstmate-watcher-liveness/watcher-down"
  beat "$((NOW - 1200))"
  tick
  expect_code 2 "$RC" "a memo slot pointing into the checked home"
  assert_equals private "$(cat "$FMHOME/state/protected")" "memo alias modified a home file"
  pass "no rearm: nothing is armed, restarted, acknowledged or written in the home"
}

# The shape of the Saturday 12/5 outage, with rounded times: the watcher's last
# beat was just before 4:11 PM, one card was open until 4:19 PM, the next opened
# at 4:22 PM and was not answered until Sunday morning.
test_replay_of_saturday_gap() {
  local at first_down='' first_card=''
  make_world replay
  beat "$(pacific_epoch '2026-12-05 16:10:45')"
  at=$(pacific_epoch '2026-12-05 16:15:00')
  while [ "$at" -le "$(pacific_epoch '2026-12-05 18:00:00')" ]; do
    if [ "$at" -lt "$(pacific_epoch '2026-12-05 16:19:00')" ]; then
      helm blocked
    elif [ "$at" -lt "$(pacific_epoch '2026-12-05 16:22:00')" ]; then
      helm working
    else
      helm blocked
    fi
    tick "$at"
    [ -n "$first_down" ] || [ "$(alerts watcher-down)" = 0 ] || first_down=$at
    [ -n "$first_card" ] || [ "$(alerts helm-waiting-on-human)" = 0 ] || first_card=$at
    at=$((at + 300))
  done
  assert_equals "$(pacific_epoch '2026-12-05 16:25:00')" "$first_down" "replay watcher alert time"
  assert_equals "$(pacific_epoch '2026-12-05 17:30:00')" "$first_card" "replay card alert time"
  tick "$(pacific_epoch '2026-12-06 07:10:00')"
  expect_alerts 1 1 "the whole replayed outage"
  pass "replay of Sat 12/5: watcher alert at 4:25 PM PT, prompt alert at 5:30 PM PT, one of each"
}

test_alert_is_a_spur_packet_and_retries_until_delivered() {
  local inbox packet card_packet last_beat
  make_world packet
  last_beat=$(pacific_epoch '2026-03-03 10:00:00')
  cp "$ROOT/bin/fm-urgent-alert.sh" "$FMHOME/bin/fm-urgent-alert.sh"
  inbox="$DIR/router"
  beat "$last_beat"
  tick
  expect_code 1 "$RC" "undeliverable alert"
  assert_contains "$OUT" 'alert NOT delivered' "an undelivered alert was not reported"
  mkdir -p "$inbox"
  printf '%s\n' "$inbox" > "$FMHOME/config/packet-router-inbox"
  tick
  expect_code 0 "$RC" "deliverable alert: $OUT"
  packet="$inbox/pkt-urgent-main-watcher-down-$last_beat.md"
  assert_present "$packet" "no packet was written"
  assert_grep 'role_target: spur' "$packet" "the packet is not for Spur"
  assert_grep 'why: No healthy main watcher: its last beat was 2026-03-03 10:00 AM PT' "$packet" "packet why"
  assert_grep 'action_hint: Check the helm terminal' "$packet" "packet action hint"
  rm -f -- "${packet:?}"
  tick
  assert_absent "$packet" "a delivered alert was sent again"
  helm blocked
  tick_range "$((NOW + 300))" "$((NOW + 4200))"
  card_packet=$(printf '%s\n' "$inbox"/pkt-urgent-main-helm-waiting-on-human-*.md)
  assert_grep 'role_target: spur' "$card_packet" "the card alert is not for Spur"
  assert_grep 'why: Helm waiting on a human prompt.' "$card_packet" "card age in Spur"
  assert_no_grep PrivateCase "$card_packet" "private header in Spur"
  pass "alert: a Spur packet, retried until it is delivered"
}

test_usage_errors() {
  make_world usage
  RC=0
  OUT=$(env -u FM_HOME "$FMHOME/bin/fm-watcher-liveness.sh" 2>&1) || RC=$?
  expect_code 2 "$RC" "no home named"
  RC=0
  OUT=$("$FMHOME/bin/fm-watcher-liveness.sh" --home "$DIR/user" 2>&1) || RC=$?
  expect_code 2 "$RC" "a directory that is not a home"
  pass "usage: the home must be named and be a home"
}

# --- timer helper -----------------------------------------------------------

timer() {
  RC=0
  OUT=$(env PATH="$DIR/fakebin:$REAL_PATH" HOME="$DIR/user" XDG_CONFIG_HOME="$DIR/xdg" \
    CLAUDE_CONFIG_DIR="$TIMER_CLAUDE" FM_TEST_TIMER_STATE="$DIR/enabled" FM_TEST_INSTALL_DAY="$INSTALL_DAY" \
    FM_TEST_UNITS="$UNITS" \
    FM_TEST_ALERTS="$ALERTS" FM_TEST_FORBIDDEN="$FORBIDDEN" FM_TEST_BACKEND="$DIR" FM_TEST_OWNER="$$" \
    "$DIR/installer/bin/fm-watcher-liveness-timer.sh" "$@" 2>&1) || RC=$?
}

make_timer_world() {  # <name>
  make_world "$1"
  fm_fakebin "$DIR" >/dev/null
  mkdir -p "$DIR/enabled" "$DIR/installer/bin" "$DIR/installer/data"
  INSTALL_DAY=2026-12-07
  TIMER_CLAUDE="$DIR/claude"
  cp "$ROOT/bin/fm-watcher-liveness-timer.sh" "$DIR/installer/bin/"
  cp -R "$ROOT/bin/systemd" "$DIR/installer/bin/"
  cat > "$DIR/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
[ "$1" = --user ] || exit 2
case "$2" in
  daemon-reload) exit 0 ;;
  enable|disable)
    [ "$3" = --now ] || exit 2
    if [ "$2" = enable ]; then touch "$FM_TEST_TIMER_STATE/$4"
    else rm -f "$FM_TEST_TIMER_STATE/$4"; fi ;;
  stop)
    [ -f "$FM_TEST_UNITS/$3" ] && [ ! -e "$FM_TEST_TIMER_STATE/${3%.service}.timer" ] || exit 2
    rm -f "$FM_TEST_TIMER_STATE/$3" ;;
  is-enabled|is-active)
    [ -e "$FM_TEST_TIMER_STATE/$3" ] || exit 1
    if [ "$2" = is-enabled ]; then echo enabled
    else echo active; fi ;;
  *) exit 2 ;;
esac
SH
  printf '%s\n' '#!/usr/bin/env bash' 'echo no' > "$DIR/fakebin/loginctl"
  # shellcheck disable=SC2016
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$FM_TEST_INSTALL_DAY"' > "$DIR/fakebin/date"
  chmod +x "$DIR/fakebin/systemctl" "$DIR/fakebin/loginctl" "$DIR/fakebin/date"
  UNITS="$DIR/xdg/systemd/user"
}

test_timer_install_status_uninstall() {
  make_timer_world timer
  timer install --home "$FMHOME"
  expect_code 2 "$RC" "install into a home without the stop log"
  assert_absent "$UNITS" "a refused install wrote unit files"
  assert_equals '' "$(ls "$DIR/enabled")" "a refused install enabled a timer"

  cp "$ROOT/bin/fm-stop-log.py" "$FMHOME/bin/"
  timer install --home "$FMHOME"
  expect_code 0 "$RC" "install: $OUT"
  assert_unit_contract "$DIR/installer/data" "$DIR/claude" 2026-12-07
  timer status
  assert_contains "$OUT" 'fm-watcher-liveness.timer: installed, enabled, active' "status of liveness timer"
  assert_contains "$OUT" 'fm-stop-log.timer: installed, enabled, active' "status of daily timer"

  mkdir -p "$DIR/other-claude"
  TIMER_CLAUDE="$DIR/other-claude"
  INSTALL_DAY=2026-12-10
  timer install --home "$FMHOME"
  expect_code 0 "$RC" "reinstall for the same destination: $OUT"
  assert_unit_contract "$DIR/installer/data" "$DIR/other-claude" 2026-12-07

  : > "$UNITS/unrelated.timer"
  touch "$DIR/enabled/fm-watcher-liveness.service" "$DIR/enabled/fm-stop-log.service"
  touch "$DIR/enabled/unrelated.service"
  timer uninstall
  expect_code 0 "$RC" "uninstall: $OUT"
  assert_equals unrelated.service "$(ls "$DIR/enabled")" "both timers and running services are stopped"
  assert_equals unrelated.timer "$(ls "$UNITS")" "uninstall did not remove exactly its own units"
  timer status
  assert_contains "$OUT" 'fm-watcher-liveness.timer: not installed' "status after uninstall"
  assert_contains "$OUT" 'fm-stop-log.timer: not installed' "daily status after uninstall"
  timer uninstall
  expect_code 0 "$RC" "a second uninstall"
  pass "timer: install, status and uninstall"
}

assert_unit_contract() {  # <log-dir> <claude-dir> <first-day>
  python3 - "$UNITS" "$FMHOME" "$1" "$2" "$3" <<'PY' || fail "installed unit contract"
import configparser
from pathlib import Path
import shlex
import sys

units, helm, logs, claude, first_day = sys.argv[1:]

def load(name):
    unit = configparser.ConfigParser(interpolation=None)
    with (Path(units) / name).open() as stream:
        unit.read_file(stream)
    return unit

for name, command, argv, calendar in (
    ("fm-watcher-liveness", "fm-watcher-liveness.sh", [], "*:0/5"),
    ("fm-stop-log", "fm-stop-log.py", ["--out-dir", logs, "--catch-up-from", first_day],
     "*-*-* 00:10:00 America/Los_Angeles"),
):
    service = load(name + ".service")["Service"]
    assert service["Type"] == "oneshot", service
    assert shlex.split(service["ExecStart"]) == [f"{helm}/bin/{command}", "--home", helm, *argv]
    if name == "fm-stop-log":
        assert shlex.split(service["Environment"]) == [f"CLAUDE_CONFIG_DIR={claude}",
                                                        "PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin"]
    timer = load(name + ".timer")
    assert timer["Timer"]["OnCalendar"] == calendar
    assert timer["Timer"].get("Unit", name + ".service") == name + ".service"
    assert timer["Timer"].getboolean("Persistent", False) == (name == "fm-stop-log")
    assert timer["Install"]["WantedBy"].split() == ["timers.target"]
PY
}

test_timer_refuses_unsafe_paths() {
  make_timer_world 'unsafe'
  mkdir -p "$DIR/has space/state"
  cp "$ROOT/bin/fm-stop-log.py" "$FMHOME/bin/"
  cp -R "$FMHOME/bin" "$DIR/has space/bin"
  timer install --home "$DIR/has space"
  expect_code 2 "$RC" "a home path with a space"
  assert_contains "$OUT" 'a character a unit file cannot carry plainly' "unit-path validation refused the otherwise installable home"
  timer install
  expect_code 2 "$RC" "install without a home"
  timer bogus
  expect_code 2 "$RC" "an unknown command"
  assert_equals '' "$(ls "$DIR/enabled")" "a refused command enabled a timer"
  pass "timer: refuses what a unit file cannot carry"
}

test_healthy_is_silent
test_watcher_down_alerts_once_per_outage
test_beating_lock_holder_is_required
test_card_and_watcher_down_alert_both
test_card_only_alerts_card_only
test_poll_outage_resets_wait_and_dedupe
test_prompt_requires_verified_owner_and_endpoint
test_unreadable_helm_status_is_loud
test_direct_launch_and_stale_receipt_use_lock_holder
test_live_receipt_is_fallback
test_check_never_arms_restarts_or_acks
test_replay_of_saturday_gap
test_alert_is_a_spur_packet_and_retries_until_delivered
test_usage_errors
test_timer_install_status_uninstall
test_timer_refuses_unsafe_paths
