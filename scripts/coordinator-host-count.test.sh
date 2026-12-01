#!/usr/bin/env bash
# coordinator-host-count.test.sh — the heavy jobs on this host that no tracked run owns,
# each counted once at its top-most process.
#
# On 2026-11-05 the live line said 4 runs while ~9 heavy jobs ran: build-ticket drivers,
# `claude -p --name fix|build` sessions and the develop-hook-red lint sweep, none of them
# a run the coordinator still tracked. host_heavy_untracked reads one ps snapshot.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
# Nor the operator's swarm: a tick run from a live session would read its real state dir.
for v in $(env | sed -nE 's/^((SWARM|COORDINATOR|COORD|HARNESS|CLAIM|DRIVER)_[A-Z_]*)=.*/\1/p'); do unset "$v"; done
unset RUNS_DIR STATE_DIR KIT_ROOT MAIN_REPO REPO_ROOT REPO_SLUG CL PR_RED_REQ_FILE
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'

# untracked [tracked pid…] — host_heavy_untracked as the coordinator sources it.
untracked() { ( . "$HERE/coordinator-env.sh" >/dev/null 2>&1 || exit 9; host_heavy_untracked "$@" ); }

echo "--- the fixture's host is empty: no suite sees the developer's real builds ---"
want "nothing on the fixture's host" "" "$(untracked)"

cat > "$FIX/ps.txt" <<'PS'
    1     0 /sbin/launchd
  501     1 bash /kit/driver/build-ticket 18295
  502   501 bash /kit/driver/build-ticket 18295 --step build
  503   501 claude -p --output-format stream-json --verbose --name build --permission-mode auto --add-dir /wt/sh-18295
  610     1 claude -p --output-format stream-json --verbose --name fix --permission-mode auto --add-dir /wt/sh-18178
  620     1 node /usr/lib/node_modules/.bin/claude -p --name fix --add-dir /wt/sh-1
  621     1 node /app/server.js -p --name fix --add-dir /wt/sh-2
  700     1 bash /kit/scripts/develop-hook-red.sh sweep
  701   700 npm run lint:all
  800     1 claude -p --output-format json --max-turns 4
  900     1 grep build-ticket
  901     1 vim /kit/driver/build-ticket
  902     1 claude -p --output-format json --name judge-frozen_claim-18295 --permission-mode auto
PS
printf '#!/usr/bin/env bash\ncat "%s"\n' "$FIX/ps.txt" > "$BIN/host-ps"; chmod +x "$BIN/host-ps"
export COORDINATOR_HOST_PS="$BIN/host-ps"
# The kit these listings' builds run from is the installed one, unless a case says otherwise.
export COORDINATOR_KIT_HOMES=/kit

echo "--- nothing tracked: each heavy unit once, at its top-most process; a coordinator judge is not one ---"
want "a build driver, a fix session, one under node, the lint sweep" \
  "$(printf '501\tbuild\t18295\n610\tfix\tsh-18178\n620\tfix\tsh-1\n700\thook-sweep\t-')" "$(untracked)"

echo "--- a tracked run's whole tree is the coordinator's own count ---"
want "only the fix sessions and the lint sweep" \
  "$(printf '610\tfix\tsh-18178\n620\tfix\tsh-1\n700\thook-sweep\t-')" "$(untracked 501)"

echo "--- a tracked ancestor drops its descendants too ---"
want "the sweep's tree tracked at its root" \
  "$(printf '501\tbuild\t18295\n610\tfix\tsh-18178\n620\tfix\tsh-1')" "$(untracked 700 1234)"

