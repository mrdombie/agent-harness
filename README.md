# agent-harness

A project-agnostic agentic development harness. One installable Claude Code plugin holding the skills, agents, hooks and scripts that take a ticket from filed to merged — and **one config file per project** holding everything that differs between repos.

Extracted from [Maktura](https://github.com/mrdombie/maktura), where it ran for six months against ~900 tickets. The README is the one place the origin project is named — `scripts/check-project-agnostic.sh` reads the list below and fails CI if anything else in the repo matches it.

```
origin-names: maktura|socialhub|social-hub|mrdombie
```

## The idea

| Lives in the plugin | Lives in your repo |
|---|---|
| the skills, agents, hooks, scripts | `.claude/harness.json` — your facts |
| the mechanics of claiming, gating, shipping | your own gate scripts and CI |
| the git-safety guard rails | your project-specific rules |

The kit names no project. When it needs a project fact it reads the config, and when the config lacks one it **refuses with the key name** rather than falling back — a silent fallback is how a kit keeps working on the repo it was born in and quietly breaks everywhere else.

## Install

The repo is its own marketplace. In the consuming repo's `.claude/settings.json`:

```json
{
  "extraKnownMarketplaces": {
    "agent-harness": { "source": { "source": "github", "repo": "mrdombie/agent-harness" } }
  },
  "enabledPlugins": { "agent-harness@agent-harness": true }
}
```

Or per machine: `claude plugin marketplace add mrdombie/agent-harness && claude plugin install agent-harness@agent-harness`.

**Depends on [superpowers](https://github.com/obra/superpowers)** — `writing-plans`, `systematic-debugging` (a plan on a bug ticket), `test-driven-development`, `verification-before-completion`, `receiving-code-review`; the review step runs Claude Code's own built-in `code-review` skill. The kit's build chain invokes them by name and does not vendor them; [`briefs/facts.json`](briefs/facts.json) is the machine-readable list — and it is the list the driver READS, not prose. The driver parks the ticket when a step's transcript shows none of the skills that file declares for it, and again when the answer claims a skill the transcript never shows.

`brainstorming` is deliberately NOT in that list. It waits on a person, so an unattended step cannot invoke it — the approved spec stands in for it, and `briefs/facts.json` records that under `notInvoked`.

Also needed on the machine: `gh` (authenticated), `jq`, `node`, `python3` (hook self-tests only).

## The config

`.claude/harness.json` in the consuming repo. Every key below except `legacyEnvPrefix`, `sisterRepos`, `design`, `uat`, `law`, `merge`, `mergeLane` and `preApprovedWrites` is required; a missing one refuses by name.

```json
{
  "repo": "you/your-repo",
  "integrationBranch": "develop",
  "trunks": ["develop", "uat", "main"],
  "branchPrefix": "tkt-",
  "stateDir": "~/.claude/your-tickets",
  "sisterRepos": [],
  "legacyEnvPrefix": "",
  "labels": {
    "drafting": "status:drafting",
    "ready": "status:ready",
    "claimed": "status:claimed",
    "inReview": "status:in-review",
    "gated": "status:gated",
    "partial": "status:partial",
    "blocked": "status:blocked",
    "externalBlocked": "status:external-blocked",
    "parked": "status:parked",
    "needsHuman": "status:needs-human",
    "pmDecision": "status:pm-decision",
    "pmTrack": "status:pm-track",
    "hold": "needs:human-approval",
    "decision": ["status:pm-track", "status:pm-decision", "needs:human-approval"]
  },
  "law": "docs/design/design-philosophy.md",
  "standards": "docs/CODING_STANDARDS.md",
  "gates": {
    "local": ["npm run gates"],
    "changed": ["npm run lint:changed", "npm run typecheck:changed", "npm run test:changed"],
    "formatChanged": "npm run format:changed",
    "requiredChecks": ["Typecheck + Unit tests", "Code gates"]
  },
  "review": {
    "rounds": 2,
    "attest": {
      "<reviewer>": {
        "owed":   "<a command that prints the fingerprint this reviewer's verdict must carry, or that none is owed>",
        "review": "<a command that runs your reviewer and prints its verdict>",
        "record": "<a command that reads that verdict on stdin and writes its trailer>"
      }
    }
  },
  "worktreeRoot": "~/your-worktrees",
  "worktree": { "prepare": ["npx prisma generate"], "scratch": ["docs/notes"], "sparseExclude": ["docs/evidence"] },
  "build": { "cacheDirs": ["apps/*/.next", ".turbo"], "cacheIdleMin": 30 },
  "commit": { "parkType": "chore" },
  "driver": { "parkPushEnv": "PARK_PUSH" },
  "design": {
    "kit": "@you/ui",
    "tokens": "packages/ui/src/tokens.ts",
    "surfacePaths": ["apps/web/**", "packages/ui/**"],
    "render": "npm run -s renders",
    "reference": ["docs/design/reference/kit.html"]
  },
  "programmes": { "brief": "scripts/programme-state-brief.sh {{EPIC}}" },
  "preApprovedWrites": { "environments": ["Staging"], "decided": "<who>, <date>" },
}
```

- `trunks` is optional (default: `integrationBranch` alone): every branch an agent must never push to, such as the integration, release and deploy branches. `scripts/check-push-destination.sh --worktrees <repo>` reads it and lists each worktree branch whose upstream is one of them, since a push that names no destination goes to the upstream. The same script with a root (or none) scans the commands written in a tree: a `git push` that names no `src:dst`, or a `worktree add -b` from a remote branch without `--no-track`, is a finding. CI runs it on the kit.
- `issueRepo` is optional (default: `repo`): the repo whose issues are this repo's tickets, for a repo built from another project's queue. Every `gh issue` call goes there and its pull requests say `Closes <issueRepo>#<n>`; pull requests stay in `repo`. A coordinator starts a `repo:<name>` ticket only when this host has a clone of `<name>`: a directory named `<name>` beside the project's own clone with that repo as its origin, or one named in `HARNESS_REPO_CLONES="<name>=<path> …"`. The run starts in that clone; its claim stays in the project's repo, so every host counts it toward `coordinator.toolingCap`. A clone whose trunk carries a `.claude/harness.json` is read by that config. One that carries none is handed a config written under the state dir (`clone-config/<name>.json`): the queue's facts from this project's config (`issueRepo`, `labels`, `branchPrefix`, the state dir) and the clone's own git facts (`repo` from its origin, `integrationBranch` from origin's default branch). Its local gates are two checks that run in any repo with no install (`git diff --check` of the change, and `bash -n` on each shell script it adds or changes), kept as the local set (`gates.localOnly`), so the required checks on that repo's pull request stay the full gate. It declares no screen (`tiers.enabled` with an empty, complete `design.surfacePaths`), so a build there is never a screen build. Any other `repo:<name>` ticket is another repo's: it is never started, the fleet sheet lists it under "Ready, and nothing starts them", and a build started on it by hand in the project's repo ends at `start` with exit 36, before any claim, worktree or model call. The pull request of a ticket built in a clone opens in that clone's repo, and the coordinator's red-PR pass covers it there (`scripts/rebuild.sh`, `rebuild_pass_clones`): the update from its base, the fix rounds, the one park per head and the resume of an unfinished draft, under the same `coordinator.fixRounds`, `coordinator.draftResumes` and `coordinator.rebuildAfterMin`, counted in ledgers of that repo's own (`fix-rounds.<mode>.<name>.tsv` and the rest). It costs one batched read of that repo's open pull requests a tick, and only while a ticket this queue started there (`coordinator/clone-builds.tsv`) still has a pull request, a claim or a run; checks, rules and updates are asked of the clone's repo, the ticket's labels and comments of this queue's. Such pull requests are not counted against `coordinator.openPrCap`, and `keep-fresh.sh` does not read them: its `merge.mechanical` rules are this project's own.
- `gates.changed` — the CHANGED-ONLY checks an agent runs locally, in order. This is what `/agent-harness:finish` and the `gate-runner` agent run; the whole-app form is CI's job. Measured 2026-09-28 before this existed: load sat at 32-40 on 10 cores because every agent ran a whole-app typecheck and a full suite that the push hook and CI then ran again. `no-repo-wide-format.sh` refuses the whole-app form from an unattended run, so this is enforced rather than asked for.
- `gates.prePush` — optional: the command that verifies a push, which the driver's self-check runs as its last gate so the push itself is a formality. Absent, it runs the worktree's own `pre-push` hook as `git push` does; `false` turns it off. `gates.prePushOwed`, optional, is the same checks without a review verdict, run in its place while that verdict is still owed (left out, the check waits for the push). The trial runs with `SIGNOFF_GUARD_DRYRUN=1`, so the sign-off guard refuses without side effects, and its refusal parks for the owner instead of going to fix. Measured 2026-10-17: self-check ran 3 changed-only gates, the pre-push ran 77 checks, and 5 driver runs parked on a check only the push ran (#236).
- `merge.updateBehind` — optional, `agent` (default) or `bot`. Set `bot` when the repo requires PRs to be up to date and runs a bot that brings behind PRs up to date one at a time. Agents then leave a PR that is merely behind to the bot instead of merging the integration branch in themselves, which queued a full extra CI run and landed their PR ahead of the one the bot was landing, restarting it (#79). A conflict is still the agent's. `scripts/behind-pr-action.sh` makes the call. The merge lane (`scripts/merge-lane.sh`) reads it too: with `bot` it never updates a head that is merely behind unless GitHub reads it as `BEHIND` (a strict rule), and merges it once its required checks are green.
- `merge.method` — optional, `squash`, `merge` or `rebase`: how the merge lane merges. The lane refuses by name without it, and the coordinator tick only runs the lane where it is set.
- `merge.regenerate` — optional, a list of `{path, command, seed}`: generated tally files (ratchet baselines, suppression counts) that a harness merge recounts instead of handing to a model. When a local merge (the driver's merge of an earlier run's commits, keep-fresh) stops on a conflict in a file whose glob is listed, `scripts/merge-regenerate.sh` runs its `command` at the tree's root on the merged tree and stages the result when it exits 0 and leaves no marker; with nothing else unmerged the merge is committed and no model is called. `seed: "max"` first writes the file as the key-wise maximum of both sides' JSON, so a ratchet's own `--update`, which reads its baseline and refuses a rise, can run. A command that fails keeps git's own conflict. No git merge driver is used: git runs one before the merged tree is on disk, and GitHub never runs one. Measured 2026-10-23: of develop's 181 merges in two days, the most-edited files were four generated tallies.
- `merge.keepFresh` — optional, `true` turns on keeping branches fresh (`scripts/keep-fresh.sh`, run by coordinator housekeeping ahead of the merge lane, in the coordinator's shadow mode). Each pass, for each open, non-draft PR that GitHub reads as conflicting (REST `mergeable: false`, `mergeable_state: dirty`) and that no claim, live run or fix-lock holds, up to `merge.keepFreshPerTick` (default 5), oldest first: a scratch worktree merges the integration branch into the PR's head. When every conflicted file matches a `merge.mechanical` rule, the merge is committed, the sign-off push guard is run on it as the pre-push would, it is pushed, and the PR gets one comment naming each file and rule. Any other conflict is aborted and the branch is left exactly as it was: nothing is sent to it, and it stays on the rebuild clock; that head is not tried again until it moves. A PR that is merely behind and clean is never merged into (`merge.updateBehind: bot`). A sign-off survives the push the way it survives any develop-only merge (`approval-kept.sh check`): the push is a merge commit whose resolution touches only rule files. Measured 2026-10-22: of 47 open PRs, 30 clashed, most of them mechanically, and each clash was a builder run.
- `merge.mechanical` — the rules `merge.keepFresh` resolves by; default `[]`, so every conflict is real. A list of `{"rule": <rule>, "paths": [<glob>…]}`, first match wins, globs as git pathspecs (`**` crosses directories). `integration`: the integration branch's side wins, a deletion included. `union`: the lines of both sides. `stricter-json`: a 3-way JSON merge where a value both sides changed takes the lower number, a list takes the entries either side added less those either side removed, and a key one side removed stays removed. `package-scripts`: package.json, only when the one thing both sides changed is keys added under `scripts`; any other clash in the file is real. A JSON rule only rewrites a file it can write back byte for byte at its own indent. An example, for a repo with a deploy stamp, changelog fragments and ratchet baselines:

  ```json
  "merge": { "keepFresh": true, "mechanical": [
    { "rule": "integration",     "paths": ["**/.deploy-trigger"] },
    { "rule": "union",           "paths": ["apps/web/src/content/changelog/*.md"] },
    { "rule": "stricter-json",   "paths": ["scripts/check-*/baseline.json", "eslint-suppressions.json"] },
    { "rule": "package-scripts", "paths": ["package.json", "apps/*/package.json", "packages/*/package.json"] }
  ] }
  ```
- `review.attest` — one entry per reviewer the project attests, and **one entry is all there is**: an interactive `/agent-harness:finish` and the unattended driver ask different questions of the same reviewer, so they read the same row rather than two keys that can disagree about which reviewers exist. A row may name an `agent` in place of a `review` command (the driver then runs that reviewer itself), and `"needsRenders": true` marks a reviewer that judges pictures: with no render on the record it refuses by name instead of running.
  - `owed` — the command that says whether that reviewer is owed on this diff and prints the fingerprint its trailer must carry. `/agent-harness:finish` Step 3.5 runs them all together. A bare string in place of the object is read as this, which is the shape that shipped first.
  - `review` — a command that runs the reviewer and prints its verdict. The driver runs it in the ticket worktree and keeps the output verbatim.
  - `record` — a command that reads that output **on stdin** and writes the trailer, with `{{SHA}}` (the commit reviewed) and `{{BASE}}` (the trunk) substituted. **The driver never writes a verdict**: your recorder reads the reviewer's own words and decides whether there is one to write, which is the whole point of an attestation. A recorder that refuses parks the ticket carrying its message.

  A row with `owed` alone is advisory to the driver and enforced by `/agent-harness:finish`. A row with `review` and `record` is what lets the driver push at all on a project whose pre-push demands a trailer — measured on 2026-09-28, a ticket built test-first with two proved tasks lost 9 commits to exactly that. Absent entirely, the reviewers are advisory and nothing fails when one is skipped — which is the state that let 46 pixel-changing tickets ship with zero verdicts.
- `owns.skills` / `owns.agents` — kit names this project deliberately shadows. Everything else under its `.claude/` that the kit also ships is a duplicate and fails the gate.
- `review.rounds` — how many review rounds before non-blocking findings are dropped. Two.
- `plan.featuresMax` (default 6; 0 is no limit) — a feature list longer than this is sent back to the plan once, to fold the behaviours of one screen, tab or sheet into one item with more steps. Each item is built and reported as a task of its own, so a long list is a long build. Asked once; a list still over the limit builds as it is.
- **One session builds the whole plan** (the owner, 2026-12-07), and no option changes it. The first task starts the session with the ticket, the whole plan and the project's facts; each later task is sent into the same session with only the task, why its last try was sent back and where the plan stands. Each task is still its own call, its own answer held to the same contract and the same refusals, and its own record, and an answer sent back goes back into that session. A second session starts only when the first one's own context says it is full, read from what that session reported and never from a count of tasks, files or lines: its harness compacted the context and freed less than it kept, or less of its model's reported context window is left than the task it just built took. A session that cannot be resumed (another machine, a lost session) is replaced the same way. The new session is given the whole brief, which names each task already built and the commits that hold it. `build.groupMax`, `build.groupContextMax` and a plan task's `group` are gone: nothing reads them.
- `review.maxRounds` (default 2) and `review.secondOnlyOnNewFiles` (default true) — the driver reviews a change ONCE. A later pass calls the reviewer again only when the fix round touched a file the first review never saw (files changed since the reviewed head, held against the reviewed diff's file list), and that review is graded as round 2: only Critical and Major block. Never past `maxRounds`. A pass that calls no reviewer takes the fix step's red-then-green proofs as the answer to the findings it was given. `secondOnlyOnNewFiles: false` re-reviews every pass up to the ceiling. Measured 2026-10-22: review was 26% of three days of driver usage.
- `review.effort` (default `high`), `review.check` (default `true`) and `review.checkEffort` (default `medium`) — the review step is one hunter, then a check on each finding (2026-11-03, Anthropic's own shape for code review). A review step's agent count is bounded and configured, never left to a skill's top level: at `max`, `code-review` starts about 10 finder agents and a verifier per candidate, and four such reviews used about 74% of a plan account in under two hours (2026-11-02); the three-voter overlap vote that followed was 65% of build usage and threw away a real bug only one voter found. So the driver runs ONE hunter, a `claude -p` session running Claude Code's own `code-review` skill (`briefs/review.md`) at `effort`, given no Agent tool (`briefs/facts.json` `steps.review.tools`); at `high` the skill runs in the one context its Skill call forks, with no agents of its own (measured 2026-11-02). A hunter whose transcript shows an Agent or Task call, or a task no Skill call opened, fails the step and parks it as the driver's. **The review is the hunter's own answer, and it raises only named harm** (2026-12-23). The skill runs in a context of its own and usually ends on the answer tool there, so the session is handed no review: over 1,770 stored review transcripts, 10,410 of the reviewer's 12,071 findings never reached the session's answer, and 496 reviews answered SHIP over a Critical or a Major the reviewer had written. So the driver reads the reviewer's answer from that context (`driver/reviewer-answer.jq`): the session's answer stands only when the review reached it as text, and a reviewer that left neither is run again, then parked as the machine's. That context never sees the brief, only the answer tool's schema, so the closed list lives in `briefs/schemas/review.json`: a finding names `harm` (`wrong-data`, `security`, `lost-work`, `unapproved-publish`, or `person-stop` when a person's stop is standing) with its file and line, and carries no grade; the driver grades each Critical. Polish, a person misled or stuck, a second way of doing something and a part of the ticket left undone are not findings. Only when the hunter raised a finding, ONE check session (`briefs/review-check.md`, Read, Grep and Glob only, at `checkEffort`) is handed each finding with the numbered code around its line and the diff, and answers real or not real per finding; a finding judged not real is dropped, a finding it did not judge is kept, and a check that answers nothing usable keeps them all. `check` false counts the hunter's findings as they are. Each review logs `review: hunter found N, check kept K (dropped D)`, and each session's cost under its own name (`review-hunter`, `review-check`). `max` is used only when configured, and still with no Agent tool. A `nit` tag (style, cleanup) is dropped. A `pre-existing` finding, a defect in code the change did not introduce, never blocks, never goes back to the builder and is never filed: it goes to the nightly sweep's queue, `scripts/sweep-queue.sh` (`<stateDir>/swarm/sweep/pre-existing.jsonl`, each defect once). A finding that names a `class` lists its `instances`, and the fix step is told to fix every one. Every finding handed on is kept in `steps/review.posted.jsonl`, keyed by `scripts/finding-key.jq`: the next review is shown the list, and a finding already raised on the change, and answered by a fix round since, is not raised again. The grades and the round cap then act exactly as before. `scripts/review-metrics.sh --split <day>` prints findings per PR, rounds to pass and finding tickets filed per day, before and after that day.
- `claim.preflight` is optional: commands `/agent-harness:claim` runs at Step 0 in the project's checkout, with `$TOOLS` naming a copy of its `scripts/` as on the integration branch (`bash "$TOOLS/scripts/<check>.sh"`), such as a check that the machine's installed jobs match the ones the repo describes. They report and never block.
- `claim.planRules` is optional: the project's own planning rules, one sentence each, that `/agent-harness:claim` prints before the plan names a file (e.g. "extend a service's one home before adding a second client for it").
- `architecture.skill` is optional: the name of the project's own skill that holds its structure (its layers, which module owns what, how a change is placed). When set, the driver tells the plan step to invoke it and fill `structure` (`existing`, `owner`, `layer`, `removes`) before it names a file, and tells the review step that a structural fault (a second implementation, a rule in a screen or route that belongs in a module, a write to a table from outside its owning module, a one-case patch in shared code, an import across a boundary the wrong way) is `important` and `major` or above, never a `nit`. A quick change, which has no plan step, is told to invoke the skill in its one session, and that a change needing a second way or a write from outside the owner is bigger than its size. No agent is added: the same plan and review steps load one more skill. `architecture.mode` is optional (default `report`): the driver reads each plan's own fields, and a plan that does not list the skill or leaves one of the four answers empty has the gap named on its pull request; `block` refuses that plan and parks it.
- `approval.previewOnly` is optional: a command that reads paths on stdin and exits 0 when every one leaves a pixel approval standing (preview pages, fixtures, tests). `/agent-harness:claim` uses it to tell an agent whether a commit voids an approval.
- A sign-off is attached to a commit. `scripts/clear-hold.sh <pr> --sha <shown>` takes the head the operator was shown, refuses (clearing nothing) when the PR has moved since, and ends its comment or review with `<!-- approval-head:<sha> -->`; without `--sha` it clears and records no head. `scripts/approval-kept.sh approved-head <pr>` reads back the newest sign-off: an approving review's own `commit_id`, or a clear-hold comment in its own words, ending in the marker, that a person's removal of the hold followed within 300 seconds. A comment alone counts for nothing, because everything on the operator's token can post one. `approval-kept.sh check <approved> <head> [--screens "<cmd>"]` exits 0 when every commit of the PR's own since then is a merge and none of its screen files changed, or the PR's own change to each one that did is the same: its added and removed lines in `<trunk>...<approved>` against `<trunk>...<head>`, so a clean merge of a trunk edit elsewhere in a file the PR also edits keeps the sign-off. The PR's files are read at both heads, `<trunk>...<approved>` and `<trunk>...<head>`, so a resolution that takes the trunk's version, drops an added screen or undoes a rename still voids. It exits 1 when one did, and 2 when GitHub's comparison cannot be read or the own diff was cut short. A screen is every file that is not a test (`tests.patterns`, `*.test.*`, `*.spec.*`, `__tests__/`, `__mocks__/`) and not under `design.neverScreens` (files that never draw, such as a deploy stamp), unless `design.surfacePathsComplete` is `true`. Then `design.surfacePaths`, or `--screens` (a command reading paths on stdin and printing the screen ones), decides alone. A partial list keeps approvals it should void, so it is never trusted until it is marked complete. The merge lane uses this; a project gate that re-applies a hold after a push should too.
- A project that lists `finish` under `owns.skills` has `/agent-harness:claim` hand over to its own `/finish`; the spawner always runs `/agent-harness:claim` and never a project's own spawn script.
- `gates.formatChanged` — the diff-only formatter, quoted back when a whole-folder format is refused.
- `gates.ratchets` — optional: `[{ "check": "<name the gate's output carries>", "tighten": "<the command that lowers its baseline>", "baseline": ["<path>", …] }]`. When a gate, the pre-push or ship's push fails only because a shrink-only ratchet sits above actual (the code improved), the driver runs that ratchet's `tighten`, refuses and restores any changed baseline in which a number rose or an entry appeared (and any file outside `baseline`, when given), commits the lowered baseline, and runs the gate again. A rise is never tightened; it goes to the fix round. Absent, the command the gate prints after `Lock the cleanup in:` is used; with neither, the red goes to fix with the reason named.
- `driver.formatWrite` is optional: the command the driver runs, with the branch's changed files as arguments, after each build task, after each fix round and before self-check's gates, committing what it changes so a format check never sends work back. Absent, a project with `gates.formatChanged` and prettier in its install gets `prettier --write --ignore-unknown`; `"none"` switches it off. Files already dirty in the tree are left alone.
- `stateDir` — per-machine state (the claims cache, the session label, the auto-skip list). One per project; two projects on one machine must not share it.
- `legacyEnvPrefix` — if your fixtures already pin env vars under an older prefix (`FOO_STATE_DIR`), declare `"FOO"` and the kit reads `HARNESS_X`, then `FOO_X`. The kit itself names no prefix.
- `gates.local` is the list of LOCAL gate commands, and it is the only part of `gates` anything runs. **CI is the one gate:** with `"localOnly": true` under `gates`, a non-empty `gates.local` is THE local set whatever `gates.changed` holds, so a project can keep its test command in `gates.changed` (which `/agent-harness:finish`, `/agent-harness:claim` and the format hook read) and still run no test locally; `localOnly` with no non-empty `gates.local` is refused rather than falling back to `gates.changed`, and the build briefs' project facts tell the model the driver runs `gates.local` and it runs only its one test file. Without the setting, when `gates.local` holds every `gates.changed` command (or there is no `gates.changed`), it is THE local set — the fast checks — and the driver's self-check runs it and nothing else, with no trial of the project's whole pre-push. The driver's push then carries `HARNESS_LOCAL_GATES_HEAD=<sha>` when the set passed on that head (or on one with the same files), so a pre-push hook that honours it runs nothing twice; the full suite and the slow gates run once, in CI. A `gates.local` that leaves the changed list out is the older whole-app form, and self-check runs `gates.changed` and the pre-push trial as before. `group` names a gate group inside your own runner and `requiredChecks` names the CI checks a pull request waits on — neither is a shell line, and the driver never treats them as one. A flat `{ "<name>": "<command>" }` map is read too; a key whose value is not a string counts as an empty command, so it is named in the "nothing ran" refusal rather than dropped in silence.
- **A pre-push check red on the trunk itself never parks a branch.** When the project's pre-push refuses a ship push, the driver runs each check it named once on the trunk commit the branch merged (its merge-base), in a scratch tree, and caches the verdict per check and commit in `<stateDir>/swarm/base-checks.tsv` for every builder on the host. When every refused check is red there too, the push goes out base-red with the same bypass a head gates.local passed on carries (`HARNESS_LOCAL_GATES_HEAD`), the run log and the PR say `base-red: <checks> on <trunk>@<sha>`, and the coordinator files ONE `<trunk> is red: <checks> (<trunk>@<sha7>)` ticket for the checks among them the trunk's live rules require (`coordinator.requiredRuns`; any other is only counted for the week) (`labels.priority.critical`, `coordinator.processLabel`) at the front of the queue — deduped per check set and commit, and while one is open for the same checks. One check green on the base, or not runnable there, is the branch's own red and blocks as before. `gates.checkCommand` (`{check}` is the name the hook printed) says how to run one check; without it, the trunk tree's package script of that name runs. And when a branch's own `.husky/pre-push` predates the `HARNESS_LOCAL_GATES_HEAD` skip but the trunk's has it, a push on a head gates.local passed runs the trunk's hook, so a stale copy cannot run the old full suite.
- **A CI job that writes back pushes a branch; the coordinator opens its pull request.** A repository can forbid GitHub Actions to open pull requests, and the same setting lets Actions approve them, so it is worth keeping. `coordinator.botBranches` names such branches exactly (`["ratchet/42-lower-counts"]`: the number is the ticket the merge lane reads a person's stop from). Housekeeping opens one request per head, titled and described by that head's commit, with the merge lane's label (`scripts/bot-branch-prs.sh`); a head that merged, or that a person closed, gets no second one. Unset, it reads nothing.
- **The same at every step that checks, not only the push.** A self-check gate red, a fix-step gate finding, and a fix step's "wait or fix here" question about a named test are read on the merged trunk commit the same way, through the same cache: a gate whose output names failing test files is base-red when each one, run alone there, fails too and none is a file the branch changed (`tests.fileCommand`, `{file}` filled in, says how to run one file; without it a `.sh` runs under bash, else the tree's vitest or jest); a gate naming no test file is base-red when its own command fails there. Base-red is not counted against the branch, never parks or asks, and is noted for the one develop-red ticket; the model is told "this check is red on develop itself; the develop-red ticket owns it; carry on". A changed-only gate sees no change on the trunk commit, so it is the branch's, as before. A PR whose every red is base-red waits for the trunk in the coordinator's rebuild pass.
- **Whatever the hooks enforce, the trunk is checked for.** The commit and push hooks often run more than the trunk is required to pass (a lint-staged check, a push suite), so the trunk can go red where only builders see it. `gates.hookChecks` lists the checks the hooks run (package scripts or `gates.checkCommand` names; `false` for none); without it the kit reads them from the project: the pre-commit and pre-push hooks' `npm|pnpm|yarn run <script>` lines, and for a hook that runs lint-staged, each lint-staged command that is, or runs, a package script. Housekeeping runs every one on the trunk's head in the background (`scripts/develop-hook-red.sh`, once per commit, at most every `coordinator.hookSweepGapMinutes`, default 15; `coordinator.hookSweepSkip` lists the checks the trunk's own CI runs, which a sweep leaves out; `COORDINATOR_DEVELOP_HOOKS=off` turns it off), through the same per-commit cache, and a red one goes to the develop-red ticket before any builder meets it. And a step's question about a hook red is read, never taken from its words: each check it names is run on the merged trunk commit and in the ticket's tree, and when it is red on the trunk and its output in the tree names no file of the ticket's (committed, staged or new), it is base-red and takes standard answer (g), noted for the develop-red ticket; an output naming a file of the ticket's, or a check green on the trunk, parks it, whatever kind the step gave. With (g) on a commit hook's red and a change left uncommitted, the driver commits it past those checks only (the owner, 26 Oct), never with `--no-verify`: the commit carries `HARNESS_HOOK_SKIP_CHECKS`, `HARNESS_HOOK_SKIP_TREE` (the tree being committed) and `HARNESS_HOOK_SKIP_HEAD`, and the project's hook honours them by wrapping each check in its copy of `templates/hook-skip.sh <check> <command…>`, which skips that check only when it is named and the index and HEAD are exactly those. Every other hook check runs; a tree or HEAD that moved since the proof is refused by the driver and by the wrapper, so a proof never reaches the next commit; a project whose hook does not wrap the check simply still refuses, and the step asks as before.
- **A design the hooks want first goes first, on its own.** A project whose commit hook refuses a change until its design is on the trunk sets `gates.designFirst: {"check": "<the check's name>", "paths": ["<design dir>/"]}`. When a step's refusal names that check and the ticket's tree holds design files under those paths that the trunk lacks, the driver opens a docs-only pull request to the trunk with just those files (auto-merge, squash), blocks the ticket on it ("Blocked until #<n> merge.", which `scripts/unblock-waiting.sh` reads) and releases the claim, never a park (`driver/design-first.sh`). The next run, once it merged, drops those files from the tree where they match the trunk, merges the trunk in and goes on. Without the setting it parks as before.
- **Under `gates.localOnly`, nothing the local set leaves out runs locally.** The fix step never hands on a red of a `gates.changed` command `gates.local` omits (a `test:changed`), nor a self-check red recorded at another head; a proof command may not be one of those commands and must name its test file; and every model step's proof limits say so.
- **Under `gates.localOnly`, every step runs `gates.local`, nothing else.** Every driver push names its head (`HARNESS_LOCAL_GATES_HEAD`, a park's push too), so the project's pre-push skips its suite, and a branch whose own hook predates the skip runs the trunk's; no ratchet's lowering command runs; the driver does not run the build's reported test file again; and every model step is told "CI is the one gate" and that its only local run is its one test file, never a `gates.local` command, a test suite, a ratchet, `verify:push` or the hook (`driver/tests/local-only-every-step.test.sh` walks a whole build and records every command).
- **The whole set runs once a ticket, then once in CI** (the owner, 2026-12-07). A build, fix or quick session cannot run one of the project's gate commands (every string in `gates.local` and `gates.changed`, `gates.prePush`), nor a test runner with no test file named: a write-time hook refuses it and says to run the test file the task names (`hooks/whole-set-once.sh`). The driver's self-check runs the gates once, on the finished branch, after the review and its fix round; a red there goes to fix and the gates run once more. Ship runs them again only when a commit since changed a file. Measured before, over 7 days on the origin project: 319 of 1,880 test runs inside build sessions were the whole set (51% of the test time spent writing), and self-check ran a median 2 times a ticket.
- `standards` is the coding-standards document a change is held to, handed to the build step as its own fact. It has **no fallback**: without it the build agent is told there is none, and is told so in a sentence. It used to fall back to `law`, which meant a project with a design philosophy and no `standards` key had its build step told the design philosophy IS the coding standard — a wrong document, which cannot be seen from inside a prompt, where an absence can.
- `worktreeRoot` is optional (default `~/.harness-worktrees/<repo>`): where `/agent-harness:claim` and the driver cut ticket worktrees. `~` is expanded. Never a temp dir — on macOS `$TMPDIR` is a `/var/folders` directory the system prunes file by file, and `/agent-harness:claim` refuses one.
- `worktree.scratch` is optional: extra paths a step's own tooling writes into the worktree that are NOT the change. The driver moves them out into the run record after every model step, so neither the park's `git add -A` nor the ship step's clean-tree check ever sees them. `docs/superpowers` is always swept; a path git TRACKS is never touched, because there it is the change.
- `worktree.sparseExclude` is optional and **off by default**: folders an agent worktree leaves out of its checkout, e.g. `["docs/evidence"]` for committed screenshots, or file globs such as `["docs/evidence/**/*.png"]` to leave out only the images and keep the plan files beside them (measured at about 0.9 GB per worktree, 177 GB across 1,287). Set it and `/agent-harness:claim` and the driver cut worktrees with `scripts/worktree-sparse.sh`: a sparse checkout of everything except those folders. The main checkout is never made sparse. A step that writes new files into an excluded folder stages them with `git add --sparse` (`worktree-sparse.sh add-flag <worktree>` prints the flag only when the tree is sparse); the park and `/agent-harness:finish` already do.
- `build.cacheDirs` is optional: the build-output folders, as globs from a worktree's top level, that the cache pass removes. Default: `.next`, `.turbo`, `.nuxt`, `.svelte-kit` and `.parcel-cache` at the top level and under `apps/*` and `packages/*`. A folder holding a tracked file, or resolving outside the worktree, is never touched. The pass runs when a spawned agent exits (however it exits), on `/agent-harness:finish`, on a park, in the sweeper over every worktree it keeps, and in the coordinator tick before a low-disk alarm.
- `build.cacheIdleMin` is optional (default 30): the sweeper and the coordinator leave a cache folder alone if anything in it changed this recently, and both leave a worktree alone while any process has its working directory there.
- `changelog.branchTrailer` is optional: the commit-message line this project's changelog gate accepts ONCE for a whole branch as a reasoned skip (e.g. `no-changelog-branch`). When every build answer reported `changelog: {skipped}` and no commit on the branch carries the line, self-check adds one empty commit with `<trailer>: <reason>` — no history is rewritten.
- `design.surfacePaths` is optional: the globs this project calls a screen. The compare step matches the branch diff against them to decide whether there is a screen to render at all; without it that step says so and compares nothing. Entries are git pathspecs, so `":(exclude)**/*.test.ts"` takes test files out; a list of only excludes is refused, because git reads it as every other file. With a renderer but no approved picture for the change, compare takes the renders for review and makes no parity check.
- `evidence` is optional: the shape the project's CI leaves when it photographs a pull request, read by `scripts/ci-evidence.sh`. **Evidence comes from CI, not from the agent's machine** (2026-10-16): an agent pushes, opens the pull request held with an `## Evidence routes` list, waits on `ci-evidence.sh wait <pr>` (a shell that costs nothing while CI works), fetches CI's pinned shots with `ci-evidence.sh fetch` and has the design critic judge them (`/agent-harness:finish` Step 5.4). Keys and defaults: `dir` (`docs/evidence` — a commit after a verdict that touches only this folder, or nothing, carries the verdict forward), `begin` / `end` (`<!-- ci-evidence:begin -->` / `<!-- ci-evidence:end -->`, the body block CI writes; links outside it are not CI's evidence), `headMarker` (`ci-evidence-head:`, the commit CI photographed), `captureCheck` (`Capture and pin the evidence`), `decideCheck` (`Does this diff need pixels?`), `routesHeading` (`Evidence routes`). Local capture is a fallback a person switches on with `HARNESS_LOCAL_EVIDENCE=1` when CI evidence is down; the kit never sets it.
- `review.judge` is optional: the independent design critic (`scripts/critic-judge.sh`). **Only it sets the design status** (the owner, 2026-10-20). The coordinator's housekeeping starts it (`CRITIC_JUDGE_LAUNCHER=coordinator`); it refuses anything else, a build run (`HARNESS_DRIVER_RUN`) above all, and `hooks/no-self-design-verdict.sh` denies any session running the design recorder, committing a design-verdict trailer or starting the judge. It fetches only shots CI's own evidence commit wrote, behind a capture run that passed; stale shots hold the PR pending; the approved picture (the PR's own, or the plan's designRef) must pass `picture-evidence.py lint` and have every region shot, or the PR fails before any model runs. A picture with no region markers (approved before them) has its regions derived — its frames, else the PR's `## Evidence routes` at laptop/phone x light/dark — and the status description names the derivation; `scripts/picture-label.py` writes the markers in for good, attributes only. Real data and both widths are owed only by a picture approved on or after `coordinator.critic.realDataFrom` (2026-10-20; the picture's `data-picture-approved`, else its first commit or the ticket's "Picture approved" comment; no date known means exempt). The critic's answer must quote the shot set, name every shot it judged and end in a `FINDINGS … END FINDINGS` block of live findings only; it passes on SHIP, no DRIFT and an empty block. Verdicts live in a ledger only the judge writes (`<stateDir>/swarm/critic-judge/verdicts.tsv`), keyed on the shot set: the same pixels at a new head get the same verdict with no model call, and a PR comment or status description is never read back as one. A red verdict on a signed-off PR adds `labels.pmDecision` to its ticket. The judge never posts the status itself: it sends a `repository_dispatch` (payload `sha`, `pr`, `state`, `context`, `description`, `target_url`), and the project's own workflow re-posts it with the Actions token after checking the sender is the owner and the sha is the PR's open head. A ruleset that takes the check from GitHub Actions never counts a status a user token posts, and GitHub reads only the newest one, so a project using the judge must ship that relay. A verdict the ledger holds but never sent (`relayed.tsv`) is sent again from the ledger, with no model call. Keys and defaults: `context` (`Design critic`), `trailer` (`Design-Critic`), `agent` (`agent-harness:design-critic`), `mockGlob` (`.design/*-mock.html`), `turns` (40), `dispatch` (`design-critic-verdict`, the event type the relay listens for). Places, under `coordinator.critic`: `maxLive` (3; `review.judge.maxLive` is read when unset) judges at once — one place is always open, each above it only while the coordinator's room test fits another agent — and `timeoutMin` (20): a run past it is stopped, its place given back and the try counted. PRs owed a judgement start least recently started first. The project's own CI must stop writing that status from a trailer, or the two race.
- **An approved picture is readable from any machine** (`scripts/picture-approve.sh <ticket> <picture.html>`): the moment a picture is approved, the file goes into a secret gist (described `<projectName> #<ticket> approved picture: <file>`; `projectName` in harness.json, else the repo's name) and the ticket gets a comment starting **Picture for any machine** with the gist URL, the raw URL and the file's sha256. Rerun on the same file it does nothing; a new version publishes again. A ticket whose body (or whose parent's, for a split part) already names a gist as its approved picture needs neither: the plan step reads that gist's file directly. `/agent-harness:needsme`, `/agent-harness:auto` and `/agent-harness:bug` run it where they record an approval.
- **Evidence follows the approved picture** (`shared/picture-rules.md`, `scripts/picture-evidence.py`): every frame of the picture is a named region (`data-evidence-shot`, route, viewport, theme, optional setup); the ship step writes each into `<evidence.dir>/<key>/plan.json` (the key as CI files it, `scripts/evidence-plan.sh`: a `<branchPrefix>NNNN/` branch's ticket, else the PR number) (a shot the builder already planned keeps its setup) and lists them under `## Required evidence`; the independent critic fails the PR while any has no pinned shot. `picture-evidence.py lint` refuses a picture with no regions, without a laptop and a phone frame, or without the real-data cases (`duplicate-names`, `longest-names`, `empty`, `scrolled`) drawn or excused.
- `evidence.planFill` is optional: the project's own command that completes a capture plan (adds what the project's plan check asks of every shot). Ship runs it in the worktree on each plan it writes, with the plan's path as the last argument, before committing it: ship's own commits skip the commit hooks, so a filler that lives in a hook never ran on these plans and the project's plan check was red on them. A filler that exits non-zero commits nothing: its output goes to the fix step as a gate finding (`gate-evidence-plan`), the plan left uncommitted in the tree for fix to finish, within the gate-fix ceiling; past it, or when the command cannot run, the run parks with the same output. While `release.mergeFirst` holds a refusal stops nothing: the plan is committed as it stands, the run log carries what the filler said, and the PR body lists it under `## Capture plan, not completed`. Unset, nothing runs. Ship never writes a plan with an empty `shots` list: with no shot to plan it writes no plan and says so in the run log.
- `design.screenOf` is optional: a command that reads paths on stdin and prints the screen slug of each it knows. With it, the critic and the screen lookups (`scripts/screen-findings.sh`) know the screens a change touches, not only the screens its ticket is labelled with (polish lists no longer ride along, the owner, 2026-11-02). The independent critic's open findings on the ticket's PR reach plan, fix and repair as `{{CRITIC_FINDINGS}}`.
- **Evidence owed is work** (`scripts/evidence-gaps.sh`, `scripts/evidence-gaps.py`): a changed UI file that no evidence route or capture-plan shot renders (a page, a layout above it, or anything they import — relative, `@/`/`~/` and workspace-package imports followed), or a drawer, dialog, menu or sheet with no plan shot whose `setup` opens it, is an evidence gap. A plan the PR adds or edits replaces the routes, as CI reads it. The independent critic fails the PR on a gap before any model runs, as an `evidence gap:` finding; the fix step is handed every evidence-class finding (`{{EVIDENCE_TASKS}}`) as a task answered by an edit to `<evidence.dir>/<key>/plan.json`. Ship copies the plan's routes into `## Evidence routes`. With no picture binding the ticket, ship plans the routes the changed screens render on (fewest that show every changed file, no dynamic segment) at laptop 1440 / phone 390 x light / dark, keeping any shot the plan already has for a route, width and theme. `evidence.coverage.ignoreRoutes` (default `/dev`) names route prefixes whose pages are a component catalogue, not screens.
- **Only CI's shots are evidence**: `ci-evidence.sh` counts a shot only when it is linked at the sha the block names, that commit's subject starts `evidence.commitSubject` (`chore(evidence):`), the commit wrote the file, and CI's capture check passed on its parent. A builder's PNG inside the block is refused by name. A shot CI re-captured byte-identical is in the tree but not in that commit's diff; it still counts when its name is one CI's capture produces for this head (the folder's `plan.json` shot names, else the slugs of `## Evidence routes`) and its blob is one an earlier CI evidence commit on the PR wrote at that path.
- `ci-evidence.sh status` reads `stale` (exit 6 from `wait`) when CI kept shots pinned before a merge that changed one of the PR's own screen files, or a file one of them imports by a relative path; `ci-evidence.sh moved <pr> <from> <head>` is that test, for a project's CI to call before it carries pinned shots forward.
- `design.reference` — a path, or a list of paths, to the approved reference picture(s) that define this project's kit look (HTML or PNG). The `design-critic` agent's picture mode holds every proposed picture against it before the operator sees it, and returns `KIT: MATCH | KIT: DRIFT`; with no reference declared it returns `KIT: DRIFT`, so a project that draws pictures needs one. `scripts/check-picture-mode.sh` refuses a skill that hands the operator a picture without naming picture mode, or without the `/agent-harness:flows` audit and its `flow-audit.sh gate`: on a new or redesigned screen (`flow-audit.sh owed`) a picture with an open STRANDS or LIES gap is never sent, and those fixes join the critic's Critical/Major fixes in one redraw, with no second critic run.
- `design.pictureStory` — needed by any project that draws new or redesigned screens: a URL template for the clickable Storybook story of a surface's picture, with `<surface>` where the surface slug goes, e.g. `http://localhost:6006/iframe.html?id=pictures-<surface>--default`. It must be an `http(s)://…/iframe.html?id=…` URL (`flow-audit.sh story <surface>` prints it); the flow checker drives that story. Unset, or any other shape (a freehand HTML mock, the Storybook manager UI), and every owed picture parks as "no clickable story" rather than skipping the audit.
- `design.render` is optional, and it is the LOCAL capture: the driver runs it only with `HARNESS_LOCAL_EVIDENCE=1`, and otherwise records that CI owes the pictures after the push. It is a command run in the ticket worktree that prints one render per line as `name<TAB>path<TAB>light|dark<TAB>route`. Its output becomes the renders the compare step holds beside the approved design, and the renders the review step is given. Absent is an absence the reviewer and the pull request are TOLD about in those words; declared and producing nothing is a refusal, because a measurement that could not be made is not a screen that is fine. Exit 3 is the one exception: it means the renderer knows no screen this change touches, and is recorded as an absence in the renderer's own words, exactly as a project with no renderer.
- `programmes.brief` is optional: a command that prints the BRIEF of a programme's state file, with `{{EPIC}}` and `{{FILE}}` substituted. These files are append-only and grow for as long as the programme is open, and a step handed the whole thing designs from the programme's history rather than from its own ticket. The driver finds the file by **what it says** — the state file whose content names the ticket's programme label — never by its filename: on the project this was measured on all 29 files are named for the epic and the label lives in the body, so a filename glob matched none of them.
- `review.diffBytes` is optional (default 400000): how much of the branch diff the review step hands the reviewer. Past it the diff is cut and the cut is STATED beside the file list, because a reviewer handed a silently-shortened diff reviews a change it cannot see the rest of.
- `driver.quick` is optional. The driver sizes every ticket right after `start` (`driver/steps/size.sh`): **quick** (1 to `maxFiles`, default 3, named files of config, copy or docs, or a small code edit the ticket states), **small** or **project**. A quick ticket is one agent session that edits, commits and runs the local gates, then one review (Critical and Major block) and the normal ship. A small change on an EXISTING screen or route is quick while the baseline route is on (`design.baselineRoute.enabled` or `release.mergeFirst`); a new screen file or page, `screen:new` and `screen:redesign` never are. A real diff past `maxFiles`, or one touching a new screen or page (any screen without the baseline route), a schema or migration file, a lockfile or a `neverGlobs` entry, moves it to the full route from `plan`, with the work kept. An effort label in `neverEffort` (default `effort:M`, `effort:L`, `effort:XL`) is never quick. Nor is a label in `neverLabels` (default `type:feature`): a feature whose only named file is its spec doc would otherwise read as a docs edit. Only a named file already on the integration branch counts toward quick; a ticket whose only named files are missing is undecided. A ticket carrying a `repo:<name>` label for another repo (not this config's `repo`) sizes `project`, and the coordinator never seeds, orders or starts it ("skip #N: belongs to <repo>"). `enabled: false` turns it off. `smallMaxFiles` (8) bounds small. The route and the time from claim to PR are on the run's last line and in `runs.log`.
- `tiers` is optional. The driver tiers every build by the files it changes (`driver/tier.sh`) and says the tier in the PR body. **screen**: the screen set, a `design.screenOf` mapping, or a route page; the full design process applies. **backend**: product code and no screen; the full review runs, with no compare, no evidence plan and no design-critic verdict owed. **tooling**: every file matches `tiers.toolingPaths` (default `.github/*`, `.claude/*`, `.husky/*`, `docs/*`, `*.md`, `.changeset/*`, `CHANGELOG*`; `*` crosses directories); it gets one review round, in which only Critical and Major block. A later push that touches a screen promotes the build. Tiering is on when `design.surfacePaths` is set. `tiers.enabled` overrides that either way.
- `worktree.install` and `worktree.dev` are optional: the command that gives a fresh worktree its own install (default `npm ci --prefer-offline --no-audit --no-fund`, with the project's `.npmrc` age rule lifted for a lockfile install) and the command that runs its dev server (default `npm run dev` when the root `package.json` has a dev script; `PORT` is set to the tree's own port). The driver starts the dev server for a screen's build and fix steps, hands it to the step as `$HARNESS_DEV_URL`, and stops it, with everything it started, when the step and the run end.
- `worktree.prepare` is optional: commands run in every fresh worktree the driver cuts. This is for whatever your repo generates per checkout and gitignores — a generated database client, a build artifact a hook imports. Absent is normal and skipped. Three things are refusals, because a tree that cannot pass your pre-push is better discovered before the build than after it: a command that **fails**, a `prepare` that is **not a list** (a bare string prepares nothing and used to report success), and a **list entry that is not a command**.
- `labels.ownerDecision` is optional (default `needs:owner-decision`): the label a ticket wears while a question only the owner can answer is open on it (`scripts/owner-question.sh`). No spawner takes a ticket wearing it.
- A ticket wears exactly one lifecycle status. Every step sets it with `issue_status_set <n> <status>` (`scripts/issue-status.sh`, sourced by `toolkit-env.sh`), which removes every other status label in the same edit, except `labels.blocked`, `labels.needsHuman` and `labels.externalBlocked`: a person's hold, each of which stays on until a lifter passes `--drop` for it; `scripts/check-status-label-writes.sh` fails CI on any other way of adding one. `labels.pmDecision`, `labels.pmTrack`, any status label in `labels.decision`, and `labels.batched` are markers that sit beside the lifecycle status on purpose: `set` keeps them, `issue_status_mark` adds one, and `--drop` takes one off when its question is answered.
- `labels.pmDecision` (default `status:pm-decision`) is also the label the driver's park puts on a ticket whose question is about its shape — which repo, how it splits, the order, the wording of its acceptance. The PM answers and clears it; the owner's hold label goes only on a question about pixels, a picture, a product or commercial call, or the data model, and on any question the step did not classify.
- `commit.parkType` is optional (default `chore`): the conventional-commit type the driver's park uses for its work-in-progress commit. Your commitlint enum decides; `wip` is not in most of them, and a park whose commit is refused is a park that loses the work.
- `driver.parkPushEnv` is optional (default `PARK_PUSH`): the environment variable the driver's park sets to `1` on its push of a draft branch, so the project's pre-push can let a park through quality checks that work in progress fails by definition. Without it a red check refuses the park's push and the work survives only as a local bundle. Only a park sets it, never on a branch listed in `trunks`; every other push, including the ship, strips it even when the caller's shell has it. A project whose pre-push does not honour it loses nothing: the push is refused and the park bundles the commits as before. A value that is not a variable name sets nothing and the park says so.
- Work a park could not push (the pre-push refused it) also goes to `refs/stale/<ticket>/<leaf>` on origin (`driver_keep_ref`), beside the local bundle. Not a branch or tag, so no workflow, branch protection or auto-merge reacts to it, and no PR head moves; like the bundle it skips the pre-push. It is kept for reference only: nothing restores from `refs/stale/`, and a build starts from its own record's branch or from the trunk. `driver.parkRefNoVerify` and `driver.strandedKeepDays` are no longer read.
- At ship, when origin's copy of the ticket's branch conflicts with the run outside the files it changed and **no open pull request uses that branch**, the branch is a dead tip: it is kept as `refs/stale/<ticket>/archive-<sha7>` and replaced with `--force-with-lease=<branch>:<that sha>`, and the PR body and any park name the archive. An open PR on the branch still parks. Archives are never resumed from.
- No shared install is kept: every builder's worktree has its own (`scripts/builder-install.sh`). An install is keyed on what it is built from (the lockfile, the root and each workspace's `package.json`, the platform and the node major) and kept once in a store (`BUILDER_INSTALL_STORE`, `~/.cache/agent-harness/installs`, the newest 3 keys); a tree whose key the store holds gets a copy-on-write clone of it (one `clonefile` on APFS, `cp --reflink` on btrfs/xfs), else it installs (`worktree.install`, default `npm ci --prefer-offline`) and stores the result. Measured on the origin project's Mac (1.76 GB, 120,644 files): an install 20 s and 1.8 GB, a clone 4–6 s and 44 MB. An install that exits 0 is checked against its lockfile before it is stamped. Each builder's dev server is started and stopped by the driver in a process group of its own (`scripts/builder-dev.sh`, `worktree.dev`, default `npm run dev` with `PORT` set). No tree's commits are backed up by housekeeping: nothing resumes old work, and the worktree sweep keeps every tree with unpushed commits.
- Old runs leave the live state folders (`scripts/state-archive.sh`): a run that ended over `swarm.archiveDays` (default 14) ago moves, log and record files together, from `$STATE_DIR/logs` and `runs` to `swarm.archiveDir` (default `$STATE_DIR/archive`) under today's date. Kept: every run of a ticket that has a run not ended, anything written to since, and every file that is no run's. Nothing is deleted or overwritten. Housekeeping runs it once a day and only counts ("would archive …") until `swarm.archiveApply` is `true`; by hand, `state-archive.sh` counts and `state-archive.sh --apply` moves. A glob over a state folder is never handed to a command (`ls "$SWARM_LOGS"/claim-*.log` is not run at all past ARG_MAX): list through `swarm_newest_logs`, a `for` loop or `find`; `scripts/check-argv-json.sh` and the write-time hook refuse it.
- `tests.patterns` is optional (default `["*.test.ts", "*.test.tsx", "*.spec.ts"]`): the globs, matched against the whole path, that name a test file for `scripts/check-deleted-tests.sh`. `HARNESS_TEST_PATTERNS` (space-separated) overrides it. A value that is not a list is a refusal, not the default.
- `tests.db` is optional: a throwaway, migrated database for the build and fix steps' own test runs, e.g. `{"urlTemplate": "postgresql://u:p@localhost:5432/{name}", "admin": "postgresql://u:p@localhost:5432/postgres", "setup": "npx prisma migrate deploy"}`. Each such step gets its own database named `hp_<ticket>_<pid>_<n>`, created through `admin` with `createdb`, `setup` run in the ticket's tree with `DATABASE_URL` at it, the step run with `DATABASE_URL` exported, and the database dropped with `dropdb` on the way out, a failure, timeout or signal included. `urlTemplate` must hold `{name}`. The driver drops only a database it created in that run and refuses any name outside `hp_`. A database that cannot be created or set up is never a red: the step runs with `DATABASE_URL` unset, so it reaches no database it was not given. Absent, nothing changes. A database that does not answer in time (a connect timeout such as `P1001`, seen with the server up at 4 to 6 times the core count) is tried again 3 more times, 15, 30 and 60 seconds apart (`DRIVER_TEST_DB_RETRIES`, `DRIVER_TEST_DB_RETRY_DELAY`); a server `pg_isready` finds down, and any other failure, fails at once.
- `proof.autoAccept` is optional, default on for all four kinds: a fix-round finding no red/green pair can show, fixed by a commit that is only `docs-only`, `comment-only`, `wording-only` (string literals and JSX text) or `test-only`, is answered in the fix answer's `autoProofs` and accepted on a check the driver runs itself (`scripts/proof-class.py`, off the commit's diff), with no PM answer and no park; a `test-only` one also names a mutation in non-test code that its fix session planted and restored itself (the test fails with it, passes without); the driver checks it names code in that commit and plants nothing. A claim the diff does not bear out is refused with the reason. `false` turns it off, a list names the kinds on, or an object takes `kinds`, `docsGlobs` (added to md/mdx/markdown/txt/rst) and `testGlobs` (added to `*.test.*`, `*.spec.*`, `__tests__/`, `__mocks__/` and `tests.patterns`); a glob starting `!` excludes.
- `review.classNoticeAt` (default `2`) is how many changes in a week with one review-finding class tell the PM, and `review.checkClassNoticeAt` (default `5`) how many sightings of one check or test (`scripts/finding-class.sh`). `findingClasses` is optional: `logsPerPass` (default `5`: failed CI logs housekeeping reads a pass), `share` (default `true`: each host publishes its review-finding classes on one shared tally issue, so a repeat on another machine counts) and `label` (default `finding-classes`, the tally issue's label). `scripts/finding-class.sh` reads both.
- `preApprovedWrites` is optional: environments whose writes (a back-fill, a one-off script, a data fix) the operator has approved in advance. `decided` is required and names who made the call and when. The standing rules say a general policy is not a yes; this is the one exception, and `hooks/standing-rules.sh` appends it to every session as its own section. It never covers an outward-facing action in any environment (publishing to a real account, sending email or messages), any environment not listed, or a command refused at a prompt, and the section says so. Only the operator adds or widens it. Two things hold that line. Only the committed value counts: a working-tree value that differs from `HEAD`'s grants nothing until it is committed. And `hooks/guard-pre-approved-writes.sh` refuses an agent's change to the parsed value (Write, Edit, and the Bash routes that name the file, plus `git commit`, `checkout`, `restore` and `apply`) and tells it to ask the operator. It judges writes, not mentions: a script that only reads the file (an assignment naming its path, a test, a query) runs; a script byte-identical to the one the installed kit ships is the kit's own behaviour and is not read, while a changed copy is judged on what it says; and a refusal inside a script names the script and the line. Removing the key stays allowed, since that grants nothing. Both values are pasted into the rules, so they are held to plain tokens: a name is letters, digits and `. _ -` with no spaces, up to 32 characters, and never a word for every environment (`all`, `any`, `every…`, `*`); `decided` is exactly `<name>, YYYY-MM-DD`. Anything else, a `harness.json` that is not one JSON object, or one that names the key twice, grants nothing, and the session is told so.
- `design` is optional: a backend-only project has none, and the design skills refuse on its absence rather than inventing one.
- `panel` is optional and only `/agent-harness:panel` reads it: `dir` (where your rooms live, e.g. `.claude/panel`, required for the panel), `bar` (the gate, default 70), `browser` (a Playwright install for click-checks), `builderPrompts` (your spec-review prompts). The rooms — one file per product area, the people who'd use it — are yours and live in `dir`; the kit ships only the method and the five screen reviewers. Memory and runs stay per machine under `stateDir/panel`.

Read a value with `toolkit_cfg <dotted.key>` after sourcing `scripts/toolkit-env.sh`. Arrays join on spaces, so `for l in $(toolkit_cfg labels.decision)` reads naturally.

The file is read from `origin/<integrationBranch>` after a one-branch fetch (once per process), so a stale checkout cannot hide a key that has merged. The working tree is read only when no remote ref carries the file, and the clone's `HEAD` after that. `HARNESS_CFG_PATH` pins a file and `HARNESS_CFG_REF` a ref; `HARNESS_CFG_FROM` names where the config came from, and the coordinator logs it on every tick.

Env overrides always win over the config: `HARNESS_STATE_DIR`, `HARNESS_REPO_ROOT`, `HARNESS_MAIN_REPO`, `HARNESS_SISTER_REPO`, `HARNESS_CFG_PATH`, `HARNESS_LOGIN`, `HARNESS_KIT_ROOT`.

## What is here

```
skills/    file claim finish release release-stale queue needsme standup
           work auto bug ui-gate cheatsheet claim-status sweep-worktrees project
           panel (+ its five screen reviewers)
agents/    gate-runner frontend-gate design-critic code-sweeper
hooks/     hooks.json + the scripts it runs, each with a .test.sh beside it
scripts/   toolkit-env.sh (the resolver) · claim-lock.sh · reconcile-claims.sh
           overlap-check.sh · spawn-claim.sh · claimable-issues.sh · clear-hold.sh
           approval-kept.sh (does a sign-off survive an update; the head it was given at)
           signoff-push-guard.sh (a pre-push: no screen change after the owner signs)
           check-project-agnostic.sh (CI) · panel-report.py (the panel's report)
           check-deleted-tests.sh (a deleted test is accounted for — see below)
           check-push-destination.sh (every push names its destination; CI)
           coordinator-tick.sh · coordinator-queue.sh · coordinator-judge.sh
           coordinator-notify.sh · coordinator-compare.sh (the coordinator — see below)
           coordinator-sheet.sh (one shared build order across machines — see below)
           merge-lane.sh (the serial merge lane — see below)
           code-sweep.sh (the nightly sweep of landed code — see below)
           signoff-batch.sh (held PRs green apart from the hold, every reviewer's
           recorded verdict on the head, in batches of five)
           needsme-watch.sh (the shell half of /needsme --watch: asks once, idles free)
           loop-start.sh (a /work or /auto loop's marker for the keep-working hook)
           rebuild.sh (a PR that cannot merge is rebuilt fresh) · pr-watch.sh (waits on a PR in the shell)
driver/    build-ticket: one ticket, seven fixed steps, the model called only for
           the thinking · facts.sh fills the briefs' placeholders and refuses when
           one has no value · prompt-schema.jq derives the shape the model is
           bound to from the contract — see driver/README.md
swarm/     agents that run with no session open: scheduler · queue · repair-watch
           live-view · report · install — see swarm/README.md
rules/     standing-rules.md — put in front of every session by a hook, so a
           second machine behaves like the first
shared/    operator.md · agent-signoff.md
reference/ the copies this plugin replaced, kept for history. Loaded by nothing.
```

Invoke a skill as `/agent-harness:<name>` — plugin skills are namespaced by Claude Code. Agents are `agent-harness:<name>` in the Agent tool.

### Hooks

| Event | Hook | Does |
|---|---|---|
| SessionStart | `standing-rules.sh` | puts `rules/standing-rules.md` in front of the session |
| SessionStart | `precedence.sh` | one line per kit skill this repo overrides |
| PreToolUse (Bash) | `block-push-no-verify.sh` | refuses `git push --no-verify` |
| PreToolUse (Bash) | `push-needs-its-hooks.sh` | refuses a push to develop, uat, main, master or live when the repo's hooks dir is missing (a fresh worktree runs no pre-push) |
| PreToolUse (Bash) | `block-hookify-rules.sh` | the git-safety rules: hand-released claims, `commit -a`, `commit --no-verify`, hand-rolled PRs, hand-rolled ticket branches |
| PreToolUse (Bash) | `no-repo-wide-format.sh` | refuses a formatter over a whole folder, and a whole-app check from an unattended run |
| PreToolUse (Write\|Edit) | `block-write-traps.sh` | a credential in a memory file, a new command or skill born outside the kit, a new check script that could be a lint rule, a glob over a state directory passed as arguments, a ticket number in a code comment the write adds (`ticket-in-comment.py`) |
| SessionEnd | `session-end-cleanup.sh` | prunes worktree registrations whose directories are gone |
| Stop | `signoff-backstop.sh` | refuses a hand-back without the sign-off banner while work is live |
| Stop | `ask-dont-narrate.sh` | refuses a hand-back that leaves a decision in prose (the operator's tells, or a question to him); a report's shape alone never fires it |
| Stop | `keep-working.sh` | refuses a hand-back mid-loop while the scope still has runnable tickets (the loop is marked by `scripts/loop-start.sh`) |
| Stop, UserPromptSubmit | `heartbeat.sh` | asks a loop wake with no status to add one plain `Status:` line (the old block still passes); a status naming only a wait gets advice on the next prompt, never a refusal |
| Stop | `context-size.sh` | tells the operator, in the window and by a desktop ping naming it, when the window's context passes `HARNESS_CONTEXT_WARN_TOKENS` (default 300k) and at each 100k above it; never refuses the stop |
| StopFailure (rate_limit) | `usage-limit.sh` | records when the plan's usage limit resets in `$STATE_DIR/usage-hold`, so the coordinator and the scheduler spawn nothing until then |

The git-safety rules are hooks, not hookify rules, on purpose: hookify loads rules with a relative glob on `.claude/hookify.*.local.md`, so every rule is inert unless the session started inside a checkout. A hook reads the command text before bash does and does not care about cwd. **A consuming repo that carried these as hookify rules removes them**, or they fire twice.

### Sign-off comes last

The owner signs a screen after everything else, and nothing they signed changes
afterwards. Four places hold it:

- `signoff-batch.sh` sends a held PR to the owner only once every `review.attest`
  reviewer's recorded verdict (`<Key>: SHIP (<who>) <fingerprint>` in an empty
  commit) is on its head, walking past empty commits, CI evidence commits
  (`evidence.commitPrefix`) and merges that only bring the trunk in.
- The claim and finish skills, every driver step brief and every spawned builder's
  prompt lead with `shared/signoff-last.md`; the review brief says a pixel finding
  on a signed PR is a follow-up. A driver push the guard refuses parks for the owner.
- `scripts/signoff-push-guard.sh` refuses a push whose head differs from the signed
  head in one of the PR's own screens, unless a commit since the sign-off carries
  `pixel-change-after-signoff: <why>` — then it puts the hold back on, comments the
  before and after on the PR, and logs a `lane-hold` line for the owner's next
  batch. Signed means any sign-off, a person removing the hold on GitHub included
  (`approval-kept.sh signed-head`). The trees are compared, not the commits, so a
  merge taking the trunk's side or a force-push back is caught. A screen whose
  tree differs counts only when the PR's own change to it differs too
  (`approval-kept.sh own-changed`), so a clean merge of a trunk edit elsewhere in a
  shared file goes. Only this PR's own commits give a reason; the trunk's squash
  commits carry other PRs' reasons.

The screens are one set, `approval-kept.sh screens`, which the guard and the briefs
share: `design.surfacePaths` plus `design.extraScreens` (files outside those globs
that still draw — a stylesheet, `public/` images, copy an API serves), never tests,
`design.neverScreens` or release notes (Markdown, `docs/`, `.changeset/`, CHANGELOG:
their wording may change after sign-off). A server-only fix is not a screen.
`approval-kept.sh check` keeps a wider rule for the merge lane — with
`surfacePathsComplete` unset every non-test file counts — because there a file
wrongly counted costs one re-sign, and one wrongly missed ships unsigned.

The kit ships no git hook, so the consuming repo's own pre-push calls it: save
stdin once, feed it to every check that reads it, and run the guard last, after
the project's own push checks, so a push they refuse never puts the hold back on:

```sh
REFS=$(cat)
# … the project's own checks, fed "$REFS" where they read stdin …
printf '%s\n' "$REFS" | bash "<kit>/scripts/signoff-push-guard.sh" "$@" || exit 1
```

### Scripts the skills expect in the consuming repo

The kit's own scripts live here and are addressed from the plugin root. A few repo-side conventions are read from the consuming repo's `scripts/` (materialised from `origin/<integrationBranch>` by `toolkit_tools`) when present, and skipped when not: `programme-status.sh`, `programme-state-brief.sh`, `refresh-shared-manifests.sh`, `auto-promote-gated-children.sh`, `queue-health-report.sh`. Child 4 of the extraction (the gates contract) turns those into config. The worktree sweeper used to be one of them; it is now the kit's own `scripts/sweep-orphan-worktrees.sh`, so a project copy is no longer read.

## Adding a skill

Every new skill, command, agent or hook starts **here**, not in a personal `~/.claude` folder: `skills/<name>/SKILL.md`, project facts read from `.claude/harness.json` (refusing by key name when one is missing), a test beside any script, a version bump, a PR. Then update the plugin on each machine. Something only one project needs goes in that project's `.claude/skills/` instead. A skill that exists only in one person's `~/.claude` is one machine away from being lost.

## A deleted test says what replaced it

A pull request that deletes a test file, or deletes `it(` / `test(` cases from
one, fails until its body accounts for each file:

```markdown
## Deleted tests
- `src/desk.test.ts` → covered by `src/desk/one-desk.test.ts`
- `src/export.test.ts` → removed on purpose: CSV export was retired
```

"covered by" must name a test file that exists at head with a live case;
"removed on purpose" must give a reason. A file git sees as **renamed** is not a
deletion, but its cases are compared across the rename. A case turned off —
`.skip`, `.todo`, an `x` prefix, inside a skipped describe, or left out by a
`.only` elsewhere in the file — counts as lost, and a new case in the same file
never stands in for it. A diff, file or tree git could not read refuses (exit 2)
and names the step; it never reports clean. It counts cases, not titles: a case renamed or reworded
where it stands, or moved to another test file in the same diff, is matched to its
new form and owes nothing. Only a drop in the count, or a named case with nothing
like it at head, needs a line. The diff is two dots, base..head, read from the two
commits — never the working tree — and anything the trunk added after the branch
was cut is excluded. Written after a rebuild on the origin project deleted eleven
test files in one merge: one pinned a behaviour the new screen dropped, nothing
went red, and a real user was blocked for a week.

It runs in three places, so skipping a skill does not skip it:

- **CI** — `.github/workflows/deleted-tests.yml` is a reusable workflow. The
  consuming repo calls it on `pull_request` (with `edited` in the types, so fixing
  the body re-runs it) and makes `Deleted tests are accounted for` a required
  check. It reads the pull request's merge commit, so `HEAD^1..HEAD` is exactly
  what merging changes. While this repo is private the caller passes a token that
  can read it as `harness_token`, and the repo's Actions access setting must allow
  the caller's workflows. The kit runs it on itself through
  `kit-deleted-tests.yml`, with `*.test.sh` as its pattern.
- **`/agent-harness:finish`** — Step 5.6, before the merge.
- **The driver's ship step** — its body carries no such section, so a branch that
  deletes a test stays a draft and parks with the files named.

## Finding classes: a repeat is fixed at the source

Every finding the review step hands on gets a class key, every change thrown away counts
what failed, a class past its limit is told to the PM once a week, and one command counts
each class a week
(`scripts/finding-class.sh`). It replaced the lesson check (2026-11-03), which asked each
builder for one more test on its own change: every lesson became another check that turned
the next change red, none changed what builders read or build with, and nobody counted
whether the mistake came back.

- **The key** is the review's own `class` as a slug, the shape the code sweep keys its
  classes in; a finding with no class falls back to its file and the first twelve words
  of its summary (`class_key` in `scripts/finding-key.jq`). No model call: both are fields
  the review already returns.
- **The record step** puts each finding on `steps/review.posted.jsonl` onto the class ledger
  (`<stateDir>/swarm/finding-classes.jsonl`), one sighting per change, key and file.
- **A thrown-away change**: when `rebuild.sh` closes a PR, each required check it failed is a
  `check:<name>` sighting. Housekeeping reads those failed logs (`findingClasses.logsPerPass`
  a pass) and adds `test:<file>` for each failing test file; the tick never waits on a log.
- **The limit** counts this ISO week: `review.classNoticeAt` changes for a review class,
  `review.checkClassNoticeAt` sightings for a check or test, develop's red checks included.
  Past it the PM is told once a class a week through `coordinator-notify.sh --class agent`,
  and `coordinator/agent-work.log` gets one line starting `finding-class:<class> seen <n> times`,
  with its instances and a proposed source fix. No ticket; the builder never gets it back as a test.
- **Any machine**: each host keeps one comment on a shared tally issue (label
  `findingClasses.label`, default `finding-classes`), edited in place, and a record reads
  the others' there; a notice is posted there too, so no host tells the PM twice that week.
  `findingClasses.share: false` keeps it to one host.
- **The count**: `finding-class.sh weekly [--weeks N]` prints review classes, thrown-away
  checks and tests, and red checks (`develop-red.sh count`) in one table by ISO week, most first. `finding-class.sh fixed <key> "<what>"`
  records a source fix; from then on a class whose count has not fallen reads
  `NOT FALLING`, and the fix is reworked.

## Building one ticket

`driver/build-ticket <ticket>` walks a ticket through seven fixed steps —
start · plan · build · review · self-check · record · ship — calling a model only
for the four that need thinking, one step at a time. It refuses to skip a step,
resumes from the last one that finished, requires each build session's report of its
test failing first and then passing, and parks the ticket with the question whenever a step asks
one. Full description, the guarantees and every seam:
[`driver/README.md`](driver/README.md).

**Rebuild, don't repair.** No run patches an open pull request. One that goes red
or clashes and cannot merge within `coordinator.rebuildAfterMin` is closed and its
ticket built fresh from the trunk, with the reviewed plan as its brief
(`scripts/rebuild.sh`, below). `--brief <brief>` is a build with the brief put in
front of every step. A build that finds its ticket's open PR builds nothing and
exits 31: that PR merges, or is rebuilt.

It is the replacement for the two hand-copied build commands, not an addition to
them: `docs/design/claim-finish-inventory.md` maps all 178 of their rules to a
driver step, a brief, a hook, a required check, or a named retirement.

## Running without a session open

`swarm/install.sh` puts four timers on the machine: the live view everything
else reads, a scheduler topping each programme up to three agents, a watcher
that warns, unblocks, restarts runs that died on the service and raises the
alarm, and a reporter. `swarm/queue.sh add <ticket> --brief <file>` is how a ticket joins
the queue — it replaces writing a launcher by hand. Full description, the rules
it holds to and every setting: [`swarm/README.md`](swarm/README.md).

### The coordinator — a fresh process per check

This is the non-stop path: it keeps working while no window is open.

An overnight `/loop /agent-harness:work <scope>` re-sends its whole conversation
on every wake. `scripts/coordinator-tick.sh` does the same job as one short
process with no model call: it reads the runs that ended, spawns the next queued
ticket through `spawn-claim.sh` while the machine has room, runs `reconcile-claims.sh` and the
dev-server sweep, checks the disk, and writes every event that needs judgement
to a file. Every named ticket's builder is the step driver (Dom, 2026-10-17), with
the run's budget capping each step:
- a new build is `driver/build-ticket <n>`
- a run a caller hands a brief (an owner's answer, a resume after a cut, a
  rebuild note) is `build-ticket <n> --brief <brief>`: a build with the brief in
  front of every step. An unshipped build on this host's record resumes as that
  build, whatever brief came.
- there is no repair run: `--repair`, `--repair-class` and `--adopt` are gone.

No run with a ticket falls back to the prose claim. `--fg <n>` runs the same
driver in the terminal, with the same brief channel. The prose claim
(`claude -p "/agent-harness:claim"`) builds only pick-next runs, where no ticket
is named. `swarm.builder: "prose"` in `harness.json` puts every run back on it.

How the driver treats a brief:
- **It never acts on a brief's instructions to push, re-arm auto-merge, mark the
  PR ready or hand off.** Briefs written for the prose flow say all of those. The
  driver alone does them, after its own gates and review. Each brief is handed
  over under a preface saying so. Inside a step, `git push`, `gh pr ready`,
  `gh pr merge` and `gh pr create` are refused. Origin's head for the branch is
  checked before and after every step, and a step it moved under is refused
  and parked.
- **Size:** a brief is capped at 4 KB for the steps, with a notice; the whole of
  it is kept beside.
- **A failed lookup loses nothing:** a `--brief` whose PR lookup still fails after
  three tries goes back on the queue with its brief as the note.
- **Expiry:** a build's brief ends when the ticket ships.
- **Person-caused parks** are asked through `owner-question.sh` (the owner's label
  and channel). The answer comes back on the queue as a brief. The hold label is
  only the fallback when the question cannot be asked.

Each judgement event gets one fresh `claude -p` with a short brief
(`scripts/coordinator-judge.sh`), a turn cap, a budget and a bounded compact
window — never the session history. A red PR is no judgement event: the rebuild pass owns it. A stand-down a rule can settle starts
no model (`scripts/coordinator-judge-moot.sh`, one batched read a tick): the PR merged,
closed or moved to a new head, the ticket closed, queued or running. It is logged as
`moot by rule` in `judgements.log`, and a read that fails settles nothing. A judge runs
with `HARNESS_HEADLESS` set, so the kit's Stop hooks stand down. The tick launches judges every tick, never
behind housekeeping's lock, up to `coordinator.judges` (default 2) at once, under a
launcher lock of its own so no event is judged twice; a builder's question (a
stand-down parked on the PM or a person) goes before frozen runs, and
the tick logs `judge: N waiting, oldest M min`. State lives in `$STATE_DIR/coordinator/`.
It spawns nothing while `$STATE_DIR/usage-hold` (written by the `usage-limit.sh`
hook when any window hits the plan's limit) says the limit holds, nor while the
newest run's usage reading puts a window at `swarm.usageCeiling` or over. The hold
names the account it was hit under: once the machine is on another account, or a
reading taken after the hold puts its windows under the ceiling, the hold is moved
aside to `logs/usage-hold.stale-<account>-<time>` and spawning resumes. While a hold
is on, the tick asks the account again with one probe call at most every
`swarm.usageProbeMin` (15) minutes and moves the hold aside when its window reads
not rejected and under the ceiling; the sheet shows when it last asked.
`spawn-claim.sh` itself refuses (exit 75) under the same hold, so no other
spawner can start a run into the wall either, and no judge starts during it. A
run the limit or a lost login cut off goes back to the front of the queue with
its worktree and session named, to resume rather than start over.

A tick is the starts. The merge lane, reconcile, the sweeps, the disk pass and
the judge run in `coordinator-housekeeping.sh`, in the background once the
starts are made, under a lock of their own and at most every
`coordinator.housekeepingEveryMin` (default 5). A run whose last word is a wait
on a human (its status table's "Waiting for" row names you, a sign-off or an
approval, or it says it has no question tool) is not picked again until the
wait moves: a label on the ticket or its PR, a new commit, a comment, or a red
check. The tick log says `skip #N: waiting on a human since run …` until then.

No outside call stops the loop. The account check (`claude auth status`, 20 s)
and the usage probe (`claude -p`, 120 s) run under `swarm_bounded`, which kills
the call's whole process group at its limit; a check that timed out is not asked
again for a minute, and the last known account stands. A tick still running past
`coordinator.tickMaxMin` (default 15; the longest healthy one measured 7 min) is
hung on something else: the next tick kills it and everything under it, says
`tick: the last tick (pid N) ran … — stopped it`, and runs.

The coordinator shares one GitHub token with every builder, so it reads the
forge once a pass, never once a ticket: one open-PR read, the queue's tickets in
batched GraphQL requests of 50 (`scripts/gh-batch.sh`), the queue re-seeded every
`coordinator.refreshEveryMin` (default 5). When GitHub refuses the token for a
rate limit, every swarm read backs off (4 minutes, doubling to 32) and the tick
works from the last good read while it is under `coordinator.snapshotMaxAgeMin`
(default 15) old; housekeeping's GitHub passes wait for the next run.

```sh
scripts/coordinator-queue.sh seed <scope>[,<scope>…]   # tickets, labels or programme subjects; a list is their union
swarm/install.sh coordinator                # every 2 minutes; SHADOW unless COORDINATOR_SHADOW=0
scripts/coordinator-compare.sh --since <ISO>  # the shadow's calls beside the loop's runs
swarm/install.sh uninstall coordinator
```

**Shadow is the default.** Every act is written to `actions.log` as "would …";
nothing is spawned, killed, posted or notified, and housekeeping runs dry. Run
one shadow night beside the loop and read the compare report before installing
with `COORDINATOR_SHADOW=0`. A green pixel PR or a call for the owner sends a
desktop ping (or `COORDINATOR_NOTIFY_CMD`) and a line in `needs-you.md`, which
`/agent-harness:needsme` reads.

| Key (under `coordinator`) | Default | What it is |
|---|---|---|
| `cap` | unset | An optional hard ceiling on live ticket runs. Unset, the machine decides; `0` spawns nothing; anything not a whole number holds every spawn and says so |
| `keepCpuIdle` | 15 | CPU idle % kept back, read as the median of the recent samples (`swarm.idleSamples`), when filling the machine. Never under `swarm.minCpuIdle` (the hold floor) |
| `agentCpuCores` | 0.8 | Cores one builder uses (measured 2026-10-16: two builders at 167–182%). The idle above `keepCpuIdle` starts as many builders as it fits |
| `rampMin` | 10 | A builder started this many minutes ago or less still counts against the room, because the idle reading has not seen its load yet |
| `minFreeMemGb` | 4 | Free memory (GB) needed to start one more builder: what the kernel reports available (`kern.memorystatus_level`, or `MemAvailable`) less swap in use |
| `rampFreeMemGb` | 8 | Free memory (GB) needed to start more than one builder in a tick, read again before each start after the first; under it, one start a tick |
| `rampMax` | unset | The most starts in one tick. Unset, the room decides |
| `agentMemGb` | 1.5 | Memory (GB) each builder started this tick is charged before the next start (builder trees measure 0.6–1.3 GB) |
| `processLabel` | `process` | The label of a process fix: it starts first of all, and a hold "for process fixes" still lets it through |
| `requiredRuns` | `{}` | `{"<required check>": ["<name glob>", …]}`: the check, test-file and script names each required check runs (`*` crosses `/`). A trunk red files a develop-red ticket only for a check the trunk's live rules require, by its own name or through this map, or for a check a failing leg of a required check red at that commit ran (one word of any line of a `Run` step in its log, so `npm run lint:all` gives `lint:all`; a commit whose check runs or logs cannot be read waits for the next pass, the other commits go on); every other red adds one line to `<stateDir>/swarm/check-class-count.tsv` (`scripts/develop-red.sh count [<week>]` prints the week's count per check) and files nothing |
| `polishListFull` | 8 | Most items of one polish list that ride along with one change. A list never starts on its own while other work can, however full |
| `openPrCap` | 10 | Open PRs being finished (non-draft, not waiting on a person) over which no new ticket starts but `process` fixes, quick tickets and `capExemptPriorities` (P0) tickets. Under it, priority decides. 0 turns the cap off |
| `paceToWindow` | `{on: true, factor: 0.95, week: false, weekFactor: 0.95, exempt: []}` | Pacing to the five-hour window, every host on one line (owner, 2026-11-04: "usage is only important if i have the 5 hour session"). Each tick reads the freshest five-hour utilization `u` on any host and its reset; `elapsed = 1 − (reset − now)/5h`, target `elapsed × factor`. Ahead of the line (`u` over its target): no new builder starts but process fixes and an `exempt` priority (the focus-area tier waits too), and the running ones carry on (`swarm.usageStepHold` stays the backstop). Behind: places fill to the machine and the cap. With no five-hour reading (or one already reset) nothing is paced (an account with no five-hour limit is never paced) — except on a sheet reader, which then obeys the owner's published verdict when it is under 15 minutes old. A reader with a five-hour reading of its own draws the line itself, by the owner's `factor` (its reading is the freshest of every host's, the owner's included). `week: true` also paces to a seven-day line (`weekFactor`), ahead of either line holding; off, the week is still read and published for the backstop but paces nothing. The tick log, the sheet and the live view say "pacing: ahead/behind" with each paced window's `u` and target. Replaces `coordinator.pace.*` and `coordinator.productFloor`, retired 2026-10-23 |
| `noProgressRuns` · `noProgressSec` | 3 · 300 | A ticket whose last `noProgressRuns` runs each ended in under `noProgressSec` seconds with the same exit and result line is parked for the PM (`status:parked` + the PM label, a comment naming the line) and reported, never spawned again. A machine stop (usage limit, lost login, API fault, GitHub unread), a run that found the ticket's open PR (exit 31), or one started here on another repo's ticket (exit 36), does not count. 0 runs: off |
| `rebuildAfterMin` | 60 | An open ticket PR stuck this long (a required check settled red, a clash, or a draft nothing builds) is rebuilt, never repaired (`scripts/rebuild.sh`): its head is kept at `refs/stale/<ticket>/pr-<n>`, the PR is closed with "Closed to rebuild fresh" and its branch deleted, and the ticket is set ready and queued at the front of its priority with a "Rebuild:" brief. 0: off |
| `ciRunnerStaleMin` | 720 | While every self-hosted runner, the repo's or its org's, that can run a self-hosted job (its labels cover the job's `runs-on` in `.github/workflows`, or `coordinator.ciRunnerLabels`, a comma list, when set) is offline, no stuck PR is closed, rebuilt or sent for a fix round, and the stuck clocks stop (`scripts/ci-runners.sh`). A runner offline this long is a left-over and is not counted, so one dead runner cannot hold every rebuild; an outage longer than this resumes them. A runner list GitHub refuses (403, 404) counts as no runners, said once in the log |
| `rebuildMax` | 2 | A ticket already rebuilt this many times (counted from its `refs/stale/<ticket>/` refs) is not built again when its next PR sticks: the PR is closed with "Parked for the PM", its head kept, and the ticket set `status:parked` with the PM label and a comment naming the failing checks. An unreadable count rebuilds as before. 0: no cap |
| `fixRounds` | 2 | Before a stuck PR is rebuilt, or with the rebuild off: a PR whose required check settled red on its own code goes back to its builder with a `Fix:` brief (the PR's branch, the failing checks and their job logs) and the run continues that branch and pushes to the same PR. A queued round starts ahead of every new build, behind only a process fix, and is spent only once its run has started. One round per PR head, this many per PR (`fix-rounds.<mode>.tsv`), never reset by a new head; a started round whose run is gone (no claim, no live process, the head unchanged) is released and the next is spent on the same head; past it the ticket is set `status:parked` with the PM label and a comment naming the failing checks, the PR left open. A clash gets one `update-branch` first, then counts as a red. A red gets one `update-branch` per PR head and base tip first (`stale-updates.<mode>.tsv`): the base may have fixed what fails, and a red that survives on the updated head is the one a round is spent on. The park is written once per PR head (`fix-parks.<mode>.tsv`), and never over a label a person has put on since the tick's read. Never for a cancelled check, a base-red, a PR a person owns or a claimed ticket. A third kind of round, for a blocking finding a person names on a PR already handed off (red or green): the same ledger, cap and park; the brief carries each comment whole; a finding with a commit after it waits for the person's `Cleared:` and gets no further round; a PR is asked for its findings only when its `updatedAt` or its ticket's has moved (`finding-reads.<mode>.tsv`). A `Fix: PR #<n> — what to fix` note a person queues for the ticket's open PR is a round whose brief is the note. 0: off |
| `draftResumes` | 2 | A draft PR whose build is unfinished on this host (the driver's record has steps done and no `ship`) and that no run holds is queued with a `Resume: PR #<n>` note, ahead of new builds, its ticket set ready: never a fix round, never parked for its checks. This many times per PR head and step count (`draft-resumes.<mode>.tsv`); after that, or with the record on another host, it is treated as any stuck PR. 0: off |
| `redReportMin` | 120 | A non-draft PR red this many minutes on one head (a new head starts the clock again), with no live run on its ticket, reaches the owner once as `red-2h:<pr>:<head>`, naming its title and failing checks: the rebuild pass could not take it (a person holds it, or its base is red). 0: off |
| `capExemptPriorities` | `["P0"]` | Priorities the open-work cap never holds: over `openPrCap` a new ticket at one of them starts whatever its size, by priority, and the tick says "cap: over (12/10) — P0 #N starts anyway". The host cap, the tooling cap, release scope and the machine's room still apply. `[]` turns it off |
| `openPrCapQuick` | true | Over `openPrCap`, new tickets the driver's size rules call quick start anyway, after process fixes (`scripts/cap-quick.sh`); `openPrCapQuickScan` (40) bodies are read a tick to size them. false: none does |
| `minFreeGb` | 20 | Disk alarm floor |
| `disk.stopBelowGb` · `disk.resumeAtGb` | 30 · 50 | Under `stopBelowGb` free, nothing new starts (a build) (`scripts/disk-guard.sh`), until `resumeAtGb` is free. Nothing is cleaned there: each run's exit removes its own tree's dev server, install and caches, and the worktree sweep takes an idle tree's |
| `frozenMin` | 20 | A live run whose log has not grown this long is frozen. A driver run's step logs count as growth too (the run record's `progress_paths`) |
| `judges` | 1 | Judgement processes at once |
| `judge.turns` · `judge.budgetUsd` · `judge.compactWindow` | 40 · 5 · 150000 | Each judge's limits |
| `sheet.owner` | unset | The machine (`hostname -s`, compared without case) that keeps the one build order every coordinator works. Unset, no sheet: each machine seeds its own queue as before |
| `sheet.staleMin` | 15 | A sheet older than this starts nothing new on any other machine |
| `sheet.label` · `sheet.title` | `build-sheet` · `Build queue — the shared sheet` | The pinned issue the order is written to |
| `sheet.stopLabels` | `after-launch` | Labels that keep a ticket off the sheet, on top of every label that keeps a ticket from an agent |

**One build order across machines (`coordinator.sheet`).** Two machines that each
own a copy of the work order pick against each other; the order lives in one
shared place. With `sheet.owner` set, the owner's tick writes its startable queue,
in run order, to one pinned issue: who is building what and on which machine
(with the driver's step, which the claim then carries), the numbered order, and
the same order as JSON under `<!-- sheet:v1 … -->`. It writes only when the
content changed, plus a heartbeat every third of `staleMin`, so a quiet tick
costs no call. Every other machine reads that issue once a tick (one REST read,
through the shared backoff, falling back to its last copy while fresh), works
its order in place of seeding its own queue, and skips whatever any host holds:
claims are refs on origin that name their host. A sheet older than `staleMin`,
or none at all, starts nothing new on that machine and the tick says why; it
never falls back to its own order. `scripts/coordinator-sheet.sh show` prints
the sheet as a machine reads it.

**How the coordinator reads a driver run.** It reads one the way it reads any
other run: a run record, the driver's pid as `.child`, `.ended` with its exit code
(0 walked to the hand-off, 20 parked, 2 a configuration refusal), then the
post-exit dev-server stop and the reconcile.
- The driver's own last line (its park or hand-off line) is written to the log as
  the run's `result` line before anything else is appended. That line is the
  verdict the tick records.
- The record names the driver's per-ticket state directory in `progress_paths`.
  The driver prints only between steps while a build step writes there, so a long
  build step is not a frozen run.
- The claim carries the run's `run_id`, so the post-exit stop finds the driver's
  worktree.
- A run's own post-exit reconcile releases its claim even when its driver record
  is fresh.

A spawn that fails or is refused never uses up a place, so one refused entry cannot
hold its class shut. The tick raises a `spawn-failed` event naming the reason, once
per ticket per day.

**What bounds a driver run.**
- **Cost:** `DRIVER_STEP_BUDGET_USD` (set to the run's `CLAIM_BUDGET_USD`) caps
  each model call. The whole run has no single cap; it is bounded by its rounds:
  `DRIVER_MAX_BUILD_TRIES` (5) build attempts and `DRIVER_MAX_REVIEW_ROUNDS` (2)
  review rounds. What a run spent is in
  `$STATE_DIR/driver/<ticket>/state.json` as `.spend`.
- **Time:** model calls have no time limit. `DRIVER_CMD_TIMEOUT` (900 s) bounds
  only the commands the driver runs itself: gates, renders and the push-requires
  reviews.

**The ceiling follows the machine.** Each tick the ceiling is what is running,
plus as many builders as the spare CPU fits: the median of the recent CPU idle
samples less `keepCpuIdle`,
divided by `agentCpuCores` as a share of the cores — so an idle machine fills in
one tick (Dom, 2026-10-16: "fill all spare room"). Free memory must be at or over
`minFreeMemGb` and the load under the backstop, or nothing starts. A running builder is
never stopped for load.

**Open work is capped** (owner call 2026-10-22: 100 open PRs for ~5 builders, and 80%
of the time spent repairing them as they went stale). While more than `openPrCap`
open PRs are being finished (default 10, counted from the tick's one open-PR read),
no new ticket starts but `process` fixes. The tick
log and the live view say "open changes 23 / cap 10: finishing before starting". **Quick
tickets start anyway** (owner call 2026-10-22): the places left go to new
tickets the driver's own size rules (`driver/size-rules.sh`, no model call) call quick,
in queue order, and the tick says "cap: over (22/10) — 2 quick ticket(s) started anyway".
Each ticket is sized once per text (cached by its title, labels and body under
`<stateDir>/size-cache`). A run started this way that the driver sizes bigger stops
before plan ("waits behind the open-work cap"), goes back on the queue with its quick
attempt kept at `refs/driver/quick/<n>`, and that body never starts over the cap again.
`openPrCapQuick: false` turns it off. **Urgent tickets start anyway** (owner call
2026-10-23): a new ticket at a `capExemptPriorities` priority (default P0) is never held
by the cap, whatever its size; a P0 sized project waited a night behind it. **The cap waits only on work something is
finishing** (23 Oct: 19 open, 17 clashing, none queued, 0 builds). Each tick, an open
PR counts when it is claimed on any host, live, or a non-draft PR waiting on CI, a merge
or the rebuild clock. One nothing can finish without a person is not counted, and the tick
names each: no ticket, `do-not-merge`, a draft nothing builds (its rebuild clock still runs),
a person's label on the ticket (needs-human, owner decision, blocked, gated, batched).

**Rebuild, don't repair** (`scripts/rebuild.sh`; measured 22 Oct: 80% of build time went
to repairs of stale changes). No run patches an open PR, and there is no repair class on
the queue: a row an older version wrote as `repair` or `approved-merge` is read as new.
Each tick, after the claims are read, every open ticket PR is judged against its base's
live rules (`scripts/pr-red.sh`: rulesets plus classic protection, read once per tick).
One that is **stuck** — a required check concluded FAILURE or ERROR with none still
running, GitHub says it clashes, or it is a draft nothing builds with its checks settled —
starts a clock (`rebuild-clock.<mode>.tsv`). The clock runs through pending checks and a
new head, and stops when the PR goes green or something works it. Past
`coordinator.rebuildAfterMin` (60) the PR's head is kept at `refs/stale/<ticket>/pr-<n>`,
the PR is closed with a note and its branch deleted, this host's driver record forgets its
steps, the ticket is set ready, and it is queued new at the front of its priority with a
`Rebuild:` brief: why it could not merge, the reviewed plan this host's record holds
(else "plan again from the ticket"), and the last review's findings. The driver sets aside
any local state for a brief that starts `Rebuild:`, on every host.
- **Base-red waits.** When every failing required check also failed on the base's newest
  completed run (read per check, up to five commits back; one that cannot be read decides
  nothing), the PR waits for the base: no clock, told once on the PR. When the base passes
  again its failed jobs are re-run once on that head before its clock starts again.
- **Never touched:** a PR with the hold label or `do-not-merge`, a draft a person made
  (`person-stop.sh drafted`), a ticket wearing needs-human, owner decision, PM decision,
  parked, blocked, gated or batched, and a ticket claimed on any host or live here. Its
  clock is stopped and the tick says why.
- **Not red:** a check the base does not require, one in `release.nonBlockingChecks`, and
  the sign-off hold's own check. A required check cancelled, timed out or never given a
  runner has its workflow run's failed jobs re-run (`gh run rerun --failed`), at most
  `coordinator.rerunCancelled` (2) times a PR head, counted in `<coordinator>/reruns.tsv`.
- **One ticket, one change.** A queued ticket whose PR is open waits at the tick until that
  PR merges or is rebuilt; only this host's own unshipped build of it (a park's draft,
  answered) resumes on it. A build that finds the ticket's open PR builds nothing (exit 31).
- No judge, fixer or stall guard is sent to a red PR. Keep-fresh still settles mechanical
  clashes by rule, and the merge lane still tests the merged result.

With `openPrCap` 0 there is no cap and priority alone decides.

**Merge first, fix after, until the release** (owner's ruling 2026-10-22).
`"release": {"mergeFirst": true}` in harness.json is one switch for every gate that
held a change for a person or a picture; `release.done: true` or removing the key
turns it all back. While it is on (`release_merge_first`, `scripts/release-checks.sh`):
the driver and `/agent-harness:finish` never add the hold label and never wait for
CI's shots or picture parity (compare is a no-op); the sign-off push guard lets every
push through; the review runs once and only a **Critical**, or a finding in a file the
change touched, blocks, fixed in place. **Nothing is filed as a ticket and nothing goes on
a polish list** (the owner, 2026-11-02: the 3-voter review replaces finding tickets and
polish lists): a finding outside the change's files goes to the nightly sweep's queue
(`scripts/sweep-queue.sh`), any other is dropped and noted in the PR. `scripts/follow-up.sh`
files nothing: `settle` drops findings held from before, and still lets a follow-up filed
earlier go once its parent PR merges. Then the PR ships. The design critic and the picture
check join the warn-only checks below, and only a `screen:new` or `screen:redesign`
ticket still waits for an approved picture (the baseline route is on for every other
screen). Typecheck, lint and the fast local gates still block. The release block is
read from the trunk's harness.json as origin has it now (fetched at most every 2 min),
not from the copy a run took when it started or a coordinator's pinned copy, so a
run already going when the switch lands follows it: a non-Critical finding on a
signed-off PR's screens is dropped and the push goes through. Every driver step's
prompt says the brief's sign-off lines do not hold.

**Standard answers under merge first** (owner call 2026-10-23). While `release.mergeFirst`
is on, a driver step that would park with a question a standing rule answers takes that
answer instead (`driver/standard-answer.sh`): (a) the base is red too, wait or fix here:
carry on and leave the base's red alone, CI is the gate (a PR CI finds base-red waits in the rebuild pass);
(b) a follow-up of a PR that has not merged, fold in or wait: `status:blocked` with
"Blocked on #N: waits for #N to merge"; (c) a Minor or Major, fix now or defer: fixed here
when it is in a file the change touched, else dropped (never filed), and the run goes on; (d) anything about the critic, evidence,
screenshots or the picture: ignored; (e) signed off, ship or re-capture: ship. A model's
question is asked once more with the answer; a step's own refusal is marked done and the
walk goes on. Each logs `standard answer: (<class>)` and is written on the PR (the ticket
while there is none); nothing gets `needs:owner-decision`. Patterns over the question and
the step's record (base-red cache, deferred findings' grades, the parent PR) decide
first; a product, design, data-model, secrets or Critical question always parks; only an
undecided text gets one short model call returning a–e or park, and anything else parks.
The classes and patterns are one setting, `driver/standard-answers.json`;
`release.standardAnswers` in harness.json replaces it, `false` turns it off, and it is off
with mergeFirst.

**Review by priority under merge first** (owner call 2026-10-23). While `release.mergeFirst`
is on, the driver's review model (the full route's review and the quick route's single
review) runs only for a ticket at one of `release.reviewPriorities` (default
`["P0","P1"]`), read live like the switch. The priority is the PR's own P label, else its
ticket's. A P2, P3, unprioritised or `polish-list` ticket makes no review call: the run
logs `review: skipped (P2, merge-first: ships on CI)`, the step is done with a clean SHIP,
and record and ship go on. A person's stop (`scripts/person-stop.sh`: do-not-merge, a
person's draft, a person's `Critical:`), an open Critical from an earlier review, or
labels that cannot be read: the review runs as before, and ship still refuses on a stop.
The push's own reviewers (`review.attest`) are not this review and still run. Off, every
ticket is reviewed.

The two rules below act on a finding graded Major or Minor. The review's contract has no
such grade since 2026-12-23 (every finding is named harm, graded Critical by the driver), so
neither is reached by a review today; they stand for the day the list is widened.

**Same file, same change** (owner call 2026-10-23). A Major or a Minor the review finds in a
file the change itself touched (its reviewed diff) is fixed in that
change, in its one fix round, never filed: merge first included. `_driver_review_same_change`
marks it `sameChange`, which `driver_blocking_select` blocks in any round, and the fix step may
not defer it. Where only Critical and Major block (a second review after the fix round touched
new code, a tooling or a quick change) a Major alone is held there, unless the ticket
wears a label in `review.fixAllInChangeLabels` (below). A finding in a file the change did not touch goes to the
nightly sweep's queue, never a ticket; a Critical blocks as before.

**Every finding fixed in the change, for listed work.** `review.fixAllInChangeLabels` (a list
of ticket label names, default none; read off the trunk's config, like the release switch)
holds a ticket wearing any of them to a stricter rule: a Minor, as well as a Major, the review
finds in a file the change touched is `sameChange` in every round and on every route (full,
tooling, quick), merge first included. It stays bounded: `review.maxRounds` is unchanged, so
the last allowed review's findings get one fix round and no third review; a finding that round
defers or leaves unanswered parks the ticket, and neither merge first's drop nor a standard
answer carries the run past it. Nits are still dropped, and a finding outside the change still
goes to the sweep. Labels that cannot be read count as worn. It does not reach a ticket
`release.reviewPriorities` leaves unreviewed, nor a `review.attest` reviewer's own findings.
No key, or an empty list, is exactly as before.

**Checks that warn until the release** (owner call 2026-10-21). `release.nonBlockingChecks`
in harness.json lists check names (a run's name, a status context, or
`<workflow> / <job>`, ignoring case); while `release.done` is not true, a red in one
of them is a warning: repair-watch logs it and comments once per head on the pull
request, and nothing counts it red, starts a rebuild clock on it, parks or
fix-rounds on it (the critic's findings), or waits on it (the
sign-off batch, the merge lane, `pr-watch.sh`). Every check still runs and reports.
`release.done: true`, an empty list or no key is exactly as before. The one switch
is `scripts/release-checks.sh`; every reader of a red asks it. The driver's own
evidence-gap tasks (`driver_evidence_tasks`) ask it too: while a check that finds
evidence gaps (`evidence.gapChecks`, default `review.judge.context` and
`Approved picture`) is listed, the gaps are printed in the run log and commented on
the pull request once per head as report-only until the release, and are no fix
task, so no run is refused (exit 24) over them.

**Kept for listed work.** `review.judge.duringReleaseLabels` (a list of label names,
default none) keeps the design critic, run and blocking, for a ticket or PR carrying
any of them while the release pause holds: the sweep judges only those PRs, the
driver hands their critic findings on as blockers and their evidence gaps as tasks,
the merge lane waits on their `review.judge.context` status once one is posted and
takes them out on its red, and the rebuild pass counts that red as required. Every
other item stays paused. A caller that knows its item asks with that item's labels
(`release_labels_of`, one batched read, only when the list is set); labels that
cannot be read keep the critic. No key, or an empty list, is exactly as before.

**Dark after the release.** `evidence.darkAfterRelease: true` says the project's capture
shoots dark only once `release.done` is true. Until then the critic owes no dark region of
the approved picture a shot; light regions are owed as before, and dark ones again after.

**Process fixes trump everything** (owner call 2026-10-20). A ticket wearing
`coordinator.processLabel` (default `process`) starts first, in any free place:
ahead of priority, kind order, polish and even an
entry put at the front. The queue, the shared sheet ("Process fixes first: N", each
row "Process fix") and the live view list them at the top. A swarm hold whose
reason says it is "for process fixes" (`install.sh hold "quiet night, for process
fixes"`), or whose file carries an `allow: process` line, lets only those start; a
plain hold holds them too.

**Priority decides, everywhere** (owner call 2026-10-19). The queue runs P0, P1,
P2, P3, then tickets with no priority, read fresh each tick. Within one
priority, product work before our own build tooling (`coordinator.toolingLabels`, default
`repo:agent-harness code-health project:ci-throughput project:harness-kit area:OPS
area:HYGIENE area:OPS-CONSOLE`, or a title scope in `coordinator.toolingScopes`,
default `gates ci harness ops pre-push dev`); then new work half-built, feature,
other, polish. An entry put at the front stays first.

**Polish lists are switched off** (the owner, 2026-11-02). The review adds nothing to
them and a list no longer rides along with other tickets for its screen; a list still
open is worked only as its own ticket (`{{POLISH_LIST}}` names its items). Polish new work (P3, a
polish kind, a polish list) starts only when nothing else can; a full list is never
started as a batch of its own (owner call 2026-10-22: one ticket, one PR). Sign-off batches are
ordered by priority too, so polish screens come last.
A reading nobody could take (CPU idle, free memory, load, cores) is no room.
The coordinator records each spawn's class (`new`, or `rebuild` for a PR it closed) in
`run-classes.tsv` beside the queue. The tick log shows
`ceiling: 7 running · room for 1 more: cpu idle 31%, 9 GB free` and
`split: 4 live (of 8, by priority)`, and `capacity.json` beside the queue
holds the same for the live view (`new: {slots, live}`).

**Starts ramp to the headroom.** After the first start of a tick the room is read
again before each next one: a new CPU sample, never the shared 5-second one, and
the lower of it and the median; the builders started this tick counted against
the fit; and each of them charged `agentMemGb` against free memory, because a
builder started seconds ago has used none of its memory yet. A start that eats the
headroom stops the rest; under `rampFreeMemGb` after the charge, a tick starts one.

**A ticket waiting on the owner is never respawned.** The owner-decision label
(`labels.ownerDecision`, default `needs:owner-decision`) is the one truth for it:
every spawner skips a ticket wearing it. A spawned builder has no question tool;
when only the owner can decide, it runs `scripts/owner-question.sh ask <ticket>
<slug> "<question>"` — the kit hands the rule, with that script's absolute path,
to the builder in `CLAIM_EXTRA`, which a project's own spawn-claim copy appends
too. It labels the ticket, then writes `decision:<ticket>:<slug>` to
`needs-you.md`. A question parks without the sign-off hold. The answer —
`needsme-watch.sh answer <key> "<answer>"`, from the watcher or the board walk —
takes the label off, comments it, and puts the ticket back at the front of the
queue with the answer in its note. A step that fails leaves the answer in
`answers.pending` and the line open, and `owner-question.sh sync` (each live tick,
and each watcher board pass) replays it. An open line whose ticket no longer wears
the label was answered on the ticket: sync ticks it and requeues the ticket.

### The merge lane — one PR into the trunk at a time

A repo without GitHub's merge queue lets every approved PR's auto-merge fire on
its own, so each merge moves the trunk under the next: approved PRs clash or go
red in turn, and two that passed apart can break the trunk together.
`scripts/merge-lane.sh` merges one at a time, and only a head that is up to date
with the trunk and green on every `gates.requiredChecks` check — so the trunk is
always exactly what was tested.

| Step | What the lane does |
|---|---|
| Joins | open, not draft, no hold label, auto-merge armed or the lane label. Live, the label goes on and auto-merge comes off |
| Order | the PR in flight stays head; then the first label (`P0`), then priority (the PR's own P label, else its ticket's; none last), then product before our own tooling, then the oldest approval, then the PR number |
| Behind | `update-branch` against the head it read; a conflict takes it out of the lane |
| Checks | waits on pending or missing; a flake (timed out, cancelled, a lost runner) is re-run once; anything else takes it out with the check named |
| Green | merged with `merge.method` and `--match-head-commit`; one merge per pass |
| Hold back on | re-cleared through `clear-hold.sh --reason --sha` only when `approval-kept.sh check` keeps it: every commit of the PR's own since approval is a merge (the trunk commits a merge brings do not count) and no screen file in its own diff changed, or the PR's own change to it is the same at both heads; otherwise the owner is told |

A PR out of the lane gets no fixer: it stays on the rebuild clock, which closes it
and builds its ticket fresh once it cannot merge. The status line is
`$STATE_DIR/coordinator/lane.status`; owner calls land in `needs-you.md`.

```sh
swarm/install.sh merge-lane                     # every 3 minutes; SHADOW unless MERGE_LANE_SHADOW=0
MERGE_LANE_SHADOW=0 swarm/install.sh merge-lane # live
swarm/install.sh uninstall merge-lane
```

The coordinator tick also runs it each pass wherever `merge.method` is set; the
lane's own lock keeps the two from overlapping, and `MERGE_LANE_SHADOW` decides
its mode in both. **Shadow is the default**: it writes "would …" lines to
`actions.log` beside the real merges and touches nothing. A swarm hold stops it.

| Key (under `mergeLane`) | Default | What it is |
|---|---|---|
| `label` | `queue:merge` | Membership that survives auto-merge being turned off. Every pass checks the repo has it; live creates it when missing, shadow logs "would create the lane label" |
| `firstLabel` | `P0` | Owner-flagged PRs that go to the front |
| `flakePattern` | runner-loss wording | Annotation text that makes a failure a flake |

### The nightly code sweep — one ticket per class, fixed at the source

Review agents also read code that has already landed. `scripts/code-sweep.sh` sweeps
one area of the repo a night, rotating through all of it, with the read-only
`code-sweeper` agent in a detached tree of the trunk. Each class of copied defect it
proves (at least `minInstances` copies: a hand-written guard in hundreds of handlers,
divergent copies of one helper) becomes ONE ticket carrying the fix at the source and
what stops the next copy, never one ticket per instance. An open ticket owns its class
by the body marker `<!-- sweep-class: <key> -->` and gets a recount comment when the
count moves; a class closed as not planned is never refiled; a class another open
ticket covers is left to it. At most `maxTickets` new tickets a night; the rest are
found again on a later night. It also reads the reviewer's pre-existing queue,
`$STATE_DIR/review/pre-existing.jsonl` (one JSON finding a line), from where the last
filing night stopped; no file is an empty queue.

It runs on this machine's own timer, not a CI runner: the queue it reads lives in the
state dir here, and a timer follows plugin updates with nothing pinned. Enable it with
`swarm/install.sh code-sweep` (shadow: it prints what it would file) and
`CODE_SWEEP_SHADOW=0 swarm/install.sh code-sweep` to file. It wakes at :17 of each
`hours` hour; the first wake on an idle machine (`minCpuIdle`) with no hold sweeps, the
rest find the night done. Every gh call and the agent run under a time limit. By hand:
`code-sweep.sh [--file] [--force] [--area <path>] [--areas]`.

| Key (under `sweep`) | Default | What it is |
|---|---|---|
| `areas` | derived | The areas in rotation. Unset: each top folder of the trunk, split while it holds more than `maxAreaFiles` code files (`<dir>/*` is a split folder's own files, `*` the root's) |
| `maxAreaFiles` | `300` | When a derived area is split |
| `extensions` | common source types | What counts as a code file when deriving |
| `minInstances` | `3` | Fewer copies is not a class |
| `maxTickets` | `3` | New tickets a night, at most |
| `labels` | `["sweep:class"]` | Put on every ticket; the first one is how its open and closed tickets are read, so the repo must have it |
| `hours` | `[1,2,3,4,5]` | The hours it wakes, at :17 (read at install) |
| `minCpuIdle` | `50` | Below this CPU idle the wake is skipped |
| `turns` · `timeoutMin` · `budgetUsd` | `80` · `45` · none | The agent's turn cap, time limit and optional spend cap |
| `maxQueue` | `40` | Queued pre-existing findings read a night |

## What it costs

`scripts/usage-report.sh [--since YYYY-MM-DD] [--by ticket|operator|week]` — spend per
spawned run from the records the spawner already leaves (`runs/<id>.json` + the log's
`result` line): ticket, operator, turns, cost, outcome (done / budget / error / died).
Reads records only, never an API. A window writes no run record, so the total is a
floor and the footer says so. `/standup` prints today's line; `/project` shows it per
programme.

## One copy, and it is this one

**The plugin is the only source.** A consuming repo carries no copy of a skill,
agent or hook the plugin ships, and neither does a machine's own `~/.claude`.

This is not tidiness. Claude Code loads from all three places and **does not
deduplicate across them**, so a second copy is a second live version. Measured
2026-09-27 on the estate this kit came from: `/claim` existed three times at
1,268 / 1,118 / 1,052 lines with 474 lines differing between the first two,
`/finish` differed by up to 654 lines across its copies, the review agents had
three and four copies each, and five hooks were registered three times over as
three different versions — firing in order, each one's verdict overwritten by
the next. No agent could say which version it had just run.

Two things keep it that way:

```bash
scripts/check-single-source.sh [<repo>]   # fails when a second copy appears
scripts/retire-duplicates.sh  [--check]   # clears a machine that still carries one
```

`retire-duplicates.sh` **refuses to run before the plugin can take over.** It
compares against the INSTALLED plugin, not the checkout, and stops when that
install does not yet register a hook it is about to remove — otherwise the
machine has no guard at all until the next update. Measured by doing exactly
that on 2026-09-28: ten registrations became one while the running install
registered six of the nine.

**A declared override is not a duplicate.** A project may legitimately shadow a
kit skill — most often because the kit has not extracted that layer yet and the
project's copy carries wiring the kit's does not. It says so in `harness.json`:

```json
"owns": { "skills": ["finish", "claim"], "agents": ["design-critic.md"] }
```

Both this gate and the project's own read that one key, because two gates with
two hardcoded lists is the same defect one level up — they drift, and the one
that drifts low stops failing.

`check-single-source.sh` belongs in a consuming repo's CI. It fails on a repo
copy; it reports a machine copy and only fails on it under `--strict`, because a
repo's CI cannot fix somebody's home directory.

**Precedence, when a copy does exist.** Plugin skills are namespaced, so a repo's
own `.claude/skills/<name>` never collides with the kit's: the repo's is invoked
bare (`/claim`), the kit's is always `/agent-harness:claim`. A per-user
`~/.claude/commands/<name>.md` shadows the same way. That shadow is silent, so
`precedence.sh` prints one line at session start for every kit skill the repo
overrides — a deliberate project override is legitimate; an accidental stale
copy is what the gate above is for.

## Running the tests

```bash
for t in hooks/*.test.sh hooks/lib/*.test.sh scripts/*.test.sh swarm/tests/*.test.sh driver/tests/*.test.sh; do bash "$t"; done
bash scripts/check-project-agnostic.sh
bash scripts/check-push-destination.sh
```

CI runs all of them on every push, and fails by name on a tracked suite no glob
reached — a suite nothing runs reports green by never reporting at all. `check-project-agnostic.sh` reports a control alongside its count — a zero from a strictness probe means clean, suppressed, or never ran, and the control tells you which.

## Not here yet

- The design layer (`/design`, `/critic`, `/flows`, the on-theme reminder hook) still reads its origin repo's kit and law by path. Child 3 of the extraction puts it behind `design.*` in the config. Those five commands are the ones `retire-duplicates.sh` leaves alone and reports rather than moving — the kit ships no copy of them yet, so removing them would lose them.
- The gates contract: `/finish` reads `gates.changed` for the local run, but the rest of the gate shape is still the consuming repo's. Child 4.

## Licence

MIT.

### Telling a status board that claims changed

Set `HARNESS_STATUS_REPO` to a repo that owns a status board, and `claim-lock.sh`
fires a `claim-changed` repository_dispatch at it whenever a claim is taken or
released:

```bash
export HARNESS_STATUS_REPO=owner/status-repo
```

Unset, nothing happens. A board that is down, misconfigured or gone can never
fail a claim — every failure is swallowed.

This exists because a cron cannot stand in for it: measured on the estate this
came from, GitHub delivered 4-7 scheduled runs a day against a request of 48.
