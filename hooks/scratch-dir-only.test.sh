#!/usr/bin/env bash
# Self-test for scratch-dir-only.sh: a build step's write or script run in the shared
# temp dirs is refused and told its own scratch directory; a write inside that
# directory, a read, and every session that is not a driver step are left alone.
# Run: bash "$0"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
H="$(cd "$(dirname "$0")" && pwd)/scratch-dir-only.sh"; fail=0
TMP=$(mktemp -d); on_exit_keep_status 'rm -rf "$TMP"'
S="$TMP/hscratch-7-7.abcdef"; mkdir -p "$S"

# hook <scratch or ""> <json payload> — the hook's output for one tool call.
hook() {
  if [ -n "$1" ]; then printf '%s' "$2" | env -u TMPDIR HARNESS_SCRATCH_DIR="$1" TMPDIR="$1" bash "$H"
  else printf '%s' "$2" | env -u HARNESS_SCRATCH_DIR bash "$H"; fi
}
bash_call()  { jq -nc --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; }
write_call() { jq -nc --arg t "${2:-Write}" --arg f "$1" '{tool_name:$t,tool_input:{file_path:$f,content:"x",new_string:"x"}}'; }
SC="$S"   # the scratch directory the session under test carries; "" is no driver step
deny()  { o=$(hook "$SC" "$1"); if grep -q '"deny"' <<<"$o"; then echo "ok   deny  $2"; else echo "FAIL deny  $2"; fail=1; fi; }
allow() { o=$(hook "$SC" "$1"); if [ -z "$o" ]; then echo "ok   allow $2"; else echo "FAIL allow $2 — $o"; fail=1; fi; }
names_scratch() { o=$(hook "$SC" "$1"); if grep -qF "$S" <<<"$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$o" 2>/dev/null)"; then echo "ok   $2"; else echo "FAIL $2 — $o"; fail=1; fi; }

if suite_case "a write tool in a shared temp dir"; then
  deny  "$(write_call /tmp/ed.py)"                    "Write /tmp/ed.py"
  names_scratch "$(write_call /tmp/ed.py)"            "the refusal names the step's scratch directory"
  deny  "$(write_call /tmp/ed2.py Edit)"              "Edit /tmp/ed2.py"
  deny  "$(write_call /private/tmp/ed.py)"            "Write /private/tmp/ed.py"
  deny  "$(write_call /var/tmp/ed.py)"                "Write /var/tmp/ed.py"
  deny  "$(write_call /tmp/sh21957-r2/fix.py)"        "Write in a directory under /tmp that is not the step's"
  allow "$(write_call "$S/ed.py")"                    "Write inside the scratch directory"
  allow "$(write_call "$S/deep/er/ed.py" Edit)"       "Edit deeper inside it"
  # A path outside every temp dir on any machine: mktemp's is under /tmp on Linux. Nothing is written.
  allow "$(write_call "/srv/wt/repo/src/a.ts")"       "Write in the worktree"
  allow "$(write_call "/tmp/claude-$(id -u)/proj/sess/scratchpad/a.py")" "Write in Claude Code's own session directory"
  deny  "$(write_call "/tmp/claude-ed.py")"           "a file that only starts with claude-"
  allow "$(jq -nc '{tool_name:"Read",tool_input:{file_path:"/tmp/ed.py"}}')" "Read /tmp/ed.py"
fi

if suite_case "a scratch directory that is itself under /tmp"; then
  SC=/tmp/hscratch-9-9.abcdef   # the Linux layout; the hook needs no directory on disk
  allow "$(write_call /tmp/hscratch-9-9.abcdef/ed.py)"          "Write inside it"
  allow "$(bash_call 'python3 /tmp/hscratch-9-9.abcdef/ed.py')" "a script run from it"
  deny  "$(write_call /tmp/hscratch-9-9.abcdef-other/ed.py)"    "a sibling whose name starts the same"
  deny  "$(write_call /tmp/hscratch-9-9.abcdef/../ed.py)"       "a path that climbs out of it"
  deny  "$(write_call /tmp/hscratch-9-8.zzzzzz/ed.py)"          "another step's scratch directory"
  deny  "$(bash_call 'python3 /tmp/hscratch-9-8.zzzzzz/ed.py')" "a script in another step's scratch directory"
  SC="$S"
fi

if suite_case "a shell command that writes there"; then
  deny  "$(bash_call "cat > /tmp/ed.py <<'E'
import re
E")"                                                   "cat > /tmp/ed.py <<heredoc"
  names_scratch "$(bash_call 'echo x > /tmp/ed.py')"  "the refusal names the step's scratch directory"
  deny  "$(bash_call 'echo x >> /tmp/notes.txt')"     "an append"
  deny  "$(bash_call 'echo x >/tmp/ed.py')"           "a redirect with the path attached"
  deny  "$(bash_call 'cd /repo && npm test 2> /private/tmp/err.log')" "stderr sent there, second in a chain"
  deny  "$(bash_call 'git diff | tee /tmp/d.patch')"  "tee"
  deny  "$(bash_call 'cp src/a.ts /tmp/a.ts')"        "cp into it"
  deny  "$(bash_call 'mv build.log /var/tmp/')"       "mv into it"
  deny  "$(bash_call 'cp -t /tmp a b')"               "cp -t"
  allow "$(bash_call "cat > \"\$TMPDIR/ed.py\" <<'E'
