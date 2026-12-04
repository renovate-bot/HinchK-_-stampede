---
id: GATE-HERM-2
title: "Port clean_gate_exec hermetic test-suite execution engine (Issue #164 / ARB-HERM-1)"
type: wayfinder:defect
status: resolved
assignee: arch-1-stampede
owns: lib/common.sh, lib/gate_timeout.py, loop-bot-herd.sh, lib/arbiter.sh, tests/test_gate_hermetic.sh, tests/test_arbiter.sh, tests/test_async_gate.sh, docs/lib-guide.md, CHANGELOG.md, Makefile
parent: maps/ticket-eligibility.md
requested_by: "HinchK (Option 1 kickoff approval 2026-11-12 / Issue #164)"
---

# GATE-HERM-2: Port clean_gate_exec hermetic test-suite execution engine

## Intended Outcome

Port the guarantees of sibling repo `agent-army`'s `clean_gate_exec` onto the `gate_exec` contract Stampede's
gate call sites already use: the suite sees an explicit allowlist instead of everything `env -u` failed to name,
a gate stays bounded on a host with no `timeout(1)`, and a project can pass toolchain variables through its
profile. No call site changes the temp directory or the command it passes today.

## Background

Between 2026-11-07 00:46 and 02:19 UTC the arbiter gate went RED five times. Each one traces to a suite that was
not hermetic inside the arbiter's pane or worktree, not to a product defect (Issue #164). Two were
`tests/test_cli_doctor.sh`: an ambient `REPO_DIR` pointed it at the live seat ledger. The other three were
`tests/test_frontier_launch.sh`. The issue attributes those to the gate worktree's own path
(`worktrees/arbiter-<slug>`), which an assertion matched as the substring "arbiter", by inference from the fix
commit's title and the gate logs. That cause was never reproduced.

The fixes came in two kinds:

- Per-suite. `f3b61a3` (2026-11-06, EHS-10) made `tests/test_cli_doctor.sh` unset the ambient swarm context
  itself. `e1d09b9` (same day) narrowed the frontier-launch assertion. Neither touched the runner.
