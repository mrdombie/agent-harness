#!/usr/bin/env bash
# person-stop.test.sh — a person's stop wins over the machine. A PR a person put back
# to draft, a Critical a person named since the last hand-off, and a do-not-merge label
# each stop it; the bot's own convert_to_draft, the driver's own comments, a count of
# no Criticals and a stop a person later cleared do not. Unreadable is never clear.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
P="$HERE/person-stop.sh"

cat > "$BIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
ep=""; skip=0
for a in "${@:2}"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in -X|-f|-F|-H|-q|--jq|--method|--input) skip=1 ;; -*) ;; *) [ -n "$ep" ] || ep="$a" ;; esac
done
# `issue view` answers the ticket's labels from $FIX/gh/issue-<n>.json; $FIX/issue-fail refuses it.
if [ "$1 $2" = "issue view" ]; then
  [ ! -f "$FIX/issue-fail" ] || { echo "gh: refused (induced)" >&2; exit 1; }
  q=""; prev=""; for a in "$@"; do case "$prev" in -q|--jq) q="$a" ;; esac; prev="$a"; done
  f="$FIX/gh/issue-$3.json"; [ -f "$f" ] || exit 0
  if [ -n "$q" ]; then jq -r "$q" "$f"; else cat "$f"; fi; exit
fi
[ "$1" = api ] || exit 0
f="$FIX/gh/api-$(printf '%s' "$ep" | tr '/?&=' '____').json"
[ -f "$f" ] || exit 1
cat "$f"
GH
chmod +x "$BIN/gh"

R=acme/widgets T=5 N=50
api() { printf '%s\n' "$2" > "$FIX/gh/api-$(printf '%s' "$1" | tr '/?&=' '____').json"; }
PERSON='{"login":"pm","type":"User"}'
BOT='{"login":"github-actions[bot]","type":"Bot"}'
HANDOFF='{"created_at":"2026-10-22T15:41:00Z","user":{"login":"pm","type":"User"},"body":"Handed off at 073c14a — pull request ready, auto-merge armed."}'
world() { # <ticket comments> <pr comments> <timeline> <pr json>
  api "repos/$R/issues/$T/comments?per_page=100" "$1"
  api "repos/$R/issues/$N/comments?per_page=100" "$2"
  api "repos/$R/pulls/$N/reviews?per_page=100" "[]"
  api "repos/$R/issues/$N/timeline?per_page=100" "$3"
  api "repos/$R/pulls/$N" "$4"
}
run() { out=$(bash "$P" check "$@" 2>&1); rc=$?; }
READY='{"number":50,"draft":false,"labels":[]}'
DRAFT='{"number":50,"draft":true,"labels":[]}'

echo "--- a PR a person put back to draft stops it, naming them and their words ---"
world "[$HANDOFF]" \
  '[{"created_at":"2026-10-22T17:32:12Z","user":'"$PERSON"',"body":"Back to draft: must not merge until the key is fixed."}]' \
  '[{"event":"ready_for_review","created_at":"2026-10-22T15:40:53Z","actor":'"$PERSON"'},{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$PERSON"'}]' \
  "$DRAFT"
run "$T" "$N"
want "stopped"                                  "1" "$rc"
want_in "who and when"                          'a person \(pm\) put this back to draft on 2026-10-22' "$out"
want_in "with their last comment"               'must not merge until the key is fixed' "$out"

echo "--- the bot's own convert_to_draft does not count ---"
world "[$HANDOFF]" '[]' \
  '[{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$BOT"'}]' "$DRAFT"
run "$T" "$N"
want "the bot's draft is no person's stop"      "0" "$rc"
want "and says nothing"                         "" "$out"

echo "--- nor does the driver's own account, named in driver.accounts ---"
jq '.driver = {accounts: ["driver-bot-user"]}' "$HARNESS_CFG_PATH" > "$FIX/h.json" && cp "$HARNESS_CFG_PATH" "$FIX/h.orig" && mv "$FIX/h.json" "$HARNESS_CFG_PATH"
world "[$HANDOFF]" '[]' \
  '[{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":{"login":"driver-bot-user","type":"User"}}]' "$DRAFT"
run "$T" "$N"
want "the driver's account is the machine"      "0" "$rc"
cp "$FIX/h.orig" "$HARNESS_CFG_PATH"

