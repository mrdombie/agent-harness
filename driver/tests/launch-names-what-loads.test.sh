#!/usr/bin/env bash
# launch-names-what-loads.test.sh — a step loads what its launch names, not what the
# machine it runs on happens to have.
#
# A step used to start under the settings of whoever was logged in. Read from a build's
# own start record on the origin project: 23 plugins, 139 skills, 25 agents, the operator's
# output style, memory folder and effort levels, where the briefs name five skills. And the
# standing rules, handed over as hook output, reached 299 of 300 sampled builder sessions
# as their first 2 KB.
#
# Now: project settings only; the launch names the kit's own plugin and the plugins behind
# the skills the step's brief declares; it names the effort; and it carries the standing
# rules whole in the system prompt, where the hook then stands down.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../ai-step.sh" || exit 1
REAL_KIT="$(cd "$HERE/../.." && pwd)"
export DRIVER_TICKET=301 DRIVER_MODEL_OUT_FILE="$FIX/model-out"
driver_state_init 301

# The machine: an operator's own settings, and plugins most of which no brief names.
export CLAUDE_CONFIG_DIR="$FIX/home"; mkdir -p "$CLAUDE_CONFIG_DIR/plugins"
printf '# the operator rules\n' > "$CLAUDE_CONFIG_DIR/CLAUDE.md"
KIT_NAME=$(jq -r '.name' "$REAL_KIT/.claude-plugin/plugin.json")
jq -n --arg k "$KIT_NAME@the-kit" '{version: 2, plugins: ({
  "superpowers@first": [{}], "superpowers@second": [{}], "decks@somewhere": [{}], "video@somewhere": [{}]} + {($k): [{}]})}' \
  > "$CLAUDE_CONFIG_DIR/plugins/installed_plugins.json"
jq -n '{outputStyle: "the operators own", model: "the-operators-model", effortLevel: "max",
  enabledPlugins: {"superpowers@first": false, "superpowers@second": true, "decks@somewhere": true, "video@somewhere": true}}' \
  > "$CLAUDE_CONFIG_DIR/settings.json"

# What the briefs declare: one step names a plugin's skill, one a skill no plugin carries.
jq -n '{steps: {plan: {skills: ["superpowers:writing-plans"]}, review: {skills: ["code-review"]}, probe: {skills: []}}}' > "$DRIVER_BRIEFS/facts.json"
fix_brief plan superpowers:writing-plans
fix_brief review code-review
fix_brief probe ""
fix_ai plan '{"ok":true}' superpowers:writing-plans
fix_ai review '{"ok":true}' code-review
fix_ai probe '{"ok":true}'
RULES_END=$(grep -v '^[[:space:]]*$' "$REAL_KIT/rules/standing-rules.md" | tail -1)

# launch <step> [VAR=value…] — the flags that step's launch carried, one a line. With KIT
# set, that kit's driver is the one run. told_hook — what the last launch told the hook.
launch() {
  local step="$1"; shift
  rm -f "$FIX/claude-args-$step.txt"; : > "$CLAUDE_ENV_LOG"
  ( for kv in "$@"; do export "$kv"; done
    # The copy's own driver, both files: driver-env.sh is not read again by ai-step.sh once loaded.
    [ -z "${KIT:-}" ] || { . "$KIT/driver/driver-env.sh" >/dev/null 2>&1 && . "$KIT/driver/ai-step.sh" || exit 1; }
    driver_ai_step 301 "$step" >/dev/null 2>&1 )
  cat "$FIX/claude-args-$step.txt" 2>/dev/null
}
told_hook() { tail -1 "$CLAUDE_ENV_LOG" | cut -f9; }
after() { grep -A1 -x -- "$1" | sed -n 2p; }      # the value that follows a flag, from stdin
plugins() { after --settings | jq -r '.enabledPlugins // {} | to_entries | map(select(.value == true) | .key) | sort | join(" ")'; }

echo "--- the launch names what loads ---"
args=$(launch plan)
want "project settings only: the operator's own are not a source" "project,local" "$(printf '%s\n' "$args" | after --setting-sources)"
want "the kit's own plugin and the one behind the brief's skill, by the id the operator switched on" \
  "$KIT_NAME@the-kit superpowers@second" "$(printf '%s\n' "$args" | plugins)"
