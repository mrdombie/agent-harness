---
name: file
description: Turn an idea into a filed ticket by running superpowers:brainstorming and posting the spec as a GitHub issue
---

You are filing new work into the queue.

**Run `superpowers:brainstorming`. Post what it produces as the issue. That is the
whole command.**

There is no project ticket template. `brainstorming` already asks one question at
a time, proposes approaches with a recommendation, YAGNIs ruthlessly, and ends
with an agreed spec. That spec is the ticket. Inventing a second format around it
is how the queue ended up with three competing shapes that disagreed with each
other and with `/agent-harness:claim`'s own gate.

## Steps

1. **`superpowers:brainstorming`** — with the user's idea as the starting point.
   Follow it as written; don't summarise it or skip its questions.

2. **Stop at the spec.** `brainstorming` documents its terminal state as "invoke
   writing-plans". Do NOT here. A plan needs exact `Create:` / `Modify:` /
   `Test:` paths and forbids placeholders, which means it needs the codebase in
   front of it — so it is written by whoever *claims* the ticket, in their
   worktree, at Step 11. Filing a ticket for next month cannot know those paths.
   This is the one deliberate divergence from the skill.

2b. **Answer for the architecture before the spec is posted.** A spec written from
   memory of the code is where a wrong structure starts: on the estate this came
   from, 14 of 47 statements about today's code in one programme's designs were
   wrong, found only by a review asked for after its steps were ready.

   ```bash
   KIT_ROOT="${CLAUDE_PLUGIN_ROOT}"; . "$KIT_ROOT/scripts/toolkit-env.sh" || exit 1
   ARCH_SKILL=$(toolkit_cfg architecture.skill 2>/dev/null) || ARCH_SKILL=""
   ARCH_INDEX=$(toolkit_cfg architecture.index 2>/dev/null) || ARCH_INDEX=""
   ARCH_REVIEWERS=$(toolkit_cfg architecture.reviewers 2>/dev/null) || ARCH_REVIEWERS=""
   echo "architecture skill: ${ARCH_SKILL:-none} | index: ${ARCH_INDEX:-none} | reviewers: ${ARCH_REVIEWERS:-none}"
   ```

   No `architecture.skill`: skip this step and say so in one line ("this project
   names no architecture skill, so the spec carries no Architecture section").
   Otherwise:

   - **Read first.** Load the skill. In the index, read the row for the area being
     changed and the governing design that row names. No index: say so and go on
     from the skill alone.
   - **The spec carries an `## Architecture` section** answering the skill's four
     questions: what already does this, or part of it, named by file; which module
     owns the thing being changed; which layer each new piece belongs in; what this
     change removes. A gap in the governing design is reported there, never filled.
   - **Every statement about today's code comes from a command run in this
     session**, with its `file:line` beside it. Nothing from memory, and nothing
     from an older ticket.
   - **Is it a design?** It is when the ticket adds a table or column, a module, a
     write path, a job, a new place a rule is decided, or a new screen area. Then
     run the reviewers the reviewers file prescribes: blind (they are not told what
     you found), in parallel, against the code. Fix what they find, then write the
     design's `**Touches:**` line and `**Reviewed:** <each reviewer> on <date>` line.
     Cost: one agent per reviewer the file prescribes, once per design, never per
     ticket — steps built on a reviewed design link it and run nothing. No reviewers
     file: say the design is unreviewed, and do not write a `Reviewed:` line.
   - **Not a design:** no reviewers; say so in one line in the Architecture section.
   - **The spec's `Design:` line links the reviewed design.**

3. **Post it as the issue** rather than to `docs/superpowers/specs/`. GitHub is
   the single source of truth for ticket state; a file in the repo is a second
   place to disagree.

```bash
KIT_ROOT="${CLAUDE_PLUGIN_ROOT}"; . "$KIT_ROOT/scripts/toolkit-env.sh" || exit 1
gh issue create --repo "$REPO_SLUG" \
  --title "<type(scope): what changes>" \
  --body-file <the spec> \
  --label "$LBL_DRAFTING,P?,type:?,area:?,effort:?"
```

4. **Label it.** `gh label list --repo "$REPO_SLUG"` is the source of truth,
   not memory. Today's queue has 119 open issues with no `area:` and 21 with no
   `status:` — all hand-filed. Missing labels make a ticket invisible to the
   filtered views `/agent-harness:queue` and `/agent-harness:claim` run.

   **The priority comes from the grade, not from a feeling.** Anything an agent
   files off the back of a review, a gate, a watcher or an audit is graded on the
   one scale the whole harness uses, and the grade picks the label:

   | Grade | What it means | Label |
   |---|---|---|
   | Critical | wrong data, a security hole, lost work, something published unapproved | `P0` |
   | Major | a person is misled or stuck: an untrue screen, a dead control, a failure shown as success | `P1` |
   | Minor | polish: spacing, wording, a small visual slip | `P3` |
   | Nit | taste | not filed at all |

   A project that names those labels differently says so under `labels.priority` in
   its `.claude/harness.json`; `P0`/`P1`/`P3` is what the kit uses otherwise. **A
   Nit is never a ticket** — a queue of taste is a queue nobody reads.

   **A Minor is never a ticket either.** It is fixed in the change that raised it,
   or dropped; there is no polish list to park it on (the owner, 2026-11-02: the
   review's 3-voter vote replaces polish lists and finding tickets). Why: 380 of the
   1,000 tickets filed 8–18 Oct 2026 were follow-ups from finished work. Critical and
   Major findings are filed as tickets, as above.

   This table is the same one the review step and the design
   critic grade against. Say the grade in the issue body too, so the label can be
   checked against the reasoning rather than taken on trust.

4b. **A ticket that replaces something carries the replacement contract** (standing rules, "Replacing something retires the old one"): an **Inventory** of what the old thing handled, mapped to the new one or to a drop; a **Retire** step (delete, or register as retired so the guard refuses it), part of done; a counted **Fallback** with an end, if any; **Absence tests** that the old output never appears; and **Real traffic** before it is called done. Split into parts, one part owns the inventory and the retire step for all of them. A replacement ticket without these sections is not ready.

5. **`$LBL_DRAFTING` (drafting) first.** Moving to `$LBL_READY` (ready) is a separate,
   deliberate act — it is the moment an agent may pick the ticket up. Don't
   combine the two.

## Bugs

Use `superpowers:systematic-debugging`, not `brainstorming`. You cannot spec a
fix for a failure you have not reproduced, and the reproduction is the most
valuable thing in the ticket. Post the reproduction and what it proves; leave the
fix direction as a lead rather than an instruction if it has not been confirmed.

## Sign off

End with the sign-off banner — read `${CLAUDE_PLUGIN_ROOT}/shared/agent-signoff.md`. `/agent-harness:file` files
and stops, so `Resume:` is what the operator or the next agent does with the ticket:

```
Status: filed the Content Lab ticket on drafts expiring while someone edits them; it waits on you to mark it ready.
```

Do **not** write `.session-label` here. `/agent-harness:file` does not build anything, and a scope
written by a filing run would make the backstop nag every later session in the window
about work nobody started.

## What this does not do

- It does not write the implementation plan (Step 11 of `/agent-harness:claim`, at build time).
- It does not decide area for you — that is a PM call. Priority it DOES decide when an
  agent is filing a graded finding: the grade picks the label, per the table above. A
  human filing an idea still sets their own.
- It does not file a Minor as a ticket, nor put it on a polish list.
- It does not set `$LBL_READY`.

## Epics

An epic that a single agent may run end-to-end also needs a `## Autonomy
contract` — acceptance criteria, decision defaults, escalation bar — plus the
`epic:run-ready` label. Without both, `/agent-harness:claim` refuses it and releases the claim.
Everything above still applies; the contract is additional.
