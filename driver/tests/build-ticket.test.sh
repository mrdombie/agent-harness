#!/usr/bin/env bash
# build-ticket.test.sh — the orchestrator, which is the one thing in this design
# that had to move from the agent's judgement into code. Three guarantees, and
# they are the three the epic measured a failure of:
#
#   THE STEPS RUN IN ORDER, every one of them. 158 of 161 runs skipped a step
#   that every instruction called mandatory, because the decision about what came
#   next belonged to the model. Here it belongs to a list.
#   NOTHING IS LOST ON A STOP. A killed run resumes at the step after the last
#   one that finished, and does not re-run what is already done.
#   ANY REFUSAL PARKS. A step that refuses does not fall through to the next one
#   and does not leave the claim held — it parks, with the reason, and stops.
#
# It is tested twice over: against RECORDED steps, which is how a control-flow
# question gets a clean answer, and then against the REAL seven for one whole
# pass, because a suite full of replicas proves the kit and never the product.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
# The gate cap at 1, so a second red here is past it.
export DRIVER_MAX_GATE_FIXES=1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
BT="$HERE/../build-ticket"

# ---- recorded steps ----------------------------------------------------------
# One file per step, each appending its name to a log and returning whatever the
# test asked it to. The step files are found through DRIVER_STEPS_DIR, the same
# seam the real ones are found through — so this exercises the orchestrator's own
# loader rather than a second copy of it.
FAKE="$FIX/fakesteps"; mkdir -p "$FAKE"
RAN="$FIX/ran.log"; : > "$RAN"; export RAN
fake_step() { # <step> [exit-code-sequence…]
  local s="$1"; shift
  local fn="driver_step_${s//-/_}"
  { echo '#!/usr/bin/env bash'
    printf '%s() {\n' "$fn"
    printf '  printf "%%s\\\\n" %s >> "$RAN"\n' "$s"
    printf '  local nf="$FIX/n.%s"; local n=$(( $(cat "$nf" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$nf"\n' "$s"
    printf '  local codes="%s"\n' "${*:-0}"
    printf '  local c; c=$(printf "%%s\\\\n" $codes | sed -n "${n}p")\n'
    printf '  [ -n "$c" ] || c=$(printf "%%s\\\\n" $codes | tail -1)\n'
    printf '  return "$c"\n'
    echo '}'
  } > "$FAKE/$s.sh"
}
fake_park() {
  { echo '#!/usr/bin/env bash'
    echo 'driver_park() { printf "PARK %s | %s | cause=%s\n" "$2" "${3:-}" "${4:-}" >> "$FIX/park.log"; return 20; }'
  } > "$FAKE/park.sh"
}
reset_fakes() { # <exit-code-plan…>  — plan is "step:codes" pairs
  rm -rf "$FAKE" "$STATE/driver"; mkdir -p "$FAKE" "$STATE/driver"
  : > "$RAN"; : > "$FIX/park.log"; rm -f "$FIX"/n.*
  fake_park
  local s
  for s in start size plan build fix compare review self-check record ship quick; do fake_step "$s" 0; done
  local pair
  for pair in "$@"; do fake_step "${pair%%:*}" "${pair#*:}"; done
}
bt() { DRIVER_STEPS_DIR="$FAKE" bash "$BT" "$@" 2>&1; }

echo "--- every step runs, in the declared order ---"
reset_fakes
out=$(bt 101); rc=$?
want "it finishes"        "0" "$rc"
want "all ten ran once" "start size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_in "and it says so"  'shipped|finished|done' "$out"

echo "--- and each one is recorded as finished ---"
export HARNESS_STATE_DIR="$STATE"
. "$HERE/../state.sh" || exit 1
want "the record lists them in order" "start,size,plan,build,fix,compare,review,self-check,record,ship" \
  "$(driver_state_get 101 'done|join(",")')"

echo "--- nothing is lost on a stop: a resumed run picks up where it stopped ---"
# `plan` refuses the first time, so the run parks after `start`. The second run must
# not re-do the WORK that is finished.
#
# start is the exception, and it is not an oversight. It is the re-entry check: the
# hold label, the ticket's state and the claim are all read there, and a park adds
# that label and RELEASES the claim. Skipped on a resume, the ticket a person has
# taken ownership of is built anyway, and the run pushes, marks the pull request
# ready and arms auto-merge while holding no claim at all — so a peer can cut a
# second worktree on the same branch mid-push. So start runs every time, and what
# makes that safe is that it is idempotent: it keeps the worktree and the branch it
# already has.
reset_fakes "plan:24 0"
bt 102 >/dev/null; rc=$?
want "the first run refuses"      "20" "$rc"
want "it got as far as plan"      "start size plan" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "start and size are recorded finished" "start,size" "$(driver_state_get 102 'done|join(",")')"
: > "$RAN"
out=$(bt 102); rc=$?
want "the second run finishes"    "0" "$rc"
want_in "start ran again — it is the re-entry check" '^start$' "$(cat "$RAN")"
want "and nothing else was repeated" "start plan build fix compare review self-check record ship" \
  "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "and plan ran in the resumed run" "1" "$(grep -c '^plan$' "$RAN")"
# Only size was skipped in that run, and the line counts it alone: start re-ran as the
# re-entry check and is never counted, and plan onwards had never finished.
want_in "it counts the one real skip, not start" 'resumed: 1 step\(s\)' "$out"

echo "--- a run that really does skip says how many, not counting the re-entry check ---"
reset_fakes "build:24 0"
bt 119 >/dev/null
want "start, size and plan finished" "start,size,plan" "$(driver_state_get 119 'done|join(",")')"
: > "$RAN"
out=$(bt 119); rc=$?
want "it finishes"                     "0" "$rc"
want_in "and counts the two real skips" 'resumed: 2 step\(s\)' "$out"
want_in "start ran again all the same" '^start$' "$(cat "$RAN")"

echo "--- --restart runs the lot again ---"
: > "$RAN"
out=$(bt 102 --restart); rc=$?
want "it finishes"            "0" "$rc"
want "every step ran again"   "start size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"

echo "--- a refusal parks, with the reason, and does not fall through ---"
reset_fakes "self-check:24"
out=$(bt 103); rc=$?
want "the run stops"                 "20" "$rc"
want "it stopped AT the refusal"     "start size plan build fix compare review self-check" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_not_in "record and ship never ran" 'record|ship' "$(cat "$RAN")"
want_in "it parked"                  'PARK' "$(cat "$FIX/park.log")"
want_in "naming the step"            'self-check' "$(cat "$FIX/park.log")"

echo "--- a note a step left behind becomes the question the park asks ---"
# A refusal's exit code says which check said no; it cannot say WHAT. A step that knows
# — what a review graded critical, major or minor — leaves the text
# on the record, and the park brief asks about that rather than about the code.
# The note is written by the step that refuses, which is the only way a real one
# arrives: a note sitting on the record BEFORE the run belongs to a previous one and
# is cleared, which the next case is about.
reset_fakes
cat > "$FAKE/self-check.sh" <<'SH'
#!/usr/bin/env bash
driver_step_self_check() {
  printf 'self-check\n' >> "$RAN"
  driver_state_set "$1" park_note "the save button on a.ts:9 calls nothing"
  return 24
}
SH
out=$(bt 116); rc=$?
want "the run stops" "20" "$rc"
want_in "and the park asks about the finding" 'the save button on a.ts:9 calls nothing' "$(cat "$FIX/park.log")"
want_not_in "not about the exit code" 'which check said no' "$(cat "$FIX/park.log")"

echo "--- and a note from an earlier step never leaks into a later park ---"
# The leak that matters is a note a step left while SUCCEEDING: nothing consumes it, so
# without the clearing it sits on the record and becomes the question a later, unrelated
# park asks. The first version of this case set the note before the run and called
# `reset_fakes` between the two — which does `rm -rf "$STATE/driver"`, destroying the
# record the note lives on, so "previous run" could never appear whatever the code did.
: > "$FIX/park.log"
reset_fakes
cat > "$FAKE/plan.sh" <<'SH'
#!/usr/bin/env bash
driver_step_plan() {
  printf 'plan\n' >> "$RAN"
  driver_state_set "$1" park_note "a note from the plan step, which then succeeded"
  return 0
}
SH
bt 118 >/dev/null; rc=$?
want "the run finishes"                   "0" "$rc"
want "and the note was cleared, unused"   "" "$(driver_state_get 118 park_note)"
# Now a later step refuses, with no note of its own.
: > "$FIX/park.log"; rm -f "$FIX"/n.*
fake_step plan 0
fake_step review 24
out=$(bt 118 --restart); rc=$?
want "the second run stops"               "20" "$rc"
want_not_in "the plan's old note is gone" 'from the plan step' "$(cat "$FIX/park.log")"
want_in "and the park says what really stopped it" 'review' "$(cat "$FIX/park.log")"

