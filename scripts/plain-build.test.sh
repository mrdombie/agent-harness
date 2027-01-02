#!/usr/bin/env bash
# plain-build.sh against a throwaway origin, with stand-ins for Claude, GitHub and the install.
# Each case runs the real script from claim to merge and reads what it did.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB=$(mktemp -d "$HOME/.plain-build-test-XXXXXX")   # under $HOME: the worktree root refuses a temp folder
on_exit_keep_status '[ -n "${KEEP_SB:-}" ] || rm -rf "$SB" /tmp/pb-990[0-9]* /tmp/pb-991[0-9]*'
fail=0
ok()  { echo "  ok   — $1"; }
bad() { echo "  FAIL — $1"; fail=$((fail + 1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: wanted '$3', got '$2'"; fi; }
has() { if grep -qE -- "$2" "$3" 2>/dev/null; then ok "$1"; else bad "$1: no '$2' in $3"; fi; }
hasnt() { if grep -qE -- "$2" "$3" 2>/dev/null; then bad "$1: '$2' is in $3"; else ok "$1"; fi; }

for v in $(env | sed -n 's/^\(\(GIT\|HARNESS\|CLAIM\|DRIVER\|SWARM\)_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
for v in $(env | grep -oE '^(GIT|HARNESS|CLAIM|DRIVER|SWARM|PLAIN)_[A-Z_]*'); do unset "$v"; done
unset KIT_ROOT
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@test.local GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@test.local

# The real script beside stand-ins for the three helpers that touch this machine.
mkdir -p "$SB/kit" "$SB/bin"
cp -R "$HERE" "$SB/kit/scripts"
printf '#!/bin/sh\nexit 0\n' > "$SB/kit/scripts/builder-install.sh"
printf '#!/bin/sh\nexit 0\n' > "$SB/kit/scripts/ensure-hooks.sh"
printf '#!/bin/sh\nwhile [ "$1" != -- ]; do shift; done; shift; exec "$@"\n' > "$SB/kit/scripts/machine-gate.sh"
printf '#!/bin/sh\necho announced\n' > "$SB/kit/scripts/announce-shipped.sh"
printf '#!/bin/sh\necho "closed #$1" >> "$FX/closed"\n' > "$SB/kit/scripts/close-ticket.sh"
printf '#!/bin/sh\n[ ! -f "$FX/person" ] || { cat "$FX/person"; exit 1; }\n' > "$SB/kit/scripts/person-stop.sh"
printf '#!/bin/sh\nexit 0\n' > "$SB/bin/osascript"

# GitHub: the ticket, its labels, and a pull request whose state moves one line of $FX/pr on each look.
cat > "$SB/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$FX/gh.log"
q=""; prev=""; for a in "$@"; do [ "$prev" = -q ] && q="$a"; [ "$prev" = --jq ] && q="$a"; prev="$a"; done
out() { if [ -n "$q" ]; then jq -r "$q"; else cat; fi; }
case "$1 $2" in
  "issue view") out < "$FX/ticket.json" ;;
  "issue edit") prev=""; for a in "$@"; do
      [ "$prev" != --add-label ] || jq --arg l "$a" '.labels += [{name:$l}]' "$FX/ticket.json" > "$FX/t" && [ "$prev" = --add-label ] && mv "$FX/t" "$FX/ticket.json"
      [ "$prev" = --remove-label ] && jq --arg l "$a" '.labels |= map(select(.name as $n | ($l|split(",")|index($n))|not))' "$FX/ticket.json" > "$FX/t" && mv "$FX/t" "$FX/ticket.json"
      prev="$a"; done; exit 0 ;;
  "issue comment") cat >/dev/null </dev/null; exit 0 ;;
  "pr list") if [ -f "$FX/opened" ]; then echo '[{"number":77}]'; else echo '[]'; fi | out ;;
  "pr create") touch "$FX/opened"; prev=""; for a in "$@"; do [ "$prev" = --body-file ] && cp "$a" "$FX/body"; prev="$a"; done ;;
  "pr comment") ;;
  "pr view")
    case "$*" in *mergeable*)
      line=$(head -1 "$FX/pr"); [ "$(wc -l < "$FX/pr")" -le 1 ] || { tail -n +2 "$FX/pr" > "$FX/p" && mv "$FX/p" "$FX/pr"; }
      printf '%s' "$line" | jq -c --arg h "$(git -C "$FX/main" ls-remote origin refs/heads/tkt-*/plain | cut -f1)" '. + {headRefOid:$h}' ;;
    *) echo '{"statusCheckRollup":[{"conclusion":"FAILURE","detailsUrl":"https://x/actions/runs/5/job/9"}]}' | out ;; esac ;;
  "run view") echo "the log of the red job" ;;
  "run rerun") ;;
  api*) [ ! -f "$FX/noplan" ] || { echo '{"message":"Upgrade to GitHub Pro or make this repository public to enable this feature."}'; echo 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)' >&2; exit 1; }
    echo '[]' | out ;;
