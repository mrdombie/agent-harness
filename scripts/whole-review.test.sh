#!/usr/bin/env bash
# whole-review.test.sh — the whole-system architecture review is owed by rule and started
# by the coordinator: on an open release PR with no review recorded, after a watched path
# changes on the integration branch, never when switched off, never twice for one PR or
# one commit, never while a run is in flight. The run never merges or closes a PR, and
# holds the release only on a Critical.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
WR="$HERE/whole-review.sh"
D="$STATE/swarm/whole-review"
export WHOLE_REVIEW_PRS_MAX_AGE=0 WHOLE_REVIEW_ROOM=1

# A real integration branch on a real origin, so "what changed since" is git's answer.
git -C "$REPO" config user.email t@t; git -C "$REPO" config user.name t
git -C "$REPO" checkout -q -b develop
mkdir -p "$REPO/docs/architecture" "$REPO/.claude/skills/architecture/review"
echo layers > "$REPO/docs/architecture/runtime.md"
echo brief > "$REPO/.claude/skills/architecture/review/BRIEF.md"
echo areas > "$REPO/.claude/skills/architecture/review/AREAS.md"
cp "$HARNESS_CFG_PATH" "$FIX/harness.base.json"
git -C "$REPO" add -A; git -C "$REPO" commit -qm base
git init -q --bare "$FIX/origin.git"; git -C "$REPO" remote add origin "$FIX/origin.git"
git -C "$REPO" push -q origin develop

commit_file() { # <path> <text> — a commit on develop, pushed
  mkdir -p "$(dirname "$REPO/$1")"; printf '%s\n' "$2" >> "$REPO/$1"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "$1"
  git -C "$REPO" push -q origin develop; git -C "$REPO" rev-parse HEAD
}
config() { # <wholeReview json> — a config of the case's own, as cap-exempt.test.sh does
  jq --argjson w "$1" '.architecture = {skill: "architecture", wholeReview: $w}' "$FIX/harness.base.json" > "$FIX/cfg.json"
  export HARNESS_CFG_PATH="$FIX/cfg.json"
}
release_pr() { # <n> <head> [base]
  jq -n --argjson n "$1" --arg h "$2" --arg b "${3:-uat}" \
    '[{number:$n, headRefName:"develop", headRefOid:$h, baseRefName:$b, isDraft:false, labels:[]}]' > "$FIX/gh/prs-all.json"
}
fresh() {
  rm -rf "$D"; : > "$GH_LOG"; printf '[]\n' > "$FIX/gh/prs-all.json"; rm -f "$STATE/swarm/prs.json"
  : > "$FIX/detach.log"
}
cat > "$BIN/detach" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/detach.log"
SH
chmod +x "$BIN/detach"
export WHOLE_REVIEW_DETACH="$BIN/detach"
started() { grep -c . "$FIX/detach.log" 2>/dev/null || true; }

suite_case "switched off: nothing is owed and nothing starts"
fresh
config '{"enabled": false, "releaseBranches": ["uat"], "watch": ["docs/architecture/runtime.md"]}'
release_pr 900 "$(git -C "$REPO" rev-parse HEAD)"
want "off: nothing due"                    "" "$(bash "$WR" due)"
out=$(bash "$WR" sweep)
want_in "off: the sweep says so"           "off" "$out"
want "off: no run started"                 "0" "$(started)"

suite_case "an open release PR with no review recorded owes one, and starts it"
fresh
config '{"enabled": true, "releaseBranches": ["uat", "live"], "watch": []}'
H=$(git -C "$REPO" rev-parse HEAD)
release_pr 901 "$H"
want "release PR: owed"                    "release	$H	901" "$(bash "$WR" due)"
out=$(bash "$WR" sweep)
want "release PR: one run started"         "1" "$(started)"
want_in "it runs the review for that PR"   "run release $H 901" "$(cat "$FIX/detach.log")"
want_in "the sweep says it started"        "started .release" "$out"

suite_case "a PR into another branch owes nothing"
fresh
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
release_pr 902 "$(git -C "$REPO" rev-parse HEAD)" develop
want "non-release PR: nothing due"         "" "$(bash "$WR" due)"

suite_case "a review recorded for the PR or for its commit is not owed again"
fresh
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
H=$(git -C "$REPO" rev-parse HEAD)
mkdir -p "$D"; printf '%s\t2026-12-10\tr.md\trelease\t903\t2\t0\n' "oldsha" > "$D/runs.tsv"
release_pr 903 "$H"
want "recorded for the PR: nothing due"    "" "$(bash "$WR" due)"
printf '%s\t2026-12-10\tr.md\trelease\t800\t2\t0\n' "$H" > "$D/runs.tsv"
release_pr 904 "$H"
want "recorded for the commit: nothing due" "" "$(bash "$WR" due)"
bash "$WR" sweep >/dev/null
want "recorded: nothing started"           "0" "$(started)"

