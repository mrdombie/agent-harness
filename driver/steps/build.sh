#!/usr/bin/env bash
# steps/build.sh — the build step: one session builds the whole plan, a task at a time,
# and the record of what it reported for each.
#
#   driver_step_build <ticket>
#
# ONE SESSION, EVERY TASK. The first task starts the session with the ticket, the whole
# plan and the project's facts; each later task is sent into that same session, so the
# one mind that wrote task 1 writes task 5. Each task is still its own call and its own
# answer, read against the branch before the next is sent, and its own record
# (build-task-<n>.json, .proved). It was a new session a task, each with no memory of the
# others: measured on the origin project over 7 days, 692 build sessions over 205 shipped
# tickets (about 3.4 a ticket), and 168 of 191 tickets came back from review with
# findings, among them things the ticket asked for that no task built and the same logic
# written twice. The owner, 2026-12-07: one session builds the whole ticket. A second
# session starts only when the first one's own context says it is full
# (_driver_build_session_full) or it cannot be resumed, and it is told what is built.
#
# TEST-FIRST, REPORTED. The build session writes its test first, sees it fail, makes it
# pass, and says so in its answer: `testFirst` carries the test file, the command, the
# commit that added the test, the commit that made it pass, failedBefore with the red
# output and passedAfter with the green output. The contract (briefs/schemas/build.json)
# requires that report whole and fixes failedBefore and passedAfter at true, so an
# answer with no red run is refused before this step reads it.
#
# THE DRIVER DOES NOT RUN THE TEST AGAIN. It used to: two more checkouts a task (the
# tree without the change and the tree with it), each installed and prepared, and the
# same test run in both. Measured on the origin project over 7 days: 1,316 re-proofs,
# every one agreed with what the session had already reported, at a median 23 minutes
# a ticket. The owner, 2026-12-07: "We dont need this and it just adds uneccary time".
# So the report is the record, and it is kept as the session's report, never as
# something the driver measured. What is still checked here is the report against the
# branch, by git alone: the two commits are two, and the test file is in both.
# Self-check's gates and CI run the tests on the branch after this step.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ai-step.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/format.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/git-actions.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/feature-list.sh" || exit 1

