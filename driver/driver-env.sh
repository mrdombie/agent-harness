#!/usr/bin/env bash
# driver-env.sh — the one place the driver resolves WHERE things are and HOW it
# reaches the outside world.
#
#   . "$KIT_ROOT/driver/driver-env.sh" || exit 1
#
# It sits on swarm/swarm-env.sh rather than beside it. The swarm layer already
# resolves the state dir, the project's labels, the GitHub seam and the clock,
# and a second copy of that resolution is a second thing to keep in step — the
# drift this whole epic exists to remove.
#
# Sets, on top of everything swarm-env.sh sets:
#   DRIVER_DIR       per-ticket run records: $STATE_DIR/driver/<ticket>
#   DRIVER_BRIEFS    the AI step briefs (owned by the briefs ticket, read here)
#   DRIVER_SCHEMAS   $DRIVER_BRIEFS/schemas — the JSON each brief must return
#   DRIVER_VALIDATE  briefs/validate.sh — the one thing that reads a whole schema
#   DRIVER_STEPS     the fixed order, one name per step
#   DRIVER_MAX_BUILD_TRIES   red-before-green attempts before the ticket parks (5)
#   DRIVER_PLAN_FEATURES_MAX items a feature list may have before the plan is asked, once,
#                            to fold them (plan.featuresMax, 6; 0 is no limit)
#   DRIVER_MAX_REVIEW_ROUNDS review passes per change (review.maxRounds, 2); only the first
#                            always calls the model (steps/review.sh)
#
# The seams, each overridable so a test points it at a recorder:
#   DRIVER_CLAUDE    the agent runner   (default: claude)
#   SWARM_GH         the GitHub CLI     (inherited from swarm-env)
#
# Exit codes are the driver's whole control flow, so they are named once here and
# nowhere else:
#   0  the step finished
#   20 the step asked a question — the ticket parks with it
#   21 the brief named a Skill and the run log does not contain that Skill call
#   22 the answer did not meet its contract, or the contract could not be read
#   23 there is no brief for this step
#   24 a refusal gate said no
#   25 a command outran its time limit — a hang is not a failure to retry
#   30 the reviewer found a Critical or a Major — go back to the build step
_driver_self="${BASH_SOURCE[0]}"
. "$(cd "$(dirname "$_driver_self")/../swarm" && pwd)/swarm-env.sh" || return 1 2>/dev/null || exit 1
DRIVER_HOME="$(cd "$(dirname "$_driver_self")" && pwd)"
unset _driver_self

DRIVER_DIR="${DRIVER_DIR:-$STATE_DIR/driver}"
DRIVER_BRIEFS="${DRIVER_BRIEFS:-$KIT_ROOT/briefs}"
DRIVER_SCHEMAS="${DRIVER_SCHEMAS:-$DRIVER_BRIEFS/schemas}"
# The validator is the kit's, not the briefs directory's. DRIVER_BRIEFS is a seam
# a fixture points at a temp dir holding only the briefs it wrote, so resolving
# the validator through it would have made it absent in every test — and an absent
# validator that read as "nothing to check" is the failure this whole call exists
# to end. It is separately overridable so a test can hand over one that refuses.
DRIVER_VALIDATE="${DRIVER_VALIDATE:-$KIT_ROOT/briefs/validate.sh}"
mkdir -p "$DRIVER_DIR" 2>/dev/null || true

# The order. It is a list, not a set: "runs the steps in order" is the guarantee,
# and the orchestrator walks exactly this.
# `fix` sits after `build` because a rework rewinds to it, and a step that is
# conditionally skipped reports exactly like a step that passed — so it is in the
# order on every pass and is a no-op with nothing said back to it.
#
# `compare` sits BEFORE the gates, not after. Its contract lets the step answer
# `fixed: true`, which means it edited the tree; placed after `self-check` that
# edit is never linted, typechecked or tested, and the change ships behind gates
# that ran on the code before it. A render run on a branch whose gates then go red
# is the cheaper mistake.
#
# `self-check` sits AFTER the review, so the project's whole set runs ONCE, on the
# finished branch (the owner, 2026-12-07). It used to sit before it, so the set ran
# after the build and again after every review fix round: a median 2 runs a ticket,
# 3 or more on 92 of 191, each a median 5.7 minutes on the origin project, with CI
# running it once more. A red there goes to fix and the set runs again, which is the
# only second run. A writing session cannot run it at all (hooks/whole-set-once.sh).
DRIVER_STEPS="${DRIVER_STEPS:-start size plan build fix compare review self-check record ship}"
# THE QUICK ROUTE (steps/size.sh): a ticket sized quick walks this order instead, once
# size has said so. One agent session edits, commits and runs the gates; one review;
# ship opens the PR. A diff bigger than its size goes back to the full order from plan.
DRIVER_QUICK_STEPS="${DRIVER_QUICK_STEPS:-start size quick review ship}"

# Five tries, then park — the number in the approved design's flowchart.
DRIVER_MAX_BUILD_TRIES="${DRIVER_MAX_BUILD_TRIES:-5}"
# Review rounds: a project fact (review.maxRounds), 2 when unset or not a whole number.
DRIVER_MAX_REVIEW_ROUNDS="${DRIVER_MAX_REVIEW_ROUNDS:-$(toolkit_cfg review.maxRounds 2>/dev/null)}"
case "$DRIVER_MAX_REVIEW_ROUNDS" in ''|*[!0-9]*|0) DRIVER_MAX_REVIEW_ROUNDS=2 ;; esac
# A feature list past this many items is sent back once to be folded (plan.featuresMax, 6).
DRIVER_PLAN_FEATURES_MAX="${DRIVER_PLAN_FEATURES_MAX:-$(toolkit_cfg plan.featuresMax 2>/dev/null)}"
case "$DRIVER_PLAN_FEATURES_MAX" in ''|*[!0-9]*) DRIVER_PLAN_FEATURES_MAX=6 ;; esac
export DRIVER_PLAN_FEATURES_MAX
# Red gates in the branch's own diff go back to fix this many times before a park.
DRIVER_MAX_GATE_FIXES="${DRIVER_MAX_GATE_FIXES:-3}"

DRIVER_CLAUDE="${DRIVER_CLAUDE:-claude}"

# Where a question about the ticket's shape parks: the PM's label, never the owner's
# hold. The project's labels.pmDecision, else status:pm-decision.
DRIVER_PM_LABEL="${DRIVER_PM_LABEL:-${LBL_PM_DECISION:-status:pm-decision}}"

# driver_own_install <tree> — the tree's own install, never a link to a shared one
# (scripts/builder-install.sh says how: a copy-on-write clone of the stored install for
# its lockfile, else an install). Its narration goes to stderr: callers sit inside
# command substitutions. --fresh installs and never clones the store. 0 installed, or
# nothing to install · 1 it failed.
driver_own_install() {
  bash "$KIT_ROOT/scripts/builder-install.sh" "$@" >&2
}

# driver_refresh_install <tree> — machine setup before anything reads the tree's install:
# rebuilt only when the tree's lockfile or package.json files moved since it was built.
# A merge of the trunk brings new packages, and nothing else re-runs the install.
# 0 up to date, rebuilt, or nothing to do · 1 the rebuild failed.
driver_refresh_install() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 0
  bash "$KIT_ROOT/scripts/builder-install.sh" --if-stale "$1" >&2
}

# driver_dev_start <tree> — the tree's dev server, started by the driver in a process
# group of its own (scripts/builder-dev.sh); prints its URL. 1 when the project has none.
driver_dev_start() { bash "$KIT_ROOT/scripts/builder-dev.sh" start "$1" 2>/dev/null; }
# driver_dev_stop <tree> — that server and everything it started; never a peer's.
driver_dev_stop() { [ -n "${1:-}" ] && [ -d "$1" ] || return 0; bash "$KIT_ROOT/scripts/builder-dev.sh" stop "$1" >&2; }

DRIVER_OK=0
DRIVER_E_QUESTION=20
DRIVER_E_NO_SKILL=21
DRIVER_E_SCHEMA=22
DRIVER_E_NO_BRIEF=23
DRIVER_E_REFUSED=24
DRIVER_E_TIMEOUT=25
# NOT THE TICKET'S FAULT, SO NEVER A PARK: a park is never retried.
DRIVER_E_UNREAD=26    # GitHub could not be read, after retries: nothing was decided
DRIVER_E_USAGE=27     # a model step hit the plan's usage limit
DRIVER_E_REQUEUE=28   # build-ticket's own exit: back on the queue, no label, no park
DRIVER_E_BUSY=29      # another run on this host holds the ticket's claim
DRIVER_E_REWORK=30
DRIVER_E_HAS_PR=31    # start found an open PR this run did not build: nothing is built beside it, no park (34 is retired)
DRIVER_E_NOOP=32      # a step found nothing owed (a ticket split before it built): the run ends clean, exit 0
DRIVER_E_MACHINE=33   # a model call failed with an API error, twice: the machine, never a question
DRIVER_E_ELSEWHERE=36 # start read a repo:<name> label for a repo this project does not build: nothing is claimed or cut here, no park
DRIVER_E_UPSIZE=35   # the quick change is bigger than its size: the run goes on along the full route, from plan

# driver_gh_read <command…> — a GitHub read, tried DRIVER_LOOKUP_TRIES times with a
# growing pause. One failed read parked a ticket for good on 2026-10-18.
# A shared backoff ending within DRIVER_BACKOFF_WAIT_MAX_SEC (120) is slept out and
# costs no try, up to DRIVER_BACKOFF_WAITS (5) times: three 5-second tries inside a
# 60-second backoff all fail at once, and that ended 36 of 124 builds at start.
# A read held for the hourly allowance (gh_call's GH_WAIT with the budget low) is
# waited out the same way, to the reset, up to DRIVER_BUDGET_WAITS (8) sleeps of
# GH_BUDGET_WAIT_MAX_SEC: a spent allowance is never "no pull request" and never a park.
driver_gh_read() {
  local n=0 waits=0 bwaits=0 out rc
  while :; do
    out=$("$@"); rc=$?
    if [ "$rc" -eq 0 ]; then printf '%s' "$out"; return 0; fi
    if [ "$waits" -lt "${DRIVER_BACKOFF_WAITS:-5}" ] && gh_backoff_active >/dev/null \
       && gh_backoff_wait "${DRIVER_BACKOFF_WAIT_MAX_SEC:-120}"; then
      waits=$((waits+1)); continue
    fi
    if [ "$rc" -eq "${GH_WAIT:-75}" ] && [ "$bwaits" -lt "${DRIVER_BUDGET_WAITS:-8}" ] && gh_budget_wait; then
      bwaits=$((bwaits+1)); continue
    fi
    n=$((n+1))
    [ "$n" -lt "${DRIVER_LOOKUP_TRIES:-3}" ] || return 1
    sleep $(( ${DRIVER_LOOKUP_RETRY_SEC:-5} * n ))
  done
}