esac
GH
# Claude: answers each named session from $FX/say.<name>, a script run in the worktree.
cat > "$SB/bin/claude" <<'CL'
#!/usr/bin/env bash
name=""; prev=""; for a in "$@"; do [ "$prev" = --name ] && name="$a"; prev="$a"; done
printf '%s | key=%s | %s\n' "$name" "${ANTHROPIC_API_KEY:-none}" "$*" >> "$FX/claude.log"
cat > "$FX/prompt.$name"
s='{"findings":[]}'
f="$FX/say.$name"; [ -f "$f" ] || f="$FX/say.${name%-????????}"   # a name that ends in a commit
[ ! -f "$f" ] || s=$(bash "$f") || { echo '{"type":"result","is_error":true,"api_error_status":429,"result":"You have hit your usage limit"}'; exit 1; }
jq -nc --arg s "$s" '{type:"result",is_error:false,num_turns:3,duration_ms:60000,usage:{},result:$s,structured_output:($s|fromjson? // null)}'
CL
chmod +x "$SB/bin/"* "$SB/kit/scripts/"*.sh

T=9900
new_case() { # a ticket marked ready, a fresh origin
  T=$((T + 1)); export FX="$SB/$T"; mkdir -p "$FX"
  git init -q --bare -b main "$FX/origin.git"; git clone -q "$FX/origin.git" "$FX/main" 2>/dev/null
  cat > "$FX/config" <<JSON
{ "repo":"acme/widgets","integrationBranch":"main","branchPrefix":"tkt-","stateDir":"$FX/state","sisterRepos":[],
  "gates":{"local":["test ! -f broken"],"requiredChecks":["tests"]},
  "labels":{"drafting":"st:drafting","ready":"st:ready","claimed":"st:claimed","inReview":"st:review","gated":"st:gated","partial":"st:partial",
   "blocked":"st:blocked","parked":"st:parked","externalBlocked":"st:ext","needsHuman":"st:human","pmDecision":"st:pmd","pmTrack":"st:pmt",
   "hold":"hold:human","decision":["st:pmt"]}}
JSON
  echo start > "$FX/main/README"; git -C "$FX/main" add README; git -C "$FX/main" commit -qm init; git -C "$FX/main" push -q origin main
  jq -n --argjson t "$T" '{number:$t,title:"Add a thing",body:"Add it.",state:"OPEN",labels:[{name:"st:ready"}],comments:[{author:{login:"pm"},createdAt:"2026-01-01",body:"RULE FROM A COMMENT"}]}' > "$FX/ticket.json"
  echo 'echo code > thing; git add thing; git commit -qm "feat: add a thing"; echo done' > "$FX/say.write"
  pr '{"state":"MERGED"}'
}
pr() { printf '%s\n' "$@" > "$FX/pr"; }
checks_() { printf '{"state":"OPEN","mergeable":"MERGEABLE","statusCheckRollup":[%s]}' "$1"; }
c() { printf '{"name":"%s","status":"COMPLETED","conclusion":"%s","startedAt":"1","detailsUrl":"https://x/actions/runs/5/job/9"}' "$1" "$2"; }
run() {
  ( cd "$FX/main" && PATH="$SB/bin:$PATH" HARNESS_MAIN_REPO="$FX/main" HARNESS_CFG_PATH="$FX/config" HARNESS_WORKTREE_ROOT="$FX/trees" \
    ANTHROPIC_API_KEY=sk-must-not-pass PLAIN_QUIET=3 PLAIN_LOOK=1 PLAIN_NAP=0 PLAIN_RETRY_NAP=0 MACHINE_GATE_OFF=1 \
    perl -e 'alarm 90; exec @ARGV' bash "$SB/kit/scripts/plain-build.sh" "$T" ) > "$FX/out" 2>&1; RC=$?
}
log() { echo "$FX/state/plain/$T/log"; }
sessions() { cut -d' ' -f1 "$FX/claude.log" | tr '\n' ' '; }

