#!/usr/bin/env bash
# fm-backend.sh - runtime-backend selection, meta helpers, selector resolution,
# and dispatch for firstmate's session-provider abstraction.
#
# Design: data/fm-backend-design-d7/report.md ("Backend Interface") and
# data/fm-backend-design-d7/herdr-addendum.md ("Events as the core
# abstraction"). P1 extracted the tmux command sequences that fm-send.sh,
# fm-peek.sh, fm-watch.sh, fm-spawn.sh, and fm-teardown.sh already ran inline
# into bin/backends/tmux.sh. P2 adds bin/backends/herdr.sh, an
# EXPERIMENTAL spawn-capable backend behind `--backend herdr`/`FM_BACKEND=herdr`/
# `config/backend`, and behind runtime auto-detection when firstmate itself is
# running inside herdr with no explicit backend setting; see herdr-addendum.md and
# data/fm-backend-design-d7/herdr-verification-p2.md for its empirical basis.
# P3 adds bin/backends/zellij.sh, also EXPERIMENTAL and spawn-capable, behind
# `--backend zellij`/`FM_BACKEND=zellij`/`config/backend` - NOT behind runtime
# auto-detection (report.md's Open Question #2: start with a dedicated
# background session for predictability, unlike tmux's/herdr's ambient-session
# reuse); see report.md's "Zellij Backend" section and docs/zellij-backend.md
# for its empirical basis. P4 makes Orca spawn-capable: Orca owns both the
# task worktree and the terminal endpoint. P5 adds bin/backends/cmux.sh, also
# EXPERIMENTAL and spawn-capable, behind `--backend cmux`/`FM_BACKEND=cmux`/
# `config/backend`, and behind runtime auto-detection when firstmate itself is
# running inside a cmux-spawned terminal (primary CMUX_WORKSPACE_ID marker, or
# the documented macOS fallback signals when cmux's claude wrapper strips that
# marker) with no explicit backend setting - unlike Orca, which stays
# never-auto-detected because it also owns the task worktree; see
# docs/cmux-backend.md for its empirical basis.
# Codex App is intentionally not in the known set yet.
# docs/codex-app-backend.md owns that blocked backend contract.
#
# Compatibility contract: a task's meta may omit `backend=`; every reader here
# treats that as `tmux` (fm_backend_of_meta), and fm-spawn.sh does not write
# `backend=tmux` for a default-backend task, so existing and newly spawned
# default-path metas stay byte-identical. Only a task spawned on a non-tmux
# spawn-capable backend, currently experimental herdr, zellij, orca, or cmux,
# carries an explicit `backend=` line.
#
# Event-source framing (herdr-addendum "Events as the core abstraction"): a
# backend's supervision surface is conceptually an EVENT SOURCE - it produces
# task events (status-changed, went-stale, exited) that map onto firstmate's
# existing signal/stale/check/heartbeat wake vocabulary. The tmux adapter has
# no native event push, so fm-watch.sh's poll loop over the pull primitives
# below (capture, list-live, busy-state via regex) IS the default event-source
# implementation that synthesizes those events; P1 only names that seam, it
# does not change the loop's behavior. The pull primitives also stay available
# on their own for on-demand reads (fm-peek.sh, fm-crew-state.sh).

FM_BACKEND_SCRIPT=${BASH_SOURCE[0]:-$0}
FM_BACKEND_LIB_DIR="$(cd "$(dirname "$FM_BACKEND_SCRIPT")" && pwd)"
unset FM_BACKEND_SCRIPT
FM_BACKEND_DEFAULT_ROOT="$(cd "$FM_BACKEND_LIB_DIR/.." && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-${FM_ROOT:-$FM_BACKEND_DEFAULT_ROOT}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_BACKEND_CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# Verified backend adapters. Extend only after a backend gets its own
# bin/backends/<name>.sh and empirical verification, mirroring AGENTS.md
# section 4's harness-verification discipline. herdr is EXPERIMENTAL (P2;
# data/fm-backend-design-d7/herdr-addendum.md) - verified against the real
# v0.7.1/protocol-14 binary (data/fm-backend-design-d7/herdr-verification-p2.md)
# but newer than tmux's long-proven default path. zellij is EXPERIMENTAL (P3;
# data/fm-backend-design-d7/report.md "Zellij Backend") - verified against the
# real 0.44.0 binary (docs/zellij-backend.md). orca is EXPERIMENTAL and
# spawn-capable; unlike tmux/herdr/zellij it is also the worktree provider.
# cmux is EXPERIMENTAL and spawn-capable, session-provider-only like
# herdr/zellij - verified against the real 0.64.17 binary (docs/cmux-backend.md).
# codex-app remains deliberately absent; see docs/codex-app-backend.md.
FM_BACKEND_KNOWN="tmux herdr zellij orca cmux"
FM_BACKEND_SPAWN="tmux herdr zellij orca cmux"
FM_COMPOSER_CLAUDE_READ_MS=7000

# fm_backend_list_contains: whitespace-delimited membership without relying on
# shell word splitting. fm-backend.sh is normally sourced by bash scripts, but
# zsh diagnostics can source it too, so backend-name matching must stay portable.
fm_backend_list_contains() {  # <list> <name>
  local list=$1 name=$2
  case "$name" in
    *[[:space:]]*) return 1 ;;
  esac
  case " $list " in
    *" $name "*) return 0 ;;
  esac
  return 1
}

fm_backend_is_known() {  # <name>
  fm_backend_list_contains "$FM_BACKEND_KNOWN" "$1"
}

# fm_backend_detect: detect the runtime firstmate itself is CURRENTLY executing
# inside, from verified environment markers (mirrors bin/fm-harness.sh's
# env-marker detection layer for harnesses). Prints the detected backend name
# and returns 0, or returns 1 when nothing is detected. Nesting resolves
# INNERMOST-first: tmux sets $TMUX in every process running inside it, even a
# tmux started inside a herdr pane, so $TMUX is checked first and wins over
# HERDR_ENV=1 in that nested case. herdr injects HERDR_ENV=1 (plus
# HERDR_SOCKET_PATH/HERDR_PANE_ID) into every process it manages a pane for;
# HERDR_ENV=1 alone (no $TMUX) selects herdr. cmux injects CMUX_WORKSPACE_ID
# (plus CMUX_SURFACE_ID/CMUX_SOCKET_PATH and the legacy CMUX_TAB_ID/
# CMUX_PANEL_ID aliases) into every terminal surface it spawns - verified from
# the shipped source (`TerminalSurface+StartupEnvironment.swift`'s
# `applyManagedCmuxContextEnvironment`, which marks all five keys
# `protectedKeys`, i.e. non-overridable) and corroborated by cmux's own CLI
# (`cmux_open.swift`) reading `CMUX_WORKSPACE_ID`/`CMUX_SURFACE_ID` as its own
# ambient-target fallback, exactly how `$TMUX` and `HERDR_ENV` work for their
# backends. CMUX_WORKSPACE_ID, not CMUX_SOCKET_PATH, is the chosen marker:
# CMUX_SOCKET_PATH is independently documented as a user-settable override for
# pointing the CLI at a non-default socket, so its mere presence would not
# reliably mean "running inside a cmux-spawned terminal" the way
# CMUX_WORKSPACE_ID does. cmux is checked LAST because it is a terminal
# application (the outermost layer, like iTerm2/Terminal.app), not a session
# multiplexer - both tmux and herdr can run nested inside a cmux-provided
# shell, but cmux cannot run nested inside either of them, so a tmux or herdr
# marker set alongside CMUX_WORKSPACE_ID always means that multiplexer is the
# innermost, currently-executing layer and must win.
#
# cmux FALLBACK signals (docs/cmux-backend.md "Runtime auto-detection" owns
# the empirical record): cmux's bundled `claude` PATH shim routes through
# cmux-claude-wrapper, whose passthrough path unsets every CMUX_* variable
# before exec'ing the real binary - so a claude-harness firstmate launched in
# a cmux tab can have NO CMUX_WORKSPACE_ID at all. When that primary marker is
# absent (and only then), two macOS-only fallback signals are consulted:
#   1. __CFBundleIdentifier == com.cmuxterm.app - LaunchServices' app-identity
#      env var, inherited by every process a cmux tab spawns and NOT stripped
#      by the wrapper (it only unsets CMUX_*, TERMINFO, and CLAUDECODE).
#      Authoritative in the common wrapper-strip case, but also inherited into
#      every pane of a tmux server started from a cmux tab - the $TMUX check
#      winning FIRST is what keeps that false positive absorbed.
#   2. Process ancestry reaching the running cmux app (resolved by bundle id
#      via lsappinfo, plus a bundle-shaped `ps` comm match so the install
#      location is never hardcoded). Authoritative when the environment was
#      scrubbed entirely (no bundle id to inherit); NOT usable from inside
#      tmux, where the tmux server reparents to launchd and the chain never
#      reaches cmux - which is fine, because $TMUX already won there.
# Callers needing the winning signal read FM_BACKEND_DETECT_SIGNAL (set to
# TMUX, HERDR_ENV, CMUX_WORKSPACE_ID, bundle-id, or ancestry) and
# FM_BACKEND_DETECTED after a direct (non-command-substitution) call.
FM_BACKEND_CMUX_BUNDLE_ID="com.cmuxterm.app"

