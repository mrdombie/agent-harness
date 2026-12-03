#!/usr/bin/env bash
# selfcheck-test-timeout.test.sh — a test that ran out of its own clock ("Test timed out in
# 20000ms") in a file the change did not touch is the machine's load, not a red. On
# 2026-11-16 a change sat four hours in two rework rounds on one such test. Each such file
# is run once more, alone: green, the red is not counted. A file the branch changed is run
# alone too when every failure in it is its clock (2026-12-03); one that fails alone, or failed
# on anything else, still blocks, as does a plain red outside the change.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fix_real_briefs
. "$HERE/../state.sh" || exit 1
ROOT="$(cd "$HERE/../.." && pwd)"
mkdir -p "$STATE/swarm"
CFG0="$HARNESS_CFG_PATH"

# t/agent.test.sh fails while $FIX/busy holds a count above 0 (each run takes one off): on a
# test timeout, or with $FIX/plain on an assertion. Alone, after that, it passes.
mkdir -p "$REPO/t"
cat > "$REPO/t/agent.test.sh" <<SH
n=\$(cat "$FIX/busy" 2>/dev/null || echo 0)
if [ "\$n" -gt 0 ]; then echo \$((n - 1)) > "$FIX/busy"
  [ -f "$FIX/plain" ] && { echo "expected 2, got 3"; exit 1; }
  echo "Error: Test timed out in 20000ms."; exit 1; fi
exit 0
SH
printf 'exit 0\n' > "$REPO/t/other.test.sh"
printf 'rc=0\nfor f in t/*.test.sh; do bash "$f" || { echo "FAIL $f"; rc=1; }; done\nexit $rc\n' > "$REPO/run-tests.sh"
git -C "$REPO" add -A; git -C "$REPO" commit -qm "chore: the tests"
git init -q --bare "$FIX/origin"; git -C "$REPO" remote add origin "$FIX/origin"; git -C "$REPO" push -q origin develop
jq '.gates = {local: ["sh run-tests.sh"]}' "$CFG0" > "$FIX/cfg.json"

