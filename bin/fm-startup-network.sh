#!/usr/bin/env bash
# fm-startup-network.sh - the deferred startup stage of a session start.
#
# WHY THIS EXISTS. Every external-network call a session start makes used to run
# BEFORE the digest printed, on a hook that blocks session initialization: `gh
# auth status`, the secondmate liveness and convergence sweeps (per-secondmate
# remote probes, which bootstrap runs concurrently), pending remote
# handoff delivery, and the fleet-sync fetch of every project clone. None of
# those calls is individually bounded, so one unreachable host could consume the
# whole FM_SESSION_START_TIMEOUT budget and truncate the digest outright, turning
# a slow network into a startup that never printed the work queue at all.
# For continuing sessions this script runs that work off the blocking path.
# The digest uses bounded local reads while these checks run concurrently in a
# detached worker, and their result is reported back inline when it finishes in
# time, or as a durable wake when it does not. The locked startup's bounded
# inactive-outcome scan also runs here because its local current-state reads can
# be just as slow; that scan publishes its own findings to the durable wake queue.
# Locked startup also publishes the home summary here, before the sweeps, so
# sampling every worker cannot consume the blocking digest's runtime budget.
# Startup-only runs this stage in the foreground after the local digest so the
# run can report its result while the temporary startup owner still exists.
#
# WHAT IS PRESERVED. Nothing is dropped. bin/fm-bootstrap.sh remains the single
# owner of every network sweep and still runs all of them, unchanged, via its
# FM_BOOTSTRAP_NETWORK=only phase. bin/fm-inactive-reconcile.sh remains the
# owner of the startup scan and its separate watcher cadence. Deferral changes
# WHEN they run, not WHETHER, and three properties make the later run safe:
#   - The work is idempotent detection. A run whose report is lost (killed
#     worker, truncated digest, crashed session) loses no finding: the next run
#     re-derives the same inactive terminal child, dead secondmate, stuck clone,
#     or undelivered handoff. There is no once-only signal to miss.
#   - Finished results are durable. Network sweep output lands in
#     state/.startup-network.report and reaches the agent either inline in the
#     digest or, when it finishes too late for the digest to inline it, as a
#     `check: startup-network` wake. Inactive-scan findings land directly in the
#     ordinary durable wake queue. The report wakes only when the late result is
#     itself actionable (state is not "done", or bootstrap emitted something
#     other than its explicit BOOTSTRAP_INFO no-action record;
#     report_requires_wake owns that transport test). A late-finishing clean run is not captain-facing progress
#     (AGENTS.md section 8) and never becomes a wake row; it is still durable
#     in the report file for `... report` to read on demand. Only a durable
#     acknowledgement written after harvest prints the finished result
#     suppresses the wake, so a claimant that exits first cannot lose the
#     result. While the worker is still running the digest states by name what
#     is not yet confirmed. For held cleanup diagnostics, see the launch-bound
#     session ownership section of docs/configuration.md.
#   - The worker takes the acquisition claim a successor needs to publish its
#     owner record, then rechecks the captured owner under that claim before
#     running the sweep. On a launch-bound home it passes the generation and
#     claim holder proof to bootstrap and the inactive-outcome scan, and it
#     owns the sweep deadline and holds the claim through deadline cleanup.
#
# Usage: fm-startup-network.sh start --locked <0|1> --harvest-pid <pid>
#          Launch the detached worker and return immediately. Single-flight: a
#          running worker is reused only when its phases cover this request and,
#          for locked work, its recorded owner generation matches. A probe-only
#          worker therefore cannot satisfy a later locked request; the later
#          request gets a distinct generation and runs the locked phases. A
#          different owner generation also gets a distinct worker run. --locked 1 asks
#          for the inactive-outcome scan and mutating sweeps as well as the
#          read-only probe; --locked 0 asks for the probe only. --harvest-pid
#          names the session-start process
#          that will try to print the result inline, so the worker can tell
#          whether a wake is still needed.
#        fm-startup-network.sh run --locked <0|1>
#          Run the checks in the foreground and publish the result. This is what
#          `start` detaches with its private generation reservation; run it
#          directly to redo the stage by hand from the lock-owning harness.
#        fm-startup-network.sh harvest --pid <pid>
#          Print the digest's NETWORK CHECKS section and release the inline-print
#          claim. Called by bin/fm-session-start.sh, not by hand.
#        fm-startup-network.sh report
#          Print the current state and report without changing anything.
#          While a cleanup diagnostic is present, print it in place of the
#          normal report. Only `report` prints per-step elapsed times.
#        fm-startup-network.sh wait [<seconds>]
#          Block until the report is published, up to <seconds> (default 120).
#          Print a held cleanup diagnostic and exit 1 if one appears.
#          For operators and tests. Session start does not call wait.
#        fm-startup-network.sh ready <lock-pid>
#          Read-only: exit 0 only for a successfully published locked generation
#          belonging to this live session owner. Exit 1 for incomplete work.
#          This does not certify individual secondmate endpoint bindings.
#        fm-startup-network.sh owner <lock-pid>
#          Read-only: verify the generation belongs to this exact live process,
#          independently of whether its checks have finished.
#
# STATE, all under this home's state/ and gitignored with it:
#   .startup-network.status   key=value record - generation, lock_pid, state,
#                             pid, started, finished, rc, locked, phases, and
#                             lock_identity (the session-lock generation when
#                             available, otherwise base64 of fm_pid_identity),
#                             and whether the report was published. The single
#                             source of truth for what ran and how it ended.
#   .startup-network.report   the sweep output, byte for byte as
#                             bin/fm-bootstrap.sh produced it, plus a
#                             NETWORK_CHECKS: line whenever the stage itself
#                             could not complete or had to downgrade.
#   .startup-network.claim    the generation and pid of a session start that
#                             intends to print the result inline; a matching live
#                             claimant gives harvest a bounded chance to finish.
#   .startup-network.delivered
#                             a durable acknowledgement that harvest printed the
#                             current finished result; only this suppresses its
#                             wake.
#   .startup-network.timings  per-step elapsed times for the last run, in
#                             bin/fm-timing-lib.sh's tab-separated format: the
#                             stage total, one record per network phase (gh auth,
#                             secondmate liveness, secondmate convergence, handoff
#                             delivery, fleet sync), one per secondmate for the
#                             remote-touching steps (id and host), and one per
#                             project clone. Published for a timed-out or failed
#                             run too, where a partial record is the answer.
#                             Diagnostic only: nothing reads it to make a
#                             decision, and losing it never downgrades a run.
#   .startup-network.lock     serializes publication, harvest acknowledgement,
#                             and the wake decision.
#
# Reconciliation and network sweeps share FM_STARTUP_NETWORK_TIMEOUT (default
# 120s). See fm-home-summary-refresh.sh --help for the FM_HOME_SUMMARY_TIMEOUT
# worker deadline and the separate failure cleanup deadline.
# For a launch-bound continuing session, the aggregate sweep deadline includes
# time for the summary worker, failure cleanup, and its termination grace.
# The separate network budget starts after the summary attempt. Startup-only
# runs within the network timeout capped by the time remaining for startup.
# A finished timeout is reported as an actionable NETWORK_CHECKS: line.
# bin/fm-timeout-lib.sh remains the single owner of bounded execution.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