fm_backend_detect() {
  FM_BACKEND_DETECTED=""
  FM_BACKEND_DETECT_SIGNAL=""
  if [ -n "${TMUX:-}" ]; then
    FM_BACKEND_DETECTED=tmux
    FM_BACKEND_DETECT_SIGNAL=TMUX
    printf 'tmux'
    return 0
  fi
  if [ "${HERDR_ENV:-}" = "1" ]; then
    FM_BACKEND_DETECTED=herdr
    FM_BACKEND_DETECT_SIGNAL=HERDR_ENV
    printf 'herdr'
    return 0
  fi
  if [ -n "${CMUX_WORKSPACE_ID:-}" ]; then
    FM_BACKEND_DETECTED=cmux
    FM_BACKEND_DETECT_SIGNAL=CMUX_WORKSPACE_ID
    printf 'cmux'
    return 0
  fi
  if fm_backend_detect_cmux_fallback; then
    FM_BACKEND_DETECTED=cmux
    printf 'cmux'
    return 0
  fi
  return 1
}

# fm_backend_detect_cmux_fallback: the two macOS-only cmux fallback signals
# (see fm_backend_detect's header comment). Sets FM_BACKEND_DETECT_SIGNAL to
# bundle-id or ancestry on success. Cheap-first: the bundle-id check is a pure
# env read; the ancestry walk (subprocess-per-hop) runs only when it misses.
fm_backend_detect_cmux_fallback() {
  [ "$(uname 2>/dev/null)" = Darwin ] || return 1
  if [ "${__CFBundleIdentifier:-}" = "$FM_BACKEND_CMUX_BUNDLE_ID" ]; then
    FM_BACKEND_DETECT_SIGNAL=bundle-id
    return 0
  fi
  if fm_backend_detect_cmux_app_is_ancestor; then
    FM_BACKEND_DETECT_SIGNAL=ancestry
    return 0
  fi
  return 1
}

# fm_backend_detect_cmux_app_pid: the running cmux app's pid, resolved by
# bundle id via lsappinfo (`"pid"=<n>`), or failure when lsappinfo is missing,
# errors, or the app is not running (lsappinfo prints nothing, exit 0).
fm_backend_detect_cmux_app_pid() {
  command -v lsappinfo >/dev/null 2>&1 || return 1
  local out pid
  out=$(lsappinfo info -only pid -app "$FM_BACKEND_CMUX_BUNDLE_ID" 2>/dev/null) || return 1
  pid=${out##*=}
  pid=$(printf '%s' "$pid" | tr -d '[:space:]"')
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$pid"
}

# fm_backend_detect_cmux_app_is_ancestor: walk this process's parent chain and
# report whether it reaches the cmux app - matching either the lsappinfo-
# resolved pid (bundle id, no path assumption) or a bundle-shaped comm path
# (`*/cmux.app/Contents/MacOS/cmux`, any install location) when lsappinfo
# could not resolve one. Stops at launchd (ppid 1), where a tmux server that
# was started from a cmux tab has already reparented - ancestry can never
# false-positive from inside tmux.
fm_backend_detect_cmux_app_is_ancestor() {
  local cmux_pid pid ppid comm hops=0
  cmux_pid=$(fm_backend_detect_cmux_app_pid) || cmux_pid=""
  pid=$$
  while [ "$hops" -lt 32 ]; do
    if [ -n "$cmux_pid" ] && [ "$pid" = "$cmux_pid" ]; then
      return 0
    fi
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || comm=""
    comm="${comm#"${comm%%[![:space:]]*}"}"
    comm="${comm%"${comm##*[![:space:]]}"}"
    [ -n "$comm" ] || return 1
    case "$comm" in
      */cmux.app/Contents/MacOS/cmux) return 0 ;;
    esac
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$ppid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$ppid" -gt 1 ] || return 1
    pid=$ppid
    hops=$((hops + 1))
  done
  return 1
}

# fm_backend_name: resolve the ACTIVE backend for a NEW spawn, absent an
# explicit per-task override. Precedence: FM_BACKEND env, then config/backend
# (a single word on its first non-empty line, mirroring config/crew-harness),
# then runtime auto-detection (fm_backend_detect), then default tmux. A
# per-task `--backend` flag is parsed by the caller (fm-spawn.sh) and takes
# precedence over this resolution entirely; it is not read here. Auto-detect
# fires only when nothing was explicitly configured, so an explicit setting
# always wins. Selecting herdr or cmux via auto-detect prints one loud stderr
# notice (both are experimental); auto-detecting tmux stays silent - it is
# today's default-path behavior and callers must see zero change. The cmux
# notice names the winning signal, so a fallback-detected cmux (bundle id or
# ancestry, after the claude wrapper stripped CMUX_WORKSPACE_ID) is visibly
# distinct from the primary-marker case.
fm_backend_name() {
  local line v detected marker
  if [ -n "${FM_BACKEND:-}" ]; then
    printf '%s' "$FM_BACKEND"
    return 0
  fi
  if [ -f "$FM_BACKEND_CONFIG_DIR/backend" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      v=$(printf '%s' "$line" | tr -d '[:space:]')
      if [ -n "$v" ]; then
        printf '%s' "$v"
        return 0
      fi
    done < "$FM_BACKEND_CONFIG_DIR/backend"
  fi
  # Called directly (not in a command substitution) so the detect signal
  # globals survive into the notice below.
  if fm_backend_detect >/dev/null; then
    detected=$FM_BACKEND_DETECTED
    if [ "$detected" = herdr ]; then
      echo "NOTICE: auto-detected herdr runtime (HERDR_ENV=1) - spawning into the EXPERIMENTAL herdr backend. Set config/backend or pass --backend tmux to opt out." >&2
    fi
    if [ "$detected" = cmux ]; then
      case "$FM_BACKEND_DETECT_SIGNAL" in
        bundle-id) marker="FALLBACK signal __CFBundleIdentifier=$FM_BACKEND_CMUX_BUNDLE_ID; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper" ;;
        ancestry) marker="FALLBACK signal process-ancestry reaching the running cmux app; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper" ;;
        *) marker="CMUX_WORKSPACE_ID" ;;
      esac
      echo "NOTICE: auto-detected cmux runtime ($marker) - spawning into the EXPERIMENTAL cmux backend. Set config/backend or pass --backend tmux to opt out." >&2
    fi
    printf '%s' "$detected"
    return 0
  fi
  printf 'tmux'
}

# fm_backend_validate: refuse an unknown backend LOUDLY. Silent on success.
fm_backend_validate() {  # <name>
  local name=$1
  if ! fm_backend_is_known "$name"; then
    echo "error: unknown backend '$name' (known: $FM_BACKEND_KNOWN)" >&2
    return 1
  fi
  return 0
}

fm_backend_validate_spawn() {  # <name>
  local name=$1
  fm_backend_validate "$name" || return 1
  fm_backend_list_contains "$FM_BACKEND_SPAWN" "$name" && return 0
  echo "error: backend '$name' does not support task spawning yet (spawn-supported: $FM_BACKEND_SPAWN)" >&2
  return 1
}

# fm_backend_required_tools: the backend-SPECIFIC CLI tools a firstmate home on
# <backend> genuinely requires, beyond firstmate's universal toolchain (owned by
# docs/configuration.md "Toolchain" and bootstrap's COMMON list). This is the
# single owner of the per-backend dependency delta, so bootstrap follows the
# RESOLVED backend instead of demanding an inactive backend's tools. Each set is:
#   - the session-provider CLI itself (tmux/herdr/zellij/orca/cmux);
#   - jq, for the JSON-emitting experimental adapters (herdr, zellij, cmux) whose
#     spawn/liveness paths parse the backend's JSON output (see each adapter's
#     tool check, e.g. fm_backend_herdr_tool_check);
#   - the treehouse worktree provider for every session-provider-only backend
#     (tmux, herdr, zellij, cmux); orca owns its own task worktree and terminal,
#     so it drops both treehouse and any other backend's session CLI.
# Prints a single space-separated line and returns 0 for a known backend; returns
# 1 and prints nothing for an unknown backend.
fm_backend_required_tools() {  # <backend>
  case "$1" in
    tmux)   printf '%s' 'tmux treehouse' ;;
    herdr)  printf '%s' 'herdr jq treehouse' ;;
    zellij) printf '%s' 'zellij jq treehouse' ;;
    cmux)   printf '%s' 'cmux jq treehouse' ;;
    orca)   printf '%s' 'orca' ;;
    *) return 1 ;;
  esac
}

FM_BACKEND_TMUX_MIN_VERSION=3.2

fm_backend_required_tool_available() {  # <backend> <tool>; status 2 means the tmux server probe failed
  local backend=$1 tool=$2 required version min_major min_minor
  required=$(fm_backend_required_tools "$backend") || return 1
  fm_backend_list_contains "$required" "$tool" || return 1
  case "$backend:$tool" in
    tmux:tmux)
      version=$(tmux -V 2>/dev/null) || return 1
      [[ "$version" =~ ^tmux[[:space:]]+([0-9]+)\.([0-9]+) ]] || return 1
      min_major=${FM_BACKEND_TMUX_MIN_VERSION%%.*}
      min_minor=${FM_BACKEND_TMUX_MIN_VERSION#*.}
      if [ "${BASH_REMATCH[1]}" -lt "$min_major" ] ||
        { [ "${BASH_REMATCH[1]}" -eq "$min_major" ] && [ "${BASH_REMATCH[2]}" -lt "$min_minor" ]; }; then
        return 1
      fi
      fm_backend_source tmux || return 2
      fm_tmux_window_filter_available || return 2
      ;;
    cmux:cmux)
      fm_backend_source cmux >/dev/null 2>&1 || return 1
      fm_backend_cmux_bin >/dev/null 2>&1
      ;;
    *) command -v "$tool" >/dev/null 2>&1 ;;
  esac
}

