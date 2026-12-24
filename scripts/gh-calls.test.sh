#!/usr/bin/env bash
# gh-calls.test.sh — the forge is read once per pass, not once per ticket, and one read of
# the open pull requests serves every reader.
#
# Every build, session and page shares one token. On 2026-10-16 one pass over the queue
# made 101 gh calls (59 a `gh issue view` per ticket); GitHub's secondary limits then
# refused the token and everything went blind.
#
# Each case below grows the thing a loop walks and asserts the calls do not grow with it.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'fix_stop_builds; rm -rf "$FIX"'

fresh() {
  rm -rf "$STATE/swarm/gh-backoff" "$FIX/gh/ratelimit"
  rm -f "$FIX/gh"/issue-*.json
  : > "$GH_LOG"
  printf '[]\n' > "$FIX/gh/prs-all.json"
  unset SWARM_NOW
}
# Calls that spend the allowance: reading what is left of it is free.
calls() { grep -vE '^api rate_limit|rateLimit\{' "$GH_LOG" | grep -c . | tr -d ' '; }

echo "--- a refusal doubles the backoff, up to a cap ---"
fresh; ( . "$HERE/../swarm/swarm-env.sh"
  export SWARM_NOW=1000000
  gh_backoff_note "GraphQL: API rate limit already exceeded for user ID 1."; a=$(cut -f1 "$STATE/swarm/gh-backoff")
  gh_backoff_note "You have exceeded a secondary rate limit"; b=$(cut -f1 "$STATE/swarm/gh-backoff")
  for i in 1 2 3 4 5; do gh_backoff_note "API rate limit exceeded"; done; c=$(cut -f1 "$STATE/swarm/gh-backoff")
  printf '%s %s %s\n' $(( (a - SWARM_NOW) / 60 )) $(( (b - SWARM_NOW) / 60 )) $(( (c - SWARM_NOW) / 60 ))
  gh_backoff_note "HTTP 404: Not Found" && echo "404 counted" || echo "404 ignored" ) > "$FIX/backoff.out"
want "4 min, then 8, capped at 32"                 "4 8 32" "$(sed -n 1p "$FIX/backoff.out")"
want "an ordinary failure is not a rate limit"     "404 ignored" "$(sed -n 2p "$FIX/backoff.out")"

echo "--- one read of the open PRs serves the watcher, the status line and the live view ---"
# Every caller on its own read the open PRs: on 2026-10-17 GitHub's hourly
# allowance ran out and every reader went blind.
fresh; unset NEEDSME_PRS_MAX_AGE SWARM_PRS_MAX_AGE SWARM_STATUS_PRS_MAX_AGE
rm -f "$STATE/swarm/prs.json" "$STATE/swarm/gh-calls.log" "$STATE/swarm/hold-prs.count" "$FIX/gh/allowance"
fix_prs "11 501 sha11 CLEAN 0 -" "12 502 sha12 CLEAN 0 -" "13 503 sha13 DIRTY 0 -"
cat > "$BIN/claim-show" <<'SH'
#!/usr/bin/env bash
printf '{"branch":"tkt-%s/work"}\n' "$2"
SH
chmod +x "$BIN/claim-show"
fix_live "" 0
budget_pass() { # every reader once: the open-PR reads they made between them
  : > "$GH_LOG"
  bash "$HERE/needsme-watch.sh" pending >/dev/null 2>&1
  bash "$HERE/../swarm/status-line.sh" --print >/dev/null 2>&1
  SWARM_CLAIM_LOCK="$BIN/claim-show" SWARM_GIT=false SWARM_PRS_FILE="$STATE/swarm/prs.json" SWARM_GH_CALLS="$STATE/swarm/gh-calls.log" \
    node "$HERE/../swarm/live-view/progress.mjs" --gather '{"tickets":["501","502"],"ids":[],"repo":"acme/widgets"}' > "$FIX/gather.out" 2>/dev/null
  grep -c 'OpenPullRequests' "$GH_LOG" | tr -d ' '
}
want "three readers, one read of the open PRs"      "1" "$(budget_pass)"
want_in "the live view read its agents' branches"   'tkt-501/work' "$(cat "$FIX/gather.out")"
want "and took their open PRs from the copy"       "11 12" "$(jq -r '[.tickets[].pr.number] | join(" ")' "$FIX/gather.out" 2>/dev/null)"
want_not_in "without asking GitHub for them"       '^pr list .*--head tkt-50[12]/' "$(cat "$GH_LOG")"
want_in "and the copy is what the status line counted" '^0$' "$(cat "$STATE/swarm/hold-prs.count" 2>/dev/null)"
want_in "the live view's calls are counted too"    'live-view' "$(cut -f2 "$STATE/swarm/gh-calls.log" | sort -u | tr '\n' ' ')"

