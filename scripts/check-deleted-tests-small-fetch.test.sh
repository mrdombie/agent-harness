#!/usr/bin/env bash
# The deleted-tests workflow fetches no file contents up front, and the check gives the
# same answer on that copy as on a full one.
#
# WHY THIS EXISTS
#   The workflow starts from an empty folder and used to fetch the pull request's merge
#   commit whole: every file at two commits. On one project that was 1.8 GB a run, twice
#   per push, on runners that share one line. Twenty runs in an hour filled the line; the
#   check took 20 to 40 minutes and other jobs' checkouts ran out of time waiting.
#   The check reads commits, trees and the few test files a change touches, so the
#   workflow now fetches commits and trees only, checks out the one config file the check
#   reads from disk, and git fetches each file the check opens as it opens it.
#   The cases below hold the workflow to that shape, and hold the check to working on it:
#   same verdict and same words as on a full copy, and a refusal, never a pass, when a
#   file cannot be fetched.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUT="${SUT:-$KIT/scripts/check-deleted-tests.sh}"
WORKFLOW="${WORKFLOW:-$KIT/.github/workflows/deleted-tests.yml}"
[ -f "$SUT" ] || { echo "missing $SUT"; exit 2; }
[ -f "$WORKFLOW" ] || { echo "missing $WORKFLOW"; exit 2; }

# Inherited from a git hook, GIT_* aims every `git` below at the real repo. Drop them all.
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@test.local
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@test.local
export GIT_CONFIG_NOSYSTEM=1 HOME="${TMPDIR:-/tmp}/dtsf-home-$$"
unset HARNESS_CFG_PATH
export HARNESS_TEST_PATTERNS='*.test.ts *.test.tsx'
mkdir -p "$HOME"

SB="${TMPDIR:-/tmp}/dtsf-fixture-$$"
mkdir -p "$SB"
on_exit_keep_status 'rm -rf "$SB" "$HOME"'
fail=0
ok()  { echo "  ok   — $1"; }
bad() { echo "  FAIL — $1"; fail=1; }

# ── the workflow's shape ────────────────────────────────────────────────────────────
# The step that checks out the pull request's merge commit, up to the next step.
STEP=$(awk '/^      - name: /{on=0} /^      - name: Check out the pull request.s merge commit$/{on=1} on' "$WORKFLOW")
with() { printf '%s\n' "$STEP" | sed -n "s/^          $1: *//p"; }
echo "the workflow"
[ -n "$STEP" ] && ok "has the merge-commit checkout step" || bad "no step named Check out the pull request's merge commit"
[ "$(with fetch-depth)" = 2 ] && ok "fetches two commits deep" || bad "fetch-depth is '$(with fetch-depth)', want 2"
[ "$(with sparse-checkout)" = .claude/harness.json ] \
  && ok "checks out only the config file the check reads from disk" \
  || bad "sparse-checkout is '$(with sparse-checkout)', want the config file alone: without it every file is downloaded"
[ "$(with sparse-checkout-cone-mode)" = false ] \
  && ok "names that file as a pattern, not a folder" \
  || bad "sparse-checkout-cone-mode is '$(with sparse-checkout-cone-mode)', want false: cone mode takes folders only"
[ -z "$(with filter)" ] && ok "leaves the filter to the sparse checkout, which fetches no file contents" \
  || bad "filter is set to '$(with filter)': it replaces the no-contents filter a sparse checkout brings"
EMPTY_AT=$(grep -nE '^        run: rm -rf repo kit$' "$WORKFLOW" | head -1 | cut -d: -f1)
STEP_AT=$(grep -nE "^      - name: Check out the pull request.s merge commit$" "$WORKFLOW" | head -1 | cut -d: -f1)
[ -n "$EMPTY_AT" ] && [ -n "$STEP_AT" ] && [ "$EMPTY_AT" -lt "$STEP_AT" ] && ok "still starts from an empty folder, before the checkout" \
  || bad "the empty-folder start is gone or runs after the checkout: a copy left by another job is reused"
[ "$(with persist-credentials)" != false ] && ok "keeps the sign-in for the fetches the check makes later" \
  || bad "persist-credentials is false: every file the check opens later is fetched with no sign-in"