echo "--- a park's conversion the driver marked as its own is the machine's, on a shared login ---"
PARKMARK='{"created_at":"2026-10-22T17:32:11Z","user":'"$PERSON"',"body":"**Parked** by the driver: back to draft. <!-- harness:driver-draft --> <!-- harness:machine -->"}'
world "[$HANDOFF]" "[$PARKMARK]" \
  '[{"event":"ready_for_review","created_at":"2026-10-22T15:40:53Z","actor":'"$PERSON"'},{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$PERSON"'}]' "$DRAFT"
run "$T" "$N"
want "the driver's own park draft is no person's stop" "0" "$rc"
want "and says nothing"                         "" "$out"

echo "--- a person's draft still stops it when an older park mark is on the PR ---"
world "[$HANDOFF]" "[$PARKMARK"',{"created_at":"2026-10-22T19:00:05Z","user":'"$PERSON"',"body":"Not this one yet."}]' \
  '[{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$PERSON"'},{"event":"ready_for_review","created_at":"2026-10-22T18:00:00Z","actor":'"$PERSON"'},{"event":"convert_to_draft","created_at":"2026-10-22T19:00:00Z","actor":'"$PERSON"'}]' "$DRAFT"
run "$T" "$N"
want "the person's later draft stops it"        "1" "$rc"
want_in "naming them"                           'a person \(pm\) put this back to draft on 2026-10-22: Not this one yet' "$out"

echo "--- a person's Critical newer than the last hand-off stops it ---"
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"PM review of the data model:\n1. **Critical (lost data):** same-name colleagues fold into one key."}]' \
  '[]' '[]' "$READY"
run "$T" "$N"
want "stopped"                                  "1" "$rc"
want_in "naming the finding and where"          'pm named a blocking finding on #5 on 2026-10-22: 1. \*\*Critical \(lost data\)' "$out"

echo "--- the same Critical before the last hand-off is history ---"
world '[{"created_at":"2026-10-22T13:01:00Z","user":'"$PERSON"',"body":"**Critical (lost data):** same-name colleagues fold."},'"$HANDOFF"']' '[]' '[]' "$READY"
run "$T" "$N"
want "an older Critical the run already took up" "0" "$rc"
run "$T" "$N" --since 2026-10-22T12:00:00Z
want "unless the caller reads from earlier"     "1" "$rc"

echo "--- a count of none, a list of grades, and the driver's own words are not a stop ---"
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"Review: 0 Critical, 2 Minor. Critical: 0."},
  {"created_at":"2026-10-22T18:01:00Z","user":'"$PERSON"',"body":"Rule: Critical, Major and Minor all block."},
  {"created_at":"2026-10-22T18:02:00Z","user":'"$PERSON"',"body":"**Parked — ship refused.** critical file:1 Critical (lost data)"},
  {"created_at":"2026-10-22T18:03:00Z","user":'"$PERSON"',"body":"Follow-up: Critical (lost data) seen\n\n<!-- harness:machine -->"},
  {"created_at":"2026-10-22T18:04:00Z","user":'"$BOT"',"body":"Critical: the bot says so"}]' '[]' '[]' "$READY"
run "$T" "$N"
want "none of those stops it"                   "0" "$rc"
want "and nothing is said"                      "" "$out"


echo "--- a later PM answer that names no stop clears it ---"
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"**Critical (lost data):** fold."},
  {"created_at":"2026-10-22T19:00:00Z","user":'"$PERSON"',"body":"## PM answer (2026-10-22)\nFixed at abc1234; the key now carries memberUserId. Ship it."}]' '[]' '[{"event":"committed","committer":{"date":"2026-10-22T18:30:00Z"}}]' "$READY"
run "$T" "$N"
want "cleared by the person, the fix pushed after the finding" "0" "$rc"
# 2026-11-29: "## PM answer: Fix these in #21712, then ship" with nothing pushed was read as a
# clearing; the resumed run shipped and auto-merge took the Critical to develop.
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"**Critical (lost data):** fold."},
  {"created_at":"2026-10-22T19:00:00Z","user":'"$PERSON"',"body":"## PM answer\n**Fix these in #50, then ship.**"}]' '[]' '[]' "$READY"
