# Stampede Current-State Retrospective & Overlap Analysis vs. `stablyai/orca`

**Date:** 2026-12-04 · **Scope:** (1) primary-source retrospective on Stampede at HEAD `32db5bf` (`VERSION` `0.6.1` + `[Unreleased]` PRs #185–#193), and (2) feature and architecture overlap analysis against [stablyai/orca](https://github.com/stablyai/orca) at commit `07526b26` (`v1.4.214`) · **Status:** research report only; changes no product code.

**Companion to:**
- [2026-11-07 prior-art survey](2026-11-07-agent-orchestration-prior-art.md)
- [2026-11-12 Marshal & Archon comparison](../audits/2026-11-12-marshal-archon-comparison.md)
- [2026-12-03 AutoSwarm & orchestration advancement](2026-12-03-autoswarm-and-orchestration-advancement.md)
- [2026-12-03 OpenRig, AutoSwarm & Stampede comparison](2026-12-03-openrig-autoswarm-stampede-comparison.md)

---

## Executive Verdict

1. **Stampede's state as of 2026-12-04 (`32db5bf`):** Since `v0.6.1` (`a05e282`), Stampede shipped 9 PRs (#185–#193) focused almost exclusively on **verification hermeticity, ticket eligibility, and startup self-healing** (`ELIG-1`, `UNDETERMINED` integration gates, Claude readiness wait, `GATE-HERM-2`, `CI-PARITY-1`, `SWEEP-1`, `SEAT-1`). The test suite grew to **35 green Bash suites** (`tests/test_*.sh`), backed by 20 ADRs and 11 CLI subcommands. Its mechanical safety boundary is stronger than at any prior checkpoint, while the **packaging, per-seat cost accounting, `blocked_by:` integration-release semantics, and AGY-decoupling** gaps identified in November–December prior-art audits remain open.
2. **Overlap with `stablyai/orca` (`07526b26`):** **Yes — substantial overlap at the *workspace isolation and multi-agent coordination* layer, and near-zero overlap at the *independent verification and combined-tree integration* layer.** Orca is a massive, cross-platform Electron/TypeScript "agent IDE" (★155,887, 10,007 forks, MIT) with a headless remote daemon (`orcad`), mobile apps, 30+ CLI agents + ACP, Slack/Linear/GitHub/Google bots, inline diff annotation, and a SQLite-backed orchestration layer (Runs, Task DAGs, Dispatches, push-wake Mailboxes, Decision Gates). However, Orca's orchestration engine explicitly **trusts worker self-reports (`worker_done --outcome succeeded`)**, runs **no harness-owned `TEST_CMD` suite gate or adversarial review loop**, enforces **no static file-ownership leases**, and delegates merging to **hosted forge PRs (`gh pr merge --match-head-commit` / GitHub merge queue)** rather than a local combined-tree integration ref.
3. **Strategic conclusion:** Orca does **not** invalidate Stampede's core thesis. On the contrary, Orca's design confirms that the dominant "agent IDE + bot fleet" category optimizes for *ergonomics, provider breadth, remote/mobile reach, and human-in-the-loop PR workflows*, leaving **fail-closed, harness-executed, combined-tree verification before promotion** unoccupied.

---

## Part 1: Stampede Current-State Retrospective (2026-12-04, HEAD `32db5bf`)

### 1.1 What Has Shipped Since `v0.6.1` (`a05e282`)

Nine pull requests landed on `main` between `a05e282` (2026-11-08) and `32db5bf` (2026-12-04), systematically closing correctness and operational reliability defects:

| PR / Commit | Ticket / Area | What Shipped (Primary Source) |
| --- | --- | --- |
| `f7284d0` (PR #188) | **ELIG-1** (ADR 0020 slice 1) | Introduced `lib/tickets.py` as the single authority for frontmatter ticket parsing, eligibility (`record`/`eligible`/`claims`), status categories (`intake`/`claimed`/`parked`/`terminal`), assignee gating (`human` never dispatchable), and integration-ledger-aware `owns:` claims; migrated `lib/partition.sh` and `lib/cli/stampede-headless.sh`; added `tests/test_tickets.sh`. |
| `87f3e14` (PR #185) | Arbiter gate hygiene | `lib/arbiter.sh` now records inconclusive integration gates (timeouts, missing executables, harness faults) as `UNDETERMINED`, leaving the item `queued` and the integration ref untouched; only real test assertion failures record `integration_red`. |
| `14ff0f3` (PR #186) | Claude seat readiness | `lib/lifecycle.sh` routes Claude Code seats through `herdr agent wait` (`interactive-ready`) instead of `pane wait-output`, avoiding false timeouts when Claude's TUI redraws onto an alternate screen. |
| `39f8871` (PR #187) | Docs hygiene | Fixed dead `lib-guide.md` link in `CLAUDE.md`. |
| `680ed94` (PR #189) | **GATE-HERM-2** (#164) | Replaced `env -u` denylisting with strict allowlist execution in `gate_exec` (`PATH`, `HOME`, `CI=true`, `TMPDIR`, plus profile `TOOLCHAIN_VARS`); added `lib/gate_timeout.py` as a process-group-killing `timeout(1)` fallback on hosts without coreutils; unified worker and arbiter gate profile loading. |
| `31f6e24` (PR #190) | Research & startup design | Landed 2026-12-03 AutoSwarm/OpenRig comparisons, approved startup resilience design, and cut `SWEEP-1`, `SEAT-1`, `HYG-1`, and `DOC-1`. |
| `2cc32aa` (PR #192) | **CI-PARITY-1** (audit D25) | Fixed `scripts/ci-local.sh --gnu-sim` to build a toolchain-complete Ubuntu image matching CI's pinned `shellcheck` version (`SC_VERSION`) instead of running in bare `ubuntu:24.04`. |
| `28eb992` / `747d469` (PR #191) | **SWEEP-1** | Wired `scripts/worktree-sweep.sh --apply --force --swarm-only --slug <slug>` into `stampede up` pre-seating. Scoped strictly to `.herdr-swarm/worktrees/` on `swarm/<slug>/*`; prunes only on positive death evidence (dead PID, absent pane, or merged branch); auto-commits abandoned dirty worktrees to `salvage/<slug>/<seat>-<ts>` with `AUDIT.txt`. |
| `3e0f262` (PR #193) | **SEAT-1** | Self-healing seat seating in `herdr-loop-swarm.sh` and `lib/layout_engine.sh`: `launch_pending` gets a grace window (`SEAT_LAUNCH_PENDING_GRACE_MS`, default 30s) before pane recycle; all four abort sites retry (launch recycle ×2, health re-ask ×2, worktree re-sweep once); fatal failure tears down only panes created by this boot (preserving pre-existing seats); failed `herdr agent list` fails closed. |

### 1.2 Current Architecture & Footprint

- **Runtime & floor:** Pure Bash (macOS `/bin/bash` 3.2 floor) + stdlib Python (`tomllib`-capable via `lib/pyenv.sh`), zero build step, zero external package manifest (`CLAUDE.md:7-10`).
- **Module inventory:** 22 modules in `lib/` (`arbiter.sh`, `attention.py`, `briefs.sh`, `common.sh`, `config.sh`, `gate_timeout.py`, `gh_sync.sh`, `headless.sh`, `layout_engine.sh`, `lifecycle.sh`, `partition.sh`, `preflight.sh`, `profile.sh`, `providers.sh`, `pyenv.sh`, `quota.sh`, `roles.py`, `setup.py`, `standby.sh`, `telemetry.py`, `tickets.py`, `worktree.sh`), 11 CLI subcommands in `lib/cli/` (`arbiter`, `attention`, `autopilot`, `doctor`, `headless`, `init`, `quota`, `setup`, `status`, `version`, `worktree`), and 3 operational scripts in `scripts/` (`ci-local.sh`, `repo-state.sh`, `worktree-sweep.sh`).
- **Verification & governance:** **35 Bash test suites** (`tests/test_*.sh`), `make check` (ShellCheck 0-warning bar + `bash -n` + `py_compile` + all 35 suites), and **20 ADRs** (`docs/adr/0001`–`0020`).
- **Execution modes:** Interactive Herdr multiplexer fleet (`stampede up`, quad-pane tab cap, bounded AGY looper + isolated worktree seats) plus additive unattended batch drain (`stampede headless`, direct subprocesses, reviewer loop off, dead-letter + non-zero CI exit codes).

### 1.3 Prior Comparison Recommendations: Adopted vs. Still Open

Cross-checking the recommendations from the 2026-11-07 prior-art survey, 2026-11-12 Marshal/Archon audit, and 2026-12-03 OpenRig/AutoSwarm reports against HEAD `32db5bf`:

| Recommendation & Source | Status at `32db5bf` | Evidence |
| --- | --- | --- |
| Startup worktree reconciliation & non-destructive salvage (OpenRig / startup spec) | **Shipped** | `SWEEP-1` (`28eb992`), `scripts/worktree-sweep.sh --swarm-only` |
| Bounded self-healing seat launch & fail-closed query handling (OpenRig P1 / OTP intensity) | **Shipped (launch path)** | `SEAT-1` (`3e0f262`); runtime mid-session recovery & native session resume remain open |
| Allowlisted hermetic gate execution & coreutils-free timeout | **Shipped** | `GATE-HERM-2` (`680ed94`), `lib/gate_timeout.py` |
| Inconclusive gate vs. real test failure separation | **Shipped** | `87f3e14` (`UNDETERMINED` keeps queue entry & ref untouched) |
| Unified ticket eligibility authority (ADR 0020) | **Shipped (slice 1)** | `ELIG-1` (`f7284d0`, `lib/tickets.py`) |
| **P0: Release `blocked_by:` on integration evidence (not `terminal` status) + cycle check** (AutoSwarm Eq. 4 / OpenRig) | **Open** | `lib/tickets.py:182-190` (`_open_blockers`) still releases whenever `blocker["category"] == "terminal"`, even though `_is_claim` (`lib/tickets.py:212-220`) holds `owns:` until `integration.jsonl` records integration. No cycle check exists. |
| **P0: Per-seat usage & cost ledger with provenance** (Marshal / AutoSwarm / OpenRig) | **Open** | Only looper usage is logged (`.herdr-swarm/looper-usage.jsonl`); worker seats remain unmeasured. |
| **P0: One-command install (Homebrew tap) & `doctor --probe`** (Gas Town / AutoSwarm) | **Open** | Still clone + `bin/stampede setup`; `stampede doctor` checks binaries/preflight, not live authenticated reply/resume. |
| **P0: Drop hard AGY requirement for bounded looper** (AutoSwarm / README) | **Open** | `README.md:12` still states: "AGY is required for the looper in this release." |
| **P1: Structured non-PTY transport (ACP)** (AutoSwarm / OpenHands / Gas Town) | **Open** | Brief delivery still uses PTY nonce pointers (`lib/briefs.sh`) or subprocess CLI flags (`lib/headless.sh`). |
| **P1: Verifier-panel review demotion** (Archon) | **Open** | Reviewer loop remains single-reviewer PASS/BLOCK, max 2 rounds. |
| **P1: Adapter/CLI version drift check** (Marshal `drift`) | **Open** | `lib/preflight.sh` checks binary presence, not version drift against verified baselines. |
| **P1: Executable benchmark harness vs. single-agent baseline** (AutoSwarm / OpenHands) | **Open** | Only `docs/findings/2026-11-06-swarm-evaluation-methods.md` exists; no runnable harness. |

### 1.4 Current Strengths, Debts, and Open Housekeeping

- **Strengths:** Unmatched local integration safety (fail-closed profile, allowlisted/bounded `TEST_CMD` on exact SHAs, adversarial reviewer loop, CAS combined-tree Arbiter, sovereign human promote, auto-commit salvage on abandoned worktrees), disciplined ADR/receipt culture, and clean 35-suite hermetic test coverage.
- **Immediate debts & open items:**
  1. **Remaining startup-resilience tickets:** `maps/tickets/hyg-1-startup-hygiene.md` and `maps/tickets/doc-1-startup-self-healing-user-docs.md` remain open (`seat-1-self-healing-seating.md` landed in `3e0f262` but its ticket frontmatter status is still open and `CHANGELOG.md` `[Unreleased]` does not yet include `SEAT-1`).
  2. **Checkpoint & version drift:** `STATE.md` was last updated `2026-11-09` (`78b8b06`), missing 9 PRs; `VERSION` remains `0.6.1` while `CHANGELOG.md` `[Unreleased]` has accumulated four major feature/fix blocks (`SWEEP-1`, `GATE-HERM-2`, `CI-PARITY-1`, plus `ELIG-1`/`SEAT-1`).
  3. **Known `SEAT-1` test gap:** Commit `3e0f262` explicitly records that health re-asks are implemented but untested (because the current probe only goes unhealthy when the binary is absent from `PATH`), and notes an anchor registration-release limitation.
  4. **Eligibility/ownership split:** `lib/tickets.py` still disagrees between `_is_claim` (integration-aware) and `_open_blockers` (terminal-status-only).

---

## Part 2: Primary-Source Analysis of `stablyai/orca` (HEAD `07526b26`)

**GitHub API Snapshot (2026-12-04):** [stablyai/orca](https://github.com/stablyai/orca) · `v1.4.214` (`package.json:3`) · ★155,887 · 10,007 forks · MIT License · TypeScript · Created `2026-03-17` · Pushed `2026-12-04T14:58:24Z` · Pinned commit `07526b26`.

### 2.1 Product Category & Architecture

Orca describes itself as **"Bots inside your agent IDE"** (`README.md:18`) and **"Next-gen IDE for parallel agentic development"** (`package.json:4`). It is a large, daily-shipping multi-platform application:

- **Clients & runtimes:** Electron desktop app (macOS, Windows, Linux — `electron.vite.config.ts`), web UI (`vite.web.config.ts`), headless remote daemon (`orcad` — `package.json:87-91`, `src/main/orcad/`), mobile companion apps (iOS App Store + Android Play/APK — `mobile/`), SSH/WSL/cloud-VM ephemeral workspaces (`src/main/ssh/`, `src/main/wsl/`, `src/main/ephemeral-vm/`), and an automation CLI (`orca` — `src/cli/`).
- **Native layer:** 20+ Rust/native modules under `native/` (terminal host `orca-terminal-host`, sidecar `orca-sidecar`, file locks, computer-use, keychain, process footprint, socket ownership).
- **Agent transport:** Works with 30+ CLI agents (`README.md:233-273` — Claude Code, Codex, Grok, Cursor, Copilot, OpenCode, Antigravity, Pi, Goose, Devin, etc.), plus a first-class **ACP** stack (`src/main/acp/`) and **Chat-or-Terminal** switching ("move a conversation between the two without losing context", `README.md:52`).
- **Persistence:** SQLite in WAL mode (`src/main/sqlite/sync-database.ts`, `src/main/runtime/orchestration/db/orchestration-db.ts:80-90`) for orchestration Runs/Tasks/Dispatches/Mailboxes, bots, and usage caches, plus atomic JSON snapshot persistence for workspace/window state (`src/main/persistence/atomic-snapshot-writer.ts`).

### 2.2 Multi-Agent Orchestration Engine

Orca ships a substantial, experimental orchestration subsystem (`src/cli/orchestration/`, `src/main/runtime/orchestration/`, `docs/site/content/docs/cli/orchestration.mdx`, `skill-guides/orchestration.md`):

- **Core primitives:** **Run** (durable namespace + coordinator inbox), **Task** (spec, JSON `deps`, statuses `pending | ready | dispatched | completed | failed | blocked`), **Dispatch** (one execution attempt on a terminal/chat), **Message** (typed inbox mail: `status`, `dispatch`, `worker_done`, `escalation`, `question`, `heartbeat`, `handoff`, `decision_gate`), and **Decision Gate** (`gate-create` / `gate-resolve`, blocking a task until a single immutable resolution is recorded; conflicting re-resolutions fail with `answer_conflict` — `orchestration.mdx:167-180`, `src/cli/orchestration/gates/gate-handlers.ts`).
- **Push-wake coordination (no polling):** Coordinators start workers (`orca orchestration worker-start`) and end their turn; Orca **wakes the coordinator** when mail arrives (`skill-guides/orchestration.md:58-62, 111-112`). Group addressing (`@all`, `@idle`, `@codex`, `@worktree:<id>`) and federated remote workers (`--on <server>`) route through the same mailbox contract.
- **Liveness & teardown rigor:** Orca explicitly distinguishes **Settled** (task/dispatch outcome recorded), **Ended** (session dormant/reopenable), and **Destroyed** (proven process exit) (`orchestration.mdx:201-207`). Its safety rule matches Stampede's fail-closed ethos: *"Silence, a timeout, or `unverifiable` liveness alone never proves exit or authorizes autonomous recovery"* (`skill-guides/orchestration.md:176-179`). `worker-stop` and `worker-release` fail with `stop_unknown` / `release_unknown` rather than guessing.
- **Epistemic boundary — worker self-certification (the critical divergence from Stampede):**
  - Workers self-report completion via `orca orchestration send --type worker_done --outcome succeeded|failed --body "..."` (`orchestration.mdx:62-72`).
  - `Coordinator.tick()` (`src/main/runtime/orchestration/coordinator/coordinator.ts:163-204`) processes messages, escalations, decision gates, and dispatches ready tasks — it runs **no `TEST_CMD` suite gate**, **no adversarial reviewer loop**, and **no local integration merge**.
  - Crucially, Orca's orchestration guide instructs: *"A failing command or check the worker runs is a result to report (succeeded), not a failed Task, unless it keeps the worker from finishing. A Task that succeeds unblocks its dependents even when its report lists problems"* (`skill-guides/orchestration.md:153-157`) and *"Summarize the worker's evidence; rerun checks only for a gap or contradiction"* (`skill-guides/orchestration.md:171-172`).

### 2.3 Git, Worktrees, Review & Merge

- **Worktree isolation:** Parallel Git worktrees (`--worktree new-child` / `new-top-level`) plus non-Git folder workspaces (`src/main/git/worktrees/`, `AGENTS.md:53-54`). Lightweight free-text status checkpoints (`orca worktree set --comment ... --workspace-status todo|in-progress|in-review|completed`) keep humans informed without chat (`docs/site/content/docs/cli/worktree-checkpoints.mdx`). No static `owns:` path-partitioning or file-lease enforcement exists in `src/main/runtime/orchestration/coordinator/`.
- **Human-in-the-loop diff review:** **Annotate AI Diff** (`docs/site/content/docs/review/annotate-ai-diff.mdx`) lets a human pin line-anchored comments on changed hunks and send them as a single coherent revision batch to any agent in the worktree.
- **Commit, Push & Hosted PR Merge:** Source Control supports AI-generated commits/PRs, `--force-with-lease` as an explicit separate action, and **Fix with AI** on pre-commit hook failures (`docs/site/content/docs/review/commit-push.mdx`). PR merging (`src/main/github/client/merge/merge-pr.ts:20-106`) fences merges to the reviewed commit via `expectedHeadSha` (`gh pr merge --match-head-commit`), handles stacked PRs, and delegates to GitHub's merge queue when `mergeMetadata.mergeQueueRequired === true`. There is no local combined-tree staging ref or harness-run integration re-test.

### 2.4 Bots, Automations & Usage Accounting

- **Orca Bots:** Always-on bots triggered from Slack, Linear, GitHub, Google Workspace (Gmail/Calendar/Drive/Docs/Sheets), Composio, cron schedules, and webhooks (`skill-guides/orca-cli/references/bots.md`). Bot persona and memory are plain Markdown files (`SOUL.md`, `MEMORY.md`). Policy line: *"Approve, request changes or merge only when your owner asks"* (`bots.md:61`).
- **Usage, Rate Limits & Cost Attribution:** Orca polls live plan limits and reset windows across Claude Code, Codex, **Antigravity (`agy -p /usage`)**, OpenCode Go, Kimi, MiniMax, Grok, Cursor, and GLM (`docs/site/content/docs/agents/usage-tracking.mdx:5-7`). It attributes usage events to specific repos and worktrees (`src/main/usage/worktree-attribution/usage-event-attribution.ts:26-46`), shows explicit missing-data states (`Usage unavailable`, `not signed in`), and labels local price-table estimates transparently as **`• inferred pricing`** (`usage-tracking.mdx:49-57`).

---

## Part 3: Feature Overlap & Divergence Analysis (Stampede vs. Orca)

### 3.1 Where They Overlap vs. Where They Diverge

| Layer | Overlap? | Concrete Breakdown |
| --- | --- | --- |
| **Worktree isolation & multi-provider CLI seating** | **High** | Both isolate parallel agents in per-worker Git worktrees and orchestrate heterogeneous CLIs (Claude Code, Codex, OpenCode, Antigravity/AGY, Pi, etc.) using the user's own subscriptions. |
| **Coordinator-worker tasking & blocked-question UX** | **High** | Both model coordinator-driven task graphs with dependencies, explicit blocked/question semantics (`ask` / Decision Gates in Orca; `blocked` / human-only grillings in Stampede), and fail-closed liveness/teardown (`stop_unknown` / `release_unknown` in Orca; `SWEEP-1` positive-death-evidence + `SEAT-1` in Stampede). |
| **Independent test verification & agent-claim distrust** | **None (Stampede-only)** | Stampede's supervisor independently executes allowlisted, timeout-bounded `TEST_CMD` on the worker's exact commit SHA and refuses synthetic/unrunnable profiles (`ADR 0001`, `GATE-HERM-2`). Orca trusts `worker_done --outcome succeeded` and tells coordinators to rerun checks only for a gap or contradiction. |
| **Adversarial review before integration** | **Divergent** | Stampede runs an autonomous adversarial Reviewer Loop (`PASS`/`BLOCK`, max 2 rounds) before a commit can even enter the integration queue. Orca provides rich *human* inline diff annotation (`Annotate AI Diff`) and lets a user manually ask another agent to review, with no mandatory pre-merge review gate. |
| **Serialized integration & combined-tree re-test** | **None (Stampede-only)** | Stampede's `lib/arbiter.sh` merges gated SHAs onto `swarm/<slug>/integration` in a detached worktree, re-executes `TEST_CMD` on the *combined* tree, advances via CAS `update-ref`, and holds `owns:` path leases until integration. Orca has no local integration branch or combined-tree gate; it relies on per-worktree PRs and GitHub's merge queue. |
| **IDE, GUI, remote/mobile, Bots & ecosystem** | **None (Orca-only)** | Orca's desktop/web/mobile IDE, `orcad` remote federation, Chat↔Terminal handoff, ACP stack, Slack/Linear/GitHub/Google Bots, Design Mode, Mobile Emulator, Computer Use, and plugin catalog are a completely different product category from Stampede's lean Bash/Herdr CLI harness. |

### 3.2 Side-by-Side Mechanism Coverage

Matching the rubric of [docs/audits/2026-11-12-marshal-archon-comparison.md](../audits/2026-11-12-marshal-archon-comparison.md):

| Mechanism | **Stampede** (`32db5bf`) | **`stablyai/orca`** (`07526b26`, v1.4.214) |
| --- | --- | --- |
| Worktree isolation per worker | ✅ per seat (`lib/worktree.sh`, ADR 0006, `SWEEP-1` salvage) | ✅ per worker/task (`new-child` / `new-top-level`, plus folder workspaces) |
| Parallel fleet geometry | disjoint targets (`owns:` + integration-bound leases, `lib/partition.sh`) | flexible coordinator DAGs (`--deps`, max-concurrent slots); no file-ownership leases |
| Tests re-executed by harness on exact commit | ✅ fail-closed allowlisted Suite Gate (`gate_exec`, `GATE-HERM-2`, `loop-bot-herd.sh`) | — (workers run tests themselves; coordinator trusts `worker_done` unless suspicious) |
| Adversarial review before integration | ✅ autonomous reviewer loop (`PASS`/`BLOCK`, max 2 rounds, `reviews.json`) | ⚠️ human inline diff annotation (`Annotate AI Diff`) or ad-hoc agent review; no mandatory gate |
| Serialized integration queue | ✅ CAS `update-ref` onto `swarm/<slug>/integration` (`lib/arbiter.sh`) | ⚠️ delegates to GitHub merge queue / `gh pr merge --match-head-commit` (no local queue) |
| **Combined-tree** re-test before promote | ✅ `arbiter drain` in detached worktree (`UNDETERMINED` vs `integration_red`) | — (relies on forge CI / GitHub merge queue) |
| Human promotion gate | ✅ sovereign-human `promote --confirm` or non-agent TTL grant (`GRANT-1`) | ✅ human-initiated PR merge / bot rule "merge only when owner asks"; coordinator permission-approve opt-in |
| Blocked / attention semantics | ✅ `blocked` pauses ticket; grillings human-only; `quiet`/`medium`/`loud` | ✅ `ask` / Decision Gates (`gate-create`/`gate-resolve`, `answer_conflict`); mobile push "Needs you" |
| Usage / cost accounting | ⚠️ looper-only (`.herdr-swarm/looper-usage.jsonl`) | ✅ 9+ providers incl. `agy -p /usage`, multi-account, worktree attribution, `• inferred pricing` |
| Agent-claim distrust | ✅ exact-SHA verdict + independent Suite Gate + drift check | — (`worker_done --outcome succeeded` settles Task even when worker reports failing checks) |
| Dispatch surfaces / UI | Herdr terminal panes + `stampede headless` CI batch CLI | Electron desktop (macOS/Win/Linux), Web, iOS/Android mobile, CLI, Slack/Linear/GitHub/Google Bots |
| Persistence | on-disk `.herdr-swarm/` JSON/JSONL ledgers + Git refs | SQLite (WAL mode) for orchestration/bots/usage + atomic JSON workspace snapshots |
| Language / stack | Bash 3.2 + stdlib Python (`tomllib`), 0 build step | TypeScript (Electron/Node/Bun/React) + 20+ Rust/native modules |

`✅` shipped and core · `⚠️` partial/adjacent · `—` absent.

### 3.3 Does Stampede's Core Thesis Still Hold?

**Yes — unambiguously.** Even at ★155k stars and `v1.4.214`, Orca validates rather than obsoletes Stampede's niche:
- Orca is a **multi-agent IDE and bot platform** whose orchestration layer is intentionally *permissive on verification* (trusting worker `worker_done` claims and pushing integration safety out to GitHub PRs and human diff review).
- Stampede is a **policy-first, fail-closed verification and integration harness** for repositories where you want local, mechanical proof that concurrent agent commits pass an allowlisted test suite *both individually and combined* before a human promotes `main` — runnable over a terminal multiplexer or headlessly in CI with zero Electron/cloud footprint.
- In fact, the two are **architecturally complementary**: someone could run Stampede's `lib/arbiter.sh` / `lib/tickets.py` / `gate_exec` verification discipline *underneath* an Orca-style workspace manager, whereas adopting Orca alone would give up Stampede's core guarantees (Suite Gate, `owns:` leases, combined-tree CAS Arbiter, and `UNDETERMINED` fail-closed gating).

### 3.4 Cheapest, Highest-Leverage Borrows from Orca (Ranked)

1. **Worktree-attributed usage & `agy -p /usage` polling with honest provenance labels** *(directly unblocks Stampede P0 usage ledger)*
   - *Orca pattern:* `docs/site/content/docs/agents/usage-tracking.mdx` reads Antigravity limits via `agy -p /usage`, reads Claude Code's status-line / OAuth usage, attributes events by `cwd → worktree` (`src/main/usage/worktree-attribution/usage-event-attribution.ts`), and distinguishes live readings from `• inferred pricing` and `Usage unavailable`.
   - *Stampede fit:* Cheap to add a `lib/quota.sh` / `lib/telemetry.py` collector that polls `agy -p /usage` (already installed for the looper!) and attributes per-seat usage by worktree path in `.herdr-swarm/`, preserving Stampede's "absence is `unknown`, never zero" invariant.
2. **Push-wake / non-polling completion signaling** *(retires polling latency & token burn)*
   - *Orca pattern:* Coordinators start workers and end their turn; Orca's runtime wakes them when `worker_done` or `question` mail lands (`skill-guides/orchestration.md:58-62`).
   - *Stampede fit:* Pairs directly with the 2026-11-07 A2A/OTP recommendation — a local wake-on-verdict / wake-on-blocked hook in Herdr or `loop-bot-herd.sh` eliminates idle looper poll turns.
3. **Explicit `Settled` vs. `Ended` vs. `Destroyed` teardown contract** *(hardens `SWEEP-1` & `SEAT-1`)*
   - *Orca pattern:* Distinguishes task settlement from proven process destruction, returning `stop_unknown` / `release_unknown` when liveness cannot be proven (`orchestration.mdx:201-207`).
   - *Stampede fit:* Codify this three-state contract in `CONTEXT.md` and `lib/lifecycle.sh` / `scripts/worktree-sweep.sh` so ambiguous pane/process probes always surface as named indeterminate states rather than implicit retries.
4. **Head-SHA-fenced PR promotion (`--match-head-commit`)** *(tiny, high-value safety hardening)*
   - *Orca pattern:* `src/main/github/client/merge/merge-pr.ts:20,99-101` passes `--match-head-commit <expectedHeadSha>` to `gh pr merge` so a moved remote branch fails closed.
   - *Stampede fit:* When `stampede arbiter promote --pr` (or a future PR merge helper) operates against GitHub, pinning the gated integration SHA closes TOCTOU drift on the remote PR head in ~5 lines of Bash.
5. **Lightweight worktree status checkpoints (`comment` / phase)** *(low-cost operator UX)*
   - *Orca pattern:* `orca worktree set --comment "..." --workspace-status in-progress` (`worktree-checkpoints.mdx`) gives operators a one-line status snapshot per worktree without reading scrollback.
   - *Stampede fit:* An optional `checkpoint` field per seat in `.herdr-swarm/seats.json` (rendered in `stampede status --rich`) gives human operators instant visibility across concurrent seats.

### 3.5 What Stampede Should Explicitly NOT Copy from Orca

- **Trusting `worker_done --outcome succeeded` as verification** or unblocking DAG dependents when a worker reports failing checks (`skill-guides/orchestration.md:153-157`). This directly contradicts ADR 0001 and Stampede's core reason to exist.
- **Building an Electron IDE, mobile app, or Slack/Google bot platform.** Stampede's value is a zero-build, inspectable Bash/Python verification harness; replicating Orca's UI surface would abandon its comparative advantage.
- **Unpartitioned concurrent edits without `owns:` leases.** Orca relies on coordinator judgment to avoid file collisions; Stampede's mechanical `owns:` check + integration-bound leases remain strictly stronger.

---

## Method Notes and Limits

- **Stampede evidence:** Read directly from the local repository at HEAD `32db5bf` (`VERSION`, `CHANGELOG.md`, `CLAUDE.md`, `CONTEXT.md`, `README.md`, `STATE.md`, `lib/tickets.py`, `git log a05e282..HEAD`, `tests/`, `lib/`, `scripts/`, `docs/adr/`, `docs/audits/2026-11-12-marshal-archon-comparison.md`, and `docs/findings/`). No test suites were executed during this research pass.
- **Orca evidence:** Inspected via a shallow clone (`git clone --depth 1 https://github.com/stablyai/orca /tmp/orca-research`) pinned at commit `07526b26` (`package.json` `v1.4.214`) and `gh repo view stablyai/orca` API metadata on 2026-12-04. `/tmp/orca-research` was deleted immediately after inspection.
- **Inspection-only limit:** Orca was read at source and documentation level, never built or executed. Because Orca ships daily (`README.md:229`) and contains >40,000 tracked files, claims of absence (e.g. no harness-run `TEST_CMD` gate or file-ownership lease in `src/main/runtime/orchestration/`) apply specifically to the inspected orchestration coordinator, CLI handlers, Git/GitHub merge modules, and first-party skill/site documentation at `07526b26` — not to arbitrary user scripts or custom bot prompts.
- **Point-in-time metrics:** Star (`155,887`) and fork (`10,007`) counts are GitHub API snapshots from `2026-12-04`.
