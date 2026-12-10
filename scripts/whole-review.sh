#!/usr/bin/env bash
# whole-review.sh — the whole-system architecture review is part of the build, not
# something a person remembers to run (the owner, 2026-12-10: "This is part of the build
# process"). The coordinator's housekeeping asks this, with no model, whether one is owed,
# and starts one when it is. Never started by the session that built a change, the same
# rule the design critic follows (critic-judge.sh).
#
#   whole-review.sh due                 prints "<reason>\t<commit>\t<pr|->" when one is owed
#   whole-review.sh sweep [--dry-run]   from coordinator-housekeeping.sh: start one if owed
#   whole-review.sh run <reason> <commit> <pr|->   the run itself (detached by sweep)
#
# OWED, decided with no model, only while architecture.wholeReview.enabled is true:
#   release  a PR is open into one of architecture.wholeReview.releaseBranches and no
#            whole review is recorded for that PR or for its head (the code being released).
#            Owed once per release PR: a head that moves while it is open is not owed again.
#   watch    a commit on the integration branch since the last recorded review touched a
#            path in architecture.wholeReview.watch (the document that defines the layers).
#   baseline the first time the watch has no recorded review to count from, the branch tip
#            is recorded with no run, so switching it on does not start a review by itself.
# A release PR outranks a watch change. One run at a time, ever: a second tick while one
# runs starts nothing. A run that gives no usable answer twice for the same key is left
# for a person.
#
# THE RUN follows the consuming project's own review, read through architecture.skill:
# .claude/skills/<skill>/review/BRIEF.md and AREAS.md, at the commit being reviewed. One
# reader per area in parallel, Critical findings re-checked, findings grouped into
# redesigns, each redesign filed as a programme, the index updated: AREAS.md's "After the
# readers return". It never merges, closes or approves a PR. On a release PR it posts one
# comment with the counts and the report, and a Critical adds labels.hold to it: the
# owner releases, and decides.
#
# COST, stated because it spends (the owner, 2026-11-02): one reader per area (20 on the
# origin project) plus the lead, about 3M tokens a run. Per release PR and per change to a
# watched file, never per ticket and never per day. Machine room (coord_room) is required
# for a start; a watch run also waits under the open-work cap (coordinator.openPrCap),
# while a release run does not, since a release waits on it.
#
# CONFIG (harness.json): architecture.skill; architecture.wholeReview.{enabled (false),
# releaseBranches ([]), watch ([]), timeoutMin (180), turns (600)}.
# State: $STATE_DIR/swarm/whole-review/runs.tsv
#   commit \t date \t report \t reason \t pr \t redesigns \t criticals — written only here.
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SELF_DIR/../swarm/swarm-env.sh" || exit 2

WDIR="${WHOLE_REVIEW_DIR:-$STATE_DIR/swarm/whole-review}"
RUNS="$WDIR/runs.tsv"
TRIED="$WDIR/tried.tsv"     # key \t epoch — a run that gave no usable answer
PIDF="$WDIR/run.pid"        # pid reason commit pr started-epoch
CLAUDE_BIN="${WHOLE_REVIEW_CLAUDE:-claude}"
DETACH="${WHOLE_REVIEW_DETACH:-$SELF_DIR/../swarm/detach.sh}"
TRIES=2
mkdir -p "$WDIR/reports"

say() { echo "whole review: $*"; swarm_log "$WDIR/review.log" "$*" 2>/dev/null || true; }
die() { echo "whole-review: $*" >&2; exit 2; }
cfg() { jq -r "$1 // empty" "$HARNESS_CFG" 2>/dev/null; }
enabled() { [ "$(cfg '.architecture.wholeReview.enabled')" = true ]; }
skill() { cfg '.architecture.skill'; }
release_branches() { jq -c '.architecture.wholeReview.releaseBranches // []' "$HARNESS_CFG" 2>/dev/null || echo '[]'; }
watch_paths() { jq -r '.architecture.wholeReview.watch // [] | .[]' "$HARNESS_CFG" 2>/dev/null; }
TIMEOUT_MIN=$(cfg '.architecture.wholeReview.timeoutMin'); case "$TIMEOUT_MIN" in ''|*[!0-9]*|0) TIMEOUT_MIN=180 ;; esac
TURNS=$(cfg '.architecture.wholeReview.turns'); case "$TURNS" in ''|*[!0-9]*|0) TURNS=600 ;; esac

