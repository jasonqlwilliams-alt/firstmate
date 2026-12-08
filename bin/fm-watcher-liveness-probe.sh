#!/usr/bin/env bash
# Read the Herdr prompt state for a checked home.
# Usage: fm-watcher-liveness-probe.sh <home> [--check-endpoint]
# The regular probe prints an opaque identity when blocked and is silent
# otherwise. --check-endpoint checks the binding and warns about stale launch
# receipts without reading prompt state. Either form exits 1 if unavailable.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
unset FM_ROOT FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE STATE
FM_HOME=$(cd -- "${1:?checked home required}" && pwd -P) || exit 1
export FM_HOME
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
      [ -n "$pane" ] && fm_backend_herdr_terminal_id_valid "$terminal" || continue
      fm_primary_herdr_pid_in_pane "$session" "$pane" "$FM_SESSION_LOCK_PID" || continue
      [ -z "$found" ] || return 1
      found=$(printf '%s\t%s\t%s' "$session" "$pane" "$terminal")
    done <<< "$panes"
  done <<< "$sessions"
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

endpoint=''
if fm_session_lock_read "$FM_HOME/state/.lock" && [ -n "$FM_SESSION_LOCK_START" ] &&
  [ "$FM_SESSION_LOCK_KIND" != startup ] &&
  fm_session_owner_liveness "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_START"; then
  endpoint=$(lock_endpoint) || endpoint=''
fi
if [ -z "$endpoint" ] || [ "${2:-}" = --check-endpoint ]; then
  receipt="$FM_HOME/state/.primary-start"
  receipt_session='' receipt_pane='' receipt_terminal=''
  if [ -f "$receipt" ] && [ ! -L "$receipt" ] &&
    [ "$(fm_backend_meta_exact_value "$receipt" home)" = "$FM_HOME" ]; then
    case "$(fm_backend_meta_exact_value "$receipt" phase)" in
      detecting|launched)
        receipt_session=$(fm_backend_meta_exact_value "$receipt" session) || receipt_session=''
        receipt_pane=$(fm_backend_meta_exact_value "$receipt" pane) || receipt_pane=''
        receipt_terminal=$(fm_backend_meta_exact_value "$receipt" terminal) || receipt_terminal=''
        case "$receipt_session" in *[!A-Za-z0-9_-]*) receipt_session='' ;; esac
        ;;
    esac
  fi
fi
if [ -z "$endpoint" ] && [ -n "$receipt_session" ]; then
  client=$(fm_meta_get "$receipt" herdr_bin)
  if fm_primary_herdr_path_valid "$client"; then
    export FM_BACKEND_HERDR_BIN="$client" FM_BACKEND_HERDR_CLIENT_SESSION="$receipt_session"
  fi
fi

if [ -n "$endpoint" ]; then
  IFS=$'\t' read -r session pane terminal <<< "$endpoint"
elif [ -n "$receipt_session" ] && [ -n "$receipt_pane" ] &&
  fm_primary_herdr_pane_matches "$receipt_session" "$receipt_pane" \
    "$(fm_backend_meta_exact_value "$receipt" workspace)" "$receipt_terminal" "$FM_HOME" &&
  [ "$(fm_backend_herdr_pane_process_state_sample "$receipt_session" "$receipt_pane")" = agent ]; then
  session=$receipt_session pane=$receipt_pane terminal=$receipt_terminal
else
  if [ "${2:-}" = --check-endpoint ]; then
    printf 'WARNING: primary launch receipt is stale or missing. Prompt check unavailable.\n' >&2
  fi
  exit 1
fi

if [ "${2:-}" = --check-endpoint ]; then
  if [ "$session:$pane:$terminal" != "$receipt_session:$receipt_pane:$receipt_terminal" ]; then
    printf 'WARNING: primary launch receipt is stale or missing. Prompt check follows the live lock holder.\n' >&2
  fi
  exit 0
fi

status=$(FM_BACKEND_HERDR_SPAWN_TARGET="$session:$pane" FM_BACKEND_HERDR_SPAWN_TERMINAL="$terminal" \
  fm_backend_herdr_agent_status_raw "$session" "$pane") || exit 1
case "$status" in
  blocked)
    printf '%s\n' "$session" "$terminal" "${FM_SESSION_LOCK_PID:-}" "${FM_SESSION_LOCK_START:-}" \
      "${FM_SESSION_LOCK_GENERATION:-}" | fm_session_owner_hash ;;
  idle|working|done) exit 0 ;;
  *) exit 1 ;;
esac