echo "--- below 10% left, the live view's gather and titles wait ---"
printf 'graphql\t%s\t5000\t%s\n' 300 $(( $(date +%s) + 1800 )) > "$STATE/swarm/gh-allowance"
low=$(cd "$HERE/../swarm/live-view" && SWARM_GH_ALLOWANCE="$STATE/swarm/gh-allowance" node --input-type=module -e "
  import { allowanceLow } from './progress.mjs'; const l = allowanceLow(); console.log(l ? l.resource + ' ' + l.left : 'none')")
want "the live view sees the floor"                "graphql 300" "$low"
view_calls() { # one live-view snapshot with an agent running, its progress gathered in line
  rm -f "$STATE/swarm/progress.json" "$STATE/swarm/live-view-titles.json"; : > "$GH_LOG"
  SWARM_PROGRESS_SYNC=1 SWARM_CLAIM_LOCK="$BIN/claim-show" SWARM_GIT=false bash "$HERE/../swarm/live-view.sh" --print >/dev/null 2>&1
  calls
}
fix_building 501
want "below it, a live-view pass asks GitHub nothing" "0" "$(view_calls)"
printf 'graphql\t%s\t5000\t%s\n' 4000 $(( $(date +%s) + 1800 )) > "$STATE/swarm/gh-allowance"
want_in "above it, the same pass asks"             '^[1-9]' "$(view_calls)"
printf '%s\t1\t%s\tprimary\trate limit\n' $(( $(date +%s) + 600 )) "$(date +%s)" > "$STATE/swarm/gh-backoff"
rm -f "$STATE/swarm"/{board,trend,wrappers,pr-states,required-checks}.json
want "under the shared backoff, the same pass asks nothing" "0" "$(view_calls)"
rm -f "$STATE/swarm/gh-backoff"
fix_stop_builds; rm -rf "$STATE/plain/501"
printf 'graphql\t%s\t5000\t%s\n' 300 $(( $(date +%s) + 1800 )) > "$STATE/swarm/gh-allowance"
touch -t 202601010000 "$STATE/swarm/prs.json"; : > "$GH_LOG"
bash "$HERE/needsme-watch.sh" pending >/dev/null 2>&1
want "an old copy still serves the watcher below the floor" "0" "$(grep -c 'OpenPullRequests' "$GH_LOG" | tr -d ' ')"
printf 'graphql\t%s\t5000\t%s\n' 4000 $(( $(date +%s) + 1800 )) > "$STATE/swarm/gh-allowance"
touch -t 202601010000 "$STATE/swarm/prs.json"; : > "$GH_LOG"
bash "$HERE/needsme-watch.sh" pending >/dev/null 2>&1
want "above it, an old copy is read again"         "1" "$(grep -c 'OpenPullRequests' "$GH_LOG" | tr -d ' ')"

echo "--- the call log names each api call's method and endpoint ---"
# 2026-10-27: every \`api -X …\` logged as a bare "api -X" hid 574 of 1,014 calls.
fresh; rm -f "$STATE/swarm/gh-calls.log"
( . "$HERE/gh-batch.sh"
  GH_CALLER=probe gh_call api -X GET search/issues -f q=x >/dev/null 2>&1
  GH_CALLER=probe gh_call api --method PATCH '/repos/o/r/issues/9?per_page=1' -f state=closed >/dev/null 2>&1
  GH_CALLER=probe gh_call api -H 'Accept: x' --jq .x repos/o/r/pulls >/dev/null 2>&1
  GH_CALLER=probe gh_call issue view 5 --json state >/dev/null 2>&1 )
want "a search names its method and endpoint"      "api GET search/issues" "$(sed -n 1p "$STATE/swarm/gh-calls.log" | cut -f3)"
want "the query string is dropped"                 "api PATCH repos/o/r/issues/9" "$(sed -n 2p "$STATE/swarm/gh-calls.log" | cut -f3)"
want "flag values are not taken for the endpoint"  "api repos/o/r/pulls" "$(sed -n 3p "$STATE/swarm/gh-calls.log" | cut -f3)"
want "other subcommands log as before"             "issue view" "$(sed -n 4p "$STATE/swarm/gh-calls.log" | cut -f3)"

echo "--- the polish-list sweep: 15 lists cost the calls 2 do ---"
# 2026-10-27: the sweep read every list's body again, one by one (11 back to back).
pl_sweep_calls() { # <lists> — calls one sweep makes when no item on any list has settled
  local n arr="[]" b; fresh; rm -f "$FIX/gh"/issue-*.json "$FIX/gh"/issue-list*.json "$FIX/gh/allowance" "$STATE/swarm/gh-allowance"
  for n in $(seq 1001 $((1000 + $1))); do
    b=$(printf '## Items\n- [ ] item on %s (in PR #%s)\n' "$n" "$((n + 1000))")
    jq -n --argjson n "$n" --arg b "$b" '{number:$n, state:"OPEN", title:"x", body:$b, labels:[{name:"polish-list"}]}' > "$FIX/gh/issue-$n.json"
    fix_issue "$((n + 1000))" OPEN ""
    arr=$(jq -c --slurpfile i "$FIX/gh/issue-$n.json" '. + $i' <<<"$arr")
  done
  fix_issue_list "polish-list" "$arr"
  : > "$GH_LOG"; bash "$HERE/polish-list.sh" sweep > "$FIX/pl.out" 2>&1
  calls
}
small=$(pl_sweep_calls 2); big=$(pl_sweep_calls 15)
want "15 polish lists cost what 2 do"              "$small" "$big"
want_not_in "no list is read on its own"           '^issue view' "$(cat "$GH_LOG")"

suite_end "$FAILED"