# driver_gh_write <command…> — a GitHub write retried only when GitHub itself failed: a 5xx,
# a timeout or a dropped connection, DRIVER_WRITE_TRIES (4) times with a growing pause
# (DRIVER_WRITE_RETRY_SEC, 10: 10 s, 20 s, 30 s). A refusal (403, 404, 422: permission,
# protected base, validation) is final at once, as before. Two finished builds parked at
# ship in ten minutes on 2026-11-25 when one pull-request write met a GitHub 502.
driver_gh_write() {
  local n=0 rc err
  err=$(mktemp "${TMPDIR:-/tmp}/driver-gh-write.XXXXXX") || { "$@"; return; }
  while :; do
    "$@" 2>"$err"; rc=$?
    if [ "$rc" -eq 0 ]; then rm -f "$err"; return 0; fi
    n=$((n+1))
    if [ "$n" -ge "${DRIVER_WRITE_TRIES:-4}" ] \
       || ! grep -qiE 'HTTP 5[0-9][0-9]|\b50[0-9]\b|bad gateway|service unavailable|gateway time-?out|timed? ?out|connection (reset|refused)|unexpected EOF|i/o timeout' "$err"; then
      cat "$err" >&2; rm -f "$err"; return "$rc"
    fi
    sleep $(( ${DRIVER_WRITE_RETRY_SEC:-10} * n ))
  done
}

# THE TICKET, READ ONCE PER RUN UNTIL A MODEL STEP RUNS. One token serves every builder,
# and a start read its own ticket 7 times over (2026-10-27). build-ticket opens a copy
# for its run (driver_ticket_snap_open); the first read fills it with every field below,
# and start, the claim, size and the first step's facts read that. A model step with
# tools can change the ticket, so its call drops the copy and later reads go to GitHub.
DRIVER_TICKET_FIELDS=number,title,body,labels,state,closedByPullRequestsReferences
driver_ticket_snap_file() { printf '%s/%s/ticket-snap.json' "$DRIVER_DIR" "$1"; }
driver_ticket_snap_open() { # <ticket> — only for a process that exported DRIVER_TICKET_SNAP_RUN
  local f; f=$(driver_ticket_snap_file "$1")
  [ -n "${DRIVER_TICKET_SNAP_RUN:-}" ] || return 0
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  rm -f "$f"; printf '%s\n' "$DRIVER_TICKET_SNAP_RUN" > "$f.open" 2>/dev/null || true
}
driver_ticket_snap_drop() { local f; f=$(driver_ticket_snap_file "$1"); rm -f "$f" "$f.open"; }
# The copy, when this run has one open: a marker left by another run is not ours.
_driver_ticket_snap_live() {
  [ -n "${DRIVER_TICKET_SNAP_RUN:-}" ] && [ "$(cat "$1.open" 2>/dev/null)" = "$DRIVER_TICKET_SNAP_RUN" ]
}
# driver_ticket_view <ticket> <fields> [jq] — what `gh issue view <ticket> --json <fields>
# [-q <jq>]` answers, from the run's copy while one is open. Non-zero when unreadable.
driver_ticket_view() {
  local t="$1" fields="$2" q="${3:-}" f j
  f=$(driver_ticket_snap_file "$t")
  if ! _driver_ticket_snap_live "$f"; then
    if [ -n "$q" ]; then swarm_gh issue view "$t" --repo "$REPO_SLUG" --json "$fields" -q "$q"
    else swarm_gh issue view "$t" --repo "$REPO_SLUG" --json "$fields"; fi
    return
  fi
  if [ ! -s "$f" ]; then
    j=$(swarm_gh issue view "$t" --repo "$REPO_SLUG" --json "$DRIVER_TICKET_FIELDS") || return 1
    printf '%s' "$j" | jq -e 'type == "object"' >/dev/null 2>&1 || return 1
    printf '%s\n' "$j" > "$f.tmp" && mv "$f.tmp" "$f" || return 1
  fi
  if [ -n "$q" ]; then jq -r "$q" "$f"
  else jq -c --arg k "$fields" '($k | split(",")) as $w | with_entries(select(.key as $x | $w | index($x)))' "$f"; fi
}
# driver_critic_labels [ticket] — its labels, ","-joined, for the release critic switch
# (release_critic_paused and friends); DRIVER_TICKET when none is named. Nothing, and no
# read, unless review.judge.duringReleaseLabels lists any; a failed read keeps the critic.
driver_critic_labels() {
  local t="${1:-${DRIVER_TICKET:-}}" l
  [ -n "$t" ] && declare -F release_critic_scoped >/dev/null 2>&1 && release_critic_scoped || return 0
  l=$(driver_gh_read driver_ticket_view "$t" labels '[.labels[]?.name] | join(",")' 2>/dev/null) || l="$RELEASE_LABELS_UNREAD"
  printf '%s' "$l"
}

# driver_ticket_snap_labels <ticket> <labels, one a line> — the copy after this run's own label write.
driver_ticket_snap_labels() {
  local f; f=$(driver_ticket_snap_file "$1")
  _driver_ticket_snap_live "$f" && [ -s "$f" ] || return 0
  jq --arg l "$2" '.labels = [$l | split("\n")[] | select(length > 0) | {name: .}]' "$f" > "$f.tmp" \
    && mv "$f.tmp" "$f" || rm -f "$f" "$f.tmp"
}

# driver_say <message…> — one line on stdout and one in the ticket's own log, so
# a run that scrolled past is still readable afterwards.
driver_say() {
  printf '%s\n' "$*"
  [ -n "${DRIVER_TICKET:-}" ] || return 0
  mkdir -p "$DRIVER_DIR/$DRIVER_TICKET" 2>/dev/null
  printf '%s %s\n' "$(swarm_stamp)" "$*" >> "$DRIVER_DIR/$DRIVER_TICKET/log"
}

driver_opt_early() { local v; v=$(toolkit_cfg "$1" 2>/dev/null) || v=""; printf '%s' "${v:-$2}"; }

# A step runs `claude -p` with no one to answer a permission prompt, so it needs a
# mode that lets the build step edit and commit — the claim spawner runs `auto`.
DRIVER_PERMISSION_MODE="${DRIVER_PERMISSION_MODE:-$(driver_opt_early driver.permissionMode auto)}"
# Tools no step calls, left out of every step's context: a headless step has no one
# to ask, plan with or notify, and schedules nothing. Space-separated; empty keeps
# every tool. Skill, the subagent tools, Bash and the file tools are never listed —
# the briefs depend on them.
DRIVER_DISALLOWED_TOOLS="${DRIVER_DISALLOWED_TOOLS-$(driver_opt_early driver.disallowedTools 'Workflow WebSearch NotebookEdit CronCreate CronDelete CronList Monitor ScheduleWakeup RemoteTrigger PushNotification EnterWorktree ExitWorktree EnterPlanMode ExitPlanMode AskUserQuestion')}"
# THE TOOLS A STEP LOADS, BY ALLOWLIST. Every tool schema is re-sent on every call of
# every step, and across the 27 transcripts of trial 3 (2026-09-30) the steps only
# ever called these eight — plus StructuredOutput, which --json-schema adds itself.
# Loading the rest cost ~14k tokens a call (60,028 → 46,227 measured, same prompt).
# A step may narrow it in briefs/facts.json (`steps.<step>.tools`); `driver.tools`
# sets the default; "default" loads Claude Code's whole set, as before (#11172).
DRIVER_TOOLS="${DRIVER_TOOLS-$(driver_opt_early driver.tools 'Bash Read Edit Write Grep Glob Skill Agent')}"
# THE PROJECT'S INSTRUCTION FILES ARE READ ON DEMAND, NOT PRELOADED. Auto-loaded,
# the origin project's CLAUDE.md + AGENTS.md were ~17k tokens on every call of every step; the
# brief already carries the project's facts. "preload" restores the old behaviour.
DRIVER_PROJECT_INSTRUCTIONS="${DRIVER_PROJECT_INSTRUCTIONS-$(driver_opt_early driver.projectInstructions on-demand)}"
# A STEP NEVER LOADS THE OPERATOR'S OWN MEMORY. The user-level CLAUDE.md holds the PM's and
# the owner's rules, which no step uses: 30.7 KB, 19,526 → 8,502 starting tokens a call
# measured. It is excluded by path, so user settings, the plugin and its hooks still load.
# "load" restores it (driver.userMemory).
DRIVER_USER_MEMORY="${DRIVER_USER_MEMORY-$(driver_opt_early driver.userMemory skip)}"
# A STEP LOADS WHAT ITS LAUNCH NAMES, NOT WHAT THE MACHINE HAS. A step used to start under
# the settings of whoever was logged in on the machine it ran on. Read from a build's own
# start record on the origin project: 23 plugins, 139 skills, 25 agents, the operator's
# output style, memory folder and effort levels, where the briefs name five skills. A step
# now loads the project's settings only, and the launch adds the plugins behind the skills
# that step's brief declares (briefs/facts.json, `steps.<step>.skills`), so the project's
# own skills, agents and hooks reach it as before and a second machine starts the same
# session. "all" loads every source again, as before (driver.settingSources).
DRIVER_SETTING_SOURCES="${DRIVER_SETTING_SOURCES-$(driver_opt_early driver.settingSources project,local)}"
# THE STANDING RULES RIDE IN THE LAUNCH. The SessionStart hook hands them to a session as
# hook output, and Claude Code keeps hook output over a size in a file and sends the first
# 2 KB: read on the origin project, 299 of 300 builder sessions held the cut copy and none
# opened the file. In the system prompt they arrive whole and stay through a compaction;
# the hook stands down for a step whose launch carried them (HARNESS_RULES_IN_LAUNCH).
# "hook" leaves them to the hook, as before (driver.standingRules).
DRIVER_STANDING_RULES="${DRIVER_STANDING_RULES-$(driver_opt_early driver.standingRules launch)}"
# THE EFFORT A STEP ASKS FOR. It came from the operator's settings, per model (on the
# origin machine: high for the thinking model, medium for the writing one). A step that
# loads project settings only would take the session's default instead, so the launch
# names it: a step on the thinking model asks for the first, any other step the second.
# Empty names none. DRIVER_STEP_EFFORT_<STEP> sets one step outright.
DRIVER_THINK_EFFORT="${DRIVER_THINK_EFFORT-$(driver_opt_early driver.effort.think high)}"
DRIVER_WRITE_EFFORT="${DRIVER_WRITE_EFFORT-$(driver_opt_early driver.effort.write medium)}"

