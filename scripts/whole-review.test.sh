#!/usr/bin/env bash
# whole-review.test.sh — the whole-system architecture review is owed by rule and started
# by the coordinator. A release is a branch move: once per release cycle, when the release
# branch has moved since the last release review's mark and the candidate branch is ahead
# of it, the candidate's tip is reviewed. Also after a watched path changes on the
# integration branch. Never when switched off, never twice in one cycle or for one commit,
# never while a run is in flight. A confirmed Critical reaches the owner.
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

# Real branches on a real origin: develop, uat (the candidate) and live (the release).
git -C "$REPO" config user.email t@t; git -C "$REPO" config user.name t
git -C "$REPO" checkout -q -b develop
mkdir -p "$REPO/docs/architecture" "$REPO/.claude/skills/architecture/review"
echo layers > "$REPO/docs/architecture/runtime.md"
echo brief > "$REPO/.claude/skills/architecture/review/BRIEF.md"
echo areas > "$REPO/.claude/skills/architecture/review/AREAS.md"
cp "$HARNESS_CFG_PATH" "$FIX/harness.base.json"
git -C "$REPO" add -A; git -C "$REPO" commit -qm base
git init -q --bare "$FIX/origin.git"; git -C "$REPO" remote add origin "$FIX/origin.git"
git -C "$REPO" push -q origin develop develop:uat develop:live

commit_file() { # <path> <text> — a commit on develop, pushed; prints its sha
  mkdir -p "$(dirname "$REPO/$1")"; printf '%s\n' "$2" >> "$REPO/$1"
  git -C "$REPO" add -A; git -C "$REPO" commit -qm "$1"
  git -C "$REPO" push -q origin develop; git -C "$REPO" rev-parse HEAD
}
move() { git -C "$REPO" push -q -f origin "$2:refs/heads/$1"; } # <branch> <sha> — a branch move
sha() { git -C "$REPO" rev-parse "origin/$1" 2>/dev/null || { git -C "$REPO" fetch -q origin; git -C "$REPO" rev-parse "origin/$1"; }; }
config() { # <wholeReview json> — a config of the case's own, as cap-exempt.test.sh does
  jq --argjson w "$1" '.architecture = {skill: "architecture", wholeReview: $w}' "$FIX/harness.base.json" > "$FIX/cfg.json"
  export HARNESS_CFG_PATH="$FIX/cfg.json"
}
REL='{"enabled": true, "releaseBranch": "live", "candidateBranch": "uat", "reportIssue": "#77", "watch": []}'
fresh() { rm -rf "$D"; : > "$GH_LOG"; : > "$FIX/detach.log"; }
cat > "$BIN/detach" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/detach.log"
SH
chmod +x "$BIN/detach"
export WHOLE_REVIEW_DETACH="$BIN/detach"
started() { grep -c . "$FIX/detach.log" 2>/dev/null || true; }
record_release() { # <commit> <mark> — what a finished release run writes
  mkdir -p "$D"; printf '%s\t2026-12-10\tr.md\trelease\t%s\t2\t0\n' "$1" "$2" >> "$D/runs.tsv"
}

suite_case "switched off: nothing is owed and nothing starts"
fresh
config '{"enabled": false, "releaseBranch": "live", "candidateBranch": "uat", "watch": ["docs/architecture/runtime.md"]}'
C1=$(commit_file apps/a.ts one); move uat "$C1"
want "off: nothing due"                    "" "$(bash "$WR" due)"
out=$(bash "$WR" sweep)
want_in "off: the sweep says so"           "off" "$out"
want "off: no run started"                 "0" "$(started)"

suite_case "the candidate is ahead of the release branch and no review yet: owed, and started"
fresh
config "$REL"
L=$(sha live); C=$(sha uat)
want "owed: the candidate's tip, marked with the release sha" "release	$C	$L" "$(bash "$WR" due)"
out=$(bash "$WR" sweep)
want "one run started"                     "1" "$(started)"
want_in "it reviews the candidate's tip"   "run release $C $L" "$(cat "$FIX/detach.log")"

suite_case "not owed twice in one cycle"
fresh
config "$REL"
L=$(sha live); C=$(sha uat)
record_release "$C" "$L"
C2=$(commit_file apps/b.ts two); move uat "$C2"
want "the candidate moved, the release did not: nothing due" "" "$(bash "$WR" due)"
bash "$WR" sweep >/dev/null
want "nothing started"                     "0" "$(started)"

suite_case "not owed when the candidate equals the release branch"
fresh
config "$REL"
move live "$(sha uat)"
want "nothing waiting to go out: nothing due" "" "$(bash "$WR" due)"

