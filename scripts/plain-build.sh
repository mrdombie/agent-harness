#!/usr/bin/env bash
# plain-build.sh <ticket>   one Claude session builds one ready ticket, and this script stays
#                           in charge of it until it has merged.
#
#   write    one session, test first, from the ticket and its comments to a commit
#   check    the project's checks run once, while a second session reads the change once
#   fix      the same writing session gets every red and every finding together
#   follow   push, open the pull request for the merge queue, then watch it: a red test, a
#            clash or a failed batch goes back to the same session; a cut-off run is run again
#
# Run it again on the same ticket and it carries on from where it stopped: everything it
# knows is in $STATE_DIR/plain/<ticket>/ and the worktree.
#
# It stops for a person in four cases only, each written on the ticket: a person put a stop
# on it, its pull request was closed, the machine could not set it up, or a fix round
# changed nothing. A question is never a stop: the session builds what the ticket says and
# writes the question in the pull request.
#
# One build may take several tickets: a line `<ticket> <ticket> …` in $STATE_DIR/plain/groups.txt.
# The first is the one started; the rest are claimed, built in that order and closed with it.
#
# One build may start on another that is written and not merged yet: a line `<ticket> <base ticket>`
# in $STATE_DIR/plain/onto.txt. Its branch is cut from the base's, it is reviewed from there, and it
# waits for the base to merge before it moves onto the trunk and is pushed.
#
# Checks: gates.local in harness.json, then one command a line in $STATE_DIR/plain/checks.txt.
# They run once, beside the review. After that the pull request's own run is the check: it runs
# them again on other machines, so a second round here would only do the same work twice.
# The quick ones, one command a line in $STATE_DIR/plain/scans.txt, run just before a push instead:
# they take seconds, and beside the review they never see what a fix round adds.
# Merge queue label: merge.queueLabel. A pull request is red when a check the trunk needs is red.
# Self-test: scripts/plain-build.test.sh
set -uo pipefail

T="${1:?usage: plain-build.sh <ticket>}"; T="${T#\#}"
case "$T" in ''|*[!0-9]*) echo "plain-build: '$T' is not a ticket number" >&2; exit 2 ;; esac
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/toolkit-env.sh" || exit 1
. "$HERE/issue-status.sh" || exit 1

CLAUDE="${PLAIN_CLAUDE:-claude}"; GH="${PLAIN_GH:-gh}"; NAP="${PLAIN_NAP:-120}"; RETRY_NAP="${PLAIN_RETRY_NAP:-600}"
QUIET="${PLAIN_QUIET:-3600}"; LOOK="${PLAIN_LOOK:-60}"   # a session silent this long has hung; how often that is read
# The exact model, never an alias that moves (the owner, 2026-12-24: "Make sure we are using opus 5.6").
MODEL="${PLAIN_MODEL:-claude-opus-5-6}"   # writes and reviews, each in its own session
QUEUE_LABEL=$(toolkit_cfg merge.queueLabel 2>/dev/null) || QUEUE_LABEL=mergify-trial
D="$STATE_DIR/plain/$T"; mkdir -p "$D"
BRANCH="${BRANCH_PREFIX}$T/plain"
# Short on purpose: a test runner opens a socket under TMPDIR, and macOS allows 104 bytes.
export TMPDIR="/tmp/pb-$T"; mkdir -p "$TMPDIR"

