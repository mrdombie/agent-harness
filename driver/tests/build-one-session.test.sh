#!/usr/bin/env bash
# build-one-session.test.sh — one session builds the whole plan (the owner, 2026-12-07).
# The first task starts the session with the ticket, the whole plan and the facts; every
# later task is sent into that same session, and each is still its own call, its own
# validated answer and its own record. A second session starts only when the first one's
# own context says it is full, or it cannot be resumed, and it is told what is built.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../steps/plan.sh" || exit 1
. "$HERE/../steps/build.sh" || exit 1
BRIEF_BODY='WHOLE-BRIEF The ticket: {{TICKET}} The plan: {{PLAN}} Where it stands: {{BUILT}} The task: {{PLAN_TASK}} Last try: {{LAST_TRY}}'
fix_brief plan superpowers:writing-plans
fix_brief build superpowers:test-driven-development "$BRIEF_BODY"

# A model that says which session each call ran in. A call with no --resume STARTS a
# session (s<n>) and calls the Skill; a resumed one keeps its session and does not call
# it again, as a real resumed session does not. What each call was sent is kept as
# $FIX/sent.<n>. Per call n, all optional:
#   $FIX/ctx.<n>      the context sizes its turns report, space-separated (default 1000)
#   $FIX/compact.<n>  "<pre> <post>": its harness compacted the context in this call
#   $FIX/window       the context window the result reports for the session's model
#   $FIX/resume-dies  every resume fails the way an unknown session id does
write_model() { # <bin dir>
cat > "$1/claude" <<'SH'
#!/usr/bin/env bash
step=""; prev=""; sid=""
for a in "$@"; do
  case "$prev" in --name) step="$a" ;; --resume) sid="$a" ;; esac
  prev="$a"
done
printf '%s\n' "$step" >> "$CLAUDE_LOG"
if [ "$step" != build ]; then
  perl -e 'eval { local $SIG{ALRM} = sub { die }; alarm 5; print while <STDIN>; alarm 0 }' > /dev/null 2>&1 || true
  cat "$FIX/ai/$step.jsonl"; exit 0
