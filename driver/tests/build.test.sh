#!/usr/bin/env bash
# build.test.sh — the build step takes each task's test-first report and keeps it as
# the session's report. The driver runs no test again (the owner retired the re-run,
# 2026-12-07): it holds the report against the branch by git alone, and sends back an
# answer whose commits or test file do not bear it out.
#
# These cases are built out of real commits in a real repo, because the report is
# made of commits and a stubbed git would only test the stub.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/build.sh" || exit 1

# A worked example, committed the way a disciplined build commits it.
#   base        no feature, no test
#   test_commit adds a test that asserts the feature
#   impl_commit adds the feature
mk_honest() {
  printf 'no\n' > "$REPO/feature.txt"
  git -C "$REPO" add feature.txt; git -C "$REPO" commit -qm base
  printf '#!/usr/bin/env bash\ngrep -q yes feature.txt\n' > "$REPO/feature.test.sh"
  git -C "$REPO" add feature.test.sh; git -C "$REPO" commit -qm "test: the feature"
  TEST_SHA=$(git -C "$REPO" rev-parse HEAD)
  printf 'yes\n' > "$REPO/feature.txt"
  git -C "$REPO" add feature.txt; git -C "$REPO" commit -qm "feat: the feature"
  IMPL_SHA=$(git -C "$REPO" rev-parse HEAD)
}

echo "--- a test-first report that holds against the branch is taken, and nothing is run ---"
mk_honest
# The test leaves a mark whenever it is run: the driver must never run it.
printf '#!/usr/bin/env bash\necho ran >> "%s"\ngrep -q yes feature.txt\n' "$FIX/ran.log" > "$REPO/marked.test.sh"
git -C "$REPO" add marked.test.sh; git -C "$REPO" commit -qm "test: leaves a mark when run"
M_TEST=$(git -C "$REPO" rev-parse HEAD)
printf 'yes, marked\n' > "$REPO/feature.txt"
git -C "$REPO" add feature.txt; git -C "$REPO" commit -qm "feat: marked"
M_IMPL=$(git -C "$REPO" rev-parse HEAD)
out=$(driver_report_red_green "$REPO" feature.test.sh "$TEST_SHA" "$IMPL_SHA" 2>&1); rc=$?
want "the report is taken" "0" "$rc"
want_in "as the session's report, not a measurement" "reported red at .* then green at .*the session's own run; the driver did not run it again" "$out"
want_not_in "and it claims no run of its own" 'red \(exit' "$out"

echo "--- one squashed commit is not two, and cannot show an order ---"
# The whole claim rests on the test being committed BEFORE the change. Nothing about
# one commit can show which came first; only two shas can.
out=$(driver_report_red_green "$REPO" feature.test.sh "$IMPL_SHA" "$IMPL_SHA" 2>&1); rc=$?
want "one commit for both is refused"  "3" "$rc"
want_in "and says they are the same"   'same commit' "$out"

echo "--- a test committed AFTER the change cannot have come before it ---"
printf 'later\n' > "$REPO/after.txt"
git -C "$REPO" add after.txt; git -C "$REPO" commit -qm "feat: the change, first"
A_IMPL=$(git -C "$REPO" rev-parse HEAD)
printf '#!/usr/bin/env bash\ngrep -q later after.txt\n' > "$REPO/after.test.sh"
git -C "$REPO" add after.test.sh; git -C "$REPO" commit -qm "test: written afterwards"
A_TEST=$(git -C "$REPO" rev-parse HEAD)
out=$(driver_report_red_green "$REPO" after.test.sh "$A_TEST" "$A_IMPL" 2>&1); rc=$?
want "a test absent at the change is refused" "3" "$rc"
want_in "and says it is not there"            'not in the change' "$out"

echo "--- a commit named as adding the test that does not hold it is refused ---"
out=$(driver_report_red_green "$REPO" after.test.sh "$A_IMPL" "$A_TEST" 2>&1); rc=$?
want "the test is not in the commit named" "3" "$rc"
want_in "and it says so"                   'does not contain it' "$out"

