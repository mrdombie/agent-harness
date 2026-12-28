#!/usr/bin/env bash
# Fixture test for the folder line of check-deleted-tests.sh: one line answers for every
# test deleted under a folder that is gone, and for nothing else.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1

SUT="${SUT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check-deleted-tests.sh}"
[ -f "$SUT" ] || { echo "missing $SUT"; exit 2; }

# A git hook exports GIT_DIR / GIT_WORK_TREE to everything it runs; inherited, they
# aim every `git` below at the real repo — on the origin machine one such test set
# the shared clone's identity and five peer commits shipped under it. Drop them all.
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@test.local
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@test.local
export GIT_CONFIG_NOSYSTEM=1 HOME="${TMPDIR:-/tmp}/dtf-home-$$"
unset HARNESS_TEST_PATTERNS HARNESS_CFG_PATH
mkdir -p "$HOME"

SB="${TMPDIR:-/tmp}/dtf-fixture-$$"
mkdir -p "$SB"
on_exit_keep_status 'rm -rf "$SB" "$HOME"'
fail=0
ok()  { echo "  ok   — $1"; }
bad() { echo "  FAIL — $1"; fail=1; }

commit() { git -C "$R" add -A && git -C "$R" commit -qm "${1:-change}"; }
check() { # [body]
  printf '%s\n' "${1:-}" > "$SB/body.md"
  OUT=$(bash "$SUT" --repo "$R" --base main --head work --body-file "$SB/body.md" 2>&1); RC=$?
}
expect_rc() { # <want> <label>
  [ "$RC" -eq "$1" ] && ok "$2" || { bad "$2 (rc $RC, want $1)"; printf '%s\n' "$OUT" | sed 's/^/        /'; }
}
expect_out() { # <regex> <label>
  printf '%s' "$OUT" | grep -qE -- "$1" && ok "$2" || { bad "$2 — output did not match /$1/"; printf '%s\n' "$OUT" | sed 's/^/        /'; }
}

expect_not_out() { # <regex> <label>
  printf '%s' "$OUT" | grep -qE -- "$1" && { bad "$2 — output matched /$1/"; printf '%s\n' "$OUT" | sed 's/^/        /'; } || ok "$2"
}

# --- one line for a folder that is gone --------------------------------------------
old_folder() { # <name>  a trunk with two tests in a folder and one beside a file that stays
  R="$SB/$1"; rm -rf "$R"; mkdir -p "$R/src/(old)/deep" "$R/src/older"
  git -C "$R" -c init.defaultBranch=main init -q
  printf "it('draws the old page', () => {});\n" > "$R/src/(old)/page.test.ts"
  printf "it('draws the old part', () => {});\n" > "$R/src/(old)/deep/part.test.ts"
  printf "it('is a neighbour with a like name', () => {});\n" > "$R/src/older/near.test.ts"
  printf 'export const page = 1;\n' > "$R/src/(old)/page.ts"
  printf 'export const near = 1;\n' > "$R/src/older/near.ts"
  git -C "$R" add -A && git -C "$R" commit -qm trunk && git -C "$R" checkout -q -b work
}
LINE='- `src/(old)/` → removed on purpose: the old pages are retired'
old_folder folder-gone; git -C "$R" rm -rqf "src/(old)"; commit
check "## Deleted tests
$LINE"
expect_rc 0 "one line covers every test under a folder that is gone"
expect_out 'deleted with their whole folder +: 2' "and says how many it covered"
check "## Deleted tests
- \`src/(old)/\` → removed on purpose: <reason>"
expect_rc 1 "a folder line with a placeholder for a reason covers nothing"
check "$LINE"
expect_rc 1 "a folder line outside the section covers nothing"
check "## Deleted tests
$LINE
- \`src/(old)/page.test.ts\` → covered by \`src/nowhere.test.ts\`"
expect_rc 1 "a file's own line is judged, folder line or not"
expect_out 'src/nowhere.test.ts. — that file does not exist' "naming the cover that is missing"

old_folder folder-kept; git -C "$R" rm -qf "src/(old)/page.test.ts" "src/(old)/deep/part.test.ts"; commit
check "## Deleted tests
$LINE"
expect_rc 1 "a folder with one file left at head covers nothing"
expect_out 'src/\(old\)/page.test.ts.*does not cover it' "and says why"

old_folder folder-near; git -C "$R" rm -rqf "src/(old)" src/older/near.test.ts; commit
check "## Deleted tests
$LINE
- \`src/old\` → removed on purpose: a path with no slash at its end is a file"
expect_rc 1 "a neighbour whose name starts the same is not covered"
expect_out 'src/older/near.test.ts' "and is the one named"
expect_not_out 'src/\(old\)/page.test.ts' "while the folder's own are covered"

echo
[ "$fail" -eq 0 ] && echo "check-deleted-tests-folder: all cases pass" || echo "check-deleted-tests-folder: FAILURES above"
suite_end "$fail"