STATUS_FILE="$STATE/.startup-network.status"
REPORT_FILE="$STATE/.startup-network.report"
CLAIM_FILE="$STATE/.startup-network.claim"
DELIVERED_FILE="$STATE/.startup-network.delivered"
TIMINGS_FILE="$STATE/.startup-network.timings"
PUBLISH_LOCK="$STATE/.startup-network.lock"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# fm-timing-lib.sh owns the per-step elapsed record this stage publishes beside
# its report. Recording is opt-in per run: it stays inert until cmd_run points
# FM_TIMING_LOG at a file, so nothing else that sources these scripts pays for it.
# shellcheck source=bin/fm-timing-lib.sh
. "$SCRIPT_DIR/fm-timing-lib.sh"
# fm-wake-lib.sh owns both the portable lock helpers used below and the durable
# wake queue this stage publishes into.
case "${1:-}" in ready|owner) FM_WAKE_NO_MKDIR=1 ;; esac
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

usage() {
  sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-startup-network.sh" | sed 's/^# \{0,1\}//; $d'
}

status_get() {  # <key>
  [ -f "$STATUS_FILE" ] || return 0
  sed -n "s/^$1=//p" "$STATUS_FILE" 2>/dev/null | tail -1
}

report_unproven_cleanup() {
  local reap_error="$STATE/.lock.acquire/reap-error"
  [ -f "$reap_error" ] && [ -s "$reap_error" ] && [ ! -L "$reap_error" ] && cat "$reap_error" 2>/dev/null
}

lock_identity_value() {  # <pid>; encode the shared identity for this line record
  local identity
  if fm_session_owner_mode_active "$STATE"; then
    fm_session_lock_read "$STATE/.lock" && [ "$FM_SESSION_LOCK_PID" = "$1" ] || return 1
    if [ -n "$FM_SESSION_LOCK_GENERATION" ]; then
      printf '%s\n' "$FM_SESSION_LOCK_GENERATION"
      return 0
    fi
  fi
  identity=$(fm_pid_identity "$1") || return 1
  printf '%s' "$identity" | base64 | tr -d '\r\n'
}

write_atomic() {  # <dest>, content on stdin
  local dest=$1 tmp
  tmp=$(mktemp "$dest.XXXXXX" 2>/dev/null) || return 1
  if cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dest" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

now() { date +%s; }

age_of() {  # <epoch> - seconds since, or empty when unreadable
  local then=$1
  case "$then" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$(( $(now) - then ))"
}

stage_budget() {
  local budget=${FM_STARTUP_NETWORK_TIMEOUT:-120}
  case "$budget" in ''|*[!0-9]*|0) budget=120 ;; esac
  printf '%s' "$budget"
}