# A second honest pair, for the two-task cases below: the test file is in both commits.
printf 'no\n' > "$REPO/refine.txt"
printf '#!/usr/bin/env bash\ngrep -q no refine.txt\n' > "$REPO/refine.test.sh"   # v1: green BEFORE, red after
git -C "$REPO" add refine.txt refine.test.sh; git -C "$REPO" commit -qm "test: weak first version"
printf 'yes\n' > "$REPO/refine.txt"
git -C "$REPO" add refine.txt; git -C "$REPO" commit -qm "feat: the refine change"
R_IMPL=$(git -C "$REPO" rev-parse HEAD)
printf '#!/usr/bin/env bash\ngrep -q yes refine.txt\n' > "$REPO/refine.test.sh"  # v2: red BEFORE, green after
git -C "$REPO" add refine.test.sh; git -C "$REPO" commit -qm "test: sharpened"
R_TEST=$(git -C "$REPO" rev-parse HEAD)

# --- the build answer, in the contract's shape -------------------------------
# It was `{items:[{test_file, test_command, test_commit, impl_commit}]}` — four names
# briefs/schemas/build.json does not have, under a key it does not have either, and
# the contract is additionalProperties:false. So this suite passed while the shipped
# build step could not read a single contract-valid answer. The contract carries ONE
# `task` and ONE `testFirst`, and the driver now calls the step once per plan task.
#
# A PLAN IS WHAT THE STEP READS ITS TASKS FROM, so each case writes one.
fix_plan() { # <ticket> <task-count>
  local t="$1" n="${2:-1}" i=1 tasks=""
  while [ "$i" -le "$n" ]; do
    tasks="${tasks:+$tasks,}$(jq -nc --arg ti "task $i" \
      '{title:$ti, files:[{path:"a.sh",action:"modify"}],
        tests:[{file:"a.test.sh", behaviour:"it does the thing", redWhen:"the fix is deleted"}]}')"
    i=$((i+1))
  done
  printf '{"step":"plan","skills":["superpowers:writing-plans"],"status":"planned","designSource":"ticket-body","premise":{"verdict":"still-true","evidence":"a.sh:1"},"tasks":[%s]}\n' \
    "$tasks" | jq . > "$(driver_state_dir "$t")/steps/plan.json"
}

# fix_build <test-file> <command> <test-sha> <impl-sha> [task]
fix_build() {
  jq -nc --arg f "$1" --arg c "$2" --arg t "$3" --arg i "$4" --arg k "${5:-task 1}" \
    '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built",
      task:$k,
      testFirst:{test:{file:$f, behaviour:"it does the thing", redWhen:"the fix is deleted"},
                 command:$c, testCommit:$t, implCommit:$i,
                 failedBefore:true, redOutput:"FAIL", passedAfter:true, greenOutput:"PASS"},
      changed:[{path:"a.sh", action:"modify"}],
      changelog:{skipped:"a test-only change"}} + (if $ENV.FIX_REPLACED then {replacedTests:[{file:$ENV.FIX_REPLACED, coveredBy:$ENV.FIX_REPLACED}]} else {} end)'
}

echo "--- the build step: a task whose report holds is accepted, and its test is not run ---"
export DRIVER_TICKET=101
driver_state_init 101 --worktree "$REPO" --repo "$REPO"
fix_brief build superpowers:subagent-driven-development
fix_plan 101 1
rm -f "$FIX/ran.log"; trees_before=$(git -C "$REPO" worktree list | grep -c .)
fix_ai build "$(fix_build marked.test.sh "bash marked.test.sh" "$M_TEST" "$M_IMPL")" \
  superpowers:subagent-driven-development
out=$(driver_step_build 101 2>&1); rc=$?
want "the step finishes"        "0" "$rc"
want_in "and names the test reported" 'marked.test.sh' "$out"
want "the driver never ran the test"  "no" "$([ -e "$FIX/ran.log" ] && echo yes || echo no)"
want "and checked out no other tree"  "$trees_before" "$(git -C "$REPO" worktree list | grep -c .)"
want "nor left one in the temp dir"   "0" "$(ls -d "${TMPDIR:-/tmp}"/driver-proof-t101-run* 2>/dev/null | grep -c . || true)"
want_in "the log says who reported it" 'reported red before green by its build session' "$out"
want_not_in "and claims no proof of the driver'"'"'s own" 'proved red before green' "$out"
want_in "the record keeps the session'"'"'s report" 'FAIL' "$(jq -r '.answer.testFirst.redOutput' "$(driver_state_dir 101)/steps/build-task-1.proved")"
want "a build that reworded no test leaves the ledger empty" "" \
  "$(cat "$(driver_state_dir 101)/steps/replaced.jsonl" 2>/dev/null)"