# driver_bounded <seconds> <command> — run a command with a ceiling on its life.
#
# NOTHING ELSE BOUNDS A STEP THAT NEVER RETURNS. The orchestrator bounds a step that
# keeps saying "go back", and the build step bounds its own retries, but a command that
# hangs is outside both: no park, no refusal, the claim held and the worktree pinned —
# the one state the whole design exists to make impossible. And the build step's command
# comes from the MODEL, so a reported watch-mode runner (`vitest` without `run`,
# `jest --watch`, a dev server) hangs the run for ever on an answer that looks perfectly
# reasonable.
#
# Returns 124 on a timeout, which is the conventional code and is what a caller names
# its refusal from. A command that genuinely exits 124 is indistinguishable; that is the
# cost of having a bound at all.
#
# IT KILLS THE PROCESS GROUP, not just the command. `exec` plus a bare alarm terminates
# the shell and orphans its children, so a watch-mode runner carries on inside the ticket
# worktree after the bound has "held" — and the worktree is then removed from under a
# live process. The child gets its own group and the group is signalled.
#
# `timeout` is GNU coreutils and is not on a stock mac, so perl is the portable one.
# Neither available: run it unbounded and SAY SO, because a bound nobody applied must not
# read like one that held.
DRIVER_CMD_TIMEOUT="${DRIVER_CMD_TIMEOUT:-$(driver_opt_early cmdTimeout 900)}"

# driver_warn_unbounded — say ONCE, through the ticket's own log, that the configured
# time limit is not a number and therefore bounds nothing. driver_bounded also warns, but
# a caller that redirects the command's output (self-check writes each gate to a file)
# captures that warning into the file nobody is reading yet. This one goes where the
# operator is looking.
driver_check_timeout() {
  case "${DRIVER_CMD_TIMEOUT:-}" in
    ''|*[!0-9]*|0)
      driver_say "⚠ the configured time limit is '${DRIVER_CMD_TIMEOUT:-}', which is not a number of seconds, so commands run UNBOUNDED — set cmdTimeout to a whole number."
      return 1 ;;
  esac
  return 0
}

driver_bounded() { # <seconds> <command>
  local secs cmd rc
  # One name per line. bash expands the whole `local` command before assigning any of
  # it, so `local secs="${1:-$X}" cmd="$2"` with $2 unset aborts on the SECOND word
  # under `set -u` before the first default is ever applied.
  secs="${1:-}"
  cmd="${2:-}"
  # BASH, NOT /bin/sh. Agents write commands in bash; on Linux /bin/sh is dash, which
  # rejects arrays, [[ ]] and process substitution, and a refused command read as a
  # failing test sent builds round the rework loop. DRIVER_SHELL overrides.
  local DRIVER_SHELL="${DRIVER_SHELL:-$(command -v bash || echo /bin/sh)}"
  [ -n "$secs" ] || secs="$DRIVER_CMD_TIMEOUT"
  # A NON-NUMBER IS NOT A CEILING. perl reads `alarm "15m"` as `alarm 0`, which CANCELS
  # the alarm — so an operator writing "15m" or "900s" in the config silently removes
  # every bound in the driver. Refuse to pretend: run it, and say the bound is not there.
  case "$secs" in
    ''|*[!0-9]*|0)
      echo "driver: '$secs' is not a number of seconds, so '$cmd' runs UNBOUNDED — set cmdTimeout to a whole number of seconds." >&2
      "$DRIVER_SHELL" -c "$cmd"; return $? ;;
  esac
  if command -v perl >/dev/null 2>&1; then
    perl -e '
      my $secs = shift; my @cmd = @ARGV;
      my $pid = fork;
      if (!defined $pid) { exit 127 }
      if ($pid == 0) { setpgrp(0, 0); exec @cmd; exit 127 }
      $SIG{ALRM} = sub { kill("TERM", -$pid); sleep 1; kill("KILL", -$pid); exit 124 };
      alarm $secs;
      waitpid($pid, 0);
      my $st = $?;
      alarm 0;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$DRIVER_SHELL" -c "$cmd"
    rc=$?
  elif command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$DRIVER_SHELL" -c "$cmd"; rc=$?
  else
    echo "driver: neither perl nor timeout is available, so '$cmd' runs UNBOUNDED" >&2
    "$DRIVER_SHELL" -c "$cmd"; rc=$?
  fi
  return "$rc"
}

