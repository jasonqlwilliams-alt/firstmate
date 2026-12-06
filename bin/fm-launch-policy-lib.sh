#!/usr/bin/env bash
# Shared launch policies. No side effects on source.
# fm_claude_permission_resolve <config-dir> sets CLAUDE_PERMISSION_MODE and
# CLAUDE_PERM_FLAG, preserving spawn's fail-closed configuration semantics.
# fm_codex_service_tier_resolve <config-dir> sets CODEX_SERVICE_TIER,
# CODEX_TIER_FLAG, and CODEX_TIER_NOTICE for one codex launch; the
# config/codex-service-tier section of bin/fm-spawn.sh's header owns its contract.
# fm_launch_environment_clear removes operational-home and harness identities
# before starting a long-lived terminal server. The same list supplies env -u
# arguments when starting a primary inside an already-running server's pane.

# shellcheck source=bin/fm-config-inherit-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-quota-axi-lib.sh"

FM_CODEX_TIER_QUOTA_TIMEOUT=20
FM_CODEX_FAST_FLAGS="--enable fast_mode -c 'service_tier=\"fast\"' "

FM_LAUNCH_CLEAR_NAMES=(
  FM_SESSION_OWNER_ID FM_SESSION_OWNER_HOME FM_SESSION_OWNER_PID
  FM_SESSION_OWNER_START FM_SESSION_OWNER_KIND
  FM_BOOTSTRAP_NETWORK_LOCK_PID FM_BOOTSTRAP_NETWORK_LOCK_GEN
  FM_BOOTSTRAP_NETWORK_WORKER_PID FM_BOOTSTRAP_NETWORK_WORKER_START
  FM_TIMEOUT_STARTUP_SCOPE
  FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE
  CURSOR_AGENT CURSOR_INVOKED_AS CLAUDECODE PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT FM_SUPERVISION_MODEL
)

fm_launch_environment_clear() {
  unset "${FM_LAUNCH_CLEAR_NAMES[@]}"
}

fm_claude_permission_resolve() {  # <config-dir>
  local file="$1/claude-permission-mode" present
  present=$(fm_config_source_present "$file") || return 1
  CLAUDE_PERMISSION_MODE=bypass
  if [ "$present" = 1 ]; then
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
      echo "error: config/claude-permission-mode must be a readable regular file holding one of: bypass, auto" >&2
      return 1
    fi
    CLAUDE_PERMISSION_MODE=$(tr -d '[:space:]' < "$file") || return 1
    case "$CLAUDE_PERMISSION_MODE" in
      bypass|auto) ;;
      *)
        echo "error: config/claude-permission-mode holds '$CLAUDE_PERMISSION_MODE'; accepted values are: bypass (--dangerously-skip-permissions, the default when the file is absent), auto (--permission-mode auto)" >&2
        return 1
        ;;
    esac
  fi
  # shellcheck disable=SC2034 # Output for launch callers.
  case "$CLAUDE_PERMISSION_MODE" in
    auto) CLAUDE_PERM_FLAG='--permission-mode auto' ;;
    *) CLAUDE_PERM_FLAG='--dangerously-skip-permissions' ;;
  esac
}

fm_codex_tier_config_error() {
  echo "error: config/codex-service-tier $1; expected a 'fast' line, an 'until YYYY-MM-DD' line, and optionally both 'credit-baseline <credits>' and 'credit-cap <credits>' lines (delete the file to launch codex in standard mode)" >&2
}

# Parses config/codex-service-tier into CODEX_TIER_UNTIL, CODEX_TIER_BASELINE,
# and CODEX_TIER_CAP. Blank lines and lines starting with # are ignored.
fm_codex_tier_config_parse() {  # <file>
  local file=$1 line key value extra seen_fast=0 n
  CODEX_TIER_UNTIL= CODEX_TIER_BASELINE= CODEX_TIER_CAP=
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    read -r key value extra <<< "$line"
    case "$key" in ''|'#'*) continue ;; esac
    [ -z "$extra" ] || { fm_codex_tier_config_error "has extra words on line '$line'"; return 1; }
    if [ "$seen_fast" -eq 0 ]; then
      [ "$key" = fast ] && [ -z "$value" ] || {
        fm_codex_tier_config_error "must start with the token 'fast' (got '$line'); fast is the only supported tier"
        return 1
      }
      seen_fast=1
      continue
    fi
    case "$key" in
      until)
        [ -z "$CODEX_TIER_UNTIL" ] || { fm_codex_tier_config_error "repeats 'until'"; return 1; }
        if ! [[ "$value" =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]]; then
          fm_codex_tier_config_error "has an invalid until date '$value'"
          return 1
        fi
        CODEX_TIER_UNTIL=$value
        ;;
      credit-baseline|credit-cap)
        if ! [[ "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
          fm_codex_tier_config_error "has an invalid $key '$value'"
          return 1
        fi
        n=CODEX_TIER_BASELINE
        [ "$key" = credit-cap ] && n=CODEX_TIER_CAP
        [ -z "${!n}" ] || { fm_codex_tier_config_error "repeats '$key'"; return 1; }
        printf -v "$n" '%s' "$value"
        ;;
      *)
        fm_codex_tier_config_error "has an unknown line '$line'"
        return 1
        ;;
    esac
  done < "$file" || { fm_codex_tier_config_error "could not be read"; return 1; }
  [ "$seen_fast" -eq 1 ] || { fm_codex_tier_config_error "is empty"; return 1; }
  [ -n "$CODEX_TIER_UNTIL" ] || { fm_codex_tier_config_error "has no 'until' expiry date"; return 1; }
  if { [ -n "$CODEX_TIER_BASELINE" ] && [ -z "$CODEX_TIER_CAP" ]; } ||
     { [ -z "$CODEX_TIER_BASELINE" ] && [ -n "$CODEX_TIER_CAP" ]; }; then
    fm_codex_tier_config_error "sets only one of credit-baseline and credit-cap"
    return 1
  fi
}

