---
id: FAKE-1
title: "One fake herdr behind the herdr seam: tests/lib/fake_herdr.py, four suites on shims"
type: wayfinder:task
status: in_progress
assignee: arch
owns: tests/lib/fake_herdr.py, tests/test_frontier_launch.sh, tests/test_layout_engine.sh, tests/test_seat_fallback.sh, tests/test_seat_missing.sh, Makefile
---

# FAKE-1: one fake herdr behind the herdr seam

Architecture review 2026-12-04, candidate 1 (top recommendation).

## Intended Outcome

Every suite that boots the swarm through herdr runs the same fake. One module holds the model; suites differ only by environment toggles and seeded state. A new herdr verb costs one edit, and no suite can ever again assert against fake behavior real herdr does not have.

## Background

Four suites embedded ~100-line python fakes that drifted apart:

- monotonic pane ids (closed ids never reused) existed in the two seat suites only; `test_frontier_launch.sh` derived ids from `len(panes)`, so a recycling scenario there would silently reuse a live pane's id;
- `pane close` (kills bound agents) and the readiness rules for `agent wait` / `pane wait-output` (pending never settles) existed only in the seat suites;
- `test_layout_engine.sh` carried a third id scheme (`next_pane` in state);
- launch-failure injection was hardcoded per suite (fallback: opencode always fails; missing: name-prefix refuse) instead of toggles.

## Done-Criteria

1. **`tests/lib/fake_herdr.py`** — the superset fake: workspaces/tabs/panes/agents state, monotonic `next_pane` ids, close-kills-bound-agents, pending/blocked never settles (`agent wait`, `pane wait-output`), and every behavior difference as a documented env toggle (`FAKE_HERDR_REFUSE`, `FAKE_HERDR_REFUSE_KIND`, `FAKE_HERDR_PEND`, `FAKE_HERDR_FAIL_LIST`, `FAKE_HERDR_FAIL_WAIT`, `FAKE_HERDR_PANE_TEXT`, `FAKE_HERDR_WATCH_NOTE`).
2. **Four suites rewired**: each `make_env` writes a three-line `bin/herdr` shim (`exec python3 "$ROOT/tests/lib/fake_herdr.py" "$@"`) and drops its embedded heredoc. Scenario logic and assertions unchanged. `test_layout_engine.sh`'s 15-line geometry stub (canned `pane layout` rects for pure layout assertions) stays — it serves the layout-engine unit seam, not the swarm seam.
3. **Makefile**: the fake joins the `py_compile` list, so a syntax slip fails lint, not a suite at 2 a.m.
4. **Verification**: each suite green individually after its rewire; `make test` 35/35; `scripts/ci-local.sh --gnu-sim --strict` rc=0.

## Verification Step

```bash
bash tests/test_seat_missing.sh && bash tests/test_seat_fallback.sh \
  && bash tests/test_frontier_launch.sh && bash tests/test_layout_engine.sh
make check   # lint at the CI pin via scripts/ci-local.sh --gnu-sim --strict
```
