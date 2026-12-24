#!/usr/bin/env bash
# owed-files-before-gates.test.sh — what the run commits on its own account is committed
# BEFORE the gates, so the head ship pushes is the head they passed on (#944).
#
# Ship wrote the capture plan after self-check had passed. The commit moved the head, ship
# found no gates verdict for it and ran the whole local set again: 155 of 577 builds on one
# project in 24 days, a middle 12 minutes each. Here a reviewed screen change is taken
# through self-check and then ship, with every gate call recorded beside whether the plan
# was already committed when it ran:
#   - self-check commits the plan before its first gate, and ship then commits nothing and
#     runs no gate;
#   - a tree an older run left without its plan still gets it from ship, and the gates do
#     run on that new head (the guard stays);
#   - a change that draws nothing is owed no plan and gets none;
#   - the project's filler refusing the plan stops self-check before any gate, as a finding;
#   - nothing is ever committed on a tree that is not the ticket's own, or on the trunk.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/ship.sh" || exit 1

# Every gate goes through npm, and npm records the call and whether the capture plan is
# in the commit it is running on.
RAN="$FIX/ran.log"; : > "$RAN"; export RAN
cat > "$BIN/npm" <<'SH'
#!/usr/bin/env bash
plan=no; [ -z "$(git ls-tree -r --name-only HEAD -- docs/evidence 2>/dev/null)" ] || plan=yes
printf 'npm %s\tplan-committed=%s\thead=%s\n' "$*" "$plan" "$(git rev-parse HEAD 2>/dev/null)" >> "$RAN"
exit 0
SH
chmod +x "$BIN/npm"
gates_ran() { printf '%s %s' "$(grep -c '^npm run lint:changed' "$RAN")" "$(grep -c '^npm run test:own' "$RAN")"; }

jq '.gates = {localOnly: true, local: ["npm run lint:changed", "npm run test:own"]}' \
  "$HARNESS_CFG_PATH" > "$FIX/local.json" && mv "$FIX/local.json" "$HARNESS_CFG_PATH"
git -C "$REPO" commit -qam "config: the local set"
git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop
printf 'exit 0\n' > "$FIX/hooks-ok.sh"; export DRIVER_ENSURE_HOOKS="$FIX/hooks-ok.sh"
BASE_CFG="$HARNESS_CFG_PATH"

setup_wt() { # <ticket> — a reviewed change on /desk, every step before self-check done
  local t=$1 wt st
  wt="$FIX/wt$t"
  git -C "$REPO" worktree add -q "$wt" -b "tkt-$t/work" develop
  printf 'change for %s\n' "$t" > "$wt/f$t.txt"
  git -C "$wt" add "f$t.txt"; git -C "$wt" commit -qm "feat: thing $t"
  driver_state_init "$t" --worktree "$wt" --branch "tkt-$t/work"
  driver_state_set "$t" claimed_at_sha "$(git -C "$REPO" rev-parse develop)"
  fix_issue "$t" OPEN "status:claimed"
  driver_state_set "$t" screen_states '[{"route":"/desk"}]'
  driver_state_put "$t" review '{"verdict":"SHIP","findings":[]}'; driver_state_bump "$t" review
  for st in start plan build review; do driver_state_done "$t" "$st"; done
  : > "$RAN"; : > "$GH_LOG"
}
committed() { git -C "$FIX/wt$1" show "HEAD:docs/evidence/$1/plan.json" 2>/dev/null; }
head_of() { git -C "$FIX/wt$1" rev-parse HEAD; }

if suite_case "a screen change: self-check commits the capture plan before its first gate"; then
  setup_wt 401
  rc=0; out=$(driver_step_self_check 401 2>&1) || rc=$?
  want "self-check passes"                               "0" "$rc"
  want "the plan is committed, at both widths and themes" "4" "$(committed 401 | jq '.shots | length')"
  want "every gate ran once"                             "1 1" "$(gates_ran)"
  want "and each ran on a commit that already held the plan" "2" "$(grep -c 'plan-committed=yes' "$RAN")"
  want "the head the gates passed on is the branch's head" "$(head_of 401)" "$(driver_local_gates_head 401 "$FIX/wt401")"
  want_in "the log says which step wrote it"             'self-check: no picture binds #401' "$out"
  want "and the tree is clean"                           "" "$(git -C "$FIX/wt401" status --porcelain)"
  driver_state_done 401 self-check; driver_state_done 401 record
  H=$(head_of 401); : > "$RAN"
  rc=0; out=$(driver_step_ship 401 2>&1) || rc=$?
  want "ship ships"                                      "0" "$rc"
  want "on the head self-check left"                     "$H" "$(head_of 401)"
  want "with no gate run again"                          "0 0" "$(gates_ran)"
  want_not_in "and no second run said"                   'gates.local runs again' "$out"
  want "that head is on origin"                          "$H" "$(git -C "$FIX/origin" rev-parse --verify -q tkt-401/work)"
  want_in "and the pull request is opened"               'pr create' "$(cat "$GH_LOG")"
fi

if suite_case "a tree left without its plan: ship writes it and the gates run on that head"; then
  # An older run, or a resume: self-check passed before this change, on a head with no plan.
  setup_wt 402
  fix_gates_kept 402
  driver_state_set 402 local_gates_head "$(head_of 402)"
  driver_state_done 402 self-check; driver_state_done 402 record
  rc=0; out=$(driver_step_ship 402 2>&1) || rc=$?
  want "ship ships"                                      "0" "$rc"
  want "the plan is committed"                           "4" "$(committed 402 | jq '.shots | length')"
  want_in "ship says it wrote it"                        'ship: no picture binds #402' "$out"
  want_in "and that the head moved"                      'the head moved since gates.local passed' "$out"
  want "every gate ran once, on the head with the plan"  "1 1 2" "$(gates_ran) $(grep -c 'plan-committed=yes' "$RAN")"
