#!/usr/bin/env bash
# No suite reads the real login: the account is unknown, and readings count as they did (swarm_account).
export SWARM_CLAUDE_BIN=false
# fixture.sh — the world every driver test runs against: a throwaway repo with a
# harness.json, a throwaway state dir, and recorders standing in for the agent
# runner, gh and the claim lock.
#
# Sourced by each suite. `driver_fixture` sets up and exports:
#   FIX       the temp root (removed by the caller's trap)
#   REPO      a real git repo holding .claude/harness.json — worktrees cut from it
#   STATE     the state dir: driver/, runs/, logs/
#   BIN       the stub directory, first on PATH
#   GH_LOG    one line per gh call
#   CLAUDE_LOG one line per agent invocation
#
# The stubs answer from files the test writes, so a suite never starts an agent:
#   $FIX/ai/<step>.jsonl   the stream-json transcript `claude -p` "produced"
#   $FIX/gh/issue-<n>.json what `gh issue view <n>` returns
#
# ONE THING DOES leave the machine: the contract check shells out to `npx --yes
# ajv-cli@5` once per schema case, because briefs/validate.sh is called rather than
# re-derived and that is the whole point of the call. With a warm npx cache it is
# about a second each; with no network the suite goes red, which is honest and is
# not the same as a suite that cannot run offline being broken. `BRIEFS_AJV` points
# it at an installed copy.
#
# The repo is REAL git, not a stub. The red-before-green proof is the driver's
# headline guarantee and it is made of commits and worktrees; a stubbed git
# would test the stub.
set -uo pipefail

driver_fixture() {
  # A git hook exports GIT_DIR / GIT_WORK_TREE to everything it runs; inherited,
  # they aim every `git` in a suite at the real repo instead of the scratch one.
  # Drop every GIT_* before the fixture makes a single repo.
  local _gv
  for _gv in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$_gv"; done
  # The suites exercise the project renderer, which is the local-capture fallback:
  # switched on here, and the one case that proves it is off by default unsets it.
  export HARNESS_LOCAL_EVIDENCE=1
  # The runner's own disk is no case's input: the guard's suite plants the free space it tests.
  export HARNESS_DISK_GUARD=off
  export DRIVER_ALLOW_TEMP_CLONE=1   # the fixture repo lives in a temp dir by design
  FIX=$(mktemp -d)
  REPO="$FIX/repo"; STATE="$FIX/state"; BIN="$FIX/bin"
  GH_LOG="$FIX/gh.log"; CLAUDE_LOG="$FIX/claude.log"
  CLAUDE_ENV_LOG="$FIX/claude-env.log"
  mkdir -p "$REPO/.claude" "$STATE/driver" "$STATE/runs" "$STATE/logs" "$BIN" "$FIX/gh" "$FIX/ai"
  : > "$GH_LOG"; : > "$CLAUDE_LOG"; : > "$CLAUDE_ENV_LOG"

  git -C "$REPO" init -q -b develop
  git -C "$REPO" config user.email t@example.invalid
  git -C "$REPO" config user.name  Tester
  cat > "$REPO/.claude/harness.json" <<'JSON'
{
  "repo": "acme/widgets",
  "integrationBranch": "develop",
  "branchPrefix": "tkt-",
  "stateDir": "/nonexistent-must-be-overridden",
  "sisterRepos": [],
  "gates": { "lint": "echo lint-ok", "test": "echo test-ok" },
  "labels": {
    "drafting": "status:drafting",
    "ready": "status:ready",
    "claimed": "status:claimed",
    "inReview": "status:in-review",
    "gated": "status:gated",
    "partial": "status:partial",
    "blocked": "status:blocked",
    "externalBlocked": "status:external-blocked",
    "parked": "status:parked",
    "needsHuman": "status:needs-human",
    "pmDecision": "status:pm-decision",
    "pmTrack": "status:pm-track",
    "hold": "needs:human-approval",
    "decision": ["status:pm-decision"]
  }
}
JSON
  # The fixture's worktrees live in the fixture. Without a worktreeRoot the driver
  # falls back to ~/.harness-worktrees/<repo>, and every run left a dead tree there.
  # A test that sets its own root (trial2) overwrites this one.
  jq --arg r "$FIX/trees" '.worktreeRoot = $r' "$REPO/.claude/harness.json" > "$REPO/.claude/harness.json.tmp" \
    && mv "$REPO/.claude/harness.json.tmp" "$REPO/.claude/harness.json"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm "root"

  # ---- stub: gh ---------------------------------------------------------------
  cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
# Induced failure, so "GitHub said no" is a case a suite can build. Every write in
# this kit is wrapped in `|| true`, which means the difference between a completed
# hand-off and a total outage is invisible unless a test can produce the outage.
# $FIX/gh-fail holds one "<noun> <verb>" per line, e.g. `pr create`.
# The open-PR read (gh_prs_paged) is keyed `open-prs`, not `api graphql`.
call="$1 $2"; case "$*" in "api graphql "*OpenPullRequests*) call="open-prs" ;; esac
if [ -f "$FIX/gh-fail" ] && grep -qxF "$call" "$FIX/gh-fail"; then
  echo "gh: refused $call (induced)" >&2; exit 1
