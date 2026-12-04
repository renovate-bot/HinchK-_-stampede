# Design Document: Stampede Startup Resilience & Worktree Hygiene

**Date:** 2026-11-13

**Status:** PROPOSED (Ready for Operator Sign-off)

**Authors:** Coordinator & Operator (HinchK)

**Target:** `stampede` v0.6.2+ & `agent-army`

This draft records prior reports of operator choices. Confirm their provenance
and approve the complete design before implementation.

---

## 1. Intent and Why

Getting into a running Stampede swarm quickly from startup has suffered from two major friction points:
1. **Seat Boot Failures & Missing Agents**: When `stampede up` or `yeehaw.sh` launches, if an individual seat fails to boot, encounters an interactive prompt, or has a dead/stalled Herdr agent, `herdr-loop-swarm.sh` terminates immediately via `abort_skipped_seat`. Already-seated agents are left in limbo, and the operator is forced to perform manual terminal surgery.
2. **Abandoned Worktree Collisions**: Crashed, interrupted, or previously aborted swarms leave behind stale worktrees in `.herdr-swarm/worktrees/` or detached `HEAD` checkouts. On the next boot, `worktree_provision` fails when attempting to create branches or worktree paths that already exist, blocking startup.

The intent of this project is to make Stampede startup completely self-healing, fast, and resilient:
- The swarm cleans its own workspace and prunes abandoned worktrees on first boot.
- Dead or missing agents are automatically respawned into their designated seats without aborting the swarm.
- Working tree and project directories remain pristine.
- Documentation accurately reflects startup behavior and operational recovery.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Automatic Pre-Flight Worktree Sweep**: On `stampede up` (first boot), automatically audit registered git worktrees, cleanly prune merged/abandoned seat worktrees, and safely checkpoint any unmerged dirty seat state into `.herdr-swarm/salvage/`.
- **Self-Healing Seat Seating**: Detect missing, dead, or stalled Herdr agents during seat iteration. Rather than failing fatal immediately, attempt automated teardown of stale pane processes and respawn the configured provider cleanly.
- **Seat Reuse Isolation**: Eliminate variable leakage across seat provisioning loops (incorporating lessons from `agent-army` Plan 001) so re-used seats never cross-contaminate worktree paths.
- **Project Directory Cleanliness**: Ensure that temporary artifacts, lock files (`provision.lock`, `arbiter.lock`), and dead sockets are cleaned up on startup.
- **Documentation Truth**: Update `docs/user-guide.md` and related operational docs to explain the self-healing startup sequence and worktree lifecycle.
- **Manifesto & Roadmap Alignment**: Remove chaos testing, fuzzing, and arbiter invariant hardening from near-term plans, deferring them to a future major release.

### Non-Goals
- Fuzzing, chaos injection, or arbiter invariant hardening (explicitly deferred to a future major release).
- Rewriting the Herdr multiplexer protocol or replacing `herdr` CLI commands.
- Rewriting the core Arbiter CAS integration logic.

### Anti-Goals
- **Zero Work Loss**: Never drop dirty untracked or uncommitted code silently. Any pruned dirty worktree must be snapshotted to `.herdr-swarm/salvage/` with an audit ref.
- **Root Checkout Inviolability**: The main repository root checkout must never be pruned, checked out to a swarm branch, or dirtied.
- **Isolation to Swarm Worktrees Only**: Never touch external user worktrees (e.g., `.zcode/`, sibling development worktrees). Pre-flight sweep is strictly restricted to `.herdr-swarm/worktrees/*` and `swarm/<slug>/*`.
- **Silent Degradation**: If a critical seat cannot be recovered after retries, fail closed with clear diagnostic guidance rather than running a crippled swarm.

---

## 3. Approaches Considered

- **Approach A: Pre-Flight Auto-Reconcile & Self-Healing Boot (proposed)**
  - `herdr-loop-swarm.sh` runs `scripts/worktree-sweep.sh --apply` during preflight before seating.
  - Seating loop detects dead/unregistered agents and performs clean pane/agent recycling.
  - Pros: Zero friction for the operator. Instant return to a clean, working swarm state.
  - Cons: Requires careful state detection to ensure live seats are never disrupted.
- **Approach B: Interactive Startup Triage (`stampede doctor --fix`) (Rejected)**
  - Fails fast on conflicts and requires the operator to run a separate doctor command to clean worktrees and kill old panes.
  - Rejected: Violates the core objective of getting working in a Stampede quickly from startup without manual intervention.

---

## 4. Proposed Technical Specification & Invariants