echo "--- a refusal parks, with the reason, and does not fall through ---"
reset_fakes "self-check:24"
out=$(bt 103); rc=$?
want "the run stops"                 "20" "$rc"
want "it stopped AT the refusal"     "start size plan build fix compare review self-check" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_not_in "record and ship never ran" 'record|ship' "$(cat "$RAN")"
want_in "it parked"                  'PARK' "$(cat "$FIX/park.log")"
want_in "naming the step"            'self-check' "$(cat "$FIX/park.log")"

echo "--- a note a step left behind becomes the question the park asks ---"
# A refusal's exit code says which check said no; it cannot say WHAT. A step that knows
# — what a review graded critical, major or minor — leaves the text
# on the record, and the park brief asks about that rather than about the code.
# The note is written by the step that refuses, which is the only way a real one
# arrives: a note sitting on the record BEFORE the run belongs to a previous one and
# is cleared, which the next case is about.
reset_fakes
cat > "$FAKE/self-check.sh" <<'SH'
#!/usr/bin/env bash
driver_step_self_check() {
  printf 'self-check\n' >> "$RAN"
  driver_state_set "$1" park_note "the save button on a.ts:9 calls nothing"
  return 24
}
SH
out=$(bt 116); rc=$?
want "the run stops" "20" "$rc"
want_in "and the park asks about the finding" 'the save button on a.ts:9 calls nothing' "$(cat "$FIX/park.log")"
want_not_in "not about the exit code" 'which check said no' "$(cat "$FIX/park.log")"

echo "--- a question parks with the question, not with a gate's wording ---"
reset_fakes "plan:20"
out=$(bt 104); rc=$?
want "the run stops"        "20" "$rc"
want_in "parked as a question" 'asked|question' "$(cat "$FIX/park.log")"

echo "--- a skipped Skill parks and says so: that is Superpowers not having run ---"
reset_fakes "build:21"
out=$(bt 105); rc=$?
want "the run stops"    "20" "$rc"
want_in "the park names the skill problem" 'Skill' "$(cat "$FIX/park.log")"

echo "--- a review that grades something critical, major or minor sends the work back to FIX ---"
# BLOCKED on round 1, clean on round 2. It goes back to `fix` — the only step that
# reads review.json — not to `build`, which would re-run the original plan task
# blind to what the reviewer just found. That was T2-3: the two-round ceiling
# bounded a loop that could not act on anything.
reset_fakes "review:30 0"
out=$(bt 106); rc=$?
want "it finishes"  "0" "$rc"
want "the rework repeats fix, compare and review, and the gates run once, after it" \
  "start size plan build fix compare review fix compare review self-check record ship" \
  "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "and plan was not repeated"  "1" "$(grep -c '^plan$' "$RAN")"
want "nor was build — the plan task is already built" "1" "$(grep -c '^build$' "$RAN")"
want "the fix step ran on both passes"  "2" "$(grep -c '^fix$' "$RAN")"
want_in "it says which step it went back to" 'back to fix' "$out"
want_in "it says it is a rework round" 'rework|again|round' "$out"

echo "--- the BUILD step sending itself back goes back to BUILD, not to fix ---"
# The other half of the same rule, and the one that breaks if the target is a
# single answer: `fix` is AFTER `build` in the order, so sending a failed build
# there skips `build` entirely — it is not finished, so the walk would never
# return to it and the task would ship unbuilt.
reset_fakes "build:30 0"
out=$(bt 122); rc=$?
want "it finishes"                     "0" "$rc"
want "build ran twice, its own retry"  "2" "$(grep -c '^build$' "$RAN")"
want "and fix ran once, after the build finally passed" "1" "$(grep -c '^fix$' "$RAN")"
want_in "it says it went back to build" 'back to build' "$out"

echo "--- a red self-check goes back to fix, and the gates run again ---"
reset_fakes "self-check:30 0"
out=$(bt 123); rc=$?
want "it finishes"  "0" "$rc"
want "fix, then the gates again" \
  "start size plan build fix compare review self-check fix compare review self-check record ship" \
  "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_in "it says it went back to fix" 'back to fix' "$out"

echo "--- a refusal with no reason on the record says where the reason is (#199) ---"
# "Read the step's own line above" pointed at a line the park comment does not carry.
reset_fakes "self-check:24"
out=$(bt 124); rc=$?
want "it parks"                                  "20" "$rc"
want_not_in "never pointing at a line it lacks"  'line above' "$(cat "$FIX/park.log")"
want_in "it names the host"                      "$(hostname -s)" "$(cat "$FIX/park.log")"
want_in "and the run log"                        '124/log' "$(cat "$FIX/park.log")"

echo "--- a run that uses both budgets in full still finishes ---"
# The build step's ceiling is its own (5 tries) and the reviewer's is its own (2
# rounds). A single counter set to the build's number trips on the SUM: four build
# failures then two review rounds is six, inside both budgets and over that ceiling.
# The run then parks accusing a step of not counting, and never reaches its last
# review pass.
reset_fakes "build:30 30 30 30 0" "review:30 30 0"
out=$(bt 121); rc=$?
want "it finishes rather than accusing a step" "0" "$rc"
want_not_in "and never says the loop did not settle" 'did not settle' "$(cat "$FIX/park.log")"
# Five build calls for its own four failures plus the pass. A review rework now
# rewinds to `fix`, not to `build`, so the build step is not re-run for them — the
# task is built and what is wrong with it is the reviewer's list.
want "build ran for its own tries and no more"  "5" "$(grep -c '^build$' "$RAN")"
want "the fix step ran once per pass"           "3" "$(grep -c '^fix$' "$RAN")"
want "and the reviewer all three of its passes" "3" "$(grep -c '^review$' "$RAN")"

echo "--- a rework that never settles parks rather than spinning ---"
# The real build step parks itself at five tries. A step that returns 30 for ever
# must still terminate: an unbounded loop is a run that never finishes and never
# parks, which is indistinguishable from a hung agent.
reset_fakes "review:30"
bounded() { perl -e 'alarm 60; exec @ARGV or exit 127' -- "$@"; }
out=$(bounded env DRIVER_STEPS_DIR="$FAKE" bash "$BT" 107 2>&1); rc=$?
want "it parks rather than spinning"  "20" "$rc"
want_in "and says the loop did not settle" 'settle|rework' "$(cat "$FIX/park.log")"
rounds=$(grep -c '^review$' "$RAN")
if [ "$rounds" -le 12 ]; then ok "it stopped after $rounds rounds, not more"; else bad "ran $rounds rework rounds — the ceiling did not hold"; fi

echo "--- a step named in the order with no file refuses BY NAME ---"
# Silence is the failure being prevented: a walk that skips a step it cannot find
# reports exactly like a walk where that step passed.
reset_fakes
rm -f "$FAKE/review.sh"
out=$(bt 108); rc=$?
if [ "$rc" -ne 0 ]; then ok "it refuses"; else bad "a missing step file must not pass"; fi
want_in "naming the step"  'review' "$out"
# Pinned on the wording, not just on the non-zero. Deleting the existence check
# still refuses — sourcing a file that is not there fails too — so a test that
# only reads the exit code cannot tell "the order names a step that does not
# exist" from "that file would not load", and the operator is told the wrong
# thing about their own configuration.
want_in "and saying the ORDER names it" 'the order names' "$out"
want_not_in "and nothing shipped" '^ship$' "$(cat "$RAN")"

echo "--- a step file that defines no step function refuses too ---"
reset_fakes
echo '#!/usr/bin/env bash' > "$FAKE/record.sh"
out=$(bt 109); rc=$?
if [ "$rc" -ne 0 ]; then ok "it refuses"; else bad "an empty step file must not pass"; fi
want_in "naming the function it wanted" 'driver_step_record' "$out"