# driver_run_project <seconds> <command> — one of the PROJECT's own commands (a gate,
# a test, a typecheck), bounded, and run as CI runs it: without the kit's HARNESS_*
# pins. A launcher exports HARNESS_CFG_PATH so the kit reads the right config; a
# project test that builds its own fixture config reads that same variable first and
# fails on a change that is fine.
#
# AND WITHOUT THE BUILD RUN'S OWN STATE. The driver exports where its run lives (RUNS_DIR,
# SWARM_DIR, SWARM_LOGS, DRIVER_DIR, STATE_DIR, KIT_ROOT, the repo and its labels) for its
# own scripts. A project whose tests run those same scripts read every one of them: a suite
# of this kit, proved in a clone, walked the build machine's 5,274 run records on each tick
# it started and did not finish in an hour (245 s by itself), and ran the installed kit's
# code where it meant the tree's. So the command's environment carries none of it: the
# names below, and every COORDINATOR_*, COORD_*, SWARM_*, DRIVER_*, CLAIM_*, LBL_* and
# GIT_* variable, are taken out of what the command inherits. The driver's own shell keeps
# them; what a person exported for the project (a token, a PATH) is left alone.
DRIVER_PROJECT_ENV_DROP="STATE_DIR KIT_ROOT REPO_ROOT MAIN_REPO SUPPORT_REPO PROGRAMMES_DIR CL RUNS_DIR QUEUE REPO_SLUG ISSUE_SLUG ISSUE_REF INTEGRATION_BRANCH BRANCH_PREFIX DESIGN_KIT STATUS_PREFIX HOLD_LABEL DECISION_LABELS FINDING_CLASS PR_RED_REQ_FILE"
driver_run_project() { # <seconds> <command>
  (
    for _v in $(env | sed -n 's/^\(HARNESS_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$_v"; done
    for _v in $DRIVER_PROJECT_ENV_DROP $(env | sed -n -E 's/^((COORDINATOR|COORD|SWARM|DRIVER|CLAIM|LBL|GIT)_[A-Za-z0-9_]*)=.*/\1/p'); do
      export -n "$_v" 2>/dev/null || true
    done
    unset _v
    driver_bounded "$@"
  )
}

# driver_prepare_worktree <tree> — this project's per-checkout setup, in a freshly
# created tree. Sets DRIVER_PREPARE_WHY and returns 1 when a command fails.
#
# Its own node_modules and a copy of the hook shims are not the whole of what a
# worktree needs. Measured on the 2026-09-27 trial, every push from a driver
# worktree was refused:
#
#   ✗ pre-push blocked: the prompt-template hash does not describe the prompt sources.
#       Error: Cannot find module '@/generated/prisma/client'
#
# The generated database client is gitignored and per-checkout, so a fresh worktree
# has none and every hook importing it dies. The kit cannot know what a project
# generates, so the project says: `worktree.prepare` in harness.json, a list of
# commands. Absent is normal and skipped.
#
# It runs in the START step's tree, the one the build session runs its tests in. A test
# command resolving through a generated artifact that was never made exits 127 there.
DRIVER_PREPARE_WHY=""
# driver_signoff_refusal <ticket> <output> — 0, with the owner's park note set, when
# the sign-off guard refused: the owner signed these screens and the change moves them.
driver_signoff_refusal() {
  grep -q 'sign-off comes last' "$2" 2>/dev/null || return 1
  driver_state_set "$1" park_note "Needs the owner: this PR's screens were signed off and this build changes them after that ($(driver_signoff_line "$2")). Either the change becomes a follow-up ticket, or it is a fix the PR cannot merge without and its commit says pixel-change-after-signoff: <why>, which puts the hold back on for the owner to sign again."
}
driver_signoff_line() { grep -m1 'sign-off comes last' "$1" 2>/dev/null | sed 's/^[^A-Za-z]*pre-push blocked: //' | cut -c1-300; }

# driver_gates_local_only — 0 when harness.json says `gates.localOnly: true`.
driver_gates_local_only() {
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 1
  jq -e '((.gates // {}) | type) == "object" and .gates.localOnly == true' "$HARNESS_CFG" >/dev/null 2>&1
}

# driver_gates_local_set — 0 when the project's `gates.local` is THE local set. Then
# self-check runs it alone and CI runs the rest once.
#
# SAID, NOT INFERRED. `gates.localOnly: true` makes a non-empty `gates.local` the set
# on its own word, whatever `gates.changed` holds: inferring it from the two lists
# flipped the mode off when a project dropped its test command from the local list
# but kept it in the changed list other tools read, and self-check then ran the
# changed list, tests and all. Without the setting the inference stands: a list
# holding every `gates.changed` command, or with no changed list beside it, is the
# set; one that leaves the changed list out is the older whole-app form.
driver_gates_local_set() {
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 1
  jq -e '(.gates // {}) as $g
         | (($g | type) == "object") and (($g.local | type) == "array") and (($g.local | length) > 0)
           and (($g.localOnly == true)
                or (($g.changed // null) == null)
                or ((($g.changed | type) == "array") and ((($g.changed - $g.local) | length) == 0)))' \
    "$HARNESS_CFG" >/dev/null 2>&1
}

# driver_gate_rows — the gates self-check runs, one `name<TAB>command` per line on
# stdout, from whichever shape harness.json wrote; sets DRIVER_GATE_ROWS_FROM to
# local|changed|legacy. rc 1 when there is no row. A non-string legacy value is kept
# as an empty command so the caller's empty-gate refusal counts it by name.
driver_gate_rows() {
  DRIVER_GATE_ROWS_FROM=""
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 1
  local rows="" from=""
  if driver_gates_local_set; then
    from=local
  elif [ "$(jq -r '(.gates.changed // null) | type' "$HARNESS_CFG" 2>/dev/null)" = "array" ]; then
    from=changed
  elif [ "$(jq -r '(.gates.local // null) | type' "$HARNESS_CFG" 2>/dev/null)" = "array" ]; then
    from=local
  else
    from=legacy
  fi
  case "$from" in
    local|changed)
      rows=$(jq -r --arg f "$from" '.gates[$f] | to_entries[] | "\($f) \(.key + 1)\t\(.value)"' "$HARNESS_CFG" 2>/dev/null) ;;
    legacy)
      rows=$(jq -r '.gates | del(.prePush, .ratchets, .localOnly) | to_entries[] | "\(.key)\t\(if (.value | type) == "string" then .value else "" end)"' "$HARNESS_CFG" 2>/dev/null) ;;
  esac
  [ -n "$rows" ] || return 1
  DRIVER_GATE_ROWS_FROM=$from
  printf '%s\n' "$rows"
}

# driver_gates_reads_local — 0 when self-check runs gates.local: it is the local set, or
# the project names no gates.changed list and gates.local is a non-empty list.
driver_gates_reads_local() {
  driver_gates_local_set && return 0
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 1
  jq -e '((.gates.changed // null) | type) != "array" and ((.gates.local // null) | type) == "array" and (.gates.local | length) > 0' "$HARNESS_CFG" >/dev/null 2>&1
}

# driver_cmd_ci_only <command> — 0 under `gates.localOnly` when <command> is one of
# `gates.changed` that `gates.local` leaves out (a test:changed, a whole suite): CI's to
# run once, and no step here runs it or hands it on. #13044 (2026-10-23): a fix round was
# handed a test:changed red the local set never runs, re-ran it, and parked on a test red
# on develop itself.
driver_cmd_ci_only() {
  driver_gates_local_only || return 1
  jq -e --arg c "$1" '
    def t: if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;
    ($c | t) as $c
    | ([(.gates.local // [])[]? | t] | index($c)) == null
      and any((.gates.changed // [])[]? | t; . as $g | $g != "" and ($c == $g or ($c | startswith($g + " "))))' "$HARNESS_CFG" >/dev/null 2>&1
}

# driver_cmd_local <command> — 0 when <command> is one of `gates.local`, read trimmed.
# Under `gates.localOnly` it is the only shell line a step may run as a check: a ratchet,
# a check script, a test:changed or verify:push named anywhere else is CI's.
driver_cmd_local() {
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 1
  jq -e --arg c "$1" '
    def t: if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;
    ($c | t) as $c | $c != "" and ([(.gates.local // [])[]? | t] | index($c)) != null' "$HARNESS_CFG" >/dev/null 2>&1
}

# driver_local_gates_head <ticket> <tree> — the tree's head when self-check's local set
# passed on it, or on a head with the same files (a verdict trailer is an empty commit);
# nothing otherwise. The push hands it to the project's pre-push as
# HARNESS_LOCAL_GATES_HEAD, so a hook that honours it runs nothing twice. Whenever
# self-check ran gates.local and it passed, whether or not it is the whole local set.
driver_local_gates_head() {
  local g h
  driver_gates_reads_local || return 0
  g=$(driver_state_get "$1" local_gates_head); [ -n "$g" ] || return 0
  h=$(git -C "$2" rev-parse HEAD 2>/dev/null) || return 0
  [ "$g" = "$h" ] || git -C "$2" diff --quiet "$g" "$h" -- 2>/dev/null || return 0
  printf '%s' "$h"
}

# _driver_trunk_prepush <tree> — the trunk's pre-push, written beside the tree's hook
# dispatcher, when the tree's own .husky/pre-push never reads HARNESS_LOCAL_GATES_HEAD
# and the trunk's does. Nothing otherwise.
_driver_trunk_prepush() {
  local wt="$1" f gd
  [ -f "$wt/.husky/pre-push" ] || return 1
  grep -q HARNESS_LOCAL_GATES_HEAD "$wt/.husky/pre-push" 2>/dev/null && return 1
  gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) && [ -n "$gd" ] || return 1
  f="$gd/harness-trunk-pre-push"
  git -C "$wt" show "origin/$INTEGRATION_BRANCH:.husky/pre-push" > "$f.tmp" 2>/dev/null \
    && grep -q HARNESS_LOCAL_GATES_HEAD "$f.tmp" && mv -f "$f.tmp" "$f" || { rm -f "$f.tmp"; return 1; }
  printf '%s' "$f"
}

# driver_push <ticket> <tree> <branch> <slot> — push the branch, keeping what the
# project's pre-push said. A refused push used to be `>/dev/null 2>&1`: the park
# said "read its own output" and that output existed nowhere, so the one line that
# named the failing check had to be got by re-running the push by hand (#10955,
# trial 3). The whole output goes to steps/<slot>-push.out; DRIVER_PUSH_WHY is the
# lines that say no (✗, error:, fatal:), joined, for the log and the park note.
#
# BASE-RED: DRIVER_PUSH_BASE_RED=1 names the head itself — every check the hook refused
# it on is red on the trunk commit it merged too (ship.sh _driver_ship_base_red).
#
# THE HOOK THE TRUNK CARRIES, when the branch's own copy predates the skip. git runs the
# pre-push from the branch's checkout, so a branch cut before its project's hook learned
# HARNESS_LOCAL_GATES_HEAD ran the old full suite on a head gates.local passed on, and
# was refused on checks red on the trunk itself (#13480, 2026-10-22). With a head to name
# and a trunk hook that reads it, HARNESS_PREPUSH_SCRIPT points the dispatcher at that one.
#
# THE PARK ESCAPE. A park's push of a draft branch carries `<name>=1` (PARK_PUSH by
# default, `driver.parkPushEnv` to rename it), which a project's pre-push may honour
# by skipping the quality gates work-in-progress fails by definition. Without it a
# red check refused every park push and the work stayed in a local bundle — seven
# times on 2026-10-17. Every other slot, and a park of a trunk, strips it: inherited
# from the shell, it would wave a ship past the gates it exists to pass.
driver_push() {
  local t="$1" wt="$2" branch="$3" slot="$4" f rc=0 esc tr
  f="$(driver_state_dir "$t")/steps/$slot-push.out"
  mkdir -p "$(dirname "$f")"
  local penv=(env -u PARK_PUSH -u HARNESS_LOCAL_GATES_HEAD -u HARNESS_PREPUSH_SCRIPT) lg="" th=""
  esc=$(driver_opt driver.parkPushEnv PARK_PUSH)
  if [[ "$esc" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    penv+=(-u "$esc")
    if [ "$slot" = park ]; then
      for tr in $(driver_opt trunks "$INTEGRATION_BRANCH"); do [ "$tr" = "$branch" ] && esc=""; done
      [ -n "$esc" ] && penv+=("$esc=1")
    fi
  elif [ "$slot" = park ]; then
    driver_say "   park: driver.parkPushEnv '$esc' is not an environment variable name, so the push carries no park escape"
  fi
  # CI IS THE ONE GATE: the head the local set already passed on, said to the hook.
  # After every `-u`, so env reads it as an assignment rather than the command.
  [ "$slot" = park ] || lg=$(driver_local_gates_head "$t" "$wt")
  # UNDER gates.localOnly EVERY PUSH NAMES ITS HEAD, a park's too: the hook's suite is
  # CI's, and a push that did not say so ran verify:push on the Mac (2026-10-23).
  if [ -z "$lg" ] && driver_gates_local_only && driver_gates_local_set; then
    lg=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  fi
  [ "$slot" = park ] || [ "${DRIVER_PUSH_BASE_RED:-0}" != 1 ] || lg=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
  [ -z "$lg" ] || penv+=("HARNESS_LOCAL_GATES_HEAD=$lg")
  [ -z "$lg" ] || ! th=$(_driver_trunk_prepush "$wt") || penv+=("HARNESS_PREPUSH_SCRIPT=$th")
  # ORIGIN ALREADY AT THIS HEAD IS A PUSH WITH NOTHING IN IT. git hands such a push's hook
  # no refs, so a hook that skips "a head gates.local passed" saw none to name and ran its
  # whole suite, refusing a push that would change nothing (#14529, 2026-10-24: parked
  # twice on code gates develop does not require, its branch already on origin). Not pushed.
  local here there
  here=$(git -C "$wt" rev-parse -q --verify "refs/heads/$branch" 2>/dev/null)
  there=$(GIT_TERMINAL_PROMPT=0 git -C "$wt" ls-remote origin "refs/heads/$branch" 2>/dev/null | awk 'NR == 1 { print $1 }')
  if [ -n "$here" ] && [ "$here" = "$there" ]; then
    printf 'origin already has refs/heads/%s at %s: nothing to push, so the pre-push was not run\n' "$branch" "$here" > "$f"
    DRIVER_PUSH_OUT="$f"; DRIVER_PUSH_WHY=""
    git -C "$wt" update-ref "refs/remotes/origin/$branch" "$here" >/dev/null 2>&1 \
      && git -C "$wt" branch -q --set-upstream-to "origin/$branch" "$branch" >/dev/null 2>&1 || true
    driver_say "   $slot: origin already has $branch at $(printf '%s' "$here" | cut -c1-10) — nothing to push"
    driver_state_set "$t" pushed_head "$here"
    return 0
  fi
  # A DEAD TIP SHIP ARCHIVED is replaced on a lease naming that exact tip, never a bare force.
  local lease=()
  [ -z "${DRIVER_PUSH_LEASE_SHA:-}" ] || [ "${DRIVER_PUSH_LEASE_BRANCH:-}" != "$branch" ] \
    || lease=("--force-with-lease=$branch:$DRIVER_PUSH_LEASE_SHA")
  "${penv[@]}" git -C "$wt" push -u ${lease[@]+"${lease[@]}"} origin "refs/heads/$branch:refs/heads/$branch" > "$f" 2>&1 || rc=$?
  # GitHub's bare "(failed)" and its internal rules error name no reason and clear on their own: the next push of the same head went through.
  if [ "$rc" -ne 0 ] && grep -qE '\[remote rejected\].*\(failed\)[[:space:]]*$|fatal error in commit_refs_rules' "$f" 2>/dev/null; then
    driver_say "   $slot: GitHub refused the push with no reason; trying once more"
    sleep "${DRIVER_PUSH_RETRY_SECS:-10}"; rc=0
    "${penv[@]}" git -C "$wt" push -u ${lease[@]+"${lease[@]}"} origin "refs/heads/$branch:refs/heads/$branch" > "$f" 2>&1 || rc=$?
  fi
  DRIVER_PUSH_OUT="$f"
  DRIVER_PUSH_WHY=""
  [ "$rc" -ne 0 ] || driver_state_set "$t" pushed_head "$(git -C "$wt" rev-parse HEAD 2>/dev/null)"
  [ "$rc" -ne 0 ] || [ "${#lease[@]}" -eq 0 ] || { DRIVER_PUSH_LEASE_SHA=""; DRIVER_PUSH_LEASE_BRANCH=""; }
  if [ "$rc" -ne 0 ]; then
    DRIVER_PUSH_WHY=$(grep -E '✗|^error:|^fatal:|^remote: error' "$f" 2>/dev/null | sed 's/^[[:space:]]*//' | head -5 | tr '\n' ' ' | cut -c1-400)
    [ -n "$DRIVER_PUSH_WHY" ] || DRIVER_PUSH_WHY=$(grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -3 | tr '\n' ' ' | cut -c1-400)
    [ -n "$DRIVER_PUSH_WHY" ] || DRIVER_PUSH_WHY="the push exited $rc and printed nothing"
  fi
  return "$rc"
}

# driver_take_origin <ticket> <tree> <branch> [trunk] — bring in what origin's copy of
# the ticket's OWN branch has and this tree lacks, before a push. An earlier run of
# the same ticket that pushed first made every later push "rejected (fetch first)",
# and the park left the ticket ready to hit it again (measured 2026-10-20: 2 commits
# on origin, 12 newer here). Merged, never rebased or forced. On a conflict this
# run's version wins for a file its own commits changed; any other conflicted file
# aborts the merge and is named in DRIVER_TAKE_WHY (return 1). DRIVER_TAKE_MERGED=1
# when the merge changed the tree, so the caller re-runs the gates on it.
driver_take_origin() {
  local t="$1" wt="$2" branch="$3" trunk="${4:-}" ob lrc=0 before n mine conflicted f rest="" out="" msg
  DRIVER_TAKE_MERGED=0; DRIVER_TAKE_WHY=""; DRIVER_TAKE_COUNT=0
  ob="refs/remotes/origin/$branch"
  git -C "$wt" ls-remote --exit-code -q origin "refs/heads/$branch" >/dev/null 2>&1 || lrc=$?
  [ "$lrc" -ne 2 ] || return 0
  if [ "$lrc" -ne 0 ] || ! out=$(git -C "$wt" fetch -q origin "+refs/heads/$branch:$ob" 2>&1); then
    driver_say "   could not fetch origin's $branch (the push will say why if it matters): $(printf '%s' "$out" | tail -1 | cut -c1-200)"
    return 0
  fi
  n=$(git -C "$wt" rev-list --count "HEAD..$ob" 2>/dev/null)
  case "$n" in ''|*[!0-9]*)
    DRIVER_TAKE_WHY="could not count origin's $branch against this tree"; return 1 ;; esac
  [ "$n" -gt 0 ] || return 0
  DRIVER_TAKE_COUNT="$n"
  before=$(git -C "$wt" rev-parse 'HEAD^{tree}')
  if [ -n "$trunk" ] && git -C "$wt" rev-parse --verify -q "$trunk" >/dev/null 2>&1; then
    mine=$(git -C "$wt" log --no-merges --format= --name-only HEAD --not "$ob" "$trunk" 2>/dev/null | sort -u)
  else
    mine=$(git -C "$wt" log --no-merges --format= --name-only HEAD --not "$ob" 2>/dev/null | sort -u)
  fi
  msg="chore(merge): take the earlier run's commits on this ticket's branch (#$t)"
  if git -C "$wt" merge -q --no-ff --no-verify -m "$msg" "$ob" >/dev/null 2>&1; then
    [ "$(git -C "$wt" rev-parse 'HEAD^{tree}')" = "$before" ] || DRIVER_TAKE_MERGED=1
    return 0
  fi
  conflicted=$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null)
  if [ -z "$conflicted" ]; then
    git -C "$wt" merge --abort >/dev/null 2>&1
    DRIVER_TAKE_WHY="merging origin's $branch failed with no conflicted file to name"; return 1
  fi
  # Only generated tally files clashed: recounted on the merged tree, the merge is done.
  if driver_regenerate "$wt" ship; then DRIVER_TAKE_MERGED=1; return 0; fi
  conflicted=$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    printf '%s\n' "$mine" | grep -qxF -- "$f" || rest="$rest$f "
  done <<< "$conflicted"
  if [ -n "$rest" ]; then
    git -C "$wt" merge --abort >/dev/null 2>&1
    DRIVER_TAKE_WHY="${rest% }"; return 1
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if git -C "$wt" cat-file -e "HEAD:$f" 2>/dev/null; then
      git -C "$wt" checkout -q --ours -- "$f" && git -C "$wt" add -- "$f"
    else
      git -C "$wt" rm -q --cached --ignore-unmatch -- "$f" >/dev/null 2>&1; rm -f -- "$wt/$f"
    fi
  done <<< "$conflicted"
  if [ -n "$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null)" ] \
     || ! git -C "$wt" commit -q --no-verify -m "$msg" >/dev/null 2>&1; then
    git -C "$wt" merge --abort >/dev/null 2>&1
    DRIVER_TAKE_WHY="the conflicts in $(printf '%s' "$conflicted" | tr '\n' ' ')could not be settled for this run's side"; return 1
  fi
  [ "$(git -C "$wt" rev-parse 'HEAD^{tree}')" = "$before" ] || DRIVER_TAKE_MERGED=1
  return 0
}

# driver_step_tools <step> — the allowlist for one step: briefs/facts.json's
# `steps.<step>.tools` when it names one, else DRIVER_TOOLS.
driver_step_tools() {
  local f="${DRIVER_BRIEFS:-}/facts.json" v=""
  [ -n "${1:-}" ] && [ -f "$f" ] && v=$(jq -r --arg s "$1" '.steps[$s].tools // empty | if type == "array" then join(" ") else . end' "$f" 2>/dev/null)
  # A reviewer judges; it does not edit. Its own frontmatter narrows this too, but
  # the driver does not lean on a file it does not own.
  [ -z "$v" ] && [ "${1:-}" = "attest" ] && v="Read Bash Grep Glob"
  printf '%s' "${v:-$DRIVER_TOOLS}"
}

# driver_bounded_argv <seconds> <stdin-file> <command> [args...] — driver_bounded
# for a command that is an ARGUMENT LIST, never a string: no shell re-parses it, so
# no quoting can break on a path, a locale or a byte (review of #11172: `printf %q`
# emits $'...', which dash passes through as a literal).
driver_bounded_argv() {
  local secs="${1:-}" in="${2:-/dev/null}"; shift 2
  case "$secs" in ''|*[!0-9]*|0) "$@" < "$in"; return $? ;; esac
  if command -v perl >/dev/null 2>&1; then
    perl -e '
      my $secs = shift; my @cmd = @ARGV;
      my $pid = fork;
      if (!defined $pid) { exit 127 }
      if ($pid == 0) { setpgrp(0, 0); exec @cmd; exit 127 }
      $SIG{ALRM} = sub { kill("TERM", -$pid); sleep 1; kill("KILL", -$pid); exit 124 };
      alarm $secs;
      waitpid($pid, 0);
      my $st = $?;
      alarm 0;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$@" < "$in"
  elif command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" < "$in"
  else
    "$@" < "$in"
  fi
}

# driver_md_exclude_args <tree> — fills DRIVER_MD_ARGS with the one --settings that keeps
# instruction files out of a step's context by path (`claudeMdExcludes`): the operator's
# user-level CLAUDE.md always (DRIVER_USER_MEMORY), and the tree's own unless "preload".
# DRIVER_MD_FILES names the tree's files it left out, for the system prompt.
driver_md_exclude_args() {
  local wt="${1:-}" f excl="" um="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md"
  DRIVER_MD_ARGS=(); DRIVER_MD_FILES=""
  [ "$DRIVER_USER_MEMORY" = "load" ] || [ ! -f "$um" ] || excl=$(jq -Rn --arg p "$um" '$p')
  if [ "$DRIVER_PROJECT_INSTRUCTIONS" != "preload" ] && [ -n "$wt" ]; then
    for f in CLAUDE.md AGENTS.md .claude/CLAUDE.md; do
      [ -f "$wt/$f" ] || continue
      DRIVER_MD_FILES="$DRIVER_MD_FILES${DRIVER_MD_FILES:+, }$f"
      excl="$excl${excl:+,}$(jq -Rn --arg p "$wt/$f" '$p')"
    done
  fi
  [ -z "$excl" ] || DRIVER_MD_ARGS=(--settings "{\"claudeMdExcludes\":[$excl]}")
}

# driver_lean_args <tree> [step] — fills the array DRIVER_LEAN_ARGS with what every
# model call the driver makes carries: no connectors, only the tools the step uses,
# and — unless the project asks for "preload" — the tree's CLAUDE.md / AGENTS.md
# excluded BY PATH (`claudeMdExcludes`), named in the system prompt instead.
# By path and nothing wider: every setting source still loads, so the project's own
# skills, agents, hooks and local settings reach the step exactly as before.
# (`--setting-sources user` also left CLAUDE.md out, and silently took the
# project's 32 skills and its agents with it — review of #11172.)
driver_lean_args() {
  local wt="${1:-}" step="${2:-}" tools files=""
  local -a list
  DRIVER_LEAN_ARGS=(--strict-mcp-config --mcp-config '{"mcpServers":{}}')
  # Off unless a spawner sets it: a runaway stop per step, never a measurement.
  [ -z "${DRIVER_STEP_BUDGET_USD:-}" ] || DRIVER_LEAN_ARGS+=(--max-budget-usd "$DRIVER_STEP_BUDGET_USD")
  tools=$(driver_step_tools "$step")
  # Off until the release: no step can start the design critic as a subagent either.
  local deny="" ja
  if command -v release_critic_paused >/dev/null 2>&1 && release_critic_paused "$(driver_critic_labels)"; then
    ja=$(driver_opt review.judge.agent "agent-harness:design-critic")
    deny="Agent($ja) Task($ja)"
  fi
  if [ -n "$tools" ] && [ "$tools" != "default" ]; then
    read -r -a list <<<"$tools"
    DRIVER_LEAN_ARGS+=(--tools "${list[@]}")
    if [ -n "$deny" ]; then read -r -a list <<<"$deny"; DRIVER_LEAN_ARGS+=(--disallowed-tools "${list[@]}"); fi
  elif [ -n "$DRIVER_DISALLOWED_TOOLS$deny" ]; then
    read -r -a list <<<"$DRIVER_DISALLOWED_TOOLS $deny"
    DRIVER_LEAN_ARGS+=(--disallowed-tools "${list[@]}")
  fi
  driver_md_exclude_args "$wt"
  # One --settings: the instruction files left out by path, and the plugins the launch names.
  local settings='{}' plug="" sys=""
  [ -z "${DRIVER_MD_ARGS[1]+x}" ] || settings="${DRIVER_MD_ARGS[1]}"
  if [ "$DRIVER_SETTING_SOURCES" != all ]; then
    plug=$(driver_launch_plugins "$step" | jq -Rsc 'split("\n") | map(select(length > 0) | {key: ., value: true}) | from_entries')
    [ -z "$plug" ] || [ "$plug" = "{}" ] || settings=$(jq -c --argjson p "$plug" '. + {enabledPlugins: $p}' <<<"$settings")
    DRIVER_LEAN_ARGS+=(--setting-sources "$DRIVER_SETTING_SOURCES")
  fi
  [ "$settings" = "{}" ] || DRIVER_LEAN_ARGS+=(--settings "$settings")
  files="$DRIVER_MD_FILES"
  [ -z "$files" ] || sys="This project's instruction files are not preloaded, to keep every call small: $files, at the root of the tree you are working in. Before you change code, read the parts of them that bear on the change. You do not need them to answer from what you were given."
  DRIVER_RULES_IN_LAUNCH=0
  if [ "$DRIVER_STANDING_RULES" = launch ] && [ -s "${KIT_ROOT:-}/rules/standing-rules.md" ]; then
    sys="$sys${sys:+$'\n\n'}$(cat "$KIT_ROOT/rules/standing-rules.md")"; DRIVER_RULES_IN_LAUNCH=1
  fi
  [ -z "$sys" ] || DRIVER_LEAN_ARGS+=(--append-system-prompt "$sys")
}

# driver_launch_plugins <step> — the installed plugin ids ("<name>@<marketplace>") behind the
# kit itself and the skills that step's brief declares as "<plugin>:<skill>", one a line. A machine that holds a
# plugin from two marketplaces means the one its operator switched on. A plugin the machine
# does not hold is not named: the step then says so itself, in the skills it reports.
driver_launch_plugins() {
  local f="${DRIVER_BRIEFS:-}/facts.json" home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" name on id
  [ -n "${1:-}" ] && [ -f "$f" ] && [ -f "$home/plugins/installed_plugins.json" ] || return 0
  on=$(jq -c '.enabledPlugins // {} | objects' "$home/settings.json" 2>/dev/null); [ -n "$on" ] || on='{}'
  # The kit's own plugin first: its hooks are the guards, whether or not the project's
  # settings switch it on.
  { jq -r '.name // empty | strings' "${KIT_ROOT:-}/.claude-plugin/plugin.json" 2>/dev/null
    jq -r --arg s "$1" '.steps[$s].skills // [] | .[] | strings | select(contains(":")) | split(":")[0]' "$f" 2>/dev/null; } | sort -u |
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    id=$(jq -r --arg n "$name" --argjson on "$on" '
      [ (.plugins // {}) | keys[] | select(startswith($n + "@")) ] as $have
      | ([ $have[] | select($on[.] == true) ] | first) // ($have | first) // empty' "$home/plugins/installed_plugins.json" 2>/dev/null)
    [ -z "$id" ] || printf '%s\n' "$id"
  done
}

# driver_step_effort <step> [model] — the effort the launch names for a step: the thinking
# effort when the step runs on the thinking model (the model driver_step_model gave it), the
# writing effort otherwise. Empty names none, and the session keeps its own.
driver_step_effort() {
  local v="DRIVER_STEP_EFFORT_$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"
  if [ -n "${!v+x}" ]; then printf '%s' "${!v}"; return 0; fi
  [ "$DRIVER_SETTING_SOURCES" != all ] || return 0
  if [ -n "${2:-}" ] && [ "${2:-}" = "${DRIVER_THINK_MODEL-claude-fable-5-2}" ]; then printf '%s' "$DRIVER_THINK_EFFORT"
  else printf '%s' "$DRIVER_WRITE_EFFORT"; fi
}

# driver_ensure_hooks <repo> <tree> — the tree runs its own .husky hooks, or this
# fails. Without it git finds no hook and pushes unchecked. A tree with no .husky/
# keeps whatever hooks setup it has (the script says so and exits 0).
driver_ensure_hooks() {
  # From the tree itself: the run's own directory can be gone, and git refuses to start there.
  ( cd "$2" 2>/dev/null || cd /; bash "${DRIVER_ENSURE_HOOKS:-$KIT_ROOT/scripts/ensure-hooks.sh}" "$1" "$2" ) >&2 || {
    driver_say "✋ git hooks could not be set up in $2 — the reason is printed above."
    return 1
  }
}

driver_prepare_worktree() { # <tree>
  local tree="${1:?driver_prepare_worktree: need a tree}" ptype n i cmd out rc
  DRIVER_PREPARE_WHY=""
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 0
  # THE SHAPE FIRST, because `length` answers for a string and an object too. Written
  # as a bare string — `"prepare": "npx prisma generate"` — `// []` does not fire (a
  # string is truthy), length is the CHARACTER COUNT, every per-element read errors
  # into /dev/null, and this returned 0 having prepared nothing. Measured: 19 for a
  # 19-character string. That is the defect self-check.sh refuses one file over, and
  # its consequence here is worse: an unprepared tree that reports as prepared fails
  # at the push, or 127s in the build session's own test run.
  ptype=$(jq -r '(.worktree.prepare // null) | type' "$HARNESS_CFG" 2>/dev/null)
  case "$ptype" in
    null)  return 0 ;;
    array) : ;;
    # An EMPTY type is jq failing, not a shape: an unparseable harness.json, or a
    # `worktree` that is itself a string. Given the shape arm's wording it printed
    # "is a  and this reads a list", which tells the operator nothing about which.
    '')    DRIVER_PREPARE_WHY="harness.json could not be read for worktree.prepare ($HARNESS_CFG), so NOTHING was prepared in $tree"
           driver_say "✋ $DRIVER_PREPARE_WHY. Nothing having run is not everything having passed."
           return 1 ;;
    *)     DRIVER_PREPARE_WHY="harness.json's worktree.prepare is a $ptype and this reads a list of commands, so NOTHING was prepared in $tree"
           driver_say "✋ $DRIVER_PREPARE_WHY. Nothing having run is not everything having passed."
           return 1 ;;
  esac
  n=$(jq -r '.worktree.prepare | length' "$HARNESS_CFG" 2>/dev/null)
  case "${n:-0}" in ''|*[!0-9]*|0) return 0 ;; esac
  i=0
  while [ "$i" -lt "$n" ]; do
    cmd=$(jq -r --argjson i "$i" '.worktree.prepare[$i] | if type == "string" then . else "" end' "$HARNESS_CFG" 2>/dev/null)
    i=$((i+1))
    # An element that is not a command is NAMED, never skipped in silence — a list
    # entry nobody ran and nobody mentioned is the same failure one shape up.
    if [ -z "$cmd" ] || [ "$cmd" = "null" ]; then
      DRIVER_PREPARE_WHY="harness.json's worktree.prepare entry $i of $n (counting from 1) is not a command, so it did not run in $tree"
      driver_say "✋ $DRIVER_PREPARE_WHY"
      return 1
    fi
    out=$( ( cd "$tree" && driver_bounded "$DRIVER_CMD_TIMEOUT" "$cmd" ) 2>&1 ); rc=$?
    if [ "$rc" -ne 0 ]; then
      DRIVER_PREPARE_WHY="harness.json's worktree.prepare command '$cmd' exited $rc in $tree: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
      driver_say "✋ the worktree could not be prepared — $DRIVER_PREPARE_WHY. An unprepared tree cannot pass this project's pre-push, and finding that out at the push is finding it out after the build."
      return 1
    fi
    driver_say "   prepared $tree with '$cmd'"
  done
  return 0
}

# driver_worktree_root — where this project keeps its ticket worktrees.
#
# NOT $TMPDIR. On macOS that is a per-user folder under /var/folders that the
# system prunes, and a driver run's tree is the only copy of the work between the
# build and the push — the 2026-09-28 trial ended with 9 commits in one. The
# project says where with `worktreeRoot`; a project that names none gets the same
# default /agent-harness:claim uses (toolkit_worktree_root: ~/.harness-worktrees/<repo>),
# never the temp dir. A configured root is honoured as given.
driver_worktree_root() {
  local r; r=$(driver_opt worktreeRoot "")
  case "$r" in
    '~')   r="$HOME" ;;
    '~/'*) r="$HOME/${r#\~/}" ;;
  esac
  [ -n "$r" ] || r=$(toolkit_worktree_root) || return 1
  printf '%s' "${r%/}"
}

# driver_scratch_paths — the paths a step's own tooling writes into the ticket
# worktree that are NOT the change. `superpowers:writing-plans` writes its working
# plan to docs/superpowers/plans/, and on the 2026-09-28 trial the park swept a
# 1,361-line plan file into the parked commit and created docs/superpowers on a
# branch of a repo that has no such directory. A project may name more under
# `worktree.scratch`.
driver_scratch_paths() {
  printf '%s\n' docs/superpowers
  [ -n "${HARNESS_CFG:-}" ] && [ -f "$HARNESS_CFG" ] || return 0
  jq -r '(.worktree.scratch // []) | .[] | select(type == "string")' "$HARNESS_CFG" 2>/dev/null
}

# driver_sweep_scratch <ticket> <tree> — move that tooling's leavings OUT of the
# worktree and into the run record, so neither `git add -A` nor the ship step's
# clean-tree check ever sees them.
#
# MOVED, NOT DELETED. The plan is the step's own reasoning and a person reading a
# park wants it; it just does not belong in the product's history. It lands under
# the ticket's state directory beside the transcripts.
#
# A TRACKED PATH IS NEVER TOUCHED. If the project genuinely keeps files there, the
# sweep would be deleting the change — so anything git knows about is left alone
# and said.
driver_sweep_scratch() { # <ticket> <tree>
  local t="${1:-}" tree="${2:-}" p dest moved=""
  [ -n "$tree" ] && [ -d "$tree" ] || return 0
  command -v driver_state_dir >/dev/null 2>&1 || return 0
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -e "$tree/$p" ] || continue
    if [ -n "$(git -C "$tree" ls-files -- "$p" 2>/dev/null | head -1)" ]; then
      driver_say "   the worktree's '$p' is tracked here, so it is the change and was left alone."
      continue
    fi
    # ITS OWN DESTINATION EVERY TIME. A fixed one made the SECOND sweep delete the
    # FIRST step's plan, which is "moved, not deleted" doing exactly the deleting
    # this function says it does not.
    dest="$(driver_state_dir "$t")/scratch/$(date +%Y%m%d-%H%M%S)-$$/$p"
    mkdir -p "$(dirname "$dest")" 2>/dev/null
    mv "$tree/$p" "$dest" 2>/dev/null && moved="$moved $p"
  done <<EOS
$(driver_scratch_paths)
EOS
  [ -z "$moved" ] || driver_say "   kept out of the change:${moved} — moved to $(driver_state_dir "$t")/scratch"
  return 0
}

# driver_commit_scratch <ticket> <tree> <who> — where THE PROJECT'S HISTORY keeps a
# scratch path, the sweep leaves it alone, so a document a step's tooling left there
# is committed BY NAME as that step ends and the tree is clean before the next one.
#
# NEW, STAGED OR EDITED, all three. A step's own `git add` and commit can be refused
# by the project's commit hook, which leaves the document staged: no longer
# untracked, and still not committed. Reading untracked files only missed it, and
# the finished build stopped at ship's clean-tree check.
#
# NOTHING ELSE IS TOUCHED: no file outside a scratch path, and no deletion. Those
# are still ship's to refuse.
driver_commit_scratch() { # <ticket> <tree> <who>
  local t="${1:-}" tree="${2:-}" who="${3:-step}" p f list mh sflag
  [ -n "$tree" ] && [ -d "$tree" ] || return 0
  # A merge in progress takes no partial commit.
  mh=$(git -C "$tree" rev-parse --git-path MERGE_HEAD 2>/dev/null) || return 0
  case "$mh" in /*) : ;; *) mh="$tree/$mh" ;; esac
  [ ! -f "$mh" ] || return 0
  sflag=$(bash "$KIT_ROOT/scripts/worktree-sparse.sh" add-flag "$tree" 2>/dev/null)
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -n "$(git -C "$tree" ls-tree -r --name-only HEAD -- "$p" 2>/dev/null | head -1)" ] || continue
    list=$({ git -C "$tree" -c core.quotePath=false ls-files --others --exclude-standard -- "$p"
             git -C "$tree" -c core.quotePath=false diff --name-only --no-renames --diff-filter=AM HEAD -- "$p"
           } 2>/dev/null | sort -u)
    [ -n "$list" ] || continue
    local -a files=()
    while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done <<< "$list"
    ! command -v driver_format_files >/dev/null 2>&1 || driver_format_files "$tree" "${files[@]}" || true
    # The project's commit hook is what refused the step's own commit of it.
    if git -C "$tree" add $sflag -- "${files[@]}" >/dev/null 2>&1 \
       && git -C "$tree" commit -q --no-verify -m "docs(plan): the plan this run followed (#$t)" -- "${files[@]}" >/dev/null 2>&1; then
      driver_say "   $who: committed the document its own tooling wrote under $p — $(printf '%s' "$list" | tr '\n' ' ')"
    else
      driver_say "   $who: could not commit the document its own tooling wrote under $p — $(printf '%s' "$list" | tr '\n' ' ')"
    fi
  done <<EOS
$(driver_scratch_paths)
EOS
  return 0
}

# driver_opt <dotted.key> <default> — an OPTIONAL project fact. toolkit_cfg
# refuses a missing key by name, which is right for a fact the kit cannot invent;
# these are tuning the kit can default without naming anyone's project.
driver_opt() { local v; v=$(toolkit_cfg "$1" 2>/dev/null) || v=""; printf '%s' "${v:-$2}"; }

# driver_evidence_plan <ticket> — the capture plan's path in the tree, where CI reads it:
# <evidence.dir>/<key>/plan.json, the key by CI's own rule (scripts/evidence-plan.sh). Ship,
# review and the facts all ask here; a path built from the ticket alone missed CI on every
# branch not named <prefix>NNNN/… (four PRs, 2026-10-20).
. "$KIT_ROOT/scripts/evidence-plan.sh"
driver_evidence_plan() { # <ticket>
  local t="$1" b pr k wt
  b=$(driver_state_get "$t" branch)
  if [ -z "$b" ]; then wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] && b=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null); fi
  pr=$(driver_state_get "$t" pr); [ -n "$pr" ] || pr=$(driver_state_get "$t" critic_pr)
  k=$(evidence_plan_key "$b" "$pr")
  if [ -z "$k" ] && [ -n "$b" ]; then
    pr=$(swarm_gh pr list --repo "$REPO_SLUG" --head "$b" --state open --json number -q '.[0].number // empty' 2>/dev/null)
    k=$(evidence_plan_key "$b" "$pr")
  fi
  # No PR yet on an unconventional branch: CI has no key either until one opens.
  printf '%s/%s/plan.json' "$(driver_opt evidence.dir "docs/evidence")" "${k:-$t}"
}

# The preface every caller's brief is handed under. Briefs are written for the prose
# flow and say "push, keep auto-merge armed, hand off"; inside the driver those are
# the driver's alone, done after the review. ai-step.sh also enforces it.
DRIVER_BRIEF_PREFACE="The driver alone pushes, marks the pull request ready, arms auto-merge and hands off — after its own gates and review. Any instruction in this brief to push, re-arm auto-merge, mark ready or hand off is void: do not do it; commit, and leave the rest to the driver."
# Merge first: the sign-off lines every brief opens with do not hold the change (ai-step.sh).
DRIVER_MERGE_FIRST_SIGNOFF="MERGE FIRST UNTIL THE RELEASE (release.mergeFirst), and this overrides every sign-off line above: a pull request whose screens were signed off holds nothing. The owner reviews on UAT after the merge. A non-Critical finding on those screens is dropped by the driver, never a ticket, a park or a question; a Critical is fixed in place; a fix that must change a signed screen is committed like any other, with no pixel-change-after-signoff trailer, and the hold never goes back on."

# driver_conflict_markers <tree> <trunk> — the files this branch ADDS a conflict
# marker line to, against the trunk, one per line. Read from the branch's own diff,
# so it holds on every pass whatever the record says: a marker committed by an
# interrupted pass is still a marker. `<<<<<<<` and `>>>>>>>` only — a bare `=======`
# is also a Markdown underline.
driver_conflict_markers() {
  git -C "$1" diff -U0 "$2"...HEAD 2>/dev/null | awk '
    /^\+\+\+ b\// { f = substr($0, 7); next }
    /^\+(<<<<<<<|>>>>>>>)( |$)/ { if (f != "" && !(f in seen)) { seen[f] = 1; print f } }'
}

. "$KIT_ROOT/scripts/pr-closes.sh"
# A generated tally file that clashes in a merge is regenerated from the merged tree.
. "$KIT_ROOT/scripts/merge-regenerate.sh"
# driver_regenerate <tree> <where> — merge_regenerate_conflicts, committing a merge it
# leaves with nothing unmerged, each recount said. 0 when nothing is left unmerged.
driver_regenerate() {
  local out l
  out=$(merge_regenerate_conflicts "$1" commit 2>&1)
  while IFS= read -r l; do [ -n "$l" ] && driver_say "   $2: ${l%%$'\t'*} — ${l#*$'\t'} from the merged tree"; done <<<"$out"
  [ -z "$(git -C "$1" diff --name-only --diff-filter=U 2>/dev/null)" ] && ! git -C "$1" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1
}
# A throwaway, migrated database for a step, when tests.db is configured.
. "$DRIVER_HOME/test-db.sh"

# driver_open_prs_for <ticket> — the open pull requests that are this ticket's, one
# per line. A PR is the ticket's by ANY of: a head branch <prefix><ticket> or
# <ticket>/ (a person's or /claim's branch carries no prefix), GitHub's closing
# references, or a Closes/Fixes/Resolves #<ticket> in its body (GitHub links none
# on a PR into a non-default base):
#   number \t headRefName \t headRefOid \t mergeStateStatus \t isDraft \t mergeable
# Returns 1 when GitHub could not be asked: an unreadable list is not "none", and
# read as none it lets start cut a second branch beside a PR that exists.
# Read from the shared copy (gh_open_prs) while it is DRIVER_PRS_MAX_AGE seconds old.
driver_open_prs_for() {
  local t="${1:?driver_open_prs_for: need a ticket}" j
  j=$(driver_open_prs) || return 1
  printf '%s' "$j" | jq -r --arg pre "$BRANCH_PREFIX" --arg t "$t" --arg kw "$PR_CLOSES_JQ" '
    .[] | select((.headRefName | test("^" + $pre + $t + "([^0-9]|$)") or test("^" + $t + "/"))
                 or ([.closingIssuesReferences[]?.number | tostring] | index($t) != null)
                 or ((.body // "") | test($kw + $t + "([^0-9]|$)"; "i")))
    | [.number, .headRefName, (.headRefOid // ""), (.mergeStateStatus // ""), (.isDraft // false), (.mergeable // "")] | @tsv'
}

# driver_claim_dead_here <ticket> — 0 when the claim was taken on this host by a
# process that is gone: a dead run's claim, which nothing else will ever release.
driver_claim_dead_here() {
  local c host pid
  type claim_pid_alive >/dev/null 2>&1 || . "$KIT_ROOT/scripts/claim-proc.sh" || return 1
  c=$(bash "$CL" show "$1" 2>/dev/null) || return 1
  host=$(printf '%s' "$c" | jq -r '.host // ""' 2>/dev/null); pid=$(printf '%s' "$c" | jq -r '.pid // ""' 2>/dev/null)
  [ -n "$host" ] && [ "$host" = "$(claim_host 2>/dev/null)" ] || return 1
  case "$pid" in ''|null|*[!0-9]*) return 1 ;; esac
  ! claim_pid_alive "$pid"
}

# driver_merged_pr_for <ticket> — "#<n> merged at <when>" for a merged pull request that is
# the ticket's (its branch, or a Closes #<ticket> in its body), else nothing. 1 when GitHub
# could not be asked: unreadable is not "none".
driver_merged_pr_for() {
  local t="${1:?driver_merged_pr_for: need a ticket}" j
  j=$(driver_gh_read swarm_gh pr list --repo "$REPO_SLUG" --state merged --search "$t" --limit 30 \
        --json number,headRefName,body,mergedAt 2>/dev/null) || return 1
  printf '%s' "$j" | jq -r --arg pre "$BRANCH_PREFIX" --arg t "$t" --arg kw "$PR_CLOSES_JQ" '
      [.[] | select((.headRefName | test("^" + $pre + $t + "([^0-9]|$)") or test("^" + $t + "/"))
        or ((.body // "") | test($kw + $t + "([^0-9]|$)"; "i")))]
      | first // empty | "#\(.number) merged at \(.mergedAt)"' 2>/dev/null
}

# driver_open_prs_for_patient <ticket> — driver_open_prs_for, asked DRIVER_LOOKUP_TRIES
# (3) times DRIVER_LOOKUP_RETRY_SEC (5) apart: a GitHub timeout is usually gone by then.
driver_open_prs_for_patient() {
  local n=0 out
  until out=$(driver_open_prs_for "$1"); do
    n=$((n+1)); [ "$n" -lt "${DRIVER_LOOKUP_TRIES:-3}" ] || return 1
    sleep "${DRIVER_LOOKUP_RETRY_SEC:-5}"
  done
  printf '%s' "$out"; [ -z "$out" ] || printf '\n'
}

# driver_open_prs — every open pull request as a JSON array, from the shared copy.
driver_open_prs() {
  local j
  j=$(gh_open_prs "${DRIVER_PRS_MAX_AGE:-60}" 2>/dev/null) || return 1
  printf '%s' "$j" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  printf '%s\n' "$j"
}

# driver_brief_note <brief-file> — the brief as a queue note, without the coordinator's
# own "Coordinator note (<class>): " wrapper, which the next spawn adds again.
driver_brief_note() { sed '1s/^Coordinator note ([a-z-]*): //' "$1"; }

# driver_fix_brief_pr <brief-file> — the pull request a "Fix: PR #<n>" brief names (the
# coordinator's fix round, scripts/rebuild.sh), or nothing for any other brief.
driver_fix_brief_pr() {
  [ -n "${1:-}" ] && [ -s "$1" ] || return 0
  sed -n '1s/^\(Coordinator note ([^)]*): \)\{0,1\}Fix: PR #\([0-9][0-9]*\).*/\2/p' "$1" 2>/dev/null
}
# driver_fix_brief_finding <brief-file> — 0 when that brief is the coordinator's fix round for
# a person's blocking finding (rebuild_fix's `finding` kind: its first line ends so).
driver_fix_brief_finding() {
  [ -n "$(driver_fix_brief_pr "${1:-}")" ] && grep -q 'named a blocking finding$' <<<"$(sed -n 1p "$1" 2>/dev/null)"
}

# driver_fix_clash_gone <ticket> <brief-file> <pr> — 0 when that fix brief is a clash's and
# GitHub now says the PR merges cleanly. Not read, not yet worked out, or a draft: 1, the round runs.
driver_fix_clash_gone() {
  local prs
  grep -q 'it conflicts with its base branch' <<<"$(sed -n 1p "$2" 2>/dev/null)" || return 1
  prs=$(driver_open_prs_for_patient "$1") || return 1
  printf '%s\n' "$prs" | awk -F'\t' -v n="$3" '$1 == n && $5 != "true" && $6 == "MERGEABLE" { f = 1 } END { exit !f }'
}

# driver_record_diverged <ticket> <open-pr row> — why the record is not this PR's,
# or nothing when it is: the same branch, still a draft, and the PR's head inside the
# record's work (its tree's head, else the head it last pushed, when it has either).
driver_record_diverged() {
  local t="$1" pb ph pd rb wt rh where
  IFS=$'\t' read -r _ pb ph _ pd _ <<<"$2"
  rb=$(driver_state_get "$t" branch); wt=$(driver_state_get "$t" worktree)
  if [ -n "$rb" ] && [ "$rb" != "$pb" ]; then printf 'the record is on %s and the PR on %s' "$rb" "$pb"; return; fi
  if [ "$pd" != true ]; then printf 'the PR is ready, and a build the driver left unshipped leaves a draft'; return; fi
  where="$MAIN_REPO"; rh=""
  if [ -n "$wt" ] && [ -d "$wt" ]; then where="$wt"; rh=$(git -C "$wt" rev-parse HEAD 2>/dev/null); fi
  [ -n "$rh" ] || rh=$(driver_state_get "$t" pushed_head)
  # No tree and no pushed head on the record: the head cannot be held against it.
  [ -z "$rh" ] || [ -z "$ph" ] || [ "$ph" = "$rh" ] && return 0
  git -C "$where" cat-file -e "$ph^{commit}" 2>/dev/null \
    || git -C "$where" fetch -q origin "+refs/heads/$pb:refs/remotes/origin/$pb" 2>/dev/null || true
  git -C "$where" merge-base --is-ancestor "$ph" "$rh" 2>/dev/null && return 0
  # THE BASE MERGED IN IS NOT SOMEBODY ELSE'S WORK (agent-harness#878). "Update branch"
  # on a parked draft leaves a head the tree never fetched: the record's work plus a
  # merge of the base. Called stale, the record went aside and the ticket could neither
  # resume nor rebuild. The tree is brought up to that head and the build carries on.
  driver_record_base_merged "$where" "$wt" "$rh" "$ph" && return 0
  printf 'the PR head %s is not in the record'"'"'s work (%s): it moved since' "$(printf '%s' "$ph" | cut -c1-8)" "$(printf '%s' "$rh" | cut -c1-8)"
}

# driver_record_base_merged <repo> <worktree|""> <record head> <pr head> — 0 when the PR
# head is the record's head plus nothing but the base branch merged in, and the record's
# tree (when it has one) now stands at it. A commit on top that the base does not hold
# is a person's, and a tree with unsaved work is not moved: both stay "moved since".
driver_record_base_merged() {
  local where="$1" wt="$2" rh="$3" ph="$4" base="${INTEGRATION_BRANCH:-develop}"
  git -C "$where" merge-base --is-ancestor "$rh" "$ph" 2>/dev/null || return 1
  # driver_bounded takes one command string, so each word is quoted for it.
  GIT_TERMINAL_PROMPT=0 driver_bounded 60 "$(printf 'git -C %q fetch -q origin %q' "$where" "+refs/heads/$base:refs/remotes/origin/$base")" >/dev/null 2>&1 || true
  git -C "$where" rev-parse -q --verify "refs/remotes/origin/$base" >/dev/null 2>&1 || return 1
  [ -z "$(git -C "$where" rev-list --no-merges "$rh..$ph" "^refs/remotes/origin/$base" 2>/dev/null | head -1)" ] || return 1
  [ -n "$wt" ] && [ -d "$wt" ] || return 0
  [ -z "$(git -C "$wt" status --porcelain 2>/dev/null | head -1)" ] || return 1
  git -C "$wt" merge -q --ff-only "$ph" >/dev/null 2>&1
}

# THE GRADE SCALE, and the one place it is named. Every reviewer and every agent
# that files work grades what it raises, and the grade — not the list it arrived
# in — decides the effect: a Critical, a Major or a Minor sends work back and is
# fixed in the change that caused it; a Nit is dropped. Two representations of the
# same judgement is how a check and the thing it checks end up derived from
# different inputs.
DRIVER_GRADES="${DRIVER_GRADES:-critical major minor nit}"

# WHAT BLOCKS, named once, and by review round (the owner, 2026-10-20). Round 1 fixes
# Critical, Major and Minor; from round 2 only Critical and Major block, and a Minor
# is dropped (the owner, 2026-11-02: no polish lists). A Minor filed as its own
# follow-up made every merge open new tickets (110 of 339 bugs in one week); a Minor
# that blocked every round made 4-5 hour loops (86 of 117 latest findings were Minor).
DRIVER_BLOCKING_GRADES="${DRIVER_BLOCKING_GRADES:-critical major minor}"
DRIVER_BLOCKING_GRADES_LATER="${DRIVER_BLOCKING_GRADES_LATER:-critical major}"

# driver_blocking_grades [round] — the grades that block in that review round; no
# round, or round 1, is the first round's set.
#
# MERGE FIRST (release.mergeFirst, release-checks.sh): a Critical alone blocks, in every
# round, with a finding in the change's own files (sameChange); any other is deferred and
# dropped, or sent to the nightly sweep — never filed as a ticket.
DRIVER_MERGE_FIRST_GRADES="${DRIVER_MERGE_FIRST_GRADES:-critical}"
driver_blocking_grades() {
  if driver_merge_first; then printf '%s' "$DRIVER_MERGE_FIRST_GRADES"; return 0; fi
  case "${1:-1}" in ''|*[!0-9]*|0|1) printf '%s' "$DRIVER_BLOCKING_GRADES" ;; *) printf '%s' "${DRIVER_BLOCKING_GRADES_LATER:-$DRIVER_BLOCKING_GRADES}" ;; esac
}