echo "--- the build step: a report the branch does not bear out is sent back, and counted ---"
# A FRESH ticket: the counter counts attempts at the step, so re-entering 101
# after its successful attempt would make "the first failure" read as the second.
# A real run never re-enters a step that finished; the test must not either.
driver_state_init 102 --worktree "$REPO" --repo "$REPO"
fix_plan 102 1
fix_ai build "$(fix_build after.test.sh "bash after.test.sh" "$A_TEST" "$A_IMPL")" \
  superpowers:subagent-driven-development
rc=0; driver_step_build 102 >/dev/null 2>&1 || rc=$?
want "it asks for rework"  "30" "$rc"
want "the try is counted"  "1"  "$(driver_state_count 102 build)"

echo "--- five tries used up, and the ticket parks ---"
i=2; while [ $i -le "$DRIVER_MAX_BUILD_TRIES" ]; do
  rc=0; driver_step_build 102 >/dev/null 2>&1 || rc=$?
  i=$((i+1))
done
want "the last try refuses rather than looping" "24" "$rc"
want "the tries are all counted" "$DRIVER_MAX_BUILD_TRIES" "$(driver_state_count 102 build)"

echo "--- a build that claims an item with no test at all ---"
driver_state_init 202 --worktree "$REPO" --repo "$REPO"
fix_plan 202 1
# Every field of testFirst is required by the contract, so the shape with no test is
# the one where testFirst is absent altogether — status `built` with nothing to prove.
fix_ai build '{"step":"build","skills":["superpowers:subagent-driven-development"],"status":"built","task":"task 1","changed":[{"path":"a.sh","action":"modify"}],"changelog":{"skipped":"none"}}' superpowers:subagent-driven-development
out=$(driver_step_build 202 2>&1); rc=$?
want "a task with no test is rework" "30" "$rc"
want_in "and it says which task"     'task 1' "$out"

echo "--- the last try does not turn a question into a refusal ---"
# The ceiling exists for an UNPROVED build. A question, a skipped Skill or a broken
# shape are not retries — they park, and the reason has to survive the last try or
# the operator is handed "build refused" in place of the model's actual question.
driver_state_init 404 --worktree "$REPO" --repo "$REPO"
i=1; while [ $i -lt "$DRIVER_MAX_BUILD_TRIES" ]; do driver_state_bump 404 build; i=$((i+1)); done
fix_plan 404 1
fix_ai build '{"step":"build","skills":["superpowers:subagent-driven-development"],"status":"park","task":"task 1","question":"which of the two schemas is the approved one?"}' superpowers:subagent-driven-development
rc=0; out=$(driver_step_build 404 2>&1) || rc=$?
want "a question on the last try is still a question" "20" "$rc"
want_in "and the question survives"  'which of the two schemas' "$out"

echo "--- a plan with nothing in it is not a build that passed ---"
driver_state_init 303 --worktree "$REPO" --repo "$REPO"
fix_plan 303 0
fix_ai build '{"step":"build","skills":["superpowers:subagent-driven-development"],"status":"built","task":"none"}' superpowers:subagent-driven-development
out=$(driver_step_build 303 2>&1); rc=$?
want "no task is a refusal, not a pass" "24" "$rc"
want_in "and says why" 'no task' "$out"

echo "--- two plan tasks are two calls, in order, never in parallel ---"
# One call per task is what build.md and the contract say. Inside a ticket the
# fan-out belongs to superpowers:subagent-driven-development, which the brief invokes;
# the driver never starts several agents on one ticket. So the count is the measure.
# EACH CALL ANSWERS ABOUT ITS OWN TASK, with its own two commits — which is what the
# two refusals at the end of this file insist on, and what this case used to break.
driver_state_init 606 --worktree "$REPO" --repo "$REPO"
fix_plan 606 2
nth_claude
fix_ai build "$(fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA" "task 1")" \
  superpowers:subagent-driven-development
