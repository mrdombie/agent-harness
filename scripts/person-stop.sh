#!/usr/bin/env bash
# person-stop.sh — has a person stopped this ticket or pull request? A person's stop
# wins over the machine: no driver re-check, review or ship lands work a person held.
#
#   person-stop.sh check <ticket> [<pr>] [--since <iso>]
#       0  nothing stops it
#       1  stopped: one sentence per stop on stdout, each naming who, when and what
#       2  could not be read: the caller holds, as for a stop
#   person-stop.sh findings <ticket> [<pr>] [--since <iso>]
#       the Critical stop alone, each finding IN FULL: one JSON object a line,
#       {login, where, at, line, body, fixed} — who named it, where ("#<ticket>",
#       "PR #<pr>", "a review on PR #<pr>"), when (ISO), the line that grades it, the
#       whole comment, and whether the PR has a commit after it (the commit a "PM
#       answer" needs: a merge of another branch is not one). A fixed finding still
#       stands until a person clears it. For a caller that hands the finding on as a
#       brief (the ship step's fix round, the coordinator's rebuild.sh); check's
#       sentence keeps 240 characters of one line.
#       0  none stands · 1 some, on stdout · 2 could not be read
#   person-stop.sh drafted <pr>
#       0  a person put it back to draft (one sentence on stdout) · 1 not · 2 unread
#
# FOUR STOPS, and mergeFirst relaxes none of them:
#   do-not-merge   the PR carries labels.doNotMerge ("do-not-merge").
#   draft          the PR is a draft and the last convert_to_draft on its timeline was
#                  a person's. The harness converts a PR to draft only when a run parks,
#                  and marks that conversion as its own (driver-draft.sh), so any other
#                  conversion by a person's login is a person saying "not yet". A bot
#                  (type Bot, or a login ending [bot]) and the logins in driver.accounts
#                  are the machine. A draft from before that mark existed is the driver's
#                  too when the converting login posted a park comment ("**Parked",
#                  "## Parked", or one carrying the machine marker) within 5 minutes of
#                  the conversion and no person commented from 5 minutes before it to an
#                  hour after (PERSON_STOP_PARK_NEAR_SEC, PERSON_STOP_PARK_QUIET_SEC).
#   a hold label   the ticket wears one of person-hold.sh's labels (needs:owner-decision,
#                  the hold label, …): its line is person-hold.sh's own, "<label> put on by
#                  <login> at <iso>", read fresh. The PM-track label put on before the
#                  PR was opened is not one: the PR is the PM's own work on the ticket.
#   a Critical     a comment by a person on the ticket or the PR, or a review on the PR,
#                  newer than the driver's last hand-off (or --since), that GRADES a
#                  Critical ("Critical:", "[Critical]", "Critical —", "grade: Critical";
#                  scripts/person-words.sh). A mention is not a grade ("only a Critical
#                  blocks", "the Critical is fixed"). Read oldest to newest: a later
#                  person's comment opening "Cleared:" (after whitespace or markdown)
#                  clears every finding before it on the ticket and the PR; one opening
#                  "PM answer" clears them only once the PR has a commit after the
#                  finding (an answer saying what to fix is not the fix), and a merge
#                  of another branch ("Merge branch …", "Merge remote-tracking branch
#                  …", or two parents) is not such a commit. A "Cleared:" never raises
#                  one itself. A "PM answer" that LISTS a finding (a line opening with
#                  the grade: "1. **Critical:** …") is a brief, never a clearance: it
#                  clears nothing before it and its finding stands like any person's,
#                  until a later "Cleared:" or a later answer that lists none with a
#                  commit after it. A Critical after a clearing blocks again.
#
# A PERSON is told from the machine the way approval-kept.sh does it (a user that is not
# a bot), and a comment is the machine's when it carries the marker gh_call adds to every
# comment the harness posts, or opens the way the driver's comments open. The driver and
# the PM can share one token, so the login alone cannot tell them apart.
#
# 22 Oct: a PM named a Critical (a same-name colleague key: erasing one member deletes
# another's facts) and put the PR back to draft; a driver re-check readied it and it
# merged with the Critical in it.
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/toolkit-env.sh" || exit 2
. "$SELF_DIR/gh-batch.sh" || exit 2
. "$SELF_DIR/person-words.sh" || exit 2
. "$SELF_DIR/driver-draft.sh" || exit 2
REPO="${GH_REPO:-$REPO_SLUG}"
# The ticket lives in the queue's repo when that is another (issueRepo); the pull request never does.
TICKET_REPO="${ISSUE_REF:-$REPO}"

