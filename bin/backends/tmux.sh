#!/usr/bin/env bash
# bin/backends/tmux.sh - the tmux session-provider adapter.
#
# The reference backend, sourced only through bin/fm-backend.sh's fm_backend_source.
# See docs/tmux-backend.md for the operator contract.
#
# fm-spawn.sh owns worktree acquisition and uses this adapter for pane input
# and working-directory reads.
#
# The verified composer/busy-detection and verify-and-retry-submit primitives
# already live in bin/fm-tmux-lib.sh, shared with the away-mode daemon
# (bin/fm-supervise-daemon.sh); this adapter sources that file and re-exports
# its submit core under the backend's naming convention rather than
# duplicating it, so the two consumers cannot drift apart.
# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"

# fm_backend_tmux_resolve_bare_selector: the live-window-listing fallback for a
# selector that is neither an explicit target nor a task selector routed
# through meta - an ad hoc window name with no recorded task. Mirrors the
# `tmux list-windows -a ... | grep` pipeline that used to live inline in
# fm-send.sh's and fm-peek.sh's own (until now duplicated) resolve().
fm_backend_tmux_resolve_bare_selector() {  # <name>
  local name=$1
  tmux list-windows -a -F '#{session_name}:#{window_name}' | grep -m1 ":$name\$" \
    || { echo "error: no window named $name" >&2; return 1; }
}

fm_backend_tmux_exact_pane() {  # <session:window>
  local window pane
  [[ $1 = *:* ]] || return 1
  window=$(fm_tmux_exact_target "$1") || return 1
  pane=$(tmux display-message -p -t "$window" '#{pane_id}' 2>/dev/null) || return 1
  [[ $pane =~ ^%[0-9]+$ ]] || return 1
  printf '%s\n' "$pane"
}

# fm_backend_tmux_capture: bounded plain-text pane capture of exactly the
# recorded window (fm_tmux_exact_target, bin/fm-tmux-lib.sh), so a closed
# window reads as missing even when a prefix-named neighbour survives.
fm_backend_tmux_capture() {  # <target> <lines> [explicit]
  local target
  if target=$(fm_tmux_exact_target "$1" "${3:-}"); then
    tmux capture-pane -p -t "$target" -S -"$2"
  else
    case $? in
      1) echo "error: tmux window $1 not found" >&2 ;;
      *) echo "error: could not resolve tmux window $1" >&2 ;;
    esac
    return 1
  fi
}

fm_backend_tmux_target_exists() {  # <target> [explicit]
  local target diagnostic
  target=$(fm_tmux_exact_target "$@") || return $?
  if [ "${2:-}" = explicit ]; then
    diagnostic=$(tmux capture-pane -p -t "$target" -S 0 -E 0 2>&1 >/dev/null) && return 0
  else
    diagnostic=$(tmux list-panes -t "$target" -F '#{pane_id}' 2>&1 >/dev/null) && return 0
  fi
  fm_tmux_read_failure_status "$diagnostic"
}

# fm_backend_tmux_send_key: one named key.
fm_backend_tmux_send_key() {  # <target> <key> [explicit]
  fm_backend_tmux_target_exists "$1" "${3:-}" || return $?
  tmux send-keys -t "$1" "$2"
}

# fm_backend_tmux_send_text_submit: type <text> into <target> once, then
# submit with Enter, retried (Enter only, never retyped) until the composer
# clears. Re-exports fm_tmux_submit_core (bin/fm-tmux-lib.sh) verbatim; see
# that file for the composer-verification contract and echoed verdicts.
fm_backend_tmux_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [explicit]
  fm_tmux_submit_core "$@"
}

fm_backend_tmux_launch_session() {
  local session=firstmate
  if [ -n "${TMUX:-}" ]; then
    session=$(tmux display-message -p '#S') || return 1
    [ -n "$session" ] || return 1
  fi
  printf '%s\n' "$session"
}

