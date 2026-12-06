#!/usr/bin/env bash
# fm-timeout-lib.sh - the single owner of bounded command execution.
#
# Sourced, never executed. Provides one hard-bound runner so no caller has to
# re-derive the coreutils/BSD/perl selection, and so every bounded call in this
# repo agrees on what "the bound was hit" means.
#
#   fm_timeout_mechanism
#       Prints the mechanism fm_run_timed will use on this host: "timeout",
#       "gtimeout", "perl", or "bash". Set FM_TIMEOUT_MECHANISM_OVERRIDE=bash
#       to force the dependency-free fallback.
#
#   fm_gnu_timeout
#       Prints the name of an available GNU coreutils timeout executable or
#       returns nonzero. This capability check is independent of the runner
#       preference used by fm_run_timed.
#
#   fm_run_timed [--kill | --wait-on-term] <seconds> <command> [args...]
#       Runs the command with a hard bound. Exit status is the command's own,
#       except 124, which means the bound was hit (GNU timeout's convention,
#       reproduced by the perl and bash fallbacks).
#       --kill uses KILL at the deadline when a timed-out operation cannot
#       safely continue during the normal TERM grace period.
#       --wait-on-term lets a wrapped command finish handling TERM before the
#       timeout or gtimeout shell wrapper exits, within the existing KILL
#       allowance. The Perl and Bash fallbacks keep their normal TERM behavior.
#
# A non-positive bound is not a bound: `timeout 0` and the perl fallback's
# `alarm 0` both disable the deadline, so callers must reject 0 before calling.
#
# All four mechanisms terminate the whole process GROUP, not just the direct
# child, so a hung grandchild (a vendor CLI spawned by a wrapper script, a git
# fetch spawned by a sweep) cannot outlive the bound. GNU/BSD `timeout` does
# this by default because it does not run the command in the foreground process
# group. The Perl fallback sets up the group with setpgid before arming the
# alarm and signals it via a negative pid. The Bash fallback uses monitor
# mode to give the bounded child its own group before signaling it.
set -u

FM_SWEEP_TERM_GRACE_SECONDS=2

fm_timeout_mechanism() {
  if [ "${FM_TIMEOUT_MECHANISM_OVERRIDE:-}" = bash ]; then
    printf 'bash\n'
  elif command -v timeout >/dev/null 2>&1; then
    printf 'timeout\n'
  elif command -v gtimeout >/dev/null 2>&1; then
    printf 'gtimeout\n'
  elif command -v perl >/dev/null 2>&1; then
    printf 'perl\n'
  else
    printf 'bash\n'
  fi
}

fm_gnu_timeout() {
  local runner version
  for runner in timeout gtimeout; do
    version=$(LC_ALL=C command "$runner" --version 2>/dev/null </dev/null) || continue
    case "$version" in
      *'(GNU coreutils)'*) printf '%s\n' "$runner"; return 0 ;;
    esac
  done
  return 1
}

fm_run_bash_timeout() {
  local seconds=$1 signal=$2 command_status deadline_status child_pid watchdog_pid command_rc recorded_rc monitor_was_on=0
  shift 2
  command_status=$(mktemp "${TMPDIR:-/tmp}/fm-bash-timeout-command.XXXXXX" 2>/dev/null) || return 124
  deadline_status="${command_status}.deadline"
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m
  (
    set +m
    "$@"
    command_rc=$?
    printf '%s\n' "$command_rc" > "$command_status"
    exit "$command_rc"
  ) &
  child_pid=$!
  (
    set +m
    sleep "$seconds"
    printf 'expired\n' > "$deadline_status"
    kill -s "$signal" -- "-$child_pid" 2>/dev/null || true
    if [ "$signal" = TERM ]; then
      sleep 0.2
      kill -KILL -- "-$child_pid" 2>/dev/null || true
    fi
    exit 124
  ) &
  watchdog_pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m

  if wait "$child_pid" 2>/dev/null; then
    command_rc=0
  else
    command_rc=$?
  fi
  if [ -s "$deadline_status" ]; then
    wait "$watchdog_pid" 2>/dev/null || true
    command_rc=124
  else
    kill -TERM -- "-$watchdog_pid" 2>/dev/null || kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    recorded_rc=$(cat "$command_status" 2>/dev/null || true)
    case "$recorded_rc" in ''|*[!0-9]*) ;; *) command_rc=$recorded_rc ;; esac
  fi
  rm -f "$command_status" "$deadline_status" 2>/dev/null || true
  return "$command_rc"
}

