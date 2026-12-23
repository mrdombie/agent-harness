#!/usr/bin/env bash
# review-own-answer.test.sh — the review is the reviewer's OWN answer, and it raises only
# harm on the closed list.
#
# The brief runs `code-review` through a Skill call, and the CLI runs that skill in a
# context of its own. It usually ends on the answer tool there, so the session is handed
# "Skill execution completed" and no review, looks for a minute by hand and answers for
# itself. Measured over 1,770 stored review transcripts: 1,529 sessions (86%) were handed
# no review, 10,410 of the reviewer's 12,071 findings never reached the answer, and 496
# reviews answered SHIP while the reviewer's own answer held a Critical or a Major.
#
# So: the reviewer's own answer is the review; the session's answer stands only when the
# review reached it as text; a reviewer that left neither is run again, never asked about.
# So is one that reported nothing and opened no file the change touches (41 stored
# reviews, 38 of them on one CLI version, handed the bare trunk as the thing to review).
# And the reviewer is handed the range the driver itself diffed, so there is a change in
# front of it.
# And the contract's closed list (wrong data, a security hole, lost work, an unapproved
# publish) is all a finding can be: the reviewer does not grade, the driver grades each
# one Critical.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fix_real_briefs
. "$HERE/../steps/review.sh" || exit 1
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX/sf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX/pl"
chmod +x "$FIX/sf" "$FIX/pl"
export DRIVER_SCREEN_FINDINGS="$FIX/sf" DRIVER_POLISH_LIST="$FIX/pl" SWEEP_QUEUE="$FIX/sweep.jsonl"

tree() { # <ticket> — a branch whose change touches a.sh
  git -C "$REPO" worktree add -q "$FIX/ro$1" -b "tkt-$1/work" develop
  printf 'a\n' > "$FIX/ro$1/a.sh"; git -C "$FIX/ro$1" add -A; git -C "$FIX/ro$1" commit -qm "feat: a"
  driver_state_init "$1" --worktree "$FIX/ro$1" --branch "tkt-$1/work"
  fix_issue "$1" OPEN "status:claimed,P1"
}
rj()     { printf '%s/steps/review.json' "$(driver_state_dir "$1")"; }
ids()    { jq -r '[.findings[]?.id] | join(" ")' "$(rj "$1")" 2>/dev/null; }
grades() { jq -r '[.findings[]?.grade] | join(" ")' "$(rj "$1")"; }
calls()  { grep -c '^review$' "$CLAUDE_LOG"; }

ans() { # <verdict> [findings json array] — an answer to the review contract
  jq -nc --arg v "$1" --argjson f "${2:-[]}" '{step: "review", skills: ["code-review"], status: "reviewed", round: 1,
    verdict: $v, panel: {skill: "code-review", effort: "high"}, findings: $f}'
}
H1='{"id":"h1","file":"a.sh","line":1,"harm":"lost-work","tag":"important","summary":"a failed save clears the draft","reason":"the person clicks Save, it fails, and the draft they wrote is gone","fix":"clear the draft only once the save has succeeded"}'
H2='{"id":"h2","file":"a.sh","line":1,"harm":"wrong-data","tag":"important","summary":"the total counts a refunded order","reason":"the person reads a revenue figure that is too high","fix":"leave refunded orders out of the sum"}'
STOP='{"id":"p1","file":"a.sh","line":1,"harm":"person-stop","tag":"important","summary":"the reviewer on the pull request said the export leaks emails","reason":"a person stopped this change and it still does what they named","fix":"take the address column out of the export"}'