# driver_merge_first — release.mergeFirst is on (release-checks.sh); off when that reader
# is not loaded.
driver_merge_first() {
  command -v release_merge_first >/dev/null 2>&1 && release_merge_first
}

# driver_fix_all_in_change <ticket> — 0 when the ticket wears a label the project lists in
# review.fixAllInChangeLabels: a Major or a Minor in a file its change touched is fixed in
# that change in EVERY review round and on every route, merge first included. No key, or an
# empty list, is off and reads nothing from GitHub. Read off the trunk's config as the
# release switch is. Labels that cannot be read count as worn: one more fix round is
# cheaper than a finding shipped unsaid.
driver_fix_all_in_change() {
  local cfg="" want have
  command -v _release_cfg >/dev/null 2>&1 && cfg=$(_release_cfg)
  [ -n "$cfg" ] || cfg="${HARNESS_CFG:-}"
  [ -n "$cfg" ] && [ -f "$cfg" ] || return 1
  want=$(jq -c '.review.fixAllInChangeLabels // [] | if type == "string" then [.] elif type == "array" then . else [] end
    | map(strings | select(. != ""))' "$cfg" 2>/dev/null)
  [ -n "$want" ] && [ "$want" != "[]" ] || return 1
  have=$(driver_gh_read driver_ticket_view "$1" labels '[.labels[]?.name]' 2>/dev/null) \
    && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$have" || {
    driver_say "   review: #$1's labels could not be read, so it is held to review.fixAllInChangeLabels" >&2; return 0; }
  jq -en --argjson w "$want" --argjson h "$have" 'any($w[]; . as $x | $h | index([$x]) != null)' >/dev/null 2>&1
}

