#!/usr/bin/env bash

fm_home_summary_covers_launch() {  # <spawn-gen>, reads validated ledger JSON on stdin
  [[ "$1" =~ ^s(0|[1-9][0-9]*)\.[0-9]+\.[0-9]+$ ]] || return 0
  jq -e --argjson launch_epoch "${BASH_REMATCH[1]}" \
    '.generated_epoch >= $launch_epoch' >/dev/null
}

fm_home_summary_read() (  # <file> <expected-home> [local] -> validated JSON
  local file=$1 home=$2 mode=${3:-} limit=${FM_SNAPSHOT_SECONDMATE_MAX_BYTES:-262144}
  local summary claimed resolved
  case "$limit" in ''|*[!0-9]*|0) return 1 ;; esac
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  set -o pipefail
  summary=$(LC_ALL=C head -c "$((limit + 1))" "$file" | jq -Rcse \
    --arg home "$home" --arg mode "$mode" --argjson limit "$limit" '
    select(utf8bytelength <= $limit)
    | fromjson
    | select(
      .schema == "fm-secondmate-home-summary.v1"
      and .hold_classifier_schema == "fm-captain-hold-buckets.v1"
      and (if $mode == "local" then
        (.home | strings | startswith("/") and (test("[[:cntrl:]]") | not))
      else .home == $home end)
      and (.generated | type) == "string"
      and (.generated_epoch | type) == "number" and .generated_epoch >= 0 and (.generated_epoch | floor) == .generated_epoch
      and (.valid | type) == "boolean" and (.state | type) == "string"
      and (.invalidity | type) == "object" and (.invalidity.ids | type) == "array"
      and (.active_children | type) == "array" and (.decisions_open | type) == "array"
      and (.holds | type) == "array" and (.queued | type) == "array"
      and (.landed | type) == "array" and (.endpoints | type) == "array"
      and (.counts | type) == "object" and (.omitted | type) == "array"
    )') || return 1
  if [ "$mode" = local ]; then
    claimed=$(jq -er '.home' <<< "$summary") || return 1
    resolved=$(cd -- "$claimed" 2>/dev/null && pwd -P) || return 1
    [ "$resolved" = "$home" ] || return 1
  fi
  printf '%s\n' "$summary"
)