want_not_in "a plugin no brief names is not loaded" 'decks@|video@' "$(printf '%s\n' "$args" | after --settings)"
want_not_in "nor the copy of it the operator switched off" 'superpowers@first' "$(printf '%s\n' "$args" | after --settings)"
want_in "the instruction files are still left out by path, in the same one --settings" 'claudeMdExcludes' "$(printf '%s\n' "$args" | after --settings)"
want "one --settings, not two" "1" "$(printf '%s\n' "$args" | grep -c -x -- '--settings')"
want "a step whose skill no plugin carries names the kit's alone" "$KIT_NAME@the-kit" "$(launch review | plugins)"

echo "--- the launch names the effort, by the model the step runs on ---"
args=$(launch plan)
want "the thinking step runs on the thinking model"  "claude-fable-5-2" "$(printf '%s\n' "$args" | after --model)"
want "and asks for the thinking effort"              "high"   "$(printf '%s\n' "$args" | after --effort)"
args=$(launch probe)
want "a writing step names no model of its own"      ""       "$(printf '%s\n' "$args" | after --model)"
want "and asks for the writing effort"               "medium" "$(printf '%s\n' "$args" | after --effort)"
printf '%s\tclaude-fable-5-2\n' "$(( $(date +%s) + 3600 ))" > "$DRIVER_MODEL_OUT_FILE"
args=$(launch plan)
want "the thinking model out of allowance: the step takes the session's" "" "$(printf '%s\n' "$args" | after --model)"
want "and the writing effort with it"                "medium" "$(printf '%s\n' "$args" | after --effort)"
rm -f "$DRIVER_MODEL_OUT_FILE"
want "one step's effort can be set outright"         "low"    "$(launch probe DRIVER_STEP_EFFORT_PROBE=low | after --effort)"
want "the project can set the two kinds"             "max"    "$(launch plan DRIVER_THINK_EFFORT=max | after --effort)"

echo "--- the standing rules ride in the launch, whole ---"
args=$(launch plan)
want_in "their last line is in what the launch sends"    "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$args"
want "in the system prompt: one flag carries the note and the rules" "1" "$(printf '%s\n' "$args" | grep -c -x -- '--append-system-prompt')"
want "and the launch tells the hook it carried them"     "1" "$(told_hook)"

echo "--- the hook stands down for that step, and for nothing else ---"
hook() { # <hook file> [VAR=value…] — the context the hook hands a session that starts
  local h="$1"; shift
  ( cd "$FIX" && printf '{"source":"startup"}' | env -u HARNESS_DRIVER_RUN -u HARNESS_RULES_IN_LAUNCH "$@" CLAUDE_PLUGIN_ROOT="$REAL_KIT" bash "$h" 2>/dev/null \
      | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null )
}
H="$REAL_KIT/hooks/standing-rules.sh"
want "a step whose launch carried the rules is handed none by the hook" "" "$(hook "$H" HARNESS_DRIVER_RUN=301:plan HARNESS_RULES_IN_LAUNCH=1)"
want_in "a step launched by a driver that carries none still gets them from the hook" "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$(hook "$H" HARNESS_DRIVER_RUN=301:plan)"
want_in "a person's session gets them, whatever its shell inherited" "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$(hook "$H" HARNESS_RULES_IN_LAUNCH=1)"

echo "--- each can be put back as it was ---"
args=$(launch plan DRIVER_SETTING_SOURCES=all)
want "every source: no source is named"               "" "$(printf '%s\n' "$args" | after --setting-sources)"
want "and the launch names no plugin: the operator's settings do" "" "$(printf '%s\n' "$args" | plugins)"
want "nor an effort"                                  "" "$(printf '%s\n' "$args" | after --effort)"
args=$(launch plan DRIVER_STANDING_RULES=hook)
want_not_in "rules left to the hook: not in the launch" "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$args"
want "and the hook is not told to stand down"         "" "$(told_hook)"

