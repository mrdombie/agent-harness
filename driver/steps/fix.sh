#!/usr/bin/env bash
# steps/fix.sh — the rework round, and the only step that reads what the reviewer
# found.
#
#   driver_step_fix <ticket>
#
# WHY IT EXISTS. `briefs/fix.md` shipped carrying {{BLOCKERS}} and nothing sent it
# anything: there was no step file, `fix` was not in the order, and `grep -rn
# BLOCKERS driver/` was empty outside the tests. A review that graded a Critical
# returned exit 30, the orchestrator rewound to the build step, and the build step
# re-ran the ORIGINAL plan task — blind to what the reviewer had just said. So the
# two-round ceiling bounded a loop that could not act, and both rounds spent an
# agent re-deciding what to build rather than fixing what was wrong.
#
# IT IS A NO-OP UNTIL THERE IS SOMETHING TO FIX, and it says so. On the first pass
# no review has happened, so there are no findings and no agent is started. That is
# what lets it sit in the fixed order rather than being conditionally skipped —
# and a step that is conditionally skipped reports exactly like a step that passed.
#
# EVERY BLOCKING GRADE. What the review left blocking is fixed here, in the change that
# caused it: Critical, Major and Minor after round 1, Critical and Major after a later
# round (its Minors were dropped); a Nit was dropped. Nothing is filed as a ticket: a
# Minor once left as its own follow-up, and every passing review opened new tickets.
#
# AND THE FIX IS REPORTED THE SAME WAY THE BUILD IS. Each cleared finding names the
# commit that added its test and the commit that made it pass, and reports its own red
# and green runs (the contract fixes failedBefore and passedAfter at true). The
# driver holds that report against the branch by git and runs no test again: the owner
# retired the re-run on 2026-12-07 (steps/build.sh says why).
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ai-step.sh" || exit 1
# driver_report_red_green lives with the build step: one reading of a report, used by
# both, so a second copy cannot start disagreeing with it.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/build.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/base-red.sh" || exit 1
# ticket_parts_check: a stored ticket row is read off the ticket again (_driver_fix_ticket_rows).
declare -F ticket_parts_check >/dev/null 2>&1 || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ticket-parts.sh" || exit 1
command -v driver_branch_files >/dev/null 2>&1 || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/format.sh" || exit 1
# The review's own defer: what a round does not block leaves one way.
command -v _driver_review_defer >/dev/null 2>&1 || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/review.sh" || exit 1

# _driver_fix_gates <ticket> — the fix round for gates self-check found red. Every gate
# finding is answered in `gateFixes` with a commit on the branch; a gate is not
# deferrable, because self-check refuses while it is red anyway.
# A SHARED BASE'S RED IS NEVER A FIX ROUND'S. #13044 (2026-10-23): a fix round was
# handed a `test:changed` red from an earlier run, re-ran it, found the test red on clean
# develop too, and parked asking "wait or fix here". So before the model sees a gate red:
#   - one self-check recorded at another head is another run's, never handed on;
#   - under gates.localOnly, a command the local set leaves out is CI's, never handed on;
#   - one red on the trunk commit the branch merged too (driver/base-red.sh, cached per
#     check and commit) is base-red: noted for the one develop-red ticket, not handed on.
# What is left is the branch's own, and blocks as before.
#   - a row read off the TICKET (gate "ticket": a file or an item it names that the branch
#     lacks) is read off the ticket again, as it reads now. Its input is the ticket, not the
#     head, so none of the three above can clear it: when the ticket was wrong, correcting it
#     is the one right answer, and that answer changed nothing this step looked at. #942
#     (2026-12-24): a build parked three times in two hours on a path its ticket had stopped
#     naming, each resume handing the fix session the row written before the correction.
# _driver_fix_ticket_rows <ticket> <tree> — prints the ids the ticket check reports NOW, one a
# line, built as _driver_ticket_parts builds them; 1 when the ticket cannot be read, and then
# every stored row stands. Git and jq only: no session is paid for.
_driver_fix_ticket_rows() {
  local t="$1" wt="$2" bf out
  bf="$(driver_state_dir "$t")/steps/self-check.ticket-body.md"
  driver_ticket_view "$t" body '.body // ""' > "$bf.now" 2>/dev/null || { rm -f "$bf.now"; return 1; }
  mv "$bf.now" "$bf" || return 1
  out=$(ticket_parts_check "$wt" "$bf" "$t" "$(driver_state_dir "$t")/features.json") || true
  printf '%s\n' "$out" | jq -R -r 'select(length > 0) | split("\t") as $r
    | "gate-ticket-" + $r[0] + "-" + ($r[1] | gsub("[^A-Za-z0-9._-]"; "-"))'
}

# _driver_fix_gate_reds <ticket> <tree> <findings> — rewrites <findings> to what is left;
# 1 when nothing is.
_driver_fix_gate_reds() {
  local t="$1" wt="$2" f="$3" head now keep="" i n row id cmd of bred live="" liveread=""
  head=$(cat "$f.head" 2>/dev/null); now=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  if [ -n "$head" ] && [ "$head" != "$now" ]; then
    driver_say "   fix: the self-check reds on file are of $(printf '%s' "$head" | cut -c1-10), not this head $(printf '%s' "$now" | cut -c1-10) — another run's, so none is handed on; self-check runs every gate next"
    rm -f "$f" "$f.head"; return 1
  fi
  n=$(jq -r 'length' "$f" 2>/dev/null); case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if jq -e 'any(.[]?; .gate == "ticket")' "$f" >/dev/null 2>&1; then
    if live=$(_driver_fix_ticket_rows "$t" "$wt"); then liveread=1
    else driver_say "   fix: #$t could not be read, so what it named is handed on as it was recorded"; fi
  fi
  i=0
  while [ "$i" -lt "$n" ]; do
    row=$(jq -c --argjson i "$i" '.[$i]' "$f"); i=$((i+1))
    id=$(jq -r '.id // ""' <<<"$row"); cmd=$(jq -r '.command // ""' <<<"$row"); of=$(jq -r '.outFile // ""' <<<"$row")
    if [ -n "$liveread" ] && [ "$(jq -r '.gate // ""' <<<"$row")" = ticket ] && ! grep -qxF -- "$id" <<<"$live"; then
      driver_say "   fix: $id is no longer what #$t says — the ticket was corrected since this was recorded, so it is not handed on"
      continue
    fi
    if driver_cmd_ci_only "$cmd"; then
      driver_say "   fix: $id (\`$cmd\`) is not in gates.local, and gates.localOnly keeps it for CI — not run here, not handed on"
      continue
    fi
    if [ -n "$of" ] && [ -f "$of" ] && bred=$(driver_base_red_gate "$wt" "$cmd" "$of"); then
      DRIVER_BASE_RED_SHA=$(driver_base_red_sha "$wt")
      driver_base_red_say "$t" fix "$id" "$bred"
      continue
    fi
    # What the trunk run found goes with the gate: a later "it is the base's" is answered from it.
    [ -z "$of" ] || [ ! -f "$of" ] || row=$(jq -c --arg w "$(driver_base_red_gate "$wt" "$cmd" "$of" >/dev/null 2>&1; printf '%s' "${DRIVER_BASE_RED_WHY:-}")" '. + {baseWhy: $w}' <<<"$row")
    keep="$keep$row"$'\n'
  done
  if [ -z "$keep" ]; then rm -f "$f" "$f.head"; return 1; fi
  printf '%s' "$keep" | jq -s . > "$f.t" && mv "$f.t" "$f"
  return 0
}

# _driver_fix_question_base_red <ticket> <tree> — 0, printing the files, when the step's
# question names test files and every one is red, alone, on the trunk commit the branch
# merged and none is a file the branch changed: "wait or fix here" about a base-red.
_driver_fix_question_base_red() {
  local t="$1" wt="$2" q files f branch sha red=""
  q=$(jq -r '.question // ""' "$(driver_state_dir "$t")/steps/fix.json" 2>/dev/null)
  files=$(printf '%s\n' "$q" | grep -oE '[A-Za-z0-9_@.+/-]+\.(test|spec)\.[A-Za-z]+' | sed 's#^\./##' | awk '!seen[$0]++')
  [ -n "$files" ] || return 1
  sha=$(driver_base_red_sha "$wt") || return 1
  branch=$(driver_branch_files "$wt" 2>/dev/null)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    printf '%s\n' "$branch" | grep -qxF -- "$f" && return 1
    [ "$(driver_base_check "$wt" "$sha" "$f" test)" = red ] || return 1
    red="$red${red:+,}$f"
  done <<<"$files"
  printf '%s' "$red"
}

