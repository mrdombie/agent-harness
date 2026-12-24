#!/usr/bin/env bash
# steps/self-check.sh — the gates, run by the driver, read by exit code.
#
#   driver_step_self_check <ticket>
#
# Three rules, each of which has cost this project a shipped defect:
#
#   ONE GATE, ONE COMMAND, AND THE EXIT CODE IS THE VERDICT. A gate batched with
#   anything else reports on the shell reaching that line. A warning list is not
#   a failure and a printed error is not one either — the exit line is.
#
#   EVERY GATE RUNS, INCLUDING THE ONES BEHIND A FAILURE. A group that stops at
#   the first red means "gates pass locally" is only ever true of a prefix, and
#   the gates behind it have never run on this change even once.
#
#   NOTHING CONFIGURED IS A REFUSAL, NOT A PASS. A self-check with no gates
#   reports exactly like a self-check that found nothing wrong. That is the
#   whole failure mode: a protection that did not run looks like one that
#   passed.
#
# The gates themselves are a project fact, read from harness.json's `gates`
# object. The kit names none of them. Two shapes are read, and only two:
#
#   { "local": ["<this project's gate command>", …] }   the documented shape
#   { "<name>": "<command>", … }        a flat map of name to command
#
# `group` and `requiredChecks` ARE NOT COMMANDS and are never run as one. `group`
# names a gate group inside the project's own runner and `requiredChecks` names the
# CI checks a pull request waits on — neither is a shell line. Reading every key as
# a command turned the documented shape into three broken ones: measured on the
# 2026-09-27 trial, `local` exited 127 with ``[: missing `]' ``, `group` with
# `gates:repo: command not found` and `requiredChecks` with `Typecheck + Unit
# tests,: command not found`, so a correctly-configured project was told "3 of 3
# gate(s) red". It failed loudly rather than falsely green, which is the right
# direction to fail in and still the wrong answer.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/state.sh" || exit 1
# _driver_owed: whether a reviewer the push demands is still owed on this diff.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/push-requires.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/format.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/base-red.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ticket-parts.sh" || exit 1
# driver_run_owed_files: what the run commits on its own account, before the gates.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/owed-files.sh" || exit 1

# _driver_ticket_parts <ticket> <tree> <findings> [step] — what the ticket names as its own, held to
# the branch with no model: each file it names as created or changed is on the branch or in
# its diff, and each numbered change item and acceptance item maps to a feature list item
# that passes. The first miss goes to fix named; a second parks named.
# Read by git, so it runs where it is cheapest: before the first review is paid for
# (steps/review.sh), and again here on the finished branch.
_driver_ticket_parts() {
  local t="$1" wt="$2" findings="$3" who="${4:-self-check}" bf out rc=0 misses
  bf="$(driver_state_dir "$t")/steps/self-check.ticket-body.md"
  if ! driver_ticket_view "$t" body '.body // ""' > "$bf" 2>/dev/null; then
    driver_say "   $who: #$t could not be read, so the files and items it names were not held to the branch"
    return "$DRIVER_OK"
  fi
  out=$(ticket_parts_check "$wt" "$bf" "$t" "$(driver_state_dir "$t")/features.json") || rc=$?
  if [ "$rc" -eq 0 ]; then
    driver_say "   $who: every file and item #$t names is on the branch"
    return "$DRIVER_OK"
  fi
  misses=$(printf '%s\n' "$out" | cut -f3 | paste -sd';' - | sed 's/;/; /g')
  driver_say "✋ $who: the branch misses what #$t names — $misses"
  if [ "$(driver_state_count "$t" ticket_miss)" -ge 1 ]; then
    driver_state_set "$t" park_note "the branch still misses what #$t names, after one round back: $misses"
    return "$DRIVER_E_REFUSED"
  fi
  if ! _driver_order_has fix; then
    driver_state_set "$t" park_note "the branch misses what #$t names, and this run has no fix step: $misses"
    return "$DRIVER_E_REFUSED"
  fi
  driver_state_bump "$t" ticket_miss
  printf '%s\n' "$out" | jq -R -s --arg t "$t" '
    [split("\n")[] | select(length > 0) | split("\t") as $r
     # "gate-" first: fix.json takes a gateFixes blockerId only when it starts so, and the fix
     # step matches the answer to this id whole. Without it no answer could name this gate.
     | {id: ("gate-ticket-" + $r[0] + "-" + ($r[1] | gsub("[^A-Za-z0-9._-]"; "-"))), gate: "ticket",
        command: ("#" + $t + " names " + $r[1]), exit: 1,
        output: ($r[2] + ". Deliver it in this change, as the ticket says.")}]' > "$findings" || return "$DRIVER_E_REFUSED"
  git -C "$wt" rev-parse HEAD > "$findings.head" 2>/dev/null
  driver_say "↩ $who: back once with what is missing named"
  return "$DRIVER_E_REWORK"
}

# _driver_note_changelog_skip <ticket> <tree> — the build steps answered `changelog:
# {skipped: <reason>}`, and their commits did not carry the project's skip line: the
# push was refused after review was paid for (trial run of #11168, 2026-10-01). When
# the project's gate accepts ONE branch-wide line (changelog.branchTrailer), the
# driver adds one empty commit carrying `<trailer>: <reason>` — no history is
# rewritten. Only when EVERY build answer reported skipped, and no commit on the
# branch already carries the line.
_driver_note_changelog_skip() {
  local t="$1" wt="$2" trailer all reason base c out
  trailer=$(driver_opt changelog.branchTrailer "")
  [ -n "$trailer" ] || return 0
  all="$(driver_state_dir "$t")/steps/build.all.json"
  [ -s "$all" ] || return 0
  jq -e -s 'length > 0 and all(.[]; ((.changelog.skipped // "") | gsub("\\s"; "")) != "")' "$all" >/dev/null 2>&1 || return 0
  reason=$(jq -r -s '[.[] | .changelog.skipped] | first' "$all" 2>/dev/null | tr '\r\n\t' '   ' \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | cut -c1-200)
  [ -n "$reason" ] || return 0
  base=$(git -C "$wt" merge-base "origin/$INTEGRATION_BRANCH" HEAD 2>/dev/null \
         || git -C "$wt" merge-base "$INTEGRATION_BRANCH" HEAD 2>/dev/null)
  [ -n "$base" ] || return 0
  for c in $(git -C "$wt" rev-list "$base"..HEAD 2>/dev/null); do
    git -C "$wt" log -1 --format=%B "$c" \
      | awk -v t="$trailer:" 'index($0, t) == 1 && substr($0, length(t) + 1) ~ /[^[:space:]]/ { f = 1 } END { exit !f }' && return 0
  done
  # A normal commit: the project's hooks run on it, nothing is skipped.
  out="$(driver_state_dir "$t")/steps/changelog-note.out"
  if ! git -C "$wt" commit -q --only --allow-empty -m "$(driver_opt commit.parkType chore): no changelog for #$t" -m "$trailer: $reason" > "$out" 2>&1; then
    driver_say "✋ self-check: the build answered 'no changelog' and the commit saying so for the branch could not be made — $(tail -2 "$out" | tr '\n' ' ')"
    driver_state_set "$t" park_note "could not commit '$trailer: $reason' for the branch: $(tail -2 "$out" | tr '\n' ' ' | cut -c1-200)"
    return "$DRIVER_E_REFUSED"
  fi
  driver_say "   self-check: every build step answered 'no changelog' — said once for the branch: $trailer: $reason"
  return 0
}

