#!/usr/bin/env bash

fm_home_summary_read() (  # <file> <expected-home> [durable] -> validated JSON
  local file=$1 home=$2 projection=${3:-} limit=${FM_SNAPSHOT_SECONDMATE_MAX_BYTES:-262144}
  case "$limit" in ''|*[!0-9]*|0) return 1 ;; esac
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  set -o pipefail
  LC_ALL=C head -c "$((limit + 1))" "$file" | jq -Rcse \
    --arg home "$home" --argjson limit "$limit" --arg projection "$projection" '
    def optional_count:
      . == null or (type == "number" and isfinite and . >= 0 and floor == .);
    def optional_text: . == null or type == "string";
    def inventory_id: type == "string" and length > 0;
    def optional_id_list: . == null or (type == "array" and all(.[]; inventory_id));
    def optional_age: . == null or (type == "number" and isfinite);
    select(utf8bytelength <= $limit)
    | fromjson
    | select(
      .schema == "fm-secondmate-home-summary.v1"
      and .hold_classifier_schema == "fm-captain-hold-buckets.v1"
      and .home == $home
      and (.generated | type) == "string"
      and (.generated_epoch | type) == "number" and .generated_epoch >= 0 and (.generated_epoch | floor) == .generated_epoch
      and (.valid | type) == "boolean" and (.state | type) == "string"
      and (.invalidity | type) == "object" and (.invalidity.ids | type) == "array"
      and (.active_children | type) == "array" and (.decisions_open | type) == "array"
      and (.holds | type) == "array" and (.queued | type) == "array"
      and (.landed | type) == "array" and (.endpoints | type) == "array"
      and (.counts | type) == "object" and (.omitted | type) == "array"
    )
    | select($projection != "durable" or (
      ([.counts.decisions_open, .counts.holds, .counts.queued, .counts.landed] | all(.[]; optional_count))
      and all(.omitted[]; type == "object" and (.surface | optional_text) and (.count | optional_count))
      and (.invalidity.kind | optional_text)
      and all(.decisions_open[]; type == "object"
        and (.id | inventory_id)
        and ([.key, .source, .verb, .summary, .reason, .hold_bucket, .hold_until] | all(.[]; optional_text))
        and (.hold_age_days | optional_age)
        and (.unresolved_blocker_ids | optional_id_list))
      and all(.queued[]; type == "object"
        and (.id | inventory_id)
        and ([.title, .hold_bucket, .hold_kind, .hold_reason, .blocked_reason,
              .hold_until, .hold_set, .since, .pr_url, .report_path] | all(.[]; optional_text))
        and (.hold_age_days | optional_age)
        and (.captain_actionable | . == null or type == "boolean")
        and (.unresolved_blocker_ids | optional_id_list)
        and (.blockers | . == null or (type == "array"
          and all(.[]; type == "object" and (.id | inventory_id) and (.title | optional_text)))))
      and all(.holds[]; type == "object" and (.id | inventory_id) and (.source | optional_text))
      and all(.landed[]; type == "object"
        and (.id | inventory_id)
        and ([.title, .kind, .hold_kind, .pr_url, .report_path, .local_note, .since] | all(.[]; optional_text))
        and (.completion | . == null or (type == "object" and ([.date, .verb] | all(.[]; optional_text)))))
    ))'
)
