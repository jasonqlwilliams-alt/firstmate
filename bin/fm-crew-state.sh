#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate resolves a needs-decision
# or blocked and the crew resumes (responds to the gate, the pipeline fixes, it
# re-validates), the log's last line stays stale. This helper never infers the
# current state from a tail of the log: it reads the authoritative source (a
# no-mistakes run-step attributed under bin/fm-nm-run-lib.sh's contract, else
# the fallback below) and reconciles the possibly-stale log against it.
#
# The determinism lives entirely here - run-step / pane / log reads plus
# fixed mapping logic, no heuristics and no LLM. Output is one stable, parseable,
# token-tight line firstmate can read every heartbeat:
#
#   state: <state> · source: <run-step|pane|status-log|remote-endpoint|none> · <detail>
#
# Logic, in order:
#   1. Resolve worktree + backend target + kind from state/<id>.meta. A meta
#      recording remote_host= is a remote secondmate: its worktree and endpoint
#      live on that host, so the local worktree and pane reads are skipped and
#      the remote host is asked for the endpoint's recovery-grade state
#      (fm-on.sh + fm-remote-secondmate-control.sh state). alive falls through
#      to the routed status log; dead/missing report the remote verdict; an
#      unreachable or unreadable remote reports unknown-remote, never a false
#      gone/dead.
#   2. Matching no-mistakes run for this crew's branch AND current code identity,
#      active or terminal (from `axi status`, or the coarse `no-mistakes runs`
#      fallback)? Branch name alone is not enough: a historical run on a reused
#      branch whose head was rewritten or diverged must not be attributed.
#      A run matches when its head equals the worktree HEAD, or the worktree HEAD
#      is an ancestor of the run head (pipeline fix commits advanced the run on
#      the same line of history). Local work that advanced past the run head, or
#      diverged from it, invalidates attribution. While the pipeline owns the
#      branch (branch_sync.state=pipeline_owned), its own custody attribution
#      binds an ACTIVE run without head equality (fm_nm_run_is_pipeline_owned_active
#      in bin/fm-nm-run-lib.sh).
#      A run head whose commit object the task copy never fetched (the pipeline
#      committed its fix round in its own checkout) cannot be verified locally;
#      that row is recognized only as a provable pipeline-owned continuation -
#      the branch's ACTIVE newest ledger row, anchored by the row immediately
#      before it having ended at exactly this worktree's head - so an active fix
#      round never reads as an older failed run (rule owned by
#      fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh).
#      More than one recorded run can bind to this worktree at once, and
#      bin/fm-nm-run-lib.sh also owns which of them wins: a LIVE run always
#      outranks a terminal one, so a terminal answer here is provisional until
#      the ledger has been asked whether a live sibling run exists.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working,
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/checks-passed -> done, failed/cancelled -> failed. EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a ci-step log-tail check overrides working -> done once checks pass, so
#      a green PR is never silently read as still-validating. The
#      "no CI checks reported - still monitoring" marker also reads done as
#      awaiting merge, but does not claim checks green. A terminal FAILED run
#      whose only failure is the ci monitor step, after
#      every substantive step completed and the ci log's last marker reads
#      checks green, also reads done (held-for-merge), never failed: a monitor
#      whose only remaining job is to observe a human merge decision must not
#      convert the absence of that decision into a failure verdict
#      (nm_failed_run_is_green_held_ci; 2026-09-05 jr-voice incident). In the
#      coarse runs-ledger fallback (no steps table, no ci log), a terminal
#      FAILED record whose daemon an explicit probe proves down reads unknown,
#      never failed: an instrument failure must not read as work failure
#      (nm_daemon_probe_down).
#   3. Reconcile the status log: if its last line says needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked. A `blocked:` line that reports a
#      refused or missing daemon socket remains blocked even if an attributed
#      run record is stale or terminal. Other daemon, timeout, or unreachability
#      claims are superseded BECAUSE THE RUN IS ALIVE when the run is
#      running/fixing with recent reported activity: a killed or timed-out drive
#      call is not daemon death, so that claim is answered by steering the crew
#      to reattach, not by escalating.
#   4. No run for this crew (pre-validation, or kind=scout): before probing the
#      endpoint, a current retained-copy park mark for the selected worker
#      incarnation returns unknown · none with detail "endpoint parked, copy
#      retained". If the selected incarnation changed, return unknown · none
#      with detail "task generation changed during state read". Local secondmate
#      observation can confirm pane presence or agent liveness, but the home
#      ledger does not establish current state without proof of its launch.
#      For ordinary crew, exact busy reports working and exact idle permits
#      status-log fallback. The last event supplies state only when its verb
#      maps to a recognized run-state. Decision-only events such as `resolved`
#      never become current state or detail.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log. On tmux and herdr, which own a
#      recovery-grade classifier, only its positive death evidence reads as gone
#      (the endpoint is authoritatively absent, or its pane holds no agent); an
#      endpoint that merely failed to answer reports unknown · none as
#      unreachable, and an alive endpoint whose scrollback read failed is still
#      classified by step 4. Backends with no classifier keep reading a failed
#      capture as gone. The fallback's own comment owns the per-verdict rules.
#
# Read-only and side-effect free. Always exits 0 on a successful read regardless
# of state; exit 2 only on a usage error (no id).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"

ID=${1:-}
[ -n "$ID" ] || { echo "usage: fm-crew-state.sh <id> [action]" >&2; exit 2; }
STATE_PURPOSE=${2:-}

