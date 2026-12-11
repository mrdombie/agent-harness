#!/usr/bin/env bash
# coordinator-tick.sh — one check of the overnight coordinator, in a fresh
# process, with no model call. Run it on a timer (swarm/install.sh coordinator).
#
#   coordinator-tick.sh            one tick
#   COORDINATOR_SHADOW=0 …         act for real; anything else is shadow
#
# A /loop coordinator re-sends its whole conversation on every wake, so each
# check cost more than the last. This one starts empty every time and keeps its
# state on disk and on the forge, the way spawn-claim.sh already runs the agents.
#
# One tick, in order:
#   1. lock          a tick still running means this one exits, untouched
#   2. ended runs    each runs/*.ended not yet seen: its exit code and final result;
#                    one the usage limit or a lost login cut off goes back to the
#                    front of the queue (4b) with its worktree named, judged by no model
#   3. frozen runs   a live run whose log has not grown for coordinator.frozenMin
#                    (nor its record's progress_paths: a driver run's step logs)
#   4. pull requests one stuck past coordinator.rebuildAfterMin (red on a required check,
#                    clashing, or a draft nothing builds) is closed and its ticket queued
#                    fresh from the trunk (rebuild.sh) — never repaired; and the
#                    held pixel PRs gone green, sent to the owner a full batch at a time
#   5. spawn         as many starts as the spare CPU fits, while the machine has room
#                    (coord_room) and under coordinator.cap when one is set, and
#                    no more than this host's share of the five-hour window
#                    (coord_pace: every host's builders burn the one account);
#                    while more than coordinator.openPrCap PRs are open (drafts
#                    too), no new ticket starts but the quick-sized ones (the
#                    driver's own size rules, cap-quick.sh; coordinator.openPrCapQuick)
#                    after the process fixes; at or under it the queue's priority order decides
#                    (owner call 2026-10-22; the cap 0 is no cap). The
#                    queue runs by priority across classes (coord_queue_ordered);
#                    polish new work starts only when nothing else can; a polish
#                    list never starts alone while other work can, however full. The
#                    room is re-read before each start after the first; under
#                    coordinator.rampFreeMemGb, one start a tick. Never a ticket
#                    that is claimed, gated, on hold or wearing the owner-decision
#                    label (owner-question.sh), and nothing while the machine is busy.
#                    A process fix (coordinator.processLabel) starts first, ahead of
#                    priority, kind and polish, in any free
#                    place; a swarm HOLD "for process fixes" (or with an
#                    `allow: process` line) starts only those (owner call 2026-10-20)
#   4c. self-update  at most every coordinator.selfUpdate.everyMin, the marketplace's
#                    version against the newest installed; ahead, the CLI update runs
#                    (self-update.sh). A reader running under the sheet's minHarness
#                    starts nothing new and updates at once; it resumes at the floor.
#                    Then the companion plugins the sheet declares are put in line
#                    (plugin-ensure.sh), on the same interval and lock
#   5a. disk         under coordinator.disk.stopBelowGb free, nothing new starts (disk-guard.sh),
#                    until coordinator.disk.resumeAtGb is free
#   5b. merge lane   merge-lane.sh, when harness.json names merge.method
#   5c. sheet        the owner writes the order, the floor and every machine's heartbeat;
#                    a reader posts its heartbeat on the sheet (coordinator-sheet.sh)
#   6. housekeeping  reconcile-claims.sh, stop-dev-servers.sh --sweep, then every
#                    coordinator.sweepEveryMin the worktree sweep (merged and closed work goes),
#                    and every pass while free disk is under coordinator.disk.stopBelowGb
#   7. disk          below coordinator.minFreeGb: the worktree cache pass, then an alarm if still below
#   8. judgement     one fresh `claude -p` per judgement event (coordinator-judge.sh),
#                    every tick, question parks first — never behind housekeeping's lock
#
# 5b-7 run in coordinator-housekeeping.sh, under a lock of their own, in the
# background after the starts and at most every coordinator.housekeepingEveryMin
# (default 5): a tick is the starts, so it can run every 2 minutes.
# A run whose last word is a wait on a human is not re-picked until the wait moves
# (coordinator-waits.sh): a label, a commit, a comment or a red check on its PR.
#
# Shadow (the default): every act is written to actions.log as "would …";
# nothing is spawned, killed, posted or notified, and housekeeping runs dry.
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/coordinator-env.sh" || exit 1
. "$SELF_DIR/coordinator-waits.sh" || exit 1
. "$SELF_DIR/coordinator-sheet.sh" || exit 1
. "$SELF_DIR/cap-quick.sh" || exit 1
. "$SELF_DIR/pr-red.sh" || exit 1
declare -F issue_status_set >/dev/null || . "$SELF_DIR/issue-status.sh" || exit 1
. "$SELF_DIR/rebuild.sh" || exit 1
QUICK_OK=""; QUICK_STARTED=0; CAP_EXEMPT_OK=""

RECONCILE="${COORDINATOR_RECONCILE:-$SELF_DIR/reconcile-claims.sh}"
SWEEP="${COORDINATOR_SWEEP:-$SELF_DIR/stop-dev-servers.sh}"
JUDGE="${COORDINATOR_JUDGE:-$SELF_DIR/coordinator-judge.sh}"
NOTIFY="$SELF_DIR/coordinator-notify.sh"
QUEUE="$SELF_DIR/coordinator-queue.sh"
SIGNOFF="$SELF_DIR/signoff-batch.sh"
POLISH="$SELF_DIR/polish-list.sh"
SEEN_ENDED="$COORD_DIR/ended.seen"
touch "$SEEN_ENDED" "$COORD_EVENTS" "$COORD_ACTIONS"

# Every line this tick says, kept apart from the log: the heartbeat's why reads this tick alone.
TICK_SAY="$COORD_DIR/tick.say"
say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; swarm_log "$COORD_LOG" "$*"; printf '%s\n' "$*" >> "$TICK_SAY" 2>/dev/null; }

# ---- 1. lock ----------------------------------------------------------------
LOCK="$COORD_DIR/tick.lock"
# A tick past coordinator.tickMaxMin (15; the longest healthy one measured 7 min) is hung on
# something: this one stops it and runs, so one hung call costs a tick, never the loop.
TICK_MAX_MIN="${COORDINATOR_TICK_MAX_MIN:-$(swarm_opt coordinator.tickMaxMin 15)}"
case "$TICK_MAX_MIN" in ''|*[!0-9]*) TICK_MAX_MIN=15 ;; esac
coord_lock "$LOCK" tick $(( TICK_MAX_MIN * 60 )) || { say "tick: $COORD_LOCK_WHY — exiting"; exit 0; }
trap 'rm -rf "$LOCK"' EXIT
[ -z "$COORD_LOCK_STOPPED" ] || say "tick: $COORD_LOCK_STOPPED"
: > "$TICK_SAY" 2>/dev/null
# Every gh call this tick and what it runs is counted against the tick.
export GH_CALLER=coordinator-tick
TICK_T0=$(swarm_now)

say "tick: $(coord_mode) mode, cap ${COORD_CAP:-none}, config from ${HARNESS_CFG_FROM:-?}"
say "config: from ${HARNESS_CFG_FROM:-?} · COORDINATOR_CAP $([ -n "${COORDINATOR_CAP+x}" ] && echo "set to '${COORDINATOR_CAP}' in the env" || echo "not set in the env")"
# A live view that is up but answers nothing is never restarted by launchd: probe it.
LV_WATCHDOG="${COORDINATOR_LIVE_VIEW_WATCHDOG:-$SELF_DIR/live-view-watchdog.sh}"
[ "$LV_WATCHDOG" = off ] || { . "$LV_WATCHDOG" && live_view_watchdog; }

# Writes an event once; the id is what makes it once.
event() { # <id> <kind> <judge:true|false> <ticket> <pr> <detail>
  grep -qF "\"id\":\"$1\"" "$COORD_EVENTS" 2>/dev/null && return 1
  jq -cn --arg id "$1" --arg kind "$2" --argjson judge "$3" --arg t "$4" --arg pr "$5" \
     --arg d "$6" --arg at "$(swarm_stamp)" \
     '{id:$id, at:$at, kind:$kind, judge:$judge, ticket:$t, pr:$pr, detail:$d}' >> "$COORD_EVENTS"
  say "event: $2 ${4:+#$4 }${5:+PR $5 }— $6"
  return 0
}


