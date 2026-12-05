#!/usr/bin/env bash
# Behavior tests for the shipped bearings board renderer
# (.agents/skills/bearings/assets/board-template.html), exercised through a real
# `fm-bearings-board.sh build` and then executed under the minimal DOM shim in
# tests/assets/board-render-harness.mjs. The assertions are on what the page
# renders - row badges, the explanation a badge opens, the stat strip, the
# empty state - never on the template's source text.
# Fixture subshells intentionally export separate homes and tool paths.
# shellcheck disable=SC2030,SC2031
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board-render)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }
fm_test_prepend_lavish_fixture "$TMP_ROOT/lavish-codec" || fail "could not set up the Lavish codec fixture"

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # A build starts a listener for the board it publishes. Registered with
  # tests/lib.sh, not with a shell array: make_home runs inside a command
  # substitution, where an array append never reaches the caller.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data"
  fakebin=$(fm_fakebin "$home")
  # The build proves the board session is live before it arms anything, so the
  # stub reports the opened shape the real lavish-axi emits. This suite is about
  # what the template renders, not about session liveness, which
  # tests/fm-bearings-board.test.sh owns.
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.61\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1/session/render",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    # Bounded, so a listener that escapes its test stops on its own.
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

# Build the board from <underway-json> plus <charted-json> and return what the
# renderer produced.
render_board() {  # <home> <underway-json> <charted-json> [charted_more] [charted_warning_more] [landed-json] [agents-json]
  local home=$1 underway=$2 charted=$3 more=${4:-0} warning_more=${5:-0} landed=${6:-'[]'} data="$1/payload.json"
  local agents=${7:-null}
  jq -n --argjson underway "$underway" --argjson charted "$charted" --argjson landed "$landed" --argjson agents "$agents" \
    --argjson more "$more" --argjson warning_more "$warning_more" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, captains_call:[], underway:$underway, landed:$landed,
    charted:$charted, charted_more:$more, charted_warning_more:$warning_more}
    | if $agents == null then . else .continuum_agents = $agents end' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  node "$HARNESS" "$home/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Build the board from <charted-json> alone and return what the renderer produced.
render() {  # <home> <charted-json> [charted_more] [charted_warning_more]
  render_board "$1" '[]' "$2" "${3:-0}" "${4:-0}"
}

charted_next_count() {  # <render-json>
  printf '%s' "$1" | jq -r '.stats[] | select(.label == "charted next") | .n'
}

