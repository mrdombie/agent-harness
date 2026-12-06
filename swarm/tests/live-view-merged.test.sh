#!/usr/bin/env bash
# live-view-merged.test.sh — the Merged list is every merge into the trunk, newest
# first, grouped by day, read a page at a time back through the whole history.
#
# Owner, 2026-12-06: "merged today is always in the 24 hours the list should just be
# everything please". The list read only `merged:>=<midnight>`, at most 100 rows.
# The forge's search cannot sort by merge time and stops at 1000 results, so the
# history is read one local day at a time and paged by whole days back from a cursor.
# Run: bash "$0"     LIVE_VIEW_DIR=<dir> runs it against another copy of the page.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
swarm_fixture
on_exit_keep_status 'rm -rf "$FIX"'
command -v node >/dev/null 2>&1 || { suite_skip "SKIP live-view-merged: node is not on PATH"; }
command -v jq >/dev/null 2>&1 || { suite_skip "SKIP live-view-merged: jq is not on PATH"; }
LV="${LIVE_VIEW_DIR:-$HERE/../live-view}"

# The history: 60 merges a day today and the five days before, 130 on the day
# before that (a day past one search page), then a gap of 45 quiet days (longer
# than one page looks back), then 3 old merges. One merge into another branch.
export HIST="$FIX/history.json"
node -e '
  const out = [], day = (back, h, m) => { const d = new Date(); d.setHours(0, 0, 0, 0); d.setDate(d.getDate() - back); d.setHours(h, m); return d }
  let n = 5000
  const add = (back, count, base = "develop") => { for (let i = 0; i < count; i++) { const at = day(back, 0, 0); at.setMinutes(Math.floor(i * 1430 / count) + 1)
    if (back === 0 && at > new Date()) at.setTime(Date.now() - (i + 1) * 1000)
    out.push({ number: n++, title: `feat(desk): change ${n}`, merged_at: at.toISOString().replace(/\.\d{3}Z$/, "Z"), base }) } }
  for (let b = 0; b <= 5; b++) add(b, 60)
  add(6, 130)
  add(52, 3)
  add(1, 1, "main")
  require("fs").writeFileSync(process.argv[1], JSON.stringify(out))' "$HIST"
ALL=$(jq '[.[] | select(.base == "develop")] | length' "$HIST")

# A search that answers like the forge: the query's merged window and base, 100 a page.
cat > "$FIX/gh-search" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
q=""; page=1; per=30; jqx=""; prev=""
for a in "$@"; do
  case "$prev" in -f) case "$a" in q=*) q="${a#q=}" ;; page=*) page="${a#page=}" ;; per_page=*) per="${a#per_page=}" ;; esac ;; --jq) jqx="$a" ;; esac
  prev="$a"
done
[ "$1 $2" = "api search/issues" ] || exit 1
node -e '
  const [q, page, per, file] = process.argv.slice(1)
  const rows = JSON.parse(require("fs").readFileSync(file, "utf8"))
  const base = (/base:(\S+)/.exec(q) || [])[1]
  const win = /merged:(\S+)\.\.(\S+)/.exec(q), upto = /merged:<=(\S+)/.exec(q)
  const hit = rows.filter((r) => (!base || r.base === base)
    && (!win || (r.merged_at >= win[1] && r.merged_at <= win[2])) && (!upto || r.merged_at <= upto[1]))
    .sort((a, b) => a.number - b.number)   // best match: not the merge order
  const items = hit.slice((page - 1) * per, page * per)
    .map((r) => ({ number: r.number, title: r.title, closed_at: r.merged_at, pull_request: { merged_at: r.merged_at } }))
  console.log(JSON.stringify({ total_count: hit.length, incomplete_results: false, items }))' "$q" "$page" "$per" "$HIST" | jq -c "${jqx:-.}"
SH
chmod +x "$FIX/gh-search"

export SWARM_GH="$FIX/gh-search" SWARM_REPO=acme/widgets SWARM_RUNS_DIR="$STATE/runs" SWARM_PROGRESS_SYNC=1
export SWARM_MERGED_FILE="$STATE/swarm/merged-history.json" SWARM_INTEGRATION_BRANCH=develop
walk() { # [server dir] — every page from the newest back to the end, one JSON line per page
  SWARM_SERVER_MJS="${1:-$LV}/server.mjs" node --input-type=module -e "
    import { pathToFileURL } from 'node:url'
    const { mergedPage } = await import(pathToFileURL(process.env.SWARM_SERVER_MJS).href)
    let p = await mergedPage(null), n = 0
    console.log(JSON.stringify(p))
    while (p && !p.done && n++ < 20) { p = await mergedPage(p.next); console.log(JSON.stringify(p)) }
    process.exit(0)"
}

