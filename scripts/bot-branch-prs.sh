#!/usr/bin/env bash
# bot-branch-prs.sh — opens the pull request for a branch a CI job pushes.
#
#   bot-branch-prs.sh [--dry-run]
#
# A repository can forbid GitHub Actions to open pull requests, and that setting is worth
# keeping: the same one lets Actions approve them. So a job that writes a change back pushes
# its branch and stops, and this, signed in as the machine's own account, opens the request
# and puts it in the merge lane. Seen 2026-12-14: a job that lowers the trunk's recorded
# counts failed 36 runs over two days on `pr create`, and no check had tightened.
#
# coordinator.botBranches lists the branches by exact name; unset, nothing is read. Name one
# so branch-ticket.sh finds its ticket (<word>/<n>-…): the lane merges nothing without one.
# The head commit's message is the title and body. One head gets one request: an open one is
# updated by the job's next push, and a head that merged or that a person closed is done.
#
# Exit: 0 done · 1 a read or a create failed (nothing is opened on a read that failed).
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/toolkit-env.sh" || exit 1
DRY=0
case "${1:-}" in '') ;; --dry-run) DRY=1 ;; *) echo "bot-branches: unknown argument '$1'" >&2; exit 2 ;; esac
GH="${SWARM_GH:-gh}"
LANE_LABEL=$(toolkit_cfg mergeLane.label 2>/dev/null); LANE_LABEL="${LANE_LABEL:-queue:merge}"
names=$(jq -r '.coordinator.botBranches // empty | arrays | .[] | strings' "${HARNESS_CFG:-/dev/null}" 2>/dev/null)
[ -n "$names" ] || exit 0

FAILED_ANY=0
fail() { echo "bot-branches: $*"; FAILED_ANY=1; }
while IFS= read -r br; do
  if ! refs=$("$GH" api "repos/$REPO_SLUG/git/matching-refs/heads/$br" 2>/dev/null); then fail "$br could not be read"; continue; fi
  # The endpoint matches by prefix; only the exact name is this branch.
  sha=$(jq -r --arg r "refs/heads/$br" '.[] | select(.ref == $r) | .object.sha' <<<"$refs" 2>/dev/null)
  [ -n "$sha" ] || continue
  prs=$("$GH" pr list --repo "$REPO_SLUG" --head "$br" --state all --limit 30 --json number,state,headRefOid 2>/dev/null) \
    || { fail "$br's pull requests could not be read"; continue; }
  done_with=$(jq -r --arg s "$sha" '[.[] | select(.state == "OPEN" or .headRefOid == $s)] | length' <<<"$prs" 2>/dev/null)
  case "$done_with" in 0) ;; ''|*[!0-9]*) fail "$br's pull requests could not be read"; continue ;; *) continue ;; esac
  if ! files=$("$GH" api "repos/$REPO_SLUG/compare/$INTEGRATION_BRANCH...$sha" -q '.files | length' 2>/dev/null); then files=""; fi
  case "$files" in 0) continue ;; ''|*[!0-9]*) fail "$br could not be compared with $INTEGRATION_BRANCH"; continue ;; esac
  if ! msg=$("$GH" api "repos/$REPO_SLUG/git/commits/$sha" -q .message 2>/dev/null) || [ -z "$msg" ]; then fail "$br's commit could not be read"; continue; fi
  title=${msg%%$'\n'*}
  if [ "$DRY" = 1 ]; then echo "would open a pull request for $br: $title"; continue; fi
  "$GH" pr create --repo "$REPO_SLUG" --base "$INTEGRATION_BRANCH" --head "$br" --title "$title" --label "$LANE_LABEL" \
    --body "$(tail -n +2 <<<"$msg" | sed '/./,$!d')

A CI job writes this branch; nobody edits it by hand. The coordinator opened the request, because GitHub Actions may not." >/dev/null 2>&1 \
    || { fail "$br's pull request could not be opened"; continue; }
  echo "opened a pull request for $br: $title"
done <<<"$names"
exit "$FAILED_ANY"