summary_budget() {
  local budget=${FM_HOME_SUMMARY_TIMEOUT:-60}
  case "$budget" in ''|*[!0-9]*|0) budget=60 ;; esac
  printf '%s' "$budget"
}

worker_budget() {
  local budget
  budget=$(stage_budget)
  [ "$(status_get phases)" != probe,sweeps ] || budget=$(( budget + $(summary_budget) ))
  printf '%s' "$budget"
}

delivery_budget() {
  local budget=${FM_SESSION_START_TIMEOUT:-120}
  case "$budget" in ''|*[!0-9]*|0) budget=120 ;; esac
  printf '%s' "$budget"
}

# Is a `running` record a stage that is genuinely still in flight? Two
# independent proofs are required, because either one alone can lie: a recorded
# pid can be reused by an unrelated process, and a worker killed with its process
# group (which is what a truncated digest does) leaves the record behind
# untouched. A record that outlives the stage's own aggregate bound is therefore
# treated as abandoned no matter what its pid says, which keeps "in progress"
# from becoming a permanent state.
worker_alive() {
  local pid started age
  pid=$(status_get pid)
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  started=$(status_get started)
  age=$(age_of "$started")
  case "$age" in ''|*[!0-9]*) return 0 ;; esac
  [ "$age" -le "$(( $(worker_budget) + 30 ))" ]
}

# The exact phase names the digest and the report use, so "what has not been
# confirmed yet" is always answerable from the status record alone.
phase_label() {  # <phases>
  case "$1" in
    probe) printf 'GitHub authentication' ;;
    probe,sweeps) printf 'GitHub authentication, dead-secondmate relaunch, secondmate convergence, pending handoff delivery, project clone refresh with its drift reporting, inactive terminal-outcome reconciliation, and home-summary publication' ;;
    *) printf 'the deferred network checks' ;;
  esac
}

# --- start -------------------------------------------------------------------

worker_covers_request() {  # <locked> <lock-pid> <identity>
  local locked=$1 lock_pid=$2 identity=$3
  [ "$locked" != 1 ] && return 0
  [ "$(status_get lock_pid)" = "$lock_pid" ] \
    && { ! fm_session_owner_mode_active "$STATE" || [ "$(status_get lock_identity)" = "$identity" ]; } \
    && [ "$(status_get phases)" = probe,sweeps ]
}