suite_case "owed again after the next release"
fresh
config "$REL"
L1=$(sha live); record_release "$(sha uat)" "$L1"
C3a=$(commit_file apps/c.ts three); C3=$(commit_file apps/c2.ts three-b); move uat "$C3"
want "same cycle: nothing due"             "" "$(bash "$WR" due)"
move live "$C3a"                                   # the owner releases part of it
L2=$(sha live)
want "the release moved and uat is ahead: owed" "release	$C3	$L2" "$(bash "$WR" due)"

suite_case "a watched path: a baseline first, then a change to it owes a review"
fresh
config '{"enabled": true, "watch": ["docs/architecture/runtime.md"]}'
T=$(sha develop)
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
config "$REL"
C4=$(commit_file apps/d.ts four); move uat "$C4"
mkdir -p "$D"; sleep 300 & live=$!
printf '%s release abc def %s\n' "$live" "$(date +%s)" > "$D/run.pid"
out=$(bash "$WR" sweep)
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
want "in flight: nothing started"          "0" "$(started)"
want_in "in flight: it says so"            "in flight" "$out"

suite_case "no machine room: owed, but nothing starts"
fresh
config "$REL"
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
cat > "$BIN/ping" <<'SH'
#!/usr/bin/env bash
echo "$1" >> "$FIX/ping.log"
SH
chmod +x "$BIN/ping"
export WHOLE_REVIEW_CLAUDE="$BIN/claude" COORDINATOR_NOTIFY_CMD="$BIN/ping"
NEEDS="$STATE/coordinator/needs-you.md"

suite_case "a run with no Critical reports on the issue and tells the owner nothing"
fresh; : > "$FIX/claude.log"; rm -f "$NEEDS"
config "$REL"
L=$(sha live); C=$(sha uat)
printf 'readers done\nREDESIGNS: 3\nCRITICALS: 0\nREPORT: x\n' > "$FIX/claude.answer"
COORDINATOR_SHADOW=0 WHOLE_REVIEW_NO_FETCH=1 bash "$WR" run release "$C" "$L" >/dev/null 2>&1
want "the run asked the model once"        "1" "$(grep -c ^ARGV "$FIX/claude.log")"
want "recorded with the release mark"      "1" "$(awk -F'\t' -v c="$C" -v m="$L" '$1 == c && $4 == "release" && $5 == m && $6 == 3 && $7 == 0' "$D/runs.tsv" | grep -c .)"
want "one comment on the report issue"     "1" "$(grep -c '^issue comment 77 ' "$GH_LOG")"
want_in "the comment gives the counts"     "3 redesign.s. filed, 0 Critical.s." "$(cat "$GH_LOG")"
want "no Critical line"                    "0" "$(grep -c 'CRITICAL:' "$GH_LOG")"
want "no owner notice"                     "0" "$(grep -c arch-critical "$NEEDS" 2>/dev/null || echo 0)"
want "never merges or closes anything"     "0" "$(grep -cE '^pr (merge|close)|^issue close' "$GH_LOG")"
want "the review's checkout is removed"    "0" "$(git -C "$REPO" worktree list | grep -c run-)"
want "this cycle is not owed again"        "" "$(bash "$WR" due)"

suite_case "a confirmed Critical is marked on the issue and reaches the owner"
fresh; : > "$FIX/claude.log"; rm -f "$NEEDS"
config "$REL"
C5=$(commit_file apps/e.ts five); move uat "$C5"; L=$(sha live)
printf 'REDESIGNS: 5\nCRITICALS: 2\n' > "$FIX/claude.answer"
COORDINATOR_SHADOW=0 WHOLE_REVIEW_NO_FETCH=1 bash "$WR" run release "$C5" "$L" >/dev/null 2>&1
want_in "the comment carries the Critical line" "CRITICAL: 2 confirmed" "$(cat "$GH_LOG")"
want "the owner's list carries it"         "1" "$(grep -c "key:arch-critical:${C5:0:12}" "$NEEDS" 2>/dev/null || echo 0)"
want "the owner is pinged once"            "1" "$(grep -c 'Critical' "$FIX/ping.log" 2>/dev/null || echo 0)"
want "still never merges or closes"        "0" "$(grep -cE '^pr (merge|close)|^issue close' "$GH_LOG")"

suite_case "an answer with no counts records nothing and posts nothing"
fresh; : > "$FIX/claude.log"
config "$REL"
C6=$(commit_file apps/f.ts six); move uat "$C6"; L=$(sha live)
printf 'I looked around.\n' > "$FIX/claude.answer"
WHOLE_REVIEW_NO_FETCH=1 bash "$WR" run release "$C6" "$L" >/dev/null 2>&1
want "no counts: nothing recorded"         "0" "$(grep -c . "$D/runs.tsv" 2>/dev/null || echo 0)"
want "no counts: no comment"               "0" "$(grep -c '^issue comment' "$GH_LOG")"
want "no counts: the try is counted"       "1" "$(grep -c "^release:$L" "$D/tried.tsv" 2>/dev/null || echo 0)"

suite_end "$FAILED"