fm_run_external_timeout() {
  local runner=$1 seconds=$2 signal=$3 wait_on_term=$4 status_file runner_pid runner_rc command_rc
  local -a timeout_args
  shift 4
  timeout_args=(-k 1)
  [ "$signal" != KILL ] || timeout_args=(-s KILL)
  status_file=$(mktemp "${TMPDIR:-/tmp}/fm-timeout-status.XXXXXX" 2>/dev/null) || return 124
  # Run timeout asynchronously so its pid - also the process-group id created
  # by GNU/BSD timeout without --foreground - remains available for cleanup.
  # A shell wrapper can exit promptly on TERM while one of its descendants
  # ignores TERM; timeout then considers the command finished and does not send
  # its configured KILL. Explicitly reap that leftover group on a real timeout.
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  "$runner" "${timeout_args[@]}" "$seconds" bash -c '
    status_file=$1
    if [ "$2" = 1 ]; then
      trap "exit 143" TERM
    fi
    shift 2
    "$@"
    command_rc=$?
    printf "%s\n" "$command_rc" > "$status_file"
    exit "$command_rc"
  ' _ "$status_file" "$wait_on_term" "$@" &
  runner_pid=$!
  if wait "$runner_pid"; then
    runner_rc=0
  else
    runner_rc=$?
  fi
  command_rc=$(cat "$status_file" 2>/dev/null || true)
  rm -f "$status_file" 2>/dev/null || true
  case "$command_rc" in
    ''|*[!0-9]*) ;;
    *) [ "$command_rc" -le 255 ] && return "$command_rc" ;;
  esac
  case "$runner_rc" in
    124|137)
      kill -KILL -- "-$runner_pid" 2>/dev/null || true
      return 124
      ;;
    *) return "$runner_rc" ;;
  esac
}

fm_monotonic_ms() {
  node -p 'String(process.hrtime.bigint() / 1000000n)'
}

fm_timeout_seconds() {  # <milliseconds>
  printf '%d.%03d' "$(( $1 / 1000 ))" "$(( $1 % 1000 ))"
}

fm_cancel_startup_child() {
  startup_cancel=${startup_cancel:-$1}
  [ -n "$startup_child" ] || return 0
  trap '' HUP INT TERM
  kill -TERM "$startup_child" 2>/dev/null || true
  wait "$startup_child" 2>/dev/null || true
  exit "$startup_cancel"
}

fm_run_startup_interruptible() {
  local startup_child='' startup_cancel='' rc=0 restore_monitor=0
  if [ "$1" = --own-group ]; then
    shift
    if [[ "$-" != *m* ]]; then
      set -m || return 1
      restore_monitor=1
    fi
  fi
  trap 'fm_cancel_startup_child 129' HUP
  trap 'fm_cancel_startup_child 130' INT
  trap 'fm_cancel_startup_child 143' TERM
  [ -z "$startup_cancel" ] || exit "$startup_cancel"
  "$@" &
  startup_child=$!
  [ "$restore_monitor" -eq 0 ] || set +m
  [ -z "$startup_cancel" ] || fm_cancel_startup_child "$startup_cancel"
  wait "$startup_child" || rc=$?
  trap - HUP INT TERM
  return "$rc"
}