# fm_meta_get: the LAST value of `key=` in <meta-file>, or empty (never
# errors) if the file or key is absent. Mirrors the ad hoc `grep '^key=' |
# tail -1 | cut -d= -f2-` snippet every fm-*.sh script used to repeat inline.
fm_meta_get() {  # <meta-file> <key>
  local meta=$1 key=$2 line value=''
  [ -f "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*) value=${line#*=} ;;
    esac
  done < "$meta" 2>/dev/null || true
  printf '%s' "$value"
}

fm_backend_metadata_parent_is_observable() {  # <metadata-path>
  local metadata=$1 state_dir state_parent
  [[ "$metadata" = /* ]] || metadata="$PWD/$metadata"
  state_dir=${metadata%/*}
  state_dir=${state_dir:-/}
  if [ -d "$state_dir" ]; then
    [ -x "$state_dir" ]
  else
    state_parent=${state_dir%/*}
    state_parent=${state_parent:-/}
    [ -d "$state_parent" ] && [ -x "$state_parent" ] \
      && [ ! -e "$state_dir" ] && [ ! -L "$state_dir" ]
  fi
}

fm_backend_metadata_is_refused() {  # <metadata-path>
  [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }
}

fm_backend_metadata_generation_is_current() {  # <captured-meta> <live-meta>
  local captured_meta=$1 current_meta=$2 captured_gen current_gen captured_contents current_contents
  [ ! -f "$captured_meta.refused" ] || return 3
  if fm_backend_metadata_is_refused "$captured_meta" || fm_backend_metadata_is_refused "$current_meta"; then
    return 3
  fi
  fm_backend_metadata_parent_is_observable "$current_meta" || return 2
  if [ ! -e "$captured_meta" ]; then
    [ ! -e "$current_meta" ]
    return
  fi
  [ -e "$current_meta" ] || return 1
  [ -f "$captured_meta" ] && [ -f "$current_meta" ] || return 2
  captured_gen=$(fm_meta_get "$captured_meta" spawn_gen)
  if [ -n "$captured_gen" ]; then
    current_gen=$(sed -n '/^spawn_gen=/p' "$current_meta") || return 2
    [ "${current_gen##*$'\n'}" = "spawn_gen=$captured_gen" ]
  else
    captured_contents=$(sed '/^pr=/d; /^pr_head=/d' "$captured_meta") || return 2
    current_contents=$(sed '/^pr=/d; /^pr_head=/d' "$current_meta") || return 2
    [ "$current_contents" = "$captured_contents" ]
  fi
}

# fm_task_tmp_private_root: the single ownership check for a task's recorded
# private temp root (meta tasktmp=). Prints its device:inode and physical path
# on separate lines for an owned, non-legacy directory.
# Returns 1 when ineligible, 2 on root lookup failure, 3 on identity-read
# failure, or 4 when only the legacy lookup failed.
# Doubled slashes, `.` segments and a trailing slash are dropped before the final
# component is checked for a symlink, and the legacy shared root /tmp/fm-<id>
# is recognised by device and inode however it is spelled, including through
# `..` segments or a symlinked parent. A relative value is refused because it
# depends on the reader's working directory, as is a final `..` component.
fm_task_tmp_private_root() {  # <recorded-tasktmp> <task-id> [previous-identity]
  local status=0
  perl -MCwd=getcwd -MErrno=ENOENT,ENOTDIR,ELOOP -MFcntl=S_ISDIR -e '
    my $legacy_lookup_failed;
    sub read_entry {
      my ($path, $follow_link, $loop_is_missing, $legacy_lookup) = @_;
      my @entry = $follow_link ? stat($path) : lstat($path);
      return @entry if @entry || $! == ENOENT || $! == ENOTDIR || ($loop_is_missing && $! == ELOOP);
      if ($legacy_lookup) {
        $legacy_lookup_failed = 1;
        return ();
      }
      exit 2;
    }
    sub same_root {
      my ($root, @entry) = @_;
      return @entry && $entry[0] == $root->[0] && $entry[1] == $root->[1];
    }

    my ($recorded, $legacy, $previous_identity) = @ARGV;
    exit 1 unless $recorded =~ m{^/} && $recorded !~ /\n/;
    my @parts = grep { length && $_ ne "." } split m{/}, $recorded;
    exit 1 unless @parts && $parts[-1] ne "..";
    my $normalized = "/" . join "/", @parts;
    my @entry = read_entry($normalized, 0, $previous_identity eq "");
    exit 1 unless @entry && S_ISDIR($entry[2]) && $entry[4] == $>;
    exit 1 if same_root(\@entry, read_entry($legacy, 1, 1, 1));

    chdir $normalized or exit(($! == ENOENT || $! == ENOTDIR || $! == ELOOP) ? 3 : 2);
    my @root = stat ".";
    exit 3 unless same_root(\@entry, @root);
    exit 1 unless $root[4] == $>;
    my $physical = getcwd();
    exit 3 unless same_root(\@root, read_entry($normalized, 0, 1))
               && same_root(\@root, read_entry($recorded, 1, 1));
    exit 2 unless defined $physical && length $physical;
    exit 3 unless same_root(\@root, read_entry($physical, 0, 1));
    exit 1 if $physical eq "/" || $physical =~ /\n/;
    exit 1 if same_root(\@root, read_entry($legacy, 1, 1, 1));
    exit 4 if $legacy_lookup_failed;
    print "$root[0]:$root[1]\n$physical\n";
  ' -- "$1" "/tmp/fm-$2" "${3:-}" || status=$?
  case "$status" in
    0|1|2|3|4) return "$status" ;;
    *) return 2 ;;
  esac
}

fm_task_tmp_spelling_eligible() {
  case "$1" in
    "/tmp/fm-$2"|*/|*//*|*/./*|*/.|*/../*|*/..|*$'\n'*) return 1 ;;
    /*) return 0 ;;
    *) return 1 ;;
  esac
}

fm_task_tmp_has_canonical_spelling() {
  local recorded=$1 physical=$2 id=$3
  [ "$recorded" = "$physical" ] ||
    { [[ "$recorded" =~ ^"/tmp/fm-$id+"[A-Za-z0-9]{6}$ ]] &&
      [ "${recorded##*/}" = "${physical##*/}" ] &&
      test /tmp -ef "${physical%/*}"; }
}

# fm_backend_of_meta: the backend recorded in <meta-file>, defaulting to
# `tmux` when the field is absent - the P1 compatibility contract.
fm_backend_of_meta() {  # <meta-file>
  local v
  v=$(fm_meta_get "$1" backend)
  printf '%s' "${v:-tmux}"
}

fm_backend_target_of_meta() {  # <meta-file>
  local meta=$1 backend terminal window
  backend=$(fm_backend_of_meta "$meta")
  if [ "$backend" = orca ]; then
    terminal=$(fm_meta_get "$meta" terminal)
    [ -n "$terminal" ] && { printf '%s' "$terminal"; return 0; }
  fi
  window=$(fm_meta_get "$meta" window)
  [ -n "$window" ] && printf '%s' "$window"
}

fm_backend_recorded_local_endpoints() {  # <state-dir>
  local state=$1 meta target task
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
    target=$(fm_backend_target_of_meta "$meta") || continue
    task=${meta##*/}
    printf '%s\t%s\t%s\n' "$target" "${task%.meta}" "$(fm_backend_of_meta "$meta")"
  done
}

fm_backend_endpoint_incarnation() {
  local meta=$1 generation backend target
  [ -f "$meta" ] || return 1
  generation=$(fm_meta_get "$meta" spawn_gen)
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta") || return 1
  printf '%s:%s\t%s' "$backend" "$target" "$generation"
}

fm_backend_endpoint_park_identity() {  # <meta-file>
  local incarnation
  incarnation=$(fm_backend_endpoint_incarnation "$1") || return 1
  case "$incarnation" in
    *$'\t'legacy-*) incarnation="${incarnation%$'\t'legacy-*}"$'\t' ;;
  esac
  printf '%s' "$incarnation"
}

# The header of bin/fm-park-retained.sh owns the park mark contract.
# Readers that selected an endpoint earlier can require that same identity.
fm_backend_endpoint_parked_retained() {  # <meta-file> [<state-dir> [<selected-endpoint>]]
  local meta=$1 state=${2:-} mark incarnation recorded
  case "$meta" in *.meta) ;; *) return 1 ;; esac
  mark=$meta
  [ -z "$state" ] || mark="${state%/}/${meta##*/}"
  mark="${mark%.meta}.parked-retained"
  [ -f "$mark" ] && [ ! -L "$mark" ] || return 1
  incarnation=$(fm_backend_endpoint_park_identity "$meta") || return 1
  if [ "$#" -ge 3 ] && [ "$incarnation" != "$3" ]; then
    return 1
  fi
  recorded=$(cat "$mark" 2>/dev/null) || return 1
  [ "$recorded" = "$incarnation" ]
}

