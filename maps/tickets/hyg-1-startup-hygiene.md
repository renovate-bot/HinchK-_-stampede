---
id: HYG-1
title: "Startup hygiene: consolidate stale lock and gate-tmp clearance into preflight"
type: wayfinder:task
status: in_progress
assignee: arch
blocked_by: SEATMOD-2
owns: lib/preflight.sh, lib/common.sh, lib/arbiter.sh, herdr-loop-swarm.sh, tests/test_preflight_hygiene.sh, CHANGELOG.md, docs/lib-guide.md
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# HYG-1: startup directory and workspace hygiene

Design §4.D.1–D.2 minus the startup flags (already shipped — spec §6 amendment 8), bound by spec §6 amendment 5.

## Intended Outcome

Every boot starts from a clean transient state: dead-holder locks broken, empty `gate-tmp` scratch directories removed — while every audit artifact is preserved untouched.

## Background

Dead-PID lock breaking already exists at point of use: `provision.lock` in `lib/worktree.sh`, `arbiter.lock` eviction in `loop-bot-herd.sh`. This ticket surfaces that logic at startup and adds the rest. Amendment 5: GATE-HERM-2 (which postdates the design) made `.herdr-swarm/gate-tmp/` per-seat gate scratch space — clearing it wholesale would delete a live seat's temp directory.

The startup flags of §4.D.1 are already shipped and stay out of scope: `herdr-loop-swarm.sh:417-429` binds `seat-only` and `intake-hold` per mode at the start of every bounded-looper boot (`CONFIG_BOUNDED_LOOPER=1`), and the only runtime readers are the supervisor's intake gate (`loop-bot-herd.sh:1145-1146`), which starts at launch verification — after that block. A stale flag cannot outlive the next boot able to observe it (spec §6 amendment 8).

## Done-Criteria

1. **Locks**: preflight breaks `provision.lock` and `arbiter.lock` when the holder PID fails `kill -0` (reuse the existing break logic and its warnings); a live holder is left alone.
2. **`gate-tmp`**: subdirectories under `.herdr-swarm/gate-tmp/` are removed only when empty (`rmdir` semantics, no recursion into content). A non-empty — possibly live — seat directory is never touched.
3. **Audit preservation**: `gate-logs/`, `session-verdicts.jsonl`, `integration.jsonl`, `traces/`, and `salvage/` are never modified by preflight. A test asserts all five survive a hygiene run byte-for-byte.
4. **Tests** in a new `tests/test_preflight_hygiene.sh`: dead-PID lock cleared; live-PID lock preserved; empty `gate-tmp` subdirectory removed; non-empty subdirectory preserved; audit artifacts untouched.

## Implementation decisions (as built)

Read against the tree, three things in the done-criteria needed more than their first wording, and one ownership grew. Each is a refinement in the criterion's own direction; none loosens it.