if suite_case "a clean piece goes from ready to merged with nobody stepping in"; then
  new_case; run
  is "exit" "$RC" 0
  is "one writing session and one review" "$(sessions)" "write review "
  has "the comment reached the writer" "RULE FROM A COMMENT" "$FX/prompt.write"
  has "the comment reached the reviewer" "RULE FROM A COMMENT" "$FX/prompt.review"
  has "the writer is pinned to Opus 5.6" "^write \| .*--model claude-opus-5-6 " "$FX/claude.log"
  hasnt "no key reached a session" "sk-must-not-pass" "$FX/claude.log"
  has "the pull request carries the queue's label" "pr create .*--base main .*--label mergify-trial" "$FX/gh.log"
  has "the pull request closes its ticket" "Closes #$T" "$FX/body"
  has "the ticket was closed after the merge" "closed #$T" "$FX/closed"
  is "the claim was released" "$(git -C "$FX/main" ls-remote origin 'refs/claims/*' | wc -l | tr -d ' ')" 0
  [ ! -d "$FX/trees/tkt-$T-plain" ] && ok "the working copy is gone" || bad "the working copy is gone"
  [ ! -d "/tmp/pb-$T" ] && ok "its temporary folder is gone" || bad "its temporary folder is gone"
fi

if suite_case "a builder's folder leaves out what worktree.sparseExclude names, and what merges still holds it"; then
  new_case
  mkdir -p "$FX/main/docs/evidence/1"; echo png > "$FX/main/docs/evidence/1/a.png"; echo '{}' > "$FX/main/docs/evidence/1/plan.json"
  git -C "$FX/main" add docs; git -C "$FX/main" commit -qm shots; git -C "$FX/main" push -q origin main
  jq '.worktree={sparseExclude:["docs/evidence/**/*.png"]}' "$FX/config" > "$FX/t" && mv "$FX/t" "$FX/config"
  echo 'find docs -type f > "$FX/seen"; echo code > thing; git add -A; git commit -qm "feat: add a thing"' > "$FX/say.write"; run
  is "exit" "$RC" 0
  is "the picture is not in the folder, the plan beside it is" "$(cat "$FX/seen")" docs/evidence/1/plan.json
  is "what merged still holds the picture" "$(git -C "$FX/main" fetch -q origin "tkt-$T/plain" && git -C "$FX/main" ls-tree -r --name-only FETCH_HEAD | grep -c 'a.png')" 1
fi

if suite_case "a ticket that is not ready is not built"; then
  new_case; jq '.labels=[{name:"st:gated"}]' "$FX/ticket.json" > "$FX/t" && mv "$FX/t" "$FX/ticket.json"; run
  is "exit" "$RC" 3; [ ! -f "$FX/claude.log" ] && ok "no session ran" || bad "no session ran"
fi

if suite_case "findings and red checks go back to the same session together, then the fix alone is read"; then
  new_case
  echo 'echo code > thing; touch broken; git add .; git commit -qm "feat: add a thing"' > "$FX/say.write"
  echo 'echo "{\"findings\":[{\"grade\":\"major\",\"file\":\"thing\",\"line\":1,\"what\":\"WRONG THING\",\"why\":\"because\"}]}"' > "$FX/say.review"
  echo 'git rm -q broken; echo better > thing; git commit -qam "fix: the review"' > "$FX/say.fix-review"
  run
  is "exit" "$RC" 0
  is "sessions" "$(sessions)" "write review fix-review review-fix "
  has "the finding reached the writer" "WRONG THING" "$FX/prompt.fix-review"
  has "the red check reached it in the same message" "test ! -f broken" "$FX/prompt.fix-review"
  has "it was the same session" "^fix-review .*--resume" "$FX/claude.log"
  has "a plant it did not touch is left to the night" "Run a plant again only if you changed it" "$FX/prompt.fix-review"
  is "what merged has the fix" "$(git -C "$FX/main" fetch -q origin "tkt-$T/plain" && git -C "$FX/main" show FETCH_HEAD:thing)" better
fi

if suite_case "a minor finding with every check green still goes back"; then
  new_case
  echo 'echo "{\"findings\":[{\"grade\":\"minor\",\"file\":\"thing\",\"line\":1,\"what\":\"SMALL THING\",\"why\":\"because\"}]}"' > "$FX/say.review"
  echo 'echo better > thing; git commit -qam "fix: the review"' > "$FX/say.fix-review"; run
  is "exit" "$RC" 0; is "sessions" "$(sessions)" "write review fix-review "
  has "it reached the writer" "SMALL THING" "$FX/prompt.fix-review"
