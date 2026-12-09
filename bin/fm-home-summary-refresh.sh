#!/usr/bin/env bash
# fm-home-summary-refresh.sh - publish this home's structured summary ledger.
#
# Usage: fm-home-summary-refresh.sh [--best-effort]
#
# The published state/home-summary.json is the exact
# `fm-fleet-snapshot.sh --secondmate-home-summary` document for this FM_HOME.
# Its schema remains `fm-secondmate-home-summary.v1`, declares the current hold
# classifier contract, and includes both the existing generated timestamp and
# generated_epoch for freshness arithmetic.
#
# Publication is atomic: the producer writes and validates a unique mode-0600
# temporary file on the state directory's filesystem, then renames it over the
# ledger. After a failed, interrupted, or killed refresh, the ledger path holds
# either the prior complete document or the new complete document, never torn output.
# A home-local refresh lock serializes concurrent triggers so an older in-flight
# summary cannot overwrite one computed after a later status change.
# FM_HOME_SUMMARY_TIMEOUT sets the worker deadline (default 60 seconds),
# including lock acquisition, the orphan sweep, production, validation, and
# atomic publication.
# A nonzero worker exit triggers a separate cleanup attempt with a 10-second
# deadline. The cleanup first tries to remove the run's publication and
# diagnostic files, even if the worker's traps could not run. It then tries to
# acquire the lock without waiting so it can sweep orphans.
# Both orphan sweeps run only while holding the refresh lock. They target
# zero-byte regular .home-summary.* and .home-summary-error.* files directly in
# state/ and refresh-lock owner directories judged stale by the lock library.
# See tests/fm-home-summary-refresh.test.sh for deadline and recovery coverage.
#
# With --best-effort, a failure is appended to the bounded home-local
# state/.home-summary-refresh.log when available, with stderr as the bounded
# fallback, and the command exits zero. Watcher, spawn, and teardown use that
# mode so this side-band publication can never change their result. Without it,
# failures are printed and returned to the direct caller for diagnostics.
# Deferred startup captures those diagnostics in its durable report and keeps
# publication failure separate from the blocking digest result.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
LEDGER="$STATE/home-summary.json"
ERROR_LOG="$STATE/.home-summary-refresh.log"
REFRESH_LOCK="$STATE/.home-summary-refresh.lock"
ERROR_LOG_MAX_BYTES=${FM_HOME_SUMMARY_ERROR_LOG_MAX_BYTES:-65536}
HOME_SUMMARY_TIMEOUT=${FM_HOME_SUMMARY_TIMEOUT:-60}
HOME_SUMMARY_IF_IDLE=${FM_HOME_SUMMARY_IF_IDLE:-0}
BEST_EFFORT=0
HOME_SUMMARY_MODE=parent
HOME_SUMMARY_ERROR=
HOME_SUMMARY_FAILURE_STAMP=
HOME_SUMMARY_TMP=
HOME_SUMMARY_ERR_TMP=
HOME_SUMMARY_LOCK_HELD=0

# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  '') ;;
  --best-effort) BEST_EFFORT=1 ;;
  --_worker)
    HOME_SUMMARY_MODE=worker
    BEST_EFFORT=${FM_HOME_SUMMARY_WORKER_BEST_EFFORT:-0}
    ;;
  --_sweep-orphans) HOME_SUMMARY_MODE=sweep-orphans ;;
  --_log-failure) HOME_SUMMARY_MODE=log-failure ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
case "$ERROR_LOG_MAX_BYTES" in
  ''|*[!0-9]*|0) ERROR_LOG_MAX_BYTES=65536 ;;
esac
case "$HOME_SUMMARY_TIMEOUT" in
  ''|*[!0-9]*|0) HOME_SUMMARY_TIMEOUT=60 ;;
esac
case "$HOME_SUMMARY_IF_IDLE" in
  0|1) ;;
  *) HOME_SUMMARY_IF_IDLE=0 ;;
esac

if [ "$HOME_SUMMARY_MODE" = sweep-orphans ]; then
  FM_WAKE_NO_MKDIR=1
fi
if [ "$HOME_SUMMARY_MODE" != parent ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
fi

if [ "$HOME_SUMMARY_MODE" = parent ]; then
  # Live parents have distinct PIDs. Randomness also separates attempts across
  # PID reuse, including leftovers from a terminated parent.
  run_id="$$.$RANDOM.$RANDOM"
elif [ "$HOME_SUMMARY_MODE" != log-failure ]; then
  run_id=${2:-}
  case "$run_id" in
    ''|*[!0-9.]*) exit 2 ;;
  esac
  publication_path="$STATE/.home-summary.json.$run_id"
  diagnostic_path="$STATE/.home-summary-error.$run_id"
fi