test_a_warning_row_reads_as_a_repair_not_as_queued_work() {
  local home out
  home=$(make_home warning-badge)
  out=$(render "$home" '[
    {"id":"real-queued","repo":"sample","title":"Queued work","reason":"blocked on the cutover","dispatchable":false},
    {"id":"main-inventory","repo":"sample","title":"Main inventory integrity","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    (.charted | length) == 2
      and (.charted[0] | .title == "Queued work"
        and [.badges[] | .text] == ["waiting"] and .pickable == false)
      and (.charted[1] | .title == "Main inventory integrity"
        and [.badges[] | .text] == ["needs repair"]
        and [.badges[] | .tone] == ["danger"]
        and .pickable == false
        and (.detail | test("not work, and there is nothing here to start"))
        and (.detail | test("ready|start it|dispatch"; "i") | not))
  ' >/dev/null || fail "a warning row did not read differently from queued work: $out"
  pass "a warning row badges needs repair and explains itself as a notice, not startable work"
}

test_warnings_are_excluded_from_the_charted_next_count() {
  local home out
  home=$(make_home warning-count)
  out=$(render "$home" '[
    {"id":"queued-one","repo":"sample","title":"One","reason":"gated","dispatchable":true},
    {"id":"warn-one","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"},
    {"id":"warn-two","repo":"sample","title":"Inventory mismatch","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 1 ] \
    || fail "the charted next tally counted alarms as queued work: $out"
  printf '%s' "$out" | jq -e '(.charted | length) == 3' >/dev/null \
    || fail "excluding warnings from the count also dropped their rows: $out"
  pass "the charted next count counts queued work only, and still renders warnings"
}

test_a_board_of_only_warnings_still_reports_nothing_queued() {
  local home out
  home=$(make_home warning-only)
  out=$(render "$home" '[
    {"id":"warn-only","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "a warning-only board claimed queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.charted | length) == 1
  ' >/dev/null || fail "a warning-only board hid the warning or the empty state: $out"
  pass "a warning-only board reports nothing queued and still shows the warning"
}

test_omitted_warnings_never_count_as_more_queued() {
  local home out
  home=$(make_home warning-more)
  out=$(render "$home" '[
    {"id":"warn-visible","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]' 0 1)
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "an omitted warning was counted as queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.more == ["+1 more repair warning was left out when this board was built"])
      and ([.more[] | select(test("more queued"))] | length) == 0
  ' >/dev/null || fail "an omitted warning was labeled as more queued: $out"
  pass "omitted warnings remain separate from omitted queued work"
}

test_an_omitted_kind_keeps_the_existing_queued_rendering() {
  local home out
  home=$(make_home default-kind)
  out=$(render "$home" '[
    {"id":"with-reason","repo":"sample","title":"With reason","reason":"blocked on prep","dispatchable":true},
    {"id":"no-reason","repo":"sample","title":"No reason","reason":"","dispatchable":true}
  ]' 2)
  [ "$(charted_next_count "$out")" = 4 ] \
    || fail "an omitted kind changed the charted next tally: $out"
  printf '%s' "$out" | jq -e '
    ([.charted[0].badges[] | .text] == ["waiting"])
      and ([.charted[1].badges[] | .text] == ["ready"])
      and ([.charted[] | .pickable] == [true, true])
  ' >/dev/null || fail "an omitted kind changed how queued work reads: $out"
  pass "an omitted kind renders as queued work, waiting or ready by its reason"
}

test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status() {
  local home out
  home=$(make_home underway-name)
  out=$(render_board "$home" '[
    {"id":"fm-board-name-r1","repo":"firstmate","name":"Show task names on the board",
     "state":"working","kind":"ship","doing":"no-mistakes: review round 2"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "Show task names on the board"
          and (.sub | test("no-mistakes: review round 2"))
          and (.sub | test("ship")) and (.sub | test("firstmate"))
          and [.badges[] | .text] == ["working"])
  ' >/dev/null || fail "an underway row did not lead with the task name: $out"
  pass "an underway row leads with the task name and still reports its run status"
}

test_an_underway_identifier_label_is_not_replaced_by_run_status() {
  local home out
  home=$(make_home underway-identifier)
  out=$(render_board "$home" '[
    {"id":"mate/child-1","repo":null,"name":"mate/child-1",
     "state":"working","kind":"secondmate","doing":"fixing the failing check"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "mate/child-1"
          and (.sub | startswith("fixing the failing check · "))
          and (.title != "fixing the failing check"))
  ' >/dev/null || fail "an identifier-labelled underway row rendered as status-only: $out"
  pass "an underway identifier label is not replaced by run status"
}

test_charted_next_reads_newest_filed_first() {
  local home out
  home=$(make_home charted-order)
  out=$(render_board "$home" '[]' '[
    {"id":"oldest","repo":"sample","title":"Filed in June","reason":"queued","dispatchable":true,"filed":"2026-06-01"},
    {"id":"newest","repo":"sample","title":"Filed in August","reason":"queued","dispatchable":true,"filed":"2026-08-14T09:30:00Z"},
    {"id":"middle","repo":"sample","title":"Filed in July","reason":"queued","dispatchable":true,"filed":"2026-07-22"}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Filed in August", "Filed in July", "Filed in June"]
      and all(.charted[]; .tier == null and .forms == 0)
      and .sort == null and .requests == []
  ' >/dev/null || fail "charted next was not ordered newest filed first: $out"
  pass "charted next renders the most recently filed work first"
}

test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order() {
  local home out
  home=$(make_home charted-undated)
  out=$(render_board "$home" '[]' '[
    {"id":"undated-first","repo":"sample","title":"Undated one","reason":"queued","dispatchable":true},
    {"id":"dated","repo":"sample","title":"Dated","reason":"queued","dispatchable":true,"filed":"2026-07-22"},
    {"id":"undated-second","repo":"sample","title":"Undated two","reason":"queued","dispatchable":true,"filed":null}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Dated", "Undated one", "Undated two"]
  ' >/dev/null || fail "undated charted rows did not keep a stable trailing order: $out"
  pass "charted rows with no filed date follow the dated rows in payload order"
}

test_charted_next_sorts_four_labeled_tiers_and_keeps_warnings_unranked() {
  local home rows out
  home=$(make_home charted-tiers)
  rows=$(jq -nc '[
    {title:"Active dated hold",tier:2,filed:"2026-07-20",reason:"until 2026-08-27",owner:"(main)"},
    {title:"Warning",kind:"warning",filed:"2026-08-26"},
    {title:"Active aged hold",tier:4,filed:"2026-07-01",reason:"held 56d",owner:"(main)"},
    {title:"Urgent",tier:1},
    {title:"Active blocked hold",tier:3,filed:"2026-08-20",reason:"blocked-by prep",owner:"mate-one"},
    {title:"Newer urgent item",tier:2,filed:"2026-07-25"}
  ] | to_entries | map({id:("item-" + (.key|tostring)),repo:"test",reason:"",dispatchable:false} + .value)')
  out=$(render_board "$home" '[]' "$rows" 0 0 '[]' '[]')
  printf '%s' "$out" | jq -e '
    [.charted[].title] == ["Urgent","Newer urgent item","Active dated hold","Active blocked hold","Active aged hold","Warning"]
    and [.charted[].tier.tone] == ["tier-1","tier-2","tier-2","tier-3","tier-4",null]
    and [.charted[].tier.text] == [
      "Tier 1 · Urgent","Tier 2 · Time-sensitive","Tier 2 · Time-sensitive","Tier 3 · Current","Tier 4 · Backlog",null]
    and .sort.selected == "tier"
    and [.sort.byFiled[].title] == ["Active blocked hold","Newer urgent item","Active dated hold","Active aged hold","Urgent","Warning"]
    and [.sort.byTier[].title] == [.charted[].title]
    and all(.charted[]; .forms == 0 and .opens)
  ' >/dev/null || fail "the Charted Next sorter did not preserve ranks, dates, or disclosures: $out"
  pass "Charted Next ranks active holds with queued work in both sort modes"
}

test_charted_next_disables_new_assignments_and_preserves_retained_requests() {
  local home board out capture adapter assignments answers format view
  home=$(make_home charted-agent)
  board="$home/.lavish/bearings-board.html"
  mkdir -p "${board%/*}"
  printf '%s\n' '<button>Queue assignment</button>' > "$board"
  printf '%s\n' "$board" > "$home/lavish-open"
  adapter="$ROOT/bin/fm-procevent-lavish.sh"
  capture="$home/captured-result"
  out=$(render_board "$home" '[]' '[
    {"id":"gated-one","repo":"sample","title":"Gated one","reason":"blocked by prep","tier":1,"dispatchable":false,"owner":"mate-one","assignment_eligible":true},
    {"id":"gated-two","repo":"sample","title":"Gated two","reason":"blocked by prep","tier":2,"dispatchable":false,"owner":"(main)","assignment_eligible":true},
    {"id":"active-hold","repo":"sample","title":"Active hold","reason":"until 2026-09-02","tier":2,"dispatchable":false,"owner":"(main)","assignment_eligible":false},
    {"id":"ready","repo":"sample","title":"Ready","reason":"ready to start","tier":3,"dispatchable":true,"owner":"(main)"},
    {"id":"waiting","repo":"sample","title":"Waiting","reason":"blocked by prep","tier":4,"dispatchable":false},
    {"id":"warning","repo":null,"title":"Warning","reason":"home unavailable","dispatchable":false,"kind":"warning"}
  ]' 0 0 '[]' '["spur","eleusis"]')
  printf '%s' "$out" | jq -e '
    .charted as $rows
    | all($rows[]; .forms == 0)
      and ($rows[0].pickable | not)
      and $rows[3].pickable
      and .requests == []
  ' >/dev/null || fail "the rebuilt open board exposed a helper picker while routing is disabled: $out"

  fm_test_require_lavish_codec "Bearings assignment capture decoding" || return 0
  # Lavish poll uses an expanded TOON array for prompts with a layout target.
  for format in tabular expanded; do
    jq -n --arg format "$format" -r '
      {tag:"choice",text:"Gated one → eleusis",prompt:"Request help",
        data:{schema:"fm-bearings-assignment.v1",question:"gated-one",owner:"mate-one",agent:"eleusis"}}
      as $request
      | [($request | .data.agent = "spur"),$request,$request,
        ($request | .data.owner = "(main)" | .data.agent = "spur"),
        {tag:"choice",text:"Ordinary answer",prompt:"Answer",data:{
          schema:"fm-bearings-answer.v1",question:$request.data.question,selection:"yes",note:""}},
        {tag:"choice",text:"Reconcile",prompt:"Reconcile",data:{
          schema:"fm-bearings-answer.v1",question:"recheck",selection:"reconcile",note:"still open"}},
        ($request | .data.owner = null),
        ($request | .data.owner = "  "),
        ($request | del(.data.owner)),
        ($request | .data.agent = "invalid/agent"),
        ($request | .data.agent = 42),
        ($request | .tag = "message" | .data.agent = "spur")]
      | map(.prompt += ("\n\nContext data:\n" + (.data | tojson)))
      | "session:\n  status: feedback",
        (if $format == "tabular" then
          "prompts[\(length)]{uid,prompt,selector,tag,text}:",
          (.[] | "  " + (["request",.prompt,"form",.tag,.text] | map(@json) | join(",")))
        else
          "prompts[\(length + 1)]:",
          (.[] | "  - uid: request\n    prompt: \(.prompt | @json)\n    selector: form\n    tag: \(.tag)\n    text: \(.text | @json)"),
          "  - uid: layout\n    target:\n      tag: choice\n      warnings[1]{id,selector}:\n        fix-1,body\n    selector: body\n    tag: layout-warnings\n    text: Layout fix\n    prompt: Fix the overflow."
        end),
        "next_step: Review the feedback"
    ' > "$capture"
    assignments=$("$adapter" assignments "$capture") || fail "assignment capture could not be read"
    printf '%s\n' "$assignments" | jq -se '
      . == [{question:"gated-one",owner:"mate-one",agent:"spur"},
        {question:"gated-one",owner:"mate-one",agent:"eleusis"},
        {question:"gated-one",owner:"mate-one",agent:"eleusis"},
        {question:"gated-one",owner:"(main)",agent:"spur"}]
    ' >/dev/null || fail "$format assignment projection returned unexpected requests: $assignments"
    answers=$("$adapter" answers "$capture") || fail "ordinary capture could not be read"
    [ "$answers" = $'gated-one\tyes\tOrdinary answer' ] ||
      fail "$format assignment entered the keyed-answer intake: $answers"
    [ "$("$adapter" reconciles "$capture")" = $'recheck\tstill open' ] ||
      fail "$format reconciliation did not isolate its own choice"
    view=$("$adapter" read "$capture") || fail "$format capture could not be presented"
    assert_contains "$view" "complete: yes" "$format presentation lost a prompt"
    if [ "$format" = expanded ]; then
      assert_contains "$view" $'element_uid: layout\nelement_selector: body\ntag: layout-warnings' "nested target obscured the layout prompt"
      assert_contains "$view" "| Fix the overflow." "layout instructions were lost"
    fi
  done
  pass "the board omits the picker and both Lavish formats retain prior requests outside the hold intakes"
}

stub_lavish_capture_poll() {
  local fakebin
  fakebin=$(fm_fakebin "$FM_HOME")
  fm_test_attach_lavish_codec "$fakebin" || fail "could not attach the Lavish codec"
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
[ "$1" = poll ] || exit 1
if [ -n "${FM_TEST_REFRESH_BOARD:-}" ]; then
  mv -f -- "$FM_TEST_REFRESH_BOARD.next" "$FM_TEST_REFRESH_BOARD" || exit 1
fi
cat "$FM_TEST_BOARD_RESPONSE"
SH
  chmod +x "$fakebin/lavish-axi"
  export PATH="$fakebin:$PATH"
}

test_charted_helper_wake_requires_explicit_resolution() (
  fm_test_require_lavish_codec "Bearings helper wake acknowledgement" || return 0
  export FM_HOME="$TMP_ROOT/helper-wake" FM_STATE_OVERRIDE="$TMP_ROOT/helper-wake/state"
  export FM_PROCEVENT_CLAIM_ROOT="$FM_HOME/procevent-claims"
  local board sid capture result output other_artifact other_sid other_capture digest limit rc=0
  local runner="$ROOT/bin/fm-procevent.sh" adapter="$ROOT/bin/fm-procevent-lavish.sh"
  fm_test_track_procevent_home "$FM_HOME" "$FM_PROCEVENT_CLAIM_ROOT"
  mkdir -p "$FM_HOME/board-artifacts" "$FM_STATE_OVERRIDE"
  ln -s "$FM_HOME/board-artifacts" "$FM_HOME/.lavish"
  board=$("$BOARD" path) || fail "could not locate the canonical board"
  cp "$ROOT/.agents/skills/bearings/assets/board-template.html" "$board"
  sid=$("$adapter" source-id "$board") || fail "could not identify the canonical board source"
  capture="$FM_HOME/poll-response"
  export FM_TEST_BOARD_RESPONSE="$capture"
  stub_lavish_capture_poll
  cat > "$capture" <<'EOF'
session:
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  1,"Request help\n\nContext data:\n{\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"export-check\",\"owner\":\"(main)\",\"agent\":\"rakazo\"}",form,choice,"Confirm export prerequisite → rakazo"
next_step: Review the feedback
EOF
  "$adapter" arm "$board" >/dev/null || fail "could not arm the assignment-capable board"
  "$runner" start "$sid" >/dev/null || fail "could not capture the helper selection"
  result="$FM_STATE_OVERRIDE/procevent-inbox/$sid.1.result"
  assert_equals lavish "$(cat "${result%.result}.adapter")" "the new capture should carry only generic Lavish ownership"
  output=$("$adapter" read "$result") || fail "could not read the captured result"
  assert_contains "$output" "complete: yes" "the helper capture should be complete"
  output=$("$adapter" assignments "$result") || fail "could not decode the helper request"
  printf '%s\n' "$output" | jq -se '. == [{question:"export-check",owner:"(main)",agent:"rakazo"}]' >/dev/null ||
    fail "the captured result did not contain the expected helper request"

  output=$("$runner" handled "$sid" 1 2>&1) || rc=$?
  assert_equals 1 "$rc" "plain acknowledgement retired a pending helper request: $output"
  assert_absent "${result%.result}.handled" "the pending helper wake was marked handled"
  assert_contains "$output" "trusted chat" "the refused acknowledgement did not direct the supervisor to confirmation"
  printf '%s\n' "$output" | jq -Rse '
    split("\n") | map(fromjson?) | . == [{question:"export-check",owner:"(main)",agent:"rakazo"}]
  ' >/dev/null || fail "the refused acknowledgement did not surface the decoded helper request"

  rc=0
  output=$("$runner" handled "$sid" 1 --assignments-resolved 2>&1) || rc=$?
  assert_equals 2 "$rc" "the handled command still accepted the obsolete flag: $output"
  assert_absent "${result%.result}.handled" "the legacy flag created a handled marker"

  rc=0
  output=$(bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    fm_procevent_mark_handled "$2" "$3" 1
  ' _ "$ROOT" "$FM_STATE_OVERRIDE" "$sid" 2>&1) || rc=$?
  assert_equals 2 "$rc" "the shared marker writer bypassed protected resolution: $output"
  assert_absent "${result%.result}.handled" "the shared marker writer acknowledged the assignment"

  : > "${result%.result}.handled"
  rc=0
  output=$("$runner" handled "$sid" 1 2>&1) || rc=$?
  assert_equals 1 "$rc" "a legacy marker bypassed protected resolution: $output"
  printf 'lavish\nbad-metadata\n' > "${result%.result}.adapter"
  rc=0
  output=$("$runner" handled "$sid" 1 2>&1) || rc=$?
  assert_equals 1 "$rc" "a broken adapter sidecar bypassed protected resolution: $output"
  assert_contains "$output" "cannot verify" "a broken adapter sidecar had no refusal reason"
  printf 'lavish\nassignments=v1\n' > "${result%.result}.adapter"
  rm -f -- "${result%/*}/.pending/$sid.1" "${result%/*}/.pending/.ready-v1"
  output=$("$runner" list)
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]1$" ||
    fail "the pending workset omitted the legacy marker: $output"
  assert_equals "sweep preflight: ready" "$("$runner" sweep-home --preflight)" \
    "pending Bearings feedback blocked home retirement"
  printf 'malformed extension record\n' > "${result%.result}.extension"
  chmod 600 "${result%.result}.extension"
  printf -v digest 'sha256:%064d' 0
  assert_equals "binding retirement preflight: ready" "$("$runner" binding-retirement-preflight "$digest")" \
    "extension retirement inspected the ownership record of a marked result"
  rm -- "${result%.result}.extension"

  cat > "$capture" <<'EOF'
session:
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  1,"Ordinary feedback",form,message,Comment
EOF
  limit=$(wc -c < "$capture" | tr -d '[:space:]')
  printf 'next_step: Review the feedback\n' >> "$capture"
  FM_PROCEVENT_MAX_OUTPUT_BYTES="$limit" "$runner" start "$sid" >/dev/null ||
    fail "could not capture ordinary board feedback with a clipped footer"
  rc=0
  output=$("$adapter" read "$FM_STATE_OVERRIDE/procevent-inbox/$sid.2.result") || rc=$?
  assert_equals 3 "$rc" "the ordinary capture footer should be incomplete: $output"
  assert_equals "handled: $sid 2" "$("$runner" handled "$sid" 2)" "a complete ordinary prompt block needs no footer"
  assert_equals "already-handled: $sid 2" "$("$runner" handled "$sid" 2)" "ordinary acknowledgement was not idempotent"
  cat > "$capture" <<'EOF'
session:
  status: feedback
prompts[2]{uid,prompt,selector,tag,text}:
  1,"Request help\n\nContext data:\n{\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"export-check\",\"owner\":\"(main)\",\"agent\":\"rakazo\"}",form,choice,Send help
  2,"Context data: {\"question\":\"other-choice\",\"answer\":\"go\"}",form,choice,Other action
next_step: Review the feedback
EOF
  "$runner" start "$sid" >/dev/null || fail "could not capture mixed board feedback"
  result="$FM_STATE_OVERRIDE/procevent-inbox/$sid.3.result"
  output=$("$adapter" answers "$result") || fail "the mixed capture lost its separate choice"
  assert_contains "$output" "other-choice" "the mixed capture lost its separate action"
  rc=0
  output=$("$runner" handled "$sid" 3 2>&1) || rc=$?
  assert_equals 1 "$rc" "mixed feedback bypassed the assignment check: $output"
  assert_absent "${result%.result}.handled" "mixed feedback gained a marker before its assignment outcome"

  other_artifact="$FM_HOME/.lavish/unrelated.html"
  other_capture="$FM_HOME/unrelated-response"
  : > "$other_artifact"
  other_sid=$("$adapter" source-id "$other_artifact") || fail "could not identify an unrelated source"
  cat > "$other_capture" <<'EOF'
session:
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  1,"The example mentions fm-bearings-assignment.v1.",form,message,Comment
EOF
  printf 'next_step: "cut off' >> "$other_capture"
  "$runner" register lavish "$other_sid" -- /bin/cat "$other_capture" >/dev/null ||
    fail "could not register unrelated feedback"
  "$runner" start "$other_sid" >/dev/null || fail "could not capture unrelated feedback"
  assert_equals "handled: $other_sid 1" "$("$runner" handled "$other_sid" 1)" \
    "quoted assignment data made an unrelated Lavish capture subject to Bearings acknowledgement"
  sed '/^next_step:/d' "$capture" > "$FM_HOME/clipped-response"
  mv "$FM_HOME/clipped-response" "$capture"
  printf 'next_step: "cut off' >> "$capture"
  "$runner" start "$sid" >/dev/null || fail "could not capture feedback with an incomplete assignment footer"
  rc=0
  output=$("$runner" handled "$sid" 4 2>&1) || rc=$?
  assert_equals 1 "$rc" "an incomplete assignment capture was acknowledged: $output"
  assert_contains "$output" "incomplete" "the assignment capture footer should be incomplete"
  assert_absent "$FM_STATE_OVERRIDE/procevent-inbox/$sid.4.handled" "an incomplete assignment capture gained a marker"

  printf 'session:\n  status: feedback\nprompts[2]{uid,prompt,selector,tag,text}:\n' > "$capture"
  "$runner" start "$sid" >/dev/null || fail "could not capture incomplete feedback"
  mv "$FM_HOME/board-artifacts" "$FM_HOME/archived-board"
  unlink "$FM_HOME/.lavish"
  rc=0
  output=$("$adapter" source-id "$board" 2>&1) || rc=$?
  assert_equals 1 "$rc" "the generic source-id command accepted a missing artifact: $output"
  rc=0
  output=$("$runner" handled "$sid" 5 2>&1) || rc=$?
  assert_equals 1 "$rc" "a missing board let incomplete feedback bypass the gate: $output"
  assert_contains "$output" "incomplete" "the incomplete capture had no explanation"
  assert_absent "$FM_STATE_OVERRIDE/procevent-inbox/$sid.5.handled" "unknown board prompts gained a marker"

  rc=0
  output=$("$runner" handled "$sid" 3 2>&1) || rc=$?
  assert_equals 1 "$rc" "directory cleanup let plain handled acknowledge a helper request: $output"
  assert_contains "$output" "trusted chat" "the retained complete request lost its assignment protection"
  rc=0
  output=$(bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    . "$1/bin/fm-procevent-lib.sh"
    fm_procevent_mark_handled "$2" "$3" 3
  ' _ "$ROOT" "$FM_STATE_OVERRIDE" "$sid" 2>&1) || rc=$?
  assert_equals 2 "$rc" "directory cleanup let the marker writer acknowledge a helper request: $output"
  assert_absent "${result%.result}.handled" "a helper request gained a marker after directory cleanup"
  rm -f -- "${result%/*}/.pending/$sid.1" "${result%/*}/.pending/.ready-v1"
  output=$("$runner" list)
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]4$" ||
    fail "directory cleanup hid the pending result with a legacy marker: $output"
  "$runner" retire "$sid" >/dev/null || fail "could not retire the source after board cleanup"
  assert_equals "already-handled: $sid 2" "$("$runner" handled "$sid" 2)" \
    "source retirement changed ordinary feedback acknowledgement"
  rc=0
  output=$("$runner" handled "$sid" 3 2>&1) || rc=$?
  assert_equals 1 "$rc" "source retirement let plain handled acknowledge a helper request: $output"
  assert_absent "${result%.result}.handled" "a helper request gained a marker after source retirement"
  pass "Bearings helper wakes reject the legacy flag and marker while ordinary feedback remains idempotent"
)

test_bearings_acknowledgement_corpus() (
  fm_test_require_lavish_codec "Bearings acknowledgement corpus" || return 0
  local -x FM_HOME="$TMP_ROOT/acknowledgement-corpus" FM_STATE_OVERRIDE="$TMP_ROOT/acknowledgement-corpus/state"
  local -x FM_PROCEVENT_CLAIM_ROOT="$FM_HOME/procevent-claims"
  local -x FM_TEST_BOARD_RESPONSE="$FM_HOME/response"
  local runner="$ROOT/bin/fm-procevent.sh" adapter="$ROOT/bin/fm-procevent-lavish.sh"
  local template="$ROOT/.agents/skills/bearings/assets/board-template.html"
  local inbox="$FM_STATE_OVERRIDE/procevent-inbox" board board_id lineup lineup_id
  local assignment framing limit seq=0 checked=0
  fm_test_track_procevent_home "$FM_HOME" "$FM_PROCEVENT_CLAIM_ROOT"
  mkdir -p "$inbox" "$FM_HOME/.lavish"
  stub_lavish_capture_poll

  expect_outcome() {  # <label> <ordinary|protected|pending> <source> <sequence> [diagnostic]
    local label=$1 expected=$2 id=$3 sequence=$4 output rc=0
    local marker="$inbox/$3.$4.handled"
    output=$("$runner" handled "$id" "$sequence" 2>&1) || rc=$?
    case "$expected" in
      ordinary)
        assert_equals 0 "$rc" "$label should acknowledge ordinarily: $output"
        assert_contains "$output" "handled: $id $sequence" "$label did not report acknowledgement"
        assert_present "$marker" "$label did not record acknowledgement"
        ;;
      protected)
        assert_equals 1 "$rc" "$label should require protected outcomes: $output"
        assert_contains "$output" "trusted chat" "$label did not reach the protected outcome check"
        assert_contains "$output" '"question":"export-check"' "$label did not surface the decoded request"
        assert_absent "$marker" "$label gained a marker without protected outcomes"
        ;;
      pending)
        assert_equals 1 "$rc" "$label should stay pending: $output"
        assert_contains "$output" "${5:-incomplete}" "$label did not explain the pending result"
        assert_absent "$marker" "$label gained a marker without a verified capture"
        ;;
      *) fail "unknown expected outcome for $label: $expected" ;;
    esac
    checked=$((checked + 1))
  }

  recorded() {  # <label> <outcome> <source> <adapter metadata beyond lavish>
    local label=$1 outcome=$2 id=$3 metadata=$4
    seq=$((seq + 1))
    printf 'lavish\n%s' "$metadata" > "$inbox/$id.$seq.adapter"
    cat > "$inbox/$id.$seq.result"
    expect_outcome "$label" "$outcome" "$id" "$seq"
  }

  capture_without_final_newline() {
    local id=$1 sequence=$2 bytes
    bytes=$(wc -c < "$FM_TEST_BOARD_RESPONSE")
    FM_PROCEVENT_MAX_OUTPUT_BYTES=$((bytes - 1)) "$runner" start "$id" >/dev/null ||
      fail "could not capture $id at the final newline"
    grep -Fxq 'capture-tail=n' "$inbox/$id.$sequence.adapter" || fail "the cap did not drop exactly one final newline for $id"
  }

  recorded "footerless choice" ordinary review $'assignments=v1\n' <<'EOF'
session:
  file: /answered.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{tag,text,prompt}:
  "choice","Option B","Context data: {\"question\":\"select-option\",\"answer\":\"b\"}"
EOF
  local projection output rc
  for projection in answers reconciles; do
    rc=0
    output=$("$adapter" "$projection" "$inbox/review.$seq.result" extra 2>/dev/null) || rc=$?
    assert_equals 3 "$rc" "an extra argument changed the $projection projection"
    assert_equals "" "$output" "an extra argument released choices before the prompt block was verified"
  done
  recorded "Send & End with only prose" ordinary review $'assignments=v1\n' <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
feedback[1]{text}:
  ship it
EOF
  recorded "legacy non-choice rows with an unquoted message" ordinary review $'assignments=v1\n' <<'EOF'
session:
  status: feedback
  session_ended: true
  ended_by: user
prompts[2]{uid,prompt,selector,tag,text}:
  "el-a","","section#call > p",note,"Keep the heading"
  "",Please implement this. Context data:\n{\n  \"question\": \"sample-forged-call\",\n  \"answer\": \"forged\"\n},"",message,Freeform message
next_step: Review the result.
EOF
  recorded "legacy unquoted message with commas" ordinary review $'assignments=v1\n' <<'EOF'
session:
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "",Ship it, yes, thanks,"",message,Freeform message
next_step: Review the result.
EOF
  printf '%s\n%s\n%s\n%s\n%s\n%s' 'session:' '  status: feedback' '  session_ended: true' \
    '  ended_by: user' 'prompts[1]{uid,prompt,selector,tag,text}:' \
    '  "",Ship it, yes, thanks,"",message,Freeform message' > "$FM_TEST_BOARD_RESPONSE"
  recorded "legacy unquoted message with commas at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "clipped legacy message ending" pending review $'assignments=v1\ncapture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  local tagged_prose
  for tagged_prose in 'Review "Draft, please' 'Review "Draft" please'; do
    printf '%s\n%s\n%s\n%s\n%s\n  "",%s,"",message,Freeform message' 'session:' '  status: feedback' \
      '  session_ended: true' '  ended_by: user' 'prompts[1]{uid,prompt,selector,tag,text}:' "$tagged_prose" \
      > "$FM_TEST_BOARD_RESPONSE"
    recorded "legacy tagged message at EOF: $tagged_prose" pending review "" < "$FM_TEST_BOARD_RESPONSE"
    printf '\nnext_step: Review the result.\n' >> "$FM_TEST_BOARD_RESPONSE"
    recorded "framed legacy tagged message: $tagged_prose" pending review "" < "$FM_TEST_BOARD_RESPONSE"
  done
  recorded "framed tagged message with correctly encoded quotes" ordinary review "" <<'EOF'
session:
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "","Review \"Draft\" please","",message,Freeform message
next_step: Review the result.
EOF
  recorded "prose-only feedback with commas" ordinary review $'assignments=v1\n' <<'EOF'
session:
  status: feedback
  session_ended: true
  ended_by: user
feedback[1]{text}:
  Ship it, yes, thanks
EOF
  printf 'session:\n  status: feedback\nfeedback[1]{text}:\n  Ship it, yes, thanks' > "$FM_TEST_BOARD_RESPONSE"
  recorded "prose-only feedback with commas at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "footerless prose with a recoverable final newline" ordinary review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "prose clipped before an indented continuation" pending review $'capture-tail=nssx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '\nnext_step: Review the result.\n' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "framed prose-only feedback with commas" ordinary review "" < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  status: feedback\nprompts[1]{text}:\n  Keep this, please' > "$FM_TEST_BOARD_RESPONSE"
  recorded "text-only prompt with a comma at EOF" ordinary review "" < "$FM_TEST_BOARD_RESPONSE"
  recorded "text-only prompt clipped inside prose" pending review $'capture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '\nnext_step: Review the result.\n' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "framed text-only prompt with a comma" ordinary review "" < "$FM_TEST_BOARD_RESPONSE"
  local prose_header prose_footer prose_output prose_rc prose_source
  local quoted_prose='Use A,"B", then continue\nSecond line'
  local displayed_prose=$'| Use A,"B", then continue\n| Second line'
  for prose_header in prompts feedback; do
    printf 'session:\n  status: feedback\n%s[1]{text}:\n  %s' "$prose_header" "$quoted_prose" > "$FM_TEST_BOARD_RESPONSE"
    recorded "text-only $prose_header with a quoted fragment at EOF" ordinary review "" < "$FM_TEST_BOARD_RESPONSE"
    prose_rc=0
    prose_output=$("$adapter" read "$inbox/review.$seq.result") || prose_rc=$?
    assert_equals 3 "$prose_rc" "read certified footerless text-only $prose_header"
    assert_contains "$prose_output" 'presented_items: 1' "read dropped footerless text-only $prose_header"
    assert_contains "$prose_output" "$displayed_prose" "read lost the footerless $prose_header text"
    recorded "text-only $prose_header clipped in quoted-fragment prose" pending review $'capture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
    printf '\nnext_step: Review the result.\n' >> "$FM_TEST_BOARD_RESPONSE"
    recorded "framed text-only $prose_header with a quoted fragment" ordinary review "" < "$FM_TEST_BOARD_RESPONSE"
    prose_rc=0
    prose_output=$("$adapter" read "$inbox/review.$seq.result") || prose_rc=$?
    assert_equals 3 "$prose_rc" "read should retain the strict decode verdict for recovered $prose_header"
    assert_contains "$prose_output" 'presented_items: 1' "read dropped framed text-only $prose_header"
    assert_contains "$prose_output" "$displayed_prose" "read did not decode the legacy $prose_header line break"
    prose_source="newline-$prose_header"
    "$runner" register lavish "$prose_source" -- "$adapter" poll "/$prose_source.html" >/dev/null ||
      fail "could not register the capped $prose_header poll"
    capture_without_final_newline "$prose_source" 1
    prose_rc=0
    prose_output=$("$adapter" read "$inbox/$prose_source.1.result") || prose_rc=$?
    assert_equals 3 "$prose_rc" "read changed the strict decode verdict for recovered $prose_header"
    assert_contains "$prose_output" 'presented_items: 1' "read dropped text-only $prose_header at the final newline"
    assert_contains "$prose_output" "$displayed_prose" "read lost the recovered $prose_header text at the final newline"
    expect_outcome "framed text-only $prose_header with a restored newline" ordinary "$prose_source" 1
    "$runner" retire "$prose_source" >/dev/null || fail "could not retire the capped $prose_header poll"
    for prose_footer in 'next_step: "Review the result."' $'next_step: Review the result.\ndom_snapshot: "uid=1 main"'; do
      printf 'session:\n  status: feedback\n%s[1]{text}:\n  %s\n%s' \
        "$prose_header" "$quoted_prose" "$prose_footer" > "$FM_TEST_BOARD_RESPONSE"
      recorded "text-only $prose_header with a closed quoted footer at EOF: $prose_footer" ordinary review "" \
        < "$FM_TEST_BOARD_RESPONSE"
      prose_rc=0
      prose_output=$("$adapter" read "$inbox/review.$seq.result") || prose_rc=$?
      assert_equals 3 "$prose_rc" "read certified recovered $prose_header as complete at EOF"
      assert_contains "$prose_output" 'presented_items: 1' "read dropped text-only $prose_header before $prose_footer"
      assert_contains "$prose_output" "$displayed_prose" "read did not decode the legacy $prose_header line break at EOF"
      printf 'session:\n  status: feedback\n%s[1]{text}:\n  %s\n%s' \
        "$prose_header" "$quoted_prose" "${prose_footer%\"}" > "$FM_TEST_BOARD_RESPONSE"
      recorded "text-only $prose_header with a clipped quoted footer at EOF: $prose_footer" ordinary review "" \
        < "$FM_TEST_BOARD_RESPONSE"
      prose_rc=0
      prose_output=$("$adapter" read "$inbox/review.$seq.result") || prose_rc=$?
      assert_equals 3 "$prose_rc" "read certified $prose_header with a clipped footer"
      assert_contains "$prose_output" 'presented_items: 1' "read dropped $prose_header before a clipped $prose_footer"
      assert_contains "$prose_output" "$displayed_prose" "read lost the $prose_header text before a clipped footer"
    done
    printf 'session:\n  status: feedback\n%s[1]{text}:\n  "Ship the' "$prose_header" > "$FM_TEST_BOARD_RESPONSE"
    recorded "text-only $prose_header clipped inside an opening quote without a tail" pending review "" < "$FM_TEST_BOARD_RESPONSE"
    printf 'session:\n  status: feedback\n%s[1]{text}:\n  Use A,"B", then "Ship the\nnext_step: Review the result.\n' \
      "$prose_header" > "$FM_TEST_BOARD_RESPONSE"
    recorded "framed text-only $prose_header with an unclosed quote" pending review "" < "$FM_TEST_BOARD_RESPONSE"
    prose_rc=0
    prose_output=$("$adapter" read "$inbox/review.$seq.result") || prose_rc=$?
    assert_equals 3 "$prose_rc" "read should leave unclosed text-only $prose_header incomplete"
    assert_not_contains "$prose_output" '| Use A,"B", then "Ship the' "read recovered prose with an unclosed quote"
    printf 'session:\n  status: feedback\n%s[1]{text}:\n  Use "B' "$prose_header" > "$FM_TEST_BOARD_RESPONSE"
    recorded "text-only $prose_header with an open quote in a bare scalar at EOF" pending review "" < "$FM_TEST_BOARD_RESPONSE"
    printf '\nnext_step: Review the result.\n' >> "$FM_TEST_BOARD_RESPONSE"
    recorded "framed text-only $prose_header with an open quote in a bare scalar" pending review "" < "$FM_TEST_BOARD_RESPONSE"
    printf 'session:\n  status: feedback\n%s[1]{text}:\n  Use "B"' "$prose_header" > "$FM_TEST_BOARD_RESPONSE"
    recorded "text-only $prose_header with balanced quotes in a bare scalar at EOF" ordinary review "" < "$FM_TEST_BOARD_RESPONSE"
  done
  recorded "malformed choice" pending review $'assignments=v1\n' <<'EOF'
session:
  status: feedback
prompts[1]{tag,prompt,text}:
  choice,Malformed prompt, with a comma,Button
next_step: Review the result.
EOF
  recorded "ambiguous legacy row" pending review $'assignments=v1\n' <<'EOF'
session:
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  "",A long note, with an aside,"cho\u0069ce",message,Freeform message
next_step: Review the result.
EOF
  printf 'session:\n  status: feedback\nprompts: []' > "$FM_TEST_BOARD_RESPONSE"
  recorded "empty prompt list without final newline" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "empty prompt list with a recoverable final newline" ordinary review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  status: feedback\nprompts[0]{tag,text}:' > "$FM_TEST_BOARD_RESPONSE"
  recorded "zero-count tabular prompts at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "clipped zero-count tabular declaration" pending review $'assignments=v1\ncapture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  status: feedback\nfeedback[0]{text}:' > "$FM_TEST_BOARD_RESPONSE"
  recorded "zero-count legacy tabular feedback at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  status: feedback\nfeedback[0]{tag}:' > "$FM_TEST_BOARD_RESPONSE"
  recorded "malformed zero-count legacy declaration at EOF" pending review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  status: feedback\nprompts[0]{tag,,text}:' > "$FM_TEST_BOARD_RESPONSE"
  recorded "malformed zero-count prompt columns at EOF" pending review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '%s\n%s\n%s\n%s' 'session:' '  status: feedback' \
    'prompts[1]{tag,text}:' '  "note","Quoted annotation"' > "$FM_TEST_BOARD_RESPONSE"
  recorded "quoted legacy annotation without final newline" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  1,Ordinary feedback,form,message,Comment' > "$FM_TEST_BOARD_RESPONSE"
  recorded "tabular bare final field at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  rc=0
  output=$("$adapter" read "$inbox/review.$seq.result") || rc=$?
  assert_equals 3 "$rc" "read certified the footerless tabular response"
  assert_contains "$output" 'presented_items: 1' "read dropped the tabular row at EOF"
  assert_contains "$output" '| Ordinary feedback' "read lost the tabular message at EOF"
  recorded "tabular bare final field clipped in row" pending review $'assignments=v1\ncapture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf ' "B' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "tabular bare final field with an open quote at EOF" pending review "" < "$FM_TEST_BOARD_RESPONSE"
  recorded "tabular open quote before a restored final newline" pending review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "tabular open quote before a literal final newline" pending review "" < <(
    cat "$FM_TEST_BOARD_RESPONSE"
    printf '\n'
  )
  printf 'session:\n  status: feedback\nprompts[1]:\n  - uid: lineup\n    prompt: Change the lineup\n    selector: form\n    tag: choice\n    text: Apply' > "$FM_TEST_BOARD_RESPONSE"
  local eof_form eof_metadata
  for eof_form in bare restored literal; do
    eof_metadata=''
    if [ "$eof_form" = restored ]; then eof_metadata=$'capture-tail=n\n'; fi
    recorded "expanded ordinary choice at $eof_form EOF" ordinary review "$eof_metadata" < <(
      cat "$FM_TEST_BOARD_RESPONSE"
      if [ "$eof_form" = literal ]; then printf '\n'; fi
    )
    rc=0
    output=$("$adapter" read "$inbox/review.$seq.result") || rc=$?
    assert_equals 3 "$rc" "read certified the footerless Lineup response"
    assert_contains "$output" 'presented_items: 1' "read dropped the expanded Lineup choice"
    assert_contains "$output" '| Apply' "read lost the expanded Lineup choice label"
  done
  recorded "expanded ordinary choice clipped in final scalar" pending review $'assignments=v1\ncapture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf ' "B' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "expanded bare final field with an open quote at EOF" pending review "" < "$FM_TEST_BOARD_RESPONSE"
  recorded "expanded open quote before a restored final newline" pending review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "expanded open quote before a literal final newline" pending review "" < <(
    cat "$FM_TEST_BOARD_RESPONSE"
    printf '\n'
  )
  printf 'session:\n  file: /review.html\n  status: ended\n  ended_by: user\n' > "$FM_TEST_BOARD_RESPONSE"
  recorded "footerless ended-by-user response" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "clipped empty-close prefix" pending review $'assignments=v1\ncapture-tail=x\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'error: Lavish Editor poll failed\ncode: SERVER_ERROR\n' > "$FM_TEST_BOARD_RESPONSE"
  recorded "poll error without help" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "clipped poll error prefix" pending review $'assignments=v1\ncapture-tail=x\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '%s\n' 'help[1]: "Re-run the last poll once the server is healthy"' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "poll error with help" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "clipped poll error with help prefix" pending review $'assignments=v1\ncapture-tail=x\n' < "$FM_TEST_BOARD_RESPONSE"
  perl -0777 -pi -e 'chomp' "$FM_TEST_BOARD_RESPONSE"
  recorded "poll error with help at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'error: Lavish Editor poll failed\ncode: SERVER_ERROR' > "$FM_TEST_BOARD_RESPONSE"
  recorded "poll error without help at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "poll error with a recoverable final newline" ordinary review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'error: Lavish Editor poll failed\ncode: SERVER_ERROR\nhelp[2]: "Only one item"' > "$FM_TEST_BOARD_RESPONSE"
  recorded "malformed poll error at EOF" pending review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  file: /review.html\n  status: ended\n  ended_by: user' > "$FM_TEST_BOARD_RESPONSE"
  recorded "empty close at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "empty close with a recoverable final newline" ordinary review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '\n%s' 'next_step: "The session has ended."' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "empty close with quoted footer at EOF" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "framed empty close with a recoverable final newline" ordinary review $'capture-tail=n\n' < "$FM_TEST_BOARD_RESPONSE"
  "$runner" register lavish close-at-eof -- "$adapter" poll /review.html >/dev/null || fail "could not register an empty-close poll"
  "$runner" start close-at-eof >/dev/null || fail "could not capture the empty close with a quoted footer"
  assert_present "$inbox/close-at-eof.1.handled" "the runner did not acknowledge the verified empty close automatically"
  recorded "empty close with quoted footer and known clipping" pending review $'capture-tail=x\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '\n' >> "$FM_TEST_BOARD_RESPONSE"
  "$runner" register lavish close-at-cap -- "$adapter" poll /review.html >/dev/null || fail "could not register the capped empty-close poll"
  capture_without_final_newline close-at-cap 1
  assert_present "$inbox/close-at-cap.1.handled" "the runner did not acknowledge the empty close with a restored newline"
  assert_not_contains "$(cat "$FM_STATE_OVERRIDE/.wake-queue")" 'procevent lavish close-at-cap 1' \
    "the empty close with a restored newline published a wake"
  printf 'session:\n  file: /review.html\n  status: ended\n  ended_by: user\nnext_step: "The session has ended.' > "$FM_TEST_BOARD_RESPONSE"
  recorded "empty close with unclosed quoted footer" pending review "" < "$FM_TEST_BOARD_RESPONSE"
  recorded "waiting response" ordinary review $'assignments=v1\n' <<'EOF'
session:
  status: waiting
next_step: Wait for feedback.
EOF
  recorded "missing-session response" ordinary review $'assignments=v1\n' <<'EOF'
error: No active Lavish Editor session for this file
code: NOT_FOUND
EOF
  recorded "artifact failure with live snapshot footer" ordinary review $'assignments=v1\n' <<'EOF'
session:
  status: feedback
prompts: []
artifact_failures[1]{kind,detail,severity}:
  artifact-asset-unavailable,<img> could not load /fixture/missing.png,fatal
next_step: Repair the artifact.
dom_snapshot: ""
EOF
  cat > "$FM_TEST_BOARD_RESPONSE" <<'EOF'
session:
  status: feedback
prompts[1]:
  - uid: layout-1
    prompt: Fix the overflow.
    selector: main > button
    tag: layout-warnings
    text: Layout issue
    target:
      type: layout-warnings
      warnings[1]{id,selector,status,overflow_px}:
        lw-1,main > button,open,4
    attachments[1]{id,type,path,mime,bytes,width,height,name}:
      attachment.png,image,/fixture/screenshot.png,image/png,512,32,32,screenshot.png
next_step: Review the submission.
dom_snapshot: "uid=1 main \"Release review\"\n  uid=2 button \"Approve\""
EOF
  recorded "expanded annotation with target and attachment" ordinary review $'assignments=v1\n' < "$FM_TEST_BOARD_RESPONSE"
  sed 's/^prompts\[1\]:$/prompts[2]:/; /^next_step:/,$d' "$FM_TEST_BOARD_RESPONSE" > "$FM_HOME/mixed"
  cat >> "$FM_HOME/mixed" <<'EOF'
  - uid: request-1
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"export-check\",\"owner\":\"(main)\",\"agent\":\"rakazo\"}"
    selector: ""
    tag: choice
    text: Send help
EOF
  recorded "expanded mixed feedback with clipped footer" pending review $'assignments=v1\ncapture-tail=xxxx\n' < "$FM_HOME/mixed"
  perl -0777 -pe 'chomp' "$FM_HOME/mixed" > "$FM_HOME/mixed-eof"
  local mixed_response
  for eof_form in bare restored literal; do
    mixed_response="$FM_HOME/mixed-eof"
    eof_metadata=''
    case "$eof_form" in
      restored) eof_metadata=$'capture-tail=n\n' ;;
      literal) mixed_response="$FM_HOME/mixed" ;;
    esac
    recorded "footerless assignment at $eof_form EOF" pending review "$eof_metadata" < "$mixed_response"
    rc=0
    output=$("$adapter" read "$inbox/review.$seq.result") || rc=$?
    assert_equals 3 "$rc" "read certified the footerless mixed response"
    assert_contains "$output" 'presented_items: 2' "read dropped the final expanded assignment"
    assert_contains "$output" '| Send help' "read lost the expanded assignment label"
    output=$("$adapter" assignments "$inbox/review.$seq.result" 2>"$FM_HOME/inspection-status") ||
      fail "could not inspect the footerless assignment"
    printf '%s\n' "$output" | jq -se '. == [{question:"export-check",owner:"(main)",agent:"rakazo"}]' >/dev/null ||
      fail "inspection lost the final expanded assignment: $output"
    assert_grep 'incomplete Lavish prompt capture' "$FM_HOME/inspection-status" "inspection hid the missing footer"
  done
  sed -n '/^next_step:/,$p' "$FM_TEST_BOARD_RESPONSE" >> "$FM_HOME/mixed"
  recorded "expanded mixed feedback with assignment and snapshot" protected review $'assignments=v1\n' < "$FM_HOME/mixed"

  board=$("$BOARD" path) || fail "could not locate the Bearings board"
  cp "$template" "$board"
  board_id=$("$adapter" source-id "$board") || fail "could not identify the Bearings board"
  lineup=$("$ROOT/bin/fm-lineup-board.sh" path) || fail "could not locate the Lineup board"
  printf '%s\n' '<meta name="fm-lavish-assignments" content="v1" />' > "$lineup"
  lineup_id=$("$adapter" source-id "$lineup") || fail "could not identify the Lineup board"

  framing='prompts[1]{uid,prompt,selector,tag,text}:'
  assignment='  1,"Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"export-check\",\"owner\":\"(main)\",\"agent\":\"rakazo\"}",form,choice,Send help'
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s' "$board" "$framing" "$assignment" > "$FM_TEST_BOARD_RESPONSE"
  recorded "tabular assignment with bare final field at EOF" pending "$board_id" "" < "$FM_TEST_BOARD_RESPONSE"
  output=$("$adapter" assignments "$inbox/$board_id.$seq.result" 2>"$FM_HOME/inspection-status") ||
    fail "could not inspect the footerless tabular assignment"
  printf '%s\n' "$output" | jq -se '. == [{question:"export-check",owner:"(main)",agent:"rakazo"}]' >/dev/null ||
    fail "inspection lost the final tabular assignment: $output"
  assert_grep 'incomplete Lavish prompt capture' "$FM_HOME/inspection-status" "inspection hid the missing tabular footer"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s\n' "$board" "$framing" "$assignment" > "$FM_TEST_BOARD_RESPONSE"
  recorded "retained complete assignment row without footer" pending "$board_id" "" < "$FM_TEST_BOARD_RESPONSE"
  recorded "retained assignment with quoted footer at EOF" pending "$board_id" "" < <(
    cat "$FM_TEST_BOARD_RESPONSE"
    printf '%s' 'next_step: "Review the feedback."'
  )
  printf '%s\n' 'next_step: Review the feedback' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "retained complete assignment without capability marker" protected "$board_id" "" < "$FM_TEST_BOARD_RESPONSE"
  local retained_seq=$seq
  printf 'session:\n  file: %s\n  status: feedback\n%s\n' "$board" "$framing" > "$FM_TEST_BOARD_RESPONSE"
  recorded "retained clipped assignment without capability marker" pending "$board_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  file: %s\n  status: feedback\nprompts: []\n' "$board" > "$FM_TEST_BOARD_RESPONSE"
  recorded "retained assignment-capable board with no choices" ordinary "$board_id" "" < "$FM_TEST_BOARD_RESPONSE"

  printf 'session:\n  file: %s\n  status: feedback\n%s\n' "$lineup" "$framing" > "$FM_TEST_BOARD_RESPONSE"
  recorded "Lineup clipped before its choice row" pending "$lineup_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  printf '%s\n' '  1,"Context data: {\"schema\":\"fm-lineup-answer.v1\",\"instructions\":\"Use the suggested lineup\"}",form,choice,Apply lineup' \
    'next_step: Review the lineup' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "Lineup with a complete choice" ordinary "$lineup_id" "" < "$FM_TEST_BOARD_RESPONSE"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s\n%s\n' \
    "$lineup" "$framing" "$assignment" 'next_step: Review the feedback' > "$FM_TEST_BOARD_RESPONSE"
  recorded "assignment row submitted from another board" protected "$lineup_id" "" < "$FM_TEST_BOARD_RESPONSE"
  sed '$d' "$FM_TEST_BOARD_RESPONSE" > "$FM_HOME/clipped-lineup-assignment"
  recorded "visible assignment with clipped footer on ordinary board" pending "$lineup_id" $'capture-tail=xxxx\n' \
    < "$FM_HOME/clipped-lineup-assignment"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s,"Send he' \
    "$lineup" "$framing" "${assignment%,Send help}" > "$FM_TEST_BOARD_RESPONSE"
  recorded "tabular assignment clipped inside its display label" pending "$lineup_id" \
    $'assignments=ordinary\ncapture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  local partial_table_seq=$seq
  printf 'session:\n  file: %s\n  status: feedback\nprompts[1]:\n' "$lineup" > "$FM_TEST_BOARD_RESPONSE"
  cat >> "$FM_TEST_BOARD_RESPONSE" <<'EOF'
  - uid: request-1
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"export-check\",\"owner\":\"(main)\",\"agent\":\"rakazo\"}"
    selector: ""
    tag: choice
EOF
  printf '    text: "Send he' >> "$FM_TEST_BOARD_RESPONSE"
  recorded "expanded assignment clipped inside its display label" pending "$lineup_id" \
    $'assignments=ordinary\ncapture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  local partial_expanded_seq=$seq

  "$adapter" arm "$lineup" >/dev/null || fail "could not arm the Lineup board"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s\n' "$lineup" "$framing" \
    '  1,"Context data: {\"schema\":\"fm-lineup-answer.v1\",\"instructions\":\"Use the suggested lineup\"}",form,choice,Apply lineup' \
    > "$FM_TEST_BOARD_RESPONSE"
  FM_PROCEVENT_MAX_OUTPUT_BYTES=9 "$runner" start "$lineup_id" >/dev/null ||
    fail "could not capture the Lineup response before its identity field"
  assert_equals 'session:' "$(cat "$inbox/$lineup_id.1.result")" "the Lineup cap retained part of the file field"
  assert_not_contains "$(cat "$inbox/$lineup_id.1.adapter")" "assignments=v1" "arbitrary markup opted Lineup into assignment handling"
  expect_outcome "active Lineup clipped before session.file" pending "$lineup_id" 1
  cp "$board" "$board.next"
  printf 'nex' >> "$FM_TEST_BOARD_RESPONSE"
  limit=$(wc -c < "$FM_TEST_BOARD_RESPONSE" | tr -d '[:space:]')
  printf 't_step: Review the lineup\n' >> "$FM_TEST_BOARD_RESPONSE"
  FM_TEST_REFRESH_BOARD="$board" FM_PROCEVENT_MAX_OUTPUT_BYTES="$limit" "$runner" start "$lineup_id" >/dev/null ||
    fail "could not capture the ordinary Lineup prompt during a Bearings refresh"
  assert_absent "$board.next" "the Bearings refresh did not run during the Lineup poll"
  expect_outcome "complete Lineup prompt with a clipped footer during a Bearings refresh" ordinary "$lineup_id" 2
  printf 'session:\n' > "$FM_TEST_BOARD_RESPONSE"
  recorded "legacy Lineup clipped before session.file" pending "$lineup_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  local legacy_lineup_seq=$seq
  "$runner" retire "$lineup_id" >/dev/null || fail "could not retire Lineup"
  expect_outcome "fresh clipped Lineup after retirement" pending "$lineup_id" 1
  expect_outcome "legacy clipped Lineup after retirement" pending "$lineup_id" "$legacy_lineup_seq"
  "$runner" register lavish "$lineup_id" -- "$adapter" poll "$board" >/dev/null || fail "could not register a mismatched poll"
  printf 'session:\n' > "$FM_TEST_BOARD_RESPONSE"
  recorded "clipped poll with mismatched registration identity" pending "$lineup_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  : > "$inbox/$lineup_id.$seq.handled"
  : > "$inbox/$lineup_id.$partial_table_seq.handled"
  : > "$inbox/$lineup_id.$partial_expanded_seq.handled"
  rc=0
  output=$("$runner" handled "$lineup_id" "$seq" 2>&1) || rc=$?
  assert_equals 1 "$rc" "a legacy marker accepted an uncertain capture: $output"
  assert_contains "$output" 'incomplete' "an uncertain marked result did not reach the capture classifier"
  rm -rf -- "$inbox/.pending"
  "$runner" list >/dev/null || fail "could not rebuild the Lineup history index"
  assert_present "$inbox/.pending/.ready-v1" "the Lineup history rebuild did not complete"
  assert_present "$inbox/.pending/$lineup_id.1" "history lost the pending fresh Lineup capture"
  assert_present "$inbox/.pending/$lineup_id.$legacy_lineup_seq" "history lost the pending legacy Lineup capture"
  assert_present "$inbox/.pending/$lineup_id.$seq" "history trusted an uncertain marker"
  assert_present "$inbox/.pending/$lineup_id.$partial_table_seq" "history trusted a marker for the clipped tabular request"
  assert_present "$inbox/.pending/$lineup_id.$partial_expanded_seq" "history trusted a marker for the clipped expanded request"
  "$runner" retire "$lineup_id" >/dev/null || fail "could not retire the mismatched poll"

  local namesake="$FM_HOME/bearings-board.html" namesake_id
  : > "$namesake"
  namesake_id=$("$adapter" source-id "$namesake") || fail "could not identify the ordinary namesake"
  "$adapter" arm "$namesake" >/dev/null || fail "could not arm the ordinary namesake"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n  1,Ordinary feedback,form,message,Comment\n' \
    "$namesake" "$framing" > "$FM_TEST_BOARD_RESPONSE"
  FM_PROCEVENT_MAX_OUTPUT_BYTES=9 "$runner" start "$namesake_id" >/dev/null || fail "could not capture the clipped namesake"
  "$runner" retire "$namesake_id" >/dev/null || fail "could not retire the ordinary namesake"
  expect_outcome "namesake clipped and retired before handling" pending "$namesake_id" 1
  printf 'session:\n  file: %s\n  status: feedback\n%s\n' "$namesake" "$framing" > "$FM_TEST_BOARD_RESPONSE"
  recorded "retained namesake path and historical stamp leave content uncertain" pending "$namesake_id" $'assignments=ordinary\ncapture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  recorded "unmarked namesake with ambiguous legacy origin" pending "$namesake_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"

  "$adapter" arm "$board" >/dev/null || fail "could not arm the Bearings board"
  printf 'session:\n  file: %s\n  status: feedback\nprompts: []\n' "$board" > "$FM_TEST_BOARD_RESPONSE"
  "$runner" start "$board_id" >/dev/null || fail "could not capture the Bearings board's empty submission"
  expect_outcome "Bearings board with no choice" ordinary "$board_id" 1
  printf 'session:\n  file: %s\n  status: feedback\n%s\n' "$board" "$framing" > "$FM_TEST_BOARD_RESPONSE"
  limit=$(wc -c < "$FM_TEST_BOARD_RESPONSE" | tr -d '[:space:]')
  printf '%s\n' "$assignment" 'next_step: Review the feedback' >> "$FM_TEST_BOARD_RESPONSE"
  FM_PROCEVENT_MAX_OUTPUT_BYTES="$limit" "$runner" start "$board_id" >/dev/null ||
    fail "could not capture the Bearings board's clipped request"
  expect_outcome "Bearings board with clipped assignment" pending "$board_id" 2
  local board_alias="$FM_HOME/review-alias.html"
  ln -s "$board" "$board_alias"
  "$runner" register lavish "$board_id" -- "$adapter" poll "$board_alias" >/dev/null || fail "could not register a canonical board alias"
  FM_PROCEVENT_MAX_OUTPUT_BYTES=9 "$runner" start "$board_id" >/dev/null || fail "could not capture the clipped board alias"
  expect_outcome "canonical Bearings alias clipped before file" pending "$board_id" 3
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s\n%s\n' \
    "$board" "$framing" "$assignment" 'next_step: Review the feedback' > "$FM_TEST_BOARD_RESPONSE"
  capture_without_final_newline "$board_id" 4
  expect_outcome "fully framed assignment with a restored newline" protected "$board_id" 4
  "$runner" retire "$board_id" --if-matches lavish -- "$adapter" poll "$board_alias" >/dev/null || fail "could not retire the exact registration"
  unlink "$board"
  printf 'session:\n' > "$FM_TEST_BOARD_RESPONSE"
  recorded "retired source clipped before its board identity" pending "$board_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  expect_outcome "archived assignment after artifact cleanup" protected "$board_id" "$retained_seq"

  local previous="$FM_HOME/previous-board" replacement="$FM_HOME/replacement-board" old_board old_id
  mv "$FM_HOME/.lavish" "$previous"
  mkdir "$replacement"
  ln -s "$previous" "$FM_HOME/.lavish"
  old_board="$previous/bearings-board.html"
  : > "$old_board"
  old_id=$("$adapter" source-id "$old_board") || fail "could not identify the previous Bearings board"
  "$adapter" arm "$board" >/dev/null || fail "could not arm the previous Bearings board"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n  1,"Context d' "$old_board" "$framing" > "$FM_TEST_BOARD_RESPONSE"
  recorded "legacy Bearings clipped in a prompt before board repoint" pending "$old_id" $'capture-tail=xxxx\n' < "$FM_TEST_BOARD_RESPONSE"
  local old_prompt_seq=$seq
  printf 'session:\n' > "$FM_TEST_BOARD_RESPONSE"
  recorded "legacy Bearings clipped before file while armed" pending "$old_id" $'capture-tail=ssxx\n' < "$FM_TEST_BOARD_RESPONSE"
  local old_header_seq=$seq
  unlink "$FM_HOME/.lavish"
  ln -s "$replacement" "$FM_HOME/.lavish"
  expect_outcome "legacy clipped Bearings prompt after board repoint" pending "$old_id" "$old_prompt_seq"
  expect_outcome "legacy clipped Bearings header with still-armed old registration" pending "$old_id" "$old_header_seq"
  printf 'session:\n  file: %s\n  status: feedback\n%s\n%s\nnext_step: Review feedback\n' \
    "$old_board" "$framing" "$assignment" > "$FM_TEST_BOARD_RESPONSE"
  FM_PROCEVENT_MAX_OUTPUT_BYTES=9 "$runner" start "$old_id" >/dev/null || fail "could not run the old unmarked registration"
  expect_outcome "clipped poll from old unmarked registration after repoint" pending "$old_id" 1
  "$runner" retire "$old_id" >/dev/null || fail "could not retire the previous Bearings source"

  local no_decoder
  no_decoder=$(fm_fakebin "$TMP_ROOT/corpus-no-decoder")
  printf '#!/bin/sh\nexit 1\n' > "$no_decoder/node"
  chmod +x "$no_decoder/node"
  PATH="$no_decoder:$PATH" expect_outcome "retained assignment without decoder" pending "$board_id" "$retained_seq" "unreadable"
  pass "$checked Bearings acknowledgement corpus cases matched their expected outcomes"
)

test_guarded_lavish_retirement_matches_the_exact_registration() (
  export FM_HOME="$TMP_ROOT/guarded-retirement" FM_STATE_OVERRIDE="$TMP_ROOT/guarded-retirement/state"
  export FM_PROCEVENT_CLAIM_ROOT="$FM_HOME/procevent-claims"
  local runner="$ROOT/bin/fm-procevent.sh" registration="$FM_STATE_OVERRIDE/procevent/guarded.source"
  local capability output
  fm_test_track_procevent_home "$FM_HOME" "$FM_PROCEVENT_CLAIM_ROOT"
  for capability in v1 ordinary; do
    "$runner" register lavish guarded -- /bin/false >/dev/null || fail "could not register the Lavish source"
    awk -v stamp="assignments=$capability" '1; NR == 1 { print stamp }' "$registration" > "$registration.stamped"
    mv "$registration.stamped" "$registration"
    if output=$("$runner" retire guarded --if-matches lavish -- /bin/false 2>&1); then
      fail "guarded retirement accepted a registration with an extra $capability stamp"
    fi
    assert_contains "$output" 'registration does not match' "guarded retirement refused for the wrong reason"
    assert_present "$registration" "guarded retirement removed a different registration"
  done
  "$runner" register lavish guarded -- /bin/false >/dev/null || fail "could not restore the exact registration"
  "$runner" retire guarded --if-matches lavish -- /bin/false >/dev/null || fail "the exact registration should retire"
  assert_absent "$registration" "guarded retirement left the exact registration armed"
  pass "guarded Lavish retirement requires an exact registration"
)

test_bearings_legacy_scan_skips_unchanged_handled_history() (
  fm_test_require_lavish_codec "Bearings legacy history discovery" || return 0
  export FM_HOME="$TMP_ROOT/legacy-board-history" FM_STATE_OVERRIDE="$TMP_ROOT/legacy-board-history/state"
  export FM_PROCEVENT_CLAIM_ROOT="$FM_HOME/procevent-claims"
  local runner="$ROOT/bin/fm-procevent.sh"
  local sid=legacy-review second_sid=another-review inbox old pending late fakebin missing_codec output index rc=0
  fm_test_track_procevent_home "$FM_HOME" "$FM_PROCEVENT_CLAIM_ROOT"
  inbox="$FM_STATE_OVERRIDE/procevent-inbox"
  mkdir -p "$inbox"
  "$runner" register lavish "$sid" -- /bin/false >/dev/null || fail "could not register the legacy source"
  "$runner" register lavish "$second_sid" -- /bin/false >/dev/null || fail "could not register a second legacy source"
  old="$inbox/$sid.1"
  pending="$inbox/$sid.2"
  late="$inbox/$sid.3"
  printf 'session:\n  status: feedback\nprompts: []\nnext_step: Review the feedback\n' > "$old.result"
  printf 'lavish\n' > "$old.adapter"
  : > "$old.handled"
  for ((index = 4; index <= 3002; index++)); do
    printf 'session:\n  status: feedback\nprompts: []\n' > "$inbox/$sid.$index.result"
    printf 'lavish\nassignments=v1\n' > "$inbox/$sid.$index.adapter"
    : > "$inbox/$sid.$index.handled"
  done
  printf 'session:\n  status: waiting\nnext_step: Continue polling\ndom_snapshot: ""' > "$inbox/$sid.4.result"
  sleep 0.05
  touch "$inbox"

  FM_TEST_REAL_NODE=$(command -v node)
  export FM_TEST_REAL_NODE FM_TEST_DECODE_CALLS="$FM_HOME/decode-calls"
  fakebin=$(fm_fakebin "$FM_HOME")
  cat > "$fakebin/node" <<'SH'
#!/usr/bin/env bash
printf '.\n' >> "$FM_TEST_DECODE_CALLS"
[ "${FM_TEST_NODE_UNAVAILABLE:-}" != 1 ] || exit 1
exec "$FM_TEST_REAL_NODE" "$@"
SH
  chmod +x "$fakebin/node"
  export PATH="$fakebin:$PATH"
  cp "$old.adapter" "$pending.adapter"
  cp "$old.result" "$pending.result"
  mkdir -p "$inbox/.pending"
  : > "$inbox/.pending/$sid.4"
  missing_codec=$(fm_fakebin "$FM_HOME/missing-codec")
  fm_fake_exit0 "$missing_codec" lavish-axi
  output=$(FM_TEST_NODE_UNAVAILABLE=1 "$runner" list) || fail "history listing failed with an unusable Node launcher"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" \
    "the failed Node launcher was retried per marker or per registered source"
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]1$" ||
    fail "the launcher failure replayed historical markers or hid the unmarked capture: $output"
  printf '%s\n' "$output" | grep -Eq "$second_sid.*[[:blank:]]0$" || fail "list omitted the second registered source"
  assert_absent "$inbox/.pending/.legacy-checked-assignments" "the failed launcher marked history as classified"
  unlink "$FM_TEST_DECODE_CALLS"

  output=$(PATH="$missing_codec:$PATH" "$runner" list) || fail "history listing failed without the Lavish codec"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" \
    "cold discovery without the codec relaunched the decoder for historical markers"
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]1$" ||
    fail "the outage replayed historical markers or hid the unmarked capture: $output"
  assert_absent "$inbox/.pending/.legacy-checked-assignments" "the outage marked history as classified"
  assert_present "$inbox/.pending/$sid.4" "the outage removed an unresolved indexed capture"
  unlink "$FM_TEST_DECODE_CALLS"
  output=$(FM_TEST_NODE_UNAVAILABLE=1 "$runner" reconcile) || fail "reconcile failed with an unusable Node launcher"
  assert_contains "$output" 'published=1' "reconcile replayed historical wakes or hid the unmarked capture"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" \
    "reconcile retried the launcher while publishing wakes"
  unlink "$inbox/.pending/$sid.4"
  unlink "$FM_TEST_DECODE_CALLS"

  output=$("$runner" list) || fail "could not discover legacy board captures"
  assert_present "$FM_TEST_DECODE_CALLS" "first legacy discovery accepted a marker without decoding"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" \
    "cold discovery needs only one decoder for 3000 ordinary Lavish markers"
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]1$" ||
    fail "history recovery should leave only the unmarked capture pending: $output"
  unlink "$FM_TEST_DECODE_CALLS"

  assert_present "$inbox/.pending/.legacy-checked-assignments" "the history checkpoint did not commit"
  : > "$inbox/.pending/$sid.4"
  : > "$inbox/.pending/$sid.5"
  output=$(FM_TEST_NODE_UNAVAILABLE=1 "$runner" list) || fail "history listing failed after checkpoint interruption"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" "list retried indexed markers after checkpoint interruption"
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]1$" || fail "list reopened indexed history during the outage: $output"
  unlink "$FM_TEST_DECODE_CALLS"
  output=$(FM_TEST_NODE_UNAVAILABLE=1 "$runner" reconcile) || fail "reconcile failed after checkpoint interruption"
  assert_contains "$output" 'published=1' "reconcile replayed indexed history during the outage"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" "reconcile retried indexed markers after checkpoint interruption"
  assert_present "$inbox/.pending/$sid.4" "the outage discarded an unresolved indexed marker"
  unlink "$FM_TEST_DECODE_CALLS"
  "$runner" list >/dev/null || fail "history did not retry indexed markers once Node returned"
  assert_equals 1 "$(wc -l < "$FM_TEST_DECODE_CALLS" | tr -d '[:space:]')" "recovery did not batch the indexed markers"
  assert_absent "$inbox/.pending/$sid.4" "history did not prune the first verified indexed marker"
  assert_absent "$inbox/.pending/$sid.5" "history did not prune the second verified indexed marker"
  unlink "$FM_TEST_DECODE_CALLS"

  cp "$old.adapter" "$inbox/offline.1.adapter"
  cp "$old.result" "$inbox/offline.1.result"
  output=$("$runner" list) || fail "could not discover a later unhandled capture"
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]1$" ||
    fail "the original unmarked capture was skipped: $output"
  assert_present "$inbox/.pending/offline.1" "history discovery missed the new offline capture"
  assert_absent "$FM_TEST_DECODE_CALLS" "discovering the new capture decoded acknowledged history again"

  cp "$old.adapter" "$late.adapter"
  cat > "$late.result" <<'EOF'
session:
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  1,"Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"export-check\",\"owner\":\"(main)\",\"agent\":\"rakazo\"}",form,choice,Send help
next_step: Review the feedback
EOF
  : > "$late.handled"
  touch -t 200001010000 "$late.adapter" "$late.result" "$late.handled"
  output=$("$runner" list) || fail "could not discover the backdated legacy capture"
  assert_present "$FM_TEST_DECODE_CALLS" "a newly discovered legacy marker skipped proof checking"
  printf '%s\n' "$output" | grep -Eq "$sid.*[[:blank:]]2$" ||
    fail "the backdated legacy marker hid an orphaned assignment capture: $output"
  output=$("$runner" handled "$sid" 3 2>&1) || rc=$?
  assert_equals 1 "$rc" "plain handled trusted a legacy marker for an orphaned assignment: $output"
  assert_contains "$output" "trusted chat" "orphaned assignments did not reach the protected outcome guard"
  assert_equals "handled: $sid 2" "$("$runner" handled "$sid" 2)" \
    "the orphaned source blocked ordinary feedback"
  pass "legacy scan rechecks discovered markers without decoding acknowledged history"
)

test_incomplete_lavish_rows_do_not_reach_choice_intake() {
  local capture adapter view assignments rc
  fm_test_require_lavish_codec "Bearings partial capture decoding" || return 0
  adapter="$ROOT/bin/fm-procevent-lavish.sh"
  cat > "$TMP_ROOT/partial-expanded" <<'EOF'
session:
  status: feedback
prompts[2]:
  - uid: kept
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"kept\",\"owner\":\"(main)\",\"agent\":\"spur\"}"
    selector: form
    tag: choice
    text: Kept assignment
  - uid: cut-off
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"cut-off\",\"owner\":\"(main)\",\"agent\":\"spur\"}"
    tag: choice
    text: Missing selector
next_step: Review the feedback
EOF
  cat > "$TMP_ROOT/partial-expanded-value" <<'EOF'
session:
  status: feedback
prompts[2]:
  - uid: kept
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"kept\",\"owner\":\"(main)\",\"agent\":\"spur\"}"
    selector: form
    tag: choice
    text: Kept assignment
  - uid: cut-off
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"cut-off\",\"owner\":\"(main)\",\"agent\":\"spur\"}"
    selector: form
    tag: choice
    text: "Incomplete
EOF
  cat > "$TMP_ROOT/partial-tabular" <<'EOF'
session:
  status: feedback
prompts[2]{uid,prompt,selector,tag,text}:
  kept,"Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"kept\",\"owner\":\"(main)\",\"agent\":\"spur\"}",form,choice,Kept assignment
  cut-off,"Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"cut-off\",\"owner\":\"(main)\",\"agent\":\"spur\"}",form,choice,"Incomplete
EOF
  cat > "$TMP_ROOT/partial-target" <<'EOF'
session:
  status: feedback
prompts[2]:
  - uid: kept
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"kept\",\"owner\":\"(main)\",\"agent\":\"spur\"}"
    selector: form
    tag: choice
    text: Kept assignment
  - uid: cut-off
    prompt: "Context data: {\"schema\":\"fm-bearings-assignment.v1\",\"question\":\"cut-off\",\"owner\":\"(main)\",\"agent\":\"spur\"}"
    selector: form
    tag: choice
    text: Cut-off assignment
    target:
      type: layout-warnings
      warnings[2]{id,selector}:
        fix-1,body
EOF
  for capture in "$TMP_ROOT"/partial-*; do
    rc=0
    view=$("$adapter" read "$capture") || rc=$?
    assert_equals 3 "$rc" "partial capture did not report an incomplete read: $capture"
    assert_contains "$view" $'declared_items: 2\npresented_items: 1' "partial capture did not isolate the complete row: $capture"
    assert_contains "$view" "complete: no" "partial capture was certified complete: $capture"
    assignments=$("$adapter" assignments "$capture" extra) || fail "an extra argument changed the assignment projection"
    printf '%s\n' "$assignments" | jq -se '. == [{question:"kept",owner:"(main)",agent:"spur"}]' >/dev/null ||
      fail "partial capture did not isolate the complete assignment: $assignments"
  done
  pass "partial expanded and tabular rows are reported and excluded from choice intake"
}

test_feedback_requires_a_declared_prompt_block() {
  local capture adapter view rc=0
  fm_test_require_lavish_codec "Bearings prompt block framing" || return 0
  capture="$TMP_ROOT/feedback-frame"
  adapter="$ROOT/bin/fm-procevent-lavish.sh"
  printf 'session:\n  status: feedback\ndom_snapshot: ""\n' > "$capture"
  view=$("$adapter" read "$capture") || rc=$?
  assert_equals 3 "$rc" "capture without a prompt header did not report an incomplete read"
  assert_contains "$view" "declared_items: unknown" "missing prompt block appeared empty"
  assert_contains "$view" "complete: no" "feedback without a prompt header appeared complete"

  printf 'prompts: []\nnext_step: Review the feedback\n' >> "$capture"
  view=$("$adapter" read "$capture") || fail "feedback with an empty array could not be presented"
  assert_contains "$view" $'declared_items: 0\npresented_items: 0\nmalformed_items: 0\ncomplete: yes' \
    "explicit empty Lavish prompt array did not produce a complete empty view"
  pass "Lavish feedback distinguishes an explicit empty array from a missing prompt block"
}

test_every_charted_badge_opens_its_row() {
  local home out
  home=$(make_home badge-opens)
  out=$(render "$home" '[
    {"id":"ready-one","repo":"sample","title":"Ready","reason":"ready to start when you want it","dispatchable":true},
    {"id":"gated-one","repo":"sample","title":"Gated","reason":"until 2026-09-02","dispatchable":false},
    {"id":"warn-one","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]')
  printf '%s' "$out" | jq -e '
    (.charted | length) == 3
      and all(.charted[]; (.badges | length) == 1 and .badges[0].expands
        and .detailHidden and .opens and (.detail | length) > 0)
  ' >/dev/null || fail "a charted badge was not a control that opens its explanation: $out"
  pass "every charted badge is a control that opens a closed explanation"
}

test_ready_work_says_ready_rather_than_waiting() {
  local home out
  home=$(make_home ready-badge)
  out=$(render "$home" '[
    {"id":"ready-one","repo":"sample","title":"Ready work","reason":"ready to start when you want it","dispatchable":true}
  ]')
  printf '%s' "$out" | jq -e '
    .charted[0] | [.badges[] | .text] == ["ready"] and .pickable
      and (.sub | startswith("ready to start"))
      and (.detail | test("Nothing is holding this back"))
  ' >/dev/null || fail "work with nothing holding it was not shown as ready: $out"
  pass "work with nothing holding it reads ready, not waiting"
}

test_a_date_the_captain_set_is_explained_as_their_date() {
  local home out
  home=$(make_home dated-why)
  out=$(render "$home" '[
    {"id":"takeout-export-20260819","repo":null,"title":"Request the mail export",
     "reason":"until 2026-09-02: Captain chose later on the export","dispatchable":false,"filed":"2026-08-19"}
  ]')
  printf '%s' "$out" | jq -e '
    .charted[0] | [.badges[] | .text] == ["waiting"]
      and (.sub == "until 2 Sep, a date you set")
      and (.detail | test("Waiting on a date you set: Wednesday 2 September \\(in 7 days\\)"))
      and (.detail | test("Nothing is needed from you before that"))
      and (.detail | test("why Captain chose later on the export"))
      and (.detail | test("filed Wednesday 19 August \\(7 days ago\\)"))
  ' >/dev/null || fail "a captain-set date was not explained in plain words: $out"
  pass "a dated hold says it waits on a date the captain set, and when"
}

test_a_long_held_answer_says_it_waits_on_the_captain() {
  local home out
  home=$(make_home aged-why)
  out=$(render "$home" '[
    {"id":"keep-export-20260801","repo":"sample","title":"Keep the old export",
     "reason":"held 12d: whether to keep the old export","dispatchable":false}
  ]')
  printf '%s' "$out" | jq -e '
    .charted[0] | (.detail | test("Waiting on your answer"))
      and (.detail | test("12 days"))
      and (.detail | test("about whether to keep the old export"))
  ' >/dev/null || fail "a long-held captain answer did not say it waits on the captain: $out"
  pass "an aged hold says it is waiting on the captain's own answer"
}

test_a_blocked_row_names_the_blocking_work_in_words_never_by_id() {
  local home out
  home=$(make_home blocked-why)
  out=$(render_board "$home" '[
    {"id":"catalog-dedupe-20260810","repo":"sample","name":"Deduplicate the catalog",
     "state":"working","kind":"ship","doing":"implementing"}
  ]' '[
    {"id":"search-courier-20260815","repo":"sample","title":"Catalog search courier",
     "reason":"blocked-by catalog-dedupe-20260810","dispatchable":false},
    {"id":"reply-path-20260816","repo":"sample","title":"Inbound reply path",
     "reason":"blocked on session-token-20260812: needs the token work first","dispatchable":false},
    {"id":"export-cleanup-20260817","repo":"sample","title":"Export cleanup",
     "reason":"blocked-by schema-freeze-20260805,search-courier-20260815 +2 more","dispatchable":false}
  ]' 0 0 '[
    {"id":"schema-freeze-20260805","repo":"sample","what":"Freeze the export schema","owner":"firstmate"}
  ]')
  printf '%s' "$out" | jq -e '
    ([.charted[] | .title] == ["Catalog search courier", "Inbound reply path", "Export cleanup"])
      and (.charted[0] | (.detail | test("Waiting on other work to finish first"))
        and (.detail | test("once \u201cDeduplicate the catalog\u201d \\(underway now\\) is done"))
        and (.sub | startswith("waiting for \u201cDeduplicate the catalog\u201d")))
      and (.charted[1] | (.detail | test("once \u201csession token\u201d is done"))
        and (.detail | test("why needs the token work first")))
      and (.charted[2] | (.detail | test("\u201cFreeze the export schema\u201d \\(recently landed\\)"))
        and (.detail | test("\u201cCatalog search courier\u201d \\(still queued\\)"))
        and (.detail | test("and 2 other pieces of work are done")))
      and ([.charted[] | .detail, .sub] | all(test("[a-z]-2026[0-9]{4}") | not))
  ' >/dev/null || fail "a blocked row did not name its blocking work in plain words: $out"
  pass "a blocked row names the work it waits on by title or in words, never by id"
}

test_overflow_queued_rows_are_revealed_in_place() {
  local home out rows
  home=$(make_home overflow)
  rows=$(jq -n '[range(1; 12) | {id:("queued-\(.)"), repo:"sample", title:("Queued \(.)"),
    reason:"ready to start when you want it", dispatchable:true,
    filed:("2026-08-" + (if . < 10 then "0\(.)" else "\(.)" end))}]
    + [{id:"warn-one", repo:"sample", title:"Home unreadable",
        reason:"current home state unavailable", dispatchable:false, kind:"warning"}]')
  out=$(render "$home" "$rows")
  printf '%s' "$out" | jq -e '
    (.charted | length) == 12
      and ([.charted[] | select(.collapsed | not) | .title]
        == ["Queued 11", "Queued 10", "Queued 9", "Queued 8", "Queued 7", "Queued 6",
            "Queued 5", "Queued 4", "Home unreadable"])
      and ([.charted[] | select(.collapsed) | .title] == ["Queued 3", "Queued 2", "Queued 1"])
      and (.reveal == [{"text":"Show 3 more queued","after":"Show fewer"}])
      and ([.revealed[] | select(.collapsed)] | length) == 0
      and (.more == [])
  ' >/dev/null || fail "overflow queued work was not revealed in place: $out"
  [ "$(charted_next_count "$out")" = 11 ] \
    || fail "collapsing overflow changed the charted next tally: $out"
  pass "overflow queued work collapses behind one control that reveals it in place, and warnings never collapse"
}


# --- Companion detail page and canvas export ---------------------------------

DETAIL_HARNESS="$ROOT/tests/assets/bearings-detail-harness.py"

# Build the board from a full payload file, with an optional config directory,
# and print the build output.
build_payload() {  # <home> <payload.json> [config-dir]
  local home=$1 data=$2 config=${3:-$1/config}
  mkdir -p "$config"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$BOARD" build "$data" 2>"$home/build.err" || fail "the board did not build: $(cat "$home/build.err")"
}

detail_of() {  # <home>
  python3 -I "$DETAIL_HARNESS" detail "$1/.lavish/bearings-detail.html" \
    || fail "the detail page could not be read"
}

# One payload carrying every kind of Charted Next and Recently Landed row the
# detail page must spell out, with the new detail fields set and omitted.
write_detail_payload() {  # <home>
  mkdir -p "$1/config"
  mkdir -p "$1/data/blocked row"
  printf 'A recorded report\n' > "$1/data/blocked row/\"&? report.md"
  jq -n '{
    schema:"fm-bearings-board.v1", home:"detail-home", generated:"2026-08-26T00:00Z",
    prs_live:false, captains_call:[],
    underway:[{id:"live-work", repo:"sample", name:"Rewire the ledger", state:"working", doing:"tests", kind:"ship"}],
    charted:[
      {id:"blocked-row", repo:"sample", title:"Ship the second step",
       reason:"blocked-by live-work,first-step: needs the ledger", dispatchable:false,
       filed:"2026-08-20", waits_since:"2026-08-21", owner:"(main)",
       blockers:[{id:"live-work", title:null}, {id:"first-step", title:"Land the first step"}, {id:"gone-work"}],
       pr_url:"https://github.com/example/sample/pull/12", report:"data/blocked row/\"&? report.md"},
      {id:"ready-row", repo:"sample", title:"Ready queued work", reason:"", dispatchable:true,
       filed:"2026-08-24", owner:"mate-one"},
      {id:"warn-row", repo:null, title:"Main inventory integrity", reason:"main inventory",
       dispatchable:false, kind:"warning", filed:null}
    ],
    charted_more:2,
    landed:[
      {id:"landed-one", repo:"sample", what:"Shipped the board links", owner:"(main)",
       pr_url:"https://github.com/example/sample/pull/9", filed:"2026-08-10", landed_on:"2026-08-25",
       report:null},
      {id:"landed-two", repo:"sample", what:"Finished the ledger scout", owner:"mate-one",
       report:"https://example.com/reports/ledger"}
    ]}' > "$1/payload.json"
}

test_the_detail_page_spells_out_every_charted_and_landed_row() {
  local home out d
  home=$(make_home detail-page)
  write_detail_payload "$home"
  out=$(build_payload "$home" "$home/payload.json")
  assert_contains "$out" "detail: $home/.lavish/bearings-detail.html" "the build did not report the detail page"
  d=$(detail_of "$home")
  printf '%s' "$d" | jq -e --arg home "$home" '
    def fieldset: [.fields | keys[]] | sort
      == (["blockers","filed","owner","pr","report","since","waits-on","what"] | sort);
    .scripts == 0
    and (.sections.charted.items | map(.title)
      == ["Ready queued work", "Ship the second step", "Main inventory integrity"])
    and (.sections.landed.items | map(.title) == ["Shipped the board links", "Finished the ledger scout"])
    and ([.sections.charted.items[], .sections.landed.items[]] | all(fieldset))
    and (.sections.charted.items[1] | .anchor == "charted-blocked-row" and .badge == "waiting"
      and (.fields.what.text | test("Ship the second step")) and (.fields.what.text | test("sample"))
      and .fields["waits-on"].text == "Other work finishing first: needs the ledger"
      and .fields.since.label == "Waiting since" and .fields.since.text == "2026-08-21"
      and .fields.owner.text == "(main)"
      and .fields.blockers.text == "live-work Land the first step first-step gone-work"
      and .fields.report.text == ($home + "/data/blocked row/\"&? report.md")
      and .fields.report.links == [{href:"bearings-reports.html#charted-blocked-row",
                                   text:($home + "/data/blocked row/\"&? report.md")}]
      and .fields.pr.links == [{href:"https://github.com/example/sample/pull/12", text:"https://github.com/example/sample/pull/12"}]
      and .fields.filed.text == "2026-08-20")
    and (.sections.charted.items[0] | .badge == "ready"
      and .fields["waits-on"].text == "Nothing, it is ready to start"
      and .fields.since.text == "2026-08-24" and .fields.owner.text == "mate-one"
      and .fields.blockers.text == "None" and .fields.report.text == "Not recorded"
      and .fields.pr.text == "None recorded")
    and (.sections.charted.items[2] | .badge == "needs repair"
      and (.fields["waits-on"].text | test("records need repair"))
      and .fields.filed.text == "Not recorded" and .fields.owner.text == "Not recorded")
    and (.sections.charted.more | length == 1 and (.[0] | test("\\+2 more queued items were left out")))
    and (.sections.landed.items[0] | .badge == "landed" and .anchor == "landed-0"
      and .fields["waits-on"].text == "Nothing, it landed"
      and .fields.since.label == "Landed on" and .fields.since.text == "2026-08-25"
      and .fields.owner.text == "(main)" and .fields.filed.text == "2026-08-10"
      and .fields.pr.links[0].href == "https://github.com/example/sample/pull/9")
    and (.sections.landed.items[1] | .fields.since.text == "Not recorded"
      and .fields.report.links == [{href:"https://example.com/reports/ledger", text:"https://example.com/reports/ledger"}]
      and .fields.pr.text == "None recorded")
  ' >/dev/null || fail "the detail page did not spell out every row and field: $d"
  pass "the detail page shows every Charted Next and Recently Landed row with all eight facts"
}

test_the_detail_page_is_regenerated_on_every_build_and_states_empty_sections() {
  local home d
  home=$(make_home detail-rebuild)
  write_detail_payload "$home"
  build_payload "$home" "$home/payload.json" >/dev/null
  jq '.charted = [] | .charted_more = 0 | .landed = []' "$home/payload.json" > "$home/empty.json"
  build_payload "$home" "$home/empty.json" >/dev/null
  d=$(detail_of "$home")
  printf '%s' "$d" | jq -e '
    (.sections.charted.items | length) == 0 and (.sections.landed.items | length) == 0
      and .sections.charted.empty == "Nothing is queued."
      and .sections.landed.empty == "No recent completions are in the current baseline."
  ' >/dev/null || fail "a rebuild left stale rows or no empty state on the detail page: $d"
  jq '.charted = [{id:"warn-only", repo:null, title:"Main inventory integrity",
       reason:"main inventory", dispatchable:false, kind:"warning", filed:null}]
     | .charted_more = 0 | .landed = []' "$home/payload.json" > "$home/warn-only.json"
  build_payload "$home" "$home/warn-only.json" >/dev/null
  d=$(detail_of "$home")
  printf '%s' "$d" | jq -e '
    .sections.charted.empty == "Nothing is queued."
      and (.sections.charted.items | length) == 1
      and .sections.charted.items[0].badge == "needs repair"
  ' >/dev/null || fail "a warning-only detail page dropped its empty-queue notice or warning row: $d"
  jq 'del(.charted[0].blockers) | .charted = [.charted[0]]' "$home/payload.json" > "$home/no-blockers.json"
  build_payload "$home" "$home/no-blockers.json" >/dev/null
  d=$(detail_of "$home")
  printf '%s' "$d" | jq -e '
    .sections.charted.items[0].fields.blockers.text == "None"
  ' >/dev/null || fail "omitted blockers were inferred from reason prose: $d"
  pass "every build regenerates the detail page, including empty sections"
}