# fm_backend_tmux_container_ensure: reuse the current tmux session when
# firstmate itself runs inside tmux, else ensure a dedicated detached
# "firstmate" session exists. Mirrors fm-spawn.sh's container-ensure block;
# prints the resolved session name.
fm_backend_tmux_container_ensure() {  # [session]
  local session=${1:-}
  fm_backend_required_tool_available tmux tmux || {
    if [ "$?" -eq 2 ]; then
      echo "error: could not verify list-windows -f support on the tmux server. See docs/tmux-backend.md#setup." >&2
    else
      echo "error: spawning with tmux requires a tmux client version $FM_BACKEND_TMUX_MIN_VERSION or later" >&2
    fi
    return 1
  }
  if [ -z "$session" ]; then
    session=$(fm_backend_tmux_launch_session) || return 1
  fi
  if [ -z "${TMUX:-}" ]; then
    tmux has-session -t "=$session" 2>/dev/null || (
      fm_session_owner_clear && tmux new-session -d -s "$session"
    ) || return 1
  fi
  printf '%s\n' "$session"
}

# fm_backend_tmux_create_task: create the task's window in <proj-abs>,
# refusing an existing <window-name> in <session>. Mirrors fm-spawn.sh's
# duplicate-check-then-new-window sequence, including the exact error text
# (session:window, matching how fm-spawn.sh composed its own $T). Prints the
# created window's stable window id on stdout for the caller to target.
#
# Robustness (fm-spawn tmux window handling under a non-default captain config):
#   - Capture a STABLE window id with -P -F '#{window_id}', and let tmux append
#     at the next free index by targeting the session with a trailing colon
#     ("=$ses:"), so a non-default base-index (e.g. base-index 1) cannot collide.
#   - PIN the window name by disabling automatic-rename and allow-rename on the
#     new window: the captain's tmux may rename the window away from fm-<id> once
#     treehouse cd's into the worktree, which would break name-based targeting.
# The returned window id lets callers target the window even if its name is ever
# lost, so worktree discovery cannot fall back to the active client's window.
fm_backend_tmux_create_task() {  # <session> <window-name> <proj-abs> -> prints window id
  local ses=$1 wname=$2 proj_abs=$3 wid
  if tmux list-windows -t "=$ses:" -F '#{window_name}' | grep -qx "$wname"; then
    echo "error: window $ses:$wname already exists" >&2
    return 1
  fi
  wid=$(
    fm_session_owner_clear && tmux new-window -dP -F '#{window_id}' -t "=$ses:" -n "$wname" -c "$proj_abs"
  ) || return 1
  tmux set-window-option -t "$wid" automatic-rename off 2>/dev/null || true
  tmux set-window-option -t "$wid" allow-rename off 2>/dev/null || true
  printf '%s\n' "$wid"
}

# fm_backend_tmux_current_path: used by spawn to discover the worktree from
# the recorded window. Unresolved windows yield no path.
fm_backend_tmux_current_path() {  # <target>
  local target
  target=$(fm_tmux_exact_target "$1") || return 1
  tmux display-message -p -t "$target" '#{pane_current_path}' 2>/dev/null
}

# fm_backend_tmux_send_text_line: send one line of TEXT then Enter, with no
# composer verification - used for the fixed spawn-time commands
# (`treehouse get`, the GOTMPDIR export) that already ran this exact sequence
# inline in fm-spawn.sh. Mirrors `tmux send-keys -t "$T" "<text>" Enter`.
fm_backend_tmux_send_text_line() {  # <target> <text>
  tmux send-keys -t "$1" "$2" Enter
}

# fm_backend_tmux_send_literal: send TEXT as literal bytes with no
# submission - the caller sends Enter separately (fm-spawn.sh's launch-command
# send pauses between the literal send and Enter for the harness to settle).
# Mirrors `tmux send-keys -t "$T" -l "<text>"`.
fm_backend_tmux_send_literal() {  # <target> <text>
  tmux send-keys -t "$1" -l "$2"
}

# fm_backend_tmux_kill: remove one explicitly named task window, best-effort.
# Empty, omitted, and malformed targets return nonzero before invoking tmux so
# tmux can never interpret an empty target as the caller's current window.
fm_backend_tmux_kill() {  # <target>
  local target=${1:-} session window
  case "$target" in
    *:*)
      session=${target%%:*}
      window=${target#*:}
      ;;
    *) return 1 ;;
  esac
  case "$session:$window" in
    :*|*:|*:*:*) return 1 ;;
  esac
  tmux kill-window -t "=$session:=$window" 2>/dev/null || true
}

