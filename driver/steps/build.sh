#!/usr/bin/env bash
# steps/build.sh — the build step, and the one guarantee the driver makes with
# its own hands rather than by asking.
#
#   driver_step_build <ticket>
#
# TEST-FIRST, PROVED. The epic's headline measurement is that test-first was used
# 0 times in 161 runs while every instruction insisted on it. An instruction
# nothing checks is a wish. So the driver does not ask whether the test came
# first — it runs the test against the tree WITHOUT the change and requires it to
# FAIL, then against the tree WITH the change and requires it to PASS.
#
# That is why the build brief has to report, per item, the commit that added the
# test and the commit that made it pass: two commits are what make the claim
# checkable. A single squashed commit cannot be told from a test written
# afterwards, which is exactly the thing being prevented.
#
# It is also why this is not "did the agent say it did TDD". A test that is green
# before the change is the commonest failure in this repo's history — a test
# whose selector matches nothing, whose assertion is true of any tree, or which
# reads a file instead of running the code. All three are GREEN at the base
# commit, and all three fail here.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ai-step.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/format.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/git-actions.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/feature-list.sh" || exit 1

# driver_prove_red_green <repo> <test-file> <test-commit> <impl-commit> <command>
#
#   0  it failed without the change and passed with it
#   1  it passed WITHOUT the change — the test does not test the change
#   2  it still failed WITH the change — the change does not do the job
#   3  the commits could not be read
#   4  a half ran out of time — a hang says nothing about the change
#   5  a proof tree could not be prepared — the measurement was never made
#   6  red then green, and the tree with the change does not type-check
#   7  the command cannot be run as given (a placeholder, no such program) — never run
#   8  the machine's, never the change's: it failed on a missing module from an install behind
#      its lockfile, installed again and taken again, and the install is still behind; or a
#      half ran out of time twice while the machine was out of memory
#   9  a half could not reach the app (no server runs in a proof tree) — never run there
#
# BOTH trees are the reported test file copied into a checkout: the change's PARENT
# for the red half, the change itself for the green half. Two things follow from
# that and neither is incidental.
#
# Checking out the test commit itself would not do — on a branch where the test and
# the change are adjacent that tree is the same tree, and the proof would be of
# nothing.
#
# And the version has to be the REPORTED one in both halves. A test sharpened while
# the change was built is ordinary, and then the change's own tree holds an earlier
# version; running that one measures a different test in each half and attributes
# both answers to the change. A first version that asserts the opposite of the
# change is green before and red after, so the two readings disagree — and the
# wrong one says "still fails with the change" about a change that works.
#
# Unless the test came FIRST and the change edited it. A fix that changes behaviour
# rewrites the sibling cases asserting the old one, in the same file, and the test
# commit's version then fails at the change for those siblings alone. When the test
# commit is an ancestor of the change, the version that lands with the change is the
# one run in both halves: red at the change's parent, green at the change.
# The two proof trees need what the TICKET worktree was given, or a test command
# that resolves through the install — `npx x`, `./node_modules/.bin/x`,
# `npm test` — fails with 127 in both of them. 127 in the second reads as "the
# change does not do the job", the rework burns every try, and the ticket parks.
# On a project with a gitignored install that is every ticket, so this is not a
# nicety: without it the step's whole guarantee is unreachable there.
# 0 prepared · 1 this project's setup could not be run here.
#
# THE EXIT CODE IS READ. Wrapped in `>/dev/null 2>&1 || true` it re-opened the exact
# bug the prepare list exists to close: a failed generate leaves the test command
# resolving through a missing artifact, so it exits 127 in BOTH halves, the second
# 127 reads as "the change does not do the job", the rework loop burns every try, and
# the ticket parks blaming a change that works. The measurement was never made, and a
# measurement that could not be made is not a red.
_driver_proof_install() { # <repo> <tree>
  # Each proof tree gets its own install, cloned from the store for its lockfile: a
  # link to the ticket tree's would resolve its workspace packages to the ticket tree's
  # source, and the red half would run the change.
  driver_own_install "$2" || driver_own_install --fresh "$2" \
    || { DRIVER_PREPARE_WHY="the proof tree $2 could not be given its own install, even installed fresh"; return 1; }
  [ -d "$1/.husky/_" ] && { mkdir -p "$2/.husky"; cp -R "$1/.husky/_" "$2/.husky/_"; }
  _driver_proof_prepare "$2"
}
# _driver_proof_prepare <tree> — worktree.prepare, and once more on a fresh install when it
# fails: a stored install that is not its own lockfile's (no prisma bin, another prisma) is
# the machine's, and parking on it blamed a change the tree did not even hold.
_driver_proof_prepare() {
  # >&2, because the caller is a command substitution: `why=$(driver_prove_red_green …)`.
  # Left on stdout, driver_prepare_worktree's own narration was captured into $why and
  # printed as part of the proof's verdict — and on the refusal path the park note was
  # the same sentence twice, naming a temp tree that had already been deleted.
  driver_prepare_worktree "$1" >&2 && return 0
  local first="$DRIVER_PREPARE_WHY"
  driver_say "   proof: $1 could not be prepared on its install — installing it fresh, once (the driver's setup, not the change)" >&2
  if driver_own_install --fresh "$1" && driver_prepare_worktree "$1" >&2; then
    driver_say "   proof: $1 prepared on a fresh install" >&2
    return 0
  fi
  DRIVER_PREPARE_WHY="it failed again on a fresh install — ${DRIVER_PREPARE_WHY:-$first}"
  return 1
}

