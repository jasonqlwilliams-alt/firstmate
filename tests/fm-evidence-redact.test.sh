#!/usr/bin/env bash
# tests/fm-evidence-redact.test.sh - evidence captures never carry the local
# home path, user name, or host name (bin/fm-evidence-redact-lib.sh).
#
# The filter cases pin the replacement rules against synthetic identifiers and
# the account's real home. The end-to-end case drives the composer-matrix
# guard with fake harnesses whose idle frame prints the real values, so its
# failure pane dump - the capture an outside validation tool records as
# evidence - must arrive redacted, including identifiers in the guard's report
# lines. Every verified harness name is shadowed by a fake, so no real
# harness CLI is ever launched and no model tokens are spent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-evidence-redact) || fail "could not create a private temp root"

REAL_USER=$(id -un 2>/dev/null) || fail "id -un failed"
REAL_HOST=$(uname -n 2>/dev/null) || fail "uname -n failed"
case "$REAL_USER" in
  '' | *[!A-Za-z0-9._-]*) fail "unexpected account name shape" ;;
esac
case "$REAL_HOST" in
  '' | *[!A-Za-z0-9._-]*) fail "unexpected host name shape" ;;
esac
eval "REAL_HOME=~$REAL_USER"
REAL_HOME=${REAL_HOME%/}
case "$REAL_HOME" in
  '' | '~'*) fail "the account database has no home path to redact" ;;
esac

test_fixture_values_are_redacted() (
  local_home=/firstmate-redaction-fixture/fixtureowner
  id() { printf '%s\n' fixtureowner; }
  uname() { printf '%s\n' localhost; }
  out=$(printf 'cwd: %s/projects/x\nfixtureowner@localhost (LOCALHOST)\n' "$local_home" \
    | HOME="$local_home" USER=fixtureowner LOGNAME=fixtureowner HOSTNAME=localhost fm_evidence_redact)
  [ "$out" = $'cwd: <home>/projects/x\n<user>@<host> (<host>)' ] \
    || fail "home, user, and host must become fixed placeholders"
  pass "fm_evidence_redact: home, user, and host identifiers become fixed placeholders"
)

test_json_escaped_values_are_redacted() (
  local_home='/Volumes/Team "Blue"\Ops/Dev'
  id() { printf '%s\n' fixtureowner; }
  uname() { printf '%s\n' fixturemachine; }
  out=$(printf '%s\n' \
    '{"cwd":"/Volumes/Team \"Blue\"\\Ops/Dev/check"}' \
    '{"cwd":"\/Volumes\/Team \"Blue\"\\Ops\/Dev/check"}' \
    '{"cwd":"/Volumes\/Team \"Blue\"\\Ops/Dev/check"}' \
    | HOME="$local_home" USER=fixtureowner LOGNAME=fixtureowner HOSTNAME=fixturemachine fm_evidence_redact)
  [ "$out" = $'{"cwd":"<home>/check"}\n{"cwd":"<home>/check"}\n{"cwd":"<home>/check"}' ] \
    || fail "JSON-escaped home paths must redact quotes, backslashes, and optional escaped slashes"
  pass "fm_evidence_redact masks local home paths in JSON diagnostics"
)

