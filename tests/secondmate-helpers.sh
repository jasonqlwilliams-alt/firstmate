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

# A fake tmux (window ops are logged to FM_FAKE_TMUX_LOG, list-windows returns
# FM_FAKE_TMUX_WINDOW, capture-pane echoes FM_FAKE_TMUX_CAPTURE or models
# FM_FAKE_TMUX_COMPOSER when set to an agent command) plus a fake
# treehouse (durable lease of FM_FAKE_TREEHOUSE_HOME, recording the lease holder
# to FM_FAKE_TREEHOUSE_LEASE_FILE; `return` removes the target and lease unless
# FM_FAKE_TREEHOUSE_RETURN_FAIL is set). Echoes the fakebin dir.
make_fake_tmux() {
  local dir=$1 fakebin capture
  fakebin=$(fm_fakebin "$dir")
  fm_test_track_task_tmps "$fakebin"
  capture="$dir/pane.txt"
  printf '❯\n' > "$capture"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
# Name and ID targets must address the same composer. Each fixture window
# contains one pane, numbered like its window.
pane_number() {
  local target=$1 id recorded n=0
  case "$target" in @*|%*) target=${target:1} ;; esac
  if [ -r "$0.windows" ]; then
    while read -r id recorded; do
      if [ "$target" = "${id#@}" ] || [ "$target" = "$recorded" ]; then
        printf '%s\n' "${id#@}"
        return
      fi
    done < "$0.windows"
  fi
  while IFS= read -r recorded; do
    [ -n "$recorded" ] || continue
    n=$((n + 1))
    case "$recorded" in *:*) ;; *) recorded="firstmate:$recorded" ;; esac
    if [ "$target" = "$n" ] || [ "$target" = "$recorded" ]; then printf '%s\n' "$n"; return; fi
  done <<< "${FM_FAKE_TMUX_WINDOW:-}"
  return 1
}
case "${1:-}" in
  -V) printf 'tmux 3.2\n'; exit 0 ;;
  has-session|new-session|new-window|send-keys|kill-window)
    printf '%s\n' "$*" >> "$FM_FAKE_TMUX_LOG"
    case "$1" in
      new-window) fm_fake_tmux_new_window "$0.windows" @100 "$@" ;;
      kill-window) rm -f "$0.windows" ;;
      send-keys)
        if [ -n "${FM_FAKE_TMUX_COMPOSER:-}" ]; then
          case "${4:-}" in
            -l|Enter)
              pane=$(pane_number "$3") || exit 1
              if [ "$4" = -l ]; then printf '%s\n' "$5" > "$0.pending.$pane"
              else rm -f "$0.pending.$pane"
              fi
              ;;
          esac
        fi
        ;;
    esac
    exit 0
    ;;
  if-shell)
    printf '%s\n' "$*" >> "$FM_FAKE_TMUX_LOG"
    [ -r "$0.close-windows" ] && [ "$#" = 7 ] && [ "$2 $3" = '-F -t' ] || exit 1
    window_id=${4#\$1:}
    [ "$4" = "\$1:$window_id" ] && [[ "$window_id" =~ ^@[0-9]+$ ]] || exit 1
    [[ "$5" == *'#{'* ]] \
      && [ "$6" = "kill-window -t '\$1:$window_id'" ] && [ "$7" = 'display-message -p changed' ] || exit 1
    printf 'guarded-close %s\n' "$window_id" >> "$FM_FAKE_TMUX_LOG"
    exit 0
    ;;
  list-windows)
    if [ -r "$0.close-windows" ] && [ "$#" = 5 ] && [ "$2 $3 $4" = '-t =firstmate: -F' ]; then
      count=$(awk 'END { print NR }' "$0.close-windows")
      while read -r name number; do
        if [[ "$5" == *"$name"* ]]; then
          printf '@%s:1:$1:%s:2147483647:%%%s:/dev/ttys%s:|%s\n' "$number" "$name" "$number" "$number" "$count"
        else
          printf -- '-|%s\n' "$count"
        fi
      done < "$0.close-windows"
      exit 0
    fi
    session=
    prev=
    for arg in "$@"; do
      if [ "$prev" = -t ]; then session=${arg#=}; session=${session%:}; break; fi
      prev=$arg
    done
    case "$*" in *window_id*) ids=1 ;; *) ids=0 ;; esac
    n=0
    while IFS= read -r recorded; do
      [ -n "$recorded" ] || continue
      n=$((n + 1))
      if [ -z "$session" ]; then
        printf '%s\n' "$recorded"
        continue
      fi
      case "$recorded" in
        "$session":*) name=${recorded#*:} ;;
        *:*) continue ;;
        *) name=$recorded ;;
      esac
      if [ "$ids" = 1 ]; then printf '@%s %s:%s\n' "$n" "$session" "$name"; else printf '%s\n' "$name"; fi
    done <<< "${FM_FAKE_TMUX_WINDOW:-}" | if [ "$ids" = 1 ]; then
      { cat; [ ! -f "$0.windows" ] || cat "$0.windows"; } | fm_fake_tmux_window_ids "$@"
    else
      cat
    fi
    exit 0
    ;;
  list-panes)
    pane=$(pane_number "${3:-}") || exit 1
    printf '%%%s\n' "$pane"
    exit 0
    ;;
  display-message)
    case "$*" in
      *'#{pane_id}'*) pane=$(pane_number "$4") || exit 1; printf '%%%s\n' "$pane" ;;
      *'#{pane_current_command}'*) printf '%s\n' "${FM_FAKE_TMUX_COMPOSER:-firstmate}" ;;
      *'#{cursor_y}'*)
        if [ -n "${FM_FAKE_TMUX_COMPOSER:-}" ]; then printf '1\n'; else printf '0\n'; fi
        ;;
      *) printf 'firstmate\n' ;;
    esac
    exit 0
    ;;
  capture-pane)
    printf '%s\n' "$*" >> "$FM_FAKE_TMUX_LOG"
    if [ -n "${FM_FAKE_TMUX_COMPOSER:-}" ]; then
      if [ "$2" = -e ]; then pane=$(pane_number "$5")
      else pane=$(pane_number "$4")
      fi || exit 1
      pending=
      [ ! -f "$0.pending.$pane" ] || pending=$(cat "$0.pending.$pane")
      printf '────────────────────────\n❯ %s\n────────────────────────\n' "$pending"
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
