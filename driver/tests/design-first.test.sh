#!/usr/bin/env bash
# design-first.test.sh — a project whose commit hook wants a schema change's design on the
# trunk first (gates.designFirst) refuses a commit that stages the design and the schema
# together. Two builds parked on it in one day, each asking the same thing: ship the design
# as its own pull request first? The driver does that itself (#901): a docs-only PR to the
# trunk with just the design files, auto-merge on, the ticket blocked until it merges; on
# the next run, once it has, the trunk is merged in and the build goes on with the design
# files no longer the branch's to commit. With no gates.designFirst it parks as before.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
mkdir -p "$FIX/tmp"; export TMPDIR="$FIX/tmp" HARNESS_RELEASE_FETCH_SECS=0
. "$HERE/../ai-step.sh" || exit 1
BT="$HERE/../build-ticket"

git init -q --bare "$FIX/origin"; git -C "$REPO" remote add origin "$FIX/origin"; git -C "$REPO" push -q origin develop
git -C "$REPO" fetch -q origin

CFGF="$HARNESS_CFG_PATH"; cp "$CFGF" "$FIX/cfg.base"
df_on()  { jq '.gates.designFirst = {check: "check:schema-design", paths: ["docs/architecture/"]}' "$FIX/cfg.base" > "$CFGF"; }
df_off() { cp "$FIX/cfg.base" "$CFGF"; }

REFUSAL="the pre-commit hook refused the commit: check:schema-design — prisma/schema.prisma changed, and its design block in docs/architecture/data-model.md is not on develop yet. Ship the design first as a docs-only PR?"

# The steps: every one a no-op but build, which leaves the hook's refusal as its note and
# exits refused while $FIX/build-refuses exists, and records what its tree holds otherwise.
FAKE="$FIX/fakesteps"; RAN="$FIX/ran.log"; export RAN REFUSAL
fake_steps() {
  rm -rf "$FAKE"; mkdir -p "$FAKE"
  printf '#!/usr/bin/env bash\ndriver_park() { printf "PARK %%s | %%s\\n" "$2" "${3:-}" >> "$FIX/park.log"; return 20; }\n' > "$FAKE/park.sh"
  local s
  for s in start size plan fix compare review self-check record ship quick; do
    printf '#!/usr/bin/env bash\ndriver_step_%s() { printf "%%s\\n" %s >> "$RAN"; return 0; }\n' "${s//-/_}" "$s" > "$FAKE/$s.sh"
  done
  cat > "$FAKE/build.sh" <<'SH'
#!/usr/bin/env bash
driver_step_build() {
  printf 'build\n' >> "$RAN"
  if [ -f "$FIX/build-refuses" ]; then
    driver_state_set "$1" park_note "$REFUSAL"; return 24
  fi
  git -C "$FIX/wt-$1" status --porcelain > "$FIX/build-saw.status"   # the tree ticket_tree cut
  return 0
}
SH
}

# <ticket> — a tree for the ticket on its branch, the schema and its design both staged.
ticket_tree() {
  local t="$1" wt="$FIX/wt-$1"
  rm -rf "$STATE/driver/$t"; driver_state_init "$t" >/dev/null
  git -C "$REPO" worktree add -q --no-track -b "tkt-$t/model" "$wt" origin/develop
  mkdir -p "$wt/prisma" "$wt/docs/architecture"
  printf 'model Day { id Int }\n' > "$wt/prisma/schema.prisma"
  printf '# Data model\n\n## Day\nid\n' > "$wt/docs/architecture/data-model.md"
  git -C "$wt" add -A
  driver_state_set "$t" worktree "$wt"; driver_state_set "$t" branch "tkt-$t/model"
  fix_issue "$t" OPEN "status:claimed"
}
run() { : > "$RAN"; : > "$FIX/park.log"; : > "$GH_LOG"; DRIVER_STEPS_DIR="$FAKE" bash "$BT" "$1" > "$FIX/run.out" 2>&1; echo $?; }

fake_steps

