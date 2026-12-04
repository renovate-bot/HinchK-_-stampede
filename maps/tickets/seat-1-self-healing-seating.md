---
id: SEAT-1
title: "Self-healing seating: respawn dead or hung seats instead of aborting the boot"
type: wayfinder:task
status: backlog
assignee: arch
blocked_by: SWEEP-1
owns: herdr-loop-swarm.sh, lib/lifecycle.sh, tests/test_seat_fallback.sh, tests/test_seat_missing.sh
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# SEAT-1: self-healing seat seating

Design §4.C, bound by spec §6 amendments 3–4.

## Intended Outcome

A seat that dies, hangs, or fails to start no longer aborts the whole boot. The pane is recycled, the provider chain is retried, and only a seat still dead after the retries fails the boot closed with diagnostics. Already-seated agents are never left in limbo by a later seat's failure.

## Background

`abort_skipped_seat` (`herdr-loop-swarm.sh`) is fatal from four sites:

- worktree provisioning failed;
- the previous launch never became ready (the *hung* case);
- no healthy provider in the seat's kind chain;
- no provider in the chain could start it.

`providers_healthy_chain` already exists (`lib/providers.sh`). Amendment 3 pins hung detection to something measurable: the seat's launch deadline expired while registration stayed `launch_pending` — deadline-based, not activity-sniffing ("the process has ceased activity" is not a probe). Amendment 4: all four sites get the same retry protocol.

## Done-Criteria

1. **Liveness evidence** (design §4.C.1): an absent registration is inconclusive until a successful query plus independent pane or process evidence establish the agent has exited. Failed queries and surviving unregistered processes require operator review, not a respawn.
2. **Hung detection**: hung = launch deadline expired while `herdr agent get` reports `launch_pending == true` on a successful query.
3. **Pane recycling**: a dead or hung non-anchor pane is closed via `herdr pane close` and re-split cleanly at `$seat_cwd`, so the seat starts in the exact target directory with a fresh environment. Anchor panes (herd/ops) are never closed: release the stale registration and send `cd "$seat_cwd" && clear` via keys.
4. **Retry protocol at all four sites**: recycle the pane, retry the provider chain (`providers_healthy_chain`) up to 2 attempts, and only then `abort_skipped_seat` with diagnostics naming the seat, pane, chain attempted, and log paths. A worktree-provisioning failure re-runs worktree reconciliation once before its retry (the SWEEP-1 startup entry point).
5. **Loop-variable hygiene** (design §4.C.3): `seat_cwd`, `wt_branch`, `seat_pane`, `wt` are initialized to empty defaults at the top of every iteration in `herdr-loop-swarm.sh` and `lib/lifecycle.sh`, so a re-used seat never inherits the previous seat's paths.
6. **Fail-closed endpoint**: the final fatal tears down already-seated agents (no limbo) and prints recovery guidance.
7. **Tests**, extended in `tests/test_seat_fallback.sh` and `tests/test_seat_missing.sh`: dead agent respawned (pane recycled, seat re-registered); hung — deadline-expired `launch_pending` — respawned; retries exhausted → fatal with teardown; anchor pane keyed, never closed; consecutive seat iterations show no variable cross-talk.

## Verification Step

```bash
bash tests/test_seat_fallback.sh && bash tests/test_seat_missing.sh
make check
```
