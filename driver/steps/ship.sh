#!/usr/bin/env bash
# steps/ship.sh — push, pull request, hand off. Then stop.
#
#   driver_step_ship <ticket>
#
# THE PULL REQUEST IS OPENED AS A DRAFT and marked ready only once the review
# verdict is in. Not arming auto-merge is not enough on its own: an automerge
# workflow lands any green, non-draft, mergeable pull request, so draft is the
# only state that actually holds one. Auto is armed after ready, never before —
# it fires the instant CI goes green, whatever else is unfinished.
#
# THE RUN ENDS AT THE PUSH. It does not watch CI. Agents holding a slot while
# watching a run accounted for 36 of 123 agent-hours; a change that goes red or
# conflicts and cannot merge within coordinator.rebuildAfterMin is rebuilt fresh by
# the coordinator (scripts/rebuild.sh) — work nobody has to be alive for.
#
# The body carries the review round count and the trunk SHA the ticket was
# claimed at, so both rules are checkable by a reader rather than promised by
# the agent that wrote them.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/state.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/push-requires.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/git-actions.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/base-red.sh" || exit 1
# driver_step_self_check: the gates again, on a tree the merge from origin changed.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/self-check.sh" || exit 1

# _driver_ship_replaced <ticket> — the "## Deleted tests" lines for the tests this
# ticket's steps reported rewording or removing (steps/replaced.jsonl), last word per file.
_driver_ship_replaced() {
  jq -rs '
    def flat: gsub("[\\r\\n\\t]+"; " ") | gsub("^\\s+|\\s+$"; "");
    [.[] | select(type == "object") | {file: ((.file // "") | flat), coveredBy: ((.coveredBy // "") | flat), removedBecause: ((.removedBecause // "") | flat)}
     | select(.file != "" and (.coveredBy != "" or .removedBecause != ""))]
    | group_by(.file) | map(last) | .[]
    | if .coveredBy != "" then "- `\(.file)` → covered by `\(.coveredBy)`"
      else "- `\(.file)` → removed on purpose: \(.removedBecause)" end' "$(driver_state_dir "$1")/steps/replaced.jsonl" 2>/dev/null
}

# _driver_ship_account_tests <ticket> <tree> <trunk> <check output> — the one accounting
# round: step account-tests (Read Grep Glob only) is handed each file the deleted-tests
# check refused and the test diff, and its rows join steps/replaced.jsonl. Once per HEAD;
# non-zero when it was already asked at this HEAD or did not answer, and nothing was added.
_driver_ship_account_tests() {
  local t="$1" wt="$2" trunk="$3" dt="$4" d head mb pats f p tfiles="" rc=0 note_was ans
  d="$(driver_state_dir "$t")/steps"
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  [ "$(driver_state_get "$t" deleted_tests_asked)" != "$head" ] || return 1
  driver_state_set "$t" deleted_tests_asked "$head"
  mb=$(git -C "$wt" merge-base "$trunk" HEAD 2>/dev/null) || return 1
  # The checker's own patterns, read off its control line, so the two never disagree.
  pats=$(printf '%s\n' "$dt" | sed -n 's/.*(patterns: \(.*\))$/\1/p' | head -1)
  [ -n "$pats" ] || pats="*.test.ts *.test.tsx *.spec.ts"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    set -f; for p in $pats; do
      # shellcheck disable=SC2254
      case "$f" in $p) tfiles="$tfiles$f"$'\n'; break ;; esac
    done; set +f
  done < <(git -C "$wt" diff --name-only "$mb" HEAD 2>/dev/null)
  rm -rf "$d/account-tests.facts"; rm -f "$d/account-tests.json"
  driver_fact_put "$t" account-tests FILES "$dt"
  driver_fact_put "$t" account-tests DIFF "$(git -C "$wt" diff --stat "$mb" HEAD 2>/dev/null
    [ -z "$tfiles" ] || printf '%s' "$tfiles" | tr '\n' '\0' | xargs -0 git -C "$wt" diff "$mb" HEAD -- 2>/dev/null)"
  note_was=$(driver_state_get "$t" park_note)
  driver_ai_step "$t" account-tests || rc=$?
  ans="$d/account-tests.json"
  # A question or a broken answer is "did not account", never a question surfaced.
  if [ "$rc" -ne 0 ] || [ ! -s "$ans" ] || ! jq -e '(.replacedTests // []) | length > 0' "$ans" >/dev/null 2>&1; then
    driver_state_set "$t" park_note "$note_was"
    driver_say "   ship: the accounting round answered nothing usable (exit $rc)"
    return 1
  fi
  jq -c '(.replacedTests // [])[]' "$ans" >> "$d/replaced.jsonl" 2>/dev/null || return 1
}

# _driver_ship_refusal_print <ticket> <tree> — "<HEAD> <shasum of replaced.jsonl, or none>",
# what a deleted-tests refusal was judged on; a retry that matches it would refuse the same.
_driver_ship_refusal_print() {
  local rec h
  rec="$(driver_state_dir "$1")/steps/replaced.jsonl"
  h=none; [ -f "$rec" ] && h=$(shasum < "$rec" | cut -d' ' -f1)
  printf '%s %s' "$(git -C "$2" rev-parse HEAD 2>/dev/null)" "$h"
}

# _driver_ship_body_replaced <body> <section lines> — the body with its "## Deleted tests"
# section, if any, replaced by one holding the given lines at its end.
_driver_ship_body_replaced() {
  printf '%s\n' "$1" | awk '/^## Deleted tests[[:space:]]*$/ { skip = 1; next } skip && /^## / { skip = 0 } !skip'
  printf '\n## Deleted tests\n%s\n' "$2"
}

# _driver_ship_reserve <ticket> <pr> — reserves on the polish lists every item this
# run's builder took (polish-list.sh take), for this PR: other runs skip them, and
# the coordinator's housekeeping ticks them when the PR merges. An item another PR
# already holds is not this run's to name. Records what it reserved in state.
_driver_ship_reserve() {
  local t="$1" pr="$2" pl="$KIT_ROOT/scripts/polish-list.sh" n item got=""
  while IFS=$'\t' read -r n item; do
    [ -n "$item" ] || continue
    if bash "$pl" reserve --ticket "$t" "$n" "$pr" "$item" >/dev/null 2>&1; then
      got="$got$n"$'\t'"$item"$'\n'
      # Reserved, it leaves the run's record: a later run never re-reserves it.
      bash "$pl" forget "$t" "$n" "$item" >/dev/null 2>&1
    else driver_say "   ship: polish item not reserved for #$pr (another PR holds it, or it is gone): $item (#$n)"; fi
  done <<<"$(bash "$pl" taken "$t" 2>/dev/null)"
  # Added to what earlier passes reserved: a resumed ship names them all.
  driver_state_set "$t" polish_reserved "$(printf '%s%s' "$(driver_state_get "$t" polish_reserved)" "$got" | awk 'NF && !seen[$0]++')"$'\n'

}

# _driver_ship_polish <ticket> — the "## Polish list" section: the items this run
# reserved for its PR, and the ones the plan saw that it left. Nothing reserved,
# nothing said.
_driver_ship_polish() {
  local got items left="" n item lists
  got=$(driver_state_get "$1" polish_reserved)
  [ -n "$(printf '%s' "$got" | tr -d '[:space:]')" ] || return 0
  items=$(driver_state_get "$1" polish_items)
  lists=$(printf '%s\n' "$got" | cut -f1 | grep -E '^[0-9]+$' | sort -un | sed 's/^/#/' | paste -sd' ' -)
  while IFS=$'\t' read -r n item; do
    [ -n "$item" ] || continue
    printf '%s\n' "$got" | grep -qxF -- "$n	$item" || left="$left- $item (#$n)"$'\n'
  done <<<"$items"
  printf '## Polish list\nRode along from %s.\n\nFixed here, ticked on the list when this pull request merges:\n' "$lists"
  printf '%s\n' "$got" | awk -F'\t' 'NF == 2 { print "- " $2 " (#" $1 ")" }'
  [ -z "$left" ] || printf '\nLeft on the list:\n%s' "$left"
}

# _driver_ship_closes <ticket> — "Closes" for a ticket, "Refs" for a polish list: a
# list closes only once nothing is left on it (polish-list.sh sweep), never because
# one PR that fixed some of it merged. Its labels are read now; a read that fails
# falls back to what the plan recorded.
_driver_ship_closes() {
  local labels
  if labels=$(swarm_gh issue view "$1" --repo "$REPO_SLUG" --json labels -q '.labels[].name' 2>/dev/null); then
    printf '%s\n' "$labels" | grep -qxF -- "$LBL_POLISH_LIST" && { printf 'Refs'; return; }
  elif [ "$(driver_state_get "$1" polish_self)" = 1 ]; then printf 'Refs'; return
  fi
  printf 'Closes'
}

# _driver_ship_push_to_fix <ticket> — a push the project's own pre-push refused goes
# to fix once, its output as the finding, inside the fix-round ceiling (#236).
# Self-check runs the same checks, except while a reviewer is owed, so this is the
# check it could not run yet. Only a hook's refusal is a finding: git runs pre-push
# after it reached the remote, so a refusal ends "failed to push some refs" with no
# `! [` ref line; an unreachable remote never gets that far. A hook's own "fatal:"
# line says nothing about which it was. A sign-off refusal is the owner's call.
# _driver_ship_routes <ticket> <tree> <trunk> — the routes CI photographs, one per line:
# the plan's screen states, then every Next.js page the branch changes. Without a
# '## Evidence routes' list CI takes no pictures and the design critic never runs.
_driver_ship_routes() {
  # The approved picture's routes first, and all of them: it says what is owed.
  { driver_state_get "$1" picture_shots | cut -f2 | grep '^/'
    _driver_ship_plan_routes "$@"
    _driver_ship_page_routes "$@"; } | awk '!seen[$0]++'
}

# _driver_ship_plan_routes <ticket> <tree> <trunk> — the routes of the capture plan, when
# the branch adds or edits it: CI then photographs the plan, so the body names its routes.
_driver_ship_plan_routes() {
  local plan; plan=$(driver_evidence_plan "$1")
  [ -n "$(git -C "$2" diff --name-only "$3"...HEAD -- "$plan" 2>/dev/null)" ] || return 0
  jq -r '.shots[]?.route // empty' "$2/$plan" 2>/dev/null | grep '^/' | awk '!seen[$0]++'
}

# _driver_ship_with_routes <routes> — the body on stdin with every route in <routes> under
# `## Evidence routes`: added to the end of the list there, or a new section at the end.
_driver_ship_with_routes() {
  local h; h=$(driver_opt evidence.routesHeading "Evidence routes")
  ADD="$1" H="$h" awk '
    BEGIN { n = split(ENVIRON["ADD"], add, "\n") }
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) if (line[i] ~ "^##[ \t]+" ENVIRON["H"] "[ \t]*$") { at = i; break }
      if (at) {
        e = at; while (e < NR && line[e + 1] ~ /^[ \t]*[-*]?[ \t]*\//) e++
        for (i = at + 1; i <= e; i++) { r = line[i]; sub(/^[ \t]*[-*]?[ \t]*/, "", r); sub(/[ \t]+$/, "", r); have[r] = 1 }
      }
      for (i = 1; i <= NR; i++) {
        print line[i]
        if (at && i == e) for (k = 1; k <= n; k++) if (add[k] != "" && !(add[k] in have)) { print "- " add[k]; have[add[k]] = 1 }
      }
      if (!at) {
        out = ""; for (k = 1; k <= n; k++) if (add[k] != "" && !(add[k] in have)) { out = out "- " add[k] "\n"; have[add[k]] = 1 }
        if (out != "") printf "\n## %s\n%s", ENVIRON["H"], out
      }
    }'
}

