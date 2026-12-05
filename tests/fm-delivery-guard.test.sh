#!/usr/bin/env bash
# Hermetic behavior tests for the fork-safe push and pull-request boundary.
# Real git pushes terminate in temporary bare repositories and every GitHub
# identity/PR command is a local fake; this suite never contacts a forge.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GUARD="$ROOT/bin/fm-delivery-guard.sh"
GH_SHIM="$ROOT/bin/fm-delivery-shims/gh"
GH_AXI_SHIM="$ROOT/bin/fm-delivery-shims/gh-axi"
GIT_SHIM="$ROOT/bin/fm-delivery-shims/git"
TMP_ROOT=$(fm_test_tmproot fm-delivery-guard)
export GH_CONFIG_DIR="$TMP_ROOT/gh-config"
unset GH_HOST GH_REPO

make_policy() {  # <home>
  local home=$1
  mkdir -p "$home/config"
  cat > "$home/config/repository-policy.json" <<'JSON'
{
  "version": 1,
  "approvedOwners": ["captain"],
  "approvedAccounts": ["captain"],
  "repositories": {
    "widgets": {
      "upstreamFetchUrl": "https://github.com/upstream/widgets.git",
      "forkPushUrl": "https://github.com/captain/widgets.git",
      "defaultBranch": "main"
    }
  }
}
JSON
}

make_fake_tools() {  # <dir>
  local fakebin=$1
  mkdir -p "$fakebin"
cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ -n "${FAKE_GH_PROFILE_LOG:-}" ]; then
  printf 'gh-axi %s\n' "$1" >> "$FAKE_GH_PROFILE_LOG"
fi
if [ "${1:-}" = --version ]; then
  version=0.1.30
  [ "${FAKE_GH_MODERN:-}" != 1 ] || version=0.1.53
  printf '%s\n' "${FAKE_GH_VERSION:-$version}"
  exit 0
fi
if [ "${1:-}" = api ] || [ "${1:-}" = pr ]; then
  for arg in "$@"; do
    [ "$arg" = --help ] || continue
    if [ "$1" = api ]; then
      printf 'usage: gh-axi api [<method>] <path>\n'
      if [ "${FAKE_GH_MODERN:-}" = 1 ] || [ "${FAKE_GH_STDIN:-}" = 1 ]; then
        printf '%s\n' '--input <file> (use "-" for stdin)'
      fi
    else
      printf 'usage: gh-axi pr %s\n' "${2:-}"
    fi
    exit 0
  done
fi
if [ "${1:-}" = api ]; then
  if [ -n "${FAKE_GH_FILTER_LOG:-}" ]; then
    shift
    method=GET
    case "$1" in
      GET|HEAD) method=$1; shift ;;
      -X=*) method=${1#*=}; shift ;;
      -X) method=$2; shift 2 ;;
    esac
    path=$1
    shift
    selector=''
    filter=''
    template=''
    input=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --full) ;;
        --jq) filter=$2; shift ;;
        --template) template=$2; shift ;;
        --input) input=$2; shift ;;
        --input=-) input=- ;;
        --repo|-R) selector=$2; shift ;;
        --repo=*|-R=*) selector=${1#*=} ;;
        *) exit 2 ;;
      esac
      shift
    done
    gh_args=(api "$path" --method "$method")
    [ -z "$filter" ] || gh_args+=(--jq "$filter")
    [ -z "$template" ] || gh_args+=(--template "$template")
    if [ "$input" = - ]; then
      [ "${FAKE_GH_MODERN:-}" = 1 ] || [ "${FAKE_GH_STDIN:-}" = 1 ] || exit 2
      gh_args+=(--input -)
    fi
    selector=${selector:-${GH_REPO:-}}
    if [ -n "$selector" ]; then
      if [ "${FAKE_GH_MODERN:-}" = 1 ]; then
        export GH_REPO=$selector
      else
        gh_args+=(--repo "$selector")
      fi
    fi
    exec "${GH_BIN:-$FM_REAL_GH}" "${gh_args[@]}"
  fi
  if [ "${FAKE_GH_MODERN:-}" = 1 ] && [ "${2:-}" != /user ]; then
    method_seen=0
    for arg in "$@"; do
      case "$arg" in
        -X|-X=*)
          if [ "$method_seen" = 1 ]; then
            printf '%s\n' '-X may only be given once' >&2
            exit 1
          fi
          method_seen=1
          ;;
        -X*|-iX*|--method|--method=*)
          printf 'unknown flag %s for gh-axi api\n' "${arg%%=*}" >&2
          exit 1
          ;;
      esac
    done
    printf 'wrapper API: %s\n' "$*"
    printf 'wrapper GH_REPO=%s\n' "${GH_REPO-<unset>}"
    [ "${CLICOLOR_FORCE:-}" != 1 ] || printf 'wrapper forced color enabled\n'
    case " $* " in *' --input - '*|*' --input=- '*) cat ;; esac
    exit 0
  fi
  if [ "${2:-}" != /user ]; then
    for arg in "$@"; do
      case "$arg" in
        --raw-field|--input|-f|-X*|--method|--method=*)
          printf 'unknown flag %s for gh-axi api\n' "${arg%%=*}" >&2
          exit 1 ;;
      esac
    done
  fi
  if [ -n "${GH_REPO:-}" ]; then
    printf 'Error: "unknown flag: --repo"\ncode: UNKNOWN\n'
    exit 1
  fi
  if [ "${2:-}" != /user ]; then
    case "${2:-}" in
      /*) printf 'wrapper method: GET\n' ;;
    esac
    printf 'wrapper API: %s\n' "$*"
    exit 0
  fi
  [ "${GH_HOST:-}" = "${FAKE_GH_ACCOUNT_HOST:-github.com}" ] || exit 3
  case " $* " in *" --hostname "*) exit 4 ;; esac
  if [ -n "${GH_ACCOUNT_LOG:-}" ]; then
    printf '%s\n' "$GH_HOST" >> "$GH_ACCOUNT_LOG"
  fi
  if [ -n "${FAKE_GH_ORIGIN_AFTER_CHECK:-}" ]; then
    git remote set-url origin "$FAKE_GH_ORIGIN_AFTER_CHECK" || exit 1
  fi
  if [ -n "${FAKE_GH_TRANSPORT_ON_ACCOUNT:-}" ]; then
    touch "$FAKE_GH_TRANSPORT_ON_ACCOUNT" || exit 1
  fi
  if [ -n "${FAKE_GH_SOCKET_ON_ACCOUNT:-}" ]; then
    touch "$FAKE_GH_SOCKET_ON_ACCOUNT" || exit 1
  fi
  [ "${AXI_DEBUG:-}" != 1 ] || printf '[axi-debug] gh api /user --jq\n' >&2
  if [ -n "${FAKE_GH_ACCOUNT_DIAGNOSTIC:-}" ]; then
    printf '%s\n' "$FAKE_GH_ACCOUNT_DIAGNOSTIC" >&2
  fi
  account=${FAKE_GH_ACCOUNT:-captain}
  if [ -f "${FAKE_GH_SWITCH_ACCOUNT:-}" ]; then
    account=intruder
  fi
  response=${FAKE_GH_USER_RESPONSE:-$(jq -nc --arg login "$account" '{login: $login, id: 42}')}
  [ "${3:-}" = --jq ] || exit 2
  projected=$(jq -c "$4" <<< "$response") || exit $?
  [ "${CLICOLOR_FORCE:-}" != 1 ] || printf '\033[32m'
  jq -r 'if type == "object" then to_entries[] | "\(.key): \(.value)" else . end' <<< "$projected"
  exit $?
fi
if [ "${1:-}:${2:-}" = pr:revert ]; then
  for arg in "${@:3}"; do
    case "$arg" in
      --body|--body=*|--body-file|--body-file=*) printf 'unknown flag %s for gh-axi pr revert\n' "${arg%%=*}" >&2; exit 1 ;;
    esac
  done
fi
printf -v args '%q ' "$@"
printf '%s\n' "${args% }" >> "${GH_AXI_LOG:?}"
if [ "${1:-}" = pr ] && [ -n "${CAPTURE_STDIN:-}" ]; then
  (
    shift 2
    body_file=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --body-file) shift; body_file=${1:-}; break ;;
        --body-file=*) body_file=${1#*=}; break ;;
        --) break ;;
      esac
      shift
    done
    if [ "$body_file" = - ]; then cat >> "${GH_AXI_LOG:?}"; fi
  ) || exit $?
fi
if [ "${1:-}:${2:-}" = pr:create ]; then
  printf 'GH_REPO=%s\n' "${GH_REPO-<unset>}" >> "$GH_AXI_LOG"
  exit 0
fi
printf 'https://github.com/captain/widgets/pull/1\n'
SH
cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}:${2:-}" = auth:token ]; then exit 97; fi
if [ "$*" = browse ] || [ "$*" = 'repo set-default --view' ]; then
  if [ -n "${GH_REPO:-}" ]; then
    case "$GH_REPO" in
      */*/*) printf 'https://%s\n' "${GH_REPO#www.}" ;;
      *) printf 'https://%s/%s\n' "${GH_HOST:-github.com}" "$GH_REPO" ;;
    esac
    exit 0
  fi
  preferred=''
  default=''
  for remote in upstream github origin fork enterprise; do
    url=$(git remote get-url "$remote" 2>/dev/null) || continue
    case "$url" in
      git@*) url=${url#git@}; url=${url/:/\/} ;;
      https://*) url=${url#https://} ;;
      *) continue ;;
    esac
    url=${url%.git}
    [ -z "${GH_HOST:-}" ] || [ "${url%%/*}" = "$GH_HOST" ] || continue
    preferred=${preferred:-$url}
    if [ "$(git config --get "remote.$remote.gh-resolved")" = base ]; then
      default=$url
      break
    fi
  done
  if [ "$*" = browse ]; then
    if [ "${FAKE_GH_BROWSE_FIRST:-}" = 1 ]; then
      printf 'https://%s\n' "$preferred"
    else
      printf 'https://%s\n' "${default:-$preferred}"
    fi
    if [ -n "${GH_HOST:-}" ]; then
      if [ -n "${FAKE_GH_DEFAULT_AFTER_PIN:-}" ]; then
        git config remote."$FAKE_GH_DEFAULT_AFTER_PIN".gh-resolved base || exit 1
      fi
      if [ -n "${FAKE_GH_SWITCH_ACCOUNT:-}" ]; then
        if [ -f "$FAKE_GH_SWITCH_ACCOUNT.pinned" ]; then
          touch "$FAKE_GH_SWITCH_ACCOUNT"
        else
          touch "$FAKE_GH_SWITCH_ACCOUNT.pinned"
        fi
      fi
    fi
  elif [ -n "$default" ]; then
    printf '%s\n' "${default#*/}"
  fi
  exit 0
fi
if [ "${1:-}:${2:-}:${3:-}" = config:list:--host ]; then
  printf 'git_protocol=ssh\napi_host=\n'
  exit 0
fi
if [ "$*" = 'config get http_unix_socket' ]; then
  [ -z "${FAKE_GH_SOCKET:-}" ] || printf '%s\n' "$FAKE_GH_SOCKET"
  exit 0
fi
if [ "${FAKE_GH_NATIVE_HELP:-}" = 1 ]; then
  (
    command=$1
    shift
    if [ "$command" = pr ]; then shift; fi
    help=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --) break ;;
        --title|--body-file|--attach|--jq|-t) shift ;;
        --help|--help=true) help=1 ;;
        --help=false) help=0 ;;
        -h*|-sdh*|-ih*) exit 0 ;;
      esac
      shift
    done
    [ "$help" = 1 ]
  ) && {
    if [ "$1" = pr ]; then printf 'Usage: gh pr %s\n' "$2"; else printf 'Usage: gh api\n'; fi
    exit 0
  }
fi
if [ "${1:-}" = api ]; then
  [ "${GH_HOST:-}" = github.com ] || exit 3
  case " $* " in *" --hostname "*) exit 4 ;; esac
  printf 'api_response:\n  body: %s\n  truncated: false\n' "${FAKE_GH_ACCOUNT:-captain}"
  exit 0
fi
printf '%s\n' "$*" >> "${GH_LOG:-$GH_AXI_LOG}"
if [ -n "${FAKE_GH_TRACE_REPO:-}" ]; then
  printf 'GH_REPO=%s\n' "${GH_REPO-<unset>}" >> "${GH_LOG:-$GH_AXI_LOG}"
fi
if [ -n "${CAPTURE_STDIN:-}${FAKE_GH_READ_PR_FILE:-}" ]; then
  body_file=''
  attachment_specs=()
  action=$2
  shift 2
  while [ "$#" -gt 0 ]; do
    arg=$1
    if [ "$action" = merge ] && [[ "$arg" = -[sdmr]* ]]; then
      short=${arg#-}
      while [[ "$short" = [sdmr]* ]]; do short=${short:1}; done
      arg=-$short
    fi
    case "$arg" in
      --) break ;;
      --body-file|-F) shift; body_file=${1:-} ;;
      --body-file=*|-F=*) body_file=${arg#*=} ;;
      -F?*) body_file=${arg#-F} ;;
      --attach)
        shift
        attachment_specs+=("$1")
        printf 'attachment arg=%s\n' "$arg" "$1" >> "${GH_LOG:-$GH_AXI_LOG}"
        ;;
      --attach=*)
        attachment_specs+=("${arg#*=}")
        printf 'attachment arg=%s\n' "$arg" >> "${GH_LOG:-$GH_AXI_LOG}"
        ;;
      --title|--body|--subject|--repo|-t|-b|-R) shift ;;
    esac
    shift
  done
  if [ "$body_file" = - ] && [ -n "${CAPTURE_STDIN:-}" ]; then
    cat >> "${GH_LOG:-$GH_AXI_LOG}" || exit 1
  elif [ -n "$body_file" ] && [ "$body_file" != - ] && [ -n "${FAKE_GH_READ_PR_FILE:-}" ]; then
    cat -- "$body_file" >> "${GH_LOG:-$GH_AXI_LOG}" || exit 1
    if [ -n "${FAKE_GH_RENDER_PR_ATTACHMENTS:-}" ]; then
      git status --porcelain > "$FAKE_GH_PR_STATUS_LOG" || exit 1
      body_dir=$(dirname -- "$body_file") || exit 1
      while IFS= read -r line; do
        reference=${line##*\(}
        reference=${reference%\)}
        for spec in "${attachment_specs[@]}"; do
          asset=${spec%%#*}
          if [ "$body_dir/$reference" -ef "$asset" ] || [ "$reference" -ef "$asset" ]; then
            asset_url=https://example.invalid/assets/${asset##*/}
            line=${line/"$reference"/"$asset_url"}
            break
          fi
        done
        printf '%s\n' "$line"
      done < "$body_file" > "$FAKE_GH_RENDER_PR_ATTACHMENTS"
    fi
  fi
fi
printf 'https://github.com/captain/widgets/pull/1\n'
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = status ]; then
  printf '    repo:  %s\n' "$PWD"
  [ -z "${NM_UPSTREAM:-}" ] || printf '  remote:  %s\n' "$NM_UPSTREAM"
  [ -z "${NM_FORK:-}" ] || printf '    fork:  %s\n' "$NM_FORK"
  if [ -n "${NM_REGISTERED_GATE:-}" ] && [ . -ef "${NM_REGISTERED_REPO:?}" ]; then
    printf '    gate:  %s\n' "$NM_REGISTERED_GATE"
  fi
  exit 0
fi
exit 2
SH
  cat > "$fakebin/ssh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *captain/widgets.git*) exec git-receive-pack "${FAKE_GIT_REMOTE_ROOT:?}/fork.git" ;;
  *upstream/widgets.git*) exec git-receive-pack "${FAKE_GIT_REMOTE_ROOT:?}/upstream.git" ;;
esac
exit 2
SH
  chmod +x "$fakebin/gh-axi" "$fakebin/gh" "$fakebin/no-mistakes" "$fakebin/ssh"
}

make_repo() {  # <name>; echoes repo|home|fakebin|upstream-bare|fork-bare|gate-bare
  local name=$1 dir repo home fakebin upstream fork gate
  dir="$TMP_ROOT/$name"
  repo="$dir/repo"
  home="$dir/home"
  fakebin="$dir/fakebin"
  upstream="$dir/upstream.git"
  fork="$dir/fork.git"
  gate="$home/no-mistakes/repos/gate.git"
  fm_git_init_commit "$repo"
  git -C "$repo" branch -M main
  mkdir -p "${gate%/*}"
  git init -q --bare "$upstream"
  git init -q --bare "$fork"
  git init -q --bare "$gate"
  git -C "$repo" remote add origin git@github.com:upstream/widgets.git
  git -C "$repo" remote add fork git@github.com:captain/widgets.git
  make_policy "$home"
  make_fake_tools "$fakebin"
  printf '%s|%s|%s|%s|%s|%s\n' "$repo" "$home" "$fakebin" "$upstream" "$fork" "$gate"
}

test_upstream_push_refuses_and_fork_push_succeeds() {
  local rec repo home fakebin upstream fork gate out rc log
  rec=$(make_repo push-boundary)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  log="$home/gh.log"
  FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null \
    || fail "guard arm failed for the push fixture"

  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" \
    env -u GH_REPO git -C "$repo" push origin main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "push to original-author origin should have been refused"
  assert_contains "$out" "branch-push would write to github.com/upstream/widgets" \
    "upstream refusal did not name the unsafe repository"
  if git --git-dir="$upstream" show-ref --verify --quiet refs/heads/main; then
    fail "refused upstream push still wrote a branch"
  fi

  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" \
    env -u GH_REPO git -C "$repo" push fork main 2>&1)
  rc=$?
  expect_code 0 "$rc" "push to the configured captain fork should succeed"
  assert_contains "$out" "DELIVERY TARGET: project=widgets action=branch-push repository=github.com/captain/widgets account=captain" \
    "allowed push did not name its repository and authenticated account"
  git --git-dir="$fork" show-ref --verify --quiet refs/heads/main \
    || fail "allowed fork push did not reach the hermetic bare destination"
  pass "delivery guard: third-party origin is refused and configured fork push succeeds"
}

test_authenticated_account_mismatch_refuses() {
  local rec repo home fakebin upstream fork gate out rc log
  rec=$(make_repo account-mismatch)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  log="$home/gh.log"
  FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null
  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" FAKE_GH_ACCOUNT=intruder GH_AXI_LOG="$log" PATH="$fakebin:$PATH" \
    git -C "$repo" push fork main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "unapproved authenticated account should refuse the push"
  assert_contains "$out" "authenticated GitHub account intruder is not captain-approved" \
    "account mismatch refusal was not explicit"
  git --git-dir="$fork" show-ref --verify --quiet refs/heads/main \
    && fail "account-mismatched push still reached the fork"
  pass "delivery guard: authenticated-account mismatch fails closed before transmission"
}

test_effective_push_url_rewrite_refuses() {
  local rec repo home fakebin upstream fork gate out rc log
  rec=$(make_repo effective-rewrite)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  log="$home/gh.log"
  FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null
  git -C "$repo" config url.git@github.com:upstream/.pushInsteadOf git@github.com:captain/
  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" \
    git -C "$repo" push fork main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "pushInsteadOf rewrite to upstream should have been refused"
  assert_contains "$out" "branch-push would write to github.com/upstream/widgets" \
    "effective-URL refusal did not name the rewritten upstream destination"
  git --git-dir="$upstream" show-ref --verify --quiet refs/heads/main \
    && fail "effective-URL-refused push still reached upstream"
  git --git-dir="$fork" show-ref --verify --quiet refs/heads/main \
    && fail "effective-URL-refused push unexpectedly reached the fork"
  pass "delivery guard: Git URL rewriting cannot hide an unsafe effective push target"
}