test_the_board_links_to_the_detail_page_from_its_nav_and_both_headers() {
  local home links
  home=$(make_home detail-links)
  write_detail_payload "$home"
  build_payload "$home" "$home/payload.json" >/dev/null
  links=$(python3 -I "$DETAIL_HARNESS" links "$home/.lavish/bearings-board.html") \
    || fail "the board links could not be read"
  printf '%s' "$links" | jq -e '
    [.[] | select(.href != null and (.href | startswith("bearings-detail.html")))] as $d
    | ($d | map({context, href}) | sort_by(.context))
        == ([{context:"nav", href:"bearings-detail.html"},
             {context:"Charted Next", href:"bearings-detail.html#charted"},
             {context:"Recently Landed", href:"bearings-detail.html#landed"}] | sort_by(.context))
      and ($d | all(.target == "_blank" and (.rel | test("noopener")) and .lavish_action == true))
  ' >/dev/null || fail "the board does not link the detail page from its nav and both headers: $links"
  # Relative links resolve to the sibling the build just wrote, from a file or
  # from the Lavish artifact route that serves the board directory.
  [ -f "$home/.lavish/bearings-detail.html" ] || fail "the linked detail page is not beside the board"
  python3 -I "$DETAIL_HARNESS" detail "$home/.lavish/bearings-detail.html" \
    | jq -e '.sections | has("charted") and has("landed")' >/dev/null \
    || fail "the linked anchors do not exist on the detail page"
  pass "the board nav and both section headers open the detail page and its section anchors"
}