cmd_start() {  # <locked> <harvest-pid>
  local locked=$1 harvest_pid=$2 lock_pid generation worker_pid phases started lock_generation='' identity
  [ "${FM_SESSION_OWNER_KIND:-}" != startup ] || return 1
  mkdir -p "$STATE" 2>/dev/null || return 1
  # Captured HERE, at the moment the caller still holds the lock, and carried to
  # the worker: re-reading the lock later would only prove that SOME session
  # holds it, which is exactly the case this guard exists to reject.
  if [ "$locked" = 1 ]; then
    fm_session_lock_owned_by_self "$STATE" || return 1
    lock_pid=$FM_SESSION_LOCK_PID lock_generation=$FM_SESSION_LOCK_GENERATION
  else
    lock_pid=$(cat "$STATE/.lock" 2>/dev/null || true)
  fi

  identity=${lock_generation:-$(lock_identity_value "$lock_pid" 2>/dev/null || true)}
  fm_lock_acquire_wait "$PUBLISH_LOCK"
  if [ "$(status_get state)" = running ] && worker_alive \
    && worker_covers_request "$locked" "$lock_pid" "$identity"; then
    # A worker whose phases cover this request is still going. Starting another
    # would duplicate its work and, for a locked request, race the same mutating
    # sweeps, so leave it alone and let harvest report its real state.
    generation=$(status_get generation)
    printf '%s\t%s\n' "$generation" "$harvest_pid" > "$CLAIM_FILE" 2>/dev/null || true
    fm_lock_release "$PUBLISH_LOCK"
    return 0
  fi

  generation="$(now).$$.$harvest_pid"
  started=$(now)
  phases=probe
  [ "$locked" != 1 ] || phases=probe,sweeps
  if ! write_atomic "$STATUS_FILE" <<EOF
state=running
pid=0
started=$started
locked=$locked
phases=$phases
generation=$generation
lock_pid=$lock_pid
lock_identity=$identity
EOF
  then
    fm_lock_release "$PUBLISH_LOCK"
    return 1
  fi

  # Detached three ways, each closing a different failure:
  #   - stdio to /dev/null, because the digest's stdout is a pipe the harness
  #     reads to EOF; a worker holding that pipe open would strand session
  #     initialization behind the very work this stage exists to take off the
  #     blocking path.
  #   - nohup, so the worker outlives the shell that launched it.
  #   - its OWN process group (monitor mode), because the caller runs inside the
  #     digest's bounded child and that bound terminates its whole process group.
  #     Sharing the group would kill the worker on a truncated startup and, worse,
  #     orphan the bootstrap child it had already launched into a separate group -
  #     leaving unbounded network work running with nothing left to bound it. Its
  #     own group means a truncated digest leaves this stage running under its own
  #     deadline, which is exactly the independence deferral is for.
  local monitor_was_on=0
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  nohup "$SCRIPT_DIR/fm-startup-network.sh" run --locked "$locked" --lock-pid "$lock_pid" \
    --generation "$generation" --lock-generation "$lock_generation" \
    >/dev/null 2>&1 </dev/null &
  worker_pid=$!
  if ! write_atomic "$STATUS_FILE" <<EOF
state=running
pid=$worker_pid
started=$started
locked=$locked
phases=$phases
generation=$generation
lock_pid=$lock_pid
lock_identity=$identity
EOF
  then
    kill "$worker_pid" 2>/dev/null || true
    fm_lock_release "$PUBLISH_LOCK"
    [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
    return 1
  fi
  printf '%s\t%s\n' "$generation" "$harvest_pid" > "$CLAIM_FILE" 2>/dev/null || true
  fm_lock_release "$PUBLISH_LOCK"
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  return 0
}

# --- run ---------------------------------------------------------------------

# Re-verify mutation authority immediately before the mutating sweeps: "my
# session held the lock a moment ago" is not enough for a worker that outlives
# the command which launched it.
#
# Compare the captured owner under the acquisition lease. This lets the
# worker finish its idempotent sweeps after the requesting process exits.
# Missing, unreadable, or different owner proof leaves only the read-only probe.
# Bootstrap owns the meaning of its output protocol: silence is success,
# BOOTSTRAP_INFO is an explicit completed no-action fact, and every other line
# is a diagnostic. This delivery layer does not maintain a second semantic
# prefix list or decide what a diagnostic means; it only applies that producer-
# supplied transport type. Unknown non-empty output fails safe by waking.
report_requires_wake() {  # <state>
  local state=$1
  [ "$state" = "done" ] || return 0
  [ -s "$REPORT_FILE" ] || return 1
  awk 'NF && $0 !~ /^BOOTSTRAP_INFO:/ { found=1; exit } END { exit !found }' \
    "$REPORT_FILE" 2>/dev/null
}

await_delivery() {  # <generation> <state>
  local generation=$1 state=$2 limit waited=0 claim_record claim_generation claim_pid claim_live
  limit=$(( $(delivery_budget) * 10 ))
  while [ "$waited" -lt "$limit" ]; do
    claim_live=0
    fm_lock_acquire_wait "$PUBLISH_LOCK"
    if [ "$(status_get generation)" != "$generation" ]; then
      fm_lock_release "$PUBLISH_LOCK"
      return 0
    fi
    if [ -f "$DELIVERED_FILE" ]; then
      fm_lock_release "$PUBLISH_LOCK"
      return 0
    fi
    if [ -f "$CLAIM_FILE" ]; then
      claim_record=$(cat "$CLAIM_FILE" 2>/dev/null || true)
      IFS=$'\t' read -r claim_generation claim_pid <<EOF
$claim_record
EOF
      if [ "$claim_generation" = "$generation" ]; then
        case "$claim_pid" in
          ''|*[!0-9]*) ;;
          *) kill -0 "$claim_pid" 2>/dev/null && claim_live=1 ;;
        esac
      fi
      [ "$claim_live" -eq 1 ] || rm -f "$CLAIM_FILE" 2>/dev/null || true
    fi
    if [ "$claim_live" -eq 0 ]; then
      if report_requires_wake "$state"; then
        fm_wake_append check startup-network \
          "check: startup-network: deferred startup network checks finished ($state); read them with $FM_ROOT/bin/fm-startup-network.sh report" \
          || true
      fi
      fm_lock_release "$PUBLISH_LOCK"
      return 0
    fi
    fm_lock_release "$PUBLISH_LOCK"
    sleep 0.1
    waited=$((waited + 1))
  done
  fm_lock_acquire_wait "$PUBLISH_LOCK"
  if [ "$(status_get generation)" != "$generation" ] || [ -f "$DELIVERED_FILE" ]; then
    fm_lock_release "$PUBLISH_LOCK"
    return 0
  fi
  if report_requires_wake "$state"; then
    fm_wake_append check startup-network \
      "check: startup-network: deferred startup network checks finished ($state); read them with $FM_ROOT/bin/fm-startup-network.sh report" \
      || true
  fi
  fm_lock_release "$PUBLISH_LOCK"
}