test_no_mistakes_checks_branch_and_pr_targets() {
  local rec repo home fakebin upstream fork gate out rc log
  rec=$(make_repo no-mistakes-targets)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  log="$home/gh.log"
  git -C "$repo" remote add no-mistakes "$gate"
  FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null
  local fixture_env=(FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH"
    NM_HOME="$home/no-mistakes" NM_REGISTERED_GATE="$gate" NM_REGISTERED_REPO="$repo"
    NM_FORK=https://github.com/captain/widgets.git)

  out=$(env "${fixture_env[@]}" NM_UPSTREAM=https://github.com/upstream/widgets.git \
    git -C "$repo" push no-mistakes main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "no-mistakes upstream PR target should have been refused"
  assert_contains "$out" "pull-request would write to github.com/upstream/widgets" \
    "no-mistakes refusal did not identify its unsafe PR target"
  git --git-dir="$gate" show-ref --verify --quiet refs/heads/main \
    && fail "refused no-mistakes push still reached the local gate"

  out=$(env "${fixture_env[@]}" NM_UPSTREAM=https://github.com/captain/widgets.git \
    git -C "$repo" push no-mistakes main 2>&1)
  rc=$?
  expect_code 0 "$rc" "no-mistakes with captain-owned branch and PR targets should reach its local gate"
  assert_contains "$out" "action=branch-push repository=github.com/captain/widgets" \
    "no-mistakes allowed path did not name its branch destination"
  assert_contains "$out" "action=pull-request repository=github.com/captain/widgets" \
    "no-mistakes allowed path did not name its PR destination"
  git --git-dir="$gate" show-ref --verify --quiet refs/heads/main \
    || fail "allowed no-mistakes path did not reach the hermetic local gate"
  pass "delivery guard: no-mistakes must use the captain fork for both push and PR"
}

run_with_fixture_terminal() {
  python3 - "$@" <<'PY_PTY'
import os
import pty
import subprocess
import sys

master, terminal = pty.openpty()
try:
    result = subprocess.run(
        sys.argv[1:], stdin=terminal, stdout=terminal, stderr=subprocess.PIPE, timeout=10,
    )
    sys.stdout.buffer.write(result.stderr)
    sys.exit(result.returncode)
finally:
    os.close(terminal)
    os.close(master)
PY_PTY
}

test_gh_axi_pr_write_shim_refuses_and_allows() {
  local rec repo home fakebin upstream fork gate out rc log fork_repo expected shim
  local FM_REAL_GH
  rec=$(make_repo pr-shim)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  export FM_REAL_GH="$fakebin/gh"
  log="$home/gh.log"
  : > "$log"
  FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null

  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr create --title safe --body https://example.invalid/owner/widgets/pull/1 2>&1)
  rc=$?
  expect_code 0 "$rc" "gh-axi shim should allow the configured PR repository"
  assert_contains "$out" "DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain" \
    "allowed gh-axi PR did not announce its repository"
  fork_repo=$(jq -er '.repositories.widgets.forkPushUrl | ltrimstr("https://github.com/") | rtrimstr(".git")' \
    "$home/config/repository-policy.json") \
    || fail "could not read the fixture's approved fork URL"
  expected=$(printf '%s\n' 'pr create --title safe --body https://example.invalid/owner/widgets/pull/1' "GH_REPO=$fork_repo")
  [ "$(cat "$log")" = "$expected" ] \
    || fail "allowed gh-axi PR did not forward the original arguments and approved GH_REPO"

  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" api graphql -f query=mutation 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "gh-axi shim should fail closed for unresolvable GraphQL mutations"
  assert_contains "$out" "GraphQL is unavailable in a guarded worker" \
    "GraphQL refusal did not explain why its repository cannot be proven"
  out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" api POST /repos/upstream/widgets/pulls --field title=unsafe 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "positional POST API write should be destination-guarded"
  assert_contains "$out" "pull-request would write to github.com/upstream/widgets" \
    "positional POST API refusal did not identify the unsafe repository"
  out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" api -X=post /repos/upstream/widgets/pulls 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "lower-case API methods should be destination-guarded"
  assert_contains "$out" "pull-request would write to github.com/upstream/widgets" \
    "lower-case method refusal did not identify the unsafe repository"

  git -C "$repo" remote set-url origin git@github.com:captain/widgets.git \
    || fail "could not configure the policy fork as origin"
  : > "$log"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=upstream/widgets GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr create --title unsafe --body unsafe 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "gh-axi should refuse an unapproved GH_REPO with an approved origin"
  assert_contains "$out" "pull-request would write to github.com/upstream/widgets" \
    "gh-axi refusal did not name the unsafe repository"
  [ ! -s "$log" ] || fail "refused gh-axi PR command still reached the real executable"

  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" FAKE_GH_TRACE_REPO=1 \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      env -u GH_HOST -u GH_REPO "$shim" pr create --head topic --title safe --body safe 2>&1); rc=$?
    [ ! -s "$log" ] || fail "${shim##*/} delegated creation without a configured default: $(cat "$log")"
    expect_code 1 "$rc" "creation without a configured default must refuse: $out"
    assert_contains "$out" 'could not preserve the pull-request repository' "the guard did not explain the repository refusal"
  done
  git -C "$repo" config remote.origin.gh-resolved base || fail "could not configure the approved PR default"
  out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    env -u GH_REPO "$GH_AXI_SHIM" pr create --title safe --body safe 2>&1); rc=$?
  expect_code 1 "$rc" "guarded creation must refuse an unverified implicit head: $out"
  assert_contains "$out" 'needs an explicit pull-request head or repository' "the guard did not explain the creation refusal"
  [ ! -s "$log" ] || fail "creation reached the delegate with an unverified implicit head"
  git -C "$repo" config --unset remote.origin.gh-resolved || fail "could not clear the approved PR default"
  git -C "$repo" remote add upstream git@github.com:upstream/widgets.git \
    || fail "could not configure the higher-priority PR remote"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      "$shim" pr comment 1 --body safe 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "an implicit comment must refuse the unapproved first remote: $out"
    assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the guard ignored remote precedence"
    [ ! -s "$log" ] || fail "the implicit comment reached the delegate"
  done

  git -C "$repo" config remote.fork.gh-resolved base || fail "could not configure the approved PR default"
  local switch_marker="$home/pr-recheck-account"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      "$shim" pr comment 1 --body safe 2>&1); rc=$?
    expect_code 0 "$rc" "a configured default should outrank upstream for a numeric PR: $out"
    assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "the guard ignored the configured default"
    assert_contains "$(cat "$log")" 'pr comment 1 --body safe' "the shim changed the implicit PR invocation"
    : > "$log"
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" FAKE_GH_DEFAULT_AFTER_PIN=upstream \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      env -u GH_HOST -u GH_REPO "$shim" pr comment 1 --body safe 2>&1); rc=$?
    expect_code 1 "$rc" "a default repository change during authorization must refuse the write: $out"
    assert_contains "$out" 'repository changed during authorization' "the guard missed a concurrent default change"
    [ ! -s "$log" ] || fail "the default change sent a PR mutation to the delegate"
    git -C "$repo" config --unset remote.upstream.gh-resolved || fail "could not restore the fixture default"
    rm -f "$switch_marker" "$switch_marker.pinned"
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" FAKE_GH_SWITCH_ACCOUNT="$switch_marker" \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      env -u GH_HOST -u GH_REPO "$shim" pr comment 1 --body safe 2>&1); rc=$?
    expect_code 1 "$rc" "an account change during implicit PR repository verification must refuse the write: $out"
    assert_contains "$out" 'account intruder is not captain-approved' "the account check preceded the implicit repository recheck"
    [ ! -s "$log" ] || fail "an unapproved account reached the delegate"
  done

  out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr review -a https://github.com/captain/widgets/pull/1 2>&1); rc=$?
  expect_code 0 "$rc" "an approved PR URL should resolve before the implicit remote: $out"
  assert_contains "$(cat "$log")" 'pr review -a https://github.com/captain/widgets/pull/1' \
    "the explicit PR URL did not reach the delegate"
  : > "$log"

  local selector
  local -a selector_args
  for selector in '-R upstream/widgets' '-R=upstream/widgets' '-Rupstream/widgets' \
    '--repo upstream/widgets' '--repo=upstream/widgets'; do
    read -r -a selector_args <<< "$selector"
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
      FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
      "$GH_SHIM" pr "${selector_args[@]}" comment 1 --body safe 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "an unapproved parent repository selector must be refused: $out"
    assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the parent selector skipped authorization"
    [ ! -s "$log" ] || fail "the unapproved parent selector reached the delegate"
  done
  out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr --repo=captain/widgets edit 1 --body 'private corr=fixture' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a parent selector must still require body inspection: $out"
  assert_contains "$out" 'correlation token' "the parent selector skipped body inspection"

  git -C "$repo" remote set-url origin git@github.com:upstream/widgets.git \
    || fail "could not configure the unapproved origin for PR creation"
  expected=$(printf '%s\n' 'pr create --head topic --title safe --body safe' 'GH_REPO=<unset>')
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" FAKE_GH_BROWSE_FIRST=1 FAKE_GH_TRACE_REPO=1 \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      env -u GH_HOST -u GH_REPO "$shim" pr create --head topic --title safe --body safe 2>&1); rc=$?
    expect_code 0 "$rc" "PR creation should use the configured fork even when browse selects upstream: $out"
    assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "the guard ignored the configured create default"
    [ "$(cat "$log")" = "$expected" ] || fail "${shim##*/} changed the caller's implicit PR selector: $(cat "$log")"
    : > "$log"
  done

  git -C "$repo" config --unset remote.fork.gh-resolved || fail "could not clear the default repository"
  git -C "$repo" config remote.origin.gh-resolved base || fail "could not configure origin as the default"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    git -C "$repo" remote set-url origin git@github.com:captain/widgets.git || fail "could not select the approved origin"
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" \
      FAKE_GH_ORIGIN_AFTER_CHECK=git@github.com:upstream/widgets.git \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      env -u GH_HOST -u GH_REPO "$shim" pr create --head topic --title safe --body safe 2>&1); rc=$?
    expect_code 1 "$rc" "creation must refuse when account lookup changes the configured default: $out"
    assert_contains "$out" 'repository changed during authorization' "the guard missed the changed configured default"
    [ ! -s "$log" ] || fail "creation reached the delegate after the configured default changed"
  done
  git -C "$repo" config remote.upstream.url git@github.com:captain/widgets.git \
    || fail "could not configure the approved first remote"
  local action accounts="$home/create-accounts"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for action in create new; do
      if [ "$shim" = "$GH_AXI_SHIM" ] && [ "$action" = new ]; then continue; fi
      out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" GH_ACCOUNT_LOG="$accounts" FAKE_GH_BROWSE_FIRST=1 \
        FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
        env -u GH_HOST -u GH_REPO "$shim" pr "$action" --head topic --title safe --body safe 2>&1); rc=$?
      expect_code 1 "$rc" "PR $action should refuse the configured default when browse selects the approved repository: $out"
      assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the guard missed the configured create default"
      [ ! -e "$accounts" ] || fail "creation reached account lookup for an unapproved default"
      [ ! -s "$log" ] || fail "creation reached the delegate for an unapproved default"
    done
  done
  git -C "$repo" config --unset remote.origin.gh-resolved || fail "could not clear the unapproved PR default"
  if command -v python3 >/dev/null 2>&1; then
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" GH_FORCE_TTY= GH_PROMPT_DISABLED= \
      FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
      run_with_fixture_terminal "$GH_SHIM" pr create --title safe --body safe); rc=$?
    [ "$rc" -ne 0 ] || fail "an interactive PR without a configured default must refuse an unproven destination"
    assert_contains "$out" 'could not preserve the pull-request repository' "the guard lost the caller terminal state"
    [ ! -s "$log" ] || fail "the interactive implicit create reached the delegate"
    git -C "$repo" config remote.upstream.gh-resolved base || fail "could not configure the approved PR default"
    mkdir -p "$repo/.github"
    printf 'Checkout-specific body\n' > "$repo/.github/PULL_REQUEST_TEMPLATE.md"
    local body_options
    local -a body_args
    for action in create new; do
      for body_options in '' '-T=local.md' '--fill --fill=false'; do
        read -r -a body_args <<< "$body_options"
        out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" GH_ACCOUNT_LOG="$accounts" GH_FORCE_TTY= GH_PROMPT_DISABLED= \
          FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
          run_with_fixture_terminal "$GH_SHIM" pr "$action" --head topic --title safe \
          ${body_args[@]+"${body_args[@]}"}); rc=$?
        expect_code 1 "$rc" "implicit native $action must refuse unresolved local template selection: $out"
        assert_contains "$out" 'cannot preserve checkout-local template selection' "the guard silently replaced local template selection"
        [ ! -e "$accounts" ] || fail "unresolved template selection reached account lookup"
        [ ! -s "$log" ] || fail "unresolved template selection reached the delegate"
      done
    done
    for body_options in '--body safe' '-f' '--web --template local.md'; do
      read -r -a body_args <<< "$body_options"
      out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" GH_FORCE_TTY= GH_PROMPT_DISABLED= \
        FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
        run_with_fixture_terminal "$GH_SHIM" pr create --head topic --title safe "${body_args[@]}"); rc=$?
      expect_code 0 "$rc" "caller-selected create body or template behavior should still delegate: $out"
      assert_contains "$(cat "$log")" "pr create --head topic --title safe $body_options" "the delegate lost the selected body behavior"
      : > "$log"
    done
    git -C "$repo" config --unset remote.upstream.gh-resolved || fail "could not clear the approved PR default"
  fi

  git -C "$repo" remote add enterprise https://enterprise.example/upstream/widgets.git \
    || fail "could not configure the second host"
  git -C "$repo" config remote.enterprise.gh-resolved base || fail "could not set the Enterprise PR default"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(cd "$repo" && FM_HOME="$home" GH_AXI_LOG="$log" FAKE_GH_BROWSE_FIRST=1 \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      "$shim" pr create --head topic --title safe --body safe 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "pinning must preserve the original unapproved Enterprise default: $out"
    assert_contains "$out" 'pull-request would write to enterprise.example/upstream/widgets' "the pin filtered out the configured default"
    [ ! -s "$log" ] || fail "the unapproved Enterprise default reached the delegate"
  done
  pass "delivery guard: gh-axi PR writes are refused or allowed by the same durable target"
}

test_github_shims_use_effective_host() (
  local rec repo home fakebin upstream fork gate out rc shim method expected fixture_path header endpoint
  local -a method_args header_args
  local source selector
  rec=$(make_repo effective-host)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  cd "$repo" || fail "could not enter the delivery fixture"
  unset GH_HOST
  export FM_HOME="$home" GH_REPO=captain/widgets GH_CONFIG_DIR="$home/gh"
  fixture_path="$fakebin:$PATH"
  export FM_DELIVERY_GUARD_ROOT="$ROOT"
  export FM_REAL_GH="$fakebin/gh" FM_REAL_GH_AXI="$fakebin/gh-axi"
  export GH_ACCOUNT_LOG="$home/accounts" GH_AXI_LOG="$home/wrapper-writes"
  mkdir -p "$GH_CONFIG_DIR"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FAKE_GH_PROFILE_LOG:-}" ]; then
  printf 'gh %s\n' "$1" >> "$FAKE_GH_PROFILE_LOG"
fi
host=${GH_HOST:-$(sed -n 's/^"\([a-z.]*\)":.*$/\1/p' "$GH_CONFIG_DIR/hosts.yml")}
case "$host" in *$'\n'*) host=github.com ;; esac
if [ "${1:-}:${2:-}" = auth:token ]; then exit 97; fi
if [ "$*" = browse ]; then
  case "${GH_REPO:-}" in
    */*/*)
      target=${GH_REPO#www.}
      printf 'https://%s\n' "$target"
      ;;
    */*)
      printf 'https://%s/%s\n' "${host#www.}" "$GH_REPO"
      ;;
    *)
      if [ "$(git config --get remote.fork.gh-resolved)" = base ]; then
        git remote get-url fork
      elif [ "${GH_HOST:-}" = enterprise.example ] ||
        { [ -z "${GH_HOST:-}" ] && [ "$(git config --get remote.enterprise.gh-resolved)" = base ]; }; then
        git remote get-url enterprise
      else
        git remote get-url origin
      fi
      ;;
  esac
  exit 0
fi
if [ "${1:-}:${2:-}:${3:-}" = config:list:--host ]; then
  api_host=''
  if [ "$4" = "${FAKE_GH_ALIAS_FOR:-}" ] || [ -f "${FAKE_GH_STREAM_ALIAS:-}" ] ||
    [ -f "${FAKE_GH_SWITCH_TRANSPORT:-}" ] || [ -f "${FAKE_GH_TRANSPORT_ON_ACCOUNT:-}" ]; then
    api_host=api-alias.example
  fi
  if [ -n "${FAKE_GH_REPLACE_INPUT:-}" ]; then
    printf '%s\n' '{"body":"replacement corr=after-inspection"}' > "$FAKE_GH_REPLACE_INPUT"
  fi
  printf 'git_protocol=ssh\napi_host=%s\n' "$api_host"
  exit 0
fi
if [ "$*" = 'config get http_unix_socket' ]; then
  if [ -n "${FAKE_GH_SOCKET:-}" ] || [ -f "${FAKE_GH_SOCKET_ON_ACCOUNT:-}" ]; then
    printf '%s\n' "${FAKE_GH_SOCKET:-fixture.sock}"
  fi
  exit 0
fi
if [ -n "${FAKE_GH_FILTER_LOG:-}" ] && [ "${1:-}" = api ]; then
  shift
  path='' method='' filter='' template='' input='' selector='' request_host=$host
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --method|-X) method=$2; shift ;;
      --method=*|-X=*) method=${1#*=} ;;
      -X?*) method=${1#-X} ;;
      --jq) filter=$2; shift ;;
      --template) template=$2; shift ;;
      --input) input=$2; shift ;;
      --input=*) input=${1#*=} ;;
      --repo) selector=$2; shift ;;
      --hostname) request_host=$2; shift ;;
      --hostname=*) request_host=${1#*=} ;;
      /*) path=$1 ;;
      *) exit 2 ;;
    esac
    shift
  done
  case "$method" in GET|HEAD) ;; *) exit 2 ;; esac
  printf '%s %s\n' "$method" "$path" >> "$FAKE_GH_FILTER_LOG"
  if [ -n "$selector" ]; then
    printf 'unknown flag: --repo\n' >&2
    exit 1
  fi
  if [ -n "${FAKE_GH_FILTER_INPUT:-}" ]; then
    [ "$input" = - ] && cmp -s "$FAKE_GH_FILTER_INPUT" - || exit 2
  elif [ -n "$input" ]; then
    [ "$input" = - ] && [ "$(cat)" = 'filtered read input' ] || exit 2
  fi
  if [ "$method" = HEAD ]; then
    [ -z "$filter$template" ] &&
      [ "$request_host$path:${GH_REPO:-}" = 'github.com/repos/{owner}/{repo}/issues:captain/widgets' ]
    exit $?
  fi
  [ -n "$filter$template" ] || exit 2
  if [ -n "$template" ]; then
    [ "$template" = '{{range .}}{{.body}}{{end}}' ] || exit 2
    filter='.[].body'
  fi
  case "$path:${GH_REPO:-}" in
    '/repos/{owner}/{repo}/issues:captain/widgets')
      printf '%s\n' '[{"title":"not selected","body":"captain issue body"}]' ;;
    '/repos/{owner}/{repo}/issues:')
      if [ "${FAKE_GH_API_FIRST_REMOTE:-}" = 1 ]; then
        context=$(git remote get-url origin) || exit 2
      else
        context=$("$0" browse) || exit 2
      fi
      context=${context#*://}
      case "$request_host/${context#*/}" in
        github.com/upstream/widgets)
          printf '%s\n' '[{"title":"not selected","body":"upstream issue body"}]' ;;
        enterprise.example/configured/enterprise-widgets)
          printf '%s\n' '[{"title":"not selected","body":"Enterprise default issue body"}]' ;;
        enterprise.example/captain/widgets)
          printf '%s\n' '[{"title":"not selected","body":"Other repository issue body"}]' ;;
        *) exit 2 ;;
      esac ;;
    '/repos/upstream/widgets/issues:')
      printf '%s\n' '[{"title":"not selected","body":"upstream issue body"}]' ;;
    '/repos/upstream/widgets/issues/7/comments:captain/widgets')
      printf '%s\n' '[{"id":42,"body":"legacy comment body","author":"fixture"}]' ;;
    *) exit 2 ;;
  esac | jq -r "$filter"
  exit $?
fi
if [ "$*" = 'repo set-default --view' ]; then
  if [ "$(git config --get remote.enterprise.gh-resolved)" = base ]; then
    printf 'configured/enterprise-widgets\n'
  fi
  exit 0
fi
if [ "${1:-}:${2:-}" = pr:view ]; then
  [ -z "${FAKE_GH_SWITCH_ACCOUNT:-}" ] || touch "$FAKE_GH_SWITCH_ACCOUNT"
  [ -z "${FAKE_GH_SWITCH_TRANSPORT:-}" ] || touch "$FAKE_GH_SWITCH_TRANSPORT"
  number=7
  head=${FAKE_GH_HEAD_REPO:-}
  if [ -n "${FAKE_GH_PR_LOOKUPS:-}" ]; then
    if [ -s "$FAKE_GH_PR_LOOKUPS" ]; then
      number=8
      head=upstream/widgets
    fi
    printf '%s\n' "$*" >> "$FAKE_GH_PR_LOOKUPS"
  fi
  [ "${CLICOLOR_FORCE:-}" != 1 ] || printf '\033[32m'
  owner=''
  case "${4:-}" in *headRepositoryOwner*) owner=${head%%/*} ;; esac
  jq -nc --arg owner "$owner" --arg name "${head#*/}" --argjson number "$number" \
    '{url:("https://github.com/captain/widgets/pull/" + ($number | tostring)),number:$number,
      headRepository:{id:"fixture",name:$name},headRepositoryOwner:{login:$owner}}'
  exit 0
fi
if [ "${1:-}:${2:-}" = pr:update-branch ] && [ -n "${FAKE_GH_PR_LOOKUPS:-}" ]; then
  if [ "${3:-}" = https://github.com/captain/widgets/pull/7 ]; then
    printf 'updated PR 7 in github.com/captain/widgets\n'
  else
    "$0" pr view | jq -r '"updated PR \(.number)"'
  fi
fi
if [ "${1:-}:${2:-}:${3:-}:${4:-}" = api:--method:GET:repos/captain/widgets/pulls/7 ]; then
  [ -z "${FAKE_GH_SWITCH_ACCOUNT:-}" ] || touch "$FAKE_GH_SWITCH_ACCOUNT"
  [ -z "${FAKE_GH_SWITCH_TRANSPORT:-}" ] || touch "$FAKE_GH_SWITCH_TRANSPORT"
  [ "${CLICOLOR_FORCE:-}" != 1 ] || printf '\033[32m'
  printf '%s\n' "${FAKE_GH_HEAD_REPO:-}"
  exit 0
fi
printf 'delegated to %s\n' "$host"
printf 'GH_HOST=%s\n' "${GH_HOST-<unset>}"
printf 'GH_REPO=%s\n' "${GH_REPO-<unset>}"
printf 'arg=%s\n' "$@"
case " $* " in *' --input - '*) cat ;; esac
if [ -n "${FAKE_GH_READ_PAYLOAD:-}" ]; then
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --input|--body-file) cat -- "$2"; shift ;;
      --input=*|--body-file=*) cat -- "${1#*=}" ;;
      --field) case "$2" in *=@*) cat -- "${2#*=@}" ;; esac; shift ;;
      -F*=@*|--field=*=@*) cat -- "${1#*=@}" ;;
    esac
    shift
  done
fi
SH
  PATH="$fixture_path" "$GUARD" arm widgets "$repo" >/dev/null || fail "could not arm the host fixture"

  local profile_log="$home/profile-delegates" override="$fakebin/profile-gh"
  cat > "$override" <<'SH'