fi
if [ "$call" = open-prs ]; then exec bash "$GH_OPEN_PRS_PAGE" "$FIX/gh/prs.json" "$@"; fi
q=""; head=""; prev=""
for a in "$@"; do
  case "$prev" in -q|--jq) q="$a" ;; --head) head="$a" ;; esac
  prev="$a"
done
mark() { printf '%s' "$FIX/pr-created-$(printf '%s' "$1" | tr '/' '_')"; }
emit() { if [ -n "$q" ]; then jq -r "$q" "$1"; else cat "$1"; fi; }
case "$1 $2" in
  "issue view") f="$FIX/gh/issue-$3.json"; [ -f "$f" ] || exit 1; emit "$f" ;;
  "issue create") echo "https://github.com/acme/widgets/issues/999" ;;
  # $FIX/gh/gist-<id>/<name> is what `gh gist view <id> --raw --filename <name>` prints.
  "gist view") n=""; p=""; for a in "$@"; do [ "$p" = --filename ] && n="$a"; p="$a"; done
               f="$FIX/gh/gist-$3/$n"; [ -f "$f" ] || exit 1; cat "$f" ;;
  api\ *)
    # $FIX/gh/api-<endpoint>.json answers `gh api <endpoint>` (/ ? & = read as _); absent, empty as before.
    ep=""; skip=0
    for a in "${@:2}"; do
      if [ "$skip" = 1 ]; then skip=0; continue; fi
      case "$a" in -X|-f|-F|-H|-q|--jq|--method|--input) skip=1 ;; -*) ;; *) [ -n "$ep" ] || ep="$a" ;; esac
    done
    f="$FIX/gh/api-$(printf '%s' "$ep" | tr '/?&=' '____').json"
    [ -z "$ep" ] || [ ! -f "$f" ] || emit "$f" ;;
  "pr create")  : > "$(mark "$head")"; echo "https://github.com/acme/widgets/pull/42" ;;
  "pr list")    f="$FIX/gh/prs.json"
                # Merged PRs are their own list: an open list read as merged lands every open PR.
                case " $* " in *" --state merged "*) f="$FIX/gh/prs-merged.json" ;; esac
                [ -f "$f" ] || printf '[]\n' > "$f"; emit "$f" ;;
  "pr view")
    # A pull request exists only when one was created. `pr view` on a branch with
    # none exits non-zero, which is how a caller can tell a created PR from a
    # swallowed failure — the stub has to do the same or that check is untestable.
    # Keyed on a SUCCESSFUL create, not on the log. Every call is logged before the
    # induced-failure check, so reading the log made a refused create look like a
    # pull request that exists — and the very case being built then passed.
    # PER BRANCH. A suite-wide marker is set by the first case that creates a pull
    # request, so every later case reads as having one — which is how the very case
    # being built here passed against the defect twice.
    if [ -f "$(mark "$3")" ]; then
      f="$FIX/gh/pr-view.json"; [ -f "$f" ] || printf '{"number":42,"isDraft":true}\n' > "$f"; emit "$f"
    else
      echo "gh: no pull requests found" >&2; exit 1
    fi ;;
  *) : ;;
