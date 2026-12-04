# Stampede user guide

Stampede builds a small frontier-model team around a Git repository. Herdr
owns the terminal panes and session. Stampede owns ticket dispatch, the
exact-commit test gate, and the integration queue. You choose the models and
run the arbiter yourself.

## Set up a repository

Install Herdr, Git, `jq`, a Python with `tomllib`, `timeout(1)`, GitHub CLI,
and the harnesses you want to use. AGY is required for the looper in this
release. Claude and OpenCode are recommended for the initial PM and architect
seats; setup can assign installed frontier harnesses to those roles instead.
Local model detection is deferred.
The target Git repository needs an initial commit so isolated seats can branch
from `HEAD`.

```bash
/path/to/stampede/bin/stampede setup /path/to/your/repo
```

Setup checks the installed harnesses and current AGY/OpenCode model lists,
then recommends a low-cost AGY Flash looper, Claude Sonnet PM, AGY Flash
GitHub and docs seats, two OpenCode GLM-5.3 architects, and a cheap helper.
You can change each provider and model, the PM and architect counts, and the
attention mode. `medium` is the default. The generated configuration is
`<repo>/swarm.config.toml`. Setup asks where to save `yeehaw.sh`; it does not
start agents or run the arbiter. Running setup again keeps an existing complete
setup; editing it makes `.bak` copies before replacement and retains existing
non-seat project settings, including the reviewer loop, plus the reviewer seat.

The launcher reads the repository's configuration. Standing briefs are
rendered from Stampede's installed templates, so the target repository does
not need its own `briefs/` directory. All model seats in a new setup use
isolated worktrees; only the human moves the base branch.

## Launch

Use the path chosen during setup:

```bash
/path/to/yeehaw.sh start --brainstorm --topic "a focused product question"
/path/to/yeehaw.sh start --wayfinder --topic "a milestone"
/path/to/yeehaw.sh start --seat-only
```

The first launch builds the Herdr layout, seats the chosen model agents
(including the bounded looper), starts the supervisor, and opens model-free
worklog, troubleshooting, and handoff panes in Ops. Each looper decision
uses one fresh, bounded AGY call from durable state; the Herdr agent seat
persists while the swarm is up. Usage is recorded in
`.herdr-swarm/looper-usage.jsonl`. A repeated launch reuses managed panes
and live seats.
`--seat-only` keeps automatic issue intake idle; a later brainstorm or
wayfinder launch enables it.
The `stampede up <repo> -m r -n <MAP_NUM>` Resume Map mode is bounded-looper
aware: it records the active map and steps through unticked map items
sequentially without continuous looper turns. Alternatively, label child
issues `loop:ready` and use `stampede up <repo> -m a` to drain the backlog.

The launch checks the project's test command. If Stampede cannot identify a
runnable suite, supply one when prompted; a gate cannot be trusted without
it. Run `stampede status <repo>` to see the configured roster, attention mode,
live Herdr agents, and recent activity.

Setting `[fanout] gate_concurrency = 0` runs tests inline. Both inline and
background tests follow the same review and integration policy.