# The note a re-asked step reads, in the words the step answers to.
_driver_fix_base_red_note() { # <files>
  printf -- '- you asked: %s\n  BASE-RED: %s is red on %s itself, at the commit this branch merged, run alone there. This check is red on %s itself; the develop-red ticket owns it; carry on. Never ask about it, never fix it here, never defer for it: answer the findings above and leave it.' \
    "$(jq -r '.question // ""' "$(driver_state_dir "$DRIVER_TICKET")/steps/fix.json" 2>/dev/null | tr '\n' ' ' | cut -c1-600)" \
    "${1//,/, }" "$INTEGRATION_BRANCH" "$INTEGRATION_BRANCH"
}

_driver_fix_gates() { # <ticket>
  local t="$1" d f wt n round rc ans ids bid unanswered="" c bad=0 bred
  d=$(driver_state_dir "$t"); f="$d/steps/self-check.findings.json"
  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] || wt="$MAIN_REPO"
  if ! _driver_fix_gate_reds "$t" "$wt" "$f"; then
    driver_say "   fix: no self-check red is this branch's to repair here; self-check runs every gate next"
    return "$DRIVER_OK"
  fi
  n=$(jq -r 'length' "$f" 2>/dev/null)
  round=$(driver_state_count "$t" fix)
  driver_fact_put "$t" fix BLOCKERS "$(jq -r '
    [.[] | "- id \(.id) · gate · `\(.command)` exited \(.exit)\n  This is a self-check gate, not a review finding: answer it in gateFixes.\n  output (last lines):\n\(.output | split("\n") | map("    " + .) | join("\n"))"]
    | join("\n")' "$f")${DRIVER_FIX_GATE_NOTE:+

$DRIVER_FIX_GATE_NOTE}"
  driver_fact_put "$t" fix DIFF "$(_driver_fix_diff "$wt")"
  driver_fact_put "$t" fix ROUND "$((round + 1))"
  _driver_fix_pm_answers "$t" "$d/steps/pm-answers.json"
  driver_fact_put "$t" fix PM_ANSWERS "$(_driver_fix_pm_fact "$d/steps/pm-answers.json")"

  driver_say "   fix round $((round + 1)): $n red gate(s) from self-check to repair"
  rc=0; driver_ai_step "$t" fix || rc=$?
  if [ "$rc" -eq "$DRIVER_E_QUESTION" ] && [ -z "${DRIVER_FIX_GATE_NOTE:-}" ] \
     && bred=$(_driver_fix_question_base_red "$t" "$wt"); then
    DRIVER_BASE_RED_SHA=$(driver_base_red_sha "$wt")
    driver_base_red_say "$t" fix "the question" "$bred"
    rc=0; DRIVER_FIX_GATE_NOTE=$(_driver_fix_base_red_note "$bred") _driver_fix_gates "$t" || rc=$?
    return "$rc"
  fi
  [ "$rc" -eq 0 ] || return "$rc"
  driver_heal_detached "$t" "$wt" "$(driver_state_get "$t" branch)" || true
  driver_git_actions "$t" "$wt" "$d/steps/fix.json" fix || return "$DRIVER_E_REFUSED"
  driver_format_changed "$t" "$wt" fix || true
  driver_state_bump "$t" fix
  ans="$d/steps/fix.json"
  jq -c '(.replacedTests // [])[]' "$ans" >> "$d/steps/replaced.jsonl" 2>/dev/null || true

  ids=$(jq -r '.[].id' "$f")
  for bid in $ids; do
    jq -e --arg b "$bid" '([.gateFixes[]?.blockerId] + [.cleared[]?.blockerId] + [.deferred[]?.blockerId]) | index($b) != null' \
      "$ans" >/dev/null 2>&1 || unanswered="$unanswered $bid"
  done
  if [ -n "$unanswered" ]; then
    driver_say "✋ fix: red gate(s)${unanswered} appear in no answer. A gate nobody repaired is still red."
    driver_state_set "$t" park_note "the fix round left the red gate(s)${unanswered} unanswered: $(jq -r '[.[] | "\(.id) `\(.command)` exit \(.exit)"] | join("; ")' "$f")"
    return "$DRIVER_E_REFUSED"
  fi
  if [ "$(jq -r '[.deferred[]?] | length' "$ans" 2>/dev/null)" != "0" ]; then
    driver_say "✋ fix: a red gate was deferred — $(jq -r '[.deferred[]? | "\(.blockerId): \(.reason)"] | join("; ")' "$ans")"
    driver_state_set "$t" park_note "the fix round says a red gate is not this change's to repair: $(jq -r '[.deferred[]? | "\(.blockerId): \(.reason)"] | join("; ")' "$ans")"
    driver_state_set "$t" park_cause person
    return "$DRIVER_E_REFUSED"
  fi
  # The commit named is a commit on this branch, or the repair is somewhere else.
  for c in $(jq -r '.gateFixes[]?.commit' "$ans"); do
    if ! git -C "$wt" merge-base --is-ancestor "$c" HEAD 2>/dev/null; then
      driver_say "✋ fix: the gate repair names commit $c, which is not on this branch."
      bad=1
    fi
  done
  if [ "$bad" -ne 0 ]; then
    driver_state_set "$t" park_note "the gate fix round named a commit that is not on the branch: $(jq -r '[.gateFixes[]?.commit] | join(" ")' "$ans")"
    return "$DRIVER_E_REFUSED"
  fi
  # Answered once. Self-check re-runs every gate next and is the proof.
  mv "$f" "$d/steps/self-check.findings.answered.json"; rm -f "$f.head"
  driver_say "   fix: $n red gate(s) repaired — self-check re-runs every gate next"
  return "$DRIVER_OK"
}

