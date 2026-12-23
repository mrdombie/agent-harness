#!/usr/bin/env bash
# step-settings.test.sh — a step is handed the project settings it declares, and no others.
#
# The project's config is the build system's own file: most of it is read by scripts,
# hooks and CI, never by a model. Pasted whole into every prompt it was 69 KB on the
# origin project, 39 KB of it one list a write guard already enforces. Each step's
# declaration (`steps.<step>.settings` in briefs/facts.json) is the whole of what its
# brief's {{PROJECT_FACTS}} holds.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../facts.sh" || exit 1
fix_real_briefs   # the declarations under test are the ones that ship
REAL_KIT="$(cd "$HERE/../.." && pwd)"
fix_issue 301 OPEN "status:claimed"
driver_state_init 301 --worktree "$REPO"

# A config where every top-level part carries a marker of its own, so what a fact holds
# can be read off it: the declared parts' markers, and nothing else's.
CFG="$FIX/marked.json"
jq -n '{
  repo: "MARK-repo", integrationBranch: "MARK-integrationBranch", law: "MARK-law", standards: "MARK-standards",
  gates: {changed: ["MARK-gates"]}, design: {kit: "MARK-design"}, commit: {formatType: "MARK-commit"},
  changelog: {file: "MARK-changelog"}, tests: {patterns: ["MARK-tests-patterns"], db: {admin: "MARK-tests-db"}},
  kit: {retired: [{module: "MARK-kit-retired", replacedBy: "x"}]}, coordinator: {focusAreas: ["MARK-coordinator"]},
  merge: {mechanical: "MARK-merge"}, labels: {ready: "MARK-labels"}, somethingNew: {any: "MARK-somethingNew"}
}' > "$CFG"
MARKS=$(jq -r '[.. | strings | select(startswith("MARK-"))] | .[]' "$CFG")

# held <step> [kit] — the markers that step's project facts hold, sorted, on one line.
# With a kit named, that kit's facts code and declarations are the ones read.
fact() {
  ( [ -z "${2:-}" ] || { DRIVER_BRIEFS="$2/briefs"; . "$2/driver/facts.sh"; }
    HARNESS_CFG="$CFG" driver_fact_project "$1" ) 2>/dev/null
}
held() { fact "$@" | grep -o 'MARK-[A-Za-z-]*' | sort -u | paste -sd' ' -; }
# declared <step> [kit] — the markers its declaration covers, the same way.
declared() {
  local kit="${2:-$REAL_KIT}"
  jq -r --arg s "$1" --slurpfile c "$CFG" '
    (.steps[$s].settings // []) as $want
    | [ $want[] | split(".") as $p | ($c[0] | try getpath($p) catch null) | .. | strings | select(startswith("MARK-")) ] | unique | join(" ")' \
    "$kit/briefs/facts.json"
}
# asks <step> [kit] — yes when that step's brief carries the placeholder.
asks() { local kit="${2:-$REAL_KIT}" b; b=$(jq -r --arg s "$1" '.steps[$s].brief // empty' "$kit/briefs/facts.json"); grep -q '{{PROJECT_FACTS}}' "$kit/briefs/$b" 2>/dev/null && echo yes || echo no; }

echo "--- every step that asks for the project facts declares what it reads, and is handed exactly that ---"
STEPS=$(jq -r '.steps | keys[]' "$REAL_KIT/briefs/facts.json")
ASKING=""
for s in $STEPS; do [ "$(asks "$s")" = yes ] && ASKING="$ASKING $s"; done
want "the steps whose briefs ask for them" " build plan quick review" "$ASKING"
for s in $ASKING; do
  d=$(declared "$s")
  want "$s: it declares something"                     "yes" "$([ -n "$d" ] && echo yes || echo no)"
  want "$s: its facts hold what it declares, no more"  "$d" "$(held "$s")"
  want_not_in "$s: the build system's own parts are not in it" "MARK-coordinator" "$(held "$s")"
  want_not_in "$s: nor a part the kit has never heard of"     "MARK-somethingNew" "$(held "$s")"
  want_not_in "$s: nor a list a guard enforces"               "MARK-kit-retired" "$(held "$s")"
  want_not_in "$s: nor the test database's address"           "MARK-tests-db" "$(held "$s")"
done
want_in "plan: the gate commands"  "MARK-gates"  "$(held plan)"
want_in "plan: the trunk"          "MARK-integrationBranch" "$(held plan)"
want_in "plan: the design facts"   "MARK-design" "$(held plan)"
want_in "build: the gate commands" "MARK-gates"  "$(held build)"
want_in "review: the design law"   "MARK-law"    "$(held review)"
want_in "quick: the commit convention" "MARK-commit" "$(held quick)"

echo "--- a step that declares nothing is handed nothing, and told so ---"
want "fix declares none"            "" "$(declared fix)"
want "so it holds no setting"       "" "$(held fix)"
want_in "and the fact says why"     "none — " "$(fact fix)"

echo "--- a setting a brief names in its own words is one its step is handed ---"
for s in $ASKING; do
  b=$(jq -r --arg s "$s" '.steps[$s].brief' "$REAL_KIT/briefs/facts.json")
  miss=""
  for tok in $(grep -o '`[a-z][A-Za-z]*\.[A-Za-z.]*`' "$REAL_KIT/briefs/$b" | tr -d '`' | sort -u); do
    case "${tok%%.*}" in gates|design|tests|commit|changelog|law|standards|kit|merge|coordinator|labels) ;; *) continue ;; esac
    jq -e --arg s "$s" --arg t "$tok" '.steps[$s].settings // [] | any(. as $d | $t == $d or ($t | startswith($d + ".")))' "$REAL_KIT/briefs/facts.json" >/dev/null 2>&1 || miss="$miss $tok"
  done
  want "$s: every setting its brief names is declared" "" "$miss"
