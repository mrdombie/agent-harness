#!/usr/bin/env bash
# plain-start.sh <label> [<how many at once>]   start a plain build for every ready ticket
#                                               that wears <label>, and pick up any that died.
#
# One pass a run; launchd or a loop calls it again. It keeps no queue: the ready label is the
# queue. A build that was killed (a restart, a crash) left its record
# in $STATE_DIR/plain/<ticket>/ and is started again from where it stopped, before anything new.
# `only.txt` there, when it exists, lists the approved tickets, one a line, first to start first: a ready
# ticket that is not on it is not started, so one stray label cannot begin work nobody signed off.
# With no list: urgent first, then oldest.
# `onto.txt` there, a line `<ticket> <base ticket>`, starts a ticket on a build that is written and
# has not merged yet (plain-build.sh); it wears no ready label, so it must be on `only.txt`, and takes its place there.
# `pause` in $STATE_DIR/plain/ stops new starts; builds already running finish.
# Self-test: scripts/plain-start.test.sh
set -uo pipefail
LABEL="${1:?usage: plain-start.sh <label> [<how many at once>]}"; CAP="${2:-5}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/toolkit-env.sh" || exit 1
P="$STATE_DIR/plain"; mkdir -p "$P"
# A session of its own, so it outlives whatever started it.
detached() { perl -e 'use POSIX qw(setsid); fork and exit; setsid(); open STDIN, "<", "/dev/null"; exec @ARGV' "$@"; }
free="${PLAIN_FREE_GB:-$(df -Pk "$P" | awk 'NR == 2 { print int($4 / 1048576) }')}"
# Space clears itself (the owner, 2026-12-26): once a day, and every 3 hours under 60 GB free.
every=1440; [ "$free" -ge 60 ] || every=180
if [ -z "$(find "$P/cleared" -mmin "-$every" 2>/dev/null)" ]; then
  # macOS's background class: with plain nice it slowed a builder's tests by a fifth (83 s to 100 s).
  gentle="nice"; ! command -v taskpolicy >/dev/null 2>&1 || gentle="taskpolicy -b"
  detached $gentle bash "$HERE/sweep-orphan-worktrees.sh" --apply > "$P/cleared" 2>&1; echo "clearing space: $P/cleared"
fi
[ ! -e "$P/pause" ] || { echo "paused: $P/pause exists"; exit 0; }

alive() {
  local p c
  p=$(cat "$P/$1/pid" 2>/dev/null) && [ -n "$p" ] || return 1
  c=$(ps -p "$p" -o command= 2>/dev/null) || return 1
  case "$c " in *"plain-build.sh $1 "*) return 0 ;; *) return 1 ;; esac
}
# The owner's floor, 2026-10-20: nothing new starts under 30 GB free. Builds already running go on.
[ "$free" -ge "${PLAIN_MIN_FREE_GB:-30}" ] || {
  osascript -e "display notification \"$free GB free on the disk: no new build starts\" with title \"Builds are waiting\"" >/dev/null 2>&1
  echo "$free GB free on the disk: nothing starts"; exit 0; }
running=0; died=""
for d in "$P"/*/; do
  t=$(basename "$d"); case "$t" in *[!0-9]*) continue ;; esac
  # `waiting`: written, and nothing of ours runs until GitHub or the build under it is done, so its place is free.
  if alive "$t"; then [ -e "$d/waiting" ] || running=$((running + 1)); continue; fi
  # A build that stopped says so and waits for a person; one that merged is done.
  [ "$(cat "$d/phase" 2>/dev/null)" = merged ] || [ -e "$d/stopped" ] || [ ! -s "$d/wt" ] || died="$died $t"
done

ready=$(gh issue list --repo "$ISSUE_SLUG" --state open --label "$LBL_READY" --label "$LABEL" --limit 200 --json number,labels \
  -q 'sort_by((([.labels[].name | select(test("^P[0-9]$"))] | sort | first) // "P9"), .number) | .[].number') \
  || { echo "could not read the ready tickets; the next pass asks again"; ready=""; }

if [ -e "$P/only.txt" ]; then
  for t in $ready; do grep -qx "$t" "$P/only.txt" || echo "not started: $t is ready but is not on the approved list"; done
fi

# A ticket built with another one (plain-build.sh, groups.txt) is started by that one, never on its own.
if [ -s "$P/groups.txt" ]; then
  with=$(awk '!/^#/ { for (i = 2; i <= NF; i++) print $i }' "$P/groups.txt")
  [ -z "$with" ] || ready=$(grep -vxFf <(printf '%s\n' "$with") <<<"$ready")
fi

# Tickets that stand on another build start once that one is written.
while read -r t base _; do
  case "$t" in ''|*[!0-9]*) continue ;; esac
  case "$(cat "$P/$base/phase" 2>/dev/null)" in check|push|follow) ;; *) continue ;; esac
  [ ! -e "$P/$base/stopped" ] && [ ! -s "$P/$t/wt" ] && grep -qx "$t" "$P/only.txt" 2>/dev/null || continue
  grep -qw "$t" <<<"$ready" || ready="$ready $t"
done < <(cat "$P/onto.txt" 2>/dev/null)

# The list's order is the build order.
[ ! -e "$P/only.txt" ] || ready=$(grep -xFf <(printf '%s\n' $ready) "$P/only.txt")

for t in $died $ready; do
  [ "$running" -lt "$CAP" ] || { echo "$running running, the most at once"; break; }
  alive "$t" && continue
  rm -f "$P/$t/stopped" 2>/dev/null
  mkdir -p "$P/$t"
  detached bash "$HERE/plain-build.sh" "$t" >> "$P/$t/out" 2>&1
  running=$((running + 1)); echo "started $t"
done
echo "$running running"
