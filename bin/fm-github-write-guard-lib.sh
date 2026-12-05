#!/usr/bin/env bash
# Shared target resolution for the gh and gh-axi delivery command shims.
# Source after setting FM_GITHUB_GUARD_TOOL to gh or gh-axi.

# shellcheck source=bin/fm-repository-policy-lib.sh
. "$FM_DELIVERY_GUARD_ROOT/bin/fm-repository-policy-lib.sh"

fm_github_guard_upper() { LC_ALL=C tr '[:lower:]' '[:upper:]'; }

fm_github_guard_pr_options() {  # <argv...>; resolve the caller's selectors
  local arg identity options=1 action=$2
  shift 2
  FM_GITHUB_PR_REPO=''
  FM_GITHUB_PR_HOST=''
  FM_GITHUB_PR_URL=''
  while [ "$#" -gt 0 ]; do
    arg=$1
    shift
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && [ "$action" != create ]; then
      case "$arg" in
        https://*/*/pull/*|http://*/*/pull/*)
          [ -z "$FM_GITHUB_PR_URL" ] || return 1
          FM_GITHUB_PR_URL=${arg%/pull/*}
          ;;
      esac
    fi
    [ "$options" = 1 ] || continue
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
      case "$arg" in
        -b|-B|-F|-H|-a|-l|-m|-r|-p|-t|--body|--body-file|--base|--head|--assignee|--add-assignee|--remove-assignee|--label|--add-label|--remove-label|--milestone|--project|--add-project|--remove-project|--reviewer|--add-reviewer|--remove-reviewer|--title|--subject|--match-head-commit|--template|--asset|--repo-dir)
          [ "$#" -gt 0 ] || return 1
          shift
          continue
          ;;
      esac
    fi
    case "$arg" in
      --) [ "$FM_GITHUB_GUARD_TOOL" != gh ] || options=0 ;;
      -R|--repo|--hostname)
        [ "$#" -gt 0 ] && [ -n "$1" ] || return 1
        arg="$arg=$1"
        shift
        ;;
    esac
    case "$arg" in
      -R=*|--repo=*)
        [ -z "$FM_GITHUB_PR_REPO" ] || return 1
        FM_GITHUB_PR_REPO=${arg#*=}
        [ -n "$FM_GITHUB_PR_REPO" ] || return 1
        ;;
      -R?*)
        [ "$FM_GITHUB_GUARD_TOOL" = gh ] && [ -z "$FM_GITHUB_PR_REPO" ] || return 1
        FM_GITHUB_PR_REPO=${arg#-R}
        ;;
      --hostname=*)
        [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] || return 1
        FM_GITHUB_PR_HOST=${arg#*=}
        [ -n "$FM_GITHUB_PR_HOST" ] || return 1
        ;;
    esac
  done
  FM_GITHUB_PR_REPO=${FM_GITHUB_PR_REPO:-${GH_REPO:-}}
  if [[ "$FM_GITHUB_PR_REPO" = */*/* ]]; then
    [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1
    identity=$(fm_repository_url_identity "$FM_GITHUB_PR_REPO") || return 1
    FM_GITHUB_PR_HOST=${identity%%/*}
  fi
}

fm_github_guard_configured_host() {
  local config hosts count
  config=${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:+$XDG_CONFIG_HOME/gh}}
  if [ -z "$config" ]; then
    [ -n "${HOME:-}" ] || return 1
    config=$HOME/.config/gh
  fi

  # go-gh chooses the sole configured host, or github.com for zero or multiple
  # hosts. Read keys only. Refuse unrecognized YAML rather than guessing a host.
  hosts=$config/hosts.yml
  count=0
  if [ -e "$hosts" ] || [ -L "$hosts" ]; then
    [ -f "$hosts" ] && [ -r "$hosts" ] || return 1
    count=$(LC_ALL=C awk '
      { sub(/\r$/, "") }
      /^[ ]*($|#)/ { next }
      /^[ ]/ && n { next }
      /^[a-zA-Z0-9._-]+:[ ]*($|#|\{\}[ ]*($|#))/ {
        key = $0; sub(/:.*/, "", key)
        if (seen[key]++) { invalid = 1; exit }
        host = key; n++; next
      }
      { invalid = 1; exit }
      END { if (invalid) exit 1; if (n == 1) print "host:" host; else print n + 0 }
    ' "$hosts" 2>/dev/null) || return 1
  fi

  # An inline hosts map can take precedence over hosts.yml. Refuse it and
  # unfamiliar root syntax whose keys cannot be proven without parsing YAML.
  if [ -e "$config/config.yml" ] || [ -L "$config/config.yml" ]; then
    [ -f "$config/config.yml" ] && [ -r "$config/config.yml" ] || return 1
    LC_ALL=C awk '
      { sub(/\r$/, "") }
      /^[ ]*($|#)/ { next }
      /^hosts[ ]*:/ { exit 1 }
      /^[a-zA-Z0-9_-]+:/ { setting = 1; next }
      /^[ ]/ && setting { next }
      { exit 1 }
    ' "$config/config.yml" 2>/dev/null || return 1
  fi
  case "$count" in
    host:*) printf '%s\n' "${count#host:}" ;;
    *) printf 'github.com\n' ;;
  esac
}

