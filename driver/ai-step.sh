#!/usr/bin/env bash
# ai-step.sh — the one place the driver hands control to a model, and therefore
# the one place it has to be suspicious.
#
#   driver_ai_step <ticket> <step> [--as <slot>] [--continue <log>] [context-file…]
#
# It fills the brief's placeholders, runs the step INSIDE the ticket's worktree,
# keeps the transcript, and then checks four things before it believes the answer:
#
#   0. THE BRIEF WAS ACTUALLY FILLED IN. briefs/README.md: "substitute all of them
#      before sending … a placeholder left unfilled reaches the model literally."
#      Nothing substituted, so on the 2026-09-27 trial the plan prompt was
#      byte-identical for two different tickets and six placeholders reached the
#      model as text. A placeholder with no value is now a refusal, because an odd
#      prompt cannot be seen from outside and a stopped step can.
#   1. THE NAMED SKILLS ACTUALLY RAN. This used to read a `skill:` front-matter
#      line, and no shipped brief has one — so `skill_want` was empty, exit 21
#      could never fire, and all three AI steps were ungated. It was invisible
#      because the fixture WROTE that front matter into its own briefs. The set now
#      comes from briefs/facts.json, which is where the briefs declare it, and the
#      answer's own `skills` array is cross-checked against the log as well: a
#      skill claimed in the answer and absent from the transcript is a failed step.
#   2. IT ANSWERED RATHER THAN ASKED. Any step may return a question instead;
#      that parks the ticket with it, which is the design's "always asks rather
#      than guesses".
#   3. THE ANSWER MEETS ITS CONTRACT, when one exists. `briefs/schemas/<step>.json`
#      belongs to the briefs ticket. Absent is normal and not an error — the
#      driver must work before those land — but present and unmatched is a refusal,
#      and so is a contract that could not be READ: an unparseable schema, a schemas
#      directory that is not there, a path that is a directory or a dead symlink, a
#      validator that could not be reached. The check is one call to
#      `briefs/validate.sh`, which is the only thing here that reads a WHOLE schema.
#
# The checks are in that order on purpose. An answer that never ran its skill is
# not made trustworthy by being well-shaped, so the shape is checked last.
#
# WHERE THE ANSWER IS READ FROM. `structured_output` on the result object, not the
# last message. The kit's own Stop hook (signoff-backstop) replaces the final
# message with the sign-off banner, and on the trial that made every AI answer
# unreadable: the whole of `.result` was four lines of banner with no JSON in it.
# Measured 2026-09-28: with `--json-schema` passed, `structured_output` carries the
# answer and survives that nag intact. The hook is also told to stand down through
# HARNESS_DRIVER_RUN — both halves, because either one alone leaves a way for an
# instruction meant for a person to rewrite a machine's answer.
[ -n "${DRIVER_DIR:-}" ] || . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/driver-env.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/state.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/facts.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)/person-words.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/standard-answer.sh" || exit 1

# The Skill a brief names in its own front matter, when it has one. Kept because a
# brief MAY pin one, and the fixtures that write it are testing a real feature —
# but it is no longer the only source, and it was never present on a shipped brief.
driver_brief_skill() { sed -n '1,20{/^skill:[[:space:]]*/s///p;}' "$1" | head -1 | tr -d '[:space:]'; }

