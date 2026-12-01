#!/usr/bin/env bash
# keeper-left.test.sh — nothing a keeper resume starts outlives it. A turn that leaves
# a loop behind has it ended when the turn ends; what an earlier resume of the same
# session left is ended before the next one starts, and the log gives the count; another
# session's processes and a stranger that took a recorded pid are left alone; and the
# keeper being stopped mid-turn ends the turn with it. Each rule removed turns its case red.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
swarm_fixture
# Every process a case starts writes its pid under $PIDS; all of them are ended on any exit.
PIDS="$FIX/pids"; mkdir -p "$PIDS"; export PIDS
mop() { local f p; for f in "$PIDS"/*; do [ -f "$f" ] || continue; p=$(cat "$f" 2>/dev/null); case "$p" in ''|*[!0-9]*) ;; *) kill -KILL "$p" 2>/dev/null ;; esac; rm -f "$f"; done; }
on_exit_keep_status 'mop; rm -rf "$FIX"'

ID=11111111-2222-3333-4444-555555555555
OTHER=99999999-8888-7777-6666-555555555555
WORK="$FIX/work"; mkdir -p "$WORK"
export KEEPER_PROJECTS_DIR="$FIX/projects" KEEPER_SESSIONS_DIR="$FIX/sessions"
export KEEPER_CLAUDE="$BIN/claude" KEEPER_PS_FILE="$FIX/ps.txt" SWARM_USAGE_HOLD_FILE="$FIX/usage-hold" KEEPER_WATCH_SEC=1
mkdir -p "$KEEPER_SESSIONS_DIR" "$KEEPER_PROJECTS_DIR/$(printf '%s' "$WORK" | sed 's/[^A-Za-z0-9]/-/g')"
TR="$KEEPER_PROJECTS_DIR/$(printf '%s' "$WORK" | sed 's/[^A-Za-z0-9]/-/g')/$ID.jsonl"
CALLS="$FIX/claude-calls"; export CALLS
KDIR="$STATE/coordinator"; KLOG="$KDIR/keeper.log"
STALE=$(( $(date +%s) + 3 * 3600 ))

# The stub starts commands the way a headless session was seen to (2.1.332, macOS): each
# shell through $CLAUDE_CODE_SHELL_PREFIX when that is set, else straight through a shell,
# in a session and process group of its own; a server it starts stays in the turn's group.
cat > "$BIN/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
echo $$ > "$PIDS/turn"
[ -z "${LEFTOVER:-}" ] || { kill -0 "$LEFTOVER" 2>/dev/null && echo alive || echo gone; } > "$PIDS/../leftover-at-start"
shell() {
  if [ -n "${CLAUDE_CODE_SHELL_PREFIX:-}" ]; then set -- "$CLAUDE_CODE_SHELL_PREFIX" "$1"; else set -- /bin/bash -c "$1"; fi
  perl -e 'use POSIX qw(setsid); setsid(); exec @ARGV or exit 127' "$@" < /dev/null > /dev/null 2>&1 &
}
if [ -n "${STUB_LEAVES:-}" ]; then
  shell 'echo $$ > "$PIDS/loop"; while true; do sleep 1; done'
  shell 'nohup /bin/bash -c '\''echo $$ > "$PIDS/nohup"; while true; do sleep 1; done'\'' > /dev/null 2>&1 &'
  /bin/bash -c 'echo $$ > "$PIDS/server"; while true; do sleep 1; done' < /dev/null > /dev/null 2>&1 &
  i=0; while [ "$i" -lt 50 ] && ! { [ -s "$PIDS/loop" ] && [ -s "$PIDS/nohup" ] && [ -s "$PIDS/server" ]; }; do sleep 0.2; i=$((i + 1)); done
  touch "$PIDS/../started"
fi
exec sleep "${STUB_SLEEP:-0}"
SH
chmod +x "$BIN/claude"

alive() { case "$(ps -o stat= -p "$1" 2>/dev/null)" in ''|Z*) return 1 ;; esac; }
gone() { # <pid-file-name…> — yes once none of them is running; waits at most 5s
  local i=0 n a p
  while :; do
    a=""; for n in "$@"; do p=$(cat "$PIDS/$n" 2>/dev/null); if [ -z "$p" ]; then a="$a $n:unstarted"; elif alive "$p"; then a="$a $n"; fi; done
    [ -z "$a" ] && { echo yes; return; }
    [ "$i" -ge 25 ] && { echo "still running:$a"; return; }
    sleep 0.2; i=$((i + 1))
  done
}
# A shell an earlier resume started and no keeper ended: through the SUT's own wrapper, so it is in <id>'s record.
left_shell() { # <name> <id> <command>
  HARNESS_KEEPER_PIDS="$KDIR/keeper-run.$2.pids" perl -e 'use POSIX qw(setsid); setsid(); exec @ARGV or exit 127' \
    "$(dirname "$KSUT")/keeper-shell.sh" "$3" < /dev/null > /dev/null 2>&1 &
  echo $! > "$PIDS/$1"
  local i=0; while [ "$i" -lt 25 ] && ! grep -q "^$! " "$KDIR/keeper-run.$2.pids" 2>/dev/null; do sleep 0.2; i=$((i + 1)); done
}
reset() { mop; rm -f "$CALLS" "$KLOG" "$FIX/started" "$FIX/leftover-at-start" "$KDIR"/keeper-run.*; rm -rf "$KDIR/keeper.lock"; : > "$KEEPER_PS_FILE"; touch "$TR"; }
keep() { SWARM_NOW=$STALE bash "$KSUT" > /dev/null 2>&1; }
records() { ls "$KDIR"/keeper-run.* 2>/dev/null | wc -l | tr -d ' '; }

case_turn_leaves_loops() { # a background watch, one whose shell is gone at once, and a server in the turn's group
  reset; STUB_LEAVES=1 keep
  echo "watch $(gone loop)|nohup $(gone nohup)|server $(gone server)|said $(grep -cE $'\trevived\t.*, ended [0-9]+ process\\(es\\) it left running' "$KLOG")|records $(records)"
  mop
}
GREEN_TURN="watch yes|nohup yes|server yes|said 1|records 0"

case_leftover_ended_first() {
  reset; left_shell a "$ID" 'exec sleep 300'; left_shell b "$ID" 'exec sleep 301'
  LEFTOVER=$(cat "$PIDS/a") keep
  echo "at the turn's start $(cat "$FIX/leftover-at-start" 2>/dev/null)|$(gone a b)|said $(grep -c $'\tended\t'"$ID"$'\t'"ended 2 process(es) left by the last resume of $ID\$" "$KLOG")|resumes $(wc -l < "$CALLS" | tr -d ' ')"
  mop
}
GREEN_LEFTOVER="at the turn's start gone|yes|said 1|resumes 1"

case_other_session_kept() {
  reset; left_shell other "$OTHER" 'exec sleep 300'
  STUB_LEAVES=1 keep
  echo "$(alive "$(cat "$PIDS/other")" && echo running || echo ended)|its record $([ -s "$KDIR/keeper-run.$OTHER.pids" ] && echo kept || echo lost)|own $(gone loop nohup server)"
  mop
}
GREEN_OTHER="running|its record kept|own yes"

case_stranger_kept() { # a recorded pid that came round again: the process holding it now was born after the record
  reset
  perl -e 'use POSIX qw(setsid); setsid(); exec @ARGV or exit 127' sleep 300 < /dev/null > /dev/null 2>&1 &
  echo $! > "$PIDS/stranger"; sleep 0.3
  printf '%s %s\n' "$!" "$(( $(date +%s) - 600 ))" > "$KDIR/keeper-run.$ID.pids"
  keep
  echo "$(alive "$(cat "$PIDS/stranger")" && echo running || echo ended)|resumes $(wc -l < "$CALLS" | tr -d ' ')"
  mop
}
GREEN_STRANGER="running|resumes 1"

case_keeper_stopped() {
  reset
  STUB_LEAVES=1 STUB_SLEEP=120 SWARM_NOW=$STALE bash "$KSUT" > /dev/null 2>&1 & local k=$! i=0 rc
  while [ "$i" -lt 75 ] && [ ! -f "$FIX/started" ]; do sleep 0.2; i=$((i + 1)); done
  kill -TERM "$k" 2>/dev/null; wait "$k"; rc=$?
  echo "started $([ -f "$FIX/started" ] && echo yes || echo no)|exit $rc|$(gone turn loop nohup server)|lock $([ -d "$KDIR/keeper.lock" ] && echo held || echo released)|said $(grep -c $'\tstopped\t' "$KLOG" 2>/dev/null)"
  mop
}
GREEN_STOPPED="started yes|exit 143|yes|lock released|said 1"

KSUT="$HERE/../keeper.sh"
bash "$KSUT" adopt "$ID" "$WORK" > /dev/null 2>&1
want "the session is adopted" "$ID" "$(jq -r .session "$KDIR/keeper.json" 2>/dev/null)"

if suite_case "a turn that leaves loops running: all ended when it ends"; then
  want "the watch, the detached loop and the server are gone, and the log says so" "$GREEN_TURN" "$(case_turn_leaves_loops)"
fi
if suite_case "what the last resume of this session left is ended before the next starts"; then
  want "gone before the turn began, counted in the log, one resume" "$GREEN_LEFTOVER" "$(case_leftover_ended_first)"
fi
if suite_case "another session's processes are not touched"; then
  want "it is still running and still recorded" "$GREEN_OTHER" "$(case_other_session_kept)"
fi
if suite_case "a stranger holding a recorded pid is not touched"; then
  want "it is still running" "$GREEN_STRANGER" "$(case_stranger_kept)"
fi
if suite_case "the keeper stopped mid-turn ends the turn with it"; then
  want "the turn and everything it started are gone" "$GREEN_STOPPED" "$(case_keeper_stopped)"
fi

# --- plants: each rule removed, its case must go red ---------------------------------------
if suite_case "plants"; then
  KIT="$FIX/kit"; mkdir -p "$KIT/swarm"; ln -s "$HERE/../../scripts" "$KIT/scripts"
  cp "$HERE"/../*.sh "$KIT/swarm/"
  plant() { # <name> <file> <from> <to> <case> <green>
    local f="$KIT/swarm/$2" n got
    n=$(F="$3" TO="$4" perl -0pi -e '$c = s/\Q$ENV{F}\E/$ENV{TO}/g; END { print STDERR $c + 0 }' "$f" 2>&1 >/dev/null)
    if [ "${n:-0}" -lt 1 ]; then bad "plant '$1' did not land"; cp "$HERE/../$2" "$f"; return; fi
    if grep -qF -- "$3" "$f"; then bad "plant '$1' left the original in place"; cp "$HERE/../$2" "$f"; return; fi
    got=$(KSUT="$KIT/swarm/keeper.sh" "$5")
    if [ "$got" != "$6" ]; then ok "plant '$1' turns its case red ($got)"; else bad "plant '$1' survived: the case still reads $got"; fi
    cp "$HERE/../$2" "$f"
  }
  want "the copied kit is green before any plant" "$GREEN_TURN" "$(KSUT="$KIT/swarm/keeper.sh" case_turn_leaves_loops)"
  plant "nothing is ended after the turn"   keeper.sh 'n=$(end_left "$id" "$KEEP_RUN_PG"); KEEP_RUN_PG=""' 'n=0; KEEP_RUN_PG=""' case_turn_leaves_loops "$GREEN_TURN"
  plant "the session's shells go unrecorded" keeper.sh ' CLAUDE_CODE_SHELL_PREFIX="$KEEP_SHELL"' '' case_turn_leaves_loops "$GREEN_TURN"
  plant "the wrapper records nothing"       keeper-shell.sh '>> "$HARNESS_KEEPER_PIDS"' '> /dev/null' case_turn_leaves_loops "$GREEN_TURN"
  plant "the turn has no group of its own"  keeper.sh "perl -e 'setpgrp(0, 0); alarm shift;" "perl -e 'alarm shift;" case_turn_leaves_loops "$GREEN_TURN"
  plant "nothing is ended before a resume"  keeper.sh 'n=$(end_left "$id")' 'n=0' case_leftover_ended_first "$GREEN_LEFTOVER"
  plant "every session's record is read"    keeper.sh 'r=$(cat "$rec" 2>/dev/null)' 'r=$(cat "$KEEP_DIR"/keeper-run.*.pids 2>/dev/null)' case_other_session_kept "$GREEN_OTHER"
  plant "a recorded pid is trusted at any age" keeper.sh 'first[g] <= since + 2' '1' case_stranger_kept "$GREEN_STRANGER"
  plant "the keeper leaving ends nothing"   keeper.sh 'trap leave EXIT' 'trap '\''rm -rf "$KEEP_LOCK"'\'' EXIT' case_keeper_stopped "$GREEN_STOPPED"
fi

suite_end "$FAILED"
