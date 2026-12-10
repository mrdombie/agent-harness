#!/usr/bin/env bash
# issue-status.sh — the one way a ticket's status label changes.
#
#   issue_status_set  <n> <status> [--also <label>]... [--drop <label>]... [--repo <slug>]
#   issue_status_mark <n> <marker> [--repo <slug>]
#   bash issue-status.sh set|mark <n> <label> [...]      (the same, as a command)
#
# `set` leaves the ticket wearing exactly one lifecycle status: it reads the labels
# fresh and, in ONE `gh issue edit`, adds <status> and removes every other status
# label it has. Steps that added theirs and removed only the one they expected left
# tickets wearing ready, claimed, in-review and partial at once, and every reader
# took whichever it met first.
#
# Markers are the status-prefixed labels that are not a lifecycle state and sit
# BESIDE one on purpose: the decision labels (labels.pmDecision, labels.pmTrack and
# any status label in labels.decision) — a question waiting on the PM, whatever
# state the work is in — and labels.batched, a child built by its batch's PR. `set`
# keeps them; `mark` adds one; whoever answers the question takes it off (--drop).
#
# labels.blocked, labels.needsHuman and labels.externalBlocked are lifecycle statuses
# that are also a person's hold: `set` keeps them beside the new status, and only an
# explicit --drop takes one off.
#
# --also adds a marker or a non-status label (the owner's hold) in the same call;
# --drop removes any label in the same call. Every other label family is untouched.
# After `set`, ISSUE_STATUS_ADDED is 1 when <status> was not already on the ticket, and
# ISSUE_STATUS_LABELS holds the labels it now wears, one a line. ISSUE_STATUS_CURRENT,
# when set, is the caller's own read of the labels this moment, and `set` reads none.
# Exit: 0 done (or nothing to do), 1 the labels could not be read or the edit failed,
# 2 a usage error (a marker given to `set`, a lifecycle status given to --also/`mark`),
# 3 the design-review gate refused the move to ready.
#
# The design-review gate (design.reviewGate.enabled in the project config, off by
# default). A ticket built on a design goes to labels.ready only when that design was
# reviewed cold. Built on a design = its body has a `Design:` / `Designs:` line naming
# an issue-comment URL or a docs/architecture/*.md path, or it wears a label listed in
# design.reviewGate.labels. Reviewed = the design itself, or a later comment on the
# same ticket as the design that says it corrects it (corrects, supersedes, wins),
# has a line `**Reviewed:** <roles> on <YYYY-MM-DD>` naming every role in
# design.reviewGate.roles (default: senior architect principal patterns) and, for
# each thing its `**Touches:**` line names, the role design.reviewGate.touches maps
# it to (default: acts-for-someone security, personal-data privacy, background
# operations). Only the move to ready from before the build is judged: a ticket that
# is already ready, claimed or in review is past it. A design that cannot be read
# refuses (exit 1). HARNESS_DESIGN_REVIEW_WAIVED=1 lets one through and says so; it
# is set in the environment by a person. Nothing in the kit sets it, and an agent
# never sets it for itself.

# Sourced into zsh (an agent's Bash tool is the operator's login shell): run the
# bash body as a command, since zsh does not split the flag list below.
if [ -z "${BASH_VERSION:-}" ]; then
  eval '_issue_status_self="${${(%):-%x}:A}"'
  issue_status_set()  { bash "$_issue_status_self" set "$@"; }
  issue_status_mark() { bash "$_issue_status_self" mark "$@"; }
  return 0
fi

issue_status_gh() {
  if declare -F gh_call >/dev/null 2>&1; then gh_call "$@"; else "${SWARM_GH:-gh}" "$@"; fi
}

issue_status_prefix() { printf '%s' "${STATUS_PREFIX:-${LBL_READY%%:*}:}"; }

issue_status_markers() {
  local p d; p=$(issue_status_prefix)
  printf '%s\n' "${LBL_PM_DECISION:-}" "${LBL_PM_TRACK:-}" "${LBL_BATCHED:-${p}batched}"
  for d in ${DECISION_LABELS:-}; do case "$d" in "$p"*) printf '%s\n' "$d" ;; esac; done
}