fi

if suite_case "the local checks run once, whatever the fix rounds do: the pull request is the re-check"; then
  new_case; mkdir -p "$FX/state/plain"; printf 'echo x >> $FX/ran; test ! -f broken\n' > "$FX/state/plain/checks.txt"
  echo 'echo code > thing; touch broken; git add .; git commit -qm "feat: add a thing"' > "$FX/say.write"
  echo 'git rm -q broken; git commit -qm "fix: it"' > "$FX/say.fix-review"
  pr "$(checks_ "$(c tests FAILURE)")" '{"state":"MERGED"}'
  echo 'echo fixed > thing; git commit -qam "fix: the red test"' > "$FX/say.fix-ci"; run
  is "exit" "$RC" 0
  is "run once, through a review fix and a CI fix" "$(wc -l < "$FX/ran" | tr -d ' ')" 1
fi

if suite_case "the quick checks run just before the push, so they see what a fix round added"; then
  new_case; mkdir -p "$FX/state/plain"; printf '# quick\necho x >> $FX/ran; test ! -f late\n' > "$FX/state/plain/scans.txt"
  cp "$FX/state/plain/scans.txt" "$FX/state/plain/checks.txt"   # named in both: it is a quick one
  echo 'echo "{\"findings\":[{\"grade\":\"minor\",\"file\":\"thing\",\"line\":1,\"what\":\"SMALL THING\",\"why\":\"because\"}]}"' > "$FX/say.review"
  echo 'touch late; git add .; git commit -qm "fix: the review"' > "$FX/say.fix-review"
  echo 'git rm -q late; git commit -qm "fix: the quick check"' > "$FX/say.fix-scan"; run
  is "exit" "$RC" 0
  is "the red one went back to the writer before the push" "$(sessions | sed 's/scan-[0-9a-f]*/scan/')" "write review fix-review fix-scan "
  is "what merged does not hold it" "$(git -C "$FX/main" fetch -q origin "tkt-$T/plain" && git -C "$FX/main" ls-tree --name-only FETCH_HEAD | grep -c '^late$')" 0
  is "one run, none beside the review" "$(wc -l < "$FX/ran" | tr -d ' ')" 1
  new_case; mkdir -p "$FX/state/plain"; echo 'test ! -f late' > "$FX/state/plain/scans.txt"
  echo 'touch late; git add .; git commit -qm "feat: late"' > "$FX/say.write"; run
  is "left red: the pull request decides" "$RC" 0
  has "and it says so" "read the red quick checks and changed nothing" "$(log)"
fi

if suite_case "a local red the writer leaves is decided by the pull request, never by nobody"; then
  new_case; echo 'touch broken; git add .; git commit -qm "feat: broken"' > "$FX/say.write"
  pr "$(checks_ "$(c tests SUCCESS)")" '{"state":"MERGED"}'; run
  is "green there: it goes on by itself" "$RC" 0
  has "and says so" "the pull request's run decides" "$(log)"
  new_case; echo 'touch broken; git add .; git commit -qm "feat: broken"' > "$FX/say.write"
  pr "$(checks_ "$(c tests FAILURE)")"; run
  is "red there too: it stops" "$RC" 1
  has "the ticket says why" "issue comment $T" "$FX/gh.log"
  has "the ticket is parked" "st:parked" "$FX/ticket.json"
fi

if suite_case "a build an older version left at recheck goes on to its push"; then
  new_case; echo 'echo code > thing; git add thing; git commit -qm "feat: x"' > "$FX/say.write"
  echo 'printf recheck > "$FX/state/plain/'"$T"'/phase"; kill -9 $(cat "$FX/state/plain/'"$T"'/pid"); sleep 1; exit 1' > "$FX/say.review"; run
  rm "$FX/say.review"; sleep 1; run
  is "exit" "$RC" 0; has "it opened its pull request" "pr create" "$FX/gh.log"
fi

if suite_case "a red test on GitHub goes back to the session; a red nobody needs does not"; then
  new_case; pr "$(checks_ "$(c tests FAILURE)")" '{"state":"MERGED"}'
  echo 'echo fixed > thing; git commit -qam "fix: the red test"' > "$FX/say.fix-ci"; run
  is "exit" "$RC" 0; has "the job log was fetched" "the log of the red job" "$FX/state/plain/$T/ci-red.txt"
  is "the fix was pushed" "$(git -C "$FX/main" fetch -q origin "tkt-$T/plain" && git -C "$FX/main" show FETCH_HEAD:thing)" fixed
  new_case; pr "$(checks_ "$(c tests SUCCESS),$(c 'nice to have' FAILURE)")" '{"state":"MERGED"}'; run
  is "an unneeded red wakes nobody" "$(sessions)" "write review "
