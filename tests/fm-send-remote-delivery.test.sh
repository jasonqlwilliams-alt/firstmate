#!/usr/bin/env bash
# fm-send remote-secondmate delivery: the remote inbox leg.
#
# A remote steer is delivered by durable record, never by typing its payload:
# fm-send crosses fm-on.sh to the host-local leg (fm-remote-secondmate-control.sh
# cmd_send), which writes the message idempotently into the remote home's
# steering inbox and rings the remote doorbell best-effort. These tests drive
# the real fm-send + fm-on executables with a stubbed ssh transport that
# EXECUTES the real host-local leg against a seeded remote-home fixture (the
# FM_SSH_BIN seam tests/fm-on.test.sh proves preserves exit status), and pin:
#   1. A remote text steer lands as a durable record in the remote home's
#      steering inbox, marker and corr token in the body, exits 0, and marks
#      the pending-reply expectation delivered at enqueue; a failed doorbell
#      never fails the send.
#   2. Re-running the identical leg is idempotent: an ambiguous transport
#      (executed remotely, then ssh exit 255) makes fm-send retry the same
#      leg once, and the remote inbox holds exactly ONE record afterwards.
#   3. A remote --resolve-key answer closes its decision at enqueue.
#   4. A remote harness-native "/..." steer also rides the inbox: the deleted
#      remote typed-payload plane is gone for every remote text.
#   5. A real remote failure still fails loudly with the remote leg's own
#      stderr and discards the undelivered expectation.
#   6. The deleted exit-3-as-delivered remap is GONE: a nonzero remote leg
#      status is a failure, never reported as delivered.
#   7. Pure transport loss (ssh 255 twice, nothing executed) fails with
#      resend-safe guidance - the deleted "do not resend" trap is gone - and
#      preserves the marked expectation for the record that may have landed.
#   8. A LOCAL typed-plane send (an explicit backend target or harness-native
#      slash) keeps its exit-3 delivered-unconfirmed contract, never closes a
#      --resolve-key decision unconfirmed, and keeps a marked expectation
#      armed.
set -u
unset FM_STATE_OVERRIDE

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$ROOT/bin/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-marker-lib.sh
. "$ROOT/bin/fm-marker-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"

SEND="$ROOT/bin/fm-send.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-send-remote-delivery)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Stub tmux for the local typed-plane legs: logs literal typed text to
# FM_SEND_LOG. The default composer reads empty (clean submit);
# FM_FAKE_TMUX_PENDING=1 keeps a proven pending composer with no busy footer,
# so the real submit core exhausts its Enter budget and reports the pending
# verdict. The ssh stub counts invocations, logs the wire line, and either
# fails with FM_FAKE_SSH_RC (emitting FM_FAKE_SSH_STDERR as the remote
# stderr), or decodes the entrypoint argv and executes the REAL host-local
# command against the decoded remote home - with FM_FAKE_SSH_AMBIGUOUS=1
# reporting ssh exit 255 after that execution (completion unknown, but the
# remote leg actually ran).
make_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
claude_submit=${FM_FAKE_CLAUDE_SUBMIT:-}
case "${1:-}" in
  send-keys)
    shift
    literal=0
    target=
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) target=$2; shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ -n "$claude_submit" ]; then
      case "$target" in sess:fm-lsm|%1) ;; *) exit 1 ;; esac
    fi
    if [ "$literal" = 1 ]; then
      printf '%s' "${1:-}" >> "$FM_SEND_LOG"
    elif [ -n "$claude_submit" ]; then
      printf '%s\n' "${1:-}" >> "$FM_SEND_LOG.keys"
    fi
    exit 0 ;;
  display-message)
    if fm_fake_tmux_submit_format "${*: -1}"; then exit 0; fi
    case "${*: -1}" in
      '#{cursor_y}') printf '1\n'; exit 0 ;;
      '#{pane_id}') printf '%%1\n'; exit 0 ;;
    esac
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -n "$claude_submit" ]; then
      case " $* " in
        *' -t %1 '*|*' -t @3 '*|*' -t sess:fm-lsm '*) ;;
        *) exit 1 ;;
      esac
      composer=$(cat "$FM_SEND_LOG")
      case "$claude_submit" in
        cleared|wrapped)
          if [ -s "$FM_SEND_LOG.keys" ]; then
            if [ -e "$FM_SEND_LOG.redraw" ]; then
              composer=
            else
              : > "$FM_SEND_LOG.redraw"
            fi
          fi
          ;;
      esac
      if [ "$claude_submit" = wrapped ] && [ -n "$composer" ]; then
        printf '────────────────────────\n❯\302\240\033[1m%s\033[0m\n  %s\n────────────────────────\n' \
          "${composer% + *}" "+ ${composer##* + }"
      else
        printf '────────────────────────\n❯ %s\n────────────────────────\n' "$composer"
      fi
      exit 0
    fi
    if [ "${FM_FAKE_TMUX_PENDING:-0}" = 1 ]; then
      printf '╭────────────╮\n│ > steer    │\n╰────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) case "$*" in *window_id*) printf '@1 sess:win\n@2 sess:fm-t2\n@3 sess:fm-lsm\n' | fm_fake_tmux_window_ids "$@" ;; esac; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  fm_fake_tmux_submit_ps "$fb"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  0.3|0.4|1.2) exit 0 ;;
  *) exec /bin/sleep "$@" ;;
esac
SH
  chmod +x "$fb/sleep"
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
count=$(cat "$FM_SSH_COUNT" 2>/dev/null || echo 0)
count=$((count + 1))
printf '%s\n' "$count" > "$FM_SSH_COUNT"
printf '%s\n' "$*" >> "$FM_SSH_LOG"
if [ -n "${FM_FAKE_SSH_HANG:-}" ]; then
  # A busy remote lane: the transport attempt never returns on its own.
  /bin/sleep "$FM_FAKE_SSH_HANG"
  exit 255
