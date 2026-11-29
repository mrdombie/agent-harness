#!/usr/bin/env bash
# architecture.sh — a plan answers for where its change belongs before it names a file.
# A 20-area review of the origin project found one entity's table written from 73 files in
# 20 areas: each builder saw one ticket, copied the nearest pattern, and no plan was ever
# asked what already did the job or which module owned the thing it changed.
#
#   driver_architecture_check <ticket> <plan.json>   from steps/plan.sh, after the runtime design
#
# Owed, checked with no model: the project names an architecture skill and the plan is
# `planned`. Then the plan must list that skill in `skills` (the driver cross-checks the
# run log for the call) and carry `structure` with all five answers: existing, owner,
# layer, removes, guarantee. A model saying "not owed" is never asked.
#
# The project turns it on in its config; with no `architecture.skill` it is never owed:
#
#   "architecture": {
#     "skill": "<the project's skill>",
#     "mode":  "report" | "block"      report names the gap on the PR; block refuses the plan
#   }
#
# REPORT FIRST. A new blocking check is switched on alone, after it has run report-only
# and been proved (the owner, 2026-10-22).

[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/state.sh" || exit 1

_driver_architecture_cfg() { jq -r --arg k "$1" '.architecture[$k] // empty' "${HARNESS_CFG:-/dev/null}" 2>/dev/null; }

# driver_architecture_gaps <plan.json> <skill> — prints what the plan leaves unanswered, one
# clause; prints nothing when it answers for all of it.
driver_architecture_gaps() {
  local ans="$1" skill="$2" gaps="" missing
  jq -e --arg k "$skill" '(.skills // []) | index($k) != null' "$ans" >/dev/null 2>&1 \
    || gaps="it does not list the skill \`$skill\` in skills"
  missing=$(jq -r '["existing","owner","layer","removes","guarantee"]
      - ((.structure // {}) | to_entries | map(select((.value | type) == "string" and (.value | length) > 0) | .key))
      | join(", ")' "$ans" 2>/dev/null)
  [ -z "$missing" ] || gaps="${gaps:+$gaps, and }structure has no $missing"
  printf '%s' "$gaps"
}

driver_architecture_check() { # <ticket> <plan.json>
  local t="$1" ans="$2" skill mode gaps note
  skill=$(_driver_architecture_cfg skill)
  if [ -z "$skill" ] || [ "$(jq -r '.status // ""' "$ans" 2>/dev/null)" != planned ]; then
    driver_state_set "$t" architecture_note ""; return "$DRIVER_OK"
  fi
  mode=$(_driver_architecture_cfg mode); [ "$mode" = block ] || mode=report
  gaps=$(driver_architecture_gaps "$ans" "$skill")
  if [ -z "$gaps" ]; then
    driver_say "   plan: structure answered — owner: $(jq -r '.structure.owner' "$ans" | tr '\n' ' ' | cut -c1-120)"
    driver_state_set "$t" architecture_note ""
    return "$DRIVER_OK"
  fi
  note="This project keeps its structure in the skill \`$skill\`, and the plan does not answer for where the change belongs: $gaps. Owed before any file is named: what already does this (extend it, never a second way), which module owns the thing being changed, where each new piece of logic belongs, and what the change deletes."
  if [ "$mode" = block ]; then
    driver_say "✋ plan: $note"
    driver_state_set "$t" park_note "$note"
    return "$DRIVER_E_REFUSED"
  fi
  driver_say "⚠ plan: $note Report only: architecture.mode is not 'block'."
  driver_state_set "$t" architecture_note "$note"
  return "$DRIVER_OK"
}