fi

if suite_case "a needed red is acted on once its own run has ended, whatever other runs are doing"; then
  other() { c "$1" "$2" | sed 's#runs/5#runs/6#'; }; going='"status":"IN_PROGRESS","conclusion":""'
  hung=$(other kit '' | sed "s/\"status\":\"COMPLETED\",\"conclusion\":\"\"/$going/")
  new_case; pr "$(checks_ "$(c tests FAILURE),$hung")" '{"state":"MERGED"}'
  echo 'echo fixed > thing; git commit -qam "fix: the red test"' > "$FX/say.fix-ci"; run
  has "another run hangs: the session is woken" "^fix-ci" "$FX/claude.log"
  new_case; pr "$(checks_ "$(c tests FAILURE),$(other kit CANCELLED)")" '{"state":"MERGED"}'
  echo 'echo fixed > thing; git commit -qam "fix: the red test"' > "$FX/say.fix-ci"; run
  has "another run was cut off: the session is woken" "^fix-ci" "$FX/claude.log"
  new_case; pr "$(checks_ "$(c tests FAILURE),$(sed 's#runs/6#runs/5#' <<<"$hung")")" '{"state":"MERGED"}'; run
  is "its own run still going: it waits" "$(sessions)" "write review "
fi

if suite_case "a written build gives its place up while GitHub tests it, and takes it back to fix a red"; then
  pend=$(checks_ "$(c tests '' | sed 's/"status":"COMPLETED"/"status":"IN_PROGRESS"/')")
  new_case; pr "$pend" '{"state":"MERGED"}'; run
  is "exit" "$RC" 0; is "waiting: it is marked" "$([ -e "$FX/state/plain/$T/waiting" ] && echo marked)" marked
  new_case; pr "$pend" "$(checks_ "$(c tests FAILURE)")" '{"state":"MERGED"}'
  echo 'ls "$FX"/state/plain/*/waiting > "$FX/seen" 2>/dev/null; echo fixed > thing; git commit -qam "fix: the red test"' > "$FX/say.fix-ci"; run
  has "the red woke the session" "^fix-ci" "$FX/claude.log"; is "fixing: it is not marked" "$(cat "$FX/seen")" ""
fi

if suite_case "a cut-off run is run again and wakes nobody"; then
  new_case; pr "$(checks_ "$(c tests FAILURE),$(c 'unit 1' TIMED_OUT)")" '{"state":"MERGED"}'; run
  is "exit" "$RC" 0; has "the run was started again" "run rerun 5 --failed" "$FX/gh.log"
  is "no session was woken" "$(sessions)" "write review "
fi

if suite_case "a clash is merged by the session that wrote the piece"; then
  new_case; pr '{"state":"OPEN","mergeable":"CONFLICTING","statusCheckRollup":[]}' '{"state":"MERGED"}'
  echo 'echo merged >> thing; git commit -qam "merge: main"' > "$FX/say.merge-trunk"; run
  is "exit" "$RC" 0; has "it was asked" "^merge-trunk.*--resume" "$FX/claude.log"
fi

if suite_case "out of the merge queue: asked back once, then given to the session"; then
  new_case; Q="$(checks_ "$(c tests SUCCESS),$(c 'Mergify Merge Queue' FAILURE)")"; pr "$Q" "$Q" '{"state":"MERGED"}'
  echo 'echo again >> thing; git commit -qam "merge: main"' > "$FX/say.merge-trunk"; run
  is "exit" "$RC" 0; is "requeued once" "$(grep -c '@mergifyio requeue' "$FX/gh.log")" 1
  has "then the session was asked" "^merge-trunk" "$FX/claude.log"
fi

if suite_case "a usage limit is waited out, not a stop"; then
  new_case; cat > "$FX/say.write" <<'S'
[ -f "$FX/limited" ] || { touch "$FX/limited"; exit 1; }
echo code > thing; git add thing; git commit -qm "feat: add a thing"
S
  run; is "exit" "$RC" 0; has "it says what it waited on" "usage limit" "$(log)"
fi