fi
if [ "${FM_FAKE_SSH_AFTER_AMBIGUOUS_RC:-0}" -ne 0 ] && [ "$count" -gt 1 ]; then
  exit "$FM_FAKE_SSH_AFTER_AMBIGUOUS_RC"
fi
if [ "${FM_FAKE_SSH_RC:-0}" -ne 0 ]; then
  [ -z "${FM_FAKE_SSH_STDERR:-}" ] || printf '%s\n' "$FM_FAKE_SSH_STDERR" >&2
  exit "${FM_FAKE_SSH_RC}"
fi
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2  # host, fm-remote-entrypoint.sh
home_b64=$3
argv_b64=$4
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$home_b64")
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$argv_b64")
cmd=${rargs[0]}
legacy_send=${FM_FAKE_SSH_LEGACY_SEND:-}
if [ -n "$legacy_send" ] && [ "$cmd:${rargs[1]}" = fm-remote-secondmate-control.sh:send ]; then
  [ "$legacy_send:$count" != after-loss:1 ] || exit 255
  if [ "${#rargs[@]}" -gt 5 ] || [ "$legacy_send" = refusing ]; then
    cat <<'USAGE'
Host-local lifecycle control for the remote secondmate home selected by fm-on.

Usage:
  fm-remote-secondmate-control.sh route <id>
  fm-remote-secondmate-control.sh send <id> <message> [fire-and-forget]
  fm-remote-secondmate-control.sh key <id> <key>
USAGE
    exit 2
  fi
fi
rc=0
env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" \
  "$FM_REMOTE_CODE_ROOT/bin/$cmd" "${rargs[@]:1}" || rc=$?
if [ "${FM_FAKE_SSH_AMBIGUOUS:-0}" = 1 ] \
  || { [ "${FM_FAKE_SSH_AFTER_AMBIGUOUS_RC:-0}" -ne 0 ] && [ "$count" -eq 1 ]; }; then
  exit 255
fi
exit "$rc"
SH
  chmod +x "$fb/fake-ssh"
  printf '%s\n' "$fb"
}

setup_home() {  # <name> -> echoes a fresh home dir with an empty state/
  local home="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$home/state"
  printf '%s\n' "$home"
}

# A seeded remote secondmate home the executed host-local leg validates and
# writes into: identity marker, Firstmate-checkout shape, and a parent-route
# endpoint record on Herdr in the dedicated fm-remote session.
setup_remote_secondmate_home() {  # <name> -> echoes remote home dir
  local rh="$TMP_ROOT/$1-rhome"
  mkdir -p "$rh/state/parent-route" "$rh/bin"
  printf 'rsm\n' > "$rh/.fm-secondmate-home"
  printf '# remote secondmate home fixture\n' > "$rh/AGENTS.md"
  fm_write_meta "$rh/state/parent-route/rsm.meta" \
    "window=fm-remote:p1" \
    "worktree=-" \
    "project=-" \
    "backend=herdr" \
    "endpoint_task_id=rsm" \
    "harness=claude" \
    "herdr_session=fm-remote" \
    "herdr_workspace_id=w1" \
    "herdr_tab_id=t1" \
    "herdr_pane_id=p1"
  printf '%s\n' "$rh"
}

# A parent home with a remote-secondmate task meta plus the registry row
# fm-on.sh resolves the ssh route from, pointing at <remote-home>.
setup_remote_parent_home() {  # <name> <remote-home> -> echoes home dir
  local home
  home=$(setup_home "$1")
  mkdir -p "$home/data"
  fm_write_meta "$home/state/rsm.meta" \
    "window=fm-remote:p1" \
    "endpoint_task_id=rsm" \
    "harness=claude" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "remote_host=remote-mac" \
    "remote_root=/remote/root" \
    "remote_backend=herdr" \
    "remote_herdr_session=fm-remote" \
    "remote_target=fm-remote:p1"
  cat > "$home/data/secondmates.md" <<EOF
- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $2; scope: remote testing; projects: alpha; added 2026-08-02)
EOF
  printf '%s\n' "$home"
}

remote_inbox_records() {  # <remote-home>
  find "$1/state/parent-route/rsm.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null
}

# The single non-dot pending-reply record in <home>, or empty.
pending_record() {  # <home>
  find "$1/state/pending-replies" -maxdepth 1 -type f ! -name '.*' 2>/dev/null | head -1
}

drain_out() {  # <home>
  FM_STATE_OVERRIDE="$1/state" "$DRAIN" 2>/dev/null
}

send_env() {  # <fakebin> <parent-home> <ssh-log> [extra env...] -- <cmd...>
  local fb=$1 home=$2 ssh_log=$3
  shift 3
  env PATH="$fb:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$fb/fake-ssh" FM_SSH_LOG="$ssh_log" \
    FM_SSH_COUNT="$ssh_log.count" FM_REMOTE_CODE_ROOT="$ROOT" \
    "$@"
}

