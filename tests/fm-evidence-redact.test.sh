#!/usr/bin/env bash
# tests/fm-evidence-redact.test.sh - evidence captures never carry the local
# home path, user name, or host name (bin/fm-evidence-redact-lib.sh).
#
# The filter cases pin the replacement rules against this machine's real
# values. The end-to-end case drives the live composer-matrix guard with fake
# harnesses whose idle frame prints those real values, so the guard's own
# failure pane dump - the capture an outside validation tool records as
# evidence - must arrive redacted, while the guard's ordinary report lines stay
# untouched. Every verified harness name is shadowed by a fake, so no real
# harness CLI is ever launched and no model tokens are spent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-evidence-redact) || fail "could not create a private temp root"

REAL_USER=$(id -un) || fail "id -un failed"
REAL_HOST=$(uname -n) || fail "uname -n failed"
case "$REAL_USER" in
  '' | *[!A-Za-z0-9._-]*) fail "unexpected account name shape: '$REAL_USER'" ;;
esac
eval "REAL_HOME=~$REAL_USER"
REAL_HOME=${REAL_HOME%/}
case "$REAL_HOME" in
  '' | '~'*) fail "the account database has no home for $REAL_USER" ;;
esac
[ "$REAL_HOME" != / ] || fail "the account home is /, so there is no home path to redact"

# assert_lacks_word <text> <word> <message>: <word> must not appear as a whole
# word, case-insensitively.
assert_lacks_word() {
  if printf '%s\n' "$1" | LC_ALL=C grep -qiE "(^|[^A-Za-z0-9])$(printf '%s' "$2" | sed 's/[.[\*^$]/\\&/g')([^A-Za-z0-9]|$)"; then
    fail "$3: '$2' survived"$'\n'"$1"
  fi
}

test_real_values_are_redacted() {
  local upper_host input out
  upper_host=$(printf '%s' "$REAL_HOST" | tr '[:lower:]' '[:upper:]')
  input=$(printf 'cwd: %s/projects/x\nuser=%s at %s (%s)\n' "$REAL_HOME" "$REAL_USER" "$REAL_HOST" "$upper_host")
  out=$(printf '%s\n' "$input" | fm_evidence_redact)
  assert_equals "$(printf 'cwd: <home>/projects/x\nuser=<user> at <host> (<host>)')" "$out" \
    "home, user, and host must become fixed placeholders"
  pass "fm_evidence_redact: the real home path, user name, and host name become <home>, <user>, and <host>"
}

test_account_home_survives_a_fixture_home() {
  local fake out
  fake="$TMP_ROOT/fixture-home"
  mkdir -p "$fake"
  out=$(printf '%s/a %s/b\n' "$REAL_HOME" "$fake" | HOME="$fake" fm_evidence_redact)
  assert_equals '<home>/a <home>/b' "$out" \
    "a test that points HOME at a fixture must still redact the account home"
  pass "fm_evidence_redact: the account home is redacted even when HOME points at a fixture"
}

test_ordinary_text_is_untouched() {
  local line out
  line=$(printf 'ok - plain line /usr/bin %sx9 x9%s 0123 <tab>\t end' "$REAL_USER" "$REAL_HOST")
  out=$(printf '%s\n' "$line" | HOME=/ fm_evidence_redact)
  assert_equals "$line" "$out" \
    "text with no whole-word user or host and no home path must pass byte-identical"
  pass "fm_evidence_redact: ordinary text, longer words, and a root HOME pass through unchanged"
}

test_placeholders_are_not_redacted_again() {
  local out
  out=$(printf '%s/a\n' "$REAL_HOME" | USER=home LOGNAME=home fm_evidence_redact)
  assert_equals '<home>/a' "$out" "a placeholder must never be rewritten by a later pattern"
  pass "fm_evidence_redact: a placeholder is never redacted a second time"
}

test_live_guard_pane_dump_is_redacted() {
  local fakebin name out status tail_lines
  command -v tmux >/dev/null 2>&1 || {
    printf '# tmux absent: the live guard pane dump case was not exercised\n'
    return 0
  }
  fakebin="$TMP_ROOT/fakebin"
  mkdir -p "$fakebin"
  cat > "$fakebin/fake-harness" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf 'fake-harness 0.0 for fmredactprobe\n'
  exit 0
fi
printf 'frame home: %s/work\n' '$REAL_HOME'
printf 'frame user: %s\n' '$REAL_USER'
printf 'frame host: %s\n' '$REAL_HOST'
printf 'frame marker: fmredactprobe\n'
exec sleep 20
SH
  # The zellij stand-in answers its version and refuses everything else at
  # once, so the guard's zellij section stops quickly instead of waiting.
  cat > "$fakebin/zellij" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { printf 'fake-zellij 0.0\n'; exit 0; }
exit 1
SH
  chmod +x "$fakebin/fake-harness" "$fakebin/zellij"
  for name in claude codex opencode pi pi-signed grok kimi cursor cursor-agent omp muse gemini rovo agy; do
    ln -s fake-harness "$fakebin/$name"
  done

  out=$(cd "$ROOT" && PATH="$fakebin:$PATH" USER=fmredactprobe \
    FM_COMPOSER_MATRIX_LIVE=1 FM_COMPOSER_MATRIX_LIVE_POLLS=1 \
    bash tests/fm-composer-matrix-live-e2e.test.sh 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "the guard passed against fake harnesses, so no failure dump was produced"$'\n'"$out"

  tail_lines=$(printf '%s\n' "$out" | grep '^#   ' || true)
  assert_contains "$tail_lines" 'frame home: <home>/work' "the guard's pane dump must redact the home path"
  assert_contains "$tail_lines" 'frame user: <user>' "the guard's pane dump must redact the user name"
  assert_contains "$tail_lines" 'frame host: <host>' "the guard's pane dump must redact the host name"
  assert_contains "$tail_lines" 'frame marker: <user>' "the guard's pane dump must redact the session user"
  assert_not_contains "$out" "$REAL_HOME" "no guard output may carry the home path"
  assert_lacks_word "$tail_lines" "$REAL_USER" "the guard's pane dump"
  assert_lacks_word "$tail_lines" "$REAL_HOST" "the guard's pane dump"
  assert_contains "$out" 'not ok - kimi (fake-harness 0.0 for fmredactprobe): idle composer never classified empty' \
    "the guard's ordinary report line must stay unredacted"
  pass "live composer-matrix guard: its failure pane dump is redacted while its ordinary report lines are not"
}

test_real_values_are_redacted
test_account_home_survives_a_fixture_home
test_ordinary_text_is_untouched
test_placeholders_are_not_redacted_again
test_live_guard_pane_dump_is_redacted