test_hostile_titles_are_escaped_on_the_detail_page() {
  local home page d hostile='</script><script>alert(1)</script><img src=x onerror=alert(2)> & "quoted"'
  home=$(make_home detail-escape)
  write_detail_payload "$home"
  jq --arg h "$hostile" '
    .charted[0].title = $h | .charted[0].reason = $h
    | .charted[0].blockers[1].title = $h | .charted[0].owner = $h
    | .charted[0].report = $h | .landed[0].what = $h' "$home/payload.json" > "$home/hostile.json"
  build_payload "$home" "$home/hostile.json" >/dev/null
  page="$home/.lavish/bearings-detail.html"
  d=$(detail_of "$home")
  printf '%s' "$d" | jq -e --arg h "$hostile" '
    .scripts == 0
      and (.sections.charted.items | any(.title == $h and (.fields.blockers.text | contains($h))
        and .fields.owner.text == $h and (.fields["waits-on"].text | contains($h))))
      and (.sections.landed.items[0].title == $h)
      and ([.sections[].items[].fields[].links[]] | all(.href | startswith("https://") or startswith("bearings-reports.html#")))
  ' >/dev/null || fail "hostile text did not survive as inert text on the detail page: $d"
  if grep -qF '<img src=x' "$page" || grep -qiF '<script' "$page"; then
    fail "hostile markup reached the detail page unescaped"
  fi
  pass "hostile titles, notes, and paths render as inert text on the detail page"
}

