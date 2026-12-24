#!/usr/bin/env bash
# fix-ticket-row.test.sh — a self-check red read off the TICKET is read off the ticket again
# before a fix session is handed it (#942). The stored row is dropped by head, by CI-only
# command or by base-red, and a ticket row has neither a command nor anything to do with the
# head: when the ticket was wrong and has been corrected, the one right answer changed
# nothing the fix step looked at, and the build parked on the answered question for ever.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/self-check.sh" || exit 1
. "$HERE/../steps/fix.sh" || exit 1

body() { # <ticket> <body text>
  jq -n --arg b "$2" --argjson n "$1" '{number: $n, state: "OPEN", title: "t", body: $b, labels: []}' > "$FIX/gh/issue-$1.json"
}
stored() { printf '%s' "$(driver_state_dir "$1")/steps/self-check.findings.json"; }
ids() { jq -r '[.[].id] | join(" ")' "$(stored "$1")" 2>/dev/null; }
# miss <ticket> <body> — the ticket check finds the miss and writes its row, as a real run does.
miss() {
  driver_state_init "$1" --worktree "$REPO"; body "$1" "$2"
  driver_step_self_check "$1" >/dev/null 2>&1
  [ -s "$(stored "$1")" ] || { bad "#$1: the ticket check wrote no row to start from"; return 1; }
}
reds() { R_RC=0; R_OUT=$(_driver_fix_gate_reds "$1" "$REPO" "$(stored "$1")" 2>&1) || R_RC=$?; }

mkdir -p "$REPO/src"; : > "$REPO/src/Page.tsx"; git -C "$REPO" add -A; git -C "$REPO" commit -qm page
NAMES_BOTH="## The change
1. Add \`src/new/Card.tsx\` and mount it in \`src/Page.tsx\`."
NAMES_ONE="## The change
1. Mount the card in \`src/Page.tsx\`. The card file is the next ticket's to write."

echo "--- the ticket still names the file: the row is handed on as it was ---"
miss 501 "$NAMES_BOTH"
reds 501
want "it is handed on" "0" "$R_RC"
want "the one row is kept" "gate-ticket-path-src-new-Card.tsx" "$(ids 501)"
want "with its head beside it" "$(git -C "$REPO" rev-parse HEAD)" "$(cat "$(stored 501).head" 2>/dev/null)"

echo "--- the ticket was corrected and no longer names the file: nothing is handed on ---"
miss 502 "$NAMES_BOTH"
body 502 "$NAMES_ONE"
reds 502
want "nothing is left for a fix session" "1" "$R_RC"
want "the stored row is gone" "no" "$([ -e "$(stored 502)" ] && echo yes || echo no)"
want "and its head with it" "no" "$([ -e "$(stored 502).head" ] && echo yes || echo no)"
want_in "the log says the ticket was corrected, naming the row" 'gate-ticket-path-src-new-Card\.tsx.*no longer' "$R_OUT"
want_in "the copy of the ticket on file is the live one" 'next ticket' "$(cat "$(driver_state_dir 502)/steps/self-check.ticket-body.md")"

echo "--- the whole fix step: a corrected ticket goes on to self-check with no session paid for ---"
miss 503 "$NAMES_BOTH"
body 503 "$NAMES_ONE"
: > "$CLAUDE_LOG"
out=$(driver_step_fix 503 2>&1); rc=$?
want "the step passes" "$DRIVER_OK" "$rc"
want "no model was called" "0" "$(wc -l < "$CLAUDE_LOG" | tr -d ' ')"
want_in "and it says self-check runs next" 'self-check runs every gate next' "$out"

echo "--- two files named, one corrected away: only the one still named is handed on ---"
miss 504 "## The change
1. Add \`src/new/Card.tsx\` and \`src/new/List.tsx\`."
want "both were on file" "gate-ticket-path-src-new-Card.tsx gate-ticket-path-src-new-List.tsx" "$(ids 504)"
body 504 "## The change
1. Add \`src/new/List.tsx\`."
reds 504
want "something is handed on" "0" "$R_RC"
want "the one the ticket still names" "gate-ticket-path-src-new-List.tsx" "$(ids 504)"

echo "--- a ticket row beside a gate's own red: the gate's row is untouched ---"
miss 505 "$NAMES_BOTH"
jq '. + [{id: "gate-local-1", gate: "local 1", command: "sh run-tests.sh", exit: 1, output: "FAIL t/own.test.sh"}]' "$(stored 505)" > "$FIX/o" && mv "$FIX/o" "$(stored 505)"
body 505 "$NAMES_ONE"
reds 505
want "the gate's red is still handed on" "0" "$R_RC"
want "alone" "gate-local-1" "$(ids 505)"

echo "--- the ticket cannot be read: the rows are kept, and the log says why ---"
miss 506 "$NAMES_BOTH"
rm -f "$FIX/gh/issue-506.json"
reds 506
want "it is handed on" "0" "$R_RC"
want "the row is kept" "gate-ticket-path-src-new-Card.tsx" "$(ids 506)"
want_in "and the log says the ticket could not be read" '#506 could not be read' "$R_OUT"

echo "--- an item no feature delivered, delivered since: its row is dropped too ---"
driver_state_init 507 --worktree "$REPO"
body 507 "## Acceptance criteria
- [ ] the page mounts the card"
list="$(driver_state_dir 507)/features.json"; mkdir -p "$(dirname "$list")"
jq -n '{items: [{id: "F1", behaviour: "mounts", covers: ["A1"], passes: false}]}' > "$list"
driver_step_self_check 507 >/dev/null 2>&1
want "the item's row was on file" "gate-ticket-item-A1" "$(ids 507)"
jq '.items[0].passes = true' "$list" > "$FIX/o" && mv "$FIX/o" "$list"
reds 507
want "nothing is handed on once the item passes" "1" "$R_RC"

suite_end "$FAILED"
