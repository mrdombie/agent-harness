#!/usr/bin/env bash
# whole-review.sh — the whole-system architecture review is part of the build, not
# something a person remembers to run (the owner, 2026-12-10: "This is part of the build
# process"). The coordinator's housekeeping asks this, with no model, whether one is owed,
# and starts one when it is. Never started by the session that built a change, the same
# rule the design critic follows (critic-judge.sh).
#
#   whole-review.sh due                 prints "<reason>\t<commit>\t<mark|->" when one is owed
#   whole-review.sh sweep [--dry-run]   from coordinator-housekeeping.sh: start one if owed
#   whole-review.sh run <reason> <commit> <mark|->   the run itself (detached by sweep)
#
# OWED, decided with no model, only while architecture.wholeReview.enabled is true:
#   release  once per release cycle. A release is a branch move, not a pull request: the
#            candidate branch (candidateBranch) is moved by the review gate and the release
#            branch (releaseBranch) by the owner. Owed when the candidate is ahead of the
#            release branch AND the release branch has moved since the mark the last release
#            review recorded (or no release review is recorded yet). The candidate's tip is
#            reviewed, and the release branch's sha is recorded as the mark, so the next one
#            is owed only after the next release: one review of what goes out next, ahead of
#            the owner releasing it, and at most one between two releases.
#   watch    a commit on the integration branch since the last recorded review touched a
#            path in architecture.wholeReview.watch (the document that defines the layers).
#   baseline the first time the watch has no recorded review to count from, the branch tip
#            is recorded with no run, so switching it on does not start a watch review.
# A release outranks a watch change. One run at a time, ever: a second tick while one runs
# starts nothing. A run that gives no usable answer twice for the same key is left for a
# person. No commit is reviewed twice.
#
# THE RUN follows the consuming project's own review, read through architecture.skill:
# .claude/skills/<skill>/review/BRIEF.md and AREAS.md, at the commit being reviewed. One
# reader per area in parallel, Critical findings re-checked, findings grouped into
# redesigns, each redesign filed as a programme, the index updated: AREAS.md's "After the
# readers return". It never merges, closes or approves a pull request. The report goes up
# as a secret gist, and one comment with the counts goes on architecture.wholeReview.
# reportIssue. A confirmed Critical is a clearly marked line in that comment and an owner
# notice (coordinator-notify.sh --class owner, kind arch-critical): it lands in the
# coordinator's needs-you.md, which the status reads, and pings the owner, who decides
# whether to release.
#
# COST, stated because it spends (the owner, 2026-11-02): one reader per area (20 on the
# origin project) plus the lead, about 3M tokens a run. At most once per release cycle and
# once per change to a watched file, never per ticket and never per day. Machine room
# (coord_room) is required for a start; a watch run also waits under the open-work cap
# (coordinator.openPrCap), while a release run does not, since a release waits on it.
#
# CONFIG (harness.json): architecture.skill; architecture.wholeReview.{enabled (false),
# releaseBranch, candidateBranch, reportIssue, watch ([]), timeoutMin (180), turns (600)}.
# State: $STATE_DIR/swarm/whole-review/runs.tsv
#   commit \t date \t report \t reason \t mark \t redesigns \t criticals — written only here.
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/../swarm/swarm-env.sh" || exit 2

WDIR="${WHOLE_REVIEW_DIR:-$STATE_DIR/swarm/whole-review}"
RUNS="$WDIR/runs.tsv"
TRIED="$WDIR/tried.tsv"     # key \t epoch — a run that gave no usable answer
PIDF="$WDIR/run.pid"        # pid reason commit mark started-epoch
CLAUDE_BIN="${WHOLE_REVIEW_CLAUDE:-claude}"
DETACH="${WHOLE_REVIEW_DETACH:-$SELF_DIR/../swarm/detach.sh}"
NOTIFY="${WHOLE_REVIEW_NOTIFY:-$SELF_DIR/coordinator-notify.sh}"
TRIES=2
mkdir -p "$WDIR/reports"

