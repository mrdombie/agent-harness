#!/usr/bin/env bash
# whole-set-once.test.sh — the project's whole set (its gates) runs once a ticket, on the
# finished branch, after the review and its fix round (the owner, 2026-12-07).
#
# Self-check used to sit before the review, so the set ran after the build and again
# after every review fix round: a median 2 runs a ticket and 3 or more on 92 of 191, at
# a median 5.7 minutes each on the origin project, before CI ran it once more.
#
# A fixture ticket is walked through a whole build, start to ship, with every gate
# command recorded:
#   - the review passes first time: every gate ran exactly once, after the review, and
#     ship ran none of them again on the head they passed on;
#   - the review sends the change back once: still exactly once, after the fix round;
#   - that end run is red: the red goes to fix and the set runs exactly once more;
#   - a commit after the gates passed is the one case ship runs them again.
# And a writing session is handed the config its gate commands are read from
# (hooks/whole-set-once.sh refuses them there; hooks/whole-set-once.test.sh).
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'

# Every gate goes through npm here, and npm records itself. $FIX/fail-once names one
# call that exits 2 the first time it is made, the way a type error does.
RAN="$FIX/ran.log"; : > "$RAN"; export RAN
cat > "$BIN/npm" <<'SH'
#!/usr/bin/env bash
printf 'npm %s\n' "$*" >> "$RAN"
if [ -f "$FIX/fail-once" ] && [ "$*" = "$(cat "$FIX/fail-once")" ]; then
  rm -f "$FIX/fail-once"; echo "src/a.ts(3,1): error TS2322: wrong type"; exit 2
fi
exit 0
SH
chmod +x "$BIN/npm"
runs() { grep -cx -- "npm run $1" "$RAN"; }

jq '.gates = {localOnly: true,
              local: ["npm run lint:changed", "npm run typecheck:changed", "npm run test:own"]}' \
  "$HARNESS_CFG_PATH" > "$FIX/once.json" && mv "$FIX/once.json" "$HARNESS_CFG_PATH"
git -C "$REPO" commit -qam "config: the local set"
git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop
printf 'exit 0\n' > "$FIX/hooks-ok.sh"; export DRIVER_ENSURE_HOOKS="$FIX/hooks-ok.sh"

fix_brief plan   superpowers:writing-plans
fix_brief build  superpowers:subagent-driven-development
fix_brief fix    superpowers:receiving-code-review "Fix round {{ROUND}}. {{BLOCKERS}}"
fix_brief review superpowers:requesting-code-review
SHIP='{"step":"review","skills":["superpowers:requesting-code-review"],"status":"reviewed","round":1,"verdict":"SHIP","findings":[]}'
BLOCKED='{"step":"review","skills":["superpowers:requesting-code-review"],"status":"reviewed","round":1,"verdict":"BLOCKED","findings":[{"id":"F1","file":"feature.txt","line":1,"grade":"major","summary":"the feature says the wrong thing","reason":"a person is misled","fix":"say the right thing"}]}'

