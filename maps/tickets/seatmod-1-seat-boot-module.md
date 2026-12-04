---
id: SEATMOD-1
title: "lib/seating.sh: the seat-boot state machine behind one seam (architecture review candidate 2)"
type: wayfinder:task
status: resolved
assignee: arch
owns: lib/seating.sh, lib/common.sh, herdr-loop-swarm.sh, tests/test_seating.sh
---

# SEATMOD-1: the seat-boot module

Architecture review 2026-12-04, candidate 2 — the module extraction the review ranked after the shared fake (candidate 1, FAKE-1) precisely because the fake is what makes it testable at the seam.

## Intended Outcome

The per-seat state machine (SEAT-1) lives in `lib/seating.sh` behind one call — `seat_boot SEAT_KEY TAB_ANCHOR SEAT_IDX [PREV_PANE]` — and `herdr-loop-swarm.sh` keeps only tab-loop topology: which seats sit in which tab, pane chaining, the split flag, the anchor cleanup. The module owns registration probing, worktree provisioning, pane recycling, provider-chain launch with retries, ledger emission, and the fatal teardown path. Its contract is stated in the file header: the `SEAT_*_<key>` config emission plus the boot bindings (`PROJECT_SLUG`, `SESSION_ID`, `TRACE_DIR_PATH`, `PYTHON_BIN`, `LIB_DIR`, `SCRIPT_DIR`, `WS_ID`) in; `SEAT_BOOT_PANE` / `SEAT_BOOT_KIND` / `SEAT_BOOT_SPLIT` and appends to `SEAT_LEDGER` / `SEAT_PANES_THIS_BOOT` out; rc 0 seated, rc 1 paneless, fatal paths `exit 1`.

## Background

SEAT-1 grew the seat body to ~210 lines inside the 1128-line boot script, inline with nine helpers above it — every herdr interaction the swarm owns, entangled with loop control. The architecture review's depth/locality diagnosis: the loop's `prev_pane`/`seat_idx`/`tab_split_new` threading was the only coupling, so the whole block moves behind an interface that hands exactly those three back.

## Done-Criteria

1. **Verbatim move, no behavior change**: the helpers (`agent_registration_state`, `pane_of_agent`, `agent_launch_pending`, `abort_skipped_seat`, `recorded_pane`, `pane_present`, `anchor_has_agent`, `recycle_seat_pane`, the grace/retry constants) and the seat body move as-is. Deliberate adaptations, each visible in the module: color vars read through `${VAR:-}` guards (source-clean under `set -u` before a terminal probe), loop vars become `local`s, the three loop side-effects become `SEAT_BOOT_*` outputs. `recycle_seat_pane` still does **not** set the split flag — cell C pins that.
2. **Boot script**: sources `lib/seating.sh` after `layout_engine.sh` (its `split_pane` dependency); the tab loop calls `seat_boot` and translates outputs. `say/step/note/warn/good/bad` move to `lib/common.sh` with `${VAR:-}` guards — the shared console vocabulary, available to every lib; `loop-bot-herd.sh` still overrides with its own after sourcing (load order unchanged). `pause` stays script-local.
3. **Unit suite** `tests/test_seating.sh` on the shared fake (FAKE-1): ten cells — absent-split-launch-ledger (A), carried-forward (B), dead-pane recycle (C), pending-past-grace recycle (D), query-failed fatal (E), no-healthy-provider fatal (F), fallback kind + `seat.fallback` telemetry + model-not-forwarded (G), all-refused fatal with teardown (H), paneless rc 1 (I), isolated worktree provisioning with `isolated:true` ledger + locked worktree (J). Fatal cells run in subshells.
4. **Regression net unchanged-green**: `test_seat_fallback.sh` (S1–S4 through the full boot), `test_seat_missing.sh`, `test_layout_engine.sh`, `test_frontier_launch.sh` — the proof the extraction is behavior-preserving.
5. **SALV-1 housekeeping**: its ticket and map row resolve with receipts in this PR's docs commit (PR #196 merged before this branch cut).

## Verification Step

```bash
bash tests/test_seating.sh
bash tests/test_seat_fallback.sh && bash tests/test_seat_missing.sh
make check   # lint at the CI pin via scripts/ci-local.sh --gnu-sim --strict
```

## Resolution

- **Landed on main**: PR [#197](https://github.com/HinchK/stampede/pull/197) (merge `4181a88`, implementation commit `e9568ec`, docs commit `3d459e5`, 2026-12-04), built in-session on branch `seatmod-1/seat-boot-module`. The remote branch went on merge; the local branch and the worktree were deleted afterwards.
- **Verified before the merge — and not**: locally, `scripts/ci-local.sh --gnu-sim --strict` rc=0 with 36/36 suites, plus the four boot suites and `tests/test_seating.sh` run one by one. That gate runs the suites inside a Linux container and skips the local run, so the full suite was never run natively on macOS for this change before it merged. In CI the Ubuntu leg was green on the head-branch run (47371266343) and on the merge commit (47371502634). The macOS leg of both was cancelled with zero steps run — no runner was assigned — so this change was never verified on macOS CI either.
- **Post-merge defect, [SEATMOD-2](seatmod-2-console-helpers-keep-caller-bad.md)**: done-criterion 2 moved the console helpers into `lib/common.sh` unconditionally, which replaced the `bad()` of twelve test suites, and from this merge on a failed assertion in those suites no longer counted. The 36/36 above is therefore evidence that those twelve suites did not crash, not that they passed. No failure was masked in the logs that survive from the window: the gate run contains no `✖` line. SEATMOD-2's verification re-ran every suite with failures counting, on a tree that contains this change — native macOS `make test` under `/bin/bash` 3.2, 38/38; the GNU-sim gate, 38/38 with lint at the pin.
- **The extraction's own evidence never depended on those counters**: `test_seat_missing`, `test_seat_fallback`, `test_layout_engine`, `test_frontier_launch` and `test_seating` stop at their first failed assertion and define no `bad()`; all five were green unchanged. A whitespace-normalized diff of the moved core against the pre-extraction script showed only the designed adaptations.
