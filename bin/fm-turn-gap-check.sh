#!/usr/bin/env bash
# Notify-only alert for a Claude primary turn that has run past a grace period
# with no watcher.
#
# On a Claude primary the Stop asyncRewake hook (bin/fm-claude-stop-autoarm.sh)
# keeps the watcher alive only BETWEEN turns: an actionable close exits the
# watcher and rewakes the session, and the successor is armed at the next Stop
# (docs/watcher-continuity.md "Actionable wake ordering"). While that rewake
# turn runs, nothing notices new work until it ends. This hook does not change
# that design and never starts, detaches, or replaces a watcher. It only makes a
# long blind turn visible.
#
# Registered in tracked .claude/settings.json twice:
#   PreToolUse (matcher .*)  bin/fm-turn-gap-check.sh
#       Evaluates the gap on every tool call of the turn. When every condition
#       below holds, it appends one line to state/.watch-triage.log (through
#       fm_triage_log_append in bin/fm-wake-lib.sh) and prints one Claude
#       {"systemMessage": ...} object on stdout, which Claude shows the operator
#       without denying the tool call. Exit status is always 0.
#   Stop                     bin/fm-turn-gap-check.sh --stop
#       Records the turn end in state/.claude-turn-ended and clears the
#       once-per-turn marker. Silent, exit 0.
#
# The alert fires when ALL of these hold:
#   - this is a genuine primary home (fm_primary_scope_matches) and the payload
#     is not a foreign host's duplicate of the Claude settings;
#   - away mode (state/.afk) is inactive;
#   - the auto-arm ledger state/.claude-autoarm-epoch records outcome=rewake,
#     bound to the live current session-lock owner, so the watcher that
#     delivered it has closed and the next arm waits for a Stop;
#   - no Stop has been recorded since that rewake (state/.claude-turn-ended is
#     not newer than its updated_at) and no watcher beacon is newer either;
#   - no live identity-matched watcher holds state/.watch.lock (an absent,
#     pid-less, dead, or identity-mismatched lock all count as no watcher);
#   - the home still needs supervision (fm_supervision_status);
#   - at least the grace period has passed since that rewake.
# It fires at most once per rewake generation: state/.claude-turn-gap-alerted
# records the generation already reported. A Stop clears it, and a returning
# watcher starts a new generation, so a later gap alerts again.
#
# It never claims, drains, acknowledges, or writes the wake queue, the captain
# inbox, task inboxes, status logs, or the auto-arm ledger; its only writes are
# the triage line, the marker, and the turn-end stamp.
#
# Limitation: a turn spent inside one long tool call is reported at its next
# tool call or not at all, because PreToolUse is the only in-turn observer.
#
# Environment:
#   FM_TURN_GAP_GRACE  seconds after the rewake before alerting; default 600.
#                      Zero or non-numeric uses the default.
#   FM_HOME, FM_STATE_OVERRIDE, FM_ROOT_OVERRIDE  as for the other hooks.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
WATCH="$SCRIPT_DIR/fm-watch.sh"

GAP_GRACE=${FM_TURN_GAP_GRACE:-600}
case "$GAP_GRACE" in ''|*[!0-9]*|0) GAP_GRACE=600 ;; esac

EPOCH="$STATE/.claude-autoarm-epoch"
TURN_ENDED="$STATE/.claude-turn-ended"
ALERTED="$STATE/.claude-turn-gap-alerted"

MODE=check
case "${1:-}" in
  '') ;;
  --stop) MODE=stop ;;
  *) echo "usage: $(basename "$0") [--stop]" >&2; exit 2 ;;
esac

PAYLOAD=$(cat 2>/dev/null || true)

# Cheap fast path on every tool call: no ledger, or no rewake, means nothing to
# check. Only the first ledger line is read here.
if [ "$MODE" = check ]; then
  [ -r "$EPOCH" ] || exit 0
  IFS= read -r ledger_line < "$EPOCH" 2>/dev/null || exit 0
  case " $ledger_line " in
    *" outcome=rewake "*) ;;
    *) exit 0 ;;
  esac
  fast_at=${ledger_line##*updated_at=}
  fast_at=${fast_at%% *}
  case "$fast_at" in ''|*[!0-9]*) exit 0 ;; esac
  [ $(( ${EPOCHSECONDS:-$(date +%s)} - fast_at )) -ge "$GAP_GRACE" ] || exit 0
  [ "$TURN_ENDED" -nt "$EPOCH" ] && exit 0
  [ "$STATE/.last-watcher-beat" -nt "$EPOCH" ] && exit 0
