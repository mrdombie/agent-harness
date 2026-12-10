#!/usr/bin/env bash
# picture-fetch-ticket-repo.test.sh — a project whose tickets live in another repo's queue
# (harness.json issueRepo) has its ticket read there. The code repo has no such ticket and
# answers 404: a build in that repo read no approved picture three runs in a row and parked.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
unset GH_REPO ISSUE_SLUG ISSUE_REF REPO_SLUG
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
P="$HERE/picture-fetch.sh"

# The stand-in gh knows the ticket only in the queue repo; the code repo answers 404.
cat > "$BIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
repo=""; prev=""; for a in "$@"; do [ "$prev" = --repo ] && repo="$a"; prev="$a"; done
case "$1 $2" in
  "issue view") [ "$repo" = "acme/queue" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
                printf '{"body":"spec","comments":[]}\n' ;;
esac
exit 0
GH
chmod +x "$BIN/gh"

TREE="$FIX/tree"; mkdir -p "$TREE/.design"
printf '<html>approved</html>\n' > "$TREE/.design/desk-mock.html"
FAILED=0

echo "--- tickets in the code repo: asked for there, as before ---"
: > "$GH_LOG"
out=$(bash "$P" 41 ".design/desk-mock.html" "$TREE" 2>&1); rc=$?
want_in "the ticket was asked for in the code repo" "issue view 41 --repo acme/widgets" "$(cat "$GH_LOG")"

echo "--- tickets in another repo's queue: the ticket is read there ---"
jq '. + {issueRepo: "acme/queue"}' "$HARNESS_CFG_PATH" > "$FIX/queue-cfg.json"
: > "$GH_LOG"
out=$(HARNESS_CFG_PATH="$FIX/queue-cfg.json" bash "$P" 42 ".design/desk-mock.html" "$TREE" 2>&1); rc=$?
want_in "the ticket was asked for in the queue repo" "issue view 42 --repo acme/queue" "$(cat "$GH_LOG")"
want "it is never asked for in the code repo" "0" "$(grep -c 'issue view 42 --repo acme/widgets' "$GH_LOG" | tr -d ' ')"
want "the picture is read, not refused" "0" "$rc"
[ "$rc" = 0 ] || echo "  output: $out"

suite_end "$FAILED"
