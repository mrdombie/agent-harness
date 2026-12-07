#!/usr/bin/env bash
# PreToolUse (Bash): a session that is writing a ticket runs only the test for the bit
# it is working on. The project's whole set (its gate commands) is the driver's to run,
# once, on the finished branch (driver/steps/self-check.sh), and CI's once more.
#
# WHY (the owner, 2026-12-07): over 7 days on one project, 319 of 1,880 test runs inside
# build sessions were the ticket's whole set, 3.5 minutes each at the median against 16
# seconds for one file, and 51% of all test time spent while writing. One session looped
# over the project's gate commands by name. The driver then ran the same set again.
#
# ONLY A DRIVER'S WRITING STEP: build, fix and quick (HARNESS_DRIVER_RUN is
# "<ticket>:<step>", driver/ai-step.sh). Any other session is not judged: a person's
# terminal, a PM window, the review. The driver's own run of the gates is not a tool
# call, so nothing here can refuse it.
#
# Refused, saying what to run instead:
#   - a command that is one of the project's gate commands: every string in gates.local
#     and gates.changed, gates.prePush and gates.prePushOwed, or the flat name-to-command
#     map when the project has neither list. Read from the config the driver itself reads
#     (HARNESS_STEP_CFG), else the tree's .claude/harness.json. The same package script
#     through another package manager or with -s counts, and so does the command behind
#     machine-gate.sh run --, timeout, nice, npx, bash -c or eval;
#   - a package script run from a variable (`npm run $c`) when the command names a gate's
#     script as a word of its own: the loop over the gates;
#   - a variable, eval, xargs or a bare shell run in a command that reads `.gates` out of
#     the config: the same loop, read from the file;
#   - a test runner with nothing named (vitest, jest, mocha, pytest, playwright test,
#     `npm test`): the whole suite under another name.
#
# Never refused: a gate's own test command or a runner that names a test file (the
# default test-file shapes, or the project's tests.patterns); a runner given any file,
# directory or name filter; --help and --version; a ratchet's lowering command as
# gates.ratchets names it (the fix brief sends a session to run it).
#
# NOT CAUGHT (the command text is read, not run): a gate behind a script file the
# session wrote, a Makefile target or a second package script that calls it; a
# whole-app tool the config does not name (`npx tsc --noEmit`); a runner this file does
# not list (go test, cargo test).
#
# Self-test: hooks/whole-set-once.test.sh
set -uo pipefail
run="${HARNESS_DRIVER_RUN:-}"
[ -n "$run" ] || exit 0
case "${run##*:}" in build | fix | quick) ;; *) exit 0 ;; esac
payload=$(cat)
cmd=$(jq -r '.tool_input.command // ""' <<<"$payload" 2>/dev/null || echo "")
[ -n "$cmd" ] || exit 0
. "$(dirname "$0")/lib/command-words.sh"

