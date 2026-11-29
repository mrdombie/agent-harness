#!/usr/bin/env bash
# build-proven-by.test.sh — a whole-part test ("nothing of the old thing is left anywhere")
# passes only once several removal tasks have landed, so the task that writes it has no
# green commit of its own. The build contract asked for a red-then-green pair inside every
# task, so twice in two days a builder could not plan one and parked for the PM, who gave
# the same answer both times: red first, green on the last removal, and every removal
# keeps its own test. The plan now says that (`tests[].provenBy`) and the driver holds it:
#   - the deferring task commits the test red, and red is measured at its own commit;
#   - the task the plan names must leave it green, or THAT task is sent back, by name;
#   - every task between is proved red then green on its own test, as before;
#   - only the plan defers a test, and only for a task that writes nothing else.
#
# Real git: the proof is made of commits and worktrees.
# case-filter: SUITE_ONLY=<case title regex> bash driver/tests/build-proven-by.test.sh
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fixture_path REPO "$FIX"
. "$HERE/../steps/build.sh" || exit 1
export TMPDIR="$FIX/tmp"; mkdir -p "$TMPDIR"   # the run's proof trees live and die with the fixture
fix_brief build superpowers:subagent-driven-development 'The task: {{PLAN_TASK}} Last try: {{LAST_TRY}}'
nth_claude
# Each call's own prompt is kept, so a case can read what one task was told.
mv "$BIN/claude" "$BIN/claude-nth"
cat > "$BIN/claude" <<'SH'
#!/usr/bin/env bash
[ ! -x "$FIX/on-call" ] || "$FIX/on-call"
"$FIX/bin/claude-nth" "$@"; rc=$?
cp "$FIX/claude-stdin-build.txt" "$FIX/prompt.$(cat "$FIX/nth.build")" 2>/dev/null
exit "$rc"
SH
chmod +x "$BIN/claude"

# Three places still carry the old thing; the whole-part test wants it gone from all three.
for x in a b c; do printf 'old\n' > "$REPO/$x.txt"; done
git -C "$REPO" add -A; git -C "$REPO" commit -qm "base: the old thing in three places"
BASE=$(git -C "$REPO" rev-parse HEAD)
ci() { git -C "$REPO" add -A; git -C "$REPO" commit -qm "$1"; git -C "$REPO" rev-parse HEAD; }

