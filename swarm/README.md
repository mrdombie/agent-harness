# The swarm layer

Agents that run without a session open: one scheduler keeping each programme's
slots full, one queue saying what runs next, one watcher bringing an agent back
to a broken pull request, one live view everything else reads, one reporter,
and one file that installs the timers.

It replaces eight scripts that lived on one machine, six timers installed by
hand, and 58 launchers written into `/tmp` — none of which had a test.

| File | What it does |
|---|---|
| `swarm-env.sh` | Where everything is, and every call out of the process. Sourced by the rest. |
| `time.sh` | The two clock conversions, on either `date`. Shared with the test fixture. |
| `queue.sh` | One queue. `add` · `list` · `next` · `remove` · `clear` · `drain`. |
| `scheduler.sh` | One pass: top each programme's queue up, drain it to the cap. |
| `repair-watch.sh` | Warn on a PR red only on a check that warns until the release · unblock · restart after an outage · raise the alarm. It sends no agent to a red or clashing PR: the coordinator rebuilds one that cannot merge (`scripts/rebuild.sh`). |
| `live-view.sh` + `live-view/` | The page and the snapshot every other part reads. It also shows the coordinator's queue (`$STATE_DIR/coordinator/queue.json`, in run order, with notes) and a banner while spawns are held. It leads with the release: "Release: N tickets", done · left · %, the left split into product and our own tooling (the coordinator's `coordinator.toolingLabels` / `toolingScopes`, handed over by `live-view.sh`), and a muted line of what is outside it (lower priority, post-launch, wrappers, parked). The release is the open tickets at `swarm.releasePriorities`, less `swarm.afterLaunchLabel`, the `swarm.postLaunchMilestones`, parked work and the wrappers; done, added and the pace count the same population (one batched read of every open ticket, kept in `$SWARM_DIR/board.json` at most once in five minutes; one call of search counts kept fifteen minutes; the wrappers and post-launch milestone rows the search cannot leave out, read beside it and taken off). Then today's counts; how the build is doing — the newest row of `scripts/build-measures.sh` (merged per day, reverted share, reviews to pass, open-to-merge time, finding tickets, feature lead time, each naming what it counts) beside the frozen baseline in `measures-baseline.jsonl`, the script run from here at most hourly; one row per builder, Needs you — every open issue and pull request carrying one of `swarm.ownerLabels` — and the machine. |
| `hold-status.sh` | Whether the owner's pause or the plan's usage limit holds spawns, why and until when, as JSON — the same functions the coordinator decides with. |
| `report.sh` | One screen, one JSON, one push. |
| `status-line.sh` | The line at the bottom of every Claude Code window. `--install` wires it up. When the live view does not answer it shows the coordinator's last check (`last check 10:52 · 3 building · next 10:57`), or `coordinator silent since 10:40` past ten minutes. |
| `coordinator-feed.sh` | Signs of life: the coordinator's log followed live, one row per check, build started or finished, red PR and sign-off batch. No model calls. `install.sh coordinator` opens it once in a terminal window; `--open` opens it again. |
| `keeper.sh` | Keeps one interactive session (the coordinator tab) going. `keeper.sh adopt <session-id> [cwd]` names it in `$STATE_DIR/coordinator/keeper.json`; every 15 minutes (`install.sh keeper`, opt-in) a pass that finds its transcript quiet for 40 minutes and no claude process holding it (`~/.claude/sessions/<pid>.json`, or the id in a claude's args) runs one `claude -p --resume <id> "<prompt>"` from its cwd, under a lock and a 30-minute limit, unless the usage hold or the swarm hold is on. Nothing the turn starts outlives it: the turn runs in a process group of its own, every command the session starts goes through `keeper-shell.sh` (named in `CLAUDE_CODE_SHELL_PREFIX`), which records the shell's pid in `keeper-run.<id>.pids`, and when the turn ends, or the keeper is stopped, the keeper ends that group and every recorded shell's group (TERM, a short wait, KILL); before a resume it ends what the last resume of that id left and logs `ended N process(es) left by the last resume of <id>`. Not caught: a process that starts a session or group of its own (`detach.sh`, a builder), which is how a job meant to outlive the turn is started. One line per decision in `$STATE_DIR/coordinator/keeper.log`. Stop it: `install.sh uninstall keeper`. |
| `install.sh code-sweep` | Opt-in: wakes `scripts/code-sweep.sh` at :17 of each night hour (`sweep.hours`, default 1 to 5; `17 1,2,3,4,5 * * *` in crontab off macOS). The first wake on an idle machine sweeps one area; shadow unless `CODE_SWEEP_SHADOW=0` at install. See the README's nightly code sweep. |
| `install.sh` | Writes and loads the timers. `status` reads back what is loaded. |
| `detach.sh` | Runs a command in a session of its own. |

## Start it

```sh
swarm/install.sh          # every job this project needs
swarm/install.sh status   # what is actually loaded
swarm/report.sh           # what is happening now
```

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

## Queue a ticket with a brief

This is what the hand-written launchers were:

```sh
swarm/queue.sh add 1234 --brief notes.md --front
swarm/queue.sh add 1234 --reset      # release the claim and re-ready it AT DRAIN TIME
swarm/queue.sh list
```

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

Where the step-runner has written its own step record, that is read instead of
inferred. Where a fact cannot be read the step is `unknown` and its name travels
with the row, so a reader is told rather than shown a guess. **Nothing on the bar
comes from what an agent said about itself** — an agent's narration is the one
thing on the machine that cannot be checked.

Three pairs are kept apart because each one otherwise reads as the wrong answer:
no PR versus the forge could not be asked; nothing committed versus the worktree
was swept; no review on this branch versus this repo has never stamped one.

The plan bar uses the same effort table as `/project` — S 1, M 3, L 8, XL 20 —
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
or Stopped: <reason> — next: <who> (PM, the owner, a machine fault or the queue,
from the park line the run logged), with its PR link and finished-at time. Open
PRs come from the shared open-PR file; closed ones and today's merges into the
trunk (the Merged today section) from two REST calls kept in `swarm/pr-states.json`
(`SWARM_PR_STATES_MS`, default two minutes, never under one), never a call per
row. An open PR's state is believed only for the head it was read on (a third
REST call names the newest-updated open PRs' heads), and a failed check outranks
checks still running ("A check failed: X (2 still running)"). Only a check the
trunk's ruleset requires (`rules/branches/<trunk>`, read once in ten minutes into
`swarm/required-checks.json`) and the project does not list in
`release.nonBlockingChecks` can be the failure; a report-only red is a muted
"notes: widths, lesson" beside the row's real state. With
`signoff.untilLaunchPm: true` in harness.json, a person-park's "next" is the PM,
unless its text is legal or commercial (`SWARM_OWNER_ONLY_WORDS`). Only a stop, a
failed check or a clash is red. The header counts the rows by state.

