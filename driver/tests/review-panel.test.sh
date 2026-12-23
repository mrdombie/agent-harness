#!/usr/bin/env bash
# review-panel.test.sh — the review is ONE hunter, and its findings count as they are. The
# hunter is one session running `code-review` at high (review.effort) with no Agent tool, and
# a hunter that starts a subagent of its own fails the step. No second session judges its
# findings (the owner, 2026-12-23: the one that did kept 96.3% of what it was handed, and what
# it dropped was fixed later as often as what it kept). Then, as before: a pre-existing defect
# goes to the sweep queue, and no posted finding is raised twice. Every answer here is in the
# shipped contract: a finding names its harm on the closed list and carries no grade (the
# driver grades it).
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
jq '.release = {mergeFirst: true, done: false}' "$HARNESS_CFG_PATH" > "$FIX/mf-on.json"
on()  { HARNESS_CFG="$FIX/mf-on.json" HARNESS_CFG_PATH="$FIX/mf-on.json" "$@"; }

rp_tree() { # <ticket> — a P1 branch whose change touches a.sh
  git -C "$REPO" worktree add -q "$FIX/rp$1" -b "tkt-$1/work" develop
  printf 'a\n' > "$FIX/rp$1/a.sh"; git -C "$FIX/rp$1" add -A; git -C "$FIX/rp$1" commit -qm "feat: a"
  driver_state_init "$1" --worktree "$FIX/rp$1" --branch "tkt-$1/work"
  fix_issue "$1" OPEN "status:claimed,P1"
}
rj()  { printf '%s/steps/review.json' "$(driver_state_dir "$1")"; }
ids() { jq -r '[.findings[]?.id] | join(" ")' "$(rj "$1")"; }
fu()  { jq -r .id "$(driver_state_dir "$1")/steps/review.followups.jsonl" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
sweep_ids() { jq -r '.summary' "$SWEEP_QUEUE" 2>/dev/null | tr '\n' '|' | sed 's/|$//'; }
fact() { cat "$(driver_state_dir "$1")/steps/$3.facts/$2" 2>/dev/null; }
# calls — every model call this case made, in order: "review" is the hunter.
calls() { tr '\n' ' ' < "$CLAUDE_LOG" | sed 's/ $//'; }
toolsof() { awk 'p { if ($0 ~ /^--/) exit; print } $0 == "--tools" { p = 1 }' "$FIX/claude-args-$1.txt" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
effortof() { awk 'p { print; exit } $0 == "--effort" { p = 1 }' "$FIX/claude-args-$1.txt" 2>/dev/null; }
# answer <round> <verdict> <findings json> — the hunter's whole answer in the shipped contract.
answer() {
  jq -nc --argjson r "$1" --arg v "$2" --argjson f "$3" \
    '{step: "review", skills: ["code-review"], status: "reviewed", round: $r, verdict: $v,
      panel: {skill: "code-review", effort: "high"}, findings: $f}'
}
# transcript <file> <answer> [extra event…] — what the hunter's session leaves, in the shape
# the stored review transcripts have: the Skill call, the one task it forks (opened by that
# call, spawn depth 1), any extra events a case adds, the reviewer's own answer inside that
# fork, the Skill call's result (no review handed back), then the session's answer.
transcript() {
  local f="$1" a="$2"; shift 2
  : > "$f"
  jq -nc '{type:"assistant", parent_tool_use_id:null, message:{content:[{type:"tool_use", id:"toolu_skill", name:"Skill", input:{skill:"code-review", args:"high develop...HEAD"}}]}}' >> "$f"
  jq -nc '{type:"system", subtype:"task_started", task_id:"a1", tool_use_id:"toolu_skill", description:"/code-review", spawn_depth:1}' >> "$f"
  # The reviewer opened the change: a clean answer from one that did not is no review.
  jq -nc '{type:"assistant", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_use", id:"toolu_diff", name:"Bash", input:{command:"git diff develop...HEAD"}}]}}' >> "$f"
  jq -nc '{type:"user", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_result", tool_use_id:"toolu_diff", content:"diff --git a/a.sh b/a.sh"}]}}' >> "$f"
  local e; for e in "$@"; do printf '%s\n' "$e" >> "$f"; done
  jq -nc --argjson a "$a" '{type:"assistant", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_use", id:"toolu_so", name:"StructuredOutput", input:$a}]}}' >> "$f"
  jq -nc '{type:"user", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_result", tool_use_id:"toolu_so", content:"Structured output provided successfully"}]}}' >> "$f"
  jq -nc '{type:"user", parent_tool_use_id:null, message:{content:[{type:"tool_result", tool_use_id:"toolu_skill", content:"Skill \"code-review\" completed (forked execution).\n\nResult:\nSkill execution completed"}]}}' >> "$f"
  jq -nc '{type:"system", subtype:"task_notification", task_id:"a1", tool_use_id:"toolu_skill", status:"completed"}' >> "$f"
  jq -nc --arg r "$a" '{type:"result", subtype:"success", is_error:false, result:$r, structured_output:($r | fromjson)}' >> "$f"
}
hunt() { transcript "$FIX/ai/review.jsonl" "$1"; }
fresh() { : > "$CLAUDE_LOG"; : > "$SWEEP_QUEUE"; rm -f "$FIX"/claude-args-*.txt; }

F_A1='{"id":"a1","file":"a.sh","line":1,"harm":"lost-work","tag":"important","summary":"the save is dropped on retry","reason":"a person sees saved and loses the draft","fix":"keep it"}'
F_B='{"id":"b1","file":"a.sh","line":30,"harm":"wrong-data","tag":"important","summary":"the timer may race the retry","reason":"r","fix":"f"}'
F_PRE='{"id":"p1","file":"lib/old.sh","line":9,"harm":"wrong-data","tag":"pre-existing","summary":"the old reader drops a 500 as an empty page","reason":"r","fix":"f"}'
F_ELSEWHERE='{"id":"e1","file":"lib/other.sh","line":2,"harm":"security","tag":"important","summary":"the export route skips the owner check","reason":"r","fix":"f"}'
MIXED="$(answer 1 BLOCKED "[$F_A1,$F_PRE,$F_B]")"

echo "--- findings: one hunter, and its findings count as they are ---"
rp_tree 701; fresh
hunt "$MIXED"
rc=0; out=$(on driver_step_review 701 2>&1) || rc=$?
want "the harm goes back to fix"                       "30" "$rc"
want "exactly one call: the hunter"                    "review" "$(calls)"
want "the hunter's effort defaults to high"            "high" "$(fact 701 EFFORT review)"
want "the target is the change since the trunk"         "develop...HEAD" "$(fact 701 TARGET review)"
want "the hunter's tools carry no Agent and no Task"   "Bash Read Grep Glob Skill" "$(toolsof review)"
# The session's effort is the launch's, named for the model it runs on; the review's own
# level (review.effort) goes to the skill and is the fact above, never this flag.
want "the hunter's session runs at the effort its launch names" "high" "$(effortof review)"
want "every finding of this change counts"             "a1 b1" "$(ids 701)"
want_in "the session's cost is its own line"           "review-hunter: [$][0-9]" "$out"
want_not_in "no check is spoken of"                    "check kept|review-check" "$out"
want "the record keeps skill and effort, and no check's counts" "code-review high false false" "$(jq -r '.panel | "\(.skill) \(.effort) \(has("checked")) \(has("kept"))"' "$(rj 701)")"
want "no check step is left in the ticket's state"     "" "$(ls -d "$(driver_state_dir 701)"/steps/review-check* 2>/dev/null)"
want "a pre-existing one is still swept"               "the old reader drops a 500 as an empty page" "$(sweep_ids)"
want "it names the ticket that found it"               "701" "$(jq -r .ticket "$SWEEP_QUEUE")"
want "it is not a follow-up ticket"                    "" "$(fu 701)"

echo "--- no finding: one call, and it ships ---"
rp_tree 702; fresh
hunt "$(answer 1 SHIP '[]')"
rc=0; out=$(on driver_step_review 702 2>&1) || rc=$?
want "a clean review ships"                            "0" "$rc"
want "exactly one call: the hunter"                    "review" "$(calls)"

echo "--- the effort on the record is the one the driver set, whatever the reviewer typed ---"
rp_tree 703; fresh
hunt "$(answer 1 BLOCKED "[$F_A1]" | jq -c '.panel.effort = "max"')"
rc=0; out=$(on driver_step_review 703 2>&1) || rc=$?
want "the record says high"                            "high" "$(jq -r '.panel.effort' "$(rj 703)")"

echo "--- the cap: a hunter that starts a subagent of its own fails the step, loudly ---"
AGENT='{"type":"assistant","parent_tool_use_id":"toolu_skill","message":{"content":[{"type":"tool_use","id":"toolu_finder","name":"Agent","input":{"description":"Finder 1","prompt":"hunt"}}]}}'
rp_tree 720; fresh
transcript "$FIX/ai/review.jsonl" "$MIXED" "$AGENT"
rc=0; out=$(on driver_step_review 720 2>&1) || rc=$?
want "an Agent call inside the skill fails the step"   "24" "$rc"
want_in "and says who, and why"                        "the hunter started 1 subagent" "$out"
want_in "the park names the cap"                       "past the cap of none" "$(driver_state_get 720 park_note)"
want "and nothing else is called"                      "review" "$(calls)"
rp_tree 721; fresh
transcript "$FIX/ai/review.jsonl" "$MIXED" '{"type":"system","subtype":"task_started","task_id":"b2","tool_use_id":"toolu_other","spawn_depth":2}'
rc=0; on driver_step_review 721 >/dev/null 2>&1 || rc=$?
want "a task no Skill call opened fails it too"        "24" "$rc"
rp_tree 722; fresh
transcript "$FIX/ai/review.jsonl" "$MIXED" '{"type":"system","subtype":"task_started","task_id":"bu1","tool_use_id":"toolu_bash","parent_task_id":"a1","owned_by_subagent":true,"task_type":"local_bash","description":"Run loop tests"}'
rc=0; on driver_step_review 722 >/dev/null 2>&1 || rc=$?
want "a command the review runs is not a subagent"     "30" "$rc"

echo "--- no posted finding is raised twice ---"
rp_tree 710; fresh
hunt "$(answer 1 BLOCKED "[$F_A1]")"
on driver_step_review 710 >/dev/null 2>&1
want "the posted ledger holds it"                      "a.sh|the save is dropped on retry" "$(jq -r .key "$(driver_state_dir 710)/steps/review.posted.jsonl")"
printf 'z\n' > "$FIX/rp710/z.sh"; git -C "$FIX/rp710" add -A; git -C "$FIX/rp710" commit -qm "fix: z"; driver_state_bump 710 fix
again='{"id":"g1","file":"./a.sh","line":7,"harm":"lost-work","tag":"important","summary":"The save is dropped on RETRY.","reason":"r","fix":"f"}'
fresh_one='{"id":"g2","file":"z.sh","line":1,"harm":"wrong-data","tag":"important","summary":"the new helper swallows the error","reason":"r","fix":"f"}'
hunt "$(answer 2 BLOCKED "[$again,$fresh_one]")"
rc=0; out=$(on driver_step_review 710 2>&1) || rc=$?
want "round 2 still blocks on the fresh one"           "30" "$rc"
want "the repeat is gone"                              "g2" "$(ids 710)"
want_in "and said"                                     "1 finding.s. already raised on this change" "$out"
want_in "round 2 is told what was already raised"      "the save is dropped on retry" "$(fact 710 DIFF review)"

echo "--- a re-raise with no fix round since is the finding still standing, not a repeat ---"
rp_tree 711; fresh
hunt "$(answer 1 BLOCKED "[$F_A1]")"
on driver_step_review 711 >/dev/null 2>&1
hunt "$(answer 2 BLOCKED "[$F_A1]")"
rc=0; on driver_step_review 711 >/dev/null 2>&1 || rc=$?
want "it still blocks"                                 "30" "$rc"
want "and is still on the answer"                      "a1" "$(ids 711)"

echo "--- a class already raised does not block again ---"
rp_tree 712; fresh
cls='{"id":"c1","file":"a.sh","line":1,"harm":"wrong-data","tag":"important","class":"a failed read shown as empty","instances":["a.sh:1","b.sh:4"],"summary":"the queue shows empty on a failed read","reason":"r","fix":"f"}'
hunt "$(answer 1 BLOCKED "[$cls]")"
on driver_step_review 712 >/dev/null 2>&1
printf 'z\n' > "$FIX/rp712/z.sh"; git -C "$FIX/rp712" add -A; git -C "$FIX/rp712" commit -qm "fix: z"; driver_state_bump 712 fix
cls2='{"id":"c2","file":"z.sh","line":3,"harm":"wrong-data","tag":"important","class":"A failed read shown as empty","summary":"the rail shows empty on a failed read","reason":"r","fix":"f"}'
hunt "$(answer 2 BLOCKED "[$cls2]")"
rc=0; on driver_step_review 712 >/dev/null 2>&1 || rc=$?
want "the class already raised does not block again"   "0" "$rc"

echo "--- harm is harm wherever it is: under merge first, one this change causes in a file it did not touch still goes back ---"
rp_tree 713; fresh
hunt "$(answer 1 BLOCKED "[$F_ELSEWHERE]")"
rc=0; out=$(on driver_step_review 713 2>&1) || rc=$?
want "it goes back to fix"                             "30 e1" "$rc $(ids 713)"
want "the driver graded it"                            "critical" "$(jq -r '.findings[0].grade' "$(rj 713)")"
want "and is filed nowhere"                            "" "$(fu 713)"

echo "--- an answer with no panel (an older reviewer) is graded exactly as before ---"
rp_tree 714; fresh
fix_ai review '{"step":"review","skills":["code-review"],"status":"reviewed","round":1,"verdict":"BLOCKED","findings":[{"id":"o1","file":"a.sh","line":1,"harm":"wrong-data","summary":"s","reason":"r","fix":"f"}]}' code-review
rc=0; on driver_step_review 714 >/dev/null 2>&1 || rc=$?
want "its finding goes to fix"                         "30" "$rc"

echo "--- plants: each guard out of a copy of the kit, its case fails ---"
KIT="$FIX/kit"; N=750
kit_copy() { rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"; }
in_kit() { # <ticket> — the review step run from the copy of the kit, at the shipped defaults
  local rc=0
  HARNESS_CFG="$FIX/mf-on.json" HARNESS_CFG_PATH="$FIX/mf-on.json" DRIVER_BRIEFS="$KIT/briefs" DRIVER_SCHEMAS="$KIT/briefs/schemas" DRIVER_VALIDATE="$KIT/briefs/validate.sh" \
    bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; . "$1/driver/driver-env.sh" && . "$1/driver/steps/review.sh" && driver_step_review "$2"' _ "$KIT" "$1" >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}
case_mixed() { # the hunter's mixed findings: exit, kept, swept, calls, effort
  N=$((N + 1)); rp_tree "$N"; fresh; hunt "$MIXED"
  local rc; rc=$(in_kit "$N")
  R="rc=$rc kept=$(ids "$N") swept=$(grep -c . "$SWEEP_QUEUE") calls=$(calls | tr ' ' ,) effort=$(fact "$N" EFFORT review)"
}
case_none() { # the hunter finds nothing
  N=$((N + 1)); rp_tree "$N"; fresh; hunt "$(answer 1 SHIP '[]')"
  local rc; rc=$(in_kit "$N")
  R="rc=$rc calls=$(calls | tr ' ' ,)"
}
case_effort() { # the reviewer types an effort it was not run at
  N=$((N + 1)); rp_tree "$N"; fresh; hunt "$(answer 1 BLOCKED "[$F_A1]" | jq -c '.panel.effort = "max"')"; in_kit "$N" >/dev/null
  R="recorded=$(jq -r '.panel.effort' "$(rj "$N")")"
}
case_capped() { # the hunter starts a finder agent inside the skill
  N=$((N + 1)); rp_tree "$N"; fresh; transcript "$FIX/ai/review.jsonl" "$MIXED" "$AGENT"
  R="rc=$(in_kit "$N")"
}
case_bash() { # the hunter's review runs a test command, a local_bash task inside its fork
  N=$((N + 1)); rp_tree "$N"; fresh
  transcript "$FIX/ai/review.jsonl" "$MIXED" '{"type":"system","subtype":"task_started","task_id":"bu1","tool_use_id":"toolu_bash","parent_task_id":"a1","owned_by_subagent":true,"task_type":"local_bash"}'
  R="rc=$(in_kit "$N")"
}
case_tools() { # the tools the hunter session was started with
  N=$((N + 1)); rp_tree "$N"; fresh; hunt "$MIXED"; in_kit "$N" >/dev/null
  R="tools=$(toolsof review)"
}
case_pre_ship() { # a SHIP whose only blocking-grade finding is pre-existing
  N=$((N + 1)); rp_tree "$N"; fresh; hunt "$(answer 1 SHIP "[$F_PRE]")"
  R="rc=$(in_kit "$N")"
}
kit_copy
GOOD="rc=30 kept=a1 b1 swept=1 calls=review effort=high"
case_mixed;    want "the unplanted kit: one hunter, its findings count" "$GOOD" "$R"
case_none;     want "the unplanted kit: no findings ships on one call" "rc=0 calls=review" "$R"
case_effort;   want "the unplanted kit: the driver's effort is the record" "recorded=high" "$R"
case_capped;   want "the unplanted kit: the cap"                "rc=24" "$R"
case_tools;    want "the unplanted kit: no Agent tool"          "tools=Bash Read Grep Glob Skill" "$R"
case_bash;     want "the unplanted kit: a command is no agent"  "rc=30" "$R"
case_pre_ship; want "the unplanted kit: a SHIP beside pre-existing harm ships" "rc=0" "$R"
# plant <label> <file under the kit> <exact text> <replacement> <case> <the result the line prevents>
plant() {
  kit_copy
  python3 -I -c 'import sys; p, l, r = sys.argv[1], sys.argv[2], sys.argv[3]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, r, 1)); sys.exit(0 if n == 1 else 1)' "$KIT/$2" "$3" "$4" \
    || { want "plant landed: $1" "landed" "missed"; return; }
  "$5"; want "planted ($1): the case now fails" "$6" "$R"
}
# The record of how it ran.
plant "the reviewer's typed effort is the record" driver/steps/review.sh \
  $'  jq --arg e "${effort:-high}" \'.panel = ((.panel // {skill: "code-review"}) + {effort: $e})\' "$f" > "$f.t" && mv "$f.t" "$f" || return 1' '' \
  case_effort "recorded=max"
# One session, and no other: any model call after the hunter shows in the calls.
plant "a second session is called on the hunter's findings" driver/steps/review.sh \
  '  # STYLE AND CLEANUP NEVER BLOCK, and the drop is said.' \
  '  "$DRIVER_CLAUDE" -p --name review-judge </dev/null >/dev/null 2>&1 || true' \
  case_mixed "rc=30 kept=a1 b1 swept=1 calls=review,review-judge effort=high"
# The hunter's bounds, carried over from the vote it replaced.
plant "the cap is deleted" driver/steps/review.sh \
  '  _driver_review_capped "$t" review-hunter "the hunter" || return "$DRIVER_E_REFUSED"' '' case_capped "rc=30"
plant "commands count as subagents again" driver/steps/review.sh \
  '          | select((.task_type // "local_agent") | test("agent"))' '' case_bash "rc=24"
plant "the effort defaults to max again" driver/steps/review.sh \
  'effort=$(driver_opt review.effort high)' 'effort=$(driver_opt review.effort max)' \
  case_mixed "rc=30 kept=a1 b1 swept=1 calls=review effort=max"
plant "the review step's tool list is deleted" briefs/facts.json \
  '      "tools": ["Bash", "Read", "Grep", "Glob", "Skill"],' '' case_tools "tools=Bash Read Edit Write Grep Glob Skill Agent"
# What the step does with the hunter's answer.
plant "the review runs the panel filter" driver/steps/review.sh \
  '  _driver_review_panel "$t" "$ans_file" "$round" || return "$DRIVER_E_REFUSED"' '' \
  case_mixed "rc=30 kept=a1 p1 b1 swept=0 calls=review effort=high"
plant "a pre-existing finding is swept" driver/steps/review.sh \
  '    _driver_review_to_sweep "$t" "$pre" "$round"' '' \
  case_mixed "rc=30 kept=a1 b1 swept=0 calls=review effort=high"
plant "the answer reader exempts pre-existing" driver/ai-step.sh \
  ' | select((.tag // "") != "pre-existing")' '' case_pre_ship "rc=22"

suite_end "$FAILED"
