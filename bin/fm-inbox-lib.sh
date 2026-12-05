#!/usr/bin/env bash

fm_inbox_wake_key() { printf 'inbox:%s' "$1"; }

fm_inbox_needs_wake_locked() {
  local inbox=$1 id=$2 queued=$3
  [ -f "$inbox/$id.note" ] && ! grep -qxF -- "$(fm_inbox_wake_key "$id")" <<< "$queued"
}

fm_inbox_append_wake_locked() {
  local id=$1
  shift
  fm_wake_append_locked check "$(fm_inbox_wake_key "$id")" "check: captain inbox note $id" "$@"
}