fm_github_guard_pin_host() {  # [<explicit-host>]
  local host=${1:-${GH_HOST:-}}
  if [ -z "$host" ]; then
    host=$(fm_github_guard_configured_host) || return 1
  fi
  case "$host" in
    ''|*[!a-z0-9.-]*) return 1 ;;
  esac
  export GH_HOST=$host
}

fm_github_guard_effective_target() {  # <selector>; after pinning GH_HOST
  local target=$1 origin identity configured remote remotes url
  if [ -n "$target" ]; then
    case "$target" in
      */*/*) printf '%s\n' "$target" ;;
      */*) printf '%s/%s\n' "$GH_HOST" "$target" ;;
      *) return 1 ;;
    esac
    return 0
  fi
  origin=$(git remote get-url origin 2>/dev/null) || return 1
  identity=$(fm_repository_url_identity "$origin") || return 1
  [ "${identity%%/*}" = "$GH_HOST" ] || return 1
  [ -n "${FM_REAL_GH:-}" ] && [ -x "$FM_REAL_GH" ] || return 1
  configured=$("$FM_REAL_GH" repo set-default --view 2>/dev/null) || return 1
  if [ -n "$configured" ]; then
    [ "$(printf '%s' "$configured" | LC_ALL=C tr '[:upper:]' '[:lower:]')" = "${identity#*/}" ] || return 1
  fi
  # Pinning GH_HOST can change which remotes gh considers, and without a
  # configured default gh can resolve among them. Require one destination.
  remotes=$(git remote 2>/dev/null) || return 1
  while IFS= read -r remote; do
    url=$(git remote get-url "$remote" 2>/dev/null) || return 1
    url=$(fm_repository_url_identity "$url") || return 1
    [ "${url%%/*}" = "$GH_HOST" ] || return 1
    [ -n "$configured" ] || [ "$url" = "$identity" ] || return 1
  done <<< "$remotes"
  printf '%s\n' "$origin"
}

fm_github_guard_pr_mutation() {  # <argv...>
  [ "${1:-}" = pr ] || return 1
  case "${2:-}" in
    create|edit|close|merge|review|ready|reopen|comment|update-branch|revert) return 0 ;;
  esac
  return 1
}

