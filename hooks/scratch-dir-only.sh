#!/usr/bin/env bash
# PreToolUse (Bash, Write|Edit): a build step writes and runs its throwaway files in
# its own scratch directory, never in the temp dirs every build on the machine shares.
#
# WHY: on 2026-11-30 one builder ran /tmp/ed2.py, an edit script another builder had
# written five hours earlier for a different ticket. The script edits by relative path,
# so it changed the wrong worktree and the change reached a pushed branch. Seven
# such scripts sat in /tmp that afternoon under names like ed.py and edit.py.
#
# ONLY A DRIVER STEP: the driver hands each step a directory of its own as TMPDIR and
# HARNESS_SCRATCH_DIR (driver/ai-step.sh). A session without the variable (a person's
# terminal, a PM window) is not judged at all. Reads are never judged.
#
# Refused, with the scratch directory named:
#   - Write/Edit of a file under /tmp, /private/tmp or /var/tmp outside that directory;
#   - a Bash command that plainly writes there: a > or >> redirect, tee, the
#     destination of cp or mv;
#   - a Bash command that runs a file from there: python/bash/sh/zsh/node/ruby/perl
#     <file>, source <file>, or the path itself as the command.
#
# NOT CAUGHT (the command text is read, not run; the clear shapes are refused and the
# rest is left alone rather than guessed at): a path built from a variable
# (`D=/tmp; python3 $D/ed.py`); a relative path after `cd /tmp`; a command inside
# `bash -c '…'`, eval, xargs, find -exec or behind timeout/nice; a redirect glued to
# the word before it (`echo x>/tmp/f`); a file a program opens itself (open() in a
# script, sed -i, dd of=, git worktree add, mkdir, touch).
#
# Self-test: hooks/scratch-dir-only.test.sh
set -uo pipefail
scratch="${HARNESS_SCRATCH_DIR:-}"
[ -n "$scratch" ] || exit 0
payload=$(cat)
. "$(dirname "$0")/lib/command-words.sh"

scratch=${scratch%/}
# The directory as given and as the disk names it: /tmp is /private/tmp on macOS.
phys=$(cd "$scratch" 2>/dev/null && pwd -P) || phys=$scratch
own=("$scratch" "$phys" "${phys#/private}")
# Claude Code's own per-session directories (background task output, its scratchpad)
# live under /tmp/claude-<uid>/ whatever TMPDIR says, keyed by session: not shared names.
cc="claude-$(id -u)"

deny() {
  jq -nc --arg r "$1 /tmp is shared by every build on this machine, and a file there under a common name has been run by the wrong build. This step's own scratch directory is $scratch (also \$TMPDIR): use a path inside it." \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

# shared_tmp <path word> — 0 when it names a place in a shared temp dir outside the
# step's own directory. Only a path written out is judged: one that starts with a
# variable ($TMPDIR is the step's own directory) or is relative is 1.
shared_tmp() {
  local p=$1 o
  case "$p" in
    /tmp|/tmp/*|/private/tmp|/private/tmp/*|/var/tmp|/var/tmp/*|/private/var/tmp|/private/var/tmp/*) ;;
    *) return 1 ;;
  esac
  # A path that climbs (..) is not shown to stay inside anything.
  case "$p/" in */../*) return 0 ;; esac
  for o in "${own[@]}"; do
    [ -n "$o" ] || continue
    case "$p" in "$o"/?*) return 1 ;; esac
  done
  case "$p" in /tmp/"$cc"/?*|/private/tmp/"$cc"/?*) return 1 ;; esac
  return 0
}

tool=$(printf '%s' "$payload" | jq -r '.tool_name // ""' 2>/dev/null || echo "")
f=$(printf '%s' "$payload" | jq -r '.tool_input.file_path // .tool_input.notebook_path // ""' 2>/dev/null || echo "")
if [ -n "$f" ]; then
  case "$tool" in Read) exit 0 ;; esac
  ! shared_tmp "$f" || deny "Not written: $f."
  exit 0
fi
cmd=$(printf '%s' "$payload" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
[ -n "$cmd" ] || exit 0
case "$cmd" in */tmp*) ;; *) exit 0 ;; esac

# A heredoc's body is text, not commands: `cat > notes.md <<'EOF'` may hold any line.
# The line that opens it stays, so its own redirect is still read.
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

while IFS= read -r seg; do
  case "$seg" in */tmp*) ;; *) continue ;; esac
  _cw_split "$seg"
  w=(${CMD_WORDS[@]+"${CMD_WORDS[@]}"}); n=${#w[@]}; i=0
  # 1. a redirect that writes: > >> >| 1> 2> &> and the same with the path attached.
  while [ "$i" -lt "$n" ]; do
    x=${w[$i]}; i=$((i + 1))
    if [[ $x =~ ^[0-9]*\&?\>\>?$ ]]; then
      [ "$i" -lt "$n" ] && shared_tmp "${w[$i]}" && deny "Not run: the command writes ${w[$i]}."
    elif [[ $x =~ ^[0-9]*\&?\>\>?([/\$].*)$ ]]; then
      ! shared_tmp "${BASH_REMATCH[1]}" || deny "Not run: the command writes ${BASH_REMATCH[1]}."
    fi
  done
  command_words "$seg" || continue
  w=("${CMD_WORDS[@]}"); n=${#w[@]}
  # 2. the path itself as the command.
  ! shared_tmp "${w[0]}" || deny "Not run: ${w[0]} is not a file this step made."
  case "${w[0]##*/}" in
    # 3. a script handed to an interpreter: the first word that is not an option.
    python | python[0-9]* | bash | sh | zsh | node | ruby | perl | source | .)
      i=1
      while [ "$i" -lt "$n" ]; do
        case "${w[$i]}" in
          -c | -m | -e | -p | -E | --eval | --print | -) break ;;
          -*) i=$((i + 1)) ;;
          *) ! shared_tmp "${w[$i]}" || deny "Not run: ${w[$i]} is not a file this step made."
             break ;;
        esac
      done ;;
    # 4. tee writes every file it names; cp and mv write their last one (or -t <dir>).
    tee)
      i=1
      while [ "$i" -lt "$n" ]; do
        case "${w[$i]}" in -*) ;; *) ! shared_tmp "${w[$i]}" || deny "Not run: the command writes ${w[$i]}." ;; esac
        i=$((i + 1))
      done ;;
    cp | mv)
      dest=""; i=1
      while [ "$i" -lt "$n" ]; do
        case "${w[$i]}" in
          -t | --target-directory) dest=${w[$((i + 1))]:-}; break ;;
          --target-directory=*) dest=${w[$i]#*=}; break ;;
          [0-9]*'>'* | '>'* | '<'*) break ;;
          -*) ;;
          *) dest=${w[$i]} ;;
        esac
        i=$((i + 1))
      done
      [ -n "$dest" ] && shared_tmp "$dest" && deny "Not run: the command writes $dest." ;;
  esac
done < <(cmd_segments "$text")
exit 0
