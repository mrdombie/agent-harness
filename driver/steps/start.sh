#!/usr/bin/env bash
# steps/start.sh — everything that happens before the AI is called at all.
#
#   driver_step_start <ticket>
#
# It asks the refusal questions first and does the expensive things afterwards,
# in that order, because a refusal must be cheap: the whole point of a gate is
# that it fires before the work.
#
# WHAT IT REFUSES, AND WHY EACH ONE IS HERE
#   closed            there is nothing to build
#   the hold label    a person owns it; an agent taking it is a slot nobody can use
#   gated             the PM flips that label, never the driver
#   another repo's    a repo:<name> label names a repo this project does not build: its
#                     files are not in this repo's worktrees. Nothing is claimed or cut
#                     (DRIVER_E_ELSEWHERE); the coordinator starts it in a clone of <name>
#   not ready         a status that is not ready is a status somebody chose
#                     (partial is the machine's: resumed from the branch a dead run
#                     left, driver.maxPartialResumes (3) times in a row, then the PM's)
#   already claimed   a peer holds it. NEVER adopt a live claim: two agents on one
#                     branch is the failure the ref-based lock exists to prevent
#   unreadable        a ticket that cannot be read is not a ticket that is fine
#
# THE CLAIM IS THE REF, taken by compare-and-swap. Exit 10 from the lock means a
# peer won, and there is nothing to retry: the answer is another ticket.
#
# THE WORKTREE is cut from a freshly fetched trunk, at a path of its own, and the
# trunk SHA it was cut at is frozen onto the record — so a required check that
# lands mid-build is known not to apply to a ticket claimed before it existed.
#
# AND IT IS PREPARED, because its own node_modules and a copy of the hook shims are
# not the whole of what a worktree needs. Measured on the 2026-09-27 trial: every
# push from a driver worktree was refused —
#
#   ✗ pre-push blocked: the prompt-template hash does not describe the prompt sources.
#       Error: Cannot find module '@/generated/prisma/client'
#
# — because the generated database client is gitignored and per-checkout, so a fresh
# worktree has none and every hook that imports it dies. The kit cannot know what a
# project generates, so the project says: `worktree.prepare` in harness.json, a list
# of commands run in the new tree. Absent is normal and skipped. PRESENT AND FAILING
# IS A REFUSAL — an unprepared tree cannot push, and discovering that at the push is
# discovering it after the whole build.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/state.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/git-actions.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/worktree-lib.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/branch-ticket.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/size-rules.sh" || exit 1

# _driver_start_clear_way <ticket> <repo> <tree> <branch> <cut> — make room for
# `worktree add` at <tree> on <branch>. 1, with DRIVER_START_WHY, when it must not.
# A swept tree leaves its branch behind, and `-b` on a branch that exists fails,
# so: prune dead registrations; move a stray dir at <tree> aside;
# free the branch from a tree nothing holds, when that tree is clean; and keep a
# branch tip the cut lacks on origin (or a local ref) before `-B` moves it.
# _driver_start_forget_built <ticket> — the branch goes back to the cut, so every
# finished step after start built on work that is no longer there: reopen them.
_driver_start_forget_built() {
  local f done
  f=$(_driver_state_file "$1"); [ -f "$f" ] || return 0
  done=$(jq -r '(.done // [])[] | select(. != "start")' "$f" 2>/dev/null)
  [ -n "$done" ] || return 0
  # shellcheck disable=SC2086 # one step name per word
  driver_state_reopen "$1" $done
  driver_say "   start: the branch's earlier steps ($(printf '%s' "$done" | paste -sd' ' -)) built on what the reset drops — they run again"
}

