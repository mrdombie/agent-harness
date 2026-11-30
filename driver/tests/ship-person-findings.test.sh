#!/usr/bin/env bash
# ship-person-findings.test.sh — a blocking finding a person named, with no fix yet, goes
# back to the fix step with the whole comment; it does not park. Once this run has fixed
# it ship still readies and arms nothing: a person clears it ("Cleared:"), and only then
# does it land. A "## PM answer" that lists findings is a brief for the fix step, never
# a clearance.
#
# 2026-11-29: a second review named a Critical and four Majors on a PR. Ship parked
# ("Needs the person who stopped it") with nothing fixed. The PM answered with the
# findings and set the ticket ready; the run resumed with every step done, went straight
# to ship, read the answer and a merge of the trunk as the clearing, and landed all five.
#
# The read of a person's stop is the real scripts/person-stop.sh here, against a stand-in
# GitHub: what ship does with its answer is the thing under test.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
unset DRIVER_PERSON_STOP
. "$HERE/../steps/ship.sh" || exit 1
. "$HERE/../steps/fix.sh" || exit 1

git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop

R=acme/widgets
PERSON='{"login":"pm","type":"User"}'
api() { printf '%s\n' "$2" > "$FIX/gh/api-$(printf '%s' "$1" | tr '/?&=' '____').json"; }
c() { jq -nc --arg at "$1" --arg b "$2" --argjson u "$PERSON" '{created_at: $at, user: $u, body: $b}'; }
# world <ticket> <pr> <ticket comments> <pr comments> <timeline> [<pr json>]
world() {
  api "repos/$R/issues/$1/comments?per_page=100" "$3"
  api "repos/$R/issues/$2/comments?per_page=100" "$4"
  api "repos/$R/pulls/$2/reviews?per_page=100" "[]"
  api "repos/$R/issues/$2/timeline?per_page=100" "$5"
  local pj="${6:-}"; [ -n "$pj" ] || pj=$(printf '{"number":%s,"draft":true,"labels":[]}' "$2")
  api "repos/$R/pulls/$2" "$pj"
}
# setup <ticket> <pr> — a built, reviewed ticket with its draft pull request open: the
# state a resumed run reaches ship in.
setup() {
  local t=$1 wt="$FIX/wt$1" st
  git -C "$REPO" worktree add -q "$wt" -b "tkt-$t/work" develop
  printf 'change for %s\n' "$t" > "$wt/f$t.txt"
  git -C "$wt" add "f$t.txt"; git -C "$wt" commit -qm "feat: thing $t"
  driver_state_init "$t" --worktree "$wt" --branch "tkt-$t/work"; fix_gates_kept "$t"
  driver_state_set "$t" claimed_at_sha "$(git -C "$REPO" rev-parse develop)"
  fix_issue "$t" OPEN "status:claimed"
  driver_state_put "$t" review '{"verdict":"SHIP","findings":[]}'; driver_state_bump "$t" review
  for st in start plan build fix compare self-check review record; do driver_state_done "$t" "$st"; done
  : > "$FIX/pr-created-tkt-${t}_work"
  printf '[{"number":%s,"headRefName":"tkt-%s/work","headRefOid":"abc","isDraft":true}]\n' "$2" "$t" > "$FIX/gh/prs.json"
}
review_json() { cat "$(driver_state_dir "$1")/steps/review.json"; }
# fix_brief <ticket> — what the fix step hands its model as the findings to clear. The
# model itself is stood in for by a question, so the step stops once the brief is written.
fix_brief() {
  ( driver_ai_step() { return "$DRIVER_E_QUESTION"; }; driver_step_fix "$1" ) >/dev/null 2>&1
  cat "$(driver_fact_dir "$1" fix)/BLOCKERS" 2>/dev/null
}

# The second review as the PM posted it: the Critical is the second of five, and the
# fifth is far past the 240 characters check's one sentence keeps.
SECOND='**From the PM: a second review of this change.** Read-only, not run.