import re
E")"                                                   "cat > \$TMPDIR/ed.py"
  allow "$(bash_call "echo x > $S/ed.py")"            "a redirect into the scratch directory by its path"
  allow "$(bash_call 'echo x > "${TMPDIR:-/tmp}/ed.py"')" "the \${TMPDIR:-/tmp} spelling"
  allow "$(bash_call 'cp /tmp/x ./x')"                "cp out of /tmp"
  allow "$(bash_call 'npm test > out.log 2>&1')"      "a redirect in the worktree"
  allow "$(bash_call 'npm test 2>/dev/null')"         "a redirect to /dev/null"
fi

if suite_case "a shell command that runs a file from there"; then
  deny  "$(bash_call 'python3 /tmp/ed.py')"           "python3 /tmp/ed.py"
  names_scratch "$(bash_call 'python3 /tmp/ed.py')"   "the refusal names the step's scratch directory"
  deny  "$(bash_call 'cd /repo/wt; python3 /tmp/ed2.py && git diff --stat')" "the 30 Nov command"
  deny  "$(bash_call 'python /tmp/ed.py')"            "python"
  deny  "$(bash_call 'python3 -u /tmp/ed.py arg')"    "python3 with an option first"
  deny  "$(bash_call 'bash /tmp/run.sh')"             "bash"
  deny  "$(bash_call 'sh /private/tmp/run.sh')"       "sh"
  deny  "$(bash_call 'node /tmp/x.mjs')"              "node"
  deny  "$(bash_call 'FOO=1 env BAR=2 python3 /tmp/ed.py')" "behind settings and env"
  deny  "$(bash_call '/tmp/run.sh --now')"            "the path itself as the command"
  deny  "$(bash_call '(cd wt && python3 /tmp/ed.py)')" "inside a subshell"
  allow "$(bash_call 'python3 "$TMPDIR/ed.py"')"      "python3 \$TMPDIR/ed.py"
  allow "$(bash_call "python3 $S/ed.py")"             "python3 by the scratch directory's path"
  allow "$(bash_call 'bash "$HARNESS_SCRATCH_DIR/run.sh"')" "bash \$HARNESS_SCRATCH_DIR/run.sh"
  allow "$(bash_call 'python3 scripts/ed.py /tmp/input.json')" "a worktree script given a /tmp file to read"
  allow "$(bash_call 'python3 -c "print(1)" /tmp/x')" "python3 -c"
fi

if suite_case "reads are left alone"; then
  allow "$(bash_call 'cat /tmp/x')"                   "cat /tmp/x"
  allow "$(bash_call 'head -c 900 /tmp/ed.py; ls -l /tmp/ed*.py')" "head and ls"
  allow "$(bash_call 'grep -c foo < /tmp/x')"         "an input redirect"
  allow "$(bash_call 'tail -15 /private/tmp/claude-501/p/s/tasks/b.output')" "a background task's output"
  allow "$(bash_call 'echo "we never python3 /tmp/ed.py here"')" "the words inside a quoted argument"
  allow "$(bash_call "cat > docs/note.md <<'EOF'
python3 /tmp/ed.py
echo x > /tmp/ed.py
EOF")"                                                 "the same lines as a heredoc's text"
  deny  "$(bash_call "cat > docs/note.md <<'EOF'
some text
EOF
python3 /tmp/ed.py")"                                  "a command after the heredoc closes"
fi

if suite_case "only a driver step is judged"; then
  SC=""
  allow "$(write_call /tmp/ed.py)"                    "Write /tmp/ed.py from a session with no scratch directory"
  allow "$(bash_call 'echo x > /tmp/ed.py')"          "the same redirect"
  allow "$(bash_call 'python3 /tmp/ed.py')"           "the same script run"
  # HARNESS_DRIVER_RUN alone is not the marker: a step the driver gave no directory has nowhere to be sent.
  o=$(write_call /tmp/ed.py | env -u HARNESS_SCRATCH_DIR HARNESS_DRIVER_RUN=7:size bash "$H")
  if [ -z "$o" ]; then echo "ok   allow a driver call with no scratch directory"; else echo "FAIL allow a driver call with no scratch directory"; fail=1; fi
  SC="$S"
fi

if suite_case "the hook is registered for the shell and the write tools"; then
  J="$(dirname "$H")/hooks.json"
  for m in Bash 'Write|Edit'; do
    n=$(jq --arg m "$m" '[.hooks.PreToolUse[] | select(.matcher == $m) | .hooks[] | select(.command | endswith("/hooks/scratch-dir-only.sh"))] | length' "$J")
    if [ "$n" = 1 ]; then echo "ok   registered under $m"; else echo "FAIL registered under $m — $n times"; fail=1; fi
  done
fi

[ "$fail" -eq 0 ] && echo "scratch-dir-only: all cases pass"
suite_end "$fail"
