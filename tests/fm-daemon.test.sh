#!/usr/bin/env bash
# tests/fm-daemon.test.sh - supervise-daemon classifiers, the captain-relevant
# status-phrase matrix (a product contract), escalation batching/dedupe,
# decision-owned queued-row suppression, afk presence-gating, and the
# injection-hardening units that an e2e cannot deterministically reach
# (persistent-Enter-swallow, max-defer wedge alarms, fm-send typed-plane swallow
# reporting, composer-pending ANSI parsing). The operator-visible inject flow
# lives in fm-afk-inject-e2e and fm-wake-daemon-lifecycle-e2e.
# Independent fixture subshells reuse environment names without sharing changes.
# shellcheck disable=SC2030,SC2031
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DAEMON="$ROOT/bin/fm-supervise-daemon.sh"
AFK_START="$ROOT/bin/fm-afk-start.sh"
# Source the daemon's pure functions once. Its main loop is skipped under sourcing
# via a BASH_SOURCE guard, so only classify_*/housekeeping/escalate_*/afk_* and the
# pane/submit helpers become defined.
if [ -z "${FM_TEST_DAEMON_SOURCED:-}" ]; then
  export FM_TEST_DAEMON_SOURCED=1
  # shellcheck source=bin/fm-supervise-daemon.sh
  . "$DAEMON"
fi

TMP_ROOT=$(fm_test_tmproot fm-daemon-tests)
# The shared fake tmux cannot render a Claude composer frame, which a Claude
# primary's guarded injection requires, so generic cases use a non-Claude
# primary. Claude injection runs against a real stand-in below, and cases
# that need another primary set it themselves.
FM_TEST_DAEMON_HARNESS=opencode
FM_SUPERVISOR_BACKEND=tmux
FM_SUPERVISOR_TARGET=%1
FM_SUPERVISOR_BINDING=%1:123:456
fm_daemon_target_harness() { printf '%s' "$FM_TEST_DAEMON_HARNESS"; }

test_afk_start_refuses_when_flag_cannot_be_written() {
  local dir state out status
  dir=$(make_supercase afk-start-flag-unwritable)
  state="$dir/state"
  mkdir -p "$state/.afk"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=unsupported "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should fail when state/.afk cannot be written"
  assert_not_contains "$out" "starting supervise daemon" "fm-afk-start.sh continued into daemon startup after .afk write failure"
  assert_absent "$state/.supervise-daemon.log" "fm-afk-start.sh started the daemon after .afk write failure"
  pass "fm-afk-start.sh fails before daemon startup when the afk flag cannot be written"
}

test_afk_start_ignores_stale_pidfile_without_lock() {
  local dir state out status
  dir=$(make_supercase afk-start-stale-pidfile)
  state="$dir/state"
  printf '%s\n' "$$" > "$state/.supervise-daemon.pid"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=unsupported "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should attempt daemon startup instead of trusting a pidfile-only live pid"
  assert_contains "$out" "starting supervise daemon" "fm-afk-start.sh did not attempt daemon startup"
  assert_contains "$out" "does not support supervisor backend 'unsupported'" "daemon startup did not reach backend validation"
  assert_not_contains "$out" "daemon already running" "fm-afk-start.sh trusted a stale pidfile-only live pid"
  pass "fm-afk-start.sh ignores stale pidfile-only live pids"
}

test_afk_start_reclaims_stale_daemon_lock_reused_pid() {
  local dir state out status lock
  dir=$(make_supercase afk-start-stale-lock-reused-pid)
  state="$dir/state"
  lock="$state/.supervise-daemon.lock"
  mkdir -p "$lock"
  printf '%s\n' "$$" > "$state/.supervise-daemon.pid"
  printf '%s\n' "$$" > "$lock/pid"
  printf '%s\n' "stale daemon identity" > "$lock/pid-identity"

  out=$(FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=unsupported "$AFK_START" 2>&1)
  status=$?

  [ "$status" -ne 0 ] || fail "fm-afk-start.sh should attempt daemon startup after rejecting a reused-pid lock"
  assert_contains "$out" "starting supervise daemon" "fm-afk-start.sh did not attempt daemon startup after rejecting the stale lock"
  assert_contains "$out" "does not support supervisor backend 'unsupported'" "daemon startup did not reach backend validation after stale lock cleanup"
  assert_not_contains "$out" "daemon already running" "fm-afk-start.sh trusted a stale daemon lock with a reused pid"
  assert_not_contains "$out" "another fm-supervise-daemon is already running" "daemon singleton lock still trusted the reused pid"
  pass "fm-afk-start.sh reclaims stale daemon locks whose live pid identity no longer matches"
}

test_daemon_state_root_uses_fm_home() {
  local dir home override out
  dir=$(make_supercase daemon-fm-home)
  home="$dir/firstmate-home"
  override="$dir/override-state"
  mkdir -p "$home" "$override"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE='' _state_root)
  [ "$out" = "$home/state" ] || fail "daemon state root ignored FM_HOME: $out"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$override" _state_root)
  [ "$out" = "$override" ] || fail "daemon state root ignored FM_STATE_OVERRIDE: $out"

  pass "supervise daemon state root is scoped by FM_HOME"
}

# Byte size of a status log: the daemon records escalation progress as a
# position in the append-only stream, so a fixture that means "already escalated
# through here" writes that position.
log_size() { LC_ALL=C wc -c < "$1" | tr -d '[:space:]'; }

seen_through() {  # <state> <task>
  local state=$1 task=$2 key ident
  key=$(printf '%s' "$task" | tr ':/.' '___')
  ident=$(_fm_open_decisions_file_ident "$state/$task.status")
  printf '%s@%s' "$(log_size "$state/$task.status")" "$ident" > "$state/.subsuper-seen-status-$key"
}

# The reported bug in away mode: the captain is away, a worker reports something
# the captain must hear, then keeps appending routine progress. Classifying only
# the last line self-handles the wake and the work stalls silently until the
# captain returns.
test_classify_signal_skips_turn_end_markers() {
  local dir state reader turn status out
  dir=$(make_supercase signal-turn-end); state="$dir/state"
  reader="$dir/identity-reader"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$reader"; chmod +x "$reader"
  turn="$state/task.turn-ended"; : > "$turn"
  out=$(FM_STATUS_IDENTITY_READER="$reader" classify_signal "$turn" "$state")
  case "$out" in self\|routine\ signal:*) ;;
    *) fail "an empty turn-end marker was not routine under unavailable identity: $out" ;;
  esac
  status="$state/task.status"
  printf 'blocked: release approval required\nworking: preparing notes\n' > "$status"
  out=$(classify_signal "$turn $status" "$state")
  case "$out" in escalate\|*"blocked: release approval required"*) ;;
    *) fail "a mixed turn-end and actionable status batch did not name the status event: $out" ;;
  esac
  pass "turn-end markers stay routine while mixed actionable status batches escalate"
}

test_classify_signal_survives_a_later_routine_append() {
  local dir state out
  dir=$(make_supercase classify-masked)
  state="$dir/state"

  printf 'working: setup\nblocked [key=release]: cannot reach the release host\nfailed: release verification broke\nworking: retrying the upload\n' \
    > "$state/mask-b1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/mask-b1.status" "$state")
  case "$out" in
    escalate\|*) ;;
    *) fail "a blocker hidden behind a later working: line was self-handled: $out" ;;
  esac
  case "$out" in
    *"blocked [key=release]: cannot reach the release host"*"failed: release verification broke"*) ;;
    *) fail "the escalation did not report every actionable event before its endpoint: $out" ;;
  esac

  # The captain-reported shape: a finished release/install followed by routine
  # cleanup chatter must still reach an away captain.
  printf 'working: publishing\ndone: release 1.4.0 published and installed\nworking: cleaning the build dir\n' \
    > "$state/mask-r1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/mask-r1.status" "$state")
  case "$out" in
    escalate\|*) ;;
    *) fail "a release/install completion hidden behind later routine appends was self-handled: $out" ;;
  esac
  case "$out" in
    *"done: release 1.4.0 published and installed"*) ;;
    *) fail "the escalation named the routine line instead of the completion: $out" ;;
  esac

  # Once escalated through the end of the log, a further routine append is
  # routine again: the fix must not turn every later signal into a re-escalation.
  seen_through "$state" "mask-b1"
  printf 'working: still retrying\n' >> "$state/mask-b1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/mask-b1.status" "$state")
  case "$out" in
    self\|*) ;;
    *) fail "a routine append after the blocker was escalated re-escalated it: $out" ;;
  esac
  pass "an actionable event is escalated to an away captain despite later routine appends"
}

# The away-mode backstop must reach the same event when the per-wake path never
# ran, which is exactly what it exists for.
test_classification_commits_its_captured_endpoint() {
  local dir state capture out captured
  dir=$(make_supercase captured-endpoint); state="$dir/state"
  capture="$dir/endpoints"
  printf 'done: first release complete\n' > "$state/race-r1.status"
  out=$(FM_STATUS_SPAN_ENDPOINT_FILE="$capture" \
    classify_signal "$state/race-r1.status" "$state")
  case "$out" in escalate\|*) ;; *) fail "the first event did not classify actionable: $out" ;; esac
  captured=$(log_size "$state/race-r1.status")
  printf 'failed: second release verification failed\n' >> "$state/race-r1.status"
  mark_escalated_seen "$state" "$capture"
  [ "$(status_seen_offset "$state" race-r1)" = "$captured" ] \
    || fail "the daemon advanced past bytes appended after classification"
  out=$(classify_signal "$state/race-r1.status" "$state")
  case "$out" in
    escalate\|*"failed: second release verification failed"*) ;;
    *) fail "an event appended between classification and commit was lost: $out" ;;
  esac
  pass "the daemon commits exactly the endpoint captured by classification"
}

test_stale_masked_event_escalates_at_captured_endpoint() {
  local dir state key out
  dir=$(make_supercase stale-masked); state="$dir/state"
  printf 'blocked: release host unavailable\nworking: retrying upload\n' > "$state/stale-r2.status"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: sess:fm-stale-r2" "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: release host unavailable"*) ;; *) fail "a stale wake hid the blocker behind routine progress: $out" ;; esac
  key=$(printf '%s' stale-r2 | tr ':/.' '___')
  [ "$(status_seen_offset "$state" stale-r2)" = "$(log_size "$state/stale-r2.status")" ] \
    || fail "the stale escalation did not commit its captured endpoint"
  pass "a stale wake escalates a blocker hidden by later progress"
}

test_stale_read_failure_surfaces_without_advancing_seen() {
  local dir state wake_type target out
  for wake_type in ordinary enriched; do
    dir=$(make_supercase "stale-unreadable-$wake_type"); state="$dir/state"
    target=sess:fm-stale-r3
    if [ "$wake_type" = enriched ]; then
      target="$target (idle 500s, possible wedge, escalation 3)"
    fi
    printf 'working: retrying upload\n' > "$state/stale-r3.status"
    printf '3@%s' "$(_fm_open_decisions_file_ident "$state/stale-r3.status")" \
      > "$state/.subsuper-seen-status-stale-r3"
    (
      # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
      _fm_status_read_span() { return 1; }
      FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $target" "$state"
    ) || fail "$wake_type: could not handle the stale wake"
    out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
    assert_contains "$out" "unreadable status span for stale-r3" "$wake_type: stale wake missed the read error"
    [ "$(status_seen_offset "$state" stale-r3)" = 3 ] \
      || fail "$wake_type: a stale span read failure advanced the status position"
    status_presentation_marker_reported_matches "$state/.subsuper-seen-status-stale-r3" \
      "$(status_observed_signature "$state/stale-r3.status")" \
      || fail "$wake_type: the buffered read error did not leave a receipt"
    if [ "$wake_type" = enriched ]; then
      assert_contains "$out" "$target" "the read error displaced the wedge detail"
      [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" = 1 ] \
        || fail "the wedge and read error did not share a digest entry"
    fi
  done
  pass "a stale span read failure surfaces without advancing its marker"
}

test_recreated_status_rejects_captured_identity() {
  local dir state reader record rest endpoint ident out
  dir=$(make_supercase recreated-identity); state="$dir/state"
  reader="$dir/identity-reader"
  cat > "$reader" <<EOF
#!/usr/bin/env bash
cat "$dir/identity-value"
EOF
  chmod +x "$reader"
  printf '1:2:old-birth' > "$dir/identity-value"
  printf 'done: old task complete\n' > "$state/reused-r4.status"
  record=$(FM_STATUS_IDENTITY_READER="$reader" \
    status_span_first_actionable_record "$state/reused-r4.status" 0)
  endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
  rm -f "$state/reused-r4.status"
  printf 'blocked: replacement task needs captain\nworking: routine padding after replacement\n' \
    > "$state/reused-r4.status"
  printf '1:2:new-birth' > "$dir/identity-value"
  FM_STATUS_IDENTITY_READER="$reader" mark_status_seen "$state" reused-r4 "$endpoint" "$ident"
  [ ! -e "$state/.subsuper-seen-status-reused-r4" ] \
    || fail "a stale captured identity advanced the replacement task marker"
  out=$(FM_STATUS_IDENTITY_READER="$reader" classify_signal "$state/reused-r4.status" "$state")
  case "$out" in escalate\|*"blocked: replacement task needs captain"*) ;;
    *) fail "the replacement task blocker did not surface after identity rejection: $out" ;;
  esac
  pass "a recreated status rejects the old captured identity"
}

test_unverifiable_identity_surfaces_without_marker() {
  local dir state reader key out
  dir=$(make_supercase unverifiable-identity); state="$dir/state"
  reader="$dir/identity-reader"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$reader"; chmod +x "$reader"
  printf 'working: routine progress\n' > "$state/unknown-r5.status"
  key=$(printf '%s' unknown-r5 | tr ':/.' '___')
  (
    FM_STATUS_IDENTITY_READER="$reader" FM_ESCALATE_BATCH_SECS=999 \
      handle_wake "signal: $state/unknown-r5.status" "$state"
  )
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;; *) fail "an unverifiable identity was silently absorbed" ;; esac
  [ "$(status_seen_offset "$state" unknown-r5)" = 0 ] \
    || fail "an unverifiable identity advanced the daemon classification position"
  pass "an unverifiable status identity surfaces without advancing markers"
}

test_status_read_failure_surfaces_without_advancing_seen() {
  local dir state key out
  dir=$(make_supercase unreadable-span); state="$dir/state"
  printf 'done: release complete\n' > "$state/read-r1.status"
  key=$(printf '%s' read-r1 | tr ':/.' '___')
  printf '3@%s' "$(_fm_open_decisions_file_ident "$state/read-r1.status")" \
    > "$state/.subsuper-seen-status-$key"
  (
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    last_status_line() { return 0; }
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    _fm_status_read_span() { return 1; }
    FM_ESCALATE_BATCH_SECS=999 handle_wake "signal: $state/read-r1.status" "$state"
  )
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;; *) fail "a status span read failure was silently absorbed" ;; esac
  [ "$(status_seen_offset "$state" read-r1)" = 3 ] \
    || fail "a status span read failure advanced the daemon seen marker"
  pass "a status read failure surfaces without advancing the daemon suppressor"
}

test_catchall_advances_routine_then_surfaces_append() {
  local dir state out
  dir=$(make_supercase catchall-routine); state="$dir/state"
  printf 'working: routine history\nworking: still routine\n' > "$state/routine-r6.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(status_seen_offset "$state" routine-r6)" = "$(log_size "$state/routine-r6.status")" ] \
    || fail "routine catch-all classification did not advance its captured endpoint"
  printf 'blocked: appended after routine endpoint\n' >> "$state/routine-r6.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: appended after routine endpoint"*) ;;
    *) fail "an actionable append after the routine endpoint did not surface: $out" ;;
  esac
  pass "catch-all routine scans advance before later actionable appends"
}

test_escalation_buffer_failure_retains_wake_and_position() {
  local dir state fakebin buffer out
  dir=$(make_supercase escalation-write-failure); state="$dir/state"; fakebin="$dir/daemon-bin"
  buffer="$state/.subsuper-escalations"
  printf 'blocked: release approval required\nworking: preparing notes\n' > "$state/write-r1.status"
  mkdir -p "$fakebin" "$buffer"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\twrite-r1.status\tsignal: $state/write-r1.status\n'
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  ! FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" 2>/dev/null \
    || fail "an unwritable escalation buffer acknowledged the wake"
  [ ! -e "$dir/acked" ] || fail "a wake was acknowledged before its escalation was buffered"
  [ "$(status_seen_offset "$state" write-r1)" = 0 ] \
    || fail "a failed escalation append advanced the classification position"

  rmdir "$buffer"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "the wake did not recover after the escalation buffer became writable"
  out=$(cat "$buffer" 2>/dev/null || true)
  case "$out" in *"blocked: release approval required"*) ;;
    *) fail "the recovered wake did not buffer its actionable event: $out" ;;
  esac
  [ "$(status_seen_offset "$state" write-r1)" = "$(log_size "$state/write-r1.status")" ] \
    || fail "successful buffering did not advance the classification position"
  [ "$(wc -l < "$dir/acked" | tr -d ' ')" = 1 ] \
    || fail "the recovered durable wake was not acknowledged exactly once"
  pass "failed escalation writes retain durable wakes and classification positions"
}

test_catchall_buffer_failure_preserves_position() {
  local dir state buffer out
  dir=$(make_supercase catchall-write-failure); state="$dir/state"
  buffer="$state/.subsuper-escalations"
  printf 'failed: release verification broke\nworking: collecting logs\n' > "$state/catch-write-r2.status"
  mkdir "$buffer"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state" 2>/dev/null || true
  [ "$(status_seen_offset "$state" catch-write-r2)" = 0 ] \
    || fail "a failed catch-all append advanced the classification position"

  rmdir "$buffer"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  out=$(cat "$buffer" 2>/dev/null || true)
  case "$out" in *"failed: release verification broke"*) ;;
    *) fail "the catch-all did not retry its actionable event after recovery: $out" ;;
  esac
  [ "$(status_seen_offset "$state" catch-write-r2)" = "$(log_size "$state/catch-write-r2.status")" ] \
    || fail "the recovered catch-all did not advance its classification position"
  pass "catch-all markers advance only after escalation buffering succeeds"
}

test_durable_wake_failure_retains_entire_batch() {
  local dir state fakebin attempts
  dir=$(make_supercase durable-failure); state="$dir/state"; fakebin="$dir/daemon-bin"; attempts="$dir/attempts"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf ack > "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\ttask.status\tsignal: first\n1\t2\theartbeat\theartbeat\theartbeat\n'
printf 'WAKE_ACK_REQUIRED: retry --ack-through 2 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  (
    FM_DAEMON_DIR="$fakebin"
    handle_wake() { printf '%s\n' "$1" >> "$attempts"; [ "$1" != 'signal: first' ]; }
    ! handle_durable_wakes fallback "$state"
  ) || fail "a failed wake classification was acknowledged"
  [ "$(wc -l < "$attempts" | tr -d ' ')" = 2 ] \
    || fail "a failed wake prevented later batch entries from being accounted"
  [ ! -e "$dir/acked" ] || fail "a partially handled durable batch was acknowledged"
  pass "classification failure retains the complete durable wake batch"
}

test_ack_failure_does_not_replay_or_block_escalations() (
  local dir state fakebin queue status
  dir=$(make_supercase durable-ack-failure)
  state="$dir/state"
  fakebin="$dir/daemon-bin"
  queue="$state/.wake-queue"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then
  [ ! -e "$dir/fail-ack" ] || exit 1
  : > "$queue"
  exit
fi
cat "$queue"
cut -f2 "$queue" | tail -1 | while read -r seq; do
  printf 'WAKE_ACK_REQUIRED: retry --ack-through %s --recovery-generation gen\n' "\$seq" >&2
done
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  inject_msg() { printf '%s\n' "$1" >> "$dir/submitted"; }
  FM_DAEMON_DIR=$fakebin FM_WAKE_QUEUE=$queue
  afk_enter "$state"
  printf '1\t1\tcheck\tolder\tcheck: older acknowledged event\n' > "$queue"
  handle_durable_wakes fallback "$state" || fail 'older wake was not acknowledged'
  printf '2\t2\tcheck\tretry\tcheck: event with failed acknowledgement\n' > "$queue"
  touch "$dir/fail-ack"
  if handle_durable_wakes fallback "$state"; then
    fail 'the first acknowledgement unexpectedly succeeded'
  fi
  printf '%s\n' "$(( $(_now) - 60 ))" > "$state/.subsuper-escalations.since"
  FM_ESCALATE_BATCH_SECS=999 FM_MAX_DEFER_SECS=30 FM_WEDGE_ALARM_CHANNEL=off \
    FM_SUPERVISOR_BACKEND=herdr housekeeping "$state"
  assert_contains "$(cat "$dir/submitted")" 'older acknowledged event' 'failed ack blocked an older event'
  assert_not_contains "$(cat "$dir/submitted")" 'event with failed acknowledgement' 'queued event was submitted before ack'
  assert_absent "$state/.subsuper-inject-wedged" 'a partial flush assigned the delivered event age to the remaining wake'
  printf '%s\n' "$(( $(_now) - 60 ))" > "$state/.subsuper-escalations.since"
  FM_ESCALATE_BATCH_SECS=999 FM_MAX_DEFER_SECS=30 FM_WEDGE_ALARM_CHANNEL=off \
    FM_SUPERVISOR_BACKEND=herdr housekeeping "$state"
  [ -s "$state/.subsuper-inject-wedged" ] || fail 'failed acknowledgement suppressed the max-defer alarm'
  rm "$dir/fail-ack"
  handle_durable_wakes fallback "$state" || fail 'retry did not acknowledge the wake'
  escalate_flush "$state" || fail 'acknowledged retry did not flush'
  assert_contains "$(tail -1 "$dir/submitted")" 'Supervisor escalate (1 event(s)): check: event with failed acknowledgement' \
    'acknowledgement retry submitted a duplicate'
  [ ! -s "$queue" ] && [ ! -s "$state/.subsuper-escalations" ] || fail 'completed wake remains replayable'
  pass 'a partial wake flush restarts the max-defer timer for the remaining batch'

  status="$state/retrying.status"
  printf 'blocked: first status before retry\n' > "$status"
  printf '3\t3\tsignal\tretrying.status\tsignal: %s\n' "$status" > "$queue"
  touch "$dir/fail-ack"
  if handle_durable_wakes fallback "$state"; then
    fail 'the first signal acknowledgement unexpectedly succeeded'
  fi
  printf 'done: newer status during retry\n' >> "$status"
  rm "$dir/fail-ack"
  handle_durable_wakes fallback "$state" || fail 'retry did not acknowledge the signal'
  escalate_flush "$state" || fail 'acknowledged signal did not flush'
  assert_contains "$(tail -1 "$dir/submitted")" 'Supervisor escalate (2 event(s))' 'retry did not preserve both updates'
  assert_contains "$(tail -1 "$dir/submitted")" 'first status before retry' 'retry lost the earlier blocked status'
  assert_contains "$(tail -1 "$dir/submitted")" 'newer status during retry' 'retry lost the newer status before committing its cursor'
  pass 'a retried wake retains each newly classified status before advancing the cursor'
)

test_interrupted_flush_preserves_the_original_digest() (
  local dir state rc=0
  dir=$(make_supercase interrupted-flush)
  state="$dir/state"
  escalate_add "$state" 'notification still awaiting submission'
  (
    inject_msg() { exit 42; }
    escalate_flush "$state"
  ) || rc=$?
  expect_code 42 "$rc" 'the interruption fixture should reach the submit boundary'
  inject_msg() { printf '%s\n' "$1" > "$dir/submitted"; }
  escalate_flush "$state" || fail 'recovery did not flush the original digest'
  assert_contains "$(cat "$dir/submitted")" 'notification still awaiting submission' 'recovery discarded an unsent digest'
  pass 'an interruption before the submit outcome keeps the original digest eligible'
)

test_unconfirmed_retry_excludes_new_wake() (
  local dir state rc=0 attempt=0
  dir=$(make_supercase retry-membership)
  state="$dir/state"
  inject_msg() {
    [ "${3:-}" != enter-only ] || return 3
    attempt=$((attempt + 1))
    printf '%s\n' "$1" >> "$dir/submitted"
    fm_operational_input_encode away-supervisor "$1" inject_typed_text || return 1
    if [ -n "${4:-}" ]; then
      escalate_record_unconfirmed "$2" "$inject_typed_text" "$4" || return 1
    fi
    [ "$attempt" -eq 4 ] || return 2
  }
  escalate_add "$state" 'first wake' 10
  escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'first wake delivery is uncertain'
  escalate_add "$state" 'new wake' 11
  rc=0
  escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'the retry of the first wake is also uncertain'
  assert_not_contains "$(sed -n '2p' "$dir/submitted")" 'new wake' 'new wake inherited the first wake retry'
  rc=0
  escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'the new wake is separately submitted'
  assert_contains "$(sed -n '3p' "$dir/submitted")" 'new wake' 'the new wake was never submitted'
  assert_not_contains "$(sed -n '3p' "$dir/submitted")" 'first wake' 'the first wake exceeded its allowance'
  escalate_flush "$state" || fail 'the new wake did not receive its own retry'
  assert_contains "$(sed -n '4p' "$dir/submitted")" 'new wake' 'the retry sent the wrong wake'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'first wake' 'an unconfirmed batch was retired'
  assert_not_contains "$(cat "$state/.subsuper-escalations")" 'new wake' 'confirmed retry remained buffered'
  pass 'a wake added before an older retry keeps its own retry allowance'
)

test_wake_dedup_keeps_event_text_private() (
  local dir state buffer event='done: PRIVATE_WAKE_FIXTURE [draft]*'
  dir=$(make_supercase wake-dedup-private)
  state="$dir/state"
  buffer="$state/.subsuper-escalations"
  export FM_TEST_REAL_GREP FM_TEST_GREP_EXPOSURE="$dir/grep-exposure"
  FM_TEST_REAL_GREP=$(command -v grep) || fail 'grep is unavailable'
  cat > "$dir/fakebin/grep" <<'SH'
#!/usr/bin/env bash
for arg; do
  case "$arg" in *PRIVATE_WAKE_FIXTURE*) : > "$FM_TEST_GREP_EXPOSURE" ;; esac
done
exec "$FM_TEST_REAL_GREP" "$@"
SH
  chmod +x "$dir/fakebin/grep"
  export PATH="$dir/fakebin:$PATH"
  escalate_add "$state" "$event" 17 || fail 'could not buffer the wake'
  printf '@held\t@wake:18\t%s\n' "$event" >> "$buffer"
  escalate_add "$state" "$event" 17 || fail 'could not handle the repeated wake'
  escalate_add "$state" "$event" 18 || fail 'could not handle the repeated held wake'
  escalate_add "$state" "$event" 19 || fail 'could not handle the distinct wake'
  cmp -s "$buffer" <(printf '@wake:17\t%s\n@held\t@wake:18\t%s\n@wake:19\t%s\n' "$event" "$event" "$event") \
    || fail 'wake deduplication lost a distinct wake or appended a repeated one'
  assert_absent "$FM_TEST_GREP_EXPOSURE" 'wake deduplication exposed private text in grep arguments'
  pass 'wake deduplication matches ordinary and held rows without exposing private text'
)

test_away_delivery_artifacts_are_private() (
  local dir state buffer rc=0
  umask 022
  dir=$(make_supercase private-delivery)
  state="$dir/state"
  buffer="$state/.subsuper-escalations"
  FM_WAKE_QUEUE="$state/.wake-queue"

  assert_private() {
    local path=$1 mode
    mode=$(stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path") || fail "could not stat ${path##*/}"
    [ "$mode" = 600 ] || fail "${path##*/} has mode $mode, expected 600"
  }
  inject_msg() {
    assert_private "$buffer.staged"
    [ "${3:-}" != enter-only ] || return 0
    inject_typed_text=$1
    return 2
  }
  mv() {
    case "$3" in
      "$buffer.unconfirmed"|"$buffer.prepared") assert_private "$2" ;;
    esac
    command mv "$@"
  }

  (umask 077; printf '%s\n' 'private wake awaiting submission' > "$buffer") || fail 'could not seed the private buffer'
  printf '1\t2\tcheck\twaiting\tcheck: private wake awaiting ack\n' > "$FM_WAKE_QUEUE"
  escalate_add "$state" 'private wake awaiting ack' 2 || fail 'could not add the unacknowledged wake'
  escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'the first delivery is uncertain'
  assert_private "$buffer.unconfirmed"
  escalate_flush "$state" || fail 'the Enter-only retry did not confirm delivery'
  assert_private "$buffer"
  [ "$(cat "$buffer")" = $'@wake:2\tprivate wake awaiting ack' ] || fail 'confirmed delivery did not retain the unacknowledged wake'
  pass 'away delivery keeps the uncertainty record and remainder at mode 0600'
)

test_failed_buffer_replace_cannot_replay_a_digest() (
  local dir state buffer backlog submit_rc
  # shellcheck disable=SC2043 # Only a confirmed submit installs the remainder; an unconfirmed batch stays buffered.
  for submit_rc in 0; do
    dir=$(make_supercase "buffer-replace-failure-$submit_rc")
    state="$dir/state"
    buffer="$state/.subsuper-escalations"
    backlog="$state/.wake-queue"
    FM_WAKE_QUEUE=$backlog
    afk_enter "$state"
    printf '1\t2\tcheck\twaiting\tcheck: waiting for ack\n' > "$backlog"
    escalate_add "$state" 'already submitted event' || fail 'could not populate the original digest'
    escalate_add "$state" 'waiting for ack' 2 || fail 'could not populate the remainder'
    mv() {
      [ "${*: -1}" != "$buffer" ] || [ ! -e "$dir/fail-install" ] || return 1
      [ "${*: -1}" != "$buffer.prepared" ] || [ ! -e "$dir/fail-record" ] || return 1
      command mv "$@"
    }
    inject_msg() {
      printf '%s\n' "$1" >> "$dir/submitted"
      touch "$dir/fail-record" "$dir/fail-install"
      return "$submit_rc"
    }
    if escalate_flush "$state" || escalate_flush "$state" || escalate_add "$state" 'retry should wait'; then
      fail 'failed buffer replacement did not suspend flushes and appends'
    fi
    rm "$dir/fail-record"
    if escalate_flush "$state"; then
      fail 'recording the outcome did not preserve the retryable remainder after installation failed'
    fi
    [ "$(wc -l < "$dir/submitted" | tr -d ' ')" = 1 ] || fail 'failed replacement caused a second submission'
    rm "$dir/fail-install"
    : > "$backlog"
    submitted="$dir/submitted" FM_WAKE_QUEUE="$backlog" bash -c '
      . "$1"
      inject_msg() { printf "%s\n" "$1" >> "$submitted"; }
      escalate_flush "$2"
    ' _ "$DAEMON" "$state" || fail 'new process did not recover the prepared remainder'
    assert_contains "$(tail -1 "$dir/submitted")" 'waiting for ack' 'recovery lost the remaining wake'
    [ "$(grep -Fc 'already submitted event' "$dir/submitted")" = 1 ] || fail 'recovery replayed a submitted digest'
    [ ! -s "$buffer" ] || fail 'the delivered remainder stayed in the buffer'
  done
  pass 'a failed replacement preserves the remainder without replaying either submit outcome'
)

test_missing_status_stale_is_acknowledged_without_diagnostic() {
  local dir state fakebin
  dir=$(make_supercase durable-no-status); state="$dir/state"; fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tstale\tmissing-r8\tstale: sess:fm-missing-r8\n'
printf 'WAKE_ACK_REQUIRED: ordinary --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a stale wake without a status file was retained for retry"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "repeated missing-status handling became a classification failure"
  [ "$(wc -l < "$dir/acked" | tr -d ' ')" = 2 ] \
    || fail "a missing-status stale wake was not acknowledged"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a missing status file produced an unreadable-span escalation"
  pass "missing-status stale wakes remain ordinary and acknowledgeable"
}

test_transient_unreadable_signal_recovers_without_advancing() {
  local dir state fakebin out key
  dir=$(make_supercase durable-unreadable); state="$dir/state"; fakebin="$dir/daemon-bin"
  printf 'blocked: status cannot be classified\n' > "$state/unreadable-r7.status"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
seq=1
[ ! -e "$dir/acked" ] || seq=2
printf '1\t%s\tsignal\tunreadable-r7.status\tsignal: $state/unreadable-r7.status\n' "\$seq"
printf 'WAKE_ACK_REQUIRED: retry --ack-through %s --recovery-generation gen\n' "\$seq" >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"
  (
    FM_DAEMON_DIR="$fakebin"
    # shellcheck disable=SC2329 # Invoked indirectly by the function under test.
    _fm_status_read_span() { return 1; }
    handle_durable_wakes fallback "$state"
  ) || fail "an unreadable signal did not acknowledge its wake after reporting"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;;
    *) fail "an unreadable durable signal did not surface its diagnostic: $out" ;;
  esac
  key=$(printf '%s' unreadable-r7 | tr ':/.' '___')
  [ "$(status_seen_offset "$state" unreadable-r7)" = 0 ] \
    || fail "an unreadable signal advanced its classification position"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a readable status did not recover after a transient failure"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: status cannot be classified"*) ;;
    *) fail "the recovered status was not classified from its original position: $out" ;;
  esac
  pass "transient unreadable signals recover without advancing their position"
}

