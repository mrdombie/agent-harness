#!/usr/bin/env bash
# fix-all-in-change.test.sh — review.fixAllInChangeLabels: on a ticket wearing a listed label
# a Minor, as well as a Major, in a file the change touched is fixed in that change in every
# round and on every route, merge first or not. Any other ticket, and a project with no key,
# is as before: a later round's Minor is dropped. It stays bounded by review.maxRounds, and
# a finding the last fix round leaves open parks, never ships.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
mkdir -p "$FIX/tmp"; export TMPDIR="$FIX/tmp" HARNESS_RELEASE_FETCH_SECS=0 DRIVER_LOOKUP_RETRY_SEC=0
. "$HERE/../steps/review.sh" || exit 1
. "$HERE/../steps/fix.sh" || exit 1
. "$HERE/../steps/ship.sh" || exit 1
fix_brief review superpowers:requesting-code-review "Review round {{ROUND}}. The change: {{DIFF}} Renders: {{RENDERS}}"
fix_brief fix superpowers:receiving-code-review "Fix: {{BLOCKERS}} {{PM_ANSWERS}} {{DIFF}} {{ROUND}}"
export SWEEP_QUEUE="$FIX/sweep.jsonl"

# A project that names its screens is tiered, so a CI-only change is a tooling one.
BASE="$FIX/base.json"; jq '.design.surfacePaths = ["screens/**"]' "$HARNESS_CFG_PATH" > "$BASE"
KEY='.review.fixAllInChangeLabels = ["project:strict"]'; MF='.release = {mergeFirst: true, done: false}'
jq "$MF | $KEY" "$BASE" > "$FIX/mf-key.json"
jq "$KEY" "$BASE" > "$FIX/key.json"
jq "$MF" "$BASE" > "$FIX/mf-nokey.json"
jq "$MF | .review.fixAllInChangeLabels = []" "$BASE" > "$FIX/mf-empty.json"
with() { local c="$FIX/$1.json"; shift; HARNESS_CFG="$c" HARNESS_CFG_PATH="$c" "$@"; }
S="status:claimed,P1,project:strict"; U="status:claimed,P1"
st() { printf '%s/steps' "$(driver_state_dir "$1")"; }
deferred() { jq -r '"\(.id):\(.list)"' "$(st "$1")/review.deferred.jsonl" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }

FIRST='{"verdict":"BLOCKED","findings":[{"id":"m1","file":"a.sh","line":1,"grade":"major","summary":"the retry announces early","reason":"r","fix":"f"}]}'
# The later round: a Minor and a Nit in a file the change touched, a Minor in one it did not.
LATER='{"verdict":"BLOCKED","findings":[
  {"id":"own","file":"z.sh","line":1,"grade":"minor","summary":"the guard misses an empty name","reason":"r","fix":"f"},
  {"id":"old","file":"lib/other.sh","line":2,"grade":"minor","summary":"an old label is vague","reason":"r","fix":"f"},
  {"id":"nit","file":"z.sh","line":2,"grade":"nit","summary":"taste","reason":"r","fix":"f"}]}'
tree() { # <ticket> <labels> [file] — a branch whose change touches that one file (a.sh)
  local f="${3:-a.sh}"
  git -C "$REPO" worktree add -q "$FIX/t$1" -b "tkt-$1/work" develop
  mkdir -p "$(dirname "$FIX/t$1/$f")"; printf 'a\n' > "$FIX/t$1/$f"
  git -C "$FIX/t$1" add -A; git -C "$FIX/t$1" commit -qm "feat: a"
  driver_state_init "$1" --worktree "$FIX/t$1" --branch "tkt-$1/work"; fix_issue "$1" OPEN "$2"
}
later() { # <ticket> <config> <labels> — round 1 blocks, its fix adds z.sh, round 2 answers $LATER; R
  tree "$1" "$3"
  fix_ai review "$FIRST" superpowers:requesting-code-review; with "$2" driver_step_review "$1" >/dev/null 2>&1
  printf 'z\n' > "$FIX/t$1/z.sh"; git -C "$FIX/t$1" add -A; git -C "$FIX/t$1" commit -qm "fix: z"; driver_state_bump "$1" fix
  fix_ai review "$LATER" superpowers:requesting-code-review
  local rc=0; OUT=$(with "$2" driver_step_review "$1" 2>&1) || rc=$?
  R="rc=$rc $(jq -r .verdict "$(st "$1")/review.json") same=$(jq -r '[.findings[] | select(.sameChange == true) | .id] | join(",")' "$(st "$1")/review.json") deferred=$(deferred "$1")"
}
STRICT="rc=30 BLOCKED same=own deferred=old:sweep"
ASBEFORE="rc=0 SHIP same= deferred=own:dropped old:sweep"