fm_github_guard_parse_api() {  # <arguments after api>
  local arg flag value method='' positional_method='' fields=0 options=1
  FM_GITHUB_API_ARGS=(api)
  FM_GITHUB_API_BODIES=()
  FM_GITHUB_API_BODY_FILES=()
  FM_GITHUB_API_INPUT=''
  FM_GITHUB_API_STDIN=0
  FM_GITHUB_API_PATH=''
  FM_GITHUB_API_HOST=''
  FM_GITHUB_API_RAW=0
  FM_GITHUB_API_WRITE=0
  while [ "$#" -gt 0 ]; do
    arg=$1
    shift
    if [ "$options" = 0 ] || [[ "$arg" != -* ]]; then
      [ -z "$FM_GITHUB_API_PATH" ] || return 1
      if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -z "$positional_method" ]; then
        case "$(printf '%s' "$arg" | fm_github_guard_upper)" in
          GET|HEAD|POST|PUT|PATCH|DELETE)
            positional_method=$(printf '%s' "$arg" | fm_github_guard_upper)
            FM_GITHUB_API_ARGS+=(--method "$positional_method")
            continue
            ;;
        esac
      fi
      FM_GITHUB_API_PATH=$arg
      FM_GITHUB_API_ARGS+=("$arg")
      continue
    fi

    FM_GITHUB_API_ARGS+=("$arg")
    flag=${arg%%=*}
    case "$flag" in
      --) options=0; continue ;;
      -h|--help) continue ;;
      --paginate|--slurp|--silent|--verbose|--include|--allow-escape-sequences|-i) continue ;;
      --hostname|--method|--field|--raw-field|--input|--header|--preview|--jq|--template|--cache|-X|-f|-F|-H|-p|-q|-t) ;;
      -[XfFHpqt]?*) flag=${arg:0:2} ;;
      *) return 1 ;;
    esac
    case "$arg" in
      "$flag")
        [ "$#" -gt 0 ] || return 1
        value=$1
        FM_GITHUB_API_ARGS+=("$value")
        shift
        ;;
      "$flag="*) value=${arg#*=} ;;
      *) value=${arg:2} ;;
    esac
    case "$flag" in
      --hostname)
        [ -n "$value" ] || return 1
        FM_GITHUB_API_HOST=$value
        ;;
      --method|-X) method=$value; FM_GITHUB_API_RAW=1 ;;
      --field|--raw-field|-f|-F)
        fields=1
        [ "$flag" = --field ] || FM_GITHUB_API_RAW=1
        if [[ "$value" = body=* ]]; then
          value=${value#body=}
          if { [ "$flag" = --field ] || [ "$flag" = -F ]; } && [[ "$value" = @* ]]; then
            if [ "$value" = @- ]; then
              FM_GITHUB_API_STDIN=1
            else
              FM_GITHUB_API_BODY_FILES+=("${value#@}")
            fi
          else
            FM_GITHUB_API_BODIES+=("$value")
          fi
        fi
        ;;
      --input) fields=1; FM_GITHUB_API_RAW=1; FM_GITHUB_API_INPUT=$value ;;
    esac
    if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$arg" = "$flag" ]; then
      # gh-axi scans separate argv for context selectors before parsing flags.
      case "$value" in -R|-R=*|--repo|--repo=*|--hostname|--hostname=*) return 1 ;; esac
    fi
  done

  [ -z "$method" ] || [ -z "$positional_method" ] || return 1
  method=${method:-$positional_method}
  if [ -z "$method" ] && [ "$fields" = 1 ]; then
    # gh-axi explicitly sends GET for ordinary calls with no method given.
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ] || [ "$FM_GITHUB_API_RAW" = 1 ]; then
      method=POST
    fi
  fi
  case "$(printf '%s' "$method" | fm_github_guard_upper)" in
    ''|GET|HEAD|OPTIONS) ;;
    *) FM_GITHUB_API_WRITE=1 ;;
  esac
}