issue_status_is_marker() { grep -qxF -- "$1" <<<"$(issue_status_markers)"; }

# A lifecycle status: status-prefixed and not a marker.
issue_status_is_lifecycle() {
  case "$1" in "$(issue_status_prefix)"*) ! issue_status_is_marker "$1" ;; *) return 1 ;; esac
}

# A person's hold that is itself a status.
issue_status_is_hold() {
  [ -n "$1" ] && { [ "$1" = "${LBL_BLOCKED:-}" ] || [ "$1" = "${LBL_NEEDS_HUMAN:-}" ] || [ "$1" = "${LBL_EXTERNAL_BLOCKED:-}" ]; }
}

# ---- the design-review gate ---------------------------------------------------
issue_status_gate_cfg() { # <jq filter over .design.reviewGate> — empty when unset
  local f="${HARNESS_CFG:-${HARNESS_CFG_PATH:-}}"
  [ -n "$f" ] && [ -f "$f" ] || return 0
  jq -r "(.design.reviewGate // {}) | $1" "$f" 2>/dev/null
}

# What a design text still owes: prints the missing roles, one a line. <text> [<touches text>]
issue_status_review_missing() {
  local text="$1" touches_from="${2:-$1}" line roles need t role miss=""
  line=$(grep -E '^[[:space:]]*\*\*Reviewed:\*\*.* on [0-9]{4}-[0-9]{2}-[0-9]{2}' <<<"$text" | head -1 | tr 'A-Z' 'a-z')
  [ -n "$line" ] || { echo "the Reviewed: line"; return 0; }
  roles=$(issue_status_gate_cfg '(.roles // ["senior","architect","principal","patterns"]) | .[]')
  need=$(grep -E '^[[:space:]]*\*\*Touches:\*\*' <<<"$touches_from"$'\n'"$text" | tr 'A-Z' 'a-z')
  while IFS=$'\t' read -r t role; do
    [ -n "$t" ] || continue
    if grep -qF -- "$t" <<<"$need"; then roles="$roles"$'\n'"$role"; fi
  done <<<"$(issue_status_gate_cfg '(.touches // {"acts-for-someone":"security","personal-data":"privacy","background":"operations"}) | to_entries[] | "\(.key)\t\(.value)"')"
  while IFS= read -r role; do
    [ -n "$role" ] || continue
    grep -qiE -- "(^|[^a-z])$role([^a-z]|\$)" <<<"$line" || miss="$miss$role"$'\n'
  done <<<"$roles"
  printf '%s' "$miss"
}