run "$T" "$N"
want "a PM answer saying what to fix, with nothing pushed since, leaves it open" "1" "$rc"
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"**Critical (lost data):** fold."},
  {"created_at":"2026-10-22T19:00:00Z","user":'"$PERSON"',"body":"## PM answer\n**Fix these in #50, then ship.**"}]' '[]' '[{"event":"committed","committer":{"date":"2026-10-22T17:00:00Z"}}]' "$READY"
run "$T" "$N"
want "  and a commit from before the finding is not a fix of it" "1" "$rc"
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"**Critical (lost data):** fold."},
  {"created_at":"2026-10-22T19:00:00Z","user":'"$PERSON"',"body":"Thanks, looking."}]' '[]' '[]' "$READY"
run "$T" "$N"
want "but a comment that is not a clearing leaves it open" "1" "$rc"

echo "--- a Cleared or a PM answer never raises, and clears every finding before it ---"
# Live texts from a consuming project, 2026-10-23 (product name swapped): each refused ship by its own clearing.
CLEARED='Cleared: the Critical (a restored row losing the app'"'"'s checks and generation) is fixed in 31a7685c64. `appWords` now counts a row carrying a generationId or checks as the app'"'"'s words, so restoring it again keeps them. Ship.'
LIFT='**PM (merge-first until the release, Dom 22 Oct):** the sign-off hold is off and Dom reviews on UAT. Lifting `needs:human-approval`: merge develop in, push, arm auto-merge, ship. Only a Critical blocks.'
FIND='Critical: erasing one member deletes another'"'"'s facts'
c() { jq -nc --arg at "$1" --arg b "$2" --argjson u "$PERSON" '{created_at: $at, user: $u, body: $b}'; }
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$CLEARED")]" '[]' '[]' "$READY"
run "$T" "$N"
want "the #12749 Cleared on its own raises nothing" "0" "$rc"
want "and says nothing"                          "" "$out"
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$LIFT")]" '[]' '[]' "$READY"
run "$T" "$N"
want "the #11331 hold-lift note raises nothing"  "0" "$rc"
for m in 'only a Critical blocks' 'no Critical here' 'the Critical is fixed' 'a Critical still blocks' 'fix the Critical in this PR'; do
  world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "Note: $m.")]" '[]' '[]' "$READY"
  run "$T" "$N"
  want "a mention is not a grade: $m"            "0" "$rc"
done
for g in "$FIND" '[Critical] erasing one member' 'Critical — erasing one member' 'grade: Critical, erasing one member' '1. **Critical (lost data):** fold'; do
  world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$g")]" '[]' '[]' "$READY"
  run "$T" "$N"
  want "an affirmative grade blocks: $g"         "1" "$rc"
done
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$FIND"),$(c 2026-10-22T19:00:00Z "$CLEARED")]" '[]' '[]' "$READY"
run "$T" "$N"
want "a Cleared after a Critical clears it"      "0" "$rc"
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$CLEARED"),$(c 2026-10-22T19:00:00Z "$FIND")]" '[]' '[]' "$READY"
run "$T" "$N"
want "a Critical after a Cleared blocks again"   "1" "$rc"
want_in "naming the later finding"               "pm named a blocking finding on #5 on 2026-10-22: $FIND" "$out"
world "[$HANDOFF,$(c 2026-10-22T19:00:00Z "  ## **PM answer** (2026-10-22)
The Critical: a restore drops the gate's findings — fixed. Ship.")]" \
  "[$(c 2026-10-22T18:00:00Z "$FIND")]" '[{"event":"committed","committer":{"date":"2026-10-22T18:30:00Z"}}]' "$READY"
run "$T" "$N"
want "a PM answer on the ticket clears the PR's older Critical, and raises none itself" "0" "$rc"

echo "--- a PM answer that lists findings is a brief, never a clearance ---"
# 2026-11-29: "## PM answer: Fix these in #21712, then ship" listed a Critical and four
# Majors; a commit after the review's finding (a merge of the trunk) made it the clearing.
BRIEF='## PM answer
**Fix these in #50, then ship.**