# Fleet snapshot composition supplies its captured metadata path here so every
# state read resolves the same task generation selected by that snapshot.
LIVE_META="$STATE/$ID.meta"
META=${FM_CREW_STATE_META_OVERRIDE:-"$LIVE_META"}
FM_BACKEND_HERDR_ENDPOINT_META=$META
LOG=${FM_CREW_STATE_STATUS_OVERRIDE:-"$STATE/$ID.status"}
NM_TIMEOUT=${FM_CREW_STATE_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac
ENDPOINT_TIMEOUT=${FM_SNAPSHOT_CREW_STATE_TIMEOUT:-10}
case "$ENDPOINT_TIMEOUT" in ''|*[!0-9]*) ENDPOINT_TIMEOUT=10 ;; esac
[ "$ENDPOINT_TIMEOUT" -gt 0 ] 2>/dev/null || ENDPOINT_TIMEOUT=10
# How many of the most recent `no-mistakes runs` rows each ledger read
# (fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh) scans, whether it is
# the cross-branch fallback or the live-sibling probe behind a terminal `axi
# status` answer (docs/configuration.md owns the setting). Generous enough to
# still find a branch's own run on a busy multi-crew fleet without listing the
# entire history every call.
FM_CREW_STATE_RUNS_LIMIT=${FM_CREW_STATE_RUNS_LIMIT:-200}
case "$FM_CREW_STATE_RUNS_LIMIT" in ''|*[!0-9]*) FM_CREW_STATE_RUNS_LIMIT=200 ;; esac
SEP=' · '

# Emit the one canonical line and exit 0. Detail is optional.
emit() {  # <state> <source> [detail] [daemon-reachable]
  local line="state: $1${SEP}source: $2"
  [ -n "${3:-}" ] && line="$line${SEP}$3"
  if [ "${FM_CREW_STATE_SNAPSHOT:-0}" = 1 ]; then
    if [ "${4:-}" = daemon-reachable ]; then printf '%s\n' daemon-reachable; fi
    if [ -n "${REPORT_ENDPOINT:-}" ]; then printf 'report-endpoint\t%s\n' "$REPORT_ENDPOINT"; fi
  fi
  printf '%s\n' "$line"
  exit 0
}

# --- meta resolution --------------------------------------------------------

[ ! -L "$META" ] && [ ! -L "$LIVE_META" ] || emit unknown none "task metadata is not a regular file"
[ -f "$META" ] || emit unknown none "no metadata for $ID"
SELECTED_ENDPOINT=$(fm_backend_endpoint_park_identity "$META") || SELECTED_ENDPOINT=

meta_value() {  # <key>
  grep "^$1=" "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

WT=$(meta_value worktree)
KIND=$(meta_value kind)
HARNESS=$(meta_value harness)
REMOTE_HOST=$(meta_value remote_host)
[ -n "$KIND" ] || KIND=ship

# A torn-down (or never-created) worktree has no current state to read. A
# remote secondmate's recorded worktree is a path on ITS host, so the local
# probe proves nothing for it - the remote arm below reads the true source.
if [ "$KIND" != secondmate ] && [ -z "$REMOTE_HOST" ] && { [ -z "$WT" ] || [ ! -d "$WT" ]; }; then
  emit unknown none "worktree gone (torn down?)"
fi

REQUIRE_LAUNCH_EVIDENCE=false
if [ -z "$REMOTE_HOST" ]; then
  TASK_BACKEND=$(fm_backend_of_meta "$META")
  if [ "$STATE_PURPOSE" != action ] && status_requires_current_launch_evidence "$TASK_BACKEND"; then
    REQUIRE_LAUNCH_EVIDENCE=true
  fi
fi

# --- status log ------------------------------------------------------------

if [ "$STATE_PURPOSE" != action ] && [ -z "${FM_CREW_STATE_STATUS_OVERRIDE:-}" ]; then
  STATUS_SOURCE=$LOG
  LOG=
  if { [ "$KIND" != secondmate ] || [ -n "$REMOTE_HOST" ]; } \
    && [ "$KIND:$REQUIRE_LAUNCH_EVIDENCE" != scout:true ] \
    && [ ! -L "$STATUS_SOURCE" ] && [ -f "$STATUS_SOURCE" ] \
    && STATUS_CAPTURE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-crew-status.XXXXXX" 2>/dev/null); then
    trap 'rm -f -- "$STATUS_CAPTURE_DIR/status"; rmdir "$STATUS_CAPTURE_DIR"' EXIT
    if status_capture_file "$STATUS_SOURCE" "$STATUS_CAPTURE_DIR/status"; then
      LOG="$STATUS_CAPTURE_DIR/status"
    fi
  fi
fi

# Last non-empty status line; fm-classify-lib.sh owns leading-verb normalization.
log_last_line() {
  [ -f "$LOG" ] || return 1
  grep -v '^[[:space:]]*$' "$LOG" 2>/dev/null | tail -1
}
# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
map_log_state() {  # <line>
  if status_is_paused "$1"; then
    echo paused
    return
  fi
  case "$(status_line_verb "$1")" in
    working)        echo working ;;
    needs-decision) echo parked ;;
    blocked)        echo blocked ;;
    done)           echo "done" ;;
    failed)         echo failed ;;
    *)              echo unknown ;;
  esac
}

LOG_LINE=$(log_last_line || true)
LOG_VERB=$(status_line_verb "$LOG_LINE")

# --- remote secondmate: the true source is the remote endpoint ---------------
# A remote mate's recorded worktree and backend target live on its own host, so
# the local worktree probe above and the local pane reads below would misreport
# a healthy remote mate as gone or dead. Ask the remote host for the endpoint's
# recovery-grade state over the same fm-on.sh transport fm-send uses, then read
# current activity from the routed status log exactly as for a local
# secondmate (an idle endpoint is healthy for a secondmate either way). An
# unreachable host or unreadable endpoint is reported as unknown-remote -
# explicitly NOT proof of death - so a transport blip never reads as a torn
# down or dead mate; only the remote host's own dead/missing verdict may say
# the endpoint is actually gone.
if [ -n "$REMOTE_HOST" ]; then
  if ! REMOTE_STATE=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-on.sh" "$ID" \
    fm-remote-secondmate-control.sh state "$ID" < /dev/null 2>/dev/null); then
    REMOTE_STATE=
  fi
  REMOTE_STATE=$(printf '%s\n' "$REMOTE_STATE" | tail -1)
  case "$REMOTE_STATE" in
    alive)
      if [ -n "$LOG_VERB" ]; then
        LOG_STATE=$(map_log_state "$LOG_LINE")
        if [ "$LOG_STATE" != unknown ]; then
          emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}remote endpoint alive on $REMOTE_HOST"
        fi
      fi
      emit unknown remote-endpoint "alive on $REMOTE_HOST (an idle secondmate is healthy)"
      ;;
    dead|missing)
      emit unknown remote-endpoint "remote endpoint $REMOTE_STATE on $REMOTE_HOST"
      ;;
    '')
      emit unknown remote-endpoint "unknown-remote: $REMOTE_HOST unreachable or endpoint unreadable (not proof of death)"
      ;;
    *)
      emit unknown remote-endpoint "unknown-remote: endpoint state '$REMOTE_STATE' on $REMOTE_HOST (not proof of death)"
      ;;
  esac
