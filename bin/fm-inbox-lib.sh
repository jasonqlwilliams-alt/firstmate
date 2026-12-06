#!/usr/bin/env bash

fm_inbox_wake_key() { printf -v "$1" 'inbox:%s' "$2"; }

fm_inbox_needs_wake_locked() {
  local inbox=$1 id=$2 queued=$3 key mark age
  [ -f "$inbox/$id.note" ] || return 1
  fm_inbox_wake_key key "$id"
  case $'\n'"$queued"$'\n' in
    *$'\n'"$key"$'\n'*) return 1 ;;
  esac
  mark="$inbox/.rewake/$id"
  [ -f "$mark" ] || return 0
  age=$(fm_path_age "$mark")
  [ "$age" -lt 0 ] || [ "$age" -ge 300 ]
}

# fm_inbox_append_wake_locked <id> <wait|bounded|try> [retract]
# `retract` is for the watcher's re-wake sweep: the note stays pending and the
# next cycle retries, so a failed append must open no recovery episode.
fm_inbox_append_wake_locked() {
  local id=$1 lock_mode=$2 retract=${3:-} key last_byte separator=
  if [ -s "$FM_WAKE_QUEUE" ]; then
    last_byte=$(set -o pipefail; tail -c 1 -- "$FM_WAKE_QUEUE" | LC_ALL=C od -An -tu1) || return 1
    [ -n "$last_byte" ] || return 1
    [ "$last_byte" -eq 10 ] || separator=newline
  fi
  fm_inbox_wake_key key "$id"
  fm_wake_append_locked check "$key" "check: captain inbox note $id" "$lock_mode" "$separator" "$retract"
}