# _driver_ship_page_routes <ticket> <tree> <trunk> — the routes the build's own screens are on.
_driver_ship_page_routes() {
  { driver_state_get "$1" screen_states | jq -r '.[]?.route // empty' 2>/dev/null
    git -C "$2" diff --name-only "$3"...HEAD 2>/dev/null \
      | grep -E '/app/.*page\.(t|j)sx?$' | sed -E 's#^.*/app/##; s#(^|/)page\.[tj]sx?$##; s#\([^/]*\)/?##g; s#/$##; s#^#/#'
  } | grep '^/' | grep -v '\[' | awk '!seen[$0]++' | head -8
}

# _driver_ship_pictures <ticket> <tree> <trunk> — the approved pictures this branch is
# bound to: every picture file it adds or changes (review.judge.mockGlob, default
# .design/*-mock.html), and the plan's design_ref when that is a picture in the tree.
_driver_ship_pictures() {
  local t="$1" wt="$2" trunk="$3" g ref
  g=$(driver_opt review.judge.mockGlob ".design/*-mock.html")
  ref=$(driver_state_get "$t" design_ref | tr -d '[:space:]')
  { git -C "$wt" diff --name-only "$trunk"...HEAD -- "$g" 2>/dev/null
    case "$ref" in *.html) printf '%s\n' "$ref" ;; esac
  } | awk 'NF && !seen[$0]++' | while IFS= read -r f; do [ -f "$wt/$f" ] && printf '%s\n' "$f"; done
}

# _driver_ship_evidence_plan <ticket> <tree> <trunk> — EVIDENCE FOLLOWS THE PICTURE.
# A builder once wrote its own routes and listed the one region it had built; the
# approved picture had four, and two were never photographed. So every shot the bound
# picture declares (scripts/picture-evidence.py) goes into the capture plan CI reads,
# <evidence.dir>/<key>/plan.json (driver_evidence_plan) — a shot the builder already planned keeps its own
# setup — and is recorded as picture_shots for the body's "## Required evidence". The
# independent critic fails the PR while any of them has no pinned shot.
_driver_ship_evidence_plan() {
  local t="$1" wt="$2" trunk="$3" pics rc=0 req plan new pe="$KIT_ROOT/scripts/picture-evidence.py"
  driver_state_set "$t" picture_shots ""
  _driver_ship_place_plan "$t" "$wt" "$trunk"
  pics=$(_driver_ship_pictures "$t" "$wt" "$trunk")
  [ -n "$pics" ] || { _driver_ship_derived_plan "$t" "$wt" "$trunk"; return $?; }
  local -a paths=(); local f
  while IFS= read -r f; do paths+=("$wt/$f"); done <<<"$pics"
  # A picture approved before the region markers has its regions derived — its frames,
  # else these routes at laptop/phone x light/dark — the same way the judge reads it.
  local -a popt=(--derive)
  while IFS= read -r f; do [ -n "$f" ] && popt+=(--route "$f"); done <<<"$(_driver_ship_page_routes "$t" "$wt" "$trunk")"
  req=$(python3 -I "$pe" required "${popt[@]}" "${paths[@]}" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 3 ]; then
    driver_say "   ship: the approved picture ($(printf '%s' "$pics" | tr '\n' ' '| sed 's/ $//')) declares no evidence regions and draws no frame, and the branch names no route to derive them from"
    return 0
  fi
  driver_say "   ship: the approved picture's $(python3 -I "$pe" derivation "${popt[@]}" "${paths[@]}" 2>/dev/null | awk -F'\t' '{ printf "%s%s: %s (%s)", (NR > 1 ? "; " : ""), $1, $2, $3 }' | sed "s#$wt/##g")"
  [ "$rc" -eq 0 ] || { driver_say "   ship: the approved picture's regions could not be read (exit $rc)"; return 0; }
  driver_state_set "$t" picture_shots "$req"
  driver_state_set "$t" picture_files "$pics"
  plan=$(driver_evidence_plan "$t")
  new=$(python3 -I "$pe" plan "${popt[@]}" --into "$wt/$plan" "${paths[@]}" 2>/dev/null) || { driver_say "   ship: $plan could not be merged with the picture's shots"; return 0; }
  if _driver_ship_plan_empty "$new"; then
    driver_say "   ship: no capture plan is written for #$t — the approved picture ($(printf '%s' "$pics" | tr '\n' ' ' | sed 's/ $//')) gives no shot, and a plan with an empty shots list is not a plan"
    return 0
  fi
  _driver_ship_write_plan "$t" "$wt" "$plan" "$new" "chore(evidence-plan): the shots the approved picture declares (#$t)" || return $?
  driver_say "   ship: $plan holds the $(printf '%s\n' "$req" | grep -c .) shot(s) the approved picture declares"
}

# _driver_ship_plan_empty <plan json> — 0 when it reads as a plan with no shot in it.
# Ship once committed {"shots": []}, which the consuming project's plan check refuses by
# name; with nothing to photograph there is no plan to write.
_driver_ship_plan_empty() {
  [ "$(printf '%s' "$1" | jq -r '(.shots // []) | length' 2>/dev/null)" = 0 ]
}

# _driver_ship_write_plan <ticket> <tree> <plan path> <plan json> <commit subject> — the
# capture plan ship worked out, written, formatted, FILLED BY THE PROJECT and committed.
# 0 committed · 1 nothing to commit · DRIVER_E_REWORK / DRIVER_E_REFUSED the filler refused it.
# A plan already saying the same is left alone, unless it sits uncommitted (the filler
# refused it on an earlier ship): then it goes through the filler and the commit again.
_driver_ship_write_plan() {
  local t="$1" wt="$2" plan="$3" new="$4" subject="$5"
  if [ -f "$wt/$plan" ] && [ "$(jq -S . "$wt/$plan" 2>/dev/null)" = "$(printf '%s' "$new" | jq -S . 2>/dev/null)" ]; then
    [ -n "$(git -C "$wt" status --porcelain -- "$plan" 2>/dev/null)" ] || return 1
  else
    mkdir -p "$wt/${plan%/plan.json}" && printf '%s\n' "$new" > "$wt/$plan" || return 1
    driver_format_files "$wt" "$plan" || true
  fi
  _driver_ship_fill_plan "$t" "$wt" "$plan" || return $?
  git -C "$wt" add $(bash "$KIT_ROOT/scripts/worktree-sparse.sh" add-flag "$wt" 2>/dev/null) -- "$plan" >/dev/null 2>&1
  # --no-verify stays: the project's commit hooks are not the driver's to pass, and a
  # refusal here would be thrown away with the plan left staged. The one thing they did
  # for a plan, completing it, is evidence.planFill above.
  git -C "$wt" commit -q --no-verify -m "$subject" >/dev/null 2>&1 || return 1
}

# _driver_ship_fill_plan <ticket> <tree> <plan path> — THE PROJECT COMPLETES THE PLAN SHIP
# WROTE, before it is committed. A project's own filler adds what its plan check asks of
# every shot (seeds, the phone/error/empty/loading states); it ran from the commit hook,
# which ship's commit skips, so the plan landed unfilled and the project's CI check was
# red on it (96 of 112 plans on one project, 61 of them green had the filler run).
# `evidence.planFill` is that command; the plan's path is added as its last argument and
# it runs in the tree. Not set (or false): nothing runs. A refusal is the builder's to
# answer — the filler names the shot it could not complete — so its output goes to fix as
# a gate finding, within the gate-fix ceiling; the plan stays in the tree, uncommitted,
# for fix to finish. A filler that cannot run at all (126/127), no fix step, or the
# ceiling used: a park carrying the same output. Under release.mergeFirst a refusal stops
# nothing: the plan is committed as it stands and the body says so (plan_fill_refused).
_driver_ship_fill_plan() {
  local t="$1" wt="$2" plan="$3" cmd line out rc=0 why reds f
  cmd=$(driver_opt evidence.planFill "")
  case "$cmd" in ''|false) return 0 ;; esac
  line="$cmd $(printf '%q' "$plan")"
  out="$(driver_state_dir "$t")/steps/ship-plan-fill.out"
  mkdir -p "${out%/*}"
  ( cd "$wt" && driver_run_project "${DRIVER_CMD_TIMEOUT:-900}" "$line" ) >"$out" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || { driver_state_set "$t" plan_fill_refused ""; return 0; }
  why=$(awk 'NF && !seen[$0]++' "$out" 2>/dev/null | tail -40 | cut -c1-400)
  # MERGE FIRST: NO NEW STOP BEFORE THE RELEASE. About a third of one project's plans are
  # still refused by its filler; each would cost a fix round here, then a park. So the plan
  # is committed as it stands, and what the filler said goes to the log and the PR body.
  if driver_merge_first; then
    driver_say "   ship: the project's plan filler (evidence.planFill) refused $plan, exit $rc — merge first until the release, so the plan is committed as it stands, not completed. It said: $(printf '%s' "$why" | tr '\n' ' ' | cut -c1-600) (all of it: $out)"
    driver_state_set "$t" plan_fill_refused "$(printf '`%s` exited %s on `%s`:\n%s' "$cmd" "$rc" "$plan" "$(printf '%s\n' "$why" | head -20 | sed 's/^/    /')")"
    return 0
  fi
  driver_say "✋ ship: the project's plan filler (evidence.planFill) refused $plan, exit $rc — the plan is not committed. It said: $(printf '%s' "$why" | tr '\n' ' ' | cut -c1-600) (all of it: $out)"
  driver_state_set "$t" park_note "the project's plan filler (\`$line\`) refused the capture plan ship wrote, exit $rc, so $plan is left uncommitted in the worktree: $(printf '%s' "$why" | tr '\n' ' ' | cut -c1-900)"
  case "$rc" in 126|127) return "$DRIVER_E_REFUSED" ;; esac
  case " ${DRIVER_STEPS:-} " in *" fix "*) ;; *) return "$DRIVER_E_REFUSED" ;; esac
  reds=$(driver_state_count "$t" plan_fill_red)
  driver_state_bump "$t" plan_fill_red
  if [ "${reds:-0}" -ge "$DRIVER_MAX_GATE_FIXES" ]; then
    driver_say "   ship: not sent to fix — the plan filler refused $DRIVER_MAX_GATE_FIXES plans on this run."
    return "$DRIVER_E_REFUSED"
  fi
  f="$(driver_state_dir "$t")/steps/self-check.findings.json"
  jq -n --arg cmd "$line" --argjson rc "$rc" --arg plan "$plan" --arg out "$why" \
    '[{id: "gate-evidence-plan", gate: "evidence-plan", command: $cmd, exit: $rc,
       output: ("The capture plan ship wrote is at " + $plan + ", uncommitted. Add what the filler names to it and commit it.\n" + $out)}]' > "$f" || return "$DRIVER_E_REFUSED"
  driver_state_set "$t" park_note ""
  driver_say "↩ ship: the plan filler's output goes to fix as the finding."
  return "$DRIVER_E_REWORK"
}

