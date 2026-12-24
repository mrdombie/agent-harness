#!/usr/bin/env bash
# swarm-env.sh — the one place the kit's background jobs resolve WHERE things are and
# HOW they reach the outside world: the live page, the status line, the code sweep, and
# the scripts that read GitHub beside them.
#
#   . "$KIT_ROOT/swarm/swarm-env.sh" || exit 1
#
# Sets, on top of everything scripts/toolkit-env.sh sets:
#   SWARM_DIR        per-machine state of these jobs: caches, holds
#   SWARM_LOGS       $STATE_DIR/logs
#   SWARM_MIN_CPU_IDLE  busy below this sampled CPU idle percent (default 15)
#   SWARM_MAX_LOAD   runaway guard only: busy above this 1-minute load average (default 20 x cores)
#   SWARM_LIVE_URL   the live view's snapshot endpoint
#
# EVERY call out of this process goes through a function here, and every one of them is
# overridable by an environment variable, so a test can point it at a recorder:
#
#   SWARM_GH     the GitHub CLI          (default: gh)
#   SWARM_CURL   the HTTP client         (default: curl)
#   SWARM_LOAD   the load average        (default: read from the kernel)
#   SWARM_IDLE   the CPU idle percent    (default: sampled with top or /proc/stat)
#   SWARM_NOW    the clock, epoch secs   (default: date +%s)

_swarm_self="${BASH_SOURCE[0]}"
. "$(cd "$(dirname "$_swarm_self")/../scripts" && pwd)/toolkit-env.sh" || return 1 2>/dev/null || exit 1
. "$(cd "$(dirname "$_swarm_self")" && pwd)/time.sh" || return 1 2>/dev/null || exit 1
. "$(cd "$(dirname "$_swarm_self")/../scripts" && pwd)/claim-proc.sh" || return 1 2>/dev/null || exit 1
unset _swarm_self

# gh keeps its token in the macOS keychain, which a launchd job cannot read: the
# access prompt has nowhere to show, so gh hangs (measured 2026-09-20: a job there
# ran 8 times and logged nothing after its first pass). A 0600 file the
# operator writes with `gh auth token > <file>` is the way in. Rotate it there.
SWARM_TOKEN_FILE="${SWARM_TOKEN_FILE:-$STATE_DIR/swarm/gh-token}"
if [ -z "${GH_TOKEN:-}" ] && [ -s "$SWARM_TOKEN_FILE" ]; then
  GH_TOKEN="$(cat "$SWARM_TOKEN_FILE")"; export GH_TOKEN
fi

SWARM_DIR="${SWARM_DIR:-$STATE_DIR/swarm}"
SWARM_LOGS="${SWARM_LOGS:-$STATE_DIR/logs}"
mkdir -p "$SWARM_DIR" "$SWARM_LOGS" 2>/dev/null || true

# swarm_opt <dotted.key> <default> — an OPTIONAL project fact.
#
# toolkit_cfg refuses a missing key by name, which is right for a fact the kit
# cannot invent (the repo slug, the label names). These are different: a cap, a
# load ceiling and a port are machine tuning, identical on every project until
# someone tunes them, so a default here names no project and hides nothing.
swarm_opt() { local v; v=$(toolkit_cfg "$1" 2>/dev/null) || v=""; printf '%s' "${v:-$2}"; }