1. **Critical:** the crop goes through the edit guard.
2. the held press is answered as held: THE-LAST-LINE.'
REALPUSH='{"event":"committed","message":"fix: one red test","parents":[{"sha":"a"}],"committer":{"date":"2026-10-22T19:30:00Z"}}'
world "[$HANDOFF,$(c 2026-10-22T19:00:00Z "$BRIEF")]" "[$(c 2026-10-22T18:00:00Z "$FIND")]" "[$REALPUSH]" "$READY"
run "$T" "$N"
want "it does not clear the finding before it, even with a commit pushed since" "1" "$rc"
want_in "the earlier finding still stands"       "pm named a blocking finding on PR #50 on 2026-10-22: $FIND" "$out"
want_in "and the answer's own finding stands beside it" 'pm named a blocking finding on #5 on 2026-10-22: 1. \*\*Critical:\*\* the crop' "$out"
world "[$HANDOFF,$(c 2026-10-22T19:00:00Z "$BRIEF"),$(c 2026-10-22T20:00:00Z "Cleared: read the fix, both are in.")]" "[$(c 2026-10-22T18:00:00Z "$FIND")]" "[$REALPUSH]" "$READY"
run "$T" "$N"
want "a later Cleared clears the brief and what it answered" "0" "$rc"
world "[$HANDOFF,$(c 2026-10-22T19:00:00Z "$BRIEF"),$(c 2026-10-22T20:00:00Z "## PM answer
Read the fix. Ship.")]" "[$(c 2026-10-22T18:00:00Z "$FIND")]" "[$REALPUSH]" "$READY"
run "$T" "$N"
want "so does a later answer that lists none, with a commit after the brief" "0" "$rc"
world "[$HANDOFF,$(c 2026-10-22T19:00:00Z "## PM answer
The Critical: a restore drops the gate's findings — fixed. Ship.")]" "[$(c 2026-10-22T18:00:00Z "$FIND")]" "[$REALPUSH]" "$READY"
run "$T" "$N"
want "an answer that only mentions the Critical in a sentence is still a clearing" "0" "$rc"

echo "--- a merge of another branch is not the commit after the finding ---"
PLAIN='## PM answer
Fix it in #50, then ship.'
for m in "Merge branch 'develop' into tkt-5/work" "Merge remote-tracking branch 'origin/develop' into tkt-5/work"; do
  world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$FIND"),$(c 2026-10-22T19:00:00Z "$PLAIN")]" '[]' \
    "[$(jq -nc --arg m "$m" '{event:"committed", message:$m, parents:[{sha:"a"}], committer:{date:"2026-10-22T19:30:00Z"}}')]" "$READY"
  run "$T" "$N"
  want "by its message: ${m%% into*}"            "1" "$rc"
done
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$FIND"),$(c 2026-10-22T19:00:00Z "$PLAIN")]" '[]' \
  '[{"event":"committed","message":"take the trunk","parents":[{"sha":"a"},{"sha":"b"}],"committer":{"date":"2026-10-22T19:30:00Z"}}]' "$READY"
run "$T" "$N"
want "or by its two parents"                     "1" "$rc"
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$FIND"),$(c 2026-10-22T19:00:00Z "$PLAIN")]" '[]' \
  "[$(jq -nc '{event:"committed", message:"Merge branch x into y", parents:[{sha:"a"},{sha:"b"}], committer:{date:"2026-10-22T19:30:00Z"}}'),$REALPUSH]" "$READY"
run "$T" "$N"
want "a real commit beside the merge is one"     "0" "$rc"

echo "--- findings: the blocking findings in full, with check's exit codes ---"
fd() { out=$(bash "$P" findings "$@" 2>/dev/null); rc=$?; }
LONG="A second review of this change.

1. **Major —** the chat says Done with nothing scheduled.
2. **Critical — the crop finds the picture by id only.** $(printf 'x%.0s' $(seq 1 300))
3. **Major —** the last one, far past 240 characters: THE-LAST-FINDING."
world "[$HANDOFF,$(c 2026-10-22T19:00:00Z "$BRIEF")]" "[$(c 2026-10-22T18:00:00Z "$LONG")]" '[]' '{"number":50,"draft":true,"labels":[{"name":"do-not-merge"}]}'
fd "$T" "$N"
want "some stand"                                "1" "$rc"
want "one JSON object a line, oldest first"      "PR #50|#5" "$(printf '%s\n' "$out" | jq -r .where | paste -sd'|' -)"
want "who, when and the line that grades it"     "pm 2026-10-22T18:00:00Z 2. **Critical — the crop finds the picture by id only.**" \
  "$(printf '%s\n' "$out" | jq -rs '.[0] | "\(.login) \(.at) \(.line[0:56])"')"