# _driver_ship_place_plan <ticket> <tree> <trunk> — A PLAN FILED WHERE CI NEVER LOOKS is
# moved to where it does. Earlier runs wrote <evidence.dir>/<ticket>/plan.json on branches
# CI keys by the PR's number (5654/approval-preview), so CI photographed the body's routes
# and never the plan. Moved only when the branch itself added it and nothing is there yet.
_driver_ship_place_plan() {
  local t="$1" wt="$2" trunk="$3" want old
  want=$(driver_evidence_plan "$t")
  old="$(driver_opt evidence.dir "docs/evidence")/$t/plan.json"   # legacy-plan-path: where it was misfiled
  [ "$want" != "$old" ] && [ -f "$wt/$old" ] && [ ! -e "$wt/$want" ] || return 0
  [ -n "$(git -C "$wt" diff --name-only "$trunk"...HEAD -- "$old" 2>/dev/null)" ] || return 0
  mkdir -p "$wt/${want%/plan.json}" && git -C "$wt" mv -- "$old" "$want" >/dev/null 2>&1 || return 0
  git -C "$wt" commit -q --no-verify -m "chore(evidence-plan): the plan where CI reads it (#$t)" >/dev/null 2>&1 \
    && driver_say "   ship: moved $old to $want, where CI reads this branch's plan"
}

# _driver_ship_dropped_routes <tree> <merge-base> <plan path> — routes a commit on the branch
# removed from the plan and the plan no longer holds, one a line.
_driver_ship_dropped_routes() {
  local wt="$1" mb="$2" plan="$3" removed now
  removed=$(git -C "$wt" log -p --format= "$mb..HEAD" -- "$plan" 2>/dev/null \
    | grep '^-' | grep -oE '"route":[[:space:]]*"[^"]+"' | sed -E 's/.*"([^"]+)"$/\1/' | awk '!seen[$0]++')
  [ -n "$removed" ] || return 0
  now=$(jq -r '.shots[]?.route' "$wt/$plan" 2>/dev/null | awk '!seen[$0]++')
  if [ -n "$now" ]; then grep -vxF -f <(printf '%s\n' "$now") <<<"$removed" || true; else printf '%s\n' "$removed"; fi
}

# _driver_ship_derived_plan <ticket> <tree> <trunk> — NO PICTURE BINDS THE TICKET, so the
# evidence is derived from what changed: the routes the changed screen files render on
# (scripts/evidence-gaps.sh routes), at laptop 1440 / phone 390 x light / dark — the same
# fallback the judge uses for an unmarked picture. Merged into the capture plan: a shot the
# plan already has for a route, width and theme keeps its own setup.
_driver_ship_derived_plan() {
  local t="$1" wt="$2" trunk="$3" plan new routes mb r body=""
  mb=$(git -C "$wt" merge-base "$trunk" HEAD 2>/dev/null) || return 0
  routes=$( { _driver_ship_page_routes "$t" "$wt" "$trunk"
              printf '%s\n' "$body"
              bash "${DRIVER_EVIDENCE_GAPS:-$KIT_ROOT/scripts/evidence-gaps.sh}" routes "$wt" "$mb" HEAD 2>/dev/null
            } | grep '^/' | grep -v '\[' | awk '!seen[$0]++' | head -8)
  [ -n "$routes" ] || return 0
  plan=$(driver_evidence_plan "$t")
  # A route a commit on this branch took out of the plan stays out: it was dropped on purpose.
  local dropped
  dropped=$(_driver_ship_dropped_routes "$wt" "$mb" "$plan")
  if [ -n "$dropped" ]; then
    routes=$(grep -vxF -f <(printf '%s\n' "$dropped") <<<"$routes" || true)
    [ -n "$routes" ] || return 0
  fi
  local -a a=(plan --into "$wt/$plan")
  while IFS= read -r r; do [ -n "$r" ] && a+=(--route "$r"); done <<<"$routes"
  new=$(python3 -I "$KIT_ROOT/scripts/evidence-gaps.py" "${a[@]}" 2>/dev/null) || { driver_say "   ship: $plan could not be merged with the derived shots"; return 0; }
  if _driver_ship_plan_empty "$new"; then
    driver_say "   ship: no capture plan is written for #$t — the changed screens ($(printf '%s\n' "$routes" | paste -sd' ' -)) give no shot, and a plan with an empty shots list is not a plan"
    return 0
  fi
  _driver_ship_write_plan "$t" "$wt" "$plan" "$new" "chore(evidence-plan): the changed screens at laptop and phone, light and dark (#$t)" || return $?
  driver_say "   ship: no picture binds #$t — $plan photographs $(printf '%s\n' "$routes" | paste -sd' ' -) at laptop 1440 / phone 390 x light / dark"
}

# _driver_ship_required <ticket> — the "## Required evidence" section, or nothing.
_driver_ship_required() {
  local req; req=$(driver_state_get "$1" picture_shots)
  [ -n "$(printf '%s' "$req" | tr -d '[:space:]')" ] || return 0
  printf '## Required evidence\nThe approved picture (%s) declares these shots. The independent design critic fails this pull request while any of them has no shot pinned by CI:\n' \
    "$(driver_state_get "$1" picture_files | sed 's/^/`/; s/$/`/' | paste -sd, - | sed 's/,/, /g')"
  printf '%s\n' "$req" | awk -F'\t' 'NF { printf "- `%s` — %s · %s · %s\n", $1, $2, $3, $4 }'
}

_driver_ship_push_to_fix() {
  local t="$1" f reds fixes
  [ -f "${DRIVER_PUSH_OUT:-}" ] || return 1
  driver_signoff_refusal "$t" "$DRIVER_PUSH_OUT" && return 1
  case " ${DRIVER_STEPS:-} " in *" fix "*) ;; *) return 1 ;; esac
  grep -q 'failed to push some refs' "$DRIVER_PUSH_OUT" || return 1
  grep -qE '^[[:space:]]*! \[' "$DRIVER_PUSH_OUT" && return 1
  reds=$(driver_state_count "$t" push_red); fixes=$(driver_state_count "$t" fix)
  driver_state_bump "$t" push_red
  if [ "${reds:-0}" -ge "$DRIVER_MAX_GATE_FIXES" ]; then
    driver_say "   ship: not sent to fix — the pre-push refused $DRIVER_MAX_GATE_FIXES pushes on this run."; return 1
  fi
  f="$(driver_state_dir "$t")/steps/self-check.findings.json"
  jq -n --arg out "$( { grep -E '✗' "$DRIVER_PUSH_OUT"; tail -40 "$DRIVER_PUSH_OUT"; } 2>/dev/null | awk '!seen[$0]++' | cut -c1-400 | head -60)" \
    '[{id: "gate-pre-push", gate: "pre-push", command: "git push (the project'"'"'s pre-push)", exit: 1, output: $out}]' > "$f" || return 1
  driver_state_set "$t" park_note ""
  driver_say "↩ ship: the pre-push refused the push — its output goes to fix as the finding."
  return 0
}

# _driver_ship_tier_line <ticket> <tier> <why> — "Change tier: …", the process this build took.
_driver_ship_tier_line() {
  local p all="" only="only Critical and Major block"; p=$(driver_state_get "$1" tier_promoted 2>/dev/null)
  ! driver_fix_all_in_change "$1" || { all=1; only="a Critical, a Major, and a Minor in the files of this change block"; }
  case "$2" in
    screen)
      if [ "$(driver_state_get "$1" screen_route 2>/dev/null)" = baseline ]; then
        printf 'Change tier: screen, existing screen — %s. Baseline route: CI diffs its shots against the last approved shots and the PM signs off with the diff in front of them. No picture, compare or design critic.' "$3"
      else
        printf 'Change tier: screen — %s. Picture, compare, CI evidence, design critic and sign-off apply.' "$3"
      fi ;;
    backend) printf 'Change tier: backend — %s. Full build and review; no picture, compare, evidence or design critic, and no sign-off hold.' "$3" ;;
    tooling) printf 'Change tier: tooling — %s. Checks, CI and one review round where %s; no design steps, no hold.' "$3" "$only" ;;
  esac
  [ -z "$p" ] || printf ' Promoted from %s when a later push changed a screen.' "$p"
  driver_merge_first && printf ' Merge first until the release (release.mergeFirst): no hold, no wait for CI shots or picture parity; only a Critical and a finding in the files of this change block; nothing is filed as a ticket.'
  [ -z "$all" ] || printf ' Fixed in this change (review.fixAllInChangeLabels): every Major and Minor the review finds in the files of this change blocks, in every round.'
  printf '\n'
}

# _driver_ship_deferred <ticket> — the "## Minor, deferred" section: what a review graded
# outside its blocking set (review.sh _driver_review_defer). Each says where it went: the
# nightly sweep, or dropped. A note that does not block; nothing deferred, nothing said.
_driver_ship_deferred() {
  local f; f="$(driver_state_dir "$1")/steps/review.deferred.jsonl"
  [ -s "$f" ] || return 0
  if driver_fix_all_in_change "$1"; then
    printf '## Review findings, deferred\nOn this ticket a Critical, and every Major and Minor the review finds in the files of this change, block in every round. Not blocking:\n'
  elif driver_merge_first; then
    printf '## Review findings, deferred\nMerge first until the release: only a Critical blocks. Not blocking:\n'
  else
    printf '## Minor, deferred\nFound in a review round where only Critical and Major block. Not blocking:\n'
  fi
  jq -rs 'unique_by([.file, .line, .summary])[]
    | "- \(.file // "?"):\(.line // "?") — \(.summary // "") (round \(.round // "?"); \(.grade // "") — \(if .list == "sweep" then "outside the files of this change: to the nightly sweep" else "dropped, not filed" end))"' "$f" 2>/dev/null
}

# _driver_ship_drop_old_verdicts <ticket> <tree> <trunk> <key> <not-refs…> — every design
# verdict commit on the branch authored before this run started is taken out: rebased away
# when no merge follows it, else its changes reverted and its sha recorded as excluded
# (ship_verdict_excluded). Neither clean: the head is kept at refs/stale/<t>/run-<epoch> and
# the ticket is rebuilt fresh from the trunk (DRIVER_E_REQUEUE), never parked. 0 done.
_driver_ship_drop_old_verdicts() {
  local t="$1" wt="$2" trunk="$3" key="$4" c at subj ex ref note n=0
  shift 4
  # Read again after each one: a rebase gives every later commit a new sha.
  while [ "$n" -lt 20 ]; do
    n=$((n + 1)); ex=" $(driver_state_get "$t" ship_verdict_excluded) "
    read -r c at < <(git -C "$wt" log --reverse --format='%H %at' -i --grep="^$key:" HEAD --not "$@" 2>/dev/null \
      | while read -r c at; do
          [ "$at" -lt "$DRIVER_RUN_STARTED" ] 2>/dev/null || continue
          printf '%s' "$ex" | grep -qF " $(git -C "$wt" rev-parse --short "$c") " && continue
          printf '%s %s\n' "$c" "$at"; break
        done)
    [ -n "${c:-}" ] || return 0
    subj=$(git -C "$wt" log -1 --format='%h %s' "$c")
    if [ -z "$(git -C "$wt" rev-list --merges "$c..HEAD" 2>/dev/null)" ] \
       && git -C "$wt" rebase -q --onto "$c^" "$c" >/dev/null 2>&1; then
      driver_say "   ship: dropped an earlier run's design verdict ($subj) — rebased the branch past it"
      continue
    fi
    git -C "$wt" rebase --abort >/dev/null 2>&1 || true
    if git -C "$wt" revert --no-edit "$c" >/dev/null 2>&1; then
      ex=$(driver_state_get "$t" ship_verdict_excluded)
      driver_state_set "$t" ship_verdict_excluded "${ex:+$ex }$(git -C "$wt" rev-parse --short "$c")"
      driver_say "   ship: reverted an earlier run's design verdict ($subj) and left it out of the check"
      continue
    fi
    git -C "$wt" revert --abort >/dev/null 2>&1 || true
    ref="refs/stale/$t/run-$(date +%s)"
    git -C "$wt" push -q origin "HEAD:$ref" >/dev/null 2>&1 || git -C "$wt" update-ref "$ref" HEAD
    note="$(driver_state_dir "$t")/rebuild-brief.md"
    printf 'Rebuild: build fresh from %s. An earlier run left a design verdict commit (%s) the branch could not be cleaned of; the old head is at %s for reference only.\n' \
      "$INTEGRATION_BRANCH" "$subj" "$ref" > "$note"
    driver_state_set "$t" run_brief "$note"
    git -C "$wt" reset -q --hard "$trunk" >/dev/null 2>&1 || true
    driver_state_reopen "$t" $DRIVER_STEPS
    driver_say "↻ ship: an earlier run's design verdict ($subj) could not be taken out cleanly — the head is kept at $ref and #$t builds fresh from $INTEGRATION_BRANCH"
    return "$DRIVER_E_REQUEUE"
  done
  return 0
}

