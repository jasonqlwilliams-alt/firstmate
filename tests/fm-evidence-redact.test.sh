#!/usr/bin/env bash
# tests/fm-evidence-redact.test.sh - evidence captures never carry the local
# home path, user name, or host name (bin/fm-evidence-redact-lib.sh).
#
# The filter cases pin the replacement rules against synthetic identifiers and
# the account's real home. The end-to-end case drives the composer-matrix
# guard with fake harnesses whose idle frame prints the real values and a
# synthetic home path that spans two rows in a narrow tmux pane, so its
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
[ -n "$REAL_USER" ] || fail "empty account name"
case "$REAL_HOST" in
  '' | *[!A-Za-z0-9._-]*) fail "unexpected host name shape" ;;
esac
REAL_HOME=$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.geteuid()).pw_dir)' 2>/dev/null) \
  || fail "the account database has no home path to redact"
REAL_HOME=${REAL_HOME%/}
case "$REAL_HOME" in
  '' | '~'*) fail "the account database has no home path to redact" ;;
esac

test_fixture_values_are_redacted() (
  unset HOSTNAME
  id() {
    case "$1" in
      -un) printf '%s\n' 'fixtureowner@corp.example' ;;
      -u) printf '%s\n' 1001 ;;
      *) return 1 ;;
    esac
  }
  getent() {
    [ "$*" = 'passwd 1001' ] || return 2
    printf '%s\n' 'fixtureowner@corp.example:x:1001:1001::/srv/homes/fixtureowner:/bin/bash'
  }
  uname() { printf '%s\n' localhost; }
  out=$(printf '/srv/homes/fixtureowner/projects/x /fixture-home/work\nfixtureowner@corp.example@localhost (LOCALHOST)\n' \
    | HOME=/fixture-home USER=fixtureowner LOGNAME=fixtureowner fm_evidence_redact) \
    || fail "redaction failed for a directory login with HOSTNAME unset"
  [ "$out" = $'<home>/projects/x <home>/work\n<user>@<host> (<host>)' ] \
    || fail "directory account home, fixture home, user, and host must become fixed placeholders"
  pass "fm_evidence_redact: directory account and fixture identifiers become fixed placeholders"
)

test_numeric_login_redacts_effective_user_home() (
  id() {
    case "$1" in
      -un) printf '%s\n' 9001 ;;
      -u) printf '%s\n' 10042 ;;
      *) return 1 ;;
    esac
  }
  getent() {
    case "$*" in
      'passwd 9001') printf '%s\n' 'other:x:9001:9001::/other-home:/bin/bash' ;;
      'passwd 10042') printf '%s\n' '9001:x:10042:10042::/actual-home:/bin/bash' ;;
      *) return 2 ;;
    esac
  }
  uname() { printf '%s\n' fixturemachine; }
  out=$(printf '%s\n' '/actual-home/work /fixture-home/work /other-home/work' \
    | HOME=/fixture-home USER=9001 LOGNAME=9001 HOSTNAME=fixturemachine fm_evidence_redact) \
    || fail "redaction failed for a numeric login"
  [ "$out" = '<home>/work <home>/work /other-home/work' ] \
    || fail "a numeric login must redact its own home and preserve the unrelated path"
  pass "fm_evidence_redact: a numeric login redacts the effective user's home"
)

assert_lacks_word() {
  local word
  word=$(printf '%s\n' "$2" | sed 's/[][\\.^$*+?(){}|]/\\&/g')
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
  id() {
    case "$1" in
      -un) printf '%s\n' fixtureowner ;;
      -u) printf '%s\n' 1001 ;;
      *) return 1 ;;
    esac
  }
  getent() { printf '%s\n' 'fixtureowner:x:1001:1001::/firstmate-redaction-fixture:/bin/bash'; }
  uname() { printf '%s\n' fixturemachine; }
  line=$'ok - plain line /usr/bin fixtureownerx9 x9fixturemachine 0123 <tab>\t end'
  out=$(printf '%s\n' "$line" | HOME=/firstmate-redaction-fixture USER=fixtureowner LOGNAME=fixtureowner HOSTNAME=fixturemachine fm_evidence_redact)
  [ "$line" = "$out" ] \
    || fail "text with no whole-word user or host and no home path must pass byte-identical"
  pass "fm_evidence_redact: ordinary text and longer words pass through unchanged"
)

