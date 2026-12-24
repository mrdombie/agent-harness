#!/usr/bin/env bash
# owed-files.sh — WHAT THE RUN COMMITS ON ITS OWN ACCOUNT, in one place, before the gates.
#
#   driver_run_owed_files <ticket> <tree> [who]
#
# The run owes the branch files no build session wrote: the plan it followed, when the
# project tracks the folder it sits in (driver_commit_scratch), and on a screen change
# the capture plan CI photographs from (_driver_ship_evidence_plan: a misfiled plan moved
# to where CI reads it, the approved picture's shots or the changed screens' merged in,
# the project's filler run on it). Ship wrote and committed these AFTER self-check had
# passed, so the head it was about to push was not the head the gates passed on and the
# whole local set ran a second time: 155 of 577 builds on one project in 24 days, a
# middle 12 minutes each, 149 of them for the capture plan alone (#944).
#
# So self-check calls this before its first gate, where the changelog note already is,
# and the gates read the plan the pull request will carry. Ship calls it again: with the
# files as it would write them it commits nothing, and the head it pushes is the head the
# gates passed on. A head that moved for any other reason (a trunk merge, origin's copy
# of the branch, a commit made by hand) still sends ship back through the gates.
#
# 0 nothing owed, or committed · DRIVER_E_REWORK / DRIVER_E_REFUSED the project's plan
# filler refused the plan (_driver_ship_fill_plan), exactly as it did from ship.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/state.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/format.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tier.sh" || exit 1