# _driver_ship_hook_retry <ticket> <tree> <branch> — MERGE FIRST: a push the project's
# pre-push hook refused, on a head gates.local passed on, is no finding and no question:
# CI is the gate. It is pushed once more; 0 when that lands. Refused again, it sets
# DRIVER_SHIP_HOOK_FAULT=1 and the caller parks it as a machine fault naming the check.
_driver_ship_hook_retry() {
  local t="$1" wt="$2" branch="$3"
  DRIVER_SHIP_HOOK_FAULT=0
  driver_merge_first || return 1
  [ -n "$(driver_local_gates_head "$t" "$wt")" ] || return 1
  grep -q 'failed to push some refs' "$DRIVER_PUSH_OUT" 2>/dev/null || return 1
  grep -qE '^[[:space:]]*! \[' "$DRIVER_PUSH_OUT" 2>/dev/null && return 1
  driver_say "↻ ship: the pre-push refused a head gates.local passed on ($DRIVER_PUSH_WHY) — merge first: pushed once more, never a question"
  driver_push "$t" "$wt" "$branch" ship && return 0
  DRIVER_SHIP_HOOK_FAULT=1
  return 1
}

# _driver_ship_retire_dead <ticket> <tree> <branch> — origin's copy of the branch
# conflicts with this run (driver_take_origin refused). A branch no open pull request
# uses is history, not work: its tip is kept as refs/stale/<t>/archive-<sha7> (never resumed)
# and the push below replaces the branch on a lease naming that tip. 0 = retired;
# 1 = an open PR uses it, or the archive was refused (DRIVER_RETIRE_WHY); 2 = GitHub
# could not say whether a PR is open (park note set).
_driver_ship_retire_dead() {
  local t="$1" wt="$2" branch="$3" rows n tip
  DRIVER_RETIRE_WHY=""
  tip=$(git -C "$wt" rev-parse -q --verify "refs/remotes/origin/$branch" 2>/dev/null) \
    || { DRIVER_RETIRE_WHY="origin's tip could not be read"; return 1; }
  rows=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --head "$branch" --state open --json number,headRefName 2>/dev/null) || {
    driver_say "✋ ship: origin's $branch conflicts with this run, and GitHub could not say whether a pull request is open on it (${DRIVER_LOOKUP_TRIES:-3} tries). Nothing is pushed."
    driver_state_set "$t" park_note "origin's $branch conflicts with this run in $DRIVER_TAKE_WHY, and the open pull requests for it could not be listed (${DRIVER_LOOKUP_TRIES:-3} tries)"
    return 2; }
  n=$(printf '%s' "$rows" | jq --arg b "$branch" '[.[]? | select(.headRefName == $b)] | length' 2>/dev/null)
  case "$n" in ''|*[!0-9]*)
    driver_say "✋ ship: the open pull requests for $branch could not be read. Nothing is pushed."
    driver_state_set "$t" park_note "origin's $branch conflicts with this run in $DRIVER_TAKE_WHY, and GitHub's answer on its open pull requests could not be read"
    return 2 ;;
  esac
  if [ "$n" -gt 0 ]; then DRIVER_RETIRE_WHY="an open pull request uses it"; return 1; fi
  if ! driver_keep_ref "$t" "$wt" "$tip" "archive-$(printf '%s' "$tip" | cut -c1-7)"; then
    DRIVER_RETIRE_WHY="no open pull request uses it, but its tip could not be archived: $DRIVER_KEPT_WHY"; return 1
  fi
  DRIVER_PUSH_LEASE_BRANCH="$branch"; DRIVER_PUSH_LEASE_SHA="$tip"
  driver_state_set "$t" archived_ref "$DRIVER_KEPT_REF"
  driver_say "↷ ship: origin's $branch is an earlier run's tip ($(printf '%s' "$tip" | cut -c1-10)) that conflicts in $DRIVER_TAKE_WHY and no open pull request uses it — kept as $DRIVER_KEPT_REF, and the branch is replaced on a lease naming that tip"
  return 0
}

# _driver_ship_base_red <ticket> <tree> <branch> — 0 when a push the pre-push refused went
# out as BASE-RED: every check it named is red on the trunk commit the branch merged too
# (driver/base-red.sh, run once per check and commit on the host). That red is the
# trunk's: the push carries the bypass a head gates.local passed on carries, the run log
# and the pull request say "base-red: <checks> on <trunk>@<sha>", and the coordinator
# files one ticket for the trunk. One check green on the base, or unreadable there, is
# the branch's own red and blocks as before.
_driver_ship_base_red() {
  local t="$1" wt="$2" branch="$3" checks sha c v red="" own="" unk="" list
  [ -f "${DRIVER_PUSH_OUT:-}" ] || return 1
  grep -q 'failed to push some refs' "$DRIVER_PUSH_OUT" 2>/dev/null || return 1
  grep -qE '^[[:space:]]*! \[' "$DRIVER_PUSH_OUT" 2>/dev/null && return 1
  grep -q 'sign-off comes last' "$DRIVER_PUSH_OUT" 2>/dev/null && return 1
  checks=$(driver_base_red_checks "$DRIVER_PUSH_OUT"); [ -n "$checks" ] || return 1
  sha=$(driver_base_red_sha "$wt") || { driver_say "   ship: the $INTEGRATION_BRANCH commit this branch merged could not be read, so the refused checks are the branch's"; return 1; }
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    v=$(driver_base_check "$wt" "$sha" "$c")
    case "$v" in red) red="$red $c" ;; green) own="$own $c" ;; *) unk="$unk $c" ;; esac
  done <<<"$checks"
  if [ -n "$own$unk" ]; then
    local why=""
    [ -z "$own" ] || why=" green there, so this branch's own:$own;"
    [ -z "$unk" ] || why="$why could not be run there:$unk"
    driver_say "   ship: not base-red on $INTEGRATION_BRANCH@$(printf '%s' "$sha" | cut -c1-7) —$why"
    return 1
  fi
  list=$(printf '%s\n' $red | sort -u | paste -sd, -)
  driver_say "↷ ship: base-red: ${list//,/, } on $INTEGRATION_BRANCH@$(printf '%s' "$sha" | cut -c1-7) — red on the commit this branch merged too, so the trunk's to fix: pushed past the pre-push, never parked"
  DRIVER_PUSH_BASE_RED=1 driver_push "$t" "$wt" "$branch" ship || return 1
  driver_state_set "$t" base_red "$list"
  driver_state_set "$t" base_red_sha "$sha"
  driver_base_red_note "$t" "$sha" "$list" "$(driver_state_get "$t" pr)"
  return 0
}

# _driver_ship_base_red_comment <ticket> <pr> — the pull request says the push went out base-red.
_driver_ship_base_red_comment() {
  local list sha
  list=$(driver_state_get "$1" base_red); [ -n "$list" ] || return 0
  sha=$(driver_state_get "$1" base_red_sha)
  case "$2" in ''|*[!0-9]*) driver_say "   ship: base-red: ${list//,/, } on $INTEGRATION_BRANCH@$(printf '%s' "$sha" | cut -c1-7) — the pull request's number could not be read, so it is not said there"; return 0 ;; esac
  swarm_gh pr comment "$2" --repo "$REPO_SLUG" --body "base-red: ${list//,/, } on $INTEGRATION_BRANCH@$sha — the pre-push refused this branch on checks that fail the same way on the $INTEGRATION_BRANCH commit it merged, so they are $INTEGRATION_BRANCH's to fix, not this PR's. Pushed past the pre-push; CI is the gate, and one ticket for $INTEGRATION_BRANCH goes to the front of the queue." >/dev/null 2>&1 \
    || driver_say "   ship: the base-red comment could not be posted on #$2"
}

# _driver_ship_findings_to_fix <ticket> — 0 when the review's blocking findings go
# back to fix for another round rather than parking. A park here was left ready as the
# driver's own fault, so every resume walked straight back to this refusal (#13620,
# 2026-10-20: two Minors, review rounds spent). Bounded by its own counter, persisted,
# at DRIVER_MAX_REVIEW_ROUNDS; past it the park is the PM's, so it is not re-picked.
_driver_ship_findings_to_fix() {
  local t="$1" n done_rounds
  n=$(jq -r "[.findings[]? | $(driver_blocking_select)] | length" "$(driver_state_dir "$t")/steps/review.json" 2>/dev/null)
  [ "${n:-0}" -gt 0 ] || return 1
  done_rounds=$(driver_state_count "$t" ship_rework)
  if [ "${done_rounds:-0}" -ge "$DRIVER_MAX_REVIEW_ROUNDS" ]; then
    driver_state_set "$t" park_cause pm
    driver_say "   ship: $done_rounds extra fix round(s) from ship already ran and the review still blocks — parked for the PM, not left ready."
    return 1
  fi
  driver_state_bump "$t" ship_rework
  driver_say "↩ ship: $n blocking finding(s) from the review — back to fix, then review again (ship's round $((done_rounds + 1)) of $DRIVER_MAX_REVIEW_ROUNDS)."
  return 0
}

# _driver_ship_proof_check <tier> — a body on stdin carries its proof (scripts/pr-proof.sh check);
# prints what it lacks.
_driver_ship_proof_check() {
  local -a ta=(); [ "$1" != screen ] || ta=(--tier screen)
  bash "${DRIVER_PR_PROOF:-$KIT_ROOT/scripts/pr-proof.sh}" check ${ta[@]+"${ta[@]}"} --body-file -
}