# k <fn> <args…> — a kit function run from ${SUT_KIT:-the kit}.
k() { bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; k="$1"; shift
  . "$k/driver/driver-env.sh" && . "$k/driver/state.sh" && . "$k/driver/steps/ship.sh" && "$@"' _ "${SUT_KIT:-$ROOT}" "$@"; }

N=900
# case_build <review answers: ship|blocked-then-ship> [the npm call that fails once]
# A whole build, start to ship. OUT is its log; TS and IS the build's two commits.
case_build() {
  N=$((N + 1)); local t=$N wt="$FIX/wt$N"
  : > "$RAN"; : > "$CLAUDE_LOG"; : > "$CLAUDE_ENV_LOG"; rm -rf "$STATE/driver/$t"; rm -f "$FIX/fail-once" "$FIX/ai/review.then.jsonl"
  [ -z "${2:-}" ] || printf '%s' "$2" > "$FIX/fail-once"
  fix_issue "$t" OPEN "status:ready"
  git -C "$REPO" worktree add -q "$wt" -b "tkt-$t/work" develop
  mkdir -p "$wt/t"
  printf '#!/usr/bin/env bash\ngrep -q the-feature "$(dirname "$0")/../feature.txt" 2>/dev/null\n' > "$wt/t/check.test.sh"
  git -C "$wt" add t/check.test.sh; git -C "$wt" commit -qm "test: the feature"; TS=$(git -C "$wt" rev-parse HEAD)
  printf 'the-feature\n' > "$wt/feature.txt"; git -C "$wt" add feature.txt; git -C "$wt" commit -qm "feat: the feature"; IS=$(git -C "$wt" rev-parse HEAD)
  fix_ai plan "$(jq -nc '{step:"plan", skills:["superpowers:writing-plans"], status:"planned", designSource:"ticket-body",
      premise:{verdict:"still-true", evidence:"feature.txt does not exist yet"},
      tasks:[{title:"the feature is present", files:[{path:"feature.txt", action:"create"}],
              tests:[{file:"t/check.test.sh", behaviour:"feature.txt carries the-feature", redWhen:"feature.txt is deleted"}]}]}')" \
    superpowers:writing-plans
  fix_ai build "$(jq -nc --arg ts "$TS" --arg is "$IS" '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built",
      task:"the feature is present",
      testFirst:{test:{file:"t/check.test.sh", behaviour:"feature.txt carries the-feature", redWhen:"feature.txt is deleted"},
                 command:"bash t/check.test.sh", testCommit:$ts, implCommit:$is,
                 failedBefore:true, redOutput:"FAIL", passedAfter:true, greenOutput:"PASS"},
      changed:[{path:"feature.txt", action:"create"}], changelog:{skipped:"a fixture change"}}')" \
    superpowers:subagent-driven-development
  # One fix answer serves both rounds: the review's finding cleared, the red gate repaired.
  fix_ai fix "$(jq -nc --arg ts "$TS" --arg is "$IS" '{step:"fix", skills:["superpowers:receiving-code-review"], status:"fixed", round:1,
      cleared:[{blockerId:"F1", change:[{path:"feature.txt", action:"modify"}],
                test:{file:"t/check.test.sh", behaviour:"feature.txt carries the-feature", redWhen:"feature.txt is deleted"},
                command:"bash t/check.test.sh", testCommit:$ts, implCommit:$is, failedBefore:true, passedAfter:true}],
      gateFixes:[{blockerId:"gate-local-2", change:[{path:"feature.txt", action:"modify"}], commit:$is}]}')" \
    superpowers:receiving-code-review
  if [ "$1" = blocked-then-ship ]; then
    fix_ai review "$SHIP" superpowers:requesting-code-review; mv "$FIX/ai/review.jsonl" "$FIX/ai/review.then.jsonl"
    fix_ai review "$BLOCKED" superpowers:requesting-code-review
  else
    fix_ai review "$SHIP" superpowers:requesting-code-review
  fi
  k driver_state_init "$t" --worktree "$wt" --branch "tkt-$t/work"
  OUT="$FIX/build-$t.out"; RC=0
  HARNESS_STATE_DIR="$STATE" bash "${SUT_KIT:-$ROOT}/driver/build-ticket" "$t" > "$OUT" 2>&1 || RC=$?
}
# line_of <regex> — the first line of the build's log that matches, 0 when none does.
line_of() { grep -nE -- "$1" "$OUT" | head -1 | cut -d: -f1 | sed 's/^$/0/'; }
before() { local a b; a=$(line_of "$1"); b=$(line_of "$2"); [ "${a:-0}" -gt 0 ] && [ "${b:-0}" -gt 0 ] && [ "$a" -lt "$b" ] && echo yes || echo "no ($a, $b)"; }
gates_ran() { printf '%s %s %s' "$(runs lint:changed)" "$(runs typecheck:changed)" "$(runs test:own)"; }

if suite_case "the review passes first time: the whole set runs once, after it"; then
  case_build ship
  want "the build ships"                                  "0" "$RC"
  want "every gate ran exactly once"                      "1 1 1" "$(gates_ran)"
  want "after the review, not before it"                  "yes" "$(before 'review: SHIP after 1 round' 'self-check: local 1 ok')"
  want_not_in "ship ran no gate again on the head they passed on" 'gates.local runs again' "$(cat "$OUT")"
  want_in "what the ticket names is held to the branch before the review is paid for" 'review: every file and item #[0-9]+ names is on the branch' "$(cat "$OUT")"
  want "and before the reviewer is called"                "yes" "$(before 'review: every file and item' 'review: SHIP after 1 round')"
  want "the reviewer was called once"                     "1" "$(grep -cx review "$CLAUDE_LOG")"
  want "the build session is handed the config its gates are read from" "$HARNESS_CFG_PATH" "$(awk -F'\t' '$1 == "build" { print $8 }' "$CLAUDE_ENV_LOG" | tail -1)"
fi

if suite_case "the review sends it back once: the whole set still runs once, after the fix round"; then
  case_build blocked-then-ship
  want "the build ships"                                  "0" "$RC"
  want_in "the review sent it back"                       'rework round 1: back to fix \(review sent it back\)' "$(cat "$OUT")"
  want "every gate ran exactly once"                      "1 1 1" "$(gates_ran)"
  want "after the fix round"                              "yes" "$(before 'fix round 1: 1 blocking finding' 'self-check: local 1 ok')"
  want "one fix session, no more"                         "1" "$(grep -cx fix "$CLAUDE_LOG")"
  want_not_in "ship ran no gate again"                    'gates.local runs again' "$(cat "$OUT")"
fi