# fm_backend_validate_task_endpoint: validate a task cleanup record entirely
# from its durable metadata before any runtime command or cleanup mutation.
# The validation binds the exact task id, selected backend, target, project,
# and worktree. New non-tmux records carry endpoint_task_id because their
# opaque runtime ids do not encode the task label. Legacy tmux records remain
# valid only when their window name itself is exactly fm-<task-id>.
# On success, sets FM_BACKEND_VALIDATED_BACKEND and
# FM_BACKEND_VALIDATED_TARGET. On failure, prints one refusal and returns 1.
fm_backend_meta_exact_value() {  # <meta-file> <key>
  local meta=$1 key=$2 count value
  count=$(grep -c "^$key=" "$meta" 2>/dev/null || true)
  [ "$count" -eq 1 ] || return 1
  value=$(grep "^$key=" "$meta" | cut -d= -f2-)
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

fm_backend_endpoint_atom_valid() {  # <value>
  case "$1" in
    ''|*[!A-Za-z0-9._@%+-]*) return 1 ;;
  esac
}

fm_backend_validate_task_endpoint() {  # <meta-file> <task-id>
  local meta=$1 id=$2 backend_count backend window worktree project binding_count binding
  local session pane recorded_session workspace tab terminal worktree_id surface
  FM_BACKEND_VALIDATED_BACKEND=
  FM_BACKEND_VALIDATED_TARGET=
  [ -f "$meta" ] && [ ! -L "$meta" ] || {
    echo "REFUSED: task $id has no regular endpoint metadata at $meta; preserving task state." >&2
    return 1
  }
  case "$id" in ''|*[!A-Za-z0-9._-]*)
    echo "REFUSED: task endpoint identity has an invalid task id; preserving task state." >&2
    return 1
  esac
  window=$(fm_backend_meta_exact_value "$meta" window) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous window endpoint; preserving task state." >&2
    return 1
  }
  worktree=$(fm_backend_meta_exact_value "$meta" worktree) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous worktree identity; preserving task state." >&2
    return 1
  }
  project=$(fm_backend_meta_exact_value "$meta" project) || {
    echo "REFUSED: task $id has a missing, empty, or ambiguous project identity; preserving task state." >&2
    return 1
  }
  case "$worktree$project$window" in *$'\n'*|*$'\r'*|*$'\t'*)
    echo "REFUSED: task $id has malformed endpoint metadata; preserving task state." >&2
    return 1
  esac
  backend_count=$(grep -c '^backend=' "$meta" 2>/dev/null || true)
  case "$backend_count" in
    0) backend=tmux ;;
    1) backend=$(fm_backend_meta_exact_value "$meta" backend) || backend= ;;
    *) backend= ;;
  esac
  if [ -z "$backend" ] || ! fm_backend_is_known "$backend"; then
    echo "REFUSED: task $id has a missing, ambiguous, or unknown backend identity; preserving task state." >&2
    return 1
  fi
  binding_count=$(grep -c '^endpoint_task_id=' "$meta" 2>/dev/null || true)
  case "$binding_count" in
    0) binding= ;;
    1)
      binding=$(fm_backend_meta_exact_value "$meta" endpoint_task_id) || {
        echo "REFUSED: task $id has an empty endpoint task binding; preserving task state." >&2
        return 1
      }
      ;;
    *)
      echo "REFUSED: task $id has an ambiguous endpoint task binding; preserving task state." >&2
      return 1
      ;;
  esac
  if [ -n "$binding" ] && [ "$binding" != "$id" ]; then
    echo "REFUSED: endpoint metadata belongs to task $binding, not $id; preserving task state." >&2
    return 1
  fi

  case "$backend" in
    tmux)
      session=${window%%:*}
      pane=${window#*:}
      if [ "$pane" = "$window" ] || [ "$pane" != "fm-$id" ] \
        || [ -z "$session" ]; then
        echo "REFUSED: tmux endpoint '$window' is malformed or does not belong to task $id; preserving task state." >&2
        return 1
      fi
      ;;
    herdr)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Herdr endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" herdr_session) || recorded_session=
      workspace=$(fm_backend_meta_exact_value "$meta" herdr_workspace_id) || workspace=
      tab=$(fm_backend_meta_exact_value "$meta" herdr_tab_id) || tab=
      pane=$(fm_backend_meta_exact_value "$meta" herdr_pane_id) || pane=
      if [ -z "$recorded_session" ] || [ -z "$workspace" ] || [ -z "$tab" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session" \
        || ! fm_backend_endpoint_atom_valid "$workspace" \
        || ! fm_backend_endpoint_atom_valid "${tab//:/_}" \
        || ! fm_backend_endpoint_atom_valid "${pane//:/_}"; then
        echo "REFUSED: Herdr endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    zellij)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Zellij endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      recorded_session=$(fm_backend_meta_exact_value "$meta" zellij_session) || recorded_session=
      tab=$(fm_backend_meta_exact_value "$meta" zellij_tab_id) || tab=
      pane=$(fm_backend_meta_exact_value "$meta" zellij_pane_id) || pane=
      case "$tab:$pane" in *[!0-9:]*) tab= ;; esac
      if [ -z "$recorded_session" ] || [ -z "$tab" ] || [ -z "$pane" ] \
        || [ "$window" != "$recorded_session:$pane" ] \
        || ! fm_backend_endpoint_atom_valid "$recorded_session"; then
        echo "REFUSED: Zellij endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
    orca)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy Orca endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      terminal=$(fm_backend_meta_exact_value "$meta" terminal) || terminal=
      worktree_id=$(fm_backend_meta_exact_value "$meta" orca_worktree_id) || worktree_id=
      [ -n "$terminal" ] || {
        echo "REFUSED: missing terminal in $meta; cannot close Orca endpoint; preserving task state." >&2
        return 1
      }
      [ -n "$worktree_id" ] || {
        echo "REFUSED: missing orca_worktree_id in $meta; cannot remove Orca worktree; preserving task state." >&2
        return 1
      }
      if [ "$window" != "fm-$id" ] \
        || ! fm_backend_endpoint_atom_valid "$terminal" \
        || ! fm_backend_endpoint_atom_valid "$worktree_id"; then
        echo "REFUSED: Orca endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      window=$terminal
      ;;
    cmux)
      [ "$binding" = "$id" ] || {
        echo "REFUSED: legacy cmux endpoint metadata for task $id lacks an exact task binding; preserving task state." >&2
        return 1
      }
      workspace=$(fm_backend_meta_exact_value "$meta" cmux_workspace_id) || workspace=
      surface=$(fm_backend_meta_exact_value "$meta" cmux_surface_id) || surface=
      if [ -z "$workspace" ] || [ -z "$surface" ] || [ "$window" != "$workspace:$surface" ] \
        || ! fm_backend_endpoint_atom_valid "$workspace" \
        || ! fm_backend_endpoint_atom_valid "$surface"; then
        echo "REFUSED: cmux endpoint metadata for task $id is malformed or inconsistent; preserving task state." >&2
        return 1
      fi
      ;;
  esac
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  FM_BACKEND_VALIDATED_BACKEND=$backend
  # shellcheck disable=SC2034 # Output globals are consumed by sourcing callers.
  FM_BACKEND_VALIDATED_TARGET=$window
  return 0
}

fm_backend_meta_for_window() {  # <target> <state-dir>
  local target=$1 state=$2 meta window terminal
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    window=$(fm_meta_get "$meta" window)
    terminal=$(fm_meta_get "$meta" terminal)
    { [ -n "$window" ] && [ "$window" = "$target" ]; } || { [ -n "$terminal" ] && [ "$terminal" = "$target" ]; } || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}

# The live Herdr binding is distinct from durable metadata validation above.
# Callers holding a selected record can scope FM_BACKEND_HERDR_ENDPOINT_META
# to an operation, including the remote host's parent-route record.
# Other targets are unbound unless the caller supplies a spawn binding.
# A pre-binding worker record stays unreadable while its pane exists.
fm_backend_herdr_task_identity_state() {  # <target> [binding]
  local target=$1 detail=${2:-} meta=${FM_BACKEND_HERDR_ENDPOINT_META:-} kind expected field
  fm_backend_herdr_parse_target "$target" || { printf 'unreadable'; return 0; }
  if [ "$target" = "${FM_BACKEND_HERDR_SPAWN_TARGET:-}" ]; then
    fm_backend_herdr_pane_identity_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" \
      terminal_id "${FM_BACKEND_HERDR_SPAWN_TERMINAL:-}" "$detail"
    return 0
  fi
  [ -n "$meta" ] || { printf 'unbound'; return 0; }
  [ -f "$meta" ] && [ ! -L "$meta" ] \
    && [ "$(fm_backend_of_meta "$meta")" = herdr ] \
    && [ -z "$(fm_meta_get "$meta" remote_host)" ] \
    && [ "$(fm_backend_meta_exact_value "$meta" window)" = "$target" ] || {
    printf 'unreadable'
    return 0
  }
  kind=ship
  if grep -q '^kind=' "$meta"; then
    kind=$(fm_backend_meta_exact_value "$meta" kind) || { printf 'unreadable'; return 0; }
  fi
  if [ "$kind" = secondmate ]; then
    field=cwd
    expected=$(fm_backend_meta_exact_value "$meta" worktree) || expected=
    if [ -z "$expected" ] && ! grep -q '^worktree=' "$meta"; then
      expected=$(fm_backend_meta_exact_value "$meta" home) || expected=
    fi
  else
    field=terminal_id
    expected=$(fm_backend_meta_exact_value "$meta" herdr_terminal_id) || expected=
  fi
  fm_backend_herdr_pane_identity_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" "$field" "$expected" "$detail"
}