echo "--- an already-finished ticket is a no-op that says so ---"
# start still re-runs, because it is the re-entry check and re-checking a finished
# ticket's claim and labels costs nothing. Nothing else does, and the run says so
# rather than reporting a second ship.
# Finished means its pull request is open (or merged): one with neither is a fresh build.
reset_fakes
bt 110 >/dev/null
: > "$RAN"
cp "$FIX/gh/prs.json" "$FIX/prs.keep" 2>/dev/null || printf '[]\n' > "$FIX/prs.keep"
jq -n '[{number:70, headRefName:"tkt-110/ticket-110", headRefOid:"h", isDraft:false, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 110); rc=$?
cp "$FIX/prs.keep" "$FIX/gh/prs.json"
want "it finishes"                  "0" "$rc"
want "only the re-entry check ran"  "start" "$(tr -d '\n' < "$RAN")"
# Anchored on `nothing left` alone: `already` also appears in "N step(s) were already
# finished", the line a resumed run prints — so deleting the no-op branch left this
# green while the run reported a second ship.
want_in "and it says there is nothing left" 'nothing left' "$out"

echo "--- a broken-shaped answer parks, naming the schema to look at ---"
reset_fakes "plan:22"
out=$(bt 111); rc=$?
want "the run stops" "20" "$rc"
want_in "and points at the schema" 'schemas/plan.json' "$(cat "$FIX/park.log")"

echo "--- an API error twice is the machine's park: exit 33, driver cause, never the owner's ---"
# #13642: a false safeguards flag on the review reply parked for the owner as his question.
reset_fakes "review:33"
out=$(bt 112); rc=$?
want "the run's exit says machine"     "33" "$rc"
want_in "the park says machine fault"  'PARK machine fault' "$(cat "$FIX/park.log")"
want_in "and it is the driver's"       'cause=driver' "$(cat "$FIX/park.log")"

echo "--- a missing brief parks, and says the briefs are a separate deliverable ---"
# 23 is not a failure of the ticket. The briefs land under their own number, so a
# driver that met this before they did has to say which is missing rather than
# blaming the work.
reset_fakes "build:23"
out=$(bt 112); rc=$?
want "the run stops" "20" "$rc"
want_in "naming the brief file" 'briefs/build.md' "$(cat "$FIX/park.log")"

echo "--- a rework with nowhere to go back to parks, it does not loop on itself ---"
# An order without a build step cannot honour "go back to the build". Re-running
# the reviewer would be a loop over the same tree for ever.
reset_fakes "review:30"
out=$(bt 113 --steps "start plan review ship"); rc=$?
want "the run stops"  "20" "$rc"
want_in "and says there is no build step" 'no build step' "$(cat "$FIX/park.log")"
want "review ran once, not for ever" "1" "$(grep -c '^review$' "$RAN")"

echo "--- --steps is honoured, so an order can be shortened deliberately ---"
reset_fakes
# Through the FLAG, not through DRIVER_STEPS. The env var is read by driver-env
# and would pass with the flag deleted — which it did, until this line changed:
# the assertion was named for --steps and measuring something else.
out=$(bt 114 --steps "start plan"); rc=$?
want "it finishes"             "0" "$rc"
want "only those two ran"      "start plan" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"

echo "--- no park step: nothing may start ---"
# Park is the exit from every other step, so discovering it is missing at the
# moment it is needed is discovering it too late. It is checked before the walk.
reset_fakes
rm -f "$FAKE/park.sh"
out=$(bt 115); rc=$?
if [ "$rc" -ne 0 ]; then ok "it refuses before running anything"; else bad "a missing park step must not pass"; fi
want "and no step ran"        "" "$(tr -d '\n' < "$RAN")"
want_in "saying why it matters" "every other step's refusal" "$out"

echo "--- refusals of the call itself ---"
if bt >/dev/null 2>&1; then bad "no ticket must refuse"; else ok "no ticket refuses"; fi
if bt abc >/dev/null 2>&1; then bad "a non-number must refuse"; else ok "a non-number refuses"; fi
if bt 101 --nonsense >/dev/null 2>&1; then bad "an unknown flag must refuse"; else ok "an unknown flag refuses"; fi

# ---- the real seven ----------------------------------------------------------
# Everything above is control flow over recorders. This runs the orchestrator
# against the steps that actually ship, once, end to end: a real git repo, a real
# origin, real commits whose test goes red then green, and transcripts standing in
# only for the model. Nothing pins the wiring except a test that reads the wiring.
echo "--- the real seven, one whole pass ---"
rm -rf "$STATE/driver"; mkdir -p "$STATE/driver"
: > "$GH_LOG"; : > "$CLAUDE_LOG"
git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop

TICKET=201
fix_issue "$TICKET" OPEN "status:ready"

# The briefs the AI steps read, each naming the Skill the driver then insists on
# seeing in the transcript. Superpowers is CALLED here, never copied.
fix_brief plan   superpowers:writing-plans
fix_brief build  superpowers:subagent-driven-development
fix_brief review superpowers:requesting-code-review

# A worktree carrying the two commits the build step's proof is made of: one that
# adds a test which fails, one that makes it pass.
WT="$FIX/wt$TICKET"
git -C "$REPO" worktree add -q "$WT" -b "tkt-$TICKET/work" develop
mkdir -p "$WT/t"
cat > "$WT/t/check.sh" <<'SH'
#!/usr/bin/env bash
grep -q 'the-feature' "$(dirname "$0")/../feature.txt" 2>/dev/null
SH
git -C "$WT" add t/check.sh
git -C "$WT" -c user.email=t@example.invalid -c user.name=T commit -qm "test: the feature is present"
TSHA=$(git -C "$WT" rev-parse HEAD)
printf 'the-feature\n' > "$WT/feature.txt"
git -C "$WT" add feature.txt
git -C "$WT" -c user.email=t@example.invalid -c user.name=T commit -qm "feat: the feature"
ISHA=$(git -C "$WT" rev-parse HEAD)

# THE ANSWERS ARE THE CONTRACT'S SHAPE, because the steps read the contract now.
# They were `status:"ok"` with top-level `files`/`tests` and a build `items` array —
# names briefs/schemas/*.json do not have — and this section is the only place the
# real seven ever ran, so the shapes the real steps read had nothing pinning them.
fix_ai plan "$(jq -nc \
  '{step:"plan", skills:["superpowers:writing-plans"], status:"planned",
    designSource:"ticket-body",
    premise:{verdict:"still-true", evidence:"feature.txt does not exist yet"},
    tasks:[{title:"the feature is present",
            files:[{path:"feature.txt", action:"create"}],
            tests:[{file:"t/check.sh", behaviour:"feature.txt carries the-feature",
                    redWhen:"feature.txt is deleted"}]}]}')" \
  superpowers:writing-plans
fix_ai build "$(jq -nc --arg ts "$TSHA" --arg is "$ISHA" \
  '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built",
    task:"the feature is present",
    testFirst:{test:{file:"t/check.sh", behaviour:"feature.txt carries the-feature",
                     redWhen:"feature.txt is deleted"},
               command:"bash t/check.sh", testCommit:$ts, implCommit:$is,
               failedBefore:true, redOutput:"FAIL", passedAfter:true, greenOutput:"PASS"},
    changed:[{path:"feature.txt", action:"create"}],
    changelog:{skipped:"a fixture change"}}')" \
  superpowers:subagent-driven-development
fix_ai review '{"step":"review","skills":["superpowers:requesting-code-review"],"status":"reviewed","round":1,"verdict":"SHIP","findings":[]}' \
  superpowers:requesting-code-review

# The claim the start step re-enters through, and the worktree it works in.
driver_state_init "$TICKET" --worktree "$WT" --branch "tkt-$TICKET/work"
out=$(HARNESS_STATE_DIR="$STATE" bash "$BT" "$TICKET" 2>&1); rc=$?
printf '%s\n' "$out" | sed 's/^/    /'
want "the real seven finish"        "0" "$rc"
# The branch on the record is the branch that ships. A second name here would put
# the worktree, the commits and the pull request on three different branches.
want "start kept the branch it was given" "tkt-$TICKET/work" "$(driver_state_get "$TICKET" branch)"
want "and recorded the ticket's subject for the PR title" "Ticket $TICKET" "$(driver_state_get "$TICKET" title)"
want_in "which is what the pull request is titled with" "Ticket $TICKET" "$(cat "$GH_LOG")"
want "every one is recorded"        "start,size,plan,build,fix,compare,review,self-check,record,ship" \
  "$(driver_state_get "$TICKET" 'done|join(",")')"