# THE TRANSCRIPT, in the shape `claude -p --output-format stream-json` writes it (read
# off the stored ones): the session's Skill call, the reviewer's events each carrying
# that call's id in parent_tool_use_id, the Skill result the session is handed, then the
# session's own answer.
#
# reviewer <n> <handed text> [<answer> <ok|refused>]… — one Skill call and the context
# it ran in. Its one command is the diff of the range it was handed; SAW is what that
# printed (default: the change, which touches a.sh). <handed text> empty: the reviewer ended on a tool call, so the CLI hands
# the session "Skill execution completed". Each <answer> is a call of the answer tool
# in the reviewer's own context, accepted or refused by it.
reviewer() {
  local n="$1" text="$2" sk="toolu_skill$1" i=0 own how; shift 2
  jq -nc --arg id "$sk" '{type: "assistant", parent_tool_use_id: null, message: {role: "assistant", content: [
      {type: "tool_use", id: $id, name: "Skill", input: {skill: "code-review", args: "high develop...HEAD"}}]}}'
  jq -nc --arg id "$sk" '{type: "system", subtype: "task_started", tool_use_id: $id, task_type: "local_agent", spawn_depth: 1}'
  jq -nc --arg id "$sk" '{type: "user", parent_tool_use_id: $id, message: {role: "user", content: [
      {type: "text", text: "Review target: `develop...HEAD`\n\nYou are reviewing for recall at high effort."}]}}'
  jq -nc --arg id "$sk" '{type: "assistant", parent_tool_use_id: $id, message: {role: "assistant", content: [
      {type: "tool_use", id: ($id + "-bash"), name: "Bash", input: {command: "git diff develop...HEAD"}}]}}'
  jq -nc --arg id "$sk" --arg saw "${SAW-diff --git a/a.sh b/a.sh}" '{type: "user", parent_tool_use_id: $id, message: {role: "user", content: [
      {type: "tool_result", tool_use_id: ($id + "-bash"), content: $saw}]}}'
  while [ "$#" -ge 2 ]; do
    own="$1"; how="$2"; shift 2; i=$((i + 1))
    jq -nc --arg id "$sk" --arg so "$sk-so$i" --argjson a "$own" '{type: "assistant", parent_tool_use_id: $id,
        message: {role: "assistant", content: [{type: "tool_use", id: $so, name: "StructuredOutput", input: $a}]}}'
    if [ "$how" = ok ]; then
      jq -nc --arg id "$sk" --arg so "$sk-so$i" '{type: "user", parent_tool_use_id: $id, message: {role: "user", content: [
          {type: "tool_result", tool_use_id: $so, content: "Structured output provided successfully"}]}}'
    else
      jq -nc --arg id "$sk" --arg so "$sk-so$i" '{type: "user", parent_tool_use_id: $id, message: {role: "user", content: [
          {type: "tool_result", tool_use_id: $so, is_error: true, content: "Output does not match required schema"}]}}'
    fi
  done
  jq -nc --arg id "$sk" --arg r "${text:-Skill execution completed}" '{type: "user", parent_tool_use_id: null,
      message: {role: "user", content: [{type: "tool_result", tool_use_id: $id,
        content: ("<tools-used-before-summary>Bash, StructuredOutput</tools-used-before-summary>\nSkill \"code-review\" completed (forked execution).\n\nResult:\n" + $r)}]},
      tool_use_result: {success: true, commandName: "code-review", status: "forked", result: $r}}'
}
# session <answer> — the session's own answer, last.
session() {
  jq -nc --argjson a "$1" '{type: "assistant", parent_tool_use_id: null, message: {role: "assistant", content: [
      {type: "tool_use", id: "toolu_session_so", name: "StructuredOutput", input: $a}]}}'
  jq -nc --argjson a "$1" '{type: "result", subtype: "success", is_error: false, num_turns: 4, result: "", structured_output: $a}'
}
sent() { : > "$CLAUDE_LOG"; cat > "$FIX/ai/review.jsonl"; }

echo "--- the reviewer's own answer is the review, not the session's ---"
tree 801
{ reviewer 1 "" "$(ans BLOCKED "[$H1,$H2]")" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 801 2>&1) || rc=$?
want "work goes back on what the reviewer found"       "$DRIVER_E_REWORK" "$rc"
want "  both of its findings are the review"           "h1 h2" "$(ids 801)"
want_in "  and the run says whose answer it read"      "the reviewer answered in its own context with 2 finding\(s\)" "$out"
want "  the hunter's record is the reviewer's answer"  "2" "$(jq -r '.findings | length' "$(driver_state_dir 801)/steps/review-hunter.json")"

echo "--- the driver grades: every harm on the closed list is a Critical ---"
want "the reviewer sent no grade and each finding has one" "critical critical" "$(grades 801)"
want "  its harm is kept beside it"                        "lost-work wrong-data" "$(jq -r '[.findings[].harm] | join(" ")' "$(rj 801)")"

