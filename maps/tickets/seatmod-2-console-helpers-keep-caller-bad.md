---
id: SEATMOD-2
title: "Console helpers keep the caller's: lib/common.sh must not replace a suite's bad()"
type: wayfinder:defect
status: in_progress
assignee: arch
owns: lib/common.sh, tests/test_console_helpers.sh
---

# SEATMOD-2: twelve suites could not fail

SEATMOD-1 post-merge defect, found 2026-12-04 during HYG-1's verification.

## Intended Outcome

A sourced library never replaces a helper its caller already has. The twelve test suites that count failures in their own `bad()` can fail again, and a suite that defines a helper after sourcing still overrides, as `loop-bot-herd.sh` always has.

## Background

PR #197 (SEATMOD-1, merge `4181a88`) moved the console vocabulary — `say`, `step`, `note`, `warn`, `good`, `bad` — out of `herdr-loop-swarm.sh` into `lib/common.sh` so `lib/seating.sh` could speak it. The definitions were unconditional, and a sourced file replaces same-named functions in the caller.

Twenty-four test suites define a helper with one of those names; all twenty-four name it `bad`, and in every one it is the failure counter. Twelve of them source a library that reaches `lib/common.sh` *after* that definition — directly, or through `lib/arbiter.sh`, `briefs.sh`, `config.sh`, `headless.sh`, `lifecycle.sh` or `profile.sh`. From the merge on, each of those twelve ran the library's `bad()` instead: a failed assertion printed `✖` to stderr, `FAIL` never incremented, and the suite exited 0. Green forever, whatever the code did.

| Overridden (could not fail) | Kept its own (no later source reaching `common.sh`) |
|---|---|
| `test_arbiter`, `test_briefs`, `test_cli`, `test_cli_init`, `test_config`, `test_gate_hermetic`, `test_headless`, `test_profile`, `test_providers`, `test_quota`, `test_review_loop`, `test_worktree` | `test_ci_local`, `test_cli_doctor`, `test_cli_status`, `test_gh_sync`, `test_partition`, `test_pyenv`, `test_repo_state`, `test_standby`, `test_telemetry`, `test_tickets`, `test_worktree_sweep` |

How it was found: HYG-1's mutation harness reported a mutant as "survived" while its own log showed the failing assertion — printed with the library's `✖`, not the suite's `✗`. The same run showed that the defect had already hidden a real failure: HYG-1's new suite had reported `58 passed, 0 failed` while one of its cells was failing on every run (`$BASHPID` does not exist in bash 3.2).

No failure is known to have been masked in a merged result. The logs still in existence from the window — SEATMOD-1's gate run and the reaper-move regression runs — contain no `✖` line. That is a grep of two logs, not a property the gate had.

CI over the same window: the macOS leg of every run after 14:52 UTC on 2026-12-04 was cancelled with zero steps run (no runner assigned), including PR #197's own head-branch run. PR #197 was therefore verified by the Ubuntu leg and by a local `scripts/ci-local.sh --gnu-sim --strict` gate — which runs the suites inside a Linux container and skips the local run. The full suite on macOS/BSD userland under `/bin/bash` 3.2 had not been exercised for SEATMOD-1's change when it merged; this ticket's verification includes it.

## Done-Criteria

1. **`lib/common.sh` defines each of the six names only when the caller does not already have it** (`declare -F NAME || NAME() { … }`). A caller that defines its own after sourcing (`loop-bot-herd.sh:158-161`) still overrides.
2. **`tests/test_console_helpers.sh`** pins the contract in fresh `/bin/bash` processes: a caller's `bad()` survives a lib that reaches `common.sh` and still counts (the `test_config.sh` shape); survives a direct `source` (the `test_gate_hermetic.sh` shape); every name is kept, not only `bad`; a caller with nothing gets all six, with `bad()` on stderr; colors are the caller's under `set -u`; a later definition wins; `lib/seating.sh`'s `warn()` still resolves to the shared vocabulary.
3. **Negative control**: the same suite against the `lib/common.sh` on `main` at `4181a88` fails cells 1a, 1b, 2a and 3a — the defect reproduced, and the reason each cell exists.
4. **The twelve suites re-run with failures counting**, natively on macOS under `/bin/bash` 3.2 and in the GNU-sim gate — on this change's own tree, and again with HYG-1; and HYG-1's mutation harness (thirteen single-behavior mutants plus a green control) kills every mutant.

## Evidence as built (2026-12-04)

- `tests/test_console_helpers.sh`: 9 passed, 0 failed. Against the `lib/common.sh` of `main` at `4181a88`: 4 failed (1a, 1b, 2a, 3a), rc 1 — the defect reproduced.
- This change alone, on top of `main` (`0d1e50d`), both gates on that exact tree: native macOS `make test` 37/37 (340 s); GNU-sim gate 37/37 with lint at the pin (224 s); no `✖` line in either log. The twelve suites pass with their counters live — nothing had been masked.
- With HYG-1 on the same branch, re-gated on the committed HEAD: native macOS `make test` 38/38; GNU-sim gate 38/38 with lint at the pin.
- HYG-1's mutation harness: control green, 13 of 13 mutants caught, none survived.

## Verification Step

```bash
bash tests/test_console_helpers.sh
make check   # lint at the CI pin via scripts/ci-local.sh --gnu-sim --strict
```
