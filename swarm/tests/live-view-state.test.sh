#!/usr/bin/env bash
# live-view-state.test.sh — a finished row says where its ticket REALLY stands, read
# from GitHub; another machine's build is shown by its claim, and nothing about it is
# invented.
#
# Measured 2026-10-21 on /api/agents: six rows read outcome "success" and the header
# "1 shipped · 15 in review", and none of the six had merged. "success" meant only
# that the builder handed off a pull request, and every row had pr "" and at null.
# Run: bash "$0"     LIVE_VIEW_DIR=<dir> runs it against another copy of the page.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
swarm_fixture
on_exit_keep_status 'fix_stop_builds; rm -rf "$FIX"'
command -v node >/dev/null 2>&1 || { suite_skip "SKIP live-view-state: node is not on PATH"; }
LV="${LIVE_VIEW_DIR:-$HERE/../live-view}"

NOW_S=$(date +%s)
iso() { node -e 'console.log(new Date(Number(process.argv[1]) * 1000).toISOString().replace(/\.\d{3}Z$/, "Z"))' "$1"; }
hhmm() { node -e 'const d = new Date(Number(process.argv[1]) * 1000); console.log(String(d.getHours()).padStart(2, "0") + ":" + String(d.getMinutes()).padStart(2, "0"))' "$1"; }
NOW_ISO=$(iso "$NOW_S")
MERGED_S=$(( NOW_S - 60 )); MERGED_ISO=$(iso "$MERGED_S"); MERGED_HM=$(hhmm "$MERGED_S")
SINCE=$(node -e 'const d = new Date(); d.setHours(0, 0, 0, 0); console.log(d.toISOString().replace(/\.\d{3}Z$/, "Z"))')

snap() { # [server dir]
  local mjs="${1:-$LV}/server.mjs"
  SWARM_REPO=acme/widgets SWARM_TITLES="$FIX/titles.json" SWARM_GH="$BIN/gh" \
  SWARM_PROGRESS_SYNC=1 SWARM_HOST=laptop SWARM_OWNER_NAME=Dom BRANCH_PREFIX=tkt- SWARM_SERVER_MJS="$mjs" \
  node --input-type=module -e "
    import { pathToFileURL } from 'node:url'
    const { snapshot } = await import(pathToFileURL(process.env.SWARM_SERVER_MJS).href)
    console.log(JSON.stringify(snapshot()))"
}
page_render() { # <page dir> <snapshot> — every element the page wrote, as id=html lines
  printf '%s' "$2" > "$FIX/snap.json"
  PAGE="$1/index.html" SNAP="$FIX/snap.json" node -e '
    const fs = require("fs"), vm = require("vm")
    const html = fs.readFileSync(process.env.PAGE, "utf8")
    const js = html.slice(html.indexOf("<script>") + 8, html.lastIndexOf("</script>"))
    const els = {}
    const el = (id) => (els[id] ||= { textContent: "", innerHTML: "", hidden: false })
    const ctx = { document: { getElementById: el }, fetch: () => new Promise(() => {}), setInterval: () => 0, console }
    vm.createContext(ctx); vm.runInContext(js + "\n;globalThis.__render = render", ctx)
    ctx.__render(JSON.parse(fs.readFileSync(process.env.SNAP, "utf8")))
    for (const [k, v] of Object.entries(els)) console.log(k + "=" + (v.innerHTML || v.textContent).replace(/\s+/g, " "))' 2>&1
}
PLAIN="$STATE/plain"
row_of() { printf '%s' "$1" | jq -r --arg t "$2" ".done[] | select(.ticket==\$t) | $3"; }