fi

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown.
BACKEND_TARGET=$(fm_backend_target_of_meta "$META")
EXPECTED_LABEL="fm-$ID"
require_current_launch() {
  local current
  [ ! -L "$LIVE_META" ] || emit unknown none "task metadata is not a regular file"
  current=$(fm_backend_endpoint_park_identity "$LIVE_META") || current=
  [ -n "$SELECTED_ENDPOINT" ] && [ "$current" = "$SELECTED_ENDPOINT" ] \
    || emit unknown none "task generation changed during state read"
}
require_current_endpoint() {
  require_current_launch
  if fm_backend_endpoint_parked_retained "$LIVE_META" "$STATE" "$SELECTED_ENDPOINT"; then
    emit unknown none "endpoint parked, copy retained"
  fi
}
pane_readable() {  # <target>
  case "$TASK_BACKEND:$REQUIRE_LAUNCH_EVIDENCE" in
    tmux:*) fm_backend_target_exists tmux "$1" ;;
    cmux:true) fm_backend_target_exists "$TASK_BACKEND" "$1" "$EXPECTED_LABEL" ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>".
crew_busy_verdict() {  # <target>
  local tail40=''
  if [[ "$HARNESS" == grok* ]] && { [ "$TASK_BACKEND" != herdr ] || [ "$STATE_PURPOSE" = action ]; }; then
    tail40=$(fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null) || tail40=''
  fi
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "$tail40" "$STATE_PURPOSE"
}

# --- no-mistakes run lookup (authoritative when a run matches this branch) --
# trim, strip_quotes, the bounded nm_run call, nm_field's TOON parse, and the
# attribution helpers below are thin wrappers over the ONE owner in
# bin/fm-nm-run-lib.sh, shared with fm-teardown.sh's pre-teardown run abort.

trim() { fm_nm_trim "$@"; }
strip_quotes() { fm_nm_strip_quotes "$@"; }
nm_run() {  # <args...>
  fm_nm_run "$WT" "$NM_TIMEOUT" "$@"
}