done

echo "--- through the driver: the prompt's fact file holds the declared settings ---"
facts_of() { # <slot> <step>
  ( export HARNESS_CFG="$CFG"; driver_facts_common 301 "$1" "$2" >/dev/null 2>&1
    grep -o 'MARK-[A-Za-z-]*' "$(driver_fact_dir 301 "$1")/PROJECT_FACTS" | sort -u | paste -sd' ' - )
}
want "plan's fact file"                              "$(declared plan)"  "$(facts_of plan plan)"
want "a build task's slot is the build step's"       "$(declared build)" "$(facts_of build-task-2 build)"
want "the reviewer's slot is the review step's"      "$(declared review)" "$(facts_of review-hunter review)"

echo "--- plants: each guard out of a copy of the kit, its case fails ---"
KITS="$FIX/kits"; mkdir -p "$KITS"; NK=0
kit_copy() { NK=$((NK + 1)); KIT="$KITS/k$NK"; mkdir -p "$KIT"; cp -R "$REAL_KIT/driver" "$REAL_KIT/briefs" "$REAL_KIT/scripts" "$KIT/" 2>/dev/null; }
# plant <label> <file in the kit> <exact text> <replacement> <step> <what the fact then holds that it must not>
plant() {
  kit_copy
  python3 -I -c 'import sys; p, l, r = sys.argv[1], sys.argv[2], sys.argv[3]; s = open(p).read(); n = s.count(l); open(p, "w").write(s.replace(l, r, 1)); sys.exit(0 if n == 1 else 1)' "$KIT/$2" "$3" "$4" \
    || { want "plant landed: $1" "landed" "missed"; return; }
  want_in "planted ($1): the fact now holds it" "$6" "$(held "$5" "$KIT") "
}
plant "the declaration is not read: the whole config goes in" driver/facts.sh \
  '    want=$(driver_step_settings "${1:-}" | jq -Rsc '"'"'split("\n") | map(select(length > 0))'"'"')' \
  '    want=$(jq -c keys "$HARNESS_CFG")' \
  plan "MARK-coordinator"
plant "a declared part brings its neighbours" driver/facts.sh \
  '| reduce ($want[] | split(".")) as $p' '| reduce ($want[] | split(".") | .[0:1]) as $p' \
  plan "MARK-tests-db"
plant "a step may declare the build system's own part" briefs/facts.json \
  '"settings": ["law", "design", "gates"]' '"settings": ["law", "design", "gates", "coordinator"]' \
  review "MARK-coordinator"

suite_end "$FAILED"
