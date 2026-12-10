#!/usr/bin/env bash
# Refuse a command that puts the READY status label on an issue by a bare route.
# The one way a ticket goes ready is `scripts/issue-status.sh set <n> <ready>`: that is
# where the design-review gate sits, and a bare `gh issue edit --add-label` or a
# `gh api …/labels` write goes round it.
#
# WHY: designs moved onto ticket comments, where nothing checked for a review. A PM
# session flipped steps of a programme to ready with `gh issue edit --add-label`, the
# gate in issue-status.sh never ran, and the review that came later found 14 of 47
# claims in those designs did not match the code.
#
# Only the ready label (labels.ready in the project config, never a fixed word), and
# only when design.reviewGate.enabled is true: a project that has not switched the
# gate on sees no change. Removing a label, adding any other label, a read, and
# issue-status.sh itself all pass. HARNESS_DESIGN_REVIEW_WAIVED=1 in the ENVIRONMENT
# (set by a person, never by the kit or by an agent in the command) lets one through.
#
# Seen: `gh issue edit … --add-label`, `gh api …/issues/<n>[/labels]` with a labels
# field, and the same words written as literals inside a python/node one-liner.
# Not seen: a label built from a variable, a `gh api --input <file>` body, `gh issue
# create --label`, and the GitHub MCP issue tools (those are not Bash commands).
set -uo pipefail
payload=$(cat)
cmd=$(printf '%s' "$payload" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
[ -z "$cmd" ] && exit 0
case "$cmd" in *gh*) ;; *) exit 0 ;; esac
[ "${HARNESS_DESIGN_REVIEW_WAIVED:-0}" = 1 ] && exit 0
cwd=$(printf '%s' "$payload" | jq -r '.cwd // ""' 2>/dev/null)
[ -n "$cwd" ] && [ -d "$cwd" ] && cd "$cwd" 2>/dev/null
_cfg="${HARNESS_CFG_PATH:-${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null)}/.claude/harness.json}"
[ -f "$_cfg" ] || exit 0
[ "$(jq -r '.design.reviewGate.enabled // false' "$_cfg" 2>/dev/null)" = true ] || exit 0
READY=$(jq -r '.labels.ready // ""' "$_cfg" 2>/dev/null)
[ -n "$READY" ] || exit 0
case "$cmd" in *"$READY"*) ;; *) exit 0 ;; esac
. "$(dirname "$0")/lib/command-words.sh"

deny() {
  jq -nc --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}
refuse() {
  deny "This adds the ready label ($READY) to an issue directly, which goes round the design-review gate. The one way a ticket goes ready is: bash \"\$KIT_ROOT/scripts/issue-status.sh\" set <n> $READY — it refuses a ticket whose design has not been reviewed cold, and says what is missing."
}
# has_ready <comma-separated labels> — one of them is exactly the ready label.
has_ready() {
  local l
  while IFS= read -r l; do
    l="${l#"${l%%[![:space:]]*}"}"; l="${l%"${l##*[![:space:]]}"}"
    [ "$l" = "$READY" ] && return 0
  done <<<"$(printf '%s' "$1" | tr ',' '\n')"
  return 1
}

while IFS= read -r seg; do
  case "$seg" in *gh*) ;; *) continue ;; esac
  # A loop body: `do gh …`, `then gh …`.
  seg=$(printf '%s' "$seg" | sed -E 's/^[[:space:]]*(do|then|else)[[:space:]]+//')
  command_words "$seg" || continue
  if command_is gh; then
    w=("${CMD_WORDS[@]}"); n=${#w[@]}
    if [ "${w[1]:-}" = issue ] && [ "${w[2]:-}" = edit ]; then
      i=3
      while [ "$i" -lt "$n" ]; do
        case "${w[$i]}" in
          --add-label) has_ready "${w[$((i + 1))]:-}" && refuse; i=$((i + 2)) ;;
          --add-label=*) has_ready "${w[$i]#--add-label=}" && refuse; i=$((i + 1)) ;;
          *) i=$((i + 1)) ;;
        esac
      done
    elif [ "${w[1]:-}" = api ]; then
      endpoint="" method="" fields=""
      i=2
      while [ "$i" -lt "$n" ]; do
        case "${w[$i]}" in
          -X | --method) method=${w[$((i + 1))]:-}; i=$((i + 2)) ;;
          --method=*) method=${w[$i]#--method=}; i=$((i + 1)) ;;
          -X?*) method=${w[$i]#-X}; i=$((i + 1)) ;;
          -f | -F | --field | --raw-field) fields="$fields${w[$((i + 1))]:-}"$'\n'; i=$((i + 2)) ;;
          --field=* | --raw-field=*) fields="$fields${w[$i]#*=}"$'\n'; i=$((i + 1)) ;;
          -H | --header | -q | --jq | -t | --template | --input | --hostname | --cache | -p | --preview) i=$((i + 2)) ;;
          -*) i=$((i + 1)) ;;
          *) [ -z "$endpoint" ] && endpoint=${w[$i]}; i=$((i + 1)) ;;
        esac
      done
      printf '%s' "$endpoint" | grep -qE '(^|/)issues/[0-9]+(/labels)?/?$' || continue
      case "$(printf '%s' "$method" | tr 'a-z' 'A-Z')" in GET | DELETE) continue ;; esac
      while IFS= read -r f; do
        case "$f" in labels*=*) [ "${f#*=}" = "$READY" ] && refuse ;; esac
      done <<<"$fields"
    fi
  fi
done < <(cmd_segments "$cmd")
# The same call written as literals inside an interpreter one-liner (its own ; and |
# are inside quotes, so it is read whole, not by segment).
if grep -qE "(^|[;&|(]|[[:space:]])(python3?|node|ruby|perl|xargs)[[:space:]]" <<<"$cmd"; then
  esc=$(printf '%s' "$READY" | sed -E 's/[][\.*^$()+?{}|/]/\\&/g')
  if grep -qE -- "--add-label[\"'[:space:],=]+$esc([\"'[:space:],)]|\$)" <<<"$cmd"; then refuse; fi
fi
exit 0
