#!/usr/bin/env bash
# ship-merged-already.test.sh — a fix round for a clash ran while the PM merged the
# trunk in by hand. The PM's push merged first; the run then shipped and opened a
# second, empty pull request for the ticket (origin project, 7 Dec). A branch whose
# pull request already merged, and whose tree equals the trunk's, opens no PR.
# Work beyond the trunk still does.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/ship.sh" || exit 1

git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop

setup_wt() { # <ticket>
  local t=$1 wt
  wt="$FIX/wt$t"
  git -C "$REPO" worktree add -q "$wt" -b "tkt-$t/work" develop
  printf 'change for %s\n' "$t" > "$wt/f$t.txt"
  git -C "$wt" add "f$t.txt"; git -C "$wt" commit -qm "feat: thing $t"
  driver_state_init "$t" --worktree "$wt" --branch "tkt-$t/work"
  driver_state_set "$t" claimed_at_sha "$(git -C "$REPO" rev-parse develop)"
  fix_issue "$t" OPEN "status:claimed"
  driver_state_put "$t" review '{"verdict":"SHIP","findings":[]}'; driver_state_bump "$t" review
  for st in start plan build self-check review record; do driver_state_done "$t" "$st"; done
}

# landed <ticket> — the ticket's change reached the trunk by another pull request
# (a squash: same tree, different commit), and the run merged the trunk back in.
landed() {
  local t=$1
  printf 'change for %s\n' "$t" > "$REPO/f$t.txt"
  git -C "$REPO" add "f$t.txt"; git -C "$REPO" commit -qm "feat: thing $t (#77)"; git -C "$REPO" push -q origin develop
  git -C "$FIX/wt$t" fetch -q origin
  git -C "$FIX/wt$t" merge -q --no-edit origin/develop
}

echo "--- its pull request merged and the run adds nothing: no second pull request ---"
: > "$GH_LOG"; printf '[]\n' > "$FIX/gh/prs.json"; printf '[{"number":77}]\n' > "$FIX/gh/prs-merged.json"
setup_wt 601; landed 601
rc=0; out=$(driver_step_ship 601 2>&1) || rc=$?
want "it ends clean"                            "0" "$rc"
want "no pull request is opened"                "no" "$(grep -q 'pr create' "$GH_LOG" && echo yes || echo no)"
want_in "it names the one that merged"          "#77 already merged" "$out"
want "and records it"                           "#77" "$(driver_state_get 601 shipped_by)"

echo "--- its pull request merged but the run adds work beyond the trunk: a pull request ---"
: > "$GH_LOG"; printf '[]\n' > "$FIX/gh/prs.json"; printf '[{"number":78}]\n' > "$FIX/gh/prs-merged.json"
setup_wt 602; landed 602
printf 'more\n' > "$FIX/wt602/more602.txt"
git -C "$FIX/wt602" add more602.txt; git -C "$FIX/wt602" commit -qm "fix: more 602"
rc=0; out=$(driver_step_ship 602 2>&1) || rc=$?
want_in "the PR is opened"                      'pr create' "$(cat "$GH_LOG")"

echo "--- no pull request ever merged on the branch: a pull request, as before ---"
: > "$GH_LOG"; printf '[]\n' > "$FIX/gh/prs.json"; printf '[]\n' > "$FIX/gh/prs-merged.json"
setup_wt 603
rc=0; out=$(driver_step_ship 603 2>&1) || rc=$?
want_in "the PR is opened"                      'pr create' "$(cat "$GH_LOG")"

suite_end "$FAILED"
