#!/usr/bin/env bash
# fix-proof.test.sh — a cleared finding is taken on the fix session's own report of its
# test (red before the fix, green after), which the driver holds against the branch by
# git and never runs again; a report the branch does not bear out is asked for once
# more, told why, and still refused when the retry does not hold either.
#
# The driver used to run each cleared finding's test again in two more checkouts. The
# owner retired that on 2026-12-07: every re-run agreed with the session's report.
#
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fix_real_briefs
. "$HERE/../ai-step.sh" || exit 1
. "$HERE/../steps/fix.sh" || exit 1

c() { git -C "$1" -c user.email=t@e.invalid -c user.name=T commit -qm "$2"; git -C "$1" rev-parse HEAD; }

# ---- the fix round: one bounded retry, told which finding and why ------------
WT="$FIX/wt501"
git -C "$REPO" worktree add -q "$WT" -b "tkt-501/work" develop
driver_state_init 501 --worktree "$WT" --branch "tkt-501/work"
fix_issue 501 OPEN "status:claimed"
printf '%s\n' '{"step":"review","skills":[],"status":"reviewed","round":1,"verdict":"BLOCKED","findings":[{"id":"F7","file":"mode.txt","line":1,"grade":"major","summary":"the mode is still old","reason":"a person sees the old mode","fix":"make it new"}]}' \
  > "$(driver_state_dir 501)/steps/review.json"

# Round 1 names one commit as both the test and the fix; the retry names the two.
# The test leaves a mark whenever it is run: the driver must never run it.
printf 'mode=old\n' > "$WT/mode.txt"; git -C "$WT" add mode.txt; c "$WT" "chore: mode starts old" >/dev/null
{ echo '#!/usr/bin/env bash'; echo "echo ran >> '$FIX/ran.log'"
  echo "grep -q 'mode=new' mode.txt || { echo ' FAIL  mode.test > new'; exit 1; }"; } > "$WT/mode.test.sh"
git -C "$WT" add mode.test.sh; TS=$(c "$WT" "test: mode is new")
printf 'mode=new\n' > "$WT/mode.txt"; git -C "$WT" add mode.txt; GOOD_IS=$(c "$WT" "fix: mode is new")
trees_before=$(git -C "$REPO" worktree list | grep -c .)

answer() { # <testCommit> <implCommit>
  jq -nc --arg ts "$1" --arg is "$2" \
    '{step:"fix", skills:["superpowers:receiving-code-review"], status:"fixed", round:1,
      cleared:[{blockerId:"F7", change:[{path:"mode.txt", action:"modify"}],
                test:{file:"mode.test.sh", behaviour:"the mode is new", redWhen:"the mode goes back to old"},
                command:"bash mode.test.sh", testCommit:$ts, implCommit:$is,
                failedBefore:true, passedAfter:true}]}'
}
queue_then() { # <json> — what the NEXT fix call answers
  jq -nc '{type:"assistant", message:{content:[{type:"tool_use", name:"Skill", input:{skill:"superpowers:receiving-code-review"}}]}}' > "$FIX/ai/fix.then.jsonl"
  jq -nc --arg r "$1" '{type:"result", subtype:"success", is_error:false, result:$r, structured_output:($r|fromjson)}' >> "$FIX/ai/fix.then.jsonl"
}

echo "--- a report the branch does not bear out is asked for once more, named, and taken when the retry holds ---"
: > "$CLAUDE_LOG"
fix_ai fix "$(answer "$TS" "$TS")" superpowers:receiving-code-review
queue_then "$(answer "$TS" "$GOOD_IS")"
rc=0; out=$(driver_step_fix 501 2>&1) || rc=$?
want "the round finishes once the retry holds" "0" "$rc"
want "the fix step ran exactly twice" "2" "$(grep -cx fix "$CLAUDE_LOG")"
want_in "it said it was asking again" 'asking the fix step once more' "$out"
RETRY_PROMPT=$(grep -A4 "ANSWER WAS SENT BACK" "$FIX/claude-stdin-fix.txt")
want_in "the retry is told which finding" '- F7: ' "$RETRY_PROMPT"
want_in "and what did not hold" 'the same commit' "$RETRY_PROMPT"
want_in "and it ends as the session's report" 'fix F7 — mode.test.sh: reported red at .* then green at .*the driver did not run it again' "$out"
want_in "the summary says who reported it" '1 reported red before green by the fix session' "$out"
want_not_in "and claims no proof of the driver's own" 'proved red before green|red \(exit' "$out"
want "the driver never ran the test" "no" "$([ -e "$FIX/ran.log" ] && echo yes || echo no)"
want "and checked out no other tree" "$trees_before" "$(git -C "$REPO" worktree list | grep -c .)"
want_in "the record says whose report it is" 'fix session' "$(jq -r '.[] | select(.blockerId == "F7") | .reportedBy' "$(driver_state_dir 501)/steps/fix.proofs.json")"
want "the retry note is cleared afterwards" "" "$(driver_state_get 501 fix_proof_note)"

echo "--- a retry that still does not hold is refused with the same exit ---"
: > "$CLAUDE_LOG"
driver_state_set 501 park_note ""
fix_ai fix "$(answer "$TS" "$TS")" superpowers:receiving-code-review
queue_then "$(answer "$TS" "$TS")"
rc=0; out=$(driver_step_fix 501 2>&1) || rc=$?
want "still not borne out after the retry refuses" "24" "$rc"
want "and the retry is bounded at one" "2" "$(grep -cx fix "$CLAUDE_LOG")"
want_in "the park names what did not hold" 'do not hold against the branch' "$(driver_state_get 501 park_note)"
want_in "and why, so the next run is told" 'F7: .*the same commit' "$(driver_state_get 501 park_note)"

git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1
suite_end "$FAILED"
