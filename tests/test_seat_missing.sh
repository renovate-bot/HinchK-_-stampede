#!/usr/bin/env bash
set -euo pipefail
# tests/test_seat_missing.sh — missing-seat visibility (D4)
#
# A seat whose launch fails on every chain kind never reaches the ledger,
# and a verify that only checks ledger seats cannot see it. Two scenarios:
#   A. a broken ARCH seat (critical) — up -m b must fail closed with a
#      failed-seat summary and must NOT emit a healthy swarm_ready event.
#   B. a broken docs seat (non-critical) — up stops before the swarm is
#      marked ready and tells the operator how to fix it. A skipped seat
#      is a stopped launch in every mode.
ROOT=$(cd "$(dirname "$0")/.." && pwd)

make_env() { # REFUSE_PREFIX -> sets ENV_DIR (bin stubs + fresh target)
  unset FAKE_HERDR_REFUSE FAKE_HERDR_PEND FAKE_HERDR_PANE_TEXT FAKE_HERDR_FAIL_LIST \
        SEED_PENDING SEAT_LAUNCH_PENDING_GRACE_MS
  ENV_DIR=$(mktemp -d)
  local target="$ENV_DIR/fresh project"
  mkdir -p "$target" "$ENV_DIR/bin"
  git -C "$target" init -q
  printf 'test:\n\t@true\n' > "$target/Makefile"
  git -C "$target" add Makefile
  git -C "$target" -c user.name=Test -c user.email=test@example.com commit -qm initial

  cat > "$ENV_DIR/bin/herdr" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
state_path = Path(os.environ['FAKE_HERDR_STATE'])
state = json.loads(state_path.read_text()) if state_path.exists() else {'workspaces': [], 'tabs': [], 'panes': [], 'agents': []}
a = sys.argv[1:]
with Path(os.environ['FAKE_HERDR_LOG']).open('a') as log:
    log.write(json.dumps(a) + '\n')
def option(flag, default=''):
    return a[a.index(flag) + 1] if flag in a else default
def emit(value):
    state_path.write_text(json.dumps(state))
    print(json.dumps({'result': value}))
def pane():
    # Monotonic: a closed pane's id is never reused (SEAT-1 recycling).
    if 'seq' not in state: state['seq'] = len(state['panes'])
    state['seq'] = state['seq'] + 1
    return f'w1:p{state["seq"]}'
if a[:2] == ['integration', 'status']:
    print('agy installed; claude installed; opencode installed')
elif a[:2] == ['workspace', 'list']:
    emit({'workspaces': state['workspaces']})
elif a[:2] == ['workspace', 'create']:
    state['workspaces'].append({'workspace_id': 'w1', 'cwd': option('--cwd'), 'label': option('--label')})
    emit({'workspace': {'workspace_id': 'w1'}})
elif a[:2] == ['tab', 'list']:
    emit({'tabs': state['tabs']})
elif a[:2] == ['tab', 'create']:
    tab = f'w1:t{len(state["tabs"]) + 1}'
    state['tabs'].append({'tab_id': tab, 'label': option('--label')})
    state['panes'].append({'pane_id': pane(), 'tab_id': tab, 'cwd': state['workspaces'][0]['cwd']})
    emit({'tab': {'tab_id': tab}})
elif a[:2] == ['pane', 'list']:
    emit({'panes': state['panes']})
elif a[:2] == ['pane', 'split']:
    base = next(p for p in state['panes'] if p['pane_id'] == option('--pane'))
    child = {'pane_id': pane(), 'tab_id': base['tab_id'], 'cwd': option('--cwd', base['cwd'])}
    state['panes'].append(child)
    emit({'pane': child})
elif a[:2] == ['pane', 'layout']:
    emit({'layout': {'panes': []}})
elif a[:2] == ['agent', 'list']:
    if os.environ.get('FAKE_HERDR_FAIL_LIST'):
        sys.exit(1)
    emit({'agents': state['agents']})
elif a[:2] == ['agent', 'get']:
    agent = next((v for v in state['agents'] if v['name'] == a[2]), None)
    if agent is None: sys.exit(1)
    emit({'agent': agent})
elif a[:2] == ['agent', 'wait']:
    # SEAT-1 grace waits: a pending/blocked agent never settles.
    agent = next((v for v in state['agents'] if v['name'] == a[2]), None)
    if agent is None or agent.get('launch_pending') or agent.get('agent_status') == 'blocked':
        sys.exit(1)
    emit({'waited': a[2]})
elif a[:2] == ['pane', 'wait-output']:
    # Same rule keyed by pane (seat_wait_ready's brief-ready mode).
    agent = next((v for v in state['agents'] if v.get('pane_id') == option('--pane')), None)
    if agent is None or agent.get('launch_pending') or agent.get('agent_status') == 'blocked':
        sys.exit(1)
    emit({'waited': option('--pane')})
elif a[:2] == ['pane', 'close']:
    # Closing a pane kills the agents bound to it, as herdr does.
    pid = a[2]
    state['panes'] = [p for p in state['panes'] if p['pane_id'] != pid]
    state['agents'] = [g for g in state['agents'] if g.get('pane_id') != pid]
    emit({'closed': pid})
elif a[:2] == ['pane', 'read']:
    text = os.environ.get('FAKE_HERDR_PANE_TEXT', '')
    if text:
        print(text)
    else:
        emit({})
elif a[:2] == ['agent', 'start']:
    refuse = os.environ.get('FAKE_HERDR_REFUSE', '')
    pend = os.environ.get('FAKE_HERDR_PEND', '')
    if refuse and a[2].startswith(refuse):
        sys.exit(1)
    seat_pane = option('--pane')
    seat = {'name': a[2], 'agent': option('--kind'), 'pane_id': seat_pane,
            'agent_status': 'idle', 'workspace_id': 'w1',
            'cwd': next(p['cwd'] for p in state['panes'] if p['pane_id'] == seat_pane)}
    if pend and a[2].startswith(pend):
        seat['agent_status'] = 'blocked'
        seat['launch_pending'] = True
    state['agents'].append(seat)
    emit({'agent': seat})
    if seat.get('launch_pending'):
        sys.exit(1)
elif a[:2] == ['pane', 'run']:
    cmd = a[3] if len(a) > 3 else ''
    note = os.environ.get('FAKE_HERDR_WATCH_NOTE', '')
    if note and 'loop-bot-herd.sh' in cmd and cmd.rstrip().endswith('watch'):
        import shlex
        state_dir = ''
        for part in shlex.split(cmd):
            if part.startswith('STATE_DIR='):
                state_dir = part.split('=', 1)[1]
        active = Path(state_dir) / 'active-map'
        Path(note).write_text(
            f"map={active.is_file()} hold={(Path(state_dir) / 'intake-hold').exists()} "
            f"body={active.read_text().strip() if active.is_file() else ''}\n")
    emit({})
else:
    emit({})
PY
  chmod +x "$ENV_DIR/bin/herdr"
  local kind
  for kind in agy claude opencode; do
    printf '#!/bin/sh\n[ "$1" = --version ] && echo fake-%s\n' "$kind" > "$ENV_DIR/bin/$kind"
    chmod +x "$ENV_DIR/bin/$kind"
  done
  printf '#!/bin/sh\nexit 0\n' > "$ENV_DIR/bin/gh"
  chmod +x "$ENV_DIR/bin/gh"
  PATH="$ENV_DIR/bin:$PATH"
  export PATH
  unset HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_ENV
  export FAKE_HERDR_STATE="$ENV_DIR/herdr-state.json" FAKE_HERDR_LOG="$ENV_DIR/herdr-calls.jsonl"
  "$ROOT/bin/stampede" setup "$target" --non-interactive --launcher "$ENV_DIR/yeehaw.sh" >/dev/null
  sed -i.bak 's/^default_kind = "opencode"$/kinds = ["opencode", "claude"]/' "$target/swarm.config.toml"
  mkdir -p "$target/.herdr-swarm"
  printf 'REPO=""\nREPO_LOCAL_ONLY=1\nTEST_CMD=make test\n' > "$target/.herdr-swarm/profile.env"
}