# Scalar value of a TOON key in the captured run output ($RUN_OUT).
RUN_OUT=""
nm_field() {  # <key>
  fm_nm_field "$RUN_OUT" "$1"
}
# Finding count from a findings[N]{...} table header; empty when none.
nm_findings_count() {
  printf '%s\n' "$RUN_OUT" | grep -oE 'findings\[[0-9]+\]' | head -1 | grep -oE '[0-9]+'
}
nm_gate_step_row() {
  local row step rest status findings
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*[^,]+,[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  step=$(trim "${row%%,*}")
  rest=${row#*,}
  status=$(strip_quotes "$(trim "${rest%%,*}")")
  rest=${rest#*,}
  findings=$(trim "${rest%%,*}")
  printf '%s|%s|%s' "$step" "$status" "$findings"
}
nm_gate_status() {
  local s row
  s=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*(status|state):[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*$' | head -1)
  if [ -n "$s" ]; then
    s=$(strip_quotes "$(trim "${s#*:}")")
    printf '%s' "$s"
    return
  fi
  row=$(nm_gate_step_row)
  [ -n "$row" ] && { row=${row#*|}; printf '%s' "${row%%|*}"; }
}
nm_has_gate() {
  printf '%s\n' "$RUN_OUT" | grep -Eq '^[[:space:]]*gate:[[:space:]]*'
}
nm_gate_line_name() {
  local gate step
  gate=$(strip_quotes "$(nm_field gate)")
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  step=$(printf '%s\n' "$RUN_OUT" | sed -n '/^[[:space:]]*gate:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]*step:[[:space:]]*\(.*\)/\1/p' | head -1)
  step=$(strip_quotes "$step")
  [ -n "$step" ] && printf '%s' "$step"
}
nm_gate_name() {
  local gate row
  gate=$(nm_gate_line_name)
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] && printf '%s' "${row%%|*}"
}
nm_gate_findings_count() {
  local f row rest
  f=$(nm_findings_count)
  [ -n "$f" ] && { printf '%s' "$f"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] || return 0
  rest=${row#*|}
  rest=${rest#*|}
  rest=${rest%%|*}
  case "$rest" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$rest"
}
log_reports_ci_ready() {
  [ "$LOG_VERB" = "done" ] || return 1
  case "$(status_line_note "$LOG_LINE")" in
    *PR*"checks green"*|*"checks green"*PR*) return 0 ;;
    *) return 1 ;;
  esac
}

# 0 when a status-log line blames the pipeline's transport rather than the work.
# None of these claims alone is evidence the daemon died: a drive call is only
# waiting for a read while the fix round runs in the background.
log_claims_pipeline_unreachable() {  # <line>
  local claim=$1
  if [ "$STATE_PURPOSE" != action ]; then
    claim=$(status_line_note "$1")
  fi
  claim=$(printf '%s' "$claim" | tr '[:upper:]' '[:lower:]')
  if [ "$STATE_PURPOSE" != action ]; then
    case "$claim" in
      no-mistakes\ *|no-mistakes:*) ;;
      *) [ "$(_fm_decision_key "$1")" = pipeline ] || return 1 ;;
    esac
  fi
  case "$claim" in
    *daemon*|*timeout*|*"timed out"*|*unreachab*) return 0 ;;
  esac
  return 1
}

log_reports_no_mistakes_socket_blocker() {  # <blocked-status-line> [qualified-only]
  local key note
  key=$(_fm_decision_key "$1") || return 1
  note=$(status_line_note "$1")
  _fm_decision_key_transition_allowed "$key" "$note" || return 1
  status_daemon_socket_blocker_note "$key"$'\tblocked\t'"$note" "${2:-}" >/dev/null
}

# Rows of the `active_steps[N]{...}:` table in the captured run output
# ($RUN_OUT), which the pipeline emits only while a step is actually running or
# fixing. Column order is deliberately not assumed: the header's own indentation
# bounds the block, and callers below read the table as text.
nm_active_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*active_steps\[[0-9]+\]\{/ { hdr = index($0, "active_steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

# Rows of the `steps[N]{step,status,findings,duration_ms}:` table in the
# captured run output ($RUN_OUT) - the full per-step ledger, present on
# terminal runs too, unlike active_steps[] which the pipeline emits only while
# a step is actually running or fixing. Column order is deliberately not
# assumed: the header's own indentation bounds the block, and callers below
# read the table as text.
nm_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*steps\[[0-9]+\]\{/ { hdr = index($0, "steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

nm_run_published_pr() {
  nm_steps_rows | awk -F, '
    { gsub(/[[:space:]"]/, "", $1); gsub(/[[:space:]"]/, "", $2) }
    $1 == "push" || $1 == "pr" {
      count[$1]++
      if ($2 == "completed") completed[$1]++
    }
    END { exit !(count["push"] == 1 && completed["push"] == 1 &&
                 count["pr"] == 1 && completed["pr"] == 1) }
  '
}

# 0 when the pipeline itself reports RECENT activity on an actively running or
# fixing step. The client prefixes a step's `last_activity` with `quiet` once no
# step log or native-agent lifecycle event has arrived for longer than its
# configured quiet warning, so its own recency verdict is the signal here rather
# than a second threshold invented in firstmate. Positive evidence is required:
# an absent table is not recency, so a run record that merely still says
# `running` while nothing executes it never reads as alive.
nm_run_activity_is_recent() {
  local rows
  rows=$(nm_active_steps_rows)
  [ -n "$rows" ] || return 1
  ! printf '%s\n' "$rows" | grep -q 'quiet'
}

# 0 when a terminal FAILED run's only failure is the ci monitor step and the
# ci log's last recognized marker reads checks green. Requires the exact
# shape, all on positive evidence: a steps[] table where every step completed
# except exactly `ci` failed (any other non-completed status, or a second
# failed step, disqualifies), plus nm_ci_checks_state=green (a genuinely red
# check, or an unreadable ci log, keeps the failure a failure). This is the
# orphaned-CI-monitor gap (2026-09-05 jr-voice): a run held for a captain
# merge decision polls until the shared daemon restarts under it and marks
# the run failed, although GitHub's own check state - the actual shippability
# authority - is green and every substantive step completed.
nm_failed_run_is_green_held_ci() {
  local rows row rest step status saw_ci_failed
  rows=$(nm_steps_rows)
  [ -n "$rows" ] || return 1
  saw_ci_failed=0
  while IFS= read -r row; do
    row=$(trim "$row")
    step=$(trim "${row%%,*}")
    rest=${row#*,}
    status=$(strip_quotes "$(trim "${rest%%,*}")")
    case "$status" in
      completed) continue ;;
      failed)
        [ "$step" = ci ] || return 1
        saw_ci_failed=1
        continue
        ;;
      *) return 1 ;;
    esac
  done <<EOF
$rows
EOF
  [ "$saw_ci_failed" = 1 ] || return 1
  [ "$(nm_ci_checks_state)" = green ]
}

# Reclassify a terminal failed run as done (held-for-merge) when
# nm_failed_run_is_green_held_ci matches, surfacing the run's PR URL so the
# supervisor reads the concrete review-ready outcome instead of a failure.
nm_reclassify_failed_run_as_held_green() {
  nm_failed_run_is_green_held_ci || return 1
  RUN_STATE="done"
  RUN_DETAIL="checks green: PR held for merge (ci monitor ended)"
  local pr_url
  pr_url=$(strip_quotes "$(nm_field pr)")
  [ -n "$pr_url" ] && RUN_DETAIL="$RUN_DETAIL: $pr_url"
  return 0
}

# 0 when an explicit probe proves the shared daemon down: `no-mistakes daemon
# status` is the canonical down-probe (the same one fm-brief.sh hands crews
# before a blocked append) and exits non-zero when the daemon is not running.
# Bounded like every other CLI call; a probe that fails for any reason -
# refused socket, timeout, non-zero answer - means the daemon is not provably
# up, which is the only fact the coarse fallback needs.
nm_daemon_probe_down() {
  fm_nm_run_checked "$WT" "$NM_TIMEOUT" daemon status >/dev/null || return 0
  return 1
}

nm_observe_socket_blocker() {
  local probe_budget=$NM_TIMEOUT remaining deadline=${FM_CREW_STATE_DEADLINE_EPOCH:-}
  [ -s "$LOG" ] || return 1
  if [ -n "$deadline" ]; then
    remaining=$((deadline - $(date +%s) - 2))
    [ "$remaining" -gt 0 ] || return 1
    [ "$remaining" -ge "$probe_budget" ] || probe_budget=$remaining
  fi
  [ "$probe_budget" -gt 0 ] || return 1
  fm_run_timed "$probe_budget" bash -c '
    . "$1/fm-classify-lib.sh"
    decisions=$(status_open_decisions "$2") || exit 1
    blocker=
    while IFS= read -r decision; do
      if note=$(status_daemon_socket_blocker_note "$decision"); then
        blocker=$note
      fi
    done <<< "$decisions"
    [ -n "$blocker" ] || exit 1
    diagnostic=$(cd "$3" && no-mistakes daemon status 2>&1)
    case "$?" in
      0) exit 0 ;;
      124) exit 1 ;;
    esac
    status_reports_daemon_socket_down "$diagnostic" daemon-status || exit 1
    printf "%s" "$blocker"
  ' fm-socket-blocker "$SCRIPT_DIR" "$LOG" "$WT"
}

nm_ci_step_status() {
  local row rest
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  rest=${row#*,}
  strip_quotes "$(trim "${rest%%,*}")"
}

nm_effective_ci_step_status() {
  local step_status
  if [ "${RUN_STATUS:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  step_status=$(nm_ci_step_status)
  if [ -n "$step_status" ]; then
    printf '%s' "$step_status"
    return 0
  fi
  if [ "${RUN_STATUS:-}" = ci ]; then
    printf 'running'
  fi
}

# Root cause of the PR #252 incident (2026-07): for a repo where merge is left
# to the captain, no-mistakes' ci step (and therefore top-level status/outcome)
# stays "running" for the ENTIRE CI-monitor phase, including long after GitHub
# reports every check green - it only reaches outcome=passed once the PR is
# actually merged (or failed/cancelled if closed). `axi status`'s steps[] table
# never distinguishes "still waiting on checks" from "checks green, waiting on
# merge": both read as plain `ci,running,...`. The only place that transition is
# recorded is the ci step's own log text, e.g. "all CI checks passed - still
# monitoring until merged or closed" (verified against 360+ real run logs under
# ~/.no-mistakes/logs/*/ci.log on the installed v1.32.2 binary, including the
# actual PR #252 run). Reads the ci step's log tail via `axi logs` and scans it
# for the MOST RECENT recognized marker (the log is append-only/chronological,
# so the last match is current): passed checks mean CI is green right now,
# still only waiting on merge/close.
nm_ci_checks_state() {
  local run_id log_tail marker
  run_id=$(strip_quotes "$(nm_field id)")
  [ -n "$run_id" ] || { printf 'unknown'; return; }
  log_tail=$(nm_run axi logs --step ci --run "$run_id") || true
  [ -n "$log_tail" ] || { printf 'unknown'; return; }
  marker=$(printf '%s\n' "$log_tail" \
    | grep -E 'CI checks passed|no CI checks reported - still monitoring|no CI checks reported yet|checks failed|issues detected|CI checks running|base branch advanced.*re-arming CI monitor timeout' \
    | tail -1)
  case "$marker" in
    *"checks passed"*) printf 'green' ;;
    *"no CI checks reported - still monitoring"*) printf 'no-checks' ;;
    *"no CI checks reported yet"*|*"checks failed"*|*"issues detected"*|*"CI checks running"*|*"base branch advanced"*"re-arming CI monitor timeout"*) printf 'not-ready' ;;
    *) printf 'unknown' ;;
  esac
}
# Coarse fallback when the bare `axi status` answer is not this branch's own
# matching run: either it names another branch (routine once several crews
# validate the same underlying repo concurrently - a worktree with its own
# active run reliably gets that run answered, even under concurrent load), or
# it names this branch's run but the strict head rule rejected it. The real
# run-listing command is the top-level `no-mistakes runs` (the `axi` surface
# has no runs-listing subcommand; tests/fm-crew-state.test.sh owns the
# 2026-07-02 dead-code incident history this fallback replaced).
# fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh is the ONE owner of
# the ledger format, the newest-row-decides rule, its live-over-terminal
# exception, and the anchored pipeline-continuation recognition
# (model-routing-benchmark-hardening: an active fix round whose head object the
# task copy never fetched used to be rejected here, letting the older failed row
# answer as current), so both attribution routes share one rule.
# The same reader is also consulted when `axi status` DID bind this branch's run
# but that run is terminal, to find a live sibling run for this worktree.
nm_runs_list() {
  nm_run runs --limit "$FM_CREW_STATE_RUNS_LIMIT"
}

# CREW_BRANCH is empty at detached HEAD (a just-spawned crew, or a scout's
# scratch worktree); with no branch there is no run to attribute to this crew.
CREW_BRANCH=
CREW_HEAD=
if [ "$KIND" = ship ]; then
  if [ "$STATE_PURPOSE" = action ]; then
    CREW_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  else
    IFS=$'\t' read -r CREW_BRANCH CREW_HEAD < <(fm_nm_worktree_checkout "$WT")
  fi
fi

# 0 if the active axi-status run's head field matches this worktree's code
# identity. Branch match is a precondition (caller). Rule owned by
# fm_nm_head_matches_worktree in bin/fm-nm-run-lib.sh.
nm_run_head_matches_worktree() {
  local run_head
  run_head=$(strip_quotes "$(nm_field head)")
  fm_nm_head_matches_worktree "$WT" "$run_head" "$CREW_HEAD"
}

emit_attributed_run() {
  local checkout_current=true accepted now acceptance_timeout
  if [ "$STATE_PURPOSE" != action ]; then
    if [ "${FM_CREW_STATE_SNAPSHOT:-0}" = 1 ]; then
      fm_nm_worktree_checkout_matches "$WT" "$CREW_BRANCH" "$CREW_HEAD" || checkout_current=false
      require_current_launch
    else
      # shellcheck source=bin/fm-timeout-lib.sh
      . "$SCRIPT_DIR/fm-timeout-lib.sh"
      acceptance_timeout=$((10#$NM_TIMEOUT))
      [ "$acceptance_timeout" -gt 0 ] || acceptance_timeout=10
      now=$(fm_monotonic_ms) || emit unknown none "task generation could not be revalidated"
      accepted=$(fm_run_timed --kill "$acceptance_timeout" node "$SCRIPT_DIR/fm-checkout-observation.mjs" standalone \
        "$((now + acceptance_timeout * 1000))" "$WT" "$CREW_BRANCH" "$CREW_HEAD" \
        "$SCRIPT_DIR/fm-nm-run-lib.sh" "$LIVE_META" "$SELECTED_ENDPOINT" 2>/dev/null) || accepted=
      case "$accepted" in
        current) ;;
        checkout-unverified) checkout_current=false ;;
        generation-replaced) emit unknown none "task generation changed during state read" ;;
        *) emit unknown none "task generation could not be revalidated" ;;
      esac
    fi
    if [ "$checkout_current" = true ]; then
      if [ "${FM_CREW_STATE_SNAPSHOT:-0}" = 1 ]; then
        printf 'run-checkout\t%s\t%s\t%s\t%s\n' "$CREW_BRANCH" "$CREW_HEAD" "${5:-}" "${6:-}"
      fi
    elif [ "$1:$2" != blocked:status-log ]; then
      emit unknown none "worktree changed during run state read" "${4:-}"
    fi
  fi
  emit "$@"
}

HAVE_RUN=0
# RUN_SOURCE distinguishes the two ways HAVE_RUN=1 can happen: "full" means
# $RUN_OUT is real `axi status` TOON with step/gate detail (including a
# same-branch run the strict head rule rejected but the ledger proved is this
# worktree's pipeline-owned continuation); "coarse" means only a bare status
# word came back from the runs-list fallback, so the run-step block below skips
# the TOON field parsing entirely for this crew.
RUN_SOURCE=full
COARSE_STATUS=""
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree, so skip the lookup for them and read state from pane/log directly.
if [ "$KIND" = ship ] && [ -n "$CREW_BRANCH" ] && command -v no-mistakes >/dev/null 2>&1; then
  RUN_OUT=$(nm_run axi status)
  if [ -n "$RUN_OUT" ]; then
    run_branch=$(strip_quotes "$(nm_field branch)")
    # Head equality, or the pipeline-owned-active exemption: while the
    # pipeline owns this branch, the daemon's own branch attribution is
    # authoritative and the lane head need not be a git object here
    # (fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh).
    if [ -n "$run_branch" ] && [ "$run_branch" = "$CREW_BRANCH" ] \
      && { nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT"; }; then
      HAVE_RUN=1
      # Live-over-terminal (bin/fm-nm-run-lib.sh). Bare `axi status` answers
      # with the most-recently-touched run, which after a pipeline crash is the
      # dead run sitting at this worktree's exact commit while the live run
      # that replaced it validates a descendant commit on the same branch. Both
      # bind, so a terminal answer is provisional until the ledger has been
      # asked whether this worktree also has a live run. Only a live word
      # displaces it: a terminal run with no live sibling keeps its full
      # `axi status` step and gate detail rather than degrading to the ledger.
      if ! fm_nm_run_is_active "$RUN_OUT"; then
        live_status=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$(nm_runs_list)" "" "$CREW_HEAD")
        if [ "$(fm_nm_run_status_class "$live_status")" = live ]; then
          COARSE_STATUS=$live_status
          RUN_SOURCE=coarse
        fi
      fi
    else
      # The active-or-most-recent run is for another branch, or it names this
      # branch with a head this copy cannot verify (a pipeline-advanced fix
      # round, or a rewritten tip). Deliberately nested inside
      # `[ -n "$RUN_OUT" ]`: an empty/timed-out primary call means the CLI
      # itself did not respond, so retrying it immediately with a second
      # bounded call would just double the wait for no better answer.
      ledger_run=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$(nm_runs_list)" "" "$CREW_HEAD" with-head)
      IFS=$'\t' read -r COARSE_STATUS ledger_head <<< "$ledger_run"
      if [ -n "$COARSE_STATUS" ]; then
        HAVE_RUN=1
        RUN_SOURCE=coarse
        if [ "$run_branch" = "$CREW_BRANCH" ] \
          && { [ "$STATE_PURPOSE" = action ] \
            || { [ "$COARSE_STATUS" = running ] && fm_nm_run_is_active "$RUN_OUT" \
              && fm_nm_run_heads_agree "$(strip_quotes "$(nm_field head)")" "$ledger_head"; }; }; then
          RUN_SOURCE=full
        fi
      fi
    fi
  fi
fi

# --- run-step authoritative path -------------------------------------------

if [ "$HAVE_RUN" = 1 ]; then
  RUN_STATE=working
  RUN_DETAIL=""
  RUN_PR=""
  [ "$RUN_SOURCE" != full ] || RUN_PR=$(strip_quotes "$(nm_field pr)")
  CI_STEP_STATUS=""
  CI_LOG_STATE=""
  RUN_STATUS=""
  if [ "$RUN_SOURCE" = coarse ]; then
    # No step/gate detail is available from the plain runs list - only ever
    # true/working, done, or failed. A crew genuinely parked at a gate still
    # gets full detail once `axi status` reports its own branch again (e.g.
    # once its own step is the most-recently-touched one), and its own
    # needs-decision/blocked status-log append (a captain-relevant VERB) is
    # surfaced by each supervisor's span classification (fm-classify-lib.sh's
    # status_span_first_actionable) regardless of this coarse-vs-full
    # distinction, so a real gate is never silently missed.
    case "$COARSE_STATUS" in
      running)   RUN_STATE=working; RUN_DETAIL="validating (background run)" ;;
      completed) RUN_STATE="done";  RUN_DETAIL="run completed" ;;
      failed)
        # The ledger row is terminal but the coarse path has no steps table
        # and no ci log, so the orphaned-monitor shape cannot be recognized
        # here. With the daemon provably down, the row is unverified evidence
        # from a dead instrument and must not read as work failure.
        if nm_daemon_probe_down; then
          RUN_STATE=unknown
          RUN_DETAIL="no-mistakes daemon unreachable; last ledger record failed - unverified"
        else
          RUN_STATE=failed; RUN_DETAIL="run failed"
        fi ;;
      cancelled) RUN_STATE=failed;  RUN_DETAIL="run cancelled" ;;
      *)         RUN_STATE=unknown; RUN_DETAIL="runs list status: $COARSE_STATUS" ;;
    esac
  else
    status=$(strip_quotes "$(nm_field status)")
    RUN_STATUS=$status
    outcome=$(strip_quotes "$(nm_field outcome)")
    awaiting=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*awaiting_agent:' | head -1 || true)
    gate_status=$(nm_gate_status)
    has_gate=0
    nm_has_gate && has_gate=1

    if [ -n "$outcome" ]; then
      case "$outcome" in
        passed)        RUN_STATE="done"; RUN_DETAIL="run passed: PR merged/closed" ;;
        checks-passed) RUN_STATE="done"; RUN_DETAIL="checks green: PR ready for review" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)     RUN_STATE=failed; RUN_DETAIL="run cancelled" ;;
        *)             RUN_STATE=unknown; RUN_DETAIL="outcome: $outcome" ;;
      esac
    elif [ -n "$awaiting" ] || [ "$status" = awaiting_approval ] || [ "$status" = fix_review ] || [ -n "$gate_status" ] || [ "$has_gate" = 1 ]; then
      if [ "$has_gate" = 1 ]; then
        gate=$(nm_gate_line_name)
      else
        gate=$(nm_gate_name)
      fi
      [ -n "$gate" ] || gate=$status
      [ -n "$gate" ] || gate=gate
      RUN_STATE=parked
      RUN_DETAIL="parked at $gate"
      fcount=$(nm_gate_findings_count)
      [ -n "$fcount" ] && RUN_DETAIL="$RUN_DETAIL: $fcount finding(s)"
      if printf '%s\n' "$RUN_OUT" | grep -q 'ask-user'; then
        RUN_DETAIL="$RUN_DETAIL (ask-user: authority decision)"
      fi
    else
      case "$status" in
        ci)             RUN_STATE=working; RUN_DETAIL="ci running" ;;
        running|fixing) RUN_STATE=working; RUN_DETAIL="validating ($status)" ;;
        completed)      RUN_STATE="done"; RUN_DETAIL="run completed" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)      RUN_STATE=failed;  RUN_DETAIL="run cancelled" ;;
        "")             RUN_STATE=working; RUN_DETAIL="run active" ;;
        *)              RUN_STATE=working; RUN_DETAIL="run active ($status)" ;;
      esac
      if [ "$RUN_STATE" = working ]; then
        CI_STEP_STATUS=$(nm_effective_ci_step_status)
        case "$CI_STEP_STATUS" in
          running)
            CI_LOG_STATE=$(nm_ci_checks_state)
            case "$CI_LOG_STATE" in
              green)
                RUN_STATE="done"
                RUN_DETAIL="checks green: PR ready for review (still monitoring for merge/close)"
                ;;
              no-checks)
                RUN_STATE="done"
                RUN_DETAIL="no CI checks reported: PR awaiting merge"
                ;;
            esac
            ;;
          fixing)
            CI_LOG_STATE=not-ready
            ;;
        esac
      fi
    fi
  fi

  DAEMON_OBSERVATION=
  if [ "$STATE_PURPOSE" != action ] && SOCKET_BLOCKER=$(nm_observe_socket_blocker); then
    if [ -n "$SOCKET_BLOCKER" ]; then
      emit_attributed_run blocked status-log "${SOCKET_BLOCKER}${SEP}daemon socket down"
    fi
    DAEMON_OBSERVATION=daemon-reachable
  fi
  if [ "$REQUIRE_LAUNCH_EVIDENCE" = false ] && [ "$RUN_STATE" = working ] && log_reports_ci_ready; then
    if [ "$RUN_SOURCE" = coarse ]; then
      emit_attributed_run "done" status-log "$(status_line_note "$LOG_LINE")${SEP}run still monitoring PR" "$DAEMON_OBSERVATION"
    fi
    [ -n "$CI_STEP_STATUS" ] || CI_STEP_STATUS=$(nm_effective_ci_step_status)
    if [ "$RUN_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    elif [ "$CI_STEP_STATUS" = running ] && [ -z "$CI_LOG_STATE" ]; then
      CI_LOG_STATE=$(nm_ci_checks_state)
    elif [ "$CI_STEP_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    fi
    if [ "$CI_LOG_STATE" != not-ready ]; then
      emit_attributed_run "done" status-log "$(status_line_note "$LOG_LINE")${SEP}run still monitoring PR" "$DAEMON_OBSERVATION"
    fi
  fi

  # Reconcile the status log. A needs-decision/blocked log line that the run-step
  # has moved past (anything but a genuinely parked run) is deterministically
  # stale: the gate resolved and the run resumed or finished.
  #
  # A refused or missing daemon socket is positive daemon-down evidence and
  # outranks any attributed run record, including a terminal one left behind
  # after the daemon stopped. Other blocked claims caused by a timed-out drive
  # call are contradicted only when the run reports recent
  # activity; the answer is then to steer the crew to reattach without touching
  # the shared daemon.
  case "$LOG_VERB" in
    needs-decision|blocked)
      if [ "$STATE_PURPOSE" = action ] && [ "$LOG_VERB" = blocked ] \
        && { status_reports_daemon_socket_down "$LOG_LINE" || log_reports_no_mistakes_socket_blocker "$LOG_LINE" qualified-only; }; then
        emit blocked status-log "$(status_line_note "$LOG_LINE")${SEP}daemon socket down despite attributed run record"
      fi
      if [ "$RUN_STATE" != parked ]; then
        if [ "$RUN_STATE" = working ]; then
          if [ "$LOG_VERB" = blocked ] \
            && { if [ "$STATE_PURPOSE" != action ] && log_reports_no_mistakes_socket_blocker "$LOG_LINE"; then
                   [ "$DAEMON_OBSERVATION" = daemon-reachable ]
                 else
                   [ "$REQUIRE_LAUNCH_EVIDENCE" = false ] && log_claims_pipeline_unreachable "$LOG_LINE"
                 fi; } \
            && { [ "$RUN_STATUS" = running ] || [ "$RUN_STATUS" = fixing ]; } \
            && nm_run_activity_is_recent; then
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded: run alive, not a daemon failure (steer reattach)"
          else
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded by active run"
          fi
        else
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded (run $RUN_STATE)"
        fi
      fi
      ;;
  esac

  green_head= green_push_base=
  if [ "$RUN_STATE" = "done" ] && [ "$RUN_SOURCE" = full ]; then
    case "$RUN_DETAIL" in
      checks\ green:*)
        if [ -n "$RUN_PR" ]; then
          RUN_DETAIL="$RUN_DETAIL${SEP}run PR: $RUN_PR"
          if [ "${FM_CREW_STATE_SNAPSHOT:-0}" = 1 ]; then
            green_head=$(strip_quotes "$(nm_field head)")
            case "$green_head" in
              ''|*[!0-9a-f]*) green_head= ;;
              *)
                if [ "${#green_head}" -ne 40 ] && [ "${#green_head}" -ne 64 ]; then
                  green_head=$(fm_nm_resolve_commit "$WT" "$green_head")
                fi ;;
            esac
            if [ -n "$green_head" ] && nm_run_published_pr; then
              registered_pr=$(fm_meta_get "$META" pr)
              registered_head=$(fm_meta_get "$META" pr_head)
              if [ -z "$registered_pr" ] || [ "$registered_pr" = "$RUN_PR" ]; then
                if [ -z "$registered_head" ]; then
                  green_push_base=none
                elif [[ "$registered_head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] \
                  && GIT_NO_LAZY_FETCH=1 git -C "$WT" merge-base --is-ancestor "$registered_head" "$green_head" 2>/dev/null; then
                  green_push_base=$registered_head
                fi
              fi
            fi
          fi
        fi
        ;;
    esac
  fi
  emit_attributed_run "$RUN_STATE" run-step "$RUN_DETAIL" "$DAEMON_OBSERVATION" "$green_head" "$green_push_base"
fi

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so only positive evidence that the target is gone may
# read as death - a backend that failed to answer is unknown, never death, for
# both classifier-backed backends (tmux and herdr) - and every death-class
# verdict reports unknown rather than trusting a possibly-stale status log as
# the current state.
[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
require_current_endpoint
if [ "$KIND" = secondmate ]; then
  [ "$STATE_PURPOSE" != action ] || emit unknown none "no current-state source available"
  if [ "${FM_CREW_STATE_SNAPSHOT:-0}" = 1 ]; then
    MATE_AGENT=${FM_CREW_STATE_MATE_OBSERVATION:-unverified}
  else
    MATE_REGISTRY_BYTES=${FM_SNAPSHOT_REGISTRY_BYTES:-65536}
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    MATE_AGENT=$(FM_HOME="$FM_HOME" FM_ROOT="$FM_ROOT" fm_run_timed "$ENDPOINT_TIMEOUT" bash -c '
      . "$1/fm-backend.sh"
      shift
      fm_backend_observed_agent_state "$@"
    ' fm-secondmate-observation "$SCRIPT_DIR" "$META" "$ID" "$DATA/secondmates.md" "$MATE_REGISTRY_BYTES" 2>/dev/null) \
      || true
  fi
  require_current_endpoint
  case "${MATE_AGENT##*$'\n'}" in
    alive) ;;
    present) emit unknown none "no current-state source available (endpoint present, agent unverified)" ;;
    missing) emit unknown none "backend target gone: $BACKEND_TARGET" ;;
    dead) emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)" ;;
    *) emit unknown none "backend unreachable ($TASK_BACKEND endpoint state unverified)" ;;
  esac
  emit unknown none "no current-state source available"