want_in "the plan named its Skill and the log showed it" 'superpowers:writing-plans ran' "$out"
want_in "the build took the session's report of red before green" 'reported red at .*then green' "$out"
want_in "the gates were read by exit code"  'gate\(s\) green' "$out"
want "the branch really reached origin"     "1" \
  "$(git -C "$FIX/origin" rev-parse --verify "tkt-$TICKET/work" >/dev/null 2>&1 && echo 1)"
want_in "the pull request opened as a draft" 'pr create.*--draft' "$(cat "$GH_LOG")"
want_in "and was marked ready once reviewed" 'pr ready' "$(cat "$GH_LOG")"
want "the verdict recorded is the reviewer's" "SHIP" "$(driver_state_get "$TICKET" review_verdict)"

# ONE AGENT PER STEP, AND NEVER SEVERAL ON ONE TICKET (Dom, 2026-09-27). Splitting
# the work inside a ticket is Superpowers' job — the build brief invokes
# subagent-driven-development and THAT fans out, with a fresh helper per task. The
# driver fanning out itself is the thing being ruled out, and the only way to see
# it is to count the runner's invocations: three AI steps, three calls, no more.
want "the agent ran once per AI step and no more" "plan build review" \
  "$(tr '\n' ' ' < "$CLAUDE_LOG" | sed 's/ $//')"
want "and three calls in total, not a fan-out" "3" "$(grep -c . "$CLAUDE_LOG")"
# The line that used to sit here grepped CLAUDE_LOG for `spawn|--parallel|&$`. That
# file is written by the runner stub as one bare step name per line, so nothing the
# driver could possibly do would put those strings in it: a driver that forked three
# parallel agents would log "build build build" and the assertion would still pass.
# The count above is what measures the rule; this measures that no step was reached
# through anything but its own single call.
want "no step was run twice in one pass" "0" "$(sort "$CLAUDE_LOG" | uniq -d | grep -c . || true)"

echo "--- a resumed run is still stopped by the label a person owns it with ---"
# This is the consequence of the re-entry rule, measured against the real start step.
# A park adds the hold label and releases the claim; the only gates that read either
# live in start. Skipped on a resume, the run pushes, marks the pull request ready
# and arms auto-merge on a ticket a person has taken — holding no claim, so a peer
# can cut a second worktree on the same branch while it does.
rm -rf "$STATE/driver"; mkdir -p "$STATE/driver"
: > "$GH_LOG"
fix_issue 203 OPEN "status:ready,needs:human-approval"
driver_state_init 203 --worktree "$WT" --branch "tkt-$TICKET/work"
for st in start plan build fix compare review self-check record; do driver_state_done 203 "$st"; done
out=$(HARNESS_STATE_DIR="$STATE" bash "$BT" 203 2>&1); rc=$?
want "it stops"                         "20" "$rc"
want_in "because a person owns it"      'needs:human-approval' "$out"
want_not_in "nothing was pushed ready"  'pr ready' "$(cat "$GH_LOG")"
want_not_in "and auto was never armed"  'pr merge' "$(cat "$GH_LOG")"

echo "--- the real steps park a real refusal: a skipped Skill is not a pass ---"
# The same transcript with the Skill call removed. Nothing else changes, so what
# this measures is the check and not the shape of the answer.
rm -rf "$STATE/driver"; mkdir -p "$STATE/driver"
fix_ai plan "$(jq -nc \
  '{step:"plan", skills:["superpowers:writing-plans"], status:"planned",
    designSource:"ticket-body",
    premise:{verdict:"still-true", evidence:"feature.txt does not exist yet"},
    tasks:[{title:"the feature is present",
            files:[{path:"feature.txt", action:"create"}],
            tests:[{file:"t/check.sh", behaviour:"feature.txt carries the-feature",
                    redWhen:"feature.txt is deleted"}]}]}')"
driver_state_init 202 --worktree "$WT" --branch "tkt-$TICKET/work"
fix_issue 202 OPEN "status:ready"
out=$(HARNESS_STATE_DIR="$STATE" bash "$BT" 202 2>&1); rc=$?
want "it stops"                    "20" "$rc"
want_in "because the Skill never ran" 'does not contain any of those Skill calls' "$out"
want_in "and the ticket is parked"    'parked' "$out"

echo "--- the re-plan command compare's park note gives re-runs plan, then carries on (#11208) ---"
# A plan that called a change visible and named no screen state parks at compare,
# and the note says: build-ticket N --restart --steps plan && build-ticket N.
# Without --restart, a done plan is skipped and compare refuses again for ever.
reset_fakes "compare:24 0"
out=$(bt 130); rc=$?
want "the first walk stops at compare" "start size plan build fix compare" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
: > "$RAN"
out=$(bt 130 --restart --steps plan); rc=$?
want "the first half of the command runs plan again" "plan" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
: > "$RAN"
out=$(bt 130); rc=$?
want "and the second carries on from compare" "start compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"

echo "--- --brief: a build with the note, PR or no PR; there is no repair route ---"
reset_fakes; printf '[]\n' > "$FIX/gh/prs.json"
printf 'The owner answered q2: keep the old copy.\n' > "$FIX/brief-g.md"
bt 423 --brief "$FIX/brief-g.md" >/dev/null; rc=$?
want "with no PR it finishes"                "0" "$rc"
want "as a build, every step of it"          "start size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "the record says build"                 "build" "$(driver_state_get 423 mode)"
want "and keeps the note for every step"     "The owner answered q2: keep the old copy." "$(cat "$(driver_state_get 423 run_brief)" 2>/dev/null)"
reset_fakes
jq -n '[{number:64, headRefName:"tkt-422/work", headRefOid:"b1", isDraft:false, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
bt 422 --brief "$FIX/brief-g.md" >/dev/null; rc=$?
want "with an open PR it is still the build order (start finds the PR)" "start size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
printf '[]\n' > "$FIX/gh/prs.json"
for f in --repair --repair-class --adopt; do
  rc=0; bt 425 "$f" "$FIX/brief-g.md" >/dev/null || rc=$?
  want "$f is no flag any more"              "2" "$rc"
done

echo "--- start finding an open PR ends the run: exit 31, no park, no requeue, nothing after it ---"
reset_fakes "start:31"; rm -rf "$STATE/coordinator"
out=$(bt 426 --brief "$FIX/brief-g.md"); rc=$?
want "it exits has-a-PR"                     "31" "$rc"
want "only start ran"                        "start" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "nothing parks"                         "" "$(cat "$FIX/park.log")"
want "nothing went back on the queue"        "" "$(jq -r '.tickets[]? | select(.n == 426) | .n' "$STATE/coordinator/queue.json" 2>/dev/null)"

echo "--- start reading another repo's ticket ends the run: exit 36, no park, no requeue, nothing after it ---"
reset_fakes "start:36"; rm -rf "$STATE/coordinator"
out=$(bt 429 --brief "$FIX/brief-g.md"); rc=$?
want "it exits as another repo's"            "36" "$rc"
want "only start ran"                        "start" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "nothing parks"                         "" "$(cat "$FIX/park.log")"
want "nothing went back on the queue"        "" "$(jq -r '.tickets[]? | select(.n == 429) | .n' "$STATE/coordinator/queue.json" 2>/dev/null)"