# To stderr: several callers read a function's stdout as its answer.
say()  { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$D/log" >&2; }
keep() { printf '%s' "$2" > "$D/$1"; }
kept() { cat "$D/$1" 2>/dev/null; }
all()  { printf '%s\n' "$T"; kept also | tr ' ' '\n' | grep .; }   # every ticket this build takes, in order
label_all()   { local t; for t in $(all); do issue_status_set "$t" "$1" >/dev/null 2>&1; done; }
release_all() { local t; for t in $(all); do bash "$CL" release "$t" >/dev/null 2>&1; done; }
claim()       { bash "$CL" acquire "$1" --branch "$BRANCH" --worktree "$WT" --pid $$ >/dev/null 2>"$D/claim.err"; }

# A stop is always written where a person looks: on the ticket.
stop() {
  say "STOPPED: $1"
  keep stopped "$1"
  $GH issue comment "$T" --repo "$REPO_SLUG" --body "The build stopped: $1

Work so far: \`${WT:-no worktree}\` on \`$BRANCH\`. Start it again with \`plain-build.sh $T\`.

<!-- harness:machine -->" >/dev/null 2>&1
  label_all "$LBL_PARKED"; release_all
  osascript -e "display notification \"Ticket $T stopped: see the ticket\" with title \"Build stopped\"" >/dev/null 2>&1
  exit 1
}

held() { # a person's stop on any of its tickets wins; one that cannot be read is waited out
  local why rc t
  for t in $(all); do
    while :; do
      why=$(bash "${PERSON_STOP:-$HERE/person-stop.sh}" check "$t" ${1:+"$1"} 2>&1); rc=$?
      [ "$rc" = 2 ] || break
      say "could not read whether a person stopped this; trying again"; sleep "$RETRY_NAP"
    done
    [ "$rc" = 0 ] || stop "$why"
  done
}

# ---- one Claude call ------------------------------------------------------------------
# The login is the account's own: no key and no token from this shell reaches it. It may
# read GitHub, never push, merge or touch a deployed service. A usage limit, a dropped
# network or a crash is waited out and tried again; it never ends the build.
hung() { # <pid> <its output> <where to say so>   ends a session that has said nothing for $QUIET seconds
  while sleep "$LOOK"; do   # GNU's stat first: its -f prints other text before it fails
    [ $(($(date +%s) - $(stat -c %Y "$2" 2>/dev/null || stat -f %m "$2" 2>/dev/null || date +%s))) -ge "$QUIET" ] || continue
    echo "it said nothing for $QUIET seconds, so it was ended" > "$3"; kill "$1"; sleep 10; kill -9 "$1"; return
  done
}
session() { # <name> <session flags…>   the prompt is on stdin
  local name="$1"; shift
  local out="$D/$name.jsonl" in="$D/$name.prompt" told=0 pid dog
  local DENY=('Bash(git push:*)' 'Bash(gh pr:*)' 'Bash(gh issue comment:*)' 'Bash(gh issue edit:*)' 'Bash(railway:*)')
  case "$name" in review*) DENY+=(Edit Write NotebookEdit) ;; esac
  cat > "$in"
  while :; do
    rm -f "$out.hung"; : > "$out"
    ( cd "$WT" && exec env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_MODEL -u GH_TOKEN -u GITHUB_TOKEN \
        HARNESS_HEADLESS=plain HARNESS_DRIVER_RUN="$T:plain" HARNESS_SCRATCH_DIR="$TMPDIR" \
        "$CLAUDE" -p --model "$MODEL" --name "$name" --output-format stream-json --verbose --permission-mode auto \
        --strict-mcp-config --mcp-config '{"mcpServers":{}}' \
        --settings "{\"outputStyle\":\"default\",\"claudeMdExcludes\":[\"$HOME/.claude/CLAUDE.md\"]}" --add-dir "$WT" --add-dir "$TMPDIR" \
        --disallowedTools "${DENY[@]}" \
        "$@" < "$in" > "$out" 2> "$out.err" ) & pid=$!
    hung "$pid" "$out" "$out.hung" >/dev/null 2>&1 & dog=$!
    wait "$pid"; kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
    grep '"type":"result"' "$out" 2>/dev/null | tail -1 > "$D/$name.result"
    if jq -e '.is_error == false' "$D/$name.result" >/dev/null 2>&1; then
      jq -c --arg n "$name" --arg m "$(jq -r 'select(.type == "system" and .subtype == "init") | .model' "$out" 2>/dev/null | head -1)" '{name:$n, model:$m, turns:.num_turns, minutes:(.duration_ms/60000|round), usage}' "$D/$name.result" >> "$D/usage.jsonl"
      return 0
    fi
    say "$name did not finish: $(jq -r '.result // empty' "$D/$name.result" 2>/dev/null | head -c 200) $(cat "$out.hung" 2>/dev/null) $(tail -1 "$out.err" 2>/dev/null | head -c 200)"
    [ "$told" = 1 ] || osascript -e "display notification \"Ticket $T is waiting on Claude and will try again\" with title \"Build waiting\"" >/dev/null 2>&1
    told=1; sleep "$RETRY_NAP"
    # The writing session may have been stored before it failed: then it is resumed.
    [ "${1:-}" != --session-id ] || ! grep -q "\"session_id\":\"$2\"" "$out" 2>/dev/null || set -- --resume "$2"
  done
}

writer() { # <name>: the one writing session; made on the first call, resumed on every other
  local id; id=$(kept session)
  if [ -n "$id" ]; then with_db session "$1" --resume "$id"
  else
    id=$(uuidgen | tr '[:upper:]' '[:lower:]'); keep session "$id"
    with_db session "$1" --session-id "$id"
  fi
}

# A database of its own, migrated and dropped again, for tests that need a real one.
with_db() {
  local tpl admin setup name
  tpl=$(toolkit_cfg tests.db.urlTemplate 2>/dev/null) || tpl=""
  [ -n "$tpl" ] || { "$@"; return; }
  admin=$(toolkit_cfg tests.db.admin); setup=$(toolkit_cfg tests.db.setup 2>/dev/null) || setup=true
  name="hp_${T}_$(date +%s)_$RANDOM"
  (
    trap 'dropdb --if-exists --maintenance-db="$admin" "$name" >/dev/null 2>&1' EXIT
    export DATABASE_URL="${tpl//\{name\}/$name}"
    until createdb --maintenance-db="$admin" "$name" </dev/null 2>>"$D/db.log" && ( cd "$WT" && bash -c "$setup" ) </dev/null >>"$D/db.log" 2>&1; do
      say "the test database could not be made (see $D/db.log); trying again" >&2
      dropdb --if-exists --maintenance-db="$admin" "$name" >/dev/null 2>&1; sleep "$NAP"
    done
    "$@"
  )
}

# ---- the change -----------------------------------------------------------------------
# Every check the trunk will not merge without: the queue's list and the branch rule's.
required() {
  local rules
  until rules=$($GH api "repos/$REPO_SLUG/rules/branches/$INTEGRATION_BRANCH" -q '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context' 2>"$D/rules.err"); do
    # A private repository on GitHub's free plan has no branch rules to read: the config's list stands alone.
    if grep -q 'Upgrade to GitHub Pro' "$D/rules.err"; then rules=""; say "GitHub enforces no branch rules here; reading the config's required checks only"; break; fi
    say "could not read the branch's rules; trying again"; sleep "$NAP"
  done
  { jq -r '(.gates.requiredChecks // [])[]' "$HARNESS_CFG"; printf '%s\n' "$rules"; } | jq -Rnc '[inputs | select(. != "")] | unique'
}
fetch()   { # a stalled connection is dropped after 30 s, and asked again
  until git -C "$1" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch -q origin "$INTEGRATION_BRANCH"; do # unbounded-ok: a stall ends it (lowSpeedTime)
    say "could not fetch $INTEGRATION_BRANCH; trying again"; sleep "$NAP"
  done
}
trunk()   { fetch "$WT"; }
head_()   { git -C "$WT" rev-parse HEAD; }
from()    { local c; c=$(kept cut); printf '%s' "${c:-origin/$INTEGRATION_BRANCH}"; }   # where this build's own work begins
changed() { [ -n "$(git -C "$WT" rev-list "$(from)..HEAD" 2>/dev/null | head -1)" ]; }
base_of() { awk -v t="$1" '$1 == t { print $2; exit }' "$STATE_DIR/plain/onto.txt" 2>/dev/null; }

committed() { # the session's work is a commit, or it is asked once more, or the build stops
  [ -z "$(git -C "$WT" status --porcelain)" ] && changed && return 0
  printf 'The working tree must end clean with your work committed on this branch. It is not:\n\n%s\n\nCommit what belongs to the ticket and remove what does not.\n' \
    "$(git -C "$WT" status --short | head -40)" | writer commit
  [ -z "$(git -C "$WT" status --porcelain)" ] && changed || stop "the session left work it did not commit, twice"
}

lines() { grep -vE '^[[:space:]]*(#|$)' "$STATE_DIR/plain/$1" 2>/dev/null; }
checks() { # every check once, but the quick ones
  local list
  list=$( { jq -r '(.gates.local // .gates.changed // [])[] | strings' "$HARNESS_CFG"; lines checks.txt; } | awk '!seen[$0]++' | grep -vxFf <(lines scans.txt))
  [ -n "$list" ] || { echo "no checks are named in harness.json: nothing ran"; return 1; }
  trunk
  run_each "$list"
}

scan() { # the quick checks, on what is about to be pushed; what is red goes to the writer once
  local list red; list=$(lines scans.txt); [ -n "$list" ] || return 0
  trunk
  red=$(run_each "$list") && { say "quick checks: green"; return 0; }
  say "quick checks: $(grep -c '^### ' <<<"$red") red"
  back_to_writer "fix-scan-$(head_ | cut -c1-8)" "These quick checks are red on what is about to be pushed:
$red" || say "the writer read the red quick checks and changed nothing: the pull request's run decides"
}

run_each() { # <commands, one a line>   prints each red one with the end of its output
  local c out rc red=0
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    out="$D/check.$(printf '%s' "$c" | tr -c 'a-zA-Z0-9' '_').out"
    # 75 is "the machine is busy and nothing ran": not a red, so it is asked again.
    while :; do
      ( cd "$WT" && bash "$HERE/machine-gate.sh" run --max 600 -- bash -c "$c" ) </dev/null >"$out" 2>&1; rc=$?
      [ "$rc" = 75 ] || break
    done
    if [ "$rc" != 0 ]; then red=1; printf '\n### `%s` failed (exit %s). Whole output: %s\n```\n%s\n```\n' "$c" "$rc" "$out" "$(tail -60 "$out")"; fi
  done <<<"$1"
  return "$red"
}

FINDINGS='{"type":"object","additionalProperties":false,"required":["findings"],"properties":{"findings":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["grade","file","line","what","why"],"properties":{"grade":{"enum":["critical","major","minor"]},"file":{"type":"string"},"line":{"type":"integer"},"what":{"type":"string"},"why":{"type":"string"}}}}}}'
review() { # <name> <from commit> <what to read>: one fresh session that has not seen the writing
  { printf 'Review the change %s..HEAD on this branch with the code-review skill at high effort. %s\n' "$2" "$3"
    printf 'You are the only review this change gets. Read the code around it too, and run a test when that settles a doubt. Change no file.\n'
    printf 'Hold it against the ticket below: every acceptance point, and every rule and test the comments ask for. A point with no test that would go red without the code is a finding.\n'
    printf 'Read the design the ticket links to as well, and hold the structure against it: who owns the job, which layer it sits in, where the data lives. For each function, type, list, table, route, store or check the change adds, search the repository, old code and new, for another place that does the same job. A second place doing one job with no step named that removes the other, a call that goes round the owner, or an owner, layer or data model that is not the one in the design, is major.\n'
    others_said 'Something this change adds that another of them adds as well, under any name, is a second place doing one job: major, unless the design gives it to this ticket.'
    printf 'Grades: critical = wrong or lost data, a security hole, something published without approval. major = a person misled or stuck, a requirement missing, a guard that cannot fail. minor = anything else worth fixing. Leave out taste, and faults in lines this change did not touch.\n\n'
    ticket
  } | session "$1" --json-schema "$FINDINGS"
  jq -r '(.structured_output // (.result | fromjson? // {})).findings // error("no findings list") | .[] | "- [\(.grade)] \(.file):\(.line) — \(.what) \(.why)"' "$D/$1.result" 2>/dev/null
}
reviewed_ok() { jq -e '(.structured_output // (.result | fromjson? // {})) | has("findings")' "$D/$1.result" >/dev/null 2>&1; }

ticket() { # every ticket of this build, with its comments, in the order it is built
  local t; for t in $(all); do one_ticket "$t" "$D/ticket$([ "$t" = "$T" ] || printf '.%s' "$t").json"; done
}
one_ticket() { # <ticket> <its record>
  jq -r --arg t "$1" '"THE TICKET  #\($t): \(.title)\n\n\(.body)\n" + (if (.comments|length) > 0 then "\nCOMMENTS ON IT (the later one wins where two disagree)\n\n" + ([.comments[] | "— \(.author.login), \(.createdAt):\n\(.body)"] | join("\n\n")) else "" end)' "$2"
}

# The other builds under way, so two sessions at once do not each write the same thing: neither
# can find the other's work by searching the repository, because it has not merged yet.
others() {
  local d w t
  for d in "$STATE_DIR"/plain/*/; do
    t=$(basename "$d"); [ "$d" != "$D/" ] && [ -f "$d/pid" ] && [ -f "$d/wt" ] || continue
    kill -0 "$(cat "$d/pid")" 2>/dev/null || continue
    w=$(cat "$d/wt"); [ -d "$w" ] || continue
    printf -- '- #%s %s: %s\n' "$t" "$(jq -r '.title // ""' "$d/ticket.json" 2>/dev/null)" "$w"
  done
}
others_said() { # <what to do about them>
  local o; o=$(others); [ -z "$o" ] || printf '\nOTHER BUILDS UNDER WAY. Their work has not merged, so searching this tree does not find it. Read their working copies (`git -C <path> diff origin/%s`), never write in one. %s\n%s\n' "$INTEGRATION_BRANCH" "$1" "$o"
}

first_prompt() {
  cat <<EOF
You are building one ticket in this repository, from start to a finished commit, alone, in one session.
You are in the working tree for it, on branch $BRANCH. Nobody is here to answer questions.
$([ -z "$(kept also)" ] || printf '\nThis build takes %s tickets, given below in the order to build them: %s. Together they are one change and one pull request. Build each one whole, in that order, and commit it before you start the next. A later one may stand on an earlier one, so "starts after" between them is met. Every acceptance point of every one of them is owed.\n' "$(all | wc -l | tr -d ' ')" "$(all | sed 's/^/#/' | tr '\n' ' ')")
$([ -z "$(kept cut)" ] || printf '\nThis branch already holds #%s, written and not merged yet, up to commit %s. Build on it as if it were in the trunk, and leave its work as it is.\n' "$(kept onto)" "$(kept cut)")
1. Read the ticket below with its comments, and every ticket it links to as its design (\`gh issue view <number> --repo $REPO_SLUG --json title,body,comments\`). The tests and rules the comments ask for are acceptance points like any other. Read the parts of CLAUDE.md and AGENTS.md that bear on what you change.
2. Before writing, list for yourself every acceptance point and the test that will prove it.
3. Build all of it. For each behaviour write the failing test first, see it fail, then write the code. A new guard ships with its plant, run and killed. Touch only the files the ticket needs: if making something compulsory would edit files all over the repository, choose the form that does not.
   One job has one owner. Before you add a function, type, list, table, route, store or check, search the repository, old code and new, for what already does that job, and use it or extend it. Follow the design on who owns what, which layer it sits in and where the data lives. If the design replaces an old place, remove it here when the ticket says so; otherwise list it in the pull request under \`## Old places left\` with the step that removes it, or \`no step\`.
4. While writing, run only the test for the part you are on. Do not run the project's whole check set, a whole-app type check or the whole test suite: they run after you, once, and any red comes back to you.
5. Commit on this branch with a conventional commit message. Do not push, and do not open a pull request.
6. Write the pull request description to $D/pr-body.md: what changed; each acceptance point and the test that proves it; a \`## Deleted tests\` section if you removed a test file or a case, one line a file with its whole path, - \`path\` → covered by \`path\` or - \`path\` → removed on purpose: why, until \`bash $HERE/check-deleted-tests.sh --base origin/$INTEGRATION_BRANCH --head HEAD --body-file $D/pr-body.md\` passes; a \`## Evidence routes\` list of the routes if a screen changed; and \`## Open questions\` with anything the ticket or its design left undecided or got wrong and what you chose, or \`None\`. Do not write "Closes".

If something is undecided, do not stop: build what the ticket says and write the question down there.
$(others_said 'Before you add something shared, look for it there too. If another build is making it, its ticket and the design say who owns it: build on the same name and place, and write it under `## Open questions`.')

$(ticket)
EOF
}

back_to_writer() { # <name> <text>: give the writing session what is wrong; a round that changes nothing stops
  local before; before=$(head_)
  printf '%s\n\nFix the cause of each one, with a test that goes red without the fix where the fault is in behaviour. Fix every point, the minor ones too. If one is wrong, say why in %s/pr-body.md under "## Not changed" and leave the code. Run only the tests you need. Run a plant again only if you changed it, the code it breaks or the test it names: the rest were killed when they were written and all of them run every night. Commit, do not push.\n' "$2" "$D" | writer "$1"
  committed
  [ "$(head_)" != "$before" ] || return 1
}

# A build that started on another one: once that has merged, its own commits move onto the trunk.
settle() {
  local cut before tip; cut=$(kept cut); [ -n "$cut" ] || return 0
  [ "$(cat "$STATE_DIR/plain/$(kept onto)/phase" 2>/dev/null)" = merged ] || say "waiting for ticket $(kept onto), which this one stands on, to merge"
  while [ "$(cat "$STATE_DIR/plain/$(kept onto)/phase" 2>/dev/null)" != merged ]; do : > "$D/waiting"; sleep "$NAP"; done
  rm -f "$D/waiting"
  trunk; tip=$(git -C "$WT" rev-parse "origin/$INTEGRATION_BRANCH"); before=$(git -C "$WT" rev-list --count "$cut..HEAD")
  if ! git -C "$WT" rebase -q --onto "origin/$INTEGRATION_BRANCH" "$cut" >"$D/settle.out" 2>&1; then
    git -C "$WT" rebase --abort >/dev/null 2>&1
    printf 'The ticket this branch stands on, #%s, has merged. Move your own commits onto the trunk: `git rebase --onto origin/%s %s`, resolving every clash so that what merged and what you built both hold. Its commits up to %s must not come along. Run the tests of what clashed. Do not push.\n' \
      "$(kept onto)" "$INTEGRATION_BRANCH" "$cut" "$cut" | writer settle
  fi
  [ -z "$(git -C "$WT" status --porcelain)" ] && git -C "$WT" merge-base --is-ancestor "$tip" HEAD && changed \
    || stop "it could not be moved from ticket $(kept onto) onto $INTEGRATION_BRANCH"
  keep cut ""; say "moved $before commits onto $INTEGRATION_BRANCH, after ticket $(kept onto)"
}

# ---- after the push -------------------------------------------------------------------
push() {
  local n=0
  held "$(kept pr)"
  scan
  until git -C "$WT" push -u origin "HEAD:refs/heads/$BRANCH" >"$D/push.out" 2>&1; do
    n=$((n + 1)); say "push refused: $(grep -vE '^\s*$' "$D/push.out" | tail -1 | head -c 200)"
    if grep -qE 'Could not resolve host|unable to access|Connection (reset|refused|timed out)|early EOF' "$D/push.out"; then sleep "$RETRY_NAP"; continue; fi
    back_to_writer "fix-push-$n" "The push was refused by the repository's own hook:
$(tail -80 "$D/push.out")" || stop "the push is refused and a fix round changed nothing: $(tail -3 "$D/push.out" | tr '\n' ' ' | head -c 400)"
  done
  say "pushed $(head_ | cut -c1-10)"
}

open_pr() {
  local pr body="$D/pr-body.md"
  pr=$($GH pr list --repo "$REPO_SLUG" --head "$BRANCH" --state open --json number -q '.[0].number // empty')
  if [ -z "$pr" ]; then
    [ -s "$body" ] || printf 'Built from ticket #%s.\n' "$T" > "$body"
    grep -qE "Closes #$T\b" "$body" || { printf '\n'; all | sed 's/^/Closes #/'; printf '\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n'; } >> "$body"
    $GH pr create --repo "$REPO_SLUG" --base "$INTEGRATION_BRANCH" --head "$BRANCH" --label "$QUEUE_LABEL" \
      --title "$(git -C "$WT" log --reverse --format=%s "origin/$INTEGRATION_BRANCH..HEAD" | head -1)" --body-file "$body" >"$D/pr.out" 2>&1 \
      || stop "the pull request could not be opened: $(tail -2 "$D/pr.out" | tr '\n' ' ')"
    pr=$($GH pr list --repo "$REPO_SLUG" --head "$BRANCH" --state open --json number -q '.[0].number // empty')
  fi
  [ -n "$pr" ] || stop "the pull request was opened but cannot be found"
  keep pr "$pr"; label_all "$LBL_IN_REVIEW"
  say "pull request $pr is ready and labelled for the merge queue"
}

# One word for where the pull request is, then what to say about it.
#   merged | closed | clash | red <names> | cut <run ids> | batch <title> | wait <why>
where() {
  jq -r --argjson need "$NEED" '
    def done: (.status // "COMPLETED") == "COMPLETED";
    def run: (.u | capture("/runs/(?<r>[0-9]+)").r)? // "";
    ([.statusCheckRollup[]? | {n: (.name // .context), s: (.startedAt // ""), done: done, c: ((.conclusion // .state // "") | ascii_upcase), u: (.detailsUrl // .targetUrl // "")}]
      | group_by(.n) | map(max_by(.s))) as $all
    | ($all | map(select(.n | startswith("Mergify") | not))) as $ci
    | ($all | map(select(.n == "Mergify Merge Queue")) | first) as $mq
    | ($ci | map(select(.done and (.c == "FAILURE" or .c == "ERROR") and (.n as $n | ($need | index($n)) != null)))) as $bad
    | ($ci | map(select(.done and (.c == "CANCELLED" or .c == "TIMED_OUT" or .c == "STALE" or .c == "STARTUP_FAILURE")))) as $cut
    # A needed red whose own run has ended is acted on now: no other run can make it green, and its
    # logs can be read. A run still going, or one a machine cut short, may be red for that alone.
    | [(($ci[] | select(.done | not)), $cut[]) | run] as $unsure
    | ($bad | map(select(run as $r | $unsure | index($r) == null))) as $sure
    | if .state == "MERGED" then "merged"
      elif .state == "CLOSED" then "closed"
      elif .mergeable == "CONFLICTING" then "clash"
      elif ($sure | length) > 0 then "red " + ([$sure[].n] | join(", "))
      elif ($ci | any(.done | not)) then "wait its tests are running"
      elif ($cut | length) > 0 and (($bad | length) > 0 or ($cut | any(.n as $n | ($need | index($n)) != null))) then "cut " + ([$cut[].u | capture("/runs/(?<r>[0-9]+)").r] | unique | join(" "))
      elif ($bad | length) > 0 then "red " + ([$bad[].n] | join(", "))
      elif ($mq.done and ($mq.c == "FAILURE" or $mq.c == "CANCELLED" or $mq.c == "ACTION_REQUIRED")) then "batch " + ($mq.c)
      else "wait for the merge queue" end'
}

follow() {
  local pr last="" view at n=0 sha seen=""
  pr=$(kept pr); NEED=$(required)
  while :; do
    view=$($GH pr view "$pr" --repo "$REPO_SLUG" --json state,mergeable,statusCheckRollup,headRefOid 2>/dev/null) || { sleep "$NAP"; continue; }
    at=$(where <<<"$view"); sha=$(jq -r .headRefOid <<<"$view")
    [ "$at" = "$last" ] || say "pull request $pr: $at"
    last="$at"
    case "$at" in
      merged) return 0 ;;
      closed) stop "pull request $pr was closed without merging" ;;
      wait*)  : > "$D/waiting"; sleep "$NAP"; continue ;;
    esac
    rm -f "$D/waiting"
    held "$pr"
    case "$at" in
      cut*) # the machine stopped the run, not the change
        osascript -e "display notification \"A test run for ticket $T was cut off and is being run again\" with title \"Test machine\"" >/dev/null 2>&1
        for n in ${at#cut }; do $GH run rerun "$n" --failed --repo "$REPO_SLUG" >/dev/null 2>&1; done
        sleep "$NAP"; continue ;;
      batch*)
        if [ "$seen" != "$sha" ]; then # out of the queue once on this commit: ask again
          seen="$sha"; $GH pr comment "$pr" --repo "$REPO_SLUG" --body '@mergifyio requeue' >/dev/null 2>&1
          sleep "$NAP"; continue
        fi
        bring_in_trunk "It passed its own tests and failed twice in the merge queue, tested together with the newest $INTEGRATION_BRANCH." ;;
      clash) bring_in_trunk "It clashes with $INTEGRATION_BRANCH." ;;
      red*)
        rm -f "$D/not-mine"
        red_logs "$pr" > "$D/ci-red.txt"
        if ! back_to_writer "fix-ci-$(head_ | cut -c1-8)" "The pull request's tests are red: ${at#red }.