suite_case "a watched path: a baseline first, then a change to it owes a review"
fresh
config '{"enabled": true, "releaseBranches": [], "watch": ["docs/architecture/runtime.md"]}'
T=$(git -C "$REPO" rev-parse HEAD)
want "no record yet: a baseline is due"    "baseline	$T	-" "$(bash "$WR" due)"
out=$(bash "$WR" sweep)
want_in "the baseline is recorded"         "baseline recorded" "$out"
want "the baseline starts no run"          "0" "$(started)"
want "nothing due at the baseline"         "" "$(bash "$WR" due)"
commit_file apps/other.ts "x" >/dev/null
want "an unwatched change owes nothing"    "" "$(bash "$WR" due)"
T2=$(commit_file docs/architecture/runtime.md "a new layer")
want "a watched change owes a review"      "watch	$T2	-" "$(bash "$WR" due)"
bash "$WR" sweep >/dev/null
want "the watched change starts one run"   "1" "$(started)"

suite_case "a second tick while a run is in flight starts nothing"
fresh
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
release_pr 905 "$(git -C "$REPO" rev-parse HEAD)"
mkdir -p "$D"; sleep 300 & live=$!
printf '%s release abc 905 %s\n' "$live" "$(date +%s)" > "$D/run.pid"
out=$(bash "$WR" sweep)
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
want "in flight: nothing started"          "0" "$(started)"
want_in "in flight: it says so"            "in flight" "$out"

suite_case "no machine room: owed, but nothing starts"
fresh
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
release_pr 906 "$(git -C "$REPO" rev-parse HEAD)"
out=$(WHOLE_REVIEW_ROOM=0 bash "$WR" sweep)
want "no room: nothing started"            "0" "$(started)"
want_in "no room: it says it waits"        "waiting for machine room" "$out"

cat > "$BIN/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
printf 'ARGV %s\n' "$*" >> "$FIX/claude.log"
cat "$FIX/claude.answer"
SH
chmod +x "$BIN/claude"
export WHOLE_REVIEW_CLAUDE="$BIN/claude"

suite_case "a run with no Critical comments on the release PR and holds nothing"
fresh; : > "$FIX/claude.log"
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
H=$(git -C "$REPO" rev-parse HEAD)
printf 'readers done\nREDESIGNS: 3\nCRITICALS: 0\nREPORT: x\n' > "$FIX/claude.answer"
WHOLE_REVIEW_NO_FETCH=1 bash "$WR" run release "$H" 907 >/dev/null 2>&1
want "the run asked the model once"        "1" "$(grep -c ^ARGV "$FIX/claude.log")"
want "the run is recorded for the PR"      "1" "$(awk -F'\t' '$5 == 907 && $6 == 3 && $7 == 0' "$D/runs.tsv" | grep -c .)"
want "one comment on the release PR"       "1" "$(grep -c '^pr comment 907' "$GH_LOG")"
want_in "the comment gives the counts"     "3 redesign.s. filed, 0 Critical.s." "$(cat "$GH_LOG")"
want "no hold without a Critical"          "0" "$(grep -c -- '--add-label' "$GH_LOG")"
want "never merges"                        "0" "$(grep -cE '^pr (merge|close)' "$GH_LOG")"
want "the review's checkout is removed"    "0" "$(git -C "$REPO" worktree list | grep -c run-)"
want "recorded: not owed again"            "" "$(release_pr 907 "$H"; bash "$WR" due)"

suite_case "a run with a Critical holds the release PR for the owner"
fresh; : > "$FIX/claude.log"
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
H=$(git -C "$REPO" rev-parse HEAD)
printf 'REDESIGNS: 5\nCRITICALS: 2\n' > "$FIX/claude.answer"
WHOLE_REVIEW_NO_FETCH=1 bash "$WR" run release "$H" 908 >/dev/null 2>&1
want "a Critical adds the hold"            "1" "$(grep -c 'pr edit 908 .*--add-label needs:human-approval' "$GH_LOG")"
want_in "the comment says it is held"      "held for the owner" "$(cat "$GH_LOG")"
want "still never merges or closes"        "0" "$(grep -cE '^pr (merge|close)' "$GH_LOG")"

suite_case "an answer with no counts records nothing and posts nothing"
fresh; : > "$FIX/claude.log"
config '{"enabled": true, "releaseBranches": ["uat"], "watch": []}'
H=$(git -C "$REPO" rev-parse HEAD)
printf 'I looked around.\n' > "$FIX/claude.answer"
WHOLE_REVIEW_NO_FETCH=1 bash "$WR" run release "$H" 909 >/dev/null 2>&1
want "no counts: nothing recorded"         "0" "$(grep -c . "$D/runs.tsv" 2>/dev/null || echo 0)"
want "no counts: no comment"               "0" "$(grep -c '^pr comment' "$GH_LOG")"
want "no counts: the try is counted"       "1" "$(grep -c '^pr:909' "$D/tried.tsv" 2>/dev/null || echo 0)"

suite_end "$FAILED"