1. **Major — `act.ts:100` answers ok whatever the inner action returned.** When the press gate holds a schedule, the chat says "Done." with nothing scheduled and no button.
2. **Critical — `crop-picture.ts:51` finds the picture by id, workspace and post only.** The sibling verb goes through `editablePostRefusal`. As written, a scheduled post can be re-cropped by anyone in the workspace.
3. **Major — `crop-picture.ts:64` writes outside the action transaction.** The crop and its history row can land apart.
4. **Major — `act.ts:91` holds an interactive transaction around a slow inner action.** A slow picture is written and then reported as failed.
5. **Major — `act.ts:53` types args as a bare record.** A wrong guess returns a generic message, not the verb own one: THE-FIFTH-FINDING-MARKER.'

echo "--- a person's blocking finding with no fix yet: ship goes back to fix, it does not park ---"
setup 840 84
world 840 84 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" '[]'
: > "$GH_LOG"
out=$(driver_step_ship 840 2>&1); rc=$?
want "ship sends it back, not a refusal"          "$DRIVER_E_REWORK" "$rc"
want_in "saying where it goes"                    'back to fix with each comment whole' "$out"
want_not_in "the PR is never readied or armed"    '^pr (ready|merge)' "$(cat "$GH_LOG")"
want_not_in "no hand-off is announced"            'Handed off at' "$(cat "$GH_LOG")"
want "the park cause is not set: this is no park" "" "$(driver_state_get 840 park_cause)"
want "one of ship's own rounds is counted"        "1" "$(driver_state_count 840 ship_rework)"
want "the review record blocks, with the person's finding as a Critical" "BLOCKED critical 1" \
  "$(review_json 840 | jq -r '"\(.verdict) \(.findings[0].grade) \(.findings | length)"')"
want_in "the record holds the whole comment, past check's 240 characters" 'THE-FIFTH-FINDING-MARKER' \
  "$(review_json 840 | jq -r '.findings[0].summary')"
brief=$(fix_brief 840)
want_in "the fix step is handed the finding as what blocks" 'id person-1 · critical' "$brief"
want_in "with the line that grades the Critical"   'Critical — `crop-picture.ts:51`' "$brief"
want_in "and the fifth finding, whole"             'act.ts:53.*THE-FIFTH-FINDING-MARKER' "$brief"
want_in "and who named it, and where"              'pm named this on PR #84' "$brief"

echo "--- after the fix commit with no 'Cleared:': ship parks for the PM, fixed and needing clearing ---"
# What the fix round and the review's pass after it leave: a commit on the branch, the fix
# counted, the findings answered and off the record.
printf 'the guard\n' > "$FIX/wt840/guard.txt"
git -C "$FIX/wt840" add guard.txt; git -C "$FIX/wt840" commit -qm "fix: crop goes through the edit guard"
driver_state_bump 840 fix
driver_state_put 840 review '{"verdict":"SHIP","findings":[]}'
for st in fix compare self-check review record; do driver_state_done 840 "$st"; done
world 840 84 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" \
  '[{"event":"committed","message":"fix: crop goes through the edit guard","parents":[{"sha":"a"}],"committer":{"date":"2026-11-29T06:40:00Z"}}]'
: > "$GH_LOG"
out=$(driver_step_ship 840 2>&1); rc=$?
want "the fix does not clear a person's stop: ship refuses" "$DRIVER_E_REFUSED" "$rc"
want_not_in "never readied, never armed"          '^pr (ready|merge)' "$(cat "$GH_LOG")"
want_not_in "no hand-off is announced"            'Handed off at' "$(cat "$GH_LOG")"
want "it parks for the PM"                        "pm" "$(driver_state_get 840 park_cause)"
want_in "the note says the findings were fixed in this run" '^Fixed in this run' "$(driver_state_get 840 park_note)"
want_in "and names what the person does to clear it" "a comment starting 'Cleared:'" "$(driver_state_get 840 park_note)"
want "and it is not another fix round"            "1" "$(driver_state_count 840 ship_rework)"

echo "--- 'Cleared:' after the fix commit: it ships ---"
world 840 84 "[$(c 2026-11-29T07:00:00Z "Cleared: read the fix at the new head, all five are in. Ship.")]" \
  "[$(c 2026-11-29T05:16:43Z "$SECOND")]" \
  '[{"event":"committed","message":"fix: crop goes through the edit guard","parents":[{"sha":"a"}],"committer":{"date":"2026-11-29T06:40:00Z"}}]'
