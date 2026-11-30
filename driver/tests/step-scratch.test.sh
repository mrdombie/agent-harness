#!/usr/bin/env bash
# step-scratch.test.sh — every AI step gets a scratch directory of its own: handed to
# the step's session as TMPDIR and HARNESS_SCRATCH_DIR, there while the session runs,
# and gone when the step returns, whatever it returns. Builders shared /tmp, and one
# ran another build's /tmp/ed2.py inside its own worktree.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../ai-step.sh" || exit 1
export DRIVER_TICKET=101
driver_state_init 101
# The driver's own temp dir for this suite, so every scratch directory is the suite's to count.
export TMPDIR="$FIX/tmp"; mkdir -p "$TMPDIR"
fix_brief plan superpowers:writing-plans
# The ticket is readable: unread, each plan step waits out the read's retries.
fix_issue 101 OPEN ""

# What the agent of the last call saw: its scratch directory, its TMPDIR, and whether
# the directory was there (the fixture's agent writes them down while it runs).
seen() { awk -F'\t' -v c="$1" 'END{print $c}' "$CLAUDE_ENV_LOG"; }
left() { find "$TMPDIR" -maxdepth 1 -name 'hscratch-*' | wc -l | tr -d ' '; }

if suite_case "two step runs, two scratch directories"; then
  fix_ai plan '{"files":["a.sh"],"tests":["a.test.sh"]}' superpowers:writing-plans
  rc=0; driver_ai_step 101 plan >/dev/null 2>&1 || rc=$?
  want "the first step finishes" "0" "$rc"
  one=$(seen 5)
  want_in "it was handed a directory under the driver's temp dir, named for the ticket and the run" \
    "^$TMPDIR/hscratch-101-$$\.[A-Za-z0-9]{6}\$" "$one"
  want "that directory is the session's TMPDIR" "$one" "$(seen 6)"
  want "it is there while the session runs" "there" "$(seen 7)"
  want_in "and the session may edit in it (--add-dir)" "^$one\$" "$(grep -A1 -x -- '--add-dir' "$FIX/claude-args-plan.txt")"
  want "it is gone when the step returns" "0" "$([ -e "$one" ] && echo 1 || echo 0)"

  rc=0; driver_ai_step 101 plan >/dev/null 2>&1 || rc=$?
  two=$(seen 5)
  want "the second step finishes" "0" "$rc"
  want "the second run's directory is its TMPDIR too" "$two" "$(seen 6)"
  want "and was there while it ran" "there" "$(seen 7)"
  want "the two runs had different directories" "1" "$([ -n "$two" ] && [ "$one" != "$two" ] && echo 1 || echo 0)"
  want "the second is gone too" "0" "$([ -e "$two" ] && echo 1 || echo 0)"
  want "nothing is left under the temp dir" "0" "$(left)"
  want "the driver's own TMPDIR is unchanged" "$FIX/tmp" "$TMPDIR"
fi

if suite_case "a step that parks or fails leaves no scratch directory"; then
  fix_ai plan '{"question":"which table owns the org id?"}' superpowers:writing-plans
  rc=0; driver_ai_step 101 plan >/dev/null 2>&1 || rc=$?
  want "a question parks the ticket" "20" "$rc"
  q=$(seen 5)
  want "the parked step had a scratch directory" "there" "$(seen 7)"
  want "and it is gone after the park" "0" "$([ -n "$q" ] && [ ! -e "$q" ] && echo 0 || echo 1)"
  fix_ai plan '{"files":["a.sh"],"tests":["a.test.sh"]}'    # the named skill never ran
  rc=0; driver_ai_step 101 plan >/dev/null 2>&1 || rc=$?
  want "a refused step keeps its own exit code" "21" "$rc"
  r=$(seen 5)
  want "and its scratch directory is gone" "0" "$([ -n "$r" ] && [ ! -e "$r" ] && echo 0 || echo 1)"
  rm -f "$DRIVER_BRIEFS/nobrief.md"
  rc=0; driver_ai_step 101 nobrief >/dev/null 2>&1 || rc=$?
  want "a step that never reached a session keeps its exit code" "$DRIVER_E_NO_BRIEF" "$rc"
  want "nothing is left under the temp dir" "0" "$(left)"
fi

if suite_case "only this run's own directories are removed"; then
  mine=$(driver_step_scratch_make 101)
  want "a made directory exists" "1" "$([ -d "$mine" ] && echo 1 || echo 0)"
  mkdir -p "$FIX/tmp/keep-me" "$FIX/tmp/hscratch-101-1.abcdef"
  driver_step_scratch_drop "$FIX/tmp/keep-me"
  want "a directory with another name is not removed" "1" "$([ -d "$FIX/tmp/keep-me" ] && echo 1 || echo 0)"
  driver_step_scratch_drop "$FIX/tmp/hscratch-101-1.abcdef"
  want "nor another run's scratch directory" "1" "$([ -d "$FIX/tmp/hscratch-101-1.abcdef" ] && echo 1 || echo 0)"
  driver_step_scratch_drop ""
  driver_step_scratch_drop "$mine"
  want "its own is" "0" "$([ -e "$mine" ] && echo 1 || echo 0)"

  # A killed run fires no return: the next step sweeps a dead run's directory, never a live one's.
  live=$PPID   # a process that is alive and is not this run
  ( exit 0 ) & dead=$!; wait "$dead" 2>/dev/null
  mkdir -p "$FIX/tmp/hscratch-55-$live.abcdef" "$FIX/tmp/hscratch-55-$dead.abcdef"
  mine=$(driver_step_scratch_make 101)
  driver_step_scratch_sweep
  want "a dead run's directory is swept" "0" "$([ -e "$FIX/tmp/hscratch-55-$dead.abcdef" ] && echo 1 || echo 0)"
  want "a live run's is kept" "1" "$([ -d "$FIX/tmp/hscratch-55-$live.abcdef" ] && echo 1 || echo 0)"
  want "and so is this run's own, mid-step" "1" "$([ -d "$mine" ] && echo 1 || echo 0)"
  want "and a directory with another name" "1" "$([ -d "$FIX/tmp/keep-me" ] && echo 1 || echo 0)"
  # The run's exit (build-ticket's trap) takes this run's own and nobody else's.
  driver_step_scratch_sweep mine
  want "the run's exit removes its own" "0" "$([ -e "$mine" ] && echo 1 || echo 0)"
  want "and leaves a live peer's" "1" "$([ -d "$FIX/tmp/hscratch-55-$live.abcdef" ] && echo 1 || echo 0)"
  want_in "build-ticket's exit trap calls it" 'driver_step_scratch_sweep mine' "$(grep -E "^trap .* EXIT\$" "$HERE/../build-ticket")"
fi

suite_end "$FAILED"