test_remote_reports_are_plain_text_on_the_detail_page() {
  local home d remote_path='data/remote/<script>& report.md'
  home=$(make_home remote-reports)
  write_detail_payload "$home"
  jq --arg path "$remote_path" '
    .charted[0].report = $path | .charted[0].report_remote = true
    | .landed[0].report = $path | .landed[0].report_remote = true
  ' "$home/payload.json" > "$home/remote.json"
  build_payload "$home" "$home/remote.json" >/dev/null
  d=$(detail_of "$home")
  printf '%s' "$d" | jq -e --arg path "$remote_path" '
    .scripts == 0
      and (.sections.charted.items[1].fields.report
        | .text == ($path + " On remote host") and .links == [])
      and (.sections.landed.items[0].fields.report
        | .text == ($path + " On remote host") and .links == [])
  ' >/dev/null || fail "remote reports became local links or lost their host note: $d"
  pass "remote reports show their paths without local file links"
}

test_local_report_opens_from_the_served_detail_page() {
  local home d href
  home=$(make_home served-report)
  write_detail_payload "$home"
  printf '<script>alert(1)</script>\n' >> "$home/data/blocked row/\"&? report.md"
  build_payload "$home" "$home/payload.json" >/dev/null
  d=$(detail_of "$home")
  href=$(printf '%s' "$d" | jq -r '.sections.charted.items[1].fields.report.links[0].href')
  python3 - "$home/.lavish" "$href" <<'PY' || fail "the served detail page cannot open its local report"
import functools
import http.server
import sys
import threading
import urllib.parse
import urllib.request

directory, href = sys.argv[1:]
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)
with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    page_url = f"http://127.0.0.1:{server.server_port}/bearings-detail.html"
    with urllib.request.urlopen(page_url) as response:
        assert response.status == 200
    report_url = urllib.parse.urljoin(page_url, href)
    assert urllib.parse.urlparse(report_url).scheme == "http", report_url
    with urllib.request.urlopen(report_url) as response:
        assert response.status == 200
        report = response.read()
        assert b"A recorded report" in report
        assert b"&lt;script&gt;alert(1)&lt;/script&gt;" in report
        assert b"<script" not in report
    server.shutdown()
    thread.join()