# fm_backend_tmux_kill_created: close the window an aborted spawn created,
# identified by the `@<id>` its creation returned, only while that same window
# still carries the recorded session and window name. Window ids are unique
# only within one tmux server lifetime, so after a server restart the same id
# can name another home's window. The id, session name and window name are
# compared and the window closed inside one tmux command, so nothing can
# change between the check and the close; any mismatch, malformed argument or
# missing window leaves every window open. Status: nonzero when the guarded
# command could not run; a zero status does not prove the window closed.
fm_backend_tmux_kill_created() (  # <session:window> <@window-id>
  local target=${1:-} id=${2:-} session window condition
  case "$target" in
    :*|*:|*:*:*) return 1 ;;
    *:*) session=${target%%:*}; window=${target#*:} ;;
    *) return 1 ;;
  esac
  [[ "$id" =~ ^@[0-9]+$ ]] || return 1
  condition="#{&&:#{==:#{window_id},$id},#{&&:#{==:#{session_name},$(fm_tmux_format_literal "$session")},#{==:#{window_name},$(fm_tmux_format_literal "$window")}}}"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$FM_BACKEND_LIB_DIR/fm-timeout-lib.sh" || return 1
  fm_run_timed --kill 5 tmux if-shell -F -t "$id" "$condition" "kill-window -t $id" 2>/dev/null
)

# Teardown snapshots the exact window and every pane PID before checking
# caller ancestry. The server compares that snapshot again before closing.
FM_TMUX_CLOSE_SNAPSHOT_FORMAT='#{window_id}:#{pid}:#{session_id}:#{window_name}:#{P:#{pane_pid}:#{pane_id}:#{pane_tty}:}'
FM_TMUX_CLOSE_SNAPSHOT_PATTERN='^@[0-9]+:[1-9][0-9]*:\$[0-9]+:[a-zA-Z0-9._-]+:([1-9][0-9]*:%[0-9]+:/dev/[[:alnum:]][[:alnum:]/._-]*:)+$'
fm_backend_tmux_close_session_match() {
  local session=$1 prefix literal=
  while [[ "$session" == *['#,}']* ]]; do
    prefix=${session%%['#,}']*}
    session=${session#"$prefix"}
    literal+="$prefix#{=-1;l:#${session:0:1}}"
    session=${session:1}
  done
  printf '#{==:#{session_name},%s%s}' "$literal" "$session"
}

fm_backend_tmux_close_snapshot() {  # <session:window>
  local target=$1 window=${1#*:} session_match inventory row window_count rows=0 snapshot=
  case "$target" in
    *:*:*|:*|*:) return 1 ;;
    *:*) ;;
    *) return 1 ;;
  esac
  # Keep the literal task window name safe to interpolate into a tmux format.
  [[ "$window" =~ ^[a-zA-Z0-9._-]+$ ]] || return 1
  session_match=$(fm_backend_tmux_close_session_match "${target%%:*}")
  inventory=$(tmux list-windows -t "=${target%%:*}:" \
    -F "#{?#{&&:$session_match,#{==:#{window_name},$window}},$FM_TMUX_CLOSE_SNAPSHOT_FORMAT,-}|#{E:session_windows}" 2>/dev/null) || return 1
  window_count=${inventory%%$'\n'*}
  window_count=${window_count##*|}
  [[ "$window_count" =~ ^[1-9][0-9]*$ ]] || return 1
  while IFS= read -r row; do
    [[ "$row" == *"|$window_count" ]] || return 1
    rows=$((rows + 1))
    row=${row%|*}
    [ "$row" = - ] && continue
    [[ -z "$snapshot" && "$row" =~ $FM_TMUX_CLOSE_SNAPSHOT_PATTERN ]] || return 1
    snapshot=$row
  done <<< "$inventory"
  [[ "$rows" = "$window_count" && -n "$snapshot" ]] || return 1
  printf '%s\n' "$snapshot"
}

fm_backend_tmux_close_if_unchanged() {  # <session:window> <verified-close-snapshot>
  local target=$1 snapshot=$2 window_id session_id window_name scoped_target result
  local session_match snapshot_match matching_windows
  [[ "$snapshot" =~ $FM_TMUX_CLOSE_SNAPSHOT_PATTERN ]] || return 1
  IFS=: read -r window_id _ session_id window_name _ <<< "$snapshot"
  scoped_target="$session_id:$window_id"
  session_match=$(fm_backend_tmux_close_session_match "${target%%:*}")
  snapshot_match="#{&&:$session_match,#{==:$FM_TMUX_CLOSE_SNAPSHOT_FORMAT,$snapshot}}"
  matching_windows="#{W:#{?#{==:#{window_name},$window_name},#{window_id},}}"
  result=$(tmux if-shell -F -t "$scoped_target" \
    "#{?#{&&:$snapshot_match,#{==:$matching_windows,$window_id}},1,0}" \
    "kill-window -t '$scoped_target'" 'display-message -p changed' 2>/dev/null) || return 1
  [ -z "$result" ]
}

