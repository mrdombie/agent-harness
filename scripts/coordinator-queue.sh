#!/usr/bin/env bash
# coordinator-queue.sh — the coordinator's queue: one JSON file in the state dir,
# in place of a hand-written markdown list.
#
#   coordinator-queue.sh seed <scope>[,<scope>…]  resolve each scope and fill the queue
#   coordinator-queue.sh refresh           re-seed from the scopes already recorded
#   coordinator-queue.sh list              the queue in the order it runs
#   coordinator-queue.sh in-scope <n>      exit 0 when ticket n is under any recorded scope
#   coordinator-queue.sh add <n> [--class new] [--note TEXT] [--front|--first]
#   coordinator-queue.sh set-class <n> new [--note TEXT]   rewrite one entry's class
#                                          (and, with --note, its note; "" clears it), all else kept
# Every entry is new work. There is no repair class: a PR that cannot merge is closed and
# its ticket queued fresh (rebuild.sh). An older caller's repair or approved-merge is taken
# as new, and said.
#   coordinator-queue.sh remove <n>
#
# A scope resolves the way /agent-harness:work resolves one: a bare number is
# that ticket; a label that exists is that label; otherwise `project:<scope>`.
# `all` is every claimable ticket, whatever its labels.
# A comma list is the union of its scopes. If any one resolves to no label the
# whole seed is refused, naming it, never widened.
#
# The candidates and their order come from claimable-issues.sh, the one
# definition of what may be picked up; every row is new (a [FINISH PR] row waits at the
# tick while its PR is open). A process fix (coordinator.processLabel) goes first of all, ahead of every
# rule below, even an entry put on top (owner call 2026-10-20). Priority orders the whole queue (P0 first, no priority last); within one
# priority product work before
# our own tooling (coordinator.toolingLabels); then half-built, feature,
# other, polish, newest first. Each entry keeps its
# priority (prin), kind and polish flag. An entry the PM put there with `add --front`
# stays first overall across re-seeds; `add --first` (a resume, an owner's answer, a
# requeue) is first only within its own priority, so it never jumps higher-priority
# work. With coordinator.screensFirst on, the tier comes right after process: screen work at
# P0 or P1 first, then everything else by priority (a non-screen P0 first, screen work at P2
# and below at its priority), then
# release:last tickets (coordinator.lastInReleaseLabel; never a P0) (coord_tier).
# With
# coordinator.releaseScopeOnly on, a new ticket outside it is not seeded (the count
# kept as release_held); process fixes always are. A row nobody can
# start (closed, batched, parked, blocked, held) is dropped. An entry put there with `add` is pinned: it and every
# note survive a re-seed, because nothing on the forge can rebuild them. The
# tick removes an entry once it has spawned it. A seed whose reads fail changes
# nothing. Every read-modify-write holds the queue lock (coord_queue_locked), so a
# re-seed that read the queue before an `add` cannot write over it.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/coordinator-env.sh" || exit 1

die() { echo "coordinator-queue: $*" >&2; exit 2; }
CLAIMABLE="${COORDINATOR_CLAIMABLE:-$KIT_ROOT/scripts/claimable-issues.sh}"

empty_queue() { jq -n '{scope: null, label: null, seeded_at: null, tickets: []}'; }
current()     { if [ -s "$COORD_QUEUE" ]; then cat "$COORD_QUEUE"; else empty_queue; fi; }
# Empty or non-JSON input is refused, the file untouched: a failed merge wrote an empty queue.
write()       {
  local tmp; tmp=$(mktemp "$COORD_DIR/.queue.XXXXXX") || return 1
  cat > "$tmp"
  if [ -s "$tmp" ] && jq -e 'type == "object"' "$tmp" >/dev/null 2>&1; then mv "$tmp" "$COORD_QUEUE"
  else rm -f "$tmp"; return 1; fi
}