echo "--- a Fix: brief on a shipped ticket walks the steps again; any other brief does not ---"
# The coordinator's fix round sends a red PR back to its builder (scripts/rebuild.sh). This
# host shipped it, so its record says every step finished: read as that, nothing would run.
reset_fakes; printf '[]\n' > "$FIX/gh/prs.json"
bt 427 >/dev/null
jq -n '[{number:66, headRefName:"tkt-427/work", headRefOid:"c1", isDraft:false, mergeStateStatus:"BLOCKED"}]' > "$FIX/gh/prs.json"
: > "$RAN"; bt 427 --brief "$FIX/brief-g.md" >/dev/null
want "an ordinary brief on a shipped ticket: only start re-checks" "start" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
printf 'Coordinator note (new): Fix: PR #66 — required check(s) failed: unit\n\nFix only what those checks report.\n' > "$FIX/brief-fix.md"
: > "$RAN"; out=$(bt 427 --brief "$FIX/brief-fix.md"); rc=$?
want "a Fix: brief: it finishes"             "0" "$rc"
want "  every step runs again"               "start size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "  the shipped record is kept aside"    "1" "$(ls -d "$STATE/driver"/427.set-aside-* 2>/dev/null | grep -c .)"
want_in "  and it says so"                   "fix: #427's shipped record moved to" "$out"
echo "  a clash already cleared owes no round: nothing runs, nothing parks, the PR stays ready"
printf 'Coordinator note (new): Fix: PR #66 — it conflicts with its base branch\n' > "$FIX/brief-clash.md"
clash_prs() { jq -n --arg m "$1" --argjson d "$2" '[{number:66, headRefName:"tkt-427/work", headRefOid:"c1", isDraft:$d, mergeStateStatus:"BLOCKED", mergeable:$m}]' > "$FIX/gh/prs.json"; }
aside() { ls -d "$STATE/driver"/427.set-aside-* 2>/dev/null | grep -c .; }
_was=$(aside); clash_prs MERGEABLE false; : > "$RAN"; : > "$FIX/park.log"
out=$(bt 427 --brief "$FIX/brief-clash.md"); rc=$?
want "  it exits as having its PR"           "31" "$rc"
want "  no step ran"                         "" "$(tr '\n' ' ' < "$RAN")"
want "  nothing parked"                      "" "$(cat "$FIX/park.log")"
want "  the shipped record is where it was"  "$_was" "$(aside)"
want_in "  and it says why"                  'PR #66 no longer conflicts' "$out"
for _m in CONFLICTING UNKNOWN; do
  clash_prs "$_m" false; : > "$RAN"; bt 427 --brief "$FIX/brief-clash.md" >/dev/null
  want_in "  $_m: the round runs"            '^start' "$(tr '\n' ' ' < "$RAN")"
done

echo "  a fix run stopped part-way resumes its own record, never set aside"
reset_fakes "compare:20 0"; printf '[]\n' > "$FIX/gh/prs.json"
bt 428 --brief "$FIX/brief-fix.md" >/dev/null
jq -n '[{number:66, headRefName:"tkt-428/work", headRefOid:"c1", isDraft:true, mergeStateStatus:"BLOCKED"}]' > "$FIX/gh/prs.json"
: > "$RAN"; bt 428 --brief "$FIX/brief-fix.md" >/dev/null
want "  it resumes where it stopped"         "start compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "  nothing was set aside"               "0" "$(ls -d "$STATE/driver"/428.set-aside-* 2>/dev/null | grep -c .)"
printf '[]\n' > "$FIX/gh/prs.json"

echo "--- a fix round keeps how its pull request stood when it began, for a park (#22096) ---"
# A park of the round leaves a pull request that was ready as it found it (park.test.sh).
reset_fakes; printf '[]\n' > "$FIX/gh/prs.json"; bt 441 >/dev/null
jq -n '[{number:66, headRefName:"tkt-441/work", headRefOid:"c1", isDraft:false, mergeable:"CONFLICTING", mergeStateStatus:"DIRTY"}]' > "$FIX/gh/prs.json"
: > "$RAN"; bt 441 --brief "$FIX/brief-clash.md" >/dev/null
want_in "still clashing: the round runs"         '^start' "$(tr '\n' ' ' < "$RAN")"
want "  and the record says it was ready"        "ready 66" "$(jq -r '.fix_pr_was // ""' "$STATE/driver/441/state.json")"
reset_fakes; printf '[]\n' > "$FIX/gh/prs.json"; bt 442 >/dev/null
jq -n '[{number:66, headRefName:"tkt-442/work", headRefOid:"c1", isDraft:true, mergeable:"CONFLICTING", mergeStateStatus:"DIRTY"}]' > "$FIX/gh/prs.json"
bt 442 --brief "$FIX/brief-clash.md" >/dev/null
want "  a draft is kept as a draft"              "draft 66" "$(jq -r '.fix_pr_was // ""' "$STATE/driver/442/state.json")"
printf '[]\n' > "$FIX/gh/prs.json"

echo "--- a brief over 4 KB is cut, says so, and keeps the whole of it beside ---"
reset_fakes; printf '[]\n' > "$FIX/gh/prs.json"
head -c 6000 /dev/zero | tr '\0' 'x' > "$FIX/brief-big.md"
bt 429 --brief "$FIX/brief-big.md" >/dev/null
RB=$(driver_state_get 429 run_brief)
want "what the steps read is capped"         "yes" "$([ "$(wc -c < "$RB")" -lt 4400 ] && echo yes || echo "no ($(wc -c < "$RB"))")"
want_in "with a notice a reader sees"        'brief was 6000 bytes' "$(cat "$RB")"
want "and the whole brief is kept"           "6000" "$(wc -c < "${RB%.md}.full.md" 2>/dev/null | tr -d ' ')"

echo "--- an answered BUILD park resumes the build, PR or no PR (agent-harness#675) ---"
# A person-cause park during a build opens a draft PR. The answer comes back with a
# brief. Routed on the PR it once ran a repair order and skipped compare (only a person
# sanctions a deviation) and the build's own proof, then readied and armed the PR. The
# record decides.
BUILD_TAIL="start compare review self-check record ship"
park_at_compare() { # <ticket> — a build parked at compare, with the draft PR its park opened
  reset_fakes "compare:20 0"
  bt "$1" >/dev/null
  jq -n --arg b "tkt-$1/work" '[{number:70, headRefName:$b, headRefOid:"d1", isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
  : > "$RAN"
}
printf 'The owner answered q8: the deviation is approved.\n' > "$FIX/brief-k.md"
park_at_compare 501
want "fixture: the build parked at compare"  "start,size,plan,build,fix" "$(driver_state_get 501 'done|join(",")')"
out=$(bt 501 --brief "$FIX/brief-k.md"); rc=$?
want "--brief: it finishes"                  "0" "$rc"
want "--brief: the build resumes at compare, ship only after it" "$BUILD_TAIL" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "--brief: the record stays a build"     "build" "$(driver_state_get 501 mode)"
want "--brief: with the answer for every step" "The owner answered q8: the deviation is approved." "$(cat "$(driver_state_get 501 run_brief)" 2>/dev/null)"
park_at_compare 502
bt 502 >/dev/null
want "no brief: the build resumes at compare" "$BUILD_TAIL" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
reset_fakes "compare:20"
bt 504 >/dev/null
jq -n '[{number:71, headRefName:"tkt-504/work", headRefOid:"d2", isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"; : > "$RAN"
bt 504 --brief "$FIX/brief-k.md" >/dev/null; rc=$?
want "compare still refusing: it parks again" "20" "$rc"
want_not_in "and ship never runs"            'ship' "$(cat "$RAN")"

