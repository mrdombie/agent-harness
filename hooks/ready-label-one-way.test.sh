#!/usr/bin/env bash
# Plant tests for ready-label-one-way.sh. Exit 1 on any mismatch.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
unset HARNESS_DESIGN_REVIEW_WAIVED
H="$(dirname "$0")/ready-label-one-way.sh"; fail=0
d=$(mktemp -d); on_exit_keep_status 'rm -rf "$d"'
cfg() { # on|off [ready label]
  local on=false; [ "$1" = on ] && on=true
  jq -n --argjson on "$on" --arg r "${2:-state:go}" \
    '{labels: {ready: $r, gated: "state:held"}, design: {reviewGate: {enabled: $on}}}' > "$d/harness.json"
}
export HARNESS_CFG_PATH="$d/harness.json"
t(){ want=$1; shift; out=$(jq -nc --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}' | bash "$H"); r=allow; [ -n "$out" ] && r=deny; mark=OK; [ "$r" = "$want" ] || { mark=MISMATCH; fail=1; }; printf '%-8s want=%-5s got=%-5s %s\n' "$mark" "$want" "$r" "$1"; LAST=$out; }

echo "--- gate on: a bare add of the ready label is refused, whatever the route ---"
cfg on
t deny  'gh issue edit 12 --add-label state:go'
t deny  'gh issue edit 12 -R o/r --remove-label state:held --add-label "state:go"'
t deny  'gh issue edit 12 --add-label=state:go'
t deny  'cd /x && X=1 gh issue edit 12 --repo o/r --add-label state:go >/dev/null'
t deny  'gh issue edit 12 --add-label P0,state:go,area:X'
t deny  'gh issue edit 12 --add-label "P0, state:go"'
t deny  'for n in 1 2 3; do gh issue edit $n --add-label state:go; done'
t deny  'gh api repos/o/r/issues/12/labels -f "labels[]=state:go"'
t deny  'gh api -X POST repos/o/r/issues/12/labels -f labels[]=P0 -f labels[]=state:go'
t deny  'gh api --method PUT /repos/o/r/issues/12/labels --raw-field "labels[]=state:go"'
t deny  'gh api -X PATCH repos/o/r/issues/12 -f "labels[]=state:go"'
t deny  "python3 -c \"import subprocess; subprocess.run(['gh','issue','edit','12','--add-label','state:go'])\""
case "$LAST" in *issue-status.sh*set*) echo "OK       the refusal names issue-status.sh set" ;; *) echo "MISMATCH the refusal names issue-status.sh set: $LAST"; fail=1 ;; esac
t deny  'gh issue edit 12 --add-label state:go'
case "$LAST" in *state:go*) echo "OK       and the label, read from the config" ;; *) echo "MISMATCH the label is not named"; fail=1 ;; esac

echo "--- gate on: everything else passes ---"
t allow 'gh issue edit 12 --add-label state:held'
t allow 'gh issue edit 12 --add-label P0,area:X'
t allow 'gh issue edit 12 --remove-label state:go'
t allow 'gh issue edit 12 --remove-label state:go --add-label state:held'
t allow 'gh issue edit 12 --add-label state:gone'
t allow 'gh issue edit 12 --add-label not-state:go'
t allow 'bash "/kit/scripts/issue-status.sh" set 12 state:go'
t allow 'bash scripts/issue-status.sh set 12 state:go --drop state:held'
t allow 'gh api repos/o/r/issues/12/labels'
t allow 'gh api -X DELETE repos/o/r/issues/12/labels/state:go'
t allow 'gh api repos/o/r/issues/12/labels -f "labels[]=state:held"'
t allow 'gh issue view 12 --json labels'
t allow 'gh issue list --label state:go'
t allow 'gh pr edit 12 --add-label state:go'
t allow 'echo "gh issue edit 12 --add-label state:go"'
t allow 'grep -rn -- "--add-label state:go" skills'

echo "--- the label is the project's own, never a fixed word ---"
cfg on status:ready
t deny  'gh issue edit 12 --add-label status:ready'
t allow 'gh issue edit 12 --add-label state:go'

echo "--- gate off, or no config: nothing changes ---"
cfg off
t allow 'gh issue edit 12 --add-label state:go'
t allow 'gh api repos/o/r/issues/12/labels -f "labels[]=state:go"'
rm -f "$d/harness.json"
t allow 'gh issue edit 12 --add-label state:go'
printf '{"labels":{"ready":"state:go"}}\n' > "$d/harness.json"
t allow 'gh issue edit 12 --add-label state:go'

echo "--- a person's waiver in the environment lets it through ---"
cfg on
export HARNESS_DESIGN_REVIEW_WAIVED=1
t allow 'gh issue edit 12 --add-label state:go'
unset HARNESS_DESIGN_REVIEW_WAIVED
t deny  'HARNESS_DESIGN_REVIEW_WAIVED=1 gh issue edit 12 --add-label state:go'

echo "--- it is registered ---"
if jq -e '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command] | any(test("ready-label-one-way\\.sh"))' \
     "$(dirname "$0")/hooks.json" >/dev/null; then echo "OK       hooks.json runs it before Bash"; else echo "MISMATCH hooks.json does not run it"; fail=1; fi
suite_end "$fail"
