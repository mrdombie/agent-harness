#!/usr/bin/env bash
# steps/park.sh — the refusal path, reachable from every step.
#
#   driver_park <ticket> <reason> [the question, answerable in a line]
#
# Parking has one job: leave the work recoverable by somebody who is not this
# process. The order is the whole design and it is not arbitrary:
#
#   1. PUSH. An unpushed branch is the only thing a park can actually lose. The
#      worktree may be swept the moment this returns; the branch is the handover.
#      Uncommitted work is committed first — half-finished and pushed beats
#      finished-looking and gone.
#   2. A DRAFT PULL REQUEST. This is what makes the work visible: a ticket with an
#      open PR is classified in-review and never released back to ready, so no
#      fresh agent rebuilds what is already built.
#      One already open loses auto-merge and goes back to draft (driver-draft.sh),
#      except the ready pull request a fix round was started on: that one is left as it was.
#   3. THE RESUME BRIEF, as an issue comment: built · stopped at · needs · resume.
#      "Needs" is phrased so a yes/no or a pick answers it, because a question
#      that needs an essay is a question nobody answers.
#   4. THE LABEL, so a person can see it on the board.
#   5. RELEASE THE CLAIM — LAST. A ref dropped before the rest is a ticket a peer
#      can claim in the middle of this, against a branch that is not yet pushed.
#
# It always parks. There is no failure path out of a park: a park that refused
# would leave the claim held and the work invisible, which is the state it exists
# to prevent.
#
# THE COMMIT'S OWN EXIT CODE IS READ, AND THE TYPE IS A PROJECT FACT. It committed
# `wip(#<n>): parked — …` with `|| true` and then reported on the PUSH. Measured on
# the 2026-09-27 trial:
#
#   ✖ type must be one of [feat, fix, refactor, chore, docs, test, perf, style,
#     revert, ci, build] [type-enum]
#   husky - commit-msg script failed (code 1)
#
# `wip` is not in that project's enum, the `|| true` swallowed it, the push then had
# nothing new to push, and the brief told the reader the work was "only in
# /var/folders/…". A park exists so nothing is lost; that one lost the work and
# misnamed the cause. The type comes from harness.json (`commit.parkType`, default
# `chore` — the one type in every conventional-commits enum), and a commit that
# fails is reported as a commit that failed, with the hook's own output.
#
# AND WHAT IT STAGED IS NAMED. `git add -A -- .` swept an unrelated file of the
# operator's into the parked commit. Staging less would lose a new file the build
# had just written, which is the one thing this function exists to prevent — so it
# still stages everything and puts the list in the brief, where a stray file is
# visible to the person reading it.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/state.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/git-actions.sh" || exit 1