say() { echo "whole review: $*"; swarm_log "$WDIR/review.log" "$*" 2>/dev/null || true; }
die() { echo "whole-review: $*" >&2; exit 2; }
cfg() { jq -r "$1 // empty" "$HARNESS_CFG" 2>/dev/null; }
enabled() { [ "$(cfg '.architecture.wholeReview.enabled')" = true ]; }
skill() { cfg '.architecture.skill'; }
watch_paths() { jq -r '.architecture.wholeReview.watch // [] | .[]' "$HARNESS_CFG" 2>/dev/null; }
RELEASE_BRANCH=$(cfg '.architecture.wholeReview.releaseBranch')
CANDIDATE_BRANCH=$(cfg '.architecture.wholeReview.candidateBranch')
REPORT_ISSUE=$(cfg '.architecture.wholeReview.reportIssue'); REPORT_ISSUE="${REPORT_ISSUE#\#}"
TIMEOUT_MIN=$(cfg '.architecture.wholeReview.timeoutMin'); case "$TIMEOUT_MIN" in ''|*[!0-9]*|0) TIMEOUT_MIN=180 ;; esac
TURNS=$(cfg '.architecture.wholeReview.turns'); case "$TURNS" in ''|*[!0-9]*|0) TURNS=600 ;; esac

recorded_commit() { [ -f "$RUNS" ] && awk -F'\t' -v c="$1" '$1 == c { f = 1 } END { exit !f }' "$RUNS"; }
tries() { awk -F'\t' -v k="$1" '$1 == k' "$TRIED" 2>/dev/null | grep -c . || true; }
key_of() { [ "$1" = release ] && printf 'release:%s' "$3" || printf 'commit:%s' "$2"; } # <reason> <commit> <mark>
last_mark() { awk -F'\t' '$4 == "release" { m = $5 } END { print m }' "$RUNS" 2>/dev/null; }

run_alive() {
  local p r c n e
  [ -f "$PIDF" ] || return 1
  read -r p r c n e < "$PIDF" 2>/dev/null
  case "$e" in ''|*[!0-9]*) pid_file_alive "$PIDF" "$p" ;; *) pid_born_by "$p" "$e" ;; esac
}

fetch() { # <branch…> — bounded; a failed fetch leaves the last copy, never blocks the tick
  [ -n "${WHOLE_REVIEW_NO_FETCH:-}" ] || swarm_bounded 60 git -C "$MAIN_REPO" fetch -q origin "$@" 2>/dev/null || true
}
sha_of() { git -C "$MAIN_REPO" rev-parse --verify -q "origin/$1^{commit}" 2>/dev/null; }

# last_on <tip> — the newest recorded commit that is in the integration branch's history.
last_on() {
  local c
  [ -s "$RUNS" ] || return 1
  while IFS=$'\t' read -r c _; do
    [ -n "$c" ] || continue
    git -C "$MAIN_REPO" merge-base --is-ancestor "$c" "$1" 2>/dev/null && { printf '%s' "$c"; return 0; }
  done < <(tail -r "$RUNS" 2>/dev/null || tac "$RUNS")
  return 1
}

release_due() {
  local rel cand ahead mark
  [ -n "$RELEASE_BRANCH" ] && [ -n "$CANDIDATE_BRANCH" ] || return 1
  fetch "$RELEASE_BRANCH" "$CANDIDATE_BRANCH"
  rel=$(sha_of "$RELEASE_BRANCH") && [ -n "$rel" ] || return 1
  cand=$(sha_of "$CANDIDATE_BRANCH") && [ -n "$cand" ] || return 1
  ahead=$(git -C "$MAIN_REPO" rev-list --count "$rel..$cand" 2>/dev/null)
  case "$ahead" in ''|*[!0-9]*|0) return 1 ;; esac     # nothing waiting to go out
  mark=$(last_mark)
  [ "$mark" != "$rel" ] || return 1                    # this cycle already has its review
  recorded_commit "$cand" && return 1
  printf 'release\t%s\t%s\n' "$cand" "$rel"
}

watch_due() {
  local t last changed line
  [ -n "$(watch_paths)" ] || return 1
  fetch "$INTEGRATION_BRANCH"
  t=$(sha_of "$INTEGRATION_BRANCH") && [ -n "$t" ] || return 1
  if ! last=$(last_on "$t"); then printf 'baseline\t%s\t-\n' "$t"; return 0; fi
  [ "$last" = "$t" ] && return 1
  local -a paths=(); while IFS= read -r line; do [ -n "$line" ] && paths+=("$line"); done < <(watch_paths)
  changed=$(git -C "$MAIN_REPO" log --format=%H "$last..$t" -- "${paths[@]}" 2>/dev/null | head -1)
  [ -n "$changed" ] || return 1
  recorded_commit "$t" && return 1
  printf 'watch\t%s\t-\n' "$t"
}

due() { enabled || return 0; release_due || watch_due || true; }

reap() {
  local p r c n e now
  [ -f "$PIDF" ] || return 0
  read -r p r c n e < "$PIDF" 2>/dev/null
  run_alive || { rm -f "$PIDF"; return 0; }
  case "$e" in ''|*[!0-9]*) return 0 ;; esac
  now=$(date +%s)
  [ $(( now - e )) -ge $(( TIMEOUT_MIN * 60 )) ] || return 0
  kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
  rm -f "$PIDF"; printf '%s\t%s\n' "$(key_of "$r" "$c" "$n")" "$now" >> "$TRIED"
  say "the run at ${c:0:9} passed ${TIMEOUT_MIN} min — stopped"
}

