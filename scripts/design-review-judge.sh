#!/usr/bin/env bash
# design-review-judge.sh — was the design a ticket is built on reviewed cold?
# The ONE implementation of that judgement. Two callers:
#
#   scripts/issue-status.sh set <n> <ready>     sources this and refuses the move (exit 3)
#   .github/workflows/ready-review.yml          runs `enforce` on every `issues: labeled`
#                                               event, for the routes issue-status.sh and
#                                               the write-time hook never see: a label
#                                               built from a variable, `gh issue create
#                                               --label`, an --input body, the web page,
#                                               an MCP tool
#
#   . design-review-judge.sh
#   design_review_judge <n> <repo> <current labels, one a line>
#       0 nothing owed (gate off, no design named, or reviewed), 3 not reviewed (says
#       what is missing on stderr), 1 a design could not be read
#
#   bash design-review-judge.sh enforce <n> --repo <slug> --label <label added>
#        --sender <login> [--dry-run]
#       When <label added> is labels.ready, the gate is on and the judgement is 3:
#       takes ready off, puts back the status the ticket had (the last status label
#       the same sender took off; when that was claimed or in review the ticket was
#       already past the gate and nothing is done; when there is none, labels.gated),
#       and posts one comment saying what is missing. A sender listed in
#       design.reviewGate.handLogins may add ready by hand. It acts only while the
#       ticket still wears ready, so a re-run does nothing, and its own label writes
#       cannot bring it back round: removing a label is not a `labeled` event, and the
#       label it adds is never the ready one. No model calls.
#       Exit 0 done or nothing to do, 1 something could not be read or written.
#
# What reviewed means, and the config keys, are in issue-status.sh's header.
# The project config is HARNESS_CFG, else HARNESS_CFG_PATH.

design_review_gh() {
  if declare -F gh_call >/dev/null 2>&1; then gh_call "$@"; else "${SWARM_GH:-gh}" "$@"; fi
}

design_review_cfg() { # <jq filter over .design.reviewGate> — empty when unset
  local f="${HARNESS_CFG:-${HARNESS_CFG_PATH:-}}"
  [ -n "$f" ] && [ -f "$f" ] || return 0
  jq -r "(.design.reviewGate // {}) | $1" "$f" 2>/dev/null
}

# What a design text still owes: prints the missing roles, one a line. <text> [<touches text>]
design_review_missing() {
  local text="$1" touches_from="${2:-$1}" line roles need t role miss=""
  line=$(grep -E '^[[:space:]]*\*\*Reviewed:\*\*.* on [0-9]{4}-[0-9]{2}-[0-9]{2}' <<<"$text" | head -1 | tr 'A-Z' 'a-z')
  [ -n "$line" ] || { echo "the Reviewed: line"; return 0; }
  roles=$(design_review_cfg '(.roles // ["senior","architect","principal","patterns"]) | .[]')
  need=$(grep -E '^[[:space:]]*\*\*Touches:\*\*' <<<"$touches_from"$'\n'"$text" | tr 'A-Z' 'a-z')
  while IFS=$'\t' read -r t role; do
    [ -n "$t" ] || continue
    if grep -qF -- "$t" <<<"$need"; then roles="$roles"$'\n'"$role"; fi
  done <<<"$(design_review_cfg '(.touches // {"acts-for-someone":"security","personal-data":"privacy","background":"operations"}) | to_entries[] | "\(.key)\t\(.value)"')"
  while IFS= read -r role; do
    [ -n "$role" ] || continue
    grep -qiE -- "(^|[^a-z])$role([^a-z]|\$)" <<<"$line" || miss="$miss$role"$'\n'
  done <<<"$roles"
  printf '%s' "$miss"
}

