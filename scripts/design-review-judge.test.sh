#!/usr/bin/env bash
# design-review-judge.test.sh — the server-side seat of the ready gate: a ready label
# that arrived by any route comes off when the design was not reviewed, once, and the
# workflow and issue-status.sh run ONE implementation of the judgement.
# (The judgement's own cases are in issue-status-design-gate.test.sh.)
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset HARNESS_DESIGN_REVIEW_WAIVED
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
J="$HERE/design-review-judge.sh"
CFG="$REPO/.claude/harness.json"
gate() { # <jq object for design.reviewGate>
  jq --argjson g "$1" '.design.reviewGate = $g' "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
}
step() { # <n> <labels> <body>
  fix_issue "$1" OPEN "$2"
  jq --arg b "$3" '.body = $b' "$FIX/gh/issue-$1.json" > "$FIX/gh/issue-$1.json.tmp" \
    && mv "$FIX/gh/issue-$1.json.tmp" "$FIX/gh/issue-$1.json"
}
design() { jq -n --arg b "$2" '{body: $b}' > "$FIX/gh/api-repos_acme_widgets_issues_comments_$1.json"; }
events() { printf '%s\n' "$2" > "$FIX/gh/api-repos_acme_widgets_issues_${1}_events_per_page_100.json"; }
# The gh whose label edits stick: the second run has to see what the first one left.
enforce() { SWARM_GH="$BIN/gh-labels" bash "$J" enforce "$@" --repo acme/widgets; }
LINK='Step of #900. Design: https://github.com/acme/widgets/issues/900#issuecomment-777'
FOUR='senior · architect · principal · patterns'
printf '[]\n' > "$FIX/gh/api-repos_acme_widgets_issues_900_comments_per_page_100.json"

echo "--- an unreviewed design: ready comes off, the gated label goes on, one comment says why ---"
gate '{"enabled": true}'; : > "$GH_LOG"
step 701 "status:ready,P0" "$LINK"; design 777 $'## Design A\n\nNever reviewed.'
out=$(enforce 701 --label status:ready --sender builder 2>&1); want "it succeeds" 0 "$?"
edit=$(grep '^issue edit 701 ' "$GH_LOG")
want "one edit" 1 "$(printf '%s\n' "$edit" | grep -c .)"
want_in "ready comes off" '--remove-label status:ready' "$edit"
want_in "gated goes on" '--add-label status:gated' "$edit"
want "one comment" 1 "$(grep -c '^issue comment 701 ' "$GH_LOG")"
cm=$(sed -n '/^issue comment 701 /,$p' "$GH_LOG")
want_in "the comment says what is missing" 'Reviewed:' "$cm"
want_in "and names the one way" 'issue-status.sh set 701 status:ready' "$cm"

echo "--- run again on the same event: the ticket no longer wears ready, nothing happens ---"
: > "$GH_LOG"
out=$(enforce 701 --label status:ready --sender builder 2>&1); want "it succeeds" 0 "$?"
want "no edit" 0 "$(grep -c '^issue edit' "$GH_LOG")"
want "no second comment" 0 "$(grep -c '^issue comment' "$GH_LOG")"

echo "--- its own label write does not bring it back round ---"
: > "$GH_LOG"
enforce 701 --label status:gated --sender 'github-actions[bot]' >/dev/null 2>&1; want "a gated label event: it succeeds" 0 "$?"
want "and reads nothing, edits nothing" 0 "$(grep -c . "$GH_LOG")"

echo "--- dry run: says what it would do and changes nothing ---"
: > "$GH_LOG"; step 702 "status:ready" "$LINK"
out=$(enforce 702 --label status:ready --sender builder --dry-run 2>&1); want "it succeeds" 0 "$?"
want_in "it says so" 'DRY RUN' "$out"
want_in "and what it would say" 'Reviewed:' "$out"
want "no edit" 0 "$(grep -c '^issue edit' "$GH_LOG")"
want "no comment" 0 "$(grep -c '^issue comment' "$GH_LOG")"

