#!/usr/bin/env bash
# rebuild-finding.test.sh — a person's blocking finding on a PR no run holds (scripts/rebuild.sh).
# A PR already handed off (ready, armed, green or waiting on CI) on which a person then names
# a blocking finding gets a fix round of its own, `finding`, beside red and clash: queued
# first in line with each comment whole as the brief, on the same ledger and the same cap.
# A finding with a fix commit waits for the person's "Cleared:" and gets no further round;
# a cleared one gets none; a PR a person holds is left exactly as it is. A PR is asked for
# its findings only when its updatedAt or its ticket's has moved since the last read.
# A note a person queues by hand for the open PR is a round whose brief is the note.
#
# The read of a person's findings is the real scripts/person-stop.sh here, against a stand-in
# GitHub, behind a wrapper that counts its calls.
# PLANT=<name> turns one rule off in a copy of rebuild.sh, so the case that pins it must fail.
# case-filter: SUITE_ONLY='<a case title, or a pattern over them>' bash swarm/tests/rebuild-finding.test.sh
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
# A driver run exports the host's state paths; left set, they win over the fixture's.
unset DRIVER_DIR RUNS_DIR STATE_DIR SWARM_DIR SWARM_LOGS COORD_DIR COORD_LOG COORD_QUEUE COORD_EVENTS COORD_ACTIONS COORD_NEEDS_YOU
unset COORDINATOR_FIX_ROUNDS COORDINATOR_PERSON_STOP COORDINATOR_SHEET_OWNER
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
KIT="$(cd "$HERE/../.." && pwd)"
export COORDINATOR_SHADOW=0 COORDINATOR_REBUILD_AFTER_MIN=0
C="$STATE/coordinator"; mkdir -p "$C"
QLOG="$FIX/queue.log"; PSLOG="$FIX/pstop.log"; export QLOG PSLOG KIT
# The queue the pass writes to: a recorder, so the brief it carries can be read whole.
cat > "$BIN/queue" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$QLOG"
SH
# person-stop.sh's own GitHub: an endpoint answers from its file, a missing one refuses.
cat > "$BIN/gh-ps" <<'SH'
#!/usr/bin/env bash
ep=""; skip=0
for a in "${@:2}"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in -X|-f|-F|-H|-q|--jq|--method|--input) skip=1 ;; -*) ;; *) [ -n "$ep" ] || ep="$a" ;; esac
done
[ "$1" = api ] || exit 0
f="$FIX/gh/api-$(printf '%s' "$ep" | tr '/?&=' '____').json"
[ -f "$f" ] || exit 1
cat "$f"
SH
# The real person-stop.sh, each call counted.
cat > "$BIN/pstop" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PSLOG"
SWARM_GH="$BIN/gh-ps" exec bash "$KIT/scripts/person-stop.sh" "$@"
SH
chmod +x "$BIN/queue" "$BIN/gh-ps" "$BIN/pstop"
export QUEUE="$BIN/queue" COORDINATOR_PERSON_STOP="$BIN/pstop" BIN FIX
LIB="$KIT/scripts/rebuild.sh"

