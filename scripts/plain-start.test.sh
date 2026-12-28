#!/usr/bin/env bash
# plain-start.sh with a stand-in builder: what it starts, what it leaves, what it picks up.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/plain-start-XXXXXX"); on_exit_keep_status 'pkill -f "$SB/kit/scripts/plain-build.sh" 2>/dev/null; rm -rf "$SB"'
fail=0
is() { if [ "$2" = "$3" ]; then echo "  ok   — $1"; else echo "  FAIL — $1: wanted '$3', got '$2'"; fail=$((fail + 1)); fi; }
for v in $(env | grep -oE '^(GIT|HARNESS|CLAIM|DRIVER|SWARM|PLAIN)_[A-Z_]*'); do unset "$v"; done; unset KIT_ROOT
mkdir -p "$SB/kit" "$SB/bin" "$SB/state/plain"; cp -R "$HERE" "$SB/kit/scripts"; git init -q "$SB/main"
printf '#!/usr/bin/env bash\necho $$ > "%s/state/plain/$1/pid"; echo "$1" >> "%s/began"; sleep 20\n' "$SB" "$SB" > "$SB/kit/scripts/plain-build.sh"
cat > "$SB/bin/gh" <<GH
#!/usr/bin/env bash
q=""; prev=""; for a in "\$@"; do [ "\$prev" = -q ] && q="\$a"; prev="\$a"; done
jq -r "\$q" "$SB/tickets"
GH
printf '#!/bin/sh\nexit 0\n' > "$SB/bin/osascript"; chmod +x "$SB/bin/gh" "$SB/bin/osascript"
cat > "$SB/config" <<JSON
{ "repo":"acme/widgets","integrationBranch":"main","branchPrefix":"tkt-","stateDir":"$SB/state","sisterRepos":[],
  "labels":{"drafting":"st:drafting","ready":"st:ready","claimed":"st:claimed","inReview":"st:review","gated":"st:gated","partial":"st:partial",
   "blocked":"st:blocked","parked":"st:parked","externalBlocked":"st:ext","needsHuman":"st:human","pmDecision":"st:pmd","pmTrack":"st:pmt","hold":"hold:human","decision":["st:pmt"]}}
JSON
run() { rm -f "$SB/began"; ( cd "$SB/main" && PATH="$SB/bin:$PATH" PLAIN_FREE_GB="${FREE:-100}" HARNESS_MAIN_REPO="$SB/main" HARNESS_CFG_PATH="$SB/config" bash "$SB/kit/scripts/plain-start.sh" new "$1" ) > "$SB/out" 2>&1; sleep 1; }
began() { sort "$SB/began" 2>/dev/null | tr '\n' ' '; }
rec() { mkdir -p "$SB/state/plain/$1"; [ -z "$2" ] || echo "$2" > "$SB/state/plain/$1/phase"; echo /x > "$SB/state/plain/$1/wt"; }

echo '[{"number":5,"labels":[{"name":"P1"}]},{"number":9,"labels":[{"name":"P0"}]},{"number":3,"labels":[]}]' > "$SB/tickets"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/swept"; echo cleaned\n' "$SB" > "$SB/kit/scripts/sweep-orphan-worktrees.sh"
swept() { sleep 1; wc -l < "$SB/swept" 2>/dev/null | tr -d ' '; }
touch "$SB/state/plain/pause"; run 5; is "the first pass clears space, for real, even when paused" "$(swept) $(cat "$SB/swept")" "1 --apply"
run 5; is "the next pass does not clear again" "$(swept)" 1
touch -t "$(date -v-4H +%Y%m%d%H%M 2>/dev/null || date -d '4 hours ago' +%Y%m%d%H%M)" "$SB/state/plain/cleared"
run 5; is "four hours later with room to spare it still waits" "$(swept)" 1
FREE=29 run 5; is "four hours later on a filling disk it clears again" "$(swept)" 2
touch "$SB/state/plain/pause"; run 5; is "paused starts nothing" "$(began)" ""; rm "$SB/state/plain/pause"
FREE=29 run 5; is "a nearly full disk starts nothing" "$(began)" ""
echo 3 > "$SB/state/plain/only.txt"; run 5; is "a ready ticket off the approved list is not started" "$(began)" "3 "
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; rm -rf "$SB/state/plain/"*
: > "$SB/state/plain/only.txt"; run 5; is "an empty list approves nothing" "$(began)" ""; rm "$SB/state/plain/only.txt"
echo '5 9' > "$SB/state/plain/groups.txt"; run 5; is "a ticket built with another is not started on its own" "$(began)" "3 5 "
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; rm -rf "$SB/state/plain/"*
run 2; is "urgent first, never more than asked for" "$(began)" "5 9 "
run 2; is "a running build is not started twice" "$(began)" ""
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; rm -rf "$SB/state/plain/"*
rec 32 check; bash "$SB/kit/scripts/plain-build.sh" 32 & sleep 1; echo > "$SB/state/plain/32/waiting"
echo '40 32' > "$SB/state/plain/onto.txt"; printf '3\n40\n9\n5\n' > "$SB/state/plain/only.txt"
run 2; is "the approved list's order is the build order, a ticket on another build included" "$(began)" "3 40 "
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; echo '[]' > "$SB/tickets"; rm -rf "$SB/state/plain/"*
rec 21 check; rec 22 merged; rec 23 write; echo why > "$SB/state/plain/23/stopped"
run 5; is "a build that died is picked up; a merged one and a stopped one are not" "$(began)" "21 "
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; rm -rf "$SB/state/plain/"*
rec 21 check; rec 211 check; bash "$SB/kit/scripts/plain-build.sh" 211 & sleep 1; cp "$SB/state/plain/211/pid" "$SB/state/plain/21/pid"
run 5; is "another ticket's build that starts with the same digits does not count as this one's" "$(began)" "21 "
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; rm -rf "$SB/state/plain/"*
printf '40 31\n41 32\n42 33\n43 34\n' > "$SB/state/plain/onto.txt"; printf '40\n41\n42\n' > "$SB/state/plain/only.txt"
rec 31 follow; rec 32 write; rec 33 check; rec 34 check; for b in 31 32 34; do echo x > "$SB/state/plain/$b/stopped"; done; rm "$SB/state/plain/31/stopped"; echo x > "$SB/state/plain/33/stopped"
run 5; is "a ticket on a written build starts; one on a build being written or stopped, or not approved, does not" "$(began)" "31 40 "
pkill -f "$SB/kit/scripts/plain-build.sh"; sleep 1; rm -rf "$SB/state/plain/"*
echo '[{"number":52,"labels":[]},{"number":53,"labels":[]}]' > "$SB/tickets"
for b in 50 51; do rec $b follow; bash "$SB/kit/scripts/plain-build.sh" $b & done; sleep 1; : > "$SB/began"; echo > "$SB/state/plain/50/waiting"
run 2; is "a build that only waits on GitHub gives its place to one more, and a working one keeps its own" "$(began)" "52 "
suite_end "$fail"