#!/usr/bin/env bash
printf 'override %s\n' "$1" >> "$FAKE_GH_PROFILE_LOG"
case "$*" in 'config list --host '*|'config get http_unix_socket') exit 0 ;; esac
printf 'override read result\n'
SH
  chmod +x "$override"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(PATH="$fixture_path" GH_BIN="$override" FAKE_GH_PROFILE_LOG="$profile_log" \
      "$shim" pr comment 7 --body safe 2>&1); rc=$?
    expect_code 1 "$rc" "a guarded PR write must refuse a separate CLI profile: $out"
    assert_contains "$out" 'with GH_BIN set' "the PR write did not reject the profile override"
    out=$(printf '{}\n' | PATH="$fixture_path" GH_BIN="$override" FAKE_GH_PROFILE_LOG="$profile_log" \
      "$shim" api -XPOST /repos/captain/widgets/pulls --input - 2>&1); rc=$?
    expect_code 1 "$rc" "a guarded REST write must refuse a separate CLI profile: $out"
    assert_contains "$out" 'with GH_BIN set' "the REST write did not reject the profile override"
  done
  out=$(PATH="$fixture_path" GH_BIN="$override" FAKE_GH_PROFILE_LOG="$profile_log" env -u GH_REPO \
    "$GH_AXI_SHIM" api POST /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 1 "$rc" "a wrapper-delegated write must refuse a separate CLI profile: $out"
  assert_contains "$out" 'with GH_BIN set' "the wrapper write did not reject the profile override"
  local authorization
  local -a authorization_args
  for authorization in check-pr pr-target check-push; do
    case "$authorization" in
      check-pr) authorization_args=(check-pr "$repo" github.com/captain/widgets) ;;
      pr-target) authorization_args=(pr-target "$repo") ;;
      check-push) authorization_args=(check-push "$repo" fork https://github.com/captain/widgets.git) ;;
    esac
    out=$(PATH="$fixture_path" GH_BIN="$override" FAKE_GH_PROFILE_LOG="$profile_log" FAKE_GH_ALIAS_FOR=github.com \
      "$GUARD" "${authorization_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "shared repository authorization must refuse an override for $authorization: $out"
    assert_contains "$out" 'repository authorization with GH_BIN set' "repository authorization missed the CLI profile override"
  done
  [ ! -e "$profile_log" ] || fail "a write with GH_BIN set reached a probe or delegate"
  out=$(PATH="$fixture_path" GH_BIN="$override" FAKE_GH_PROFILE_LOG="$profile_log" \
    FAKE_GH_FILTER_LOG="$home/profile-read" env -u GH_REPO "$GH_AXI_SHIM" api GET \
    /repos/captain/widgets/issues --jq '.[].body' 2>&1); rc=$?
  expect_code 0 "$rc" "a wrapper read should retain its profile override: $out"
  [ "$out" = 'override read result' ] || fail "the wrapper read lost its CLI profile"
  : > "$profile_log"
  out=$(printf '%s\n' 'read input' | PATH="$fixture_path" GH_BIN="$override" FAKE_GH_PROFILE_LOG="$profile_log" \
    env -u GH_REPO "$GH_AXI_SHIM" api GET /repos/captain/widgets/issues --input - 2>&1); rc=$?
  expect_code 1 "$rc" "legacy wrapper should report unsupported input without changing profiles: $out"
  assert_contains "$out" 'unknown flag --input' "the legacy wrapper did not retain its input validation"
  [ "$(cat "$profile_log")" = 'gh-axi api' ] || fail "the legacy read switched away from the wrapper"
  out=$(PATH="$fixture_path" GH_BIN="$FM_REAL_GH" "$GH_SHIM" pr comment 7 --body safe 2>&1); rc=$?
  expect_code 1 "$rc" "a guarded write must refuse even a matching GH_BIN override: $out"
  assert_contains "$out" 'with GH_BIN set' "the write accepted a matching override"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the wrapper read reached write authorization"

  local stream_alias="$home/stream-alias" real_cat
  real_cat=$(command -v cat)
  cat > "$fakebin/cat" <<'SH'
#!/usr/bin/env bash
if [ -n "${FAKE_GH_STREAM_ALIAS:-}" ]; then
  if [ "$#" -eq 0 ] || [[ "${2:-}" = /dev/fd/* ]]; then
    touch "$FAKE_GH_STREAM_ALIAS"
  fi
fi
exec "$FAKE_GH_REAL_CAT" "$@"
SH
  chmod +x "$fakebin/cat"
  export FAKE_GH_REAL_CAT="$real_cat"
  local -a stream_args
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for source in pr comment revert json field; do
      case "$source" in
        pr) stream_args=(pr create --title safe --body-file -) ;;
        comment) stream_args=(pr comment 7 --body-file -) ;;
        revert)
          [ "$shim" = "$GH_SHIM" ] || continue
          stream_args=(pr revert 7 --body-file -) ;;
        json) stream_args=(api -XPOST /repos/captain/widgets/pulls --input -) ;;
        field)
          [ "$shim" = "$GH_SHIM" ] || continue
          stream_args=(api -XPOST /repos/captain/widgets/pulls --field 'body=@-') ;;
      esac
      rm -f "$stream_alias"
      out=$(printf '%s\n' '{"body":"safe stdin"}' | PATH="$fixture_path" GH_HOST=github.com \
        FAKE_GH_STREAM_ALIAS="$stream_alias" "$shim" "${stream_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "a transport change during input should refuse the write: $out"
      assert_contains "$out" 'alternate GitHub API host' "the transport check ran before reading $source input"
      assert_not_contains "$out" 'delegated to' "a write with a changed transport reached native gh"
      [ ! -e "$GH_AXI_LOG" ] || fail "a write with a changed transport reached gh-axi"
    done
  done

  rm -f "$stream_alias"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_READ_PAYLOAD=1 FAKE_GH_STREAM_ALIAS="$stream_alias" \
    "$GH_SHIM" pr create --title safe --body-file <(printf '%s\n' 'Rendered body') 2>&1); rc=$?
  expect_code 1 "$rc" "a transport change while capturing a PR body file should refuse the write: $out"
  assert_contains "$out" 'alternate GitHub API host' "the transport check ran before opening the PR body stream"
  assert_not_contains "$out" 'delegated to' "the delegate reached a changed transport after opening a PR body file"

  out=$(PATH="$fixture_path" GH_HOST=github.com GH_REPO=captain/user "$GH_SHIM" api -XPOST '/{repo}/keys' 2>&1); rc=$?
  expect_code 0 "$rc" "an account endpoint should keep native delegation: $out"
  assert_contains "$out" 'arg=/{repo}/keys' "the guard rewrote an account endpoint without repository authorization"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an account endpoint reached repository authorization"

  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    printf '"enterprise.example":\n    user: fixture\n' > "$GH_CONFIG_DIR/hosts.yml"
    out=$({ if [ "$shim" = "$GH_AXI_SHIM" ]; then
      PATH="$fixture_path" "$shim" api POST /repos/captain/widgets/pulls
    else
      PATH="$fixture_path" "$shim" api -X POST /repos/captain/widgets/pulls
    fi; } 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "an unapproved configured host should be refused: $out"
    assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' \
      "the guard did not authorize against the configured host"
    [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an unapproved destination reached the account lookup"
  done
  out=$(PATH="$fixture_path" "$GH_AXI_SHIM" pr create --title safe --body safe 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a PR with a bare GH_REPO must use the configured CLI host"
  assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' \
    "PR authorization ignored the configured host"

  out=$(PATH="$fixture_path" GH_HOST=enterprise.example "$GH_SHIM" pr --repo captain/widgets new \
    --title safe --body safe 2>&1); rc=$?
  expect_code 1 "$rc" "the native new alias must authorize the same destination as create: $out"
  assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' "pr new skipped target authorization"
  assert_not_contains "$out" 'delegated to' "an unapproved pr new reached the delegate"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" pr new --title safe --body 'private corr=alias' 2>&1); rc=$?
  expect_code 1 "$rc" "the native new alias must inspect the PR body: $out"
  assert_contains "$out" 'correlation token' "pr new skipped body inspection"

  local action
  for action in lock unlock; do
    out=$(PATH="$fixture_path" "$GH_SHIM" pr "$action" 7 2>&1); rc=$?
    expect_code 1 "$rc" "an unapproved configured host must refuse PR $action: $out"
    assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' "PR $action bypassed host policy"
    out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" pr "$action" \
      https://enterprise.example/captain/widgets/issues/7 2>&1); rc=$?
    expect_code 1 "$rc" "an explicit unapproved issue URL must refuse PR $action: $out"
    assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' "PR $action ignored its URL host"
    assert_not_contains "$out" 'delegated to' "unapproved PR $action reached the delegate"
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" pr -R captain/widgets \
    lock -r resolved https://github.com/captain/widgets/pull/7 2>&1); rc=$?
  expect_code 0 "$rc" "an approved lock with a reason should delegate: $out"
  assert_contains "$out" 'arg=https://github.com/captain/widgets/pull/7' "the authorized lock URL was not forwarded"

  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" --repo upstream/widgets \
    pr comment 7 --body safe 2>&1); rc=$?
  expect_code 1 "$rc" "a leading repository selector must go through PR authorization: $out"
  assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the leading selector skipped PR policy"
  assert_not_contains "$out" 'delegated to' "the unapproved PR reached the delegate"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" -Rcaptain/widgets --body safe \
    pr comment 7 2>&1); rc=$?
  expect_code 0 "$rc" "an approved leading PR selector and body should delegate: $out"
  assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "the leading selector missed PR authorization"
  assert_contains "$out" 'arg=-Rcaptain/widgets' "the caller's repository selector was lost"
  assert_contains "$out" 'arg=safe' "the leading body was lost"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" -X POST api /repos/upstream/widgets/pulls 2>&1); rc=$?
  expect_code 1 "$rc" "a leading method must go through REST authorization: $out"
  assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the leading method skipped REST policy"
  assert_not_contains "$out" 'delegated to' "the unapproved REST call reached the delegate"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" -X=POST api /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 0 "$rc" "an approved leading REST method should delegate: $out"
  assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "the leading method missed REST authorization"
  assert_contains "$out" 'arg=-X=POST' "the delegate lost the caller's method"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" -XPOST api -iXGET /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 0 "$rc" "native gh uses the last method option: $out"
  assert_not_contains "$out" 'repository=github.com/captain/widgets account=captain' "the leading write method overrode a later read"
  expected=$(printf 'arg=-XPOST\narg=api\narg=-iXGET')
  assert_contains "$out" "$expected" "the native read's original arguments changed"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" --json number pr view 7 2>&1); rc=$?
  expect_code 0 "$rc" "a leading read option should reach native gh: $out"
  expected=$(printf 'arg=--json\narg=number\narg=pr\narg=view')
  assert_contains "$out" "$expected" "the PR read's original arguments changed"

  for method in -XPOST -X=POST '-X POST'; do
    read -r -a method_args <<< "$method"
    out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" api "${method_args[@]}" '/repos/{owner}/{repo}/pulls' \
      --field 'title={owner}/{repo}' 2>&1); rc=$?
    expect_code 0 "$rc" "the raw REST write should succeed with $method: $out"
    assert_contains "$out" 'delegated to github.com' "the explicit environment host was not pinned"
    assert_contains "$out" 'GH_REPO=captain/widgets' "raw REST lost its placeholder context"
    assert_contains "$out" 'arg=/repos/captain/widgets/pulls' "raw REST did not bind the expanded native endpoint"
    assert_contains "$out" 'arg=title=captain/widgets' "raw REST did not bind the native field"
    case "$out" in *'arg=--repo'*) fail "raw REST unexpectedly injected a repository flag" ;; esac
  done

  for method in -iXPOST -iX=POST '-iX POST'; do
    read -r -a method_args <<< "$method"
    out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" api "${method_args[@]}" \
      /repos/captain/widgets/pulls 2>&1); rc=$?
    expect_code 1 "$rc" "the wrapper must refuse the native bundle $method: $out"
    assert_contains "$out" 'could not resolve the GitHub API request' "the bundle reached wrapper fallback"
    assert_not_contains "$out" 'delegated to' "the wrapper forwarded the native bundle"
    out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" api "${method_args[@]}" \
      /repos/captain/widgets/pulls 2>&1); rc=$?
    expect_code 0 "$rc" "native gh should retain the bundle $method: $out"
    assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "the native bundle skipped write authorization"
    assert_contains "$out" "arg=${method_args[0]}" "the native delegate lost the grouped flag"
  done
  out=$(printf '%s\n' 'read input' | PATH="$fixture_path" env -u GH_REPO "$GH_AXI_SHIM" api -iXGET \
    /repos/upstream/widgets/issues --input - 2>&1); rc=$?
  expect_code 1 "$rc" "the legacy stdin fallback must refuse bundled methods: $out"
  assert_contains "$out" 'could not resolve the GitHub API request' "the bundle reached the stdin fallback"
  assert_not_contains "$out" 'delegated to' "the wrapper forwarded the native read bundle"
  for header in '-iFtitle=safe' '-iHAccept:application/json' '-iq.name' '-it={{.name}}'; do
    out=$(printf '%s\n' '{"body":"safe stdin"}' | PATH="$fixture_path" GH_HOST=github.com \
      "$GH_AXI_SHIM" api -XPOST /repos/captain/widgets/pulls --input - "$header" 2>&1); rc=$?
    expect_code 1 "$rc" "the wrapper must refuse the native group $header: $out"
    assert_contains "$out" 'could not resolve the GitHub API request' "a native group reached wrapper fallback"
    assert_not_contains "$out" 'delegated to' "the wrapper forwarded the native group"
  done

  for endpoint in '/repos/:owner/:repo/pulls' '/repos/{owner}/:repo/pulls'; do
    out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" api -XPOST "$endpoint" 2>&1); rc=$?
    expect_code 0 "$rc" "the authorized endpoint should expand each supported owner and repository form: $out"
    assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "a placeholder endpoint was not authorized"
    assert_contains "$out" 'arg=/repos/captain/widgets/pulls' "the delegate did not receive the authorized endpoint"
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com GH_REPO=captain/other "$GH_AXI_SHIM" api -XPOST \
    /repos/:owner/:repo/pulls 2>&1); rc=$?
  expect_code 1 "$rc" "colon placeholders must authorize their expanded repository: $out"
  assert_contains "$out" 'pull-request would write to github.com/captain/other' "colon placeholders bypassed the repository policy"
  assert_not_contains "$out" 'delegated to' "an unapproved expanded route reached the delegate"

  local original_origin approved_origin=https://github.com/captain/widgets
  local new_origin=https://github.com/upstream/widgets
  original_origin=$(git remote get-url origin) || fail "could not read the fixture origin"
  git remote set-url origin "$new_origin" || fail "could not configure the first API remote"
  git remote set-url fork "$approved_origin" || fail "could not configure the approved PR remote"
  git config remote.fork.gh-resolved base || fail "could not configure the PR default"
  out=$(GH_HOST=github.com env -u GH_REPO "$fakebin/gh" browse) || fail "could not resolve the fixture PR default"
  [ "$out" = "$approved_origin" ] || fail "the fixture PR default should select the approved repository"
  out=$(GH_HOST=github.com FAKE_GH_API_FIRST_REMOTE=1 FAKE_GH_FILTER_LOG="$home/first-remote" env -u GH_REPO \
    "$fakebin/gh" api -XGET '/repos/{owner}/{repo}/issues' --jq '.[].body') || fail "could not read the fixture API default"
  [ "$out" = 'upstream issue body' ] || fail "the fixture API default should select the first remote"
  rm -f "$GH_ACCOUNT_LOG"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for source in endpoint field; do
      case "$source" in
        endpoint) stream_args=('/repos/{owner}/{repo}/pulls' --input -) ;;
        field) stream_args=(/repos/captain/widgets/pulls --field 'title=:owner/:repo') ;;
      esac
      out=$(printf '{}\n' | PATH="$fixture_path" GH_HOST=github.com FAKE_GH_API_FIRST_REMOTE=1 env -u GH_REPO \
        "$shim" api -XPOST "${stream_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "a PR default cannot authorize an implicit API $source: $out"
      assert_contains "$out" 'requires explicit GH_REPO' "the guard accepted an ambiguous API placeholder"
      assert_not_contains "$out" 'delegated to' "an implicit API placeholder reached native gh"
      assert_not_contains "$out" 'wrapper API:' "an implicit API placeholder reached gh-axi"
    done
  done
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an implicit API placeholder reached account lookup"
  git config --unset remote.fork.gh-resolved || fail "could not clear the fixture PR default"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    git remote set-url origin "$approved_origin" || fail "could not select the approved placeholder context"
    if [ "$shim" = "$GH_SHIM" ]; then
      out=$(printf '{"body":"safe stdin"}\n' | PATH="$fixture_path" GH_HOST=github.com FAKE_GH_ORIGIN_AFTER_CHECK="$new_origin" \
        "$shim" api --method POST '/repos/{owner}/{repo}/pulls?owner=:owner' \
        '-Ftitle={owner}/{repo}' --input - 2>&1); rc=$?
      assert_contains "$out" 'arg=/repos/captain/widgets/pulls?owner=captain' "the native request could re-expand against the changed origin"
      assert_contains "$out" 'arg=-Ftitle=captain/widgets' "the native field could re-expand against the changed origin"
      assert_contains "$out" '{"body":"safe stdin"}' "binding the route lost the piped input"
    else
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 FAKE_GH_ORIGIN_AFTER_CHECK="$new_origin" \
        "$shim" api POST '--field=title=:owner/:repo' '/repos/{owner}/{repo}/pulls?owner=:owner' 2>&1); rc=$?
      assert_contains "$out" 'wrapper API: api POST --field=title=captain/widgets /repos/captain/widgets/pulls?owner=captain' \
        "the wrapper request could re-expand against the changed origin"
    fi
    expect_code 0 "$rc" "the approved endpoint should survive a repository change after authorization: $out"
    [ "$(git remote get-url origin)" = "$new_origin" ] || fail "the fixture did not change origin after the endpoint lookup"
  done
  git remote set-url origin "$original_origin" || fail "could not restore the fixture origin"

  out=$(PATH="$fixture_path" GH_HOST=github.com GH_REPO=captain/null "$GH_SHIM" api -XPOST \
    /repos/captain/widgets/pulls --field 'title={repo}' 2>&1); rc=$?
  expect_code 1 "$rc" "an expanded string must not be sent as JSON null: $out"
  assert_contains "$out" 'could not preserve the string type' "a bound typed field changed its meaning"

  out=$(printf '{"body":"safe stdin"}\n' | PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" api POST \
    /repos/captain/widgets/pulls --input - 2>&1); rc=$?
  expect_code 0 "$rc" "piped raw REST write should succeed: $out"
  expected=$(printf 'arg=--method\narg=POST')
  assert_contains "$out" "$expected" "positional method did not reach native gh as an option"
  assert_contains "$out" '{"body":"safe stdin"}' "inspected REST input did not reach the delegate"
  assert_contains "$(cat "$GH_ACCOUNT_LOG")" github.com "account lookup ignored the pinned host"

  rm -f "$GH_ACCOUNT_LOG"
  out=$(PATH="$fixture_path" "$GH_SHIM" api /repos/upstream/widgets/pulls -it POST 2>&1); rc=$?
  expect_code 0 "$rc" "filtered read should keep its native delegate: $out"
  assert_contains "$out" 'delegated to enterprise.example' "filtered read should retain its original host resolution"
  expected=$(printf 'arg=-it\narg=POST')
  assert_contains "$out" "$expected" "the native delegate did not receive the literal template unchanged"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a filtered read reached the write account check"
  local filter_log="$home/filter-native"
  out=$(PATH="$fixture_path" FAKE_GH_MODERN=1 FAKE_GH_FILTER_LOG="$filter_log" env -u GH_REPO \
    "$GH_AXI_SHIM" api GET /repos/upstream/widgets/issues \
    --jq '.[].body' --full 2>&1); rc=$?
  expect_code 0 "$rc" "filtered wrapper reads should accept the documented --full option: $out"
  [ "$out" = 'upstream issue body' ] || fail "the wrapper did not return the native filtered result: $out"
  assert_contains "$(cat "$filter_log")" 'GET /repos/upstream/widgets/issues' "the wrapper did not call native gh"
  out=$(printf '%s\n' 'read input' | PATH="$fixture_path" FAKE_GH_VERSION=0.1.31 env -u GH_REPO "$GH_AXI_SHIM" api GET \
    /repos/upstream/widgets/issues --input - --full 2>&1); rc=$?
  expect_code 1 "$rc" "legacy stdin fallback must refuse --full: $out"
  assert_contains "$out" 'unsupported API option for legacy gh-axi fallback' "fallback accepted a wrapper-only option"
  assert_not_contains "$out" 'delegated to' "a read with --full reached the native fallback"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 "$GH_AXI_SHIM" api PATCH \
    /repos/captain/widgets/pulls/7 --full 2>&1); rc=$?
  expect_code 1 "$rc" "legacy GH_REPO fallback must refuse --full: $out"
  assert_contains "$out" 'unsupported API option for legacy gh-axi fallback' "fallback accepted a wrapper-only option"
  assert_not_contains "$out" 'delegated to' "a write with --full reached the native fallback"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a filtered wrapper read reached the write account check"

  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for endpoint in 'https://api.github.com/repos/captain/widgets/pulls' \
      'https://enterprise.example/api/v3/repos/upstream/widgets/pulls' 'https://api.github.com/user' \
      'https://api.github.com/graphql/' 'https://enterprise.example/api/graphql'; do
      out=$(PATH="$fixture_path" GH_HOST=github.com "$shim" api -X POST "$endpoint" 2>&1); rc=$?
      [ "$rc" -ne 0 ] || fail "the unprovable repository request should be refused: $out"
      assert_contains "$out" 'could not resolve the GitHub API repository' "write bypassed repository authorization"
      assert_not_contains "$out" 'delegated to' "the unprovable write reached native gh"
    done
    if [ "$shim" = "$GH_AXI_SHIM" ]; then
      out=$(PATH="$fixture_path" env -u GH_REPO "$shim" api PATCH /user 2>&1); rc=$?
      assert_contains "$out" 'wrapper API: api PATCH /user' "the relative account write changed delegates"
    else
      out=$(PATH="$fixture_path" "$shim" api --method PATCH /user 2>&1); rc=$?
      assert_contains "$out" 'delegated to enterprise.example' "the relative account write did not reach native gh"
    fi
    expect_code 0 "$rc" "a relative account write should retain main's behavior: $out"
    [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a relative account write reached repository authorization"
    out=$(PATH="$fixture_path" env -u GH_REPO "$shim" api 'https://api.github.com/graphql' 2>&1); rc=$?
    expect_code 0 "$rc" "absolute reads should pass through without write authorization: $out"
    assert_contains "$out" 'https://api.github.com/graphql' "the absolute read did not reach its delegate"
    [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an absolute read reached repository authorization"
    out=$(PATH="$fixture_path" env -u GH_REPO "$shim" api /api/graphql 2>&1); rc=$?
    expect_code 0 "$rc" "the relative REST path api/graphql should stay with its delegate: $out"
    assert_contains "$out" '/api/graphql' "the relative REST path was not delegated"
    for endpoint in 'graphql' '/graphql?query=fixture'; do
      out=$(PATH="$fixture_path" "$shim" api "$endpoint" 2>&1); rc=$?
      [ "$rc" -ne 0 ] || fail "the GraphQL request should be refused: $out"
      assert_contains "$out" 'GraphQL is unavailable' "GraphQL spelling bypassed the guard"
    done
    for header in '--header Authorization:fixture' '--header=aUtHoRiZaTiOn:fixture' \
      '-H Authorization:fixture' '-H=Authorization:fixture' '-HAuthorization:fixture' \
      '-iHAuthorization:fixture'; do
      read -r -a header_args <<< "$header"
      out=$(PATH="$fixture_path" GH_HOST=github.com "$shim" api -XPOST /repos/captain/widgets/pulls "${header_args[@]}" 2>&1); rc=$?
      [ "$rc" -ne 0 ] || fail "custom write credentials should be refused: $out"
      case "$shim:$header" in
        "$GH_AXI_SHIM":-iH*) assert_contains "$out" 'could not resolve the GitHub API request' "the wrapper accepted a grouped header" ;;
        "$GH_AXI_SHIM":-H*) assert_contains "$out" 'unsupported API option for legacy gh-axi fallback' "the wrapper accepted a native header alias" ;;
        *) assert_contains "$out" 'cannot use custom credentials' "a header form bypassed the credential check" ;;
      esac
      assert_not_contains "$out" 'fixture' "credential override refusal disclosed the caller's header"
    done
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api POST \
    /repos/captain/widgets/pulls --header Authorization:fixture 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a wrapper REST write must use the checked account"
  assert_contains "$out" 'cannot use custom credentials' "ordinary wrapper writes bypassed the credential check"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a refused request reached the account lookup"

  out=$(PATH="$fixture_path" "$GH_AXI_SHIM" api /repos/captain/widgets/pulls --raw-field title=safe 2>&1); rc=$?
  expect_code 1 "$rc" "the wrapper must reject a raw field call without an explicit method: $out"
  assert_contains "$out" 'unknown flag --raw-field for gh-axi api' "the guard promoted an unsupported field into a write"

  out=$(PATH="$fixture_path" env -u GH_REPO "$GH_AXI_SHIM" api /repos/captain/widgets/pulls --field state=open 2>&1); rc=$?
  expect_code 0 "$rc" "the wrapper supports a default GET with a typed field: $out"
  assert_contains "$out" 'wrapper method: GET' "a supported field read changed delegates or method"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a wrapper read reached write authorization"

  out=$(printf '%s\n' 'current wrapper read body' | PATH="$fixture_path" FAKE_GH_MODERN=1 env -u GH_REPO \
    "$GH_AXI_SHIM" api /repos/upstream/widgets --input=- --full --jq '.name' 2>&1); rc=$?
  expect_code 0 "$rc" "current wrapper piped input should remain a read: $out"
  assert_contains "$out" 'wrapper API: api /repos/upstream/widgets --input=- --full --jq .name' "the methodless read changed delegates or arguments"
  assert_contains "$out" 'current wrapper read body' "the wrapper read lost its stdin"
  for method in '-X GET' '-X=GET' '-XGET'; do
    read -r -a method_args <<< "$method"
    : > "$filter_log"
    out=$(printf '%s\n' 'filtered read input' | PATH="$fixture_path" FAKE_GH_MODERN=1 \
      FAKE_GH_FILTER_LOG="$filter_log" env -u GH_REPO "$GH_AXI_SHIM" api "${method_args[@]}" \
      /repos/upstream/widgets/issues --input - --jq '.[].body' --full 2>&1); rc=$?
    expect_code 0 "$rc" "the current wrapper should retain piped reads with $method: $out"
    [ "$out" = 'upstream issue body' ] || fail "the wrapper did not return the filtered result with $method: $out"
    [ "$(cat "$filter_log")" = 'GET /repos/upstream/widgets/issues' ] || fail "the wrapper did not send one native GET with $method"
  done
  local -a read_selector_args
  for selector in '--repo captain/widgets' '--repo=captain/widgets' '-R captain/widgets' '-R=captain/widgets'; do
    read -r -a read_selector_args <<< "$selector"
    : > "$filter_log"
    out=$(PATH="$fixture_path" FAKE_GH_MODERN=1 FAKE_GH_FILTER_LOG="$filter_log" env -u GH_REPO "$GH_AXI_SHIM" api GET \
      '/repos/{owner}/{repo}/issues' --jq '.[].body' "${read_selector_args[@]}" 2>&1); rc=$?
    expect_code 0 "$rc" "filtered wrapper read should accept $selector: $out"
    [ "$out" = 'captain issue body' ] || fail "the wrapper read lost its repository context or filter: $out"
    [ "$(cat "$filter_log")" = 'GET /repos/{owner}/{repo}/issues' ] || fail "the wrapper did not send one native GET"
    : > "$filter_log"
    out=$(PATH="$fixture_path" FAKE_GH_FILTER_LOG="$filter_log" env -u GH_REPO "$GH_AXI_SHIM" api GET \
      '/repos/{owner}/{repo}/issues' --jq '.[].body' "${read_selector_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "a legacy wrapper should preserve native gh's repository-flag refusal: $out"
    assert_contains "$out" 'unknown flag: --repo' "the legacy child refusal was lost"
    [ "$(cat "$filter_log")" = 'GET /repos/{owner}/{repo}/issues' ] || fail "the legacy wrapper did not invoke its native delegate"
  done
  out=$(PATH="$fixture_path" FAKE_GH_MODERN=1 env -u GH_REPO "$GH_AXI_SHIM" api PATCH /user --full 2>&1); rc=$?
  expect_code 0 "$rc" "an account-scoped wrapper write should accept --full: $out"
  assert_contains "$out" 'wrapper API: api PATCH /user --full' "the guard changed the wrapper account write"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a wrapper read or account-scoped write reached write authorization"

  local legacy_input="$home/legacy-input.json"
  printf '{"body":"safe stdin"}\n' > "$legacy_input"
  : > "$filter_log"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_FILTER_LOG="$filter_log" FAKE_GH_FILTER_INPUT="$legacy_input" \
    "$GH_AXI_SHIM" api /repos/upstream/widgets/issues/7/comments --input - --jq '.[].body' \
    < "$legacy_input" 2>&1); rc=$?
  expect_code 0 "$rc" "the legacy fallback should preserve a methodless filtered read: $out"
  [ "$out" = 'legacy comment body' ] || fail "the legacy delegate did not project only the comment body: $out"
  [ "$(cat "$filter_log")" = 'GET /repos/upstream/widgets/issues/7/comments' ] \
    || fail "native gh did not receive an explicit GET for legacy stdin"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a methodless piped read reached write authorization"
  local projection
  local -a projection_args
  for method in '' GET -XgEt; do
    read -r -a method_args <<< "$method"
    for projection in jq template; do
      case "$projection" in
        jq) projection_args=(--jq '.[].body') ;;
        template) projection_args=(--template '{{range .}}{{.body}}{{end}}') ;;
      esac
      : > "$filter_log"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 FAKE_GH_STDIN=1 \
        FAKE_GH_FILTER_LOG="$filter_log" FAKE_GH_FILTER_INPUT="$legacy_input" "$GH_AXI_SHIM" api \
        ${method_args[@]+"${method_args[@]}"} '/repos/{owner}/{repo}/issues' --input=- "${projection_args[@]}" \
        < "$legacy_input" 2>&1); rc=$?
      expect_code 0 "$rc" "piped legacy $method with $projection must preserve caller-owned GH_REPO: $out"
      [ "$out" = 'captain issue body' ] || fail "the legacy read selected another repository or lost its filter: $out"
      [ "$(cat "$filter_log")" = 'GET /repos/{owner}/{repo}/issues' ] || fail "the delegate did not receive one GET"
      [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a piped legacy read reached write authorization"
    done
  done
  : > "$filter_log"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 FAKE_GH_STDIN=1 \
    FAKE_GH_FILTER_LOG="$filter_log" FAKE_GH_FILTER_INPUT="$legacy_input" "$GH_AXI_SHIM" api -XhEaD \
    '/repos/{owner}/{repo}/issues' --input=- < "$legacy_input" 2>&1); rc=$?
  expect_code 0 "$rc" "piped legacy HEAD must preserve stdin and caller-owned GH_REPO: $out"
  [ -z "$out" ] || fail "HEAD returned a response body: $out"
  [ "$(cat "$filter_log")" = 'HEAD /repos/{owner}/{repo}/issues' ] || fail "the delegate did not receive one HEAD"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a piped legacy HEAD reached write authorization"

  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api GET \
    /repos/upstream/widgets/issues --input - --field 'query=@-' < "$legacy_input" 2>&1); rc=$?
  expect_code 1 "$rc" "legacy stdin fallback must refuse a second stdin consumer: $out"
  assert_contains "$out" 'requires --input -' "legacy stdin fallback accepted typed-field stdin"
  assert_not_contains "$out" 'delegated to' "both stdin consumers reached native gh"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 FAKE_GH_STDIN=1 "$GH_AXI_SHIM" api HEAD \
    /repos/upstream/widgets/issues --input=- '--field=query=@-' < "$legacy_input" 2>&1); rc=$?
  expect_code 1 "$rc" "legacy repository fallback must refuse a second stdin consumer: $out"
  assert_contains "$out" 'requires --input -' "legacy repository fallback accepted typed-field stdin"
  assert_not_contains "$out" 'delegated to' "both stdin consumers reached native gh"

  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api -X OPTIONS \
    /repos/captain/widgets/pulls --input - < "$legacy_input" 2>&1); rc=$?
  expect_code 1 "$rc" "legacy stdin fallback must refuse OPTIONS: $out"
  assert_contains "$out" 'gh-axi API methods are GET, HEAD, POST, PUT, PATCH, or DELETE' "OPTIONS missed method validation"
  assert_not_contains "$out" 'delegated to' "OPTIONS reached the native fallback"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 "$GH_AXI_SHIM" api -XTRACE \
    /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 1 "$rc" "legacy repository fallback must refuse TRACE: $out"
  assert_contains "$out" 'gh-axi API methods are GET, HEAD, POST, PUT, PATCH, or DELETE' "TRACE missed method validation"
  assert_not_contains "$out" 'delegated to' "TRACE reached the native fallback"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an unsupported legacy method reached write authorization"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" api -X OPTIONS \
    /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 0 "$rc" "OPTIONS should still reach direct native gh: $out"
  assert_contains "$out" 'arg=OPTIONS' "the direct native method changed"
  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api -X POST \
    --input - -- /repos/captain/widgets/pulls < "$legacy_input" 2>&1); rc=$?
  expect_code 1 "$rc" "the legacy stdin fallback must reject a standalone option terminator: $out"
  assert_not_contains "$out" 'delegated to' "the option terminator reached the stdin fallback"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 "$GH_AXI_SHIM" api -XPOST \
    -- /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 1 "$rc" "the legacy repository fallback must reject a standalone option terminator: $out"
  assert_not_contains "$out" 'delegated to' "the option terminator reached the repository fallback"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the option terminator reached write authorization"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" api -XGET \
    --input - -- /repos/captain/widgets/pulls < "$legacy_input" 2>&1); rc=$?
  expect_code 0 "$rc" "direct native gh must retain the option terminator: $out"
  assert_contains "$out" 'arg=--' "the native option terminator was lost"
  assert_contains "$out" '{"body":"safe stdin"}' "the native terminator call lost its redirected input"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 FAKE_GH_STDIN=1 \
    FAKE_GH_FILTER_LOG="$filter_log" "$GH_AXI_SHIM" api GET '/repos/{owner}/{repo}/issues' --jq '.[].body' 2>&1); rc=$?
  expect_code 1 "$rc" "a non-piped legacy read should retain the wrapper's repository-flag refusal: $out"
  assert_contains "$out" 'unknown flag: --repo' "a non-piped legacy read changed delegates"
  out=$(printf 'read input\n' | PATH="$fixture_path" "$GH_AXI_SHIM" api GET \
    /repos/upstream/widgets --input - 2>&1); rc=$?
  expect_code 0 "$rc" "an explicit GET should preserve its piped input: $out"
  expected=$(printf 'arg=--method\narg=GET')
  assert_contains "$out" "$expected" "an explicit GET changed methods"
  assert_contains "$out" 'read input' "the native GET lost its piped input"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "piped GET reached write authorization"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 AXI_DEBUG=1 CLICOLOR_FORCE=1 env -u GH_REPO \
    "$GH_AXI_SHIM" api -XPATCH /repos/captain/widgets/pulls/7 --raw-field title=safe 2>&1); rc=$?
  expect_code 0 "$rc" "the current wrapper should authorize a repository write: $out"
  assert_contains "$out" 'repository=github.com/captain/widgets account=captain' "the structured login did not reach policy authorization"
  assert_contains "$out" '[axi-debug] gh api /user --jq' "the fixture did not emit diagnostics separately"
  assert_contains "$out" 'wrapper API: api -X=PATCH /repos/captain/widgets/pulls/7' "the write lost its wrapper method or output"
  assert_contains "$out" 'wrapper forced color enabled' "the delegate lost the caller's output settings"
  local -a modern_args
  for method in '-X PATCH' -X=PATCH -XPATCH; do
    read -r -a method_args <<< "$method"
    expected=$method
    [ "$method" != -XPATCH ] || expected=-X=PATCH
    for source in fields stdin; do
      modern_args=(api "${method_args[@]}" /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}')
      [ "$source" != stdin ] || modern_args+=(--input -)
      out=$(printf '%s\n' '{"body":"modern input"}' | PATH="$fixture_path" GH_HOST=github.com \
        FAKE_GH_MODERN=1 FAKE_GH_VERSION=0.1.41 "$GH_AXI_SHIM" "${modern_args[@]}" 2>&1); rc=$?
      expect_code 0 "$rc" "the supported wrapper should authorize $method with $source: $out"
      assert_contains "$out" "wrapper API: api $expected /repos/captain/widgets/pulls/7 --field title=captain/widgets" \
        "the supported wrapper lost its method, output, or verified field value"
      assert_contains "$out" 'wrapper GH_REPO=captain/widgets' "the supported wrapper lost the caller's repository context"
      if [ "$source" = stdin ]; then
        assert_contains "$out" '{"body":"modern input"}' "the supported wrapper lost its input"
      fi
    done
  done
  local typed_stdin
  rm -f "$GH_ACCOUNT_LOG"
  for typed_stdin in '--field body=@-' '--field=body=@-'; do
    read -r -a modern_args <<< "$typed_stdin"
    for method in GET POST; do
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 \
        "$GH_AXI_SHIM" api -X "$method" /repos/captain/widgets/pulls "${modern_args[@]}" < "$legacy_input" 2>&1); rc=$?
      expect_code 1 "$rc" "the wrapper should refuse $typed_stdin on $method: $out"
      assert_contains "$out" 'requires --input -' "the guard accepted an unsupported stdin source"
      assert_not_contains "$out" 'wrapper API:' "typed stdin reached the wrapper"
    done
  done
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "unsupported typed stdin reached account lookup"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 \
    "$GH_AXI_SHIM" api -X=PATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}' 2>&1); rc=$?
  expect_code 0 "$rc" "the last release without repository forwarding should use native gh: $out"
  assert_contains "$out" 'arg=title=captain/widgets' "the legacy fallback lost repository context"
  local singleton_case
  local -a singleton_args
  for singleton_case in '-X=GET -X=PATCH' '-X= -X=PATCH' '--jq .name --jq=.id' '--jq=' \
    '--template {{.name}} --template={{.id}}' '--template='; do
    read -r -a singleton_args <<< "$singleton_case"
    if [[ "$singleton_case" != -X* ]]; then singleton_args=(-X PATCH "${singleton_args[@]}"); fi
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 "$GH_AXI_SHIM" \
      api /repos/captain/widgets/pulls/7 "${singleton_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "legacy repository fallback must reject $singleton_case: $out"
    assert_contains "$out" 'requires a single nonempty value' "the legacy repository fallback skipped option validation"
    assert_not_contains "$out" 'delegated to' "invalid singleton options reached native gh"
    out=$(printf '%s\n' '{}' | PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" \
      api /repos/captain/widgets/pulls/7 "${singleton_args[@]}" --input - 2>&1); rc=$?
    expect_code 1 "$rc" "legacy stdin fallback must reject $singleton_case: $out"
    assert_contains "$out" 'requires a single nonempty value' "the legacy stdin fallback skipped option validation"
    assert_not_contains "$out" 'delegated to' "invalid stdin options reached native gh"
  done
  local native_only
  local -a write_option_args read_option_args
  for native_only in --silent --verbose --include -i --slurp '--preview fixture' '-pfixture' \
    '--cache=30s' '-q .name' '-t={{.name}}' --allow-escape-sequences --paginate=false \
    --help=false -h -h=false '--method PATCH' --method=PATCH \
    '-f title=safe' '-Ftitle=safe' '-H Accept:application/json'; do
    if [[ "$native_only" = --method* ]]; then
      read -r -a write_option_args <<< "$native_only"
      read -r -a read_option_args <<< "${native_only/PATCH/GET}"
    else
      read -r -a write_option_args <<< "-XPATCH $native_only"
      read -r -a read_option_args <<< "-XGET $native_only"
    fi
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 "$GH_AXI_SHIM" \
      api /repos/captain/widgets/pulls/7 "${write_option_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "legacy repository fallback must reject $native_only: $out"
    assert_not_contains "$out" 'delegated to' "a native-only option reached the repository fallback"
    out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api \
      /repos/captain/widgets/pulls/7 --input - "${read_option_args[@]}" < "$legacy_input" 2>&1); rc=$?
    expect_code 1 "$rc" "legacy stdin fallback must reject $native_only: $out"
    assert_not_contains "$out" 'delegated to' "a native-only option reached the stdin fallback"
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" api --help 2>&1); rc=$?
  expect_code 0 "$rc" "bare API help should reach the selected wrapper: $out"
  assert_contains "$out" 'usage: gh-axi api' "the wrapper did not provide API help"
  rm -f "$GH_ACCOUNT_LOG"
  for method in GET PATCH; do
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 FAKE_GH_STDIN=1 \
      "$GH_AXI_SHIM" api -X "$method" /repos/captain/widgets/pulls/7 --input - --help < "$legacy_input" 2>&1); rc=$?
    expect_code 0 "$rc" "API help should reach the wrapper for $method: $out"
    assert_contains "$out" 'usage: gh-axi api' "API help entered the fallback"
    assert_not_contains "$out" 'delegated to' "the help request reached native gh"
  done
  for selector in create update-branch; do
    out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" pr "$selector" --help 2>&1); rc=$?
    expect_code 0 "$rc" "PR help should reach the wrapper for $selector: $out"
    assert_contains "$out" "usage: gh-axi pr $selector" "PR help entered write authorization"
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" pr review 7 \
    --body-file - --comment --help < "$legacy_input" 2>&1); rc=$?
  expect_code 0 "$rc" "PR help should reach the wrapper with a review mode and body file: $out"
  assert_contains "$out" 'usage: gh-axi pr review' "PR review help entered write authorization"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "wrapper help reached account lookup"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_ACCOUNT=intruder \
    "$GH_AXI_SHIM" api -X PATCH /repos/captain/widgets/pulls/7 --jq --help 2>&1); rc=$?
  expect_code 1 "$rc" "an API option value must not bypass write authorization: $out"
  assert_contains "$out" 'account intruder is not captain-approved' "the API option value was treated as help"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_ACCOUNT=intruder \
    "$GH_AXI_SHIM" pr comment 7 --body --help 2>&1); rc=$?
  expect_code 1 "$rc" "a PR body value must not bypass write authorization: $out"
  assert_contains "$out" 'account intruder is not captain-approved' "the PR body value was treated as help"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_ACCOUNT=intruder \
    "$GH_AXI_SHIM" pr create --title --help 2>&1); rc=$?
  expect_code 1 "$rc" "an ambiguous PR option must not bypass write authorization: $out"
  assert_contains "$out" 'account intruder is not captain-approved' "the PR title value was treated as help"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" api -XGET /repos/captain/widgets/pulls \
    --paginate=false --allow-escape-sequences 2>&1); rc=$?
  expect_code 0 "$rc" "native Boolean options should remain available: $out"
  assert_contains "$out" 'arg=--paginate=false' "native pagination argument was lost"
  assert_contains "$out" 'arg=--allow-escape-sequences' "native escape setting was lost"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 "$GH_AXI_SHIM" \
    api /repos/captain/widgets/pulls --paginate --allow-escape-sequences 2>&1); rc=$?
  expect_code 0 "$rc" "supported wrapper Boolean options should remain available: $out"
  assert_contains "$out" 'wrapper API: api /repos/captain/widgets/pulls --paginate --allow-escape-sequences' \
    "supported Boolean options did not reach the wrapper"
  for singleton_case in "--input=$legacy_input" '--input='; do
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 "$GH_AXI_SHIM" api -X PATCH \
      /repos/captain/widgets/pulls/7 "$singleton_case" --input "$legacy_input" 2>&1); rc=$?
    expect_code 1 "$rc" "legacy repository fallback must reject invalid input options: $out"
    assert_contains "$out" 'requires a single nonempty value' "the repository fallback skipped input validation"
    assert_not_contains "$out" 'delegated to' "invalid file input options reached native gh"
    out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api -X GET \
      /repos/captain/widgets/pulls/7 "$singleton_case" --input - < "$legacy_input" 2>&1); rc=$?
    expect_code 1 "$rc" "legacy stdin fallback must reject invalid input options: $out"
    assert_contains "$out" 'requires a single nonempty value' "the stdin fallback skipped input validation"
    assert_not_contains "$out" 'delegated to' "invalid piped input options reached native gh"
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 FAKE_GH_USER_RESPONSE='{"id":42}' \
    FAKE_GH_ACCOUNT_DIAGNOSTIC='login: captain' env -u GH_REPO \
    "$GH_AXI_SHIM" api -X=PATCH /repos/captain/widgets/pulls/7 --raw-field title=safe 2>&1); rc=$?
  expect_code 1 "$rc" "a diagnostic must not stand in for a missing login: $out"
  assert_contains "$out" 'returned no authenticated GitHub account' "the guard did not reject a missing login"
  assert_not_contains "$out" 'wrapper API:' "the missing login reached the write delegate"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 \
    "$GH_AXI_SHIM" api -X PATCH -X=PATCH /repos/captain/widgets/pulls/7 2>&1); rc=$?
  expect_code 1 "$rc" "duplicate wrapper method flags should retain wrapper validation: $out"
  assert_contains "$out" '-X may only be given once' "duplicate flags bypassed wrapper validation"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 \
    "$GH_AXI_SHIM" api -XPATCH -X=PATCH /repos/captain/widgets/pulls/7 2>&1); rc=$?
  expect_code 1 "$rc" "an attached method must not make a duplicate method acceptable: $out"
  assert_not_contains "$out" 'wrapper API:' "the wrapper accepted duplicate methods after translation"
  rm -f "$GH_ACCOUNT_LOG"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=unknown \
    "$GH_AXI_SHIM" api -X=PATCH /repos/captain/widgets/pulls/7 2>&1); rc=$?
  expect_code 1 "$rc" "an unverified repository-forwarding contract should refuse the write: $out"
  assert_contains "$out" 'could not verify how the wrapper passes GH_REPO' "an unknown wrapper reached write delegation"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an unverified wrapper version reached write authorization"

  local account_transport="$home/account-transport"
  local account_socket="$home/account-socket"
  local -a transport_args
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for source in pr rest; do
      case "$source" in
        pr) transport_args=(pr comment 7 --body safe) ;;
        rest) transport_args=(api -XPOST /repos/captain/widgets/pulls) ;;
      esac
      rm -f "$account_transport"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_TRANSPORT_ON_ACCOUNT="$account_transport" \
        "$shim" "${transport_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "a transport change during the $source account lookup must refuse the write: $out"
      assert_contains "$out" 'cannot write using an alternate GitHub API host' "the transport check missed an account-lookup change"
      [ -f "$account_transport" ] || fail "the fixture did not change transport during account lookup"
      assert_not_contains "$out" 'delegated to' "the changed transport reached the delegate"
      [ ! -e "$GH_AXI_LOG" ] || fail "the changed transport reached the wrapper delegate"
      rm -f "$account_socket" "$GH_ACCOUNT_LOG"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_SOCKET=fixture.sock \
        "$shim" "${transport_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "a configured Unix socket must refuse the $source write: $out"
      assert_contains "$out" 'using an HTTP Unix socket' "the transport check missed the socket"
      [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an account lookup reached the socket"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_SOCKET_ON_ACCOUNT="$account_socket" \
        "$shim" "${transport_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "a Unix socket configured during the account lookup must refuse the $source write: $out"
      assert_contains "$out" 'using an HTTP Unix socket' "the final transport check missed the socket"
      [ -f "$account_socket" ] || fail "the fixture did not configure the socket"
      assert_not_contains "$out" 'delegated to' "the changed transport reached native gh"
      [ ! -e "$GH_AXI_LOG" ] || fail "the changed transport reached the wrapper"
    done
  done
  rm -f "$GH_ACCOUNT_LOG"
  out=$(PATH="$fixture_path" FAKE_GH_SOCKET=fixture.sock "$GUARD" check-pr "$repo" github.com/captain/widgets 2>&1); rc=$?
  expect_code 1 "$rc" "the account policy must refuse a Unix socket without the write shim: $out"
  assert_contains "$out" 'using an HTTP Unix socket' "the standalone account lookup missed the socket"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the standalone account lookup reached the socket"
  for source in check-pr pr-target check-push; do
    case "$source" in
      check-pr) transport_args=(check-pr "$repo" github.com/captain/widgets) ;;
      pr-target) transport_args=(pr-target "$repo") ;;
      check-push) transport_args=(check-push "$repo" fork https://github.com/captain/widgets.git) ;;
    esac
    out=$(PATH="$fixture_path" GH_HOST=enterprise.example FAKE_GH_ALIAS_FOR=github.com \
      "$GUARD" "${transport_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "$source must refuse the target's alternate API host: $out"
    assert_contains "$out" 'using an alternate GitHub API host' "$source missed the target's transport"
    [ ! -e "$GH_ACCOUNT_LOG" ] || fail "$source reached account lookup with an alternate API host"
  done

  local fifo="$home/body-stream"
  mkfifo "$fifo" || fail "could not create the request body pipe"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_ALIAS_FOR=github.com \
      "$shim" api -XPOST /repos/captain/widgets/pulls 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "an alternate transport host must refuse the REST write: $out"
    assert_contains "$out" 'cannot write using an alternate GitHub API host' "the alias escaped authorization"
    assert_not_contains "$out" 'delegated to' "the alternate transport reached the delegate"

    out=$(PATH="$fixture_path" GH_HOST=github.com "$shim" api -XPOST /repos/captain/widgets/pulls \
      --field "body=@$fifo" 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "an uninspectable body field must be refused: $out"
    assert_contains "$out" 'must be a readable regular file or standard input' "the request body field skipped inspection"
    assert_not_contains "$out" 'delegated to' "the body field pipe reached the delegate"

    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.33 "$shim" api -XPOST \
      /repos/captain/widgets/pulls --input "$fifo" 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "an uninspectable input file must be refused: $out"
    assert_contains "$out" 'must be a readable regular file or standard input' "the request input skipped inspection"
    assert_not_contains "$out" 'delegated to' "the input file pipe reached the delegate"
  done
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a read, alternate transport, or uninspectable input reached account lookup"

  local inline_body="$home/inline-review"
  printf 'private corr=inline-review\n' > "$inline_body"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for field in --field --raw-field; do
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.36 "$shim" api -XPOST /repos/captain/widgets/pulls/7/reviews \
        "$field" 'comments[][body]=private corr=inline-review' 2>&1); rc=$?
      expect_code 1 "$rc" "an inline review field must be inspected: $out"
      assert_contains "$out" 'correlation token' "a bracketed review body bypassed inspection"
      assert_not_contains "$out" 'delegated to' "an inline review field reached the delegate"
    done
    for source in "$inline_body" -; do
      if [ "$shim" = "$GH_AXI_SHIM" ] && [ "$source" = - ]; then continue; fi
      out=$(PATH="$fixture_path" GH_HOST=github.com "$shim" api -XPOST /repos/captain/widgets/pulls/7/reviews \
        --field "comments[][body]=@$source" < "$inline_body" 2>&1); rc=$?
      expect_code 1 "$rc" "a typed inline review body must be inspected: $out"
      assert_contains "$out" 'correlation token' "a typed review body source bypassed inspection"
      assert_not_contains "$out" 'delegated to' "a typed review body source reached the delegate"
    done
  done

  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=upstream/widgets "$GH_SHIM" \
    pr update-branch https://github.com/captain/widgets/pull/7 2>&1); rc=$?
  expect_code 1 "$rc" "an approved PR URL must not authorize an unapproved head: $out"
  assert_contains "$out" 'without an approved head repository' "the guard checked only the PR base"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_AXI_SHIM" pr update-branch 7 2>&1); rc=$?
  expect_code 1 "$rc" "a wrapper update must refuse an unresolved head: $out"
  assert_contains "$out" 'without an approved head repository' "the wrapper updated an unverified head"
  [ ! -e "$GH_AXI_LOG" ] || fail "the wrapper delegated an unverified branch update"
  local switch_marker="$home/head-lookup-switch"
  local -a branch_args
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for endpoint in pr rest; do
      case "$endpoint" in
        pr) branch_args=(pr update-branch 7) ;;
        rest) branch_args=(api -XPUT /repos/captain/widgets/pulls/7/update-branch) ;;
      esac
      rm -f "$switch_marker"
      rm -f "$GH_ACCOUNT_LOG"
      out=$(PATH="$fixture_path" GH_HOST=enterprise.example FAKE_GH_HEAD_REPO=captain/widgets \
        FAKE_GH_SWITCH_ACCOUNT="$switch_marker" "$shim" "${branch_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "the $endpoint update must reject an unapproved destination: $out"
      assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' "the update missed destination policy"
      [ ! -e "$switch_marker" ] || fail "the $endpoint head lookup reached an unapproved host"
      [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the account lookup reached an unapproved host"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_ALIAS_FOR=github.com \
        FAKE_GH_SWITCH_ACCOUNT="$switch_marker" "$shim" "${branch_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "the $endpoint update must reject an alternate API transport: $out"
      assert_contains "$out" 'alternate GitHub API host' "the update missed transport policy"
      [ ! -e "$switch_marker" ] || fail "the $endpoint head lookup reached an alternate transport"
      [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the account lookup reached an alternate transport"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_SOCKET=fixture.sock \
        FAKE_GH_SWITCH_ACCOUNT="$switch_marker" "$shim" "${branch_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "the $endpoint update must reject a Unix socket: $out"
      assert_contains "$out" 'using an HTTP Unix socket' "the pre-probe transport check missed the socket"
      [ ! -e "$switch_marker" ] || fail "the $endpoint head lookup reached the socket"
      [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the update account lookup reached the socket"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets \
        FAKE_GH_SWITCH_ACCOUNT="$switch_marker" "$shim" "${branch_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "an account change during the $endpoint lookup should refuse the write: $out"
      assert_contains "$out" 'account intruder is not captain-approved' "the account check ran before the $endpoint head lookup"
      assert_not_contains "$out" 'delegated to' "the delegate reached a changed account"
      [ ! -e "$GH_AXI_LOG" ] || fail "the wrapper reached a changed account"
      rm -f "$switch_marker"
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets \
        FAKE_GH_SWITCH_TRANSPORT="$switch_marker" "$shim" "${branch_args[@]}" 2>&1); rc=$?
      expect_code 1 "$rc" "a transport change during the $endpoint lookup should refuse the write: $out"
      assert_contains "$out" 'alternate GitHub API host' "the transport check ran before the $endpoint head lookup"
      assert_not_contains "$out" 'delegated to' "the delegate reached a changed transport"
      [ ! -e "$GH_AXI_LOG" ] || fail "the wrapper reached a changed transport"
    done
  done
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=upstream/widgets "$shim" \
      api -XPUT /repos/captain/widgets/pulls/7/update%2Dbranch 2>&1); rc=$?
    expect_code 1 "$rc" "an encoded REST update must still check the head: $out"
    assert_contains "$out" 'without an approved head repository' "the REST update checked only the base"
    assert_not_contains "$out" 'delegated to' "an unapproved REST branch update reached the delegate"
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets CLICOLOR_FORCE=1 "$shim" \
      api -XPUT /repos/captain/widgets/pulls/7/update-branch 2>&1); rc=$?
    expect_code 0 "$rc" "an authorized REST update should reach the delegate: $out"
    assert_contains "$out" 'arg=/repos/captain/widgets/pulls/7/update-branch' "the approved REST update was not delegated"
  done
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets CLICOLOR_FORCE=1 \
    "$GH_AXI_SHIM" pr update-branch 7 2>&1); rc=$?
  expect_code 0 "$rc" "a wrapper branch update with an approved head should succeed: $out"
  [ "$(cat "$GH_AXI_LOG")" = 'pr update-branch 7' ] || fail "the guard injected a repository selector into the wrapper update"
  git remote set-url origin "$approved_origin" || fail "could not select the approved implicit repository"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets env -u GH_REPO "$GH_AXI_SHIM" \
    pr update-branch 7 2>&1); rc=$?
  git remote set-url origin "$original_origin" || fail "could not restore the fixture origin"
  expect_code 0 "$rc" "an implicit wrapper update should bind the approved base and head: $out"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets "$GH_SHIM" \
    pr --repo captain/widgets update-branch 2>&1); rc=$?
  expect_code 1 "$rc" "a native update with --repo and no selector must refuse: $out"
  assert_not_contains "$out" 'delegated to' "missing-selector validation was bypassed"

  local lookup_log="$home/pr-lookups"
  local -a update_args
  for selector in '' topic; do
    : > "$lookup_log"
    update_args=(--rebase)
    [ -z "$selector" ] || update_args+=("$selector")
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=captain/widgets FAKE_GH_PR_LOOKUPS="$lookup_log" \
      "$GH_SHIM" pr update-branch "${update_args[@]}" 2>&1); rc=$?
    expect_code 0 "$rc" "the approved PR should be bound before the delegated update: $out"
    assert_contains "$out" 'updated PR 7 in github.com/captain/widgets' "the delegate re-resolved to a different PR"
    assert_contains "$out" 'arg=--rebase' "binding the update lost the requested update mode"
    assert_not_contains "$out" 'arg=--repo' "binding the native update injected a repository selector"
    [ "$(wc -l < "$lookup_log")" -eq 1 ] || fail "the update looked up the branch selector again"
  done

  out=$(PATH="$fixture_path" GH_HOST=github.com GH_REPO=captain/merge "$GH_AXI_SHIM" api -XPUT \
    '/repos/captain/widgets/pulls/7/{repo}' 2>&1); rc=$?
  expect_code 0 "$rc" "a merge action supplied by a repository placeholder should retain its behavior: $out"
  assert_contains "$out" 'arg=/repos/captain/widgets/pulls/7/merge' "the merge endpoint was not bound"
  out=$(PATH="$fixture_path" GH_HOST=github.com GH_REPO=captain/update-branch \
    FAKE_GH_HEAD_REPO=upstream/widgets "$GH_AXI_SHIM" api -XPUT '/repos/captain/widgets/pulls/7/:repo' 2>&1); rc=$?
  expect_code 1 "$rc" "a placeholder-expanded update-branch must still authorize the head: $out"
  assert_contains "$out" 'without an approved head repository' "the action check missed the expanded route"

  (git switch --quiet -c update-branch &&
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_HEAD_REPO=upstream/widgets env -u GH_REPO \
      "$GH_SHIM" api -XPUT '/repos/captain/widgets/pulls/7/:branch' 2>&1); rc=$?
    git switch --quiet - || exit 1
    expect_code 1 "$rc" "a branch placeholder must resolve the update action: $out"
    assert_contains "$out" 'without an approved head repository' "the action check missed a branch placeholder"
  ) || fail "the branch placeholder fixture failed"

  local merge_message="$home/merge-message"
  printf '%s\n' 'private corr=commit-message' > "$merge_message"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" pr merge 7 '-stprivate corr=subject' 2>&1); rc=$?
  expect_code 0 "$rc" "a bundled native merge subject should pass through: $out"
  assert_contains "$out" 'arg=-stprivate corr=subject' "the bundled native merge subject changed"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(PATH="$fixture_path" GH_HOST=github.com "$shim" pr merge 7 --squash --subject 'private corr=subject' 2>&1); rc=$?
    expect_code 0 "$rc" "a merge subject should pass through: $out"
    if [ "$shim" = "$GH_SHIM" ]; then
      assert_contains "$out" 'arg=private corr=subject' "the native merge subject changed"
    else
      assert_contains "$(cat "$GH_AXI_LOG")" 'pr merge 7 --squash --subject private\ corr=subject' "the wrapper merge subject changed"
    fi
    out=$(PATH="$fixture_path" GH_HOST=github.com "$shim" pr merge 7 --squash --body 'private corr=body' 2>&1); rc=$?
    expect_code 1 "$rc" "the merge body must still pass inspection: $out"
    assert_contains "$out" 'correlation token' "the merge body escaped inspection"
    local commit_field
    for endpoint in merge merge-async; do
      for commit_field in commit_title commit_message; do
        for field in --field --raw-field; do
          out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.36 "$shim" api -XPUT \
            "/repos/captain/widgets/pulls/7/$endpoint" "$field" "$commit_field=private corr=commit-text" 2>&1); rc=$?
          expect_code 0 "$rc" "a $commit_field on $endpoint should pass through: $out"
          assert_contains "$out" "arg=$commit_field=private corr=commit-text" "the REST commit field changed"
        done
      done
    done
    for source in "$merge_message" -; do
      if [ "$shim" = "$GH_AXI_SHIM" ] && [ "$source" = - ]; then continue; fi
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_READ_PAYLOAD=1 "$shim" api -XPUT /repos/captain/widgets/pulls/7/merge-async \
        --field "commit_title=@$source" < "$merge_message" 2>&1); rc=$?
      expect_code 0 "$rc" "a typed merge commit title source should pass through: $out"
      assert_contains "$out" 'private corr=commit-message' "the delegate lost the typed commit title data"
    done
    out=$(printf '%s\n' '{"commit_title":"private corr=commit-title"}' | PATH="$fixture_path" GH_HOST=github.com \
      "$shim" api -XPUT /repos/captain/widgets/pulls/7/merge --input - 2>&1); rc=$?
    expect_code 1 "$rc" "raw merge request bytes must still pass inspection: $out"
    assert_contains "$out" 'correlation token' "a raw merge request escaped inspection"
    assert_not_contains "$out" 'delegated to' "private raw merge bytes reached native gh"
    out=$(printf '%s\n' '{"commit_message":"private \u0063orr=commit-message"}' | PATH="$fixture_path" GH_HOST=github.com \
      "$shim" api -XPUT /repos/captain/widgets/pulls/7/merge-async --input - 2>&1); rc=$?
    expect_code 0 "$rc" "decoded merge commit metadata should pass through: $out"
    assert_contains "$out" '{"commit_message":"private \u0063orr=commit-message"}' "the raw merge request changed"
  done

  local safe_input="$home/safe.json"
  printf '%s\n' '{"body":"safe"}' > "$safe_input"
  rm -f "$GH_ACCOUNT_LOG"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.32 "$GH_AXI_SHIM" api -XPOST \
    /repos/captain/widgets/pulls --input "$safe_input" 2>&1); rc=$?
  expect_code 1 "$rc" "legacy fallback must refuse file input on 0.1.32: $out"
  assert_contains "$out" 'verified gh-axi 0.1.33' "the file input version boundary was missed"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.35 "$GH_AXI_SHIM" api -XPATCH \
    /repos/captain/widgets/pulls/7 --raw-field=title=safe 2>&1); rc=$?
  expect_code 1 "$rc" "legacy fallback must refuse a raw field on 0.1.35: $out"
  assert_contains "$out" 'verified gh-axi 0.1.36' "the raw field version boundary was missed"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "unsupported fallback options reached account lookup"
  out=$(printf '{}\n' | PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.30 env -u GH_REPO \
    "$GH_AXI_SHIM" api -XGET /repos/captain/widgets/issues --input - --raw-field title=safe 2>&1); rc=$?
  expect_code 1 "$rc" "legacy stdin fallback must also refuse an unsupported raw field: $out"
  assert_contains "$out" 'verified gh-axi 0.1.36' "the stdin fallback skipped the raw field version boundary"
  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api POST \
    /repos/captain/widgets/pulls --input "$safe_input" 2>&1); rc=$?
  expect_code 1 "$rc" "a positional wrapper write should not get a native regular-file fallback: $out"
  assert_contains "$out" 'unknown flag --input for gh-axi api' "standalone regular-file input unexpectedly selected native gh"
  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api -XPOST \
    /repos/captain/widgets/pulls --input "$safe_input" 2>&1); rc=$?
  expect_code 1 "$rc" "a native method alone should not enable regular-file fallback: $out"
  assert_contains "$out" 'unknown flag -X for gh-axi api' "a native method unexpectedly enabled regular-file input"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.33 FAKE_GH_READ_PAYLOAD=1 FAKE_GH_REPLACE_INPUT="$safe_input" \
    "$GH_AXI_SHIM" api -XPOST /repos/captain/widgets/pulls "--input=$safe_input" 2>&1); rc=$?
  expect_code 0 "$rc" "exported GH_REPO should preserve regular input: $out"
  assert_contains "$out" '{"body":"safe"}' "native delegation lost the captured input bytes"
  assert_not_contains "$out" 'replacement corr=' "the delegate reopened the original request file"

  local option_file
  rm -f "$GH_ACCOUNT_LOG"
  for option_file in --full --jq=.body; do
    printf '%s\n' '{"body":"safe"}' > "$option_file"
    for source in 0 1; do
      local version=0.1.40
      [ "$source" = 0 ] || version=0.1.53
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION="$version" FAKE_GH_MODERN="$source" \
        "$GH_AXI_SHIM" api -X PATCH /repos/captain/widgets/pulls/7 --input "$option_file" 2>&1); rc=$?
      expect_code 1 "$rc" "gh-axi $version must reject a missing input value before $option_file: $out"
      assert_contains "$out" '--input requires a value' "capture masked a missing input value"
      assert_not_contains "$out" 'delegated to' "an invalid input reached native gh"
      assert_not_contains "$out" 'wrapper API:' "an invalid input reached gh-axi"
    done
  done
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "a missing input value reached account lookup"
  local -a input_args
  for source in equals relative; do
    case "$source" in
      equals) input_args=(--input=--full) ;;
      relative) input_args=(--input ./--full) ;;
    esac
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 FAKE_GH_READ_PAYLOAD=1 \
      "$GH_AXI_SHIM" api -X PATCH /repos/captain/widgets/pulls/7 "${input_args[@]}" 2>&1); rc=$?
    expect_code 0 "$rc" "an explicitly named input file should still be accepted: $out"
    assert_contains "$out" '{"body":"safe"}' "the delegate did not read the explicitly named file"
  done

  local typed_input="$home/typed-input"
  printf '%s\n' 'Original typed field' > "$typed_input"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_READ_PAYLOAD=1 FAKE_GH_REPLACE_INPUT="$typed_input" \
    "$GH_SHIM" api -XPOST /repos/captain/widgets/pulls "-Fbody=@$typed_input" 2>&1); rc=$?
  expect_code 0 "$rc" "a captured typed field should reach native gh: $out"
  assert_contains "$out" 'Original typed field' "native delegation lost the captured typed field bytes"
  assert_not_contains "$out" 'replacement corr=' "the delegate reopened the original typed field file"

  local workflow_route=/repos/captain/widgets/actions/workflows/build.yml/dispatches
  out=$(printf '%s\n' '/home/runner/work/widgets' | PATH="$fixture_path" GH_HOST=github.com FAKE_GH_READ_PAYLOAD=1 \
    "$GH_SHIM" api -XPOST "$workflow_route" '--field=inputs[artifact_path]=@-' 2>&1); rc=$?
  expect_code 0 "$rc" "a native typed workflow input must keep its contents: $out"
  assert_contains "$out" '/home/runner/work/widgets' "native delegation lost the workflow input stream"
  rm -f "$GH_ACCOUNT_LOG" "$stream_alias"
  for typed_stdin in '--field inputs[artifact_path]=@-' '--field=inputs[artifact_path]=@-'; do
    read -r -a stream_args <<< "$typed_stdin"
    out=$(printf '%s\n' '/home/runner/work/widgets' | PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.40 \
      FAKE_GH_READ_PAYLOAD=1 FAKE_GH_STREAM_ALIAS="$stream_alias" \
      "$GH_AXI_SHIM" api -XPOST "$workflow_route" "${stream_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "legacy wrapper fallback must refuse typed workflow stdin: $out"
    assert_contains "$out" 'requires --input -' "legacy fallback accepted an unsupported stdin source"
    assert_not_contains "$out" 'delegated to' "typed workflow stdin reached native gh through the wrapper"
    assert_not_contains "$out" 'wrapper API:' "typed workflow stdin reached the wrapper"
  done
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "legacy typed workflow stdin reached account lookup"
  [ ! -e "$stream_alias" ] || fail "legacy typed workflow stdin was read before refusal"

  local json_file="$home/body.json"
  printf '%s\n' '{"body":"from \/home\/fixture; \u0063orr=trace; \u005bfm-from-firstmate]"}' > "$json_file"
  local decoder_bin="$home/decoder-failure" real_jq
  real_jq=$(command -v jq) || fail "jq is required for the fixture"
  mkdir -p "$decoder_bin"
  cat > "$decoder_bin/jq" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 2 ] && [ "$1" = -r ]; then
  exit 137
fi
exec "$FIXTURE_REAL_JQ" "$@"
SH
  chmod +x "$decoder_bin/jq"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for source in "$json_file" -; do
      for endpoint in pulls pulls/7/reviews issues/7/comments pulls/7/merge; do
        method=POST
        [ "$endpoint" != pulls/7/merge ] || method=PUT
        out=$(PATH="$decoder_bin:$fixture_path" FIXTURE_REAL_JQ="$real_jq" GH_HOST=github.com FAKE_GH_MODERN=1 \
          "$shim" api -X "$method" "/repos/captain/widgets/$endpoint" --input "$source" < "$json_file" 2>&1); rc=$?
        expect_code 1 "$rc" "decoder failure must refuse captured input for $endpoint: $out"
        assert_contains "$out" 'could not decode the GitHub API publication payload' "the decoder failure did not stop the write"
        assert_not_contains "$out" 'delegated to' "an uninspected payload reached native gh"
        assert_not_contains "$out" 'wrapper API:' "an uninspected payload reached the wrapper"
      done
    done
  done
  local asset_file="$home/release-asset"
  printf '%s\n' 'opaque asset bytes' > "$asset_file"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_READ_PAYLOAD=1 "$GH_SHIM" api -XPOST \
    '/repos/captain/widgets/releases/7/assets?name=fixture.bin' --header 'Content-Type: application/octet-stream' \
    --input "$asset_file" 2>&1); rc=$?
  expect_code 0 "$rc" "a non-JSON payload outside publication text routes should delegate: $out"
  assert_contains "$out" 'opaque asset bytes' "the delegate lost the non-JSON payload"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for source in "$json_file" -; do
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_VERSION=0.1.33 "$shim" api -XPOST /repos/captain/widgets/pulls \
        --input "$source" < "$json_file" 2>&1); rc=$?
      expect_code 1 "$rc" "decoded private text in REST input should be refused: $out"
      assert_contains "$out" 'local absolute path' "JSON slash escapes bypassed the body check"
      assert_contains "$out" 'correlation token' "JSON Unicode escapes bypassed the correlation check"
      assert_contains "$out" 'routing marker' "JSON Unicode escapes bypassed the routing check"
      assert_not_contains "$out" 'delegated to' "encoded private text reached the delegate"
    done
  done

  printf '%s\n' '{"title":"Safe title","head":"topic/corr=private","base":"main"}' > "$json_file"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    for source in "$json_file" -; do
      out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 "$shim" api -X POST \
        /repos/captain/widgets/pulls --input "$source" < "$json_file" 2>&1); rc=$?
      expect_code 1 "$rc" "raw inspection should still refuse private text in a captured PR payload: $out"
      assert_contains "$out" 'correlation token' "raw inspection missed private text"
      assert_not_contains "$out" 'delegated to' "private PR text reached native gh"
      assert_not_contains "$out" 'wrapper API:' "private PR text reached the wrapper"
    done
  done

  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 "$GH_AXI_SHIM" api -X POST \
    /repos/captain/widgets/pulls --raw-field 'head=topic/corr=metadata' --raw-field 'body=Safe text' 2>&1); rc=$?
  expect_code 0 "$rc" "the body policy should allow a PR branch name with clean body text: $out"
  assert_contains "$out" 'head=topic/corr=metadata' "the supplied branch was lost"
  printf '%s\n' '{"title":"Topic \u0063orr=metadata","base":"topic/\u0063orr=metadata","body":"Safe text"}' > "$json_file"
  out=$(PATH="$fixture_path" GH_HOST=github.com "$GH_SHIM" api -X PATCH \
    /repos/captain/widgets/pulls/7 --input - < "$json_file" 2>&1); rc=$?
  expect_code 0 "$rc" "decoded PR metadata should not trigger the body policy: $out"
  assert_contains "$out" "$(cat "$json_file")" "the PR metadata payload was changed"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN=1 "$GH_AXI_SHIM" api -X POST \
    /repos/captain/widgets/issues --raw-field 'title=corr=fixture' 2>&1); rc=$?
  expect_code 0 "$rc" "the PR metadata check should leave unrelated title fields alone: $out"
  assert_contains "$out" 'wrapper API:' "the unrelated field did not reach the delegate"

  rm -f "$GH_ACCOUNT_LOG"
  printf '"github.com": {}\n"enterprise.example": {}\n' > "$GH_CONFIG_DIR/hosts.yml"
  git remote set-url origin https://github.com/captain/widgets || fail "could not set the GitHub remote"
  git remote add enterprise https://enterprise.example/configured/enterprise-widgets \
    || fail "could not add the Enterprise remote"
  git config remote.enterprise.gh-resolved base || fail "could not set the Enterprise default"
  local -a read_host_args
  for selector in '--hostname enterprise.example' '--hostname=enterprise.example'; do
    read -r -a read_host_args <<< "$selector"
    : > "$filter_log"
    out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_FILTER_LOG="$filter_log" FAKE_GH_FILTER_INPUT="$legacy_input" \
      env -u GH_REPO "$GH_AXI_SHIM" api GET '/repos/{owner}/{repo}/issues' "${read_host_args[@]}" \
      --input - --jq '.[].body' < "$legacy_input" 2>&1); rc=$?
    expect_code 0 "$rc" "the legacy GET should resolve placeholders on the requested host: $out"
    [ "$out" = 'Enterprise default issue body' ] || fail "the legacy GET returned another repository's records: $out"
    [ "$(cat "$filter_log")" = 'GET /repos/{owner}/{repo}/issues' ] || fail "the legacy GET altered the caller's endpoint"
  done
  : > "$filter_log"
  out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_FILTER_LOG="$filter_log" env -u GH_REPO \
    "$GH_AXI_SHIM" api GET '/repos/{owner}/{repo}/issues' --hostname invalid/host \
    --input - --jq '.[].body' < "$legacy_input" 2>&1); rc=$?
  expect_code 1 "$rc" "the legacy GET must refuse an unprovable hostname: $out"
  assert_contains "$out" 'could not preserve the GitHub API read host' "the legacy fallback did not refuse the hostname"
  [ ! -s "$filter_log" ] || fail "the legacy GET reached the native delegate with an unprovable hostname"
  git config --unset remote.enterprise.gh-resolved || fail "could not clear the Enterprise default"
  out=$(PATH="$fixture_path" "$GH_SHIM" api -XPOST /repos/captain/widgets/pulls \
    --field 'title={owner}/{repo}' 2>&1); rc=$?
  expect_code 0 "$rc" "explicit GH_REPO should resolve typed-field placeholders: $out"
  assert_contains "$out" 'arg=title=captain/widgets' "a literal endpoint lost its typed field's repository context"
  rm -f "$GH_ACCOUNT_LOG"
  if command -v python3 >/dev/null 2>&1; then
    for source in 0 1; do
      for method in GET POST; do
        out=$(PATH="$fixture_path" GH_HOST=github.com FAKE_GH_MODERN="$source" \
          python3 - "$GH_AXI_SHIM" "$method" <<'PY_PTY'
import os
import pty
import subprocess
import sys

shim, method = sys.argv[1:]
input_args = ["--input", "-"] if method == "GET" else ["--input=-"]
master, terminal = pty.openpty()
try:
    result = subprocess.run(
        [shim, "api", method, "/repos/captain/widgets/pulls", *input_args],
        stdin=terminal, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10,
    )
    sys.stdout.buffer.write(result.stdout)
    sys.exit(result.returncode)
finally:
    os.close(terminal)
    os.close(master)
PY_PTY
        ); rc=$?
        expect_code 1 "$rc" "the wrapper $method must refuse terminal input without reading it: $out"
        assert_contains "$out" '--input - requires piped or redirected stdin' "the wrapper did not preserve terminal validation"
        assert_not_contains "$out" 'delegated to' "the invocation reached native fallback"
        assert_not_contains "$out" 'wrapper API:' "the invocation reached the wrapper delegate"
        [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the terminal input reached write authorization"
      done
    done
    local terminal_pr_log="$home/pr-terminal-delegate"
    local -a pr_stdin_args
    for action in comment review native_body_alias native_file_alias revert; do
      case "$action" in
        comment) pr_stdin_args=(comment 7 --body-file -) ;;
        review) pr_stdin_args=(review 7 --comment --body-file=-) ;;
        native_body_alias) pr_stdin_args=(comment 7 -b safe) ;;
        native_file_alias) pr_stdin_args=(review 7 --comment -F -) ;;
        revert) pr_stdin_args=(revert 7 --body-file -) ;;
      esac
      out=$(PATH="$fixture_path" GH_HOST=github.com GH_AXI_LOG="$terminal_pr_log" \
        python3 - "$GH_AXI_SHIM" "${pr_stdin_args[@]}" <<'PY_PR_TTY'
import os
import pty
import subprocess
import sys

shim, *args = sys.argv[1:]
master, terminal = pty.openpty()
try:
    result = subprocess.run(
        [shim, "pr", *args],
        stdin=terminal, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10,
    )
    sys.stdout.buffer.write(result.stdout)
    sys.exit(result.returncode)
finally:
    os.close(terminal)
    os.close(master)
PY_PR_TTY
      ); rc=$?
      expect_code 1 "$rc" "the wrapper PR $action must refuse terminal input without reading it: $out"
      if [ "$action" = revert ]; then
        assert_contains "$out" 'unknown flag --body-file for gh-axi pr revert' "the wrapper did not get to refuse its unsupported flag"
        rm -f "$GH_ACCOUNT_LOG"
      elif [[ "$action" = native_* ]]; then
        assert_contains "$out" 'could not resolve the pull-request selectors' "the wrapper accepted a native body alias"
      else
        assert_contains "$out" '--body-file - requires piped or redirected stdin' "PR terminal validation was lost"
      fi
      [ ! -e "$terminal_pr_log" ] || fail "the terminal PR body reached the delegate"
      [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the terminal PR body reached write authorization"
    done
  fi

  printf '"enterprise.example":\n    user: fixture\n' > "$GH_CONFIG_DIR/hosts.yml"
  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api \
    /repos/captain/widgets/pulls -f title=safe 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a native field by itself should keep the wrapper's rejection: $out"
  assert_contains "$out" 'unknown flag -f for gh-axi api' "a native field alone changed delegates"
  out=$(PATH="$fixture_path" GH_HOST=github.com env -u GH_REPO "$GH_AXI_SHIM" api POST \
    /repos/captain/widgets/pulls --field title=safe 2>&1); rc=$?
  expect_code 0 "$rc" "ordinary positional wrapper write should still succeed: $out"
  assert_contains "$out" 'wrapper API: api POST /repos/captain/widgets/pulls --field title=safe' \
    "ordinary positional write changed delegates"

  out=$(PATH="$fixture_path" "$GH_AXI_SHIM" api POST /repos/captain/widgets/pulls --hostname github.com 2>&1); rc=$?
  expect_code 0 "$rc" "the explicit API host should outrank the configured host: $out"
  assert_contains "$out" 'delegated to github.com' "the API hostname did not pin the delegated environment"

  jq '.repositories.widgets.forkPushUrl = "https://enterprise.example/captain/widgets.git"' \
    "$home/config/repository-policy.json" > "$home/new-policy" || fail "could not prepare the enterprise policy"
  mv "$home/new-policy" "$home/config/repository-policy.json"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    : > "$GH_ACCOUNT_LOG"
    out=$(PATH="$fixture_path" FAKE_GH_VERSION=0.1.36 FAKE_GH_ACCOUNT_HOST=enterprise.example "$shim" api -XPOST \
      /repos/captain/widgets/pulls --raw-field title=safe 2>&1); rc=$?
    expect_code 0 "$rc" "the configured enterprise destination should be checked and allowed: $out"
    [ "$(cat "$GH_ACCOUNT_LOG")" = enterprise.example ] || fail "the account lookup used a different host"
    assert_contains "$out" 'repository=enterprise.example/captain/widgets account=captain' \
      "the Enterprise write did not announce the checked identity"
    assert_contains "$out" 'GH_HOST=enterprise.example' "the delegate did not receive the verified host in its environment"
  done
  rm -f "$GH_ACCOUNT_LOG"
  printf '%s\n' '{"enterprise.example": {"user": "fixture"}}' > "$GH_CONFIG_DIR/hosts.yml"
  for shim in "$GH_SHIM" "$GH_AXI_SHIM"; do
    out=$(PATH="$fixture_path" "$shim" api -XPOST /repos/captain/widgets/pulls 2>&1); rc=$?
    expect_code 1 "$rc" "a host outside the supported configuration form must be explicit: $out"
    assert_contains "$out" 'Set GH_HOST or use --hostname' "implicit host discovery did not fail closed"
    [ ! -e "$GH_ACCOUNT_LOG" ] || fail "an unproven host reached account authorization"
    out=$(PATH="$fixture_path" FAKE_GH_ACCOUNT_HOST=enterprise.example "$shim" api -XPOST \
      --hostname enterprise.example /repos/captain/widgets/pulls 2>&1); rc=$?
    expect_code 0 "$rc" "an explicit hostname should bypass default discovery: $out"
    assert_contains "$out" 'GH_HOST=enterprise.example' "the delegate lost the explicit hostname"
    rm -f "$GH_ACCOUNT_LOG"
  done
  printf '"www.enterprise.example":\n    user: fixture\n' > "$GH_CONFIG_DIR/hosts.yml"
  out=$(PATH="$fixture_path" "$GH_SHIM" api -XPOST /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 1 "$rc" "the literal REST host is outside the canonical Enterprise policy: $out"
  assert_contains "$out" 'pull-request would write to www.enterprise.example/captain/widgets' \
    "a normalized browser hostname replaced the literal REST host"
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the unapproved literal REST host passed authorization"

  jq '.repositories.widgets.forkPushUrl = "https://www.enterprise.example/captain/widgets.git"' \
    "$home/config/repository-policy.json" > "$home/new-policy" || fail "could not prepare the literal Enterprise policy"
  mv "$home/new-policy" "$home/config/repository-policy.json"
  for selector in '--repo=www.enterprise.example/captain/widgets' 'https://www.enterprise.example/captain/widgets/pull/1'; do
    out=$(PATH="$fixture_path" "$GH_SHIM" pr comment "$selector" --body safe 2>&1); rc=$?
    expect_code 1 "$rc" "a normalized PR host belongs to a different policy destination: $out"
    assert_contains "$out" 'pull-request would write to enterprise.example/captain/widgets' \
      "the native PR hostname was checked using REST semantics"
  done
  [ ! -e "$GH_ACCOUNT_LOG" ] || fail "the unapproved normalized PR host passed authorization"

  out=$(PATH="$fixture_path" FAKE_GH_ACCOUNT_HOST=www.enterprise.example "$GH_SHIM" api -XPOST \
    /repos/captain/widgets/pulls 2>&1); rc=$?
  expect_code 0 "$rc" "REST should retain its approved literal hostname: $out"
  assert_contains "$out" 'GH_HOST=www.enterprise.example' "the real command did not receive the checked literal host"
  pass "delivery guard: REST writes pin the checked host and preserve native request context"
)


test_pre_push_with_exported_gh_repo() {
  local rec repo home fakebin upstream fork gate out rc log
  rec=$(make_repo gh-repo-env)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  log="$home/gh.log"
  : > "$log"
  FM_HOME="$home" GH_AXI_LOG="$log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null \
    || fail "guard arm failed for the GH_REPO fixture"

  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_REPO=captain/widgets GH_AXI_LOG="$log" \
    PATH="$fakebin:$PATH" git -C "$repo" push fork main 2>&1)
  rc=$?
  expect_code 0 "$rc" "fork push should succeed with GH_REPO naming the approved repository: $out"
  assert_not_contains "$out" "unknown flag" "approved GH_REPO leaked into the account lookup"
  assert_contains "$out" "DELIVERY TARGET: project=widgets action=branch-push repository=github.com/captain/widgets account=captain" \
    "approved GH_REPO push did not announce its repository and account"
  git --git-dir="$fork" show-ref --verify --quiet refs/heads/main \
    || fail "approved GH_REPO push did not reach the fork"

  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_REPO=captain/widgets GH_AXI_LOG="$log" \
    PATH="$fakebin:$PATH" git -C "$repo" push origin main:gh-repo-env 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "upstream push should be refused with GH_REPO naming the approved fork"
  assert_contains "$out" "branch-push would write to github.com/upstream/widgets" \
    "upstream push refusal did not name the unsafe repository"
  if git --git-dir="$upstream" show-ref --verify --quiet refs/heads/gh-repo-env; then
    fail "refused upstream push still wrote a branch"
  fi

  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_REPO=upstream/widgets GH_AXI_LOG="$log" \
    PATH="$fakebin:$PATH" git -C "$repo" push fork main:gh-repo-env 2>&1)
  rc=$?
  expect_code 0 "$rc" "the push URL, not GH_REPO, is the branch-push repository: $out"
  git --git-dir="$fork" show-ref --verify --quiet refs/heads/gh-repo-env \
    || fail "fork push with an unrelated GH_REPO did not reach the fork"

  pass "delivery guard: exported GH_REPO does not interfere with checking the effective push URL"
}


# The guard is opt-in per home. These three cases pin the property that makes it
# safe to carry: a home that configures no config/repository-policy.json keeps
# exactly the delivery behavior it had before the guard existed.

test_unarmed_repository_pushes_anywhere() {
  local rec repo home fakebin upstream fork gate out rc
  rec=$(make_repo unarmed)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  rm -f "$home/config/repository-policy.json"
  # Deliberately never armed, exactly as fm-spawn.sh leaves a policy-free home.
  out=$(FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" PATH="$fakebin:$PATH" \
    git -C "$repo" push origin main 2>&1)
  rc=$?
  expect_code 0 "$rc" "an unarmed repository must push exactly as it did before the guard existed"
  git --git-dir="$upstream" show-ref --verify --quiet refs/heads/main \
    || fail "unarmed push did not reach its destination"
  pass "delivery guard: an unarmed repository keeps its pre-guard push behavior"
}

test_arm_refuses_without_a_policy_file() {
  local rec repo home fakebin upstream fork gate out rc
  rec=$(make_repo arm-without-policy)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  rm -f "$home/config/repository-policy.json"
  out=$(FM_HOME="$home" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "arming without a policy file should refuse rather than authorize"
  assert_contains "$out" "repository delivery policy is missing or unsafe" \
    "missing-policy refusal did not name the absent policy"
  pass "delivery guard: an explicit arm request without a policy file refuses"
}

test_direct_pr_contract_is_unchanged_without_a_policy() {
  local home block
  home="$TMP_ROOT/dod-home"
  mkdir -p "$home/config"
  block=$(FM_HOME="$home" bash -c '. "$1"; fm_dod_block direct-PR demo' _ "$ROOT/bin/fm-dod-lib.sh")
  case "$block" in
    *fm-delivery-guard.sh*) fail "a policy-free home must not receive guard instructions in its ship contract" ;;
  esac
  assert_contains "$block" "push your branch and open a PR with" \
    "the policy-free direct-PR contract lost its ordinary push and PR instruction"

  make_policy "$home"
  block=$(FM_HOME="$home" bash -c '. "$1"; fm_dod_block direct-PR demo' _ "$ROOT/bin/fm-dod-lib.sh")
  assert_contains "$block" "fm-delivery-guard.sh\" pr-target ." \
    "an armed home did not receive the explicit pull-request target instruction"
  pass "delivery guard: the ship contract only names the guard in a home that configures a policy"
}

test_git_shim_blocks_hook_bypasses() {
  local dir fake log out rc
  dir="$TMP_ROOT/git-shim"
  fake="$dir/git-real"
  log="$dir/git.log"
  mkdir -p "$dir"
  cat > "$fake" <<'SH'
#!/usr/bin/env bash
case "$1" in
  config) exit 1 ;;
  remote) exit 2 ;;
  rev-parse) exit 128 ;;
esac
printf '%s\n' "$*" >> "${GIT_REAL_LOG:?}"
SH
  chmod +x "$fake"
  : > "$log"
  out=$(FM_REAL_GIT="$fake" GIT_REAL_LOG="$log" "$GIT_SHIM" push --no-verify origin main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should refuse --no-verify"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "git --no-verify refusal was not explicit"
  out=$(FM_REAL_GIT="$fake" GIT_REAL_LOG="$log" "$GIT_SHIM" send-pack origin main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should refuse send-pack"
  assert_contains "$out" "send-pack bypasses" "send-pack refusal was not explicit"
  out=$(FM_REAL_GIT="$fake" GIT_REAL_LOG="$log" "$GIT_SHIM" \
    -c core.hooksPath=/dev/null push origin main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should refuse a core.hooksPath override"
  assert_contains "$out" "cannot override the Firstmate pre-push hook" \
    "core.hooksPath refusal was not explicit"
  out=$(FM_REAL_GIT="$fake" GIT_REAL_LOG="$log" \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null \
    "$GIT_SHIM" push origin main 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should refuse an environment hook override"
  assert_contains "$out" "cannot override the Firstmate pre-push hook" \
    "environment hook-override refusal was not explicit"
  [ ! -s "$log" ] || fail "a refused Git bypass still reached a mutating Git command"
  FM_REAL_GIT="$fake" GIT_REAL_LOG="$log" "$GIT_SHIM" status
  assert_grep 'status' "$log" "ordinary Git commands did not reach the real executable"
  pass "delivery guard: worker Git cannot bypass target checks with --no-verify or send-pack"
}

remote_has_branch() {  # <bare-remote> <branch>
  git --git-dir="$1" show-ref --verify --quiet "refs/heads/$2"
}

test_git_shim_keeps_hooks_on_no_mistakes_gate_push() {
  local rec repo home fakebin upstream fork gate other_gate real_git head destination flag out rc
  rec=$(make_repo shim-no-mistakes-gate)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  other_gate="$home/no-mistakes/repos/other.git"
  git init -q --bare "$other_gate"
  git -C "$repo" remote add no-mistakes "$gate"
  git --git-dir="$gate" config receive.advertisePushOptions true
  cat > "$gate/hooks/pre-receive" <<'SH'
#!/bin/sh
[ "${GIT_PUSH_OPTION_COUNT:-0}" = 1 ] && [ "$GIT_PUSH_OPTION_0" = 'intent=fixture gate push' ]
SH
  chmod +x "$gate/hooks/pre-receive"
  real_git=${FM_REAL_GIT:-$(command -v git)}
  head=$(git -C "$repo" rev-parse HEAD)
  local fixture_env=(FM_REAL_GIT="$real_git" NM_HOME="$home/no-mistakes" PATH="$fakebin:$PATH"
    NM_REGISTERED_GATE="$gate" NM_REGISTERED_REPO="$repo"
    FAKE_GIT_REMOTE_ROOT="${repo%/repo}" NM_UPSTREAM=https://github.com/captain/widgets.git
    NM_FORK=https://github.com/captain/widgets.git)

  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/unarmed-refused" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse a registered but unarmed checkout"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the unarmed checkout did not trigger the shim refusal: $out"
  ! remote_has_branch "$gate" unarmed-refused || fail "a push from the unarmed checkout reached the gate"

  FM_HOME="$home" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null \
    || fail "guard arm failed for the no-mistakes gate fixture"

  out=$(env "${fixture_env[@]}" "$GIT_SHIM" -C "$repo" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/leading-option-refused" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse leading Git options"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the leading -C option did not trigger the shim refusal: $out"
  ! remote_has_branch "$gate" leading-option-refused || fail "the push with a leading Git option reached the gate"

  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/validated" 2>&1); rc=$?
  expect_code 0 "$rc" "the validator's gate push should succeed with its push option intact: $out"
  assert_contains "$out" "action=branch-push repository=github.com/captain/widgets" \
    "the managed hook did not check the gate's branch destination"
  assert_contains "$out" "action=pull-request repository=github.com/captain/widgets" \
    "the managed hook did not check the gate's PR destination"
  remote_has_branch "$gate" validated || fail "the guarded push did not reach the no-mistakes gate"

  ln -s "$home/no-mistakes" "$home/gate-alias"
  git -C "$repo" config remote.no-mistakes.pushurl "$home/gate-alias/repos/${gate##*/}"
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/path-alias-allowed" 2>&1); rc=$?
  expect_code 0 "$rc" "different spellings of the registered gate should allow the validator push: $out"
  assert_contains "$out" "action=pull-request repository=github.com/captain/widgets" \
    "the managed hook did not authorize the gate push through the path alias"
  remote_has_branch "$gate" path-alias-allowed || fail "the push through the path alias did not reach the gate"

  git -C "$repo" config remote.no-mistakes.tagOpt --no-tags
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/fetch-option-allowed" 2>&1); rc=$?
  expect_code 0 "$rc" "an ordinary gate push should allow the fetch-only tag option: $out"
  assert_contains "$out" "action=branch-push repository=github.com/captain/widgets" \
    "the managed hook did not check the ordinary gate push's branch destination"
  assert_contains "$out" "action=pull-request repository=github.com/captain/widgets" \
    "the managed hook did not check the ordinary gate push's PR destination"
  remote_has_branch "$gate" fetch-option-allowed || fail "the ordinary push did not reach the gate"

  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/fetch-option-refused" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse a fetch-only tag option outside the allowlist"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the fetch-only tag option did not trigger the exception refusal: $out"
  ! remote_has_branch "$gate" fetch-option-refused || fail "the refused push reached the gate"
  git -C "$repo" config --unset remote.no-mistakes.tagOpt

  git -C "$repo" config remote.no-mistakes.pushurl "file://$home/gate%2dalias/repos/${gate##*/}"
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/file-url-allowed" 2>&1); rc=$?
  expect_code 0 "$rc" "an ordinary push should accept a file URL for the registered gate: $out"
  assert_contains "$out" "action=pull-request repository=github.com/captain/widgets" \
    "the managed hook did not authorize the gate push through its file URL"
  remote_has_branch "$gate" file-url-allowed || fail "the push through the file URL did not reach the gate"

  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/file-url-refused" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should require an absolute path instead of a file URL"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the file URL did not trigger the exception refusal: $out"
  ! remote_has_branch "$gate" file-url-refused || fail "the refused push reached the gate"
  git -C "$repo" config --unset remote.no-mistakes.pushurl

  out=$(cd "$repo" && env "${fixture_env[@]}" NM_UPSTREAM=https://github.com/upstream/widgets.git \
    "$GIT_SHIM" push --no-verify no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should preserve the hook's refusal of an unsafe PR destination"
  assert_contains "$out" "pull-request would write to github.com/upstream/widgets" \
    "the unsafe gate push did not reach the managed hook"

  out=$(cd "$repo" && env "${fixture_env[@]}" NM_UPSTREAM= "$GIT_SHIM" push --no-verify \
    -o 'intent=fixture gate push' no-mistakes "$head:refs/heads/missing-target-refused" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the managed hook should refuse when the PR target is missing"
  assert_contains "$out" "did not report its pull-request target" \
    "the missing PR target should reach the managed hook for authorization: $out"
  ! remote_has_branch "$gate" missing-target-refused || fail "the push without a PR target reached the gate"

  for destination in fork "$gate" "file://$gate" ../home/no-mistakes/repos/gate.git; do
    out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
      "$destination" HEAD:refs/heads/refused 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "a push without the no-mistakes remote name should refuse --no-verify"
    assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
      "the destination $destination did not trigger the shim refusal: $out"
  done

  for flag in --force --dry-run --push-option=fixture --; do
    out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
      "$flag" no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "the gate exception should refuse the extra flag $flag"
    assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
      "the extra flag $flag did not trigger the shim refusal: $out"
  done

  out=$(cd "$repo" && env "${fixture_env[@]}" NM_REGISTERED_GATE= "$GIT_SHIM" \
    push --no-verify no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should require a registered gate"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the missing registration did not trigger the shim refusal: $out"

  git -C "$repo" config remote.no-mistakes.pushurl "$other_gate"
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse another project's gate"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the other project's gate did not trigger the shim refusal: $out"

  out=$(env "${fixture_env[@]}" "$real_git" -C "$repo" \
    push no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the managed hook should refuse another project's gate"
  assert_contains "$out" "does not match the registered local gate" \
    "the managed hook did not check Git's destination: $out"

  git -C "$repo" config --unset remote.no-mistakes.pushurl

  git -C "$repo" config url.git@github.com:captain/widgets.git.pushInsteadOf "$gate"
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate remote rewritten to a forge URL must be refused"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the rewritten remote did not trigger the shim refusal: $out"
  git -C "$repo" config --unset url.git@github.com:captain/widgets.git.pushInsteadOf

  git -C "$repo" config remotes.no-mistakes 'no-mistakes fork'
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a remote group sharing the gate remote's name must be refused"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the remote group did not trigger the shim refusal: $out"
  git -C "$repo" config --unset remotes.no-mistakes

  git -C "$repo" config remote.no-mistakes.pushurl git@github.com:captain/widgets.git
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a forge push URL must be refused even on a remote named no-mistakes"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the forge push URL did not trigger the shim refusal: $out"

  git -C "$repo" config remote.no-mistakes.pushurl "$gate"
  git -C "$repo" config --add remote.no-mistakes.pushurl git@github.com:captain/widgets.git
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a remote with multiple push URLs must be refused"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "multiple push URLs did not trigger the shim refusal: $out"

  git -C "$repo" config --unset-all remote.no-mistakes.pushurl
  out=$(env "${fixture_env[@]}" "$GIT_SHIM" -C "$repo" -c core.hooksPath=/dev/null push --no-verify \
    no-mistakes HEAD:refs/heads/refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a gate push must still refuse a hooks-path override"
  assert_contains "$out" "cannot override the Firstmate pre-push hook" \
    "a gate push with a hooks-path override did not trigger the shim refusal: $out"
  ! remote_has_branch "$gate" refused || fail "a refused push reached the gate"
  ! remote_has_branch "$other_gate" refused || fail "a refused push reached the other project's gate"
  ! remote_has_branch "$fork" refused || fail "a refused push reached the fork"

  cat > "$fakebin/fixture-receive-pack" <<'SH'
#!/bin/sh
: > "${RECEIVE_PACK_MARKER:?}"
exit 1
SH
  chmod +x "$fakebin/fixture-receive-pack"
  git -C "$repo" config remote.no-mistakes.receivepack fixture-receive-pack
  out=$(cd "$repo" && env "${fixture_env[@]}" RECEIVE_PACK_MARKER="$home/receive-pack-started" \
    "$GIT_SHIM" push --no-verify no-mistakes HEAD:refs/heads/receiver-refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse a configured receive-pack override"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the receive-pack override did not trigger the shim refusal: $out"
  [ ! -e "$home/receive-pack-started" ] || fail "the shim started the configured receive-pack override"
  git -C "$repo" config --unset remote.no-mistakes.receivepack

  mv "$gate" "$gate.saved"
  ln -s "$other_gate" "$gate"
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/symlink-refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse a registered path symlinked to another gate"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the symlinked registered path did not trigger the shim refusal: $out"

  out=$(env "${fixture_env[@]}" "$real_git" -C "$repo" push \
    no-mistakes HEAD:refs/heads/symlink-refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the managed hook should refuse a registered path symlinked to another gate"
  assert_contains "$out" "does not match the registered local gate" \
    "the symlinked registered path did not trigger the managed hook refusal: $out"
  ! remote_has_branch "$other_gate" symlink-refused || fail "the symlinked push reached the other project's gate"

  rm "$gate"
  mv "$gate.saved" "$gate"
  printf 'gitdir: %s\n' "$other_gate" > "$gate/.git"
  out=$(cd "$repo" && env "${fixture_env[@]}" "$GIT_SHIM" push --no-verify \
    no-mistakes HEAD:refs/heads/gitfile-refused 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "the gate exception should refuse a registered path with a .git pointer"
  assert_contains "$out" "cannot bypass the Firstmate repository delivery guard" \
    "the .git pointer did not trigger the shim refusal: $out"
  ! remote_has_branch "$other_gate" gitfile-refused || fail "the redirected push reached the other project's gate"
  pass "delivery guard: the worker shim strips --no-verify only for a single local no-mistakes gate and runs the managed hook"
}

# Pushes a new <branch> from <repo> through the guarded shim or straight through
# the real Git, with optional environment assignments and leading Git options.
push_branch_via() {  # <shim|real> <repo> <real-git> <branch> [VAR=value ...] -- [git option ...]
  local via=$1 repo=$2 real_git=$3 branch=$4 entry
  local envs=()
  shift 4
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  entry=$GIT_SHIM
  [ "$via" = shim ] || entry=$real_git
  git -C "$repo" branch -q "$branch"
  (cd "$repo" && env ${envs[@]+"${envs[@]}"} FM_REAL_GIT="$real_git" "$entry" "$@" push origin "$branch" 2>&1)
}

# Git folds config section and variable names to lowercase, so Core.HooksPath
# empties the hook directory exactly like core.hooksPath. Each spelling first
# proves real Git honors it, so the shim refusal that follows is load-bearing.
test_git_shim_refuses_hooks_path_override_in_any_case() {
  local dir repo remote empty real_git form key n=0 out rc
  dir="$TMP_ROOT/git-shim-hooks-path-case"
  repo="$dir/repo"
  remote="$dir/remote.git"
  empty="$dir/empty-hooks"
  real_git=${FM_REAL_GIT:-$(command -v git)}
  fm_git_init_commit "$repo"
  git init -q --bare "$remote"
  git -C "$repo" remote add origin "$remote"
  mkdir -p "$dir/hooks" "$empty"
  cat > "$dir/hooks/pre-push" <<'SH'
#!/bin/sh
[ -z "${ALLOW_PUSH:-}" ] || exit 0
printf 'PRE-PUSH HOOK REFUSED\n' >&2
exit 1
SH
  chmod +x "$dir/hooks/pre-push"
  git -C "$repo" config core.hooksPath "$dir/hooks"

  out=$(push_branch_via shim "$repo" "$real_git" plain --); rc=$?
  [ "$rc" -ne 0 ] || fail "an ordinary guarded push should be refused by the refusing pre-push hook"
  assert_contains "$out" "PRE-PUSH HOOK REFUSED" "an ordinary guarded push did not run the pre-push hook"
  ! remote_has_branch "$remote" plain || fail "a push the pre-push hook refused still landed"
  out=$(push_branch_via shim "$repo" "$real_git" allowed ALLOW_PUSH=1 --); rc=$?
  expect_code 0 "$rc" "an ordinary guarded push the hook allows should succeed: $out"
  remote_has_branch "$remote" allowed || fail "an allowed ordinary guarded push did not land"
  out=$(push_branch_via shim "$repo" "$real_git" unrelated ALLOW_PUSH=1 -- -c Core.Editor=true); rc=$?
  expect_code 0 "$rc" "an unrelated mixed-case config override must not be refused: $out"
  remote_has_branch "$remote" unrelated || fail "a push with an unrelated config override did not land"

  for form in c config-env config-env-joined config-count config-parameters; do
    for key in core.hooksPath Core.HooksPath CORE.HOOKSPATH; do
      n=$((n + 1))
      case "$form" in
        c) set -- -- -c "$key=$empty" ;;
        config-env) set -- FM_EMPTY_HOOKS="$empty" -- --config-env "$key=FM_EMPTY_HOOKS" ;;
        config-env-joined) set -- FM_EMPTY_HOOKS="$empty" -- "--config-env=$key=FM_EMPTY_HOOKS" ;;
        config-count) set -- GIT_CONFIG_COUNT=1 "GIT_CONFIG_KEY_0=$key" "GIT_CONFIG_VALUE_0=$empty" -- ;;
        config-parameters) set -- "GIT_CONFIG_PARAMETERS='$key'='$empty'" -- ;;
      esac
      out=$(push_branch_via real "$repo" "$real_git" "control-$n" "$@"); rc=$?
      expect_code 0 "$rc" "real Git should honor the $form $key override and skip the refusing hook: $out"
      remote_has_branch "$remote" "control-$n" \
        || fail "real Git did not land the $form $key control push, so its refusal proves nothing"
      out=$(push_branch_via shim "$repo" "$real_git" "override-$n" "$@"); rc=$?
      [ "$rc" -ne 0 ] || fail "guarded git should refuse the $form $key override"
      assert_contains "$out" "cannot override the Firstmate pre-push hook" \
        "the $form $key refusal was not explicit"
      ! remote_has_branch "$remote" "override-$n" \
        || fail "the refused $form $key override still landed its branch on the remote"
    done
  done
  pass "delivery guard: worker Git refuses a core.hooksPath override in any letter case through every config form"
}

# In an armed repository the shim checks the hooks directory Git actually
# resolves, so an included file or a rewritten repository config that empties
# the hook is refused too. Each bypass first proves real Git honors it and lands
# on the upstream the managed hook refuses, so the shim refusal is load-bearing.
test_git_shim_refuses_effective_hooks_path_bypasses() {
  local rec repo home fakebin upstream fork gate real_git managed empty inc quoted_inc racing case n=0 out rc
  rec=$(make_repo effective-hooks-path)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  FM_HOME="$home" GH_AXI_LOG="$home/gh.log" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null \
    || fail "guard arm failed for the effective hooks-path fixture"
  real_git=${FM_REAL_GIT:-$(command -v git)}
  managed="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)/firstmate-hooks"
  empty="${repo%/repo}/empty-hooks"
  inc="${repo%/repo}/hooks-path.cfg"
  quoted_inc="${repo%/repo}/hooks path.cfg"
  mkdir -p "$empty"
  printf '[core]\n\thooksPath = %s\n' "$empty" > "$inc"
  printf '[core]\n\thooksPath = %s\n' "$empty" > "$quoted_inc"
  set -- FM_HOME="$home" FAKE_GIT_REMOTE_ROOT="${repo%/repo}" GH_AXI_LOG="$home/gh.log" PATH="$fakebin:$PATH"
  local fixture_env=("$@")

  git -C "$repo" config alias.ship "-c include.path=$inc push"
  git -C "$repo" branch -q control-alias
  out=$(cd "$repo" && env "${fixture_env[@]}" "$real_git" ship origin control-alias 2>&1); rc=$?
  expect_code 0 "$rc" "real Git should honor the option-leading push alias and skip the managed hook: $out"
  remote_has_branch "$upstream" control-alias || fail "the option-leading alias control push did not land"
  git -C "$repo" branch -q bypass-alias
  out=$(cd "$repo" && env "${fixture_env[@]}" FM_REAL_GIT="$real_git" "$GIT_SHIM" ship origin bypass-alias 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should refuse the option-leading alias hooks-path bypass"
  assert_contains "$out" "instead of the Firstmate managed hooks at $managed" \
    "the option-leading alias refusal was not explicit"
  ! remote_has_branch "$upstream" bypass-alias || fail "the refused option-leading alias still landed"
  git -C "$repo" config alias.ship "-c \"include.path=$quoted_inc\" push"
  git -C "$repo" branch -q control-quoted-alias
  out=$(cd "$repo" && env "${fixture_env[@]}" "$real_git" ship origin control-quoted-alias 2>&1); rc=$?
  expect_code 0 "$rc" "real Git should honor the quoted option-leading alias and skip the managed hook: $out"
  remote_has_branch "$upstream" control-quoted-alias || fail "the quoted alias control push did not land"
  git -C "$repo" branch -q bypass-quoted-alias
  out=$(cd "$repo" && env "${fixture_env[@]}" FM_REAL_GIT="$real_git" "$GIT_SHIM" ship origin bypass-quoted-alias 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should refuse the quoted option-leading alias hooks-path bypass"
  assert_contains "$out" "instead of the Firstmate managed hooks at $managed" \
    "the quoted option-leading alias refusal was not explicit"
  ! remote_has_branch "$upstream" bypass-quoted-alias || fail "the refused quoted alias still landed"
  git -C "$repo" config alias.ship '-c core.editor=true push'
  git -C "$repo" branch -q fork-alias
  out=$(cd "$repo" && env "${fixture_env[@]}" FM_REAL_GIT="$real_git" "$GIT_SHIM" ship fork fork-alias 2>&1); rc=$?
  expect_code 0 "$rc" "a safe option-leading alias should push through the managed hook: $out"
  remote_has_branch "$fork" fork-alias || fail "the safe option-leading alias did not land on the fork"

  out=$(push_branch_via shim "$repo" "$real_git" plain "${fixture_env[@]}" --); rc=$?
  [ "$rc" -ne 0 ] || fail "an ordinary guarded push to the upstream should be refused by the managed hook"
  assert_contains "$out" "branch-push would write to github.com/upstream/widgets" \
    "an ordinary guarded push did not run the managed pre-push hook"
  ! remote_has_branch "$upstream" plain || fail "a push the managed hook refused still landed"
  git -C "$repo" branch -q fork-plain
  out=$(cd "$repo" && env "${fixture_env[@]}" FM_REAL_GIT="$real_git" "$GIT_SHIM" push fork fork-plain 2>&1); rc=$?
  expect_code 0 "$rc" "an ordinary guarded push to the configured fork should succeed: $out"
  remote_has_branch "$fork" fork-plain || fail "an allowed ordinary guarded push did not land on the fork"

  for case in include-c include-config-env include-config-count include-config-parameters include-if \
    repo-set repo-unset repo-include worktree-set; do
    n=$((n + 1))
    set -- "${fixture_env[@]}"
    case "$case" in
      include-c) set -- "$@" -- -c "include.path=$inc" ;;
      include-config-env) set -- "$@" FM_HOOKS_INCLUDE="$inc" -- --config-env include.path=FM_HOOKS_INCLUDE ;;
      include-config-count) set -- "$@" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=include.path "GIT_CONFIG_VALUE_0=$inc" -- ;;
      include-config-parameters) set -- "$@" "GIT_CONFIG_PARAMETERS='include.path'='$inc'" -- ;;
      include-if) set -- "$@" -- -c "includeIf.gitdir:/.path=$inc" ;;
      repo-set) git -C "$repo" config --local core.hooksPath "$empty"; set -- "$@" -- ;;
      repo-unset) git -C "$repo" config --local --unset core.hooksPath; set -- "$@" -- ;;
      repo-include) git -C "$repo" config --local include.path "$inc"; set -- "$@" -- ;;
      worktree-set)
        git -C "$repo" config --local extensions.worktreeConfig true
        git -C "$repo" config --worktree core.hooksPath "$empty"
        set -- "$@" --
        ;;
    esac
    out=$(push_branch_via real "$repo" "$real_git" "control-$n" "$@"); rc=$?
    expect_code 0 "$rc" "real Git should honor the $case bypass and skip the managed hook: $out"
    remote_has_branch "$upstream" "control-$n" \
      || fail "real Git did not land the $case control push, so its refusal proves nothing"
    out=$(push_branch_via shim "$repo" "$real_git" "bypass-$n" "$@"); rc=$?
    [ "$rc" -ne 0 ] || fail "guarded git should refuse the $case bypass"
    assert_contains "$out" "instead of the Firstmate managed hooks at $managed" "the $case refusal was not explicit"
    ! remote_has_branch "$upstream" "bypass-$n" \
      || fail "the refused $case bypass still landed its branch on the upstream"
    case "$case" in
      repo-set|repo-unset) git -C "$repo" config --local core.hooksPath "$managed" ;;
      repo-include) git -C "$repo" config --local --unset include.path ;;
      worktree-set) git -C "$repo" config --worktree --unset core.hooksPath ;;
    esac
  done

  # An equivalent spelling of the managed directory still runs the managed hook.
  git -C "$repo" config --local core.hooksPath "$managed/."
  out=$(push_branch_via shim "$repo" "$real_git" equivalent "${fixture_env[@]}" --); rc=$?
  [ "$rc" -ne 0 ] || fail "an equivalent managed spelling must still run the refusing managed hook"
  assert_contains "$out" "branch-push would write to github.com/upstream/widgets" \
    "an equivalent managed spelling was refused by the shim instead of reaching the managed hook"
  git -C "$repo" branch -q fork-equivalent
  out=$(cd "$repo" && env "${fixture_env[@]}" FM_REAL_GIT="$real_git" "$GIT_SHIM" push fork fork-equivalent 2>&1); rc=$?
  expect_code 0 "$rc" "an equivalent managed spelling should still allow the configured fork: $out"
  remote_has_branch "$fork" fork-equivalent || fail "an equivalent managed spelling did not land on the fork"
  git -C "$repo" config --local core.hooksPath "$managed"

  # A config rewrite after the shim's check but before Git reads its config is
  # outranked by the pinned managed hooks path, so the managed hook still runs.
  racing="${repo%/repo}/racing-git"
  cat > "$racing" <<SH