if suite_case "labelled, a later round: an own-file Minor blocks and is not deferred; the untouched file's goes to the sweep"; then
  later 801 mf-key "$S"
  want "labelled, merge first: the own-file Minor is fixed here" "$STRICT" "$R"
  want "  the Nit neither blocks nor is noted"  "nit" "$(jq -r '[.findings[] | select(.grade == "nit" and (.sameChange // false) == false) | .id] | join(",")' "$(st 801)/review.json")"
  want_in "  the count of what blocks is one"   'review round 2 of 2: 1 blocking' "$OUT"
  # The reviewer raises only harm on the contract's closed list and does not grade, so it is
  # told nothing about which grades block: what a labelled ticket holds is decided here, on
  # the driver's side, from the answer.
  want_not_in "  the reviewer is told nothing about grades" 'every major and minor' "$(tr '\n' ' ' < "$FIX/claude-stdin-review.txt")"
  later 802 key "$S"
  want "labelled, merge first off: the same"    "$STRICT" "$R"
fi

if suite_case "unlabelled, no key, an empty key: exactly as before"; then
  later 811 mf-key "$U";    want "unlabelled, merge first: dropped and noted"     "$ASBEFORE" "$R"
  want_not_in "  the reviewer is told nothing new" 'on this ticket every' "$(tr '\n' ' ' < "$FIX/claude-stdin-review.txt")"
  later 812 key "$U";       want "unlabelled, merge first off: dropped and noted" "$ASBEFORE" "$R"
  later 813 mf-nokey "$S";  want "the key absent: dropped and noted"              "$ASBEFORE" "$R"
  later 814 mf-empty "$S";  want "the key empty: dropped and noted"               "$ASBEFORE" "$R"
fi

if suite_case "the tooling and the quick route, graded as a later round from the start"; then
  one() { # <ticket> <labels> <file> [route] — one review answering a Minor in that file; R
    tree "$1" "$2" "$3"; [ -z "${4:-}" ] || driver_state_set "$1" route "$4"
    fix_ai review "$(jq -nc --arg f "$3" '{verdict:"BLOCKED", findings:[{id:"own", file:$f, line:1, grade:"minor", summary:"s", reason:"r", fix:"f"}]}')" superpowers:requesting-code-review
    local rc=0; with mf-key driver_step_review "$1" >/dev/null 2>&1 || rc=$?
    R="rc=$rc $(jq -r .verdict "$(st "$1")/review.json") deferred=$(deferred "$1")"
  }
  one 821 "$S" .github/workflows/x.yml;       want "tooling, labelled: blocks"    "rc=30 BLOCKED deferred=" "$R"
  one 822 "$U" .github/workflows/x.yml;       want "tooling, unlabelled: dropped" "rc=0 SHIP deferred=own:dropped" "$R"
  one 823 "$S" a.sh quick;                    want "quick, labelled: blocks"      "rc=30 BLOCKED deferred=" "$R"
  one 824 "$U" a.sh quick;                    want "quick, unlabelled: dropped"   "rc=0 SHIP deferred=own:dropped" "$R"
fi