PY
  pass "a local report opens over HTTP from the served detail page"
}

test_the_canvas_export_is_off_when_unconfigured() {
  local home out canvas_dir
  home=$(make_home canvas-off)
  write_detail_payload "$home"
  canvas_dir="$home/canvases"
  mkdir -p "$canvas_dir"
  out=$(build_payload "$home" "$home/payload.json")
  assert_contains "$out" "canvas: off" "an unconfigured build did not report the export off"
  : > "$home/config/bearings-canvas-dir"
  out=$(build_payload "$home" "$home/payload.json")
  assert_contains "$out" "canvas: off" "an empty config did not keep the export off"
  printf '%s/missing\n' "$home" > "$home/config/bearings-canvas-dir"
  out=$(build_payload "$home" "$home/payload.json")
  assert_contains "$out" "canvas: off (configured directory does not exist" "a missing directory did not keep the export off"
  [ ! -e "$home/missing" ] || fail "the export created the missing configured directory"
  [ -z "$(find "$canvas_dir" "$home/.lavish" -name '*.canvas.tsx' -print)" ] \
    || fail "an off export still wrote a canvas"
  pass "the canvas export writes nothing when its directory is unset, empty, or missing"
}

test_the_canvas_export_writes_exactly_one_file_in_its_directory() {
  # shellcheck disable=SC2016
  local home out dir after file hostile='</script>`${alert(1)}` {"x"} <b>bold</b> [spoof](javascript:alert(1))'
  home=$(make_home canvas-on)
  write_detail_payload "$home"
  jq --arg h "$hostile" '.charted[0].title = $h | .landed[0].what = $h' "$home/payload.json" > "$home/hostile.json"
  mkdir -p "$home/canvases"
  dir=$(cd "$home/canvases" && pwd -P)
  printf '# canvas export\n%s\n' "$dir" > "$home/config/bearings-canvas-dir"
  out=$(build_payload "$home" "$home/hostile.json")
  file="$dir/bearings-detail.canvas.tsx"
  assert_contains "$out" "canvas: $file" "the build did not report the canvas it wrote"
  [ "$(find "$dir" -mindepth 1 | wc -l | tr -d ' ')" = 1 ] || fail "the export did not write exactly one file: $(ls -A "$dir")"
  after=$(find "$home" -name '*.tsx' ! -path "$home/canvases/*" -print)
  [ -z "$after" ] || fail "the export wrote outside its directory: $after"
  # The embedded data is the same detail model the page renders, as one JSON
  # literal with angle brackets escaped, so hostile text stays inert data.
  node -e '
    const src = require("fs").readFileSync(process.argv[1], "utf8");
    const m = src.match(/const DETAIL: Detail =\n([\s\S]*?)\n;\n/);
    if (!m) { console.error("no data literal"); process.exit(1); }
    if (/[<>]/.test(m[1])) { console.error("unescaped angle bracket in JSON literal"); process.exit(1); }
    const d = JSON.parse(m[1]);
    const h = process.argv[2];
    const ok = d.charted.some((i) => i.title === h) && d.landed[0].title === h
      && d.charted.length === 3 && d.landed.length === 2;
    process.exit(ok ? 0 : 1);
  ' "$file" "$hostile" || fail "the canvas does not carry the detail rows as inert data"
  out=$(build_payload "$home" "$home/payload.json")
  [ "$(find "$dir" -mindepth 1 | wc -l | tr -d ' ')" = 1 ] || fail "a rebuild left extra files in the canvas directory"
  pass "a configured export writes exactly one canvas file, inside its directory, with inert data"
}