A live row names its step from the driver's state where the run is on this
machine, else from the claim's `step`. Another machine's row is coloured from that
host's heartbeat, which carries each live run's last activity and line; the grey
ring means the heartbeat itself is older than `SWARM_HEARTBEAT_STALE_MIN` (15).

`plain-titles.json` beside the run records maps a ticket to the short title a
person should read; without one the title is cut back to the clause that names
the thing.

## The rules it holds to

- **The cap is per programme, and it is three.** Eight agents on one programme
  kept every pull request clashing on the same files, and an earlier eight ran
  4h43m with zero merges against a sequential baseline of three. Two programmes
  may run three each; they do not share files.
- **No answer from the live view means BUSY, never room.** A down view used to
  read as zero agents, so the scheduler filled every slot on a full machine.
  A snapshot older than two minutes is discarded and takes the same path. The
  status line answers the same way, in words: `swarm view not answering`.
- **No agent is sent to a red pull request.** A repair re-entered a stale branch and
  guessed; one that cannot merge within `coordinator.rebuildAfterMin` is closed and
  its ticket built fresh by the coordinator instead.
- **Nothing leaves the machine that a person has not seen.** The reporter sends
  step labels; a step whose text is a bare command becomes "Running a command in
  its workspace", and anything token-shaped is replaced behind that.

## Settings

All optional, under `swarm` in `.claude/harness.json`; each is also an
environment variable of the same name in capitals. The defaults name no project.

| Key | Default | What it is |
|---|---|---|
| `swarm.cap` | 3 | Agents at once, per programme |
| `swarm.builderMcpServers` | `{}` | The only MCP servers a spawned builder or judge loads (an `mcpServers` object). Every `claude -p` the spawner starts, including one started by another installed copy of the kit it re-execs into, gets `--strict-mcp-config` with this list, so user, project and plugin servers stay out. Interactive (`--fg`) sessions keep theirs |
| `labels.batched` | `status:batched` | A child of a batch ticket. The batch's one PR builds it, so every spawner treats the label as a stop (`swarm_blocking_labels`); `/agent-harness:finish` closes the children the batch ticket lists once its PR merges (`scripts/close-batch-children.sh`); a child whose batch is closed any other way, or that names no batch, goes back to ready on the next housekeeping pass (`scripts/release-batch-children.sh`, `--check` to list them). Retired for new work: nothing applies it |
| `swarm.minCpuIdle` | 15 | Busy below this CPU idle percent, the median of the recent samples (`top` on macOS, `/proc/stat` on Linux, ~2s) — the scheduler, the coordinator tick, repair-watch, and every session path through `scripts/machine-gate.sh` |
| `swarm.usageCeiling` | 0.95 | Spawn nothing while the newest run's latest usage reading puts any plan window at or over this share, until that window resets — a run started there dies at the wall mid-work |
| `swarm.idleSamples` | 5 | How many recent CPU idle samples the median is taken over (`SWARM_IDLE_SAMPLES`). One sample read 5%, 55%, 19%, 4% and 44% within minutes on 2026-10-16; each tick and each gate read adds one to `~/.cache/agent-harness/cpu-idle.history` |
| `swarm.idleMaxAgeSec` | 1800 | The oldest sample that still counts (`SWARM_IDLE_MAX_AGE`): fifteen coordinator ticks at the default 120s |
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
| `swarm.quietSec` | 1200 | An agent silent this long is stuck |
| `swarm.idleMin` | 20 | Nothing running this long, with work waiting, is a stall |
| `swarm.budgetUsd` | 150 | The runaway guard on a spawn |
| `swarm.alarmLabel` | `swarm:stalled` | The label the one alarm issue carries |
| `swarm.alarmMention` | — | Who the alarm mentions |
| `swarm.reportUrl` | — | Where `report.sh --push` sends; unset means no push job |
| `swarm.statusRepo` | — | A repo to ask for a rebuild when something changes |

## Tests

```sh
for t in swarm/tests/*.test.sh; do bash "$t"; done
```

They run against a throwaway repo and stubs standing in for the forge, the
live view and the spawner, so no suite touches the network or starts an agent.
CI runs every tracked suite and fails by name on one no glob reached.
