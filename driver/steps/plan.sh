#!/usr/bin/env bash
# steps/plan.sh — the AI writes the plan; the driver decides whether it is one it
# can enforce, and puts it where the next reader will find it.
#
#   driver_step_plan <ticket>
#
# Two checks, both from the approved design's guarantee table:
#
#   NO NEW TABLE WITHOUT AN APPROVED DESIGN SPEC. A plan that changes the schema
#   must name the reviewed data model it is changing it to. A database change
#   invented inside a ticket is the one kind of mistake a later ticket cannot
#   undo cheaply, so this refuses rather than asks.
#
#   A PLAN WITH NO TESTS IS NOT A PLAN THIS DRIVER CAN ENFORCE. Every guarantee
#   downstream is built on the build step's test-first report. A plan
#   that names none has removed the only thing the driver can require.
#
# And one piece of bookkeeping: the plan is posted as a comment on the ticket,
# never committed into the product repo as a per-ticket document. The comment
# outlives the worktree, which the document would not.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ai-step.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tier.sh" || exit 1

. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/size-rules.sh" || exit 1

. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/feature-list.sh" || exit 1
# driver_runtime_check: the third upfront design (where the truth lives), owed by label and path.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/runtime-design.sh" || exit 1
# driver_architecture_check: where the change belongs, owed when the project has an architecture skill.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/architecture.sh" || exit 1

# BUILD WHOLE, SPLIT ONLY WHEN HUGE (owner, 2026-11-05). A plan writes a feature list, one
# behaviour a person sees or does per item, each with its test steps, all failing, and the
# ticket builds here as one change, working through the list in order. Splitting every list
# of two or more (2026-11-02) cost a median 18 h to a PR against 2.9 h unsplit, and change size
# did not shrink. It splits one part per item only past driver.split.planMaxFiles distinct files.
# An expand-contract foundation builds as at most two changes: the change, whole and in list
# order, then its clean-up; merge-first puts the clean-up in the same change. A mechanical change still fans out
# like Claude Code's /batch: 5-30 independent units, no list.