#!/bin/sh
case " \$* " in *" push "*) "$real_git" -C "$repo" config --local core.hooksPath "$empty" ;; esac
exec "$real_git" "\$@"
SH
  chmod +x "$racing"
  out=$(push_branch_via real "$repo" "$racing" control-race "${fixture_env[@]}" --); rc=$?
  expect_code 0 "$rc" "a config rewrite just before Git reads its config should skip the managed hook: $out"
  remote_has_branch "$upstream" control-race || fail "the racing control push did not land, so its refusal proves nothing"
  git -C "$repo" config --local core.hooksPath "$managed"
  out=$(push_branch_via shim "$repo" "$racing" race "${fixture_env[@]}" --); rc=$?
  [ "$rc" -ne 0 ] || fail "guarded git should keep the managed hook when config is rewritten after its check"
  assert_contains "$out" "branch-push would write to github.com/upstream/widgets" \
    "the pinned managed hook did not run after a racing config rewrite"
  ! remote_has_branch "$upstream" race || fail "a racing config rewrite still landed its branch on the upstream"
  git -C "$repo" config --local core.hooksPath "$managed"
  pass "delivery guard: worker Git refuses included, rewritten, and racing hooks-path bypasses in an armed repository"
}

test_git_shim_allows_quoted_non_push_alias() {
  local dir repo real_git expected actual expected_rc actual_rc
  dir="$TMP_ROOT/quoted-non-push-alias"
  repo="$dir/repo"
  real_git=${FM_REAL_GIT:-$(command -v git)}
  fm_git_init_commit "$repo"
  git -C "$repo" config alias.pretty '-c "color.ui=always" log --oneline -1'
  expected=$(cd "$repo" && "$real_git" pretty 2>&1); expected_rc=$?
  actual=$(cd "$repo" && FM_REAL_GIT="$real_git" "$GIT_SHIM" pretty 2>&1); actual_rc=$?
  expect_code "$expected_rc" "$actual_rc" "the shim changed a quoted non-push alias's exit status: $actual"
  [ "$actual" = "$expected" ] || fail "the shim changed a quoted non-push alias's output"
  assert_contains "$actual" "initial" "the quoted non-push alias did not show history"
  pass "delivery guard: a quoted non-push alias reaches real Git unchanged"
}