# ---- 2. ended runs -----------------------------------------------------------
final_line() { # <log> — the run's own last word
  local r
  r=$(grep '"type":"result"' "$1" 2>/dev/null | tail -1 | jq -r '.result // empty' 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -1)
  [ -n "$r" ] || r=$(sed '/^[[:space:]]*$/d' "$1" 2>/dev/null | tail -1)
  printf '%s' "$r" | tr '\t\n' '  ' | cut -c1-240
}
limit_hit() { swarm_usage_log_limited "$1"; }
# A lost login, read off the CLI's lines or the driver's own requeue for one: the host's, not the ticket's.
auth_stop() { # <log> [last line]
  swarm_login_log_lost "$1" && return 0
  case "${2:-}" in *"Claude login"*"is gone"*) return 0 ;; esac
  return 1
}
# Runs the wall cut off mid-work, waiting to go back on the queue: <ticket> \t <run-id> \t <log> \t <why>
CUT_PENDING="$COORD_DIR/cut.$(coord_mode)"
cut_off() { [ -n "$1" ] && printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$CUT_PENDING"; }
# NO PROGRESS, NO RESPAWN. A ticket whose last coordinator.noProgressRuns (3) runs each
# ended inside coordinator.noProgressSec (300) with the same exit and result line would
# end that way again: it is parked for the PM and reported, never spawned a fourth time.
# 15735 exited 0 "nothing left to do" 22 times in a day; 17008 was requeued at the front
# over a missing picture 43 times in 4 hours. A stop that is the machine's (a usage
# limit, a lost login, an API fault, GitHub unread) is not the ticket's, and nor is a run
# that found the ticket's open PR (it merges, or is rebuilt).
NOPROG_LEDGER="$COORD_DIR/run-lengths.tsv"
COORD_NOPROG_RUNS="${COORDINATOR_NO_PROGRESS_RUNS:-$(swarm_opt coordinator.noProgressRuns 3)}"
case "$COORD_NOPROG_RUNS" in ''|*[!0-9]*) COORD_NOPROG_RUNS=3 ;; esac
COORD_NOPROG_SEC="${COORDINATOR_NO_PROGRESS_SEC:-$(swarm_opt coordinator.noProgressSec 300)}"
case "$COORD_NOPROG_SEC" in ''|*[!0-9]*) COORD_NOPROG_SEC=300 ;; esac
run_secs() { # <record> <ended> — the run's length in seconds, or nothing when its start is unknown
  local s e
  s=$(jq -r '.started_at // empty | fromdateiso8601' "$1" 2>/dev/null)
  e=$(jq -r '.ended_at // empty | fromdateiso8601' "$2" 2>/dev/null)
  [ -n "$e" ] || e=$(coord_mtime "$2")
  case "$s" in ''|*[!0-9]*) return 0 ;; esac
  case "$e" in ''|*[!0-9]*) return 0 ;; esac
  [ "$e" -ge "$s" ] && echo $(( e - s ))
}
no_progress() { # <ticket> <run-id> <exit> <result line> <secs> — notes the run; parks a loop
  local t="$1" rid="$2" code="$3" last="$4" secs="$5" rows n same q
  [ "$COORD_NOPROG_RUNS" -gt 0 ] && [ -n "$t" ] && [ -n "$secs" ] || return 0
  printf '%s\t%s\t%s\t%s\n' "$t" "$secs" "$code" "$(printf '%s' "$last" | tr '\t' ' ')" >> "$NOPROG_LEDGER"
  # Its runs since it was last parked for this, newest last.
  rows=$(awk -F'\t' -v t="$t" '$1 == t { if ($2 == "parked") n = 0; else r[++n] = $0 } END { for (i = 1; i <= n; i++) print r[i] }' "$NOPROG_LEDGER" | tail -n "$COORD_NOPROG_RUNS")
  n=$(printf '%s\n' "$rows" | grep -c .)
  [ "$n" -ge "$COORD_NOPROG_RUNS" ] || return 0
  printf '%s\n' "$rows" | awk -F'\t' -v max="$COORD_NOPROG_SEC" '$2 + 0 >= max { bad = 1 } END { exit bad }' || return 0
  same=$(printf '%s\n' "$rows" | cut -f3- | sort -u | grep -c .)
  [ "$same" -eq 1 ] || return 0
  printf '%s\tparked\t%s\t%s\n' "$t" "$code" "$rid" >> "$NOPROG_LEDGER"
  q="its last $n runs each ended in under $(( COORD_NOPROG_SEC / 60 )) min with the same result (exit $code): ${last:-no result line}"
  event "no-progress:$t:$rid" no-progress false "$t" "" "$q — parked, not spawned again"
  coord_act_log no-progress "$t" "$q"
  bash "$NOTIFY" "no-progress:$t:$rid" "#$t is parked for the PM: $q" >/dev/null 2>&1 || true
  if coord_shadow; then say "no progress: would park #$t for the PM — $q"; return 0; fi
  bash "$QUEUE" remove "$t" >/dev/null 2>&1 || true
  swarm_gh issue comment "$t" --repo "$REPO_SLUG" --body "**Parked — no progress.** Its last $n runs each ended in under $(( COORD_NOPROG_SEC / 60 )) min with the same result, so a fourth would end the same way and is not started:

> exit $code: ${last:-no result line}

**Needs (PM):** what has to change before it builds (a missing file, a stale record, a ticket that is already done)? Fix that, then clear \`$LBL_PM_DECISION\` and set it \`$LBL_READY\`." >/dev/null 2>&1 || say "no progress: the park note on #$t could not be posted"
  issue_status_set "$t" "$LBL_PARKED" --also "$LBL_PM_DECISION" >/dev/null 2>&1 || say "no progress: #$t could not be labelled $LBL_PARKED"
  say "no progress: #$t parked for the PM — $q"
}
CPS_FILE="$COORD_DIR/claim-push-streak"; CPS_ROWS=""
for ended in "$RUNS_DIR"/*.ended; do
  [ -f "$ended" ] || continue
  rid=$(basename "$ended" .ended)
  grep -qxF "$rid" "$SEEN_ENDED" && continue
  rec="$RUNS_DIR/$rid.json"
  code=$(jq -r '.exit_code // "?"' "$ended" 2>/dev/null)
  ticket=$(jq -r '.ticket // empty' "$rec" 2>/dev/null)
  log=$(jq -r '.log // empty' "$rec" 2>/dev/null)
  [ -n "$log" ] || log="$SWARM_LOGS/$rid.log"
  last=$(final_line "$log")
  printf '%s\n' "$rid" >> "$SEEN_ENDED"
  # The route the driver took and its time from claim to PR, off the run's record (steps/size.sh).
  rt=""; drec="${DRIVER_DIR:-$STATE_DIR/driver}/${ticket:-none}/state.json"
  [ -z "$ticket" ] || [ ! -f "$drec" ] || rt=$(jq -r 'if (.route // "") == "" then empty
      else "\troute=\(.route) size=\(.size // "?")\(if .claim_to_pr_secs then " claim_to_pr=\(.claim_to_pr_secs)s" else "" end) why=\((.size_reason // "") | gsub("[\t\n]"; " ") | .[0:160])" end' "$drec" 2>/dev/null)
  printf '%s\tended\t%s\t%s\texit=%s %s%s\n' "$(swarm_stamp)" "$rid" "${ticket:-?}" "$code" "$last" "$rt" >> "$COORD_DIR/runs.log"
  say "ended: $rid exit $code — ${last:-no result line}"
  cps_err=""
  case "$code:$last" in "${DRIVER_E_MACHINE:-33}:"*"machine fault: cannot claim: "*) cps_err="${last#*cannot claim: }"; cps_err="${cps_err%% — *}" ;; esac
  CPS_ROWS="$CPS_ROWS$(jq -r '.ended_at // ""' "$ended" 2>/dev/null)"$'\t'"$rid"$'\t'"$cps_err"$'\n'
  case "$code" in
    ghost|"${DRIVER_E_UNREAD:-26}"|"${DRIVER_E_MACHINE:-33}"|"${DRIVER_E_HAS_PR:-31}"|"${DRIVER_E_ELSEWHERE:-36}") ;;
    # A claim lost to another machine's coordinator is the race's, not the ticket's.
    "${DRIVER_E_REQUEUE:-28}") case "$last" in *"peer took the claim"*) ;; *) limit_hit "$log" || auth_stop "$log" "$last" || no_progress "$ticket" "$rid" "$code" "$last" "$(run_secs "$rec" "$ended")" ;; esac ;;
    *) limit_hit "$log" || auth_stop "$log" "$last" || no_progress "$ticket" "$rid" "$code" "$last" "$(run_secs "$rec" "$ended")" ;;
  esac
  # Its last word is the newest on the ticket: a wait it ends on replaces an older one.
  if [ -n "$ticket" ]; then
    if [ "$code" = 0 ] && why=$(coord_wait_reason "$log"); then
      coord_wait_note "$ticket" "$rid" "$(jq -r '.ended_at // empty' "$ended" 2>/dev/null)" "$why"
      say "wait: #$ticket ended waiting on a human ($why) — not re-picked until that changes"
    else coord_wait_clear "$ticket"; fi
  fi
  if [ "$code" = ghost ]; then
    # The tick ended it below: its process was long gone and its pid now names another.
    :
  elif limit_hit "$log"; then
    event "usage-limit:$rid" usage-limit false "$ticket" "" "run $rid stopped on the plan's usage limit"
    cut_off "$ticket" "$rid" "$log" "the plan's usage limit"
  elif swarm_login_log_lost "$log"; then
    event "login-lost:$rid" login-lost false "$ticket" "" "run $rid stopped: the CLI is not logged in"
    cut_off "$ticket" "$rid" "$log" "a lost login"
    # One outage, one owner notice: the auth hold's, raised below under any hold.
    coord_shadow || swarm_auth_hold >/dev/null || swarm_auth_hold_write "$(swarm_api_auth_log "$log") (run $rid)"
  elif [ "$code" = "${DRIVER_E_REQUEUE:-28}" ]; then
    # The driver put it back on the queue itself (a usage limit, a claim another run holds): nothing to judge.
    event "requeued:$rid" requeued false "$ticket" "" "run $rid requeued itself: ${last:-no result line}"
  elif [ "$code" = "${DRIVER_E_HAS_PR:-31}" ]; then
    # The ticket already has an open PR: it merges, or the rebuild pass closes it and builds fresh.
    say "has a PR: run $rid found #${ticket:-?}'s open pull request and built nothing — it merges, or is rebuilt once it cannot (coordinator.rebuildAfterMin)"
    # THE RECORD IT SET ASIDE IS THE ONLY THING THAT COULD RESUME THE DRAFT (agent-harness#878).
    # With it aside the ticket has an open PR and no build here, so every later tick skips
    # it. Said once, to whoever clears it, with where the record went.
    if [ -n "$ticket" ] && aside=$(find "${DRIVER_DIR:-$STATE_DIR/driver}" -maxdepth 1 -name "$ticket.stale-*" 2>/dev/null | sort | tail -1) && [ -n "$aside" ]; then
      say "set aside: #$ticket's build record was moved to $aside — its draft PR will not resume until that record is back, or the draft is closed"
      coord_shadow || bash "$NOTIFY" "record-set-aside:$ticket:$rid" "#$ticket's build record was set aside ($aside) and its draft PR now has no build: bring the record back or close the draft" >/dev/null 2>&1 || true
    fi
  elif [ "$code" = "${DRIVER_E_ELSEWHERE:-36}" ]; then
    # Started in this project's repo by something other than this tick: nothing was claimed or cut.
    say "another repo's: run $rid was started here on #${ticket:-?}, which its repo label sends elsewhere — nothing was claimed or built; it stays ready"
  elif [ "$code" = "${DRIVER_E_MACHINE:-33}" ]; then
    # The machine's, never the ticket's: an API error twice, or a host missing a tool. Left ready.
    case "$last" in
      *"machine fault: this host has no"*)
        if event "host-tools:$(swarm_day)" host-tools false "" "" "${last#*machine fault: }"; then
          bash "$NOTIFY" --class owner "host-tools:$(swarm_day)" "A build host is missing tools the builds need: ${last#*machine fault: }"
        fi
        say "machine: run $rid did not start #${ticket:-?} — ${last#*machine fault: }" ;;
      *"machine fault: cannot claim: "*)
        cerr="${last#*cannot claim: }"
        say "machine: run $rid cannot claim #${ticket:-?}: ${cerr%% — *}" ;;
      *) say "machine: run $rid hit an API error twice on #${ticket:-?} — left ready, the next tick picks it again" ;;
    esac
  elif [ "$code" = 26 ]; then
    # The driver's DRIVER_E_UNREAD: GitHub could not be read, nothing parked, the ticket is picked again.
    say "unread: run $rid left #${ticket:-?} as it was — GitHub could not be read; the next tick tries again"
  elif [ "$code" != 0 ] || printf '%s' "$last" | grep -qiE 'park|stood down|stand down|blocked|cannot continue'; then
    event "stood-down:$rid" stood-down true "$ticket" "" "run $rid ended exit $code: ${last:-no result line}"
  fi
done

# Claim pushes failing in a row on this host, in the order the runs ended (the loop above is glob order).
CPS_N=0; CPS_ERR=""; CPS_RID=""
[ -f "$CPS_FILE" ] && IFS=$'\t' read -r CPS_N CPS_ERR CPS_RID < "$CPS_FILE"
case "$CPS_N" in ''|*[!0-9]*) CPS_N=0 ;; esac
if [ -n "$CPS_ROWS" ]; then
  while IFS=$'\t' read -r _ cps_r cps_e; do
    [ -n "$cps_r" ] || continue
    if [ -n "$cps_e" ]; then
      CPS_N=$((CPS_N+1)); CPS_ERR="$cps_e"
      [ "$CPS_N" -lt 3 ] || [ -n "$CPS_RID" ] || CPS_RID="$cps_r"
    else CPS_N=0; CPS_ERR=""; CPS_RID=""; fi
  done < <(printf '%s' "$CPS_ROWS" | sort -t$'\t' -k1,1)
  printf '%s\t%s\t%s\n' "$CPS_N" "$CPS_ERR" "$CPS_RID" > "$CPS_FILE"
fi
CLAIM_HOLD=""
if [ "$CPS_N" -ge 3 ]; then
  CLAIM_HOLD="3 claim pushes in a row failed on this host ($CPS_N so far; last: $CPS_ERR)"
  if event "claim-push-fails:$COORD_HOST:${CPS_RID:-?}" claim-push-fails false "" "" "$COORD_HOST takes no builds: $CLAIM_HOLD"; then
    bash "$NOTIFY" --class owner "claim-push-fails:$COORD_HOST:${CPS_RID:-?}" "claim-push-fails: $COORD_HOST starts no builds: $CPS_N claim pushes in a row failed — git said: $CPS_ERR. Repair that clone, then rm $CPS_FILE"
  fi
fi

# ---- 3. live and frozen runs -------------------------------------------------
# A run's last sign of progress: its log, and any progress_paths its record names
# (a directory counts by the newest file under it). A driver run prints only at
# step boundaries while its build step streams into its state dir, so the log
# alone would read a long build step as frozen.
progress_mtime() { # <record> <log>
  local best m p f
  best=$(coord_mtime "$2")
  while IFS= read -r p; do
    [ -n "$p" ] && [ -e "$p" ] || continue
    if [ -d "$p" ]; then
      while IFS= read -r f; do
        m=$(coord_mtime "$f"); [ "$m" -gt "$best" ] && best=$m
      done < <(find "$p" -type f 2>/dev/null)
    else
      m=$(coord_mtime "$p"); [ "$m" -gt "$best" ] && best=$m
    fi
  done < <(jq -r '.progress_paths[]? // empty' "$1" 2>/dev/null)
  printf '%s' "$best"
}
NOW=$(swarm_now)
LIVE=0; LIVE_TICKETS=""; LIVE_RECS=""; RUN_BEATS=""; TRACKED_PIDS=""
for rec in "$RUNS_DIR"/claim-*.json; do
  [ -f "$rec" ] || continue
  # A run whose pid now answers for another process (macOS reuses pids) is over:
  # it gets its .ended, so nothing still asking a bare `kill -0` counts it.
  if swarm_record_ghost "$rec"; then
    rid=$(basename "$rec" .json); gp=$(jq -r '.child_pid // .pid // "?"' "$rec" 2>/dev/null)
    if coord_shadow; then say "ghost: would end $rid — its pid $gp now belongs to another process"
    else swarm_mark_ghost "$rec"; say "ghost: ended $rid — its pid $gp now belongs to another process ($(ps -o comm= -p "$gp" 2>/dev/null | sed 's#.*/##'))"; fi
    continue
  fi
  swarm_record_alive "$rec" || continue
  LIVE=$((LIVE+1)); LIVE_RECS="$LIVE_RECS$rec"$'\n'
  TRACKED_PIDS="$TRACKED_PIDS $(jq -r '[.pid, .child_pid] | map(select(. != null)) | map(tostring) | join(" ")' "$rec" 2>/dev/null)"
  rid=$(basename "$rec" .json)
  ticket=$(jq -r '.ticket // empty' "$rec" 2>/dev/null)
  LIVE_TICKETS="$LIVE_TICKETS${ticket:-?} "
  log=$(jq -r '.log // empty' "$rec" 2>/dev/null)
  [ -f "$log" ] || continue
  seen_at=$(progress_mtime "$rec" "$log")
  RUN_BEATS="$RUN_BEATS$(coord_run_beat "${ticket:-?}" "$seen_at" "$log")"$'\n'
  quiet=$(( (NOW - seen_at) / 60 ))
  if [ "$quiet" -ge "$COORD_FROZEN_MIN" ]; then
    event "frozen:$rid:$seen_at" frozen true "$ticket" "" "run $rid: no log growth for ${quiet} min" || true
  fi
done
# A build no record owns (hand-run, briefed) still holds a place under the cap. One that is
# not the installed kit's (a suite's build-ticket <fixture number> from a development clone
# or a temp tree) holds none: it is named, never counted (host-heavy.sh).
UNTRACKED_SAID=""; TEST_BUILDS=0; TEST_BUILDS_SAID=""; TEST_SWEEPS=0
# shellcheck disable=SC2086  # a list of pids, split on purpose
while IFS=$'\t' read -r _upid ukind ulabel uwhy; do
  [ -n "$ukind" ] || continue
  if [ -n "$uwhy" ]; then
    if [ "$ukind" = build ]; then TEST_BUILDS=$((TEST_BUILDS+1)); TEST_BUILDS_SAID="$TEST_BUILDS_SAID, $ulabel"
    else TEST_SWEEPS=$((TEST_SWEEPS+1)); fi
    continue
  fi
  LIVE=$((LIVE+1))
  if [ "$ukind" = build ]; then UNTRACKED_SAID="$UNTRACKED_SAID, $ulabel"
  elif [ "$ulabel" = - ]; then UNTRACKED_SAID="$UNTRACKED_SAID, $ukind"
  else UNTRACKED_SAID="$UNTRACKED_SAID, $ukind $ulabel"; fi
done < <(host_heavy_untracked $TRACKED_PIDS)
LIVE_SAID="${LIVE_TICKETS% }"
[ -z "$UNTRACKED_SAID" ] || LIVE_SAID="${LIVE_SAID:+$LIVE_SAID }untracked: ${UNTRACKED_SAID#, }"
NOT_COUNTED=""
[ "$TEST_BUILDS" -eq 0 ] || NOT_COUNTED="$TEST_BUILDS test build(s) ${TEST_BUILDS_SAID#, }"
[ "$TEST_SWEEPS" -eq 0 ] || NOT_COUNTED="${NOT_COUNTED:+$NOT_COUNTED; }$TEST_SWEEPS test hook sweep(s)"
[ -z "$NOT_COUNTED" ] || LIVE_SAID="${LIVE_SAID:+$LIVE_SAID }not counted: $NOT_COUNTED"
say "live: $LIVE run(s) ${LIVE_SAID:+[$LIVE_SAID]}"

# ---- 4. pull requests --------------------------------------------------------
# One read of the open PRs serves the whole tick and the queue refresh. A refused
# read (GitHub rate-limiting the token every builder shares) falls back to the
# last good one while it is fresh enough: the starts go on, and nothing judged or
# sent to the owner is decided on it.
# The read also refreshes the shared copy (gh_open_prs) the watcher, the status
# line, repair-watch and the live view take instead of asking GitHub themselves.
PRS_STALE=0
ALLOWANCE=$(gh_allowance_read) || ALLOWANCE=""
# The GitHub allowance under its low mark on any host: the token is the fleet's.
# Read once, here: the fleet file is rewritten later in the tick.
GH_LOW=$(gh_allowance_low) || GH_LOW=""
PRS=$(gh_open_prs 0); PRS_RC=$?
if [ -n "$PRS" ] && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$PRS"; then
  coord_snap_save prs "$PRS"
elif PRS=$(coord_snap_load prs); then
  PRS_STALE=1
  say "open PRs: could not be read$({ [ "$PRS_RC" -eq "$GH_WAIT" ] || gh_backoff_active >/dev/null; } && echo " (GitHub's rate limit — a wait, not an empty list)") — working from the snapshot taken $(coord_snap_age prs) min ago"
else
  PRS=""
  [ "$PRS_RC" -ne "$GH_WAIT" ] || say "open PRs: not read — GitHub's rate limit refused it and there is no snapshot; this tick decides nothing about pull requests"
fi
# The open-work cap is counted in 4d, once the claims are read: only work being finished counts.
OPEN_PRS=""; OVER_PR_CAP=""; OPEN_PR_SAID=""
if [ -n "$PRS" ] && [ "$PRS_STALE" = 0 ]; then
  # THE SIGN-OFF HOLD'S OWN CHECK IS NOT A RED. It is red BY the hold and goes green
  # when the owner signs; a rebuild can do nothing for it. #12827 shipped, was
  # respawned 15 minutes later on that check alone, and parked on it.
  HOLD_CHECK="${COORDINATOR_HOLD_CHECK:-$(swarm_opt coordinator.holdCheck approval)}"
  # A CHECK THAT WARNS UNTIL THE RELEASE IS NOT A RED (release.nonBlockingChecks): it
  # starts no rebuild clock. repair-watch notes it on the PR.
  NB_CHECKS=$(release_nonblocking_json)
  # evidence_note <pr> <sha> — once per head: the PR says its shots were not captured and it ships.
  evidence_note() {
    local f="$COORD_DIR/evidence-noted.tsv"
    grep -qxF "$1	$2" "$f" 2>/dev/null && return 0
    coord_shadow && { say "PR #$1: would note Evidence not captured"; return 0; }
    swarm_gh pr comment "$1" --repo "$REPO_SLUG" --body "Evidence: not captured ($EV_CHECK failed on $(printf '%s' "$2" | cut -c1-7), a check $INTEGRATION_BRANCH does not require); $RELEASE_EVIDENCE_NOTE. Merge first: this PR ships on its required checks." >/dev/null 2>&1 \
      && printf '%s\t%s\n' "$1" "$2" >> "$f" && say "PR #$1: Evidence not captured — noted on the PR, it ships on its required checks"
  }
  # MERGE FIRST: ONLY WHAT THE LIVE RULES REQUIRE IS A RED. A red on a check develop does
  # not require (the Evidence capture, #14601) is a warning: no judge, no owner question.
  REQ_LIVE=null
  if release_merge_first; then REQ_LIVE=$(pr_red_required 2>/dev/null) || REQ_LIVE=null; fi
  jq -e 'type == "array"' >/dev/null 2>&1 <<<"$REQ_LIVE" || REQ_LIVE=null
  EV_CHECK=$(release_evidence_check)
  # A PR RED TOO LONG WITH NOTHING FIXING IT IS THE OWNER'S (coordinator.redReportMin,
  # 120). red-since.<mode>.tsv holds <pr> \t <head> \t <epoch first seen red>: a new
  # head starts the clock again, and a PR no longer red leaves the file this tick.
  RED_SINCE="$COORD_DIR/red-since.$(coord_mode).tsv"; RED_NOW=$(mktemp)
  COORD_RED_REPORT_MIN="${COORDINATOR_RED_REPORT_MIN:-$(swarm_opt coordinator.redReportMin 120)}"
  case "$COORD_RED_REPORT_MIN" in ''|*[!0-9]*) COORD_RED_REPORT_MIN=120 ;; esac
  red_age_min() { # <pr> <sha> — minutes since this head was first seen red
    local since now; now=$(swarm_now)
    since=$(awk -F'\t' -v p="$1" -v h="$2" '$1 == p && $2 == h { print $3; exit }' "$RED_SINCE" 2>/dev/null)
    case "$since" in ''|*[!0-9]*) since=$now; printf '%s\t%s\t%s\n' "$1" "$2" "$now" >> "$RED_SINCE" ;; esac
    printf '%s\t%s\n' "$1" "$2" >> "$RED_NOW"
    echo $(( (now - since) / 60 ))
  }
  red_report() { # <pr> <sha> <ticket> <age-min> <title> <failing> <why>
    local key="red-2h:$1:$2" on
    if [ "$6" = "-" ]; then on="$7"; else on="failing $6"; fi
    event "$key" red-2h false "$3" "$1" "red for $4 min with nothing fixing it: $on" || return 0
    bash "$NOTIFY" --class owner "$key" "PR #$1 ($5) has been red for $(( $4 / 60 ))h $(( $4 % 60 ))m with nothing fixing it: $on"
  }
  # argv-bounded: the few check names release.nonBlockingChecks lists, and the live required set.
  printf '%s' "$PRS" | jq -r --arg pre "$BRANCH_PREFIX" --arg hold "$HOLD_LABEL" --arg gate "$HOLD_CHECK" --argjson nb "$NB_CHECKS" --argjson req "$REQ_LIVE" "$BRANCH_TICKET_JQ$RELEASE_NB_JQ"'
    def needed: if $req == null then true else ((.name // .context // "") | ascii_downcase) as $n | ($req | index([$n])) != null end;
    .[] | select(.isDraft | not) | select((.headRefName | branch_ticket($pre)) != "")
    | ((.statusCheckRollup // []) | newest_runs | map(select(((.name // .context // "") | ascii_downcase) | contains($gate | ascii_downcase) | not))) as $all
    | ($all | map(select(release_nb($nb) | not) | select(needed))) as $c
    | ($all | map(select(release_nb($nb) or (needed | not)) | select(release_red) | (.name // .context // "?")) | unique | join(", ")) as $warn
    # Settled = no CHECK RUN still running. A pending commit status is a wait on something
    # outside CI (such as a design-critic verdict), so it never holds a real red back.
    | ($c | map(select((.status // "COMPLETED") != "COMPLETED")) | length) as $pending
    | ($c | map(select((.conclusion // .state // "") | test("FAILURE|ERROR|TIMED_OUT|CANCELLED|ACTION_REQUIRED"))) | length) as $failed
    | ([.labels[]?.name] | index($hold)) as $held
    | (.headRefName | branch_ticket($pre)) as $t
    | ($c | map(select((.conclusion // .state // "") | test("FAILURE|ERROR|TIMED_OUT|CANCELLED|ACTION_REQUIRED")) | (.name // .context // "?")) | unique | join(", ") | if . == "" then "-" else . end) as $fails
    | ((.title // "") | gsub("[\t\n\r]"; " ") | if . == "" then "untitled" else . end) as $title
    | if .mergeStateStatus == "DIRTY" then [ "red", .number, .headRefOid, $t, "-", $title, "clashes with the integration branch" ]
      elif $pending == 0 and $failed > 0 then [ "red", .number, .headRefOid, $t, $fails, $title, "checks settled red" ]
      elif $pending == 0 and $warn != "" then [ "warn", .number, .headRefOid, $t, "-", $title, $warn ]
      else empty end
    | @tsv' 2>/dev/null \
  | while IFS=$'\t' read -r kind pr sha t fails title why; do
      case "$kind" in
        red)
          age=$(red_age_min "$pr" "$sha")
          # No judge and no fixer: the rebuild pass below owns every red PR. Red this long
          # with nothing working it means the pass could not take it (a person holds it, or
          # its base is red): the owner is told.
          if [ "$COORD_RED_REPORT_MIN" -gt 0 ] && [ "$age" -ge "$COORD_RED_REPORT_MIN" ] && ! swarm_ticket_live "$t"; then
            red_report "$pr" "$sha" "$t" "$age" "$title" "$fails" "$why"
          fi ;;
        warn) say "PR #$pr: red only on $why — a warning until the release (release.nonBlockingChecks, or a check $INTEGRATION_BRANCH does not require), not a red"
              case ", $why, " in *", $EV_CHECK, "*) evidence_note "$pr" "$sha" ;; esac ;;
      esac
    done
  # Only the heads red this tick keep their clock.
  awk -F'\t' 'NR == FNR { now[$1 "\t" $2] = 1; next } ($1 "\t" $2) in now' "$RED_NOW" "$RED_SINCE" > "$RED_SINCE.$$" 2>/dev/null \
    && mv -f "$RED_SINCE.$$" "$RED_SINCE"
  rm -f "$RED_NOW" "$RED_SINCE.$$"
  # Sign-offs reach the owner in batches, the moment a batch fills: one entry per
  # full set of green held PRs not already sent, keyed on that set.
  BATCHED="$COORD_DIR/signoff-batched.$(coord_mode)"
  printf '%s' "$PRS" | bash "$SIGNOFF" batches "$BATCHED" 2>/dev/null \
  | while IFS=$'\t' read -r key prs; do
      case "$key" in signoff-batch:*) ;; *) continue ;; esac
      if event "$key" signoff false "" "${prs// /,}" "a batch of screens is green and waiting on sign-off"; then
        bash "$NOTIFY" --class owner "$key" "$(printf '%s' "$prs" | wc -w | tr -d ' ') screens are ready for your sign-off: PR #${prs// /, #}"
      fi
      printf '%s\n' "${key#signoff-batch:}" | tr ',' '\n' | awk -F@ '{print "pr:" $1 ":" $2}' >> "$BATCHED"
    done
fi

# ---- 4b. runs the wall cut off -------------------------------------------------
# Back to the front of the queue with their worktree named, or the restart begins from nothing.
has_open_pr() { # <ticket>
  printf '%s' "${PRS:-[]}" | jq -e --arg pre "$BRANCH_PREFIX" --arg t "$1" \
    "$BRANCH_TICKET_JQ"'any(.[]; .headRefName | branch_is_ticket($pre; $t))' >/dev/null 2>&1
}
requeue_cut() { # <ticket> <run-id> <log> <why> — 0 once settled, 1 to try again next tick
  local t="$1" rid="$2" log="$3" why="$4" st cls wt sid note old
  st=$(swarm_gh issue view "$t" --repo "$REPO_SLUG" --json state -q .state 2>/dev/null)
  [ -n "$st" ] || { say "cut: #$t could not be read — trying again next tick"; return 1; }
  [ "$st" = OPEN ] || { say "cut: #$t is $st — not re-queued"; return 0; }
  cls=new
  wt=$(sed -n 1p "$RUNS_DIR/$rid.worktrees" 2>/dev/null)
  sid=$(grep -o '"session_id":"[^"]*"' "$log" 2>/dev/null | head -1 | cut -d'"' -f4)
  note="Resume: run $rid was cut off by $why before it handed off.${wt:+ Its worktree: $wt.} Carry on from its branch and commits; do not start over.${sid:+ Its session: $sid.}"
  old=$(jq -r --argjson n "$t" '.tickets[]? | select(.n == $n) | .note // empty' "$COORD_QUEUE" 2>/dev/null)
  case "$old" in Resume:*"Earlier note: "*) old="${old#*Earlier note: }" ;; Resume:*) old="" ;; esac
  [ -z "$old" ] || note="$note Earlier note: $old"
  coord_act_log requeue "$t" "$cls — cut off by $why"
  if coord_shadow; then say "would re-queue #$t ($cls) at the front of its priority — cut off by $why"; return 0; fi
  if bash "$QUEUE" add "$t" --class "$cls" --note "$note" --first >/dev/null 2>&1; then
    say "re-queued #$t ($cls) at the front of its priority — cut off by $why"; return 0
  fi
  say "cut: could not re-queue #$t — trying again next tick"; return 1
}
if [ -s "$CUT_PENDING" ]; then
  : > "$CUT_PENDING.next"
  while IFS=$'\t' read -r t rid log why; do
    [ -n "${t:-}" ] || continue
    requeue_cut "$t" "$rid" "$log" "$why" || printf '%s\t%s\t%s\t%s\n' "$t" "$rid" "$log" "$why" >> "$CUT_PENDING.next"
  done < "$CUT_PENDING"
  mv -f "$CUT_PENDING.next" "$CUT_PENDING"
fi

# A pre-push check red on the trunk itself is ONE ticket at the front of the queue, filed
# before the starts so a builder takes it this tick; every push it refused went out base-red.
DEVELOP_RED_PENDING="${DEVELOP_RED_FILE:-$STATE_DIR/swarm/develop-red.tsv}"
if [ -s "$DEVELOP_RED_PENDING" ]; then
  bash "${COORDINATOR_DEVELOP_RED:-$SELF_DIR/develop-red.sh}" file $(coord_shadow && echo dry) 2>&1 | while IFS= read -r l; do say "develop red: $l"; done
fi

# The waits recorded this tick, snapshotted while the open PRs are fresh.
[ -n "${PRS:-}" ] && [ "$PRS_STALE" = 0 ] && coord_wait_snap_pending

# ---- 5. spawn ----------------------------------------------------------------
# Labels that keep a ticket from any agent: the swarm's own list, plus gated.
stop_labels() { { swarm_blocking_labels; printf '%s\n' "$LBL_GATED" "$LBL_EXTERNAL_BLOCKED"; } | awk 'NF && !seen[$0]++'; }
# Fails closed: a claim list nobody could read is not "nothing claimed".
# Rows: <ticket> \t <host> \t <step>. The claim refs live on origin, so every host
# reads every other host's claims: what one machine holds, every machine skips.
claims() {
  if [ -n "${COORDINATOR_CLAIMS_CMD:-}" ]; then $COORDINATOR_CLAIMS_CMD; return; fi
  local j; j=$(bash "$CL" list --json 2>/dev/null)
  jq -e 'type == "array"' >/dev/null 2>&1 <<<"$j" || return 1
  jq -r '.[] | "\(.issue)\t\(.host // "")\t\(.step // "")"' <<<"$j"
}
CLAIMS_OK=1; CLAIM_ROWS=$(claims 2>/dev/null) || CLAIMS_OK=0
CLAIMED=$(printf '%s\n' "$CLAIM_ROWS" | cut -f1 | grep -E '^[0-9]+$')

ticket_open_pr() { # <ticket> — echoes the number of its open PR, draft or not
  local n
  n=$(printf '%s' "${PRS:-[]}" | jq -r --arg pre "$BRANCH_PREFIX" --arg t "$1" \
    "$BRANCH_TICKET_JQ"'[.[] | select(.headRefName | branch_is_ticket($pre; $t)) | .number] | first // empty' 2>/dev/null)
  [ -n "$n" ] && printf '%s' "$n"
}
ticket_open_pr_draft() { # <ticket> — echoes true when its open PR is a draft
  printf '%s' "${PRS:-[]}" | jq -r --arg pre "$BRANCH_PREFIX" --arg t "$1" \
    "$BRANCH_TICKET_JQ"'[.[] | select(.headRefName | branch_is_ticket($pre; $t)) | .isDraft] | first // empty' 2>/dev/null
}
# ---- 4c. rebuild, don't repair -------------------------------------------------
# Every open ticket PR that is stuck — a required check settled red, a clash, a draft
# nothing builds — past coordinator.rebuildAfterMin is closed and its ticket queued fresh
# (rebuild.sh). Before that, or with the rebuild off, one red on its own code goes back to
# its builder for coordinator.fixRounds fix rounds on its own branch, then parks for the PM.
# Never on a claim list nobody could read: a claimed ticket is being worked.
if [ "$CLAIMS_OK" = 1 ]; then rebuild_pass; rebuild_pass_clones
else say "rebuild: the claim list could not be read — no PR is rebuilt this tick"; fi

# ---- 4d. the open work: being finished, or not counted ------------------------
# THE OPEN-WORK CAP (owner call 2026-10-22): new work started faster than finished work
# could land left 100 open PRs for ~5 builders. Over coordinator.openPrCap open PRs no
# new ticket starts. A CAP WAITS ONLY ON WORK SOMETHING IS FINISHING: on 23 Oct 19 open
# PRs held every start, 17 clashing, none claimed, and 0 builds ran. So each open PR the
# cap counts is being finished: claimed, live, waiting on CI or a merge, or stuck and on
# the rebuild clock (which closes it once it cannot merge). One nothing can finish
# without a person (a person's stop or wait, a draft nothing builds) is not counted.
# Read from the tick's PR read, plus one batched ticket read.
. "$SELF_DIR/open-work.sh" || exit 1
FINISH_OUT=""
finish_pr_rows() { # pr \t ticket (- for none: a tab IFS folds an empty field) \t draft 0|1 \t do-not-merge 0|1 \t updatedAt
  printf '%s' "${PRS:-[]}" | jq -r --arg pre "$BRANCH_PREFIX" --arg dnm "${LBL_DO_NOT_MERGE:-do-not-merge}" "$BRANCH_TICKET_JQ"'
    sort_by(.number) | .[]
    | [ .number, (.headRefName | branch_ticket($pre) | if . == "" then "-" else . end), (if .isDraft then 1 else 0 end),
        (if any(.labels[]?; .name == $dnm) then 1 else 0 end), (.updatedAt // "") ] | @tsv' 2>/dev/null
}
# The labels that mean a person acts next on the ticket. A park or the sign-off hold is not
# one here: a PR waiting on either is still open work (rebuild.sh leaves it alone).
# A PR parked for the PM after its fix rounds stays open (rebuild_park_open) and is not
# counted while labels.decision names the PM's label, as the kit's config does.
finish_person_labels() {
  printf '%s\n' "$LBL_NEEDS_HUMAN" "$LBL_OWNER_DECISION" "$LBL_BLOCKED" "$LBL_EXTERNAL_BLOCKED" "$LBL_GATED" "$LBL_BATCHED" $DECISION_LABELS \
    | awk 'NF && !seen[$0]++'
}
finish_open_work() {
  local pr t draft dnm at rows need="" total=0 counted=0 meta lab l stop fl metas="{}"
  rows=$(finish_pr_rows)
  fl=$(finish_person_labels)
  not_counted() { FINISH_OUT="$FINISH_OUT${FINISH_OUT:+; }#$1 $2"; }
  while IFS=$'\t' read -r pr t draft dnm at; do
    [ -n "${pr:-}" ] || continue
    total=$((total+1))
    [ "$t" != - ] || { not_counted "$pr" "is no ticket's"; continue; }
    [ "$dnm" = 0 ] || { not_counted "$pr" "carries ${LBL_DO_NOT_MERGE:-do-not-merge}"; continue; }
    if grep -qx "$t" <<<"$CLAIMED" || swarm_ticket_live "$t"; then counted=$((counted+1)); continue; fi
    # A DRAFT NOTHING IS BUILDING IS NOT IN FLIGHT (owner, 2026-10-24): after the 14:20Z reset 10
    # of 13 open PRs were parked drafts no run held, and the cap stopped every start, Voices too.
    # Its rebuild clock still runs (rebuild.sh); it only stops counting.
    if [ "$draft" = 1 ]; then not_counted "$pr" "is a draft nothing is building"; continue; fi
    need="$need$pr"$'\t'"$t"$'\n'
  done <<< "$rows"
  # shellcheck disable=SC2046  # a list of numbers, split on purpose
  [ -z "$need" ] || metas=$(gh_issues_batch $(printf '%s' "$need" | cut -f2 | sort -un) 2>/dev/null) || metas="{}"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$metas" || metas="{}"
  while IFS=$'\t' read -r pr t; do
    [ -n "${pr:-}" ] || continue
    meta=$(jq -r --arg n "$t" '.[$n] // empty | (.state // "OPEN") + " " + ((.labels // []) | join(","))' <<<"$metas" 2>/dev/null)
    if [ -z "$meta" ]; then counted=$((counted+1)); say "finish: #$t (PR #$pr) could not be read — counted"; continue; fi
    [ "${meta%% *}" = OPEN ] || { not_counted "$pr" "its ticket #$t is ${meta%% *}"; continue; }
    lab=${meta#* }; stop=""
    while read -r l; do
      [ -n "$l" ] || continue
      case ",$lab," in *",$l,"*) stop="$l"; break ;; esac
    done <<< "$fl"
    [ -z "$stop" ] || { not_counted "$pr" "waits on a person ($stop)"; continue; }
    if stop=$(driver_repo_foreign "$lab"); then not_counted "$pr" "belongs to $stop"; continue; fi
    counted=$((counted+1))
  done <<< "$need"
  OPEN_PRS=$counted
  [ -z "$FINISH_OUT" ] || say "finish: $((total - counted)) of $total open PR(s) not counted — nothing finishes them without a person: $FINISH_OUT"
}
if [ "$COORD_OPEN_PR_CAP" -gt 0 ] && [ -n "$PRS" ]; then
  if [ "$CLAIMS_OK" = 1 ]; then finish_open_work
  else OPEN_PRS=$(jq 'if type == "array" then length else empty end' <<<"$PRS" 2>/dev/null); fi
  case "$OPEN_PRS" in ''|*[!0-9]*) OPEN_PRS="" ;; esac
fi
if [ -n "$OPEN_PRS" ]; then
  if [ "$OPEN_PRS" -gt "$COORD_OPEN_PR_CAP" ]; then
    OVER_PR_CAP=1; OPEN_PR_SAID="open changes $OPEN_PRS / cap $COORD_OPEN_PR_CAP: finishing before starting"
  else OPEN_PR_SAID="open changes $OPEN_PRS / cap $COORD_OPEN_PR_CAP: new work may start"; fi
  say "$OPEN_PR_SAID"
fi

spawn_block() { # <ticket> <class> [note] — echoes why not, returns 0 when blocked
  local t="$1" cls="$2" note="${3:-}" meta st lab l
  grep -qx "$t" <<<"$CLAIMED" && { echo "claimed"; return 0; }
  swarm_ticket_live "$t" && { echo "already running"; return 0; }
  meta=$(coord_issue_meta "$t")
  [ -n "$meta" ] || { echo "could not be read"; return 0; }
  st=${meta%% *}; lab=${meta#* }
  [ "$st" = "OPEN" ] || { echo "$st"; return 0; }
  # A repo:<other> ticket is that repo's work, whatever queue it reached this one by.
  if l=$(driver_repo_foreign "$lab"); then echo "belongs to $l"; return 0; fi
  # A fix round of its own open PR (a "Fix: PR #<n>" note, rebuild.sh) is not stopped by the
  # ticket being in review: an open PR is what puts it there, so the round queued to mend
  # that PR waited for ever (#20947 sat queued six days, 2026-11-20 to 26). spawn_pr_block
  # still checks the note names the open PR and that it is red or clashing, or that a
  # person's finding stands unfixed on it (rebuild_fix_due).
  local fixrun=""; [ -z "$(rebuild_fix_note_pr "$note")" ] || fixrun=1
  while read -r l; do
    [ -n "$l" ] || continue
    [ -n "$fixrun" ] && [ "$l" = "$LBL_IN_REVIEW" ] && continue
    case ",$lab," in *",$l,"*) echo "$l"; return 0 ;; esac
  done <<< "$(stop_labels)"
  # NO RUN WITHOUT A CHANGE TO MAKE: a new build the queue seeded starts only on a ready
  # (or half-built) ticket; an entry with a note (a resume, an owner's answer) carries on
  # whatever its status.
  if [ "$cls" = new ] && [ -z "$note" ] && [ -n "$LBL_READY" ] \
     && case ",$lab," in *",$LBL_READY,"*|*",${LBL_PARTIAL:-$LBL_READY},"*) false ;; *) true ;; esac; then
    l=$(printf '%s' "$lab" | tr ',' '\n' | grep "^$STATUS_PREFIX" | head -1)
    echo "not $LBL_READY (${l:-no status})"; return 0
  fi
  # Respawned before the human moves, it ends on the same wait again.
  coord_wait_holds "$t" "$lab" && return 0
  # ONE TICKET, ONE CHANGE. A ticket with an open PR is never built again beside it: the PR
  # merges, or the rebuild pass closes it once it cannot and queues the ticket fresh. Only
  # this host's own unshipped build of it (a park's draft, answered) resumes on it, and a
  # fix round of that PR (a "Fix: PR #<n>" note, rebuild.sh) continues its branch while
  # the PR is still red or clashing, or a person's blocking finding on it has no fix.
  # A ticket built in a clone has its PR in that clone's repo: the same questions, asked there.
  local cn=""
  if cn=$(rebuild_clone_of "$t"); then rebuild_in_clone "$cn" spawn_pr_block "$t" "$note" clone; return $?; fi
  spawn_pr_block "$t" "$note"
}
spawn_pr_block() { # <ticket> <note> [clone] — the open-PR part of spawn_block; echoes why not, 0 when blocked
  local t="$1" note="${2:-}" pr="" fpr
  fpr=$(rebuild_fix_note_pr "$note")
  # That repo's open PRs unread this tick: a fix round is neither started blind nor thrown away.
  if [ "${3:-}" = clone ] && [ "${CLONE_PRS_READ:-0}" != 1 ]; then
    [ -z "$fpr" ] || { echo "its fix round waits — the open PRs of $REPO_SLUG were not read this tick"; return 0; }
    return 1
  fi
  if pr=$(ticket_open_pr "$t") && ! coord_unshipped_here "$t"; then
    if [ "$fpr" != "$pr" ]; then
      # A DRAFT NOTHING BUILDS, WITH THE REBUILD OFF, WAITS FOR EVER (agent-harness#878):
      # it cannot merge and nothing closes it. Said as that, every tick, not as a wait.
      if [ "$(ticket_open_pr_draft "$t")" = true ] && [ "${REBUILD_AFTER_MIN:-60}" = 0 ]; then
        echo "STUCK: its open PR #$pr is a draft no build on this machine holds, and the rebuild is off (coordinator.rebuildAfterMin 0) — nothing will ever resume it. Bring its build record back from the driver's <ticket>.stale-* copy, or close the draft"; return 0
      fi
      echo "has an open PR #$pr — it merges, or is rebuilt fresh once it cannot (coordinator.rebuildAfterMin)"; return 0
    fi
    rebuild_fix_due "$t" "$note" || {
      if [ "$(rebuild_fix_note_kind "$note")" = finding ]; then echo "its fix round waits — no finding a person named on PR #$pr stands unfixed now (fixed and waiting to be cleared, cleared, or a person holds the PR)"
      else echo "its fix round waits — PR #$pr is not red or clashing now"; fi
      return 0; }
  elif [ -n "$fpr" ] && [ -z "$pr" ]; then
    # The PR the round was for is gone: its brief would send a build to a branch nobody has.
    coord_shadow || bash "$QUEUE" remove "$t" >/dev/null 2>&1 || true
    echo "its fix round was for PR #$fpr, which is not open any more — taken off the queue"; return 0
  fi
  return 1
}
# coord_unshipped_here <ticket> — 0 when this host's driver record holds a build of it not yet shipped.
coord_unshipped_here() {
  jq -e '((.done // []) | length > 0) and ((.done // []) | index("ship") == null)' "${DRIVER_DIR:-$STATE_DIR/driver}/$1/state.json" >/dev/null 2>&1
}
# Answers given anywhere free their tickets before anything is picked.
OWNERQ="$SELF_DIR/owner-question.sh"
if ! coord_shadow; then bash "$OWNERQ" sync 2>&1 | while IFS= read -r l; do say "owner: $l"; done; fi

# The re-seed reads every scope's members and the claimable list, so it runs every
# coordinator.refreshEveryMin, not every tick, and reads the open PRs from this
# tick's copy rather than asking again.
REFRESH_STAMP="$COORD_DIR/refresh.stamp"
COORD_REFRESH_EVERY_MIN="${COORDINATOR_REFRESH_EVERY_MIN:-$(swarm_opt coordinator.refreshEveryMin 5)}"
case "$COORD_REFRESH_EVERY_MIN" in ""|*[!0-9]*) COORD_REFRESH_EVERY_MIN=5 ;; esac
# With a sheet owner set, every machine but the owner works the owner's order
# (coordinator-sheet.sh) and never seeds its own: two orders pick against each other.
SHEET_ROLE=$(coord_sheet_role); SHEET_HOLD=""
if [ "$SHEET_ROLE" = reader ]; then
  if coord_sheet_read; then
    coord_sheet_seed_queue "$SHEET_ORDER"
    say "sheet: working $COORD_SHEET_OWNER's order, $SHEET_AGE_MIN min old$([ "$SHEET_FROM" = copy ] && echo ' (the last copy read: GitHub could not be asked)') — $(jq 'length' <<<"$SHEET_ORDER") on it"
  else
    SHEET_HOLD="$SHEET_WHY"
    say "sheet: $SHEET_WHY"
  fi
  # The owner's per-host cap wins over a larger one, or none, here: env and a local config never lift it.
  # A cap of 0 is never published: it stops one machine, not the fleet.
  if [ -n "${SHEET_HOST_CAP:-}" ] && { [ -z "$COORD_CAP" ] || [ "$COORD_CAP" -gt "$SHEET_HOST_CAP" ]; }; then
    say "host cap: $SHEET_HOST_CAP per host (from the sheet; this machine's own was ${COORD_CAP:-none})"
    COORD_CAP=$SHEET_HOST_CAP
  else
    hc_sheet=""; [ -z "${SHEET_HOST_CAP:-}" ] || hc_sheet="; the sheet's is $SHEET_HOST_CAP"
    say "host cap: ${COORD_CAP:-none} per host (this machine's own$hc_sheet)"
  fi
elif [ -s "$COORD_QUEUE" ] && [ "${COORDINATOR_REFRESH:-1}" = 1 ]; then
  if until=$(gh_backoff_active); then
    say "queue: GitHub is rate-limiting this token until $(swarm_iso "$until") — working the queue as it stands"
  elif [ -n "$GH_LOW" ]; then
    say "queue: board refresh skipped — $(gh_limit_why) — working the queue as it stands"
  elif [ $(( $(swarm_now) - $(coord_mtime "$REFRESH_STAMP") )) -ge $(( COORD_REFRESH_EVERY_MIN * 60 )) ]; then
    pf=""; if [ "$PRS_STALE" = 0 ] && [ -s "$(coord_snap_file prs)" ]; then pf=$(coord_snap_file prs); fi
    if CLAIMABLE_PRS_FILE="$pf" bash "$QUEUE" refresh >/dev/null 2>&1; then touch "$REFRESH_STAMP"
    else say "queue: refresh failed — working the queue as it stands"; fi
  fi
fi

# ---- 4c. self-update ------------------------------------------------------------
# The fleet moves itself: no machine waits for a person to paste an update into it.
# A reader under the sheet's floor starts nothing new and updates now; this tick's own
# code is the old one, so the tick after the update is the first to take work again.
FLOOR_HOLD=""; HARNESS_RUNNING=$(harness_running_version)
if [ "$SHEET_ROLE" = reader ] && [ -n "${SHEET_MIN_HARNESS:-}" ] && [ -n "$HARNESS_RUNNING" ] \
   && harness_ver_lt "$HARNESS_RUNNING" "$SHEET_MIN_HARNESS"; then
  FLOOR_HOLD="this machine runs harness $HARNESS_RUNNING, under the sheet's floor $SHEET_MIN_HARNESS"
  say "floor: $FLOOR_HOLD — updating now"
  say "$(harness_self_update --floor)"
else
  say "$(harness_self_update)"
fi
# The companion plugins the builds lean on, to the set the sheet declares (plugin-ensure.sh).
say "$(harness_plugins_tick "$SHEET_ROLE" "${SHEET_PLUGINS:-}")"
# A host whose builds cannot run their step's skill takes none, and says why on the sheet.
COORD_CLI_VERSION=$(harness_claude_cli_version)
SKILL_HOLD=$(coord_skill_hold "$COORD_CLI_VERSION" "$HARNESS_RUNNING") || SKILL_HOLD=""
# A host whose Claude login is lost starts nothing: every build would die at its first call.
# A shadow tick only reads the hold: a probe is a paid call and can move the real hold.
coord_shadow || swarm_auth_check >/dev/null || true
AUTH_HOLD=$(swarm_auth_hold) && AUTH_HOLD=$(printf '%s' "$AUTH_HOLD" | cut -c1-240) || AUTH_HOLD=""
AUTH_SINCE=$(swarm_usage_hold_field "${SWARM_AUTH_HOLD_FILE:-$STATE_DIR/auth-hold}" 1 2>/dev/null)

# Every queued ticket's state and labels in one batched read (50 to a request),
# in place of one `gh issue view` per ticket: 59 of a tick's 101 calls were those.
# What a refused read misses comes from the last good snapshot while it is fresh.
ISSUES=""; ISSUES_OK=1
# The live runs' tickets too, and the runs that ended inside the live view's window: its finished list says
# where each of those tickets stands now from this read, not from a call per row.
ENDED_TICKETS=$(find "$RUNS_DIR" -maxdepth 1 -name 'claim-*.ended' -mmin -"$(( ${SWARM_DONE_HOURS:-6} * 60 ))" 2>/dev/null \
  | while IFS= read -r e; do jq -r '.ticket // empty' "${e%.ended}.json" 2>/dev/null; done)
# Every host's claimed tickets too: the sheet's owner names their titles, and the
# tooling cap counts the ones wearing a tooling label, on every host.
ISSUE_NUMS=$( { coord_queue_ordered | cut -f1; cut -f1 "$COORD_WAITS" 2>/dev/null; printf '%s\n' $LIVE_TICKETS $ENDED_TICKETS
                printf '%s\n' "$CLAIMED"; } | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ')
if [ -n "${ISSUE_NUMS// /}" ]; then
  # shellcheck disable=SC2086  # a list of numbers, split on purpose
  if ISSUES=$(gh_issues_batch $ISSUE_NUMS); then coord_snap_save issues "$ISSUES"
  else
    snap=$(coord_snap_load issues) || snap="{}"
    [ "$snap" != "{}" ] || ISSUES_OK=0
    [ -n "$ISSUES" ] || ISSUES="{}"
    ISSUES=$(jq_slurp old "$snap" new "$ISSUES" -- jq -cn '$old[0] + $new[0]' 2>/dev/null) || ISSUES=""
    say "tickets: the batched read was refused$(gh_backoff_active >/dev/null && echo ' (GitHub is rate-limiting this token)') — $( [ "$snap" = "{}" ] && echo 'no fresh snapshot to fall back on' || echo "the rest from the snapshot taken $(coord_snap_age issues) min ago")"
  fi
fi

# The order the owner publishes: taken before the starts take their tickets off the queue.
SHEET_WIDE=""; [ "$SHEET_ROLE" != owner ] || SHEET_WIDE=$(coord_queue_ordered --wide)

# tooling: a process fix or a toolingCapLabels ticket, read off the batched labels.
ticket_tooling() { # <ticket> — 0 when the tick's read holds it as tooling under the cap
  [ -n "${ISSUES:-}" ] && jq -e --arg n "$1" --arg p "$SWARM_PROCESS_LABEL" --arg tl "$COORD_TOOLING_CAP_LABELS" '
    (.[$n] // null) as $i | ($tl | split(" ") | map(select(length > 0)) + [$p]) as $want
    | $i != null and any(($i.labels // [])[]; . as $l | $want | index($l) != null)' >/dev/null 2>&1 <<<"$ISSUES"
}
# The tooling runs live on every host: this host's runs, and the other hosts' claims.
TOOLING_LIVE=0; TOOLING_LIVE_TICKETS=""; LIVE_TOOLING=0
for t in $LIVE_TICKETS; do ticket_tooling "$t" && LIVE_TOOLING=$((LIVE_TOOLING+1)); done
while IFS= read -r t; do
  [ -n "$t" ] || continue
  ticket_tooling "$t" && { TOOLING_LIVE=$((TOOLING_LIVE+1)); TOOLING_LIVE_TICKETS="$TOOLING_LIVE_TICKETS #$t"; }
done < <( { printf '%s\n' $LIVE_TICKETS
            printf '%s\n' "$CLAIM_ROWS" | awk -F'\t' -v h="$COORD_HOST" '$1 ~ /^[0-9]+$/ && $2 != "" && $2 != h { print $1 }'; } \
          | grep -E '^[0-9]+$' | sort -un)
LIVE_NEW=$LIVE

# The ceiling is what is running plus as many as the spare CPU fits (coord_room),
# so an idle machine fills in one tick rather than one agent per tick.
CEILING=$LIVE; ROOM=""; READING=""; STARTS=0
# Live builders started inside the ramp window: the idle reading has not seen them.
RAMPING=0
while IFS= read -r rec; do
  [ -n "$rec" ] || continue
  at=$(jq -r '.started_at // empty' "$rec" 2>/dev/null); [ -n "$at" ] || continue
  [ $(( NOW - $(swarm_epoch "$at") )) -lt $(( COORD_RAMP_MIN * 60 )) ] && RAMPING=$((RAMPING+1))
done <<< "$LIVE_RECS"
if READING=$(coord_room); then
  ROOM=1; STARTS=${READING%%$'\t'*}; READING=${READING#*$'\t'}
  STARTS=$(( STARTS - RAMPING )); [ "$STARTS" -ge 0 ] || STARTS=0
  [ "$RAMPING" -eq 0 ] || READING="$READING, $RAMPING started in the last ${COORD_RAMP_MIN} min"
  CEILING=$((LIVE+STARTS))
fi
[ -n "$COORD_CAP" ] && [ "$CEILING" -gt "$COORD_CAP" ] && CEILING=$COORD_CAP
MACHINE_CEILING=$CEILING
# The five-hour window is the account's, one line for every host (coord_pace; the week
# only with paceToWindow.week): ahead, only process fixes and the exempt priorities start;
# behind, or with no reading, places fill — a reader with none obeys the owner's verdict.
PACE_AHEAD=""; PACE_EXEMPT=" $(coord_pace_exempt)"
PACE_EXEMPT_SAID=$(printf '%s' "$PACE_EXEMPT" | awk '{ for (i = 1; i <= NF; i++) printf "%sP%s", (i > 1 ? "/" : ""), $i }')
if PACE=$(coord_pace "$LIVE" "$CLAIM_ROWS" "$COORD_HOST"); then
  [ "${PACE%%$'\t'*}" != 1 ] || PACE_AHEAD=1
  PACE=${PACE#*$'\t'}
fi
say "$PACE"
TOOLING_ROOM=$(( COORD_TOOLING_CAP - TOOLING_LIVE )); [ "$TOOLING_ROOM" -ge 0 ] || TOOLING_ROOM=0
say "tooling: $TOOLING_LIVE live of the cap of $COORD_TOOLING_CAP on every host${TOOLING_LIVE_TICKETS:+ (${TOOLING_LIVE_TICKETS# })}"
[ "$CEILING" -ge "$LIVE" ] || CEILING=$LIVE
SLOTS=$(( CEILING - LIVE )); [ "$SLOTS" -ge 0 ] || SLOTS=0
# New work takes every place while under the open-work cap; over it only process fixes,
# the cap-exempt priorities and quick work start.
NEW_SLOTS=$CEILING; [ -z "$OVER_PR_CAP" ] || NEW_SLOTS=0
say "ceiling: $LIVE running · $([ "$SLOTS" -gt 0 ] && echo "room for $SLOTS more" || echo "no room for more"): ${READING:-?}${COORD_CAP:+ · cap $COORD_CAP}"

PLAN=""; NEXT=""; TOOK=""; SHEET_STARTED=""
# THE LOGIN CHANGED since the last usage verdict here: read the new account once, now, before
# holding or starting. Held builders keep their logs young, so the interval probe below never
# fires for them, and the old account's reading held the new one (2026-10-28, 2026-10-30).
USAGE_ACCT=$(swarm_account); USAGE_ACCT_WAS=$(cat "$COORD_DIR/usage.account" 2>/dev/null)
USAGE_ACCT_READ=1
if [ -n "$USAGE_ACCT" ] && [ -n "$USAGE_ACCT_WAS" ] && [ "$USAGE_ACCT" != "$USAGE_ACCT_WAS" ] && ! coord_shadow; then
  if swarm_usage_probe --now; then
    say "usage: the account changed since the last reading — one probe call read the new account"
  else
    USAGE_ACCT_READ=""
    say "usage: the account changed since the last reading — the probe call to read the new account failed; it tries again next tick"
  fi
fi
# A WALL ON FILE is asked again, or it stands until its reset whatever the account now reads
# (2026-11-11: 4 h idle on a week that read 56%). One probe call at most per probe interval.
if ! coord_shadow && RECHECK=$(swarm_usage_hold_recheck); then say "$RECHECK"; fi
# Either window at swarm.usageStepHold: the running builders hold before their next step.
STEP_HOLD=$(swarm_usage_step_hold) || STEP_HOLD=""
# A failed re-read retries next tick only while something holds; otherwise nothing waits on it.
if [ -n "$USAGE_ACCT" ] && { [ -n "$USAGE_ACCT_READ" ] || [ -z "$STEP_HOLD" ]; }; then
  mkdir -p "$COORD_DIR" 2>/dev/null; printf '%s\n' "$USAGE_ACCT" > "$COORD_DIR/usage.account" 2>/dev/null
fi
# HELD WITH NO FRESH READING, read the account again: nothing held logs one (swarm_usage_probe).
if [ -n "$STEP_HOLD" ] && ! coord_shadow && swarm_usage_probe; then
  STEP_HOLD=$(swarm_usage_step_hold) || STEP_HOLD=""
  say "usage: held with no reading in ${SWARM_USAGE_PROBE_MIN:-15} min — one probe call read the account again: $([ -n "$STEP_HOLD" ] && echo "still held" || echo "the hold cleared")"
fi
# A hold for process fixes holds everything else: only those are candidates.
PROCESS_ONLY=""
if held=$(swarm_held) && swarm_hold_lets_process; then
  PROCESS_ONLY=1; say "spawn: held for everything but process fixes ($SWARM_PROCESS_LABEL) — $held"
fi
# The spawnable entries, in queue order: new work up to one past the free places (the next pick).
# CANDS rows: <ticket> \t <class> \t <polish 0|1> \t <process 0|1> \t <note>.
# A process fix is never held as polish, never capped at one past the free places,
# and under a hold that lets process fixes through it is the only kind listed.
# Polish new work starts only when nothing else can, or when it is a polish list
# holding coordinator.polishListFull free items (owner call 2026-10-19): 20 of
# the 35 PRs waiting on the owner's sign-off were polish, one picture each. The
# hold never parks an entry put at the front (a resume, an owner's answer) or
# half-built work: those are paid for already.
CANDS=""
candidates() {
  local t cls pri pol pl ex proc note why pr nn=0 i=0 held="" rows="" other=0 lists bodies="{}" cnt waits=0 wide capped=0 tool_left=$TOOLING_ROOM tool_wait=0 tool placed=0
  local rel_out="" rel_held=0 qwait="" qsizes="" qn=0 qsized=0 qquick=0 qroom=0 sz
  local sk_rel="" sk_proc="" sk_pace="" sk_behind="" sk_unsized="" sk_polish="" sk_capped="" qwhy
  local exempt exm exempt_said
  CANDS=""; QUICK_OK=""; CAP_EXEMPT_OK=""
  exempt=" $(coord_cap_exempt_prins)"
  exempt_said=$(printf '%s' "$exempt" | awk '{ for (i = 1; i <= NF; i++) printf "%sP%s", (i > 1 ? "/" : ""), $i }')
  # The backstop to the seed: new work outside coordinator.releaseScopeOnly never starts,
  # read off this tick's labels and milestones. A ticket the read missed is spawn_block's.
  if coord_release_on; then
    rel_out=$(printf '%s' "${ISSUES:-}" | coord_jq -r "$COORD_TICKET_JQ"'objects | to_entries[]
      | select(.value | coord_release_held(.labels // []; .title; .milestone; "new")) | .key' 2>/dev/null)
  fi
  wide=$(coord_queue_ordered --wide)
  if coord_screens_first_on; then
    local tp tf ts tr tl tfa
    IFS=$'\t' read -r tp tf ts tr tl tfa <<<"$(coord_queue_ordered --tiers)"
    say "order: screens first — tiers: process ${tp:-0} · focus areas P0/P1 ${tf:-0}${tfa:+ ($tfa)} · screens P0/P1 ${ts:-0} · rest by priority ${tr:-0} · last in the release ${tl:-0}"
  fi
  # A full list goes in its place in the order, ahead of lower-priority work, so the
  # lists' bodies are read first: one batched request, only when a list is queued.
  lists=$(printf '%s\n' "$wide" | awk -F'\t' '$2 == "new" && $5 == 1 { print $1 }' | tr '\n' ' ')
  # shellcheck disable=SC2086  # a list of numbers, split on purpose
  [ -z "${lists// /}" ] || bodies=$(GH_BATCH_BODY=1 gh_issues_batch $lists 2>/dev/null) || bodies="{}"
  while IFS=$'\t' read -r t cls pri pol pl ex proc _tier note; do  # _tier before note: an empty last field is safe, an empty middle one is not
    [ -n "${t:-}" ] || continue
    i=$((i+1)); exm=""
    if [ -n "$PROCESS_ONLY" ] && [ "$proc" != 1 ]; then sk_proc="$sk_proc #$t"; continue; fi
    # AHEAD OF PACE ONLY PROCESS FIXES (owner, 2026-10-20) AND paceToWindow.exempt START. The focus-area
    # tier waits like the rest (owner, 2026-11-03): it is where the work is, so exempting it paced nothing.
    if [ -n "$PACE_AHEAD" ] && [ "$proc" != 1 ] && case "$PACE_EXEMPT" in *" $pri "*) false ;; *) true ;; esac; then sk_pace="$sk_pace #$t"; continue; fi
    if [ "$cls" = new ] && [ "$proc" != 1 ] && grep -qx "$t" <<<"$rel_out"; then rel_held=$((rel_held+1)); sk_rel="$sk_rel #$t"; continue; fi
    # Tooling (a process fix or a harness ticket) is capped on every host together: over
    # the cap it waits, and the places go to product work. Process-first holds inside it.
    tool=0; { [ "$proc" = 1 ] || ticket_tooling "$t"; } && tool=1
    if [ "$tool" = 1 ] && [ "$tool_left" -le 0 ]; then tool_wait=$((tool_wait+1)); say "skip #$t ($cls): the tooling cap — $TOOLING_LIVE live of $COORD_TOOLING_CAP"; continue; fi
    # Over the open-work cap only process fixes start.
    # Quick-sized new work starts anyway (the owner, 2026-10-22; cap-quick.sh): held here,
    # sized after the loop by the driver's own rules. Polish rides along, never alone.
    # A capExemptPriorities ticket (P0) is never held by it (the owner, 2026-10-23): it
    # goes on as under the cap, still behind the host cap, tooling cap, scope and room.
    if [ -n "$OVER_PR_CAP" ] && [ "$cls" = new ] && [ "$proc" != 1 ] && [ "$pl" != 1 ] \
       && case "$exempt" in *" $pri "*) true ;; *) false ;; esac; then exm=1
    # A fix round finishes an open PR the cap is counting: held by it, the cap never clears.
    elif [ -n "$OVER_PR_CAP" ] && [ "$proc" != 1 ] && [ -n "$(rebuild_fix_note_pr "$note")" ]; then exm=fix
    elif [ -n "$OVER_PR_CAP" ] && [ "$proc" != 1 ]; then
      if [ "$cls" = new ] && [ "$pol" != 1 ] && [ "$pl" != 1 ] && coord_cap_quick_on; then
        qwait="$qwait$i"$'\t'"$t"$'\t'"$tool"$'\t'"$note"$'\n'
      else sk_capped="$sk_capped #$t"
      fi
      capped=$((capped+1)); continue
    fi
    # A list with nothing free on it is never work, however idle the factory: every
    # item is ticked, reserved by a PR, or taken by another run. Its own takes count.
    if [ "$cls" = new ] && [ "$pl" = 1 ]; then
      cnt=$(jq -r --arg n "$t" '.[$n].body // ""' <<<"$bodies" 2>/dev/null | bash "$POLISH" count - "$t" 2>/dev/null)
      case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
      [ "$cnt" -gt 0 ] || { say "skip #$t (polish list): nothing free on it — every item is ticked, reserved or taken"; continue; }
    fi
    # Held: new polish work that is neither put at the front nor half-built. A full
    # polish list is held too: its items ride along with real changes on its screen,
    # never one batch PR of its own (owner call 2026-10-22).
    if [ "$pol" = 1 ] && [ "$ex" != 1 ]; then
      [ "$pl" = 1 ] || cnt=0
      held="$held$i"$'\t'"$t"$'\t'"$cls"$'\t'"$pl"$'\t'"$cnt"$'\t'"$tool"$'\t'"$note"$'\n'; continue
    fi
    [ "$proc" = 1 ] || { [ "$nn" -le "$SLOTS" ] || [ "$nn" -lt 2 ] || { sk_behind="$sk_behind #$t"; continue; }; }
    if why=$(spawn_block "$t" "$cls" "$note"); then say "skip #$t ($cls): ${why:-waits on a person (coordinator-waits.sh)}"; continue; fi
    [ "$proc" = 1 ] || nn=$((nn+1))
    [ "$pol" = 1 ] || other=1
    # Only a row that takes a free place spends tooling room: the next pick listed past them starts nothing.
    [ "$tool" = 0 ] || [ "$placed" -ge "$SLOTS" ] || tool_left=$((tool_left-1)); placed=$((placed+1))
    [ -z "$exm" ] || CAP_EXEMPT_OK="$CAP_EXEMPT_OK $t:$([ "$exm" = fix ] && printf 'fix-round' || printf 'P%s' "$pri")"
    rows="$rows$i"$'\t'"$t"$'\t'"$cls"$'\t'"$pol"$'\t'"${proc:-0}"$'\t'"$note"$'\n'
  done <<< "$wide"
  # Over the cap: the quick ones of the new work it held, in queue order, up to the free places.
  if [ -n "$qwait" ]; then
    # shellcheck disable=SC2046  # a list of numbers, split on purpose
    # Sized in queue order, and no further than the free places need.
    qsizes=$(COORD_QUICK_WANT=$(( SLOTS + 2 )) coord_quick_sizes $(printf '%s' "$qwait" | cut -f2))
    qsized=$(printf '%s\n' "$qsizes" | awk -F'\t' 'NF && $2 != "unread"' | grep -c .)
    qquick=$(printf '%s\n' "$qsizes" | awk -F'\t' '$2 == "quick"' | grep -c .)
    # The places process fixes leave: those take theirs first.
    qroom=$(( SLOTS - $(printf '%s' "$rows" | grep -c .) )); [ "$qroom" -ge 0 ] || qroom=0
    while IFS=$'\t' read -r i t tool note; do
      [ -n "${t:-}" ] || continue
      sz=$(printf '%s\n' "$qsizes" | awk -F'\t' -v t="$t" '$1 == t { print $2; exit }')
      qwhy=$(printf '%s\n' "$qsizes" | awk -F'\t' -v t="$t" '$1 == t { print $3; exit }')
      # Every one the cap holds is named with why: a P0 sized big waited a night unsaid.
      case "$sz" in
        quick) ;;
        ''|unread) sk_unsized="$sk_unsized #$t"; continue ;;
        *) say "skip #$t (new): over the open-work cap ($OPEN_PRS/$COORD_OPEN_PR_CAP) and sized $sz${qwhy:+ — $qwhy}; only quick${exempt_said:+ and $exempt_said} work starts over it"; continue ;;
      esac
      [ "$qn" -lt "$qroom" ] || { sk_behind="$sk_behind #$t"; continue; }
      if [ "$tool" = 1 ] && [ "$tool_left" -le 0 ]; then tool_wait=$((tool_wait+1)); continue; fi
      if why=$(spawn_block "$t" new "$note"); then say "skip #$t (new, quick): $why"; continue; fi
      qn=$((qn+1)); capped=$((capped-1)); other=1
      [ "$tool" = 0 ] || [ "$placed" -ge "$SLOTS" ] || tool_left=$((tool_left-1)); placed=$((placed+1))
      QUICK_OK="$QUICK_OK $t"
      rows="$rows$i"$'\t'"$t"$'\t'new$'\t'0$'\t'0$'\t'"$note"$'\n'
    done <<< "$qwait"
    say "cap: over ($OPEN_PRS/$COORD_OPEN_PR_CAP) — of $(printf '%s' "$qwait" | grep -c .) new ticket(s) held, $qsized sized: $qquick quick, $qn of them startable now"
  fi
  if [ -n "$held" ]; then
    while IFS=$'\t' read -r i t cls pl cnt tool note; do
      [ -n "${t:-}" ] || continue
      if [ "$other" = 1 ]; then
        if [ "$pl" = 1 ]; then say "skip #$t (polish list): $cnt free item(s) — rides along with its screen's next ticket, never a build of its own while other work can start"
        else waits=$((waits+1)); sk_polish="$sk_polish #$t"; fi
        continue
      fi
      [ "$nn" -le "$SLOTS" ] || [ "$nn" -lt 2 ] || { sk_behind="$sk_behind #$t"; continue; }
      if [ "$tool" = 1 ] && [ "$tool_left" -le 0 ]; then tool_wait=$((tool_wait+1)); continue; fi
      if why=$(spawn_block "$t" "$cls" "$note"); then say "skip #$t ($cls): $why"; continue; fi
      nn=$((nn+1)); [ "$tool" = 0 ] || [ "$placed" -ge "$SLOTS" ] || tool_left=$((tool_left-1)); placed=$((placed+1))
      rows="$rows$i"$'\t'"$t"$'\t'"$cls"$'\t'1$'\t'0$'\t'"$note"$'\n'
    done <<< "$held"
    [ "$waits" -eq 0 ] || say "polish: $waits polish ticket(s) wait while other work can start"
  fi
  # NO QUEUED TICKET IS PASSED OVER UNSAID: a reason one ticket has gets its own line
  # above; a reason many share gets one line naming each of them.
  [ -z "$sk_proc" ] || say "skip${sk_proc}: the hold lets only process fixes start"
  [ -z "$sk_pace" ] || say "skip${sk_pace}: pacing ahead of $(coord_pace_window_said || true) — no new builder starts but process fixes${PACE_EXEMPT_SAID:+ and $PACE_EXEMPT_SAID}"
  [ -z "$sk_rel" ] || say "skip${sk_rel}: outside the release scope (coordinator.releaseScopeOnly)"
  [ -z "$sk_capped" ] || say "skip${sk_capped}: over the open-work cap ($OPEN_PRS/$COORD_OPEN_PR_CAP) — only finishing, and quick new work, starts over it"
  [ -z "$sk_unsized" ] || say "skip${sk_unsized}: over the open-work cap ($OPEN_PRS/$COORD_OPEN_PR_CAP), not sized this tick; only quick work starts over it"
  [ -z "$sk_polish" ] || say "skip${sk_polish}: polish — rides along while other work can start"
  if [ -n "$sk_behind" ] && [ "$SLOTS" -le 0 ] && [ "$LIVE" -gt 0 ]; then
    say "skip${sk_behind}: all $LIVE place(s) are held — $(( LIVE - LIVE_TOOLING )) by product work, $LIVE_TOOLING by tooling ($(printf '#%s ' $LIVE_TICKETS | sed 's/ $//'))"
  elif [ -n "$sk_behind" ]; then say "skip${sk_behind}: behind the $SLOTS free place(s) — earlier entries in the order take them"; fi
  coord_release_on && say "scope: release only — $(( $(jq -r '.release_held // 0' "$COORD_QUEUE" 2>/dev/null || echo 0) + rel_held )) new outside scope held back"
  [ "$capped" -eq 0 ] || say "cap: $capped new ticket(s) wait — $OPEN_PR_SAID"
  [ "$tool_wait" -eq 0 ] || say "tooling: $tool_wait tooling ticket(s) wait — $TOOLING_LIVE live of the cap of $COORD_TOOLING_CAP; the places go to product work"
  TOOLING_WAITING=$tool_wait
  CANDS=$(printf '%s' "$rows" | sort -t$'\t' -k1,1n | cut -f2-); [ -z "$CANDS" ] || CANDS="$CANDS"$'\n'
}
cap_exempt_pri() { # <ticket> — its priority ("P0") when the cap let it through as exempt
  local e; for e in $CAP_EXEMPT_OK; do [ "${e%%:*}" != "$1" ] || { printf '%s' "${e#*:}"; return 0; }; done; return 1
}
over_cap_first() { # over the open-work cap: the first cap-exempt candidate, in queue order
  local t cls pol proc note
  while IFS=$'\t' read -r t cls pol proc note; do
    [ -n "${t:-}" ] || continue
    cap_exempt_pri "$t" >/dev/null || continue
    printf '%s\t%s\t%s' "$t" "$cls" "$note"; return 0
  done <<< "$CANDS"
}
first_of() { # <new|process> — the first candidate of that kind: <ticket> \t <class> \t <note>
  local t cls pol proc note
  while IFS=$'\t' read -r t cls pol proc note; do
    [ -n "${t:-}" ] || continue
    if [ "$1" = process ]; then [ "$proc" = 1 ] || continue; fi
    printf '%s\t%s\t%s' "$t" "$cls" "$note"; return 0
  done <<< "$CANDS"
  return 1
}
# Held with work queued: what it would take next, and the reds that could start.
held_view() {
  candidates
  NEXT=$(printf '%s' "$CANDS" | awk -F'\t' 'NF { print $1; exit }')
  cands_left "nothing starts this tick (the hold above)"
}
cands_left() { # <why> — the candidates no start took, named
  local left; left=$(printf '%s' "$CANDS" | awk -F'\t' 'NF { printf " #%s", $1 }')
  [ -z "$left" ] || say "skip${left}: $1"
}
# ---- 5a. disk ---------------------------------------------------------------------
# Owner call 2026-10-20: "stop below 30 GB". Held from under stopBelowGb until resumeAtGb is
# free, so one freed GB does not start a build that fills the disk again. Nothing is cleaned
# here: each run's exit removes its own tree's install and caches (spawn-claim.sh), and the
# worktree sweep takes an idle tree's.
DISK_GUARD="${COORDINATOR_DISK_GUARD:-$SELF_DIR/disk-guard.sh}"
DISK_HOLD=""; DISK_FREE=""
DISK_SAID=$(DISK_GUARD_HOLD_FILE="${DISK_GUARD_HOLD_FILE:-$COORD_DIR/disk-hold}" bash "$DISK_GUARD" tick 2>/dev/null) || DISK_HOLD=1
DISK_FREE=${DISK_SAID%%$'\t'*}; DISK_SAID=${DISK_SAID#*$'\t'}
case "$DISK_FREE" in ''|*[!0-9]*) DISK_FREE="" ;; esac
[ -z "$DISK_HOLD" ] || DISK_HOLD="${DISK_SAID:-disk low}"
say "${DISK_SAID:-disk: the guard said nothing}"
read -r DISK_STOP_GB DISK_RESUME_GB <<<"$(bash "$DISK_GUARD" limits 2>/dev/null)"
if [ -n "$DISK_HOLD" ]; then
  event "disk-hold:$(swarm_day)" disk-low false "" "" "$DISK_HOLD" || true
fi

# Raised under any hold: the owner clearing a disk hold must not learn of the login a tick later.
if [ -n "$AUTH_HOLD" ]; then
  if event "auth-hold:$COORD_HOST:${AUTH_SINCE:-?}" auth-hold false "" "" "$COORD_HOST is paused for auth: $AUTH_HOLD"; then
    bash "$NOTIFY" --class owner "auth-hold:$COORD_HOST:${AUTH_SINCE:-?}" "$COORD_HOST lost its Claude login ($AUTH_HOLD) — it starts nothing until someone runs /login there" || true
  fi
fi

# A CI lane with every runner offline holds every check that needs it; only the owner restarts that machine.
RUNNER_LANES="${COORDINATOR_RUNNER_LANES:-$(swarm_opt coordinator.runnerLanes '')}"
if [ -n "$RUNNER_LANES" ]; then
  RUNNERS_JSON="$COORD_DIR/runners.json"
  if swarm_gh api "repos/$REPO_SLUG/actions/runners?per_page=100" > "$RUNNERS_JSON" 2>/dev/null; then
    while IFS=$'\t' read -r kind lane key msg; do
      case "$kind" in
        down) say "runners: $msg"; bash "$NOTIFY" --class owner "runners-offline:${key#runners-offline:}" "$msg" || true ;;
        back) say "runners: the $lane lane has a runner online again" ;;
      esac
    done < <(bash "$SELF_DIR/runner-offline.sh" "$RUNNERS_JSON")
  fi
fi

if [ -n "$COORD_CAP_BAD" ]; then
  say "spawn: coordinator.cap is '$COORD_CAP_BAD', not a whole number — holding"
  event "cap-bad:$COORD_CAP_BAD" cap-bad false "" "" "coordinator.cap is '$COORD_CAP_BAD', so nothing is spawning" || true
elif [ -n "$DISK_HOLD" ]; then
  say "spawn: starting nothing new — $DISK_HOLD"
  coord_act_log disk-hold - "$DISK_HOLD"
  held_view
elif [ -n "$CLAIM_HOLD" ]; then
  say "spawn: starting nothing new — $CLAIM_HOLD"
  coord_act_log claim-push-hold - "$CLAIM_HOLD"
  held_view
elif [ -z "$PROCESS_ONLY" ] && held=$(swarm_held); then
  say "spawn: held — $held"
elif [ -n "$FLOOR_HOLD" ]; then
  say "spawn: starting nothing new — $FLOOR_HOLD; it takes work again once it runs the floor"
  coord_act_log floor-hold - "$FLOOR_HOLD"
elif [ -n "$SKILL_HOLD" ]; then
  say "spawn: starting nothing new — $SKILL_HOLD"
  coord_act_log skill-hold - "$SKILL_HOLD"
  event "skill-hold:$COORD_HOST:${COORD_CLI_VERSION:-?}:$HARNESS_RUNNING" skill-hold false "" "" "$COORD_HOST takes no builds: $SKILL_HOLD" || true
elif [ -n "$AUTH_HOLD" ]; then
  say "spawn: paused for auth — $AUTH_HOLD; it takes work again once someone logs in on $COORD_HOST"
  coord_act_log auth-hold - "$AUTH_HOLD"
elif [ -n "$SHEET_HOLD" ]; then
  say "spawn: starting nothing new — $SHEET_HOLD. This machine never falls back to its own order"
  coord_act_log sheet-hold - "$SHEET_HOLD"
elif [ "$CLAIMS_OK" = 0 ] || [ -z "$PRS" ]; then
  blind=$([ "$CLAIMS_OK" = 0 ] && echo "the claim list" || echo "the open pull requests")
  limit=""; [ "$CLAIMS_OK" = 0 ] || limit=$(gh_limit_why) || limit=""
  say "spawn: $blind could not be read${limit:+ — $limit} — spawning nothing"
  if event "blind:$(swarm_day)" blind false "" "" "$blind could not be read${limit:+ ($limit)}, so nothing is spawning"; then
    bash "$NOTIFY" --class owner "blind:$(swarm_day)" "The coordinator cannot read $blind (${limit:-gh auth or network?}) — nothing is spawning"
  fi
elif until=$(swarm_usage_hold); then
  say "spawn: usage limit — holding until $until — from $(swarm_usage_hold_source)"
  event "usage-hold:$until" usage-limit false "" "" "the plan's usage limit holds until $until" || true
elif BACKOFF_UNTIL=$(gh_backoff_active); then
  # A build started inside the backoff dies at its first read (2026-10-27: 36 of 124).
  say "spawn: holding — GitHub is refusing this token until $(swarm_iso "$BACKOFF_UNTIL")$(r=$(gh_backoff_reason) && printf ' (%s)' "$r"); starts resume once it is over"
  coord_act_log gh-backoff-hold - "$(gh_backoff_reason || echo backoff)"
  held_view
elif [ -n "$GH_LOW" ]; then
  say "spawn: holding — $(gh_limit_why). A build spends the token every machine shares; starts resume once it is over ${GH_ALLOWANCE_LOW_PCT}% again"
  held_view
elif [ -n "$STEP_HOLD" ]; then
  IFS=$'\t' read -r sh_until sh_win sh_pct <<<"$STEP_HOLD"
  say "spawn: usage hold — the $sh_win window is at ${sh_pct}%, at or over ${SWARM_USAGE_STEP_HOLD}: nothing new starts, and the $LIVE running finish their step and wait before the next until $(swarm_iso "$sh_until"); none is stopped"
  held_view
elif busy=$(swarm_machine_busy); then
  say "spawn: machine busy ($busy) — holding"
  held_view
elif [ -n "$COORD_CAP" ] && [ "$LIVE" -ge "$COORD_CAP" ]; then
  say "spawn: $LIVE live, cap $COORD_CAP — no slot"
  held_view
elif [ -z "$ROOM" ]; then
  say "spawn: $LIVE live, no room for more ($READING) — holding"
  held_view
elif [ "$SLOTS" -le 0 ]; then
  say "spawn: $LIVE live, ceiling $CEILING — no slot"
  held_view
else
  SPAWN_RAN=1
  candidates
  started=0; QUICK_STARTED=0
  # The room is re-read before each start after the first; near the floor that stops at one.
  RAMP=$SLOTS; RAMP_WHY=""
  if [ -n "$COORD_RAMP_MAX" ] && [ "$RAMP" -gt "$COORD_RAMP_MAX" ]; then RAMP=$COORD_RAMP_MAX; RAMP_WHY="coordinator.rampMax is $COORD_RAMP_MAX"; fi
  while [ "$started" -lt "$RAMP" ]; do
    proc=$(first_of process)
    # A process fix takes any free place first. Then the open-work cap decides, then
    # priority: under it the first candidate in queue order; over it the cap-exempt and quick.
    pick=""; lent=""
    if   [ -n "$proc" ]; then pick="$proc"; lent="any free place, a process fix first"
    elif [ -n "$OVER_PR_CAP" ]; then
      # The cap-exempt (P0) new work, in queue order.
      pick=$(over_cap_first)
      # Then the quick new work the cap lets through (cap-quick.sh), in queue order.
      [ -n "$pick" ] || [ -z "${QUICK_OK// /}" ] || pick=$(awk -F'\t' -v q=" $QUICK_OK " 'NF && index(q, " " $1 " ") { printf "%s\t%s\t%s", $1, $2, $5; exit }' <<<"$CANDS")
    else pick=$(awk -F'\t' 'NF { printf "%s\t%s\t%s", $1, $2, $5; exit }' <<<"$CANDS"); fi
    [ -n "$pick" ] || break
    if [ "$started" -gt 0 ]; then
      if ! again=$(coord_room fresh); then say "spawn: $started started, then no room: $again"; RAMP_WHY=""; break; fi
      fit=$(( ${again%%$'\t'*} - RAMPING - started ))
      if [ "$fit" -lt 1 ]; then say "spawn: $started started, and the re-read fits no more: ${again#*$'\t'}"; RAMP_WHY=""; break; fi
      # A builder started seconds ago has used none of its memory yet: charge it.
      MEM_LEFT=$(awk -v m="$(swarm_free_mem_gb)" -v n="$started" -v a="$COORD_AGENT_MEM_GB" 'BEGIN{ if (m !~ /^[0-9]+$/) exit 1; printf "%.1f", m - n * a }') || MEM_LEFT=""
      if [ -z "$MEM_LEFT" ] || awk -v l="$MEM_LEFT" -v f="$COORD_RAMP_FREE_MEM_GB" 'BEGIN{exit !(l < f)}'; then
        say "spawn: $started started, then ${MEM_LEFT:-unread} GB free after ${COORD_AGENT_MEM_GB} GB a start, under the ${COORD_RAMP_FREE_MEM_GB} GB a second start in one tick needs"; RAMP_WHY=""; break
      fi
    fi
    IFS=$'\t' read -r t cls note <<< "$pick"
    started=$((started+1))
    # Taken out of the candidates so the next pass picks the next one.
    CANDS=$(printf '%s' "$CANDS" | awk -F'\t' -v p="$t" 'NF && $1 != p'); [ -z "$CANDS" ] || CANDS="$CANDS"$'\n'
    PLAN="${PLAN:+$PLAN,}$t"; TOOK="$cls"
    # Counted live only once it is (or, in shadow, would be) running.
    count_live() { LIVE_NEW=$((LIVE_NEW+1)); }
    bypass=""
    if [ -n "$OVER_PR_CAP" ] && exp=$(cap_exempt_pri "$t"); then
      lent="${lent:-over the open-work cap: $exp}"
      say "cap: over ($OPEN_PRS/$COORD_OPEN_PR_CAP) — $exp #$t $(coord_shadow && echo 'would start' || echo 'starts') anyway"
    elif [ -n "$OVER_PR_CAP" ] && case " $QUICK_OK " in *" $t "*) true ;; *) false ;; esac; then
      bypass=1; lent="${lent:-over the open-work cap: sized quick}"; QUICK_STARTED=$((QUICK_STARTED+1))
    fi
    coord_act_log spawn "$t" "$cls${bypass:+ (quick, over the cap)}${note:+ — $note}"
    if coord_shadow; then
      say "would spawn #$t ($cls)${lent:+ in $lent$([ -n "$proc" ] && [ "$pick" = "$proc" ] || echo ', nothing else spawnable')}"; count_live
    else
      brief=""
      if [ -n "$note" ]; then brief=$(mktemp); printf 'Coordinator note (%s): %s\n' "$cls" "$note" > "$brief"; fi
      # A repo:<name> ticket with a clone of <name> here runs in that clone (driver_repo_clone_for).
      # A clone with no config of its own is handed one (driver_repo_clone_config).
      in_repo=$(driver_repo_clone_for "$(coord_issue_labels "$t" 2>/dev/null)") || in_repo=""
      in_cfg=""
      if [ -n "$in_repo" ]; then
        in_cfg=$(driver_repo_clone_config "$in_repo") || say "#$t: no config could be written for the clone at $in_repo — its run reads whatever that clone carries"
        say "#$t runs in $in_repo, the clone its repo label names$([ -z "$in_cfg" ] || echo ", on the queue's facts ($in_cfg): that clone's trunk carries no config of its own")"
      fi
      spawn_out=$(SWARM_SPAWN_REPO="$in_repo" SWARM_SPAWN_CFG="$in_cfg" CLAIM_CLASS="$cls" DRIVER_CAP_BYPASS="$bypass" swarm_spawn "$t" "$brief" 2>&1); spawn_rc=$?
      printf '%s\n' "$spawn_out" >> "$COORD_LOG"
      if [ "$spawn_rc" -eq 0 ]; then
        coord_record_class "$t" "$cls"; count_live
        # Started in a clone: its pull request is that repo's, and so is the round's ledger.
        if [ -n "$in_repo" ]; then
          rebuild_clone_note "$t" "$in_repo" || say "#$t: its start in $in_repo could not be noted — its pull request there is not watched"
          rebuild_in_clone "$(rebuild_clone_of "$t")" rebuild_fix_started "$note" || true
        else rebuild_fix_started "$note"; fi
        say "spawned #$t ($cls)${lent:+ in $lent$([ -n "$proc" ] && [ "$pick" = "$proc" ] || echo ', nothing else spawnable')}"; bash "$QUEUE" remove "$t" >/dev/null 2>&1
        SHEET_STARTED="${SHEET_STARTED:+$SHEET_STARTED,}$t"
      else
        say "spawn of #$t failed"
        # Its place goes to the next entry this tick. Counted as taken, one refused
        # entry at the head of the queue would hold its class shut on every tick.
        started=$((started-1))
        [ -z "$bypass" ] || QUICK_STARTED=$((QUICK_STARTED-1))
        # A refusal names its reason (driver mode cannot carry a brief, say);
        # raised so it is seen, not only buried in the coordinator's log.
        why=$(printf '%s\n' "$spawn_out" | sed '/^[[:space:]]*$/d' | tail -1 | cut -c1-240)
        event "spawn-failed:$t:$(swarm_day)" spawn-failed false "$t" "" "spawn of #$t ($cls) failed: ${why:-the spawner exited $spawn_rc}" || true
      fi
      [ -z "$brief" ] || rm -f "$brief"
    fi
  done
  if [ -n "$RAMP_WHY" ] && [ "$started" -eq "$RAMP" ] && [ "$RAMP" -lt "$SLOTS" ] && [ -n "$CANDS" ]; then
    say "spawn: $started this tick of $SLOTS place(s) — $RAMP_WHY"
  fi
  if [ "$started" -eq 0 ] && [ -z "$CANDS" ]; then
    say "spawn: $SLOTS slot(s), nothing spawnable in the queue"
  fi
  cands_left "no place left this tick — $started started of $SLOTS"
  [ -z "$OVER_PR_CAP" ] || [ "$QUICK_STARTED" -eq 0 ] || say "cap: over ($OPEN_PRS/$COORD_OPEN_PR_CAP) — $QUICK_STARTED quick ticket(s) started anyway"
  # The next pick is the first spawnable entry left, whatever its class.
  NEXT=$(printf '%s' "$CANDS" | awk -F'\t' 'NF { print $1; exit }')
fi
# ---- 5c. the shared sheet --------------------------------------------------------
# The owner writes what is startable, in run order, and who is building what, once
# the starts are made: its own starts show as building here before their claims land.
# With it, the floor and every machine's heartbeat; a reader posts its own.
HEARTBEAT=$(coord_heartbeat "$LIVE_NEW" "$DISK_FREE" "${MACHINE_CEILING:-}" \
  "$(printf '%s' "$RUN_BEATS" | jq -sc '.' 2>/dev/null)" "$(coord_tick_why "$TICK_SAY")")
SHEET_FLOOR=""; FLEET="[]"
case "$SHEET_ROLE" in
  owner)  SHEET_FLOOR=$(coord_sheet_floor)
          FLEET=$(coord_fleet "$HEARTBEAT" "$(coord_heartbeat_read)" "$SHEET_FLOOR") || FLEET="[]" ;;
  reader) SHEET_FLOOR="${SHEET_MIN_HARNESS:-}"
          FLEET=$(coord_fleet "$HEARTBEAT" "${SHEET_FLEET:-[]}" "$SHEET_FLOOR") || FLEET="[]"
          say "$(coord_heartbeat_post "$HEARTBEAT")" ;;
  *)      FLEET=$(coord_fleet "$HEARTBEAT" "[]" "") || FLEET="[]" ;;
esac
[ -n "$FLEET" ] || FLEET="[]"
coord_fleet_write "$FLEET" "$SHEET_FLOOR"
if [ "$SHEET_ROLE" = owner ]; then
  if [ "$ISSUES_OK" = 0 ]; then
    say "sheet: the queue's tickets could not be read — not written; readers start nothing once it is ${COORD_SHEET_STALE_MIN} min old"
  elif [ "$CLAIMS_OK" = 0 ]; then
    say "sheet: the claim list could not be read — not written"
  else
    if entries=$(coord_sheet_entries "$SHEET_WIDE" "$ISSUES" "$CLAIM_ROWS" "$SHEET_STARTED") && [ -n "$entries" ] \
       && entries=$(jq -c --argjson f "$FLEET" --arg floor "$SHEET_FLOOR" --arg pace "$(coord_pace_fresh)" --arg hcap "$COORD_CAP" \
                      --argjson plugins "$(harness_plugins_published)" \
                      '. + {fleet: $f} + (if $floor == "" then {} else {minHarness: $floor} end)
                       + (if ($hcap | tonumber? // 0) > 0 then {hostCap: {perHost: ($hcap | tonumber)}} else {} end)
                       + (if ($plugins | length) == 0 then {} else {plugins: $plugins} end)
                       + (if $pace == "" then {} else {pace: ($pace | fromjson | {at, account, usage, fiveHour, week, window, pacing, settings})} end)' <<<"$entries"); then
      said=$(coord_sheet_publish "$entries")
      say "sheet: $said · $(jq '.order | length' <<<"$entries") in the order, $(jq '.building | length' <<<"$entries") building"
    else
      say "sheet: its content could not be built — not written"
    fi
  fi
fi

OPEN_PR_PART=""; [ "$COORD_OPEN_PR_CAP" -eq 0 ] || OPEN_PR_PART=" · ${OPEN_PR_SAID:-open changes unread / cap $COORD_OPEN_PR_CAP}"
say "split: $LIVE_NEW live (of $CEILING, by priority)$OPEN_PR_PART"
# What the live view and the merge lane read: the ceiling, its reading, the split, the mode.
jq -cn --arg at "$(swarm_stamp)" --argjson epoch "$(date +%s)" --arg mode "$(coord_mode)" \
   --argjson live "$LIVE" --argjson ceiling "$CEILING" \
   --argjson room "$([ -n "$ROOM" ] && echo true || echo false)" --arg reading "$READING" --arg cap "$COORD_CAP" \
   --argjson ns "$NEW_SLOTS" --argjson nl "$LIVE_NEW" --arg took "$TOOK" \
   --arg diskFree "$DISK_FREE" --arg diskStop "${DISK_STOP_GB:-}" --arg diskResume "${DISK_RESUME_GB:-}" \
   --argjson diskHeld "$([ -n "$DISK_HOLD" ] && echo true || echo false)" \
   --arg pace "$(coord_pace_fresh)" --arg stepHold "${STEP_HOLD:-}" \
   --arg openPrs "$OPEN_PRS" --arg openPrCap "$COORD_OPEN_PR_CAP" --argjson overPrCap "$([ -n "$OVER_PR_CAP" ] && echo true || echo false)" \
   --argjson toolCap "$COORD_TOOLING_CAP" --argjson toolLive "$TOOLING_LIVE" --argjson toolWait "${TOOLING_WAITING:-0}" \
   '{at:$at, epoch:$epoch, mode:$mode, live:$live, ceiling:$ceiling, room:$room, reading:$reading,
     cap:(if $cap == "" then null else ($cap|tonumber) end),
     new:{slots:$ns, live:$nl},
     started:(if $took == "" then null else $took end),
     disk:{freeGb:(if $diskFree == "" then null else ($diskFree|tonumber) end),
           stopBelowGb:(if $diskStop == "" then null else ($diskStop|tonumber) end),
           resumeAtGb:(if $diskResume == "" then null else ($diskResume|tonumber) end), held:$diskHeld},
     pace:(if $pace == "" then null else ($pace | fromjson | {fiveHour, week, window, pacing, settings}) end),
     tooling:{cap:$toolCap, live:$toolLive, waiting:$toolWait},
     openPrs:(if $openPrs == "" then null else {count:($openPrs|tonumber), cap:($openPrCap|tonumber), over:$overPrCap} end),
     usageHold:(if $stepHold == "" then null else ($stepHold | split("\t") | {until: (.[0] | tonumber), window: .[1], pct: (.[2] | tonumber)}) end)}' \
   > "$COORD_DIR/capacity.json.$$" 2>/dev/null && mv -f "$COORD_DIR/capacity.json.$$" "$COORD_DIR/capacity.json"
# The compare report reads what this tick saw and chose; next= stays last.
printf '%s\tplan\t-\t%s\tlive=%s slots=%s ceiling=%s new=%s/%s next=%s\n' "$(swarm_stamp)" "$PLAN" "${LIVE_TICKETS% }" "$SLOTS" \
  "$CEILING" "$LIVE_NEW" "$NEW_SLOTS" "$NEXT" >> "$COORD_ACTIONS"

# Who spent the allowance: this tick, the last hour by caller, and what is left.
gh_calls_trim
say "gh: $(gh_calls_tally "$TICK_T0" coordinator-tick) call(s) this tick · last hour: $(gh_calls_tally $(( $(swarm_now) - 3600 )) | sed 's/^$/none counted/') · left: $(printf '%s' "$ALLOWANCE" | awk -F'\t' 'NF == 4 { printf "%s%s %s/%s", (n++ ? ", " : ""), ($1 == "graphql" ? "GraphQL" : "REST"), $2, $3 } END { if (!n) printf "unread" }')"

# ---- 8. judgement, every tick ---------------------------------------------------
# Never behind housekeeping: its lock is held for as long as a worktree sweep takes
# (20-30 min), and a builder's question waited that long for its judge. The launcher
# takes a lock of its own and returns at once (each judge is detached).
if [ -n "$GH_LOW" ]; then say "judge: waits until the allowance resets — $(gh_limit_why)"
elif until=$(gh_backoff_active); then say "judge: GitHub is rate-limiting this token until $(swarm_iso "$until") — next tick"
else
  while IFS= read -r line; do [ -n "$line" ] && say "$line"; done < <(bash "$JUDGE" 2>&1)
fi

# ---- 5b. the merge lane, every tick ---------------------------------------------
# Never behind housekeeping (#912): inside it the lane ran once a pass, and a pass
# holds its lock for as long as the worktree sweep takes (35 min measured), so green
# PRs waited up to 3 hours. The lane has a lock of its own (lane.lock); a pass still
# running means the next one exits untouched.
LANE="${COORDINATOR_LANE:-$SELF_DIR/merge-lane.sh}"
if [ -n "$GH_LOW" ]; then say "merge lane: waits until the allowance resets — $(gh_limit_why)"
elif until=$(gh_backoff_active); then say "merge lane: GitHub is rate-limiting this token until $(swarm_iso "$until") — next tick"
elif ! toolkit_cfg merge.method >/dev/null 2>&1; then say "merge lane: off — harness.json has no merge.method"
elif [ "${COORDINATOR_HOUSEKEEPING:-background}" = inline ]; then
  bash "$LANE" >> "$COORD_LOG" 2>&1 || say "merge lane exited $?"
else
  bash "$SELF_DIR/../swarm/detach.sh" bash "$LANE" >> "$COORD_LOG" 2>&1 < /dev/null &
  say "merge lane: started in the background (pid $!)"
fi

# ---- 5c-7. housekeeping, off the start path ------------------------------------
# Reconcile, the sweeps and the disk pass (and, before #912, the merge lane) took 2.9 of a
# 4.4-minute median tick, and launchd starts no tick while one runs: starts waited
# on them. They run in coordinator-housekeeping.sh under a lock of their own, at most
# every coordinator.housekeepingEveryMin, in the background once the starts are made.
HOUSE="${COORDINATOR_HOUSEKEEPING_CMD:-$SELF_DIR/coordinator-housekeeping.sh}"
HOUSE_STAMP="$COORD_DIR/housekeeping.stamp"
COORD_HOUSE_EVERY_MIN="${COORDINATOR_HOUSEKEEPING_EVERY_MIN:-$(swarm_opt coordinator.housekeepingEveryMin 5)}"
case "$COORD_HOUSE_EVERY_MIN" in ""|*[!0-9]*) COORD_HOUSE_EVERY_MIN=5 ;; esac
# With the shared GitHub allowance under its mark, the sweeps wait for the reset.
if [ -n "$GH_LOW" ]; then
  say "housekeeping: skipped until the allowance resets — $(gh_limit_why)"
elif [ $(( $(date +%s) - $(coord_mtime "$HOUSE_STAMP") )) -lt $(( COORD_HOUSE_EVERY_MIN * 60 )) ]; then
  say "housekeeping: ran under ${COORD_HOUSE_EVERY_MIN} min ago — not this tick"
elif [ "${COORDINATOR_HOUSEKEEPING:-background}" = inline ]; then
  touch "$HOUSE_STAMP"; bash "$HOUSE"
else
  touch "$HOUSE_STAMP"
  bash "$SELF_DIR/../swarm/detach.sh" bash "$HOUSE" > "$COORD_DIR/housekeeping.out" 2>&1 < /dev/null &
  say "housekeeping: started in the background (pid $!)"
fi
say "tick: done"
