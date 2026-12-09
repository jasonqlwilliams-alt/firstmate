#!/usr/bin/env bash
# tests/secondmate-helpers.sh - shared fixtures and mocks for the secondmate
# suites (fm-secondmate-lifecycle-e2e and fm-secondmate-safety).
#
# These mocks encode secondmate-lifecycle behavior (fake tmux that logs window
# ops, fake treehouse that leases/returns homes, fake no-mistakes that records
# init/doctor), so they live here rather than in the generic tests/lib.sh. The
# generic git/identity/meta primitives come from lib.sh, which this file pulls in.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Fake tmux and Treehouse for secondmate suites. Echoes the fakebin directory.
# The live window inventory starts from FM_FAKE_TMUX_WINDOW or the guarded-close
# fixture. Creates and closes update that inventory, and lists scope it by session.
# Set FM_FAKE_TMUX_COMPOSER to claude or codex to read each pane's draft via
# capture-pane -e. Without it, capture-pane reads FM_FAKE_TMUX_CAPTURE.
# FM_FAKE_TMUX_LOG records doorbell writes separately from Enter consuming a draft.
# Treehouse leases FM_FAKE_TREEHOUSE_HOME and records the lease holder in
# FM_FAKE_TREEHOUSE_LEASE_FILE. `return` removes the target and lease unless
# FM_FAKE_TREEHOUSE_RETURN_FAIL is set.
make_fake_tmux() {
  local dir=$1 fakebin capture
  fakebin=$(fm_fakebin "$dir")
  fm_test_track_task_tmps "$fakebin"
  capture="$dir/pane.txt"
  printf '❯\n' > "$capture"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
inventory="$0.windows"
log_tmux() {
  local line=$*
  printf '%s\n' "${line//$'\n'/\\n}" >> "$FM_FAKE_TMUX_LOG"
}
live_windows() {
  if [ -f "$inventory" ]; then
    cat "$inventory"
  elif [ -r "$0.close-windows" ]; then
    awk '{ print "@" $2, "firstmate:" $1 }' "$0.close-windows"
  else
    awk 'NF { print "@" ++n, ($0 ~ /:/ ? $0 : "firstmate:" $0) }' <<< "${FM_FAKE_TMUX_WINDOW:-}"
  fi
}
pane_row() {
  local target=$1 id recorded
  while read -r id recorded; do
    if [ "$target" = "$id" ] || [ "$target" = "%${id#@}" ] || [ "$target" = "$recorded" ]; then
      printf '%s %s\n' "$id" "$recorded"
      return
    fi
  done < <(live_windows)
  return 1
}
close_snapshot() {
  local id=$1 name=$2
  printf '%s:1:$1:%s:2147483647:%%%s:/dev/ttys%s:' "$id" "$name" "${id#@}" "${id#@}"
}
close_window() {
  local id=$1
  live_windows | awk -v id="$id" '$1 != id' > "$inventory.remaining" &&
    mv "$inventory.remaining" "$inventory" &&
    rm -f "$0.pending.$id"
}
case "${1:-}" in
  -V) printf 'tmux 3.2\n'; exit 0 ;;
  has-session|new-session|new-window|send-keys|kill-window)
    if [ "$1" = send-keys ]; then
      writes=$(printf '%s\n' "${@:2}" | grep -cF 'Firstmate instruction waiting:' || true)
      if [ "$writes" -gt 0 ]; then
        target=-
        if [ "${2:-}" = -t ]; then target=${3:--}; fi
        log_tmux doorbell-write "$target" "$writes"
      fi
    fi
    log_tmux "$@"
    case "$1" in
      new-window)
        next_id=100
        if [ -f "$0.next-window" ]; then read -r next_id < "$0.next-window"; fi
        printf '%s\n' "$((next_id + 1))" > "$0.next-window"
        if [ ! -f "$inventory" ]; then live_windows > "$inventory.initial" && mv "$inventory.initial" "$inventory"; fi
        fm_fake_tmux_new_window "$inventory" "@$next_id" "$@" || exit 1
        ;;
      kill-window)
        row=$(pane_row "$3") || exit 1
        close_window "${row%% *}" || exit 1
        ;;
      send-keys)
        if [ -n "${FM_FAKE_TMUX_COMPOSER:-}" ]; then
          case "${4:-}" in
            -l|Enter)
              row=$(pane_row "$3") || exit 1
              pending="$0.pending.${row%% *}"
              if [ "$4" = -l ]; then
                [ "$#" -eq 5 ] || exit 1
                printf '%s' "$5" >> "$pending"
              elif [ -s "$pending" ]; then
                log_tmux submitted "${row#* }" "$(cat "$pending")"
                rm -f "$pending"
              fi
              ;;
          esac
        fi
        ;;
    esac
    exit 0
    ;;
  if-shell)
    log_tmux "$@"
    [ "$#" = 7 ] && [ "$2 $3" = '-F -t' ] || exit 1
    window_id=${4#\$1:}
    [ "$4" = "\$1:$window_id" ] && [[ "$window_id" =~ ^@[0-9]+$ ]] || exit 1
    row=$(pane_row "$window_id") || exit 1
    if [[ "$5" == *"$(close_snapshot "$window_id" "${row#*:}")"* ]] &&
      [ "$6" = "kill-window -t '$4'" ] && [ "$7" = 'display-message -p changed' ]; then
      close_window "$window_id" || exit 1
      log_tmux guarded-close "$window_id"
    else
      printf '%s\n' changed
    fi
    exit 0
    ;;
  list-windows)
    windows=$(live_windows | fm_fake_tmux_scope_windows "$@")
    [ -n "$windows" ] || exit 0
    case "${*: -1}" in
      '#{window_id}') fm_fake_tmux_window_ids "$@" <<< "$windows" ;;
      '#{window_name}') cut -d: -f2- <<< "$windows" ;;
      *'#{E:session_windows}'*)
        count=$(printf '%s\n' "$windows" | wc -l | tr -d '[:space:]')
        while read -r id target; do
          name=${target#*:}
          if [[ "${*: -1}" == *"#{==:#{window_name},$name}"* ]]; then
            close_snapshot "$id" "$name"
          else
            printf -- '-'
          fi
          printf '|%s\n' "$count"
        done <<< "$windows"
        ;;
      *) awk '{ print $2 }' <<< "$windows" ;;
    esac
    exit 0
    ;;
  list-panes)
    row=$(pane_row "${3:-}") || exit 1
    id=${row%% *}
    printf '%%%s\n' "${id#@}"
    exit 0
    ;;
  display-message)
    case "$*" in
      *'#{pane_id}'*)
        row=$(pane_row "$4") || exit 1
        id=${row%% *}
        printf '%%%s\n' "${id#@}"
        ;;
      *'#{pane_current_command}'*) printf '%s\n' "${FM_FAKE_TMUX_COMPOSER:-firstmate}" ;;
      *'#{cursor_y}'*)
        if [ -n "${FM_FAKE_TMUX_COMPOSER:-}" ]; then printf '1\n'; else printf '0\n'; fi
        ;;
      *) printf 'firstmate\n' ;;
    esac
    exit 0
    ;;
  capture-pane)
    log_tmux "$@"
    if [ -n "${FM_FAKE_TMUX_COMPOSER:-}" ]; then
      [ "$2" = -e ] || exit 1
      row=$(pane_row "$5") || exit 1
      pending=
      [ ! -f "$0.pending.${row%% *}" ] || pending=$(cat "$0.pending.${row%% *}")
      prompt=❯
      [ "$FM_FAKE_TMUX_COMPOSER" != codex ] || prompt=›
      printf '────────────────────────\n%s %s\n────────────────────────\n' "$prompt" "$pending"
    else
      cat "$FM_FAKE_TMUX_CAPTURE"
    fi
    exit 0
    ;;