test_permission_recovery_reclassifies_catchall_status() {
  local dir state status before_ident after_ident out
  dir=$(make_supercase catchall-permission-recovery); state="$dir/state"
  status="$state/permission-r8.status"
  printf 'blocked: release approval required\nworking: preserving context\n' > "$status"
  before_ident=$(_fm_open_decisions_file_ident "$status")
  chmod 000 "$status"
  if [ -r "$status" ]; then
    chmod 600 "$status"
    pass "daemon permission recovery skipped because permissions cannot deny reads"
    return
  fi

  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(status_seen_offset "$state" permission-r8)" = 0 ] \
    || { chmod 600 "$status"; fail "an unreadable catch-all status advanced its classification position"; }
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(grep -c 'unreadable status span' "$state/.subsuper-escalations")" = 1 ] \
    || { chmod 600 "$status"; fail "an unchanged unreadable catch-all status reported repeatedly"; }

  chmod 600 "$status"
  after_ident=$(_fm_open_decisions_file_ident "$status")
  [ "$after_ident" = "$before_ident" ] || fail "permission recovery changed the catch-all file identity"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: release approval required"*) ;;
    *) fail "the catch-all did not surface preserved content after readability recovery: $out" ;;
  esac
  [ "$(status_seen_offset "$state" permission-r8)" = "$(log_size "$status")" ] \
    || fail "the catch-all did not classify from the unadvanced position"
  pass "daemon catch-all reclassifies permission-recovered status content"
}

# A permanently unclassifiable status must not wedge supervision. The accepted
# contract is deliberately simple: report it, acknowledge the wake so an unchanged
# permanent failure cannot re-alarm on every pass, and never advance the
# classification position, so the log is classified from where it stopped once it
# becomes readable. The residual risk - no guaranteed automatic retry inside a
# crash-mid-read window - is accepted and covered by the locked startup replay.
test_permanent_classification_failure_is_reported_and_acknowledged() {
  local dir state fakebin out
  dir=$(make_supercase durable-symlink); state="$dir/state"; fakebin="$dir/daemon-bin"
  printf 'blocked: first target\n' > "$dir/target-one"
  ln -s "$dir/target-one" "$state/symlink-r9.status"
  mkdir -p "$fakebin"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
seq=1
[ ! -e "$dir/acked" ] || seq=\$((1 + \$(wc -l < "$dir/acked")))
printf '1\t%s\tsignal\tsymlink-r9.status\tsignal: $state/symlink-r9.status\n' "\$seq"
printf 'WAKE_ACK_REQUIRED: bounded --ack-through %s --recovery-generation gen\n' "\$seq" >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a permanent classification failure left its wake unacknowledged"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"unreadable status span"*) ;;
    *) fail "a permanent classification failure did not surface its diagnostic: $out" ;;
  esac
  [ "$(status_seen_offset "$state" symlink-r9)" = 0 ] \
    || fail "a classification failure advanced its position"

  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a repeated permanent failure retained its wake"
  [ "$(grep -c 'unreadable status span' "$state/.subsuper-escalations")" = 1 ] \
    || fail "an unchanged failure was reported more than once across daemon paths"
  [ "$(status_seen_offset "$state" symlink-r9)" = 0 ] \
    || fail "a repeated classification failure advanced its position"

  printf 'blocked: changed target state with a longer path\n' > "$dir/target-two-longer"
  ln -snf "$dir/target-two-longer" "$state/symlink-r9.status"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a changed permanent failure retained its wake"
  [ "$(grep -c 'unreadable status span' "$state/.subsuper-escalations")" = 2 ] \
    || fail "a changed failure state did not report again exactly once"
  [ "$(status_seen_offset "$state" symlink-r9)" = 0 ] \
    || fail "a changed classification failure advanced its position"

  # Once the log is readable, its content is classified from the position that
  # was never advanced, so nothing written before the failure is lost.
  rm -f "$state/symlink-r9.status"
  printf 'blocked: readable replacement\nworking: cleanup\n' > "$state/symlink-r9.status"
  : > "$state/.subsuper-escalations"
  FM_DAEMON_DIR="$fakebin" handle_durable_wakes fallback "$state" \
    || fail "a readable replacement did not classify normally"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked: readable replacement"*) ;;
    *) fail "the readable replacement was not classified from the unadvanced position: $out" ;;
  esac
  [ "$(status_seen_offset "$state" symlink-r9)" = "$(log_size "$state/symlink-r9.status")" ] \
    || fail "successful recovery did not advance through the readable replacement"
  [ "$(wc -l < "$dir/acked" | tr -d ' ')" = 4 ] \
    || fail "every durable wake should be acknowledged, including the failures"
  pass "a permanent classification failure is reported, acknowledged, and never advances its position"
}

test_catchall_scan_surfaces_a_masked_event() {
  local dir state
  dir=$(make_supercase catchall-masked)
  state="$dir/state"
  printf 'working: setup\nneeds-decision [key=release]: pick A or B\nfailed: release build broke\nworking: tidying the branch\n' \
    > "$state/catch-m1.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "the catch-all scan missed a decision hidden behind a later working: line"
  grep -F "needs-decision [key=release]: pick A or B" "$state/.subsuper-escalations" >/dev/null \
    || fail "the catch-all scan omitted the decision it found"
  grep -F "failed: release build broke" "$state/.subsuper-escalations" >/dev/null \
    || fail "the catch-all scan committed past a failure it did not report"
  # And it records progress, so the next scan does not re-fire the same event.
  : > "$state/.subsuper-escalations"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "the catch-all scan re-fired an event it had already escalated"
  pass "the away-mode catch-all scan surfaces a masked event once"
}

test_classify_routine_signal_self() {
  local dir state out
  dir=$(make_supercase classify-routine)
  state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/foo-x1.status"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/foo-x1.status" "$state")
  case "$out" in self\|*) pass "routine signal self-handles" ;; *) fail "routine signal did not self-handle: $out" ;; esac
}

test_classify_terminal_signal_escalates() {
  local dir state kw out
  dir=$(make_supercase classify-terminal)
  state="$dir/state"
  for kw in "done: PR https://x/y/pull/1" "needs-decision: pick A" "blocked: no perms" \
            "failed: rc 2" "PR ready https://x/y/pull/2" "checks green" \
            "ready in branch fm/t1" "merged"; do
    printf 'working\n%s\n' "$kw" > "$state/t.status"
    out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/t.status" "$state")
    case "$out" in escalate\|*) ;; *) fail "captain verb did not escalate ($kw): $out" ;; esac
  done
  pass "captain-relevant status verbs escalate"
}

test_classify_check_and_unknown_escalate() {
  local out
  out=$(classify_check "check: /s/c.check.sh: merged: https://x")
  case "$out" in escalate\|*) ;; *) fail "check did not escalate: $out" ;; esac
  out=$(classify_unknown "frobnicate: weird")
  case "$out" in escalate\|*) ;; *) fail "unknown did not fail-safe escalate: $out" ;; esac
  out=$(classify_heartbeat)
  case "$out" in self\|*) ;; *) fail "heartbeat did not self-handle: $out" ;; esac
  pass "check + unknown escalate; heartbeat self-handles"
}

test_stale_transient_self_records_marker() {
  local dir state
  dir=$(make_supercase stale-transient)
  state="$dir/state"
  printf 'working: building\n' > "$state/qux-w4.status"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-qux-w4" "$state"
  [ -e "$state/.subsuper-stale-qux-w4" ] || fail "stale marker was not recorded"
  [ ! -s "$state/.subsuper-escalations" ] || fail "transient stale did not self-handle"
  pass "transient stale self-handles and records a persistence marker"
}

test_stale_diagnostic_wedge_survives_busy_housekeeping() {
  local case_name dir state fakebin key task win pane reason status_line action_log
  for case_name in working prior-terminal paused; do
    dir=$(make_supercase "stale-diagnostic-$case_name")
    state="$dir/state"
    fakebin="$dir/fakebin"
    task="suffix-$case_name"
    win="sess:fm-$task"
    pane="$dir/pane.txt"
    action_log="$dir/actions.log"
    reason="stale: $win (idle 500s, possible wedge, escalation 3, demand-deep-inspection: same pane has wedge-escalated 3 times in a row - do not re-absorb on the run-step/pane state alone)"
    fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux"
    case "$case_name" in
      working) status_line='working: building' ;;
      prior-terminal) status_line='done: already surfaced' ;;
      paused) status_line='paused: awaiting an external dependency' ;;
    esac
    printf '%s\n' "$status_line" > "$state/$task.status"
    printf 'Working...\n' > "$pane"
    key=$(printf '%s' "$task" | tr ':/.' '___')
    echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
    [ "$case_name" = prior-terminal ] \
      && seen_through "$state" "$task"
    [ "$case_name" = paused ] \
      && echo $(( $(date +%s) - 500 )) > "$state/.subsuper-paused-$key"

    (
      kill() { printf 'kill %s\n' "$*" >> "$action_log"; }
      fm_backend_send_text_submit() { printf 'interrupt %s\n' "$*" >> "$action_log"; }
      LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
        FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
    )
    case "$case_name" in
      paused)
        # A current declared wait owns the cadence: the enriched wedge routes to the
        # bounded PAUSE_RESURFACE_SECS recheck instead of escalating on the wedge
        # cadence. test_enriched_wedge_under_declared_wait_uses_pause_cadence pins
        # the full cadence, including the one recheck that still re-surfaces it.
        [ ! -s "$state/.subsuper-escalations" ] \
          || fail "paused enriched wedge escalated instead of routing to the pause cadence: $(cat "$state/.subsuper-escalations")"
        [ -e "$state/.subsuper-paused-$key" ] \
          || fail "paused enriched wedge erased ordinary pause tracking" ;;
      *)
        [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" = 1 ] \
          || fail "$case_name enriched wedge did not produce exactly one escalation"
        grep -F "${reason#stale: }" "$state/.subsuper-escalations" >/dev/null \
          || fail "$case_name enriched wedge lost its demand-deep-inspection detail"
        [ ! -e "$state/.subsuper-paused-$key" ] \
          || fail "$case_name enriched wedge created pause tracking" ;;
    esac
    [ ! -e "$state/.subsuper-stale-$key" ] \
      || fail "$case_name enriched wedge retained ordinary stale tracking"
    [ ! -s "$action_log" ] \
      || fail "$case_name enriched wedge interrupted or killed the busy worker"
  done
  pass "enriched stale wedges bypass status absorption except under a declared wait, without disturbing busy workers"
}

# The second half of issue #3149. The watcher's wedge timer emits an enriched
# "idle Ns, possible wedge, escalation N" reason for any pane it reads as frozen -
# including one whose crew has a CURRENT declared wait, because the watcher's own
# provably-working classification and the crew's status line can disagree (a crew
# that declares `paused:` while its no-mistakes run is still attributed to its code
# reads `working` to pause_state_class and takes the wedge timer). handle_wake's
# enriched-wedge override force-escalated every such reason, discarding the `pause`
# verdict classify_stale had already returned for the same pane, so a healthy
# declared wait was escalated once per STALE_ESCALATE_SECS for as long as it lasted.
# A declaration is categorically stronger than the run-step/pane state the enriched
# reason tells the supervisor not to re-absorb on, so it routes the pane to the long
# PAUSE_RESURFACE_SECS recheck instead. This drives repeated enriched wedges through
# the real handle_wake/housekeeping pair and asserts the cadence, not just one wake.
test_enriched_wedge_under_declared_wait_uses_pause_cadence() {
  local dir state fakebin task win pane key reason i escalations
  dir=$(make_supercase enriched-wedge-declared-wait)
  state="$dir/state"; fakebin="$dir/fakebin"
  task=paused-wedge-w1; win="sess:fm-$task"; pane="$dir/pane.txt"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  fm_write_meta "$state/$task.meta" "window=$win" "backend=tmux"
  printf 'working: dispatching the long audit\npaused: the audit engine is running to completion\n' \
    > "$state/$task.status"
  printf 'idle prompt $\n' > "$pane"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  assert_present "$state/.subsuper-paused-$key" "ordinary stale did not recognize the declared pause"
  [ ! -s "$state/.subsuper-escalations" ] || fail "ordinary stale escalated the declared pause"

  # Four consecutive wedge-cadence deliveries, exactly as the watcher emits them once
  # a pane crosses STALE_ESCALATE_SECS repeatedly.
  for i in 2 3 4 5; do
    if [ "$i" -ge 3 ]; then
      # Past FM_WEDGE_DEMAND_INSPECT_COUNT the watcher enriches the same reason with
      # its demand-deep-inspection marker; a declaration outranks both forms.
      reason="stale: $win (idle 250s, possible wedge, escalation $i, demand-deep-inspection: same pane has wedge-escalated $i times in a row - do not re-absorb on the run-step/pane state alone)"
    else
      reason="stale: $win (idle 250s, possible wedge, escalation $i)"
    fi
    LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
      FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=3600 housekeeping "$state"
  done

  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a declared wait escalated inside one PAUSE_RESURFACE_SECS window: $(cat "$state/.subsuper-escalations")"
  [ -e "$state/.subsuper-paused-$key" ] \
    || fail "an enriched wedge under a declared wait did not record pause tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] \
    || fail "an enriched wedge under a declared wait left wedge aging in place"

  # Past PAUSE_RESURFACE_SECS the wait must re-surface exactly once as an
  # awaiting-external recheck (never a wedge) and reset its window.
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
    housekeeping "$state"
  escalations=0
  [ -s "$state/.subsuper-escalations" ] \
    && escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" = 1 ] || fail "the pause window produced $escalations escalations, expected exactly one recheck"
  grep -F "awaiting external" "$state/.subsuper-escalations" >/dev/null \
    || fail "the one pause-window escalation was not an awaiting-external recheck"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null \
    && fail "the pause-window recheck was mislabeled a possible wedge"

  # A later status append that stops declaring the wait ends the routing: the same
  # enriched wedge escalates again, unchanged.
  : > "$state/.subsuper-escalations"
  printf 'working: the audit finished, resuming\n' >> "$state/$task.status"
  reason="stale: $win (idle 250s, possible wedge, escalation 6)"
  LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" handle_wake "$reason" "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
    housekeeping "$state"
  grep -F "${reason#stale: }" "$state/.subsuper-escalations" >/dev/null \
    || fail "wedge escalation was not restored after the crew left its declared wait"
  [ ! -e "$state/.subsuper-paused-$key" ] \
    || fail "pause tracking survived a status append that no longer declares the wait"
  pass "an enriched wedge under a declared wait uses the pause cadence and restores wedge detection on resume"
}

test_stale_terminal_escalates() {
  local dir state
  dir=$(make_supercase stale-terminal)
  state="$dir/state"
  printf 'done: ready in branch fm/t1\n' > "$state/fin-t5.status"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-fin-t5" "$state"
  assert_contains "$(cat "$state/.subsuper-escalations")" "done: ready in branch fm/t1" "terminal tmux stale did not escalate"
  fm_write_meta "$state/herdr-t5.meta" "window=default:w1:p2" backend=herdr herdr_terminal_id=live
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-t5.status"
  (
    stub_herdr_live_terminal
    FM_STATE_OVERRIDE="$state" handle_wake "stale: default:w1:p2" "$state"
  ) || fail "could not handle terminal Herdr stale"
  assert_contains "$(cat "$state/.subsuper-escalations")" "done: ready in branch fm/herdr" "terminal Herdr stale missed the verified owner's status"
  pass "stale + terminal status escalates immediately"
}

test_stale_actionable_wait_escalates_and_keeps_pause_cadence() {
  local dir state win key out reason resumed_win resumed_key
  dir=$(make_supercase stale-actionable-wait); state="$dir/state"
  win="sess:fm-waiting-r10"; key=$(printf '%s' waiting-r10 | tr ':/.' '___')
  printf 'blocked [key=release]: need captain approval\npaused: waiting for release access\n' \
    > "$state/waiting-r10.status"

  reason="stale: $win (idle 250s, possible wedge, escalation 3, demand-deep-inspection: inspect the repeated wedge)"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "$reason" "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in *"blocked [key=release]: need captain approval"*) ;;
    *) fail "the stale escalation did not name the blocker behind the current wait: $out" ;;
  esac
  [ -e "$state/.subsuper-paused-$key" ] \
    || fail "an actionable current wait did not retain its pause cadence"
  [ ! -e "$state/.subsuper-stale-$key" ] \
    || fail "an actionable current wait was also aged as a wedge"

  resumed_win="sess:fm-resumed-r10"; resumed_key=$(printf '%s' resumed-r10 | tr ':/.' '___')
  printf 'paused: old wait\nworking: resumed after access arrived\n' > "$state/resumed-r10.status"
  printf '1' > "$state/.subsuper-paused-$resumed_key"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $resumed_win" "$state"
  [ ! -e "$state/.subsuper-paused-$resumed_key" ] \
    || fail "an older pause declaration kept a resumed crew on pause cadence"
  [ -e "$state/.subsuper-stale-$resumed_key" ] \
    || fail "a resumed crew did not return to ordinary stale aging"
  pass "stale escalation and current wait cadence remain independent"
}

# A DECLARED external-wait pause (paused:) is neither a wedge nor a terminal
# escalation: classify_stale returns the `pause` action so handle_wake records a
# pause marker (long re-surface cadence) rather than a wedge stale marker.
test_stale_paused_classifies_pause() {
  local dir state pause_reason
  dir=$(make_supercase stale-paused)
  state="$dir/state"
  pause_reason='paused: waiting for upstream checks green, merged, and blocked state to clear'
  status_is_captain_relevant "$pause_reason" && fail "pause reason phrases made the status captain-relevant"
  printf '%s\n' "$pause_reason" > "$state/held-w9.status"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-held-w9" "$state"
  assert_present "$state/.subsuper-paused-held-w9" "stale wake did not track the declared wait"
  assert_absent "$state/.subsuper-stale-held-w9" "declared wait started a wedge timer"
  [ ! -s "$state/.subsuper-escalations" ] || fail "stale wake escalated the declared wait"
  pass "paused reasons with captain phrases remain pause-classified"
}

# A verified captain-held transfer is the other declaration that leaves an idle pane
# EXPECTED, so it earns the same pause action as paused: rather than being aged as a
# wedge. The wait itself is already durable in the captain-held backlog task.
test_stale_captain_held_classifies_pause() {
  local dir state held_reason
  dir=$(make_supercase stale-captain-held)
  state="$dir/state"
  held_reason='captain-held [key=route]: tracked by task-decision-route'
  status_is_captain_relevant "$held_reason" && fail "a captain-held transfer line was treated as captain-relevant"
  printf '%s\n' "$held_reason" > "$state/held-w9h.status"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-held-w9h" "$state"
  assert_present "$state/.subsuper-paused-held-w9h" "stale wake did not track the captain-held transfer"
  assert_absent "$state/.subsuper-stale-held-w9h" "captain-held transfer started a wedge timer"
  [ ! -s "$state/.subsuper-escalations" ] || fail "stale wake escalated the captain-held transfer"
  pass "a captain-held transfer classifies as pause, not as a wedge candidate"
}

# handle_wake on a paused stale records a pause marker, drops any pre-existing wedge
# marker (so a working->paused pane is not still wedge-aged), and does NOT escalate
# on the wake itself - the recheck is housekeeping's job on the long cadence.
test_handle_wake_paused_records_pause_marker() {
  local dir state key win
  dir=$(make_supercase handle-paused)
  state="$dir/state"
  win="sess:fm-held-w10"
  printf 'paused: awaiting the vendor rate-limit reset\n' > "$state/held-w10.status"
  key=$(printf '%s' "held-w10" | tr ':/.' '___')
  date +%s > "$state/.subsuper-stale-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "pause marker not recorded by handle_wake"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "wedge marker not cleared when the crew declared a pause"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a declared pause escalated on the wake itself (should defer to the long recheck)"
  pass "handle_wake on a paused stale records a pause marker, drops the wedge marker, and does not escalate"
}

test_named_endpoint_loss_preserves_the_live_tasks_tracking() {
  local dir state win watcher_key reason lost live order
  dir=$(make_supercase named-endpoint-loss)
  win=shared:w1:p2
  watcher_key=$(printf '%s' "$win" | tr '.:/' '___')
  for order in lost-first live-first; do
    state="$dir/$order"; mkdir "$state"
    case "$order" in
      lost-first) lost=a-lost; live=z-live ;;
      live-first) lost=z-lost; live=a-live ;;
    esac
    fm_write_meta "$state/$live.meta" "window=$win" backend=herdr kind=ship spawn_gen=current
    fm_write_meta "$state/$lost.meta" "window=$win" backend=herdr kind=ship spawn_gen=old
    printf 'herdr:%s\told\n' "$win" > "$state/$lost.missing-endpoint"
    date +%s > "$state/.subsuper-paused-$lost"
    date +%s > "$state/.subsuper-paused-$live"
    date +%s > "$state/.stale-since-$watcher_key"
    reason="$win (the recorded endpoint is gone for task $lost)"
    FM_STATE_OVERRIDE="$state" handle_wake "stale: $reason" "$state"
    [ "$(cat "$state/.subsuper-escalations")" = "$reason" ] || fail "the loss escalation did not name its task"
    [ ! -e "$state/.subsuper-paused-$lost" ] || fail "the lost record retained its daemon pause"
    [ -e "$state/.subsuper-paused-$live" ] || fail "the loss cleared the live record's daemon pause"
    printf 'paused: waiting\n' > "$state/$lost.status"
    printf 'paused: waiting\n' > "$state/$live.status"
    migrate_watcher_pause_markers "$state"
    [ ! -e "$state/.subsuper-paused-$lost" ] || fail "housekeeping restored the lost record's daemon pause"
    [ -e "$state/.subsuper-paused-$live" ] || fail "housekeeping cleared the live record's daemon pause"
    [ -e "$state/.stale-since-$watcher_key" ] || fail "the loss cleared the live pane's stale timer"
    fm_write_meta "$state/$lost.meta" "window=$win" backend=herdr kind=ship spawn_gen=relaunched
    date +%s > "$state/.subsuper-paused-$lost"
    FM_STATE_OVERRIDE="$state" handle_wake "stale: $reason" "$state"
    [ -e "$state/.subsuper-paused-$lost" ] || fail "the earlier loss cleared the relaunched record's pause"
  done
  pass "named endpoint loss escalates the lost record without clearing the replacement's tracking"
}

export_stale_fixture_env() {
  local fixture_root=$1 fixture_state=$2
  export PATH="$fixture_root/fakebin:$PATH" FM_HOME="$fixture_root" \
    FM_STATE_OVERRIDE="$fixture_state" FM_ESCALATE_BATCH_SECS=999
}

test_queued_stale_uses_verified_owner_at_drain_time() {
  local dir state win=shared:w1:p2
  dir=$(make_supercase queued-stale-pane-reuse)
  state="$dir/state"
  export_stale_fixture_env "$dir" "$state"
  fm_write_meta "$state/a-original.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=original
  append_wake "$state" stale "$win" "stale: $win" || fail "could not queue the original worker's stale wake"

  fm_write_meta "$state/z-replacement.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=live
  stub_herdr_live_terminal
  handle_durable_wakes fallback "$state" || fail "could not handle the queued stale wake"
  assert_absent "$state/.subsuper-stale-a-original" "the queued stale wake tracked the worker formerly on the pane"
  assert_present "$state/.subsuper-stale-z-replacement" "the queued stale wake did not track the verified owner at drain time"
  pass "a queued stale wake follows the verified owner at drain time after Herdr pane reuse"
}

# Two task records name one Herdr pane: the earlier record's terminal is gone
# and a later worker owns the pane now. Only the recorded terminal identity
# says which record the live pane belongs to. The stub matches a record whose
# recorded terminal is "live", like a real pane read would.
stub_herdr_live_terminal() {
  fm_backend_source herdr || fail "could not load the Herdr backend"
  fm_backend_herdr_task_identity_state() {
    if [ "$(fm_meta_get "${FM_BACKEND_HERDR_ENDPOINT_META:-}" herdr_terminal_id)" = live ]; then
      printf 'match'
    else
      printf 'mismatch'
    fi
  }
}

test_unnamed_endpoint_loss_leaves_replacement_tracking() {
  local dir state reason win=shared:w1:p2
  dir=$(make_supercase unnamed-endpoint-loss)
  state="$dir/state"
  fm_write_meta "$state/a-original.meta" "window=$win" backend=herdr spawn_gen=old herdr_terminal_id=old
  fm_write_meta "$state/z-replacement.meta" "window=$win" backend=herdr spawn_gen=new herdr_terminal_id=live
  printf 'herdr:%s\told\n' "$win" > "$state/a-original.missing-endpoint"
  printf '1\n' > "$state/.subsuper-stale-a-original"
  printf '2\n' > "$state/.subsuper-stale-z-replacement"
  stub_herdr_live_terminal
  reason="$win (the recorded endpoint is gone)"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $reason" "$state" || fail "could not route the unnamed loss"
  [ "$(cat "$state/.subsuper-escalations")" = "$reason" ] || fail "the unnamed loss did not reach the digest"
  assert_absent "$state/.subsuper-stale-a-original" "the confirmed lost record kept its stale timer"
  [ "$(cat "$state/.subsuper-stale-z-replacement")" = 2 ] || fail "the old loss changed the replacement's stale timer"
  pass "an unnamed loss escalates and clears only a record with confirmed loss"
}

# shellcheck disable=SC2329 # The daemon calls the backend stubs indirectly.
test_away_stale_wake_surfaces_when_shared_owner_is_unreadable() {
  local dir state backend win reason digest
  dir=$(make_supercase away-stale-unreadable)
  for backend in herdr zellij; do
    state="$dir/$backend"; mkdir "$state"
    case "$backend" in herdr) win=shared:w1:p2 ;; zellij) win=shared:2 ;; esac
    fm_write_meta "$state/a-old.meta" "window=$win" "backend=$backend" herdr_terminal_id=old
    fm_write_meta "$state/z-live.meta" "window=$win" "backend=$backend" herdr_terminal_id=live
    printf 'paused: waiting on the vendor\n' > "$state/a-old.status"
    printf 'working: implementing\n' > "$state/z-live.status"
    printf '1\n' > "$state/.subsuper-stale-z-live"
    reason="$win (idle 500s, possible wedge, escalation 2)"
    (
      fm_backend_source "$backend" || fail "could not load the $backend backend"
      fm_backend_herdr_task_identity_state() {
        case "$(fm_meta_get "$FM_BACKEND_HERDR_ENDPOINT_META" herdr_terminal_id)" in
          old) printf 'mismatch' ;;
          live) printf 'unreadable' ;;
        esac
      }
      fm_backend_herdr_server_running_state() { printf 'unknown'; }
      fm_backend_zellij_tab_for_pane() { return 1; }
      FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $reason" "$state"
    ) || fail "$backend: could not route the unverified stale wake"
    digest=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
    assert_contains "$digest" "$reason" "$backend: the unverified stale wake was suppressed"
    assert_contains "$digest" "task owner unverified" "$backend: the stale wake did not report the unknown owner"
    assert_absent "$state/.subsuper-paused-a-old" "$backend: the old task's pause was attributed to the pane"
    [ "$(cat "$state/.subsuper-stale-z-live")" = 1 ] || fail "$backend: the unverified wake changed the live timer"
  done
  pass "an unreadable shared Herdr or Zellij pane surfaces without assigning a task"
}

# shellcheck disable=SC2329 # The daemon calls the backend stubs indirectly.
test_queued_stale_surfaces_after_owner_relaunches_elsewhere() {
  local dir state backend old_win new_win digest
  dir=$(make_supercase queued-stale-owner-relaunched)
  for backend in herdr zellij; do
    state="$dir/$backend"; mkdir "$state"
    case "$backend" in
      herdr) old_win=shared:w1:p2; new_win=shared:w1:p3 ;;
      zellij) old_win=shared:2; new_win=shared:3 ;;
    esac
    fm_write_meta "$state/a-retired.meta" "window=$old_win" "backend=$backend" herdr_terminal_id=old
    fm_write_meta "$state/z-worker.meta" "window=$old_win" "backend=$backend" herdr_terminal_id=before
    printf 'paused: waiting on the vendor\n' > "$state/a-retired.status"
    append_wake "$state" stale "$old_win" "stale: $old_win" || fail "$backend: could not queue the stale wake"
    fm_write_meta "$state/z-worker.meta" "window=$new_win" "backend=$backend" herdr_terminal_id=after
    (
      export_stale_fixture_env "$dir" "$state"
      fm_backend_source "$backend" || fail "could not load the $backend backend"
      fm_backend_herdr_task_identity_state() {
        if [ "$1" = "$old_win" ]; then printf 'mismatch'; else printf 'match'; fi
      }
      fm_backend_zellij_tab_for_pane() {
        [ "$2" = 3 ] && printf '7'
      }
      fm_backend_zellij_tab_label_match() { [ "$2" = 7 ] && [ "$3" = fm-z-worker ] && printf 'legacy'; }
      handle_durable_wakes fallback "$state" || fail "$backend: could not drain the stale wake"
      handle_wake "stale: $new_win" "$state" || fail "$backend: could not handle the new pane's wake"
    ) || fail "$backend: stale wake handling failed"
    digest=$(fm_afk_escalation_text < "$state/.subsuper-escalations")
    [ "$digest" = "$old_win (task owner unverified)" ] || fail "$backend: expected only the retired pane to surface, got '$digest'"
    assert_absent "$state/.subsuper-paused-a-retired" "$backend: the retired record suppressed the stale wake"
    assert_present "$state/.subsuper-stale-z-worker" "$backend: the new pane did not track its verified owner"
  done
  pass "a queued stale wake surfaces after its owner relaunches on another pane"
}

