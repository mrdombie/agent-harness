#!/usr/bin/env bash
# owner-question.sh — a question only the owner can answer, from a run with no
# one to ask, and the answer back to the ticket.
#
#   owner-question.sh ask <ticket> <slug> "<the question, its options in plain words>"
#        the ticket gets labels.ownerDecision, then needs-you.md gets the question under
#        decision:<ticket>:<slug> (coordinator-notify, owner class) and the ticket a comment.
#        Exit 5, nothing asked: a question about the design critic while it is off until
#        the release (release_critic_paused).
#   owner-question.sh answer <decision-key> "<the owner's answer>"
#        the label comes off, the answer is commented on the ticket, a ticket that was
#        parked on the question is ready again (the ready label is the queue), the line
#        is ticked. A step that fails leaves the answer pending and the line open; sync retries.
#   owner-question.sh sync
#        retry every pending answer; then an open decision line whose ticket no longer
#        wears the label was answered elsewhere: the same, and tick it.
#   owner-question.sh waiting <ticket>
#        exit 0, printing the label, while the ticket wears it.
#
# The label is the one truth for "waiting on the owner": person-stop.sh reads it, and a
# needs-you line only says what was asked.
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/coordinator-env.sh" || exit 1
declare -F issue_status_set >/dev/null || . "$SELF_DIR/issue-status.sh" || exit 1
NOTIFY="$SELF_DIR/coordinator-notify.sh"
WATCH="$SELF_DIR/needsme-watch.sh"
ANSWERS="$COORD_DIR/answers.tsv"
PENDING="$COORD_DIR/answers.pending"

usage() { sed -n '4,19p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
num() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
ticket_of() { local t=${1#decision:}; printf '%s' "${t%%:*}"; }

# The ticket's state and labels, "OPEN label,label"; nothing when it could not be read.
meta() { swarm_gh issue view "$1" --repo "$REPO_SLUG" --json state,labels -q '.state+" "+([.labels[].name]|join(","))' 2>/dev/null; }
has_status() { local l; for l in $(printf '%s' "${1#* }" | tr ',' ' '); do issue_status_is_lifecycle "$l" && return 0; done; return 1; }
wears() { case ",${1#* }," in *",$LBL_OWNER_DECISION,"*) return 0 ;; esac; return 1; }

ask() { # <ticket> <slug> <question>
  local t="${1:-}" slug="${2:-}" q="${3:-}" key
  num "$t" || usage; [ -n "$q" ] || usage
  slug=$(printf '%s' "$slug" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | sed 's/--*/-/g; s/^-//; s/-$//' | cut -c1-40)
  [ -n "$slug" ] || slug=question
  # Off until the release, the design critic is nobody's question: #12704 parked on a
  # critic-after-signoff ask the owner had already ruled out ("turn it off").
  if release_critic_paused "$(release_labels_of "$t")" && printf '%s %s' "$slug" "$q" | grep -qi 'critic'; then
    echo "owner-question: not asked — $RELEASE_CRITIC_OFF. Its verdicts and findings are no question for the owner: carry on without them, and do not ask again." >&2
    return 5
  fi
  # Under merge first, Evidence capture is nobody's question while develop does not require it.
  if printf '%s %s' "$slug" "$q" | grep -qiE 'evidence|EVIDENCE_DEPLOY_KEY|capture and pin' && release_evidence_waived; then
    echo "owner-question: not asked — merge first: $(release_evidence_check) is not a check $INTEGRATION_BRANCH requires, so the PR ships on its required checks and a failed capture is a note on the PR ($RELEASE_EVIDENCE_NOTE). Do not ask again." >&2
    return 5
  fi
  key="decision:$t:$slug"
  # A key answered once is never written again, so a second question takes a fresh one.
  local seen="$COORD_DIR/notified.did.keys" i=1
  if ! grep '^- \[ \] ' "$COORD_NEEDS_YOU" 2>/dev/null | grep -F -- "<!-- key:$key -->" >/dev/null; then
    while grep -qxF -- "$key" "$seen" 2>/dev/null; do i=$((i+1)); key="decision:$t:$slug-$i"; done
  fi
  swarm_gh label create "$LBL_OWNER_DECISION" --repo "$REPO_SLUG" --color D93F0B \
    --description "Waiting on the owner's answer; no agent takes it" >/dev/null 2>&1 || true
  # Label first: a line with no label on its ticket reads as already answered.
  swarm_gh issue edit "$t" --repo "$REPO_SLUG" --add-label "$LBL_OWNER_DECISION" >/dev/null 2>&1 \
    || { echo "owner-question: could not label #$t $LBL_OWNER_DECISION — nothing asked; try again" >&2; return 1; }
  bash "$NOTIFY" --class owner "$key" "#$t: $q" \
    || { echo "owner-question: could not write $key to needs-you.md" >&2; return 1; }
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "**Waiting on the owner** (\`$key\`).

$q

The question is in the owner's channel. No agent takes this ticket while it wears \`$LBL_OWNER_DECISION\`. Answer in the owner's window, or here: reply and take the label off, and the ticket can be built again." >/dev/null 2>&1 || true
  echo "asked: $key — #$t waits on the answer"
}

# Which status an answer leaves. A ticket the question stopped (parked, needs-human, or no
# status at all) is swapped to one a build starts from; any other status is somebody's
# choice and stays.
stopped() { # <meta>
  case ",${1#* }," in *",$LBL_PARKED,"*|*",$LBL_NEEDS_HUMAN,"*) return 0 ;; esac
  ! has_status "$1"
}
resume() { # <ticket> [<also-drop>] — ready; in review when its pull request is the work
  local st="$LBL_READY"
  ! pr_is_the_work "$1" || st="$LBL_IN_REVIEW"
  issue_status_set "$1" "$st" --drop "$LBL_PARKED" --drop "$LBL_NEEDS_HUMAN" ${2:+--drop "$2"}
}
unlabel() { # <ticket>
  local m; m=$(meta "$1"); [ -n "$m" ] || return 1
  if stopped "$m"; then resume "$1" "$LBL_OWNER_DECISION"
  else swarm_gh issue edit "$1" --repo "$REPO_SLUG" --remove-label "$LBL_OWNER_DECISION"; fi
}

# pr_is_the_work <ticket> — 0 when the ticket has an open pull request and no unfinished
# build of it is recorded on this machine: that pull request waits to merge. An unfinished
# build carries on from its own record (scripts/plain-build.sh), pull request or not.
pr_is_the_work() {
  local n d="$STATE_DIR/plain/$1"
  n=$(swarm_gh pr list --repo "$REPO_SLUG" --state open --search "head:$BRANCH_PREFIX$1" --json number -q length 2>/dev/null)
  [ "${n:-0}" -gt 0 ] 2>/dev/null || return 1
  [ ! -s "$d/wt" ] || [ "$(cat "$d/phase" 2>/dev/null)" = merged ]
}

# Every step of an answer; 0 only when all of them landed.
apply() { # <key> <answer>
  local key="$1" a="$2" t
  t=$(ticket_of "$key")
  unlabel "$t" >/dev/null 2>&1 \
    || { echo "owner-question: could not take $LBL_OWNER_DECISION off #$t — the answer is kept and retried" >&2; return 1; }
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "**The owner answered** (\`$key\`): $a" >/dev/null 2>&1 \
    || { echo "owner-question: could not comment the answer on #$t — kept and retried" >&2; return 1; }
  bash "$WATCH" done "$key" >/dev/null 2>&1 \
    || { echo "owner-question: could not tick $key in needs-you.md — kept and retried" >&2; return 1; }
  coord_act_log answer "$t" "$key: $a"
  echo "answered: $key — #$t can be built on it"
}

pending_drop() { # <key>
  [ -f "$PENDING" ] || return 0
  awk -F'\t' -v k="$1" '$1 != k' "$PENDING" > "$PENDING.$$" && mv -f "$PENDING.$$" "$PENDING"
}

answer() { # <key> <answer>
  local key="${1:-}" a="${2:-}"
  case "$key" in decision:*:*) ;; *) echo "owner-question: '$key' is not a decision key" >&2; return 2 ;; esac
  [ -n "$a" ] || usage
  num "$(ticket_of "$key")" || { echo "owner-question: no ticket in '$key'" >&2; return 2; }
  a=$(printf '%s' "$a" | tr '\n\t' '  ')
  # Kept first: whatever below fails, the answer is not lost.
  printf '%s\t%s\t%s\n' "$(swarm_stamp)" "$key" "$a" >> "$ANSWERS"
  pending_drop "$key"; printf '%s\t%s\n' "$key" "$a" >> "$PENDING"
  apply "$key" "$a" || return 1
  pending_drop "$key"
}