room() {
  if [ -n "${WHOLE_REVIEW_ROOM:-}" ]; then printf '%s' "$WHOLE_REVIEW_ROOM"; return; fi
  ( . "$SELF_DIR/coordinator-env.sh" >/dev/null 2>&1 || { printf 0; exit 0; }
    r=$(coord_room 2>/dev/null) && printf '%s\n' "$r" | cut -f1 || printf 0 )
}

open_work() { # open, non-draft PRs into the integration branch
  gh_open_prs "${WHOLE_REVIEW_PRS_MAX_AGE:-300}" 2>/dev/null \
    | jq --arg b "$INTEGRATION_BRANCH" '[.[]? | select((.isDraft | not) and .baseRefName == $b)] | length' 2>/dev/null || echo 0
}

sweep() { # [--dry-run]
  local dry=0 line reason commit mark key r cap n
  [ "${1:-}" = --dry-run ] && dry=1
  enabled || { say "off (architecture.wholeReview.enabled is not true)"; return 0; }
  [ -n "$(skill)" ] || { say "owed nothing: harness.json names no architecture.skill"; return 0; }
  [ "$dry" = 1 ] || reap
  if run_alive; then say "a run is in flight — nothing new started"; return 0; fi
  line=$(due | head -1); [ -n "$line" ] || return 0
  IFS=$'\t' read -r reason commit mark <<<"$line"
  if [ "$reason" = baseline ]; then
    [ "$dry" = 1 ] && { say "would record ${commit:0:9} as the baseline"; return 0; }
    printf '%s\t%s\t-\tbaseline\t-\t-\t-\n' "$commit" "$(swarm_stamp)" >> "$RUNS"
    say "baseline recorded at ${commit:0:9}: a later change to a watched path owes a review"; return 0
  fi
  key=$(key_of "$reason" "$commit" "$mark")
  [ "$(tries "$key")" -lt "$TRIES" ] || { say "$key: $TRIES runs gave no usable answer — left for a person"; return 0; }
  r=$(room); case "$r" in ''|*[!0-9]*) r=0 ;; esac
  [ "$r" -ge 1 ] || { say "owed ($reason ${commit:0:9}); waiting for machine room"; return 0; }
  if [ "$reason" = watch ]; then
    cap="${WHOLE_REVIEW_OPEN_CAP:-$(swarm_opt coordinator.openPrCap 10)}"; case "$cap" in ''|*[!0-9]*) cap=10 ;; esac
    n=$(open_work); case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$cap" -eq 0 ] || [ "$n" -le "$cap" ] || { say "owed (watch ${commit:0:9}); $n open PRs, over the cap of $cap"; return 0; }
  fi
  [ "$dry" = 1 ] && { say "would start ($reason ${commit:0:9})"; return 0; }
  bash "$DETACH" bash "$SELF_DIR/whole-review.sh" run "$reason" "$commit" "$mark" >> "$WDIR/run.out" 2>&1 < /dev/null &
  printf '%s %s %s %s %s\n' "$!" "$reason" "$commit" "$mark" "$(date +%s)" > "$PIDF"
  say "started ($reason ${commit:0:9})"
}

