#!/usr/bin/env bash
# architecture-check.test.sh — a project with an architecture skill is owed a structural
# answer on every plan, read off the plan's own fields and never by the model's say-so:
# with no skill named nothing is owed; a plan that lists the skill and fills all four
# answers passes; report mode names the gap and goes on; block mode refuses and parks.
# Real git; run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fixture_path REPO "$FIX"
. "$HERE/../architecture.sh" || exit 1
FAILED=0
want() { if [ "$2" = "$3" ]; then echo "OK       $1"; else echo "MISMATCH $1 — wanted '$2', got '$3'"; FAILED=$((FAILED+1)); fi; }

T=7200
mkdir -p "$(driver_state_dir "$T")/steps"
CFG="$FIX/cfg.json"   # outside the repo: the fixture tracks its own config
cfg() { jq -n --arg m "$1" '{architecture: ({skill:"structure-rules"} + (if $m == "" then {} else {mode:$m} end))}' > "$CFG"; export HARNESS_CFG="$CFG"; }
FULL='{"existing":"lib/posts/schedule.ts","owner":"lib/posts/","layer":"the rule goes in the action","guarantee":"none: no guarded write","removes":"the route copy"}'
# plan <status> <skills json> [structure json]
plan() { jq -n --arg s "$1" --argjson k "$2" --argjson st "${3:-null}" '{status:$s, skills:$k} + (if $st == null then {} else {structure:$st} end)' > "$FIX/plan.json"; }
check() { driver_architecture_check "$T" "$FIX/plan.json"; }
note() { driver_state_get "$T" architecture_note; }

if suite_case "with no architecture skill in the config, nothing is ever owed"; then
  printf '{}\n' > "$CFG"; export HARNESS_CFG="$CFG"
  plan planned '["superpowers:writing-plans"]'
  check; want "passes" 0 "$?"
  want "leaves no note" "" "$(note)"
fi

cfg block

if suite_case "a plan that lists the skill and gives all four answers passes"; then
  plan planned '["superpowers:writing-plans","structure-rules"]' "$FULL"
  check; want "passes" 0 "$?"
  want "leaves no note" "" "$(note)"
fi

if suite_case "a parked plan owes nothing: it named no file"; then
  plan park '["superpowers:writing-plans"]'
  check; want "passes" 0 "$?"
fi

if suite_case "block: a plan with no structure is refused, and the note says what is missing"; then
  plan planned '["superpowers:writing-plans","structure-rules"]'
  check; want "refused" "$DRIVER_E_REFUSED" "$?"
  n=$(driver_state_get "$T" park_note); got=no
  case "$n" in *"structure has no existing, owner, layer, removes, guarantee"*) got=named ;; esac
  want "the park note names all four" named "$got"
fi

if suite_case "block: one empty answer is a missing answer"; then
  plan planned '["superpowers:writing-plans","structure-rules"]' '{"existing":"a","owner":"","layer":"c","removes":"d","guarantee":"e"}'
  check; want "refused" "$DRIVER_E_REFUSED" "$?"
  n=$(driver_state_get "$T" park_note); got=no
  case "$n" in *"structure has no owner."*) got=owner ;; esac
  want "the note names the one that is empty" owner "$got"
fi

if suite_case "block: answers without the skill listed are refused, since the driver could not check it ran"; then
  plan planned '["superpowers:writing-plans"]' "$FULL"
  check; want "refused" "$DRIVER_E_REFUSED" "$?"
  n=$(driver_state_get "$T" park_note); got=no
  case "$n" in *'does not list the skill `structure-rules` in skills'*) got=skill ;; esac
  want "the note names the skill" skill "$got"
fi

if suite_case "report is the default: the gap is named and the plan goes on"; then
  cfg ""
  plan planned '["superpowers:writing-plans"]'
  check; want "passes" 0 "$?"
  n=$(note); got=no
  case "$n" in *"does not answer for where the change belongs"*) got=noted ;; esac
  want "the note is kept for the pull request" noted "$got"
  plan planned '["superpowers:writing-plans","structure-rules"]' "$FULL"
  check; want "an answered plan passes" 0 "$?"
  want "and clears the note" "" "$(note)"
fi

if suite_case "the plan step calls it, and the pull request carries the note"; then
  want "steps/plan.sh calls the check" 1 "$(grep -c 'driver_architecture_check "\$t" "\$ans"' "$ROOT/driver/steps/plan.sh")"
  want "steps/ship.sh writes the note" 1 "$(grep -c 'architecture_note' "$ROOT/driver/steps/ship.sh")"
fi

if suite_case "planted: with the missing-answer test deleted, an unanswered plan passes in block mode"; then
  KIT="$FIX/kit"; rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"
  python3 -I -c 'import sys; p=sys.argv[1]; s=open(p).read(); a="  [ -z \"$missing\" ] || gaps=\"${gaps:+$gaps, and }structure has no $missing\"\n"; assert s.count(a)==1; open(p,"w").write(s.replace(a,""))' "$KIT/driver/architecture.sh" \
    && echo "OK       plant landed" || { echo "MISMATCH plant missed"; FAILED=$((FAILED+1)); }
  cfg block
  plan planned '["superpowers:writing-plans","structure-rules"]'
  rc=$(bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; . "$1/driver/driver-env.sh" && . "$1/driver/state.sh" && . "$1/driver/architecture.sh" && driver_architecture_check "$2" "$3" >/dev/null 2>&1; echo $?' _ "$KIT" "$T" "$FIX/plan.json")
  want "the planted kit lets it through" 0 "$rc"
fi

suite_end "$FAILED"