echo "--- a stale record does not outrank the live PR: it is set aside and the old build is not resumed ---"
# The record outranks the PR only while it is that PR's: the same branch, still the
# draft its park opened, its head inside the record's work. A person or /claim moved
# on, and resuming the old build would rebuild over their work.
park_at_compare 511
jq -n '[{number:73, headRefName:"tkt-511/work", headRefOid:"d1", isDraft:false, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 511 --brief "$FIX/brief-k.md"); rc=$?
want "a PR made ready since: a fresh walk, not the old build's tail" "start size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_in "and it says the record is stale"      'record is stale.*ready' "$out"
want "the old record is kept aside"            "1" "$(ls -d "$STATE/driver/511.stale-"* 2>/dev/null | wc -l | tr -d ' ')"
park_at_compare 512
driver_state_set 512 branch tkt-512/work
jq -n '[{number:74, headRefName:"tkt-512-other", headRefOid:"d1", isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 512 --brief "$FIX/brief-k.md"); rc=$?
want_in "a PR on another branch: stale"        'record is stale.*tkt-512/work.*tkt-512-other' "$out"
park_at_compare 513
git -C "$REPO" commit -q --allow-empty -m "somebody else's commit"
moved=$(git -C "$REPO" rev-parse HEAD); git -C "$REPO" reset -q --hard HEAD~1
driver_state_set 513 worktree "$REPO"
jq -n --arg h "$moved" '[{number:75, headRefName:"tkt-513/work", headRefOid:$h, isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 513 --brief "$FIX/brief-k.md"); rc=$?
want_in "a PR head the record never saw: stale" 'record is stale.*moved since' "$out"
park_at_compare 514
driver_state_set 514 worktree "$REPO"
jq -n --arg h "$(git -C "$REPO" rev-parse HEAD)" '[{number:76, headRefName:"tkt-514/work", headRefOid:$h, isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 514 --brief "$FIX/brief-k.md"); rc=$?
want "the record's own draft at its own head: the build resumes" "$BUILD_TAIL" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_not_in "and is not called stale"          'stale' "$out"
# "Update branch" on the parked draft (agent-harness#878): the PR head is the record's
# head plus the base merged in. Called stale, the record went aside and the ticket was
# skipped for nine hours. The tree is brought up to it and the build resumes.
park_at_compare 515
driver_state_set 515 worktree "$REPO"
was=$(git -C "$REPO" rev-parse HEAD); base_was=$(git -C "$FIX/origin" rev-parse develop)
onbase=$(git -C "$REPO" commit-tree -p "$base_was" -m "work on the base" "$(git -C "$REPO" rev-parse "$base_was^{tree}")")
git -C "$REPO" push -q origin "$onbase:refs/heads/develop"
merged=$(git -C "$REPO" commit-tree -p "$was" -p "$onbase" -m "Merge develop into the draft" "$(git -C "$REPO" rev-parse "$was^{tree}")")
jq -n --arg h "$merged" '[{number:77, headRefName:"tkt-515/work", headRefOid:$h, isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 515 --brief "$FIX/brief-k.md"); rc=$?
want "the base merged into the draft: the build resumes" "$BUILD_TAIL" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_not_in "and is not called stale"          'stale' "$out"
want "and the tree stands at the PR's head"   "$merged" "$(git -C "$REPO" rev-parse HEAD)"
want "no record is set aside"                  "0" "$(ls -d "$STATE/driver/515.stale-"* 2>/dev/null | wc -l | tr -d ' ')"
git -C "$REPO" reset -q --hard "$was"
# A person's commit on top of that merge is still theirs: stale, as before.
park_at_compare 516
driver_state_set 516 worktree "$REPO"
theirs=$(git -C "$REPO" commit-tree -p "$merged" -m "a person's commit" "$(git -C "$REPO" rev-parse "$merged^{tree}")")
jq -n --arg h "$theirs" '[{number:78, headRefName:"tkt-516/work", headRefOid:$h, isDraft:true, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 516 --brief "$FIX/brief-k.md"); rc=$?
want_in "a person's commit on top of the merge: stale" 'record is stale.*moved since' "$out"
want "and the tree is not moved"               "$was" "$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" push -q -f origin "$base_was:refs/heads/develop"; git -C "$REPO" fetch -q origin

echo "--- the open PRs come from the shared copy while it is young ---"
reset_fakes; jq -n '[{number:78, headRefName:"tkt-517-x", isDraft:false}]' > "$FIX/gh/prs.json"; : > "$GH_LOG"; rm -f "$STATE/swarm/prs.json"
( . "$HERE/../driver-env.sh"; DRIVER_PRS_MAX_AGE=300; driver_open_prs_for 517 >/dev/null; driver_open_prs_for 517 >/dev/null )
want "two reads, one call to GitHub"           "1" "$(grep -c 'OpenPullRequests' "$GH_LOG")"
printf '[]\n' > "$FIX/gh/prs.json"
echo "--- a question goes to whoever owns its answer: the PM for ticket shape, the owner otherwise ---"
# Every question used to park as the owner's: three of them on 2026-10-17/18 asked
# which repo a change belonged in, and each sat in the owner's sign-off queue. The
# step says who answers in `questionFor`; anything but `pm` is the owner's, because
# an unclassified question in the PM's lane is one the owner never sees.
ask_case() { # <ticket> <questionFor-or-empty>
  reset_fakes "plan:20"
  mkdir -p "$STATE/driver/$1/steps"
  jq -nc --arg f "$2" '{step:"plan", status:"park", question:"which repo does this belong in?"}
      + (if $f == "" then {} else {questionFor:$f} end)' > "$STATE/driver/$1/steps/plan.json"
  bt "$1" >/dev/null
  sed -n 's/.*| cause=//p' "$FIX/park.log" | tail -1
}
want "a pm question parks for the PM"            "pm"     "$(ask_case 140 pm)"
want "an owner question parks for the owner"     "person" "$(ask_case 141 owner)"
want "an unclassified question is the owner's"   "person" "$(ask_case 142 "")"
want "and so is a classification it cannot read" "person" "$(ask_case 143 "the PM, probably")"

echo "--- a resume re-plans when the ticket body changed since the plan ---"
# A resumed run reused its stored plan after the PM edited the ticket and re-ran
# tasks the PM had removed. The body read when the plan ran is hashed onto the
# record; a different body on resume sends the walk back to plan.
body_issue() { # <n> <body>
  mkdir -p "$FIX/gh"
  jq -n --arg n "$1" --arg b "$2" '{number:($n|tonumber), title:"t", state:"OPEN",
      labels:[{name:"status:ready"}], body:$b}' > "$FIX/gh/issue-$1.json"
}
reset_fakes "build:24 0"
body_issue 144 "first version of the ticket"
bt 144 >/dev/null
want "the first walk parks after the plan" "start size plan build" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
: > "$RAN"
body_issue 144 "the PM removed a task"
out=$(bt 144); rc=$?
want "an edited ticket is planned again" "start plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_in "and the run says why" 'changed since it was planned' "$out"

reset_fakes "build:24 0"
body_issue 145 "the same ticket"
bt 145 >/dev/null
: > "$RAN"
out=$(bt 145); rc=$?
want "an unchanged ticket keeps its plan" "start build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"

echo "--- GitHub unreadable at start: the ticket is left ready, never parked ---"
# 2026-10-19: the open-PR read 504'd every tick, start refused (24) and every ticket
# it reached was parked. The real start and park, so the label edit is what is read.
rm -f "$STATE/swarm/prs.json"; echo "open-prs" > "$FIX/gh-fail"; : > "$GH_LOG"
fix_issue 150 OPEN "status:ready"
out=$(DRIVER_LOOKUP_RETRY_SEC=0 bash "$BT" 150 2>&1); rc=$?
rm -f "$FIX/gh-fail"
want "it stops as unread"                      "26" "$rc"
want_not_in "and nothing is labelled parked"   'status:parked' "$(cat "$GH_LOG")"
want_not_in "or opened as a draft"             '^pr create' "$(cat "$GH_LOG")"
want_in "and it says the next tick tries again" 'next tick' "$out"
reset_fakes "start:26"; rm -rf "$STATE/coordinator"
printf 'Resume: PR #80 is red\n' > "$FIX/brief-u.md"
bt 151 --brief "$FIX/brief-u.md" >/dev/null; rc=$?
want "a run that cannot read GitHub at start stops as unread" "26" "$rc"
want "without parking"                         "" "$(cat "$FIX/park.log")"
want "and its brief is back on the queue"      "Resume: PR #80 is red" "$(jq -r '.tickets[]? | select(.n == 151) | .note' "$STATE/coordinator/queue.json" 2>/dev/null)"

