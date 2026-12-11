#!/usr/bin/env bash
# fm-fleet-snapshot.sh - structured fleet snapshot with observational caching.
#
# Output contract: `--json` prints one object with schema
# `fm-fleet-snapshot.v1`.
# The command does not acquire the session lock, drain wakes, arm watchers,
# mutate backlog state, or write reports. Its default ledger collector may
# atomically refresh parent-side cached copies of remote home summaries under
# state/secondmate-summary-cache; those observational cache writes are its only
# fleet-state mutation.
#
# Top-level fields:
#   schema: stable schema id.
#   generated: UTC observation time for this fresh command execution.
#   fm_home: resolved operational home.
#   roots: resolved root/config/data/state/projects directories.
#   backlog: {path,present,records[]} where records are ordered as written in
#     data/backlog.md and cover In flight, Queued, and Done.
#     Canonical tasks-axi rows are structured; free-form non-empty lines in
#     those sections are preserved as unstructured records.
#     Structured rows preserve captain-hold metadata such as hold_kind,
#     hold_reason, and hold_until when tasks-axi emits it. They also carry
#     normalized current_role, requires_child_metadata, blocked_by_ids,
#     unresolved_blocker_ids, captain_actionable, hold_set, hold_age_days,
#     and hold_bucket fields.
#     Repeated blocker tokens remain ordered; a blocker resolves only when its
#     structured record is Done, and missing ids stay open.
#     There is no separate decision type: any captain-held task is the same
#     primitive, whatever kind its row carries.
#     hold_bucket is the single classification for every captain hold, decided
#     only from structured fields - state, hold_kind, hold_until,
#     unresolved_blocker_ids, and the machine-written hold-set timestamp. No
#     hold reason or body prose is ever matched. The buckets are total and
#     mutually exclusive, so every captain hold lands in exactly one and none
#     can fall through: "blocked" when any blocker is unresolved, else "dated"
#     when hold_until is still in the future, else "aged" when an undated hold
#     is at least FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; legacy
#     unstamped holds fall back to `since`), else "live". A non-captain or Done
#     row carries null.
#     captain_actionable means "waiting on the captain now" and is exactly
#     hold_bucket == "live".
#     hold_age_days is the hold's age when computable, else null.
#     Aging is a projection safety net only: the durable deferral remains
#     re-holding with --until.
#     Renderers keep every non-live bucket out of the default Captain's Call,
#     project it as a Charted Next gate stating why, and disclose it in
#     omitted[]; --all-decisions reveals every captain hold available within the
#     bounded snapshot.
#   tasks[]: one row per task metadata record captured at snapshot start, sorted
#     by id. A record removed before capture is omitted. Present nonregular
#     metadata, including symlinks, is refused at capture and acceptance and
#     represented by an id and diagnostic with no task kind. A replaced
#     generation loses its sampled current state, status, report, and endpoint
#     evidence. An inconclusive generation check can retain durable decisions.
#     Local current_state is parsed from bin/fm-crew-state.sh <id> and preserves
#     state, source, detail, and raw line separately. Remote secondmate rows use
#     an explicit unknown value because their endpoint liveness belongs to
#     supervision rather than this snapshot path.
#     paths.status_log.last_event is historical wake-event data. The available
#     flag distinguishes an empty history from a failed safe capture.
#     hints.open_decisions is the keyed open-decision set returned by
#     fm-classify-lib.sh's authoritative status_open_decisions fold and reconciled
#     against current_state; hints.pending_decision and hints.blocked_event are
#     booleans derived from that set. A confirmed reachable daemon can remove a
#     recovered socket blocker from the projection while leaving unrelated keys
#     and the source history intact.
#     endpoint.exists reflects the local backend presence read. A foreign
#     Herdr pane is absent for the task. An unreadable Herdr binding yields
#     null. A current retained-copy park mark skips the probe and yields
#     endpoint.exists=null and endpoint.status="unknown" in both the task row
#     and the home summary.
#     endpoint.agent_alive can carry verified agent liveness for local
#     secondmates. Presence alone leaves liveness unknown. A confirmed missing
#     Herdr pane can record agent death even for ordinary workers. Remote
#     secondmates use "unknown" without a probe.
#   scout_reports[]: present data/<id>/report.md pointers.
#   main_inventory: {valid,reason,orphan_in_flight[],unowned_current[],refused_metadata[],unstructured_current_count} -
#     main-home current-inventory checks shared with secondmate_home_summary_json
#     (orphan structured in-flight ids with no worker or registered custom check,
#     unowned non-held child metadata, and unstructured
#     current backlog rows). Does not invent live tasks; meta remains truth for
#     workers. Validated pending teardown is disclosed as unavailable rather
#     than orphaned; backlog changes during observation cause a bounded resample.
#     Bearings maps failures into omitted[] disclosure (and a Charted
#     Next gate line) rather than silent empty Underway.
#   secondmate_current: {records[],total,shown,truncated} - bounded current summaries
#     for registered secondmates, selected from validated structured state inside
#     each home with explicit provenance, freshness, endpoint evidence, and unknown
#     failure reasons. Parent status and bounded terminal evidence are historical,
#     untrusted supplements only and never override readable structured-home facts.
#     Each structured-home record carries active_children, decisions_open, holds,
#     queued, landed, endpoints, counts, and omitted. provenance.summary_source
#     distinguishes "local-ledger", "remote-ledger", and "remote-ledger-cache";
#     freshness is "cached" only for the cache source, and observed_at/age_seconds
#     come from the selected summary's generation. A sampled ledger can supply
#     reconcile_inventory independently of projection trust. The field is null
#     when a local ledger lacks a receipt bound to the current launch or the
#     local task generation changes during the snapshot. In these cases, an
#     eligible local ledger can retain independently supported inventory, with
#     null counts and omissions for unavailable surfaces.
#     Actionable captain holds appear in decisions_open; every captain hold remains
#     in the bounded queued inventory with its structured classification metadata.
#     Before that queued bound is applied, non-captain-actionable rows are selected
#     ahead of captain-actionable rows so separately projected live decisions cannot
#     crowd Charted-Next-eligible work out of the summary. Each group is ordered by
#     filed date newest first, with undated rows stable at the end.
#     Structured-home input must declare the current home-summary and hold-classifier
#     schemas; a live ledger or cached copy missing either declaration or declaring
#     an unsupported version is unavailable even when it contains no captain holds.
#     A terminal Crew State verdict (done or failed) is a contradiction for
#     an in-flight child unless the task has both a hold reason and hold kind.
#     Held children stay visible but do not invalidate the home for terminal,
#     unowned, or unknown child state.
#     A validated pending-close receipt is instead disclosed as unavailable for
#     its task generation, not as an orphan or contradiction.
#   secondmate_landed: {records[],truncated[],unreadable[],partial[]} - the
#     compatibility landed-work roll-up derived from secondmate_current. Readable
#     structured homes are partial, not unreadable, when an unavailable child state
#     or a backlog-vs-metadata inventory mismatch makes their summary incomplete;
#     they retain independently trustworthy structured surfaces.
#     An inventory mismatch also keeps the home's own current classification, which only an
#     unavailable child state or an untrustworthy backlog collapses to unknown.
#     Which closed rows a home contributes is bin/fm-landed-lib.sh's rule, shared
#     with the bearings projection so one Recently Landed section has one owner.
#   secondmate_guidance: return-channel action note for renderers and bearings.
#
# Compatibility: JSON is the primary machine-readable surface.
# Human views must render this output instead of parsing state files again.
set -u

JSON_TRANSPORT_DIR=
cleanup_json_files() {
  [ -n "$JSON_TRANSPORT_DIR" ] || return 0
  rm -rf -- "$JSON_TRANSPORT_DIR"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
BACKLOG="$DATA/backlog.md"
SNAPSHOT_NOW=${FM_SNAPSHOT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
if [ -n "${FM_SNAPSHOT_NOW_EPOCH:-}" ]; then
  SNAPSHOT_EPOCH=$FM_SNAPSHOT_NOW_EPOCH
else
  SNAPSHOT_EPOCH=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date -u -d "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date +%s)
fi
case "$SNAPSHOT_EPOCH" in ''|*[!0-9]*) SNAPSHOT_EPOCH=$(date +%s) ;; esac
# The observation date gates captain-hold deferral: a `hold-until` date still in
# the future keeps a captain hold out of captain_actionable until it is due
# (tasks-axi's own contract: the hold is inactive on and after that date).
SNAPSHOT_TODAY=${SNAPSHOT_NOW%%T*}
case "$SNAPSHOT_TODAY" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
  *) SNAPSHOT_TODAY=$(date -u +%Y-%m-%d) ;;
esac

# Cross-home bounds are explicit so one broken or unexpectedly large home cannot
# hang or explode the parent snapshot.
FM_SNAPSHOT_SECONDMATES=${FM_SNAPSHOT_SECONDMATES:-20}
FM_SNAPSHOT_CREW_STATE_TIMEOUT=${FM_SNAPSHOT_CREW_STATE_TIMEOUT:-10}
FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=${FM_SNAPSHOT_LOCAL_READ_CONCURRENCY:-8}
FM_SNAPSHOT_BUDGET=${FM_SNAPSHOT_BUDGET:-5}
FM_SNAPSHOT_CACHE_DIR=${FM_SNAPSHOT_CACHE_DIR:-$STATE/secondmate-summary-cache}
FM_SNAPSHOT_SECONDMATE_MAX_BYTES=${FM_SNAPSHOT_SECONDMATE_MAX_BYTES:-262144}
FM_SNAPSHOT_SECONDMATE_CHILDREN=${FM_SNAPSHOT_SECONDMATE_CHILDREN:-20}
FM_SNAPSHOT_SECONDMATE_QUEUED=${FM_SNAPSHOT_SECONDMATE_QUEUED:-20}
FM_SNAPSHOT_SECONDMATE_DECISIONS=${FM_SNAPSHOT_SECONDMATE_DECISIONS:-20}
FM_SNAPSHOT_TERMINAL_LINES=${FM_SNAPSHOT_TERMINAL_LINES:-8}
FM_SNAPSHOT_TERMINAL_BYTES=${FM_SNAPSHOT_TERMINAL_BYTES:-4096}
FM_SNAPSHOT_TERMINAL_TIMEOUT=${FM_SNAPSHOT_TERMINAL_TIMEOUT:-2}
FM_SNAPSHOT_PARENT_ACTIVITY_LINES=${FM_SNAPSHOT_PARENT_ACTIVITY_LINES:-256}
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=${FM_SNAPSHOT_PARENT_ACTIVITY_BYTES:-65536}
FM_SNAPSHOT_PARENT_ACTIVITIES=${FM_SNAPSHOT_PARENT_ACTIVITIES:-20}
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT=${FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT:-2}
FM_SNAPSHOT_REGISTRY_LINES=${FM_SNAPSHOT_REGISTRY_LINES:-256}
FM_SNAPSHOT_REGISTRY_BYTES=${FM_SNAPSHOT_REGISTRY_BYTES:-65536}
FM_SNAPSHOT_REGISTRY_RECORDS=${FM_SNAPSHOT_REGISTRY_RECORDS:-40}
FM_SNAPSHOT_REGISTRY_TIMEOUT=${FM_SNAPSHOT_REGISTRY_TIMEOUT:-2}
validate_positive_bound() {  # <name> <value>
  case "$2" in
    ''|*[!0-9]*|0)
      printf 'fm-fleet-snapshot: %s must be a positive integer\n' "$1" >&2
      exit 2
      ;;
  esac
}
case "$FM_SNAPSHOT_SECONDMATES" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_SECONDMATES must be a non-negative integer" >&2
    exit 2
    ;;
esac
validate_positive_bound FM_SNAPSHOT_CREW_STATE_TIMEOUT "$FM_SNAPSHOT_CREW_STATE_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_LOCAL_READ_CONCURRENCY "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY"
validate_positive_bound FM_SNAPSHOT_BUDGET "$FM_SNAPSHOT_BUDGET"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_MAX_BYTES "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_CHILDREN "$FM_SNAPSHOT_SECONDMATE_CHILDREN"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_QUEUED "$FM_SNAPSHOT_SECONDMATE_QUEUED"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_DECISIONS "$FM_SNAPSHOT_SECONDMATE_DECISIONS"
validate_positive_bound FM_SNAPSHOT_TERMINAL_LINES "$FM_SNAPSHOT_TERMINAL_LINES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_BYTES "$FM_SNAPSHOT_TERMINAL_BYTES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_TIMEOUT "$FM_SNAPSHOT_TERMINAL_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_LINES "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_BYTES "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITIES "$FM_SNAPSHOT_PARENT_ACTIVITIES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_REGISTRY_LINES "$FM_SNAPSHOT_REGISTRY_LINES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_BYTES "$FM_SNAPSHOT_REGISTRY_BYTES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_RECORDS "$FM_SNAPSHOT_REGISTRY_RECORDS"
validate_positive_bound FM_SNAPSHOT_REGISTRY_TIMEOUT "$FM_SNAPSHOT_REGISTRY_TIMEOUT"
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=${FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS:-14}
case "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS must be a non-negative integer" >&2
    exit 2
    ;;
esac

# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-ff-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-ff-lib.sh"  # validate_secondmate_home: shared seeded-home boundary checks
# shellcheck source=bin/fm-home-summary-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-home-summary-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"  # fm_run_timed: the shared hard bound
# shellcheck source=bin/fm-landed-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-landed-lib.sh"  # FM_LANDED_JQ_DEFS: the shared landed selector
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

usage() {
  cat <<'EOF'
usage: fm-fleet-snapshot.sh --json
       fm-fleet-snapshot.sh --secondmate-home-summary

Print a structured snapshot of the firstmate fleet.
JSON is the stable machine-readable output contract. The default snapshot
refreshes only its parent-side remote-summary cache as an observational side effect.

--secondmate-home-summary emits the bounded structured summary used after a
validated registered-home handoff. It is local-only, skips nested secondmate
aggregation, includes generated_epoch for freshness arithmetic, and marks
inventory contradictions or unavailable child state invalid.
Local secondmate endpoint state follows fm-crew-state.sh.
kind=secondmate meta records are not child inventory for unowned_current or
terminal_in_flight; they never have backlog rows.
Its invalidity object names the normalized failure kind and affected ids.
Actionable tasks-axi captain holds appear as decisions_open and stay visible in
queued with hold_reason, hold_kind, hold_until,
hold_bucket, hold_age_days, and plural blocker fields for downstream
projections. A captain hold is actionable only when every blocker is Done, any
hold-until date has arrived, and an undated hold remains below the aging threshold.
Cross-home collection uses FM_SNAPSHOT_SECONDMATES (default 20, 0 lifts the
count bound) and FM_SNAPSHOT_SECONDMATE_MAX_BYTES.
Every sampled remote home's state/home-summary.json is fetched concurrently
under one FM_SNAPSHOT_BUDGET (default 5 seconds), with a valid prior copy under
FM_SNAPSHOT_CACHE_DIR used when the live read fails, is invalid, or consumes the
budget. Every ledger and cached copy must declare the current hold-classifier
schema, even when it contains no captain holds; older summaries are rejected. A
home with neither a valid current ledger nor a valid current cached copy is
reported unreadable with the reason; collection never computes a summary in
that home.
Each local per-task current-state read is bounded by FM_SNAPSHOT_CREW_STATE_TIMEOUT
(default 10 seconds); a read that hits the bound reports state unknown. Local task
observations and per-task composition run concurrently, up to
FM_SNAPSHOT_LOCAL_READ_CONCURRENCY (default 8).
Remote secondmate endpoint liveness is not probed by this command.
Terminal contradiction evidence uses
FM_SNAPSHOT_TERMINAL_LINES, FM_SNAPSHOT_TERMINAL_BYTES, and
FM_SNAPSHOT_TERMINAL_TIMEOUT and never becomes canonical current state.
Parent activity evidence uses FM_SNAPSHOT_PARENT_ACTIVITY_LINES,
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES, FM_SNAPSHOT_PARENT_ACTIVITIES, and
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT, with truncation disclosed in the result.
The registered secondmate table uses FM_SNAPSHOT_REGISTRY_LINES,
FM_SNAPSHOT_REGISTRY_BYTES, FM_SNAPSHOT_REGISTRY_RECORDS, and
FM_SNAPSHOT_REGISTRY_TIMEOUT, with unavailability and truncation disclosed.
Every captain hold carries hold_bucket, decided only from structured fields and
never from hold reason or body prose: "blocked", "dated", "aged", or "live".
An undated hold ages once its hold-set timestamp is at least
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; 0 ages every hold with a
non-negative computed age); legacy holds without a stamp fall back to their
since date, and re-holding with --until remains the durable deferral.
EOF
}