esac
exit 0
SH

  # ---- stub: the agent runner --------------------------------------------------
  # Answers with the transcript the test wrote for that step. The step name is
  # passed by the driver as --name, which is also how the stub finds its script.
  cat > "$BIN/claude" <<'SH'
#!/usr/bin/env bash
step=""; prev=""; schema=""
for a in "$@"; do
  case "$prev" in --name) step="$a" ;; --json-schema) schema="$a" ;; esac
  prev="$a"
done
printf '%s\n' "$step" >> "$CLAUDE_LOG"
# What the driver gave this invocation, so a suite can read it back. Three things
# were unreadable from outside and each one shipped a defect: which directory the
# agent ran in (F8), whether the Stop hook was told to stand down (F1), and the
# prompt it was actually sent (F4).
# Columns 5 to 7: the scratch directory it was handed, its TMPDIR, and whether that
# directory exists while the agent runs. Column 8: the config its gate commands are
# read from (hooks/whole-set-once.sh).
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$step" "$PWD" "${HARNESS_DRIVER_RUN:-}" "${HARNESS_DEV_URL:-}" \
  "${HARNESS_SCRATCH_DIR:-}" "${TMPDIR:-}" "$([ -d "${HARNESS_SCRATCH_DIR:-/nonexistent}" ] && echo there || echo missing)" \
  "${HARNESS_STEP_CFG:-}" >> "$FIX/claude-env.log"
printf '%s' "$schema" > "$FIX/claude-schema-$step.json"
printf '%s\n' "$@" > "$FIX/claude-args-$step.txt"
# The prompt arrives on STDIN, not in argv — argv has a ceiling and a substituted
# brief carrying a diff goes past it. Kept so a suite can read what was sent.
# BOUNDED, because an unredirected stdin BLOCKS. Dropping the driver's
# `< "$prompt"` is the plant that proves the redirect is load-bearing — and with a
# plain `cat` here that plant HUNG instead of going red, which reports the guard as
# sound. perl is the same tool driver_bounded uses and is on every machine this kit
# runs on; the real CLI bounds its own stdin wait the same way (measured: "no stdin
# data received in 3s, proceeding without it").
perl -e 'eval { local $SIG{ALRM} = sub { die }; alarm 5; print while <STDIN>; alarm 0 }' \
  > "$FIX/claude-stdin-$step.txt" 2>/dev/null || true