fi

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0

if [ "$MODE" = stop ]; then
  touch "$TURN_ENDED" 2>/dev/null || true
  rm -f "$ALERTED" 2>/dev/null || true
  exit 0
fi

[ -e "$STATE/.afk" ] && exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"

fm_autoarm_ledger_read "$STATE" || exit 0
[ "$FM_AUTOARM_OUTCOME" = rewake ] || exit 0
rewake_at=$(_fm_autoarm_epoch_field "$EPOCH" updated_at 2>/dev/null) || exit 0
case "$rewake_at" in ''|*[!0-9]*) exit 0 ;; esac

# Bound to the live session that owns this home.
fm_session_lock_read "$STATE/.lock" || exit 0
lock_pid=$FM_SESSION_LOCK_PID
fm_session_lock_start_matches "$lock_pid" "$FM_SESSION_LOCK_START" || exit 0
fm_pid_alive "$lock_pid" || exit 0
[ -n "$FM_AUTOARM_SESSION" ] && [ "$FM_AUTOARM_SESSION" = "$lock_pid" ] || exit 0

# Still the same turn, and no watcher cycle has begun since the rewake.
if ended_at=$(fm_path_mtime "$TURN_ENDED"); then
  [ "$ended_at" -gt "$rewake_at" ] && exit 0
fi
if beat_at=$(fm_path_mtime "$STATE/.last-watcher-beat"); then
  [ "$beat_at" -gt "$rewake_at" ] && exit 0
fi

# No live main-home watcher holds the lock.
if ! fm_watcher_lock_unheld "$STATE"; then
  watcher_pid=$(cat "$STATE/.watch.lock/pid" 2>/dev/null || true)
  if fm_pid_alive "$watcher_pid" \
    && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$watcher_pid" "$FM_HOME"; then
    exit 0
  fi
fi

now=$(date +%s)
gap=$((now - rewake_at))
[ "$gap" -ge "$GAP_GRACE" ] || exit 0

marker="epoch=$FM_AUTOARM_GEN updated_at=$rewake_at"
[ "$(cat "$ALERTED" 2>/dev/null || true)" = "$marker" ] && exit 0

fm_supervision_status "$STATE"
[ "$FM_SUP_NEEDED" = true ] || exit 0

# Claim the generation before speaking so concurrent tool calls alert once.
tmp="$ALERTED.tmp.$$"
printf '%s\n' "$marker" > "$tmp" 2>/dev/null || { rm -f "$tmp"; exit 0; }
if ! ln "$tmp" "$ALERTED" 2>/dev/null; then
  rm -f "$tmp" 2>/dev/null || true
  [ "$(cat "$ALERTED" 2>/dev/null || true)" = "$marker" ] && exit 0
  # A stale marker from an earlier generation: replace it and continue.
  printf '%s\n' "$marker" > "$tmp" 2>/dev/null || { rm -f "$tmp"; exit 0; }
  mv -f "$tmp" "$ALERTED" 2>/dev/null || { rm -f "$tmp"; exit 0; }
else
  rm -f "$tmp" 2>/dev/null || true
fi

minutes=$((gap / 60))
pending=""
[ "$FM_SUP_QUEUE_PENDING" = true ] && pending=" Queued wakes are already waiting."
fm_triage_log_append "$STATE/.watch-triage.log" \
  "turn-gap: Claude turn running ${gap}s since rewake epoch $FM_AUTOARM_GEN with no live watcher holding the lock (grace ${GAP_GRACE}s, in-flight $FM_SUP_IN_FLIGHT, queue-pending $FM_SUP_QUEUE_PENDING)"

msg="Firstmate notice: this turn has run about ${minutes} minutes since the last wake with no watcher running, so new work will not be noticed until the turn ends.${pending} Nothing was claimed or changed; end the turn when practical so monitoring resumes."
if command -v jq >/dev/null 2>&1; then
  jq -cn --arg m "$msg" '{systemMessage: $m}'
else
  printf '{"systemMessage":"%s"}\n' "$msg"
fi
exit 0
