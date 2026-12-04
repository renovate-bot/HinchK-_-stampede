#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
TARGET="$TMP/fresh project"
mkdir -p "$TARGET" "$TMP/bin"
git -C "$TARGET" init -q
printf 'test:\n\t@true\n' > "$TARGET/Makefile"
git -C "$TARGET" add Makefile
git -C "$TARGET" -c user.name=Test -c user.email=test@example.com commit -qm initial

printf '#!/bin/sh\nexec python3 "%s" "$@"\n' "$ROOT/tests/lib/fake_herdr.py" > "$TMP/bin/herdr"
chmod +x "$TMP/bin/herdr"
chmod +x "$TMP/bin/herdr"
for kind in agy claude opencode; do
  printf '#!/bin/sh\n[ "$1" = --version ] && echo fake-%s\n' "$kind" > "$TMP/bin/$kind"
  chmod +x "$TMP/bin/$kind"
done
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
unset HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_ENV
export PATH="$TMP/bin:$PATH"
export FAKE_HERDR_STATE="$TMP/herdr-state.json" FAKE_HERDR_LOG="$TMP/herdr-calls.jsonl"
"$ROOT/bin/stampede" setup "$TARGET" --non-interactive --launcher "$TMP/yeehaw.sh" >/dev/null
mkdir -p "$TARGET/.herdr-swarm"
printf 'REPO=""\nREPO_LOCAL_ONLY=1\nTEST_CMD=make test\n' > "$TARGET/.herdr-swarm/profile.env"

"$TMP/yeehaw.sh" start --seat-only > "$TMP/first.log" 2>&1 || { tail -40 "$TMP/first.log"; exit 1; }
python3 - "$TARGET/.herdr-swarm/seats.json" "$FAKE_HERDR_LOG" <<'PY'
import json, sys
ledger = json.load(open(sys.argv[1]))
calls = [json.loads(line) for line in open(sys.argv[2])]
seats = ledger['seats']
# LOOPER-1 D1: the looper is a real agent seat (bounded mode no longer
# seats a shell log-tail), rooted in the target repo (not isolated).
assert len([s for s in seats if not s.get('agentless')]) == 7, seats
assert all(s['isolated'] for s in seats if not s.get('agentless') and not s['name'].startswith('looper-')), seats
looper_seat = next(s for s in seats if s['name'].startswith('looper-'))
assert not looper_seat.get('agentless') and not looper_seat['isolated'], looper_seat
assert len([s for s in seats if s.get('agentless')]) >= 4, seats
starts = [c for c in calls if c[:2] == ['agent', 'start']]
assert len(starts) == 7, starts
oc_starts = [c for c in starts if c[c.index('--kind') + 1] == 'opencode']
assert len(oc_starts) == 2, starts
assert all('--model' not in c for c in oc_starts), starts
assert any('--model' in c and 'sonnet' in c for c in starts), starts
arch = next(s for s in seats if s['name'].startswith('arch-1'))
pin = open(arch['worktree_dir'] + '/.opencode/opencode.json').read()
assert 'zai-coding-plan/glm-5.3' in pin, pin
assert any(c[:2] == ['agent', 'start'] and c[2].startswith('looper-') for c in calls), calls
# Match invocations, not substrings: the integration gate's own checkout
# path (worktrees/arbiter-<slug>/) contains 'arbiter'.
def invokes_arbiter(c):
    return any(a == 'arbiter' or a.endswith('/arbiter.sh') or a == 'arbiter.sh' for a in c)
assert not any(invokes_arbiter(c) for c in calls), calls
PY
[[ -f "$TARGET/.herdr-swarm/seat-only" ]] || { echo 'seat-only intake marker absent' >&2; exit 1; }

first_panes=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["panes"]))' "$FAKE_HERDR_STATE")
"$TMP/yeehaw.sh" start --seat-only > "$TMP/second.log" 2>&1 || { tail -40 "$TMP/second.log"; exit 1; }
second_panes=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["panes"]))' "$FAKE_HERDR_STATE")
[[ "$first_panes" == "$second_panes" ]] || { echo 'reattach duplicated Herdr panes' >&2; exit 1; }
watch_calls=$(python3 -c 'import json,sys; print(sum(1 for line in open(sys.argv[1]) if "loop-bot-herd.sh" in " ".join(json.loads(line)) and json.loads(line)[:2] == ["pane", "run"]))' "$FAKE_HERDR_LOG")
[[ "$watch_calls" -ge 2 ]] || { echo 'dead supervisor was not restarted on reattach' >&2; exit 1; }
printf '%s\n' "$$" > "$TARGET/.herdr-swarm/supervisor.pid"
"$TMP/yeehaw.sh" start --seat-only > "$TMP/third.log" 2>&1 || { tail -40 "$TMP/third.log"; exit 1; }
watch_calls_after=$(python3 -c 'import json,sys; print(sum(1 for line in open(sys.argv[1]) if "loop-bot-herd.sh" in " ".join(json.loads(line)) and json.loads(line)[:2] == ["pane", "run"]))' "$FAKE_HERDR_LOG")
[[ "$watch_calls" == "$watch_calls_after" ]] || { echo 'live supervisor was started twice' >&2; exit 1; }

if FAKE_HERDR_FAIL_WAIT=1 "$ROOT/herdr-loop-swarm.sh" up "$TARGET" --mode a > "$TMP/unready.log" 2>&1; then
  echo 'auto-queue accepted unready critical seats' >&2
  exit 1
fi
grep -q 'Critical seat not ready:' "$TMP/unready.log" || { cat "$TMP/unready.log"; exit 1; }
grep -q 'auto-queue requires verified critical seats' "$TMP/unready.log" || { cat "$TMP/unready.log"; exit 1; }
if grep -q 'bad: command not found' "$TMP/unready.log"; then
  cat "$TMP/unready.log"
  exit 1
fi
printf 'test_frontier_launch: PASS\n'