home_summary_sweep_orphans() {
  local path pid
  while IFS= read -r -d '' path; do
    [[ ! -L "$path" && -d "$path" ]] || continue
    [ "${path##*/}" != "${FM_LOCK_OWNER_DIR##*/}" ] || continue
    # A waiter can create its directory before it writes its PID. Use the
    # lock library's stale-age check and require the observed PID to match.
    pid=$(cat "$path/pid" 2>/dev/null || true)
    if fm_lock_recheck_stale_owner "$path" "" "$pid" same-owner; then
      fm_lock_discard_owner "$path"
    fi
  done < <(find "$STATE/." -maxdepth 1 \
    \( -type f \( -name '.home-summary.*' -o -name '.home-summary-error.*' \) \
      -size 0 -exec rm -f -- {} + \) -o \
    \( -type d -name "${REFRESH_LOCK##*/}.owner.*" -print0 \))
}

# shellcheck disable=SC2329 # Invoked by the signal and EXIT traps below.
home_summary_cleanup() {
  [ -z "$HOME_SUMMARY_TMP" ] || rm -f -- "$HOME_SUMMARY_TMP" 2>/dev/null || true
  [ -z "$HOME_SUMMARY_ERR_TMP" ] || rm -f -- "$HOME_SUMMARY_ERR_TMP" 2>/dev/null || true
  if [ "$HOME_SUMMARY_LOCK_HELD" -eq 1 ]; then
    fm_lock_release "$REFRESH_LOCK" || true
    HOME_SUMMARY_LOCK_HELD=0
  fi
}

home_summary_fail() {
  HOME_SUMMARY_ERROR=$1
  return 1
}

home_summary_refresh_once() {
  local producer_rc producer_error
  if ! mkdir -p "$STATE" 2>/dev/null; then
    home_summary_fail "state directory is unavailable: $STATE"
    return 1
  fi
  trap home_summary_cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [ "$HOME_SUMMARY_IF_IDLE" -eq 1 ]; then
    fm_lock_try_acquire "$REFRESH_LOCK" || return 0
  else
    fm_lock_acquire_wait "$REFRESH_LOCK"
  fi
  HOME_SUMMARY_LOCK_HELD=1
  home_summary_sweep_orphans >/dev/null 2>&1 || true
  # Create both files under the lock so an orphan sweep cannot see a live
  # refresh's empty files. Noclobber retains exclusive creation.
  (umask 077; set -C; : > "$publication_path") || {
    home_summary_fail "could not create an atomic publication file in $STATE"
    return 1
  }
  HOME_SUMMARY_TMP=$publication_path
  (umask 077; set -C; : > "$diagnostic_path") || {
    home_summary_fail "could not create a producer diagnostic file in $STATE"
    return 1
  }
  HOME_SUMMARY_ERR_TMP=$diagnostic_path

  if env \
    FM_ROOT_OVERRIDE="$FM_ROOT" \
    FM_HOME="$FM_HOME" \
    FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$PROJECTS" \
    "$SCRIPT_DIR/fm-fleet-snapshot.sh" --secondmate-home-summary \
      > "$HOME_SUMMARY_TMP" 2> "$HOME_SUMMARY_ERR_TMP"; then
    producer_rc=0
  else
    producer_rc=$?
  fi
  if [ "$producer_rc" -ne 0 ]; then
    producer_error=$(tail -n 1 "$HOME_SUMMARY_ERR_TMP" 2>/dev/null \
      | tr '\t\r\n' '   ' | cut -c1-500)
    if [ -n "$producer_error" ]; then
      home_summary_fail "summary producer failed with exit $producer_rc: $producer_error"
    else
      home_summary_fail "summary producer failed with exit $producer_rc"
    fi
    return 1
  fi
  rm -f -- "$HOME_SUMMARY_ERR_TMP"
  HOME_SUMMARY_ERR_TMP=
  if ! jq -e --arg home "$FM_HOME" '
    .schema == "fm-secondmate-home-summary.v1"
    and .hold_classifier_schema == "fm-captain-hold-buckets.v1"
    and .home == $home
    and (.generated | type) == "string"
    and (.generated | length) > 0
    and (.generated_epoch | type) == "number"
    and .generated_epoch >= 0
    and (.generated_epoch | floor) == .generated_epoch
    and (.valid | type) == "boolean"
    and (.state | type) == "string"
    and (.invalidity | type) == "object"
    and (.active_children | type) == "array"
    and (.decisions_open | type) == "array"
    and (.holds | type) == "array"
    and (.queued | type) == "array"
    and (.landed | type) == "array"
    and (.endpoints | type) == "array"
    and (.counts | type) == "object"
    and (.omitted | type) == "array"
  ' "$HOME_SUMMARY_TMP" >/dev/null 2>&1; then
    home_summary_fail "summary producer returned a malformed ledger document"
    return 1
  fi
  if ! chmod 600 "$HOME_SUMMARY_TMP" 2>/dev/null; then
    home_summary_fail "could not set the publication file mode"
    return 1
  fi
  if [ -n "${FM_BOOTSTRAP_NETWORK_LOCK_GEN:-}" ] && ! fm_session_network_worker_owns_claim "$STATE"; then
    home_summary_fail "startup network worker no longer holds the acquisition mutex"
    return 1
  fi
  if ! mv -f -- "$HOME_SUMMARY_TMP" "$LEDGER" 2>/dev/null; then
    home_summary_fail "atomic ledger replacement failed: $LEDGER"
    return 1
  fi
  HOME_SUMMARY_TMP=
  fm_lock_release "$REFRESH_LOCK"
  HOME_SUMMARY_LOCK_HELD=0
  trap - EXIT HUP INT TERM
  return 0
}