test_remote_steer_lands_in_remote_inbox() {
  local dir fb ssh_log home rhome rc err rec recs body pend
  dir="$TMP_ROOT/remote-inbox"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-inbox)
  home=$(setup_remote_parent_home remote-inbox "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  expect_code 0 "$rc" "a durably recorded remote steer must exit 0: $err"
  assert_grep 'fm-remote-entrypoint.sh' "$ssh_log" "the steer should cross the remote transport"
  recs=$(remote_inbox_records "$rhome")
  [ -n "$recs" ] || fail "the steer must land as a record in the remote steering inbox"
  rec=$(printf '%s\n' "$recs" | head -1)
  body=$(cat "$rec")
  case "$body" in
    *"please rename the metric"*) : ;;
    *) fail "the remote record must carry the steer text: $body" ;;
  esac
  printf '%s' "$body" | grep -Eq 'corr=[a-f0-9]{16}' \
    || fail "the remote record must carry the marked request's corr token: $body"
  case "$body" in
    *"$FM_FROMFIRST_MARK"*) : ;;
    *) fail "the remote record must carry the from-firstmate marker: $body" ;;
  esac
  # The doorbell could not reach the fixture pane (no herdr CLI here); that
  # never fails the send, and the notice still names the durable record.
  assert_contains "$err" "durably recorded" \
    "a failed doorbell must be reported as a notice on a durably sent steer"
  assert_not_contains "$err" "error:" "a durably recorded steer must not carry an error report"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "the marked remote steer must keep its pending-reply expectation"
  [ -n "$(grep '^delivered_epoch=' "$pend" | cut -d= -f2-)" ] \
    || fail "a recorded remote steer must mark the expectation delivered at enqueue: $(cat "$pend")"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = awaiting_report ] \
    || fail "the delivered expectation must await its report: $(cat "$pend")"
  pass "fm-send remote: a text steer lands as a durable remote inbox record and exits 0 at enqueue"
}

test_remote_send_uses_legacy_wire_after_usage_refusal() {
  local mode dir fb home rhome ssh_log rc out recs pend corr
  local -a args
  for mode in reply after-loss refusing unwritable; do
    dir="$TMP_ROOT/remote-legacy-$mode"; mkdir -p "$dir"
    fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"
    rhome=$(setup_remote_secondmate_home "legacy-$mode")
    home=$(setup_remote_parent_home "legacy-$mode" "$rhome")
    if [ "$mode" = unwritable ]; then
      : > "$rhome/state/parent-route/rsm.inbox"
    fi
    args=(rsm)
    [ "$mode" != after-loss ] || args+=(--fire-and-forget 0123456789abcdef)
    rc=0
    out=$(send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_LEGACY_SEND="$mode" \
      "$SEND" "${args[@]}" 'steer during upgrade' 2>&1) || rc=$?
    recs=$(remote_inbox_records "$rhome")
    pend=$(pending_record "$home")
    if [ "$mode" = unwritable ]; then
      expect_code 1 "$rc" "a legacy retry with an unwritable inbox must fail: $out"
      assert_contains "$out" 'steering-inbox record could not be written' 'the legacy retry did not attempt enqueue'
      [ "$(cat "$ssh_log.count")" = 2 ] || fail 'a rejected enqueue retried after the legacy attempt'
      [ -z "$pend" ] || fail 'the rejected enqueue retained a pending reply'
      continue
    fi
    if [ "$mode" = refusing ]; then
      expect_code 1 "$rc" "a second usage refusal must stay a failure: $out"
      [ "$(cat "$ssh_log.count")" = 2 ] || fail 'a second usage refusal must stop the compatibility retry'
      [ -z "$recs" ] || fail 'the usage refusal unexpectedly enqueued a steer'
      [ -z "$pend" ] || fail 'the definitive usage refusal retained a fresh pending reply'
      continue
    fi
    expect_code 0 "$rc" "a legacy remote should enqueue its steer during upgrade: $out"
    [ -f "$recs" ] || fail 'the legacy send must create exactly one record'
    assert_grep 'steer during upgrade' "$recs" 'the compatibility retry altered the steer'
    if [ "$mode" = reply ]; then
      [ "$(cat "$ssh_log.count")" = 2 ] || fail 'the usage refusal must cause exactly one retry'
      corr=${pend##*/}
      assert_grep "corr=$corr" "$recs" 'the remote steer lost the parent correlation'
      [ -n "$(fm_pending_reply_get "$pend" delivered_epoch)" ] || fail 'the parent did not confirm legacy delivery'
    else
      [ "$(cat "$ssh_log.count")" = 3 ] || fail 'the transport retry did not also handle the legacy usage refusal'
      grep -Fxq 'delivery=fire-and-forget' "$recs" || fail 'the compatibility retry lost the delivery mode'
      assert_grep 'delivery=0123456789abcdef' "$recs" 'the compatibility retry lost the delivery ID'
      [ -z "$pend" ] || fail 'the compatibility retry armed a fire-and-forget expectation'
    fi
  done
  pass 'fm-send remote: legacy wire fallback preserves delivery, its IDs, and the pending reply'
}

test_remote_rerun_is_idempotent() {
  local dir fb ssh_log home rhome rc err count pend corr expected_cmd arg quoted rec ssh_before resend_cmd
  dir="$TMP_ROOT/remote-idem"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-idem)
  home=$(setup_remote_parent_home remote-idem "$rhome")

  # Ambiguous transport: the remote leg executes for real, then ssh reports
  # 255 (completion unknown). fm-send retries the identical leg once; the
  # idempotent remote write must land both executions on the same record.
  rc=0
  (
    cd "$TMP_ROOT" || exit 1
    send_env "$fb" "${home#"$TMP_ROOT/"}" "$ssh_log" FM_FAKE_SSH_AMBIGUOUS=1 \
      "$SEND" rsm "please rename the metric"
  ) >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a twice-lost transport must not claim confirmed delivery"
  [ "$(cat "$ssh_log.count")" = 2 ] \
    || fail "fm-send must retry the identical remote leg exactly once after ssh 255, got $(cat "$ssh_log.count") attempts"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] \
    || fail "re-running the remote leg must dedup onto one record, found $count:"$'\n'"$(remote_inbox_records "$rhome")"
  assert_contains "$err" "Only the correlation-reusing resend below is idempotent" \
    "an unconfirmed remote steer must limit resend safety to correlation reuse"
  assert_not_contains "$err" "do not resend" \
    "the deleted do-not-resend trap must be gone for an unconfirmed remote steer"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "an unconfirmed remote steer must preserve its expectation for the record that may have landed"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "the preserved expectation must record unknown delivery: $(cat "$pend")"
  corr=$(fm_pending_reply_get "$pend" corr_id)
  printf -v quoted '%q' "$home"
  expected_cmd="FM_HOME=$quoted FM_PENDING_REPLY_EXISTING_CORR=$corr"
  for arg in "$SEND" rsm "please rename the metric"; do
    printf -v quoted '%q' "$arg"
    expected_cmd="$expected_cmd $quoted"
  done
  assert_contains "$err" "$expected_cmd" \
    "double transport loss must print the exact correlation-reusing resend command"

  # A delivered record escalated for a missed report is genuinely stale: the
  # request reached the mate, so the same correlation must never be resent.
  fm_pending_reply_set "$pend" delivered_epoch 4242 \
    || fail "could not mark the fixture expectation delivered"
  fm_pending_reply_set "$pend" phase escalated \
    || fail "could not advance the delivered expectation to the escalated fixture phase"
  ssh_before=$(cat "$ssh_log.count")
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" rsm "please rename the metric" >"$dir/stale-resend.out" 2>"$dir/stale-resend.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an explicitly requested non-reusable correlation must fail closed"
  assert_contains "$(cat "$dir/stale-resend.err")" "refusing to mint a replacement correlation" \
    "a stale explicit correlation must explain that no replacement was minted"
  [ "$(cat "$ssh_log.count")" = "$ssh_before" ] \
    || fail "a stale explicit correlation reached the remote transport"
  [ "$(find "$home/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a stale explicit correlation minted a replacement expectation"
  [ "$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')" = 1 ] \
    || fail "a stale explicit correlation created another remote record"
  # The watcher escalates an unknown delivery as soon as it sees it, so the
  # printed resend routinely meets an escalated but still undelivered record;
  # that record stays the owner's to resend under the same correlation.
  fm_pending_reply_set "$pend" delivered_epoch "" \
    || fail "could not restore the undelivered fixture expectation"
  [ "$(fm_pending_reply_get "$pend" phase)" = escalated ] \
    || fail "the undelivered fixture expectation must remain escalated before the resend"

  resend_cmd=$(tail -1 "$dir/err")
  rc=0
  (
    unset FM_HOME
    env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_SEND_SETTLE=0 \
      FM_SSH_BIN="$fb/fake-ssh" FM_SSH_LOG="$ssh_log" \
      FM_SSH_COUNT="$ssh_log.count" FM_REMOTE_CODE_ROOT="$ROOT" \
      bash -c "$resend_cmd"
  ) >"$dir/resend.out" 2>"$dir/resend.err" || rc=$?
  expect_code 0 "$rc" "the printed correlation-reusing resend must succeed without an inherited FM_HOME"
  count=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "the correlation-reusing resend must leave exactly one remote record, found $count"
  rec=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | head -1)
  grep -F "corr=$corr" "$rec" >/dev/null \
    || fail "the deduplicated remote record did not preserve correlation $corr"
  [ -n "$(fm_pending_reply_get "$pend" delivered_epoch)" ] \
    || fail "the successful resend did not confirm pending-reply delivery: $(cat "$pend")"
  [ "$(fm_pending_reply_get "$pend" phase)" = awaiting_report ] \
    || fail "the successful resend did not restore awaiting_report: $(cat "$pend")"
  pass "fm-send remote: the printed correlation-reusing resend deduplicates onto the same record"
}

