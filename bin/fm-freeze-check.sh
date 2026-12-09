#!/usr/bin/env bash
# Check the local no-mistakes run inventory for a GitHub repository during a merge freeze.
# Usage: fm-freeze-check.sh <owner/repo>
# Run from the main Firstmate home to scan it and its registered local secondmate homes.
# Query home checkouts, direct project entries, and recorded project and worktree paths once per Git common directory.
# Report registered remote homes as Not inspected.
# Match unfinished runs by their canonical GitHub PR or GitLab MR URL.
# If the URL is absent or unrecognized, use the repository registered with no-mistakes or report a coverage gap.
# Exit 0 when no matching unfinished runs or coverage gaps were found.
# Exit 1 for matching unfinished runs even if coverage gaps were also found, 3 for coverage gaps alone, or 2 for bad use.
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
# shellcheck source=bin/fm-pr-lib.sh
. "$BIN/fm-pr-lib.sh"
# shellcheck source=bin/fm-repository-policy-lib.sh
. "$BIN/fm-repository-policy-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$BIN/fm-secondmate-registry-lib.sh"

target=github.com/$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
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

registered_pr_repository() {  # <checkout>
  local output remote identity
  output=$(NO_MISTAKES_NO_UPDATE_CHECK=1 NO_COLOR=1 CLICOLOR_FORCE=0 \
    fm_nm_run_bounded "$1" 10 status 2>/dev/null) || return 1
  # The registered remote is the PR base. The fork field is the branch push destination.
  remote=$(sed -n 's/^[[:blank:]]*remote:[[:blank:]]*//p' <<< "$output")
  identity=$(fm_repository_url_identity "$remote") || return 1
  case "$remote" in
    http://*|https://*|git://*) ;;
    *:*) [[ $identity == github.com/* ]] || return 1 ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$identity"
}

inspect_runs() {  # <home> <checkout>
  local label=$1 checkout=$2 output summary rc=0 remotes row rows=0 reason='' status branch head pr registration=''
  local row_re='^[[:blank:]]*([a-z][a-z_-]*)[[:blank:]]+([^[:space:]]+)[[:blank:]]+([[:xdigit:]]{7,64})[[:blank:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}[[:blank:]]+([01][0-9]|2[0-3]):[0-5][0-9]([[:blank:]]+(https://[^[:space:]]+))?[[:blank:]]*$'
  local more_re='^[[:blank:]]*\([0-9]+ more runs?, use --limit to see more\)[[:blank:]]*$'
  output=$(NO_MISTAKES_NO_UPDATE_CHECK=1 NO_COLOR=1 CLICOLOR_FORCE=0 \
    fm_nm_run_bounded "$checkout" 10 runs --limit "$limit" 2>"$diagnostics_file") || rc=$?
  if [ "$rc" -eq 0 ]; then
    summary=$(fm_nm_trim "$output")
  else
    summary=$(fm_nm_trim "$(<"$diagnostics_file")")
  fi
  case "$rc:$summary" in
    "1:repo not initialized (run 'no-mistakes init' first)"|'0:no runs yet'*)
      if [ "$rc" -eq 1 ] && {
        ! remotes=$(git -C "$checkout" remote 2>/dev/null) ||
          [[ $'\n'$remotes$'\n' == *$'\nno-mistakes\n'* ]]
      }; then
        not_inspected "$label" "$checkout" 'cannot rule out a configured no-mistakes gate'
      else
        printf 'Inspected | home=%s | %s | no runs\n' "$label" "$checkout"
      fi
      return
      ;;
    0:*) ;;
    124:*) not_inspected "$label" "$checkout" 'run listing timed out'; return ;;
    *) not_inspected "$label" "$checkout" "run listing failed (exit $rc): ${summary%%$'\n'*}"; return ;;
  esac

  while IFS= read -r row; do
    if [[ $row =~ $row_re ]]; then
      status=${BASH_REMATCH[1]} branch=${BASH_REMATCH[2]} head=${BASH_REMATCH[3]} pr=${BASH_REMATCH[6]:-}
      rows=$((rows + 1))
      case "$status" in completed|failed|cancelled|handed_off|checks_passed|ci_monitor_interrupted) continue ;; esac
      if fm_pr_url_parse "$pr"; then
        [ "$FM_PR_PROVIDER" = github ] || continue
        [ "$FM_PR_HOST/$(printf '%s' "$FM_PR_PATH" | tr '[:upper:]' '[:lower:]')" = "$target" ] || continue
      else
        if [ -z "$registration" ]; then
          registration=$(registered_pr_repository "$checkout") || {
            registration=unknown
            reason='cannot resolve registered pull-request repository'
          }
        fi
        [ "$registration" = "$target" ] || continue
      fi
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
  local label=$1 checkout=$2 common previous
  if [ -d "$checkout" ] && [ ! -x "$checkout" ]; then
    not_inspected "$label" "$checkout" 'project path is inaccessible'
    return
  fi
  [ -e "$checkout/.git" ] || [ -L "$checkout/.git" ] || return 0
  if ! common=$(git -C "$checkout" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) ||
     ! common=$(cd "$common" && pwd -P); then
    not_inspected "$label" "$checkout" 'cannot resolve Git repository'
    return
  fi
  for previous in ${seen[@]+"${seen[@]}"}; do
    [ "$previous" != "$common" ] || return 0
  done
  seen+=("$common")
  repositories=$((repositories + 1))

  inspect_runs "$label" "$checkout"
}

inspect_recorded_checkout() {  # <home> <checkout>
  local label=$1 checkout=$2 probe=$2
  if [ -e "$checkout" ]; then
    inspect_checkout "$label" "$checkout"
    return
  fi
  # A failed existence test can also mean a broken link or an unsearchable ancestor.
  while [ ! -e "$probe" ] && [ ! -L "$probe" ]; do
    probe=$(dirname -- "$probe")
  done
  if [ ! -e "$probe" ] || { [ -d "$probe" ] && [ ! -x "$probe" ]; }; then
    not_inspected "$label" "$checkout" 'recorded checkout path is inaccessible'
  fi
}

inspect_home() {  # <label> <operational-home> <checkout> [projects] [state]
  local label=$1 path=$2 checkout=$3 projects=${4:-$2/projects} state=${5:-$2/state}
  local project meta records line count=$repositories
  if [ ! -d "$path" ] || [ ! -r "$path" ] || [ ! -x "$path" ]; then
    not_inspected "$label" "$path" 'home is missing or inaccessible'
    return
  fi
  inspect_checkout "$label" "$checkout"
  if [ -e "$projects" ] || [ -L "$projects" ]; then
    if [ ! -d "$projects" ] || [ ! -r "$projects" ] || [ ! -x "$projects" ]; then
      not_inspected "$label" "$projects" 'projects directory is inaccessible'
    else
      for project in "$projects/"*; do
        if [ -L "$project" ] && [ ! -e "$project" ]; then
          not_inspected "$label" "$project" 'project path is inaccessible'
        else
          inspect_checkout "$label" "$project"
        fi
      done
    fi
  fi
  if [ -e "$state" ] || [ -L "$state" ]; then
    if [ ! -d "$state" ] || [ ! -r "$state" ] || [ ! -x "$state" ]; then
      not_inspected "$label" "$state" 'state directory is inaccessible'
    else
      for meta in "$state/"*.meta; do
        if ! [ -f "$meta" ] || ! records=$(cat "$meta"); then
          not_inspected "$label" "$meta" 'cannot read project metadata'
          continue
        fi
        while IFS= read -r line; do
          [[ $line == project=* || $line == worktree=* ]] || continue
          project=${line#*=}
          inspect_recorded_checkout "$label" "$project"
        done <<< "$records"
      done
    fi
  fi
  if [ "$repositories" -eq "$count" ]; then
    printf 'Scanned | home=%s | %s | no additional repositories\n' "$label" "$path"
  fi
}

printf 'Merge freeze check | %s\n' "${target#github.com/}"
diagnostics_file=$(mktemp "${TMPDIR:-/tmp}/fm-freeze-check.XXXXXX") || {
  not_inspected main "$home" 'cannot capture run listing diagnostics'
  exit 3
}
trap 'rm -f -- "$diagnostics_file"' EXIT
main_checkout=$home
if [ ! -e "$home/.git" ] && [ ! -L "$home/.git" ]; then
  main_checkout=${FM_ROOT_OVERRIDE:-${BIN%/bin}}
fi
inspect_home main "$home" "$main_checkout" "${FM_PROJECTS_OVERRIDE:-}" "${FM_STATE_OVERRIDE:-}"
data=${FM_DATA_OVERRIDE:-$home/data}
registry=$data/secondmates.md
if { [ -e "$data" ] || [ -L "$data" ]; } && { [ ! -d "$data" ] || [ ! -x "$data" ]; }; then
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