# _driver_ship_person_to_fix <ticket> <pr> <person-stop's check output> — a person's
# blocking finding nobody has fixed goes to the fix step, whole; it does not park.
#   0  sent back: the findings are on the review record for fix, then review, then ship
#   1  not this path (another stop beside it, or ship's rounds are spent): park as before
#   2  the findings could not be read in full
#   3  this run fixed them and a person has not cleared them: parked for the PM, note set
# 2026-11-29: a second review named a Critical and four Majors on a PR. Ship parked
# with nothing fixed; the PM's answer set the ticket ready, the run resumed with every
# step done, went straight to ship and landed all five.
# ONLY WHEN EVERY STOP IS A FINDING: a do-not-merge label, a person's draft or a hold
# label is a person saying "not yet", and no fix round answers that.
# THE FIX DOES NOT CLEAR IT. A person's stop is theirs to clear (22 Oct), so after the
# fix round ship still readies and arms nothing: it parks for the PM, saying the
# findings were fixed here and that a comment starting 'Cleared:' lets it land.
# Bounded by ship's own rounds (ship_rework, DRIVER_MAX_REVIEW_ROUNDS).
_driver_ship_person_to_fix() {
  local t="$1" pr="$2" out="$3" rows rc=0 n key head fixes done_rounds f list
  [ -z "$(printf '%s\n' "$out" | sed '/^$/d' | grep -vE '^[^ ]+ named a blocking finding on ')" ] || return 1
  # shellcheck disable=SC2086
  rows=$(bash "${DRIVER_PERSON_STOP:-$KIT_ROOT/scripts/person-stop.sh}" findings "$t" $pr 2>/dev/null) || rc=$?
  [ "$rc" -eq 1 ] || return 2
  n=$(printf '%s\n' "$rows" | jq -s '[.[] | select(type == "object" and ((.body // "") != ""))] | length' 2>/dev/null)
  case "$n" in ''|*[!0-9]*|0) return 2 ;; esac
  key=$(printf '%s\n' "$rows" | jq -rs '[.[] | "\(.at // "") \(.where // "") \(.login // "")"] | sort | join("|")' 2>/dev/null)
  list=$(printf '%s\n' "$rows" | jq -rs '[.[] | "\(.login // "a person") on \(.where // "?")"] | unique | join(", ")' 2>/dev/null)
  head=$(git -C "$(driver_state_get "$t" worktree)" rev-parse HEAD 2>/dev/null)
  fixes=$(driver_state_count "$t" fix)
  # THE FINDINGS WERE THIS RUN'S BRIEF (the coordinator's fix round for them, rebuild.sh): the
  # build fixed them and the review read them, so with a commit after each one they are fixed
  # in this run already. Sent to fix again, the round had nothing to change and never parked so.
  local briefed="" bf; bf=$(driver_state_get "$t" run_brief)
  if [ -n "$pr" ] && [ "$(driver_fix_brief_pr "$bf")" = "$pr" ] && driver_fix_brief_finding "$bf" \
     && [ -z "$(driver_state_get "$t" person_fix_key)" ] \
     && printf '%s\n' "$rows" | jq -es 'all(.[]; .fixed == true)' >/dev/null 2>&1; then briefed=1; fi
  if [ -n "$briefed" ] || { [ "$(driver_state_get "$t" person_fix_key)" = "$key" ] && [ "$(driver_state_get "$t" person_fix_head)" != "$head" ] \
     && [ "${fixes:-0}" -gt "$(driver_state_get "$t" person_fix_round | sed 's/[^0-9]//g; s/^$/0/')" ]; }; then
    driver_say "✋ ship: the $n finding(s) a person named ($list) were fixed in this run, pushed at $(printf '%s' "$head" | cut -c1-8) — and a person's stop is theirs to clear, so nothing is readied or armed."
    driver_state_set "$t" park_note "Fixed in this run, and needs the person who stopped it to clear it: the $n blocking finding(s) a person named ($list) went through a fix round, each with its proof, and the fix is pushed${pr:+ on PR #$pr} at $(printf '%s' "$head" | cut -c1-8). Read the fix, then clear it with a comment starting 'Cleared:' on the ticket or the PR and set the ticket ready; the next run readies and arms it. Nothing lands until then."
    driver_state_set "$t" park_cause pm
    return 3
  fi
  done_rounds=$(driver_state_count "$t" ship_rework)
  if [ "${done_rounds:-0}" -ge "$DRIVER_MAX_REVIEW_ROUNDS" ]; then
    driver_say "   ship: $done_rounds extra fix round(s) from ship already ran and a person's finding still has no fix — parked for the PM."
    return 1
  fi
  # ON THE REVIEW RECORD, where the fix step reads what blocks: the whole comment, never
  # check's one line of it. Critical, the only grade a person's finding is read as.
  f="$(driver_state_dir "$t")/steps/review.json"
  [ -s "$f" ] || printf '{"verdict":"BLOCKED","findings":[]}\n' > "$f"
  printf '%s\n' "$rows" | jq -s --slurpfile r "$f" '
    [ to_entries[] | .value as $p
      | { id: "person-\(.key + 1)", grade: "critical", person: true,
          file: "(\($p.where // "a comment"), not a file)", line: 0,
          summary: "\($p.login // "a person") named this on \($p.where // "?") at \($p.at // "?"). The whole comment follows; fix EVERY finding it lists, whatever its grade, not only the line that grades the Critical:\n\($p.body)",
          reason: "A person named it after this change was reviewed, and a person\u0027s stop wins over the machine: ship readies and arms nothing while it stands.",
          fix: "Fix each finding the comment lists in this change, each with a test that fails without its fix. The person clears it afterwards with a comment starting \u0027Cleared:\u0027." } ] as $new
    | $r[0] | .verdict = "BLOCKED"
    | .findings = ([(.findings // [])[] | select((.person // false) != true)] + $new)' > "$f.t" 2>/dev/null \
    && mv "$f.t" "$f" || { rm -f "$f.t"; return 2; }
  driver_state_set "$t" person_fix_key "$key"
  driver_state_set "$t" person_fix_head "$head"
  driver_state_set "$t" person_fix_round "${fixes:-0}"
  driver_state_bump "$t" ship_rework
  driver_state_set "$t" park_note ""
  driver_say "↩ ship: $n blocking finding(s) a person named ($list) have no fix yet — back to fix with each comment whole, then review, then ship again (ship's round $((done_rounds + 1)) of $DRIVER_MAX_REVIEW_ROUNDS). A person still clears it after the fix."
  return 0
}

# _driver_ship_person_stop <ticket> <branch> [<pr>] — 0 when no person has stopped it.
# A PERSON'S STOP WINS OVER THE MACHINE: a do-not-merge label, a draft a person made, or
# a Critical a person named since the last hand-off is never readied, armed or pushed
# onto a PR that would land it. A label, a draft or a hold parks the run for that
# person; a finding alone goes to the fix step first (_driver_ship_person_to_fix) and
# parks for the person to clear once fixed. mergeFirst relaxes none.
_driver_ship_person_stop() {
  local t="$1" branch="$2" pr="${3:-}" out rc=0
  if [ -z "$pr" ]; then
    pr=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --head "$branch" --state open --json number -q '.[0].number // empty' 2>/dev/null) || {
      driver_say "✋ ship: could not ask GitHub for $branch's pull request, so a person's stop on it cannot be read. Nothing is readied or armed."
      driver_state_set "$t" park_note "could not list the open pull requests for $branch to read a person's stop on it"
      return "$DRIVER_E_UNREAD"; }
  fi
  out=$(bash "${DRIVER_PERSON_STOP:-$KIT_ROOT/scripts/person-stop.sh}" check "$t" $pr 2>&1) || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) driver_say "✋ ship: a person has stopped this${pr:+ (PR #$pr)}, and a person's stop wins over the machine — nothing is readied, armed or pushed onto it:"
       printf '%s\n' "$out" | sed 's/^/   /' | while IFS= read -r l; do driver_say "$l"; done
       # A hold label alone parks on the hold: its removal resumes the run, which a PM marker would not.
       # Beside another stop it parks for the PM, so the note keeps every reason.
       local held; held=$(printf '%s\n' "$out" | grep -E '^[^ ]+ put on by .+ at ' | head -1)
       if [ -n "$held" ] && [ "$(printf '%s\n' "$out" | sed '/^$/d' | wc -l | tr -d ' ')" = 1 ]; then
         driver_state_set "$t" park_note "$held"
         driver_state_set "$t" park_cause hold
         return "$DRIVER_E_REFUSED"
       fi
       local pfrc=0; _driver_ship_person_to_fix "$t" "$pr" "$out" || pfrc=$?
       case "$pfrc" in
         0) return "$DRIVER_E_REWORK" ;;
         2) driver_say "✋ ship: the finding(s) a person named on #$t${pr:+ / PR #$pr} could not be read in full, so they cannot go to the fix step. Nothing is readied or armed."
            driver_state_set "$t" park_note "could not read in full the finding(s) a person named on #$t${pr:+ / PR #$pr}, to hand them to the fix step"
            return "$DRIVER_E_UNREAD" ;;
         3) return "$DRIVER_E_REFUSED" ;;
       esac
       # Name only the ways out that lift THIS stop (person-stop.sh). A draft a person
       # made is lifted by readying the PR, never by a comment: on 8 Dec two PM windows
       # posted "Cleared:" three times on #22466 because this note said a comment would do.
       local ways=""
       case "$out" in *"put this back to draft"*) ways="${ways}ready PR #$pr yourself (gh pr ready $pr), since no comment lifts a draft a person made; " ;; esac
       case "$out" in *"named a blocking finding"*) ways="${ways}fix what they named, or have them post a comment starting 'Cleared:'; " ;; esac
       case "$out" in *"label: nothing merges it"*) ways="${ways}take the label off; " ;; esac
       [ -n "$ways" ] || ways="fix what they named and have them clear it; "
       driver_state_set "$t" park_note "Needs the person who stopped it: $(printf '%s' "$out" | tr '\n' ' ')— to go on: ${ways%; }."
       driver_state_set "$t" park_cause pm
       return "$DRIVER_E_REFUSED" ;;
    *) driver_say "✋ ship: a person's stop on #$t${pr:+ / PR #$pr} could not be read ($(printf '%s' "$out" | tail -1)). Nothing is readied or armed."
       driver_state_set "$t" park_note "could not read whether a person stopped #$t${pr:+ / PR #$pr}: $(printf '%s' "$out" | tail -1)"
       return "$DRIVER_E_UNREAD" ;;
  esac
}

