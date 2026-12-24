---
name: bug
description: "Take a bug from the operator's outline to merged, in one motion: reproduce → file → build → merge to develop. Runs the whole chain without stopping between stages, except the design pause when pixels change. Usage: /agent-harness:bug \"<what's broken>\" | /agent-harness:bug NNNN (an already-filed bug)"
---

You are running `/agent-harness:bug`. The operator describes a bug; you take it all the way to merged on
`develop` and report back. This command is the **chain** — it owns no logic of its
own, it sequences `systematic-debugging` → `/agent-harness:file` → `/design` (only if
pixels move) → `scripts/plain-build.sh`, and refuses to skip a link.

**One bug at a time.** Do not start, offer, or triage other work while a `/agent-harness:bug` run
is open. The whole point is that the operator points at one thing and it goes away.

## Args — `/agent-harness:bug $ARGUMENTS`

- **quoted prose** → a new bug. Start at Step 1.
- **a bare number** (e.g. `9142`) → a bug already filed. Read the issue, then start
  at Step 1 anyway — an existing ticket is a *report*, not a reproduction, and
  Step 1 is what turns it into one. Skip Step 2's `gh issue create`; update the
  existing issue instead.
- **empty** → ask the operator what's broken. One question, then run.

## Step 1 — Reproduce before you write anything

Reproducing runs tests and dev servers, so wait for the machine first:

```bash
# Heavy work waits for the machine. 75 = still busy, nothing started — run it again.
"${CLAUDE_PLUGIN_ROOT}/scripts/machine-gate.sh" wait --max "${MACHINE_GATE_MAX_WAIT:-100}" || exit $?
```

While CPU idle is under `swarm.minCpuIdle` (default 15%) it prints
`machine busy (cpu idle N%, floor F%), waiting` and re-checks; 75 means run
the same line again. It never fails the bug and it is never skipped.

Run **`superpowers:systematic-debugging`**. No ticket, no branch, no fix until the
fault is proven in the code or on a live surface.

This step is non-negotiable because a bug ticket's value is the reproduction, not
the description — `/agent-harness:file` already says so for exactly this reason. Filing from
The operator's prose alone produces an AC that is a guess, and a guessed AC produces a fix
that closes the ticket without fixing the bug.

Three failure modes to check for by name before you accept a diagnosis:

- **Fix the matrix, not the reported cell.** A "UI says X, engine says Y" bug is
  never one string. #9160 bounced three times off its UI review, each blocker the same
  defect one enum further out. Enumerate the full matrix and fix all of it.
- **Wired ≠ running.** Query UAT before you diagnose a surface. A module with a
  green unit suite may not be reachable from the app at all.
- **Re-verify the premise.** If the operator says "X is broken", confirm X exists and is
  what they mean. Some reports are about the feature next to the one named.

Come out of this step with: the reproduction, the root cause, and the file:line.

## Step 2 — File the ticket

**Grade it first** (the table in `/agent-harness:file`). A Nit is dropped. Anything
else is filed as below and fixed in this run: there is no polish list to park a
Minor on (the owner, 2026-11-02).

Now run **`superpowers:brainstorming`** over the *fix*, not the fault. Step 1 settled
what is broken; brainstorming settles how far the fix reaches — scope, edge cases,
what stays broken on purpose. The PM asked for this interrogation explicitly (Dom, 2026-08); do not
collapse it into a one-line ticket because the root cause looks obvious.

Post it:

```bash
KIT_ROOT="${CLAUDE_PLUGIN_ROOT}"; . "$KIT_ROOT/scripts/toolkit-env.sh" || exit 1
gh issue create --repo "$REPO_SLUG" \
  --title "fix(<scope>): <what stops being broken>" \
  --body-file <the spec> \
  --label "$LBL_DRAFTING,P?,type:bug,area:?,effort:?"
```

- The **reproduction and root cause go in the AC**, not in prose above it. Same for
  any stack decision the fix commits to.
- `gh label list --repo "$REPO_SLUG"` is the source of truth for labels, not
  memory. A ticket missing `area:` or `status:` is found by nothing that lists or builds tickets.
- **Never file as `$LBL_IN_REVIEW` (in-review)** — a ticket in that state with no PR is held by
  nothing and offered to no one.
- Do **not** guess a `needs:` label at filing time.

Leave it in `$LBL_DRAFTING` until Step 4 starts the build: a ready ticket can be picked up
by the next `scripts/plain-start.sh` pass.

## Step 3 — Design pause, only if pixels change

If the fix alters anything visible, stop and hand it to **`/design <surface> "<brief>"`**
in a worktree of its own. It pauses at the preview URL for the operator's approval, with
nothing merged.

A human approves pixels. Send the operator the **URL, not a screenshot**. Wait for approval
before the build starts.

Before any picture of the target goes to the operator, run the `design-critic` agent in
**picture mode** on it, with the project's `design.reference` and the current screen. On
`KIT: DRIFT` it is redrawn and checked again; it is sent only on `KIT: MATCH`, and the
comment carrying its URL says `KIT: MATCH`. The picture follows `shared/picture-rules.md`:
every frame a named evidence region on laptop and phone, real data drawn (duplicate
names, the longest names, the empty state, scrolled), and
`python3 -I "$KIT_ROOT/scripts/picture-evidence.py" lint` passes before it is sent.

