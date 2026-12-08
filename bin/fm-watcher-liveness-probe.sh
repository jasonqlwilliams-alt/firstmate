#!/usr/bin/env bash
# Read the Herdr prompt state for a checked home.
# Usage: fm-watcher-liveness-probe.sh <home>
# Prints an opaque identity when blocked, is silent otherwise, and exits 1
# when prompt state is unavailable.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
unset FM_ROOT FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE STATE
checked_home=$(cd -- "${1:?checked home required}" && pwd -P) || exit 1
export FM_HOME="$checked_home"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-fresh-session-lib.sh
. "$SCRIPT_DIR/fm-fresh-session-lib.sh"
fm_backend_source herdr || exit 1

lock_endpoint() {
  local sessions inventory session panes pane terminal found=''
  inventory=$(fm_backend_herdr_cli default session list --json) || return 1
  sessions=$(jq -r '.sessions[]? | select(.running == true) | .name | strings |
    select(test("^[A-Za-z0-9_-]+$"))' <<< "$inventory") || return 1
  while IFS= read -r session; do
    [ -n "$session" ] || continue
    inventory=$(fm_backend_herdr_cli "$session" pane list) || continue
    panes=$(jq -r '.result.panes[]? | select(.pane_id and .terminal_id) |
      [.pane_id, .terminal_id] | @tsv' <<< "$inventory") || continue
    while IFS=$'\t' read -r pane terminal; do
      [ -n "$pane" ] || continue
      fm_backend_herdr_terminal_id_valid "$terminal" || continue
      fm_primary_herdr_pid_in_pane "$session" "$pane" "$owner_pid" || continue
      [ -z "$found" ] || return 1
      found=$(printf '%s\t%s\t%s' "$session" "$pane" "$terminal")
    done <<< "$panes"
  done <<< "$sessions"
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

verified_owner() {
  fm_session_lock_read "$checked_home/state/.lock" && [ -n "$FM_SESSION_LOCK_START" ] &&
    [ "$FM_SESSION_LOCK_KIND" != startup ] &&
    fm_session_owner_liveness "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_START" || return 1
  printf '%s\t%s\t%s' "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_START" "$FM_SESSION_LOCK_GENERATION"
}

owner=$(verified_owner) || exit 1
owner_pid=${owner%%$'\t'*}
if endpoint=$(lock_endpoint); then
  IFS=$'\t' read -r session pane terminal <<< "$endpoint"
else
  receipt="$checked_home/state/.primary-start"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] &&
    [ "$(fm_backend_meta_exact_value "$receipt" home)" = "$checked_home" ] || exit 1
  case "$(fm_backend_meta_exact_value "$receipt" phase)" in detecting|launched) ;; *) exit 1 ;; esac
  session=$(fm_backend_meta_exact_value "$receipt" session) || exit 1
  case "$session" in *[!A-Za-z0-9_-]*) exit 1 ;; esac
  pane=$(fm_backend_meta_exact_value "$receipt" pane) || exit 1
  terminal=$(fm_backend_meta_exact_value "$receipt" terminal) || exit 1
  client=$(fm_meta_get "$receipt" herdr_bin)
  if fm_primary_herdr_path_valid "$client"; then
    export FM_BACKEND_HERDR_BIN="$client" FM_BACKEND_HERDR_CLIENT_SESSION="$session"
  fi
  fm_primary_herdr_pane_matches "$session" "$pane" \
    "$(fm_backend_meta_exact_value "$receipt" workspace)" "$terminal" "$checked_home" &&
    fm_primary_herdr_pid_in_pane "$session" "$pane" "$owner_pid" || exit 1
fi

[ "$(verified_owner)" = "$owner" ] || exit 1
status=$(FM_BACKEND_HERDR_SPAWN_TARGET="$session:$pane" FM_BACKEND_HERDR_SPAWN_TERMINAL="$terminal" \
  fm_backend_herdr_agent_status_raw "$session" "$pane") || exit 1
[ "$(verified_owner)" = "$owner" ] || exit 1
case "$status" in
  blocked)
    printf '%s\n' "$session" "$terminal" "$owner" | fm_session_owner_hash ;;
  idle|working|done) exit 0 ;;
  *) exit 1 ;;
esac