- Shared runner. `ec78b64` (2026-11-07, #164) introduced `gate_exec` in `lib/common.sh`, wired it into the
  arbiter drain and both supervisor gate paths, and moved the gate worktree to `worktrees/integration-<slug>`.
  `748ffed` (same day, #164) added a sibling helper, `gate_env`, with the wider scrub: `PROJECT_SLUG`,
  `SWARM_CONFIG_NAME`, `STAMPEDE_CONFIG*`. Merge `182319a` folded it into `gate_exec`.

Neither per-suite commit is in the current history. The doctor suite has no scrub of its own (its last change on
this line is 2026-10-13), and the frontier-launch assertion is the hunk `748ffed` re-landed from the discarded
`e1d09b9`. The runner is the only thing keeping those suites hermetic.

`gate_exec` selects what to remove (`env -u`), so every ambient variable it does not name still reaches the
suite. It also needs a GNU `timeout(1)`, so a host without coreutils cannot gate at all (DOG-15). Sibling repo
`agent-army` replaced both limits with `clean_gate_exec <cwd> <profile_env_file> <timeout_sec> <test_cmd>`:

1. Runs under `env -i` with an explicit allowlist: `PATH`, `HOME`, `CI=true`, and `TMPDIR`.
2. Passes the variables named by `TOOLCHAIN_VARS` in the profile and drops the hazardous ones.
3. Bounds the run with `timeout` → `gtimeout` → a Python fallback that exits 124 on expiry.
4. Keeps `gate_exec() { clean_gate_exec "$@"; }` so existing callers keep working.
5. Dispatches from the command line.

## Scope: what a direct port would break

The reference and Stampede disagree on two contracts, and both matter to every gate.

| Call site | Function | `TMPDIR` passed today | When no bound can be applied |
|---|---|---|---|
| supervisor, async | `gate_spawn` (`loop-bot-herd.sh`) | `${STATE_DIR}/gate-tmp/<seat>` | spawns nothing; the verdict is re-harvested |
| supervisor, base | `_base_is_red` (`loop-bot-herd.sh`) | `${STATE_DIR}/gate-tmp/base` | attributes nothing (`return 1`) |
| supervisor, inline | `harvest_verdicts` (`loop-bot-herd.sh`) | `${STATE_DIR}/gate-tmp/<seat>` | skips the verdict (`continue`) |
| arbiter | `_arb_integrate` (`lib/arbiter.sh`) | `${ARB_STATE}/gate-tmp/integration` | gate undetermined; record stays queued, ref unmoved |

1. **Argument 2 is the temp directory, not a profile.** The reference reads it as a profile *file* and derives
   `TMPDIR` as `dirname <arg>/gate-tmp`. Copied as-is, every gate in the table would land in one shared
   `…/gate-tmp/gate-tmp`, two gates could share a temp directory, and no profile would ever load, because the
   argument is a directory.
2. **The bound is resolved before the runner, outside it.** The reference picks `timeout`, then `gtimeout`, then
   Python inside the runner. Stampede's call sites call `resolve_timeout` first and stop when it fails, so a
   fallback that lives only inside `gate_exec` is never reached.

`resolve_timeout` itself must not learn the fallback. `headless_spawn` runs `"$TIMEOUT_BIN" -k <grace> <secs> …`,
`lib/providers.sh` runs the binary directly, and preflight reports its path. A resolver that succeeded through
Python would hand those three an unset or unusable `TIMEOUT_BIN`.

## Design

### `gate_exec DIR TMPDIR SECONDS CMD [PROFILE]`

- Arguments 1-4 keep their order and meaning. `TMPDIR` is the suite's temp directory exactly as passed. Nothing
  is derived from it, and each caller keeps creating it before the call.
- `PROFILE` (new, optional) is the path to the project's profile file. Omitted means no toolchain variable
  passes. A path that does not exist is treated as no profile, with one line in the gate log.
- The suite still runs as `sh -c "$CMD"` after `cd "$DIR" || exit 127`. The arbiter's exit-code reasons,
  including dash's exit 2 for a missing script, are defined against `sh`, not `bash`.
- Exit codes do not change: 124 expired, 125 runner failure, 126/127 cannot execute or not found, 128+N signal.
- The command-line dispatcher takes the same positions:
  `bash lib/common.sh gate DIR TMPDIR SECONDS CMD [PROFILE]`.
- Who passes the profile:
  - The supervisor's three sites pass `$PROFILE_ENV` (`${REPO_DIR}/.herdr-swarm/profile.env`).
  - The supervisor's drain invocation passes `PROFILE_ENV` to the arbiter next to the `TEST_CMD` it already
    passes. A standalone `bash lib/arbiter.sh drain` defaults to `${REPO_DIR}/.herdr-swarm/profile.env`.
  - Worker and integration gates must read the same profile. Otherwise a toolchain variable can carry a tree
    through the worker gate and fail it at integration.

### What the suite sees

- Exactly `PATH`, `HOME`, `CI=true` and `TMPDIR`, plus the profile's approved toolchain variables. Nothing else
  from the caller's environment: not the variables today's `env -u` names, and not the ones it misses
  (`LANG`, `PYTHON_BIN`, `GIT_*`, `TERM`).
- `TOOLCHAIN_VARS` in the profile is a space-separated list of tokens. A bare `NAME` passes the value the
  profile assigns it, else the caller's. `NAME=value` passes the literal.
- A token is dropped when its name is `PATH`, `HOME`, `TMPDIR`, `CI`, `REPO_DIR` or `STATE_DIR`, or matches
  `PROJECT_SLUG*`, `SWARM_CONFIG_NAME*`, `STAMPEDE_CONFIG*` or `HERDR_*`. A token that is not a shell
  identifier (`[A-Za-z_][A-Za-z0-9_]*`) is dropped too. That check is what keeps a stray token from becoming
  an `env` option.
- The gate log names the profile and the variables it passed, so a RED caused by a missing variable can be
  diagnosed. This port tightens by design: a suite that passed only on an unlisted ambient variable goes RED
  until the profile lists it.
- `lib/profile.sh` does not write `TOOLCHAIN_VARS` and is not changed here. Default tokens are a follow-up.

### A bound without coreutils

New `resolve_gate_timeout` in `lib/common.sh`. The four call sites call it in place of `resolve_timeout`,
immediately before `gate_exec`, as they do today. In order:

1. `TIMEOUT_BIN` is set: strict, exactly as `resolve_timeout` treats it. Used when runnable, otherwise failure
   with no probe and no fallback. `tests/test_arbiter.sh` pins this at the arbiter.
2. `timeout`, then `gtimeout`, through the existing capability probe.
3. The interpreter `resolve_python` picks (`lib/pyenv.sh`, never a bare `python3`, DOG-1) running
   `lib/gate_timeout.py`.
4. Otherwise a remedy naming all three on stderr, and return 1.

On success it exports what `gate_exec` needs, so it works from `gate_spawn`'s background subshell.
`resolve_timeout` keeps its present contract and messages.

`lib/gate_timeout.py` wraps the scrubbed command: it starts `env -i … sh -c "$CMD"` as its child, so the
interpreter runs in the caller's environment and only the suite sees the allowlist. The reference's fallback
(`subprocess.run(..., timeout=N)`) is not enough as written. It kills the direct child only, and
`sys.exit(returncode)` turns a signal death into 256-N. The runner must match GNU `timeout(1)` where the callers
observe it:

- **Expiry.** The suite starts in its own process group. Signal the group with TERM, then KILL after 5 s (the
  headless spawn's grace), so a TERM-trapping suite cannot outlive the deadline. Exit 124. This is stricter than
  bare `timeout N`, which waits forever on a TERM-trapping suite.
- **Otherwise.** The suite's own exit status. A suite killed by signal N exits 128+N.
- **Forwarding.** The suite is in its own process group, so a signal aimed at the gate (Ctrl-C on the inline
  path) reaches the runner, not the suite. TERM, INT and HUP received by the runner go to that group before the
  runner exits.
- **Runner failure.** A status of its own, never 0 and never the suite's.

Fail-closed behaviour does not change. When step 4 fails, each site does what the table's last column says.
Only the reason text changes, to name Python.

## Done-Criteria

1. **`lib/common.sh`**: `gate_exec` and `resolve_gate_timeout` as designed, with the contract comments above
   both. `resolve_timeout` unchanged. The dispatcher with the same argument positions.
2. **`lib/gate_timeout.py`**: the runner contract, added to the `make lint` `py_compile` list.
3. **`loop-bot-herd.sh`**: `gate_spawn`, `_base_is_red` and the inline path in `harvest_verdicts` call
   `resolve_gate_timeout` and pass `$PROFILE_ENV`. The drain invocation passes `PROFILE_ENV`.
4. **`lib/arbiter.sh`**: `_arb_integrate` likewise, with the profile binding above.
5. **Hiding the binaries must be real.** Prepending a directory does not hide `/usr/bin/timeout` on Linux. Build
   a fixture directory of symlinks to every executable on the real `PATH` except `timeout` and `gtimeout`,
   export it as the whole `PATH`, and assert inside the fixture that `command -v` finds neither. "Hidden" below
   means that, with `TIMEOUT_BIN` unset.
6. **`tests/test_gate_hermetic.sh`**, rewritten. It must not skip when `timeout(1)` is missing.
   - Allowlist: ambient `REPO_DIR`, `STATE_DIR`, `PROJECT_SLUG`, `SWARM_CONFIG_NAME`, `STAMPEDE_CONFIG_X`,
     `HERDR_PANE_ID` and an unrelated `KEEP_ME` are all absent. `PATH`, `HOME`, `CI=true` and `TMPDIR` are set.
   - Kept from today: the cwd is `DIR`, a missing `DIR` exits 127, the suite's exit code propagates.
   - Temp directory: the suite sees exactly the `TMPDIR` passed. Two calls with different directories do not
     share one, and neither directory's parent gains a `gate-tmp` entry.
   - Profile: without `PROFILE` nothing passes. With one, a bare token resolves from the profile, a
     `NAME=value` token passes the literal, an undefined bare token is absent, and a denied or malformed token
     is dropped.
   - Runner, with both binaries hidden: the suite starts and its status propagates. An over-deadline suite exits
     124 and leaves nothing running, including a grandchild it spawned. A TERM-trapping suite still ends.
     `kill -9 $$` in the suite gives 137. A TERM to the runner ends the suite.
   - Strict and empty: `TIMEOUT_BIN=/nonexistent` fails without starting the suite. Binaries hidden and
     `PYTHON_BIN=/nonexistent` fails with a remedy without starting the suite.
   - The dispatcher gives the same results as the function.
7. **`tests/test_async_gate.sh`** (supervisor) and **`tests/test_arbiter.sh`** (arbiter), with both binaries
   hidden:
   - The suite actually starts through each entry point: a marker the suite writes exists, and the path records
     the green verdict it records today (`gate_spawn` then `gate_reap`, the inline path in `harvest_verdicts`,
     `arbiter_drain`).
   - Timeout through the fallback: the arbiter records `undetermined` with exit code 124 and leaves the ref
     unmoved.
   - Nothing usable (binaries hidden and `PYTHON_BIN=/nonexistent`): the supervisor records no RED and defers
     the verdict. The arbiter leaves the record queued with no exit code and the ref unmoved.
   - An explicit `TIMEOUT_BIN=/nonexistent` still leaves the arbiter's record queued, though Python is
     available.
   - A worker gate and an integration gate run at the same time and each records the `TMPDIR` it was given. The
     two are the table's paths and they differ.
   - A profile with `TOOLCHAIN_VARS` carries a profile-assigned variable and a literal into both the worker and
     the integration gate. A denied token does not pass. `REPO_DIR` is absent in both.
   - Both suites' "cannot run, no runnable timeout(1)" preconditions move to `resolve_gate_timeout`, so they run
     on a host without coreutils.
8. **`docs/lib-guide.md`**: the `gate_exec` signature, `resolve_gate_timeout` and the `lib/gate_timeout.py`
   module. **`CHANGELOG.md`**: an entry under Unreleased.
9. **Verification**: the step below passes.

## Verification Step

```bash
bash tests/test_gate_hermetic.sh
bash tests/test_async_gate.sh
bash tests/test_arbiter.sh
# This repo's own suite through the new gate. The 35 suites passed under the bare allowlist
# (2026-12-04 at 5a80fe0: env -i PATH="$PATH" HOME="$HOME" CI=true TMPDIR=<scratch> sh -c 'make test'
# printed "All suites green (35)") — but that pre-check scrubbed one level up, before the port
# existed, so it does not acquit the suites: the port's own full run went RED on
# tests/test_queue_writes.sh, whose FIFO hand-off paths reached the gated command through the
# environment until 680ed94 rewrote the suite to write them into the command. A failure here can
# belong to a suite; judge each RED on its own evidence.
bash lib/common.sh gate "$PWD" "$(mktemp -d)" 1800 'make test'
make check
```

Judge `make lint` at the CI pin, shellcheck v0.11.0. A newer local build (0.12.0 on this machine) stops it with
11 `SC2337` findings on unchanged code, counted at 5a80fe0 before `make lint` reaches the test files.

## Resolution

- **Landed on main**: PR [#189](https://github.com/HinchK/stampede/pull/189) (merge `e5d9e2a`, implementation commit `680ed94`, 2026-12-04), built in-session on branch `gate-herm-2/clean-gate-exec`, branch and worktree deleted after merge.
- **Verification** (from the `680ed94` record): `test_gate_hermetic` 41/41, `test_arbiter` 165/165, `test_async_gate` 142/142, and the full run `bash lib/common.sh gate "$PWD" <tmp> 1800 'make test'` printed "All suites green (35)" twice — under GNU `timeout` (295 s), and with `timeout`/`gtimeout` hidden so `lib/gate_timeout.py` carried the bound (313 s). Lint clean with `SC2337` excluded (new in local shellcheck 0.12.0; CI pins v0.11.0).
- **One RED belonged to a suite, not the port**: `tests/test_queue_writes.sh` passed its FIFO hand-off paths to the gated command through the environment; `680ed94` rewrote the suite to write them into the command (the suite's own comment records the contract). The Verification Step's pre-check note above is corrected on this point.
- **Follow-ups left open**, to be ticketed separately: the GNU path runs `timeout N` without `-k`, so a TERM-trapping suite is only force-killed under the Python runner; `TOOLCHAIN_VARS` interaction with `TIMEOUT_BIN` / `GATE_TIMEOUT_*` / `PYTHON_BIN`; a cosmetic `Terminated` line in the arbiter's gate log; preflight still requires `timeout(1)`, so stock macOS cannot start the launcher.
