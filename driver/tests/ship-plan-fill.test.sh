#!/usr/bin/env bash
# ship-plan-fill.test.sh — the capture plan ship commits is the one the project's own
# filler completed. Ship's plan commits skip the commit hooks, and one project's filler
# ran only from its hook: 96 of its 112 recent plans were refused by its CI plan check as
# committed, 61 of them green had the filler been run. So `evidence.planFill` names the
# filler and ship runs it on every plan it writes, before the commit; a refusal commits
# nothing and goes to fix with what the filler said. And a plan with no shot in it
# ({"shots": []}, which that check refuses by name) is never written at all.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
# The gate cap at 1, so a second refusal here is past it.
export DRIVER_MAX_GATE_FIXES=1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/ship.sh" || exit 1

git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop

setup_wt() { # <ticket> — a reviewed screen change on /desk, no picture binding it
  local t=$1 wt
  wt="$FIX/wt$t"
  git -C "$REPO" worktree add -q "$wt" -b "tkt-$t/work" develop
  printf 'change for %s\n' "$t" > "$wt/f$t.txt"
  git -C "$wt" add "f$t.txt"; git -C "$wt" commit -qm "feat: thing $t"
  driver_state_init "$t" --worktree "$wt" --branch "tkt-$t/work"; fix_gates_kept "$t"
  driver_state_set "$t" claimed_at_sha "$(git -C "$REPO" rev-parse develop)"
  fix_issue "$t" OPEN "status:claimed"
  driver_state_set "$t" screen_states '[{"route":"/desk"}]'
  driver_state_put "$t" review '{"verdict":"SHIP","findings":[]}'; driver_state_bump "$t" review
  for st in start plan build self-check review record; do driver_state_done "$t" "$st"; done
}
committed() { git -C "$FIX/wt$1" show "HEAD:docs/evidence/$1/plan.json" 2>/dev/null; }

# The project's filler, as a project writes one: the plan's path is its last argument, it
# completes every shot in place, and it refuses by naming the shot it cannot complete.
cat > "$FIX/fill.sh" <<SH
#!/usr/bin/env bash
printf '%s\t%s\n' "\$PWD" "\$*" >> "$FIX/fill.log"
[ "\${1:-}" = --write ] && [ -f "\${2:-}" ] || { echo "fill: usage: fill --write <plan>" >&2; exit 2; }
if [ -f "$FIX/refuse" ]; then
  echo "✗ \$2: shot desk-laptop-light reads data the filler cannot tell — add its seed" >&2
  exit 1
fi
jq '.shots |= map(. + {seed: "filled"})' "\$2" > "\$2.tmp" && mv "\$2.tmp" "\$2"
SH

echo "--- no filler configured: the plan is committed as ship wrote it ---"
: > "$GH_LOG"
setup_wt 301
rc=0; out=$(driver_step_ship 301 2>&1) || rc=$?
want "it ships"                              "0" "$rc"
want "the route is planned at both widths and themes" "4" "$(committed 301 | jq '.shots | length')"
want "no shot is touched by a filler"        "0" "$(committed 301 | jq '[.shots[] | select(has("seed"))] | length')"
want "no filler ran"                         "" "$(cat "$FIX/fill.log" 2>/dev/null)"
want "and the tree is clean"                 "" "$(git -C "$FIX/wt301" status --porcelain)"

# The project names its filler: the fixture's config with the one key added.
BASE_CFG="$HARNESS_CFG_PATH"
jq --arg c "bash $FIX/fill.sh --write" '.evidence.planFill = $c' "$BASE_CFG" > "$FIX/cfg-fill.json"
export HARNESS_CFG="$FIX/cfg-fill.json" HARNESS_CFG_PATH="$FIX/cfg-fill.json"

echo "--- a filler configured: the committed plan is the filled one ---"
: > "$GH_LOG"
setup_wt 302
rc=0; out=$(driver_step_ship 302 2>&1) || rc=$?
want "it ships"                              "0" "$rc"
want "every committed shot is filled"        "4 4" \
  "$(committed 302 | jq -r '"\(.shots | length) \([.shots[] | select(.seed == "filled")] | length)"')"