want "the whole comment, not 240 characters of one line" "$LONG" "$(printf '%s\n' "$out" | jq -rs '.[0].body')"
want_in "the brief whole too"                    'THE-LAST-LINE' "$(printf '%s\n' "$out" | jq -rs '.[1].body')"
want_not_in "only findings: a label is check's to report" 'do-not-merge' "$out"
run "$T" "$N"
want_in "check still says the label"             '`do-not-merge` label' "$out"
world "[$HANDOFF,$(c 2026-10-22T18:00:00Z "$FIND"),$(c 2026-10-22T19:00:00Z "Cleared: fixed.")]" '[]' '[]' "$READY"
fd "$T" "$N"
want "none stands: 0, and nothing said"          "0:" "$rc:$out"
rm -f "$FIX/gh/api-repos_acme_widgets_issues_50_timeline_per_page_100.json"
fd "$T" "$N"
want "unread is 2, never none"                   "2" "$rc"

echo "--- a review on the PR counts like a comment ---"
world "[$HANDOFF]" '[]' '[]' "$READY"
api "repos/$R/pulls/$N/reviews?per_page=100" '[{"submitted_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"Critical: erasing one member deletes another'"'"'s facts."}]'
run "$T" "$N"
want "stopped"                                  "1" "$rc"
want_in "on the review"                         'a review on PR #50' "$out"

echo "--- do-not-merge stops it; the label name is labels.doNotMerge ---"
world "[$HANDOFF]" '[]' '[]' '{"number":50,"draft":false,"labels":[{"name":"do-not-merge"}]}'
run "$T" "$N"
want "stopped"                                  "1" "$rc"
want_in "naming the label"                      '`do-not-merge` label' "$out"
jq '.labels.doNotMerge = "hold:dnm"' "$HARNESS_CFG_PATH" > "$FIX/h.json" && mv "$FIX/h.json" "$HARNESS_CFG_PATH"
run "$T" "$N"
want "another project's name for it is read"   "0" "$rc"
world "[$HANDOFF]" '[]' '[]' '{"number":50,"draft":false,"labels":[{"name":"hold:dnm"}]}'
run "$T" "$N"
want "and stops on its own name"                "1" "$rc"
cp "$FIX/h.orig" "$HARNESS_CFG_PATH"

echo "--- unreadable is never clear ---"
world "[$HANDOFF]" '[]' '[]' "$READY"
rm -f "$FIX/gh/api-repos_acme_widgets_issues_50_timeline_per_page_100.json"
run "$T" "$N"
want "a timeline that cannot be read"           "2" "$rc"
rm -f "$FIX/gh/api-repos_acme_widgets_issues_5_comments_per_page_100.json"
run "$T"
want "ticket comments that cannot be read"      "2" "$rc"

echo "--- the ticket alone, with no pull request yet ---"
world "[$HANDOFF"',{"created_at":"2026-10-22T18:00:00Z","user":'"$PERSON"',"body":"Critical: lost data."}]' '[]' '[]' "$READY"
run "$T"
want "a Critical on the ticket stops it"        "1" "$rc"

echo "--- the PM-track label: on before the PR was opened it is the PM's own work; on after, the PM took it over ---"
TRACK=$(jq -r '.labels.pmTrack' "$HARNESS_CFG_PATH")
cp "$HARNESS_CFG_PATH" "$FIX/h.track"
jq --arg l "$TRACK" '.labels.decision = [$l, "needs:later"]' "$FIX/h.track" > "$HARNESS_CFG_PATH"
tracked() { # <label put on at> <the PR> [<a second label>]
  jq -n --arg l "$TRACK" --arg m "${3:-}" '{number: 5, labels: [{name: $l}, (if $m == "" then empty else {name: $m} end)]}' > "$FIX/gh/issue-5.json"
  world "[$HANDOFF]" '[]' '[]' "$2"
  api "repos/$R/issues/$T/timeline?per_page=100" "$(jq -nc --arg l "$TRACK" --arg at "$1" --arg m "${3:-}" \
    '[{event: "labeled", label: {name: $l}, actor: {login: "pm"}, created_at: $at}]
     + (if $m == "" then [] else [{event: "labeled", label: {name: $m}, actor: {login: "pm"}, created_at: $at}] end)')"
}
OPENED='{"number":50,"draft":false,"labels":[],"created_at":"2026-12-14T13:49:10Z"}'
tracked 2026-12-10T09:14:01Z "$OPENED"
run "$T" "$N"
want "the PM's own PR is not stopped"            "0" "$rc"
want "and nothing is said"                       "" "$out"
run "$T"
want "the ticket alone still holds"              "1" "$rc"
tracked 2026-12-10T09:14:01Z "$OPENED" needs:later
run "$T" "$N"
want "another hold beside it still stops"        "1" "$rc"
want_in "and is the one named"                   '^needs:later put on by pm' "$out"
tracked 2026-12-14T14:00:00Z "$OPENED"
run "$T" "$N"
want "put on after the PR was opened, it stops"  "1" "$rc"
want_in "naming it"                              "^$TRACK put on by pm at 2026-12-14T14:00:00Z\$" "$out"
tracked 2026-12-10T09:14:01Z "$READY"
run "$T" "$N"
want "a PR with no readable opening time stays stopped" "1" "$rc"
cp "$FIX/h.track" "$HARNESS_CFG_PATH"
api "repos/$R/issues/$T/timeline?per_page=100" '[]'