sync() {
  local key a t m rc=0
  if [ -s "$PENDING" ]; then
    while IFS=$'\t' read -r key a; do
      [ -n "${key:-}" ] || continue
      if apply "$key" "$a"; then pending_drop "$key"; else rc=1; fi
    done < <(cat "$PENDING")
  fi
  [ -f "$COORD_NEEDS_YOU" ] || return "$rc"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    grep -qF -- "$key"$'\t' "$PENDING" 2>/dev/null && continue
    t=$(ticket_of "$key"); num "$t" || continue
    m=$(meta "$t"); [ -n "$m" ] || continue
    wears "$m" && continue
    # The label came off somewhere else (a reply on the ticket, by hand): answered.
    if [ "${m%% *}" = OPEN ]; then
      if stopped "$m"; then resume "$t" >/dev/null 2>&1 || { rc=1; continue; }; fi
      echo "answered elsewhere: $key — #$t can be built on it"
    fi
    bash "$WATCH" done "$key" >/dev/null 2>&1 || rc=1
    coord_act_log answer "$t" "$key: answered on the ticket"
  done < <(grep '^- \[ \] ' "$COORD_NEEDS_YOU" | sed -n 's/.*<!-- key:\(decision:[0-9][0-9]*:[^ ]*\) -->[[:space:]]*$/\1/p')
  return "$rc"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  ask)     ask "$@" ;;
  answer)  answer "$@" ;;
  sync)    sync ;;
  waiting) num "${1:-}" || usage; m=$(meta "$1"); wears "${m:-x }" && printf '%s\n' "$LBL_OWNER_DECISION" ;;
  *) usage ;;
esac
