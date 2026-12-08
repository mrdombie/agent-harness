#!/usr/bin/env bash
# Self-test for whole-set-once.sh: a build, fix or quick session's run of one of the
# project's gate commands, or of a test runner with nothing named, is refused and told
# to run its own test file; a run that names a test file, and every session that is not
# a driver's writing step, is left alone.
# Run: bash "$0"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
H="$(cd "$(dirname "$0")" && pwd)/whole-set-once.sh"; fail=0
TMP=$(mktemp -d); on_exit_keep_status 'rm -rf "$TMP"'
CFG="$TMP/project.json"
cat > "$CFG" <<'JSON'
{ "gates": { "localOnly": true,
    "local": ["npm run lint:changed", "npm run typecheck:changed", "npm run test:own", "bash scripts/check-all.sh"],
    "changed": ["npm run lint:changed", "npm run test:changed"],
    "prePush": "npm run verify:push",
    "ratchets": [{ "check": "check:clones", "tighten": "bash scripts/check-all.sh --update" }] },
  "tests": { "patterns": ["*.test.ts", "*.check.sh"] } }
JSON

# hook_cfg <driver run or ""> <config> <command> — the hook's output for one Bash call.
hook_cfg() {
  local p; p=$(jq -nc --arg c "$3" '{tool_name:"Bash",tool_input:{command:$c}}')
  if [ -n "$1" ]; then printf '%s' "$p" | env -u HARNESS_CFG_PATH -u CLAUDE_PROJECT_DIR HARNESS_DRIVER_RUN="$1" HARNESS_STEP_CFG="$2" bash "$H"
  else printf '%s' "$p" | env -u HARNESS_DRIVER_RUN -u HARNESS_CFG_PATH -u CLAUDE_PROJECT_DIR HARNESS_STEP_CFG="$2" bash "$H"; fi
}
RUN="812:build"   # the session under test; "" is no driver step
USE="$CFG"        # the config it is handed
deny()  { o=$(hook_cfg "$RUN" "$USE" "$1"); if grep -q '"deny"' <<<"$o"; then echo "ok   deny  ${2:-$1}"; else echo "FAIL deny  ${2:-$1} — $o"; fail=1; fi; }
allow() { o=$(hook_cfg "$RUN" "$USE" "$1"); if [ -z "$o" ]; then echo "ok   allow ${2:-$1}"; else echo "FAIL allow ${2:-$1} — $o"; fail=1; fi; }
says()  { o=$(hook_cfg "$RUN" "$USE" "$1" | jq -r '.hookSpecificOutput.permissionDecisionReason' 2>/dev/null); if grep -qF -- "$2" <<<"$o"; then echo "ok   says  $3"; else echo "FAIL says  $3 — $o"; fail=1; fi; }

if suite_case "a build session and a gate command"; then
  deny  'npm run test:own'
  deny  'npm run lint:changed'
  deny  'npm run typecheck:changed'                 "a type check is a gate command too"
  deny  'npm run test:changed'                      "a gates.changed command the local list leaves out"
  deny  'npm run verify:push'                       "gates.prePush"
  deny  'bash scripts/check-all.sh'                 "a gate that is not a package script"
  deny  'cd /srv/wt && npm run test:own 2>&1 | tail -20' "second in a chain, piped to tail"
  deny  'npm run -s test:own'                       "the same script with -s"
  deny  'pnpm run test:own'                         "the same script through another package manager"
  deny  'npm run test:own -- --reporter=dot'        "the gate with only options after it"
  deny  'npm run lint:changed -- src/a.ts'          "a gate given a file that is not a test file"
  deny  'CI=1 npm run test:own'                     "behind a setting"
  deny  'bash "/opt/kit/scripts/machine-gate.sh" run -- npm run test:own' "through the machine gate"
  deny  'bash /opt/kit/scripts/machine-gate.sh run --max 600 -- npm run typecheck:changed' "through the machine gate with --max"
  deny  'timeout 600 npm run test:own'              "behind timeout"
  deny  "bash -c 'cd /srv/wt && npm run test:own'"  "inside bash -c"
  deny  'eval "npm run test:own"'                   "inside eval"
  allow 'bash scripts/check-all.sh --update'        "a ratchet's lowering command, as gates.ratchets names it"
  deny  'bash scripts/check-all.sh --all'           "the same gate with any other option"
  says  'npm run -s test:own' '`npm run test:own`, one of this project'"'"'s gate commands' "the refusal names the gate"
  says  'npm run test:own' 'only the test file its own task or finding names' "the refusal says what to run instead"
  says  'npm run test:own' 'The driver runs this project'"'"'s whole set of checks once' "the refusal says the driver runs the whole set once"
fi

if suite_case "the loop over the gates"; then
  deny  'for c in lint:changed typecheck:changed format:changed test:own check:kit; do npm run -s $c || echo "RED $c"; done' "npm run \$c over the gates' script names"
  deny  'for c in lint:changed test:own; do
  npm run -s "$c" > "$TMPDIR/$c.log" 2>&1 || echo RED