# shellcheck disable=SC2329 # The daemon calls the backend stubs indirectly.
test_shared_pane_cleanup_preserves_live_owners_watcher_markers() {
  local dir state backend win key marker
  local -a markers=(paused paused-rechecked paused-resurfaced stale stale-since wedge-escalations writing-since writing-resurfaced)
  dir=$(make_supercase shared-pane-pause-cleanup)
  for backend in herdr zellij; do
    state="$dir/$backend"; mkdir "$state"
    case "$backend" in
      herdr) win=shared:w1:p2; key=shared_w1_p2 ;;
      zellij) win=shared:2; key=shared_2 ;;
    esac
    fm_write_meta "$state/a-retired.meta" "window=$win" "backend=$backend" kind=ship herdr_terminal_id=old
    fm_write_meta "$state/z-live.meta" "window=$win" "backend=$backend" kind=secondmate "worktree=$dir/live-home"
    printf 'working: old status from before replacement\n' > "$state/a-retired.status"
    printf 'paused: awaiting a vendor release\n' > "$state/z-live.status"
    printf '1\n' > "$state/.subsuper-paused-a-retired"
    for marker in "${markers[@]}"; do
      printf '1\n' > "$state/.$marker-$key"
    done
    (
      if [ "$backend" = herdr ]; then
        fm_backend_source herdr || fail "could not load the Herdr backend"
        fm_backend_herdr_pane_identity_state() {
          if [ "$3" = cwd ] && [ "$4" = "$dir/live-home" ]; then
            printf 'match'
          else
            printf 'mismatch'
          fi
        }
      else
        fm_backend_source zellij || fail "could not load the Zellij backend"
        fm_backend_zellij_tab_for_pane() { [ "$2" = 2 ] && printf '7'; }
        fm_backend_zellij_tab_label_match() { [ "$2" = 7 ] && [ "$3" = fm-z-live ] && printf 'legacy'; }
      fi
      FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/a-retired.status" "$state"
      assert_absent "$state/.subsuper-paused-a-retired" "$backend: old task retained its own pause timer"
      for marker in "${markers[@]}"; do
        assert_present "$state/.$marker-$key" "$backend: retired task's signal erased the live owner's $marker marker"
      done
      FM_STATE_OVERRIDE="$state" housekeeping "$state"
      assert_present "$state/.subsuper-paused-z-live" "$backend: housekeeping did not track the live owner's wait"
      for marker in "${markers[@]}"; do
        assert_present "$state/.$marker-$key" "$backend: housekeeping erased the live owner's $marker marker"
      done
      printf 'working: release arrived, resuming\n' >> "$state/z-live.status"
      FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/z-live.status" "$state"
      assert_absent "$state/.subsuper-paused-z-live" "$backend: resumed owner retained its daemon pause"
      for marker in "${markers[@]}"; do
        assert_absent "$state/.$marker-$key" "$backend: verified owner could not clear its $marker marker"
      done
    ) || fail "$backend: shared-pane pause cleanup failed"
  done
  pass "only the verified pane owner can clear shared watcher markers during pause reconciliation"
}

# shellcheck disable=SC2329 # The Zellij adapter calls the stubs indirectly.
test_zellij_scoped_owner_wins_over_colliding_legacy_title() {
  local dir state digest win=shared:2 retired=firstmate-12ab34cd-build
  dir=$(make_supercase zellij-scoped-owner)
  state="$dir/state"; digest="$state/.subsuper-escalations"
  export_stale_fixture_env "$dir" "$state"
  fm_write_meta "$state/build.meta" "window=$win" backend=zellij kind=ship harness=claude
  fm_write_meta "$state/$retired.meta" "window=$win" backend=zellij kind=ship harness=claude
  printf 'paused: awaiting a vendor release\n' > "$state/build.status"
  printf 'working: retired task progress\n' > "$state/$retired.status"
  printf '1\n' > "$state/.paused-shared_2"
  printf '1\n' > "$state/.paused-resurfaced-shared_2"
  fm_backend_source zellij || fail "could not load the Zellij backend"
  fm_backend_zellij_home_label() { printf 'firstmate-12ab34cd'; }
  fm_backend_zellij_session_exists() { [ "$1" = shared ]; }
  fm_backend_zellij_cli() {
    case "$*" in
      'shared action list-panes --json') printf '[{"id":2,"tab_id":7,"is_plugin":false}]' ;;
      'shared action list-tabs --json') printf '[{"tab_id":7,"name":"fm-firstmate-12ab34cd-build"}]' ;;
      'shared action dump-screen --pane-id 2') printf 'idle prompt\n' ;;
      *) return 1 ;;
    esac
  }

  append_wake "$state" stale "$win" "stale: $win" || fail "could not queue the Zellij stale wake"
  handle_durable_wakes fallback "$state" || fail "could not drain the Zellij stale wake"
  [ ! -s "$digest" ] || fail "the colliding legacy title hid the scoped owner's pause"
  assert_present "$state/.subsuper-paused-build" "the scoped owner did not enter pause tracking"
  handle_wake "signal: $state/$retired.status" "$state" || fail "could not handle the retired task's signal"
  assert_present "$state/.paused-resurfaced-shared_2" "the retired task cleared the scoped owner's pause throttle"
  FM_PAUSE_RESURFACE_SECS=0 housekeeping "$state"
  assert_contains "$(cat "$digest" 2>/dev/null || true)" "awaiting external" "the scoped owner's pause recheck did not surface"
  assert_present "$state/.paused-shared_2" "housekeeping cleared the scoped owner's pause tracking"

  printf 'working: release arrived\n' >> "$state/build.status"
  handle_wake "signal: $state/build.status" "$state" || fail "could not handle the scoped owner's resume signal"
  assert_absent "$state/.paused-shared_2" "the scoped owner could not clear its pause tracking"
  : > "$digest"
  printf '1\n' > "$state/.subsuper-stale-$retired"
  FM_STALE_ESCALATE_SECS=0 housekeeping "$state"
  [ ! -s "$digest" ] || fail "the retired task's timer read the scoped owner's pane"
  handle_wake "stale: $win" "$state" || fail "could not handle the scoped owner's stale wake"
  FM_STALE_ESCALATE_SECS=0 housekeeping "$state"
  assert_contains "$(cat "$digest" 2>/dev/null || true)" "(possible wedge): $win" "the scoped owner's stale timer did not recheck its idle pane"
  pass "the scoped Zellij owner wins attribution, pause cleanup and rechecks against a colliding legacy title"
}

test_inbox_alerts_keep_the_original_task_after_pane_reuse() {
  local dir state win=shared:w1:p2 inbox rec detail reason
  dir=$(make_supercase shared-pane-inbox-alert)
  state="$dir/state"
  inbox="$state/a-retired.inbox"
  rec="$inbox/001.msg"
  fm_write_meta "$state/a-retired.meta" "window=$win" backend=herdr herdr_terminal_id=old
  fm_write_meta "$state/z-live.meta" "window=$win" backend=herdr herdr_terminal_id=live
  printf 'working: replacement worker progress\n' > "$state/z-live.status"
  stub_herdr_live_terminal
  for detail in \
    "unread firstmate instruction: $rec is unhandled and the worker's agent has exited or its endpoint is missing, so the doorbell was not typed; recover the worker" \
    "steering-inbox ladder bookkeeping unwritable: $inbox/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory" \
    "unread firstmate instruction: $rec still unhandled after 3 doorbell delivery attempts with an idle pane; inspect the worker"; do
    reason="$win ($detail)"
    : > "$state/.subsuper-escalations"
    FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $reason" "$state" || fail "could not handle inbox alert"
    [ "$(cat "$state/.subsuper-escalations")" = "$reason" ] || fail "inbox alert did not surface with its original task path: $detail"
    assert_absent "$state/.subsuper-seen-status-z-live" "inbox alert advanced the replacement's status cursor"
    assert_absent "$state/.subsuper-stale-z-live" "inbox alert started the replacement's wedge timer"
  done
  pass "all steering-inbox alerts preserve the original task after Herdr pane reuse"
}

test_remote_route_does_not_shadow_zellij_inbox_alerts() {
  local dir state win=remote:2 inbox rec detail reason buffer
  dir=$(make_supercase zellij-inbox-remote-collision)
  state="$dir/state"
  inbox="$state/a-retired.inbox"
  rec="$inbox/001.msg"
  buffer="$state/.subsuper-escalations"
  fm_write_meta "$state/2.meta" "window=$win" kind=secondmate remote_host=another-host
  fm_write_meta "$state/a-retired.meta" "window=$win" backend=zellij kind=ship
  fm_write_meta "$state/z-replacement.meta" "window=$win" backend=zellij kind=ship
  printf 'paused: waiting on the vendor\n' > "$state/z-replacement.status"
  cat > "$dir/fakebin/zellij" <<'SH'
#!/usr/bin/env bash
case "$*" in
  '--session remote action list-panes --json') printf '[{"id":2,"tab_id":7,"is_plugin":false}]' ;;
  '--session remote action list-tabs --json') printf '[{"tab_id":7,"name":"fm-z-replacement"}]' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/zellij"

  for detail in \
    "unread firstmate instruction: $rec still unhandled after 3 doorbell delivery attempts with an idle pane; inspect the worker" \
    "steering-inbox ladder bookkeeping unwritable: $inbox/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory"; do
    reason="$win ($detail)"
    : > "$buffer"
    append_wake "$state" stale "$win" "stale: $reason" || fail "could not queue the Zellij inbox alert"
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" PATH="$dir/fakebin:$PATH" FM_ESCALATE_BATCH_SECS=999 \
      handle_durable_wakes fallback "$state" || fail "could not drain the Zellij inbox alert"
    [ "$(fm_afk_escalation_text < "$buffer")" = "$reason" ] || fail "the remote route hid or changed the Zellij inbox alert"
    [ ! -s "$state/.wake-queue" ] || fail "the surfaced Zellij inbox alert was not acknowledged"
    assert_absent "$state/.subsuper-paused-z-replacement" "the inbox alert was classified using the replacement's pause"
  done

  : > "$buffer"
  FM_HOME="$dir" PATH="$dir/fakebin:$PATH" FM_ESCALATE_BATCH_SECS=999 \
    handle_wake "stale: $win" "$state" || fail "could not classify ordinary Zellij staleness"
  [ ! -s "$buffer" ] || fail "ordinary Zellij staleness bypassed the replacement's pause"
  assert_present "$state/.subsuper-paused-z-replacement" "ordinary Zellij staleness did not track the verified owner's pause"
  pass "a matching remote route cannot hide the original Zellij inbox alert"
}

test_tmux_inbox_alerts_follow_declared_wait() {
  local dir state win=sess:fm-paused-worker inbox rec detail
  dir=$(make_supercase tmux-inbox-alert-pause)
  state="$dir/state"
  inbox="$state/paused-worker.inbox"
  rec="$inbox/001.msg"
  fm_write_meta "$state/paused-worker.meta" "window=$win" backend=tmux
  printf 'paused: waiting on the vendor\n' > "$state/paused-worker.status"
  for detail in \
    "unread firstmate instruction: $rec is unhandled and the worker's agent has exited or its endpoint is missing, so the doorbell was not typed; recover the worker" \
    "steering-inbox ladder bookkeeping unwritable: $inbox/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory" \
    "unread firstmate instruction: $rec still unhandled after 3 doorbell delivery attempts with an idle pane; inspect the worker"; do
    printf '1\n' > "$state/.subsuper-stale-paused-worker"
    FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $win ($detail)" "$state" || fail "could not handle tmux inbox alert"
    assert_absent "$state/.subsuper-escalations" "the tmux inbox alert bypassed the declared wait"
    assert_present "$state/.subsuper-paused-paused-worker" "the tmux inbox alert skipped pause tracking"
    assert_absent "$state/.subsuper-stale-paused-worker" "the tmux inbox alert kept wedge tracking for a declared wait"
  done
  pass "tmux steering-inbox alerts follow the declared-wait cadence"
}

test_queued_herdr_blocked_alert_surfaces_after_pane_reuse() {
  local dir state win=shared:w1:p2 alert
  dir=$(make_supercase queued-herdr-blocked)
  state="$dir/state"
  export_stale_fixture_env "$dir" "$state"
  fm_write_meta "$state/a-blocked.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=old
  alert="$win (herdr: agent blocked - waiting on human, escalated immediately, not via wedge timer)"
  append_wake "$state" stale "$win" "stale: $alert" || fail "could not queue the native blocked alert"

  fm_write_meta "$state/z-replacement.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=live
  printf 'paused: awaiting a vendor release\n' > "$state/z-replacement.status"
  stub_herdr_live_terminal
  handle_durable_wakes fallback "$state" || fail "could not drain the native blocked alert"
  [ "$(fm_afk_escalation_text < "$state/.subsuper-escalations")" = "$alert" ] || fail "the replacement's pause suppressed or changed the native blocked alert"
  [ ! -s "$state/.wake-queue" ] || fail "the escalated native blocked alert was not acknowledged"
  assert_absent "$state/.subsuper-paused-z-replacement" "the blocked alert started the replacement's pause timer"
  assert_absent "$state/.subsuper-stale-z-replacement" "the blocked alert started the replacement's stale timer"
  assert_absent "$state/.subsuper-seen-status-z-replacement" "the blocked alert advanced the replacement's status cursor"
  pass "a native Herdr blocked alert reaches the digest despite a paused replacement"
}

# shellcheck disable=SC2329 # The daemon calls the backend stubs indirectly.
test_queued_wedge_survives_replacement_pause() {
  local dir state backend win wedge buffer
  dir=$(make_supercase queued-wedge-paused-replacement)
  for backend in herdr zellij; do
    state="$dir/$backend"; mkdir "$state"
    buffer="$state/.subsuper-escalations"
    case "$backend" in
      herdr)
        win=shared:w1:p2
        wedge="$win (idle 500s, possible wedge, escalation 1)"
        ;;
      zellij)
        win=shared:2
        wedge="$win (idle 500s, possible wedge, escalation 3, demand-deep-inspection: inspect the repeated wedge)"
        ;;
    esac
    fm_write_meta "$state/a-original.meta" "window=$win" "backend=$backend" herdr_terminal_id=old
    printf 'working: compiling\n' > "$state/a-original.status"
    append_wake "$state" stale "$win" "stale: $wedge" || fail "$backend: could not queue the wedge"

    fm_write_meta "$state/z-replacement.meta" "window=$win" "backend=$backend" herdr_terminal_id=live
    printf 'paused: awaiting a vendor release\n' > "$state/z-replacement.status"
    printf '17\n' > "$state/.subsuper-paused-z-replacement"
    (
      export_stale_fixture_env "$dir" "$state"
      if [ "$backend" = herdr ]; then
        stub_herdr_live_terminal
      else
        fm_backend_source zellij || fail "could not load the Zellij backend"
        fm_backend_zellij_tab_for_pane() { [ "$2" = 2 ] && printf '7'; }
        fm_backend_zellij_tab_label_match() { [ "$2" = 7 ] && [ "$3" = fm-z-replacement ] && printf 'legacy'; }
      fi
      handle_durable_wakes fallback "$state" || fail "$backend: could not drain the wedge"
      [ "$(fm_afk_escalation_text < "$buffer")" = "$wedge" ] || fail "$backend: the replacement's pause hid the queued wedge"
      [ ! -s "$state/.wake-queue" ] || fail "$backend: the surfaced wedge was not acknowledged"
      [ "$(cat "$state/.subsuper-paused-z-replacement")" = 17 ] || fail "$backend: the wedge altered the replacement's pause timer"

      : > "$buffer"
      handle_wake "stale: $win" "$state" || fail "$backend: could not handle ordinary stale"
      [ ! -s "$buffer" ] || fail "$backend: ordinary stale escalated a declared wait"
      [ "$(cat "$state/.subsuper-paused-z-replacement")" = 17 ] || fail "$backend: ordinary stale altered the pause timer"
    ) || fail "$backend: could not handle stale wakes on the reused pane"
  done
  pass "a paused replacement can absorb ordinary stale wakes and still surface a queued wedge"
}

test_enriched_wedge_keeps_the_verified_owners_blocker() {
  local dir state win=shared:w1:p2 wedge blocker buffer out
  dir=$(make_supercase shared-pane-wedge-blocker)
  state="$dir/state"
  buffer="$state/.subsuper-escalations"
  fm_write_meta "$state/a-retired.meta" "window=$win" backend=herdr herdr_terminal_id=old
  fm_write_meta "$state/z-live.meta" "window=$win" backend=herdr herdr_terminal_id=live
  printf 'paused: waiting on a vendor\n' > "$state/a-retired.status"
  blocker='blocked [key=deploy]: need approval to release'
  printf '%s\nworking: preparing release notes\n' "$blocker" > "$state/z-live.status"
  wedge="$win (idle 500s, possible wedge, escalation 3, demand-deep-inspection: inspect the repeated wedge)"
  stub_herdr_live_terminal

  mkdir "$buffer"
  if FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $wedge" "$state" 2>/dev/null; then
    fail "an unwritable digest accepted the enriched wedge"
  fi
  assert_absent "$state/.subsuper-seen-status-z-live" "failed buffering marked the blocker as seen"
  rmdir "$buffer"
  FM_ESCALATE_BATCH_SECS=999 handle_wake "stale: $wedge" "$state" || fail "the enriched wedge did not recover"
  out=$(cat "$buffer" 2>/dev/null || true)
  assert_contains "$out" "$wedge" "the enriched wedge lost its diagnostic detail"
  assert_contains "$out" "$blocker" "the enriched wedge lost the verified owner's blocker"
  [ "$(wc -l < "$buffer" | tr -d ' ')" = 1 ] || fail "the wedge and blocker did not share a digest entry"
  [ "$(status_seen_offset "$state" z-live)" = "$(log_size "$state/z-live.status")" ] \
    || fail "successful buffering did not commit the verified owner's captured position"
  assert_absent "$state/.subsuper-seen-status-a-retired" "the enriched wedge acknowledged the retired record's status"
  pass "an enriched wedge reports the verified owner's blocker before marking it seen"
}

test_away_stale_wake_judges_the_pane_owner_on_a_shared_pane() {
  local dir state win=shared:w1:p2 order gone live
  dir=$(make_supercase away-stale-shared-pane)
  for order in gone-first live-first; do
    state="$dir/$order"; mkdir "$state"
    case "$order" in
      gone-first) gone=a-gone; live=z-live ;;
      live-first) gone=z-gone; live=a-live ;;
    esac
    fm_write_meta "$state/$gone.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=old
    fm_write_meta "$state/$live.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=live
    printf 'paused: waiting on the vendor\n' > "$state/$gone.status"
    printf 'working: implementing\n' > "$state/$live.status"
    (
      stub_herdr_live_terminal
      FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
    ) || fail "$order: could not handle the stale wake"
    assert_present "$state/.subsuper-stale-$live" "$order: the stale wake did not start the pane owner's wedge timer"
    assert_absent "$state/.subsuper-paused-$gone" "$order: the stale wake judged the pane by the other record's declared wait"
    assert_absent "$state/.subsuper-stale-$gone" "$order: the stale wake started a timer for a record that no longer owns the pane"
  done
  pass "an away stale wake on a shared Herdr pane judges the record whose recorded terminal owns it"
}

test_away_stale_recheck_judges_the_marked_record_on_a_shared_pane() {
  local dir state win=shared:w1:p3 order gone live
  dir=$(make_supercase away-stale-recheck-shared-pane)
  for order in gone-first live-first; do
    state="$dir/$order"; mkdir "$state"
    case "$order" in
      gone-first) gone=a-gone; live=z-live ;;
      live-first) gone=z-gone; live=a-live ;;
    esac
    fm_write_meta "$state/$gone.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=old
    fm_write_meta "$state/$live.meta" "window=$win" backend=herdr kind=ship herdr_terminal_id=live harness=claude
    printf 'paused: waiting on the vendor\n' > "$state/$gone.status"
    printf 'working: implementing\n' > "$state/$live.status"
    echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$live"
    (
      stub_herdr_live_terminal
      fm_backend_capture() {
        [ "${FM_BACKEND_HERDR_ENDPOINT_META:-}" = "$state/$live.meta" ] || return 1
        printf 'idle prompt\n'
      }
      fm_backend_busy_state() { printf 'idle'; }
      FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
    ) || fail "$order: housekeeping failed"
    grep -Fq "possible wedge" "$state/.subsuper-escalations" 2>/dev/null \
      || fail "$order: the persisted stale was judged by the other record and never escalated"
    assert_absent "$state/.subsuper-stale-$live" "$order: the escalated wedge kept its persistence timer"
  done
  pass "the away stale persistence recheck judges the record that owns its timer on a shared Herdr pane"
}

test_away_rechecks_leave_aliased_timers_alone() {
  local dir state win=shared:w1:p3 started
  dir=$(make_supercase away-stale-marker-alias)
  state="$dir/state"
  fm_write_meta "$state/worker.old.meta" "window=$win" backend=herdr herdr_terminal_id=old
  fm_write_meta "$state/worker_old.meta" "window=$win" backend=herdr herdr_terminal_id=live
  printf 'working: implementing\n' > "$state/worker_old.status"
  (
    stub_herdr_live_terminal
    handle_wake "stale: $win" "$state" || fail "could not handle the first stale wake"
  ) || fail "the verified worker's stale wake failed"
  [ -s "$state/.subsuper-stale-worker_old" ] || fail "the first stale wake did not start a timer"
  started=$(cat "$state/.subsuper-stale-worker_old")
  fm_backend_capture() {
    [ "${FM_BACKEND_HERDR_ENDPOINT_META:-}" = "$state/worker_old.meta" ] || return 1
    printf 'idle prompt\n'
  }
  FM_HEARTBEAT_SCAN_SECS=999999 FM_STALE_ESCALATE_SECS=0 housekeeping "$state"
  [ "$(cat "$state/.subsuper-stale-worker_old")" = "$started" ] || fail "the stale recheck changed an ambiguous timer"

  printf 'paused: waiting on the vendor\n' > "$state/worker_old.status"
  printf '2\n' > "$state/.subsuper-paused-worker_old"
  printf '3\n' > "$state/.subsuper-pause-until-due-worker_old"
  FM_HEARTBEAT_SCAN_SECS=999999 FM_PAUSE_RESURFACE_SECS=0 housekeeping "$state"
  [ "$(cat "$state/.subsuper-paused-worker_old")" = 2 ] || fail "the pause recheck changed an ambiguous timer"
  [ "$(cat "$state/.subsuper-pause-until-due-worker_old")" = 3 ] || fail "the pause recheck cleared an ambiguous due marker"
  [ "$(cat "$state/.subsuper-stale-worker_old")" = "$started" ] || fail "pause reconciliation changed an ambiguous stale timer"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a recheck escalated an ambiguous timer"
  pass "stale and pause rechecks leave colliding task markers untouched"
}

test_handle_wake_paused_signal_records_pause_marker() {
  local dir state key win
  dir=$(make_supercase handle-paused-signal)
  state="$dir/state"
  win="sess:fm-held-w10-signal"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-signal.meta"
  printf 'paused: awaiting the vendor rate-limit reset\n' > "$state/held-w10-signal.status"
  key=$(printf '%s' "held-w10-signal" | tr ':/.' '___')
  date +%s > "$state/.subsuper-stale-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/held-w10-signal.status" "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "pause signal did not record a pause marker"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "pause signal did not clear the wedge marker"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a declared pause signal escalated instead of self-handling"
  pass "handle_wake records a declared pause from a routine signal for long-cadence rechecks"
}

test_handle_wake_terminal_signal_clears_pause_tracking() {
  local dir state key watcher_key win
  dir=$(make_supercase handle-terminal-signal)
  state="$dir/state"
  win="sess:fm-held-w10-terminal"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-terminal.meta"
  printf 'done: upstream landed\n' > "$state/held-w10-terminal.status"
  key=$(printf '%s' "held-w10-terminal" | tr '.:/' '___')
  watcher_key=$(printf '%s' "$win" | tr '.:/' '___')
  date +%s > "$state/.subsuper-paused-$key"
  date +%s > "$state/.subsuper-stale-$key"
  : > "$state/.paused-$watcher_key"
  : > "$state/.stale-$watcher_key"
  : > "$state/.wedge-escalations-$watcher_key"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/held-w10-terminal.status" "$state"
  [ ! -e "$state/.subsuper-paused-$key" ] || fail "terminal signal retained the daemon pause marker"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "terminal signal retained daemon stale tracking"
  [ ! -e "$state/.paused-$watcher_key" ] || fail "terminal signal retained watcher pause tracking"
  [ ! -e "$state/.stale-$watcher_key" ] || fail "terminal signal retained watcher stale tracking"
  [ ! -e "$state/.wedge-escalations-$watcher_key" ] || fail "terminal signal retained watcher wedge tracking"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "terminal stale dedupe restored daemon stale tracking"
  pass "a terminal signal clears pause and stale tracking across both supervisors"
}

test_housekeeping_migrates_watcher_pause_marker() {
  local dir state key win
  dir=$(make_supercase migrate-watcher-pause)
  state="$dir/state"
  win="sess:fm-held-w10-migrate"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-migrate.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/held-w10-migrate.status"
  key=$(printf '%s' "$win" | tr '.:/' '___')
  : > "$state/.paused-$key"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  key=$(printf '%s' "held-w10-migrate" | tr '.:/' '___')
  [ -e "$state/.subsuper-paused-$key" ] || fail "watcher pause marker was not migrated into daemon tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "watcher pause migration left a wedge marker behind"
  pass "housekeeping migrates a normal-watcher's declared pause into daemon tracking"
}

test_housekeeping_migrates_watcher_unpaused_marker_to_clear() {
  local dir state key watcher_key win
  dir=$(make_supercase migrate-watcher-unpaused)
  state="$dir/state"
  win="sess:fm-held-w10-migrate-unpaused"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-migrate-unpaused.meta"
  printf 'working: upstream landed, resuming\n' > "$state/held-w10-migrate-unpaused.status"
  watcher_key=$(printf '%s' "$win" | tr '.:/' '___')
  : > "$state/.paused-$watcher_key"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  key=$(printf '%s' "held-w10-migrate-unpaused" | tr '.:/' '___')
  [ ! -e "$state/.paused-$watcher_key" ] || fail "stale watcher pause marker was not cleared after resume"
  [ ! -e "$state/.subsuper-paused-$key" ] || fail "unpaused watcher handoff created a daemon pause marker"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "unpaused watcher handoff retained daemon stale tracking"
  [ ! -e "$state/.stale-$watcher_key" ] || fail "unpaused watcher handoff retained watcher stale tracking"
  pass "housekeeping clears an already-resumed watcher pause across both supervisors"
}

test_housekeeping_seeds_pause_marker_from_status() {
  local dir state key win
  dir=$(make_supercase seed-paused-status)
  state="$dir/state"
  win="sess:fm-held-w10-seed"
  printf 'window=%s\nkind=ship\n' "$win" > "$state/held-w10-seed.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/held-w10-seed.status"
  key=$(printf '%s' "held-w10-seed" | tr '.:/' '___')
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "paused status did not seed daemon pause tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "paused status seeded wedge tracking"
  pass "housekeeping seeds pause tracking from status without a watcher marker"
}

# housekeeping re-surfaces a stale declared pause only past PAUSE_RESURFACE_SECS,
# as an awaiting-external recheck (never a wedge), and RESETS the marker so the
# window repeats rather than firing once.
test_housekeeping_paused_resurfaces_and_resets() {
  local dir state fakebin win pane key age
  dir=$(make_supercase paused-resurface)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w11"; pane="$dir/pane.txt"
  printf 'paused: holding for the upstream tool release\n' > "$state/held-w11.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w11" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  grep -F "awaiting external" "$state/.subsuper-escalations" >/dev/null 2>&1 || fail "declared pause was not re-surfaced as an awaiting-external recheck"
  grep -F "awaiting the captain" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "declared pause named the captain instead of its external dependency"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "declared pause was mislabeled a possible wedge"
  [ -e "$state/.subsuper-paused-$key" ] || fail "pause marker cleared instead of reset for the next window"
  age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
  [ "$age" -lt 60 ] || fail "pause marker was not reset to now on re-surface (age ${age}s)"
  pass "housekeeping re-surfaces a stale declared pause on the long cadence and resets its window"
}

# The other half of quieting a captain-held task: it must NOT be silenced outright.
# fm-classify-lib.sh's cadence comment is explicit that a forgotten hold cannot rot
# invisibly, so a held task re-surfaces on the same bounded window as a pause, with
# its marker reset so the window repeats instead of firing once. The digest the
# captain reads must also name the captain rather than an external dependency: the
# hold is waiting on the one person reading the digest, so borrowing the pause verb's
# awaiting-external wording would point them away from being the blocker.
test_housekeeping_captain_held_resurfaces_and_resets() {
  local dir state fakebin win pane key age
  dir=$(make_supercase captain-held-resurface)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w11h"; pane="$dir/pane.txt"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/held-w11h.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w11h" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  grep -F "awaiting the captain" "$state/.subsuper-escalations" >/dev/null 2>&1 || fail "a captain hold was silenced entirely instead of re-surfacing as a captain-owned recheck: $(cat "$state/.subsuper-escalations" 2>/dev/null || true)"
  grep -F "awaiting external" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "a captain hold was re-surfaced as an external wait, hiding that the captain is the blocker"
  grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null 2>&1 && fail "a captain hold was re-surfaced as a possible wedge"
  [ -e "$state/.subsuper-paused-$key" ] || fail "captain-held marker cleared instead of reset for the next window"
  age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
  [ "$age" -lt 60 ] || fail "captain-held marker was not reset to now on re-surface (age ${age}s)"
  pass "housekeeping re-surfaces a forgotten captain hold on the long cadence and resets its window"
}

