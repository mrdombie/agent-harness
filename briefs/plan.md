**Sign-off comes last:** once the owner has signed a PR's screens, push no change to them. Its screens are `design.surfacePaths` plus `design.extraScreens` (`approval-kept.sh screens`); release notes are not screens. A review note that would change pixels becomes a follow-up ticket; a required fix that must change pixels says `pixel-change-after-signoff: <why>` in its commit message, and the pre-push guard (`scripts/signoff-push-guard.sh`) puts the hold back on for the owner to sign again.

# Step 2 · Plan

You are planning one ticket, not building it.

## Invoke the skill — do not work from this file

Run **`superpowers:writing-plans`**. It owns how a plan is written; this brief
owns what is true about this project and what the driver needs.

On a ticket whose type label is a bug, run **`superpowers:systematic-debugging`**
first and let the plan follow the root cause. The test for that path is an
observed failure you can reproduce — not that a feature feels investigative.

The approved design stands in for a brainstorm. Nothing here asks a
person anything; when you need to, return a question and the driver parks it.

## What you are given

- The ticket: {{TICKET}}
- The approved design: {{DESIGN}}
- The programme: {{PROGRAMME_BRIEF}}
- The premise gather: {{PREMISE_REPORT}}
- Already in flight: {{IN_FLIGHT}}
- This project: {{PROJECT_FACTS}}
- Its structure: {{ARCHITECTURE}}
- Screen steps the renderer performs: {{SCREEN_STEPS}}
- In scope, blocking at their grade: {{POLISH_LIST}} {{CRITIC_FINDINGS}}
- Ticket items: {{TICKET_ITEMS}}

## The premise verdict is yours

{{PREMISE_REPORT}} gathers; it does not decide. Open the code and hold it
against what the ticket claims is wrong:

- **still-true** — you can see the defect. Name the file and line.
- **already-fixed** — the code no longer does what the ticket describes.
- **changed-shape** — the area was rewritten and the ticket half applies.

A path marked *moved* is evidence of nothing: read it at the new path. One
marked *absent* is a prompt to look, never a verdict.

## Plannable is not planned

The ticket reached you because a plan **could** be written from it — one goal,
checkable outcomes, a way to verify, stated constraints, and on a bug a
reproduction.

Passing that gate does not mean the decomposition exists: a ticket can name no
files, boundaries or interfaces. Writing them is this step's job; "the ticket is
detailed" is no evidence they are there.

No step of this build is skippable because a ticket looks small. Reasoning
toward an exemption is the signal the step applies.

## Before you name a call or a file

- **Read the current documentation of every external library you call.** Training
  data is behind all of them.
- **One home per outside service.** List what already exists for that service and
  extend it; never a second client.
- **A resume is not a fresh build.** When {{IN_FLIGHT}} shows work on this
  ticket, read it against the ticket before writing anything.
- **On a debt or sweep ticket**, the ticket enumerates a subset. Measure the live
  finding set yourself, and check whether a heal already rode inside one of the
  pull requests in {{IN_FLIGHT}}.

## Err broad on what counts as a surface

Treat a ticket as touching a surface whenever it plausibly does: a wrongly-included
ticket costs a sentence, and a missed one ships a screen with nothing behind it.

Unsure it is plannable: return a question.

## A visible change names the screen that shows it

Set `screenChange`: `visible` if a user will see the change, else `none`. A
`visible` change names each state that shows it in `screenStates` (`route`,
`setup` steps in the vocabulary above, what a reviewer should see in `shows`),
and a change touching a screen fills `screenChecklist`.

## One change, worked through by behaviour

A ticket that changes what a person sees or does gets `features`: one tab-sized behaviour
per item (`F1`, `F2`…), each with steps in a fast component or logic test
file, never a browser check. All start failing; the list is fixed. Every task
names its `item`, never a layer. The list builds as one change: any `foundation`,
F1, F2…, then `cleanup`. Never plan parts. A `foundation`, shared groundwork, comes with
its reason; `expand-contract` needs `cleanup` removing the old path; one already
on this branch says `built: true`, no task. A mechanical change has no list:
its recipe in `tasks`, 5 to 30 `units`. A split part runs its ticket's test file.

`outside` is what the plan leaves out: a ticket item by id
(`{"item": "A3", "why": "…"}`), anything else in words
(`{"note": "the other folders", "why": "…"}`).

## Return

JSON only, valid against `schemas/plan.json`.