driver_park() { # <ticket> <reason> [question] [cause: person|pm|driver]
  local t="${1:?driver_park: need a ticket}" reason="${2:-a refusal}" question="${3:-}"
  # WHOSE PARK IT IS. `person` means a question only somebody can answer; `driver`
  # means this kit, a gate or the project's own config stopped — and a person has
  # nothing to decide. The default is `person` so a caller that says nothing gets
  # the cautious label rather than the quiet one. `pm` is a question about the
  # ticket's shape — which repo, how it splits, the order, the acceptance wording —
  # which the PM answers and clears; the owner's hold stays for his own calls.
  local cause="${4:-person}"
  # `hold` is a person's hold label put on mid-run: the question is "<label> put on by <who> at <when>".
  case "$cause" in person|pm|driver|hold) : ;; *) cause=person ;; esac
  # OFF UNTIL THE RELEASE, the design critic is nobody's question (#12704 parked on one).
  if [ "$cause" = person ] && release_critic_paused "$(driver_critic_labels "$t")" && printf '%s %s' "$reason" "$question" | grep -qi 'critic'; then
    cause=driver; driver_say "   park: $RELEASE_CRITIC_OFF — a question about it goes to nobody"
  fi
  local oq="${DRIVER_OWNER_QUESTION:-$KIT_ROOT/scripts/owner-question.sh}"
  local wt branch done_list pushed=0 staged="" ctype cout crc=0 commit_note="" bundle_note="" push_note="" merge_note="" park_ref="" keep_note="" host
  # A FIX ROUND'S PARK NEVER CHANGES A PULL REQUEST THAT WAS READY WHEN THE ROUND BEGAN
  # (maktura#22096). The draft-and-disarm below is for a run's own unfinished PR. A fix
  # round works on one already built, reviewed and armed: on 2026-12-01 a round with
  # nothing to fix parked, and the park put #22093 back to draft with auto-merge off,
  # twice. So that PR is not drafted and not disarmed; and since it can still land by
  # itself, the park pushes nothing of the round onto it either: commits it lacks stay
  # in the tree, in the bundle and on the kept ref. fix_pr_was is build-ticket's record.
  local fixready="" fix_same="" left_note="" fhere fthere
  case "$(driver_state_get "$t" fix_pr_was 2>/dev/null)" in "ready "*[0-9]) fixready=$(driver_state_get "$t" fix_pr_was); fixready=${fixready#ready } ;; esac
  export DRIVER_TICKET="$t"
  wt=$(driver_state_get "$t" worktree)
  branch=$(driver_state_get "$t" branch)
  done_list=$(driver_state_get "$t" 'done|join(" · ")')
  host=$(hostname -s 2>/dev/null || hostname 2>/dev/null)

  if [ -n "$wt" ] && [ -d "$wt" ] && [ -n "$branch" ]; then
    driver_say "   park: $(bash "$KIT_ROOT/scripts/worktree-cache.sh" clean "$wt" 2>&1 | tail -1)"
    # A MERGE IN PROGRESS IS NEVER COMMITTED. `add -A` and a commit would conclude it
    # with its conflict markers in, and the next pass, seeing no merge and the trunk
    # already an ancestor, would read it as resolved. It is left as it is, unfinished,
    # for the next pass to resume.
    if [ -f "$(git -C "$wt" rev-parse --git-path MERGE_HEAD 2>/dev/null)" ] \
       || [ -n "$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null)" ]; then
      merge_note="a merge of the integration branch is in progress in $wt and was left unfinished — not staged, not committed, so no conflict marker reached a commit. The next pass resumes it."
      driver_say "   park: $merge_note"
    elif [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
      staged=$(git -C "$wt" status --porcelain 2>/dev/null | sed 's/^...//' | tr '\n' ' ')
      git -C "$wt" add -A $(bash "$KIT_ROOT/scripts/worktree-sparse.sh" add-flag "$wt") -- . >/dev/null 2>&1
      ctype=$(driver_opt commit.parkType chore)
      cout=$(git -C "$wt" commit -m "$ctype(#$t): parked — $reason" 2>&1); crc=$?
      if [ "$crc" -ne 0 ]; then
        # NOT swallowed. The staged work is still only in this worktree, and the
        # worktree may be swept the moment this returns — so the reason the commit
        # was refused is the single most useful thing the brief can carry.
        commit_note="the parked work could NOT be committed ($ctype(#$t): …) — $(printf '%s' "$cout" | tr '\n' ' ' | cut -c1-300)"
        driver_say "   park: $commit_note"
      else
        driver_say "   park: committed as $ctype(#$t), staging $staged"
      fi
    fi
    # An earlier run's commits on origin's copy of the branch refuse the push below
    # ("fetch first"), so they are merged in first, as ship does. A conflict leaves
    # the tree as it was: the push is refused and the bundle keeps the work.
    if [ -z "$merge_note" ] \
       && ! driver_take_origin "$t" "$wt" "$branch" "origin/$INTEGRATION_BRANCH"; then
      driver_say "   park: origin's $branch has an earlier run's commits that conflict in $DRIVER_TAKE_WHY — not merged"
    fi
    if [ "$(driver_state_get "$t" park_split)" = 1 ]; then
      # SPLIT NEEDED: the branch is over the size cap, so it is neither pushed nor opened
      # as a pull request. The work is kept on a refs/stale/ ref and in a bundle.
      driver_state_set "$t" park_split ""
      push_note="This change was NOT pushed: it is over driver.split.maxFiles, so it is split instead. The work is committed in $wt and kept on a refs/stale/ ref for reference."
      driver_say "   park: split needed — the branch is not pushed and no pull request is opened"
      bundle_note=$(_driver_park_bundle "$t" "$wt" "$branch")
      [ -z "$bundle_note" ] || driver_say "   park: $bundle_note"
      _driver_park_keep "$t" "$wt" "$branch"
    elif [ -n "$fixready" ]; then
      fhere=$(git -C "$wt" rev-parse -q --verify "refs/heads/$branch" 2>/dev/null)
      fthere=$(GIT_TERMINAL_PROMPT=0 git -C "$wt" ls-remote origin "refs/heads/$branch" 2>/dev/null | awk 'NR == 1 { print $1 }')
      if [ -n "$fhere" ] && [ "$fhere" = "$fthere" ]; then
        fix_same=1
        push_note="Nothing was pushed: this fix round holds no commit that pull request #$fixready lacks."
        driver_say "   park: a fix round of PR #$fixready, ready when the round began — the round holds nothing it lacks, so nothing is pushed"
      else
        push_note="This fix round's commits were NOT pushed to \`$branch\`: pull request #$fixready was ready when the round began, and a park never changes a ready pull request. They are committed in $wt."
        driver_say "   park: a fix round of PR #$fixready, ready when the round began — its commits are not pushed onto it"
        bundle_note=$(_driver_park_bundle "$t" "$wt" "$branch")
        [ -z "$bundle_note" ] || driver_say "   park: $bundle_note"
        _driver_park_keep "$t" "$wt" "$branch"
      fi
    elif driver_push "$t" "$wt" "$branch" park; then
      pushed=1
    else
      driver_say "   park: the branch could not be pushed — say so rather than reporting a handover that does not exist: $DRIVER_PUSH_WHY"
      # AND THEN MAKE IT DURABLE ANYWAY. A push is what a park normally hands over
      # with, and a project's own pre-push can refuse one — on 2026-09-28 the UI
      # attestation gate did, and 9 commits stayed inside a worktree under
      # /var/folders that the system prunes. A bundle is a single file holding those
      # commits, restorable with `git fetch <file> <branch>`, and it costs a second.
      bundle_note=$(_driver_park_bundle "$t" "$wt" "$branch")
      [ -z "$bundle_note" ] || driver_say "   park: $bundle_note"
      _driver_park_keep "$t" "$wt" "$branch"
    fi
  fi

  if [ "$pushed" -eq 1 ]; then
    swarm_gh pr create --repo "$REPO_SLUG" --draft \
      --base "$INTEGRATION_BRANCH" --head "$branch" \
      --title "#$t: parked — $reason" \
      --body "Parked mid-run. See the resume brief on #$t.

$([ "$(driver_state_get "$t" polish_self)" = 1 ] && printf Refs || printf Closes) ${ISSUE_REF:-}#$t" >/dev/null 2>&1 || true
  fi

  # A PARKED RUN'S PULL REQUEST NEVER LANDS BY ITSELF. An earlier ship may have readied
  # and armed it, and `pr create --draft` above changes nothing on one that exists: on
  # 23 Oct a "parked — …" PR merged under merge-first with its batch's work half done.
  # So the open PR loses auto-merge and goes back to draft, marked as the driver's own.
  local draft_note="" draft_rc=0 ppr=""
  if [ -n "$branch" ]; then
    ppr=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --head "$branch" --state open --json number -q '.[0].number // empty' 2>/dev/null) \
      || { ppr=$(driver_state_get "$t" pr); [ -n "$ppr" ] || { draft_note="the open pull requests for $branch could not be listed, so whether one is still armed is unknown"; draft_rc=1; }; }
  else
    ppr=$(driver_state_get "$t" pr)
  fi
  if [ -n "$ppr" ] && [ "$ppr" = "$fixready" ]; then
    left_note="PR #$ppr was ready when this fix round began, so the park left it as it was: not put back to draft, its auto-merge untouched"
    driver_say "   park: $left_note"
  elif [ -n "$ppr" ]; then
    draft_note=$(bash "${DRIVER_DRAFT:-$KIT_ROOT/scripts/driver-draft.sh}" park "$ppr" 2>&1) || draft_rc=1
    draft_note=$(printf '%s' "$draft_note" | tail -1)
  fi
  [ -z "$draft_note" ] || driver_say "   park: $draft_note"

  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "$(cat <<BRIEF
**Parked — $reason.**

**Built:** ${done_list:-nothing yet; it stopped before the first step finished}
**Stopped at:** $reason
$(if [ "$cause" = "person" ] && [ -f "$oq" ]; then
    printf '**Needs:** %s\n**Resume:** the question goes to the owner'"'"'s channel (`%s`); the answer puts the ticket back on the queue with it, and the driver picks up from the last finished step with the answer in front of every step.' \
      "${question:-a person to say how to proceed}" "$LBL_OWNER_DECISION"
  elif [ "$cause" = "person" ]; then
    printf '**Needs:** %s\n**Resume:** answer that, clear `%s`, then run the driver again — it picks up from the last finished step.' \
      "${question:-a person to say how to proceed}" "$HOLD_LABEL"
  elif [ "$cause" = "hold" ]; then
    printf 'Held by a person: %s.\n**Resume:** once that label comes off, the ticket is ready and the driver picks up from the last finished step.\n<!-- driver-park: hold -->' \
      "$(printf '%s' "$question" | sed 's/ put on by /, put on by /')"
  elif [ "$cause" = "pm" ]; then
    printf '**Needs (PM):** %s\n**Resume:** answer that on this ticket, clear `%s`, then run the driver again — it picks up from the last finished step.' \
      "${question:-the PM to say how the ticket is shaped}" "$DRIVER_PM_LABEL"
  else
    # NOT UNDER "Needs:". A driver-caused park has nothing for a person to decide,
    # and printing its diagnostic there — "is the brief naming the wrong Skill, or
    # is it not installed?" — reads as a question somebody must answer, one line
    # above a Resume line saying nobody has to. The two said opposite things.
    printf '**Needs:** nothing from you. This is the driver, a gate or this project\x27s own configuration, so no hold label is on it.\n**What stopped it:** %s\n**Resume:** fix the cause above, then run the driver again — it picks up from the last finished step. Re-running it unchanged will stop here again.' \
      "${question:-see the step output on the run log}"
  fi)

${push_note:-${branch:+Branch \`$branch\`$([ "$pushed" -eq 1 ] && echo " is pushed; a draft pull request is open." || echo " could NOT be pushed. The pre-push said: ${DRIVER_PUSH_WHY:-nothing it kept}")}}
$(if [ -n "$fix_same" ]; then :
  elif [ "$pushed" -ne 1 ] && [ -n "$park_ref" ]; then
    printf '📌 The work is on origin as `%s` — a backup ref, not a branch: no workflow, auto-merge or pull request sees it, and `%s` did not move. Nothing resumes from it; to take it by hand: `git fetch origin %s && git checkout -B %s FETCH_HEAD`.' "$park_ref" "$branch" "$park_ref" "$branch"
  elif [ "$pushed" -ne 1 ] && [ -n "$branch" ]; then
    printf '📌 The work is only on machine `%s`, in `%s`.' "$host" "$wt"
    [ -z "$keep_note" ] || printf ' The backup to origin never landed: %s' "$keep_note"
  fi)
$(if [ -n "$draft_note" ] && [ "$draft_rc" -ne 0 ]; then printf '⚠ %s' "$draft_note"; elif [ -n "$draft_note" ]; then printf '🔒 %s, so it cannot land until the driver resumes and finishes it.' "$draft_note"; fi)
${left_note:+↔ $left_note.}
$(a=$(driver_state_get "$t" archived_ref); [ -z "$a" ] || printf '🗄 Origin'"'"'s earlier tip of `%s` (no open pull request used it) is kept as `%s`: `git fetch origin %s`.' "$branch" "$a" "$a")
${staged:+Staged into the parked commit: $staged}
${commit_note:+⚠ $commit_note}
${merge_note:+⚠ The merge: $merge_note}
${bundle_note:+💾 $bundle_note}
BRIEF
)" >/dev/null 2>&1 || true

  # EVERY PARK GETS A STATUS, AND ONLY A QUESTION GETS THE HOLD.
  #
  # Measured on #10867's timeline at 2026-09-28T10:29:58Z: status:claimed came off,
  # the hold went on, and status:parked was never applied — so the ticket carried no
  # status label at all and dropped out of every status-keyed board.
  #
  # The hold is a person's label. #10907's park was caused by the kit's own defect
  # and put the hold on anyway; the next trial then refused at `start` in 40 seconds
  # because an agent clearing an approval label to unblock itself is the one thing
  # AGENTS forbids. So a park with nothing for a person to answer leaves the ticket
  # parked and nothing else, and the driver can pick it up again itself.
  #
  # And a question about the ticket's shape is the PM's, not the owner's: three
  # on 2026-10-17/18 asked which repo a change belonged in and queued for the owner.
  #
  # A PERSON'S QUESTION GOES THROUGH THE OWNER'S LOOP (#177) where the kit has it:
  # owner-question.sh labels the ticket, puts the question in the owner's channel,
  # and the answer comes back on the queue as a brief the driver carries. The hold
  # label is the owner's pixel sign-off, which the answer does not remove, so it is
  # only the fallback when the question could not be asked.
  local asked=0 oqrc=0
  if [ "$cause" = "person" ] && [ -f "$oq" ]; then
    bash "$oq" ask "$t" "driver-park" "${question:-the driver parked: $reason} (parked: $reason)" >/dev/null 2>&1 || oqrc=$?
    [ "$oqrc" -eq 0 ] && asked=1
    # The owner channel refused it as a critic question (exit 5): no hold goes on either.
    [ "$oqrc" -ne 5 ] || cause=driver
  fi
  if [ "$cause" = "person" ] && [ "$asked" -eq 1 ]; then
    # Its status is needs-human, which its answer lifts with the owner's label; not
    # status:parked, which an answer once left behind to block every spawn.
    issue_status_set "$t" "$LBL_NEEDS_HUMAN" >/dev/null 2>&1 || true
  elif [ "$cause" = "person" ]; then
    [ ! -f "$oq" ] || swarm_gh issue comment "$t" --repo "$REPO_SLUG" \
      --body "The question could not be put in the owner's channel, so \`$HOLD_LABEL\` is on instead: answer it, clear the label, and run the driver again." >/dev/null 2>&1 || true
    issue_status_set "$t" "$LBL_PARKED" --also "$HOLD_LABEL" >/dev/null 2>&1 || true
  elif [ "$cause" = "hold" ]; then
    # Ready beside the person's label, which every status write keeps: its removal resumes the run.
    issue_status_set "$t" "$LBL_READY" >/dev/null 2>&1 || true
    driver_state_set "$t" held_by "$question"
  elif [ "$cause" = "pm" ]; then
    # The PM's question is a marker beside the parked status, kept until answered.
    issue_status_set "$t" "$LBL_PARKED" --also "$DRIVER_PM_LABEL" >/dev/null 2>&1 || true
  elif [ "$(driver_state_get "$t" '.counters.machine_parks // 0')" -lt "${DRIVER_MAX_MACHINE_PARKS:-2}" ]; then
    # THE MACHINE STOPPED, NOT THE TICKET: left ready, so the next tick resumes it from
    # the last finished step. Past the cap in a row it stays parked for a look.
    driver_state_bump "$t" machine_parks
    issue_status_set "$t" "$LBL_READY" >/dev/null 2>&1 || true
    driver_say "   park: the cause is the driver's, not the ticket's — #$t is left ready for the next tick"
  else
    # Counted past the cap too: the healing lane reads "over the cap on this PR head"
    # off the record and stops re-picking it (#12840: 10 runs, every one a park).
    [ "$cause" != driver ] || driver_state_bump "$t" machine_parks
    issue_status_set "$t" "$LBL_PARKED" >/dev/null 2>&1 || true
  fi

  # Last. Everything above has to be true before the ticket is anyone else's.
  bash "$CL" release "$t" >/dev/null 2>&1 || true

  driver_say "⏸ #$t parked ($cause): $reason${question:+ — $question}"
  return "$DRIVER_E_QUESTION"
}

# _driver_park_bundle <ticket> <tree> <branch> — one file holding the commits the
# push could not hand over, under <worktreeRoot>/backups. Prints a sentence for the
# resume brief, or nothing when there was nothing to bundle.
#
# `$trunk..$branch` rather than the whole branch: the bundle then carries this
# ticket's commits with the trunk as a prerequisite, which is kilobytes instead of
# the repository. Restoring is `git fetch <file> <branch>` from a clone that has the
# trunk — which every clone does.
_driver_park_bundle() { # <ticket> <tree> <branch>
  local t="$1" wt="$2" branch="$3" dir f trunk r n
  trunk=""
  for r in "origin/$INTEGRATION_BRANCH" "$INTEGRATION_BRANCH"; do
    git -C "$wt" rev-parse --verify -q "$r" >/dev/null 2>&1 && { trunk="$r"; break; }
  done
  [ -n "$trunk" ] || return 0
  n=$(git -C "$wt" rev-list --count "$trunk..HEAD" 2>/dev/null)
  case "${n:-0}" in ''|*[!0-9]*|0) return 0 ;; esac
  dir="$(driver_worktree_root)" || return 0   # no root: no backup, never a bundle at /backups
  dir="$dir/backups"
  mkdir -p "$dir" 2>/dev/null || return 0
  f="$dir/$(printf '%s' "${BRANCH_PREFIX}$t" | tr '/' '-')-$(date +%Y%m%d-%H%M%S).bundle"
  if git -C "$wt" bundle create "$f" "$trunk..$branch" >/dev/null 2>&1; then
    printf 'the %s commit(s) the push could not hand over are bundled at %s — restore with `git fetch %s %s`' \
      "$n" "$f" "$f" "$branch"
  else
    rm -f "$f" 2>/dev/null
    printf 'the %s commit(s) could NOT be bundled either, so they exist only in %s' "$n" "$wt"
  fi
}

# _driver_park_keep <ticket> <tree> <branch> — the commits the push could not hand
# over, kept on origin under refs/stale/ (driver_keep_ref, git-actions.sh) for reference:
# a bundle is on this machine's disk only. Nothing resumes from it. Sets park_ref for the brief.
_driver_park_keep() {
  local n
  n=$(git -C "$2" rev-list --count "origin/$INTEGRATION_BRANCH..HEAD" 2>/dev/null)
  [ "${n:-1}" != 0 ] || return 0
  ! git -C "$2" merge-base --is-ancestor HEAD "origin/$3" 2>/dev/null || return 0   # origin's branch has it
  if driver_keep_ref "$1" "$2"; then
    park_ref="$DRIVER_KEPT_REF"
    driver_state_set "$1" park_ref "$park_ref"
    driver_say "   park: the work is kept on origin as $park_ref, for reference"
  else
    keep_note="${DRIVER_KEPT_WHY:-no kept ref was made}"
    driver_say "   park: $keep_note — the work stays on $host in $2"
  fi
}