test_remote_retry_failure_preserves_ambiguous_expectation() {
  local dir fb ssh_log home rhome rc err pend
  dir="$TMP_ROOT/remote-ambiguous-then-fail"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-ambiguous-then-fail)
  home=$(setup_remote_parent_home remote-ambiguous-then-fail "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_AFTER_AMBIGUOUS_RC=1 \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a failed retry after unknown completion must not claim delivery"
  assert_contains "$err" "first transport attempt had unknown completion" \
    "the final error must retain the first attempt's ambiguous completion"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "an ambiguous first attempt must preserve its expectation when the retry fails"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "the ambiguous expectation must remain delivery_unknown after a failed retry: $(cat "$pend")"
  [ "$(remote_inbox_records "$rhome" | grep -c . || true)" = 1 ] \
    || fail "the first attempt's durable record must remain the sole remote record"
  pass "fm-send remote: a failed retry cannot erase an earlier ambiguous delivery"
}

test_remote_fire_and_forget_never_arms_reply_recovery() {
  local dir fb ssh_log home rhome rc count delivery action
  dir="$TMP_ROOT/remote-fire-and-forget"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-fire-and-forget)
  home=$(setup_remote_parent_home remote-fire-and-forget "$rhome")
  delivery=0123456789abcdef

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_AFTER_AMBIGUOUS_RC=1 \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/out" 2>"$dir/err" || rc=$?
  expect_code 3 "$rc" "an ambiguous fire-and-forget delivery must report unconfirmed"
  [ "$(find "$home/state/pending-replies" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')" = 0 ] \
    || fail "fire-and-forget delivery created a pending-reply expectation"
  count=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "the ambiguous fire-and-forget delivery did not land exactly once"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    fm_task_inbox_due_action "$rhome/state/parent-route" rsm)
  [ "$action" = quiet ] || fail "the remote fire-and-forget record armed inbox escalation: $action"

  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/retry.out" 2>"$dir/retry.err" \
    || fail "the fire-and-forget retry failed"
  count=$(find "$rhome/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "the same fire-and-forget delivery id created a duplicate remote record"
  grep -F "delivery=$delivery" "$(remote_inbox_records "$rhome" | head -1)" >/dev/null \
    || fail "the remote record omitted its fire-and-forget delivery identity"
  pass "fm-send remote: fire-and-forget delivery is idempotent without reply recovery"
}