f="$FIX/ai/$step.jsonl"
[ -f "$f" ] || { echo "no transcript for step '$step'" >&2; exit 3; }
cat "$f"
# A second answer the test queued (<step>.then.jsonl) is what the NEXT call returns.
[ ! -f "$FIX/ai/$step.then.jsonl" ] || mv "$FIX/ai/$step.then.jsonl" "$f"
SH

  chmod +x "$BIN/gh" "$BIN/claude"

  export FIX REPO STATE BIN GH_LOG CLAUDE_LOG CLAUDE_ENV_LOG
  GH_OPEN_PRS_PAGE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../scripts/fixtures" && pwd)/gh-open-prs-page.sh"; export GH_OPEN_PRS_PAGE
  export GH_PRS_RETRY_SEC=0
  # Retries wait in real runs; a suite counts them instead.
  export DRIVER_API_RETRY_SEC=0 DRIVER_API_REFUSAL_BASE_SEC=0 DRIVER_KEPT_RETRY_SEC=0 DRIVER_ARM_RETRY_SEC=0
  export PATH="$BIN:$PATH"
  export HARNESS_REPO_ROOT="$REPO" HARNESS_MAIN_REPO="$REPO" HARNESS_STATE_DIR="$STATE"
  export HARNESS_CFG_PATH="$REPO/.claude/harness.json"
  export HARNESS_LOGIN=tester CLAIM_AGENT="tester@fixture"
  export SWARM_GH="$BIN/gh" SWARM_CURL=/usr/bin/false SWARM_LOAD=1 SWARM_IDLE=90 SWARM_FREE_MEM_PCT=60 SWARM_SWAP_PCT=0
  # Each case writes its own PRs: the shared copy is read fresh.
  export DRIVER_PRS_MAX_AGE=0
  # The machine's gate slots are shared by every session on it; a suite takes its own.
  export HARNESS_GATE_SLOT_DIR="$FIX/gate-slots" MACHINE_GATE_POLL=1
  # Every tree's own install and dev server are recorded inside the fixture, never in ~/.cache.
  export BUILDER_INSTALL_STORE="$FIX/install-store" BUILDER_DEV_DIR="$FIX/dev-servers"
  export DRIVER_CLAUDE="$BIN/claude"
  # NO REVIEW CHECK IN THE FIXTURE, so a suite counts one review call per round as it always
  # has; the shipped default is a hunter then a check, which review-panel.test.sh runs unset.
  export DRIVER_REVIEW_CHECK=false
  export DRIVER_BRIEFS="$FIX/briefs"
  mkdir -p "$DRIVER_BRIEFS/schemas"
  # A person's stop (scripts/person-stop.sh) answers from $FIX/person-stop.{rc,out}:
  # absent, nobody stopped it. Its own suite runs the real one. `findings` answers the
  # whole findings from $FIX/person-stop.findings (JSON lines) when a case wrote one.
  cat > "$BIN/person-stop" <<'PS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/person-stop.log"
if [ "$1" = findings ] && [ -f "$FIX/person-stop.findings" ]; then
  cat "$FIX/person-stop.findings"; [ -s "$FIX/person-stop.findings" ] && exit 1; exit 0
fi
[ -f "$FIX/person-stop.out" ] && cat "$FIX/person-stop.out"
exit "$(cat "$FIX/person-stop.rc" 2>/dev/null || echo 0)"
PS
  chmod +x "$BIN/person-stop"
  export DRIVER_PERSON_STOP="$BIN/person-stop"
  # A person's hold (scripts/person-hold.sh) answers the same way, from $FIX/person-hold.{rc,out}.
  cat > "$BIN/person-hold" <<'PH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/person-hold.log"
[ -f "$FIX/person-hold.out" ] && cat "$FIX/person-hold.out"
exit "$(cat "$FIX/person-hold.rc" 2>/dev/null || echo 0)"
PH
  chmod +x "$BIN/person-hold"
  export DRIVER_PERSON_HOLD="$BIN/person-hold"
  # Anything the OPERATOR'S shell exports that would let a suite be answered by
  # the real world instead of this one. CLAIM_REPO is the dangerous one: the claim
  # lock resolves it ahead of the working directory, so a session that happens to
  # export it makes every `holds` and `acquire` in the suite operate on a real
  # repository — and the peer-claim refusals then measure that repo's refs rather
  # than the fixture's. A test that can be answered from outside its fixture is
  # not a test of the code; it is a test of the machine it ran on.
  unset GH_TOKEN CLAIM_REPO CLAIM_AGENT_PID CLAIM_RUN_ID CLAIM_RUN_LOG CLAIM_EXTRA
  unset HARNESS_SISTER_REPO HARNESS_CFG_REF HARNESS_INTEGRATION_BRANCH HARNESS_LEGACY_ENV_PREFIX
  # BRIEFS_AJV replaces the validator outright and BRIEFS_SCHEMAS moves the contracts,
  # so an operator exporting either answers the contract cases from outside the fixture.
  # `BRIEFS_AJV=/bin/true` makes every refusal case return 0.
  unset BRIEFS_AJV BRIEFS_SCHEMAS DRIVER_VALIDATE
  export CLAIM_REPO="$REPO"
}

