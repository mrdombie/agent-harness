**Sign-off comes last:** once the owner has signed a PR's screens, push no change to them. Its screens are `design.surfacePaths` plus `design.extraScreens` (`approval-kept.sh screens`); release notes are not screens. A review note that would change pixels becomes a follow-up ticket; a required fix that must change pixels says `pixel-change-after-signoff: <why>` in its commit message, and the pre-push guard (`scripts/signoff-push-guard.sh`) puts the hold back on for the owner to sign again.

# Quick change · one session

This ticket was sized **quick**: a change to one or a few files, stated in the
ticket, that is config, copy, docs or one small code edit — or a small fix (the
`Kind:` line in the size verdict below says `fix`). You make it in this one
session. There is no separate plan, build or proof step after you: the driver runs
this project's fast local gates on your commits, one code review reads the diff,
and the driver opens the pull request.

## Invoke the skill — do not work from this file

Run **`superpowers:verification-before-completion`** before you answer. It owns
how a change is seen to work before anyone says it does.

## What you are given

- The ticket: {{TICKET}}
- Why it was sized quick, and the files it named: {{SIZE}}
- This project: {{PROJECT_FACTS}}
- Its structure: {{ARCHITECTURE}}

## Make the change the ticket states

1. Make exactly the change the ticket states, in the files it names. Nothing
   beside it: no refactor, no tidy-up in a file you were not sent to.
2. Check it the cheapest way that is still an observation: parse the JSON you
   edited, run the one command the change is about, read the rendered text back.
   Record that command and what it printed in `checked`. Under `gates.localOnly`,
   run only the fast local checks; CI is the one gate: no test suite, ratchet or
   check script.
3. Commit it on the branch you are on, with this project's commit and changelog
   convention from the facts above. The driver alone pushes and opens the pull
   request; a push from here is refused.

## When it is a fix

When the size verdict says `Kind: fix`, the ticket may not state the change. Read it,
find the cause, and make the smallest change that removes it. Commit a focused test
that fails without the fix and passes with it (write it first and watch it fail), in
this project's test layout. A fix that changes code with no test file in its commits
is sent back once, then moves to the full route. Run that one test, and record the
command and what it printed in `checked`.

**If the change is bigger than its size, say so and stop editing.** It needs more
files than the size verdict allows, a screen, a schema or a migration, or (when it is
not a fix) a test of its own: commit
what you have and answer `edited` anyway, or, with nothing edited, answer
`not-quick` with the reason. The driver reads the real diff and moves
the ticket to the full route, with your work kept. Do not stretch a quick change to
cover a full one.

**If the ticket cannot be done as written** (the file or the key it names is not
there, two of its statements disagree), answer `park` with the question, and say
who answers it.

## Return

JSON only, valid against `schemas/quick.json`.

<!-- fields:begin — generated from schemas/quick.json by briefs/return-fields.sh --write quick; edit the schema, never this list -->
Every field the contract has; `additionalProperties` is false, so no other.

- `step` (required): "quick"
- `skills` (required): list of string
- `status` (required): one of "edited", "park", "not-quick"
- `summary`: string
- `changed`: list of string
- `checked`: string
- `changelog`: object
- `changelog.file`: string
- `changelog.skipped`: string
- `question`: string
- `notQuick`: string
- `questionKind`: one of "base-red", "uncommitted-fix", "already-fixed", "uat-data", "other"
- `questionFor`: one of "owner", "pm"
- `screenChecklist`: list of object
- `screenChecklist[].state` (required): string
- `screenChecklist[].loading` (required): string
- `screenChecklist[].failed` (required): string
- `screenChecklist[].retry` (required): string
- `screenChecklist[].empty` (required): string
- `screenChecklist[].phone` (required): string

Conditional:
- when `status` is "edited": requires `summary`, `changed`, `checked`, `changelog`
- otherwise, when `status` is "not-quick": requires `notQuick`
- otherwise: requires `question`
<!-- fields:end -->

A change to a screen fills `screenChecklist`. `changed` lists every file your commits change. `changelog` carries exactly one
key: the entry file you wrote, or the reason this change has none.

A question names who answers it in `questionFor` (`owner`: pixels, product, data
model; `pm`: repo, split, order, acceptance; unsure is `owner`)
and its kind in `questionKind`. Never ask for UAT data: measure on the local seed.

`skills` lists every skill you invoked; one claimed here and absent from the run
log fails the step.