test_remote_send_revalidates_after_retirement_lock() {
  local dir rhome meta lock ready release rc sender_pid holder_pid
  dir="$TMP_ROOT/remote-retire-race"; mkdir -p "$dir"
  rhome=$(setup_remote_secondmate_home remote-retire-race)
  meta="$rhome/state/parent-route/rsm.meta"
  lock="$rhome/state/parent-route/.meta-rsm.lock"
  ready="$dir/lock-ready"
  release="$dir/release-lock"
  FM_STATE_OVERRIDE="$rhome/state/parent-route" bash -c '
    . "$1"
    fm_task_inbox_lock_acquire "$2" || exit 91
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    rm -f "$5"
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$lock" "$ready" "$release" "$meta" &
  holder_pid=$!
  while [ ! -e "$ready" ]; do kill -0 "$holder_pid" 2>/dev/null || fail "metadata-lock holder exited early"; sleep 0.05; done

  rc=0
  env FM_HOME="$rhome" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-remote-secondmate-control.sh" send rsm "retirement-race steer" \
    >"$dir/out" 2>"$dir/err" &
  sender_pid=$!
  sleep 0.2
  : > "$release"
  wait "$sender_pid" || rc=$?
  wait "$holder_pid" || fail "metadata-lock holder failed"
  [ "$rc" -ne 0 ] || fail "a send must not enqueue after endpoint retirement won the metadata lock"
  [ -z "$(remote_inbox_records "$rhome")" ] \
    || fail "a send re-created an orphan inbox after endpoint retirement"
  pass "remote control: send revalidates endpoint ownership under the metadata lock"
}

test_remote_send_revalidates_parent_route_after_retirement_lock() {
  local dir fb ssh_log home rhome meta lock ready release rc sender_pid holder_pid
  dir="$TMP_ROOT/remote-parent-retire-race"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-parent-retire-race)
  home=$(setup_remote_parent_home remote-parent-retire-race "$rhome")
  meta="$home/state/rsm.meta"
  lock="$home/state/.meta-rsm.lock"
  ready="$dir/lock-ready"
  release="$dir/release-lock"
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_task_inbox_lock_acquire "$2" || exit 91
    : > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    rm -f "$5"
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$lock" "$ready" "$release" "$meta" &
  holder_pid=$!
  while [ ! -e "$ready" ]; do kill -0 "$holder_pid" 2>/dev/null || fail "parent metadata-lock holder exited early"; sleep 0.05; done

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm "parent-retirement-race steer" >"$dir/out" 2>"$dir/err" &
  sender_pid=$!
  sleep 0.2
  : > "$release"
  wait "$sender_pid" || rc=$?
  wait "$holder_pid" || fail "parent metadata-lock holder failed"
  [ "$rc" -ne 0 ] || fail "a remote send must not enqueue after parent retirement won the metadata lock"
  [ -z "$(remote_inbox_records "$rhome")" ] \
    || fail "a remote send enqueued after its parent route retired"
  [ -z "$(pending_record "$home")" ] \
    || fail "a parent-route retirement failure left a created pending expectation"
  pass "fm-send remote: enqueue revalidates the parent route under its metadata lock"
}

test_remote_expected_host_revalidates_final_route() {
  local dir fb ssh_log home rhome rc err count
  dir="$TMP_ROOT/remote-expected-host"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-expected-host)
  home=$(setup_remote_parent_home remote-expected-host "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    FM_SEND_EXPECTED_SPAWN_GEN="" FM_SEND_EXPECTED_REMOTE_HOST=remote-mac \
    "$SEND" rsm --fire-and-forget 1111111111111111 "matching expected host" \
    >"$dir/match.out" 2>"$dir/match.err" || rc=$?
  expect_code 0 "$rc" "a matching expected remote host must allow delivery"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "a matching expected remote host did not deliver exactly once"

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    FM_SEND_EXPECTED_SPAWN_GEN="" FM_SEND_EXPECTED_REMOTE_HOST=retired-mac \
    "$SEND" rsm --fire-and-forget 2222222222222222 "stale expected host" \
    >"$dir/mismatch.out" 2>"$dir/mismatch.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "a mismatched expected remote host reported delivery"
  err=$(cat "$dir/mismatch.err")
  assert_contains "$err" "retired or changed route" \
    "a mismatched expected remote host did not report the route replacement: $err"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "a mismatched expected remote host reached the remote inbox"
  pass "fm-send remote: expected host is enforced by final route validation"
}

test_remote_resolve_key_closes_at_enqueue() {
  local dir fb ssh_log home rhome rc out
  dir="$TMP_ROOT/remote-key"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-key)
  home=$(setup_remote_parent_home remote-key "$rhome")
  printf 'needs-decision [key=upgrade-window]: tonight or the weekend\n' > "$home/state/rsm.status"

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm --resolve-key upgrade-window "the weekend, freeze Friday" >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "a durably recorded remote answer must exit 0"
  grep -F 'resolved [key=upgrade-window]: answered: the weekend, freeze Friday' "$home/state/rsm.status" >/dev/null \
    || fail "a recorded remote answer must close the decision at enqueue: $(cat "$home/state/rsm.status")"
  out=$(drain_out "$home")
  if printf '%s' "$out" | grep -F 'OPEN DECISIONS' >/dev/null; then
    fail "the answered decision still lists as open after a recorded remote answer: $out"
  fi
  grep -rqF 'the weekend, freeze Friday' "$rhome/state/parent-route/rsm.inbox" \
    || fail "the remote answer must land in the remote steering inbox"
  pass "fm-send remote: a --resolve-key answer closes its decision at enqueue"
}

test_remote_slash_rides_inbox() {
  local dir fb ssh_log home rhome rc recs
  dir="$TMP_ROOT/remote-slash"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-slash)
  home=$(setup_remote_parent_home remote-slash "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm "/audit the ledger" >/dev/null 2>"$dir/err" || rc=$?
  expect_code 0 "$rc" "a remote harness-native steer must ride the inbox and exit 0"
  recs=$(remote_inbox_records "$rhome")
  [ -n "$recs" ] || fail "a remote '/' steer must land in the remote steering inbox, not a typed plane"
  grep -rqF '/audit the ledger' "$rhome/state/parent-route/rsm.inbox" \
    || fail "the remote record must carry the harness-native text verbatim"
  pass "fm-send remote: every remote text, harness-native included, rides the inbox"
}