# The explicit updater needs only to know whether a legacy record still
# points to an existing pane. Presence does not establish worker ownership.
fm_backend_herdr_warn_prebinding_workers() {  # <state-dir> <home-label>
  local state=$1 label=$2 meta id target session pane presence
  for meta in "$state"/*.meta; do
    if [ ! -f "$meta" ] || [ -L "$meta" ] || [ "$(fm_backend_meta_exact_value "$meta" backend)" != herdr ] ||
      grep -Eq '^(remote_host=|herdr_terminal_id=)' "$meta"; then
      continue
    fi
    case "$(fm_backend_meta_exact_value "$meta" kind)" in ship|scout) ;; *) continue ;; esac
    id=${meta##*/}
    id=${id%.meta}
    if ! session=$(fm_backend_meta_exact_value "$meta" herdr_session) ||
      ! pane=$(fm_backend_meta_exact_value "$meta" herdr_pane_id) ||
      ! target=$(fm_backend_meta_exact_value "$meta" window) ||
      [ "$target" != "$session:$pane" ] ||
      ! fm_backend_endpoint_atom_valid "$session" ||
      ! fm_backend_endpoint_atom_valid "${pane//:/_}" ||
      ! fm_backend_source herdr; then
      continue
    fi
    presence=$(fm_backend_herdr_pane_presence_state "$session" "$pane") || continue
    [ "$presence" = present ] || continue
    printf 'warning: %s: pre-binding Herdr worker record %s points to existing pane %s. Pane ownership still needs verification. See the manual recovery procedure in docs/herdr-backend.md.\n' \
      "$label" "$id" "$target" >&2
  done
  return 0
}

fm_backend_herdr_matching_meta() {  # <target> <state-dir>
  local target=$1 state=$2 candidate matched=
  for candidate in "$state"/*.meta; do
    [ -f "$candidate" ] || continue
    [ "$(fm_meta_get "$candidate" window)" = "$target" ] || continue
    [ "$(FM_BACKEND_HERDR_ENDPOINT_META="$candidate" fm_backend_herdr_task_identity_state "$target")" = match ] || continue
    [ -z "$matched" ] || return 1
    matched=$candidate
  done
  [ -n "$matched" ] && printf '%s' "$matched"
}

fm_backend_herdr_require_task_identity() {  # <target> [<just-sampled-state>]
  local state=${2:-}
  [ -n "$state" ] || state=$(fm_backend_herdr_task_identity_state "$1")
  case "$state" in
    match|unbound) return 0 ;;
    mismatch) echo "error: Herdr endpoint identity mismatch at $1; refusing access to a foreign pane" >&2 ;;
    missing) echo "error: Herdr endpoint $1 is missing; refusing access" >&2 ;;
    *) echo "error: Herdr endpoint identity is unreadable at $1; refusing access and preserving the task record" >&2 ;;
  esac
  return 1
}

fm_backend_task_id_for_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  case "$raw" in
    *:*) return 1 ;;
  esac
  if [ -f "$state/$raw.meta" ]; then
    printf '%s' "$raw"
    return 0
  fi
  case "$raw" in
    fm-*)
      id=${raw#fm-}
      [ -f "$state/$id.meta" ] || return 1
      printf '%s' "$id"
      return 0
      ;;
  esac
  return 1
}

fm_backend_meta_for_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  id=$(fm_backend_task_id_for_selector "$raw" "$state") || return 1
  printf '%s/%s.meta' "$state" "$id"
}

fm_backend_expected_label_of_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 id
  id=$(fm_backend_task_id_for_selector "$raw" "$state" 2>/dev/null || true)
  [ -n "$id" ] && printf 'fm-%s' "$id"
  return 0
}

# fm_backend_source: source the named backend's adapter file, once per shell.
# Each adapter is an independently linted canonical root. The /dev/null source
# boundaries keep runtime dispatch from importing all five adapter ASTs into
# every dispatcher consumer while preserving the runtime source operations.
fm_backend_source() {  # <name>
  local name=$1
  fm_backend_validate "$name" || return 1
  case "$name" in
    tmux)
      if [ -z "${_FM_BACKEND_TMUX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$FM_BACKEND_LIB_DIR/backends/tmux.sh" || return 1
        _FM_BACKEND_TMUX_SOURCED=1
      fi
      ;;
    herdr)
      if [ -z "${_FM_BACKEND_HERDR_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$FM_BACKEND_LIB_DIR/backends/herdr.sh" || return 1
        _FM_BACKEND_HERDR_SOURCED=1
      fi
      ;;
    zellij)
      if [ -z "${_FM_BACKEND_ZELLIJ_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$FM_BACKEND_LIB_DIR/backends/zellij.sh" || return 1
        _FM_BACKEND_ZELLIJ_SOURCED=1
      fi
      ;;
    orca)
      if [ -z "${_FM_BACKEND_ORCA_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$FM_BACKEND_LIB_DIR/backends/orca.sh" || return 1
        _FM_BACKEND_ORCA_SOURCED=1
      fi
      ;;
    cmux)
      if [ -z "${_FM_BACKEND_CMUX_SOURCED:-}" ]; then
        # shellcheck source=/dev/null
        . "$FM_BACKEND_LIB_DIR/backends/cmux.sh" || return 1
        _FM_BACKEND_CMUX_SOURCED=1
      fi
      ;;
  esac
}

# fm_backend_resolve_selector: resolve a raw fm-peek.sh selector and retain
# any selected task record for the backend's live checks. Four forms, in order:
#   target with ":"   used as-is (the escape hatch for a window/pane outside
#                      this firstmate home), with an exact metadata lookup.
#   exact task id      routed through <state-dir>/<id>.meta's backend target
#                      (`window=` normally, `terminal=` for Orca).
#   "fm-<id>"          legacy task window label fallback routed through
#                      <state-dir>/<id>.meta when no exact
#                      <state-dir>/fm-<id>.meta exists.
#   anything else      first matched against recorded `window=`/`terminal=`
#                      metadata, then treated as an ad hoc bare window name and
#                      resolved by searching the legacy tmux live inventory.
fm_backend_resolve_selector() {  # <raw-target> <state-dir>
  local raw=$1 state=$2 meta='' target named=''
  case "$raw" in
    *:*)
      target=$raw
      meta=$(fm_backend_meta_for_window "$target" "$state" 2>/dev/null || true)
      ;;
    *)
      meta=$(fm_backend_meta_for_selector "$raw" "$state" 2>/dev/null || true)
      if [ -n "$meta" ]; then
        named=${meta##*/}
        named="fm-${named%.meta}"
      else
        case "$raw" in
          fm-*)
            echo "error: no metadata for $raw in $state; pass session:window to target a window outside this firstmate home" >&2
            return 1
            ;;
        esac
        meta=$(fm_backend_meta_for_window "$raw" "$state" 2>/dev/null || true)
      fi
      if [ -n "$meta" ]; then
        target=$(fm_backend_target_of_meta "$meta") || {
          if [ -z "$named" ] || [ -z "$(fm_meta_get "$meta" remote_host)" ]; then
            echo "error: no backend target recorded in $meta" >&2
            return 1
          fi
        }
      else
        fm_backend_source tmux || return 1
        target=$(fm_backend_tmux_resolve_bare_selector "$raw") || return 1
        meta=$(fm_backend_meta_for_window "$target" "$state" 2>/dev/null || true)
      fi
      ;;
  esac
  # shellcheck disable=SC2034
  FM_BACKEND_RESOLVED_TARGET=$target
  # shellcheck disable=SC2034
  FM_BACKEND_RESOLVED_META=$meta
  # shellcheck disable=SC2034
  FM_BACKEND_RESOLVED_LABEL=$named
  printf '%s' "$target"
}

# --- generic per-op dispatch -------------------------------------------------
#
# Thin case-dispatch wrappers so a caller names an operation and a backend
# rather than hand-writing `case "$backend" in tmux) fm_backend_tmux_x ;; esac`
# at every call site. Each verified backend adds its own arm here, without
# changing call sites.

# fm_backend_capture: bounded plain-text session capture.
fm_backend_capture() {  # <backend> <target> <lines> [expected-label] [explicit]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_capture "$1" "$2" "${4:-}" ;;
    herdr) fm_backend_herdr_capture "$@" ;;
    zellij) fm_backend_zellij_capture "$@" ;;
    orca) fm_backend_orca_capture "$@" ;;
    cmux) fm_backend_cmux_capture "$@" ;;
    *) echo "error: no capture implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_send_key: one backend-supported named special key.
fm_backend_send_key() {  # <backend> <target> <key> [expected-label] [explicit]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_send_key "$1" "$2" "${4:-}" ;;
    herdr) fm_backend_herdr_send_key "$@" ;;
    zellij) fm_backend_zellij_send_key "$@" ;;
    orca) fm_backend_orca_send_key "$@" ;;
    cmux) fm_backend_cmux_send_key "$@" ;;
    *) echo "error: no send-key implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_send_literal: type text without submitting it. Lifecycle callers
# use this seam when they must inspect the screen before any confirming Enter.
fm_backend_send_literal() {  # <backend> <target> <text> [expected-label]
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_send_literal "$@" ;;
    herdr) fm_backend_herdr_send_literal "$@" ;;
    zellij) fm_backend_zellij_send_literal "$@" ;;
    orca) fm_backend_orca_send_literal "$@" ;;
    cmux) fm_backend_cmux_send_literal "$@" ;;
    *) echo "error: no literal-send implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_send_text_submit: type text once, then submit and verify,