traces_of() { # TARGET -> stdout: every telemetry event line
  python3 - "$1" <<'PY'
import json, sys
from pathlib import Path
for t in sorted(Path(sys.argv[1], '.herdr-swarm/traces').glob('*.jsonl')):
    for line in t.read_text().splitlines():
        print(line)
PY
}

# SEAT-1: seed the fake registry the way a crashed previous boot would
# have left it — herd tab (anchor w1:p1), ops tab (anchor w1:p2, extra
# w1:p3). The helper seat is configured into the ops tab (setup ROLES), so
# w1:p3 is a non-anchor ops pane and w1:p2 is the helper's own tab anchor.
# AGENT_PANE may also be a pane that does not exist (dead). SEED_PENDING=0
# seeds an idle agent.
seed_helper() { # AGENT_PANE
  SEED_TARGET="$ENV_DIR/fresh project" SEED_PENDING="${SEED_PENDING:-1}" \
    python3 - "$FAKE_HERDR_STATE" "$1" <<'PY'
import json, os, sys
state_path, agent_pane = sys.argv[1], sys.argv[2]
target = os.environ['SEED_TARGET']
pending = os.environ.get('SEED_PENDING', '1') == '1'
state = {
    'workspaces': [{'workspace_id': 'w1', 'cwd': target, 'label': 'swarm-dev'}],
    'tabs': [{'tab_id': 'w1:t1', 'label': 'herd'}, {'tab_id': 'w1:t2', 'label': 'ops'}],
    'panes': [
        {'pane_id': 'w1:p1', 'tab_id': 'w1:t1', 'cwd': target},
        {'pane_id': 'w1:p2', 'tab_id': 'w1:t2', 'cwd': target},
        {'pane_id': 'w1:p3', 'tab_id': 'w1:t2', 'cwd': target},
    ],
    'agents': [{
        'name': 'helper-fresh-project', 'agent': 'agy', 'pane_id': agent_pane,
        'agent_status': 'blocked' if pending else 'idle',
        'launch_pending': pending, 'workspace_id': 'w1', 'cwd': target,
    }],
}
open(state_path, 'w').write(json.dumps(state))
PY
}