test_remote_real_failure_still_fails() {
  local dir fb ssh_log home rhome rc err
  dir="$TMP_ROOT/remote-fail"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-fail)
  home=$(setup_remote_parent_home remote-fail "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=2 \
    FM_FAKE_SSH_STDERR='error: remote secondmate rsm endpoint metadata is invalid; refusing access until it is explicitly migrated' \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a genuinely failed remote send must exit nonzero"
  assert_contains "$err" "steer not sent to remote secondmate rsm" \
    "a real remote failure must still report a real error"
  assert_contains "$err" "endpoint metadata is invalid" \
    "a real remote failure must surface the remote leg's own stderr"
  [ -z "$(pending_record "$home")" ] \
    || fail "a failed send must discard its undelivered expectation"
  [ "$(cat "$ssh_log.count")" = 1 ] || fail 'exit 2 alone must not trigger the legacy retry'
  [ -z "$(remote_inbox_records "$rhome")" ] \
    || fail "a refused remote leg must leave no inbox record"
  pass "fm-send remote: a real remote failure still fails loudly with the remote diagnostics"
}

test_remote_exit3_no_longer_delivered() {
  local dir fb ssh_log home rhome rc err
  dir="$TMP_ROOT/remote-exit3"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-exit3)
  home=$(setup_remote_parent_home remote-exit3 "$rhome")

  # The typed-plane remote transport remapped a leg exit 3 to "delivered with
  # confirmation pending". That transport is deleted: any nonzero remote leg
  # status is a failure, never a delivery claim.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=3 \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "a nonzero remote leg must no longer be remapped to delivered"
  assert_not_contains "$err" "delivered to remote secondmate" \
    "the deleted exit-3-as-delivered remap must be gone"
  assert_contains "$err" "steer not sent to remote secondmate rsm" \
    "a failed remote leg must report the steer as not sent"
  [ -z "$(pending_record "$home")" ] \
    || fail "a failed remote leg must discard its undelivered expectation"
  pass "fm-send remote: exit 3 from the remote leg is a failure, never a delivery claim"
}

test_remote_transport_loss_preserves_expectation() {
  local dir fb ssh_log home rhome rc err pend
  dir="$TMP_ROOT/remote-255"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-255)
  home=$(setup_remote_parent_home remote-255 "$rhome")

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_RC=255 \
    "$SEND" rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -ne 0 ] || fail "an unknown-completion transport loss must exit nonzero"
  [ "$(cat "$ssh_log.count")" = 2 ] \
    || fail "fm-send must retry the identical remote leg once on ssh 255, got $(cat "$ssh_log.count") attempts"
  assert_contains "$err" "Only the correlation-reusing resend below is idempotent" \
    "transport loss must print the supported safe resend boundary"
  assert_not_contains "$err" "do not resend" \
    "the deleted do-not-resend trap must be gone for transport loss"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "transport loss must preserve the expectation for reconciliation"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "transport loss must move the expectation to delivery_unknown: $(cat "$pend")"
  pass "fm-send remote: ssh 255 fails with resend-safe guidance and preserves the expectation"
}

