# The live page, the status line and the machine readings

What a person watches builds with. The builds themselves are
`scripts/plain-start.sh` and `scripts/plain-build.sh`; this folder reads the record
each one keeps in `$STATE_DIR/plain/<ticket>/` and starts nothing.

| File | What it does |
|---|---|
| `swarm-env.sh` | Where everything is, and every call out of the process. Sourced by the rest. |
| `time.sh` | The two clock conversions, on either `date`. Shared with the test fixture. |
| `load.sh` | The machine's readings (CPU idle, load, memory, swap) and `swarm_busy`, the test `scripts/machine-gate.sh` waits on. |
| `live-view.sh` + `live-view/` | The page, and the snapshot the status line reads. It leads with the release: "Release: N tickets", done · left · %, the left split into product and our own tooling (`coordinator.toolingLabels` / `coordinator.toolingScopes`), and a muted line of what is outside it (lower priority, post-launch, wrappers, parked). The release is the open tickets at `swarm.releasePriorities`, less `swarm.afterLaunchLabel`, the `swarm.postLaunchMilestones`, parked work and the wrappers; done, added and the pace count the same population (one batched read of every open ticket, kept in `$SWARM_DIR/board.json` at most once in five minutes). Then one row per build; Coming up next, the ready tickets in the order `plain-start.sh` takes them; Needs you, every open issue and pull request carrying one of `swarm.ownerLabels`; what finished; and the machine. |
| `status-line.sh` | The line at the bottom of every Claude Code window. `--install` wires it up. |
| `detach.sh` | Runs a command in a session of its own. |

## Start it

```sh
swarm/live-view.sh           # serve the page on swarm.port
swarm/live-view.sh --print   # one snapshot as JSON, and exit
```

The kit installs no timers. Whatever should run by itself (the page,
`scripts/plain-start.sh <label>`, `scripts/code-sweep.sh`) is scheduled from
outside it, with launchd, cron or Task Scheduler.

Two files stop things, both written and removed by hand:
`$STATE_DIR/plain/pause` stops new builds from starting;
`$STATE_DIR/swarm/HOLD` (its first line is the reason) stops the code sweep.

`gh` keeps its token in the macOS keychain and a launchd job cannot read it —
the access prompt has nowhere to show, so `gh` hangs and the job logs nothing.
Write the token to a file the jobs can read:

```sh
gh auth token > "$STATE_DIR/swarm/gh-token" && chmod 600 "$STATE_DIR/swarm/gh-token"
```

## The status line

One line at the bottom of every Claude Code window, from the same snapshot the
live view serves plus the pull requests carrying the hold label:

```
3 agents working · 1 needs you
```

```sh
swarm/status-line.sh --install     # point ~/.claude/settings.json at it
swarm/status-line.sh --print       # compute it now, and see what it says
swarm/status-line.sh --uninstall
```

A plugin cannot ship a `statusLine` — the CLI's plugin content list has no such
entry — so `--install` writes the settings entry, refusing a settings file it
cannot parse rather than overwriting one. The command it writes carries this
copy's path, and a plugin's path carries its version, so **re-run `--install`
after a kit update**.

It says `swarm view not answering` rather than a count whenever it could not
see: the view is down, its snapshot is older than `swarm.staleSec`, or the
cached line is older than `SWARM_STATUS_MAX_AGE`. A hold count the forge never
gave reads `approvals unknown`. None of those is zero — an operator who reads
"no agents working" off a line that simply could not see starts more work on a
machine that is already full.

Claude Code runs this on every render, and the parts of the answer measure
170 ms (sourcing `swarm-env.sh`), 95 ms (the live view) and 581 ms (the forge).
So the render path reads one cached line and exits — 34 ms measured — and the
recompute runs detached behind it. No render waits on the forge.

| Variable | Default | What it is |
|---|---|---|
| `SWARM_STATUS_TTL` | 10 | Older than this, the line is refreshed behind you |
| `SWARM_STATUS_MAX_AGE` | 120 | Older than this, the cached line is no answer |
| `SWARM_STATUS_GH_TTL` | 120 | How long one forge answer is reused |
| `CLAUDE_SETTINGS` | `~/.claude/settings.json` | What `--install` writes |

## How far along

Every live row carries a seven-step bar, and every plan with an agent working
carries a progress bar. Both are in `swarm/live-view/progress.mjs`, and both are
read from facts:

| Step | The fact |
|---|---|
| Set up | the claim ref exists |
| Plan | the branch has a commit |
| Build | it has more than one |
| Check | the branch is on origin, so the pre-push gates ran and passed |
| Review | a review verdict trailer on the branch |
| PR | a pull request, and its check rollup |
| Merged | that pull request is merged |

A build on this machine keeps its own phase (`write`, `check`, `recheck`, `push`,
`follow`, `merged`), and that is read instead of inferred. Where a fact cannot be read the step is `unknown` and its
name travels with the row, so a reader is told rather than shown a guess. **Nothing on the bar
comes from what an agent said about itself** — an agent's narration is the one
thing on the machine that cannot be checked.

Three pairs are kept apart because each one otherwise reads as the wrong answer:
no PR versus the forge could not be asked; nothing committed versus the worktree
was swept; no review on this branch versus this repo has never stamped one.

The plan bar uses the same effort table as `/agent-harness:project` — S 1, M 3, L 8, XL 20 —
excludes epics, and counts the unsized rather than zeroing them. A plan whose
issue list could not be read keeps its row with no percentage: a row that
vanishes reads as "no plan" and a zeroed one reads as "no progress".

The reads are git and forge calls, so they are cached (`swarm.progressSec`,
default 60) and refreshed off the request path. A snapshot taken before the
first refresh lands says `unknown` on every step.