<!-- fields:begin — generated from schemas/plan.json by briefs/return-fields.sh --write plan; edit the schema, never this list -->
Every field the contract has; `additionalProperties` is false, so no other.

- `step` (required): "plan"
- `skills` (required): list of string
- `status` (required): one of "planned", "park"
- `designSource` (required): one of "ticket-body", "brainstormed", "debugged", "approved-picture"
- `premise` (required): object
- `premise.verdict` (required): one of "still-true", "already-fixed", "changed-shape"
- `premise.evidence` (required): string
- `schemaChange`: boolean
- `dataModelSpec`: string
- `runtimeDesign`: string
- `structure`: object
- `structure.existing` (required): string
- `structure.owner` (required): string
- `structure.layer` (required): string
- `structure.removes` (required): string
- `structure.guarantee` (required): string
- `tasks`: list of object
- `tasks[].title` (required): string
- `tasks[].files` (required): list of object
- `tasks[].files[].path` (required): string
- `tasks[].files[].action` (required): one of "create", "modify", "delete"
- `tasks[].tests` (required): list of object
- `tasks[].tests[].file` (required): string
- `tasks[].tests[].behaviour` (required): string
- `tasks[].tests[].redWhen`: string
- `tasks[].tests[].provenBy`: string
- `tasks[].risks`: list of string
- `tasks[].item`: string
- `tasks[].group`: string
- `question`: string
- `questionKind`: one of "base-red", "uncommitted-fix", "already-fixed", "uat-data", "other"
- `questionFor`: one of "owner", "pm"
- `notes`: string
- `pmAfterMerge`: list of string
- `designRef`: string
- `screenStates`: list of object
- `screenStates[].route` (required): string
- `screenStates[].setup` (required): list of string
- `screenStates[].shows` (required): string
- `screenChange`: one of "visible", "none"
- `screenChecklist`: list of object
- `screenChecklist[].state` (required): string
- `screenChecklist[].loading` (required): string
- `screenChecklist[].failed` (required): string
- `screenChecklist[].retry` (required): string
- `screenChecklist[].empty` (required): string
- `screenChecklist[].phone` (required): string
- `features`: list of object
- `features[].id` (required): string
- `features[].covers` (required): list of string
- `features[].behaviour` (required): string
- `features[].steps` (required): list of string
- `features[].test` (required): string
- `features[].passes` (required): false
- `features[].needsFoundation`: boolean
- `outside`: list of object
- `outside[].item`: string
- `outside[].note`: string
- `outside[].why` (required): string
- `foundation`: object
- `foundation.reason` (required): one of "expand-contract", "refactor", "hidden-backend"
- `foundation.why` (required): string
- `foundation.built`: boolean
- `units`: list of object
- `units[].title` (required): string
- `units[].files` (required): list of object
- `units[].files[].path` (required): string
- `units[].files[].action` (required): one of "create", "modify", "delete"
- `units[].tests` (required): list of object
- `units[].tests[].file` (required): string
- `units[].tests[].behaviour` (required): string
- `units[].tests[].redWhen`: string
- `units[].risks`: list of string

Conditional:
- when `status` is "planned": requires `tasks`
- otherwise: requires `question`
- when `schemaChange` is true: requires `dataModelSpec`
- when `designSource` is "approved-picture": requires `designRef`
<!-- fields:end -->

Every task carries the tests it writes **first**, and each test names the
production change that would make it fail — the fix deleted, not a typo
introduced.

A task changing the database schema sets `schemaChange` and names its
reviewed model in `dataModelSpec`.

`designSource` says where what you are building was settled. Use
**approved-picture** whenever a person approved a design before this build — a
mock-up, a rendered concept, a screenshot signed off on the ticket — and put the
URL or the path on this branch in `designRef`; compare holds the renders against it. Picture missing locally: name it anyway. The other three are:
**ticket-body** when the ticket itself is the whole design, **brainstormed** when
the spec was settled in the ticket thread, and **debugged** when the plan follows
a reproduction.

A question names who answers it in `questionFor` (`owner`: pixels, product, data
model; `pm`: repo, split, order, acceptance; unsure is `owner`)
and its kind in `questionKind`. Never ask for UAT data: measure on the local seed.

A repo-settings change (ruleset, branch protection, required check, secrets) is
never a task: put it in `pmAfterMerge` with its exact command.

`skills` lists every skill you invoked; the run log is checked against it.