OUTPUT_MODE=json
case "${1:---json}" in
  --json) ;;
  --secondmate-home-summary) OUTPUT_MODE=secondmate-home-summary ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-fleet-snapshot: jq not found" >&2; exit 1; }

bool_json() {
  if [ "$1" = 1 ]; then printf 'true'; else printf 'false'; fi
}

path_present_json() {  # <contract-path> [<observed-path>]
  local path=$1 observed=${2:-$1} present=0
  [ -e "$observed" ] && present=1
  jq -n --arg path "$path" --argjson present "$(bool_json "$present")" \
    '{path:$path,present:$present}'
}

meta_value() {  # <meta-file> <key>
  fm_meta_get "$1" "$2"
}

last_nonempty_line() {  # <file>
  [ -f "$1" ] || return 1
  grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -1
}

# A local crew-state read is bounded so one slow child cannot extend this
# snapshot without limit. Remote secondmate endpoint liveness is never read here.
# A local read that hits the bound folds to state unknown.
crew_state_json() {  # <id> <captured-meta> <captured-status> [endpoint-observation]
  local id=$1 captured_meta=$2 captured_status=$3 raw rest state source detail sep started
  local daemon_reachable=false run_branch='' run_head=''
  started=$(date +%s) || return 1
  raw=$(
    fm_run_timed "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" \
      env FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_HOME="$FM_HOME" \
      FM_STATE_OVERRIDE="$STATE" \
      FM_CREW_STATE_META_OVERRIDE="$captured_meta" \
      FM_CREW_STATE_STATUS_OVERRIDE="$captured_status" \
      FM_CREW_STATE_SNAPSHOT=1 \
      FM_CREW_STATE_ENDPOINT_OBSERVATION="${4:-}" \
      FM_CREW_STATE_DEADLINE_EPOCH="$((started + 10#$FM_SNAPSHOT_CREW_STATE_TIMEOUT))" \
      FM_DATA_OVERRIDE="$DATA" \
      FM_PROJECTS_OVERRIDE="$PROJECTS" \
      FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null || true
  )
  case "$raw" in
    run-checkout$'\t'*$'\n'*)
      IFS=$'\t' read -r _ run_branch run_head <<< "${raw%%$'\n'*}"
      raw=${raw#*$'\n'}
      ;;
  esac
  case "$raw" in
    daemon-reachable$'\n'*)
      daemon_reachable=true
      raw=${raw#*$'\n'}
      ;;
  esac
  raw=${raw%%$'\n'*}
  sep=' · '
  state=unknown
  source=none
  detail=
  case "$raw" in
    state:\ *"$sep"source:\ *)
      rest=${raw#state: }
      state=${rest%%"$sep"source: *}
      rest=${rest#*"$sep"source: }
      case "$rest" in
        *"$sep"*) source=${rest%%"$sep"*}; detail=${rest#*"$sep"} ;;
        *) source=$rest ;;
      esac
      ;;
  esac
  jq -n --arg raw "$raw" --arg state "$state" --arg source "$source" --arg detail "$detail" \
    --argjson daemon_reachable "$daemon_reachable" --arg branch "$run_branch" --arg head "$run_head" \
    '{state:$state,source:$source,detail:$detail,raw:$raw,daemon_reachable:$daemon_reachable}
     | if $head == "" then . else . + {run_checkout:{branch:$branch,head:$head}} end'
}

open_decision_rows_json() {
  local decision
  {
    if [ "${1:-false}" = true ]; then
      while IFS= read -r decision || [ -n "$decision" ]; do
        status_daemon_socket_blocker_note "$decision" >/dev/null || printf '%s\n' "$decision"
      done
    else
      cat
    fi
  } | jq -R -s '[ splits("\n") | select(length > 0)
    | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
    | select(. != null) ]'
}

status_event_json() {  # <observed-status-log> [<contract-path>]
  local log=$1 path=${2:-$1} present=0 available=true raw='' verb='' note=''
  if [ -z "$log" ] || [ -f "$log.unavailable" ]; then
    available=false
  elif [ -f "$log" ]; then
    present=1
    raw=$(last_nonempty_line "$log" || true)
    verb=$(status_line_verb "$raw")
    note=$(status_line_note "$raw")
  fi
  jq -n \
    --arg path "$path" \
    --arg raw "$raw" \
    --arg verb "$verb" \
    --arg note "$note" \
    --argjson available "$available" \
    --argjson present "$(bool_json "$present")" \
    '{path:$path,present:$present,available:$available,kind:"event_history",last_event:{state:$verb,note:$note,raw:$raw}}'
}

first_pr_url_in_file() {  # <file>
  [ -f "$1" ] || return 1
  grep -Eo 'https?://[^[:space:])"]+/pull/[0-9]+' "$1" 2>/dev/null | head -1
}

backlog_json() {  # [<backlog-path>] - defaults to this home's $BACKLOG
  local backlog=${1:-$BACKLOG}
  if [ ! -f "$backlog" ]; then
    jq -n --arg path "$backlog" '{path:$path,present:false,records:[]}'
    return 0
  fi

  # shellcheck disable=SC2094
  jq -Rn --arg path "$backlog" --arg today "$SNAPSHOT_TODAY" --arg now "$SNAPSHOT_NOW" \
    --argjson age_days "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" '
    def trim: gsub("^[[:space:]]+|[[:space:]]+$"; "");
    def timestamp_epoch($d):
      if ($d | type) != "string" then null
      elif ($d | test("T")) then try ($d | fromdateiso8601) catch null
      else try (($d + "T00:00:00Z") | fromdateiso8601) catch null end;
    def days_between($from; $to):
      (timestamp_epoch($from)) as $a
      | (timestamp_epoch($to)) as $b
      | if $a == null or $b == null then null
        else (($b - $a) / 86400 | floor) end;
    def section_state:
      if . == "In flight" then "in_flight"
      elif . == "Queued" then "queued"
      elif . == "Done" then "done"
      else null end;
    def cap($rest; $re):
      (((($rest | capture($re)?) // {}) | .v) // null) as $v
      | if $v == null then null else ($v | trim) end;
    def metadata($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + ":[[:space:]]*(?<v>[^,)]*)");
    # LOAD-BEARING, do not remove as a duplicate definition of the kind field.
    # tasks-axi 0.2.5 omits the (kind: ...) metadata when a title starts with
    # uppercase SCOUT or SHIP at a JavaScript word boundary (ASCII letters,
    # digits, and underscore are word characters), so those rows carry no
    # explicit kind to read. Without this fallback a scout whose title starts
    # with SCOUT reports kind null, its
    # recorded report stops counting as a delivery, and it drops out of Recently
    # Landed - the defect this selector exists to fix. Pinned by
    # the producer word-boundary regression in tests/fm-bearings-snapshot.test.sh.
    def kind_of($rest):
      metadata($rest; "kind") as $kind
      | if $kind != null then $kind
        elif ($rest | test("^SCOUT(?![A-Za-z0-9_])")) then "scout"
        elif ($rest | test("^SHIP(?![A-Za-z0-9_])")) then "ship"
        else null end;
    def hold_metadata($rest):
      cap($rest; ".*\\(hold:[[:space:]]*(?<v>[^)]*)");
    def metadata_word($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + "[[:space:]]+(?<v>[^,)]*)");
    def url_pattern: "https?://[^[:space:])\"<>]+";
    def wrapped_url_pattern: "<?" + url_pattern + ">?";
    def links($rest): [$rest | scan(url_pattern)];
    def strip_trailing_metadata:
      reduce range(0; 20) as $_ (.;
        sub("[[:space:]]*\\([[:space:]]*(?:(?:repo|kind|priority|hold|hold-kind|hold-until):[[:space:]]*[^)]*|(?:since|merged|reported|done)[[:space:]]+[^)]*)[[:space:]]*\\)[[:space:]]*$"; ""));
    def strip_title_artifacts:
      sub("[[:space:]]+-[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+-[[:space:]]+local main$"; "")
      | sub("[[:space:]]+local main$"; "")
      | sub("[[:space:]]+-[[:space:]]*$"; "");
    def clean_title:
      strip_trailing_metadata
      | strip_title_artifacts
      | gsub("[[:space:]]+"; " ")
      | trim;
    def title_of($rest):
      $rest
      | gsub(wrapped_url_pattern; "")
      | sub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:])]+[[:space:]]+-[[:space:]]+.*$"; "")
      | gsub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:]]+"; "")
      | clean_title;
    def blocked_by_ids($rest):
      [ $rest | scan("blocked-by:[[:space:]]+(?<id>[^[:space:])]+)") | .[0] ]
      | reduce .[] as $id ([]; if index($id) == null then . + [$id] else . end);
    def blocked_reason($rest):
      cap($rest; ".*blocked-by:[[:space:]]*[^[:space:])]+[[:space:]]+-[[:space:]]*(?<v>.*)$") as $reason
      | if $reason == null then null
        else ($reason | clean_title | if . == "" then null else . end)
        end;
    def local_note($rest):
      cap(($rest | strip_trailing_metadata); ".*(?:^|[[:space:]]+-[[:space:]]+|[[:space:]])(?<v>local main)$");
    def completion($rest):
      (metadata_word($rest; "merged")) as $merged
      | (metadata_word($rest; "reported")) as $reported
      | (metadata_word($rest; "done")) as $done
      | if $merged != null then {verb:"merged",date:$merged}
        elif $reported != null then {verb:"reported",date:$reported}
        elif $done != null then {verb:"done",date:$done}
        else {verb:null,date:null} end;
    def row_match($line):
      (($line | capture("^[-*][[:space:]]+\\[(?<check>[ xX])\\][[:space:]]+(?<id>[^[:space:]]+)[[:space:]]+-[[:space:]]+(?<rest>.*)$")?) //
       (($line | capture("^[-*][[:space:]]+\\*\\*(?<id>[^*]+)\\*\\*[[:space:]]+-[[:space:]]+(?<rest>.*)$")?)
        | if . == null then null else . + {check:" "} end));
    def structured_row($line):
      ($line | test("^[-*][[:space:]]+\\[[ xX]\\][[:space:]]+[^[:space:]]+[[:space:]]+-[[:space:]]+"))
      or ($line | test("^[-*][[:space:]]+\\*\\*[^*]+\\*\\*[[:space:]]+-[[:space:]]+"));
    def parse_row($line; $section; $order):
      row_match($line) as $m
      | if $m == null then
          {order:$order,state:$section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}
        else
          ($m.rest) as $rest
          | {order:$order,
             state:$section,
             structured:true,
             id:($m.id | trim),
             checked:($m.check | test("[xX]")),
             title:title_of($rest),
             repo:metadata($rest; "repo"),
             kind:kind_of($rest),
             priority:metadata($rest; "priority"),
             hold_reason:hold_metadata($rest),
             hold_kind:metadata($rest; "hold-kind"),
             hold_until:metadata($rest; "hold-until"),
             hold_set:null,
             blocked_by:cap($rest; ".*blocked-by:[[:space:]]*(?<v>[^[:space:])]+).*"),
             blocked_by_ids:blocked_by_ids($rest),
             blocked_reason:blocked_reason($rest),
             since:metadata_word($rest; "since"),
             merged:metadata_word($rest; "merged"),
             reported:metadata_word($rest; "reported"),
             done:metadata_word($rest; "done"),
             completion:completion($rest),
             links:links($rest),
             pr_url:((links($rest) | map(select(test("/pull/[0-9]+"))) | .[0]) // null),
             report_path:cap($rest; ".*(?<v>data/[^[:space:])]+/report\\.md).*"),
             local_note:local_note($rest),
             raw:$line,
             body_lines:[],
             body_excerpt:null}
        end;
    reduce inputs as $line
      ({path:$path,present:true,records:[],section:null,order:0};
       if ($line | test("^##[[:space:]]+")) then
         .section = (($line | sub("^##[[:space:]]+";"") | trim) | section_state)
       elif .section == null or ($line | trim) == "" then
         .
       elif structured_row($line) then
         .order += 1
         | .records += [parse_row($line; .section; .order)]
       elif ((.records | length) > 0 and (.records[-1].structured == true) and ($line | test("^[[:space:]]+"))) then
         ($line | trim) as $body
         | if $body == "" then .
           else .records[-1].body_lines += [$body] end
       else
         .order += 1
         | .records += [{order:.order,state:.section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}]
       end)
    | .records |= map(
        if (.body_lines | length) > 0 then
          .hold_set = cap(.body_lines[0]; "^Captain hold set:[[:space:]]*(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2}(?:T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?)$")
          | .local_note = (.local_note
              // (if any(.body_lines[];
                    test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))
                  then null
                  else cap(.body_lines[-1]; "^(?<v>local main)$")
                  end))
          | .body_excerpt = ((.body_lines | join(" "))[:240])
        else . end)
    | .records as $records
    | (reduce ($records[] | select(.structured)) as $record ({};
         .[$record.id] = ((.[$record.id] // true) and ($record.state == "done")))) as $resolved_ids
    | .records |= map(
        if .structured then
          . as $record
          | .unresolved_blocker_ids = [
              $record.blocked_by_ids[] as $blocker
              | select($resolved_ids[$blocker] != true)
              | $blocker
            ]
          | .current_role =
              (if .state == "in_flight" and .hold_reason != null and .hold_kind != null then "held"
               elif .state == "in_flight" and .kind == "program" then "program"
               elif .state == "in_flight" then "worker"
               elif .state == "queued" then "queued"
               else "done" end)
          | .requires_child_metadata = (.current_role == "worker")
          | .hold_age_days = days_between((.hold_set // .since); $now)
          | .hold_bucket =
              (if .hold_kind != "captain" or .hold_reason == null or .state == "done" then null
               elif (.unresolved_blocker_ids | length) > 0 then "blocked"
               elif .hold_until != null and .hold_until > $today then "dated"
               elif .hold_until == null and .hold_age_days != null
                    and .hold_age_days >= $age_days then "aged"
               else "live" end)
          | .captain_actionable = (.hold_bucket == "live")
        else . end)
    | del(.section,.order)
  ' < "$backlog"
}

SNAPSHOT_TASK_DIR=
SNAPSHOT_TASK_METAS=()
SNAPSHOT_TASK_META_COUNT=0

snapshot_task_cleanup() {
  [ -z "$SNAPSHOT_TASK_DIR" ] || rm -rf -- "$SNAPSHOT_TASK_DIR"
  SNAPSHOT_TASK_DIR=
  SNAPSHOT_TASK_METAS=()
  SNAPSHOT_TASK_META_COUNT=0
}

snapshot_wait_current_reads() {  # <pid>...
  local pid rc=0
  for pid in "$@"; do
    wait "$pid" || rc=1
  done
  return "$rc"
}

snapshot_mark_optional_present() {  # <source> <destination>
  local source=$1 destination=$2
  [ -f "$source" ] || return 0
  : > "$destination"
}

snapshot_task_generation_is_current() {  # <captured-meta> <id>
  local status=0
  fm_backend_metadata_generation_is_current "$1" "$STATE/$2.meta" || status=$?
  if [ "$status" -eq 3 ]; then
    : > "$1.refused" || return 2
  fi
  return "$status"
}

prefetch_task_observations() {  # <meta> <id>
  local meta=$1 id=$2 remote_host current_file endpoint_file current_pid='' current_rc=0
  local status_log status_capture report_path report_capture
  local kind='' backend target endpoint_exists=null agent_alive=not_checked generation_status=0 generation_detail
  local endpoint_sample presence_rc endpoint_observation=unverified
  [ ! -f "$meta.refused" ] || return 0
  remote_host=$(meta_value "$meta" remote_host)
  current_file="$SNAPSHOT_TASK_DIR/$id.json"
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  status_log="$STATE/$id.status"
  status_capture="$SNAPSHOT_TASK_DIR/$id.status"
  report_path="$DATA/$id/report.md"
  report_capture="$SNAPSHOT_TASK_DIR/$id.report"

  snapshot_task_generation_is_current "$meta" "$id" || generation_status=$?
  [ ! -f "$meta.refused" ] || return 0
  if [ "$generation_status" != 0 ] || ! status_capture_file "$status_log" "$status_capture"; then
    if [ -e "$status_capture" ] || [ -L "$status_capture" ]; then return 1; fi
    : > "$status_capture.unavailable" || current_rc=1
  fi
  if [ "$generation_status" = 0 ]; then
    snapshot_mark_optional_present "$report_path" "$report_capture" || current_rc=1
  fi

  if [ -n "$remote_host" ]; then
    jq -n '{state:"unknown",source:"none",detail:"remote endpoint liveness not collected by fleet snapshot",raw:""}' \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  elif [ "$generation_status" = 0 ]; then
    kind=$(meta_value "$meta" kind)
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
    case "$backend" in herdr|zellij) agent_alive=unknown ;; esac
    if [ "$kind" != secondmate ] && [[ "$backend" = herdr || "$backend" = zellij ]]; then
      (
        if [ -n "$target" ] && ! fm_backend_endpoint_parked_retained "$meta" "$STATE" \
          && snapshot_task_generation_is_current "$meta" "$id"; then
          endpoint_observation=$(FM_BACKEND_HERDR_ENDPOINT_META="$meta" \
            fm_backend_run_timed "$((10#$FM_SNAPSHOT_CREW_STATE_TIMEOUT * 1000))" \
              fm_backend_report_endpoint_state "$backend" "$target" "fm-$id") || endpoint_observation=unverified
        fi
        printf '%s\n' "$endpoint_observation" > "$endpoint_file" || exit 1
        printf '%s\n' "$endpoint_observation"
      ) | (
        crew_state_json "$id" "$meta" "$status_capture" 3<&0 </dev/null > "$current_file"
        current_rc=$?
        IFS= read -r _ || true
        exit "$current_rc"
      ) || current_rc=1
      if IFS= read -r endpoint_observation < "$endpoint_file"; then
        case "$endpoint_observation" in
          present) endpoint_exists=true ;;
          missing)
            endpoint_exists=false
            [ "$backend" = zellij ] || agent_alive=dead ;;
        esac
      else
        current_rc=1
      fi
    else
      if [ "$kind" != secondmate ]; then
        crew_state_json "$id" "$meta" "$status_capture" > "$current_file" &
        current_pid=$!
      fi
      if [ "$kind" = secondmate ] && [[ "$backend" != tmux && "$backend" != herdr && "$backend" != zellij ]]; then
        agent_alive=unknown
      elif [ -n "$target" ] && ! fm_backend_endpoint_parked_retained "$meta" "$STATE" \
        && snapshot_task_generation_is_current "$meta" "$id"; then
        if [ "$kind" = secondmate ]; then
          agent_alive=unknown
          # shellcheck disable=SC2016 # The child Bash expands the endpoint metadata variable and positional arguments.
          endpoint_sample=$(fm_run_timed "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" \
            env FM_BACKEND_HERDR_ENDPOINT_META="$meta" bash -c '
              . "$1/fm-backend.sh"
              fm_backend_observed_agent_state "$FM_BACKEND_HERDR_ENDPOINT_META" "$2" "$3" "$4"
            ' fm-secondmate-endpoint "$SCRIPT_DIR" "$id" \
              "$DATA/secondmates.md" "$FM_SNAPSHOT_REGISTRY_BYTES" 2>/dev/null) || true
          endpoint_observation=${endpoint_sample##*$'\n'}
          case "$endpoint_observation" in
            alive) endpoint_exists=true; agent_alive=alive ;;
            dead) endpoint_exists=true; agent_alive=dead ;;
            present) endpoint_exists=true ;;
            missing)
              endpoint_exists=false
              [ "$backend" = zellij ] || agent_alive=dead ;;
            *) endpoint_observation=unverified ;;
          esac
        else
          presence_rc=0
          fm_backend_target_exists "$backend" "$target" "fm-$id" \
            >/dev/null 2>&1 || presence_rc=$?
          case "$presence_rc:$backend" in
            0:*) endpoint_exists=true ;;
            2:tmux) endpoint_exists=null ;;
            *) endpoint_exists=false ;;
          esac
        fi
      fi
      if [ "$kind" = secondmate ]; then
        crew_state_json "$id" "$meta" "$status_capture" "$endpoint_observation" > "$current_file" || current_rc=1
      fi
    fi
  fi

  [ -z "$current_pid" ] || wait "$current_pid" || current_rc=1
  # All mutable observations must belong to the metadata generation captured in
  # the manifest. If teardown/relaunch raced any read, discard the whole sample.
  if [ "$generation_status" = 0 ]; then
    snapshot_task_generation_is_current "$meta" "$id" || generation_status=$?
  fi
  [ ! -f "$meta.refused" ] || return 0
  if [ "$generation_status" != 0 ]; then
    rm -f -- "$report_capture"
    if [ "$generation_status" = 1 ]; then
      rm -f -- "$status_capture"
      : > "$status_capture.unavailable" || current_rc=1
      generation_detail="task generation changed during snapshot"
    else
      generation_detail="task generation could not be revalidated during snapshot"
    fi
    jq -n --arg detail "$generation_detail" '{state:"unknown",source:"none",detail:$detail,raw:""}' \
      > "$current_file" || current_rc=1
    endpoint_exists=null
    agent_alive=unknown
  fi
  printf 'endpoint_exists=%s\nagent_alive=%s\n' "$endpoint_exists" "$agent_alive" > "$endpoint_file" || current_rc=1
  return "$current_rc"
}