The end of each failed job's log is in $D/ci-red.txt. If a failure is not from this change (origin/$INTEGRATION_BRANCH has it too, or the test machine failed), change nothing for it and write one line saying how you know to $D/not-mine."; then
          # A newer commit is up already: its own run decides.
          [ "$($GH pr view "$pr" --repo "$REPO_SLUG" --json headRefOid -q .headRefOid 2>/dev/null || echo "$sha")" = "$sha" ] || { last=""; sleep "$NAP"; continue; }
          [ -s "$D/not-mine" ] || stop "its tests are red (${at#red }) and a fix round changed nothing"
          say "not from this change: $(head -c 300 "$D/not-mine")"
          sleep "$RETRY_NAP"
          for n in $(jq -r '[.statusCheckRollup[]? | select((.conclusion // "") == "FAILURE") | .detailsUrl // "" | capture("/runs/(?<r>[0-9]+)").r] | unique | .[]' <<<"$view"); do
            $GH run rerun "$n" --failed --repo "$REPO_SLUG" >/dev/null 2>&1
          done
          sleep "$NAP"; continue
        fi
        late_reds "$pr" "$sha" "${at#red }" ;;
    esac
    push; last=""
    sleep "$NAP"
  done
}

# A run that was still going when the writer was told may have gone red since. Pushing without it
# buys a whole run to be told the rest, so whatever is new goes back before the push.
late_reds() { # <pr> <the commit the writer was told about> <the names it was told>
  local view at name new told="$3"
  while view=$($GH pr view "$1" --repo "$REPO_SLUG" --json state,mergeable,statusCheckRollup,headRefOid 2>/dev/null); do
    at=$(where <<<"$view"); new=""
    case "$at" in "red "*) [ "$(jq -r .headRefOid <<<"$view")" = "$2" ] || return 0 ;; *) return 0 ;; esac
    while IFS= read -r name; do
      grep -qxF -- "$name" <<<"${told//, /$'\n'}" || new="$new${new:+, }$name"
    done <<<"$(sed 's/^red //; s/, /\n/g' <<<"$at" | tr -d '\r')"
    [ -n "$new" ] || return 0
    say "pull request $1: red $new too, before the fix went up"
    red_logs "$1" > "$D/ci-red.txt"
    back_to_writer "fix-ci-$(head_ | cut -c1-8)" "More of the pull request's tests have gone red since, on the commit before your fix: $new.