fi

if [ "$REQUIRE_LAUNCH_EVIDENCE" = true ] && [[ "$TASK_BACKEND" = herdr || "$TASK_BACKEND" = zellij ]]; then
  if [ "${FM_CREW_STATE_SNAPSHOT:-0}" = 1 ]; then
    report_endpoint=$(fm_backend_report_endpoint_state "$TASK_BACKEND" "$BACKEND_TARGET" "$EXPECTED_LABEL")
  else
    report_endpoint=$(fm_backend_run_timed "$((10#$ENDPOINT_TIMEOUT * 1000))" \
      fm_backend_report_endpoint_state "$TASK_BACKEND" "$BACKEND_TARGET" "$EXPECTED_LABEL") || report_endpoint=unreadable
  fi
  require_current_endpoint
  REPORT_ENDPOINT=$report_endpoint
  case "$REPORT_ENDPOINT" in
    present) ;;
    missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    *) emit unknown none "backend unreachable ($TASK_BACKEND endpoint state unverified)" ;;
  esac
elif ! pane_readable "$BACKEND_TARGET"; then
  # A failed probe is not itself evidence the pane is gone: the herdr CLI can
  # error or stall under load, and tmux can fail to be executed at all (a
  # trimmed PATH) or answer non-definitively, while the pane is alive - a busy
  # box would otherwise score dozens of live claims dead. Both backends own a
  # recovery-grade classifier (fm_backend_agent_state), which separates the
  # outcomes:
  #   missing - the endpoint is authoritatively absent: herdr's pane get
  #             answered pane_not_found, or fm_tmux_exact_target confirmed
  #             absence under the same contract startup recovery uses.
  #   dead    - the endpoint exists but confidently has no agent (herdr's agent
  #             get answered agent_not_found, or its registration lingers over a
  #             pane whose processes are nothing but shells - issue #4115;
  #             tmux's readable foreground process group is nothing but
  #             shells), still positive death evidence.
  #   alive   - the endpoint and its agent answered and only the heavy
  #             scrollback read failed, so the live state is classified by the
  #             normal flow below instead of being discarded.
  #   anything else - the cheap probes themselves failed to answer or
  #             contradicted themselves, which is unknown, never death.
  # Backends with no classifier (orca, zellij, and cmux all report unverified)
  # keep their historical endpoint-check-failure-means-gone reading.
  case "$TASK_BACKEND" in
    tmux|herdr)
      require_current_endpoint
      AGENT_STATE=$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET")
      ;;
    *) AGENT_STATE=none ;;
  esac
  case "$TASK_BACKEND:$AGENT_STATE" in
    tmux:alive|herdr:alive)
      ;;
    tmux:missing|herdr:missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    tmux:dead|herdr:dead)
      emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)"
      ;;
    tmux:*|herdr:*)
      emit unknown none "backend unreachable ($TASK_BACKEND endpoint state: $AGENT_STATE)"
      ;;
    *)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
  esac
fi

# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
require_current_endpoint
if [ "$REQUIRE_LAUNCH_EVIDENCE" = true ] \
  && { [ "$TASK_BACKEND" != herdr ] || [[ "$HARNESS" == cursor* || "$HARNESS" == muse* ]]; }; then
  emit unknown pane "harness turn evidence is not bound to the current launch"
fi
BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET")
case "$REQUIRE_LAUNCH_EVIDENCE:${BUSY_VERDICT%% *}" in
  true:busy|true:idle) emit unknown pane "harness turn evidence is not bound to the current launch" ;;
  *:busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
  *:idle) ;;
  *) emit unknown pane "harness state unavailable ($BUSY_VERDICT)" ;;
esac

# Fall back to the status log's last line, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew fall through instead of rendering
# `unknown` with the resolution note as `doing`. map_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  LOG_STATE=$(map_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