echo "--- a person's hold label on the ticket stops it, naming the label, who and when ---"
world "[$HANDOFF]" '[]' '[]' "$READY"
printf '{"number":5,"labels":[{"name":"status:claimed"},{"name":"needs:owner-decision"}]}\n' > "$FIX/gh/issue-5.json"
api "repos/$R/issues/$T/timeline?per_page=100" '[{"event":"labeled","label":{"name":"needs:owner-decision"},"actor":{"login":"dom"},"created_at":"2026-11-14T10:00:00Z"}]'
run "$T"
want "held, with no pull request"               "1" "$rc"
want_in "it names the label, who and when"      '^needs:owner-decision put on by dom at 2026-11-14T10:00:00Z$' "$out"
printf '{"number":5,"labels":[{"name":"status:claimed"}]}\n' > "$FIX/gh/issue-5.json"
run "$T"
want "nothing held"                             "0" "$rc"
: > "$FIX/issue-fail"
run "$T"
want "a hold that cannot be read is no clear"   "2" "$rc"
rm -f "$FIX/issue-fail" "$FIX/gh/issue-5.json"

echo "--- drafted: the draft stop alone, from one timeline read ---"
dr() { out=$(bash "$P" drafted "$@" 2>&1); rc=$?; }
api "repos/$R/issues/$N/timeline?per_page=100" '[{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$PERSON"'}]'
: > "$GH_LOG"; dr "$N"
want "a person's conversion is a person's draft" "0" "$rc"
want_in "naming who and when"                   'a person \(pm\) put PR #50 back to draft on 2026-10-22' "$out"
want "one read, the timeline"                   "1" "$(grep -c . "$GH_LOG")"
api "repos/$R/issues/$N/timeline?per_page=100" '[{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$BOT"'}]'
dr "$N"
want "the bot's conversion is not"              "1" "$rc"
api "repos/$R/issues/$N/timeline?per_page=100" '[{"event":"convert_to_draft","created_at":"2026-10-22T10:00:00Z","actor":'"$PERSON"'},{"event":"ready_for_review","created_at":"2026-10-22T11:00:00Z","actor":'"$PERSON"'},{"event":"convert_to_draft","created_at":"2026-10-22T12:00:00Z","actor":'"$BOT"'}]'
dr "$N"
want "the last conversion decides"              "1" "$rc"
api "repos/$R/issues/$N/timeline?per_page=100" '[]'
dr "$N"
want "a draft never converted (opened as one) is the machine's" "1" "$rc"
rm -f "$FIX/gh/api-repos_acme_widgets_issues_50_timeline_per_page_100.json"
dr "$N"
want "an unread timeline is unread, never clear" "2" "$rc"

echo "--- drafted honours the driver's own draft mark too ---"
api "repos/$R/issues/$N/timeline?per_page=100" '[{"event":"convert_to_draft","created_at":"2026-10-22T17:32:10Z","actor":'"$PERSON"'},{"event":"commented","created_at":"2026-10-22T17:32:11Z","user":'"$PERSON"',"body":"**Parked** by the driver: back to draft. <!-- harness:driver-draft --> <!-- harness:machine -->"}]'
dr "$N"
want "a marked park conversion is the driver's" "1" "$rc"