if suite_case "a person's stop wins at the push"; then
  new_case; echo 'echo code > thing; git add thing; git commit -qm "feat: x"; echo "held by a person" > "$FX/person"' > "$FX/say.write"; run
  is "it stopped" "$RC" 1; hasnt "no pull request" "pr create" "$FX/gh.log"
fi

if suite_case "killed part-way, it carries on with the same session"; then
  new_case; echo 'kill -9 $(cat "$FX/state/plain/'"$T"'/pid"); sleep 1; exit 1' > "$FX/say.write"; run
  first=$(cat "$FX/state/plain/$T/session")
  rm "$FX/say.write"; echo 'echo code > thing; git add thing; git commit -qm "feat: add a thing"' > "$FX/say.write-again"
  sleep 1; run
  is "exit" "$RC" 0; has "resumed the first session" "^write-again.*--resume $first" "$FX/claude.log"
fi

if suite_case "with no branch rules on GitHub, the config's required checks still count"; then
  new_case; touch "$FX/noplan"; pr "$(checks_ "$(c tests FAILURE)")" '{"state":"MERGED"}'
  echo 'echo fixed > thing; git commit -qam "fix: the red test"' > "$FX/say.fix-ci"; run
  is "exit" "$RC" 0; has "it says so" "no branch rules" "$(log)"; has "a red required test still went back" "^fix-ci" "$FX/claude.log"
fi

if suite_case "a session that hangs is ended and tried again"; then
  new_case; cat > "$FX/say.write" <<'S'
[ -f "$FX/hung" ] || { touch "$FX/hung"; exec sleep 300; }
echo code > thing; git add thing; git commit -qm "feat: add a thing"
S
  run; is "exit" "$RC" 0; has "it says why" "said nothing for 3 seconds" "$(log)"
fi

if suite_case "its own stop is marked as the machine's, not a person's"; then
  new_case; pr '{"state":"CLOSED"}'; run
  is "it stopped" "$RC" 1; has "the mark is on the comment" "harness:machine" "$FX/gh.log"
fi

if suite_case "the review reads with the writer's model, in a session of its own, and may not edit"; then
  new_case; run
  is "exit" "$RC" 0
  is "one model for both" "$(grep -E '^(write|review) ' "$FX/claude.log" | grep -oE 'model claude-[a-z0-9-]+' | sort -u)" "model claude-opus-5-6"
  is "the review resumes nobody's session" "$(grep '^review ' "$FX/claude.log" | grep -cE -- '--(resume|session-id)')" 0
  has "the review cannot edit" "^review .* Edit Write NotebookEdit" "$FX/claude.log"
  hasnt "the writer still can" "^write .* Edit Write NotebookEdit" "$FX/claude.log"
fi

if suite_case "one build takes several tickets: all are claimed, read, closed and released"; then
  new_case; mkdir -p "$FX/state/plain"; echo "$T 8801 8802" > "$FX/state/plain/groups.txt"
  echo 'git ls-remote origin "refs/claims/*" > "$FX/held"; echo code > thing; git add thing; git commit -qm "feat: add a thing"' > "$FX/say.write"; run
  is "exit" "$RC" 0
  is "still one writing session and one review" "$(sessions)" "write review "
  is "the writer has them in order" "$(grep -oE '^THE TICKET  #[0-9]+' "$FX/prompt.write" | tr -dc '0-9\n' | tr '\n' ' ')" "$T 8801 8802 "
  is "each with its comments" "$(grep -c 'RULE FROM A COMMENT' "$FX/prompt.write")" 3
  is "so has the reviewer" "$(grep -c '^THE TICKET  #' "$FX/prompt.review") $(grep -c 'RULE FROM A COMMENT' "$FX/prompt.review")" "3 3"
  has "the writer is told they are one change" "This build takes 3 tickets" "$FX/prompt.write"
  is "one pull request closes them all" "$(grep '^Closes #' "$FX/body" | tr -dc '0-9\n' | tr '\n' ' ')" "$T 8801 8802 "
  is "each is closed after the merge" "$(tr -dc '0-9\n' < "$FX/closed" | tr '\n' ' ')" "$T 8801 8802 "
  is "all three were taken while it was built" "$(sed 's#.*/##' "$FX/held" | sort -n | tr '\n' ' ')" "8801 8802 $T "
  is "no claim is left" "$(git -C "$FX/main" ls-remote origin 'refs/claims/*' | wc -l | tr -d ' ')" 0
fi