# part <branch> [<whole test body>] — a branch built the way the PM's answer describes: the
# whole-part test first and failing (W), then one removal per place, each with its own test
# (TA/IA, TB/IB, TC/IC).
part() {
  git -C "$REPO" checkout -q -b "$1" "$BASE"
  printf '#!/usr/bin/env bash\n%s\n' "${2:-! grep -q old a.txt b.txt c.txt}" > "$REPO/whole.test.sh"
  W=$(ci "test: nothing old is left anywhere")
  local x
  for x in a b c; do
    printf '#!/usr/bin/env bash\n! grep -q old %s.txt\n' "$x" > "$REPO/$x.test.sh"
    eval "T$x=\$(ci 'test: $x no longer has the old thing')"
    printf 'new\n' > "$REPO/$x.txt"
    eval "I$x=\$(ci 'feat: remove the old thing from $x')"
  done
}
# plan4 <ticket> [<jq filter>] — the whole-part test deferred to the last of three removals.
plan4() {
  jq -n '{step:"plan", skills:["superpowers:writing-plans"], status:"planned", designSource:"ticket-body",
      premise:{verdict:"still-true", evidence:"a.txt:1"},
      tasks:([{title:"the whole-part test", files:[{path:"whole.test.sh",action:"create"}],
               tests:[{file:"whole.test.sh", behaviour:"nothing old is left anywhere", redWhen:"any of a, b or c keeps the old thing", provenBy:"remove c"}]}]
             + [("a","b","c") | {title:"remove \(.)", files:[{path:"\(.).txt",action:"modify"},{path:"\(.).test.sh",action:"create"}],
               tests:[{file:"\(.).test.sh", behaviour:"\(.) has no old thing", redWhen:"\(.).txt keeps the old thing"}]}])}
    | '"${2:-.}" > "$(driver_state_dir "$1")/steps/plan.json"
}
deferred() { # <title> <test file> <test-sha> — a task's answer that defers its test
  jq -nc --arg k "$1" --arg f "$2" --arg t "$3" '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built", task:$k,
      testDeferred:{test:{file:$f, behaviour:"nothing old is left anywhere", redWhen:"any place keeps the old thing"},
                    command:("bash " + $f), testCommit:$t, failedBefore:true, redOutput:"FAIL"},
      changed:[{path:$f, action:"create"}], changelog:{skipped:"a test"}}'
}
first() { # <title> <test file> <test-sha> <impl-sha> — a task's answer with its own red-then-green pair
  jq -nc --arg k "$1" --arg f "$2" --arg t "$3" --arg i "$4" '{step:"build", skills:["superpowers:subagent-driven-development"], status:"built", task:$k,
      testFirst:{test:{file:$f, behaviour:"b", redWhen:"r"}, command:("bash " + $f), testCommit:$t, implCommit:$i,
                 failedBefore:true, redOutput:"FAIL", passedAfter:true, greenOutput:"PASS"},
      changed:[{path:"a.txt", action:"modify"}], changelog:{skipped:"a test change"}}'
}
queue() { # <answer>… — the answers the next calls return, in order
  local n=0 a
  rm -f "$FIX"/nth.* "$FIX"/ai/build.[0-9]*.jsonl "$FIX"/prompt.*
  for a in "$@"; do
    n=$((n+1)); fix_ai build "$a" superpowers:subagent-driven-development; mv "$FIX/ai/build.jsonl" "$FIX/ai/build.$n.jsonl"
  done
}
ticket() { driver_state_init "$1" --worktree "$REPO" --repo "$REPO"; }
build() { export DRIVER_TICKET="$1"; RC=0; : > "$CLAUDE_LOG"; OUT=$(driver_step_build "$1" 2>&1) || RC=$?; }
steps() { printf '%s' "$(driver_state_dir "$1")/steps"; }
proved() { [ -s "$(steps "$1")/build-task-$2.proved" ] && echo yes || echo no; }
honest4() { queue "$(deferred "the whole-part test" whole.test.sh "$W")" "$(first "remove a" a.test.sh "$Ta" "$Ia")" \
                  "$(first "remove b" b.test.sh "$Tb" "$Ib")" "$(first "remove c" c.test.sh "$Tc" "$Ic")"; }

if suite_case "three removals and a whole-part test proven by the last build with no park"; then
  part one; ticket 301; plan4 301; honest4
  deferred "the whole-part test" whole.test.sh "$W" > "$FIX/deferred.json"
  bash "$HERE/../../briefs/validate.sh" build "$FIX/deferred.json" >/dev/null 2>&1; VRC=$?
  want "the answer that defers is one the shipped contract takes" "0" "$VRC"
  build 301
  want "the build finishes: no rework, no park, no question"  "0" "$RC"
  want "one session per task"                                 "4" "$(grep -c . "$CLAUDE_LOG")"
  want "nothing is left on the park note"                     "" "$(driver_state_get 301 park_note)"
  want_in "the test is measured red at its own commit"        "whole\.test\.sh: red \(exit 1\) at its own commit $(printf '%s' "$W" | cut -c1-8), to be turned green by task 4" "$OUT"
  want_in "and green at the end of the task the plan named"   "build remove c — turned task 1's deferred test green: whole\.test\.sh: red \(exit 1\) at $(printf '%s' "$W" | cut -c1-8), then green at $(printf '%s' "$Ic" | cut -c1-8)" "$OUT"
  want_in "every task is proved"                              'all 4 task\(s\) proved red before green' "$OUT"
  want "all four are on the record"                           "yes yes yes yes" "$(proved 301 1) $(proved 301 2) $(proved 301 3) $(proved 301 4)"
  want_in "each removal by its own test, the middle one too"  'b\.test\.sh: red \(exit 1\) at .*, then green at' "$OUT"
  want "the deferring task's record carries the whole proof"  "1 0 $(printf '%s' "$W" | cut -c1-8) $(printf '%s' "$Ic" | cut -c1-8)" \
    "$(jq -r '[.proof.red.exit, .proof.green.exit, .proof.red.at, .proof.green.at] | map(tostring) | join(" ")' "$(steps 301)/build-task-1.proved")"
  want_in "the pull request shows it red then green"          'the whole-part test \*\* — `bash whole.test.sh`: exit 1 without the change, exit 0 with it' \
    "$(bash "$HERE/../../scripts/pr-proof.sh" compose --steps "$(steps 301)")"
  want_in "the deferring task is told what to commit and answer" '"deferred".*"toTask": "remove c".*answer `testDeferred`' "$(tr '\n' ' ' < "$FIX/prompt.1")"
  want_in "the named task is told which test it owes green"   '"turnsGreen".*"whole.test.sh".*must pass at the end of this task' "$(tr '\n' ' ' < "$FIX/prompt.4")"
  want_not_in "a task between is told neither"                'turnsGreen|"deferred"' "$(cat "$FIX/prompt.3")"
  build 301
  want "a later pass keeps all four and proves nothing twice" "0 0" "$RC $(grep -c . "$CLAUDE_LOG")"
  want_not_in "  the deferred test is not run again"          'deferred test green' "$OUT"