test_no_home_pattern_blocks_output() (
  getent() { printf '%s\n' 'fixtureowner:x:1001:1001::/:/bin/bash'; }
  if out=$(printf 'unredacted fixture\n' | HOME=/ fm_evidence_redact); then
    fail "redaction must fail when there is no home pattern"
  fi
  [ -z "$out" ] || fail "redaction must emit nothing when there is no home pattern"
  pass "fm_evidence_redact: a root HOME supplies no home pattern"
)

test_failed_account_lookup_blocks_output() (
  getent() { return 2; }
  if out=$(printf 'unredacted fixture\n' | HOME=/fixture-home fm_evidence_redact); then
    fail "redaction must fail when the account home is unavailable"
  fi
  [ -z "$out" ] || fail "redaction must emit nothing when the account home is unavailable"
  pass "fm_evidence_redact: a fixture HOME cannot mask a failed account lookup"
)

test_failed_pattern_collection_blocks_output() (
  if out=$(
    sort() { command sort "$@"; return 1; }
    printf 'unredacted fixture\n' | HOME=/firstmate-redaction-fixture fm_evidence_redact
  ); then
    fail "redaction must fail when pattern collection fails"
  fi
  [ -z "$out" ] || fail "redaction must emit nothing when pattern collection fails"
  pass "fm_evidence_redact: pattern collection failures block output"
)

test_placeholders_are_not_redacted_again() {
  local out
  out=$(printf '%s/78\n' "$REAL_HOME" | USER=home LOGNAME=home fm_evidence_redact)
  [ "$out" = '<home>/78' ] || fail "a placeholder must never be rewritten by a later pattern"
  pass "fm_evidence_redact: a placeholder is never redacted a second time"
}

