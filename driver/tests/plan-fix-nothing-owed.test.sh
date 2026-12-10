#!/usr/bin/env bash
# plan-fix-nothing-owed.test.sh — a fix round of an open pull request whose plan finds the
# red is not the branch's answers `tasks: []` with why in `outside`. That answer used to be
# refused by the contract (tasks minItems 1) and parked "(driver)" with the ticket left
# ready, so the next tick paid for the same plan and parked again. Now the PR head's failed
# runs are re-run once and the round ends clean (DRIVER_E_NOOP); the same head owing
# nothing a second time asks the PM. Outside a fix round an empty plan is still refused.
# The briefs, the contract and the validator are the ones that ship; only the model is stubbed.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fix_real_briefs
. "$HERE/../state.sh" || exit 1
KIT="$FIX/kit"
SHA=abc1234def5678

ticket() { # <n>
  fix_issue "$1" OPEN "status:claimed"
  jq '.body = "Fix the red on the pull request."' "$FIX/gh/issue-$1.json" > "$FIX/i.json" && mv "$FIX/i.json" "$FIX/gh/issue-$1.json"
  driver_state_init "$1" --worktree "$REPO"
}
# The open pull request #77, its head, and one failed run on that head.
: > "$FIX/pr-created-77"
jq -nc --arg s "$SHA" '{number:77,isDraft:false,headRefOid:$s}' > "$FIX/gh/pr-view.json"
jq -nc '{workflow_runs:[{id:555}]}' > "$FIX/gh/api-repos_acme_widgets_actions_runs_head_sha_${SHA}_status_failure.json"

empty_plan() {
  jq -nc '{step:"plan",skills:["superpowers:writing-plans"],status:"planned",designSource:"ticket-body",
    premise:{verdict:"still-true",evidence:"the failed job has no failing test; Node crashed in V8"},
    screenChange:"none",tasks:[],
    outside:[{note:"the Tooling tests red: a V8 crash on the CI machine",why:"the base owns it, not this branch"}]}'
}
step() { # <ticket> <fix PR or ""> — the plan step from ${SUT_KIT:-the kit}
  local kit="${SUT_KIT:-$ROOT}"
  fix_ai plan "$(empty_plan)" superpowers:writing-plans
  : > "$CLAUDE_LOG"; : > "$GH_LOG"; R_RC=0
  R_OUT=$(DRIVER_FIX_PR="$2" DRIVER_BRIEFS="$kit/briefs" DRIVER_SCHEMAS="$kit/briefs/schemas" DRIVER_VALIDATE="$kit/briefs/validate.sh" \
    bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT
      . "$1/driver/driver-env.sh" && . "$1/driver/steps/plan.sh" && driver_step_plan "$2"' _ "$kit" "$1" 2>&1) || R_RC=$?
  R_CALLS=$(grep -c '^plan$' "$CLAUDE_LOG")
  R="rc=$R_RC calls=$R_CALLS"
}

echo "--- a fix round that owes nothing: failed runs re-run once, the round ends clean ---"
ticket 701; step 701 77
want "the round ends as nothing owed, one plan call"   "rc=$DRIVER_E_NOOP calls=1" "$R"
want_in "  the PR head's failed run is re-run"         '^run rerun 555 --failed --repo acme/widgets$' "$(cat "$GH_LOG")"
want "  the head it re-ran is kept"                    "$SHA" "$(driver_state_get 701 fix_rerun_sha)"
want "  nothing to park on"                            "" "$(driver_state_get 701 park_note)"
want_in "  the run says why it ends"                   'nothing of its branch.s to change in this fix round of PR #77' "$(driver_state_get 701 noop_note)"
want_not_in "  never a shape the driver cannot read"   'does not match briefs/schemas' "$R_OUT"

echo "--- the same head owing nothing again: the PM is asked, nothing re-run, no loop ---"
step 701 77
want "a question, not a second re-run"                 "rc=$DRIVER_E_QUESTION calls=1" "$R"
want_not_in "  no second re-run"                       '^run rerun' "$(cat "$GH_LOG")"
want "  for the PM"                                    "pm" "$(driver_state_get 701 park_cause)"
want_in "  naming the head"                            'twice on head abc1234' "$(driver_state_get 701 park_note)"

echo "--- outside a fix round an empty plan is still refused ---"
ticket 702; step 702 ""
want "no fix PR: the contract refuses it, asked once more" "rc=$DRIVER_E_SCHEMA calls=2" "$R"
want_not_in "  nothing re-run"                         '^run rerun' "$(cat "$GH_LOG")"

echo "--- planted: the driver's fix-round check is what holds it ---"
rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"
python3 - "$KIT/driver/ai-step.sh" <<'PY' || bad "plant did not land"
import sys
p = sys.argv[1]; s = open(p).read()
old = '      _driver_fix_nothing_owed "$t" "$DRIVER_FIX_PR" "$ans"\n      return $?\n'
if s.count(old) != 1: sys.exit(1)
open(p, "w").write(s.replace(old, '      :\n'))
PY
ticket 703; SUT_KIT="$KIT" step 703 77
want "planted (check removed): the empty plan parks as a shape fault again" "rc=$DRIVER_E_SCHEMA calls=2" "$R"

suite_end "$FAILED"