# retrying only the submission (never retyping). Echoes the backend's
# proof-carrying verdict; callers require exact empty for confirmed delivery.
# A caller holding the Claude lifecycle lock may opt into the automatic input
# guard. Its context is scoped to this call and consumed by the submit cores.
fm_backend_send_text_submit() {  # <backend> <target> <text> <retries> <enter-sleep> <settle> [expected-label] [claude|explicit]
  local backend=$1
  shift
  local fm_submit_claude_backend='' fm_submit_label=${6:-} fm_submit_text=$2
  if [ "${7:-}" = claude ]; then
    case "$fm_submit_text" in
      *[[:cntrl:]]*) printf 'input-refused'; return 0 ;;
    esac
    fm_submit_claude_backend=$backend
  fi
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_send_text_submit "$1" "$2" "$3" "$4" "$5" "${7:-}" ;;
    herdr) fm_backend_herdr_send_text_submit "$@" ;;
    zellij) fm_backend_zellij_send_text_submit "$@" ;;
    orca) fm_backend_orca_send_text_submit "$@" ;;
    cmux) fm_backend_cmux_send_text_submit "$@" ;;
    *) echo "error: no send-text implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

# fm_backend_kill: remove the task's session endpoint (best-effort; a
# nonexistent/already-gone target is not an error - callers already swallow
# failures here exactly as the inline `tmux kill-window ... || true` did).
fm_backend_kill() {  # <backend> <target>
  local backend=$1
  shift
  [ -n "${1:-}" ] || { echo "error: refusing empty backend kill target" >&2; return 1; }
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_backend_tmux_kill "$@" ;;
    herdr) fm_backend_herdr_kill "$@" ;;
    zellij) fm_backend_zellij_kill "$@" ;;
    orca) fm_backend_orca_kill "$@" ;;
    cmux) fm_backend_cmux_kill "$@" ;;
    *) echo "error: no kill implementation for backend '$backend'" >&2; return 1 ;;
  esac
}

fm_backend_remove_worktree() {  # <backend> <worktree-id>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    orca) fm_backend_orca_remove_worktree "$@" ;;
    *) echo "error: backend '$backend' does not own task worktrees" >&2; return 1 ;;
  esac
}

fm_backend_worktree_path() {  # <backend> <worktree-id>
  local backend=$1
  shift
  fm_backend_source "$backend" || return 1
  case "$backend" in
    orca) fm_backend_orca_worktree_path "$@" ;;
    *) echo "error: backend '$backend' does not own task worktrees" >&2; return 1 ;;
  esac
}

# fm_backend_busy_state: semantic busy/idle/unknown for backends that expose
# native agent-state (herdr-addendum "busy state" row - the first backend
# where this gets real semantics beyond pane-regex). Backends with no such
# primitive (tmux) report unknown.
fm_backend_busy_state() {  # <backend> <target>
  local backend=$1 target=$2
  fm_backend_source "$backend" || { printf 'unknown'; return 0; }
  case "$backend" in
    herdr) fm_backend_herdr_busy_state "$target" ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_composer_state: classify the composer/input area of <target> as
# empty|pending|pending-unproven|unknown for callers that need a pre-submit
# input guard, a submit acknowledgement, or a launch-readiness check. It is
# exposed so a caller other than the send path (the away-mode daemon's
# supervisor-pane pending-input guard in bin/fm-supervise-daemon.sh, and
# fm-spawn.sh's kimi readiness/delivery checks) can ask the same question
# without duplicating per-backend composer reading. Every adapter's named
# classifier is a THIN wrapper - capture plus a capability descriptor fed to
# the one shared shape owner (bin/fm-composer-lib.sh,
# fm_composer_classify_screen) - so no backend can hold a private shape
# assumption; zellij's classifier reads `dump-screen --ansi`, which replaced
# its old no-classifier content-diff reporting.
fm_backend_composer_state() {  # <backend> <target> [expected-label] [explicit] -> empty|pending|pending-unproven|unknown
  local backend=$1
  shift
  fm_backend_source "$backend" || { printf 'unknown'; return 0; }
  case "$backend" in
    tmux) fm_tmux_composer_state "$1" "${3:-}" ;;
    herdr) fm_backend_herdr_composer_state "$@" ;;
    orca) fm_backend_orca_composer_state "$@" ;;
    cmux) fm_backend_cmux_composer_state "$@" ;;
    zellij) fm_backend_zellij_composer_state "$@" ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_composer_snapshot: one composer capture of <target> into the
# snapshot globals (bin/fm-composer-lib.sh "Composer SNAPSHOT"). Call it
# without command substitution; it fails when the capture fails.
fm_backend_composer_snapshot() {  # <backend> <target> [expected-label] [visible]
  local backend=$1
  shift
  FM_COMPOSER_SNAPSHOT_SCREEN=
  FM_COMPOSER_SNAPSHOT_CAPS=
  FM_COMPOSER_SNAPSHOT_CURSOR=
  FM_COMPOSER_SNAPSHOT_TMUX_TARGET=
  FM_COMPOSER_SNAPSHOT_TMUX_GEOMETRY=
  fm_backend_source "$backend" || return 1
  case "$backend" in
    tmux) fm_tmux_composer_snapshot "$1" ;;
    herdr) fm_backend_herdr_composer_snapshot "$1" "${3:-}" ;;
    zellij) fm_backend_zellij_composer_snapshot "$1" "${2:-}" "${3:-}" ;;
    orca) fm_backend_orca_composer_snapshot "$1" "${3:-}" ;;
    cmux) fm_backend_cmux_composer_snapshot "$1" "${2:-}" "${3:-}" ;;
    *) return 1 ;;
  esac
}

# fm_backend_composer_classify_snapshot: the backend's own composer verdict for
# the current snapshot, with an optional agy notice fit check.
fm_backend_composer_classify_snapshot() {  # <backend> <target> [fit-text]
  case "$1" in
    tmux) fm_tmux_composer_classify_snapshot "${3:-}" ;;
    herdr) fm_backend_herdr_composer_classify_snapshot "$2" "${3:-}" ;;
    zellij|orca|cmux) fm_composer_classify_snapshot_no_identity "${3:-}" ;;
    *) printf 'unknown' ;;
  esac
}

fm_backend_run_timed() (  # <milliseconds> <backend-function> [args...]
  local limit_ms=$1
  shift
  [ "$limit_ms" -gt 0 ] || return 124
  . "$FM_BACKEND_LIB_DIR/fm-timeout-lib.sh" || return 1
  # shellcheck disable=SC2016  # Expansion is deliberately deferred to the child shell.
  FM_HOME="$FM_HOME" FM_ROOT="$FM_ROOT" FM_BACKEND_HERDR_ENDPOINT_META="${FM_BACKEND_HERDR_ENDPOINT_META:-}" \
    fm_run_timed --kill "$(fm_timeout_seconds "$limit_ms")" \
    bash -uc 'unset fm_submit_claude_backend
      . "$1" && { [ -z "$2" ] || fm_backend_source "$2"; } && shift 2 && "$@"' \
    _ "$FM_BACKEND_LIB_DIR/fm-backend.sh" "${fm_submit_claude_backend:-}" "$@" </dev/null 2>/dev/null
)

# fm_backend_guarded_composer_state: the composer verdict a caller must have
# before it types into a pane or presses a confirming Enter there. It reads ONE
# capture, refuses Claude's active exit confirmation or Codex's global-update picker
# (fm_composer_update_picker_scan in bin/fm-composer-lib.sh; its confirming
# Enter runs a global `npm install` of Codex), and classifies the composer
# from the same capture so a later picker cannot borrow an earlier verdict.
# Prints update-picker, or the composer verdict otherwise:
# empty|pending|pending-unproven|unknown, or sign-in for an explicitly recorded
# Codex authentication screen (a stop-only verdict), or exit-confirm for an
# explicitly recorded Claude pane showing the background-tasks exit
# confirmation (fm_composer_claude_exit_confirm_screen in bin/fm-composer-lib.sh;
# a stop-only verdict). An unreadable capture is unknown, and a read that
# exceeds its deadline returns timeout. Automatic Claude reads use
# FM_COMPOSER_CLAUDE_READ_MS unless the caller supplies a deadline.
# <expected-pending> is the exact text the caller just typed: on a
# plain (styled=0) capture, where a glyph row with trailing text reads unknown,
# a composer holding exactly that text reads pending, and on a cursorless
# capture it also proves picker rows above it are retained history.
# [harness] is the pane's recorded harness; when it is a plain token it rides
# into the snapshot's capability facts as harness=<name>, so the classifier
# can apply the harness-scoped rules in bin/fm-composer-lib.sh.
# [automatic] requires the complete Claude composer frame for automatic input.
# On an unbounded read, [fit-text] is the line a caller is about to type into an agy pane.
# An `empty` verdict for harness agy reads `unknown` unless that line fits agy's
# one composer row, so it is never typed into a row it would wrap.
# Callers include the steering-inbox doorbell, Claude native submission and
# standalone interrupt, Codex and Claude exit, and the second-mate restart's
# local and remote screen observations.
fm_backend_guarded_composer_state() {  # <backend> <target> [expected-label] [expected-pending] [harness] [remaining-ms] [automatic] [fit-text]
  local limit_ms=${6:-} screen
  if [ -z "$limit_ms" ] && [ "${5:-}:${7:-}" = claude:automatic ]; then
    limit_ms=$FM_COMPOSER_CLAUDE_READ_MS
  fi
  set -- "$1" "$2" "${3:-}" "${4:-}" "${5:-}" "${7:-}" "${8:-}"
  if [ -z "$limit_ms" ]; then
    _fm_backend_guarded_composer_state "$@"
    return
  fi
  if screen=$(fm_backend_run_timed "$limit_ms" _fm_backend_guarded_composer_state "${@:1:6}"); then
    printf '%s' "${screen:-unknown}"
  else
    case "$?" in 124) printf 'timeout' ;; *) printf 'unknown' ;; esac
  fi
}