echo "--- a reviewed design: ready stays ---"
: > "$GH_LOG"; step 703 "status:ready" "$LINK"
design 777 $'**Touches:** none\n**Reviewed:** '"$FOUR"$' on 2026-12-10'
enforce 703 --label status:ready --sender builder >/dev/null 2>&1; want "it succeeds" 0 "$?"
want "no edit" 0 "$(grep -c '^issue edit' "$GH_LOG")"
want "no comment" 0 "$(grep -c '^issue comment' "$GH_LOG")"
echo "--- the absence, planted: delete the review line and ready comes off ---"
: > "$GH_LOG"; design 777 $'**Touches:** none'
enforce 703 --label status:ready --sender builder >/dev/null 2>&1
want "one edit" 1 "$(grep -c '^issue edit 703 ' "$GH_LOG")"

echo "--- a ticket that names no design is left alone ---"
: > "$GH_LOG"; step 704 "status:ready" 'Fix the typo.'
enforce 704 --label status:ready --sender builder >/dev/null 2>&1; want "it succeeds" 0 "$?"
want "no edit" 0 "$(grep -c '^issue edit' "$GH_LOG")"

echo "--- the status it had goes back on, when the events say what that was ---"
: > "$GH_LOG"; step 705 "status:ready" "$LINK"; design 777 'unreviewed'
events 705 '[{"event":"unlabeled","actor":{"login":"someone-else"},"label":{"name":"status:parked"}},
             {"event":"unlabeled","actor":{"login":"builder"},"label":{"name":"status:drafting"}},
             {"event":"unlabeled","actor":{"login":"builder"},"label":{"name":"P1"}},
             {"event":"labeled","actor":{"login":"builder"},"label":{"name":"status:ready"}}]'
enforce 705 --label status:ready --sender builder >/dev/null 2>&1
want_in "drafting, the sender's own last status, goes back" '--add-label status:drafting' "$(grep '^issue edit 705 ' "$GH_LOG")"
: > "$GH_LOG"; step 706 "status:ready" "$LINK"
events 706 '[{"event":"unlabeled","actor":{"login":"builder"},"label":{"name":"status:claimed"}}]'
out=$(enforce 706 --label status:ready --sender builder 2>&1); want "a released claim: it succeeds" 0 "$?"
want "and is left ready, as issue-status.sh leaves it" 0 "$(grep -c '^issue edit' "$GH_LOG")"

echo "--- a login the project lists may add ready by hand; nobody else ---"
gate '{"enabled": true, "handLogins": ["the-owner"]}'; : > "$GH_LOG"; step 707 "status:ready" "$LINK"
enforce 707 --label status:ready --sender the-owner >/dev/null 2>&1; want "the owner: it succeeds" 0 "$?"
want "and nothing is touched" 0 "$(grep -c '^issue edit' "$GH_LOG")"
enforce 707 --label status:ready --sender the-owner-2 >/dev/null 2>&1
want "a near-miss login is not the owner" 1 "$(grep -c '^issue edit 707 ' "$GH_LOG")"
echo "--- a waiver in the environment is a local thing: it does not hold here ---"
gate '{"enabled": true}'; : > "$GH_LOG"; step 708 "status:ready" "$LINK"
HARNESS_DESIGN_REVIEW_WAIVED=1 SWARM_GH="$BIN/gh-labels" bash "$J" enforce 708 --repo acme/widgets --label status:ready --sender builder >/dev/null 2>&1
want "ready still comes off" 1 "$(grep -c '^issue edit 708 ' "$GH_LOG")"

echo "--- gate off: nothing is read and nothing changes ---"
gate '{"enabled": false}'; : > "$GH_LOG"; step 709 "status:ready" "$LINK"
enforce 709 --label status:ready --sender builder >/dev/null 2>&1; want "it succeeds" 0 "$?"
want "no gh call at all" 0 "$(grep -c . "$GH_LOG")"

