#!/usr/bin/env bash
# ticket-parts.test.sh — what a ticket names as its own is held to the branch with no model:
# a named file missing, or an item no passing feature delivers, goes back once named, then parks.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/self-check.sh" || exit 1
. "$HERE/../feature-list.sh" || exit 1

body() { # <ticket> <body text>
  jq -n --arg b "$2" --argjson n "$1" '{number: $n, title: "t", body: $b, labels: []}' > "$FIX/gh/issue-$1.json"
}

echo "--- the parser: only backticked paths under the change or acceptance, only numbered items ---"
cat > "$FIX/b.md" <<'MD'
Context: `src/context/Mentioned.tsx` is where it started.

## The change
1. Add `src/new/Card.tsx` and mount it in `src/Page.tsx`.
2. Read `src/ref/Old.tsx` (read-only) for the old shape.
- a bullet with `src/bullet/Named.ts` still names a path
- run `npx vitest run src/x` and `scripts/no-ext`, see `docs/*.md`

## Acceptance criteria
- [ ] the card shows
- [x] the page mounts it

## Out of scope
`src/out/Scope.tsx`
MD
paths=$(ticket_parts_paths "$FIX/b.md" | paste -sd' ' -)
want "the change's paths, a read-only line skipped" "src/new/Card.tsx src/Page.tsx src/bullet/Named.ts" "$paths"
items=$(ticket_parts_items "$FIX/b.md" | cut -f1 | paste -sd' ' -)
want "numbered change items and acceptance boxes" "C1 C2 A1 A2" "$items"
printf '**This part:** F1: x\n\n**Files:** src/a/One.tsx, src/b/*.tsx and more, src/[id]/Two.ts\n' > "$FIX/p.md"
want "a split part's Files line" "src/a/One.tsx src/[id]/Two.ts" "$(ticket_parts_paths "$FIX/p.md" | paste -sd' ' -)"
# A path outside the repo (a home or absolute path) is evidence on someone's machine, never a
# file the branch owes: on 2026-12-01 a customer-harm fix parked on the PM's own evidence file.
printf '## Done when\n1. it works\n\nEvidence: `~/.claude/plans/research/run6.out` and `/Users/x/notes/run.log`; the fix is in `src/in/Repo.ts`.\n' > "$FIX/o.md"
want "a home or absolute path is not the repo's" "src/in/Repo.ts" "$(ticket_parts_paths "$FIX/o.md" | paste -sd' ' -)"

