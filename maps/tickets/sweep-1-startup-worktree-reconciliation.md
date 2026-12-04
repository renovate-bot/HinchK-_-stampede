---
id: SWEEP-1
title: "Startup worktree reconciliation: swarm-scoped auto-sweep, fail-closed liveness, auto-commit salvage"
type: wayfinder:task
status: resolved
assignee: arch
owns: scripts/worktree-sweep.sh, herdr-loop-swarm.sh, tests/test_worktree_sweep.sh, CLAUDE.md
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# SWEEP-1: swarm-scoped pre-flight worktree reconciliation

Design §4.A + §4.B, bound by spec §6 amendments 1–2.

## Intended Outcome

`stampede up` reconciles the worktree pool by itself. Before the seating loop runs, the sweep executes with `--apply --force`, scoped so it can only ever touch swarm worktrees and swarm branches; a seat is judged abandoned only on positive death evidence; and nothing is lost — an abandoned worktree's complete final state, commits and dirty tree both, lands under the salvage namespace. A crashed or interrupted swarm boots clean on the next start with no operator surgery, and a concurrently running sibling swarm is never touched.

## Background

`scripts/worktree-sweep.sh` exists (dry-run default, `--apply`, `--force`, `--base`) but:

- it enumerates every worktree in the repo (`git worktree list --porcelain`) — external worktrees (`.zcode/`, sibling dev worktrees) are in blast radius;
- it trusts `seats.json` as liveness — entries from a dead swarm are preserved as "live seat";
- it salvages only untracked files (`cp -R`) — tracked modifications are dropped by `git worktree remove --force`;
- it is never invoked at startup; abandoned worktrees collide inside `worktree_provision` instead.

Amendment 1 (fail-closed liveness): concurrent swarms share a repo (w1Q/w1S); a booting swarm must never prune its live sibling on a transient `herdr` query failure. Amendment 2 (auto-commit salvage): the salvage branch is the complete final state.

## Done-Criteria

1. **`--swarm-only`** flag on `scripts/worktree-sweep.sh`: acts only on paths under `${REPO_DIR}/.herdr-swarm/worktrees/` and branches matching `refs/heads/swarm/${PROJECT_SLUG}/*`. A test plants a foreign worktree and a personal branch and asserts both survive `--apply --force --swarm-only`.
2. **Fail-closed liveness**: a `seats.json` entry is abandoned only on positive death evidence — holder PID fails `kill -0`, the pane is absent per `herdr pane list`, or the branch is merged into the base. A failed or inconclusive `herdr` query keeps the worktree and prints a warning naming the seat and the failed probe. Test matrix: dead-PID seat swept; live-agent seat preserved; query-failure seat preserved with the warning.
3. **Auto-commit salvage**: before force-removing an abandoned seat worktree — on the stale branch, `git add -A`, then `git commit` only if the tree is dirty. `git commit` on a clean tree exits 1 with "nothing to commit" and must not stop the chain: a clean abandoned worktree still proceeds to the rename. Rename to `salvage/${PROJECT_SLUG}/<seat>-<timestamp>`, then remove the worktree. Tests: a worktree dirty in both a tracked modification and an untracked file has both recoverable from the salvage branch; a clean abandoned worktree is still swept (branch renamed, worktree removed). The existing untracked `cp -R` into `.herdr-swarm/salvage/` stays as a deliberate second copy of the non-ignored files — the salvage branch is the primary record, the copy is defense-in-depth; an audit note there records seat, branch, and timestamp.
4. **Wiring**: `herdr-loop-swarm.sh` invokes the sweep before entering the seating loop, with `--apply --force --swarm-only`, behind a `step` banner. A nonzero sweep exit fails the boot closed — no silent skip.
5. **Tests and docs**: the matrix above lands in `tests/test_worktree_sweep.sh`; `CLAUDE.md`'s command reference documents the startup invocation (design §4.E.2).

## Verification Step

```bash
bash tests/test_worktree_sweep.sh
# the pre-seating invocation exists, before the seating loop:
grep -n 'worktree-sweep.sh' herdr-loop-swarm.sh   # --apply --force --swarm-only
make check
```

## Resolution

- **Landed on main**: PR [#191](https://github.com/HinchK/stampede/pull/191) (implementation commit `28eb992`
  on `sweep-1/swarm-scoped-reconciliation`).
- **Verification** (from the `28eb992` record): `tests/test_worktree_sweep.sh` 57/57 (§10–13 new, red-first
  against the previous script); `make test` all 35 suites green — the pre-seating wiring disturbs no suite that
  runs `up`; the wiring grep at `herdr-loop-swarm.sh:271` carries `--apply --force --swarm-only`; lint clean
  with `SC2337` excluded (new in local shellcheck 0.12.0; CI's v0.11.0 pin judged the PR).
- **Fail-closed beyond the letter of the ticket**: a worktree in scope but absent from the ledger is removed
  only when merged and clean, never force-salvaged — a sibling swarm's seats can be missing from a shared
  `seats.json`; and a failed pane query keeps a seat even when its branch is merged (amendment 1's purpose,
  not just its wording).
- **The pid evidence is dormant, not missing**: the ledger records no `pid` today, so the sweep probes an
  optional `.pid` that only tests write. SEAT-1 can start recording it (its self-healing pass learns holder
  pids anyway).
- **Manual sweeps unchanged**: without `--swarm-only` the ledger is still trusted and the legacy
  `checkpoint/` salvage path is intact (suite §4d).
- **CI caught what the dev host masked**: seat rows were first tab-separated, and tab is IFS
  whitespace — `read` collapsed the consecutive tabs of an empty pane field, sliding the pid into the
  pane column. On a herdr-equipped host the bogus pane probe still ruled the seat dead; on CI (no
  herdr) liveness turned unknown and the seat was kept. Rows are pipe-separated now, and the suite
  was re-verified with herdr hidden from PATH (57/57).