cp "$FIX/ai/build.jsonl" "$FIX/ai/build.1.jsonl"
fix_ai build "$(fix_build refine.test.sh "bash refine.test.sh" "$R_TEST" "$R_IMPL" "task 2")" \
  superpowers:subagent-driven-development
cp "$FIX/ai/build.jsonl" "$FIX/ai/build.2.jsonl"
: > "$CLAUDE_LOG"
rc=0; out=$(driver_step_build 606 2>&1) || rc=$?
want "both tasks are proved"           "0" "$rc"
want_in "and each by its own test"     'feature.test.sh' "$out"
want_in "including the second"         'refine.test.sh'  "$out"
want "one call per task and no more"   "2" "$(grep -c . "$CLAUDE_LOG")"
want "each task's own answer is kept"  "2" \
  "$(ls "$(driver_state_dir 606)/steps"/build-task-*.json | grep -c . || true)"
want "and the step's own answer file is the last of them" "build" \
  "$(jq -r '.step' "$(driver_state_dir 606)/steps/build.json")"
rm -f "$FIX"/nth.* "$FIX/ai/build.1.jsonl" "$FIX/ai/build.2.jsonl"

echo "--- the answer must build the task this call was given ---"
# The report's two shas say nothing of which task they belong to. So an answer
# returning the PREVIOUS task's title and commits read as a whole report, `bad` stayed 0, and the step reported every task built while one was
# never touched. The two-task case above did exactly that and passed.
# THE TWO GUARDS ARE MEASURED SEPARATELY. Written with one answer for both calls this
# case passed with the title check inert — the SECOND call was caught by the commit-pair
# check instead, so the rc was right for the wrong reason and only the message assertion
# went red on the plant. Here call 2 carries the wrong TITLE and its own commits, so the
# pair check cannot fire and nothing but the title check can catch it.
driver_state_init 707 --worktree "$REPO" --repo "$REPO"
fix_plan 707 2
nth_claude
fix_ai build "$(fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA" "task 1")" \
  superpowers:subagent-driven-development
cp "$FIX/ai/build.jsonl" "$FIX/ai/build.1.jsonl"
fix_ai build "$(fix_build refine.test.sh "bash refine.test.sh" "$R_TEST" "$R_IMPL" "task 1")" \
  superpowers:subagent-driven-development
cp "$FIX/ai/build.jsonl" "$FIX/ai/build.2.jsonl"
out=$(driver_step_build 707 2>&1); rc=$?
want "an answer about another task is sent back" "30" "$rc"
want_in "and names both"  "given 'task 2'" "$out"
want_not_in "and not by the commit-pair check" 'same two commits' "$out"
rm -f "$FIX"/nth.* "$FIX/ai/build.1.jsonl" "$FIX/ai/build.2.jsonl"

echo "--- a title the plan does not carry at all is said, not refused ---"
# The near-miss: a restored full stop, a normalised dash. Nothing in build.md told the
# model the string had to be verbatim, so refusing here sent a correctly-built task
# round the rework loop five times and parked it saying "the tests still do not prove
# the change" — false, about tests that are fine.
driver_state_init 710 --worktree "$REPO" --repo "$REPO"
fix_plan 710 1
fix_ai build "$(fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA" "task 1.")" \
  superpowers:subagent-driven-development
out=$(driver_step_build 710 2>&1); rc=$?
want "a near miss is not a refusal" "0" "$rc"
want_in "and the difference is said"  "calls this task 'task 1.'" "$out"

echo "--- two tasks one change proves are merged into one, not refused ---"
# The right title, a pair already proved for task 1: the change is one, so the tasks
# are one. Refused, #13584 was sent back five times to split a change that was rightly
# whole and parked on a proof that held.
driver_state_init 708 --worktree "$REPO" --repo "$REPO"
fix_plan 708 2
nth_claude
fix_ai build "$(fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA" "task 1")" \
  superpowers:subagent-driven-development
cp "$FIX/ai/build.jsonl" "$FIX/ai/build.1.jsonl"
fix_ai build "$(fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA" "task 2")" \
  superpowers:subagent-driven-development