The end of each failed job's log is in $D/ci-red.txt. Your fix is not pushed yet. If it already covers one of these, leave the code." \
      || say "the writer read them and changed nothing more"
    told="$told, $new"
  done
}

red_logs() { # <pr>
  local id
  for id in $($GH pr view "$1" --repo "$REPO_SLUG" --json statusCheckRollup -q '.statusCheckRollup[] | select(.conclusion == "FAILURE") | .detailsUrl' | sed -n 's#.*/job/\([0-9]*\).*#\1#p' | sort -u); do
    printf '\n===== job %s\n' "$id"; $GH run view --repo "$REPO_SLUG" --job "$id" --log-failed 2>&1 | tail -300
  done
}

bring_in_trunk() { # <why>
  trunk
  if ! back_to_writer "merge-trunk-$(head_ | cut -c1-8)" "$1 Merge origin/$INTEGRATION_BRANCH into this branch with a merge commit, resolve every clash keeping what both sides meant, and make the tests of both sides pass."; then
    stop "it does not merge with $INTEGRATION_BRANCH and a round changed nothing"
  fi
}

finish() {
  local pr t; pr=$(kept pr)
  for t in $(all); do bash "$HERE/close-ticket.sh" "$t" "$pr" 2>&1 | tee -a "$D/log"; done
  release_all
  bash "$HERE/announce-shipped.sh" "$T" "$(jq -r .title "$D/ticket.json")" "https://github.com/$REPO_SLUG/pull/$pr" | tee -a "$D/log"
  # Merged is verified above, so the tree holds nothing GitHub does not.
  case "$WT" in "$(toolkit_worktree_root)"/?*) git -C "$MAIN_REPO" worktree remove --force "$WT" 2>>"$D/log" ;; esac
  keep phase merged
  rm -rf "/tmp/pb-$T"
}