test_live_guard_pane_dump_is_redacted() {
  local fakebin name out status tail_lines tmux_bin expected_tail
  local -a harnesses=(claude codex opencode pi grok kimi muse rovo)
  local wrapped_home=/firstmate-redaction-fixture/wrapped-home
  command -v tmux >/dev/null 2>&1 || {
    printf '# tmux absent: the live guard pane dump case was not exercised\n'
    return 0
  }
  fakebin="$TMP_ROOT/fakebin"
  mkdir -p "$fakebin" 2>/dev/null || fail "could not create the fake harness directory"
  {
    printf '#!/usr/bin/env bash\nfixture_home=%q\nfixture_user=%q\nfixture_host=%q\nwrapped_home=%q\n' \
      "$REAL_HOME" "$REAL_USER" "$REAL_HOST" "$wrapped_home"
    cat <<'SH'
if [ "${1:-}" = --version ]; then
  printf 'fake-harness 0.0 [fmredactprobe]\n'
  exit 0
fi
read -r _ cols < <(stty size)
[ "$cols" = 80 ] || exit 1
stty -echo
printf 'fmredactolderrow\nfmredactrow\n'
printf 'fmredactwrap:%*s%s/90\n' "$((cols - 20))" '' "$wrapped_home"
printf 'fmredactpath: %s/78\n' "$fixture_home"
printf 'fmredactuser: %s\n' "$fixture_user"
printf 'fmredacthost: %s\n' "$fixture_host"
printf 'fmredactenv: fmredactprobe\n'
printf 'fmredactrowseven\nfmredactroweight\n'
exec sleep 20
SH
  } 2>/dev/null > "$fakebin/fake-harness" || fail "could not write the fake harness"
  tmux_bin=$(command -v tmux)
  {
    printf '#!/usr/bin/env bash\ntmux_bin=%q\n' "$tmux_bin"
    cat <<'SH'
args=("$@")
for ((i=0; i+1<${#args[@]}; i++)); do
  if [ "${args[i]}" = -x ]; then
    args[i+1]=80
    break
  fi
done
exec "$tmux_bin" -f /dev/null "${args[@]}"
SH
  } 2>/dev/null > "$fakebin/tmux" || fail "could not write the tmux fixture"
  # The zellij stand-in answers its version and refuses everything else at
  # once, so the guard's zellij section stops quickly instead of waiting.
  cat 2>/dev/null > "$fakebin/zellij" <<'SH' || fail "could not write the fake zellij"
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { printf 'fake-zellij 0.0\n'; exit 0; }
exit 1
SH
  chmod +x "$fakebin/fake-harness" "$fakebin/tmux" "$fakebin/zellij" 2>/dev/null \
    || fail "could not make the fixture commands executable"
  for name in "${harnesses[@]}"; do
    ln -s fake-harness "$fakebin/$name" 2>/dev/null || fail "could not install the fake harness alias"
  done

  out=$(cd "$ROOT" && PATH="$fakebin:$PATH" HOME="$wrapped_home" USER=fmredactprobe TMPDIR="$TMP_ROOT" \
    FM_COMPOSER_MATRIX_LIVE=1 FM_COMPOSER_MATRIX_LIVE_POLLS=1 \
    bash tests/fm-composer-matrix-live-e2e.test.sh 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "the guard passed against fake harnesses, so no failure dump was produced"

  expected_tail=$(cat <<'TAIL'
#   fmredactrow
#   fmredactwrap: <home>/90
#   fmredactpath: <home>/78
#   fmredactuser: <identity>
#   fmredacthost: <identity>
#   fmredactenv: <user>
#   fmredactrowseven
#   fmredactroweight
TAIL
  )
  for name in "${harnesses[@]}"; do
    tail_lines=$(awk -v header="# $name pane tail at failure:" '
      $0 == header { in_dump = 1; next }
      in_dump && /^#   / { print; next }
      in_dump { exit }
    ' <<< "$out")
    grep -Eq '^#   fmredactwrap: +<home>/90[[:space:]]*$' <<< "$tail_lines" \
      || fail "$name pane dump must redact a home path that spans two tmux rows"
    [ "$(sed -E 's/[[:space:]]+$//; s/(fmredactwrap:) +/\1 /; s/(fmredact(user|host): )<(user|host)>$/\1<identity>/' <<< "$tail_lines")" = "$expected_tail" ] \
      || fail "$name pane dump must contain the last eight redacted logical lines"
    tail_lines=$(sed -E 's/<(home|user|host)>//g' <<< "$tail_lines")
    assert_lacks_word "$tail_lines" "$REAL_USER" "$name pane dump exposed the account name"
    assert_lacks_word "$tail_lines" "$REAL_HOST" "$name pane dump exposed the host name"
  done
  [[ $out != *"$wrapped_home"* ]] || fail "no guard output may carry the synthetic home path"
  if LC_ALL=C grep -Fqi -- "$REAL_HOME" <<< "$out"; then
    fail "no guard output may carry the home path"
  fi
  [[ $out == *'0.0 [<user>]'* ]] || fail "the guard's report line must redact the session user"
  assert_lacks_word "$out" fmredactprobe "the guard's output exposed the session user"
  pass "live composer-matrix guard redacts identifiers in failure pane dumps and report lines"
}

test_fixture_values_are_redacted || exit 1
test_numeric_login_redacts_effective_user_home || exit 1
test_account_home_survives_a_fixture_home
test_ordinary_text_is_untouched || exit 1
test_no_home_pattern_blocks_output || exit 1
test_failed_account_lookup_blocks_output || exit 1
test_failed_pattern_collection_blocks_output || exit 1
test_placeholders_are_not_redacted_again
test_live_guard_pane_dump_is_redacted
