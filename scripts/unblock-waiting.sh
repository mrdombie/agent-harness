#!/usr/bin/env bash
# unblock-waiting.sh — a ticket waiting on others goes back to ready the moment every one
# of them has landed. The one unblocker: coordinator housekeeping runs it every pass, and
# repair-watch's unblock section calls it only when no coordinator is live, so the two never
# both run.
#
#   unblock-waiting.sh [--dry-run]
#
# A waiting ticket is open and wears the blocked or the gated status (labels.blocked,
# labels.gated). Its blockers are the #numbers after "Blocked until" on the newest line
# saying so, or after a filed step's "**Starts after:** #N is merged." line (2026-11-26: the
# 13 permission steps said only that, so none of 11 could ever be released and step 9 sat
# gated 6 days after its blocker merged), in its comments or else its body (a split part's body says it; the PM writes
# "**PM answer:** Yes, it waits. Blocked until #14268, #14269 … merge."). A blocker has
# landed when it is closed as completed, or is a merged pull request; one closed as not
# planned has not, with one exception: a blocker CLOSED AS SPLIT stands for its parts, read
# from its "Split … into #…" comment, and is landed only once every part is (a part split
# again is read the same way, three levels deep). One closed unmerged for any other reason
# stays a blocker, and the waiting ticket gets one note for the PM. With every blocker
# landed the ticket is set ready, told so, and put on the coordinator's queue with --first,
# so it ranks first at its own priority. (Seen: #13581 was requeued when its blocker closed
# as split into four parts, none merged, and it parked asking.)
#
# Seen 2026-10-24: three parts of split tickets parked within 3 minutes asking "should I
# wait for part N?", and nothing in the coordinator would ever have released them.
#
# A WAIT NO PASS CAN EVER RELEASE IS SAID, NEVER HELD IN SILENCE (2026-10-29: the Holly 2.0
# chain stood ~12 hours; #16130 waited on split #16140, whose last part waited on #16130).
# Each is printed, noted once on the ticket where it names one, and sent to the PM's channel
# (coordinator-notify.sh, agent class): tickets that wait on each other, through split parts
# too, are a deadlock; a blocker closed unmerged and not as split (a pull request closed
# without merging included); a blocked ticket no line names a wait for. A blocked ticket
# also reads the older "Blocked on #N" and "Blocked by #N" forms; a gated one never does,
# since PM prose there names tickets it is not waiting on.
#
#   unblock-waiting.sh --repoint <A> <part…> [--dry-run]
# The split step's call: every waiting ticket whose newest wait names #A gets a new newest
# line naming A's parts in its place, so the wait reads as what it is.
#
# A PERSON'S HOLD IS THEIRS TO LIFT (#20022 was released when #19700 landed, though a person
# had put status:blocked on an hour after its wait line). A ticket is left held when its
# blocked label went on more than UNBLOCK_LABEL_GRACE_SEC (300) after its newest wait line (a
# body line reads as the issue's filing time) by a login that is not a bot or in
# driver.accounts, when it wears another person-hold label, or when a live claim holds it.
#
# A STEP THAT WAITS FOR A RELEASE OR THE SWITCH STARTS ONLY ONCE ITS WAITS ARE MET (new-app steps,
# H8 section 8; review 3 C4-3). A filed step may say "**Starts after release:** #a is on live." or
# "**Merges with the switch release:** #b." (with "**Built on:** the switch branch." or "the
# switch-drops branch.") and wear the PM's release hold (labels.releaseHold, pm:hold). The hold is
# lifted here, and only here, once its plain needs have landed, every "Starts after release"
# ticket's merge commit (of its merged pull request: the ticket itself, or those that closed it)
# is reachable from origin/<releaseBranch> (live), and every "Merges with the switch release"
# ticket's merge commit is reachable from origin/<its Built on branch>. Merged to develop is not
# enough for either. A switch ticket is no plain need: it merges into its switch branch, not
# develop. Each branch is fetched once a pass. After the passing rehearsal the switch branches are
# frozen (H8 step 6): while a tag under rehearsal-passed/ (UNBLOCK_FREEZE_TAGS) is on origin, no
# switch ticket's hold is lifted. pm:hold on a ticket with neither line is a person's hold.
# Exit: 0 done · 1 a read failed (nothing is released on a read that failed).
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/toolkit-env.sh" || exit 1
declare -F gh_issues_batch >/dev/null 2>&1 || . "$SELF_DIR/gh-batch.sh" || exit 1
declare -F issue_status_set >/dev/null 2>&1 || . "$SELF_DIR/issue-status.sh" || exit 1
DRY=0; REPOINT=""; RPARTS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --repoint) REPOINT="${2:?--repoint needs the split ticket}"; shift ;;
    *[!0-9]*|'') echo "unblock: unknown argument '$1'" >&2; exit 2 ;;
    *) RPARTS="${RPARTS:+$RPARTS }$1" ;;
  esac
  shift
