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
    if [ "$options" = 1 ] && [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
      case "$action:${arg%%=*}" in
        close:-c|close:--comment|reopen:-c|reopen:--comment|create:-a|create:-r|create:-m|edit:-m)
          if [[ "$arg" != *=* ]]; then
            [ "$#" -gt 0 ] || return 1
            shift
          fi
          continue
          ;;
      esac
      case "$arg" in
        --) options=0; continue ;;
        -A|-b|-B|-F|-H|-l|-p|-t|--author-email|--body|--body-file|--base|--head|--assignee|--add-assignee|--remove-assignee|--label|--add-label|--remove-label|--milestone|--project|--add-project|--remove-project|--reviewer|--add-reviewer|--remove-reviewer|--title|--subject|--match-head-commit|--template|--attach|--asset|--repo-dir)
          [ "$#" -gt 0 ] || return 1
          shift
          continue
          ;;
        --*=*|-R*|--repo|--hostname) ;;
        -[AbBFHlpt]?*) continue ;;
        -a?*|-r?*|-m?*|-c?*)
          case "$action:${arg:0:2}" in
            create:-a|create:-r|create:-m|edit:-m|close:-c|reopen:-c) continue ;;
          esac
          [[ "${arg:2}" = =* ]] || return 1
          ;;
        --*|-?=*) ;;
        -??*) return 1 ;;
      esac
    fi
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && [ "$action" != create ] &&
      { [ "$options" = 0 ] || [[ "$arg" != -* ]]; }; then
      case "$arg" in
        *://*)
          [[ "$arg" =~ ^https?://([a-zA-Z0-9.-]+/[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)/pull/[0-9]+([/?#]|$) ]] || return 1
          [ -z "$FM_GITHUB_PR_URL" ] || return 1
          FM_GITHUB_PR_URL=${BASH_REMATCH[1]}
          ;;
      esac
    fi
    [ "$options" = 1 ] || continue
    case "$arg" in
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
  if [ -n "$FM_GITHUB_PR_URL" ]; then
    identity=$(fm_repository_url_identity "$FM_GITHUB_PR_URL") || return 1
    FM_GITHUB_PR_HOST=${identity%%/*}
  fi
}

fm_github_guard_real_gh() {
  [ -n "${FM_REAL_GH:-}" ] && [ -x "$FM_REAL_GH" ] &&
    [ ! "$FM_REAL_GH" -ef "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-shims/gh" ]
}

fm_github_guard_browse_target() {
  fm_github_guard_real_gh || return 1
  local url
  url=$(GH_BROWSER=echo GH_FORCE_TTY= "$FM_REAL_GH" browse </dev/null 2>/dev/null) || return 1
  [[ "$url" = https://* || "$url" = http://* ]] || return 1
  fm_repository_url_identity "$url"
}

fm_github_guard_pin_host() {  # [<explicit-host>]
  local host=${1:-${GH_HOST:-}} identity
  if [ -z "$host" ]; then
    identity=$(GH_REPO=firstmate/host-probe fm_github_guard_browse_target) || return 1
    [ "${identity#*/}" = firstmate/host-probe ] || return 1
    host=${identity%%/*}
  fi
  case "$host" in
    ''|*[!a-z0-9.-]*) return 1 ;;
  esac
  export GH_HOST=$host
}

fm_github_guard_implicit_pr_target() {  # <require-configured-default>
  local identity configured
  identity=$(fm_github_guard_browse_target) || return 1
  if [ "$1" = 1 ]; then
    configured=$("$FM_REAL_GH" repo set-default --view </dev/null 2>/dev/null) || return 1
    [ "$(printf '%s' "$configured" | fm_github_guard_upper)" = "$(printf '%s' "${identity#*/}" | fm_github_guard_upper)" ] || return 1
  fi
  printf '%s\n' "$identity"
}

fm_github_guard_pr_mutation() {  # <argv...>
  [ "${1:-}" = pr ] || return 1
  shift
  local parent_options=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -R|--repo|--hostname)
        [ "$#" -gt 1 ] || return 2
        parent_options+=("$1" "$2")
        shift 2
        ;;
      -R?*|--repo=*|--hostname=*|-h|--help|--help=*)
        parent_options+=("$1")
        shift
        ;;
      -*) return 2 ;;
      *) break ;;
    esac
  done
  case "${1:-}" in
    create|edit|close|merge|review|ready|reopen|comment|update-branch|revert)
      FM_GITHUB_PR_ARGS=(pr "$1" ${parent_options[@]+"${parent_options[@]}"} "${@:2}")
      return 0 ;;
  esac
  return 1
}

