#!/usr/bin/env bash
# Self-test for no-repo-wide-format.sh — the formatter half and the
# whole-app-check half, each with the allow case that proves it discriminates.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
D="$(cd "$(dirname "$0")" && pwd)"; H="$D/no-repo-wide-format.sh"; fail=0
TMP=$(mktemp -d); on_exit_keep_status 'rm -rf "$TMP"'
# A package.json whose plain names are WHOLE-APP, so `full()` answers truthfully
# rather than on whatever repo the suite happens to run in.
cat > "$TMP/package.json" <<'PKG'
{"scripts":{"lint":"eslint .","typecheck":"tsc -b","test":"vitest run",
            "lint:changed":"sh s.sh","typecheck:changed":"sh s.sh","test:changed":"sh s.sh"}}
PKG

run(){ ( cd "$TMP"; printf '{"tool_input":{"command":%s}}' "$(jq -Rn --arg c "$1" '$c')" \
           | bash "$H" >/dev/null 2>&1; echo $? ); }
check(){ want=$1; shift; cmd=$1; shift; desc=$*
  rc=$(run "$cmd"); got=allow; [ "$rc" -eq 2 ] && got=block
  if [ "$got" = "$want" ]; then printf 'ok   %-5s %s\n' "$want" "$desc"
  else printf 'FAIL %-5s got %s — %s\n' "$want" "$got" "$desc"; fail=1; fi; }

echo "--- formatter (always on) ---"
unset CLAIM_RUN_LOG
check block 'npx prettier --write apps/'        'prettier over a folder'
check block 'npx prettier --write .'            'prettier over the repo'
check block "npx prettier --write 'src/**/*.ts'" 'prettier over a glob'
check block 'npm run format'                    'the whole-repo format script'
check allow 'npx prettier --write src/one.ts'   'prettier on one named file'
check allow 'npm run format:changed'            'the changed-only format script'
check allow "echo 'npx prettier --write apps/'" 'the same words inside a string'

echo "--- whole-app checks (unattended runs only) ---"
export CLAIM_RUN_LOG=/tmp/fake.log
check block 'npm run typecheck'                 'whole-app typecheck from a spawned agent'
check block 'npm test'                          'the whole suite from a spawned agent'
check block 'npm run lint'                      'whole-repo lint from a spawned agent'
check allow 'npm run lint:changed'              'the changed-only lint is light and runs bare'

echo "--- test and type-check runs go through the machine gate (unattended runs only) ---"
G='bash /kit/scripts/machine-gate.sh run --max 100 --'
check block 'npm run typecheck:changed'         'a bare changed-only typecheck'
check block 'npm run test:changed'              'a bare changed-only suite'
check allow 'npx vitest run src/a.test.ts'      'one named test file stays bare: the red-green loop'
check allow 'npm exec vitest run src/a.test.ts' 'the same through npm exec'
check block 'npm exec tsc --noEmit'             'a compiler run through npm exec'
check block 'node_modules/.bin/tsc -p tsconfig.json --noEmit' 'a bare compiler run'
check block 'cd apps/api && npx tsc --noEmit'   'a bare compiler run after a cd'
check allow "$G npm run typecheck:changed"      'the typecheck through the gate'
check allow "$G npm run test:changed"           'the suite through the gate'
check allow "$G npx vitest run src/a.test.ts"   'a named test file through the gate'
check allow "$G bash -c 'npm run typecheck:changed && npm run test:changed'" 'both in one gated run'
check allow "git commit -m 'npm run test:changed and tsc'" 'the same words inside a string'
echo "--- a command on its own line is judged; text handed to a command is not ---"
NL=$'\n'
check block "cd apps/api${NL}npm run test:changed"            'a bare suite on the second line'
check block "echo start${NL}tsc --noEmit"                     'a bare compiler run on the second line'
check block "$G npm run typecheck:changed${NL}npm run test:changed" 'a gated first line does not cover a bare second'
check block "cd apps/api${NL}npm run typecheck"               'the whole-app refusal sees the second line too'
check allow "gh pr comment 5 --body-file - <<EOF${NL}Ran (locally)${NL}npm run test:changed${NL}EOF" 'the same words in a heredoc body'
check allow "git commit -m 'one${NL}npm run test:changed'"    'the same words on a quoted second line'
check allow "# npm run test:changed${NL}git status"           'the same words in a comment'
check allow "cat > /tmp/b.md <<'END-BODY'${NL}ok;${NL}tsc${NL}END-BODY" 'a heredoc whose end word has a hyphen'
check allow "cat > /tmp/b.md <<\\EOF${NL}ok${NL}tsc${NL}EOF"   'a heredoc opened with a backslash'
check block "cat <<EOF > /tmp/b.md && npm run test:changed${NL}body${NL}EOF" 'a bare run on the line that opens a heredoc'
check allow "cat <<EOF${NL}ok${NL}npm run test:changed${NL}  EOF${NL}tsc${NL}EOF" 'an indented end word is still body'
check allow 'npx tsc --version'                               'asking the compiler its version'
check allow 'npm run typecheck:changed -- --plan'             'printing the plan compiles nothing'
unset CLAIM_RUN_LOG
check allow 'npm run typecheck'                 'an interactive session is untouched'
check allow 'npx vitest run src/a.test.ts'      'a person runs a test bare'
check allow 'npm run typecheck:changed'         'a person runs the typecheck bare'

echo "--- the message names the CONFIGURED commands ---"
out=$( cd "$TMP"; printf '{"tool_input":{"command":"npm run typecheck"}}' \
       | CLAIM_RUN_LOG=/tmp/f HARNESS_GATES_CHANGED='just check' bash "$H" 2>&1 >/dev/null )
if printf '%s' "$out" | grep -q 'just check'; then echo "ok   the configured changed-only command is quoted back"
else echo "FAIL the message ignored HARNESS_GATES_CHANGED"; fail=1; fi
out=$( cd "$TMP"; printf '{"tool_input":{"command":"npm run test:changed"}}' \
       | CLAIM_RUN_LOG=/tmp/f bash "$H" 2>&1 >/dev/null )
if printf '%s' "$out" | grep -q "$(cd "$D/.." && pwd)/scripts/machine-gate.sh"; then echo "ok   the refusal gives the gate's own path"
else echo "FAIL the refusal did not name the gate: $out"; fail=1; fi

[ "$fail" -eq 0 ] && echo "no-repo-wide-format: all cases pass"
suite_end "$fail"