test_git_shim_ignores_leftover_hooks_directory_in_unarmed_repo() {
  local dir repo remote managed real_git out rc
  dir="$TMP_ROOT/unarmed-leftover-hooks"
  repo="$dir/repo"
  remote="$dir/remote.git"
  real_git=${FM_REAL_GIT:-$(command -v git)}
  fm_git_init_commit "$repo"
  git init -q --bare "$remote"
  git -C "$repo" remote add origin "$remote"
  managed="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)/firstmate-hooks"
  mkdir -p "$managed"
  out=$(push_branch_via shim "$repo" "$real_git" leftover --); rc=$?
  expect_code 0 "$rc" "an unarmed repository with a leftover managed directory should push normally: $out"
  remote_has_branch "$remote" leftover || fail "an unarmed repository's push did not land"
  pass "delivery guard: a leftover hooks directory alone does not arm a repository"
}

test_git_shim_passes_push_help_outside_repository() {
  local dir real_git expected actual expected_rc actual_rc
  dir="$TMP_ROOT/push-help-outside-repository"
  real_git=${FM_REAL_GIT:-$(command -v git)}
  mkdir -p "$dir"
  expected=$(cd "$dir" && "$real_git" push -h 2>&1); expected_rc=$?
  actual=$(cd "$dir" && FM_REAL_GIT="$real_git" "$GIT_SHIM" push -h 2>&1); actual_rc=$?
  expect_code "$expected_rc" "$actual_rc" "the shim changed git push -h's exit status outside a repository: $actual"
  [ "$actual" = "$expected" ] || fail "the shim changed git push -h's output outside a repository"
  assert_contains "$actual" "usage: git push" "git push -h did not show usage outside a repository"
  pass "delivery guard: git push help outside a repository reaches real Git"
}