fi
n=$(( $(cat "$FIX/nth.build" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/nth.build"
perl -e 'eval { local $SIG{ALRM} = sub { die }; alarm 5; print while <STDIN>; alarm 0 }' \
  > "$FIX/sent.$n" 2>/dev/null || true
if [ -n "$sid" ] && [ -f "$FIX/resume-dies" ]; then
  printf 'resume %s died\n' "$sid" >> "$FIX/calls.log"; echo "No conversation found with session ID: $sid" >&2; exit 1
fi
if [ -n "$sid" ]; then printf 'resume %s\n' "$sid" >> "$FIX/calls.log"
else
  sid="s$n"; printf 'start %s\n' "$sid" >> "$FIX/calls.log"
  jq -nc --arg s "$sid" '{type:"system", subtype:"init", session_id:$s, model:"model-x", tools:["Skill"], skills:["superpowers:test-driven-development"]}'
  jq -nc --arg s "$sid" '{type:"assistant", session_id:$s, message:{content:[{type:"tool_use", name:"Skill", input:{skill:"superpowers:test-driven-development"}}]}}'
fi
for c in $(cat "$FIX/ctx.$n" 2>/dev/null || echo 1000); do
  jq -nc --arg s "$sid" --argjson c "$c" '{type:"assistant", session_id:$s, message:{content:[], usage:{input_tokens:$c}}}'
done
if [ -f "$FIX/compact.$n" ]; then
  read -r pre post < "$FIX/compact.$n"
  jq -nc --arg s "$sid" --argjson pre "$pre" --argjson post "$post" \
    '{type:"system", subtype:"compact_boundary", session_id:$s, compact_metadata:{trigger:"auto", pre_tokens:$pre, post_tokens:$post}}'
fi
a=$(head -1 "$FIX/answers" 2>/dev/null); sed -i.bak 1d "$FIX/answers" 2>/dev/null
# As the real CLI reports it: the cost is the session's running total, and each result
# says what it added. Every call here adds 2.
total=$(( $(cat "$FIX/cost.$sid" 2>/dev/null || echo 0) + 2 )); echo "$total" > "$FIX/cost.$sid"
jq -nc --arg s "$sid" --arg r "$a" --argjson w "$(cat "$FIX/window" 2>/dev/null || echo 0)" --argjson total "$total" \
  '{type:"result", subtype:"success", is_error:false, session_id:$s, result:$r, structured_output:($r | try fromjson catch null),
    total_cost_usd: $total, model_usage_since_last_result: {"model-x": {costUSD: 2}}}
   + (if $w > 0 then {modelUsage: {"model-x": {contextWindow: $w}, "model-small": {contextWindow: 9}}} else {} end)'
SH
chmod +x "$1/claude"
}
write_model "$BIN"

plan_of() { # <tasks> — that many behaviours, one task each
  jq -nc --argjson n "$1" '{step:"plan",skills:["superpowers:writing-plans"],status:"planned",designSource:"ticket-body",
    premise:{verdict:"still-true",evidence:"a.sh:1"},
    features:[range($n) | {id:"F\(. + 1)",behaviour:"behaviour \(. + 1)",steps:["step \(. + 1)"],test:"f\(. + 1).test.sh",passes:false}],
    tasks:[range($n) | {item:"F\(. + 1)",title:"task F\(. + 1)",files:[{path:"f\(. + 1).txt",action:"modify"}],tests:[{file:"f\(. + 1).test.sh",behaviour:"b",redWhen:"r"}]}]}'
}
COMMITS=0
commits() { # <test file> [one-commit] — a test commit then its change, or both in one commit; sets TS and IS
  COMMITS=$((COMMITS+1))
  printf '#!/usr/bin/env bash\ngrep -q yes c%s.txt\n' "$COMMITS" > "$REPO/$1"
  if [ -z "${2:-}" ]; then git -C "$REPO" add -A; git -C "$REPO" commit -qm "test: $1"; TS=$(git -C "$REPO" rev-parse HEAD); fi
  printf 'yes\n' > "$REPO/c$COMMITS.txt"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "feat: $1"; IS=$(git -C "$REPO" rev-parse HEAD)
  [ -z "${2:-}" ] || TS=$IS
}
answer() { # <title> <test-file> — the next build call's answer, from TS and IS
  jq -nc --arg f "$2" --arg t "$TS" --arg i "$IS" --arg k "$1" '{step:"build",skills:["superpowers:test-driven-development"],status:"built",task:$k,
      testFirst:{test:{file:$f,behaviour:"b",redWhen:"r"},command:("bash " + $f),testCommit:$t,implCommit:$i,failedBefore:true,redOutput:"FAIL",passedAfter:true,greenOutput:"PASS"},
      changed:[{path:"a.txt",action:"modify"}],changelog:{skipped:"a test change"}}' >> "$FIX/answers"
}
asks() { # <title> — the next build call asks a question in place of building
  jq -nc --arg k "$1" '{step:"build",skills:["superpowers:test-driven-development"],status:"park",task:$k,question:"which of the two?",questionKind:"other",questionFor:"pm"}' >> "$FIX/answers"
}
start() { # <ticket> <tasks> — a fresh ticket planned, each task committed and its answer queued
  fix_issue "$1" OPEN "status:claimed"; driver_state_init "$1" --worktree "$REPO" --repo "$REPO"
  fix_ai plan "$(plan_of "$2")" superpowers:writing-plans
  rm -f "$FIX"/nth.* "$FIX"/ctx.* "$FIX"/compact.* "$FIX"/sent.* "$FIX"/cost.* "$FIX/window" "$FIX/resume-dies" "$FIX/calls.log" "$FIX/answers"
  RC=0; OUT=$(driver_step_plan "$1" 2>&1) || RC=$?
  local n; for n in $(seq 1 "$2"); do
    commits "f$n.test.sh" "${ONE_COMMIT:+$([ "$ONE_COMMIT" = "$n" ] && echo y)}"
    eval "TS_$n=\$TS IS_$n=\$IS"
    if [ "${ASKS:-}" = "$n" ]; then asks "task F$n"; else answer "task F$n" "f$n.test.sh"; fi
  done
}
build() { export DRIVER_TICKET="$1"; RC=0; : > "$CLAUDE_LOG"; OUT=$(driver_step_build "$1" 2>&1) || RC=$?; }
calls() { tr '\n' ',' < "$FIX/calls.log" | sed 's/,$//'; }
starts() { grep -c '^start ' "$FIX/calls.log"; }
steps() { printf '%s' "$(driver_state_dir "$1")/steps"; }
passes() { jq -r '[.items[].passes | tostring] | join(" ")' "$(driver_state_dir "$1")/features.json"; }
short() { printf '%s' "$1" | cut -c1-8; }