# 0 the move to ready may go on, 3 refused, 1 a design could not be read.
issue_status_design_gate() { # <n> <repo> <current labels>
  local n="$1" repo="$2" current="$3" body refs ref l labelled=0 text miss later slug num id refused=0
  [ "$(issue_status_gate_cfg '.enabled // false')" = true ] || return 0
  body=$(issue_status_gh issue view "$n" --repo "$repo" --json body -q '.body // ""' 2>/dev/null) \
    || { echo "issue-status: could not read #$n's body, so its design could not be checked — status not changed" >&2; return 1; }
  refs=$(grep -iE '(^|[^A-Za-z])designs?:' <<<"$body" \
    | grep -oE 'https://github\.com/[^/ ]+/[^/ ]+/issues/[0-9]+#issuecomment-[0-9]+|docs/architecture/[A-Za-z0-9_./-]+\.md' | sort -u)
  for l in $(issue_status_gate_cfg '(.labels // []) | .[]'); do
    if grep -qxF -- "$l" <<<"$current"; then labelled=1; fi
  done
  if [ -z "$refs" ]; then
    [ "$labelled" = 1 ] || return 0
    if [ "${HARNESS_DESIGN_REVIEW_WAIVED:-0}" = 1 ]; then
      echo "issue-status: design review waived by a person for #$n (it names no design)" >&2; return 0
    fi
    echo "issue-status: #$n is design work (its label says so) and names no design — not moved to ready." >&2
    echo "  Add a 'Design: <comment URL or docs/architecture path>' line to its body, pointing at a design that was reviewed cold." >&2
    return 3
  fi
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    later=""
    case "$ref" in
      https://*)
        slug=$(sed -E 's#https://github\.com/([^/]+/[^/]+)/issues/.*#\1#' <<<"$ref")
        num=$(sed -E 's#.*/issues/([0-9]+)\#.*#\1#' <<<"$ref"); id="${ref##*issuecomment-}"
        text=$(issue_status_gh api "repos/$slug/issues/comments/$id" -q '.body // ""' 2>/dev/null) \
          || { echo "issue-status: could not read the design $ref — #$n not moved to ready" >&2; return 1; }
        # A later comment on the same ticket that says it corrects the design may carry the review.
        # Every page of them: gh prints one array a page, joined here.
        later=$(issue_status_gh api "repos/$slug/issues/$num/comments?per_page=100" --paginate 2>/dev/null \
          | jq -rs --arg id "$id" '
              (map(if type == "array" then . else [] end) | add // []) as $c
              | ([$c | to_entries[]
                  | select((.value.id | tostring) == $id or ((.value.html_url // "") | endswith("issuecomment-" + $id)))
                  | .key] | first) as $at
              | if $at == null then empty else
                  [$c[($at + 1):][] | (.body // "")
                   | select(test("\\*\\*Reviewed:\\*\\*"))
                   | select(test("corrects|corrected|corrections|supersedes|wins"; "i"))] | last // empty
                end' 2>/dev/null) || later="" ;;
      *)
        text=$(issue_status_gh api "repos/$repo/contents/$ref" -H 'Accept: application/vnd.github.raw' 2>/dev/null) \
          || { echo "issue-status: could not read the design $ref — #$n not moved to ready" >&2; return 1; } ;;
    esac
    miss=$(issue_status_review_missing "$text")
    if [ -n "$miss" ] && [ -n "$later" ]; then miss=$(issue_status_review_missing "$later" "$text"); fi
    [ -n "$miss" ] || continue
    refused=1
    echo "issue-status: the design $ref has not been reviewed cold — missing: $(printf '%s' "$miss" | paste -sd, - | sed 's/,/, /g')" >&2
  done <<<"$refs"
  [ "$refused" = 1 ] || return 0
  if [ "${HARNESS_DESIGN_REVIEW_WAIVED:-0}" = 1 ]; then
    echo "issue-status: design review waived by a person for #$n" >&2; return 0
  fi
  echo "  #$n is not moved to ready. Run the cold review (independent reviewers who have not seen your findings, against the code)," >&2
  echo "  correct the design, and add to it: **Reviewed:** <each reviewer> on <YYYY-MM-DD>" >&2
  return 3
}

issue_status_set() {
  ISSUE_STATUS_ADDED=0; ISSUE_STATUS_LABELS=""
  local n="${1:-}" want="${2:-}" repo="${REPO_SLUG:-}" also="" dropx="" l current
  n="${n#\#}"
  case "$n" in ''|*[!0-9]*) echo "issue-status: set needs a ticket number, got '${1:-}'" >&2; return 2 ;; esac
  issue_status_is_lifecycle "$want" \
    || { echo "issue-status: '$want' is not a lifecycle status — markers go on with mark" >&2; return 2; }
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --also) issue_status_is_lifecycle "${2:-}" \
                && { echo "issue-status: --also '$2' is a second lifecycle status" >&2; return 2; }
              also="$also${2:-}"$'\n'; shift 2 ;;
      --drop) dropx="$dropx${2:-}"$'\n'; shift 2 ;;
      --repo) repo="${2:-}"; shift 2 ;;
      *) echo "issue-status: unknown argument '$1'" >&2; return 2 ;;
    esac
  done
  [ -n "$repo" ] || { echo "issue-status: no repo (REPO_SLUG or --repo)" >&2; return 2; }
  if [ -n "${ISSUE_STATUS_CURRENT+x}" ]; then current="$ISSUE_STATUS_CURRENT"
  else
    current=$(issue_status_gh issue view "$n" --repo "$repo" --json labels -q '.labels[].name' 2>/dev/null) \
      || { echo "issue-status: could not read #$n's labels — status not changed" >&2; return 1; }
  fi

  # A ticket built on a design goes ready only once that design was reviewed cold.
  if [ "$want" = "${LBL_READY:-}" ] && ! grep -qxF -- "$want" <<<"$current" \
     && ! grep -qxF -- "${LBL_CLAIMED:-$want}" <<<"$current" && ! grep -qxF -- "${LBL_IN_REVIEW:-$want}" <<<"$current"; then
    issue_status_design_gate "$n" "$repo" "$current" || return $?
  fi

  # Flat strings, not arrays: macOS bash 3.2 errors expanding an empty array under set -u.
  local args="" add=0 rm_any=0 kept=""
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    # A person's hold stays on until a lifter --drops it.
    if issue_status_is_lifecycle "$l" && [ "$l" != "$want" ] && ! issue_status_is_hold "$l"; then
      args="$args"$'\n'"--remove-label"$'\n'"$l"; rm_any=1
    elif printf '%s' "$dropx" | grep -qxF -- "$l"; then
      args="$args"$'\n'"--remove-label"$'\n'"$l"; rm_any=1
    else
      kept="$kept$l"$'\n'
    fi
  done <<<"$current"
  printf '%s\n' "$current" | grep -qxF -- "$want" \
    || { args="$args"$'\n'"--add-label"$'\n'"$want"; add=1; ISSUE_STATUS_ADDED=1; kept="$kept$want"$'\n'; }
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    printf '%s\n' "$current" | grep -qxF -- "$l" || { args="$args"$'\n'"--add-label"$'\n'"$l"; add=1; kept="$kept$l"$'\n'; }
  done <<<"$also"
  [ "$add$rm_any" != 00 ] || { ISSUE_STATUS_LABELS="$kept"; return 0; }

  local IFS=$'\n'
  # shellcheck disable=SC2086  # $args is a newline-separated flag list, split on newlines only
  issue_status_gh issue edit "$n" --repo "$repo" ${args#$'\n'} >/dev/null 2>&1 \
    || { echo "issue-status: the edit of #$n to $want failed" >&2; return 1; }
  ISSUE_STATUS_LABELS="$kept"
}

issue_status_mark() {
  local n="${1:-}" m="${2:-}" repo="${REPO_SLUG:-}"
  n="${n#\#}"
  case "$n" in ''|*[!0-9]*) echo "issue-status: mark needs a ticket number, got '${1:-}'" >&2; return 2 ;; esac
  issue_status_is_marker "$m" \
    || { echo "issue-status: '$m' is not a marker — a lifecycle status goes on with set" >&2; return 2; }
  [ "${3:-}" = --repo ] && repo="${4:-}"
  [ -n "$repo" ] || { echo "issue-status: no repo (REPO_SLUG or --repo)" >&2; return 2; }
  issue_status_gh issue edit "$n" --repo "$repo" --add-label "$m" >/dev/null 2>&1 \
    || { echo "issue-status: could not mark #$n $m" >&2; return 1; }
}

# Run as a command. The flag stops the toolkit-env it sources from re-entering here.
if [ "${BASH_SOURCE[0]}" = "$0" ] && [ -z "${_issue_status_cmd:-}" ]; then
  _issue_status_cmd=1
  [ -n "${LBL_READY:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/toolkit-env.sh" || exit 1
  declare -F gh_call >/dev/null 2>&1 || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gh-batch.sh" 2>/dev/null || true
  cmd="${1:-}"; shift || true
  case "$cmd" in
    set)  issue_status_set "$@" ;;
    mark) issue_status_mark "$@" ;;
    *) echo "usage: issue-status.sh set <n> <status> [--also L]... [--drop L]... [--repo R] | mark <n> <marker> [--repo R]" >&2; exit 2 ;;
  esac
fi