# A ticket whose builder asked the owner something: no agent takes it until the answer.
LBL_OWNER_DECISION="${LBL_OWNER_DECISION:-$(swarm_opt labels.ownerDecision needs:owner-decision)}"
SWARM_MIN_CPU_IDLE="${SWARM_MIN_CPU_IDLE:-$(swarm_opt swarm.minCpuIdle 15)}"
SWARM_MAX_LOAD="${SWARM_MAX_LOAD:-$(swarm_opt swarm.maxLoad "")}"
SWARM_IDLE_SAMPLES="${SWARM_IDLE_SAMPLES:-$(swarm_opt swarm.idleSamples 5)}"
SWARM_IDLE_MAX_AGE="${SWARM_IDLE_MAX_AGE:-$(swarm_opt swarm.idleMaxAgeSec 1800)}"
export SWARM_IDLE_SAMPLES SWARM_IDLE_MAX_AGE
SWARM_PORT="${SWARM_PORT:-$(swarm_opt swarm.port 4777)}"
SWARM_LIVE_URL="${SWARM_LIVE_URL:-$(swarm_opt swarm.liveUrl "http://127.0.0.1:$SWARM_PORT/api/agents")}"
SWARM_GH="${SWARM_GH:-gh}"
SWARM_CURL="${SWARM_CURL:-curl}"
# The programme label namespace. `project:` is the kit's own vocabulary — the
# same prefix /project and /standup already read — not a project's name.
SWARM_PROGRAMME_PREFIX="${SWARM_PROGRAMME_PREFIX:-project:}"

# Every read goes through the shared backoff (scripts/gh-batch.sh): once GitHub refuses
# the token for a rate limit, every caller stops asking for a while instead of pressing
# on and keeping the limit, and every builder, shut.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)/gh-batch.sh" || return 1 2>/dev/null || exit 1
swarm_gh()   { gh_call "$@"; }
swarm_curl() { "$SWARM_CURL" "$@"; }

# Epoch seconds. Overridable so a test can sit at a chosen minute instead of
# sleeping through one.
swarm_now() { if [ -n "${SWARM_NOW:-}" ]; then printf '%s' "$SWARM_NOW"; else date +%s; fi; }
swarm_stamp() { swarm_iso "$(swarm_now)"; }

# Is the machine busy: swarm/load.sh, shared with scripts/machine-gate.sh so the
# swarm and the session paths apply one test.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/load.sh" || return 1 2>/dev/null || exit 1
[ -n "$SWARM_MAX_LOAD" ] || SWARM_MAX_LOAD=$(swarm_default_max_load)

swarm_log() { # <logfile> <message…>
  local f="$1"; shift
  mkdir -p "$(dirname "$f")" 2>/dev/null
  printf '%s %s\n' "$(swarm_stamp)" "$*" >> "$f"
}

# swarm_newest_logs <n> <file…> — the n newest of those files, newest first. Never
# `ls -t <glob>`: past ARG_MAX ls is not run, the error is discarded, and every reader
# below sees no log at all (2026-11-11: 13,616 logs, 1.11 MB of names against 1.05 MB).
swarm_newest_logs() {
  local n="$1"; shift
  printf '%s\0' "$@" | perl -0 -e 'my $n = shift;
    my @f = sort { $b->[0] <=> $a->[0] || $a->[1] cmp $b->[1] }
            map { chomp; my @s = stat $_; (@s && -f _) ? [$s[9], $_] : () } <STDIN>;
    $#f = $n - 1 if @f > $n; print "$_->[1]\n" for @f' "$n"
}

# A file's mtime, on either stat, always as digits (0 when unreadable).
swarm_mtime() {
  local m
  m=$(stat -c %Y "$1" 2>/dev/null); case "$m" in ''|*[!0-9]*) m="" ;; esac
  [ -n "$m" ] || { m=$(stat -f %m "$1" 2>/dev/null); case "$m" in ''|*[!0-9]*) m=0 ;; esac; }
  printf '%s' "$m"
}