# ---- the run --------------------------------------------------------------------------
start() {
  local st t base at taken=""
  $GH issue view "$T" --repo "$REPO_SLUG" --json number,title,body,comments,labels,state > "$D/ticket.json" || { echo "plain-build: ticket $T cannot be read" >&2; exit 1; }
  st=$(jq -r --arg r "$LBL_READY" 'if .state != "OPEN" then "closed" elif any(.labels[]; .name == $r) then "ready" else "not ready" end' "$D/ticket.json")
  # A ticket on another build is not ready on its own: its blocker has not closed. That build must be written.
  base=$(base_of "$T")
  case "$(cat "$STATE_DIR/plain/${base:-none}/phase" 2>/dev/null)" in check|push|follow) [ "$st" = closed ] || st=ready ;; *) base="" ;; esac
  [ "$st" = ready ] || { echo "plain-build: ticket $T is $st; only a ticket marked $LBL_READY is built" >&2; rmdir "$D" 2>/dev/null; exit 3; }
  keep also "$(awk -v t="$T" '$1 == t { $1 = ""; sub(/^ +/, ""); print; exit }' "$STATE_DIR/plain/groups.txt" 2>/dev/null)"
  for t in $(kept also); do
    $GH issue view "$t" --repo "$REPO_SLUG" --json number,title,body,comments,labels,state > "$D/ticket.$t.json" && [ "$(jq -r .state "$D/ticket.$t.json")" = OPEN ] \
      || { echo "plain-build: ticket $t, built with $T, cannot be read or is closed" >&2; exit 1; }
  done
  held
  WT="$(toolkit_worktree_root)/${BRANCH_PREFIX}$T-plain" || exit 1
  for t in $(all); do
    claim "$t" || { echo "plain-build: ticket $t is already taken: $(head -1 "$D/claim.err")" >&2; for t in $taken; do bash "$CL" release "$t" >/dev/null 2>&1; done; exit 4; }
    taken="$taken $t"
  done
  label_all "$LBL_CLAIMED"
  fetch "$MAIN_REPO"
  at="origin/$INTEGRATION_BRANCH"; keep cut ""
  if [ -n "$base" ]; then
    at=$(git -C "$MAIN_REPO" rev-parse --verify -q "refs/heads/${BRANCH_PREFIX}$base/plain") || stop "ticket $base, which this one stands on, has no branch here"
    keep onto "$base"; keep cut "$at"
  fi
  HARNESS_CFG_PATH="$HARNESS_CFG" bash "$HERE/worktree-sparse.sh" add "$MAIN_REPO" "$WT" -q --no-track -b "$BRANCH" "$at" >/dev/null 2>"$D/setup.err" \
    && bash "$HERE/builder-install.sh" "$WT" >"$D/setup.out" 2>&1 \
    && bash "$HERE/ensure-hooks.sh" "$MAIN_REPO" "$WT" >>"$D/setup.out" 2>&1 \
    && ( cd "$WT" && jq -r '(.worktree.prepare // [])[]' "$HARNESS_CFG" | while IFS= read -r c; do bash -c "$c" </dev/null || exit 1; done ) >>"$D/setup.out" 2>&1 \
    || stop "the machine could not set the working copy up: $(cat "$D/setup.err" | head -c 200) $(tail -2 "$D/setup.out" 2>/dev/null | tr '\n' ' ')"
  keep wt "$WT"; keep phase write; say "started ticket $T: $(jq -r .title "$D/ticket.json")${base:+, on ticket $base}"
}