publish() {  # <generation> <state> <phases> <locked> <started> <rc> <output-file> <timing-file>
  local generation=$1 state=$2 phases=$3 locked=$4 started=$5 rc=$6 out=$7 timings=${8:-} report_published=1
  fm_lock_acquire_wait "$PUBLISH_LOCK"
  if [ "$(status_get generation)" != "$generation" ]; then
    fm_lock_release "$PUBLISH_LOCK"
    return 0
  fi
  # Timings are published for EVERY outcome, including timeout and failure: a run
  # that hit the bound is exactly the run whose per-step record is worth having,
  # and whatever the killed sweeps managed to append is a real partial answer.
  # A timing record is diagnostic only, so a failure to publish it is discarded
  # rather than downgrading the run - the report itself is the contract.
  if [ -n "$timings" ] && [ -f "$timings" ]; then
    write_atomic "$TIMINGS_FILE" < "$timings" || true
  fi
  if ! write_atomic "$REPORT_FILE" < "$out"; then
    state=failed
    rc=1
    report_published=0
  fi
  rm -f "$DELIVERED_FILE" 2>/dev/null || true
  write_atomic "$STATUS_FILE" <<EOF || true
state=$state
pid=$$
started=$started
finished=$(now)
rc=$rc
locked=$locked
phases=$phases
generation=$generation
lock_pid=$(status_get lock_pid)
lock_identity=$(status_get lock_identity)
report_published=$report_published
EOF
  fm_lock_release "$PUBLISH_LOCK"
  if [ "${FM_SESSION_OWNER_KIND:-}" != startup ]; then
    await_delivery "$generation" "$state"
  fi
}

run_home_summary() {
  env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-home-summary-refresh.sh" ||
    printf 'HOME_SUMMARY: deferred publication failed; the prior ledger is retained; see the producer diagnostic above\n'
}

run_network_bootstrap() {  # <lock-pid> [legacy-sweep-budget]
  local -a runner=()
  [ "$#" -ne 2 ] || runner=(fm_run_timed "$2")
  # shellcheck disable=SC2016
  ${runner[@]+"${runner[@]}"} env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_BOOTSTRAP_NETWORK=only FM_BOOTSTRAP_NETWORK_LOCK_PID="$1" bash -c '
    if [ -n "${FM_BOOTSTRAP_NETWORK_LOCK_GEN:-}" ]; then
      . "$1/fm-session-lock-record-lib.sh"
      fm_session_network_worker_owns_claim "$FM_STATE_OVERRIDE" || exit 75
    fi
    "$1/fm-inactive-reconcile.sh" scan --startup 3>&- >/dev/null 2>&1 || true
    exec "$1/fm-bootstrap.sh"
  ' _ "$SCRIPT_DIR"
}

lock_unchanged() {  # <lock-pid> <owner-generation>
  local expected=$1
  if fm_session_owner_mode_active "$STATE"; then
    [ -n "$2" ] && fm_session_lock_matches_generation "$STATE" "$expected" "$2"
    return
  fi
  case "$expected" in ''|*[!0-9]*) return 1 ;; esac
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] \
    && [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$expected" ]
}

# The claim holder controls the deadline and keeps the acquisition claim
# until required cleanup within the sweep's process session is proven.
run_sweeps() {  # <lock-pid> <owner-generation> <sweep-budget>
  local lock_pid=$1 lock_generation=$2 budget=$3 claim="$STATE/.lock.acquire"
  local deadline=$3 reap_mode=() began=$SECONDS
  local claim_owner
  fm_session_owner_context || return 75
  if [ "$FM_SESSION_OWNER_KIND" = startup ]; then
    fm_lock_try_acquire "$claim" startup-network || return 75
  else
    # Reserve 10 seconds for failed summary cleanup plus the timeout's kill grace.
    deadline=$((budget + $(summary_budget) + 2 + 10 + 1))
    reap_mode=(--deadline-only)
    until fm_lock_try_acquire "$claim" startup-network; do
      [ "$((SECONDS - began))" -lt "$deadline" ] || return 124
      sleep 0.1
    done
    deadline=$((deadline - (SECONDS - began)))
    [ "$deadline" -gt 0 ] || { fm_lock_release "$claim"; return 124; }
  fi
  trap 'fm_lock_release "$STATE/.lock.acquire"' EXIT
  lock_unchanged "$lock_pid" "$lock_generation" && fm_session_owner_context \
    && fm_session_owner_matches_context || return 75
  fm_session_owner_clear

  export FM_HOME FM_STATE_OVERRIDE="$STATE"
  export FM_BOOTSTRAP_NETWORK_LOCK_PID="$lock_pid" FM_BOOTSTRAP_NETWORK_LOCK_GEN="$lock_generation"
  export FM_BOOTSTRAP_NETWORK_WORKER_PID="$$" FM_BOOTSTRAP_NETWORK_WORKER_START
  FM_BOOTSTRAP_NETWORK_WORKER_START=$(cat "$claim/start" 2>/dev/null) || return 75
  fm_session_network_worker_owns_claim "$STATE" || return 75
  claim_owner=$(fm_lock_link_owner "$claim") || return 75
  FM_STARTUP_REAP_DIAGNOSTIC="$claim_owner/reap-error" \
    fm_run_startup_interruptible fm_run_startup_deadline ${reap_mode[@]+"${reap_mode[@]}"} \
      --network-budget "$budget" "$deadline" "$SCRIPT_DIR/fm-startup-network.sh" _checks "$lock_pid"
}