test_the_canvas_export_never_follows_a_planted_link_out_of_its_directory() {
  local home out dir outside outside_dir
  home=$(make_home canvas-link)
  write_detail_payload "$home"
  dir="$home/canvases"; outside="$home/outside.tsx"; outside_dir="$home/outside-dir"
  mkdir -p "$dir" "$outside_dir"
  printf 'keep\n' > "$outside"
  ln -s "$outside" "$dir/bearings-detail.canvas.tsx"
  printf '%s\n' "$dir" > "$home/config/bearings-canvas-dir"
  out=$(build_payload "$home" "$home/payload.json")
  [ "$(cat "$outside")" = keep ] || fail "the export wrote through a planted link"
  assert_contains "$(cat "$home/build.err")" "canvas-export-failed" "the refused export was not reported"
  [ -f "$home/.lavish/bearings-board.html" ] || fail "a refused canvas export stopped the board"

  ln -s "$outside_dir" "$home/canvases-symlink"
  printf '%s\n' "$home/canvases-symlink" > "$home/config/bearings-canvas-dir"
  out=$(build_payload "$home" "$home/payload.json")
  [ -z "$(ls -A "$outside_dir")" ] || fail "the export followed a symlinked canvas directory"
  assert_contains "$(cat "$home/build.err")" "configured directory is a symlink" "the symlinked directory refusal was not reported"
  pass "the canvas export refuses a planted link rather than writing outside its directory"
}