echo "--- a design that cannot be read: it fails, and takes nothing off ---"
gate '{"enabled": true}'; : > "$GH_LOG"
step 710 "status:ready" 'Design: https://github.com/acme/widgets/issues/900#issuecomment-999'
enforce 710 --label status:ready --sender builder >/dev/null 2>&1; want "it fails" 1 "$?"
want "no edit" 0 "$(grep -c '^issue edit' "$GH_LOG")"

echo "--- one implementation: the workflow and issue-status.sh both run this file ---"
W=$(cat "$HERE/../.github/workflows/ready-review.yml")
IS=$(cat "$HERE/issue-status.sh")
want_in "the workflow runs the judge script" 'bash kit/scripts/design-review-judge\.sh enforce' "$W"
want_not_in "and carries no judging of its own" 'Reviewed:\\\*|Touches|test\(|grep -[a-zA-Z]*E' "$(printf '%s\n' "$W" | grep -v '^[[:space:]]*#')"
want_in "issue-status.sh sources it" '\. .*design-review-judge\.sh' "$IS"
want_in "and calls its judgement" 'design_review_judge "\$n" "\$repo" "\$current"' "$IS"
want_not_in "and keeps no copy of the review-line test" '\\\*\\\*Reviewed' "$IS"
want "the review-line test is written in one script only" 1 \
  "$(grep -lE 'Reviewed:\\\*\\\*\.\* on' "$HERE"/*.sh "$HERE/../hooks"/*.sh 2>/dev/null | grep -v '\.test\.sh$' | grep -c .)"
want_in "the workflow listens through workflow_call" 'workflow_call' "$W"
want_in "and takes the event's values through env, never into the script text" 'LABEL: \$\{\{ github.event.label.name \}\}' "$W"
want_not_in "no event value is written into a run line" 'run:.*\$\{\{ *github\.event' "$W"

echo "--- the planning skill answers for the architecture before a spec is posted ---"
SK="$HERE/../skills/file/SKILL.md"
F=$(cat "$SK")
want_in "the step is there, before the post" '^2b\. \*\*Answer for the architecture before the spec is posted' "$F"
at() { grep -nE -- "$1" "$SK" | head -1 | cut -d: -f1; }
[ "$(at '^2b\. ')" -lt "$(at '^3\. \*\*Post it as the issue')" ] 2>/dev/null \
  && ok "it comes before the spec is posted" || bad "the architecture step does not come before the post"
want_in "it reads the skill from the project's config" 'toolkit_cfg architecture\.skill' "$F"
want_in "and the index and reviewers, when the project names them" 'toolkit_cfg architecture\.index' "$F"
want_in "reviewers file from config" 'toolkit_cfg architecture\.reviewers' "$F"
want_in "question 1: what already does this, by file" 'what already does this, or part of it, named by file' "$F"
want_in "question 2: which module owns it" 'which module[[:space:]]+owns the thing being changed' "$(tr '\n' ' ' < "$SK")"
want_in "question 3: which layer" 'which layer each new piece belongs in' "$F"
want_in "question 4: what it removes" 'what this[[:space:]]+change removes' "$(tr '\n' ' ' < "$SK")"
want_in "today's code is stated from a command, with file:line" 'comes from a command run in this[[:space:]]+session' "$(tr '\n' ' ' < "$SK")"
want_in "a design is reviewed blind" 'blind' "$F"
want_in "the review line is named as the gate reads it" '\*\*Reviewed:\*\* <each reviewer> on <date>' "$F"
want_in "and the touches line" '\*\*Touches:\*\*' "$F"
want_in "the cost is stated: once per design" 'once per design, never per[[:space:]]+ticket' "$(tr '\n' ' ' < "$SK")"
want_in "the spec links the reviewed design" "spec's \`Design:\` line links the reviewed design" "$F"
want_in "a project with no architecture skill skips it and says so" 'skip this step and say so' "$F"

suite_end "$FAILED"
