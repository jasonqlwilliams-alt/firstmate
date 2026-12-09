#!/usr/bin/env bash
# Check the local no-mistakes run inventory for a GitHub repository during a merge freeze.
# Usage: fm-freeze-check.sh <owner/repo>
# Run from the main Firstmate home. Each matching checkout under the home roots
# or their direct projects/ entries is queried once per Git common directory.
# Exit 0 for a complete, clear check, 1 for unfinished runs, 3 for incomplete
# coverage without unfinished runs, or 2 for bad use.
set -u
export LC_ALL=C
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR

if [ "$#" -ne 1 ] || ! [[ $1 =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]]; then
  printf 'Usage: fm-freeze-check.sh <owner/repo>\n' >&2
  exit 2
fi

BIN=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 3
home=${FM_HOME:-${FM_ROOT_OVERRIDE:-${BIN%/bin}}}
if [ -e "$home/.fm-secondmate-home" ] || [ -L "$home/.fm-secondmate-home" ] ||
   [ -e "$home/.fm-secondmate-parent" ] || [ -L "$home/.fm-secondmate-parent" ]; then
  printf 'Run fm-freeze-check.sh from the main Firstmate home.\n' >&2
  exit 2
fi

# shellcheck source=bin/fm-nm-run-lib.sh
. "$BIN/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-repository-policy-lib.sh
. "$BIN/fm-repository-policy-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$BIN/fm-secondmate-registry-lib.sh"

target=$(fm_repository_url_identity "github.com/$1")
limit=10000
seen=()
repositories=0
unfinished=0
incomplete=0
shopt -s nullglob dotglob

not_inspected() {  # <home> <subject> <reason>
  printf 'Not inspected | home=%s | %s | %s\n' "$1" "$2" "$3"
  incomplete=1
}

inspect_runs() {  # <home> <checkout>
  local label=$1 checkout=$2 output rc=0 row rows=0 reason='' status branch head pr
  local row_re='^[[:blank:]]*([a-z][a-z_-]*)[[:blank:]]+([^[:space:]]+)[[:blank:]]+([[:xdigit:]]{7,64})[[:blank:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}[[:blank:]]+([01][0-9]|2[0-3]):[0-5][0-9]([[:blank:]]+(https://[^[:space:]]+))?[[:blank:]]*$'
  local more_re='^[[:blank:]]*\([0-9]+ more runs?, use --limit to see more\)[[:blank:]]*$'
  output=$(fm_nm_run_bounded "$checkout" 10 runs --limit "$limit" 2>&1) || rc=$?
  case "$rc:$(fm_nm_trim "$output")" in
    '1:repo not initialized'|'1:Error: repo not initialized'|\
    "1:repo not initialized (run 'no-mistakes init' first)"|'0:no runs yet')
      printf 'Inspected | home=%s | %s | no runs\n' "$label" "$checkout"
      return
      ;;
  esac
  case "$rc" in
    0) ;;
    124) not_inspected "$label" "$checkout" 'run listing timed out'; return ;;
    *) not_inspected "$label" "$checkout" "run listing failed (exit $rc): ${output%%$'\n'*}"; return ;;
  esac

  while IFS= read -r row; do
    if [[ $row =~ $row_re ]]; then
      status=${BASH_REMATCH[1]} branch=${BASH_REMATCH[2]} head=${BASH_REMATCH[3]} pr=${BASH_REMATCH[6]:-}
      rows=$((rows + 1))
      case "$status" in completed|failed|cancelled|handed_off) continue ;; esac
      printf 'Unfinished | home=%s | branch=%s | status=%s | head=%s | pr=%s\n' \
        "$label" "$branch" "$status" "$head" "${pr:--}"
      unfinished=1
    elif [[ $row =~ $more_re ]]; then
      reason='run listing omitted rows'
    elif [[ $row =~ [^[:space:]] ]]; then
      reason='unrecognized run listing output'
    fi
  done <<< "$output"
  if [ -z "$reason" ]; then
    if [ "$rows" -eq 0 ]; then reason='empty run listing output'
    elif [ "$rows" -ge "$limit" ]; then reason='run listing reached its row limit'
    fi
  fi
  if [ -n "$reason" ]; then
    not_inspected "$label" "$checkout" "$reason"
  else
    printf 'Inspected | home=%s | %s | %s run(s)\n' "$label" "$checkout" "$rows"
  fi
}

