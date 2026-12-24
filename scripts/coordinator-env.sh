#!/usr/bin/env bash
# coordinator-env.sh — the owner's channel: where its files are, and the lock one watcher holds.
#
#   . "$KIT_ROOT/scripts/coordinator-env.sh" || exit 1
#
# Sources swarm/swarm-env.sh, so every call out of the process goes through its seams
# (SWARM_GH, SWARM_NOW).
#
# Sets:
#   COORD_DIR        $STATE_DIR/coordinator (COORDINATOR_DIR overrides)
#   COORD_NEEDS_YOU  needs-you.md: what waits on the owner; /agent-harness:needsme reads it first
#   COORD_ACTIONS    actions.log: one line per question asked, answered or notified

. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../swarm" && pwd)/swarm-env.sh" || return 1 2>/dev/null || exit 1

COORD_DIR="${COORDINATOR_DIR:-$STATE_DIR/coordinator}"
mkdir -p "$COORD_DIR" 2>/dev/null || true
COORD_NEEDS_YOU="$COORD_DIR/needs-you.md"
COORD_ACTIONS="$COORD_DIR/actions.log"

# One line per act: <iso> \t did \t <verb> \t <subject> \t <detail>
coord_act_log() { # <verb> <subject> [detail]
  printf '%s\tdid\t%s\t%s\t%s\n' "$(swarm_stamp)" "$1" "$2" "${3:-}" >> "$COORD_ACTIONS"
}

# coord_lock <dir> <noun> [max-sec] — one holder at a time. Fails, with COORD_LOCK_WHY set, when
# another live process holds it. A reused pid is not the holder: the lock
# carries the holder's start time too. With max-sec, a holder that has held it longer is
# hung: it and everything under it are killed, the lock is taken, and COORD_LOCK_STOPPED
# says so (2026-10-31: one hung call held a lock for 1 h 57 min and nothing ran behind it).
# GNU stat -f reads %m as a file name and prints to stdout, so ask GNU first.
coord_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
# Locale and zone pinned: cron's C and a shell's en_GB print the same start differently.
coord_started_of() { LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ *//;s/ *$//'; }
# coord_kill_tree <pid> — the process and every descendant, children first, with SIGKILL:
# a hung holder's own EXIT trap must not remove the lock its successor has just taken.
coord_kill_tree() {
  local c
  for c in $(ps -A -o pid=,ppid= 2>/dev/null | awk -v p="$1" '$2 == p { print $1 }'); do coord_kill_tree "$c"; done
  kill -KILL "$1" 2>/dev/null
}
# _coord_lock_takeover <dir> <holder read> — clear a lock judged abandoned and take it. 1 when
# it changed hands since it was judged: the old holder let it go and another writer holds it
# (2026-12-03: that writer's lock was cleared and a queue add was lost). The verdict is read
# again under <dir>.reaping, and whoever clears a lock not its own holds that, so a lock still
# carrying the dead holder's pid cannot change hands before it is cleared.
_coord_lock_takeover() {
  local lock="$1" holder="$2" reap="$1.reaping" m gone="" got=1
  if ! mkdir "$reap" 2>/dev/null; then
    # A taker that died mid-clear leaves its mark; a clear takes milliseconds.
    m=$(coord_mtime "$reap")
    case "$m" in ''|0) ;; *) [ $(( $(date +%s) - m )) -lt 60 ] || rmdir "$reap" 2>/dev/null ;; esac
    return 1
  fi
  if [ "$(cat "$lock/pid" 2>/dev/null)" = "$holder" ]; then
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then gone=1
    elif [ -n "$holder" ] && [ -s "$lock/started" ]; then
      [ "$(coord_started_of "$holder")" = "$(cat "$lock/started" 2>/dev/null)" ] || gone=1
    else
      # No pid, or no start time beside one: being taken or let go, unless it is old.
      m=$(coord_mtime "$lock")
      case "$m" in ''|0) ;; *) [ $(( $(date +%s) - m )) -lt 60 ] || gone=1 ;; esac
    fi
  fi
  if [ -n "$gone" ]; then rm -rf "$lock"; mkdir "$lock" 2>/dev/null && got=0; fi
  rmdir "$reap" 2>/dev/null
  return "$got"
}
coord_lock() { # <dir> <noun> [max-sec]
  local lock="$1" who="${2:-run}" max="${3:-}" holder age i m
  COORD_LOCK_WHY=""; COORD_LOCK_STOPPED=""
  case "$max" in ''|*[!0-9]*|0) max="" ;; esac
  if ! mkdir "$lock" 2>/dev/null; then
    holder=$(cat "$lock/pid" 2>/dev/null)
    if [ -z "$holder" ]; then
      m=$(coord_mtime "$lock")
      # An unreadable age is a dir let go mid-read, not an ancient one.
      case "$m" in ''|0) COORD_LOCK_WHY="another $who just let the lock go"; return 1 ;; esac
      if [ $(( $(date +%s) - m )) -lt 60 ]; then
        COORD_LOCK_WHY="another $who is taking the lock"; return 1
      fi
    fi
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null \
       && [ "$(coord_started_of "$holder")" = "$(cat "$lock/started" 2>/dev/null)" ]; then
      age=$(( $(date +%s) - $(coord_mtime "$lock/pid") ))
      if [ -z "$max" ] || [ "$age" -lt "$max" ]; then
        COORD_LOCK_WHY="another $who (pid $holder) is running"; return 1
      fi
      coord_kill_tree "$holder"
      i=0; while kill -0 "$holder" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$(( i + 1 )); done
      COORD_LOCK_STOPPED="the last $who (pid $holder) ran $(( age / 60 )) min, over its limit of $(( max / 60 )) min — stopped it"
    fi
    _coord_lock_takeover "$lock" "$holder" || { COORD_LOCK_WHY="another $who has just taken the lock"; return 1; }
  fi
  coord_started_of "$$" > "$lock/started"
  echo "$$" > "$lock/pid"
}

export COORD_DIR COORD_ACTIONS COORD_NEEDS_YOU