# THE ACCOUNT A USAGE WALL BELONGS TO. Usage is the plan's, and the plan is the login's: on
# 2026-10-24 the login changed and both hosts held on the old account's wall. So the account
# (orgId, else email, from `claude auth status --json`) is read at most once a minute and kept
# in swarm/.account as "<id>\t<changed-at>\t<checked-at>". Unread, the last known stands.
SWARM_ACCOUNT_FILE="${SWARM_ACCOUNT_FILE:-$SWARM_DIR/.account}"
# swarm_bounded <seconds> <cmd…> — runs it in its own process group and kills the group at the
# limit (exit 124). Stock macOS has no `timeout`, and an alarm on the command alone leaves its
# children holding the pipe open. Every outside call a background job makes goes through a limit.
swarm_bounded() {
  perl -e '$t = shift; $p = fork; die "fork" unless defined $p;
    if ($p == 0) { setpgrp(0, 0); exec @ARGV or exit 127 }
    $SIG{ALRM} = sub { kill "TERM", -$p; sleep 2; kill "KILL", -$p; exit 124 };
    alarm $t; waitpid($p, 0); exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
}
swarm_account() {
  local f="$SWARM_ACCOUNT_FILE" now id was="" ch=0 ck=0 out rc hung
  now=$(swarm_now)
  [ -s "$f" ] && IFS=$'\t' read -r was ch ck < "$f"
  case "$ch" in ''|*[!0-9]*) ch=0 ;; esac; case "$ck" in ''|*[!0-9]*) ck=0 ;; esac
  if [ -z "${SWARM_ACCOUNT:-}" ] && [ -n "$was" ] && [ $(( now - ck )) -lt 60 ]; then printf '%s' "$was"; return 0; fi
  id="${SWARM_ACCOUNT:-}"
  if [ -z "$id" ]; then
    # Unanswered inside the limit, the last known stands, and for a minute nothing asks again:
    # one pass reads the account several times (2026-10-31: one call hung for 1 h 57 min).
    hung=$(cat "$f.hung" 2>/dev/null); case "$hung" in ''|*[!0-9]*) hung=0 ;; esac
    if [ $(( now - hung )) -lt 60 ]; then printf '%s' "$was"; return 0; fi
    out=$(swarm_bounded "${SWARM_ACCOUNT_TIMEOUT:-20}" "${SWARM_CLAUDE_BIN:-claude}" auth status --json 2>/dev/null < /dev/null); rc=$?
    if [ "$rc" = 124 ]; then mkdir -p "$(dirname "$f")" 2>/dev/null; printf '%s\n' "$now" > "$f.hung" 2>/dev/null
    else rm -f "$f.hung"; fi
    id=$(printf '%s' "$out" | jq -r '.orgId // .email // empty' 2>/dev/null)
  fi
  if [ -z "$id" ]; then printf '%s' "$was"; return 0; fi
  [ "$id" = "$was" ] || ch=$now
  mkdir -p "$(dirname "$f")" 2>/dev/null
  printf '%s\t%s\t%s\n' "$id" "$ch" "$now" > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f"
  printf '%s' "$id"
}

# A window that hit the wall: hooks/usage-limit.sh (StopFailure) writes
# $STATE_DIR/usage-hold as `<epoch>\t<text>\t<account>\t`. The limit is the account's, so a
# wall an interactive window hit holds the background jobs too. A reset already passed holds
# nothing, and neither does a hold another account hit, which is moved aside to logs/ with
# one line on stderr.
swarm_usage_hold() {
  local e f="${SWARM_USAGE_HOLD_FILE:-$STATE_DIR/usage-hold}" why
  e=$(swarm_usage_hold_field "$f" 1)
  case "$e" in ''|*[!0-9]*) return 1 ;; esac
  [ "$e" -gt "$(swarm_now)" ] || return 1
  if why=$(swarm_usage_file_hold_stale "$f"); then
    swarm_usage_hold_aside "$f" "$why" >&2
    return 1
  fi
  printf '%s (recorded by a window)' "$(swarm_iso "$e")"
}
# swarm_usage_hold_aside <file> <why> — move a hold that no longer binds to logs/, and say so.
swarm_usage_hold_aside() {
  local f="$1" e to
  e=$(swarm_usage_hold_field "$f" 1)
  to=$(swarm_usage_hold_field "$f" 3); to=$(printf '%s' "${to:-unknown}" | tr -c 'A-Za-z0-9@._-' '_' | cut -c1-80)
  to="$SWARM_LOGS/usage-hold.stale-$to-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$SWARM_LOGS" 2>/dev/null && mv -f "$f" "$to" 2>/dev/null || return 1
  printf 'usage: the usage hold until %s no longer applies — %s; moved aside to %s\n' "$(swarm_iso "$e")" "$2" "$to"
}
# swarm_usage_hold_field <file> <n> — field n of the hold's line; empty when it has no such field.
swarm_usage_hold_field() { head -1 "$1" 2>/dev/null | awk -F'\t' -v n="$2" '{ printf "%s", $n }'; }