# fm_backend_tmux_current_command: <target>'s live foreground process name -
# tmux's own `#{pane_current_command}`, already resolved from the pty's
# foreground process group (verified empirically with real tmux 3.6a: a
# harness invoked interactively stays the reported command even while it
# shells out to subcommands that do not take over the pty - e.g. `bash -c
# "sleep 30"` alone reports "sleep" because bash execs directly into it, but
# a persisting parent script running `sleep` as a child reports the PARENT's
# own name throughout; the value reverts to the shell's own name only once
# the foreground command actually exits). Empty on any tmux error.
fm_backend_tmux_current_command() {  # <target>
  local target
  target=$(fm_tmux_exact_target "$1") || return 1
  tmux display-message -p -t "$target" '#{pane_current_command}' 2>/dev/null
}

# The process-name classifier every liveness signal below feeds
# (fm_agent_process_classify_name) is owned by bin/fm-agent-process-lib.sh,
# shared with the Herdr adapter so both backends mean the same thing by
# `agent`, `shell`, and `other`.

# fm_backend_tmux_foreground_comms: the kernel-side names of every process in
# <target>'s pane tty foreground process group, one full value per line.
# Empty on any failure.
#
# This is the foreground-process-group half of the liveness probe, and it exists
# because `#{pane_current_command}` and `ps -o comm=` expose different name
# fields whose roles vary by platform. On macOS the tmux field can carry a
# harness-rewritten title (Claude Code 2.1.220 reports `2.1.220`) while `comm`
# retains executable identity; the portable Linux regression observes the
# reverse for its version-named executable. Reading both `comm` and argv[0]
# preserves an identifying install path without making either platform's field
# assignment load-bearing.
#
# Scoping to the foreground process group rather than to the pane's descendants
# is what keeps the probe honest in the other direction: a harness-named process
# left running in the background of an otherwise idle pane is deliberately NOT
# reported, so a genuinely agent-free pane still classifies `dead`. It also
# reports every member of a multi-process launcher (the Pi Launcher path runs a
# `pi-signed` wrapper and a `pi` engine in one group), so no launcher needs its
# own special case here.
#
# Like every pane read here it targets exactly the recorded window through
# fm_tmux_exact_target (bin/fm-tmux-lib.sh): tmux would otherwise answer an
# absent name from a prefix-named neighbour or the client's active window and
# describe some other pane entirely.
fm_backend_tmux_foreground_comms() {  # <target>
  local target tty pid pgid tpgid comm
  target=$(fm_tmux_exact_target "$1") || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        printf '%s\n' "$comm"
      done
}

# The foreground group's full command lines. Needed because a node-bundle
# harness carries its identity in argv[1] rather than in its command name or
# argv[0]; bin/fm-gemini-lib.sh owns what counts as evidence inside one.
fm_backend_tmux_foreground_args() {  # <target>
  local target tty pid pgid tpgid comm args
  target=$(fm_tmux_exact_target "$1") || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
        [ -n "$args" ] && printf '%s\n' "$args"
      done
}

fm_backend_tmux_foreground_pids() {  # <target>
  local target tty pid pgid tpgid comm
  target=$(fm_tmux_exact_target "$1") || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        printf '%s\n' "$pid"
      done
}

fm_backend_tmux_foreground_pids_checked() {  # <target>
  local target tty processes
  target=$(fm_tmux_exact_target "$1") || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  processes=$(fm_backend_tmux_processes_on_tty "$tty") || return 1
  fm_backend_tmux_foreground_rows "$processes" | cut -d ' ' -f 1
}

fm_backend_tmux_processes_on_tty() {
  local tty=$1
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid= 2>/dev/null
}

fm_backend_tmux_foreground_rows() {  # <tty-process-rows>
  awk 'NF >= 3 && $2 == $3 { print $1, $2 }' <<< "$1"
}