# A crew that RESUMED - whose latest status line no longer declares the wait - drops
# its pause tracking without escalating. The dimension pinned here is that pane busy
# state does not GATE that clear: the status append alone ends the wait, on the
# reconcile path the loop head runs before the pause recheck ever reads a pane, so a
# crew that resumed into a genuinely busy pane cannot hold a stale window open. The
# fixture asserts its own busy verdict first, so it cannot silently decay into an
# idle-pane case (already covered by test_housekeeping_paused_unpaused_cleared) and
# keep claiming that dimension. The inverse - a busy pane that is STILL declaring the
# wait - is test_housekeeping_busy_declared_wait_matures_its_window.
test_housekeeping_paused_resumed_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase paused-resumed)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w12"; pane="$dir/pane.txt"
  printf 'paused: holding for the upstream tool release\nworking: upstream landed, resuming\n' \
    > "$state/held-w12.status"
  printf 'Working...\n' > "$pane"
  fm_write_meta "$state/held-w12.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" held-w12)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" held-w12 busy --gen "$gen" \
    --source pi-ext --event agent-start
  key=$(printf '%s' "held-w12" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" stale_window_is_busy "$win" "$state" held-w12 \
    || fail "the resumed-pause fixture does not actually read busy, so it pins nothing about busy state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] && fail "resumed (busy, no longer declaring) pause marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a resumed pause was escalated"
  pass "a busy pane cannot gate the pause clear once its crew's status no longer declares the wait"
}

# The inverse of test_housekeeping_paused_resumed_cleared, and the first half of
# issue #3149. A declared wait can legitimately hold a pane BUSY - a worker parked on
# a long foreground call it keeps live for as long as the wait lasts - so a busy
# verdict is not evidence that the crew resumed. Reading it as one dropped the marker
# un-escalated, and migrate_watcher_pause_markers recreated it with a fresh timestamp
# on the very next tick, so the window restarted forever and the wait never matured
# into its one recheck. Away mode makes that terminal: the watcher hands a busy
# declared wait to the daemon exactly once per declaration (bin/fm-watch.sh's
# busy_turn_bound_check), so this recheck is the only thing left that can re-surface
# the pane at all. Both declaration forms take the same 2b arm, so both are pinned.
test_housekeeping_busy_declared_wait_matures_its_window() {
  local case_name dir state fakebin task win pane key gen tick age escalations digest
  for case_name in paused captain-held; do
    dir=$(make_supercase "busy-declared-wait-$case_name")
    state="$dir/state"; fakebin="$dir/fakebin"
    task="held-w12b-$case_name"; win="sess:fm-$task"; pane="$dir/pane.txt"
    case "$case_name" in
      paused) printf 'paused: the audit engine is running to completion\n' > "$state/$task.status"
              digest="awaiting external" ;;
      captain-held) printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/$task.status"
              digest="awaiting the captain" ;;
    esac
    printf 'Working...\n' > "$pane"
    fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$task")
    "$ROOT/bin/fm-busy-event.sh" apply "$state" "$task" busy --gen "$gen" \
      --source pi-ext --event agent-start
    key=$(printf '%s' "$task" | tr ':/.' '___')
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" stale_window_is_busy "$win" "$state" "$task" \
      || fail "the $case_name fixture does not actually read busy, so it pins nothing about busy state"

    # Immature window: ticks inside PAUSE_RESURFACE_SECS neither escalate nor let the
    # marker the window ages against be recreated with a fresh timestamp.
    echo $(( $(date +%s) - 100 )) > "$state/.subsuper-paused-$key"
    for tick in 1 2 3; do
      PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
        FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
        housekeeping "$state"
      [ -e "$state/.subsuper-paused-$key" ] \
        || fail "$case_name busy declared wait lost its marker on tick $tick inside the window"
      age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
      [ "$age" -ge 100 ] \
        || fail "$case_name tick $tick restarted the maturing window (age fell to ${age}s)"
    done
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "$case_name busy declared wait escalated inside its PAUSE_RESURFACE_SECS window"

    # Matured window: exactly one recheck, named for the right human, never a wedge,
    # and the window reset so the next one repeats rather than firing once.
    echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
      housekeeping "$state"
    escalations=0
    [ -s "$state/.subsuper-escalations" ] \
      && escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
    [ "$escalations" = 1 ] \
      || fail "$case_name busy declared wait produced $escalations escalations past its window, expected exactly one"
    grep -F "$digest" "$state/.subsuper-escalations" >/dev/null \
      || fail "$case_name busy declared wait was not re-surfaced as a '$digest' recheck: $(cat "$state/.subsuper-escalations")"
    grep -F "possible wedge" "$state/.subsuper-escalations" >/dev/null \
      && fail "$case_name busy declared wait was mislabeled a possible wedge"
    [ -e "$state/.subsuper-paused-$key" ] \
      || fail "$case_name busy declared wait cleared its marker instead of resetting the window"
    age=$(( $(date +%s) - $(cat "$state/.subsuper-paused-$key" 2>/dev/null || echo 0) ))
    [ "$age" -lt 60 ] || fail "$case_name busy declared wait did not reset its window to now (age ${age}s)"

    # The next tick, still inside the fresh window, stays silent: one recheck per window.
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
      FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 FM_PAUSE_RESURFACE_SECS=3600 \
      housekeeping "$state"
    escalations=0
    [ -s "$state/.subsuper-escalations" ] \
      && escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
    [ "$escalations" = 1 ] \
      || fail "$case_name busy declared wait re-surfaced again inside its reset window ($escalations escalations)"
  done
  pass "housekeeping matures a busy pane's declared-wait window into exactly one recheck per window"
}

test_housekeeping_declared_time_controls_pause_recheck() {
  local dir state fakebin task win pane key now future distant past escalations
  dir=$(make_supercase pause-until-cadence)
  state="$dir/state"; fakebin="$dir/fakebin"
  task='held-until'; win="sess:fm-$task"; pane="$dir/pane.txt"
  printf 'idle prompt $\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  now=$(date +%s)
  if [ "$(uname)" = Darwin ]; then
    future=$(date -u -r "$((now + 120))" +%Y-%m-%dT%H:%M:%SZ)
    distant=$(date -u -r "$((now + 31536000))" +%Y-%m-%dT%H:%M:%SZ)
    past=$(date -u -r "$((now - 120))" +%Y-%m-%dT%H:%M:%SZ)
  else
    future=$(date -u -d "@$((now + 120))" +%Y-%m-%dT%H:%M:%SZ)
    distant=$(date -u -d "@$((now + 31536000))" +%Y-%m-%dT%H:%M:%SZ)
    past=$(date -u -d "@$((now - 120))" +%Y-%m-%dT%H:%M:%SZ)
  fi
  printf 'paused: waiting for release until %s\n' "$future" > "$state/$task.status"
  echo $((now - 60)) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a near-future declared time was rechecked before that time"

  printf 'paused: waiting for release until %s\n' "$distant" > "$state/$task.status"
  echo $((now - 300)) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" -eq 1 ] || fail "a wrong-year declared time silenced daemon housekeeping beyond the cadence"
  grep -F 'declared time is beyond the recheck cadence' "$state/.subsuper-escalations" >/dev/null \
    || fail "the bounded daemon recheck gave the wrong reason: $(cat "$state/.subsuper-escalations")"
  grep -F 'declared clearing time has passed' "$state/.subsuper-escalations" >/dev/null \
    && fail "the bounded daemon recheck falsely claimed the future declared time passed"

  printf 'paused: waiting for release until %s\n' "$past" > "$state/$task.status"
  date +%s > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" -eq 2 ] || fail "a reached declared time did not trigger an immediate recheck"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  escalations=$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')
  [ "$escalations" -eq 2 ] || fail "a reached declared time bypassed the reset pause cadence"
  pass "housekeeping bounds a distant declared time, defers to a near one, and rechecks a passed one at once"
}

# A pane still idle but whose status is no longer a pause (the crew changed state
# without becoming busy) drops the marker - the signal path owns the new state, so
# the pause recheck must not re-surface a stale pause reason.
test_housekeeping_paused_unpaused_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase paused-unpaused)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w13"; pane="$dir/pane.txt"
  printf 'paused: holding for the upstream release\nworking: resumed, upstream landed\n' > "$state/held-w13.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w13" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] && fail "no-longer-paused marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a crew that left its pause was re-surfaced as a pause"
  pass "housekeeping clears a paused marker once the crew is no longer declaring the pause"
}

# Once the captain answers, the hold is no longer a declared wait: the resolved line
# takes over the last-line read, so the pause cadence must stop claiming the task
# rather than keep re-surfacing a settled decision.
test_housekeeping_captain_held_resolved_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase captain-held-resolved)
  state="$dir/state"; fakebin="$dir/fakebin"
  win="sess:fm-held-w13h"; pane="$dir/pane.txt"
  printf 'captain-held [key=route]: tracked by task-decision-route\nresolved [key=route]: captain chose the direct path\n' > "$state/held-w13h.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w13h" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] && fail "an answered captain hold kept its pause marker"
  [ ! -s "$state/.subsuper-escalations" ] || fail "an answered captain hold was re-surfaced as a declared wait"
  pass "housekeeping clears the pause marker once a captain hold is answered"
}

test_housekeeping_stale_marker_transitions_to_pause() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-to-paused)
  state="$dir/state"; fakebin="$dir/fakebin"; win="sess:fm-held-w14"; pane="$dir/pane.txt"
  printf 'paused: awaiting the upstream tool release\n' > "$state/held-w14.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w14" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "existing stale marker did not move to paused state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "existing stale marker remained wedge-aged after pause"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a newly declared pause was escalated as a possible wedge"
  pass "housekeeping moves an existing stale marker to pause before wedge escalation"
}

# The quieting half for a captain hold. A finished task marked captain-held is idle by
# design, so an already-aged wedge marker converts to pause tracking on the next sweep
# instead of firing the possible-wedge escalation.
test_housekeeping_captain_held_stale_marker_transitions_to_pause() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-to-captain-held)
  state="$dir/state"; fakebin="$dir/fakebin"; win="sess:fm-held-w14h"; pane="$dir/pane.txt"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$state/held-w14h.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w14h" | tr ':/.' '___')
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-paused-$key" ] || fail "a captain hold did not move its stale marker to pause tracking"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "a captain hold remained wedge-aged"
  [ ! -s "$state/.subsuper-escalations" ] || fail "a captain hold was escalated as a possible wedge"
  pass "housekeeping moves a captain hold's existing stale marker to pause before wedge escalation"
}

test_housekeeping_pause_marker_transitions_to_clear() {
  local dir state fakebin win pane key
  dir=$(make_supercase paused-to-stale)
  state="$dir/state"; fakebin="$dir/fakebin"; win="sess:fm-held-w15"; pane="$dir/pane.txt"
  printf 'working: upstream landed, resuming\n' > "$state/held-w15.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "held-w15" | tr ':/.' '___')
  date +%s > "$state/.subsuper-paused-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_PAUSE_RESURFACE_SECS=999999 housekeeping "$state"
  [ ! -e "$state/.subsuper-paused-$key" ] || fail "pause marker remained after the crew resumed"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "resume retained normal stale tracking"
  [ ! -s "$state/.subsuper-escalations" ] || fail "resuming from pause escalated immediately"
  pass "housekeeping clears tracking when a crew leaves pause"
}

test_housekeeping_persistent_stale_escalates() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-persistent)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-pers-w5"
  pane="$dir/pane.txt"
  printf 'working\n' > "$state/pers-w5.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "pers-w5" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "stale marker not cleared after escalation"
  pass "persistent stale escalates after threshold and clears its marker"
}

test_housekeeping_resumed_stale_cleared() {
  local dir state fakebin win pane key
  dir=$(make_supercase stale-resumed)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-res-w6"
  pane="$dir/pane.txt"
  printf 'working\n' > "$state/res-w6.status"
  printf 'Working...\n' > "$pane"
  # A resumed crew proves it is working through its own semantic busy-state
  # record (bin/fm-busy-lib.sh), not through the pane's rendered footer.
  fm_write_meta "$state/res-w6.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" res-w6)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" res-w6 busy --gen "$gen" \
    --source pi-ext --event agent-start
  key=$(printf '%s' "res-w6" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -e "$state/.subsuper-stale-$key" ] && fail "resumed stale marker was not cleared"
  [ -s "$state/.subsuper-escalations" ] && fail "resumed stale was escalated"
  pass "resumed (busy) stale clears its marker without escalating"
}

test_housekeeping_herdr_persistent_stale_resolves_meta() {
  local dir state key
  dir=$(make_supercase stale-herdr-persistent)
  state="$dir/state"
  fm_write_meta "$state/herdr-w7.meta" "window=default:w1:p2" "backend=herdr"
  printf 'working\n' > "$state/herdr-w7.status"
  key=$(printf '%s' "herdr-w7" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = herdr ] || fail "expected herdr capture backend, got $1"
      [ "$2" = "default:w1:p2" ] || fail "expected herdr window target, got $2"
      printf 'idle prompt\n'
    }
    fm_backend_busy_state() {
      [ "$1" = herdr ] || fail "expected herdr busy backend, got $1"
      [ "$2" = "default:w1:p2" ] || fail "expected herdr busy target, got $2"
      printf 'idle'
    }
    fm_backend_capture herdr default:w1:p2 40 >/dev/null
    [ "$(fm_backend_busy_state herdr default:w1:p2)" = idle ] || fail "herdr busy stub did not report idle"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "herdr persistent stale housekeeping failed"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent herdr stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "herdr stale marker not cleared after escalation"
  pass "persistent herdr stale resolves the target from metadata and escalates"
}

# A herdr crew whose native agent.get reads idle (generation state) but whose
# own semantic busy-state record says busy is still working, so its stale
# marker clears without escalating. The record - not the pane's rendered
# footer - is what proves it.
test_housekeeping_herdr_idle_busy_record_clears_stale() {
  local dir state key gen
  dir=$(make_supercase stale-herdr-idle-busy-record)
  state="$dir/state"
  fm_write_meta "$state/herdr-footer.meta" "window=default:w1:p4" "backend=herdr" "harness=claude"
  printf 'working\n' > "$state/herdr-footer.status"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" herdr-footer)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" herdr-footer busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  key=$(printf '%s' "herdr-footer" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = herdr ] || fail "expected herdr capture backend, got $1"
      [ "$2" = "default:w1:p4" ] || fail "expected herdr window target, got $2"
      printf 'quiet\n'
    }
    fm_backend_busy_state() {
      [ "$1" = herdr ] || fail "expected herdr busy backend, got $1"
      [ "$2" = "default:w1:p4" ] || fail "expected herdr busy target, got $2"
      printf 'idle'
    }
    fm_backend_capture herdr default:w1:p4 40 >/dev/null
    [ "$(fm_backend_busy_state herdr default:w1:p4)" = idle ] || fail "herdr busy stub did not report idle"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "herdr idle busy-footer housekeeping failed"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "idle-native busy-record herdr stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "idle-native busy-record herdr stale was escalated"
  pass "herdr idle busy-footer stale clears through capture corroboration"
}

test_housekeeping_herdr_resumed_stale_cleared() {
  local dir state key
  dir=$(make_supercase stale-herdr-resumed)
  state="$dir/state"
  fm_write_meta "$state/herdr-busy.meta" "window=default:w1:p3" "backend=herdr"
  printf 'working\n' > "$state/herdr-busy.status"
  key=$(printf '%s' "herdr-busy" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = herdr ] || fail "expected herdr capture backend, got $1"
      [ "$2" = "default:w1:p3" ] || fail "expected herdr window target, got $2"
      printf 'unchanged pane\n'
    }
    fm_backend_busy_state() {
      [ "$1" = herdr ] || fail "expected herdr busy backend, got $1"
      [ "$2" = "default:w1:p3" ] || fail "expected herdr busy target, got $2"
      printf 'busy'
    }
    fm_backend_capture herdr default:w1:p3 40 >/dev/null
    [ "$(fm_backend_busy_state herdr default:w1:p3)" = busy ] || fail "herdr busy stub did not report busy"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "herdr resumed stale housekeeping failed"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "busy herdr stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "busy herdr stale was escalated"
  pass "resumed herdr stale clears through backend-aware busy state"
}

test_housekeeping_orca_persistent_stale_resolves_terminal() {
  local dir state key
  dir=$(make_supercase stale-orca-persistent)
  state="$dir/state"
  fm_write_meta "$state/orca-w8.meta" "window=fm-orca-w8" "terminal=term-orca-w8" "backend=orca"
  printf 'working\n' > "$state/orca-w8.status"
  key=$(printf '%s' "orca-w8" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  (
    fm_backend_capture() {
      [ "$1" = orca ] || fail "expected orca capture backend, got $1"
      [ "$2" = "term-orca-w8" ] || fail "expected Orca terminal target, got $2"
      printf 'idle prompt\n'
    }
    fm_backend_busy_state() {
      [ "$1" = orca ] || fail "expected orca busy backend, got $1"
      [ "$2" = "term-orca-w8" ] || fail "expected Orca busy target, got $2"
      printf 'idle'
    }
    fm_backend_capture orca term-orca-w8 40 >/dev/null
    [ "$(fm_backend_busy_state orca term-orca-w8)" = idle ] || fail "Orca busy stub did not report idle"
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  ) || fail "Orca persistent stale housekeeping failed"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent Orca stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "Orca stale marker not cleared after escalation"
  pass "persistent Orca stale resolves the terminal from metadata"
}

test_escalate_batches_into_one_digest() {
  local dir state fakebin sent capture n
  dir=$(make_supercase batch)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"  # a proven-empty bare claude composer: STRICT injection needs positive proof
  escalate_add "$state" "event A: done: PR 1"
  escalate_add "$state" "event B: done: PR 2"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
    || fail "escalate_flush failed"
  grep -F 'FIRSTMATE_OP: v1 away-supervisor: ' "$sent" >/dev/null \
    || fail "batch digest lacks the exact current away-supervisor kind"
  grep -F "event A" "$sent" >/dev/null || fail "batch digest missing event A"
  grep -F "event B" "$sent" >/dev/null || fail "batch digest missing event B"
  grep -F 'event A: done: PR 1 | event B: done: PR 2' "$sent" >/dev/null \
    || fail "batch digest did not join events with literal ' | '"
  [ -s "$state/.subsuper-escalations" ] && fail "escalation buffer not cleared after flush"
  [ -e "$state/.subsuper-escalations.since" ] && fail "first-append sidecar not cleared after flush"
  n=$(grep -c '\[ENTER\]' "$sent")
  [ "$n" -eq 1 ] || fail "expected one injected digest, got $n send-keys submits"
  pass "multiple escalations flush as a single batched digest"
}

test_escalate_batch_age_uses_first_append() {
  local dir state fakebin sent capture
  dir=$(make_supercase batch-age)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"  # a proven-empty bare claude composer: STRICT injection needs positive proof
  escalate_add "$state" "event A: done: PR 1"
  escalate_add "$state" "event B: done: PR 2"
  echo $(( $(date +%s) - 100 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=90 FM_HOUSEKEEPING_TICK=0 \
    housekeeping "$state"
  grep -F 'event A: done: PR 1 | event B: done: PR 2' "$sent" >/dev/null \
    || fail "backdated batch did not flush as a joined digest (max-delay measured from last append)"
  [ -s "$state/.subsuper-escalations" ] && fail "escalation buffer not cleared after backdated flush"
  [ -e "$state/.subsuper-escalations.since" ] && fail "first-append sidecar not cleared after flush"
  pass "batch flush measures max-delay from the first append, not the last"
}

test_heartbeat_scan_dedup() {
  local dir state
  dir=$(make_supercase scan-dedup)
  state="$dir/state"
  printf 'done: ready\n' > "$state/dup-t6.status"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "catch-all scan did not escalate a terminal"
  : > "$state/.subsuper-escalations"
  echo $(( $(date +%s) - 99999 )) > "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] && fail "catch-all scan re-escalated the same terminal (dedup failed)"
  pass "catch-all scan escalates a missed terminal once, not twice"
}

test_handle_wake_routes_self_and_escalate() {
  local dir state
  dir=$(make_supercase handle)
  state="$dir/state"
  printf 'working\n' > "$state/h-routine.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/h-routine.status" "$state"
  [ -s "$state/.subsuper-escalations" ] && fail "routine signal was escalated by handle_wake"
  printf 'done: PR 1\n' > "$state/h-done.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/h-done.status" "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "captain signal was not buffered by handle_wake"
  pass "handle_wake routes routine->self and captain->escalate"
}

# Decision-owned queued rows are marked needs-decision:<files> by the watcher.
# The away-mode daemon must classify that payload the same way it classifies an
# ordinary signal: escalate once as the decision, suppress an unchanged repeat
# (queued-row and catch-all alike), and re-escalate when the status log grows.
# https://github.com/kunchenguid/firstmate/issues/4096
test_needs_decision_queued_row_escalates_once_as_the_decision() {
  local dir state fakebin status_file payload out
  dir=$(make_supercase needs-decision-queued-row)
  state="$dir/state"
  fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  status_file="$state/decision-task.status"
  printf 'working: setup\nneeds-decision [key=release]: pick A or B\n' > "$status_file"
  payload="needs-decision: $status_file"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then printf '%s\n' ack >> "$dir/acked"; exit 0; fi
printf '1\t1\tsignal\tdecision-task.status\t%s\n' "$payload"
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "the first decision-owned queued row was not handled"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    *"unknown wake:"*) fail "a decision-owned wake was labelled unknown: $out" ;;
  esac
  case "$out" in
    *"needs-decision [key=release]: pick A or B"*) ;;
    *) fail "the first decision-owned wake was not presented as the decision: $out" ;;
  esac
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" = 1 ] \
    || fail "the first decision-owned wake did not escalate exactly once: $out"

  : > "$state/.subsuper-escalations"
  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "an unchanged decision-owned repeat was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "an unchanged open decision re-escalated: $(cat "$state/.subsuper-escalations")"

  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "the catch-all scan re-escalated an already-surfaced open decision: $(cat "$state/.subsuper-escalations")"

  printf 'needs-decision [key=release]: pick A, C, or D\n' >> "$status_file"
  : > "$state/.subsuper-escalations"
  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "a changed decision-owned wake was not handled"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    *"unknown wake:"*) fail "a changed decision-owned wake was labelled unknown: $out" ;;
  esac
  case "$out" in
    *"needs-decision [key=release]: pick A, C, or D"*) ;;
    *) fail "a later status change did not re-escalate the decision: $out" ;;
  esac

  : > "$state/.subsuper-escalations"
  printf 'working: still going\n' > "$state/ordinary-routine.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/ordinary-routine.status" "$state"
  [ -s "$state/.subsuper-escalations" ] \
    && fail "an ordinary routine signal was escalated: $(cat "$state/.subsuper-escalations")"
  printf 'done: PR https://example.test/pull/1\n' > "$state/ordinary-done.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/ordinary-done.status" "$state"
  out=$(cat "$state/.subsuper-escalations" 2>/dev/null || true)
  case "$out" in
    *"done: PR https://example.test/pull/1"*) ;;
    *) fail "an ordinary captain-relevant signal lost its escalate behaviour: $out" ;;
  esac
  case "$out" in
    *"unknown wake:"*) fail "an ordinary signal was labelled unknown: $out" ;;
  esac

  pass "a decision-owned queued row escalates once as the decision, then suppresses until the status changes"
}

# The watcher also marks a row decision-owned when its only new line is a
# captain-held transfer. fm-captain-hold.sh complete writes that line through the
# self-announced append and the hold stays durable in the backlog, so the daemon
# self-handles the row like any other captain-held line, now and on repeat.
test_captain_held_decision_owned_row_is_self_handled() {
  local dir state fakebin status_file
  dir=$(make_supercase captain-held-decision-owned-row)
  state="$dir/state"
  fakebin="$dir/daemon-bin"
  mkdir -p "$fakebin"
  status_file="$state/held-task.status"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$status_file"
  cat > "$fakebin/fm-wake-drain.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = --ack-through ]; then exit 0; fi
printf '1\t1\tsignal\theld-task.status\t%s\n' "needs-decision: $status_file"
printf 'WAKE_ACK_REQUIRED: retry --ack-through 1 --recovery-generation gen\n' >&2
EOF
  chmod +x "$fakebin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "the captain-held decision-owned row was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a captain-held decision-owned row escalated: $(cat "$state/.subsuper-escalations")"

  FM_DAEMON_DIR="$fakebin" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999 \
    handle_durable_wakes fallback "$state" \
    || fail "an unchanged captain-held decision-owned repeat was not handled"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "an unchanged captain-held decision-owned repeat escalated: $(cat "$state/.subsuper-escalations")"

  pass "a captain-held decision-owned row is self-handled without escalation, now and on repeat"
}

test_inject_skip_forces_self() {
  local dir state
  dir=$(make_supercase skip)
  state="$dir/state"
  printf 'done: PR 1\n' > "$state/s1.status"
  FM_STATE_OVERRIDE="$state" FM_INJECT_SKIP="signal" handle_wake "signal: $state/s1.status" "$state"
  [ -s "$state/.subsuper-escalations" ] && fail "INJECT_SKIP=signal did not force self-handle"
  pass "INJECT_SKIP forces self-handle, bypassing captain-relevant classification"
}

test_is_wake_reason_distinguishes_status_stdout() {
  # Real wake reasons are recognized; watcher status lines (singleton collision)
  # are not, so the main loop can idle them without flooding escalations.
  is_wake_reason "signal: /x/y.status" || fail "signal: not recognized as wake"
  is_wake_reason "stale: s:fm-x" || fail "stale: not recognized as wake"
  is_wake_reason "check: /s/c.sh: merged" || fail "check: not recognized as wake"
  is_wake_reason "heartbeat" || fail "heartbeat not recognized as wake"
  is_wake_reason "watcher: already running" && fail "singleton status line misclassified as wake"
  is_wake_reason "watcher: already running pid 123" && fail "singleton status (pid) misclassified as wake"
  pass "is_wake_reason distinguishes watcher wake reasons from singleton-status stdout"
}

test_terminal_stale_escalate_leaves_no_marker() {
  local dir state win key
  dir=$(make_supercase stale-terminal-nomarker)
  state="$dir/state"
  win="sess:fm-fin-n7"
  printf 'done: PR https://x/y/pull/7\n' > "$state/fin-n7.status"
  key=$(printf '%s' "fin-n7" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "terminal stale was not escalated"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "terminal stale left a persistence marker (housekeeping would re-escalate)"
  : > "$state/.subsuper-escalations"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "housekeeping re-escalated a terminal stale as a wedge"
  pass "terminal-stale escalate removes its marker so housekeeping does not re-escalate"
}

test_signal_escalate_marks_seen_no_catchall_refire() {
  local dir state key
  dir=$(make_supercase signal-seen)
  state="$dir/state"
  printf 'done: PR https://x/y/pull/8\n' > "$state/sig-t8.status"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $state/sig-t8.status" "$state"
  [ -s "$state/.subsuper-escalations" ] || fail "captain signal was not escalated"
  key=$(printf '%s' "sig-t8" | tr ':/.' '___')
  [ "$(status_seen_offset "$state" sig-t8)" = "$(log_size "$state/sig-t8.status")" ] \
    || fail "captain signal escalate did not record the escalated-through offset"
  : > "$state/.subsuper-escalations"
  rm -f "$state/.subsuper-last-scan"
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "catch-all scan re-fired an already-escalated signal"
  pass "captain signal escalate marks seen so the catch-all scan does not re-fire"
}

test_collapse_newlines_pure() {
  local out
  out=$(_collapse_newlines $'line one\nline two\nline three')
  [ "$out" = "line one - line two - line three" ] || fail "collapse failed: '$out'"
  out=$(_collapse_newlines "no newlines here")
  [ "$out" = "no newlines here" ] || fail "collapse changed no-newline text"
  out=$(_collapse_newlines $'a\nb')
  [ "$out" = "a - b" ] || fail "collapse two lines failed: '$out'"
  pass "_collapse_newlines replaces newlines with literal separator"
}

test_afk_absent_daemon_does_not_inject() {
  local dir state fakebin sent capture
  dir=$(make_supercase afk-off)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf '\342\235\257 \n' > "$capture"  # a proven-empty bare claude composer: STRICT injection needs positive proof
  escalate_add "$state" "done: PR 1"
  # afk flag deliberately NOT set
  if PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state"; then
    fail "escalate_flush succeeded while afk inactive"
  fi
  [ -s "$sent" ] && fail "daemon injected while afk inactive"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer not preserved when afk inactive"
  pass "afk flag absent: daemon does not inject, buffer preserved"
}

test_busy_guard_defers_when_supervisor_busy() {
  local dir state fakebin sent capture LOG
  dir=$(make_supercase busy-guard)
  state="$dir/state"
  fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"
  LOG="$dir/daemon.log"
  printf '┃ \nesc interrupt\n' > "$capture"
  [ "$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" \
    fm_backend_composer_state tmux "${FM_SUPERVISOR_TARGET:-$FM_SUPERVISOR_TARGET_DEFAULT}" '' explicit)" = empty ] \
    || fail "busy fixture needs a positively empty composer"
  escalate_add "$state" "done: PR 1"
  afk_enter "$state"
  if PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state"; then
    fail "escalate_flush should defer when supervisor pane busy"
  fi
  [ -s "$sent" ] && fail "daemon injected into a busy pane"
  assert_contains "$(cat "$LOG")" 'supervisor pane busy' 'the busy guard did not defer the injection'
  [ -s "$state/.subsuper-escalations" ] || fail "buffer not preserved when deferred"
  pass "busy-guard defers injection when supervisor pane is busy"
}

test_marker_detection() {
  local marker_hex
  marker_hex=$(printf '%s' "$FM_INJECT_MARK" | od -An -tx1 | tr -d ' \n')
  [ "$marker_hex" = e281a3 ] \
    || fail "FM_INJECT_MARK must use terminal-safe U+2063 bytes, got $marker_hex"
  [ "$FM_OPERATIONAL_PREFIX" = "${FM_INJECT_MARK}FIRSTMATE_OP: " ] \
    || fail "away-mode operational prefix drifted from the shared captain-boundary marker"
  # message_is_injection: marker present -> injection; absent -> real message
  message_is_injection "${FM_OPERATIONAL_PREFIX}Supervisor escalate: done" \
    || fail "operationally-prefixed message not detected as injection"
  message_is_injection "${FM_INJECT_MARK}Supervisor escalate: done" \
    || fail "legacy marker-prefixed message not detected as injection"
  message_is_injection "how's it going?" \
    && fail "plain message misdetected as injection"
  message_is_injection "" && fail "empty message misdetected as injection"
  # should_exit_afk: the full afk-exit contract
  local dir state
  dir=$(make_supercase marker-detect)
  state="$dir/state"
  afk_enter "$state"
  should_exit_afk "$state" "${FM_INJECT_MARK}escalate" \
    && fail "marker message should not exit afk (internal escalation)"
  should_exit_afk "$state" "status update please" \
    || fail "plain message should exit afk (captain is back)"
  pass "marker detection: marker -> stay afk, no marker -> exit afk"
}

test_afk_turn_exemption() {
  local dir state
  dir=$(make_supercase afk-exempt)
  state="$dir/state"
  afk_enter "$state"
  # /afk while already away must NOT self-cancel (re-entering/extending)
  should_exit_afk "$state" "/afk" \
    && fail "bare /afk should not exit afk"
  should_exit_afk "$state" "/afk back in an hour" \
    && fail "/afk with args should not exit afk"
  # a non-/afk skill invocation DOES exit (the captain is actively working)
  should_exit_afk "$state" "/no-mistakes" \
    || fail "non-afk skill should exit afk"
  pass "/afk invocation is exempt from afk exit (no self-cancel)"
}

test_should_exit_afk_when_afk_inactive() {
  local dir state
  dir=$(make_supercase no-afk)
  state="$dir/state"
  # afk flag absent: should never signal exit (nothing to exit)
  should_exit_afk "$state" "hello" \
    && fail "should_exit_afk true when afk inactive"
  should_exit_afk "$state" "${FM_INJECT_MARK}test" \
    && fail "should_exit_afk true when afk inactive (marker)"
  pass "should_exit_afk returns false when afk is not active"
}

test_strip_injection_marker() {
  local encoded stripped
  fm_operational_input_encode away-supervisor "Supervisor escalate: done" encoded \
    || fail "could not encode current away fixture"
  stripped=$(strip_injection_marker "$encoded")
  [ "$stripped" = "Supervisor escalate: done" ] \
    || fail "current typed operational envelope not stripped: '$stripped'"
  stripped=$(strip_injection_marker "${FM_OPERATIONAL_PREFIX}Supervisor escalate: done")
  [ "$stripped" = "Supervisor escalate: done" ] \
    || fail "landed untyped operational prefix not stripped: '$stripped'"
  stripped=$(strip_injection_marker "${FM_INJECT_MARK}Supervisor escalate: done")
  [ "$stripped" = "Supervisor escalate: done" ] \
    || fail "legacy marker not stripped: '$stripped'"
  # No marker → unchanged.
  stripped=$(strip_injection_marker "no marker here")
  [ "$stripped" = "no marker here" ] \
    || fail "non-marker text changed: '$stripped'"
  # Empty → empty.
  stripped=$(strip_injection_marker "")
  [ "$stripped" = "" ] || fail "empty text changed: '$stripped'"
  # Only marker → empty.
  stripped=$(strip_injection_marker "$FM_INJECT_MARK")
  [ "$stripped" = "" ] || fail "bare marker not stripped: '$stripped'"
  pass "strip_injection_marker removes the sentinel marker cleanly"
}

test_pane_input_pending_detects_partial_input() {
  local dir state fakebin capture
  dir=$(make_supercase pending-input)
  state="$dir/state"
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  # Line 3 (cursor_y=2) has human's partial text (no Enter) → pending.
  printf 'line one\nline two\nhuman draft text\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
    pane_input_pending "fakepane" \
    || fail "pane_input_pending should detect non-empty composer (human text)"
  pass "pane_input_pending detects partial input on the cursor line"
}

test_pane_input_pending_blank_defers_strict() {
  # THE STRICT BLANK-ROW RULE (captain decision blank-row-injection-posture,
  # 2026-08-09): a blank cursor row with no positive container proof is
  # `unknown` and the injector DEFERS. The permissive rule this replaced read
  # the same row as `empty` and injected - into whatever the blank row really
  # was (a modal dialog, a dead shell between stale transcript rules, a
  # mid-redraw pane). This assertion IS the posture divergence: if it ever
  # reads not-pending again, the permissive rule has silently returned.
  local dir state fakebin capture
  dir=$(make_supercase pending-blank)
  state="$dir/state"
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  printf 'some output\nmore output\n\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
    pane_input_pending "fakepane" \
    || fail "a blank unidentified cursor row must defer under the strict rule, not read empty"
  pass "pane_input_pending: a blank unidentified cursor row defers (strict container-proof rule)"
}

test_pane_input_pending_requires_proven_empty_prompt() {
  local dir state fakebin capture prompt
  dir=$(make_supercase pending-prompt)
  state="$dir/state"
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  for prompt in '$' '>'; do
    printf 'output\noutput\n%s \n' "$prompt" > "$capture"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
      pane_input_pending "fakepane" \
      || fail "bare shell prompt '$prompt' should defer as unknown"
  done
  for prompt in '❯' '›'; do
    printf 'output\noutput\n%s \n' "$prompt" > "$capture"
    if PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
      pane_input_pending "fakepane"; then
      fail "proven empty agent prompt '$prompt' should not defer"
    fi
  done
  pass "pane_input_pending: only proven empty agent prompts pass"
}

# The safety fix at the tmux classifier (task fm-composer-shellglyph-safety): a
# bare, unbordered shell prompt is a dead shell (the agent exited to its login
# shell), NOT an empty agent composer. It must read `unknown` (unsafe target),
# never `empty`. Before this fix a dead-shell pane read `empty` and the away-mode
# injector could type (and a shell could execute) an escalation there.
test_tmux_composer_state_bare_shell_is_unknown() {
  local dir fakebin capture g out
  dir=$(make_supercase composer-bare-shell)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  for g in '$' '%' '#' '>'; do
    printf 'output\noutput\n%s \n' "$g" > "$capture"
    out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=2 \
      fm_tmux_composer_state "fakepane")
    [ "$out" = unknown ] \
      || fail "bare shell prompt '$g' must classify unknown (dead shell, unsafe), got '$out'"
  done
  pass "fm_tmux_composer_state: a bare shell prompt (\$/%/#/>) reads unknown, never empty (dead-shell injection safety)"
}