echo "--- an older kit in the chain: nothing is lost either way round ---"
# The hook as it was before it could stand down (the line out of a copy), under the new
# driver: the step gets the rules twice, never zero times.
OLD="$FIX/old-hook.sh"
grep -v 'HARNESS_RULES_IN_LAUNCH' "$H" > "$OLD"
want "the copy is the hook without the stand-down" "0" "$(grep -c 'HARNESS_RULES_IN_LAUNCH' "$OLD")"
want_in "an older hook under the new driver still hands them over" "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$(hook "$OLD" HARNESS_DRIVER_RUN=301:plan HARNESS_RULES_IN_LAUNCH=1)"

echo "--- plants: each guard out of a copy of the kit, its case fails ---"
KITS="$FIX/kits"; mkdir -p "$KITS"; NK=0
# plant <label> <file in the kit> <exact text> <replacement> — KIT is then that copy
plant() {
  NK=$((NK + 1)); KIT="$KITS/k$NK"; mkdir -p "$KIT"
  cp -R "$REAL_KIT/driver" "$REAL_KIT/briefs" "$REAL_KIT/scripts" "$REAL_KIT/swarm" "$REAL_KIT/hooks" "$REAL_KIT/rules" "$REAL_KIT/.claude-plugin" "$KIT/" 2>/dev/null
  python3 -I -c 'import sys; p, l, r = sys.argv[1], sys.argv[2], sys.argv[3]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, r, 1)); sys.exit(0 if n == 1 else 1)' "$KIT/$2" "$3" "$4" \
    || { want "plant landed: $1" "landed" "missed"; KIT=""; return 1; }
}
if plant "the source is not named" driver/driver-env.sh '    DRIVER_LEAN_ARGS+=(--setting-sources "$DRIVER_SETTING_SOURCES")' '    :'; then
  want "planted (the source is not named): the operator's settings load again" "" "$(launch plan | after --setting-sources)"
fi
if plant "any installed copy will do" driver/driver-env.sh '([ $have[] | select($on[.] == true) ] | first) // ($have | first)' '($have | first)'; then
  want_in "planted (any installed copy will do): the switched-off copy is named" 'superpowers@first' "$(launch plan | plugins)"
fi
if plant "the kit's own plugin is left to the project" driver/driver-env.sh "  { jq -r '.name // empty | strings' \"\${KIT_ROOT:-}/.claude-plugin/plugin.json\" 2>/dev/null" '  { :'; then
  want_not_in "planted (the kit's own plugin is left out): it is not named" "$KIT_NAME@" "$(launch plan | plugins) "
fi
if plant "the rules are not carried" driver/driver-env.sh '    sys="$sys${sys:+$'"'"'\n\n'"'"'}$(cat "$KIT_ROOT/rules/standing-rules.md")"; DRIVER_RULES_IN_LAUNCH=1' '    :'; then
  want_not_in "planted (the rules are not carried): not in the launch" "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$(launch plan)"
  want "and the hook is not stood down for rules nobody sent" "" "$(told_hook)"
fi
if plant "the hook is not told" driver/ai-step.sh '    [ "${DRIVER_RULES_IN_LAUNCH:-0}" != 1 ] || export HARNESS_RULES_IN_LAUNCH=1' '    :'; then
  launch plan >/dev/null
  want "planted (the hook is not told): the launch says nothing to it" "" "$(told_hook)"
fi
if plant "no effort is named" driver/ai-step.sh '  [ -z "$effort" ] || mf+=(--effort "$effort")' '  :'; then
  want "planted (no effort is named): the session keeps the operator's" "" "$(launch plan | after --effort)"
fi
if plant "the hook never stands down" hooks/standing-rules.sh '[ -z "${HARNESS_DRIVER_RUN:-}" ] || [ "${HARNESS_RULES_IN_LAUNCH:-}" != 1 ] || exit 0' ':'; then
  want_in "planted (the hook never stands down): the step is handed them twice" "$(printf '%s' "$RULES_END" | sed 's/[][\.*^$()|?+{}]/\\&/g')" "$(hook "$KIT/hooks/standing-rules.sh" HARNESS_DRIVER_RUN=301:plan HARNESS_RULES_IN_LAUNCH=1)"
fi
KIT=""

suite_end "$FAILED"
