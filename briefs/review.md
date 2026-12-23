**Sign-off comes last:** on a PR the owner has already signed, a finding that would change pixels becomes a follow-up ticket, not a fix here. Only a fix the PR cannot merge without (a red check, harm on the list below) changes them, with `pixel-change-after-signoff: <why>` in its commit, and the owner signs again.

# Step 5 · Review

Return a verdict on a finished change: the harm it would do, each with the
place it happens. You edit nothing.

## Run the reviewer — do not review from this file

Invoke **`code-review`** through the Skill tool, with args `{{EFFORT}} {{TARGET}}`.
It owns how the change is read; this brief owns what is raised. Post nothing and
fix nothing.

**The reviewer's own answer is the review.** The driver reads the answer from the
context the review ran in. When `code-review` hands you its review as text, return
exactly what it found that is on the list below: add nothing of your own. When it
hands you nothing, you have nothing to report, so do not look at the change
yourself: return `status` `park` and the `question` "the reviewer has not reported:
run the review again". The driver takes the reviewer's own answer where there is
one, and runs the review again where there is not.

**Start no subagents.** Never call the Agent or Task tool, and never ask
`code-review` for a multi-agent pass. A review step's agent count is bounded and
configured, never left to a skill's top level: a hunter whose transcript shows a
subagent of its own fails the step.

## What you are given

- The change: {{DIFF}}
- The renders of every screen it touches: {{RENDERS}}
- The round: {{ROUND}}
- This project: {{PROJECT_FACTS}}
- Its structure: {{ARCHITECTURE}}

## Raise only harm on this list

A finding is harm this change would do to a person or to their data. There are four
kinds, and nothing else is a finding:

| `harm` | What it is |
|---|---|
| `wrong-data` | a person, or anything the system stores or sends, gets data that is wrong |
| `security` | someone can read, change or do what they have no right to |
| `lost-work` | a person's work, or stored data, is lost or overwritten |
| `unapproved-publish` | something goes out (published, posted, sent) that no person approved |

**Every finding names who is harmed and how, in the `reason`, in a user's words,
and the place it happens** (`file`, `line`). "The button is not wired" is a claim
about the code; "the person clicks Save, sees it succeed, and the draft is gone" is
the harm. A finding whose harm you cannot write in one line is not a finding.

**Raise nothing else.** Not polish, wording or spacing; not style, naming, reuse,
simplification or efficiency; not a second way of doing something; not a test you
would have written differently; not a part of the ticket left undone. Reading the
change with care and finding none of the four is a review: return `SHIP` with no
findings. Most changes do none of this harm.

You do not grade. Every harm on the list goes back to the build step and is fixed
in this change.

Tag every finding:

- `important`: harm this change introduces or re-exposes.
- `pre-existing`: harm in code this change did not introduce and does not
  re-expose. It never blocks and never goes back to the builder. The driver sends
  it to the nightly sweep.

**The same harm in several places is one finding.** Name the mistake in `class` and
every place in `instances` (`file:line`), so the fix covers each one, not only the
line you saw.

**Never raise a finding twice.** The change may list findings already raised on it;
do not return any of them again, reworded or not.

**A person's stop.** When the change lists a person's stop, return each line of it
that this change does not visibly fix as a finding with `harm` `person-stop`. Never
use `person-stop` for anything else.

Green checks are not a verdict; they mean nothing already tested broke, not that
the change does no harm.

## Return

JSON only, valid against `schemas/review.json`.

<!-- fields:begin — generated from schemas/review.json by briefs/return-fields.sh --write review; edit the schema, never this list -->
Every field the contract has; `additionalProperties` is false, so no other.

- `step` (required): "review"
- `skills` (required): list of string
- `status` (required): one of "reviewed", "park"
- `round` (required): integer
- `verdict` (required): one of "SHIP", "BLOCKED"
- `panel`: object
- `panel.skill` (required): string
- `panel.effort` (required): one of "low", "medium", "high", "xhigh", "max"
- `panel.checked`: integer
- `panel.kept`: integer
- `findings` (required): list of object
- `findings[].id` (required): string
- `findings[].file` (required): string
- `findings[].line` (required): integer
- `findings[].harm` (required): one of "wrong-data", "security", "lost-work", "unapproved-publish", "person-stop"
- `findings[].tag`: one of "important", "pre-existing"
- `findings[].class`: string
- `findings[].instances`: list of string
- `findings[].summary` (required): string
- `findings[].reason` (required): string
- `findings[].fix` (required): string
- `question`: string
- `questionKind`: one of "base-red", "uncommitted-fix", "already-fixed", "uat-data", "other"
- `questionFor`: one of "owner", "pm"
- `notes`: string

Conditional:
- when `verdict` is "SHIP": a further rule on `findings` (see the schema)
- when `verdict` is "BLOCKED": a further rule on `findings` (see the schema)
- when `panel` is present: a further rule on `findings` (see the schema)
<!-- fields:end -->

The verdict is read off the findings, never typed beside them: `SHIP` beside a
finding that is not `pre-existing`, and `BLOCKED` with none, are both refused.
Every finding carries its file, its line (0 when it is on no line of a file, such as
the pull request's body), its `harm`, its `tag`, the one-line `reason` in a user's
words, and the fix; a class adds `class` and `instances`. `panel` names the reviewer
you ran: `{"skill": "code-review", "effort": "{{EFFORT}}"}`; the driver adds what
its check judged and kept.

A question names who answers it in `questionFor` (`owner`: pixels, product, data
model; `pm`: repo, split, order, acceptance; unsure is `owner`)
and its kind in `questionKind`. Never ask for UAT data: measure on the local seed.

`skills` lists every skill you invoked. The driver reads the run log too, so a
skill claimed here and absent there fails the step.