test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status
test_an_underway_identifier_label_is_not_replaced_by_run_status
test_charted_next_reads_newest_filed_first
test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order
test_charted_next_sorts_four_labeled_tiers_and_keeps_warnings_unranked
test_charted_next_disables_new_assignments_and_preserves_retained_requests
test_charted_helper_wake_requires_explicit_resolution || exit 1
test_bearings_acknowledgement_corpus || exit 1
test_guarded_lavish_retirement_matches_the_exact_registration || exit 1
test_bearings_legacy_scan_skips_unchanged_handled_history || exit 1
test_incomplete_lavish_rows_do_not_reach_choice_intake
test_feedback_requires_a_declared_prompt_block
test_a_warning_row_reads_as_a_repair_not_as_queued_work
test_warnings_are_excluded_from_the_charted_next_count
test_a_board_of_only_warnings_still_reports_nothing_queued
test_omitted_warnings_never_count_as_more_queued
test_an_omitted_kind_keeps_the_existing_queued_rendering
test_every_charted_badge_opens_its_row
test_ready_work_says_ready_rather_than_waiting
test_a_date_the_captain_set_is_explained_as_their_date
test_a_long_held_answer_says_it_waits_on_the_captain
test_a_blocked_row_names_the_blocking_work_in_words_never_by_id
test_overflow_queued_rows_are_revealed_in_place
test_the_detail_page_spells_out_every_charted_and_landed_row
test_the_detail_page_is_regenerated_on_every_build_and_states_empty_sections
test_the_board_links_to_the_detail_page_from_its_nav_and_both_headers
test_hostile_titles_are_escaped_on_the_detail_page
test_remote_reports_are_plain_text_on_the_detail_page
test_local_report_opens_from_the_served_detail_page
test_the_canvas_export_is_off_when_unconfigured
test_the_canvas_export_writes_exactly_one_file_in_its_directory
test_the_canvas_export_never_follows_a_planted_link_out_of_its_directory