_driver_start_clear_way() {
  local t="$1" repo="$2" wt="$3" b="$4" cut="$5" other tip holder stamp
  DRIVER_START_WHY=""
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  git -C "$repo" worktree prune 2>/dev/null || true
  if [ -e "$wt" ] && ! grep -qxF "worktree $(wt_real "$wt")" <<<"$(git -C "$repo" worktree list --porcelain 2>/dev/null)"; then
    if mv "$wt" "$wt.aside-$stamp" 2>/dev/null; then
      driver_say "   start: $wt was there and is no worktree — moved aside to $wt.aside-$stamp"
    else
      DRIVER_START_WHY="$wt is there, is no worktree, and could not be moved aside"; return 1
    fi
  fi
  other=$(git -C "$repo" worktree list --porcelain 2>/dev/null \
    | awk -v ref="branch refs/heads/$b" '/^worktree /{w=substr($0,10)} $0==ref{print w; exit}')
  if [ -n "$other" ]; then
    if ! wt_can_see_processes; then
      DRIVER_START_WHY="$b is checked out in $other, and with no lsof here nothing can show that tree is unused"; return 1
    fi
    wt_cwds_load
    holder=$(wt_run_holder "$(wt_real "$other")") || holder=""
    [ "$holder" = "${CLAIM_RUN_ID:-}" ] && holder=""
    [ -n "$holder" ] || { holder=$(wt_occupant "$(wt_real "$other")") && holder="process $holder"; } || holder=""
    if [ -n "$holder" ]; then
      DRIVER_START_WHY="$b is checked out in $other, which $holder is using"; return 1
    fi
    if [ -n "$(git -C "$other" status --porcelain 2>/dev/null)" ]; then
      DRIVER_START_WHY="$b is checked out in $other, which nothing holds but which has uncommitted changes — left for a person"; return 1
    fi
    if ! git -C "$repo" worktree remove "$other" 2>/dev/null; then
      DRIVER_START_WHY="$b is checked out in $other, which nothing holds, and git would not remove it: $(git -C "$repo" worktree remove "$other" 2>&1 | tail -1)"; return 1
    fi
    driver_say "   start: $b was checked out in $other, clean and held by nothing — that tree was removed (its commits stay on $b)"
  fi
  tip=$(git -C "$repo" rev-parse -q --verify "refs/heads/$b" 2>/dev/null) || return 0
  git -C "$repo" merge-base --is-ancestor "$tip" "$cut" 2>/dev/null && return 0
  if [ -n "$(git -C "$repo" for-each-ref --contains "$tip" --format=x refs/remotes/origin/ 2>/dev/null)" ] \
     || grep -qxF "$tip" <<<"$(git -C "$repo" ls-remote origin "$DRIVER_KEPT_NS/$t/*" 2>/dev/null | cut -f1)"; then
    driver_say "   start: $b was left here at $(printf '%s' "$tip" | cut -c1-10), already on origin — the branch is reset to the cut"
    _driver_start_forget_built "$t"
    return 0
  fi
  if driver_keep_ref "$t" "$repo" "$tip"; then
    driver_say "   start: $b was left here at $(printf '%s' "$tip" | cut -c1-10) with commits nowhere else — kept on origin as $DRIVER_KEPT_REF before the branch is reset"
  elif git -C "$repo" update-ref "refs/driver-kept/$t/$stamp" "$tip" 2>/dev/null; then
    driver_say "   start: $b was left here at $(printf '%s' "$tip" | cut -c1-10) with commits nowhere else, and origin refused them ($DRIVER_KEPT_WHY) — kept as refs/driver-kept/$t/$stamp before the branch is reset"
  else
    DRIVER_START_WHY="$b holds commits at $(printf '%s' "$tip" | cut -c1-10) that are nowhere else and could not be kept"; return 1
  fi
  _driver_start_forget_built "$t"
}

# _driver_start_cut <ticket> <repo> <tree> <branch> <cut> — clear the way, add the
# worktree, and retry once. 1 with DRIVER_START_WHY carrying git's own words.
# _driver_start_temp_clone <repo> — 0 when the clone's real path is under a system temp root.
# DRIVER_ALLOW_TEMP_CLONE=1 is for the test fixtures, which live there by design.
_driver_start_temp_clone() {
  [ "${DRIVER_ALLOW_TEMP_CLONE:-}" != 1 ] || return 1
  local p; p=$(cd "$1" 2>/dev/null && pwd -P) || return 1
  case "$p/" in
    /tmp/*|/private/tmp/*|/var/tmp/*|/private/var/tmp/*|/var/folders/*|/private/var/folders/*) return 0 ;;
  esac
  return 1
}

_driver_start_cut() {
  local t="$1" repo="$2" wt="$3" b="$4" cut="$5" n=0 flag err
  while [ "$n" -lt 2 ]; do
    n=$((n+1))
    _driver_start_clear_way "$t" "$repo" "$wt" "$b" "$cut" || return 1
    flag=-b; git -C "$repo" show-ref --verify -q "refs/heads/$b" && flag=-B
    err=$(bash "$KIT_ROOT/scripts/worktree-sparse.sh" add "$repo" "$wt" -q "$flag" "$b" "$cut" 2>&1) && return 0
    DRIVER_START_WHY="git: $(printf '%s\n' "$err" | grep -v '^worktree-sparse: ' | tail -3 | tr '\n' ' ' | sed 's/ *$//')"
  done
  return 1
}

# _driver_start_acquire <ticket> <branch> — the claim's compare-and-swap, handed the PRs
# that close the ticket from the run's copy of it rather than a read of its own.
# Returns the lock's code (10 only for a lost race); its stderr is left in
# DRIVER_START_ACQUIRE_ERR.
_driver_start_acquire() {
  local closing ef rc
  ef=$(mktemp "${TMPDIR:-/tmp}/start-acquire.XXXXXX") || ef=/dev/null
  if closing=$(driver_ticket_view "$1" closedByPullRequestsReferences '[.closedByPullRequestsReferences[]?.number] | join(" ")' 2>/dev/null); then
    CLAIM_CLOSING_PRS="$closing" bash "$CL" acquire "$1" --branch "$2" >/dev/null 2>"$ef"; rc=$?
  else
    bash "$CL" acquire "$1" --branch "$2" >/dev/null 2>"$ef"; rc=$?
  fi
  DRIVER_START_ACQUIRE_ERR=$(cat "$ef" 2>/dev/null)
  [ "$ef" = /dev/null ] || rm -f "$ef"
  return "$rc"
}

# _driver_start_stranded <ticket> <record's branch> — the branch a dead run left on origin
# for the ticket, by the reconciler's own rule, fetched. Prints nothing when origin has
# none. 1 when origin could not be read: unread is not "none".
_driver_start_stranded() {
  local t="$1" b="$2" heads
  heads=$(git -C "$MAIN_REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 ls-remote --heads origin 2>/dev/null) || return 1
  heads=$(printf '%s\n' "$heads" | awk '{ sub("^refs/heads/", "", $2); print $2 }')
  # The record's branch is kept: only a ticket with none on the record takes origin's.
  if [ -n "$b" ]; then b=$(printf '%s\n' "$heads" | grep -xF -- "$b" | head -1)
  else b=$(printf '%s\n' "$heads" | branch_tickets | awk -F'\t' -v n="$t" '$1 == n { print $2; exit }'); fi
  [ -n "$b" ] || return 0
  git -C "$MAIN_REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch -q origin "+refs/heads/$b:refs/remotes/origin/$b" 2>/dev/null || return 1
  printf '%s' "$b"
}

driver_step_start() { # <ticket>
  local t="${1:?driver_step_start: need a ticket}"
  local meta st labels repo slug branch wt sha l hrc cw cb ow ob arc aerr
  # A start has built nothing yet: on a spent allowance it gives up in seconds and the
  # ticket goes back on the queue (DRIVER_E_UNREAD), rather than hold a builder's place
  # asleep until the reset. Only the later steps wait a spent allowance out.
  local DRIVER_BUDGET_WAITS=0
  export DRIVER_TICKET="$t"
  driver_state_init "$t"

  meta=$(driver_gh_read driver_ticket_view "$t" state,labels,title \
           '.state + "\u0001" + ([.labels[].name]|join(",")) + "\u0001" + .title' 2>/dev/null)
  if [ -z "$meta" ]; then
    driver_say "✋ start: #$t could not be read from GitHub after ${DRIVER_LOOKUP_TRIES:-3} tries. Note that a pull request resolves here too — check you were given an issue."
    driver_state_set "$t" park_note "start could not read #$t from GitHub (${DRIVER_LOOKUP_TRIES:-3} tries)"
    return "$DRIVER_E_UNREAD"
  fi
  st=$(printf '%s' "$meta" | cut -d$'\001' -f1)
  labels=$(printf '%s' "$meta" | cut -d$'\001' -f2)
  # The subject, kept on the record. The ship step titles the pull request with it,
  # and the title is what a squash merge ships as its commit message — so reading it
  # once here beats a second call later, or a title that is the number twice.
  driver_state_set "$t" title "$(printf '%s' "$meta" | cut -d$'\001' -f3)"

  if [ "$st" != "OPEN" ]; then
    # A SHIPPED TICKET IS NOT PARKED. A park here opened a draft pull request from the
    # head that had just merged and left the closed ticket ready to be picked again.
    driver_say "✋ start: #$t is $st. There is nothing to build."
    for l in "$LBL_READY" "$LBL_PARKED"; do
      case ",$labels," in *",$l,"*)
        swarm_gh issue edit "$t" --repo "$REPO_SLUG" --remove-label "$l" >/dev/null 2>&1 || true ;;
      esac
    done
    driver_state_set "$t" noop_note "is $st, so nothing is built, parked or opened"
    return "$DRIVER_E_NOOP"
  fi
  # ANOTHER REPO'S TICKET IS NEVER BUILT IN THIS ONE. A repo:<name> ticket started here
  # got a worktree of this repo, where none of its files exist: the plan and the first
  # build task were paid for before the model asked where the files were. Read off the
  # labels, before the claim and the worktree, with no model call. A run the coordinator
  # spawned in a clone of <name> reads that clone's config, so the label names its own repo.
  local elsewhere
  if elsewhere=$(driver_repo_elsewhere "$labels"); then
    if [ -n "${elsewhere#*$'\t'}" ]; then
      driver_say "✋ start: #$t is labelled for ${elsewhere%%$'\t'*}, which this repo ($(driver_repo_self)) does not build. Its run starts in the clone at ${elsewhere#*$'\t'} (the coordinator starts it there), never in a worktree of this repo. Nothing was claimed or cut."
    else
      driver_say "✋ start: #$t is labelled for ${elsewhere%%$'\t'*}, which this repo ($(driver_repo_self)) does not build, and this host has no clone of it (a directory of that name beside this repo's clone with that repo as its origin, or HARNESS_REPO_CLONES). Nothing was claimed or cut; it stays ready."
    fi
    return "$DRIVER_E_ELSEWHERE"
  fi
  case ",$labels," in
    *",$HOLD_LABEL,"*)
      driver_say "✋ start: #$t carries $HOLD_LABEL — a person owns it. An agent holding it is a slot nobody can use."
      return "$DRIVER_E_REFUSED" ;;
  esac
  # The PM's label is the hold for a question about the ticket's shape. A park on
  # one carries status:parked, which is resumable below, so it is refused here.
  case ",$labels," in
    *",$DRIVER_PM_LABEL,"*)
      driver_say "✋ start: #$t carries $DRIVER_PM_LABEL — the PM owes an answer on it. Clear the label once it is answered."
      return "$DRIVER_E_REFUSED" ;;
  esac
  case ",$labels," in
    *",$LBL_GATED,"*)
      driver_say "✋ start: #$t is $LBL_GATED. The PM flips that label, not the driver."
      return "$DRIVER_E_REFUSED" ;;
  esac
  # AND PARKED IS RESUMABLE. A park is this driver's own state — it means a run
  # stopped and left a resume brief — so refusing it here would mean the only way
  # back into a parked ticket is a person editing a label. The hold label is
  # checked above and is the thing that actually stops a resume, which is the
  # separation T2-7 is about: a park nobody has to answer carries only the status.
  # AND IN REVIEW IS OURS WHEN THE BUILD IS. A build that parked keeps its work on a
  # draft PR, marked in review, and build-ticket resumes the build on its record. Refused here, it parked back to ready and was
  # spawned again, for ever. Only that resume, with its draft on the record's branch.
  local own="" partial=0
  # PARTIAL IS THE MACHINE'S: the reconciler sets it on a dead run's branch with no PR.
  case ",$labels," in
    *",${LBL_PARTIAL:-$LBL_READY},"*) own=1; [ -z "${LBL_PARTIAL:-}" ] || partial=1 ;;
  esac
  case ",$labels," in
    *",$LBL_READY,"*|*",$LBL_CLAIMED,"*|*",$LBL_PARKED,"*) own=1 ;;
    *",$LBL_IN_REVIEW,"*)
      # A "Fix: PR #<n>" run fixes this ticket's own red pull request, which is why the ticket
      # is in review: that PR open and this ticket's makes the status ours (2026-11-28, #21540).
      if [ -n "${DRIVER_FIX_PR:-}" ]; then
        local fprs
        if ! fprs=$(driver_open_prs_for_patient "$t"); then
          driver_say "⏳ start: could not ask GitHub whether #$t's pull request #$DRIVER_FIX_PR is open, so its $LBL_IN_REVIEW cannot be read as this fix's. Left as it was for the next tick."
          return "$DRIVER_E_UNREAD"
        fi
        if printf '%s\n' "$fprs" | awk -F'\t' -v n="$DRIVER_FIX_PR" '$1 == n { f = 1 } END { exit !f }'; then
          driver_say "   start: #$t is $LBL_IN_REVIEW on its own pull request #$DRIVER_FIX_PR — this run fixes it"
          own=1
        fi
      fi
      if [ -z "$own" ] && [ "${DRIVER_UNSHIPPED_BUILD:-0}" = 1 ]; then
        local rbr rprs
        rbr=$(driver_state_get "$t" branch)
        if ! rprs=$(driver_open_prs_for_patient "$t"); then
          driver_say "⏳ start: could not ask GitHub whether #$t's own draft is open, so its $LBL_IN_REVIEW cannot be read as this build's. Left as it was for the next tick."
          return "$DRIVER_E_UNREAD"
        fi
        if [ -n "$rbr" ] && printf '%s\n' "$rprs" | awk -F'\t' -v b="$rbr" '$2 == b { f = 1 } END { exit !f }'; then
          own=1
          driver_say "   start: #$t is $LBL_IN_REVIEW on its own draft on $rbr — resuming that build"
        fi
      fi ;;
  esac
  case "$own" in
    1) : ;;
    *)
      driver_say "✋ start: #$t is not $LBL_READY (labels: ${labels:-none}). A status that is not ready is a status somebody chose."
      return "$DRIVER_E_REFUSED" ;;
  esac
  # Stranded again after every resume, with no ship between: the PM's, never a fourth run.
  if [ "$partial" = 1 ]; then
    local pmax pn
    pmax="${DRIVER_MAX_PARTIAL_RESUMES:-$(driver_opt driver.maxPartialResumes 3)}"
    case "$pmax" in ''|*[!0-9]*|0) pmax=3 ;; esac
    pn=$(driver_state_count "$t" partial_resume)
    if [ "${pn:-0}" -ge "$pmax" ]; then
      driver_say "✋ start: #$t is $LBL_PARTIAL again after $pn resumes in a row — each run ended with a branch and no pull request. Parked for the PM, not resumed again."
      driver_state_set "$t" park_cause pm
      driver_state_set "$t" park_note "Resumed from its stranded branch $pn times in a row, and every run ended with the branch and no pull request ($(driver_state_get "$t" branch)). Something ends the run before it ships: read the last run's log, then clear \`$DRIVER_PM_LABEL\`."
      return "$DRIVER_E_QUESTION"
    fi
  fi

  # A TICKET WITH AN OPEN PULL REQUEST IS NEVER BUILT TWICE. Without a tree of its own
  # on the record, everything below would cut a fresh branch from the trunk beside the
  # PR's own — duplicate work, a push the PR never sees.
  local owt prs
  owt=$(driver_state_get "$t" worktree)
  if [ -z "$owt" ] || [ ! -d "$owt" ]; then
    # Unreadable is not "none", and not a reason to park either: the ticket is left
    # ready, unclaimed, for the next tick.
    if ! prs=$(driver_open_prs_for_patient "$t"); then
      driver_say "⏳ start: could not ask GitHub whether #$t already has an open pull request, so a branch cut now might sit beside one. Left as it was for the next tick."
      return "$DRIVER_E_UNREAD"
    fi
    # OUR OWN PARKED DRAFT, ITS TREE SWEPT: the PR is on the record's branch, so the
    # tree is cut again from origin's head of it and the build resumes.
    # A "Fix:" RUN CONTINUES THE ONE OPEN PR ITS BRIEF NAMES (the coordinator's fix round,
    # scripts/rebuild.sh): that PR's branch is this run's, whichever host built it, and
    # its tree is cut from origin's head of it exactly as a swept one is. Any other open
    # PR still ends the run below.
    local rb fixpr; rb=$(driver_state_get "$t" branch)
    fixpr=$(driver_fix_brief_pr "$(driver_state_get "$t" run_brief)")
    if [ -n "$fixpr" ] && [ "$(printf '%s\n' "$prs" | grep -c .)" -eq 1 ] \
       && [ "$(printf '%s' "$prs" | cut -f1)" = "$fixpr" ]; then
      rb=$(printf '%s' "$prs" | cut -f2)
    else fixpr=""; fi
    if [ -n "$prs" ] && [ -n "$rb" ] && [ "$(printf '%s\n' "$prs" | grep -c .)" -eq 1 ] \
       && [ "$(printf '%s' "$prs" | cut -f2)" = "$rb" ] \
       && git -C "$MAIN_REPO" fetch -q origin "+refs/heads/$rb:refs/remotes/origin/$rb" 2>/dev/null; then
      local wroot; wroot=$(driver_worktree_root) || return "$DRIVER_E_REFUSED"
      owt="$wroot/${BRANCH_PREFIX}${t}-$(openssl rand -hex 3 2>/dev/null || printf '%s' $$)"
      mkdir -p "$(dirname "$owt")" 2>/dev/null || true
      if _driver_start_cut "$t" "$MAIN_REPO" "$owt" "$rb" "origin/$rb" \
         && driver_own_install "$owt" && driver_prepare_worktree "$owt"; then
        driver_state_set "$t" worktree "$owt"
        if [ -n "$fixpr" ]; then
          driver_state_set "$t" branch "$rb"
          driver_say "   start: a fix of open PR #$fixpr — #$t continues on $rb, cut from origin/$rb"
        else
          driver_say "   start: #$t's own draft PR is on $rb and its tree was gone — cut again from origin/$rb"
        fi
        prs=""
      fi
    fi
    # ONE OPEN PR IS NOT PARKED ON, AND NOT BUILT BESIDE. #12649 parked on "start will
    # not cut a second branch" with its PR right there. There is no repair route: the PR
    # merges, or the coordinator closes it and builds the ticket fresh once it cannot
    # merge (scripts/rebuild.sh). This run ends without a park (DRIVER_E_HAS_PR). Only a
    # run whose brief is the coordinator's "Fix:" of that PR continues it (above).
    # Several PRs are a person's call.
    if [ -n "$prs" ] && [ "$(printf '%s\n' "$prs" | grep -c .)" -eq 1 ]; then
      driver_say "↪ start: #$t already has an open pull request #$(printf '%s' "$prs" | cut -f1) on $(printf '%s' "$prs" | cut -f2) — it merges, or the coordinator rebuilds it fresh once it cannot merge (coordinator.rebuildAfterMin); this run builds nothing."
      return "$DRIVER_E_HAS_PR"
    fi
    if [ -n "$prs" ]; then
      driver_say "✋ start: #$t already has an open pull request — $(printf '%s\n' "$prs" | awk -F'\t' '{printf "#%s on %s ", $1, $2}')— so start will not cut a second branch. Which one is the ticket's is a person's call."
      return "$DRIVER_E_REFUSED"
    fi
  fi

  # A branch already on the record is KEPT. Naming a second one is how a resumed run
  # ends up with its commits on a branch nobody ships: the worktree, the commits and
  # the pull request are all on the first name, and everything after this line would
  # look at the second. The worktree below is guarded that way already; the branch
  # was not, and the two have to agree.
  branch=$(driver_state_get "$t" branch)
  # A PARTIAL TICKET RESUMES FROM ITS STRANDED BRANCH, never from the trunk beside it.
  # Read before the claim, so an unreadable origin leaves nothing held.
  local stranded=""
  if [ "$partial" = 1 ] && [ "${DRIVER_FRESH:-}" != 1 ] && { [ -z "$owt" ] || [ ! -d "$owt" ]; }; then
    if ! stranded=$(_driver_start_stranded "$t" "$branch"); then
      driver_say "⏳ start: could not read origin for the branch #$t's last run left, so a cut now might start over beside it. Left as it was for the next tick."
      return "$DRIVER_E_UNREAD"
    fi
    [ -z "$stranded" ] || branch="$stranded"
  fi
  if [ -z "$branch" ]; then
    # A fresh run, not a resume: what an earlier run of this ticket took from a
    # polish list and never reserved for a PR is let go, so nothing ships it unbuilt.
    bash "$KIT_ROOT/scripts/polish-list.sh" forget "$t" >/dev/null 2>&1 \
      || driver_say "   start: the polish items an earlier run of #$t took could not be let go"
    slug=$(printf '%s' "$meta" | cut -d$'\001' -f3 | tr '[:upper:]' '[:lower:]' \
           | sed -e 's/[^a-z0-9]\{1,\}/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-40)
    [ -n "$slug" ] || slug="ticket-$t"
    branch="${BRANCH_PREFIX}${t}/${slug}"
  fi

  # The claim, READ BY ITS EXIT CODE. `holds` answers "do WE own it": 0 ours, 11
  # free, 12 a peer. Treating a plain success as "somebody has it" inverts the
  # question — our own claim, taken but not yet carrying a worktree on the record,
  # then reads as a peer's. That window spans a fetch and a worktree add, so a run
  # killed inside it could never resume itself: it parked, the park added the hold
  # label and released the claim, and a person had to clear a label for a state that
  # was this run's own, while the message sent them looking for an agent that does
  # not exist.
  bash "$CL" holds "$t" >/dev/null 2>&1; hrc=$?
  case "$hrc" in
    0)  # "OURS" IS ONLY AS FINE AS THE IDENTITY BEHIND IT, AND THAT IDENTITY IS THE
        # MACHINE. The lock compares `<login>@<host>`, the same string for every agent
        # on the box, so rc 0 means "somebody here holds it" — believing it reads a
        # live peer's claim as our own, cuts a second worktree on a second branch, and
        # then rewrites the peer's branch and worktree onto their claim, which makes
        # their work invisible to every reconciler while both agents build the ticket.
        #
        # What tells the two apart is the claim's OWN record: it names the branch and
        # worktree it was taken for. Ours iff that worktree is the one on our record,
        # or — for a claim taken and then killed before the worktree existed — it
        # names no worktree and the branch is the one we would use.
        cw=$(bash "$CL" show "$t" 2>/dev/null | jq -r '.worktree // ""' 2>/dev/null)
        cb=$(bash "$CL" show "$t" 2>/dev/null | jq -r '.branch // ""' 2>/dev/null)
        ow=$(driver_state_get "$t" worktree)
        # THE BRANCH ON THE CLAIM IS NOT ENOUGH ON ITS OWN. It is derived from the ticket
        # and its title, so a sibling that acquired seconds ago and has not recorded a
        # worktree yet carries exactly the branch this run would compute — and matching
        # on that adopted it. OUR RECORD is what separates them: this run writes the
        # branch onto it one statement after acquiring, so an empty record means we never
        # acquired, whatever the claim says.
        ob=$(driver_state_get "$t" branch)
        if { [ -n "$cw" ] && [ "$cw" = "$ow" ]; } \
        || { [ -z "$cw" ] && [ -n "$ob" ] && [ "$cb" = "$ob" ]; }; then
          driver_say "   start: #$t is already ours — resuming"
        elif driver_claim_dead_here "$t" && bash "$CL" release "$t" --force >/dev/null 2>&1 \
             && _driver_start_acquire "$t" "$branch"; then
          driver_say "   start: the claim on #$t was a dead run's on this host — released and taken"
        else
          driver_say "✋ start: another run on this host holds the claim on #$t (its branch is ${cb:-unnamed}, its worktree ${cw:-none}, and ours is ${ow:-none}). The lock's identity is this machine, not this run, so a match there is not ownership."
          driver_state_set "$t" park_note "another run on this host holds the claim on #$t (branch ${cb:-unnamed}, worktree ${cw:-none})"
          return "$DRIVER_E_BUSY"
        fi ;;
    12) driver_say "✋ start: a peer holds the claim on #$t. Never adopt a live claim — two agents on one branch is what the ref exists to stop."
        driver_state_set "$t" park_note "a peer on another machine holds the claim on #$t"
        return "$DRIVER_E_BUSY" ;;
    *)  # Free, as far as the cache can see. `acquire` is the compare-and-swap that
        # settles it: exit 10 means a peer won between the two calls; any other failure
        # is the push itself (a corrupt clone, a dead remote) and blames no peer.
        _driver_start_acquire "$t" "$branch"; arc=$?
        if [ "$arc" = 10 ]; then
          driver_say "✋ start: a peer took the claim on #$t first. Never adopt a live claim — two agents on one branch is what the ref exists to stop."
          driver_state_set "$t" park_note "a peer took the claim on #$t first"
          return "$DRIVER_E_BUSY"
        elif [ "$arc" != 0 ]; then
          aerr=$(printf '%s\n' "$DRIVER_START_ACQUIRE_ERR" | sed '/^[[:space:]]*$/d')
          l=$(printf '%s\n' "$aerr" | head -1); [ -n "$l" ] || l="claim-lock exit $arc"
          driver_state_set "$t" machine_fault "cannot claim: $l"
          driver_say "✋ start: machine fault: cannot claim: $l (claim-lock exit $arc on #$t). Nothing was claimed or cut."
          driver_state_set "$t" park_note "machine fault, nothing to answer: the claim push for #$t failed (exit $arc): $(printf '%s' "$aerr" | tr '\n' ' ' | cut -c1-600)"
          return "$DRIVER_E_MACHINE"
        fi ;;
  esac
  driver_state_set "$t" branch "$branch"

  # The worktree. A resumed run keeps the one it already has: cutting a second is
  # how a run ends up with its commits in a tree nobody ships.
  wt=$(driver_state_get "$t" worktree)
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    driver_say "   start: resuming in the worktree it already has ($wt)"
    if ! driver_ensure_hooks "$MAIN_REPO" "$wt"; then
      driver_state_set "$t" park_note "git hooks could not be set up in $wt (this machine, not the ticket)"
      return "$DRIVER_E_BUSY"
    fi
  else
    repo="$MAIN_REPO"
    # A RESTART WIPES A TEMP AREA: a tree cut from a clone there loses its repository with it.
    if _driver_start_temp_clone "$repo"; then
      driver_say "✋ start: $repo is in a temp area a restart wipes, and the worktree cut from it would be orphaned with it. Run the build from the project's own clone."
      driver_state_set "$t" park_note "the build was started from a clone in a temp area ($repo); nothing was cut. Start it from the project's own clone."
      return "$DRIVER_E_REFUSED"
    fi
    git -C "$repo" fetch -q origin "$INTEGRATION_BRANCH" 2>/dev/null || true
    sha=$(git -C "$repo" rev-parse --verify "origin/$INTEGRATION_BRANCH" 2>/dev/null) \
      || sha=$(git -C "$repo" rev-parse --verify "$INTEGRATION_BRANCH" 2>/dev/null)
    if [ -z "$sha" ]; then
      driver_say "✋ start: no $INTEGRATION_BRANCH in $repo to cut from."
      return "$DRIVER_E_REFUSED"
    fi
    # A build starts from the trunk. Work kept on refs/stale/ (a park's refused push,
    # an old PR head a rebuild closed) is reference only and never restored.
    local cut="$sha"
    [ -z "$stranded" ] || cut="origin/$stranded"
    [ "${DRIVER_FRESH:-}" != 1 ] || driver_say "   start: a rebuild — #$t starts from $INTEGRATION_BRANCH"
    # UNDER THE PROJECT'S OWN WORKTREE ROOT, not $TMPDIR. On macOS $TMPDIR is a
    # /var/folders directory the system prunes, and between the build and the push
    # the tree is the only copy of the work — the 2026-09-28 trial ended with 9
    # commits in one of them.
    # A refusing resolver returns 1 inside $( ), which an assignment would swallow
    # and leave a path of "/<ticket>"; check it, and let its own reason stand.
    local wt_root
    wt_root=$(driver_worktree_root) || {
      driver_say "✋ start: no worktree root — the reason is printed above."
      return "$DRIVER_E_REFUSED"
    }
    wt="$wt_root/${BRANCH_PREFIX}${t}-$(openssl rand -hex 3 2>/dev/null || printf '%s' $$)"
    mkdir -p "$(dirname "$wt")" 2>/dev/null || true
    # A fresh branch has reworded and removed no tests: the ledger starts empty.
    [ -n "$stranded" ] || { mkdir -p "$(driver_state_dir "$t")/steps" && : > "$(driver_state_dir "$t")/steps/replaced.jsonl"; }
    if ! _driver_start_cut "$t" "$repo" "$wt" "$branch" "$cut"; then
      driver_say "✋ start: could not create a worktree at $wt on $branch — $DRIVER_START_WHY"
      driver_state_set "$t" park_note "start could not create a worktree at $wt on $branch — $DRIVER_START_WHY"
      return "$DRIVER_E_REFUSED"
    fi
    # The tree's own install, never a link to a shared one (builder-install.sh): a clone
    # of the stored install for its lockfile, else an install. A repo with no package.json
    # has nothing to install, and the installer says so and exits 0.
    if ! driver_own_install "$wt"; then
      driver_say "✋ start: could not give $wt its own install."
      driver_state_set "$t" worktree "$wt"
      driver_state_set "$t" park_note "$wt could not be given its own install (this machine, not the ticket)"
      return "$DRIVER_E_REFUSED"
    fi
    if ! driver_ensure_hooks "$repo" "$wt"; then
      driver_state_set "$t" worktree "$wt"
      driver_state_set "$t" park_note "git hooks could not be set up in $wt (this machine, not the ticket)"
      return "$DRIVER_E_BUSY"
    fi
    if ! driver_prepare_worktree "$wt"; then
      driver_state_set "$t" worktree "$wt"
      driver_state_set "$t" park_note "$DRIVER_PREPARE_WHY"
      return "$DRIVER_E_REFUSED"
    fi
    driver_state_set "$t" worktree "$wt"
    driver_state_set "$t" claimed_at_sha "$sha"
    if [ -n "$stranded" ]; then
      driver_say "   start: #$t is $LBL_PARTIAL — resumed from the branch its last run left, worktree at $wt on $branch (cut at origin/$stranded)"
    else
      driver_say "   start: #$t claimed, worktree at $wt on $branch (cut at $(printf '%s' "$sha" | cut -c1-8))"
    fi
  fi
  [ "$partial" != 1 ] || driver_state_bump "$t" partial_resume

  # The run's id and log on the claim: claim-lock notes runs/<run>.worktrees only for a
  # claim tagged with this run, and that note is how the spawner's post-exit stop finds
  # this worktree's dev servers and build caches.
  bash "$CL" update "$t" worktree="$wt" branch="$branch" \
    ${CLAIM_RUN_ID:+run_id="$CLAIM_RUN_ID"} ${CLAIM_RUN_LOG:+run_log="$CLAIM_RUN_LOG"} >/dev/null 2>&1 || true
  # Every other status comes off: a resumed park that kept status:parked read as
  # stopped, and a kept status:in-review as waiting, while an agent built it.
  # The labels start read are the ones the status is set from: nothing between wrote any.
  local cur
  if cur=$(driver_ticket_view "$t" labels '.labels[].name' 2>/dev/null); then
    ISSUE_STATUS_CURRENT="$cur" issue_status_set "$t" "$LBL_CLAIMED" >/dev/null 2>&1 \
      && driver_ticket_snap_labels "$t" "$ISSUE_STATUS_LABELS"
  else
    issue_status_set "$t" "$LBL_CLAIMED" >/dev/null 2>&1 || true
  fi
  return "$DRIVER_OK"
}