# Reads quota-axi's Codex reading read-only and prints one line:
# "ok" when fast may launch, otherwise "skip <reason>".
fm_codex_tier_quota_verdict() {
  local raw fields state stale avail runway remaining unlimited drawn
  if ! command -v quota-axi >/dev/null 2>&1; then
    printf 'skip Codex quota unknown: quota-axi is not installed\n'
    return 0
  fi
  if ! raw=$(fm_run_timed "$FM_CODEX_TIER_QUOTA_TIMEOUT" quota-axi --provider codex --json --no-credential-refresh 2>/dev/null </dev/null); then
    printf 'skip Codex quota unknown: quota-axi failed or timed out\n'
    return 0
  fi
  if ! printf '%s\n' "$raw" | fm_quota_json_valid; then
    printf 'skip Codex quota unknown: quota-axi output was not a readable quota report\n'
    return 0
  fi
  fields=$(printf '%s\n' "$raw" | jq -r '
    [.providers[] | select(.provider == "codex")] | first // empty |
    [ (.state.status // ""),
      (.state.stale // false | tostring),
      ((.quotaSemantics.effectiveAvailability // []) | map(select(.scope == "all_models")) | first // {} | .status // ""),
      ((.quotaSemantics.effectiveAvailability // []) | map(select(.scope == "all_models")) | first // {} | .runway.status // ""),
      (.credits.remaining // "" | tostring),
      (.credits.unlimited // false | tostring)
    ] | join("|")' 2>/dev/null) || fields=
  if [ -z "$fields" ]; then
    printf 'skip Codex quota unknown: quota-axi reported no Codex reading\n'
    return 0
  fi
  IFS='|' read -r state stale avail runway remaining unlimited <<< "$fields"
  if [ "$state" = rate_limited ]; then
    printf 'skip Codex is rate-limited (stalled)\n'
    return 0
  fi
  if [ "$state" != fresh ] || [ "$stale" = true ] || [ "$avail" != known ]; then
    printf 'skip Codex quota unknown: reading is %s (stale=%s), availability %s\n' "${state:-missing}" "${stale:-missing}" "${avail:-missing}"
    return 0
  fi
  # Purchased-credit overflow is allowed, so an exhausted plan allowance only
  # stalls a launch when no credits can absorb it.
  if [ "$runway" = exhausted_now ] && [ "$unlimited" != true ] &&
     ! awk -v r="$remaining" 'BEGIN { exit !(r != "" && r + 0 > 0) }'; then
    printf 'skip Codex plan allowance is exhausted with no credits to continue (stalled)\n'
    return 0
  fi
  if [ -n "$CODEX_TIER_CAP" ]; then
    if [ -z "$remaining" ]; then
      printf 'skip Codex credit balance unknown, so the credit cap cannot be checked\n'
      return 0
    fi
    drawn=$(awk -v b="$CODEX_TIER_BASELINE" -v r="$remaining" 'BEGIN { d = b - r; if (d < 0) d = 0; printf "%.0f", d }')
    if awk -v d="$drawn" -v c="$CODEX_TIER_CAP" 'BEGIN { exit !(d + 0 >= c + 0) }'; then
      printf 'skip Codex credit cap reached: %s of %s credits drawn since the baseline\n' "$drawn" "$CODEX_TIER_CAP"
      return 0
    fi
  fi
  printf 'ok\n'
}

fm_codex_service_tier_resolve() {  # <config-dir>
  local file="$1/codex-service-tier" present verdict today
  CODEX_SERVICE_TIER=standard CODEX_TIER_FLAG= CODEX_TIER_NOTICE=
  present=$(fm_config_source_present "$file") || return 1
  [ "$present" = 1 ] || return 0
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    fm_codex_tier_config_error "must be a readable regular file"
    return 1
  fi
  fm_codex_tier_config_parse "$file" || return 1
  today=$(date +%Y-%m-%d)
  if [[ "$today" > "$CODEX_TIER_UNTIL" ]]; then
    verdict="skip the opt-in expired after $CODEX_TIER_UNTIL"
  else
    verdict=$(fm_codex_tier_quota_verdict)
  fi
  # shellcheck disable=SC2034 # Output for launch callers.
  if [ "$verdict" = ok ]; then
    CODEX_SERVICE_TIER=fast
    CODEX_TIER_FLAG=$FM_CODEX_FAST_FLAGS
  else
    CODEX_TIER_NOTICE="notice: codex fast mode skipped (${verdict#skip }); launching in standard mode"
  fi
}
