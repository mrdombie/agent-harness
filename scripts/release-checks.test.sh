#!/usr/bin/env bash
# release-checks.test.sh — until a project's release, a check it lists in
# release.nonBlockingChecks never blocks: the required list loses it and
# the sign-off batch does not wait on it. release.done
# true, or no key, is exactly as before; a red on a check not listed is red either way.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
CFG="$HARNESS_CFG_PATH"; cp "$CFG" "$FIX/cfg.base"
LISTED='["Lesson / Every fix ships a lesson", "Design critic", "Approved picture", "Widths and contrast on changed routes"]'
cfg_on()   { jq --argjson l "$LISTED" '.release = {nonBlockingChecks: $l, done: false}' "$FIX/cfg.base" > "$CFG"; }
cfg_done() { jq --argjson l "$LISTED" '.release = {nonBlockingChecks: $l, done: true}' "$FIX/cfg.base" > "$CFG"; }
cfg_off()  { cp "$FIX/cfg.base" "$CFG"; }
lib() { HARNESS_CFG="$CFG" bash -c '. "$1"; shift; "$@"' _ "$HERE/release-checks.sh" "$@"; }

# A PR red on <names…> (Lesson and the critic as GitHub returns them), green otherwise.
red_pr() { # <pr> <ticket> <sha> <red…>
  local n=$1 t=$2 sha=$3; shift 3
  local reds; reds=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  jq -n --argjson n "$n" --arg br "tkt-$t/work" --arg sha "$sha" --argjson r "$reds" '{
    number:$n, headRefName:$br, headRefOid:$sha, isDraft:false, mergeStateStatus:"CLEAN", mergeable:"MERGEABLE",
    labels:[], autoMergeRequest:{enabledAt:"x"},
    statusCheckRollup: ([
      {__typename:"CheckRun", name:"Every fix ships a lesson", workflowName:"Lesson", status:"COMPLETED",
       conclusion:(if ($r | index("Lesson")) then "FAILURE" else "SUCCESS" end), startedAt:"2026-10-21T10:00:00Z"},
      {__typename:"CheckRun", name:"Code gates", workflowName:"CI", status:"COMPLETED",
       conclusion:(if ($r | index("Code gates")) then "FAILURE" else "SUCCESS" end), startedAt:"2026-10-21T10:00:00Z"},
      {__typename:"StatusContext", context:"Design critic",
       state:(if ($r | index("Design critic")) then "FAILURE" else "SUCCESS" end), createdAt:"2026-10-21T10:00:00Z"}])}'
}

echo "--- the switch ---"
cfg_off;  want "no release key: nothing is non-blocking" "[]" "$(lib release_nonblocking_json)"
cfg_done; want "release done: nothing is non-blocking"   "[]" "$(lib release_nonblocking_json)"
cfg_on
want "while on: the listed names, any case" '["lesson / every fix ships a lesson","design critic","approved picture","widths and contrast on changed routes"]' "$(lib release_nonblocking_json)"
lib release_check_nonblocking "design CRITIC"; want "a listed check is non-blocking, ignoring case" "0" "$?"
lib release_check_nonblocking "Code gates";    want "a check not listed blocks"                    "1" "$?"
nb_reds() { HARNESS_CFG="$CFG" bash -c '. "$1"; jq -r --argjson nb "$(release_nonblocking_json)" "$RELEASE_NB_JQ"'"'"'[ newest_runs | .[] | select(release_nb($nb)) | (.name // .context) ] | sort | join(", ")'"'" _ "$HERE/release-checks.sh"; }
want "the workflow / job form of a check run matches, an unlisted check does not" "Design critic, Every fix ships a lesson" \
  "$(red_pr 1 1 a "Code gates" | jq -c .statusCheckRollup | nb_reds)"
newest() { HARNESS_CFG="$CFG" bash -c '. "$1"; jq -c "$CHECK_NEWEST_JQ"'"'"'newest_runs | map(.conclusion // .state)'"'" _ "$HERE/release-checks.sh"; }
want "newest_runs: a failure passed on re-run reads as its pass" '["SUCCESS"]' \
  "$(newest <<<'[{"name":"t","status":"COMPLETED","conclusion":"FAILURE","completedAt":"2026-10-21T08:00:00Z"},{"name":"t","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-10-21T10:00:00Z"}]')"
want "newest_runs: order in the rollup does not decide it" '["FAILURE"]' \
  "$(newest <<<'[{"name":"t","status":"COMPLETED","conclusion":"FAILURE","completedAt":"2026-10-21T10:00:00Z"},{"name":"t","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-10-21T08:00:00Z"}]')"
want "newest_runs: a run still going is the newest" '[null]' \
  "$(newest <<<'[{"name":"t","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-10-21T09:00:00Z","completedAt":"0001-01-01T00:00:00Z"},{"name":"t","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-10-21T10:00:00Z"}]')"
want "newest_runs: different checks stay apart" '["FAILURE","SUCCESS"]' \
  "$(newest <<<'[{"name":"a","status":"COMPLETED","conclusion":"FAILURE"},{"name":"b","status":"COMPLETED","conclusion":"SUCCESS"}]')"
want "the required list loses the listed checks" '["Code gates"]' \
  "$(lib release_blocking_required '["Code gates","Design critic","Lesson / Every fix ships a lesson"]')"
cfg_done
want "after the release the required list is whole" '["Code gates","Design critic"]' "$(lib release_blocking_required '["Code gates","Design critic"]')"

echo "--- the sign-off batch does not wait on a listed check ---"
cfg_on
jq '.gates = {requiredChecks: ["Code gates", "Design critic"]}' "$CFG" > "$CFG.t" && cp "$CFG.t" "$CFG"
held() { red_pr "$1" "$1" "h$1" "Design critic" | jq '.labels = [{name:"needs:human-approval"}]'; }
jq -s . <(held 21) > "$FIX/held.json"
want "listed: a held PR red only on the critic is green apart from the hold" "21" \
  "$(bash "$HERE/signoff-batch.sh" green < "$FIX/held.json" 2>/dev/null | cut -f1)"
jq --argjson l "$LISTED" '.release.done = true' "$CFG" > "$CFG.t" && cp "$CFG.t" "$CFG"
want "release done: it waits on the critic, as before" "" \
  "$(bash "$HERE/signoff-batch.sh" green < "$FIX/held.json" 2>/dev/null | cut -f1)"

suite_end "$FAILED"