# driver_fix_all_open <ticket> — 0 when such a ticket's review still holds a finding in the
# change's own files. The fix and ship steps' refusals over one park (build-ticket): a
# merge-first standard answer never carries the run past it.
driver_fix_all_open() {
  jq -e 'any(.findings[]?; .sameChange == true and (.grade // "") != "nit")' "$(driver_state_dir "$1")/steps/review.json" >/dev/null 2>&1 \
    && driver_fix_all_in_change "$1"
}

# driver_blocking_select [round] — the jq selector for a finding whose grade blocks in
# that round. Every step reads this; a literal copy is refused by
# tests/blocking-grades.test.sh.
#
# SAME FILE, SAME CHANGE: a finding the review step marked sameChange (a Major or a Minor in
# a file the change itself touched, _driver_review_same_change) blocks whatever the round's set.
driver_blocking_select() {
  printf 'select(((.grade // "") as $g | ("%s" | split(" ")) | index($g) != null) or ((.sameChange // false) == true and (.grade // "") != "nit"))' "$(driver_blocking_grades "${1:-1}")"
}

# The priority a filed follow-up carries, read off the grade, so the queue orders
# by the same judgement the reviewer made. P0-P3 is the kit's own vocabulary (the
# same labels /queue, /work and /project already sort on); a project that names
# them differently says so under labels.priority. A Nit is never filed, so it has
# no label here; the Minor label stays for work filed outside a review.
DRIVER_LABEL_CRITICAL="${DRIVER_LABEL_CRITICAL:-$(driver_opt labels.priority.critical P0)}"
DRIVER_LABEL_MAJOR="${DRIVER_LABEL_MAJOR:-$(driver_opt labels.priority.major P1)}"
DRIVER_LABEL_MINOR="${DRIVER_LABEL_MINOR:-$(driver_opt labels.priority.minor P3)}"