cp "$FIX/ai/build.jsonl" "$FIX/ai/build.2.jsonl"
out=$(driver_step_build 708 2>&1); rc=$?
want "one change proving two tasks is one task, built" "0" "$rc"
want_in "and it says so"  'same two commits' "$out"
want_in "naming the merge" 'merged, and recorded once' "$out"
rm -f "$FIX"/nth.* "$FIX/ai/build.1.jsonl" "$FIX/ai/build.2.jsonl"

echo "--- a prepare list that is not a list prepared nothing, and says so ---"
# `"prepare": "npx generate"` — `// []` does not fire on a string, `length` is the
# CHARACTER count, every element read errors into /dev/null, and this returned 0
# having run nothing. Measured: 19 for a 19-character string.
jq '.worktree.prepare = "sh -c \"echo generated > .prepared\""' "$REPO/.claude/harness.json" > "$FIX/hc.json"
mv "$FIX/hc.json" "$REPO/.claude/harness.json"
out=$(driver_prepare_worktree "$FIX" 2>&1); rc=$?
want "a string is refused"      "1" "$rc"
want_in "and named as a string" 'is a string' "$out"
want "nothing was prepared"     "no" "$([ -f "$FIX/.prepared" ] && echo yes || echo no)"
jq '.worktree.prepare = ["sh -c \"echo ok\"", 3]' "$REPO/.claude/harness.json" > "$FIX/hd.json"
mv "$FIX/hd.json" "$REPO/.claude/harness.json"
out=$(driver_prepare_worktree "$FIX" 2>&1); rc=$?
want "an entry that is not a command is refused" "1" "$rc"
want_in "and named by its position"              'entry 2' "$out"
jq 'del(.worktree)' "$REPO/.claude/harness.json" > "$FIX/he.json"
mv "$FIX/he.json" "$REPO/.claude/harness.json"
want "and no prepare at all is still normal" "0" "$(driver_prepare_worktree "$FIX" >/dev/null 2>&1; echo $?)"
echo "--- a test-only task reports the break it planted; the driver plants nothing ---"
# The code already exists, so nothing can be red before it. The session breaks the code,
# sees red, restores it, sees green, and names the break; the driver reads it off the branch.
git -C "$REPO" checkout -q -- . 2>/dev/null
printf 'price=100\n' > "$REPO/price.txt"
printf '#!/usr/bin/env bash\ngrep -q price=100 price.txt\n' > "$REPO/price.test.sh"
printf '#!/usr/bin/env bash\ntest -f price.txt\n' > "$REPO/loose.test.sh"
git -C "$REPO" add price.txt price.test.sh loose.test.sh; git -C "$REPO" commit -qm "test: price"
P_SHA=$(git -C "$REPO" rev-parse HEAD)
out=$(driver_report_by_break "$REPO" price.test.sh "$P_SHA" price.txt "price=100" "price=0" 2>&1); rc=$?
want "a break that names code in the commit is taken" "0" "$rc"
want_in "as the session's report"           "reported red with price.txt broken, then green with it restored.*the driver did not plant the break" "$out"
want "the ticket's own tree is untouched"   "price=100" "$(cat "$REPO/price.txt")"

echo "--- a break planted in the test itself proves nothing ---"
out=$(driver_report_by_break "$REPO" price.test.sh "$P_SHA" price.test.sh "grep" "false" 2>&1); rc=$?
want "it cannot be checked"  "3" "$rc"
want_in "and says why"       'test file' "$out"

echo "--- a break whose text is not in the file broke nothing ---"
out=$(driver_report_by_break "$REPO" price.test.sh "$P_SHA" price.txt "price=999" "price=0" 2>&1); rc=$?
want "it cannot be checked"  "3" "$rc"
want_in "and says so"        'not in price.txt' "$out"

echo "--- a break that changes nothing, or names a file that is not there ---"
out=$(driver_report_by_break "$REPO" price.test.sh "$P_SHA" price.txt "price=100" "price=100" 2>&1); rc=$?
want "find equal to replace cannot be checked" "3" "$rc"
want_in "and says so"                          'changes nothing' "$out"
out=$(driver_report_by_break "$REPO" price.test.sh "$P_SHA" nowhere.txt "price=100" "price=0" 2>&1); rc=$?
want "a break file that is not in the commit"  "3" "$rc"
want_in "is named"                             'names a file that is not there' "$out"