if suite_case "the end run is red: the red goes to fix and the set runs exactly once more"; then
  case_build ship "run typecheck:changed"
  want "the build ships"                                  "0" "$RC"
  want_in "the red gate went to fix"                      'self-check: 1 red gate\(s\) go to fix' "$(cat "$OUT")"
  want_in "as that gate's own output"                     'fix round 1: 1 red gate\(s\) from self-check to repair' "$(cat "$OUT")"
  want "the gates that were green ran exactly twice"      "2 2" "$(runs lint:changed) $(runs test:own)"
  want "one fix session, no more"                         "1" "$(grep -cx fix "$CLAUDE_LOG")"
  want "and no second review by the model: the repair touched no file the review had not seen" "1" "$(grep -cx review "$CLAUDE_LOG")"
  want_not_in "ship ran no gate a third time"             'gates.local runs again' "$(cat "$OUT")"
fi

if suite_case "ship runs the gates again only when the head is not the one they passed on"; then
  # Every step before ship done, the gates' record kept, gates.local passed on this head.
  ship_case() { # <ticket> <move the head? yes|no|empty>
    local t=$1 wt="$FIX/ws$1"
    git -C "$REPO" worktree add -q "$wt" -b "tkt-$t/work" develop
    printf 'a\n' > "$wt/a.txt"; git -C "$wt" add a.txt; git -C "$wt" commit -qm "feat: a"
    fix_issue "$t" OPEN "status:claimed"
    k driver_state_init "$t" --worktree "$wt" --branch "tkt-$t/work"
    mkdir -p "$STATE/driver/$t/steps"
    printf '%s\n' '{"gate":"local 1","command":"npm run lint:changed","exit":0,"output":"ok"}' > "$STATE/driver/$t/steps/self-check.gates.jsonl"
    printf '%s\n' '{"verdict":"SHIP","findings":[]}' > "$STATE/driver/$t/steps/review.json"
    k driver_state_bump "$t" review
    k driver_state_set "$t" claimed_at_sha "$(git -C "$REPO" rev-parse develop)"
    k driver_state_set "$t" local_gates_head "$(git -C "$wt" rev-parse HEAD)"
    case "$2" in
      yes)   printf 'b\n' > "$wt/b.txt"; git -C "$wt" add b.txt; git -C "$wt" commit -qm "feat: b, after the gates" ;;
      empty) git -C "$wt" commit -q --allow-empty -m "chore: a trailer, no file changed" ;;
    esac
    : > "$RAN"; OUT="$FIX/ship-$t.out"; RC=0
    k driver_step_ship "$t" > "$OUT" 2>&1 || RC=$?
  }
  ship_case 951 no
  want "the head the gates passed on: ship ships"         "0" "$RC"
  want "and runs no gate"                                 "0 0 0" "$(gates_ran)"
  want_not_in "and says nothing of a second run"          'gates.local runs again|self-check:' "$(cat "$OUT")"
  ship_case 952 empty
  want "a commit that changes no file: ship ships"        "0" "$RC"
  want "and runs no gate"                                 "0 0 0" "$(gates_ran)"
  ship_case 953 yes
  want "a commit that changes a file: ship ships"         "0" "$RC"
  want "after running every gate once on the new head"    "1 1 1" "$(gates_ran)"
  want_in "and says why"                                  'the head moved since gates.local passed' "$(cat "$OUT")"
fi

if suite_case "plants: each line out of a copy of the kit, its case fails"; then
  KIT="$FIX/kit"
  plant() { # <label> <file under the kit> <exact text> <replacement>
    rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$ROOT/hooks" "$KIT/"
    python3 -I -c 'import sys; p, l, r = sys.argv[1:4]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, r, 1)); sys.exit(0 if n == 1 else 1)' "$KIT/$2" "$3" "$4" \
      || { want "plant landed: $1" "landed" "missed"; return 1; }
  }
  export SUT_KIT="$KIT"
  plant "self-check after the review" driver/driver-env.sh 'compare review self-check record ship}"' 'compare self-check review record ship}"' \
    && { case_build blocked-then-ship
         want "planted (self-check before the review): the set runs again after the fix round" "2 2 2" "$(gates_ran)"; }
  plant "the config is handed to the session" driver/ai-step.sh 'export HARNESS_STEP_CFG="$HARNESS_CFG"' ':' \
    && { case_build ship
         want "planted (no config handed on): the build session has none" "" "$(awk -F'\t' '$1 == "build" { print $8 }' "$CLAUDE_ENV_LOG" | tail -1)"; }
  plant "the ticket's parts before the review" driver/steps/review.sh '_driver_ticket_parts "$t" "$pwt"' ': "$t" "$pwt"' \
    && { case_build ship
         want_not_in "planted (no check before the review): the review step never reads them" 'review: every file and item' "$(cat "$OUT")"; }
  unset SUT_KIT
fi

suite_end "$FAILED"
