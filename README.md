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

**Depends on [superpowers](https://github.com/obra/superpowers)** — `writing-plans`, `systematic-debugging` (a plan on a bug ticket), `test-driven-development`, `verification-before-completion`, `receiving-code-review`; the review step runs Claude Code's own built-in `code-review` skill. The kit's skills invoke them by name and do not vendor them.

`brainstorming` waits on a person, so only `/agent-harness:file` uses it: an unattended build works from the approved spec on its ticket.

Also needed on the machine: `gh` (authenticated), `jq`, `node`, `python3` (hook self-tests only).

## The config

`.claude/harness.json` in the consuming repo. Every key below except `legacyEnvPrefix`, `sisterRepos`, `design`, `uat`, `law`, `merge` and `preApprovedWrites` is required; a missing one refuses by name.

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
  "gates": {
    "local": ["npm run gates"],
    "changed": ["npm run lint:changed", "npm run typecheck:changed", "npm run test:changed"],
    "formatChanged": "npm run format:changed",
    "requiredChecks": ["Typecheck + Unit tests", "Code gates"]
  },
  "review": {
    "attest": {
      "<reviewer>": {
        "owed": "<a command that prints the fingerprint this reviewer's verdict must carry, or that none is owed>"
      }
    }
  },
  "worktreeRoot": "~/your-worktrees",
  "worktree": { "prepare": ["npx prisma generate"], "sparseExclude": ["docs/evidence"] },
  "build": { "cacheDirs": ["apps/*/.next", ".turbo"], "cacheIdleMin": 30 },
  "design": {
    "kit": "@you/ui",
    "tokens": "packages/ui/src/tokens.ts",
    "surfacePaths": ["apps/web/**", "packages/ui/**"],
    "reference": ["docs/design/reference/kit.html"]
  },
  "preApprovedWrites": { "environments": ["Staging"], "decided": "<who>, <date>" },
}
```

- `trunks` is optional (default: `integrationBranch` alone): every branch an agent must never push to, such as the integration, release and deploy branches. `scripts/check-push-destination.sh --worktrees <repo>` reads it and lists each worktree branch whose upstream is one of them, since a push that names no destination goes to the upstream. The same script with a root (or none) scans the commands written in a tree: a `git push` that names no `src:dst`, or a `worktree add -b` from a remote branch without `--no-track`, is a finding. CI runs it on the kit.
- `issueRepo` is optional (default: `repo`): the repo whose issues are this repo's tickets, for a repo built from another project's queue. Every `gh issue` call goes there and its pull requests say `Closes <issueRepo>#<n>`; pull requests stay in `repo`. `scripts/plain-build.sh` reads its ticket from `repo` and pushes there, so it builds only a project whose tickets are its own.
- `gates.changed` — the CHANGED-ONLY checks an agent runs locally, in order. This is what `/agent-harness:finish` and the `gate-runner` agent run; the whole-app form is CI's job. Measured 2026-09-28 before this existed: load sat at 32-40 on 10 cores because every agent ran a whole-app typecheck and a full suite that the push hook and CI then ran again. `no-repo-wide-format.sh` refuses the whole-app form from an unattended run, so this is enforced rather than asked for.
- `merge.updateBehind` — optional, `agent` (default) or `bot`. Set `bot` when the repo requires PRs to be up to date and runs a bot that brings behind PRs up to date one at a time. Agents then leave a PR that is merely behind to the bot instead of merging the integration branch in themselves, which queued a full extra CI run and landed their PR ahead of the one the bot was landing, restarting it (#79). A conflict is still the agent's. `scripts/behind-pr-action.sh` makes the call.
- `review.attest` — one entry per reviewer the project attests, and **one entry is all there is**: two keys can disagree about which reviewers exist.
  - `owed` — the command that says whether that reviewer is owed on this diff and prints the fingerprint its trailer must carry. `/agent-harness:finish` Step 3.5 runs them all together. A bare string in place of the object is read as this.

  It is enforced by `/agent-harness:finish`, and `scripts/signoff-batch.sh` holds a pull request back from the owner until each recorded verdict is on its head. Absent entirely, the reviewers are advisory and nothing fails when one is skipped — which is the state that let 46 pixel-changing tickets ship with zero verdicts.
- `owns.skills` / `owns.agents` — kit names this project deliberately shadows. Everything else under its `.claude/` that the kit also ships is a duplicate and fails the gate.
- `architecture.skill` is optional: the name of the project's own skill that holds its structure (its layers, which module owns what, how a change is placed). `/agent-harness:file` invokes it while a spec is written.
- A sign-off is attached to a commit. `scripts/clear-hold.sh <pr> --sha <shown>` takes the head the operator was shown, refuses (clearing nothing) when the PR has moved since, and ends its comment or review with `<!-- approval-head:<sha> -->`; without `--sha` it clears and records no head. `scripts/approval-kept.sh approved-head <pr>` reads back the newest sign-off: an approving review's own `commit_id`, or a clear-hold comment in its own words, ending in the marker, that a person's removal of the hold followed within 300 seconds. A comment alone counts for nothing, because everything on the operator's token can post one. `approval-kept.sh check <approved> <head> [--screens "<cmd>"]` exits 0 when every commit of the PR's own since then is a merge and none of its screen files changed, or the PR's own change to each one that did is the same: its added and removed lines in `<trunk>...<approved>` against `<trunk>...<head>`, so a clean merge of a trunk edit elsewhere in a file the PR also edits keeps the sign-off. The PR's files are read at both heads, `<trunk>...<approved>` and `<trunk>...<head>`, so a resolution that takes the trunk's version, drops an added screen or undoes a rename still voids. It exits 1 when one did, and 2 when GitHub's comparison cannot be read or the own diff was cut short. A screen is every file that is not a test (`tests.patterns`, `*.test.*`, `*.spec.*`, `__tests__/`, `__mocks__/`) and not under `design.neverScreens` (files that never draw, such as a deploy stamp), unless `design.surfacePathsComplete` is `true`. Then `design.surfacePaths`, or `--screens` (a command reading paths on stdin and printing the screen ones), decides alone. A partial list keeps approvals it should void, so it is never trusted until it is marked complete. A project gate that re-applies a hold after a push should too.
- `gates.formatChanged` — the diff-only formatter, quoted back when a whole-folder format is refused.
- `stateDir` — per-machine state (the claims cache, the session label, the auto-skip list). One per project; two projects on one machine must not share it.
- `legacyEnvPrefix` — if your fixtures already pin env vars under an older prefix (`FOO_STATE_DIR`), declare `"FOO"` and the kit reads `HARNESS_X`, then `FOO_X`. The kit itself names no prefix.
- `gates.local` is the list of commands a build runs on a change before its first push, and again after each fix. When it is absent `gates.changed` is used; with neither, nothing ran and the build says so instead of passing. **CI is the one gate:** the full suite and the slow gates run there. `requiredChecks` names the CI checks a pull request waits on; a build adds the ones the branch's own rules require. A machine can add its own commands, one a line, in `$STATE_DIR/plain/checks.txt`; a line that starts `once: ` is a long one, run the first time and then only while it is red. Every command goes through `scripts/machine-gate.sh`, so a busy machine is waited out.
- `worktreeRoot` is optional (default `~/.harness-worktrees/<repo>`): where a build cuts its ticket's worktree. `~` is expanded. Never a temp dir — on macOS `$TMPDIR` is a `/var/folders` directory the system prunes file by file, and one is refused.
- `worktree.sparseExclude` is optional and **off by default**: folders an agent worktree leaves out of its checkout, e.g. `["docs/evidence"]` for committed screenshots, or file globs such as `["docs/evidence/**/*.png"]` to leave out only the images and keep the plan files beside them (measured at about 0.9 GB per worktree, 177 GB across 1,287). `scripts/worktree-sparse.sh add` cuts such a tree: a sparse checkout of everything except those folders. `scripts/plain-build.sh` does not use it and checks out the whole repository. The main checkout is never made sparse. A step that writes new files into an excluded folder stages them with `git add --sparse` (`worktree-sparse.sh add-flag <worktree>` prints the flag only when the tree is sparse); `/agent-harness:finish` already does.
- `build.cacheDirs` is optional: the build-output folders, as globs from a worktree's top level, that the cache pass removes. Default: `.next`, `.turbo`, `.nuxt`, `.svelte-kit` and `.parcel-cache` at the top level and under `apps/*` and `packages/*`. A folder holding a tracked file, or resolving outside the worktree, is never touched. The pass runs on `/agent-harness:finish` and in the sweeper, over every worktree it keeps.
- `build.cacheIdleMin` is optional (default 30): the sweeper leaves a cache folder alone if anything in it changed this recently, and leaves a worktree alone while any process has its working directory there.
- `design.surfacePaths` is optional: the globs this project calls a screen. Entries are git pathspecs, so `":(exclude)**/*.test.ts"` takes test files out; a list of only excludes is refused, because git reads it as every other file.
- `evidence` is optional: the shape the project's CI leaves when it photographs a pull request, read by `scripts/ci-evidence.sh`. **Evidence comes from CI, not from the agent's machine** (2026-10-16): `/agent-harness:finish` pushes, opens the pull request held with an `## Evidence routes` list, waits on `ci-evidence.sh wait <pr>` (a shell that costs nothing while CI works), fetches CI's pinned shots with `ci-evidence.sh fetch` and has the design critic judge them (Step 5.4). Keys and defaults: `dir` (`docs/evidence` — a commit after a verdict that touches only this folder, or nothing, carries the verdict forward), `begin` / `end` (`<!-- ci-evidence:begin -->` / `<!-- ci-evidence:end -->`, the body block CI writes; links outside it are not CI's evidence), `headMarker` (`ci-evidence-head:`, the commit CI photographed), `captureCheck` (`Capture and pin the evidence`), `decideCheck` (`Does this diff need pixels?`), `routesHeading` (`Evidence routes`). Local capture is a fallback a person switches on with `HARNESS_LOCAL_EVIDENCE=1` when CI evidence is down; the kit never sets it.
- `review.judge` is optional: the independent design critic (`scripts/critic-judge.sh`). **Only it sets the design status** (the owner, 2026-10-20). Its `sweep` command starts one for each pull request that is due, or a person does (`CRITIC_JUDGE_MANUAL=1`); it refuses anything else, a build run (`HARNESS_DRIVER_RUN`) above all. The kit does not schedule the sweep, and `hooks/no-self-design-verdict.sh` denies any session running the design recorder, committing a design-verdict trailer or starting the judge. It fetches only shots CI's own evidence commit wrote, behind a capture run that passed; stale shots hold the PR pending; the approved picture (the PR's own, or the plan's designRef) must pass `picture-evidence.py lint` and have every region shot, or the PR fails before any model runs. A picture with no region markers (approved before them) has its regions derived — its frames, else the PR's `## Evidence routes` at laptop/phone x light/dark — and the status description names the derivation; `scripts/picture-label.py` writes the markers in for good, attributes only. Real data and both widths are owed only by a picture approved on or after `coordinator.critic.realDataFrom` (2026-10-20; the picture's `data-picture-approved`, else its first commit or the ticket's "Picture approved" comment; no date known means exempt). The critic's answer must quote the shot set, name every shot it judged and end in a `FINDINGS … END FINDINGS` block of live findings only; it passes on SHIP, no DRIFT and an empty block. Verdicts live in a ledger only the judge writes (`<stateDir>/swarm/critic-judge/verdicts.tsv`), keyed on the shot set: the same pixels at a new head get the same verdict with no model call, and a PR comment or status description is never read back as one. A red verdict on a signed-off PR adds `labels.pmDecision` to its ticket. The judge never posts the status itself: it sends a `repository_dispatch` (payload `sha`, `pr`, `state`, `context`, `description`, `target_url`), and the project's own workflow re-posts it with the Actions token after checking the sender is the owner and the sha is the PR's open head. A ruleset that takes the check from GitHub Actions never counts a status a user token posts, and GitHub reads only the newest one, so a project using the judge must ship that relay. A verdict the ledger holds but never sent (`relayed.tsv`) is sent again from the ledger, with no model call. Keys and defaults: `context` (`Design critic`), `trailer` (`Design-Critic`), `agent` (`agent-harness:design-critic`), `mockGlob` (`.design/*-mock.html`), `turns` (40), `dispatch` (`design-critic-verdict`, the event type the relay listens for). Places, under `coordinator.critic`: `maxLive` (3; `review.judge.maxLive` is read when unset) judges at once — one place is always open, each above it only while the machine has room for another agent — and `timeoutMin` (20): a run past it is stopped, its place given back and the try counted. PRs owed a judgement start least recently started first. The project's own CI must stop writing that status from a trailer, or the two race.
- **An approved picture is readable from any machine** (`scripts/picture-approve.sh <ticket> <picture.html>`): the moment a picture is approved, the file goes into a secret gist (described `<projectName> #<ticket> approved picture: <file>`; `projectName` in harness.json, else the repo's name) and the ticket gets a comment starting **Picture for any machine** with the gist URL, the raw URL and the file's sha256. Rerun on the same file it does nothing; a new version publishes again. A ticket whose body (or whose parent's, for a split part) already names a gist as its approved picture needs neither. `/agent-harness:needsme` and `/agent-harness:bug` run it where they record an approval.
- **Evidence follows the approved picture** (`shared/picture-rules.md`, `scripts/picture-evidence.py`): every frame of the picture is a named region (`data-evidence-shot`, route, viewport, theme, optional setup); `/agent-harness:finish` writes each into `<evidence.dir>/<key>/plan.json` (the key as CI files it, `scripts/evidence-plan.sh`: a `<branchPrefix>NNNN/` branch's ticket, else the PR number) (a shot already planned keeps its setup) and lists them under `## Required evidence`; the independent critic fails the PR while any has no pinned shot. `picture-evidence.py lint` refuses a picture with no regions, without a laptop and a phone frame, or without the real-data cases (`duplicate-names`, `longest-names`, `empty`, `scrolled`) drawn or excused.
- `design.screenOf` is optional: a command that reads paths on stdin and prints the screen slug of each it knows. With it, the critic and the screen lookups (`scripts/screen-findings.sh`) know the screens a change touches, not only the screens its ticket is labelled with.
- **Evidence owed is work** (`scripts/evidence-gaps.sh`, `scripts/evidence-gaps.py`): a changed UI file that no evidence route or capture-plan shot renders (a page, a layout above it, or anything they import — relative, `@/`/`~/` and workspace-package imports followed), or a drawer, dialog, menu or sheet with no plan shot whose `setup` opens it, is an evidence gap. A plan the PR adds or edits replaces the routes, as CI reads it. The independent critic fails the PR on a gap before any model runs, as an `evidence gap:` finding, answered by an edit to `<evidence.dir>/<key>/plan.json`. `evidence.coverage.ignoreRoutes` (default `/dev`) names route prefixes whose pages are a component catalogue, not screens.
- **Only CI's shots are evidence**: `ci-evidence.sh` counts a shot only when it is linked at the sha the block names, that commit's subject starts `evidence.commitSubject` (`chore(evidence):`), the commit wrote the file, and CI's capture check passed on its parent. A builder's PNG inside the block is refused by name. A shot CI re-captured byte-identical is in the tree but not in that commit's diff; it still counts when its name is one CI's capture produces for this head (the folder's `plan.json` shot names, else the slugs of `## Evidence routes`) and its blob is one an earlier CI evidence commit on the PR wrote at that path.
- `ci-evidence.sh status` reads `stale` (exit 6 from `wait`) when CI kept shots pinned before a merge that changed one of the PR's own screen files, or a file one of them imports by a relative path; `ci-evidence.sh moved <pr> <from> <head>` is that test, for a project's CI to call before it carries pinned shots forward.
- `design.reference` — a path, or a list of paths, to the approved reference picture(s) that define this project's kit look (HTML or PNG). The `design-critic` agent's picture mode holds every proposed picture against it before the operator sees it, and returns `KIT: MATCH | KIT: DRIFT`; with no reference declared it returns `KIT: DRIFT`, so a project that draws pictures needs one. `scripts/check-picture-mode.sh` refuses a skill that hands the operator a picture without naming picture mode, or without the `/agent-harness:flows` audit and its `flow-audit.sh gate`: on a new or redesigned screen (`flow-audit.sh owed`) a picture with an open STRANDS or LIES gap is never sent, and those fixes join the critic's Critical/Major fixes in one redraw, with no second critic run.
- `design.pictureStory` — needed by any project that draws new or redesigned screens: a URL template for the clickable Storybook story of a surface's picture, with `<surface>` where the surface slug goes, e.g. `http://localhost:6006/iframe.html?id=pictures-<surface>--default`. It must be an `http(s)://…/iframe.html?id=…` URL (`flow-audit.sh story <surface>` prints it); the flow checker drives that story. Unset, or any other shape (a freehand HTML mock, the Storybook manager UI), and every owed picture is held as "no clickable story" rather than skipping the audit.
- `worktree.install` is optional: the command that gives a fresh worktree its own install (default `npm ci --prefer-offline --no-audit --no-fund`, with the project's `.npmrc` age rule lifted for a lockfile install). `worktree.dev` is optional: the command `scripts/builder-dev.sh start <worktree>` runs as that tree's dev server (default `npm run dev` when the root `package.json` has a dev script; `PORT` is set to the tree's own port). A build does not start one.
- `worktree.prepare` is optional: a list of commands run in every fresh worktree a build cuts. This is for whatever your repo generates per checkout and gitignores — a generated database client, a build artifact a hook imports. Absent is normal and skipped. A command that fails stops the build before a session starts, because a tree that cannot pass your pre-push is better discovered before the build than after it.
- `labels.ownerDecision` is optional (default `needs:owner-decision`): the label a ticket wears while a question only the owner can answer is open on it (`scripts/owner-question.sh`). A ticket wearing it is listed under Needs you.
- A ticket wears exactly one lifecycle status. Every step sets it with `issue_status_set <n> <status>` (`scripts/issue-status.sh`, sourced by `toolkit-env.sh`), which removes every other status label in the same edit, except `labels.blocked`, `labels.needsHuman` and `labels.externalBlocked`: a person's hold, each of which stays on until a lifter passes `--drop` for it; `scripts/check-status-label-writes.sh` fails CI on any other way of adding one. `labels.pmDecision`, `labels.pmTrack`, any status label in `labels.decision`, and `labels.batched` are markers that sit beside the lifecycle status on purpose: `set` keeps them, `issue_status_mark` adds one, and `--drop` takes one off when its question is answered.
- `labels.pmDecision` (default `status:pm-decision`) marks a ticket whose question is about its shape — which repo, how it splits, the order, the wording of its acceptance. The PM answers and clears it; the owner's hold label goes only on a question about pixels, a picture, a product or commercial call, or the data model.
- No shared install is kept: every builder's worktree has its own (`scripts/builder-install.sh`). An install is keyed on what it is built from (the lockfile, the root and each workspace's `package.json`, the platform and the node major) and kept once in a store (`BUILDER_INSTALL_STORE`, `~/.cache/agent-harness/installs`, the newest 3 keys); a tree whose key the store holds gets a copy-on-write clone of it (one `clonefile` on APFS, `cp --reflink` on btrfs/xfs), else it installs (`worktree.install`, default `npm ci --prefer-offline`) and stores the result. Measured on the origin project's Mac (1.76 GB, 120,644 files): an install 20 s and 1.8 GB, a clone 4–6 s and 44 MB. An install that exits 0 is checked against its lockfile before it is stamped. The worktree sweep keeps every tree with unpushed commits.
- A glob over a state folder is never handed to a command (`ls "$SWARM_LOGS"/*.log` is not run at all past ARG_MAX): list through `swarm_newest_logs`, a `for` loop or `find`; `scripts/check-argv-json.sh` and the write-time hook refuse it.
- `tests.patterns` is optional (default `["*.test.ts", "*.test.tsx", "*.spec.ts"]`): the globs, matched against the whole path, that name a test file for `scripts/check-deleted-tests.sh`. `HARNESS_TEST_PATTERNS` (space-separated) overrides it. A value that is not a list is a refusal, not the default.
- `tests.db` is optional: a throwaway, migrated database for a build's own test runs, e.g. `{"urlTemplate": "postgresql://u:p@localhost:5432/{name}", "admin": "postgresql://u:p@localhost:5432/postgres", "setup": "npx prisma migrate deploy"}`. Each writing session and each run of the checks gets its own, named `hp_<ticket>_<time>_<n>`: created through `admin` with `createdb`, `setup` run in the ticket's tree, `DATABASE_URL` exported, and dropped with `dropdb` on the way out. `urlTemplate` must hold `{name}`. One that cannot be made is waited for and tried again; the tests never run without it. Absent, nothing changes.
- `preApprovedWrites` is optional: environments whose writes (a back-fill, a one-off script, a data fix) the operator has approved in advance. `decided` is required and names who made the call and when. The standing rules say a general policy is not a yes; this is the one exception, and `hooks/standing-rules.sh` appends it to every session as its own section. It never covers an outward-facing action in any environment (publishing to a real account, sending email or messages), any environment not listed, or a command refused at a prompt, and the section says so. Only the operator adds or widens it. Two things hold that line. Only the committed value counts: a working-tree value that differs from `HEAD`'s grants nothing until it is committed. And `hooks/guard-pre-approved-writes.sh` refuses an agent's change to the parsed value (Write, Edit, and the Bash routes that name the file, plus `git commit`, `checkout`, `restore` and `apply`) and tells it to ask the operator. It judges writes, not mentions: a script that only reads the file (an assignment naming its path, a test, a query) runs; a script byte-identical to the one the installed kit ships is the kit's own behaviour and is not read, while a changed copy is judged on what it says; and a refusal inside a script names the script and the line. Removing the key stays allowed, since that grants nothing. Both values are pasted into the rules, so they are held to plain tokens: a name is letters, digits and `. _ -` with no spaces, up to 32 characters, and never a word for every environment (`all`, `any`, `every…`, `*`); `decided` is exactly `<name>, YYYY-MM-DD`. Anything else, a `harness.json` that is not one JSON object, or one that names the key twice, grants nothing, and the session is told so.
- `design` is optional: a backend-only project has none, and the design skills refuse on its absence rather than inventing one.
- `panel` is optional and only `/agent-harness:panel` reads it: `dir` (where your rooms live, e.g. `.claude/panel`, required for the panel), `bar` (the gate, default 70), `browser` (a Playwright install for click-checks), `builderPrompts` (your spec-review prompts). The rooms — one file per product area, the people who'd use it — are yours and live in `dir`; the kit ships only the method and the five screen reviewers. Memory and runs stay per machine under `stateDir/panel`.

Read a value with `toolkit_cfg <dotted.key>` after sourcing `scripts/toolkit-env.sh`. Arrays join on spaces, so `for l in $(toolkit_cfg labels.decision)` reads naturally.

The file is read from `origin/<integrationBranch>` after a one-branch fetch (once per process), so a stale checkout cannot hide a key that has merged. The working tree is read only when no remote ref carries the file, and the clone's `HEAD` after that. `HARNESS_CFG_PATH` pins a file and `HARNESS_CFG_REF` a ref; `HARNESS_CFG_FROM` names where the config came from.

Env overrides always win over the config: `HARNESS_STATE_DIR`, `HARNESS_REPO_ROOT`, `HARNESS_MAIN_REPO`, `HARNESS_SISTER_REPO`, `HARNESS_CFG_PATH`, `HARNESS_LOGIN`, `HARNESS_KIT_ROOT`.

## What is here

```
skills/    file bug finish needsme standup project ui-gate flows cheatsheet
           sweep-worktrees panel (+ its five screen reviewers)
agents/    gate-runner frontend-gate design-critic code-sweeper
           flow-cartographer flow-checker
hooks/     hooks.json + the scripts it runs, each with a .test.sh beside it
scripts/   plain-start.sh · plain-build.sh (the builds — see below)
           toolkit-env.sh (the resolver) · claim-lock.sh (who holds a ticket)
           issue-status.sh (the one writer of a ticket's status label)
           machine-gate.sh (heavy checks take turns) · close-ticket.sh
           clear-hold.sh · approval-kept.sh (does a sign-off survive an update; the
           head it was given at)
           signoff-push-guard.sh (a pre-push: no screen change after the owner signs)
           check-project-agnostic.sh (CI) · panel-report.py (the panel's report)
           check-deleted-tests.sh (a deleted test is accounted for — see below)
           check-push-destination.sh (every push names its destination; CI)
           critic-judge.sh (the independent design critic)
           code-sweep.sh (the nightly sweep of landed code — see below)
           signoff-batch.sh (held PRs green apart from the hold, every reviewer's
           recorded verdict on the head, in batches of five)
           needsme-watch.sh (the shell half of /needsme --watch: asks once, idles free)
           pr-watch.sh (waits on a PR in the shell)
swarm/     the live page, the status line and the machine's readings — see
           swarm/README.md
rules/     standing-rules.md — put in front of every session by a hook, so a
           second machine behaves like the first
shared/    operator.md · agent-signoff.md · picture-rules.md · run-sheet.md
           signoff-last.md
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
| Stop | `keep-working.sh` | refuses a hand-back mid-loop while the scope still has runnable tickets (a loop is on while `$STATE_DIR/.loop-active` exists) |
| Stop, UserPromptSubmit | `heartbeat.sh` | asks a loop wake with no status to add one plain `Status:` line (the old block still passes); a status naming only a wait gets advice on the next prompt, never a refusal |
| Stop | `context-size.sh` | tells the operator, in the window and by a desktop ping naming it, when the window's context passes `HARNESS_CONTEXT_WARN_TOKENS` (default 300k) and at each 100k above it; never refuses the stop |
| StopFailure (rate_limit) | `usage-limit.sh` | records when the plan's usage limit resets in `$STATE_DIR/usage-hold`, so the code sweep starts nothing until then |

The git-safety rules are hooks, not hookify rules, on purpose: hookify loads rules with a relative glob on `.claude/hookify.*.local.md`, so every rule is inert unless the session started inside a checkout. A hook reads the command text before bash does and does not care about cwd. **A consuming repo that carried these as hookify rules removes them**, or they fire twice.

### Sign-off comes last

The owner signs a screen after everything else, and nothing they signed changes
afterwards. Three places hold it:

- `signoff-batch.sh` sends a held PR to the owner only once every `review.attest`
  reviewer's recorded verdict (`<Key>: SHIP (<who>) <fingerprint>` in an empty
  commit) is on its head, walking past empty commits, CI evidence commits
  (`evidence.commitPrefix`) and merges that only bring the trunk in.
- `/agent-harness:finish` leads with `shared/signoff-last.md`: a pixel finding on a
  signed PR is a follow-up.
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

The screens are one set, `approval-kept.sh screens`, which the guard and the skills
share: `design.surfacePaths` plus `design.extraScreens` (files outside those globs
that still draw — a stylesheet, `public/` images, copy an API serves), never tests,
`design.neverScreens` or release notes (Markdown, `docs/`, `.changeset/`, CHANGELOG:
their wording may change after sign-off). A server-only fix is not a screen.
`approval-kept.sh check` keeps a wider rule for a merge — with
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

A folder with nothing left in it takes one line, its path ending in `/`. "covered by" must name a test file that exists at head with a live case;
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

It runs in two places, so skipping a skill does not skip it:

- **CI** — `.github/workflows/deleted-tests.yml` is a reusable workflow. The
  consuming repo calls it on `pull_request` (with `edited` in the types, so fixing
  the body re-runs it) and makes `Deleted tests are accounted for` a required
  check. It reads the pull request's merge commit, so `HEAD^1..HEAD` is exactly
  what merging changes. While this repo is private the caller passes a token that
  can read it as `harness_token`, and the repo's Actions access setting must allow
  the caller's workflows. The kit runs it on itself through
  `kit-deleted-tests.yml`, with `*.test.sh` as its pattern.
- **`/agent-harness:finish`** — Step 5.6, before the merge.

## Building a ticket

`scripts/plain-build.sh <ticket>` takes one ticket from the ready label to merged:

1. **Write.** One Claude session gets the ticket with its comments, works test first in a
   worktree of its own, and commits. If the ticket leaves something open it builds what the
   ticket says and writes the question in the pull request.
2. **Check and review.** The project's checks (`gates.local`) run once while a second session,
   which did not see the writing, reads the change once.
3. **Fix.** Every red check and every finding goes back to the writing session together. A fix
   that answered a critical or major finding is read once more.
4. **Follow.** It pushes, opens the pull request with `merge.queueLabel` (default
   `mergify-trial`) and watches it: a red test, a clash or a failed batch goes back to the same
   session, and a run that was cut off is run again. When it merges, the ticket is closed, the
   claim given back and the worktree removed.

It stops for a person in four cases, each written on the ticket: a person put a stop on it, its
pull request was closed, the machine could not set the worktree up, or a fix round changed
nothing. Its record is `$STATE_DIR/plain/<ticket>/`; run it again on the same ticket and it
carries on from there.

`scripts/plain-start.sh <label> [<how many at once>]` is one pass over the ready tickets that wear
the label, urgent first, then oldest, up to five at once unless told otherwise. A build that died is
started again before anything new. **The ready label is the queue**; there is no other list. In
`$STATE_DIR/plain/`, `only.txt` (one ticket number a line) limits what may start, and `pause` stops
new starts while the running builds finish.

The kit installs no timer. To keep builds going with no window open, have launchd, cron or Task
Scheduler run `plain-start.sh`. The page, the status line and the machine's readings are
[`swarm/README.md`](swarm/README.md).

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
found again on a later night. It also reads the queue of findings in older code,
`$STATE_DIR/swarm/sweep/pre-existing.jsonl` (`scripts/sweep-queue.sh add` puts one there), from where the last
filing night stopped; no file is an empty queue.

It runs on this machine, not a CI runner: the queue it reads lives in the state dir here.
The kit installs no timer for it. Schedule `scripts/code-sweep.sh` from outside, once an
hour through the night: the first wake on an idle machine (`minCpuIdle`) with no hold sweeps,
and the rest find the night done. Without `--file` (or `CODE_SWEEP_SHADOW=0`) it prints what
it would file. Every gh call and the agent run under a time limit. By hand:
`code-sweep.sh [--file] [--force] [--area <path>] [--areas]`.

| Key (under `sweep`) | Default | What it is |
|---|---|---|
| `areas` | derived | The areas in rotation. Unset: each top folder of the trunk, split while it holds more than `maxAreaFiles` code files (`<dir>/*` is a split folder's own files, `*` the root's) |
| `maxAreaFiles` | `300` | When a derived area is split |
| `extensions` | common source types | What counts as a code file when deriving |
| `minInstances` | `3` | Fewer copies is not a class |
| `maxTickets` | `3` | New tickets a night, at most |
| `labels` | `["sweep:class"]` | Put on every ticket; the first one is how its open and closed tickets are read, so the repo must have it |
| `minCpuIdle` | `50` | Below this CPU idle the wake is skipped |
| `turns` · `timeoutMin` · `budgetUsd` | `80` · `45` · none | The agent's turn cap, time limit and optional spend cap |
| `maxQueue` | `40` | Queued pre-existing findings read a night |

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
"owns": { "skills": ["finish", "bug"], "agents": ["design-critic.md"] }
```

Both this gate and the project's own read that one key, because two gates with
two hardcoded lists is the same defect one level up — they drift, and the one
that drifts low stops failing.

`check-single-source.sh` belongs in a consuming repo's CI. It fails on a repo
copy; it reports a machine copy and only fails on it under `--strict`, because a
repo's CI cannot fix somebody's home directory.

**Precedence, when a copy does exist.** Plugin skills are namespaced, so a repo's
own `.claude/skills/<name>` never collides with the kit's: the repo's is invoked
bare (`/finish`), the kit's is always `/agent-harness:finish`. A per-user
`~/.claude/commands/<name>.md` shadows the same way. That shadow is silent, so
`precedence.sh` prints one line at session start for every kit skill the repo
overrides — a deliberate project override is legitimate; an accidental stale
copy is what the gate above is for.

## Running the tests

```bash
for t in hooks/*.test.sh hooks/lib/*.test.sh scripts/*.test.sh swarm/tests/*.test.sh tests/lib/*.test.sh; do bash "$t"; done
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
