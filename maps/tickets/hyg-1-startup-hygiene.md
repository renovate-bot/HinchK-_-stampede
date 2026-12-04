---
id: HYG-1
title: "Startup hygiene: consolidate stale lock, flag, and gate-tmp clearance into preflight"
type: wayfinder:task
status: backlog
assignee: arch
owns: lib/preflight.sh, tests/test_preflight_hygiene.sh
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# HYG-1: startup directory and workspace hygiene

Design §4.D.1–D.2, bound by spec §6 amendment 5.

## Intended Outcome

Every boot starts from a clean transient state: dead-holder locks broken, stale startup flags cleared, empty `gate-tmp` scratch directories removed — while every audit artifact is preserved untouched.

## Background

Dead-PID lock breaking already exists at point of use: `provision.lock` in `lib/worktree.sh`, `arbiter.lock` eviction in `loop-bot-herd.sh`. This ticket surfaces that logic at startup and adds the rest. Amendment 5: GATE-HERM-2 (which postdates the design) made `.herdr-swarm/gate-tmp/` per-seat gate scratch space — clearing it wholesale would delete a live seat's temp directory.

The startup flags are real and live in `herdr-loop-swarm.sh`: `seat-only` is touched at boot (`:418`), `intake-hold` is set during launch verification (`:428`) and removed once the supervisor watch starts (`:846`). A leftover of either from a crashed boot is stale only until this boot sets its own.

## Done-Criteria

1. **Locks**: preflight breaks `provision.lock` and `arbiter.lock` when the holder PID fails `kill -0` (reuse the existing break logic and its warnings); a live holder is left alone.
2. **Startup flags**: `.herdr-swarm/seat-only` and `.herdr-swarm/intake-hold` are cleared at the start of a fresh boot — before this boot's own flow sets them — so a crashed boot's leftovers cannot pin the mode of the next one.
3. **`gate-tmp`**: subdirectories under `.herdr-swarm/gate-tmp/` are removed only when empty (`rmdir` semantics, no recursion into content). A non-empty — possibly live — seat directory is never touched.
4. **Audit preservation**: `gate-logs/`, `session-verdicts.jsonl`, `integration.jsonl`, `traces/`, and `salvage/` are never modified by preflight. A test asserts all five survive a hygiene run byte-for-byte.
5. **Tests** in a new `tests/test_preflight_hygiene.sh`: dead-PID lock cleared; live-PID lock preserved; both flags cleared; empty `gate-tmp` subdirectory removed; non-empty subdirectory preserved; audit artifacts untouched.

## Verification Step

```bash
bash tests/test_preflight_hygiene.sh
make check
```