# _driver_plan_carried <ticket> <meta> — what a part carries from the parent, by link, never by
# copy. An approved picture lives in the parent's own comment; a part that re-posted it would
# be an agent approving its own picture. So the part names it, and picture-fetch.sh follows
# "split from #<parent>" to that comment. The parent's PM and owner answers ride quoted.
_driver_plan_carried() {
  jq -r '
    def link: (.url // "") | if . == "" then "" else " (" + . + ")" end;
    [(.comments // [])[] | select((.body // "") | startswith("**Picture for any machine**"))] as $pics
    | [(.comments // [])[] | select((.body // "") | test("^\\*\\*(The owner answered|PM answer|The PM answered)"; "i"))] as $ans
    | (if ($pics | length) > 0 then
         "\n**Approved picture — the parent'"'"'s, by link:** the approval is #'"$1"''"'"'s comment" + ($pics | last | link)
         + ((($pics | last | .body) | capture("picture-approve: sha256=(?<s>[0-9a-f]{64}) file=(?<f>[^ ]+)")?) // {} | if .s then ", `" + .f + "`, sha256 `" + .s[0:12] + "…`" else "" end)
         + ". This part is bound by it; the picture step reads it there.\n"
       else "" end)
    + (if ($ans | length) > 0 then
         "\n**Answers already given on #'"$1"'** (quoted, not asked again):\n"
         + ($ans | map("> " + ((.body // "") | split("\n") | join("\n> ")) + "\n> — " + (.url // "")) | join("\n\n")) + "\n"
       else "" end)' <<<"$2" 2>/dev/null
}

# _driver_plan_files_tests <tasks JSON array> [<parent> <all tasks JSON> <last 0|1>] — the
# "**Files:** … **Tests:** …" lines of a part. Given the parent, its own changelog entry stays
# off every part but the last, which carries it whichever task named it.
_driver_plan_files_tests() {
  jq -r --arg p "${2:-}" --argjson all "${3:-[]}" --arg last "${4:-0}" '
    def own_cl: ($p != "") and test("(^|/)changelog/([^/]*[^0-9/])?" + $p + "([^0-9/][^/]*)?$");
    ([.[].files[]? | (.path // .) | tostring | select(own_cl | not)]
      + (if $last == "1" then [$all[].files[]? | (.path // .) | tostring | select(own_cl)] else [] end)) as $files
    | "**Files:** " + ($files | unique | join(", ") | if . == "" then "(none named)" else . end)
    + "\n\n**Tests:** " + ([.[].tests[]? | (.file // .name // .behaviour // .) | tostring] | unique | join("; ") | if . == "" then "(none named)" else . end)' <<<"$1"
}

# _driver_plan_file_part <title> <body> <status> <inherit> — files one part; prints its number.
_driver_plan_file_part() {
  local args url c l
  args=(issue create --repo "$REPO_SLUG" --title "$1" --body "$2" --label "$3")
  while IFS= read -r l; do [ -n "$l" ] && args+=(--label "$l"); done <<<"$4"
  url=$(swarm_gh "${args[@]}" 2>/dev/null) || return 1
  c=${url##*/}; case "$c" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$c"
}

# _driver_plan_close_split <ticket> <kids> <comment> <why> — the parent is told, closed as split
# (so nothing claims it again), and the waits naming it are re-pointed at its parts.
_driver_plan_close_split() {
  local t="$1" kids="$2"
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$3" >/dev/null 2>&1 || true
  swarm_gh issue close "$t" --repo "$REPO_SLUG" --reason "not planned" >/dev/null 2>&1 || true
  # shellcheck disable=SC2086  # the part numbers, split on purpose
  bash "${DRIVER_REPOINT:-$KIT_ROOT/scripts/unblock-waiting.sh}" --repoint "$t" ${kids//#/} >/dev/null 2>&1 \
    || driver_say "   plan: the waits naming #$t were not re-pointed at its parts; the unblocker still reads them through the split"
  driver_state_set "$t" noop_note "was split into $kids before it built: $4"
}

# _driver_plan_split_features <ticket> <plan.json> — one part per feature list item, built side
# by side; the foundation first when the plan names one, the clean-up last. The list, its parts
# named, is kept in the driver state and posted on the parent. 0 filed · 1 a filing failed.
_driver_plan_split_features() {
  local t="$1" ans="$2" meta title inherit carried n nf ni nc k=0 found="" kids="" items="" c body st wait
  local list i id beh test reason why tasks steps all last
  meta=$(driver_gh_read swarm_gh issue view "$t" --repo "$REPO_SLUG" --json title,labels,comments 2>/dev/null) || return 1
  title=$(jq -r '.title // ""' <<<"$meta")
  inherit=$(jq -r '[.labels[]?.name | select(test("^P[0-9]$|^(area|screen|project|repo|effort):"))] | .[]' <<<"$meta")
  carried=$(_driver_plan_carried "$t" "$meta")
  nf=$(jq '[.tasks[]? | select(.item == "foundation")] | length | if . > 0 then 1 else 0 end' "$ans")
  ni=$(jq '.features | length' "$ans")
  nc=$(jq '[.tasks[]? | select(.item == "cleanup")] | length | if . > 0 then 1 else 0 end' "$ans")
  n=$((nf + ni + nc))
  list="$(driver_state_dir "$t")/features.json"
  reason=$(jq -r '.foundation.reason // ""' "$ans"); why=$(jq -r '.foundation.why // ""' "$ans")
  all=$(jq -c '.tasks // []' "$ans")
  if [ "$nf" = 1 ]; then
    k=1; tasks=$(jq -c '[.tasks[] | select(.item == "foundation")]' "$ans")
    body=$(printf 'Part %s of %s, split from #%s before it was built: the shared foundation its behaviours build on. It goes first only because it names its reason, **%s**: %s. It changes nothing a person sees. One change, merged on its own.
%s
**This part:** foundation — %s

%s

Refs #%s' "$k" "$n" "$t" "$reason" "$why" "$carried" "$(jq -r '[.[].title] | join("; ")' <<<"$tasks")" "$(_driver_plan_files_tests "$tasks" "$t" "$all" 0)" "$t")
    c=$(_driver_plan_file_part "$title — part $k of $n: foundation ($reason): $(jq -r '.[0].title' <<<"$tasks" | cut -c1-60)" "$body" "$LBL_READY" "$inherit") \
      || { driver_state_set "$t" park_note "split needed: filing the foundation part failed"; return 1; }
    found="$c"; kids="#$c"
  fi
  i=0
  while [ "$i" -lt "$ni" ]; do
    k=$((k+1))
    id=$(jq -r --argjson i "$i" '.features[$i].id' "$ans"); beh=$(jq -r --argjson i "$i" '.features[$i].behaviour' "$ans")
    test=$(jq -r --argjson i "$i" '.features[$i].test' "$ans")
    steps=$(jq -r --argjson i "$i" '.features[$i].steps | to_entries | map("\(.key + 1). \(.value)") | join("\n")' "$ans")
    tasks=$(jq -c --arg id "$id" '[.tasks[] | select(.item == $id)]' "$ans")
    st="$LBL_READY"; wait=""; last=0
    [ "$nc" = 1 ] || [ "$i" -lt $((ni - 1)) ] || last=1
    if [ -n "$found" ] && [ "$(jq -r --argjson i "$i" '.features[$i].needsFoundation // false' "$ans")" = true ]; then
      st="${LBL_GATED:-$LBL_READY}"
      wait=$(printf '\nBlocked until #%s merges: this behaviour builds on the foundation (%s), and the unblocker (scripts/unblock-waiting.sh) sets it ready when that has merged.' "$found" "$reason")
    fi
    body=$(printf 'Part %s of %s, split from #%s before it was built: one behaviour of the feature list of #%s. One change, merged on its own, built side by side with the other parts.
%s
**This part:** %s: %s

**Test steps** — they run in `%s`, a fast component or logic test in the required test run, and %s passes only when they do. They are fixed: never edit or remove them.
%s

%s

Refs #%s
<!-- harness:feature-item parent=%s id=%s test=%s -->%s' "$k" "$n" "$t" "$t" "$carried" "$id" "$beh" "$test" "$id" "$steps" "$(_driver_plan_files_tests "$tasks" "$t" "$all" "$last")" "$t" "$t" "$id" "$test" "$wait")
    c=$(_driver_plan_file_part "$title — part $k of $n: $id $(printf '%s' "$beh" | cut -c1-70)" "$body" "$st" "$inherit") \
      || { driver_state_set "$t" park_note "split needed: filing part $k of $n ($id) failed after ${kids:-none} were filed"; return 1; }
    kids="${kids:+$kids }#$c"; items="${items:+$items, }#$c"
    jq --arg id "$id" --argjson p "$c" '.items |= map(if .id == $id then .part = $p else . end)' "$list" > "$list.tmp" && mv "$list.tmp" "$list"
    i=$((i+1))
  done
  if [ "$nc" = 1 ]; then
    k=$((k+1)); tasks=$(jq -c '[.tasks[] | select(.item == "cleanup")]' "$ans")
    body=$(printf 'Part %s of %s, split from #%s before it was built: the clean-up (the switch removed, the old path deleted, the contract step). The feature of #%s is done only when every item of its list passes and this has merged. One change, merged on its own.
%s
**This part:** clean-up — %s

%s

Refs #%s
Blocked until %s merge: the clean-up goes last, once every behaviour has landed; the unblocker (scripts/unblock-waiting.sh) sets it ready then.' "$k" "$n" "$t" "$t" "$carried" "$(jq -r '[.[].title] | join("; ")' <<<"$tasks")" "$(_driver_plan_files_tests "$tasks" "$t" "$all" 1)" "$t" "$items")
    c=$(_driver_plan_file_part "$title — part $k of $n: clean-up: $(jq -r '.[0].title' <<<"$tasks" | cut -c1-60)" "$body" "${LBL_GATED:-$LBL_READY}" "$inherit") \
      || { driver_state_set "$t" park_note "split needed: filing the clean-up part failed after $kids were filed"; return 1; }
    kids="$kids #$c"
    jq --argjson p "$c" '.cleanup.part = $p' "$list" > "$list.tmp" && mv "$list.tmp" "$list"
  fi
  [ -z "$found" ] || { jq --argjson p "$found" '.foundation.part = $p' "$list" > "$list.tmp" && mv "$list.tmp" "$list"; }
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(feature_list_comment "$list")" >/dev/null 2>&1 || true
  _driver_plan_close_split "$t" "$kids" "**Split by behaviour** into $kids — one part per item of its feature list, built side by side$([ -z "$found" ] || printf '; the foundation #%s goes first (%s), and only the items that build on it wait for it' "$found" "$reason")$([ "$nc" = 0 ] || printf '; the clean-up %s goes last' "${kids##* }"). Nothing was built here. Closed as split; the feature is done when every item passes and its clean-up part $([ "$nc" = 0 ] && printf '(none: nothing to remove)' || printf '%s' "${kids##* }") has merged (scripts/feature-close.sh marks it so)." \
    "its feature list has $ni behaviours, one part each"
  driver_say "✂ plan: $ni behaviours — split by behaviour into $n parts ($kids), side by side; the parent closed as split"
}

# _driver_plan_split_contract <ticket> <plan.json> — an expand-contract plan in two changes, never
# one per behaviour: the change itself (the foundation and every behaviour, whole, in list
# order), then the clean-up once it has merged. 0 filed · 1 a filing failed.
_driver_plan_split_contract() {
  local t="$1" ans="$2" meta title inherit carried reason why all tasks c1 c2 body ni behs list
  meta=$(driver_gh_read swarm_gh issue view "$t" --repo "$REPO_SLUG" --json title,labels,comments 2>/dev/null) || return 1
  title=$(jq -r '.title // ""' <<<"$meta")
  inherit=$(jq -r '[.labels[]?.name | select(test("^P[0-9]$|^(area|screen|project|repo|effort):"))] | .[]' <<<"$meta")
  carried=$(_driver_plan_carried "$t" "$meta")
  reason=$(jq -r '.foundation.reason // ""' "$ans"); why=$(jq -r '.foundation.why // ""' "$ans")
  ni=$(jq '.features | length' "$ans")
  all=$(jq -c '.tasks // []' "$ans")
  tasks=$(jq -c '[.tasks[] | select(.item != "cleanup")]' "$ans")
  behs=$(jq -r '.features | map("- **\(.id): \(.behaviour)** — test steps in `\(.test)`, fixed: never edit or remove them.\n" + (.steps | to_entries | map("  \(.key + 1). \(.value)") | join("\n"))) | join("\n")' "$ans")
  body=$(printf 'Part 1 of 2, split from #%s before it was built: the change itself, whole: its foundation and every behaviour of its feature list, built in list order as one change. Its foundation names its reason, **%s**: %s. So the clean-up waits in part 2 until this has merged.
%s
**This part:** the change — %s

**Feature list**, in order:
%s

%s

Refs #%s
<!-- harness:split-part parent=%s part=change -->' "$t" "$reason" "$why" "$carried" "$(jq -r '[.[].title] | join("; ")' <<<"$tasks")" "$behs" "$(_driver_plan_files_tests "$tasks" "$t" "$all" 0)" "$t" "$t")
  c1=$(_driver_plan_file_part "$title — part 1 of 2: the change: $(jq -r '.features[0].behaviour // ""' "$ans" | cut -c1-60)" "$body" "$LBL_READY" "$inherit") \
    || { driver_state_set "$t" park_note "split needed: filing the change part failed"; return 1; }
  tasks=$(jq -c '[.tasks[] | select(.item == "cleanup")]' "$ans")
  body=$(printf 'Part 2 of 2, split from #%s before it was built: the clean-up (the switch removed, the old path deleted, the contract step). The feature of #%s is done only when every item of its list passes and this has merged. One change, merged on its own.
%s
**This part:** clean-up — %s

%s

Refs #%s
Blocked until #%s merges: the clean-up goes last, once the change has landed; the unblocker (scripts/unblock-waiting.sh) sets it ready then.' "$t" "$t" "$carried" "$(jq -r '[.[].title] | join("; ") | if . == "" then "(none named)" else . end' <<<"$tasks")" "$(_driver_plan_files_tests "$tasks" "$t" "$all" 1)" "$t" "$c1")
  c2=$(_driver_plan_file_part "$title — part 2 of 2: clean-up: $(jq -r '.[0].title // ""' <<<"$tasks" | cut -c1-60)" "$body" "${LBL_GATED:-$LBL_READY}" "$inherit") \
    || { driver_state_set "$t" park_note "split needed: filing the clean-up part failed after #$c1 was filed"; return 1; }
  list="$(driver_state_dir "$t")/features.json"
  jq --argjson a "$c1" --argjson b "$c2" '.items |= map(.part = $a) | (if .foundation then .foundation.part = $a else . end) | .cleanup.part = $b' "$list" > "$list.tmp" && mv "$list.tmp" "$list"
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(feature_list_comment "$list")" >/dev/null 2>&1 || true
  _driver_plan_close_split "$t" "#$c1 #$c2" "**Split in two** into #$c1 #$c2 — the change itself, whole ($ni behaviours in list order, its foundation first), then its clean-up once that has merged ($reason). Nothing was built here. Closed as split; the feature is done when every item passes and its clean-up part #$c2 has merged (scripts/feature-close.sh marks it so)." \
    "an expand-contract change: the change, then its clean-up"
  driver_say "✂ plan: $ni behaviours — split in two (#$c1 the change, #$c2 its clean-up); the parent closed as split"
}

# _driver_plan_fan_out <ticket> <plan.json> — a mechanical change, one part per unit, every one
# ready at once (Claude Code's /batch): the units are independent, so none waits on another.
_driver_plan_fan_out() {
  local t="$1" ans="$2" meta title inherit carried n i unit body c kids="" recipe
  meta=$(driver_gh_read swarm_gh issue view "$t" --repo "$REPO_SLUG" --json title,labels,comments 2>/dev/null) || return 1
  title=$(jq -r '.title // ""' <<<"$meta")
  inherit=$(jq -r '[.labels[]?.name | select(test("^P[0-9]$|^(area|screen|project|repo|effort):"))] | .[]' <<<"$meta")
  carried=$(_driver_plan_carried "$t" "$meta")
  recipe=$(jq -r '[.tasks[]? | .title + (if (.tests // []) != [] then " (proved by " + ([.tests[].behaviour] | join("; ")) + ")" else "" end)] | join("; ")' "$ans")
  n=$(jq '.units | length' "$ans"); i=0
  while [ "$i" -lt "$n" ]; do
    unit=$(jq -c --argjson i "$i" '[.units[$i]]' "$ans")
    body=$(printf 'Part %s of %s, split from #%s before it was built: one unit of a mechanical change, fanned out like Claude Code'"'"'s /batch. Independent of the other units: they are built at once, one change each, with no feature list.
%s
**The change, which every unit follows:** %s

**This unit:** %s

%s

Refs #%s' "$((i+1))" "$n" "$t" "$carried" "$recipe" "$(jq -r '.[0].title' <<<"$unit")" "$(_driver_plan_files_tests "$unit")" "$t")
    c=$(_driver_plan_file_part "$title — part $((i+1)) of $n: $(jq -r '.[0].title' <<<"$unit" | cut -c1-80)" "$body" "$LBL_READY" "$inherit") \
      || { driver_state_set "$t" park_note "split needed: filing unit $((i+1)) of $n failed after ${kids:-none} were filed"; return 1; }
    kids="${kids:+$kids }#$c"; i=$((i+1))
  done
  _driver_plan_close_split "$t" "$kids" "**Split, fanned out like /batch,** into $kids — a mechanical change of $n independent units, one change each, all ready at once, with no feature list. Nothing was built here. Closed as split." \
    "a mechanical change of $n independent units"
  driver_say "✂ plan: a mechanical change — fanned out into $n units ($kids), all ready at once; the parent closed as split"
}

# _driver_plan_built <ticket> <plan.json> — which of the plan's items are already built
# (feature_list_built), read from this run's record and the newest one set aside for it;
# prints the file. 1 with no tree to read: every item then needs its task, as before.
_driver_plan_built() {
  local t="$1" d wt rb shipped="" br s n newest="" best=0
  d=$(driver_state_dir "$t"); wt=$(driver_state_get "$t" worktree); rb=$(driver_state_get "$t" run_brief)
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  if [ -n "$(driver_fix_brief_pr "$rb")" ]; then
    br=$(driver_state_get "$t" branch); [ -z "$br" ] || shipped="origin/$br"
  fi
  for s in "$d".set-aside-*; do
    [ -d "$s" ] || continue
    n=${s##*.set-aside-}; case "$n" in ''|*[!0-9]*) continue ;; esac
    [ "$n" -gt "$best" ] && { best="$n"; newest="$s"; }
  done
  mkdir -p "$d/steps"
  feature_list_built "$2" "$wt" "$rb" "$shipped" "$d" "$newest" > "$d/steps/plan.built.json" 2>/dev/null \
    && [ -s "$d/steps/plan.built.json" ] || return 1
  printf '%s' "$d/steps/plan.built.json"
}

# _driver_plan_resend <ticket> <why> <problems> [kept] — the plan answered once more with what
# is wrong, each line naming its item, file and remedy, and the items that need no task.
_driver_plan_resend() {
  local note; note="$(driver_state_dir "$1")/steps/plan.split-note.md"
  printf 'SENT BACK ONCE: %s\n\n%s%s\n\nGive the same answer again with these fixed. A feature list item is one behaviour a person sees or does, `F<n>`, with test steps run as a fast component or logic test in the required test run, and every task names the item it builds (`item`): F<n>, foundation or cleanup, never a layer.\n' \
    "$2" "$(printf '%s\n' "$3" | sed 's/^/- /')" \
    "$([ -z "${4:-}" ] || printf '\n\nAlready built, each needing no task (leave them as they are):\n%s' "$(printf '%s\n' "$4" | sed 's/^/- /')")" > "$note"
  driver_say "↩ plan: $2 — asked once more"
  driver_ai_step "$1" plan "$note"
}

# A TEST ONLY LATER TASKS CAN TURN GREEN IS DEFERRED IN THE PLAN (`tests[].provenBy`), and
# what may be deferred is decided here, from the plan's own fields. A whole-part test ("no
# Reconnect control anywhere") passes only once several removals have landed, so the task
# that writes it has no green commit of its own; twice in two days a build parked asking
# the PM where to prove it, and got the same answer. The plan cannot run a test, so the
# rule it can check is who is allowed to defer: a task that writes nothing but the test.
# A task that changes any other file could turn its own test green, and proves it red then
# green as every task does. The build step requires the deferring task's report of its red run (steps/build.sh).
#
# The order a list's tasks build in, wherever they came in the answer: the one sort
# _driver_plan_build_whole applies, and the order "a later task" is read in.
DRIVER_PLAN_TASK_RANK='def rank: (.item // "") as $i
  | if $i == "foundation" then 0 elif $i == "cleanup" then 1e9
    elif ($i | test("^F[0-9]+$")) then ($i[1:] | tonumber) else 1e8 end;'

# _driver_plan_deferred_problems <plan.json> — what is wrong with the tests it defers, one a line.
_driver_plan_deferred_problems() {
  jq -r "$DRIVER_PLAN_TASK_RANK"'
    # In the order the build takes them (_driver_plan_build_whole sorts by item).
    (.tasks // [] | sort_by(rank)) as $t
    | $t | to_entries[] | .key as $at | .value as $k
    | [$k.tests[]? | select(has("provenBy"))] as $d
    | select(($d | length) > 0)
    | ($d | map(.provenBy) | unique) as $to
    | ([$k.tests[]?.file | ltrimstr("./")]) as $tf
    | ([$k.files[]?.path | ltrimstr("./")] - $tf) as $other
    | "task \"\($k.title)\"" as $who
    | (if ($other | length) > 0 then
         "\($who) marks `provenBy` on a test its own change could turn green: it also changes \($other | join(", ")). Only a task that writes nothing but the test may defer it; a task that changes code proves its own test red then green, so drop `provenBy` or move the test to a task of its own"
       else empty end),
      (if ($d | length) < ($k.tests | length) then
         "\($who) defers some of its tests and not others: a task that defers writes nothing but deferred tests, each with the same `provenBy`"
       else empty end),
      (if ($to | length) > 1 then
         "\($who) defers its tests to more than one task (\($to | map("\"" + . + "\"") | join(", "))): one task defers to one later task"
       else empty end),
      ($to[] | . as $x | [$t | to_entries[] | select(.value.title == $x) | .key] as $hit
         | if ($hit | length) == 0 then
             "\($who) defers its test to \"\($x)\", which is the title of no task in this plan: `provenBy` is the exact title of the later task that turns the test green"
           elif ($hit | length) > 1 then
             "\($who) defers its test to \"\($x)\", a title \($hit | length) tasks share: give the task that turns it green a title of its own"
           elif $hit[0] <= $at then
             "\($who) defers its test to \"\($x)\", which is not built after it (tasks build in order: any foundation, F1, F2…, then cleanup): `provenBy` names a later task"
           elif ([$t[$hit[0]].tests[]? | has("provenBy")] | any) then
             "\($who) defers its test to \"\($x)\", which defers its own: name a task that changes code and proves it"
           else empty end)
  ' "$1" 2>/dev/null
}

# _driver_plan_deferred <ticket> <plan.json> — sent back once with what is wrong, then refused.
_driver_plan_deferred() {
  local t="$1" ans="$2" probs note rc=0
  probs=$(_driver_plan_deferred_problems "$ans")
  [ -n "$probs" ] || return 0
  note="$(driver_state_dir "$t")/steps/plan.deferred-note.md"
  printf 'SENT BACK ONCE: the plan defers a test it may not defer.\n\n%s\n\nGive the same answer again with these fixed.\n' \
    "$(printf '%s\n' "$probs" | sed 's/^/- /')" > "$note"
  driver_say "↩ plan: it defers a test it may not defer — $(printf '%s' "$probs" | paste -sd';' - | sed 's/;/; /g') — asked once more"
  driver_ai_step "$t" plan "$note" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  probs=$(_driver_plan_deferred_problems "$ans")
  [ -n "$probs" ] || return 0
  driver_say "✋ plan: asked once and it still defers a test it may not defer — $(printf '%s' "$probs" | paste -sd';' - | sed 's/;/; /g')"
  driver_state_set "$t" park_note "the plan defers a test it may not defer (provenBy): $(printf '%s' "$probs" | paste -sd';' -)"
  return "$DRIVER_E_REFUSED"
}

# _driver_plan_list_problems <ticket> <plan.json> <labels-csv> <title> <body> — what is wrong
# with how the plan builds its list, one a line. A part of a split checks only that its plan runs its
# item's steps; any other plan checks its list, and a feature ticket must have one.
# _driver_plan_branch_own <ticket> — 0 when the run's branch carries a non-merge commit the trunk lacks.
_driver_plan_branch_own() {
  local wt; wt=$(driver_state_get "$1" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  [ -n "$(git -C "$wt" log -1 --format=%H --no-merges "origin/${INTEGRATION_BRANCH:-develop}..HEAD" 2>/dev/null)" ]
}

_driver_plan_list_problems() {
  local t="$1" ans="$2" labels="$3" title="$4" body="$5" item id test l built
  if printf '%s' "$title" | grep -qE ' — part [0-9]+ of [0-9]+: '; then
    item=$(printf '%s' "$body" | sed -nE 's/.*<!-- harness:feature-item parent=[0-9]+ id=(F[0-9]+) test=([^ ]+) -->.*/\1 \2/p' | tail -1)
    [ -n "$item" ] || return 0
    id=${item%% *}; test=${item#* }
    jq -e --arg f "$test" '[.tasks[]?.tests[]?.file] | any(. == $f)' "$ans" >/dev/null 2>&1 \
      || printf '%s\n' "this part builds $id of its parent's feature list, whose steps run in $test, and no task of this plan runs it: $id passes only when those steps pass"
    return 0
  fi
  built=$(_driver_plan_built "$t" "$ans") || built=""
  feature_list_problems "$ans" "$built"
  if jq -e '.foundation.built == true' "$ans" >/dev/null 2>&1 && ! _driver_plan_branch_own "$t"; then
    printf '%s\n' "the foundation says \`built: true\`, and this branch has no commits of its own against the trunk: plan its tasks (item foundation)"
  fi
  # Mapped here, where a miss costs one more answer, not a build and a park.
  local bf; bf=$(mktemp "${TMPDIR:-/tmp}/plan-body.XXXXXX") && {
    printf '%s\n' "$body" > "$bf"; feature_list_uncovered "$ans" "$bf"; rm -f "$bf"; }
  [ "$(jq '((.features // []) | length) + ((.units // []) | length)' "$ans")" = 0 ] || return 0
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    case ",$labels," in *",$l,"*)
      printf '%s\n' "#$t is a feature ticket ($l) and the plan has no feature list: write \`features\`, one behaviour a person sees or does per item, each with its test steps"; return 0 ;;
    esac
  done <<<"$(driver_split_feature_labels)"
}

# _driver_plan_kept <ticket> <plan.json> — the items the check keeps as already built, one a line.
_driver_plan_kept() {
  local f; f="$(driver_state_dir "$1")/steps/plan.built.json"
  [ -s "$f" ] || return 0
  feature_list_kept "$2" "$f" | while IFS="$(printf '\t')" read -r id test; do
    [ -n "$id" ] && printf '%s (%s exists and passes: %s)\n' "$id" "$test" "$(jq -r --arg k "$test" '.[$k].why' "$f")"
  done
}

# _driver_plan_shape <ticket> <plan.json> — the list is checked (sent back once, then refused)
# and kept in the driver state, where a later plan may not edit or remove an item's steps.
_driver_plan_shape() {
  local t="$1" ans="$2" meta title labels body probs rc tmp why kept
  meta=$(driver_gh_read driver_ticket_view "$t" title,labels,body 2>/dev/null) || {
    driver_say "⏳ plan: #$t could not be read to tell a feature, a part of one or a mechanical change apart — back on the queue"
    return "$DRIVER_E_UNREAD"; }
  title=$(jq -r '.title // ""' <<<"$meta"); body=$(jq -r '.body // ""' <<<"$meta")
  labels=$(jq -r '[.labels[]?.name] | join(",")' <<<"$meta")
  feature_list_renumber "$ans" >/dev/null
  probs=$(_driver_plan_list_problems "$t" "$ans" "$labels" "$title" "$body")
  if [ -n "$probs" ]; then
    rc=0; _driver_plan_resend "$t" "the plan does not build its list by behaviour" "$probs" "$(_driver_plan_kept "$t" "$ans")" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    # The length of the list is asked for once and never parks a ticket.
    probs=$(FEATURE_LIST_MAX=0 _driver_plan_list_problems "$t" "$ans" "$labels" "$title" "$body")
    if [ -n "$probs" ]; then
      driver_say "✋ plan: asked once and it still does not build its list by behaviour — $(printf '%s' "$probs" | paste -sd';' - | sed 's/;/; /g')"
      driver_state_set "$t" park_note "the plan does not build its list by behaviour: $(printf '%s' "$probs" | paste -sd';' -)"
      return "$DRIVER_E_REFUSED"
    fi
  fi
  [ "$(jq '(.features // []) | length' "$ans")" -gt 0 ] || return 0
  printf '%s' "$title" | grep -qE ' — part [0-9]+ of [0-9]+: ' && return 0
  tmp="$(driver_state_dir "$t")/steps/features.new.json"
  feature_list_of "$ans" "$t" > "$tmp" || return "$DRIVER_E_REFUSED"
  # Kept items are marked in the list, so the build passes them on the record, not a task.
  kept=$(_driver_plan_kept "$t" "$ans")
  if [ -n "$kept" ]; then
    driver_say "   plan: $(printf '%s\n' "$kept" | grep -c .) item(s) kept as already built, needing no task — $(printf '%s' "$kept" | paste -sd';' - | sed 's/;/; /g')"
    jq --arg ids "$(printf '%s\n' "$kept" | sed 's/ .*//')" '($ids | split("\n")) as $k | .items |= map(if (.id as $i | $k | index($i)) then .kept = true else . end)' "$tmp" > "$tmp.k" \
      && mv "$tmp.k" "$tmp" || return "$DRIVER_E_REFUSED"
  fi
  if ! why=$(feature_list_store "$t" "$tmp"); then
    driver_say "✋ plan: the feature list kept for #$t would change — $(printf '%s' "$why" | paste -sd';' -). Editing or removing an item's steps is refused: only passes changes."
    driver_state_set "$t" park_note "the plan edits the feature list kept for #$t: $(printf '%s' "$why" | paste -sd';' -)"
    return "$DRIVER_E_REFUSED"
  fi
  return 0
}

# _driver_plan_build_whole <ticket> <plan.json> — this ticket works through its list here, so
# the build keeps `passes`; the tasks run foundation, F1, F2…, clean-up whatever order they came in.
_driver_plan_build_whole() {
  local t="$1" ans="$2"
  driver_state_set "$t" build_whole 1
  jq "$DRIVER_PLAN_TASK_RANK"' .tasks |= sort_by(rank)' "$ans" > "$ans.tmp" && mv "$ans.tmp" "$ans"
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(feature_list_comment "$(driver_state_dir "$t")/features.json")" >/dev/null 2>&1 || true
}

# _driver_plan_branch_has_work <tree> — the branch changes a file outside the plan step's own
# documents (driver_scratch_paths). A plan committed where a project tracks docs/superpowers is
# not work in flight: read as one, #21789's 16-task plan and five beside it were never split.
_driver_plan_branch_has_work() {
  local wt="$1" p ex=()
  while IFS= read -r p; do [ -n "$p" ] && ex+=(":(exclude)$p"); done < <(driver_scratch_paths)
  [ -n "$(git -C "$wt" diff --name-only "origin/$INTEGRATION_BRANCH...HEAD" -- . "${ex[@]}" 2>/dev/null)" ]
}

# _driver_plan_split_by_shape <ticket> <plan.json> — 0 builds here; DRIVER_E_NOOP split, nothing
# built; DRIVER_E_REFUSED a filing failed. A branch that already has commits, a ticket with an
# open pull request and a part of an earlier split always build here: what is in flight finishes as it is.
_driver_plan_split_by_shape() {
  local t="$1" ans="$2" nf nu src=0 title nfiles max contract=""
  nf=$(jq '(.features // []) | length' "$ans"); nu=$(jq '(.units // []) | length' "$ans")
  title=$(driver_gh_read driver_ticket_view "$t" title '.title' 2>/dev/null) || title=""
  if printf '%s' "$title" | grep -qE ' — part [0-9]+ of [0-9]+: '; then
    [ "$nf" -le 1 ] && [ "$nu" -eq 0 ] || driver_say "   plan: #$t is itself a part of a split — it builds"
    return 0
  fi
  [ "$nf" -eq 0 ] || [ "$(jq -r '.foundation.reason // ""' "$ans")" != expand-contract ] || contract=1
  if [ -n "$contract" ] && driver_merge_first; then
    driver_say "   plan: an expand-contract foundation, merge-first — it builds here as one change, the clean-up in the same change"
    _driver_plan_build_whole "$t" "$ans"
    return 0
  fi
  if [ "$nf" -le 1 ] && [ "$nu" -eq 0 ] && [ -z "$contract" ]; then
    [ "$nf" -eq 0 ] || _driver_plan_build_whole "$t" "$ans"
    return 0
  fi
  if _driver_plan_branch_has_work "$(driver_state_get "$t" worktree)" \
     || jq -e 'any(.items[]?; .kept == true)' "$(driver_state_dir "$t")/features.json" >/dev/null 2>&1; then
    driver_say "   plan: already in flight — it builds here as planned, not split"
    # Built here, so the build keeps its list's passes, as a fresh plan's does.
    [ "$nf" -eq 0 ] || _driver_plan_build_whole "$t" "$ans"
    return 0
  fi
  # AN OPEN PULL REQUEST IS WORK IN FLIGHT, WHATEVER THE LOCAL TREE LOOKS LIKE. The check
  # above reads this worktree, and a tree put back on the trunk under a finished pull
  # request read as "nothing built": its ticket was split into seven parts that rebuilt it
  # (#22096). Unreadable is not "none": it builds here too.
  local prs prc=0
  prs=$(driver_open_prs_for "$t") || prc=$?
  if [ "$prc" -ne 0 ] || [ -n "$prs" ]; then
    if [ "$prc" -ne 0 ]; then driver_say "   plan: #$t's open pull requests could not be read, and unreadable is not none — it builds here, not split"
    else driver_say "   plan: #$t has an open pull request (#$(printf '%s\n' "$prs" | cut -f1 | paste -sd' ' - | sed 's/ /, #/g')) — it builds here, not split"; fi
    [ "$nf" -eq 0 ] || _driver_plan_build_whole "$t" "$ans"
    return 0
  fi
  if [ "$nu" -gt 0 ]; then _driver_plan_fan_out "$t" "$ans" || src=$?
  else
    nfiles=$(jq '[.tasks[]?.files[]? | (.path // .) | tostring] | unique | length' "$ans")
    max=$(driver_split_plan_max)
    if [ -z "$contract" ] && { [ "$max" -eq 0 ] || [ "$nfiles" -le "$max" ]; }; then
      driver_say "   plan: $nf behaviours, $nfiles file(s) — it builds here as one change, in list order"
      _driver_plan_build_whole "$t" "$ans"
      return 0
    fi
    if [ -n "$contract" ]; then
      driver_say "   plan: an expand-contract foundation — the new shape deploys before the old is removed, so the clean-up is its own change"
      _driver_plan_split_contract "$t" "$ans" || src=$?
    else
      driver_say "   plan: $nfiles files, over driver.split.planMaxFiles ($max)"
      _driver_plan_split_features "$t" "$ans" || src=$?
    fi
  fi
  [ "$src" -eq 0 ] && return "$DRIVER_E_NOOP"
  driver_state_set "$t" park_cause pm; return "$DRIVER_E_REFUSED"
}

# _driver_plan_picture_miss <ticket> <ref> <why> — the approved picture is not readable here.
# The first miss goes back on the queue; driver.maxPictureMisses (2) in a row parks it for
# the PM, naming the file: 17008 was requeued at the front 43 times in 4 hours, each run
# re-planning, over a picture that existed only on the machine it was drawn on.
_driver_plan_picture_miss() {
  local t="$1" ref="$2" why="$3" n max
  max="${DRIVER_MAX_PICTURE_MISSES:-$(driver_opt driver.maxPictureMisses 2)}"
  case "$max" in ''|*[!0-9]*|0) max=2 ;; esac
  driver_state_bump "$t" picture_miss
  driver_state_set "$t" picture_miss_ref "$ref"
  n=$(driver_state_count "$t" picture_miss)
  if [ "${n:-0}" -ge "$max" ]; then
    driver_say "✋ plan: the approved picture ($ref) was not readable on this machine $n runs in a row — parked for the PM, not requeued again: $why"
    driver_state_set "$t" park_cause pm
    driver_state_set "$t" park_note "The approved picture is not readable on this machine, $n runs in a row: $ref ($why). Looked for a \"Picture for any machine\" comment (scripts/picture-approve.sh posts one) and for a gist the ticket's body, or its parent's, names as the approved picture. Give it either, or commit the picture as the surface's mock, then clear \`$DRIVER_PM_LABEL\`."
    return "$DRIVER_E_QUESTION"
  fi
  driver_say "⏳ plan: the approved picture could not be read on this machine — $why. Back on the queue until it is published ($n of $max misses before it parks for the PM)."
  driver_state_set "$t" park_note "the approved picture is not readable on this machine: $why"
  return "$DRIVER_E_REQUEUE"
}
# _driver_plan_picture_absent <ticket> <reason> — an approval binding the ticket has no
# byte-identical file in .design/ (picture-fetch exit 4). Refused by name, never a miss:
# builds read .design/, and a same-named mock that is not the approved picture drifted Holly.
_driver_plan_picture_absent() {
  local t="$1" why="$2"
  driver_say "✋ plan: $why"
  driver_state_set "$t" park_note "$why. Commit the approved file byte-identical under .design/ (or post it with scripts/picture-approve.sh and name it as designRef), then clear \`$DRIVER_PM_LABEL\`."
  driver_state_set "$t" park_cause pm
  return "$DRIVER_E_REFUSED"
}
_driver_plan_picture_found() { # <ticket> — the misses were not in a row
  [ -z "$(driver_state_get "$1" picture_miss_ref)" ] && [ "$(driver_state_count "$1" picture_miss)" = 0 ] && return 0
  _driver_state_edit "$1" '.counters.picture_miss = 0 | .picture_miss_ref = ""'
}

driver_step_plan() { # <ticket>
  local t="${1:?driver_step_plan: need a ticket}"
  local rc ans schema spec ntests
  export DRIVER_TICKET="$t"

  # THE PICTURE THE LAST RUN MISSED IS LOOKED FOR BEFORE THE PLAN IS PAID FOR. A run that
  # would plan again only to miss it again costs a plan and a slot each time.
  local pref pwt perr prc=0
  pref=$(driver_state_get "$t" picture_miss_ref); pwt=$(driver_state_get "$t" worktree)
  if [ -n "$pref" ] && [ -n "$pwt" ] && [ -d "$pwt" ]; then
    perr="$(driver_state_dir "$t")/steps/picture-fetch.err"; mkdir -p "$(dirname "$perr")"
    bash "$KIT_ROOT/scripts/picture-fetch.sh" "$t" "$pref" "$pwt" >/dev/null 2>"$perr" || prc=$?
    if [ "$prc" -eq 3 ]; then
      _driver_plan_picture_miss "$t" "$pref" "$(tail -1 "$perr" 2>/dev/null | sed 's/^picture-fetch: //') (checked before planning; nothing spent)"
      return $?
    elif [ "$prc" -eq 4 ]; then
      _driver_plan_picture_absent "$t" "$(tail -1 "$perr" 2>/dev/null | sed 's/^picture-fetch: //') (checked before planning; nothing spent)"
      return $?
    fi
    [ "$prc" -ne 0 ] || driver_say "   plan: the approved picture the last run missed is readable now — planning"
  fi

  rc=0; driver_ai_step "$t" plan || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  ans="$(driver_state_dir "$t")/steps/plan.json"

  # A DEFERRED TEST (provenBy) IS HELD TO ITS RULE FIRST, so the answer given again goes
  # through every check below.
  rc=0; _driver_plan_deferred "$t" "$ans" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  # A SCREEN CHANGE WRITES ITS CHECKLIST UP FRONT: per screen state it touches, how it
  # handles loading, failure, a retry in flight, empty and phone width. Sent back once;
  # the review holds the build to it. ~38 of 64 Majors since 22 Oct were these states.
  rc=0; _driver_screen_checklist_due "$t" plan "$ans" \
    "$(jq -r '[.tasks[]?.files[]?.path] | .[]' "$ans")" "$(jq -r '.screenChange // ""' "$ans")" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  # THE FEATURE LIST: checked against how the plan builds it, and kept.
  rc=0; _driver_plan_shape "$t" "$ans" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  # THE KEYS ARE THE CONTRACT'S KEYS. This read four names briefs/schemas/plan.json
  # does not have — `.schema_change`, `.data_model_spec`, `.tests` and `.files` — and
  # the contract is `additionalProperties: false`, so an answer carrying them was
  # refused by the validator and an answer meeting the contract was refused here.
  # Measured on the 2026-09-27 trial: the kit's own valid example and both real
  # plans all validated, all read `.tests` as length 0, and all three parked on
  # "it names no test". Tests and files live under each task; the schema flag and
  # its model are declared properties, and the contract now carries the rule as
  # well, so the two cannot drift apart again.
  schema=$(jq -r '.schemaChange // false' "$ans")
  spec=$(jq -r '.dataModelSpec // ""' "$ans")
  if [ "$schema" = "true" ] && [ -z "$spec" ]; then
    driver_say "✋ plan: it changes the schema and names no approved data model. A database change comes from a reviewed model, never from inside a ticket."
    return "$DRIVER_E_REFUSED"
  fi

  # THE THIRD UPFRONT DESIGN: where the truth lives, owed by the ticket's label and the
  # plan's paths, never by the model's say-so (driver/runtime-design.sh).
  rc=0; driver_runtime_check "$t" "$ans" "$(driver_state_get "$t" worktree)" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  # WHERE THE CHANGE BELONGS: owed when the project names an architecture skill, read off
  # the plan's own fields, never by the model's say-so (driver/architecture.sh).
  rc=0; driver_architecture_check "$t" "$ans" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  ntests=$(jq -r '[.tasks[]?.tests[]?] | length' "$ans")
  if [ "${ntests:-0}" -eq 0 ]; then
    driver_say "✋ plan: it names no test. Every guarantee after this one rests on the build step's test, written first and reported red then green; a plan with no test has nothing to prove."
    return "$DRIVER_E_REFUSED"
  fi

  # BUILD WHOLE (above), or past the file limit one part per item, or a mechanical fan-out.
  rc=0; _driver_plan_split_by_shape "$t" "$ans" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  # THE BINDING PICTURE IS READ ON THIS MACHINE, or the run goes back on the queue.
  # A designRef that is a path where the picture was drawn finds nothing on any other
  # machine; the ticket's "Picture for any machine" comment carries the file, which is
  # fetched, checked against its sha256 and committed into the tree. With no such comment,
  # a gist the ticket's body (or its parent's) names as the approved picture is read. None reachable is
  # nobody's question: requeued with the reason, never parked, never asked.
  local dref dwt dout drc=0 derr route rwhy
  dref=$(jq -r '.designRef // ""' "$ans")
  # AN EXISTING SCREEN BINDS NO PICTURE (tier.sh, the screen route): CI diffs it against
  # its last approved shots, so a picture the plan names is not fetched, not waited for
  # and not compared. A screen:new or screen:redesign ticket keeps all of it.
  IFS=$'\t' read -r route rwhy <<<"$(driver_screen_route "$t")"
  if [ "$route" = baseline ] && { [ -n "$(printf '%s' "$dref" | tr -d '[:space:]')" ] || [ "$(jq -r '.designSource // ""' "$ans")" = approved-picture ]; }; then
    driver_say "   plan: $rwhy — the picture it names (${dref:-none}) does not bind it. Label it screen:redesign to hold the build to a picture."
    jq '.designRef = "" | (if .designSource == "approved-picture" then .designSource = "ticket-body" else . end)' "$ans" > "$ans.tmp" && mv "$ans.tmp" "$ans"
    dref=""
  fi
  dwt=$(driver_state_get "$t" worktree)
  if [ -n "$(printf '%s' "$dref" | tr -d '[:space:]')" ] && [ -n "$dwt" ] && [ -d "$dwt" ]; then
    derr="$(driver_state_dir "$t")/steps/picture-fetch.err"
    dout=$(bash "$KIT_ROOT/scripts/picture-fetch.sh" "$t" "$dref" "$dwt" 2>"$derr") || drc=$?
    if [ "$drc" -eq 3 ]; then
      _driver_plan_picture_miss "$t" "$dref" "$(tail -1 "$derr" 2>/dev/null | sed 's/^picture-fetch: //')"
      return $?
    elif [ "$drc" -eq 4 ]; then
      _driver_plan_picture_absent "$t" "$(tail -1 "$derr" 2>/dev/null | sed 's/^picture-fetch: //')"
      return $?
    elif [ "$drc" -ne 0 ]; then
      driver_say "⏳ plan: the approved picture could not be read on this machine — $(tail -1 "$derr" 2>/dev/null | sed 's/^picture-fetch: //'). Back on the queue, not parked."
      driver_state_set "$t" park_note "the approved picture is not readable on this machine: $(tail -1 "$derr" 2>/dev/null | sed 's/^picture-fetch: //')"
      return "$DRIVER_E_REQUEUE"
    fi
    if [ "$dout" != "$dref" ]; then
      if ! { git -C "$dwt" add -- "$dout" && git -C "$dwt" commit -q --no-verify -m "chore(design): the approved picture for #$t, from its published copy" -- "$dout"; } >/dev/null 2>&1; then
        driver_say "✋ plan: the approved picture was fetched to $dout and could not be committed."
        driver_state_set "$t" park_note "the approved picture was fetched to $dout in $dwt and could not be committed"
        return "$DRIVER_E_REFUSED"
      fi
      driver_say "   plan: $(tail -1 "$derr" 2>/dev/null | sed 's/^picture-fetch: //'), committed"
      jq --arg r "$dout" '.designRef = $r' "$ans" > "$ans.tmp" && mv "$ans.tmp" "$ans"
    fi
  fi

  _driver_plan_picture_found "$t"

  # Where the design goes. On the ticket, not into the repo: the comment outlives
  # the worktree and is what the next reader — or the next agent — opens.
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(
    printf '**Plan** (driver step 2 of 7)\n\n```json\n%s\n```\n' "$(cat "$ans")"
  )" >/dev/null 2>&1 || true

  # The ticket stood in for brainstorming — an unattended agent never calls it,
  # because it waits on a person. Say which, rather than leaving it to be guessed.
  # THE PLAN SAYS WHICH. `designSource` is a required property of the contract with
  # three values, and writing a constant here threw away the only one of the three
  # the driver cannot work out for itself — a bug ticket whose plan followed a
  # reproduction is `debugged`, and /finish cross-checks that against the spec gate.
  driver_state_set "$t" design_source "$(jq -r '.designSource // "ticket-body"' "$ans")"
  # AND WHAT IT POINTS AT. `approved-picture` is the value this project's process
  # turns on — a design a person approved before the build — and the compare step
  # holds the renders against exactly this reference. The contract requires the two
  # together, so reading one without the other is how they come apart.
  driver_state_set "$t" design_ref "$(jq -r '.designRef // ""' "$ans")"
  # The screen states the change shows in, for the renderer to capture exactly.
  driver_state_set "$t" screen_states "$(jq -c '.screenStates // []' "$ans")"
  driver_state_set "$t" screen_change "$(jq -r '.screenChange // ""' "$ans")"
  # REPO SETTINGS ARE THE PM'S, AFTER THE MERGE. A build changed the live develop
  # ruleset from inside a step (2026-10-20); the step's gh now refuses that, and a
  # plan that needs one hands it on here instead of leaving a build to try.
  local pm
  pm=$(jq -r '(.pmAfterMerge // [])[] | "- " + .' "$ans" 2>/dev/null)
  driver_state_set "$t" pm_after_merge "$pm"
  if [ -n "$pm" ]; then
    swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(
      printf '**PM step after merge** — repository settings this ticket needs. A build never changes them; the PM makes these once the pull request has merged.

%s
' "$pm"
    )" >/dev/null 2>&1 || true
    driver_say "   plan: $(printf '%s
' "$pm" | grep -c .) repo-settings change(s) handed to the PM for after the merge"
  fi
  driver_say "   plan: $(jq -r '[.tasks[]?] | length' "$ans") task(s), $(jq -r '[.tasks[]?.files[]?] | length' "$ans") file(s), $ntests test(s); posted on #$t"
  return "$DRIVER_OK"
}