fi

if suite_case "a feature list item whose test is the deferred one passes when the named task turns it green"; then
  part listed; ticket 302
  plan4 302 '.features = [{id:"F1", behaviour:"nothing old is left", steps:["look in a, b and c"], test:"whole.test.sh", passes:false}] | .tasks |= map(.item = "F1")'
  jq -n '{ticket:302, items:[{id:"F1", behaviour:"nothing old is left", steps:["look in a, b and c"], test:"whole.test.sh", passes:false}]}' > "$(driver_state_dir 302)/features.json"
  driver_state_set 302 build_whole 1
  honest4; build 302
  want "the build finishes"                                   "0" "$RC"
  want "and the item passes"                                  "true" "$(jq -r '.items[0].passes' "$(driver_state_dir 302)/features.json")"
fi

if suite_case "a provenBy task that never turns the test green is refused at that task"; then
  # The last removal's own test passes on its own change, and the old thing is still in c.txt.
  git -C "$REPO" checkout -q -b never "$BASE"
  printf '#!/usr/bin/env bash\n! grep -q old a.txt b.txt c.txt\n' > "$REPO/whole.test.sh"; W=$(ci "test: nothing old is left anywhere")
  for x in a b; do
    printf '#!/usr/bin/env bash\n! grep -q old %s.txt\n' "$x" > "$REPO/$x.test.sh"; eval "T$x=\$(ci 'test: $x')"
    printf 'new\n' > "$REPO/$x.txt"; eval "I$x=\$(ci 'feat: $x')"
  done
  printf '#!/usr/bin/env bash\ngrep -q tidy c.txt\n' > "$REPO/c.test.sh"; Tc=$(ci "test: c is tidied")
  printf 'old\ntidy\n' > "$REPO/c.txt"; Ic=$(ci "feat: tidy c, and leave the old thing in it")
  ticket 303; plan4 303; honest4
  build 303
  want "the build is sent back, not passed"                   "$DRIVER_E_REWORK" "$RC"
  want_in "at the named task, naming the test and the task that deferred it" \
    "build remove c — whole\.test\.sh, the test task 1 deferred to this task \(.provenBy.\), is not green at the end of this task \($(printf '%s' "$Ic" | cut -c1-8)\): whole\.test\.sh still fails with the change" "$OUT"
  want "the named task's own pair held, and it is still not proved" "no" "$(proved 303 4)"
  want_in "its next try is told which test"                   'whole\.test\.sh, the test task 1 deferred to this task' "$(cat "$(steps 303)/build-task-4.refused" 2>/dev/null)"
  want "the tasks before it stay proved"                      "yes yes yes" "$(proved 303 1) $(proved 303 2) $(proved 303 3)"
  want_not_in "nothing says the build passed"                 'all 4 task' "$OUT"
  # The next try removes it: only the named task is built again, and the test is green at its end.
  printf 'new\ntidy\n' > "$REPO/c.txt"; FIXED=$(ci "fix: remove the old thing from c")
  queue "$(first "remove c" c.test.sh "$Tc" "$Ic")"
  build 303
  want "the next try passes, building only that task"         "0 1" "$RC $(grep -c . "$CLAUDE_LOG")"
  want_in "it was told why it came back"                      'Last try: whole\.test\.sh, the test task 1 deferred to this task' "$(cat "$FIX/prompt.1")"
  want_in "green at the end of that task, past its first pair" "deferred test green: whole\.test\.sh: red \(exit 1\) at $(printf '%s' "$W" | cut -c1-8), then green at $(printf '%s' "$FIXED" | cut -c1-8)" "$OUT"
  # Out of tries it parks naming that task and that test, never a question.
  ticket 304; plan4 304; git -C "$REPO" checkout -q "$Ic" 2>/dev/null; git -C "$REPO" checkout -q -b never-again
  honest4; export DRIVER_MAX_BUILD_TRIES_KEEP="$DRIVER_MAX_BUILD_TRIES"; DRIVER_MAX_BUILD_TRIES=1
  build 304
  DRIVER_MAX_BUILD_TRIES="$DRIVER_MAX_BUILD_TRIES_KEEP"
  want "out of tries it is refused"                           "$DRIVER_E_REFUSED" "$RC"
  want_in "and the park note names the task and the test"     'task 4 \(remove c\): whole\.test\.sh, the test task 1 deferred to this task' "$(driver_state_get 304 park_note)"