echo "--- the newest page: whole days, newest first, past today, with the all-time count ---"
out=$(walk)
first=$(printf '%s\n' "$out" | head -1)
want "the heading's count is every merge into the trunk"   "$ALL" "$(jq '.total' <<<"$first")"
want "a page reaches back until it holds 100 rows: two whole days" "120" "$(jq '.items | length' <<<"$first")"
want "newest first"                                         "true" "$(jq '[.items[].mergedAt] | . == (sort | reverse)' <<<"$first")"
DAYAGO=$(node -e 'console.log(new Date(Date.now() - 86400e3).toISOString())')
want "not cut at 24 hours: rows older than a day are on it" "true" "$(jq --arg y "$DAYAGO" '[.items[] | select(.mergedAt < $y)] | length > 0' <<<"$first")"
want "the cursor is the day before the last day it holds"   "$(node -e 'const d = new Date(); d.setDate(d.getDate() - 2); console.log(`${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`)')" "$(jq -r '.next' <<<"$first")"
want "and it is not the end"                                "false" "$(jq '.done' <<<"$first")"
want "a merge into another branch is not on it"             "0" "$(jq '[.items[] | select(.title | test("main"))] | length' <<<"$first")"

echo "--- paging back reaches the very first merge, every merge once ---"
all=$(printf '%s\n' "$out" | jq -s '[.[].items[]]')
want "every merge into the trunk, across the pages"         "$ALL" "$(jq 'length' <<<"$all")"
want "none twice"                                           "$ALL" "$(jq '[.[].number] | unique | length' <<<"$all")"
want "the last page says it is the end"                     "true null" "$(printf '%s\n' "$out" | tail -1 | jq -r '"\(.done) \(.next)"')"
want "the day past one search page is read whole"           "130" "$(jq --arg d "$(node -e 'const d = new Date(); d.setDate(d.getDate() - 6); d.setHours(12); console.log(d.toISOString().slice(0, 10))')" '[.[] | select(.mergedAt | startswith($d))] | length' <<<"$all")"
want_in "by asking for its second page"                     'page=2' "$(cat "$GH_LOG")"
want "the merges past the 45 quiet days are reached"        "3" "$(printf '%s\n' "$out" | tail -2 | jq -s '[.[].items[]] | length')"
want "the titles are plain"                                 "0" "$(jq '[.[] | select(.title | test("^feat"))] | length' <<<"$all")"

echo "--- a past day is read once and kept; today is read again ---"
: > "$GH_LOG"
walk >/dev/null
want "a second walk asks for no past day again"             "0" "$(grep -c "merged:$(node -e 'const d = new Date(); d.setDate(d.getDate() - 3); d.setHours(0,0,0,0); console.log(d.toISOString().replace(/\.\d{3}Z$/, "Z"))')\.\." "$GH_LOG")"
SWARM_MERGED_TODAY_MS=30000 walk >/dev/null