echo "--- the build step accepts a test-only answer that names its break ---"
driver_state_init 131 --worktree "$REPO" --repo "$REPO"
fix_plan 131 1
fix_ai build "$(jq -nc --arg t "$P_SHA" '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built", task:"task 1",
  testOnly:{test:{file:"price.test.sh", behaviour:"the price is 100"}, command:"bash price.test.sh", testCommit:$t,
            break:{file:"price.txt", find:"price=100", replace:"price=0"}},
  changed:[{path:"price.test.sh", action:"create"}], changelog:{skipped:"a test-only change"}}')" \
  superpowers:subagent-driven-development
out=$(DRIVER_TICKET=131 driver_step_build 131 2>&1); rc=$?
want "the step finishes"            "0" "$rc"
want_in "naming the reported break" 'price.txt broken' "$out"

echo "--- and sends back a test-only answer whose break names nothing in the code ---"
driver_state_init 132 --worktree "$REPO" --repo "$REPO"
fix_plan 132 1
fix_ai build "$(jq -nc --arg t "$P_SHA" '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built", task:"task 1",
  testOnly:{test:{file:"loose.test.sh", behaviour:"the file exists"}, command:"bash loose.test.sh", testCommit:$t,
            break:{file:"price.txt", find:"price=999", replace:"price=0"}},
  changed:[{path:"loose.test.sh", action:"create"}], changelog:{skipped:"a test-only change"}}')" \
  superpowers:subagent-driven-development
rc=0; DRIVER_TICKET=132 driver_step_build 132 >/dev/null 2>&1 || rc=$?
want "it asks for rework"  "30" "$rc"

# The config is left as the fixture wrote it. Four cases above mutate it, and a suite
# whose end state is not its start state is an ordering dependency nothing states.
git -C "$REPO" checkout -- .claude/harness.json 2>/dev/null || true

echo "--- a build's reworded tests reach the run's ledger, across tries (#11222) ---"
# Its own ticket: 131's task is on record above, and a recorded task is kept, not rebuilt.
export DRIVER_TICKET=133
driver_state_init 133 --worktree "$REPO" --repo "$REPO"
fix_plan 133 1
printf '%s\n' '{"file":"earlier.test.sh","removedBecause":"an earlier try removed it"}' > "$(driver_state_dir 133)/steps/replaced.jsonl"
fix_ai build "$(FIX_REPLACED=feature.test.sh fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA")" \
  superpowers:subagent-driven-development
out=$(driver_step_build 133 2>&1); rc=$?
want "the step finishes"                          "0" "$rc"
want_in "its report is on the ledger"             'feature.test.sh' "$(cat "$(driver_state_dir 133)/steps/replaced.jsonl")"
want_in "and an earlier try's report is still there" 'earlier.test.sh' "$(cat "$(driver_state_dir 133)/steps/replaced.jsonl")"

echo "--- a task sent back is told why on its next try ---"
export DRIVER_TICKET=141
driver_state_init 141 --worktree "$REPO" --repo "$REPO"
fix_plan 141 1
fix_ai build "$(fix_build after.test.sh "bash after.test.sh" "$A_TEST" "$A_IMPL")" superpowers:subagent-driven-development
rc=0; driver_step_build 141 >/dev/null 2>&1 || rc=$?
want "back to build, not on to self-check"              "30" "$rc"
rc=0; driver_step_build 141 >/dev/null 2>&1 || rc=$?
want_in "the retry is handed the reason, as LAST_TRY"   'not in the change commit' "$(cat "$(driver_state_dir 141)/steps/build-task-1.facts/LAST_TRY")"
want_in "and build.md has the place it goes"            '{{LAST_TRY}}' "$(cat "$HERE/../../briefs/build.md")"