cmd_run() {  # <locked> <lock-pid> <network-generation> <owner-generation>
  local locked=$1 lock_pid=$2 generation=$3 lock_generation=$4 phases started budget out rc sweep_locked=0 downgraded=0 internal=0 timings stage_started
  mkdir -p "$STATE" 2>/dev/null || return 1
  started=$(now)
  budget=$(stage_budget)
  phases=probe
  if [ -n "$generation" ]; then
    fm_lock_acquire_wait "$PUBLISH_LOCK"
    if [ "$(status_get generation)" = "$generation" ] && [ "$(status_get pid)" = "$$" ]; then
      internal=1
      started=$(status_get started)
    fi
    fm_lock_release "$PUBLISH_LOCK"
    [ "$internal" -eq 1 ] || return 1
  elif [ "$locked" = 1 ] && ! fm_session_lock_owned_by_self "$STATE"; then
    downgraded=1
    locked=0
  fi
  if [ "$locked" = 1 ]; then
    if [ "$internal" -eq 0 ]; then
      lock_pid=$FM_SESSION_LOCK_PID lock_generation=$FM_SESSION_LOCK_GENERATION
    fi
    if lock_unchanged "$lock_pid" "$lock_generation"; then
      sweep_locked=1
      phases=probe,sweeps
    else
      downgraded=1
    fi
  fi

  if [ "$internal" -eq 0 ]; then
    generation="$(now).$$.manual"
    fm_lock_acquire_wait "$PUBLISH_LOCK"
    if [ "$(status_get state)" = running ] && worker_alive; then
      fm_lock_release "$PUBLISH_LOCK"
      return 1
    fi
    write_atomic "$STATUS_FILE" <<EOF || true
state=running
pid=$$
started=$started
locked=$sweep_locked
phases=$phases
generation=$generation
lock_pid=$lock_pid
lock_identity=${lock_generation:-$(lock_identity_value "$lock_pid" 2>/dev/null || true)}
EOF
    fm_lock_release "$PUBLISH_LOCK"
  fi

  out=$(mktemp "${TMPDIR:-/tmp}/fm-startup-network.XXXXXX" 2>/dev/null) || return 1
  # Recorded into a temp file rather than straight into state/ so a run that is
  # killed mid-sweep cannot leave a half-written artifact where the previous
  # run's complete one used to be; publish() promotes it atomically at the end.
  # Sweeps run in child processes (bin/fm-bootstrap.sh, and bin/fm-fleet-sync.sh
  # below it), so FM_TIMING_LOG is exported and appended to by all of them.
  timings=$(mktemp "${TMPDIR:-/tmp}/fm-startup-network-timings.XXXXXX" 2>/dev/null) || timings=
  [ -z "$timings" ] || fm_timing_start "$timings"
  stage_started=$(fm_timing_now_ms)
  rc=0
  if [ "$sweep_locked" -eq 1 ]; then
    if [ -z "$lock_generation" ]; then
      fm_lock_acquire_wait "$STATE/.lock.acquire"
      if lock_unchanged "$lock_pid" ''; then
        run_home_summary >>"$out" 2>&1
        run_network_bootstrap "$lock_pid" "$budget" >>"$out" 2>&1 || rc=$?
      else
        sweep_locked=0
        phases=probe
        downgraded=1
      fi
      fm_lock_release "$STATE/.lock.acquire"
    else
      fm_run_startup_interruptible --own-group "$SCRIPT_DIR/fm-startup-network.sh" _sweep "$lock_pid" "$lock_generation" "$budget" \
        >>"$out" 2>&1 || rc=$?
    fi
    if [ -n "$lock_generation" ] && [ "$rc" -eq 75 ]; then
      sweep_locked=0
      phases=probe
      downgraded=1
    fi
  fi
  if [ "$sweep_locked" -eq 0 ]; then
    rc=0
    fm_run_timed "$budget" env FM_BOOTSTRAP_NETWORK=only FM_BOOTSTRAP_DETECT_ONLY=1 \
      "$SCRIPT_DIR/fm-bootstrap.sh" >"$out" 2>&1 || rc=$?
  fi
  # The bounded run as a whole, so the per-phase records can be read against the
  # total even when the bound cut some of them off.
  fm_timing_record stage network-checks "$stage_started" "$phases"

  if [ "$downgraded" -eq 1 ]; then
    printf 'NETWORK_CHECKS: the fleet lock was no longer held by the session that requested these, so dead-secondmate relaunch, secondmate convergence, pending handoff delivery, and project clone refresh were skipped; they belong to whichever session holds the lock now\n' >> "$out"
  fi
  case "$rc" in
    0) publish "$generation" 'done' "$phases" "$sweep_locked" "$started" "$rc" "$out" "$timings" ;;
    124)
      printf 'NETWORK_CHECKS: hit the %ss bound before finishing, so %s may be incomplete; rerun %s/bin/fm-startup-network.sh run --locked %s\n' \
        "$budget" "$(phase_label "$phases")" "$FM_ROOT" "$sweep_locked" >> "$out"
      publish "$generation" timeout "$phases" "$sweep_locked" "$started" "$rc" "$out" "$timings"
      ;;
    *)
      printf 'NETWORK_CHECKS: the deferred check worker exited %s, so %s may be incomplete; rerun %s/bin/fm-startup-network.sh run --locked %s\n' \
        "$rc" "$(phase_label "$phases")" "$FM_ROOT" "$sweep_locked" >> "$out"
      publish "$generation" failed "$phases" "$sweep_locked" "$started" "$rc" "$out" "$timings"
      ;;
  esac
  rm -f "$out" 2>/dev/null || true
  [ -z "$timings" ] || rm -f "$timings" 2>/dev/null || true
  return 0
}