if suite_case "three tasks: one session start, three answers, three records"; then
  start 401 3
  build 401
  want "the build finishes"                         "0" "$RC"
  want "exactly one session is started"             "1" "$(starts)"
  want "  and the other two tasks go on in it"      "start s1,resume s1,resume s1" "$(calls)"
  want "three calls, one a task"                    "3" "$(grep -c . "$CLAUDE_LOG")"
  want "three answers, each its own task"           "task F1|task F2|task F3" "$(for n in 1 2 3; do jq -r .task "$(steps 401)/build-task-$n.json"; done | paste -sd'|' -)"
  want "three records, each its own two commits"    "$TS_1 $IS_1|$TS_2 $IS_2|$TS_3 $IS_3" "$(for n in 1 2 3; do jq -r '.commits | join(" ")' "$(steps 401)/build-task-$n.proved"; done | paste -sd'|' -)"
  want "the run's list of answers holds all three"  "3" "$(grep -c . "$(steps 401)/build.all.json")"
  want "every item passes"                          "true true true" "$(passes 401)"
  want "each report is read against the branch"     "3" "$(printf '%s\n' "$OUT" | grep -c 'reported red at .*, then green at')"
  want_in "the session starts with the ticket"      'The ticket: .*spec' "$(tr '\n' ' ' < "$FIX/sent.1")"
  want "  and the whole plan, every task of it"     "3" "$(grep -o '"title": "task F[123]"' "$FIX/sent.1" | sort -u | grep -c .)"
  want_in "  and the one task to build first"       'The task: \{ *"item": "F1"' "$(tr '\n' ' ' < "$FIX/sent.1")"
  want_in "the next task is sent into the session"  '"title": "task F2"' "$(cat "$FIX/sent.2")"
  want_not_in "  never the whole brief again"       'WHOLE-BRIEF' "$(cat "$FIX/sent.2" "$FIX/sent.3")"
  want_in "  told what of the plan is built"        "1\\. task F1: built \\(commits $(short "$TS_1"), $(short "$IS_1")\\)" "$(cat "$FIX/sent.2")"
  want_in "  and the third is told of both"         "2\\. task F2: built \\(commits $(short "$TS_2"), $(short "$IS_2")\\)" "$(cat "$FIX/sent.3")"
  want_in "it says the task went on in the session" 'task 2 goes on in the same session as task 1' "$OUT"
  want "a resumed call's log is its own transcript" "1" "$(grep -c '"type":"result"' "$(steps 401)/build-task-3.log")"
  want "  and its own usage is recorded"            "1" "$(jq -r '.usage["build-task-3"] | length' "$(driver_state_dir 401)/state.json")"
  want "each call's cost is what it added, not the session's running total" "2 2 2 6" "$(jq -r '[(.usage | to_entries[] | select(.key | startswith("build-task-")) | .value[].cost), .spend] | map(tostring) | join(" ")' "$(driver_state_dir 401)/state.json")"
fi

if suite_case "no count decides: eight tasks are one session"; then
  start 402 8
  build 402
  want "one start, seven go on"                     "0 1 7" "$RC $(starts) $(grep -c '^resume s1$' "$FIX/calls.log")"
  want "eight records"                              "8" "$(ls "$(steps 402)"/build-task-*.proved | grep -c .)"
fi

if suite_case "a refused answer goes back into the same session"; then
  ONE_COMMIT=2 start 403 3
  build 403
  want "the build is sent back"                     "$DRIVER_E_REWORK" "$RC"
  want "  in one session all the same"              "start s1,resume s1,resume s1" "$(calls)"
  want "  with the other two recorded"              "true false true" "$(passes 403)"
  want_in "the third task is told the second was sent back" '2\. task F2: sent back \(the test and the change are the same commit' "$(cat "$FIX/sent.3")"
  commits f2.test.sh; answer "task F2" f2.test.sh
  build 403
  want "the second pass finishes"                   "0" "$RC"
  want "  the refused task went back into session s1, no new one" "1 start s1,resume s1,resume s1,resume s1" "$(starts) $(calls)"
  want_in "  told why it was sent back"             'Why the last try at this task was sent back: the test and the change are the same commit' "$(cat "$FIX/sent.4")"
  want_in "  and given the task again"              '"title": "task F2"' "$(cat "$FIX/sent.4")"
  want "  and every item passes"                    "true true true" "$(passes 403)"