On a new or redesigned screen (`bash "$KIT_ROOT/scripts/flow-audit.sh" owed <its labels>`
exits 0) the picture also takes the `/agent-harness:flows` audit: the `flow-cartographer` on
`flow-audit.sh brief cartographer`, then the `flow-checker` on `flow-audit.sh brief checker`
against its clickable story: the Storybook page the project's `/design` picture phase builds,
at the URL `flow-audit.sh story <surface>` prints. When that exits 2 the picture has
no clickable story: park the bug for the operator with that reason and send nothing; never
skip the audit. Its STRANDS and LIES fixes join the critic's Critical/Major fixes
in the same single redraw; then the `flow-checker` runs again on just the open STRANDS/LIES
rows (`brief checker ... --only <ids>`), and its verdicts replace those rows in the ledger. The
critic still runs once. Post the report on the ticket, its one home:
`flow-audit.sh report post <ticket> <report.md>`. The picture is sent only when
`flow-audit.sh gate <report.md>` exits 0.

Once the operator approves the picture, publish it for every machine before the build
starts: `bash "$KIT_ROOT/scripts/picture-approve.sh" <ticket> <picture.html>` (a secret
gist and a **Picture for any machine** comment on the ticket; rerunning is a no-op).

If nothing visible changes, skip to Step 4. Do not invent a design phase for a
backend fix.

## Step 4 — Build it

Say on the ticket, before the build starts, everything Step 1 settled: the whole matrix to
fix, never the one cell the operator saw; the test that must fail first; what stays broken
on purpose. The build reads the ticket and its comments and nothing else from this session.

Then promote it, `$LBL_DRAFTING` → `$LBL_READY`. `/agent-harness:file` keeps these separate
deliberately, and this is the deliberate act: the operator authorised the build by invoking
`/agent-harness:bug`. Start it from a checkout of the project, in the background
(`run_in_background`):

```bash
KIT_ROOT="${CLAUDE_PLUGIN_ROOT}"; . "$KIT_ROOT/scripts/toolkit-env.sh" || exit 1
issue_status_set <the issue number> "$LBL_READY"
bash "$KIT_ROOT/scripts/plain-build.sh" <the issue number>
```

It takes the claim, makes the worktree, has one session write the fix test-first, runs the
project's checks, has a second session that wrote none of it review the change, pushes, opens
the pull request and follows it to the merge; then it closes the ticket and releases the
claim. Do not fix the
bug in this window as well: the claim is the build's.

Watch it in `$STATE_DIR/plain/<the issue number>/log`. A build that stops says why in a
comment on the ticket and parks it. Read the reason, put right what it names, and run the
same command again: it carries on from where it stopped. A build that carries on does not
read the ticket again, so an answer written there after it began does not reach it.

## Step 5 — The pixel hold

**A bug does NOT merge on its own if it changes what a user sees.** The approval gate
keys on the **diff**, not the ticket type: any PR whose diff touches a user-visible
surface gets the hold label (`$HOLD_LABEL`) applied automatically at PR-open, and stays red until
A human removes the label, or a peer approves the PR. `type:feature` is an additional trigger, not the only one.

Two consequences to plan for rather than discover:

- **CI takes the shots.** List the routes under `## Evidence routes` in the PR body;
  CI photographs them, commits the PNGs and pins them SHA-pinned into the body.
  Do not capture locally and do not commit shots by hand (local capture only under a person's `HARNESS_LOCAL_EVIDENCE=1`).
- **Never remove the label to unblock yourself.** The removal IS the sign-off and is
  recorded in the PR timeline. Hand the PR back and stop.

So a pixel-changing bug ends at "green but held", and that is the correct finish. Say so
plainly rather than reporting it as merged.

### Handing a held PR back — always give the operator the one-click

**Every hand-back ends with the direct PR link and the approve instruction.** A held PR
that the operator has to go hunting for is a held PR that sits for days. Close the report with:

```
Held on your approval: https://github.com/$REPO_SLUG/pull/<n> (shots at <head>)
Reply "approve <n>" and I'll clear it.
```

`<head>` is the PR's `headRefOid` when the report is written, the one whose shots it shows.
The approve below passes it, and clear-hold refuses if the PR has moved since.

**When the operator says "approve <n>"** (or "yup", "go", "ship it" against a named PR), that is
the deliberate act the gate exists to capture. Clear it and record who decided:

```bash
"$KIT_ROOT/scripts/clear-hold.sh" <n> --sha <head>   # one motion, shared with /agent-harness:needsme
```

Comment **before** removing the label, so the record exists even if the removal races
with automerge.

**This is not the thing AGENTS.md forbids.** That rule is an agent clearing its own
blocker *unasked* — "do not remove it to unblock yourself". Here the instruction comes
from the operator. The comment matters because every agent acts through their token, so GitHub
cannot tell their click from mine; the timeline entry is the only thing that records
which it was. Never clear the label without an explicit instruction naming the PR, and
never infer approval from general enthusiasm about the work.

## Report back

Tables, not prose blocks. Name the thing, not the ticket number — "the connection
health banner", not "#9142". State plainly what merged and what did not. If any part
of the fix was left out, say which part and why; scaling the fix down is the operator's call.

**Then sign off**, per `${CLAUDE_PLUGIN_ROOT}/shared/agent-signoff.md`. The scope is the bug's own
area label, and `/agent-harness:bug` writes it to `.session-label` the moment the ticket is filed:

```bash
printf '%s\t%s\n' "$SCOPE" "$(date +%Y-%m-%dT%H:%M:%S%z)" \
  > "$STATE_DIR/.session-label"
```

```
Status: the connection health banner (area:ACCESS) is fixed and merged; nothing else of mine is running.
```

This prints whether the bug merged, stalled at the design pause, or turned out to be
something else. A `/agent-harness:bug` that stops without it is the one the operator re-reports.

## What this does not do

- It does not pick its own work: `/agent-harness:bug` goes where the operator points.
- It does not stop between stages for approval, except the Step 3 design pause.
- It does not promote to UAT. The review gate owns `develop` → `uat`.