fi

if suite_case "a commit made after the gates passed still sends ship back through them"; then
  setup_wt 403
  rc=0; out=$(driver_step_self_check 403 2>&1) || rc=$?
  want "self-check passes"                               "0" "$rc"
  driver_state_done 403 self-check; driver_state_done 403 record
  printf 'late\n' > "$FIX/wt403/late.txt"; git -C "$FIX/wt403" add late.txt; git -C "$FIX/wt403" commit -qm "feat: after the gates"
  : > "$RAN"
  rc=0; out=$(driver_step_ship 403 2>&1) || rc=$?
  want "ship ships"                                      "0" "$rc"
  want "after running every gate once more"              "1 1" "$(gates_ran)"
  want_in "and says why"                                 'the head moved since gates.local passed' "$out"
fi

if suite_case "a change that draws nothing is owed no plan"; then
  # The project names its screens, so a file outside them draws nothing.
  jq '.design = {surfacePaths: ["screens/**"], surfacePathsComplete: true}' "$BASE_CFG" > "$FIX/cfg-tiers.json"
  export HARNESS_CFG="$FIX/cfg-tiers.json" HARNESS_CFG_PATH="$FIX/cfg-tiers.json"
  setup_wt 404
  H=$(head_of 404)
  rc=0; out=$(driver_step_self_check 404 2>&1) || rc=$?
  want "self-check passes"                               "0" "$rc"
  want "no plan is written"                              "" "$(committed 404)"
  want "and the head is where the build left it"         "$H" "$(head_of 404)"
  want "the gates ran once, on a commit with no plan"    "1 1 0" "$(gates_ran) $(grep -c 'plan-committed=yes' "$RAN")"
  export HARNESS_CFG="$BASE_CFG" HARNESS_CFG_PATH="$BASE_CFG"
fi

if suite_case "the project's filler refuses the plan: self-check stops before any gate"; then
  printf '#!/usr/bin/env bash\necho "✗ $2: shot desk-laptop-light has no seed" >&2\nexit 1\n' > "$FIX/fill.sh"
  jq --arg c "bash $FIX/fill.sh --write" '.evidence.planFill = $c' "$BASE_CFG" > "$FIX/cfg-fill.json"
  export HARNESS_CFG="$FIX/cfg-fill.json" HARNESS_CFG_PATH="$FIX/cfg-fill.json"
  setup_wt 405
  rc=0; out=$(driver_step_self_check 405 2>&1) || rc=$?
  want "self-check sends the work back to fix"           "30" "$rc"
  want "no gate was paid for"                            "0 0" "$(gates_ran)"
  want "the unfilled plan is not committed"              "" "$(committed 405)"
  want "the finding is the filler's own"                 "gate-evidence-plan" \
    "$(jq -r '.[0].id' "$(driver_state_dir 405)/steps/self-check.findings.json" 2>/dev/null)"
  want_in "and the log names the step it stopped"        'self-check: the project.s plan filler \(evidence.planFill\) refused' "$out"
  export HARNESS_CFG="$BASE_CFG" HARNESS_CFG_PATH="$BASE_CFG"
fi

if suite_case "nothing is committed on a tree that is not the ticket's own, or on the trunk"; then
  setup_wt 406
  M=$(git -C "$REPO" rev-parse HEAD)
  rc=0; driver_run_owed_files 406 "$REPO" self-check >/dev/null 2>&1 || rc=$?
  want "the main clone: nothing happens"                 "0 $M" "$rc $(git -C "$REPO" rev-parse HEAD)"
  want "and no plan is left in it"                       "" "$(git -C "$REPO" status --porcelain)"
  # Another branch's tree, which is not this ticket's.
  git -C "$REPO" worktree add -q "$FIX/wtother" -b "other/work" develop
  printf 'o\n' > "$FIX/wtother/o.txt"; git -C "$FIX/wtother" add o.txt; git -C "$FIX/wtother" commit -qm "feat: other"
  O=$(git -C "$FIX/wtother" rev-parse HEAD)
  rc=0; driver_run_owed_files 406 "$FIX/wtother" self-check >/dev/null 2>&1 || rc=$?
  want "a tree that is not the ticket's: nothing happens" "0 $O" "$rc $(git -C "$FIX/wtother" rev-parse HEAD)"
  # A ticket whose tree on record IS the main clone, standing on the trunk.
  driver_state_init 408 --worktree "$REPO" --branch develop
  driver_state_set 408 screen_states '[{"route":"/desk"}]'
  rc=0; driver_run_owed_files 408 "$REPO" self-check >/dev/null 2>&1 || rc=$?
  want "the trunk itself: nothing happens"               "0 $M" "$rc $(git -C "$REPO" rev-parse HEAD)"
  # The ticket's own tree, but with no branch under it.
  git -C "$REPO" worktree add -q --detach "$FIX/wt407" develop
  driver_state_init 407 --worktree "$FIX/wt407" --branch "tkt-407/work"
  driver_state_set 407 screen_states '[{"route":"/desk"}]'
  T=$(git -C "$FIX/wt407" rev-parse HEAD)
  rc=0; driver_run_owed_files 407 "$FIX/wt407" self-check >/dev/null 2>&1 || rc=$?
  want "a detached head: nothing happens"                "0 $T" "$rc $(git -C "$FIX/wt407" rev-parse HEAD)"
  want "and its own tree gets the plan"                  "0 1" \
    "$(driver_run_owed_files 406 "$FIX/wt406" self-check >/dev/null 2>&1; echo $?) $(git -C "$FIX/wt406" log --oneline develop..HEAD | grep -c 'evidence-plan')"
fi

suite_end "$FAILED"