_fm_backend_guarded_composer_state() {  # <backend> <target> [expected-label] [expected-pending] [harness] [automatic] [fit-text]
  local backend=$1 target=$2 label=${3:-} harness=${5:-}
  local capture=
  if [ "$harness" = claude ]; then
    capture=visible
    if [ "$backend" = tmux ]; then
      if ! fm_backend_source tmux || ! target=$(fm_backend_tmux_exact_pane "$target"); then
        printf 'unknown'
        return 0
      fi
    fi
  fi
  fm_backend_composer_snapshot "$backend" "$target" "$label" "$capture" || { printf 'unknown'; return 0; }
  [ -n "$FM_COMPOSER_SNAPSHOT_SCREEN" ] || { printf 'unknown'; return 0; }
  fm_backend_guarded_composer_classify_snapshot "$backend" "$target" "${4:-}" "$harness" "${7:-}" "${6:-}"
}

# Requires a successful, nonempty snapshot from the supplied target. Callers
# comparing expectations in command substitutions can reuse the captured screen
# and keep this classifier's snapshot adjustments local to each verdict.
fm_backend_guarded_composer_classify_snapshot() {  # <backend> <target> [expected-pending] [harness] [fit-text] [automatic]
  local backend=$1 target=$2 expected=${3:-} harness=${4:-} fit=${5:-} mode=${6:-} picker verdict styled=0
  local proof='' anchor
  if [ "$harness" = claude ]; then
    if fm_composer_claude_exit_confirm_screen "$FM_COMPOSER_SNAPSHOT_SCREEN"; then
      printf 'exit-confirm'
      return 0
    fi
    if [ "$backend" != tmux ]; then
      FM_COMPOSER_SNAPSHOT_SCREEN=$(printf '%s\n' "$FM_COMPOSER_SNAPSHOT_SCREEN" | tail -n "$FM_COMPOSER_CAPTURE_LINES")
    fi
  fi
  case "$harness" in
    ''|*[!a-z0-9-]*) ;;
    *) FM_COMPOSER_SNAPSHOT_CAPS="$FM_COMPOSER_SNAPSHOT_CAPS"$'\n'"harness=$harness" ;;
  esac
  anchor=$FM_COMPOSER_SNAPSHOT_CURSOR
  if [ "$harness:$mode" = claude:automatic ] && fm_composer_is_claude_frame "$FM_COMPOSER_SNAPSHOT_SCREEN" "$anchor"; then
    proof=claude-frame
    anchor=$FM_COMPOSER_SELECTED_FIRST
  fi
  picker=$(fm_composer_update_picker_scan "$FM_COMPOSER_SNAPSHOT_SCREEN" "$anchor" "$expected")
  [ "$picker" != active ] || { printf 'update-picker'; return 0; }
  if [ "$harness" = codex ] && [ "$picker" != below ] \
     && fm_composer_codex_signin_screen "$FM_COMPOSER_SNAPSHOT_SCREEN"; then
    printf 'sign-in'
    return 0
  fi
  if [ "$harness:$mode" = claude:automatic ]; then
    if [ -z "$proof" ]; then
      if [ "$picker" = none ]; then printf 'unknown'; else printf 'update-picker'; fi
      return 0
    fi
    # The frame already locates the composer. Classify its full contents,
    # including rows below the cursor that a cursor-anchored read would miss.
    verdict=$(fm_composer_classify_screen "$FM_COMPOSER_SNAPSHOT_CAPS" \
      "$FM_COMPOSER_SNAPSHOT_SCREEN" '' '' '' "$proof")
  else
    verdict=$(fm_backend_composer_classify_snapshot "$backend" "$target" "$fit")
  fi
  case $'\n'"$FM_COMPOSER_SNAPSHOT_CAPS"$'\n' in *$'\nstyled=1\n'*) styled=1 ;; esac
  if [ -n "$expected" ] && { [ "$verdict" = pending ] || { [ "$verdict" = unknown ] && [ "$styled" = 0 ]; }; }; then
    if fm_composer_holds_text "$FM_COMPOSER_SNAPSHOT_CAPS" "$FM_COMPOSER_SNAPSHOT_SCREEN" "$expected" "$proof"; then
      verdict=pending
    else
      verdict=unknown
    fi
  fi
  case "$verdict" in
    empty|pending|pending-unproven) printf '%s' "$verdict" ;;
    *)
      if [ "$picker" = below ]; then
        printf 'update-picker'
      else
        printf 'unknown'
      fi
      ;;
  esac
}

# Resolve exactly one native Codex process in this endpoint's foreground group.
# Used only after positive sign-in-screen identification by fm-control. Kernel
# identity must agree with the endpoint inventory; never signal a shell, a
# launcher identified only by arguments, an arbitrary descendant, or a group.
fm_backend_codex_agent_pid() {  # <backend> <target>
  local backend=$1 target=$2 pids pid comm selected='' info session pane
  fm_backend_source "$backend" || return 1
  [ "$(fm_backend_agent_state "$backend" "$target")" = alive ] || return 1
  case "$backend" in
    tmux)
      pids=$(fm_backend_tmux_foreground_pids "$target") || return 1
      ;;
    herdr)
      session=${target%%:*}; pane=${target#*:}
      info=$(fm_backend_herdr_cli "$session" pane process-info --pane "$pane") || return 1
      pids=$(printf '%s' "$info" | jq -er --arg pane "$pane" '
        select(.result.type == "pane_process_info" and .result.process_info.pane_id == $pane)
        | .result.process_info.foreground_processes[]
        | .pid | select(type == "number" and . > 1 and floor == .)
      ') || return 1
      ;;
    *) return 1 ;;
  esac
  for pid in $pids; do
    case "$pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
    comm=$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null) || return 1
    comm=${comm#"${comm%%[![:space:]]*}"}
    comm=${comm%"${comm##*[![:space:]]}"}
    if fm_agent_process_is_native_codex "$comm"; then
      [ -z "$selected" ] || return 1
      selected=$pid
    fi
  done
  [ -n "$selected" ] || return 1
  [ "$(fm_backend_agent_state "$backend" "$target")" = alive ] || return 1
  printf '%s' "$selected"
}

# fm_backend_target_exists: cheap, READ-ONLY existence check - does the
# recorded TARGET endpoint still exist on BACKEND? This probe never starts a
# server or session. For tmux and bound Herdr targets, status 0 means the pane
# matches, status 1 means it is missing or foreign, and status 2 means its identity
# could not be determined. Unbound Herdr targets use a direct presence read.
fm_backend_target_exists() {  # <backend> <target> [expected-label] [explicit]
  local backend=$1 target=$2 expected_label=${3:-} session pane
  case "$backend" in
    tmux)
      fm_backend_source tmux || return 2
      fm_backend_tmux_target_exists "$target" "${4:-}"
      ;;
    herdr)
      fm_backend_source herdr || return 2
      # Return 2 when recorded identity is unreadable, distinct from absence.
      case "$(fm_backend_herdr_task_identity_state "$target")" in
        match) return 0 ;;
        missing|mismatch) return 1 ;;
        unbound) ;;
        *) return 2 ;;
      esac
      session=${target%%:*}
      pane=${target#*:}
      [ -n "$session" ] && [ -n "$pane" ] && [ "$pane" != "$target" ] || return 1
      # fm_backend_herdr_cli (not a raw HERDR_SESSION-only call): verified
      # empirically (docs/herdr-backend.md "Session targeting") that the bare
      # env var alone is NOT reliably honored once another herdr server is
      # already bound on the machine - it silently queries whatever server IS
      # running instead. fm_backend_herdr_cli appends the required --session
      # flag on top, so this check is correctly scoped even when the caller's
      # own ambient session (e.g. the primary firstmate's default session) is
      # a DIFFERENT one than the target's.
      fm_backend_herdr_cli "$session" pane get "$pane" >/dev/null 2>&1
      ;;
    zellij)
      fm_backend_source zellij || return 1
      fm_backend_zellij_target_ready "$target" "$expected_label"
      ;;
    orca)
      fm_backend_source orca || return 1
      fm_backend_orca_capture "$target" 1 >/dev/null 2>&1
      ;;
    cmux)
      fm_backend_source cmux || return 1
      fm_backend_cmux_target_ready "$target" "$expected_label"
      ;;
    *)
      return 1
      ;;
  esac
}

