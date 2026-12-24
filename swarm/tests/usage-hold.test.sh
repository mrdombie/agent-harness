#!/usr/bin/env bash
# usage-hold.test.sh — a window that hit the plan's limit holds the background jobs until
# its reset (hooks/usage-limit.sh writes the file), and a hold another account hit, or one
# whose reset has passed, holds nothing.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Za-z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX"'
FAILED=0
KIT="$HERE/../.."
F="$STATE/usage-hold"
SOON=$(( $(date +%s) + 7200 ))

hold() { bash -c '. "$1/swarm/swarm-env.sh" >/dev/null || exit 9; swarm_usage_hold' _ "${1:-$KIT}" 2>"$FIX/err"; }

echo "--- no file, or one that is not a hold, holds nothing ---"
rm -f "$F"; if u=$(hold); then bad "no file held: $u"; else ok "no file holds nothing"; fi
printf 'soon\thit your limit\n' > "$F"
if u=$(hold); then bad "a hold with no time held: $u"; else ok "a hold with no time holds nothing"; fi

echo "--- a window's hold stands until its reset ---"
printf '%s\tYou have hit your session limit\n' "$SOON" > "$F"
u=$(hold) && ok "it holds" || bad "a future reset held nothing"
want_in "and says until when" '^20[0-9]{2}-.*recorded by a window' "$u"
if u=$(SWARM_NOW=$(( SOON + 1 )) hold); then bad "past its reset it still held: $u"; else ok "past its reset it holds nothing"; fi

echo "--- the limit is the account's ---"
printf '%s\tYou have hit your weekly limit\tacct-1\t\n' "$SOON" > "$F"
u=$(SWARM_ACCOUNT=acct-1 hold) && ok "the account that hit it is held" || bad "the account that hit it was not held"
if u=$(SWARM_ACCOUNT=acct-2 hold); then bad "another account's wall held: $u"; else ok "another account's wall holds nothing"; fi
want_in "it says so" "written under account acct-1 and this machine is now on acct-2" "$(cat "$FIX/err")"
want "and the hold is moved aside, once" "no 1" \
  "$([ -f "$F" ] && echo yes || echo no) $(ls "$STATE"/logs/usage-hold.stale-acct-1-* 2>/dev/null | wc -l | tr -d ' ')"

echo "--- plant: the reset ignored, and a past wall holds ---"
P="$FIX/kit"; mkdir -p "$P"; cp -R "$KIT/swarm" "$KIT/scripts" "$P/"
python3 - "$P/swarm/swarm-env.sh" <<'PY' || bad "plant did not land"
import sys
p = sys.argv[1]; s = open(p).read()
a = '  [ "$e" -gt "$(swarm_now)" ] || return 1\n'
if s.count(a) != 1: sys.exit(1)
open(p, "w").write(s.replace(a, ""))
PY
printf '%s\tYou have hit your session limit\n' "$SOON" > "$F"
if u=$(SWARM_NOW=$(( SOON + 1 )) hold "$P"); then ok "planted: the reset ignored → a past wall holds → red"
else bad "planted: the reset ignored and the test cannot see it"; fi

suite_end "$FAILED"