# --- harvest / report --------------------------------------------------------

print_finished() {  # <state>
  local state=$1 phases started finished took=unknown report_published scope='off the startup path'
  phases=$(status_get phases)
  started=$(status_get started)
  finished=$(status_get finished)
  report_published=$(status_get report_published)
  case "$started$finished" in
    ''|*[!0-9]*) ;;
    *) took=$((finished - started)) ;;
  esac
  [ "${FM_SESSION_OWNER_KIND:-}" != startup ] || scope='during this startup'
  printf 'completed %s in %ss: %s.\n' "$scope" "$took" "$(phase_label "$phases")"
  [ "$state" = 'done' ] || printf 'The stage itself did not finish cleanly (%s) - the NETWORK_CHECKS line below names what to rerun.\n' "$state"
  if [ "$report_published" = 0 ]; then
    printf 'NETWORK_CHECKS: could not publish the deferred check report, so %s results are unavailable; rerun %s/bin/fm-startup-network.sh run --locked %s\n' \
      "$(phase_label "$phases")" "$FM_ROOT" "$(status_get locked)"
  elif [ -s "$REPORT_FILE" ]; then
    cat "$REPORT_FILE"
    printf 'These ran AFTER the sections above were composed, so re-read any record a line here names.\n'
  else
    printf '(silent - no problems found)\n'
  fi
}

# Timing detail is printed only by the on-demand `report` command.
print_timings() {
  fm_timing_render "$TIMINGS_FILE"
}

print_pending() {
  local phases started age
  phases=$(status_get phases)
  started=$(status_get started)
  age=$(age_of "$started")
  printf 'IN PROGRESS - the deferred network checks have not finished yet.\n'
  printf 'NOT yet confirmed: %s.\n' "$(phase_label "$phases")"
  [ -z "$age" ] || printf 'Started %ss ago, bounded at %ss.\n' "$age" "$(worker_budget)"
  # shellcheck disable=SC2016  # The backticked wake name is literal digest text.
  printf 'Only a FAILED or otherwise actionable result arrives as a `check: startup-network` wake; a clean success stays silent.\n'
  printf 'The durable result is readable on demand with %s/bin/fm-startup-network.sh report; until it finishes, treat none of it as confirmed.\n' "$FM_ROOT"
}

print_state() {
  report_unproven_cleanup && return 0
  case "$(status_get state)" in
    done|timeout|failed) print_finished "$(status_get state)" ;;
    running)
      if worker_alive; then
        print_pending
      else
        printf 'NETWORK_CHECKS: the deferred check worker stopped before publishing, so %s did not complete; rerun %s/bin/fm-startup-network.sh run --locked %s\n' \
          "$(phase_label "$(status_get phases)")" "$FM_ROOT" "$(status_get locked)"
      fi
      ;;
    *) printf 'not started - no deferred network checks have run for this home yet.\n' ;;
  esac
  if [ "${1:-}" = timings ]; then print_timings; fi
}

cmd_owner() {
  local owner=${1:-} identity
  case "$owner" in ''|*[!0-9]*) return 1 ;; esac
  [ -f "$STATE/.lock" ] && [ ! -L "$STATE/.lock" ] || return 1
  fm_session_lock_read "$STATE/.lock" && [ "$FM_SESSION_LOCK_PID" = "$owner" ] || return 1
  if fm_session_owner_mode_active "$STATE"; then
    [ "$FM_SESSION_LOCK_KIND" != startup ] \
      && fm_session_owner_liveness "$owner" "$FM_SESSION_LOCK_START" || return 1
  else
    fm_session_lock_owner_alive "$owner" "$FM_SESSION_LOCK_START" || return 1
  fi
  [ -f "$STATUS_FILE" ] && [ ! -L "$STATUS_FILE" ] || return 1
  identity=$(lock_identity_value "$owner") || return 1
  awk -F= -v owner="$owner" -v identity="$identity" '
    { n[$1]++; v[$1]=substr($0,index($0,"=")+1) }
    END { exit !(n["lock_pid"] == 1 && n["lock_identity"] == 1 &&
      v["lock_pid"] == owner && v["lock_identity"] == identity) }
  ' "$STATUS_FILE"
}