# PROOF TREES ARE REUSED ACROSS A RUN'S TASKS. Two fresh trees per proof, each with its
# own `worktree.prepare` (prisma:ensure), were ~30% of proof time on the origin project
# (21 proofs on 23 Oct: 1,672 of 5,676 s). Within one driver run (DRIVER_TICKET, this
# process) the before/after trees stay: a later proof checks the tree out at its commit
# (checkout -f, clean -fd: ignored installs and generated files stay), rebuilds only a
# stale install, and runs worktree.prepare again only when the prepare fingerprint at that
# commit moved — worktree.prepareFingerprint (path regexes), default every prisma file plus
# the lockfiles. driver.proofReuse false, or no ticket, builds fresh trees as before. The run's
# exit removes them (driver_proof_trees_drop, build-ticket's EXIT trap).
_driver_proof_reuse_dir() { # prints the run's proof-tree dir, or fails when reuse is off
  [ -n "${DRIVER_TICKET:-}" ] || return 1
  case "$(driver_opt driver.proofReuse true)" in false|0|no|off) return 1 ;; esac
  printf '%s/driver-proof-t%s-run%s' "${TMPDIR:-/tmp}" "$DRIVER_TICKET" "$$"
}
_driver_proof_fingerprint() { # <repo> <sha>
  local re
  re=$(jq -r '(.worktree.prepareFingerprint // empty) | if type == "array" then join("|") else . end' "${HARNESS_CFG:-/dev/null}" 2>/dev/null)
  [ -n "$re" ] || re='(^|/)prisma/|[.]prisma$|(^|/)(package-lock[.]json|pnpm-lock[.]yaml|yarn[.]lock)$'
  # The prepare commands are part of it: a changed worktree.prepare prepares again.
  { jq -c '.worktree.prepare // null' "${HARNESS_CFG:-/dev/null}" 2>/dev/null
    git -C "$1" ls-tree -r "$2" 2>/dev/null | awk -F'\t' -v re="$re" '$2 ~ re'; } | git hash-object --stdin
}
# _driver_proof_tree <repo> <tree> <sha> — <tree> checked out at <sha> and prepared.
# Reused when the run's dir holds it; 0 ready · 1 could not be checked out · 2 not prepared.
_driver_proof_tree() {
  local repo="$1" tree="$2" sha="$3" fp old
  fp=$(_driver_proof_fingerprint "$repo" "$sha")
  if [ -e "$tree/.git" ] && git -C "$tree" checkout -q --detach -f "$sha" 2>/dev/null && git -C "$tree" clean -fdq 2>/dev/null; then
    old=$(cat "$tree.fp" 2>/dev/null)
    # A failed rebuild leaves no install: prepare it, so the fresh retry gets its turn.
    driver_refresh_install "$tree" || old=""
    if [ -n "$fp" ] && [ "$fp" = "$old" ]; then
      driver_say "   proof: reused $tree at $(printf '%s' "$sha" | cut -c1-8) — the prepare fingerprint is unchanged, so worktree.prepare is skipped" >&2
      return 0
    fi
    rm -f "$tree.fp"
    _driver_proof_prepare "$tree" || return 2
    printf '%s' "$fp" > "$tree.fp"
    return 0
  fi
  git -C "$repo" worktree remove --force "$tree" >/dev/null 2>&1; rm -rf "$tree" "$tree.fp"; git -C "$repo" worktree prune 2>/dev/null
  mkdir -p "$(dirname "$tree")"
  git -C "$repo" worktree add -q --detach "$tree" "$sha" 2>/dev/null || return 1
  _driver_proof_install "$repo" "$tree" || return 2
  printf '%s' "$fp" > "$tree.fp"
}
# driver_proof_trees_drop — the run's proof trees removed (the run's exit).
driver_proof_trees_drop() {
  local d t; d=$(_driver_proof_reuse_dir) || return 0
  [ -d "$d" ] || return 0
  for t in "$d"/*; do [ -e "$t/.git" ] && git -C "$t" worktree remove --force "$t" >/dev/null 2>&1; done
  rm -rf "$d"
}
# driver_proof_trees_sweep_dead — the proof trees of runs that are gone, removed. A killed
# run fires no exit trap, so its trees stay: 979 of them, ~4 GB each, on one Mac (2026-11-16).
# The dir's name ends in its run's pid; a pid still alive keeps its dir, whoever holds it now.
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

# driver_proof_typecheck_cmd — the compile check a proof runs beside the test, or
# nothing. `driver.proofTypecheck` names it outright ("" or "none" switches it off);
# otherwise it is this project's own typecheck gate, the first `gates.changed` (then
# `gates.local`) entry, or flat-map gate, whose command names typecheck or tsc. A
# project with no such gate compiles nothing, so there is nothing to run.
driver_proof_typecheck_cmd() {
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 0
  jq -r '
    def tc: type == "string" and test("typecheck|(^|[^a-z])tsc([^a-z]|$)");
    if (.driver.proofTypecheck | type) == "string" then
      (.driver.proofTypecheck | if . == "none" then "" else . end)
    elif .gates.localOnly == true then
      # Under gates.localOnly every other list is for CI: only gates.local names the check.
      ([(.gates.local // []) | if type == "array" then .[] | select(tc) else empty end] | first // "")
    else
      ([ ((.gates.changed // []) | if type == "array" then .[] | select(tc) else empty end),
         ((.gates.local   // []) | if type == "array" then .[] | select(tc) else empty end),
         ((.gates // {}) | if type == "object" then to_entries[]
            | select(.key | IN("changed","local","group","requiredChecks","formatChanged") | not)
            | select((.value | type) == "string")
            | select((.key | test("typecheck|tsc")) or (.value | tc)) | .value else empty end)
       ] | first // "")
    end' "$HARNESS_CFG" 2>/dev/null
}

# The compiler's own error lines when it printed any, else the tail.
_driver_typecheck_lines() { # <file>
  local l
  l=$(grep -E 'error TS[0-9]+|: error' "$1" 2>/dev/null | head -3)
  [ -n "$l" ] || l=$(tail -3 "$1" 2>/dev/null)
  printf '%s' "$l" | tr '\n' ' ' | cut -c1-600
}

# A TOOL THAT DIED SAYS NOTHING ABOUT THE CHANGE. On 2026-11-14 tsc ran out of heap on a
# loaded Mac (exit 134) 19 times across 4 builders; each was read as "the change does not
# type-check" and sent back to build, where there was nothing to fix: one ticket took 10
# build rounds in 3 hours. A command killed by a signal (128 and above), or one that says
# it ran out of memory, is taken once more after the machine's gate; dead twice it is the
# machine's (8: back on the queue, no try spent), never a finding.
DRIVER_TOOL_CRASH_RE='JavaScript heap out of memory|Fatal error in |FATAL ERROR: '
_driver_tool_crashed() { # <exit code> <output file>
  [ "$1" -ge 128 ] && return 0
  [ "$1" -ne 0 ] && [ "$1" -ne 124 ] && grep -qE -- "$DRIVER_TOOL_CRASH_RE" "$2" 2>/dev/null
}
# _driver_typecheck_run <tree> <command> <output file> — sets tc_rc, and tc_crash to 1 when
# the command died and (taken once more, where the machine's gate could be waited for) died again.
_driver_typecheck_run() {
  local dir="$1" cmd="$2" outf="$3" outer="${MACHINE_GATE_HELD:-}"
  tc_crash=0
  # A whole-app typecheck is the biggest thing a proof runs, so it takes a slot like any gate.
  # Only a slot: the slots are what keep too many from running at once, and a wait for memory
  # before every take could last half an hour where swap stays high. The retry does wait for it.
  # A slot already held is the caller's: it covers this run, and is never given back here.
  # With no slot to be had (no gate script) the first take still runs.
  [ -n "$outer" ] || _driver_proof_slot || true
  ( cd "$dir" && driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$outf" 2>&1
  tc_rc=$?
  [ -n "$outer" ] || machine_gate_release 2>/dev/null || true
  _driver_tool_crashed "$tc_rc" "$outf" || return 0
  driver_say "⏳ proof: the typecheck died (exit $tc_rc), which says nothing about the change — waiting for the machine, then once more" >&2
  if _driver_proof_gate; then
    ( cd "$dir" && driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$outf" 2>&1
    tc_rc=$?
    [ -n "$outer" ] || machine_gate_release 2>/dev/null || true
  fi
  ! _driver_tool_crashed "$tc_rc" "$outf" || tc_crash=1
  return 0
}
# A TYPE ERROR THE BASE ALREADY HAD IS NOT THE CHANGE'S. On 2026-11-28 develop carried a
# broken billing test fixture for an hour; a Revenue build whose tasks were proved on
# commits from that hour was refused 5 times as "does not type-check" on a file it never
# touched, and parked. So when the tree with the change fails the typecheck, the base is
# checked too, without the task's test file (its errors always count), and only error lines
# the base does not have are the change's. Every error line already in the base: tc_rc=0.
_driver_typecheck_error_set() { # <output file> <tree> — error lines, tree path stripped, sorted
  grep -E 'error TS[0-9]+|: error' "$1" 2>/dev/null | sed -e "s#$2/##g" -e 's/[[:space:]]*$//' | sort -u
}
_driver_typecheck_only_base() { # <with-change out> <its tree> <base out> <base tree>
  local a b
  a=$(_driver_typecheck_error_set "$1" "$2"); [ -n "$a" ] || return 1
  b=$(_driver_typecheck_error_set "$3" "$4"); [ -n "$b" ] || return 1
  [ -z "$(comm -23 <(printf '%s\n' "$a") <(printf '%s\n' "$b"))" ]
}
# _driver_typecheck_excuse_base <repo> <base> <test file> <tmp> <command> — reads and may
# clear tc_rc after _driver_typecheck_run on "$tmp/after".
_driver_typecheck_excuse_base() {
  local repo="$1" base="$2" tfile="$3" tmp="$4" tc="$5" a_rc="$tc_rc" b_rc b_crash
  [ "$a_rc" -ne 0 ] && [ "$a_rc" -ne 124 ] && [ "$tc_crash" -eq 0 ] || return 0
  [ -d "$tmp/before" ] || return 0
  # The base often holds the test commit itself (base is the change's parent), so the
  # test file is taken out, never restored: its errors are always the change's.
  rm -f "$tmp/before/$tfile"
  _driver_typecheck_run "$tmp/before" "$tc" "$tmp/typecheck-base.out"
  b_rc=$tc_rc b_crash=$tc_crash
  tc_rc=$a_rc tc_crash=0
  [ "$b_crash" -eq 0 ] && [ "$b_rc" -ne 0 ] && [ "$b_rc" -ne 124 ] || return 0
  _driver_typecheck_only_base "$tmp/typecheck.out" "$tmp/after" "$tmp/typecheck-base.out" "$tmp/before" || return 0
  driver_say "proof: every type error with the change is already in the tree without it, so it is the base's, not the change's: $(_driver_typecheck_lines "$tmp/typecheck.out")" >&2
  tc_rc=0
}
_driver_typecheck_crash_line() { # <command> <exit code> <output lines>
  printf 'machine fault, not the change: the typecheck (%s) died (exit %s) and died again when taken once more: %s\n' "$1" "$2" "$3"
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

# _driver_proof_keep <command> <test-file> <red-rc> <red-out> <red-at> <green-rc> <green-out> <green-at>
# THE PROOF'S OWN OUTPUT OUTLIVES ITS TREES. The pull request carries the command the
# driver ran and what each half printed; the trees are gone by ship, so the tail of each
# half is written to $DRIVER_PROOF_KEEP when a caller names one. Bounded: last 40 lines, 2000 bytes.
_driver_proof_keep() {
  [ -n "${DRIVER_PROOF_KEEP:-}" ] || return 0
  jq -n --arg cmd "$1" --arg tf "$2" --argjson rr "$3" --arg ro "$(_driver_proof_tail "$4")" --arg ra "$5" \
        --argjson gr "$6" --arg go "$(_driver_proof_tail "$7")" --arg ga "$8" \
    '{command: $cmd, testFile: $tf, red: {exit: $rr, at: $ra, output: $ro}, green: {exit: $gr, at: $ga, output: $go}}' \
    > "$DRIVER_PROOF_KEEP" 2>/dev/null || rm -f "$DRIVER_PROOF_KEEP"
}
_driver_proof_tail() { tail -40 "$1" 2>/dev/null | LC_ALL=C tail -c 2000; }

# NO APP SERVER RUNS IN A PROOF TREE. A Playwright spec named as a proof died on
# `page.goto: net::ERR_CONNECTION_REFUSED` in both halves, and the second was read as
# "still fails with the change" about a change nothing had measured. Unless the project
# says its e2e harness brings the app up (`tests.e2eProofs: true`), an e2e spec is
# turned back before a tree is built, and a half that could not reach the app is 9.
DRIVER_PROOF_UNREACHABLE_RE='net::ERR_CONNECTION_REFUSED|page\.goto: net::ERR_|ECONNREFUSED[^[:cntrl:]]{0,40}(localhost|127\.0\.0\.1|::1)'
DRIVER_PROOF_E2E_HOW='prove it with a unit or DOM test (vitest, a *.test.ts or *.dom.test.tsx) that goes red without the change; the e2e spec can still ship as extra coverage'
driver_proof_e2e_ok() { [ "$(driver_opt tests.e2eProofs false)" = true ]; }
# _driver_proof_unreachable <rc> <out-file> — 0 when a failing half could not reach the app.
_driver_proof_unreachable() {
  [ "$1" -ne 0 ] && ! driver_proof_e2e_ok && grep -qE -- "$DRIVER_PROOF_UNREACHABLE_RE" "$2" 2>/dev/null
}
_driver_proof_unreachable_why() { # <test-file> <out-file>
  printf '%s could not reach the app (%s): a proof tree runs no app server, so the test was never run there — %s\n' \
    "$1" "$(grep -oE -- "$DRIVER_PROOF_UNREACHABLE_RE" "$2" 2>/dev/null | head -1)" "$DRIVER_PROOF_E2E_HOW"
}

# driver_case_filter_of <test file> — how that file runs one of its cases, as the file says
# it on a `# case-filter: <VAR>=… <command>` line in its first 40 lines. 1 when it says none.
driver_case_filter_of() {
  local l
  [ -f "${1:-}" ] || return 1
  l=$(sed -n '1,40s/^#[[:space:]]*case-filter:[[:space:]]*//p' "$1" 2>/dev/null | head -1)
  case "${l%%=*}" in ''|*[!A-Za-z0-9_]*|[0-9]*) return 1 ;; esac
  [ "${l%%=*}" != "$l" ] || return 1
  printf '%s' "$l"
}

