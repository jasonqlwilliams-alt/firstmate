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

iso() {  # <epoch>
  TZ=UTC0 date -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || TZ=UTC0 date -r "$1" +%Y-%m-%dT%H:%M:%S.000Z
}

pacific_epoch() {  # <YYYY-MM-DD HH:MM:SS>
  TZ=America/Los_Angeles date -d "$1" +%s 2>/dev/null \
    || TZ=America/Los_Angeles date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s
}

# Sets DIR, FMHOME, ALERTS, FORBIDDEN and TRANSCRIPT.
make_world() {  # <name>
  local script name slug
  DIR="$TMP_ROOT/$1"
  FMHOME="$DIR/home"
  ALERTS="$DIR/alerts"
  FORBIDDEN="$DIR/forbidden"
  mkdir -p "$FMHOME/bin" "$FMHOME/state" "$FMHOME/config" "$DIR/user"
  : > "$ALERTS"
  : > "$FORBIDDEN"
  for script in "$ROOT"/bin/fm-*.sh; do
    name=${script##*/}
    # shellcheck disable=SC2016 # expanded by the stub, not here
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %s >> "$FM_TEST_FORBIDDEN"\n' "$name" > "$FMHOME/bin/$name"
  done
  for name in fm-watcher-liveness.sh fm-wake-lib.sh fm-session-lock-record-lib.sh fm_helm_transcript.py; do
    cp "$ROOT/bin/$name" "$FMHOME/bin/$name"
  done
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "home=%s %s\n" "$FM_HOME" "$*" >> "$FM_TEST_ALERTS"' \
    'printf "recorded\n"' > "$FMHOME/bin/fm-urgent-alert.sh"
  chmod +x "$FMHOME"/bin/*
  slug=$(printf '%s' "$FMHOME" | sed 's/[^A-Za-z0-9]/-/g')
  TRANSCRIPT="$DIR/claude/projects/$slug/11111111-2222-3333-4444-555555555555.jsonl"
  mkdir -p "${TRANSCRIPT%/*}" "$DIR/claude/sessions"
  say "$((NOW - 90000))" first
  helm busy "$((NOW - 90000))"
}

# The status Claude Code keeps for the live session holding the home's lock.
# This test's own shell stands in for that process.
helm() {  # <status> <since-epoch>
  printf '%s\n' "$$" > "$FMHOME/state/.lock"
  printf '{"pid":%s,"sessionId":"11111111-2222-3333-4444-555555555555","cwd":"%s","status":"%s","statusUpdatedAt":%s000}\n' \
    "$$" "$FMHOME" "$1" "$2" > "$DIR/claude/sessions/$$.json"
}

# Transcript records, in the shape Claude Code writes them.
say() {  # <epoch> <message-id>
  printf '{"type":"assistant","isSidechain":false,"timestamp":"%s","message":{"id":"%s","content":[{"type":"text","text":"ok"}]}}\n' \
    "$(iso "$1")" "$2" >> "$TRANSCRIPT"
}

open_card() {  # <epoch> <tool-id> <header> [sidechain]
  printf '{"type":"assistant","isSidechain":%s,"timestamp":"%s","message":{"id":"msg-%s","content":[{"type":"tool_use","id":"%s","name":"AskUserQuestion","input":{"questions":[{"header":"%s","question":"Which one?"}]}}]}}\n' \
    "${4:-false}" "$(iso "$1")" "$2" "$2" "$3" >> "$TRANSCRIPT"
}

answer_card() {  # <epoch> <tool-id>
  printf '{"type":"user","isSidechain":false,"timestamp":"%s","message":{"content":[{"type":"tool_result","tool_use_id":"%s","content":"answered"}]}}\n' \
    "$(iso "$1")" "$2" >> "$TRANSCRIPT"
}

stop_turn() {  # <epoch>
  printf '{"type":"system","subtype":"stop_hook_summary","isSidechain":false,"timestamp":"%s"}\n' \
    "$(iso "$1")" >> "$TRANSCRIPT"
}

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
  OUT=$(env HOME="$DIR/user" XDG_STATE_HOME="$DIR/memory" CLAUDE_CONFIG_DIR="$DIR/claude" \
    FM_HOME="$DIR/elsewhere" FM_STATE_OVERRIDE="$DIR/elsewhere/state" FM_ROOT_OVERRIDE="$DIR/elsewhere" \
    FM_CONFIG_OVERRIDE="$DIR/elsewhere/config" FM_LIVENESS_NOW="${1:-$NOW}" \
    FM_TEST_ALERTS="$ALERTS" FM_TEST_FORBIDDEN="$FORBIDDEN" \
    "$FMHOME/bin/fm-watcher-liveness.sh" --home "$FMHOME" 2>&1) || RC=$?
  [ ! -s "$FORBIDDEN" ] || fail "the check ran a script it must never run: $(cat "$FORBIDDEN")"
}

alerts() {  # <kind>
  grep -c -- "--task-id main-$1-" "$ALERTS" || true
}

expect_alerts() {  # <watcher-down> <helm-card> <message>
  assert_equals "$1" "$(alerts watcher-down)" "$3: watcher alerts"
  assert_equals "$2" "$(alerts helm-card)" "$3: card alerts"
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
  expect_alerts 1 0 "a home that never left a beat"
  pass "watcher down: a hung, dead or never-started watcher alerts"
}

test_card_and_watcher_down_alert_both() {
  make_world both
  beat "$((NOW - 1200))"
  helm waiting "$((NOW - 4200))"
  tick
  expect_code 0 "$RC" "both tick: $OUT"
  expect_alerts 1 1 "an old card and no watcher"
  tick "$((NOW + 300))"
  expect_alerts 1 1 "the next tick of the same two problems"
  pass "card open plus watcher down: both alerts"
}

test_card_only_alerts_card_only() {
  make_world card
  start_watcher
  beat "$NOW"
  # Claude keeps the card out of the transcript until it is answered.
  helm waiting "$((NOW - 3600))"
  tick
  expect_alerts 0 0 "a card open for exactly 60 minutes"
  tick "$((NOW + 60))"
  expect_code 0 "$RC" "card tick: $OUT"
  expect_alerts 0 1 "a card open for 61 minutes with a healthy watcher"
  assert_grep 'Helm blocked on a human card since' "$ALERTS" "the alert did not say what is wrong"
  tick "$((NOW + 600))"
  expect_alerts 0 1 "the same card on a later tick"
  helm busy "$((NOW + 700))"
  tick "$((NOW + 7000))"
  expect_alerts 0 1 "a helm that went back to work"
  helm waiting "$((NOW + 800))"
  tick "$((NOW + 4000))"
  expect_alerts 0 1 "a newer card that is not yet 60 minutes old"
  tick "$((NOW + 4500))"
  assert_equals 2 "$(alerts helm-card)" "a second card past 60 minutes"
  stop_watcher
  pass "card only, watcher healthy: card alert only"
}

test_closed_cards_do_not_alert() {
  make_world closed
  start_watcher
  beat "$NOW"
  open_card "$((NOW - 9000))" toolu_answered Answered
  answer_card "$((NOW - 8000))" toolu_answered
  open_card "$((NOW - 7900))" toolu_turn_over TurnOver
  stop_turn "$((NOW - 7800))"
  open_card "$((NOW - 7700))" toolu_moved_on MovedOn
  say "$((NOW - 7600))" later
  open_card "$((NOW - 7500))" toolu_side Sidechain true
  printf '{"type":"assistant","timest' >> "$TRANSCRIPT"
  tick
  expect_code 0 "$RC" "closed-cards tick: $OUT"
  expect_alerts 0 0 "answered, abandoned and subagent cards"
  stop_watcher
  pass "card: answered, abandoned and subagent cards stay quiet"
}

test_either_record_can_show_the_card() {
  make_world either
  start_watcher
  beat "$NOW"
  # A newer transcript from some other session in the same home.
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"x","content":[]}}\n' "$(iso "$NOW")" \
    > "${TRANSCRIPT%/*}/99999999-2222-3333-4444-555555555555.jsonl"
  open_card "$((NOW - 7200))" toolu_shown Budget
  fm_touch_epoch "$((NOW - 7200))" "$TRANSCRIPT"
  tick
  expect_alerts 0 1 "a card only the helm's transcript shows"
  assert_grep 'Helm blocked on a human card (Budget) since' "$ALERTS" "the alert did not name the card"

  make_world both-records
  beat "$NOW"
  open_card "$((NOW - 7200))" toolu_shown Budget
  helm waiting "$((NOW - 7100))"
  tick
  tick "$((NOW + 300))"
  expect_alerts 0 1 "a card both records show"
  assert_grep 'Helm blocked on a human card (Budget) since' "$ALERTS" "the alert did not name the card"
  stop_watcher
  pass "card: the session status or the transcript can show it, and both make one alert"
}

test_unreadable_helm_status_is_loud() {
  local record
  make_world unreadable
  record="$DIR/claude/sessions/$$.json"
  beat "$((NOW - 1200))"
  printf '{"sessionId":"11111111-2222-3333-4444-555555555555","cwd":"%s","renamed":"waiting"}\n' "$FMHOME" > "$record"
  tick
  expect_code 1 "$RC" "a session record without a status"
  assert_contains "$OUT" 'could not check for an open human card' "an unreadable helm status was not reported"
  expect_alerts 1 0 "the watcher half still runs"

  printf '{"sessionId":"x","cwd":"%s","status":"waiting","statusUpdatedAt":1000}\n' "$DIR/user" > "$record"
  tick
  expect_code 1 "$RC" "a session record from another directory"
  expect_alerts 1 0 "another session's card"

  helm waiting "$((NOW - 7200))"
  mv "$record" "$DIR/claude/sessions/99999999.json"
  printf '99999999\n' > "$FMHOME/state/.lock"
  tick
  expect_code 1 "$RC" "a lock left by a dead helm"
  expect_alerts 1 0 "a dead helm's card"
  pass "card: a helm status that cannot be read is reported, not taken as no card"
}

test_check_never_arms_restarts_or_acks() {
  local before
  make_world readonly
  start_watcher
  beat "$((NOW - 1200))"
  helm waiting "$((NOW - 4200))"
  mkdir -p "$FMHOME/state/inbox"
  printf 'note\n' > "$FMHOME/state/inbox/note-1"
  printf '1\tsignal\tpending\n' > "$FMHOME/state/.wake-queue"
  printf 'pending:downtime\n' > "$FMHOME/state/.watcher-down"
  printf 'started_at=1\tended_at=2\n' > "$FMHOME/state/.watch-cycle-exits.log"
  before=$(fingerprint "$DIR/home"; fingerprint "$DIR/claude")
  tick
  tick "$((NOW + 300))"
  expect_alerts 1 1 "the read-only case must really have alerted"
  assert_equals "$before" "$(fingerprint "$DIR/home"; fingerprint "$DIR/claude")" \
    "the check changed the home or the transcript"
  # tick already fails if anything but the alert ran; stop_watcher fails if
  # the lock holder was killed.
  stop_watcher

  make_world inside
  RC=0
  OUT=$(XDG_STATE_HOME="$FMHOME/state" "$FMHOME/bin/fm-watcher-liveness.sh" --home "$FMHOME" 2>&1) || RC=$?
  expect_code 2 "$RC" "alert memory inside the checked home"
  pass "no rearm: nothing is armed, restarted, acknowledged or written in the home"
}

# The recorded outage: the watcher's last beat was Saturday 12/5 at 4:10:53 PM,
# one card was open from 4:10:37 to 4:18:45 PM, the next opened at 4:21:52 PM
# and was not answered until Sunday morning.
test_replay_of_saturday_gap() {
  local at first_down='' first_card=''
  make_world replay
  beat "$(pacific_epoch '2026-12-05 16:10:53')"
  at=$(pacific_epoch '2026-12-05 16:15:00')
  while [ "$at" -le "$(pacific_epoch '2026-12-05 18:00:00')" ]; do
    if [ "$at" -lt "$(pacific_epoch '2026-12-05 16:18:45')" ]; then
      helm waiting "$(pacific_epoch '2026-12-05 16:10:37')"
    elif [ "$at" -lt "$(pacific_epoch '2026-12-05 16:21:52')" ]; then
      helm busy "$(pacific_epoch '2026-12-05 16:18:45')"
    else
      helm waiting "$(pacific_epoch '2026-12-05 16:21:52')"
    fi
    tick "$at"
    [ -n "$first_down" ] || [ "$(alerts watcher-down)" = 0 ] || first_down=$at
    [ -n "$first_card" ] || [ "$(alerts helm-card)" = 0 ] || first_card=$at
    at=$((at + 300))
  done
  assert_equals "$(pacific_epoch '2026-12-05 16:25:00')" "$first_down" "replay watcher alert time"
  assert_equals "$(pacific_epoch '2026-12-05 17:25:00')" "$first_card" "replay card alert time"
  tick "$(pacific_epoch '2026-12-06 07:10:00')"
  expect_alerts 1 1 "the whole replayed outage"
  pass "replay of Sat 12/5: watcher alert at 4:25 PM PT, card alert at 5:25 PM PT, one of each"
}

test_alert_is_a_spur_packet_and_retries_until_delivered() {
  local inbox packet
  make_world packet
  cp "$ROOT/bin/fm-urgent-alert.sh" "$FMHOME/bin/fm-urgent-alert.sh"
  inbox="$DIR/router"
  beat 1796515853
  tick
  expect_code 1 "$RC" "undeliverable alert"
  assert_contains "$OUT" 'alert NOT delivered' "an undelivered alert was not reported"
  mkdir -p "$inbox"
  printf '%s\n' "$inbox" > "$FMHOME/config/packet-router-inbox"
  tick
  expect_code 0 "$RC" "deliverable alert: $OUT"
  packet="$inbox/pkt-urgent-main-watcher-down-1796515853.md"
  assert_present "$packet" "no packet was written"
  assert_grep 'role_target: spur' "$packet" "the packet is not for Spur"
  assert_grep 'why: No healthy main watcher: its last beat was 2026-12-05 04:10 PM PT' "$packet" "packet why"
  assert_grep 'action_hint: Check the helm terminal' "$packet" "packet action hint"
  rm -f -- "${packet:?}"
  tick
  assert_absent "$packet" "a delivered alert was sent again"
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
    FM_TEST_SYSTEMCTL="$DIR/systemctl" \
    "$ROOT/bin/fm-watcher-liveness-timer.sh" "$@" 2>&1) || RC=$?
}

make_timer_world() {  # <name>
  make_world "$1"
  fm_fakebin "$DIR" >/dev/null
  : > "$DIR/systemctl"
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$*" >> "$FM_TEST_SYSTEMCTL"' \
    'case "$2" in is-enabled) echo enabled ;; is-active) echo active ;; esac' > "$DIR/fakebin/systemctl"
  printf '%s\n' '#!/usr/bin/env bash' 'echo no' > "$DIR/fakebin/loginctl"
  chmod +x "$DIR/fakebin/systemctl" "$DIR/fakebin/loginctl"
  UNITS="$DIR/xdg/systemd/user"
}

test_timer_install_status_uninstall() {
  make_timer_world timer
  timer install --home "$FMHOME"
  expect_code 2 "$RC" "install into a home without the stop log"
  assert_absent "$UNITS" "a refused install wrote unit files"
  assert_equals '' "$(cat "$DIR/systemctl")" "a refused install reached systemctl"

  cp "$ROOT/bin/fm-stop-log.py" "$FMHOME/bin/"
  timer install --home "$FMHOME"
  expect_code 0 "$RC" "install: $OUT"
  assert_grep "ExecStart=$FMHOME/bin/fm-watcher-liveness.sh --home $FMHOME" \
    "$UNITS/fm-watcher-liveness.service" "the service does not run the home's check"
  assert_grep 'OnCalendar=*:0/5' "$UNITS/fm-watcher-liveness.timer" "the timer is not every five minutes"
  assert_absent "$UNITS/fm-stop-log.timer" "the stop log was installed without a directory"
  assert_grep '--user enable --now fm-watcher-liveness.timer' "$DIR/systemctl" "the timer was not enabled"

  mkdir -p "$DIR/logs"
  timer install --home "$FMHOME" --stop-log-dir "$DIR/logs"
  expect_code 0 "$RC" "install with a stop log: $OUT"
  assert_grep "ExecStart=$FMHOME/bin/fm-stop-log.py --home $FMHOME --out-dir $DIR/logs" \
    "$UNITS/fm-stop-log.service" "the stop log service is not rendered"
  assert_no_grep '@' "$UNITS/fm-stop-log.service" "a placeholder was left in the service"

  timer status
  assert_contains "$OUT" 'fm-watcher-liveness.timer: installed, enabled, active' "status of an installed timer"

  : > "$UNITS/unrelated.timer"
  timer uninstall
  expect_code 0 "$RC" "uninstall: $OUT"
  assert_grep '--user disable --now fm-watcher-liveness.timer' "$DIR/systemctl" "the timer was not disabled"
  assert_equals unrelated.timer "$(ls "$UNITS")" "uninstall did not remove exactly its own units"
  timer status
  assert_contains "$OUT" 'fm-watcher-liveness.timer: not installed' "status after uninstall"
  timer uninstall
  expect_code 0 "$RC" "a second uninstall"
  pass "timer: install, status and uninstall"
}

test_timer_refuses_unsafe_paths() {
  make_timer_world 'unsafe'
  mkdir -p "$DIR/has space/state"
  timer install --home "$DIR/has space"
  expect_code 2 "$RC" "a home path with a space"
  timer install
  expect_code 2 "$RC" "install without a home"
  timer bogus
  expect_code 2 "$RC" "an unknown command"
  assert_equals '' "$(cat "$DIR/systemctl")" "a refused command reached systemctl"
  pass "timer: refuses what a unit file cannot carry"
}

test_healthy_is_silent
test_watcher_down_alerts_once_per_outage
test_beating_lock_holder_is_required
test_card_and_watcher_down_alert_both
test_card_only_alerts_card_only
test_closed_cards_do_not_alert
test_either_record_can_show_the_card
test_unreadable_helm_status_is_loud
test_check_never_arms_restarts_or_acks
test_replay_of_saturday_gap
test_alert_is_a_spur_packet_and_retries_until_delivered
test_usage_errors
test_timer_install_status_uninstall
test_timer_refuses_unsafe_paths
