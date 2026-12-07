#!/usr/bin/env bash
# pr-proof.sh — a pull request carries its proof: the commands run, what they printed,
# how it was tested and how to undo it.
#
# WHY
#   A reviewer should read the evidence (the Claude Code team's review system). Each
#   build session reports its test red before the change and green with it, and the
#   driver runs every gate by its exit code; both are kept on the ticket's record
#   (build-task-N.proved, self-check.gates.jsonl) and written into the body here, each
#   marked with who ran it: a test run is the build session's own report (the driver
#   does not run it again), a gate is the driver's. ship refuses to open or rewrite a
#   pull request whose body fails `check`.
#
# USAGE
#   pr-proof.sh compose --steps <run's steps dir> [--tier <tier>] [--repo <dir> --base <ref>] [--after-merge]
#       prints `## Proof` (each test as its session reported it, each gate with its exit
#       and its output's tail), then the two
#       lines `How it was tested:` and `How to undo it:`. --repo/--base name a database
#       migration the branch adds in the undo line; --after-merge says the PR's
#       `## After merge` settings are undone by hand.
#   pr-proof.sh check [--tier screen] --body-file <file>|-
#       0 when the body has a `## Proof` section naming at least one command with its
#       exit or as a session's report, a `Screens:` line in it for a screen change, and both lines with text.
#       1 with each missing part on stdout. Lines in a fenced code block never count.
#   2 is a usage error.
set -uo pipefail