export DRIVER_HOME DRIVER_DIR DRIVER_BRIEFS DRIVER_SCHEMAS DRIVER_VALIDATE DRIVER_STEPS
export DRIVER_MAX_BUILD_TRIES DRIVER_MAX_REVIEW_ROUNDS DRIVER_MAX_GATE_FIXES DRIVER_CLAUDE DRIVER_CMD_TIMEOUT
export DRIVER_GRADES DRIVER_BLOCKING_GRADES DRIVER_BLOCKING_GRADES_LATER DRIVER_LABEL_CRITICAL DRIVER_LABEL_MAJOR DRIVER_LABEL_MINOR
export DRIVER_PREPARE_WHY
export DRIVER_OK DRIVER_E_QUESTION DRIVER_E_NO_SKILL DRIVER_E_SCHEMA
export DRIVER_E_NO_BRIEF DRIVER_E_REFUSED DRIVER_E_TIMEOUT DRIVER_E_UNREAD DRIVER_E_USAGE DRIVER_E_REQUEUE DRIVER_E_BUSY DRIVER_E_REWORK DRIVER_E_HAS_PR DRIVER_E_ELSEWHERE DRIVER_E_NOOP DRIVER_E_MACHINE DRIVER_E_UPSIZE DRIVER_QUICK_STEPS
