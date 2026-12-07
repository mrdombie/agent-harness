#!/usr/bin/env bash
# quick-not-quick.test.sh — a quick session that sees UP FRONT the work does not fit
# says so, and the driver moves the ticket to the full route itself.
#
# Before this the only way to say it was a question, and a question parks the ticket
# for the PM (a consuming project, 30 Nov: "Can this go to the full route? … I made no edits
# or commits"; and again on 1 Dec). The driver already took that decision by itself
# for a committed diff that is too big (_driver_quick_upsize); `not-quick` is the same
# move with no commit to keep. These cases walk the REAL quick step (real git, the
# briefs that ship; only the model and GitHub are stubbed).
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
fix_real_briefs
BT="$HERE/../build-ticket"

FAILED=0
ok()  { printf 'OK       %s\n' "$1"; }
bad() { printf 'MISMATCH %s\n' "$1"; FAILED=$((FAILED+1)); }
want() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — wanted '$2', got '$3'"; fi; }
want_in() { if printf '%s' "$3" | grep -qE -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $(printf '%s' "$3" | tail -8 | tr '\n' '|')"; fi; }
want_not_in() { if printf '%s' "$3" | grep -qE -- "$2"; then bad "$1 — found '$2' in: $(printf '%s' "$3" | grep -E -- "$2" | head -2 | tr '\n' '|')"; else ok "$1"; fi; }

jq --arg r "$FIX/trees" '.gates = {"local": ["echo lint-ok"]} | .worktreeRoot = $r | .commit = {"parkType": "chore"}' \
  "$REPO/.claude/harness.json" > "$FIX/h.json" && mv "$FIX/h.json" "$REPO/.claude/harness.json"
mkdir -p "$REPO/config"
printf '{ "lint": "loose" }\n' > "$REPO/config/app.json"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "a project with a config file"
git init -q --bare "$FIX/origin"
git -C "$REPO" remote add origin "$FIX/origin"
git -C "$REPO" push -q origin develop

export HARNESS_STATE_DIR="$STATE"
. "$HERE/../driver-env.sh" || exit 1
. "$HERE/../state.sh" || exit 1
. "$HERE/../steps/quick.sh" || exit 1
HARNESS_CFG="$REPO/.claude/harness.json"; export HARNESS_CFG

issue() { # <n> <title> <body>
  jq -n --argjson n "$1" --arg t "$2" --arg b "$3" \
    '{number:$n, state:"OPEN", title:$t, body:$b, labels:[{name:"status:ready"}]}' > "$FIX/gh/issue-$1.json"
}
# A stubbed session can still EDIT: quick.do runs in the tree the step started in.
cat > "$BIN/claude-q" <<'SH'
#!/usr/bin/env bash
step=""; prev=""; for a in "$@"; do [ "$prev" = --name ] && step="$a"; prev="$a"; done
[ ! -x "$FIX/ai/$step.do" ] || "$FIX/ai/$step.do" </dev/null >/dev/null 2>&1
exec "$BIN/claude" "$@"
SH
chmod +x "$BIN/claude-q"; export DRIVER_CLAUDE="$BIN/claude-q"
do_step() { printf '#!/usr/bin/env bash\nset -e\n%s\n' "$2" > "$FIX/ai/$1.do"; chmod +x "$FIX/ai/$1.do"; }
SKILL=superpowers:verification-before-completion
WHY='It needs a new owed-row table, a sweep, an operator view and tests: over 5 files.'
NOT_QUICK=$(jq -c --arg w "$WHY" '.notQuick = $w' "$DRIVER_BRIEFS/examples/quick.valid-not-quick.json")
CONFIG_BODY='In `config/app.json`, change `lint` from "loose" to "strict":
```json
{ "lint": "strict" }
```'
# tree <n> — a ticket sized quick, in a tree of its own cut from develop.
tree() {
  issue "$1" "Make lint strict" "$CONFIG_BODY"
  git -C "$REPO" worktree add -q "$FIX/wt$1" -b "tkt-$1/x" develop
  driver_state_init "$1" --worktree "$FIX/wt$1" --branch "tkt-$1/x"
  driver_state_set "$1" size quick; driver_state_set "$1" route quick; driver_state_set "$1" kind change
}
CUT=$(git -C "$REPO" rev-parse develop)

if suite_case "not quick, nothing edited: the step moves the ticket up, nobody asked"; then
  tree 901
  fix_ai quick "$NOT_QUICK" "$SKILL"; do_step quick 'true'
  rc=0; out=$(driver_step_quick 901 2>&1) || rc=$?
  want "the step answers as the oversized-diff move does" "$DRIVER_E_UPSIZE" "$rc"
  want "the route is full" full "$(driver_state_get 901 route)"
  want "the size is raised" small "$(driver_state_get 901 size)"
  want_in "the size reason carries the session's reason" 'sized quick, then the session judged it not a quick change before editing anything: It needs a new owed-row table' "$(driver_state_get 901 size_reason)"
  want "no park note is left" "" "$(driver_state_get 901 park_note)"
  want_not_in "and nothing was asked" 'asked rather than guessed' "$out"
  want_in "the log line says the session judged it, with its reason" '↑ size: #901 .*the session judged it not a quick change before editing anything: It needs a new owed-row table.* on the full route from plan' "$out"
  want_not_in "and names no kept attempt" 'refs/driver/quick' "$out"
  want "no ref is written: there is no commit to keep" "" "$(git -C "$FIX/wt901" for-each-ref refs/driver/quick/)"
  want "the branch is where it was cut" "$CUT" "$(git -C "$FIX/wt901" rev-parse HEAD)"
  B=$(cat "$(driver_state_get 901 run_brief)" 2>/dev/null)
  want_in "the full route's brief carries the reason" 'moved to the full route: the session judged it not a quick change before editing anything: It needs a new owed-row table, a sweep, an operator view and tests: over 5 files' "$B"
  want_not_in "and points at no attempt" 'refs/driver/quick' "$B"
fi

if suite_case "a reason naming a schema raises it to project"; then
  tree 902
  fix_ai quick "$(jq -c . "$DRIVER_BRIEFS/examples/quick.valid-not-quick.json")" "$SKILL"; do_step quick 'true'
  rc=0; driver_step_quick 902 >/dev/null 2>&1 || rc=$?
  want "it moves up" "$DRIVER_E_UPSIZE" "$rc"
  want "to project" project "$(driver_state_get 902 size)"
fi

if suite_case "not quick in a whole run: on along the full route from plan, in the same run"; then
  issue 911 "Make lint strict" "$CONFIG_BODY"
  fix_ai quick "$NOT_QUICK" "$SKILL"; do_step quick 'true'
  rm -f "$FIX/ai/plan.jsonl"; : > "$CLAUDE_LOG"; : > "$GH_LOG"
  rc=0; out=$(bash "$BT" 911 2>&1) || rc=$?
  want_in "plan runs straight after quick, in this run" '^quick plan' "$(tr '\n' ' ' < "$CLAUDE_LOG")"
  want_in "the run says it went to the full route from plan, with the reason" '↑ #911 route=full from plan: the session judged it not a quick change before editing anything: It needs a new owed-row table' "$out"
  want_not_in "the quick step asked nothing" 'quick asked' "$out"
  want "quick is not left as a finished step of the full route" "start,size" "$(driver_state_get 911 'done|join(",")')"
  want "the record says route=full" full "$(driver_state_get 911 route)"
  WT911=$(driver_state_get 911 worktree); fixture_path WT911 "$FIX"
  want "no ref is written" "" "$(git -C "$WT911" for-each-ref refs/driver/quick/)"
  want_in "the brief the plan step read carries the reason" 'the session judged it not a quick change before editing anything: It needs a new owed-row table' "$(cat "$FIX/claude-stdin-plan.txt" 2>/dev/null)"
fi

if suite_case "not quick after committing: the oversized-diff path, its work kept"; then
  tree 903
  fix_ai quick "$NOT_QUICK" "$SKILL"
  do_step quick 'printf "{ \"lint\": \"strict\" }\n" > config/app.json; git add -A; git commit -qm "chore(config): a start (#903)"'
  rc=0; out=$(driver_step_quick 903 2>&1) || rc=$?
  want "it moves up" "$DRIVER_E_UPSIZE" "$rc"
  want "the attempt is kept at its ref" '{ "lint": "strict" }' "$(git -C "$FIX/wt903" show refs/driver/quick/903:config/app.json 2>/dev/null)"
  want "the branch is back at its cut" "$CUT" "$(git -C "$FIX/wt903" rev-parse HEAD)"
  B=$(cat "$(driver_state_get 903 run_brief)" 2>/dev/null)
  want_in "the brief says where the attempt is" 'kept off the branch at refs/driver/quick/903' "$B"
  want_in "and the session's reason" 'judged it not a quick change: It needs a new owed-row table' "$B"
  want_not_in "it is not told it edited nothing" 'before editing anything' "$B"
fi

if suite_case "not quick with an oversized commit: the diff's own reason leads"; then
  tree 904
  fix_ai quick "$NOT_QUICK" "$SKILL"
  do_step quick 'for f in a b c d; do echo $f > doc-$f.md; done; git add -A; git commit -qm "docs: four (#904)"'
  rc=0; out=$(driver_step_quick 904 2>&1) || rc=$?
  want "it moves up" "$DRIVER_E_UPSIZE" "$rc"
  want_in "saying what the diff is" 'the change touches 4 files, more than a quick change' "$(driver_state_get 904 quick_fallback)"
  want_in "and what the session said" 'the session judged it not a quick change: It needs' "$(driver_state_get 904 quick_fallback)"
  want_in "the work is kept" 'doc-a.md' "$(git -C "$FIX/wt904" diff --name-only "$CUT" refs/driver/quick/904 2>/dev/null)"
fi

if suite_case "not quick with an uncommitted edit: refused as any uncommitted change is, the edit left in the tree"; then
  tree 905
  fix_ai quick "$NOT_QUICK" "$SKILL"
  do_step quick 'printf "{ \"lint\": \"strict\" }\n" > config/app.json'
  rc=0; out=$(driver_step_quick 905 2>&1) || rc=$?
  want "it is refused" "$DRIVER_E_REFUSED" "$rc"
  want_in "naming the file" 'left changes uncommitted — config/app.json' "$out"
  want "the route is not changed" quick "$(driver_state_get 905 route)"
  want "the edit is still in the tree" '{ "lint": "strict" }' "$(cat "$FIX/wt905/config/app.json")"
  tree 906
  do_step quick 'echo draft > notes-new.md'
  rc=0; out=$(driver_step_quick 906 2>&1) || rc=$?
  want "a new file it left behind is an edit too" "$DRIVER_E_REFUSED" "$rc"
  want_in "named" 'left changes uncommitted — notes-new.md' "$out"
  want "and the route is not changed" quick "$(driver_state_get 906 route)"
fi

if suite_case "a ticket already moved up from quick cannot say not quick again"; then
  tree 907
  driver_state_set 907 quick_fallback "the change touches 6 files, more than a quick change (3)"
  fix_ai quick "$NOT_QUICK" "$SKILL"; do_step quick 'true'
  rc=0; out=$(driver_step_quick 907 2>&1) || rc=$?
  want "it is refused, not moved up again" "$DRIVER_E_REFUSED" "$rc"
  want_in "saying it was moved up once already" 'already moved up from quick once' "$out"
  want_in "the park note carries both reasons" 'not-quick \(It needs a new owed-row table.*the change touches 6 files' "$(driver_state_get 907 park_note)"
  want "the route is not changed" quick "$(driver_state_get 907 route)"
  want "and no brief for the full route is written" "" "$(driver_state_get 907 run_brief)"
fi

if suite_case "an edited answer and a question are what they were"; then
  tree 908
  fix_ai quick "$(jq -c . "$DRIVER_BRIEFS/examples/quick.valid.json")" "$SKILL"; do_step quick 'true'
  rc=0; out=$(driver_step_quick 908 2>&1) || rc=$?
  want "edited with no commit is still refused" "$DRIVER_E_REFUSED" "$rc"
  want_in "in the same words" "answered 'edited' and committed nothing" "$out"
  tree 909
  fix_ai quick "$(jq -c . "$DRIVER_BRIEFS/examples/quick.valid-park.json")" "$SKILL"
  rc=0; out=$(driver_step_quick 909 2>&1) || rc=$?
  want "a question is still a question" "$DRIVER_E_QUESTION" "$rc"
  tree 910
  fix_ai quick "$(jq -c '.question = "Can this go to the full route?"' <<<"$NOT_QUICK")" "$SKILL"
  rc=0; out=$(DRIVER_SCHEMA_REASKS=0 driver_step_quick 910 2>&1) || rc=$?
  want "not quick beside a question is a question: it does not move up" "$DRIVER_E_QUESTION" "$rc"
  want "and the route is not changed" quick "$(driver_state_get 910 route)"
fi

if suite_case "the session is offered the outcome by the schema it is bound to"; then
  S=$(jq -f "$HERE/../prompt-schema.jq" "$DRIVER_SCHEMAS/quick.json")
  want_in "status lists not-quick" 'not-quick' "$(jq -r '.properties.status.enum | join(" ")' <<<"$S")"
  want_in "notQuick says it is for nothing edited" 'before any file was edited or committed' "$(jq -r '.properties.notQuick.description' <<<"$S")"
  want_in "the brief's generated list names it" '`status` \(required\): one of "edited", "park", "not-quick"' "$(cat "$DRIVER_BRIEFS/quick.md")"
fi

if suite_case "not quick, nothing edited, no Skill called: moved up, not parked by the skill check (#887)"; then
  tree 921
  fix_ai quick "$NOT_QUICK" "architecture"; do_step quick 'true'
  rc=0; out=$(driver_step_quick 921 2>&1) || rc=$?
  want "it moves up rather than parking for the skill" "$DRIVER_E_UPSIZE" "$rc"
  want "the route is full" full "$(driver_state_get 921 route)"
  want_not_in "the skill check did not park it" 'run log does not contain any of those Skill calls' "$out"
  printf '%s\n' "$out" | head -8 >&2; git -C "$FIX/wt921" status --porcelain >&2
  want_in "and says why it let it through" 'answered not-quick and touched nothing' "$out"
fi

if suite_case "not quick with a commit and no Skill called: still parked by the skill check"; then
  tree 922
  fix_ai quick "$NOT_QUICK" "architecture"
  do_step quick 'printf "{ \"lint\": \"strict\" }\n" > config/app.json; git add -A; git commit -qm "chore(config): a start (#922)"'
  rc=0; out=$(driver_step_quick 922 2>&1) || rc=$?
  want "it parks for the skill" "$DRIVER_E_NO_SKILL" "$rc"
  want_in "naming the skill it skipped" 'run log does not contain any of those Skill calls' "$out"
fi

suite_end "$FAILED"
