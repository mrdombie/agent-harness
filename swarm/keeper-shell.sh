#!/bin/bash
# keeper-shell.sh — the shell a keeper-resumed session runs every command in.
#
# The keeper names this file in CLAUDE_CODE_SHELL_PREFIX, so the session starts each
# command (a tool call, a hook, a server) as `keeper-shell.sh "<command>"` in place of
# `$SHELL -c "<command>"`. It writes its own pid and the time to the run's record
# ($HARNESS_KEEPER_PIDS) and becomes the shell. A tool shell leads a session and a
# process group of its own, so that pid is the group of everything the command starts:
# the record is how swarm/keeper.sh finds a loop the session left behind. A process's
# environment cannot be read back on macOS (ps hides it for the system's own binaries),
# and the group and session of the run itself do not hold a tool shell.
[ -z "${HARNESS_KEEPER_PIDS:-}" ] || printf '%s %s\n' "$$" "$(date +%s)" >> "$HARNESS_KEEPER_PIDS" 2>/dev/null
sh="${SHELL:-/bin/bash}"
case "${sh##*/}" in bash|zsh|sh) [ -x "$sh" ] || sh=/bin/bash ;; *) sh=/bin/bash ;; esac
exec "$sh" -c "$1"
