#!/usr/bin/env bash
# keeper.sh — keeps one interactive Claude session (the coordinator tab) alive.
#
#   keeper.sh                          one pass: alive, or one headless turn resumes it
#   keeper.sh adopt <session-id> [cwd] keep this session (cwd defaults to its own, else $PWD)
#   keeper.sh forget                   keep nothing
#   keeper.sh status                   what is kept, and the last decisions
#
# The swarm's jobs survive any session; the coordinator tab does not. It stops
# when its usage runs out, its context ends or the editor closes it. A pass reads
# $STATE_DIR/coordinator/keeper.json and writes one line per decision to
# $STATE_DIR/coordinator/keeper.log:
#   alive            its transcript was written lately, or a claude process holds it
#   revived          one `claude -p --resume <id> "<prompt>"` ran from its cwd
#   skipped: usage   the plan's usage hold (the coordinator's own read) is on
#   skipped: held    the swarm is held
#   skipped: locked  another pass is still running its turn
#   ended            N process(es) an earlier resume left running were ended first
#   stopped          the keeper was signalled mid-turn and ended the turn with it
# It only ever resumes that session: never a work loop, never a second session.
#
# Nothing a resume starts outlives it. The turn runs in a process group of its own,
# and every command the session starts goes through swarm/keeper-shell.sh, which
# records the shell's pid in keeper-run.<id>.pids. When the turn ends (done, failed,
# at the limit, or the keeper signalled) the keeper ends the turn's group and every
# recorded shell's group: TERM, a short wait, KILL. Before a resume it does the same
# for whatever the last resume of that id left. A watch loop left running calls
# GitHub for ever: twelve of them used up the account's allowance twice in an hour.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/swarm-env.sh" || exit 1

KEEP_DIR="${COORDINATOR_DIR:-$STATE_DIR/coordinator}"
KEEP_FILE="${KEEPER_FILE:-$KEEP_DIR/keeper.json}"
KEEP_LOG="${KEEPER_LOG:-$KEEP_DIR/keeper.log}"
KEEP_OUT="${KEEPER_OUT:-$KEEP_DIR/keeper-runs.log}"
KEEP_LOCK="$KEEP_DIR/keeper.lock"
KEEP_CLAUDE="${KEEPER_CLAUDE:-claude}"
KEEP_PROJECTS="${KEEPER_PROJECTS_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects}"
KEEP_SESSIONS="${KEEPER_SESSIONS_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions}"
KEEP_FRESH_MIN="${KEEPER_FRESH_MIN:-40}"
KEEP_TIMEOUT="${KEEPER_TIMEOUT_SEC:-1800}"
KEEP_MODE="${KEEPER_PERMISSION_MODE:-auto}"
KEEP_SHELL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/keeper-shell.sh"
KEEP_WATCH="${KEEPER_WATCH_SEC:-2}"
KEEP_END_WAIT="${KEEPER_END_WAIT_SEC:-5}"
KEEP_RUN_ID=""; KEEP_RUN_PG=""
KEEP_PROMPT_DEFAULT="You are the coordinator tab, resumed by the keeper because the session went quiet. Re-arm your watches, read pending notifications and peer messages, check harness builders and the coordinator, act on anything waiting, then end with your status block."
mkdir -p "$KEEP_DIR" 2>/dev/null || true

