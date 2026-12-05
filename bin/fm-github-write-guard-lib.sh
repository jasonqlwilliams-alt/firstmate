#!/usr/bin/env bash
# Shared target resolution for the gh and gh-axi delivery command shims.
# Source after setting FM_GITHUB_GUARD_TOOL to gh or gh-axi.

# shellcheck source=bin/fm-repository-policy-lib.sh
. "$FM_DELIVERY_GUARD_ROOT/bin/fm-repository-policy-lib.sh"

fm_github_guard_upper() { LC_ALL=C tr '[:lower:]' '[:upper:]'; }

fm_github_guard_native_bool() {
  local value=${2:-=true}
  case "${value#=}" in
    1|t|T|true|TRUE|True) printf -v "$1" '%s' 1 ;;
    0|f|F|false|FALSE|False) printf -v "$1" '%s' 0 ;;
    *) return 1 ;;
  esac
}

fm_github_guard_pr_options() {  # <argv...>; resolve the caller's selectors
  local arg flag short suffix value url_kind=pull options=1 action=$2 help_ambiguous=0
  local web=0 editor=0 fill=0 fill_first=0 fill_verbose=0 recover='' template='' mode
  shift 2
  FM_GITHUB_PR_REPO=''
  FM_GITHUB_PR_HOST=''
  FM_GITHUB_PR_URL=''
  FM_GITHUB_PR_ARGUMENT=''
  FM_GITHUB_PR_UPDATE_OPTIONS=()
  FM_GITHUB_PR_BODY=''
  FM_GITHUB_PR_BODY_SET=0
  FM_GITHUB_PR_BODY_FILE=''
  FM_GITHUB_PR_HEAD=''
  FM_GITHUB_PR_ATTACH=0
  FM_GITHUB_PR_CREATE_BODY_FIXED=0
  FM_GITHUB_HELP=0
  case "$action" in lock|unlock) url_kind='(pull|issues)' ;; esac
  while [ "$#" -gt 0 ]; do
    arg=$1
    shift
    if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$arg" = --help ] && [ "$help_ambiguous" = 0 ]; then
      FM_GITHUB_HELP=1
      continue
    fi
    if [ "$action" = update-branch ] && [ "$options" = 1 ]; then
      case "$arg" in
        --rebase|--rebase=*)
          FM_GITHUB_PR_UPDATE_OPTIONS+=("$arg")
          continue ;;
        -h|--help|--help=*)
          if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then continue; fi ;;
        -h?*) [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1 ;;
        --repo|--repo=*|-R*|--hostname|--hostname=*|--) ;;
        -*) return 1 ;;
      esac
    fi
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
      if [ "$options" = 0 ] || [[ "$arg" != -* ]]; then
        if [ "$action" = update-branch ]; then
          [ -z "$FM_GITHUB_PR_ARGUMENT" ] && [ -n "$arg" ] || return 1
          FM_GITHUB_PR_ARGUMENT=$arg
        fi
        if [ "$action" != create ] && [[ "$arg" = *://* ]]; then
          [[ "$arg" =~ ^https?://([a-zA-Z0-9.-]+/[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)/$url_kind/[0-9]+([/?#]|$) ]] || return 1
          [ -z "$FM_GITHUB_PR_URL" ] || return 1
          FM_GITHUB_PR_URL=${BASH_REMATCH[1]}
        fi
        continue
      fi
      if [ "$arg" = -- ]; then
        options=0
        continue
      fi
    fi
    case "$arg" in
      --*)
        flag=${arg%%=*}
        suffix=${arg#"$flag"}
        case "$action:$flag" in
          *:--help)
            if [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
              fm_github_guard_native_bool FM_GITHUB_HELP "$suffix" || return 1
            fi
            continue ;;
          *:--repo|*:--hostname|*:--body|*:--body-file|create:--head|merge:--subject) ;;
          *)
            if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
              case "$action:$flag" in
                create:--draft|merge:--merge|merge:--squash|merge:--rebase|merge:--auto|merge:--admin|merge:--delete-branch|review:--approve|review:--request-changes|review:--comment|ready:--undo)
                  continue ;;
              esac
              if [ "$arg" = -- ] || { [ -z "$suffix" ] && [ "${1:-}" = --help ]; }; then
                help_ambiguous=1
              fi
              continue
            fi
            case "$action:$flag" in
              close:--comment|reopen:--comment|lock:--reason|create:--attach|edit:--attach|comment:--attach|review:--attach) ;;
              *:--author-email|*:--base|*:--assignee|*:--add-assignee|*:--remove-assignee|*:--label|*:--add-label|*:--remove-label|*:--milestone|*:--project|*:--add-project|*:--remove-project|*:--reviewer|*:--add-reviewer|*:--remove-reviewer|*:--title|*:--match-head-commit|*:--template) ;;
              create:--recover) ;;
              create:--web|create:--editor|create:--fill|create:--fill-first|create:--fill-verbose)
                mode=${flag#--}
                fm_github_guard_native_bool "${mode//-/_}" "$suffix" || return 1
                continue ;;
              create:--draft|create:--dry-run|create:--no-maintainer-edit|edit:--remove-milestone) continue ;;
              merge:--admin|merge:--auto|merge:--delete-branch|merge:--disable-auto|merge:--merge|merge:--rebase|merge:--squash) continue ;;
              comment:--editor|comment:--web|comment:--edit-last|comment:--delete-last|comment:--yes|comment:--create-if-none) continue ;;
              review:--approve|review:--comment|review:--request-changes|close:--delete-branch|ready:--undo|revert:--draft) continue ;;
              *) [ -n "$suffix" ] || help_ambiguous=1; continue ;;
            esac
            ;;
        esac
        ;;
      -*)
        short=${arg#-}
        if [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
          while [ -n "$short" ]; do
            case "$short" in
              h*)
                [ "$help_ambiguous" = 0 ] || return 1
                FM_GITHUB_HELP=1
                return 0 ;;
              *)
                case "$action:${short:0:1}" in
                  create:w|create:e|create:f)
                    case "${short:0:1}" in w) mode=web ;; e) mode=editor ;; f) mode=fill ;; esac
                    short=${short:1}
                    if [[ "$short" = =* ]]; then
                      fm_github_guard_native_bool "$mode" "$short" || return 1
                      short=''
                    else
                      fm_github_guard_native_bool "$mode" ''
                    fi ;;
                  *:[dewsf]|merge:[mr]|review:[acr])
                    short=${short:1}
                    [[ "$short" != =* ]] || short='' ;;
                  *) break ;;
                esac
                ;;
            esac
          done
          case "$action:${short:0:1}" in
            *:[AbBFHlptTR]|create:[arm]|edit:m|close:c|reopen:c|lock:r) ;;
            *:) continue ;;
            *)
              [ "${#short}" = 1 ] || return 1
              help_ambiguous=1
              continue ;;
          esac
        else
          case "$short" in
            R|R=*) ;;
            [bF]*) return 1 ;;
            *)
              if [[ "$short" != *=* ]] && [ "${1:-}" = --help ]; then
                help_ambiguous=1
              fi
              continue ;;
          esac
        fi
        flag=-${short:0:1}
        suffix=${short:1}
        ;;
      *)
        if [ "$action" = update-branch ]; then
          [ -z "$FM_GITHUB_PR_ARGUMENT" ] && [[ "$arg" =~ ^[0-9]+$ ]] || return 1
          FM_GITHUB_PR_ARGUMENT=$arg
        fi
        continue ;;
    esac
    case "$suffix" in
      '')
        [ "$#" -gt 0 ] || return 1
        value=$1
        shift
        if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
          case "$value" in -R|-R=*|--repo|--repo=*|--hostname|--hostname=*) return 1 ;; esac
          if [ "$flag" = --body-file ]; then
            case "$action:${value%%=*}" in
              *:--body|*:--body-file|create:--attach|edit:--attach|comment:--attach) return 1 ;;
            esac
          fi
        fi
        ;;
      *) value=${suffix#=} ;;
    esac
    case "$flag" in
      -R|--repo)
        [ -z "$FM_GITHUB_PR_REPO" ] && [ -n "$value" ] || return 1
        FM_GITHUB_PR_REPO=$value
        if [ "$action" = update-branch ] && [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
          FM_GITHUB_PR_UPDATE_OPTIONS+=("$flag" "$value")
        fi
        ;;
      --hostname)
        [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -n "$value" ] || return 1
        FM_GITHUB_PR_HOST=$value
        ;;
      -b|--body) FM_GITHUB_PR_BODY=$value; FM_GITHUB_PR_BODY_SET=1 ;;
      -F|--body-file)
        FM_GITHUB_PR_BODY_FILE=$value
        FM_GITHUB_PR_BODY_FILE_ARG=$(( ${#FM_GITHUB_DELEGATE_ARGS[@]} - $# - 1 ))
        FM_GITHUB_PR_BODY_FILE_PREFIX=''
        [ -z "$suffix" ] || FM_GITHUB_PR_BODY_FILE_PREFIX=${arg%"$value"}
        ;;
      -H|--head) [ "$action" != create ] || FM_GITHUB_PR_HEAD=$value ;;
      -T|--template) template=$value ;;
      --recover) recover=$value ;;
      --attach)
        case "$FM_GITHUB_GUARD_TOOL:$action" in gh:create|gh:edit) FM_GITHUB_PR_ATTACH=1 ;; esac
        ;;
    esac
  done
  if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && [ "$help_ambiguous" = 1 ]; then
    FM_GITHUB_HELP=0
  fi
  if [ "$FM_GITHUB_HELP" = 1 ]; then
    return 0
  fi
  if [ "$FM_GITHUB_GUARD_TOOL:$action" = gh:create ] && {
    [ "$web" = 1 ] || { [ -z "$template" ] &&
      { [ "$FM_GITHUB_PR_BODY_SET" = 1 ] || [ -n "$FM_GITHUB_PR_BODY_FILE$recover" ] ||
        [ "$editor$fill$fill_first$fill_verbose" != 0000 ]; }; };
  }; then
    FM_GITHUB_PR_CREATE_BODY_FIXED=1
  fi
  if [ "$action" = update-branch ] && [ -z "$FM_GITHUB_PR_ARGUMENT" ] &&
    { [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] || [ -n "$FM_GITHUB_PR_REPO" ]; }; then
    return 1
  fi
  FM_GITHUB_PR_REPO=${FM_GITHUB_PR_REPO:-${GH_REPO:-}}
  if [[ "$FM_GITHUB_PR_REPO" = */*/* ]]; then
    [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1
    fm_repository_url_identity "$FM_GITHUB_PR_REPO" >/dev/null || return 1
  fi
}

fm_github_guard_real_gh() {
  [ -n "${FM_REAL_GH:-}" ] && [ -x "$FM_REAL_GH" ] &&
    [ ! "$FM_REAL_GH" -ef "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-shims/gh" ]
}

fm_github_guard_check_profile() {
  if [ -n "${GH_BIN:-}" ]; then
    printf 'REFUSED: %s cannot verify the GitHub CLI profile for a guarded write with GH_BIN set.\n' \
      "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  fi
}

fm_github_guard_browse_target() {
  fm_github_guard_real_gh || return 1
  local url
  url=$(GH_BROWSER=echo GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 "$FM_REAL_GH" browse </dev/null 2>/dev/null) || return 1
  [[ "$url" = https://* || "$url" = http://* ]] || return 1
  fm_repository_url_identity "$url" >/dev/null || return 1
  url=${url#*://}
  printf '%s\n' "${url%/}"
}

fm_github_guard_rest_host() {
  local host=${FM_GITHUB_API_HOST:-${GH_HOST:-}} config_dir file
  local files=()
  if [ -n "$host" ]; then
    printf '%s\n' "$host"
    return
  fi
  if [ -n "${GH_CONFIG_DIR:-}" ]; then
    config_dir=$GH_CONFIG_DIR
  elif [ -n "${XDG_CONFIG_HOME:-}" ]; then
    config_dir=$XDG_CONFIG_HOME/gh
  else
    [ -n "${HOME:-}" ] || return 1
    config_dir=$HOME/.config/gh
  fi
  case "$config_dir" in /*) ;; *) config_dir=./$config_dir ;; esac
  for file in "$config_dir/config.yml" "$config_dir/hosts.yml"; do
    if [ -e "$file" ] || [ -L "$file" ]; then
      [ -f "$file" ] && [ -r "$file" ] || return 1
      files+=("$file")
    fi
  done
  LC_ALL=C awk '
    FNR == 1 { have_key = 0 }
    { sub(/\r$/, "") }
    /^[[:blank:]]*($|#)/ { next }
    /^ / && have_key { next }
    {
      if (!match($0, /^([a-zA-Z0-9_.-]+|"[a-zA-Z0-9_.-]+"|\047[a-zA-Z0-9_.-]+\047) *:([[:blank:]]|$)/))
        exit 1
      key = substr($0, 1, RLENGTH)
      gsub(/["\047]/, "", key)
      sub(/ *:.*/, "", key)
      have_key = 1
      if (FILENAME ~ /\/config\.yml$/) {
        if (key == "hosts") exit 1
      } else {
        if (key !~ /^[a-z0-9.-]+$/ || seen[key]++) exit 1
        host = key
        count++
      }
    }
    END { print (count == 1 ? host : "github.com") }
  ' ${files[@]+"${files[@]}"} </dev/null
}