echo "--- the fixture: handed-off pull requests in every state, two merges, a stop ---"
fix_ended 2101 follow; printf 3101 > "$PLAIN/2101/pr"
for t in 2102 2103 2104 2105 2106 2109 2110 2111 2112 2114 2115; do fix_ended "$t" follow; done
fix_ended 2107 write "the ticket names two repos and the build cannot tell which"
fix_ended 2108 write
ok_run() { printf '{"name":"%s","status":"COMPLETED","conclusion":"SUCCESS"}' "$1"; }
at_run() { printf '{"name":"%s","status":"COMPLETED","conclusion":"%s","completedAt":"%s"}' "$1" "$2" "$3"; }
busy_run() { printf '{"name":"%s","status":"IN_PROGRESS","conclusion":null}' "$1"; }
red_run() { printf '{"name":"%s","status":"COMPLETED","conclusion":"FAILURE"}' "$1"; }
pr() { # <number> <ticket> <mergeable> <labels json> <checks...>
  local n=$1 t=$2 m=$3 l=$4; shift 4
  local c; c=$(IFS=,; printf '%s' "$*")
  printf '{"number":%s,"headRefName":"tkt-%s/work","headRefOid":"h%s","mergeable":"%s","labels":%s,"closingIssuesReferences":[],"statusCheckRollup":[%s]}' "$n" "$t" "$n" "$m" "$l" "$c"
}
{ echo '['
  pr 3101 2101 MERGEABLE '[]' "$(ok_run 'Code gates')" "$(busy_run 'Unit tests')" "$(busy_run 'Build web')"; echo ','
  pr 3102 2102 MERGEABLE '[]' "$(red_run 'Code gates')" "$(ok_run 'Build web')"; echo ','
  pr 3103 2103 MERGEABLE '["needs:human-approval"]' "$(red_run 'approval-gate')" "$(ok_run 'Code gates')"; echo ','
  pr 3104 2104 CONFLICTING '[]' "$(ok_run 'Code gates')"; echo ','
  pr 3105 2105 MERGEABLE '[]' "$(busy_run 'Design critic')" "$(ok_run 'Code gates')"; echo ','
  pr 3110 2110 MERGEABLE '[]' "$(at_run 'Lesson' SKIPPED 2026-10-21T10:00:00Z)" "$(at_run 'Lesson' FAILURE 2026-10-21T13:00:00Z)" \
    "$(at_run 'Code gates' FAILURE 2026-10-21T10:00:00Z)" "$(at_run 'Code gates' SUCCESS 2026-10-21T13:00:00Z)"; echo ','
  pr 3111 2111 CONFLICTING '[]' "$(red_run 'Code gates')"; echo ','
  pr 3112 2112 MERGEABLE '[]' "$(red_run 'Unit tests')" "$(busy_run 'Build web')" "$(busy_run 'Lint')"; echo ','
  pr 3114 2114 MERGEABLE '["needs:human-approval"]' "$(red_run 'Widths and contrast on changed routes')" "$(red_run 'approval-gate')" "$(ok_run 'Code gates')"; echo ','
  pr 3115 2115 MERGEABLE '[]' "$(red_run 'Lesson / Every fix ships a lesson')" "$(busy_run 'Code gates')" "$(busy_run 'Did develop move this PR')"
  echo ']'; } > "$STATE/swarm/prs.json"
jq -e . "$STATE/swarm/prs.json" >/dev/null || bad "the open-PR fixture is not JSON"
cat > "$STATE/swarm/board.json" <<JSON
{"at":"$NOW_ISO","since":"$SINCE","claims":[],"open":[
 {"number":2107,"title":"x","labels":["status:parked"]},{"number":2108,"title":"x","labels":["status:needs-human"]}]}
JSON
cat > "$FIX/gh/api-repos_acme_widgets_pulls_state_closed_sort_updated_direction_desc_per_page_100.json" <<JSON
[{"number":3106,"title":"fix(desk): the strip","merged_at":"$MERGED_ISO","closed_at":"$MERGED_ISO","head":{"ref":"tkt-2106/strip"},"body":""},
 {"number":3109,"title":"feat: other","merged_at":"$MERGED_ISO","closed_at":"$MERGED_ISO","head":{"ref":"someone/else"},"body":"Closes #2109"},
 {"number":3001,"title":"old, closed unmerged","merged_at":null,"closed_at":"$MERGED_ISO","head":{"ref":"tkt-2101/old"},"body":""}]
