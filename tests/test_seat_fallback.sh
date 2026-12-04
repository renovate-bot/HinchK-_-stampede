#!/usr/bin/env bash
set -euo pipefail
# tests/test_seat_fallback.sh — launch-failure fallback (PUB-6, D3) and
# launch retries (SEAT-1, design §4.C / spec §6 amendment 4)
#
# Binary health orders the provider chain; a start that fails to register a
# ready agent must fall through to the next kind. The fake herdr rejects
# opencode starts (binary present and healthy — the launch itself fails) and
# accepts claude, so a healthy chain is exercised end to end: opencode
# attempted first, claude seated, seat.fallback telemetry recorded, and the
# opencode-only model never forwarded to the claude fallback.
#
# SEAT-1 additions: every isolated seat boots in its own worktree (no
# cross-talk between consecutive seat iterations); a seat whose launches all
# fail is recycled and retried before startup stops, and the fatal path
# tears down what this boot created. (The transient provider-health re-ask
# is not exercised here: a probe only goes unhealthy when the binary is
# missing from PATH, which cannot be made transient in one boot.)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

make_env() { # -> ENV_DIR (bin stubs + fresh target + setup done)
  unset FAKE_HERDR_REFUSE SEAT_LAUNCH_PENDING_GRACE_MS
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
elif a[:2] == ['pane', 'close']:
    # Closing a pane kills the agents bound to it, as herdr does.
    pid = a[2]
    state['panes'] = [p for p in state['panes'] if p['pane_id'] != pid]
    state['agents'] = [g for g in state['agents'] if g.get('pane_id') != pid]
    emit({'closed': pid})
elif a[:2] == ['agent', 'start']:
    refuse = os.environ.get('FAKE_HERDR_REFUSE', '')
    if refuse and a[2].startswith(refuse):
        sys.exit(1)
    seat_pane = option('--pane')
    seat = {'name': a[2], 'agent': option('--kind'), 'pane_id': seat_pane,
            'agent_status': 'idle', 'workspace_id': 'w1',
            'cwd': next(p['cwd'] for p in state['panes'] if p['pane_id'] == seat_pane)}
    if seat['agent'] == 'opencode':
        # Launch failure (D3): binary healthy, start never reaches a ready
        # agent — exactly the failure the chain must survive.
        sys.exit(1)
    state['agents'].append(seat)
    emit({'agent': seat})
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
  # Architect seats get the shipped fallback chain: primary opencode, claude
  # behind it (mirrors [seats.arch_*] kinds in the repo's swarm.config.toml).
  sed -i.bak 's/^default_kind = "opencode"$/kinds = ["opencode", "claude"]/' "$target/swarm.config.toml"
  mkdir -p "$target/.herdr-swarm"
  printf 'REPO=""\nREPO_LOCAL_ONLY=1\nTEST_CMD=make test\n' > "$target/.herdr-swarm/profile.env"
}

echo "==> 1: provider fallback on launch failure, and per-seat worktree isolation"
make_env
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up.log" 2>&1 || { tail -40 "$ENV_DIR/up.log"; exit 1; }

python3 - "$ENV_DIR/fresh project/.herdr-swarm/seats.json" "$FAKE_HERDR_LOG" <<'PY'
import json, os, sys
ledger = json.load(open(sys.argv[1]))
calls = [json.loads(line) for line in open(sys.argv[2])]
seats = {s['name']: s for s in ledger['seats']}
arch = [s for n, s in seats.items() if n.startswith('arch-')]
assert len(arch) == 2, seats
assert all(s['kind'] == 'claude' for s in arch), seats
starts = [c for c in calls if c[:2] == ['agent', 'start']]
for seat in arch:
    seq = [c for c in starts if c[2] == seat['name']]
    assert len(seq) == 2, (seat['name'], starts)
    assert seq[0][seq[0].index('--kind') + 1] == 'opencode', seq[0]
    assert seq[1][seq[1].index('--kind') + 1] == 'claude', seq[1]
    # The opencode-only model never travels to the claude fallback.
    assert '--model' not in seq[1], seq[1]
# No opencode seat ever registered (launch refused); pm stayed claude.
oc_seated = [c for c in starts if c[c.index('--kind') + 1] == 'opencode']
assert len(oc_seated) == 2, starts
# SEAT-1 (design §4.C.3): every isolated seat got its own worktree — no
# cross-talk between consecutive seat iterations, none seated in the root.
wts = {s['name']: s.get('worktree_dir') for s in ledger['seats']
       if not s.get('agentless') and not s['name'].startswith('looper-')}
assert len(wts) >= 3, wts
assert all(wts.values()), wts
assert len(set(wts.values())) == len(wts), wts
root = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[1])))
assert all(v != root for v in wts.values()), (root, wts)
PY

# seat.fallback telemetry: one event per arch seat, launch-failure reason.
python3 - "$ENV_DIR/fresh project" <<'PY'
import json, sys
from pathlib import Path
traces = list(Path(sys.argv[1], '.herdr-swarm/traces').glob('*.jsonl'))
events = [json.loads(line) for t in traces for line in t.read_text().splitlines()]
fb = [e for e in events if e.get('event_type') == 'seat.fallback']
assert len(fb) == 2, events
for e in fb:
    p = e.get('payload') or {}
    assert p.get('used') == 'claude', p
    assert p.get('wanted') == 'opencode', p
    assert p.get('reason') == 'launch_failed', p
PY

echo "==> 2: every launch refused — recycled, retried, torn down, fatal (SEAT-1)"
make_env
export FAKE_HERDR_REFUSE='arch-'
set +e
"$ENV_DIR/yeehaw.sh" start --seat-only > "$ENV_DIR/up.log" 2>&1
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "2: boot exited 0 with an unseatable arch seat" >&2; tail -30 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "attempt 2/3" "$ENV_DIR/up.log" \
  || { echo "2: launch retries did not run to the second recycle" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
grep -q "torn down (created this boot)" "$ENV_DIR/up.log" \
  || { echo "2: fatal path did not tear down this boot's panes" >&2; tail -40 "$ENV_DIR/up.log" >&2; exit 1; }
[[ ! -f "$ENV_DIR/fresh project/.herdr-swarm/seats.json" ]] \
  || { echo "2: a ledger was written despite a fatal boot" >&2; exit 1; }
python3 - "$FAKE_HERDR_LOG" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1])]
closes = [c for c in calls if c[:2] == ['pane', 'close']]
assert len(closes) >= 2, closes  # recycles + the fatal teardown
recycles = [c for c in calls if c[:2] == ['pane', 'split']]
assert recycles, 'no pane was re-split during retries'
PY

printf 'test_seat_fallback: PASS\n'
