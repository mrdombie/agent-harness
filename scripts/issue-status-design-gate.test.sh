#!/usr/bin/env bash
# issue-status-design-gate.test.sh — a ticket built on a design goes ready only when
# that design carries a cold-review line that covers what the design touches.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset HARNESS_DESIGN_REVIEW_WAIVED
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
IS="$HERE/issue-status.sh"
CFG="$REPO/.claude/harness.json"

gate() { # on|off [labels…]
  local on=false; [ "$1" = on ] && on=true; shift
  jq --argjson on "$on" --arg l "$*" \
    '.design.reviewGate = {enabled: $on, labels: ($l | split(" ") | map(select(length>0)))}' \
    "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
}
# A ticket with a body: step <n> <labels> <body>
step() {
  fix_issue "$1" OPEN "$2"
  jq --arg b "$3" '.body = $b' "$FIX/gh/issue-$1.json" > "$FIX/gh/issue-$1.json.tmp" \
    && mv "$FIX/gh/issue-$1.json.tmp" "$FIX/gh/issue-$1.json"
}
# One design comment, fetched by id: design <id> <body>
design() {
  jq -n --arg b "$2" '{body: $b}' > "$FIX/gh/api-repos_acme_widgets_issues_comments_$1.json"
}
# The programme ticket's comments, in order: programme <n> <id> <body> [<id> <body>]…
programme() {
  local n=$1 arr='[]'; shift
  while [ $# -gt 1 ]; do
    arr=$(jq -c --argjson id "$1" --arg u "https://github.com/acme/widgets/issues/$n#issuecomment-$1" --arg b "$2" \
      '. + [{id: $id, html_url: $u, body: $b}]' <<<"$arr"); shift 2
  done
  printf '%s\n' "$arr" > "$FIX/gh/api-repos_acme_widgets_issues_${n}_comments_per_page_100.json"
}
# The same, as GitHub pages it: programme_paged <n> <page-1 json array> <page-2 json array>
programme_paged() {
  printf '%s\n%s\n' "$2" "$3" > "$FIX/gh/api-repos_acme_widgets_issues_${1}_comments_per_page_100.json"
}
edits() { grep -c "^issue edit $1 " "$GH_LOG"; }
LINK='Step of #900. Design: https://github.com/acme/widgets/issues/900#issuecomment-777'
FOUR='senior · architect · principal · patterns'

echo "--- gate on: a linked design with no review line is refused, and nothing is edited ---"
gate on; : > "$GH_LOG"
step 601 "status:gated" "$LINK"
design 777 $'## Design A\n\n**Touches:** none\n\nThe model.'
programme 900 777 $'## Design A\n\n**Touches:** none\n\nThe model.'
out=$(bash "$IS" set 601 status:ready 2>&1); rc=$?
want "refused with its own exit code" 3 "$rc"
want_in "the message names the missing line" 'Reviewed:' "$out"
want_in "and says how to get one" 'cold' "$out"
want "no edit was made" 0 "$(edits 601)"

echo "--- gate on: the same design with a review line covering it goes ready ---"
: > "$GH_LOG"
design 777 $'## Design A\n\n**Touches:** none\n**Reviewed:** '"$FOUR"$' on 2026-12-10\n\nThe model.'
bash "$IS" set 601 status:ready 2>/dev/null; want "it succeeds" 0 "$?"
want "one edit" 1 "$(edits 601)"

echo "--- the absence, planted: delete the review line again and it is refused again ---"
: > "$GH_LOG"; step 601 "status:gated" "$LINK"
design 777 $'## Design A\n\n**Touches:** none\n\nThe model.'
bash "$IS" set 601 status:ready 2>/dev/null; want "refused" 3 "$?"
want "no edit" 0 "$(edits 601)"

echo "--- a wrong value: a review line with no date, or missing one of the four, is not a review ---"
: > "$GH_LOG"
design 777 $'**Touches:** none\n**Reviewed:** '"$FOUR"
bash "$IS" set 601 status:ready 2>/dev/null; want "no date refused" 3 "$?"
design 777 $'**Touches:** none\n**Reviewed:** senior · architect · principal on 2026-12-10'
out=$(bash "$IS" set 601 status:ready 2>&1); want "three of four refused" 3 "$?"
want_in "the missing reviewer is named" 'patterns' "$out"

echo "--- touches personal-data: the review must name privacy ---"
: > "$GH_LOG"
design 777 $'**Touches:** personal-data · background\n**Reviewed:** '"$FOUR"$' · operations on 2026-12-10'
out=$(bash "$IS" set 601 status:ready 2>&1); want "refused without privacy" 3 "$?"
want_in "privacy is named as missing" 'privacy' "$out"
want_not_in "operations was there and is not named" 'operations' "$(printf '%s\n' "$out" | grep -i missing)"
design 777 $'**Touches:** personal-data · background\n**Reviewed:** '"$FOUR"$' · privacy · operations on 2026-12-10'
bash "$IS" set 601 status:ready 2>/dev/null; want "passes with both" 0 "$?"

echo "--- a later comment on the programme that corrects the design carries the review ---"
: > "$GH_LOG"; step 602 "status:gated" "$LINK"
design 777 $'## Design A\n\nThe model, never reviewed.'
programme 900 777 $'## Design A\n\nThe model, never reviewed.' \
  888 $'## Design H: corrections. Where H and design A disagree, H wins.\n\n**Touches:** personal-data\n**Reviewed:** '"$FOUR"$' · privacy on 2026-12-10'
bash "$IS" set 602 status:ready 2>/dev/null; want "the correcting comment's review counts" 0 "$?"
: > "$GH_LOG"; step 602 "status:gated" "$LINK"
programme 900 888 $'## An earlier note that wins nothing over A.\n\n**Reviewed:** '"$FOUR"$' on 2026-12-01' \
  777 $'## Design A\n\nThe model, never reviewed.'
bash "$IS" set 602 status:ready 2>/dev/null; want "a comment BEFORE the design does not" 3 "$?"
: > "$GH_LOG"
programme 900 777 $'## Design A\n\nThe model, never reviewed.' \
  888 $'A passing remark.\n\n**Reviewed:** '"$FOUR"$' on 2026-12-10'
bash "$IS" set 602 status:ready 2>/dev/null; want "a later comment that does not say it corrects does not" 3 "$?"

echo "--- the correcting comment is on the second page of the ticket's comments ---"
: > "$GH_LOG"; step 620 "status:gated" "$LINK"
design 777 $'## Design A\n\nThe model, never reviewed.'
P1=$(jq -nc '[{id: 777, html_url: "https://github.com/acme/widgets/issues/900#issuecomment-777", body: "## Design A"}]')
P2=$(jq -nc --arg b $'## Design H. Where H and design A disagree, H wins.\n\n**Reviewed:** '"$FOUR"$' on 2026-12-10' \
  '[{id: 888, html_url: "https://github.com/acme/widgets/issues/900#issuecomment-888", body: $b}]')
programme_paged 900 "$P1" "$P2"
bash "$IS" set 620 status:ready 2>/dev/null; want "a review on page two counts" 0 "$?"
want_in "every page was asked for" 'api repos/acme/widgets/issues/900/comments\?per_page=100 --paginate' "$(cat "$GH_LOG")"
: > "$GH_LOG"; step 620 "status:gated" "$LINK"
programme_paged 900 "$P1" '[{"id": 889, "html_url": "x#issuecomment-889", "body": "nothing here"}]'
bash "$IS" set 620 status:ready 2>/dev/null; want "two pages with no review still refuse" 3 "$?"

echo "--- two designs linked: both must be reviewed ---"
: > "$GH_LOG"
step 603 "status:gated" 'Designs: https://github.com/acme/widgets/issues/900#issuecomment-777 and https://github.com/acme/widgets/issues/900#issuecomment-778'
design 777 $'**Reviewed:** '"$FOUR"$' on 2026-12-10'
design 778 $'## Design E, unreviewed'
programme 900 777 x 778 y
out=$(bash "$IS" set 603 status:ready 2>&1); want "one unreviewed design refuses" 3 "$?"
want_in "it names which" 'issuecomment-778' "$out"

echo "--- a design file in the repo is read the same way ---"
: > "$GH_LOG"; step 604 "status:gated" 'Design: docs/architecture/widgets.md'
printf '# Widgets\n\n**Touches:** none\n' > "$FIX/gh/api-repos_acme_widgets_contents_docs_architecture_widgets.md.json"
bash "$IS" set 604 status:ready 2>/dev/null; want "unreviewed file refused" 3 "$?"
printf '# Widgets\n\n**Touches:** none\n**Reviewed:** %s on 2026-12-10\n' "$FOUR" \
  > "$FIX/gh/api-repos_acme_widgets_contents_docs_architecture_widgets.md.json"
bash "$IS" set 604 status:ready 2>/dev/null; want "reviewed file passes" 0 "$?"

echo "--- a ticket with no design link is untouched ---"
: > "$GH_LOG"; step 605 "status:gated" 'Fix the typo on the settings page.'
bash "$IS" set 605 status:ready 2>/dev/null; want "it succeeds" 0 "$?"
want "one edit" 1 "$(edits 605)"
want "no design was fetched" 0 "$(grep -c '^api ' "$GH_LOG")"

echo "--- a ticket wearing the configured label and naming no design is refused ---"
gate on project:architecture; : > "$GH_LOG"
step 606 "status:gated,project:architecture" 'Move the writes onto the owner.'
out=$(bash "$IS" set 606 status:ready 2>&1); want "refused" 3 "$?"
want_in "it asks for the Design line" 'Design:' "$out"
gate on

echo "--- gate off (the default): nothing is checked ---"
gate off; : > "$GH_LOG"
step 607 "status:gated" "$LINK"; design 777 'unreviewed'
bash "$IS" set 607 status:ready 2>/dev/null; want "it succeeds" 0 "$?"
want "no design was fetched" 0 "$(grep -c '^api ' "$GH_LOG")"
jq 'del(.design)' "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"; : > "$GH_LOG"
step 608 "status:gated" "$LINK"
bash "$IS" set 608 status:ready 2>/dev/null; want "no config at all: it succeeds" 0 "$?"

echo "--- only the move TO ready from before the build is gated ---"
gate on; : > "$GH_LOG"; design 777 'unreviewed'; programme 900 777 'unreviewed'
step 609 "status:claimed" "$LINK"
bash "$IS" set 609 status:ready 2>/dev/null; want "a released claim goes back to ready" 0 "$?"
step 610 "status:ready,status:in-review" "$LINK"
bash "$IS" set 610 status:ready 2>/dev/null; want "already ready: not re-judged" 0 "$?"
step 611 "status:ready" "$LINK"
bash "$IS" set 611 status:gated 2>/dev/null; want "any other status is never gated" 0 "$?"

echo "--- gh cannot answer: it fails closed ---"
: > "$GH_LOG"; step 612 "status:gated" 'Design: https://github.com/acme/widgets/issues/900#issuecomment-999'
out=$(bash "$IS" set 612 status:ready 2>&1); rc=$?
want "an unreadable design refuses" 1 "$rc"
want_in "and says it could not be read" 'could not read' "$out"
want "no edit" 0 "$(edits 612)"

echo "--- a person's waiver, in the environment, lets it through and says so ---"
: > "$GH_LOG"; step 613 "status:gated" "$LINK"; design 777 'unreviewed'; programme 900 777 'unreviewed'
out=$(HARNESS_DESIGN_REVIEW_WAIVED=1 bash "$IS" set 613 status:ready 2>&1); want "it succeeds" 0 "$?"
want_in "the waiver is printed" 'waived' "$out"
want "nothing in the kit sets the waiver" 0 \
  "$(grep -rlE '(export |^[[:space:]]*)HARNESS_DESIGN_REVIEW_WAIVED=' "$HERE/.." --include='*.sh' --include='*.md' 2>/dev/null \
      | grep -v '\.test\.sh$' | grep -c .)"

echo "--- the standing rules say it ---"
R=$(cat "$HERE/../rules/standing-rules.md")
want_in "reviewed cold before ready" 'reviewed cold before any step built on it goes ready' "$R"
want_in "the review line is what the gate reads" 'Reviewed:' "$R"

suite_end "$FAILED"
