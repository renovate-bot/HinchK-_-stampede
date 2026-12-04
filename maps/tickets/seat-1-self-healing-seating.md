---
id: SEAT-1
title: "Self-healing seating: respawn dead or hung seats instead of aborting the boot"
type: wayfinder:task
status: resolved
assignee: arch
blocked_by: SWEEP-1
owns: herdr-loop-swarm.sh, lib/lifecycle.sh, lib/layout_engine.sh, tests/test_seat_fallback.sh, tests/test_seat_missing.sh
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

## Implementation notes (2026-12-04)

- **`lib/layout_engine.sh` joined `owns`**: crash recovery exposed a pre-existing
  hole the old abort-at-first-failure flow masked. The layout cleanup closes a
  fresh tab's idle anchor after seating (T-LAYOUT-4PANE, `herdr-loop-swarm.sh`
  end-of-tab), so a boot whose agents later die leaves its tabs with **zero live
  panes** — and the next boot's `tab_by_label` resolved an empty anchor, then
  split from `""`. `tab_by_label` now recreates a tab that exists but holds no
  live panes (the empty one stays behind, harmless). Found by B2's rerun.
- **Hung detection** rides the existing `seat_wait_ready` (brief-ready
  `pane wait-output`, or `agent wait` for opencode/claude TUIs) under
  `SEAT_LAUNCH_PENDING_GRACE_MS` (default 30000, env-overridable — tests use
  300ms). A seat that settles inside the grace is carried forward, not recycled.
- **Registration evidence**: `agent_registration_state` (present / absent /
  query-failed) replaces the grep-based `agent_alive`; a failed
  `herdr agent list` is fatal for operator review, never a respawn.
- **This-boot teardown** records every non-anchor pane the boot splits or
  recycles (`SEAT_PANES_THIS_BOOT`) and closes exactly those on the fatal path,
  snapshotting first through the SNAP-1 seam (`_swarm_snapshot` over a temp
  ledger). Pre-existing agents stay up and resume on the next boot; intact
  locked worktrees are reused by `worktree_provision` (verified: the rerun
  re-provisions through them without salvage).
- **Health re-asks are implemented but untested**: a probe only goes unhealthy
  when the binary is missing from `PATH` (`providers_kind_probe` degrades a
  failing `--version` to "ok, version unknown"), which cannot be made transient
  inside one boot. The launch-retry half of the protocol is tested (fallback
  suite scenario 2).
- **Criterion 5's `wt` variable does not exist** in this loop (it is
  agent-army's); `seat_cwd`, `wt_branch` and `seat_pane` are initialized at the
  top of every iteration, and `lib/lifecycle.sh` has no seat-iteration locals.
- **Anchor registration release**: herdr exposes no verb to release an
  anchor-bound registration; the anchor path resets in place (`cd` + `clear` via
  `pane run`) and relies on the re-start. A rejected duplicate registration
  surfaces through the retry budget and then the operator.
- **B2's contract changed** (test_seat_missing.sh): "a seat left blocked on its
  launch prompt stops the next start too" → retries, teardown, and a clean
  re-seat on the next start — the design's stated intent.

## Resolution

- **Landed on main**: PR [#193](https://github.com/HinchK/stampede/pull/193) (merge `32db5bf`, implementation commit `3e0f262`, 2026-12-04), built in-session on branch `seat-1/self-healing-seating`; branch, worktree and remote branch deleted after merge.
- **Verification receipts**: both seat suites green (`test_seat_missing` with the rewritten B2 and new S1–S4; `test_seat_fallback` with cross-talk and exhaustion+teardown); `make test` 35/35; `scripts/ci-local.sh --gnu-sim --strict` rc=0 (lint at the CI pin); CI on the merge commit green on both runners (run 47350632447).
- **B2's contract change** is the visible behaviour change of record: a seat blocked on its launch prompt is now retried, torn down, and re-seated by the next start instead of stopping it.