esac
exit 1
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
printf 'treehouse %s\n' "$*" >> "${FM_FAKE_TMUX_LOG:-/dev/null}"
case "${1:-}" in
  get)
    # Durable lease: print only the worktree path to stdout (banners to stderr),
    # and record the lease holder so tests can assert it is set and later cleared.
    shift
    holder=
    while [ $# -gt 0 ]; do
      case "$1" in
        --lease) ;;
        --lease-holder) shift; holder=${1:-} ;;
        --lease-holder=*) holder=${1#--lease-holder=} ;;
      esac
      shift
    done
    if [ -n "${FM_FAKE_TREEHOUSE_HOME:-}" ]; then
      mkdir -p "$FM_FAKE_TREEHOUSE_HOME"
      [ -n "${FM_FAKE_TREEHOUSE_LEASE_FILE:-}" ] && printf '%s\n' "$holder" > "$FM_FAKE_TREEHOUSE_LEASE_FILE"
      printf 'leased worktree for %s\n' "${holder:-unknown}" >&2
      printf '%s\n' "$FM_FAKE_TREEHOUSE_HOME"
    fi
    exit 0
    ;;
  return)
    shift
    target=
    while [ $# -gt 0 ]; do
      case "$1" in
        --force) ;;
        *) target=$1 ;;
      esac
      shift
    done
    [ -z "${FM_FAKE_TREEHOUSE_RETURN_FAIL:-}" ] || exit 17
    [ -n "${FM_FAKE_TREEHOUSE_LEASE_FILE:-}" ] && rm -f "$FM_FAKE_TREEHOUSE_LEASE_FILE"
    [ -n "$target" ] && rm -rf -- "$target"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  chmod +x "$fakebin/treehouse"
  : > "$dir/tmux.log"
  printf '%s\n' "$fakebin"
}