fm_github_guard_check_write_target() {  # <repo> <target>; after pinning GH_HOST
  local config setting
  if ! fm_github_guard_real_gh ||
    ! config=$("$FM_REAL_GH" config list --host "$GH_HOST" </dev/null 2>/dev/null); then
    printf 'REFUSED: %s could not verify the API host for %s.\n' "$FM_GITHUB_GUARD_TOOL" "$GH_HOST" >&2
    return 1
  fi
  while IFS= read -r setting; do
    case "$setting" in
      api_host=?*)
        printf 'REFUSED: %s cannot write using an alternate GitHub API host.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1 ;;
    esac
  done <<< "$config"
  "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr "$1" "$2"
}

fm_github_guard_parse_api() {  # <arguments after api>
  local arg flag value suffix short method='' positional_method='' options=1
  local method_set=0 native_fields=0
  FM_GITHUB_API_ARGS=(api)
  FM_GITHUB_API_BODIES=()
  FM_GITHUB_API_BODY_FILES=()
  FM_GITHUB_API_INPUT=''
  FM_GITHUB_API_STDIN=0
  FM_GITHUB_API_PATH=''
  FM_GITHUB_API_HOST=''
  FM_GITHUB_API_NATIVE=0
  FM_GITHUB_API_WRITE=0
  FM_GITHUB_API_CREDENTIAL_HEADER=0
  while [ "$#" -gt 0 ]; do
    arg=$1
    shift
    if [ "$options" = 0 ] || [[ "$arg" != -* ]] || [ "$arg" = - ]; then
      [ -z "$FM_GITHUB_API_PATH" ] || return 1
      if [ "$options" = 1 ] && [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -z "$positional_method" ]; then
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
    case "$arg" in
      --) options=0; continue ;;
      --*)
        flag=${arg%%=*}
        suffix=${arg#"$flag"}
        case "$flag" in
          --help|--paginate|--slurp|--silent|--verbose|--include|--allow-escape-sequences) continue ;;
          --hostname|--method|--field|--raw-field|--input|--header|--preview|--jq|--template|--cache) ;;
          *) return 1 ;;
        esac
        ;;
      *)
        short=${arg#-}
        while [[ "$short" = [ih]* && "${short:1}" != =* ]]; do
          short=${short:1}
        done
        case "$short" in
          ''|[ih]=*) continue ;;
          [XfFHpqt]*) flag=-${short:0:1}; suffix=${short:1} ;;
          *) return 1 ;;
        esac
        ;;
    esac
    case "$suffix" in
      '')
        [ "$#" -gt 0 ] || return 1
        value=$1
        FM_GITHUB_API_ARGS+=("$value")
        shift
        if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
          case "$value" in -R|-R=*|--repo|--repo=*|--hostname|--hostname=*) return 1 ;; esac
        fi
        ;;
      *) value=${suffix#=} ;;
    esac
    case "$flag" in
      --hostname)
        [ -n "$value" ] || return 1
        FM_GITHUB_API_HOST=$value
        ;;
      --method|-X)
        method=$value
        method_set=1
        FM_GITHUB_API_NATIVE=1
        ;;
      --header|-H)
        case "$(printf '%s' "${value%%:*}" | fm_github_guard_upper)" in
          AUTHORIZATION|PROXY-AUTHORIZATION|COOKIE) FM_GITHUB_API_CREDENTIAL_HEADER=1 ;;
        esac
        ;;
      --field|--raw-field|-f|-F)
        native_fields=1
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
      --input) FM_GITHUB_API_NATIVE=1; FM_GITHUB_API_INPUT=$value ;;
    esac
  done

  [ "$method_set" = 0 ] || [ -z "$positional_method" ] || return 1
  if [ "$method_set" = 0 ]; then
    method=$positional_method
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && { [ -n "$FM_GITHUB_API_INPUT" ] || [ "$native_fields" = 1 ]; }; then
      method=POST
    fi
  fi
  case "$(printf '%s' "$method" | fm_github_guard_upper)" in
    ''|GET|HEAD|OPTIONS) ;;
    *) FM_GITHUB_API_WRITE=1 ;;
  esac
}