cfg="${HARNESS_STEP_CFG:-${HARNESS_CFG_PATH:-${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null)}/.claude/harness.json}}"
GATES=() TEST_RES=() TIGHTEN=()
if [ -f "$cfg" ]; then
  while IFS= read -r g; do [ -n "$g" ] && GATES+=("$g"); done < <(jq -r '
    (.gates // {}) as $g
    | if ($g | type) != "object" then empty
      else (if (($g.local | type) == "array") or (($g.changed | type) == "array")
            then [$g.local, $g.changed] | map(select(type == "array")) | add
            else [$g | del(.prePush, .prePushOwed, .ratchets, .localOnly) | .[]] end)
           + [$g.prePush, $g.prePushOwed]
           | .[] | select(type == "string") | gsub("\\s+"; " ") | gsub("^ | $"; "") | select(length > 0)
      end' "$cfg" 2>/dev/null)
  while IFS= read -r g; do [ -n "$g" ] && TIGHTEN+=("$g"); done < <(jq -r '
    (.gates.ratchets // []) | if type == "array" then .[] else empty end | select(type == "object") | .tighten // empty
    | select(type == "string") | gsub("\\s+"; " ") | gsub("^ | $"; "") | select(length > 0)' "$cfg" 2>/dev/null)
  # tests.patterns are globs where * crosses /: read as a regex on the whole word.
  while IFS= read -r g; do [ -n "$g" ] && TEST_RES+=("$g"); done < <(jq -r '
    (.tests.patterns // []) | if type == "array" then .[] else empty end | select(type == "string" and length > 0)
    | gsub("(?<c>[.+^$(){}|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*") | gsub("\\?"; ".") | "(^|/)" + . + "$"' "$cfg" 2>/dev/null)
fi
TEST_RES+=('(^|/)(__tests__|tests?|spec|e2e)/[^[:space:]]*\.[A-Za-z0-9]+$' '\.(test|spec)\.[A-Za-z0-9]+$' '_test\.[A-Za-z0-9]+$' '(^|/)test_[^/]*\.py$')

deny() { # <what was refused>
  jq -nc --arg r "Not run: $1. While a ticket is being written, a session runs only the test file its own task or finding names, by itself. The driver runs this project's whole set of checks once, on the finished branch, and CI runs it once more; a red there comes back to the fix step with its output. Run that one test file and carry on." \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

is_test_file() { # <word>
  local re
  for re in "${TEST_RES[@]}"; do [[ $1 =~ $re ]] && return 0; done
  return 1
}

# W is the command being judged, as words. Each helper below rewrites or reads it.
W=()
# cut_redirects — W ends at its first redirect: what follows is where output goes.
cut_redirects() {
  local i=0 n=${#W[@]} re='^[0-9]*(&?>|<)'
  while [ "$i" -lt "$n" ]; do
    if [[ ${W[$i]} =~ $re ]]; then W=(${W[@]+"${W[@]:0:$i}"}); return 0; fi
    i=$((i + 1))
  done
}
# pm_script — when W is `<npm|pnpm|yarn|bun> run <script> …` or `<pm> test|t …`, sets
# PM_SCRIPT to the script and PM_REST to the words after it (a leading -- dropped).
pm_script() {
  local i=1 n=${#W[@]}
  PM_SCRIPT=""; PM_REST=()
  case "${W[0]##*/}" in npm | pnpm | yarn | bun) ;; *) return 1 ;; esac
  while [ "$i" -lt "$n" ]; do
    case "${W[$i]}" in -s | --silent | -q | --quiet | --if-present) i=$((i + 1)) ;; *) break ;; esac
  done
  [ "$i" -lt "$n" ] || return 1
  case "${W[$i]}" in
    run | run-script)
      i=$((i + 1))
      while [ "$i" -lt "$n" ]; do
        case "${W[$i]}" in -s | --silent | -q | --quiet | --if-present) i=$((i + 1)) ;; *) break ;; esac
      done
      [ "$i" -lt "$n" ] || return 1
      PM_SCRIPT=${W[$i]} ;;
    test | t) PM_SCRIPT="test" ;;
    *) return 1 ;;
  esac
  i=$((i + 1))
  [ "$i" -lt "$n" ] && [ "${W[$i]}" = "--" ] && i=$((i + 1))
  [ "$i" -lt "$n" ] && PM_REST=("${W[@]:$i}")
  return 0
}
# names_test_file <word…> — 0 when a word that is not an option is a test file.
names_test_file() {
  local a
  for a in "$@"; do
    case "$a" in -*) continue ;; esac
    is_test_file "$a" && return 0
  done
  return 1
}
# names_anything <word…> — 0 when a word is left that is not an option, not the value of
# an option that narrows nothing, and not a runner's own subcommand.
names_anything() {
  local a skip=0
  for a in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$a" in
      --help | -h | --version) return 0 ;;
      --reporter | --config | -c | --root | --maxWorkers | --minWorkers | --pool | --outputFile | --testTimeout | --hookTimeout | --retry | --bail | -r | --require | -p | -n | --numprocesses | -o) skip=1 ;;
      -*) ;;
      run | watch | dev | test | bench) ;;
      *) return 0 ;;
    esac
  done
  return 1
}