if suite_case "labels that cannot be read count as worn"; then
  fix_issue 831 OPEN "$U"; rc=0; with mf-key driver_fix_all_in_change 831 || rc=$?
  want "read, and not worn"                     "1" "$rc"
  rm -f "$FIX/gh/issue-831.json"; rc=0; with mf-key driver_fix_all_in_change 831 2>"$FIX/err" >/dev/null || rc=$?
  want "unreadable: held"                       "0" "$rc"
  rc=0; : > "$GH_LOG"; with mf-nokey driver_fix_all_in_change 831 || rc=$?
  want "no key: off, with no GitHub read"       "1 0" "$rc $(grep -c . "$GH_LOG")"
fi

if suite_case "bounded: the last allowed round's Minor gets one fix round, and no third review"; then
  later 841 mf-key "$S"; driver_state_bump 841 fix; : > "$CLAUDE_LOG"
  rc=0; with mf-key driver_step_review 841 >/dev/null 2>&1 || rc=$?
  want "the pass after the fix ships with no model call" "0 SHIP 0" "$rc $(jq -r .verdict "$(st 841)/review.json") $(grep -c . "$CLAUDE_LOG")"
  # No fix round answered it: the finding stands, and ship sends it back twice, then the PM's.
  later 842 mf-key "$S"; rc=0; with mf-key driver_step_review 842 >/dev/null 2>&1 || rc=$?
  want "with no fix since, the verdict still blocks"     "BLOCKED" "$(jq -r .verdict "$(st 842)/review.json")"
  trips=""; for _ in 1 2 3; do rc=0; with mf-key _driver_ship_findings_to_fix 842 >/dev/null 2>&1 || rc=$?; trips="$trips$rc"; done
  want "ship: two fix rounds, then a park for the PM"    "001 pm" "$trips $(driver_state_get 842 park_cause)"
fi

if suite_case "a Minor the fix round defers parks: never dropped, and no standard answer carries the run past it"; then
  defer() { # <ticket> <labels> — the fix round defers the later round's own-file Minor; R
    later "$1" mf-key "$S"; fix_issue "$1" OPEN "$2"
    fix_ai fix '{"step":"fix","skills":["superpowers:receiving-code-review"],"status":"fixed","round":2,"cleared":[],"deferred":[{"blockerId":"own","reason":"a Minor, for later","followUp":"none"}]}' superpowers:receiving-code-review
    local rc=0; with mf-key driver_step_fix "$1" >/dev/null 2>&1 || rc=$?
    R="rc=$rc cause=$(driver_state_get "$1" park_cause) deferred=$(deferred "$1")"
  }
  defer 851 "$S"; want "labelled: the fix step refuses, and parks" "rc=24 cause=person deferred=old:sweep" "$R"
  want_in "  the fixer was told it is not deferrable" 'is not deferrable, merge first or not' "$(cat "$FIX/claude-stdin-fix.txt")"
  defer 852 "$U"; want "unlabelled: dropped, noted, ships"         "rc=0 cause= deferred=old:sweep own:dropped" "$R"
  FAKE="$FIX/fakesteps"; mkdir -p "$FAKE"; export RAN="$FIX/ran.log"
  printf 'driver_park() { printf "PARK cause=%%s\\n" "${4:-}" >> "$FIX/park.log"; return 20; }\n' > "$FAKE/park.sh"
  for s in start size plan build fix compare review self-check record ship quick; do
    printf 'driver_step_%s() { printf "%%s\\n" %s >> "$RAN"; return 0; }\n' "${s//-/_}" "$s" > "$FAKE/$s.sh"; done
  # The real refusal's note, at the fix step, over a review that still names the finding.
  cat > "$FAKE/fix.sh" <<'FS'
driver_step_fix() { echo fix >> "$RAN"
  mkdir -p "$(driver_state_dir "$1")/steps"
  printf '{"verdict":"BLOCKED","findings":[{"id":"own","file":"z.sh","line":1,"grade":"minor","sameChange":true}]}' > "$(driver_state_dir "$1")/steps/review.json"
  driver_state_set "$1" park_note "the fix round deferred a blocking finding: own: a Minor, for later"; driver_state_set "$1" park_cause person; return 24; }