branch() { # <ticket> [file to touch] — a branch off the trunk with one commit
  git -C "$REPO" worktree add -q "$FIX/t$1" -b "tkt-$1/work" develop
  printf 'a\n' > "$FIX/t$1/a$1.txt"; [ -z "${2:-}" ] || printf '\n# touched\n' >> "$FIX/t$1/$2"
  git -C "$FIX/t$1" add -A; git -C "$FIX/t$1" -c user.email=t@e.invalid -c user.name=T commit -qm "feat: a"
  driver_state_init "$1" --worktree "$FIX/t$1" --branch "tkt-$1/work"
  fix_issue "$1" OPEN "status:claimed"
}
step() { # <ticket> — self-check from ${SUT_KIT:-the kit}; R_RC its exit, R_OUT its output
  R_RC=0
  R_OUT=$(HARNESS_CFG="$FIX/cfg.json" HARNESS_CFG_PATH="$FIX/cfg.json" bash ${STEP_U:+-uo pipefail} -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT
    . "$1/driver/driver-env.sh" && . "$1/driver/ai-step.sh" && . "$1/driver/steps/self-check.sh" && driver_step_self_check "$2"' \
    _ "${SUT_KIT:-$ROOT}" "$1" 2>&1) || R_RC=$?
}
reset() { rm -f "$FIX/busy" "$FIX/plain" "$STATE/swarm/base-checks.tsv"; : > "$STATE/swarm/develop-red.tsv"; }
findings() { [ -e "$(driver_state_dir "$1")/steps/self-check.findings.json" ] && echo present || echo absent; }

N=800
case_flake() { N=$((N + 1)); reset; echo 1 > "$FIX/busy"; branch "$N"; step "$N"; R="rc=$R_RC findings=$(findings "$N")"; }
case_touched() { N=$((N + 1)); reset; echo 9 > "$FIX/busy"; branch "$N" t/agent.test.sh; step "$N"; R="rc=$R_RC"; }
case_plain() { N=$((N + 1)); reset; echo 1 > "$FIX/busy"; : > "$FIX/plain"; branch "$N"; step "$N"; R="rc=$R_RC"; }

echo "--- a test timeout outside the change, green alone: not counted, never parked ---"
case_flake
want "self-check is green"                    "rc=0 findings=absent" "$R"
want_in "and says why"                        'a database or service timeout in t/agent.test.sh, outside this change or only its test.s clock; each passed run again alone' "$R_OUT"
want "the files are on the record"            "t/agent.test.sh" "$(driver_state_get "$N" db_flake)"
want "never parked"                           "" "$(driver_state_get "$N" park_note)"

echo "--- under set -u, as the driver runs it, the timeout is still the load's ---"
STEP_U=1 case_flake
want "self-check is green under set -u"       "rc=0 findings=absent" "$R"
want_not_in "and no unbound variable"         'unbound variable' "$R_OUT"

# The shape vitest prints: the FAIL line, then the error under it. $FIX/mixed adds an assertion.
cat > "$REPO/t/slow.test.sh" <<SH
n=\$(cat "$FIX/slow" 2>/dev/null || echo 0)
[ "\$n" -gt 0 ] || exit 0
echo \$((n - 1)) > "$FIX/slow"
printf ' FAIL  t/slow.test.sh > a\n FAIL  t/slow.test.sh > b\nError: Test timed out in 20000ms.\n'
[ ! -f "$FIX/mixed" ] || printf ' FAIL  t/slow.test.sh > c\nAssertionError: expected 2 to be 3\n'
exit 1
SH
git -C "$REPO" add -A; git -C "$REPO" commit -qm "chore: the slow test"; git -C "$REPO" push -q origin develop
case_slow() { # <runs it fails> [mixed] — the branch touched the file that times out
  N=$((N + 1)); reset; rm -f "$FIX/mixed"; [ "${2:-}" != mixed ] || : > "$FIX/mixed"
  echo "$1" > "$FIX/slow"; branch "$N" t/slow.test.sh; step "$N"; rm -f "$FIX/slow" "$FIX/mixed"; R="rc=$R_RC findings=$(findings "$N")"
}
echo "--- only its clock failed in a file the change touched: run alone, green is green ---"
case_slow 1; want "green alone: not counted"                 "rc=0 findings=absent" "$R"
want "the file is on the record"              "t/slow.test.sh" "$(driver_state_get "$N" db_flake)"
case_slow 2; want "timed out alone once, then green: not counted" "rc=0 findings=absent" "$R"
case_slow 9; want "never green alone: it goes to fix"        "rc=$DRIVER_E_REWORK findings=present" "$R"
case_slow 1 mixed; want "an assertion failed beside the clock: it goes to fix" "rc=$DRIVER_E_REWORK findings=present" "$R"

echo "--- a test timeout in a file the change touched still blocks ---"
case_touched
want "it goes to fix"                         "rc=$DRIVER_E_REWORK" "$R"
want_not_in "and is not called the load's"    'database timeout in' "$R_OUT"

echo "--- a plain red outside the change, not a timeout, still blocks ---"
case_plain
want "it goes to fix"                         "rc=$DRIVER_E_REWORK" "$R"

KIT="$FIX/kit"
kit_copy() { rm -rf "$KIT"; mkdir -p "$KIT"; cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$KIT/"; }
plant() { # <label> <file under the kit> <exact text to delete>
  kit_copy
  python3 - "$KIT/$2" "$3" <<'PY' || { bad "plant ($1) did not land"; return 1; }
import sys
p, old = sys.argv[1], sys.argv[2]
s = open(p).read()
if s.count(old) != 1: sys.exit(1)
open(p, "w").write(s.replace(old, ""))
PY
  return 0
}
kit_copy
SUT_KIT="$KIT" case_flake; want "the unplanted kit: the load's red is not counted" "rc=0 findings=absent" "$R"
plant "a test timeout is a load pattern" driver/steps/self-check.sh 'DRIVER_DB_TIMEOUT_RE="$DRIVER_DB_TIMEOUT_RE|${DRIVER_TEST_TIMEOUT_RE:-Test timed out in [0-9]+ ?ms|Hook timed out in [0-9]+ ?ms}"
' && { SUT_KIT="$KIT" case_flake; want "planted (no test-timeout pattern): the load's red goes to fix" "rc=$DRIVER_E_REWORK findings=present" "$R"; }

suite_end "$FAILED"