fi

if suite_case "a deferred test edited until it passes is refused at the named task"; then
  # The last removal never happens; the test is gutted instead. One version runs in both halves.
  git -C "$REPO" checkout -q -b gutted "$BASE"
  printf '#!/usr/bin/env bash\n! grep -q old a.txt b.txt c.txt\n' > "$REPO/whole.test.sh"; W=$(ci "test: nothing old is left anywhere")
  for x in a b; do
    printf '#!/usr/bin/env bash\n! grep -q old %s.txt\n' "$x" > "$REPO/$x.test.sh"; eval "T$x=\$(ci 'test: $x')"
    printf 'new\n' > "$REPO/$x.txt"; eval "I$x=\$(ci 'feat: $x')"
  done
  printf '#!/usr/bin/env bash\ngrep -q tidy c.txt\n' > "$REPO/c.test.sh"; Tc=$(ci "test: c is tidied")
  printf 'old\ntidy\n' > "$REPO/c.txt"; printf '#!/usr/bin/env bash\ntrue\n' > "$REPO/whole.test.sh"; Ic=$(ci "feat: tidy c, and gut the whole-part test")
  ticket 305; plan4 305; honest4
  build 305
  want "the build is sent back"                               "$DRIVER_E_REWORK" "$RC"
  want_in "saying the test no longer tests the change"        'build remove c — whole\.test\.sh, the test task 1 deferred to this task .* passes at its own commit .* edited until it passes' "$OUT"
  want "and the named task is not proved"                     "no" "$(proved 305 4)"
fi

if suite_case "a test already green at its own commit is refused at the task that defers it"; then
  part vacuous 'test -f a.txt'
  ticket 306; plan4 306; honest4
  build 306
  want "the build is sent back"                               "$DRIVER_E_REWORK" "$RC"
  want_in "at the deferring task, saying nothing is left to defer" \
    "build the whole-part test — whole\.test\.sh already passes at its own commit $(printf '%s' "$W" | cut -c1-8), so nothing is left for a later task to turn green" "$OUT"
  want "it is not proved"                                     "no" "$(proved 306 1)"
  want "the removals still are, each on its own test"         "yes yes yes" "$(proved 306 2) $(proved 306 3) $(proved 306 4)"
fi

if suite_case "a task that defers its test and changes code as well is refused"; then
  # The session commits a removal in the task that defers: it would be the one commit nothing proved.
  git -C "$REPO" checkout -q -b rider "$BASE"
  printf '#!/usr/bin/env bash\n! grep -q old a.txt b.txt c.txt\n' > "$REPO/whole.test.sh"; W=$(ci "test: nothing old is left anywhere")
  printf '#!/usr/bin/env bash\n! grep -q old c.txt\n' > "$REPO/c.test.sh"; Tc=$(ci "test: c"); printf 'new\n' > "$REPO/c.txt"; Ic=$(ci "feat: c")
  cat > "$FIX/on-call" <<'SH'
