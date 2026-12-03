#!/usr/bin/env bash
# coord-lock.test.sh — a lock with no holder whose age cannot be read was just let go by
# its last holder and made again by another writer: it is busy, never taken over. A
# holder-less lock whose real age is over 60 s was left by a writer that died, and is.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
PLANTED="$HERE/.coord-env-planted.$$.sh"
swarm_fixture; on_exit_keep_status 'rm -rf "$FIX" "$PLANTED"'
export PATH="$BIN:$PATH"

# just_let_go <env file> — prints rc|why|dir|pid for coord_lock on a fresh pid-less lock
# while stat reads nothing, as when the earlier holder's dir was gone at the stat.
just_let_go() {
  local lock="$FIX/just.lock"
  rm -rf "$lock"; mkdir "$lock"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/stat"; chmod +x "$BIN/stat"
  ( . "$1" >/dev/null 2>&1 || exit 9
    coord_lock "$lock" "queue writer"; rc=$?
    printf '%s|%s|%s|%s\n' "$rc" "${COORD_LOCK_WHY:+why}" \
      "$([ -d "$lock" ] && echo dir)" "$([ -e "$lock/pid" ] && echo pid)" )
  rm -f "$BIN/stat"
}

echo "--- a holder-less lock whose age cannot be read is busy, not taken ---"
want "refused with a reason, the lock left as the other writer made it" \
  "1|why|dir|" "$(just_let_go "$HERE/coordinator-env.sh")"

echo "--- a holder-less lock over 60 s old was left by a dead writer and is taken ---"
dead="$FIX/dead.lock"; mkdir "$dead"; touch -t 202001010000 "$dead"
got=$( . "$HERE/coordinator-env.sh" >/dev/null 2>&1 || exit 9
       coord_lock "$dead" "queue writer"; echo "$?|$(cat "$dead/pid" 2>/dev/null)|$$" )
want "taken, and the pid is this shell's" "0|${got##*|}|${got##*|}" "$got"

# 2026-12-03: a queue add said it had queued #506 and the queue did not hold it. A waiter read
# the old holder's pid, the old holder went, another writer took the lock, and the waiter
# cleared that writer's lock as the old one's: two writers at once, one write lost.
sleep 60 & LIVE=$!
changed_hands() { # <env file> <old holder: dead|live> — the lock changes hands mid-read; rc|who holds it after
  ( . "$1" >/dev/null 2>&1 || exit 9
    lock="$FIX/hands.lock"; rm -rf "$lock" "$lock.reaping"; mkdir "$lock"; swapped=""
    if [ "$2" = live ]; then old=$$; else sleep 0 & old=$!; wait "$old"; fi
    swap() {
      [ -z "$swapped" ] || return 0
      swapped=1; rm -rf "$lock"; mkdir "$lock"
      LC_ALL=C TZ=UTC ps -o lstart= -p "$LIVE" | tr -s ' ' | sed 's/^ *//;s/ *$//' > "$lock/started"; echo "$LIVE" > "$lock/pid"
    }
    coord_started_of "$old" > "$lock/started"; echo "$old" > "$lock/pid"
    # The swap lands on the first look at the old holder, after its pid was read.
    kill() { swap; builtin kill "$@"; }
    rc=0; coord_lock "$lock" "queue writer" || rc=$?
    h=$(cat "$lock/pid" 2>/dev/null); [ "$h" != "$LIVE" ] || h=new-writer
    printf '%s|%s|%s\n' "$rc" "$h" "$([ -e "$lock.reaping" ] && echo reaping)" )
}
echo "--- a lock that changed hands while it was being read is the new writer's ---"
want "the old holder was dead: refused, the new writer keeps it" "1|new-writer|" "$(changed_hands "$HERE/coordinator-env.sh" dead)"
want "the old holder is alive: refused, the new writer keeps it"  "1|new-writer|" "$(changed_hands "$HERE/coordinator-env.sh" live)"

echo "--- a dead holder's lock is still taken over, by one taker ---"
gone="$FIX/gone.lock"; mkdir "$gone"; sleep 0 & g=$!; wait "$g"; echo "then" > "$gone/started"; echo "$g" > "$gone/pid"
got=$( . "$HERE/coordinator-env.sh" >/dev/null 2>&1 || exit 9
       coord_lock "$gone" "queue writer"; echo "$?|$(cat "$gone/pid" 2>/dev/null)|$$|$([ -e "$gone.reaping" ] && echo reaping)" )
want "taken, and nothing left behind" "0|$$|$$|" "$got"
mkdir -p "$FIX/two.lock" "$FIX/two.lock.reaping"; echo "$g" > "$FIX/two.lock/pid"; echo "then" > "$FIX/two.lock/started"
got=$( . "$HERE/coordinator-env.sh" >/dev/null 2>&1 || exit 9
       coord_lock "$FIX/two.lock" "queue writer"; echo "$?|$(cat "$FIX/two.lock/pid" 2>/dev/null)" )
want "refused while another taker is clearing it" "1|$g" "$got"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null

echo "--- plant: the guard removed, the first case fails ---"
# The age is read twice, when the lock is judged and again as it is cleared: both guards go.
sed -e '/just let the lock go/d' -e "s/in ''|0) ;; /in /" "$HERE/coordinator-env.sh" > "$PLANTED"
if cmp -s "$PLANTED" "$HERE/coordinator-env.sh"; then
  bad "planted (guard line not found): the plant changed nothing"
else
  p=$(just_let_go "$PLANTED")
  if [ "$p" != "1|why|dir|" ]; then ok "planted (guard removed): the case now fails ($p)"
  else bad "planted (guard removed): the case still passes"; fi
fi

suite_end "$FAILED"