inspect_checkout() {  # <home> <checkout>
  local label=$1 checkout=$2 origin rc=0 common previous
  [ -e "$checkout/.git" ] || [ -L "$checkout/.git" ] || return 0
  if ! common=$(git -C "$checkout" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
     ! common=$(cd "$common" && pwd -P); then
    not_inspected "$label" "$checkout" 'cannot resolve Git repository'
    return
  fi
  origin=$(git -C "$checkout" config --get remote.origin.url 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;; # No configured origin.
    *) not_inspected "$label" "$checkout" 'cannot read Git origin'; return ;;
  esac
  if [ "$(fm_repository_url_identity "$origin")" != "$target" ]; then
    origin=$(git -C "$checkout" remote get-url origin 2>/dev/null) || {
      not_inspected "$label" "$checkout" 'cannot resolve Git origin URL'
      return
    }
    [ "$(fm_repository_url_identity "$origin")" = "$target" ] || return 0
  fi
  for previous in ${seen[@]+"${seen[@]}"}; do
    [ "$previous" != "$common" ] || return 0
  done
  seen+=("$common")
  repositories=$((repositories + 1))
  inspect_runs "$label" "$checkout"
}

inspect_home() {  # <label> <operational-home> <checkout>
  local label=$1 path=$2 checkout=$3 project count=$repositories
  if [ ! -d "$path" ] || [ ! -r "$path" ] || [ ! -x "$path" ]; then
    not_inspected "$label" "$path" 'home is missing or inaccessible'
    return
  fi
  inspect_checkout "$label" "$checkout"
  if [ -e "$path/projects" ] || [ -L "$path/projects" ]; then
    if [ ! -d "$path/projects" ] || [ ! -r "$path/projects" ] || [ ! -x "$path/projects" ]; then
      not_inspected "$label" "$path/projects" 'projects directory is inaccessible'
      return
    fi
    for project in "$path/projects/"*; do
      if { [ -d "$project" ] && [ ! -x "$project" ]; } ||
         { [ -L "$project" ] && [ ! -e "$project" ]; }; then
        not_inspected "$label" "$project" 'project path is inaccessible'
      else
        inspect_checkout "$label" "$project"
      fi
    done
  fi
  if [ "$repositories" -eq "$count" ]; then
    printf 'Scanned | home=%s | %s | no additional matching repositories\n' "$label" "$path"
  fi
}

printf 'Merge freeze check | %s\n' "${target#github.com/}"
main_checkout=$home
if [ ! -e "$home/.git" ] && [ ! -L "$home/.git" ]; then
  main_checkout=${FM_ROOT_OVERRIDE:-${BIN%/bin}}
fi
inspect_home main "$home" "$main_checkout"
registry=$home/data/secondmates.md
if { [ -e "$home/data" ] || [ -L "$home/data" ]; } && [ ! -x "$home/data" ]; then
  not_inspected main "$registry" 'secondmate registry directory is inaccessible'
elif [ -e "$registry" ] || [ -L "$registry" ]; then
  if [ -f "$registry" ] && records=$(cat "$registry"); then
    while IFS= read -r line; do
      [[ $line == '- '* ]] || continue
      if ! secondmate_registry_parse_line "$line" || [[ $SECONDMATE_REGISTRY_HOME != /* ]]; then
        not_inspected main "$registry" 'invalid secondmate route'
      elif [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ]; then
        not_inspected "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOME" "remote home ($SECONDMATE_REGISTRY_HOST)"
      else
        inspect_home "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOME" "$SECONDMATE_REGISTRY_HOME"
      fi
    done <<< "$records"
  else
    not_inspected main "$registry" 'cannot read secondmate registry'
  fi
fi

if [ "$unfinished" -eq 1 ]; then exit 1; fi
if [ "$incomplete" -eq 1 ]; then exit 3; fi
printf 'Clear | no unfinished runs found\n'