echo "--- a session that finds something the reviewer did not is not read ---"
tree 802
{ reviewer 1 "" "$(ans SHIP)" ok; session "$(ans BLOCKED "[$H1]")"; } | sent
rc=0; out=$(driver_step_review 802 2>&1) || rc=$?
want "the reviewer's clean answer ships"               "0" "$rc"
want "  with nothing on it"                            "SHIP 0" "$(jq -r '"\(.verdict) \(.findings | length)"' "$(rj 802)")"

echo "--- the verdict is read off the reviewer's findings, never typed beside them ---"
# The reviewer never sees the brief; it has the answer tool's schema and nothing that
# says SHIP beside harm is refused. Its findings are the fact, so the verdict is derived.
tree 803
{ reviewer 1 "" "$(ans SHIP "[$H1]")" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 803 2>&1) || rc=$?
want "SHIP typed beside harm still sends the work back" "$DRIVER_E_REWORK" "$rc"
want_in "  and the run says the verdict was read off the findings" "its verdict is read off its findings: BLOCKED, not the SHIP it typed" "$out"
want "  nobody was asked again for a tidier answer"     "1" "$(calls)"

echo "--- the skills are read off the session's Skill calls, never typed by a reviewer that ran none ---"
# In its own context the reviewer invoked no skill, and says so: `skills: []`. It cannot
# know which skill it is running under. The session's Skill call is in the transcript, so
# the record names it; a review is never parked as unreadable for a list the reviewer
# could not have filled in (#936: one ticket parked twice on it in an evening).
tree 821
{ reviewer 1 "" "$(ans SHIP | jq -c '.skills = []')" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 821 2>&1) || rc=$?
want "a clean answer that lists no skill still ships"   "0" "$rc"
want "  the record names the skill the session called"  "code-review" "$(jq -r '.skills | join(" ")' "$(driver_state_dir 821)/steps/review-hunter.json")"
want "  nobody was asked again for a tidier answer"     "1" "$(calls)"
tree 822
{ reviewer 1 "" "$(ans BLOCKED "[$H1]" | jq -c '.skills = ["made-up"]')" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 822 2>&1) || rc=$?
want "a skill the reviewer typed and nobody called is not kept" "code-review" "$(jq -r '.skills | join(" ")' "$(driver_state_dir 822)/steps/review-hunter.json")"
want "  and its finding still sends the work back"      "$DRIVER_E_REWORK" "$rc"

echo "--- a review that reached the session as text: the session's answer stands ---"
tree 804
{ reviewer 1 "One defect: a failed save clears the draft (a.sh:1)."; session "$(ans BLOCKED "[$H1]")"; } | sent
rc=0; out=$(driver_step_review 804 2>&1) || rc=$?
want "the session reports what it was handed"          "$DRIVER_E_REWORK" "$rc"
want "  and that is the review"                        "h1" "$(ids 804)"

echo "--- a reviewer that left nothing is run again, and then it is the machine's ---"
tree 805
{ reviewer 1 ""; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 805 2>&1) || rc=$?
want "the session's SHIP is never read as a review"    "$DRIVER_E_MACHINE" "$rc"
want_in "  it says the reviewer had not reported"      "the reviewer had not reported" "$out"
want "  the review ran twice, and the session was not asked again" "2" "$(calls)"
want "  no round is counted"                           "0" "$(driver_state_count 805 review)"
want_in "  parked as the machine's"                    "machine fault" "$(driver_state_get 805 park_note)"

echo "--- the reviewer is handed the range the driver read, never the bare trunk ---"
want "the target is the change since it left the trunk" "develop...HEAD" "$(cat "$(driver_state_dir 801)/steps/review.facts/TARGET")"
want "  and the paths that range touches are written down" "a.sh" "$(cat "$(driver_state_dir 801)/steps/review.asked.txt")"