echo "--- only the installed kit's build or sweep holds a place: a suite's own is named, not counted ---"
# 2026-11-30: a suite's build-ticket <fixture number> read as a build holding a place
# ("6 live, cap 6 — no slot"), and a first-in-queue fix did not start, three times in a night.
cat > "$FIX/ps.txt" <<'PS'
    1     0 /sbin/launchd
  100     1 bash /home/u/.claude/plugins/cache/shop/kit/0.7.2/driver/build-ticket 4001
  110     1 /bin/bash /home/u/.claude/plugins/cache/shop/kit/0.7.2/scripts/spawn-claim.sh 4002
  111   110 bash /home/u/.claude/plugins/cache/shop/kit/0.7.2/driver/build-ticket 4002
  120     1 bash /home/u/.claude/plugins/cache/shop/kit/0.7.2/driver/build-ticket 4003 --brief /state/runs/claim-4003.brief
  130     1 /bin/bash /home/u/.claude/plugins/cache/shop/kit/0.7.1/driver/build-ticket 4004
  140     1 bash driver/build-ticket 4005
  141     1 ./driver/build-ticket 4006
  200     1 bash /home/u/code/kit-clone/driver/build-ticket 110
  201   200 bash /home/u/code/kit-clone/driver/build-ticket 110 --step build
  210     1 bash /tmp/tmp.Zk3/kit/driver/build-ticket 301
  211   210 claude -p --name build --add-dir /tmp/tmp.Zk3/wt/sh-301
  220     1 bash /home/u/.claude/plugins/cache/shop/kit-other/0.7.2/driver/build-ticket 202
  230     1 bash /home/u/code/other-clone/driver/build-ticket 806
  300     1 bash /home/u/.claude/plugins/cache/shop/kit/0.7.2/scripts/develop-hook-red.sh sweep abc1234
  310     1 bash /home/u/code/kit-clone/scripts/develop-hook-red.sh sweep abc1234
  311   310 npm run lint:all
  400     1 claude -p --name fix --add-dir /wt/sh-9
PS
# from_kit <KIT_ROOT> [tracked pid…] — the list as a coordinator running from that kit reads it.
from_kit() { ( . "$HERE/coordinator-env.sh" >/dev/null 2>&1 || exit 9; unset COORDINATOR_KIT_HOMES; KIT_ROOT=$1; shift; host_heavy_untracked "$@" ); }
got=$(from_kit /home/u/.claude/plugins/cache/shop/kit/0.7.2 100)
N=$'\tnot-installed'
want "the tracked build is the coordinator's own count" "" "$(grep -E '^100	' <<<"$got")"
want "a spawned build counts"                           "$(printf '111\tbuild\t4002')" "$(grep -E '^11[01]	' <<<"$got")"
want "a briefed, hand-started build counts"             "$(printf '120\tbuild\t4003')" "$(grep -E '^120	' <<<"$got")"
want "a build on another installed version counts"      "$(printf '130\tbuild\t4004')" "$(grep -E '^130	' <<<"$got")"
want "a build started by a path that cannot be placed counts" \
  "$(printf '140\tbuild\t4005\n141\tbuild\t4006')" "$(grep -E '^14[01]	' <<<"$got")"
want "a build from a development clone is named, not counted, once" \
  "$(printf '200\tbuild\t110%s' "$N")" "$(grep -E '^20[01]	' <<<"$got")"
want "a build from a temp fixture tree is named, not counted; a real session under it still counts" \
  "$(printf '210\tbuild\t301%s\n211\tbuild\tsh-301' "$N")" "$(grep -E '^21[01]	' <<<"$got")"
want "a kit beside the installed one is not the installed one" \
  "$(printf '220\tbuild\t202%s' "$N")" "$(grep -E '^220	' <<<"$got")"
want "the installed kit's sweep counts" "$(printf '300\thook-sweep\t-')" "$(grep -E '^300	' <<<"$got")"
want "a clone's sweep is named, not counted, once" \
  "$(printf '310\thook-sweep\t-%s' "$N")" "$(grep -E '^31[01]	' <<<"$got")"
want "a session is counted as before" "$(printf '400\tfix\tsh-9')" "$(grep -E '^400	' <<<"$got")"
want "no kit home known: everything counts, as before" "0" \
  "$( ( . "$HERE/coordinator-env.sh" >/dev/null 2>&1; COORDINATOR_KIT_HOMES=; KIT_ROOT=; host_heavy_kit_homes() { :; }; host_heavy_untracked ) | grep -c not-installed)"
