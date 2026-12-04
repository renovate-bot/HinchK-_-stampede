# AutoSwarm, its paper, and what Stampede should build next

Date: 2026-12-03. Research question: **How does Stampede compare to AutoSwarm ([HKUDS/AutoSwarm](https://github.com/HKUDS/AutoSwarm)) and the work in arXiv [2610.33048](https://arxiv.org/abs/2610.33048), plus a few current orchestration tools not already covered, and what should Stampede build to become a fully fleshed-out, professional tool?**

This note extends [2026-11-07-agent-orchestration-prior-art.md](2026-11-07-agent-orchestration-prior-art.md) and [the 2026-11-12 Marshal & Archon audit](../audits/2026-11-12-marshal-archon-comparison.md). It does not re-cover any system named there. Primary sources only. External code was read at pinned commits and never executed:

- AutoSwarm at [`64e7aef`](https://github.com/HKUDS/AutoSwarm/tree/64e7aef6adfc98b39331e48301117ecdeece0d77), committed 2026-11-26.
- Gas Town at [`94cc822`](https://github.com/gastownhall/gastown/tree/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e), committed 2026-11-12.

Stampede claims cite HEAD `87f3e14`. Files that are dirty in the working tree (`herdr-loop-swarm.sh`, `lib/lifecycle.sh`, the 2026-11-07 note) are cited by name, never by line.

Link shorthand: `AS:` is `https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/`; `GT:` is `https://github.com/gastownhall/gastown/blob/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e/`.

## Summary

- **arXiv 2610.33048 *is* AutoSwarm's paper.** "AutoSwarm: Automating Agent Swarms" (Li, Li, Huang; HKU; cs.MA), submitted 2026-10-17 ([arXiv API record](https://export.arxiv.org/api/query?id_list=2610.33048)). There is no separate "paper's system" to compare. The system the paper describes is AutoSwarm **v1**.
- **The authors archived the published system three days after submitting the paper and rewrote it as something much smaller.**
  - The v1 archive is frozen at 2026-10-20 ([AS:autoswarm-v1.0.0/ARCHIVE.md](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/autoswarm-v1.0.0/ARCHIVE.md)). It is about 217k lines of Python, with `company_mode.py` alone at 20k lines and `store.py` at 32k.
  - HEAD is v2 (`2.0.0.dev0`), about 9.2k lines.
  - v2 explicitly drops the paper's mechanisms: "no automatic review" (architecture.md:54); "no companies, task cards, global task queue or extra scheduling state machine" (architecture.md:128). Coordination is now prompt guidance in a Skill file.
- **AutoSwarm v2 is a different product category from Stampede.** It is a cross-vendor *delegation and approval relay*: 13 agent CLIs over native protocols, ACP among them. It has no worktrees, no test gate, no merge, and no integration branch. Its strengths are breadth of providers, install UX and a desktop app. Integration safety is absent.
- **AutoSwarm v1's gate fails open.** The paper reports that removing supervisory review costs 12.82 points (§4.5). Yet the v1 gate is an LLM judge that returns `pass` whenever the judge is unavailable or emits malformed output ([AS:…/gate_harness.py:31-35, 329-332](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/autoswarm-v1.0.0/opc/layer2_organization/gate_harness.py#L329-L332)). Stampede's supervisor-run `TEST_CMD` gate and its `test_cmd_is_runnable` refusal (`lib/profile.sh:204-207`) are strictly stronger.
- **Correction to the 2026-11-07 note.** That note's "What nobody does yet: arbiter-gated integration for agent swarms" is **narrowed**. Gas Town's Refinery runs a real bors-style batch-then-bisect merge queue with executable gates ([GT:internal/refinery/batch.go:202-300](https://github.com/gastownhall/gastown/blob/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e/internal/refinery/batch.go#L202-L300)). Three things are still unoccupied:
  - fail-closed gating: Gas Town passes by default when no gate is configured (batch.go:375);
  - exact-SHA verdicts;
  - human-only promote: with `auto_push` enabled, Gas Town pushes merges to the default branch under a merge slot (engineer.go:695-712). Whether `auto_push` is on by default was not verified, and integration-branch targets also exist.
- **The paper's most transferable findings for Stampede:**
  - Gate dependents on *accepted* results, not on finished ones (Eq. 4).
  - Make acceptance criteria explicit per task unit (−4.27 points without them).
  - Independent parallel agents beat every chatty topology tested (70.09% vs 39–52%), which supports disjoint `owns:` partitioning.
- **Evidence quality is modest.**
  - RQ2–RQ4 are single runs on a non-coding planning benchmark (n=117).
  - RQ1 uses 20 tasks run twice.
  - No variance, cost or latency is reported, and there is no limitations section.
  - The repo ships no benchmark harness, so the results cannot be reproduced from it.
- **The gap to "professional tool" is packaging and economics, not safety.** Stampede's integration safety exceeds every system examined here. What it lacks:
  - a one-command install;
  - per-seat token and cost accounting (no compared tool has this either);
  - an executable benchmark against a single-agent baseline;
  - a structured, non-PTY agent transport (ACP);
  - removal of the hard AGY dependency.

## 1. AutoSwarm (HKUDS) — two systems under one name

**Maturity snapshot (GitHub API, 2026-12-03).**

- Activity and licensing: ★2,725, 452 forks, MIT, created 2026-07-01, last pushed 2026-11-29, 55 commits since 2026-11-01, 10 contributors, 35 open issues.
- Releases: only desktop app tags (`desk-v0.1.0`–`desk-v0.1.2`, Nov 6–26). [SECURITY.md](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/SECURITY.md) says it "does not yet publish versioned releases" and routes reports to `HKUDS/OpenOPC`, a stale project name.
- Tests: about 361 test functions in v2 and about 2,835 in the v1 archive.
- CI: v2 runs `scripts/check.py` on Linux, macOS and Windows with Python 3.10 and 3.12 ([AS:.github/workflows/ci.yml](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/.github/workflows/ci.yml)).
- Dependencies: v2's `pyproject.toml` declares `dependencies = []` and the stdlib only, installed with `uv tool install`.

### 1a. v2 (repo HEAD) — the shipped product

What it is, in its own words: "AutoSwarm turns one delegation into a native CLI invocation and sends its result back to the main conversation" ([AS:docs/architecture.md:3](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/docs/architecture.md)). A *host* agent (Claude Code, Codex, OpenCode, …) installs a Skill plus a CLI and delegates to *child* agents. The 13 supported children are Codex, Claude Code, OpenCode, Cursor, Copilot CLI, Muse, CodeBuddy, Hermes, Nanobot, DSH, Grok, Kimi and JiuwenSwarm.

**Architecture, verified in code.**

| Concern | What the code does | Source |
| --- | --- | --- |
| Transport | Native two-way protocols per product: Codex app-server JSON-RPC, Claude stream-JSON control protocol, OpenCode `serve` and SSE, and one stdio ACP client (protocol v1) for nine products | architecture.md:13, 76–92; [AS:src/autoswarm/acp.py:39,135,299](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/src/autoswarm/acp.py) |
| Task decomposition | **None in code.** The host LLM is told to "delegate clearly independent work to multiple children… Choose the split and concurrency" | [AS:src/autoswarm/assets/skill-template.md:32](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/src/autoswarm/assets/skill-template.md) |
| Agent selection | A prompt table of per-agent strengths (skill-template.md:12–26). `selection.py` only scopes native *model/effort* settings, for example isolating Cursor's config dir. It does not route between agents | [AS:src/autoswarm/selection.py](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/src/autoswarm/selection.py) |
| Isolation | **None in code.** No `git worktree`, branch or merge calls exist in `src/autoswarm/`. The Skill says "assign distinct deliverables and editing responsibilities" (skill-template.md:34), which is a convention, not enforcement | grep of `src/autoswarm/*.py` |
| Verification / gating | **None in code.** "The code has no automatic review, fixed retry count or preset context compaction" (architecture.md:54). The host is told to "verify artifacts before answering" (skill-template.md:34). `doctor --probe` only verifies that an agent replies and can resume | [AS:src/autoswarm/doctor.py](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/src/autoswarm/doctor.py) |
| Integration / merge | None | — |
| Concurrency and records | Each call gets its own directory with atomic temp-file plus fsync plus rename writes, and OS locks (flock, or Windows byte-range locks). Liveness comes from holding `runner.lock`, not heartbeats. Process identity uses PID plus creation time | architecture.md:122, 130–140 |
| Failure recovery | Deliberately conservative: "A failed automatic return never re-runs a child. A process that disappears abnormally is not re-run" (architecture.md:128). Failures are surfaced to the parent as `communication_issue` | architecture.md:164 |
| Human-in-loop | The approval broker relays native permission requests to the host as `approval_required`. `allow_always` is never relayed as a session grant. `delegate_to_parent` defaults to true, so the host LLM can approve on the user's behalf. The "source: user" field is "a convention… not an independent authentication of a human" | architecture.md:96–102 |
| Observability | Per-call `task.json`, `result.json` and delivery receipts (`pull`/`pending`/`submitted`/`delivered`). Process-event capture is off by default. Desk (Electron) reads each agent's native session history | architecture.md:120–126, 28 |
| Cost tracking | None. No token or cost fields exist in `src/autoswarm/` | grep |

**README claims not backed by v2 code:**

- "Shares context and memory across agents." Records "never copies native full histories" (architecture.md:18), and there is "no shared chat room, database or resident message server" (architecture.md:152). Sharing happens only through directed messages and attachment paths.
- "Selects the right agents." This is a prompt table read by the host LLM, not an algorithm.
- "Verifies and synthesizes results." This is a prompt instruction only.
- "Runs tasks in parallel." True as concurrent background calls (`run --background`, `wait --any`), with no conflict control.

**What v2 does well and Stampede lacks:**

- a zero-dependency Python package with `uv tool install`, `autoswarm setup --host <x>` and `doctor --probe`;
- native approval relay across 13 CLIs;
- ACP as one adapter for many products;
- a desktop app with installers;
- three-OS CI.

### 1b. v1 (archived; the system the paper evaluates)

v1 (`opc` package, `autoswarm-v1.0.0/`) contains the paper's machinery. I verified it against the paper:

- **Task-unit lifecycle.** `Phase` enum: `QUEUED/READY/READY_FOR_REWORK/WAITING_DEPENDENCIES → RUNNING/… → AWAITING_MANAGER_REVIEW/AWAITING_HUMAN → APPROVED/FAILED/CANCELLED` ([AS:…/opc/core/models.py:110-138](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/autoswarm-v1.0.0/opc/core/models.py#L110-L138)). This matches the paper's Ready / In progress / In review / Done (§3.2.1).
- **Dependency release (paper Eq. 4).**
  - Hard dependencies wait until the upstream phase is `APPROVED` ([AS:…/company_mode.py:4495-4555](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/autoswarm-v1.0.0/opc/layer2_organization/company_mode.py#L4495-L4555)), which matches Eq. 4.
  - Two code paths are looser than the paper describes. `soft` dependencies release while upstream is merely *in progress*. `info` dependencies never block.
  - A supervisor "settlement" can release a card over failed, cancelled or stuck dependencies (`settled_failure_dependency_ids`, work_item_transition.py:699). This is consistent with §A.1.4's supervisory revision.
- **Review gate.**
  - `GateHarness` is an LLM judge returning `pass | rework_same_work_item | escalate`, with one deterministic rule: a stagnation cap that escalates repeated reworks ([AS:…/gate_harness.py:1-35](https://github.com/HKUDS/AutoSwarm/blob/64e7aef6adfc98b39331e48301117ecdeece0d77/autoswarm-v1.0.0/opc/layer2_organization/gate_harness.py)).
  - **It fails open.** The module docstring says: "If the LLM is unavailable, evaluate() returns `pass`… the runtime is designed to trust agent self-reports." `_fallback_pass` fires on runner exceptions, non-JSON output, unknown actions and a missing judge (lines 272–332). The test suite asserts this behaviour (`tests/test_gate_harness.py` header, item 5).
  - The paper's −12.82-point "no supervisory review" ablation therefore measures a judge that can silently become a rubber stamp in production.
- **Isolation.**
  - Native subagents default to `worktree` isolation except in `explore`/`plan` profiles (runtime_v2/subagents.py:123).
  - `create_worktree` adds a *detached-HEAD* worktree in a temp directory. If git fails it falls back to `shutil.copytree` (worktree.py:17-63).
  - On completion the `finally` block calls `cleanup_worktree`, which runs `git worktree remove --force` (worktree.py:76-82; subagents.py:334).
  - I found no merge-back path in `runtime_v2`. Work in a subagent worktree is discarded unless the agent itself carries it out. A grep of `company_mode.py`, `company_runtime.py` and `collaboration_service.py` for git `commit`/`merge`/`apply` subprocess calls also found none, but I did not trace how company mode lands artifacts.
- **Agent selection.** `recruiter.py` plus the "adaptive team" planning model (paper §3.1.1). I did not trace it line by line.

## 2. The arXiv paper (2610.33048v1)

Sources: abstract via the arXiv API; full text from [arxiv.org/html/2610.33048v1](https://arxiv.org/html/2610.33048v1), which fetched with HTTP 200. Figure values (Figs. 3–5) are images and were not extracted. Only numbers stated in the text are reported below.

**Problem (§1).** Adding agents does not by itself yield complementary contributions: responsibilities overlap, requirements go missing, handoffs are unclear. Inter-agent dependencies also turn local errors into task failure. An unverified result gets adopted downstream, review findings never become revisions, and unanswered requests stall dependent work.

**Method (§2–3, App. A.1).**

- **Organization O, delegation graph G, shared state S_t (§2, Eq. 2).** The organization is fixed before execution. The graph and the state adapt.
- **Adaptive team composition (§3.1.1).** A planning model proposes roles. "Each role is justified by the contribution that would be lost if it were removed or merged."
- **Task units (§3.1.2).** Each unit binds a goal, a responsible agent, a supervisor, a parent objective, the expected output, artifact ownership, required inputs and **acceptance conditions**. Edges are *result handoffs*.
- **Acceptance (Eq. 3).** A unit is accepted when its output/evidence check passes AND review approves. "Failed or cancelled units… terminal closure alone does not supply an accepted input."
- **Frontier (Eq. 4–5).** A unit leaves Ready only when every predecessor is *accepted*. Revised requirements invalidate prior acceptance.
- **Event-driven interaction (§3.2.2, A.1.1–A.1.3).** Persistent, role-addressed messages carry response obligations, waits and timeouts that escalate to the supervisor. Before a required wait is established, the recipient is checked for a cycle (A.1.3), which prevents circular waiting.

**Results (§4).**

| RQ | Benchmark (size, runs) | Headline (text-stated) |
| --- | --- | --- |
| RQ1 long-horizon coding | [LongCLI-Bench](https://arxiv.org/abs/2602.14337) ([repo](https://github.com/finyorko/longcli-bench)), 20 tasks, 2 runs each | Pass-rate gain over the same-backbone single agent: +10.0 (MiniMax-M3), +12.5 (DeepSeek-V4-Flash), +15.0 (GPT-5.6-Luna) pp, mean +12.5 (§4.2). MiniMax-M3 gains 22.5 pp on F2P but slips on P2P, traced to more protected-file modifications |
| RQ2 vs multi-agent frameworks | Plancraft-small, 117 problems (97 solvable), 1 run | AutoSwarm 74.36% vs Codex 60.68%, Codex "ultra" subagents 58.97%, and Teamwork (best MAS baseline) 11.11 pp lower. Solvable only: 69.07 vs 55.67 (§4.3) |
| RQ3 professional domain | APEX-Agents 1.1 IB-analyst, 80 tasks, 1 run | 46.99 mean / 41.25 Pass@1 vs the GPT-5.6-Luna reference at 40.90 / 35.30 and GLM-5.1 at 46.80 / 39.60 (Table 1). Baselines are *official reference scores*, not same-harness runs |
| RQ4 architecture and ablation | Plancraft-small, 1 run | Independent 70.09 > Hybrid 52.14 > Centralized 48.72 > Decentralized 39.32. Removing contribution specs gives 70.09 (−4.27); removing supervisory review gives 61.54 (−12.82) (§4.5) |
| RQ5 case studies | 5 hand-picked pairs | Examples: a single agent left an LRU-K replacer as a stub that a separately owned unit caught; focused tests exposed a specialist's error (A.4) |

**Limitations (my reading; the paper has no limitations section).**

- Small n with no confidence intervals. Single runs for RQ2–RQ4.
- Ablations are on Minecraft crafting, not code.
- No token, cost or wall-clock numbers, which matters because N agents multiply spend.
- RQ3 compares against vendor-reported scores.
- No harness is published, and the shipped code is no longer the evaluated system.
- The fail-open judge (§1b) means "supervisory review" in deployment is weaker than the ablation implies.

**Actionable for Stampede:**

1. **Release on accept, not on terminal (Eq. 4).**
   - Today ELIG-1 makes a ticket eligible once every `blocked_by:` id is *terminal* (`maps/tickets/elig-1-ticket-eligibility-module.md:63`). In Stampede, terminal (`resolved`) can precede integration.
   - ADR 0020 decision 4 already keeps a terminal ticket's `owns:` claim alive until `integration.jsonl` shows it integrated. The same predicate should gate `blocked_by:`.
   - The code that decides this today is `ticket_blockers_open` in `lib/partition.sh:346-353`, which releases a blocker on `resolved|done|closed|superseded`.
2. **Machine-checkable acceptance fields per ticket** (§3.1.2(ii); CS ablation −4.27). Tickets already carry a Verification Step, but as prose. A frontmatter `accept:` line could name commands or files that the supervisor runs alongside `TEST_CMD`.
3. **Independent beats chatty (RQ4).** This is direct support for ADR 0012's disjoint-dispatch design over adding agent-to-agent discussion.
4. **Measure, don't reverse, the headless no-reviewer boundary** (ADR 0016). The −12.82 SR ablation is a reason to measure reviewer-on vs reviewer-off greens that later fail drain. It is not proof that headless needs an LLM reviewer: Stampede's executable gate already does what the paper's `chk` term only approximates.
5. **Cycle check before a blocking wait** (A.1.3). Cheap to add wherever `blocked_by:` is parsed: `lib/partition.sh:348` today, and the planned ELIG-1 module.

## 3. Other tools worth comparing (not in the 2026-11-07 note or the 2026-11-12 audit)

- **Gas Town** ([gastownhall/gastown](https://github.com/gastownhall/gastown); formerly `steveyegge/gastown`). ★~19.0k, MIT, Go, last release v1.2.1 (2026-06-06), active (pushed 2026-11-14).
  - What it is: tmux-backed multi-agent workspace manager. A "Mayor" coordinator, "Polecat" workers in git-worktree "hooks", a Beads git-backed issue ledger, and a three-tier watchdog (Witness/Deacon/Dogs).
  - **Refinery merge queue, verified in code:**
    - builds a rebase stack and runs gates once on the tip;
    - retries the whole batch once to rule out flaky tests, then bisects to isolate culprits ([GT:internal/refinery/batch.go:202-300](https://github.com/gastownhall/gastown/blob/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e/internal/refinery/batch.go#L202-L300));
    - **but** "No gates configured — pass by default" ([batch.go:375](https://github.com/gastownhall/gastown/blob/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e/internal/refinery/batch.go#L375));
    - with `auto_push` enabled it pushes to the default branch under a merge slot (default not verified; integration-branch targets also exist) ([GT:internal/refinery/engineer.go:695-712](https://github.com/gastownhall/gastown/blob/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e/internal/refinery/engineer.go#L695-L712)).
  - Other features: OTLP metrics and logs export ([GT:internal/telemetry/telemetry.go:3-9](https://github.com/gastownhall/gastown/blob/94cc82289d2ead275a62e1db4ef1d4ada4a1f98e/internal/telemetry/telemetry.go)), a scheduler that caps concurrent workers to avoid rate limits, and severity-routed escalation.
  - Install: `brew install gastown` or Docker Compose (README).
  - Closest neighbour to Stampede found so far.
- **OpenHands** ([OpenHands/OpenHands](https://github.com/OpenHands/OpenHands)). ★~94.8k, MIT.
  - "Agent Canvas" runs OpenHands or any ACP agent (Claude Code, Codex, Gemini, OpenCode, Pi) on local, Docker, VM or cloud backends.
  - Option 3 gives **each conversation its own Docker container and agent server** (README).
  - It keeps a separate eval harness repo, [OpenHands/benchmarks](https://github.com/OpenHands/benchmarks) ("Evaluation harness for OpenHands V1"). OpenHands is also one of the reference harnesses in the LongCLI-Bench results the paper cites (§4.1.2).
  - Relevant as the model for a sandbox backend and for keeping the eval harness separate from the product.
- **Sculptor** ([imbue-ai/sculptor](https://github.com/imbue-ai/sculptor)). ★288, MIT, an "experimental research preview".
  - A desktop app running parallel agents in isolated worktree "workspaces", with an experimental container backend, review-then-merge, and bundled workflow skills such as a fix-bug skill that writes failing tests first.
  - Supports Claude Code, Pi or "any terminal-based agent". README only; code not examined.
- **Agent Client Protocol (ACP)** ([agentclientprotocol/agent-client-protocol](https://github.com/agentclientprotocol/agent-client-protocol), ★~4.8k). A protocol, not a tool, but the convergence point: AutoSwarm v2 (`acp.py`), OpenHands Canvas, and Gas Town (`internal/acp/proxy.go` matches `session/prompt`) all speak it. It covers `session/prompt`, `session/request_permission`, model/mode controls and image blocks. No Stampede doc mentions ACP (grep of `docs/`, `maps/`, `CONTEXT.md`).

## 4. Comparison matrix

✅ shipped · ⚠️ partial, prompt-only or fail-open · — absent · ? not verified. Source tags: **[c]** code read, **[p]** paper only, **[r]** README only, **[t]** test names only. Untagged Stampede cells are code.

| Dimension | **Stampede** (HEAD `87f3e14`) | **AutoSwarm v2** (HEAD) | **AutoSwarm v1** = paper's system | **Gas Town** | **OpenHands** |
| --- | --- | --- | --- | --- | --- |
| Decomposition / planning | ⚠️ Human/PM-authored tickets with `owns:`, `blocked_by:` and a wayfinder map; looper picks one bounded action (`lib/attention.py`) | ⚠️ host LLM via Skill prompt [c] | ✅ planning model builds org and task-unit graph [p] | ⚠️ Mayor plus convoys/molecules [r] | ? |
| Routing to agents | ⚠️ role→seat via `swarm.config.toml` and `lib/roles.py`; ADR 0020 assignee gating; seat choice left to dispatchers | ⚠️ prompt table [c] | ⚠️ recruiter / adaptive team [p][t] | ⚠️ `gt sling` to rigs/polecats [r] | ? |
| Isolation | ✅ per-seat worktree on `swarm/<slug>/<seat>` (`lib/worktree.sh`, ADR 0006) | — [c] | ⚠️ detached temp worktree, force-removed, no merge-back found [c] | ✅ git-worktree hooks [r] | ✅ per-conversation Docker [r] |
| Verification gate | ✅ supervisor runs `TEST_CMD` at the claimed SHA; fail-closed profile (`lib/profile.sh:204-207`; `loop-bot-herd.sh:321,985`) | — (prompt) [c] | ⚠️ LLM judge, **fail-open** [c] | ⚠️ executable gates, **pass-by-default** if none set [c] | ? |
| Integration / merge | ✅ arbiter merges the *gated SHA* onto an integration branch, re-tests the combined tree, CAS `update-ref`, UNDETERMINED leaves the ref unchanged (`lib/arbiter.sh:10,129,344-345`) | — [c] | — none found [c] | ✅ batch→retry→bisect, then merge [c] | ? |
| Concurrency control | ✅ `owns:` partition plus leases held to integration (`lib/partition.sh`); serial CAS drain (`lib/arbiter.sh:367`); `fanout.max_workers` | ⚠️ per-call OS locks only [c] | ⚠️ controller lease, CAS checkpoints [t] | ✅ merge slot [c]; scheduler `max_polecats` [r] | ? |
| Failure recovery | ✅ `(ticket, sha)` re-verdict dedupe (`loop-bot-herd.sh:244`); headless dead-letter (`lib/headless.sh:253-266`); worktree salvage (ADR 0010) | ⚠️ never auto-re-runs; escalates to parent [c] | ✅ rework loop plus stagnation cap; supervisor settlement [c] | ⚠️ Witness/Deacon recovery [r]; bisect isolates culprit [c] | ? |
| Human gates | ✅ human-only `promote --confirm` (`lib/arbiter.sh:656-745`); `down` confirmation | ⚠️ approvals relayed; host LLM may approve by default [c] | ✅ `AWAITING_HUMAN` phase [c] | ⚠️ escalation [r]; optional auto-push to main [c] | ? |
| Observability | ✅ JSONL traces plus ANSI badge stream (`lib/telemetry.py:44,166`); verdict ledger | ✅ per-call records [c]; Desk GUI [r] | ⚠️ kanban office UI [r] | ✅ OTLP metrics and logs [c]; TUI/web [r] | ✅ web UI [r] |
| Cost / usage | ⚠️ looper-only usage log (`lib/attention.py:496-499`); static `cost_tier` heuristic (`lib/setup.py:96`) | — [c] | — (char budgets only) [c] | ⚠️ quota scan/rotate; no $ found [c] | ? |
| Eval / benchmarking | ⚠️ methods note only ([2026-11-06](2026-11-06-swarm-evaluation-methods.md)); no harness | — [c] | ⚠️ paper results, no harness in repo [c] | ? (e2e/nightly CI workflows exist) | ✅ separate benchmarks repo [r] |
| Distribution / install | ⚠️ clone plus `bin/stampede setup`; needs Herdr, gh, jq, Python `tomllib`, **AGY required** (README.md:10-12) | ✅ `uv tool install` plus `setup --host` [c]; desktop installers [r] | ⚠️ `uv pip install -e` [r] | ✅ `brew install`; Docker [r] | ✅ Docker, cloud [r] |
| Multi-provider | ⚠️ 4 kinds: claude, opencode, agy, pi (`lib/providers.sh:22-43`), driven by PTY prompt injection (`lib/briefs.sh:171`) | ✅ 13 CLIs, native protocols plus ACP [c] | ⚠️ several external agents [p] | ✅ Claude, Codex, Copilot, Gemini, Cursor [r] | ✅ any ACP agent [r] |
| CI platforms | macOS plus Ubuntu (`.github/workflows/ci.yml`) | Linux, macOS, Windows [c] | ? | Linux, macOS, Windows [r] | ? |

## 5. Gaps and roadmap to "professional tool"

Effort uses Stampede's ticket scale: S ≈ one ticket, M ≈ 2–4 tickets, L ≈ a milestone.

### P0

1. **Per-seat usage and cost ledger.**
   - *Rationale:* no compared tool records dollars per merged change. The paper reports no cost at all, while its method multiplies agent calls. Without a ledger, "cost-fitted team" (README.md:3) is unmeasured.
   - *Builds on:* `lib/attention.py:496-499` already writes `usage` and `num_turns` for the looper; `lib/setup.py:96` has cost tiers; `lib/telemetry.py:44` has `log_event`.
   - *Shape:* a `usage.recorded` telemetry event per seat turn. Harnesses that expose usage (Claude stream-JSON, ACP) report exact numbers; the rest report `unknown`. Never estimate silently, by the same fail-closed spirit as the gate. Add a roll-up `stampede status --cost` per ticket and per integrated SHA.
   - *Effort:* M.
2. **One-command install and a self-checking doctor.**
   - *Rationale:* Gas Town ships `brew install gastown`, and AutoSwarm v2 ships `uv tool install` plus `setup --host` plus `doctor --probe`. AutoSwarm's probe verifies a real reply *and* native resume, and says verification "is a fact at one moment" (architecture.md:72).
   - *Builds on:* `bin/stampede`, `lib/cli/stampede-doctor.sh`, `lib/preflight.sh`'s 9-point matrix, `lib/setup.py`.
   - *Shape:* a Homebrew tap formula (`bin/stampede` plus `lib/`, depending on jq, gh and python) and a `stampede doctor --probe <seat>` that spends one model call per seat.
   - *Effort:* S–M.
3. **Release `blocked_by:` on integration, not terminal status** (paper Eq. 4).
   - *Builds on:* ADR 0020 decision 4, which already uses the "queued in `integration.jsonl`, not yet `integrated`" predicate for `owns:`, and the current `ticket_blockers_open` (`lib/partition.sh:346-353`). The in-flight ELIG-1 ticket (`maps/tickets/elig-1-ticket-eligibility-module.md`; `lib/tickets.py` is not landed at `87f3e14`) is the natural place to change the predicate.
   - *Effort:* S. Add a cycle check (paper A.1.3) at the same time.
4. **Drop the hard AGY requirement for the looper** (README.md:11-12).
   - *Rationale:* a professional tool cannot require one vendor's CLI for its critical seat. Every compared tool is multi-provider.
   - *Builds on:* `lib/providers.sh` kinds and ADR 0018's non-AGY failover precedent.
   - *Effort:* M.

### P1

5. **Executable benchmark harness vs a single-agent baseline, with cost.**
   - *Rationale:* the paper's RQ1 design is the right shape (same backbone, swarm vs single agent, F2P/P2P), but it is underpowered and has no cost axis. OpenHands keeps its harness in a separate repo.
   - *Builds on:* `bin/stampede headless`, which is already a batch runner with timeouts and dead-letters (`lib/headless.sh`), and the [2026-11-06 eval-methods note](2026-11-06-swarm-evaluation-methods.md).
   - *Shape:*
     - Start with a fixed internal ticket set replayed headless, which is cheap and owned.
     - Then optionally [LongCLI-Bench](https://github.com/finyorko/longcli-bench) (20 tasks, executable F2P/P2P tests). Its 20 tasks give only coarse resolution.
     - Report pass rate, $ per pass and wall-clock, with ≥3 runs.
   - *Effort:* L.
6. **ACP transport for headless and reviewer seats.**
   - *Rationale:* PTY prompt injection (`lib/briefs.sh:171`) is why briefs must travel as file paths (CLAUDE.md "Briefs travel as file paths"). AutoSwarm's `acp.py` serves nine products with structured prompt, permission and stop-reason handling, and OpenHands Canvas accepts any ACP agent.
   - *Shape:* an optional `transport = "acp"` per seat in `swarm.config.toml`, used first by headless mode, which needs no visible pane. It would also yield exact usage for P0-1.
   - *Effort:* M–L.
7. **Machine-checkable acceptance in ticket frontmatter** (paper §3.1.2(ii); CS ablation).
   - *Shape:* a one-line `accept:` of extra gate commands, run by the supervisor after `TEST_CMD`. It must stay one comma-separated line because the frontmatter parser is line-based.
   - *Effort:* S–M.
8. **Measure the reviewer's marginal value** (ADR 0016/0018).
   - *Shape:* on the P1-5 harness, compare reviewer on vs off and count greens that later fail drain or get reverted. The paper's −12.82 is a hypothesis to test here, not an answer.
   - *Effort:* S once the harness exists.
9. **Security-posture document and per-seat permission modes.**
   - *Rationale:* AutoSwarm v2 documents per-product permission and sandbox handling in detail (architecture.md:35, 68, 96-102). Stampede passes no permission flags when it seats an agent (`lib/providers.sh:285-291`) and documents no per-seat posture.
   - *Builds on:* `docs/findings/credential-separation-design.md` and SECURITY.md.
   - *Shape:* a `docs/security-posture.md` stating what each seat kind can read, write and execute, plus an optional `permission_mode` key per seat in `swarm.config.toml`. This is declarative, not a new enforcement layer.
   - *Effort:* S–M.
10. **Config validation.** Add `stampede config validate`, which checks `swarm.config.toml` against a schema, flagging unknown keys, bad seat kinds and missing models, before `up` runs. It builds on `lib/config.sh dump` and `lib/providers.sh` model checks. *Effort:* S.
11. **Docs: mostly a strength.** The ADRs (0001–0020), `CONTEXT.md`, `docs/lib-guide.md` and `docs/user-guide.md` exceed every compared project's design documentation. AutoSwarm's `architecture.md` is its closest rival. The one visible gap is the first-run path: README.md:10-12 lists six prerequisites without a version table or an install-failure troubleshooting section, and Gas Town's README has both. *Effort:* S.
12. **Three-OS CI and versioned release artifacts.** Linux and macOS today; AutoSwarm and Gas Town cover Windows. Windows is reasonable to declare unsupported, given Herdr and the bash 3.2 floor. The release work is signed tags plus a changelog-driven release (Stampede already tags `v0.6.1`). *Effort:* S.

### P2

13. **Batch-then-bisect drain.**
    - *Builds on:* drain is serial today, "oldest queued record first, one at a time" (`lib/arbiter.sh:367`), so bisection has nothing to bisect.
    - Adopt it only if drain throughput becomes the bottleneck, and then copy Gas Town's flaky-retry-before-bisect step (batch.go:263-276).
    - *Effort:* M.
14. **Read-only dashboard.**
    - *Rationale:* every neighbour with traction ships a GUI (AutoSwarm Desk, Sculptor, OpenHands, the Gas Town web UI).
    - *Builds on:* `scripts/repo-state.sh`, the traces, `session-verdicts.jsonl`, `integration.jsonl`.
    - *Shape:* a static HTML report generated from those files, never a second source of truth.
    - *Effort:* M.
15. **Optional container sandbox backend for untrusted targets.** The model is OpenHands' per-conversation Docker. Stampede's worktrees isolate *git state*, not the filesystem or network. *Effort:* L.
16. **OTLP export of the existing JSONL telemetry** (Gas Town pattern), as an adapter, not a replacement. *Effort:* S.

### Do NOT copy

- **LLM-judged gates that fail open** (AutoSwarm v1 `_fallback_pass`) or **"no gates configured means pass"** (Gas Town batch.go:375). Both contradict ADR 0001's fail-closed profile.
- **Auto-push or merge to the base branch** (Gas Town `auto_push`). Keep human-only `promote`.
- **`git worktree remove --force` on completion, and the `copytree` fallback** (AutoSwarm v1 worktree.py:51-63, 76-82). Both violate the repo's own safety rule and silently discard un-merged work.
- **Letting the orchestrating LLM approve permissions by default** (AutoSwarm v2 `delegate_to_parent = true`).
- **Prompt-only coordination as the product** (AutoSwarm v2). That is fine for a delegation relay, but it is the failure mode Stampede exists to prevent ("Never accept an agent's own claim that tests passed").
- **v1-scale monoliths** (20k–32k-line modules). The authors themselves abandoned them.

## 6. Open questions and what could not be verified

- **Why AutoSwarm abandoned v1.** No post-mortem was found. The only signals are the 2026-10-20 archive date and v2's architecture.md stating what it deliberately omits.
- **Absolute LongCLI-Bench pass rates.** They appear only in Fig. 3, an image, and were not extracted. The deltas above are text-stated.
- **Whether the paper's runs used the archived v1 tree exactly.** The paper names no commit, and the repo has no experiment scripts (grep for `LongCLI|Plancraft|APEX` found nothing).
- **v1 recruiter/team-planning internals.** I located them (`recruiter.py`, `test_adaptive_team.py`) but did not trace them.
- **Gas Town.** I did not verify whether gates are configured by default in a fresh rig, how the Witness decides an agent is stuck, or whether quota code tracks dollars.
- **Sculptor and the rest of OpenHands.** Only README-level claims.
- **Stampede seat permission posture.** `lib/providers.sh:285-291` passes no permission or sandbox flags to `herdr agent start`, so each seat runs under its harness's own settings. Whether Herdr or the harness configs impose restrictions was not checked. This belongs in a security-posture review before any "professional" claim.
- **The model names** in the paper (GPT-5.6-Luna, MiniMax-M3, DeepSeek-V4-Flash, …) are reported as the paper states them and were not independently checked.