# driver_proof_trees_sweep_dead — the proof trees older versions of this step left behind,
# removed. This version makes none; a machine that ran an older one can still hold them
# (979 of them, ~4 GB each, on one Mac, 2026-11-16), because a killed run fired no exit
# trap. The dir's name ends in its run's pid; a pid still alive keeps its dir, whoever
# holds it now (a run of an older version still going).
driver_proof_trees_sweep_dead() {
  local d t pid
  for d in "${TMPDIR:-/tmp}"/driver-proof-t*-run*; do
    [ -d "$d" ] || continue
    pid=${d##*-run}
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$pid" = "$$" ] && continue
    kill -0 "$pid" 2>/dev/null && continue
    for t in "$d"/*; do [ -e "$t/.git" ] && git -C "$t" worktree remove --force "$t" >/dev/null 2>&1; done
    rm -rf "$d"
  done
  return 0
}

# The runner's own failure lines when it printed any, else the tail. The first lines
# are a runner's banner — a config warning on every run of some runners — so a reason
# made of them named no case, and the fix round's one retry was handed nothing.
_driver_fail_lines() { # <file>
  local l
  l=$(grep -E '(^|[[:space:]])(FAIL|not ok|×|✗|✖)([[:space:]]|$)|AssertionError|Error:|[0-9]+ (case|test)\(?s?\)? failed' "$1" 2>/dev/null | head -6)
  [ -n "$l" ] || l=$(tail -5 "$1" 2>/dev/null)
  printf '%s' "$l" | tr '\n' ' ' | cut -c1-600
}

# driver_report_red_green <repo> <test-file> <test-commit> <impl-commit>
#
# The session's testFirst report, held against the branch. Nothing is run.
#
#   0  the report can be read off the branch; prints the line the log keeps
#   3  it cannot: prints why
#
# TWO COMMITS HAVE TO BE TWO. A single squashed commit cannot be told from a test
# written afterwards, and nothing but the two shas can show which came first.
#
# AND THE TEST HAS TO BE IN BOTH. A commit named as adding the test that does not hold
# it is not that commit; a test absent from the change commit was committed after the
# change, so it cannot have come before it.
driver_report_red_green() {
  local repo="$1" tfile="$2" tsha="$3" isha="$4"
  if [ "$(git -C "$repo" rev-parse --verify "$tsha" 2>/dev/null)" \
     = "$(git -C "$repo" rev-parse --verify "$isha" 2>/dev/null)" ]; then
    printf 'the test and the change are the same commit (%s) — one commit cannot show which came first\n' \
      "$(printf '%s' "$isha" | cut -c1-8)"; return 3
  fi
  git -C "$repo" cat-file -e "$tsha:$tfile" 2>/dev/null || {
    printf 'no %s in %s — the commit named as adding the test does not contain it\n' "$tfile" "$tsha"; return 3; }
  git -C "$repo" cat-file -e "$isha:$tfile" 2>/dev/null || {
    printf '%s is not in the change commit %s — a test committed after the change cannot have come before it\n' \
      "$tfile" "$(printf '%s' "$isha" | cut -c1-8)"; return 3; }
  printf '%s: reported red at %s, then green at %s (the session'"'"'s own run; the driver did not run it again)\n' \
    "$tfile" "$(printf '%s' "$tsha" | cut -c1-8)" "$(printf '%s' "$isha" | cut -c1-8)"
  return 0
}

# driver_report_by_break <repo> <test-file> <test-commit> <break-file> <find> <replace>
#
# THE REPORT FOR A TASK WHOSE DELIVERABLE IS THE TEST. The code it covers already
# exists, so nothing can be red before it; the session breaks that code itself, sees
# the test fail, restores it, sees the test pass, and names the break. Held against
# the branch here, nothing planted and nothing run.
#
#   0  the break names code that is there; prints the line the log keeps
#   3  it does not: prints why
#
# THE BREAK IS IN THE CODE, NEVER IN THE TEST. Breaking the test itself shows the test
# can be made to fail, which any test can.
driver_report_by_break() {
  local repo="$1" tfile="$2" tsha="$3" bfile="$4" find="$5" repl="$6"
  git -C "$repo" cat-file -e "$tsha:$tfile" 2>/dev/null || {
    printf 'no %s in %s — the commit named as adding the test does not contain it\n' "$tfile" "$tsha"; return 3; }
  if [ "$bfile" = "$tfile" ]; then
    printf 'the break is planted in the test file %s itself — it has to break the code the test covers\n' "$tfile"; return 3
  fi
  git -C "$repo" cat-file -e "$tsha:$bfile" 2>/dev/null || {
    printf 'no %s in %s — the break names a file that is not there\n' "$bfile" "$(printf '%s' "$tsha" | cut -c1-8)"; return 3; }
  if [ -z "$find" ] || [ "$find" = "$repl" ]; then
    printf 'the break changes nothing in %s — find is empty or equal to replace\n' "$bfile"; return 3
  fi
  # Literal: no regex, no interpolation.
  if ! git -C "$repo" show "$tsha:$bfile" 2>/dev/null \
       | BREAK_FIND="$find" perl -0777 -ne 'exit(index($_, $ENV{BREAK_FIND}) >= 0 ? 0 : 1)'; then
    printf 'the break text is not in %s at %s — nothing would be broken by it\n' "$bfile" "$(printf '%s' "$tsha" | cut -c1-8)"
    return 3
  fi
  printf '%s: reported red with %s broken, then green with it restored, at %s (the session'"'"'s own run; the driver did not plant the break)\n' \
    "$tfile" "$bfile" "$(printf '%s' "$tsha" | cut -c1-8)"
  return 0
}

# driver_report_red_at <repo> <test-file> <test-commit>
#
# THE REPORT FOR A DEFERRED TEST. A whole-part test ("nothing of the old thing left
# anywhere") passes only once several later tasks have landed, so the task that writes
# it has no change of its own to go green on, and the plan defers it
# (`tests[].provenBy`). Its task commits it failing and reports that red run
# (testDeferred: failedBefore, redOutput). 0 the test is in the commit named · 3 it is not.
driver_report_red_at() {
  local repo="$1" tfile="$2" tsha="$3"
  git -C "$repo" cat-file -e "$tsha:$tfile" 2>/dev/null || {
    printf 'no %s in %s — the commit named as adding the test does not contain it\n' "$tfile" "$tsha"; return 3; }
  printf '%s: reported red at its own commit %s (the session'"'"'s own run; the driver did not run it again)\n' \
    "$tfile" "$(printf '%s' "$tsha" | cut -c1-8)"
  return 0
}

# driver_prove_no_code <repo> <head-before-the-task> <run url or id>
#
# THE PROOF FOR A TASK THAT CHANGES NO CODE (re-run a failed CI job). No commit, so no
# pair to run: the tree must be as the task found it, and the run it names is read
# here, never taken from the answer.
#
# 0 no diff, and the run concluded success on the branch's head · 1 the task changed
# the tree · 2 the run is missing, not green, or on another commit · 3 the claim
# cannot be checked
driver_prove_no_code() {
  local repo="$1" before="$2" run="$3" head id="" slug="" j rc=0 st con sha
  head=$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null) || { printf 'the branch head could not be read\n'; return 3; }
  [ -n "$before" ] || { printf 'the head before this task was not recorded, so no diff could be measured\n'; return 3; }
  # Working tree against the head the task started from: committed or not, it is a diff.
  if ! git -C "$repo" diff --quiet "$before" -- 2>/dev/null; then
    printf 'the task is declared noCode and changed the tree since %s (%s) — a task with a diff proves it with testFirst or testOnly\n' \
      "$(printf '%s' "$before" | cut -c1-8)" "$(git -C "$repo" diff --name-only "$before" -- 2>/dev/null | head -3 | tr '\n' ' ' | sed 's/ $//')"
    return 1
  fi
  case "$run" in
    ''|*[!0-9]*)
      slug=$(printf '%s' "$run" | sed -nE 's#^https://github\.com/([^/]+/[^/]+)/actions/runs/[0-9]+(/.*)?$#\1#p')
      id=$(printf '%s' "$run" | sed -nE 's#^https://github\.com/[^/]+/[^/]+/actions/runs/([0-9]+)(/.*)?$#\1#p') ;;
    *) id="$run" ;;
  esac
  [ -n "$id" ] || { printf "noCode.run '%s' is not a CI run URL or id\n" "$run"; return 3; }
  if [ -n "$slug" ] && [ "$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$REPO_SLUG" | tr '[:upper:]' '[:lower:]')" ]; then
    printf 'CI run %s is a run of %s, not of this repo (%s)\n' "$id" "$slug" "$REPO_SLUG"; return 2
  fi
  j=$(GH_CALL_TIMEOUT="${GH_CALL_TIMEOUT:-30}" gh_read "CI run $id" api "repos/$REPO_SLUG/actions/runs/$id" 2>/dev/null) || rc=$?
  sha=$(jq -r '.head_sha // ""' <<<"$j" 2>/dev/null)
  if [ "$rc" -ne 0 ] || [ -z "$sha" ]; then
    printf 'CI run %s could not be read in %s — no such run there, or GitHub gave no answer\n' "$id" "$REPO_SLUG"; return 2
  fi
  st=$(jq -r '.status // "?"' <<<"$j"); con=$(jq -r '.conclusion // "none"' <<<"$j")
  if [ "$st" != completed ] || [ "$con" != success ]; then
    printf 'CI run %s is not green: status %s, conclusion %s\n' "$id" "$st" "$con"; return 2
  fi
  if [ "$sha" != "$head" ]; then
    printf "CI run %s concluded success on %s, not on the branch's head %s\n" "$id" "$(printf '%s' "$sha" | cut -c1-8)" "$(printf '%s' "$head" | cut -c1-8)"
    return 2
  fi
  printf 'no code changed since %s; CI run %s concluded success on the head %s\n' \
    "$(printf '%s' "$before" | cut -c1-8)" "$id" "$(printf '%s' "$head" | cut -c1-8)"
  return 0
}

# driver_prove_trunk_merge <repo> <head-the-task-started-from> <head-after-it> <merge-commit> [<resolved-out>]
#
# THE PROOF FOR A TASK THAT ONLY MERGES THE TRUNK INTO THE BRANCH. The trunk's commits
# were proved where they landed, so there is no red to show: what is checked is that
# the commit is that merge and nothing more. A conflict resolved by hand is accepted
# when no marker remains and only the conflicted files differ from git's own merge; the
# conflicted files are written to <resolved-out>. Self-check's gates judge the resolution.
#
# 0 a trunk merge, made by this task and its only commit · 1 not a merge of the trunk,
# its tree carries edits beyond the merge, or a conflict marker is left · 2 the
# merge predates the task, or the task changed something besides it · 3 the claim
# cannot be checked
driver_prove_trunk_merge() {
  local repo="$1" before="$2" after="$3" m="$4" gout="${5:-}" sha p1 p2 r ontrunk="" tree mrc=0 got s8 mt conflicted="" extra f
  sha=$(git -C "$repo" rev-parse --verify -q "$m^{commit}" 2>/dev/null) || { printf "trunkMerge.commit '%s' is not a commit here\n" "$m"; return 3; }
  s8=$(printf '%s' "$sha" | cut -c1-8)
  [ -n "$before" ] && [ -n "$after" ] || { printf 'the head around this task was not recorded, so its commits could not be measured\n'; return 3; }
  p1=$(git -C "$repo" rev-parse --verify -q "$sha^1" 2>/dev/null); p2=$(git -C "$repo" rev-parse --verify -q "$sha^2" 2>/dev/null)
  if [ -z "$p2" ] || git -C "$repo" rev-parse --verify -q "$sha^3" >/dev/null 2>&1; then
    printf '%s is not a merge of two commits — a change is proved with testFirst or testOnly\n' "$s8"; return 1
  fi
  for r in "origin/${INTEGRATION_BRANCH:-develop}" "${INTEGRATION_BRANCH:-develop}"; do
    git -C "$repo" merge-base --is-ancestor "$p2" "$r" 2>/dev/null && { ontrunk=1; break; }
  done
  [ -n "$ontrunk" ] || { printf "%s merges %s, which is not on the trunk (%s)\n" "$s8" "$(printf '%s' "$p2" | cut -c1-8)" "${INTEGRATION_BRANCH:-develop}"; return 1; }
  # The merge git makes by itself: its tree, then each conflicted file up to an empty record.
  # Paths are read NUL-separated throughout: a quoted name matches no file.
  mt=$(mktemp) || { printf 'the clean merge of %s could not be computed here (no temp file)\n' "$s8"; return 3; }
  git -C "$repo" merge-tree -z --write-tree --name-only "$p1" "$p2" > "$mt" 2>/dev/null || mrc=$?
  local rec first=1 nl=""
  while IFS= read -r -d '' rec; do
    if [ -n "$first" ]; then tree=$rec; first=""; continue; fi
    [ -n "$rec" ] || break
    case $rec in *$'\n'*) nl=1 ;; esac
    conflicted+="$rec"$'\n'
  done < "$mt"
  rm -f "$mt"
  [ -z "$nl" ] || { printf 'a file %s conflicts on has a newline in its name, which cannot be checked here\n' "$s8"; return 3; }
  conflicted=$(printf '%s' "$conflicted" | sort -u)
  if { [ "$mrc" -ne 0 ] && [ "$mrc" -ne 1 ]; } || ! git -C "$repo" cat-file -e "$tree^{tree}" 2>/dev/null; then
    printf 'the clean merge of %s could not be computed here (git merge-tree exit %s)\n' "$s8" "$mrc"; return 3
  fi
  got=$(git -C "$repo" rev-parse --verify -q "$sha^{tree}" 2>/dev/null)
  if [ "$mrc" -eq 1 ]; then
    [ -n "$conflicted" ] || { printf 'git merge-tree reported conflicts in %s and named no file\n' "$s8"; return 3; }
    extra=$(git -C "$repo" diff -z --name-only "$tree" "$got" 2>/dev/null | tr '\0' '\n' | grep -vxF -- "$conflicted")
    if [ -n "$extra" ]; then
      local mb sides untouched=""
      mb=$(git -C "$repo" merge-base "$p1" "$p2" 2>/dev/null)
      sides=$( { git -C "$repo" diff -z --name-only "$mb" "$p1"; git -C "$repo" diff -z --name-only "$mb" "$p2"; } 2>/dev/null | tr '\0' '\n' | sort -u)
      while IFS= read -r f; do
        printf '%s\n' "$sides" | grep -qxF -- "$f" || { untouched=$f; break; }
      done <<<"$extra"
      if [ -n "$mb" ] && [ -n "$untouched" ]; then
        printf '%s resolves its conflicts and edits %s, which neither side changed — prove it with testFirst or testOnly\n' "$s8" "$untouched"
      else
        printf '%s resolves its conflicts and carries edits beyond the clean merge (%s) — prove them with testFirst or testOnly\n' \
          "$s8" "$(printf '%s\n' "$extra" | head -3 | tr '\n' ' ' | sed 's/ $//')"
      fi
      return 1
    fi
    # Only the conflicted files: the rest equal git's merge, and a repo may keep markers in fixtures.
    # The whole of a conflicted file counts as its resolution, not only its conflict hunks.
    local hit=""
    hit=$(printf '%s\n' "$conflicted" | tr '\n' '\0' \
      | xargs -0 git -C "$repo" --literal-pathspecs grep -z -nE '^(<{7}|>{7})( |$)|^={7}$' "$sha" -- 2>/dev/null \
      | tr '\0' '\n' | head -2)
    if [ -n "$hit" ]; then
      f=$(printf '%s\n' "$hit" | head -1); f=${f#"$sha":}
      printf '%s leaves a conflict marker in %s (line %s)\n' "$s8" "$f" "$(printf '%s\n' "$hit" | sed -n 2p)"; return 1
    fi
  elif [ "$got" != "$tree" ]; then
    printf '%s is a trunk merge that carries edits beyond the clean merge (%s) — prove them with testFirst or testOnly\n' \
      "$s8" "$(git -C "$repo" diff -z --name-only "$tree" "$got" 2>/dev/null | tr '\0' '\n' | head -3 | tr '\n' ' ' | sed 's/ $//')"
    return 1
  fi
  # The task made it: a merge already on the branch when the task started proves nothing done.
  if git -C "$repo" merge-base --is-ancestor "$sha" "$before" 2>/dev/null; then
    printf '%s was on the branch before this task started (at %s) — a task is proved by the merge it makes, never one it finds\n' \
      "$s8" "$(printf '%s' "$before" | cut -c1-8)"
    return 2
  fi
  # And it is all the task did.
  if [ "$after" != "$sha" ] || [ "$p1" != "$before" ]; then
    printf 'the task committed more than the trunk merge %s (%s) — a change is proved with testFirst or testOnly\n' \
      "$s8" "$(git -C "$repo" log --first-parent --no-merges --format=%h "$before..$after" 2>/dev/null | head -3 | tr '\n' ' ' | sed 's/ $//')"
    return 2
  fi
  if ! git -C "$repo" diff --quiet HEAD -- 2>/dev/null; then
    printf 'the task left uncommitted edits beside the trunk merge %s (%s)\n' "$s8" \
      "$(git -C "$repo" diff -z --name-only HEAD -- 2>/dev/null | tr '\0' '\n' | head -3 | tr '\n' ' ' | sed 's/ $//')"
    return 2
  fi
  if [ -z "$conflicted" ]; then
    printf 'a trunk merge and nothing more: %s merges %s cleanly\n' "$s8" "$(printf '%s' "$p2" | cut -c1-8)"
    return 0
  fi
  # The gates are self-check's, which runs next on this head and blocks the push on a red.
  f=$(printf '%s\n' "$conflicted" | head -5 | tr '\n' ' ' | sed 's/ $//')
  [ -z "$gout" ] || printf '%s\n' "$conflicted" | jq -Rsc '{kind: "trunk-merge-resolved", files: (split("\n") | map(select(. != "")))}' > "$gout" 2>/dev/null
  printf "%s merges %s and resolves its conflicts by hand (%s); self-check's gates judge it on this head\n" \
    "$s8" "$(printf '%s' "$p2" | cut -c1-8)" "$f"
  return 0
}

# _driver_build_task_start <file> <plan-task> <repo> — the head this task first started
# from, kept across its tries and a resume until it is proved. A retry measured from its
# own start would not see what an earlier try of the same task committed. Once another
# task is proved after it, the kept head is dropped: that task's commits sit between the
# kept head and HEAD, and would count as this task's (a trunk-merge task retried after
# the tasks it unblocks were built was refused as "committed more than the trunk merge").
_driver_build_task_start() {
  local f="$1" task="$2" repo="$3" h other
  h=$(jq -r --argjson task "$task" 'select(.task == $task) | .head // empty' "$f" 2>/dev/null)
  for other in "$(dirname "$f")"/*.proved; do
    [ -e "$other" ] && [ "$other" -nt "$f" ] && { h=""; break; }
  done
  if [ -n "$h" ] && git -C "$repo" merge-base --is-ancestor "$h" HEAD 2>/dev/null; then printf '%s' "$h"; return 0; fi
  h=$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null) || return 1
  jq -n --argjson task "$task" --arg h "$h" '{task: $task, head: $h}' > "$f" 2>/dev/null
  printf '%s' "$h"
}

driver_step_build() { # <ticket>
  local t="${1:?driver_step_build: need a ticket}"
  local repo tries rc ntasks bad task slot ans tfile tcmd tsha isha bfile why prc
  local want_task got_task pair seen_pairs="" seen_titles="" same merged=0 whole before after nocode=0 nmerge=0 nresolved=0
  export DRIVER_TICKET="$t"
  whole=$(driver_state_get "$t" build_whole)
  repo=$(driver_state_get "$t" worktree)
  [ -n "$repo" ] || repo="$MAIN_REPO"

  driver_check_timeout || true
  # A RUN THAT RESUMES A BUILD WHICH SPENT ITS TRIES STARTS A FRESH ROUND. The count
  # lives on the record across runs, so the run after a park opened at 6 of 5 and
  # parked again after one try (#13584).
  tries=$(driver_state_count "$t" build)
  if [ "${tries:-0}" -ge "$DRIVER_MAX_BUILD_TRIES" ]; then
    _driver_state_edit "$t" '.counters.build = 0'
    driver_say "   build: an earlier run spent its $DRIVER_MAX_BUILD_TRIES tries — this run starts a fresh round of $DRIVER_MAX_BUILD_TRIES"
  fi
  driver_state_bump "$t" build
  tries=$(driver_state_count "$t" build)

  # ONE ANSWER PER PLAN TASK, because that is what the contract says:
  # briefs/schemas/build.json carries ONE `task` string and ONE `testFirst` object.
  # This step used to read `.items[]` with `test_file` / `test_commit` / `impl_commit`
  # — four names the contract does not have and `additionalProperties: false`
  # forbids — so an answer meeting the contract was refused here and an answer this
  # could read was refused by the validator. The same defect as the plan step's, in
  # the step the trial never reached.
  #
  # Sequential, never parallel, and in one session: each task is a call into the session
  # the first task started. The driver never starts several agents on one ticket.
  ntasks=$(jq -r '[.tasks[]?] | length' "$(driver_state_dir "$t")/steps/plan.json" 2>/dev/null)
  if [ "${ntasks:-0}" -eq 0 ]; then
    driver_say "✋ build: the plan carries no task to build. A build that changed nothing is not a build that passed."
    return "$DRIVER_E_REFUSED"
  fi

  bad=0
  : > "$(driver_state_dir "$t")/steps/build.all.json"
  # A REWORK REBUILDS WHAT WAS SENT BACK, NOT THE PLAN. #13623 had six tasks proved and
  # one refused; the rework round rebuilt all seven (15:13–15:35Z), and the resume after
  # a usage stop rebuilt five already proved. A task recorded on an earlier pass, whose
  # plan entry is unchanged and whose commits are still on the branch, is kept.
  local keep kept=0
  local cont next sess plan_key full
  keep=$(_driver_build_keepable "$t" "$repo" "$ntasks")
  # The session this plan is being built in: the slot of its last call, kept on the record
  # so a later pass or a later run goes on in it. A plan written again is another plan,
  # and the session that built the old one is not sent it.
  plan_key=$(jq -cS '.tasks' "$(driver_state_dir "$t")/steps/plan.json" 2>/dev/null | git hash-object --stdin 2>/dev/null)
  sess=$(driver_state_get "$t" build_session)
  [ "$(driver_state_get "$t" build_session_plan)" = "$plan_key" ] || sess=""
  # Nor is a session sent on to a branch that no longer holds what it built (cut again
  # from the trunk, or its commits dropped): what it remembers is not what is there.
  if [ -n "$sess" ]; then
    local sess_head; sess_head=$(driver_state_get "$t" build_session_head)
    [ -n "$sess_head" ] && git -C "$repo" merge-base --is-ancestor "$sess_head" HEAD 2>/dev/null || sess=""
  fi
  if [ -n "$keep" ]; then
    driver_say "   build: $(printf '%s' "$keep" | wc -w | tr -d ' ') of $ntasks task(s) kept from an earlier pass (reported then, commits still on the branch); building the rest again"
  fi
  local i=0
  while [ "$i" -lt "$ntasks" ]; do
    task=$(jq -c --argjson i "$i" '.tasks[$i]' "$(driver_state_dir "$t")/steps/plan.json")
    i=$((i+1))
    slot="build-task-$i"
    ans="$(driver_state_dir "$t")/steps/$slot.json"
    local proved="$(driver_state_dir "$t")/steps/$slot.proved"

    if _driver_build_in "$i" "$keep"; then
      jq -c '.answer' "$proved" >> "$(driver_state_dir "$t")/steps/build.all.json"
      pair=$(jq -r '.pair' "$proved")
      if [ "$(jq -r '.merged' "$proved")" = true ]; then
        merged=$((merged+1))
      else
        seen_pairs="$seen_pairs $pair"
        seen_titles="$seen_titles$pair	$(jq -r '.title' "$proved")
"
      fi
      kept=$((kept+1))
      driver_say "   build $(jq -r '.title' "$proved") — kept: reported on an earlier pass"
      continue
    fi
    rm -f "$proved"

    # The whole plan and where it stands, then the one task this call builds, as the
    # brief's own placeholders.
    driver_fact_put "$t" "$slot" PLAN "$(_driver_build_plan_fact "$t")"
    driver_fact_put "$t" "$slot" BUILT "$(_driver_build_stands "$t" "$ntasks" "$i" "$keep")"
    driver_fact_put "$t" "$slot" PLAN_TASK "$(_driver_build_task_fact "$t" "$task" "$whole" "$i")"
    # What the driver said about the last try at this task, so a retry is not blind.
    if [ -s "$(driver_state_dir "$t")/steps/$slot.refused" ]; then
      driver_fact_put "$t" "$slot" LAST_TRY "$(cat "$(driver_state_dir "$t")/steps/$slot.refused")"
    else
      driver_fact_put "$t" "$slot" LAST_TRY "$(_driver_fact_none "this is the first try at this task, or the last one was accepted")"
    fi
    # The head this task started from: what a noCode or trunkMerge answer is measured against.
    before=$(_driver_build_task_start "$(driver_state_dir "$t")/steps/$slot.started" "$task" "$repo")
    # THE TASK GOES ON IN THE SESSION THAT BUILT THE LAST ONE, sent only what is new: the
    # task, why its last try was sent back, and where the plan stands. A session whose own
    # context says it is full is not sent another task: the next starts a second session
    # on the whole brief, which carries the same three things and the ticket and the plan.
    cont=""; next="$(driver_state_dir "$t")/steps/$slot.next"; rm -f "$next"
    if [ -n "$sess" ] && [ -s "$(driver_state_dir "$t")/steps/$sess.log" ]; then
      if full=$(_driver_build_session_full "$t" "$sess"); then
        driver_say "   build: task $i starts a new session: $full. It is given the ticket, the plan and what is built."
      else
        cont="$(driver_state_dir "$t")/steps/$sess.log"
        _driver_build_next_message "$t" "$slot" > "$next"
        driver_say "   build: task $i goes on in the same session as task ${sess#build-task-}"
      fi
    fi
    rc=0; driver_ai_step "$t" build --as "$slot" ${cont:+--continue "$cont" --next "$next"} || rc=$?
    # The session this call ran in is the one the next task goes on in, whatever it
    # answered: a question a person answers is answered into the session that asked it.
    if [ -n "$(driver_log_events "$(driver_state_dir "$t")/steps/$slot.log" | jq -r 'select(.type == "result" and .session_id? != null) | .session_id' 2>/dev/null | tail -1)" ]; then
      sess="$slot"
      driver_state_set "$t" build_session "$sess"; driver_state_set "$t" build_session_plan "$plan_key"
      driver_state_set "$t" build_session_head "$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null)"
    elif [ -z "$cont" ]; then
      sess=""
    fi
    if [ "$rc" -ne 0 ]; then
      # A question, a skipped Skill or a broken answer is not a rework loop: those
      # park, and they park with their OWN reason. Running them through the ceiling
      # would rewrite the model's question as "build refused (exit 24)" on the last
      # try, and the operator would be handed a code in place of the question they
      # have to answer. Only an UNPROVED build is worth another try.
      return "$rc"
    fi
    jq -c . "$ans" >> "$(driver_state_dir "$t")/steps/build.all.json"
    # Before the report is read against the branch: a task that left HEAD detached put its commits there.
    driver_heal_detached "$t" "$repo" "$(driver_state_get "$t" branch)" || true
    driver_git_actions "$t" "$repo" "$ans" "build $slot" || return "$DRIVER_E_REFUSED"
    # The task's own last commit, before the driver's formatting adds one.
    after=$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null)
    # Formatted with the task, so a format check can never be the thing self-check
    # sends back. After the answer is read: the report names its own two commits.
    driver_format_changed "$t" "$repo" "build $slot" || true
    # The head the session's work now sits at, after the driver's own git actions and formatting.
    [ "$sess" != "$slot" ] || driver_state_set "$t" build_session_head "$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null)"
    # The tests this task reworded or removed, on the run's one ledger: the commits
    # stay on the branch across build tries and restarts, so their reports must too.
    jq -c '(.replacedTests // [])[]' "$ans" >> "$(driver_state_dir "$t")/steps/replaced.jsonl" 2>/dev/null || true

    # THE ANSWER MUST NOT BE ABOUT A DIFFERENT TASK. The report's two shas say nothing
    # of which task they belong to — so an answer that returns ANOTHER task's title and
    # commits reads as a whole report, `bad` stays 0, and the step reports every task
    # built while one was never touched. The suite's own two-task case did exactly that
    # and passed.
    #
    # IT IS NOT BYTE EQUALITY WITH THE TITLE ASKED FOR. Nothing in build.md told the
    # model the string had to be verbatim, so a restored full stop or a normalised dash
    # would have sent a perfectly built task round the rework loop five times and then
    # parked it saying "the tests still do not prove the change" — a sentence that was
    # false, about tests that were fine. Adding a checker without adding the prompt is
    # this repo's own named defect, so the brief now states the rule AND the check only
    # fires on the thing that is unambiguously wrong: a title belonging to a different
    # task in this same plan. A title matching none of them is said and allowed.
    want_task=$(printf '%s' "$task" | jq -r '.title // ""')
    got_task=$(jq -r '.task // ""' "$ans")
    if [ -n "$got_task" ] && [ "$got_task" != "$want_task" ]; then
      if jq -e --arg g "$got_task" --arg w "$want_task" \
           '[.tasks[]?.title] | index($g) != null and $g != $w' \
           "$(driver_state_dir "$t")/steps/plan.json" >/dev/null 2>&1; then
        printf "this call was given '%s' and the answer builds '%s', which is another task in this plan\n" "$want_task" "$got_task" > "$(driver_state_dir "$t")/steps/$slot.refused"
        driver_say "✋ build: this call was given '$want_task' and the answer builds '$got_task', which is another task in this plan. A task nobody built is a task that ships unbuilt."
        bad=1; continue
      fi
      driver_say "   build: the answer calls this task '$got_task'; the plan calls it '$want_task'"
    fi
    # A TEST IS DEFERRED BY THE PLAN, NEVER BY THE ANSWER. `testDeferred` is the one answer
    # with no green run of its own, so it is taken only from a task whose tests the plan
    # marks `provenBy` (and the plan step let it: a task that writes nothing but the test).
    # Any other task answering it is refused, as a change with no green run always was.
    local defer_to; why=""
    defer_to=$(_driver_build_defers_to "$(driver_state_dir "$t")/steps/plan.json" "$task")
    if jq -e '.testDeferred | type == "object"' "$ans" >/dev/null 2>&1; then
      if [ -z "$defer_to" ]; then
        why="the answer defers its test (testDeferred) and the plan marks no \`provenBy\` on this task: every task proves its own change red then green (testFirst, or testOnly with a break)"
      elif [ "$defer_to" -le "$i" ]; then
        why="the plan defers this task's test to a task that is not built after it, so nothing could turn it green: \`provenBy\` names a later task of the plan by its title"
      fi
    else
      [ -z "$defer_to" ] || why="the plan defers this task's test to task $defer_to (\`provenBy\`): commit the test alone, failing, and answer testDeferred"
    fi
    if [ -n "${why:-}" ]; then
      printf '%s\n' "$why" > "$(driver_state_dir "$t")/steps/$slot.refused"
      driver_say "✋ build '$want_task' — $why"
      why=""; bad=1; continue
    fi
    # A TASK THAT CHANGES NO CODE has no commit to prove: no diff, and a green run on the head.
    if jq -e '.noCode | type == "object"' "$ans" >/dev/null 2>&1; then
      why=""; prc=0
      why=$(driver_prove_no_code "$repo" "$before" "$(jq -r '.noCode.run // ""' "$ans")") || prc=$?
      if [ "$prc" -eq 0 ]; then
        tsha=$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null)
        rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$proved.proof" "$(driver_state_dir "$t")/steps/$slot.started"
        _driver_build_mark_proved "$proved" "$task" "$ans" "nocode:$tsha" "${got_task:-$want_task}" false "$tsha"
        nocode=$((nocode+1))
        driver_say "   build $(jq -r '.task // "?"' "$ans") — $why"
      else
        printf '%s\n' "$why" > "$(driver_state_dir "$t")/steps/$slot.refused"
        driver_say "✋ build $(jq -r '.task // "?"' "$ans") — $why"
        bad=1
      fi
      continue
    fi
    # A TASK THAT ONLY MERGES THE TRUNK changes nothing of its own: the commit is checked, not a test.
    if jq -e '.trunkMerge | type == "object"' "$ans" >/dev/null 2>&1; then
      why=""; prc=0
      rm -f "$proved.resolved"
      why=$(driver_prove_trunk_merge "$repo" "$before" "$after" "$(jq -r '.trunkMerge.commit // ""' "$ans")" "$proved.resolved") || prc=$?
      if [ "$prc" -eq 0 ]; then
        tsha=$(git -C "$repo" rev-parse --verify -q "$(jq -r '.trunkMerge.commit' "$ans")^{commit}" 2>/dev/null)
        rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$proved.proof" "$(driver_state_dir "$t")/steps/$slot.started"
        # A resolution by hand carries its files as the proof; a clean merge carries none.
        [ ! -s "$proved.resolved" ] || { mv -f "$proved.resolved" "$proved.proof"; nresolved=$((nresolved+1)); }
        _driver_build_mark_proved "$proved" "$task" "$ans" "merge:$tsha" "${got_task:-$want_task}" false "$tsha"
        nmerge=$((nmerge+1))
        driver_say "   build $(jq -r '.task // "?"' "$ans") — $why"
      else
        printf '%s\n' "$why" > "$(driver_state_dir "$t")/steps/$slot.refused"
        driver_say "✋ build $(jq -r '.task // "?"' "$ans") — $why"
        bad=1
      fi
      continue
    fi
    # A TASK WHOSE DELIVERABLE IS THE TEST reports a break, because the code it covers
    # is already there and nothing can be red before it. The owner's rule, 2026-09-30:
    # break the production code, show red, restore, show green. The session does that
    # and names the break; the driver reads it against the branch and plants nothing.
    if jq -e '.testOnly | type == "object"' "$ans" >/dev/null 2>&1; then
      isha=""
      tfile=$(jq -r '.testOnly.test.file // ""' "$ans")
      tcmd=$(jq -r  '.testOnly.command // ""'   "$ans")
      tsha=$(jq -r  '.testOnly.testCommit // ""' "$ans")
      bfile=$(jq -r '.testOnly.break.file // ""' "$ans")
      if [ -z "$tfile" ] || [ -z "$tcmd" ] || [ -z "$tsha" ] || [ -z "$bfile" ]; then
        printf 'the answer is test-only and names no break to prove it (testOnly needs test.file, command, testCommit and break)\n' > "$(driver_state_dir "$t")/steps/$slot.refused"
        driver_say "✋ build '$(jq -r '.task // "?"' "$ans")' is test-only and names no break to prove it (testOnly needs test.file, command, testCommit and break)."
        bad=1; continue
      fi
      pair="$(git -C "$repo" rev-parse --verify -q "$tsha^{commit}" 2>/dev/null || printf '%s' "$tsha"):break:$bfile$(_driver_build_item_key "$task" "$tfile" "$whole")"
      if same=$(_driver_build_same_proof "$pair" "$seen_titles"); then
        driver_say "   build '$got_task' reports the same test commit and break as '$same' — one change, so the two are one task: merged, and recorded once."
        _driver_build_mark_proved "$proved" "$task" "$ans" "$pair" "${got_task:-$want_task}" true "$tsha"
        merged=$((merged+1)); rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$(driver_state_dir "$t")/steps/$slot.started"; continue
      fi
      seen_pairs="$seen_pairs $pair"
      seen_titles="$seen_titles$pair	${got_task:-$want_task}
"
      why=""; prc=0; rm -f "$proved.proof"
      why=$(driver_report_by_break "$repo" "$tfile" "$tsha" "$bfile" "$(jq -r '.testOnly.break.find' "$ans")" "$(jq -r '.testOnly.break.replace' "$ans")") || prc=$?
    # A TASK THAT WRITES A DEFERRED TEST commits it red and nothing else, and reports
    # that red run; green is owed by the task the plan named. Its commits may touch only
    # its tests: a change riding along in this task would be the one commit no test covers.
    elif jq -e '.testDeferred | type == "object"' "$ans" >/dev/null 2>&1; then
      isha=""
      tfile=$(jq -r '.testDeferred.test.file // ""' "$ans")
      tcmd=$(jq -r  '.testDeferred.command // ""'   "$ans")
      tsha=$(jq -r  '.testDeferred.testCommit // ""' "$ans")
      local own extra
      own=$(jq -r '.tests[]?.file | ltrimstr("./")' <<<"$task")
      extra=""; [ -z "$before" ] || extra=$(git -C "$repo" diff --name-only "$before" "$after" 2>/dev/null | grep -Fxv -f <(printf '%s\n' "$own") | paste -sd, - | sed 's/,/, /g')
      why=""
      if [ -z "$tfile" ] || [ -z "$tcmd" ] || [ -z "$tsha" ]; then
        why="the answer defers its test and does not name it (testDeferred needs test.file, command and testCommit)"
      elif ! grep -Fxq -- "${tfile#./}" <<<"$own"; then
        why="the answer defers $tfile, which is not a test the plan gives this task ($(printf '%s' "$own" | paste -sd, - | sed 's/,/, /g'))"
      elif [ -n "$extra" ]; then
        why="the task defers its test to task $defer_to and changed $extra as well: a task that defers writes nothing but its tests, and a change is proved red then green in a task of its own"
      fi
      if [ -n "$why" ]; then
        printf '%s\n' "$why" > "$(driver_state_dir "$t")/steps/$slot.refused"
        driver_say "✋ build '${got_task:-$want_task}' — $why"
        bad=1; continue
      fi
      pair="deferred:$(git -C "$repo" rev-parse --verify -q "$tsha^{commit}" 2>/dev/null || printf '%s' "$tsha"):$tfile"
      why=""; prc=0; rm -f "$proved.proof"
      why=$(driver_report_red_at "$repo" "$tfile" "$tsha") || prc=$?
      [ "$prc" -ne 0 ] || why="$why, to be turned green by task $defer_to"
    else
    tfile=$(jq -r '.testFirst.test.file // ""' "$ans")
    tcmd=$(jq -r  '.testFirst.command // ""'   "$ans")
    tsha=$(jq -r  '.testFirst.testCommit // ""' "$ans")
    isha=$(jq -r  '.testFirst.implCommit // ""' "$ans")
    if [ -z "$tfile" ] || [ -z "$tcmd" ] || [ -z "$tsha" ] || [ -z "$isha" ]; then
      printf 'the answer names no test to prove it (testFirst needs test.file, command, testCommit and implCommit)\n' > "$(driver_state_dir "$t")/steps/$slot.refused"
      driver_say "✋ build '$(jq -r '.task // "?"' "$ans")' names no test to prove it (testFirst needs test.file, command, testCommit and implCommit)."
      bad=1; continue
    fi
    # AND ITS OWN COMMITS. A pair already reported for an earlier task is that task's
    # again, not this one's — same hole as the title, reached by the other door.
    #
    # KEYED ON THE RESOLVED COMMIT, not on the string the model typed. The contract asks
    # for seven characters or more, so `a1b2c3d` and its full sha are two keys for one
    # commit — and that is a third door to the same hole.
    pair="$(git -C "$repo" rev-parse --verify -q "$tsha^{commit}" 2>/dev/null || printf '%s' "$tsha"):$(git -C "$repo" rev-parse --verify -q "$isha^{commit}" 2>/dev/null || printf '%s' "$isha")$(_driver_build_item_key "$task" "$tfile" "$whole")"
    # TWO TASKS ONE CHANGE COVERS ARE ONE TASK. Refused, the model was asked five times
    # to split a change that was rightly one, and the ticket parked on a report that held
    # (#13584). So the later task is merged into the earlier one, said, and recorded once.
    if same=$(_driver_build_same_proof "$pair" "$seen_titles"); then
      driver_say "   build '$got_task' reports the same two commits as '$same' ($(printf '%s' "$tsha" | cut -c1-8) then $(printf '%s' "$isha" | cut -c1-8)) — one change, so the two are one task: merged, and recorded once."
      _driver_build_mark_proved "$proved" "$task" "$ans" "$pair" "${got_task:-$want_task}" true "$tsha" "$isha"
      merged=$((merged+1)); rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$(driver_state_dir "$t")/steps/$slot.started"; continue
    fi
    seen_pairs="$seen_pairs $pair"
    seen_titles="$seen_titles$pair	${got_task:-$want_task}
"
    why=""; prc=0; rm -f "$proved.proof"
    why=$(driver_report_red_green "$repo" "$tfile" "$tsha" "$isha") || prc=$?
    fi
    # The driver runs nothing here: the answer is recorded as the session's report, or
    # sent back with what in it does not hold against the branch.
    if [ "$prc" -eq 0 ]; then
      rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$(driver_state_dir "$t")/steps/$slot.started"
      _driver_build_mark_proved "$proved" "$task" "$ans" "$pair" "${got_task:-$want_task}" false "$tsha" $isha
      driver_say "   build $(jq -r '.task // "?"' "$ans") — $why"
    else
      printf '%s\n' "$why" > "$(driver_state_dir "$t")/steps/$slot.refused"
      driver_say "✋ build $(jq -r '.task // "?"' "$ans") — $why"
      bad=1
    fi
  done

  # A list kept here is this ticket's to pass, whatever the record says of build_whole: a
  # rebuild from before it was set left proved items false and parked asking a person.
  local frc=0
  if [ -n "$whole" ] || _driver_build_own_list "$t"; then _driver_build_features "$t" || frc=$?; fi
  [ "$frc" -eq 0 ] || bad=1
  # An item no task of this plan can prove: more tries change nothing, so it parks now, saying which.
  if [ "$frc" -eq 2 ]; then
    local stuckwhy; stuckwhy=$(tr '\n' ' ' < "$(driver_state_dir "$t")/steps/build-list.unbuildable" | sed 's/  */ /g; s/ $//')
    driver_say "✋ build: the plan cannot pass its feature list — $stuckwhy Parking."
    driver_state_set "$t" park_note "the plan cannot pass its feature list — $stuckwhy"
    return "$DRIVER_E_REFUSED"
  fi

  if [ "$bad" -eq 0 ]; then
    [ "$nocode" -eq 0 ] || driver_say "   build: $nocode of $ntasks task(s) changed no code — accepted on a green CI run of the head, not a test pair"
    if [ "$nresolved" -gt 0 ]; then
      driver_say "   build: $nmerge of $ntasks task(s) merged the trunk — $nresolved resolved by hand, judged by self-check's gates$([ "$nmerge" -eq "$nresolved" ] || echo ", $((nmerge - nresolved)) merged cleanly"); not a test pair"
    elif [ "$nmerge" -gt 0 ]; then
      driver_say "   build: $nmerge of $ntasks task(s) only merged the trunk — accepted as a clean merge, not a test pair"
    fi
    if [ "$kept" -gt 0 ]; then
      driver_say "   build: all $ntasks task(s) built, each test reported red before green by its build session — $kept kept from an earlier pass, $((ntasks - kept)) built on this one"
    elif [ "$merged" -gt 0 ]; then
      driver_say "   build: all $ntasks task(s) built, each test reported red before green by its build session, as $((ntasks - merged)) change(s) — $merged merged into the task reporting the same commits"
    else
      driver_say "   build: all $ntasks task(s) built, each test reported red before green by its build session (the driver ran none of them again)"
    fi
    return "$DRIVER_OK"
  fi
  _driver_build_out_of_tries "$t" "$tries" "$ntasks" && return "$DRIVER_E_REFUSED"
  return "$DRIVER_E_REWORK"
}

# _driver_build_defers_to <plan.json> <task> — the number (from 1) of the task <task>'s tests
# are deferred to, by the title its `provenBy` gives. Nothing when it defers no test; 0 when
# the title is no task's.
_driver_build_defers_to() {
  jq -r --argjson k "$2" '([$k.tests[]?.provenBy // empty] | first) as $to
    | if $to == null then empty else (([.tasks[]?.title] | index($to)) // -1) + 1 end' "$1" 2>/dev/null
}

# _driver_build_session_full <ticket> <slot> — 0, printing why, when the session that
# slot's call ran in has no room for another task, read off what the session itself
# reported in that call (driver_record_usage). Two readings, and never a count of tasks,
# files or lines:
#
#   - its harness compacted the context during the call and freed less than it kept: the
#     compacted context is itself most of what the session can hold, so the next
#     compaction comes sooner and drops what the task after needs;
#   - it did not compact, and less of the context window its model reports is left than
#     the task it just built took.
#
# A call that compacted and made room goes on: that is the session's own harness keeping
# it inside its context. A size with nothing to hold it against (no window reported, no
# compaction) goes on too; a session that then cannot be resumed is a fresh one
# (driver_ai_step), told what is built.
_driver_build_session_full() {
  local u pre post win first max last
  u=$(jq -r --arg s "$2" '.usage[$s] | last | objects
      | [.compactPre, .compactPost, .window, .ctxFirst, .ctxMax, .ctxLast] | map((. // 0) | floor) | @tsv' \
      "$(_driver_state_file "$1")" 2>/dev/null)
  [ -n "$u" ] || return 1
  IFS=$'\t' read -r pre post win first max last <<<"$u"
  case "$pre$post$win$first$max$last" in ''|*[!0-9]*) return 1 ;; esac
  if [ "$pre" -gt 0 ]; then
    [ $((pre - post)) -lt "$post" ] || return 1
    printf 'the context of the session before was compacted at %s tokens and still held %s, so compacting it freed less than it kept' "$pre" "$post"
    return 0
  fi
  [ "$win" -gt 0 ] && [ "$last" -gt 0 ] || return 1
  [ $((win - last)) -lt $((max - first)) ] || return 1
  printf 'the session before has used %s of its %s tokens of context, and the task it just built took %s' "$last" "$win" "$((max - first))"
  return 0
}

# _driver_build_plan_fact <ticket> — the whole plan as the session reads it once, at its
# start: every task and behaviour, and what the plan said of the structure and of what it
# leaves out. Not the plan answer's own bookkeeping.
_driver_build_plan_fact() {
  jq 'del(.step, .skills, .status)' "$(driver_state_dir "$1")/steps/plan.json" 2>/dev/null \
    || _driver_fact_none "the plan could not be read"
}

# _driver_build_stands <ticket> <ntasks> <this task> <kept> — where the plan stands as task
# <this task> is sent, a line a task: built, with the commits that hold it; sent back,
# with why; this task; or not built yet. It is what a second session, or a session a later
# run starts, is told of the work already on the branch.
_driver_build_stands() {
  local d j=0 title m why
  d="$(driver_state_dir "$1")/steps"
  while [ "$j" -lt "$2" ]; do
    title=$(jq -r --argjson j "$j" '.tasks[$j].title // "untitled"' "$d/plan.json" 2>/dev/null)
    j=$((j+1)); m="$d/build-task-$j.proved"
    if [ "$j" -eq "$3" ]; then
      printf '%s. %s: this task\n' "$j" "$title"
    elif [ -s "$m" ] && { [ "$j" -lt "$3" ] || _driver_build_in "$j" "$4"; }; then
      printf '%s. %s: built (commits %s)\n' "$j" "$title" \
        "$(jq -r '[.commits[] | .[0:8]] | join(", ")' "$m" 2>/dev/null)"
    elif [ -s "$d/build-task-$j.refused" ]; then
      why=$(tr '\n' ' ' < "$d/build-task-$j.refused" | sed 's/  */ /g; s/ $//')
      printf '%s. %s: sent back (%s); it is given again after the others\n' "$j" "$title" "$why"
    else
      printf '%s. %s: not built yet\n' "$j" "$title"
    fi
  done
}

# _driver_build_next_message <ticket> <slot> — what a session that goes on is sent for its
# next task, from the facts just gathered for <slot>: the task, why its last try was sent
# back, and where the plan stands. The ticket, the plan and the project's facts it was
# given when it started.
_driver_build_next_message() {
  local f; f=$(driver_fact_dir "$1" "$2")
  printf 'The driver has read your last answer against the branch. This session goes on to another task of the same plan. What you read stays true except where a commit since changed it.\n\n'
  printf 'Where the plan stands:\n\n%s\n\n' "$(cat "$f/BUILT" 2>/dev/null)"
  printf 'The task to build now:\n\n%s\n\n' "$(cat "$f/PLAN_TASK" 2>/dev/null)"
  printf 'Why the last try at this task was sent back: %s\n\n' "$(cat "$f/LAST_TRY" 2>/dev/null)"
  printf 'Build this one task as you built the last: its test first, as a commit of its own, then the change. Answer for this task alone: JSON only, valid against `schemas/build.json`, with `task` its title as written above.\n'
}

# _driver_build_task_fact <ticket> <task> <whole> — the task as the brief reads it. A task of
# a ticket building its whole list carries its item, with the rule that passes it.
# A task that defers its tests (`provenBy`), and the task they are deferred to, are each told
# so here, in the driver's words: what to commit, what to answer, and what to run.
_driver_build_task_fact() {
  local list out; list="$(driver_state_dir "$1")/features.json"
  if [ -n "$3" ] && [ -s "$list" ] && jq -e --slurpfile l "$list" --argjson task "$2" -n \
       '$l[0].items | any(.id == $task.item)' >/dev/null 2>&1; then
    out=$(jq --slurpfile l "$list" '. + {feature: (.item as $i | $l[0].items[] | select(.id == $i) | {id, behaviour, steps, test, rule: "This item passes only when a task of it proves `test`: when this task'"'"'s tests name that file, it is your testFirst.test.file. Never edit its steps."})}' <<<"$2")
  else
    out=$(printf '%s' "$2" | jq .)
  fi
  jq --slurpfile p "$(driver_state_dir "$1")/steps/plan.json" --argjson n "${4:-0}" '
    ([.tests[]?.provenBy // empty] | first) as $to
    | ((if $n > 0 then $p[0].tasks[$n - 1].title else null end) // "") as $me
    | ([$p[0].tasks[]? | .tests[]? | select(.provenBy == $me) | .file] | unique) as $owed
    | (if $to then . + {deferred: {toTask: $to,
          rule: "The plan defers this task'"'"'s test (`provenBy`). Commit the test alone, failing, change no other file, and answer `testDeferred`, never testFirst. Run it at testCommit and see it FAIL before you answer (failedBefore, redOutput); the task named in toTask must turn it green."}} else . end)
    | (if ($owed | length) > 0 then . + {turnsGreen: {tests: $owed,
          rule: "Earlier tasks committed these tests failing and deferred them to this task (`provenBy`). Each must pass at the end of this task: run each one before you answer; the gates and CI run them on the branch after. Prove your own change with your own test as usual, and never edit a deferred test to make it pass."}} else . end)
  ' <<<"$out" 2>/dev/null || printf '%s\n' "$out"
}

# _driver_build_item_key <task> <test-file> <whole> — what joins a list item's proof key. Two
# tasks one change proves are merged as one, and proved once; that must not pass an item
# whose own test never ran. So the same commits naming another test file are proved again.
_driver_build_item_key() {
  [ -n "$3" ] || return 0
  case "$(jq -r '.item // ""' <<<"$1")" in F[0-9]*) printf ':%s' "$2" ;; esac
}

# _driver_build_branch_carries <ticket> <file> — 0 when the ticket's branch adds or changes <file>
# against the trunk it was cut from, so the file is this change's own test.
_driver_build_branch_carries() {
  local wt base mb r
  wt=$(driver_state_get "$1" worktree 2>/dev/null); [ -n "$wt" ] && [ -d "$wt" ] && [ -n "$2" ] || return 1
  git -C "$wt" cat-file -e "HEAD:${2#./}" 2>/dev/null || return 1
  for r in "origin/${INTEGRATION_BRANCH:-develop}" "${INTEGRATION_BRANCH:-develop}"; do
    git -C "$wt" rev-parse --verify -q "$r^{commit}" >/dev/null 2>&1 && { base=$r; break; }
  done
  [ -n "${base:-}" ] && mb=$(git -C "$wt" merge-base "$base" HEAD 2>/dev/null) && [ -n "$mb" ] || return 1
  ! git -C "$wt" diff --quiet "$mb" HEAD -- "${2#./}" 2>/dev/null
}

# _driver_build_own_list <ticket> — 0 when the ticket keeps a feature list whose items are
# built here (no item filed as a part of its own).
_driver_build_own_list() {
  local list; list="$(driver_state_dir "$1")/features.json"
  [ -s "$list" ] && jq -e '(.items | length) > 0 and all(.items[]; .part == null)' "$list" >/dev/null 2>&1
}

# _driver_build_features <ticket> — an item passes once every task of it is proved and one of
# them proved the test file its steps run in. Re-derived on each pass, kept in the list, and
# posted when the whole list first passes. 1 while any item fails: an item whose tasks are all
# proved and whose test never ran sends its last task back, naming the file — never a task that
# only merged the trunk; when those are all it has, 2: no try can pass it. An item the plan
# check kept as already built (`kept`) passes on that record: with no task at once, with tasks
# once they are all proved.
_driver_build_features() {
  local t="$1" d list id test i m last all hit pass fails=0 before total kept back stuck="" dn
  d="$(driver_state_dir "$t")/steps"; list="$(driver_state_dir "$t")/features.json"
  rm -f "$d/build-list.unbuildable"
  [ -s "$list" ] || return 0
  before=$(jq -c '[.items[].passes]' "$list")
  total=$(jq '.items | length' "$list")
  for id in $(jq -r '.items[].id' "$list"); do
    test=$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .test' "$list")
    last=""; all=1; hit=""
    kept=$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .kept == true' "$list")
    [ "$kept" != true ] || hit=1
    back=""
    for i in $(jq -r --arg id "$id" '.tasks | to_entries[] | select(.value.item == $id) | .key + 1' "$d/plan.json"); do
      last="$i"; m="$d/build-task-$i.proved"
      if [ ! -s "$m" ]; then all=""; back="$i"; continue; fi
      # A trunk merge proves no test and cannot be made twice: it is never the task sent back.
      case "$(jq -r '.pair // ""' "$m" 2>/dev/null)" in merge:*) ;; *) back="$i" ;; esac
      jq -e --arg f "$test" '((.answer.testFirst.test.file // .answer.testOnly.test.file // "") | ltrimstr("./")) == ($f | ltrimstr("./"))' "$m" >/dev/null 2>&1 && hit=1
      # A deferred test counts for its file only once the task the plan named for it is on record.
      dn=$(_driver_build_defers_to "$d/plan.json" "$(jq -c '.task' "$m" 2>/dev/null)")
      [ "${dn:-0}" -gt 0 ] && [ -s "$d/build-task-$dn.proved" ] \
        && jq -e --arg f "$test" '((.answer.testDeferred.test.file // "") | ltrimstr("./")) == ($f | ltrimstr("./"))' "$m" >/dev/null 2>&1 && hit=1
    done
    pass=false
    if [ -z "$last" ] && [ "$kept" = true ]; then pass=true
    elif [ -n "$last" ] && [ -n "$all" ]; then
      if [ -n "$hit" ]; then pass=true
      elif [ -z "$back" ] && _driver_build_branch_carries "$t" "$test"; then
        # A resumed branch already holds the item's test from an earlier round, and the merge is all that
        # was left. Self-check's changed-only tests run that file on this head and block the push on red.
        pass=true
        driver_say "   build: $id — its only task merged the trunk; $test is this branch's own, so self-check's tests prove it"
      elif [ -z "$back" ]; then
        # Every task of the item only merged the trunk: no try can prove its test, so no round is spent.
        printf '%s passes only when its steps pass in %s, and its only task(s) merge the trunk, which proves no test: the plan needs a task for %s that proves that file (testFirst or testOnly)\n' "$id" "$test" "$id" >> "$d/build-list.unbuildable"
        driver_say "✋ build: $(tail -1 "$d/build-list.unbuildable")"
        stuck=1
      else
        printf '%s passes only when its steps pass in %s, and no task of it proved that file: prove it in testFirst.test.file\n' "$id" "$test" > "$d/build-task-$back.refused"
        rm -f "$d/build-task-$back.proved"
        driver_say "✋ build: $(cat "$d/build-task-$back.refused")"
      fi
    fi
    [ "$pass" = true ] || fails=$((fails+1))
    feature_list_set_pass "$list" "$id" "$pass" > "$list.tmp" && mv "$list.tmp" "$list"
  done
  if [ "$fails" -gt 0 ]; then
    driver_say "   build: $((total - fails)) of $total feature list item(s) pass"
    [ -z "$stuck" ] || return 2
    return 1
  fi
  driver_say "   build: all $total feature list item(s) pass"
  [ "$before" = "$(jq -c '[.items[].passes]' "$list")" ] || \
    swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(feature_list_comment "$list")" >/dev/null 2>&1 || true
  return 0
}

# _driver_build_in <n> <list> — 0 when <n> is one of the space-separated <list>.
_driver_build_in() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# _driver_build_mark_proved <marker> <plan-task> <answer> <pair> <title> <merged> <sha…>
# — what a later pass needs to keep this task without building it again: the plan
# entry it was proved against, the answer, and the commits that have to stay on the branch.
_driver_build_mark_proved() {
  local m="$1" task="$2" ans="$3" pair="$4" title="$5" merged="$6" proof="null"; shift 6
  # `answer` is the session's own report (its testFirst block, outputs included): ship
  # writes the pull request from it, as reported. `proof` is only what the driver read
  # itself: the files of a trunk merge resolved by hand.
  [ ! -s "$m.proof" ] || proof=$(jq -c . "$m.proof" 2>/dev/null) || proof="null"
  jq -n --argjson task "$task" --slurpfile a "$ans" --arg pair "$pair" --arg title "$title" \
    --argjson merged "$merged" --argjson proof "${proof:-null}" --args \
    '{task: $task, answer: $a[0], pair: $pair, title: $title, merged: $merged, proof: $proof,
      commits: [$ARGS.positional[] | select(. != "")]}' "$@" > "$m" 2>/dev/null || rm -f "$m"
}

# _driver_build_keepable <ticket> <repo> <ntasks> — the task numbers a pass can keep,
# space-separated. A task is kept when it was proved on an earlier pass, against the
# same plan entry, and every commit that proved it is still on the branch. Everything
# else is built again — and so is each LATER task whose files overlap one being built
# again, because it was proved on top of the code that is about to change.
_driver_build_keepable() {
  local t="$1" repo="$2" n="$3" d i m ok c task touched="" files f keep="" redo
  d="$(driver_state_dir "$t")/steps"
  i=0
  while [ "$i" -lt "$n" ]; do
    task=$(jq -c --argjson i "$i" '.tasks[$i]' "$d/plan.json" 2>/dev/null)
    i=$((i+1))
    m="$d/build-task-$i.proved"
    ok=0
    if [ -s "$m" ] && jq -e --argjson task "$task" '(.task == $task) and (.commits | length > 0)' "$m" >/dev/null 2>&1; then
      ok=1
      for c in $(jq -r '.commits[]' "$m"); do
        git -C "$repo" merge-base --is-ancestor "$c" HEAD 2>/dev/null || { ok=0; break; }
      done
    fi
    files=$(printf '%s' "$task" | jq -r '(.files // [])[] | if type == "object" then (.path // empty) else . end' 2>/dev/null)
    redo=$((1 - ok))
    if [ "$redo" -eq 0 ] && [ -n "$touched" ]; then
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        grep -Fxq -- "$f" <<<"$touched" && { redo=1; break; }
      done <<EOF
$files
EOF
    fi
    if [ "$redo" -eq 1 ]; then
      touched="$touched
$files"
    else
      keep="$keep $i"
    fi
  done
  printf '%s' "${keep# }"
}

# _driver_build_same_proof <pair> <seen> — the title of the earlier task <pair> proved
# (<seen>: one "pair<TAB>title" per line); 1 when no earlier task used it.
_driver_build_same_proof() {
  printf '%s' "$2" | awk -F'\t' -v p="$1" '$1 == p { print $2; f = 1; exit } END { exit !f }'
}

# True when this was the last try. Five, per the approved design's flowchart: a
# loop with no ceiling is a run that never parks and never finishes.
# The park note names each unproved task and its last refusal: the .refused files stay on
# the building machine, which the PM host may not reach.
_driver_build_out_of_tries() {
  [ "$2" -ge "$DRIVER_MAX_BUILD_TRIES" ] || return 1
  local d i=0 title why reasons="" line
  d="$(driver_state_dir "$1")/steps"
  while [ "$i" -lt "${3:-0}" ]; do
    i=$((i+1))
    [ -s "$d/build-task-$i.refused" ] && [ ! -s "$d/build-task-$i.proved" ] || continue
    title=$(jq -r --argjson i "$((i-1))" '.tasks[$i].title // empty' "$d/plan.json" 2>/dev/null)
    why=$(tr '\n' ' ' < "$d/build-task-$i.refused" | sed 's/  */ /g; s/ $//')
    [ "${#why}" -le 300 ] || why="$(printf '%s' "$why" | cut -c1-297)..."
    reasons="$reasons; task $i (${title:-untitled}): $why"
  done
  line="$2 of $DRIVER_MAX_BUILD_TRIES tries used and a task's answer is still sent back"
  [ -z "$reasons" ] || line="$line. Last refusal per task not yet accepted${reasons#;}"
  driver_say "✋ build: $line. Parking."
  driver_state_set "$1" park_note "$line"
  return 0
}