recorded_pr() { awk -F'\t' -v p="$1" '$5 == p' "$RUNS" 2>/dev/null | grep -q .; }
recorded_commit() { awk -F'\t' -v c="$1" '$1 == c' "$RUNS" 2>/dev/null | grep -q .; }
tries() { awk -F'\t' -v k="$1" '$1 == k' "$TRIED" 2>/dev/null | grep -c . || true; }
key_of() { [ "$3" != - ] && printf 'pr:%s' "$3" || printf 'commit:%s' "$2"; } # <reason> <commit> <pr>

run_alive() {
  local p r c n e
  [ -f "$PIDF" ] || return 1
  read -r p r c n e < "$PIDF" 2>/dev/null
  case "$e" in ''|*[!0-9]*) pid_file_alive "$PIDF" "$p" ;; *) pid_born_by "$p" "$e" ;; esac
}

# tip — the integration branch's tip as origin has it, fetched; empty when unreadable.
tip() {
  [ -n "${WHOLE_REVIEW_NO_FETCH:-}" ] || swarm_bounded 60 git -C "$MAIN_REPO" fetch -q origin "$INTEGRATION_BRANCH" 2>/dev/null || true
  git -C "$MAIN_REPO" rev-parse --verify -q "origin/$INTEGRATION_BRANCH^{commit}" 2>/dev/null
}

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

due() {
  enabled || return 0
  local prs line t last changed
  # 1. A release PR with no review recorded for it or for the code it carries.
  if [ "$(release_branches)" != '[]' ]; then
    prs=$(gh_open_prs "${WHOLE_REVIEW_PRS_MAX_AGE:-300}" 2>/dev/null) || prs='[]'
    while IFS=$'\t' read -r n h; do
      [ -n "${n:-}" ] || continue
      recorded_pr "$n" && continue
      recorded_commit "$h" && continue
      printf 'release\t%s\t%s\n' "$h" "$n"; return 0
    done < <(printf '%s' "$prs" | jq -r --argjson b "$(release_branches)" \
               '[.[]? | select(.baseRefName as $x | $b | index($x))] | sort_by(.number) | .[] | "\(.number)\t\(.headRefOid)"' 2>/dev/null)
  fi
  # 2. A change to a watched path on the integration branch since the last review.
  [ -n "$(watch_paths)" ] || return 0
  t=$(tip) || return 0; [ -n "$t" ] || return 0
  if ! last=$(last_on "$t"); then printf 'baseline\t%s\t-\n' "$t"; return 0; fi
  [ "$last" = "$t" ] && return 0
  local -a paths=(); while IFS= read -r line; do [ -n "$line" ] && paths+=("$line"); done < <(watch_paths)
  changed=$(git -C "$MAIN_REPO" log --format=%H "$last..$t" -- "${paths[@]}" 2>/dev/null | head -1)
  [ -z "$changed" ] || printf 'watch\t%s\t-\n' "$t"
}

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
  local dry=0 line reason commit pr key r cap n
  [ "${1:-}" = --dry-run ] && dry=1
  enabled || { say "off (architecture.wholeReview.enabled is not true)"; return 0; }
  [ -n "$(skill)" ] || { say "owed nothing: harness.json names no architecture.skill"; return 0; }
  [ "$dry" = 1 ] || reap
  if run_alive; then say "a run is in flight — nothing new started"; return 0; fi
  line=$(due | head -1); [ -n "$line" ] || return 0
  IFS=$'\t' read -r reason commit pr <<<"$line"
  if [ "$reason" = baseline ]; then
    [ "$dry" = 1 ] && { say "would record ${commit:0:9} as the baseline"; return 0; }
    printf '%s\t%s\t-\tbaseline\t-\t-\t-\n' "$commit" "$(swarm_stamp)" >> "$RUNS"
    say "baseline recorded at ${commit:0:9}: a later change to a watched path owes a review"; return 0
  fi
  key=$(key_of "$reason" "$commit" "$pr")
  [ "$(tries "$key")" -lt "$TRIES" ] || { say "$key: $TRIES runs gave no usable answer — left for a person"; return 0; }
  r=$(room); case "$r" in ''|*[!0-9]*) r=0 ;; esac
  [ "$r" -ge 1 ] || { say "owed ($reason ${commit:0:9}); waiting for machine room"; return 0; }
  if [ "$reason" = watch ]; then
    cap="${WHOLE_REVIEW_OPEN_CAP:-$(swarm_opt coordinator.openPrCap 10)}"; case "$cap" in ''|*[!0-9]*) cap=10 ;; esac
    n=$(open_work); case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$cap" -eq 0 ] || [ "$n" -le "$cap" ] || { say "owed (watch ${commit:0:9}); $n open PRs, over the cap of $cap"; return 0; }
  fi
  [ "$dry" = 1 ] && { say "would start ($reason ${commit:0:9}${pr:+ PR $pr})"; return 0; }
  bash "$DETACH" bash "$SELF_DIR/whole-review.sh" run "$reason" "$commit" "$pr" >> "$WDIR/run.out" 2>&1 < /dev/null &
  printf '%s %s %s %s %s\n' "$!" "$reason" "$commit" "$pr" "$(date +%s)" > "$PIDF"
  say "started ($reason ${commit:0:9}${pr:+ PR $pr})"
}