# The other side of the fix: a bordered composer box (the harness draws its own
# prompt glyph inside it) and a bare AGENT prompt glyph (claude ❯, codex ›) are
# genuine empty agent composers and must still read `empty`.
test_tmux_composer_state_bordered_and_agent_rows_are_empty() {
  local dir fakebin capture out
  dir=$(make_supercase composer-empty-agent)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  printf '╭────────────────────────╮\n│ >                      │\n╰────────────────────────╯\n' > "$capture"
  out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
    fm_tmux_composer_state "fakepane")
  [ "$out" = empty ] || fail "a bordered '│ > │' composer should read empty, got '$out'"
  printf '%s\n' "❯ " > "$capture"
  out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
    fm_tmux_composer_state "fakepane")
  [ "$out" = empty ] || fail "a bare claude '❯' composer should read empty, got '$out'"
  printf '%s\n' "› " > "$capture"
  out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
    fm_tmux_composer_state "fakepane")
  [ "$out" = empty ] || fail "a bare codex '›' composer should read empty, got '$out'"
  pass "fm_tmux_composer_state: a bordered composer box and bare agent glyphs (❯/›) still read empty"
}

test_tmux_composer_state_requires_matching_box_borders() {
  local dir fakebin capture line out
  dir=$(make_supercase composer-decorated-shell)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  for line in '| $ ' '$ |' '│ % ' '# ┃'; do
    printf '%s\n' "$line" > "$capture"
    out=$(PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
      fm_tmux_composer_state "fakepane")
    [ "$out" != empty ] \
      || fail "a decorated shell prompt '$line' must not read as an empty composer"
  done
  pass "fm_tmux_composer_state: only matching edge borders form a composer box"
}

test_pane_input_pending_preserves_bright_placeholder_like_draft() {
  local dir fakebin capture
  dir=$(make_supercase pending-custom-idle)
  fakebin="$dir/fakebin"
  capture="$dir/pane.txt"
  printf '╭────────────────╮\n│ custom idle>   │\n╰────────────────╯\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
    FM_COMPOSER_IDLE_RE='^custom idle>$' pane_input_pending "fakepane" \
    || fail "bright placeholder-like input must remain pending in a styled capture"
  pass "pane_input_pending preserves bright placeholder-like drafts in styled captures"
}

test_classify_signal_dedup_against_scan() {
  # If the catch-all scan already escalated a status (seen marker matches),
  # classify_signal must self-handle to avoid a duplicate in the digest.
  local dir state key out
  dir=$(make_supercase signal-dedup)
  state="$dir/state"
  printf 'done: PR https://x/y/pull/9\n' > "$state/dup-s9.status"
  # Simulate the catch-all scan having already escalated this status.
  key=$(printf '%s' "dup-s9" | tr ':/.' '___')
  seen_through "$state" "dup-s9"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/dup-s9.status" "$state")
  case "$out" in self\|*) ;; *) fail "signal not deduped against scan: $out" ;; esac
  # Without the seen marker, it should escalate.
  rm -f "$state/.subsuper-seen-status-$key"
  out=$(FM_STATE_OVERRIDE="$state" classify_signal "$state/dup-s9.status" "$state")
  case "$out" in escalate\|*) ;; *) fail "signal should escalate when not seen: $out" ;; esac
  pass "classify_signal dedupes against the catch-all scan seen marker"
}

test_stale_wake_dedup_against_signal() {
  # If the signal path already escalated a status (seen marker matches),
  # classify_stale must self-handle to avoid a duplicate in the digest.
  local dir state key
  dir=$(make_supercase stale-dedup)
  state="$dir/state"
  printf 'done: PR https://x/y/pull/10\n' > "$state/dup-s10.status"
  key=$(printf '%s' "dup-s10" | tr ':/.' '___')
  seen_through "$state" "dup-s10"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-dup-s10" "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "stale duplicated a status already escalated by signal"
  # Without the seen marker, it should escalate.
  rm -f "$state/.subsuper-seen-status-$key"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-dup-s10" "$state"
  assert_contains "$(cat "$state/.subsuper-escalations")" "done: PR https://x/y/pull/10" "stale did not escalate the unseen status"
  pass "the stale wake dedupes against the signal path seen marker"
}

# AFK incident regression: a nonterminal working: line that was already surfaced
# (seen marker matches, including free-text "merged") must keep possible-wedge
# aging. handle_wake must record the stale marker; housekeeping re-escalates
# once at the configured bound.
test_afk_nonterminal_working_merged_keeps_wedge_aging() {
  local dir state key win pane incident fakebin
  dir=$(make_supercase afk-working-merged-wedge)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-wishlist-w1"
  pane="$dir/pane.txt"
  incident='working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved'
  printf '%s\n' "$incident" > "$state/wishlist-w1.status"
  printf 'idle prompt $\n' > "$pane"
  key=$(printf '%s' "wishlist-w1" | tr ':/.' '___')
  # Simulate an earlier false-positive escalate that wrote the seen marker.
  seen_through "$state" "wishlist-w1"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: $win" "$state"
  [ -e "$state/.subsuper-stale-$key" ] \
    || fail "wedge stale marker was not recorded for already-seen nonterminal working:"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "nonterminal working: stale incorrectly escalated immediately"
  # Age the marker past the escalate bound (marker stores first-seen epoch).
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "housekeeping did not re-escalate aged nonterminal working: wedge"
  grep -q 'possible wedge' "$state/.subsuper-escalations" \
    || fail "housekeeping escalate was not a possible-wedge: $(cat "$state/.subsuper-escalations")"
  pass "AFK nonterminal working:+merged keeps wedge aging and re-escalates at bound"
}

test_afk_genuine_done_still_terminal_stale() {
  local dir state out
  dir=$(make_supercase afk-genuine-done-stale)
  state="$dir/state"
  printf 'done: PR https://example.com/pull/76 checks green; stage 1 of 4 ready for firstmate merge\n' \
    > "$state/stage1-w2.status"
  FM_STATE_OVERRIDE="$state" handle_wake "stale: sess:fm-stage1-w2" "$state"
  assert_contains "$(cat "$state/.subsuper-escalations")" "done: PR https://example.com/pull/76" "genuine done: stale did not escalate"
  out=$(classify_check "check: /s/t.check.sh: merged")
  case "$out" in escalate\|*) ;; *) fail "validated merge-check did not escalate: $out" ;; esac
  pass "genuine done: and merge-check events still escalate"
}

test_pane_input_pending_bordered_idle_not_pending() {
  # THE regression: an idle claude composer is a bordered box ("│ > … │"). The
  # old idle regex only matched a BARE prompt, so every idle claude pane read as
  # pending and the away-mode daemon deferred 100% of escalations for 9.5h.
  local dir state fakebin capture line
  dir=$(make_supercase pending-bordered-idle)
  state="$dir/state"; fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  for line in '>' '❯' ''; do
    case "$line" in
      '>') printf '╭────────────╮\n│ >          │\n╰────────────╯\n' > "$capture" ;;
      '❯') printf '╭────────────╮\n│ ❯          │\n╰────────────╯\n' > "$capture" ;;
      '') printf '╭────────────╮\n│            │\n╰────────────╯\n' > "$capture" ;;
    esac
    if PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
      pane_input_pending "fakepane"; then
      fail "bordered idle composer falsely detected as pending: <$line>"
    fi
  done
  pass "pane_input_pending: an idle bordered composer is NOT pending (afk-invx-i5)"
}

test_pane_input_pending_bordered_with_text_is_pending() {
  # Guard against over-broadening: real unsubmitted text inside the box must
  # still read as pending so the daemon defers (and the captain-return race is
  # still protected).
  local dir state fakebin capture
  dir=$(make_supercase pending-bordered-text)
  state="$dir/state"; fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  printf '╭────────────────────────────────────────────────╮\n│ > fix findings 1 and 3, skip 2                 │\n╰────────────────────────────────────────────────╯\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=1 \
    pane_input_pending "fakepane" \
    || fail "real text inside a bordered composer was not detected as pending"
  pass "pane_input_pending: text inside a bordered composer is still pending"
}

test_submit_ack_confirms_on_bordered_empty_composer() {
  # RC2: the submit acknowledgement must recognize a bordered-EMPTY composer as
  # "submitted." The old ACK reused the broken check, so on claude it could never
  # confirm and always reported a false "Enter swallowed."
  local dir fakebin sent verdict
  dir=$(make_bordered_case ack-bordered)
  fakebin="$dir/fakebin"; sent="$dir/sent.log"; : > "$sent"
  verdict=$(PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    fm_tmux_submit_core "win" "the digest" 3 0.05 0.05)
  [ "$verdict" = empty ] || fail "submit-ACK did not confirm on a bordered-empty composer: $verdict"
  [ "$(grep -cv '\[ENTER\]' "$sent")" -eq 1 ] || fail "digest typed more than once (retype)"
  [ "$(grep -c '\[ENTER\]' "$sent")" -eq 1 ] || fail "expected exactly one submitted Enter"
  pass "submit-ACK confirms a submit when the composer returns to a bordered-empty box"
}

test_submit_ack_reports_pending_on_persistent_swallow() {
  # A genuinely swallowed Enter (text stays in the box across all retries) is
  # reported as "pending" — the daemon keeps the buffer, fm-send exits non-zero —
  # and the digest is typed ONCE (Enter-only retries, never a retype).
  local dir fakebin sent verdict
  dir=$(make_bordered_case ack-swallow)
  fakebin="$dir/fakebin"; sent="$dir/sent.log"; : > "$sent"
  touch "$dir/.swallow"
  verdict=$(PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 \
    fm_tmux_submit_core "win" "the digest" 3 0.05 0.05)
  [ "$verdict" = pending ] || fail "persistent swallow not reported as pending: $verdict"
  [ "$(grep -cv '\[ENTER\]' "$sent")" -eq 1 ] || fail "digest retyped on swallow (expected type-once)"
  pass "submit-ACK reports pending on a persistently swallowed Enter (type-once)"
}

test_max_defer_empty_swallow_types_once_and_alarms() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-stuck)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  touch "$dir/.swallow"
  escalate_add "$state" "needs-decision: pick A"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_INJECT_CONFIRM_SLEEP=0.05 \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 housekeeping "$state"
  [ "$(grep -c 'Supervisor escalate' "$sent" 2>/dev/null || true)" -eq 1 ] \
    || fail "max-defer typed the digest more than once"
  [ -s "$state/.subsuper-inject-wedged" ] \
    || fail "stuck max-defer inject did not raise a wedge alarm marker"
  [ -s "$state/.subsuper-escalations" ] \
    || fail "buffer lost after a failed max-defer inject (must be preserved)"
  pass "max-defer on an empty stuck pane types once, alarms, and preserves the buffer"
}

test_stalled_tmux_read_preserves_submit_outcome() (
  local dir state mode verdict rc=0
  FM_COMPOSER_CLAUDE_READ_MS=600
  for mode in composer-timeout composer-unknown; do
    dir=$(make_bordered_case "$mode")
    if [ "$mode" = composer-timeout ]; then touch "$dir/.swallow"; fi
    verdict=$(PATH="$dir/fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" \
      FM_FAKE_SENT="$dir/sent" FM_FAKE_ENTER_TRACE="$dir/enters" \
      FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_TMUX_READ="$mode" \
      fm_backend_send_text_submit tmux win '/compact' 1 0 0)
    cmp -s "$dir/enters" <(printf '\r') || fail "$mode did not send exactly one Enter"
    if [ "$mode" = composer-timeout ]; then
      assert_present "$dir/composer.stalled" 'the post-Enter composer read did not stall'
      assert_contains "$(cat "$dir/composer")" '/compact' 'the timeout fixture did not retain the swallowed draft'
      [ "$verdict" = unconfirmed:timeout ] || fail "a stalled read confirmed delivery ($verdict)"
    else
      cmp -s "$dir/sent" <(printf '/compact\n[ENTER]\n') || fail 'the completed-read fixture did not accept the draft'
      assert_not_contains "$(cat "$dir/composer")" '/compact' 'the accepted draft stayed in the composer'
      [ "$verdict" = empty ] || fail "a completed unknown read lost the busy fallback ($verdict)"
    fi
  done
  pass 'tmux composer timeouts remain unconfirmed even when a busy footer appears'

  dir=$(make_bordered_case busy-timeout)
  state="$dir/state"
  afk_enter "$state"
  escalate_add "$state" 'done: waiting for a busy check'
  export FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" FM_FAKE_ENTER_TRACE="$dir/enters"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_READ=busy-timeout escalate_flush "$state" || rc=$?
  expect_code 1 "$rc" 'an away busy-check timeout must defer delivery'
  assert_present "$dir/composer.stalled" 'the away busy-check fixture did not stall'
  assert_absent "$dir/keys" 'the away daemon typed after an inconclusive busy check'
  assert_absent "$dir/enters" 'the away daemon sent Enter after an inconclusive busy check'
  cmp -s "$state/.subsuper-escalations" <(printf 'done: waiting for a busy check\n') || fail 'the timed-out flush lost the batch'
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the batch did not submit after the check recovered'
  pass 'a stalled tmux busy check defers away input until the next healthy check'
)

test_stalled_tmux_submit_busy_read_ends_the_attempt() (
  local dir phase verdict retries
  FM_COMPOSER_CLAUDE_READ_MS=600
  for phase in baseline poll queued; do
    dir=$(make_bordered_case "submit-busy-$phase")
    retries=1
    [ "$phase" != poll ] || retries=2
    if [ "$phase" = queued ]; then touch "$dir/.swallow"; fi
    verdict=$(PATH="$dir/fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/sent" \
      FM_FAKE_ENTER_TRACE="$dir/enters" FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_TMUX_READ="submit-busy-$phase-timeout" \
      fm_backend_send_text_submit tmux win '/compact' "$retries" 0 0)
    assert_present "$dir/composer.stalled" "the $phase busy read never stalled"
    if [ "$phase" = baseline ]; then
      [ "$verdict" = enter-withheld ] || fail "a stalled baseline did not withhold Enter ($verdict)"
      assert_absent "$dir/sent" 'the stalled baseline allowed typing'
      assert_absent "$dir/enters" 'the stalled baseline allowed Enter'
    else
      [ "$verdict" = unconfirmed:timeout ] || fail "a stalled $phase read did not stop verification ($verdict)"
      cmp -s "$dir/enters" <(printf '\r') || fail "a stalled $phase read allowed extra Enters"
    fi
  done
  pass 'tmux submit stops at a timed-out baseline, transition poll, or queued-Enter read'
)

test_confirmed_retry_preserves_exact_overlapping_rows() (
  local dir state rc=0
  dir=$(make_bordered_case retry-while-new-rows-arrive)
  state="$dir/state"
  export FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" FM_FAKE_ENTER_TRACE="$dir/enters"
  export FM_INJECT_CONFIRM_RETRIES=1 FM_INJECT_CONFIRM_SLEEP=0
  afk_enter "$state"
  escalate_add "$state" 'done: earlier wake' 60
  touch "$dir/.swallow"
  PATH="$dir/fakebin:$PATH" FM_FAKE_SWALLOW="$dir/.swallow" escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'the original submission must remain unconfirmed'
  escalate_add "$state" 'done: later wake' 61
  escalate_add "$state" 'done: latest wake' 62
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the earlier batch did not submit on retry'
  cmp -s "$state/.subsuper-escalations" <(printf '@wake:61\tdone: later wake\n@wake:62\tdone: latest wake\n') \
    || fail 'confirmed re-delivery did not preserve exactly the wakes added after the original submission'
  assert_contains "$(sed -n '2p' "$dir/keys")" 'may repeat:' 'the original batch was retried without the warning'
  assert_not_contains "$(sed -n '2p' "$dir/keys")" 'later wake' 'the new wake was included in the old retry'
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the newer items did not submit'
  [ ! -s "$state/.subsuper-escalations" ] || fail 'the confirmed newer items stayed buffered'
  pass 'a confirmed tmux retry leaves exactly the overlapping arrivals buffered'
)

test_away_tmux_draft_cannot_confirm_delivery() (
  local dir state rc=0 event=$'done: release\xc2\xa0ready (esc interrupt)'
  dir=$(make_bordered_case fake-busy-draft)
  state="$dir/state"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  touch "$dir/.swallow"
  escalate_add "$state" "$event"
  afk_enter "$state"
  PATH="$dir/fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" \
    FM_FAKE_ENTER_TRACE="$dir/enters" FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 \
    FM_INJECT_CONFIRM_RETRIES=1 FM_INJECT_CONFIRM_SLEEP=0 escalate_flush "$state" || rc=$?
  cmp -s "$dir/enters" <(printf '\r') || fail 'the away digest did not receive one Enter'
  assert_contains "$(cat "$dir/composer")" 'done: release ready (esc interrupt)' 'the typed digest did not normalize its space'
  expect_code 2 "$rc" 'a busy hint in the swallowed draft cannot confirm delivery'
  assert_contains "$(cat "$state/.subsuper-escalations")" "$event" 'the raw event was changed or retired'
  pass 'a swallowed tmux digest cannot acknowledge itself with a busy hint'
)

test_away_tmux_cleared_draft_stays_unconfirmed() (
  local phase dir state rc
  for phase in immediate after-readback; do
    dir=$(make_bordered_case "cleared-draft-$phase")
    state="$dir/state"
    touch "$dir/.swallow"
    escalate_add "$state" 'done: operator cleared an unsent draft'
    afk_enter "$state"
    rc=0
    PATH="$dir/fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" \
      FM_FAKE_ENTER_TRACE="$dir/enters" FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_CLEAR_SWALLOWED_DRAFT="$phase" \
      FM_INJECT_CONFIRM_RETRIES=2 FM_INJECT_CONFIRM_SLEEP=0 escalate_flush "$state" || rc=$?
    expect_code 2 "$rc" "a draft cleared $phase did not start a turn"
    cmp -s "$dir/enters" <(printf '\r') || fail 'a cleared draft should not get another Enter'
    assert_not_contains "$(cat "$dir/keys")" '[ENTER]' 'the fixture accepted an Enter'
    cmp -s "$state/.subsuper-escalations" <(printf 'done: operator cleared an unsent draft\n') \
      || fail 'clearing the draft lost the buffered event'
    assert_present "$state/.subsuper-escalations.unconfirmed" 'a cleared draft should still allow marked re-delivery'
  done
  pass 'clearing a swallowed draft before or between readbacks keeps the batch buffered'
)

test_away_tmux_submits_ascii_digest_to_boxed_composer() (
  local dir state
  dir=$(make_bordered_case ascii-boxed-digest)
  state="$dir/state"
  FM_TEST_DAEMON_HARNESS=grok
  escalate_add "$state" $'done: r\xc3\xa9sum\xc3\xa9 ready'
  afk_enter "$state"
  PATH="$dir/fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" \
    FM_FAKE_AWAY_BUSY_FOOTER='Ctrl+c:cancel' FM_INJECT_CONFIRM_SLEEP=0 \
    escalate_flush "$state" || fail 'the boxed Grok composer did not submit the accented event'
  assert_contains "$(cat "$dir/keys")" 'done: r?sum? ready' 'the digest should render one ASCII replacement per accented character'
  grep -qxF '[ENTER]' "$dir/keys" || fail 'the stand-in did not accept the digest'
  [ ! -s "$state/.subsuper-escalations" ] || fail 'the confirmed digest stayed buffered'
  pass 'the boxed Grok composer submits an ASCII rendering of the accented digest'
)

test_away_tmux_waits_for_busy_footer_after_enter() (
  local frame dir state
  for frame in cleared redraw; do
    dir=$(make_bordered_case "delayed-away-footer-$frame")
    state="$dir/state"
    escalate_add "$state" "done: delayed busy footer after $frame"
    afk_enter "$state"
    PATH="$dir/fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" \
      FM_FAKE_ENTER_TRACE="$dir/enters" FM_FAKE_AWAY_FIRST_FRAME="$frame" \
      FM_INJECT_CONFIRM_RETRIES=2 FM_INJECT_CONFIRM_SLEEP=0 escalate_flush "$state" \
      || fail "the later busy footer after $frame did not confirm delivery"
    assert_present "$dir/composer.first-away-frame" "the $frame frame did not precede the busy footer"
    cmp -s "$dir/enters" <(printf '\r') || fail "the $frame frame caused another Enter"
    [ ! -s "$state/.subsuper-escalations" ] || fail 'the confirmed digest stayed buffered'
  done
  pass 'tmux confirms the delayed turn without a second Enter'
)

test_away_tmux_no_write_preserves_retry() (
  local dir state event='done: retry survives a refused identity read' rc=0
  dir=$(make_bordered_case retry-identity-refusal)
  state="$dir/state"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  export FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$dir/keys" FM_FAKE_ENTER_TRACE="$dir/enters"
  export FM_INJECT_CONFIRM_RETRIES=1 FM_INJECT_CONFIRM_SLEEP=0
  escalate_add "$state" "$event"
  afk_enter "$state"
  touch "$dir/.swallow"
  PATH="$dir/fakebin:$PATH" FM_FAKE_SWALLOW="$dir/.swallow" escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'the swallowed Enter should remain unconfirmed'
  cp "$state/.subsuper-escalations.unconfirmed" "$dir/original-marker" || fail 'could not save the retry record'

  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  if PATH="$dir/fakebin:$PATH" FM_FAKE_SUBMIT_IDENTITY_FAIL=1 escalate_flush "$state"; then
    fail 'an unreadable identity authorized delivery'
  fi
  cmp -s "$dir/enters" <(printf '\r') || fail 'the refused retry sent Enter'
  [ "$(wc -l < "$dir/keys" | tr -d ' ')" = 1 ] || fail 'the refused retry wrote to the composer'
  cmp -s "$state/.subsuper-escalations.unconfirmed" "$dir/original-marker" || fail 'the refusal spent the retry allowance'

  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the healthy retry did not submit'
  cmp -s "$dir/enters" <(printf '\r\r') || fail 'the healthy retry did not submit once'
  assert_contains "$(sed -n '2p' "$dir/keys")" 'Previous digest delivery unconfirmed, may repeat:' 'the healthy retry lost its warning'
  [ ! -s "$state/.subsuper-escalations" ] || fail 'the confirmed retry left the batch buffered'
  pass 'a refused tmux identity check leaves the durable retry available'
)

test_max_defer_flushes_empty_idle_pane() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-recover)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  escalate_add "$state" "done: PR https://x/y/pull/1"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 FM_INJECT_CONFIRM_SLEEP=0.05 \
    housekeeping "$state"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after a recovered max-defer flush"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge alarm left behind after a successful max-defer flush"
  pass "max-defer flushes and clears the buffer on an empty bordered pane"
}

test_max_defer_pending_composer_alarms_without_typing() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-pending-digest)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf '╭─────────────────╮\n│ > human draft   │\n╰─────────────────╯\n' > "$dir/composer"
  escalate_add "$state" "needs-decision: pick B"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 FM_INJECT_CONFIRM_SLEEP=0.05 \
    housekeeping "$state"
  [ ! -s "$sent" ] || fail "max-defer typed into a pending composer"
  [ -s "$state/.subsuper-inject-wedged" ] || fail "pending composer did not raise a wedge alarm marker"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer lost while composer was pending"
  grep -F 'human draft' "$dir/composer" >/dev/null || fail "pending composer content changed"
  pass "max-defer on a pending composer alarms without typing"
}

test_normal_flush_clears_stale_wedge_marker() {
  local dir state fakebin sent
  dir=$(make_bordered_case normal-clears-wedge)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  printf 'old wedge\n' > "$state/.subsuper-inject-wedged"
  escalate_add "$state" "done: PR https://x/y/pull/2"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_INJECT_CONFIRM_SLEEP=0.05 escalate_flush "$state" \
    || fail "normal escalate_flush failed"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after normal flush"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge marker survived successful normal flush"
  pass "normal flush clears a stale wedge marker"
}

test_below_max_defer_does_nothing() {
  local dir state fakebin sent capture
  dir=$(make_supercase below-maxdefer)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  capture="$dir/pane.txt"; printf 'stuck junk line\n' > "$capture"
  escalate_add "$state" "needs-decision: pick A"
  date +%s > "$state/.subsuper-escalations.since"   # just now
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURSOR_Y=0 \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=300 housekeeping "$state"
  [ ! -s "$sent" ] || fail "injected before MAX_DEFER elapsed"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge alarm fired before MAX_DEFER"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer dropped below MAX_DEFER"
  pass "below MAX_DEFER: no inject, no alarm, buffer preserved"
}

test_max_defer_afk_inactive_does_not_flush_or_alarm() {
  local dir state fakebin sent
  dir=$(make_bordered_case maxdefer-inactive)
  state="$dir/state"; fakebin="$dir/fakebin"
  sent="$dir/sent.log"; : > "$sent"
  escalate_add "$state" "needs-decision: pick B"
  echo $(( $(date +%s) - 600 )) > "$state/.subsuper-escalations.since"
  PATH="$fakebin:$PATH" FM_FAKE_COMPOSER="$dir/composer" FM_FAKE_SENT="$sent" \
    FM_ESCALATE_BATCH_SECS=99999 FM_MAX_DEFER_SECS=60 FM_INJECT_CONFIRM_SLEEP=0.05 \
    housekeeping "$state"
  [ ! -s "$sent" ] || fail "injected while afk was inactive"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge alarm fired while afk was inactive"
  [ -s "$state/.subsuper-escalations" ] || fail "buffer dropped while afk was inactive"
  pass "max-defer does not flush or alarm while afk is inactive"
}

# --- backend-independent active wedge alert ---------------------------------
# These cover the 2026-07-10 overnight-incident fix: the max-defer wedge alarm's
# ACTIVE alert channel must reach the captain even when the wedged pane and its
# backend status-line are unreadable (a claude-on-herdr primary that night).
#
# NO test here EVER posts a real notification. Every notifier routes through
# the FM_WEDGE_ALARM_EXEC seam, which tests/wake-helpers.sh forces to a recorder
# ($FM_WEDGE_ALARM_LOG logs "<channel>\t<summary>"); the daemon also defaults
# that seam to "discard" whenever it is sourced. Assertions read the recorder
# log, so they verify channel SELECTION and summary propagation; the real
# osascript/herdr argv is verified once by the bounded manual evidence in
# docs/wedge-alarm.md, never from a suite.
make_wedge_case() {  # <name> -> echoes dir; creates state/, fakebin/{uname,osascript,herdr}, alert.log
  local name=$1 dir fakebin
  dir="$TMP_ROOT/$name"; fakebin="$dir/fakebin"
  mkdir -p "$dir/state" "$fakebin"
  # Fake uname so `auto` platform resolution is deterministic on any CI host.
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_FAKE_UNAME:-Darwin}"
SH
  # Fakes keep command discovery deterministic on any CI host.
  cat > "$fakebin/osascript" <<'SH'