echo "--- proof trees an older version left behind are swept; a live run's are kept ---"
# This version makes none. A machine that ran an older one can still hold them.
SW="$FIX/sweep-tmp"; mkdir -p "$SW"
sleep 300 & LIVE=$!
( exit 0 ) & DEAD=$!; wait "$DEAD" 2>/dev/null
mkdir -p "$SW/driver-proof-t7-run$DEAD/before" "$SW/driver-proof-t8-run$LIVE/before" "$SW/driver-proof-t9-runx" "$SW/other-dir"
TMPDIR="$SW" driver_proof_trees_sweep_dead
want "a dead run's trees are removed"       "no"  "$([ -d "$SW/driver-proof-t7-run$DEAD" ] && echo yes || echo no)"
want "a live run's are kept"                "yes" "$([ -d "$SW/driver-proof-t8-run$LIVE" ] && echo yes || echo no)"
want "a name that ends in no pid is left"   "yes" "$([ -d "$SW/driver-proof-t9-runx" ] && echo yes || echo no)"
want "and nothing else in the temp dir is touched" "yes" "$([ -d "$SW/other-dir" ] && echo yes || echo no)"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null

# --- a rework rebuilds what was sent back, not the plan --------------------------
# #13623: six of seven tasks proved, one refused, and the rework round rebuilt all
# seven. A proved task whose plan entry is unchanged and whose commits are still on
# the branch is kept; the refused one, and any later task sharing its files, is built.
plan_files() { # <ticket> <file-of-task-1> <file-of-task-2>
  jq -n --arg a "$2" --arg b "$3" '{step:"plan",skills:["superpowers:writing-plans"],status:"planned",
    designSource:"ticket-body",premise:{verdict:"still-true",evidence:"a.sh:1"},
    tasks:[{title:"task 1",files:[{path:$a,action:"modify"}],tests:[{file:"a.test.sh",behaviour:"x",redWhen:"y"}]},
           {title:"task 2",files:[{path:$b,action:"modify"}],tests:[{file:"b.test.sh",behaviour:"x",redWhen:"y"}]}]}' \
    > "$(driver_state_dir "$1")/steps/plan.json"
}
answer_n() { # <n> <test-file> <command> <test-sha> <impl-sha> <task>
  fix_ai build "$(fix_build "$2" "$3" "$4" "$5" "$6")" superpowers:subagent-driven-development
  cp "$FIX/ai/build.jsonl" "$FIX/ai/build.$1.jsonl"
}

echo "--- a rework builds again only the task that was sent back ---"
export DRIVER_TICKET=801
driver_state_init 801 --worktree "$REPO" --repo "$REPO"
plan_files 801 one.sh two.sh
nth_claude
answer_n 1 feature.test.sh  "bash feature.test.sh"  "$TEST_SHA" "$IMPL_SHA" "task 1"
answer_n 2 after.test.sh    "bash after.test.sh"    "$A_TEST"   "$A_IMPL"   "task 2"
answer_n 3 refine.test.sh   "bash refine.test.sh"   "$R_TEST"   "$R_IMPL"   "task 2"
rc=0; driver_step_build 801 >/dev/null 2>&1 || rc=$?
want "the first pass sends task 2 back"          "30" "$rc"
: > "$CLAUDE_LOG"
rc=0; out=$(driver_step_build 801 2>&1) || rc=$?
want "the rework pass finishes"                  "0" "$rc"
want "and starts one agent, for task 2 alone"    "1" "$(grep -c . "$CLAUDE_LOG")"
want_in "task 1 is kept, and said"               'task 1 — kept' "$out"
want "both answers still reach the review"       "2" "$(grep -c . "$(driver_state_dir 801)/steps/build.all.json")"
rm -f "$FIX"/nth.* "$FIX"/ai/build.[0-9].jsonl

