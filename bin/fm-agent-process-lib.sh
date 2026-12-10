#!/usr/bin/env bash
# Backend-neutral harness-process identity.
# Sourced by bin/backends/tmux.sh and bin/backends/herdr.sh. This file is
# sourced by scripts and has no side effects on source.
#
# Why one owner: every runtime backend that proves an agent is alive does it by
# attributing operating-system processes - the pane's foreground process group
# on tmux, Herdr's `pane process-info` view plus the pane shell's descendants
# on Herdr - and the two must agree on what a given process name means, or a
# harness one backend recognizes silently reads as a dead pane on the other.
# The classifier moved here verbatim from the tmux adapter, where it was born;
# docs/tmux-backend.md "Agent liveness probe" owns the empirical basis for the
# names below, and tests/fm-tmux-agent-liveness.test.sh plus
# tests/fm-harness-liveness-drift-live-e2e.test.sh keep them honest.

# shellcheck source=bin/fm-session-lock-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-gemini-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/fm-gemini-lib.sh"

fm_agent_process_is_native_codex() {  # <executable>
  case "${1##*/}" in
    codex|codex-rs|codex-cli) return 0 ;;
    *) return 1 ;;
  esac
}

fm_agent_process_matches_harness() {  # <expected-harness> <name> <argv0>
  local expected=$1 path base
  case "$expected" in
    codex)
      fm_agent_process_is_native_codex "$2" || fm_agent_process_is_native_codex "$3" \
        || [ "${2##*/}" = codex-aarch64-apple-darwin ] || [ "${3##*/}" = codex-aarch64-apple-darwin ]
      return
      ;;
    cursor) fm_cursor_process_matches "$2" '' "$3" || fm_cursor_process_matches "$3" '' "$3"; return ;;
  esac
  for path in "$2" "$3"; do
    base=${path##*/}
    case "$expected:${base#-}" in
      claude:claude|opencode:opencode|\
      grok:grok|kimi:kimi|kimi:kimi-code|omp:omp|\
      pi:pi|pi:Pi|pi:pi-launcher|pi:pi-signed)
        return 0 ;;
      claude:[0-9]*)
        [[ "$path" =~ /share/claude/versions/[0-9]+\.[0-9]+\.[0-9]+$ ]] && return 0
        ;;
    esac
  done
  return 1
}

