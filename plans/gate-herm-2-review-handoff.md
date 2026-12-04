# GATE-HERM-2 review handoff

## Context

The `ponytail-review` reviewed commit `c9fcf0d`, which adds
`maps/tickets/gate-herm-2-clean-gate-exec.md`. The review concerns the ticket
and the implementation it proposes. The proposed implementation has not been
started in this session.

The checkout was on `codex/orchestration-research-and-startup-hygiene` when
this handoff was written. The branch contains the startup fix, research,
startup design, and ticket commits. Check the current branch and working tree
before making changes.

## Tasks

### 1. Make the Python timeout fallback reachable

The ticket requires a Python fallback when neither `timeout` nor `gtimeout`
is available. The supervisor calls `resolve_timeout` before `gate_exec` in
`loop-bot-herd.sh` around line 311. The arbiter does the same in
`lib/arbiter.sh` around line 461. The current resolver in `lib/common.sh`
returns failure if both commands are missing, so those entry points never
reach a fallback implemented only inside `gate_exec`.

- [ ] Update the ticket to include the resolver and affected callers in its
  implementation scope and `owns` field, as appropriate.
- [ ] Specify a fallback that preserves bounded execution and the existing
  fail-closed behavior when no usable timeout mechanism exists.
- [ ] Require regression tests through the supervisor and arbiter entry
  points with both timeout commands unavailable. Check timeout exit status and
  verify that the suite actually starts. Cover failure when no timeout
  mechanism can be used.

### 2. Preserve the gate temporary-directory contract

Stampede's existing `gate_exec` takes `DIR TMPDIR SECONDS CMD` in
`lib/common.sh`. Its callers pass seat-specific or integration-specific
temporary directories. The reference implementation at
`/Users/hinchk/agent-army-advancement/agent-army/lib/common.sh` takes a
profile-file path in the second position and derives a `gate-tmp` directory
from it. A direct port changes the argument's meaning and can make gates use
the wrong directory or fail to load the intended profile.

- [ ] Specify a compatible interface that preserves each caller's temporary
  directory and identifies the profile explicitly.
- [ ] Update the ticket's ownership and acceptance criteria for any callers
  that must change.
- [ ] Require tests for simultaneous worker and integration gates using
  distinct temporary directories, plus profile and toolchain variable
  handling through the real callers.

### 3. Correct the background history

The ticket says commit `f3b61a3` introduced `gate_exec`. That commit changed
`tests/test_cli_doctor.sh` to scrub its environment. It did not introduce the
shared helper. GitHub issue #164 records both the environment leak and the
separate worktree-path issue.

- [ ] Find and cite the commit that introduced the shared gate helper.
- [ ] Correct the background so the doctor test fix and the shared gate-runner
  change are distinguishable. Preserve the issue's uncertainty about the
  original worktree-path failure.

## Completion

Update the ticket first so its scope and acceptance checks describe the
actual callers and contracts. If implementation is requested in the new
session, implement against the corrected ticket and run the focused tests and
repository checks. Report any failures and their causes.

The previous `make test` passed all 34 suites. `make check` stopped during
lint because the installed ShellCheck reported `SC2337` warnings on unchanged
code. The review itself made no code changes.
