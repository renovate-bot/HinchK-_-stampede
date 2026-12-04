---
id: SWEEP-2
title: "Dirty-path dead-seat gate: no force-salvage without death evidence under --swarm-only"
type: wayfinder:defect
status: resolved
assignee: arch
owns: scripts/worktree-sweep.sh, tests/test_worktree_sweep.sh
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# SWEEP-2: the dirty path lacks the dead-seat gate

Found in SWEEP-1's post-merge review, 2026-12-04.

## Intended Outcome

Under `--swarm-only`, a dirty in-scope worktree is force-salvaged only on positive death evidence — the same gate the clean-unmerged path already applies. Manual sweeps (no `--swarm-only`) keep the operator's explicit `--force` contract.

## Background

The seat classification (`scripts/worktree-sweep.sh` `:396-401`) documents the `none` case: "dirty or unmerged work is preserved — a sibling swarm's seats must never be pruned on a missing ledger row." But the dirty branch (`:444-449`) adds to `REMOVE_FORCE_PATHS` on `FORCE` alone, with no `dead_seat` check — so an unledgered dirty worktree, exactly the live-but-crashed-boot seat the startup sweep exists to reconcile, gets force-salvaged with zero death evidence. Amendment 1's guarantee ("abandoned only on positive death evidence") is enforced on the clean path (`:454`) and absent on the dirty one.

## Done-Criteria

1. The dirty branch salvages under `--force` only when `SWARM_ONLY` is off (manual operator call) or `dead_seat` is 1; otherwise the worktree is preserved with a fail-closed warning naming it.
2. Test cells: an unledgered dirty in-scope worktree survives `--apply --force --swarm-only` with the warning; a dead-seat dirty worktree is still force-salvaged with its dirty content recoverable from the salvage branch; a manual (no `--swarm-only`) force sweep still salvages a ledgerless dirty worktree.

## Verification Step

```bash
bash tests/test_worktree_sweep.sh
make check   # lint at the CI pin via scripts/ci-local.sh --gnu-sim --strict
```

## Resolution

- **Landed on main**: PR [#195](https://github.com/HinchK/stampede/pull/195) (merge `42f6d95`, 2026-12-04), built in-session on branch `sweep-2/dirty-path-gate`; branch and worktree deleted after merge. The same PR carried the docs-truth commit resolving SEAT-1's ticket and map row.
- **Verification receipts**: `test_worktree_sweep.sh` green with the three new cells (unledgered dirty survives `--apply --force --swarm-only` with the fail-closed warning; dead-seat dirty still force-salvaged with recoverable content; manual force sweep unaffected); `make test` 35/35; `scripts/ci-local.sh --gnu-sim --strict` rc=0.
- This resolution commit itself is the deferred docs-truth fix: the map row was updated in PR #195 but the ticket status was left `in_progress`, which the partition check surfaced as a stale active-ticket conflict against SALV-1.