# One run a ticket: a second one on the same ticket would drive the same session.
if [ -f "$D/pid" ] && kill -0 "$(kept pid)" 2>/dev/null; then echo "plain-build: ticket $T is already being built (process $(kept pid))" >&2; exit 4; fi
keep pid $$
rm -f "$D/stopped" "$D/waiting"

WT=$(kept wt)
if [ -z "$WT" ]; then start
else
  [ -d "$WT" ] || { [ "$(kept phase)" = merged ] && { echo "ticket $T has already merged"; exit 0; }; stop "its working copy $WT is gone"; }
  held "$(kept pr)"
  for t in $(all); do claim "$t" || true; done
  say "carrying on from: $(kept phase)"
fi

if [ "$(kept phase)" = write ]; then
  if [ -n "$(kept session)" ]; then printf 'You were interrupted. Carry on with the ticket from where you were, to the finished commit and %s/pr-body.md.\n' "$D" | writer write-again
  else first_prompt | writer write; fi
  committed; say "written: $(git -C "$WT" diff --shortstat "$(from)...HEAD")"
  keep phase check
fi

if [ "$(kept phase)" = check ]; then
  trunk; base=$(git -C "$WT" merge-base "$(from)" HEAD); read_at=$(head_)
  say "checks and the review, side by side"
  ( with_db checks > "$D/red.0"; echo $? > "$D/red.0.rc" ) & checks_pid=$!
  until review review "$base" "" > "$D/findings"; reviewed_ok review; do say "the review gave no list; asking again"; sleep "$NAP"; done
  wait "$checks_pid"
  say "review: $(grep -c '^- ' "$D/findings") findings; checks: exit $(cat "$D/red.0.rc")"
  if [ -s "$D/findings" ] || [ "$(cat "$D/red.0.rc")" != 0 ]; then
    if back_to_writer fix-review "A reviewer who did not see you write it read your change, and the project's checks ran on it.

FINDINGS
$(cat "$D/findings")

RED CHECKS
$(cat "$D/red.0")"; then
      # Only the fix is read again, once, and only what would harm someone holds it.
      if grep -qE '^- \[(critical|major)\]' "$D/findings"; then
        until review review-fix "$read_at" "Everything before it has been reviewed: read only this fix, and report only critical and major." > "$D/findings.fix"; reviewed_ok review-fix; do sleep "$NAP"; done
        say "review of the fix: $(grep -cE '^- \[(critical|major)\]' "$D/findings.fix") findings"
        ! grep -qE '^- \[(critical|major)\]' "$D/findings.fix" || back_to_writer fix-review-2 "The fix was read again:
$(grep -E '^- \[(critical|major)\]' "$D/findings.fix")" || say "the writer changed nothing for these and says why in the pull request"
      fi
    else
      [ "$(cat "$D/red.0.rc")" = 0 ] || say "the writer read the red checks and changed nothing: the pull request's run decides"
    fi
  fi
  keep phase push
fi

[ "$(kept phase)" != recheck ] || keep phase push   # a build an older version left there
[ "$(kept phase)" != push ]    || { settle; push; open_pr; keep phase follow; }
[ "$(kept phase)" != follow ]  || { follow; finish; }