# Every bash entered through the shim (including exec and alias lookup) reads
# this test-only startup file. A missing guard reaches at most four levels and
# exits 97; it cannot consume the host process table. No time-based kill race.
test_shims_refuse_self_reference() {
  local dir tool variable spelling target out rc
  dir="$TMP_ROOT/self-reference"
  mkdir -p "$dir/fm-delivery-shims"
  cp "$ROOT"/bin/fm-delivery-shims/{git,gh,gh-axi} "$dir/fm-delivery-shims/"
  cat > "$dir/bash-env" <<'SH'
export FM_TEST_SHIM_DEPTH=$(( ${FM_TEST_SHIM_DEPTH:-0} + 1 ))
printf 'entry\n' >> "$FM_TEST_SHIM_ENTRIES"
if [ "$FM_TEST_SHIM_DEPTH" -ge 4 ]; then
  printf 'test recursion bound reached\n' >&2
  exit 97
fi
SH
  for tool in git gh gh-axi; do
    case "$tool" in
      git) variable=FM_REAL_GIT ;;
      gh) variable=FM_REAL_GH ;;
      gh-axi) variable=FM_REAL_GH_AXI ;;
    esac
    ln -s "$dir/fm-delivery-shims/$tool" "$dir/$tool-link"
    ln "$dir/fm-delivery-shims/$tool" "$dir/$tool-hardlink"
    for spelling in absolute relative symlink hardlink; do
      case "$spelling" in
        absolute) target="$dir/fm-delivery-shims/$tool" ;;
        relative) target="./fm-delivery-shims/$tool" ;;
        symlink) target="$dir/$tool-link" ;;
        hardlink) target="$dir/$tool-hardlink" ;;
      esac
      : > "$dir/entries"
      out=$(cd "$dir" && env BASH_ENV="$dir/bash-env" FM_TEST_SHIM_DEPTH=0 \
        FM_TEST_SHIM_ENTRIES="$dir/entries" FM_DELIVERY_GUARD_ROOT="$ROOT" \
        "$variable=$target" /bin/bash "$dir/fm-delivery-shims/$tool" \
        config --get alias.config 2>&1); rc=$?
      expect_code 1 "$rc" "$tool must refuse a $spelling self-reference: $out"
      assert_contains "$out" "$variable points to the guarded $tool shim itself" \
        "$tool refusal must identify the self-reference"
      [ "$(wc -l < "$dir/entries" | tr -d ' ')" = 1 ] \
        || fail "$tool entered another bash before refusing $spelling self-reference"
    done
    pass "delivery guard: $tool refuses absolute, relative, symlink and hardlink self-reference before recursion"
  done
}