echo "--- a claim another run holds is busy: requeued, never parked, and left alone ---"
# #13139 and #13146 (2026-10-19) parked as "the first step left no reason on the record":
# another run on this host held the claim. That clears when the holder ends.
reset_fakes "start:29"; rm -rf "$STATE/coordinator"
CLK="$HERE/../../scripts/claim-lock.sh"
bash "$CLK" acquire 152 --branch tkt-152/theirs --worktree "$FIX/theirs-152" >/dev/null 2>&1
printf 'Resume: PR #81 is red\n' > "$FIX/brief-v.md"
out=$(bt 152 --brief "$FIX/brief-v.md"); rc=$?
want "it ends as a requeue"                    "28" "$rc"
want "without parking"                         "" "$(cat "$FIX/park.log")"
want_in "saying it is not parked"              'requeued.*not parked' "$out"
want "and its brief is back on the queue"      "Resume: PR #81 is red" "$(jq -r '.tickets[]? | select(.n == 152) | .note' "$STATE/coordinator/queue.json" 2>/dev/null)"
want "the holder's claim is not released"      "$FIX/theirs-152" "$(bash "$CLK" show 152 2>/dev/null | jq -r '.worktree // ""')"
# Two coordinators race for the same ticket and the loser lost 10 in a row: 12 tickets
# parked for the PM on 2026-11-05 while the peer was building them. A dead holder is the
# reconciler's to free, so a held claim is never counted toward a park.
DRIVER_MAX_BUSY_REQUEUES=1 bt 152 --brief "$FIX/brief-v.md" >/dev/null; rc=$?
DRIVER_MAX_BUSY_REQUEUES=1 bt 152 --brief "$FIX/brief-v.md" >/dev/null; rc=$?
want "past the busy cap it is still a requeue" "28" "$rc"
want "and still not parked"                    "" "$(cat "$FIX/park.log")"
bash "$CLK" release 152 --force >/dev/null 2>&1

echo "--- a question about a claim another run holds is a requeue, not a PM park (#319) ---"
# #13191 (2026-10-20): "a peer holds the claim on #13191. Never adopt a live claim."
# parked as status:pm-decision. Nobody can answer a claim; the holder ends or the
# reconciler frees it, so it goes back on the queue as a step's DRIVER_E_BUSY does.
claim_q_case() { # <ticket> <question> <questionFor>
  reset_fakes "plan:20"; rm -rf "$STATE/coordinator"
  mkdir -p "$STATE/driver/$1/steps"
  jq -nc --arg q "$2" --arg f "$3" '{step:"plan", status:"park", question:$q, questionFor:$f}' \
    > "$STATE/driver/$1/steps/plan.json"
}
bash "$CLK" acquire 153 --branch tkt-153/theirs --worktree "$FIX/theirs-153" --pid $$ >/dev/null 2>&1
claim_q_case 153 "a peer holds the claim on #153. Never adopt a live claim." pm
out=$(bt 153); rc=$?
want "it ends as a requeue, as a step's 29 does"   "28" "$rc"
want "nothing parks"                               "" "$(cat "$FIX/park.log")"
want_not_in "no pm-decision label goes on"         'pm-decision|status:parked' "$(cat "$GH_LOG")"
want_in "saying it is not parked"                  'requeued.*not parked' "$out"
want_in "the question is the requeue's reason"     'peer holds the claim on #153' "$(driver_state_get 153 requeued)"
want "the ticket is back on the queue"             "153" "$(jq -r '.tickets[]? | select(.n == 153) | .n' "$STATE/coordinator/queue.json" 2>/dev/null)"
want "the holder's claim is not released"          "$FIX/theirs-153" "$(bash "$CLK" show 153 2>/dev/null | jq -r '.worktree // ""')"
bash "$CLK" release 153 --force >/dev/null 2>&1

claim_q_case 154 "which repo does this belong in?" pm
bt 154 >/dev/null; rc=$?
want "a real PM question still parks"              "20" "$rc"
want_in "as the PM's"                              'asked a question rather than guessing \| which repo does this belong in\? \| cause=pm' "$(cat "$FIX/park.log")"

echo "--- a step asking whether to re-run a subagent that had not reported is the machine's park ---"
# The sibling of review's own retry: any step's "the subagent had not reported, run again?"
reset_fakes "fix:20"
mkdir -p "$STATE/driver/170/steps"
jq -nc '{step:"fix", status:"park", question:"The fix subagent had not reported when this step was told to return. Should the fix step run again?"}' \
  > "$STATE/driver/170/steps/fix.json"
: > "$GH_LOG"
out=$(bt 170); rc=$?
want "the run's exit says machine"           "33" "$rc"
want_in "the park says machine fault"        'PARK machine fault: a fix subagent had not reported' "$(cat "$FIX/park.log")"
want_in "and it is the driver's"             'cause=driver' "$(cat "$FIX/park.log")"
want_not_in "no owner or PM label goes on"   'needs:owner|pm-decision|human-approval' "$(cat "$GH_LOG")"
want_in "and the log line names the fault"   'machine fault agent-silent' "$out"

echo "--- a \"Rebuild:\" note starts fresh on any host: the local tree and state are set aside (#13048) ---"
leftover() { # <ticket> — this host's own earlier run: a worktree with an unpushed commit, and its state
  git -C "$REPO" worktree add -q "$FIX/left$1" -b "tkt-$1/old" develop
  printf 'old\n' > "$FIX/left$1/old.txt"; git -C "$FIX/left$1" add old.txt; git -C "$FIX/left$1" commit -qm "chore: an old run's commit"
  OLDSHA=$(git -C "$FIX/left$1" rev-parse HEAD)
  driver_state_init "$1" --worktree "$FIX/left$1" --branch "tkt-$1/old"; driver_state_done "$1" start
}
# start records whether it was told to start fresh, and with what record.
fresh_start() { { echo '#!/usr/bin/env bash'
  echo 'driver_step_start() { printf "start fresh=%s worktree=%s\n" "${DRIVER_FRESH:-}" "$(driver_state_get "$1" worktree)" >> "$RAN"; return 0; }'; } > "$FAKE/start.sh"; }
reset_fakes; fresh_start; printf '[]\n' > "$FIX/gh/prs.json"; leftover 440
printf 'Coordinator note (new): Rebuild: build the ticket fresh from develop; the old head is at refs/stale/440/pr-1.\n' > "$FIX/brief-rb.md"
out=$(bt 440 --brief "$FIX/brief-rb.md"); rc=$?
want "it runs"                               "0" "$rc"
want "start ran, told to start fresh, with no old worktree" "start fresh=1 worktree=" "$(grep '^start' "$RAN")"
want "the old worktree is gone"              "no" "$([ -d "$FIX/left440" ] && echo yes || echo no)"
want "its commit is kept on origin"          "$OLDSHA" "$(git -C "$REPO" ls-remote origin 'refs/stale/440/local-*' | cut -f1)"
want "the old state is set aside"            "1" "$(ls -d "$STATE/driver/440.set-aside-"* 2>/dev/null | grep -c .)"
want_in "and the run says so"                'rebuild: #440 builds fresh from develop' "$out"
reset_fakes; fresh_start; leftover 441
printf 'The owner answered q2: keep the old copy.\n' > "$FIX/brief-nr.md"
out=$(bt 441 --brief "$FIX/brief-nr.md"); rc=$?
want "without the note, the tree stays"      "yes" "$([ -d "$FIX/left441" ] && echo yes || echo no)"
want "and the record is resumed"             "$FIX/left441" "$(driver_state_get 441 worktree)"
want "nothing is set aside"                  "0" "$(ls -d "$STATE/driver/441.set-aside-"* 2>/dev/null | grep -c .)"

echo "--- the set-aside push skips the project's pre-push: a red tree is still kept on origin (#18257) ---"
# The project's pre-push ran its whole push suite on the tree being rebuilt, red by definition,
# so the push was refused and every set-aside fell to a bundle: 149 on one Mac.
PREPUSH="$(git -C "$REPO" rev-parse --path-format=absolute --git-path hooks)/pre-push"
printf '#!/bin/sh\necho "the push suite is red" >&2\nexit 1\n' > "$PREPUSH"; chmod +x "$PREPUSH"
reset_fakes; fresh_start; leftover 443
out=$(bt 443 --brief "$FIX/brief-rb.md"); rc=$?
want "it runs"                               "0" "$rc"
want "its commit is kept on origin"          "$OLDSHA" "$(git -C "$REPO" ls-remote origin 'refs/stale/443/local-*' | cut -f1)"
want "and no bundle is written"              "0" "$(ls "$STATE/driver/443".local-*.bundle 2>/dev/null | grep -c .)"
rm -f "$PREPUSH"