echo "--- a later task sharing files with one sent back is built again too ---"
export DRIVER_TICKET=802
driver_state_init 802 --worktree "$REPO" --repo "$REPO"
plan_files 802 shared.sh shared.sh
nth_claude
answer_n 1 after.test.sh    "bash after.test.sh"    "$A_TEST"   "$A_IMPL"   "task 1"
answer_n 2 refine.test.sh   "bash refine.test.sh"   "$R_TEST"   "$R_IMPL"   "task 2"
answer_n 3 feature.test.sh  "bash feature.test.sh"  "$TEST_SHA" "$IMPL_SHA" "task 1"
answer_n 4 refine.test.sh   "bash refine.test.sh"   "$R_TEST"   "$R_IMPL"   "task 2"
rc=0; driver_step_build 802 >/dev/null 2>&1 || rc=$?
want "the first pass sends task 1 back"          "30" "$rc"
: > "$CLAUDE_LOG"
rc=0; out=$(driver_step_build 802 2>&1) || rc=$?
want "the rework pass finishes"                  "0" "$rc"
want "and builds both: task 2 sits on task 1's file" "2" "$(grep -c . "$CLAUDE_LOG")"
want_not_in "nothing is kept"                    'kept' "$out"
rm -f "$FIX"/nth.* "$FIX"/ai/build.[0-9].jsonl

echo "--- a recorded task whose commits left the branch is built again ---"
export DRIVER_TICKET=803
driver_state_init 803 --worktree "$REPO" --repo "$REPO"
plan_files 803 one.sh two.sh
nth_claude
answer_n 1 feature.test.sh  "bash feature.test.sh"  "$TEST_SHA" "$IMPL_SHA" "task 1"
answer_n 2 refine.test.sh   "bash refine.test.sh"   "$R_TEST"   "$R_IMPL"   "task 2"
answer_n 3 feature.test.sh  "bash feature.test.sh"  "$TEST_SHA" "$IMPL_SHA" "task 1"
answer_n 4 refine.test.sh   "bash refine.test.sh"   "$R_TEST"   "$R_IMPL"   "task 2"
rc=0; driver_step_build 803 >/dev/null 2>&1 || rc=$?
want "the first pass records both"               "0" "$rc"
# A commit nothing on the branch descends from: a reset or a fresh worktree.
GONE=$(git -C "$REPO" commit-tree "HEAD^{tree}" -m "not on the branch")
m="$(driver_state_dir 803)/steps/build-task-1.proved"
jq --arg g "$GONE" '.commits = [$g]' "$m" > "$m.tmp" && mv "$m.tmp" "$m"
: > "$CLAUDE_LOG"
rc=0; out=$(driver_step_build 803 2>&1) || rc=$?
want "the next pass finishes"                    "0" "$rc"
want "and builds task 1 again, keeping task 2"   "1" "$(grep -c . "$CLAUDE_LOG")"
want_in "task 2 is the one kept"                 'task 2 — kept' "$out"
rm -f "$FIX"/nth.* "$FIX"/ai/build.[0-9].jsonl

echo "--- each task's files are formatted and committed with it ---"
# #13623's only red after seven proved tasks was format:changed. Formatted as each task
# lands, the check has nothing left to find.
printf '#!/usr/bin/env bash\nfor f in "$@"; do perl -pi -e "s/UGLY/pretty/g" "$f"; done\n' > "$FIX/fmt.sh"; chmod +x "$FIX/fmt.sh"
FWT="$FIX/fwt"
git -C "$REPO" worktree add -q -b tkt-fmt "$FWT" develop
printf 'UGLY\n' > "$FWT/task.txt"; git -C "$FWT" add task.txt; git -C "$FWT" commit -qm "feat: the task"
cp "$REPO/.claude/harness.json" "$FIX/harness.keep"
jq --arg f "$FIX/fmt.sh" '.driver.formatWrite = $f' "$FIX/harness.keep" > "$REPO/.claude/harness.json"
export DRIVER_TICKET=811
driver_state_init 811 --worktree "$FWT" --repo "$REPO"
fix_plan 811 1
fix_ai build "$(fix_build feature.test.sh "bash feature.test.sh" "$TEST_SHA" "$IMPL_SHA")" superpowers:subagent-driven-development
rc=0; out=$(driver_step_build 811 2>&1) || rc=$?
want "the task is built"                       "0" "$rc"
want "and its file is formatted on the branch" "pretty" "$(git -C "$FWT" show HEAD:task.txt)"
want_in "by a formatting commit"               '^style: ' "$(git -C "$FWT" log -1 --format=%s)"
cp "$FIX/harness.keep" "$REPO/.claude/harness.json"
git -C "$REPO" worktree remove --force "$FWT" >/dev/null 2>&1
suite_end "$FAILED"