done
GH="${SWARM_GH:-gh}"
QUEUE="${UNBLOCK_QUEUE:-$SELF_DIR/coordinator-queue.sh}"
GRACE="${UNBLOCK_LABEL_GRACE_SEC:-300}"; case "$GRACE" in ""|*[!0-9]*) GRACE=300 ;; esac
# The machine's logins: a block one of them put on is the machine's, however late.
DRIVERS=$(jq -c '.driver.accounts // [] | if type == "array" then map(tostring) else [] end' "${HARNESS_CFG:-/dev/null}" 2>/dev/null) || DRIVERS='[]'
[ -n "$DRIVERS" ] || DRIVERS='[]'
# The PM's hold on a step that waits for a release (labels.releaseHold, pm:hold): a person's hold,
# lifted here only by its release lines (below), never by its blockers merging.
RELEASE_HOLD="${UNBLOCK_RELEASE_HOLD:-$(toolkit_cfg labels.releaseHold 2>/dev/null || echo pm:hold)}"
PERSON_HOLDS="${UNBLOCK_HOLD_LABELS:-$(toolkit_cfg labels.ownerDecision 2>/dev/null || echo needs:owner-decision) ${LBL_NEEDS_HUMAN:-} needs:data-model ${HOLD_LABEL:-} $RELEASE_HOLD}"
# The live branch a "Starts after release" step must reach (releaseBranch, else live), as the
# remote-tracking ref it is read from; fetched once a pass, and only when a ticket asks.
LIVE_BRANCH=$(toolkit_cfg releaseBranch 2>/dev/null || toolkit_cfg architecture.wholeReview.releaseBranch 2>/dev/null || echo live)
FETCHED=" "   # the branches fetched this pass
# The passing rehearsal freezes the switch branches (H8 step 6): it is recorded as tags under
# this prefix on origin (rehearsal-passed/switch, rehearsal-passed/switch-drops, at the heads it
# rehearsed), read once a pass; while one exists no switch ticket's hold is lifted.
FREEZE_TAGS="${UNBLOCK_FREEZE_TAGS:-rehearsal-passed/}"
FROZEN=""   # "" unread · yes · no
NOTIFY="${UNBLOCK_NOTIFY:-$SELF_DIR/coordinator-notify.sh}"
tell_pm() { # <key> <line> — the PM's channel; once a key, and never on a dry run
  [ "$DRY" = 1 ] || bash "$NOTIFY" --class agent "$1" "$2" >/dev/null 2>&1 || true
}
note_once() { # <n> <marker> <body> — one comment on the ticket, looked for first
  local said
  [ "$DRY" = 1 ] && return 0
  said=$("$GH" issue view "$1" --repo "$REPO_SLUG" --json comments -q '.comments[].body' 2>/dev/null)
  grep -qF "<!-- unblock: $2 -->" <<<"$said" && return 0
  "$GH" issue comment "$1" --repo "$REPO_SLUG" --body "$3
<!-- unblock: $2 -->" >/dev/null 2>&1 || true
}

# Every ticket a line names: "#A–#B", "#A-#B" and "#A–B" are each number between (an en dash read as
# two ends released #14315 with two blockers open, 2026-10-24); a range over 50 is read as its ends.
TICKETS_JQ='def tickets: [scan("#([0-9]+)(?:[ ]*[–—-][ ]*#?([0-9]+))?")
    | (.[0] | tonumber) as $a | (if .[1] == null then $a else (.[1] | tonumber) end) as $z
    | if $z > $a and $z - $a <= 50 then range($a; $z + 1) else $a, $z end | tostring] | unique;'