driver_state_set 840 park_note ""; driver_state_set 840 park_cause ""
: > "$GH_LOG"
out=$(driver_step_ship 840 2>&1); rc=$?
want "a person cleared it: ship finishes"         "0" "$rc"
want_in "the PR is marked ready"                  '^pr ready' "$(cat "$GH_LOG")"
want_in "and auto-merge is armed"                 '^pr merge.*--auto' "$(cat "$GH_LOG")"

echo "--- a '## PM answer' that lists findings is a brief: the run goes to fix, not straight to ship ---"
# The answer as the PM posted it, and after it the only commit on the PR is a merge of
# the trunk: the two things the resumed run read as the clearing.
ANSWER='## PM answer
**Fix these in #85, then ship.** They are from the second review on the PR.

1. **Critical:** `crop-picture.ts:51` goes through `editablePostRefusal`, so a scheduled post cannot be re-cropped.
2. `act.ts:100` returns the inner action real outcome.
3. `crop-picture.ts:64` writes inside the action transaction.
4. `act.ts:91`: no interactive transaction held around a slow inner action.
5. `act.ts:53`: args is typed per verb: THE-ANSWER-FIFTH-MARKER.

Each one gets a test that fails without its fix.'
setup 841 85
MERGE='{"event":"committed","message":"Merge remote-tracking branch '"'"'origin/develop'"'"' into tkt-841/work","parents":[{"sha":"a"},{"sha":"b"}],"committer":{"date":"2026-11-29T05:58:00Z"}}'
world 841 85 "[$(c 2026-11-29T05:51:47Z "$ANSWER")]" "[$(c 2026-11-29T05:16:43Z "$SECOND")]" "[$MERGE]"
: > "$GH_LOG"
out=$(driver_step_ship 841 2>&1); rc=$?
want "the answer does not clear it: back to fix"  "$DRIVER_E_REWORK" "$rc"
want_not_in "the PR is never readied or armed"    '^pr (ready|merge)' "$(cat "$GH_LOG")"
want "both the review's finding and the answer's go to fix" "2" "$(review_json 841 | jq -r '[.findings[] | select(.person == true)] | length')"
brief=$(fix_brief 841)
want_in "the fix step is handed the PM answer whole" 'pm named this on #841.*' "$brief"
want_in "down to its fifth finding"               'THE-ANSWER-FIFTH-MARKER' "$brief"
want_in "and the review it answers"               'THE-FIFTH-FINDING-MARKER' "$brief"
# The same answer over a real commit pushed after the finding: still a brief.
world 841 85 "[$(c 2026-11-29T05:51:47Z "$ANSWER")]" "[$(c 2026-11-29T05:16:43Z "$SECOND")]" \
  '[{"event":"committed","message":"fix: one red test","parents":[{"sha":"a"}],"committer":{"date":"2026-11-29T06:05:00Z"}}]'
: > "$GH_LOG"
out=$(driver_step_ship 841 2>&1); rc=$?
want "nor does a commit pushed after it make the answer a clearing" "$DRIVER_E_REWORK" "$rc"
want_not_in "still never readied or armed"        '^pr (ready|merge)' "$(cat "$GH_LOG")"

echo "--- ship's own rounds are bounded: past them it parks for the PM, as before ---"
want "the two rounds above were counted"          "$DRIVER_MAX_REVIEW_ROUNDS" "$(driver_state_count 841 ship_rework)"
# The review's pass after a round leaves a SHIP; the person's finding still has no fix.
driver_state_put 841 review '{"verdict":"SHIP","findings":[]}'
: > "$GH_LOG"
out=$(driver_step_ship 841 2>&1); rc=$?
want "past its rounds it refuses"                 "$DRIVER_E_REFUSED" "$rc"
want "the park is the PM's"                       "pm" "$(driver_state_get 841 park_cause)"
want_in "naming the person and their finding"     'Needs the person who stopped it: pm named a blocking finding on' "$(driver_state_get 841 park_note)"
want_not_in "never readied or armed"              '^pr (ready|merge)' "$(cat "$GH_LOG")"