# _driver_fix_pm_answers <ticket> <out> — the ticket's `## PM answer` comments as
# [{ref, createdAt, body}], oldest first; [] when there are none or none could be read.
# An answer already on the ticket is a call already made, and a fixer never shown it
# deferred three findings the PM had accepted a non-test proof for.
_driver_fix_pm_answers() { # <ticket> <out>
  local j
  j=$(swarm_gh issue view "$1" --repo "$REPO_SLUG" --json comments 2>/dev/null) || j=""
  [ -n "$j" ] || j='{}'
  printf '%s' "$j" | jq -c '[(.comments // []) | to_entries[]
      | select((.value.body // "") | test("^\\s*## PM answer"))
      | {ref: (.value.url // "comment \(.key + 1)"), createdAt: (.value.createdAt // ""), body: .value.body}]' \
    > "$2" 2>/dev/null || printf '[]' > "$2"
}

_driver_fix_pm_fact() { # <answers.json>
  local n; n=$(jq 'length' "$1" 2>/dev/null)
  if [ "${n:-0}" -eq 0 ]; then
    printf '(none — the ticket carries no comment headed "## PM answer", so every finding is cleared with a test or deferred)'
    return 0
  fi
  jq -r '.[] | "- ref: \(.ref)\(if .createdAt != "" then " (\(.createdAt))" else "" end)\n\(.body | split("\n") | map("    " + .) | join("\n"))"' "$1"
}

# _driver_fix_pm_allows <answers.json> <blocker> <kind> — the refs, one a line, of the
# PM answers that name the finding as a word and accept that kind of proof.
_driver_fix_pm_allows() { # <answers.json> <blocker> <kind>
  local re='mutation' i n body
  [ "$3" = commit ] && re='commit'
  n=$(jq 'length' "$1" 2>/dev/null); i=0
  while [ "$i" -lt "${n:-0}" ]; do
    body=$(jq -r --argjson i "$i" '.[$i].body' "$1")
    if printf '%s' "$body" | grep -qwF -- "$2" && printf '%s' "$body" | grep -qi -- "$re"; then
      jq -r --argjson i "$i" '.[$i].ref' "$1"
    fi
    i=$((i+1))
  done
}

# _driver_fix_pm_proof <tree> <answers.json> <review.json> <entry> — checks one
# pmProofs entry, printing why. 0 accepted · 3 not allowed or not checkable. A non-test
# proof is accepted only when a PM answer names the finding and accepts that kind. A
# mutation is the fix session's own run: the driver checks the break names code in
# that commit (driver_report_by_break) and plants nothing.
_driver_fix_pm_proof() { # <tree> <answers.json> <review.json> <entry-json>
  local wt="$1" pa="$2" review="$3" e="$4" bid ref kind c body cs named="" tok tf
  bid=$(jq -r '.blockerId // ""' <<<"$e"); ref=$(jq -r '.pmAnswer // ""' <<<"$e")
  kind=$(jq -r '.kind // ""' <<<"$e"); c=$(jq -r '.commit // ""' <<<"$e")
  body=$(jq -r --arg r "$ref" '[.[] | select(.ref == $r) | .body] | last // empty' "$pa" 2>/dev/null)
  if [ -z "$body" ]; then
    printf 'cites PM answer "%s", which is not a ## PM answer comment on the ticket\n' "$ref"; return 3
  fi
  if ! grep -qxF -- "$ref" <<<"$(_driver_fix_pm_allows "$pa" "$bid" "$kind")"; then
    printf 'PM answer %s does not name %s and accept a %s proof for it\n' "$ref" "$bid" "$kind"; return 3
  fi
  cs=$(git -C "$wt" rev-parse --verify -q "$c^{commit}" 2>/dev/null) || {
    printf 'commit %s does not resolve\n' "$c"; return 3; }
  git -C "$wt" merge-base --is-ancestor "$cs" HEAD 2>/dev/null || {
    printf 'commit %s is not on this branch\n' "$(printf '%s' "$c" | cut -c1-10)"; return 3; }
  case "$kind" in
    mutation)
      driver_report_by_break "$wt" "$(jq -r '.testFile // ""' <<<"$e")" "$cs" \
        "$(jq -r '.break.file // ""' <<<"$e")" "$(jq -r '.break.find // ""' <<<"$e")" \
        "$(jq -r '.break.replace // ""' <<<"$e")"
      return $? ;;
    commit)
      for tok in $(printf '%s' "$body" | grep -oE '[0-9a-f]{7,40}'); do
        [ "$(git -C "$wt" rev-parse --verify -q "$tok^{commit}" 2>/dev/null)" = "$cs" ] && { named=1; break; }
      done
      [ -n "$named" ] || { printf 'PM answer %s names no commit that is %s\n' "$ref" "$(printf '%s' "$c" | cut -c1-10)"; return 3; }
      tf=$(jq -r --arg b "$bid" '[.findings[]? | select(.id == $b) | .file] | first // ""' "$review" 2>/dev/null)
      if [ -z "$tf" ] || ! grep -qxF -- "$tf" <<<"$(git -C "$wt" show --name-only --format= "$cs" 2>/dev/null)"; then
        printf 'commit %s does not touch %s, the file the finding names\n' "$(printf '%s' "$c" | cut -c1-10)" "${tf:-(none)}"; return 3
      fi
      printf 'commit %s is on the branch, is the one PM answer %s names, and touches %s\n' "$(printf '%s' "$c" | cut -c1-10)" "$ref" "$tf"
      return 0 ;;
  esac
  printf 'kind "%s" is neither mutation nor commit\n' "$kind"; return 3
}

# _driver_fix_auto_proof <tree> <trunk> <review.json> <entry> — checks one autoProofs
# entry, printing why. 0 accepted · 3 the commit is not that kind, or its break names
# nothing. A finding no red-then-green pair can show, fixed by a commit that is only
# docs, only comments, only wording or only tests, had one answer from the PM every
# time; it is the machine's now. The class is read off the commit's diff by
# scripts/proof-class.py, never taken from the fixer. A test-only fix also names a
# mutation in non-test code, which the fix session plants and restores itself; the
# driver checks it names code in that commit and plants nothing.
_driver_fix_auto_proof() { # <tree> <trunk> <review.json> <entry-json>
  local wt="$1" trunk="$2" review="$3" e="$4" bid kind c cs tf why rc tfile bfile
  bid=$(jq -r '.blockerId // ""' <<<"$e"); kind=$(jq -r '.kind // ""' <<<"$e"); c=$(jq -r '.commit // ""' <<<"$e")
  tfile=$(jq -r '.testFile // ""' <<<"$e"); bfile=$(jq -r '.break.file // ""' <<<"$e")
  cs=$(git -C "$wt" rev-parse --verify -q "$c^{commit}" 2>/dev/null) || {
    printf 'commit %s does not resolve\n' "${c:-(none)}"; return 3; }
  git -C "$wt" merge-base --is-ancestor "$cs" HEAD 2>/dev/null || {
    printf 'commit %s is not on this branch\n' "$(printf '%s' "$c" | cut -c1-10)"; return 3; }
  tf=$(jq -r --arg b "$bid" '[.findings[]? | select(.id == $b) | .file] | first // ""' "$review" 2>/dev/null)
  [ -n "$tf" ] || { printf 'the review names no file for %s, so the commit cannot be held to it\n' "$bid"; return 3; }
  rc=0
  why=$(python3 -I "$KIT_ROOT/scripts/proof-class.py" check --repo "$wt" --commit "$cs" --kind "$kind" \
          --file "$tf" ${trunk:+--trunk "$trunk"} --cfg "${HARNESS_CFG:-}" \
          ${tfile:+--test-file "$tfile"} ${bfile:+--break-file "$bfile"} 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then printf '%s\n' "$why"; return 3; fi
  [ "$kind" = test-only ] || { printf '%s\n' "$why"; return 0; }
  local by brc=0
  by=$(driver_report_by_break "$wt" "$tfile" "$cs" "$bfile" "$(jq -r '.break.find // ""' <<<"$e")" \
         "$(jq -r '.break.replace // ""' <<<"$e")") || brc=$?
  printf '%s; %s\n' "$why" "$by"
  return "$brc"
}

# A park that asks for what the driver now accepts itself: "no red/green pair is
# possible — will you accept a mutation proof / the fixing commit?"
DRIVER_FIX_AUTO_ASK_RE='mutation proof|commit proof|no red.{0,12}green|red.then.green pair|(wording|comment|docs?|test)[- ]only'

# _driver_fix_critic_head <pr> — the head the critic last FAILED, from the judge's own
# ledger (pr, head, set, verdict, state, url); nothing when it has none.
_driver_fix_critic_head() { # <pr>
  [ -n "$1" ] || return 0
  awk -F'\t' -v p="$1" '$1 == p && $5 == "failure" { h = $2 } END { if (h != "") print h }' \
    "${CRITIC_JUDGE_DIR:-$STATE_DIR/swarm/critic-judge}/verdicts.tsv" 2>/dev/null
}

# _driver_fix_stale_check <tree> <judged-head> <sha…> — 0 when every cited commit is on
# this branch and none is in the head the critic failed: the finding was judged on a
# tree without them, so the critic judging the pushed head again is the proof.
_driver_fix_stale_check() { # <tree> <judged-head> <sha…>
  local wt="$1" jh="$2" c cs jhs; shift 2
  [ -n "$jh" ] || { printf "the critic's failing verdict is not in its ledger, so \"after the critic's run\" cannot be checked\n"; return 1; }
  jhs=$(git -C "$wt" rev-parse --verify -q "$jh^{commit}" 2>/dev/null) || {
    printf 'the head the critic judged (%s) is not in this clone\n' "$(printf '%s' "$jh" | cut -c1-10)"; return 1; }
  for c in "$@"; do
    cs=$(git -C "$wt" rev-parse --verify -q "$c^{commit}" 2>/dev/null) || { printf 'commit %s does not resolve\n' "$c"; return 1; }
    git -C "$wt" merge-base --is-ancestor "$cs" HEAD 2>/dev/null || { printf 'commit %s is not on this branch\n' "$c"; return 1; }
    if git -C "$wt" merge-base --is-ancestor "$cs" "$jhs" 2>/dev/null; then
      printf 'commit %s was already in %s, the head the critic failed\n' "$c" "$(printf '%s' "$jh" | cut -c1-10)"; return 1
    fi
  done
  printf 'commit(s) %s are on the branch and came after %s, the head the critic failed: the critic judges the pushed head again\n' "$*" "$(printf '%s' "$jh" | cut -c1-10)"
}

# _driver_fix_pr_body_now <pr> <out> — the description GitHub holds now, written to
# <out>; prints the PR's labels, space-separated. 1 when it cannot be read.
_driver_fix_pr_body_now() { # <pr> <out>
  local j
  [ -n "$1" ] || return 1
  j=$(swarm_gh pr view "$1" --repo "$REPO_SLUG" --json body,labels 2>/dev/null) || return 1
  printf '%s' "$j" | jq -e 'has("body")' >/dev/null 2>&1 || return 1
  printf '%s' "$j" | jq -r '.body // ""' > "$2" || return 1
  printf '%s' "$j" | jq -r '[(.labels // [])[].name] | join(" ")'
}

# _driver_fix_pr_body_at <pr> <epoch> <out> — the description as GitHub's edit history
# held it at <epoch>: the newest recorded version no later than it. A description never
# edited has no history, so it is the current one. 1 when it cannot be read.
_driver_fix_pr_body_at() { # <pr> <epoch> <out>
  local j
  [ -n "$1" ] || return 1
  j=$(swarm_gh api graphql \
        -f query='query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p){userContentEdits(first:100){nodes{editedAt diff}}}}}' \
        -f o="${REPO_SLUG%%/*}" -f n="${REPO_SLUG#*/}" -F p="$1" 2>/dev/null) || return 1
  printf '%s' "$j" | jq -e '.data.repository.pullRequest.userContentEdits.nodes | type == "array"' >/dev/null 2>&1 || return 1
  if [ "$(printf '%s' "$j" | jq '.data.repository.pullRequest.userContentEdits.nodes | length')" = 0 ]; then
    _driver_fix_pr_body_now "$1" "$3" >/dev/null; return $?
  fi
  printf '%s' "$j" | jq -e -r --argjson t "$2" '[.data.repository.pullRequest.userContentEdits.nodes[]
      | select((.editedAt | sub("\\.[0-9]+"; "") | fromdateiso8601) <= $t)]
      | max_by(.editedAt) // error("none") | .diff | strings' > "$3" 2>/dev/null
}

_driver_fix_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# _driver_fix_body_proof <tree> <trunk> <pr> <review.json> <entry> <keep-dir> — proves one
# bodyProofs entry, printing why. The driver reads both descriptions from GitHub and runs
# the named check on each, the branch's changed paths on stdin: it must fail on the one
# the review judged and pass on the one now, so the edit is the only thing that varies.
# 0 proved, 3 not proved, 4 the check timed out.
_driver_fix_body_proof() { # <tree> <trunk> <pr> <review.json> <entry-json> <keep-dir>
  local wt="$1" trunk="$2" pr="$3" review="$4" e="$5" keep="$6" cmd bid at labels tmp rc_old rc_new changed=""
  bid=$(jq -r '.blockerId // ""' <<<"$e"); cmd=$(jq -r '.command // ""' <<<"$e")
  [ -n "$cmd" ] || { printf 'names no check command\n'; return 3; }
  [ -n "$pr" ] || { printf 'the run has no pull request, so there is no description to check\n'; return 3; }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/driver-body-proof-XXXXXX")
  labels=$(_driver_fix_pr_body_now "$pr" "$tmp/now.md") || {
    rm -rf "$tmp"; printf 'the description of PR #%s could not be read from GitHub\n' "$pr"; return 3; }
  at=$(_driver_fix_mtime "$review")
  if [ -z "$at" ] || ! _driver_fix_pr_body_at "$pr" "$at" "$tmp/was.md"; then
    rm -rf "$tmp"; printf 'the description PR #%s had when the review judged it could not be read from its edit history\n' "$pr"; return 3
  fi
  cp "$tmp/now.md" "$keep/fix.body-now.$bid.md" 2>/dev/null || true
  cp "$tmp/was.md" "$keep/fix.body-reviewed.$bid.md" 2>/dev/null || true
  [ -z "$trunk" ] || changed=$(git -C "$wt" diff --name-only "$trunk"...HEAD 2>/dev/null)
  _driver_fix_body_run() { # <body-file> <out>
    ( cd "$wt" || exit 2
      export BODY_FILE="$1" LABELS="$labels" ROOT="$wt"
      printf '%s\n' "$changed" | driver_run_project "$DRIVER_CMD_TIMEOUT" "$cmd" ) >"$2" 2>&1
  }
  rc_new=0; _driver_fix_body_run "$tmp/now.md" "$tmp/now.out" || rc_new=$?
  rc_old=0; _driver_fix_body_run "$tmp/was.md" "$tmp/was.out" || rc_old=$?
  if [ "$rc_new" -eq 124 ] || [ "$rc_old" -eq 124 ]; then
    rm -rf "$tmp"; printf 'the check `%s` timed out after %ss\n' "$cmd" "$DRIVER_CMD_TIMEOUT"; return 4
  fi
  if [ "$rc_new" -ne 0 ]; then
    printf 'the check `%s` fails on the description now (exit %s): %s\n' "$cmd" "$rc_new" "$(_driver_fail_lines "$tmp/now.out")"
    rm -rf "$tmp"; return 3
  fi
  if [ "$rc_old" -eq 0 ]; then
    rm -rf "$tmp"
    printf 'the check `%s` already passes on the description the review judged, so the edit proved nothing\n' "$cmd"; return 3
  fi
  rm -rf "$tmp"
  printf 'the check `%s` fails on the description the review judged (exit %s) and passes on the description now, both read from PR #%s\n' "$cmd" "$rc_old" "$pr"
}

_driver_fix_diff() { # <tree>
  local wt="$1" r trunk="" diff=""
  for r in "origin/$INTEGRATION_BRANCH" "$INTEGRATION_BRANCH"; do
    git -C "$wt" rev-parse --verify -q "$r" >/dev/null 2>&1 && { trunk="$r"; break; }
  done
  [ -z "$trunk" ] || diff=$(driver_handover_diff "$wt" "$trunk"...HEAD)
  printf '%s' "${diff:-(none — nothing to diff: no $INTEGRATION_BRANCH resolves in $wt, or the branch carries no change)}"
}

# _driver_fix_polish_back <ticket> <review.json> <polish-id> <why> — a ride-along polish
# item this change did not finish goes back free on its list (any take released), is
# noted in the PR's "Minor, deferred", and blocks nothing.
_driver_fix_polish_back() {
  local t="$1" review="$2" bid="$3" why="$4" x n it pl="${DRIVER_POLISH_LIST:-$KIT_ROOT/scripts/polish-list.sh}"
  x=$(jq -c --arg b "$bid" '[.findings[]? | select(.id == $b)] | first // empty' "$review" 2>/dev/null)
  [ -n "$x" ] || return 0
  n=$(printf '%s' "$x" | jq -r '.file // ""' | sed -n 's/.*#\([0-9][0-9]*\).*/\1/p')
  it=$(printf '%s' "$x" | jq -r '.summary // ""')
  [ -z "$n" ] || bash "$pl" forget "$t" "$n" "$it" >/dev/null 2>&1 || true
  printf '%s' "$x" | jq -c --arg l "#${n:-?}" --arg w "$why" --argjson r "$(driver_state_count "$t" review)" \
    '{grade, file, line, summary: (.summary + " — back on its list: " + $w), round: $r, list: $l}' \
    >> "$(driver_state_dir "$t")/steps/review.deferred.jsonl"
  driver_say "   fix: polish $bid is back on polish list #${n:-?} ($why) — it rides along with the next change there"
}

# _driver_fix_mf_file_deferred <ticket> <review.json> <deferred json> <round> — MERGE FIRST:
# each deferred finding the review graded below Critical leaves the review's findings and is
# dropped, noted for the PR — never filed as a ticket (the owner, 2026-11-02). Prints the
# deferrals left: the Criticals, and any whose grade the review did not record.
# _driver_fix_standing_deferred <ticket> <review.json> <left json> <round> <changed files> —
# prints the deferrals still owed. One whose finding names a file the change does not touch,
# and that a `## PM answer` on the ticket names as standing, is standing: recorded in
# review.deferred.jsonl on the sweep list, said, and dropped from the review, whatever its
# grade. Anything else stays: no file, a touched file, or no PM answer.
# _driver_fix_pm_standing <ticket> <blocker> — 0 when a `## PM answer` comment on the ticket
# names the finding as a word and calls it standing. A file the change does not touch is not
# proof on its own that a finding is old: a change to shared code can break a screen it never
# edits. A person has to have said so, in the same answers the fix step already reads.
_driver_fix_pm_standing() {
  local t="$1" bid="$2" pa n i body
  pa=$(mktemp); _driver_fix_pm_answers "$t" "$pa"
  n=$(jq 'length' "$pa" 2>/dev/null); i=0
  while [ "$i" -lt "${n:-0}" ]; do
    body=$(jq -r --argjson i "$i" '.[$i].body' "$pa")
    if printf '%s' "$body" | grep -qwF -- "$bid" && printf '%s' "$body" | grep -qiw -- 'standing'; then
      rm -f "$pa"; return 0
    fi
    i=$((i+1))
  done
  rm -f "$pa"; return 1
}

_driver_fix_standing_deferred() {
  local t="$1" review="$2" left="$3" round="$4" changed="$5" x bid f file keep="[]" done_ids=""
  while IFS= read -r x; do
    [ -n "$x" ] || continue
    bid=$(jq -r '.blockerId // ""' <<<"$x")
    f=$(jq -c --arg b "$bid" '[.findings[]? | select(.id == $b)] | first // {}' "$review" 2>/dev/null)
    file=$(jq -r '.file // "" | sub(":[0-9]+$"; "")' <<<"$f")
    if [ -z "$file" ] || printf '%s\n' "$changed" | grep -qxF -- "$file" \
       || ! _driver_fix_pm_standing "$t" "$bid"; then
      keep=$(jq -c --argjson x "$x" '. + [$x]' <<<"$keep"); continue
    fi
    jq -c --argjson r "$round" --arg why "$(jq -r '.reason // ""' <<<"$x")" '{id, grade, file, line, summary: (.summary + " — standing: this change does not touch the file. " + $why), round: $r, list: "sweep"}' <<<"$f" \
      >> "$(driver_state_dir "$t")/steps/review.deferred.jsonl"
    done_ids="$done_ids $bid"
    driver_say "   fix: $bid names $file, which this change does not touch — standing, sent to the sweep, and the change goes on" >&2
  done < <(jq -c '.[]' <<<"$left")
  if [ -n "$done_ids" ]; then
    jq --arg ids "$done_ids" '($ids | split(" ") | map(select(length > 0))) as $d
        | .findings = [(.findings // [])[] | select((.id // "") as $i | $d | index($i) | not)]' "$review" > "$review.t" && mv "$review.t" "$review"
  fi
  printf '%s' "$keep"
}

_driver_fix_mf_file_deferred() {
  local t="$1" review="$2" left="$3" round="$4" x bid g f keep="[]" done_ids="" list=dropped
  while IFS= read -r x; do
    [ -n "$x" ] || continue
    bid=$(jq -r '.blockerId // ""' <<<"$x")
    g=$(jq -r --arg b "$bid" '[.findings[]? | select(.id == $b) | .grade // ""] | first // ""' "$review" 2>/dev/null)
    case "$g" in major|minor) ;; *) keep=$(jq -c --argjson x "$x" '. + [$x]' <<<"$keep"); continue ;; esac
    f=$(jq -c --arg b "$bid" '[.findings[]? | select(.id == $b)] | first' "$review")
    jq -c --arg l "$list" --argjson r "$round" --arg why "$(jq -r '.reason // ""' <<<"$x")" '{id, grade, file, line, summary: (.summary + " — the fix round could not fix it here: " + $why), round: $r, list: $l}' <<<"$f" \
      >> "$(driver_state_dir "$t")/steps/review.deferred.jsonl"
    done_ids="$done_ids $bid"
    driver_say "   fix: $bid ($g) could not be fixed here — merge first: dropped, noted in the PR, and the change ships" >&2
  done < <(jq -c '.[]' <<<"$left")
  if [ -n "$done_ids" ]; then
    jq --arg ids "$done_ids" '($ids | split(" ") | map(select(length > 0))) as $d
        | .findings = [(.findings // [])[] | select((.id // "") as $i | $d | index($i) | not)]' "$review" > "$review.t" && mv "$review.t" "$review"
  fi
  printf '%s' "$keep"
}

# _driver_fix_drop_nonblocking <ticket> <fix.json> <graded json> <round> — a deferral of a
# finding this round does not block leaves `deferred` and never refuses: a Minor from
# round 2 was dropped or sent to the sweep (_driver_review_defer), a Nit was dropped, and
# one the driver already deferred this cycle (review.deferred.jsonl) is gone already. The grade is the one the review recorded, never the fixer's wording; an id
# found in neither stays, unless the critic's check only warns until the release.
_driver_fix_drop_nonblocking() {
  local t="$1" ans="$2" graded="$3" round="$4" late dj kept dropped
  late=$(driver_blocking_grades "$round")
  dj="$(driver_state_dir "$t")/steps/review.deferred.jsonl"
  [ -s "$dj" ] && graded=$(jq -c --slurpfile x "$dj" '. + [$x[] | select((.id // "") != "") | {id, grade: (.grade // ""), was: "deferred"}]' <<<"$graded" 2>/dev/null || printf '%s' "$graded")
  # Not a review finding while the critic's check warns until the release: the critic
  # handed this round nothing (driver_fact_critic_findings), so it is no blocker either.
  local warn=""
  command -v release_check_nonblocking >/dev/null 2>&1 \
    && release_check_nonblocking "$(driver_opt review.judge.context "Design critic")" "$(driver_critic_labels "$t")" && warn=1
  dropped=$(jq -c --argjson g "$graded" --arg late "$late" --arg warn "$warn" '[.deferred[]? | .blockerId as $b
      | ([$g[] | select(.id == $b)] | first) as $f
      | if $f == null then (select($warn != "") | . + {grade: "a check that warns until the release"})
        else (select($f.was == "deferred" or (($f.sameChange // false) != true and (($late | split(" ")) | index($f.grade)) == null)) | . + {grade: $f.grade}) end]' "$ans" 2>/dev/null)
  [ "${dropped:-[]}" != "[]" ] && [ -n "$dropped" ] || return 0
  kept=$(jq -c --argjson x "$dropped" '[.deferred[]? | .blockerId as $b | select([$x[].blockerId] | index($b) | not)]' "$ans")
  jq --argjson d "$kept" '.deferred = $d' "$ans" > "$ans.t" && mv "$ans.t" "$ans"
  driver_say "   fix: $(jq -r 'length' <<<"$dropped") deferred finding(s) do not block in review round $round ($late) — $(jq -r '[.[] | "\(.blockerId) (\(.grade))"] | join(", ")' <<<"$dropped"): a Minor was dropped or sent to the sweep, a Nit was dropped; no refusal"
}

# _driver_fix_whole_ids <answer> <review> — an answered id that is short for exactly one of the
# review's finding ids (R1 for R1-undone-note, or the same id in another case) is rewritten
# to that id. Short for two, or for none, is left as written and refused as unanswered.
_driver_fix_whole_ids() {
  local ans="$1" review="$2" ids
  ids=$(jq -c '[.findings[]? | (.id // empty) | tostring]' "$review" 2>/dev/null) || return 0
  [ -n "$ids" ] && [ "$ids" != "[]" ] || return 0
  jq --argjson ids "$ids" '
    def whole: . as $a
      | if ($a | type) != "string" or ($ids | index($a)) != null then $a
        else ($a | ascii_downcase) as $l
          | [ $ids[] | select((ascii_downcase) as $i
              | $i == $l or (($i | startswith($l)) and ($i[($l | length):($l | length) + 1] | test("^[-_.: ]$")))) ] as $m
          | if ($m | length) == 1 then $m[0] else $a end
        end;
    reduce ("cleared", "pmProofs", "autoProofs", "bodyProofs", "deferred") as $k (.;
      if (.[$k] | type) == "array"
      then .[$k] |= map(if type == "object" and has("blockerId") then .blockerId |= whole else . end)
      else . end)' "$ans" > "$ans.ids" 2>/dev/null && mv "$ans.ids" "$ans" || rm -f "$ans.ids"
}

driver_step_fix() { # <ticket>
  local t="${1:?driver_step_fix: need a ticket}"
  local d review round wt trunk r diff blockers n rc ans i ncleared
  local tfile tcmd tsha isha why prc bad=0 bid
  export DRIVER_TICKET="$t"
  d=$(driver_state_dir "$t")
  review="$d/steps/review.json"

  # A RED SELF-CHECK COMES HERE TOO. A gate failure the model can repair — a test
  # that does not compile, a lint error — ended the run with nothing tried. The gate
  # output is the finding; the proof of the fix is self-check re-running every gate
  # straight after this step, so nothing is pushed past a red one.
  if [ -s "$d/steps/self-check.findings.json" ]; then
    _driver_fix_gates "$t"
    return $?
  fi

  if [ ! -f "$review" ]; then
    driver_say "   fix: no review has run yet, so there is nothing to fix."
    return "$DRIVER_OK"
  fi
  driver_drop_critic_findings "$review" fix "$t" || true

  # WHAT BLOCKS IS THE ROUND'S, HERE AS IN THE REVIEW. Read off the review round the
  # driver counted and the grade the review recorded, never the fixer's wording: from
  # round 2 a Minor does not block, before the fixer and after it.
  local fround bsel graded
  fround=$(driver_state_count "$t" review); [ "${fround:-0}" -ge 1 ] 2>/dev/null || fround=1
  bsel=$(driver_blocking_select "$fround")
  graded=$(jq -c '[.findings[]? | {id: (.id // ""), grade: (.grade // ""), sameChange: (.sameChange // false)}]' "$review" 2>/dev/null)
  [ -n "$graded" ] || graded='[]'
  _driver_review_defer "$t" "$review" "$fround"

  # ONE READER FOR "WHAT BLOCKS". The review step's own selector, so the list this
  # step is handed and the list that sent the work back cannot differ.
  n=$(jq -r "[.findings[]? | $bsel] | length" "$review" 2>/dev/null)
  if [ "${n:-0}" -eq 0 ]; then
    driver_say "   fix: the review graded nothing that blocks, so there is nothing to fix."
    return "$DRIVER_OK"
  fi

  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] || wt="$MAIN_REPO"
  trunk=""
  for r in "origin/$INTEGRATION_BRANCH" "$INTEGRATION_BRANCH"; do
    git -C "$wt" rev-parse --verify -q "$r" >/dev/null 2>&1 && { trunk="$r"; break; }
  done
  diff=""
  # The diff of the files the findings name, the rest by name: the step reads more itself.
  local -a ffiles=(); local p changed=""
  [ -z "$trunk" ] || changed=$(git -C "$wt" diff --name-only "$trunk"...HEAD 2>/dev/null)
  while IFS= read -r p; do [ -n "$p" ] && printf '%s\n' "$changed" | grep -qxF -- "$p" && ffiles+=("$p"); done \
    < <(jq -r "[.findings[]? | $bsel | .file // empty | sub(\":[0-9]+\$\"; \"\")] | unique | .[]" "$review" 2>/dev/null)
  [ -z "$trunk" ] || diff=$(driver_handover_diff "$wt" "$trunk"...HEAD ${ffiles[@]+"${ffiles[@]}"})

  # VERBATIM, WITH THE GRADE AND THE PROPOSED FIX. A finding summarised on the way
  # here is a finding the fixer answers a paraphrase of.
  # THE CONTRACT'S OWN KEYS, with no alternates. `id`, `file`, `line`, `summary`,
  # `reason` and `fix` are all required by briefs/schemas/review.json, so a `//`
  # fallback to a second spelling would be this driver reading a shape the contract
  # forbids — the exact defect that made the plan step refuse its own valid example.
  blockers=$(jq -r '
    [.findings[]? | '"$bsel"'
     | "- id \(.id) · \(.grade) · \(.file):\(.line)\n  \(.summary)\n  why: \(.reason)\n  proposed: \(.fix)\(if .class then "\n  class: \(.class) — fix every instance, not only this line: \((.instances // []) | join(", "))" else "" end)"]
    | join("\n")' "$review" 2>/dev/null)

  round=$(driver_state_count "$t" fix)
  local proofnote; proofnote=$(driver_state_get "$t" fix_proof_note)
  [ -z "$proofnote" ] || blockers="$blockers

THE LAST FIX ROUND'S ANSWER WAS SENT BACK, so answer again. For each cleared finding: commit the test alone first (testCommit) so it FAILS at that commit, then commit the fix (implCommit) so it passes, run it both times yourself (failedBefore, passedAfter are your report of those runs). testCommit and implCommit are two commits, and the test file is in both. What did not hold:
$proofnote"
  local basenote; basenote=$(driver_state_get "$t" fix_base_note)
  [ -z "$basenote" ] || blockers="$blockers

$basenote"
  ! driver_fix_all_open "$t" || blockers="$blockers

ON THIS TICKET a Major or a Minor in a file this change touches is not deferrable, merge first or not: fix each one here. One you defer stops the run for a person."
  driver_fact_put "$t" fix BLOCKERS "$blockers"
  local pa="$d/steps/pm-answers.json"
  _driver_fix_pm_answers "$t" "$pa"
  driver_fact_put "$t" fix PM_ANSWERS "$(_driver_fix_pm_fact "$pa")"
  driver_fact_put "$t" fix DIFF \
    "${diff:-(none — nothing to diff: no $INTEGRATION_BRANCH resolves in $wt, or the branch carries no change)}"
  driver_fact_put "$t" fix ROUND "$((round + 1))"

  driver_say "   fix round $((round + 1)): $n blocking finding(s) to clear"
  rc=0; driver_ai_step "$t" fix || rc=$?
  # A QUESTION THE MACHINE ANSWERS IS NOT A PARK. "No red/green pair is possible —
  # accept the commit / a mutation?" had one answer from the PM every time; it is
  # asked once more, pointed at autoProofs, and the driver checks what comes back.
  local autokinds; autokinds=$(driver_auto_proof_kinds)
  if [ "$rc" -eq "$DRIVER_E_QUESTION" ] && [ -z "$proofnote" ] && [ -n "$autokinds" ] \
     && grep -qiE -- "$DRIVER_FIX_AUTO_ASK_RE" <<<"$(jq -r '.question // ""' "$d/steps/fix.json" 2>/dev/null)"; then
    driver_state_set "$t" fix_proof_note "- you asked: $(jq -r '.question' "$d/steps/fix.json" | tr '\n' ' ' | cut -c1-600)
  That is not a question for a person. A finding no red-then-green pair can show, fixed by a commit that is only $autokinds, goes in autoProofs naming the kind and the commit (test-only also names testFile, command and a break in non-test code). The driver reads the commit's diff itself; for test-only, plant the break yourself (red, then green once restored) and name it."
    driver_say "↩ fix: asked whether a docs/comment/wording/test-only fix can be accepted without a red-then-green pair — the driver checks that itself; asking the fix step once more, pointed at autoProofs"
    rc=0; driver_step_fix "$t" || rc=$?
    driver_state_set "$t" fix_proof_note ""
    return "$rc"
  fi
  # "WAIT OR FIX HERE" ABOUT A TEST RED ON THE TRUNK ITSELF is not a question: read on the
  # trunk commit, noted for the develop-red ticket, and the step asked once more to carry on.
  local qbred
  if [ "$rc" -eq "$DRIVER_E_QUESTION" ] && [ -z "$basenote" ] \
     && qbred=$(_driver_fix_question_base_red "$t" "$wt"); then
    DRIVER_BASE_RED_SHA=$(driver_base_red_sha "$wt")
    driver_base_red_say "$t" fix "the question" "$qbred"
    driver_state_set "$t" fix_base_note "$(_driver_fix_base_red_note "$qbred")"
    rc=0; driver_step_fix "$t" || rc=$?
    driver_state_set "$t" fix_base_note ""
    return "$rc"
  fi
  [ "$rc" -eq 0 ] || return "$rc"
  driver_heal_detached "$t" "$wt" "$(driver_state_get "$t" branch)" || true
  driver_git_actions "$t" "$wt" "$d/steps/fix.json" fix || return "$DRIVER_E_REFUSED"
  driver_format_changed "$t" "$wt" fix || true
  driver_state_bump "$t" fix
  ans="$d/steps/fix.json"
  _driver_fix_whole_ids "$ans" "$review"
  # The tests this round reworded or removed, on the same ledger build appends to.
  jq -c '(.replacedTests // [])[]' "$ans" >> "$d/steps/replaced.jsonl" 2>/dev/null || true

  # EVERY BLOCKER IS ACCOUNTED FOR. A Critical or a Major is not deferrable, so a
  # finding that is in neither `cleared` nor `deferred` is one nobody answered —
  # and the step would otherwise report a clean round about it.
  local unanswered=""
  while IFS= read -r bid; do
    [ -n "$bid" ] || continue
    jq -e --arg b "$bid" '([.cleared[]?.blockerId] + [.pmProofs[]?.blockerId] + [.autoProofs[]?.blockerId] + [.bodyProofs[]?.blockerId] + [.deferred[]?.blockerId]) | index($b) != null' \
      "$ans" >/dev/null 2>&1 || unanswered="$unanswered $bid"
  done <<EOB
$(jq -r "[.findings[]? | $bsel | (.id // empty)] | .[]" "$review" 2>/dev/null)
EOB
  # A RIDE-ALONG POLISH ITEM IS NOT A BLOCKER OF THIS TICKET. One the fixer left, or
  # deferred, goes back free on its list, noted in the PR, and the run goes on.
  local pb kept_unanswered=""
  for bid in $unanswered $(jq -r '.deferred[]?.blockerId' "$ans" 2>/dev/null); do
    case "$bid" in
      polish-*) _driver_fix_polish_back "$t" "$review" "$bid" "not finished by this change" ;;
      *) case " $unanswered " in *" $bid "*) kept_unanswered="$kept_unanswered $bid" ;; esac ;;
    esac
  done
  unanswered="$kept_unanswered"
  pb=$(jq -c '[.deferred[]? | select((.blockerId // "") | startswith("polish-") | not)]' "$ans" 2>/dev/null)
  [ -z "$pb" ] || { jq --argjson d "$pb" '.deferred = $d' "$ans" > "$ans.t" && mv "$ans.t" "$ans"; }
  _driver_fix_drop_nonblocking "$t" "$ans" "$graded" "$fround"
  if [ -n "$unanswered" ]; then
    driver_say "✋ fix: finding(s)${unanswered} appear in neither cleared nor deferred. A blocker nobody answered is a blocker that ships. The review's ids, to be answered as written: $(jq -r '[.findings[]? | (.id // empty)] | join(", ")' "$review" 2>/dev/null)"
    driver_state_set "$t" park_note "the fix round left${unanswered} unanswered — a blocking finding is neither cleared nor deferrable"
    return "$DRIVER_E_REFUSED"
  fi
  # AND A BLOCKER IS NOT DEFERRABLE. The contract has a `deferred` shape because a
  # reviewer can raise something outside this ticket; it is not a way past a grade
  # that blocks, and the ship step refuses while one is open anyway.
  # A DEFERRAL THE PM HAS ALREADY ANSWERED is asked once more, told which answer
  # covers it: parking it put the owner on a call already made on the ticket.
  local pmdue="" k ref
  for bid in $(jq -r '.deferred[]?.blockerId' "$ans" 2>/dev/null); do
    for k in mutation commit; do
      ref=$(_driver_fix_pm_allows "$pa" "$bid" "$k" | tail -1)
      [ -z "$ref" ] || { pmdue="$pmdue- $bid: deferred, but PM answer $ref names it and accepts a $k proof — answer it in pmProofs citing that ref, not in deferred
"; break; }
    done
  done
  if [ -n "$autokinds" ]; then
    for bid in $(jq -r '.deferred[]? | select((.reason // "") | test($re; "i")) | .blockerId' --arg re "$DRIVER_FIX_AUTO_ASK_RE" "$ans" 2>/dev/null); do
      case "$pmdue" in *"- $bid:"*) continue ;; esac
      pmdue="$pmdue- $bid: deferred as having no red-then-green pair, but a fix that is only $autokinds needs no PM answer — answer it in autoProofs with the kind and the commit; the driver reads the commit's diff (for test-only, plant the break yourself and name it)
"
    done
  fi
  if [ -n "$pmdue" ] && [ -z "$proofnote" ]; then
    driver_state_set "$t" fix_proof_note "$pmdue"
    driver_say "↩ fix: a deferred finding is one a PM answer on the ticket already accepts a non-test proof for — asking the fix step once more, with which answer"
    rc=0; driver_step_fix "$t" || rc=$?
    driver_state_set "$t" fix_proof_note ""
    return "$rc"
  fi
  # A FINDING SAID TO BE STALE IS RE-CHECKED, NEVER THE OWNER'S. A deferral of a
  # finding that is not the review's own (a critic's) and that cites commits says the
  # critic judged a tree without them. Every cited commit on the branch and absent
  # from the head the critic failed: the critic judges the pushed head again, and its
  # status blocks the merge while it still fails. Anything else is refused, for the PM.
  local rids stale_ids="" stale_recs="" stale_bad="" shas sw src pr jh
  rids=$(jq -c '[.findings[]?.id]' "$review" 2>/dev/null); [ -n "$rids" ] || rids='[]'
  pr=$(driver_state_get "$t" pr); [ -n "$pr" ] || pr=$(driver_state_get "$t" critic_pr)
  jh=$(_driver_fix_critic_head "$pr")
  i=0
  while [ "$i" -lt "$(jq -r '[.deferred[]?] | length' "$ans" 2>/dev/null)" ]; do
    bid=$(jq -r --argjson i "$i" '.deferred[$i].blockerId' "$ans")
    shas=$(jq -r --argjson i "$i" '.deferred[$i].reason' "$ans" | grep -oE '(^|[^0-9a-zA-Z])[0-9a-f]{7,40}([^0-9a-zA-Z]|$)' | grep -oE '[0-9a-f]{7,40}' | sort -u | tr '\n' ' ')
    i=$((i+1))
    jq -e --arg b "$bid" --argjson r "$rids" '$r | index($b) != null' -n >/dev/null 2>&1 && continue
    [ -n "$shas" ] || continue
    src=0; sw=$(_driver_fix_stale_check "$wt" "$jh" $shas) || src=$?
    if [ "$src" -eq 0 ]; then
      driver_say "   fix $bid — said not outstanding, and re-checked: $sw"
      stale_ids="$stale_ids $bid"
      stale_recs="$stale_recs$(jq -nc --arg b "$bid" --arg w "$sw" '{blockerId:$b, proof:"critic-recheck", pmAnswer:null, why:$w}')
"
    else
      stale_bad="$stale_bad- $bid: said not outstanding, and the re-check failed: $sw
"
    fi
  done
  local left
  left=$(jq -c --arg s "$stale_ids $(printf '%s' "$stale_bad" | sed -n 's/^- \([^:]*\):.*/\1/p' | tr '\n' ' ')" \
    '[.deferred[]? | select(.blockerId as $b | ($s | split(" ") | index($b)) == null)]' "$ans" 2>/dev/null)
  if [ "${left:-[]}" = "[]" ] && [ -n "$stale_bad" ]; then
    driver_say "✋ fix: a finding said to be stale could not be re-checked — $(printf '%s' "$stale_bad" | tr '\n' ' ')"
    driver_state_set "$t" park_note "the fix round said a critic finding is not outstanding and the driver could not confirm it: $(printf '%s' "$stale_bad" | tr '\n' ' ')"
    # THE PM'S, NOT THE OWNER'S. Whether commits cover a finding is not a product call.
    driver_state_set "$t" park_cause pm
    return "$DRIVER_E_REFUSED"
  fi
  # A FINDING ON A FILE THIS CHANGE DOES NOT TOUCH IS STANDING, NOT THIS CHANGE'S. The owner's
  # rule: a finding in the change is fixed in the change, an old one goes to the nightly sweep.
  # A review that graded a standing fault Critical parked a change twice for a file it never
  # touched (origin project, 8 Dec), and a PM answer could not clear it. Whatever its grade.
  if [ "${left:-[]}" != "[]" ] && [ -n "$changed" ]; then
    left=$(_driver_fix_standing_deferred "$t" "$review" "$left" "$fround" "$changed")
  fi
  # MERGE FIRST: ONLY A CRITICAL PARKS. A Major the fix round could not fix here (it needs a
  # schema change the spec rules out, say) is filed as a fix-after-merge follow-up, or dropped
  # with a note on a ticket that is itself one, and the change ships. Two parked on it by hand.
  # Not on a review.fixAllInChangeLabels ticket: there a finding in the change is never dropped.
  if [ "${left:-[]}" != "[]" ] && driver_merge_first && ! driver_fix_all_in_change "$t"; then
    left=$(_driver_fix_mf_file_deferred "$t" "$review" "$left" "$fround")
  fi
  if [ "${left:-[]}" != "[]" ]; then
    driver_say "✋ fix: $(jq -r 'length' <<<"$left") of the findings were deferred, and a blocking finding is not deferrable — $(jq -r '[.[] | "\(.blockerId): \(.reason)"] | join("; ")' <<<"$left")"
    driver_state_set "$t" park_note "the fix round deferred a blocking finding: $(jq -r '[.[] | "\(.blockerId): \(.reason)"] | join("; ")' <<<"$left")$([ -z "$stale_bad" ] || printf '; %s' "$(printf '%s' "$stale_bad" | tr '\n' ' ')")"
    # A PERSON DECIDES WHETHER A BLOCKER IS REALLY ONE. The fixer disagreeing with
    # a grade is a legitimate answer and it is not the driver's to settle; parking
    # it as the driver's own would leave the ticket resumable and the next round
    # free to defer it again.
    driver_state_set "$t" park_cause person
    return "$DRIVER_E_REFUSED"
  fi

  ncleared=$(jq -r '[.cleared[]?] | length' "$ans")
  local fails="" rec="$d/steps/fix.proofs.jsonl"
  printf '%s' "$stale_recs" > "$rec"
  i=0
  while [ "$i" -lt "${ncleared:-0}" ]; do
    bid=$(jq -r --argjson i "$i" '.cleared[$i].blockerId // "?"' "$ans")
    tfile=$(jq -r --argjson i "$i" '.cleared[$i].test.file // ""' "$ans")
    tcmd=$(jq -r  --argjson i "$i" '.cleared[$i].command // ""' "$ans")
    tsha=$(jq -r  --argjson i "$i" '.cleared[$i].testCommit // ""' "$ans")
    isha=$(jq -r  --argjson i "$i" '.cleared[$i].implCommit // ""' "$ans")
    i=$((i+1))
    if { [ -z "$tfile" ] || [ -z "$tcmd" ] || [ -z "$tsha" ] || [ -z "$isha" ]; } && [ "${bid#polish-}" != "$bid" ]; then
      _driver_fix_polish_back "$t" "$review" "$bid" "cleared with no test to prove it"; continue
    fi
    if [ -z "$tfile" ] || [ -z "$tcmd" ] || [ -z "$tsha" ] || [ -z "$isha" ]; then
      driver_say "✋ fix '$bid' names no test to prove it (test.file, command, testCommit and implCommit)."
      fails="$fails- $bid: names no test.file, command, testCommit and implCommit
"
      bad=1; continue
    fi
    why=""; prc=0
    why=$(driver_report_red_green "$wt" "$tfile" "$tsha" "$isha") || prc=$?
    case "$prc" in
      0) driver_say "   fix $bid — $why"
         jq -nc --arg b "$bid" --arg w "$why" '{blockerId:$b, proof:"red-green", reportedBy:"fix session", pmAnswer:null, why:$w}' >> "$rec" ;;
      *) if [ "${bid#polish-}" != "$bid" ]; then
           _driver_fix_polish_back "$t" "$review" "$bid" "its test report did not hold against the branch"; continue
         fi
         driver_say "✋ fix $bid — $why"; bad=1
         fails="$fails- $bid: $(printf '%s' "$why" | cut -c1-1000)
" ;;
    esac
  done

  # A NON-TEST PROOF ONLY WHERE A PM ANSWER ALLOWS IT, read against the branch here.
  local npm e kind
  npm=$(jq -r '[.pmProofs[]?] | length' "$ans" 2>/dev/null)
  i=0
  while [ "$i" -lt "${npm:-0}" ]; do
    e=$(jq -c --argjson i "$i" '.pmProofs[$i]' "$ans"); i=$((i+1))
    bid=$(jq -r '.blockerId // "?"' <<<"$e"); ref=$(jq -r '.pmAnswer // ""' <<<"$e"); kind=$(jq -r '.kind // ""' <<<"$e")
    why=""; prc=0
    why=$(_driver_fix_pm_proof "$wt" "$pa" "$review" "$e") || prc=$?
    case "$prc" in
      0) driver_say "   fix $bid — $kind proof allowed by PM answer $ref — $why"
         jq -nc --arg b "$bid" --arg k "$kind" --arg r "$ref" --arg w "$why" '{blockerId:$b, proof:$k, pmAnswer:$r, why:$w}' >> "$rec" ;;
      *) driver_say "✋ fix $bid — the $kind proof is not accepted: $why"; bad=1
         fails="$fails- $bid: the $kind proof (PM answer $ref) is not accepted: $(printf '%s' "$why" | cut -c1-1000)
" ;;
    esac
  done
  # A NON-TEST PROOF THE MACHINE CHECKS: the commit is only docs, comments, wording or
  # tests, read off its diff; a test-only one also names the mutation its session planted.
  local nauto
  nauto=$(jq -r '[.autoProofs[]?] | length' "$ans" 2>/dev/null)
  i=0
  while [ "$i" -lt "${nauto:-0}" ]; do
    e=$(jq -c --argjson i "$i" '.autoProofs[$i]' "$ans"); i=$((i+1))
    bid=$(jq -r '.blockerId // "?"' <<<"$e"); kind=$(jq -r '.kind // ""' <<<"$e")
    why=""; prc=0
    why=$(_driver_fix_auto_proof "$wt" "$trunk" "$review" "$e") || prc=$?
    case "$prc" in
      0) driver_say "   fix $bid — $kind, its commit read by the driver — $why"
         jq -nc --arg b "$bid" --arg k "$kind" --arg c "$(jq -r '.commit' <<<"$e")" --arg w "$why" \
           '{blockerId:$b, proof:(if $k == "test-only" then "mutation" else "commit" end), kind:$k, commit:$c, pmAnswer:null, why:$w}' >> "$rec" ;;
      *) driver_say "✋ fix $bid — the $kind proof is not accepted: $why"; bad=1
         fails="$fails- $bid: the $kind proof is not accepted: $(printf '%s' "$why" | cut -c1-1000)
" ;;
    esac
  done
  # A FINDING CLEARED BY EDITING THE DESCRIPTION is proved on the description: both
  # versions read from GitHub here, never the fixer's own run of the check.
  local nbody bpr
  nbody=$(jq -r '[.bodyProofs[]?] | length' "$ans" 2>/dev/null)
  bpr=$(driver_state_get "$t" pr)
  i=0
  while [ "$i" -lt "${nbody:-0}" ]; do
    e=$(jq -c --argjson i "$i" '.bodyProofs[$i]' "$ans"); i=$((i+1))
    bid=$(jq -r '.blockerId // "?"' <<<"$e")
    why=""; prc=0
    why=$(_driver_fix_body_proof "$wt" "$trunk" "$bpr" "$review" "$e" "$d/steps") || prc=$?
    case "$prc" in
      0) driver_say "   fix $bid — proved on the PR description: $why"
         jq -nc --arg b "$bid" --arg w "$why" --arg c "$(jq -r '.command' <<<"$e")" '{blockerId:$b, proof:"pr-body", pmAnswer:null, command:$c, why:$w}' >> "$rec" ;;
      4) driver_say "✋ fix $bid — $why"
         driver_state_set "$t" park_note "$why"
         return "$DRIVER_E_TIMEOUT" ;;
      *) driver_say "✋ fix $bid — the description proof is not accepted: $why"; bad=1
         fails="$fails- $bid: the description proof is not accepted: $(printf '%s' "$why" | cut -c1-1000)
" ;;
    esac
  done
  jq -s . "$rec" > "$d/steps/fix.proofs.json" 2>/dev/null; rm -f "$rec"

  # ONE MORE TRY, TOLD WHY. A test committed with its fix is the model's to repair;
  # parking it put a person on a mechanical mistake.
  if [ "$bad" -ne 0 ] && [ -z "$proofnote" ]; then
    driver_state_set "$t" fix_proof_note "$fails"
    driver_say "↩ fix: a cleared finding's report does not hold against the branch — asking the fix step once more, with why"
    rc=0; driver_step_fix "$t" || rc=$?
    driver_state_set "$t" fix_proof_note ""
    return "$rc"
  fi
  driver_state_set "$t" fix_proof_note ""
  if [ "$bad" -ne 0 ]; then
    # NOT A REWORK. A rework rewinds to here, so returning one from here is a loop
    # with this step at both ends; the reviewer's findings have not changed and a
    # second pass would be handed the same list. It parks with what did not hold.
    driver_say "✋ fix: a cleared finding's report does not hold against the branch. A fix with no test of its own is a fix nothing pins."
    driver_state_set "$t" park_note "the fix round cleared $ncleared finding(s) and at least one names a test, commits or a proof that do not hold against the branch, after one retry told why: $(printf '%s' "$fails" | tr '\n' ' ')"
    return "$DRIVER_E_REFUSED"
  fi

  driver_say "   fix: $((ncleared + ${npm:-0} + ${nauto:-0} + ${nbody:-0})) finding(s) cleared — $ncleared reported red before green by the fix session (the driver ran none again), ${npm:-0} by a proof a PM answer allowed, ${nauto:-0} by a docs/comment/wording/test-only commit the driver read, ${nbody:-0} on the PR description"
  return "$DRIVER_OK"
}
