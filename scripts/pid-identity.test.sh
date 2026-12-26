#!/usr/bin/env bash
# pid-identity.test.sh — a recorded pid is the recorded process only while that
# process started by the time the record was made. macOS reuses pids, and on
# 2026-10-30 a run closed 18 days earlier held a build place because its pid had
# become siriactionsd: `kill -0` said yes. Here a stand-in `sleep` started now plays
# the stranger behind an old record. A lock's pid file and a build's record must both
# count it dead, and still count a real live process as live.
# KIT=<a kit checkout> runs the cases against that kit's code.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Za-z_]*\)=.*/\1/p'); do unset "$v"; done
unset KIT_ROOT HARNESS_KIT_ROOT
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../swarm/tests/fixture.sh"
swarm_fixture
KIT="${KIT:-$(cd "$HERE/.." && pwd)}"
SLEEPERS=""
on_exit_keep_status 'fix_stop_builds; for p in $SLEEPERS; do kill "$p" 2>/dev/null; done; rm -rf "$FIX"'

sleeper() { sleep 300 & LAST=$!; SLEEPERS="$SLEEPERS $LAST"; disown "$LAST" 2>/dev/null; }
in_kit() { # <bash snippet> — run with the kit's swarm-env and worktree-lib sourced
  bash -c '. "$1/swarm/swarm-env.sh" >/dev/null 2>&1 || exit 9; . "$1/scripts/worktree-lib.sh" || exit 9; eval "$2"' _ "$KIT" "$1"
}
sleeper; GHOST=$LAST          # started now, named by a file from January
sleeper; REAL=$LAST           # started now, named by a file written now
sleep 1

echo "--- the guard's own premise: kill -0 answers for the stranger ---"
want "kill -0 says the ghost's pid answers" "yes" "$(kill -0 "$GHOST" 2>/dev/null && echo yes || echo no)"

echo "--- pid files: a lock holder's pid is checked against when it was written ---"
printf '%s\n' "$GHOST" > "$FIX/old.pid"; touch -t 202601010000 "$FIX/old.pid"
printf '%s\n' "$REAL" > "$FIX/new.pid"
pf() { in_kit "pid_file_alive '$1'" && echo live || echo dead; }
want "a pid file from January naming a process started now is dead" dead "$(pf "$FIX/old.pid")"
want "a pid file written after its process started is live"         live "$(pf "$FIX/new.pid")"

echo "--- a build's record: its pid must still be that ticket's build ---"
fix_building 902; fix_ended 901 write; printf '%s' "$GHOST" > "$STATE/plain/901/pid"
fix_ended 903 write; cp "$STATE/plain/902/pid" "$STATE/plain/903/pid"
mkdir -p "$FIX/wt-901" "$FIX/wt-902" "$FIX/wt-903"
sleep 1
live() { in_kit "swarm_ticket_live $1" && echo live || echo dead; }
want "a record whose pid is now a stranger is dead"        dead "$(live 901)"
want "a record whose pid is another ticket's build is dead" dead "$(live 903)"
want "a real build is live"                                live "$(live 902)"

echo "--- wt_run_holder: what the cleaners keep ---"
holder() { in_kit "wt_run_holder \"\$(wt_real '$FIX/wt-$1')\"" || echo none; }
want "the ghost's tree is not held"   "none" "$(holder 901)"
want_not_in "the real build's tree is held" '^none$' "$(holder 902)"
mkdir -p "$STATE/plain" "$FIX/wt-903/scripts"; printf '# %s/x.sh\nbash %s/scripts/scan.sh\n' "$FIX/wt-901" "$FIX/wt-903" > "$STATE/plain/checks.txt"
want "a tree every build runs a check from is held" "every build runs a check from it" "$(holder 903)"
want "a tree only a comment names is not" "none" "$(holder 901)"

suite_end "$FAILED"