# fm_backend_agent_state: the single recovery-grade agent/endpoint state
# contract. It is deliberately richer than fm_backend_target_exists's cheap
# pane-presence read and prints exactly one of:
#   alive      - a verified harness agent is running.
#   dead       - the endpoint exists but confidently has no agent.
#   missing    - the recorded endpoint is absent or the pane is foreign.
#   ambiguous  - the endpoint exists but its process cannot be attributed.
#   unreadable - a target or inventory read failed or contradicted itself.
#   unverified - this backend has no recovery classifier.
# Only `dead` and `missing` license recovery. Every `alive` is proven at
# process level through the shared classifier in bin/fm-agent-process-lib.sh,
# never from a registration or a rendered title alone. Tmux recovery and
# endpoint-loss reporting use fm_tmux_exact_target (bin/fm-tmux-lib.sh) to
# distinguish confirmed absence from a lookup failure.
# The Herdr adapter reuses its strict husk classifier -
# which verifies a registered agent against `pane process-info` and the real
# process table, so a registration Herdr kept over a shell-only pane reads
# `dead` here (issue #4115). A positively stopped session server maps to
# `missing` without widening husk detection. Zellij remains unverified because
# its secondmate ghost-tab and agent-process recovery path has not been
# empirically validated. Orca and cmux do not support secondmate spawns.
# An optional expected-home binds Herdr secondmate recovery to the pane's
# structural home identity (bin/backends/herdr.sh); a confirmed foreign pane
# means `missing`, while an unavailable identity means `unreadable`.
# Without an explicit home, Herdr uses the binding supplied by the caller.
# fm_backend_herdr_task_identity_state owns binding selection for this path.
fm_backend_agent_state() {  # <backend> <target> [<expected-home>]
  local backend=$1 target=$2
  fm_backend_source "$backend" || { printf 'unverified'; return 0; }
  case "$backend" in
    tmux) fm_backend_tmux_agent_state "$target" ;;
    herdr)
      if [ "$#" -ge 3 ]; then
        fm_backend_herdr_agent_state "$target" "$3"
      else
        fm_backend_herdr_agent_state "$target"
      fi
      ;;
    *) printf 'unverified' ;;
  esac
}

fm_backend_secondmate_recorded_home() {  # <meta-file>
  local meta=$1 line path canonical='' resolved
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      home=*|worktree=*) path=${line#*=} ;;
      *) continue ;;
    esac
    case "$path" in
      '') continue ;;
      /*) resolved=$(cd -- "$path" 2>/dev/null && pwd -P) || return 1 ;;
      *) return 1 ;;
    esac
    [ -z "$canonical" ] || [ "$canonical" = "$resolved" ] || return 1
    canonical=$resolved
  done < "$meta"
  [ -n "$canonical" ] && printf '%s' "$canonical"
}

fm_backend_observed_agent_state() {  # <local-secondmate-meta> <id> <registry> [registry-max-bytes]
  local meta=$1 id=$2 registry=$3 registry_limit=${4:-} backend target harness home observation
  [ -f "$meta" ] && [ ! -L "$meta" ] || { printf 'unverified'; return 0; }
  [ "$(fm_backend_meta_exact_value "$meta" kind)" = secondmate ] \
    && [ -z "$(fm_meta_get "$meta" remote_host)" ] || { printf 'unverified'; return 0; }
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_meta_exact_value "$meta" window) || { printf 'unverified'; return 0; }
  case "$backend" in
    tmux|herdr|zellij) ;;
    *) printf 'unverified'; return 0 ;;
  esac
  fm_backend_source "$backend" || { printf 'unverified'; return 0; }
  case "$backend" in
    zellij)
      observation=$(fm_backend_zellij_report_endpoint_state "$target" "fm-$id")
      case "$observation" in
        present|missing) printf '%s' "$observation" ;;
        *) printf 'unverified' ;;
      esac
      ;;
    tmux)
      harness=$(fm_backend_meta_exact_value "$meta" harness) || harness=
      case "$(fm_backend_tmux_observed_agent_state "$target")" in
        present)
          case "$harness" in
            claude|codex|grok|opencode) ;;
            *) printf 'present'; return 0 ;;
          esac
          printf 'present\n'
          ;;
        missing) printf 'missing'; return 0 ;;
        *) printf 'unverified'; return 0 ;;
      esac
      home=$(fm_backend_secondmate_recorded_home "$meta") || home=
      # shellcheck source=bin/fm-ff-lib.sh
      . "$FM_BACKEND_LIB_DIR/fm-ff-lib.sh"
      if [ -n "$home" ] \
        && secondmate_registry_validate_bindings "$registry" resolve_path "$id" "" "$registry_limit" \
        && [ "$SECONDMATE_REGISTRY_MATCH_REMOTE" -eq 0 ] \
        && validate_secondmate_home "$id" "$SECONDMATE_REGISTRY_MATCH_HOME" \
        && [ "$home" = "$VALIDATED_HOME" ]; then
        fm_backend_tmux_observed_agent_state "$target" "$harness" "$home"
      else
        fm_backend_tmux_observed_agent_state "$target"
      fi
      ;;
    herdr)
      if fm_backend_herdr_parse_target "$target"; then
        case "$(fm_backend_herdr_pane_identity_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" cwd "$meta" secondmate-meta)" in
          match) printf 'present'; return 0 ;;
          missing|mismatch) printf 'missing'; return 0 ;;
        esac
        if [ "$(fm_backend_herdr_server_running_state "$FM_BACKEND_HERDR_SESSION")" = stopped ]; then
          printf 'missing'
          return 0
        fi
      fi
      printf 'unverified'
      ;;
  esac
}

# Backward-compatible three-state view for existing callers. An
# authoritatively missing endpoint is confidently not a live agent, while every
# ambiguous, unreadable, or unverified result stays unknown.
fm_backend_agent_alive() {  # <backend> <target>
  case "$(fm_backend_agent_state "$1" "$2")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_endpoint_state: recorded-endpoint presence for loss reporting.
# Prints present, missing, replaced, or unreadable. A verified replacement
# leaves the live pane's tracking intact. Recovery uses fm_backend_agent_state.
fm_backend_endpoint_state() {  # <backend> <target> <expected-label>
  local backend=$1 target=$2 expected_label=${3:-}
  fm_backend_source "$backend" || { printf 'unreadable'; return 0; }
  case "$backend" in
    tmux) fm_backend_tmux_endpoint_state "$target" ;;
    herdr)
      fm_backend_herdr_parse_target "$target" || { printf 'unreadable'; return 0; }
      case "$(fm_backend_herdr_task_identity_state "$target")" in
        match) printf 'present' ;;
        missing) printf 'missing' ;;
        mismatch) printf 'replaced' ;;
        *)
          if [ "$(fm_backend_herdr_server_running_state "$FM_BACKEND_HERDR_SESSION")" = stopped ]; then
            printf 'missing'
          else
            printf 'unreadable'
          fi
          ;;
      esac
      ;;
    zellij) fm_backend_zellij_endpoint_state "$target" "$expected_label" ;;
    *) printf 'unreadable' ;;
  esac
}

fm_backend_report_endpoint_state() {  # <backend> <target> <expected-label>
  if [ "$1" = zellij ]; then
    fm_backend_source zellij || { printf 'unreadable'; return 0; }
    fm_backend_zellij_report_endpoint_state "$2" "$3"
  else
    fm_backend_endpoint_state "$@"
  fi
}

# --- native event push (backend-extensible) ---------------------------------
#
# The watcher's event-wait splice (bin/fm-watch.sh) is backend-agnostic: it asks
# fm_backend_has_push whether a window's backend can push semantic state changes,
# and for those backends replaces its blind `sleep POLL` with a bounded wait on
# fm_backend_wait_transition. Every push-capable backend reuses the shared
# normalized-transition shape and policy table (bin/fm-transition-lib.sh); today
# only herdr implements the surface (docs/herdr-backend.md "Native
# pane.agent_status_changed push escalation"). A backend with no native push
# reports has-push false and returns 2 from the dispatchers below, so the
# watcher falls back to its poll loop - the permanent fail-closed backstop.

# fm_backend_has_push: 0 if <backend> exposes a native transition push stream.
fm_backend_has_push() {  # <backend>
  case "$1" in
    herdr) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_backend_events_capable: 0 if <backend>'s push path is usable for <session>
# right now (version/schema/reader gate). Non-push backends are never capable.
# The watcher memoizes this per session so the potentially heavy capability
# probe is not repeated every poll.
fm_backend_events_capable() {  # <backend> <session>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 1
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_events_capable "$@" ;;
    *) return 1 ;;
  esac
}

# fm_backend_wait_transition: bounded wait for a fresh actionable (blocked)
# transition on one of <pane_window...> in <session>, up to <timeout_secs>.
# Prints the normalized transition record and returns 0 on a fresh actionable
# edge; returns 1 on a clean timeout (the caller has effectively already slept);
# returns 2 when the event path is unusable (the caller sleeps the budget
# itself). Non-push backends always return 2.
fm_backend_wait_transition() {  # <backend> <session> <timeout_secs> <state_dir> <pane_window...>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 2
  fm_backend_source "$backend" || return 2
  case "$backend" in
    herdr) fm_backend_herdr_wait_transition "$@" ;;
    *) return 2 ;;
  esac
}

fm_backend_commit_transition() {  # <backend> <state_dir> <session> <record>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 1
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_commit_transition "$@" ;;
    *) return 1 ;;
  esac
}

fm_backend_clear_transition() {  # <backend> <state_dir> <window>
  local backend=$1
  shift
  fm_backend_has_push "$backend" || return 0
  fm_backend_source "$backend" || return 1
  case "$backend" in
    herdr) fm_backend_herdr_clear_transition "$@" ;;
    *) return 0 ;;
  esac
}
