#!/usr/bin/env bash
# plan-proven-by.test.sh — a plan may defer a test to a later task (`tests[].provenBy`), and
# what it may defer is decided at the plan, from the plan's own fields, before a build is
# paid for. The plan cannot run a test, so the rule it holds is who may defer: a task that
# writes nothing but the test. A task that changes any other file could turn its own test
# green, and proves it red then green as every task does — deferring that one is refused.
# The answer is sent back once with each fault named, then refused.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/plan.sh" || exit 1
fix_real_briefs   # the shipped plan contract: `provenBy` has to be a field it has

# plan <jq filter> — three removals and a whole-part test deferred to the last, then the filter.
plan() {
  jq -nc '{step:"plan", skills:["superpowers:writing-plans"], status:"planned", designSource:"ticket-body",
      premise:{verdict:"still-true", evidence:"a.txt:1 still has the old thing"},
      tasks:([{title:"the whole-part test", files:[{path:"whole.test.sh",action:"create"}],
               tests:[{file:"whole.test.sh", behaviour:"nothing old is left anywhere", redWhen:"any of a, b or c keeps the old thing", provenBy:"remove c"}]}]
             + [("a","b","c") | {title:"remove \(.)", files:[{path:"\(.).txt",action:"modify"},{path:"\(.).test.sh",action:"create"}],
               tests:[{file:"\(.).test.sh", behaviour:"\(.) has no old thing", redWhen:"\(.).txt keeps the old thing"}]}])}
    | '"${1:-.}"
}
run() { # <ticket> <first answer> [<answer when sent back>] — RC, OUT and the number of plan calls
  fix_issue "$1" OPEN "status:claimed"; driver_state_init "$1" --worktree "$REPO"
  fix_ai plan "$2" superpowers:writing-plans
  rm -f "$FIX/ai/plan.then.jsonl"
  if [ -n "${3:-}" ]; then
    mv "$FIX/ai/plan.jsonl" "$FIX/ai/plan.first.jsonl"; fix_ai plan "$3" superpowers:writing-plans
    mv "$FIX/ai/plan.jsonl" "$FIX/ai/plan.then.jsonl"; mv "$FIX/ai/plan.first.jsonl" "$FIX/ai/plan.jsonl"
  fi
  : > "$CLAUDE_LOG"; RC=0; OUT=$(driver_step_plan "$1" 2>&1) || RC=$?
  CALLS=$(grep -c . "$CLAUDE_LOG")
}
problems() { local f="$FIX/p.json"; plan "$1" > "$f"; _driver_plan_deferred_problems "$f"; }

if suite_case "a whole-part test deferred to the last of three removals is planned as it is"; then
  run 401 "$(plan)"
  want "the plan is accepted, asked once"            "0 1" "$RC $CALLS"
  want "nothing is found wrong with it"              "" "$(problems .)"
  want "the deferral is kept on the plan the build reads" "remove c" \
    "$(jq -r '.tasks[0].tests[0].provenBy' "$(driver_state_dir 401)/steps/plan.json")"
  want "the contract's own example is one the step takes" "" \
    "$(_driver_plan_deferred_problems "$HERE/../../briefs/examples/plan.valid-proven-by.json")"
  want "  and it does defer a test"                   "Billing drops the old import" \
    "$(jq -r '.tasks[0].tests[0].provenBy' "$HERE/../../briefs/examples/plan.valid-proven-by.json")"
fi

if suite_case "provenBy on a test its own task could turn green is refused at the plan"; then
  # The task that defers also changes a.txt: its own change could turn its test green.
  OWN='.tasks[0].files += [{path:"a.txt",action:"modify"}]'
  run 402 "$(plan "$OWN")"
  want "it is refused"                               "$DRIVER_E_REFUSED" "$RC"
  want "after being asked once more"                 "2" "$CALLS"
  want_in "naming the task, the file and the rule"   'task "the whole-part test" marks `provenBy` on a test its own change could turn green: it also changes a\.txt\. Only a task that writes nothing but the test may defer it' "$OUT"
  want_in "the park note says the same"              'defers a test it may not defer \(provenBy\).*it also changes a\.txt' "$(driver_state_get 402 park_note)"
  want_in "the second ask named the fault"           'SENT BACK ONCE: the plan defers a test it may not defer.*it also changes a\.txt' "$(tr '\n' ' ' < "$FIX/claude-stdin-plan.txt")"
  # Sent back, a plan that drops the other file is taken, and no park.
  run 403 "$(plan "$OWN")" "$(plan)"
  want "fixed on the second ask, it is accepted"     "0 2" "$RC $CALLS"
  want "with nothing on the park note"               "" "$(driver_state_get 403 park_note)"
  # Or one that drops provenBy and proves the test in its own task.
  run 404 "$(plan "$OWN")" "$(plan "$OWN"' | del(.tasks[0].tests[0].provenBy)')"
  want "or with provenBy dropped"                    "0 2" "$RC $CALLS"
fi

if suite_case "provenBy names one later task that proves its own change"; then
  want_in "a task before it is refused"              'defers its test to "remove a", which is not built after it' \
    "$(problems '.tasks = [.tasks[1], .tasks[0], .tasks[2], .tasks[3]] | .tasks[1].tests[0].provenBy = "remove a"')"
  want_in "itself is refused"                        'defers its test to "the whole-part test", which is not built after it' \
    "$(problems '.tasks[0].tests[0].provenBy = "the whole-part test"')"
  want_in "a title no task has is refused"           'defers its test to "remove d", which is the title of no task in this plan' \
    "$(problems '.tasks[0].tests[0].provenBy = "remove d"')"
  want_in "a title two tasks share is refused"       'a title 2 tasks share' \
    "$(problems '.tasks[2].title = "remove c"')"
  want_in "a task that defers its own is refused"    'defers its test to "remove c", which defers its own' \
    "$(problems '.tasks[3].files = [{path:"c.test.sh",action:"create"}] | .tasks += [{title:"remove d", files:[{path:"d.txt",action:"modify"}], tests:[{file:"d.test.sh",behaviour:"b",redWhen:"r"}]}] | .tasks[3].tests[0].provenBy = "remove d"')"
  want_in "some tests deferred and not others is refused" 'defers some of its tests and not others' \
    "$(problems '.tasks[0].tests += [{file:"whole.test.sh", behaviour:"another", redWhen:"r"}]')"
  want_in "two tasks deferred to is refused"         'defers its tests to more than one task \("remove b", "remove c"\)' \
    "$(problems '.tasks[0].tests += [{file:"whole.test.sh", behaviour:"another", redWhen:"r", provenBy:"remove b"}]')"
  # "Later" is read in the order the build takes a feature list's tasks: foundation, F1, F2…, clean-up.
  LIST='.features = [{id:"F1",behaviour:"x",steps:["s"],test:"a.test.sh",passes:false},{id:"F2",behaviour:"y",steps:["s"],test:"whole.test.sh",passes:false}]'
  want_in "a task the build runs first is not later"  'defers its test to "remove c", which is not built after it' \
    "$(problems "$LIST"' | .tasks[0].item = "F2" | .tasks[1].item = "F1" | .tasks[2].item = "F1" | .tasks[3].item = "F1"')"
  want "and one the build runs after it is"          "" \
    "$(problems "$LIST"' | .tasks = [.tasks[3], .tasks[0], .tasks[1], .tasks[2]] | .tasks[0].item = "F2" | .tasks[1].item = "F1" | .tasks[2].item = "F1" | .tasks[3].item = "F1"')"
fi

suite_end "$FAILED"
