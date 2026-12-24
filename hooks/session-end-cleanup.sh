#!/usr/bin/env bash
# Prune the worktree registrations whose directories are gone, when a session ends.
#
# Dev servers and caches are not its job: scripts/stop-dev-servers.sh stops servers whose
# worktree is gone, and scripts/sweep-orphan-worktrees.sh removes worktrees and caches.
set -uo pipefail
LOG=/tmp/claude-session-cleanup.log
repo="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null)}"
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || exit 0
before=$(git -C "$repo" worktree list 2>/dev/null | wc -l | tr -d ' ')
git -C "$repo" worktree prune 2>/dev/null
after=$(git -C "$repo" worktree list 2>/dev/null | wc -l | tr -d ' ')
[ "$before" != "$after" ] && echo "── $(date -u +%FT%TZ) session-end: pruned $((before-after)) dead worktree registration(s)" >> "$LOG"
exit 0
