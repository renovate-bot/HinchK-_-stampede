---
id: SALV-1
title: "One salvage: worktree_salvage core shared by the sweep and teardown (amendment 2 everywhere)"
type: wayfinder:task
status: resolved
assignee: arch
owns: lib/worktree.sh, scripts/worktree-sweep.sh, tests/test_worktree.sh, tests/test_worktree_sweep.sh
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# SALV-1: one salvage implementation

Architecture review 2026-12-04, candidate 3 phase B (the correctness consolidation).

## Intended Outcome

One no-work-loss guarantee, stated once. `worktree_salvage` in `lib/worktree.sh` is the shared core — git-ignored-file refusal (fail-closed), untracked copy to `.herdr-swarm/salvage/<seat>-<ts>/`, amendment-2 auto-commit of the complete final state (`add -A`), audit note — and both consumers are adapters: the startup sweep adds the branch-rename policy (salvage/ namespace under `--swarm-only`, checkpoint marker for manual sweeps), teardown (`worktree_prune`, hence `swarm_down`) adds the checkpoint marker and retains the branch name (ADR 0010). A failed salvage keeps the worktree, everywhere.

## Background

Salvage existed three times with drifted guarantees: the sweep's force path (full amendment 2 — auto-commit, rename, copy, audit), `worktree_prune` (advisory-H8 `add -u` checkpoint + untracked copy — untracked work was never committed; `FORCE=1` skipped preservation entirely, the last silent data-loss path), and the sweep's manual-mode checkpoint fallback. Same concept, three behaviors that had to change together.

## Done-Criteria

1. **The core** (`worktree_salvage WT_PATH SEAT [REASON] [TARGET_DIR]`): refused on root checkout or git-ignored files; untracked copy; `add -A` auto-commit when dirty; AUDIT.txt (seat, branch, sha, reason, ts); prints salvage dir + commit sha (empty when clean); fail-closed rc 1.
2. **`worktree_prune`** delegates to the core; the checkpoint marker points at the salvage commit; the `FORCE` parameter is accepted for CLI compatibility but no longer weakens preservation (behaviour change, see below).
3. **The sweep** sources `lib/worktree.sh`; its abandon and force sections call the core and keep only policy (rename vs checkpoint marker). The ignored-file guard, copy loop, commit and audit code exist once.
4. **Advisory H8 superseded for salvage** (header updated): the amendment-2 `add -A` commit replaces the `add -u` checkpoint — the old rule could leave untracked and unstaged work out of the record.
5. **Tests**: the sweep suite unchanged-green (adapters); `test_worktree.sh` section 4 rewritten to the new forced-prune contract + section 4b core cells (dirty commit carries tracked edit *and* untracked file, duplicate copy, audit note, clean-tree empty sha, ignored-file refusal keeps the tree).

## Behaviour changes (of record)

1. **Forced prune no longer discards dirty tracked work** — preservation is unconditional (amendment 2). `swarm_down` never passed force; the CLI contract changes for explicit `prune <seat> <slug> 1` users.
2. **Teardown's checkpoint now carries the complete final state** (tracked + untracked committed; previously `add -u`, tracked-only, and untracked-only dirt was never committed).
3. **The sweep's manual-mode force path commits the complete state** (previously `add -u` checkpoint) and names its marker `checkpoint/<branch>-<ts>` as before.

## Verification Step

```bash
bash tests/test_worktree.sh && bash tests/test_worktree_sweep.sh
make check   # lint at the CI pin via scripts/ci-local.sh --gnu-sim --strict
```

## Resolution

- **Landed on main**: PR [#196](https://github.com/HinchK/stampede/pull/196) (merge `e8c982c`, implementation commit `72fb8f8`, 2026-12-04), built in-session on branch `salv-1/one-salvage`; branch and worktree deleted after merge.
- **Verification receipts**: `test_worktree.sh` 80/0 (section 4 rewritten to the forced-prune contract, section 4b's eleven core cells added); `test_worktree_sweep.sh` unchanged-green as the adapter proof; `make test` 35/35; `scripts/ci-local.sh --gnu-sim --strict` rc=0 (lint at the CI pin).
- **Behaviour changes of record** stand as written above: forced prune preserves unconditionally, teardown checkpoints carry the complete final state, the manual-mode force path commits the complete state.