# Collect local workers concurrently so they share a slow no-mistakes response
# window. Secondmates and Herdr and Zellij workers reuse their independently
# bounded endpoint observation in current-state reporting.
prefetch_task_current_states() {
  local meta captured_meta id active=0 index=0 rc=0
  local -a pids=()
  snapshot_task_cleanup
  SNAPSHOT_TASK_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-tasks.XXXXXX") || return 1
  # Keep the metadata generation that selected each task beside its observations.
  # Publishers replace metadata atomically, so copying before workers start gives
  # composition one coherent task manifest even if publication or teardown races it.
  for meta in "$STATE"/*.meta; do
    [ -L "$meta" ] || [ -e "$meta" ] || continue
    id=$(basename "$meta" .meta)
    captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
    if fm_backend_metadata_is_refused "$meta"; then
      : > "$captured_meta.refused" || return 1
    elif ! cp -P -- "$meta" "$captured_meta" 2>"$captured_meta.copy-error"; then
      # Teardown may unlink a task after the glob selected it but before cp opens
      # it. That task is no longer in the inventory; other copy failures remain
      # fatal rather than silently producing a partial snapshot.
      if [ ! -e "$meta" ]; then
        rm -f -- "$captured_meta" "$captured_meta.copy-error"
        continue
      fi
      cat "$captured_meta.copy-error" >&2
      snapshot_task_cleanup
      return 1
    fi
    rm -f -- "$captured_meta.copy-error"
    if [ -L "$captured_meta" ]; then
      rm -f -- "$captured_meta" && : > "$captured_meta.refused" || return 1
    fi
    SNAPSHOT_TASK_METAS[SNAPSHOT_TASK_META_COUNT]=$captured_meta
    SNAPSHOT_TASK_META_COUNT=$((SNAPSHOT_TASK_META_COUNT + 1))
  done
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[index]}
    id=$(basename "$meta" .meta)
    prefetch_task_observations "$meta" "$id" &
    pids[active]=$!
    active=$((active + 1))
    index=$((index + 1))
    if [ "$active" -ge "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY" ]; then
      snapshot_wait_current_reads "${pids[@]}" || rc=1
      pids=()
      active=0
    fi
  done
  if [ "$active" -gt 0 ]; then
    snapshot_wait_current_reads "${pids[@]}" || rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    snapshot_task_cleanup
    return 1
  fi
}

# shellcheck disable=SC2016 # jq binds the status event and observation time as function parameters.
FM_REFUSED_METADATA_JQ='
  def metadata_refused_reason: "task metadata is not a regular file";
  def refused_task($status_event; $observed):
    {id,kind:null,backend:"unknown",
     paths:{meta:{path:.paths.meta.path,present:true},
            status_log:($status_event + {path:.paths.status_log.path})},
     current_state:{state:"unknown",source:"none",detail:metadata_refused_reason,
                    raw:"",observed_at:$observed,freshness:"fresh"},
     endpoint:{target:null,exists:null,agent_alive:"unknown",status:"unknown",
               observed_at:$observed,freshness:"fresh"}};
'

task_json_one() {  # <captured-meta>
  local meta=$1 original_meta id kind harness mode yolo project worktree home projects spawn_gen backend target status_log report_path
  local remote_host remote_root current_file endpoint_file observation_line
  local pr pr_source event_json current_json endpoint_exists agent_alive meta_json status_json report_json worktree_json home_json
  local last_event_raw current_state current_source pending_decision blocked_event report_present=0 pr_from_status
  local open_decisions_tsv open_decisions_json durable_decisions_json outage_history=no daemon_reachable

  id=${meta##*/}; id=${id%.meta}
  original_meta="$STATE/$id.meta"
  if [ -f "$meta.refused" ]; then
    event_json=$(status_event_json "" "$STATE/$id.status") || return 1
    jq -n --arg id "$id" --arg path "$original_meta" --arg observed "$SNAPSHOT_NOW" --argjson event "$event_json" "$FM_REFUSED_METADATA_JQ"'
      {id:$id,paths:{meta:{path:$path},status_log:$event}}
      | refused_task($event; $observed)
    '
    return $?
  fi
  kind=$(meta_value "$meta" kind)
  [ -n "$kind" ] || kind=ship
  harness=$(meta_value "$meta" harness)
  mode=$(meta_value "$meta" mode)
  yolo=$(meta_value "$meta" yolo)
  project=$(meta_value "$meta" project)
  worktree=$(meta_value "$meta" worktree)
  home=$(meta_value "$meta" home)
  projects=$(meta_value "$meta" projects)
  spawn_gen=$(meta_value "$meta" spawn_gen)
  remote_host=$(meta_value "$meta" remote_host)
  remote_root=$(meta_value "$meta" remote_root)
  if [ -n "$remote_host" ]; then
    backend=$(meta_value "$meta" remote_backend)
    [ -n "$backend" ] || backend=unknown
    target=$(meta_value "$meta" remote_target)
  else
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
  fi
  status_log="$SNAPSHOT_TASK_DIR/$id.status"
  report_path="$SNAPSHOT_TASK_DIR/$id.report"
  pr=$(meta_value "$meta" pr)
  pr_source=meta
  if [ -z "$pr" ]; then
    pr_from_status=$(first_pr_url_in_file "$status_log" || true)
    pr=$pr_from_status
    pr_source=status_event
  fi
  if [ -z "$pr" ]; then
    pr_source=absent
  fi

  current_file="$SNAPSHOT_TASK_DIR/$id.json"
  current_json=$(<"$current_file") || {
    return 1
  }
  event_json=$(status_event_json "$status_log" "$STATE/$id.status")
  last_event_raw=$(printf '%s' "$event_json" | jq -r '.last_event.raw // ""')
  IFS=$'\t' read -r current_state current_source daemon_reachable < <(
    printf '%s' "$current_json" | jq -r '
      [.state // "", .source // "", (.daemon_reachable == true)] | @tsv'
  )

  # Durable keyed open-decision set: fold the WHOLE status stream
  # (fm-classify-lib.sh's status_open_decisions) so a later unrelated event can
  # never mask a still-open captain decision. The set is derived purely from the
  # keyed fold - never from report bodies or decision-like prose - and then
  # reconciled against the crew lifecycle.
  # Secondmates are excluded from lifecycle clearing: they are persistent and
  # multiplex many concerns onto one stream, so activity on one concern must
  # never clear another concern's keyed decision. A parked/blocked state, or a
  # non-authoritative status-log/none read on a still-live task, keeps the fold's
  # open decision surfacing.
  if [ "$kind" != secondmate ] && [ -z "$remote_host" ] \
    && { [ "$backend" = herdr ] || ! status_requires_current_launch_evidence "$backend"; }; then
    open_decisions_tsv=$(status_open_decisions "$status_log" with-outage-history)
    outage_history=${open_decisions_tsv%%$'\n'*}
    open_decisions_tsv=${open_decisions_tsv#"$outage_history"}
    open_decisions_tsv=${open_decisions_tsv#$'\n'}
  else
    open_decisions_tsv=$(status_open_decisions "$status_log")
  fi
  [ "$kind" != secondmate ] || daemon_reachable=false
  durable_decisions_json=$(printf '%s' "$open_decisions_tsv" | open_decision_rows_json "$daemon_reachable")
  open_decisions_json=$durable_decisions_json
  if [ "$kind" != secondmate ] && [ "$daemon_reachable" != true ] && [ "$outage_history" = no ] \
    && { [ "$backend" = herdr ] || [ -n "$remote_host" ] \
      || ! status_requires_current_launch_evidence "$backend"; }; then
    case "$backend:$current_source:$current_state" in
      *:run-step:unknown|herdr:pane:unknown|*:*:parked|*:*:blocked) ;;
      *:run-step:*|*:pane:*|*:*:done|*:*:failed) open_decisions_json='[]' ;;
    esac
  fi
  pending_decision=$(printf '%s' "$open_decisions_json" | jq 'if any(.[]; .verb == "needs-decision") then 1 else 0 end')
  blocked_event=$(printf '%s' "$open_decisions_json" | jq 'if any(.[]; .verb == "blocked") then 1 else 0 end')

  endpoint_exists=null
  agent_alive=not_checked
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  while IFS= read -r observation_line || [ -n "$observation_line" ]; do
    case "$observation_line" in
      endpoint_exists=*) endpoint_exists=${observation_line#*=} ;;
      agent_alive=*) agent_alive=${observation_line#*=} ;;
    esac
  done < "$endpoint_file" || {
    return 1
  }
  [ -f "$report_path" ] && report_present=1 || report_present=0
  meta_json=$(path_present_json "$original_meta" "$meta")
  status_json=$event_json
  report_json=$(path_present_json "$DATA/$id/report.md" "$report_path")
  if [ -n "$worktree" ]; then worktree_json=$(path_present_json "$worktree"); else worktree_json=$(jq -n '{path:null,present:false}'); fi
  if [ -n "$home" ] && [ -n "$remote_host" ]; then
    home_json=$(jq -n --arg path "$home" '{path:$path,present:null}')
  elif [ -n "$home" ]; then
    home_json=$(path_present_json "$home")
  else
    home_json=$(jq -n '{path:null,present:false}')
  fi

  jq -n \
    --arg id "$id" \
    --arg kind "$kind" \
    --arg harness "$harness" \
    --arg mode "$mode" \
    --arg yolo "$yolo" \
    --arg project "$project" \
    --arg worktree "$worktree" \
    --arg home "$home" \
    --arg projects "$projects" \
    --arg spawn_gen "$spawn_gen" \
    --arg backend "$backend" \
    --arg target "$target" \
    --arg remote_host "$remote_host" \
    --arg remote_root "$remote_root" \
    --arg pr "$pr" \
    --arg pr_source "$pr_source" \
    --arg agent_alive "$agent_alive" \
    --arg observed_at "$SNAPSHOT_NOW" \
    --arg last_event_raw "$last_event_raw" \
    --argjson current_state "$current_json" \
    --argjson meta_path "$meta_json" \
    --argjson status_log "$status_json" \
    --argjson report "$report_json" \
    --argjson worktree_path "$worktree_json" \
    --argjson home_path "$home_json" \
    --argjson endpoint_exists "$endpoint_exists" \
    --argjson open_decisions "$open_decisions_json" \
    --argjson durable_decisions "$durable_decisions_json" \
    --argjson pending_decision "$(bool_json "$pending_decision")" \
    --argjson blocked_event "$(bool_json "$blocked_event")" \
    --argjson report_present "$(bool_json "$report_present")" \
    '{
      id:$id,
      kind:$kind,
      harness:($harness // ""),
      mode:($mode // ""),
      yolo:($yolo // ""),
      project:($project // ""),
      spawn_gen:($spawn_gen | if . == "" then null else . end),
      backend:$backend,
      remote:(if $remote_host == "" then null else {host:$remote_host,root:$remote_root} end),
      paths:{
        meta:$meta_path,
        status_log:$status_log,
        worktree:$worktree_path,
        home:$home_path,
        report:$report
      },
      secondmate_projects:($projects | if . == "" then [] else split(",") | map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) | map(select(. != "")) end),
      current_state:($current_state | del(.daemon_reachable)
        + {observed_at:$observed_at,freshness:"fresh",durable_decisions:$durable_decisions}),
      endpoint:{target:($target | if . == "" then null else . end),exists:$endpoint_exists,agent_alive:$agent_alive,
        status:(if $endpoint_exists == false then "absent"
                elif $agent_alive == "alive" or $agent_alive == "dead" then $agent_alive
                else "unknown" end),
        observed_at:$observed_at,freshness:"fresh"},
      pr:{url:($pr | if . == "" then null else . end),source:$pr_source},
      hints:{
        pending_decision:$pending_decision,
        blocked_event:$blocked_event,
        open_decisions:$open_decisions,
        scout_report_present:$report_present,
        last_event_text:$last_event_raw
      },
      actions:(
        if $kind == "secondmate" then
          {send:"bin/fm-send.sh fm-\($id) \u0027<request>\u0027",
           watch:"read status/doc return channel; do not routinely fm-peek a secondmate for answers",
           return_channel_note:"Secondmate answers come back through status/doc paths after a marked fm-send request."}
        else
          {watch:"bin/fm-peek.sh fm-\($id)",
           steer:"bin/fm-send.sh fm-\($id) \u0027<instruction>\u0027",
           return_channel_note:null}
        end)
    }'
}

# Independent row composition uses the same cap as the preceding observations.
# Each worker reads captured inputs and writes a private row. Wait for every
# worker before combining, so a failed row cannot publish a partial inventory.
task_json_lines() {
  local meta index=0 active=0 rc=0 compose_dir document
  local -a pids=()
  compose_dir="$SNAPSHOT_TASK_DIR/composed"
  mkdir -p "$compose_dir" || return 1
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[index]}
    (trap - EXIT; task_json_one "$meta") > "$compose_dir/$index.json" &
    pids[active]=$!
    active=$((active + 1))
    index=$((index + 1))
    if [ "$active" -ge "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY" ]; then
      snapshot_wait_current_reads "${pids[@]}" || rc=1
      pids=()
      active=0
    fi
  done
  if [ "$active" -gt 0 ]; then
    snapshot_wait_current_reads "${pids[@]}" || rc=1
  fi
  [ "$rc" -eq 0 ] || return 1
  : > "$compose_dir/rows.jsonl" || return 1
  index=0
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    document=$(<"$compose_dir/$index.json") || return 1
    printf '%s\n' "$document" >> "$compose_dir/rows.jsonl" || return 1
    index=$((index + 1))
  done
  jq -s 'sort_by(.id)' "$compose_dir/rows.jsonl"
}

# A validated pending close is teardown evidence, not a missing-worker repair.
# Keep the inventory explicitly unavailable until that transition lands. Never
# exempt a replacement generation or trust a foreign/malformed close record.
snapshot_pending_teardowns_json() {
  local marker id gen current_gen captured_gen
  for marker in "$STATE"/*.backlog-close; do
    [ -f "$marker" ] || continue
    id=${marker##*/}; id=${id%.backlog-close}
    [ ! -L "$STATE/$id.meta" ] || continue
    fm_backlog_close_marker_validate "$marker" "$DATA" "$id" "$STATE" || continue
    gen=$FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN
    if [ -e "$STATE/$id.meta" ]; then
      [ -f "$STATE/$id.meta" ] || continue
      current_gen=$(meta_value "$STATE/$id.meta" spawn_gen)
      [ "$current_gen" = "$gen" ] || continue
    fi
    if [ -n "$SNAPSHOT_TASK_DIR" ] && [ -f "$SNAPSHOT_TASK_DIR/$id.meta" ]; then
      captured_gen=$(meta_value "$SNAPSHOT_TASK_DIR/$id.meta" spawn_gen)
      [ "$captured_gen" = "$gen" ] || continue
    fi
    jq -n --arg id "$id" '$id'
  done | jq -s '.'
}

