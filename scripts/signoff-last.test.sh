#!/usr/bin/env bash
# signoff-last.test.sh — sign-off comes last, and the finish skill says so in the
# first line after its front matter, carrying shared/signoff-last.md word for word.
# Run: bash "$0"
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
cd "$(dirname "$0")/.." || exit 2
RULE=$(head -1 shared/signoff-last.md 2>/dev/null)
fail=0
ok()  { echo "  ok   — $1"; }
bad() { echo "  FAIL — $1"; fail=1; }
[ -n "$RULE" ] || { bad "shared/signoff-last.md has no rule"; exit 1; }
case "$RULE" in *pixel-change-after-signoff:*) ok "the rule names the trailer" ;;
  *) bad "the rule does not name the pixel-change-after-signoff trailer" ;; esac
for s in skills/finish/SKILL.md; do
  first=$(awk 'NR == 1 && /^---$/ { fm = 1; next } fm && /^---$/ { fm = 0; next } fm { next } NF { print; exit }' "$s")
  [ "$first" = "$RULE" ] && ok "$s leads with it" || bad "$s leads with: $(printf '%s' "$first" | cut -c1-80)"
done
suite_end "$fail"