fm_agent_process_state_at_home() {  # <pid> <expected-harness> <canonical-home>
  local pid=$1 harness=$2 home=$3 proc start name argv0 args cwd entry profile='' use_proc=0
  [ -n "$home" ] && [ -n "$harness" ] || return 1
  start=$(fm_pid_start_time "$pid") || return 1
  proc=${FM_PROC_ROOT_OVERRIDE:-/proc}/$pid
  if [ -r "$proc/comm" ]; then
    use_proc=1
    cwd=$(cd -- "$proc/cwd" 2>/dev/null && pwd -P) || return 1
  else
    cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p') || return 1
    [[ "$cwd" = /* && "$cwd" != *$'\n'* ]] || return 1
    cwd=$(cd -- "$cwd" 2>/dev/null && pwd -P) || return 1
  fi
  [ "$cwd" = "$home" ] && fm_session_lock_start_matches "$pid" "$start" || return 1
  if [ "$use_proc" -eq 1 ]; then
    IFS= read -r name < "$proc/comm" || return 1
    IFS= read -r -d '' argv0 < "$proc/cmdline" || return 1
  else
    name=$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null) || return 1
    name=${name#"${name%%[![:space:]]*}"}
    args=$(LC_ALL=C ps -ww -p "$pid" -o args= 2>/dev/null) || return 1
    args=${args#"${args%%[![:space:]]*}"}
    argv0=${args%%[[:space:]]*}
  fi
  if [ "$(fm_agent_process_classify "$name" "$argv0" '')" = shell ]; then
    fm_session_lock_start_matches "$pid" "$start" && printf 'shell'
    return
  fi
  case "$harness" in
    pi|pi-signed)
      fm_agent_process_matches_harness pi "$name" "$argv0" \
        && fm_session_lock_start_matches "$pid" "$start" || return 1
      if [ -r "$proc/environ" ]; then
        while IFS= read -r -d '' entry; do
          case "$entry" in FM_PI_HARNESS=*) profile=${entry#*=}; break ;; esac
        done < "$proc/environ"
      elif [ "$(uname -s)" = Darwin ]; then
        profile=$(python3 "$(dirname -- "${BASH_SOURCE[0]}")/fm-process-path.py" \
          "$pid" FM_PI_HARNESS 2>/dev/null && printf '.') || return 1
        profile=${profile%.}
      fi
      [ "$profile" = "$harness" ] || return 1
      fm_session_lock_start_matches "$pid" "$start" && printf 'agent'
      return
      ;;
  esac
  fm_agent_process_matches_harness "$harness" "$name" "$argv0" \
    && fm_session_lock_start_matches "$pid" "$start" && printf 'agent'
}

# fm_agent_process_classify_name: the single owner of the process-name
# vocabulary shared by every liveness signal - `agent` for a verified harness,
# `shell` for an idle login/interactive shell, `other` for anything else.
# Keeping one classifier means independent name sources (a kernel process
# name, an argv[0], a rendered pane title) can never drift into disagreeing
# about what a given name means.
fm_agent_process_classify_name() {  # <path> [argv0] -> agent|shell|other
  local path=$1 argv0=${2:-} base
  base=${path##*/}
  base=${base#-}
  case "$base" in
    # muse is anchored rather than globbed like its neighbours: its installed
    # binary is muse-bin-<version> (the launcher execs it, so the version is the
    # live process name and changes on every auto-update), and unlike `claude` or
    # `codex` the substring `muse` is a common English fragment - a *muse* glob
    # would classify musescore or amuse as a live agent pane. The install path
    # cannot carry it either: ~/.local/bin/muse-bin-<version> has no `muse` path
    # COMPONENT, so the fm_harness_path_name fallback below never fires for it.
    muse|muse-bin-*) printf 'agent' ;;
    # omp (Oh My Pi) is anchored for the same reason as muse: its live process
    # name is the bare word `omp` (verified, omp 18.1.11) and a glob would claim
    # unrelated commands such as ompd or comp. The crewmate/scout-only agy
    # adapter likewise uses its exact process name, never a substring match.
    *claude*|*codex*|*opencode*|*grok*|*kimi*|*rovo*|pi|pi-signed|pi-launcher|Pi|omp|agy) printf 'agent' ;;
    zsh|bash|sh|dash|ash|ksh|mksh|tcsh|csh|fish) printf 'shell' ;;
    *)
      if fm_harness_path_name "$path" >/dev/null || fm_harness_path_name "$argv0" >/dev/null; then
        printf 'agent'
      # cursor-agent runs as a bundled node script, so tmux reports the pane
      # command as a bare `node` that no name pattern above can own, and its
      # other installed name is the far-too-generic `agent` (verified live on
      # cursor-agent 2026.08.11-e8db854: #{pane_current_command} is `node` while
      # `ps -o comm=` carries the cursor-agent install path). Identity therefore
      # comes from the narrowed structural rule in bin/fm-cursor-lib.sh, which
      # demands Cursor's own name or install tree in the path or argv[0]. An
      # unrelated `node` or `agent` matches nothing here and stays `other`,
      # which the callers fold into `ambiguous` rather than `dead`, so a
      # stranger's node pane is never reported as an agent-free pane.
      elif fm_cursor_process_matches "${path:-$argv0}" '' "$argv0"; then
        printf 'agent'
      else
        printf 'other'
      fi
      ;;
  esac
}

# fm_agent_process_classify: one process, from every identity surface a
# backend can hand over, as agent|shell|other. Any single surface naming a
# verified harness carries `agent`, because a false negative is the one outcome
# that launches a duplicate agent onto a live worktree; `shell` needs every
# readable surface to agree the process is a shell; anything else is `other`.
#
#   <name>   the kernel process name (ps comm, or Herdr's process-info .name):
#            on Linux the exec name, on macOS argv[0] truncated to 16 bytes.
#   <argv0>  argv[0] as the process reports it - a bare name or an install
#            path, whichever the launcher used (empty when unknown).
#   <args>   the flattened command line, read only for the node-bundle
#            harnesses whose identity sits in argv[1] (bin/fm-gemini-lib.sh).
#   [pid]    when given, lets the Gemini rule read argv boundaries from the
#            live process instead of the flattened line.
fm_agent_process_classify() {  # <name> <argv0> <args> [pid] -> agent|shell|other
  local name=${1:-} argv0=${2:-} args=${3:-} pid=${4:-} by_name by_argv0
  by_name=$(fm_agent_process_classify_name "$name" "$argv0")
  [ "$by_name" != agent ] || { printf 'agent'; return 0; }
  if [ -n "$argv0" ]; then
    # argv[0] is classified as a path in its own right, so a bare `pi` or a
    # `-zsh` login name reads by basename and an install path by component.
    by_argv0=$(fm_agent_process_classify_name "$argv0" "$argv0")
    [ "$by_argv0" != agent ] || { printf 'agent'; return 0; }
  else
    by_argv0=$by_name
  fi
  if [ -n "$pid" ] && fm_gemini_pid_is_gemini "$pid"; then
    printf 'agent'
    return 0
  fi
  if [ -n "$args" ] && fm_gemini_args_are_gemini "$args"; then
    printf 'agent'
    return 0
  fi
  if [ "$by_name" = shell ] && [ "$by_argv0" = shell ]; then
    printf 'shell'
  else
    printf 'other'
  fi
}