echo "--- a branch missing a file the ticket names goes back to build with that path named ---"
mkdir -p "$REPO/src"; : > "$REPO/src/Page.tsx"; git -C "$REPO" add -A; git -C "$REPO" commit -qm page
driver_state_init 301 --worktree "$REPO"
body 301 "## The change
1. Add \`src/new/Card.tsx\` and mount it in \`src/Page.tsx\`."
out=$(driver_step_self_check 301 2>&1); rc=$?
want "it goes back" "$DRIVER_E_REWORK" "$rc"
want_in "naming the path" 'src/new/Card.tsx' "$out"
want_not_in "and not the one on the branch" 'names `src/Page.tsx`' "$out"
want_in "the finding names it for fix" 'src/new/Card.tsx' "$(cat "$(driver_state_dir 301)/steps/self-check.findings.json")"
# The fix step's answer names a gate by this id, and briefs/schemas/fix.json refuses one that
# does not start "gate-": an id without it parked every build this gate sent back (maktura#22125).
gate_id=$(jq -r '.[0].id' "$(driver_state_dir 301)/steps/self-check.findings.json")
want "its id is one a fix answer may name" "gate-ticket-path-src-new-Card.tsx" "$gate_id"
id_rule=$(jq -r '.properties.gateFixes.items.properties.blockerId.pattern' "$KIT_ROOT/briefs/schemas/fix.json")
want "the fix answer's own rule for a gate id is read" "^gate-" "$id_rule"
want "and the id passes it" "yes" "$(printf '%s' "$gate_id" | grep -Eq "$id_rule" && echo yes || echo no)"
want_not_in "before any gate is paid for" 'lint ok' "$out"
out=$(driver_step_self_check 301 2>&1); rc=$?
want "a second miss parks" "$DRIVER_E_REFUSED" "$rc"
want_in "with the path named" 'src/new/Card.tsx' "$(driver_state_get 301 park_note)"

echo "--- the file on the branch passes, and a split part's file under its parent's number is its own ---"
mkdir -p "$REPO/src/new" "$REPO/docs/301"; : > "$REPO/src/new/Card.tsx"; : > "$REPO/docs/301/plan.json"
git -C "$REPO" add -A; git -C "$REPO" commit -qm card
body 301 "**Files:** src/new/Card.tsx, docs/300/plan.json
<!-- harness:feature-item parent=300 id=F1 test=src/a.test.ts -->"
driver_state_init 302 --worktree "$REPO"
cp "$FIX/gh/issue-301.json" "$FIX/gh/issue-302.json"
out=$(driver_step_self_check 301 2>&1); rc=$?
want "delivered, it passes" "0" "$rc"
want_in "and says so" 'every file and item #301 names' "$out"
out=$(driver_step_self_check 302 2>&1); rc=$?
want "another number's path is not this part's" "$DRIVER_E_REWORK" "$rc"

echo "--- a part's changelog fragment, named under its parent's number, is its own under its number ---"
# The real case: part 19252 of 19004 lists the parent's fragment and writes its own.
driver_state_init 19252 --worktree "$REPO"
body 19252 "**Files:** apps/web/src/content/changelog/19004.md
<!-- harness:feature-item parent=19004 id=F8 test=src/a.test.ts -->"
out=$(driver_step_self_check 19252 2>&1); rc=$?
want "with neither fragment it goes back" "$DRIVER_E_REWORK" "$rc"
want_in "naming the path the ticket names" 'changelog/19004.md' "$out"
mkdir -p "$REPO/apps/web/src/content/changelog"; : > "$REPO/apps/web/src/content/changelog/19252.md"
git -C "$REPO" add -A; git -C "$REPO" commit -qm fragment
driver_state_init 19253 --worktree "$REPO"; cp "$FIX/gh/issue-19252.json" "$FIX/gh/issue-19253.json"
rc=0; driver_step_self_check 19252 >/dev/null 2>&1 || rc=$?
want "its own fragment delivers it" "0" "$rc"
rc=0; driver_step_self_check 19253 >/dev/null 2>&1 || rc=$?
want "another part's fragment does not" "$DRIVER_E_REWORK" "$rc"
body 19254 "**Files:** apps/web/src/content/changelog/190041.md
<!-- harness:feature-item parent=19004 id=F8 test=src/a.test.ts -->"
: > "$REPO/apps/web/src/content/changelog/192541.md"; git -C "$REPO" add -A; git -C "$REPO" commit -qm longer
driver_state_init 19254 --worktree "$REPO"
rc=0; driver_step_self_check 19254 >/dev/null 2>&1 || rc=$?
want "a longer number holding the parent's is not rewritten" "$DRIVER_E_REWORK" "$rc"

echo "--- a file the diff deletes counts as touched ---"
git -C "$REPO" checkout -q -b tkt-303
git -C "$REPO" rm -q src/Page.tsx; git -C "$REPO" commit -qm gone
driver_state_init 303 --worktree "$REPO"
body 303 "## The change
1. Delete \`src/Page.tsx\`."
rc=0; driver_step_self_check 303 >/dev/null 2>&1 || rc=$?
want "a deletion delivers it" "0" "$rc"
git -C "$REPO" checkout -q develop

echo "--- a file moved elsewhere, byte for byte, counts as touched at the path it left ---"
git -C "$REPO" checkout -q -b tkt-305
mkdir -p "$REPO/server/lib"
printf 'export const page = 1\nexport const kept = "the same words in the new place"\n' > "$REPO/src/Moved.ts"
git -C "$REPO" add -A; git -C "$REPO" commit -qm "a file to move"
git -C "$REPO" checkout -q develop; git -C "$REPO" merge -q --ff-only tkt-305; git -C "$REPO" checkout -q tkt-305
git -C "$REPO" mv src/Moved.ts server/lib/Moved.ts; git -C "$REPO" commit -qm moved
want "git itself reads it as a rename" "server/lib/Moved.ts" "$(git -C "$REPO" diff --name-only develop HEAD | paste -sd' ' -)"
driver_state_init 305 --worktree "$REPO"
body 305 "## The change
1. Remove \`src/Moved.ts\` (moved to the server)."
rc=0; driver_step_self_check 305 >/dev/null 2>&1 || rc=$?
want "a move delivers the path it left" "0" "$rc"
git -C "$REPO" checkout -q develop

echo "--- an acceptance item with no passing feature goes back with the item named ---"
driver_state_init 304 --worktree "$REPO"
body 304 "## Acceptance criteria
- [ ] the card shows
- [ ] the empty card says how to fill it"
list="$(driver_state_dir 304)/features.json"; mkdir -p "$(dirname "$list")"
jq -n '{ticket: 304, items: [
  {id:"F1", behaviour:"b", steps:["s"], test:"src/a.test.ts", covers:["A1"], passes:true, part:null},
  {id:"F2", behaviour:"c", steps:["s"], test:"src/b.test.ts", covers:["A2"], passes:false, part:null}], outside: []}' > "$list"
out=$(driver_step_self_check 304 2>&1); rc=$?
want "a failing feature sends it back" "$DRIVER_E_REWORK" "$rc"
want_in "naming the item and its feature" 'A2 .*maps to F2, which does not pass' "$out"
want_not_in "and not the item that passes" 'A1 \(' "$out"
driver_state_init 305 --worktree "$REPO"; cp "$FIX/gh/issue-304.json" "$FIX/gh/issue-305.json"
mkdir -p "$(driver_state_dir 305)"
jq '.items |= map(select(.id == "F1"))' "$list" > "$(driver_state_dir 305)/features.json"
out=$(driver_step_self_check 305 2>&1); rc=$?
want "an item no feature covers sends it back" "$DRIVER_E_REWORK" "$rc"
want_in "named" 'A2 .*maps to no feature list item' "$out"
jq '.outside = [{item:"A2", why:"a shot in the pull request"}]' "$(driver_state_dir 305)/features.json" > "$FIX/o" && mv "$FIX/o" "$(driver_state_dir 305)/features.json"
driver_state_init 306 --worktree "$REPO"; cp "$FIX/gh/issue-304.json" "$FIX/gh/issue-306.json"
mkdir -p "$(driver_state_dir 306)"; cp "$(driver_state_dir 305)/features.json" "$(driver_state_dir 306)/features.json"
rc=0; driver_step_self_check 306 >/dev/null 2>&1 || rc=$?
want "an item named outside the list with why passes" "0" "$rc"
jq '.items |= map(.passes = true)' "$list" > "$FIX/o" && mv "$FIX/o" "$list"
driver_state_init 307 --worktree "$REPO"; cp "$FIX/gh/issue-304.json" "$FIX/gh/issue-307.json"
mkdir -p "$(driver_state_dir 307)"; cp "$list" "$(driver_state_dir 307)/features.json"
rc=0; driver_step_self_check 307 >/dev/null 2>&1 || rc=$?
want "every item delivered by a passing feature passes" "0" "$rc"
jq '.items |= map(del(.covers))' "$list" > "$(driver_state_dir 307)/features.json"
jq '.items |= map(.passes = false)' "$(driver_state_dir 307)/features.json" > "$FIX/o" && mv "$FIX/o" "$(driver_state_dir 307)/features.json"
rc=0; driver_step_self_check 307 >/dev/null 2>&1 || rc=$?
want "a list from before items were mapped is not read by them" "0" "$rc"

echo "--- the plan maps every item, or is sent back ---"
printf '## The change\n1. one\n\n## Acceptance criteria\n- [ ] two\n' > "$FIX/pb.md"
jq -n '{features: [{id:"F1", behaviour:"b", steps:["s"], test:"t", passes:false, covers:["C1"]}]}' > "$FIX/plan.json"
out=$(feature_list_uncovered "$FIX/plan.json" "$FIX/pb.md"); rc=$?
want "an unmapped item is a problem" "1" "$rc"
want_in "naming it" 'A1 \(“two”\) is in no item' "$out"
jq '.features[0].covers = ["C1","A1","A9"]' "$FIX/plan.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/plan.json"
out=$(feature_list_uncovered "$FIX/plan.json" "$FIX/pb.md"); rc=$?
want_in "an id the ticket lacks is a problem" 'F1 covers A9' "$out"
jq '.features[0].covers = ["C1"] | .outside = [{item:"A1", why:"w"}]' "$FIX/plan.json" > "$FIX/p2" && mv "$FIX/p2" "$FIX/plan.json"
rc=0; feature_list_uncovered "$FIX/plan.json" "$FIX/pb.md" >/dev/null || rc=$?
want "mapped or outside, it passes" "0" "$rc"
. "$HERE/../steps/plan.sh" || exit 1
jq '.features[0].covers = ["C1"] | del(.outside)' "$FIX/plan.json" > "$FIX/p3.json"
want_in "the plan step sends an unmapped item back" 'A1 \(“two”\) is in no item' \
  "$(_driver_plan_list_problems 401 "$FIX/p3.json" "" "a ticket" "$(cat "$FIX/pb.md")")"
echo "--- a foundation said built is held to the branch: built only when the branch has commits of its own ---"
git init -q --bare "$FIX/origin-built"
git -C "$REPO" remote add origin "$FIX/origin-built" 2>/dev/null || git -C "$REPO" remote set-url origin "$FIX/origin-built"
git -C "$REPO" push -q origin HEAD:refs/heads/develop && git -C "$REPO" fetch -q origin
driver_state_init 402 --worktree "$REPO"
jq '.features[0].covers = ["C1"] | .outside = [{item:"A1", why:"w"}] | .foundation = {reason:"refactor", why:"w", built:true}' "$FIX/plan.json" > "$FIX/pf.json"
want_in "nothing of its own on the branch: sent back" 'says `built: true`, and this branch has no commits of its own' \
  "$(_driver_plan_list_problems 402 "$FIX/pf.json" "" "a ticket" "$(cat "$FIX/pb.md")")"
: > "$REPO/foundation.txt"; git -C "$REPO" add foundation.txt; git -C "$REPO" commit -qm "feat: the foundation"
want_not_in "a commit of its own: taken as built" 'built: true' \
  "$(_driver_plan_list_problems 402 "$FIX/pf.json" "" "a ticket" "$(cat "$FIX/pb.md")")"
jq '.features[0] + {covers:["C1"]} | {items: [.]} ' "$FIX/plan.json" > "$FIX/old.json"
jq '.items[0].covers = ["A1"]' "$FIX/old.json" > "$FIX/new.json"
rc=0; feature_list_guard "$FIX/old.json" "$FIX/new.json" >/dev/null || rc=$?
want "the items a feature covers are fixed once listed" "3" "$rc"

echo "--- a path named by its tail is found in a large tree, under pipefail ---"
mkdir -p "$REPO/aa/lib/pulse" "$REPO/zz"
: > "$REPO/aa/lib/pulse/scheduled-words.ts"
for i in $(seq 1 3000); do : > "$REPO/zz/a-long-enough-file-name-to-fill-the-pipe-buffer-$i.ts"; done
git -C "$REPO" add -A; git -C "$REPO" commit -qm big
printf '## The change\n1. Use `pulse/scheduled-words.ts`.\n' > "$FIX/tail.md"
rc=0; out=$(ticket_parts_check "$REPO" "$FIX/tail.md" 501) || rc=$?
want "the tail matches a tracked file" "0" "$rc"
want_not_in "and is not reported missing" 'scheduled-words' "$out"

suite_end "$FAILED"