# The waiting tickets, each as "<n>\t<blockers…>\t<that line's time>\t<labels,…>" from its newest wait line: "Blocked until",
# and on a blocked ticket "Blocked on #N" / "Blocked by #N" too. A blocked ticket naming no
# wait comes back as "<n>\t?", unless a line says it "waits for #N" (follow-up.sh's to lift).
read_waiting() { # <label> <1 when it is the blocked label>
  "$GH" issue list --repo "$REPO_SLUG" --label "$1" --state open --limit 200 --json number,body,createdAt,labels,comments 2>/dev/null \
  | jq -r --argjson bl "${2:-0}" "$TICKETS_JQ"'
      (if $bl == 1 then "blocked until|blocked (on|by) *#[0-9]|\\*\\*starts after:\\*\\*" else "blocked until|\\*\\*starts after:\\*\\*" end) as $re
      | .[]? | .number as $n
      | ([(.labels // [])[]?.name] | join(",")) as $labs
      | [{t: (.createdAt // ""), s: (.body // "")}, ((.comments // [])[]? | {t: (.createdAt // ""), s: (.body // "")})] as $ents
      | ($ents | map(.s)) as $texts
      | ($ents | map(.t as $t | .s | split("\n")[] | select(test($re; "i")) | {t: $t, l: .}) | last // {t: "", l: ""}) as $w
      | ($w.l | sub("(?i).*(blocked (until|on|by)|\\*\\*starts after:\\*\\*)"; "") | tickets | map(select(. != ($n | tostring))) | join(" ")) as $b
      | ($texts | map(split("\n")[] | select(test("\\*\\*starts after release:\\*\\*"; "i")) | sub("(?i).*\\*\\*starts after release:\\*\\*"; "") | tickets[])
         | unique | map(select(. != ($n | tostring))) | join(" ")) as $rel
      | ([$texts[] | split("\n")[] | select(test("\\*\\*merges with the switch release:\\*\\*"; "i"))]) as $swlines
      | ($swlines | map(sub("(?i).*\\*\\*merges with the switch release:\\*\\*"; "") | tickets[]) | unique | map(select(. != ($n | tostring))) | join(" ")) as $swt
      | (if ($swlines | length) > 0 and $swt == "" then "?" else $swt end) as $sw
      | ([$texts[] | split("\n")[] | select(test("^\\*\\*built on:\\*\\*"; "i"))
          | (capture("(?i)\\*\\*built on:\\*\\* *(the )?`?(?<b>[A-Za-z0-9._/-]+)`?") | .b)?] | last // "") as $built
      | if $b != "" then "\($n)\t\($b)\t\($w.t)\t\($labs)\t\($rel)\t\($sw)\t\($built)"
        elif $bl == 1 and ($texts | map(test("waits for #[0-9]"; "i")) | any | not) then "\($n)\t?\t\t\($labs)\t\t\t"
        else empty end'
}
held=""
for lab in "${LBL_BLOCKED:-}" "${LBL_GATED:-}"; do
  [ -n "$lab" ] || continue
  out=$(read_waiting "$lab" "$([ "$lab" = "${LBL_BLOCKED:-}" ] && echo 1 || echo 0)") || { echo "unblock: the $lab tickets could not be read"; exit 1; }
  held="$held$out"$'\n'
done
held=$(printf '%s\n' "$held" | awk -F'\t' 'NF >= 2 && !seen[$1]++')
WAITMETA=$(printf '%s\n' "$held" | awk -F'\t' 'NF >= 2 { print $1 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 }')   # <n> \t <wait at> \t <labels> \t <release tickets> \t <switch tickets, "?" for a line naming none> \t <built-on branch>
held=$(printf '%s\n' "$held" | cut -f1,2)
[ -n "$held" ] || exit 0

# --repoint: the split step's call, before any state is read.
if [ -n "$REPOINT" ]; then
  [ -n "$RPARTS" ] || { echo "unblock: --repoint $REPOINT names no parts" >&2; exit 2; }
  while IFS=$'\t' read -r n bl; do
    case " $bl " in *" $REPOINT "*) ;; *) continue ;; esac
    new=$(printf '%s\n' $bl | awk -v a="$REPOINT" -v p="$RPARTS" '$0 == a { n = split(p, q, " "); for (i = 1; i <= n; i++) print q[i]; next } { print }' \
          | awk '!s[$0]++' | sed 's/^/#/' | paste -sd, - | sed 's/,/, /g')
    if [ "$DRY" = 1 ]; then echo "would repoint #$n — #$REPOINT is now #${RPARTS// / #}"; continue; fi
    "$GH" issue comment "$n" --repo "$REPO_SLUG" --body "Blocked until $new merge: #$REPOINT was split into #${RPARTS// /, #} and closed without merging, so this ticket now waits on its parts." >/dev/null 2>&1 \
      || { echo "unblock: #$n could not be re-pointed — the unblocker still reads #$REPOINT's parts"; continue; }
    echo "repointed #$n — #$REPOINT is now #${RPARTS// / #}"
  done <<< "$held"
  exit 0
fi

while IFS=$'\t' read -r n bl; do
  [ "$bl" = "?" ] || continue
  echo "waits: #$n — blocked, but no \"Blocked until #…\" line names what on (the PM decides)"
  tell_pm "wait-unnamed:$n" "#$n is blocked, but no \"Blocked until #…\" line names what it waits on, so nothing will ever release it."
done <<< "$held"
held=$(printf '%s\n' "$held" | awk -F'\t' '$2 != "?"')
[ -n "$held" ] || exit 0
all=$(printf '%s\n' "$held" | cut -f2 | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -un)
# shellcheck disable=SC2086  # a list of numbers, split on purpose
states=$(gh_issues_batch $all 2>/dev/null) && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$states" \
  || { echo "unblock: the blockers' states could not be read"; exit 1; }
# A blocker closed as not planned: its split comment's parts, or nothing. Read once each.
SPLITS=""   # <n> \t <parts…>  ("-" when it was not a split)
parts_of() { # <n>
  local hit c
  hit=$(awk -F'\t' -v n="$1" '$1 == n { print $2; f = 1; exit } END { exit !f }' <<<"$SPLITS") && { [ "$hit" = - ] || printf '%s' "$hit"; return 0; }
  c=$("$GH" issue view "$1" --repo "$REPO_SLUG" --json comments 2>/dev/null) || return 1
  hit=$(jq -r "$TICKETS_JQ"'[.comments[]?.body // "" | split("\n")[] | select(test("split[^#]* into #"; "i"))] | last // ""
               | sub("(?i)^.*?split[^#]* into"; "") | tickets | join(" ")' <<<"$c" 2>/dev/null)
  SPLITS="$SPLITS$1"$'\t'"${hit:--}"$'\n'
  printf '%s' "$hit"
}
# landed <n> [depth] — 0 landed · 1 still open · 2 closed unmerged, not as split (the PM's).
# Each open ticket it found (a split's open parts in its place) is added to LEAVES.
LEAVES=""
landed() {
  local b="$1" d="${2:-0}" st rs parts p r worst=0 ps
  st=$(jq -r --arg b "$b" '.[$b].state // ""' <<<"$states"); rs=$(jq -r --arg b "$b" '.[$b].stateReason // ""' <<<"$states")
  if [ -z "$st" ]; then
    ps=$(gh_issues_batch "$b" 2>/dev/null) && states=$(jq -c --argjson p "$ps" '. + $p' <<<"$states")
    st=$(jq -r --arg b "$b" '.[$b].state // ""' <<<"$states"); rs=$(jq -r --arg b "$b" '.[$b].stateReason // ""' <<<"$states")
  fi
  case "$st:$rs" in
    MERGED:*) return 0 ;;
    CLOSED:NOT_PLANNED)
      [ "$d" -lt 3 ] || return 1
      parts=$(parts_of "$b") || return 1
      [ -n "$parts" ] || return 2
      for p in $parts; do
        landed "$p" $((d + 1)); r=$?
        [ "$r" -eq 0 ] || { [ "$r" -gt "$worst" ] && worst=$r; [ "$worst" -lt 1 ] && worst=1; }
      done
      return "$worst" ;;
    CLOSED:)   # no reason: a pull request, read as merged only if it was (an issue always has one)
      [ "$("$GH" api "repos/$REPO_SLUG/pulls/$b" -q '.merged_at // "unmerged"' 2>/dev/null)" = unmerged ] && return 2
      return 0 ;;
    CLOSED:*) return 0 ;;
    *) LEAVES="$LEAVES $b"; return 1 ;;
  esac
}
# merge_commits_of <n> — the merge commit of each merged pull request that is <n> or closed it,
# one a line. 1 when a read failed.
merge_commits_of() {
  local n="$1" st prs p sha
  st=$(jq -r --arg b "$n" '.[$b].state // ""' <<<"$states")
  if [ "$st" = MERGED ]; then prs="$n"
  else
    prs=$("$GH" issue view "$n" --repo "$REPO_SLUG" --json closedByPullRequestsReferences -q '.closedByPullRequestsReferences[]?.number' 2>/dev/null) || return 1
  fi
  for p in $prs; do
    sha=$("$GH" api "repos/$REPO_SLUG/pulls/$p" -q 'if .merged_at then .merge_commit_sha else "" end' 2>/dev/null) || return 1
    [ -n "$sha" ] && printf '%s\n' "$sha"
  done
  return 0
}
# on_branch <n> <branch> — 0 when every merged pull request of <n> has its merge commit reachable
# from origin/<branch> (and there is at least one) · 1 not yet · 2 a read failed. Each branch is
# fetched once a pass.
on_branch() {
  local shas sha ref="refs/remotes/origin/$2"
  case "$FETCHED" in *" $2 "*) ;; *)
    git -C "$MAIN_REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=10 fetch -q origin "+refs/heads/$2:$ref" >/dev/null 2>&1 || true
    FETCHED="$FETCHED$2 " ;;
  esac
  git -C "$MAIN_REPO" rev-parse --verify --quiet "$ref" >/dev/null 2>&1 || return 2
  shas=$(merge_commits_of "$1") || return 2
  [ -n "$shas" ] || return 1
  for sha in $shas; do
    # A commit this clone has never seen is on no branch it has: not on it.
    git -C "$MAIN_REPO" merge-base --is-ancestor "$sha" "$ref" 2>/dev/null || return 1
  done
  return 0
}
# frozen — 0 while a passing rehearsal is recorded on origin · 1 not · 2 the read failed.
frozen() {
  local out
  if [ -z "$FROZEN" ]; then
    out=$(git -C "$MAIN_REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=10 ls-remote --tags origin "refs/tags/$FREEZE_TAGS*" 2>/dev/null) || return 2
    if [ -n "$out" ]; then FROZEN=yes; else FROZEN=no; fi
  fi
  [ "$FROZEN" = yes ]
}
# release_held <n> — the PM's release hold, read from the ticket's lines: sets RH to why and returns 0
# while it holds; lifts the hold and returns 1 once every "Starts after release" step is on live;
# 1 at once when the ticket wears no release hold or has no release lines; 2 a read failed.
release_held() {
  local n="$1" labs rel sw built t r late="" why=""
  RH=""
  labs=$(awk -F'\t' -v n="$n" '$1 == n { print $3; exit }' <<<"$WAITMETA")
  rel=$(awk -F'\t' -v n="$n" '$1 == n { print $4; exit }' <<<"$WAITMETA")
  sw=$(awk -F'\t' -v n="$n" '$1 == n { print $5; exit }' <<<"$WAITMETA")
  built=$(awk -F'\t' -v n="$n" '$1 == n { print $6; exit }' <<<"$WAITMETA")
  case ",$labs," in *",$RELEASE_HOLD,"*) ;; *) return 1 ;; esac
  [ -n "$rel$sw" ] || return 1
  if [ -n "$sw" ]; then
    [ "$sw" != "?" ] || { RH="its \"Merges with the switch release\" line names no ticket (the PM's)"; return 0; }
    [ -n "$built" ] || { RH="it merges with the switch release but has no \"**Built on:**\" line naming its branch (the PM's)"; return 0; }
    frozen; r=$?
    [ "$r" -eq 2 ] && return 2
    [ "$r" -eq 0 ] && { RH="the switch branches are frozen by the passing rehearsal (H8 step 6): nothing is lifted on them until it runs again"; return 0; }
    for t in $sw; do
      on_branch "$t" "$built"; r=$?
      [ "$r" -eq 2 ] && return 2
      [ "$r" -eq 0 ] || late="$late #$t"
    done
    [ -z "$late" ] || { RH="it merges with the switch release, and these are not on $built yet:$late"; return 0; }
    why="#${sw// /, #} on $built"
  fi
  for t in $rel; do
    on_branch "$t" "$LIVE_BRANCH"; r=$?
    [ "$r" -eq 2 ] && return 2
    [ "$r" -eq 0 ] || late="$late #$t"
  done
  [ -z "$late" ] || { RH="it starts after release, and these are not on $LIVE_BRANCH yet:$late"; return 0; }
  [ -z "$rel" ] || why="${why:+$why; }#${rel// /, #} on $LIVE_BRANCH"
  if [ "$DRY" = 1 ]; then echo "would lift $RELEASE_HOLD from #$n — $why"
  else
    "$GH" issue edit "$n" --repo "$REPO_SLUG" --remove-label "$RELEASE_HOLD" >/dev/null 2>&1 || { RH="$RELEASE_HOLD could not be lifted"; return 0; }
    "$GH" issue comment "$n" --repo "$REPO_SLUG" --body "**Released:** every step it waits for is where it must be ($why), so $RELEASE_HOLD is lifted.${built:+ Open the pull request against \`$built\`.}" >/dev/null 2>&1 || true
    echo "lifted $RELEASE_HOLD from #$n — $why"
  fi
  # The hold is gone (or would be): the rest of the pass reads the ticket without it.
  WAITMETA=$(awk -F'\t' -v OFS='\t' -v n="$n" -v h="$RELEASE_HOLD" '$1 == n { k = split($3, a, ","); o = ""; for (i = 1; i <= k; i++) if (a[i] != h) o = o (o == "" ? "" : ",") a[i]; $3 = o } { print }' <<<"$WAITMETA")
  return 1
}
CLAIMS=""; CLAIMS_READ=0
# person_held <n> — 0 with the reason echoed when a person holds it; 1 free; 2 a read failed. Reads CLAIMS.
person_held() {
  local n="$1" at labs h tl ev
  at=$(awk -F'\t' -v n="$n" '$1 == n { print $2; exit }' <<<"$WAITMETA")
  labs=$(awk -F'\t' -v n="$n" '$1 == n { print $3; exit }' <<<"$WAITMETA")
  for h in $PERSON_HOLDS; do
    case ",$labs," in *",$h,"*) echo "it wears $h (a person's hold)"; return 0 ;; esac
  done
  grep -qx "$n" <<<"$CLAIMS" && { echo "a live claim holds it"; return 0; }
  case ",$labs," in *",$LBL_BLOCKED,"*) ;; *) return 1 ;; esac
  tl=$("$GH" api "repos/${ISSUE_SLUG:-$REPO_SLUG}/issues/$n/timeline?per_page=100" --paginate 2>/dev/null) || return 2
  ev=$(jq -rs --arg l "$LBL_BLOCKED" --arg at "$at" --argjson g "$GRACE" --argjson drivers "$DRIVERS" '
        [add[]? | select(.event == "labeled" and .label.name == $l)] | last
        | if . == null then empty
          elif (.actor.type // "") == "Bot" or ((.actor.login // "") | endswith("[bot]"))
               or ((.actor.login // "") as $u | $drivers | index([$u]) != null) then empty
          elif $at == "" or ((.created_at | fromdateiso8601) - ($at | fromdateiso8601)) > $g
          then "@\(.actor.login // "someone") put \($l) on at \(.created_at), after its wait line (theirs to lift)"
          else empty end' <<<"$tl" 2>/dev/null) || return 2
  [ -n "$ev" ] && { echo "$ev"; return 0; }
  return 1
}
EDGES=""   # <waiter> <open ticket it waits on>, split parts in their parent's place
while IFS=$'\t' read -r n bl; do
  [ -n "${n:-}" ] || continue
  open=""; unmerged=""
  # A switch ticket merges into its switch branch, not develop: its wait is read from that branch
  # (release_held), never as a plain need, so a step built on the switch branch is not held for
  # an issue that only closes when the switch release reaches develop.
  swn=$(awk -F'\t' -v n="$n" '$1 == n { print $5; exit }' <<<"$WAITMETA")
  for b in $bl; do
    case " $swn " in *" $b "*) continue ;; esac
    LEAVES=""; landed "$b"; r=$?
    for l in $LEAVES; do EDGES="$EDGES$n $l"$'\n'; done
    case $r in
      0) ;;
      2) unmerged="$unmerged #$b" ;;
      *) parts=$(printf '%s\n' $LEAVES | grep -vx "$b" | sort -un | sed 's/^/#/' | paste -sd' ' -)
         if [ -n "$parts" ]; then
           [ "${parts#* }" = "$parts" ] && w="part" || w="parts"
           open="$open #$b (its $w $parts)"
         else open="$open #$b"; fi ;;
    esac
  done
  if [ -n "$unmerged" ]; then
    echo "waits: #$n — closed unmerged, not as split:$unmerged (the PM decides)"
    # One note for the PM, not one a pass: the marker is looked for on the ticket first.
    note_once "$n" "unmerged$unmerged" "**Still waiting:**$unmerged closed without merging and not as a split, so this ticket stays waiting. The PM decides whether it still needs it."
    tell_pm "wait-unmerged:$n:$(printf '%s\n' $unmerged | tr -d '#' | paste -sd, -)" "#$n waits on$unmerged, closed without merging and not as a split, so nothing will ever release it."
    continue
  fi
  if [ -n "$open" ]; then echo "waits: #$n — still open:$open"; continue; fi
  if [ "$CLAIMS_READ" = 0 ]; then   # once a pass, and only when something is about to go
    if [ -n "${UNBLOCK_CLAIMS:-}" ]; then CLAIMS=$("$UNBLOCK_CLAIMS"); else CLAIMS=$(toolkit_claimed_issues); fi \
      || { echo "unblock: the live claims could not be read"; exit 1; }
    CLAIMS_READ=1
  fi
  release_held "$n"; r=$?
  [ "$r" -eq 2 ] && { echo "unblock: #$n's release lines could not be read (nothing released)"; continue; }
  [ "$r" -eq 0 ] && { echo "held: #$n — $RH"; continue; }
  why=$(person_held "$n"); r=$?
  [ "$r" -eq 2 ] && { echo "unblock: #$n's claims or timeline could not be read"; exit 1; }
  [ "$r" -eq 0 ] && { echo "held: #$n — $why"; continue; }
  if [ "$DRY" = 1 ]; then echo "would unblock #$n — every blocker landed (#${bl// /, #})"; continue; fi
  issue_status_set "$n" "$LBL_READY" --drop "$LBL_BLOCKED" >/dev/null 2>&1 || { echo "unblock: #$n could not be set $LBL_READY"; continue; }
  "$GH" issue comment "$n" --repo "$REPO_SLUG" --body "**Unblocked:** every ticket it waited for has landed (#${bl// /, #}). Back on the queue, first at its priority." >/dev/null 2>&1 || true
  bash "$QUEUE" add "$n" --first >/dev/null 2>&1 || echo "unblock: #$n could not be queued — the next seed finds it ready"
  echo "unblocked #$n"