# Registered custom checks can own standing in-flight watches without inventing
# worker metadata. Validate their current bytes through the watcher trust owner.
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"
registered_check_ids_json() {  # <backlog-json-file>
  local id
  while IFS= read -r id; do
    fm_custom_check_registered "$STATE" "$id" || continue
    printf '%s\n' "$id"
  done < <(jq -r '.records[]? | select(.structured and .state == "in_flight") | .id' "$1") \
    | jq -R -s 'split("\n") | map(select(. != ""))'
}

# Main-home inventory shares the home summary's orphan checks. Metadata remains
# the sole source of workers; pending teardown is disclosed as unavailable.
main_inventory_json() {  # <backlog-json-file> <tasks-json-file> <registered-check-ids-json> <secondmate-current-json-file>
  jq -n \
    --slurpfile backlog "$1" \
    --argjson pending "$PENDING_TEARDOWNS_JSON" \
    --argjson checks "$3" \
    --slurpfile secondmates "$4" \
    --slurpfile tasks "$2" '
    def transitioning: .id as $id | $pending | index($id) != null;
    def held_child($backlog): .id as $id
      | any($backlog.records[]?; .structured and .state != "done" and .id == $id
            and .hold_reason != null and .hold_kind != null);
    def check_owned: .id as $id | $checks | index($id) != null;
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]?
         | select(.state == "in_flight" and .structured) ]) as $owned_in_flight
    | ([ $owned_in_flight[]
         | select(.requires_child_metadata)
         | select(check_owned | not)
         | select(transitioning | not)
         | select(.id as $id | [$tasks[] | select(.kind != null) | .id] | index($id) | not)
         | .id ]) as $orphan_in_flight
    | ([ $tasks[]
         | select(.kind != null and .kind != "secondmate")
         | select(transitioning | not)
         | select(held_child($backlog) | not)
         | select(.id as $id | [$owned_in_flight[].id] | index($id) | not)
         | .id ]) as $unowned_children
    | ([ $tasks[]
         | select(.kind == null)
         | .id as $id
         | .current_state.detail as $reason
         | select($orphan_in_flight | index($id) == null)
         | select(all($secondmates[0].records[]?; .id != $id or .current.reason != $reason))
         | $id ]) as $refused_metadata
    | (($unstructured_current | length) == 0
       and ($orphan_in_flight | length) == 0
       and ($unowned_children | length) == 0
       and ($refused_metadata | length) == 0
       and ($pending | length) == 0) as $valid
    | (if ($unstructured_current | length) > 0 then "unstructured current backlog row"
       elif ($orphan_in_flight | length) > 0 then "in-flight backlog item has no child metadata"
       elif ($unowned_children | length) > 0 then "live child state has no in-flight backlog item"
       elif ($refused_metadata | length) > 0 then "task metadata is not a regular file: " + ($refused_metadata | join(", "))
       elif ($pending | length) > 0 then "task teardown pending: " + ($pending | join(", "))
       else null end) as $reason
    | {
        valid:$valid,
        reason:$reason,
        orphan_in_flight:$orphan_in_flight,
        unowned_current:$unowned_children,
        refused_metadata:$refused_metadata,
        unstructured_current_count:($unstructured_current | length)
      }'
}

# Project one home's canonical structured inventory into the bounded shape a
# validated parent read needs. It does not collect nested inventory.
# shellcheck disable=SC2016 # jq binds the inventory parameters and reduction variables.
FM_BACKLOG_INVENTORY_JQ_DEFS='
  def mark_inventory_unavailable($surfaces):
    .omitted |= map(select(.surface as $surface | $surfaces | index($surface) == null))
    | reduce $surfaces[] as $surface
        (.; .counts[$surface] = null | .omitted += [{surface:$surface,count:null}]);
  def disclose_backlog_gaps($kind):
    if $kind == "missing_backlog" then
      mark_inventory_unavailable(["active_children","decisions_open","holds","queued","landed"])
    elif $kind == "unstructured_current" then
      mark_inventory_unavailable(["active_children","decisions_open","holds","queued"])
    else . end;
'

