#!/usr/bin/env bash
set -euo pipefail
# tests/test_seating.sh — lib/seating.sh unit suite (SEATMOD-1)
#
# Drives seat_boot directly at the module seam: the SEAT_* env contract in,
# the SEAT_BOOT_* outputs and the two accumulators out, with the shared
# fake herdr (FAKE-1) as the pane/agent world and provider stubs on PATH.
# The end-to-end twins of these cells (full boots through the real script)
# live in tests/test_seat_fallback.sh and tests/test_seat_missing.sh; this
# suite pins the module contract itself:
#   A  absent        → split right of anchor, launched, ledgered
#   B  present+live  → carried forward, no split, no start
#   C  present+dead  → recycled (close+re-split) and relaunched
#   D  present+pending past grace → recycled and relaunched
#   E  query-failed  → fatal, operator review, no teardown
#   F  no healthy provider → fatal
#   G  primary kind refuses → fallback kind seated + seat.fallback telemetry
#   H  every start refused → fatal, this boot's pane torn down
#   I  registered without a pane → rc 1, no ledger line
#   J  absent+isolated → worktree provisioned, ledger isolated=true
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mod_env() { # fresh target repo + sourced module + env contract + seeded fake
  SEAT_CELL=$(mktemp -d)
  local target="$SEAT_CELL/target"
  mkdir -p "$target" "$SEAT_CELL/bin" "$target/.herdr-swarm/briefs" "$target/.herdr-swarm/traces"
  git -C "$target" init -q
  printf 'test:\n\t@true\n' > "$target/Makefile"
  printf '.herdr-swarm/\n' > "$target/.gitignore"
  git -C "$target" add Makefile .gitignore
  git -C "$target" -c user.name=Test -c user.email=t@example.com commit -qm initial
  printf 'standing brief\n' > "$target/.herdr-swarm/briefs/seat.md"

  printf '#!/bin/sh\nexec python3 "%s" "$@"\n' "$ROOT/tests/lib/fake_herdr.py" > "$SEAT_CELL/bin/herdr"
  chmod +x "$SEAT_CELL/bin/herdr"
  local kind
  for kind in agy claude; do
    printf '#!/bin/sh\n[ "$1" = --version ] && echo fake-%s\n' "$kind" > "$SEAT_CELL/bin/$kind"
    chmod +x "$SEAT_CELL/bin/$kind"
  done
  PATH="$SEAT_CELL/bin:$PATH"
  export PATH
  unset FAKE_HERDR_REFUSE FAKE_HERDR_REFUSE_KIND FAKE_HERDR_PEND FAKE_HERDR_FAIL_LIST
  export FAKE_HERDR_STATE="$SEAT_CELL/herdr-state.json" FAKE_HERDR_LOG="$SEAT_CELL/herdr-calls.jsonl"
  # Seed the world the module expects the boot to have resolved: one tab and
  # its anchor pane p1 (tab_by_label's job in the real boot).
  python3 - "$FAKE_HERDR_STATE" "$target" <<'PY'
import json, sys
state = {'workspaces': [{'workspace_id': 'w1'}],
         'tabs': [{'tab_id': 't1', 'workspace_id': 'w1'}],
         'panes': [{'pane_id': 'p1', 'tab_id': 't1', 'cwd': sys.argv[2]}],
         'agents': [], 'next_pane': 2}
json.dump(state, open(sys.argv[1], 'w'))
PY

  cd "$target"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/common.sh"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/lifecycle.sh"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/briefs.sh"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/worktree.sh"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/providers.sh"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/layout_engine.sh"
  # shellcheck disable=SC1091  # sourced libs under test
  source "$ROOT/lib/seating.sh"

  # The module's env contract (lib/seating.sh header): boot bindings + the
  # config-emitted seat vars, defined here directly instead of via config.sh.
  export PROJECT_SLUG=slug SESSION_ID=sess-seatmod WS_ID=w1
  export TRACE_DIR_PATH="$PWD/.herdr-swarm/traces"
  export PYTHON_BIN=python3 LIB_DIR="$ROOT/lib" SCRIPT_DIR="$ROOT"
  # Fast cells: no launch retries, no health re-asks, a 300ms grace.
  export SEAT_START_RETRIES=0 SEAT_LAUNCH_PENDING_GRACE_MS=300
  SEAT_NAME_w1=arch-one
  SEAT_KIND_w1=agy
  SEAT_KINDS_w1=agy
  SEAT_MODEL_w1=
  SEAT_BRIEF_w1="briefs/seat.md"
  # The contract, asserted once: every var seat_boot reads by indirection
  # is set before the cell runs (the model may legitimately be empty).
  : "${SEAT_NAME_w1:?}" "${SEAT_KIND_w1:?}" "${SEAT_KINDS_w1:?}" "${SEAT_MODEL_w1-}" "${SEAT_BRIEF_w1:?}" "${SEAT_WORKTREE_w1-}"
  unset SEAT_WORKTREE_w1
  SEAT_LEDGER=""
  SEAT_PANES_THIS_BOOT=""
  ANCHOR=p1
}