done <<< "$held"

# Deadlocks: waiting tickets that reach themselves through what they wait on. Each group
# (a strongly connected set) is said once, on every ticket in it.
if [ -n "$EDGES" ]; then
  waiters=$(printf '%s\n' "$held" | cut -f1)
  groups=$(printf '%s' "$EDGES" | awk -v W="$(printf '%s ' $waiters)" '
    BEGIN { n = split(W, w, " "); for (i = 1; i <= n; i++) isw[w[i]] = 1 }
    NF == 2 && isw[$1] && isw[$2] { e[$1] = e[$1] " " $2 }
    function reach(s,   q, h, t, x, k, m, i) {
      delete seen; h = 1; t = 0; m = split(e[s], k, " "); for (i = 1; i <= m; i++) q[++t] = k[i]
      while (h <= t) { x = q[h++]; if (x in seen) continue; seen[x] = 1; m = split(e[x], k, " "); for (i = 1; i <= m; i++) q[++t] = k[i] }
    }
    END {
      for (a in isw) { reach(a); for (b in seen) r[a, b] = 1 }
      for (a in isw) if (r[a, a]) {
        g = ""; for (b in isw) if (r[a, b] && r[b, a]) g = g " " b
        print g
      }
    }' | while read -r g; do printf '%s\n' $g | sort -n | paste -sd' ' -; done | sort -u)
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    tags="#${g// / #}"
    echo "deadlock: $tags — each waits on another, so none can start (the PM breaks it)"
    for m in $g; do
      note_once "$m" "deadlock $tags" "**Deadlocked:** $tags each wait on another (split parts counted as their parent), so none can start and no pass will ever release them. The PM breaks it: re-point or drop one of the waits."
    done
    tell_pm "wait-deadlock:${g// /,}" "Deadlock: $tags each wait on another, so none can start. Re-point or drop one of the waits."
  done <<< "$groups"
fi
exit 0