#!/usr/bin/env bash
printf '%s\n' osascript >> "${FM_WEDGE_ALARM_REAL_LOG:-/dev/null}"
exit 0
SH
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s\n' herdr >> "${FM_WEDGE_ALARM_REAL_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/uname" "$fakebin/osascript" "$fakebin/herdr"
  : > "$dir/alert.log"
  printf '%s\n' "$dir"
}

test_wedge_alarm_library_mode_defaults_to_discard() {
  # The structural guarantee: sourcing the daemon with NO seam configured defaults
  # FM_WEDGE_ALARM_EXEC to "discard", so a sourced context (every test) cannot
  # fire a real notification even if it forgets to stub. Checked in a clean
  # subshell that first unsets this harness's recorder.
  local out
  # shellcheck disable=SC2016  # $1/$FM_WEDGE_ALARM_EXEC must expand in the child, not here
  out=$(env -u FM_WEDGE_ALARM_EXEC bash -c '. "$1"; printf "%s" "${FM_WEDGE_ALARM_EXEC:-UNSET}"' _ "$DAEMON")
  [ "$out" = discard ] \
    || fail "sourcing the daemon did not default the notifier seam to discard (got: $out)"
  pass "library mode: sourcing the daemon defaults FM_WEDGE_ALARM_EXEC to discard (no test can fire a real notification)"
}

test_wake_helpers_replace_inherited_notifier_override() {
  local dir unsafe_log alert_log unsafe
  dir=$(make_wedge_case wedge-inherited-override)
  unsafe_log="$dir/unsafe.log"
  alert_log="$dir/alert.log"
  unsafe="$dir/unsafe-override"
  cat > "$unsafe" <<'SH'
#!/usr/bin/env bash
printf '%s\n' invoked >> "${FM_WEDGE_ALARM_UNSAFE_LOG:?}"
SH
  chmod +x "$unsafe"
  FM_WEDGE_ALARM_EXEC="$unsafe" FM_WEDGE_ALARM_UNSAFE_LOG="$unsafe_log" \
    FM_WEDGE_ALARM_LOG="$alert_log" FM_WEDGE_ALARM_CHANNEL=osascript \
    bash -c '. "$1"; . "$2"; wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"' \
      _ "$ROOT/tests/wake-helpers.sh" "$DAEMON"
  [ ! -s "$unsafe_log" ] || fail "wake helpers preserved an inherited notifier override"
  grep -F 'osascript' "$alert_log" >/dev/null \
    || fail "wake helpers did not install the safe notifier recorder"
  pass "wake helpers replace inherited notifier overrides with the safe recorder"
}

test_wedge_alarm_discard_seam_fires_nothing() {
  local dir log command_output channel
  dir=$(make_wedge_case wedge-discard); log="$dir/alert.log"
  command_output="$dir/command-output"
  channel="command: printf '%s' \"\$1\" > '$command_output'"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_EXEC=discard \
    FM_WEDGE_ALARM_CHANNEL=$'osascript\nherdr\n'"$channel" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  [ ! -s "$log" ] || fail "the discard seam still fired a notifier: $(cat "$log")"
  [ ! -e "$command_output" ] || fail "the discard seam still fired a command: notifier"
  pass "the discard seam suppresses every notifier, including command: (fires nothing)"
}

test_wedge_alarm_direct_notifiers_honor_discard_seam() {
  local dir real_log command_output command
  dir=$(make_wedge_case wedge-direct-discard); real_log="$dir/real.log"
  command_output="$dir/command-output"
  command="printf '%s' \"\$1\" > '$command_output'"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_REAL_LOG="$real_log" FM_WEDGE_ALARM_EXEC=discard \
    wedge_alarm_via_osascript "away-mode WEDGED 900s"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_REAL_LOG="$real_log" FM_WEDGE_ALARM_EXEC=discard \
    wedge_alarm_via_herdr "away-mode WEDGED 900s"
  FM_WEDGE_ALARM_EXEC=discard wedge_alarm_via_command "$command" "away-mode WEDGED 900s"
  [ ! -s "$real_log" ] || fail "direct notifier helpers bypassed the discard seam: $(cat "$real_log")"
  [ ! -e "$command_output" ] || fail "direct command helper bypassed the discard seam"
  pass "direct notifier helpers honor the discard seam, including command:"
}

test_wedge_alarm_osascript_channel_selected() {
  local dir log
  dir=$(make_wedge_case wedge-osascript); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL=osascript \
    wedge_alarm_notify "away-mode escalations WEDGED 600s undelivered - see /s/.marker" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "osascript channel not routed through the notifier seam: $(cat "$log")"
  grep -F 'WEDGED 600s undelivered' "$log" >/dev/null || fail "osascript channel did not carry the summary"
  grep -F 'herdr' "$log" >/dev/null && fail "osascript-only config also selected herdr"
  pass "osascript channel routes through the notifier seam with the summary (never a real notification)"
}

test_wedge_alarm_herdr_channel_selected() {
  local dir log
  dir=$(make_wedge_case wedge-herdr); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL=herdr \
    wedge_alarm_notify "away-mode escalations WEDGED 800s undelivered - see /s/.marker" "/s/.marker"
  grep -F 'herdr' "$log" >/dev/null || fail "herdr channel not routed through the notifier seam: $(cat "$log")"
  grep -F 'WEDGED 800s undelivered' "$log" >/dev/null || fail "herdr channel did not carry the summary"
  grep -F 'osascript' "$log" >/dev/null && fail "herdr-only config also selected osascript"
  pass "herdr channel routes through the notifier seam with the summary (never a real notification)"
}

test_wedge_alarm_command_channel_receives_summary() {
  local dir out_argv out_stdin chan
  dir=$(make_wedge_case wedge-command)
  out_argv="$dir/argv.txt"; out_stdin="$dir/stdin.txt"
  chan="command: printf '%s' \"\$1\" > '$out_argv'; cat > '$out_stdin'"
  FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_CHANNEL="$chan" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  [ "$(cat "$out_argv" 2>/dev/null)" = "away-mode WEDGED 900s" ] || fail "command channel did not receive the summary on \$1"
  grep -F 'away-mode WEDGED 900s' "$out_stdin" >/dev/null || fail "command channel did not receive the summary on stdin"
  pass "command channel runs the captain command with the summary on \$1 and on stdin"
}

test_wedge_alarm_command_failure_hides_configured_command() {
  local dir daemon_log secret rc
  dir=$(make_wedge_case wedge-command-redaction); daemon_log="$dir/daemon.log"
  secret="https://alerts.example.invalid/hook?token=private-wedge-token"
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_CHANNEL="command:exit 73 # $secret" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  rc=$?
  [ "$rc" -eq 0 ] || fail "a failed command channel made wedge_alarm_notify return non-zero ($rc)"
  grep -F 'command channel exited 73 (command redacted)' "$daemon_log" >/dev/null \
    || fail "command channel failure did not log its exit status: $(cat "$daemon_log" 2>/dev/null)"
  grep -F "$secret" "$daemon_log" >/dev/null \
    && fail "command channel failure leaked its configured command: $(cat "$daemon_log")"
  pass "command channel failures redact configured commands while logging their exit status"
}

test_wedge_alarm_unknown_channel_hides_configured_directive() {
  local dir daemon_log secret rc
  dir=$(make_wedge_case wedge-unknown-redaction); daemon_log="$dir/daemon.log"
  secret="https://alerts.example.invalid/hook?token=private-wedge-token"
  LOG="$daemon_log" FM_WEDGE_ALARM_CHANNEL="webhook:$secret" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  rc=$?
  [ "$rc" -eq 0 ] || fail "an unknown channel made wedge_alarm_notify return non-zero ($rc)"
  grep -F 'unrecognized active-alert channel directive (redacted); marker still written' "$daemon_log" >/dev/null \
    || fail "an unknown channel did not log the redacted directive category: $(cat "$daemon_log" 2>/dev/null)"
  grep -F "$secret" "$daemon_log" >/dev/null \
    && fail "an unknown channel leaked its configured directive: $(cat "$daemon_log")"
  pass "unknown channel directives are redacted while the alarm keeps running"
}

test_wedge_alarm_off_disables_active_alert_regardless_of_position() {
  local dir log directives
  dir=$(make_wedge_case wedge-off); log="$dir/alert.log"
  for directives in $'osascript\noff' $'off\nosascript'; do
    : > "$log"
    FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_CHANNEL="$directives" \
      wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
    [ ! -s "$log" ] || fail "off did not disable a preceding or following active alert: $(cat "$log")"
  done
  pass "off disables every active alert regardless of directive position (marker and tmux flash are unaffected)"
}

test_wedge_alarm_auto_darwin_selects_osascript() {
  local dir log
  dir=$(make_wedge_case wedge-auto-darwin); log="$dir/alert.log"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_FAKE_UNAME=Darwin FM_WEDGE_ALARM_CHANNEL=auto \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "auto did not resolve to osascript on Darwin: $(cat "$log")"
  pass "auto resolves to the macOS osascript notifier on Darwin (default-on)"
}

test_wedge_alarm_auto_non_darwin_has_no_os_channel() {
  local dir log
  dir=$(make_wedge_case wedge-auto-linux); log="$dir/alert.log"
  PATH="$dir/fakebin:$PATH" FM_WEDGE_ALARM_LOG="$log" FM_FAKE_UNAME=Linux FM_WEDGE_ALARM_CHANNEL=auto \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  [ ! -s "$log" ] || fail "auto selected a built-in OS channel on a non-macOS platform: $(cat "$log")"
  pass "auto on a non-macOS platform selects no built-in OS channel (the marker or a configured command carries it)"
}

test_wedge_alarm_config_file_multi_channel() {
  local dir cfgdir log
  dir=$(make_wedge_case wedge-config); log="$dir/alert.log"
  cfgdir="$dir/config"; mkdir -p "$cfgdir"
  printf '# active alert channels\n\nosascript\nherdr\n' > "$cfgdir/wedge-alarm"
  FM_WEDGE_ALARM_LOG="$log" FM_CONFIG_OVERRIDE="$cfgdir" \
    wedge_alarm_notify "away-mode WEDGED 700s" "/s/.marker"
  grep -F 'osascript' "$log" >/dev/null || fail "config/wedge-alarm osascript line was not selected"
  grep -F 'herdr' "$log" >/dev/null || fail "config/wedge-alarm herdr line was not selected"
  pass "config/wedge-alarm selects every configured channel and skips comment and blank lines"
}

test_wedge_alarm_failing_channel_degrades_gracefully() {
  local dir log rc
  dir=$(make_wedge_case wedge-degrade); log="$dir/alert.log"
  FM_WEDGE_ALARM_LOG="$log" FM_WEDGE_ALARM_FAIL=osascript \
    FM_WEDGE_ALARM_CHANNEL=$'osascript\nherdr' \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  rc=$?
  [ "$rc" -eq 0 ] || fail "a failing channel made wedge_alarm_notify return non-zero ($rc)"
  grep -F 'osascript' "$log" >/dev/null || fail "the failing osascript channel was not even attempted"
  grep -F 'herdr' "$log" >/dev/null || fail "a failing earlier channel prevented the herdr channel from firing"
  pass "a failing channel logs and falls back to the next channel, never crashing the alarm"
}

test_wedge_alarm_hung_channel_times_out_and_falls_through() {
  local dir daemon_log output channel start elapsed
  dir=$(make_wedge_case wedge-timeout); daemon_log="$dir/daemon.log"; output="$dir/fallback-output"
  channel="command: printf '%s' \"\$1\" > '$output'"
  start=$SECONDS
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_TIMEOUT_SECS=1 \
    FM_WEDGE_ALARM_CHANNEL=$'command:sleep 30\n'"$channel" \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  elapsed=$((SECONDS - start))
  [ "$elapsed" -lt 5 ] || fail "a hung wedge notifier blocked the alarm for ${elapsed}s"
  grep -F 'command notifier timed out' "$daemon_log" >/dev/null \
    || fail "a hung wedge notifier did not log its timeout: $(cat "$daemon_log" 2>/dev/null)"
  [ "$(cat "$output" 2>/dev/null)" = "away-mode WEDGED 900s" ] \
    || fail "a timed-out command notifier prevented the next channel"
  pass "a hung notifier is bounded, logged, and falls through to the next channel"
}

test_wedge_alarm_backgrounded_command_times_out_and_reaps_descendant() {
  local dir daemon_log child_file child command
  dir=$(make_wedge_case wedge-backgrounded-timeout)
  daemon_log="$dir/daemon.log"
  child_file="$dir/notifier-child"
  command="sleep 30 & printf '%s' \"\$!\" > '$child_file'"
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_TIMEOUT_SECS=1 \
    wedge_alarm_via_command "$command" "away-mode WEDGED 900s"
  [ -s "$child_file" ] || fail "the backgrounded notifier did not record its descendant"
  child=$(cat "$child_file")
  grep -F 'command notifier timed out' "$daemon_log" >/dev/null \
    || fail "a backgrounded command notifier bypassed its timeout: $(cat "$daemon_log" 2>/dev/null)"
  if is_live_non_zombie "$child"; then
    kill -TERM "$child" 2>/dev/null || true
    fail "a timed-out command notifier left its descendant running (pid $child)"
  fi
  pass "a backgrounded command notifier remains bounded until its process group is reaped"
}

test_wedge_alarm_hung_override_times_out_and_falls_through() {
  local dir blocker daemon_log start elapsed
  dir=$(make_wedge_case wedge-override-timeout)
  blocker="$dir/blocker"; daemon_log="$dir/daemon.log"
  cat > "$blocker" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$blocker"
  start=$SECONDS
  LOG="$daemon_log" FM_WEDGE_ALARM_EXEC="$blocker" FM_WEDGE_ALARM_TIMEOUT_SECS=1 \
    FM_WEDGE_ALARM_CHANNEL=$'osascript\nherdr' \
    wedge_alarm_notify "away-mode WEDGED 900s" "/s/.marker"
  elapsed=$((SECONDS - start))
  [ "$elapsed" -lt 6 ] || fail "a hung wedge notifier override blocked the alarm for ${elapsed}s"
  grep -F 'osascript notifier timed out' "$daemon_log" >/dev/null \
    || fail "a hung notifier override did not log its timeout: $(cat "$daemon_log" 2>/dev/null)"
  grep -F 'herdr notifier timed out' "$daemon_log" >/dev/null \
    || fail "a hung notifier override prevented the next channel: $(cat "$daemon_log" 2>/dev/null)"
  pass "a hung notifier override is bounded, logged, and proceeds to the next channel"
}

test_wedge_alarm_shutdown_stops_active_notifier_group() {
  local dir child_file pid child
  dir=$(make_wedge_case wedge-shutdown)
  child_file="$dir/notifier-child"
  (
    set -m
    sh -c 'sleep 30 & printf "%s" "$!" > "$1"; wait' sh "$child_file" &
    pid=$!
    while [ ! -s "$child_file" ]; do sleep 0.05; done
    child=$(cat "$child_file")
    WEDGE_ALARM_NOTIFIER_PID=$pid
    wedge_alarm_stop_active_notifier
    if kill -0 "$child" 2>/dev/null; then
      fail "shutdown left a notifier descendant running (pid $child)"
    fi
  ) || fail "notifier shutdown cleanup helper failed"
  pass "daemon shutdown stops and reaps the active notifier process group"
}

test_inject_wedge_alarm_fires_active_alert_on_non_tmux_backend() {
  # The whole incident: a non-tmux (herdr) primary gets NO tmux status-line
  # flash, so inject_wedge_alarm must still emit the backend-independent alert
  # alongside the durable marker.
  local dir state log
  dir=$(make_wedge_case wedge-integration); state="$dir/state"; log="$dir/alert.log"
  escalate_add "$state" "needs-decision: pick A"
  WEDGE_ALARM_LAST_EPOCH=0
  FM_WEDGE_ALARM_LOG="$log" FM_STATE_OVERRIDE="$state" \
    FM_WEDGE_ALARM_CHANNEL=osascript FM_SUPERVISOR_BACKEND=herdr \
    inject_wedge_alarm "$state" 30600
  [ -s "$state/.subsuper-inject-wedged" ] || fail "inject_wedge_alarm did not write the durable marker"
  grep -F 'osascript' "$log" >/dev/null || fail "inject_wedge_alarm did not emit the active alert on a non-tmux backend: $(cat "$log")"
  grep -F 'WEDGED 30600s' "$log" >/dev/null || fail "active alert missing the age and summary"
  pass "inject_wedge_alarm writes the marker AND emits the active alert even with no tmux status-line (herdr backend)"
}

test_wedge_alarm_report_is_private() (
  local dir state marker mode
  umask 022
  dir=$(make_wedge_case wedge-private-report)
  state="$dir/state"
  marker="$state/.subsuper-inject-wedged"
  escalate_add "$state" 'private retained wake' || fail 'could not buffer the private wake'
  FM_WEDGE_ALARM_CHANNEL=off FM_SUPERVISOR_BACKEND=herdr inject_wedge_alarm "$state" 30600
  assert_grep 'private retained wake' "$marker" 'the wedge report omitted the retained wake'
  mode=$(stat -c %a "$marker" 2>/dev/null || stat -f %Lp "$marker") || fail 'could not stat the wedge report'
  [ "$mode" = 600 ] || fail "the wedge report has mode $mode, expected 600"
  pass 'the wedge alarm writes retained wake text to an owner-only report'
)

test_inject_wedge_alarm_throttles_when_marker_cannot_be_written() {
  local dir state log daemon_log alerts errors
  dir=$(make_wedge_case wedge-unwritable-marker)
  state="$dir/state"; log="$dir/alert.log"; daemon_log="$dir/daemon.log"
  escalate_add "$state" "needs-decision: pick A"
  chmod u-w "$state"
  WEDGE_ALARM_LAST_EPOCH=0
  LOG="$daemon_log" FM_WEDGE_ALARM_LOG="$log" FM_MAX_DEFER_SECS=600 \
    FM_WEDGE_ALARM_CHANNEL=osascript FM_SUPERVISOR_BACKEND=herdr \
    inject_wedge_alarm "$state" 30600
  LOG="$daemon_log" FM_WEDGE_ALARM_LOG="$log" FM_MAX_DEFER_SECS=600 \
    FM_WEDGE_ALARM_CHANNEL=osascript FM_SUPERVISOR_BACKEND=herdr \
    inject_wedge_alarm "$state" 30615
  chmod u+w "$state"
  [ ! -e "$state/.subsuper-inject-wedged" ] || fail "wedge marker unexpectedly persisted in an unwritable state directory"
  alerts=$(grep -c 'osascript' "$log" 2>/dev/null || true)
  [ "$alerts" -eq 1 ] || fail "unwritable marker emitted $alerts active alerts instead of one"
  errors=$(grep -c 'ERROR: away-mode escalation undelivered' "$daemon_log" 2>/dev/null || true)
  [ "$errors" -eq 1 ] || fail "unwritable marker logged $errors wedge errors instead of one"
  pass "in-process wedge throttle prevents alert spam when the marker cannot persist"
}

test_fm_send_reports_delivered_unconfirmed_submit() {
  # When typed-plane text was typed and Enter sent but the submit read-back
  # remains pending, fm-send must return its documented delivered-unconfirmed status and prevent
  # a duplicate resend reflex. A synchronously confirmed submit remains zero.
  local dir fakebin err rc
  dir=$(make_bordered_case send-swallow)
  fakebin="$dir/fakebin"; err="$dir/send.err"
  # Clean submit -> exit 0.
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_SEND_SLEEP=0.05 "$ROOT/bin/fm-send.sh" sess:win 'route this work' >/dev/null 2>"$err" \
    || fail "fm-send exited non-zero on a clean submit: $(cat "$err")"
  # Persistent composer text after Enter -> delivered-unconfirmed exit 3 with
  # a non-error warning that explicitly tells the operator not to resend.
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  touch "$dir/.swallow"
  if PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_SEND_SLEEP=0.05 \
    "$ROOT/bin/fm-send.sh" sess:win 'fix findings 1 and 3, skip 2' >/dev/null 2>"$err"; then
    rc=0
  else
    rc=$?
  fi
  [ "$rc" -eq 3 ] || fail "fm-send returned $rc instead of delivered-unconfirmed exit 3: $(cat "$err")"
  grep -F 'submission is unconfirmed' "$err" >/dev/null \
    || fail "fm-send did not explain the pending confirmation: $(cat "$err")"
  grep -F 'do not retype or blindly resend' "$err" >/dev/null \
    || fail "fm-send did not prevent a duplicate resend: $(cat "$err")"
  if grep -F 'error:' "$err" >/dev/null; then
    fail "fm-send mislabeled delivered-unconfirmed as an error: $(cat "$err")"
  fi
  pass "fm-send returns 3 with a non-error no-resend warning when confirmation stays pending"
}

test_fm_send_exits_nonzero_on_initial_send_failure() {
  local dir fakebin err
  dir=$(make_bordered_case send-type-failure)
  fakebin="$dir/fakebin"; err="$dir/send.err"
  if PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_SEND_FAIL=1 FM_SEND_SLEEP=0.05 \
    "$ROOT/bin/fm-send.sh" sess:win 'route this work' >/dev/null 2>"$err"; then
    fail "fm-send exited zero despite initial tmux send-keys failure"
  fi
  grep -F 'text not sent' "$err" >/dev/null || fail "fm-send did not explain initial send failure: $(cat "$err")"
  pass "fm-send exits non-zero when initial text send fails"
}

test_fm_send_exits_nonzero_on_unproven_submit() {
  local dir fakebin err
  dir=$(make_bordered_case send-unproven)
  fakebin="$dir/fakebin"; err="$dir/send.err"
  touch "$dir/.swallow"
  if PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_SWALLOW="$dir/.swallow" FM_FAKE_PERSIST_SWALLOW=1 FM_SEND_SLEEP=0.05 \
    "$ROOT/bin/fm-send.sh" sess:win '修复' >/dev/null 2>"$err"; then
    fail "fm-send exited zero when submit proof remained pending-unproven"
  fi
  grep -F 'verdict=pending-unproven' "$err" >/dev/null \
    || fail "fm-send did not preserve the unproven-submit verdict: $(cat "$err")"
  pass "fm-send exits non-zero unless delivery is proven empty"
}

# --- herdr backend-awareness (fm-turnend-guard-h6-adjacent transport fix) ----
# Discovery, busy/pending dispatch, and the full inject_msg guard chain must
# work through the herdr backend, not just tmux. Env-var prefix assignments
# (e.g. `TMUX_PANE= HERDR_ENV=1 ... discover_supervisor_target`) neutralize
# whatever ambient TMUX_PANE/HERDR_ENV the CURRENT dev/CI shell happens to carry
# for the duration of that one call only, so these tests are deterministic
# regardless of what runtime backend is running this test suite itself.

test_discover_supervisor_backend_precedence() {
  local out
  out=$(FM_SUPERVISOR_BACKEND=herdr TMUX_PANE='%9' HERDR_ENV=1 HERDR_PANE_ID=w1:p1 discover_supervisor_backend)
  [ "$out" = herdr ] || fail "explicit FM_SUPERVISOR_BACKEND override was not honored: $out"

  out=$(FM_SUPERVISOR_BACKEND='' TMUX_PANE='%9' HERDR_ENV=1 HERDR_PANE_ID=w1:p1 discover_supervisor_backend)
  [ "$out" = tmux ] || fail "TMUX_PANE should win over HERDR_ENV (tmux nested in herdr resolves to tmux): $out"

  out=$(FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p1 discover_supervisor_backend)
  [ "$out" = herdr ] || fail "HERDR_ENV=1 with HERDR_PANE_ID present should resolve to herdr: $out"

  if out=$(FM_SUPERVISOR_BACKEND='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_backend); then
    fail "bare fallback (no override, no TMUX_PANE, no HERDR_ENV) should return non-zero"
  fi
  [ "$out" = tmux ] || fail "bare fallback should still print tmux: $out"

  pass "discover_supervisor_backend: override > TMUX_PANE > HERDR_ENV+HERDR_PANE_ID > tmux fallback"
}

test_supervisor_verification_has_one_deadline() (
  . "$ROOT/bin/fm-supervisor-target-lib.sh"
  local dir rc probe output
  dir=$(make_supercase timed-supervisor-verification)
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${*: -1}" in
  '#{pane_tty}') printf '/dev/test-tty\n' ;;
  '#{pane_id}:#{pid}:#{start_time}')
    : > "$FM_TEST_PROBE_DIR/binding-started"
    sleep 20 ;;
  *) exit 1 ;;
esac
SH
  cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  '-t test-tty') printf '4242 4242 4242 claude\n' ;;
  '-o comm=')
    [ "${4:-}" = 4242 ] || exit 1
    : > "$FM_TEST_PROBE_DIR/foreground-started"
    sleep 20 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/tmux" "$dir/fakebin/ps"
  export PATH="$dir/fakebin:$PATH" FM_TEST_PROBE_DIR="$dir"
  FM_COMPOSER_CLAUDE_READ_MS=1000
  for probe in binding foreground; do
    rc=0
    if [ "$probe" = binding ]; then
      output=$(fm_supervisor_read_binding tmux %1) || rc=$?
    else
      output=$(fm_daemon_target_harness %1 tmux) || rc=$?
    fi
    expect_code 124 "$rc" "a stalled $probe read must time out"
    assert_present "$dir/$probe-started" "the $probe probe did not reach the stalled read"
    [ -z "$output" ] || fail "a timed-out $probe probe supplied verification"
  done
  pass 'pane binding and foreground process inspection both stop at the verification deadline'
)

test_discover_supervisor_target_herdr() {
  local out
  out=$(FM_SUPERVISOR_TARGET=explicit:target TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 discover_supervisor_target)
  [ "$out" = "explicit:target" ] || fail "explicit FM_SUPERVISOR_TARGET override was not honored: $out"

  out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='%3' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 discover_supervisor_target)
  [ "$out" = '%3' ] || fail "TMUX_PANE should win over herdr markers: $out"

  out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 HERDR_SESSION='' discover_supervisor_target)
  [ "$out" = "default:w1:p9" ] || fail "herdr target should default HERDR_SESSION to 'default': $out"

  out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV=1 HERDR_PANE_ID=w1:p9 HERDR_SESSION=iso1 discover_supervisor_target)
  [ "$out" = "iso1:w1:p9" ] || fail "herdr target should use an explicit HERDR_SESSION: $out"

  if out=$(FM_SUPERVISOR_TARGET='' TMUX_PANE='' HERDR_ENV='' HERDR_PANE_ID='' discover_supervisor_target); then
    fail "bare fallback should return non-zero"
  fi
  [ "$out" = "firstmate:0" ] || fail "bare fallback should still print firstmate:0: $out"

  pass "discover_supervisor_target: override > TMUX_PANE > herdr '<session>:<pane-id>' composition > firstmate:0 fallback"
}

test_daemon_herdr_reused_supervisor_pane() {
  (
    dir=$(make_supercase supervisor-reused-pane)
    state="$dir/state"
    target=supervisor-fixture:w1:p2
    fm_write_meta "$state/old-worker.meta" "window=$target" "backend=herdr" "herdr_terminal_id=term-old-worker" kind=ship harness=claude
    printf '%s\n' 'working: waiting on an external service' > "$state/old-worker.status"
    afk_enter "$state"
    printf 'fixture escalation\n' > "$state/.subsuper-escalations"
    ln -s "$(command -v sleep)" "$dir/kimi-code"
    "$dir/kimi-code" 60 &
    export FM_TEST_SUPERVISOR_PROCESS=$!
    cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${@: -2:1}" = --session ] && [ "${@: -1}" = supervisor-fixture ] || exit 42
case "$1 $2" in
  'status --json') printf '%s\n' '{"server":{"running":true}}'; exit 0 ;;
  'pane process-info')
    [ "$3:$4" = --pane:w1:p2 ] || exit 42
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p2","foreground_processes":[{"pid":%s}]}}}\n' \
      "$FM_TEST_SUPERVISOR_PROCESS"
    exit 0 ;;
esac
[ "$3" = w1:p2 ] || exit 42
case "$1 $2" in
  'pane get')
    printf '%s\n' '{"result":{"pane":{"pane_id":"w1:p2","terminal_id":"term-supervisor"}}}' ;;
  'pane read') printf '❯ %s\n' "$(cat "$FM_TEST_SUPERVISOR_SENT.draft" 2>/dev/null || true)" ;;
  'pane send-text') printf '%s\n' "$4" | tee "$FM_TEST_SUPERVISOR_SENT.draft" >> "$FM_TEST_SUPERVISOR_SENT" ;;
  'pane send-keys')
    [ "$4" = enter ] || exit 42
    rm -f "$FM_TEST_SUPERVISOR_SENT.draft"
    touch "$FM_TEST_SUPERVISOR_SENT.enter" "$FM_TEST_SUPERVISOR_SENT.submitted" ;;
  'agent get')
    status=idle
    if [ -f "$FM_TEST_SUPERVISOR_SENT.submitted" ]; then
      rm "$FM_TEST_SUPERVISOR_SENT.submitted"
      status=working
    fi
    printf '{"result":{"agent":{"agent_status":"%s"}}}\n' "$status" ;;
  *) exit 42 ;;
esac
SH
    chmod +x "$dir/fakebin/herdr"
    export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
    export FM_TEST_SUPERVISOR_SENT="$dir/sent" FM_BACKEND_HERDR_CLIENT_SESSION=
    # shellcheck disable=SC2030 # The endpoint is scoped to this fixture subshell.
    export FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="$target"
    unset FM_SUPERVISOR_BINDING
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append stale "$2" "stale: $2"' \
      _ "$ROOT/bin/fm-wake-lib.sh" "$target" || fail "could not queue the retired worker's wake"
    PATH="$dir/fakebin:$PATH" FM_ESCALATE_BATCH_SECS=0 FM_MAX_DEFER_SECS=0 \
      FM_INJECT_CONFIRM_RETRIES=1 FM_INJECT_CONFIRM_SLEEP=0 \
      FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0 "$DAEMON" > "$dir/daemon.out" 2>&1 &
    daemon_pid=$!
    trap 'kill "$daemon_pid" "$FM_TEST_SUPERVISOR_PROCESS" 2>/dev/null || true; wait_for_exit "$daemon_pid" 100 || true' EXIT
    for ((sample = 0; sample < 150; sample++)); do
      [ -f "$FM_TEST_SUPERVISOR_SENT.enter" ] && [ ! -s "$state/.subsuper-escalations" ] &&
        [ ! -s "$state/.wake-queue" ] && break
      is_live_non_zombie "$daemon_pid" || break
      sleep 0.1
    done
    [ -f "$FM_TEST_SUPERVISOR_SENT.enter" ] && [ ! -s "$state/.subsuper-escalations" ] ||
      fail "away daemon did not deliver to the live supervisor: $(cat "$dir/daemon.out" "$state/.supervise-daemon.log")"
    assert_contains "$(cat "$FM_TEST_SUPERVISOR_SENT")" "fixture escalation" "wrong input sent to the supervisor"
    assert_contains "$(cat "$FM_TEST_SUPERVISOR_SENT")" "task owner unverified" "the retired worker borrowed the supervisor's binding"
    PATH="$dir/fakebin:$PATH" fm_backend_target_exists herdr "$target" ||
      fail "a direct Herdr presence check applied the stale worker's binding"
    if out=$(PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-peek.sh" "$target" 2>&1); then
      fail "literal worker selector exposed the supervisor pane"
    fi
    assert_contains "$out" "Herdr endpoint identity mismatch" "literal worker selector did not check the stale binding"
  ) || fail "supervisor recovery with a reused Herdr pane ID"
  pass "away daemon identifies kimi-code on a reused pane while a literal worker selector refuses access"
}