decide() { # <decision> <session> [detail]
  printf '%s\t%s\t%s\t%s\n' "$(swarm_stamp)" "$1" "$2" "${3:-}" >> "$KEEP_LOG"
  printf 'keeper: %s %s %s\n' "$1" "$2" "${3:-}"
}
mtime() { # GNU stat first: BSD's -f on GNU prints filesystem text at exit 1
  local m; m=$(stat -c %Y "$1" 2>/dev/null); case "$m" in ''|*[!0-9]*) m="" ;; esac
  [ -n "$m" ] || { m=$(stat -f %m "$1" 2>/dev/null); case "$m" in ''|*[!0-9]*) m=0 ;; esac; }
  printf '%s' "$m"
}
slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
transcript() { # <id> <cwd> — the slug's file, else wherever the id's file is
  local f="$KEEP_PROJECTS/$(slug "$2")/$1.jsonl"
  [ -f "$f" ] || f=$(ls "$KEEP_PROJECTS"/*/"$1.jsonl" 2>/dev/null | head -1)
  printf '%s' "$f"
}
procs() { if [ -n "${KEEPER_PS_FILE:-}" ]; then cat "$KEEPER_PS_FILE"; else ps -axo pid=,args= 2>/dev/null; fi; }
pid_alive() { if [ -n "${KEEPER_PS_FILE:-}" ]; then procs | awk -v p="$1" '$1==p{f=1} END{exit !f}'; else kill -0 "$1" 2>/dev/null; fi; }
# A VS Code session carries no id in its args and holds no transcript open; the registry names it.
holder() { # <id> — pid of a live claude process holding it
  local f pid
  for f in "$KEEP_SESSIONS"/*.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r '.sessionId // empty' "$f" 2>/dev/null)" = "$1" ] || continue
    pid=$(jq -r '.pid // empty' "$f" 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    pid_alive "$pid" && procs | awk -v p="$pid" '$1==p && $0 ~ /claude/{f=1} END{exit !f}' && { printf '%s' "$pid"; return 0; }
  done
  procs | awk -v id="$1" '{ n = split($2, a, "/") } a[n] == "claude" && index($0, id) { print $1; f=1; exit } END{exit !f}'
}

# WHAT A RESUME LEFT. A recorded shell leads its own process group, so the group is the
# record's pid. A pid comes round again, so a group counts as the recorded one only while
# a member is as old as the last look that found it alive (keeper-run.<id>.seen, written
# on every look): a stranger that took the pid was born after it.
left_scan() { # <id> [run-pgid] — one look; prints the pids to end
  local rec="$KEEP_DIR/keeper-run.$1.pids" seen="$KEEP_DIR/keeper-run.$1.seen" r s out
  [ -s "$rec" ] || [ -n "${2:-}" ] || return 0
  # The record is read before the process table: a shell recorded after it is not judged by it.
  r=$(cat "$rec" 2>/dev/null); s=$(cat "$seen" 2>/dev/null)
  out=$( { printf '%s\n' "$r" | sed 's/^/R /'; printf '%s\n' "$s" | sed 's/^/S /'; ps -axo pid=,pgid=,etime= 2>/dev/null | sed 's/^/P /'; } \
    | awk -v now="$(date +%s)" -v run="${2:-}" -v me="$$" '
      function secs(e,   a, n, d) { d = 0; if (split(e, a, "-") == 2) { d = a[1]; e = a[2] }
        n = split(e, a, ":"); return d * 86400 + (n == 3 ? a[1] * 3600 + a[2] * 60 + a[3] : a[1] * 60 + a[2]) }
      $1 == "R" && $2 ~ /^[0-9]+$/ { rec[$2] = $3 + 0 }
      $1 == "S" && $2 ~ /^[0-9]+$/ { seen[$2] = $3 + 0; gone[$2] = ($4 == "gone") }
      $1 == "P" { n++; pid[n] = $2; pg[n] = $3; born = now - secs($4)
        if (($3 in rec) && (!($3 in first) || born < first[$3])) first[$3] = born }
      END {
        for (g in rec) {
          since = rec[g]
          if ((g in seen) && seen[g] >= rec[g]) { if (gone[g]) { print "S", g, seen[g], "gone"; continue } since = seen[g] }
          ours[g] = ((g in first) && first[g] <= since + 2)
          print "S", g, now, (ours[g] ? "live" : "gone")
        }
        for (i = 1; i <= n; i++) if (pid[i] != me && (ours[pg[i]] || (run != "" && (pg[i] == run || pid[i] == run)))) print "K", pid[i]
      }')
  if [ -s "$rec" ]; then printf '%s\n' "$out" | sed -n 's/^S //p' > "$seen.tmp.$$" && mv -f "$seen.tmp.$$" "$seen"; fi
  printf '%s\n' "$out" | sed -n 's/^K //p'
}
end_left() { # <id> [run-pgid] — TERM, a short wait, KILL what is left; prints how many it ended
  local k all="" i=0
  k=$(left_scan "$@")
  while [ -n "$k" ]; do
    all="$all $k"
    if [ "$i" -ge $(( KEEP_END_WAIT * 5 )) ]; then kill -KILL $k 2>/dev/null; break; fi
    kill -TERM $k 2>/dev/null
    sleep 0.2; i=$((i + 1)); k=$(left_scan "$@")
  done
  rm -f "$KEEP_DIR/keeper-run.$1.pids" "$KEEP_DIR/keeper-run.$1.seen"
  printf '%s\n' $all | sort -u | grep -c .
}
# The keeper leaving for any reason takes the turn it started with it.
leave() {
  local n
  if [ -n "$KEEP_RUN_PG" ]; then
    n=$(end_left "$KEEP_RUN_ID" "$KEEP_RUN_PG"); KEEP_RUN_PG=""
    decide stopped "$KEEP_RUN_ID" "the keeper was stopped mid-turn; ended $n process(es) of the resume of $KEEP_RUN_ID"
  fi
  rm -rf "$KEEP_LOCK"
}

adopt() { # <id> [cwd]
  local id="${1:?adopt needs a session id}" cwd="${2:-}" f prompt
  case "$id" in *[!0-9a-fA-F-]*|"") echo "keeper: '$id' is not a session id" >&2; return 2 ;; esac
  if [ -z "$cwd" ]; then
    for f in "$KEEP_SESSIONS"/*.json; do
      [ -f "$f" ] && [ "$(jq -r '.sessionId // empty' "$f" 2>/dev/null)" = "$id" ] && cwd=$(jq -r '.cwd // empty' "$f") && break
    done
  fi
  cwd="${cwd:-$PWD}"
  [ -d "$cwd" ] || { echo "keeper: no directory $cwd" >&2; return 2; }
  prompt="${KEEPER_PROMPT:-$KEEP_PROMPT_DEFAULT}"
  jq -n --arg id "$id" --arg cwd "$cwd" --arg prompt "$prompt" --arg at "$(swarm_stamp)" \
    '{session:$id, cwd:$cwd, prompt:$prompt, adopted_at:$at}' > "$KEEP_FILE.tmp.$$" && mv -f "$KEEP_FILE.tmp.$$" "$KEEP_FILE" \
    && echo "keeper: keeping $id in $cwd ($(transcript "$id" "$cwd" | sed 's/^$/no transcript yet/'))"
}

lock() { # mkdir is atomic; a lock whose pid is gone is a crash, not a run
  if mkdir "$KEEP_LOCK" 2>/dev/null; then echo $$ > "$KEEP_LOCK/pid"; return 0; fi
  local p; p=$(cat "$KEEP_LOCK/pid" 2>/dev/null)
  if [ -n "$p" ] && pid_file_alive "$KEEP_LOCK/pid" "$p"; then return 1; fi
  rm -rf "$KEEP_LOCK"; mkdir "$KEEP_LOCK" 2>/dev/null && echo $$ > "$KEEP_LOCK/pid"
}

pass() {
  [ -s "$KEEP_FILE" ] || return 0
  local id cwd prompt t age pid until held start rc n
  id=$(jq -r '.session // empty' "$KEEP_FILE" 2>/dev/null)
  cwd=$(jq -r '.cwd // empty' "$KEEP_FILE" 2>/dev/null)
  prompt=$(jq -r '.prompt // empty' "$KEEP_FILE" 2>/dev/null); prompt="${prompt:-$KEEP_PROMPT_DEFAULT}"
  [ -n "$id" ] && [ -d "$cwd" ] || { decide "skipped: unreadable" "${id:--}" "$KEEP_FILE names no session or no directory"; return 0; }
  t=$(transcript "$id" "$cwd")
  if [ -n "$t" ]; then
    age=$(( $(swarm_now) - $(mtime "$t") ))
    [ "$age" -lt $(( KEEP_FRESH_MIN * 60 )) ] && { decide alive "$id" "transcript written ${age}s ago"; return 0; }
  fi
  if pid=$(holder "$id"); then decide alive "$id" "claude pid $pid holds it"; return 0; fi
  if held=$(swarm_held); then decide "skipped: held" "$id" "$held"; return 0; fi
  if until=$(swarm_usage_hold); then decide "skipped: usage" "$id" "until $until"; return 0; fi
  lock || { decide "skipped: locked" "$id" "pid $(cat "$KEEP_LOCK/pid" 2>/dev/null) is running a turn"; return 0; }
  KEEP_RUN_ID="$id"
  trap leave EXIT   # bash runs it on a fatal signal too
  n=$(end_left "$id")
  [ "$n" -gt 0 ] && decide ended "$id" "ended $n process(es) left by the last resume of $id"
  start=$(date +%s)
  printf '\n=== %s resume %s in %s\n' "$(swarm_stamp)" "$id" "$cwd" >> "$KEEP_OUT"
  # An alarm set before exec survives it: no watchdog left to kill a reused pid.
  # The keeper's config pin is its own: the session reads its settings from the trunk.
  # In the background and waited for, so a signal to the keeper is handled at once; in a group
  # of its own (perl's setpgrp: stock macOS has no setsid, and swarm_bounded does the same).
  ( cd "$cwd" && unset HARNESS_CFG_PATH HARNESS_CFG HARNESS_CFG_REF HARNESS_CFG_FROM \
      && export HARNESS_KEEPER_PIDS="$KEEP_DIR/keeper-run.$id.pids" CLAUDE_CODE_SHELL_PREFIX="$KEEP_SHELL" \
      && exec perl -e 'setpgrp(0, 0); alarm shift; exec @ARGV or exit 127' "$KEEP_TIMEOUT" \
      "$KEEP_CLAUDE" -p --resume "$id" --permission-mode "$KEEP_MODE" "$prompt" ) >> "$KEEP_OUT" 2>&1 < /dev/null &
  KEEP_RUN_PG=$!
  t=0   # a look at the recorded shells every $KEEP_WATCH seconds, the turn's end noticed within 0.2
  while kill -0 "$KEEP_RUN_PG" 2>/dev/null; do
    [ $(( t % (KEEP_WATCH * 5) )) -eq 0 ] && left_scan "$id" > /dev/null
    sleep 0.2; t=$((t + 1))
  done
  wait "$KEEP_RUN_PG" 2>/dev/null; rc=$?
  n=$(end_left "$id" "$KEEP_RUN_PG"); KEEP_RUN_PG=""
  decide revived "$id" "exit $rc after $(( $(date +%s) - start ))s$([ "$rc" -ge 128 ] && echo ", stopped at the ${KEEP_TIMEOUT}s limit")$([ "$n" -gt 0 ] && echo ", ended $n process(es) it left running"), output in $KEEP_OUT"
}

case "${1:-}" in
  adopt)  shift; adopt "$@" ;;
  forget) rm -f "$KEEP_FILE"; echo "keeper: keeping nothing" ;;
  status) if [ -s "$KEEP_FILE" ]; then jq -c . "$KEEP_FILE"; else echo "keeper: keeping nothing"; fi
          tail -n 5 "$KEEP_LOG" 2>/dev/null ;;
  "")     pass ;;
  -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
  *)      echo "keeper: no command '$1' (adopt | forget | status)" >&2; exit 2 ;;
esac