1. **The break goes through the guarded reaper, not `rm -rf`.** The existing `arbiter.lock` eviction (`arbiter_auto_drain`) looks at the pid in bash and then calls `_arb_reap_lock`, which reads the holder *again under an exclusive `flock`* before removing — "so a stale observer cannot remove a new live owner". An `rm -rf` in preflight would be a second, unguarded reaper: `worktree_provision` has a runtime caller (`lib/cli/stampede-headless.sh:133`), so a process can break the same stale lock and take a fresh one between hygiene's look and its removal. The reaper's body therefore moves, byte for byte, from `lib/arbiter.sh` to `lib/common.sh` as `lock_reap_stale LOCK_DIR [release]` (the one home every reaper already loads); `_arb_reap_lock` stays as a delegating wrapper, so the arbiter, the supervisor and `tests/test_arbiter.sh` are untouched. One copy, used by both locks. A test holds the `.reap` guard from another process and asserts hygiene *blocks* on it — the race itself cannot be staged.
2. **"Empty" is necessary, not sufficient.** Every gate does `mkdir -p gate-tmp/<seat>` *before* the suite runs, so a live gate's TMPDIR is empty until the suite first writes; rmdir-if-empty alone could take it away mid-run and turn a suite nobody measured RED. Amendment 5's words are "never a live seat's". The pass therefore runs only while the swarm is provably quiet — no live `supervisor.pid`, no unfinished `gates/*.job` with a live pid, no live `arbiter.lock` (the integration gate runs inside the drain's lock) — and an unreadable signal counts as live. Then, and only then, `rmdir` alone: it refuses a non-empty directory, a file and a symlink. Criterion 2's `rmdir` semantics are kept exactly; a precondition is added in front of them.
3. **`preflight_run` stays a check.** It has two other callers — `stampede doctor` and the standalone CLI — and a diagnosis must not break locks in whichever repo it is pointed at. Hygiene is its own function, `preflight_hygiene [STATE_DIR]`, which the boot applies right after the preflight gate. That is why `herdr-loop-swarm.sh` joins `owns`. A test pins it: `preflight_run` leaves a stale lock and an empty scratch dir exactly where it found them.
4. **A lock that cannot be read is never broken.** No pid file, or a non-numeric one, means "not proven stale" (a lock can be mid-acquire: `mkdir`, then the pid write). It stays, with a warning naming the path to remove by hand. `queue.lock` and `leases.lock` are not hygiene's: both reap themselves at point of use.
5. **The documentation riders** (design §6 amendment 7: documentation "rides with each code ticket per repo convention"). Neither is in the done-criteria, and the first pass of this ticket skipped both — found by the completion audit, not by the checklist. (a) A `CHANGELOG.md` `[Unreleased]` entry, as SWEEP-1 and GATE-HERM-2 have: this changes what every boot does and prints messages an operator will read. (b) `docs/lib-guide.md`, which states its own truth bar — every public function named, the coverage table equal to `ls` — and did not know `preflight_hygiene`, `pf_hygiene_lock`, `pf_hygiene_gate_tmp` or `lock_reap_stale`. The same edit closes what earlier tickets of this arc left in that file when they merged, because it is the same file under the same bar: `lib/seating.sh` had neither a table row nor a section (SEATMOD-1), `worktree_salvage` was unnamed (SALV-1), the console helpers were unnamed (SEATMOD-2), and the count of files sourcing `lib/common.sh` has been 16 since SWEEP-1. Left alone as older than the arc: `enforce_tab_pane_limit`, three `providers_*` functions, and the arbiter helper count (the guide says 15; `_arb_gate_undetermined` made it 16 on 2026-11-13).

Observed, not changed: `_wt_lock`'s own break (`lib/worktree.sh:34-37`) is an unguarded `rm -rf`, with the race described in (1) between two concurrent provisions. It predates this ticket and is not touched; candidate for a follow-up.

## Verification

`tests/test_preflight_hygiene.sh`, 59 assertions in 16 sections, under `/bin/bash` 3.2 (the platform floor `make test` uses): both locks dead/live/unreadable; `queue.lock` untouched; the reaper's own contract (live is a no-op, dead is removed, unreadable is kept, release is the holder's alone) and hygiene blocking on the reap guard; `gate-tmp` empty/non-empty/file/symlink/parent; live supervisor, unreadable supervisor pid, running/crashed/finished/unreadable gate jobs, live arbiter lock; the audit record byte-for-byte across a run that does real work; `preflight_run` read-only; missing state dir and file-shaped `gate-tmp` as quiet no-ops; and a real boot on the shared fake herdr that provisions six isolated worktrees after hygiene has cleared a stale `provision.lock`.

The suite is held to a mutation harness (thirteen single-behavior mutants plus a control that must be green): unwiring the boot call, `rm -rf` for the reaper, clearing without the quiet check, recursive `gate-tmp` removal, inverted liveness, each dropped live signal, an audit write, hygiene folded back into `preflight_run`, removal of an unreadable lock, the parent kept, and never breaking. Every mutant has to fail the cells that claim to pin it.

### Results (2026-12-04)

- `tests/test_preflight_hygiene.sh`: 59 passed, 0 failed under `/bin/bash` 3.2 — natively on macOS and in the GNU-sim container.
- Mutation harness: control green; 13 of 13 mutants caught, each on the cells that claim to pin it; none survived.
- The reaper move through its real callers: `test_arbiter` 165/0, `test_worktree` 80/0, `test_queue_writes` PASS.
- Whole tree (with SEATMOD-2): native macOS `make test` 38/38 (376 s); GNU-sim gate 38/38 with lint at the pin (235 s). No `✖` line in either log.
- Two suite defects the harness found before any mutant counted, both in the new suite: one cell used `$BASHPID`, which bash 3.2 does not have, and had been failing while the suite reported 0 failed (SEATMOD-2); the read-only-doctor cell could not see a mutating `preflight_run`, and the end-to-end cell asserted on a warning that `seat_boot` discards with `worktree_provision`'s stderr. All three are fixed in the suite.
- Partition: `lib/common.sh` overlaps SEATMOD-2, which is what `blocked_by` says — SEATMOD-2 lands first on the same branch. The overlap ends when SEATMOD-2 resolves.
- Documentation (after the first completion audit): the `CHANGELOG.md` `[Unreleased]` entry, and `docs/lib-guide.md` back at its own truth bar for everything the arc added — `ls lib/*.sh lib/*.py lib/cli/*.sh` gives 34 and the table has 34 rows. A claim check of the new guide text — each function defined in the module cited, knobs and defaults, callers, the reaper's guard and release rule, the sourcing count — passed 131 of 131. Its first run reported 7 failures; all 7 were faults in the check (absence counted as failure, a definition line counted as a caller, two needles assumed single spacing), and none in the guide.

## Verification Step

```bash
bash tests/test_preflight_hygiene.sh
bash tests/test_arbiter.sh && bash tests/test_worktree.sh && bash tests/test_queue_writes.sh   # the reaper move, through its real callers
make check
```
