#!/usr/bin/env bash
# architecture-fact.test.sh — a project that keeps its structure in a skill has every plan
# answer for where the change belongs, and every review grade a structural fault as a defect.
#
# A 20-area review of the origin project found one entity's table written from 73 files in
# 20 areas: each builder saw one ticket and copied the nearest pattern, the plan was never
# asked where the change belonged, and the review dropped "this is a second way" as taste.
#   - a project that names no architecture skill owes no structural answer, and the step is told so
#   - a project that names one: the plan is told to invoke it and to fill `structure`
#     (existing, owner, layer, removes); the review is told its findings are defects, never nits
#   - the words reach the plan and the review only: a build step is not asked to design
#   - with the plan's words deleted from the kit, the plan is no longer told to fill `structure`
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'

# k <fn> <args…> — a kit function run from ${SUT_KIT:-the kit}.
k() { bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; k="$1"; shift
  . "$k/driver/driver-env.sh" && . "$k/driver/state.sh" && . "$k/driver/facts.sh" && "$@"' _ "${SUT_KIT:-$ROOT}" "$@"; }

if suite_case "a project with no architecture skill owes no structural answer"; then
  want_in "the plan is told none is owed" '^\(none — .*no architecture skill' "$(k driver_fact_architecture plan)"
  want_in "the review is told none is owed" '^\(none — .*no architecture skill' "$(k driver_fact_architecture review)"
fi

jq '.architecture = {skill: "structure-rules"}' "$HARNESS_CFG_PATH" > "$FIX/arch.json" && mv "$FIX/arch.json" "$HARNESS_CFG_PATH"
git -C "$REPO" commit -qam "config: an architecture skill"

if suite_case "the plan invokes the skill and answers for where the change belongs"; then
  P=$(k driver_fact_architecture plan)
  want_in "it names the project's skill" '`structure-rules`' "$P"
  want_in "it is told to invoke it before naming a file" 'Invoke it with the Skill tool before you name a file' "$P"
  want_in "it is told to list it in skills" 'list it in `skills`' "$P"
  for f in existing owner layer removes; do want_in "it fills structure.$f" "\`$f\`" "$P"; done
  want_in "a gap in the design is said, not filled from nearby code" 'do not fill the gap from the nearest code' "$P"
fi

if suite_case "the review grades a structural fault as a defect"; then
  R=$(k driver_fact_architecture review)
  want_in "it names the project's skill" '`structure-rules`' "$R"
  want_in "a structural finding is important" 'tagged `important`' "$R"
  want_in "and major or above, never a nit" 'graded `major` or above, never `nit`' "$R"
  want_in "a write outside the owner is one of them" 'from outside the module that owns it' "$R"
  want_in "its reason must name the existing home" 'names the existing home or the design section by `file:line`' "$R"
fi

# The slot each step really runs in, read off the step files: a name assumed here is how the
# review went untold on the origin project (the hunter's slot is not `review`).
REVIEW_SLOT=$(grep -oE -- 'driver_ai_step "\$t" review --as [a-z-]+' "$ROOT/driver/steps/review.sh" | awk '{print $NF}' | head -1)
PLAN_SLOTS=$(grep -cE -- 'driver_ai_step "\$[t1]" plan( |$)' "$ROOT/driver/steps/plan.sh")

if suite_case "the review is told in the slot it really runs in"; then
  want_in "steps/review.sh names the review's slot" '^[a-z-]+$' "$REVIEW_SLOT"
  want_in "that slot gets the review's words" 'graded `major` or above, never `nit`' "$(k driver_fact_architecture "$REVIEW_SLOT")"
  want_not_in "and not the nothing-owed marker" '^\(none' "$(k driver_fact_architecture "$REVIEW_SLOT")"
  want_in "steps/plan.sh runs the plan in the plan slot" '^[1-9]' "$PLAN_SLOTS"
fi

if suite_case "planted: with the hunter's slot dropped, the review is told nothing"; then
  KIT2="$FIX/kit2"; rm -rf "$KIT2"; mkdir -p "$KIT2"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT2/"
  python3 -I -c 'import sys; p=sys.argv[1]; s=open(p).read(); a="review|review-hunter) printf"; assert s.count(a)==1; open(p,"w").write(s.replace(a,"review) printf"))' "$KIT2/driver/facts.sh" \
    && ok "plant landed" || bad "plant missed"
  want_in "the planted kit tells the hunter nothing is owed" '^\(none' "$(SUT_KIT="$KIT2" k driver_fact_architecture "$REVIEW_SLOT")"
fi

if suite_case "the quick route, which has no plan step, is asked in its one session"; then
  Q=$(k driver_fact_architecture quick)
  want_in "it names the project's skill" '`structure-rules`' "$Q"
  want_in "it is told to invoke it before editing" 'Invoke it with the Skill tool before you edit' "$Q"
  want_in "a second way or a write outside the owner is bigger than its size" 'is bigger than its size' "$Q"
  want_in "and goes to the full route" 'moves it to the full route' "$Q"
  want "quick.md has the placeholder" "1" "$(grep -c '{{ARCHITECTURE}}' "$ROOT/briefs/quick.md")"
  want "facts.json declares it for quick" "true" "$(jq -r '.steps.quick.facts | has("ARCHITECTURE")' "$ROOT/briefs/facts.json")"
  want_in "steps/quick.sh runs it in the quick slot" '^[1-9]' "$(grep -cE -- 'driver_ai_step "\$t" quick( |$)' "$ROOT/driver/steps/quick.sh")"
fi

if suite_case "the build, the fix and the findings check are not asked"; then
  want_in "a build step is not" '^\(none — ' "$(k driver_fact_architecture build)"
  want_in "nor a fix" '^\(none — ' "$(k driver_fact_architecture fix)"
  want_in "nor the check that judges the review's findings" '^\(none — ' "$(k driver_fact_architecture review-check)"
fi

if suite_case "the briefs ask the driver for it"; then
  for s in plan review; do
    want "$s.md has the placeholder" "1" "$(grep -c '{{ARCHITECTURE}}' "$ROOT/briefs/$s.md")"
    want "facts.json declares it for $s" "true" "$(jq -r --arg s "$s" '.steps[$s].facts | has("ARCHITECTURE")' "$ROOT/briefs/facts.json")"
  done
  want "the driver writes it with the common facts" "1" "$(grep -c 'driver_fact_put "\$t" "\$s" ARCHITECTURE' "$ROOT/driver/facts.sh")"
fi

if suite_case "planted: with the plan's words deleted, the plan is not told to fill structure"; then
  KIT="$FIX/kit"; rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"
  python3 -I -c 'import sys,re; p=sys.argv[1]; s=open(p).read(); t=re.sub(r"\n    plan\) printf [^\n]*\n", "\n", s, count=1); assert t!=s; open(p,"w").write(t)' "$KIT/driver/facts.sh" \
    && ok "plant landed" || bad "plant missed"
  want "the plan's fact no longer names structure" "0" "$(SUT_KIT="$KIT" k driver_fact_architecture plan | grep -c 'fill `structure`')"
fi

suite_end "$FAILED"