fm_github_guard_api_target() {  # <route>; after parsing and pinning GH_HOST
  local path=$1 routing_path owner repo base
  [[ "$FM_GITHUB_API_PATH" != *://* ]] || return 1
  [[ "$path" = repos/*/* ]] || return 1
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
  path=${path#repos/}
  owner=${path%%/*}
  path=${path#*/}
  repo=${path%%/*}
  if [ "$owner" = '{owner}' ] || [ "$repo" = '{repo}' ]; then
    base=${GH_REPO:-}
    case "$base" in */*/*) base=${base#*/} ;; esac
    [[ "$base" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || return 1
    [ "$owner" != '{owner}' ] || owner=${base%%/*}
    [ "$repo" != '{repo}' ] || repo=${base#*/}
  fi
  [[ "$owner/$repo" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || return 1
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
  local repo target path require_default=0
  FM_GITHUB_DELEGATE_ARGS=("$@")
  FM_GITHUB_DELEGATE_GH=0
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || {
    printf 'REFUSED: %s GitHub write ran outside an armed Git repository.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  }
  if fm_github_guard_pr_mutation "$@"; then
    if ! fm_github_guard_pr_options "${FM_GITHUB_PR_ARGS[@]}"; then
      printf 'REFUSED: %s could not resolve the pull-request selectors before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    target=${FM_GITHUB_PR_URL:-$FM_GITHUB_PR_REPO}
    if [ -z "$target" ]; then
      if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && [ "${GH_PROMPT_DISABLED:-}" != 1 ] &&
        [ -t 0 ] && { [ -t 1 ] || [ -n "${GH_FORCE_TTY:-}" ]; }; then
        require_default=1
      fi
      target=$(fm_github_guard_implicit_pr_target "$require_default") &&
        fm_github_guard_pin_host "${target%%/*}" &&
        [ "$(fm_github_guard_implicit_pr_target "$require_default")" = "$target" ] || {
          printf 'REFUSED: %s could not preserve the implicit pull-request repository before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
          return 1
        }
    else
      fm_github_guard_pin_host "$FM_GITHUB_PR_HOST" || {
        printf 'REFUSED: %s could not resolve the pull-request host before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      }
      case "$target" in
        */*/*) ;;
        *) target=$GH_HOST/$target ;;
      esac
    fi
    fm_github_guard_check_write_target "$repo" "$target" || return $?
    fm_github_guard_check_pr_body "$repo" "${FM_GITHUB_PR_ARGS[@]}" || return $?
    return 0
  elif [ "$?" = 2 ]; then
    printf 'REFUSED: %s could not resolve the pull-request command before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  fi
  if [ "${1:-}" = api ]; then
    shift
    if ! fm_github_guard_parse_api "$@"; then
      printf 'REFUSED: %s could not resolve the GitHub API request.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    path=${FM_GITHUB_API_PATH%%[?#]*}
    if [[ "$path" = *://* ]]; then
      path=${path#*://}
      path=${path#"${path%%/*}"}
    fi
    path=${path#/}
    case "$(printf '%s' "${path%/}" | fm_github_guard_upper)" in
      GRAPHQL|API/GRAPHQL|API/V3/GRAPHQL|API/V4/GRAPHQL)
        printf 'REFUSED: %s GraphQL is unavailable in a guarded worker because its mutation repository cannot be proven before writing.\n' \
          "$FM_GITHUB_GUARD_TOOL" >&2
        return 1 ;;
    esac
    if [ "$FM_GITHUB_API_WRITE" = 1 ]; then
      if [ "$FM_GITHUB_API_CREDENTIAL_HEADER" = 1 ]; then
        printf 'REFUSED: %s cannot use custom credentials for a guarded GitHub API write.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      if ! fm_github_guard_pin_host "$FM_GITHUB_API_HOST" || ! target=$(fm_github_guard_api_target "$path"); then
        printf 'REFUSED: %s could not resolve the GitHub API repository before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      fm_github_guard_check_write_target "$repo" "$target" || return $?
      fm_github_guard_check_api_body "$repo" || return $?
      if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && { [ "$FM_GITHUB_API_NATIVE" = 1 ] || [ -n "${GH_REPO:-}" ]; }; then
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