fi

if suite_case "the last task refused goes back into the session its own log ended in"; then
  ONE_COMMIT=3 start 414 3
  build 414
  want "the build is sent back"                     "$DRIVER_E_REWORK $(calls)" "$RC start s1,resume s1,resume s1"
  commits f3.test.sh; answer "task F3" f3.test.sh
  build 414
  want "the second pass finishes in session s1"     "0 1 start s1,resume s1,resume s1,resume s1" "$RC $(starts) $(calls)"
  want "  and every item passes"                    "true true true" "$(passes 414)"
fi

if suite_case "an interrupted build resumes at the next task, in the same session"; then
  ASKS=2 start 404 3
  build 404
  want "the build stops on task 2's question"       "$DRIVER_E_QUESTION" "$RC"
  want "  task 1 is on record, task 2 is not"       "yes no" "$([ -s "$(steps 404)/build-task-1.proved" ] && echo yes) $([ -s "$(steps 404)/build-task-2.proved" ] && echo yes || echo no)"
  commits f2.test.sh; answer "task F2" f2.test.sh; mv "$FIX/answers" "$FIX/answers.q"; { tail -1 "$FIX/answers.q"; sed -n 1p "$FIX/answers.q"; } > "$FIX/answers"
  build 404
  want "the next run finishes"                      "0" "$RC"
  want_in "  task 1 is not built again"             'build task F1 .*kept: reported on an earlier pass' "$OUT"
  want "  tasks 2 and 3 go on in session s1"        "1 start s1,resume s1,resume s1,resume s1" "$(starts) $(calls)"
  want "  all three recorded"                       "true true true" "$(passes 404)"
fi

if suite_case "interrupted, and the session is gone: a new one is told what is built"; then
  ASKS=2 start 405 3
  build 405
  commits f2.test.sh; answer "task F2" f2.test.sh; mv "$FIX/answers" "$FIX/answers.q"; { tail -1 "$FIX/answers.q"; sed -n 1p "$FIX/answers.q"; } > "$FIX/answers"
  : > "$FIX/resume-dies"; build 405; rm -f "$FIX/resume-dies"
  want "the next run finishes"                      "0" "$RC"
  want_in "  it says the session could not be resumed" 'could not be resumed' "$OUT"
  want "  each task whose session is gone starts one, never a lost task" "start s1,resume s1,resume s1 died,start s4,resume s4 died,start s6" "$(calls)"
  want_in "  the new session is given the whole brief" 'WHOLE-BRIEF' "$(cat "$FIX/sent.4")"
  want_in "  told task 1 is built, with its commits" "1\\. task F1: built \\(commits $(short "$TS_1"), $(short "$IS_1")\\)" "$(cat "$FIX/sent.4")"
  want_in "  and which task it builds"              'The task: \{ *"item": "F2"' "$(tr '\n' ' ' < "$FIX/sent.4")"
  want "  all three recorded"                       "true true true" "$(passes 405)"
fi

if suite_case "the hand-over fires when compaction no longer makes room"; then
  start 406 4
  echo "117000 80000" > "$FIX/compact.2"
  build 406
  want "the build finishes"                         "0" "$RC"
  want "a second session starts at the task after"  "start s1,resume s1,start s3,resume s3" "$(calls)"
  want_in "  it says what the session's context said" 'task 3 starts a new session: .*compacted at 117000 tokens and still held 80000' "$OUT"
  want_in "  the second session is given the whole brief" 'WHOLE-BRIEF' "$(cat "$FIX/sent.3")"
  want_in "  told tasks 1 and 2 are built, with their commits" "1\\. task F1: built \\(commits $(short "$TS_1"), $(short "$IS_1")\\).*2\\. task F2: built \\(commits $(short "$TS_2"), $(short "$IS_2")\\)" "$(tr '\n' ' ' < "$FIX/sent.3")"
  want_in "  and that task 4 is not built yet"      '4\. task F4: not built yet' "$(cat "$FIX/sent.3")"
  want "  all four recorded"                        "true true true true" "$(passes 406)"
  start 407 4
  echo "117000 20000" > "$FIX/compact.2"
  build 407
  want "a compaction that made room hands nothing over" "0 start s1,resume s1,resume s1,resume s1" "$RC $(calls)"