FS
  walk() { # <ticket> <labels> — build-ticket over the fakes; R: its exit, the park, whether ship ran
    : > "$RAN"; : > "$FIX/park.log"; driver_state_init "$1" >/dev/null; fix_issue "$1" OPEN "$2"
    local rc=0; DRIVER_STEPS_DIR="$FAKE" with mf-key bash "$HERE/../build-ticket" "$1" > "$FIX/walk.out" 2>&1 || rc=$?
    R="rc=$rc $(cat "$FIX/park.log") ship=$(grep -c '^ship$' "$RAN")"
  }
  walk 853 "$S"; want "labelled: the run parks and never ships"    "rc=20 PARK cause=person ship=0" "$R"
  want_in "  and says why no standard answer was taken" 'not taken — #853 is held to review.fixAllInChangeLabels' "$(cat "$FIX/walk.out")"
  walk 854 "$U"; want "unlabelled: the standard answer carries on" "rc=0  ship=1" "$R"
fi

if suite_case "a repair of a signed-off screen: the owner's, not dropped"; then
  printf '#!/usr/bin/env bash\ncase "$1" in signed-head) exit 0 ;; screens) cat ;; esac\n' > "$FIX/ak"; chmod +x "$FIX/ak"
  signed() { # <ticket> <labels> — round 1, a Minor on a signed screen; R
    driver_state_init "$1" >/dev/null; driver_state_set "$1" mode repair; driver_state_set "$1" pr 88; driver_state_bump "$1" review; fix_issue "$1" OPEN "$2"
    mkdir -p "$(st "$1")"; printf '{"verdict":"BLOCKED","findings":[{"id":"own","file":"s.tsx","line":1,"grade":"minor","sameChange":true,"inChange":true,"summary":"s"}]}' > "$(st "$1")/review.json"
    local rc=0; DRIVER_APPROVAL_KEPT="$FIX/ak" with key _driver_review_hold_signed "$1" "$(st "$1")/review.json" >/dev/null 2>&1 || rc=$?
    R="rc=$rc left=$(jq '.findings | length' "$(st "$1")/review.json")"
  }
  signed 861 "$S"; want "labelled: parks for the owner"  "rc=24 left=1" "$R"
  signed 862 "$U"; want "unlabelled: dropped, as before" "rc=0 left=0" "$R"
fi

if suite_case "the pull request says what blocked"; then
  for t in 871 872; do driver_state_init "$t" >/dev/null; mkdir -p "$(st "$t")"
    printf '{"id":"old","grade":"minor","file":"lib/other.sh","line":2,"summary":"an old label","round":2,"list":"sweep"}\n' > "$(st "$t")/review.deferred.jsonl"; done
  fix_issue 871 OPEN "$S"; fix_issue 872 OPEN "$U"
  line=$(with key _driver_ship_tier_line 871 tooling "CI only")
  want_in "labelled: the tier line"             'a Minor in the files of this change block; .*every Major and Minor the review finds in the files of this change blocks, in every round' "$line"
  want_not_in "  not the old sentence"          'only Critical and Major' "$line"
  want_in "labelled: the deferred section"      'every Major and Minor the review finds in the files of this change, block in every round' "$(with mf-key _driver_ship_deferred 871)"
  want_not_in "  not the old sentence"          'only a Critical blocks' "$(with mf-key _driver_ship_deferred 871)"
  want "unlabelled: the tier line is unchanged" "Change tier: tooling — CI only. Checks, CI and one review round where only Critical and Major block; no design steps, no hold." "$(with key _driver_ship_tier_line 872 tooling "CI only")"
  want_in "unlabelled: the deferred section is unchanged" 'Merge first until the release: only a Critical blocks\. Not blocking:' "$(with mf-key _driver_ship_deferred 872)"
fi

suite_end "$FAILED"