if suite_case "a build of one ticket hears nothing about several, and both sessions look for the one owner"; then
  new_case; run
  hasnt "nothing about several" "This build takes" "$FX/prompt.write"
  has "the writer looks for the owner first" "One job has one owner" "$FX/prompt.write"
  has "the reviewer looks for a second one" "another place that does the same job" "$FX/prompt.review"
fi

if suite_case "each session is told what the other running builds are writing, and only the running ones"; then
  new_case; P="$FX/state/plain"; mkdir -p "$P/7701" "$P/7702" "$P/7703" "$FX/wt-live" "$FX/wt-dead"
  echo '{"title":"Alive"}' > "$P/7701/ticket.json"; echo $$ > "$P/7701/pid"; echo "$FX/wt-live" > "$P/7701/wt"
  echo '{"title":"Dead"}' > "$P/7702/ticket.json"; echo 999999 > "$P/7702/pid"; echo "$FX/wt-dead" > "$P/7702/wt"
  echo '{"title":"Gone"}' > "$P/7703/ticket.json"; echo $$ > "$P/7703/pid"; echo "$FX/wt-gone" > "$P/7703/wt"
  run
  for s in write review; do
    has "$s: the running one, with its working copy" "^- #7701 Alive: $FX/wt-live" "$FX/prompt.$s"
    hasnt "$s: not a stopped one, one whose copy is gone, or itself" "^- #(7702|7703|$T) " "$FX/prompt.$s"
  done
  has "the reviewer grades what two of them add" "a second place doing one job: major" "$FX/prompt.review"
fi

if suite_case "a build on its own is told of no others"; then
  new_case; run
  hasnt "the writer" "OTHER BUILDS UNDER WAY" "$FX/prompt.write"
  hasnt "the reviewer" "OTHER BUILDS UNDER WAY" "$FX/prompt.review"
fi

based() { # this ticket stands on 7700: written, in its checks, its branch holding `under`
  new_case; P="$FX/state/plain"; mkdir -p "$P/7700"; echo "$T 7700" > "$P/onto.txt"; echo "${1:-check}" > "$P/7700/phase"
  jq '.labels=[{name:"st:gated"}]' "$FX/ticket.json" > "$FX/t" && mv "$FX/t" "$FX/ticket.json"
  ( cd "$FX/main" && git switch -qc tkt-7700/plain && echo under > under && git add under && git commit -qm "feat: under" && git switch -q main )
  # The base merges while this one is being read: squashed, and changed by its own review.
  cat > "$FX/say.review" <<S
( cd "$FX/main" && echo "${2:-under, fixed}" > under && git add under && git commit -qm "squashed: under" && git push -q origin main ); echo merged > "$P/7700/phase"; echo '{"findings":[]}'
S
}
merged_file() { git -C "$FX/main" fetch -q origin "tkt-$T/plain" main && git -C "$FX/main" show "FETCH_HEAD:$1"; }

if suite_case "a build that stands on a written one starts before it merges, and carries only its own work"; then
  based; run
  is "exit" "$RC" 0
  has "the writer is told what it stands on" "already holds #7700" "$FX/prompt.write"
  cut=$(git -C "$FX/main" rev-parse tkt-7700/plain)
  has "it is reviewed from there" "Review the change $cut..HEAD" "$FX/prompt.review"
  is "its branch has its own commit alone" "$(git -C "$FX/main" fetch -q origin main "tkt-$T/plain:got" && git -C "$FX/main" log --format=%s origin/main..got)" "feat: add a thing"
  is "on what the other one became" "$(merged_file under)" "under, fixed"
  is "a clean move wakes nobody" "$(sessions)" "write review "
  is "it moved before it was pushed" "$(grep -oE 'moved 1 commits|pushed' "$(log)" | tr '\n' ' ')" "moved 1 commits pushed "
fi

if suite_case "the project's own-tests run is compared with where this build's own work begins"; then
  own_run() { printf '#!/bin/sh\necho "$*" >> "$FX/npm"\n' > "$SB/bin/npm"; chmod +x "$SB/bin/npm"
    printf 'npm run test:own\nnpm run lint:changed\n' > "$FX/state/plain/checks.txt"; run; rm -f "$SB/bin/npm"; }
  based; own_run
  is "on another build: from its cut, and no other check is told" "$(cat "$FX/npm")" \
    "run test:own -- $(git -C "$FX/main" rev-parse tkt-7700/plain)
run lint:changed"
  new_case; mkdir -p "$FX/state/plain"; own_run
  is "on the trunk: from the trunk" "$(head -1 "$FX/npm")" "run test:own -- origin/main"