echo "--- an old driver draft, from before the mark: a live PR's timeline (#10673) ---"
# 26 Sep: the driver, on the PM's shared login, posted "## Parked — …", disarmed
# auto-merge and converted 9 seconds later, with no mark; 0.7.230 counted it a person's
# draft, so it was never repaired. The next comments are a sweep's and the driver's.
MK='{"login":"shared-pm","type":"User"}'
ev() { jq -nc --arg e "$1" --arg at "$2" --argjson u "$3" --arg b "${4:-}" \
  'if $e == "commented" then {event:$e, created_at:$at, user:$u, actor:$u, body:$b} else {event:$e, created_at:$at, actor:$u} end'; }
TL10673=$(jq -sc . <<EOF
$(ev commented 2026-09-26T02:33:01Z "$MK" "Handed off at 7684bd804399c28f6e46a4ecb210de1edfedf913 — the red was the attestation fingerprint, not the code")
$(ev commented 2026-09-26T03:19:43Z "$MK" "## The bounce, split three ways — one is develop's, two are one gate bug")
$(ev commented 2026-09-26T17:09:16Z "$MK" "## Parked — the re-gate that was meant to clear the red returned SPIT-BACK, on a blocker I then confirmed by hand")
$(ev auto_merge_disabled 2026-09-26T17:09:24Z "$MK")
$(ev convert_to_draft 2026-09-26T17:09:25Z "$MK")
$(ev commented 2026-09-27T17:22:51Z "$MK" "The design page this PR links (https://claude.ai/artifact/x, 'Voice Picker Fix') was deleted on 2026-09-27.")
$(ev commented 2026-10-22T23:54:26Z "$MK" "**Warning, not blocking — report-only until the release.** The evidence this pull request is missing, at \`1ee385838\`:")
EOF
)
api "repos/$R/issues/$N/timeline?per_page=100" "$TL10673"
dr "$N"
want "#10673 is the driver's draft"             "1" "$rc"
want "and says nothing"                         "" "$out"
world "[]" "$(jq -c '[.[] | select(.event == "commented")]' <<<"$TL10673")" "$TL10673" "$DRAFT"
run "$T" "$N"
want "check reads it the same"                  "0" "$rc"
api "repos/$R/issues/$N/timeline?per_page=100" "$(jq -c 'map(select((.body // "") | test("Parked") | not))' <<<"$TL10673")"
dr "$N"
want "without the park comment it is a person's" "0" "$rc"