# The foreground process-group leader: pid == pgid == tpgid. Children that
# share the group (npx, uv, MCP servers) have pid != pgid and must not supply
# the pane PATH used for relaunch executable resolution.
fm_backend_tmux_foreground_leader_pid() {  # <target>
  local target tty pid pgid tpgid comm
  target=$(fm_tmux_exact_target "$1") || return 1
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 1
  [ -n "$tty" ] || return 1
  while read -r pid pgid tpgid comm; do
    [ -n "$comm" ] || continue
    [ "$pgid" = "$tpgid" ] || continue
    [ "$pid" = "$pgid" ] || continue
    printf '%s\n' "$pid"
    return 0
  done <<EOF
$(LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null)
EOF
  return 1
}

fm_backend_tmux_foreground_argv0s() {  # <target>
  local target tty pid pgid tpgid comm args argv0
  target=$(fm_tmux_exact_target "$1") || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
        args=${args#"${args%%[![:space:]]*}"}
        argv0=${args%%[[:space:]]*}
        [ -n "$argv0" ] && printf '%s\n' "$argv0"
      done
}

# See docs/tmux-backend.md "Agent liveness probe" for the empirical basis.
# Check the exact recorded session and window because implicit tmux target
# resolution can select a different window when the recorded one is absent;
# fm_tmux_exact_target (bin/fm-tmux-lib.sh) owns that exact lookup.
# An omitted window or a definitive missing-session/server response is
# `missing`. Other inventory failures are `unreadable`.
fm_backend_tmux_endpoint_state() {  # <target>
  local target=$1 resolve_status
  [[ $target = *:* ]] || { printf 'unreadable'; return 0; }
  if fm_tmux_exact_target "$target" >/dev/null; then
    resolve_status=0
  else
    resolve_status=$?
  fi
  case "$resolve_status" in
    0) printf 'present' ;;
    1) printf 'missing' ;;
    *) printf 'unreadable' ;;
  esac
}

# fm_backend_tmux_agent_state: recovery-grade harness-agent state for one
# recorded target. See bin/fm-backend.sh's fm_backend_agent_state for the
# shared state vocabulary and docs/tmux-backend.md "Agent liveness probe" for
# its relationship to presence. Use the fm_tmux_exact_target verdict before
# reading process names so an unresolved endpoint cannot license a duplicate.
#
# The verdict combines two independent name sources rather than trusting either
# alone. Either source naming a verified harness is enough for `alive`, because
# a false `dead` is the one outcome that can launch a duplicate agent onto a
# live worktree, while the foreground process group - when it is readable - is
# authoritative for the negative verdicts, since it is the only source that can
# distinguish a truly idle pane from a rewritten process title.
fm_backend_tmux_agent_state() {  # <target>
  local target=$1 comm resolved resolve_status
  local foreground argv0s name pid fg_seen=0 fg_shell=0 fg_other=0
  [[ $target = *:* ]] || { printf 'unreadable'; return 0; }
  if resolved=$(fm_tmux_exact_target "$target"); then
    resolve_status=0
  else
    resolve_status=$?
  fi
  case "$resolve_status" in
    0) target=$resolved ;;
    1) printf 'missing'; return 0 ;;
    *) printf 'unreadable'; return 0 ;;
  esac

  foreground=$(fm_backend_tmux_foreground_comms "$target")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    fg_seen=1
    case "$(fm_agent_process_classify_name "$name")" in
      agent) printf 'alive'; return 0 ;;
      shell) fg_shell=1 ;;
      *) fg_other=1 ;;
    esac
  done <<EOF
$foreground
EOF

  argv0s=$(fm_backend_tmux_foreground_argv0s "$target")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$(fm_agent_process_classify_name '' "$name")" = agent ]; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$argv0s
EOF

  # Preserve argv boundaries where the platform exposes them. This is needed
  # when the Gemini script path contains whitespace, which flattened ps output
  # cannot represent unambiguously.
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if fm_gemini_pid_is_gemini "$pid"; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$(fm_backend_tmux_foreground_pids "$target")
EOF

  # Fall back to flattened arguments on platforms without /proc. Positive
  # evidence only - a bare interpreter still reaches the negative verdicts.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if fm_gemini_args_are_gemini "$name"; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$(fm_backend_tmux_foreground_args "$target")
