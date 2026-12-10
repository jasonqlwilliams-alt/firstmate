#!/usr/bin/env bash
# Claude primary brief handoff. The launcher owns preparation and submission;
# fm-lock.sh arbitrates the pending handoff under its ordinary acquire mutex.
# The private receipt is four lines: predecessor PID, verified start token,
# brief ID, and absolute immutable note path. A receipt reserves the next claim
# while state/.lock still names that owner. Fall back to the PID when the
# sidecar cannot describe it, including between the writer's two renames.
# FM_FRESH_SESSION_NOTE identifies the prepared brief.

fm_fresh_brief_id_valid() {
  case "$1" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

fm_fresh_session_read() {  # <state>; 1 absent, 2 unreadable or malformed
  local receipt="$1/.fresh-session" extra=''
  [ -e "$receipt" ] || [ -L "$receipt" ] || return 1
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 2
  {
    IFS= read -r FM_FRESH_PREDECESSOR &&
    IFS= read -r FM_FRESH_PREDECESSOR_START &&
    IFS= read -r FM_FRESH_BRIEF &&
    IFS= read -r FM_FRESH_NOTE &&
    ! IFS= read -r extra && [ -z "$extra" ]
  } < "$receipt" || return 2
  case "$FM_FRESH_PREDECESSOR" in ''|0|1|*[!0-9]*) return 2 ;; esac
  case "$FM_FRESH_PREDECESSOR_START" in
    proc:?*|lstart:?*) ;;
    *) fm_session_owner_token_valid "$FM_FRESH_PREDECESSOR_START" || return 2 ;;
  esac
  fm_fresh_brief_id_valid "$FM_FRESH_BRIEF" || return 2
  case "$FM_FRESH_NOTE" in *$'\r'*|*$'\t'*) return 2 ;; /*.md) ;; *) return 2 ;; esac
}

fm_fresh_note_available() {
  [ -f "$FM_FRESH_NOTE" ] && [ ! -L "$FM_FRESH_NOTE" ] && [ -r "$FM_FRESH_NOTE" ]
}

fm_fresh_session_preparation_hint() {
  printf '%s\n' 'Prepare a new handoff with fm-primary-start.sh prepare-fresh from the current owner, or remove config/fresh-session-per-brief and run claude --resume <prior-session-id> to recover the prior session.'
}

fm_fresh_session_pending() {  # <lock-pid> <lock-start>
  [ "$FM_FRESH_PREDECESSOR" = "$1" ] || return 1
  case "$2" in ''|invalid|"$FM_FRESH_PREDECESSOR_START") return 0 ;; esac
  return 1
}

fm_primary_pane_home_matches() {  # <pane JSON> <expected-home>
  local cwd actual expected
  cwd=$(printf '%s' "$1" | jq -er '.cwd | select(type == "string" and startswith("/"))') || return 1
  actual=$(cd -- "$cwd" 2>/dev/null && pwd -P) || return 1
  expected=$(cd -- "$2" 2>/dev/null && pwd -P) || return 1
  [ "$actual" = "$expected" ]
}

fm_primary_herdr_path_valid() {  # <client-path>
  case "$1" in
    *$'\n'*|*$'\r'*|*$'\t'*) return 1 ;;
    /*) [ -f "$1" ] && [ -x "$1" ] ;;
    *) return 1 ;;
  esac
}

fm_primary_herdr_cli() {  # <session> <herdr-args...>
  local session=$1
  shift
  if [ -n "${PRIMARY_FRESH_HERDR:-}" ]; then
    HERDR_SESSION="$session" "$PRIMARY_FRESH_HERDR" "$@" --session "$session"
  else
    fm_backend_herdr_cli "$session" "$@"
  fi
}

fm_primary_herdr_pane_matches() {  # <session> <pane> <workspace> <terminal> <home>
  local info
  [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] || return 1
  info=$(fm_primary_herdr_cli "$1" pane get "$2") || return 1
  printf '%s' "$info" | jq -e --arg id "$2" --arg ws "$3" --arg terminal "$4" '
    .error == null and .result.pane.pane_id == $id
    and .result.pane.workspace_id == $ws
    and .result.pane.terminal_id == $terminal
  ' >/dev/null || return 1
  fm_primary_pane_home_matches "$(printf '%s' "$info" | jq -c '.result.pane')" "$5"
}

fm_primary_herdr_pid_in_pane() {  # <session> <pane> <pid>
  local info shell pid=$3 parent n=0
  info=$(fm_primary_herdr_cli "$1" pane process-info --pane "$2") || return 1
  shell=$(printf '%s' "$info" | jq -er --arg p "$2" '
    select(.result.process_info.pane_id == $p) | .result.process_info.shell_pid | select(type == "number" and . > 1)
  ') || return 1
  while [ "$n" -lt 64 ]; do
    [ "$pid" = "$shell" ] && return 0
    parent=$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d ' ') || return 1
    case "$parent" in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ "$parent" != "$pid" ] || return 1
    pid=$parent n=$((n + 1))
  done
  return 1
}

fm_fresh_claim_matches_launch() (  # <state> <claimant-pid> <handoff-note>
  local receipt="$1/.primary-start" home session pane workspace terminal
  local PRIMARY_FRESH_HERDR
  fm_fresh_launch_receipt_matches_note "$receipt" "$3" || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  case "$(fm_meta_get "$receipt" phase)" in prepared|detecting|launched) ;; *) return 1 ;; esac
  home=$(fm_meta_get "$receipt" home)
  [ "$home" = "$FM_HOME" ] || return 1
  session=$(fm_meta_get "$receipt" session)
  case "$session" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  PRIMARY_FRESH_HERDR=$(fm_meta_get "$receipt" herdr_bin)
  fm_primary_herdr_path_valid "$PRIMARY_FRESH_HERDR" || return 1
  pane=$(fm_meta_get "$receipt" pane)
  workspace=$(fm_meta_get "$receipt" workspace)
  terminal=$(fm_meta_get "$receipt" terminal)
  fm_primary_herdr_pane_matches "$session" "$pane" "$workspace" "$terminal" "$home" \
    && fm_primary_herdr_pid_in_pane "$session" "$pane" "$2" \
    && fm_primary_herdr_pane_matches "$session" "$pane" "$workspace" "$terminal" "$home"
)

fm_fresh_session_check_claim() {  # <state> <lock-pid> <lock-start> <claimant-pid> <claimant-start>
  local rc=0
  fm_fresh_session_read "$1" || rc=$?
  case "$rc" in
    1) echo "error: a prepared brief handoff is required" >&2; fm_fresh_session_preparation_hint >&2; return 1 ;;
    2) echo "error: brief handoff receipt is unreadable; operate read-only until resolved" >&2; return 1 ;;
  esac
  if ! fm_fresh_session_pending "$2" "$3"; then
    echo "error: this brief handoff was already claimed" >&2
    fm_fresh_session_preparation_hint >&2
    return 1
  fi
  if [ "${FM_FRESH_SESSION_NOTE:-}" != "$FM_FRESH_NOTE" ] || ! fm_fresh_note_available; then
    echo "error: the next session lock claim is reserved for brief $FM_FRESH_BRIEF" >&2
    return 1
  fi
  if [ -z "$5" ] || ! fm_claude_pid_alive "$4"; then
    echo "error: brief handoff requires a new verified Claude session" >&2
    return 1
  fi
  rc=0
  fm_session_owner_liveness "$2" "$FM_FRESH_PREDECESSOR_START" || rc=$?
  if [ "$rc" -ne 2 ]; then
    echo "error: the outgoing brief session still holds the lock or its exit cannot be verified" >&2
    return 1
  fi
  if ! fm_fresh_claim_matches_launch "$1" "$4" "$FM_FRESH_NOTE"; then
    echo "error: claimant does not match the recorded Herdr launch for brief $FM_FRESH_BRIEF" >&2
    return 1
  fi
  if ! fm_claude_pid_alive "$4" || ! fm_session_owner_liveness "$4" "$5"; then
    echo "error: the new Claude session lifetime ended during brief handoff verification" >&2
    return 1
  fi
}

fm_fresh_checkpoint_render() {  # <durable checkpoint JSON>
  jq -ers '
    def text: type == "string" and test("[^[:space:]]");
    def text_list: type == "array" and all(.[]; text);
    def evidence_list:
      text_list and (length > 0) and
      (all(.[]; test("\\A[[:space:]]*none([[:space:]]+-|[[:space:]]*\\z)") | not) or
       (length == 1 and (.[0] | test("\\Anone - [[:space:]]*[^[:space:]]"))));
    def timestamp:
      . as $at | type == "string" and (try ((fromdateiso8601 | todateiso8601) == $at) catch false);
    if length != 1 then error("expected one checkpoint object") else .[0] end
    | if type != "object" or
         (all(.goal, .completed_work, .current_state, .next_step; text) | not) or
         (.evidence_paths | evidence_list | not) or
         (.fences | text_list | not) or
         (.decisions | type != "array" or
           (all(.[]; type == "object" and (.at | timestamp) and (.decision | text)) | not))
      then error("checkpoint requires goal, completed_work, current_state, next_step, nonempty evidence_paths (paths or one none - <reason> entry), fences and timestamped decisions")
      else
        "## Goal\n\n\(.goal)\n",
        "## Completed work\n\n\(.completed_work)\n",
        "## Current state\n\n\(.current_state)\n",
        "## Evidence paths\n", (.evidence_paths[] | "- " + .),
        "\n## Next exact step\n\n\(.next_step)\n",
        "## Fences\n", (.fences[] | "- " + .),
        "\n## Recorded captain decisions (UTC)\n",
        (.decisions[] | "- \(.at) \(.decision)")
      end
  ' -- "$1"
}

fm_fresh_backlog_config_safe() {  # <home>
  if [ -L "$1/.tasks.toml" ]; then
    printf 'error: handoff backlog configuration is a symlink at %s/.tasks.toml\n' "$1" >&2
    return 1
  fi
  if ! fm_backlog_config_present "$1" "$1"; then
    printf 'error: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 1
  fi
}

fm_fresh_wake_lock_is_local() {  # <lock-path>
  local lock=$1 owner
  if [ ! -L "$lock" ]; then
    [ ! -e "$lock" ] || [ -d "$lock" ]
    return $?
  fi
  owner=$(fm_lock_link_owner "$lock") || return 1
  case "$owner" in
    "$lock".owner.[a-zA-Z0-9][a-zA-Z0-9][a-zA-Z0-9][a-zA-Z0-9][a-zA-Z0-9][a-zA-Z0-9])
      [ ! -L "$owner" ] && { [ ! -e "$owner" ] || [ -d "$owner" ]; } ;;
    *) return 1 ;;
  esac
}

fm_fresh_handoff_snapshot() {  # <state> <data> <backlog-backend>; no wake acknowledgement
  local state=$1 data=$2 backend=$3 meta id endpoint host worker_state status decisions rows rc=0
  local queue="$1/.wake-queue" queue_lock="$1/.wake-queue.lock" queue_timeout=${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}
  printf '\n## Backlog and holds\n\n' || return 1
  if [ "$backend" != markdown ]; then
    # shellcheck disable=SC2031 # The launch-identity probe sources backend defaults in its own subshell.
    fm_fresh_backlog_config_safe "$FM_HOME" || return 1
    printf 'Source: %s backlog via fm-tasks-axi.sh\n\n' "$backend" || return 1
    rows=$(TASKS_AXI_BACKEND="$backend" fm_run_timed 15 "$SCRIPT_DIR/fm-tasks-axi.sh" list --limit 100000 \
      --fields blocked_by,hold_reason,hold_until,held,hold_kind) || return 1
    printf '%s\n' "$rows" | awk -F, '
      /^tasks\[[0-9]+\]\{/ { sub(/^tasks\[[0-9]+\]/, "Fields "); print }
      /^  [A-Za-z0-9._-]+,/ {
        open = $2 != "done" && ($NF == "captain" || $(NF-1) == "yes")
        if ($2 == "in_flight" || open) print
        if (open) {
          owner = $NF
          if (owner == "-" || owner == "\"-\"") owner = "unspecified"
          reason = ""
          if (match($0, /,("(\\.|[^"\\])*"|[^",]*),[^,]*,(yes|no),[^,]+$/)) {
            reason = substr($0, RSTART + 1, RLENGTH - 1)
            sub(/,[^,]*,(yes|no),[^,]+$/, "", reason)
          }
          printf "    Hold owner: %s. Reason: %s\n", owner, reason
        }
      }' || return 1
  elif [ -e "$data/backlog.md" ] || [ -L "$data/backlog.md" ]; then
    if ! fm_backlog_record_present "$data/backlog.md" "backlog file" "$data"; then
      printf 'error: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
      return 1
    fi
    printf 'Source: %s\n\n' "$data/backlog.md" || return 1
    awk -v today="$(date +%F)" '
      /^##[[:space:]]+In flight[[:space:]]*$/ { section="in_flight"; next }
      /^##[[:space:]]+Queued[[:space:]]*$/ { section="queued"; next }
      /^##[[:space:]]+/ { section=""; next }
      section && /^[-*][[:space:]]+(\[ \]|\*\*[^*]+\*\*)[[:space:]]/ {
        until_date=""
        if (match($0, /\(hold-until:[[:space:]]*[0-9-]+\)/)) {
          until_date=substr($0, RSTART, RLENGTH)
          sub(/^\(hold-until:[[:space:]]*/, "", until_date)
          sub(/\)$/, "", until_date)
        }
        owner="unspecified"
        if (match($0, /\(hold-kind:[[:space:]]*[^)]+\)/)) {
          owner=substr($0, RSTART, RLENGTH)
          sub(/^\(hold-kind:[[:space:]]*/, "", owner)
          sub(/\)$/, "", owner)
        }
        reason=""
        if (match($0, /\(hold:[[:space:]]*[^)]+\)/)) {
          reason=substr($0, RSTART, RLENGTH)
          sub(/^\(hold:[[:space:]]*/, "", reason)
          sub(/\)$/, "", reason)
        }
        open = owner == "captain" || (reason != "" && (until_date == "" || until_date > today))
        if (section == "in_flight" || open) print
        if (open) printf "  Hold owner: %s. Reason: %s\n", owner, reason
      }' "$data/backlog.md" || return 1
  else
    printf 'Backlog absent at %s.\n' "$data/backlog.md" || return 1
  fi
  printf '\n## In-flight workers and recorded panes\n' || return 1
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}; id=${id%.meta}
    endpoint=$(fm_backend_target_of_meta "$meta") || endpoint=''
    host=$(fm_meta_get "$meta" remote_host)
    worker_state=$(fm_meta_get "$meta" state)
    printf '\n### %s\n\nSource: %s\n' "$id" "$meta" || return 1
    if [ -n "$endpoint" ]; then
      printf 'Endpoint: %s %s%s\n' "$(fm_backend_of_meta "$meta")" "${host:+$host }" "$endpoint" || return 1
    fi
    if [ -n "$worker_state" ]; then printf 'State: %s\n' "$worker_state" || return 1; fi
    for status in "$state/$id.status" "$data/$id/report.md"; do
      if [ -f "$status" ] && [ ! -L "$status" ]; then printf 'Evidence: %s\n' "$status" || return 1; fi
    done
  done
  printf '\n## Open decision events\n' || return 1
  for status in "$state"/*.status; do
    [ -f "$status" ] && [ ! -L "$status" ] || continue
    printf '\n### %s (wake-event history)\n\n' "$status" || return 1
    decisions=$(status_open_decisions "$status") || return 1
    if [ -n "$decisions" ]; then printf '%s\n' "$decisions" || return 1; fi
  done
  printf '\n## Unacknowledged wakes\n\nSource: %s\n\n' "$queue" || return 1
  case "$queue_timeout" in ''|*[!0-9]*|0) queue_timeout=10 ;; esac
  if ! fm_fresh_wake_lock_is_local "$queue_lock" || ! fm_fresh_wake_lock_is_local "$queue_lock.steal"; then
    printf 'error: unsafe wake queue mutex at %s\n' "$queue_lock" >&2
    return 1
  fi
  if ! fm_lock_acquire_wait_bounded "$queue_lock" "$queue_timeout"; then
    printf 'error: cannot snapshot the wake queue within %ss\n' "$queue_timeout" >&2
    return 1
  fi
  if [ -L "$queue" ] || { [ -e "$queue" ] && [ ! -f "$queue" ]; }; then
    printf 'error: unsafe wake queue at %s\n' "$queue" >&2
    rc=1
  elif [ -f "$queue" ]; then
    cat "$queue" || rc=$?
  else
    printf 'Wake queue absent.\n' || rc=$?
  fi
  fm_lock_release "$queue_lock"
  return "$rc"
}