JSON
# The open heads, fresh: 3104's copy is of its current head, 3111's of an older one.
printf '[{"number":3104,"head":{"sha":"h3104"}},{"number":3111,"head":{"sha":"a-newer-push"}}]\n' \
  > "$FIX/gh/api-repos_acme_widgets_pulls_state_open_sort_updated_direction_desc_per_page_100.json"
# The trunk's ruleset: what blocks a merge. Widths and the lesson are report-only.
cat > "$FIX/gh/api-repos_acme_widgets_rules_branches_develop.json" <<'JSON'
[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"Code gates"},{"context":"Unit tests"},
 {"context":"Build web"},{"context":"Lint"},{"context":"approval-gate"}]}},{"type":"pull_request","parameters":{}}]
JSON
cat > "$FIX/gh/api-search_issues.json" <<JSON
{"total_count":2,"items":[{"number":3106,"title":"fix(desk): the strip","closed_at":"$MERGED_ISO","pull_request":{"merged_at":"$MERGED_ISO"}},
 {"number":3109,"title":"feat: other","closed_at":"$MERGED_ISO","pull_request":{"merged_at":"$MERGED_ISO"}}]}
JSON

s=$(snap)
echo "--- a handed-off pull request still open is NOT success, NOT shipped: it shows its real state ---"
want "2 of its checks still running"          "Waiting for checks (2 running)" "$(row_of "$s" 2101 .now.text)"
want "a red check, by name"                   "A check failed: Code gates" "$(row_of "$s" 2102 .now.text)"
want "the approval check red under a hold is the sign-off" "Waiting for sign-off" "$(row_of "$s" 2103 .now.text)"
want "a clash"                                "Clashes with newer code" "$(row_of "$s" 2104 .now.text)"
want "the design critic still running"        "Waiting for design review" "$(row_of "$s" 2105 .now.text)"
want "a clash read on an older head is not believed" "Waiting for checks on the newest push" "$(row_of "$s" 2111 .now.text)"
red=$(cd "$LV" && BRANCH_PREFIX=tkt- node --input-type=module -e '
  import { prRowsByTicket } from "./server.mjs"
  const r = prRowsByTicket(process.argv[1], { "3104": "h3104", "3111": "a-newer-push" })
  console.log(r["2104"].red + " " + r["2111"].red)' "$STATE/swarm/prs.json")
want "the board's red believes a clash only on the current head too" "true false" "$red"
want "a failure outranks running, and says what still runs" "A check failed: Unit tests (2 still running)" "$(row_of "$s" 2112 .now.text)"
want "each check by its newest run: a failure after a skip fails, a pass after a failure passes" "lesson" "$(row_of "$s" 2110 '.now.notes[0] // .now.text')"
want "a report-only failure is not the state"  "Checks passed — waiting to merge" "$(row_of "$s" 2110 .now.text)"
want "only a REQUIRED check's failure is"      "A check failed: Code gates" "$(row_of "$s" 2102 .now.text)"
want "report-only reds beside a hold: the sign-off, with the note" "Waiting for sign-off|widths" "$(row_of "$s" 2114 '"\(.now.text)|\(.now.notes | join(","))"')"
want "a report-only red while a required check runs: waiting for that one" "Waiting for checks (1 running)|lesson" "$(row_of "$s" 2115 '"\(.now.text)|\(.now.notes | join(","))"')"
want "the ruleset was read once"              "1" "$(grep -c 'rules/branches/develop' "$GH_LOG")"
sn=$(SWARM_NONBLOCKING_CHECKS='["Code gates"]' snap)
want "a check the project names report-only never blocks" "Checks passed — waiting to merge|code gates" "$(row_of "$sn" 2102 '"\(.now.text)|\(.now.notes | join(","))"')"
want_not_in "no row's state says success or shipped" '(success|shipped)' "$(printf '%s' "$s" | jq -r '.done[] | "\(.now.text) \(.now.state)"' | tr 'A-Z' 'a-z')"
want_not_in "nor does the header"             '(success|shipped)' "$(printf '%s' "$s" | jq -r '.doneSummary' | tr 'A-Z' 'a-z')"
want_not_in "no row carries the CLI's word"   'success' "$(printf '%s' "$s" | jq -c '.done[]' | tr 'A-Z' 'a-z')"
want "each row has its PR"                    "3101" "$(row_of "$s" 2101 .pr)"
want "and its link"                           "https://github.com/acme/widgets/pull/3101" "$(row_of "$s" 2101 .prUrl)"
want "and when it finished"                   "$(cut -d" " -f1 "$PLAIN/2101/log")" "$(row_of "$s" 2101 .at)"
want "no row without a finished-at time"      "0" "$(printf '%s' "$s" | jq '[.done[] | select(.at == null or .finishedAt == null)] | length')"

rr=$(cd "$LV" && node --input-type=module -e '
  import { rollupOf } from "./progress.mjs"
  const at = (name, conclusion, completedAt) => ({ name, status: "COMPLETED", conclusion, completedAt })
  const r = rollupOf({ number: 1, statusCheckRollup: [at("Lesson", "SKIPPED", "2026-10-21T10:00:00Z"), at("Lesson", "FAILURE", "2026-10-21T13:00:00Z"),
    at("Code gates", "FAILURE", "2026-10-21T10:00:00Z"), at("Code gates", "SUCCESS", "2026-10-21T13:00:00Z")] })
  console.log(r.total + " " + r.fail + " " + r.pending)')
want "the live card's PR cell reads each check by its newest run too" "2 1 0" "$rr"
printf '{"contexts":["Code gates"]}\n' > "$FIX/req.json"
rq=$(cd "$LV" && SWARM_REQUIRED_CHECKS_FILE="$FIX/req.json" node --input-type=module -e '
  import { rollupOf } from "./progress.mjs"
  const red = (name) => ({ name, status: "COMPLETED", conclusion: "FAILURE", completedAt: "2026-10-21T13:00:00Z" })
  console.log(rollupOf({ number: 1, statusCheckRollup: [red("Lesson"), red("Code gates")] }).fail)')
want "and turns red only for a required check" "1" "$rq"
red=$(cd "$LV" && node --input-type=module -e '
  import { prRed } from "./server.mjs"
  const at = (name, conclusion, completedAt) => ({ name, status: "COMPLETED", conclusion, completedAt })
  console.log(prRed({ statusCheckRollup: [at("Code gates", "FAILURE", "2026-10-21T10:00:00Z"), at("Code gates", "SUCCESS", "2026-10-21T13:00:00Z")] })
    + " " + prRed({ statusCheckRollup: [at("Unit tests", "SKIPPED", "2026-10-21T10:00:00Z"), at("Unit tests", "FAILURE", "2026-10-21T13:00:00Z")] }))')
want "and so does the board's red: a pass after a failure is not red, a failure after a skip is" "false true" "$red"

echo "--- a merged pull request reads Merged <time>, by branch or by its closing word ---"
want "by branch"                              "Merged $MERGED_HM" "$(row_of "$s" 2106 .now.text)"
want "by 'Closes #'"                          "Merged $MERGED_HM" "$(row_of "$s" 2109 .now.text)"
want "with its PR"                            "3106" "$(row_of "$s" 2106 .pr)"
want "merged today: the count"                "2" "$(printf '%s' "$s" | jq '.mergedToday.total')"
want "and each pull request"                  "3106 3109" "$(printf '%s' "$s" | jq -r '[.mergedToday.items[].number] | sort | join(" ")')"
want "counted from local midnight"            "$SINCE" "$(printf '%s' "$s" | jq -r '.mergedToday.since')"

echo "--- a stopped build gives its reason; the owner's label names the owner ---"
want "the build's own words"                  "Stopped: the ticket names two repos and the build cannot tell which" "$(row_of "$s" 2107 .now.text)"
want "waiting on the owner, by name"          "Waiting on Dom" "$(row_of "$s" 2108 .now.text)"

echo "--- the page draws those states, the links and Merged today ---"
r=$(page_render "$LV" "$s")
want_in "the open PR's state on the row"      '^done=.*Waiting for checks \(2 running\)</span><div class="note"><a href="https://github.com/acme/widgets/pull/3101"' "$r"
want_in "the merge and its time"              "^done=.*Merged $MERGED_HM</span>" "$r"
want_in "report-only reds are a muted note on the row" '^done=.*Waiting for sign-off</span>.*<div class="note muted">notes: widths</div>' "$r"
want_not_in "and never the pill"               '^done=.*pill [a-z]+">A check failed: (Widths|Lesson)' "$r"
want_in "the stop and its reason"             '^done=.*Stopped: the ticket names two repos and the build cannot tell which</span>' "$r"
want_in "a finished-at time on each row"      '^done=.*finished ' "$r"
want_not_in "no success or shipped anywhere on the rows" '^done=.*([Ss]uccess|[Ss]hipped)' "$r"
want_not_in "nor in the header"               '^donehead=.*([Ss]uccess|[Ss]hipped)' "$r"
# Owner, 2026-12-06: the list is every merge. Today's ride on the snapshot until the
# history's own read lands; its heading is the all-time count, so no count until then.
want_in "Merged, not Merged today"            '^mergedhead=Merged$' "$r"
want_in "today's merges under Today, linked, with the time" "^merged=<div class=\"mgroup\" data-key=\"day-[0-9-]+\"><h3 class=\"mday\">Today <span>· 2</span></h3>.*href=\"https://github.com/acme/widgets/pull/3106\".*<span class=\"when\">$MERGED_HM</span>" "$r"

echo "--- one batched read of PR states, kept, never per row ---"
want "the closed list was read once"          "1" "$(grep -c 'pulls?state=closed' "$GH_LOG")"
want "today's merges once"                    "1" "$(grep -c '^api search/issues' "$GH_LOG")"
want "and no per-row PR read"                 "0" "$(grep -cE '^pr (view|list)' "$GH_LOG")"
snap >/dev/null
want "a second look inside the minute asks again for neither" "2" "$(grep -cE 'pulls\?state=closed|^api search/issues' "$GH_LOG")"

echo "--- another machine's build is its claim: where and since when, and nothing invented ---"
fix_building 2201
cat > "$STATE/swarm/claims.json" <<JSON
{"at":"$NOW_ISO","claims":[{"issue":"2201","host":"laptop"},
 {"issue":"2301","host":"studio-mac","claimedAt":"$(iso $(( NOW_S - 1200 )))"}]}
JSON
s=$(snap)
r=$(page_render "$LV" "$s")
want "this machine's own build is live, the other is elsewhere" "2201 2301" "$(printf '%s' "$s" | jq -r '"\(.live[0].ticket) \(.elsewhere[0].ticket)"')"
want_in "the local row reads its step from the build's phase" '^building=.*This machine \(laptop\) · .*<b>Building</b>' "$r"
want_in "the remote row is the grey ring, its machine and since when" '<span class="dot away"[^>]*></span><div class="main"> <div class="title">Ticket 2301.*On studio-mac · claimed 20 min ago' "$r"

echo "--- planted: each rule removed is seen ---"
P="$FIX/lv-plant"; mkdir -p "$P"
plant() { # <file> <exact text> [replacement]
  cp "$LV"/*.mjs "$LV/index.html" "$P/"
  python3 - "$P/$1" "$2" "${3:-}" <<'PY' || bad "plant did not land: $2"
import sys
p, a, b = sys.argv[1], sys.argv[2], sys.argv[3]; s = open(p).read()
if s.count(a) != 1: sys.exit(1)
open(p, "w").write(s.replace(a, b))
PY
}
rm -f "$STATE/swarm/claims.json"; fix_stop_builds; rm -rf "$PLAIN/2201"
plant server.mjs "    if (!o || at >= o.at) by.set(name, { busy, failed, good, at })" "    by.set(name, { busy: (o && o.busy) || busy, failed: (o && o.failed) || failed, good: (o && o.good) || good, at })"
got=$(row_of "$(snap "$P")" 2110 .now.text)
[ "$got" != "A check failed: Lesson" ] && ok "planted: every run of a check counted alike → 2110 reads '$got' → red" || bad "planted: the newest-run rule dropped and the test cannot see it"
plant server.mjs "    const row = { number: p.number, red: ['clash', 'failed'].includes(status.state)," "    const row = { number: p.number, red: prRed(p),"
got=$(cd "$P" && BRANCH_PREFIX=tkt- node --input-type=module -e '
  import { prRowsByTicket } from "./server.mjs"
  console.log(prRowsByTicket(process.argv[1], { "3111": "a-newer-push" })["2111"].red)' "$STATE/swarm/prs.json")
[ "$got" = "true" ] && ok "planted: the board's red from the copy alone → a stale clash is red → red" || bad "planted: the board's red from the copy alone and the test cannot see it ($got)"
plant server.mjs "  const blocks = (n) => !rules.nonBlocking.has(n) && (!rules.required || rules.required.has(n))" "  const blocks = () => true"
got=$(row_of "$(snap "$P")" 2114 .now.text)
[ "$got" != "Waiting for sign-off" ] && ok "planted: every red blocks again → 2114 reads '$got' → red" || bad "planted: the required-only rule dropped and the test cannot see it"
plant index.html "  const notes = (n.notes || []).length ? \`<div class=\"note muted\">notes: \${esc(n.notes.join(', '))}</div>\` : ''" "  const notes = ''"
[ "$(page_render "$P" "$(snap)" | grep '^done=' | grep -c 'notes: widths')" = 0 ] && ok "planted: the page drops the notes → red" || bad "planted: the page drops the notes and the test cannot see it"
plant server.mjs "heads && heads[String(p.number)] && p.headRefOid && heads[String(p.number)] !== p.headRefOid" "false"
got=$(row_of "$(snap "$P")" 2111 .now.text)
[ "$got" != "Waiting for checks on the newest push" ] && ok "planted: no head check → 2111 reads '$got' → red" || bad "planted: the head check dropped and the test cannot see it"
plant server.mjs "busy.length ? \`\${busy.length} still running\` : ''" "''"
got=$(row_of "$(snap "$P")" 2112 .now.text)
[ "$got" != "A check failed: Unit tests (2 still running)" ] && ok "planted: the running count dropped → 2112 reads '$got' → red" || bad "planted: the running count dropped and the test cannot see it"
plant server.mjs "'Waiting for checks on the newest push' } : openPrState(p)" "'Waiting for checks on the newest push' } : { state: 'checks', text: 'Waiting for checks' }"
got=$(row_of "$(snap "$P")" 2101 .now.text)
[ "$got" != "Waiting for checks (2 running)" ] && ok "planted: no open-PR state → 2101 reads '$got' → red" || bad "planted: the open-PR state dropped and the test cannot see it"
plant server.mjs "  if (closed && closed.mergedAt && !(open && open.number > closed.number)) {" "  if (false) {"
got=$(row_of "$(snap "$P")" 2106 .now.text)
[ "$got" != "Merged $MERGED_HM" ] && ok "planted: no merge rule → 2106 reads '$got' → red" || bad "planted: the merge rule dropped and the test cannot see it"
plant server.mjs "  if (d.stopped) return at('stopped', \`Stopped: \${cut(d.stopped, 160)}\`, open ? { pr: open.number } : {})"
got=$(row_of "$(snap "$P")" 2107 .now.text)
[ "$got" != "Stopped: the ticket names two repos and the build cannot tell which" ] && ok "planted: the reason dropped → 2107 reads '$got' → red" || bad "planted: the build's reason dropped and the test cannot see it"
plant server.mjs "  guard('pr states', () => refreshPrStates(now))"
rm -f "$STATE/swarm/pr-states.json"
got=$(snap "$P" | jq -c '.mergedToday')
[ "$got" = "null" ] && ok "planted: the PR-state read dropped → merged today reads $got → red" || bad "planted: the PR-state read dropped and the test cannot see it"
plant index.html "  if (s.mergedToday) mergeRows(s.mergedToday.items)"
[ "$(page_render "$P" "$(snap)" | grep '^merged=' | grep -c 'pull/3106')" = 0 ] && ok "planted: the page drops today's merges → no link → red" || bad "planted: the page drops today's merges and the test cannot see it"

suite_end "$FAILED"