# _driver_ship_commit_baselines <ticket> <tree> — a ratchet's lowered baseline left
# uncommitted (its own commit failed in self-check) is committed here, not refused.
# Only when every dirty path is a modified baseline (gates.ratchets[].baseline, or
# scripts/**/baseline.json) and no number in any of them rose; anything else is left
# for the uncommitted-changes refusal. 0 when it committed.
_driver_ship_commit_baselines() {
  local t="$1" wt="$2" line xy f allowed r
  local -a files=()
  allowed=$(jq -r '[(.gates.ratchets // [])[]? | select(type == "object") | (.baseline // empty) | if type == "array" then .[] else . end] | .[]' "$HARNESS_CFG" 2>/dev/null)
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    xy="${line:0:2}"; f="${line:3}"
    case "$xy" in 'M '|' M'|MM) ;; *) return 1 ;; esac
    case "$f" in scripts/*/baseline.json) ;; *) grep -qFx -- "$f" <<<"$allowed" || return 1 ;; esac
    r=$(_driver_baseline_raised "$wt" "$f") && { driver_say "   ship: $r is uncommitted and ROSE, so it is not committed for the run"; return 1; }
    files+=("$f")
  done <<<"$(git -C "$wt" status --porcelain 2>/dev/null)"
  [ "${#files[@]}" -gt 0 ] || return 1
  git -C "$wt" add -- "${files[@]}" >/dev/null 2>&1 || return 1
  local msg=(-m "chore: tighten ratchet baselines" -m "no-changelog: ratchet bookkeeping")
  # The hooks always run: a tree whose hooks cannot run refuses at ship, as before.
  git -C "$wt" commit -q "${msg[@]}" -- "${files[@]}" >/dev/null 2>&1 || return 1
  driver_say "   ship: committed the lowered ratchet baseline(s) left uncommitted: ${files[*]}"
}

driver_step_ship() { # <ticket>
  local t="${1:?driver_step_ship: need a ticket}"
  local wt branch dirty ahead verdict rounds sha head body trunk r title nblock blist
  export DRIVER_TICKET="$t"
  wt=$(driver_state_get "$t" worktree); branch=$(driver_state_get "$t" branch)

  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    driver_say "✋ ship: there is no worktree on the record for #$t."
    return "$DRIVER_E_REFUSED"
  fi
  [ -n "$branch" ] || branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)
  if [ "$branch" = "$INTEGRATION_BRANCH" ] || [ "$branch" = "HEAD" ]; then
    driver_say "✋ ship: the worktree is on '$branch'. Nothing is ever pushed or merged straight to the trunk."
    return "$DRIVER_E_REFUSED"
  fi
  # The branch on record only: a guessed one would push whatever HEAD holds.
  if [ -n "$(driver_state_get "$t" branch)" ] && ! driver_heal_detached "$t" "$wt" "$branch"; then
    driver_say "✋ ship: HEAD in $wt is detached and $branch cannot be fast-forwarded to it. Nothing is pushed."
    driver_state_set "$t" park_note "HEAD in the worktree is detached at $(git -C "$wt" rev-parse --short HEAD 2>/dev/null) and $branch is not an ancestor of it, so ship could not put the branch back on it"
    return "$DRIVER_E_REFUSED"
  fi
  # Re-running into the same deleted-tests refusal re-pushes and re-edits the PR for nothing.
  local refused
  refused=$(driver_state_get "$t" deleted_tests_refused)
  if [ -n "$refused" ] && [ "$refused" = "$(_driver_ship_refusal_print "$t" "$wt")" ]; then
    driver_say "✋ ship: nothing has changed since the deleted-tests refusal: same HEAD, same $(driver_state_dir "$t")/steps/replaced.jsonl. Add the missing rows there, then retry."
    # build-ticket clears the park note and cause after every refusal; a retry must write them again.
    driver_state_set "$t" park_note "$(driver_state_get "$t" deleted_tests_note)"
    driver_state_set "$t" park_cause pm
    return "$DRIVER_E_REFUSED"
  fi

  # THE RUN'S OWN PLAN, IN A FOLDER THE PROJECT TRACKS. Each step commits its own as it
  # ends (driver_commit_scratch); this is the same commit for a tree an older run or a
  # resume left with one, so a finished build never stops here on it.
  driver_commit_scratch "$t" "$wt" ship

  # The trunk is resolved again below, and measured; here it only finds the pictures.
  local ptrunk="origin/$INTEGRATION_BRANCH"
  git -C "$wt" rev-parse --verify -q "$ptrunk" >/dev/null 2>&1 || ptrunk="$INTEGRATION_BRANCH"
  # THE TIER IS SAID IN THE BODY, and only a screen build owes pictures (tier.sh).
  local tier tierwhy
  IFS=$'\t' read -r tier tierwhy <<<"$(driver_change_tier "$t" "$wt" "$ptrunk")"
  if [ "$tier" = screen ]; then
    # Only the project's plan filler refusing the plan stops ship here (_driver_ship_fill_plan).
    local planrc=0
    _driver_ship_evidence_plan "$t" "$wt" "$ptrunk" || planrc=$?
    case "$planrc" in "$DRIVER_E_REWORK"|"$DRIVER_E_REFUSED") return "$planrc" ;; esac
  fi

  _driver_ship_commit_baselines "$t" "$wt" || true
  dirty=$(git -C "$wt" status --porcelain 2>/dev/null)
  if [ -n "$dirty" ]; then
    driver_say "✋ ship: uncommitted changes — $(printf '%s' "$dirty" | awk '{print $NF}' | tr '\n' ' '). A change that is not committed is a change the gates never read."
    return "$DRIVER_E_REFUSED"
  fi

  # origin's ref FIRST, exactly as the start step resolves it. A clone whose only
  # develop is origin/develop has no local ref of that name, and then rev-list
  # errors, `ahead` comes back empty, and an empty string read as 0 says a finished
  # branch has no commits — which refuses, and refuses again on every resume,
  # because ship is by then the only unfinished step.
  trunk=""
  for r in "origin/$INTEGRATION_BRANCH" "$INTEGRATION_BRANCH"; do
    git -C "$wt" rev-parse --verify -q "$r" >/dev/null 2>&1 && { trunk="$r"; break; }
  done
  if [ -z "$trunk" ]; then
    driver_say "✋ ship: neither origin/$INTEGRATION_BRANCH nor $INTEGRATION_BRANCH resolves in $wt, so there is nothing to measure the branch against."
    return "$DRIVER_E_REFUSED"
  fi
  ahead=$(git -C "$wt" rev-list --count "$trunk..$branch" 2>/dev/null)
  case "$ahead" in ''|*[!0-9]*)
    driver_say "✋ ship: could not count $branch against $trunk. An unreadable count is not a count of zero."
    return "$DRIVER_E_REFUSED" ;;
  esac
  if [ "$ahead" -eq 0 ]; then
    driver_say "✋ ship: $branch has no commits on it against $trunk. There is nothing to ship."
    return "$DRIVER_E_REFUSED"
  fi

  # PAST THE SIZE CAP A FINISHED BUILD STILL SHIPS (owner, 2026-10-24): the limit is the plan
  # step's, before anything is built; here it is only said, in the run and on the PR.
  local smax snum snote
  smax=$(driver_split_max)
  driver_state_set "$t" size_note ""
  if [ "$smax" -gt 0 ] && snum=$(driver_split_count "$wt" "$trunk") && [ "$snum" -gt "$smax" ]; then
    driver_say "   ship: $branch changes $snum files, over driver.split.maxFiles ($smax; lockfiles not counted) — it ships; only the plan step splits, past driver.split.planMaxFiles, never here"
    driver_state_set "$t" size_note "This change is $snum files, over the $smax-file size limit (driver.split.maxFiles). It shipped because it was already built; a plan splits only past driver.split.planMaxFiles."
  fi

  # ORIGIN'S COPY OF THIS BRANCH FIRST. An earlier run of the same ticket may have
  # pushed to it; without its commits the push is "rejected (fetch first)" on every
  # run. Merged here, before the verdicts are matched to HEAD, so a merge that moved
  # HEAD is re-recorded like any other commit — and the gates run again on it.
  DRIVER_PUSH_LEASE_SHA=""; DRIVER_PUSH_LEASE_BRANCH=""; driver_state_set "$t" archived_ref ""
  if ! driver_take_origin "$t" "$wt" "$branch" "$trunk"; then
    local drc=0; _driver_ship_retire_dead "$t" "$wt" "$branch" || drc=$?
    case "$drc" in
      0) ;;
      2) return "$DRIVER_E_UNREAD" ;;
      *)
        driver_say "✋ ship: origin's $branch has commits from an earlier run that conflict with this run outside the files this run changed: $DRIVER_TAKE_WHY. Nothing is pushed."
        driver_state_set "$t" park_note "origin's $branch has an earlier run's commits that conflict in files this run did not change: $DRIVER_TAKE_WHY${DRIVER_RETIRE_WHY:+ ($DRIVER_RETIRE_WHY)}"
        return "$DRIVER_E_REFUSED" ;;
    esac
  fi
  if [ "$DRIVER_TAKE_MERGED" = 1 ]; then
    driver_say "   ship: merged $DRIVER_TAKE_COUNT commit(s) an earlier run pushed to $branch — self-check runs again on the merged tree."
    local scrc=0; driver_step_self_check "$t" || scrc=$?
    [ "$scrc" -eq 0 ] || return "$scrc"
  fi

  # THE VERDICTS HAVE TO DESCRIBE THIS HEAD. The review step records them, and any
  # commit after it — a park's work-in-progress commit is the real case — moves the
  # diff they were bound to. review is finished by then, so a resumed run comes
  # straight here and the push is refused for ever with nothing able to re-record.
  local recorded_at; recorded_at=$(driver_state_get "$t" push_requires_at)
  if [ "$recorded_at" != "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" ]; then
    local prc=0
    driver_push_requires "$t" || prc=$?
    if [ "$prc" -ne 0 ]; then
      driver_say "✋ ship: the branch moved after the reviews were recorded, and re-recording them did not succeed. Nothing is pushed."
      return "$prc"
    fi
  fi

  local open_pr=""
  # NO DESIGN VERDICT THIS RUN WROTE IS PUSHED. Only the independent critic sets the
  # design status; a trailer this run committed would read as one to a CI that still
  # trusts trailers. Commits already on origin — this branch or the trunk — are not
  # this run's: a trunk merge brings in other PRs' squashes, real critic trailers and all.
  local vkey selfv vfout; local -a vnot=()
  vkey=$(driver_opt review.judge.trailer "Design-Critic")
  if [ "$trunk" = "origin/$INTEGRATION_BRANCH" ] && \
     ! vfout=$(git -C "$wt" fetch -q origin "+refs/heads/$INTEGRATION_BRANCH:refs/remotes/origin/$INTEGRATION_BRANCH" 2>&1); then
    driver_say "   ship: could not fetch origin's $INTEGRATION_BRANCH; trunk commits merged since the last fetch may read as this run's: $(printf '%s' "$vfout" | tail -1 | cut -c1-200)"
  fi
  git -C "$wt" rev-parse --verify -q "origin/$branch" >/dev/null 2>&1 && vnot+=("origin/$branch")
  vnot+=("$trunk")
  if ! selfv=$(git -C "$wt" log --format='%h %s' -i --grep="^$vkey:" HEAD --not "${vnot[@]}" 2>&1); then
    driver_say "✋ ship: could not read this run's commits for a design verdict ($(printf '%s' "$selfv" | tail -1 | cut -c1-200)). Nothing is pushed."
    driver_state_set "$t" park_note "could not read this run's commits for a '$vkey:' verdict: $(printf '%s' "$selfv" | tail -1 | cut -c1-200)"
    return "$DRIVER_E_REFUSED"
  fi
  # A VERDICT AN EARLIER RUN COMMITTED IS NOT THIS RUN'S. A branch that never reached origin
  # carried one forever (#13048: refused at ship on every resume for a day). One authored
  # before this run started (DRIVER_RUN_STARTED, build-ticket) is dropped, and the check reads again.
  if [ -n "$selfv" ] && [ -n "${DRIVER_RUN_STARTED:-}" ]; then
    local vrc=0; _driver_ship_drop_old_verdicts "$t" "$wt" "$trunk" "$vkey" "${vnot[@]}" || vrc=$?
    [ "$vrc" -eq 0 ] || return "$vrc"
    selfv=$(git -C "$wt" log --format='%h %s' -i --grep="^$vkey:" HEAD --not "${vnot[@]}" 2>/dev/null)
    local vx; vx=$(driver_state_get "$t" ship_verdict_excluded)
    [ -z "$vx" ] || selfv=$(printf '%s\n' "$selfv" | awk -v x=" $vx " 'NF && index(x, " " $1) == 0')
  fi
  if [ -n "$selfv" ]; then
    driver_say "✋ ship: this run committed a design verdict ($(printf '%s' "$selfv" | tr '\n' ';')) — only the independent critic sets that status. Nothing is pushed."
    driver_state_set "$t" park_note "this run committed a '$vkey:' verdict ($(printf '%s' "$selfv" | tr '\n' ';')); drop those commits — only the independent critic sets the design status"
    return "$DRIVER_E_REFUSED"
  fi

  # THE HEAD THE PUSH NAMES IS THE HEAD gates.local PASSED ON. A merge or a commit since
  # self-check (origin's copy of the branch, a trunk merge it carried, the run's own plan
  # or capture plan) left HARNESS_LOCAL_GATES_HEAD unset, and the project's hook then ran
  # its whole suite, red on the trunk itself (#13471, 2026-10-22). So the local set runs
  # again on the exact head being pushed — seconds — and that head is what the push names.
  # Only where self-check runs gates.local: the local set, or a project with no changed list.
  if driver_gates_reads_local && [ -z "$(driver_local_gates_head "$t" "$wt")" ]; then
    driver_say "   ship: the head moved since gates.local passed — gates.local runs again on $(git -C "$wt" rev-parse --short HEAD 2>/dev/null), the head this push names"
    local lgrc=0; driver_step_self_check "$t" || lgrc=$?
    [ "$lgrc" -eq 0 ] || return "$lgrc"
  fi

  # THE PROOF GOES ON THE PULL REQUEST, and none is opened, rewritten or pushed onto
  # without it (scripts/pr-proof.sh): the commands the driver ran with what they printed,
  # how it was tested, how to undo it. A run with no record of its gates runs them now.
  local psd proof pmiss pcrc=0
  psd="$(driver_state_dir "$t")/steps"
  if [ ! -e "$psd/self-check.gates.jsonl" ]; then
    driver_say "   ship: no record of the gates this run ran, so the pull request would carry no proof — self-check runs them now"
    local gkrc=0; driver_step_self_check "$t" || gkrc=$?
    [ "$gkrc" -eq 0 ] || return "$gkrc"
  fi
  local -a pafter=(); [ -z "$(driver_state_get "$t" pm_after_merge)" ] || pafter=(--after-merge)
  proof=$(bash "${DRIVER_PR_PROOF:-$KIT_ROOT/scripts/pr-proof.sh}" compose --steps "$psd" --tier "$tier" \
            --repo "$wt" --base "$trunk" ${pafter[@]+"${pafter[@]}"})
  pmiss=$(printf '%s\n' "$proof" | _driver_ship_proof_check "$tier") || pcrc=$?
  if [ "$pcrc" -ne 0 ]; then
    driver_say "✋ ship: the pull request would carry no proof — $(printf '%s' "$pmiss" | tr '\n' ';'). Nothing is pushed or opened."
    driver_state_set "$t" park_note "the pull request body would lack its proof ($(printf '%s' "$pmiss" | tr '\n' ';')): the run kept no command it ran with its output"
    return "$DRIVER_E_REFUSED"
  fi

  if ! driver_ensure_hooks "$MAIN_REPO" "$wt"; then
    driver_state_set "$t" park_note "git hooks could not be set up in $wt, so nothing was pushed"
    return "$DRIVER_E_REFUSED"
  fi
  driver_state_set "$t" base_red ""
  # A push refused only for ratchet headroom is lowered, committed and pushed once more.
  driver_push "$t" "$wt" "$branch" ship || {
    ! grep -q 'sign-off comes last' "$DRIVER_PUSH_OUT" 2>/dev/null \
      && _driver_ratchet_tighten "$t" "$wt" "$DRIVER_PUSH_OUT" "ship: pre-push" \
      && driver_push "$t" "$wt" "$branch" ship; } || _driver_ship_hook_retry "$t" "$wt" "$branch" \
    || _driver_ship_base_red "$t" "$wt" "$branch" || {
    # The change's own red, refused twice on a head gates.local passed on: fix clears it.
    if [ "${DRIVER_SHIP_HOOK_FAULT:-0}" = 1 ] && _driver_ship_push_to_fix "$t"; then
      driver_state_set "$t" park_note ""
      return "$DRIVER_E_REWORK"
    fi
    if [ "${DRIVER_SHIP_HOOK_FAULT:-0}" = 1 ]; then
      driver_say "✋ ship: machine fault pre-push-after-local-gates — the project's pre-push refused twice a head gates.local passed on: $DRIVER_PUSH_WHY. Parked as the machine's, not a question."
      driver_state_set "$t" machine_fault "the pre-push hook refused a head gates.local passed on: $DRIVER_PUSH_WHY"
      driver_state_set "$t" park_note "machine fault, nothing to answer: the project's pre-push hook refused the push twice, on a head gates.local passed on (merge first: CI is the gate). The failing check: $DRIVER_PUSH_WHY (all of it: $DRIVER_PUSH_OUT)"
      driver_state_set "$t" park_cause driver
      return "$DRIVER_E_MACHINE"
    fi
    # Sign-off comes last: a refusal for changing signed screens is the owner's call, said as one.
    if grep -q 'sign-off comes last' "$DRIVER_PUSH_OUT" 2>/dev/null; then
      local signed_why; signed_why=$(grep -m1 'sign-off comes last' "$DRIVER_PUSH_OUT" | sed 's/^[^A-Za-z]*pre-push blocked: //' | cut -c1-300)
      driver_say "✋ ship: the owner has signed this PR's screens and this build changes them — nothing is pushed. $signed_why"
      driver_state_set "$t" park_note "Needs the owner: this PR's screens were signed off and this build changes them after that ($signed_why). Either the change becomes a follow-up ticket, or it is a fix the PR cannot merge without and its commit says pixel-change-after-signoff: <why>, which puts the hold back on for the owner to sign again."
      return "$DRIVER_E_REFUSED"
    fi
    driver_say "✋ ship: could not push $branch — this project's pre-push refused it: $DRIVER_PUSH_WHY (all of it: $DRIVER_PUSH_OUT)"
    driver_state_set "$t" park_note "the push was refused: $DRIVER_PUSH_WHY"
    _driver_ship_push_to_fix "$t" && return "$DRIVER_E_REWORK"
    return "$DRIVER_E_REFUSED"; }

  verdict=$(jq -r '.verdict // ""' "$(driver_state_dir "$t")/steps/review.json" 2>/dev/null | tr '[:lower:]' '[:upper:]')
  rounds=$(driver_state_count "$t" review)
  # The ticket's own subject. On the record when the start step put it there; asked
  # for otherwise, because a pull request titled with the number twice tells a
  # reader nothing, and the title is what a squash merge ships as its commit.
  title=$(driver_state_get "$t" title)
  [ -n "$title" ] || title=$(swarm_gh issue view "$t" --repo "$REPO_SLUG" --json title -q .title 2>/dev/null)
  [ -n "$title" ] || title="see the ticket"
  sha=$(driver_state_get "$t" claimed_at_sha)
  head=$(git -C "$wt" rev-parse HEAD)

  # THE TESTS THIS RUN REWORDED OR REMOVED, as the build and fix steps reported them.
  # The deleted-tests gate below is still the judge of each line; this only stops a
  # ticket that strengthened its tests from parking because nobody wrote them down.
  local d replaced=""
  d="$(driver_state_dir "$t")/steps"
  replaced=$(_driver_ship_replaced "$t")
  local polish="" closes pr_n; closes=$(_driver_ship_closes "$t")
  # A PR already open has its number now: its items are reserved before the body says so.
  pr_n=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --head "$branch" --state open --json number -q '.[0].number // empty' 2>/dev/null) || pr_n=""
  if [ -n "$pr_n" ]; then _driver_ship_reserve "$t" "$pr_n"; polish=$(_driver_ship_polish "$t"); fi

  local routes="" required="" deferred tierline
  if [ "$tier" = screen ]; then
    routes=$(_driver_ship_routes "$t" "$wt" "$trunk" | sed 's/^/- /')
    # The picture's shots are owed only on the picture route; the baseline route still names its routes.
    [ "$(driver_screen_route "$t" | cut -f1)" = baseline ] || required=$(_driver_ship_required "$t")
  fi
  tierline=$(_driver_ship_tier_line "$t" "$tier" "$tierwhy")
  deferred=$(_driver_ship_deferred "$t")
  local planfill=""; [ "$tier" != screen ] || planfill=$(driver_state_get "$t" plan_fill_refused)
  local pmsteps; pmsteps=$(driver_state_get "$t" pm_after_merge)
  body=$(cat <<PRBODY
$closes ${ISSUE_REF:-}#$t

Built by the driver: $(driver_state_get "$t" 'done|join(" → ")')

Review rounds: ${rounds:-0} of $DRIVER_MAX_REVIEW_ROUNDS
$tierline
Claimed at: ${sha:-unknown}
Head: $head

$(if [ -n "$(driver_state_get "$t" design_ref | tr -d '[:space:]')" ]; then
    echo "Renders this run compared against the approved design:"
  else
    echo "Renders this run took (designSource=$(driver_state_get "$t" design_source): no approved picture, so no parity check was made):"
  fi)
$(driver_state_get "$t" renders | sed 's/^/  /')
${routes:+
## Evidence routes
$routes
}${required:+
$required
}${pmsteps:+
## After merge (PM step)
Repository settings this change needs. A build never makes them; the PM does, once this has merged.
$pmsteps
}${polish:+
$polish
}${deferred:+
$deferred
}${planfill:+
## Capture plan, not completed
Merge first until the release: not blocking. The plan filler of this project refused the plan ship wrote, so it is committed as it stands.
$planfill
}${replaced:+
## Deleted tests
$replaced}
PRBODY
)
  # Written above as the first line; held here so no later section drops it.
  body=$(printf '%s\n' "$body" | pr_closes_ensure "$t" "$closes")
  snote=$(driver_state_get "$t" size_note); [ -z "$snote" ] || body=$(printf '%s\n\n## Size\n%s\n' "$body" "$snote")
  snote=$(driver_state_get "$t" runtime_note); [ -z "$snote" ] || body=$(printf '%s\n\n## Runtime design (not blocking)\n%s\n' "$body" "$snote")
  snote=$(driver_state_get "$t" architecture_note); [ -z "$snote" ] || body=$(printf '%s\n\n## Structure (not blocking)\n%s\n' "$body" "$snote")
  snote=$(driver_state_get "$t" archived_ref)
  [ -z "$snote" ] || body=$(printf "%s\n\n## Earlier branch\nOrigin's %s was an earlier run's tip that no open pull request used, and it conflicted with this run. It is kept as \`%s\` (\`git fetch origin %s\`); the branch now holds this run's line.\n" "$body" "$branch" "$snote" "$snote")
  [ -z "$proof" ] || body=$(printf '%s\n\n%s\n' "$body" "$proof")
  # `|| true` on the create alone is right: a park may already have opened the draft,
  # and a resume finds it there. What is NOT right is taking the create's silence as a
  # pull request existing — so the next line asks.
  # A PULL REQUEST A PARK ALREADY OPENED carries the park's title and body. Shipping
  # rewrites both, or the shipped PR says "parked" and carries none of this evidence.
  # A FAILED LOOKUP IS NOT "NO PULL REQUEST": read as one, the edit is skipped and a
  # parked PR ships with the park's words. Asked and refused, it parks.
  open_pr=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --head "$branch" --state open --json number -q '.[0].number // empty' 2>/dev/null) || {
    driver_say "✋ ship: could not ask GitHub whether $branch already has a pull request (${DRIVER_LOOKUP_TRIES:-3} tries), so its title and body cannot be made right."
    driver_state_set "$t" park_note "could not list the open pull requests for $branch at ship (${DRIVER_LOOKUP_TRIES:-3} tries)"
    return "$DRIVER_E_UNREAD"; }
  # A BRANCH WHOSE PULL REQUEST ALREADY MERGED, AND THAT ADDS NOTHING TO THE TRUNK, IS DONE.
  # A fix round for a clash ran while the PM merged the trunk in by hand; the PM's push
  # merged first, and this run then opened a second, empty pull request for the ticket
  # (on the origin project, 7 Dec: an hour of a builder place, and a duplicate to close).
  # Only when the tree equals the trunk's: work beyond it still gets its pull request.
  if [ -z "$open_pr" ]; then
    local merged_pr=""
    merged_pr=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --head "$branch" --state merged --json number -q '.[0].number // empty' 2>/dev/null) || merged_pr=""
    if [ -n "$merged_pr" ] && git -C "$wt" diff --quiet "$trunk" HEAD -- 2>/dev/null; then
      driver_say "✓ ship: #$merged_pr already merged $branch into $INTEGRATION_BRANCH and this run adds nothing beyond it, so no second pull request is opened."
      driver_state_set "$t" shipped_by "#$merged_pr"
      return 0
    fi
  fi
  # The body that is sent is the body judged: the proof is checked on it, not on a copy.
  if ! pmiss=$(printf '%s\n' "$body" | _driver_ship_proof_check "$tier"); then
    driver_say "✋ ship: the pull request body lacks its proof — $(printf '%s' "$pmiss" | tr '\n' ';'). It is neither opened nor rewritten."
    driver_state_set "$t" park_note "the pull request body lacks its proof: $(printf '%s' "$pmiss" | tr '\n' ';')"
    return "$DRIVER_E_REFUSED"
  fi
  if [ -n "$open_pr" ] && ! driver_gh_write swarm_gh pr edit "$open_pr" --repo "$REPO_SLUG" --title "#$t: $title" --body "$body" >/dev/null 2>&1; then
    # READ BY ITS EXIT CODE, like ready and merge: a PR left with the park's title and
    # body ships "parked" as its squash subject, without the section the gate judged.
    driver_say "✋ ship: pull request #$open_pr for $branch exists and its title and body could not be rewritten, so it would ship carrying the park's words."
    driver_state_set "$t" park_note "the existing pull request #$open_pr could not be rewritten at ship"
    return "$DRIVER_E_REFUSED"
  fi
  # A branch whose pull request is open (a park's draft, a "Fix:" run's own PR) was
  # rewritten above and takes the push: a second one is never asked for.
  [ -n "$open_pr" ] || driver_gh_write swarm_gh pr create --repo "$REPO_SLUG" --draft \
    --base "$INTEGRATION_BRANCH" --head "$branch" \
    --title "#$t: $title" \
    --body "$body" >/dev/null 2>&1 || true
  if ! pr_n=$(driver_gh_read swarm_gh pr view "$branch" --repo "$REPO_SLUG" --json number -q .number 2>/dev/null); then
    driver_say "✋ ship: $branch is pushed and there is no pull request for it. An expired token, a protected base or a rate limit all look like this, and every write here is wrapped — so this asks rather than announcing a hand-off that does not exist."
    return "$DRIVER_E_REFUSED"
  fi
  # A new PR has its number only now: reserve, then add the section to the body it carries.
  if [ -z "$polish" ] && [ -n "$(bash "$KIT_ROOT/scripts/polish-list.sh" taken "$t" 2>/dev/null)" ]; then
    case "$pr_n" in ''|*[!0-9]*) pr_n=$(swarm_gh pr view "$branch" --repo "$REPO_SLUG" --json number -q .number 2>/dev/null) ;; esac
    case "$pr_n" in
      ''|*[!0-9]*) driver_say "   ship: the pull request's number could not be read, so its polish items are not reserved" ;;
      *) _driver_ship_reserve "$t" "$pr_n"; polish=$(_driver_ship_polish "$t")
         if [ -n "$polish" ]; then
           body="$body

$polish"
           swarm_gh pr edit "$pr_n" --repo "$REPO_SLUG" --body "$body" >/dev/null 2>&1 \
             || driver_say "   ship: the polish section could not be added to #$pr_n's body"
         fi ;;
    esac
  fi

  _driver_ship_base_red_comment "$t" "$pr_n"

  # A DELETED TEST IS ACCOUNTED FOR BEFORE ANYTHING LANDS. The body this step writes
  # carries a "## Deleted tests" section only for what build and fix
  # reported, so a branch that deletes a test file or drops
  # it(/test( cases stops here as a draft — pushed and visible, never auto-merged —
  # with the files named for whoever picks the park up. On the origin project eleven
  # test files went in one merge, one of them pinned a behaviour the rebuild dropped,
  # and nothing went red because the test that would have was among the deleted.
  local dt dtrc=0
  dt=$(printf '%s\n' "$body" | bash "${DRIVER_DELETED_TESTS:-$KIT_ROOT/scripts/check-deleted-tests.sh}" \
         --repo "$wt" --base "$trunk" --head HEAD --body-file - 2>&1) || dtrc=$?
  # One short round asks the builder why; the body is rebuilt and judged again, never re-pushed.
  if [ "$dtrc" -ne 0 ] && _driver_ship_account_tests "$t" "$wt" "$trunk" "$dt"; then
    driver_say "   ship: the builder accounted for the deleted tests; the body is rebuilt and checked again"
    body=$(_driver_ship_body_replaced "$body" "$(_driver_ship_replaced "$t")")
    dtrc=0
    dt=$(printf '%s\n' "$body" | bash "${DRIVER_DELETED_TESTS:-$KIT_ROOT/scripts/check-deleted-tests.sh}" \
           --repo "$wt" --base "$trunk" --head HEAD --body-file - 2>&1) || dtrc=$?
    if [ "$dtrc" -eq 0 ] && ! swarm_gh pr edit "${open_pr:-$pr_n}" --repo "$REPO_SLUG" --body "$body" >/dev/null 2>&1; then
      driver_say "✋ ship: the pull request's body could not be rewritten with its '## Deleted tests' section, so it stays a draft."
      driver_state_set "$t" park_note "the accounted '## Deleted tests' section could not be written to the pull request body"
      return "$DRIVER_E_REFUSED"
    fi
  fi
  if [ "$dtrc" -ne 0 ]; then
    driver_say "✋ ship: this branch deletes tests the pull request does not account for, so it stays a draft."
    printf '%s\n' "$dt" | sed 's/^/   /' | while IFS= read -r l; do driver_say "$l"; done
    # The body is rebuilt from replaced.jsonl, so a note pointing at the body sends the fix where ship overwrites it.
    local dtfiles
    dtfiles=$(printf '%s\n' "$dt" | awk '/^  [^ ].* — /{sub(/^ +/, ""); sub(/ — .*/, ""); print}' | paste -sd, - | sed 's/,/, /g')
    driver_state_set "$t" deleted_tests_note "deleted tests not accounted for: ${dtfiles}. Write one JSON line per file to $(driver_state_dir "$t")/steps/replaced.jsonl, either {\"file\":\"<path>\",\"coveredBy\":\"<test at head>\"} or {\"file\":\"<path>\",\"removedBecause\":\"<why>\"}, e.g. {\"file\":\"${dtfiles%%, *}\",\"removedBecause\":\"<why>\"}. This goes in the record, not the PR body: ship rebuilds the body from that file."
    driver_state_set "$t" park_note "$(driver_state_get "$t" deleted_tests_note)"
    driver_state_set "$t" park_cause pm
    driver_state_set "$t" deleted_tests_refused "$(_driver_ship_refusal_print "$t" "$wt")"
    return "$DRIVER_E_REFUSED"
  fi
  driver_state_set "$t" deleted_tests_refused ""; driver_state_set "$t" deleted_tests_note ""

  # Ready, and only then auto. A draft is the only state an automerge workflow
  # will not land, so the draft is what holds the pull request while the review
  # is unfinished — and an unreviewed ticket stops HERE, with the work visible.
  if [ "$verdict" != "SHIP" ]; then
    # NAME WHAT BLOCKS, not the code. review is recorded finished by the time this
    # runs, so every resume walks straight back to here and refuses identically —
    # and what blocks is every finding whose grade blocks, none of which ship. Nits
    # were dropped in the review step, so reading the whole list here would hand the
    # operator taste to "clear" before a merge.
    # The operator has to be handed the findings, or the ticket is simply stuck with
    # "exit 24" as its only explanation.
    nblock=$(jq -r "[.findings[]? | $(driver_blocking_select)] | length" "$(driver_state_dir "$t")/steps/review.json" 2>/dev/null)
    driver_say "✋ ship: the review verdict is '${verdict:-none}' after ${rounds:-0} of $DRIVER_MAX_REVIEW_ROUNDS round(s), so the pull request stays a draft. The work is pushed and visible; it is not landing."
    if [ "${nblock:-0}" -gt 0 ]; then
      blist=$(jq -r '[.findings[]? | '"$(driver_blocking_select)"' | "\(.grade) \(.file // "?"):\(.line // "?") \(.summary // "")"] | join("; ")' "$(driver_state_dir "$t")/steps/review.json" 2>/dev/null)
      driver_say "   ship: ${nblock} blocking finding(s) to clear — $blist"
      # ON THE RECORD, not just on stdout. driver_say writes the terminal and a log
      # file inside the state directory — the one place a handover must not depend on,
      # because a park exists to be read by somebody who is not this process. The
      # orchestrator puts this note in the park brief.
      driver_state_set "$t" park_note "${nblock} blocking finding(s) from the review to clear: $blist"
      _driver_ship_findings_to_fix "$t" && return "$DRIVER_E_REWORK"
    fi
    return "$DRIVER_E_REFUSED"
  fi

  # THESE TWO ARE THE HAND-OFF, so their exit codes are read. A draft nobody marked
  # ready never lands, and an unarmed pull request waits for a person who was told the
  # run was finished — both of which read exactly like success when the call is wrapped.
  # READ AGAIN AT THE HAND-OFF: a person may have spoken while the run was pushing.
  local psrc2=0; _driver_ship_person_stop "$t" "$branch" "${open_pr:-$pr_n}" || psrc2=$?
  [ "$psrc2" -eq 0 ] || return "$psrc2"
  if ! swarm_gh pr ready "$branch" --repo "$REPO_SLUG" >/dev/null 2>&1; then
    driver_say "✋ ship: the pull request for $branch could not be marked ready, so it is still a draft and cannot land. The work is pushed and reviewed; the hand-off is not done."
    return "$DRIVER_E_REFUSED"
  fi
  # A PR READIED A MOMENT AGO CAN STILL READ AS A DRAFT: a park's draft was readied, the
  # arm refused 3 s later and the run parked on a finished change. Tried again after a
  # pause, readied again each time, and GitHub's own reason is kept for the refusal.
  local armerr="" armtry=0
  while ! armerr=$(swarm_gh pr merge "$branch" --repo "$REPO_SLUG" --auto --squash 2>&1 >/dev/null); do
    armtry=$((armtry+1))
    armerr=$(printf '%s' "$armerr" | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-200)
    if [ "$armtry" -ge "${DRIVER_ARM_TRIES:-3}" ]; then
      driver_say "✋ ship: auto-merge would not arm on the pull request for $branch, in $armtry tries. GitHub said: ${armerr:-nothing}. It is reviewed, and nothing will land it — so this says so rather than handing off."
      driver_state_set "$t" park_note "auto-merge would not arm on the pull request for $branch in $armtry tries. GitHub said: ${armerr:-nothing}"
      return "$DRIVER_E_REFUSED"
    fi
    driver_say "   ship: auto-merge did not arm on try $armtry (${armerr:-no reason given}) — readying the pull request again and trying once more"
    sleep $(( ${DRIVER_ARM_RETRY_SEC:-5} * armtry ))
    swarm_gh pr ready "$branch" --repo "$REPO_SLUG" >/dev/null 2>&1 || true
  done
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" \
    --body "Handed off at $head — pull request ready, auto-merge armed. Not waiting for CI: a change that goes red or clashes and cannot merge within the hour is rebuilt fresh from the trunk." >/dev/null 2>&1 || true
  # A CLEAN ENDING FREES ITS OWN CLAIM, in review first: a claim left held reads to the
  # reconciler as a dead holder, which posts the failure wording. No label, no release.
  if issue_status_set "$t" "$LBL_IN_REVIEW" >/dev/null 2>&1; then
    [ -z "${CL:-}" ] || bash "$CL" release "$t" >/dev/null 2>&1 || true
  fi

  driver_state_set "$t" run_brief ""   # shipped: the run's brief has been acted on
  _driver_state_edit "$t" '.counters.machine_parks = 0 | .counters.partial_resume = 0' 2>/dev/null || true
  driver_say "   ship: $branch pushed, pull request ready, auto-merge armed at $(printf '%s' "$head" | cut -c1-8). Handing off."
  return "$DRIVER_OK"
}
