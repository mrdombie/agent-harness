#!/usr/bin/env bash
# close-ticket.test.sh — a ticket whose PR merged is closed, never a polish list: a
# list closes only when nothing is left on it.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
CT="$HERE/close-ticket.sh"
OPEN="$FIX/gh/api-repos_acme_widgets_pulls_state_open_per_page_100_page_1.json"
echo '[]' > "$OPEN"

echo "--- /finish: an ordinary ticket closes ---"
fix_issue 501 OPEN "status:in-review,type:bug"
want "it says so"                          "closed #501" "$(bash "$CT" 501 41)"
want_in "and closes it"                    '^issue close 501 ' "$(cat "$GH_LOG")"

echo "--- /finish: a polish list is left open, back on the queue ---"
: > "$GH_LOG"; fix_issue 900 OPEN "polish-list,screen:inbox,P3,status:in-review"
want "it says so"                          "polish list #900 left open" "$(bash "$CT" 900 42)"
want_not_in "and never closes it"          '^issue close 900' "$(cat "$GH_LOG")"
want_in "it goes back to ready"            '^issue edit 900 .*--remove-label status:in-review --add-label status:ready' "$(cat "$GH_LOG")"

echo "--- /finish: one refused read is tried again, through the shared backoff ---"
# A gh that refuses the first label read, then answers.
cat > "$BIN/gh-flaky" <<'SH'
#!/usr/bin/env bash
if [ "$1 $2" = "issue view" ] && [ ! -f "$FIX/flaked" ]; then : > "$FIX/flaked"; printf '%s\n' "$*" >> "$GH_LOG"; exit 1; fi
exec "$BIN/gh" "$@"
SH
chmod +x "$BIN/gh-flaky"
: > "$GH_LOG"; rm -f "$FIX/flaked"; fix_issue 502 OPEN "status:in-review"
want "the second try closes an ordinary ticket" "closed #502" "$(SWARM_GH="$BIN/gh-flaky" CLOSE_TICKET_RETRY_SEC=0 bash "$CT" 502 44 2>/dev/null)"
want "it read twice"                       "2" "$(grep -c '^issue view 502' "$GH_LOG")"
want_in "and the read went through gh_call" 'close-ticket	issue view' "$(cat "$STATE/swarm/gh-calls.log" 2>/dev/null)"

echo "--- /finish: labels that cannot be read close nothing ---"
: > "$GH_LOG"
CLOSE_TICKET_RETRY_SEC=0 bash "$CT" 999 43 2>/dev/null; want "refused"  "1" "$?"
want "after every try"                     "3" "$(grep -c '^issue view 999' "$GH_LOG")"
want_not_in "nothing closed"               '^issue close' "$(cat "$GH_LOG")"

echo "--- /finish: a ticket another open PR still names is left open ---"
: > "$GH_LOG"; fix_issue 503 OPEN "status:in-review"
echo '[{"number":45,"head":{"ref":"tkt-503/build"},"body":""},{"number":46,"head":{"ref":"x/y"},"body":"Refs #503"}]' > "$OPEN"
want "it says which"                       "#503 left open — #45 still open for it" "$(bash "$CT" 503 44)"
want_not_in "and does not close it"        '^issue close 503' "$(cat "$GH_LOG")"
want "the PR that merged is not counted"   "closed #503" "$(echo '[{"number":44,"head":{"ref":"tkt-503/a"},"body":"Closes #503"}]' > "$OPEN"; bash "$CT" 503 44)"
rm -f "$OPEN"; : > "$GH_LOG"
bash "$CT" 503 47 >/dev/null 2>&1; want "unread open PRs: refused" "1" "$?"
want_not_in "and nothing closed"           '^issue close' "$(cat "$GH_LOG")"
echo '[]' > "$OPEN"

echo "--- /finish's Step 7 closes through this script, never gh issue close ---"
F="$HERE/../skills/finish/SKILL.md"
want_in "the close-out calls it"           'scripts/close-ticket.sh" "\$ISSUE_NUM" "\$PR_NUMBER"' "$(cat "$F")"
want_not_in "and no bare close of the ticket is left" 'gh issue close "\$ISSUE_NUM"' "$(cat "$F")"
want_in "and so does a build"              'close-ticket.sh" "\$t" "\$pr"' "$(cat "$HERE/plain-build.sh")"

suite_end "$FAILED"