The finished list shows one row per ticket, its newest run, and says where the
ticket stands **now**, read from GitHub, rather than how the run ended: a run that
handed off a pull request is not a ticket that merged. A row reads Merged <time>,
Waiting for checks (n running), A check failed: <name>, Clashes with newer code,
Waiting for design review, Waiting for sign-off, Back in the queue, Running again,
or Stopped: <reason>, in the words the build left, with its PR link and
finished-at time. Open
PRs come from the shared open-PR file; closed ones and today's merges into the
trunk (the Merged today section) from two REST calls kept in `swarm/pr-states.json`
(`SWARM_PR_STATES_MS`, default two minutes, never under one), never a call per
row. An open PR's state is believed only for the head it was read on (a third
REST call names the newest-updated open PRs' heads), and a failed check outranks
checks still running ("A check failed: X (2 still running)"). Only a check the
trunk's ruleset requires (`rules/branches/<trunk>`, read once in ten minutes into
`swarm/required-checks.json`) and the project does not list in
`release.nonBlockingChecks` can be the failure; a report-only red is a muted
"notes: widths, lesson" beside the row's real state. Only a stop, a failed check or
a clash is red. The header counts the rows by state.

A live row names its step from the build's own record. A build on another machine
leaves no record here: it shows as a claim, with the host that holds it.

`$STATE_DIR/plain-titles.json` maps a ticket to the short title a
person should read; without one the title is cut back to the clause that names
the thing.

## The rules it holds to

- **No answer from the page is never "nothing running".** A snapshot older than two
  minutes is discarded, and the status line says `swarm view not answering`.
- **The page only reads.** It starts no build, stops none, and writes nothing to
  GitHub.

## Settings

All optional, under `swarm` in `.claude/harness.json`; each is also an
environment variable of the same name in capitals. The defaults name no project.

| Key | Default | What it is |
|---|---|---|
| `labels.batched` | `status:batched` | A child of a batch ticket. The batch's one PR builds it; `/agent-harness:finish` closes the children the batch ticket lists once its PR merges (`scripts/close-batch-children.sh`). Retired for new work: nothing applies it |
| `swarm.minCpuIdle` | 15 | Busy below this CPU idle percent, the median of the recent samples (`top` on macOS, `/proc/stat` on Linux, ~2s): what `scripts/machine-gate.sh` waits on and the code sweep holds for |
| `swarm.idleSamples` | 5 | How many recent CPU idle samples the median is taken over (`SWARM_IDLE_SAMPLES`). One sample read 5%, 55%, 19%, 4% and 44% within minutes on 2026-10-16; each read adds one to `~/.cache/agent-harness/cpu-idle.history` |
| `swarm.idleMaxAgeSec` | 1800 | The oldest sample that still counts (`SWARM_IDLE_MAX_AGE`) |
| `swarm.maxLoad` | 20 x cores | Runaway guard only, never the busy test: also busy above this one-minute load average. macOS counts blocked threads into the load, which read 42-103 on 10 cores on 2026-10-15 and 119-140 on 2026-10-16, once 140 at 41% CPU idle |
| `swarm.gateSlots` | 2 | Local gate runs at once, machine-wide (`HARNESS_GATE_SLOTS`) |
| `swarm.minFreeMemPct` | 10 | `scripts/machine-gate.sh` holds below this share of RAM available (`SWARM_MIN_FREE_MEM_PCT`; `kern.memorystatus_level` on macOS, `MemAvailable` on Linux). An unread reading is clear |
| `swarm.maxSwapPct` | 90 | The machine gate also holds above this share of swap in use (`SWARM_MAX_SWAP_PCT`), but only while free memory is under 25%: macOS leaves swap parked, 11.5 GB of it at 71% available on 2026-10-19 |
| `swarm.memMaxWaitSec` | 1800 | A memory hold alone goes ahead after this long, and says so (`SWARM_MEM_MAX_WAIT_SEC`; 0 is no bound), so a lasting shortage cannot hold a claimed ticket for ever |
| `swarm.port` | 4777 | The live view's port |
| `swarm.ownerName` | — | Who a finished row's "Waiting on …" names; unset reads "the owner" |
| `swarm.progressSince` | 2026-10-13 | The day "Progress to launch" counts done tickets from (local midnight) |
| `swarm.afterLaunchLabel` | after-launch | The label that sets a ticket after launch: outside the release |
| `swarm.releasePriorities` | ["P0", "P1"] | The priority labels the release is made of; any other priority, or none, is "lower-priority" |
| `swarm.postLaunchMilestones` | ["Post-launch", "Mobile (fast-follow)", "Echo phase 2 — Bodyguard + Sedric parity"] | Milestones, by title, whose tickets are after launch. The forge's search honours only one `-milestone:` per query, so their rows are read and taken off the counts |
| `swarm.ownerLabels` | needs:owner-decision, status:needs-human, needs:data-model, needs:human-approval | Needs you lists every open issue and pull request carrying any of these |
| `swarm.wrapperTitlePrefixes` | ["Batch", "PROGRAMME", "EPIC"] | Titles that start with one of these (any case, as a whole word) are containers, left out of the release's open, done and added counts and shown as "wrappers" on the outside line. The first names the batch wrappers; the rest count as epics |
| `swarm.wrapperLabels` | ["epic", "programme"] | Labels that make a ticket a container (an epic or programme), left out the same way |
| `swarm.staleSec` | 120 | A snapshot older than this is no answer |
| `swarm.progressSec` | 60 | How often the step and plan facts are re-read |

## Tests

```sh
for t in swarm/tests/*.test.sh; do bash "$t"; done
```

They run against a throwaway repo and stubs standing in for the forge,
so no suite touches the network or starts an agent.
CI runs every tracked suite and fails by name on one no glob reached.
