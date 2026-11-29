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

if suite_case "only the plan and the review are asked"; then
  want_in "a build step is not" '^\(none — ' "$(k driver_fact_architecture build)"
  want_in "nor a fix" '^\(none — ' "$(k driver_fact_architecture fix)"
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
