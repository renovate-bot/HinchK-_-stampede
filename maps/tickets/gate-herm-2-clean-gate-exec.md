---
id: GATE-HERM-2
title: "Port clean_gate_exec hermetic test-suite execution engine (Issue #164 / ARB-HERM-1)"
type: wayfinder:defect
status: ready
assignee: arch-1-stampede
owns: lib/common.sh, tests/test_gate_hermetic.sh, docs/lib-guide.md
parent: maps/ticket-eligibility.md
requested_by: "HinchK (Option 1 kickoff approval 2026-11-12 / Issue #164)"
---

# GATE-HERM-2: Port clean_gate_exec hermetic test-suite execution engine

## Intended Outcome

Port the canonical `clean_gate_exec` hermetic test-runner engine from sibling repository `agent-army` into Stampede's `lib/common.sh`, guaranteeing zero ambient environment leaks (`env -i` isolation) and full toolchain support for suite gates, while updating `tests/test_gate_hermetic.sh` to pin the new hermetic invariants.

## Background

On 2026-11-07, Stampede experienced 5 false RED arbiter gates due to ambient environment leakage (`REPO_DIR`, `STATE_DIR`, `HERDR_*`, `PROJECT_SLUG`, etc.) into test suites like `tests/test_cli_doctor.sh` and `tests/test_frontier_launch.sh` (Issue #164).

While `gate_exec` was temporarily introduced in commit `f3b61a3` using `env -u`, selective unsetting (`env -u`) still leaks arbitrary ambient environment variables into test runners. The sibling repo `agent-army` solved this permanently with `clean_gate_exec`, which:
1. Runs under `env -i` with an explicit minimal allowlist: `PATH`, `HOME`, `CI=true`, and `TMPDIR`.
2. Selectively sources `TOOLCHAIN_VARS` from `profile.env` if present, filtering out hazardous swarm and orchestrator variables (`HERDR_*`, `REPO_DIR`, `STATE_DIR`, `CI`, `PATH`, `HOME`, `TMPDIR`, `PROJECT_SLUG*`, `SWARM_CONFIG_NAME*`, `STAMPEDE_CONFIG*`).
3. Uses a robust timeout fallback: `timeout` -> `gtimeout` -> Python fallback (`$PYTHON_BIN -c ...` exiting 124 on expiry).
4. Provides a backward-compatible alias `gate_exec() { clean_gate_exec "$@"; }`.
5. Exposes a direct CLI dispatcher `bash lib/common.sh gate <cwd> <profile_or_tmp> <timeout_sec> <test_cmd>`.

## Done-Criteria

1. **`lib/common.sh`**:
   - Implements `clean_gate_exec` with `env -i` isolation and explicit allowlist (`PATH`, `HOME`, `CI=true`, `TMPDIR`).
   - Sourced `TOOLCHAIN_VARS` from `profile.env` (either passed directly or derived from `gate-tmp` parent).
   - Python timeout fallback when `timeout`/`gtimeout` are absent.
   - Preserves `gate_exec` alias for existing callers.
   - Exposes CLI dispatch under `if [[ "${BASH_SOURCE[0]}" == "$0" ]]`.
2. **`tests/test_gate_hermetic.sh`**:
   - Asserts complete scrubbing of ambient untrusted environment variables.
   - Asserts `CI=true` and valid isolated `TMPDIR`.
   - Asserts `TOOLCHAIN_VARS` pass-through and forbidden token stripping.
   - Asserts timeout termination at deadline with rc 124.
   - Asserts missing directory exits 127 and error exit codes propagate.
   - Asserts CLI invocation `bash lib/common.sh gate ...`.
3. **`docs/lib-guide.md`**:
   - Documents `clean_gate_exec` in `lib/common.sh` public functions.
4. **Verification**:
   - `make lint` clean (0 ShellCheck warnings).
   - Hermetic test suite passing 100%.