GATE_HIT=""
# gate_of <text> <script or ""> — 0, setting GATE_HIT and GATE_REST (the words after the
# gate), when the command is a gate: the same text, the same text and more, or the same
# package script.
gate_of() {
  local text=$1 script=$2 g saved=(${W[@]+"${W[@]}"}) gs
  GATE_HIT=""; GATE_REST=()
  for g in ${GATES[@]+"${GATES[@]}"}; do
    if [ "$text" = "$g" ]; then GATE_HIT=$g; return 0; fi
    case "$text" in "$g "*)
      GATE_HIT=$g
      _cw_split "${text#"$g" }"; GATE_REST=(${CMD_WORDS[@]+"${CMD_WORDS[@]}"})
      [ "${GATE_REST[0]:-}" != "--" ] || GATE_REST=(${GATE_REST[@]+"${GATE_REST[@]:1}"})
      return 0 ;;
    esac
    [ -n "$script" ] || continue
    _cw_split "$g"; W=(${CMD_WORDS[@]+"${CMD_WORDS[@]}"})
    gs=""; pm_script && gs=$PM_SCRIPT
    W=(${saved[@]+"${saved[@]}"})
    if [ -n "$gs" ] && [ "$gs" = "$script" ]; then GATE_HIT=$g; pm_script; GATE_REST=(${PM_REST[@]+"${PM_REST[@]}"}); return 0; fi
  done
  return 1
}
# gate_script_word <text> — 0, setting GATE_HIT, when <text> holds a gate's package
# script as a word of its own.
gate_script_word() {
  local g gs w saved=(${W[@]+"${W[@]}"})
  for g in ${GATES[@]+"${GATES[@]}"}; do
    _cw_split "$g"; W=(${CMD_WORDS[@]+"${CMD_WORDS[@]}"})
    gs=""; pm_script && gs=$PM_SCRIPT
    W=(${saved[@]+"${saved[@]}"})
    [ -n "$gs" ] || continue
    for w in $(printf '%s' "$1" | tr -c 'A-Za-z0-9:._@/+-' ' '); do
      [ "$w" = "$gs" ] && { GATE_HIT=$g; return 0; }
    done
  done
  return 1
}