# A RATCHET THAT WENT DOWN IS LOCKED IN, NOT PARKED. A shrink-only ratchet fails when
# its baseline sits ABOVE actual — the build improved things and left the headroom.
# Parked on exactly that on 18 tickets (2026-10-21: "1 entry sits ABOVE actual —
# 2 complexity … of free headroom"), a build that made the code better stopped. The
# driver runs the ratchet's own lowering command, refuses any baseline number that
# rose, commits, and the gate runs again. Never when the output names a rise: that is
# code to fix. The command comes from harness.json first, then from the gate's text:
#   gates.ratchets  [{ "check": "<gate name>",           a name the output carries
#                      "tighten": "<command that lowers it>",
#                      "baseline": ["scripts/…/baseline.json"] }]   optional: only these may change
#   ✗ N entries sit ABOVE actual — … / Lock the cleanup in: <cmd>
#   ✗ N baseline entries name things that no longer exist / Drop the entries: <cmd>
#   Lock the progress in: run `<cmd>` and commit …
# _driver_ratchet_tighten <ticket> <tree> <gate output> <label> — 0 when it committed
# a lowered baseline and the gate should run again. 1 otherwise; when the failure was
# only headroom and nothing lowered it, the reason is appended to the output, so the
# fix round reads it.
DRIVER_RATCHET_CMD_RE='^(npm|pnpm|yarn|bun) run [A-Za-z0-9:._/-]+( --)?( --[A-Za-z][A-Za-z-]*)+$'
DRIVER_RATCHET_RISE_RE='(^|[[:space:]])(ROSE|GREW)([[:space:](.:]|$)|RISEN|new violation'

# _driver_ratchet_cmds <output> — the lowering commands: each gates.ratchets entry
# whose check the output names, then each one the output prints. One per line.
_driver_ratchet_cmds() {
  local out="$1" chk tcmd
  {
    while IFS=$'\t' read -r chk tcmd; do
      [ -n "$chk" ] && [ -n "$tcmd" ] || continue
      grep -qF -- "$chk" "$out" && printf '%s\n' "$tcmd"
    done <<EOS
$(jq -r '(.gates.ratchets // []) | if type == "array" then .[] | select(type == "object") | "\(.check // "")\t\(.tighten // "")" else empty end' "$HARNESS_CFG" 2>/dev/null)
EOS
    # A printed command loses a leading "run ", its backticks and a note after it.
    sed -nE 's/^.*(Lock the (cleanup|progress) in|Drop the entries):[[:space:]]+//p' "$out" \
      | sed -E -e 's/^run[[:space:]]+//' -e 's/`//g' -e 's/[[:space:]]{2,}.*$//' -e 's/[[:space:]]+and commit .*$//' -e 's/[[:space:]]*$//' \
      | grep -E "$DRIVER_RATCHET_CMD_RE"
  } | awk 'NF && !seen[$0]++'
}