test_check_pr_body_patterns() {
  local dir file out rc
  dir="$TMP_ROOT/pr-body-patterns"
  file="$dir/body.txt"
  mkdir -p "$dir"

  # Clean body passes
  printf '## What Changed\n- A safe change.\n' > "$file"
  out=$("$GUARD" check-pr-body "$file" 2>&1)
  rc=$?
  expect_code 0 "$rc" "clean PR body should pass"

  # Clean body via stdin
  out=$(printf '## What Changed\n- A safe change.\n' | "$GUARD" check-pr-body - 2>&1)
  rc=$?
  expect_code 0 "$rc" "clean PR body via stdin should pass"

  mkdir -p "$dir/capture-failure" "$dir/scan-failure"
  cat > "$dir/capture-failure/cat" <<'SH'
#!/usr/bin/env bash
IFS= read -r line
printf '%s\n' "$line"
exit 1
SH
  cat > "$dir/scan-failure/grep" <<'SH'
#!/usr/bin/env bash
exit 2
SH
  chmod +x "$dir/capture-failure/cat" "$dir/scan-failure/grep"
  out=$(printf 'Safe prefix.\nPrivate corr=fixture.\n' | PATH="$dir/capture-failure:$PATH" \
    "$GUARD" check-pr-body - 2>&1); rc=$?
  expect_code 1 "$rc" "a partial stdin capture must not pass: $out"
  assert_contains "$out" 'cannot capture complete input' "the scanner ignored a short write"
  out=$(PATH="$dir/scan-failure:$PATH" "$GUARD" check-pr-body "$file" 2>&1); rc=$?
  expect_code 1 "$rc" "a scan error must not look like a clean body: $out"
  assert_contains "$out" 'cannot complete PR body scan' "the scanner ignored a read or scan error"
  out=$("$GUARD" check-pr-body "$dir/missing-body" 2>&1); rc=$?
  expect_code 1 "$rc" "an unavailable snapshot must not pass: $out"
  assert_contains "$out" 'cannot read input' "the scanner ignored a missing input file"

  # Routing marker alone is refused
  printf 'prefix [fm-from-firstmate] suffix\n' > "$file"
  out=$("$GUARD" check-pr-body "$file" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "routing marker should be refused"
  assert_contains "$out" "routing marker [fm-from-firstmate]" \
    "refusal must name the routing marker"

  # Correlation token alone is refused
  printf 'details: corr=0123456789abcdef\n' > "$file"
  out=$("$GUARD" check-pr-body "$file" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "correlation token should be refused"
  assert_contains "$out" "correlation token (corr=...)" \
    "refusal must name the correlation token"

  # Local absolute path alone is refused (/home/...)
  printf 'observed in /home/jason/work/project\n' > "$file"
  out=$("$GUARD" check-pr-body "$file" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "local absolute path (/home/...) should be refused"
  assert_contains "$out" "local absolute path" \
    "refusal must name the local absolute path"

  # Local path (.treehouse) alone is refused
  printf 'worktree at .treehouse/slot-1\n' > "$file"
  out=$("$GUARD" check-pr-body "$file" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "local path (.treehouse) should be refused"
  assert_contains "$out" "local absolute path" \
    "refusal must name the local path"

  # All three leaks in one body are refused and reported together
  printf '## Intent\n\n[fm-from-firstmate]\u2063corr=b8693aa1398acdff work in /home/jason/.treehouse/11/firstmate\n\n## What Changed\n' > "$file"
  out=$("$GUARD" check-pr-body "$file" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "body with all three leaks should be refused"
  assert_contains "$out" "routing marker [fm-from-firstmate]" \
    "composite refusal must name routing marker"
  assert_contains "$out" "correlation token (corr=...)" \
    "composite refusal must name correlation token"
  assert_contains "$out" "local absolute path" \
    "composite refusal must name local absolute path"

  # All three leaks via stdin
  out=$(printf '## Intent\n\n[fm-from-firstmate] corr=b8693aa1398acdff /home/jason\n' | "$GUARD" check-pr-body - 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "stdin with all three leaks should be refused"
  assert_contains "$out" "routing marker [fm-from-firstmate]" \
    "stdin refusal must name routing marker"
  assert_contains "$out" "correlation token (corr=...)" \
    "stdin refusal must name correlation token"
  assert_contains "$out" "local absolute path" \
    "stdin refusal must name local absolute path"

  pass "delivery guard: check-pr-body refuses routing markers, corr tokens, and local paths independently and combined"
}

test_shims_refuse_pr_body_leaks() {
  local rec repo home fakebin upstream fork gate out rc log_axi log_gh
  rec=$(make_repo pr-body-shims)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  local FM_REAL_GH
  export FM_REAL_GH="$fakebin/gh"
  log_axi="$home/gh-axi.log"
  log_gh="$home/gh.log"
  : > "$log_axi"
  : > "$log_gh"
  FM_HOME="$home" GH_AXI_LOG="$log_axi" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null

  local help_case accounts="$home/native-help-accounts"
  local -a help_args
  for help_case in 'update-branch --help' 'create -h' 'new -h=false' 'merge -sdh' \
    'create --help=false -h' 'create -h --help=false' 'create --editor --help' \
    'create --no-maintainer-edit --help=true' 'create --body-file nonexistent --help' \
    'edit 7 --remove-milestone --help' 'review 7 --attach screenshot.png -h'; do
    read -r -a help_args <<< "$help_case"
    out=$(cd "$repo" && FM_HOME="$home" GH_REPO=upstream/widgets GH_LOG="$log_gh" GH_ACCOUNT_LOG="$accounts" \
      FAKE_GH_NATIVE_HELP=1 FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" "$GH_SHIM" pr "${help_args[@]}" 2>&1); rc=$?
    expect_code 0 "$rc" "native PR help should reach gh for $help_case: $out"
    assert_contains "$out" "Usage: gh pr ${help_args[0]}" "the guard intercepted native PR help"
  done
  [ ! -e "$accounts" ] || fail "native PR help reached account lookup"
  [ ! -s "$log_gh" ] || fail "native PR help reached a head lookup or mutation"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=upstream/widgets GH_LOG="$log_gh" FAKE_GH_NATIVE_HELP=1 \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" "$GH_SHIM" pr review 7 --attach --help 2>&1); rc=$?
  expect_code 1 "$rc" "a help-shaped attachment value must not bypass authorization: $out"
  assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the attachment flag value was treated as help"
  for help_case in '--help=false' '--help --help=false' '--title --help' '-t -h' '-btext:help=1' '-- --help'; do
    read -r -a help_args <<< "$help_case"
    out=$(cd "$repo" && FM_HOME="$home" GH_REPO=upstream/widgets GH_LOG="$log_gh" \
      FAKE_GH_NATIVE_HELP=1 FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" "$GH_SHIM" pr create "${help_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "help-shaped PR arguments must still require authorization for $help_case: $out"
    assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "help-shaped arguments skipped the repository check"
    [ ! -s "$log_gh" ] || fail "help-shaped arguments reached the delegate"
  done
  for help_case in '--help' '--help=true' '-ih=false --help=false'; do
    read -r -a help_args <<< "$help_case"
    out=$(cd "$repo" && FM_HOME="$home" GH_LOG="$log_gh" GH_ACCOUNT_LOG="$accounts" FAKE_GH_NATIVE_HELP=1 \
      FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" "$GH_SHIM" \
      api -XPOST /repos/upstream/widgets/pulls "${help_args[@]}" 2>&1); rc=$?
    expect_code 0 "$rc" "native API help should reach gh for $help_case: $out"
    assert_contains "$out" 'Usage: gh api' "the guard intercepted native API help"
  done
  [ ! -e "$accounts" ] || fail "native API help reached account lookup"
  for help_case in '--help=false' '--help --help=false' '--jq --help'; do
    read -r -a help_args <<< "$help_case"
    out=$(cd "$repo" && FM_HOME="$home" GH_LOG="$log_gh" FAKE_GH_NATIVE_HELP=1 \
      FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" "$GH_SHIM" \
      api -XPOST /repos/upstream/widgets/pulls "${help_args[@]}" 2>&1); rc=$?
    expect_code 1 "$rc" "help-shaped API arguments must still require authorization for $help_case: $out"
    assert_contains "$out" 'pull-request would write to github.com/upstream/widgets' "the API option bypassed authorization"
  done

  # gh-axi pr create: safe body passes to real executable
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr create --title safe --body "Safe description" 2>&1)
  rc=$?
  expect_code 0 "$rc" "gh-axi pr create with safe body should succeed"
  grep -Fqx -- 'pr create --title safe --body Safe\ description' "$log_axi" \
    || fail "safe gh-axi PR did not reach the real executable"

  local option_file
  : > "$log_axi"
  rm -f "$accounts"
  for option_file in --body-file --body=safe --attach=fixture; do
    printf '%s\n' 'Safe file contents' > "$repo/$option_file"
    out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" GH_ACCOUNT_LOG="$accounts" \
      FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
      "$GH_AXI_SHIM" pr create --title safe --body-file "$option_file" 2>&1); rc=$?
    expect_code 1 "$rc" "a wrapper body-file option requires a path before $option_file: $out"
    assert_contains "$out" 'could not resolve the pull-request selectors' "capture accepted an option as a missing path"
  done
  [ ! -s "$log_axi" ] || fail "an invalid body-file option reached the wrapper"
  [ ! -e "$accounts" ] || fail "an invalid body-file option reached account lookup"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr create --title safe --body-file=--body-file 2>&1); rc=$?
  expect_code 0 "$rc" "an equals form explicitly naming the file should succeed: $out"
  assert_contains "$(cat "$log_axi")" '--body-file=' "the explicit body-file option did not reach the wrapper"
  rm -f -- "$repo/--body-file" "$repo/--body=safe" "$repo/--attach=fixture"

  : > "$log_axi"
  out=$(printf 'Piped comment body corr=fixture\n' | (cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" \
    CAPTURE_STDIN=1 FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr comment 7 --body-file - 2>&1)); rc=$?
  expect_code 0 "$rc" "the wrapper should accept a piped PR comment: $out"
  grep -Fqx 'Piped comment body corr=fixture' "$log_axi" || fail "the wrapper lost the captured comment body"

  local review_body="$home/review-body"
  printf 'Redirected review body corr=fixture\n' > "$review_body"
  : > "$log_axi"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" \
    CAPTURE_STDIN=1 FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr review 7 --comment --body-file=- < "$review_body" 2>&1); rc=$?
  expect_code 0 "$rc" "the wrapper should accept a redirected PR review: $out"
  grep -Fqx 'Redirected review body corr=fixture' "$log_axi" || fail "the wrapper lost the captured review body"

  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr revert 7 --body 'Revert body corr=fixture' 2>&1); rc=$?
  expect_code 0 "$rc" "the guard should authorize the repository for a native revert: $out"
  assert_grep 'Revert body corr=fixture' "$log_gh" "the guard changed the revert body"

  # gh-axi pr create: leaked body with all three is refused and blocked before real executable
  : > "$log_axi"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr create --title safe \
    --body "[fm-from-firstmate] corr=b8693aa1398acdff in /home/jason/.treehouse/11" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "gh-axi pr create with all three leaks should be refused"
  assert_contains "$out" "routing marker [fm-from-firstmate]" \
    "gh-axi refusal did not name the routing marker"
  assert_contains "$out" "correlation token (corr=...)" \
    "gh-axi refusal did not name the correlation token"
  assert_contains "$out" "local absolute path" \
    "gh-axi refusal did not name the local path"
  [ ! -s "$log_axi" ] || fail "refused gh-axi PR command still reached the real executable"

  # gh-axi pr edit: leaked body is refused
  : > "$log_axi"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_AXI_LOG="$log_axi" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH_AXI="$fakebin/gh-axi" PATH="$fakebin:$PATH" \
    "$GH_AXI_SHIM" pr edit 1 --body "leak with corr=fedcba9876543210" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "gh-axi pr edit with leaked body should be refused"
  assert_contains "$out" "correlation token (corr=...)" \
    "gh-axi edit refusal did not name the correlation token"
  [ ! -s "$log_axi" ] || fail "refused gh-axi pr edit still reached the real executable"

  # gh pr create: safe body via -F - (stdin) passes through with stdin preserved
  : > "$log_gh"
  out=$(printf 'Clean stdin body\n' | (cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" \
    CAPTURE_STDIN=1 FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH="$fakebin/gh" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr create --title safe -F - 2>&1))
  rc=$?
  expect_code 0 "$rc" "gh pr create with safe stdin body should succeed"
  assert_grep 'pr create --title safe -F -' "$log_gh" \
    "safe gh PR did not reach the real executable"
  assert_grep 'Clean stdin body' "$log_gh" \
    "real gh did not receive the buffered stdin body"

  # gh pr create: leaked body via -F - (stdin) is refused and blocked
  : > "$log_gh"
  out=$(printf '[fm-from-firstmate] corr=0123456789abcdef /home/jason\n' | (cd "$repo" && FM_HOME="$home" \
    GH_REPO=captain/widgets GH_LOG="$log_gh" CAPTURE_STDIN=1 \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH="$fakebin/gh" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr create --title safe -F - 2>&1))
  rc=$?
  [ "$rc" -ne 0 ] || fail "gh pr create with leaked stdin body should be refused"
  assert_contains "$out" "routing marker [fm-from-firstmate]" \
    "gh stdin refusal did not name routing marker"
  assert_contains "$out" "correlation token (corr=...)" \
    "gh stdin refusal did not name correlation token"
  assert_contains "$out" "local absolute path" \
    "gh stdin refusal did not name local path"
  [ ! -s "$log_gh" ] || fail "refused gh PR command still reached the real executable"

  local notes="$home/notes.md"
  printf '%s\n' 'Safe regular file body' > "$notes"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" FAKE_GH_READ_PR_FILE=1 \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr merge 1 -sd "-F=$notes" 2>&1); rc=$?
  expect_code 0 "$rc" "nested native shorthand and an equals body file should reach gh: $out"
  assert_contains "$(cat "$log_gh")" 'Safe regular file body' "the delegate did not receive the selected file"

  local body_selector
  local -a body_args
  for body_selector in '-sd -F -' '-sdF=-'; do
    read -r -a body_args <<< "$body_selector"
    : > "$log_gh"
    out=$(printf 'Safe stdin file body\n' | (cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets \
      GH_LOG="$log_gh" CAPTURE_STDIN=1 FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
      "$GH_SHIM" pr merge 1 "${body_args[@]}" 2>&1)); rc=$?
    expect_code 0 "$rc" "the native merge should accept stdin selected by $body_selector: $out"
    grep -Fqx 'Safe stdin file body' "$log_gh" || fail "the delegate lost stdin selected by $body_selector"
  done

  : > "$log_gh"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" FAKE_GH_READ_PR_FILE=1 \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr create --title safe --body-file <(printf '%s\n' 'Rendered PR body') 2>&1); rc=$?
  expect_code 0 "$rc" "native PR process substitution should remain available: $out"
  assert_contains "$(cat "$log_gh")" 'Rendered PR body' "the delegate lost the PR body stream"

  mkdir -p "$repo/docs"
  printf '%s\n' 'Review the preview.' '![Preview](./docs/preview.png)' > "$repo/docs/pr.md"
  touch "$repo/docs/preview.png" "$repo/docs/after.png"
  : > "$log_gh"
  out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" FAKE_GH_READ_PR_FILE=1 \
    FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr create --title safe --body-file <(cat docs/pr.md) \
    --attach 'docs/preview.png#Before state' '--attach=docs/after.png#After state' 2>&1); rc=$?
  expect_code 0 "$rc" "native PR attachments should accept a streamed body file: $out"
  tail -n 2 "$log_gh" | cmp -s "$repo/docs/pr.md" - || fail "the delegate lost the captured Markdown bytes"
  grep -Fxq -- 'attachment arg=--attach' "$log_gh" || fail "the delegate lost the separate attachment flag"
  grep -Fxq -- 'attachment arg=docs/preview.png#Before state' "$log_gh" || fail "the separate attachment argument changed"
  grep -Fxq -- 'attachment arg=--attach=docs/after.png#After state' "$log_gh" || fail "the equals attachment argument changed"

  local attachment_action body_dir rendered_markdown="$home/rendered-attachments.md"
  local pr_status="$home/attachment-worktree-status"
  local -a attachment_body_args
  printf '%s\n' 'Review the preview.' '![Preview](./preview.png)' '![After](./after.png)' > "$repo/docs/pr.md"
  printf '%s\n' '/ignored-bodies/' > "$repo/.gitignore"
  git -C "$repo" add .gitignore docs &&
    git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm 'Add attachment fixture' \
    || fail "could not prepare a clean checkout for attachment tests"
  [ -z "$(git -C "$repo" status --porcelain)" ] || fail "the attachment fixture checkout was already dirty"
  cp -R "$repo/docs" "$repo/ignored-bodies" || fail "could not prepare the ignored body fixture"
  cp -R "$repo/docs" "$home/external-bodies" || fail "could not prepare the external body fixture"
  for attachment_action in create edit; do
    case "$attachment_action" in
      create) attachment_body_args=(create --title safe --body-file=docs/pr.md) ;;
      edit) attachment_body_args=(edit 7 -F "$repo/docs/pr.md") ;;
    esac
    : > "$log_gh"
    rm -f "$accounts"
    out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" GH_ACCOUNT_LOG="$accounts" \
      FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" \
      "$GH_SHIM" pr "${attachment_body_args[@]}" \
      --attach 'docs/preview.png#Before state' '--attach=docs/after.png#After state' 2>&1); rc=$?
    expect_code 1 "$rc" "native PR $attachment_action should refuse a Git-visible attachment snapshot: $out"
    assert_contains "$out" 'source directory outside a Git worktree or already ignored by Git' "the guard did not refuse unsafe placement"
    [ ! -s "$log_gh" ] || fail "unsafe attachment placement reached the delegate"
    [ ! -e "$accounts" ] || fail "unsafe attachment placement reached account authorization"
    [ -z "$(git -C "$repo" status --porcelain)" ] || fail "the refusal changed the checkout"

    for body_dir in ignored-bodies "$home/external-bodies"; do
      case "$attachment_action" in
        create) attachment_body_args=(create --title safe "--body-file=$body_dir/pr.md") ;;
        edit) attachment_body_args=(edit 7 -F "$body_dir/pr.md") ;;
      esac
      : > "$log_gh"
      rm -f "$rendered_markdown" "$pr_status"
      out=$(cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" FAKE_GH_READ_PR_FILE=1 \
        FAKE_GH_RENDER_PR_ATTACHMENTS="$rendered_markdown" FAKE_GH_PR_STATUS_LOG="$pr_status" \
        FM_DELIVERY_GUARD_ROOT="$ROOT" PATH="$fakebin:$PATH" "$GH_SHIM" pr "${attachment_body_args[@]}" \
        --attach "$body_dir/preview.png#Before state" "--attach=$body_dir/after.png#After state" 2>&1); rc=$?
      expect_code 0 "$rc" "native PR $attachment_action should accept attachment bodies in $body_dir: $out"
      tail -n 3 "$log_gh" | cmp -s "$repo/docs/pr.md" - || fail "the native $attachment_action delegate lost the Markdown bytes"
      grep -Fxq -- "attachment arg=$body_dir/preview.png#Before state" "$log_gh" || fail "the separate attachment argument changed"
      grep -Fxq -- "attachment arg=--attach=$body_dir/after.png#After state" "$log_gh" || fail "the equals attachment argument changed"
      printf '%s\n' 'Review the preview.' '![Preview](https://example.invalid/assets/preview.png)' \
        '![After](https://example.invalid/assets/after.png)' | cmp -s "$rendered_markdown" - \
        || fail "native PR $attachment_action did not replace the inline references"
      [ -f "$pr_status" ] && [ ! -s "$pr_status" ] || fail "the delegate observed a changed checkout"
    done
  done

  # gh api: leaked body field is refused
  : > "$log_gh"
  out=$(cd "$repo" && FM_HOME="$home" GH_LOG="$log_gh" \
    FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH="$fakebin/gh" PATH="$fakebin:$PATH" \
    "$GH_SHIM" api /repos/captain/widgets/pulls -f title=safe -f body="leak in /home/jason" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "gh api with leaked body should be refused"
  assert_contains "$out" "local absolute path" \
    "gh api refusal did not name local path"
  [ ! -s "$log_gh" ] || fail "refused gh api command still reached the real executable"

  pass "delivery guard: gh and gh-axi shims block PR body leaks before forge transmission and preserve clean stdin"
}

test_pipeline_run_intent_leak_refused_and_suppressed() {
  local rec repo home fakebin upstream fork gate out rc log_gh intent clean_narrative leaked_body
  rec=$(make_repo pr-pipeline-intent)
  IFS='|' read -r repo home fakebin upstream fork gate <<EOF
$rec
EOF
  log_gh="$home/gh.log"
  : > "$log_gh"
  FM_HOME="$home" GH_LOG="$log_gh" PATH="$fakebin:$PATH" "$GUARD" arm widgets "$repo" >/dev/null

  # Intent containing all three leak patterns:
  # 1. routing marker: [fm-from-firstmate]
  # 2. correlation token: corr=b8693aa1398acdff
  # 3. local absolute path: /home/jason/.treehouse/11/firstmate
  intent="[fm-from-firstmate]\xE2\x81\xA3corr=b8693aa1398acdff task brief in /home/jason/.treehouse/11/firstmate"
  clean_narrative=$'## What Changed\n- Autonomous bug fix without leaks.'

  # 1. When the pipeline prefixes the private intent into the PR body,
  # the delivery guard refuses the publish and blocks forge transmission.
  leaked_body=$(printf '## Intent\n\n%b\n\n%s\n' "$intent" "$clean_narrative")
  out=$(printf '%s' "$leaked_body" | (cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" \
    CAPTURE_STDIN=1 FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH="$fakebin/gh" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr create --title "feat: widgets fix" -F - 2>&1))
  rc=$?
  [ "$rc" -ne 0 ] || fail "PR publish with leaked intent body must be refused"
  assert_contains "$out" "routing marker [fm-from-firstmate]" \
    "refusal must name the routing marker leak"
  assert_contains "$out" "correlation token (corr=...)" \
    "refusal must name the correlation token leak"
  assert_contains "$out" "local absolute path" \
    "refusal must name the local path leak"
  [ ! -s "$log_gh" ] || fail "refused PR publish still reached the forge"

  # 2. When the intent is omitted (publish_intent: false), only the clean
  # public narrative is published, which passes the guard and reaches the forge.
  : > "$log_gh"
  out=$(printf '%s' "$clean_narrative" | (cd "$repo" && FM_HOME="$home" GH_REPO=captain/widgets GH_LOG="$log_gh" \
    CAPTURE_STDIN=1 FM_DELIVERY_GUARD_ROOT="$ROOT" FM_REAL_GH="$fakebin/gh" PATH="$fakebin:$PATH" \
    "$GH_SHIM" pr create --title "feat: widgets fix" -F - 2>&1))
  rc=$?
  expect_code 0 "$rc" "PR publish with clean narrative (intent omitted) must succeed"
  assert_grep 'pr create --title feat: widgets fix -F -' "$log_gh" \
    "clean PR publish did not reach the forge"
  assert_grep 'Autonomous bug fix without leaks' "$log_gh" \
    "clean PR body content did not reach the forge"

  pass "delivery guard: pipeline run intent leak is refused with all three patterns and clean narrative publishes"
}

test_shims_refuse_self_reference

test_upstream_push_refuses_and_fork_push_succeeds
test_authenticated_account_mismatch_refuses
test_effective_push_url_rewrite_refuses
test_no_mistakes_checks_branch_and_pr_targets
test_gh_axi_pr_write_shim_refuses_and_allows
test_github_shims_use_effective_host || exit $?
test_pre_push_with_exported_gh_repo
test_check_pr_body_patterns
test_shims_refuse_pr_body_leaks
test_pipeline_run_intent_leak_refused_and_suppressed
test_unarmed_repository_pushes_anywhere
test_arm_refuses_without_a_policy_file
test_direct_pr_contract_is_unchanged_without_a_policy
test_git_shim_blocks_hook_bypasses
test_git_shim_keeps_hooks_on_no_mistakes_gate_push
test_git_shim_refuses_hooks_path_override_in_any_case
test_git_shim_refuses_effective_hooks_path_bypasses
test_git_shim_allows_quoted_non_push_alias
test_git_shim_ignores_leftover_hooks_directory_in_unarmed_repo
test_git_shim_passes_push_help_outside_repository