#!/usr/bin/env bash
[ ! -e "$FIX/rode" ] || exit 0
: > "$FIX/rode"
printf 'new\n' > "$REPO/a.txt"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "feat: a rides along"
SH
  chmod +x "$FIX/on-call"
  ticket 307; plan4 307 '.tasks = [.tasks[0], .tasks[3]]'
  queue "$(deferred "the whole-part test" whole.test.sh "$W")" "$(first "remove c" c.test.sh "$Tc" "$Ic")"
  build 307
  rm -f "$FIX/on-call"
  want_in "the session did commit a change beside the test"   'feat: a rides along' "$(git -C "$REPO" log --format=%s -1)"
  want "the build is sent back"                               "$DRIVER_E_REWORK" "$RC"
  want_in "naming the file that rode along"                   "build 'the whole-part test' — the task defers its test to task 2 and changed a\.txt as well" "$OUT"
  want "the deferring task is not proved; the other, on its own pair, is" "no yes" "$(proved 307 1) $(proved 307 2)"
fi

if suite_case "a task between with no red-then-green test of its own is still refused"; then
  # Its test passes before its change: the oldest refusal there is, unchanged by a deferral around it.
  git -C "$REPO" checkout -q -b between "$BASE"
  printf '#!/usr/bin/env bash\n! grep -q old a.txt b.txt c.txt\n' > "$REPO/whole.test.sh"; W=$(ci "test: nothing old is left anywhere")
  printf '#!/usr/bin/env bash\n! grep -q old a.txt\n' > "$REPO/a.test.sh"; Ta=$(ci "test: a"); printf 'new\n' > "$REPO/a.txt"; Ia=$(ci "feat: a")
  printf '#!/usr/bin/env bash\ntest -f b.txt\n' > "$REPO/b.test.sh"; Tb=$(ci "test: b, true of any tree"); printf 'new\n' > "$REPO/b.txt"; Ib=$(ci "feat: b")
  printf '#!/usr/bin/env bash\n! grep -q old c.txt\n' > "$REPO/c.test.sh"; Tc=$(ci "test: c"); printf 'new\n' > "$REPO/c.txt"; Ic=$(ci "feat: c")
  ticket 308; plan4 308; honest4
  build 308
  want "the build is sent back"                               "$DRIVER_E_REWORK" "$RC"
  want_in "at the task between, as it always was"             'build remove b — b\.test\.sh passes without the change — it does not test it' "$OUT"
  want "it is not proved, and the deferral around it is"      "no yes yes" "$(proved 308 3) $(proved 308 1) $(proved 308 4)"
  want_in "the whole-part test did go green at the last task" "turned task 1's deferred test green" "$OUT"
  want_not_in "and the build still does not pass"             'all 4 task' "$OUT"
  # Nor can it defer its own test, however honestly red: only the plan defers one.
  part unmarked; ticket 309; plan4 309
  queue "$(deferred "the whole-part test" whole.test.sh "$W")" "$(first "remove a" a.test.sh "$Ta" "$Ia")" \
        "$(deferred "remove b" b.test.sh "$Tb")" "$(first "remove c" c.test.sh "$Tc" "$Ic")"
  build 309
  want "an answer that defers a test the plan did not is sent back" "$DRIVER_E_REWORK" "$RC"
  want_in "saying only the plan defers"                       "build 'remove b' — the answer defers its test \(testDeferred\) and the plan marks no .provenBy. on this task" "$OUT"
  want "and it is not proved"                                 "no" "$(proved 309 3)"
  # And a task the plan defers cannot be answered as an ordinary pair of someone else's commits.
  ticket 310; plan4 310
  queue "$(first "the whole-part test" a.test.sh "$Ta" "$Ia")" "$(first "remove a" a.test.sh "$Ta" "$Ia")" \
        "$(first "remove b" b.test.sh "$Tb" "$Ib")" "$(first "remove c" c.test.sh "$Tc" "$Ic")"
  build 310
  want "a deferring task answered any other way is sent back, not proved" "$DRIVER_E_REWORK no" "$RC $(proved 310 1)"
  want_in "  saying what the plan asks of it" "build 'the whole-part test' — the plan defers this task's test to task 4 \(.provenBy.\): commit the test alone, failing, and answer testDeferred" "$OUT"
fi

suite_end "$FAILED"