# Run the command as its own process session and, when it exits, reap every
# process group left in that session, including groups that nested bounds
# created. With --deadline-only, a command that exits normally without timing
# out leaves its session alone.
fm_run_startup_deadline() {  # [--deadline-only] --network-budget <seconds> <seconds> <command...>
  local scope=startup scanner python='' network_budget
  if [ "${1:-}" = --deadline-only ]; then
    scope=deadline
    shift
  fi
  [ "$#" -ge 4 ] && [ "$1" = --network-budget ] || return 2
  network_budget=$2
  case "$network_budget" in ''|*[!0-9]*|0) return 2 ;; esac
  shift 2
  scanner=$(type -P ps) || {
    printf 'NETWORK_CHECKS: startup process scanner ps is unavailable\n' >&2
    return 127
  }
  case ${OSTYPE:-} in
    darwin*)
      python=$(type -P python3) || {
        printf 'NETWORK_CHECKS: startup process scanner python3 is unavailable\n' >&2
        return 127
      }
      ;;
  esac
  # shellcheck disable=SC2016 # Node evaluates the template literals.
  exec node -e '
    const { execFileSync, spawn } = require("node:child_process");
    const { writeFileSync } = require("node:fs");
    const { createInterface } = require("node:readline");
    const [scope, seconds, networkBudget, graceSeconds, scanner, python, command, ...args] = process.argv.slice(1);
    const diagnostic = process.env.FM_STARTUP_REAP_DIAGNOSTIC;
    const env = { ...process.env };
    delete env.FM_STARTUP_REAP_DIAGNOSTIC;
    if (scope === "startup") env.FM_TIMEOUT_STARTUP_SCOPE = "1";
    const cloneRefreshTimedOut = 76;
    const grace = Number(graceSeconds) * 1000;
    const termUntil = new Map();
    function signalGroup(group, signal) {
      try {
        process.kill(-group, signal);
      } catch (error) {
        if (error.code !== "ESRCH" && error.code !== "EPERM") throw error;
      }
    }
    function sessionGroups(session) {
      const options = { encoding: "utf8", timeout: 5000, killSignal: "SIGKILL" };
      if (process.platform === "darwin") {
        const groups = execFileSync(python, ["-c", `
import os, subprocess, sys
session = int(sys.argv[1])
rows = subprocess.check_output([sys.argv[2], "-ax", "-o", "pid=", "-o", "pgid=", "-o", "stat="], text=True, timeout=4)
if not rows.strip():
    raise RuntimeError("empty process snapshot")
for row in rows.splitlines():
    pid, group, state = row.split()
    if int(group) <= 1 or state[0] in "ZX":
        continue
    try:
        if os.getsid(int(pid)) == session:
            print(group)
    except ProcessLookupError:
        continue
`, String(session), scanner], options);
        return new Set(groups.trim().split(/\s+/).filter(Boolean).map(Number));
      }
      const rows = execFileSync(scanner, ["-ax", "-o", "pgid=", "-o", "sid=", "-o", "stat="], options);
      const groups = new Set();
      for (const row of rows.trim().split("\n")) {
        const fields = row.match(/^\s*(\d+)\s+(\d+)\s+(\S+)\s*$/);
        if (!fields) throw new Error("invalid process snapshot");
        const [, group, sid, state] = fields;
        if (Number(group) > 1 && Number(sid) === session && !/^[ZX]/.test(state)) groups.add(Number(group));
      }
      return groups;
    }
    let child, interrupted, deadline, holdReason, reaping = false;
    function stop(status) {
      interrupted ??= status;
      if (child?.pid) reapSession(child.pid);
    }
    process.on("SIGHUP", () => stop(129));
    process.on("SIGINT", () => stop(130));
    process.on("SIGTERM", () => stop(143));
    try {
      sessionGroups(process.pid);
    } catch (error) {
      console.error(`NETWORK_CHECKS: startup process scanner is unavailable (${error.code ?? error.status ?? "error"})`);
      process.exit(127);
    }
    child = spawn(command, args, {
      detached: true,
      env,
      stdio: ["inherit", "inherit", "inherit", "pipe"],
    });
    const expiresAt = performance.now() + Number(seconds) * 1000;
    deadline = setTimeout(() => stop(124), Number(seconds) * 1000);
    const control = child.stdio[3];
    const frames = createInterface({ input: control });
    frames.on("error", () => stop(1));
    frames.once("line", () => {
      if (reaping) return;
      clearTimeout(deadline);
      deadline = setTimeout(() => stop(124),
        Math.min(Number(networkBudget) * 1000, expiresAt - performance.now()));
      frames.once("line", (line) => {
        if (reaping) return;
        const match = /^clone-cleanup ([1-9][0-9]*)$/.exec(line);
        if (!match) return stop(1);
        const group = Number(match[1]);
        let groups;
        try {
          groups = sessionGroups(child.pid);
        } catch {
          setTimeout(() => reapProcesses(child.pid, group), 100).unref();
          control.write("reaping\n");
          return;
        }
        if (!groups.has(group)) return control.write("clean\n");
        try {
          stopGroup(group, performance.now(), true);
          setTimeout(() => reapProcesses(child.pid, group), grace).unref();
          control.write("reaping\n");
        } catch {
          stop(1);
        }
      });
    });
    child.once("error", (error) => {
      clearTimeout(deadline);
      control.destroy();
      console.error(error.message);
      process.exitCode = interrupted ?? 127;
    });
    child.once("exit", (code, exitSignal) => {
      control.destroy();
      if (scope === "deadline" && interrupted === undefined && exitSignal === null
          && code !== 124 && code !== cloneRefreshTimedOut) {
        clearTimeout(deadline);
        process.exitCode = code;
        return;
      }
      reapSession(child.pid);
    });
    if (interrupted !== undefined) stop(interrupted);

    function stopGroup(group, now, resume = false) {
      const until = termUntil.get(group);
      if (until === undefined) {
        signalGroup(group, "SIGTERM");
        if (resume) signalGroup(group, "SIGCONT");
        termUntil.set(group, now + grace);
      } else if (now >= until) {
        signalGroup(group, "SIGKILL");
      }
    }

    function reapSession(session) {
      if (reaping) return;
      reaping = true;
      clearTimeout(deadline);
      control.destroy();
      reapProcesses(session);
    }

    function reportHold(reason) {
      if (holdReason) return;
      holdReason = reason;
      const message = `NETWORK_CHECKS: startup cleanup unproven, claim held (${reason}). If the claim persists, restart the host before starting this home again.`;
      if (diagnostic) {
        try { writeFileSync(diagnostic, message + "\n", { flag: "wx" }); } catch {}
      }
    }

    function reapProcesses(session, targetGroup) {
      const targeted = targetGroup !== undefined;
      let firstGraceEnds = termUntil.get(targetGroup);
      function scheduleScan(callback, delay) {
        const timer = setTimeout(callback, delay);
        if (targeted) timer.unref();
      }
      function reap(confirmOnly = false) {
        if (targeted && reaping) return;
        let groups;
        try {
          groups = sessionGroups(session);
          if (targeted) groups = groups.has(targetGroup) ? [targetGroup] : [];
          else groups = [...groups];
        } catch (error) {
          if (!targeted) {
            reportHold(`process scan: ${error.code ?? error.status ?? "error"}`);
            if (!confirmOnly && child.exitCode === null && child.signalCode === null) {
              stopGroup(session, performance.now());
            }
          }
        }
        if (groups?.length === 0) {
          if (targeted) {
            termUntil.delete(targetGroup);
            return;
          }
          if (holdReason) {
            console.error(`NETWORK_CHECKS: startup cleanup confirmed after a temporary scan failure (${holdReason}).`);
          }
          const code = child.exitCode;
          process.exitCode = interrupted ?? (code === cloneRefreshTimedOut ? 0 : code)
            ?? (child.signalCode === "SIGKILL" ? 137 : 143);
          return;
        }
        if (confirmOnly) {
          if (!targeted) {
            reportHold("process groups still running");
            setInterval(() => {}, 2147483647);
          }
          return;
        }
        const now = performance.now();
        for (const group of groups ?? []) {
          if (targeted || firstGraceEnds === undefined || now >= firstGraceEnds) stopGroup(group, now, targeted);
        }
        firstGraceEnds ??= now + grace;
        const scanDelay = groups ? 20 : 100;
        if (now < firstGraceEnds + 3000) {
          scheduleScan(reap, scanDelay);
        } else {
          const lastGraceEnds = targeted ? now : Math.max(now, ...termUntil.values());
          scheduleScan(() => reap(true), lastGraceEnds - now + scanDelay);
        }
      }
      reap();
    }
  ' -- "$scope" "$1" "$network_budget" "$FM_SWEEP_TERM_GRACE_SECONDS" "$scanner" "$python" "${@:2}"
}