echo "--- refused by the design-first check: a docs-only PR, the ticket blocked on it, no park ---"
df_on; ticket_tree 801; : > "$FIX/build-refuses"
want "the run ends clean"                       "0" "$(run 801)"
want "  nothing parked"                         ""  "$(cat "$FIX/park.log")"
want "  nothing after build ran"                "start size plan build" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want_in "  a PR to the trunk from its own design branch" 'pr create .*--base develop .*--head tkt-801-design' "$(tr '\n' ' ' < "$GH_LOG")"
want_in "  set to squash on its own"            'pr merge 42 .*--squash --auto' "$(tr '\n' ' ' < "$GH_LOG")"
want_in "  the ticket is blocked"               'issue edit 801 .*--add-label status:blocked' "$(tr '\n' ' ' < "$GH_LOG")"
want_in "  in words the unblocker reads"        'Blocked until #42 merge\.$' "$(grep -A30 '^issue comment 801' "$GH_LOG")"
want "  the design branch carries the design alone" "docs/architecture/data-model.md" \
  "$(git -C "$REPO" fetch -q origin && git -C "$REPO" diff --name-only origin/develop origin/tkt-801-design)"
want "  the PR is on the record"                "42" "$(driver_state_get 801 design_first_pr)"
want "  the build is not done"                  "1"  "$(driver_state_is_done 801 build && echo 0 || echo 1)"

echo "--- the next run, before the PR merged: nothing is merged in, it blocks on the same PR ---"
printf '{"merged":false,"state":"open"}\n' > "$FIX/gh/api-repos_acme_widgets_pulls_42.json"
want "the run ends clean"                       "0" "$(run 801)"
want_not_in "  no second PR"                    'pr create' "$(cat "$GH_LOG")"
want_in "  blocked on #42 again"                'Blocked until #42 merge\.$' "$(grep -A30 '^issue comment 801' "$GH_LOG")"

echo "--- once it merged: the trunk is merged in, and the build goes on with the schema alone ---"
git -C "$REPO" push -q origin origin/tkt-801-design:refs/heads/develop
printf '{"merged":true,"state":"closed"}\n' > "$FIX/gh/api-repos_acme_widgets_pulls_42.json"
rm -f "$FIX/build-refuses"
want "the run ends clean"                       "0" "$(run 801)"
want "  nothing parked"                         ""  "$(cat "$FIX/park.log")"
want "  build ran and went on"                  "start build fix compare review self-check record ship" "$(tr '\n' ' ' < "$RAN" | sed 's/ $//')"
want "  the build saw only the schema change"   "A  prisma/schema.prisma" "$(cat "$FIX/build-saw.status")"
want "  the trunk is in the branch"             "0" "$(git -C "$FIX/wt-801" merge-base --is-ancestor origin/develop HEAD; echo $?)"
want "  and the PR is off the record"           ""  "$(driver_state_get 801 design_first_pr)"

echo "--- no gates.designFirst: it parks, as before ---"
df_off; ticket_tree 802; : > "$FIX/build-refuses"
want "the run parks"                            "20" "$(run 802)"
want_in "  on the hook's refusal"               'PARK .*check:schema-design' "$(cat "$FIX/park.log")"
want_not_in "  and opens no PR"                 'pr create' "$(cat "$GH_LOG")"

echo "--- a refusal that is not the design-first check parks, as before ---"
df_on; ticket_tree 803
REFUSAL="the pre-commit hook refused the commit: check:lint — 3 errors in src/a.ts"
want "the run parks"                            "20" "$(run 803)"
want_not_in "  and opens no PR"                 'pr create' "$(cat "$GH_LOG")"

echo "--- the check refused, but the step left no design in the tree: it says why, then parks ---"
# Seen 10 Dec 2026: a fix round deferred the red after writing the design on a branch of its own,
# so the tree held none and the split returned 1 with no word in the run log.
df_on; ticket_tree 804; git -C "$FIX/wt-804" checkout -q origin/develop -- docs/architecture/   # the trunk's design, unchanged
REFUSAL="the fix round says a red gate is not this change's to repair: gate-local-16: check:schema-design reads the design at the merge base as well as at head, so the approved model has to be on develop before this branch's schema can pass."
: > "$FIX/build-refuses"
want "the run parks"                            "20" "$(run 804)"
want_in "  the run log says the tree had no design" 'design first: check:schema-design refused, but the tree holds no design file under docs/architecture/' "$(cat "$FIX/run.out")"
want_not_in "  and opens no PR"                 'pr create' "$(cat "$GH_LOG")"

echo "--- every build and fix step is told to write the design here, never to ask or branch off ---"
df_on
want_in "  the fact names the check and the paths" 'A red from check:schema-design is never a question and never a deferral: write the approved design the ticket names into docs/architecture/ in this tree' "$(driver_fact_proof_limits)"
want_in "  and says not on a branch or PR of its own" 'never on a branch or pull request of your own' "$(driver_fact_proof_limits)"
df_off
want_not_in "  with no gates.designFirst, no such fact" 'A red from' "$(driver_fact_proof_limits)"

suite_end "$FAILED"