assert_lacks_word() {
  local word
  word=${2//./\\.}
  if LC_ALL=C grep -qiE "(^|[^A-Za-z0-9])$word([^A-Za-z0-9]|$)" <<< "$1"; then
    fail "$3"
  fi
}

test_account_home_survives_a_fixture_home() {
  local fake out
  fake="$TMP_ROOT/fixture-home"
  mkdir -p "$fake" 2>/dev/null || fail "could not create a fixture home"
  out=$(printf '%s/78 %s/90\n' "$REAL_HOME" "$fake" | HOME="$fake" fm_evidence_redact)
  [ "$out" = '<home>/78 <home>/90' ] \
    || fail "a test that points HOME at a fixture must still redact the account home"
  pass "fm_evidence_redact: the account home is redacted even when HOME points at a fixture"
}

test_ordinary_text_is_untouched() (
  id() { printf '%s\n' fixtureowner; }
  uname() { printf '%s\n' fixturemachine; }
  line=$'ok - plain line /usr/bin fixtureownerx9 x9fixturemachine 0123 <tab>\t end'
  out=$(printf '%s\n' "$line" | HOME=/ USER=fixtureowner LOGNAME=fixtureowner HOSTNAME=fixturemachine fm_evidence_redact)
  [ "$line" = "$out" ] \
    || fail "text with no whole-word user or host and no home path must pass byte-identical"
  pass "fm_evidence_redact: ordinary text, longer words, and a root HOME pass through unchanged"
)

test_placeholders_are_not_redacted_again() {
  local out
  out=$(printf '%s/78\n' "$REAL_HOME" | USER=home LOGNAME=home fm_evidence_redact)
  [ "$out" = '<home>/78' ] || fail "a placeholder must never be rewritten by a later pattern"
  pass "fm_evidence_redact: a placeholder is never redacted a second time"
}

test_kept_transcript_is_redacted() {
  local transcript="$TMP_ROOT/transcript"
  { printf '%s/78\n' "$REAL_HOME" > "$transcript"; } 2>/dev/null || fail "could not write the fixture transcript"
  fm_test_redact_retained_captures "$transcript" 2>/dev/null || fail "could not redact the kept transcript"
  LC_ALL=C grep -Fxq '<home>/78' "$transcript" 2>/dev/null \
    || fail "kept transcript must contain the redacted capture"
  pass "retained transcript evidence redacts the home path"
}

test_live_guard_pane_dump_is_redacted() {
  local fakebin name out status tail_lines tmux_bin
  command -v tmux >/dev/null 2>&1 || {
    printf '# tmux absent: the live guard pane dump case was not exercised\n'
    return 0
  }
  fakebin="$TMP_ROOT/fakebin"
  mkdir -p "$fakebin" 2>/dev/null || fail "could not create the fake harness directory"
  {
    printf '#!/usr/bin/env bash\nfixture_home=%q\nfixture_user=%q\nfixture_host=%q\n' "$REAL_HOME" "$REAL_USER" "$REAL_HOST"
    cat <<'SH'
if [ "${1:-}" = --version ]; then
  printf 'fake-harness 0.0 [fmredactprobe]\n'
  exit 0
fi
read -r rows cols < <(stty size)
printf 'fmredactscrollbackprobe\n'
for ((row = 0; row < rows; row++)); do printf '\n'; done
printf 'fmredactpath: %s/78\n' "$fixture_home"
printf 'fmredactwrap:%*s%s/78\n' "$((cols - 15))" '' "$fixture_home"
printf 'fmredactuser: %s\n' "$fixture_user"
printf 'fmredacthost: %s\n' "$fixture_host"
printf 'fmredactenv: fmredactprobe\n'
exec sleep 20
SH
  } 2>/dev/null > "$fakebin/fake-harness" || fail "could not write the fake harness"
  tmux_bin=$(command -v tmux)
  printf '#!/usr/bin/env bash\nexec %q -f /dev/null "$@"\n' "$tmux_bin" \
    2>/dev/null > "$fakebin/tmux" || fail "could not write the tmux fixture"
  # The zellij stand-in answers its version and refuses everything else at
  # once, so the guard's zellij section stops quickly instead of waiting.
  cat 2>/dev/null > "$fakebin/zellij" <<'SH' || fail "could not write the fake zellij"
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { printf 'fake-zellij 0.0\n'; exit 0; }
exit 1
SH
  chmod +x "$fakebin/fake-harness" "$fakebin/tmux" "$fakebin/zellij" 2>/dev/null \
    || fail "could not make the fixture commands executable"
  for name in claude codex opencode pi grok kimi muse rovo; do
    ln -s fake-harness "$fakebin/$name" 2>/dev/null || fail "could not install the fake harness alias"
  done

  out=$(cd "$ROOT" && PATH="$fakebin:$PATH" USER=fmredactprobe \
    FM_COMPOSER_MATRIX_LIVE=1 FM_COMPOSER_MATRIX_LIVE_POLLS=1 \
    bash tests/fm-composer-matrix-live-e2e.test.sh 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "the guard passed against fake harnesses, so no failure dump was produced"

  tail_lines=$(printf '%s\n' "$out" | grep '^#   ' || true)
  [[ $tail_lines != *'fmredactscrollbackprobe'* ]] || fail "the pane dump must stay inside the original viewport"
  [[ $tail_lines == *'fmredactpath: <home>/78'* ]] || fail "the pane dump must redact the home path"
  grep -Eq 'fmredactwrap: +<home>/78[[:space:]]*$' <<< "$tail_lines" \
    || fail "the pane dump must redact a home path split across terminal rows"
  grep -Eq 'fmredactuser: <(user|host)>[[:space:]]*$' <<< "$tail_lines" \
    || fail "the pane dump must redact the account name"
  grep -Eq 'fmredacthost: <(user|host)>[[:space:]]*$' <<< "$tail_lines" \
    || fail "the pane dump must redact the host name"
  [[ $tail_lines == *'fmredactenv: <user>'* ]] || fail "the pane dump must redact the session user"
  if LC_ALL=C grep -Fqi -- "$REAL_HOME" <<< "$out"; then
    fail "no guard output may carry the home path"
  fi
  tail_lines=$(sed -E 's/<(home|user|host)>//g' <<< "$tail_lines")
  assert_lacks_word "$tail_lines" "$REAL_USER" "the pane dump exposed the account name"
  assert_lacks_word "$tail_lines" "$REAL_HOST" "the pane dump exposed the host name"
  [[ $out == *'0.0 [<user>]'* ]] || fail "the guard's report line must redact the session user"
  assert_lacks_word "$out" fmredactprobe "the guard's output exposed the session user"
  pass "live composer-matrix guard redacts identifiers in failure pane dumps and report lines"
}

test_fixture_values_are_redacted
test_json_escaped_values_are_redacted
test_account_home_survives_a_fixture_home
test_ordinary_text_is_untouched
test_placeholders_are_not_redacted_again
test_kept_transcript_is_redacted
test_live_guard_pane_dump_is_redacted