home_summary_log_failure() {
  local size stamp tmp
  stamp=$HOME_SUMMARY_FAILURE_STAMP
  [ -n "$stamp" ] || stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if ! printf '[%s] %s\n' "$stamp" "$HOME_SUMMARY_ERROR" >> "$ERROR_LOG" 2>/dev/null; then
    printf 'fm-home-summary-refresh: %s\n' "$HOME_SUMMARY_ERROR" >&2
    return 0
  fi
  size=$(wc -c < "$ERROR_LOG" 2>/dev/null | tr -d '[:space:]')
  case "$size" in
    ''|*[!0-9]*) return 0 ;;
  esac
  if [ "$size" -ge "$ERROR_LOG_MAX_BYTES" ]; then
    tmp="$ERROR_LOG.tmp.${BASHPID:-$$}"
    tail -n 200 "$ERROR_LOG" > "$tmp" 2>/dev/null \
      && mv -f -- "$tmp" "$ERROR_LOG" 2>/dev/null
    rm -f -- "$tmp" 2>/dev/null || true
  fi
}

if [ "$HOME_SUMMARY_MODE" = log-failure ]; then
  HOME_SUMMARY_ERROR=${FM_HOME_SUMMARY_PARENT_ERROR:-"refresh worker failed"}
  HOME_SUMMARY_FAILURE_STAMP=${FM_HOME_SUMMARY_PARENT_STAMP:-}
  home_summary_log_failure
  exit 0
fi

if [ "$HOME_SUMMARY_MODE" = sweep-orphans ]; then
  trap home_summary_cleanup EXIT
  trap 'exit 143' TERM
  rm -f -- "$publication_path" "$diagnostic_path" 2>/dev/null || true
  fm_lock_try_acquire "$REFRESH_LOCK" same-owner || exit 0
  HOME_SUMMARY_LOCK_HELD=1
  home_summary_sweep_orphans || true
  exit 0
fi

if [ "$HOME_SUMMARY_MODE" = parent ]; then
  attempt_stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || attempt_stamp=
  if fm_run_timed "$HOME_SUMMARY_TIMEOUT" env \
    FM_HOME_SUMMARY_WORKER_BEST_EFFORT="$BEST_EFFORT" \
    FM_HOME_SUMMARY_IF_IDLE="$HOME_SUMMARY_IF_IDLE" \
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --_worker "$run_id"; then
    exit 0
  else
    refresh_rc=$?
  fi
  # Allow time for stale-lock recovery to release its .steal lock under load.
  fm_run_timed 10 "$SCRIPT_DIR/fm-home-summary-refresh.sh" --_sweep-orphans "$run_id" \
    >/dev/null 2>&1 || true
  if [ "$BEST_EFFORT" -eq 1 ]; then
    if [ "$refresh_rc" -eq 124 ]; then
      parent_error="refresh exceeded its ${HOME_SUMMARY_TIMEOUT}-second deadline"
    else
      parent_error="refresh worker failed with exit $refresh_rc"
    fi
    fm_run_timed 2 env \
      FM_HOME_SUMMARY_PARENT_ERROR="$parent_error" \
      FM_HOME_SUMMARY_PARENT_STAMP="$attempt_stamp" \
      "$SCRIPT_DIR/fm-home-summary-refresh.sh" --_log-failure >/dev/null || true
    exit 0
  fi
  if [ "$refresh_rc" -eq 124 ]; then
    printf 'fm-home-summary-refresh: refresh exceeded its %s-second deadline\n' \
      "$HOME_SUMMARY_TIMEOUT" >&2
  fi
  exit "$refresh_rc"
fi

if home_summary_refresh_once; then
  exit 0
else
  refresh_rc=$?
fi
if [ "$BEST_EFFORT" -eq 1 ]; then
  home_summary_log_failure
  exit 0
fi
printf 'fm-home-summary-refresh: %s\n' "$HOME_SUMMARY_ERROR" >&2
exit "$refresh_rc"