run() { # <reason> <commit> <mark|->
  local reason="$1" commit="$2" mark="$3" W tree sk brief areas report answer rc red crit url body key what
  key=$(key_of "$reason" "$commit" "$mark")
  sk=$(skill); [ -n "$sk" ] || die "harness.json names no architecture.skill"
  W="$WDIR/run-${commit:0:12}"; tree="$W/tree"; answer="$W/answer.txt"
  report="$WDIR/reports/$(date +%Y-%m-%d)-${commit:0:12}.md"
  rm -rf "$W"; mkdir -p "$W"
  [ -n "${WHOLE_REVIEW_NO_FETCH:-}" ] || swarm_bounded 120 git -C "$MAIN_REPO" fetch -q origin 2>/dev/null || true
  git -C "$MAIN_REPO" worktree add -q --detach "$tree" "$commit" 2>"$W/worktree.err" \
    || { printf '%s\t%s\n' "$key" "$(date +%s)" >> "$TRIED"; say "could not check out ${commit:0:9}: $(head -1 "$W/worktree.err")"; rm -f "$PIDF"; return 1; }
  brief=".claude/skills/$sk/review/BRIEF.md"; areas=".claude/skills/$sk/review/AREAS.md"
  if [ ! -f "$tree/$brief" ] || [ ! -f "$tree/$areas" ]; then
    printf '%s\t%s\n' "$key" "$(date +%s)" >> "$TRIED"; say "the project has no $brief and $areas at ${commit:0:9}"
    git -C "$MAIN_REPO" worktree remove --force "$tree" 2>/dev/null; rm -f "$PIDF"; return 1
  fi
  case "$reason" in
    release) what="the next release: ${CANDIDATE_BRANCH} at ${commit:0:9}, ahead of ${RELEASE_BRANCH} at ${mark:0:9}" ;;
    *)       what="${INTEGRATION_BRANCH} at ${commit:0:9}, after a change to a watched architecture document" ;;
  esac
  {
    echo "You are the lead of this project's whole-system architecture review, started by the build. You are reviewing $what."
    echo "The code at commit $commit is checked out here. Follow $brief and $areas exactly: one reader per area in $areas, in parallel, each given $brief and its area's paragraph; then every step under \"After the readers return\"."
    echo "Re-check every Critical in the code yourself before counting it. Group every finding into redesigns and file each as that file says. Never merge, close or approve any pull request; a change to the index goes in its own pull request into $INTEGRATION_BRANCH."
    echo "Write the full report to: $report"
    echo "End your answer with exactly these three lines:"
    echo "REDESIGNS: <number of redesigns filed>"
    echo "CRITICALS: <number of Criticals confirmed>"
    echo "REPORT: $report"
  } > "$W/prompt.md"
  rc=0
  ( cd "$tree" && "$CLAUDE_BIN" -p --max-turns "$TURNS" \
      --permission-mode "${WHOLE_REVIEW_PERMISSION_MODE:-${COORDINATOR_PERMISSION_MODE:-auto}}" \
      --add-dir "$tree" --add-dir "$WDIR/reports" --output-format text < "$W/prompt.md" ) > "$answer" 2>"$W/claude.err" || rc=$?
  git -C "$MAIN_REPO" worktree remove --force "$tree" 2>/dev/null || true
  red=$(grep -m1 -E '^[[:space:]]*REDESIGNS:[[:space:]]*[0-9]+' "$answer" 2>/dev/null | grep -oE '[0-9]+' | head -1)
  crit=$(grep -m1 -E '^[[:space:]]*CRITICALS:[[:space:]]*[0-9]+' "$answer" 2>/dev/null | grep -oE '[0-9]+' | head -1)
  if [ "$rc" -ne 0 ] || [ -z "$red" ] || [ -z "$crit" ]; then
    printf '%s\t%s\n' "$key" "$(date +%s)" >> "$TRIED"
    say "the run at ${commit:0:9} gave no usable answer (exit $rc) — nothing recorded"; rm -f "$PIDF"; return 1
  fi
  [ -s "$report" ] || cp "$answer" "$report"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$commit" "$(swarm_stamp)" "$report" "$reason" "$mark" "$red" "$crit" >> "$RUNS"
  say "done at ${commit:0:9}: $red redesign(s), $crit Critical(s) — $report"
  url=$(gh gist create "$report" --desc "Whole-system architecture review at ${commit:0:9}" 2>/dev/null | grep -m1 -E '^https://' || true)
  body="**Whole-system architecture review** of $what: $red redesign(s) filed, $crit Critical(s) confirmed. Report: ${url:-$report, on the coordinator host}."
  [ "$crit" -eq 0 ] || body="$body"$'\n\n'"🔴 **CRITICAL: $crit confirmed. Read the report before releasing.**"
  if [ -n "$REPORT_ISSUE" ]; then
    gh issue comment "$REPORT_ISSUE" --repo "$ISSUE_SLUG" --body "$body" >/dev/null 2>&1 || say "#$REPORT_ISSUE: the comment could not be posted"
  else
    say "no architecture.wholeReview.reportIssue: the counts are only in this log"
  fi
  if [ "$crit" -ne 0 ]; then
    bash "$NOTIFY" --class owner "arch-critical:${commit:0:12}" \
      "Architecture review of $what: $crit Critical(s) confirmed — read ${url:-$report} before releasing" \
      || say "the owner notice could not be written"
  fi
  rm -f "$PIDF"
}

case "${1:-}" in
  due)   due ;;
  sweep) sweep "${2:-}" ;;
  run)   [ $# -ge 4 ] || die "usage: run <reason> <commit> <mark|->"; run "$2" "$3" "$4" ;;
  *)     die "usage: whole-review.sh due|sweep [--dry-run]|run <reason> <commit> <mark|->" ;;
esac