# A heredoc's body is text, not commands. The line that opens it stays.
text="" end="" dash=0
while IFS= read -r line || [ -n "$line" ]; do
  if [ -n "$end" ]; then
    t=$line; [ "$dash" = 1 ] && t=${t#"${t%%[!$'\t']*}"}
    [ "$t" != "$end" ] || end=""
    continue
  fi
  text+="$line"$'\n'
  if [[ $line =~ (^|[^\<])\<\<(-?)[[:space:]]*[\'\"]?([A-Za-z_][A-Za-z0-9_]*) ]]; then
    dash=0; [ -z "${BASH_REMATCH[2]}" ] || dash=1
    end=${BASH_REMATCH[3]}
  fi
done <<<"$cmd"
# The gate list read out of the config: `.gates` as a path of its own (a jq filter),
# never the tail of another name (`config.gates`).
reads_gates=0; _gre='(^|[^A-Za-z0-9_])\.gates([^A-Za-z0-9_]|$)'
[[ $text =~ $_gre ]] && reads_gates=1

# judge <command text> [depth] — refuse, or return.
judge() {
  local body=$1 depth=${2:-0} seg first joined i n script rest
  [ "$depth" -le 3 ] || return 0
  while IFS= read -r seg; do
    command_words "$seg" || continue
    W=("${CMD_WORDS[@]}")
    # The shell's own words in front of a command, and the wrappers a run goes through.
    while [ "${#W[@]}" -gt 0 ]; do
      first=${W[0]}
      case "${first##*/}" in
        do | then | else | elif | if | while | until) W=(${W[@]+"${W[@]:1}"}) ;;
        npx | pnpx | bunx) # unbounded-ok: a word being read, nothing is run
          i=1; n=${#W[@]}
          while [ "$i" -lt "$n" ]; do case "${W[$i]}" in -*) i=$((i + 1)) ;; *) break ;; esac; done
          W=(${W[@]+"${W[@]:$i}"}) ;;
        timeout | gtimeout)
          i=1; n=${#W[@]}
          while [ "$i" -lt "$n" ]; do
            case "${W[$i]}" in -k | -s | --kill-after | --signal) i=$((i + 2)) ;; -*) i=$((i + 1)) ;; *) i=$((i + 1)); break ;; esac
          done
          W=(${W[@]+"${W[@]:$i}"}) ;;
        nice)
          i=1; n=${#W[@]}
          while [ "$i" -lt "$n" ]; do
            case "${W[$i]}" in -n | --adjustment) i=$((i + 2)) ;; -*) i=$((i + 1)) ;; *) break ;; esac
          done
          W=(${W[@]+"${W[@]:$i}"}) ;;
        bash | sh | zsh)
          if [ "${W[1]:-}" = "-c" ] || [ "${W[1]:-}" = "-lc" ]; then judge "${W[2]:-}" $((depth + 1)); W=()
          elif [ "${#W[@]}" -ge 3 ] && [ "${W[1]##*/}" = machine-gate.sh ] && [ "${W[2]}" = run ]; then
            i=3; n=${#W[@]}
            while [ "$i" -lt "$n" ] && [ "${W[$i]}" != "--" ]; do i=$((i + 1)); done
            if [ "$i" -lt "$n" ]; then W=(${W[@]+"${W[@]:$((i + 1))}"}); else W=(${W[@]+"${W[@]:3}"}); fi
          elif [ "$reads_gates" = 1 ] && { [ "${#W[@]}" -eq 1 ] || [ "${W[1]}" = "-s" ] || [ "${W[1]}" = "-" ]; }; then
            deny "this command reads the project's gate commands out of its config and runs them"
          else break; fi ;;
        eval)
          [ "$reads_gates" = 0 ] || deny "this command reads the project's gate commands out of its config and runs them"
          joined="${W[*]:1}"; judge "$joined" $((depth + 1)); W=() ;;
        xargs)
          [ "$reads_gates" = 0 ] || deny "this command reads the project's gate commands out of its config and runs them"
          break ;;
        python | python[0-9]*)
          if [ "${W[1]:-}" = "-m" ] && [ "${W[2]:-}" = pytest ]; then W=(${W[@]+"${W[@]:2}"}); else break; fi ;;
        *) break ;;
      esac
    done
    [ "${#W[@]}" -gt 0 ] || continue
    cut_redirects
    [ "${#W[@]}" -gt 0 ] || continue
    first=${W[0]}
    # A variable as the command: the gate list read from the config, or a loop over
    # gate commands written out.
    case "$first" in
      '$'[A-Za-z_]* | '${'*)
        [ "$reads_gates" = 0 ] || deny "this command reads the project's gate commands out of its config and runs them"
        for joined in ${GATES[@]+"${GATES[@]}"}; do
          case "$text" in *"$joined"*) deny "this command runs \`$joined\`, one of this project's gate commands, from a variable" ;; esac
        done
        continue ;;
    esac
    joined="${W[*]}"
    for script in ${TIGHTEN[@]+"${TIGHTEN[@]}"}; do [ "$joined" != "$script" ] || continue 2; done
    if pm_script; then
      case "$PM_SCRIPT" in
        *'$'*)
          gate_script_word "$text" && deny "this command runs \`$GATE_HIT\`, one of this project's gate commands, from a variable"
          continue ;;
      esac
      # gate_of reads each gate through pm_script too, so this command's own are kept.
      script=$PM_SCRIPT; rest=(${PM_REST[@]+"${PM_REST[@]}"})
      if gate_of "$joined" "$script"; then
        names_test_file ${GATE_REST[@]+"${GATE_REST[@]}"} || deny "\`$joined\` is \`$GATE_HIT\`, one of this project's gate commands"
        continue
      fi
      if [ "$script" = test ]; then
        names_anything ${rest[@]+"${rest[@]}"} || deny "\`$joined\` names no test file, so it runs the whole suite"
      fi
      continue
    fi
    if gate_of "$joined" ""; then
      names_test_file ${GATE_REST[@]+"${GATE_REST[@]}"} || deny "\`$joined\` is \`$GATE_HIT\`, one of this project's gate commands"
      continue
    fi
    case "${first##*/}" in
      vitest | jest | mocha | pytest)
        names_anything ${W[@]+"${W[@]:1}"} || deny "\`$joined\` names no test file, so it runs the whole suite" ;;
      playwright)
        [ "${W[1]:-}" != test ] || names_anything ${W[@]+"${W[@]:2}"} || deny "\`$joined\` names no test file, so it runs the whole suite" ;;
    esac
  done < <(cmd_segments "$body")
  return 0
}
judge "$text"
exit 0
