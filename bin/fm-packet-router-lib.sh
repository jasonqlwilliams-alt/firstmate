#!/usr/bin/env bash
# Shared read of a home's Packet Router inbox setting.
# This file is sourced and has no side effects on source.
#
# config/packet-router-inbox is LOCAL and gitignored: its first non-comment,
# non-blank line names the absolute Packet Router inbox/new directory.
# An absent, empty, or unreadable file prints nothing. Callers treat anything
# that is not an absolute path as "no inbox configured" and no-op silently.

# Print the configured inbox setting for <config-dir>, or nothing.
fm_packet_router_inbox() {  # <config-dir>
  local path="$1/packet-router-inbox" line
  [ -r "$path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    printf '%s' "$line"
    return 0
  done < "$path"
}