want "a coordinator run from a clone counts that clone's builds" "$(printf '200\tbuild\t110')" \
  "$(from_kit /home/u/code/kit-clone | grep -E '^200	')"
want "and not a clone beside it" "$(printf '230\tbuild\t806%s' "$N")" "$(from_kit /home/u/code/kit-clone | grep -E '^230	')"

echo "--- the tick: an untracked build on the real host is live and takes a place under the cap ---"
T="$HERE/coordinator-tick.sh"; Q="$HERE/coordinator-queue.sh"
for s in reconcile sweep wtsweep unblock featureclose polish notify claude; do
  printf '#!/usr/bin/env bash\n:\n' > "$BIN/$s"; chmod +x "$BIN/$s"
done
printf '%s\n' 'live_view_watchdog() { :; }' > "$FIX/watchdog-stub.sh"
cat > "$BIN/diskguard" <<'SH'
#!/usr/bin/env bash
case "$1" in tick) printf '500\tdisk: 500 GB free\n' ;; limits) echo "30 50" ;; free) echo 500 ;; esac
SH
chmod +x "$BIN/diskguard"
export COORDINATOR_RECONCILE="$BIN/reconcile" COORDINATOR_SWEEP="$BIN/sweep" COORDINATOR_WORKTREE_SWEEP="$BIN/wtsweep" \
  COORDINATOR_UNBLOCK="$BIN/unblock" COORDINATOR_FEATURE_CLOSE="$BIN/featureclose" COORDINATOR_POLISH_LIST="$BIN/polish" \
  COORDINATOR_CLAUDE="$BIN/claude" COORDINATOR_NOTIFY_CMD="$BIN/notify" COORDINATOR_DISK_GUARD="$BIN/diskguard" \
  COORDINATOR_LIVE_VIEW_WATCHDOG="$FIX/watchdog-stub.sh" COORDINATOR_MACHINE_PARKS=off \
  COORDINATOR_HOUSEKEEPING=inline COORDINATOR_HOUSEKEEPING_EVERY_MIN=0 COORDINATOR_REFRESH=0 \
  COORDINATOR_FREE_GB=500 COORDINATOR_CLAIMS_CMD="cat $FIX/claims.txt" COORDINATOR_FIX_ROUNDS=0 SWARM_FREE_MEM_GB=16
unset COORDINATOR_SHADOW COORDINATOR_START_CPU_IDLE COORDINATOR_MIN_FREE_MEM_GB
: > "$FIX/claims.txt"; printf '[]\n' > "$FIX/gh/prs-all.json"
fix_issue 501 OPEN "status:ready"; bash "$Q" add 501 >/dev/null

# Stand-ins the real ps lists. Each starts detached (its parent is gone), so a heavy
# unit running this suite — a proof under build-ticket — is not their ancestor.
mkdir -p "$FIX/proof-tree/driver" "$FIX/wt/sh-77777" "$FIX/wt/sh-98762"
export COORDINATOR_KIT_HOMES="$FIX/proof-tree"   # the stand-ins' tree plays the installed kit
cat > "$FIX/proof-tree/driver/build-ticket" <<'SH'
#!/usr/bin/env bash
kids=""; trap 'kill $kids 2>/dev/null; exit 0' TERM
if [ -n "${WITH_CLAUDE:-}" ]; then
  (exec -a claude perl -e 'sleep 300' -- -p --name build --add-dir "$WITH_CLAUDE") & kids="$kids $!"