echo "--- with origin out of reach the bundle holds only what $INTEGRATION_BRANCH lacks, and replaces the older ones (#18257) ---"
# A trunk with weight in it: a whole-history bundle carries this blob, a range bundle does not.
git -C "$REPO" checkout -q develop
head -c 2000000 /dev/urandom > "$REPO/heavy.bin"; git -C "$REPO" add heavy.bin; git -C "$REPO" commit -qm "chore: a heavy trunk"
git -C "$REPO" push -q origin develop
reset_fakes; fresh_start; leftover 442
printf 'old\n' > "$STATE/driver/442.local-1.bundle"; printf 'old\n' > "$STATE/driver/442.local-2.bundle"
printf 'other\n' > "$STATE/driver/4420.local-1.bundle"
git -C "$REPO" remote set-url origin "$FIX/nowhere"
out=$(DRIVER_KEPT_TRIES=1 DRIVER_KEPT_RETRY_SEC=0 bt 442 --brief "$FIX/brief-rb.md"); rc=$?
git -C "$REPO" remote set-url origin "$FIX/origin"
want "it runs"                               "0" "$rc"
B=$(ls "$STATE/driver/442".local-*.bundle 2>/dev/null)
want "one bundle is left for the ticket"     "1" "$(printf '%s\n' "$B" | grep -c .)"
want_not_in "and it is the new one"          'local-[12]\.bundle' "$B"
want "another ticket's bundle is untouched"  "yes" "$([ -f "$STATE/driver/4420.local-1.bundle" ] && echo yes || echo no)"
want_in "it needs the trunk, so it is a range" 'requires' "$(git -C "$REPO" bundle verify "$B" 2>&1)"
BSIZE=$(wc -c < "$B" | tr -d ' ')
want "it is small: under 100 kB (the trunk alone is 2 MB)" "yes" "$([ "$BSIZE" -lt 100000 ] && echo yes || echo no)"
git clone -q "$FIX/origin" "$FIX/restore442"
git -C "$FIX/restore442" fetch -q "$B" "HEAD:refs/heads/restored" 2>/dev/null
want "a clone of the trunk restores the commit from it" "$OLDSHA" "$(git -C "$FIX/restore442" rev-parse -q --verify refs/heads/restored)"
want_in "and the run says where it went"     'could not go to origin' "$out"

echo "--- a tree with nothing the trunk lacks writes no bundle ---"
reset_fakes; fresh_start
git -C "$REPO" worktree add -q "$FIX/left444" -b "tkt-444/old" develop
driver_state_init 444 --worktree "$FIX/left444" --branch "tkt-444/old"; driver_state_done 444 start
git -C "$REPO" remote set-url origin "$FIX/nowhere"
out=$(DRIVER_KEPT_TRIES=1 DRIVER_KEPT_RETRY_SEC=0 bt 444 --brief "$FIX/brief-rb.md"); rc=$?
git -C "$REPO" remote set-url origin "$FIX/origin"
want "it runs"                               "0" "$rc"
want "no bundle"                             "0" "$(ls "$STATE/driver/444".local-*.bundle 2>/dev/null | grep -c .)"
want "the state is set aside"                "1" "$(ls -d "$STATE/driver/444.set-aside-"* 2>/dev/null | grep -c .)"

echo "--- a record that says it shipped, with no open PR and none merged, is a fresh build, never a success ---"
# 15735 (2026-10-31): its PR was closed to rebuild fresh, its record kept every step done,
# and each run said "nothing left to do" and exited 0 in a minute — 22 times in a day.
shipped_record() { # <ticket> — a whole order finished on this host, its worktree kept
  leftover "$1"
  for s in size plan build fix compare review self-check record ship; do driver_state_done "$1" "$s"; done
}
reset_fakes; fresh_start; printf '[]\n' > "$FIX/gh/prs.json"; printf '[]\n' > "$FIX/gh/prs-merged.json"; shipped_record 450
out=$(bt 450); rc=$?
want_not_in "it never says there is nothing left to do" 'nothing left to do' "$out"
want "the whole order runs again, from a fresh start" "start fresh=1 worktree= size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "the old record is set aside"             "1" "$(ls -d "$STATE/driver/450.set-aside-"* 2>/dev/null | grep -c .)"
want "  and the old tree's commit is kept on origin" "$OLDSHA" "$(git -C "$REPO" ls-remote origin 'refs/stale/450/local-*' | cut -f1)"
want_in "and the run says why"                 'no open pull request and none merged' "$out"

echo "--- the same record with its PR merged and the ticket closed is finished: nothing runs ---"
reset_fakes; fresh_start; printf '[]\n' > "$FIX/gh/prs.json"; shipped_record 451; fix_issue 451 CLOSED "status:done"
jq -n '[{number:91, headRefName:"tkt-451/old", body:"", mergedAt:"2026-10-31T06:00:00Z"}]' > "$FIX/gh/prs-merged.json"
out=$(bt 451); rc=$?
want "it exits 0"                              "0" "$rc"
want_in "and says there is nothing left to do" 'nothing left to do' "$out"
want "nothing is set aside"                    "0" "$(ls -d "$STATE/driver/451.set-aside-"* 2>/dev/null | grep -c .)"
printf '[]\n' > "$FIX/gh/prs-merged.json"

echo "--- and with its PR open it is in review: nothing runs ---"
reset_fakes; fresh_start; shipped_record 452
jq -n '[{number:92, headRefName:"tkt-452/old", headRefOid:"abc", isDraft:false, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 452); rc=$?
want "it exits 0"                              "0" "$rc"
want "nothing is set aside"                    "0" "$(ls -d "$STATE/driver/452.set-aside-"* 2>/dev/null | grep -c .)"
printf '[]\n' > "$FIX/gh/prs.json"

echo "--- its PR merged and the ticket open again: the merged run's record is set aside, it builds and ships as new work ---"
# A ticket reopened after a partial PR merged printed "shipped" with 6 new commits never pushed.
reset_fakes; fresh_start; printf '[]\n' > "$FIX/gh/prs.json"; shipped_record 453; fix_issue 453 OPEN "status:ready"
jq -n '[{number:93, headRefName:"tkt-453/old", body:"", mergedAt:"2026-11-07T06:00:00Z"}]' > "$FIX/gh/prs-merged.json"
out=$(bt 453); rc=$?
want_not_in "it never says there is nothing left to do" 'nothing left to do' "$out"
want "the whole order runs again, ship included" "start fresh=1 worktree= size plan build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "the merged run's record is set aside"    "1" "$(ls -d "$STATE/driver/453.set-aside-"* 2>/dev/null | grep -c .)"
want_in "and the run says why"                 'open again after #93' "$out"
rm -f "$FIX/gh/issue-453.json"; reset_fakes; fresh_start; shipped_record 453
out=$(bt 453); rc=$?
want "a ticket state GitHub cannot give: unread, nothing decided" "$DRIVER_E_UNREAD" "$rc"
printf '[]\n' > "$FIX/gh/prs-merged.json"

echo "--- ship on the record but not run here: \"shipped\" only when origin and an open PR carry this run's head ---"
reset_fakes; fresh_start; shipped_record 454; driver_state_reopen 454 build
jq -n '[{number:94, headRefName:"tkt-454/old", headRefOid:"abc", isDraft:false, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 454); rc=$?
want "the build runs, ship does not"           "build" "$(grep -vE '^start' "$RAN" | tr '\n' ' ' | sed 's/ $//')"
want_not_in "it never says shipped"            '✓ #454 shipped' "$out"
want_in "  it says why"                        'not shipped: .*not on origin' "$out"
want "it goes back on the queue"               "$DRIVER_E_REQUEUE" "$rc"
want "  with ship and record reopened"         "no no" "$(driver_state_is_done 454 ship && echo yes || echo no) $(driver_state_is_done 454 record && echo yes || echo no)"
reset_fakes; fresh_start; shipped_record 455; driver_state_reopen 455 build
git -C "$FIX/left455" push -q origin HEAD:refs/heads/tkt-455/old 2>/dev/null
jq -n --arg h "$OLDSHA" '[{number:95, headRefName:"tkt-455/old", headRefOid:$h, isDraft:false, mergeStateStatus:"CLEAN"}]' > "$FIX/gh/prs.json"
out=$(bt 455); rc=$?
want "its head on origin with an open PR: shipped" "0" "$rc"
want_in "  and says so"                        '#455 shipped:' "$out"
printf '[]\n' > "$FIX/gh/prs.json"

suite_end "$FAILED"