fm_run_timed() {  # [--kill | --wait-on-term] <seconds> <command...>
  local seconds signal=TERM wait_on_term=0
  case "$1" in
    --kill) signal=KILL; shift ;;
    --wait-on-term) wait_on_term=1; shift ;;
  esac
  seconds=$1
  shift
  case "$(fm_timeout_mechanism)" in
    timeout) fm_run_external_timeout timeout "$seconds" "$signal" "$wait_on_term" "$@" ;;
    gtimeout) fm_run_external_timeout gtimeout "$seconds" "$signal" "$wait_on_term" "$@" ;;
    perl)
      perl -MTime::HiRes=alarm -MPOSIX=setpgid -MErrno=EACCES,ESRCH -e '
        my ($timeout, $signal) = splice @ARGV, 0, 2;
        my $pid = fork;
        die "fork failed: $!" unless defined $pid;
        if (!$pid) {
          defined setpgid(0, 0) or die "child setpgid failed: $!";
          exec @ARGV or die "exec failed: $!";
        }
        defined setpgid($pid, $pid) or $! == EACCES or $! == ESRCH or die "parent setpgid failed: $!";
        local $SIG{ALRM} = sub {
          kill $signal, -$pid;
          if ($signal eq "TERM") {
            select undef, undef, undef, 0.2;
            kill "KILL", -$pid;
          }
          exit 124;
        };
        alarm $timeout;
        waitpid $pid, 0;
        exit($? >> 8);
      ' "$seconds" "$signal" "$@"
      ;;
    bash) fm_run_bash_timeout "$seconds" "$signal" "$@" ;;
    *) return 124 ;;
  esac
}

fm_run_timed_private_bash() {  # <seconds> <shell-code> <arg> [args...]
  local seconds=$1 code=$2
  shift 2
  # shellcheck disable=SC2016 # The child Bash builds its own argument list.
  fm_run_timed --kill "$seconds" bash -uc '
    while IFS= read -r -d "" arg <&3; do
      set -- "$@" "$arg"
    done
    exec 3<&-
    unset arg
  '"$code" _ 3< <(printf '%s\0' "$@") </dev/null
}