echo "--- a reviewer that says it reviewed nothing is run again, never read as clean ---"
# What 38 of 64 reviewers answered on one CLI version, handed the trunk as their target.
GAVE_UP=$(ans SHIP | jq -c '.status = "park" | .question = "git diff origin/HEAD...develop is empty: there was no change to review"')
tree 812
{ SAW="" reviewer 1 "" "$GAVE_UP" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 812 2>&1) || rc=$?
want "its SHIP with nothing on it is not a review"     "$DRIVER_E_MACHINE" "$rc"
want_in "  the run says the change was not read, in the reviewer's words" "the reviewer did not read the change — the reviewer reported nothing, and nothing it ran or read names a file this change touches; it said: git diff origin/HEAD...develop is empty" "$out"
want "  the review ran twice"                          "2" "$(calls)"
want "  no round is counted"                           "0" "$(driver_state_count 812 review)"

echo "--- a clean answer from a reviewer that opened none of the change is no review ---"
tree 813
{ SAW="" reviewer 1 "" "$(ans SHIP)" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 813 2>&1) || rc=$?
want "nothing reported and nothing opened: run again, then the machine's" "$DRIVER_E_MACHINE" "$rc"
want_in "  the run says why"                           "nothing it ran or read names a file this change touches" "$out"
tree 814
{ SAW="" reviewer 1 "" "$(ans BLOCKED "[$H1]")" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 814 2>&1) || rc=$?
want "a finding is never set aside for it"             "$DRIVER_E_REWORK h1" "$rc $(ids 814)"
# A reviewer that opened the change and has a question for a person: the question stands.
tree 815
{ reviewer 1 "" "$(ans BLOCKED "[$H1]" | jq -c '.status = "park" | .question = "develop already carries this same edit: close the ticket as already fixed?"')" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 815 2>&1) || rc=$?
want "a reviewer's own question, having read the change, is asked" "$DRIVER_E_QUESTION" "$rc"

echo "--- an answer the tool refused is not the reviewer's answer ---"
tree 806
{ reviewer 1 "" "$(ans BLOCKED "[$H1,$H2]")" refused "$(ans BLOCKED "[$H2]")" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 806 2>&1) || rc=$?
want "the accepted answer is the one read"             "h2" "$(ids 806)"
tree 807
{ reviewer 1 "" "$(ans BLOCKED "[$H1]")" refused; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 807 2>&1) || rc=$?
want "only a refused answer: the reviewer left nothing" "$DRIVER_E_MACHINE" "$rc"

echo "--- a review the session ran twice: the last run is the review ---"
tree 808
{ reviewer 1 "" "$(ans BLOCKED "[$H1]")" ok; reviewer 2 "" "$(ans SHIP)" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 808 2>&1) || rc=$?
want "the second run's clean answer ships"             "0 SHIP" "$rc $(jq -r .verdict "$(rj 808)")"

echo "--- a person's stop is raised only when a person stopped it ---"
tree 809
{ reviewer 1 "" "$(ans BLOCKED "[$STOP]")" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 809 2>&1) || rc=$?
want "with no stop, it names nothing on the list"      "0 SHIP 0" "$rc $(jq -r '"\(.verdict) \(.findings | length)"' "$(rj 809)")"
want_in "  and the drop is said"                       "no person has stopped this change" "$out"
tree 810
echo 1 > "$FIX/person-stop.rc"; printf 'the export leaks emails\n' > "$FIX/person-stop.out"
{ reviewer 1 "" "$(ans BLOCKED "[$STOP]")" ok; session "$(ans SHIP)"; } | sent
rc=0; out=$(driver_step_review 810 2>&1) || rc=$?
rm -f "$FIX/person-stop.rc" "$FIX/person-stop.out"
want "with a stop standing, it goes back"              "$DRIVER_E_REWORK p1" "$rc $(ids 810)"

echo "--- the closed list is in the schema the reviewer is bound to ---"
# The reviewer runs in its own context and never reads the brief: the answer tool's
# schema is the one thing of ours it is given. So the list lives there.
schema="$FIX/claude-schema-review.json"
want "harm is one of the closed list" "wrong-data security lost-work unapproved-publish person-stop" \
  "$(jq -r '.properties.findings.items.properties.harm.enum | join(" ")' "$schema")"
want "  and every finding must name it" "true" "$(jq -r '.properties.findings.items.required | index("harm") != null' "$schema")"
want "  the reviewer is given no grade to pick" "false" "$(jq -r '.properties.findings.items.properties | has("grade")' "$schema")"
want "  nor a field of its own to add" "false" "$(jq -r '.properties.findings.items.additionalProperties' "$schema")"