usage() { sed -n '/^# USAGE/,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

# A line in the output that would open or close a fence is pushed past the 3-space limit.
_unfence() { sed -E 's/^([[:space:]]{0,3})([`~]{3,})/    \1\2/'; }

compose() {
  local steps="" tier="" repo="" base="" after=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --steps) steps="${2:-}"; shift 2 ;;
      --tier) tier="${2:-}"; shift 2 ;;
      --repo) repo="${2:-}"; shift 2 ;;
      --base) base="${2:-}"; shift 2 ;;
      --after-merge) after=1; shift ;;
      *) usage ;;
    esac
  done
  [ -n "$steps" ] || usage
  local f ntests=0 tfiles="" ngates=0 gnames="" nfix=0 nmerges=0 row
  echo "## Proof"
  echo "The commands this run ran, and what they printed. A test run is reported by the build session that wrote the test: the driver did not run it again. A gate was run by the driver, which read its exit code."
  for f in "$steps"/build-task-*.proved; do
    [ -s "$f" ] || continue
    # A task that changed no code has no command: the run the driver read is its record.
    if jq -e '.answer.noCode | type == "object"' "$f" >/dev/null 2>&1; then
      echo
      echo "**$(jq -r '.title // "a task"' "$f" | tr '\n' ' ')** — no code changed ($(jq -r '.answer.noCode.reason | gsub("\\s+"; " ")' "$f")): CI run $(jq -r '.answer.noCode.run' "$f") concluded success on $(jq -r '.commits[0] // "?"' "$f" | cut -c1-8), read by the driver"
      continue
    fi
    # A trunk merge resolved by hand has no red: self-check's gates below are its record.
    if jq -e '.proof.kind == "trunk-merge-resolved"' "$f" >/dev/null 2>&1; then
      nmerges=$((nmerges + 1))
      echo
      echo "**$(jq -r '.title // "a task"' "$f" | tr '\n' ' ')** — a trunk merge resolved by hand at $(jq -r '.commits[0] // "?"' "$f" | cut -c1-8) ($(jq -r '.proof.files // [] | join(", ")' "$f")); self-check's gates below ran on the branch head"
      continue
    fi
    # A task merged into the one reporting the same commits is that task's report, said once.
    [ "$(jq -r '.merged // false' "$f" 2>/dev/null)" != true ] || continue
    # The session's own report, as it gave it. Nothing here was run by the driver.
    local rep title
    rep=$(jq -c '.answer | (.testFirst // .testDeferred // .testOnly) // empty
                 | select(type == "object" and ((.command // "") != ""))' "$f" 2>/dev/null)
    [ -n "$rep" ] || continue
    title=$(jq -r '.title // "a task"' "$f" | tr '\n' ' ')
    ntests=$((ntests + 1))
    tfiles="$tfiles${tfiles:+, }$(jq -r '.test.file // "?"' <<<"$rep")"
    echo
    if jq -e 'has("break")' <<<"$rep" >/dev/null 2>&1; then
      echo "**$title** — \`$(jq -r '.command' <<<"$rep")\`: reported by the build session, not run again by the driver. A test of code already there: it reports the test red with $(jq -r '.break.file' <<<"$rep") broken and green with it restored, at $(jq -r '.testCommit' <<<"$rep" | cut -c1-8)"
      continue
    fi
    if jq -e 'has("implCommit")' <<<"$rep" >/dev/null 2>&1; then
      echo "**$title** — \`$(jq -r '.command' <<<"$rep")\`: reported by the build session, not run again by the driver. Red before the change (test commit $(jq -r '.testCommit' <<<"$rep" | cut -c1-8)), green with it ($(jq -r '.implCommit' <<<"$rep" | cut -c1-8))"
    else
      echo "**$title** — \`$(jq -r '.command' <<<"$rep")\`: reported by the build session, not run again by the driver. Red at its own commit $(jq -r '.testCommit' <<<"$rep" | cut -c1-8); a later task of this change turns it green"
    fi
    echo "- before the change, as the session reported it:"
    echo '```text'; jq -r '.redOutput // ""' <<<"$rep" | tail -40 | LC_ALL=C tail -c 2000 | _unfence; echo '```'
    if jq -e 'has("greenOutput")' <<<"$rep" >/dev/null 2>&1; then
      echo "- with the change, as the session reported it:"
      echo '```text'; jq -r '.greenOutput // ""' <<<"$rep" | tail -40 | LC_ALL=C tail -c 2000 | _unfence; echo '```'
    fi
  done
  if [ -s "$steps/fix.proofs.jsonl" ]; then
    nfix=$(jq -s '[.[] | select(.proof == "red-green")] | length' "$steps/fix.proofs.jsonl" 2>/dev/null || echo 0)
    if [ "${nfix:-0}" -gt 0 ]; then
      echo
      echo "**Review findings fixed**, each reported red then green by the fix session (not run again by the driver):"
      jq -r 'select(.proof == "red-green") | "- \(.blockerId): \(.why)"' "$steps/fix.proofs.jsonl" 2>/dev/null
    fi
  fi
  if [ -s "$steps/self-check.gates.jsonl" ]; then
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      ngates=$((ngates + 1))
      gnames="$gnames${gnames:+, }$(jq -r '.gate' <<<"$row")"
      echo
      echo "**Gate $(jq -r '.gate' <<<"$row")** — \`$(jq -r '.command' <<<"$row")\`: exit $(jq -r '.exit' <<<"$row")"
      echo '```text'; jq -r '.output // ""' <<<"$row" | _unfence; echo '```'
    done < "$steps/self-check.gates.jsonl"
  fi
  [ "$ntests$ngates$nmerges" != 000 ] || { echo; echo "(none — this run kept no command it ran)"; }
  local screens=""
  if [ "$tier" = screen ]; then
    screens="screens: CI's shots of this head"
    echo
    echo "Screens: CI's shots of this head are the screen evidence: the evidence job takes them and the design check pins each one to this commit. The routes are under Evidence routes."
  fi

  local tested=""
  [ "$ntests" -eq 0 ] || tested="$ntests test$([ "$ntests" -eq 1 ] || echo s) the build session reported red without the change and green with it ($tfiles)"
  [ "$nmerges" -eq 0 ] || tested="$tested${tested:+; }$nmerges trunk merge$([ "$nmerges" -eq 1 ] || echo s) resolved by hand, judged by the gates below"
  [ "${nfix:-0}" -eq 0 ] || tested="$tested${tested:+; }$nfix review finding fix$([ "$nfix" -eq 1 ] || echo es) reported the same way by the fix session"
  [ "$ngates" -eq 0 ] || tested="$tested${tested:+; }$ngates gate$([ "$ngates" -eq 1 ] || echo s) green on this branch ($gnames)"
  [ -z "$screens" ] || tested="$tested${tested:+; }$screens"
  echo
  echo "How it was tested: ${tested:-nothing this run kept}."

  local undo="revert this pull request's squash commit (\`git revert <sha>\`)." mig=""
  if [ -n "$repo" ] && [ -n "$base" ]; then
    mig=$(git -C "$repo" diff --name-only --diff-filter=A "$base"...HEAD 2>/dev/null \
          | grep -E '(^|/)migrations?/|\.sql$' | head -5 | tr '\n' ' ' | sed 's/ $//; s/ /, /g')
  fi
  [ -z "$mig" ] || undo="$undo It adds a database migration ($mig): a revert leaves it applied, so undoing it also needs a migration that reverses it."
  [ "$after" -eq 0 ] || undo="$undo Undo the repository settings under After merge by hand."
  echo "How to undo it: $undo"
}

check() {
  local tier="" bf=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --tier) tier="${2:-}"; shift 2 ;;
      --body-file) bf="${2:-}"; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$bf" ] || usage
  local body
  if [ "$bf" = - ]; then body=$(cat); else body=$(cat "$bf" 2>/dev/null) || { echo "cannot read $bf"; return 2; }; fi
  printf '%s\n' "$body" | awk -v screen="$([ "$tier" = screen ] && echo 1 || echo 0)" '
    # Fenced blocks are output, never a section or a line of the body.
    /^ ? ? ?(```|~~~)/ { fence = !fence; next }
    fence { next }
    { l = $0; gsub(/\*/, "", l) }
    l ~ /^##[ \t]+/ { inproof = (l ~ /^##[ \t]+Proof[ \t]*$/); if (inproof) proof = 1; next }
    inproof && l ~ /`[^`]+`.*(exit [0-9]+|reported by the build session)/ { cmd = 1 }
    inproof && l ~ /^Screens:[ \t]*[^ \t]/ { shots = 1 }
    l ~ /^How it was tested:[ \t]*[^ \t]/ { tested = 1 }
    l ~ /^How to undo it:[ \t]*[^ \t]/ { undo = 1 }
    END {
      bad = 0
      if (!proof) { print "missing: a ## Proof section"; bad = 1 }
      else if (!cmd) { print "missing: the Proof section names no command with its exit or its session'"'"'s report (`<command>` … exit N)"; bad = 1 }
      if (screen && !shots) { print "missing: a Screens: line in the Proof section saying where CI'"'"'s shots are"; bad = 1 }
      if (!tested) { print "missing: a How it was tested: line with text"; bad = 1 }
      if (!undo) { print "missing: a How to undo it: line with text"; bad = 1 }
      exit bad
    }'
}

case "${1:-}" in
  compose) shift; compose "$@" ;;
  check) shift; check "$@" ;;
  *) usage ;;
esac