# The library under test, or a copy with one rule planted dead (PLANT names it).
lib() {
  [ -n "${PLANT:-}" ] || { printf '%s' "$LIB"; return; }
  local p="$FIX/rebuild.planted.sh"
  cp "$LIB" "$p"
  case "$PLANT" in
    kind)    perl -0pi -e 's/case "\$kind" in red\|clash\|finding\) ;;/case "\$kind" in red|clash) ;;/' "$p" ;;
    asked)   perl -0pi -e 's/if (\[ "\$FIX_ROUNDS" -gt 0 \] && \[ -z "\$REBUILD_CI_HOLD" \] && \[ -z "\$\{REBUILD_CLONE:-\}" \] \\\n)/if false && $1/' "$p" ;;
    parked)  perl -0pi -e 's/\n       && ! rebuild_parked_at "\$pr" "\$\(jq -r .\.headRefOid \/\/ "". <<<"\$pj" 2>\/dev\/null\)"; then/\n       ; then/' "$p" ;;
    fixed)   perl -0pi -e 's/select\(type == "object" and \.fixed != true\)/select(type == "object")/' "$p" ;;
    whole)   perl -0pi -e 's/\\\(\.body \/\/ ""\)\\n"/\\(.line \/\/ "")\\n"/' "$p" ;;
    held)    perl -0pi -e 's/if why=\$\(rebuild_held "\$t" "\$pj" "\$lab"\); then/if false; then/' "$p" ;;
    cap)     perl -0pi -e 's/\[ "\$rounds" -gt "\$FIX_ROUNDS" \]/false/' "$p" ;;
    ledger)  perl -0pi -e 's/if \[ -n "\$hit" \] && \[ -n "\$at" \] && \[ -n "\$tat" \]; then/if false; then/' "$p" ;;
    stamp)   perl -0pi -e 's/stamp="\$at\|\$tat"/stamp="x|x"/' "$p" ;;
    unread)  perl -0pi -e 's/case "\$rc" in 0\|1\) ;; \*\) return 2 ;; esac\n    REBUILD_FINDINGS/case "\$rc" in 0|1) ;; *) rows="" ;; esac\n    REBUILD_FINDINGS/' "$p" ;;
    due)     perl -0pi -e 's/    ! grep -qx "\$n" "\$FINDING_DUE" 2>\/dev\/null \|\| return 0\n//' "$p" ;;
    due-reset) perl -0pi -e 's/  : > "\$FINDING_DUE" 2>\/dev\/null   # what this pass sees[^\n]*\n//; s/\n: > "\$FINDING_DUE" 2>\/dev\/null\n/\n/' "$p" ;;
    due-held) perl -0pi -e 's/    ! rebuild_held "\$t" "\$pj" "" >\/dev\/null \|\| return 1\n//' "$p" ;;
    stale)   perl -0pi -e 's/    \[ "\$kind" = hand \] \|\| return 1\n/    [ "\$kind" = hand ] || return 0\n/' "$p" ;;
    hand)    perl -0pi -e 's/(tr -d .\[:space:\].\)" \]) \|\| return 0 ;;/$1 || : ;;/' "$p" ;;
    hand-kept) perl -0pi -e 's/if \[ "\$kind" = finding \] && \[ -n "\$onq" \] && [^\n]*= hand \]; then/if false; then/' "$p" ;;
  esac
  cmp -s "$LIB" "$p" && { echo "plant $PLANT did not apply" >&2; exit 3; }
  printf '%s' "$p"
}
# run <snippet> — the snippet in one shell with the library loaded and this tick's open PRs
# read, as the tick has them: the pass and the spawn guard share that shell's due list.
run() {
  local l; l=$(lib) || exit 3
  OUT=$(cd "$REPO" && CLAIMED="${CLAIMED:-}" bash -c '
    . "$1/scripts/coordinator-env.sh" || exit 1
    . "$1/scripts/pr-red.sh" || exit 1
    . "$1/scripts/issue-status.sh" || exit 1
    . "$2" || exit 1
    PRS=$(cat "$3"); PRS_STALE=0
    eval "$4"' _ "$KIT" "$l" "$FIX/gh/prs-all.json" "$1" 2>&1)
}
pass() { run rebuild_pass; }
# passdue <ticket> <queue note> — the pass, then whether that note's fix round may start (due=0) or waits (due=1).
passdue() { NOTE="$2" run "rebuild_pass; rebuild_fix_due $1 \"\$NOTE\"; echo \"due=\$?\""; }

R=acme/widgets
api() { printf '%s\n' "$2" > "$FIX/gh/api-$(printf '%s' "$1" | tr '/?&=' '____').json"; }
c() { jq -nc --arg at "$1" --arg b "$2" '{created_at: $at, user: {login: "pm", type: "User"}, body: $b}'; }
HANDOFF=$(c 2026-11-29T04:00:00Z "Handed off at 073c14a — pull request ready, auto-merge armed.")
# The second review as a PM posted it: the Critical is the second of five, and the fifth is
# far past the 240 characters person-stop's one sentence keeps.
SECOND='**From the PM: a second review of this change.** Read-only, not run.

1. **Major — `act.ts:100` answers ok whatever the inner action returned.** The chat says "Done." with nothing scheduled.
2. **Critical — `crop-picture.ts:51` finds the picture by id, workspace and post only.** A scheduled post can be re-cropped by anyone in the workspace.
3. **Major — `crop-picture.ts:64` writes outside the action transaction.** The crop and its history row can land apart.
4. **Major — `act.ts:91` holds an interactive transaction around a slow inner action.** A slow picture is written and then reported as failed.
5. **Major — `act.ts:53` types args as a bare record.** A wrong guess returns a generic message, not the verb own one: THE-FIFTH-FINDING-MARKER.'
FINDING=$(c 2026-11-29T05:16:43Z "$SECOND")
FIXCOMMIT='{"event":"committed","message":"fix: crop goes through the edit guard","parents":[{"sha":"a"}],"committer":{"date":"2026-11-29T06:40:00Z"}}'
MERGECOMMIT='{"event":"committed","message":"Merge branch '"'"'develop'"'"' into tkt-101/work","parents":[{"sha":"a"},{"sha":"b"}],"committer":{"date":"2026-11-29T06:50:00Z"}}'
CLEARED=$(c 2026-11-29T07:00:00Z "Cleared: read the fix at the new head, all five are in.")
# world <ticket comments> <pr comments> <timeline> — what GitHub holds of ticket 101 and PR 90.
world() {
  api "repos/$R/issues/101/comments?per_page=100" "$1"
  api "repos/$R/issues/90/comments?per_page=100" "$2"
  api "repos/$R/pulls/90/reviews?per_page=100" "[]"
  api "repos/$R/issues/90/timeline?per_page=100" "$3"
  api "repos/$R/pulls/90" '{"number":90,"draft":false,"labels":[]}'
}
# pr <head> [labels-json] [updatedAt] [unit's conclusion] — ticket 101's one open PR, #90: handed off, green.
pr() {
  jq -n --arg sha "$1" --argjson l "${2:-[]}" --arg at "${3:-2026-11-29T05:16:43Z}" --arg c "${4:-SUCCESS}" \
    '[{number: 90, headRefName: "tkt-101/work", headRefOid: $sha, baseRefName: "develop", isDraft: false,
       mergeable: "MERGEABLE", mergeStateStatus: (if $c == "SUCCESS" then "CLEAN" else "BLOCKED" end), labels: $l,
       statusCheckRollup: [{name: "unit", status: "COMPLETED", conclusion: $c, completedAt: "2026-11-29T04:30:00Z",
                            detailsUrl: "https://github.com/acme/widgets/actions/runs/7101/job/1"}],
       updatedAt: $at, title: "the change"}]' > "$FIX/gh/prs-all.json"
}
# tk <labels> [updatedAt] — ticket 101 as the tick's batched read answers it.
tk() {
  fix_issue 101 OPEN "$1"
  jq --arg at "${2:-2026-11-29T05:00:00Z}" '. + {updatedAt: $at}' "$FIX/gh/issue-101.json" > "$FIX/gh/issue-101.json.t" && mv "$FIX/gh/issue-101.json.t" "$FIX/gh/issue-101.json"
}
fresh() {
  : > "$GH_LOG"; : > "$QLOG"; : > "$PSLOG"; rm -f "$C"/*.tsv "$C/queue.json"
  tk "status:in-review,P1"; pr head1
}
adds() { grep -c "^add 101 " "$QLOG"; }
asked() { grep -c '^findings 101 90$' "$PSLOG"; }
rounds() { awk -F'\t' '$1 == 90 { print $2 "/" $3 "/" $4 }' "$C/fix-rounds.did.tsv" 2>/dev/null; }
# queued <note> — that note is ticket 101's entry on the coordinator's queue (the recorder above writes none).
queued() { jq -n --arg note "$1" '{scope: "all", label: "all", tickets: [{n: 101, class: "new", note: $note, pinned: true, front: true}]}' > "$C/queue.json"; }
MACHINE='Fix: PR #90 — pm named a blocking finding

Fix round 1 of 2. The pull request is open on tkt-101/work and this run continues on that branch.'

fix_required unit
printf '[{"sha":"dev1"}]\n' > "$FIX/gh/api-repos_acme_widgets_commits_sha_develop_per_page_5.json"
printf '{"check_runs":[{"name":"unit","id":1,"status":"completed","conclusion":"success","completed_at":"2026-11-01T09:00:00Z"}]}\n' \
  > "$FIX/gh/api-repos_acme_widgets_commits_dev1_check-runs_per_page_100_filter_all.json"

if suite_case "a green PR, a person's blocking finding and no later commit: a fix round is queued with the whole comment, and may start"; then
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'
passdue 101 "$MACHINE"
want "queued once"                               "1" "$(adds)"
want_in "  first in line, the brief naming who"  '^add 101 --class new --first --note Fix: PR #90 — pm named a blocking finding$' "$(cat "$QLOG")"
want_in "  the brief continues the PR's branch"  'The pull request is open on tkt-101/work and this run continues on that branch' "$(cat "$QLOG")"
want_in "  it carries the line that grades the Critical" 'Critical — `crop-picture.ts:51`' "$(cat "$QLOG")"
want_in "  and the fifth finding, whole"         'act.ts:53.*THE-FIFTH-FINDING-MARKER' "$(cat "$QLOG")"
want_in "  with who named it, and where"         '^--- pm on PR #90 at 2026-11-29T05:16:43Z:$' "$(cat "$QLOG")"
want_in "  fix every finding, each with a test"  'Fix every finding each comment lists, whatever its grade, each with a test that fails without its fix, and change nothing else' "$(cat "$QLOG")"
want_in "  the fix does not clear it"            "clears it afterwards with a comment starting 'Cleared:'" "$(cat "$QLOG")"
want_in "  as a push, never a new pull request"  'do not open a new pull request' "$(cat "$QLOG")"
want_in "  the ticket goes back to ready"        'issue edit 101 .*--add-label status:ready' "$(cat "$GH_LOG")"
want "  the round is on the fix ledger, with its head, not spent" "1/head1/queued" "$(rounds)"
want_in "  it says so"                           'rebuild: PR #90 goes back to its builder on tkt-101/work — fix round 1 of 2 \(pm named a blocking finding\)' "$OUT"
want_in "  and the queued round may start, green as the PR is" '^due=0$' "$OUT"
want "  the PR is not closed"                    "0" "$(grep -c '^pr close' "$GH_LOG")"
echo "  a red PR with a finding: the round is the finding's"
fresh; pr head1 '[]' 2026-11-29T05:16:43Z FAILURE; world '[]' "[$HANDOFF,$FINDING]" '[]'
pass
want_in "  the brief is the person's finding"    '^add 101 --class new --first --note Fix: PR #90 — pm named a blocking finding$' "$(cat "$QLOG")"
echo "  a finding from before the hand-off is history: no round"
fresh; world '[]' "[$(c 2026-11-29T03:00:00Z "$SECOND"),$HANDOFF]" '[]'
pass
want "  nothing queued"                          "0" "$(adds)"
fi

if suite_case "the finding has a fix commit and no 'Cleared:': no round is queued, and a queued one does not start"; then
fresh; world '[]' "[$HANDOFF,$FINDING]" "[$FIXCOMMIT]"; queued "$MACHINE"
passdue 101 "$MACHINE"
want "nothing queued"                            "0" "$(adds)"
want "  no round on the ledger"                  "" "$(rounds)"
want_in "  the queued round waits"               '^due=1$' "$OUT"
want "  the ticket's status is not touched"      "0" "$(grep -c '^issue edit 101' "$GH_LOG")"
want "  it was read, and kept as fixed"          "fixed" "$(cut -f3 "$C/finding-reads.did.tsv")"
echo "  a merge of the trunk is not a fix: the round is queued"
fresh; world '[]' "[$HANDOFF,$FINDING]" "[$MERGECOMMIT]"
pass
want "  queued"                                  "1" "$(adds)"
fi

if suite_case "'Cleared:' after the finding: no round"; then
fresh; world "[$CLEARED]" "[$HANDOFF,$FINDING]" "[$FIXCOMMIT]"; queued "$MACHINE"
passdue 101 "$MACHINE"
want "nothing queued"                            "0" "$(adds)"
want_in "  a queued round does not start"        '^due=1$' "$OUT"
want "  kept as none standing"                   "none" "$(cut -f3 "$C/finding-reads.did.tsv")"
echo "  cleared with no fix commit at all: still no round"
fresh; world "[$CLEARED]" "[$HANDOFF,$FINDING]" '[]'
pass
want "  nothing queued"                          "0" "$(adds)"
fi

if suite_case "a person's other stop beside the finding: left exactly as it is, no round, nothing read"; then
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; pr head1 '[{"name":"do-not-merge"}]'
pass
want "do-not-merge on the PR: nothing queued"    "0" "$(adds)"
want_in "  left as it is"                        'rebuild: PR #90 left as it is — the PR carries do-not-merge' "$OUT"
want "  its findings are not asked for"          "0" "$(asked)"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; tk "status:in-review,P1,needs:owner-decision"
pass
want "a hold label on the ticket: nothing queued" "0" "$(adds)"
want_in "  left as it is"                        'rebuild: PR #90 left as it is — #101 waits on a person \(needs:owner-decision\)' "$OUT"
want "  the ticket's status is not touched"      "0" "$(grep -c '^issue edit 101' "$GH_LOG")"
echo "  parked for the PM by the run that fixed it (part 1): never picked up as a new round"
fresh; world '[]' "[$HANDOFF,$FINDING]" "[$FIXCOMMIT]"; tk "status:parked,status:pm-decision,P1"
pass
want "  nothing queued"                          "0" "$(adds)"
want "  nothing read"                            "0" "$(asked)"
echo "  a run holds the ticket: nothing read, nothing queued"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'
CLAIMED=101 pass
want "  nothing queued"                          "0" "$(adds)"
want "  nothing read"                            "0" "$(asked)"
echo "  a label put on the PR after the pass saw the finding: the queued round does not start"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'
NOTE="$MACHINE" run 'rebuild_pass; PRS=$(jq -c ".[0].labels = [{name: \"do-not-merge\"}]" <<<"$PRS"); rebuild_fix_due 101 "$NOTE"; echo "due=$?"'
want_in "  it waits"                             '^due=1$' "$OUT"
fi

if suite_case "one cap across kinds: a finding round counts with the red ones, then the ticket parks with the PR open"; then
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; printf '90\t1\told-head\tstarted\n' > "$C/fix-rounds.did.tsv"
pass
want_in "a red round already spent: the finding's is round 2 of 2" 'rebuild: PR #90 goes back to its builder on tkt-101/work — fix round 2 of 2 \(pm named a blocking finding\)' "$OUT"
want "  the one ledger counts it"                "2/head1/queued" "$(rounds)"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; printf '90\t2\told-head\tstarted\n' > "$C/fix-rounds.did.tsv"
pass
want_in "both rounds spent: the last round, the base merged in first" 'rebuild: PR #90 goes back to its builder on tkt-101/work — the last fix round, 3 \(develop merged in first\)' "$OUT"
want_in "  its brief still carries the finding whole" 'THE-FIFTH-FINDING-MARKER' "$(cat "$QLOG")"
want_in "  after the merge of the base"          'Merge origin/develop into tkt-101/work first' "$(cat "$QLOG")"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; printf '90\t3\told-head\tstarted\n' > "$C/fix-rounds.did.tsv"
pass
want "the last round spent too: no further round" "0" "$(adds)"
want_in "  the ticket parks for the PM"          'issue edit 101 .*--add-label status:parked' "$(cat "$GH_LOG")"
want_in "  the PR left open"                     'rebuild: parked #101 for the PM — 3 fix round\(s\), PR #90 left open \(pm named a blocking finding\)' "$OUT"
want "  never closed"                            "0" "$(grep -c '^pr close' "$GH_LOG")"
: > "$GH_LOG"; pass
want "  the same head next tick: nothing queued, nothing written" "0/0" "$(adds)/$(grep -c '^issue edit 101' "$GH_LOG")"
pr head1 '[]' 2026-11-29T09:00:00Z; : > "$PSLOG"; : > "$GH_LOG"; pass
want "  a comment later, still parked at this head: its findings are not asked for, nothing is written" "0/0" "$(asked)/$(grep -c '^issue ' "$GH_LOG")"
fi

if suite_case "the read ledger: a PR is asked for its findings only when its updatedAt or its ticket's has moved"; then
fresh; world '[]' "[$HANDOFF]" '[]'
pass
want "first seen: asked once"                    "1" "$(asked)"
want "  the answer is kept against both stamps"  "90 2026-11-29T05:16:43Z|2026-11-29T05:00:00Z none []" "$(tr '\t' ' ' < "$C/finding-reads.did.tsv")"
pass; pass
want "two quiet passes on: not asked again"      "1" "$(asked)"
echo "  a comment on the PR moves its updatedAt: asked once more, and the finding is seen"
world '[]' "[$HANDOFF,$FINDING]" '[]'; pr head1 '[]' 2026-11-29T05:17:00Z
pass
want "  asked a second time"                     "2" "$(asked)"
want "  the round is queued"                     "1" "$(adds)"
queued "$MACHINE"; passdue 101 "$MACHINE"
want "  a quiet pass: the kept answer, no read"  "2" "$(asked)"
want_in "  and the queued round is still due on it" '^due=0$' "$OUT"
want "  never queued twice"                      "1" "$(adds)"
echo "  a comment on the ticket moves the ticket's updatedAt: asked once more, and the clearing is seen"
world "[$CLEARED]" "[$HANDOFF,$FINDING]" '[]'; tk "status:ready,P1" 2026-11-29T07:00:00Z
passdue 101 "$MACHINE"
want "  asked a third time"                      "3" "$(asked)"
want_in "  cleared: the queued round does not start" '^due=1$' "$OUT"
echo "  the PR closes: its row leaves the ledger"
printf '[]\n' > "$FIX/gh/prs-all.json"; pass
want "  pruned to the open PRs"                  "" "$(cat "$C/finding-reads.did.tsv" 2>/dev/null)"
echo "  an answer that could not be read is never kept"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; rm -f "$FIX/gh/api-repos_acme_widgets_issues_90_timeline_per_page_100.json"
pass
want_in "  it says so"                           'rebuild: PR #90 — whether a person named a blocking finding on it could not be read' "$OUT"
want "  nothing queued on an unread answer"      "0" "$(adds)"
want "  nothing kept"                            "" "$(cat "$C/finding-reads.did.tsv" 2>/dev/null)"
pass
want "  asked again next pass"                   "2" "$(asked)"
fi

if suite_case "a note a person queued by hand for the open PR is its fix round: the note is the brief"; then
HAND='Fix: PR #90 — the crop skips the edit guard; route it through editablePostRefusal, with a test'
fresh; world '[]' "[$HANDOFF]" '[]'; queued "$HAND"
passdue 101 "$HAND"
want_in "a green PR, no finding on GitHub, the note says what to fix: it may start" '^due=0$' "$OUT"
want "  the pass queues nothing of its own"      "0" "$(adds)"
echo "  a bare note says nothing to fix: it waits on a green PR with no finding"
passdue 101 "Fix: PR #90"
want_in "  it waits"                             '^due=1$' "$OUT"
echo "  a bare note, and a finding stands unfixed on the PR: it starts, and the pass leaves the note as written"
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'; queued "Fix: PR #90"
passdue 101 "Fix: PR #90"
want_in "  it may start"                         '^due=0$' "$OUT"
want "  the person's note is not written over"   "0" "$(adds)"
want_in "  and the pass says so"                 'rebuild: PR #90 — pm named a blocking finding, and a fix note a person queued for it waits for a place; left as written' "$OUT"
echo "  a round for red checks, the PR green since: still waits, finding or not"
fresh; world '[]' "[$HANDOFF]" '[]'
passdue 101 "Fix: PR #90 — required check(s) failed: unit"
want_in "  it waits"                             '^due=1$' "$OUT"
echo "  a hand note on a PR a person holds: it waits"
fresh; world '[]' "[$HANDOFF]" '[]'; pr head1 '[{"name":"do-not-merge"}]'
passdue 101 "$HAND"
want_in "  it waits"                             '^due=1$' "$OUT"
fi

if suite_case "what an earlier tick saw is not this tick's: the due list starts empty each pass"; then
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'
pass
want "the pass listed the PR as due"             "90" "$(cat "$C/finding-due.did.tsv")"
tk "status:parked,status:pm-decision,P1"
passdue 101 "$MACHINE"
want "a person holds it the next tick: the list is empty" "" "$(cat "$C/finding-due.did.tsv")"
want_in "  and the queued round does not start"  '^due=1$' "$OUT"
fi

if suite_case "shadow says what it would do and writes nothing"; then
fresh; world '[]' "[$HANDOFF,$FINDING]" '[]'
COORDINATOR_SHADOW=1 pass
want_in "it says it would send it back"          'rebuild: would send PR #90 back to its builder — fix round 1 of 2 \(pm named a blocking finding\)' "$OUT"
want "  nothing queued"                          "0" "$(adds)"
want "  no label written"                        "0" "$(grep -c '^issue edit 101' "$GH_LOG")"
want "  no round on either ledger"               "" "$(cat "$C"/fix-rounds.* 2>/dev/null)"
fi

# EACH PLANT RUNS THE CASES THAT PIN ITS RULE, not the whole suite again (rebuild.test.sh).
plant_cases() { # <plant> — the cases that pin it, as a SUITE_ONLY pattern
  case "$1" in
    kind|asked|whole) echo '^a green PR, a person.s blocking finding' ;;
    fixed)            echo '^the finding has a fix commit' ;;
    held|due-held)    echo '^a person.s other stop beside the finding' ;;
    cap|parked)       echo '^one cap across kinds' ;;
    ledger|stamp|unread) echo '^the read ledger' ;;
    due|stale)        echo '^a green PR, a person.s blocking finding|^the finding has a fix commit' ;;
    due-reset)        echo '^what an earlier tick saw' ;;
    hand|hand-kept)   echo '^a note a person queued by hand' ;;
  esac
}
if [ -z "${PLANT:-}" ] && [ -z "${NO_PLANTS:-}" ] && [ -z "${SUITE_ONLY:-}" ]; then
  echo "--- every rule's plant fails its case ---"
  for p in kind asked fixed whole held cap parked ledger stamp unread due due-reset due-held stale hand hand-kept; do
    only=$(plant_cases "$p")
    PLANT=$p SUITE_ONLY="$only" bash "$0" >"$FIX/plant.out" 2>&1; rc=$?
    want "plant $p: its case fails"              "1" "$([ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] && echo 1 || echo "rc=$rc")"
    want_in "  on an assertion, not for want of a case" 'MISMATCH' "$(grep -m1 -E 'MISMATCH|no case matches' "$FIX/plant.out")"
  done
fi

suite_end "$FAILED"