fi

if suite_case "the hand-over fires when the window has no room for another task"; then
  start 408 4
  echo 200000 > "$FIX/window"; echo "100000 180000 180000" > "$FIX/ctx.2"
  build 408
  want "a second session starts at the task after"  "0 start s1,resume s1,start s3,resume s3" "$RC $(calls)"
  want_in "  it says what the session's context said" 'task 3 starts a new session: .*180000 of its 200000 tokens' "$OUT"
  start 409 4
  echo 200000 > "$FIX/window"; echo "100000 120000 120000" > "$FIX/ctx.2"
  build 409
  want "room for another task like the last hands nothing over" "0 start s1,resume s1,resume s1,resume s1" "$RC $(calls)"
  start 410 4
  echo "100000 990000 990000" > "$FIX/ctx.2"
  build 410
  want "a size with no limit to hold it against hands nothing over" "0 start s1,resume s1,resume s1,resume s1" "$RC $(calls)"
fi

if suite_case "a plan written again starts a session of its own"; then
  start 411 2
  build 411
  want "the first plan builds in one session"       "0 start s1,resume s1" "$RC $(calls)"
  jq '.tasks[1].title = "task F2 again"' "$(steps 411)/plan.json" > "$FIX/p.json" && mv "$FIX/p.json" "$(steps 411)/plan.json"
  commits f2.test.sh; answer "task F2 again" f2.test.sh
  build 411
  want "the changed task is built in a new session, told of the new plan" "0 start s1,resume s1,start s3" "$RC $(calls)"
  want_in "  whole"                                 '"title": "task F2 again"' "$(cat "$FIX/sent.3")"
fi

if suite_case "a branch that no longer holds what the session built starts a session of its own"; then
  BASE=$(git -C "$REPO" rev-parse HEAD)
  ASKS=2 start 415 3
  build 415
  want "the build stops on task 2's question"       "$DRIVER_E_QUESTION start s1,resume s1" "$RC $(calls)"
  git -C "$REPO" reset -q --hard "$BASE"
  rm -f "$FIX/answers"; for n in 1 2 3; do commits "f$n.test.sh"; answer "task F$n" "f$n.test.sh"; done
  build 415
  want "the branch cut again is built by a new session, from task 1" "0 start s1,resume s1,start s3,resume s3,resume s3" "$RC $(calls)"
  want_in "  told nothing is built"                 '1\. task F1: this task.*2\. task F2: not built yet' "$(tr '\n' ' ' < "$FIX/sent.3")"
fi

if suite_case "plant: a session a task again, and the count goes red"; then
  KIT="$FIX/kit"; rm -rf "$KIT"; mkdir -p "$KIT"
  cp -R "$ROOT/driver" "$ROOT/scripts" "$ROOT/swarm" "$ROOT/shared" "$ROOT/briefs" "$ROOT/hooks" "$KIT/"
  kit_build() { # <ticket> — the copy's build step; prints how many sessions it started
    bash -c 'unset DRIVER_DIR DRIVER_HOME KIT_ROOT HARNESS_KIT_ROOT; export DRIVER_TICKET="$2"
      . "$1/driver/driver-env.sh" && . "$1/driver/state.sh" && . "$1/driver/steps/build.sh" && driver_step_build "$2"' _ "$KIT" "$1" >/dev/null 2>&1
    grep -c '^start ' "$FIX/calls.log"
  }
  start 412 3
  want "the copy of the kit, as it ships: one session starts" "1" "$(kit_build 412)"
  if python3 -I -c 'import sys; p, l = sys.argv[1:3]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, "", 1)); sys.exit(0 if n == 1 else 1)' \
       "$KIT/driver/steps/build.sh" ' ${cont:+--continue "$cont" --next "$next"}'; then
    start 413 3
    want "planted (each task's call no longer goes on in the session): three sessions start" "3" "$(kit_build 413)"
  else
    bad "the plant did not land: the build step's call is not written as this suite expects"
  fi
fi

suite_end "$FAILED"
