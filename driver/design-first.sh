#!/usr/bin/env bash
# design-first.sh — a project whose commit hook wants a change's design on the trunk before
# the change itself (gates.designFirst in harness.json) refuses a commit that stages both.
# Two builds parked on it in one day, each asking the same thing, answered the same way:
# ship the design as its own pull request first (#901). The driver does that, never a park.
#
#   gates.designFirst: {"check": "<the hook check's name>", "paths": ["<design dir>/", …]}
#
#   driver_design_first_split <ticket> <text>   0 when <text> (the step's refusal) names the
#       check and the tree holds design files the trunk lacks: they go to the trunk as a
#       docs-only pull request (auto-merge, squash), the ticket is blocked on it ("Blocked
#       until #<n> merge.", which scripts/unblock-waiting.sh reads) and its claim released.
#       A PR already on the record and still open is blocked on again, never opened twice.
#       1, changing nothing on GitHub: not this check, no setting, or a step of it failed.
#   driver_design_first_resume <ticket>   once that PR merged: the design files are dropped
#       from the tree where they match the trunk, the trunk is merged in, and the record
#       cleared. Before it merged, or with none on the record, nothing.

_driver_df_cfg() { # <key> — the setting's check, or its paths one a line
  local cfg="${HARNESS_CFG:-}"
  [ -n "$cfg" ] && [ -f "$cfg" ] || return 1
  case "$1" in
    check) jq -r '.gates.designFirst.check // empty | strings' "$cfg" 2>/dev/null ;;
    paths) jq -r '.gates.designFirst.paths // [] | .[] | strings | select(length > 0)' "$cfg" 2>/dev/null ;;
  esac
}

# _driver_df_files <tree> <trunk-ref> — design files the tree changed since it left the trunk:
# committed on the branch, staged, unstaged or new.
_driver_df_files() {
  local wt="$1" trunk="$2" base paths=()
  while IFS= read -r p; do [ -z "$p" ] || paths+=("$p"); done <<<"$(_driver_df_cfg paths)"
  [ "${#paths[@]}" -gt 0 ] || return 0
  base=$(git -C "$wt" merge-base HEAD "$trunk" 2>/dev/null) || return 0
  { git -C "$wt" diff --name-only "$base" -- "${paths[@]}" 2>/dev/null
    git -C "$wt" ls-files --others --exclude-standard -- "${paths[@]}" 2>/dev/null
  } | awk 'NF && !seen[$0]++'
}

_driver_df_block() { # <ticket> <pr>
  swarm_gh issue comment "$1" --repo "$REPO_SLUG" --body "The design-first check refused this ticket's commit until its design is on $INTEGRATION_BRANCH, so the design went to $INTEGRATION_BRANCH as its own pull request, #$2, set to merge on its own. The build goes on when it has, with $INTEGRATION_BRANCH merged in.

Blocked until #$2 merge." >/dev/null 2>&1 || true
  issue_status_set "$1" "$LBL_BLOCKED" >/dev/null 2>&1 || driver_say "   design first: #$1 could not be set $LBL_BLOCKED"
  bash "$CL" release "$1" >/dev/null 2>&1 || true
  driver_say "⏸ #$1 waits for its design PR #$2 to merge — the design-first check wants it on $INTEGRATION_BRANCH first; nothing for a person"
}