fi
sleep 300 & kids="$kids $!"; wait
SH
STANDIN_PIDS="$FIX/standin.pids"; : > "$STANDIN_PIDS"
detach() { ( "$@" >/dev/null 2>&1 & echo $! >> "$STANDIN_PIDS" ); }
on_exit_keep_status 'kill $(cat "$STANDIN_PIDS" 2>/dev/null) 2>/dev/null; rm -rf "$FIX"'
# The tick reads the real ps cut to the stand-ins' trees: a heavy job that starts or
# ends elsewhere on the host between two ticks does not move the count.
cat > "$BIN/standin-ps" <<SH
#!/usr/bin/env bash
ps -Ao pid=,ppid=,command= | awk -v roots="\$(tr '\\n' ' ' < "$STANDIN_PIDS")" '
  BEGIN { n = split(roots, r, " "); for (i = 1; i <= n; i++) keep[r[i]] = 1 }
  { par[\$1] = \$2; line[\$1] = \$0; order[++rows] = \$1 }
  END { for (i = 1; i <= rows; i++) { a = order[i]
          for (d = 0; d < 64 && a != "" && a != "0"; d++) { if (a in keep) { print line[order[i]]; break }; a = par[a] } } }'
SH
chmod +x "$BIN/standin-ps"
detach bash "$FIX/proof-tree/driver/build-ticket" 98761
detach bash -c 'exec -a claude perl -e "sleep 300" -- -p --name fix --add-dir "$0"' "$FIX/wt/sh-77777"
WITH_CLAUDE="$FIX/wt/sh-98762" detach bash "$FIX/proof-tree/driver/build-ticket" 98762
sleep 0.5

out=$(COORDINATOR_HOST_PS="$BIN/standin-ps" COORDINATOR_CAP=1 bash "$T" 2>&1)
live=$(printf '%s\n' "$out" | grep -E 'live: [0-9]+ run\(s\)' | head -1)
echo "  $live"
n=$(printf '%s' "$live" | sed -nE 's/.*live: ([0-9]+) run\(s\).*/\1/p')
want "the live line counts the three untracked units" "3" "$n"
want_in "it names the hand-run build under untracked" 'untracked:.*(^|[^0-9])98761([^0-9]|$)' "$live"
want_in "it names a fix session with its worktree" 'fix sh-77777' "$live"
want_in "a build-ticket with a claude child is named" '(^|[^0-9])98762([^0-9]|$)' "$live"
want_not_in "and its claude child is not a second unit" 'build sh-98762' "$live"
want_in "the untracked build fills the one place" 'spawn: [0-9]+ live, cap 1 — no slot' "$out"
want_not_in "nothing would start" 'would spawn' "$out"

echo "--- a run the coordinator stopped tracking still holds its place while its process lives ---"
# Its record has .ended (a requeue, a frozen judgement) but its build-ticket has not exited.
standin() { pgrep -f "$FIX/proof-tree/driver/build-ticket $1" | head -1; }
kill "$(standin 98761)" 2>/dev/null; pkill -f "sh-77777" 2>/dev/null; sleep 0.3
p98762=$(standin 98762)
jq -n --argjson p "$p98762" '{run_id:"claim-98762-x", ticket:"98762", pid:$p}' > "$STATE/runs/claim-98762-x.json"
printf '{"run_id":"claim-98762-x","exit_code":"requeued"}\n' > "$STATE/runs/claim-98762-x.ended"
out=$(COORDINATOR_HOST_PS="$BIN/standin-ps" COORDINATOR_CAP=1 bash "$T" 2>&1)
live=$(printf '%s\n' "$out" | grep -E 'live: [0-9]+ run\(s\)' | head -1)
echo "  $live"
want_in "the ended run's live build is named untracked" 'untracked:.*(^|[^0-9])98762([^0-9]|$)' "$live"
want_in "and it fills the one place" 'spawn: [0-9]+ live, cap 1 — no slot' "$out"
n=$(printf '%s' "$live" | sed -nE 's/.*live: ([0-9]+) run\(s\).*/\1/p')
kill "$p98762" 2>/dev/null; sleep 0.3
out=$(COORDINATOR_HOST_PS="$BIN/standin-ps" COORDINATOR_CAP=1 bash "$T" 2>&1)
live=$(printf '%s\n' "$out" | grep -E 'live: [0-9]+ run\(s\)' | head -1)
echo "  $live"
want_not_in "once it exits it is no longer named" '(^|[^0-9])98762([^0-9]|$)' "$live"
want_in "and a slot opens" 'would spawn' "$out"