fi

if suite_case "a build that clashes with what its base became is moved by its own session"; then
  based check other; echo 'echo mine > under; git commit -qam "feat: mine"' > "$FX/say.write"
  cat > "$FX/say.settle" <<'S'
git rebase -q --onto origin/main "$(cat "$FX"/state/plain/99*/cut)" >/dev/null 2>&1
echo both > under; git add under
GIT_EDITOR=true git rebase --continue >/dev/null 2>&1
echo done
S
  run
  is "exit" "$RC" 0; has "it was asked, in the same session" "^settle .*--resume" "$FX/claude.log"
  is "what it pushed holds both" "$(merged_file under)" both
  based check other; echo 'echo mine > under; git commit -qam "feat: mine"' > "$FX/say.write"; run
  is "left where it was, it stops" "$RC" 1; hasnt "and nothing was pushed" "pushed" "$(log)"
fi

if suite_case "a build waits for its base, and does not start on one that is still being written"; then
  based write; run; is "still being written" "$RC" 3
  based; mv "$FX/say.review" "$FX/merge-later"
  cat > "$FX/say.review" <<'S'
( sleep 3; ls "$FX"/state/plain/*/waiting > "$FX/seen"; bash "$FX/merge-later" ) >/dev/null 2>&1 &
echo '{"findings":[]}'
S
  run
  is "exit" "$RC" 0; has "it says what it waits for" "waiting for ticket 7700" "$(log)"
  has "and gives its place up meanwhile" "/waiting$" "$FX/seen"
fi

# A Postgres whose databases are files in $FX/dbs, and a check that runs on one.
on_a_server() { # <the check, a shell line>
  new_case; mkdir -p "$FX/dbs"
  printf '#!/bin/sh\nfor n; do :; done; touch "$FX/dbs/$n"; echo "made $n" >> "$FX/dbs.log"\n' > "$SB/bin/createdb"
  printf '#!/bin/sh\nfor n; do :; done; rm -f "$FX/dbs/$n"\n' > "$SB/bin/dropdb"
  cat > "$SB/bin/psql" <<'SH'
#!/bin/sh
[ ! -f "$FX/silent" ] || { echo "too many clients already" >&2; exit 2; }
for q; do :; done
n=${q#*\'}
[ ! -f "$FX/dbs/${n%%\'*}" ] || echo 1
SH
  chmod +x "$SB/bin/"*
  printf '%s\n' "$1" > "$FX/check.sh"
  jq --arg c "sh $FX/check.sh" '.gates.local=[$c] | .tests.db={admin:"postgresql://x/postgres",urlTemplate:"postgresql://x/{name}"}' "$FX/config" > "$FX/c" && mv "$FX/c" "$FX/config"
}
made() { grep -c . "$FX/dbs.log"; }

if suite_case "checks that failed because their database went away run again on a new one"; then
  on_a_server '[ ! -f "$FX/once" ] || exit 0; touch "$FX/once"; rm -f "$FX/dbs/"*; echo "database does not exist"; exit 1'
  run
  is "exit" "$RC" 0; has "it says so" "the test database went away while checks ran" "$(log)"
  has "the checks were green the second time" "checks: exit 0" "$(log)"
  is "no session was sent a red that was not its own" "$(sessions)" "write review "
  is "one database for the writing, two for the checks" "$(made)" 3
fi

if suite_case "a database that goes away every time, or a server that never answers, ends as a red"; then
  for how in 'rm -f "$FX/dbs/"*' 'touch "$FX/silent"'; do
    on_a_server "echo ran >> \"\$FX/ran\"; $how; exit 1"; echo 'rm -f "$FX/silent"; echo done' > "$FX/say.fix-review"
    run
    is "the checks ran three times" "$(grep -c . "$FX/ran")" 3
    has "the writer was told" "went away under these checks three times" "$FX/prompt.fix-review"
  done
fi

if suite_case "a red on a database that is still there is the change's own, and runs once"; then
  on_a_server 'test ! -f broken'
  echo 'echo code > thing; touch broken; git add .; git commit -qm "feat: add a thing"; echo done' > "$FX/say.write"
  echo 'git rm -q broken; git commit -qm "fix: whole"; echo done' > "$FX/say.fix-review"
  run
  is "exit" "$RC" 0; has "the checks were red" "checks: exit 1" "$(log)"; hasnt "nothing went away" "went away" "$(log)"
  is "the red went to the writer" "$(sessions)" "write review fix-review "
fi

suite_end "$fail"