secondmate_home_summary_json() {  # <backlog-json-file> <tasks-json-file> <registered-check-ids-json>
  jq -n \
    --arg generated "$SNAPSHOT_NOW" \
    --argjson generated_epoch "$SNAPSHOT_EPOCH" \
    --arg home "$FM_HOME" \
    --argjson child_n "$FM_SNAPSHOT_SECONDMATE_CHILDREN" \
    --argjson queued_n "$FM_SNAPSHOT_SECONDMATE_QUEUED" \
    --argjson decisions_n "$FM_SNAPSHOT_SECONDMATE_DECISIONS" \
    --argjson landed_n "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" \
    --slurpfile backlog "$1" \
    --argjson pending "$PENDING_TEARDOWNS_JSON" \
    --argjson checks "$3" \
    --slurpfile tasks "$2" "$FM_LANDED_JQ_DEFS$FM_BACKLOG_INVENTORY_JQ_DEFS"'
    def transitioning: .id as $id | $pending | index($id) != null;
    def held_child($backlog): .id as $id
      | any($backlog.records[]?; .structured and .state != "done" and .id == $id
            and .hold_reason != null and .hold_kind != null);
    def check_owned: .id as $id | $checks | index($id) != null;
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | def trunc($n):
      tostring | gsub("\\s+"; " ")
      | if length > $n then .[:$n] + "…" else . end;
    def filed_epoch:
      (.since // null) as $filed
      | if ($filed | type) != "string" then null
        elif ($filed | test("T")) then try ($filed | fromdateiso8601) catch null
        else try (($filed + "T00:00:00Z") | fromdateiso8601) catch null end;
    def newest_filed_first:
      to_entries
      | sort_by((.value | filed_epoch) as $epoch
          | if $epoch == null then [1, 0, .key] else [0, -$epoch, .key] end)
      | map(.value);
    ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]? | select(.state == "in_flight" and .structured) ]) as $owned_in_flight
    | ([ $backlog.records[]?
         | select(.structured and
             (.hold_bucket != null or .state == "queued" or
              (.state == "in_flight" and .current_role == "held"
               and (.id as $id
                    | any($tasks[]; .id == $id and .current_state.state == "working") | not)))) ]) as $queued_all
    | ([ $backlog.records[]? | select(.id != null and .title != null)
         | {key:(.id | tostring), value:.title} ] | from_entries) as $home_titles
    | ([ $queued_all[]
         | select(.captain_actionable == true)
         | {id,key:.id,verb:"captain-hold",summary:(.title | trunc(160)),
            reason:(.hold_reason | trunc(160)),
            hold_until:(.hold_until // null),
            hold_bucket:(.hold_bucket // null),
            hold_age_days:(.hold_age_days // null),source:"backlog"} ]) as $captain_holds_all
    | ([ $backlog.records[]? | select(landed_record)
         | {id:(.id | trunc(120)),title:(.title | trunc(120)),
            repo:((.repo // null) | if . == null then null else trunc(120) end),
            kind:((.kind // null) | if . == null then null else trunc(40) end),
            hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
            pr_url:((.pr_url // null) | if . == null then null else trunc(500) end),
            report_path:((.report_path // null) | if . == null then null else trunc(500) end),
            local_note:((.local_note // null) | if . == null then null else trunc(120) end),
            since:((.since // null) | if . == null then null else trunc(40) end),completion} ]
       | sort_by([(.completion.date // ""), .id]) | reverse) as $landed_all
    | ([ $tasks[] | select(.kind == null or (held_child($backlog) | not))
                    | select(.current_state.state == "unknown") ]) as $unknown_children
    | ([ $owned_in_flight[]
         | select(.requires_child_metadata)
         | select(check_owned | not)
         | select(transitioning | not)
         | select(.id as $id | [$tasks[] | select(.kind != null) | .id] | index($id) | not) ]) as $orphan_in_flight
    | ([ $tasks[]
         | select(.kind != null and .kind != "secondmate")
         | select(held_child($backlog) | not)
         | select(transitioning | not)
         | select(.id as $id | [$owned_in_flight[].id] | index($id) | not)
         | {id,state:.current_state.state} ]) as $unowned_children
    | ([ $owned_in_flight[] as $work
         | $tasks[]
         | select(.kind != "secondmate")
         | select(held_child($backlog) | not)
         | select(transitioning | not)
         | select(.id == $work.id and (.current_state.state == "done" or .current_state.state == "failed"))
         | {id,state:.current_state.state} ]) as $terminal_in_flight
    | ([if $backlog.present != true then
          {kind:"missing_backlog",ids:[],reason:"missing structured backlog"}
        else empty end,
        if ($unstructured_current | length) > 0 then
          {kind:"unstructured_current",ids:[],reason:"unstructured current backlog row"}
        else empty end,
        if ($orphan_in_flight | length) > 0 then
          {kind:"orphan_in_flight",ids:($orphan_in_flight | map(.id)),
           reason:("in-flight backlog item has no child metadata: " + ($orphan_in_flight | map(.id) | join(", ")))}
        else empty end,
        if ($unowned_children | length) > 0 then
          {kind:"unowned_current",ids:($unowned_children | map(.id)),
           reason:("live child state has no in-flight backlog item: " +
                   ($unowned_children | map(.id + "=" + .state) | join(", ")))}
        else empty end,
        if ($terminal_in_flight | length) > 0 then
          {kind:"terminal_in_flight",ids:($terminal_in_flight | map(.id)),
           reason:("in-flight backlog item has terminal child state: " +
                   ($terminal_in_flight | map(.id + "=" + .state) | join(", ")))}
        else empty end]) as $strict_invalidities
    | ([ $owned_in_flight[] as $work
         | select($work.current_role != "program")
         | $tasks[]
         | select(.id == $work.id and .current_state.state == "working")
         | {id,kind,state:.current_state.state,
            repo:(($work.repo // .project // null) | if . == null then null else trunc(120) end),
            name:(($work.title // null) | if . == null then null else trunc(70) end),
            source:.current_state.source,
            doing:((.current_state.detail // "") | trunc(120))} ]) as $active_all
    | ($captain_holds_all
       + ([ $tasks[] as $t | ($t.hints.open_decisions // [])[]
            | {id:$t.id,key,verb,summary:(.summary | trunc(160)),reason:null,source:"status"} ])) as $decisions_all
    | any($tasks[]; .paths.status_log.available == false) as $decisions_unavailable
    | ([ $queued_all[]
         | select((.unresolved_blocker_ids | length) > 0 or (.hold_reason != null and .hold_kind != null))
         | {id:(.id | trunc(120)),title:(.title | trunc(90)),
            blocked_by:((.unresolved_blocker_ids | join(",")) | if . == "" then null else trunc(120) end),
            blocked_by_ids:(.blocked_by_ids | map(trunc(120))),
            unresolved_blocker_ids:(.unresolved_blocker_ids | map(trunc(120))),
            reason:((.hold_reason // .blocked_reason // "blocked") | trunc(120)),source:"backlog"} ]
       + [ $owned_in_flight[] as $work
           | $tasks[]
           | select(.id == $work.id and (.current_state.state == "parked" or .current_state.state == "paused" or .current_state.state == "blocked"))
           | select(($work.hold_reason != null and $work.hold_kind != null) | not)
           | {id,title:((.backlog.title // .id) | trunc(90)),blocked_by:null,
              blocked_by_ids:[],unresolved_blocker_ids:[],
              reason:((.current_state.detail // .current_state.state) | trunc(120)),source:"child-state"} ]) as $holds_all
    | ($backlog.present == true
       and ($unstructured_current | length) == 0
       and ($unknown_children | length) == 0
       and ($orphan_in_flight | length) == 0
       and ($unowned_children | length) == 0
       and ($terminal_in_flight | length) == 0
       and ($pending | length) == 0) as $valid
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0].reason
       elif ($unknown_children | length) > 0 then
         "child current state unavailable: " + ($unknown_children | map(.id) | join(", "))
       elif ($pending | length) > 0 then "task teardown pending: " + ($pending | join(", "))
       else null end) as $reason
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0] | del(.reason)
       elif ($unknown_children | length) > 0 then {kind:"child_current_unavailable",ids:($unknown_children | map(.id))}
       elif ($pending | length) > 0 then {kind:"child_current_unavailable",ids:$pending}
       else {kind:null,ids:[]} end) as $invalidity
    | (if ($valid | not)
          and (($unknown_children | length) > 0
               or (["orphan_in_flight","unowned_current","terminal_in_flight"]
                   | index($invalidity.kind) | not))
       then "unknown"
       elif any($decisions_all[]; .verb == "needs-decision" or .verb == "captain-hold") then "captain_decision"
       elif ($active_all | length) > 0 then "active_child_work"
       elif ($holds_all | length) > 0 then "externally_held"
       else "no_active_work" end) as $state
    | {
        schema:"fm-secondmate-home-summary.v1",
        hold_classifier_schema:"fm-captain-hold-buckets.v1",
        generated:$generated,
        generated_epoch:$generated_epoch,
        home:$home,
        valid:$valid,
        reason:$reason,
        invalidity:$invalidity,
        state:$state,
        active_children:$active_all[:$child_n],
        decisions_open:$decisions_all[:$decisions_n],
        holds:$holds_all[:$queued_n],
        queued:([$queued_all[] | {id:(.id | trunc(120)),title:(.title | trunc(120)),
          blocked_by:((.blocked_by // null) | if . == null then null else trunc(120) end),
          blocked_by_ids:((.blocked_by_ids // []) | map(trunc(120))),
          unresolved_blocker_ids:((.unresolved_blocker_ids // []) | map(trunc(120))),
          blockers:[(.unresolved_blocker_ids // [])[] | tostring
            | {id:., title:(($home_titles[.] // null) | if . == null then null else trunc(120) end)}],
          blocked_reason:((.blocked_reason // null) | if . == null then null else trunc(160) end),
          hold_reason:((.hold_reason // null) | if . == null then null else trunc(160) end),
          hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
          hold_until:((.hold_until // null) | if . == null then null else trunc(40) end),
          hold_bucket:(.hold_bucket // null),
          hold_age_days:(.hold_age_days // null),
          hold_set:((.hold_set // null) | if . == null then null else trunc(40) end),
          captain_actionable:(.captain_actionable // false),
          repo:((.repo // null) | if . == null then null else trunc(120) end),
          kind:((.kind // null) | if . == null then null else trunc(40) end),
          pr_url:((.pr_url // null) | if . == null then null else trunc(500) end),
          report_path:((.report_path // null) | if . == null then null else trunc(500) end),
          since:((.since // null) | if . == null then null else trunc(40) end)}]
          | ((map(select(.captain_actionable != true)) | newest_filed_first)
             + (map(select(.captain_actionable == true)) | newest_filed_first))
          | .[:$queued_n]),
        landed:(if $landed_n == 0 then $landed_all else $landed_all[:$landed_n] end),
        endpoints:([$tasks[] | {id,state:.current_state.state,source:.current_state.source,
          endpoint:(.endpoint + {target:((.endpoint.target // null) | if . == null then null else trunc(240) end)})}][:$child_n]),
        counts:{
          active_children:($active_all | length),
          decisions_open:(if $decisions_unavailable then null else ($decisions_all | length) end),
          holds:($holds_all | length),
          queued:($queued_all | length),
          landed:($landed_all | length),
          endpoints:($tasks | length)
        },
        omitted:[
          (if ($active_all | length) > $child_n then {surface:"active_children",count:(($active_all | length) - $child_n)} else empty end),
          (if $decisions_unavailable then {surface:"decisions_open",count:null}
           elif ($decisions_all | length) > $decisions_n then {surface:"decisions_open",count:(($decisions_all | length) - $decisions_n)}
           else empty end),
          (if ($queued_all | length) > $queued_n then {surface:"queued",count:(($queued_all | length) - $queued_n)} else empty end),
          (if ($tasks | length) > $child_n then {surface:"endpoints",count:(($tasks | length) - $child_n)} else empty end),
          (if $landed_n > 0 and ($landed_all | length) > $landed_n then {surface:"landed",count:(($landed_all | length) - $landed_n)} else empty end)
        ]
      }
    | disclose_backlog_gaps($invalidity.kind)'
}

# Current registered-secondmate aggregation.
# The validated home summary is canonical.
# Parent status and bounded terminal capture remain untrusted supplemental evidence
# with explicit provenance, and can only produce a contradiction or unknown fallback.
FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=${FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME:-10}
case "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" in ''|*[!0-9]*) FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=10 ;; esac

# GNU stat treats -f as a filesystem-report command, so a BSD-first fallback can
# pollute arithmetic input before failing. Select the platform syntax once.
if [ "$(uname 2>/dev/null || true)" = Darwin ]; then
  SNAPSHOT_STAT_STYLE=bsd
  file_mtime_epoch() { /usr/bin/stat -f '%m' "$1" 2>/dev/null || true; }
  file_mode_octal() { /usr/bin/stat -f '%Lp' "$1" 2>/dev/null || true; }
else
  SNAPSHOT_STAT_STYLE=gnu
  file_mtime_epoch() { stat -c '%Y' "$1" 2>/dev/null || true; }
  file_mode_octal() { stat -c '%a' "$1" 2>/dev/null || true; }
fi

registry_secondmates_json() {
  local reg="$DATA/secondmates.md" out rc reason mode script parse_filter output_filter
  if [ ! -f "$reg" ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      '{present:false,available:true,complete:true,reason:null,provenance:"registered-table",path:$path,freshness:{status:"fresh",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  mode=$(file_mode_octal "$reg")
  if [ -z "$mode" ] || [ $((8#$mode & 0444)) -eq 0 ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      --arg reason "registered secondmate table is unreadable" \
      '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    f=$1
    max_lines=$2
    max_bytes=$3
    max_records=$4
    path=$5
    observed=$6
    parse_filter=$7
    output_filter=$8
    [ "$max_bytes" -gt 0 ] && [ "$max_bytes" -lt 9223372036854775807 ] || exit 3
    content=$(
      set -o pipefail
      LC_ALL=C head -c "$((10#$max_bytes + 1))" "$f" | (
        if IFS= read -r -d "" prefix; then exit 3; fi
        printf "%s\036" "$prefix"
      )
    ) || exit 3
    content=${content%$'\036'}
    bytes=$(printf "%s" "$content" | LC_ALL=C wc -c | tr -d " ")
    byte_truncated=false
    if [ "$bytes" -gt "$max_bytes" ]; then
      byte_truncated=true
      content=$(
        LC_ALL=C
        printf "%s\036" "${content%?}"
      )
      content=${content%$'\036'}
      complete=${content%$'\n'*}
      if [ "$complete" != "$content" ]; then
        content="$complete"$'\n'
      else
        content=
      fi
    fi
    lines=$(printf "%s" "$content" | awk "END {print NR+0}")
    line_truncated=false
    if [ "$lines" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s" "$content" | LC_ALL=C head -n "$max_lines" && printf "\036") || exit 3
    window=${window%$'\036'}
    lines_in_window=$(printf "%s" "$window" | awk "END {print NR+0}")
    records=$(printf "%s" "$window" | jq -Rn "$parse_filter") || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    records_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then records_truncated=true; fi
    printf "%s" "$records" | jq \
      --arg path "$path" --arg observed "$observed" \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson records_truncated "$records_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" "$output_filter"
BASH
  )
  parse_filter=$(cat <<'JQ'
      [ inputs
        | select(startswith("- "))
        | (capture("^- (?<id>[^[:space:]]+)")?) as $id
        | select($id != null)
        | ([capture("^.*\\(host:[[:space:]]*(?<host>[^;)]*);[[:space:]]*root:[[:space:]]*(?<root>[^;)]*);[[:space:]]*home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $remote
        | ([capture("^.*\\(home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $local
        | ($local // $remote) as $route
        | (($local == null) and ($remote != null)) as $is_remote
        | {id:$id.id,home:($route.home // null),host:(if $is_remote then $remote.host else null end),root:(if $is_remote then $remote.root else null end),
           remote:$is_remote,registered:true,
           registry_error:(if $route == null or ($route.home | length) == 0 then "registry entry has no home" else null end)} ]
      | group_by(.id)
      | map(if length > 1 then .[0] + {registry_error:"duplicate secondmate id in registry"} else .[0] end)
JQ
  )
  output_filter=$(cat <<'JQ'
      {present:true,available:true,reason:null,provenance:"registered-table",path:$path,
       freshness:{status:"fresh",observed_at:$observed},
       records:(if length > $max_records then .[:$max_records] else . end
         | if $byte_truncated or $line_truncated then
             map(if .remote == false and .registry_error == null then
                   .registry_error = "incomplete registered secondmate table cannot verify a unique local route"
                 else . end)
           else . end),
       input_truncated:($byte_truncated or $line_truncated),records_truncated:$records_truncated,
       complete:(($byte_truncated or $line_truncated or $records_truncated) | not),
       reasons:[
         (if $byte_truncated then "byte_limit" else empty end),
         (if $line_truncated then "line_limit" else empty end),
         (if $records_truncated then "record_limit" else empty end)
       ],lines_in_window:$lines_in_window,records_in_window:$records_in_window}
JQ
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_REGISTRY_TIMEOUT" bash -c "$script" \
    fm-secondmate-registry "$reg" "$FM_SNAPSHOT_REGISTRY_LINES" \
    "$FM_SNAPSHOT_REGISTRY_BYTES" "$FM_SNAPSHOT_REGISTRY_RECORDS" "$reg" "$SNAPSHOT_NOW" \
    "$parse_filter" "$output_filter" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    .available == true and (.records | type) == "array"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="registered secondmate table read timed out" \
    || reason="registered secondmate table is unreadable"
  jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
    '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

# The remote ledger collector is the one cross-home read path used by the
# default snapshot. It writes every remote result to a private file, launches
# all sampled homes together, and places the whole collector process group under
# fm-timeout-lib's single fleet-wide deadline. A timed-out child therefore cannot
# survive the snapshot and convoy a later read.
SNAPSHOT_COLLECT_DIR=
SNAPSHOT_CACHE_AVAILABLE=0
SNAPSHOT_COLLECTION_TIMED_OUT=0

summary_file_read() {  # <file> <expected-home> <output-file>
  local summary
  summary=$(fm_home_summary_read "$1" "$2" 2>/dev/null) || return 1
  printf '%s\n' "$summary" > "$3"
}

summary_file_oversized() {  # <file>
  local bytes
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$1" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ]
}

snapshot_cache_prepare() {
  local mode
  SNAPSHOT_CACHE_AVAILABLE=0
  if [ -e "$FM_SNAPSHOT_CACHE_DIR" ] || [ -L "$FM_SNAPSHOT_CACHE_DIR" ]; then
    [ -d "$FM_SNAPSHOT_CACHE_DIR" ] && [ ! -L "$FM_SNAPSHOT_CACHE_DIR" ] || return 1
    mode=$(file_mode_octal "$FM_SNAPSHOT_CACHE_DIR")
    case "$mode" in ''|*[!0-7]*) return 1 ;; esac
    [ $((8#$mode & 077)) -eq 0 ] || return 1
  else
    [ -d "$(dirname "$FM_SNAPSHOT_CACHE_DIR")" ] || return 1
    (umask 077; mkdir "$FM_SNAPSHOT_CACHE_DIR") 2>/dev/null || return 1
  fi
  SNAPSHOT_CACHE_AVAILABLE=1
}

snapshot_route_cache_path() {  # <id> <host> <home>
  local id=$1 host=$2 home=$3 key
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  if command -v shasum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | shasum -a 256 | awk '{print $1}') || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | sha256sum | awk '{print $1}') || return 1
  else
    return 1
  fi
  case "$key" in ''|*[!A-Fa-f0-9]*) return 1 ;; esac
  [ "${#key}" -eq 64 ] || return 1
  printf '%s/%s.json\n' "$FM_SNAPSHOT_CACHE_DIR" "$key"
}

snapshot_cache_store() {  # <summary-json-file> <destination>
  local summary_file=$1 destination=$2 tmp
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$destination" in "$FM_SNAPSHOT_CACHE_DIR"/*) ;; *) return 1 ;; esac
  [ ! -L "$destination" ] || return 1
  tmp=$(umask 077; mktemp "$FM_SNAPSHOT_CACHE_DIR/.summary.XXXXXX") || return 1
  if cp -- "$summary_file" "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$destination"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

prepare_remote_summary_collection() {  # <sampled-row-json-lines>
  local rows=$1 manifest collector row id home host cache_path remote_rows rc slot=0
  SNAPSHOT_COLLECT_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-ledgers.XXXXXX") || return 1
  snapshot_cache_prepare || true
  manifest="$SNAPSHOT_COLLECT_DIR/manifest.jsonl"
  : > "$manifest"
  remote_rows=$(printf '%s\n' "$rows" | jq -c '
    select(.registered == true and .remote == true and (.registry_error // "") == "")
    | select((.id | type) == "string" and (.id | test("^[A-Za-z0-9][A-Za-z0-9._-]*$")))
    | select((.host | type) == "string" and (.host | length) > 0 and (.host | test("[[:cntrl:]]") | not))
    | select((.home | type) == "string" and (.home | startswith("/")) and (.home | test("[[:cntrl:]]") | not))') || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home')
    host=$(printf '%s' "$row" | jq -r '.host')
    cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
    slot=$((slot + 1))
    jq -cn --arg id "$id" --arg home "$home" --arg cache "$cache_path" --argjson slot "$slot" \
      '{id:$id,home:$home,cache:$cache,slot:$slot}' >> "$manifest" || return 1
  done <<EOF
$remote_rows
EOF
  [ -s "$manifest" ] || return 0

  collector="$SNAPSHOT_COLLECT_DIR/collect.sh"
  cat > "$collector" <<'BASH'
#!/usr/bin/env bash
set -u
script_dir=$1
manifest=$2
out_dir=$3
max_bytes=$4
FM_SNAPSHOT_SECONDMATE_MAX_BYTES=$max_bytes
. "$script_dir/fm-home-summary-lib.sh"

bounded_collect() {  # <output> <error> <command...>
  local output=$1 error=$2 producer_rc bytes
  shift 2
  "$@" 2> "$error" | LC_ALL=C head -c "$((max_bytes + 1))" > "$output"
  producer_rc=${PIPESTATUS[0]}
  bytes=$(LC_ALL=C wc -c < "$output" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 75
  return "$producer_rc"
}

collect_one() {  # <manifest-row>
  local row=$1 id home cache slot fetch status
  id=$(printf '%s' "$row" | jq -r '.id') || return
  home=$(printf '%s' "$row" | jq -r '.home') || return
  cache=$(printf '%s' "$row" | jq -r '.cache') || return
  slot=$(printf '%s' "$row" | jq -r '.slot') || return
  fetch="$out_dir/$slot.fetch"
  status="$out_dir/$slot.status"
  if bounded_collect "$fetch" "$out_dir/$slot.fetch.err" \
      "$script_dir/fm-on.sh" "$id" fm-remote-file.sh get state/home-summary.json "$max_bytes" \
      && fm_home_summary_read "$fetch" "$home" >/dev/null 2>&1; then
    printf 'fresh\n' > "$status"
    return
  fi
  if [ -n "$cache" ] && fm_home_summary_read "$cache" "$home" >/dev/null 2>&1; then
    printf 'cached\n' > "$status"
    return
  fi
  printf 'failed\n' > "$status"
}

while IFS= read -r row; do
  [ -n "$row" ] || continue
  collect_one "$row" &
done < "$manifest"
wait
BASH
  chmod 700 "$collector"
  SNAPSHOT_COLLECTION_TIMED_OUT=0
  if fm_run_timed "$FM_SNAPSHOT_BUDGET" bash "$collector" \
      "$SCRIPT_DIR" "$manifest" "$SNAPSHOT_COLLECT_DIR" "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"; then
    :
  else
    rc=$?
    [ "$rc" -eq 124 ] && SNAPSHOT_COLLECTION_TIMED_OUT=1
  fi
  return 0
}

snapshot_summary_age() {  # <summary-json-file>
  local generated age
  generated=$(jq -r '.generated_epoch' "$1" 2>/dev/null || true)
  case "$generated" in ''|*[!0-9]*) printf 'null\n'; return ;; esac
  age=$((SNAPSHOT_EPOCH - generated))
  [ "$age" -lt 0 ] && age=0
  printf '%s\n' "$age"
}

snapshot_collection_cleanup() {
  [ -z "$SNAPSHOT_COLLECT_DIR" ] || rm -rf -- "$SNAPSHOT_COLLECT_DIR"
  SNAPSHOT_COLLECT_DIR=
}
snapshot_cleanup() {
  snapshot_task_cleanup
  snapshot_collection_cleanup
  cleanup_json_files
}
trap snapshot_cleanup EXIT

bounded_parent_activities_json() {  # <status-file> <available>
  local f=$1 out rc reason script
  if [ "$2" = false ]; then
    jq -n '{records:[],available:false,input_truncated:false,retained_truncated:false,reasons:["read_failed"],lines_in_window:0,records_in_window:0}'
    return
  fi
  if [ ! -f "$f" ]; then
    jq -n '{records:[],available:true,input_truncated:false,retained_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    classify=$1
    f=$2
    max_lines=$3
    max_bytes=$4
    max_records=$5
    stat_style=$6
    . "$classify"
    if [ "$stat_style" = bsd ]; then
      size=$(/usr/bin/stat -f "%z" "$f" 2>/dev/null) || exit 3
    else
      size=$(stat -c "%s" "$f" 2>/dev/null) || exit 3
    fi
    content=$(LC_ALL=C tail -c "$max_bytes" "$f") || exit 3
    byte_truncated=false
    if [ "$size" -gt "$max_bytes" ]; then
      byte_truncated=true
      complete=${content#*$'\n'}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines_in_chunk=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines_in_chunk=0
    fi
    line_truncated=false
    if [ "$lines_in_chunk" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C tail -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | status_open_activities - \
      | jq -R -s '[splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
          | select(. != null)]') || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    retained_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then retained_truncated=true; fi
    printf "%s" "$records" | jq \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson retained_truncated "$retained_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" '
        {records:(if length > $max_records then .[-$max_records:] else . end),
         available:true,
         input_truncated:($byte_truncated or $line_truncated),
         retained_truncated:$retained_truncated,
         reasons:[
           (if $byte_truncated then "byte_limit" else empty end),
           (if $line_truncated then "line_limit" else empty end),
           (if $retained_truncated then "activity_limit" else empty end)
         ],
         lines_in_window:$lines_in_window,
         records_in_window:$records_in_window}'
BASH
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT" bash -c "$script" \
    fm-parent-activities "$SCRIPT_DIR/fm-classify-lib.sh" "$f" \
    "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES" "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES" \
    "$FM_SNAPSHOT_PARENT_ACTIVITIES" "$SNAPSHOT_STAT_STYLE" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    (.records | type) == "array" and (.available | type) == "boolean"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="timeout" || reason="read_failed"
  jq -n --arg reason "$reason" \
    '{records:[],available:false,input_truncated:false,retained_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

terminal_evidence_json() {  # <parent-task-json> <event-note> <evidence-contradicts> <skip-reason>
  local task=$1 note=$2 evidence_contradicts=$3 reason=$4 backend target exists expected out rc clean bytes lines seen=false contradiction=false remote_host id captured_meta
  if [ -n "$reason" ]; then
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return
  fi
  backend=$(printf '%s' "$task" | jq -r '.backend // ""')
  target=$(printf '%s' "$task" | jq -r '.endpoint.target // ""')
  exists=$(printf '%s' "$task" | jq -r '.endpoint.exists')
  remote_host=$(printf '%s' "$task" | jq -r '.remote.host // ""')
  id=$(printf '%s' "$task" | jq -r '.id // ""')
  if [ -n "$remote_host" ]; then
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "remote terminal evidence is not collected by the primary" \
      '{provenance:"remote-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  expected="fm-$id"
  if [ -z "$target" ] || [ "$exists" = false ]; then
    [ "$exists" = false ] && reason="recorded endpoint is absent" || reason="no recorded endpoint"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
  if [ ! -f "$captured_meta" ] || ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  # shellcheck disable=SC2016 # Positional parameters expand inside the child bash, not here.
  out=$(fm_run_timed "$FM_SNAPSHOT_TERMINAL_TIMEOUT" env FM_BACKEND_HERDR_ENDPOINT_META="$captured_meta" bash -c \
    '. "$1"; fm_backend_capture "$2" "$3" "$4" "$5" | LC_ALL=C head -c "$6"; rc=${PIPESTATUS[0]}; [ "$rc" -eq 141 ] && rc=0; exit "$rc"' \
    fm-terminal-capture "$SCRIPT_DIR/fm-backend.sh" "$backend" "$target" "$FM_SNAPSHOT_TERMINAL_LINES" "$expected" "$FM_SNAPSHOT_TERMINAL_BYTES" 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 124 ] && reason="terminal capture timed out" || reason="terminal capture unavailable"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  if ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  clean=$(printf '%s' "$out" | tail -n "$FM_SNAPSHOT_TERMINAL_LINES" | LC_ALL=C head -c "$FM_SNAPSHOT_TERMINAL_BYTES")
  if command -v perl >/dev/null 2>&1; then
    clean=$(printf '%s' "$clean" | perl -pe 's/\e\[[0-?]*[ -\/]*[@-~]//g; s/[^\x09\x0A\x0D\x20-\x7E]//g')
  else
    clean=$(printf '%s' "$clean" | LC_ALL=C tr -cd '\11\12\15\40-\176')
  fi
  bytes=$(printf '%s' "$clean" | LC_ALL=C wc -c | tr -d ' ')
  if [ -n "$clean" ]; then
    lines=$(printf '%s\n' "$clean" | wc -l | tr -d ' ')
  else
    lines=0
  fi
  if [ -n "$note" ]; then
    case "$clean" in *"$note"*) seen=true ;; esac
  fi
  if [ "$seen" = true ] && [ "$evidence_contradicts" = true ]; then contradiction=true; fi
  jq -n \
    --arg observed "$SNAPSHOT_NOW" \
    --argjson lines "$lines" \
    --argjson bytes "$bytes" \
    --argjson seen "$seen" \
    --argjson contradiction "$contradiction" \
    '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:true,observed_at:$observed,freshness:"fresh",reason:null,lines:$lines,bytes:$bytes,event_note_seen:$seen,contradiction:$contradiction}'
}

parent_evidence_reconciliation_json() {  # <summary-json-file> <activities-json> <decisions-json>
  jq -n --slurpfile summary "$1" --argjson activities "$2" --argjson decisions "$3" '
    ($summary[0]) as $summary
    |
    def keyed: . != null and . != "" and . != "default";
    def result($e; $matches; $complete; $surface):
      $e + {
        verdict:(if ($e.key | keyed | not) then "inconclusive"
                 elif ($matches | length) > 0 then "corroborates"
                 elif $complete then "contradicts"
                 else "inconclusive" end),
        compared_to:$surface,
        matched:(if ($e.key | keyed) then ($matches[0] // null) else null end)
      };
    ([ $activities[] as $e
       | if $e.verb == "working" then
           ([ $summary.active_children[]
              | select(if ($e.key | keyed) then .id == $e.key else true end)
              | {surface:"active_children",id,key:null,verb:"working"}]) as $matches
           | result($e; $matches;
               $summary.counts.active_children == ($summary.active_children | length);
               "active_children")
         elif $e.verb == "paused" then
           ([ $summary.holds[]
              | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
              | {surface:"holds",id,key:(.blocked_by // null),verb:"paused"}]) as $matches
           | result($e; $matches;
               $summary.counts.holds == ($summary.holds | length);
               "holds")
         else
           $e + {verdict:"inconclusive",compared_to:null,matched:null}
         end ]) as $activity_results
    | ([ $decisions[] as $e
         | if $e.verb == "needs-decision" then
             ([ $summary.decisions_open[]
                | select(.verb == "needs-decision")
                | select(if ($e.key | keyed) then .key == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]) as $matches
             | result($e; $matches;
                 $summary.counts.decisions_open == ($summary.decisions_open | length);
                 "decisions_open")
           elif $e.verb == "blocked" then
             ([ $summary.decisions_open[]
                | select(.verb == "blocked")
                | select(if ($e.key | keyed) then .key == $e.key or .id == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]
              + [ $summary.holds[]
                  | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
                  | {surface:"holds",id,key:(.blocked_by // null),verb:"blocked"}]) as $matches
             | result($e; $matches;
                 ($summary.counts.decisions_open == ($summary.decisions_open | length)
                  and $summary.counts.holds == ($summary.holds | length));
                 "decisions_open_or_holds")
           else
             $e + {verdict:"inconclusive",compared_to:null,matched:null}
           end ]) as $decision_results
    | {provenance:"parent-status-keyed-fold",trust:"untrusted-supplement",
       activities:$activity_results,decisions:$decision_results,
       contradiction:any(($activity_results + $decision_results)[]; .verdict == "contradicts"),
       inconclusive:any(($activity_results + $decision_results)[]; .verdict == "inconclusive")}'
}

# shellcheck disable=SC2016 # jq binds the appended definitions' parameters and filter variables.
FM_SECONDMATE_DURABLE_JQ_DEFS="$FM_BACKLOG_INVENTORY_JQ_DEFS"'
  def inventory_gap($surface):
    [0, ((.counts[$surface] // 0) - (.[$surface] | length)),
     (.omitted[] | select(.surface == $surface) | .count)] | max;
  def inventory_count($gap; $rows):
    if $gap > 0 then null else ($rows | length) end;
  def inventory_unavailable($surface):
    any(.omitted[] | objects; .surface == $surface and .count == null);
  def withhold_inventory($surfaces):
    reduce $surfaces[] as $surface (.; .[$surface] = [])
    | mark_inventory_unavailable($surfaces);
  def withhold_all_inventory:
    withhold_inventory(["active_children","endpoints","decisions_open","holds","queued","landed"]);
  def discard_current_evidence:
    .current.reason as $reason
    | .current.state = "unknown" | .reconcile_inventory = null | .contradiction = false
    | del(.parent_event.reconciliation)
    | .terminal_evidence += {captured:false,freshness:"unknown",reason:$reason,
                             lines:0,bytes:0,event_note_seen:false,contradiction:false};
  def retain_durable_inventory($backlog_readable):
    inventory_unavailable("decisions_open") as $decisions_unavailable
    | ((.provenance.parent_event_role != "fallback-only-not-current")
       and (.counts.active_children != 0 or (.active_children | length) > 0)) as $may_hide_held_rows
    | ([ ("queued", "holds") as $surface
         | select($may_hide_held_rows or inventory_unavailable($surface)) | $surface ]) as $unavailable
    | (inventory_gap("decisions_open") + (.decisions_open | length)) as $decisions_total
    | (inventory_gap("holds") + (.holds | length)) as $holds_total
    | (inventory_gap("queued") + (.queued | length)) as $queued_total
    | .invalidity |= (if .kind == "missing_backlog" or .kind == "unstructured_current"
                          or .kind == "orphan_in_flight" then . else null end)
    | .decisions_open |= map(select($backlog_readable and .source == "backlog" and .verb == "captain-hold"))
    | .queued |= map(select($backlog_readable and (.hold_bucket != null
        or (has("hold_kind") and .hold_kind == null)
        or (has("hold_reason") and .hold_reason == null))))
    | ([(.queued[].id, .decisions_open[].id) | select(length <= 120 and (test("[[:space:]]") | not))]
       | unique) as $durable_ids
    | .holds |= map(select(.source == "backlog" and (.id as $id | $durable_ids | index($id) != null)))
    | . as $inventory
    | ($decisions_total - ($inventory.decisions_open | length)) as $decisions_gap
    | ($holds_total - ($inventory.holds | length)) as $holds_gap
    | ($queued_total - ($inventory.queued | length)) as $queued_gap
    | .counts += {decisions_open:(if $decisions_unavailable then null else inventory_count($decisions_gap; $inventory.decisions_open) end),
                  holds:inventory_count($holds_gap; $inventory.holds),
                  queued:inventory_count($queued_gap; $inventory.queued),
                  landed:($inventory.counts.landed // ($inventory.landed | length))}
    | .omitted |= (map(select(.surface == "landed"))
        + [({surface:"queued",count:$queued_gap}, {surface:"holds",count:$holds_gap}) | select(.count > 0)]
        + [if $decisions_unavailable then {surface:"decisions_open",count:null}
           elif $decisions_gap > 0 then {surface:"decisions_open",count:$decisions_gap} else empty end])
    | withhold_inventory(["active_children","endpoints"])
    | mark_inventory_unavailable($unavailable)
    | disclose_backlog_gaps(.invalidity.kind)
    | discard_current_evidence
    | .provenance += {summary_valid:false,trust:"partial-structured",parent_event_role:"fallback-only-not-current"}
    | .freshness.status = "stale";
'

FM_HOME_SUMMARY_INVALID_REASON_JQ='
  def invalid_home_reason: "structured home state invalid: " + ((.reason | strings) // "unknown reason");
'

secondmate_current_json() {  # <parent-tasks-json-file> <output-file>
  local tasks_file=$1 output_file=$2 registry_file union_file records_file rows total_registered total shown truncated
  local row id home host remote registered registry_error task sampled_spawn_gen status_file status_observation_file status_available event_raw event_note event_epoch event_age
  local activity_scan activities decisions reconciliation provenance freshness reason summary_file summary_sampled summary_valid summary_invalidity summary_readable terminal terminal_contradiction contradiction
  local summary_source summary_age summary_observed summary_freshness cache_path collection_status collection_slot summary_index=0
  local summary_historical terminal_skip_reason
  local seen_homes=''
  registry_file="$JSON_TRANSPORT_DIR/secondmate-registry.json"
  union_file="$JSON_TRANSPORT_DIR/secondmate-union.json"
  records_file="$JSON_TRANSPORT_DIR/secondmate-records.jsonl"
  registry_secondmates_json > "$registry_file" || return 1
  jq -n --slurpfile registry "$registry_file" --slurpfile tasks "$tasks_file" '
    ($registry[0]) as $registry
    |
    ($tasks[0]) as $tasks
    |
    ($registry.records // []) as $registered
    | (($registered | map(.id)) // []) as $registered_ids
    | ([ $registered[] as $r
         | $r + {parent_task:([$tasks[] | select(.id == $r.id)][0] // null)} ]
       + [ $tasks[] | select(.kind == "secondmate") as $t
           | select(($registered_ids | index($t.id)) == null)
           | {id:$t.id,home:($t.paths.home.path // null),
              registered:(if $registry.complete == true then false else null end),
              registry_error:(if $registry.complete == true
                              then "secondmate metadata is not registered"
                              else "secondmate registration is unknown because the registry read is incomplete or unavailable" end),
              parent_task:$t} ])
    | sort_by(.id)
    | {registry:$registry,records:.}' > "$union_file" || return 1
  total_registered=$(jq '[.records[] | select(.registered)] | length' "$union_file")
  total=$(jq '.records | length' "$union_file")
  rows=$(jq -c --argjson cap "$FM_SNAPSHOT_SECONDMATES" '(if $cap == 0 then .records else .records[:$cap] end)[]' "$union_file")
  shown=$(printf '%s\n' "$rows" | grep -c . || true)
  truncated=$((total - shown))
  : > "$records_file"
  if [ -n "$rows" ]; then
    prepare_remote_summary_collection "$rows" || return 1
  fi

  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home // ""')
    host=$(printf '%s' "$row" | jq -r '.host // ""')
    remote=$(printf '%s' "$row" | jq -r '.remote // false')
    registered=$(printf '%s' "$row" | jq -r '.registered')
    registry_error=$(printf '%s' "$row" | jq -r '.registry_error // ""')
    task=$(printf '%s' "$row" | jq -c '.parent_task')
    sampled_spawn_gen=$(printf '%s' "$task" | jq -r '.spawn_gen // ""')
    status_file=$(printf '%s' "$task" | jq -r '.paths.status_log.path // ""')
    status_observation_file=
    if [ -n "$status_file" ]; then status_observation_file="$SNAPSHOT_TASK_DIR/$id.status"; fi
    status_available=$(printf '%s' "$task" | jq -r '.paths.status_log.available != false')
    event_raw=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.raw // ""')
    event_note=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.note // ""')
    activity_scan=$(bounded_parent_activities_json "$status_observation_file" "$status_available")
    activities=$(printf '%s' "$activity_scan" | jq -c '.records')
    decisions=$(printf '%s' "$task" | jq -c '.hints.open_decisions // []')
    event_epoch=$(file_mtime_epoch "$status_observation_file")
    event_age=null
    if [ -n "$event_epoch" ]; then
      event_age=$((SNAPSHOT_EPOCH - event_epoch))
      [ "$event_age" -lt 0 ] && event_age=0
    fi

    reason=$registry_error
    summary_index=$((summary_index + 1))
    summary_file="$SNAPSHOT_COLLECT_DIR/selected-summary-$summary_index.json"
    printf '{}\n' > "$summary_file" || return 1
    summary_sampled=false
    summary_valid=false
    summary_historical=false
    summary_readable=true
    if [ -z "$reason" ] && [ -z "$home" ]; then reason="no recorded secondmate home"; fi
    if [ -z "$reason" ]; then
      case "$home" in
        /*) : ;;
        *) reason="invalid home: registered path is not absolute" ;;
      esac
    fi
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        [ -n "$host" ] || reason="invalid remote route: missing SSH host"
        case " $seen_homes " in
          *" $host:$home "*) reason="invalid home: duplicate resolved remote route" ;;
          *) seen_homes="$seen_homes $host:$home" ;;
        esac
      elif ! validate_secondmate_home "$id" "$home" 2>/dev/null; then
        reason="invalid home: $VALIDATION_ERROR"
      else
        home=$VALIDATED_HOME
        case " $seen_homes " in
          *" local:$home "*) reason="invalid home: duplicate resolved home route" ;;
          *) seen_homes="$seen_homes local:$home" ;;
        esac
      fi
    fi
    summary_source=
    summary_age=0
    summary_observed=$SNAPSHOT_NOW
    summary_freshness=fresh
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
        collection_slot=$(jq -r --arg id "$id" 'select(.id == $id) | .slot' "$SNAPSHOT_COLLECT_DIR/manifest.jsonl" 2>/dev/null | head -1)
        collection_status=$(cat "$SNAPSHOT_COLLECT_DIR/$collection_slot.status" 2>/dev/null || true)
        if summary_file_read "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch" "$home" "$summary_file"; then
          summary_source='remote-ledger'
          [ -z "$cache_path" ] || snapshot_cache_store "$summary_file" "$cache_path" || true
        elif [ -n "$cache_path" ] && summary_file_read "$cache_path" "$home" "$summary_file"; then
          summary_source='remote-ledger-cache'
          summary_freshness=cached
        elif summary_file_oversized "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch"; then
          reason="structured home ledger exceeded byte limit and no valid cached copy is available"
        elif [ "$SNAPSHOT_COLLECTION_TIMED_OUT" -eq 1 ] && [ -z "$collection_status" ]; then
          reason="structured home ledger collection timed out and no valid cached copy is available"
        else
          reason="structured home ledger is missing, unreadable, or invalid and no valid cached copy is available"
        fi
      elif summary_file_read "$home/state/home-summary.json" "$home" "$summary_file"; then
        summary_source='local-ledger'
      elif summary_file_oversized "$home/state/home-summary.json"; then
        reason="structured home ledger exceeded byte limit"
      else
        reason="structured home ledger is missing, unreadable, or invalid"
      fi
      if [ -z "$reason" ]; then
        summary_age=$(snapshot_summary_age "$summary_file")
        summary_observed=$(jq -r '.generated' "$summary_file")
      fi
    fi
    if [ -z "$reason" ] && [ "$remote" = false ] && [ "$task" != null ]; then
      if jq -e "$FM_HOME_SUMMARY_DURABLE_JQ_DEFS"' durable_inventory_valid' "$summary_file" >/dev/null 2>&1; then
        reason="structured home ledger has no receipt bound to the current launch"
        summary_historical=true
      else
        reason="structured home ledger is missing, unreadable, or invalid"
      fi
    fi
    if [ -z "$reason" ] || [ "$summary_historical" = true ]; then
      summary_sampled=true
      summary_valid=$(jq -r '.valid' "$summary_file")
      if [ "$summary_valid" != true ]; then
        summary_invalidity=$(jq -r '.invalidity.kind // "unknown"' "$summary_file")
        case "$summary_invalidity" in
          child_current_unavailable|orphan_in_flight|unowned_current|terminal_in_flight) : ;;
          *) summary_readable=false ;;
        esac
      fi
      if [ "$summary_historical" = false ] && [ "$summary_readable" = false ]; then
        reason="structured home state invalid"
      fi
    fi

    if [ -z "$reason" ] || [ "$summary_historical" = true ]; then
      reconciliation=null
      contradiction=false
      terminal_contradiction=false
      if [ "$summary_historical" = false ]; then
        reconciliation=$(parent_evidence_reconciliation_json "$summary_file" "$activities" "$decisions")
        contradiction=$(printf '%s' "$reconciliation" | jq -r '.contradiction')
        terminal_contradiction=$(printf '%s' "$reconciliation" | jq -r --arg note "$event_note" '
          any(.activities[]; .verdict == "contradicts" and .summary == $note)')
      fi
      terminal_skip_reason=
      if [ "$terminal_contradiction" = false ]; then terminal_skip_reason="no useful contradiction check"; fi
      terminal=$(terminal_evidence_json "$task" "$event_note" "$terminal_contradiction" "$terminal_skip_reason")
      if printf '%s' "$terminal" | jq -e '.contradiction == true' >/dev/null; then contradiction=true; fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg observed "$summary_observed" \
        --arg reason "$reason" --argjson summary_historical "$summary_historical" --argjson summary_readable "$summary_readable" \
        --arg summary_source "$summary_source" --arg summary_freshness "$summary_freshness" --argjson summary_age "$summary_age" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --argjson registered "$registered" --slurpfile summary "$summary_file" --argjson summary_valid "$summary_valid" --argjson decisions "$decisions" \
        --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson reconciliation "$reconciliation" --argjson terminal "$terminal" --argjson contradiction "$contradiction" \
        --arg event_raw "$event_raw" --arg event_note "$event_note" --argjson event_age "$event_age" "$FM_SECONDMATE_DURABLE_JQ_DEFS$FM_HOME_SUMMARY_INVALID_REASON_JQ"'
        ($summary[0]) as $summary
        |
        {id:$id,home:$home,host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:$summary.state,reason:(if $summary_historical and $summary_readable then $reason
           elif $summary_valid then null else ($summary | invalid_home_reason) end)},invalidity:$summary.invalidity,
         reconcile_inventory:$summary.invalidity,
         provenance:{selected:"structured-home",structured_home:$home,summary_source:$summary_source,summary_valid:$summary_valid,
           trust:(if $summary_valid then "complete" else "partial-structured" end),parent_event_role:"historical-only"},
         freshness:{status:$summary_freshness,observed_at:$observed,age_seconds:$summary_age},
         active_children:$summary.active_children,
         decisions_open:$summary.decisions_open,holds:$summary.holds,queued:$summary.queued,
         landed:$summary.landed,endpoints:$summary.endpoints,counts:$summary.counts,omitted:$summary.omitted,
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan,reconciliation:$reconciliation},
         terminal_evidence:$terminal,contradiction:$contradiction}
        | if $summary_historical then retain_durable_inventory($summary_readable) else . end' >> "$records_file" || return 1
    else
      if [ -n "$event_raw" ]; then
        provenance='parent-event-fallback'
        freshness=historical-event
      else
        provenance=unknown
        freshness=unknown
      fi
      terminal_skip_reason=
      if [ "$remote" = false ]; then
        terminal_skip_reason=$reason
      elif [ -z "$event_raw" ]; then
        terminal_skip_reason="no parent event to compare"
      fi
      terminal=$(terminal_evidence_json "$task" "$event_note" false "$terminal_skip_reason")
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg reason "$reason" --arg observed "$SNAPSHOT_NOW" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --arg provenance "$provenance" --arg freshness "$freshness" --arg event_raw "$event_raw" --arg event_note "$event_note" \
        --argjson registered "$registered" --argjson event_age "$event_age" --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson decisions "$decisions" --argjson terminal "$terminal" --slurpfile summary "$summary_file" \
        --argjson summary_sampled "$summary_sampled" "$FM_SECONDMATE_DURABLE_JQ_DEFS$FM_HOME_SUMMARY_INVALID_REASON_JQ"'
        ($summary[0]) as $summary
        |
        {id:$id,home:($home | if . == "" then null else . end),host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:"unknown",reason:(if $summary_sampled then ($summary | invalid_home_reason) else $reason end)},invalidity:null,
         reconcile_inventory:(if $summary_sampled then $summary.invalidity else null end),
         provenance:{selected:$provenance,structured_home:($home | if . == "" then null else . end),parent_event_role:"fallback-only-not-current"},
         freshness:{status:$freshness,observed_at:$observed,age_seconds:$event_age},
         active_children:[],decisions_open:[],holds:[],queued:[],landed:[],endpoints:[],counts:{active_children:0,decisions_open:0,holds:0,queued:0,landed:0,endpoints:0},omitted:[],
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan},
         terminal_evidence:$terminal,contradiction:false}
        | if ($remote | not) then withhold_all_inventory
          elif $summary_sampled and ($summary | inventory_unavailable("decisions_open")) then withhold_inventory(["decisions_open"])
          else . end
        | if $remote and .reconcile_inventory.kind == "unstructured_current" then mark_inventory_unavailable(["landed"])
          else . end
        | disclose_backlog_gaps(.reconcile_inventory.kind)' >> "$records_file" || return 1
    fi
  done <<EOF
$rows
EOF
  snapshot_collection_cleanup
  jq -s \
    --slurpfile registry "$registry_file" \
    --argjson total_registered "$total_registered" \
    --argjson total "$total" \
    --argjson shown "$shown" \
    --argjson truncated "$truncated" \
    '{registry:$registry[0],records:.,total_registered:$total_registered,total:$total,shown:$shown,truncated:$truncated}' \
    "$records_file" > "$output_file"
}

snapshot_read_checkout() {
  local deadline=$1 now remaining
  shift
  now=$(fm_monotonic_ms) || return 1
  remaining=$((deadline - now))
  [ "$remaining" -gt 0 ] || return 1
  fm_run_timed --kill "$(fm_timeout_seconds "$remaining")" \
    node "$SCRIPT_DIR/fm-checkout-observation.mjs" "$@" 2>/dev/null
}

snapshot_observe_checkouts() {
  local rows=$1 deadline=$2 id branch head receipt now total=0
  local i=0 end batches batch_deadline
  local concurrency=$((10#$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY))
  local -a ids=() branches=() heads=() pids
  while IFS=$'\t' read -r id branch head; do
    [ -n "$id" ] && [ -n "$head" ] || continue
    ids+=("$id")
    branches+=("$branch")
    heads+=("$head")
    total=$((total + 1))
  done <<< "$rows"
  while [ "$i" -lt "$total" ]; do
    now=$(fm_monotonic_ms) && [ "$now" -lt "$deadline" ] || break
    batches=$(( (total - i + concurrency - 1) / concurrency ))
    batch_deadline=$((now + (deadline - now) / batches))
    end=$((i + concurrency))
    pids=()
    for ((; i<total && i<end; i++)); do
      id=${ids[i]}
      receipt="$JSON_TRANSPORT_DIR/$id.checkout.json"
      (trap - EXIT
       snapshot_read_checkout "$batch_deadline" observe "$(meta_value "$SNAPSHOT_TASK_DIR/$id.meta" worktree)" \
         "${branches[i]}" "${heads[i]}" "$SCRIPT_DIR/fm-nm-run-lib.sh" || true) > "$receipt" &
      pids+=("$!")
    done
    snapshot_wait_current_reads "${pids[@]}" || return 1
  done
}

snapshot_revalidate_task_observations() {  # <tasks-file> [secondmate-current-file]
  local tasks_file=$1 current_file=${2:-} rows no_status='{}' no_activities
  local rows_file="$JSON_TRANSPORT_DIR/acceptance-rows" accepted="$JSON_TRANSPORT_DIR/acceptance.json"
  local receipt started confirm_deadline
  local -a receipts=()
  local budget_ms=$((10#$FM_SNAPSHOT_CREW_STATE_TIMEOUT * 1000))
  rows=$(jq -nr \
    --slurpfile tasks "$tasks_file" --slurpfile current "${current_file:-/dev/null}" '
    [ ($tasks[0][] | select(.kind != null and .remote == null)
         | [.id, .current_state.run_checkout.branch, .current_state.run_checkout.head]),
      ($current[0].records[]? | select(.remote == false) | [.id]) ]
    | unique_by(.[0])[] | @tsv
  ') || return 1
  printf '%s\n' "$rows" > "$rows_file" || return 1
  : > "$UNVERIFIED_TASK_IDS_FILE" || return 1
  started=$(fm_monotonic_ms) || return 1
  local reserve_ms=$((budget_ms >= 4000 ? 1000 : budget_ms / 4))
  confirm_deadline=$((started + budget_ms - reserve_ms / 2))
  snapshot_observe_checkouts "$rows" "$((started + budget_ms - 2 * reserve_ms))" || return 1
  for receipt in "$JSON_TRANSPORT_DIR/"*.checkout.json; do
    [ ! -s "$receipt" ] || receipts+=("$receipt")
  done
  (
    export -f backlog_json
    export BACKLOG SNAPSHOT_TODAY SNAPSHOT_NOW FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS
    node "$SCRIPT_DIR/fm-checkout-observation.mjs" confirm "$((10#$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY))" \
      "$((confirm_deadline - reserve_ms / 2))" "$((confirm_deadline - reserve_ms / 8))" \
      "$rows_file" "$SNAPSHOT_TASK_DIR" "$STATE" "$BACKLOG_AFTER_JSON_FILE" ${receipts[@]+"${receipts[@]}"}
  ) > "$accepted" 2>/dev/null || return 1
  jq -r --rawfile rows "$rows_file" '
    (.metadata // {}) as $verified
    | $rows | split("\n")[] | select(length > 0) | split("\t")[0] as $id
    | select($verified[$id].state != "current") | $id
  ' "$accepted" > "$UNVERIFIED_TASK_IDS_FILE" || return 1
  if [ -s "$UNVERIFIED_TASK_IDS_FILE" ]; then
    no_status=$(status_event_json "") || return 1
  fi

  jq --rawfile unverified "$UNVERIFIED_TASK_IDS_FILE" --argjson no_status "$no_status" \
    --slurpfile accepted "$accepted" "$FM_REFUSED_METADATA_JQ"'
    ($unverified | split("\n")) as $ids
    | (($accepted[0].checkouts // []) | map({key:.,value:true}) | from_entries) as $checkouts
    | ($accepted[0].metadata // {}) as $metadata
    | def restore_decisions:
        .current_state.durable_decisions as $open
        | .hints += {open_decisions:$open,pending_decision:any($open[]; .verb == "needs-decision"),
                     blocked_event:any($open[]; .verb == "blocked")};
    map(if $metadata[.id].state == "refused" then
        refused_task($no_status; .current_state.observed_at)
      elif .kind != null and .remote == null and (.id as $id | $ids | index($id) != null) then
        .current_state += {state:"unknown",source:"none",raw:""}
        | .endpoint += {exists:null,agent_alive:"unknown",status:"unknown"}
        | .paths.report.present = false
        | .hints.scout_report_present = false
        | if $metadata[.id].state == "replaced" then
            .current_state.detail = "task generation changed during snapshot"
            | .paths.status_log += ($no_status | del(.path))
            | if .pr.source == "status_event" then .pr = {url:null,source:"absent"} else . end
            | .hints += {pending_decision:false,blocked_event:false,open_decisions:[],last_event_text:""}
          else
            .current_state.detail = "task generation could not be revalidated during snapshot"
            | restore_decisions
          end
      elif .current_state.run_checkout != null and $checkouts[.id] != true then
        if .current_state.state == "blocked" and .current_state.source == "status-log" then .
          else .current_state += {state:"unknown",source:"none",detail:"worktree checkout could not be revalidated",raw:""} end
        | restore_decisions
      else . end | del(.current_state.run_checkout,.current_state.durable_decisions))
  ' "$tasks_file" > "$tasks_file.checked" && mv -- "$tasks_file.checked" "$tasks_file" || return 1
  [ -n "$current_file" ] || return 0
  [ -s "$UNVERIFIED_TASK_IDS_FILE" ] || return 0
  no_activities=$(bounded_parent_activities_json "" false) || return 1
  jq --rawfile unverified "$UNVERIFIED_TASK_IDS_FILE" --slurpfile tasks "$tasks_file" --slurpfile accepted "$accepted" \
    --argjson no_activities "$no_activities" \
    "$FM_HOME_SUMMARY_DURABLE_JQ_DEFS$FM_SECONDMATE_DURABLE_JQ_DEFS$FM_REFUSED_METADATA_JQ"'
    ($unverified | split("\n")) as $ids
    | ($tasks[0] | map(select(.current_state.state == "unknown")
       | {key:.id,value:.current_state.detail}) | from_entries) as $reasons
    | ($accepted[0].metadata // {}) as $metadata
    | .records |= map(if .remote == false and (.id as $id | $ids | index($id) != null) then
        $metadata[.id].state as $generation
        | ($generation == "replaced" or $generation == "refused") as $replaced
        | .current = {state:"unknown",reason:($reasons[.id] //
            (if $generation == "refused" then metadata_refused_reason
             elif $replaced then "task generation changed during snapshot"
             else "task generation could not be revalidated during snapshot" end))}
        | if .provenance.summary_source == "local-ledger" and (durable_inventory_valid | not) then
            .provenance = {selected:"unknown",structured_home:.home,parent_event_role:"fallback-only-not-current"}
            | .freshness += {status:"unknown",age_seconds:null}
            | . + {invalidity:null,omitted:[]}
          else . end
        | if .provenance.summary_source == "local-ledger" then retain_durable_inventory(true)
          else withhold_all_inventory | discard_current_evidence end
        | if $replaced then .parent_event = {raw:"",note:"",age_seconds:null,open_activities:[],
                           open_decisions:[],activity_scan:$no_activities}
          else .parent_event.open_activities = [] end
        | if .provenance.selected == "parent-event-fallback" then
            .provenance.selected = "unknown"
            | .freshness += {status:"unknown",age_seconds:null}
          else . end
      else . end)
  ' "$current_file" > "$current_file.checked" && mv -- "$current_file.checked" "$current_file"
}

secondmate_landed_from_current_json() {  # <secondmate-current-json-file> <output-file>
  jq -n --slurpfile current "$1" '
    ($current[0]) as $current
    |
    {records:[ $current.records[]
      | select(.provenance.selected == "structured-home") as $mate
      | $mate.landed[]
      | . + {home:$mate.home,home_id:$mate.id,remote:$mate.remote}],
     truncated:[ $current.records[]
       | select(.provenance.selected == "structured-home" and .counts.landed > (.landed | length))
       | .home],
     unreadable:[ $current.records[]
       | select(.current.state == "unknown" and .provenance.selected != "structured-home")
       | .home // ("<" + .id + ": unavailable>")],
     partial:[ $current.records[]
       | select(.provenance.selected == "structured-home" and .provenance.trust == "partial-structured")
       | .home // ("<" + .id + ": partial>")]}
    | .records |= sort_by([(.completion.date // ""), .id]) | .records |= reverse' > "$2"
}

scout_report_lines() {
  local report id
  if [ ! -d "$DATA" ]; then
    jq -n '[]'
    return 0
  fi
  LC_ALL=C find "$DATA" -mindepth 2 -maxdepth 2 -type f -name report.md -print \
    | sort \
    | while IFS= read -r report; do
      id=$(basename "$(dirname "$report")")
      jq -n --arg id "$id" --arg path "$report" '{id:$id,path:$path}'
    done \
    | jq -s 'sort_by(.id)'
}

# Teardown removes metadata before closing its backlog row. If the backlog
# changes across the observations, resample rather than compare different
# lifecycle moments. Continuous churn remains an explicit unavailable snapshot.
for SNAPSHOT_ATTEMPT in 1 2 3; do
  BACKLOG_JSON=$(backlog_json) || { echo "fm-fleet-snapshot: backlog read failed" >&2; exit 1; }
  prefetch_task_current_states || { echo "fm-fleet-snapshot: task observation failed" >&2; exit 1; }
  TASKS_JSON=$(task_json_lines) || { echo "fm-fleet-snapshot: task snapshot failed" >&2; exit 1; }
  PENDING_TEARDOWNS_JSON=$(snapshot_pending_teardowns_json) || { echo "fm-fleet-snapshot: teardown observation failed" >&2; exit 1; }

  BACKLOG_AFTER_JSON=$(backlog_json) || { echo "fm-fleet-snapshot: backlog read failed" >&2; exit 1; }
  if [ "$BACKLOG_JSON" = "$BACKLOG_AFTER_JSON" ]; then
    JSON_TRANSPORT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.XXXXXX") \
      || { echo "fm-fleet-snapshot: temporary transport directory creation failed" >&2; exit 1; }
    BACKLOG_JSON_FILE="$JSON_TRANSPORT_DIR/backlog.json"
    BACKLOG_AFTER_JSON_FILE="$JSON_TRANSPORT_DIR/backlog-after.json"
    TASKS_JSON_FILE="$JSON_TRANSPORT_DIR/tasks.json"
    UNVERIFIED_TASK_IDS_FILE="$JSON_TRANSPORT_DIR/unverified-task-ids"
    printf '%s\n' "$BACKLOG_JSON" > "$BACKLOG_JSON_FILE" \
      || { echo "fm-fleet-snapshot: temporary backlog file write failed" >&2; exit 1; }
    printf '%s\n' "$TASKS_JSON" > "$TASKS_JSON_FILE" \
      || { echo "fm-fleet-snapshot: temporary task file write failed" >&2; exit 1; }
    REGISTERED_CHECK_IDS=$(registered_check_ids_json "$BACKLOG_JSON_FILE") \
      || { echo "fm-fleet-snapshot: registered check observation failed" >&2; exit 1; }

    if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
      snapshot_revalidate_task_observations "$TASKS_JSON_FILE" \
        || { echo "fm-fleet-snapshot: task observation validation failed" >&2; exit 1; }
    else
      SCOUT_REPORTS_JSON_FILE="$JSON_TRANSPORT_DIR/scout-reports.json"
      SECONDMATE_CURRENT_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-current.json"
      scout_report_lines > "$SCOUT_REPORTS_JSON_FILE" \
        || { echo "fm-fleet-snapshot: scout report snapshot failed" >&2; exit 1; }
      secondmate_current_json "$TASKS_JSON_FILE" "$SECONDMATE_CURRENT_JSON_FILE" \
        || { echo "fm-fleet-snapshot: registered secondmate aggregation failed" >&2; exit 1; }
      snapshot_revalidate_task_observations "$TASKS_JSON_FILE" "$SECONDMATE_CURRENT_JSON_FILE" \
        || { echo "fm-fleet-snapshot: task observation validation failed" >&2; exit 1; }
    fi

    if [ "$BACKLOG_JSON" = "$(<"$BACKLOG_AFTER_JSON_FILE")" ] \
      && jq -e '.backlogChanged == false' "$JSON_TRANSPORT_DIR/acceptance.json" >/dev/null; then
      break
    fi
    cleanup_json_files || exit 1
  fi
  if [ "$SNAPSHOT_ATTEMPT" = 3 ]; then
    echo "fm-fleet-snapshot: backlog changed during task observations; snapshot unavailable" >&2
    exit 1
  fi
done

if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
  secondmate_home_summary_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" "$REGISTERED_CHECK_IDS" \
    || { echo "fm-fleet-snapshot: secondmate home summary failed" >&2; exit 1; }
  exit 0
fi

MAIN_INVENTORY_JSON_FILE="$JSON_TRANSPORT_DIR/main-inventory.json"
SECONDMATE_LANDED_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-landed.json"
main_inventory_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" "$REGISTERED_CHECK_IDS" "$SECONDMATE_CURRENT_JSON_FILE" \
  > "$MAIN_INVENTORY_JSON_FILE" || { echo "fm-fleet-snapshot: main inventory summary failed" >&2; exit 1; }
secondmate_landed_from_current_json "$SECONDMATE_CURRENT_JSON_FILE" "$SECONDMATE_LANDED_JSON_FILE" \
  || { echo "fm-fleet-snapshot: secondmate landed projection failed" >&2; exit 1; }

jq -n \
  --arg generated "$SNAPSHOT_NOW" \
  --arg fm_home "$FM_HOME" \
  --arg fm_root "$FM_ROOT" \
  --arg state "$STATE" \
  --arg data "$DATA" \
  --arg config "$CONFIG" \
  --arg projects "$PROJECTS" \
  --slurpfile backlog "$BACKLOG_JSON_FILE" \
  --slurpfile tasks "$TASKS_JSON_FILE" \
  --slurpfile main_inventory "$MAIN_INVENTORY_JSON_FILE" \
  --slurpfile scout_reports "$SCOUT_REPORTS_JSON_FILE" \
  --rawfile unverified "$UNVERIFIED_TASK_IDS_FILE" \
  --slurpfile secondmate_current "$SECONDMATE_CURRENT_JSON_FILE" \
  --slurpfile secondmate_landed "$SECONDMATE_LANDED_JSON_FILE" \
  '($backlog[0]) as $backlog
   | ($tasks[0]) as $tasks
   | ($main_inventory[0]) as $main_inventory
   | ($scout_reports[0]) as $scout_reports
   | ($unverified | split("\n")) as $unverified_ids
   | ($secondmate_current[0]) as $secondmate_current
   | ($secondmate_landed[0]) as $secondmate_landed
   | def backlog_by_id($id): ($backlog.records[]? | select(.structured == true and .id == $id) | .) // null;
   def report_kind($id):
     ((if ($unverified_ids | index($id)) == null then ($tasks[]? | select(.id == $id) | .kind) // null
       else null end) // backlog_by_id($id).kind // "scout");
   {
     schema:"fm-fleet-snapshot.v1",
     generated:$generated,
     fm_home:$fm_home,
     roots:{fm_root:$fm_root,state:$state,data:$data,config:$config,projects:$projects},
     backlog:$backlog,
     tasks:($tasks | map(. + {backlog:backlog_by_id(.id)})),
     main_inventory:$main_inventory,
     scout_reports:($scout_reports | map(. + {kind:report_kind(.id)})),
     secondmate_current:$secondmate_current,
     secondmate_landed:$secondmate_landed,
     secondmate_guidance:{
       note:"For kind=secondmate, bearings selects validated structured state from that registered home; parent events and bounded terminal evidence are fallback-only supplements and never current-state authority."
     }
   }'