driver_run_owed_files() { # <ticket> <tree> [who]
  local t="${1:?driver_run_owed_files: need a ticket}" wt="${2:-}" trunk tier tierwhy rc=0 b
  local DRIVER_OWED_WHO="${3:-ship}"
  # ONLY THE TICKET'S OWN WORKTREE, on its own branch. Self-check falls back to the main
  # clone when a ticket has no tree on record; nothing is ever committed there.
  [ -n "$wt" ] && [ -d "$wt" ] && [ "$wt" = "$(driver_state_get "$t" worktree)" ] || return 0
  b=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 0
  case "$b" in "$INTEGRATION_BRANCH"|HEAD|'') return 0 ;; esac
  # The run's own plan, in a folder the project tracks. Each step commits its own as it
  # ends; this is the same commit for a tree an older run or a resume left with one.
  driver_commit_scratch "$t" "$wt" "$DRIVER_OWED_WHO"
  trunk="origin/$INTEGRATION_BRANCH"
  git -C "$wt" rev-parse --verify -q "$trunk" >/dev/null 2>&1 || trunk="$INTEGRATION_BRANCH"
  # Only a screen build owes pictures (tier.sh).
  IFS=$'\t' read -r tier tierwhy <<<"$(driver_change_tier "$t" "$wt" "$trunk")"
  [ "$tier" = screen ] || return 0
  # Only the project's plan filler refusing the plan stops the caller (_driver_ship_fill_plan).
  _driver_ship_evidence_plan "$t" "$wt" "$trunk" || rc=$?
  case "$rc" in "$DRIVER_E_REWORK"|"$DRIVER_E_REFUSED") return "$rc" ;; esac
  return 0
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
    driver_say "   ${DRIVER_OWED_WHO:-ship}: the approved picture ($(printf '%s' "$pics" | tr '\n' ' '| sed 's/ $//')) declares no evidence regions and draws no frame, and the branch names no route to derive them from"
    return 0
  fi
  driver_say "   ${DRIVER_OWED_WHO:-ship}: the approved picture's $(python3 -I "$pe" derivation "${popt[@]}" "${paths[@]}" 2>/dev/null | awk -F'\t' '{ printf "%s%s: %s (%s)", (NR > 1 ? "; " : ""), $1, $2, $3 }' | sed "s#$wt/##g")"
  [ "$rc" -eq 0 ] || { driver_say "   ${DRIVER_OWED_WHO:-ship}: the approved picture's regions could not be read (exit $rc)"; return 0; }
  driver_state_set "$t" picture_shots "$req"
  driver_state_set "$t" picture_files "$pics"
  plan=$(driver_evidence_plan "$t")
  new=$(python3 -I "$pe" plan "${popt[@]}" --into "$wt/$plan" "${paths[@]}" 2>/dev/null) || { driver_say "   ${DRIVER_OWED_WHO:-ship}: $plan could not be merged with the picture's shots"; return 0; }
  if _driver_ship_plan_empty "$new"; then
    driver_say "   ${DRIVER_OWED_WHO:-ship}: no capture plan is written for #$t — the approved picture ($(printf '%s' "$pics" | tr '\n' ' ' | sed 's/ $//')) gives no shot, and a plan with an empty shots list is not a plan"
    return 0
  fi
  _driver_ship_write_plan "$t" "$wt" "$plan" "$new" "chore(evidence-plan): the shots the approved picture declares (#$t)" || return $?
  driver_say "   ${DRIVER_OWED_WHO:-ship}: $plan holds the $(printf '%s\n' "$req" | grep -c .) shot(s) the approved picture declares"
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
    driver_say "   ${DRIVER_OWED_WHO:-ship}: the project's plan filler (evidence.planFill) refused $plan, exit $rc — merge first until the release, so the plan is committed as it stands, not completed. It said: $(printf '%s' "$why" | tr '\n' ' ' | cut -c1-600) (all of it: $out)"
    driver_state_set "$t" plan_fill_refused "$(printf '`%s` exited %s on `%s`:\n%s' "$cmd" "$rc" "$plan" "$(printf '%s\n' "$why" | head -20 | sed 's/^/    /')")"
    return 0
  fi
  driver_say "✋ ${DRIVER_OWED_WHO:-ship}: the project's plan filler (evidence.planFill) refused $plan, exit $rc — the plan is not committed. It said: $(printf '%s' "$why" | tr '\n' ' ' | cut -c1-600) (all of it: $out)"
  driver_state_set "$t" park_note "the project's plan filler (\`$line\`) refused the capture plan ship wrote, exit $rc, so $plan is left uncommitted in the worktree: $(printf '%s' "$why" | tr '\n' ' ' | cut -c1-900)"
  case "$rc" in 126|127) return "$DRIVER_E_REFUSED" ;; esac
  case " ${DRIVER_STEPS:-} " in *" fix "*) ;; *) return "$DRIVER_E_REFUSED" ;; esac
  reds=$(driver_state_count "$t" plan_fill_red)
  driver_state_bump "$t" plan_fill_red
  if [ "${reds:-0}" -ge "$DRIVER_MAX_GATE_FIXES" ]; then
    driver_say "   ${DRIVER_OWED_WHO:-ship}: not sent to fix — the plan filler refused $DRIVER_MAX_GATE_FIXES plans on this run."
    return "$DRIVER_E_REFUSED"
  fi
  f="$(driver_state_dir "$t")/steps/self-check.findings.json"
  jq -n --arg cmd "$line" --argjson rc "$rc" --arg plan "$plan" --arg out "$why" \
    '[{id: "gate-evidence-plan", gate: "evidence-plan", command: $cmd, exit: $rc,
       output: ("The capture plan ship wrote is at " + $plan + ", uncommitted. Add what the filler names to it and commit it.\n" + $out)}]' > "$f" || return "$DRIVER_E_REFUSED"
  driver_state_set "$t" park_note ""
  driver_say "↩ ${DRIVER_OWED_WHO:-ship}: the plan filler's output goes to fix as the finding."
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
    && driver_say "   ${DRIVER_OWED_WHO:-ship}: moved $old to $want, where CI reads this branch's plan"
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
  new=$(python3 -I "$KIT_ROOT/scripts/evidence-gaps.py" "${a[@]}" 2>/dev/null) || { driver_say "   ${DRIVER_OWED_WHO:-ship}: $plan could not be merged with the derived shots"; return 0; }
  if _driver_ship_plan_empty "$new"; then
    driver_say "   ${DRIVER_OWED_WHO:-ship}: no capture plan is written for #$t — the changed screens ($(printf '%s\n' "$routes" | paste -sd' ' -)) give no shot, and a plan with an empty shots list is not a plan"
    return 0
  fi
  _driver_ship_write_plan "$t" "$wt" "$plan" "$new" "chore(evidence-plan): the changed screens at laptop and phone, light and dark (#$t)" || return $?
  driver_say "   ${DRIVER_OWED_WHO:-ship}: no picture binds #$t — $plan photographs $(printf '%s\n' "$routes" | paste -sd' ' -) at laptop 1440 / phone 390 x light / dark"
}
