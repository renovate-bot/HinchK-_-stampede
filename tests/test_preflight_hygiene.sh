#!/usr/bin/env bash
# tests/test_preflight_hygiene.sh — HYG-1 (design §4.D, spec §6 amendments 5
# and 8): startup hygiene gives every boot a clean transient state without
# ever touching a live process's state or the audit record.
#
#   locks      broken when the holder pid is dead; a live holder, an
#              unreadable pid and a lock the reaper still finds held all stay
#   gate-tmp   only while the swarm is provably quiet, and only what rmdir
#              accepts — a gate creates its scratch dir BEFORE the suite runs,
#              so "empty" alone is not evidence nobody is using it
#   audit      gate-logs/, session-verdicts.jsonl, integration.jsonl,
#              traces/, salvage/ survive byte-for-byte
#   diagnosis  preflight_run (the `stampede doctor` path) clears nothing
#
# Cells 1–13 drive preflight_hygiene at the seam; cell 14 boots the real
# script on the shared fake herdr (FAKE-1) to prove the boot applies it.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
PASS=0; FAIL=0
ok()  { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
# shellcheck disable=SC1091  # sibling lib under test
source "$SCRIPT_DIR/lib/pyenv.sh"
# shellcheck disable=SC1091  # sibling lib under test
source "$SCRIPT_DIR/lib/common.sh"
# The reaper needs the interpreter the boot's checks resolve (DOG-1).
resolve_python
# shellcheck disable=SC1091  # module under test (sources pyenv + common again)
source "$SCRIPT_DIR/lib/preflight.sh"

D=$(mktemp -d /tmp/test-hyg-XXXX)
D=$(cd "$D" && pwd -P)
LIVE_PIDS=""
cleanup() {
  local p
  # The group's redirect swallows bash's own "Terminated" job notices.
  { for p in $LIVE_PIDS; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done; } 2>/dev/null
  rm -rf "$D"
}
trap cleanup EXIT
if command -v sha256sum >/dev/null 2>&1; then SHA=(sha256sum); else SHA=(shasum -a 256); fi
# Never inherit a live swarm's bindings: a default state dir that resolved to
# the swarm this suite was launched from would be acted on, not just read.
unset REPO_DIR STATE_DIR
# Hermetic: preflight_run (cell 14) probes herdr and gh; neither may reach a
# real daemon from a suite. Cell 16 puts the shared fake first on PATH.
mkdir -p "$D/bin"
printf '#!/bin/sh\necho "{}"\n' > "$D/bin/herdr"
printf '#!/bin/sh\nexit 0\n' > "$D/bin/gh"
chmod +x "$D/bin/herdr" "$D/bin/gh"
PATH="$D/bin:$PATH"

# live — start a sleeping process this suite owns; its pid is then $PID.
# Its stdio is detached on purpose: a background process that inherited a
# command substitution's pipe would hold it open, and $(live) would only
# return when the sleep died. Hence $PID, never a printed value.
live() {
  sleep 300 >/dev/null 2>&1 &
  PID=$!
  LIVE_PIDS="$LIVE_PIDS $PID"
}
# dead — a pid whose process has already exited, in $PID. wait reaps it:
# kill -0 succeeds on a zombie, which would make it look alive.
dead() {
  sleep 0 >/dev/null 2>&1 &
  PID=$!
  wait "$PID" 2>/dev/null || true
}
CASE=0
# state — a fresh swarm state dir in $ST with nothing live in it.
state() {
  CASE=$((CASE + 1))
  ST="$D/case-$CASE/.herdr-swarm"
  mkdir -p "$ST"
}
# lock NAME PID — $ST/NAME as a mkdir lock held by PID.
lock() {
  mkdir -p "$ST/$1"
  printf '%s\n' "$2" > "$ST/$1/pid"
}
# hold_guard GUARD HELD RELEASE — keep an exclusive flock on GUARD (a reap
# guard file) until RELEASE exists; create HELD once the lock is held.
hold_guard() {
  "$PYTHON_BIN" - "$@" >/dev/null 2>&1 <<'PY' &
import fcntl
import os
import sys
import time

guard = open(sys.argv[1], "a")
fcntl.flock(guard, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
while not os.path.exists(sys.argv[3]):
    time.sleep(0.05)
PY
  GUARD_PID=$!
  LIVE_PIDS="$LIVE_PIDS $GUARD_PID"
}
# hygiene [STATE_DIR] — preflight_hygiene's output in $OUT, its exit in $HYG_RC.
hygiene() {
  local rc=0
  OUT=$(preflight_hygiene "${1:-$ST}" 2>&1) || rc=$?
  HYG_RC=$rc
}
# digest [PATHS...] — content hashes of every file under the given paths.
digest() {
  ( cd "$ST" && find "$@" -type f 2>/dev/null | LC_ALL=C sort | "${SHA[@]}" )
}

echo '==> 1: a lock whose holder is dead is broken — provision.lock and arbiter.lock'
state; dead; DEAD="$PID"
lock provision.lock "$DEAD"
lock arbiter.lock "$DEAD"
mkdir -p "$ST/gate-tmp/integration"      # its drain died with the lock: stale
hygiene
[[ -d "$ST/provision.lock" ]] && bad '1a: provision.lock with a dead holder survived' || ok '1a: dead-holder provision.lock is broken'
[[ -d "$ST/arbiter.lock" ]] && bad '1b: arbiter.lock with a dead holder survived' || ok '1b: dead-holder arbiter.lock is broken'
[[ "$HYG_RC" == 0 ]] && ok '1c: hygiene exits 0' || bad "1c: hygiene exited $HYG_RC"
grep -q "provision.lock is held by dead pid $DEAD — breaking the stale lock" <<<"$OUT" \
  && ok '1d: the warning names the lock and the dead pid' || bad "1d: warning missing — got: $OUT"
[[ ! -e "$ST/gate-tmp" ]] \
  && ok '1e: with the dead drain reaped the swarm is quiet — empty scratch (and the empty parent) removed' \
  || bad '1e: empty gate-tmp survived a quiet swarm'

echo '==> 2: a lock whose holder is live is left alone'
state; live; ALIVE="$PID"
lock provision.lock "$ALIVE"
lock arbiter.lock "$ALIVE"
hygiene
[[ -f "$ST/provision.lock/pid" && "$(cat "$ST/provision.lock/pid")" == "$ALIVE" ]] \
  && ok '2a: live provision.lock untouched' || bad '2a: live provision.lock was disturbed'
[[ -f "$ST/arbiter.lock/pid" && "$(cat "$ST/arbiter.lock/pid")" == "$ALIVE" ]] \
  && ok '2b: live arbiter.lock untouched' || bad '2b: live arbiter.lock was disturbed'
grep -q 'breaking the stale lock' <<<"$OUT" \
  && bad '2c: a live holder was reported as broken' || ok '2c: nothing is reported broken'
grep -q "provision.lock is held by live pid $ALIVE — left alone" <<<"$OUT" \
  && ok '2d: the live holder is named' || bad "2d: live-holder note missing — got: $OUT"

echo '==> 3: a lock that cannot be proven stale stays — no pid, unreadable pid, another lock'
state
mkdir -p "$ST/provision.lock"                       # mid-acquire, or a crash before the pid write
lock arbiter.lock 'not-a-pid'
dead
lock queue.lock "$PID"                            # the arbiter queue lock: not hygiene's
hygiene
[[ -d "$ST/provision.lock" ]] && ok '3a: provision.lock without a pid is kept' || bad '3a: pid-less provision.lock was removed'
[[ -d "$ST/arbiter.lock" ]] && ok '3b: arbiter.lock with an unreadable pid is kept' || bad '3b: unreadable arbiter.lock was removed'
[[ -d "$ST/queue.lock" ]] && ok '3c: queue.lock is not hygiene'"'"'s to break (arbiter_lock reaps it at point of use)' || bad '3c: hygiene broke queue.lock'
grep -q "provision.lock has no readable holder pid — not proven stale, left in place" <<<"$OUT" \
  && ok '3d: the operator is told why, with the path to remove by hand' || bad "3d: explanation missing — got: $OUT"
[[ "$HYG_RC" == 0 ]] && ok '3e: an unresolvable lock never fails the boot' || bad "3e: hygiene exited $HYG_RC"

echo '==> 4: the reaper re-reads the holder itself — it never removes a live lock'
state; live; ALIVE="$PID"; dead; DEAD="$PID"
lock r.live "$ALIVE"; lock r.dead "$DEAD"; mkdir -p "$ST/r.nopid"
lock_reap_stale "$ST/r.live"; lock_reap_stale "$ST/r.dead"; lock_reap_stale "$ST/r.nopid"
[[ -d "$ST/r.live" ]] && ok '4a: reap on a live holder'"'"'s lock is a no-op' || bad '4a: the reaper removed a live lock'
[[ -d "$ST/r.dead" ]] && bad '4b: reap left a dead holder'"'"'s lock' || ok '4b: reap removes a dead holder'"'"'s lock'
[[ -d "$ST/r.nopid" ]] && ok '4c: reap never removes a lock it cannot read' || bad '4c: the reaper removed a pid-less lock'

echo '==> 5: release (the unlock path, lib/arbiter.sh) removes only the holder'"'"'s own lock'
state; live; ALIVE="$PID"
lock rel.other "$ALIVE"
lock_reap_stale "$ST/rel.other" release
[[ -d "$ST/rel.other" ]] && ok '5a: release by a non-owner leaves the lock' || bad '5a: a non-owner released someone else'"'"'s lock'
# The holder is a child bash, not a subshell: it needs its OWN pid, and
# bash 3.2 has no $BASHPID ($$ in a subshell is the parent's pid there).
"$BASH" -c '
  source "$2/lib/common.sh"
  mkdir -p "$1/rel.own"
  printf "%s\n" "$$" > "$1/rel.own/pid"
  lock_reap_stale "$1/rel.own" release
  [[ ! -d "$1/rel.own" ]]
' _ "$ST" "$SCRIPT_DIR" \
  && ok '5b: release by the holder removes it' || bad '5b: the holder could not release its own lock'

echo '==> 5 (continued): hygiene'"'"'s removal waits for the reap guard — it is the reaper, not an rm -rf'
# The race the guard closes cannot be staged in a test (it needs another
# process to re-take the lock inside a few microseconds), so the property is
# pinned from the other side: with the guard held elsewhere, a removal that
# goes through lock_reap_stale must BLOCK. An rm -rf would not.
state; dead; DEAD="$PID"
lock provision.lock "$DEAD"
HELD="$D/guard-held"; REL="$D/guard-release"
hold_guard "$ST/provision.lock.reap" "$HELD" "$REL"
i=0
until [[ -f "$HELD" ]]; do i=$((i + 1)); (( i < 200 )) || break; sleep 0.05; done
[[ -f "$HELD" ]] && ok '5c: another process holds the reap guard' || bad '5c: the guard holder never took the guard'
preflight_hygiene "$ST" > "$D/hyg.out" 2>&1 &
HYG=$!
sleep 1
[[ -d "$ST/provision.lock" ]] \
  && ok '5d: hygiene is blocked on the guard — the stale lock is still there a second later' \
  || bad '5d: hygiene removed the lock without waiting for the reap guard'
: > "$REL"
HYG_RC=0
wait "$HYG" 2>/dev/null || HYG_RC=$?
[[ ! -d "$ST/provision.lock" ]] && ok '5e: guard released — the reaper removes the lock' || bad '5e: the lock survived the released guard'
[[ "$HYG_RC" == 0 ]] && ok '5f: and hygiene still exits 0' || bad "5f: hygiene exited $HYG_RC"
grep -q "provision.lock is held by dead pid $DEAD — breaking the stale lock" "$D/hyg.out" \
  && ok '5g: with the same warning as an unguarded pass' || bad "5g: warning missing — got: $(cat "$D/hyg.out")"

echo '==> 6: gate-tmp — rmdir semantics: empty directories only'
state
mkdir -p "$D/elsewhere" "$ST/gate-tmp/arch-1" "$ST/gate-tmp/arch-2/sub"
printf 'temp data\n' > "$ST/gate-tmp/arch-2/sub/tmpfile"
printf 'loose file\n' > "$ST/gate-tmp/loose.txt"
ln -s "$D/elsewhere" "$ST/gate-tmp/symlink"     # to an EMPTY dir: following it would empty-rmdir the target
BEFORE=$(digest gate-tmp)
hygiene
[[ ! -e "$ST/gate-tmp/arch-1" ]] && ok '6a: empty subdirectory removed' || bad '6a: empty subdirectory survived'
[[ "$(cat "$ST/gate-tmp/arch-2/sub/tmpfile" 2>/dev/null)" == 'temp data' ]] \
  && ok '6b: non-empty subdirectory kept, contents intact' || bad '6b: a non-empty subdirectory was disturbed'
[[ -f "$ST/gate-tmp/loose.txt" ]] && ok '6c: a loose file under gate-tmp is kept' || bad '6c: a loose file was removed'
[[ -L "$ST/gate-tmp/symlink" ]] && ok '6d: a symlink is kept' || bad '6d: a symlink was removed'
[[ -d "$D/elsewhere" ]] && ok '6e: a symlink is never followed (its target survives)' || bad '6e: a symlink was followed and its target removed'
[[ -d "$ST/gate-tmp" ]] && ok '6f: gate-tmp itself stays while something is left under it' || bad '6f: non-empty gate-tmp was removed'
AFTER=$(digest gate-tmp)
[[ "$BEFORE" == "$AFTER" ]] \
  && ok '6g: everything kept is byte-for-byte what was there' || bad '6g: surviving content changed'
grep -q 'Removed 1 empty gate-tmp directory, kept 1 that still hold files' <<<"$OUT" \
  && ok '6h: the summary counts what it did' || bad "6h: summary missing — got: $OUT"

echo '==> 7: gate-tmp is removed itself once nothing is left under it'
state
mkdir -p "$ST/gate-tmp/arch-1" "$ST/gate-tmp/base"
hygiene
[[ ! -e "$ST/gate-tmp" ]] && ok '7a: empty gate-tmp parent removed (every gate mkdir -p its own back)' || bad '7a: empty gate-tmp parent survived'
grep -q 'Removed 2 empty gate-tmp directories' <<<"$OUT" && ok '7b: plural summary' || bad "7b: summary missing — got: $OUT"

echo '==> 8: a live supervisor means the scratch space is not ours to clean'
state; live; ALIVE="$PID"; dead; DEAD="$PID"
printf '%s\n' "$ALIVE" > "$ST/supervisor.pid"
mkdir -p "$ST/gate-tmp/arch-1"
lock provision.lock "$DEAD"                      # a stale lock in the same state
hygiene
[[ -d "$ST/gate-tmp/arch-1" ]] && ok '8a: empty scratch dir kept while the supervisor is live' || bad '8a: scratch dir removed under a live supervisor'
grep -q "gate scratch left in place — the supervisor (pid $ALIVE) is live" <<<"$OUT" \
  && ok '8b: the reason is named' || bad "8b: reason missing — got: $OUT"
[[ ! -d "$ST/provision.lock" ]] && ok '8c: lock hygiene does not wait on the supervisor — the stale lock is still broken' || bad '8c: stale lock survived beside a live supervisor'

echo '==> 9: an unreadable supervisor pid is not proof the supervisor is gone'
state
: > "$ST/supervisor.pid"
mkdir -p "$ST/gate-tmp/arch-1"
hygiene
[[ -d "$ST/gate-tmp/arch-1" ]] && ok '9a: scratch kept on an unreadable supervisor.pid' || bad '9a: scratch removed despite an unreadable supervisor.pid'
grep -q 'the supervisor pid file is unreadable' <<<"$OUT" && ok '9b: the reason is named' || bad "9b: reason missing — got: $OUT"

echo '==> 10: a running gate job holds the scratch space — and is the signal that gets named'
# The records are read in name order; a finished job (rc landed) is skipped
# on the way to the running one, so the reason names the job that is live.
state; live; ALIVE="$PID"; dead; DEAD="$PID"
mkdir -p "$ST/gates" "$ST/gate-tmp/crashed" "$ST/gate-tmp/finished" "$ST/gate-tmp/running"
printf '{"version": 1, "seat": "crashed", "ticket": "8", "sha": "def5678", "pid": %s}\n' "$DEAD" > "$ST/gates/crashed-def5678.job"
printf '{"version": 1, "seat": "finished", "ticket": "9", "sha": "90abcde", "pid": %s}\n' "$ALIVE" > "$ST/gates/finished-90abcde.job"
printf '0\n' > "$ST/gates/finished-90abcde.rc"     # the only completion signal (ADR 0013)
printf '{"version": 1, "seat": "running", "ticket": "7", "sha": "abc1234", "pid": %s}\n' "$ALIVE" > "$ST/gates/running-abc1234.job"
hygiene
[[ -d "$ST/gate-tmp/running" && -d "$ST/gate-tmp/crashed" ]] \
  && ok '10a: one live signal keeps the whole scratch space (running and crashed dirs alike)' || bad '10a: scratch removed while a gate job runs'
grep -q 'gate job running-abc1234 is unfinished (pid '"$ALIVE"')' <<<"$OUT" \
  && ok '10b: the running job is the one named (the finished record did not count)' || bad "10b: running job not named — got: $OUT"

echo '==> 11: crashed and finished job records are no liveness — an unreadable one still is'
# The crash rule in loop-bot-herd.sh gate_recover discards a dead pid without
# rc; an unreadable record is never proven dead by anybody, so nothing beside
# it is guessed at. The records themselves stay: they are the supervisor's.
state; dead; DEAD="$PID"; live; ALIVE="$PID"
mkdir -p "$ST/gates" "$ST/gate-tmp/crashed" "$ST/gate-tmp/finished"
printf '{"version": 1, "seat": "crashed", "ticket": "8", "sha": "def5678", "pid": %s}\n' "$DEAD" > "$ST/gates/crashed-def5678.job"
printf '{"version": 1, "seat": "finished", "ticket": "9", "sha": "90abcde", "pid": %s}\n' "$ALIVE" > "$ST/gates/finished-90abcde.job"
printf '0\n' > "$ST/gates/finished-90abcde.rc"
hygiene
[[ ! -e "$ST/gate-tmp" ]] && ok '11a: crashed (dead pid, no rc) and finished (rc landed) hold nothing — scratch removed' || bad '11a: scratch survived with nothing live'
[[ -f "$ST/gates/crashed-def5678.job" && -f "$ST/gates/finished-90abcde.job" ]] \
  && ok '11b: the job records are the supervisor'"'"'s to discard, not hygiene'"'"'s' || bad '11b: hygiene edited a job record'
state
mkdir -p "$ST/gates" "$ST/gate-tmp/nameless"
printf 'not json\n' > "$ST/gates/nameless-0000000.job"
hygiene
[[ -d "$ST/gate-tmp/nameless" ]] && ok '11c: a job record with no readable pid is not proven dead — scratch kept' || bad '11c: scratch removed beside an unreadable job record'
grep -q 'gate job nameless-0000000 is unfinished (pid unknown)' <<<"$OUT" \
  && ok '11d: the unreadable record is the reason named' || bad "11d: reason missing — got: $OUT"

echo '==> 12: a live arbiter lock holds the integration gate'"'"'s scratch'
state; live; ALIVE="$PID"
lock arbiter.lock "$ALIVE"
mkdir -p "$ST/gate-tmp/integration"
hygiene
[[ -d "$ST/gate-tmp/integration" ]] && ok '12a: gate-tmp/integration kept while a drain holds arbiter.lock' || bad '12a: integration scratch removed under a live drain'
[[ -d "$ST/arbiter.lock" ]] && ok '12b: the drain'"'"'s lock is untouched' || bad '12b: a live drain lock was broken'
grep -q 'the arbiter lock is held (pid '"$ALIVE"')' <<<"$OUT" && ok '12c: the reason is named' || bad "12c: reason missing — got: $OUT"

echo '==> 13: the audit record survives a hygiene run byte-for-byte'
state; dead; DEAD="$PID"
mkdir -p "$ST/gate-logs" "$ST/traces" "$ST/salvage/arch-1-20261204T101010"
printf 'gate log line 1\ngate log line 2\n' > "$ST/gate-logs/arch-1-abc1234.log"
printf '{"ts": 1, "suite": "green"}\n' > "$ST/session-verdicts.jsonl"
printf '{"ts": 1, "ticket": "T-1", "status": "queued"}\n' > "$ST/integration.jsonl"
printf '{"event_type": "seat.fallback"}\n' > "$ST/traces/sess-1.jsonl"
printf 'seat: arch-1\nreason: abandoned\n' > "$ST/salvage/arch-1-20261204T101010/AUDIT.txt"
printf 'untracked work\n' > "$ST/salvage/arch-1-20261204T101010/notes.md"
printf '{"version": 2, "seats": []}\n' > "$ST/seats.json"
lock provision.lock "$DEAD"; lock arbiter.lock "$DEAD"
mkdir -p "$ST/gate-tmp/arch-1"
AUDIT=(gate-logs session-verdicts.jsonl integration.jsonl traces salvage seats.json)
BEFORE=$(digest "${AUDIT[@]}")
hygiene
AFTER=$(digest "${AUDIT[@]}")
# The run has to have done real work, or "untouched" proves nothing.
[[ ! -d "$ST/provision.lock" && ! -d "$ST/arbiter.lock" && ! -e "$ST/gate-tmp" ]] \
  && ok '13a: the run did its work (2 locks broken, scratch removed)' || bad '13a: the run did nothing — the audit assertion would be vacuous'
[[ -n "$BEFORE" && "$BEFORE" == "$AFTER" ]] \
  && ok '13b: gate-logs/, session-verdicts.jsonl, integration.jsonl, traces/, salvage/ and seats.json are byte-for-byte intact' \
  || { bad '13b: the audit record changed'; diff <<<"$BEFORE" <<<"$AFTER" >&2 || true; }

echo '==> 14: diagnosis clears nothing — preflight_run (the `stampede doctor` path) is read-only'
# Exactly what `stampede doctor` does: REPO_DIR bound to the repo, then
# preflight_run. Run from inside the scratch repo so the default state dir
# resolves here and never to whatever swarm the suite was launched from.
state; dead; DEAD="$PID"
lock provision.lock "$DEAD"
mkdir -p "$ST/gate-tmp/arch-1"
BEFORE=$(digest .)
(
  cd "$D/case-$CASE"
  export REPO_DIR="$PWD"
  unset STATE_DIR
  preflight_run >/dev/null 2>&1 || true
  preflight_report_text >/dev/null 2>&1 || true
)
AFTER=$(digest .)
[[ "$BEFORE" == "$AFTER" ]] && ok '14a: preflight_run left a stale lock and empty scratch exactly as found' || bad '14a: preflight_run mutated the state dir'

echo '==> 15: nothing to clean is a quiet no-op that creates nothing'
hygiene "$D/case-$CASE/never-created"
[[ "$HYG_RC" == 0 && -z "$OUT" && ! -e "$D/case-$CASE/never-created" ]] \
  && ok '15a: a missing state dir: no output, rc 0, nothing created' || bad "15a: missing state dir — rc=$HYG_RC out='$OUT'"
state
printf 'not a directory\n' > "$ST/gate-tmp"
hygiene
[[ "$HYG_RC" == 0 && -f "$ST/gate-tmp" && -z "$OUT" ]] && ok '15b: gate-tmp as a plain file is left alone, rc 0' || bad "15b: file gate-tmp — rc=$HYG_RC out='$OUT'"

echo '==> 16: a real boot applies hygiene before the first worktree lock'
BOOT=$(mktemp -d /tmp/test-hyg-boot-XXXX)
trap 'cleanup; rm -rf "$BOOT"' EXIT
target="$BOOT/fresh project"
mkdir -p "$target" "$BOOT/bin"
git -C "$target" init -q
printf 'test:\n\t@true\n' > "$target/Makefile"
git -C "$target" add Makefile
git -C "$target" -c user.name=Test -c user.email=test@example.com commit -qm initial
printf '#!/bin/sh\nexec python3 "%s" "$@"\n' "$SCRIPT_DIR/tests/lib/fake_herdr.py" > "$BOOT/bin/herdr"
chmod +x "$BOOT/bin/herdr"
for kind in agy claude opencode; do
  printf '#!/bin/sh\n[ "$1" = --version ] && echo fake-%s\n' "$kind" > "$BOOT/bin/$kind"
  chmod +x "$BOOT/bin/$kind"
done
printf '#!/bin/sh\nexit 0\n' > "$BOOT/bin/gh"
chmod +x "$BOOT/bin/gh"
PATH="$BOOT/bin:$PATH"
unset HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_ENV
export FAKE_HERDR_STATE="$BOOT/herdr-state.json" FAKE_HERDR_LOG="$BOOT/herdr-calls.jsonl"
"$SCRIPT_DIR/bin/stampede" setup "$target" --non-interactive --launcher "$BOOT/yeehaw.sh" >/dev/null
mkdir -p "$target/.herdr-swarm"
printf 'REPO=""\nREPO_LOCAL_ONLY=1\nTEST_CMD=make test\n' > "$target/.herdr-swarm/profile.env"
# What a crash mid-provision leaves behind.
dead
BOOT_DEAD="$PID"
mkdir -p "$target/.herdr-swarm/provision.lock"
printf '%s\n' "$BOOT_DEAD" > "$target/.herdr-swarm/provision.lock/pid"
mkdir -p "$target/.herdr-swarm/gate-tmp/arch-1"
rc=0
"$BOOT/yeehaw.sh" start --seat-only > "$BOOT/up.log" 2>&1 || rc=$?
[[ "$rc" == 0 ]] && ok '16a: the boot succeeds' || { bad "16b: boot exited $rc"; tail -30 "$BOOT/up.log" >&2; }
[[ ! -d "$target/.herdr-swarm/provision.lock" ]] && ok '16c: the stale provision.lock is gone after the boot' || bad '16c: stale provision.lock survived the boot'
grep -q "provision.lock is held by dead pid $BOOT_DEAD — breaking the stale lock" "$BOOT/up.log" \
  && ok '16d: hygiene broke it (its own warning is in the boot log)' || bad '16d: hygiene warning absent from the boot log'
# Not the point-of-use warning's absence: seat_boot discards worktree_provision's
# stderr, so that break is silent whether or not it fires. The reap guard file
# is what only lock_reap_stale leaves behind — its presence is the reaper's.
[[ -f "$target/.herdr-swarm/provision.lock.reap" ]] \
  && ok '16e: the lock was broken by the guarded reaper (its reap guard file is there)' || bad '16e: no reap guard file — the reaper never ran on provision.lock'
n_wt=$(git -C "$target" worktree list --porcelain | grep -c 'herdr-swarm/worktrees/' || true)
[[ "$n_wt" -ge 1 ]] && ok "16f: non-vacuous — $n_wt isolated seat worktree(s) were provisioned after the lock" || bad '16f: no worktree provisioned, so the lock was never contended'
# The log, not the final tree: whatever the boot does later may legitimately
# create a scratch dir of its own.
grep -q 'Removed 1 empty gate-tmp directory' "$BOOT/up.log" \
  && ok '16g: the empty scratch dir was removed by the same pass' || bad '16g: scratch cleanup absent from the boot log'

printf '\ntest_preflight_hygiene: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
