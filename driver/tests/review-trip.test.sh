#!/usr/bin/env bash
# review-trip.test.sh — A RETURN TRIP'S REVIEW IS HANDED WHAT NO REVIEW HAS READ. A ticket
# that comes back to an open pull request (a red check, a clash, an answer) leaves its
# earlier pass's record set aside beside the new one, and that record says which commit a
# review read. The trip's review is handed the change since that commit, with the trunk the
# trip merged in left out; it was handed the whole pull request again (on the stored trips:
# 14 files where the trip changed 5), and most of what it raised was in files the trip never
# touched. Where the trip's own change cannot be told apart (no earlier review of this
# branch on this machine, or the trunk merge clashed), the whole change is reviewed and the
# run says why.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fix_real_briefs
. "$HERE/../steps/review.sh" || exit 1
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX/sf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX/pl"
chmod +x "$FIX/sf" "$FIX/pl"
export DRIVER_SCREEN_FINDINGS="$FIX/sf" DRIVER_POLISH_LIST="$FIX/pl" SWEEP_QUEUE="$FIX/sweep.jsonl"
jq '.release = {mergeFirst: true, done: false}' "$HARNESS_CFG_PATH" > "$FIX/mf-on.json"

# Each ticket's branch is cut from its own trunk commit, so one case moving the trunk is no
# other case's input.
first() { # <ticket> — the first pass: a branch whose change is a.sh, its head read by a review
  git -C "$REPO" worktree add -q "$FIX/t$1" -b "tkt-$1/work" develop
  printf 'a\n' > "$FIX/t$1/a.sh"; git -C "$FIX/t$1" add -A; git -C "$FIX/t$1" commit -qm "feat: a"
  fix_issue "$1" OPEN "status:claimed,P1"
}
head_of() { git -C "$FIX/t$1" rev-parse HEAD; }
# aside <ticket> <epoch> <reviewed head, or ""> — an earlier pass's record, as a fix run leaves it
aside() {
  mkdir -p "$(driver_state_dir "$1").set-aside-$2"
  jq -n --arg h "$3" '{ticket: "x", reviewed_head: $h, pushed_head: $h}' > "$(driver_state_dir "$1").set-aside-$2/state.json"
}
again() { driver_state_init "$1" --worktree "$FIX/t$1" --branch "tkt-$1/work"; }   # the trip's own record
commit() { printf '%s\n' "$2" > "$FIX/t$1/$2"; git -C "$FIX/t$1" add -A; git -C "$FIX/t$1" commit -qm "fix: $2"; }
trunk_moves() { printf '%s\n' "$2" > "$REPO/$1"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "trunk: $1"; }
answer() { jq -nc '{step: "review", skills: ["code-review"], status: "reviewed", round: 1, verdict: "SHIP", panel: {skill: "code-review", effort: "high"}, findings: []}'; }
# The reviewer's session, having opened whatever it was handed.
hunt() {
  local f="$FIX/ai/review.jsonl" a; a=$(answer); : > "$f"
  jq -nc '{type:"assistant", parent_tool_use_id:null, message:{content:[{type:"tool_use", id:"toolu_skill", name:"Skill", input:{skill:"code-review", args:"high"}}]}}' >> "$f"
  jq -nc '{type:"system", subtype:"task_started", task_id:"a1", tool_use_id:"toolu_skill", description:"/code-review", spawn_depth:1}' >> "$f"
  jq -nc '{type:"assistant", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_use", id:"toolu_diff", name:"Bash", input:{command:"git diff; cat a.sh b.sh c.sh d.sh trunk.sh"}}]}}' >> "$f"
  jq -nc '{type:"user", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_result", tool_use_id:"toolu_diff", content:"diff --git"}]}}' >> "$f"
  jq -nc --argjson a "$a" '{type:"assistant", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_use", id:"toolu_so", name:"StructuredOutput", input:$a}]}}' >> "$f"
  jq -nc '{type:"user", parent_tool_use_id:"toolu_skill", message:{content:[{type:"tool_result", tool_use_id:"toolu_so", content:"Structured output provided successfully"}]}}' >> "$f"
  jq -nc '{type:"user", parent_tool_use_id:null, message:{content:[{type:"tool_result", tool_use_id:"toolu_skill", content:"Skill \"code-review\" completed (forked execution).\n\nResult:\nSkill execution completed"}]}}' >> "$f"
  jq -nc '{type:"system", subtype:"task_notification", task_id:"a1", tool_use_id:"toolu_skill", status:"completed"}' >> "$f"
  jq -nc --arg r "$a" '{type:"result", subtype:"success", is_error:false, result:$r, structured_output:($r | fromjson)}' >> "$f"
}
# review <ticket> [kit] — run the step (from a copy of the kit when one is named); sets OUT and RC
review() {
  : > "$CLAUDE_LOG"; hunt; RC=0
  if [ -n "${2:-}" ]; then
    OUT=$(HARNESS_CFG="$FIX/mf-on.json" HARNESS_CFG_PATH="$FIX/mf-on.json" DRIVER_BRIEFS="$2/briefs" DRIVER_SCHEMAS="$2/briefs/schemas" DRIVER_VALIDATE="$2/briefs/validate.sh" \
      bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; . "$1/driver/driver-env.sh" && . "$1/driver/steps/review.sh" && driver_step_review "$2"' _ "$2" "$1" 2>&1) || RC=$?
  else
    OUT=$(HARNESS_CFG="$FIX/mf-on.json" HARNESS_CFG_PATH="$FIX/mf-on.json" driver_step_review "$1" 2>&1) || RC=$?
  fi
}
target() { cat "$(driver_state_dir "$1")/steps/review.facts/TARGET" 2>/dev/null; }
# The same, a commit's name read as "a-commit" so a case can say which kind of range it was.
kind() { target "$1" | sed -E 's/^[0-9a-f]{40,64}\.\.HEAD$/a-commit..HEAD/'; }
asked()  { tr '\n' ' ' < "$(driver_state_dir "$1")/steps/review.asked.txt" | sed 's/ $//'; }
# What the range the reviewer was handed really names, read by git and not from the driver's list.
range_files() { git -C "$FIX/t$1" diff --name-only "$(target "$1")" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
diff_fact() { cat "$(driver_state_dir "$1")/steps/review.facts/DIFF" 2>/dev/null; }

# ---- the cases, each run against a kit (the shipped one, or a planted copy) -----------
N=900
c_plain() { # a trip that changed b.sh and merged nothing
  N=$((N + 1)); first "$N"; aside "$N" 1700000001 "$(head_of "$N")"; again "$N"; commit "$N" b.sh
  review "$N" "${1:-}"; R="rc=$RC range=$(range_files "$N") asked=$(asked "$N")"
}
c_trunk() { # a trip that merged a moved trunk, then changed c.sh
  N=$((N + 1)); first "$N"; aside "$N" 1700000001 "$(head_of "$N")"; again "$N"
  trunk_moves "trunk-$N.sh" t; git -C "$FIX/t$N" merge -q --no-edit develop; commit "$N" c.sh
  review "$N" "${1:-}"; R="rc=$RC range=$(range_files "$N") asked=$(asked "$N")"
}
c_clash() { # a trip whose trunk merge clashed in a.sh and was resolved by hand
  N=$((N + 1)); first "$N"; aside "$N" 1700000001 "$(head_of "$N")"; again "$N"
  trunk_moves a.sh "the trunk's a"; git -C "$FIX/t$N" merge -q --no-edit develop >/dev/null 2>&1
  printf 'resolved\n' > "$FIX/t$N/a.sh"; git -C "$FIX/t$N" add -A; git -C "$FIX/t$N" commit -qm "merge: develop, a.sh by hand"
  review "$N" "${1:-}"; R="rc=$RC target=$(kind "$N")"
  git -C "$REPO" rm -q a.sh; git -C "$REPO" commit -qm "trunk: a.sh gone again"   # the next case's trunk has no a.sh
}
c_other() { # the earlier record's reviewed head is another branch's (a build made fresh since)
  N=$((N + 1)); first "$N"; git -C "$REPO" branch -q "old-$N" develop
  git -C "$REPO" worktree add -q "$FIX/o$N" "old-$N"; printf 'o\n' > "$FIX/o$N/o.sh"; git -C "$FIX/o$N" add -A; git -C "$FIX/o$N" commit -qm "feat: o"
  aside "$N" 1700000001 "$(git -C "$FIX/o$N" rev-parse HEAD)"; again "$N"; commit "$N" b.sh
  review "$N" "${1:-}"; R="rc=$RC target=$(kind "$N")"
}
c_older() { # the pass before this one was never reviewed; the one before it was
  N=$((N + 1)); first "$N"; aside "$N" 1700000001 "$(head_of "$N")"; commit "$N" b.sh; aside "$N" 1700000002 ""; again "$N"; commit "$N" d.sh
  review "$N" "${1:-}"; R="rc=$RC range=$(range_files "$N")"
}

echo "--- a first build is reviewed whole, as it always was ---"
first 801; again 801; review 801
want "it ships"                                        "0" "$RC"
want "the range is the change since it left the trunk" "develop...HEAD" "$(target 801)"
want "nothing is said about a trip"                    "" "$(printf '%s\n' "$OUT" | grep -E 'return trip|the whole change' || true)"

echo "--- a return trip is handed what changed since the last review ---"
c_plain
want "only the trip's file is in the range, and on the driver's list" "rc=0 range=b.sh asked=b.sh" "$R"
want_in "the run says it is a trip, and since which review"      "a return trip" "$OUT"
want_in "the reviewer is told the same"                          "A RETURN TRIP" "$(diff_fact "$N")"
want "the diff it is shown has the trip's file"                  "1" "$(diff_fact "$N" | grep -c '^diff --git a/b.sh')"
want "  and not the file a review already read"                  "0" "$(diff_fact "$N" | grep -c '^diff --git a/a.sh')"
want "this review's head is the next trip's start"               "$(head_of "$N")" "$(driver_state_get "$N" reviewed_head)"

echo "--- the trunk a trip merged in is not the trip's change ---"
c_trunk
want "the range names the trip's file, not the trunk's"          "rc=0 range=c.sh asked=c.sh" "$R"

echo "--- a clash with the trunk: the whole change, and the run says why ---"
c_clash
want "the range is the whole change"                             "rc=0 target=develop...HEAD" "$R"
want_in "  said, with the reason"                                "the whole change — the trunk merged in since the last review clashed" "$OUT"

echo "--- an earlier review of another branch is no review of this one ---"
c_other
want "the range is the whole change"                             "rc=0 target=develop...HEAD" "$R"
want_in "  said, with the reason"                                "the whole change — no earlier review on this machine read a commit this branch holds" "$OUT"

echo "--- a pass that was never reviewed is skipped for the one before it ---"
c_older
want "everything since the last review that was read"            "rc=0 range=b.sh d.sh" "$R"

echo "--- where the trunk cannot be read, nothing it brought in can be left out: the whole change ---"
c_notrunk() { # the base is asked for with no trunk that resolves
  N=$((N + 1)); first "$N"; aside "$N" 1700000001 "$(head_of "$N")"; again "$N"; commit "$N" b.sh
  R=$(bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; . "$1/driver/driver-env.sh" && . "$1/driver/steps/review.sh" && _driver_review_trip_base "$2" "$3" ""' _ "${1:-$ROOT}" "$N" "$FIX/t$N" 2>&1 | cut -d' ' -f1)
}
c_notrunk
want "the trip is reviewed whole"                                "whole" "$R"

echo "--- plants: each guard out of a copy of the kit, its case fails ---"
KIT="$FIX/kit"
kit_copy() { rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"; }
kit_copy
c_plain "$KIT"; want "the unplanted kit: a trip's own change"    "rc=0 range=b.sh asked=b.sh" "$R"
c_trunk "$KIT"; want "the unplanted kit: the trunk left out"     "rc=0 range=c.sh asked=c.sh" "$R"
c_clash "$KIT"; want "the unplanted kit: a clash is whole"       "rc=0 target=develop...HEAD" "$R"
c_other "$KIT"; want "the unplanted kit: another branch's review" "rc=0 target=develop...HEAD" "$R"
c_older "$KIT"; want "the unplanted kit: the last read review"   "rc=0 range=b.sh d.sh" "$R"
c_notrunk "$KIT"; want "the unplanted kit: no trunk, whole"      "whole" "$R"
# plant <label> <exact text> <replacement> <case> <the result the line prevents>
plant() {
  kit_copy
  python3 -I -c 'import sys; p, l, r = sys.argv[1], sys.argv[2], sys.argv[3]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, r, 1)); sys.exit(0 if n == 1 else 1)' "$KIT/driver/steps/review.sh" "$2" "$3" \
    || { want "plant landed: $1" "landed" "missed"; return; }
  "$4" "$KIT"; want "planted ($1): the case now fails" "$5" "$R"
}
plant "a trip is reviewed whole again" \
  '  trip=$(_driver_review_trip_base "$t" "$wt" "$trunk")' '  trip=""' \
  c_plain "rc=0 range=a.sh b.sh asked=a.sh b.sh"
plant "the trunk is not merged into the base" \
  '  if git -C "$wt" merge-base --is-ancestor "$tb" "$r" 2>/dev/null; then' '  if true; then' \
  c_trunk "rc=0 range=c.sh trunk-$((N + 1)).sh asked=c.sh trunk-$((N + 1)).sh"
plant "a clashed merge's tree is used as the base" \
  $'    1) echo "whole the trunk merged in since the last review clashed with what that review read, so the trip\'s own change cannot be told apart"; return 0 ;;' '    1) : ;;' \
  c_clash "rc=0 target=a-commit..HEAD"
plant "any earlier review counts, whatever branch it read" \
  '    [ -n "$c" ] && git -C "$wt" merge-base --is-ancestor "$c" HEAD 2>/dev/null && { r="$c"; break; }' \
  '    [ -n "$c" ] && { r="$c"; break; }' \
  c_other "rc=0 target=a-commit..HEAD"
plant "a trunk that cannot be read is taken as nothing merged" \
  '  [ -n "$tb" ] || { echo "whole $INTEGRATION_BRANCH cannot be read in this tree, so what it brought in since the last review cannot be left out"; return 0; }' \
  '  [ -n "$tb" ] || { echo "since $r $r"; return 0; }' \
  c_notrunk "since"
plant "the newest record is read even when it holds no review" \
  '  done < <(ls -d "$d".set-aside-* 2>/dev/null | sort -r)' '  done < <(ls -d "$d".set-aside-* 2>/dev/null | sort -r | head -1)' \
  c_older "rc=0 range=a.sh b.sh d.sh"

suite_end "$FAILED"