run() { # <reason> <commit> <pr|->
  local reason="$1" commit="$2" pr="$3" W tree sk brief areas report answer rc red crit url body key
  key=$(key_of "$reason" "$commit" "$pr")
  sk=$(skill); [ -n "$sk" ] || die "harness.json names no architecture.skill"
  W="$WDIR/run-${commit:0:12}"; tree="$W/tree"; answer="$W/answer.txt"
  report="$WDIR/reports/$(date +%Y-%m-%d)-${commit:0:12}.md"
  rm -rf "$W"; mkdir -p "$W"
  swarm_bounded 120 git -C "$MAIN_REPO" fetch -q origin 2>/dev/null || true
  git -C "$MAIN_REPO" worktree add -q --detach "$tree" "$commit" 2>"$W/worktree.err" \
    || { printf '%s\t%s\n' "$key" "$(date +%s)" >> "$TRIED"; say "could not check out ${commit:0:9}: $(head -1 "$W/worktree.err")"; rm -f "$PIDF"; return 1; }
  brief=".claude/skills/$sk/review/BRIEF.md"; areas=".claude/skills/$sk/review/AREAS.md"
  if [ ! -f "$tree/$brief" ] || [ ! -f "$tree/$areas" ]; then
    printf '%s\t%s\n' "$key" "$(date +%s)" >> "$TRIED"; say "the project has no $brief and $areas at ${commit:0:9}"
    git -C "$MAIN_REPO" worktree remove --force "$tree" 2>/dev/null; rm -f "$PIDF"; return 1
  fi
  {
    echo "You are the lead of this project's whole-system architecture review, started by the build (reason: $reason${pr:+, release PR #$pr})."
    echo "Review the code at commit $commit, checked out here. Follow $brief and $areas exactly: one reader per area in $areas, in parallel, each given $brief and its area's paragraph; then every step under \"After the readers return\"."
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
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$commit" "$(swarm_stamp)" "$report" "$reason" "$pr" "$red" "$crit" >> "$RUNS"
  say "done at ${commit:0:9}: $red redesign(s), $crit Critical(s) — $report"
  if [ "$pr" != - ]; then
    url=$(gh gist create "$report" --desc "Whole-system architecture review at ${commit:0:9}" 2>/dev/null | grep -m1 -E '^https://' || true)
    body="**Whole-system architecture review** of this release at \`${commit:0:9}\`: $red redesign(s) filed, $crit Critical(s) confirmed. Report: ${url:-$report, on the coordinator host}."
    [ "$crit" -eq 0 ] || body="$body The release is held for the owner (\`$HOLD_LABEL\`) because a Critical was confirmed."
    gh pr comment "$pr" --repo "$REPO_SLUG" --body "$body" >/dev/null 2>&1 || say "PR #$pr: the comment could not be posted"
    [ "$crit" -eq 0 ] || gh pr edit "$pr" --repo "$REPO_SLUG" --add-label "$HOLD_LABEL" >/dev/null 2>&1 || say "PR #$pr: the hold could not be added"
  fi
  rm -f "$PIDF"
}

case "${1:-}" in
  due)   due ;;
  sweep) sweep "${2:-}" ;;
  run)   [ $# -ge 4 ] || die "usage: run <reason> <commit> <pr|->"; run "$2" "$3" "$4" ;;
  *)     die "usage: whole-review.sh due|sweep [--dry-run]|run <reason> <commit> <pr|->" ;;
esac