usage() { sed -n '5,21p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# The machine marker gh_call puts in the comments the harness posts.
PERSON_STOP_MARK='<!-- harness:machine -->'
# An unmarked old driver draft: its park comment within NEAR seconds of the conversion,
# and no person's comment from NEAR before it to QUIET after it.
PS_NEAR="${PERSON_STOP_PARK_NEAR_SEC:-300}"; case "$PS_NEAR" in ''|*[!0-9]*) PS_NEAR=300 ;; esac
PS_QUIET="${PERSON_STOP_PARK_QUIET_SEC:-3600}"; case "$PS_QUIET" in ''|*[!0-9]*) PS_QUIET=3600 ;; esac

# jq definitions every read shares.
PS_JQ='
  def human: (.type // "User") != "Bot" and ((.login // "") | endswith("[bot]") | not)
             and ((.login // "") as $l | ($drivers | index($l)) == null);
  def machine_body: (. // "") as $b
    | ($b | contains($mark))
      or ($b | test("^\\s*(\\*\\*Parked|\\*\\*Plan\\*\\*|\\*\\*Waiting on the owner\\*\\*|\\*\\*The owner answered\\*\\*|\\*\\*Claim released|\\*\\*Shipped\\.\\*\\*|Re-checked by the driver|Repaired by the driver|Handed off at|Kept fresh:|Merge lane:|Set to merge into|Unblocked:|Blocked until)"));
  def handoff: (. // "") | test("^\\s*(Handed off at|Re-checked by the driver|Repaired by the driver)");
  def park_body: (. // "") as $b | ($b | contains($mark)) or ($b | test("^\\s*(\\*\\*Parked|#+\\s*Parked)"));
  def epoch: (. // "") | sub("\\.[0-9]+Z$"; "Z") | (try fromdateiso8601 catch null);
  # A draft the driver made before driver-draft.sh marked its own: the converting login
  # posted a park comment (or a machine-marked one) within $near seconds of it, and no
  # person said anything from $near before it to $quiet after.
  def old_driver_draft($c; $cs; $near; $quiet):
    ($c.created_at | epoch) as $at
    | $at != null
      and any($cs[]?; ((.created_at | epoch) // -1e12) as $w
                      | ($w - $at) >= -$near and ($w - $at) <= $near
                        and (.user.login // "") == ($c.actor.login // "") and (.body | park_body))
      and ([ $cs[]? | ((.created_at | epoch) // -1e12) as $w
             | select(($w - $at) >= -$near and ($w - $at) <= $quiet)
             | select((.user | human) and (.body | machine_body | not) and (.body | park_body | not)) ]
           | length) == 0;
  def drivers_draft($c; $cs): driver_draft($c; $cs) or old_driver_draft($c; $cs; $near; $quiet);
'

ps_read() { # <endpoint> — every page as one array, or exit 1
  local out
  out=$(gh_read "$1" api --paginate "$1" 2>/dev/null) || return 1
  printf '%s' "$out" | jq -cs 'if all(.[]; type == "array") then add // [] else error("not a list") end' 2>/dev/null
}

check() { # PS_MODE=findings: the Critical stop alone, each finding whole, as JSON lines
  local t="" pr="" since="" mode="${PS_MODE:-check}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --since) since="${2:-}"; shift 2 ;;
      -*) usage ;;
      *) if [ -z "$t" ]; then t="$1"; elif [ -z "$pr" ]; then pr="$1"; else usage; fi; shift ;;
    esac
  done
  case "$t" in ''|*[!0-9]*) usage ;; esac
  case "$pr" in *[!0-9]*) usage ;; esac
  local dnm drivers tc="[]" pc="[]" rv="[]" tl="[]" pj="{}"
  dnm="${LBL_DO_NOT_MERGE:-do-not-merge}"
  drivers=$(jq -c '.driver.accounts // [] | if type == "array" then map(tostring) else [] end' "$HARNESS_CFG" 2>/dev/null) || drivers='[]'
  tc=$(ps_read "repos/$TICKET_REPO/issues/$t/comments?per_page=100") || { echo "could not read the comments on #$t"; return 2; }
  if [ -n "$pr" ]; then
    pj=$(gh_read "pull request #$pr" api "repos/$REPO/pulls/$pr" 2>/dev/null) && jq -e '.number' >/dev/null 2>&1 <<<"$pj" \
      || { echo "could not read pull request #$pr"; return 2; }
    pc=$(ps_read "repos/$REPO/issues/$pr/comments?per_page=100") || { echo "could not read the comments on #$pr"; return 2; }
    rv=$(ps_read "repos/$REPO/pulls/$pr/reviews?per_page=100") || { echo "could not read the reviews on #$pr"; return 2; }
    tl=$(ps_read "repos/$REPO/issues/$pr/timeline?per_page=100") || { echo "could not read the timeline of #$pr"; return 2; }
  fi
  local hold="" hrc=0
  if [ "$mode" != findings ]; then
    hold=$(bash "$SELF_DIR/person-hold.sh" check "$t" "$(jq -r '.created_at // ""' <<<"$pj")" 2>/dev/null) || hrc=$?
    case "$hrc" in 0) hold="" ;; 1) ;; *) echo "could not read the hold labels on #$t"; return 2 ;; esac
  fi
  # Through files, never argv: a long history is over the OS argument limit (1 MB on macOS).
  local f d; d=$(mktemp -d "${TMPDIR:-/tmp}/person-stop.XXXXXX") || return 2; f="$d/all.json"
  printf '%s' "$tc" > "$d/tc"; printf '%s' "$pc" > "$d/pc"; printf '%s' "$rv" > "$d/rv"; printf '%s' "$tl" > "$d/tl"; printf '%s' "$pj" > "$d/pj"
  jq -n --slurpfile tc "$d/tc" --slurpfile pc "$d/pc" --slurpfile rv "$d/rv" --slurpfile tl "$d/tl" --slurpfile pj "$d/pj" \
    'if ([$tc, $pc, $rv, $tl, $pj] | all(length == 1)) then {tc: $tc[0], pc: $pc[0], rv: $rv[0], tl: $tl[0], pj: $pj[0]} else error("not one value each") end' > "$f" 2>/dev/null \
    || { rm -rf "$d"; echo "could not read what GitHub answered"; return 2; }
  local out rc=0
  out=$(jq -r --arg t "$t" --arg pr "$pr" --arg since "$since" --arg dnm "$dnm" --arg mark "$PERSON_STOP_MARK" --arg mode "$mode" \
          --argjson near "$PS_NEAR" --argjson quiet "$PS_QUIET" \
          --argjson drivers "$drivers" "$PERSON_WORDS_JQ$DRIVER_DRAFT_JQ$PS_JQ"'
    def day: (. // "") | .[0:10];
    def oneline: gsub("[\\r\\n]+"; " ") | gsub("\\s+"; " ") | gsub("^ | $"; "") | .[0:240];
    ( [ (.tc[] | {at: .created_at, user: .user, body: (.body // ""), where: "#\($t)"}),
        (.pc[] | {at: .created_at, user: .user, body: (.body // ""), where: "PR #\($pr)"}),
        (.rv[] | select((.body // "") != "") | {at: (.submitted_at // ""), user: .user, body: .body, where: "a review on PR #\($pr)"}) ]
      | sort_by(.at) ) as $all
    | [ $all[] | select((.user | human) and (.body | machine_body | not)) ] as $people
    # A merge of another branch is not a fix of anything a person named.
    | ([ .tl[]? | select(.event == "committed")
         | select(((.parents // []) | length) < 2
                  and ((.message // "") | test("^Merge (branch|remote-tracking branch) ") | not))
         | (.committer.date // .author.date // "") ]) as $pushes
    | (if $since != "" then $since
       else ([ $all[] | select(.body | handoff) | .at ] | max // "") end) as $cut
    | [ [ $people[] | select(.at > $cut) ] as $new
        | range(0; $new | length) as $i | $new[$i] as $c
        | ($c.body | finding) as $line
        | select($line != null)
        | select(([ $new[$i + 1:][]
                    | select((.body | clears_outright)
                             or ((.body | pm_answer) and ((.body | finding) == null)
                                 and ($pr == "" or ($pushes | any(. > $c.at))))) ] | length) == 0)
        | {login: $c.user.login, where: $c.where, at: $c.at, line: $line, body: $c.body,
           fixed: ($pr != "" and ($pushes | any(. > $c.at)))} ] as $found
    | if $mode == "findings" then $found[] | tojson else
      [
        ( if $pr != "" and any(.pj.labels[]?; .name == $dnm)
          then "PR #\($pr) carries the `\($dnm)` label: nothing merges it, and no run readies or arms it, until a person takes the label off." else empty end ),
        ( if $pr != "" and (.pj.draft == true) then
            ([ .tl[] | select(.event == "convert_to_draft") ] | last) as $c
            | if $c != null and ($c.actor | human) and (drivers_draft($c; .pc) | not) then
                ([ $people[] | select(.at >= $c.created_at) ] | first // ([ $people[] | select(.at <= $c.created_at) ] | last)) as $why
                | "a person (\($c.actor.login)) put this back to draft on \($c.created_at | day): \(($why.body // "no comment") | oneline)"
              else empty end
          else empty end ),
        ( $found[] | "\(.login) named a blocking finding on \(.where) on \(.at | day): \(.line | oneline)" )
      ] | .[] end' "$f" 2>/dev/null) || rc=$?
  rm -rf "$d"
  [ "$rc" -eq 0 ] || { echo "could not read the comments and the timeline as JSON"; return 2; }
  out=$(printf '%s\n%s\n' "$hold" "$out" | sed '/^$/d')
  [ -n "$out" ] || return 0
  printf '%s\n' "$out"
  return 1
}

# drafted <pr> — only the draft stop, from the timeline alone: one read, for a caller
# that asks of every open draft (the coordinator's open-work count, repair-watch).
drafted() {
  local pr="${1:-}" drivers tl
  case "$pr" in ''|*[!0-9]*) usage ;; esac
  drivers=$(jq -c '.driver.accounts // [] | if type == "array" then map(tostring) else [] end' "$HARNESS_CFG" 2>/dev/null) || drivers='[]'
  tl=$(ps_read "repos/$REPO/issues/$pr/timeline?per_page=100") || { echo "could not read the timeline of #$pr"; return 2; }
  local out
  out=$(jq -r --argjson drivers "$drivers" --arg mark "$PERSON_STOP_MARK" --arg pr "$pr" \
          --argjson near "$PS_NEAR" --argjson quiet "$PS_QUIET" "$DRIVER_DRAFT_JQ$PS_JQ"'
    ([ .[] | select(.event == "convert_to_draft") ] | last) as $c
    | [ .[] | select(.event == "commented") | {created_at, user: (.user // .actor), body} ] as $cs
    | if $c != null and ($c.actor | human) and (drivers_draft($c; $cs) | not)
      then "a person (\($c.actor.login)) put PR #\($pr) back to draft on \($c.created_at | .[0:10])" else empty end' <<<"$tl" 2>/dev/null) \
    || { echo "could not read the timeline of #$pr as JSON"; return 2; }
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

case "${1:-}" in
  check) shift; check "$@" ;;
  findings) shift; PS_MODE=findings check "$@" ;;
  drafted) shift; drafted "$@" ;;
  *) usage ;;
esac