echo "==> A: broken arch seat fails closed in mode b"
make_env
export FAKE_HERDR_REFUSE='arch-'
set +e
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "launch check" > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "A: up -m b exited 0 with a broken arch seat" >&2; tail -20 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "arch-1" "$ENV_DIR/up.log" || { echo "A: failed-seat summary does not name the arch seat" >&2; tail -20 "$ENV_DIR/up.log" >&2; exit 1; }
if traces_of "$ENV_DIR/fresh project" | grep -q '"swarm_ready"'; then
  echo "A: swarm_ready emitted despite a broken critical seat" >&2
  exit 1
fi
if grep -q 'loop-bot-herd.sh' "$FAKE_HERDR_LOG"; then
  echo "A: supervisor watch started before verification succeeded" >&2
  exit 1
fi
[[ -f "$ENV_DIR/fresh project/.herdr-swarm/intake-hold" ]] \
  || { echo "A: failed launch released ticket intake" >&2; exit 1; }

echo "==> B: a skipped non-critical seat stops startup"
make_env
export FAKE_HERDR_REFUSE='docs-'
set +e
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "launch check" > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "B: up -m b exited 0 with a skipped docs seat" >&2; tail -20 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "docs-" "$ENV_DIR/up.log" || { echo "B: stopped launch does not name the docs seat" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "Startup stopped" "$ENV_DIR/up.log" || { echo "B: stopped launch does not say startup stopped" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "re-run" "$ENV_DIR/up.log" || { echo "B: stopped launch does not say how to retry" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
if grep -q 'Swarm Setup Complete' "$ENV_DIR/up.log"; then
  echo "B: setup was marked complete after a skipped seat" >&2
  exit 1
fi
if traces_of "$ENV_DIR/fresh project" | grep -q '"swarm_ready"'; then
  echo "B: swarm_ready emitted after a skipped seat" >&2
  exit 1
fi
[[ -f "$ENV_DIR/fresh project/.herdr-swarm/intake-hold" ]] \
  || { echo "B: skipped seat released ticket intake" >&2; exit 1; }
if grep -q 'loop-bot-herd.sh' "$FAKE_HERDR_LOG"; then
  echo "B: supervisor watch started after a skipped seat" >&2
  exit 1
fi

echo "==> B2: a blocked launch retries, is torn down, and the next start seats it clean (SEAT-1)"
# Behaviour change (SEAT-1, spec §6 amendment 4): a seat blocked on its
# launch prompt used to stop the next start too. It now exhausts its
# recycle-and-retry budget, the fatal path tears down what this boot
# created (snapshot first), and the next start seats it fresh.
make_env
export FAKE_HERDR_PEND='helper-'
export FAKE_HERDR_PANE_TEXT='Do you trust the contents of this project?
> Yes, I trust this folder'
set +e
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "launch check" > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "B2: first start exited 0 while helper was launch-pending" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "helper-" "$ENV_DIR/up.log" || { echo "B2: first start does not name helper" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "Yes, I trust this folder" "$ENV_DIR/up.log" || { echo "B2: first start does not show the pane prompt" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "recycling the pane" "$ENV_DIR/up.log" \
  || { echo "B2: blocked launch did not recycle between retries" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "torn down (created this boot)" "$ENV_DIR/up.log" \
  || { echo "B2: fatal path did not tear down this boot's panes" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
closes = [c for c in calls if c[:2] == ['pane', 'close']]
assert closes, 'fatal path closed no panes'
PY
unset FAKE_HERDR_PEND FAKE_HERDR_PANE_TEXT
export SEAT_LAUNCH_PENDING_GRACE_MS=300
set +e
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up2.log" 2>&1
rc=$?
set -e
[[ "$rc" -eq 0 ]] || { echo "B2: rerun did not recover after the teardown" >&2; tail -40 "$ENV_DIR/up2.log" >&2; exit 1; }
if grep -q "Startup stopped" "$ENV_DIR/up2.log"; then
  echo "B2: rerun still stopped after teardown" >&2
  tail -30 "$ENV_DIR/up2.log" >&2
  exit 1
fi
python3 - "$ENV_DIR/fresh project/.herdr-swarm/seats.json" <<'PY'
import json, sys
ledger = json.load(open(sys.argv[1]))
assert any(s['name'].startswith('helper-') for s in ledger['seats']), ledger
PY

echo "==> S1: a hung launch (pending past the grace) is recycled and respawned (SEAT-1)"
make_env
seed_helper 'w1:p3'
export SEAT_LAUNCH_PENDING_GRACE_MS=300
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up.log" 2>&1 \
  || { echo "S1: boot did not recover the hung helper" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "recycling the seat" "$ENV_DIR/up.log" \
  || { echo "S1: hung seat was not recycled" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" "$ENV_DIR/fresh project/.herdr-swarm/seats.json" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
ledger = json.load(open(sys.argv[2]))
assert ['pane', 'close', 'w1:p3'] in calls, 'the hung pane was not closed'
starts = [c for c in calls if c[:2] == ['agent', 'start'] and c[2] == 'helper-fresh-project']
assert starts, 'the hung helper was not relaunched'
seat = next(s for s in ledger['seats'] if s['name'] == 'helper-fresh-project')
assert seat['pane'] != 'w1:p3', seat
PY

echo "==> S2: a registered seat whose pane is gone is respawned (SEAT-1)"
make_env
SEED_PENDING=0 seed_helper 'w1:p404'
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up.log" 2>&1 \
  || { echo "S2: boot did not respawn the dead-pane seat" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "no longer exists — respawning" "$ENV_DIR/up.log" \
  || { echo "S2: dead pane was not detected" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" "$ENV_DIR/fresh project/.herdr-swarm/seats.json" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
ledger = json.load(open(sys.argv[2]))
starts = [c for c in calls if c[:2] == ['agent', 'start'] and c[2] == 'helper-fresh-project']
assert starts, 'the dead-pane helper was not relaunched'
seat = next(s for s in ledger['seats'] if s['name'] == 'helper-fresh-project')
assert seat['pane'] != 'w1:p404', seat
PY

echo "==> S3: a failed registration query fails closed for operator review (SEAT-1)"
make_env
export FAKE_HERDR_FAIL_LIST=1
set +e
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "S3: boot exited 0 despite a failed registration query" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "cannot establish whether the seat is registered" "$ENV_DIR/up.log" \
  || { echo "S3: fatal reason does not name the failed query" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }

echo "==> S4: a hung seat on its own tab anchor is keyed reset, never closed (SEAT-1)"
make_env
seed_helper 'w1:p2'
export SEAT_LAUNCH_PENDING_GRACE_MS=300
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up.log" 2>&1 \
  || { echo "S4: boot did not recover the anchor-bound hung seat" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
# The ops anchor (the helper's own tab anchor) is never closed — other
# closes (the herd anchor's post-seating cleanup) are legitimate.
assert not [c for c in calls if c[:2] == ['pane', 'close'] and c[2] == 'w1:p2'], \
    'the tab anchor was closed on the keyed-reset path'
resets = [c for c in calls if c[:2] == ['pane', 'run'] and c[2] == 'w1:p2' and len(c) > 3 and 'cd ' in c[3]]
assert resets, 'the anchor pane was not keyed-reset with a cd'
starts = [c for c in calls if c[:2] == ['agent', 'start'] and c[2] == 'helper-fresh-project']
assert starts, 'the anchor-bound helper was not relaunched'
PY

echo "==> C: config-less universal target fails closed on broken arch seat (F-A)"
make_env
rm -f "$ENV_DIR/fresh project/swarm.config.toml"
export FAKE_HERDR_REFUSE='arch-'
set +e
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "launch check" > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "C: up -m b on config-less target exited 0 with a broken arch seat" >&2; tail -20 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "arch-1" "$ENV_DIR/up.log" || { echo "C: failed-seat summary does not name arch seat on config-less target" >&2; tail -20 "$ENV_DIR/up.log" >&2; exit 1; }
if traces_of "$ENV_DIR/fresh project" | grep -q '"swarm_ready"'; then
  echo "C: swarm_ready emitted despite broken critical seat on config-less target" >&2
  exit 1
fi
[[ -f "$ENV_DIR/fresh project/.herdr-swarm/config.path" ]] \
  || { echo "C: active config.path was not persisted in target .herdr-swarm" >&2; exit 1; }

echo "==> D: standalone verify fails closed on config-less target with missing arch seat"
set +e
"$ROOT/bin/stampede" verify "$ENV_DIR/fresh project" > "$ENV_DIR/verify.log" 2>&1
v_rc=$?
set -e
[[ "$v_rc" -ne 0 ]] || { echo "D: standalone verify exited 0 on config-less target with missing arch seat" >&2; exit 1; }
grep -q "arch-1" "$ENV_DIR/verify.log" || { echo "D: standalone verify does not name missing arch seat" >&2; tail -20 "$ENV_DIR/verify.log" >&2; exit 1; }

echo "==> E: mode a fails closed when a later critical seat never launches"
make_env
export FAKE_HERDR_REFUSE='arch-2'
set +e
"$ROOT/bin/stampede" up "$ENV_DIR/fresh project" -m a > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "E: mode a exited 0 with arch_2 missing" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "arch-2" "$ENV_DIR/up.log" || { echo "E: mode a did not name the missing arch_2 seat" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
if traces_of "$ENV_DIR/fresh project" | grep -q '"swarm_ready"'; then
  echo "E: swarm_ready emitted with a missing critical seat in mode a" >&2
  exit 1
fi

echo "==> F: resume map is bound before watch, and intake stays stopped until verification"
make_env
export FAKE_HERDR_WATCH_NOTE="$ENV_DIR/watch-order.txt"
mkdir -p "$ENV_DIR/fresh project/maps"
printf '# Map 17\n- [ ] #18\n' > "$ENV_DIR/fresh project/maps/17.md"
"$ROOT/bin/stampede" up "$ENV_DIR/fresh project" -m r -n 17 > "$ENV_DIR/up.log" 2>&1 \
  || { echo "F: resume launch failed" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
[[ "$(tr -d '[:space:]' < "$ENV_DIR/fresh project/.herdr-swarm/active-map")" == "17" ]] \
  || { echo "F: active map was not bound to 17" >&2; exit 1; }
[[ ! -f "$ENV_DIR/fresh project/.herdr-swarm/intake-hold" ]] \
  || { echo "F: intake remained held after verification" >&2; exit 1; }
grep -q 'map=True' "$ENV_DIR/watch-order.txt" \
  || { echo "F: watch started before the map existed" >&2; cat "$ENV_DIR/watch-order.txt" >&2; exit 1; }
grep -q 'hold=False' "$ENV_DIR/watch-order.txt" \
  || { echo "F: watch started while intake was held" >&2; cat "$ENV_DIR/watch-order.txt" >&2; exit 1; }
grep -q 'body=17' "$ENV_DIR/watch-order.txt" \
  || { echo "F: watch did not observe map 17" >&2; cat "$ENV_DIR/watch-order.txt" >&2; exit 1; }

# LOOPER-1 D1: bounded_looper must not silently seat the orchestrator as a
# log-tail shell pane — the configured agent kind launches or the launch
# fails closed. setup.py writes bounded_looper = True into every target, so
# these scenarios exercise the default configuration every herd gets.
force_looper_agy() { # TARGET — rewrite [seats.looper] to default_kind = "agy"
  sed -i.looperbak -E '/\[seats\.looper\]/,/^$/{ s/^kinds = .*/default_kind = "agy"/; s/^default_kind = ".*"$/default_kind = "agy"/; }' "$1/swarm.config.toml"
}

echo "==> G: bounded looper seats its configured agent (agy), never a shell tail"
make_env
force_looper_agy "$ENV_DIR/fresh project"
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "looper launch" > "$ENV_DIR/up.log" 2>&1 \
  || { echo "G: up failed with a healthy looper chain" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
python3 - "$ENV_DIR/herdr-state.json" <<'PY' || { echo "G: looper agent is not agy in the registry" >&2; exit 1; }
import json, sys
state = json.loads(open(sys.argv[1]).read())
looper = [a for a in state['agents'] if a['name'].startswith('looper-')]
assert looper and looper[0]['agent'] == 'agy', f"looper agents: {looper}"
PY
jq -e '.seats[] | select(.name | startswith("looper-")) | .kind == "agy" and .agentless == false' \
  "$ENV_DIR/fresh project/.herdr-swarm/seats.json" >/dev/null \
  || { echo "G: ledger does not record the looper as an agy agent seat" >&2; exit 1; }
grep -qi 'suite gate' "$ENV_DIR/up.log" \
  && { echo "G: suite-gate warning printed with a runnable TEST_CMD and gate on" >&2; exit 1; } || true

echo "==> H: refused looper launch fails closed and never reports healthy"
make_env
force_looper_agy "$ENV_DIR/fresh project"
export FAKE_HERDR_REFUSE='looper-'
set +e
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "looper launch" > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "H: up exited 0 with the orchestrator never seated" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "looper-" "$ENV_DIR/up.log" || { echo "H: failed-seat summary does not name the looper" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
if traces_of "$ENV_DIR/fresh project" | grep -q '"swarm_ready"'; then
  echo "H: swarm_ready emitted despite a missing orchestrator" >&2
  exit 1
fi
if grep -q 'loop-bot-herd.sh' "$FAKE_HERDR_LOG"; then
  echo "H: supervisor watch started despite the failed launch" >&2
  exit 1
fi

echo "==> I: a stale ledger recording the looper as agentless fails verification"
make_env
unset FAKE_HERDR_REFUSE
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "stale ledger" > "$ENV_DIR/up.log" 2>&1 \
  || { echo "I: baseline launch failed" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
python3 - "$ENV_DIR/fresh project/.herdr-swarm/seats.json" <<'PY'
import json, sys
p = sys.argv[1]
ledger = json.loads(open(p).read())
for seat in ledger['seats']:
    if seat['name'].startswith('looper-'):
        seat['kind'] = 'shell'
        seat['agentless'] = True
open(p, 'w').write(json.dumps(ledger, indent=2))
PY
set +e
"$ROOT/bin/stampede" verify "$ENV_DIR/fresh project" > "$ENV_DIR/verify.log" 2>&1
v_rc=$?
set -e
[[ "$v_rc" -ne 0 ]] || { echo "I: verify passed a shell/agentless looper as healthy" >&2; exit 1; }
grep -q "looper-" "$ENV_DIR/verify.log" || { echo "I: verify does not name the agentless looper" >&2; tail -20 "$ENV_DIR/verify.log" >&2; exit 1; }
grep -qi "agentless" "$ENV_DIR/verify.log" || { echo "I: verify does not say the looper is agentless" >&2; tail -20 "$ENV_DIR/verify.log" >&2; exit 1; }

echo "==> J: unset suite gate is a visible warning in status and the up summary"
printf 'REPO=""\nREPO_LOCAL_ONLY=1\n' > "$ENV_DIR/fresh project/.herdr-swarm/profile.env"
bash "$ROOT/lib/lifecycle.sh" status "$ENV_DIR/fresh project" > "$ENV_DIR/status.log" 2>&1 || true
grep -qi 'suite gate' "$ENV_DIR/status.log" \
  || { echo "J: status does not warn about the unset suite gate" >&2; cat "$ENV_DIR/status.log" >&2; exit 1; }
grep -q '⚠' "$ENV_DIR/status.log" \
  || { echo "J: status warning is not visually flagged" >&2; cat "$ENV_DIR/status.log" >&2; exit 1; }
# Prove the up-summary warning on a fresh herd (keeps the scenario
# independent of the seat-reuse path a re-up against a live swarm takes).
make_env
mkdir -p "$ENV_DIR/fresh project/.herdr-swarm"
printf '{"paused": false, "frontier_drain": false, "suite_gate": false}\n' \
  > "$ENV_DIR/fresh project/.herdr-swarm/control.json"
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "gate warning" > "$ENV_DIR/up2.log" 2>&1 \
  || { echo "J: gate-off up failed" >&2; tail -30 "$ENV_DIR/up2.log" >&2; exit 1; }
grep -qi 'suite gate' "$ENV_DIR/up2.log" \
  || { echo "J: up summary does not warn when the suite gate is off" >&2; tail -30 "$ENV_DIR/up2.log" >&2; exit 1; }

echo "==> K: after a healthy bounded launch, status names the looper agent and verify exits 0"
make_env
force_looper_agy "$ENV_DIR/fresh project"
"$ENV_DIR/yeehaw.sh" start --brainstorm --topic "looper happy path" > "$ENV_DIR/up.log" 2>&1 \
  || { echo "K: up failed with a healthy looper chain" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
"$ROOT/bin/stampede" status "$ENV_DIR/fresh project" > "$ENV_DIR/status.log" 2>&1 \
  || { echo "K: status failed after healthy launch" >&2; cat "$ENV_DIR/status.log" >&2; exit 1; }
grep -E 'looper-.*agy' "$ENV_DIR/status.log" \
  || { echo "K: status does not name the looper as an agy agent" >&2; cat "$ENV_DIR/status.log" >&2; exit 1; }
if grep -E 'looper-' "$ENV_DIR/status.log" | grep -Eqi 'agentless|[[:space:]]shell[[:space:]]'; then
  echo "K: status describes the looper as agentless/shell" >&2
  grep -E 'looper-' "$ENV_DIR/status.log" >&2
  exit 1
fi
if grep -qi 'suite gate' "$ENV_DIR/status.log"; then
  echo "K: status printed a suite-gate warning with a runnable TEST_CMD" >&2
  cat "$ENV_DIR/status.log" >&2
  exit 1
fi
set +e
"$ROOT/bin/stampede" verify "$ENV_DIR/fresh project" > "$ENV_DIR/verify.log" 2>&1
k_rc=$?
set -e
[[ "$k_rc" -eq 0 ]] || { echo "K: verify exited $k_rc after healthy launch" >&2; cat "$ENV_DIR/verify.log" >&2; exit 1; }

printf 'test_seat_missing: PASS\n'