fm_github_guard_pin_host() {  # <effective-host>
  local host=$1
  case "$host" in
    ''|*[!a-z0-9.-]*) return 1 ;;
  esac
  export GH_HOST=$host
}

fm_github_guard_pr_target() {  # <selector> <require-configured-default>
  local identity configured
  identity=$(GH_REPO="$1" fm_github_guard_browse_target) || return 1
  if [ -z "$1" ] && [ "$2" = 1 ]; then
    configured=$(GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 "$FM_REAL_GH" repo set-default --view </dev/null 2>/dev/null) || return 1
    [ "$(printf '%s' "$configured" | fm_github_guard_upper)" = "$(printf '%s' "${identity#*/}" | fm_github_guard_upper)" ] || return 1
  fi
  printf '%s\n' "$identity"
}

fm_github_guard_pr_create_target() {
  local configured resolutions remote resolution url host pinned_default identity
  fm_github_guard_real_gh || return 1
  configured=$(GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 "$FM_REAL_GH" repo set-default --view </dev/null 2>/dev/null) ||
    return 1
  if [ -z "$configured" ]; then
    [ "$2" = 0 ] || return 1
    fm_github_guard_pr_target '' 0
    return $?
  fi
  [[ "$configured" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || return 1
  resolutions=$(git config --get-regexp '^remote\..*\.gh-resolved$' 2>/dev/null) || return 1
  [[ "$resolutions" =~ ^remote\.([^[:space:]]+)\.gh-resolved[\ ]([^[:space:]]+)$ ]] || return 1
  remote=${BASH_REMATCH[1]}
  resolution=${BASH_REMATCH[2]}
  case "$resolution" in base|"$configured") ;; *) return 1 ;; esac
  url=$(git remote get-url -- "$remote" 2>/dev/null) && url=$(fm_repository_url_identity "$url") || return 1
  host=${url%%/*}
  pinned_default=$(GH_HOST="$host" GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 \
    "$FM_REAL_GH" repo set-default --view </dev/null 2>/dev/null) || return 1
  [ "$configured" = "$pinned_default" ] || return 1
  identity=$(fm_repository_url_identity "$host/$configured") || return 1
  printf 'configured %s\n' "$identity"
}

fm_github_guard_pr_mutation() {  # <argv...>
  [ "${1:-}" = pr ] || return 1
  shift
  local action parent_options=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -R|--repo|--hostname)
        [ "$#" -gt 1 ] || return 2
        parent_options+=("$1" "$2")
        shift 2
        ;;
      -h?*)
        [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 2
        parent_options+=("$1")
        shift
        ;;
      -R?*|--repo=*|--hostname=*|-h|--help|--help=*)
        parent_options+=("$1")
        shift
        ;;
      -*) return 2 ;;
      *) break ;;
    esac
  done
  action=${1:-}
  if [ "$action" = new ] && [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
    action=create
  fi
  case "$action" in
    lock|unlock) [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1 ;;
    create|edit|close|merge|review|ready|reopen|comment|update-branch|revert) ;;
    *) return 1 ;;
  esac
  FM_GITHUB_PR_ARGS=(pr "$action" ${parent_options[@]+"${parent_options[@]}"} "${@:2}")
}

fm_github_guard_native_command_index() {
  FM_GITHUB_NATIVE_COMMAND_INDEX=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --) return 1 ;;
      --help|--version|-h|--*=*|-[!-]?*|''|-) ;;
      --*|-?)
        [ "$#" -gt 1 ] || return 1
        shift
        FM_GITHUB_NATIVE_COMMAND_INDEX=$((FM_GITHUB_NATIVE_COMMAND_INDEX + 1))
        ;;
      *) return 0 ;;
    esac
    shift
    FM_GITHUB_NATIVE_COMMAND_INDEX=$((FM_GITHUB_NATIVE_COMMAND_INDEX + 1))
  done
  return 1
}

fm_github_guard_check_transport() {
  if ! fm_github_guard_real_gh; then
    printf 'REFUSED: %s could not verify the API host for %s.\n' "$FM_GITHUB_GUARD_TOOL" "$GH_HOST" >&2
    return 1
  fi
  fm_repository_check_github_transport "$FM_REAL_GH" "$GH_HOST"
}

fm_github_guard_check_write_target() {  # <repo> <target>; after pinning GH_HOST
  "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr "$1" "$2" || return $?
  fm_github_guard_check_transport
}

fm_github_guard_check_probe_target() {
  "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-destination "$1" "$2" || return $?
  fm_github_guard_check_transport
}

fm_github_guard_can_prompt() {
  [ "${GH_PROMPT_DISABLED:-}" != 1 ] && [ -t 0 ] &&
    { [ -t 1 ] || [ -n "${GH_FORCE_TTY:-}" ]; }
}

fm_github_guard_require_pr_head() {  # <authorized-base> <head-owner/repo>
  local base head
  if [[ "$2" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] &&
    base=$(fm_repository_url_identity "$1") &&
    head=$(fm_repository_url_identity "$GH_HOST/$2") && [ "$head" = "$base" ]; then
    return 0
  fi
  printf 'REFUSED: %s cannot update a pull-request branch without an approved head repository.\n' "$FM_GITHUB_GUARD_TOOL" >&2
  return 1
}

fm_github_guard_bind_pr_update() {  # <repo> <base>
  local base=$2 details url head='' number identity
  local args=(pr view --json url,number,headRepository,headRepositoryOwner)
  fm_github_guard_check_probe_target "$1" "$base" || return $?
  if [ -n "$FM_GITHUB_PR_ARGUMENT" ]; then
    args+=(-- "$FM_GITHUB_PR_ARGUMENT")
  fi
  if details=$(GH_REPO="$FM_GITHUB_PR_REPO" GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 \
    "$FM_REAL_GH" "${args[@]}" </dev/null 2>/dev/null) &&
    url=$(jq -er '.url | strings' <<< "$details") &&
    number=$(jq -er '.number | numbers' <<< "$details") && [[ "$number" =~ ^[1-9][0-9]*$ ]] &&
    [[ "$url" =~ ^https?://[a-zA-Z0-9.-]+/[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+/pull/[0-9]+$ && "$url" = */pull/"$number" ]] &&
    identity=$(fm_repository_url_identity "${url%/pull/*}") &&
    [ "$identity" = "$(fm_repository_url_identity "$base")" ]; then
    head=$(jq -er '
      def component: strings | select(length > 0 and (test("[^A-Za-z0-9._-]") | not));
      (.headRepositoryOwner.login | component) + "/" + (.headRepository.name | component)
    ' <<< "$details") || head=''
  fi
  fm_github_guard_require_pr_head "$base" "$head" || return $?
  if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
    if [ "$FM_GITHUB_PR_ARGUMENT" != "$number" ]; then
      printf 'REFUSED: %s could not bind the update to the verified pull-request number.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
  else
    FM_GITHUB_DELEGATE_ARGS=(pr update-branch "$url"
      ${FM_GITHUB_PR_UPDATE_OPTIONS[@]+"${FM_GITHUB_PR_UPDATE_OPTIONS[@]}"})
  fi
}

fm_github_guard_check_api_update_head() {  # <repo> <route> <base>
  local tail=${2#repos/} base=$3 head='' number
  tail=${tail#*/}
  tail=${tail#*/}
  if [[ "$tail" =~ ^pulls/([0-9]+)/update-branch/?$ ]]; then
    number=${BASH_REMATCH[1]}
    fm_github_guard_check_probe_target "$1" "$base" || return $?
    head=$(GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 \
      "$FM_REAL_GH" api --method GET "repos/${base#*/}/pulls/$number" --jq '.head.repo.full_name // empty' </dev/null 2>/dev/null) || head=''
  elif [[ "$tail" != pulls/*/update-branch && "$tail" != pulls/*/update-branch/* ]]; then
    return 0
  fi
  fm_github_guard_require_pr_head "$base" "$head"
}

fm_github_guard_api_repo_placeholders() {
  [[ "$1" =~ \{(owner|repo)\}|:(owner|repo)([^a-zA-Z0-9_]|$) ]]
}

fm_github_guard_wrapper_api_flag_patch() {
  case "${1%%=*}" in
    -X|--field|--header|--jq|--template|--paginate) printf '0\n' ;;
    --full) printf '31\n' ;;
    --input) printf '33\n' ;;
    --raw-field) printf '36\n' ;;
    --allow-escape-sequences) printf '50\n' ;;
    *) return 1 ;;
  esac
}

fm_github_guard_parse_api() {  # <arguments after api>
  local arg flag value suffix short method='' positional_method='' options=1
  local method_set=0 attached_method_arg='' native_fields=0 prefix index native_index help
  local singleton singletons=' ' option_patch
  FM_GITHUB_API_ARGS=(api)
  FM_GITHUB_API_FIELDS=()
  FM_GITHUB_API_INPUT=''
  FM_GITHUB_API_INPUT_PREFIX=''
  FM_GITHUB_API_STDIN_FIELD=0
  FM_GITHUB_API_PATH=''
  FM_GITHUB_API_HOST=''
  FM_GITHUB_API_WRITE=0
  FM_GITHUB_HELP=0
  FM_GITHUB_API_CREDENTIAL_HEADER=0
  FM_GITHUB_API_REPO_PLACEHOLDERS=0
  FM_GITHUB_API_FIELD_BRANCH=0
  FM_GITHUB_API_CALLER_REPO=0
  FM_GITHUB_API_MIN_WRAPPER_PATCH=0
  FM_GITHUB_API_LEGACY_PIPE=0
  FM_GITHUB_API_INVALID_SINGLETON=0
  FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION=0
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
      FM_GITHUB_API_PATH_ARG=$(( ${#FM_GITHUB_DELEGATE_ARGS[@]} - $# - 1 ))
      FM_GITHUB_API_NATIVE_PATH_ARG=${#FM_GITHUB_API_ARGS[@]}
      if fm_github_guard_api_repo_placeholders "$arg"; then
        FM_GITHUB_API_REPO_PLACEHOLDERS=1
      fi
      FM_GITHUB_API_ARGS+=("$arg")
      continue
    fi

    FM_GITHUB_API_ARGS+=("$arg")
    case "$arg" in
      --)
        [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1
        options=0
        continue ;;
      --*)
        flag=${arg%%=*}
        suffix=${arg#"$flag"}
        case "$flag" in
          --help)
            if [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
              fm_github_guard_native_bool FM_GITHUB_HELP "$suffix" || return 1
            elif [ -z "$suffix" ]; then
              FM_GITHUB_HELP=1
            else
              FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION=1
            fi
            continue ;;
          --paginate|--allow-escape-sequences)
            if [ "$flag" = --allow-escape-sequences ] || [ -n "$suffix" ]; then
              FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION=1
            fi
            continue ;;
          --full)
            [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -z "$suffix" ] || return 1
            FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION=1
            continue ;;
          --slurp|--silent|--verbose|--include)
            [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1
            continue ;;
          --repo) [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] || return 1 ;;
          --preview|--cache) [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1 ;;
          --hostname|--method|--field|--raw-field|--input|--header|--jq|--template) ;;
          *) return 1 ;;
        esac
        ;;
      *)
        short=${arg#-}
        if [ "$FM_GITHUB_GUARD_TOOL" = gh ]; then
          while [[ "$short" = i* && "${short:1}" != =* ]]; do
            short=${short:1}
          done
          if [[ "$short" = h* ]]; then
            FM_GITHUB_HELP=1
            return 0
          fi
        fi
        case "$short" in
          '') continue ;;
          h|h=*)
            FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION=1
            continue ;;
          i|i=*)
            [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1
            continue ;;
          R|R=*)
            [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] || return 1
            flag=-R; suffix=${short:1}
            ;;
          [pqt]*)
            [ "$FM_GITHUB_GUARD_TOOL" = gh ] || return 1
            flag=-${short:0:1}; suffix=${short:1}
            ;;
          [XfFH]*) flag=-${short:0:1}; suffix=${short:1} ;;
          *) return 1 ;;
        esac
        ;;
    esac
    case "$flag" in
      --method|-f|-F|-H) FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION=1 ;;
    esac
    case "$suffix" in
      '')
        prefix=''
        [ "$#" -gt 0 ] || return 1
        value=$1
        FM_GITHUB_API_ARGS+=("$value")
        shift
        if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
          case "$value" in -R|-R=*|--repo|--repo=*|--hostname|--hostname=*) return 1 ;; esac
        fi
        ;;
      *)
        value=${suffix#=}
        prefix=${arg%"$value"}
        ;;
    esac
    singleton=''
    case "$flag" in
      --method|-X) singleton=method ;;
      --input) singleton=input ;;
      --jq) singleton=jq ;;
      --template) singleton=template ;;
    esac
    if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -n "$singleton" ]; then
      if [[ "$singletons" = *" $singleton "* || ! "$value" =~ [^[:space:]] ]]; then
        FM_GITHUB_API_INVALID_SINGLETON=1
      fi
      singletons+="$singleton "
    fi
    index=$(( ${#FM_GITHUB_DELEGATE_ARGS[@]} - $# - 1 ))
    native_index=$(( ${#FM_GITHUB_API_ARGS[@]} - 1 ))
    case "$flag" in
      --repo|-R)
        [ -n "$value" ] || return 1
        FM_GITHUB_API_CALLER_REPO=1
        ;;
      --hostname)
        [ -n "$value" ] || return 1
        FM_GITHUB_API_HOST=$value
        ;;
      --method|-X)
        method=$value
        method_set=$((method_set + 1))
        if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
          FM_GITHUB_API_ARGS[native_index]=$prefix$(printf '%s' "$value" | fm_github_guard_upper)
        fi
        if [[ "$arg" = -X?* && "$arg" != -X=* ]]; then
          attached_method_arg=$index
        fi
        ;;
      --header|-H)
        case "$(printf '%s' "${value%%:*}" | fm_github_guard_upper)" in
          AUTHORIZATION|PROXY-AUTHORIZATION|COOKIE) FM_GITHUB_API_CREDENTIAL_HEADER=1 ;;
        esac
        ;;
      --field|--raw-field|-f|-F)
        native_fields=1
        if [ "$flag" = --raw-field ]; then
          FM_GITHUB_API_MIN_WRAPPER_PATCH=$(fm_github_guard_wrapper_api_flag_patch "$flag")
        fi
        if { [ "$flag" = --field ] || [ "$flag" = -F ]; } &&
          [[ "$value" = *=* && "${value#*=}" != @* ]]; then
          if fm_github_guard_api_repo_placeholders "${value#*=}"; then
            FM_GITHUB_API_REPO_PLACEHOLDERS=1
          fi
          if fm_github_guard_api_branch_placeholder "${value#*=}"; then
            FM_GITHUB_API_FIELD_BRANCH=1
          fi
        fi
        if [[ "$value" = *=* ]]; then
          case "$flag:${value#*=}" in
            --field:@-|-F:@-) FM_GITHUB_API_STDIN_FIELD=1 ;;
          esac
          FM_GITHUB_API_FIELDS+=("$flag" "$value" "$prefix" "$index" "$native_index")
        fi
        ;;
      --input)
        FM_GITHUB_API_INPUT=$value
        if [ "$value" != - ]; then
          option_patch=$(fm_github_guard_wrapper_api_flag_patch "$flag")
          if [ "$FM_GITHUB_API_MIN_WRAPPER_PATCH" -lt "$option_patch" ]; then
            FM_GITHUB_API_MIN_WRAPPER_PATCH=$option_patch
          fi
        fi
        FM_GITHUB_API_INPUT_PREFIX=$prefix
        FM_GITHUB_API_INPUT_ARG=$index
        FM_GITHUB_API_NATIVE_INPUT_ARG=$native_index
        ;;
    esac
  done

  [ "$method_set" = 0 ] || [ -z "$positional_method" ] || return 1
  if [ "$FM_GITHUB_HELP" = 1 ]; then
    return 0
  fi
  if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$method_set" = 1 ] && [ -n "$attached_method_arg" ]; then
    FM_GITHUB_DELEGATE_ARGS[attached_method_arg]=-X=$method
  fi
  method=$(printf '%s' "${method:-$positional_method}" | fm_github_guard_upper)
  if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$FM_GITHUB_API_INPUT" = - ] &&
    [ "$FM_GITHUB_API_CALLER_REPO" = 0 ] && [ -z "${GH_BIN:-}" ] &&
    help=$(unset GH_REPO; GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 "$FM_REAL_GH_AXI" api --help </dev/null 2>/dev/null) &&
    [[ "$help" != *--input* ]]; then
    FM_GITHUB_API_LEGACY_PIPE=1
  fi
  if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && [ "$method_set" = 0 ] &&
    { [ -n "$FM_GITHUB_API_INPUT" ] || [ "$native_fields" = 1 ]; }; then
    method=POST
  fi
  FM_GITHUB_API_METHOD=$method
  case "$method" in
    ''|GET|HEAD|OPTIONS) ;;
    *) [ "$FM_GITHUB_API_CALLER_REPO" = 0 ] || return 1; FM_GITHUB_API_WRITE=1 ;;
  esac
}

fm_github_guard_api_branch_placeholder() {
  [[ "$1" =~ \{branch\}|:branch([^a-zA-Z0-9_]|$) ]]
}

fm_github_guard_api_current_branch() {
  local branch
  if [ -n "${GH_REPO:-}" ] ||
    ! branch=$(git symbolic-ref --quiet HEAD 2>/dev/null) || [[ "$branch" != refs/heads/* ]]; then
    printf 'REFUSED: %s could not resolve the GitHub API branch placeholder.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  fi
  printf '%s\n' "${branch#refs/heads/}"
}

fm_github_guard_api_expand_placeholders() {
  local value=$1 base=${2#*/} branch=$3
  printf '%s' "$value" | LC_ALL=C perl -pe '
    BEGIN { %value = (owner => shift, repo => shift, branch => shift) }
    s/\{(owner|repo|branch)\}|:(owner|repo|branch)\b/$value{$1 \/\/ $2}/ge;
  ' -- "${base%%/*}" "${base#*/}" "$branch"
}

fm_github_guard_api_expand_fields() {
  local repo=$1 branch=$2 flag field value expanded prefix index native_index offset=-5
  set -- ${FM_GITHUB_API_FIELDS[@]+"${FM_GITHUB_API_FIELDS[@]}"}
  while [ "$#" -gt 0 ]; do
    flag=$1 field=$2 prefix=$3 index=$4 native_index=$5
    shift 5
    offset=$((offset + 5))
    value=${field#*=}
    case "$flag" in --field|-F) ;; *) continue ;; esac
    [[ "$value" != @* ]] || continue
    if ! fm_github_guard_api_repo_placeholders "$value" && ! fm_github_guard_api_branch_placeholder "$value"; then
      continue
    fi
    if ! expanded=$(fm_github_guard_api_expand_placeholders "$value" "$repo" "$branch" && printf '.') ||
      fm_github_guard_api_repo_placeholders "${expanded%.}" || fm_github_guard_api_branch_placeholder "${expanded%.}"; then
      printf 'REFUSED: %s could not bind a GitHub API field placeholder.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    expanded=${expanded%.}
    if [[ "$expanded" = @* || "$expanded" = true || "$expanded" = false || "$expanded" = null ||
      "$expanded" =~ ^[+-]?[0-9]+$ ]]; then
      printf 'REFUSED: %s could not preserve the string type of an expanded GitHub API field.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    field=${field%%=*}=$expanded
    FM_GITHUB_API_FIELDS[offset+1]=$field
    FM_GITHUB_DELEGATE_ARGS[index]=$prefix$field
    FM_GITHUB_API_ARGS[native_index]=$prefix$field
  done
}

fm_github_guard_api_routing_path() {  # <expanded-repository-route>
  local path=$1
  [[ "$path" =~ ^repos/[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+(/|$) ]] || return 1
  path=$(printf '%s' "$path" | LC_ALL=C perl -pe 's/%25/%/gi; s/%([a-f0-9]{2})/chr(hex($1))/egi; tr{\\}{/}; $_ = lc $_') || return 1
  case "/$path/" in
    *'/../'*|*'/./'*) return 1 ;;
  esac
  printf '%s\n' "$path"
}

fm_github_guard_api_graphql_path() {
  case "$(printf '%s' "${1%/}" | fm_github_guard_upper)" in
    GRAPHQL)
      printf 'REFUSED: %s GraphQL is unavailable in a guarded worker because its mutation repository cannot be proven before writing.\n' \
        "$FM_GITHUB_GUARD_TOOL" >&2
      return 0 ;;
  esac
  return 1
}

fm_github_guard_capture_file() {
  local source=$1 name=$2
  if [ -z "$FM_GITHUB_INPUT_DIR" ]; then
    FM_GITHUB_INPUT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-delivery-input.XXXXXX") || {
      printf 'REFUSED: %s cannot prepare input for inspection.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    }
    trap fm_github_guard_cleanup_input EXIT
  fi
  if [ "$source" = - ]; then
    FM_SAVED_STDIN_FILE=$FM_GITHUB_INPUT_DIR/$name
    cat > "$FM_SAVED_STDIN_FILE"
  else
    cat -- "$source" > "$FM_GITHUB_INPUT_DIR/$name"
  fi
}

fm_github_guard_cleanup_input() {
  if [ -n "$FM_GITHUB_INPUT_DIR" ]; then
    rm -rf -- "$FM_GITHUB_INPUT_DIR"
  fi
  if [ -n "$FM_GITHUB_PR_CAPTURED_FILE" ]; then
    rm -f -- "$FM_GITHUB_PR_CAPTURED_FILE"
  fi
}

fm_github_guard_delegate() {
  local executable=$1
  if [ -n "$FM_SAVED_STDIN_FILE" ]; then
    exec 0< "$FM_SAVED_STDIN_FILE" || return $?
  fi
  if [ -n "$FM_GITHUB_INPUT_DIR$FM_GITHUB_PR_CAPTURED_FILE" ]; then
    "$executable" ${FM_GITHUB_DELEGATE_ARGS[@]+"${FM_GITHUB_DELEGATE_ARGS[@]}"}
  else
    exec "$executable" ${FM_GITHUB_DELEGATE_ARGS[@]+"${FM_GITHUB_DELEGATE_ARGS[@]}"}
  fi
}

fm_github_guard_attachment_snapshot_allowed() (
  local inside
  CDPATH= cd -P -- "$1" >/dev/null 2>&1 || return 1
  export LC_ALL=C GIT_CEILING_DIRECTORIES= GIT_DISCOVERY_ACROSS_FILESYSTEM=1
  if inside=$(git rev-parse --is-inside-work-tree 2>&1); then
    case "$inside" in
      false) return 0 ;;
      true) git check-ignore -q -- "$PWD/" 2>/dev/null; return $? ;;
    esac
  fi
  [ "$inside" = 'fatal: not a git repository (or any of the parent directories): .git' ]
)

fm_github_guard_check_pr_body() {  # <repo> <action>
  local repo=$1 body_file=$FM_GITHUB_PR_BODY_FILE captured dir scan=1
  case "$FM_GITHUB_GUARD_TOOL:$2" in
    *:create|*:edit|*:merge) ;;
    *:comment|*:review|gh:revert)
      [ -n "$body_file" ] && { [ "$body_file" = - ] || [ ! -f "$body_file" ]; } || return 0
      scan=0 ;;
    *) return 0 ;;
  esac
  if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$body_file" = - ] && [ -t 0 ]; then
    printf 'REFUSED: gh-axi --body-file - requires piped or redirected stdin.\n' >&2
    return 1
  fi

  if [ "$scan" = 1 ] && [ "$FM_GITHUB_PR_BODY_SET" = 1 ]; then
    printf '%s' "$FM_GITHUB_PR_BODY" | "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" - || return $?
  fi

  if [ -n "$body_file" ]; then
    if [ "$FM_GITHUB_PR_ATTACH" = 1 ] && [ "$body_file" != - ] && [ -f "$body_file" ]; then
      dir=$(dirname -- "$body_file") || return $?
      case "$dir" in /*) ;; *) dir=./$dir ;; esac
      if ! fm_github_guard_attachment_snapshot_allowed "$dir"; then
        printf 'REFUSED: native PR attachment body capture requires a source directory outside a Git worktree or already ignored by Git. Pipe the body with --body-file - and make its links relative to the working directory.\n' >&2
        return 1
      fi
      trap fm_github_guard_cleanup_input EXIT
      if ! FM_GITHUB_PR_CAPTURED_FILE=$(mktemp "$dir/.fm-delivery-pr.XXXXXX") ||
        ! cat -- "$body_file" > "$FM_GITHUB_PR_CAPTURED_FILE"; then
        printf 'REFUSED: could not capture the GitHub PR body beside its source for attachment resolution.\n' >&2
        return 1
      fi
      captured=$FM_GITHUB_PR_CAPTURED_FILE
    else
      fm_github_guard_capture_file "$body_file" pr-body || return $?
      captured=$FM_GITHUB_INPUT_DIR/pr-body
    fi
    if [ "$body_file" != - ]; then
      FM_GITHUB_DELEGATE_ARGS[FM_GITHUB_PR_BODY_FILE_ARG]=$FM_GITHUB_PR_BODY_FILE_PREFIX$captured
    fi
    if [ "$scan" = 1 ]; then
      "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$captured" || return $?
    fi
  fi
}

fm_github_guard_capture_api_file() {
  local source=$1 name=$2
  if [ ! -f "$source" ] || [ ! -r "$source" ]; then
    printf 'REFUSED: %s request body source must be a readable regular file or standard input.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  fi
  fm_github_guard_capture_file "$source" "$name"
}

fm_github_guard_capture_api_body() {
  local wrapper_patch=$1 option_patch
  local flag field value prefix index native_index captured offset=-5
  if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -z "$FM_GITHUB_API_INPUT_PREFIX" ] &&
    [[ "$FM_GITHUB_API_INPUT" = -?* ]] &&
    option_patch=$(fm_github_guard_wrapper_api_flag_patch "$FM_GITHUB_API_INPUT"); then
    if [ "$option_patch" = 0 ] ||
      { [ -z "$wrapper_patch" ] && ! wrapper_patch=$(fm_github_guard_wrapper_patch_version); } ||
      [ "$wrapper_patch" -ge "$option_patch" ]; then
      printf 'REFUSED: gh-axi --input requires a value before the next API option.\n' >&2
      return 1
    fi
  fi
  if [ "$FM_GITHUB_API_INPUT" = - ] || [ "$FM_GITHUB_API_STDIN_FIELD" = 1 ]; then
    fm_github_guard_capture_file - stdin || return $?
  fi
  set -- ${FM_GITHUB_API_FIELDS[@]+"${FM_GITHUB_API_FIELDS[@]}"}
  while [ "$#" -gt 0 ]; do
    flag=$1 field=$2 prefix=$3 index=$4 native_index=$5
    shift 5
    offset=$((offset + 5))
    value=${field#*=}
    case "$flag" in --field|-F) ;; *) continue ;; esac
    [[ "$value" = @* && "$value" != @- ]] || continue
    fm_github_guard_capture_api_file "${value#@}" "field-$index" || return $?
    captured=$FM_GITHUB_INPUT_DIR/field-$index
    field=${field%%=*}=@$captured
    FM_GITHUB_API_FIELDS[offset+1]=$field
    FM_GITHUB_DELEGATE_ARGS[index]=$prefix$field
    FM_GITHUB_API_ARGS[native_index]=$prefix$field
  done
  if [[ -n "$FM_GITHUB_API_INPUT" && "$FM_GITHUB_API_INPUT" != - ]]; then
    fm_github_guard_capture_api_file "$FM_GITHUB_API_INPUT" api-input || return $?
    FM_GITHUB_API_INPUT=$FM_GITHUB_INPUT_DIR/api-input
    FM_GITHUB_DELEGATE_ARGS[FM_GITHUB_API_INPUT_ARG]=$FM_GITHUB_API_INPUT_PREFIX$FM_GITHUB_API_INPUT
    FM_GITHUB_API_ARGS[FM_GITHUB_API_NATIVE_INPUT_ARG]=$FM_GITHUB_API_INPUT_PREFIX$FM_GITHUB_API_INPUT
  fi
}

fm_github_guard_check_api_body() {  # <repo> <route>; after capture
  local repo=$1 flag field body input=$FM_GITHUB_API_INPUT decoded
  local tail=${2#repos/*/*/}
  set -- ${FM_GITHUB_API_FIELDS[@]+"${FM_GITHUB_API_FIELDS[@]}"}
  while [ "$#" -gt 0 ]; do
    flag=$1
    field=$2
    shift 5
    case "${field%%=*}" in
      body|comments'['*'][body]') ;;
      *) continue ;;
    esac
    body=${field#*=}
    if { [ "$flag" = --field ] || [ "$flag" = -F ]; } && [[ "$body" = @* ]]; then
      body=${body#@}
      [ "$body" != - ] || body=$FM_SAVED_STDIN_FILE
      "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$body" || return $?
    else
      printf '%s' "$body" | "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" - || return $?
    fi
  done
  [ "$input" != - ] || input=$FM_SAVED_STDIN_FILE
  [ -n "$input" ] || return 0
  "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" "$input" || return $?
  if decoded=$(jq -r '
    objects | (.body, (.comments[]? | objects | .body)) | strings
  ' < "$input" 2>/dev/null); then
    printf '%s' "$decoded" | "$FM_DELIVERY_GUARD_ROOT/bin/fm-delivery-guard.sh" check-pr-body "$repo" - || return $?
  elif [[ "$tail" =~ ^(pulls|issues)(/|$) || "$tail" =~ ^releases(/[0-9]+)?/?$ ||
    "$tail" =~ ^(comments/[0-9]+|commits/[^/]+/comments)/?$ ]]; then
    printf 'REFUSED: %s could not decode the GitHub API publication payload for privacy inspection.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  fi
}

fm_github_guard_check_wrapper_api_stdin() {
  if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$FM_GITHUB_API_STDIN_FIELD" = 1 ]; then
    printf 'REFUSED: gh-axi requires --input - to relay GitHub API standard input.\n' >&2
    return 1
  fi
}

fm_github_guard_wrapper_patch_version() {
  local version
  version=$(unset GH_REPO; GH_FORCE_TTY= NO_COLOR=1 CLICOLOR_FORCE=0 "$FM_REAL_GH_AXI" --version </dev/null 2>/dev/null) &&
    [[ "$version" =~ ^0\.1\.(0|[1-9][0-9]{0,2})$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

fm_github_guard_check() {  # <argv...>
  local repo target path endpoint selector host context_host placeholder_repo='' native_api=0 require_default=0
  local literal_repository=0 placeholder_branch='' wrapper_patch='' command_index leading_options=0 leading=()
  local pr_target=fm_github_guard_pr_target pr_resolution
  FM_GITHUB_DELEGATE_ARGS=("$@")
  FM_GITHUB_DELEGATE_GH=0
  FM_SAVED_STDIN_FILE=''
  FM_GITHUB_INPUT_DIR=''
  FM_GITHUB_PR_CAPTURED_FILE=''
  repo=$(git rev-parse --show-toplevel 2>/dev/null) || {
    printf 'REFUSED: %s GitHub write ran outside an armed Git repository.\n' "$FM_GITHUB_GUARD_TOOL" >&2
    return 1
  }
  if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && fm_github_guard_native_command_index "$@" &&
    [ "$FM_GITHUB_NATIVE_COMMAND_INDEX" -gt 0 ]; then
    command_index=$FM_GITHUB_NATIVE_COMMAND_INDEX
    leading=("${@:1:command_index}")
    shift "$command_index"
    case "$1" in
      api) set -- api "${leading[@]}" "${@:2}"; leading_options=1 ;;
      pr)
        set -- "${leading[@]}" "${@:2}"
        fm_github_guard_native_command_index "$@" || return 0
        command_index=$FM_GITHUB_NATIVE_COMMAND_INDEX
        set -- pr "${@:$((command_index + 1)):1}" "${@:1:command_index}" "${@:$((command_index + 2))}"
        leading_options=1
        ;;
      *) return 0 ;;
    esac
  fi
  if fm_github_guard_pr_mutation "$@"; then
    if ! fm_github_guard_pr_options "${FM_GITHUB_PR_ARGS[@]}"; then
      printf 'REFUSED: %s could not resolve the pull-request selectors before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
    [ "$FM_GITHUB_HELP" = 0 ] || return 0
    if [ "$leading_options" = 1 ]; then
      FM_GITHUB_DELEGATE_ARGS=("$@")
    fi
    fm_github_guard_check_profile || return $?
    selector=${FM_GITHUB_PR_URL:-$FM_GITHUB_PR_REPO}
    if [ -z "$selector" ] && [ "${FM_GITHUB_PR_ARGS[1]}" = create ]; then
      pr_target=fm_github_guard_pr_create_target
    fi
    if [ "$FM_GITHUB_GUARD_TOOL" = gh ] && fm_github_guard_can_prompt; then
      require_default=1
    fi
    fm_github_guard_check_pr_body "$repo" "${FM_GITHUB_PR_ARGS[1]}" || return $?
    pr_resolution=$(GH_HOST="${FM_GITHUB_PR_HOST:-${GH_HOST:-}}" "$pr_target" "$selector" "$require_default") &&
      target=${pr_resolution#configured } &&
      fm_github_guard_pin_host "${target%%/*}" &&
      [ "$("$pr_target" "$selector" "$require_default")" = "$pr_resolution" ] || {
        printf 'REFUSED: %s could not preserve the pull-request repository before writing.\n' \
          "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      }
    if [ -z "$selector" ]; then
      if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ]; then
        FM_GITHUB_PR_REPO=${target#*/}
      else
        FM_GITHUB_PR_REPO=$target
      fi
    fi
    if [ "${FM_GITHUB_PR_ARGS[1]}" = update-branch ]; then
      fm_github_guard_bind_pr_update "$repo" "$target" || return $?
    fi
    if [ -z "$selector" ]; then
      if [ "$("$pr_target" '' "$require_default")" != "$pr_resolution" ]; then
        printf 'REFUSED: %s pull-request repository changed during authorization.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      if [ "${FM_GITHUB_PR_ARGS[1]}" = create ] && [ -z "$FM_GITHUB_PR_HEAD" ]; then
        printf 'REFUSED: %s needs an explicit pull-request head or repository to bind creation.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      if [ "${FM_GITHUB_PR_ARGS[1]}" = create ] && [ "$require_default" = 1 ] &&
        [ "$FM_GITHUB_PR_CREATE_BODY_FIXED" = 0 ]; then
        printf 'REFUSED: %s cannot preserve checkout-local template selection for an implicit pull request. Supply the body explicitly.\n' \
          "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      if [ "$pr_resolution" = "$target" ] &&
        { [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] || [ "${FM_GITHUB_PR_ARGS[1]}" != update-branch ]; }; then
        export GH_REPO=$FM_GITHUB_PR_REPO
      fi
    fi
    fm_github_guard_check_write_target "$repo" "$target" || return $?
    # Keep the CLI's configured default implicit. Verify it again after account lookup.
    if [ "$pr_resolution" != "$target" ] &&
      [ "$("$pr_target" '' "$require_default")" != "$pr_resolution" ]; then
      printf 'REFUSED: %s pull-request repository changed during authorization.\n' "$FM_GITHUB_GUARD_TOOL" >&2
      return 1
    fi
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
    [ "$FM_GITHUB_HELP" = 0 ] || return 0
    if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$FM_GITHUB_API_INPUT" = - ] && [ -t 0 ]; then
      printf 'REFUSED: gh-axi --input - requires piped or redirected stdin.\n' >&2
      return 1
    fi
    if [[ "$FM_GITHUB_API_PATH" = *://* ]]; then
      if [ "$FM_GITHUB_API_WRITE" = 1 ]; then
        printf 'REFUSED: %s could not resolve the GitHub API repository before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      fm_github_guard_check_wrapper_api_stdin
      return $?
    fi
    path=${FM_GITHUB_API_PATH%%[?#]*}
    path=${path#/}
    if fm_github_guard_api_graphql_path "$path"; then
      return 1
    fi
    if [[ "$path" != repos/*/* ]]; then
      if ! { [ "$FM_GITHUB_API_WRITE" = 1 ] &&
        { fm_github_guard_api_repo_placeholders "${path%%/*}" ||
          fm_github_guard_api_branch_placeholder "${path%%/*}"; }; }; then
        fm_github_guard_check_wrapper_api_stdin
        return $?
      fi
    fi
    if [ "$FM_GITHUB_API_WRITE" = 1 ]; then
      if [ "$FM_GITHUB_API_REPO_PLACEHOLDERS" = 1 ] && [ -z "${GH_REPO:-}" ]; then
        printf 'REFUSED: %s requires explicit GH_REPO for repository placeholders in GitHub API writes.\n' \
          "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      fm_github_guard_check_profile || return $?
    fi
    if [ "$FM_GITHUB_API_LEGACY_PIPE" = 1 ]; then
      native_api=1
    elif [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ -n "${GH_REPO:-}" ] &&
      { [ "$FM_GITHUB_API_WRITE" = 1 ] ||
        { [ "$FM_GITHUB_API_INPUT" = - ] && [ "$FM_GITHUB_API_CALLER_REPO" = 0 ] &&
          [ -z "${GH_BIN:-}" ] && [[ "$FM_GITHUB_API_METHOD" =~ ^(GET|HEAD)?$ ]]; }; }; then
      if wrapper_patch=$(fm_github_guard_wrapper_patch_version); then
        if [ "$wrapper_patch" -lt 41 ]; then
          native_api=1
        fi
      elif [ "$FM_GITHUB_API_WRITE" = 1 ]; then
        printf 'REFUSED: %s could not verify how the wrapper passes GH_REPO to GitHub API writes.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
    fi
    if [ "$native_api" = 1 ]; then
      if [ "$FM_GITHUB_API_INVALID_SINGLETON" = 1 ]; then
        printf 'REFUSED: gh-axi requires a single nonempty value for each API method, input, jq, and template option.\n' >&2
        return 1
      fi
      if [ "$FM_GITHUB_API_UNSUPPORTED_LEGACY_OPTION" = 1 ]; then
        printf 'REFUSED: unsupported API option for legacy gh-axi fallback.\n' >&2
        return 1
      fi
      if [ "$FM_GITHUB_API_MIN_WRAPPER_PATCH" -gt 0 ]; then
        if { [ -z "$wrapper_patch" ] && ! wrapper_patch=$(fm_github_guard_wrapper_patch_version); } ||
          [ "$wrapper_patch" -lt "$FM_GITHUB_API_MIN_WRAPPER_PATCH" ]; then
          printf 'REFUSED: these API options require verified gh-axi 0.1.%s or later in the 0.1 series.\n' \
            "$FM_GITHUB_API_MIN_WRAPPER_PATCH" >&2
          return 1
        fi
      fi
      case "$FM_GITHUB_API_METHOD" in
        ''|GET|HEAD|POST|PUT|PATCH|DELETE) ;;
        *)
          printf 'REFUSED: gh-axi API methods are GET, HEAD, POST, PUT, PATCH, or DELETE.\n' >&2
          return 1 ;;
      esac
    fi
    fm_github_guard_check_wrapper_api_stdin || return $?
    if [ "$FM_GITHUB_API_WRITE" = 1 ]; then
      if [ "$leading_options" = 1 ]; then
        FM_GITHUB_DELEGATE_ARGS=(api "$@")
      fi
      endpoint=$FM_GITHUB_API_PATH
      if [[ "$path" = repos/*/* ]]; then
        literal_repository=1
        fm_github_guard_capture_api_body "$wrapper_patch" || return $?
      fi
      if ! host=$(fm_github_guard_rest_host); then
        printf 'REFUSED: %s could not prove the default GitHub API host. Set GH_HOST or use --hostname.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      if [ "$FM_GITHUB_API_REPO_PLACEHOLDERS" = 1 ]; then
        context_host=${GH_HOST:-}
        if [ "$FM_GITHUB_GUARD_TOOL" = gh-axi ] && [ "$native_api" = 0 ]; then
          context_host=${FM_GITHUB_API_HOST:-$context_host}
        fi
        placeholder_repo=$(GH_HOST="$context_host" fm_github_guard_browse_target) || {
          printf 'REFUSED: %s could not resolve the GitHub API placeholder repository.\n' "$FM_GITHUB_GUARD_TOOL" >&2
          return 1
        }
      fi
      if fm_github_guard_api_branch_placeholder "$endpoint"; then
        placeholder_branch=$(fm_github_guard_api_current_branch) || return $?
      fi
      if fm_github_guard_api_repo_placeholders "$endpoint" || fm_github_guard_api_branch_placeholder "$endpoint"; then
        if [[ "$endpoint" = *[$'\r\n']* ]] ||
          ! endpoint=$(fm_github_guard_api_expand_placeholders "$endpoint" "$placeholder_repo" "$placeholder_branch") ||
          [[ "$endpoint" = *://* ]] || fm_github_guard_api_repo_placeholders "$endpoint" ||
          fm_github_guard_api_branch_placeholder "$endpoint"; then
          printf 'REFUSED: %s could not bind the expanded GitHub API endpoint.\n' "$FM_GITHUB_GUARD_TOOL" >&2
          return 1
        fi
        path=${endpoint%%[?#]*}
        path=${path#/}
        if fm_github_guard_api_graphql_path "$path"; then
          return 1
        fi
        if [[ "$path" != repos/*/* ]]; then
          fm_github_guard_check_wrapper_api_stdin
          return $?
        fi
      fi
      if [ "$literal_repository" = 0 ]; then
        if [ "$FM_GITHUB_API_INPUT" = - ] || [ "$FM_GITHUB_API_STDIN_FIELD" = 1 ]; then
          printf 'REFUSED: %s needs a literal repos/ endpoint prefix for a repository API write from standard input.\n' "$FM_GITHUB_GUARD_TOOL" >&2
          return 1
        fi
        fm_github_guard_capture_api_body "$wrapper_patch" || return $?
      fi
      if [ "$FM_GITHUB_API_CREDENTIAL_HEADER" = 1 ]; then
        printf 'REFUSED: %s cannot use custom credentials for a guarded GitHub API write.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      if ! fm_github_guard_pin_host "$host" || ! path=$(fm_github_guard_api_routing_path "$path"); then
        printf 'REFUSED: %s could not resolve the GitHub API repository before writing.\n' "$FM_GITHUB_GUARD_TOOL" >&2
        return 1
      fi
      target=$GH_HOST/$(printf '%s\n' "${path#repos/}" | cut -d / -f 1-2)
      if [ "$FM_GITHUB_API_FIELD_BRANCH" = 1 ] && [ -z "$placeholder_branch" ]; then
        placeholder_branch=$(fm_github_guard_api_current_branch) || return $?
      fi
      fm_github_guard_api_expand_fields "$placeholder_repo" "$placeholder_branch" || return $?
      fm_github_guard_check_api_body "$repo" "$path" || return $?
      fm_github_guard_check_api_update_head "$repo" "$path" "$target" || return $?
      FM_GITHUB_DELEGATE_ARGS[FM_GITHUB_API_PATH_ARG]=$endpoint
      FM_GITHUB_API_ARGS[FM_GITHUB_API_NATIVE_PATH_ARG]=$endpoint
    fi
    if [ "$native_api" = 1 ]; then
      if [ "$FM_GITHUB_API_WRITE" = 0 ] && [ -n "$FM_GITHUB_API_HOST" ] &&
        ! fm_github_guard_pin_host "$FM_GITHUB_API_HOST"; then
        printf 'REFUSED: gh-axi could not preserve the GitHub API read host.\n' >&2
        return 1
      fi
      if [ -z "$FM_GITHUB_API_METHOD" ]; then
        FM_GITHUB_API_ARGS=(api --method GET "${FM_GITHUB_API_ARGS[@]:1}")
      fi
      # gh-axi would append --repo, which gh api rejects. Keep GH_REPO for
      # gh's placeholders and pass native API options and stdin through.
      # shellcheck disable=SC2034 # Arguments consumed by the gh-axi shim.
      FM_GITHUB_DELEGATE_ARGS=("${FM_GITHUB_API_ARGS[@]}")
      # shellcheck disable=SC2034 # Delegate selector consumed by the gh-axi shim.
      FM_GITHUB_DELEGATE_GH=1
    fi
    if [ "$FM_GITHUB_API_WRITE" = 1 ]; then
      fm_github_guard_check_write_target "$repo" "$target" || return $?
    fi
  fi
  return 0
}