test_pane_is_busy_herdr_native_busy_state() {
  local dir
  dir=$(make_supercase primary-herdr-busy)
  (
    fm_backend_run_timed() { shift; "$@"; }
    fm_backend_busy_state() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected busy_state args: $1 $2"; printf 'busy'; }
    fm_backend_capture() { fail "capture should not be consulted when busy_state is conclusive"; }
    FM_STATE_OVERRIDE="$dir/state" pane_is_busy "default:w1:p2" herdr claude \
      || fail "pane_is_busy should report busy from herdr's native busy_state"
  ) || fail "herdr native-busy pane_is_busy subshell failed"
  pass "pane_is_busy: herdr native busy_state='busy' short-circuits without a capture fallback"
}

test_primary_busy_guard_is_harness_scoped() {
  (
    fm_backend_run_timed() { shift; "$@"; }
    fm_backend_busy_state() { printf 'unknown'; }
    fm_backend_capture() { printf 'esc interrupt\n'; }
    if pane_is_busy "default:w1:p2" herdr claude; then
      fail "OpenCode's rendered signature must not classify a Claude primary busy"
    fi
    pane_is_busy "default:w1:p2" herdr opencode \
      || fail "OpenCode's rendered signature should classify an OpenCode primary busy"
  ) || fail "harness-scoped primary busy guard subshell failed"
  pass "primary busy guard isolates rendered signatures by detected harness"
}

test_pane_is_busy_uses_supplied_tmux_harness() {
  local dir fakebin capture
  dir=$(make_supercase busy-default-backend)
  fakebin="$dir/fakebin"; capture="$dir/pane.txt"
  printf 'Ctrl+c:cancel\n' > "$capture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CAPTURE="$capture" FM_STATE_OVERRIDE="$dir/state" pane_is_busy "fakepane" tmux grok \
    || fail "pane_is_busy did not recognize Grok's busy signature on tmux"
  pass "pane_is_busy uses the supplied Grok harness on tmux"
}

test_pane_input_pending_herdr_dispatch() {
  (
    fm_backend_composer_state() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected composer_state args: $1 $2"; printf 'pending'; }
    pane_input_pending "default:w1:p2" herdr || fail "pane_input_pending should report pending from herdr composer_state"
  ) || fail "herdr pane_input_pending (pending case) subshell failed"
  (
    fm_backend_composer_state() { printf 'empty'; }
    if pane_input_pending "default:w1:p2" herdr; then
      fail "pane_input_pending should report not-pending for an empty herdr composer"
    fi
  ) || fail "herdr pane_input_pending (empty case) subshell failed"
  (
    fm_backend_composer_state() { printf 'future-state'; }
    pane_input_pending "default:w1:p2" herdr \
      || fail "pane_input_pending should defer on an unrecognized composer state"
  ) || fail "herdr pane_input_pending (future-state case) subshell failed"
  pass "pane_input_pending: dispatches through fm_backend_composer_state for backend=herdr"
}

test_inject_msg_herdr_busy_guard_defers() {
  local dir state
  dir=$(make_supercase inject-herdr-busy)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_source herdr
    FM_SUPERVISOR_BINDING=term-fixture
    pane_is_busy() { return 0; }
    fm_backend_guarded_composer_state() { : > "$dir/composer-read"; }
    fm_backend_send_text_submit() { fail "send_text_submit should not run when the busy-guard defers"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer (return non-zero) when the herdr supervisor pane is busy"
    fi
  ) || fail "herdr busy-guard inject_msg subshell failed"
  assert_absent "$dir/composer-read" 'the busy guard read a composer after refusing delivery'
  pass "inject_msg: herdr busy-guard defers before ever attempting a submit"
}

test_inject_msg_herdr_composer_guard_defers() {
  local dir state
  dir=$(make_supercase inject-herdr-pending)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_source herdr
    FM_SUPERVISOR_BINDING=term-fixture
    pane_is_busy() { return 1; }
    fm_backend_guarded_composer_state() { [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected composer_state args: $1 $2"; printf 'pending'; }
    fm_backend_herdr_send_literal() { : > "$dir/wrote"; return 1; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer when the herdr composer has pending input"
    fi
  ) || fail "herdr composer-guard inject_msg subshell failed"
  assert_absent "$dir/wrote" 'the pending composer received a literal write'
  pass "inject_msg: herdr composer-guard defers before ever attempting a submit"
}

test_inject_msg_herdr_pane_gone_defers() {
  local dir state
  dir=$(make_supercase inject-herdr-gone)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_source herdr
    FM_SUPERVISOR_BINDING=term-gone
    fm_daemon_target_harness() { return 1; }
    pane_is_busy() { fail "busy guard should not be consulted once foreground detection failed"; }
    fm_backend_send_text_submit() { fail "send_text_submit should not run when the pane does not exist"; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:gone" inject_msg "hello" "$state"; then
      fail "inject_msg should defer when the herdr target does not exist"
    fi
  ) || fail "herdr pane-gone inject_msg subshell failed"
  pass "inject_msg: herdr pane-gone check defers before any busy/composer/submit call"
}

test_inject_msg_herdr_submits_through_backend_dispatch() {
  local dir state
  dir=$(make_supercase inject-herdr-submit)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_source herdr
    FM_SUPERVISOR_BINDING=term-fixture
    pane_is_busy() { return 1; }
    fm_backend_send_text_submit() {
      [ "$1" = herdr ] && [ "$2" = "default:w1:p2" ] || fail "unexpected send_text_submit args: $1 $2"
      case "$3" in *"hello"*) : ;; *) fail "digest text missing from send_text_submit: $3" ;; esac
      printf 'empty'
    }
    FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state" \
      || fail "inject_msg should succeed when send_text_submit confirms empty"
  ) || fail "herdr successful-submit inject_msg subshell failed"
  pass "inject_msg: dispatches busy-guard/composer-guard/submit through the herdr backend and succeeds on a confirmed empty composer"
}

# Safety-critical (task fm-composer-shellglyph-safety): the away-mode injector
# must NEVER type an escalation into a dead-shell pane. A bare shell prompt
# classifies `unknown` (not `pending`), and inject_msg now defers on anything
# that is not affirmatively `empty`, so a dead shell (or an unreadable pane) can
# never be mistaken for a safe empty agent composer and typed into.
test_inject_msg_defers_on_dead_shell_unknown() {
  local dir state
  dir=$(make_supercase inject-dead-shell)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_source herdr
    FM_SUPERVISOR_BINDING=term-fixture
    pane_is_busy() { return 1; }
    fm_backend_guarded_composer_state() { printf 'unknown'; }
    fm_backend_herdr_send_literal() { : > "$dir/wrote"; return 1; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer (never inject) when the composer reads unknown (dead shell / unreadable)"
    fi
  ) || fail "dead-shell inject_msg subshell failed"
  assert_absent "$dir/wrote" 'the unreadable composer received a literal write'
  pass "inject_msg: defers on a dead-shell/unreadable composer (unknown), never typing the escalation into a shell"
}

test_inject_msg_defers_on_unrecognized_composer_state() {
  local dir state
  dir=$(make_supercase inject-future-composer-state)
  state="$dir/state"
  afk_enter "$state"
  (
    fm_backend_source herdr
    FM_SUPERVISOR_BINDING=term-fixture
    pane_is_busy() { return 1; }
    fm_backend_guarded_composer_state() { printf 'future-state'; }
    fm_backend_herdr_send_literal() { : > "$dir/wrote"; return 1; }
    if FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET="default:w1:p2" inject_msg "hello" "$state"; then
      fail "inject_msg should defer on an unrecognized composer state"
    fi
  ) || fail "unrecognized composer-state inject_msg subshell failed"
  assert_absent "$dir/wrote" 'the unrecognized composer received a literal write'
  pass "inject_msg: unrecognized composer states defer by default"
}

wait_for_claude_fixture_idle() {
  local fakebin=$1 screen i
  for ((i=0; i<30; i++)); do
    screen=$(PATH="$fakebin:$PATH" tmux capture-pane -p -t "$FM_SUPERVISOR_TARGET") || return 1
    [[ $screen = *'esc to interrupt'* ]] || return 0
    sleep 0.1
  done
  fail 'the Claude stand-in stayed busy'
}

# A Claude primary gets the guarded Claude proofs on a real tmux server: an
# empty composer frame takes the digest after one Enter, while Claude's
# background-tasks exit confirmation or an unsent draft defers with the digest
# still buffered and no key sent. The capture omits the invisible wire marker,
# as Claude does, but a visible edit or a new confirmation must withhold Enter.
# An unconfirmed submit never retires the batch. When the composer is empty
# again, the next flush re-delivers it once under the may-repeat header.
check_unconfirmed_digest() {
  local fakebin=$1 state=$2 keys=$3 first_event=$4 rendered
  assert_contains "$(cat "$state/.subsuper-escalations")" "$first_event" 'the unconfirmed batch was retired'
  [ -s "$state/.subsuper-escalations.unconfirmed" ] || fail 'the unconfirmed digest was not recorded'
  [ "$FM_SUPERVISOR_BACKEND" != tmux ] || wait_for_claude_fixture_idle "$fakebin"
  PATH="$fakebin:$PATH" escalate_flush "$state" || fail 'the re-delivery digest did not submit'
  [ ! -s "$state/.subsuper-escalations" ] || fail 'the confirmed re-delivery stayed buffered'
  assert_absent "$state/.subsuper-escalations.unconfirmed" 'the confirmed re-delivery kept its uncertainty record'
  escalate_add "$state" "done: third event"
  [ "$FM_SUPERVISOR_BACKEND" != tmux ] || wait_for_claude_fixture_idle "$fakebin"
  PATH="$fakebin:$PATH" escalate_flush "$state" || fail 'the third digest did not submit'
  rendered=$(tr '\r' '\n' < "$keys")
  [ "$(printf '%s\n' "$rendered" | grep -Fc "$first_event")" -eq 2 ] \
    || fail 'the unconfirmed event was not re-delivered exactly once'
  assert_contains "$(printf '%s\n' "$rendered" | sed -n '2p')" \
    'Previous digest delivery unconfirmed, may repeat: Supervisor escalate' 'the re-delivery did not begin with the may-repeat header'
  [ "$(printf '%s\n' "$rendered" | grep -Fc 'may repeat')" -eq 1 ] \
    || fail 'the may-repeat header appeared in more than the re-delivery'
  [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" -eq 3 ] || fail 'expected one Enter for each digest'
}

# The first Enter was swallowed and its outcome unreadable, so the digest is
# still in the composer. The next flush proves exactly that text and submits
# it with Enter only, never retyping it, then retires only the items it carried.
check_held_digest() {
  local fakebin=$1 state=$2 keys=$3 first_event=$4
  assert_contains "$(cat "$state/.subsuper-escalations")" "$first_event" 'the unconfirmed batch was retired'
  escalate_add "$state" "done: arrived after the held digest"
  cp "$keys" "$keys.before-recovery" || fail 'could not save the key trace'
  PATH="$fakebin:$PATH" escalate_flush "$state" || fail 'the held digest was not submitted'
  cmp -s "$keys" <(cat "$keys.before-recovery"; printf '\r') || fail 'held-digest recovery sent bytes other than one Enter'
  [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" -eq 2 ] || fail 'the held digest did not get exactly one more Enter'
  assert_absent "$state/.subsuper-escalations.unconfirmed" 'the confirmed held digest kept its uncertainty record'
  assert_not_contains "$(cat "$state/.subsuper-escalations")" "$first_event" 'the submitted held item stayed buffered'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'arrived after the held digest' 'a newer item was retired with the held digest'
  wait_for_claude_fixture_idle "$fakebin"
  PATH="$fakebin:$PATH" escalate_flush "$state" || fail 'the newer item did not submit'
  assert_not_contains "$(cat "$keys")" 'may repeat' 'a proven Enter-only submit still marked the next digest as a repeat'
}

test_inject_msg_claude_primary_requires_composer_proof() (
  # shellcheck source=bin/fm-supervise-daemon.sh
  . "$DAEMON"
  local dir state socket tmux_bin pane target keys out kind event LOG daemon_pid='' other_pane i
  if ! command -v cc >/dev/null || ! command -v tmux >/dev/null; then echo 'skip: cc or tmux not found'; return 0; fi
  dir="$TMP_ROOT/inject-claude"
  state="$dir/state"
  LOG="$dir/daemon.log"
  mkdir -p "$state" "$dir/bin"
  tmux_bin=$(command -v tmux)
  socket="fm-daemon-claude-$$"
  cat > "$dir/stub.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <poll.h>
#include <termios.h>
#include <unistd.h>
static void out(const char *s) { for (; *s; s++) { if (*s == '\n') fputs("\r\n", stdout); else putchar(*s); } }
static void composer(const char *t, int busy) {
  printf("\033[2J\033[H");
  out(getenv("FM_TEST_CLAUDE_START_BUSY") ? "Replacement Claude stand-in\n" : "Claude stand-in\n");
  out("\n────────────────────────\n\xe2\x9d\xaf ");
  if (strncmp(t, "\xe2\x81\xa3", 3) == 0) {
    t += 3;
    if (*t && getenv("FM_TEST_CLAUDE_EDITED")) { putchar('X'); ++t; }
  }
  if (getenv("FM_TEST_CLAUDE_DROP_JOINER")) {
    const char *emoji = strstr(t, "?" "?" "?");
    if (emoji) { fwrite(t, 1, emoji - t, stdout); out("👩💻"); t = emoji + 3; }
  }
  out(t);
  out("\0337\n────────────────────────");
  if (busy) out("\n  esc to interrupt");
  out("\0338");
  fflush(stdout);
}
static void dialog(const char *path) {
  FILE *f = fopen(path, "r"); char line[4096];
  if (!f) return;
  printf("\033[2J\033[H");
  while (fgets(line, sizeof(line), f)) out(line);
  fclose(f);
  fflush(stdout);
}
int main(int argc, char **argv) {
  struct termios t; FILE *f; char b[4096] = ""; size_t n = 0; char c; int swallowed = 0;
  if (argc < 2 || argc > 4) return 2;
  if (tcgetattr(0, &t) == 0) { t.c_lflag &= ~(ICANON | ECHO); t.c_iflag &= ~ICRNL; tcsetattr(0, TCSANOW, &t); }
  if (argc == 4) dialog(argv[2]); else composer(b, getenv("FM_TEST_CLAUDE_START_BUSY") != NULL);
  if (getenv("FM_TEST_CLAUDE_READY")) {
    f = fopen(getenv("FM_TEST_CLAUDE_READY"), "w");
    if (!f) return 2;
    fprintf(f, "%ld\n", (long)getpid());
    fclose(f);
  }
  while (read(0, &c, 1) == 1) {
    f = fopen(argv[1], "a"); if (!f) return 2; fputc(c, f); fclose(f);
    if (argc == 3) { dialog(argv[2]); continue; }
    if (c == '\r' && getenv("FM_TEST_CLAUDE_EXIT_ON_ENTER")) return 0;
    if (c == '\r' && getenv("FM_TEST_CLAUDE_SWALLOW_ENTER") && !swallowed++) continue;
    if (c == '\r') {
      struct pollfd input = { .fd = 0, .events = POLLIN };
      n = 0;
      b[0] = 0;
      composer(b, 1);
      poll(&input, 1, 1250);
      out("\0337\n\n\033[2K\0338");
      fflush(stdout);
      continue;
    }
    if (n + 1 < sizeof(b)) { b[n++] = c; b[n] = 0; }
    composer(b, 0);
  }
  return 0;
}
C
  cc -o "$dir/claude" "$dir/stub.c" || fail 'could not compile the Claude stand-in'
  cp "$dir/claude" "$dir/unidentified"
  {
    printf '#!/usr/bin/env bash\n'
    cat <<'SH'
if [ "${1:-}" = capture-pane ] && [ -n "${FM_TEST_BLIND_KEYS:-}" ] \
  && [ "$(tr -cd '\r' < "$FM_TEST_BLIND_KEYS" | wc -c | tr -d ' ')" = "${FM_TEST_BLIND_ENTER_COUNT:-1}" ]; then
  exit 1
fi
if [ "${1:-}:${*: -1}" = 'display-message:#{pane_id}:#{pid}:#{start_time}' ] \
  && [ -n "${FM_TEST_STALL_IDENTITY_KEYS:-}" ] && grep -q $'\r' "$FM_TEST_STALL_IDENTITY_KEYS"; then
  : > "$FM_TEST_STALL_IDENTITY_KEYS.stalled"
  sleep 20
fi
SH
    # A replacement process takes over the same pane ID right after Enter and
    # shows its own empty composer.
    # shellcheck disable=SC2016 # The generated tmux stub expands these variables.
    {
      printf 'if [ "${1:-} ${4:-}" = "send-keys Enter" ] && [ -n "${FM_TEST_WAIT_FOR_SUCCESSOR:-}" ]; then\n'
      printf '  %q -f /dev/null -L %q "$@" || exit 1\n' "$tmux_bin" "$socket"
      printf '  if [ -n "${FM_TEST_RESPAWN_AFTER_ENTER:-}" ]; then\n'
      printf '    %q -f /dev/null -L %q respawn-pane -k -t "$3" "$FM_TEST_RESPAWN_AFTER_ENTER" || exit 1\n' "$tmux_bin" "$socket"
      printf '  fi\n'
      printf '  for ((i=0; i<80; i++)); do\n'
      printf '    if [ -s "$FM_TEST_WAIT_FOR_SUCCESSOR" ]; then\n'
      printf '      screen=$(%q -f /dev/null -L %q capture-pane -p -t "$3") || exit 1\n' "$tmux_bin" "$socket"
      printf '      if [[ $screen = *"Replacement Claude stand-in"* ]] &&\n'
      printf '        grep -qx "❯[[:space:]]*" <<< "$screen" && grep -qF "esc to interrupt" <<< "$screen"; then exit 0; fi\n'
      printf '    fi\n    sleep 0.05\n  done\n  exit 1\nfi\n'
    }
    # shellcheck disable=SC2016 # The generated tmux stub expands these variables.
    printf 'exec %q -f /dev/null -L "${FM_TEST_TMUX_SERVER:-%s}" "$@"\n' "$tmux_bin" "$socket"
  } > "$dir/bin/tmux"
  chmod +x "$dir/bin/tmux"
  trap 'if [ -n "$daemon_pid" ]; then kill "$daemon_pid" 2>/dev/null || true; wait_for_exit "$daemon_pid" 100 || true; fi
    "$tmux_bin" -L "$socket" kill-server 2>/dev/null || true
    "$tmux_bin" -L "$socket-replacement" kill-server 2>/dev/null || true' EXIT
  local original_binding live_binding rc original_process live_process
  for kind in missing-pane empty edited joiner dialog draft dialog-after-typing unidentified unconfirmed held respawned same-shell stalled repeat-limit; do
    keys="$dir/$kind.keys"
    : > "$keys"
    if [ "$kind" = dialog ]; then
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 100 -y 40 \
        "'$dir/claude' '$keys' '$ROOT/tests/fixtures/claude-exit/background-tasks.screen' initial"
    elif [ "$kind" = dialog-after-typing ]; then
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 100 -y 40 \
        "'$dir/claude' '$keys' '$ROOT/tests/fixtures/claude-exit/background-tasks.screen'"
    elif [ "$kind" = unidentified ]; then
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 180 -y 40 "'$dir/unidentified' '$keys'"
    elif [ "$kind" = edited ]; then
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 260 -y 40 "FM_TEST_CLAUDE_EDITED=1 '$dir/claude' '$keys'"
    elif [ "$kind" = joiner ]; then
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 260 -y 40 "FM_TEST_CLAUDE_DROP_JOINER=1 '$dir/claude' '$keys'"
    elif [ "$kind" = same-shell ]; then
      # shellcheck disable=SC2016 # The pane's Bash expands its own positional arguments.
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 260 -y 40 bash -c '
        set -m
        FM_TEST_CLAUDE_READY="$2.original" FM_TEST_CLAUDE_EXIT_ON_ENTER=1 "$1" "$2"
        FM_TEST_CLAUDE_START_BUSY=1 FM_TEST_CLAUDE_READY="$2.successor" "$1" "$2.new"
        :
      ' _ "$dir/claude" "$keys"
    elif [ "$kind" = held ]; then
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -x 260 -y 40 "FM_TEST_CLAUDE_SWALLOW_ENTER=1 '$dir/claude' '$keys'"
    else
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$kind" -n supervisor -x 260 -y 40 "'$dir/claude' '$keys'"
    fi
    sleep 0.5
    pane=$(PATH="$dir/bin:$PATH" tmux display-message -p -t "$kind:" '#{pane_id}')
    FM_SUPERVISOR_BINDING=$(PATH="$dir/bin:$PATH" tmux display-message -p -t "$pane" '#{pane_id}:#{pid}:#{start_time}')
    if [ "$kind" = missing-pane ]; then original_binding=$FM_SUPERVISOR_BINDING; fi
    if [ "$kind" = draft ]; then
      PATH="$dir/bin:$PATH" tmux send-keys -t "$pane" -l 'half-typed captain note'
      sleep 0.3
      : > "$keys"
    fi
    rm -f "$state/.subsuper-escalations"
    event="event $kind: done: PR 1"
    target=$pane
    if [ "$kind" = empty ]; then
      event=$'done: PR 1\tmerged'
    elif [ "$kind" = joiner ]; then
      event='done: 👩‍💻'
    elif [ "$kind" = missing-pane ]; then
      target=%99999
    fi
    escalate_add "$state" "$event"
    afk_enter "$state"
    if [ "$kind" = unconfirmed ]; then
      # shellcheck disable=SC2030,SC2031 # This subshell sets its own endpoint.
      export FM_TEST_BLIND_KEYS="$keys" FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET="$target"
      printf '%s\n' "$(( $(_now) - 60 ))" > "$state/.subsuper-escalations.since"
      PATH="$dir/bin:$PATH" FM_INJECT_CONFIRM_RETRIES=1 FM_ESCALATE_BATCH_SECS=99999 \
        FM_MAX_DEFER_SECS=1 housekeeping "$state"
      unset FM_TEST_BLIND_KEYS
      assert_contains "$(cat "$LOG")" 'inject delivery unconfirmed after Enter' 'max-defer did not report uncertainty'
      assert_not_contains "$(cat "$LOG")" 'max-defer flush succeeded' 'max-defer reported unconfirmed delivery as confirmed'
      assert_present "$state/.subsuper-inject-wedged" 'max-defer did not alarm for the original age of the retained batch'
      check_unconfirmed_digest "$dir/bin" "$state" "$keys" "$event"
      continue
    fi
    if [ "$kind" = held ] || [ "$kind" = respawned ]; then
      rm -f "$state/.subsuper-escalations.unconfirmed"
      : > "$LOG"
      # shellcheck disable=SC2030,SC2031 # This subshell sets its own endpoint.
      export FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET="$target"
      if [ "$kind" = held ]; then
        PATH="$dir/bin:$PATH" FM_TEST_BLIND_KEYS="$keys" FM_INJECT_CONFIRM_RETRIES=1 \
          FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" && fail 'a swallowed, unreadable Enter was confirmed'
        check_held_digest "$dir/bin" "$state" "$keys" "$event"
      else
        original_process=$(PATH="$dir/bin:$PATH" tmux display-message -p -t "$pane" '#{pane_id}:#{pane_pid}')
        PATH="$dir/bin:$PATH" FM_TEST_WAIT_FOR_SUCCESSOR="$keys.successor" \
          FM_TEST_RESPAWN_AFTER_ENTER="env FM_TEST_CLAUDE_START_BUSY=1 FM_TEST_CLAUDE_READY='$keys.successor' '$dir/claude' '$dir/respawned-new.keys'" \
          FM_INJECT_CONFIRM_RETRIES=1 FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
          && fail 'an empty composer in a replacement process confirmed the digest'
        live_process=$(PATH="$dir/bin:$PATH" tmux display-message -p -t "$pane" '#{pane_id}:#{pane_pid}')
        [ "${live_process%%:*}" = "${original_process%%:*}" ] && [ "$live_process" != "$original_process" ] \
          || fail 'precondition: the pane was not replaced under the same pane ID'
        assert_contains "$(cat "$LOG")" 'inject delivery unconfirmed after Enter' 'the reused pane ID was not reported as unconfirmed'
        assert_contains "$(cat "$state/.subsuper-escalations")" "$event" 'the digest was retired on a reused pane ID'
        [ -s "$state/.subsuper-escalations.unconfirmed" ] || fail 'the reused pane ID did not record the unconfirmed digest'
      fi
      unset FM_SUPERVISOR_BACKEND FM_SUPERVISOR_TARGET
      continue
    fi
    if [ "$kind" = same-shell ] || [ "$kind" = stalled ] || [ "$kind" = repeat-limit ]; then
      rm -f "$state/.subsuper-escalations.unconfirmed"
      export FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET="$target"
      rc=0
      case "$kind" in
        same-shell)
          original_process=$(PATH="$dir/bin:$PATH" tmux display-message -p -t "$pane" '#{pane_id}:#{pane_pid}')
          PATH="$dir/bin:$PATH" FM_TEST_WAIT_FOR_SUCCESSOR="$keys.successor" FM_INJECT_CONFIRM_RETRIES=1 \
            escalate_flush "$state" || rc=$?
          live_process=$(PATH="$dir/bin:$PATH" tmux display-message -p -t "$pane" '#{pane_id}:#{pane_pid}')
          [ "$live_process" = "$original_process" ] && [ -s "$keys.original" ] && [ -s "$keys.successor" ] \
            && [ "$(cat "$keys.original")" != "$(cat "$keys.successor")" ] \
            || fail 'the foreground process never changed under the original pane shell'
          ;;
        stalled)
          PATH="$dir/bin:$PATH" FM_TEST_STALL_IDENTITY_KEYS="$keys" FM_INJECT_CONFIRM_RETRIES=1 \
            escalate_flush "$state" || rc=$?
          assert_present "$keys.stalled" 'the post-Enter tmux identity read did not stall'
          ;;
        repeat-limit)
          PATH="$dir/bin:$PATH" FM_TEST_BLIND_KEYS="$keys" FM_INJECT_CONFIRM_RETRIES=1 \
            escalate_flush "$state" || rc=$?
          expect_code 2 "$rc" 'first blind submit should remain unconfirmed'
          wait_for_claude_fixture_idle "$dir/bin"
          rc=0
          PATH="$dir/bin:$PATH" FM_TEST_BLIND_KEYS="$keys" FM_TEST_BLIND_ENTER_COUNT=2 FM_INJECT_CONFIRM_RETRIES=1 \
            escalate_flush "$state" || rc=$?
          if (PATH="$dir/bin:$PATH" escalate_flush "$state"); then fail 'the retry limit allowed a third submit'; fi
          [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" = 2 ] || fail 'expected only the original Enter and one re-delivery'
          ;;
      esac
      expect_code 2 "$rc" "$kind must leave delivery unconfirmed"
      assert_contains "$(cat "$state/.subsuper-escalations")" "$event" "$kind lost the buffered event"
      if [ "$kind" = repeat-limit ]; then
        local next_event='done: new wake after an exhausted batch' first_append
        wait_for_claude_fixture_idle "$dir/bin"
        first_append=$(( $(_now) - 60 ))
        printf '%s\n' "$first_append" > "$state/.subsuper-escalations.since"
        escalate_add "$state" "$next_event" 57
        rc=0
        PATH="$dir/bin:$PATH" FM_TEST_BLIND_KEYS="$keys" FM_TEST_BLIND_ENTER_COUNT=3 FM_INJECT_CONFIRM_RETRIES=1 \
          escalate_flush "$state" || rc=$?
        expect_code 2 "$rc" 'the new wake must make its own initial submission'
        wait_for_claude_fixture_idle "$dir/bin"
        PATH="$dir/bin:$PATH" FM_ESCALATE_BATCH_SECS=999 FM_MAX_DEFER_SECS=1 housekeeping "$state"
        assert_present "$state/.subsuper-inject-wedged" 'the exhausted batch lost its max-defer alarm'
        assert_contains "$(fm_afk_escalation_text < "$state/.subsuper-escalations")" "$event" 'the newer delivery dropped the exhausted batch'
        assert_not_contains "$(cat "$state/.subsuper-escalations")" "$next_event" 'the new wake did not complete its own re-delivery'
        [ "$(cat "$state/.subsuper-escalations.since")" = "$first_append" ] || fail 'newer delivery reset the age of the exhausted batch'
        [ "$(tr '\r' '\n' < "$keys" | grep -Fc "$event")" = 2 ] || fail 'a later digest retyped the exhausted batch'
        [ "$(tr '\r' '\n' < "$keys" | grep -Fc "$next_event")" = 2 ] || fail 'the new wake did not get its own retry allowance'
      fi
      unset FM_SUPERVISOR_BACKEND FM_SUPERVISOR_TARGET
      continue
    fi
    out=$(PATH="$dir/bin:$PATH" FM_DAEMON_PRIMARY_HARNESS=opencode CLAUDECODE=1 FM_SUPERVISOR_BACKEND=tmux \
      FM_SUPERVISOR_TARGET="$target" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" 2>&1) || true
    case "$kind" in
      empty)
        grep -F $'\xe2\x81\xa3FIRSTMATE_OP: v1 away-supervisor:' "$keys" >/dev/null \
          || fail "Claude primary did not receive the marker-prefixed digest: $out"
        assert_contains "$(cat "$keys")" 'done: PR 1 merged' 'the delivered digest did not render the tab as a space'
        [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" = 1 ] || fail 'Claude primary digest should submit with exactly one Enter'
        [ ! -s "$state/.subsuper-escalations" ] || fail 'a delivered Claude digest stayed buffered'
        ;;
      edited)
        assert_contains "$(PATH="$dir/bin:$PATH" tmux capture-pane -pt "$pane")" 'XIRSTMATE_OP:' 'the visible edit was not rendered'
        [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" = 0 ] || fail 'Enter submitted a visibly edited digest'
        [ -s "$state/.subsuper-escalations" ] || fail 'the visibly edited digest was not kept buffered'
        ;;
      joiner)
        assert_contains "$(PATH="$dir/bin:$PATH" tmux capture-pane -pt "$pane")" '👩💻' 'the joiner change was not rendered'
        [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" = 0 ] || fail 'Enter submitted a digest whose emoji joiner was changed'
        ;;
      dialog-after-typing)
        grep -F 'away-supervisor' "$keys" >/dev/null || fail "the digest was never typed: $out"
        [ "$(tr -cd '\r' < "$keys" | wc -c | tr -d ' ')" = 0 ] || fail 'an Enter reached the exit confirmation opened after typing'
        [ -s "$state/.subsuper-escalations" ] || fail 'the withheld digest was not kept buffered'
        ;;
      unidentified)
        [ ! -s "$keys" ] || fail 'an unidentified supervisor received input'
        [ -s "$state/.subsuper-escalations" ] || fail 'the unidentified supervisor lost the digest'
        assert_contains "$(cat "$LOG")" 'verify FM_SUPERVISOR_TARGET' 'the harness refusal had no actionable log'
        ;;
      *)
        [ ! -s "$keys" ] || fail "Claude primary $kind received input: $(cat "$keys")"
        [ -s "$state/.subsuper-escalations" ] || fail "Claude primary $kind lost the buffered digest"
        ;;
    esac
  done
  pass 'inject_msg: Claude submits when the marker is invisible and withholds Enter on visible changes'

  keys="$dir/pinned.keys"
  : > "$keys"
  : > "$dir/other.keys"
  export FM_TEST_TMUX_SERVER="$socket-replacement"
  PATH="$dir/bin:$PATH" tmux new-session -d -s pinned -n supervisor -x 260 -y 40 \
    "'$dir/claude' '$keys'" || fail 'could not create the supervisor fixture'
  live_binding=$(PATH="$dir/bin:$PATH" tmux display-message -p -t pinned:supervisor '#{pane_id}:#{pid}:#{start_time}')
  [ "${original_binding%%:*}" = "${live_binding%%:*}" ] && [ "$original_binding" != "$live_binding" ] \
    || fail 'replacement tmux server did not reuse the old pane ID'
  rm -f "$state/.subsuper-escalations"
  escalate_add "$state" 'digest for the original server'
  if PATH="$dir/bin:$PATH" FM_SUPERVISOR_TARGET="${live_binding%%:*}" FM_SUPERVISOR_BINDING="$original_binding" \
    FM_SUPERVISOR_BACKEND=tmux escalate_flush "$state"; then
    fail 'the replacement server accepted a digest bound to the original server'
  fi
  PATH="$dir/bin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=tmux \
    FM_SUPERVISOR_TARGET="${live_binding%%:*}" FM_SUPERVISOR_BINDING="$original_binding" \
    FM_ESCALATE_BATCH_SECS=0 "$DAEMON" > "$dir/replacement.out" 2>&1 &
  daemon_pid=$!
  rc=0
  wait_for_exit "$daemon_pid" || rc=$?
  daemon_pid=''
  expect_code 1 "$rc" 'detached tmux startup with a reused pane ID'
  [ ! -s "$keys" ] && [ ! -e "$state/.supervise-daemon.pid" ] \
    || fail 'replacement tmux server received input or published readiness'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'digest for the original server' 'the refused digest was lost'
  pass 'tmux refuses a reused pane ID from a replacement server'
  target=$(PATH="$dir/bin:$PATH" tmux display-message -p -t pinned:supervisor '#{window_id}')
  rm -f "$state/.subsuper-escalations" "$state/.subsuper-escalations.unconfirmed"
  escalate_add "$state" 'first digest for the supervisor'
  PATH="$dir/bin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_SUPERVISOR_BACKEND=tmux \
    FM_SUPERVISOR_TARGET="$target" FM_ESCALATE_BATCH_SECS=0 FM_HOUSEKEEPING_TICK=0 \
    FM_POLL=1 FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 "$DAEMON" > "$dir/pinned.out" 2>&1 &
  daemon_pid=$!
  for ((i=0; i<120; i++)); do
    [ -s "$keys" ] && [ ! -s "$state/.subsuper-escalations" ] && break
    sleep 0.1
  done
  [ "$i" -lt 120 ] || fail "the daemon did not deliver the first digest: $(cat "$dir/pinned.out")"
  other_pane=$(PATH="$dir/bin:$PATH" tmux split-window -dP -F '#{pane_id}' -t pinned:supervisor \
    "'$dir/claude' '$dir/other.keys'") || fail 'could not create a second supervisor-window pane'
  PATH="$dir/bin:$PATH" tmux select-pane -t "$other_pane" || fail 'could not move focus to the second pane'
  escalate_add "$state" 'second digest after switching focus'
  for ((i=0; i<120; i++)); do
    [ ! -s "$state/.subsuper-escalations" ] && break
    sleep 0.1
  done
  [ "$i" -lt 120 ] || fail "the daemon did not deliver the second digest: $(cat "$dir/pinned.out")"
  assert_contains "$(cat "$keys")" 'second digest after switching focus' 'the digest left the startup pane'
  [ ! -s "$dir/other.keys" ] || fail 'the newly focused pane received a supervisor digest'
  pass 'tmux supervisor digests stay on the startup pane across focus changes'
)