cmd_ready() {
  local owner=${1:-} identity
  cmd_owner "$owner" || return 1
  identity=$(lock_identity_value "$owner") || return 1
  [ -f "$REPORT_FILE" ] && [ ! -L "$REPORT_FILE" ] || return 1
  # Open one atomically published record once; never combine fields from two
  # concurrent generations. Duplicate authoritative fields refuse readiness.
  awk -F= -v owner="$owner" -v identity="$identity" '
    { n[$1]++; v[$1]=substr($0,index($0,"=")+1) }
    END {
      split("generation phases lock_pid lock_identity locked state rc report_published", keys, " ")
      for (i in keys) if (n[keys[i]] != 1) exit 1
      exit !(v["generation"] != "" && v["phases"] == "probe,sweeps" &&
        v["lock_pid"] == owner && v["lock_identity"] == identity && v["locked"] == "1" && v["state"] == "done" &&
        v["rc"] == "0" && v["report_published"] == "1")
    }
  ' "$STATUS_FILE"
}

cmd_harvest() {  # <pid>
  local pid=$1 generation state claim_record claim_generation claim_pid
  fm_lock_acquire_wait "$PUBLISH_LOCK"
  generation=$(status_get generation)
  # Another session's live claim is left alone; the worker reaps a dead one.
  if [ -f "$CLAIM_FILE" ]; then
    claim_record=$(cat "$CLAIM_FILE" 2>/dev/null || true)
    IFS=$'\t' read -r claim_generation claim_pid <<EOF
$claim_record
EOF
    if [ "$claim_generation" = "$generation" ] \
      && { [ -z "$pid" ] || [ "$claim_pid" = "$pid" ]; }; then
      rm -f "$CLAIM_FILE" 2>/dev/null || true
    fi
  fi
  state=$(status_get state)
  print_state
  case "$state" in
    done|timeout|failed) [ "$(status_get report_published)" = 0 ] || write_atomic "$DELIVERED_FILE" <<EOF || true
delivered
EOF
      ;;
  esac
  fm_lock_release "$PUBLISH_LOCK"
}

cmd_wait() {  # <seconds>
  local limit=$1 waited=0
  case "$limit" in ''|*[!0-9]*) limit=120 ;; esac
  while [ "$waited" -lt "$limit" ]; do
    if report_unproven_cleanup; then return 1; fi
    case "$(status_get state)" in
      done|timeout|failed) return 0 ;;
      running) worker_alive || return 1 ;;
    esac
    sleep 1
    waited=$((waited + 1))
  done
  report_unproven_cleanup || true
  return 1
}

# --- entry -------------------------------------------------------------------

LOCKED=0
HARVEST_PID=
LOCK_PID=
GENERATION=
MODE=${1:-}
[ $# -eq 0 ] || shift
while [ $# -gt 0 ]; do
  case "$1" in
    --locked) LOCKED=${2:-0}; shift; [ $# -eq 0 ] || shift ;;
    --harvest-pid|--pid) HARVEST_PID=${2:-}; shift; [ $# -eq 0 ] || shift ;;
    --lock-pid) LOCK_PID=${2:-}; shift; [ $# -eq 0 ] || shift ;;
    --lock-generation) LOCK_GENERATION=${2:-}; shift; [ $# -eq 0 ] || shift ;;
    --generation) GENERATION=${2:-}; shift; [ $# -eq 0 ] || shift ;;
    -h|--help) usage; exit 0 ;;
    *) break ;;
  esac
done
case "$LOCKED" in 0|1) ;; *) LOCKED=0 ;; esac

case "$MODE" in
  start|run) if report_unproven_cleanup; then exit 1; fi ;;
esac

case "$MODE" in
  start) cmd_start "$LOCKED" "${HARVEST_PID:-0}" ;;
  run)
    if fm_session_owner_mode_active "$STATE"; then
      cmd_run "$LOCKED" "$LOCK_PID" "$GENERATION" "${LOCK_GENERATION:-}" || exit $?
    else
      cmd_run "$LOCKED" "$LOCK_PID" "$GENERATION" ''
    fi
    ;;
  _sweep)
    [ "$#" -eq 3 ] || exit 2
    case "$3" in ''|*[!0-9]*|0) exit 2 ;; esac
    run_sweeps "$1" "$2" "$3"
    exit $?
    ;;
  _checks)
    [ "$#" -eq 1 ] && fm_session_network_worker_owns_claim "$STATE" || exit 75
    run_home_summary 3>&-
    printf '\n' >&3 || exit 1
    run_network_bootstrap "$@"
    exit $?
    ;;
  harvest) cmd_harvest "${HARVEST_PID:-}" ;;
  report) print_state timings ;;
  ready) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_ready "$1" || exit $? ;;
  owner) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; cmd_owner "$1" || exit $? ;;
  wait) cmd_wait "${1:-120}" || exit $? ;;
  -h|--help) usage ;;
  *)
    printf 'fm-startup-network: unknown mode: %s\n' "${MODE:-<none>}" >&2
    printf 'usage: fm-startup-network.sh start|run|harvest|report|wait|ready|owner\n' >&2
    exit 2
    ;;
esac
exit 0
