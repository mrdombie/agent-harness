#!/usr/bin/env bash
# coordinator-notify.test.sh — the owner channel carries the owner's decisions and
# nothing else: agent work goes to the agent log whatever class a caller passes,
# and an owner line carries its key.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
N="$HERE/coordinator-notify.sh"
C="$STATE/coordinator"
cat > "$BIN/ping" <<'SH'
#!/usr/bin/env bash
echo "$1" >> "$FIX/ping.log"
SH
chmod +x "$BIN/ping"
export COORDINATOR_NOTIFY_CMD="$BIN/ping"
fresh() { rm -rf "$C"; : > "$FIX/ping.log"; }
needs() { cat "$C/needs-you.md" 2>/dev/null; }
agent() { cut -f2,3 "$C/agent-work.log" 2>/dev/null; }

echo "--- agent work is one stamped, keyed line ---"
fresh
bash "$N" --class agent "red:9" "a red PR"
want_in "the line keeps its stamp and key" $'^[0-9T:Z-]+\tred:9\ta red PR$' "$(tail -1 "$C/agent-work.log")"

echo "--- an owner decision reaches the owner, carrying its key ---"
fresh
bash "$N" --class owner "decision:76:ship" "Ship 9 or wait?"
want_in "needs-you has the line and its key" '^- \[ \] .* — Ship 9 or wait\? <!-- key:decision:76:ship -->$' "$(needs)"
want "the owner is pinged"                 "Ship 9 or wait?" "$(cat "$FIX/ping.log")"
want "nothing lands in the agent log"      "" "$(agent)"
bash "$N" --class owner "decision:76:ship" "Ship 9 or wait?"
want "a key is written once"               "1" "$(needs | grep -c .)"
bash "$N" --class=owner "decision:77:scope" "Ship the export without CSV, or wait?"
want_in "a judged decision is the owner's"  'key:decision:77:scope' "$(needs)"
bash "$N" --class owner "decision:78:x" $'two\nlines'
want "a newline cannot split an entry"      "3" "$(needs | grep -c .)"

echo "--- agent work never reaches the owner, whatever the caller says ---"
fresh
bash "$N" --class owner "red-pr:41:abc" "PR #41 is red only on the layout spec, needs the spec fixed"
want "a red PR filed as owner is not the owner's" "" "$(needs)"
want "and pings nobody"                    "" "$(cat "$FIX/ping.log")"
want_in "it is agent work, logged"         $'^red-pr:41:abc\tPR #41 is red only' "$(agent)"
bash "$N" --class owner "frozen:claim-9-x:123" "run claim-9-x is stuck"
bash "$N" --class owner "red-develop:2026-10-15" "develop is red"
bash "$N" "lane-hold:12:abc" "PR #12 needs sign-off again"
want "stuck agents, a red develop, a re-hold: none is the owner's" "" "$(needs)"
want "all three are logged"                "3" "$(grep -cvE '^red-pr' <<<"$(agent)")"
bash "$N" "decision:79:x" "no class given"
want "no class means agent, even for a decision key" "" "$(needs)"
bash "$N" --class boss "decision:1:x" "x" 2>/dev/null
want "an unknown class is refused"         "2" "$?"

suite_end "$FAILED"