assert_tmux_doorbells() {  # <log> <window> <writes> <submissions> <message>
  awk -v window="$2" -v writes="$3" -v submissions="$4" '
    /^doorbell-write / {
      typed += $3
      if ($2 != window) bad = 1
    }
    /^submitted / {
      submitted++
      if (index($0, "submitted " window " : Firstmate instruction waiting:") != 1) bad = 1
    }
    END { exit (bad || typed + 0 != writes || submitted + 0 != submissions) }
  ' "$1" || fail "$5"
}

# A fake no-mistakes that touches .no-mistakes-init / .no-mistakes-doctor markers.
make_fake_no_mistakes() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-}" in
  init) touch .no-mistakes-init ;;
  doctor) touch .no-mistakes-doctor ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' "$fakebin"
}

# A fake no-mistakes that records each "<pwd>\t<verb>" call to
# FM_FAKE_NO_MISTAKES_LOG and fails for the project named FM_FAKE_NO_MISTAKES_FAIL_PROJECT.
make_recording_no_mistakes() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\t%s\n' "$PWD" "${1:-}" >> "$FM_FAKE_NO_MISTAKES_LOG"
if [ "$(basename "$PWD")" = "${FM_FAKE_NO_MISTAKES_FAIL_PROJECT:-}" ]; then
  exit 1
fi
case "${1:-}" in
  init) touch .no-mistakes-init ;;
  doctor) touch .no-mistakes-doctor ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' "$fakebin"
}

# Make a directory look like a minimal firstmate home (AGENTS.md + bin/).
mark_firstmate_home() {
  local home=$1
  mkdir -p "$home/bin"
  printf '# Firstmate\n' > "$home/AGENTS.md"
}

# A firstmate home that is also a real git repo (so it can host detached
# worktrees for teardown/lease tests).
make_firstmate_git_root() {
  local home=$1
  mkdir -p "$home/bin"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  cat > "$home/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$home/bin/fm-guard.sh"
  git -C "$home" init -q
  git -C "$home" add AGENTS.md bin/fm-guard.sh
  git -C "$home" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
}

# Scaffold a filled secondmate charter brief under <home>/data/<id>/brief.md.
# Args: home id charter [project...]
scaffold_secondmate_charter() {
  local home=$1 id=$2 charter=$3
  shift 3
  FM_HOME="$home" FM_SECONDMATE_CHARTER="$charter" "$ROOT/bin/fm-brief.sh" "$id" --secondmate "$@" >/dev/null
}

# Make a directory look like a genuine seeded secondmate home (for handoff tests).
seed_secondmate_home_marker() {
  local home=$1 id=$2
  mark_firstmate_home "$home"
  mkdir -p "$home/data"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
}

# Wait up to <limit> 0.1s ticks while <pid> stays alive. Returns 1 if it dies.
wait_live() {
  local pid=$1 limit=${2:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 0
}