# Read whole, then matched: `gh … | grep -q` under pipefail fails when grep quits on
# an early match while gh is still writing (SIGPIPE), reporting a real label missing.
label_exists() { # <name>
  local names
  names=$(swarm_gh label list --repo "$REPO_SLUG" --search "$1" --limit 100 --json name -q '.[].name' 2>/dev/null)
  grep -qxF -- "$1" <<<"$names"
}

resolve() { # <scope> — echoes the label, "ticket <n>", or "all"
  # `all` is every claimable ticket: a list of area labels drops any ticket filed without one.
  [ "$1" = all ] && { printf 'all'; return 0; }
  case "$1" in
    ''|*[!0-9]*) ;;
    *) printf 'ticket %s' "$1"; return 0 ;;
  esac
  if label_exists "$1"; then printf '%s' "$1"; return 0; fi
  if label_exists "${SWARM_PROGRAMME_PREFIX}$1"; then printf '%s%s' "$SWARM_PROGRAMME_PREFIX" "$1"; return 0; fi
  return 1
}

scope_list() { # <comma list> — one trimmed scope per line, empties dropped, de-duplicated
  printf '%s\n' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | awk 'NF && !seen[$0]++'
}

seed() { # <scope>[,<scope>…]
  local scope="${1:?seed needs a scope}" s label labels=""
  [ -n "$(scope_list "$scope")" ] || die "'$scope' names no scope — nothing seeded"
  while IFS= read -r s; do
    label=$(resolve "$s") || die "'$s' is neither a ticket number, a label, nor ${SWARM_PROGRAMME_PREFIX}$s — nothing seeded"
    labels="$labels$label"$'\n'
  done <<< "$(scope_list "$scope")"
  labels=$(printf '%s' "$labels" | awk 'NF && !seen[$0]++')
  fill "$scope" "$labels"
}