# swarm_usage_file_hold_stale <file> — 0, printing why, when the hold names an account and
# this machine is known to be on another one: the owner switched logins, and the old
# account's wall held the new one for days (2026-11-02, 2026-11-03). Account unread: the
# hold stands.
swarm_usage_file_hold_stale() {
  local acct cur
  acct=$(swarm_usage_hold_field "$1" 3); [ -n "$acct" ] || return 1
  cur=$(swarm_account)
  [ -n "$cur" ] && [ "$cur" != "$acct" ] || return 1
  printf 'it was written under account %s and this machine is now on %s' "$acct" "$cur"
}

# ---- the live view -----------------------------------------------------------
# One snapshot, cached for this process, so a pass that asks three questions
# makes one request.
#
# STALE DATA IS NOT AN ANSWER. The snapshot carries the moment it was taken, and
# a view that is still serving a page from twenty minutes ago is describing a
# machine that no longer exists — a set of agents that have since exited, or a
# set that has since started. An answer older than SWARM_STALE_SEC is discarded
# here, which sends every caller down the same path as no answer at all.
SWARM_STALE_SEC="${SWARM_STALE_SEC:-$(swarm_opt swarm.staleSec 120)}"
swarm_snapshot() {
  if [ -z "${_SWARM_SNAP+x}" ]; then
    local raw at age
    raw=$(swarm_curl -s -m 5 "$SWARM_LIVE_URL" 2>/dev/null || true)
    if [ -n "$raw" ]; then
      at=$(printf '%s' "$raw" | jq -r '.at // empty' 2>/dev/null)
      if [ -n "$at" ]; then
        age=$(( $(swarm_now) - $(swarm_epoch "$at") ))
        if [ "$age" -gt "$SWARM_STALE_SEC" ] || [ "$age" -lt -"$SWARM_STALE_SEC" ]; then
          _SWARM_SNAP_STALE="$age"; raw=""
        fi
      fi
    fi
    _SWARM_SNAP="$raw"
  fi
  printf '%s' "$_SWARM_SNAP"
}

# swarm_ticket_live <ticket> — 0 when a build of it is running here.
swarm_ticket_live() { plain_build_live "$STATE_DIR" "$1"; }

# ---- tickets -----------------------------------------------------------------
# A ticket rolled into a batch ticket: the batch's one PR builds it, so nothing starts it alone.
LBL_BATCHED="${LBL_BATCHED:-$(swarm_opt labels.batched status:batched)}"
export LBL_BATCHED
# One open list of small fixes per screen (scripts/polish-list.sh), never one ticket per fix.
LBL_POLISH_LIST="${LBL_POLISH_LIST:-$(swarm_opt labels.polishList polish-list)}"
LBL_SCREEN_PREFIX="${LBL_SCREEN_PREFIX:-$(swarm_opt labels.screenPrefix screen:)}"
export LBL_POLISH_LIST LBL_SCREEN_PREFIX

# The hold: a file whose first line is the reason. While it exists the code sweep starts
# nothing. Written and removed by hand: `echo "<reason>" > "$STATE_DIR/swarm/HOLD"`.
SWARM_HOLD_FILE="${SWARM_HOLD_FILE:-$SWARM_DIR/HOLD}"
swarm_held() { [ -f "$SWARM_HOLD_FILE" ] || return 1; head -1 "$SWARM_HOLD_FILE"; }

export SWARM_DIR SWARM_HOLD_FILE SWARM_LOGS SWARM_MIN_CPU_IDLE SWARM_MAX_LOAD SWARM_PORT SWARM_LIVE_URL
export SWARM_GH SWARM_CURL SWARM_PROGRAMME_PREFIX SWARM_TOKEN_FILE SWARM_STALE_SEC LBL_OWNER_DECISION