done'                                               "the same loop on several lines"
  deny  'for c in "npm run lint:changed" "npm run test:own"; do $c; done' "whole gate commands run from a variable"
  # The project's config under another name here: the write guard judges an unmerged
  # test that names the real file, and the hook reads the jq path, not the file name.
  deny  "jq -r '.gates.local[]' .claude/project.json | while read -r c; do \$c; done" "the gate list read out of the config and run"
  deny  "jq -r '.gates.local[]' .claude/project.json | bash" "the gate list piped to a shell"
  deny  "jq -r '.gates.local[]' .claude/project.json | xargs -I{} sh -c '{}'" "the gate list handed to xargs"
  allow "jq -r '.gates.local[]' .claude/project.json" "reading the gate list is not running it"
  allow 'for f in a.test.ts b.test.ts; do npx vitest run "$f"; done' "a loop over named test files"
  allow 'for s in build docs; do npm run $s; done'  "a loop over scripts that are no gate"
  allow 'grep -rl "config.gates" src | xargs grep -n retry' "another name that ends in .gates is not the gate list"
fi

if suite_case "a test runner with nothing named"; then
  deny  'npx vitest run'
  deny  'vitest'
  deny  './node_modules/.bin/vitest run --reporter dot' "a reporter is not a test file"
  deny  'npx jest --coverage'
  deny  'npm test'
  deny  'npm t'
  deny  'pnpm test'
  deny  'python3 -m pytest -q'
  deny  'npx playwright test'
  says  'npx vitest run' 'names no test file' "the refusal says nothing was named"
fi

if suite_case "a run that names its test file is never refused"; then
  allow 'npx vitest run src/posts/schedule.test.ts'
  allow 'npx vitest run src/posts/schedule.test.ts -t "moves a booked post"'
  allow 'npx vitest related src/posts/schedule.ts --run'
  allow 'npx jest src/a.test.ts'
  allow 'npm test -- src/a.test.ts'
  allow 'npm run test:own -- src/posts/schedule.test.ts' "the gate's own test command, given one test file"
  allow 'npm run test:own -- scripts/x.check.sh'    "a test file by the project's own tests.patterns"
  allow 'bash driver/tests/build.test.sh'           "a shell test file run by itself"
  allow 'bash "/opt/kit/scripts/machine-gate.sh" run -- npx vitest run src/a.test.ts' "one test file through the machine gate"
  allow 'python3 -m pytest tests/test_schedule.py'
  allow 'npx playwright test e2e/login.spec.ts'
  allow 'npx vitest --version'
fi

if suite_case "words about a gate are not a run of it"; then
  allow 'echo "npm run test:own is the driver'"'"'s"'
  allow 'git commit -m "fix: npm run test:own passes"'
  allow 'grep -n "test:own" package.json'
  allow "cat > notes.md <<'EOF'
npm run test:own
EOF"                                                 "a heredoc body"
  allow 'npm run build'
  allow 'npm run test:one-file'                     "a script whose name only starts like a gate's"
  allow 'git status && git diff --stat'
fi

if suite_case "a fix session and a quick session are held the same"; then
  RUN="812:fix"
  deny  'npm run test:own'                          "fix: the whole set"
  deny  'npm run typecheck:changed'                 "fix: a gate command"
  allow 'npx vitest run src/a.test.ts'              "fix: one test file"
  RUN="812:quick"
  deny  'npm run test:own'                          "quick: the whole set"
  allow 'npx vitest run src/a.test.ts'              "quick: one test file"
  RUN="812:build"
fi

if suite_case "every other session is left alone"; then
  RUN=""
  allow 'npm run test:own'                          "no driver step: a person's terminal"
  allow 'npx vitest run'                            "no driver step: a bare runner"
  for s in self-check review plan compare ship attest-ui-gate; do
    RUN="812:$s"
    allow 'npm run test:own'                        "the $s step"
  done
  RUN="812:build"
fi

if suite_case "the project's config"; then
  USE="$TMP/none.json"
  allow 'npm run test:own'                          "no config: a script nothing names as a gate is not judged"
  deny  'npx vitest run'                            "no config: a bare runner is still refused"
  # The flat name-to-command map, when the project has neither list.
  printf '{"gates":{"lint":"make lint","test":"make test","localOnly":false,"ratchets":[]}}\n' > "$TMP/flat.json"
  USE="$TMP/flat.json"
  deny  'make test'                                 "the flat map's command"
  allow 'make build'                                "another target"
  USE="$CFG"
  # Without HARNESS_STEP_CFG the config the session's own tools read is used.
  o=$(jq -nc '{tool_name:"Bash",tool_input:{command:"npm run test:own"}}' | env -u HARNESS_STEP_CFG -u CLAUDE_PROJECT_DIR HARNESS_DRIVER_RUN=812:build HARNESS_CFG_PATH="$CFG" bash "$H")
  if grep -q '"deny"' <<<"$o"; then echo "ok   deny  HARNESS_CFG_PATH's config"; else echo "FAIL HARNESS_CFG_PATH's config — $o"; fail=1; fi
fi

if suite_case "it is registered for every Bash call"; then
  if jq -e '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command] | any(test("/hooks/whole-set-once\\.sh$"))' \
    "$(dirname "$H")/hooks.json" >/dev/null; then echo "ok   hooks.json runs it on Bash"; else echo "FAIL hooks.json does not run it"; fail=1; fi
fi

suite_end "$fail"