echo "--- a label beside the finding is a person saying not yet: it parks, and no fix round answers that ---"
setup 842 86
world 842 86 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" '[]' '{"number":86,"draft":true,"labels":[{"name":"do-not-merge"}]}'
: > "$GH_LOG"
out=$(driver_step_ship 842 2>&1); rc=$?
want "it refuses"                                 "$DRIVER_E_REFUSED" "$rc"
want "no fix round is spent on it"                "0" "$(driver_state_count 842 ship_rework)"
want "and the review record is left as it was"    "SHIP" "$(review_json 842 | jq -r .verdict)"
want_in "the park names both stops"               'do-not-merge.*named a blocking finding' "$(driver_state_get 842 park_note)"

echo "--- findings that cannot be read in full hold, as an unread stop does ---"
setup 843 87
world 843 87 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" '[]'
printf '#!/usr/bin/env bash\nif [ "$1" = findings ]; then echo "could not read the comments on #843"; exit 2; fi\nexec bash "%s" "$@"\n' \
  "$HERE/../../scripts/person-stop.sh" > "$BIN/person-stop-half"; chmod +x "$BIN/person-stop-half"
: > "$GH_LOG"
out=$(DRIVER_PERSON_STOP="$BIN/person-stop-half" driver_step_ship 843 2>&1); rc=$?
want "unreadable is not clear, and not a fix round" "$DRIVER_E_UNREAD" "$rc"
want "no round is counted"                        "0" "$(driver_state_count 843 ship_rework)"
want_not_in "never readied or armed"              '^pr (ready|merge)' "$(cat "$GH_LOG")"

echo "--- the findings were this run's brief (the coordinator's fix round for them): fixed in this run, no second fix round ---"
# What the coordinator's finding round leaves at ship: the brief on the record, the fix pushed.
BRIEF_FINDING='Coordinator note (new): Fix: PR #88 — pm named a blocking finding

Fix round 1 of 2. The pull request is open on tkt-844/work and this run continues on that branch.'
FIXED='[{"event":"committed","message":"fix: crop goes through the edit guard","parents":[{"sha":"a"}],"committer":{"date":"2026-11-29T06:40:00Z"}}]'
brief_on_record() { printf '%s\n' "$2" > "$FIX/run-brief-$1.md"; driver_state_set "$1" run_brief "$FIX/run-brief-$1.md"; }
setup 844 88; brief_on_record 844 "$BRIEF_FINDING"
world 844 88 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" "$FIXED"
: > "$GH_LOG"
out=$(driver_step_ship 844 2>&1); rc=$?
want "the fix does not clear a person's stop: ship refuses" "$DRIVER_E_REFUSED" "$rc"
want "no fix round of ship's is spent on what the run already fixed" "0" "$(driver_state_count 844 ship_rework)"
want "the review record is left as it was"        "SHIP" "$(review_json 844 | jq -r .verdict)"
want "it parks for the PM"                        "pm" "$(driver_state_get 844 park_cause)"
want_in "the note says the findings were fixed in this run" '^Fixed in this run' "$(driver_state_get 844 park_note)"
want_in "and names what the person does to clear it" "a comment starting 'Cleared:'" "$(driver_state_get 844 park_note)"
want_not_in "never readied, never armed"          '^pr (ready|merge)' "$(cat "$GH_LOG")"
echo "  the same brief, and no commit after the finding: nothing fixed it, so it goes to fix"
setup 845 89; brief_on_record 845 "${BRIEF_FINDING//#88/#89}"
world 845 89 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" '[]'
out=$(driver_step_ship 845 2>&1); rc=$?
want "  back to fix"                              "$DRIVER_E_REWORK" "$rc"
echo "  a brief for red checks, a commit after the finding: that commit fixed the checks, so it goes to fix"
setup 846 90; brief_on_record 846 'Coordinator note (new): Fix: PR #90 — required check(s) failed: unit

Fix round 1 of 2.'
world 846 90 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" "$FIXED"
out=$(driver_step_ship 846 2>&1); rc=$?
want "  back to fix"                              "$DRIVER_E_REWORK" "$rc"
echo "  a finding brief naming another pull request: not this one's"
setup 847 91; brief_on_record 847 "$BRIEF_FINDING"
world 847 91 '[]' "[$(c 2026-11-29T05:16:43Z "$SECOND")]" "$FIXED"
out=$(driver_step_ship 847 2>&1); rc=$?
want "  back to fix"                              "$DRIVER_E_REWORK" "$rc"

suite_end "$FAILED"