# driver_record_usage <ticket> <slot> <log> <prompt> — what a step cost, how big its
# context got, and how many words it was given, appended under .usage[<slot>] and
# added to .spend. These are the shadow run's measurements (words per step, spend).
# The log may carry non-JSON lines, so it
# is read line by line; a step that left no result line records a cost of 0.
# THE COST IS WHAT THIS CALL ADDED. The CLI's total_cost_usd is the session's running
# total, kept across --resume: read on the origin project, 3.02 after a session's first
# task and 5.11 after its second, which added 2.09. Recorded as it was, every call into a
# session after the first counted the ones before it again. Each result also says what it
# added since the result before it (model_usage_since_last_result), so the call's cost is
# the sum of those; a CLI that does not say so is read by its total, as before.
# And what the session itself said of its context, which the build step's hand-over
# reads: `window`, the context window the result reports for the session's model (0 when
# it reports none), and `compactPre` / `compactPost`, the size its harness last compacted
# the context at during this call and the size it kept (0 when it did not compact).
driver_record_usage() {
  local u words
  [ -s "$3" ] || return 0
  u=$(jq -Rsc '
    [ split("\n")[] | fromjson? // empty ] as $ev
    | [ $ev[] | select(.type == "assistant") | .message.usage // empty
        | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)) ] as $ctx
    | ([ $ev[] | select(.type == "result") ] | last) as $r
    | ([ $ev[] | select(.type == "system" and .subtype == "init") | .model | strings ] | last) as $m
    | ([ $ev[] | select(.type == "system" and .subtype == "compact_boundary") | .compact_metadata | objects ] | last) as $c
    | (($r.modelUsage? // {}) | if type == "object" then . else {} end) as $mu
    | [ $ev[] | select(.type == "result") | .model_usage_since_last_result | objects ] as $since
    | { cost: (if ($since | length) > 0 then ([ $since[] | .[] | objects | .costUSD | numbers ] | add // 0)
               else ($r.total_cost_usd // 0) end),
        turns: ($r.num_turns // 0),
        ctxFirst: ($ctx | first // 0), ctxMax: ($ctx | max // 0), ctxLast: ($ctx | last // 0),
        window: ((if $m != null then ($mu[$m] | objects | .contextWindow | numbers) else null end)
                 // ([ $mu[] | objects | .contextWindow | numbers ] | max) // 0),
        compactPre: (($c.pre_tokens? | numbers) // 0), compactPost: (($c.post_tokens? | numbers) // 0) }' "$3" 2>/dev/null)
  [ -n "$u" ] || return 0
  words=$(wc -w < "$4" 2>/dev/null | tr -d ' ')
  _driver_state_edit "$1" --arg s "$2" --argjson u "$u" --argjson w "${words:-0}" \
    '.usage[$s] = ((.usage[$s] // []) + [$u + {words: $w}]) | .spend = ((.spend // 0) + $u.cost)'
  driver_say "   $2: \$$(jq -r '.cost' <<<"$u") · context $(jq -r '"\(.ctxFirst)→\(.ctxMax)"' <<<"$u") tokens · ${words:-?} words given"
}

# _driver_review_asked <ticket> <slot> — the ticket as filed and the approved picture,
# so the reviewer knows what the change is for: what is wrong data here is a fact about
# the ask, not about the code. It widens nothing: the brief's closed list is what is raised.
_driver_review_asked() {
  local t="$1" slot="$2" ref src wt cj
  ref=$(driver_state_get "$t" design_ref | tr -d '[:space:]'); src=$(driver_state_get "$t" design_source)
  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] || wt="$MAIN_REPO"
  printf '\n---\n## What this change was asked to do — judge the diff against it\n\n'
  printf 'The ticket, as filed:\n\n%s\n\n' "$(cat "$(driver_fact_dir "$t" "$slot")/TICKET" 2>/dev/null || driver_fact_ticket "$t")"
  if [ -n "$ref" ]; then
    printf 'Approved picture: %s (designSource=%s)' "$ref" "${src:-unknown}"
    [ ! -f "$wt/$ref" ] || printf ' — open it at %s' "$wt/$ref"
    printf '\n'
    cj="$(driver_state_dir "$t")/steps/compare.json"
    if [ -s "$cj" ]; then
      printf 'The compare step held %s render(s) beside it. Its differences: %s\n' \
        "$(jq -r '[.renders[]?] | length' "$cj" 2>/dev/null)" \
        "$(jq -r '[.differences[]? | "\(.what) (\(if .fixed then "fixed" else "stands" end): \(.reason // ""))"] | if length == 0 then "none" else join("; ") end' "$cj" 2>/dev/null)"
    fi
  else
    printf 'No approved picture (designSource=%s): the ticket body stands in for the design.\n' "${src:-none}"
  fi
  printf '\nRead it to know what this change is for and what its data must be. It adds no kind of finding: raise only the harm the brief lists.\n'
}

# The skills briefs/facts.json declares for a step: the machine-readable list the
# briefs own and the driver never read. Empty when there is no facts.json, which is
# normal for a fixture pointing DRIVER_BRIEFS at a directory of its own.
#
# A PLAN DEBUGS ONLY A BUG. systematic-debugging is a plan skill on a bug ticket alone
# (driver_ticket_is_bug); on any other ticket it is not declared, so a feature plan is
# neither told to load it nor counted as having run its skills by loading it.
driver_declared_skills() { # <step> [ticket]
  local f="$DRIVER_BRIEFS/facts.json" drop=""
  [ -f "$f" ] || return 0
  if [ "$1" = plan ] && [ -n "${2:-}" ] && ! driver_ticket_is_bug "$2"; then drop="superpowers:systematic-debugging"; fi
  jq -r --arg s "$1" --arg drop "$drop" '(.steps[$s].skills // [])[] | select(. != $drop)' "$f" 2>/dev/null
}

# driver_ticket_is_bug <ticket> — 0 when the ticket carries a bug label (labels.bug,
# default "bug type:bug"); also 0 when its labels cannot be read, the side that parks nothing.
driver_ticket_is_bug() {
  local ls want
  ls=$(driver_gh_read driver_ticket_view "$1" labels '[.labels[]?.name] | join("\n")' 2>/dev/null) || return 0
  want=$(driver_opt labels.bug "bug type:bug" 2>/dev/null)
  printf '%s\n' "$ls" | grep -qxF -f <(printf '%s\n' ${want:-bug type:bug})
}

# THE SKILLS THAT ARE NEVER A TOOL CALL, and therefore can never appear in a
# transcript however faithfully they were followed. `superpowers:using-superpowers`
# is Superpowers' own introduction: it arrives in the system prompt, so an answer
# naming it among its skills is describing something true that the log structurally
# cannot show.
#
# Measured on the 2026-09-28 trial: build task 3 of 6 answered
# ["superpowers:using-superpowers","superpowers:subagent-driven-development",
#  "superpowers:test-driven-development"], the line above it recorded both of the
# declared skills running, and the claim check parked the ticket anyway — 73 minutes
# and 9 unpushed commits lost to which phrasing the model happened to pick. Tasks 1
# and 2 did not name it and passed, which is the definition of a coin flip.
#
# briefs/facts.json already carried this list under `notInvoked` and nothing read it.
driver_never_invoked_skills() {
  local f="$DRIVER_BRIEFS/facts.json"
  [ -f "$f" ] || return 0
  jq -r '(.notInvoked // {}) | keys[]' "$f" 2>/dev/null
}

# Every Skill the transcript shows being invoked, one per line. `claude -p
# --output-format stream-json` emits one JSON object per line; a Skill call is a
# tool_use block named Skill whose input carries the skill's name.
# The log is read a line at a time and a line that is not JSON is dropped: one
# stray warning on stdout otherwise stops the reader there, and every Skill call —
# or the whole answer — after it reads as never having happened.
driver_log_events() { jq -c -R 'fromjson? // empty' "$1" 2>/dev/null; }

# Every shape the CLI has sent the name in: `skill` since 2.0.35, `command` before it,
# `name` from hand-written fixtures; a slash or trailing arguments are not the name.
driver_log_skills() {
  driver_log_events "$1" | jq -r 'select(.type=="assistant")
         | .message.content[]?
         | select(.type=="tool_use" and .name=="Skill")
         | ([.input.skill, .input.name, .input.command] | map(select(type == "string" and length > 0)) | first // empty)
         | sub("^\\s*/"; "") | sub("\\s.*$"; "") | select(length > 0)' 2>/dev/null
}

# driver_log_session <log> <skills, one per line> — what the session itself could do, from
# its init event, as one TSV line: <CLI version> \t <cause>. The cause is "no-init",
# "no-skill-tool", "not-loaded" (none of the skills is in the session's list) or
# "loaded" (it was there and the model did not call it).
driver_log_session() {
  local want; want=$(printf '%s\n' "$2" | grep -v '^$' | jq -R . | jq -sc .)
  driver_log_events "$1" | jq -r -s --argjson want "${want:-[]}" '
    [.[] | select(.type == "system" and .subtype == "init")] | last
    | if . == null then "\t" + "no-init"
      else (.claude_code_version // "") + "\t"
           + (if ((.tools // []) | index("Skill")) == null then "no-skill-tool"
              elif ([(.skills // []), (.slash_commands // [])] | add | map(ltrimstr("/")) as $have
                    | any($want[]; . as $w | $have | index($w) != null)) then "loaded"
              else "not-loaded" end) end' 2>/dev/null
}

# The host's record of every step's skill check, newest last: <epoch> \t <ticket> \t <step>
# \t ok|none \t <CLI version> \t <harness version> \t <cause> \t <skills wanted> \t <the first wanted
# Skill's plugin version, empty when unread>. The coordinator stops this host taking builds when the
# newest few all read none (coordinator-tick.sh).
driver_skill_check_record() { # <ticket> <step> <ok|none> <cli> <cause> <skills wanted>
  local f="${HARNESS_SKILL_CHECKS:-$DRIVER_DIR/skill-checks.tsv}" hv sk pv
  hv=$(jq -r '.version // empty' "$KIT_ROOT/.claude-plugin/plugin.json" 2>/dev/null)
  sk=$(printf '%s' "${6:-}" | tr '\t\n' '  ' | sed 's/ *$//')
  pv=$(bash "$KIT_ROOT/scripts/plugin-ensure.sh" skill-version "${sk%% *}" 2>/dev/null | head -1 | tr -d '\t')
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$3" "$4" "$hv" "$5" "$sk" "$pv" >> "$f" 2>/dev/null || return 0
  # Kept short: only the newest rows are ever read.
  if [ "$(wc -l < "$f" 2>/dev/null | tr -d ' ')" -gt 200 ]; then
    tail -100 "$f" > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f"
  fi
  return 0
}

# The model's final answer.
#
# `structured_output` FIRST. It is the validated tool output the `--json-schema`
# run produces, and it is the only field a Stop hook cannot rewrite. `.result` is
# the fallback, for a run with no contract to bind and for every recorded fixture
# written before this field existed.
#
# A fenced block is still an answer: models fence JSON by habit, and refusing one
# would be refusing the right answer for its packaging.
# The LAST result OBJECT, not the last line: an answer is routinely several lines
# of JSON, and `| tail -1` on the text would have handed back its closing brace.
# _driver_quick_untouched_not_quick <log> <worktree> — 0 when the quick session answered
# not-quick and left the tree as it found it: nothing uncommitted (untracked counts, as
# steps/quick.sh counts it) and no commit past the trunk.
_driver_quick_untouched_not_quick() {
  local log="$1" wt="$2" r trunk=""
  [ "$(driver_log_result "$log" | jq -r '.status? // ""' 2>/dev/null)" = not-quick ] || return 1
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  [ -z "$(git -C "$wt" status --porcelain -- . ':!node_modules' 2>/dev/null)" ] || return 1
  for r in "origin/${INTEGRATION_BRANCH:-develop}" "${INTEGRATION_BRANCH:-develop}"; do
    git -C "$wt" rev-parse --verify -q "$r" >/dev/null 2>&1 && { trunk="$r"; break; }
  done
  [ -n "$trunk" ] || return 1
  [ "$(git -C "$wt" rev-list --count "$trunk..HEAD" 2>/dev/null)" = 0 ]
}

driver_log_result() {
  local so
  so=$(driver_log_events "$1" | jq -r -s '[.[] | select(.type=="result") | .structured_output? // empty] | last // empty' 2>/dev/null)
  if [ -n "$so" ] && [ "$so" != "null" ]; then printf '%s' "$so"; return 0; fi
  driver_log_events "$1" | jq -r -s '[.[] | select(.type=="result")] | last | (.result // "")' 2>/dev/null \
    | sed -e '/^[[:space:]]*```[a-zA-Z]*[[:space:]]*$/d'
}

# driver_log_reviewer <log> [skills, one per line] [file of the change's paths] — WHOSE
# ANSWER A REVIEW SESSION'S IS, as one JSON object: {"how": "own", "answer": {…}} |
# {"how": "session"} | {"how": "unread", "why": …} | {"how": "silent"} | {"how": "none"}. The reading, and why the session's last answer is not the review, is
# driver/reviewer-answer.jq. A transcript that cannot be read answers "session": the
# checks that follow then judge the session's answer as they always did.
driver_log_reviewer() {
  local want out files='[]'
  want=$(printf '%s\n' "${2:-}" | grep -v '^$' | jq -R . | jq -sc .)
  [ ! -s "${3:-}" ] || files=$(grep -v '^$' "$3" | jq -R . | jq -sc .)
  out=$(driver_log_events "$1" | jq -c -s --argjson want "${want:-[]}" --argjson files "${files:-[]}" -f "$DRIVER_HOME/reviewer-answer.jq" 2>/dev/null)
  [ -n "$out" ] || out='{"how":"session","why":"the transcript could not be read for its reviewer"}'
  printf '%s' "$out"
}

# driver_usage_wall <ticket> <step> <log> — 0 when the plan's usage limit stopped
# this step: the reset goes in the hold file the coordinator spawns by, and the
# reason on the record. Asked before anything reads the answer, because a wall reads
# as every other refusal — on 2026-10-18 seven runs parked as "answered in a shape
# the driver cannot read" or "did not run the Skill", and a park is never retried.
driver_usage_wall() {
  local hold epoch why win
  hold=$(swarm_usage_log_reset "$3") || return 1
  epoch=$(printf '%s' "$hold" | cut -f1); why=$(printf '%s' "$hold" | cut -f2-)
  # The window the CLI rejected on, so a newer reading of that window alone can clear the hold.
  win=$(swarm_usage_cli_events "$3" | awk -F'\t' '$2 == "rejected" { w = $4 } END { printf "%s", w }')
  swarm_usage_hold_write "$epoch" "$why (#$1 $2)" "$win" \
    || driver_say "   $2: the usage hold could not be written to ${SWARM_USAGE_HOLD_FILE:-$STATE_DIR/usage-hold}"
  driver_say "✋ $2: stopped by the plan's usage limit — spawning holds until $(swarm_iso "$epoch"): $why"
  driver_state_set "$1" park_note "the $2 step stopped on the plan's usage limit ($why); held until $(swarm_iso "$epoch")"
  return 0
}

# driver_step_model <step> — the model a step asks for; empty is the session's own
# (ANTHROPIC_MODEL). The thinking steps (plan, review, compare) ask for
# DRIVER_THINK_MODEL while it has allowance; the steps that write code take the
# session's. DRIVER_STEP_MODEL_<STEP> (upper case, - as _) sets one step outright.
driver_step_model() {
  local v m f until om
  v="DRIVER_STEP_MODEL_$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"
  if [ -n "${!v+x}" ]; then printf '%s' "${!v}"; return 0; fi
  case "$1" in plan|review|compare) ;; *) return 0 ;; esac
  m="${DRIVER_THINK_MODEL-claude-fable-5-2}"; [ -n "$m" ] || return 0
  f="${DRIVER_MODEL_OUT_FILE:-$STATE_DIR/model-out}"
  if [ -s "$f" ]; then
    IFS=$'\t' read -r until om _ < "$f"
    case "$until" in ''|*[!0-9]*) until=0 ;; esac
    [ "$om" = "$m" ] && [ "$until" -gt "$(swarm_now)" ] && return 0
  fi
  printf '%s' "$m"
}

# driver_model_wall <ticket> <step> <log> — 0 when a step that asked for its own model
# was stopped by a limit: that model is marked out until the reset the log names
# (DRIVER_MODEL_OUT_FILE) and the caller makes the call again on the session's model.
# No spawning hold: if the whole plan is out, the call on the session's model meets the
# wall too, and driver_usage_wall writes the hold then.
driver_model_wall() {
  local m="${_driver_ran_model:-}" hold epoch why
  [ -n "$m" ] || return 1
  hold=$(swarm_usage_log_reset "$3") || return 1
  epoch=$(printf '%s' "$hold" | cut -f1); why=$(printf '%s' "$hold" | cut -f2-)
  printf '%s\t%s\t%s\n' "$epoch" "$m" "$why (#$1 $2)" > "${DRIVER_MODEL_OUT_FILE:-$STATE_DIR/model-out}" || return 1
  driver_say "↻ $2: $m is out of allowance until $(swarm_iso "$epoch") ($why) — the thinking steps run on the session's model until then."
  return 0
}

# driver_ticket_answers <ticket> <out> — the answers a person already gave on the ticket
# ("**The owner answered**" relays, and comments opening "PM answer" or "Cleared:" read
# by scripts/person-words.sh, the rules person-stop.sh clears by), oldest first and
# newest last, as Markdown in <out>; <out> is left empty when there are none. A ticket
# whose comments cannot be read returns 1 with <out> empty: unknown, never "none".
# A PERSON'S WORD WINS: a run that never saw an answer asks the same question again
# (three tickets re-asked an answered question on 2026-10-22).
driver_ticket_answers() { # <ticket> <out>
  local j
  : > "$2"
  j=$(gh_read "the answers on #$1" api --paginate "repos/${ISSUE_SLUG:-$REPO_SLUG}/issues/$1/comments?per_page=100" 2>/dev/null) || return 1
  printf '%s' "$j" | jq -rs "$PERSON_WORDS_JQ"'
    [.[] | if type == "array" then .[] else empty end
     | select((.body // "") | (owner_answered or person_opener))]
    | sort_by(.created_at // "") | .[]
    | "### \(.created_at // "undated")\(if (.html_url // "") != "" then " — " + .html_url else "" end)\n\(.body)\n"' > "$2" 2>/dev/null || { : > "$2"; return 1; }
}

_DRIVER_STEP_PUSH_GUARD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/step-push-guard.sh"

# driver_step_git_shim <shim_dir> <worktree> <real_git> — write the step's git shim
# and stamp the step's start; a push goes through step-push-guard.sh first.
driver_step_git_shim() {
  local dir=$1 wt=$2 real=$3 guard=$_DRIVER_STEP_PUSH_GUARD t ts
  mkdir -p "$dir"
  # Backdated 1s: mtime is whole seconds on some filesystems.
  t=$(( $(date +%s) - 1 ))
  ts=$(date -r "$t" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$t" +%Y%m%d%H%M.%S)
  touch -t "$ts" "$dir/.step-start"
  cat > "$dir/git" <<SHIM
#!/usr/bin/env bash
a=("\$@"); i=0; sub=""
while [ "\$i" -lt "\${#a[@]}" ]; do
  case "\${a[\$i]}" in -C|-c|--git-dir|--work-tree|--namespace) i=\$((i+2)) ;; -*) i=\$((i+1)) ;; *) sub="\${a[\$i]}"; break ;; esac
done
if [ "\$sub" = push ]; then
  bash $(printf '%q' "$guard") $(printf '%q' "$real") $(printf '%q' "$wt") $(printf '%q' "$dir/.step-start") "\$@" || exit \$?
fi
exec $(printf '%q' "$real") "\$@"
SHIM
  chmod +x "$dir/git"
}

# A STEP'S SCRATCH DIRECTORY. Every builder on a machine shares /tmp, and on
# 2026-11-30 one ran /tmp/ed2.py, an edit script another build had left there five
# hours before, inside its own worktree. Each call of driver_ai_step
# gets a directory of its own under the driver's temp dir, handed to the step's session
# as TMPDIR and HARNESS_SCRATCH_DIR and removed when the call returns, whatever it
# returns. hooks/scratch-dir-only.sh refuses a write or a script run in the shared
# temp dirs from a session that carries the variable.
# Under the temp dir, not the worktree (a park stages what it finds there) and not the
# state dir (~/.claude is a protected path to the step's permission mode). The name is
# short on purpose: a socket made under TMPDIR has about 104 bytes of path in all.
_driver_scratch_root() { local r="${TMPDIR:-/tmp}"; printf '%s' "${r%/}"; }
driver_step_scratch_make() { # <ticket> — prints the new directory
  local tk="${1//[!A-Za-z0-9]/_}"
  mktemp -d "$(_driver_scratch_root)/hscratch-${tk:-0}-$$.XXXXXX"
}
# Only a directory this run made: its name carries this run's pid, and it is this user's.
driver_step_scratch_drop() { # <dir>
  local d="${1:-}"
  case "${d##*/}" in hscratch-*-"$$".??????) ;; *) return 0 ;; esac
  [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || return 0
  rm -rf "$d"
}
# driver_step_scratch_sweep [mine] — the scratch directories of runs that are gone (a
# killed run fires no return), or with `mine` this run's own, for build-ticket's exit.
driver_step_scratch_sweep() {
  local d pid
  for d in "$(_driver_scratch_root)"/hscratch-*-*.??????; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || continue
    pid=${d##*-}; pid=${pid%.*}
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    if [ "${1:-}" = mine ]; then [ "$pid" = "$$" ] || continue
    else [ "$pid" != "$$" ] || continue; ! kill -0 "$pid" 2>/dev/null || continue; fi
    rm -rf "$d"
  done
  return 0
}

driver_ai_step() { # <ticket> <step> [--as <slot>] [--continue <log> --next <message-file>] [context-file…]
  local _driver_step_scratch rc=0
  driver_step_scratch_sweep
  _driver_step_scratch=$(driver_step_scratch_make "${DRIVER_TICKET:-${1:-}}" 2>/dev/null) \
    || { _driver_step_scratch=""; driver_say "⚠ ${2:-step}: no scratch directory could be made under $(_driver_scratch_root), so this step runs on the shared temp dir"; }
  _driver_ai_step "$@" || rc=$?
  driver_step_scratch_drop "$_driver_step_scratch"
  return "$rc"
}

_driver_ai_step() { # driver_ai_step's arguments; _driver_step_scratch is the caller's
  local t="${1:?driver_ai_step: need a ticket}" step="${2:?driver_ai_step: need a step}"; shift 2
  local slot="$step" cont_log="" cont_msg=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --as) slot="${2:?--as needs a name}"; shift 2 ;;
      --continue) cont_log="${2:-}"; shift 2 ;;
      --next) cont_msg="${2:-}"; shift 2 ;;
      *) break ;;
    esac
  done
  local d brief log ans prompt schema_for_model wt unfilled
  local skill_want skill_saw want claimed result why
  d=$(driver_state_dir "$t"); mkdir -p "$d/steps"
  brief="$DRIVER_BRIEFS/$step.md"
  log="$d/steps/$slot.log"; ans="$d/steps/$slot.json"

  if [ ! -f "$brief" ]; then
    driver_say "✋ $step: no brief at $brief — the briefs are a separate deliverable and this step cannot run without one."
    return "$DRIVER_E_NO_BRIEF"
  fi

  # 0. the brief, filled in. The step gathers its own facts before calling; the
  # common ones are gathered here so no step can forget them.
  driver_facts_common "$t" "$slot" "$step"
  prompt="$d/steps/$slot.prompt"
  unfilled=$(driver_substitute "$brief" "$(driver_fact_dir "$t" "$slot")" "$prompt") || {
    driver_say "✋ $step: the brief still carries unfilled placeholders — $unfilled. A placeholder with no value reaches the model as text, which is how two different tickets got the same prompt."
    driver_state_set "$t" park_note "the $step brief was sent with nothing in $unfilled — briefs/facts.json declares them and the driver had no value"
    return "$DRIVER_E_REFUSED"
  }
  local c; for c in "$@"; do [ -f "$c" ] && { printf '\n---\n'; cat "$c"; } >> "$prompt"; done
  # What follows the brief is kept as a file of its own ($prompt.tail): a message sent
  # into a session that goes on (--next) is followed by the same, since a run's brief or a
  # person's answer can arrive between two tasks.
  local tail="$prompt.tail"; : > "$tail"
  # THE RUN'S BRIEF, when a caller handed one (an owner's answer, a resume after a
  # cut). Every step is given it verbatim, because a step that never saw it builds as
  # if it had never been sent.
  local rb; rb=$(driver_state_get "$t" run_brief)
  if [ -n "$rb" ] && [ -s "$rb" ]; then
    { printf '\n---\nA brief came with this run, from whoever started it. %s Read it before anything else, and act on it where it bears on this step:\n\n' "$DRIVER_BRIEF_PREFACE"; cat "$rb"; } >> "$tail"
  fi
  # THE ANSWERS ALREADY GIVEN, to every step: binding, newest last.
  local answers="$d/steps/$slot.answers.md"
  driver_ticket_answers "$t" "$answers" \
    || driver_say "⚠ $step: the ticket's comments could not be read, so a person's answers on it are not in this brief"
  if [ -s "$answers" ]; then
    { printf '\n---\n## Answers already given on this ticket — BINDING\n\nA person answered these questions on the ticket, oldest first, newest last; where two disagree the newest wins. Build on them. Never ask a question one of them answers.\n\n'; cat "$answers"; } >> "$tail"
  fi
  # The brief's sign-off lines are the off case; merge first replaces them for every step.
  if driver_merge_first; then printf '\n---\n%s\n' "$DRIVER_MERGE_FIRST_SIGNOFF" >> "$tail"; fi
  cat "$tail" >> "$prompt"
  # THE REVIEW JUDGES THE DIFF AGAINST WHAT WAS ASKED, in its own session before the PR opens.
  [ "$step" != review ] || _driver_review_asked "$t" "$slot" >> "$prompt"
  if [ "$step" = plan ] && ! driver_ticket_is_bug "$t"; then
    printf '\n---\nThis ticket carries no bug label: do not run superpowers:systematic-debugging.\n' >> "$prompt"
  fi

  # The contract, relaxed, so the model is BOUND to the answer's shape rather than
  # asked for it in prose. Derived from the contract by prompt-schema.jq — never a
  # second schema kept beside it.
  schema_for_model=""
  if [ -f "$DRIVER_SCHEMAS/$step.json" ] && [ -f "$DRIVER_HOME/prompt-schema.jq" ]; then
    schema_for_model="$d/steps/$slot.schema.json"
    jq -f "$DRIVER_HOME/prompt-schema.jq" "$DRIVER_SCHEMAS/$step.json" > "$schema_for_model" 2>/dev/null \
      || schema_for_model=""
    [ -s "${schema_for_model:-/nonexistent}" ] || schema_for_model=""
  fi

  # IN THE TICKET'S WORKTREE. With no cd the build agent edits the shared checkout
  # on whatever branch a peer left checked out, and the plan agent reads that tree
  # instead of the one the ticket was cut into.
  wt=$(driver_state_get "$t" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || { wt="$MAIN_REPO"; driver_say "   $step: no worktree on the record, running in $MAIN_REPO"; }

  # THE PROMPT GOES ON STDIN, NOT IN ARGV. `-p "$(cat …)"` puts the whole prompt in
  # the argument list, and that list has a ceiling: measured on this machine ARG_MAX
  # is 1,048,576 bytes and a 1.5 MB prompt comes back as `Argument list too long`
  # with no transcript — which the driver then reports as "the agent produced no
  # answer" under exit 22, "the answer did not meet its contract". Both name the
  # wrong thing, and every retry hits it again. Before the briefs were substituted
  # the prompt was a few KB and this could not happen; now it carries the ticket,
  # this project's facts and the review step's whole diff, so it can.
  # A step carries only what the work inside it uses. Every tool schema and every
  # connector is re-read on every turn of every step, so each one a step never calls
  # is paid for once per turn; measured 2026-09-30, a bare step started at 70k tokens
  # of which ~6.5k were connectors and tools no step uses.
  # And the rest of the fixed load: only the tools this step uses, and the project's
  # instruction files named rather than preloaded (#11172). One builder for every
  # model call the driver makes, reviewers included.
  driver_lean_args "$wt" "$step"
  local lean=("${DRIVER_LEAN_ARGS[@]}")

  # THE DRIVER ALONE PUSHES, READIES AND ARMS. A brief written for the prose flow says
  # "push, keep auto-merge armed, hand off", and a step has Bash: a push from inside a
  # step lands through auto-merge before self-check, review and ship have run. Two
  # guards, and only the second is the guarantee:
  #   - git and gh on the step's PATH refuse push (bar temp-to-temp, step-push-guard.sh),
  #     pr ready, pr merge and pr create;
  #   - origin's head for the branch is read before and after the step, and a step
  #     it moved under refuses, whatever path it used to get there.
  # One shim per slot: the review's voters write theirs at the same moment.
  local shim="$d/steps/.driver-shim" real_git real_gh pbranch before="" after="" brc=1 arc=1
  [ "$slot" = "$step" ] || shim="$shim-$slot"
  real_git=$(command -v git); real_gh=$(command -v gh 2>/dev/null || true)
  mkdir -p "$shim"
  driver_step_git_shim "$shim" "$wt" "$real_git"
  # And no step writes the repo's settings: a build added a required check to the
  # live develop ruleset with `gh api` from inside a step (2026-10-20).
  local rsw="$KIT_ROOT/hooks/lib/repo-settings-write.sh"
  # Built outside the heredoc: inside \${x:+…} the quotes are removed, and the shim ran
  # `exec gh $@` — every argument with a space in it split (a -q filter, a --body).
  # Through gh_call: a step's own gh calls spend the token every machine shares, and
  # outside the wrapper they were neither counted nor held when the allowance ran low.
  # The wait is short here: a step's shell command has a time limit of its own.
  local gh_exec='echo "gh: not installed" >&2; exit 127'
  if [ -n "$real_gh" ]; then
    gh_exec="exec $(printf '%q' "$real_gh") \"\$@\""
    if [ -f "$KIT_ROOT/scripts/gh-batch.sh" ]; then
      gh_exec="if . $(printf '%q' "$KIT_ROOT/scripts/gh-batch.sh") 2>/dev/null; then
  export SWARM_GH=$(printf '%q' "$real_gh") GH_BACKOFF_FILE=$(printf '%q' "$(gh_backoff_file)") GH_CALLER=builder-step
  GH_BUDGET_WAIT_MAX_SEC=\"\${GH_BUDGET_WAIT_MAX_SEC_STEP:-60}\"; unset GH_ESSENTIAL
  gh_call \"\$@\"; exit \$?
fi
$gh_exec"
    fi
  fi
  cat > "$shim/gh" <<SHIM
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in "pr ready"|"pr merge"|"pr create")
  echo "gh \$1 \$2 refused inside a driver step: the driver alone readies, arms and opens pull requests (\${HARNESS_DRIVER_RUN:-})" >&2; exit 1 ;;
esac
if [ -f "$rsw" ] && bash "$rsw" gh "\$@"; then
  . "$rsw"; echo "gh \$* refused inside a driver step: \$REPO_SETTINGS_WRITE_REASON (\${HARNESS_DRIVER_RUN:-})" >&2; exit 1
fi
$gh_exec
SHIM
  chmod +x "$shim/git" "$shim/gh"
  pbranch=$(driver_state_get "$t" branch)
  if [ -n "$pbranch" ] && git -C "$wt" remote get-url origin >/dev/null 2>&1; then
    before=$(driver_remote_branch "$wt" "$pbranch"); brc=$?
  fi

  local crc=0
  # --continue <log> --next <message>: the session that log ended in is resumed and sent
  # the message, never the whole brief again: it already holds what it read. <log> may be
  # this slot's own (a task sent back into its session). What the judge reads off a
  # transcript besides the answer is the session's Skill calls, and those were made in an
  # earlier call: they are carried into this call's log, a line each, never the earlier
  # transcript whole (a megabyte a task, each log holding all the ones before it).
  # A resume that left no answer, whatever the cause, is a fresh call on the whole brief
  # with the usual retries: never a lost task.
  local csid_prev=""
  [ -z "$cont_log" ] || [ ! -s "$cont_log" ] || [ ! -s "$cont_msg" ] \
    || csid_prev=$(driver_log_events "$cont_log" | jq -r 'select(.session_id? != null) | .session_id' 2>/dev/null | tail -1)
  if [ -n "$csid_prev" ]; then
    driver_log_events "$cont_log" | jq -c 'select(.type == "assistant")
        | select(any(.message.content[]?; .type == "tool_use" and .name == "Skill"))
        | {type, session_id, message: {content: [.message.content[] | select(.type == "tool_use" and .name == "Skill")]}}' \
      > "$log.carry" 2>/dev/null || : > "$log.carry"
    cat "$cont_msg" "$tail" > "$prompt.cont"
    _driver_ai_run "$prompt.cont" "$log.cont" "$csid_prev"
    driver_record_usage "$t" "$slot" "$log.cont" "$prompt.cont"
    if driver_model_wall "$t" "$step" "$log.cont"; then
      _driver_ai_run "$prompt.cont" "$log.cont" "$csid_prev"
      driver_record_usage "$t" "$slot" "$log.cont" "$prompt.cont"
    fi
    if driver_usage_wall "$t" "$step" "$log.cont" || driver_auth_lost "$t" "$step" "$log.cont"; then
      cat "$log.carry" "$log.cont" > "$log.joined" 2>/dev/null && mv -f "$log.joined" "$log"; rm -f "$log.carry"
      return "$DRIVER_E_USAGE"
    fi
    if [ -n "$(driver_log_events "$log.cont" | jq -c 'select(.type == "result" and .is_error != true)' 2>/dev/null | head -1)" ]; then
      cat "$log.carry" "$log.cont" > "$log.joined" && mv -f "$log.joined" "$log"
    else
      driver_say "   $step: the session before could not be resumed — a fresh one, given the whole brief"
      csid_prev=""
    fi
    rm -f "$log.carry"
  fi
  [ -n "$csid_prev" ] || _driver_ai_call "$prompt" "$log" || return $?

  # ONE RE-ASK, WITH THE REASON, BEFORE A PARK. An answer the driver cannot read
  # parked the ticket outright, and the run's work with it (#13249, 2026-10-17); the
  # same session is asked once more, told exactly what was wrong. Bounded at one: a
  # second unreadable answer parks as before.
  local jrc=0 reask_why="" first_log="$log.first" note_was
  note_was=$(driver_state_get "$t" park_note)
  _driver_ai_judge || jrc=$?
  if [ "$jrc" -eq "$DRIVER_E_SCHEMA" ] && [ -n "$reask_why" ] && [ "${DRIVER_SCHEMA_REASKS:-1}" -gt 0 ]; then
    local reask="$d/steps/$slot.reask.prompt" sid
    sid=$(driver_log_events "$log" | jq -r 'select(.session_id? != null) | .session_id' 2>/dev/null | tail -1)
    [ -z "$sid" ] || : > "$reask"
    [ -n "$sid" ] || cp "$prompt" "$reask"
    printf '\n---\nYour answer could not be read by the driver: %s\nAnswer again: JSON only, valid against schemas/%s.json. The Return section lists every field it allows and when each one is required. Keep the work you have done; change only the shape of the answer.\n' \
      "$reask_why" "$step" >> "$reask"
    driver_say "↩ $step: the answer could not be read — asking once more with the reason: $(printf '%s' "$reask_why" | cut -c1-200)"
    [ ! -f "$ans" ] || cp "$ans" "$d/steps/$slot.first.json"
    cp "$log" "$first_log"
    crc=0; _driver_ai_call "$reask" "$log.reask" "$sid" || crc=$?
    [ "$crc" -eq 0 ] || { cat "$log.reask" >> "$log"; return "$crc"; }
    # Both transcripts, in order: the skills ran in the first, the answer is the last result.
    cat "$log.reask" >> "$log"
    jrc=0; _driver_ai_judge || jrc=$?
    # A re-ask that was read leaves no note behind for a later refusal to be mistaken for,
    # and nor does one that asked a question: the stale "not JSON" note outranks the
    # question at the park, which is how an API error reached the owner as his question.
    [ "$jrc" -ne 0 ] && [ "$jrc" -ne "$DRIVER_E_QUESTION" ] || driver_state_set "$t" park_note "$note_was"
  fi
  # A QUESTION THE TICKET ALREADY ANSWERS IS NOT A PARK: asked once more, pointed at the
  # answers. Asked again after that, it is a question none of them answers, and parks.
  if [ "$jrc" -eq "$DRIVER_E_QUESTION" ] && [ -s "$answers" ] && [ "${DRIVER_ANSWER_REASKS:-1}" -gt 0 ]; then
    local q1 areask="$d/steps/$slot.answered.prompt" asid
    q1=$(jq -r '(.question // .park // "")' "$ans" 2>/dev/null)
    asid=$(driver_log_events "$log" | jq -r 'select(.session_id? != null) | .session_id' 2>/dev/null | tail -1)
    if [ -n "$asid" ]; then : > "$areask"; else cp "$prompt" "$areask"; fi
    { printf '\n---\nYou asked: %s\n\nThe ticket already carries a person'"'"'s answers, and they are BINDING (newest last):\n\n' "$q1"; cat "$answers"
      printf '\nIf one of them answers your question, act on it and give the step'"'"'s answer — do not ask it again. Ask only if none of them answers it, and then say in the question why none does.\n'; } >> "$areask"
    driver_say "↩ $step: it asked a question the ticket may already answer — asking once more, pointed at the answers: $(printf '%s' "$q1" | cut -c1-160)"
    [ ! -f "$ans" ] || cp "$ans" "$d/steps/$slot.asked.json"
    crc=0; _driver_ai_call "$areask" "$log.answered" "$asid" || crc=$?
    cat "$log.answered" >> "$log" 2>/dev/null
    [ "$crc" -eq 0 ] || return "$crc"
    jrc=0; _driver_ai_judge || jrc=$?
  fi
  # A QUESTION ABOUT THE DESIGN CRITIC WHILE IT IS OFF has one answer: carry on without
  # it. Asked once more, told so; asked again, the owner channel refuses it (exit 5).
  if [ "$jrc" -eq "$DRIVER_E_QUESTION" ] && release_critic_paused "$(driver_critic_labels "$t")" \
     && grep -qi 'critic' <<<"$(jq -r '(.question // .park // "") | tostring' "$ans" 2>/dev/null)"; then
    local cq creask="$d/steps/$slot.critic-off.prompt" csid
    cq=$(jq -r '(.question // .park // "") | tostring' "$ans" 2>/dev/null)
    csid=$(driver_log_events "$log" | jq -r 'select(.session_id? != null) | .session_id' 2>/dev/null | tail -1)
    if [ -n "$csid" ]; then : > "$creask"; else cp "$prompt" "$creask"; fi
    printf '\n---\nYou asked: %s\n\nThe %s (release.nonBlockingChecks). Its verdicts and findings, on the pull request or the ticket and whether or not the screens are signed off, are not a task, a blocker or a question of this step: do not fix, defer or ask about them, and never run the design critic. Give the step'"'"'s answer without them.\n' \
      "$cq" "$RELEASE_CRITIC_OFF" >> "$creask"
    driver_say "↩ $step: $RELEASE_CRITIC_OFF — it asked about the critic; asking once more, told to carry on without it: $(printf '%s' "$cq" | cut -c1-160)"
    [ ! -f "$ans" ] || cp "$ans" "$d/steps/$slot.critic-asked.json"
    crc=0; _driver_ai_call "$creask" "$log.critic-off" "$csid" || crc=$?
    cat "$log.critic-off" >> "$log" 2>/dev/null
    [ "$crc" -eq 0 ] || return "$crc"
    jrc=0; _driver_ai_judge || jrc=$?
  fi
  # MERGE FIRST: a question a standing rule answers "carry on" to (standard-answer.sh) is
  # asked once more with that answer. A wait (a, b) is build-ticket's to act on.
  if [ "$jrc" -eq "$DRIVER_E_QUESTION" ]; then
    local sq sreask="$d/steps/$slot.standard.prompt" ssid
    sq=$(jq -r '(.question // .park // "") | tostring' "$ans" 2>/dev/null)
    local sk; sk=$(jq -r '.questionKind // "" | strings' "$ans" 2>/dev/null)
    if driver_standard_answer "$t" "$step" "$sq" "$sk" && { [ "$SA_ACTION" = carry ] || _driver_sa_commit "$t" "$step"; }; then
      driver_standard_answer_note "$t" "$step" "$sq"
      ssid=$(driver_log_events "$log" | jq -r 'select(.session_id? != null) | .session_id' 2>/dev/null | tail -1)
      if [ -n "$ssid" ]; then : > "$sreask"; else cp "$prompt" "$sreask"; fi
      printf '\n---\nYou asked: %s\n\nUntil the release a standing rule answers it (standard answer (%s), release.mergeFirst): %s\nAct on that and give the step'"'"'s answer. Do not ask it again.\n' \
        "$sq" "$SA_CLASS" "$SA_ANSWER" >> "$sreask"
      [ ! -f "$ans" ] || cp "$ans" "$d/steps/$slot.standard-asked.json"
      crc=0; _driver_ai_call "$sreask" "$log.standard" "$ssid" || crc=$?
      cat "$log.standard" >> "$log" 2>/dev/null
      [ "$crc" -eq 0 ] || return "$crc"
      jrc=0; _driver_ai_judge || jrc=$?
    fi
  fi
  return "$jrc"
}

# _driver_sa_commit <ticket> <step> — standard answer (j): a change the step left uncommitted is
# committed by the driver, and the step is asked once more from it. 0 when it committed; 1 (the
# question stands) when it is not that answer, there is nothing to commit, or the commit failed.
_driver_sa_commit() {
  local t="$1" step="$2" wt sha
  [ "$SA_ACTION" = commit-carry ] || return 1
  wt=$(driver_state_get "$t" worktree); [ -n "$wt" ] && [ -d "$wt" ] || return 1
  [ -n "$(git -C "$wt" status --porcelain -- . ':!node_modules' 2>/dev/null)" ] || { driver_say "   standard answer: (j) reads as an uncommitted change, and $wt has none — it asks"; return 1; }
  # (g) on a commit hook's base-red: committed past those checks only, on the tree they were proved on.
  if [ -n "${SA_HOOK_SKIP:-}" ]; then
    driver_hook_commit "$wt" "$SA_HOOK_SKIP" "$HOOK_BR_TREE" "$HOOK_BR_HEAD" \
      "fix(#$t): the $step step's change, committed by the driver past base-red ${SA_HOOK_SKIP//,/, } (standard answer (g))" \
      || { driver_say "   standard answer: (g) the driver could not commit past ${SA_HOOK_SKIP//,/, } — $DRIVER_HOOK_COMMIT_WHY — it asks"; return 1; }
    sha=$(git -C "$wt" rev-parse --short HEAD 2>/dev/null)
    driver_say "   standard answer: (g) committed the $step step's change at $sha, past base-red ${SA_HOOK_SKIP//,/, } only; every other hook check ran"
    SA_ANSWER="$SA_ANSWER The driver committed your change at $sha past ${SA_HOOK_SKIP//,/, } only; carry on from it."
    return 0
  fi
  git -C "$wt" add -A -- . ':!node_modules' >/dev/null 2>&1 \
    && git -C "$wt" commit -q -m "fix(#$t): the $step step's change, committed by the driver (standard answer (j))" >/dev/null 2>&1 \
    || { driver_say "   standard answer: (j) the driver could not commit the change in $wt — it asks"; return 1; }
  sha=$(git -C "$wt" rev-parse --short HEAD 2>/dev/null)
  driver_say "   standard answer: (j) committed the $step step's change at $sha"
  SA_ANSWER="$SA_ANSWER It is commit $sha."
  return 0
}

# driver_api_error <log> — 0, printing what failed, when the call never answered at the
# API (swarm_api_error_log). Read before the answer, because read as an answer it is
# "not JSON", and that parked #13642 for the owner over a false safeguards flag.
driver_api_error() { swarm_api_error_log "$1"; }

# driver_api_refusal <log> — 0, printing the status, code and the CLI's words, when the API
# refused the session and the model never ran (swarm_api_refusal_log). Read before the
# skill check: a session that never ran called no Skill, and that is not a skipped Skill.
driver_api_refusal() { swarm_api_refusal_log "$1"; }

# driver_auth_lost <ticket> <step> <log> — 0 when this host's Claude login is gone
# (swarm_api_auth_log): the host's, never the ticket's, so it is not retried or waited for.
# The auth hold is written for the coordinator and the reason goes on the record; the
# caller returns DRIVER_E_USAGE, so the ticket requeues with its claim released.
driver_auth_lost() {
  local err
  err=$(swarm_api_auth_log "$3") || return 1
  swarm_auth_hold_write "$err (#$1 $2)" \
    || driver_say "   $2: the auth hold could not be written to ${SWARM_AUTH_HOLD_FILE:-$STATE_DIR/auth-hold}"
  driver_say "✋ $2: this host's Claude login is gone — $err. The host's, not the ticket's: $(swarm_host) is held for auth until someone logs in again."
  driver_state_set "$1" park_note "the $2 step could not run: the Claude login on $(swarm_host) is gone ($err); the host is held for auth until someone logs in again"
  return 0
}

# _driver_api_refusal_wait <prompt> <log> [session-id] — a refused session is a wait: the
# call is made again DRIVER_API_REFUSAL_TRIES (4) times, after 1, 3, 5 and 7 times
# DRIVER_API_REFUSAL_BASE_SEC (60). 0 once a call ran. Still refused: a 401 or 403 is the
# account's, so it goes in the usage hold file for DRIVER_API_REFUSAL_HOLD_SEC (3600) and
# the ticket requeues; any other status is a machine fault. Never the skill check's.
_driver_api_refusal_wait() {
  local in="$1" out="$2" sid="${3:-}" why err n=0 wait until
  local tries="${DRIVER_API_REFUSAL_TRIES:-4}" base="${DRIVER_API_REFUSAL_BASE_SEC:-60}" hold="${DRIVER_API_REFUSAL_HOLD_SEC:-3600}"
  why=$(driver_api_refusal "$out") || return 0
  driver_auth_lost "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
  case "$tries" in ''|*[!0-9]*) tries=4 ;; esac
  case "$base" in ''|*[!0-9]*) base=60 ;; esac
  case "$hold" in ''|0|*[!0-9]*) hold=3600 ;; esac
  cp "$out" "$out.refused" 2>/dev/null
  while [ "$n" -lt "$tries" ]; do
    wait=$(( base * (2 * n + 1) )); n=$((n+1))
    driver_say "↻ $step: the session could not run — the API refused it: $why. Try $n of $tries in ${wait}s."
    ${DRIVER_API_REFUSAL_WAIT_CMD:-sleep} "$wait"
    _driver_ai_run "$in" "$out" "$sid"
    driver_record_usage "$t" "$slot" "$out" "$in"
    driver_usage_wall "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
    driver_auth_lost "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
    if ! why=$(driver_api_refusal "$out"); then
      if err=$(driver_api_error "$out"); then
        driver_say "✋ $step: the API took the session on try $n and the call then failed — $err. A machine fault, not a question."
        driver_state_set "$t" machine_fault "the $step model call failed at the API on try $n: $err"
        driver_state_set "$t" park_note "machine fault, nothing to answer: the $step model call failed at the API ($err). The next run tries again."
        return "$DRIVER_E_MACHINE"
      fi
      driver_say "▶ $step: the API took the session on try $n — carrying on"
      return 0
    fi
  done
  case "${why%%[ :]*}" in
    401|403)
      until=$(( $(swarm_now) + hold ))
      swarm_usage_hold_write "$until" "the API refused the session: $why (#$t $step)" \
        || driver_say "   $step: the hold could not be written to ${SWARM_USAGE_HOLD_FILE:-$STATE_DIR/usage-hold}"
      driver_say "✋ $step: the session could not run — the API refused it $((tries + 1)) times: $why. The account's, not this ticket's: spawning holds until $(swarm_iso "$until"), re-checked on the usage hold's timer."
      driver_state_set "$t" park_note "the API refused the $step session: $why; held until $(swarm_iso "$until")"
      return "$DRIVER_E_USAGE" ;;
  esac
  driver_say "✋ $step: the session could not run — the API refused it $((tries + 1)) times: $why. A machine fault, not a question."
  driver_state_set "$t" machine_fault "the API refused the $step session $((tries + 1)) times: $why"
  driver_state_set "$t" park_note "machine fault, nothing to answer: the API refused the $step session: $why. The next run tries again."
  return "$DRIVER_E_MACHINE"
}

# driver_question_silent_agent <question> — 0 when a step's "question" is that a subagent
# it started had not reported: still running, timed out, or returned nothing. That has
# one answer (run it again), so it is the machine's, never a person's question.
driver_question_silent_agent() {
  grep -Eq <<<"$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" \
    "(sub-?agent|reviewer|review agent|agent)[^.?!]*((had|has|have|did|was|is)( not|n't)( yet)? (report|return|finish|complet|answer|respond|come back)|still running|timed? ?out|never (report|return|finish|answer))|(timed? ?out|still running)[^.?!]*(sub-?agent|reviewer)"
}

# _driver_ai_call <prompt> <log> [session-id] — one model call, its spend, the usage
# wall and a lost login (driver_auth_lost), from driver_ai_step's locals. A call that failed at the API is made ONCE more
# after DRIVER_API_RETRY_SEC; failing again it is a machine fault, never a question.
# No step chunks its diff, so a safeguards flag is retried whole. A session the API
# refused outright is waited for instead (_driver_api_refusal_wait).
_driver_ai_call() {
  local in="$1" out="$2" sid="${3:-}" err
  _driver_ai_run "$in" "$out" "$sid"
  driver_record_usage "$t" "$slot" "$out" "$in"
  if driver_model_wall "$t" "$step" "$out"; then
    cp "$out" "$out.modelwall" 2>/dev/null
    _driver_ai_run "$in" "$out" "$sid"
    driver_record_usage "$t" "$slot" "$out" "$in"
  fi
  driver_usage_wall "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
  driver_auth_lost "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
  err=$(driver_api_error "$out") || { _driver_api_refusal_wait "$in" "$out" "$sid"; return $?; }
  driver_say "↻ $step: the model call failed at the API — $err. Trying once more in ${DRIVER_API_RETRY_SEC:-30}s."
  cp "$out" "$out.apierr" 2>/dev/null
  sleep "${DRIVER_API_RETRY_SEC:-30}"
  _driver_ai_run "$in" "$out" "$sid"
  driver_record_usage "$t" "$slot" "$out" "$in"
  driver_usage_wall "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
  driver_auth_lost "$t" "$step" "$out" && return "$DRIVER_E_USAGE"
  err=$(driver_api_error "$out") || { _driver_api_refusal_wait "$in" "$out" "$sid"; return $?; }
  driver_say "✋ $step: the model call failed at the API twice — $err. A machine fault, not a question."
  driver_state_set "$t" park_note "machine fault, nothing to answer: the $step model call failed at the API twice ($err). The next run tries again."
  return "$DRIVER_E_MACHINE"
}

# _driver_ai_run <prompt> <log> [session-id] — one model call in the ticket's
# worktree, from driver_ai_step's locals. With a session id it resumes that session.
_driver_ai_run() {
  local in="$1" out="$2" sid="${3:-}"
  local resume=() dbw=() mf=()
  [ -z "$sid" ] || resume=(--resume "$sid")
  _driver_ran_model=$(driver_step_model "$step")
  [ -z "$_driver_ran_model" ] || mf=(--model "$_driver_ran_model")
  # The effort the launch names: no longer the logged-in operator's own setting.
  local effort; effort=$(driver_step_effort "$step" "$_driver_ran_model")
  [ -z "$effort" ] || mf+=(--effort "$effort")
  # The steps that run the project's tests get the throwaway database the proof gets.
  case "$step" in build|fix) dbw=(driver_with_test_db --soft "$out.db" "$wt") ;; esac
  rm -f "$out.db"
  # The model can change the ticket: every read from here on goes to GitHub.
  driver_ticket_snap_drop "${DRIVER_TICKET:-$t}"
  # A screen's build and fix steps get the tree's dev server, which the driver starts in a
  # process group of its own and stops when the step ends (scripts/builder-dev.sh): the
  # step never starts or kills one, so it cannot reach a peer's. Only in the ticket's own
  # tree: a run with none runs in the shared checkout, and a server there is everyone's.
  local devurl=""
  case "$step" in
    build|fix)
      # The tier as driver_tier_of reads it (tier.sh): screen when none was decided.
      local tier; tier=$(driver_state_get "$t" tier 2>/dev/null)
      if [ "${tier:-screen}" = screen ] && [ -n "$(driver_state_get "$t" worktree)" ] && [ ! "$wt" -ef "$MAIN_REPO" ]; then
        devurl=$(driver_dev_start "$wt") || devurl=""
      fi ;;
  esac
  # The step is told, in the prompt it reads, only when a server runs: a brief line would
  # cost every step's word budget for something most never have.
  if [ -n "$devurl" ]; then
    { cat "$in"; printf '\n\nThe app is already running at %s (also $HARNESS_DEV_URL): this tree'"'"'s dev server, started by the driver for this step and stopped when it ends. Never start, restart or kill a server yourself.\n' "$devurl"; } > "$in.dev"
    in="$in.dev"
  fi
  (
    cd "$wt" || exit 1
    export PATH="$shim:$PATH"
    [ -z "$devurl" ] || export HARNESS_DEV_URL="$devurl"
    # The Stop hook stands down for a driver step: the sign-off banner is an
    # instruction to a person's terminal, and here it rewrites a machine's answer.
    export HARNESS_DRIVER_RUN="${DRIVER_TICKET:-$t}:$step"
    # The launch carried the standing rules whole: the SessionStart hook stands down.
    [ "${DRIVER_RULES_IN_LAUNCH:-0}" != 1 ] || export HARNESS_RULES_IN_LAUNCH=1
    # The config this run reads, for hooks/whole-set-once.sh: the gate commands a writing
    # session may not run are the ones the driver will run, not the tree's own copy.
    [ -z "${HARNESS_CFG:-}" ] || [ ! -f "$HARNESS_CFG" ] || export HARNESS_STEP_CFG="$HARNESS_CFG"
    # The step's own scratch directory (driver_ai_step); hooks/scratch-dir-only.sh reads it.
    local sdir=()
    if [ -n "${_driver_step_scratch:-}" ] && [ -d "$_driver_step_scratch" ]; then
      export TMPDIR="$_driver_step_scratch" HARNESS_SCRATCH_DIR="$_driver_step_scratch"
      sdir=(--add-dir "$_driver_step_scratch")
    fi
    if [ -n "$schema_for_model" ]; then
      ${dbw[@]+"${dbw[@]}"} "$DRIVER_CLAUDE" -p ${resume[@]+"${resume[@]}"} ${mf[@]+"${mf[@]}"} \
        --output-format stream-json --verbose --name "$step" \
        --permission-mode "$DRIVER_PERMISSION_MODE" "${lean[@]}" \
        --add-dir "$wt" ${sdir[@]+"${sdir[@]}"} --json-schema "$(cat "$schema_for_model")" \
        < "$in" > "$out" 2>"$out.err"
    else
      ${dbw[@]+"${dbw[@]}"} "$DRIVER_CLAUDE" -p ${resume[@]+"${resume[@]}"} ${mf[@]+"${mf[@]}"} \
        --output-format stream-json --verbose --name "$step" \
        --permission-mode "$DRIVER_PERMISSION_MODE" "${lean[@]}" \
        --add-dir "$wt" ${sdir[@]+"${sdir[@]}"} < "$in" > "$out" 2>"$out.err"
    fi
  ) || true
  [ -z "$devurl" ] || driver_dev_stop "$wt" >/dev/null 2>&1
  [ ! -s "$out.db" ] || driver_say "   $step: ran with no test database — $(cat "$out.db")"
}

# _driver_ai_judge — the checks on the transcript in $log, from driver_ai_step's
# locals. Sets reask_why when the only fault is the answer's shape.
# _driver_fix_nothing_owed <ticket> <pr> <plan.json> — a fix round whose plan owes nothing:
# the PR head's failed runs are re-run once (CI is the gate) and the round ends with
# DRIVER_E_NOOP. The same head a second time asks the PM, never loops.
_driver_fix_nothing_owed() {
  local t="$1" pr="$2" ans="$3" why sha ids id n=0
  why=$(jq -r '[.outside[]? | (.note // .item // .why // empty) | strings] | first // "the red is not this branch'"'"'s"' "$ans" 2>/dev/null | tr '\n' ' ' | cut -c1-200)
  sha=$(swarm_gh pr view "$pr" --repo "$REPO_SLUG" --json headRefOid -q .headRefOid 2>/dev/null)
  if [ -n "$sha" ] && [ "$(driver_state_get "$t" fix_rerun_sha)" = "$sha" ]; then
    driver_say "✋ plan: a fix round of PR #$pr owes nothing again on ${sha:0:7}, whose failed checks were already re-run once — asking the PM"
    driver_state_set "$t" park_cause pm
    driver_state_set "$t" park_note "A fix round of PR #$pr found nothing of the branch's to change, twice on head ${sha:0:7}, and its failed checks were already re-run once: $why. Is the red this change's after all, or should the PR wait for its base?"
    return "$DRIVER_E_QUESTION"
  fi
  # An unread list re-runs nothing and keeps no head, so the next round may still re-run.
  if [ -n "$sha" ] && ids=$(swarm_gh api "repos/$REPO_SLUG/actions/runs?head_sha=$sha&status=failure" -q '.workflow_runs[].id' 2>/dev/null); then
    for id in $ids; do
      case "$id" in ''|*[!0-9]*) continue ;; esac
      swarm_gh run rerun "$id" --failed --repo "$REPO_SLUG" >/dev/null 2>&1 && n=$((n+1))
    done
    driver_state_set "$t" fix_rerun_sha "$sha"
  fi
  driver_say "✓ plan: a fix round of PR #$pr with nothing of the branch's to change ($why) — $n failed run(s) re-run on ${sha:0:7}; CI is the gate"
  driver_state_set "$t" noop_note "had nothing of its branch's to change in this fix round of PR #$pr ($why); $n failed run(s) re-run"
  return "$DRIVER_E_NOOP"
}

# driver_remote_branch <wt> <branch> — origin's line for the branch (`<sha>\trefs/heads/…`,
# empty when the branch is not there), read up to DRIVER_LS_REMOTE_TRIES times
# (default 3) DRIVER_LS_REMOTE_GAP seconds apart (default 2). Returns the last read's code.
# One failed read is the network, not a push: on 11 Dec a single unreadable read after a
# 40-minute build step parked the ticket as "a push from inside a step".
driver_remote_branch() {
  local wt="$1" branch="$2" tries="${DRIVER_LS_REMOTE_TRIES:-3}" i=1 line rc
  while :; do
    line=$(git -C "$wt" ls-remote origin "refs/heads/$branch" 2>/dev/null); rc=$?
    if [ "$rc" -eq 0 ] || [ "$i" -ge "$tries" ]; then
      printf '%s' "$line"; return "$rc"
    fi
    i=$((i + 1)); sleep "${DRIVER_LS_REMOTE_GAP:-2}"
  done
}

_driver_ai_judge() {
  reask_why=""
  if [ "$brc" -eq 0 ]; then
    after=$(driver_remote_branch "$wt" "$pbranch"); arc=$?
    if [ "$arc" -ne 0 ]; then
      driver_say "✋ $step: could not read origin/$pbranch after ${DRIVER_LS_REMOTE_TRIES:-3} tries, so whether the step pushed is unknown. A step never pushes; the driver alone pushes, after the review."
      driver_state_set "$t" park_note "could not read origin/$pbranch after the $step step (network), so the driver could not check that the step made no push; run the driver again"
      return "$DRIVER_E_REFUSED"
    fi
    if [ "$(printf '%s' "$before" | cut -f1)" != "$(printf '%s' "$after" | cut -f1)" ]; then
      driver_say "✋ $step: origin/$pbranch moved while the step ran ($(printf '%s' "$before" | cut -c1-8) → $(printf '%s' "$after" | cut -c1-8)). A step never pushes: the driver alone pushes, after the review — and on a PR with auto-merge armed that push may already have merged."
      driver_state_set "$t" park_note "origin/$pbranch moved during the $step step — a push from inside a step, which the driver never makes; check whether PR auto-merge already landed it"
      return "$DRIVER_E_REFUSED"
    fi
  fi

  # The step's own tooling writes a working plan into the tree; it is not the change.
  # Swept before anything reads the tree, so no later step has to know about it.
  #
  # ONLY A TICKET WORKTREE. `wt` falls back to the SHARED checkout above when this
  # run has none on the record, and the shared checkout is where peer windows work —
  # sweeping there moves another agent's untracked files out from under them.
  if [ -n "$(driver_state_get "$t" worktree)" ]; then
    driver_sweep_scratch "$t" "$wt"
    driver_commit_scratch "$t" "$wt" "$step"
  fi

  if [ ! -s "$log" ]; then
    driver_say "✋ $step: the agent produced no transcript — $(head -3 "$log.err" 2>/dev/null | tr '\n' ' ')"
    return "$DRIVER_E_SCHEMA"
  fi

  # 1. the skills. The declared set first — at least one of a step's own skills has
  # to appear, or the step did not run. Then the answer's claims, below, once there
  # is an answer to read them from.
  skill_saw=$(driver_log_skills "$log")
  skill_want=$(driver_brief_skill "$brief")
  want=$(printf '%s\n%s\n' "$skill_want" "$(driver_declared_skills "$step" "$t")" | grep -v '^$' | sort -u)
  if [ -n "$want" ]; then
    local hit=0 k
    while IFS= read -r k; do
      [ -n "$k" ] || continue
      printf '%s\n' "$skill_saw" | grep -qxF "$k" && { hit=1; break; }
    done <<EOW
$want
EOW
    local sess s_cli s_cause s_said
    sess=$(driver_log_session "$log" "$want"); s_cli=${sess%%$'\t'*}; s_cause=${sess#*$'\t'}
    if [ "$hit" -eq 0 ]; then
      # A session that errored or never got past its first turn had no chance to call a Skill.
      local first
      first=$(driver_log_events "$log" | jq -r -s '[.[] | select(.type=="result")] | last
        | if . == null or (.num_turns? | type) != "number" then empty
          elif (.is_error // false) == true or .num_turns <= 1 then ((.result // "") | tostring | gsub("\\s+"; " ") | .[0:200] | if . == "" then "no message" else . end)
          else empty end' 2>/dev/null)
      if [ -n "$first" ]; then
        driver_say "✋ $step: the session ended on its first turn or with an error, before any Skill could run: $first"
        driver_state_set "$t" machine_fault "the $step session ended on its first turn or with an error: $first"
        driver_state_set "$t" park_note "machine fault, nothing to answer: the $step session ended on its first turn or with an error ($first). The next run tries again."
        return "$DRIVER_E_MACHINE"
      fi
      # A QUICK STEP THAT ANSWERED not-quick AND TOUCHED NOTHING OWES NO COMPLETION SKILL
      # (#887): it verified nothing because it did nothing, and steps/quick.sh moves it up to
      # the full route. Parked here instead, the next tick sized it quick again and it never
      # left the loop (25 parks across 21 tickets, 4–7 Dec). An edit or a commit still parks.
      if [ "$step" = quick ] && _driver_quick_untouched_not_quick "$log" "$wt"; then
        driver_skill_check_record "${DRIVER_TICKET:-$t}" "$step" none "$s_cli" "not-quick-untouched" "$want"
        driver_say "   $step: answered not-quick and touched nothing, so it owes none of $(printf '%s' "$want" | tr '\n' ' ')— passed to the move up"
        hit=2
      fi
    fi
    if [ "$hit" -eq 0 ]; then
      case "$s_cause" in
        no-init)       s_said="the transcript has no session start to read the session from" ;;
        no-skill-tool) s_said="the session (Claude Code ${s_cli:-?}) had no Skill tool" ;;
        not-loaded)    s_said="the session (Claude Code ${s_cli:-?}) did not list the skill, so it could not be called on this host" ;;
        loaded)        s_said="the session (Claude Code ${s_cli:-?}) listed the skill and the model did not call it" ;;
        *)             s_said="the session could not be read" ;;
      esac
      driver_skill_check_record "${DRIVER_TICKET:-$t}" "$step" none "$s_cli" "${s_cause:-unread}" "$want"
      driver_say "✋ $step: the brief's skills are $(printf '%s' "$want" | tr '\n' ' ')and the run log does not contain any of those Skill calls (saw: ${skill_saw:-none}); $s_said. Inside a ticket Superpowers does the work; a step that skipped it has not run."
      driver_state_set "$t" park_note "the $step step ran none of the skills briefs/facts.json declares for it ($(printf '%s' "$want" | tr '\n' ' ')); the transcript shows: ${skill_saw:-none}; $s_said"
      return "$DRIVER_E_NO_SKILL"
    fi
    if [ "$hit" -eq 1 ]; then
      driver_skill_check_record "${DRIVER_TICKET:-$t}" "$step" ok "$s_cli" "$s_cause" "$want"
      driver_say "   $step: $(printf '%s' "$skill_saw" | sort -u | tr '\n' ' ')ran"
    fi
  fi

  result=$(driver_log_result "$log")
  # THE REVIEW IS THE REVIEWER'S OWN ANSWER, never the session's retelling of it. The
  # reviewer runs in a context of its own and usually answers the contract there; the
  # session is then handed no review at all and answers from a look of its own.
  # A reviewer that left nothing is a review that did not happen, and the review step
  # runs it again: the session is not asked once more, since it has nothing to say.
  if [ "$step" = review ]; then
    local rv rv_how
    rv=$(driver_log_reviewer "$log" "$want" "$(driver_state_dir "$t")/steps/review.asked.txt"); rv_how=$(printf '%s' "$rv" | jq -r '.how // "session"' 2>/dev/null)
    case "$rv_how" in
      own)
        driver_say "   $step: the reviewer answered in its own context with $(printf '%s' "$rv" | jq -r '(.answer.findings // []) | length') finding(s); that answer is the review, and the session's own $(printf '%s' "${result:-null}" | jq -r '(.findings? // []) | length' 2>/dev/null || echo '?') are not read"
        local rv_typed rv_read
        rv_typed=$(printf '%s' "$rv" | jq -r '.typed // ""'); rv_read=$(printf '%s' "$rv" | jq -r '.answer.verdict // ""')
        result=$(printf '%s' "$rv" | jq -c '.answer')
        [ "$rv_typed" = "$rv_read" ] || driver_say "   $step: its verdict is read off its findings: $rv_read, not the ${rv_typed:-nothing} it typed" ;;
      unread)
        # A REVIEW THAT READ NOTHING IS NOT A CLEAN ONE. Taken as the review it is SHIP
        # with no findings, which is the one answer nothing downstream questions.
        local rv_why; rv_why=$(printf '%s' "$rv" | jq -r '.why // ""' | tr '\n' ' ' | cut -c1-300)
        driver_say "✋ $step: the reviewer did not read the change — $rv_why. Its answer is not a review."
        driver_state_set "$t" park_note "the $step step ended without an answer: the reviewer did not read the change ($rv_why)"
        return "$DRIVER_E_SCHEMA" ;;
      silent)
        driver_say "✋ $step: the reviewer ended without an answer — its Skill call handed the session no review, so the session's own answer is not one."
        driver_state_set "$t" park_note "the $step step ended without an answer: the reviewer's own context left neither an answer nor a review for the session to report"
        return "$DRIVER_E_SCHEMA" ;;
    esac
  fi
  if [ -z "$result" ]; then
    driver_say "✋ $step: the agent ended without an answer."
    reask_why="the run ended with no answer at all"
    driver_state_set "$t" park_note "the $step step ended without an answer"
    return "$DRIVER_E_SCHEMA"
  fi
  if ! printf '%s' "$result" | jq -e . >/dev/null 2>&1; then
    driver_say "✋ $step: the answer is not JSON — $(printf '%s' "$result" | head -c 120)"
    reask_why="the answer is not JSON: $(printf '%s' "$result" | head -c 200)"
    driver_state_set "$t" park_note "the $step answer is not JSON: $(printf '%s' "$result" | head -c 200)"
    return "$DRIVER_E_SCHEMA"
  fi
  printf '%s\n' "$result" | jq . > "$ans"
  # The step's own latest answer, whatever slot produced it. build calls this once
  # per plan task, and the orchestrator reads the question off `steps/<step>.json`.
  [ "$slot" = "$step" ] || printf '%s\n' "$result" | jq . > "$d/steps/$step.json"

  # 1b. A SKILL CLAIMED IN THE ANSWER AND ABSENT FROM THE LOG IS A FAILED STEP.
  # Every brief says so in its own Return section and nothing checked it.
  claimed=$(jq -r '(.skills // [])[]' "$ans" 2>/dev/null)
  local never; never=$(driver_never_invoked_skills)
  local miss="" k2
  while IFS= read -r k2; do
    [ -n "$k2" ] || continue
    # A skill that is never a tool call is skipped, not counted as missing: the
    # transcript cannot show it whether or not it was followed, so demanding it
    # there measures the model's phrasing and nothing else.
    printf '%s\n' "$never" | grep -qxF "$k2" && continue
    # A skill the step was let off above (an untouched not-quick, #887) is not owed, so a
    # claim of it is not checked: the answer's schema asks for the list either way.
    [ "${hit:-0}" -eq 2 ] && printf '%s\n' "$want" | grep -qxF "$k2" && continue
    printf '%s\n' "$skill_saw" | grep -qxF "$k2" || miss="$miss $k2"
  done <<EOC
$claimed
EOC
  if [ -n "$miss" ]; then
    driver_say "✋ $step: the answer claims${miss} and the run log shows no such Skill call (saw: ${skill_saw:-none}). A claim the transcript does not show is the one thing the JSON cannot tell you."
    # THE PARK'S QUESTION IS ABOUT THE CLAIM, not about the brief. The orchestrator's
    # wording for exit 21 is "the step did not run the Skill its brief names", which on
    # the trial was printed one line under a record of both named skills running — a
    # question nobody can answer because it describes something that did not happen.
    driver_state_set "$t" park_note "the $step answer claims${miss}, and the transcript shows no such Skill call (it shows: ${skill_saw:-none}). Either the answer named a skill it did not run, or that skill is never a tool call and belongs in briefs/facts.json's notInvoked."
    return "$DRIVER_E_NO_SKILL"
  fi

  # 2. a question instead of an answer
  local q; q=$(jq -r '(.question // .park // empty)' "$ans" 2>/dev/null)
  if [ -n "$q" ] && [ "$q" != "null" ] && [ "$q" != "false" ]; then
    driver_say "✋ $step asked rather than guessed: $q"
    return "$DRIVER_E_QUESTION"
  fi

  # 3. the contract, when the briefs ticket has landed one.
  #
  # ONE CALL, because the strictness is not in `required`. What used to sit here was
  # half a JSON Schema validator written in jq — top-level `required` plus top-level
  # property `type`, and nothing else. Measured over briefs/examples: it accepted 19
  # of the 24 invalid answers the contracts exist to refuse, two of them the epic's
  # headline guarantees — a build whose test passed BEFORE the change, and a review
  # that returns SHIP beside an open blocker. The rules that catch those live in
  # `additionalProperties: false`, in nested `required`, in `failedBefore` pinned to
  # `true`, and in an `if`/`then`; none of them is expressible in a shell.
  #
  # The reason it was hand-rolled — the kit cannot take an npm dependency — does not
  # hold: validate.sh runs `npx --yes ajv-cli@5` on demand, nothing enters a manifest,
  # and BRIEFS_AJV points at an installed copy where one exists.
  #
  # THIS IS ALSO WHY THE SCHEMA SENT TO THE MODEL IS NOT THIS ONE. The API's tool
  # input schema refuses `allOf` at the top level and prompt-schema.jq drops it; the
  # rules it drops are enforced here, against the unrelaxed contract.
  #
  # EXIT 2 IS NOT A PASS. A validator answering 0 when it validated nothing reads
  # exactly like one that validated everything, so a contract that could not be read
  # parks the ticket as well — and the park carries what could not be done rather than
  # a question about the brief's Return section.
  # AND A CONTRACT THAT CANNOT BE REACHED IS NOT A CONTRACT THAT IS ABSENT. `-f`
  # alone answers "no schema, which is normal" to three states that are not that:
  # a DRIVER_SCHEMAS pointing one directory off — which disables all seven steps at
  # once — a schema path that is a directory, and a dangling symlink. Each returned
  # 0 with nothing said, which is this call's own thesis left standing somewhere
  # else. The directory has to exist; a path inside it that exists and is not a
  # readable file is a refusal; only a genuinely missing file is the normal absence.
  local vout vrc validator="${DRIVER_VALIDATE:-}"
  # DRIVER_VALIDATE unbound is reachable: the header skips sourcing driver-env.sh when
  # DRIVER_DIR is already exported, so a shell carrying an older driver-env's exports
  # has DRIVER_DIR and not this. Unguarded, `bash "$DRIVER_VALIDATE"` died under
  # `set -u` with status 1 — the "your answer is wrong" branch, about a valid answer.
  [ -n "$validator" ] || validator="$DRIVER_HOME/../briefs/validate.sh"
  if [ ! -d "$DRIVER_SCHEMAS" ]; then
    driver_say "✋ $step: there are no contracts at $DRIVER_SCHEMAS, so NOTHING about this answer was checked."
    driver_state_set "$t" park_note "the $step answer was never checked: DRIVER_SCHEMAS names $DRIVER_SCHEMAS and no such directory exists"
    return "$DRIVER_E_SCHEMA"
  fi
  if { [ -e "$DRIVER_SCHEMAS/$step.json" ] || [ -L "$DRIVER_SCHEMAS/$step.json" ]; } \
     && [ ! -f "$DRIVER_SCHEMAS/$step.json" ]; then
    driver_say "✋ $step: briefs/schemas/$step.json is there and is not a readable file, so NOTHING about this answer was checked."
    driver_state_set "$t" park_note "the $step answer was never checked: $DRIVER_SCHEMAS/$step.json is not a readable file"
    return "$DRIVER_E_SCHEMA"
  fi
  if [ -f "$DRIVER_SCHEMAS/$step.json" ]; then
    # Harmless variance is settled before the contract reads it: a null optional field
    # is an absent one, and a SHIP beside a blocking finding is a BLOCKED. A finding blocks
    # when it names harm (the review's closed list) or carries a blocking grade. A
    # pre-existing one never blocks (the contract exempts it), so it never turns a SHIP.
    jq 'del(..|nulls) | if (.verdict? == "SHIP") and ([.findings[]? | select((.tag // "") != "pre-existing") | select(has("harm") or ((.grade // "") | IN("critical","major","minor")))] | length > 0) then .verdict = "BLOCKED" else . end' \
      "$ans" > "$ans.norm" 2>/dev/null && [ -s "$ans.norm" ] && mv "$ans.norm" "$ans" || rm -f "$ans.norm"
    # A left-out entry whose `item` is prose names no ticket item: it is a note. Moved
    # here, by the contract's own pattern, so it never costs a second planning call.
    local idre moved
    idre=$(jq -r '.properties.outside.items.properties | select(has("note")) | .item.pattern // empty' "$DRIVER_SCHEMAS/$step.json" 2>/dev/null)
    if [ -n "$idre" ]; then
      moved=$(jq -r --arg re "$idre" '
        def prose: type == "object" and ((.item | type) == "string") and (.item != "") and (.item | test($re) | not);
        [(.outside | arrays)[] | select(prose)] | length' "$ans" 2>/dev/null)
      if [ "${moved:-0}" -gt 0 ] 2>/dev/null && jq --arg re "$idre" '
          def prose: type == "object" and ((.item | type) == "string") and (.item != "") and (.item | test($re) | not);
          .outside |= map(if prose then (.note = (if ((.note | type) == "string") and .note != "" then .item + " — " + .note else .item end) | del(.item)) else . end)' \
          "$ans" > "$ans.norm" 2>/dev/null && [ -s "$ans.norm" ]; then
        mv "$ans.norm" "$ans"
        driver_say "   $step: $moved left-out entr$([ "$moved" = 1 ] && printf y || printf ies) named no ticket item id — kept as a note, not asked again"
      else rm -f "$ans.norm"; fi
    fi
    # With no feature list a task's `item` names nothing, so one off the contract is dropped.
    local itre dropped
    itre=$(jq -r '.properties.tasks.items.properties.item.pattern // empty' "$DRIVER_SCHEMAS/$step.json" 2>/dev/null)
    if [ -n "$itre" ]; then
      dropped=$(jq -r --arg re "$itre" '
        if ((.features // []) | length) > 0 then 0
        else [(.tasks | arrays)[] | select(type == "object" and ((.item | type) == "string") and (.item | test($re) | not))] | length end' "$ans" 2>/dev/null)
      if [ "${dropped:-0}" -gt 0 ] 2>/dev/null && jq --arg re "$itre" '
          .tasks |= map(if type == "object" and ((.item | type) == "string") and (.item | test($re) | not) then del(.item) else . end)' \
          "$ans" > "$ans.items" 2>/dev/null && [ -s "$ans.items" ]; then
        mv "$ans.items" "$ans"
        driver_say "   $step: $dropped task item$([ "$dropped" = 1 ] || printf s) matched no feature list item and the plan has none — dropped, not asked again"
      else rm -f "$ans.items"; fi
    fi
    # A FIX ROUND WITH NOTHING OF THE BRANCH'S TO CHANGE ENDS THE ROUND; IT IS NOT A SHAPE
    # FAULT. In a fix round of an open pull request the plan may find the red is not the
    # branch's (a crash on the CI machine, the base's own red) and answer `tasks: []` with
    # why in `outside`. The contract wants a task, so that answer parked "(driver)" and left
    # the ticket ready: the next tick paid for the same plan and parked again (2026-12-10,
    # about $1.26 a round). Now the PR's failed runs are re-run once and the round ends
    # clean; the same head coming back with nothing owed is a question for the PM.
    if [ "$step" = plan ] && [ -n "${DRIVER_FIX_PR:-}" ] \
       && jq -e '.status == "planned" and ((.tasks // []) | length) == 0 and ((.outside // []) | length) > 0' "$ans" >/dev/null 2>&1; then
      _driver_fix_nothing_owed "$t" "$DRIVER_FIX_PR" "$ans"
      return $?
    fi
    # From a directory that exists: npx refuses to start ("getcwd: cannot access parent
    # directories") when the step's working folder was deleted under it, and that crash
    # read as "the answer was never checked" and parked finished work.
    vout=$(cd "$DRIVER_HOME" 2>/dev/null || cd /; BRIEFS_SCHEMAS="$DRIVER_SCHEMAS" bash "$validator" "$step" "$ans" 2>&1); vrc=$?
    why=$(printf '%s' "$vout" | grep -v 'strict mode' | tr '\n' ' ' | tr -s ' ' | cut -c1-400)
    if [ "$vrc" -eq 1 ]; then
      driver_say "✋ $step: the answer does not match briefs/schemas/$step.json — $why"
      driver_state_set "$t" park_note "$step answered outside briefs/schemas/$step.json: $why"
      reask_why="the validator refused it against schemas/$step.json: $why"
      return "$DRIVER_E_SCHEMA"
    elif [ "$vrc" -ne 0 ]; then
      driver_say "✋ $step: briefs/schemas/$step.json could not be read, so NOTHING about this answer was checked — $why"
      driver_state_set "$t" park_note "the $step answer was never checked against briefs/schemas/$step.json (validate.sh exited $vrc): $why"
      return "$DRIVER_E_SCHEMA"
    fi
  fi

  return "$DRIVER_OK"
}