# ---- writing an AI answer ----------------------------------------------------
# fix_ai <step> <json-result> [skill-invoked]
#
# Builds the stream-json transcript `claude -p --output-format stream-json` emits:
# assistant turns carrying content blocks, then one result line. When a skill is
# named, a Skill tool_use block goes in — which is the ONE thing the driver reads
# the transcript for.
fix_ai() {
  # One name per line: bash expands the whole `local` command before it assigns
  # any of it, so `f="…/$step.jsonl"` on the same line reads the OUTER step —
  # unset, and under `set -u` that aborts the suite inside the fixture.
  local step="$1" result="$2" skill="${3:-}"
  local f="$FIX/ai/$step.jsonl"
  : > "$f"
  local s
  for s in $skill; do
    jq -nc --arg s "$s" \
      '{type:"assistant", message:{content:[{type:"tool_use", name:"Skill", input:{skill:$s}}]}}' >> "$f"
  done
  # BOTH FIELDS, because the real runner emits both. `claude -p --json-schema`
  # puts the validated answer in `structured_output` and the final message text in
  # `result`, and a transcript carrying only the second cannot tell the two readers
  # apart. fix_ai_banner below is the case where they DISAGREE.
  jq -nc --arg r "$result" \
    '{type:"result", subtype:"success", is_error:false, result:$r,
      structured_output:($r | try fromjson catch null)}' >> "$f"
}

# fix_ai_banner <step> <json-answer> <last-message> [skills…] — the shape a Stop
# hook produces: `structured_output` is the answer, `result` is whatever the hook
# made the model say last. Measured on the 2026-09-27 trial: the kit's own
# signoff-backstop replaced the whole of `.result` with a four-line banner.
fix_ai_banner() {
  local step="$1" answer="$2" last="$3" skill="${4:-}"
  local f="$FIX/ai/$step.jsonl"
  : > "$f"
  local s
  for s in $skill; do
    jq -nc --arg s "$s" \
      '{type:"assistant", message:{content:[{type:"tool_use", name:"Skill", input:{skill:$s}}]}}' >> "$f"
  done
  jq -nc --arg r "$last" --argjson so "$answer" \
    '{type:"result", subtype:"success", is_error:false, result:$r, structured_output:$so}' >> "$f"
}

# fix_real_briefs — point the driver at the briefs THAT SHIP, not at ones the
# fixture wrote. Every check between the driver and the briefs was invisible
# because this fixture wrote its own copies of both sides (the 2026-09-27 trial's
# "a lab full of replicas"): front matter no shipped brief has, a `gates` shape no
# project uses, and schemas nothing but the fixture ever produced.
fix_real_briefs() {
  export DRIVER_BRIEFS="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../briefs" && pwd)"
  export DRIVER_SCHEMAS="$DRIVER_BRIEFS/schemas"
  export DRIVER_VALIDATE="$DRIVER_BRIEFS/validate.sh"
}

# fix_brief <step> <skill-or-empty> [body] — a brief file the driver will read.
# The `skill:` front-matter line is how a brief names the Skill the driver then
# insists on seeing in the transcript.
fix_brief() {
  local step="$1" skill="${2:-}" body="${3:-Do the $1 step.}"
  { echo '---'
    echo "step: $step"
    [ -n "$skill" ] && echo "skill: $skill"
    echo '---'
    echo "$body"
  } > "$DRIVER_BRIEFS/$step.md"
}

# fix_schema <step> <json-schema> — the schema #10886 owns; absent is normal.
fix_schema() { printf '%s\n' "$2" > "$DRIVER_BRIEFS/schemas/$1.json"; }