test_remote_send_budget_bounds_busy_lane() {
  local dir fb ssh_log home rhome rc err began elapsed count pend delivery corr ssh_before
  dir="$TMP_ROOT/remote-budget"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); ssh_log="$dir/ssh.log"; : > "$ssh_log"
  rhome=$(setup_remote_secondmate_home remote-budget)
  home=$(setup_remote_parent_home remote-budget "$rhome")
  delivery=aaaabbbbccccdddd

  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_SEND_REMOTE_BUDGET=invalid \
    "$SEND" rsm --key Enter >"$dir/key-invalid.out" 2>"$dir/key-invalid.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid remote key budget must fail"
  assert_contains "$(cat "$dir/key-invalid.err")" "must be a positive integer" \
    "an invalid remote key budget must explain its validation failure"
  [ ! -f "$ssh_log.count" ] || fail "an invalid remote key budget reached the transport"

  began=$(date +%s)
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_HANG=60 FM_SEND_REMOTE_BUDGET=2 \
    "$SEND" rsm --key Enter >"$dir/key.out" 2>"$dir/key.err" || rc=$?
  elapsed=$(( $(date +%s) - began ))
  expect_code 1 "$rc" "a bounded remote key must preserve the existing failure contract"
  [ "$elapsed" -le 15 ] || fail "the bounded remote key waited ${elapsed}s behind the busy lane"
  assert_contains "$(cat "$dir/key.err")" "completion may be unknown" \
    "a bounded remote key failure must preserve its existing diagnostic"
  [ "$(cat "$ssh_log.count")" = 1 ] \
    || fail "a bounded remote key must make exactly one transport attempt"
  printf '0\n' > "$ssh_log.count"

  # T5: a fire-and-forget send to a mate behind a busy lane returns its
  # unconfirmed result within its own budget instead of waiting the lane out.
  began=$(date +%s)
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_HANG=60 FM_SEND_REMOTE_BUDGET=2 \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/out" 2>"$dir/err" || rc=$?
  elapsed=$(( $(date +%s) - began ))
  err=$(cat "$dir/err")
  expect_code 3 "$rc" "a budget-bounded fire-and-forget send must report unconfirmed: $err"
  [ "$elapsed" -le 15 ] || fail "the bounded send waited ${elapsed}s behind the busy lane"
  assert_contains "$err" "delivery-id=$delivery" \
    "the bounded unconfirmed result must name the reusable delivery id"
  [ "$(cat "$ssh_log.count")" = 1 ] \
    || fail "a budget hit must not retry into the same busy lane, got $(cat "$ssh_log.count") attempts"

  # A retry with the same delivery id against the recovered lane dedups onto
  # the same remote record.
  send_env "$fb" "$home" "$ssh_log" \
    "$SEND" rsm --fire-and-forget "$delivery" "reconcile your own books" \
    >"$dir/retry.out" 2>"$dir/retry.err" \
    || fail "the same-delivery-id retry after the budget hit failed"
  count=$(remote_inbox_records "$rhome" | grep -c . || true)
  [ "$count" = 1 ] || fail "the same-delivery-id retry did not dedup onto one record, found $count"

  # A reply-bearing send names the budget and prints the correlation-reusing
  # resend command, with the expectation preserved as delivery-unknown.
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_FAKE_SSH_HANG=60 FM_SEND_REMOTE_BUDGET=2 \
    "$SEND" rsm "please rename the metric" >"$dir/reply.out" 2>"$dir/reply.err" || rc=$?
  err=$(cat "$dir/reply.err")
  [ "$rc" -ne 0 ] || fail "a budget-bounded reply-bearing send must not claim confirmed delivery"
  assert_contains "$err" "within its 2s budget" \
    "the budget-bounded failure must name the budget that bounded it"
  assert_contains "$err" "Only the correlation-reusing resend below is idempotent" \
    "the budget-bounded failure must print the supported safe resend boundary"
  pend=$(pending_record "$home")
  [ -n "$pend" ] || fail "a budget-bounded reply-bearing send must preserve its expectation"
  [ "$(grep '^phase=' "$pend" | tail -1 | cut -d= -f2-)" = delivery_unknown ] \
    || fail "the preserved expectation must record unknown delivery: $(cat "$pend")"

  # Invalid transport configuration fails before a correlation-reusing resend
  # mutates the preserved expectation or reaches the transport.
  corr=$(fm_pending_reply_get "$pend" corr_id)
  cp "$pend" "$dir/pending-before-invalid-budget"
  ssh_before=$(cat "$ssh_log.count")
  rc=0
  send_env "$fb" "$home" "$ssh_log" FM_SEND_REMOTE_BUDGET=invalid \
    FM_PENDING_REPLY_EXISTING_CORR="$corr" \
    "$SEND" rsm "please rename the metric" >"$dir/invalid.out" 2>"$dir/invalid.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid remote budget must fail the resend"
  assert_contains "$(cat "$dir/invalid.err")" "must be a positive integer" \
    "an invalid remote budget must explain its validation failure"
  [ "$(cat "$ssh_log.count")" = "$ssh_before" ] \
    || fail "an invalid remote budget reached the remote transport"
  cmp -s "$dir/pending-before-invalid-budget" "$pend" \
    || fail "an invalid remote budget mutated the reusable pending expectation: $(cat "$pend")"
  pass "fm-send remote: the remote leg is budget-bounded and stays idempotent across the bound"
}

test_local_inbox_enqueues_with_lifecycle_lock_held() (
  local dir fb home log lock out invocation
  dir="$TMP_ROOT/local-inbox-held"
  fb=$(make_stubs "$dir")
  home=$(setup_home local-inbox-held)
  log="$dir/keys"
  lock="$home/state/.control-lsm.lock"
  fm_write_meta "$home/state/lsm.meta" \
    "window=sess:fm-lsm" "harness=claude" "kind=secondmate" "mode=secondmate" "home=$home/sm"
  fm_lock_try_acquire "$lock" || fail 'could not hold the lifecycle lock'
  trap 'fm_lock_release "$lock"' EXIT
  send_local() {
    env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_SEND_LOG="$log" FM_FAKE_CLAUDE_SUBMIT=cleared "$SEND" "$@"
  }
  out=$(send_local lsm 'retain this prose steer' 2>&1) || fail "locked prose steer failed: $out"
  assert_contains "$out" 'durably recorded' 'the blocked doorbell hid successful delivery'
  send_local lsm --fire-and-forget 0123456789abcdef '/queued without a reply' >/dev/null 2>&1 \
    || fail 'lifecycle lock blocked a fire-and-forget enqueue'
  assert_contains "$(cat "$home/state/lsm.inbox/001.msg")" 'retain this prose steer' 'prose was not enqueued'
  assert_contains "$(cat "$home/state/lsm.inbox/002.msg")" '/queued without a reply' 'fire-and-forget was not enqueued'
  for invocation in '/audit' "\$review"; do
    if out=$(send_local lsm "$invocation" 2>&1); then fail "lifecycle lock did not protect $invocation"; fi
    assert_contains "$out" 'lifecycle lock is unavailable' "missing refusal for $invocation"
  done
  [ ! -s "$log" ] && [ ! -s "$log.keys" ] || fail 'a send typed into the locked pane'
  [ ! -e "$home/state/lsm.inbox/003.msg" ] || fail 'a conditional route enqueued despite the lock'
  pass 'unconditional local enqueues survive a held lifecycle lock while typed routes defer'
)