echo "--- the request answers from what is kept, and reads behind it ---"
rm -f "$SWARM_MERGED_FILE"; : > "$GH_LOG"
ans=$(node --input-type=module -e "
  import { pathToFileURL } from 'node:url'
  const { mergedAnswer } = await import(pathToFileURL('$LV/server.mjs').href)
  const a = mergedAnswer(null)
  await new Promise((r) => setTimeout(r, 200))
  const b = mergedAnswer(null)
  console.log(JSON.stringify({ a: a.pending === true, b: b.items ? b.items.length : -1 })); process.exit(0)")
want "first asked: pending, then the page"                  '{"a":true,"b":120}' "$ans"
printf '%s\n' "$(( $(date +%s) + 600 ))" > "$STATE/swarm/gh-backoff.search"
: > "$GH_LOG"; rm -f "$SWARM_MERGED_FILE"
held=$(SWARM_GH_BACKOFF="$STATE/swarm/gh-backoff" node --input-type=module -e "
  import { pathToFileURL } from 'node:url'
  const { mergedAnswer } = await import(pathToFileURL('$LV/server.mjs').href)
  mergedAnswer(null); await new Promise((r) => setTimeout(r, 200))
  console.log(JSON.stringify(mergedAnswer(null))); process.exit(0)")
want "while the search backoff holds: held, no call"        "true true 0" "$(jq -r '"\(.pending) \(.held)"' <<<"$held") $(wc -l < "$GH_LOG" | tr -d ' ')"
rm -f "$STATE/swarm/gh-backoff.search"

echo "--- the page's endpoint: /api/merged and ?before=<day> ---"
PORT=$(node -e 'const s = require("net").createServer().listen(0, () => { console.log(s.address().port); s.close() })')
SWARM_PORT=$PORT node "$LV/server.mjs" >"$FIX/server.log" 2>&1 & SRV=$!
# The fixture's curl is a recorder: the page is asked with node's own fetch.
get() { node -e '
  const u = process.argv[1], wait = (ms) => new Promise((r) => setTimeout(r, ms))
  ;(async () => { let j = null
    for (let i = 0; i < 60; i++) { try { j = await (await fetch(u)).json(); if (!j.pending) break } catch {} ; await wait(200) }
    console.log(JSON.stringify(j)) })()' "$1"; }
p1=$(get "http://127.0.0.1:$PORT/api/merged")
want "the newest page over HTTP"                            "120 $ALL" "$(jq -r '"\(.items | length) \(.total)"' <<<"$p1")"
p2=$(get "http://127.0.0.1:$PORT/api/merged?before=$(jq -r .next <<<"$p1")")
want "the next page over HTTP picks up where it stopped"    "true" "$(jq --argjson a "$p1" '(.items | length) > 0 and (.items[0].mergedAt < ($a.items | last.mergedAt))' <<<"$p2")"
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null

echo "--- the page groups the rows by day: Today, Yesterday, then the date ---"
page_js() { # <page dir> <js printing the answer>
  PAGE="$1/index.html" node -e '
    const fs = require("fs"), vm = require("vm")
    const html = fs.readFileSync(process.env.PAGE, "utf8")
    const js = html.slice(html.indexOf("<script>") + 8, html.lastIndexOf("</script>"))
    const el = () => ({ textContent: "", innerHTML: "", hidden: false })
    const ctx = { document: { getElementById: el }, fetch: () => new Promise(() => {}), setInterval: () => 0, console }
    vm.createContext(ctx); vm.runInContext(js + "\n;repo = \"acme/widgets\";" + process.argv[1], ctx)' "$2" 2>&1
}
g=$(page_js "$LV" "
  const now = new Date(2026, 11, 6, 15, 0)
  const at = (d, h) => new Date(2026, 11, d, h, 5).toISOString()
  const rows = [{ number: 1, title: 'Old', mergedAt: at(3, 9) }, { number: 2, title: 'Late yesterday', mergedAt: at(5, 23) },
    { number: 3, title: 'Early today', mergedAt: at(6, 1) }, { number: 4, title: 'Now', mergedAt: at(6, 14) }, { number: 5, title: 'Early yesterday', mergedAt: at(5, 2) }]
  console.log(mergedGroups(rows, now).map((g) => g.label + ':' + g.rows.map((r) => r.number).join(',')).join(' | '))
  console.log(mergedList(rows, now).replace(/\s+/g, ' '))")
want "days newest first, rows newest first in each"         "Today:4,3 | Yesterday:2,5 | Thu 3 Dec:1" "$(head -1 <<<"$g")"
want_in "a heading per day with its count"                  '<h3 class="mday">Today <span>· 2</span></h3>.*<h3 class="mday">Yesterday <span>· 2</span></h3>.*<h3 class="mday">Thu 3 Dec <span>· 1</span></h3>' "$(tail -1 <<<"$g")"
want_in "each row: title, link, time"                       'data-key="pr-4"[^>]*><div class="main"><div class="title">Now</div> <div class="sub"><a href="[^"]*pull/4"[^>]*>PR #4</a></div></div><span class="when">14:05</span>' "$(tail -1 <<<"$g")"
y=$(page_js "$LV" "console.log(dayLabel('2025-12-24', new Date(2026, 11, 6)))")
want "a day from another year carries its year"             "Wed 24 Dec 2025" "$y"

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
rm -f "$SWARM_MERGED_FILE"
plant server.mjs "    if (j.items.length && rows.size < j.total && n < 10) return page(n + 1)" ""
got=$(walk "$P" | jq -s '[.[].items[]] | length')
[ "$got" != "$ALL" ] && ok "planted: one search page a day → $got of $ALL → red" || bad "planted: a day's later pages dropped and the test cannot see it"
rm -f "$SWARM_MERGED_FILE"
plant server.mjs "  items.sort((a, b) => String(b.mergedAt).localeCompare(String(a.mergedAt)))" ""
got=$(walk "$P" | head -1 | jq '[.items[].mergedAt] | . == (sort | reverse)')
[ "$got" = "false" ] && ok "planted: no sort → best-match order → red" || bad "planted: the sort dropped and the test cannot see it"
rm -f "$SWARM_MERGED_FILE"
plant server.mjs "    day = prevDay(day); scanned++
  }
  items.sort" "    break
  }
  items.sort"
got=$(walk "$P" 2>/dev/null | head -1 | jq '.items | length')
[ "$got" != "120" ] && ok "planted: a page of today only → $got rows → red" || bad "planted: the page stops at today and the test cannot see it"
plant index.html "    if (!by.has(key)) by.set(key" "    if (false) by.set(key"
one='console.log(mergedGroups([{ number: 1, mergedAt: new Date().toISOString() }]).length)'
[ "$(page_js "$P" "$one" | grep -c '^1$')" = 0 ] \
  && ok "planted: no day groups → red" || bad "planted: the day groups dropped and the test cannot see it"

suite_end "$FAILED"