# 0 the move to ready may go on, 3 refused, 1 a design could not be read.
design_review_judge() { # <n> <repo> <current labels>
  local n="$1" repo="$2" current="$3" body refs ref l labelled=0 text miss later slug num id refused=0
  [ "$(design_review_cfg '.enabled // false')" = true ] || return 0
  body=$(design_review_gh issue view "$n" --repo "$repo" --json body -q '.body // ""' 2>/dev/null) \
    || { echo "design-review: could not read #$n's body, so its design could not be checked — status not changed" >&2; return 1; }
  refs=$(grep -iE '(^|[^A-Za-z])designs?:' <<<"$body" \
    | grep -oE 'https://github\.com/[^/ ]+/[^/ ]+/issues/[0-9]+#issuecomment-[0-9]+|docs/architecture/[A-Za-z0-9_./-]+\.md' | sort -u)
  for l in $(design_review_cfg '(.labels // []) | .[]'); do
    if grep -qxF -- "$l" <<<"$current"; then labelled=1; fi
  done
  if [ -z "$refs" ]; then
    [ "$labelled" = 1 ] || return 0
    if [ "${HARNESS_DESIGN_REVIEW_WAIVED:-0}" = 1 ]; then
      echo "design-review: design review waived by a person for #$n (it names no design)" >&2; return 0
    fi
    echo "design-review: #$n is design work (its label says so) and names no design — not moved to ready." >&2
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
        text=$(design_review_gh api "repos/$slug/issues/comments/$id" -q '.body // ""' 2>/dev/null) \
          || { echo "design-review: could not read the design $ref — #$n not moved to ready" >&2; return 1; }
        # A later comment on the same ticket that says it corrects the design may carry the review.
        # Every page of them: gh prints one array a page, joined here.
        later=$(design_review_gh api "repos/$slug/issues/$num/comments?per_page=100" --paginate 2>/dev/null \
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
        text=$(design_review_gh api "repos/$repo/contents/$ref" -H 'Accept: application/vnd.github.raw' 2>/dev/null) \
          || { echo "design-review: could not read the design $ref — #$n not moved to ready" >&2; return 1; } ;;
    esac
    miss=$(design_review_missing "$text")
    if [ -n "$miss" ] && [ -n "$later" ]; then miss=$(design_review_missing "$later" "$text"); fi
    [ -n "$miss" ] || continue
    refused=1
    echo "design-review: the design $ref has not been reviewed cold — missing: $(printf '%s' "$miss" | paste -sd, - | sed 's/,/, /g')" >&2
  done <<<"$refs"
  [ "$refused" = 1 ] || return 0
  if [ "${HARNESS_DESIGN_REVIEW_WAIVED:-0}" = 1 ]; then
    echo "design-review: design review waived by a person for #$n" >&2; return 0
  fi
  echo "  #$n is not moved to ready. Run the cold review (independent reviewers who have not seen your findings, against the code)," >&2
  echo "  correct the design, and add to it: **Reviewed:** <each reviewer> on <YYYY-MM-DD>" >&2
  return 3
}


design_review_base_cfg() { # <jq filter over the whole config> — empty when unset
  local f="${HARNESS_CFG:-${HARNESS_CFG_PATH:-}}"
  [ -n "$f" ] && [ -f "$f" ] || return 0
  jq -r "$1" "$f" 2>/dev/null
}

design_review_enforce() {
  local n="${1:-}" repo="" label="" sender="" dry=0 ready gated prefix current why rc prev claimed inreview back body
  n="${n#\#}"; shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --label) label="${2:-}"; shift 2 ;;
      --sender) sender="${2:-}"; shift 2 ;;
      --dry-run) dry=1; shift ;;
      *) echo "design-review: unknown argument '$1'" >&2; return 1 ;;
    esac
  done
  case "$n" in ''|*[!0-9]*) echo "design-review: enforce needs a ticket number" >&2; return 1 ;; esac
  [ -n "$repo" ] || { echo "design-review: enforce needs --repo" >&2; return 1; }
  [ "$(design_review_cfg '.enabled // false')" = true ] || { echo "design-review: the gate is off in this project — nothing to do"; return 0; }
  ready=$(design_review_base_cfg '.labels.ready // ""'); gated=$(design_review_base_cfg '.labels.gated // ""')
  claimed=$(design_review_base_cfg '.labels.claimed // ""'); inreview=$(design_review_base_cfg '.labels.inReview // ""')
  [ -n "$ready" ] || { echo "design-review: the project names no ready label — nothing to do"; return 0; }
  [ "$label" = "$ready" ] || { echo "design-review: '$label' is not the ready label — nothing to do"; return 0; }
  local hands; hands=$(design_review_cfg '(.handLogins // []) | .[]')
  if [ -n "$sender" ] && grep -qxF -- "$sender" <<<"$hands"; then
    echo "design-review: $sender may add ready by hand — nothing to do"; return 0
  fi
  current=$(design_review_gh issue view "$n" --repo "$repo" --json labels -q '.labels[].name' 2>/dev/null) \
    || { echo "design-review: could not read #$n's labels" >&2; return 1; }
  # Acts only while the ticket still wears ready: a second run finds nothing to do.
  grep -qxF -- "$ready" <<<"$current" || { echo "design-review: #$n no longer wears $ready — nothing to do"; return 0; }

  # The status it had: the last status label this sender took off.
  prefix="${ready%%:*}:"
  prev=$(design_review_gh api "repos/$repo/issues/$n/events?per_page=100" --paginate 2>/dev/null \
    | jq -rs --arg p "$prefix" --arg who "$sender" --arg ready "$ready" '
        [ (map(if type == "array" then . else [] end) | add // [])[]
          | select(.event == "unlabeled" and ((.label.name // "") | startswith($p)) and .label.name != $ready)
          | select($who == "" or (.actor.login // "") == $who) | .label.name ] | last // empty' 2>/dev/null) || prev=""
  if [ -n "$prev" ] && { [ "$prev" = "$claimed" ] || [ "$prev" = "$inreview" ]; }; then
    echo "design-review: #$n came back to $ready from $prev — it was already past the gate"; return 0
  fi

  why=$(HARNESS_DESIGN_REVIEW_WAIVED=0 design_review_judge "$n" "$repo" "$current" 2>&1); rc=$?
  case "$rc" in
    0) echo "design-review: #$n's design was reviewed, or it names none — $ready stays"; return 0 ;;
    3) ;;
    *) printf '%s\n' "$why" >&2; return 1 ;;
  esac
  back="${prev:-$gated}"
  body=$(printf '<!-- ready-review -->\n**Not ready: the design this ticket is built on has not been reviewed cold.**\n\n```\n%s\n```\n\n`%s` came off and `%s` went on. When the design carries its review line, move the ticket with `scripts/issue-status.sh set %s %s`: that is the one way a ticket goes ready, and it checks the same thing before it changes anything.\n' \
    "$why" "$ready" "${back:-no status}" "$n" "$ready")
  if [ "$dry" = 1 ]; then
    echo "design-review: DRY RUN — would take $ready off #$n, put ${back:-nothing} on, and comment:"; printf '%s\n' "$body"; return 0
  fi
  if [ -n "$back" ]; then
    # Through the one way a status changes: it takes ready off in the same edit.
    : "${LBL_READY:=$ready}" "${LBL_CLAIMED:=$claimed}" "${LBL_IN_REVIEW:=$inreview}"
    : "${LBL_PM_DECISION:=$(design_review_base_cfg '.labels.pmDecision // ""')}" "${LBL_PM_TRACK:=$(design_review_base_cfg '.labels.pmTrack // ""')}"
    : "${LBL_BLOCKED:=$(design_review_base_cfg '.labels.blocked // ""')}" "${LBL_NEEDS_HUMAN:=$(design_review_base_cfg '.labels.needsHuman // ""')}"
    : "${LBL_EXTERNAL_BLOCKED:=$(design_review_base_cfg '.labels.externalBlocked // ""')}"
    : "${DECISION_LABELS:=$(design_review_base_cfg '(.labels.decision // []) | join(" ")')}"
    [ -n "$(design_review_base_cfg '.labels.batched // ""')" ] && : "${LBL_BATCHED:=$(design_review_base_cfg '.labels.batched')}"
    declare -F issue_status_set >/dev/null 2>&1 || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/issue-status.sh"
    ISSUE_STATUS_CURRENT="$current" issue_status_set "$n" "$back" --repo "$repo" \
      || { echo "design-review: could not take $ready off #$n" >&2; return 1; }
  else
    design_review_gh issue edit "$n" --repo "$repo" --remove-label "$ready" >/dev/null 2>&1 \
      || { echo "design-review: could not take $ready off #$n" >&2; return 1; }
  fi
  design_review_gh issue comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 \
    || { echo "design-review: $ready came off #$n but the comment could not be posted" >&2; return 1; }
  echo "design-review: took $ready off #$n, put ${back:-nothing} on, and said why"
}

# Run as a command. The flag stops the issue-status.sh it sources from re-entering here.
if [ "${BASH_SOURCE[0]}" = "$0" ] && [ -z "${_design_review_cmd:-}" ]; then
  _design_review_cmd=1
  set -uo pipefail
  cmd="${1:-}"; shift || true
  case "$cmd" in
    enforce) design_review_enforce "$@" ;;
    *) echo "usage: design-review-judge.sh enforce <n> --repo <slug> --label <label added> --sender <login> [--dry-run]" >&2; exit 2 ;;
  esac
fi
