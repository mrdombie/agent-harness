#!/usr/bin/env bash
# coordinator-notify.sh — route something a script found to whoever acts on it. The
# owner channel (needs-you.md, a desktop ping, the --watch prompt) carries only the
# owner's own decisions; agent work goes to agent-work.log and never pings anyone.
#
#   coordinator-notify.sh [--class owner|agent] <key> "<line>"
#
# --class owner is honoured only for a key whose kind (the text before the first ":")
# is in OWNER_KINDS; any other key is agent work whatever the caller said, so a caller
# choosing the wrong class cannot reach the owner. No --class means agent: an unsorted
# line costs a log row, never the owner's time.
#
# <key> makes it idempotent: a key already written is not written or pinged again.
# COORDINATOR_NOTIFY_CMD replaces the desktop ping (a phone push, say); it gets
# the line as $1.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/coordinator-env.sh" || exit 1

CLASS=agent
case "${1:-}" in
  --class) CLASS="${2:?--class needs owner or agent}"; shift 2 ;;
  --class=*) CLASS="${1#--class=}"; shift ;;
esac
case "$CLASS" in owner|agent) ;; *) echo "coordinator-notify: unknown class '$CLASS' (owner|agent)" >&2; exit 2 ;; esac
KEY="${1:?usage: coordinator-notify.sh [--class owner|agent] <key> \"<line>\"}"
LINE="${2:?usage: coordinator-notify.sh [--class owner|agent] <key> \"<line>\"}"
# One entry is one line: a newline in it would split it into an unkeyed second entry.
LINE=$(printf '%s' "$LINE" | tr '\n\t' '  ')

# A decision only the owner can make (scripts/owner-question.sh). A kind a
# `--class owner` caller sends must be here (owner-kinds.test.sh).
OWNER_KINDS="decision"
KIND="${KEY%%:*}"
case " $OWNER_KINDS " in *" $KIND "*) ;; *) CLASS=agent ;; esac
AGENT_WORK="$COORD_DIR/agent-work.log"
SEEN="$COORD_DIR/notified.did.keys"
touch "$SEEN"

grep -qxF -- "$KEY" "$SEEN" && exit 0

if [ "$CLASS" = agent ]; then
  coord_act_log notify-agent "$KEY" "$LINE"
  printf '%s\t%s\t%s\n' "$(swarm_stamp)" "$KEY" "$LINE" >> "$AGENT_WORK"
  printf '%s\n' "$KEY" >> "$SEEN"
  exit 0
fi

# The key rides on the line so a watcher can tell a new entry from one it asked.
printf -- '- [ ] %s — %s <!-- key:%s -->\n' "$(swarm_stamp)" "$LINE" "$KEY" >> "$COORD_NEEDS_YOU"
printf '%s\n' "$KEY" >> "$SEEN"
coord_act_log notify "$KEY" "$LINE"

if [ -n "${COORDINATOR_NOTIFY_CMD:-}" ]; then
  "$COORDINATOR_NOTIFY_CMD" "$LINE" >/dev/null 2>&1 || true
elif command -v osascript >/dev/null 2>&1; then
  # osascript string literals take no escapes we control, so strip quote characters.
  SAFE=$(printf '%s' "$LINE" | tr -d '"\\')
  osascript -e "display notification \"$SAFE\" with title \"Needs you\"" >/dev/null 2>&1 || true
elif command -v notify-send >/dev/null 2>&1; then
  notify-send "Needs you" "$LINE" >/dev/null 2>&1 || true
fi
exit 0