# A ticket is in scope when it is a named ticket or carries a scope label. The
# claimable list already holds every candidate's labels (its 7th column), so
# membership is read from there: listing each scope label's members was one
# `gh issue list` per scope per refresh, for candidates the list already had.
# A claimable list without that column (an older or stand-in one) falls back to
# listing each scope label's members.
# Polish lists join every scope of labels (PM call 2026-10-19): a screen's list must
# reach the queue to ship once it is full, whatever area or project was seeded. A
# scope of named tickets stays exactly those tickets.
with_lists() { # <scope labels, one a line> — plus the polish-list label when any is a label
  if grep -v '^ticket ' <<<"$1" | grep . >/dev/null; then
    printf '%s\n%s\n' "$1" "$LBL_POLISH_LIST" | awk 'NF && !seen[$0]++'
  else printf '%s\n' "$1"; fi
}
fill() { # <scope> <resolved labels, one a line> — the members, the claimable rows, the write
  local scope="$1" labels="$2" claimable rows label members="" m match
  match=$(with_lists "$labels")
  # The approved-picture tickets screensFirst counts as screen work: re-read with the seed.
  coord_screen_pics_refresh 2>/dev/null || true
  claimable=$(CLAIMABLE_WITH_LABELS=1 bash "$CLAIMABLE" 2>/dev/null) || die "claimable-issues.sh failed — queue left as it was"
  if printf '%s\n' "$claimable" | awk -F'\t' 'NF && $1 != "" && NF < 7 { bad = 1 } END { exit !bad }'; then
    while IFS= read -r label; do
      case "$label" in
        all) continue ;;
        "ticket "*) m="${label#ticket }" ;;
        *) m=$(swarm_gh issue list --repo "$REPO_SLUG" --state open --label "$label" --limit 1000 \
                 --json number -q '.[].number' 2>/dev/null) || die "could not list $label — queue left as it was" ;;
      esac
      members="$members$m"$'\n'
    done <<< "$match"
    members=$(printf '%s' "$members" | awk 'NF' | sort -u | paste -sd, -)
  fi
  # Through the environment: BSD awk refuses a -v value with a newline in it.
  rows=$(printf '%s\n' "$claimable" | Q_SCOPES="$match" Q_MEMBERS="$members" awk -F'\t' '
           BEGIN { n = split(ENVIRON["Q_SCOPES"], s, "\n"); for (i = 1; i <= n; i++) if (s[i] != "") {
                     if (s[i] == "all") every = 1; else if (s[i] ~ /^ticket /) tk[substr(s[i], 8)] = 1; else lb[s[i]] = 1 }
                   n = split(ENVIRON["Q_MEMBERS"], mm, ","); for (i = 1; i <= n; i++) tk[mm[i]] = 1 }
           NF >= 1 && $1 != "" {
             inside = every || ($1 in tk)
             if (!inside && NF >= 7) { m = split($7, l, ","); for (j = 1; j <= m; j++) if (l[j] in lb) { inside = 1; break } }
             if (inside) print $1 "\t" "new" "\t" $2 "\t" $5 "\t" $7 "\t" $6 "\t" ($8 == "-" ? "" : $8)
           }')
  # A repo:<other> ticket belongs to that repo: said here, dropped by the write below.
  local fr fn fl
  # awk, not read: a tab is whitespace to read, so an empty field shifts the rest.
  while IFS=$'\t' read -r fn fl; do
    [ -n "${fn:-}" ] || continue
    if fr=$(driver_repo_foreign "$fl"); then echo "skip #$fn: belongs to $fr"; fi
  done < <(printf '%s\n' "$rows" | awk -F'\t' 'NF && $5 ~ /(^|,)[Rr][Ee][Pp][Oo]:/ { print $1 "\t" $5 }')
  # The pinned rows the board did not offer, read in one batch: a closed, batched,
  # parked, blocked or held one is dropped rather than shown as work.
  local pinned_nums pins='{}'
  pinned_nums=$(current | jq_slurp raw:rows "$rows" -- jq -r '($rows | split("\n") | map(split("\t")[0])) as $f
                  | (.tickets // [])[] | select(.pinned) | (.n|tostring) | select(. as $n | $f | index($n) | not)' 2>/dev/null)
  if [ -n "$pinned_nums" ]; then
    # shellcheck disable=SC2086  # a list of numbers, split on purpose
    pins=$(gh_issues_batch $pinned_nums 2>/dev/null) && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$pins" || pins='{}'
  fi
  coord_queue_locked fill_merge "$scope" "$labels" "$rows" "$pins" || die "the queue could not be written — left as it was"
  echo "seeded $(jq '.tickets | length' "$COORD_QUEUE") ticket(s) for $(jq -r '.label' "$COORD_QUEUE")"
}

# Under the queue lock: the merge reads the queue as it is now, not as it was before
# the GitHub reads, so an entry added meanwhile is merged in, not written over.
fill_merge() { # <scope> <labels> <rows> <pins>
  local scope="$1" labels="$2" rows="$3" pins="$4" out
  out=$(current | jq_slurp raw:rows "$rows" pins "$pins" -- coord_jq --arg scope "$scope" --arg labels "$labels" --arg at "$(swarm_stamp)" "$COORD_TICKET_JQ"'
    $pins[0] as $pins
    | (.tickets // []) as $old
    | ($labels | split("\n") | map(select(length > 0))) as $ls
    | ($old | map({key: (.n|tostring), value: .}) | from_entries) as $byn
    | ($rows | split("\n") | map(select(length > 0) | split("\t")
        | {n: (.[0]|tonumber), class: .[1], pri: (.[2] // ""), mode: (.[3] // ""),
           ls: ((.[4] // "") | split(",")), title: ((.[5] // "") | ascii_downcase), ms: (.[6] // "")}
        # The kind of work, owner call 2026-10-18: half-built screens first, then
        # features, then other bugs and chores, then polish. Hard-coded, not config.
        | .kind = coord_kind(.ls; .mode; .pri; .title)
        | .prin = coord_prin(.ls; .pri)
        | .polish = coord_polish(.ls; .pri; .title)
        | .plist = ((.ls | index($plist)) != null)
        | .tooling = coord_tooling(.ls; .title)
        | .process = coord_process(.ls)
        | .screen = coord_screen(.ls; .title; .n)
        | .focus = coord_focus(.ls)
        | .last = coord_last(.ls; .prin)
        | {n, class, kind, prin, polish, plist, tooling, process, screen, focus, last, ls, title, ms})) as $fresh
    | ($fresh | map(($byn[(.n|tostring)] // {}) as $o
                     | . + {note: ($o.note // "")}
                     | if $o.pinned then .class = $o.class | .pinned = true else . end
                     | .class = coord_class(.class; .note)
                     | if $o.front then .front = true else . end
                     | if $o.top then .top = true else . end)
                | map(select(coord_stopped(.ls; .class; "OPEN") | not))
                # A repo:<other> ticket belongs to that repo, pinned or not: never built here.
                | map(select(coord_foreign(.ls) == null))) as $open
    # Kept beside the order so the sheet can say why nothing starts them (coordinator-sheet.sh).
    | ($fresh | map(select(coord_stopped(.ls; .class; "OPEN") | not) | coord_foreign(.ls) as $r
                    | select($r != null) | {n, repo: $r}) | sort_by(.n)) as $elsewhere
    # Outside coordinator.releaseScopeOnly a new ticket is never seeded; one the PM
    # pinned stays, and the tick holds it at spawn.
    | ([$open[] | select((.pinned | not) and coord_release_held(.ls; .title; .ms; .class))] | length) as $held
    | ($open | map(select(.pinned or (coord_release_held(.ls; .title; .ms; .class) | not)) | del(.ls, .title, .ms))) as $merged
    # A pinned row the board no longer offers stays only while its ticket is open and
    # unstopped; one that could not be read stays (a failed read drops nothing).
    | ($old | map(select(.pinned) | select((.n) as $n | ($fresh | map(.n) | index($n)) == null)
                  | .class = coord_class(.class; .note)
                  | ($pins[(.n|tostring)] // null) as $p
                  | select($p == null or ((coord_stopped($p.labels // []; .class; $p.state) | not)
                                          and coord_foreign($p.labels // []) == null)))) as $kept
    | ($old | to_entries | map({key: (.value.n|tostring), value: .key}) | from_entries) as $oldpos
    # Priority first, across classes (coord_queue_ordered sorts the same way): an
    # entry the PM put on top (.top) stays first in the order it was put; then
    # priority, and within one priority a front entry (.front) first;
    # within one priority product before tooling; then by kind, newest first.
    | ($merged + $kept) | to_entries
    | sort_by(.value as $t | .key as $i
        | coord_tier($t.screen // false; $t.prin // 9; $t.process // false; $t.last // false; $t.focus // null) as $tier
        | [(if $t.process then 0 else 1 end), $tier] + coord_tier_keys($tier; $t.focus // null; $t.screen // false) +
        (if $t.top then [0, ($oldpos[($t.n|tostring)] // $i), 0, 0, 0, 0, 0, 0]
          else [1, 0, ($t.prin // 9),
                (if $t.front then 0 else 1 end), (if $t.front then ($oldpos[($t.n|tostring)] // $i) else 0 end),
                (if $t.tooling then 1 else 0 end),
                (if $t.class == "new" then ({"half-built":0, feature:1, other:2, polish:3}[$t.kind // ""] // 9) else 0 end),
                (if $t.class == "new" then -$t.n else $i end)] end))
    | map(.value)
    | {scope: $scope, label: ($ls | join(", ")), labels: $ls, seeded_at: $at, tickets: .}
      + (if $release.on == true then {release_held: $held} else {} end)
      + (if ($elsewhere | length) > 0 then {elsewhere: $elsewhere} else {} end)') || return 1
  printf '%s\n' "$out" | write
}

# The scopes were resolved to labels when seeded; re-resolving them asked GitHub
# one `label list` per scope on every tick, for an answer that does not move.
refresh() {
  local scope labels; scope=$(current | jq -r '.scope // empty')
  [ -n "$scope" ] || die "no scope recorded — run 'seed <scope>' first"
  labels=$(current | jq -r 'if (.labels | type) == "array" then .labels[] else empty end')
  if [ -n "$labels" ]; then fill "$scope" "$labels"; else seed "$scope"; fi
}

# A queue seeded before scopes were lists holds one label in .label and no .labels.
scope_labels() { current | jq -r 'if (.labels | type) == "array" then .labels[] else (.label // empty) end'; }

in_scope() { # <n> — 0 under any scope, 1 outside every one, 2 unreadable
  case "${1:-}" in ''|*[!0-9]*) die "in-scope needs a ticket number" ;; esac
  local ls have l
  ls=$(scope_labels); [ -n "$ls" ] || die "no scope recorded — run 'seed <scope>' first"
  grep -qxF -e "ticket $1" -e all <<<"$ls" && return 0
  ls=$(with_lists "$ls")
  have=$(swarm_gh issue view "$1" --repo "$REPO_SLUG" --json labels -q '.labels[].name' 2>/dev/null) \
    || { echo "coordinator-queue: #$1 could not be read" >&2; return 2; }
  while IFS= read -r l; do
    [ -n "$l" ] && grep -qxF -- "$l" <<<"$have" && return 0
  done <<< "$ls"
  return 1
}

add() {
  local n="" cls=new note="" front=false top=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --class) cls="${2:?--class needs a value}"; shift 2 ;;
      --front) top=true; shift ;;
      --first) front=true; shift ;;
      --note)  note="${2:-}"; shift 2 ;;
      -*)      die "unknown flag $1" ;;
      *)       n="$1"; shift ;;
    esac
  done
  case "$n" in ''|*[!0-9]*) die "add needs a ticket number" ;; esac
  case "$cls" in new) ;; repair|approved-merge) echo "coordinator-queue: #$n: there is no $cls class — queued as new (a PR that cannot merge is rebuilt fresh)" >&2; cls=new ;;
    *) die "class must be new" ;; esac
  # What the seed would know of it, read now: `list` and the live view rank it
  # the way the tick does. Unread, it ranks as no priority until the tick reads it.
  local meta view fr
  view=$(swarm_gh issue view "$n" --repo "$REPO_SLUG" --json number,labels,title 2>/dev/null)
  # Queued anyway (pinned or not is the owner's rule), but said now, not lost at the next re-seed.
  if fr=$(driver_repo_foreign "$(jq -r '[.labels[]?.name] | join(",")' <<<"$view" 2>/dev/null)"); then
    echo "coordinator-queue: warning: #$n belongs to $fr — no clone of it here, so a re-seed drops it and the tick never starts it" >&2
  fi
  meta=$(printf '%s' "$view" \
    | coord_jq -c "$COORD_TICKET_JQ"'[.labels[]?.name] as $ls
        | {prin: coord_prin($ls; null), kind: coord_kind($ls; ""; null; .title), polish: coord_polish($ls; null; .title),
           plist: (($ls | index($plist)) != null), tooling: coord_tooling($ls; .title), process: coord_process($ls),
           screen: coord_screen($ls; .title; .number), focus: coord_focus($ls), last: coord_last($ls; coord_prin($ls; null))}' 2>/dev/null)
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$meta" || meta='{}'
  cls=$(coord_jq -rn --arg c "$cls" --arg note "$note" "$COORD_TICKET_JQ"'coord_class($c; $note)')
  # A ticket whose PR is open waits at the tick until that PR merges or is rebuilt: said now.
  # Not of a "Fix: PR #<n>" note for that PR: it is a fix round of it, on its own branch (rebuild.sh).
  local pr=""
  pr=$(gh_open_prs "${GH_PRS_MAX_AGE:-300}" 2>/dev/null | jq -r --arg pre "$BRANCH_PREFIX" --arg t "$n" \
    "$BRANCH_TICKET_JQ"'[.[] | select(.headRefName | branch_is_ticket($pre; $t)) | .number] | first // empty' 2>/dev/null)
  [ -z "$pr" ] || [ "$(printf '%s\n' "$note" | sed -n '1s/^Fix: PR #\([0-9][0-9]*\).*/\1/p')" = "$pr" ] \
    || echo "coordinator-queue: warning: #$n has an open PR #$pr — it waits until that PR merges, or is rebuilt fresh once it cannot" >&2
  coord_queue_locked add_entry "$n" "$cls" "$note" "$front" "$top" "$meta" || die "the queue could not be written — #$n not queued"
  echo "queued #$n as $cls"
}
add_entry() { # <n> <class> <note> <front> <top> <meta>
  local out
  out=$(current | jq --argjson n "$1" --arg c "$2" --arg note "$3" --argjson front "$4" --argjson top "$5" --argjson meta "$6" '
    # What the queue already knew of it stands where this read came back empty.
    (((.tickets // []) | map(select(.n == $n)) | first // {} | del(.front, .top))
      + {n: $n, class: $c, note: $note, pinned: true} + $meta
      + (if $top then {top: true} elif $front then {front: true} else {} end)) as $e
    | ((.tickets // []) | map(select(.n != $n))) as $rest
    | .tickets = (if $top or $front then [$e] + $rest else $rest + [$e] end)') || return 1
  printf '%s\n' "$out" | write
}

set_class() { # <n> <class> [--note TEXT]
  case "${1:-}" in ''|*[!0-9]*) die "set-class needs a ticket number" ;; esac
  case "${2:-}" in new|repair|approved-merge) ;; *) die "class must be new" ;; esac
  set -- "$1" new "${@:3}"
  local setnote=false note=""
  case "${3:-}" in '') ;; --note) [ $# -ge 4 ] || die "--note needs a value"; setnote=true; note="$4" ;; *) die "unknown flag $3" ;; esac
  current | jq -e --argjson n "$1" 'any(.tickets[]?; .n == $n)' >/dev/null 2>&1 || die "#$1 is not queued"
  coord_queue_locked set_class_entry "$1" "$2" "$setnote" "$note" || die "the queue could not be written — #$1 unchanged"
  echo "#$1 is now $2"
}
set_class_entry() { # <n> <class> <setnote> <note>
  local out
  out=$(current | jq --argjson n "$1" --arg c "$2" --argjson sn "$3" --arg note "$4" \
    '.tickets = ((.tickets // []) | map(if .n == $n then .class = $c | (if $sn then .note = $note else . end) else . end))') || return 1
  printf '%s\n' "$out" | write
}

remove() {
  case "${1:-}" in ''|*[!0-9]*) die "remove needs a ticket number" ;; esac
  coord_queue_locked remove_entry "$1" || die "the queue could not be written — #$1 not removed"
  echo "removed #$1"
}
remove_entry() { # <n>
  local out
  out=$(current | jq --argjson n "$1" '.tickets = ((.tickets // []) | map(select(.n != $n)))') || return 1
  printf '%s\n' "$out" | write
}

list() {
  local n=0 t c note
  echo "scope: $(current | jq -r '.label // "none"')"
  while IFS=$'\t' read -r t c note; do
    [ -n "${t:-}" ] || continue
    n=$((n+1)); printf '%2d. #%-7s %-15s %s\n' "$n" "$t" "$c" "$note"
  done <<< "$(coord_queue_ordered)"
  [ "$n" -gt 0 ] || echo "the queue is empty"
}

case "${1:-}" in
  seed)    shift; seed "$@" ;;
  refresh) refresh ;;
  in-scope) shift; in_scope "$@" ;;
  add)     shift; add "$@" ;;
  remove)  shift; remove "$@" ;;
  set-class) shift; set_class "$@" ;;
  list)    list ;;
  -h|--help|"") sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
  *)       die "unknown command '$1'" ;;
esac