fm_github_guard_api_target() {  # after parsing and pinning GH_HOST
  local path routing_path owner repo base
  path=${FM_GITHUB_API_PATH#/}
  path=${path%%\?*}
  path=${path%/}
  # Reject traversal after decoding path separators and dots for this check.
  # Keep the caller's endpoint verbatim for gh, including encoded ref names.
  routing_path=${path//%25/%}
  routing_path=${routing_path//%2[Ee]/.}
  routing_path=${routing_path//%2[Ff]//}
  routing_path=${routing_path//%5[Cc]//}
  routing_path=${routing_path//\\//}
  case "/$routing_path/" in
    *'/../'*|*'/./'*) return 1 ;;
  esac
  owner=${path#repos/}; owner=${owner%%/*}
  repo=${path#repos/"$owner"/}; repo=${repo%%/*}
  if [ "$owner" = '{owner}' ] || [ "$repo" = '{repo}' ]; then
    base=${GH_REPO:-}
    case "$base" in */*/*) base=${base#*/} ;; esac
    [[ "$base" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || return 1
    [ "$owner" != '{owner}' ] || owner=${base%%/*}
    [ "$repo" != '{repo}' ] || repo=${base#*/}
  fi
  [ -n "$owner" ] && [ -n "$repo" ] || return 1
  printf '%s/%s/%s\n' "$GH_HOST" "$owner" "$repo"
}

fm_github_guard_check_pr_body() {  # <repo> <argv...>
  local repo=$1
  shift
  case "${2:-}" in
    create|edit|merge) ;;
    *) return 0 ;;
  esac

  local want='' arg
  local body_text='' body_text_set=0 body_file=''
  for arg in "$@"; do
    if [ "$want" = body ]; then
      body_text=$arg
      body_text_set=1
      want=''
      continue
    elif [ "$want" = body_file ]; then
      body_file=$arg
      want=''
      continue
    fi
    case "$arg" in
      -b|--body) want=body ;;
      --body=*) body_text=${arg#--body=}; body_text_set=1 ;;
      -b?*) body_text=${arg#-b}; body_text_set=1 ;;
      -F|--body-file) want=body_file ;;
      --body-file=*) body_file=${arg#--body-file=} ;;
      -F?*) body_file=${arg#-F} ;;
    esac
  done

  if [ "$body_text_set" -eq 1 ]; then
    printf '%s' "$body_text" | "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" - || return $?
  fi

  if [ -n "$body_file" ]; then
    if [ "$body_file" = "-" ]; then
      local stdin_tmp rc
      stdin_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-delivery-stdin.XXXXXX") || {
        printf 'REFUSED: %s cannot buffer pull-request standard input for body inspection.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      }
      cat > "$stdin_tmp"
      "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$stdin_tmp"
      rc=$?
      if [ "$rc" -ne 0 ]; then
        rm -f "$stdin_tmp"
        return "$rc"
      fi
      FM_SAVED_STDIN_FILE=$stdin_tmp
      export FM_SAVED_STDIN_FILE
    else
      "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$body_file" || return $?
    fi
  fi
  return 0
}

fm_github_guard_check_api_body() {  # <repo>; after parsing
  local repo=$1 body file stdin_tmp rc
  for body in ${FM_GITHUB_API_BODIES[@]+"${FM_GITHUB_API_BODIES[@]}"}; do
    printf '%s' "$body" | "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" - || return $?
  done
  for file in ${FM_GITHUB_API_BODY_FILES[@]+"${FM_GITHUB_API_BODY_FILES[@]}"} "$FM_GITHUB_API_INPUT"; do
    case "$file" in
      '') ;;
      -) FM_GITHUB_API_STDIN=1 ;;
      *) "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$file" || return $? ;;
    esac
  done
  if [ "$FM_GITHUB_API_STDIN" = 1 ]; then
    stdin_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-delivery-api-stdin.XXXXXX") || {
      printf 'REFUSED: %s cannot buffer API standard input for body inspection.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    }
    if cat > "$stdin_tmp" && "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$stdin_tmp"; then
      FM_SAVED_STDIN_FILE=$stdin_tmp
      export FM_SAVED_STDIN_FILE
    else
      rc=$?
      rm -f "$stdin_tmp"
      return "$rc"
    fi
  fi
  return 0
}

fm_github_guard_check() {  # <argv...>
  local repo target
  FM_GITHUB_DELEGATE_ARGS=("$@")
  FM_GITHUB_DELEGATE_GH=0
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || {
    printf 'REFUSED: %s GitHub write ran outside an armed Git repository.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  }
  if fm_github_guard_pr_mutation "$@"; then
    if ! fm_github_guard_pr_options "$@" || ! fm_github_guard_pin_host "$FM_GITHUB_PR_HOST"; then
      printf 'REFUSED: %s could not resolve the pull-request host before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    target=$(fm_github_guard_effective_target "$FM_GITHUB_PR_REPO") || {
      printf 'REFUSED: %s could not resolve the pull-request repository before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    }
    if [ -n "$FM_GITHUB_PR_URL" ] &&
      [ "$(fm_repository_url_identity "$FM_GITHUB_PR_URL")" != "$(fm_repository_url_identity "$target")" ]; then
      printf 'REFUSED: %s pull-request URL does not match the checked repository.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr "$repo" "$target" || return $?
    fm_github_guard_check_pr_body "$repo" "$@" || return $?
    return 0
  fi
  if [ "${1:-}" = api ]; then
    shift
    if ! fm_github_guard_parse_api "$@"; then
      printf 'REFUSED: %s could not resolve the GitHub API request.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    if [ "${FM_GITHUB_API_PATH#/}" = graphql ]; then
      printf 'REFUSED: %s GraphQL is unavailable in a guarded worker because its mutation repository cannot be proven before writing.\n' \
        "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    if [ "$FM_GITHUB_API_WRITE" = 1 ] && [[ "${FM_GITHUB_API_PATH#/}" = repos/*/* ]]; then
      if ! fm_github_guard_pin_host "$FM_GITHUB_API_HOST" || ! target=$(fm_github_guard_api_target); then
        printf 'REFUSED: %s could not resolve the GitHub API repository before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr "$repo" "$target" || return $?
      fm_github_guard_check_api_body "$repo" || return $?
      if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && { [ "$FM_GITHUB_API_RAW" = 1 ] || [ -n "${GH_REPO:-}" ]; }; then
        # gh-axi would append --repo, which gh api rejects. Keep GH_REPO for
        # gh's placeholders and pass native API options and stdin through.
        # shellcheck disable=SC2034 # Arguments consumed by the gh-axi shim.
        FM_GITHUB_DELEGATE_ARGS=("${FM_GITHUB_API_ARGS[@]}")
        # shellcheck disable=SC2034 # Delegate selector consumed by the gh-axi shim.
        FM_GITHUB_DELEGATE_GH=1
      fi
    fi
  fi
  return 0
}
