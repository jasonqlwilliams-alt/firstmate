#!/usr/bin/env bash
# fm-watcher-liveness-timer.sh - install, remove or show the systemd user timers
# behind bin/fm-watcher-liveness.sh and bin/fm-stop-log.py.
#
# Usage:
#   fm-watcher-liveness-timer.sh install --home <dir> [--stop-log-dir <dir>]
#   fm-watcher-liveness-timer.sh uninstall
#   fm-watcher-liveness-timer.sh status
#
# install    renders the unit files in bin/systemd/ into
#            ${XDG_CONFIG_HOME:-~/.config}/systemd/user and enables the
#            five-minute check and daily stop log. The log directory defaults
#            to data/ beside the installer's bin/. The stop log uses the Claude
#            configuration directory selected at install (CLAUDE_CONFIG_DIR or
#            ~/.claude by default). The units run the code in the checked
#            home's bin/, so that home must already have this feature.
# uninstall  disables both timers and removes every unit file install wrote.
# status     prints which units are installed and enabled. A user without
#            lingering only gets ticks while a login session exists.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
CHECK=fm-watcher-liveness
LOG=fm-stop-log

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail_usage() {
  printf 'fm-watcher-liveness-timer: %s\n' "$*" >&2
  exit 2
}

# Unit files give spaces, quotes, % and $ their own meaning, so a path that
# needs any of them is refused rather than escaped.
absolute_dir() {  # <label> <dir>
  local dir
  dir=$(cd "$2" 2>/dev/null && pwd -P) || fail_usage "$1 is not a directory"
  case "$dir" in
    *[!A-Za-z0-9/._-]*) fail_usage "$1 has a character a unit file cannot carry plainly" ;;
  esac
  printf '%s\n' "$dir"
}

render() {  # <unit> <home> <stop-log-dir> <claude-config-dir> <first-day>
  sed -e "s|@FM_HOME@|$2|g" -e "s|@STOP_LOG_DIR@|$3|g" \
    -e "s|@CLAUDE_CONFIG_DIR@|$4|g" -e "s|@FIRST_DAY@|$5|g" \
    "$SCRIPT_DIR/systemd/$1" > "$UNIT_DIR/$1"
}

install_units() {
  local home='' log_dir="$SCRIPT_DIR/../data" claude_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" name first_day
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --home) shift; home=${1:-} ;;
      --stop-log-dir) shift; log_dir=${1:-}; [ -n "$log_dir" ] || fail_usage "--stop-log-dir needs a directory" ;;
      *) fail_usage "unknown argument: $1" ;;
    esac
    [ "$#" -eq 0 ] || shift
  done
  [ -n "$home" ] || fail_usage "install needs --home"
  home=$(absolute_dir --home "$home")
  [ -d "$home/state" ] || fail_usage "--home has no state directory"
  if ! [ -x "$home/bin/fm-watcher-liveness.sh" ] || ! [ -x "$home/bin/fm-stop-log.py" ] ||
    ! [ -x "$home/bin/fm-watcher-liveness-probe.sh" ]; then
    fail_usage "--home does not have this feature yet; update it first"
  fi
  log_dir=$(absolute_dir --stop-log-dir "$log_dir")
  claude_dir=$(absolute_dir CLAUDE_CONFIG_DIR "$claude_dir")
  case "$log_dir/" in "$home/state/"*) fail_usage "--stop-log-dir must be outside the checked home's state" ;; esac
  "$home/bin/fm-watcher-liveness-probe.sh" "$home" --check-endpoint || true
  first_day=''
  if [ -f "$UNIT_DIR/$LOG.service" ]; then
    first_day=$(awk -v command="ExecStart=$home/bin/fm-stop-log.py --home $home --out-dir $log_dir --catch-up-from" '
      /^ExecStart=/ {
        if (++count == 1 && NF == 7 && $0 == command " " $NF) date = $NF
      }
      END { if (count == 1) print date }
    ' "$UNIT_DIR/$LOG.service")
  fi
  [[ "$first_day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || first_day=$(TZ=America/Los_Angeles date +%F)
  mkdir -p "$UNIT_DIR"
  for name in "$CHECK" "$LOG"; do
    render "$name.service" "$home" "$log_dir" "$claude_dir" "$first_day"
    render "$name.timer" "$home" "$log_dir" "$claude_dir" "$first_day"
  done
  systemctl --user daemon-reload
  for name in "$CHECK" "$LOG"; do
    systemctl --user enable --now "$name.timer"
    printf 'enabled: %s\n' "$UNIT_DIR/$name.timer"
  done
}

uninstall_units() {
  local name failed=0
  for name in "$CHECK" "$LOG"; do
    [ -e "$UNIT_DIR/$name.timer" ] || continue
    systemctl --user disable --now "$name.timer" || { failed=1; continue; }
    rm -f -- "${UNIT_DIR:?}/${name:?}.timer" "${UNIT_DIR:?}/${name:?}.service"
    printf 'removed: %s\n' "$UNIT_DIR/$name.timer"
  done
  systemctl --user daemon-reload
  return "$failed"
}

show_status() {
  local name home
  for name in "$CHECK" "$LOG"; do
    if [ -e "$UNIT_DIR/$name.timer" ]; then
      printf '%s: installed, %s, %s\n' "$name.timer" \
        "$(systemctl --user is-enabled "$name.timer" 2>/dev/null || true)" \
        "$(systemctl --user is-active "$name.timer" 2>/dev/null || true)"
    else
      printf '%s: not installed\n' "$name.timer"
    fi
  done
  if [ -f "$UNIT_DIR/$CHECK.service" ]; then
    home=$(awk '$2 == "--home" && $1 == "ExecStart=" $3 "/bin/fm-watcher-liveness.sh" { print $3 }' \
      "$UNIT_DIR/$CHECK.service")
    if [ -n "$home" ]; then
      "$home/bin/fm-watcher-liveness-probe.sh" "$home" --check-endpoint || true
    fi
  fi
  printf 'lingering: %s\n' \
    "$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null || printf unknown)"
}

command=${1:-}
[ "$#" -eq 0 ] || shift
case "$command" in
  install) install_units "$@" ;;
  uninstall|status)
    [ "$#" -eq 0 ] || fail_usage "$command takes no arguments"
    if [ "$command" = uninstall ]; then uninstall_units; else show_status; fi
    ;;
  -h|--help) usage ;;
  *) fail_usage "expected install, uninstall or status" ;;
esac