# _driver_baseline_raised <tree> <file> — prints what rose and returns 0 when the
# working copy of a baseline holds any number above HEAD's, or anything new. JSON:
# every numeric leaf is held to HEAD's at the same path (a new key counts from 0),
# and every other leaf must already be there. Any other file may only lose lines.
_driver_baseline_raised() {
  local wt="$1" f="$2" old new up adds
  if ! old=$(git -C "$wt" show "HEAD:$f" 2>/dev/null); then
    printf '%s is new' "$f"; return 0
  fi
  [ -f "$wt/$f" ] || return 1
  new=$(cat "$wt/$f")
  if jq -e . >/dev/null 2>&1 <<<"$old" && jq -e . >/dev/null 2>&1 <<<"$new"; then
    up=$(jq -rn --argjson o "$old" --argjson n "$new" '
      def leaves($d): [$d | paths(scalars) as $p | {p: $p, v: ($d | getpath($p))}];
      def shape: map(select(.v | type != "number") | {p: (.p | map(select(type == "string"))), v});
      (leaves($o) | map(select(.v | type == "number") | {key: (.p | tojson), value: .v}) | from_entries) as $on
      | ( [leaves($n)[] | select(.v | type == "number") | select(.v > ($on[.p | tojson] // 0))
            | "\(.p | map(tostring) | join(".")): \($on[.p | tojson] // "none") → \(.v)"]
          + [ (leaves($n) | shape) - (leaves($o) | shape) | .[] | "\(.p | join(".")): added \(.v | tostring)"] )
      | .[:5] | join("; ")') || { printf '%s could not be compared' "$f"; return 0; }
    [ -n "$up" ] || return 1
    printf '%s (%s)' "$f" "$up"; return 0
  fi
  adds=$(git -C "$wt" diff --numstat HEAD -- "$f" 2>/dev/null | awk '{s += $1} END {print s + 0}')
  [ "${adds:-0}" -eq 0 ] && return 1
  printf '%s gained %s line(s)' "$f" "$adds"; return 0
}

_driver_ratchet_tighten() {
  local t="$1" wt="$2" out="$3" label="$4" cmds c ran="" log
  [ -f "$out" ] || return 1
  grep -qE 'ABOVE actual|no longer exist|free headroom|Lock the (cleanup|progress) in' "$out" || return 1
  # A lowering command is a ratchet run, and under gates.localOnly every ratchet is CI's.
  if driver_gates_local_only; then
    driver_say "   ratchet: $label — gates.localOnly: no ratchet runs here; CI runs it"
    return 1
  fi
  if grep -qE "$DRIVER_RATCHET_RISE_RE" "$out"; then
    driver_say "   ratchet: $label — a ratchet has slack to lock in, but one also ROSE; that is code to fix, so nothing is tightened"
    return 1
  fi
  cmds=$(_driver_ratchet_cmds "$out")
  if [ -z "$cmds" ]; then
    driver_say "   ratchet: $label — only headroom, but harness.json gates.ratchets names no tighten command for it and the gate printed none; it goes to fix"
    printf '\nharness: this ratchet failed only on headroom (the code improved). harness.json gates.ratchets names no tighten command for it: lower its baseline to the actual numbers above, never raise one.\n' >> "$out"
    return 1
  fi
  local before after changed allowed why="" f r
  before=$(git -C "$wt" diff --name-only HEAD 2>/dev/null | sort)
  log="$(driver_state_dir "$t")/steps/ratchet-tighten.out"; : > "$log"
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    driver_say "   ratchet: $label — a ratchet sits above actual; locking the improvement in: $c"
    ( cd "$wt" && driver_run_project "${DRIVER_CMD_TIMEOUT:-900}" "$c" ) >> "$log" 2>&1 && ran="$ran${ran:+, }$c"
  done <<EOS
$cmds
EOS
  [ -n "$ran" ] || { driver_say "   ratchet: $label — the lowering command failed: $(tail -2 "$log" | tr '\n' ' ')"; return 1; }
  # Only what the command changed is committed: anything already dirty is not swept in.
  after=$(git -C "$wt" diff --name-only HEAD 2>/dev/null | sort)
  changed=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed '/^$/d')
  [ -n "$changed" ] || { driver_say "   ratchet: $label — the lowering command changed nothing"; return 1; }
  local files=(); while IFS= read -r c; do files+=("$c"); done <<<"$changed"
  # NEVER LOOSENED. Every number in every file it changed went down or stayed; else
  # the files go back to HEAD (they were clean before it ran) and the red goes to fix.
  allowed=$(jq -r '[(.gates.ratchets // [])[]? | select(type == "object") | (.baseline // empty) | if type == "array" then .[] else . end] | .[]' "$HARNESS_CFG" 2>/dev/null)
  for f in "${files[@]}"; do
    if [ -n "$allowed" ] && ! grep -qFx -- "$f" <<<"$allowed"; then why="$why${why:+; }$f is not a baseline gates.ratchets names"; continue; fi
    r=$(_driver_baseline_raised "$wt" "$f") && why="$why${why:+; }$r"
  done
  if [ -n "$why" ]; then
    git -C "$wt" checkout -q HEAD -- "${files[@]}" >> "$log" 2>&1
    driver_say "✋ ratchet: $label — the lowering command would RAISE a baseline ($why); refused and put back, so the red goes to fix"
    printf '\nharness: the ratchet tighten (%s) was refused — it would raise a baseline: %s. A baseline only goes down.\n' "$ran" "$why" >> "$out"
    return 1
  fi
  if ! ( cd "$wt" && git commit -q -m "$(driver_opt commit.parkType chore): lock in the lower ratchet baseline for #$t" -m "Ran: $ran" -- "${files[@]}" ) >> "$log" 2>&1; then
    driver_say "   ratchet: $label — the lowered baseline could not be committed: $(tail -2 "$log" | tr '\n' ' ')"
    return 1
  fi
  driver_say "   ratchet: $label — lowered baseline committed; running it again"
  return 0
}

# A GATE THAT FAILED ON THE MACHINE IS RUN AGAIN, NOT ASKED ABOUT. #13044 (2026-10-20):
# the changed-tests gate was killed under load, then failed on one test outside the
# change that passes alone — and the fix step asked the PM "re-run it, yes or no?". Two
# shapes are the machine's, not the change's:
#   - the gate was killed (exit 137 or 143: SIGKILL, SIGTERM);
#   - every failing test file it names is outside the files this branch changed.
# _driver_gate_load_fault <tree> <rc> <output> — 0 for either, with DRIVER_LOAD_WHY set.
_driver_gate_load_fault() {
  local wt="$1" rc="$2" out="$3" failing branch f inside=0 n=0
  DRIVER_LOAD_WHY=""
  case "$rc" in
    137|143) DRIVER_LOAD_WHY="the gate was killed (exit $rc)"; return 0 ;;
  esac
  [ -f "$out" ] || return 1
  # Test files on a failure line (vitest/jest `FAIL  x.test.ts`, `×`, `✗`), colour stripped.
  failing=$(perl -pe 's/\e\[[0-9;]*[A-Za-z]//g' "$out" 2>/dev/null \
    | grep -E '(^|[[:space:]])(FAIL|×|✗|✕)[[:space:]]' \
    | grep -oE '[A-Za-z0-9_@./-]+\.(test|spec)\.[cm]?[jt]sx?' | sed 's#^\./##' | awk '!seen[$0]++')
  [ -n "$failing" ] || return 1
  branch=$(driver_branch_files "$wt") || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$((n+1))
    grep -Fxq -- "$f" <<<"$branch" && { inside=1; break; }
    # A path printed relative to a package root still names a branch file.
    grep -Eq "(^|/)$(printf '%s' "$f" | sed 's/[.[\*^$/]/\\&/g')\$" <<<"$branch" && { inside=1; break; }
  done <<EOF
$failing
EOF
  [ "$inside" -eq 0 ] && [ "$n" -gt 0 ] || return 1
  # OUTSIDE THE DIFF IS NOT PROOF OF LOAD. A test the branch never touched still runs the
  # code the branch changed (2026-12-10: an eval file outside a change failed on assertions
  # and passed on the trunk; called load twice, the change went unfixed). An assertion is
  # what the code did, never what the machine did: that red is the change's.
  local plain
  plain=$(perl -pe 's/\e\[[0-9;]*[A-Za-z]//g' "$out" 2>/dev/null)
  if grep -Eq 'AssertionError|expected .+ to (deeply )?(equal|be|match|contain|have|include)|^[[:space:]]*- Expected' <<<"$plain"; then
    return 1
  fi
  DRIVER_LOAD_WHY="every failing test ($(printf '%s' "$failing" | tr '\n' ' ' | sed 's/ $//' | cut -c1-200)) is outside this change"
  return 0
}

# A DATABASE TIMEOUT IN A TEST THE CHANGE DID NOT TOUCH IS THE DATABASE'S LOAD, NOT A RED.
# 2026-10-24: a calendar change was refused at self-check twice, and the retry gave up, on
# two agent test files it never touched, each "Transaction API error: timed out"; the same
# two files failed the same way for four other unrelated tickets that day. So when the
# output carries a database or transaction timeout and every failing test file is outside
# the change, each one is run once more, alone; all green, the red was the load's.
# A local service that refused the connection (Redis stopped on the machine, 2026-11-16)
# reads the same way: green alone once it is back, the red was the machine's.
DRIVER_DB_TIMEOUT_RE="${DRIVER_DB_TIMEOUT_RE:-Transaction API error|Transaction already closed|Unable to start a transaction|timed out fetching a new connection|Timed out fetching a new connection|Can.t reach database server|canceling statement due to statement timeout|deadlock detected|Connection terminated unexpectedly|P1001|P2024|P2028|ECONNREFUSED|Command timed out|Connection is closed}"
# _driver_gate_db_flake <tree> <output> <secs> — 0 when that holds and every file passed alone
# (DRIVER_FLAKE_FILES names them); 1 otherwise, and the red is read as before.
# A test that ran out of its own clock on a loaded machine reads the same way (2026-11-16:
# two rework rounds on a 20 s timeout in a scan test the change never touched).
DRIVER_DB_TIMEOUT_RE="$DRIVER_DB_TIMEOUT_RE|${DRIVER_TEST_TIMEOUT_RE:-Test timed out in [0-9]+ ?ms|Hook timed out in [0-9]+ ?ms}"
# _driver_gate_only_timeouts <output> <test file> — 0 when every failure the runner printed for
# the file is the test's own clock: the first line under its FAIL line (or under a run of them,
# as vitest groups one error) says so. Anything else there, or no such line, is 1.
_driver_gate_only_timeouts() {
  FT_FILE="$2" FT_RE="${DRIVER_TEST_TIMEOUT_RE:-Test timed out in [0-9]+ ?ms|Hook timed out in [0-9]+ ?ms}" perl -ne '
    s/\e\[[0-9;]*[A-Za-z]//g; next unless /\S/;
    if (/^\s*FAIL\s/) { $mine ||= m{(^|[\s/])\Q$ENV{FT_FILE}\E(\s|$)}; next }
    if ($mine) { $n++; $bad++ unless /$ENV{FT_RE}/; $mine = 0 }
    END { exit(($n && !$bad) ? 0 : 1) }' "$1" 2>/dev/null
}
# 2026-12-03: three builds on a full Mac went back to fix on 28 failed tests, all 28 of them
# timeouts. One timed-out file the change had touched was enough to skip the run alone. Such a
# file is now run alone too when nothing but its clock failed. A run alone that times out is
# taken once more. A file that fails alone, or failed on anything else, is still the change's.
_driver_gate_db_flake() {
  local wt="$1" out="$2" secs="$3" failing branch f cmd
  DRIVER_FLAKE_FILES=""
  [ -f "$out" ] || return 1
  grep -Eq -- "$DRIVER_DB_TIMEOUT_RE" <<<"$(perl -pe 's/\e\[[0-9;]*[A-Za-z]//g' "$out" 2>/dev/null)" || return 1
  failing=$(_driver_base_failing_tests "$out" "$wt"); [ -n "$failing" ] || return 1
  branch=$(driver_branch_files "$wt" 2>/dev/null) || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    printf '%s\n' "$branch" | awk -v f="$f" '$0 == f || (length($0) > length(f) && substr($0, length($0) - length(f)) == "/" f) { h = 1 } END { exit !h }' || continue
    _driver_gate_only_timeouts "$out" "$f" || return 1
  done <<<"$failing"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    cmd=$(_driver_base_test_cmd "$wt" "$f") || return 1
    ( cd "$wt" && driver_run_project "$secs" "$cmd" ) > "$out.alone" 2>&1 && continue
    _driver_gate_only_timeouts "$out.alone" "$f" \
      && ( cd "$wt" && driver_run_project "$secs" "$cmd" ) > "$out.alone" 2>&1 && continue
    rm -f "$out.alone"; return 1
  done <<<"$failing"
  rm -f "$out.alone"
  DRIVER_FLAKE_FILES=$(printf '%s' "$failing" | tr '\n' ' ' | sed 's/ $//')
  return 0
}

# The compiler's or runner's own error lines when it printed any, else the tail.
_driver_gate_lines() { # <file>
  local l
  l=$(grep -E 'error TS[0-9]+|(^|[[:space:]])(error|Error|FAIL)[:[:space:]]' "$1" 2>/dev/null | head -3)
  [ -n "$l" ] || l=$(tail -3 "$1" 2>/dev/null)
  printf '%s' "$l" | tr '\n' ' ' | tr -s ' ' | cut -c1-400
}

# A GATE THAT CANNOT FIND A PACKAGE THE BRANCH DECLARES IS A STALE INSTALL, NOT A RED.
# #12858 (2026-10-20): develop added @axe-core/playwright, the branch merged develop, and
# its node_modules — built before the merge — never got the new entry, so self-check
# failed on "Cannot find module '@axe-core/playwright'" and sent it to fix.
# _driver_missing_dep <tree> <output> — prints the package a "Cannot find module/package"
# line names, when the tree's root or a workspace package.json declares it. 1 otherwise.
_driver_missing_dep() {
  local wt="$1" out="$2" spec name f
  [ -f "$out" ] || return 1
  while IFS= read -r spec; do
    case "$spec" in ''|.*|/*|node:*) continue ;; esac
    case "$spec" in
      @*/*) name=$(printf '%s' "$spec" | cut -d/ -f1-2) ;;
      *) name=${spec%%/*} ;;
    esac
    for f in "$wt/package.json" "$wt"/*/package.json "$wt"/*/*/package.json; do
      case "$f" in */node_modules/*) continue ;; esac
      [ -f "$f" ] || continue
      if jq -e --arg n "$name" '[.dependencies, .devDependencies, .optionalDependencies, .peerDependencies]
           | map(select(type == "object") | has($n)) | any' "$f" >/dev/null 2>&1; then
        printf '%s' "$name"; return 0
      fi
    done
  done <<EOF
$(perl -ne 's/\e\[[0-9;]*[A-Za-z]//g; print "$1\n" while /Cannot find (?:module|package) [\x27"`]([^\x27"`\s]+)[\x27"`]/g' "$out" 2>/dev/null | awk '!seen[$0]++')
EOF
  return 1
}

_driver_order_has() { case " ${DRIVER_STEPS:-} " in *" $1 "*) return 0 ;; esac; return 1; }

# A GATE'S TIME LIMIT FOLLOWS THE MACHINE. cmdTimeout is what a gate takes on a quiet
# Mac; with five or six builds sharing it, `changed 3` ran past 900s three times on
# 2026-10-20 and each parked a build that was fine (#12801, #12563, #12782). The limit
# is scaled by load per core, between 1x and DRIVER_GATE_TIMEOUT_MAX_SCALE (3x).
# _driver_gate_scale — the factor; _driver_gate_secs [factor] — the limit in seconds.
_driver_gate_scale() {
  local load cores max="${DRIVER_GATE_TIMEOUT_MAX_SCALE:-3}" f
  load=$(swarm_load 2>/dev/null); cores=$(swarm_cores 2>/dev/null)
  case "$load" in ''|*[!0-9]*) load=0 ;; esac
  case "$cores" in ''|*[!0-9]*|0) cores=1 ;; esac
  case "$max" in ''|*[!0-9]*|0) max=3 ;; esac
  f=$(( (load + cores - 1) / cores ))
  [ "$f" -ge 1 ] || f=1
  [ "$f" -le "$max" ] || f=$max
  printf '%s' "$f"
}
_driver_gate_secs() {
  case "${DRIVER_CMD_TIMEOUT:-}" in ''|*[!0-9]*|0) printf '%s' "${DRIVER_CMD_TIMEOUT:-}"; return ;; esac
  printf '%s' $(( DRIVER_CMD_TIMEOUT * ${1:-$(_driver_gate_scale)} ))
}

# _driver_gate_quiet_retry <label> <secs> — a gate ran past its limit: give the slot
# back, wait until the machine is quiet, take a slot again. Sets DRIVER_GATE_RETRY_SECS
# to the second try's limit: twice the base at least, scaled by the load then.
_driver_gate_quiet_retry() {
  local label="$1" secs="$2" s2 mem
  mem=$(_driver_gate_mem_tight) && mem=", with the machine out of memory ($mem)"
  driver_say "⏳ self-check: $label did not return within ${secs}s (load $(swarm_load 2>/dev/null || echo ?) on $(swarm_cores 2>/dev/null || echo ?) cores${mem}) — waiting for a quieter moment, then running it once more. A timeout is not a red gate."
  machine_gate_release
  machine_gate_wait_load 0 || return $?
  machine_gate_acquire 0 "self-check #${DRIVER_TICKET:-?}" || return $?
  s2=$(_driver_gate_secs)
  case "$s2" in ''|*[!0-9]*) DRIVER_GATE_RETRY_SECS="$s2"; return 0 ;; esac
  [ "$s2" -ge $(( DRIVER_CMD_TIMEOUT * 2 )) ] || s2=$(( DRIVER_CMD_TIMEOUT * 2 ))
  DRIVER_GATE_RETRY_SECS="$s2"
}

# _driver_selfcheck_moot <ticket> — the wait for the machine ended without a gate slot:
# back on the queue, self-check open, nothing parked.
_driver_selfcheck_moot() {
  local t="$1"
  machine_gate_release
  driver_say "⏳ self-check: #$t's wait for the machine ended before the gates could run. Back on the queue, from self-check."
  driver_state_set "$t" park_note "self-check's wait for the machine ended before the gates ran"
  driver_state_reopen "$t" self-check
  return "$DRIVER_E_REQUEUE"
}

# _driver_gate_watched <cmd…> — run it with memory sampled while it runs. DRIVER_GATE_MEM is
# the shortage seen then, empty when there was none.
_driver_gate_watched() {
  local rc=0
  declare -F machine_gate_mem_watch_start >/dev/null 2>&1 && machine_gate_mem_watch_start 2>/dev/null
  "$@" || rc=$?
  DRIVER_GATE_MEM=$(machine_gate_mem_watch_stop 2>/dev/null) || DRIVER_GATE_MEM=""
  return "$rc"
}
_driver_gate_run() { ( cd "$1" && driver_run_project "$2" "$3" ); } # <tree> <secs> <cmd>

# _driver_gate_mem_tight — the memory shortage seen while the last gate command ran.
_driver_gate_mem_tight() {
  [ -n "${DRIVER_GATE_MEM:-}" ] || return 1
  printf '%s' "$DRIVER_GATE_MEM"
}

# _driver_gate_timed_out <label> <secs> <cmd> <loaded> — the second try ran out too.
# On a loaded or out-of-memory machine that is the machine, not the change: the run
# goes back on the queue (DRIVER_E_BUSY). On a quiet one it is a command that does
# not return: a park.
_driver_gate_timed_out() {
  local label="$1" secs="$2" cmd="$3" loaded="$4" mem
  if mem=$(_driver_gate_mem_tight); then
    driver_say "⏳ self-check: $label did not return within ${secs}s on the second try either: the machine was out of memory ($mem) — back on the queue, not parked."
    driver_state_set "$DRIVER_TICKET" park_note "the '$label' gate did not return within ${secs}s twice: the machine was out of memory ($mem): $cmd"
    return "$DRIVER_E_BUSY"
  fi
  if [ "$loaded" -eq 1 ]; then
    driver_say "⏳ self-check: $label did not return within ${secs}s on the second try either, with the machine loaded — back on the queue for a quieter machine, not parked."
    driver_state_set "$DRIVER_TICKET" park_note "the '$label' gate did not return within ${secs}s twice while the machine was loaded: $cmd"
    return "$DRIVER_E_BUSY"
  fi
  driver_say "✋ self-check: $label ran out of time twice (over ${secs}s) on a quiet machine. A gate that does not return is not a gate that passed."
  driver_state_set "$DRIVER_TICKET" park_note "the '$label' gate did not return within ${secs}s, twice, on a quiet machine: $cmd"
  return "$DRIVER_E_TIMEOUT"
}

# THE PUSH'S OWN CHECKS. On 2026-10-17 self-check said "3 gate(s) green" and the
# push then refused on one of the 77 checks the project's pre-push runs: the work
# parked after review was paid for, on a finding the fix step never saw (#236). So
# the push verification is a gate here too, and its red goes to fix like any other.
#
#   gates.prePush   a command   run it, as the other gates run
#                   false       off, and said
#                   absent      the tree's own pre-push hook, run the way `git push`
#                               runs it: remote and url as arguments, the ref line
#                               on stdin
#   gates.prePushOwed  a command  run in its place while a reviewer the push demands
#                                 is still owed: the push's checks minus that verdict
#
# A TRIAL, NOT A PUSH. SIGNOFF_GUARD_DRYRUN=1 tells the sign-off guard to refuse
# without its side effects (the hold back on, a comment, a notice) for a head that
# was never pushed.
#
# _driver_prepush <ticket> <tree> <out> [key] — its exit code; 0 with DRIVER_PREPUSH_DID
# "none" or "off" when there was nothing to run. DRIVER_PREPUSH_CMD names what ran.
_driver_prepush() {
  local t="$1" wt="$2" out="$3" key="${4:-prePush}" ptype top hook branch head rsha url rc=0
  DRIVER_PREPUSH_DID=ran; DRIVER_PREPUSH_CMD=""
  ptype=$(jq -r --arg k "$key" '.gates[$k] | type' "$HARNESS_CFG" 2>/dev/null)
  case "$ptype" in
    string)
      DRIVER_PREPUSH_CMD=$(jq -r --arg k "$key" '.gates[$k]' "$HARNESS_CFG")
      if [ -z "$(printf '%s' "$DRIVER_PREPUSH_CMD" | tr -d '[:space:]')" ]; then
        printf 'harness.json gates.%s is an empty command\n' "$key" > "$out"; return 127
      fi
      ( cd "$wt" && export SIGNOFF_GUARD_DRYRUN=1 && driver_run_project "${DRIVER_GATE_SECS:-$DRIVER_CMD_TIMEOUT}" "$DRIVER_PREPUSH_CMD" ) > "$out" 2>&1 || rc=$?
      return "$rc" ;;
    boolean)
      if [ "$(jq -r --arg k "$key" '.gates[$k]' "$HARNESS_CFG")" = false ]; then DRIVER_PREPUSH_DID=off; return 0; fi
      printf 'harness.json gates.%s is true, which names no command (a command, or false)\n' "$key" > "$out"; return 127 ;;
    null) ;;
    *) printf 'harness.json gates.%s is a %s; it takes a command or false\n' "$key" "${ptype:-unreadable value}" > "$out"; return 127 ;;
  esac
  top=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) || top="$wt"
  # Unset hooks resolve to no pre-push at all, which would read as "nothing to verify".
  if [ -d "$top/.husky" ] && ! driver_ensure_hooks "$MAIN_REPO" "$wt" >"$out" 2>&1; then return 127; fi
  hook="$(git -C "$wt" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)/pre-push"
  if [ ! -x "$hook" ]; then DRIVER_PREPUSH_DID=none; return 0; fi
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  rsha=$(git -C "$wt" rev-parse -q --verify "refs/remotes/origin/$branch" 2>/dev/null) || rsha=0000000000000000000000000000000000000000
  url=$(git -C "$wt" remote get-url origin 2>/dev/null) || url=origin
  DRIVER_PREPUSH_CMD="the pre-push hook ($hook)"
  printf 'refs/heads/%s %s refs/heads/%s %s\n' "$branch" "$head" "$branch" "$rsha" > "$out.stdin"
  ( cd "$top" && export SIGNOFF_GUARD_DRYRUN=1 && driver_bounded_argv "${DRIVER_GATE_SECS:-$DRIVER_CMD_TIMEOUT}" "$out.stdin" "$hook" origin "$url" ) > "$out" 2>&1 || rc=$?
  rm -f "$out.stdin"
  return "$rc"
}

# _driver_prepush_owed <ticket> <tree> — the review.attest rows still owed on this
# diff, space-separated. The review step records them before self-check; one still
# owed here (a commit since moved the diff) makes a push verification red whatever
# the change, and ship records it again before the push.
_driver_prepush_owed() {
  local t="$1" wt="$2" trunk="" r name owed list=""
  for r in "origin/$INTEGRATION_BRANCH" "$INTEGRATION_BRANCH"; do
    git -C "$wt" rev-parse --verify -q "$r" >/dev/null 2>&1 && { trunk="$r"; break; }
  done
  while IFS=$'\t' read -r name owed; do
    [ -n "$name" ] && [ -n "$owed" ] || continue
    _driver_owed "$t" "$name" "$owed" "$wt" "$trunk" >/dev/null 2>&1 || list="$list $name"
  done <<EOS
$(jq -r '(.review.attest // {}) | if type == "object" then to_entries[] | "\(.key)\t\(if (.value | type) == "string" then .value else (.value.owed // "") end)" else empty end' "$HARNESS_CFG" 2>/dev/null)
EOS
  printf '%s' "${list# }"
}

# _driver_prepush_gate <ticket> <tree> — the push verification as a self-check gate.
# Adds to the caller's ran/failed/redlines/infra and the findings rows; returns
# DRIVER_E_TIMEOUT on a hang, else 0.
_driver_prepush_gate() {
  local t="$1" wt="$2" pout owed prc=0 key=prePush
  pout="$(driver_state_dir "$t")/steps/gate-pre-push.out"
  # A red gate above is fixed first; the push's checks run on a change that passes them.
  if [ "$failed" -gt 0 ]; then
    driver_say "   self-check: pre-push waits — the gates above are red, and their fix comes first"
    return 0
  fi
  owed=$(_driver_prepush_owed "$t" "$wt")
  if [ -n "$owed" ]; then
    if [ "$(jq -r '.gates.prePushOwed | type' "$HARNESS_CFG" 2>/dev/null)" != string ]; then
      driver_say "   self-check: pre-push waits for the push — $owed is owed on this diff, ship records it before the push, and harness.json names no gates.prePushOwed to run without it"
      return 0
    fi
    key=prePushOwed
    driver_say "   self-check: $owed is owed on this diff — running gates.prePushOwed, the push's checks without that verdict"
  fi
  local pscale psecs; pscale=$(_driver_gate_scale); psecs=$(_driver_gate_secs "$pscale")
  DRIVER_GATE_SECS="$psecs" _driver_gate_watched _driver_prepush "$t" "$wt" "$pout" "$key" || prc=$?
  if [ "$prc" -eq 124 ]; then
    _driver_gate_quiet_retry pre-push "$psecs"
    psecs="$DRIVER_GATE_RETRY_SECS"; prc=0
    [ "$(_driver_gate_scale)" -le 1 ] || pscale=2
    DRIVER_GATE_SECS="$psecs" _driver_gate_watched _driver_prepush "$t" "$wt" "$pout" "$key" || prc=$?
    if [ "$prc" -eq 124 ]; then
      pushran=1
      _driver_gate_timed_out pre-push "$psecs" "$DRIVER_PREPUSH_CMD" "$([ "$pscale" -gt 1 ] && echo 1 || echo 0)"
      return $?
    fi
  fi
  case "$DRIVER_PREPUSH_DID" in
    none) driver_say "   self-check: pre-push — this tree has no pre-push hook and harness.json names no gates.prePush"; return 0 ;;
    off)  driver_say "   self-check: pre-push off (gates.$key is false)"; return 0 ;;
  esac
  pushran=1
  if [ "$prc" -ne 0 ] && [ "$prc" -ne 124 ] \
     && { _driver_ratchet_tighten "$t" "$wt" "$pout" pre-push || driver_format_changed "$t" "$wt" "self-check: pre-push"; }; then
    prc=0; DRIVER_GATE_SECS="$psecs" _driver_gate_watched _driver_prepush "$t" "$wt" "$pout" "$key" || prc=$?
  fi
  if [ "$prc" -eq 0 ]; then
    driver_say "   self-check: pre-push ok"
    return 0
  fi
  # THE OWNER'S CALL, NEVER A FINDING: handed to fix, the model could write the
  # pixel-change-after-signoff trailer itself and wave its own change through.
  if driver_signoff_refusal "$t" "$pout"; then
    driver_say "✋ self-check: the owner has signed this PR's screens and this change moves them — nothing goes to fix. $(driver_signoff_line "$pout")"
    return "$DRIVER_E_REFUSED"
  fi
  local pbred
  if [ "$prc" -ne 126 ] && [ "$prc" -ne 127 ] && pbred=$(driver_base_red_gate "$wt" "" "$pout" prepush); then
    DRIVER_BASE_RED_SHA=$(driver_base_red_sha "$wt")
    driver_base_red_say "$t" self-check pre-push "$pbred"
    return 0
  fi
  failed=$((failed+1))
  driver_say "✋ self-check: pre-push failed (exit $prc) — $(_driver_gate_lines "$pout")"
  redlines="$redlines${redlines:+ | }pre-push ($DRIVER_PREPUSH_CMD, exit $prc): $(_driver_push_lines "$pout")"
  case "$prc" in 126|127) infra="$infra pre-push" ;; esac
  jq -cn --arg cmd "$DRIVER_PREPUSH_CMD" --argjson rc "$prc" --arg out "$(_driver_push_tail "$pout")" \
    '{id: "gate-pre-push", gate: "pre-push", command: $cmd, exit: $rc, output: $out}' >> "$findings.rows"
  return 0
}

# The lines a push verification said no with (✗), else the compiler's or the tail.
_driver_push_lines() { # <file>
  local l; l=$(grep -E '✗' "$1" 2>/dev/null | head -3)
  [ -n "$l" ] || l=$(_driver_gate_lines "$1")
  printf '%s' "$l" | tr '\n' ' ' | tr -s ' ' | cut -c1-400
}
# Every ✗ line, then the tail, once each: the finding fix is handed.
_driver_push_tail() { # <file>
  { grep -E '✗' "$1"; tail -40 "$1"; } 2>/dev/null | awk '!seen[$0]++' | cut -c1-400 | head -60
}

# _driver_gate_is_prepush_suite <tree> <command> — 0 when <command> is the suite the tree's
# pre-push hook ends on (its last command line). On 2026-10-22 builds parked asking
# whether to push after verify:push:fast, listed in gates.local, failed in self-check.
_driver_gate_is_prepush_suite() {
  local wt="$1" cmd hook top last
  cmd=$(printf '%s' "$2" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  [ -n "$cmd" ] || return 1
  top=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) || top="$wt"
  hook="$top/.husky/pre-push"
  [ -f "$hook" ] || hook="$(git -C "$wt" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)/pre-push"
  [ -f "$hook" ] || return 1
  last=$(grep -vE '^[[:space:]]*(#|$)' "$hook" 2>/dev/null | tail -1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  # A command the hook runs, not the shell's own words: `exit 1` ends a hook, it is no suite.
  case "$last" in exit*|return*|true|false|fi|done|esac|'}'|:) return 1 ;; esac
  case "$last" in "$cmd"|"$cmd "*) return 0 ;; esac
  return 1
}

driver_step_self_check() { # <ticket>
  local t="${1:?driver_step_self_check: need a ticket}"
  local wt names row name safe cmd rc gtype failed=0 ran=0 pushran=0 empty="" redlines="" infra="" findings gscale gsecs
  local MACHINE_GATE_ON_WAIT="" mrc=0 bred=""
  export DRIVER_TICKET="$t"
  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] || wt="$MAIN_REPO"
  findings="$(driver_state_dir "$t")/steps/self-check.findings.json"
  rm -f "$findings" "$findings.rows" "$findings.head"
  driver_state_set "$t" local_gates_head ""
  # Said before the gates run, and through the ticket's log: each gate's own output goes
  # to a file, so a warning printed inside one is a warning nobody sees.
  driver_check_timeout || true

  # The build's own changelog claim, written where the project's gate reads it.
  local trc=0; _driver_note_changelog_skip "$t" "$wt" || trc=$?
  [ "$trc" -eq 0 ] || return "$trc"

  # WHAT THE RUN ITSELF OWES THE BRANCH, COMMITTED BEFORE A GATE IS PAID FOR
  # (owed-files.sh): the plan it followed and, on a screen change, the capture plan. Ship
  # used to write them after the gates had passed, which moved the head and ran the whole
  # local set again on one build in four (#944). The gates below read the plan the pull
  # request will carry. A filler that refuses the plan is a finding for fix, as from ship.
  trc=0; driver_run_owed_files "$t" "$wt" self-check || trc=$?
  [ "$trc" -eq 0 ] || return "$trc"

  # What the ticket names, before a gate is paid for.
  trc=0; _driver_ticket_parts "$t" "$wt" "$findings" || trc=$?
  [ "$trc" -eq 0 ] || return "$trc"

  # The SHAPE first. `gates` written as a list reads as no names at all, and the
  # "nothing configured" guard below does not fire because the key is there — so one
  # typo in harness.json turned this whole step into a no-op reporting green.
  gtype=$(jq -r '(.gates // {}) | type' "$HARNESS_CFG" 2>/dev/null)
  if [ "$gtype" != "object" ]; then
    driver_say "✋ self-check: harness.json's 'gates' is a ${gtype:-unreadable value}, and this reads an object of name to command."
    driver_state_set "$t" park_note "the gates in harness.json are a ${gtype:-unreadable value}; self-check reads an object of name to command"
    return "$DRIVER_E_REFUSED"
  fi
  # ONE TAB-SEPARATED `name<TAB>command` PER LINE, from whichever shape this project
  # wrote. A command carries spaces and a name does not, so the split is on the tab.
  #
  # CHANGED-ONLY WHEN THE PROJECT SAYS HOW. The kit's standing rule: local checks run
  # what the change touches, and CI runs the whole suite before anything merges. A
  # project's `gates.changed` is that list; `gates.local` is the whole-app form. On
  # the 2026-09-30 trial the whole-app form ran repo-wide lint and typecheck plus 37
  # repo checks for a one-file fix, and failed on a check the change never touched.
  #
  # CI IS THE ONE GATE (the owner, 2026-10-22). With `gates.localOnly: true`, or when
  # `gates.local` holds every `gates.changed` command (or there is no changed list),
  # `gates.local` is THE local set — the fast checks — and self-check runs it and
  # nothing else: no trial of the project's whole pre-push. The full suite runs once,
  # in CI. Without the setting, a `gates.local` that leaves the changed list out is the
  # older whole-app form, and the step runs as it did.
  local localset=""; driver_gates_local_set && localset=1
  # localOnly with no local list would fall through to gates.changed, tests and all.
  if [ -z "$localset" ] && driver_gates_local_only; then
    driver_say "✋ self-check: harness.json sets gates.localOnly but gates.local is not a non-empty list, so there is no local set to run — and gates.changed in its place would run what the setting keeps for CI."
    driver_state_set "$t" park_note "harness.json sets gates.localOnly with no non-empty gates.local list; self-check refuses rather than run gates.changed"
    return "$DRIVER_E_REFUSED"
  fi
  # Run in this shell, not $( ), so DRIVER_GATE_ROWS_FROM survives the call.
  local fromlocal="" rows_f; rows_f=$(mktemp "${TMPDIR:-/tmp}/gate-rows.XXXXXX")
  driver_gate_rows > "$rows_f" || true
  names=$(cat "$rows_f"); rm -f "$rows_f"
  [ "${DRIVER_GATE_ROWS_FROM:-}" = local ] && fromlocal=1
  if [ -z "$names" ]; then
    driver_say "✋ self-check: harness.json configures no local 'gates' command. A check that never ran reports exactly like one that found nothing, so this refuses rather than passing."
    driver_state_set "$t" park_note "harness.json configures no gate command for self-check to run"
    return "$DRIVER_E_REFUSED"
  fi

  # Heavy local work waits for the machine: under the load ceiling, then one gate
  # slot held across every gate. It waits as long as it takes; it never parks.
  . "$KIT_ROOT/scripts/machine-gate.sh" || {
    driver_state_set "$t" park_note "self-check could not load $KIT_ROOT/scripts/machine-gate.sh, so no gate ran"
    return "$DRIVER_E_REFUSED"; }
  { machine_gate_wait_load 0 && machine_gate_acquire 0 "self-check #$t"; } || mrc=$?
  if [ "$mrc" -ne 0 ]; then _driver_selfcheck_moot "$t"; return "$?"; fi

  # MACHINE SETUP, NOT A FIX ROUND: the tree's own install is rebuilt when the branch's
  # lockfile or package.json files moved since it was built (a merge of the trunk). A run
  # with no tree of its own reads the shared checkout, which is never installed into.
  local relinked=0 missing=""
  local rrc=0
  [ "$wt" -ef "$MAIN_REPO" ] || driver_refresh_install "$wt" || rrc=$?
  [ "$rrc" -eq 0 ] || driver_say "   self-check: rebuilding the install in $wt failed — the reason is above. The gates run on it as it is."

  # The branch's files are formatted before any gate reads them: a format check is a
  # command the driver can run, never a finding to send to fix.
  driver_format_changed "$t" "$wt" self-check || true

  # EACH GREEN GATE'S COMMAND AND OUTPUT, for the pull request's proof (scripts/pr-proof.sh).
  local gates_kept; gates_kept="$(driver_state_dir "$t")/steps/self-check.gates.jsonl"
  : > "$gates_kept"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    name=${row%%	*}; cmd=${row#*	}
    # Trimmed before the emptiness test, and a comment is not a command. A
    # placeholder left in harness.json counted as a gate that ran, printed "ok", and
    # took the green count up with it — one keystroke from the empty case.
    case "$(printf '%s' "$cmd" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')" in
      ''|null|'#'*) empty="$empty $name"; continue ;;
    esac
    # THE PUSH'S OWN SUITE IS NEVER A LOCAL GATE: the hook runs it, or skips it on a head
    # the local set passed (HARNESS_LOCAL_GATES_HEAD), and CI runs it once.
    if _driver_gate_is_prepush_suite "$wt" "$cmd"; then
      driver_say "   self-check: $name ($cmd) is the pre-push hook's own suite — not run here; CI runs it"
      continue
    fi
    ran=$((ran+1))
    safe=$(printf '%s' "$name" | tr -cs 'A-Za-z0-9._-' '-')
    # Its own command, its own exit code, nothing batched with it. The limit is
    # scaled by the machine's load, read now.
    gscale=$(_driver_gate_scale); gsecs=$(_driver_gate_secs "$gscale")
    _driver_gate_watched _driver_gate_run "$wt" "$gsecs" "$cmd" > "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>&1
    rc=$?
    if [ "$rc" -eq 124 ]; then
      # Its own outcome, not a red gate: it says nothing about the change. One more
      # try once the machine is quiet, before anything is decided.
      _driver_gate_quiet_retry "$name" "$gsecs" || mrc=$?
      if [ "$mrc" -ne 0 ]; then _driver_selfcheck_moot "$t"; return "$?"; fi
      gsecs="$DRIVER_GATE_RETRY_SECS"
      [ "$(_driver_gate_scale)" -le 1 ] || gscale=2
      _driver_gate_watched _driver_gate_run "$wt" "$gsecs" "$cmd" > "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>&1
      rc=$?
    fi
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] \
       && { _driver_ratchet_tighten "$t" "$wt" "$(driver_state_dir "$t")/steps/gate-$safe.out" "$name" \
            || driver_format_changed "$t" "$wt" "self-check: $name"; }; then
      _driver_gate_watched _driver_gate_run "$wt" "$gsecs" "$cmd" > "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>&1
      rc=$?
    fi
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] \
       && _driver_gate_load_fault "$wt" "$rc" "$(driver_state_dir "$t")/steps/gate-$safe.out"; then
      driver_say "⏳ self-check: $name failed on the machine, not the change — $DRIVER_LOAD_WHY. Waiting for a quieter moment, then running it once more by itself."
      machine_gate_release
      { machine_gate_wait_load 0 && machine_gate_acquire 0 "self-check #$t"; } || mrc=$?
      if [ "$mrc" -ne 0 ]; then _driver_selfcheck_moot "$t"; return "$?"; fi
      gsecs=$(_driver_gate_secs)
      _driver_gate_watched _driver_gate_run "$wt" "$gsecs" "$cmd" > "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>&1
      rc=$?
    fi
    # A package the branch declares that the install does not have: installed again once
    # per run and the gate run again, before it counts as red.
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$relinked" -eq 0 ] \
       && missing=$(_driver_missing_dep "$wt" "$(driver_state_dir "$t")/steps/gate-$safe.out"); then
      relinked=1
      driver_say "⏳ self-check: $name could not find $missing, which this branch's package.json declares — a stale install, not the change. Installing it again (machine setup, not a fix round) and running $name again."
      driver_own_install "$wt" || driver_say "   self-check: the install failed — the reason is above."
      _driver_gate_watched _driver_gate_run "$wt" "$gsecs" "$cmd" > "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>&1
      rc=$?
      # Still missing after the tree's own install from its own lockfile: the lockfile
      # does not name it, or this host cannot fetch it. The machine's, never a fix round.
      if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] \
         && missing=$(_driver_missing_dep "$wt" "$(driver_state_dir "$t")/steps/gate-$safe.out") \
         && [ ! -e "$wt/node_modules/$missing" ]; then
        driver_say "🛑 self-check: machine fault — $wt has no node_modules/$missing after its own install, though this branch declares it. Back on the queue, not sent to fix."
        driver_state_set "$t" park_note "machine fault: $wt has no node_modules/$missing after its own install, though the branch declares it — the lockfile may not name it, or this host could not fetch it; requeue once the install works"
        machine_gate_release
        return "$DRIVER_E_BUSY"
      fi
    fi
    if [ "$rc" -eq 124 ]; then
      # The park question a reader needs is "which command hangs", not "which check failed".
      local trc=0
      _driver_gate_timed_out "$name" "$gsecs" "$cmd" "$([ "$gscale" -gt 1 ] && echo 1 || echo 0)" || trc=$?
      machine_gate_release
      return "$trc"
    elif [ "$rc" -eq 0 ]; then
      driver_say "   self-check: $name ok"
      jq -cn --arg name "$name" --arg cmd "$cmd" \
        --arg out "$(tail -40 "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>/dev/null | LC_ALL=C tail -c 2000)" \
        '{gate: $name, command: $cmd, exit: 0, output: $out}' >> "$gates_kept" 2>/dev/null || true
    elif [ "$rc" -ne 126 ] && [ "$rc" -ne 127 ] \
         && _driver_gate_db_flake "$wt" "$(driver_state_dir "$t")/steps/gate-$safe.out" "$gsecs"; then
      driver_say "↷ self-check: $name — a database or service timeout in $DRIVER_FLAKE_FILES, outside this change or only its test's clock; each passed run again alone, so the red was the database's load. Not counted against this branch, never parked."
      driver_state_set "$t" db_flake "$DRIVER_FLAKE_FILES"
    elif [ "$rc" -ne 126 ] && [ "$rc" -ne 127 ] \
         && bred=$(driver_base_red_gate "$wt" "$cmd" "$(driver_state_dir "$t")/steps/gate-$safe.out"); then
      DRIVER_BASE_RED_SHA=$(driver_base_red_sha "$wt")
      driver_base_red_say "$t" self-check "$name" "$bred"
    else
      failed=$((failed+1))
      driver_say "✋ self-check: $name failed (exit $rc) — $(tail -3 "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>/dev/null | tr '\n' ' ')"
      redlines="$redlines${redlines:+ | }$name (\`$cmd\`, exit $rc): $(_driver_gate_lines "$(driver_state_dir "$t")/steps/gate-$safe.out")"
      # 126/127: the command itself could not run — configuration, not the change.
      case "$rc" in 126|127) infra="$infra $name" ;; esac
      jq -cn --arg id "gate-$safe" --arg name "$name" --arg cmd "$cmd" --argjson rc "$rc" \
        --arg out "$(tail -60 "$(driver_state_dir "$t")/steps/gate-$safe.out" 2>/dev/null | cut -c1-400)" \
        --arg file "$(driver_state_dir "$t")/steps/gate-$safe.out" \
        '{id: $id, gate: $name, command: $cmd, exit: $rc, output: $out, outFile: $file}' >> "$findings.rows"
    fi
  done <<EOS
$names
EOS
  # The push verification last, after every gate above ran whatever it said — unless
  # gates.local is the local set: then the push's checks beyond it are CI's.
  local pgrc=0
  if [ -n "$localset" ]; then
    driver_say "   self-check: the project's whole pre-push is not run here — gates.local is the local set, and CI runs every required check once"
  elif driver_merge_first; then
    driver_say "   self-check: the project's whole pre-push is not run here — merge first (release.mergeFirst): CI runs every required check once"
  else
    _driver_prepush_gate "$t" "$wt" || pgrc=$?
  fi
  if [ "$pgrc" -ne 0 ]; then machine_gate_release; return "$pgrc"; fi
  machine_gate_release

  # NOTHING RAN IS A REFUSAL. Every command empty is the same failure as no gates at
  # all, wearing a configured shape — and it printed "0 gate(s) green" and returned
  # OK, so ship pushed and armed auto-merge on code nothing had checked.
  if [ "$ran" -eq 0 ]; then
    driver_say "✋ self-check: every configured gate has an empty command (${empty# }), so nothing ran. Nothing having run is not everything having passed."
    driver_state_set "$t" park_note "every configured gate has an empty command (${empty# }), so nothing ran"
    return "$DRIVER_E_REFUSED"
  fi
  # AN INSTALL BEHIND ITS LOCKFILE IS THE MACHINE'S, NEVER A FINDING: a fixer may not
  # install, so sent to fix it asked a person. Installed again here, then back on the queue.
  local behind
  if [ "$failed" -gt 0 ] \
     && behind=$(bash "$KIT_ROOT/scripts/builder-install.sh" --behind "$wt" 2>/dev/null); then
    driver_own_install "$wt" || true
    if behind=$(bash "$KIT_ROOT/scripts/builder-install.sh" --behind "$wt" 2>/dev/null); then
      driver_say "🛑 self-check: machine fault — $behind, even after the tree's own install ran again. Never a fix round or a question for a person. Back on the queue, not sent to fix."
      driver_state_set "$t" park_note "machine fault: $behind, after the tree's own install ran again; requeue once the install works on this host"
    else
      driver_say "⏳ self-check: the install in $wt was behind its lockfile and is now installed again — machine setup, not the change. Back on the queue so every gate runs again on it."
      driver_state_set "$t" park_note ""
    fi
    rm -f "$findings.rows"
    return "$DRIVER_E_BUSY"
  fi
  if [ "$failed" -gt 0 ]; then
    driver_say "✋ self-check: $failed of $((ran+pushran)) gate(s) red. The local gate IS the gate — nothing is pushed past it."
    # The failing gates travel with the refusal: a park pointing at a log on the host
    # that ran it is a reason nobody else can read.
    driver_state_set "$t" park_note "$failed of $((ran+pushran)) gate(s) red — $redlines"
    # UP TO DRIVER_MAX_GATE_FIXES FIX ROUNDS, then a park. A gate the model can repair goes to fix with its
    # output as the finding, inside the fix-round ceiling; a second red parks.
    local reds fixes
    reds=$(driver_state_count "$t" selfcheck_red); fixes=$(driver_state_count "$t" fix)
    driver_state_bump "$t" selfcheck_red
    if [ -n "$infra" ]; then
      driver_say "   self-check: not sent to fix —${infra} could not run at all (exit 126/127), which is configuration, not the change."
    elif [ "${reds:-0}" -ge "$DRIVER_MAX_GATE_FIXES" ]; then
      driver_say "   self-check: not sent to fix — $DRIVER_MAX_GATE_FIXES gate fix round(s) are used on this run."
    elif ! _driver_order_has fix; then
      driver_say "   self-check: not sent to fix — this run has no fix step."
    else
      jq -s . "$findings.rows" > "$findings" && rm -f "$findings.rows"
      # The head these reds are of: the fix step hands them on only at that head.
      git -C "$wt" rev-parse HEAD > "$findings.head" 2>/dev/null
      driver_state_set "$t" park_note ""
      driver_say "↩ self-check: $failed red gate(s) go to fix with their output as the findings."
      return "$DRIVER_E_REWORK"
    fi
    rm -f "$findings.rows"
    return "$DRIVER_E_REFUSED"
  fi
  rm -f "$findings.rows"
  # The head the local set passed on: the push tells the project's hook (driver_push).
  [ -z "$fromlocal" ] || driver_state_set "$t" local_gates_head "$(git -C "$wt" rev-parse HEAD 2>/dev/null)"
  driver_say "   self-check: $((ran+pushran)) gate(s) green"
  return "$DRIVER_OK"
}