echo "--- housekeeping's hook sweep is a heavy job while it runs ---"
mkdir -p "$FIX/proof-tree/scripts"
cat > "$FIX/proof-tree/scripts/develop-hook-red.sh" <<'SH'
#!/usr/bin/env bash
kids=""; trap 'kill $kids 2>/dev/null; exit 0' TERM
(exec -a npm perl -e 'sleep 300' -- run lint:all) & kids="$kids $!"
sleep 300 & kids="$kids $!"; wait
SH
detach bash "$FIX/proof-tree/scripts/develop-hook-red.sh" sweep abc1234
sleep 0.5
out=$(COORDINATOR_HOST_PS="$BIN/standin-ps" COORDINATOR_CAP=1 bash "$T" 2>&1)
live=$(printf '%s\n' "$out" | grep -E 'live: [0-9]+ run\(s\)' | head -1)
echo "  $live"
want_in "the live line names the sweep" 'untracked: .*hook-sweep' "$live"
want "its lint:all child is not counted again" "1" \
  "$(printf '%s' "$live" | sed -nE 's/.*live: ([0-9]+) run\(s\).*/\1/p')"
want_in "the sweep fills the last place" 'spawn: [0-9]+ live, cap [0-9]+ — no slot' "$out"
want_not_in "nothing would start" 'would spawn' "$out"

echo "--- the tick: a suite's own builds and sweep are named on the live line and hold no place ---"
kill $(cat "$STANDIN_PIDS" 2>/dev/null) 2>/dev/null; : > "$STANDIN_PIDS"; rm -f "$STATE"/runs/claim-98762-x.*; sleep 0.3
mkdir -p "$FIX/kit-clone/driver" "$FIX/kit-clone/scripts" "$FIX/tmp.fixture/kit/driver"
cp "$FIX/proof-tree/driver/build-ticket" "$FIX/kit-clone/driver/build-ticket"
cp "$FIX/proof-tree/driver/build-ticket" "$FIX/tmp.fixture/kit/driver/build-ticket"
cp "$FIX/proof-tree/scripts/develop-hook-red.sh" "$FIX/kit-clone/scripts/develop-hook-red.sh"
detach bash "$FIX/proof-tree/driver/build-ticket" 98770
detach bash "$FIX/proof-tree/driver/build-ticket" 98771
detach bash "$FIX/kit-clone/driver/build-ticket" 110
detach bash "$FIX/tmp.fixture/kit/driver/build-ticket" 301
detach bash "$FIX/kit-clone/scripts/develop-hook-red.sh" sweep abc1234
sleep 0.5
jq -n --argjson p "$(standin 98770)" '{run_id:"claim-98770-x", ticket:"98770", pid:$p}' > "$STATE/runs/claim-98770-x.json"
out=$(COORDINATOR_HOST_PS="$BIN/standin-ps" COORDINATOR_CAP=2 bash "$T" 2>&1)
live=$(printf '%s\n' "$out" | grep -E 'live: [0-9]+ run\(s\)' | head -1)
echo "  $live"
want "only the tracked build and the installed kit's hand-run one are live" "2" \
  "$(printf '%s' "$live" | sed -nE 's/.*live: ([0-9]+) run\(s\).*/\1/p')"
want_in "the tracked build is named, and the hand-run one under untracked" '\[98770 untracked: 98771 not counted' "$live"
want_in "the clone's and the temp tree's builds are named as not counted" \
  'not counted: 2 test build\(s\) (110, 301|301, 110); 1 test hook sweep\(s\)\]' "$live"
want_in "the two real builds fill the two places" 'spawn: 2 live, cap 2 — no slot' "$out"
out=$(COORDINATOR_HOST_PS="$BIN/standin-ps" COORDINATOR_CAP=3 bash "$T" 2>&1)
want_in "a third place is free: the suite's builds and sweep took none" 'would spawn' "$out"
want_not_in "and no place is refused" 'no slot' "$out"

suite_end "$FAILED"