grep -qE '^    timeout-minutes: [0-9]+$' "$WORKFLOW" && ok "gives the job a time limit, so a fetch that hangs cannot hold a runner" \
  || bad "the job has no timeout-minutes: a fetch that hangs holds the runner for hours"

# ── the check on such a copy ────────────────────────────────────────────────────────
# A project: two test files and a file that is not a test. It keeps no config file, as
# the kit itself does not, so the sparse checkout puts nothing on disk. A branch deletes
# one test file and moves the other; the merge commit is what a pull request's merge ref is.
origin() {
  O="$SB/origin"; rm -rf "$O"; mkdir -p "$O/src"
  git -C "$O" -c init.defaultBranch=main init -q
  cat > "$O/src/desk.test.ts" <<'TS'
describe('desk', () => {
  it('opens the desk', () => {});
  it('a writer can post for a teammate', () => {
    expect(post({ createdForId: 'mate' })).toBe(true);
  });
});
TS
  printf "it('lists messages', () => {});\nit('marks one read', () => {});\n" > "$O/src/inbox.test.tsx"
  printf "it('keeps the desk', () => {});\n" > "$O/src/keep.test.ts"
  printf 'export const desk = 1\n' > "$O/src/desk.ts"
  git -C "$O" add -A && git -C "$O" commit -qm trunk
  git -C "$O" checkout -q -b work
  git -C "$O" rm -q src/desk.test.ts
  git -C "$O" mv src/inbox.test.tsx src/mail.test.tsx
  printf 'export const desk = 2\n' > "$O/src/desk.ts"
  git -C "$O" add -A && git -C "$O" commit -qm "the branch"
  git -C "$O" checkout -q main
  printf 'trunk moved on\n' > "$O/notes.md"; git -C "$O" add -A && git -C "$O" commit -qm "trunk moves on"
  git -C "$O" merge -q --no-ff -m "merge the pull request" work
  MERGE=$(git -C "$O" rev-parse HEAD)
  git -C "$O" config uploadpack.allowFilter true
  git -C "$O" config uploadpack.allowAnySHA1InWant true
}
# What actions/checkout does: an empty folder, a fetch of the one commit two deep, then a checkout.
# small is the fetch a sparse checkout makes: no file contents, one file on disk.
copy() { # <name> <small|full>
  C="$SB/$1"; rm -rf "$C"; mkdir -p "$C"
  git -C "$C" -c init.defaultBranch=main init -q
  git -C "$C" remote add origin "file://$O"
  if [ "$2" = small ]; then
    git -C "$C" fetch -q --no-tags --filter=blob:none --depth=2 origin "+$MERGE:refs/remotes/origin/merge" || bad "fixture: the small fetch failed"
    git -C "$C" sparse-checkout set --no-cone "$(with sparse-checkout)" || bad "fixture: sparse-checkout set failed"
  else
    git -C "$C" fetch -q --no-tags --depth=2 origin "+$MERGE:refs/remotes/origin/merge" || bad "fixture: the full fetch failed"
  fi
  git -C "$C" checkout -q --force --detach refs/remotes/origin/merge || bad "fixture: checkout failed in $1"
}
missing() { git -C "$1" rev-list --objects --missing=print HEAD 2>/dev/null | grep -c '^?'; }
check() { # <copy dir> <body file>
  OUT=$(bash "$SUT" --repo "$1" --base 'HEAD^1' --head HEAD --body-file "$2" 2>&1); RC=$?
  OUT=${OUT//$1/<repo>}
}

origin
printf 'A change.\n' > "$SB/silent.md"
cat > "$SB/accounted.md" <<'MD'
A change.

## Deleted tests
- `src/desk.test.ts` → removed on purpose: the desk is gone
MD

echo
echo "a copy with no file contents"
copy full full
copy small small
[ "$(missing "$SB/full")" -eq 0 ] || bad "fixture: the full copy is missing objects"
[ "$(missing "$SB/small")" -gt 0 ] && ok "holds no file contents until one is opened ($(missing "$SB/small") left unfetched)" \
  || bad "the small copy holds every file: the fetch is not small"
[ ! -e "$SB/small/src" ] && ok "and puts no source file on disk" || bad "src/ was checked out: the checkout is not sparse"

check "$SB/full" "$SB/silent.md";  FULL_RC=$RC; FULL_OUT=$OUT
check "$SB/small" "$SB/silent.md"
[ "$FULL_RC" -eq 1 ] || bad "fixture: the full copy should fail a body that accounts for nothing (rc $FULL_RC)"
[ "$RC" -eq "$FULL_RC" ] && ok "fails a deleted test nobody accounted for, as a full copy does" \
  || { bad "rc $RC on the small copy, $FULL_RC on the full one"; printf '%s\n' "$OUT" | sed 's/^/        /'; }
[ "$OUT" = "$FULL_OUT" ] && ok "in the same words" \
  || { bad "the two copies answer differently"; diff <(printf '%s\n' "$FULL_OUT") <(printf '%s\n' "$OUT") | sed 's/^/        /'; }
printf '%s' "$OUT" | grep -q 'src/desk.test.ts' && ok "naming the deleted file" || bad "the deleted file is not named"
printf '%s' "$OUT" | grep -q 'src/mail.test.tsx' && bad "a moved test file read as a deletion" || ok "and a moved test file is not a deletion"

copy full full
copy small small
check "$SB/full" "$SB/accounted.md";  FULL_RC=$RC; FULL_OUT=$OUT
check "$SB/small" "$SB/accounted.md"
[ "$FULL_RC" -eq 0 ] || bad "fixture: the full copy should pass an accounted deletion (rc $FULL_RC)"
[ "$RC" -eq "$FULL_RC" ] && [ "$OUT" = "$FULL_OUT" ] && ok "passes an accounted deletion, as a full copy does" \
  || { bad "accounted: rc $RC against $FULL_RC, or different words"; diff <(printf '%s\n' "$FULL_OUT") <(printf '%s\n' "$OUT") | sed 's/^/        /'; }

printf 'A change.\n\n## Deleted tests\n- `src/desk.test.ts` → covered by `src/keep.test.ts`\n' > "$SB/covered.md"
copy full full
copy small small
check "$SB/full" "$SB/covered.md";  FULL_RC=$RC; FULL_OUT=$OUT
check "$SB/small" "$SB/covered.md"
[ "$FULL_RC" -eq 0 ] || bad "fixture: the full copy should pass a deletion covered by a live test (rc $FULL_RC)"
[ "$RC" -eq "$FULL_RC" ] && [ "$OUT" = "$FULL_OUT" ] && ok "passes a deletion covered by a test the change does not touch, fetching it" \
  || { bad "covered: rc $RC against $FULL_RC, or different words"; diff <(printf '%s\n' "$FULL_OUT") <(printf '%s\n' "$OUT") | sed 's/^/        /'; }

echo
echo "a file that cannot be fetched"
copy small small
mv "$O" "$O.gone"
check "$SB/small" "$SB/accounted.md"
mv "$O.gone" "$O"
[ "$RC" -eq 2 ] && ok "refuses: an unread file is never an empty one" \
  || { bad "rc $RC with the remote gone, want 2 (a refusal)"; printf '%s\n' "$OUT" | sed 's/^/        /'; }
printf '%s' "$OUT" | grep -q 'could not read' && ok "saying what it could not read" \
  || { bad "the refusal does not say what could not be read"; printf '%s\n' "$OUT" | sed 's/^/        /'; }
printf '%s' "$OUT" | grep -q 'test files deleted or losing cases' && bad "a refusal still reported a count" || ok "and reports no count"

# The remote goes after the change's own files are in hand: only the cover is left unfetched.
copy small small
check "$SB/small" "$SB/silent.md"
mv "$O" "$O.gone"
check "$SB/small" "$SB/covered.md"
mv "$O.gone" "$O"
[ "$RC" -eq 2 ] && ok "refuses when the test named as the cover cannot be fetched" \
  || { bad "rc $RC with the cover unfetched, want 2 (a refusal)"; printf '%s\n' "$OUT" | sed 's/^/        /'; }
printf '%s' "$OUT" | grep -q 'does not exist at head' && bad "and calls a file it could not fetch one that does not exist" \
  || ok "and never calls it a file that does not exist"

echo
[ "$fail" -eq 0 ] && echo "check-deleted-tests-small-fetch: all cases pass" || echo "check-deleted-tests-small-fetch: FAILURES above"
suite_end "$fail"