### A. Pre-Flight Worktree Reconciliation & Swarm Scoping
1. **Scope Restriction**: `scripts/worktree-sweep.sh` will gain a `--swarm-only` flag (or enforce scoping when called from startup) to ensure it **only** touches paths inside `${REPO_DIR}/.herdr-swarm/worktrees/` and branches matching `refs/heads/swarm/${PROJECT_SLUG}/*`. IDE worktrees (e.g. `.zcode/`) and personal branches are strictly ignored.
2. **Liveness Reconciliation**:
   - `scripts/worktree-sweep.sh` will verify `seats.json` against live Herdr processes: a seat recorded in `seats.json` is only considered live if `herdr agent list` or `herdr pane list` confirms an active agent or pane for that seat in the current workspace. Stale entries from dead/crashed swarms are treated as abandoned.
3. **Pre-Seating Execution**:
   - Before entering the seating loop in `herdr-loop-swarm.sh`, invoke worktree reconciliation:
     ```bash
     step "Reconciling worktree pool and sweeping abandoned worktrees..."
     "$LIB_DIR/../scripts/worktree-sweep.sh" "$PWD" --apply --force --swarm-only
     ```

### B. Unmerged Abandoned Branch Policy (proposed Option A)
- When an abandoned seat worktree contains unmerged commits ahead of the base ref:
  - **Archive & Clean Slate**: Rename the stale branch to `salvage/${PROJECT_SLUG}/<seat>-<timestamp>` before removing the worktree.
  - Commits remain 100% preserved in the repository's git history under the salvage namespace.
  - `worktree_provision` is unblocked to provision a clean, isolated `swarm/${PROJECT_SLUG}/<seat>` from `main` with zero cross-task pollution.

### C. Self-Healing Seat Seating (`herdr-loop-swarm.sh` & `lib/lifecycle.sh`)
1. **Agent Liveness & Hung Detection**:
   - Treat an absent registration as inconclusive until a successful query and
     independent pane or process evidence establish that the agent has exited.
     Failed queries and surviving unregistered processes require operator review.
   - Agent is considered hung in launch if `herdr agent get "$seat_name"` reports `launch_pending == true` and the process has ceased activity.
2. **Pane Recycling Protocol**:
   - If an agent is dead or hung:
     - For **non-anchor panes**: Close the stale pane via `herdr pane close <pane_id>` and re-split cleanly at `$seat_cwd`. This guarantees that the pane starts in the exact target working directory with a fresh environment.
     - For **anchor panes** (herd / ops): Release any stale agent registration and issue `cd "$seat_cwd" && clear` via keys before starting.
   - Re-attempt provider launch across the fallback chain (`providers_healthy_chain`) up to 2 attempts before raising fatal error.
3. **Variable Scoping Guarantee (Plan 001 Parity)**:
   - Ensure loop variables (`seat_cwd`, `wt_branch`, `seat_pane`, `wt`) in `herdr-loop-swarm.sh` and `lib/lifecycle.sh` are explicitly initialized with empty defaults at the top of every iteration to prevent seat worktree cross-talk.

### D. Directory & Workspace Hygiene
1. **Transient Artifact Clearance**:
   - Startup cleans dead lock directories (`provision.lock`, `arbiter.lock`) where holder PID is dead (`kill -0` fails).
   - Clear stale startup flags: `.herdr-swarm/seat-only`, `.herdr-swarm/intake-hold`, and empty `.herdr-swarm/gate-tmp/`.
2. **Audit Preservation**:
   - Strictly preserve all historical logs: `gate-logs/`, `session-verdicts.jsonl`, `integration.jsonl`, `traces/`, and `salvage/`.
3. **Advancement Repository Hygiene**:
   - Prune empty directory [asymmetric-chaos-agents](file:///Users/hinchk/agent-army-advancement/asymmetric-chaos-agents).
   - Align documentation across `agent-army-advancement` to remove active chaos testing and adversarial fuzzing references.

### E. Documentation Updates
1. `docs/user-guide.md`:
   - Add "Startup Self-Healing & Worktree Management" section explaining the automatic pre-flight sweep.
   - Detail how seat failures are recovered and where salvaged work is stored (`.herdr-swarm/salvage/`).
2. `CLAUDE.md`:
   - Document `scripts/worktree-sweep.sh` in the standard command reference.

---

## 5. Summary of Proposed Decisions

- **Approach**: Approach A (Automatic Pre-Flight Auto-Reconcile & Self-Healing Boot).
- **Abandoned Branch Policy**: Option A (Archive to `salvage/${PROJECT_SLUG}/<seat>-<timestamp>` and provision fresh branch).
- **Scoping**: Restrict pre-flight cleanup strictly to `.herdr-swarm/worktrees/*` and `swarm/${PROJECT_SLUG}/*`.
- **Liveness**: Validate `seats.json` against `herdr agent list` / `herdr pane list` rather than trusting on-disk state.
- **Pane Recycling**: Close and re-split non-anchor seat panes so each seat starts with a pristine shell environment and guaranteed `$PWD`.
- **Transient Cleanup**: Clear stale lock files and pause markers while preserving historical audit logs.