driver_design_first_split() {
  local t="$1" text="$2" check wt trunk files f idx tree sha mode blob url pr br
  check=$(_driver_df_cfg check) && [ -n "$check" ] || return 1
  printf '%s' "$text" | grep -qF -- "$check" || return 1
  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] && [ -d "$wt" ] || return 1
  pr=$(driver_state_get "$t" design_first_pr)
  if [ -n "$pr" ] && [ "$(swarm_gh api "repos/$REPO_SLUG/pulls/$pr" -q '.state' 2>/dev/null)" = open ]; then
    _driver_df_block "$t" "$pr"; return 0
  fi
  trunk="origin/$INTEGRATION_BRANCH"
  GIT_TERMINAL_PROMPT=0 driver_bounded 60 "$(printf 'git -C %q fetch -q origin %q' "$wt" "+refs/heads/$INTEGRATION_BRANCH:refs/remotes/$trunk")" >/dev/null 2>&1 || true
  files=$(_driver_df_files "$wt" "$trunk")
  if [ -z "$files" ]; then
    driver_say "   design first: $check refused, but the tree holds no design file under $(_driver_df_cfg paths | paste -sd ' ' -) — nothing to send ahead, so it parks"
    return 1
  fi
  # The design commit is the trunk plus the tree's design files, built in a scratch index:
  # the ticket's own tree and index are never touched.
  idx=$(mktemp "${TMPDIR:-/tmp}/design-first.XXXXXX") || return 1
  if ! GIT_INDEX_FILE="$idx" git -C "$wt" read-tree "$trunk" 2>/dev/null; then rm -f "$idx"; return 1; fi
  while IFS= read -r f; do
    if [ -f "$wt/$f" ]; then
      mode=100644; [ ! -x "$wt/$f" ] || mode=100755
      blob=$(git -C "$wt" hash-object -w -- "$f") \
        && GIT_INDEX_FILE="$idx" git -C "$wt" update-index --add --cacheinfo "$mode,$blob,$f" || { rm -f "$idx"; return 1; }
    else
      GIT_INDEX_FILE="$idx" git -C "$wt" update-index --force-remove -- "$f" || { rm -f "$idx"; return 1; }
    fi
  done <<<"$files"
  tree=$(GIT_INDEX_FILE="$idx" git -C "$wt" write-tree 2>/dev/null); rm -f "$idx"
  [ -n "$tree" ] && sha=$(git -C "$wt" commit-tree "$tree" -p "$trunk" -m "docs: the design for #$t, ahead of its change (design first)") || return 1
  br="${BRANCH_PREFIX}${t}-design"
  git -C "$wt" push -q -f origin "$sha:refs/heads/$br" >/dev/null 2>&1 \
    || { driver_say "   design first: the design branch $br could not be pushed — it parks"; return 1; }
  url=$(swarm_gh pr create --repo "$REPO_SLUG" --base "$INTEGRATION_BRANCH" --head "$br" \
          --title "docs: the design for #$t (design first)" \
          --body "The design files of #$t, alone: the project's design-first check ($check) refuses its change until this is on $INTEGRATION_BRANCH. #$t is blocked until this merges, then goes on.

$(printf '%s\n' "$files" | sed 's/^/- /')" 2>/dev/null) || url=""
  pr=$(printf '%s' "$url" | grep -oE '[0-9]+$')
  [ -n "$pr" ] || { driver_say "   design first: the pull request for $br could not be opened — it parks"; return 1; }
  swarm_gh pr merge "$pr" --repo "$REPO_SLUG" --squash --auto >/dev/null 2>&1 \
    || driver_say "   design first: auto-merge could not be set on #$pr"
  driver_state_set "$t" design_first_pr "$pr"
  _driver_df_block "$t" "$pr"
  return 0
}

driver_design_first_resume() {
  local t="$1" pr wt trunk f paths=()
  pr=$(driver_state_get "$t" design_first_pr); [ -n "$pr" ] || return 0
  [ "$(swarm_gh api "repos/$REPO_SLUG/pulls/$pr" -q '.merged' 2>/dev/null)" = true ] || return 0
  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] && [ -d "$wt" ] || return 0
  trunk="origin/$INTEGRATION_BRANCH"
  GIT_TERMINAL_PROMPT=0 driver_bounded 60 "$(printf 'git -C %q fetch -q origin %q' "$wt" "+refs/heads/$INTEGRATION_BRANCH:refs/remotes/$trunk")" >/dev/null 2>&1 || true
  while IFS= read -r f; do [ -z "$f" ] || paths+=("$f"); done <<<"$(_driver_df_cfg paths)"
  [ "${#paths[@]}" -gt 0 ] || paths=(.)
  # Uncommitted design files now on the trunk as they are here come back with the merge.
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$(git -C "$wt" rev-parse -q --verify "$trunk:$f" 2>/dev/null)" = "$(git -C "$wt" hash-object -- "$f" 2>/dev/null)" ] || continue
    if git -C "$wt" cat-file -e "HEAD:$f" 2>/dev/null; then
      git -C "$wt" restore -q --source=HEAD --staged --worktree -- "$f" 2>/dev/null
    else
      git -C "$wt" rm -q --cached -- "$f" >/dev/null 2>&1; rm -f "$wt/$f"
    fi
  done <<<"$( { git -C "$wt" diff --name-only HEAD -- "${paths[@]}"; git -C "$wt" ls-files --others --exclude-standard -- "${paths[@]}"; } 2>/dev/null)"
  if git -C "$wt" merge -q --no-edit "$trunk" >/dev/null 2>&1; then
    driver_say "   design first: #$pr merged — $INTEGRATION_BRANCH merged in, the build goes on without the design files"
  else
    git -C "$wt" merge --abort >/dev/null 2>&1
    driver_say "   design first: #$pr merged, and $INTEGRATION_BRANCH could not be merged in here — the step merges it"
  fi
  driver_state_set "$t" design_first_pr ""
}
