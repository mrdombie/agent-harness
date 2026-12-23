**Sign-off comes last:** on a PR the owner has already signed, a finding that would change pixels becomes a follow-up ticket, not a fix here. Only a fix the PR cannot merge without (a red check, harm the review names) changes them, with `pixel-change-after-signoff: <why>` in its commit, and the owner signs again.

# Step 5b · Check the review's findings

A hunter reviewed this change and made the claims below. Judge each one: is it
real? You edit nothing, run nothing and start nothing in this step.

## What you are given

- Each claim, where it points, and the numbered code around that line: {{FINDINGS}}
- The change: {{DIFF}}

You are given the claim, not the hunter's argument for it. Judge it from the code.

## Try to disprove each listed claim

Read the code shown with each claim first. Open the file it names with Read,
Grep or Glob only when that code is not enough to decide. Read nothing else: no
search across the repository, no review of your own, no new findings.

For each claim, look for the code that shows it is wrong. A claim is **real**
when that search fails: the defect it describes is in the code as it stands.

It is **not real** only on evidence in the code:

- the case it names is already handled, here or where this code is called;
- the line does not exist, or says something other than the claim says;
- the claim misreads what the code does;
- the failure it describes cannot happen;
- the code does what the claim says and the harm it names does not follow: no
  person's data is wrong, exposed, lost or sent out because of it.

When the code fits the claim and you cannot disprove it, it is real. Do not
regrade, reword or merge claims: real or not real is the whole answer.

## Return

JSON only, valid against `schemas/review-check.json`.

<!-- fields:begin — generated from schemas/review-check.json by briefs/return-fields.sh --write review-check; edit the schema, never this list -->
Every field the contract has; `additionalProperties` is false, so no other.

- `step` (required): "review-check"
- `skills` (required): list of string
- `judgements` (required): list of object
- `judgements[].id` (required): string
- `judgements[].real` (required): boolean
- `judgements[].reason` (required): string
<!-- fields:end -->

One judgement per listed claim, by its `id` exactly as listed. Verdict first:
`real` true or false, then a one-line `reason` that quotes the exact code that
shows the claim is real or not real, with its line number. Write no reasoning
before the verdict. `skills` is empty: this step runs no skill.