test_local_secondmate_submit() {
  local mode=$1 dir fb log home rc rec corr retries=3 command='/audit the ledger'
  dir="$TMP_ROOT/local-claude-$mode"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home "local-claude-$mode")
  fm_write_meta "$home/state/lsm.meta" \
    "window=sess:fm-lsm" "harness=claude" "kind=secondmate" "mode=secondmate" "home=$home/sm"

  # A harness-native slash invocation keeps the typed plane for a LOCAL marked
  # secondmate target, so this pins the kept armed-expectation semantics there.
  : > "$log"
  case "$mode" in
    crlf) command+=$'\r\n' ;;
    lf) command+=$'\n' ;;
    spinner) command='/audit explain … (12s)'; retries=1 ;;
    wrapped) command=$'/rename Release\302\240A + B |' ;;
  esac
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_CLAUDE_SUBMIT="$mode" FM_SEND_RETRIES="$retries" \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" lsm "$command" >"$dir/out" 2>&1 || rc=$?
  rec=$(pending_record "$home")
  case "$mode" in
    crlf|lf)
      expect_code 1 "$rc" "a slash command ending in $mode must be refused before typing: $(cat "$dir/out")"
      assert_contains "$(cat "$dir/out")" 'text not typed' 'the refusal must report that typing was blocked'
      [ ! -s "$log" ] && [ ! -s "$log.keys" ] || fail "the $mode command sent terminal input"
      [ -z "$rec" ] || fail 'the refused command retained a reply expectation'
      pass "fm-send local: a Claude command ending in $mode is refused before any terminal write"
      return
      ;;
    cleared|wrapped)
      expect_code 0 "$rc" "composer clearance before a retry must confirm delivery: $(cat "$dir/out")"
      assert_contains "$(cat "$log")" "$command" 'the original slash command must reach the composer'
      [ "$(cat "$log.keys")" = Enter ] || fail 'the cleared composer received another key'
      [ -n "$rec" ] && [ -n "$(fm_pending_reply_get "$rec" delivered_epoch)" ] \
        || fail 'the cleared composer did not commit reply delivery'
      pass "fm-send local: clearance after one Enter confirms delivery ($mode)"
      return
      ;;
  esac
  expect_code 3 "$rc" "an unconfirmed local secondmate submit must exit delivered-unconfirmed"
  assert_contains "$(cat "$log")" "$command" 'the slash command must reach the composer'
  grep -Fxq 'Enter' "$log.keys" || fail 'the unconfirmed submit must have sent Enter'
  [ -n "$rec" ] \
    || fail "the pending-reply expectation must survive an unconfirmed local secondmate send"
  [ "$(fm_pending_reply_get "$rec" phase)" = awaiting_report ] \
    || fail "the surviving expectation must stay armed, got $(fm_pending_reply_get "$rec" phase)"
  [ -z "$(fm_pending_reply_get "$rec" delivered_epoch)" ] \
    || fail 'a swallowed Enter must leave delivery unconfirmed'
  # Armed means resolvable: the mate's correlated report still closes it.
  corr=$(fm_pending_reply_get "$rec" corr_id)
  printf 'done [corr=%s]: ledger clean\n' "$corr" > "$home/state/lsm.status"
  fm_pending_reply_try_resolve "$home/state" "$corr" \
    || fail "a correlated report must still resolve the preserved expectation"
  pass "fm-send local: an unconfirmed secondmate send keeps its reply expectation armed ($mode)"
}

test_local_pending_reports_delivered_unconfirmed() {
  local dir fb log home rc err
  dir="$TMP_ROOT/local-pending"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-pending)

  # An explicit backend target is the typed plane, so the exit-3 ladder still
  # governs it.
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_PENDING=1 \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" sess:win "steer text" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  expect_code 3 "$rc" "an unconfirmed local submit must exit with the delivered-unconfirmed status"
  assert_contains "$err" "submission is unconfirmed" \
    "the unconfirmed local submit must be described honestly"
  assert_not_contains "$err" "not submitted" \
    "an unconfirmed local submit must not claim the text was not submitted"
  assert_not_contains "$err" "error:" \
    "an unconfirmed local submit must not carry an error-styled report"
  pass "fm-send local: an unconfirmed submit exits 3 with an honest non-error report"
}

test_local_pending_does_not_close_resolve_key() {
  local dir fb log home rc out
  dir="$TMP_ROOT/local-pending-key"; mkdir -p "$dir"
  fb=$(make_stubs "$dir"); log="$dir/send.log"
  home=$(setup_home local-pending-key)
  fm_write_meta "$home/state/t2.meta" "window=sess:fm-t2" "kind=ship" "harness=opencode"
  printf 'blocked [key=creds]: need the deploy token\n' > "$home/state/t2.status"

  # A harness-native slash answer keeps the typed plane, so the unconfirmed
  # ladder still governs it; a plain-text answer would close at enqueue instead.
  : > "$log"
  rc=0
  env PATH="$fb:$PATH" FM_FAKE_TMUX_PENDING=1 \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$log" FM_SEND_SETTLE=0 \
    "$SEND" t2 --resolve-key creds "/vault fetch deploy-token" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "an unconfirmed local answer must exit with the delivered-unconfirmed status"
  if grep -F 'resolved' "$home/state/t2.status" >/dev/null; then
    fail "an unconfirmed local answer must not close the decision: $(cat "$home/state/t2.status")"
  fi
  out=$(drain_out "$home")
  printf '%s' "$out" | grep -F '[key=creds]' >/dev/null \
    || fail "the blocker must stay open after an unconfirmed local answer: $out"
  pass "fm-send local: an unconfirmed submit still never closes a --resolve-key decision"
}

test_remote_steer_lands_in_remote_inbox
test_remote_send_uses_legacy_wire_after_usage_refusal
test_remote_rerun_is_idempotent
test_remote_retry_failure_preserves_ambiguous_expectation
test_remote_fire_and_forget_never_arms_reply_recovery
test_remote_send_revalidates_after_retirement_lock
test_remote_send_revalidates_parent_route_after_retirement_lock
test_remote_expected_host_revalidates_final_route
test_remote_resolve_key_closes_at_enqueue
test_remote_slash_rides_inbox
test_remote_real_failure_still_fails
test_remote_exit3_no_longer_delivered
test_remote_transport_loss_preserves_expectation
test_remote_send_budget_bounds_busy_lane
test_local_pending_reports_delivered_unconfirmed
test_local_pending_does_not_close_resolve_key
test_local_inbox_enqueues_with_lifecycle_lock_held || exit 1
test_local_secondmate_submit pending
test_local_secondmate_submit cleared
test_local_secondmate_submit crlf
test_local_secondmate_submit lf
test_local_secondmate_submit spinner
test_local_secondmate_submit wrapped

echo "all fm-send-remote-delivery tests passed"