seed_agent() { # PANE_ID PENDING — pre-register the seat's agent in the fake
  python3 - "$FAKE_HERDR_STATE" "$SEAT_NAME_w1" "$PWD" "$1" "$2" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
pane = sys.argv[4]
if pane and not any(p['pane_id'] == pane for p in state['panes']):
    state['panes'].append({'pane_id': pane, 'tab_id': 't1', 'cwd': sys.argv[3]})
agent = {'name': sys.argv[2], 'agent': 'agy', 'pane_id': pane,
         'agent_status': 'idle', 'cwd': sys.argv[3]}
if sys.argv[5] == 'yes':
    agent['agent_status'] = 'blocked'
    agent['launch_pending'] = True
state['agents'].append(agent)
json.dump(state, open(sys.argv[1], 'w'))
PY
}

fatal_cell() { # -- run seat_boot in a subshell; prints rc, log at $SEAT_CELL/out
  set +e
  ( seat_boot w1 "$ANCHOR" 0 '' ) > "$SEAT_CELL/out" 2>&1
  SEAT_RC=$?
  set -e
}

echo '==> A: absent seat — split right of the anchor, launched, ledgered'
mod_env
seat_boot w1 "$ANCHOR" 0 ''
python3 - "$SEAT_LEDGER" "$PWD" "$SEAT_PANES_THIS_BOOT" "$SEAT_NAME_w1" <<'PY'
import json, sys
assert sys.argv[4] == 'arch-one'
# Outputs: a fresh pane from the split, kind resolved, split flagged.
# (SEAT_BOOT_PANE / SEAT_BOOT_KIND / SEAT_BOOT_SPLIT are asserted by the
# caller below — python here owns the ledger + accumulator contracts.)
lines = [l for l in sys.argv[1].splitlines() if l]
assert len(lines) == 1, lines
entry = json.loads(lines[0])
assert entry['name'] == 'arch-one' and entry['kind'] == 'agy', entry
assert entry['worktree_dir'] == sys.argv[2] and entry['branch'], entry
assert entry['isolated'] is False and entry['agentless'] is False, entry
panes = [l for l in sys.argv[3].splitlines() if l]
assert panes == [f"arch-one\t{entry['pane']}"], panes
print('A: ledger + teardown list OK', entry['pane'])
PY
[[ -n "$SEAT_BOOT_PANE" && "$SEAT_BOOT_PANE" != "$ANCHOR" ]] || { echo 'A: no fresh pane' >&2; exit 1; }
(( SEAT_BOOT_SPLIT == 1 )) || { echo 'A: split not flagged' >&2; exit 1; }
[[ "$SEAT_BOOT_KIND" == agy ]] || { echo 'A: kind not resolved' >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" <<'PY'
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
starts = [c for c in calls if c[:2] == ['agent', 'start']]
assert len(starts) == 1 and starts[0][2] == 'arch-one', starts
assert any(c[:2] == ['pane', 'split'] for c in calls), calls
PY

echo '==> B: present + live pane — carried forward, no split, no start'
mod_env
seed_agent p9 no
seat_boot w1 "$ANCHOR" 0 ''
[[ "$SEAT_BOOT_PANE" == p9 ]] || { echo "B: pane is $SEAT_BOOT_PANE" >&2; exit 1; }
(( SEAT_BOOT_SPLIT == 0 )) || { echo 'B: carried seat must not flag a split' >&2; exit 1; }
[[ -z "$SEAT_PANES_THIS_BOOT" ]] || { echo 'B: teardown list must stay empty' >&2; exit 1; }
python3 - "$SEAT_LEDGER" "$FAKE_HERDR_LOG" <<'PY'
import json, sys
lines = [l for l in sys.argv[1].splitlines() if l]
assert len(lines) == 1 and json.loads(lines[0])['pane'] == 'p9', lines
calls = [json.loads(l) for l in open(sys.argv[2])]
assert not [c for c in calls if c[:2] == ['agent', 'start']], calls
assert not [c for c in calls if c[:2] == ['pane', 'split']], calls
PY

echo '==> C: present + dead pane — recycled (close + re-split) and relaunched'
mod_env
python3 - "$FAKE_HERDR_STATE" "$SEAT_NAME_w1" "$PWD" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
# Registered on p9, but p9 does not exist in the pane list.
state['agents'].append({'name': sys.argv[2], 'agent': 'agy', 'pane_id': 'p9',
                        'agent_status': 'idle', 'cwd': sys.argv[3]})
json.dump(state, open(sys.argv[1], 'w'))
PY
seat_boot w1 "$ANCHOR" 0 ''
python3 - "$SEAT_LEDGER" "$FAKE_HERDR_LOG" <<'PY'
import json, sys
lines = [l for l in sys.argv[1].splitlines() if l]
assert len(lines) == 1, lines
entry = json.loads(lines[0])
assert entry['pane'] and entry['pane'] != 'p9', entry
calls = [json.loads(l) for l in open(sys.argv[2])]
closes = [c for c in calls if c[:2] == ['pane', 'close']]
assert closes and closes[-1][2] == 'p9', closes  # the dead pane was released
assert any(c[:2] == ['pane', 'split'] for c in calls), calls
assert any(c[:2] == ['agent', 'start'] for c in calls), calls
PY
# A recycle is not a fresh split: the tab-split flag stays down (the boot's
# anchor cleanup keys off fresh splits only).
(( SEAT_BOOT_SPLIT == 0 )) || { echo 'C: recycle must not flag a split' >&2; exit 1; }

echo '==> D: pending past the grace — recycled and relaunched'
mod_env
seed_agent p9 yes
seat_boot w1 "$ANCHOR" 0 ''
python3 - "$SEAT_LEDGER" "$FAKE_HERDR_LOG" <<'PY'
import json, sys
lines = [l for l in sys.argv[1].splitlines() if l]
entry = json.loads(lines[0])
assert entry['pane'] and entry['pane'] != 'p9', entry
calls = [json.loads(l) for l in open(sys.argv[2])]
closes = [c for c in calls if c[:2] == ['pane', 'close']]
assert closes and closes[-1][2] == 'p9', closes
assert any(c[:2] == ['pane', 'split'] for c in calls), calls
assert any(c[:2] == ['agent', 'start'] for c in calls), calls
PY

echo '==> E: query-failed — fatal, operator review, nothing torn down'
mod_env
export FAKE_HERDR_FAIL_LIST=1
fatal_cell
[[ "$SEAT_RC" -eq 1 ]] || { echo "E: rc=$SEAT_RC" >&2; exit 1; }
grep -q 'FATAL: arch-one was not seated' "$SEAT_CELL/out" || { tail -20 "$SEAT_CELL/out" >&2; exit 1; }
grep -q 'cannot establish whether the seat is registered (operator review)' "$SEAT_CELL/out"
grep -q 'No panes were created this boot; nothing to tear down' "$SEAT_CELL/out"

echo '==> F: no healthy provider — fatal'
mod_env
SEAT_KINDS_w1=nosuchkind
fatal_cell
[[ "$SEAT_RC" -eq 1 ]] || { echo "F: rc=$SEAT_RC" >&2; exit 1; }
grep -q 'no healthy provider in \[nosuchkind\]' "$SEAT_CELL/out" || { tail -20 "$SEAT_CELL/out" >&2; exit 1; }

echo '==> G: primary kind refuses — fallback seated, telemetry recorded'
mod_env
SEAT_KINDS_w1='agy claude'
export FAKE_HERDR_REFUSE_KIND=agy
seat_boot w1 "$ANCHOR" 0 ''
[[ "$SEAT_BOOT_KIND" == claude ]] || { echo "G: seated kind is $SEAT_BOOT_KIND" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" "$PWD/.herdr-swarm/traces" <<'PY'
import json, sys
from pathlib import Path
calls = [json.loads(l) for l in open(sys.argv[1])]
starts = [c for c in calls if c[:2] == ['agent', 'start'] and c[2] == 'arch-one']
kinds = [s[s.index('--kind') + 1] for s in starts]
assert kinds == ['agy', 'claude'], starts
# The primary's model never travels to the fallback launch.
assert '--model' not in starts[1], starts[1]
events = [json.loads(l) for t in Path(sys.argv[2]).glob('*.jsonl') for l in t.read_text().splitlines()]
fb = [e for e in events if e.get('event_type') == 'seat.fallback']
assert len(fb) == 1, events
p = fb[0].get('payload') or {}
assert (p.get('wanted'), p.get('used'), p.get('reason')) == ('agy', 'claude', 'launch_failed'), p
PY

echo '==> H: every start refused — fatal, this boot pane torn down'
mod_env
SEAT_KINDS_w1='agy claude'
export FAKE_HERDR_REFUSE=arch-
fatal_cell
[[ "$SEAT_RC" -eq 1 ]] || { echo "H: rc=$SEAT_RC" >&2; exit 1; }
grep -q 'torn down (created this boot): arch-one' "$SEAT_CELL/out" || { tail -20 "$SEAT_CELL/out" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" <<'PY'
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
# retries=0: exactly one split (the seat pane) and exactly one close (the
# fatal teardown releasing it) — nothing else opened or closed panes.
assert len([c for c in calls if c[:2] == ['pane', 'split']]) == 1, calls
assert len([c for c in calls if c[:2] == ['pane', 'close']]) == 1, calls
PY

echo '==> I: registered without a pane — rc 1, no ledger line'
mod_env
seed_agent '' no
set +e
seat_boot w1 "$ANCHOR" 0 ''
SEAT_RC=$?
set -e
[[ "$SEAT_RC" -eq 1 ]] || { echo "I: rc=$SEAT_RC" >&2; exit 1; }
[[ -z "$SEAT_BOOT_PANE" ]] || { echo "I: pane is $SEAT_BOOT_PANE" >&2; exit 1; }
[[ -z "$SEAT_LEDGER" && -z "$SEAT_PANES_THIS_BOOT" ]] || { echo 'I: ledger/teardown must stay empty' >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" <<'PY'
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
assert not [c for c in calls if c[:2] == ['agent', 'start']], calls
assert not [c for c in calls if c[:2] == ['pane', 'split']], calls
PY

echo '==> J: absent + isolated — worktree provisioned, ledger isolated=true'
mod_env
SEAT_WORKTREE_w1=1
seat_boot w1 "$ANCHOR" 0 ''
python3 - "$SEAT_LEDGER" "$PWD" <<'PY'
import json, sys
lines = [l for l in sys.argv[1].splitlines() if l]
assert len(lines) == 1, lines
entry = json.loads(lines[0])
assert entry['isolated'] is True, entry
assert entry['worktree_dir'] != sys.argv[2], entry
from pathlib import Path
assert Path(entry['worktree_dir']).is_dir(), entry
PY
git worktree list --porcelain | grep -q 'locked.*seated: arch-one' \
  || { echo 'J: worktree not locked as seated' >&2; git worktree list --porcelain >&2; exit 1; }

printf 'test_seating: PASS\n'