want "the filler ran in the tree, the plan's path its last argument" \
  "$(cd "$FIX/wt302" && pwd -P)	--write docs/evidence/302/plan.json" \
  "$(awk -F'\t' '{ "cd \"" $1 "\" && pwd -P" | getline d; print d "\t" $2 }' "$FIX/fill.log")"
want "and the tree is clean"                 "" "$(git -C "$FIX/wt302" status --porcelain)"
want_in "the pull request is opened"         'pr create' "$(cat "$GH_LOG")"

echo "--- the filler refuses: nothing is committed, and fix is handed what it said ---"
: > "$GH_LOG"; : > "$FIX/refuse"
setup_wt 303
rc=0; out=$(driver_step_ship 303 2>&1) || rc=$?
want "ship sends the work back to fix"       "30" "$rc"
want "the unfilled plan is not committed"    "" "$(committed 303)"
want "no plan commit is on the branch"       "0" "$(git -C "$FIX/wt303" log --oneline develop..HEAD | grep -c 'evidence-plan')"
want "the plan is left in the tree for fix"  "?? docs/" "$(git -C "$FIX/wt303" status --porcelain)"
want_in "fix is handed the filler's message" 'shot desk-laptop-light reads data the filler cannot tell' \
  "$(jq -r '.[0].output' "$(driver_state_dir 303)/steps/self-check.findings.json" 2>/dev/null)"
want_in "and where the plan is"              'docs/evidence/303/plan.json, uncommitted' \
  "$(jq -r '.[0].output' "$(driver_state_dir 303)/steps/self-check.findings.json" 2>/dev/null)"
want "as a gate finding of its own"          "gate-evidence-plan 1" \
  "$(jq -r '.[0] | "\(.id) \(.exit)"' "$(driver_state_dir 303)/steps/self-check.findings.json" 2>/dev/null)"
want_in "the run log says why"               'plan filler \(evidence.planFill\) refused docs/evidence/303/plan.json' "$out"
want_not_in "nothing is pushed or opened"    'pr create' "$(cat "$GH_LOG")"
want "the branch is not on origin"           "" "$(git -C "$FIX/origin" rev-parse --verify -q tkt-303/work)"

echo "--- once the filler passes, the plan left in the tree is filled and committed ---"
rm -f "$FIX/refuse" "$(driver_state_dir 303)/steps/self-check.findings.json"
rc=0; out=$(driver_step_ship 303 2>&1) || rc=$?
want "it ships"                              "0" "$rc"
want "every committed shot is filled"        "4 4" \
  "$(committed 303 | jq -r '"\(.shots | length) \([.shots[] | select(.seed == "filled")] | length)"')"
want "and the tree is clean"                 "" "$(git -C "$FIX/wt303" status --porcelain)"

echo "--- a second refusal is past the gate-fix ceiling: a park that carries the message ---"
: > "$GH_LOG"; : > "$FIX/refuse"
setup_wt 304
rc=0; out=$(driver_step_ship 304 2>&1) || rc=$?
want "the first refusal goes to fix"         "30" "$rc"
rc=0; out=$(driver_step_ship 304 2>&1) || rc=$?
want "the second parks"                      "24" "$rc"
want_in "the park note carries the message"  'shot desk-laptop-light reads data the filler cannot tell' "$(driver_state_get 304 park_note)"
want "still nothing is committed"            "" "$(committed 304)"
want_not_in "and nothing is opened"          'pr create' "$(cat "$GH_LOG")"
rm -f "$FIX/refuse"

echo "--- merge first until the release: a refusal stops nothing, the plan is committed as it stands ---"
# About a third of one project's plans are still refused by its filler; a fix round and a
# park for each would be a new stop before the release.
jq '.release = {mergeFirst: true}' "$FIX/cfg-fill.json" > "$FIX/cfg-fill-mf.json"
export HARNESS_CFG="$FIX/cfg-fill-mf.json" HARNESS_CFG_PATH="$FIX/cfg-fill-mf.json"
: > "$GH_LOG"; : > "$FIX/refuse"
setup_wt 307
rc=0; out=$(driver_step_ship 307 2>&1) || rc=$?
want "it ships"                              "0" "$rc"
want "the plan is committed, not completed"  "4 0" \
  "$(committed 307 | jq -r '"\(.shots | length) \([.shots[] | select(has("seed"))] | length)"')"
