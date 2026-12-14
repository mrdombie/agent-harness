#!/usr/bin/env bash
# bot-branch-prs.test.sh — a branch a CI job pushes gets its pull request, once per head.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
B="$HERE/bot-branch-prs.sh"
BR=ratchet/42-lower
CFG="$REPO/.claude/harness.json"
setcfg() { jq "$1" "$CFG" > "$FIX/cfg.new" && cat "$FIX/cfg.new" > "$CFG"; }
REFS="$FIX/gh/api-repos_acme_widgets_git_matching-refs_heads_ratchet_42-lower.json"
CMP="$FIX/gh/api-repos_acme_widgets_compare_develop...abc123.json"
refs() { jq -n --arg s "$1" '[{ref:"refs/heads/ratchet/42-lower-old", object:{sha:"old999"}}, {ref:"refs/heads/ratchet/42-lower", object:{sha:$s}}]' > "$REFS"; }
prs() { printf '%s\n' "$1" > "$FIX/gh/prs-all.json"; }
cmp() { jq -n --argjson f "$1" '{files:$f}' > "$CMP"; }
run() { : > "$GH_LOG"; bash "$B" "$@" 2>&1; }
made() { grep -c '^pr create' "$GH_LOG"; }
jq -n '{message:"chore: lower the numbers\n\nMeasured on the trunk by run 7."}' > "$FIX/gh/api-repos_acme_widgets_git_commits_abc123.json"

echo "--- no branch is named: nothing is read ---"
refs abc123; prs '[]'; cmp '[{"filename":"a"}]'
want "nothing printed" "" "$(run)"
want "and no call made" "" "$(cat "$GH_LOG")"

echo "--- a named branch ahead of the trunk with no pull request gets one ---"
setcfg '.coordinator.botBranches = ["'"$BR"'"]'
want_in "a dry run says so"     "^would open a pull request for $BR" "$(run --dry-run)"
want "  and opens none"         0 "$(made)"
want_in "a real run opens it"   "^opened a pull request for $BR" "$(run)"
calls=$(tr '\n' ' ' < "$GH_LOG")
want_in "  titled by its own commit"   "pr create .*--title chore: lower the numbers " "$calls"
want_in "  carrying the commit's words" "Measured on the trunk by run 7\." "$calls"
want_in "  onto the trunk, from it"    "--base develop --head $BR" "$calls"
want_in "  in the merge line"          "--label queue:merge" "$calls"

echo "--- one head gets one pull request, whatever became of it ---"
prs '[{"number":7,"state":"OPEN","headRefOid":"older1"}]'
run >/dev/null; want "one is open, on an older head: the push updates it" 0 "$(made)"
prs '[{"number":7,"state":"MERGED","headRefOid":"abc123"}]'
run >/dev/null; want "this head already merged" 0 "$(made)"
prs '[{"number":7,"state":"CLOSED","headRefOid":"abc123"}]'
run >/dev/null; want "a person closed this head" 0 "$(made)"
prs '[{"number":7,"state":"CLOSED","headRefOid":"older1"},{"number":6,"state":"MERGED","headRefOid":"older2"}]'
run >/dev/null; want "a new head after those gets its own" 1 "$(made)"

echo "--- nothing to send ---"
prs '[]'; cmp '[]'
run >/dev/null; want "the branch changes no file" 0 "$(made)"
cmp '[{"filename":"a"}]'; jq '[.[0]]' "$REFS" > "$FIX/r" && cat "$FIX/r" > "$REFS"
run >/dev/null; want "only a longer-named branch exists" 0 "$(made)"

echo "--- a read that failed opens nothing and says so ---"
refs abc123; rm "$CMP"
out=$(run); rc=$?
want "exit 1" 1 "$rc"; want "none opened" 0 "$(made)"
want_in "said" "$BR could not be compared" "$out"
cmp '[{"filename":"a"}]'; rm "$REFS"
out=$(run); want_in "the branch unread is said too" "$BR could not be read" "$out"
want "none opened" 0 "$(made)"

echo "--- housekeeping runs it every pass, for real only out of shadow ---"
printf '#!/usr/bin/env bash\n:\n' > "$BIN/noop"; printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/critic"
printf '#!/usr/bin/env bash\necho "ran:$*" >> "$FIX/bot.log"\n' > "$BIN/bot"; chmod +x "$BIN/noop" "$BIN/critic" "$BIN/bot"
export COORDINATOR_RECONCILE="$BIN/noop" COORDINATOR_SWEEP="$BIN/noop" COORDINATOR_KEEP_FRESH="$BIN/noop" COORDINATOR_POLISH_LIST="$BIN/noop"
export COORDINATOR_CLOSE_MERGED="$BIN/noop" COORDINATOR_CRITIC_JUDGE="$BIN/critic" COORDINATOR_NOTIFY_CMD=true COORDINATOR_WORKTREE_SWEEP="$BIN/noop"
export COORDINATOR_FOLLOW_UP=off COORDINATOR_UNBLOCK=off COORDINATOR_FEATURE_CLOSE=off COORDINATOR_RELEASE_BATCH=off COORDINATOR_WHOLE_REVIEW=off
export COORDINATOR_MACHINE_PARKS=off COORDINATOR_DEVELOP_HOOKS=off COORDINATOR_PRUNE_BUNDLES=off COORDINATOR_FREE_GB=200
hk() { : > "$FIX/bot.log"; COORDINATOR_BOT_BRANCHES="$BIN/bot" COORDINATOR_SHADOW="$1" bash "$HERE/coordinator-housekeeping.sh" >/dev/null 2>&1; cat "$FIX/bot.log"; }
want "live"   "ran:"          "$(hk 0)"
want "shadow" "ran:--dry-run" "$(hk 1)"

suite_end "$FAILED"
