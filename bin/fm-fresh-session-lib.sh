#!/usr/bin/env bash
# Claude primary brief handoff. The launcher owns preparation and submission;
# fm-lock.sh arbitrates the pending handoff under its ordinary acquire mutex.
# The private receipt is four lines: predecessor PID, verified start token,
# brief ID, and absolute immutable note path. A receipt reserves the next claim
# while state/.lock still names that owner. Fall back to the PID when the
# sidecar cannot describe it, including between the writer's two renames.
# The note path serves as a per-launch binding in FM_FRESH_SESSION_NOTE.

fm_fresh_session_enabled() {
  [ -f "$1/fresh-session-per-brief" ] && [ ! -L "$1/fresh-session-per-brief" ]
}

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
  case "$FM_FRESH_PREDECESSOR_START" in proc:?*|lstart:?*) ;; *) return 2 ;; esac
  fm_fresh_brief_id_valid "$FM_FRESH_BRIEF" || return 2
  case "$FM_FRESH_NOTE" in *$'\r'*|*$'\t'*) return 2 ;; /*.md) ;; *) return 2 ;; esac
}

fm_fresh_note_available() {
  [ -f "$FM_FRESH_NOTE" ] && [ ! -L "$FM_FRESH_NOTE" ] && [ -r "$FM_FRESH_NOTE" ]
}

fm_fresh_session_pending() {  # <lock-pid> <lock-start>
  [ "$FM_FRESH_PREDECESSOR" = "$1" ] || return 1
  case "$2" in ''|invalid|"$FM_FRESH_PREDECESSOR_START") return 0 ;; esac
  return 1
}

fm_fresh_session_check_claim() {  # <state> <lock-pid> <lock-start> <claimant-pid> <claimant-start>
  local rc=0 current
  fm_fresh_session_read "$1" || rc=$?
  case "$rc" in
    1) return 0 ;;
    2) echo "error: brief handoff receipt is unreadable; operate read-only until resolved" >&2; return 1 ;;
  esac
  if ! fm_fresh_session_pending "$2" "$3"; then
    if [ "${FM_FRESH_SESSION_NOTE:-}" = "$FM_FRESH_NOTE" ]; then
      echo "error: this brief handoff was already claimed" >&2
      return 1
    fi
    return 0
  fi
  if [ "${FM_FRESH_SESSION_NOTE:-}" != "$FM_FRESH_NOTE" ] || ! fm_fresh_note_available; then
    echo "error: the next session lock claim is reserved for brief $FM_FRESH_BRIEF" >&2
    return 1
  fi
  if [ -z "$5" ] || ! fm_claude_pid_alive "$4"; then
    echo "error: brief handoff requires a new verified Claude session" >&2
    return 1
  fi
  # A different start time is only positive evidence of PID reuse when it can
  # be read. Refuse on ambiguous liveness instead of displacing a live owner.
  if kill -0 "$2" 2>/dev/null; then
    current=$(fm_pid_start_time "$2") || current=''
    if [ -z "$current" ] || [ "$current" = "$FM_FRESH_PREDECESSOR_START" ]; then
      echo "error: the outgoing brief session still holds the lock" >&2
      return 1
    fi
  fi
}

fm_fresh_checkpoint_render() {  # <durable checkpoint JSON>
  jq -ers '
    def text: type == "string" and test("[^[:space:]]");
    def text_list: type == "array" and all(.[]; text);
    def timestamp:
      . as $at | type == "string" and (try ((fromdateiso8601 | todateiso8601) == $at) catch false);
    if length != 1 then error("expected one checkpoint object") else .[0] end
    | if type != "object" or
         (all(.goal, .current_state, .next_step; text) | not) or
         (all(.evidence_paths, .fences; text_list) | not) or
         (.decisions | type != "array" or
           (all(.[]; type == "object" and (.at | timestamp) and (.decision | text)) | not))
      then error("checkpoint requires goal, current_state, next_step, evidence_paths, fences and timestamped decisions")
      else
        "## Goal\n\n\(.goal)\n",
        "## Current state\n\n\(.current_state)\n",
        "## Evidence paths\n", (.evidence_paths[] | "- " + .),
        "\n## Next exact step\n\n\(.next_step)\n",
        "## Fences\n", (.fences[] | "- " + .),
        "\n## Recorded captain decisions (UTC)\n",
        (.decisions[] | "- \(.at) \(.decision)")
      end
  ' -- "$1"
}

fm_fresh_handoff_snapshot() {  # <state> <data> <backlog-backend>; no wake acknowledgement
  local state=$1 data=$2 backend=$3 meta status decisions
  printf '\n## Backlog and holds\n\n'
  if [ "$backend" != markdown ]; then
    printf 'Source: %s backlog via fm-tasks-axi.sh\n\n' "$backend"
    fm_run_timed 15 "$SCRIPT_DIR/fm-tasks-axi.sh" list --state in_flight --fields blocked_by,hold_kind,hold_reason || return 1
    fm_run_timed 15 "$SCRIPT_DIR/fm-tasks-axi.sh" list --state held --fields blocked_by,hold_kind,hold_reason || return 1
  elif [ -f "$data/backlog.md" ]; then
    printf 'Source: %s\n\n' "$data/backlog.md"
    # Keep the source rows verbatim, including hold owner/kind and dependencies.
    awk '/^##[[:space:]]+(In flight|Queued)[[:space:]]*$/ { active=1; print; next }
         /^##[[:space:]]+/ { active=0 } active && /^[-*][[:space:]]+/ { print }' "$data/backlog.md" || return 1
  else
    printf 'Backlog absent at %s.\n' "$data/backlog.md"
  fi
  printf '\n## In-flight workers and recorded panes\n'
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    printf '\n### %s\n\n' "$meta"
    cat "$meta" || return 1
  done
  printf '\n## Status tails and open decisions\n'
  for status in "$state"/*.status; do
    [ -f "$status" ] && [ ! -L "$status" ] || continue
    printf '\n### %s (wake-event history)\n\n' "$status"
    tail -n 8 "$status" || return 1
    decisions=$(status_open_decisions "$status") || return 1
    if [ -n "$decisions" ]; then printf '\nOpen decision events:\n%s\n' "$decisions"; fi
  done
  printf '\n## Unacknowledged wakes\n\nSource: %s\n\n' "$state/.wake-queue"
  if [ -f "$state/.wake-queue" ]; then
    cat "$state/.wake-queue" || return 1
  else
    printf 'Wake queue absent.\n'
  fi
}