want "and the tree is clean"                 "" "$(git -C "$FIX/wt307" status --porcelain)"
want_in "the run log carries the filler's message" 'merge first until the release.*shot desk-laptop-light reads data the filler cannot tell' "$out"
want "no gate finding is written for fix"    "" "$(cat "$(driver_state_dir 307)/steps/self-check.findings.json" 2>/dev/null)"
want "no park note is left"                  "" "$(driver_state_get 307 park_note)"
want_in "the whole output is kept"           'shot desk-laptop-light' "$(cat "$(driver_state_dir 307)/steps/ship-plan-fill.out" 2>/dev/null)"
want_in "the pull request is opened"         'pr create' "$(cat "$GH_LOG")"
want_in "its body has the section"           'Capture plan, not completed' "$(cat "$GH_LOG")"
want_in "with the filler's message"          'shot desk-laptop-light reads data the filler cannot tell' "$(cat "$GH_LOG")"
rm -f "$FIX/refuse"

echo "--- under merge first a filler that passes still fills, and the body has no such section ---"
: > "$GH_LOG"
setup_wt 308
rc=0; out=$(driver_step_ship 308 2>&1) || rc=$?
want "it ships"                              "0" "$rc"
want "every committed shot is filled"        "4 4" \
  "$(committed 308 | jq -r '"\(.shots | length) \([.shots[] | select(.seed == "filled")] | length)"')"
want_not_in "no section in the body"         'Capture plan, not completed' "$(cat "$GH_LOG")"
export HARNESS_CFG="$FIX/cfg-fill.json" HARNESS_CFG_PATH="$FIX/cfg-fill.json"

echo "--- a filler that cannot run is a park, not the builder's to fix ---"
jq '.evidence.planFill = "no-such-filler-here --write"' "$BASE_CFG" > "$FIX/cfg-nofill.json"
export HARNESS_CFG="$FIX/cfg-nofill.json" HARNESS_CFG_PATH="$FIX/cfg-nofill.json"
: > "$GH_LOG"
setup_wt 305
rc=0; out=$(driver_step_ship 305 2>&1) || rc=$?
want "it parks"                              "24" "$rc"
want "no finding is written for fix"         "" "$(cat "$(driver_state_dir 305)/steps/self-check.findings.json" 2>/dev/null)"
want_in "the park note names the command"    'no-such-filler-here --write docs/evidence/305/plan.json' "$(driver_state_get 305 park_note)"
export HARNESS_CFG="$BASE_CFG" HARNESS_CFG_PATH="$BASE_CFG"

echo "--- no shot to write: no plan is committed, and the log says why ---"
# A picture whose one marked region names no route gave {"shots": []}, committed as the plan.
: > "$GH_LOG"
setup_wt 306
mkdir -p "$FIX/wt306/.design"
cat > "$FIX/wt306/.design/kit-mock.html" <<'HTML'
<html><body>
<section data-evidence-shot="kit-parts-laptop-light" data-evidence-viewport="laptop" data-evidence-theme="light"></section>
</body></html>
HTML
git -C "$FIX/wt306" add .design; git -C "$FIX/wt306" commit -qm "feat: the kit parts, to the picture"
rc=0; out=$(driver_step_ship 306 2>&1) || rc=$?
want "it ships"                              "0" "$rc"
want "no plan file is committed"             "" "$(git -C "$FIX/wt306" ls-tree -r --name-only HEAD -- docs/evidence)"
want "none is left in the tree"              "" "$(git -C "$FIX/wt306" status --porcelain)"
want_in "the log says why"                   'no capture plan is written for #306 — the approved picture \(\.design/kit-mock\.html\) gives no shot' "$out"

suite_end "$FAILED"