echo "--- a person's draft with their own comment around it is still a person's ---"
OLDPARK=$(ev commented 2026-10-22T17:30:00Z "$PERSON" "**Parked** — the build step ran out of turns.")
CONV=$(ev convert_to_draft 2026-10-22T17:32:10Z "$PERSON")
for said in "2026-10-22T17:32:40Z|Back to draft: the key folds two colleagues." \
            "2026-10-22T17:31:30Z|Drafting this, not ready." \
            "2026-10-22T18:10:00Z|Holding: Dom wants to see it first."; do
  tl=$(jq -sc . <<<"$OLDPARK
$CONV
$(ev commented "${said%%|*}" "$PERSON" "${said#*|}")")
  api "repos/$R/issues/$N/timeline?per_page=100" "$tl"
  dr "$N"
  want "a person's comment at ${said%%|*} keeps it theirs" "0" "$rc"
  world "[]" "$(jq -c '[.[] | select(.event == "commented")]' <<<"$tl")" "$tl" "$DRAFT"
  run "$T" "$N"
  want "and check stops on it"                  "1" "$rc"
done
api "repos/$R/issues/$N/timeline?per_page=100" "$(jq -sc . <<<"$(ev commented 2026-10-22T17:30:00Z '{"login":"someone-else","type":"User"}' "**Parked** — out of turns.")
$CONV")"
dr "$N"
want "a park comment by another login does not cover it" "0" "$rc"
api "repos/$R/issues/$N/timeline?per_page=100" "$(jq -sc . <<<"$(ev commented 2026-10-22T16:00:00Z "$PERSON" "**Parked** — out of turns.")
$CONV")"
dr "$N"
want "nor does a park comment from an hour before" "0" "$rc"

echo "--- a ticket with a long history is read, not refused (a real ticket: 598 comments, 2.7 MB) ---"
# Passed to jq as argv, a history over the OS argument limit (1 MB on macOS) failed as
# "could not read what GitHub answered": ship held, the run requeued as a repair, and the
# PR was closed and rebuilt fresh three times with nothing wrong with it.
big=$(python3 -c 'import json; print(json.dumps([{"created_at":"2026-10-2%dT0%d:00:00Z" % (i%9, i%9),"user":{"login":"github-actions[bot]","type":"Bot"},"body":"## Nightly full suite is red\n"+"x"*4000} for i in range(400)]))')
world "$big" '[]' '[]' "$READY"
run "$T" "$N"
want "a 1.6 MB history is read: nothing stops it"  "0" "$rc"
want_not_in "and it is not an unread"            'could not read' "$out"
world "$big" '[{"created_at":"2026-10-30T10:00:00Z","user":'"$PERSON"',"body":"Critical: the key is shared across members."}]' '[]' "$READY"
run "$T" "$N"
want "a person's Critical behind it still stops it" "1" "$rc"

echo "--- every comment the harness posts carries the machine marker ---"
: > "$GH_LOG"
( . "$HERE/toolkit-env.sh" && . "$HERE/gh-batch.sh" && gh_call issue comment 5 --repo "$R" --body "Critical: the driver's own words" ) >/dev/null 2>&1
want_in "a --body comment is marked"            '<!-- harness:machine -->' "$(cat "$GH_LOG")"
printf 'from a file\n' > "$FIX/body.md"; : > "$GH_LOG"
cat > "$BIN/gh-cat" <<'GC'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
prev=""; for a in "$@"; do [ "$prev" = --body-file ] && cat "$a" >> "$GH_LOG"; prev="$a"; done
GC
chmod +x "$BIN/gh-cat"
( . "$HERE/toolkit-env.sh" && . "$HERE/gh-batch.sh" && GH_BATCH_BIN="$BIN/gh-cat" SWARM_GH="$BIN/gh-cat" gh_call pr comment 50 --repo "$R" --body-file "$FIX/body.md" ) >/dev/null 2>&1
want_in "a --body-file comment is marked"       'harness:machine' "$(cat "$GH_LOG")"
want "and the caller's file is left as it was"  "from a file" "$(cat "$FIX/body.md")"
: > "$GH_LOG"
( . "$HERE/toolkit-env.sh" && . "$HERE/gh-batch.sh" && gh_call issue comment 5 --repo "$R" --body $'Approved.\n<!-- approval-head:0123456789012345678901234567890123456789 -->' ) >/dev/null 2>&1
want_in "a closing marker stays the last line"  'harness:machine -->.<!-- approval-head:[0-9a-f]{40} -->$' "$(tr '\n' '.' < "$GH_LOG" | sed 's/\.$//')"
: > "$GH_LOG"
( . "$HERE/toolkit-env.sh" && . "$HERE/gh-batch.sh" && gh_call issue edit 5 --repo "$R" --body "an issue body" ) >/dev/null 2>&1
want_not_in "an issue's own body is not marked" 'harness:machine' "$(cat "$GH_LOG")"
: > "$GH_LOG"
( . "$HERE/toolkit-env.sh" && . "$HERE/gh-batch.sh" && gh_call api "repos/$R/issues/5/comments" -X POST -f body="**Warning, not blocking** the driver's words" ) >/dev/null 2>&1
want_in "a comment posted through gh api is marked" 'harness:machine' "$(cat "$GH_LOG")"
: > "$GH_LOG"
( . "$HERE/toolkit-env.sh" && . "$HERE/gh-batch.sh" && gh_call api "repos/$R/issues" -X POST -f title=t -f body="a new issue's body" ) >/dev/null 2>&1
want_not_in "an issue created through gh api is not" 'harness:machine' "$(cat "$GH_LOG")"
# The evidence warning's own words carry it, whichever gh posts them.
( export DRIVER_EVIDENCE_WARN_LEDGER="$FIX/ev-warn.tsv"
  . "$HERE/../driver/driver-env.sh" && . "$HERE/../driver/facts.sh" || exit 1
  driver_state_set() { :; }; driver_say() { :; }
  swarm_gh() { printf '%s\n' "$@" > "$FIX/ev-warn.args"; }
  _driver_evidence_warn 701 "$FIX" 42 "- capture /home at 390px" ) >/dev/null 2>&1
want_in "the evidence warning on a PR carries the marker" '<!-- harness:machine -->' "$(cat "$FIX/ev-warn.args" 2>/dev/null)"

suite_end "$FAILED"