Every launch also repairs what the previous run left behind before it seats
anyone. See
[Startup self-healing and worktree management](#startup-self-healing-and-worktree-management).

## Startup self-healing and worktree management

Every launch cleans up after the last run. You do not do any of this by
hand. A worktree with unmerged commits or uncommitted changes is never
removed before it has been saved. Git-ignored files are the one exception;
see [The worktree sweep](#the-worktree-sweep).

### What every launch does

1. **Checks the toolchain** (Herdr, `jq`, Git, Python, `timeout(1)`, GitHub
   CLI) and stops if a required piece is missing.
2. **Clears stale startup state.** Locks left behind by a crashed process
   are broken, and empty test scratch directories are removed. See
   [Startup hygiene](#startup-hygiene).
3. **Reconciles the worktree pool.** Worktrees of seats that died are
   archived and removed, so each seat starts in a clean one. See
   [The worktree sweep](#the-worktree-sweep).
4. **Seats each agent.** A seat that is running is kept. A seat that crashed
   or never finished starting is started again. See
   [Seat recovery](#seat-recovery).
5. **Starts the supervisor** and the model-free worklog, troubleshooting,
   and handoff panes.

A step that cannot finish safely stops the launch. Stampede never continues
with a half-built swarm. See [When startup stops](#when-startup-stops).

### The worktree sweep

The sweep looks only at this swarm's own worktrees: directories under
`<repo>/.herdr-swarm/worktrees/` on branches named
`swarm/<project-slug>/…`. The project slug is the one the launch prints
(`Project slug: …`). The root checkout, worktrees you made yourself, personal
branches, and the arbiter's integration worktree are never touched.

A seat worktree counts as abandoned only on positive evidence that the seat
is gone. The sweep reads the seat ledger (`.herdr-swarm/seats.json`) and
Herdr:

| Evidence | Result |
| --- | --- |
| The recorded process is alive, or the pane still exists | Live seat: kept, whatever the worktree holds |
| The recorded process is dead, or the pane is gone | Dead seat: removed. Unmerged or uncommitted work is saved first |
| Herdr cannot be asked, and no process was recorded | Unknown: kept, with a warning |
| The ledger has no entry for it | Kept, unless it is merged and clean |

"Unknown" is kept on purpose. Two swarms can share one repository. A Herdr
hiccup during one swarm's launch must not delete the other swarm's work.
If the launch reports `liveness unknown - preserved`, run it again once
Herdr answers.

What the sweep does with a dead seat's worktree:

- **Merged and clean:** removed. The branch stays. Git-ignored files in the
  worktree (`node_modules`, build output) go with it; they are not saved.
- **Dead seat, clean, with commits not yet merged:** saved to a salvage
  branch, then removed.
- **Dead seat, with uncommitted changes:** everything is committed to a
  salvage branch first, then the worktree is removed.
- **Work to save, and git-ignored files as well:** kept, and nothing is
  saved. Stampede cannot preserve an ignored file, so it leaves the
  worktree alone and says so. Check the files, delete them yourself if they
  are regenerable, and launch again.

To run the same audit by hand without changing anything, use
`stampede worktree`, which runs `scripts/worktree-sweep.sh`:

```bash
stampede worktree /path/to/your/repo                 # dry run: every worktree and its class
stampede worktree /path/to/your/repo --swarm-only    # the launch's scope
```

Add `--slug <project-slug>` to `--swarm-only` when `[swarm] name` in
`swarm.config.toml` differs from the repository's directory name. Without
it the sweep derives the slug from the directory name.

`stampede worktree /path/to/your/repo --apply --force` without
`--swarm-only` is the manual sweep. It removes clean merged worktrees, and
unlocked dirty worktrees after saving them (the branch keeps its name and a
`checkpoint/…` branch marks the save). It keeps worktrees that the seat
ledger records, and it never removes a locked seat worktree. Only the
launch does that, and only for a dead seat.

### Where saved work goes

A save puts the worktree's final state in two places:

- **A salvage branch**, `salvage/<project-slug>/<seat>-<timestamp>`. It holds
  the seat's commits and one more commit with everything that was not
  committed: modified files and new files alike. It is the complete record.
- **A salvage directory**,
  `<repo>/.herdr-swarm/salvage/<seat>-<timestamp>/`. It holds a browsable
  copy of the files that were new, and `AUDIT.txt`: the seat, its original
  branch, the save commit, the reason, the time, and the worktree path.

The timestamp is in Unix seconds. The branch and the directory are stamped
one after the other, so they can differ by a second; match them by seat
name. `AUDIT.txt` names the original branch, because it is written before
the branch is renamed.

The reason in `AUDIT.txt` names the path that saved the work: `dead seat
abandon` or `force sweep` for the launch's sweep, `prune at down` for
`stampede down`.

`stampede down` saves differently. It commits the complete state on the
seat's own branch and marks that commit with a branch named
`swarm/<project-slug>/<seat>-checkpoint-<timestamp>`. The worktree is
removed. Both branches stay. A worktree that holds git-ignored files is
kept here too, unsaved.

### Seat recovery

Every seat starts with one question: is its agent already registered?

- **Registered and running:** kept as it is.
- **Registered, but its pane is gone:** the agent died. A new pane is opened
  and the agent is started again.
- **Registered, but still starting:** the launch waits up to 30 seconds
  (`SEAT_LAUNCH_PENDING_GRACE_MS`). An agent that becomes ready in that time
  is kept. One that does not is treated as stuck: the pane is recycled and
  the agent is started again.
- **Not registered:** its worktree is prepared and the agent is started. If
  preparing the worktree fails, the sweep runs once more and the attempt is
  repeated before startup gives up.
- **Herdr cannot answer:** startup stops. Stampede will not restart a seat
  when it cannot tell whether it is running.

A start that fails is retried. Each attempt tries the seat's providers in
their configured order (for example OpenCode, then Claude) and moves on when
one cannot start the agent. The configured model is used only with the
first provider in that order. When none of them can start the agent, the
pane is recycled and all of them are tried again. There are three attempts
in all: the first, then `SEAT_START_RETRIES` retries (two by default). A
seat that ends up on another provider is reported in the launch output
(`primary … — seating …`).

### When startup stops

A seat that still cannot start after its retries stops the launch:

```
✖ FATAL: <seat> was not seated (<reason>). Startup stopped.
```

The lines under it show what the agent's pane is displaying and what to do.
Run `stampede doctor /path/to/your/repo` for provider problems and their
remedies. Fix the cause, then launch again. One common cause is a pane
waiting on Herdr's question about trusting the folder: choose **Yes, I trust
this folder** in that pane, then launch again.

When startup stops, nothing half-built is left behind:

- Panes and agents that this launch created are closed. Ledgers and
  available transcript tails are saved first, under
  `.herdr-swarm/snapshots/<timestamp>/`.
- Agents that were already running before this launch stay running. The
  next launch resumes them.
- The seat ledger is not rewritten, and the supervisor is not started.

### Startup hygiene

Right after the toolchain check, the launch clears what a crashed process
leaves behind.

- **Locks.** `provision.lock` and `arbiter.lock` in `.herdr-swarm/` are
  removed when the process that held them is gone. A lock held by a running
  process is left alone. So is a lock Stampede cannot read: if the launch
  reports one, make sure nothing is running, then remove it by hand.
- **Test scratch space.** Empty directories under `.herdr-swarm/gate-tmp/`
  are removed, but only while nothing in this swarm is running: no
  supervisor, no test run, no arbiter drain. While any of those is live,
  for example when you launch against a swarm that is already up, the
  scratch space is left alone. A directory that holds files is never
  removed.

Hygiene never modifies the record of what happened. `gate-logs/`,
`session-verdicts.jsonl`, `integration.jsonl`, `traces/`, and `salvage/`
are never touched.

`stampede doctor` runs the same toolchain check and clears nothing. It only
reports.

### Recover saved work

Run these from a plain shell.

```bash
cd /path/to/your/repo
git branch --list 'salvage/*/<seat>-*'
```

The command lists the salvage branches for that seat. Each name ends in its
timestamp. Then inspect the one you want:

```bash
cat .herdr-swarm/salvage/<seat>-<timestamp>/AUDIT.txt
```

The note gives the original branch, the reason, and the save commit.

```bash
git log --oneline main..salvage/<project-slug>/<seat>-<timestamp>
```

This lists the commits that did not reach the base branch. Replace `main`
with your base branch if it has another name.

```bash
git show --stat salvage/<project-slug>/<seat>-<timestamp>
```

This shows the save commit at the end of the branch: what was not committed.

To bring the work back, give it a working branch and check it out outside
the swarm's worktree directory:

```bash
git branch rescue/<seat> salvage/<project-slug>/<seat>-<timestamp>
git worktree add ../<seat>-rescue rescue/<seat>
```

Merge or cherry-pick from `rescue/<seat>` as for any other branch. The
salvage branch is complete by itself. The salvage directory is a second
copy, for browsing.

For work saved by `stampede down`, the commits are on the seat's own branch,
`swarm/<project-slug>/<seat>`, and the marker is
`swarm/<project-slug>/<seat>-checkpoint-<timestamp>`.

When the work is on a branch you trust, remove what you no longer need:

```bash
git branch -D salvage/<project-slug>/<seat>-<timestamp>
rm -r .herdr-swarm/salvage/<seat>-<timestamp>
```

`-D` is required because a salvage branch is unmerged by design.

## Choose how much attention Stampede uses

```bash
stampede attention /path/to/your/repo
stampede attention /path/to/your/repo quiet
stampede attention /path/to/your/repo medium
stampede attention /path/to/your/repo loud
stampede attention /path/to/your/repo resume TICKET
```

| Event | Quiet | Medium (default) | Loud, always stopped |
| --- | --- | --- | --- |
| GREEN gate | Log and notify; you run arbiter | One short AGY summary; you run arbiter | Pause that ticket for your review |
| New `loop:ready` issue | Queue it | AGY chooses a ready architect; Stampede checks the seat and lease before dispatch | Pause that ticket |
| RED gate | Pause and alert | One AGY diagnosis and at most one repair to the same isolated worker | Pause and alert |
| Blocked question | Pause and alert | Pause and alert | Pause and alert |

A pause affects one ticket; independent safe work can continue. A second RED
pauses the ticket in medium. In quiet, the existing supervisor's `drain-on`
command explicitly enables deterministic ticket intake without AGY turns;
this is **ticket dispatch**, not arbiter drain. Ticket state and decisions
stay in `.herdr-swarm/attention.json`, `worklog.log`,
`troubleshooting.log`, and `handoff.log`.

For quiet ticket intake, run `REPO_DIR=/path/to/your/repo bash
/path/to/stampede/loop-bot-herd.sh drain-on`; run `drain-off` with the same
prefix to stop intake. These commands only control new issue dispatch. The
arbiter remains manual.

## Inspect and run the arbiter manually

When the reviewer loop is enabled, Stampede records the assigned reviewer
before sending the request and accepts a verdict only from that independent
seat. A backup reviewer that implemented the ticket cannot review it; the
request stays deferred until the primary becomes available. Pending reviews
from older sessions without an assignment are redispatched by the supervisor.

Workers report `ARCH DONE #<ticket> <commit-sha>`. The supervisor re-runs the
project suite on that exact commit. GREEN candidates enter the integration
queue; startup and the ordinary supervisor loop leave them there. The
project-bound command below reads the target's profile and refuses to run
without a runnable test command.

```bash
stampede arbiter /path/to/your/repo init-ref       # once, after first launch
stampede status /path/to/your/repo
stampede arbiter /path/to/your/repo drain          # only after inspecting GREEN evidence
stampede status /path/to/your/repo
stampede arbiter /path/to/your/repo promote --confirm  # only after human review
```

`drain` re-tests the combined result and advances an integration ref. It does
not move the base branch. `promote --confirm` is the deliberate human step
that moves it. Run these from a plain shell, not an agent pane. The explicit
headless batch mode retains its own in-batch drain behavior when you choose
that separate command.

The integration test must leave HEAD and tracked or visible untracked files
unchanged. A successful test exit with a changed tree is handed back with its
gate log, and the integration ref stays unchanged. New GREEN arrivals can
enter the queue while an integration test is running.

An integration gate that times out or cannot run reports `UNDETERMINED`.
The candidate stays queued and the drain stops at that ticket. The queue
record and Ops trace carry the reason, plus the exit code and log when
available. Fix the test environment or timeout setting, then run `drain`
again to test the same candidate. A failing assertion produces `RED` and
returns the ticket to the worker for repair.

## Run everything automatically (autopilot)

The ceremony above is the careful default. When you want the swarm to run end
to end on its own, compose the existing switches with one command:

```bash
stampede autopilot /path/to/your/repo on            # quiet intake + auto drain + local promote
stampede autopilot /path/to/your/repo status
stampede autopilot /path/to/your/repo off           # restores your previous attention mode
```

`on` sets attention to quiet and enables deterministic ticket intake, makes
each supervisor pass drain the integration queue, creates the integration
ref if it is missing, and writes a promote grant (default four hours;
`--ttl SECONDS` to change) so the supervisor promotes locally when a drain
lands — the same grant `arbiter grant-session` writes, and it is only ever
created from a human shell.

Autopilot never disables the suite gate, the state locks, or the agent-pane
promote block, and it never pushes: local commits on the base branch stay a
human act and the unpushed watchdog still warns hourly. The root checkout
must stay on the base branch and clean for the automatic promote to succeed;
when the grant expires, drain keeps going and promote waits for you again.

## Leave, return, or stop

- **Leave for now:** press `ctrl+b q` in Herdr to detach. The server keeps
  panes and agents running; close the terminal after detaching.
- **Return:** run `herdr`, then `stampede status /path/to/your/repo`.
  Running the quick launcher again reuses the existing managed seats.
- **Stop deliberately:** inspect pending work, then run
  `stampede down /path/to/your/repo`. It confirms, snapshots ledgers and
  available transcript tails, closes Stampede-managed panes, and preserves
  unrelated operator panes. Isolated worker worktrees are saved before they
  are removed; see [Where saved work goes](#where-saved-work-goes).
- **Audit and sweep worktrees:** `stampede worktree /path/to/your/repo`
  lists every worktree and what a sweep would do with it. It changes
  nothing without `--apply`. `--apply` removes clean merged worktrees.
  `--force` also saves and removes unlocked dirty worktrees: it commits
  their complete state and copies the new files to
  `.herdr-swarm/salvage/` first. The launch runs its own scoped sweep; see
  [The worktree sweep](#the-worktree-sweep).

After a Herdr server restart, eligible native agent conversations resume only
if current Herdr integrations supplied session references. Check them with
`herdr integration status`. Each bounded looper decision starts from durable
state on its next event; the looper agent seat persists while the swarm is
up. A teardown snapshot records evidence; it is not a live conversation
restore.

For the older `stampede init` flow and its historical seat layout, see the
[legacy user guide](legacy-user-guide.md).