# fix_gh_fail <noun verb…> — make those gh writes fail, the way an expired token,
# a protected base or a rate limit does. No call: everything succeeds.
# A per-call stub: the nth call answers with $FIX/ai/<step>.<n>.jsonl, so two calls
# in one step can return two different answers. With one answer for both, the
# two-task case below proved task 1 twice and task 2 never, and passed.
nth_claude() {
cat > "$BIN/claude" <<'SH'
#!/usr/bin/env bash
# Everything the fixture stub records, kept — a replacement that quietly drops
# them makes the next assertion added below measure a different stub than the
# ones above it. The one thing it adds is a per-step call counter.
step=""; prev=""; schema=""
for a in "$@"; do
  case "$prev" in --name) step="$a" ;; --json-schema) schema="$a" ;; esac
  prev="$a"
done
printf '%s
' "$step" >> "$CLAUDE_LOG"
printf '%s	%s	%s
' "$step" "$PWD" "${HARNESS_DRIVER_RUN:-}" >> "$FIX/claude-env.log"
printf '%s' "$schema" > "$FIX/claude-schema-$step.json"
# BOUNDED, because an unredirected stdin BLOCKS. Dropping the driver's
# `< "$prompt"` is the plant that proves the redirect is load-bearing — and with a
# plain `cat` here that plant HUNG instead of going red, which reports the guard as
# sound. perl is the same tool driver_bounded uses and is on every machine this kit
# runs on; the real CLI bounds its own stdin wait the same way (measured: "no stdin
# data received in 3s, proceeding without it").
perl -e 'eval { local $SIG{ALRM} = sub { die }; alarm 5; print while <STDIN>; alarm 0 }' \
  > "$FIX/claude-stdin-$step.txt" 2>/dev/null || true
n=$(( $(cat "$FIX/nth.$step" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/nth.$step"
if [ -f "$FIX/ai/$step.$n.jsonl" ]; then cat "$FIX/ai/$step.$n.jsonl"; exit 0; fi
# The fixture stub's own refusal, kept: a missing transcript must not read as
# "the agent produced no transcript".
f="$FIX/ai/$step.jsonl"
[ -f "$f" ] || { echo "no transcript for step '$step'" >&2; exit 3; }
cat "$f"
SH
chmod +x "$BIN/claude"; rm -f "$FIX"/nth.*
}

fix_gh_fail() { printf '%s\n' "$@" > "$FIX/gh-fail"; }
fix_gh_ok()   { rm -f "$FIX/gh-fail"; }

# fix_issue <n> <state> <labels-csv>
fix_issue() {
  jq -n --arg s "$2" --arg l "${3:-}" --arg t "Ticket $1" \
    '{number:($ARGS.positional[0]|tonumber), state:$s, title:$t,
      labels:($l|split(",")|map(select(length>0)|{name:.})), body:"spec"}' \
    --args "$1" > "$FIX/gh/issue-$1.json"
}

# --- the tiny assertion kit every suite shares --------------------------------
FAILED=0
ok()   { printf 'OK       %s\n' "$1"; }
bad()  { printf 'MISMATCH %s\n' "$1"; FAILED=1; }
want() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — wanted '$2', got '$3'"; fi; }
want_in() {
  if printf '%s' "$3" | grep -qE -- "$2"; then ok "$1"; else bad "$1 — no /$2/ in: $(printf '%s' "$3" | tr '\n' '|')"; fi
}
want_not_in() {
  if printf '%s' "$3" | grep -qE -- "$2"; then bad "$1 — found /$2/ in: $(printf '%s' "$3" | tr '\n' '|')"; else ok "$1"; fi
}

# fix_gates_kept <ticket> — the record a green self-check leaves (steps/self-check.gates.jsonl),
# for a case that marks self-check done without running it. Without one ship runs the gates
# itself to have a proof for the pull request.
fix_gates_kept() {
  mkdir -p "$(driver_state_dir "$1")/steps"
  printf '%s\n' '{"gate":"lint","command":"echo lint-ok","exit":0,"output":"lint-ok"}' \
    > "$(driver_state_dir "$1")/steps/self-check.gates.jsonl"
}