EOF

  comm=$(fm_backend_tmux_current_command "$target") || {
    printf 'unreadable'
    return 0
  }
  if [ "$(fm_agent_process_classify_name "$comm")" = agent ]; then
    printf 'alive'
    return 0
  fi

  # A readable foreground process group settles the negative verdicts: only a
  # group that is nothing but shells is confidently agent-free.
  if [ "$fg_seen" -eq 1 ]; then
    if [ "$fg_other" -eq 0 ] && [ "$fg_shell" -eq 1 ]; then
      printf 'dead'
    else
      printf 'ambiguous'
    fi
    return 0
  fi

  case "$comm" in
    '') printf 'unreadable'; return 0 ;;
  esac
  case "$(fm_agent_process_classify_name "$comm")" in
    shell) printf 'dead' ;;
    *) printf 'ambiguous' ;;
  esac
}

fm_backend_tmux_window_panes() {
  local window panes
  window=$(fm_tmux_exact_target "$1") || return $?
  if panes=$(tmux list-panes -t "$window" -F '#{pane_id}' 2>&1); then
    printf '%s' "$panes"
  else
    fm_tmux_read_failure_status "$panes"
  fi
}

fm_backend_tmux_classify_observed_processes() {  # <tty-process-rows> <expected-harness> <canonical-home>
  local processes=$1 harness=$2 home=$3 pid pgid tpgid shell_seen=0
  local other_seen=0
  while read -r pid pgid tpgid _; do
    [ -n "$pid" ] || continue
    if [ -z "$tpgid" ] || [ "$pgid" != "$tpgid" ]; then
      other_seen=1
      continue
    fi
    case "$(fm_agent_process_state_at_home "$pid" "$harness" "$home")" in
      agent) printf 'alive'; return 0 ;;
      shell) shell_seen=1 ;;
      *) other_seen=1 ;;
    esac
  done <<< "$processes"
  if [ "$shell_seen" -eq 1 ] && [ "$other_seen" -eq 0 ]; then
    printf 'dead'
  else
    printf 'present'
  fi
}

fm_backend_tmux_observed_agent_state() {  # <target> [<expected-harness> <canonical-home>]
  local target=$1 harness=${2:-} home=${3:-} pane tty lookup_rc=0
  local verdict=present current_panes processes current_processes
  [[ "$target" = *:* ]] || { printf 'unverified'; return 0; }
  pane=$(fm_backend_tmux_window_panes "$target") || lookup_rc=$?
  case "$lookup_rc" in
    0) ;;
    1) printf 'missing'; return 0 ;;
    *) printf 'unverified'; return 0 ;;
  esac
  [ -n "$harness" ] && [[ "$pane" =~ ^%[0-9]+$ ]] || { printf 'present'; return 0; }
  if ! tty=$(tmux display-message -p -t "$pane" '#{pane_tty}' 2>&1); then
    case "$tty" in
      "can't find pane:"*) fm_tmux_exact_target "$target" >/dev/null || lookup_rc=$? ;;
      *) fm_tmux_read_failure_status "$tty" || lookup_rc=$? ;;
    esac
    case "$lookup_rc" in
      0) printf 'present' ;;
      1) printf 'missing' ;;
      *) printf 'unverified' ;;
    esac
    return 0
  fi
  processes=$(fm_backend_tmux_processes_on_tty "$tty") || processes=
  verdict=$(fm_backend_tmux_classify_observed_processes "$processes" "$harness" "$home")
  if [ "$verdict" != present ]; then
    if ! current_processes=$(fm_backend_tmux_processes_on_tty "$tty") \
      || [ "$(fm_backend_tmux_foreground_rows "$current_processes")" != "$(fm_backend_tmux_foreground_rows "$processes")" ] \
      || [ "$(fm_backend_tmux_classify_observed_processes "$current_processes" "$harness" "$home")" != "$verdict" ]; then
      verdict=present
    fi
  fi
  current_panes=$(fm_backend_tmux_window_panes "$target") || lookup_rc=$?
  case "$lookup_rc" in
    0) [ "$current_panes" = "$pane" ] || verdict=present ;;
    1) verdict=missing ;;
    *) verdict=unverified ;;
  esac
  printf '%s' "$verdict"
}

# Backward-compatible three-state view for callers that only need a yes/no
# agent verdict. The detailed state contract is owned by fm_backend_agent_state.
fm_backend_tmux_agent_alive() {  # <target>
  case "$(fm_backend_tmux_agent_state "$1")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}