echo "--- a session with no reviewer context of its own is read as it always was ---"
tree 811
fix_ai review "$(ans BLOCKED "[$H1]")" code-review
rc=0; out=$(driver_step_review 811 2>&1) || rc=$?
want "its answer is the review"                        "$DRIVER_E_REWORK h1" "$rc $(ids 811)"

echo "--- plants: each guard out of a copy of the kit, its case fails ---"
KIT="$FIX/kit"; N=850
kit_copy() { rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"; }
in_kit() { # <ticket> — the review step run from the copy of the kit
  local rc=0
  DRIVER_BRIEFS="$KIT/briefs" DRIVER_SCHEMAS="$KIT/briefs/schemas" DRIVER_VALIDATE="$KIT/briefs/validate.sh" \
    bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; . "$1/driver/driver-env.sh" && . "$1/driver/steps/review.sh" && driver_step_review "$2"' _ "$KIT" "$1" >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}
POLISH='{"id":"x1","file":"a.sh","line":1,"harm":"polish","tag":"important","summary":"the label is vague","reason":"a person may not know what Go does","fix":"say Save"}'
case_own()     { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans BLOCKED "[$H1,$H2]")" ok; session "$(ans SHIP)"; } | sent
                 local rc; rc=$(in_kit "$N"); R="rc=$rc kept=$(ids "$N") grades=$(grades "$N")"; }
case_silent()  { N=$((N + 1)); tree "$N"; { reviewer 1 ""; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_refused() { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans BLOCKED "[$H1]")" refused; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_typed()   { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans BLOCKED)" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_text()    { N=$((N + 1)); tree "$N"; { reviewer 1 "One defect: a failed save clears the draft (a.sh:1)."; session "$(ans BLOCKED "[$H1]")"; } | sent
                 local rc; rc=$(in_kit "$N"); R="rc=$rc kept=$(ids "$N")"; }
case_stop()    { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans BLOCKED "[$STOP]")" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_last()    { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans BLOCKED "[$H1]")" ok; reviewer 2 "" "$(ans SHIP)" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_gaveup()  { N=$((N + 1)); tree "$N"; { SAW="" reviewer 1 "" "$GAVE_UP" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_blind()   { N=$((N + 1)); tree "$N"; { SAW="" reviewer 1 "" "$(ans SHIP)" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_target()  { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans SHIP)" ok; session "$(ans SHIP)"; } | sent
                 local rc; rc=$(in_kit "$N"); R="rc=$rc target=$(cat "$(driver_state_dir "$N")/steps/review.facts/TARGET")"; }
case_list()    { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans BLOCKED "[$POLISH]")" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
case_noskill() { N=$((N + 1)); tree "$N"; { reviewer 1 "" "$(ans SHIP | jq -c '.skills = []')" ok; session "$(ans SHIP)"; } | sent; R="rc=$(in_kit "$N")"; }
kit_copy
case_noskill; want "the unplanted kit: a reviewer that lists no skill still ships" "rc=0" "$R"
case_own;     want "the unplanted kit: the reviewer's answer is the review"      "rc=30 kept=h1 h2 grades=critical critical" "$R"
case_silent;  want "the unplanted kit: a silent reviewer is the machine's"       "rc=33" "$R"
case_refused; want "the unplanted kit: a refused answer is no answer"            "rc=33" "$R"
case_typed;   want "the unplanted kit: BLOCKED typed over nothing ships"         "rc=0" "$R"
case_text;    want "the unplanted kit: a review handed over as text is the session's" "rc=30 kept=h1" "$R"
case_stop;    want "the unplanted kit: no stop, no person-stop finding"          "rc=0" "$R"
case_last;    want "the unplanted kit: the last reviewer run is the review"      "rc=0" "$R"
case_list;    want "the unplanted kit: harm off the list is refused"             "rc=22" "$R"
case_gaveup;  want "the unplanted kit: a reviewer that gave up is the machine's" "rc=33" "$R"
case_blind;   want "the unplanted kit: a reviewer that opened nothing is the machine's" "rc=33" "$R"
case_target;  want "the unplanted kit: the reviewer is handed the range"         "rc=0 target=develop...HEAD" "$R"
# plant <label> <file under the kit> <exact text> <replacement> <case> <the result the line prevents>
plant() {
  kit_copy
  python3 -I -c 'import sys; p, l, r = sys.argv[1], sys.argv[2], sys.argv[3]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, r, 1)); sys.exit(0 if n == 1 else 1)' "$KIT/$2" "$3" "$4" \
    || { want "plant landed: $1" "landed" "missed"; return; }
  "$5"; want "planted ($1): the case now fails" "$6" "$R"
}
# The pipe: whose answer is read. Planted, the session's SHIP ships over two findings,
# which is what 86% of the stored reviews did.
plant "the session's answer is read again" driver/ai-step.sh \
  '  if [ "$step" = review ]; then' '  if false; then' case_own "rc=0 kept= grades="
plant "a silent reviewer's session is believed" driver/ai-step.sh \
  '      silent)' '      never)' case_silent "rc=0"
plant "the reader calls a silent reviewer the session's" driver/reviewer-answer.jq \
  'else {how: "silent"} end' 'else {how: "session", why: "planted"} end' case_silent "rc=0"
plant "a refused answer is read" driver/reviewer-answer.jq \
  'select(.type == "tool_result" and (.is_error // false) != true) | .tool_use_id' 'select(.type == "tool_result") | .tool_use_id' \
  case_refused "rc=30"
plant "a review handed over as text is called silent" driver/reviewer-answer.jq \
  'elif ($said | test("\\S")) then' 'elif false then' case_text "rc=33 kept="
plant "the first reviewer run is read" driver/reviewer-answer.jq \
  '    | .id] | last) as $call' '    | .id] | first) as $call' case_last "rc=30"
plant "the verdict is taken as typed" driver/reviewer-answer.jq \
  '    | .verdict = (if ([.findings[] | select(type == "object" and .tag != "pre-existing")] | length) > 0 then "BLOCKED" else "SHIP" end)' '' \
  case_typed "rc=22"
# The skills: read off the session's calls. Planted, the reviewer's own empty list goes to
# the contract, which refuses it, and every honest review parks as unreadable (#936).
plant "the reviewer's own skills list is kept" driver/reviewer-answer.jq \
  '| if type == "object" then .skills = $ran else . end' '' case_noskill "rc=22"
# A review that read nothing. Planted, a reviewer that gave up reaches a person as their
# question (it is the machine's: the review is run again), and one that opened nothing
# ships its empty SHIP.
plant "a reviewer that gave up is asked about" driver/reviewer-answer.jq \
  'and ($own | opened($files) | not)' 'and false' case_gaveup "rc=20"
plant "a reviewer that opened nothing is read as a clean review" driver/reviewer-answer.jq \
  'and ($own | opened($files) | not)' 'and false' case_blind "rc=0"
plant "the reader is not told which paths the change touches" driver/ai-step.sh \
  '--argjson files "${files:-[]}"' "--argjson files '[]'" case_blind "rc=0"
plant "the driver believes a review that read nothing" driver/ai-step.sh \
  '      unread)' '      never)' case_blind "rc=0"
plant "the reviewer is handed the bare trunk" driver/steps/review.sh \
  '  local target="${dargs[0]:-}"' '  local target="$trunk"' case_target "rc=0 target=develop"
# The list: only named harm, graded by the driver. Ungraded, the step refuses to go on:
# nothing downstream reads a finding with no grade as one that blocks.
plant "the driver does not grade" driver/steps/review.sh \
  '        | if has("harm") and (has("grade") | not) then .grade = "critical" else . end])'"'"' \' '        ])'"'"' \' \
  case_own "rc=24 kept=h1 h2 grades= "
plant "a person-stop is kept with no stop standing" driver/steps/review.sh \
  '  _driver_review_person_stop "$t" "$ans_file" "$round" "$pstoprc"' '' case_stop "rc=30"
plant "the list is opened to polish" briefs/schemas/review.json \
  '"wrong-data",' '"wrong-data", "polish",' case_list "rc=30"

suite_end "$FAILED"