# driver_proof_cmd_check <tree> <command> [<test-file>] — 0 when the command can be
# run verbatim from the tree's root; else prints why and returns 1.
#
# A PLACEHOLDER IS NOT A RED. `DATABASE_URL=<throwaway postgres> npx vitest …` died
# in bash on `<throwaway` as a redirect from a missing file, in both halves, and the
# proof read the second as "still fails with the change" about a change that worked.
driver_proof_cmd_check() {
  local tree="$1" cmd="$2" tfile="${3:-<file>}" ph w lw first="" eg
  local -a words=()
  eg="give the exact command, run from the worktree root, e.g. npx vitest run $tfile"
  ph=$(printf '%s' "$cmd" | grep -oE '<[A-Za-z][^<>]*>' | head -1)
  if [ -n "$ph" ]; then
    printf "the command holds a placeholder '%s' and is run verbatim — %s\n" "$ph" "$eg"; return 1
  fi
  if ! driver_proof_e2e_ok && { printf '%s' "$tfile" | grep -qE '(^|/)e2e/.*\.spec\.[cm]?[jt]sx?$' \
       || printf '%s' "$cmd" | grep -qE '(^|[^a-z])playwright[[:space:]]+test'; }; then
    printf 'an e2e browser spec cannot prove a change here: a proof tree runs no app server, so every page load is refused on both sides — %s\n' "$DRIVER_PROOF_E2E_HOW"
    return 1
  fi
  # LOCAL ONLY IS THE ONE FILE. Under gates.localOnly a proof runs the test file it names,
  # never a command the local set leaves for CI (a test:changed, a suite).
  if driver_cmd_ci_only "$cmd"; then
    printf 'the command is one gates.localOnly keeps for CI (it is in gates.changed, not gates.local), and a proof runs only its own test file — %s\n' "$eg"
    return 1
  fi
  if [ "$tfile" != "<file>" ] && driver_gates_local_only && [[ "$cmd" != *"$(basename "$tfile")"* ]]; then
    printf 'the command does not name %s, and under gates.localOnly a proof runs that one test file and nothing more — %s\n' "$tfile" "$eg"
    return 1
  fi
  # A TEST FILE THAT TAKES A CASE FILTER IS PROVED BY THE CASE, never whole: the proof runs
  # the command twice inside one time limit, and a whole suite of minutes ran out of it.
  local cf
  if [ "$tfile" != "<file>" ] && cf=$(driver_case_filter_of "$tree/$tfile") && [[ "$cmd" != *"${cf%%=*}="* ]]; then
    printf 'the command runs all of %s, which takes a case filter, and a proof runs the case the change adds or changes, never the whole file (it runs twice, inside one time limit) — give it as: %s\n' "$tfile" "$cf"
    return 1
  fi
  # read -a, not `for w in $cmd`: a bare `*.test.ts` would glob against the cwd.
  read -rd '' -a words <<<"$cmd" || true
  # The first word is judged only where a split on spaces finds it: past an
  # assignment holding quotes, `$(`, or a `;`, the shell's own parse is needed.
  local compound=0
  for w in ${words[@]+"${words[@]}"}; do
    case "$w" in
      [A-Za-z_]*=*) case "$w" in *[\"\'\`\;]*|*'$('*) compound=1; break ;; esac; continue ;;
    esac
    first="${w#[\"\']}"; first="${first%[\"\']}"
    while :; do case "$first" in [\(\{!]*) first="${first#?}" ;; *) break ;; esac; done
    case "$first" in *[\$\`]*|'') compound=1 ;; esac
    break
  done
  [ "${#words[@]}" -gt 0 ] || { printf 'the command is empty — %s\n' "$eg"; return 1; }
  if [ "$compound" -eq 0 ] && [ -n "$first" ] \
     && ! ( cd "$tree" 2>/dev/null && command -v -- "$first" >/dev/null 2>&1 ) && [ ! -e "$tree/$first" ]; then
    printf "the command's first word '%s' is not a program on PATH or a file in the tree — %s\n" "$first" "$eg"
    return 1
  fi
  for w in ${words[@]+"${words[@]}"}; do
    lw=$(printf '%s' "$w" | tr '[:upper:]' '[:lower:]')
    case "$lw" in
      '...'|*'…'*|throwaway|todo|tbd|fixme|placeholder|xxx)
        printf "the command holds a placeholder word '%s' and is run verbatim — %s\n" "$w" "$eg"; return 1 ;;
    esac
  done
  return 0
}

# A PROOF THAT FAILS ON A MISSING MODULE FROM A BEHIND INSTALL IS THE MACHINE'S.
# A private install missing a declared package made every import of it "Cannot find
# module", and the proof said the change does not type-check: a repair parked as not
# proved on a tree whose code was right. So a failing verdict (1, 2 or 6) that names a
# missing module, while the tree's install is behind its lockfile, is installed again
# and taken once more. Still behind, it is 8 — a machine fault, back on the queue,
# never "not proved".
# _driver_proof_took <exit> <seconds> — one half of a proof, as a park note says it.
_driver_proof_took() { if [ "$1" -eq 124 ]; then printf 'stopped at %ss' "$2"; else printf 'finished in %ss' "$2"; fi; }
# _driver_proof_filter_hint <tree> <test file> <command> — when the file takes a case filter
# the command did not use, say so: the next run can prove the one case.
_driver_proof_filter_hint() {
  local cf; cf=$(driver_case_filter_of "$1/$2") || return 0
  [[ "$3" == *"${cf%%=*}="* ]] && return 0
  printf ' %s takes a case filter: %s' "$2" "$cf"
}
# _driver_proof_gate — wait for the machine as self-check's gates do. 1 when it cannot.
_driver_proof_gate() {
  declare -F machine_gate_acquire >/dev/null 2>&1 || . "$KIT_ROOT/scripts/machine-gate.sh" 2>/dev/null || return 1
  machine_gate_wait_load 0 >&2 && _driver_proof_slot
}
# _driver_proof_slot — a machine gate slot, with no wait for load or memory. 1 when it cannot.
_driver_proof_slot() {
  declare -F machine_gate_acquire >/dev/null 2>&1 || . "$KIT_ROOT/scripts/machine-gate.sh" 2>/dev/null || return 1
  machine_gate_acquire 0 "proof #${DRIVER_TICKET:-?}" >&2
}
DRIVER_PROOF_MISSING_RE="Cannot find (module|package)|ERR_MODULE_NOT_FOUND|Failed to resolve import|Failed to load url"
_driver_proof_machine() { # <proof fn> <repo> <args…>
  local fn="$1" repo="$2" out rc try=0 behind mod
  shift 2
  local t0 slow=0 secs mem
  while :; do
    t0=$(date +%s)
    rc=0; out=$("$fn" "$repo" "$@") || rc=$?
    secs=$(( $(date +%s) - t0 ))
    # OUT OF TIME ONCE IS THE MACHINE UNTIL IT IS SHOWN TWICE. Two harness builds parked on a
    # suite that takes four minutes alone and ran past 30 beside five other builders. So the
    # proof waits for the machine's gate (the load ceiling, then a slot of its own), is taken
    # once more with twice the limit, and only then is it the command's.
    if [ "$rc" -eq 4 ] && [ "$slow" -eq 0 ]; then
      slow=1
      driver_say "⏳ proof: out of time after ${secs}s (limit ${DRIVER_CMD_TIMEOUT}s a half, load $(swarm_load 2>/dev/null || echo ?) on $(swarm_cores 2>/dev/null || echo ?) cores) — waiting for the machine, then taken once more with twice the limit" >&2
      if _driver_proof_gate; then
        t0=$(date +%s)
        machine_gate_mem_watch_start 2>/dev/null || true
        rc=0; out=$(DRIVER_CMD_TIMEOUT=$(( DRIVER_CMD_TIMEOUT * 2 )) "$fn" "$repo" "$@") || rc=$?
        mem=$(machine_gate_mem_watch_stop 2>/dev/null) || mem=""
        secs=$(( $(date +%s) - t0 ))
        machine_gate_release 2>/dev/null || true
        if [ "$rc" -eq 4 ]; then
          out="$out It was taken twice, the second time alone in a machine gate slot with twice the limit (${secs}s)."
          [ -z "$mem" ] || { out="$out When it ran out of time the machine was out of memory ($mem) — not a hang in the command, so back on the queue."; rc=8; }
        fi
      else
        out="$out The machine's gate could not be waited for, so it was not taken again."
      fi
    fi
    case "$rc" in 1|2|6) ;; *) break ;; esac
    grep -qE -- "$DRIVER_PROOF_MISSING_RE" <<<"$out" || break
    behind=$(bash "$KIT_ROOT/scripts/builder-install.sh" --behind "$repo" 2>/dev/null) || break
    mod=$(grep -oE -- "${DRIVER_PROOF_MISSING_RE}[^)]{0,80}" <<<"$out" | head -1)
    if [ "$try" -ge 1 ] || ! driver_reinstall_if_behind "$repo"; then
      printf 'machine fault, not the change: the proof failed on a missing module (%s) and the tree'"'"'s install is behind its lockfile — %s\n' \
        "$mod" "${DRIVER_BEHIND_WHY:-$behind}"
      return 8
    fi
    try=1
    driver_say "   proof: it failed on a missing module ($mod) from an install behind its lockfile — installed again, taken once more" >&2
  done
  printf '%s\n' "$out"
  return "$rc"
}
driver_prove_red_green() { _driver_proof_machine _driver_prove_red_green_once "$@"; }
driver_prove_by_break()  { _driver_proof_machine _driver_prove_by_break_latest "$@"; }

# A FIX COMMITTED AFTER THE CHANGE COUNTS. A rework keeps reporting its first pair, so a
# green or typecheck failure at the change is proved once more at the latest branch commit
# touching the test's or the change's files; the red half stays at the change's parent.
# A typecheck failure with no such commit is proved once more at the branch head.
_driver_prove_red_green_once() {
  local repo="$1" tfile="$2" tsha="$3" isha="$4" cmd="$5" out rc=0 lsha ffile
  local -a ffiles=()
  out=$(_driver_prove_red_green_at "$@") || rc=$?
  case "$rc" in 2|6) ;; *) printf '%s\n' "$out"; return "$rc" ;; esac
  if git -C "$repo" merge-base --is-ancestor "$isha" HEAD 2>/dev/null; then
    while IFS= read -r ffile; do [ -n "$ffile" ] && ffiles+=("$ffile"); done < <(
      { git -C "$repo" diff-tree --root --no-commit-id --name-only -r "$tsha"
        git -C "$repo" diff-tree --root --no-commit-id --name-only -r "$isha"; } 2>/dev/null | sort -u)
    [ "${#ffiles[@]}" -eq 0 ] \
      || lsha=$(git -C "$repo" log -1 --format=%H "$isha..HEAD" -- "${ffiles[@]}" 2>/dev/null)
  fi
  # The compile error can sit in a file neither commit touched, so its fix moves no
  # feature file: a typecheck failure alone is then proved again at the branch head.
  local where="the latest commit on the feature's files"
  if [ -z "${lsha:-}" ] && [ "$rc" -eq 6 ] && git -C "$repo" merge-base --is-ancestor "$isha" HEAD 2>/dev/null \
     && [ "$(git -C "$repo" rev-parse HEAD)" != "$(git -C "$repo" rev-parse "$isha")" ]; then
    lsha=$(git -C "$repo" rev-parse HEAD); where="the branch head"
  fi
  [ -n "${lsha:-}" ] || { printf '%s\n' "$out"; return "$rc"; }
  driver_say "   proof: green failed at $(printf '%s' "$isha" | cut -c1-8) — taken again at $(printf '%s' "$lsha" | cut -c1-8), $where" >&2
  local rc2=0 head
  out=$(_driver_prove_red_green_at "$repo" "$tfile" "$tsha" "$isha" "$cmd" "$lsha") || rc2=$?
  # A TYPE ERROR THE BRANCH FIXED LATER, IN ANOTHER FILE. The latest commit on the feature's
  # files can still sit before the branch's repair of a file the trunk broke for a while
  # (2026-11-28: a billing fixture the trunk doubled then lost failed two builds' tasks,
  # five tries each, though their heads were clean). A typecheck failure there alone is
  # taken once more at the branch head.
  head=$(git -C "$repo" rev-parse HEAD 2>/dev/null)
  if [ "$rc2" -eq 6 ] && [ -n "$head" ] && [ "$head" != "$(git -C "$repo" rev-parse "$lsha" 2>/dev/null)" ] \
     && git -C "$repo" merge-base --is-ancestor "$isha" HEAD 2>/dev/null; then
    driver_say "   proof: the type check failed at $(printf '%s' "$lsha" | cut -c1-8) too — taken again at the branch head $(printf '%s' "$head" | cut -c1-8)" >&2
    _driver_prove_red_green_at "$repo" "$tfile" "$tsha" "$isha" "$cmd" "$head"; return
  fi
  printf '%s\n' "$out"; return "$rc2"
}

# _driver_prove_red_green_at <repo> <test-file> <test-commit> <change-commit> <command> [green-commit] [red-commit]
# <red-commit> is the tree the red half runs in when it is not the change's parent: a test
# deferred to a later task is red at its own commit and green at the end of that task.
_driver_prove_red_green_at() {
  local repo="$1" tfile="$2" tsha="$3" isha="$4" cmd="$5"
  local base tmp rc_red rc_green

  # Checked before any tree is built: a command that cannot run proves nothing.
  local cwhy
  if ! cwhy=$(driver_proof_cmd_check "$repo" "$cmd" "$tfile"); then
    printf '%s, so the test was never run\n' "$cwhy"; return 7
  fi

  # TWO COMMITS HAVE TO BE TWO. Reported as one, the parent holds neither the test
  # nor the change, the test is copied in and goes red, and the commit makes it
  # green — so a squash that did no test-first at all reads as a clean proof.
  # Nothing about the trees can tell them apart; only the two shas can.
  if [ "$(git -C "$repo" rev-parse --verify "$tsha" 2>/dev/null)" \
     = "$(git -C "$repo" rev-parse --verify "$isha" 2>/dev/null)" ]; then
    printf 'the test and the change are the same commit (%s) — one commit cannot show which came first\n' \
      "$(printf '%s' "$isha" | cut -c1-8)"; return 3
  fi

  base=$(git -C "$repo" rev-parse --verify "${7:-$isha^}^{commit}" 2>/dev/null) || {
    printf 'the change commit %s has no parent to compare against\n' "$isha"; return 3; }
  git -C "$repo" cat-file -e "$tsha:$tfile" 2>/dev/null || {
    printf 'no %s in %s — the commit named as adding the test does not contain it\n' "$tfile" "$tsha"; return 3; }
  # AND IT HAS TO BE THERE WHEN THE CHANGE LANDS. The green half runs at $isha; if
  # the test was committed afterwards it is absent there, and a suite-wide command
  # then runs nothing and exits 0 — "then green" said about a run that never
  # executed the test, which is exactly test-written-afterwards.
  git -C "$repo" cat-file -e "$isha:$tfile" 2>/dev/null || {
    printf '%s is not in the change commit %s — a test committed after the change cannot have come before it\n' \
      "$tfile" "$(printf '%s' "$isha" | cut -c1-8)"; return 3; }

  # Two more trees with their installs: under the disk guard's floor the proof is never taken.
  local low
  if [ -f "$DRIVER_HOME/../scripts/disk-guard.sh" ] \
     && ! low=$(bash "$DRIVER_HOME/../scripts/disk-guard.sh" check "a red/green proof"); then
    printf '%s, so the test was never run\n' "$low"; return 5
  fi
  # Reused across the run's tasks when it can be; the outputs go to a scratch dir of their own.
  local keep="" rd prc
  if rd=$(_driver_proof_reuse_dir); then keep=1; tmp="$rd"; mkdir -p "$tmp"; rm -f "$tmp"/*.out "$tmp"/*.db
  else tmp=$(mktemp -d "${TMPDIR:-/tmp}/driver-proof-XXXXXX"); fi
  _driver_proof_done() { # drop the trees unless the run keeps them
    [ -n "$keep" ] && return 0
    git -C "$repo" worktree remove --force "$tmp/before" >/dev/null 2>&1
    git -C "$repo" worktree remove --force "$tmp/after"  >/dev/null 2>&1
  }
  _driver_proof_rmtmp() { [ -n "$keep" ] && { rm -f "$tmp"/*.out "$tmp"/*.db; return 0; }; rm -rf "$tmp"; }
  prc=0
  if [ -n "$keep" ]; then _driver_proof_tree "$repo" "$tmp/before" "$base" || prc=$?
  else
    git -C "$repo" worktree add -q --detach "$tmp/before" "$base" 2>/dev/null || prc=1
    [ "$prc" -ne 0 ] || _driver_proof_install "$repo" "$tmp/before" || prc=2
  fi
  if [ "$prc" -eq 1 ]; then _driver_proof_done; _driver_proof_rmtmp; printf 'could not check out %s\n' "$base"; return 3; fi
  if [ "$prc" -ne 0 ]; then
    _driver_proof_done; _driver_proof_rmtmp
    # The base holds none of the change, so a tree of it that will not prepare is the driver's.
    printf 'a driver fault, not the change: the tree without the change could not be prepared, so the test was never run there: %s\n' "$DRIVER_PREPARE_WHY"
    return 5
  fi
  local asha="${6:-$isha}"
  # The version run in both halves: the green tree's own when the test commit came first
  # (later commits may edit the test it names), else the reported one.
  local vsha="$tsha"
  git -C "$repo" merge-base --is-ancestor "$tsha" "$asha" 2>/dev/null \
    && git -C "$repo" cat-file -e "$asha:$tfile" 2>/dev/null && vsha="$asha"
  mkdir -p "$(dirname "$tmp/before/$tfile")"
  git -C "$repo" show "$vsha:$tfile" > "$tmp/before/$tfile"
  local _pt0; _pt0=$(date +%s)
  ( cd "$tmp/before" && driver_with_test_db --for "$tfile" "$tmp/before.db" "$tmp/before" driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$tmp/before.out" 2>&1
  rc_red=$?
  local secs_red; secs_red=$(( $(date +%s) - _pt0 ))

  prc=0
  if [ -n "$keep" ]; then _driver_proof_tree "$repo" "$tmp/after" "$asha" || prc=$?
  else
    git -C "$repo" worktree add -q --detach "$tmp/after" "$asha" 2>/dev/null || prc=1
    [ "$prc" -ne 0 ] || _driver_proof_install "$repo" "$tmp/after" || prc=2
  fi
  if [ "$prc" -eq 1 ]; then _driver_proof_done; _driver_proof_rmtmp; printf 'could not check out %s\n' "$asha"; return 3; fi
  if [ "$prc" -ne 0 ]; then
    _driver_proof_done; _driver_proof_rmtmp
    printf 'the tree with the change could not be prepared, so the test was never run there: %s\n' "$DRIVER_PREPARE_WHY"
    return 5
  fi
  # The SAME version of the test in both trees. A test sharpened after the change is
  # ordinary, and then the change's own tree holds an EARLIER version: running that
  # one measures a different test in each half. One version, two trees.
  mkdir -p "$(dirname "$tmp/after/$tfile")"
  git -C "$repo" show "$vsha:$tfile" > "$tmp/after/$tfile"
  local _pt0; _pt0=$(date +%s)
  ( cd "$tmp/after" && driver_with_test_db --for "$tfile" "$tmp/after.db" "$tmp/after" driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$tmp/after.out" 2>&1
  rc_green=$?
  local secs_green; secs_green=$(( $(date +%s) - _pt0 ))
  # GREEN UNDER A RUNNER IS NOT GREEN UNDER THE COMPILER. vitest strips types, so a
  # test whose calls do not type-check passed this proof and then failed self-check's
  # typecheck on the same file. Only once the test is green — a red half is allowed to
  # be a compile error.
  local tc_rc=0 tc_out="" tc tc_crash=0
  tc=$(driver_proof_typecheck_cmd)
  if [ "$rc_red" -ne 0 ] && [ "$rc_red" -ne 124 ] && [ "$rc_green" -eq 0 ] && [ -n "$tc" ]; then
    _driver_typecheck_run "$tmp/after" "$tc" "$tmp/typecheck.out"
    tc_out=$(_driver_typecheck_lines "$tmp/typecheck.out")
    _driver_typecheck_excuse_base "$repo" "$base" "$tfile" "$tmp" "$tc"
  fi

  # A DATABASE THAT COULD NOT BE MADE IS NOT A RED: the test never ran against one.
  local dbwhy=""
  [ -s "$tmp/before.db" ] && dbwhy="without the change: $(cat "$tmp/before.db")"
  [ -z "$dbwhy" ] && [ -s "$tmp/after.db" ] && dbwhy="with the change: $(cat "$tmp/after.db")"
  _driver_proof_done
  if [ -n "$dbwhy" ]; then
    _driver_proof_rmtmp; printf 'the test database could not be prepared %s, so the test was never run there\n' "$dbwhy"; return 5
  fi
  local red_out after_out uwhy=""
  if _driver_proof_unreachable "$rc_red" "$tmp/before.out"; then uwhy=$(_driver_proof_unreachable_why "$tfile" "$tmp/before.out")
  elif _driver_proof_unreachable "$rc_green" "$tmp/after.out"; then uwhy=$(_driver_proof_unreachable_why "$tfile" "$tmp/after.out"); fi
  [ -z "$uwhy" ] || { _driver_proof_rmtmp; printf '%s' "$uwhy"; return 9; }
  red_out=$(_driver_fail_lines "$tmp/before.out")
  after_out=$(_driver_fail_lines "$tmp/after.out")
  _driver_proof_keep "$cmd" "$tfile" "$rc_red" "$tmp/before.out" "$(printf '%s' "$base" | cut -c1-8)" \
    "$rc_green" "$tmp/after.out" "$(printf '%s' "$asha" | cut -c1-8)"
  _driver_proof_rmtmp
  [ "$tc_crash" -eq 0 ] || { _driver_typecheck_crash_line "$tc" "$tc_rc" "$tc_out"; return 8; }
  if [ "$tc_rc" -eq 124 ]; then
    printf 'the typecheck (%s) ran out of time (over %ss) in the tree with the change\n' "$tc" "$DRIVER_CMD_TIMEOUT"
    return 4
  fi
  if [ "$tc_rc" -ne 0 ]; then
    printf '%s passes with the change but the change does not type-check (%s, exit %s): %s\n' \
      "$tfile" "$tc" "$tc_rc" "$tc_out"
    return 6
  fi

  # A HANG IS NOT A RED. Out of time says nothing about the change, and it is
  # reported before the red/green reading so a watch-mode runner cannot be read as a
  # test that failed honestly.
  if [ "$rc_red" -eq 124 ] || [ "$rc_green" -eq 124 ]; then
    printf '%s ran out of time: `%s` did not finish within %ss (without the change: %s; with it: %s) — a proof cut off proves nothing.%s\n' \
      "$tfile" "$cmd" "$DRIVER_CMD_TIMEOUT" "$(_driver_proof_took "$rc_red" "$secs_red")" "$(_driver_proof_took "$rc_green" "$secs_green")" "$(_driver_proof_filter_hint "$repo" "$tfile" "$cmd")"
    return 4
  fi
  if [ "$rc_red" -eq 0 ]; then
    printf '%s passes without the change — it does not test it. (%s)\n' "$tfile" "$red_out"
    return 1
  fi
  if [ "$rc_green" -ne 0 ]; then
    printf '%s still fails with the change (exit %s): %s\n' "$tfile" "$rc_green" "$after_out"
    return 2
  fi
  printf '%s: red (exit %s) at %s, then green at %s\n' \
    "$tfile" "$rc_red" "$(printf '%s' "$base" | cut -c1-8)" "$(printf '%s' "$asha" | cut -c1-8)"
  return 0
}


# driver_prove_by_break <repo> <test-file> <test-commit> <break-file> <find> <replace> <command>
#
# THE PROOF FOR A TASK WHOSE DELIVERABLE IS THE TEST. The code it covers already
# exists, so there is no tree without the change to be red at — the red/green proof
# above can only ever say "passes without the change" about it, and the 2026-09-30
# trial parked a test-only ticket for exactly that. Here the break is planted
# instead: the production code the test covers is broken in a throwaway tree, the
# test must FAIL, the break is removed, and the test must PASS. That is "plant the
# death, not the typo" run by the driver rather than asked of the model.
#
# The break is a literal find/replace, not a patch: a model's hand-written diff
# hunks are the usual reason `git apply` says no, and a refusal the model cannot
# fix is a rework loop about formatting.
#
# 0 red with the break, green without · 1 green with the break — the test does not
# cover that code · 2 red without the break · 3 the answer cannot be checked ·
# 4 out of time · 5 the tree could not be prepared · 6 it does not type-check ·
# 7 the command cannot be run as given · 8 a machine fault: an install behind its lockfile ·
# 9 a half could not reach the app — never run there
# A planted break is proved on a copy of the commit named as holding the test. When only
# the typecheck fails there and the branch has moved on, it is proved once more at the head.
_driver_prove_by_break_latest() {
  local repo="$1" tfile="$2" tsha="$3" out rc=0 head
  out=$(_driver_prove_by_break_once "$@") || rc=$?
  head=$(git -C "$repo" rev-parse HEAD 2>/dev/null)
  if [ "$rc" -ne 6 ] || [ -z "$head" ] || [ "$head" = "$(git -C "$repo" rev-parse "$tsha" 2>/dev/null)" ] \
     || ! git -C "$repo" merge-base --is-ancestor "$tsha" HEAD 2>/dev/null; then
    printf '%s\n' "$out"; return "$rc"
  fi
  driver_say "   proof: the typecheck failed at $(printf '%s' "$tsha" | cut -c1-8) — taken again at $(printf '%s' "$head" | cut -c1-8), the branch head" >&2
  shift 3; _driver_prove_by_break_once "$repo" "$tfile" "$head" "$@"
}
_driver_prove_by_break_once() {
  local repo="$1" tfile="$2" tsha="$3" bfile="$4" find="$5" repl="$6" cmd="$7"
  local tmp n rc_red rc_green red_out green_out cwhy

  if ! cwhy=$(driver_proof_cmd_check "$repo" "$cmd" "$tfile"); then
    printf '%s, so the test was never run\n' "$cwhy"; return 7
  fi
  git -C "$repo" cat-file -e "$tsha:$tfile" 2>/dev/null || {
    printf 'no %s in %s — the commit named as adding the test does not contain it\n' "$tfile" "$tsha"; return 3; }
  # THE BREAK IS IN THE CODE, NEVER IN THE TEST. Breaking the test itself proves the
  # test can be made to fail, which any test can.
  if [ "$bfile" = "$tfile" ]; then
    printf 'the break is planted in the test file %s itself — it has to break the code the test covers\n' "$tfile"; return 3
  fi
  git -C "$repo" cat-file -e "$tsha:$bfile" 2>/dev/null || {
    printf 'no %s in %s — the break names a file that is not there\n' "$bfile" "$(printf '%s' "$tsha" | cut -c1-8)"; return 3; }
  if [ -z "$find" ] || [ "$find" = "$repl" ]; then
    printf 'the break changes nothing in %s — find is empty or equal to replace\n' "$bfile"; return 3
  fi

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/driver-break-XXXXXX")
  git -C "$repo" worktree add -q --detach "$tmp/tree" "$tsha" 2>/dev/null || {
    rm -rf "$tmp"; printf 'could not check out %s\n' "$tsha"; return 3; }
  _driver_break_done() { git -C "$repo" worktree remove --force "$tmp/tree" >/dev/null 2>&1; rm -rf "$tmp"; }
  if ! _driver_proof_install "$repo" "$tmp/tree"; then
    _driver_break_done
    printf 'the tree for the planted break could not be prepared, so the test was never run there: %s\n' "$DRIVER_PREPARE_WHY"
    return 5
  fi
  cp "$tmp/tree/$bfile" "$tmp/original"
  # Literal on both sides: no regex, no interpolation. The count is the assertion that
  # the substitution landed — a replace that matched nothing still "succeeds".
  n=$(BREAK_FIND="$find" BREAK_REPL="$repl" perl -0777 -i -pe \
        'BEGIN{$f=$ENV{BREAK_FIND};$r=$ENV{BREAK_REPL};$c=0} $c += s/\Q$f\E/$r/g; END{print STDERR $c}' \
        "$tmp/tree/$bfile" 2>&1 >/dev/null)
  if [ "${n:-0}" -eq 0 ] 2>/dev/null || ! [ "${n:-0}" -ge 0 ] 2>/dev/null; then
    _driver_break_done
    printf 'the break text is not in %s at %s — nothing was broken, so nothing would be measured\n' "$bfile" "$(printf '%s' "$tsha" | cut -c1-8)"
    return 3
  fi
  local _pt0; _pt0=$(date +%s)
  ( cd "$tmp/tree" && driver_with_test_db --for "$tfile" "$tmp/red.db" "$tmp/tree" driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$tmp/red.out" 2>&1
  rc_red=$?
  local secs_red; secs_red=$(( $(date +%s) - _pt0 ))
  cp "$tmp/original" "$tmp/tree/$bfile"
  local _pt0; _pt0=$(date +%s)
  ( cd "$tmp/tree" && driver_with_test_db --for "$tfile" "$tmp/green.db" "$tmp/tree" driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$tmp/green.out" 2>&1
  rc_green=$?
  local secs_green; secs_green=$(( $(date +%s) - _pt0 ))
  # The same compile check as the red/green proof, on the restored tree.
  local tc_rc=0 tc_out="" tc tc_crash=0
  tc=$(driver_proof_typecheck_cmd)
  if [ "$rc_red" -ne 0 ] && [ "$rc_red" -ne 124 ] && [ "$rc_green" -eq 0 ] && [ -n "$tc" ]; then
    _driver_typecheck_run "$tmp/tree" "$tc" "$tmp/typecheck.out"
    tc_out=$(_driver_typecheck_lines "$tmp/typecheck.out")
  fi
  local dbwhy=""
  [ -s "$tmp/red.db" ] && dbwhy="with the break: $(cat "$tmp/red.db")"
  [ -z "$dbwhy" ] && [ -s "$tmp/green.db" ] && dbwhy="with the code restored: $(cat "$tmp/green.db")"
  local uwhy=""
  if _driver_proof_unreachable "$rc_red" "$tmp/red.out"; then uwhy=$(_driver_proof_unreachable_why "$tfile" "$tmp/red.out")
  elif _driver_proof_unreachable "$rc_green" "$tmp/green.out"; then uwhy=$(_driver_proof_unreachable_why "$tfile" "$tmp/green.out"); fi
  red_out=$(_driver_fail_lines "$tmp/red.out")
  green_out=$(_driver_fail_lines "$tmp/green.out")
  _driver_proof_keep "$cmd" "$tfile" "$rc_red" "$tmp/red.out" "$(printf '%s' "$tsha" | cut -c1-8) with $bfile broken" \
    "$rc_green" "$tmp/green.out" "$(printf '%s' "$tsha" | cut -c1-8) with it restored"
  _driver_break_done
  [ -z "$uwhy" ] || { printf '%s' "$uwhy"; return 9; }
  if [ -n "$dbwhy" ]; then
    printf 'the test database could not be prepared %s, so the test was never run there\n' "$dbwhy"; return 5
  fi
  [ "$tc_crash" -eq 0 ] || { _driver_typecheck_crash_line "$tc" "$tc_rc" "$tc_out"; return 8; }
  if [ "$tc_rc" -eq 124 ]; then
    printf 'the typecheck (%s) ran out of time (over %ss) on the tree with the code restored\n' "$tc" "$DRIVER_CMD_TIMEOUT"
    return 4
  fi
  if [ "$tc_rc" -ne 0 ]; then
    printf '%s passes but does not type-check (%s, exit %s): %s\n' "$tfile" "$tc" "$tc_rc" "$tc_out"
    return 6
  fi

  if [ "$rc_red" -eq 124 ] || [ "$rc_green" -eq 124 ]; then
    printf '%s ran out of time: `%s` did not finish within %ss (with the break: %s; with the code restored: %s) — a proof cut off proves nothing.%s\n' \
      "$tfile" "$cmd" "$DRIVER_CMD_TIMEOUT" "$(_driver_proof_took "$rc_red" "$secs_red")" "$(_driver_proof_took "$rc_green" "$secs_green")" "$(_driver_proof_filter_hint "$repo" "$tfile" "$cmd")"
    return 4
  fi
  if [ "$rc_red" -eq 0 ]; then
    printf '%s still passes with %s broken — it does not test that code. (%s)\n' "$tfile" "$bfile" "$red_out"
    return 1
  fi
  if [ "$rc_green" -ne 0 ]; then
    printf '%s fails with the code intact (exit %s): %s\n' "$tfile" "$rc_green" "$green_out"
    return 2
  fi
  printf '%s: red (exit %s) with %s broken, then green with it restored, at %s\n' \
    "$tfile" "$rc_red" "$bfile" "$(printf '%s' "$tsha" | cut -c1-8)"
  return 0
}

# driver_prove_red_at <repo> <test-file> <test-commit> <command>
#
# THE FIRST HALF OF A DEFERRED TEST'S PROOF. A whole-part test ("nothing of the old thing
# left anywhere") passes only once several later tasks have landed, so the task that
# writes it has no change of its own to go green on, and the plan defers it
# (`tests[].provenBy`). Its task still commits it RED, and that is measured here: the
# test is run in a copy of its own commit and must fail. A test that passes there has
# nothing left to wait for and was never one to defer. The second half is
# driver_prove_deferred, at the task the plan names.
#
# 0 red at its own commit · 1 it passes there · 3 the commit cannot be read · 4 out of
# time · 5 the tree could not be prepared · 7 the command cannot be run as given ·
# 9 it could not reach the app — never run there
driver_prove_red_at() { _driver_proof_machine _driver_prove_red_at_once "$@"; }
_driver_prove_red_at_once() {
  local repo="$1" tfile="$2" tsha="$3" cmd="$4" tmp rc cwhy low dbwhy="" t0 secs
  if ! cwhy=$(driver_proof_cmd_check "$repo" "$cmd" "$tfile"); then
    printf '%s, so the test was never run\n' "$cwhy"; return 7
  fi
  git -C "$repo" cat-file -e "$tsha:$tfile" 2>/dev/null || {
    printf 'no %s in %s — the commit named as adding the test does not contain it\n' "$tfile" "$tsha"; return 3; }
  if [ -f "$DRIVER_HOME/../scripts/disk-guard.sh" ] \
     && ! low=$(bash "$DRIVER_HOME/../scripts/disk-guard.sh" check "a red/green proof"); then
    printf '%s, so the test was never run\n' "$low"; return 5
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/driver-red-XXXXXX")
  git -C "$repo" worktree add -q --detach "$tmp/tree" "$tsha" 2>/dev/null || {
    rm -rf "$tmp"; printf 'could not check out %s\n' "$tsha"; return 3; }
  _driver_red_done() { git -C "$repo" worktree remove --force "$tmp/tree" >/dev/null 2>&1; rm -rf "$tmp"; }
  if ! _driver_proof_install "$repo" "$tmp/tree"; then
    _driver_red_done
    printf 'a driver fault, not the change: the tree at the test commit could not be prepared, so the test was never run there: %s\n' "$DRIVER_PREPARE_WHY"
    return 5
  fi
  t0=$(date +%s)
  ( cd "$tmp/tree" && driver_with_test_db --for "$tfile" "$tmp/red.db" "$tmp/tree" driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$tmp/red.out" 2>&1
  rc=$?
  secs=$(( $(date +%s) - t0 ))
  [ ! -s "$tmp/red.db" ] || dbwhy=$(cat "$tmp/red.db")
  local uwhy="" red_out
  ! _driver_proof_unreachable "$rc" "$tmp/red.out" || uwhy=$(_driver_proof_unreachable_why "$tfile" "$tmp/red.out")
  red_out=$(_driver_fail_lines "$tmp/red.out")
  _driver_red_done
  [ -z "$uwhy" ] || { printf '%s' "$uwhy"; return 9; }
  if [ -n "$dbwhy" ]; then
    printf 'the test database could not be prepared at the test commit: %s, so the test was never run there\n' "$dbwhy"; return 5
  fi
  if [ "$rc" -eq 124 ]; then
    printf '%s ran out of time: `%s` did not finish within %ss (%s) — a proof cut off proves nothing.%s\n' \
      "$tfile" "$cmd" "$DRIVER_CMD_TIMEOUT" "$(_driver_proof_took "$rc" "$secs")" "$(_driver_proof_filter_hint "$repo" "$tfile" "$cmd")"
    return 4
  fi
  if [ "$rc" -eq 0 ]; then
    printf '%s already passes at its own commit %s, so nothing is left for a later task to turn green: it is not a test to defer. Prove it in this task (testOnly, with a break). (%s)\n' \
      "$tfile" "$(printf '%s' "$tsha" | cut -c1-8)" "$red_out"
    return 1
  fi
  printf '%s: red (exit %s) at its own commit %s\n' "$tfile" "$rc" "$(printf '%s' "$tsha" | cut -c1-8)"
  return 0
}

# driver_prove_deferred <repo> <test-file> <test-commit> <end-of-the-named-task> <command>
#
# THE SECOND HALF: the later task the plan named must have turned the test green. Red in
# a copy of the test's own commit, green at the end of the named task, and ONE version of
# the test in both (the one the named task holds), so a test edited until it passes is
# green in the red half too and is refused. The codes are driver_prove_red_green's.
driver_prove_deferred() { # the named task's end stands as the change; the red half is the test's own commit
  _driver_proof_machine _driver_prove_red_green_at "$1" "$2" "$3" "$4" "$5" "$4" "$3"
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

  # ONE CALL PER PLAN TASK, because that is what the brief and the contract say:
  # build.md opens "You are building **one** task from the plan", and
  # briefs/schemas/build.json carries ONE `task` string and ONE `testFirst` object.
  # This step used to read `.items[]` with `test_file` / `test_commit` / `impl_commit`
  # — four names the contract does not have and `additionalProperties: false`
  # forbids — so an answer meeting the contract was refused here and an answer this
  # could read was refused by the validator. The same defect as the plan step's, in
  # the step the trial never reached.
  #
  # Sequential, never parallel: each task is a call of its own, in a fresh session unless
  # it goes on in its group's (_driver_build_group_goes_on), followed by the
  # review step. The driver never starts several agents on one ticket.
  ntasks=$(jq -r '[.tasks[]?] | length' "$(driver_state_dir "$t")/steps/plan.json" 2>/dev/null)
  if [ "${ntasks:-0}" -eq 0 ]; then
    driver_say "✋ build: the plan carries no task to build. A build that changed nothing is not a build that passed."
    return "$DRIVER_E_REFUSED"
  fi

  bad=0
  : > "$(driver_state_dir "$t")/steps/build.all.json"
  # A REWORK REBUILDS WHAT WAS SENT BACK, NOT THE PLAN. #13623 had six tasks proved and
  # one refused; the rework round rebuilt all seven (15:13–15:35Z), and the resume after
  # a usage stop rebuilt five already proved. A task proved on an earlier pass, whose
  # plan entry is unchanged and whose commits are still on the branch, is kept.
  local keep kept=0
  local grp cont g_name="" g_slot="" g_n=0
  keep=$(_driver_build_keepable "$t" "$repo" "$ntasks")
  if [ -n "$keep" ]; then
    driver_say "   build: $(printf '%s' "$keep" | wc -w | tr -d ' ') of $ntasks task(s) kept from an earlier pass (proved, commits still on the branch); building the rest again"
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
      driver_say "   build $(jq -r '.title' "$proved") — kept: proved on an earlier pass"
      continue
    fi
    rm -f "$proved"

    # The one task this call builds, as the brief's own placeholder.
    driver_fact_put "$t" "$slot" PLAN_TASK "$(_driver_build_task_fact "$t" "$task" "$whole" "$i")"
    # What the driver said about the last try at this task, so a retry is not blind.
    if [ -s "$(driver_state_dir "$t")/steps/$slot.refused" ]; then
      driver_fact_put "$t" "$slot" LAST_TRY "$(cat "$(driver_state_dir "$t")/steps/$slot.refused")"
    else
      driver_fact_put "$t" "$slot" LAST_TRY "$(_driver_fact_none "this is the first try at this task, or the last one was proved")"
    fi
    # The head this task started from: what a noCode or trunkMerge answer is measured against.
    before=$(_driver_build_task_start "$(driver_state_dir "$t")/steps/$slot.started" "$task" "$repo")
    # A task of the group the last call built goes on in that session.
    grp=$(jq -r '.group // "" | strings' <<<"$task")
    cont=""
    if _driver_build_group_goes_on "$t" "$grp" "$g_name" "$g_slot" "$g_n"; then
      cont="$(driver_state_dir "$t")/steps/$g_slot.log"; g_n=$((g_n+1))
      driver_say "   build: task $i goes on in the session of its group '$grp' ($g_n of at most $DRIVER_BUILD_GROUP_MAX)"
    else
      g_n=1
    fi
    g_name="$grp"; g_slot="$slot"
    rc=0; driver_ai_step "$t" build --as "$slot" --continue "$cont" || rc=$?
    if [ "$rc" -ne 0 ]; then
      # A question, a skipped Skill or a broken answer is not a rework loop: those
      # park, and they park with their OWN reason. Running them through the ceiling
      # would rewrite the model's question as "build refused (exit 24)" on the last
      # try, and the operator would be handed a code in place of the question they
      # have to answer. Only an UNPROVED build is worth another try.
      return "$rc"
    fi
    jq -c . "$ans" >> "$(driver_state_dir "$t")/steps/build.all.json"
    # Before the proof reads the branch: a task that left HEAD detached put its commits there.
    driver_heal_detached "$t" "$repo" "$(driver_state_get "$t" branch)" || true
    driver_git_actions "$t" "$repo" "$ans" "build $slot" || return "$DRIVER_E_REFUSED"
    # The task's own last commit, before the driver's formatting adds one.
    after=$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null)
    # Kept: a test an earlier task deferred to this one is proved green at this commit.
    printf '%s\n' "$after" > "$(driver_state_dir "$t")/steps/$slot.end"
    # Formatted with the task, so a format check can never be the thing self-check
    # sends back. After the answer is read: the proof names its own two commits.
    driver_format_changed "$t" "$repo" "build $slot" || true
    # The tests this task reworded or removed, on the run's one ledger: the commits
    # stay on the branch across build tries and restarts, so their reports must too.
    jq -c '(.replacedTests // [])[]' "$ans" >> "$(driver_state_dir "$t")/steps/replaced.jsonl" 2>/dev/null || true

    # THE ANSWER MUST NOT BE ABOUT A DIFFERENT TASK. The proof re-runs whatever two
    # shas it is handed and cannot tell which task they belong to — so an answer that
    # returns ANOTHER task's title and commits proves red-then-green perfectly, `bad`
    # stays 0, and the step reports every task built while one was never touched. The
    # suite's own two-task case did exactly that and passed.
    #
    # IT IS NOT BYTE EQUALITY WITH THE TITLE ASKED FOR. Nothing in build.md told the
    # model the string had to be verbatim, so a restored full stop or a normalised dash
    # would have sent a perfectly built task round the rework loop five times and then
    # parked it saying "the tests still do not prove the change" — a sentence that is
    # false, about tests that are fine. Adding a checker without adding the prompt is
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
    # with no green half of its own, so it is taken only from a task whose tests the plan
    # marks `provenBy` (and the plan step let it: a task that writes nothing but the test).
    # Any other task answering it is refused, as an unproved change always was.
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
    # A TASK WHOSE DELIVERABLE IS THE TEST is proved by a planted break, because the
    # code it covers is already there and nothing can be red before it. Dom's rule,
    # 2026-09-30: break the production code, show red, restore, show green.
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
        driver_say "   build '$got_task' is proved by the same test commit and break as '$same' — one change, so the two are one task: merged, and proved once."
        _driver_build_mark_proved "$proved" "$task" "$ans" "$pair" "${got_task:-$want_task}" true "$tsha"
        merged=$((merged+1)); rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$(driver_state_dir "$t")/steps/$slot.started"; continue
      fi
      seen_pairs="$seen_pairs $pair"
      seen_titles="$seen_titles$pair	${got_task:-$want_task}
"
      why=""; prc=0; rm -f "$proved.proof"
      why=$(DRIVER_PROOF_KEEP="$proved.proof" driver_prove_by_break "$repo" "$tfile" "$tsha" "$bfile" "$(jq -r '.testOnly.break.find' "$ans")" "$(jq -r '.testOnly.break.replace' "$ans")" "$tcmd") || prc=$?
    # A TASK THAT WRITES A DEFERRED TEST commits it red and nothing else. Red is measured
    # in a copy of its commit; green is owed at the end of the task the plan named, and
    # checked there (_driver_build_deferred). Its commits may touch only its tests: a
    # change riding along in this task would be the one commit nothing proved.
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
      why=""; prc=0; rm -f "$proved.proof" "$proved.green"
      why=$(driver_prove_red_at "$repo" "$tfile" "$tsha" "$tcmd") || prc=$?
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
    # AND ITS OWN COMMITS. A pair already proved for an earlier task proves that task
    # again, not this one — same hole as the title, reached by the other door.
    #
    # KEYED ON THE RESOLVED COMMIT, not on the string the model typed. The contract asks
    # for seven characters or more, so `a1b2c3d` and its full sha are two keys for one
    # commit — and that is a third door to the same hole.
    pair="$(git -C "$repo" rev-parse --verify -q "$tsha^{commit}" 2>/dev/null || printf '%s' "$tsha"):$(git -C "$repo" rev-parse --verify -q "$isha^{commit}" 2>/dev/null || printf '%s' "$isha")$(_driver_build_item_key "$task" "$tfile" "$whole")"
    # TWO TASKS ONE CHANGE PROVES ARE ONE TASK. Refused, the model was asked five times
    # to split a change that was rightly one, and the ticket parked on a proof that held
    # (#13584). So the later task is merged into the earlier one, said, and not re-proved.
    if same=$(_driver_build_same_proof "$pair" "$seen_titles"); then
      driver_say "   build '$got_task' is proved by the same two commits as '$same' ($(printf '%s' "$tsha" | cut -c1-8) then $(printf '%s' "$isha" | cut -c1-8)) — one change, so the two are one task: merged, and proved once."
      _driver_build_mark_proved "$proved" "$task" "$ans" "$pair" "${got_task:-$want_task}" true "$tsha" "$isha"
      merged=$((merged+1)); rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$(driver_state_dir "$t")/steps/$slot.started"; continue
    fi
    seen_pairs="$seen_pairs $pair"
    seen_titles="$seen_titles$pair	${got_task:-$want_task}
"
    why=""; prc=0; rm -f "$proved.proof"
    why=$(DRIVER_PROOF_KEEP="$proved.proof" driver_prove_red_green "$repo" "$tfile" "$tsha" "$isha" "$tcmd") || prc=$?
    fi
    if [ "$prc" -eq 0 ]; then
      rm -f "$(driver_state_dir "$t")/steps/$slot.refused" "$(driver_state_dir "$t")/steps/$slot.started"
      DRIVER_PROOF_LINE="$why" _driver_build_mark_proved "$proved" "$task" "$ans" "$pair" "${got_task:-$want_task}" false "$tsha" $isha
      rm -f "$proved.proof"
    else
      printf '%s\n' "$why" > "$(driver_state_dir "$t")/steps/$slot.refused"
    fi
    if [ "$prc" -eq 0 ]; then
      driver_say "   build $(jq -r '.task // "?"' "$ans") — $why"
    elif [ "$prc" -eq 8 ]; then
      # The install's, not the change's: back on the queue, no try spent, no park.
      driver_say "🛑 build $(jq -r '.task // "?"' "$ans") — $why"
      driver_state_set "$t" park_note "$why"
      return "$DRIVER_E_BUSY"
    elif [ "$prc" -eq 5 ]; then
      # Not a rework and not a red: the proof was never taken. Retrying it five times
      # would spend the whole ceiling on a tree this machine cannot build, and then
      # park accusing the change.
      driver_say "✋ build $(jq -r '.task // "?"' "$ans") — $why"
      driver_state_set "$t" park_note "$why"
      return "$DRIVER_E_REFUSED"
    elif [ "$prc" -eq 4 ]; then
      # A HANG IS NOT A FAILING TEST, so it does not go in the retry bucket. Folded in
      # with the rest it was tried five times — at the default ceiling that is five
      # attempts times two proof halves of waiting — and the ticket then parked blaming
      # the change, which is what this step's own header forbids. It returns its own
      # code so the orchestrator parks with the real reason immediately.
      driver_say "✋ build $(jq -r '.task // "?"' "$ans") — $why"
      driver_state_set "$t" park_note "$why"
      return "$DRIVER_E_TIMEOUT"
    else
      driver_say "✋ build $(jq -r '.task // "?"' "$ans") — $why"
      bad=1
    fi
  done

  # EVERY DEFERRED TEST IS OWED AT THE TASK ITS PLAN NAMED: green at that task's end, or
  # that task is sent back. Before the list is read, so an item never passes on a test
  # that was only ever red.
  local drc=0
  _driver_build_deferred "$t" "$repo" || drc=$?
  case "$drc" in 0) ;; 1) bad=1 ;; *) return "$drc" ;; esac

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
      driver_say "   build: all $ntasks task(s) proved red before green — $kept kept from an earlier pass, $((ntasks - kept)) built on this one"
    elif [ "$merged" -gt 0 ]; then
      driver_say "   build: all $ntasks task(s) proved red before green, as $((ntasks - merged)) change(s) — $merged merged into the task proved by the same commits"
    else
      driver_say "   build: all $ntasks task(s) proved red before green"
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

# _driver_build_deferred <ticket> <repo> — each test a task deferred (`testDeferred`) is
# proved at the task its plan names (`provenBy`): red at its own commit, green at the end
# of the named task (driver_prove_deferred). Checked once both tasks are proved, kept or
# built, and again whenever either one's commits move. A test the named task did not turn
# green sends THAT task back, by name: its record is dropped and its next try is told
# which test, from which task, still fails. 0 every one holds, or is not due yet · 1 a
# named task was sent back · else the driver's own code to stop on (out of time, a tree
# that could not be prepared, the machine), with the reason on the record.
_driver_build_deferred() {
  local t="$1" repo="$2" d mp m n tp tfile tcmd tsha gsha why rc sent=0 title
  d="$(driver_state_dir "$t")/steps"
  for mp in "$d"/build-task-*.proved; do
    [ -s "$mp" ] && jq -e '.answer.testDeferred | type == "object"' "$mp" >/dev/null 2>&1 || continue
    m=${mp##*/build-task-}; m=${m%.proved}
    n=$(_driver_build_defers_to "$d/plan.json" "$(jq -c '.task' "$mp")")
    tp="$d/build-task-$n.proved"
    # The named task is not proved: it is already being sent back, and this is owed after it.
    [ "${n:-0}" -gt 0 ] && [ -s "$tp" ] || { rm -f "$mp.green"; continue; }
    tfile=$(jq -r '.answer.testDeferred.test.file' "$mp")
    tcmd=$(jq -r '.answer.testDeferred.command' "$mp")
    tsha=$(git -C "$repo" rev-parse --verify -q "$(jq -r '.answer.testDeferred.testCommit' "$mp")^{commit}" 2>/dev/null)
    # The named task's end: the head its call left, else the last commit that proved it.
    gsha=$(cat "$d/build-task-$n.end" 2>/dev/null)
    [ -n "$gsha" ] && git -C "$repo" merge-base --is-ancestor "$gsha" HEAD 2>/dev/null \
      || gsha=$(git -C "$repo" rev-parse --verify -q "$(jq -r '.commits | last // ""' "$tp")^{commit}" 2>/dev/null)
    [ "$(cat "$mp.green" 2>/dev/null)" != "$tsha $gsha" ] || continue
    rm -f "$mp.green" "$mp.proof"
    title=$(jq -r '.title // "?"' "$tp")
    why=""; rc=0
    why=$(DRIVER_PROOF_KEEP="$mp.proof" driver_prove_deferred "$repo" "$tfile" "$tsha" "$gsha" "$tcmd") || rc=$?
    if [ "$rc" -eq 0 ]; then
      # The whole proof goes on the deferring task's record, for the pull request.
      [ ! -s "$mp.proof" ] || { jq --slurpfile p "$mp.proof" --arg l "$why" '.proof = ($p[0] + {line: $l})' "$mp" > "$mp.tmp" 2>/dev/null && mv "$mp.tmp" "$mp"; }
      rm -f "$mp.proof" "$mp.tmp"
      printf '%s %s' "$tsha" "$gsha" > "$mp.green"
      driver_say "   build $title — turned task $m's deferred test green: $why"
      continue
    fi
    rm -f "$mp.proof"
    case "$rc" in
      1) why="$tfile, the test task $m deferred to this task (\`provenBy\`), passes at its own commit $(printf '%s' "$tsha" | cut -c1-8) in the version this task holds: it was edited until it passes and no longer tests the change. Restore the test; never edit a deferred test to make it pass" ;;
      2) why="$tfile, the test task $m deferred to this task (\`provenBy\`), is not green at the end of this task ($(printf '%s' "$gsha" | cut -c1-8)): $why. This task must turn it green" ;;
      *) why="$tfile, the test task $m deferred to this task (\`provenBy\`), could not be proved at the end of it: $why" ;;
    esac
    case "$rc" in
      8) driver_say "🛑 build $title — $why"; driver_state_set "$t" park_note "$why"; return "$DRIVER_E_BUSY" ;;
      5) driver_say "✋ build $title — $why"; driver_state_set "$t" park_note "$why"; return "$DRIVER_E_REFUSED" ;;
      4) driver_say "✋ build $title — $why"; driver_state_set "$t" park_note "$why"; return "$DRIVER_E_TIMEOUT" ;;
    esac
    printf '%s\n' "$why" > "$d/build-task-$n.refused"
    rm -f "$tp"
    driver_say "✋ build $title — $why"
    sent=1
  done
  return "$sent"
}

# _driver_build_group_goes_on <ticket> <group> <last group> <last slot> <tasks in its session>
# 0 when this task resumes the last call's session: the same named group, under
# DRIVER_BUILD_GROUP_MAX tasks, and that call's context under DRIVER_BUILD_GROUP_CTX.
# A context nobody measured is a fresh session.
_driver_build_group_goes_on() {
  local ctx
  [ -n "$2" ] && [ "$2" = "$3" ] && [ -n "$4" ] || return 1
  [ "$5" -lt "$DRIVER_BUILD_GROUP_MAX" ] || return 1
  [ -s "$(driver_state_dir "$1")/steps/$4.log" ] || return 1
  ctx=$(jq -r --arg s "$4" '.usage[$s] | last | .ctxMax // 0' "$(_driver_state_file "$1")" 2>/dev/null)
  case "$ctx" in ''|*[!0-9]*|0) return 1 ;; esac
  [ "$ctx" -lt "$DRIVER_BUILD_GROUP_CTX" ]
}

# _driver_build_task_fact <ticket> <task> <whole> — the task as the brief reads it. A task of
# a ticket building its whole list carries its item: the session sees no ticket and no list.
# A task that defers its tests (`provenBy`), and the task they are deferred to, are each told
# so here, in the driver's words: what to commit, what to answer, and what is run where.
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
          rule: "The plan defers this task'"'"'s test (`provenBy`). Commit the test alone, failing, change no other file, and answer `testDeferred`, never testFirst. The driver runs it at testCommit and requires it to FAIL; the task named in toTask must turn it green."}} else . end)
    | (if ($owed | length) > 0 then . + {turnsGreen: {tests: $owed,
          rule: "Earlier tasks committed these tests failing and deferred them to this task (`provenBy`). Each must pass at the end of this task: the driver runs them there and sends this task back when one still fails. Prove your own change with your own test as usual, and never edit a deferred test to make it pass."}} else . end)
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
  local t="$1" d list id test i m last all hit pass fails=0 before total kept back stuck=""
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
      # A deferred test proves its file only once the task it named turned it green.
      [ ! -s "$m.green" ] || { jq -e --arg f "$test" '((.answer.testDeferred.test.file // "") | ltrimstr("./")) == ($f | ltrimstr("./"))' "$m" >/dev/null 2>&1 && hit=1; }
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
  # The command the driver ran and what each half printed (_driver_proof_keep), for ship.
  [ ! -s "$m.proof" ] || proof=$(jq -c --arg l "${DRIVER_PROOF_LINE:-}" '. + {line: $l}' "$m.proof" 2>/dev/null) || proof="null"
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
  line="$2 of $DRIVER_MAX_BUILD_TRIES tries used and the tests still do not prove the change"
  [ -z "$reasons" ] || line="$line. Last refusal per unproved task${reasons#;}"
  driver_say "✋ build: $line. Parking."
  driver_state_set "$1" park_note "$line"
  return 0
}