test_herdr_claude_flush_retains_only_pre_enter_deferrals() (
  # shellcheck source=bin/fm-supervise-daemon.sh
  . "$DAEMON"
  fm_backend_source herdr || fail 'could not load the Herdr fixture adapter'
  local dir state LOG rc=0 daemon_pid='' i attempt
  dir=$(make_supercase herdr-claude-flush)
  state="$dir/state"
  LOG="$dir/daemon.log"
  ln -s "$(command -v sleep)" "$dir/claude"
  "$dir/claude" 120 &
  export FM_TEST_HERDR_AGENT_PID=$!
  trap 'if [ -n "$daemon_pid" ]; then kill "$daemon_pid" 2>/dev/null || true; wait_for_exit "$daemon_pid" 100 || true; fi
    kill "$FM_TEST_HERDR_AGENT_PID" 2>/dev/null || true' EXIT
  # shellcheck disable=SC2031 # This subshell sets its own endpoint.
  export FM_TEST_HERDR_FIXTURE="$dir" FM_SUPERVISOR_BACKEND=herdr FM_SUPERVISOR_TARGET=away-fixture:p1
  local FM_SUPERVISOR_BINDING=term-p1
  export FM_INJECT_CONFIRM_RETRIES=1 FM_INJECT_CONFIRM_SLEEP=0 FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
fixture=$FM_TEST_HERDR_FIXTURE
case "$1 $2" in
  'status --json') printf '%s\n' '{"server":{"running":true}}' ;;
  'pane get')
    terminal=term-p1
    if [ "${FM_TEST_HERDR_STALL_WRITE_CHECK:-}" = 1 ] && [ -e "$fixture/guard-checked" ]; then
      if [ -e "$fixture/guard-bound" ]; then
        : > "$fixture/identity-stalled"
        sleep 20
      fi
      : > "$fixture/guard-bound"
    fi
    if [ -e "$fixture/replacement" ]; then
      terminal=term-replacement
      if [ -e "$fixture/delay-verification" ]; then
        : > "$fixture/verifying-target"
        for ((poll=0; poll<100; poll++)); do
          [ -e "$fixture/finish-verification" ] && break
          sleep 0.05
        done
      fi
    fi
    printf '{"result":{"pane":{"pane_id":"p1","terminal_id":"%s"}}}\n' "$terminal" ;;
  'pane process-info')
    [ "$3:$4" = --pane:p1 ] || exit 1
    if [ "${FM_TEST_HERDR_REPLACE:-}" = foreground ]; then : > "$fixture/replacement"; fi
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"p1","foreground_processes":[{"pid":%s}]}}}\n' \
      "$FM_TEST_HERDR_AGENT_PID" ;;
  'pane read')
    text=$(cat "$fixture/draft" 2>/dev/null || true)
    if [ -n "$text" ] && [ "${FM_TEST_HERDR_STALL_WRITE_CHECK:-}" = 1 ]; then
      : > "$fixture/guard-checked"
    fi
    printf '────────────────────────\n❯ %s\n────────────────────────\n' "$text" ;;
  'pane send-text')
    printf '%s' "$4" > "$fixture/draft"
    printf '%s' "$4" >> "$fixture/keys" ;;
  'pane send-keys')
    [ "$4" = enter ] || exit 1
    printf '\r' >> "$fixture/keys"
    if [ "${FM_TEST_HERDR_BLOCK_AFTER_ENTER:-0}" = 1 ]; then
      : > "$fixture/popup-blocked"
      exit 0
    fi
    if [ "${FM_TEST_HERDR_SWALLOW:-0}" = 1 ]; then
      [ "${FM_TEST_HERDR_CLEAR_DRAFT:-0}" != 1 ] || : > "$fixture/draft"
      exit 0
    fi
    : > "$fixture/draft"
    : > "$fixture/entered" ;;
  'agent get')
    status=idle
    if [ "${FM_TEST_HERDR_READBACK:-}" = busy ] && [ ! -f "$fixture/busy-status-stalled" ]; then
      : > "$fixture/busy-status-stalled"
      sleep 3
    fi
    if [ -f "$fixture/popup-blocked" ]; then
      status=blocked
    elif [ -f "$fixture/entered" ]; then
      rm -f "$fixture/entered"
      if [ "${FM_TEST_HERDR_READBACK:-}" = after ]; then
        : > "$fixture/readback-pending"
        sleep 8
      fi
      status=working
    elif [ -s "$fixture/draft" ] && [ "${FM_TEST_HERDR_READBACK:-}" = before ]; then
      sleep 8
    elif [ -s "$fixture/draft" ] && [ "${FM_TEST_HERDR_REPLACE:-}" = before-enter ]; then
      : > "$fixture/replacement"
    elif [ -s "$fixture/draft" ] && [ "${FM_TEST_HERDR_BLOCK_AFTER_TYPING:-}" = 1 ]; then
      : > "$fixture/permission-prompt"
      status=blocked
    fi
    printf '{"result":{"agent":{"agent":"claude","agent_status":"%s"}}}\n' "$status" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/fakebin/herdr"
  afk_enter "$state"
  escalate_add "$state" 'done: private digest'
  rc=0
  PATH="$dir/fakebin:$PATH" FM_COMPOSER_CLAUDE_READ_MS=600 FM_TEST_HERDR_READBACK=busy escalate_flush "$state" || rc=$?
  expect_code 1 "$rc" 'a stalled Herdr busy read must defer while the composer is empty'
  assert_present "$dir/busy-status-stalled" 'the native busy read never stalled'
  assert_absent "$dir/keys" 'the Herdr daemon wrote input after its busy check timed out'
  cmp -s "$state/.subsuper-escalations" <(printf 'done: private digest\n') || fail 'the timed-out busy check lost the batch'
  if PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_REPLACE=foreground escalate_flush "$state"; then
    fail 'foreground detection authorized writing to a replacement terminal'
  fi
  assert_absent "$dir/keys" 'digest was typed into a replacement terminal'
  rm "$dir/replacement"
  if PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_REPLACE=before-enter escalate_flush "$state"; then
    fail 'a replacement terminal confirmed delivery'
  fi
  assert_contains "$(cat "$dir/keys")" 'private digest' 'pane replacement did not occur after typing'
  [ -z "$(tr -cd '\r' < "$dir/keys")" ] || fail 'replacement terminal received Enter'
  assert_contains "$(cat "$LOG")" 'Enter was withheld' 'timed native read did not report the terminal change'
  rm "$dir/replacement" "$dir/draft" "$dir/keys"
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the original terminal could not receive the buffered digest'
  : > "$dir/keys"
  pass 'Herdr guards foreground detection and pre-Enter readback against terminal replacement'

  escalate_add "$state" "done: withheld event"
  if PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_READBACK=before escalate_flush "$state"; then
    fail 'Herdr status failure before Enter should defer'
  fi
  assert_contains "$(cat "$dir/keys")" 'withheld event' 'the pre-Enter fixture never typed the digest'
  [ -z "$(tr -cd '\r' < "$dir/keys")" ] || fail 'Herdr received Enter after the pre-Enter status failure'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'withheld event' 'the pre-Enter deferral lost the batch'
  : > "$dir/draft"
  : > "$dir/keys"
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the deferred Herdr digest did not retry'
  : > "$dir/keys"
  escalate_add "$state" "done: uncertain Herdr event"
  PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_READBACK=after escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'an unconfirmed Herdr Enter should report a distinct consumed outcome'
  assert_contains "$(cat "$LOG")" 'inject delivery unconfirmed after Enter' 'uncertain delivery was not logged'
  check_unconfirmed_digest "$dir/fakebin" "$state" "$dir/keys" 'uncertain Herdr event'
  pass 'Herdr keeps a pre-Enter deferral and re-delivers an unconfirmed submission once under the may-repeat header'

  : > "$dir/keys"
  escalate_add "$state" 'done: ambiguous Herdr readback'
  (
    fm_backend_herdr_wait_for_working() { printf 'idle'; }
    fm_composer_submit_state() { printf 'pending-unproven'; }
    rc=0
    PATH="$dir/fakebin:$PATH" escalate_flush "$state" || rc=$?
    expect_code 2 "$rc" 'Herdr exhausted its retries after Enter without confirmation'
  ) || exit 1
  rm -f "$dir/entered"
  check_unconfirmed_digest "$dir/fakebin" "$state" "$dir/keys" 'ambiguous Herdr readback'
  pass 'Herdr retry exhaustion keeps an ambiguous post-Enter digest for marked re-delivery'

  escalate_add "$state" 'done: identity read stalls before Enter'
  : > "$dir/keys"
  if PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_STALL_WRITE_CHECK=1 escalate_flush "$state"; then
    fail 'a stalled Herdr write-time identity read confirmed delivery'
  fi
  assert_present "$dir/identity-stalled" 'the Herdr key identity check never stalled'
  assert_contains "$(cat "$dir/keys")" 'identity read stalls before Enter' 'the Herdr identity test never typed'
  [ -z "$(tr -cd '\r' < "$dir/keys")" ] || fail 'Herdr received Enter after the write-time timeout'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'identity read stalls before Enter' 'the timeout lost the batch'
  : > "$dir/draft"

  : > "$dir/keys"
  (
    fm_daemon_target_harness() { printf 'cursor'; }
    if PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_BLOCK_AFTER_TYPING=1 escalate_flush "$state"; then
      fail 'away delivery accepted Cursor on Herdr'
    fi
  ) || exit 1
  [ ! -s "$dir/keys" ] || fail 'the unsupported Cursor supervisor received terminal input'

  (
    fm_daemon_target_harness() { printf 'opencode'; }
    if PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_BLOCK_AFTER_TYPING=1 escalate_flush "$state"; then
      fail 'a non-Claude away submit answered a permission prompt'
    fi
  ) || exit 1
  assert_present "$dir/permission-prompt" 'the permission status was never presented after typing'
  [ -z "$(tr -cd '\r' < "$dir/keys")" ] || fail 'an away Enter reached Herdr after it reported blocked'
  : > "$dir/draft"
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the buffered digest did not submit after the operator cleared the prompt'
  : > "$dir/keys"

  escalate_add "$state" 'done: waiting for esc interrupt'
  rc=0
  PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_SWALLOW=1 FM_BUSY_REGEX='esc interrupt' escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'the swallowed Herdr draft cannot prove delivery with a busy hint'
  [ "$(tr -cd '\r' < "$dir/keys" | wc -c | tr -d ' ')" = 1 ] || fail 'the Herdr fixture did not receive one Enter'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'waiting for esc interrupt' 'the swallowed Herdr digest was retired'
  : > "$dir/draft"
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the buffered Herdr digest did not re-deliver'
  pass 'a swallowed Herdr digest cannot acknowledge itself with a busy hint'

  : > "$dir/keys"
  escalate_add "$state" 'done: operator cleared the Herdr draft'
  rc=0
  PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_SWALLOW=1 FM_TEST_HERDR_CLEAR_DRAFT=1 \
    escalate_flush "$state" || rc=$?
  expect_code 2 "$rc" 'a cleared Herdr composer without a native turn remains unconfirmed'
  [ ! -s "$dir/draft" ] && [ ! -e "$dir/entered" ] || fail 'the fixture did not clear the unsubmitted draft'
  cmp -s "$state/.subsuper-escalations" <(printf 'done: operator cleared the Herdr draft\n') \
    || fail 'clearing the Herdr draft lost the buffered event'
  check_unconfirmed_digest "$dir/fakebin" "$state" "$dir/keys" 'operator cleared the Herdr draft'
  pass 'Herdr requires a native turn to confirm a cleared draft'

  : > "$dir/keys"
  escalate_add "$state" 'done: popup swallowed the away Enter'
  for attempt in 1 2; do
    rc=0
    PATH="$dir/fakebin:$PATH" FM_TEST_HERDR_BLOCK_AFTER_ENTER=1 FM_INJECT_CONFIRM_RETRIES=3 \
      escalate_flush "$state" || rc=$?
    expect_code 2 "$rc" 'a Herdr permission prompt after a swallowed Enter is unconfirmed'
    assert_present "$dir/popup-blocked" 'no permission prompt followed the swallowed Enter'
    [ "$(tr -cd '\r' < "$dir/keys" | wc -c | tr -d ' ')" = "$attempt" ] || fail 'a retry reached a Herdr permission prompt'
    assert_contains "$(cat "$state/.subsuper-escalations")" 'popup swallowed the away Enter' 'blocked status retired the unsent digest'
    rm "$dir/popup-blocked"
  done
  PATH="$dir/fakebin:$PATH" escalate_flush "$state" || fail 'the recovered Herdr draft did not submit'
  [ "$(tr '\r' '\n' < "$dir/keys" | grep -Fc 'popup swallowed the away Enter')" = 1 ] || fail 'recovery retyped the held Herdr draft'
  pass 'Herdr requires more than blocked status to confirm a fresh or Enter-only submission'

  queue_check() {
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append check "$2" "check: $2"' \
      _ "$ROOT/bin/fm-wake-lib.sh" "$1"
  }
  start_herdr_daemon() {
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_TEST_HERDR_READBACK="${1:-}" \
      FM_ESCALATE_BATCH_SECS=0 FM_MAX_DEFER_SECS=0 FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$DAEMON" >> "$dir/daemon.out" 2>&1 &
    daemon_pid=$!
  }
  : > "$dir/keys"
  escalate_add "$state" 'digest bound before the detached child starts'
  : > "$dir/replacement"
  : > "$dir/delay-verification"
  export FM_SUPERVISOR_BINDING
  start_herdr_daemon
  for ((i=0; i<50; i++)); do
    [ ! -e "$dir/verifying-target" ] || break
    sleep 0.1
  done
  [ "$i" -lt 50 ] || fail 'the detached child never checked its supervisor binding'
  [ -s "$state/.supervise-daemon.lock/pid" ] && [ ! -e "$state/.supervise-daemon.pid" ] \
    || fail 'the daemon published readiness during target verification'
  : > "$dir/finish-verification"
  rc=0
  wait_for_exit "$daemon_pid" || rc=$?
  daemon_pid=''
  expect_code 1 "$rc" 'detached Herdr startup with a reused pane ID'
  [ ! -s "$dir/keys" ] || fail 'a replacement Herdr terminal received the digest'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'digest bound before the detached child starts' 'failed startup lost the digest'
  rm -f "$dir/replacement" "$state/.subsuper-escalations" "$state/.subsuper-escalations.since"
  pass 'detached Herdr startup verifies its original terminal identity'

  rm -f "$dir/readback-pending"
  queue_check term-during-readback || fail 'could not queue the shutdown fixture wake'
  start_herdr_daemon after
  for ((i=0; i<150; i++)); do
    [ ! -e "$dir/readback-pending" ] || break
    sleep 0.1
  done
  [ "$i" -lt 150 ] || fail "the daemon did not reach the post-Enter readback: $(cat "$dir/daemon.out")"
  kill -TERM "$daemon_pid" || fail 'could not stop the daemon during readback'
  wait_for_exit "$daemon_pid" 140 || fail 'the daemon did not finish its shutdown'
  daemon_pid=''
  unset FM_SUPERVISOR_BINDING
  [ ! -s "$state/.wake-queue" ] || fail 'the submitted check wake was left replayable at shutdown'
  assert_contains "$(cat "$state/.subsuper-escalations")" 'check: term-during-readback' 'shutdown retired the unconfirmed batch'

  queue_check following-restart || fail 'could not queue the post-restart wake'
  FM_HOUSEKEEPING_TICK=1 start_herdr_daemon
  for ((i=0; i<150; i++)); do
    [ "$(tr -cd '\r' < "$dir/keys" | wc -c | tr -d ' ')" -ge 3 ] && break
    sleep 0.1
  done
  [ "$i" -lt 150 ] || fail "the restarted daemon did not submit the next wake: $(cat "$dir/daemon.out")"
  assert_contains "$(tr '\r' '\n' < "$dir/keys" | sed -n '3p')" 'check: following-restart' 'restart did not deliver the new wake'
  [ "$(tr '\r' '\n' < "$dir/keys" | grep -Fc 'check: term-during-readback')" -eq 2 ] \
    || fail 'the unconfirmed wake was not re-delivered exactly once after restart'
  assert_contains "$(tr '\r' '\n' < "$dir/keys" | sed -n '2p')" 'Previous digest delivery unconfirmed, may repeat:' \
    'the restart re-delivery did not carry the may-repeat header'
  assert_contains "$(tr '\r' '\n' < "$dir/keys" | sed -n '2p')" 'check: term-during-readback' 'restart did not re-deliver the earlier batch'
  assert_not_contains "$(tr '\r' '\n' < "$dir/keys" | sed -n '3p')" 'Previous digest delivery unconfirmed, may repeat:' \
    'the post-restart wake inherited the retry warning'
  pass 'shutdown during readback keeps the unconfirmed wake for one marked re-delivery after restart'
)

test_afk_start_refuses_when_flag_cannot_be_written
test_afk_start_ignores_stale_pidfile_without_lock
test_afk_start_reclaims_stale_daemon_lock_reused_pid
test_daemon_state_root_uses_fm_home
test_classify_routine_signal_self
test_classify_terminal_signal_escalates
test_classify_check_and_unknown_escalate
test_stale_transient_self_records_marker
test_stale_diagnostic_wedge_survives_busy_housekeeping
test_enriched_wedge_under_declared_wait_uses_pause_cadence
test_stale_terminal_escalates
test_stale_actionable_wait_escalates_and_keeps_pause_cadence
test_stale_paused_classifies_pause
test_stale_captain_held_classifies_pause
test_handle_wake_paused_records_pause_marker
test_named_endpoint_loss_preserves_the_live_tasks_tracking
(test_unnamed_endpoint_loss_leaves_replacement_tracking) || exit 1
(test_queued_stale_uses_verified_owner_at_drain_time) || exit 1
(test_away_stale_wake_surfaces_when_shared_owner_is_unreadable) || exit 1
(test_queued_stale_surfaces_after_owner_relaunches_elsewhere) || exit 1
(test_shared_pane_cleanup_preserves_live_owners_watcher_markers) || exit 1
(test_zellij_scoped_owner_wins_over_colliding_legacy_title) || exit 1
(test_inbox_alerts_keep_the_original_task_after_pane_reuse) || exit 1
(test_remote_route_does_not_shadow_zellij_inbox_alerts) || exit 1
(test_tmux_inbox_alerts_follow_declared_wait) || exit 1
(test_queued_herdr_blocked_alert_surfaces_after_pane_reuse) || exit 1
(test_queued_wedge_survives_replacement_pause) || exit 1
(test_enriched_wedge_keeps_the_verified_owners_blocker) || exit 1
(test_away_stale_wake_judges_the_pane_owner_on_a_shared_pane) || exit 1
(test_away_stale_recheck_judges_the_marked_record_on_a_shared_pane) || exit 1
(test_away_rechecks_leave_aliased_timers_alone) || exit 1
test_handle_wake_paused_signal_records_pause_marker
test_handle_wake_terminal_signal_clears_pause_tracking
test_housekeeping_migrates_watcher_pause_marker
test_housekeeping_migrates_watcher_unpaused_marker_to_clear
test_housekeeping_seeds_pause_marker_from_status
test_housekeeping_persistent_stale_escalates
test_housekeeping_resumed_stale_cleared
test_housekeeping_paused_resurfaces_and_resets
test_housekeeping_captain_held_resurfaces_and_resets
test_housekeeping_paused_resumed_cleared
test_housekeeping_busy_declared_wait_matures_its_window
test_housekeeping_declared_time_controls_pause_recheck
test_housekeeping_paused_unpaused_cleared
test_housekeeping_captain_held_resolved_cleared
test_housekeeping_stale_marker_transitions_to_pause
test_housekeeping_captain_held_stale_marker_transitions_to_pause
test_housekeeping_pause_marker_transitions_to_clear
test_housekeeping_herdr_persistent_stale_resolves_meta
test_housekeeping_herdr_idle_busy_record_clears_stale
test_housekeeping_herdr_resumed_stale_cleared
test_housekeeping_orca_persistent_stale_resolves_terminal
test_escalate_batches_into_one_digest
test_escalate_batch_age_uses_first_append
test_heartbeat_scan_dedup
test_handle_wake_routes_self_and_escalate
test_needs_decision_queued_row_escalates_once_as_the_decision
test_captain_held_decision_owned_row_is_self_handled
test_inject_skip_forces_self
test_is_wake_reason_distinguishes_status_stdout
test_terminal_stale_escalate_leaves_no_marker
test_signal_escalate_marks_seen_no_catchall_refire
test_collapse_newlines_pure
test_afk_absent_daemon_does_not_inject
test_busy_guard_defers_when_supervisor_busy
test_marker_detection
test_afk_turn_exemption
test_should_exit_afk_when_afk_inactive
test_strip_injection_marker
test_pane_input_pending_detects_partial_input
test_pane_input_pending_blank_defers_strict
test_pane_input_pending_requires_proven_empty_prompt
test_tmux_composer_state_bare_shell_is_unknown
test_tmux_composer_state_bordered_and_agent_rows_are_empty
test_tmux_composer_state_requires_matching_box_borders
test_pane_input_pending_preserves_bright_placeholder_like_draft
test_classify_signal_dedup_against_scan
test_classify_signal_skips_turn_end_markers
test_classify_signal_survives_a_later_routine_append
test_classification_commits_its_captured_endpoint
test_stale_masked_event_escalates_at_captured_endpoint
test_stale_read_failure_surfaces_without_advancing_seen
test_recreated_status_rejects_captured_identity
test_unverifiable_identity_surfaces_without_marker
test_status_read_failure_surfaces_without_advancing_seen
test_catchall_advances_routine_then_surfaces_append
test_escalation_buffer_failure_retains_wake_and_position
test_catchall_buffer_failure_preserves_position
test_durable_wake_failure_retains_entire_batch
test_ack_failure_does_not_replay_or_block_escalations || exit 1
test_interrupted_flush_preserves_the_original_digest || exit 1
test_unconfirmed_retry_excludes_new_wake || exit 1
test_wake_dedup_keeps_event_text_private || exit 1
test_away_delivery_artifacts_are_private || exit 1
test_failed_buffer_replace_cannot_replay_a_digest || exit 1
test_missing_status_stale_is_acknowledged_without_diagnostic
test_transient_unreadable_signal_recovers_without_advancing
test_permission_recovery_reclassifies_catchall_status
test_permanent_classification_failure_is_reported_and_acknowledged
test_catchall_scan_surfaces_a_masked_event
test_stale_wake_dedup_against_signal
test_afk_nonterminal_working_merged_keeps_wedge_aging
test_afk_genuine_done_still_terminal_stale
test_pane_input_pending_bordered_idle_not_pending
test_pane_input_pending_bordered_with_text_is_pending
test_submit_ack_confirms_on_bordered_empty_composer
test_submit_ack_reports_pending_on_persistent_swallow
test_max_defer_empty_swallow_types_once_and_alarms
test_stalled_tmux_read_preserves_submit_outcome || exit 1
test_stalled_tmux_submit_busy_read_ends_the_attempt || exit 1
test_confirmed_retry_preserves_exact_overlapping_rows || exit 1
test_away_tmux_draft_cannot_confirm_delivery || exit 1
test_away_tmux_cleared_draft_stays_unconfirmed || exit 1
test_away_tmux_submits_ascii_digest_to_boxed_composer || exit 1
test_away_tmux_waits_for_busy_footer_after_enter || exit 1
test_away_tmux_no_write_preserves_retry || exit 1
test_max_defer_flushes_empty_idle_pane
test_max_defer_pending_composer_alarms_without_typing
test_normal_flush_clears_stale_wedge_marker
test_below_max_defer_does_nothing
test_max_defer_afk_inactive_does_not_flush_or_alarm
test_wedge_alarm_library_mode_defaults_to_discard
test_wake_helpers_replace_inherited_notifier_override
test_wedge_alarm_discard_seam_fires_nothing
test_wedge_alarm_direct_notifiers_honor_discard_seam
test_wedge_alarm_osascript_channel_selected
test_wedge_alarm_herdr_channel_selected
test_wedge_alarm_command_channel_receives_summary
test_wedge_alarm_command_failure_hides_configured_command
test_wedge_alarm_unknown_channel_hides_configured_directive
test_wedge_alarm_off_disables_active_alert_regardless_of_position
test_wedge_alarm_auto_darwin_selects_osascript
test_wedge_alarm_auto_non_darwin_has_no_os_channel
test_wedge_alarm_config_file_multi_channel
test_wedge_alarm_failing_channel_degrades_gracefully
test_wedge_alarm_hung_channel_times_out_and_falls_through
test_wedge_alarm_backgrounded_command_times_out_and_reaps_descendant
test_wedge_alarm_hung_override_times_out_and_falls_through
test_wedge_alarm_shutdown_stops_active_notifier_group
test_inject_wedge_alarm_fires_active_alert_on_non_tmux_backend
test_wedge_alarm_report_is_private || exit 1
test_inject_wedge_alarm_throttles_when_marker_cannot_be_written
test_fm_send_reports_delivered_unconfirmed_submit
test_fm_send_exits_nonzero_on_initial_send_failure
test_fm_send_exits_nonzero_on_unproven_submit
test_discover_supervisor_backend_precedence
test_supervisor_verification_has_one_deadline || exit 1
test_discover_supervisor_target_herdr
test_daemon_herdr_reused_supervisor_pane
test_pane_is_busy_herdr_native_busy_state
test_primary_busy_guard_is_harness_scoped
test_pane_is_busy_uses_supplied_tmux_harness
test_pane_input_pending_herdr_dispatch
test_inject_msg_herdr_busy_guard_defers
test_inject_msg_herdr_composer_guard_defers
test_inject_msg_herdr_pane_gone_defers
test_inject_msg_herdr_submits_through_backend_dispatch
test_inject_msg_defers_on_dead_shell_unknown
test_inject_msg_defers_on_unrecognized_composer_state
test_inject_msg_claude_primary_requires_composer_proof || exit 1
test_herdr_claude_flush_retains_only_pre_enter_deferrals
