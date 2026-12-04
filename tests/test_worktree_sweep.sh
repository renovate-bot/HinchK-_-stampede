#!/usr/bin/env bash
# tests/test_worktree_sweep.sh — test suite for scripts/worktree-sweep.sh
# Hermetic: scratch git repositories under /tmp, zero external network.
#
# shellcheck disable=SC2016  # assertion bodies are single-quoted eval strings
# shellcheck disable=SC2034  # harness variables (OUT/RC/ERR) are consumed in eval strings
set -euo pipefail

TEST_DIR=$(mktemp -d /tmp/test-wtsweep-$$-XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
SWEEP="$SCRIPT_DIR/scripts/worktree-sweep.sh"
PASS=0
FAIL=0

cleanup() { rm -rf "$TEST_DIR"; }
trap cleanup EXIT

ok()  { printf '  ✓ [%s] %s\n' "$1" "$2"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ [%s] %s\n' "$1" "$2"; FAIL=$((FAIL + 1)); }
check() {
  local label="$1" desc="$2" body="$3"
  if eval "$body" >/dev/null 2>&1; then ok "$label" "$desc"; else bad "$label" "$desc"; fi
}

printf '── worktree-sweep test suite (scratch: %s)\n' "$TEST_DIR"

# 1. Help flag
OUT=$("$SWEEP" --help)
RC=$?
check "1a" "--help exits 0" '[[ "$RC" -eq 0 ]]'
check "1b" "--help mentions --apply" '[[ "$OUT" == *"--apply"* ]]'

# Setup fixture repo
REPO="$TEST_DIR/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email t@example.com
git -C "$REPO" config user.name "T"
printf 'initial\n' > "$REPO/file.txt"
git -C "$REPO" add file.txt
git -C "$REPO" commit -qm "initial commit"

# Create a merged branch and worktree
git -C "$REPO" branch branch-merged
WT_MERGED="$TEST_DIR/wt-merged"
git -C "$REPO" worktree add "$WT_MERGED" branch-merged >/dev/null 2>&1

# Create an unmerged branch and worktree with a commit
git -C "$REPO" branch branch-unmerged
WT_UNMERGED="$TEST_DIR/wt-unmerged"
git -C "$REPO" worktree add "$WT_UNMERGED" branch-unmerged >/dev/null 2>&1
printf 'unmerged work\n' >> "$WT_UNMERGED/file.txt"
git -C "$WT_UNMERGED" commit -qam "unmerged commit"

# Create a dirty worktree (on merged branch)
git -C "$REPO" branch branch-dirty
WT_DIRTY="$TEST_DIR/wt-dirty"
git -C "$REPO" worktree add "$WT_DIRTY" branch-dirty >/dev/null 2>&1
printf 'dirty edit\n' >> "$WT_DIRTY/file.txt"

# Create a locked worktree
git -C "$REPO" branch branch-locked
WT_LOCKED="$TEST_DIR/wt-locked"
git -C "$REPO" worktree add "$WT_LOCKED" branch-locked >/dev/null 2>&1
git -C "$REPO" worktree lock "$WT_LOCKED" --reason "testing lock" >/dev/null 2>&1

# 2. Dry run audit
OUT=$("$SWEEP" "$REPO")
RC=$?
check "2a" "dry-run exits 0" '[[ "$RC" -eq 0 ]]'
check "2b" "identifies ROOT" '[[ "$OUT" == *"[ROOT]"* ]]'
check "2c" "identifies SAFE merged worktree" '[[ "$OUT" == *"[SAFE]"*"wt-merged"* ]]'
check "2d" "identifies UNMERGED worktree" '[[ "$OUT" == *"[UNMERGED]"*"wt-unmerged"* ]]'
check "2e" "identifies DIRTY worktree" '[[ "$OUT" == *"[DIRTY]"*"wt-dirty"* ]]'
check "2f" "identifies LOCKED worktree" '[[ "$OUT" == *"[LOCKED]"*"wt-locked"* ]]'
check "2g" "dry run leaves wt-merged intact" '[[ -d "$WT_MERGED" ]]'

# 3. Apply mode
OUT=$("$SWEEP" "$REPO" --apply)
RC=$?
check "3a" "--apply exits 0" '[[ "$RC" -eq 0 ]]'
check "3b" "removes safe merged worktree" '[[ ! -d "$WT_MERGED" ]]'
check "3c" "preserves unmerged worktree" '[[ -d "$WT_UNMERGED" ]]'
check "3d" "preserves dirty worktree" '[[ -d "$WT_DIRTY" ]]'
check "3e" "preserves locked worktree" '[[ -d "$WT_LOCKED" ]]'

# 4. Force mode on dirty worktree with untracked files
printf 'untracked scratch\n' > "$WT_DIRTY/scratch.txt"
OUT=$("$SWEEP" "$REPO" --apply --force)
RC=$?
check "4a" "--apply --force exits 0" '[[ "$RC" -eq 0 ]]'
check "4b" "removes dirty worktree under --force" '[[ ! -d "$WT_DIRTY" ]]'
check "4c" "salvaged untracked file to .herdr-swarm/salvage" 'find "$REPO/.herdr-swarm/salvage" -name "scratch.txt" | grep -q scratch.txt'
check "4d" "checkpoint branch created" 'git -C "$REPO" branch | grep -q "checkpoint/branch-dirty"'

# 5. Missing worktree pruning
# Create another worktree and then rm -rf directory manually to simulate vanished directory
WT_VANISHED="$TEST_DIR/wt-vanished"
git -C "$REPO" worktree add "$WT_VANISHED" -b branch-vanished >/dev/null 2>&1
rm -rf "$WT_VANISHED"
OUT=$("$SWEEP" "$REPO")
check "5a" "detects missing worktree directory" '[[ "$OUT" == *"[MISSING]"*"wt-vanished"* ]]'
OUT=$("$SWEEP" "$REPO" --apply)
check "5b" "--apply prunes missing worktree metadata" '! git -C "$REPO" worktree list | grep -q "wt-vanished"'


# ── 6. Fix 1: a live seat on a base-equal branch is never swept
REPO6="$TEST_DIR/repo6"; mkdir -p "$REPO6"
git -C "$REPO6" init -q -b main
git -C "$REPO6" config user.email t@example.com; git -C "$REPO6" config user.name T
git -C "$REPO6" commit -q --allow-empty -m init
SEAT_WT="$REPO6/.herdr-swarm/worktrees/arch_1"
git -C "$REPO6" worktree add -q -b swarm/x/arch_1 "$SEAT_WT"
printf '{"seats":[{"name":"arch_1","worktree_dir":"%s"}]}\n' "$SEAT_WT" > "$REPO6/.herdr-swarm/seats.json"
"$SWEEP" "$REPO6" --apply >/dev/null 2>&1 || true
check "6a" "live seat worktree preserved by --apply" '[[ -d "$SEAT_WT" ]]'
rm -f "$REPO6/.herdr-swarm/seats.json"
"$SWEEP" "$REPO6" --apply >/dev/null 2>&1 || true
check "6b" "seatless merged worktree is swept" '[[ ! -d "$SEAT_WT" ]]'

# ── 7. Fix 2: --force keeps the worktree when the checkpoint commit fails
REPO7="$TEST_DIR/repo7"; mkdir -p "$REPO7"
git -C "$REPO7" init -q -b main
git -C "$REPO7" config user.email t@example.com; git -C "$REPO7" config user.name T
printf 'a\n' > "$REPO7/f.txt"; git -C "$REPO7" add f.txt; git -C "$REPO7" commit -qm init
WT7="$TEST_DIR/wt7"
git -C "$REPO7" worktree add -q -b b7 "$WT7"
printf 'edit\n' >> "$WT7/f.txt"
mkdir -p "$REPO7/.git/hooks"
printf '#!/bin/sh\nexit 1\n' > "$REPO7/.git/hooks/pre-commit"; chmod +x "$REPO7/.git/hooks/pre-commit"
"$SWEEP" "$REPO7" --apply --force >/dev/null 2>&1 || true
check "7a" "failed checkpoint keeps worktree and edit" '[[ -d "$WT7" ]] && grep -q edit "$WT7/f.txt"'
rm -f "$REPO7/.git/hooks/pre-commit"
printf 'ign\n' > "$WT7/ignored.log"; printf 'ignored.log\n' > "$REPO7/.git/info/exclude"
"$SWEEP" "$REPO7" --apply --force >/dev/null 2>&1 || true
check "7b" "git-ignored files keep the worktree" '[[ -d "$WT7" ]]'

# ── 8. sweep started in a linked worktree must not treat that seat as the root
REPO8="$TEST_DIR/repo8"; mkdir -p "$REPO8"
git -C "$REPO8" init -q -b main
git -C "$REPO8" config user.email t@example.com; git -C "$REPO8" config user.name T
printf 'base\n' > "$REPO8/f.txt"; git -C "$REPO8" add f.txt; git -C "$REPO8" commit -qm init
printf 'wip on main\n' >> "$REPO8/f.txt"
SEAT8="$REPO8/.herdr-swarm/worktrees/arch_1"
SEAT8B="$REPO8/.herdr-swarm/worktrees/arch_2"
mkdir -p "$REPO8/.herdr-swarm"
git -C "$REPO8" worktree add -q -b swarm/x/arch_1 "$SEAT8"
git -C "$REPO8" worktree add -q -b swarm/x/arch_2 "$SEAT8B"
printf '{"seats":[{"name":"arch_1","worktree_dir":"%s"},{"name":"arch_2","worktree_dir":"%s"}]}\n' \
  "$SEAT8" "$SEAT8B" > "$REPO8/.herdr-swarm/seats.json"
EXTRA8="$TEST_DIR/wt-extra8"
git -C "$REPO8" worktree add -q -b branch-extra8 "$EXTRA8"
before8=$(git -C "$REPO8" rev-parse HEAD)
OUT=$("$SWEEP" "$SEAT8" --apply --force)
RC=$?
check "8a" "sweep from a seat exits 0" '[[ "$RC" -eq 0 ]]'
check "8b" "main checkout is the root, not the seat" 'grep -F "[ROOT]" <<<"$OUT" | grep -F "$REPO8 [" | grep -q "root checkout"'
check "8c" "sibling live seat is preserved" '[[ -d "$SEAT8" && -d "$SEAT8B" ]]'
check "8d" "dirty main is not checkpoint-committed" '[[ "$(git -C "$REPO8" rev-parse HEAD)" == "$before8" ]] && grep -q "wip on main" "$REPO8/f.txt"'
check "8e" "clean merged non-seat is still removed" '[[ ! -d "$EXTRA8" ]]'

# ── 9. a locked worktree whose directory is gone stays registered
REPO9="$TEST_DIR/repo9"; mkdir -p "$REPO9"
git -C "$REPO9" init -q -b main
git -C "$REPO9" config user.email t@example.com; git -C "$REPO9" config user.name T
git -C "$REPO9" commit -q --allow-empty -m init
WT9="$TEST_DIR/wt-lockmiss"
git -C "$REPO9" worktree add -q -b branch-lockmiss "$WT9"
git -C "$REPO9" worktree lock "$WT9" --reason "keep"
rm -rf "$WT9"
OUT=$("$SWEEP" "$REPO9")
check "9a" "locked missing worktree is labeled locked" 'grep -F "[LOCKED]" <<<"$OUT" | grep -q "wt-lockmiss"'
check "9b" "locked missing worktree is not labeled missing" '! grep -F "[MISSING]" <<<"$OUT" | grep -q "wt-lockmiss"'
"$SWEEP" "$REPO9" --apply >/dev/null 2>&1 || true
check "9c" "apply leaves the locked registration in place" 'git -C "$REPO9" worktree list | grep -q "wt-lockmiss"'

# ── 10. --swarm-only: the blast radius is the swarm's own namespace (SWEEP-1)
# A dead seat (pid evidence, no pane recorded) is swept; a foreign worktree, a
# personal branch inside the worktrees dir, and a detached tree (the arbiter's
# integration worktree shape) all survive --apply --force --swarm-only.
REPO10="$TEST_DIR/repo10"; mkdir -p "$REPO10"
git -C "$REPO10" init -q -b main
git -C "$REPO10" config user.email t@example.com; git -C "$REPO10" config user.name T
printf 'base10\n' > "$REPO10/f.txt"; git -C "$REPO10" add f.txt; git -C "$REPO10" commit -qm init10
SLUG10=proj
WT10_SWARM="$REPO10/.herdr-swarm/worktrees/arch_1"
git -C "$REPO10" worktree add -q -b "swarm/${SLUG10}/arch_1" "$WT10_SWARM"
WT10_FOREIGN="$TEST_DIR/wt10-foreign"
git -C "$REPO10" branch foreign-m
git -C "$REPO10" worktree add -q "$WT10_FOREIGN" foreign-m
WT10_PERSONAL="$REPO10/.herdr-swarm/worktrees/personal"
git -C "$REPO10" branch personal-dev
git -C "$REPO10" worktree add -q "$WT10_PERSONAL" personal-dev
WT10_DETACHED="$REPO10/.herdr-swarm/worktrees/integration"
git -C "$REPO10" worktree add -q --detach "$WT10_DETACHED"
printf '{"seats":[{"name":"arch_1","worktree_dir":"%s","pid":99999999}]}\n' \
  "$WT10_SWARM" > "$REPO10/.herdr-swarm/seats.json"
RC=0; OUT=$("$SWEEP" "$REPO10" --apply --force --swarm-only --slug "$SLUG10" 2>&1) || RC=$?
check "10a" "--swarm-only apply exits 0" '[[ "$RC" -eq 0 ]]'
check "10b" "dead seat (dead pid, no pane) is swept" '[[ ! -d "$WT10_SWARM" ]]'
check "10c" "foreign worktree outside .herdr-swarm survives" '[[ -d "$WT10_FOREIGN" ]]'
check "10d" "personal branch inside the worktrees dir survives" '[[ -d "$WT10_PERSONAL" ]]'
check "10e" "detached tree inside the worktrees dir survives" '[[ -d "$WT10_DETACHED" ]]'
check "10f" "merged swarm branch itself is kept (provision re-attaches)" \
  'git -C "$REPO10" show-ref --verify --quiet refs/heads/swarm/proj/arch_1'

# ── 11. fail-closed liveness (SWEEP-1 amendment 1): a stubbed herdr pane list
STUBBIN="$TEST_DIR/herdr-bin"; mkdir -p "$STUBBIN"
cat > "$STUBBIN/herdr" <<'STUB'
#!/bin/sh
# test stub: `pane list` is controlled by the environment
if [ "$1" = "pane" ] && [ "$2" = "list" ]; then
  if [ -n "${PANE_LIST_FAIL:-}" ]; then
    printf 'stub: pane list failed\n' >&2
    exit 1
  fi
  if [ -n "${PANE_LIST_JSON:-}" ]; then
    printf '%s\n' "$PANE_LIST_JSON"
  else
    printf '{"result":{"panes":[]}}\n'
  fi
  exit 0
fi
exit 0
STUB
chmod +x "$STUBBIN/herdr"

REPO11="$TEST_DIR/repo11"; mkdir -p "$REPO11"
git -C "$REPO11" init -q -b main
git -C "$REPO11" config user.email t@example.com; git -C "$REPO11" config user.name T
printf 'base11\n' > "$REPO11/f.txt"; git -C "$REPO11" add f.txt; git -C "$REPO11" commit -qm init11
SLUG11=proj
mk_seat11() { # NAME -> worktree at .herdr-swarm/worktrees/NAME on swarm/proj/NAME
  git -C "$REPO11" worktree add -q -b "swarm/${SLUG11}/$1" "$REPO11/.herdr-swarm/worktrees/$1"
}
mk_seat11 arch_dead
printf 'dead-edit\n' >> "$REPO11/.herdr-swarm/worktrees/arch_dead/f.txt"
printf 'untracked-dead\n' > "$REPO11/.herdr-swarm/worktrees/arch_dead/scratch-dead.txt"
mk_seat11 arch_live
mk_seat11 arch_livepid
printf 'ahead\n' >> "$REPO11/.herdr-swarm/worktrees/arch_livepid/f.txt"
git -C "$REPO11/.herdr-swarm/worktrees/arch_livepid" commit -qam ahead
sleep 30 & LIVE_PID=$!
jq -cn --arg d1 "$REPO11/.herdr-swarm/worktrees/arch_dead" \
        --arg d2 "$REPO11/.herdr-swarm/worktrees/arch_live" \
        --arg d3 "$REPO11/.herdr-swarm/worktrees/arch_livepid" \
        --argjson pid "$LIVE_PID" \
  '{seats:[{name:"arch_dead",worktree_dir:$d1,pane:"p-dead"},
           {name:"arch_live",worktree_dir:$d2,pane:"p-live"},
           {name:"arch_livepid",worktree_dir:$d3,pid:$pid,pane:"p-absent"}]}' \
  > "$REPO11/.herdr-swarm/seats.json"
RC=0; OUT=$(PANE_LIST_JSON='{"result":{"panes":[{"pane_id":"p-live","cwd":"/tmp"}]}}' \
  PATH="$STUBBIN:$PATH" "$SWEEP" "$REPO11" --apply --force --swarm-only --slug "$SLUG11" 2>&1) || RC=$?
SALVAGE_BR=$(git -C "$REPO11" for-each-ref --format='%(refname:short)' \
  "refs/heads/salvage/${SLUG11}/arch_dead-*" | head -n1)
check "11a" "liveness sweep exits 0" '[[ "$RC" -eq 0 ]]'
check "11b" "dead-pane seat is swept" '[[ ! -d "$REPO11/.herdr-swarm/worktrees/arch_dead" ]]'
check "11c" "salvage branch exists for the dead seat" '[[ -n "$SALVAGE_BR" ]]'
check "11d" "salvage branch carries the tracked modification" \
  'git -C "$REPO11" show "$SALVAGE_BR:f.txt" | grep -q dead-edit'
check "11e" "auto-commit (add -A) carries the untracked file too" \
  'git -C "$REPO11" show "$SALVAGE_BR:scratch-dead.txt" | grep -q untracked-dead'
check "11f" "untracked cp -R copy lands in .herdr-swarm/salvage" \
  'find "$REPO11/.herdr-swarm/salvage" -name scratch-dead.txt | grep -q .'
check "11g" "audit note records the seat's branch" \
  'grep -r "swarm/proj/arch_dead" "$REPO11/.herdr-swarm/salvage"/arch_dead-*/AUDIT.txt'
check "11h" "stale branch is renamed into the salvage namespace" \
  '! git -C "$REPO11" show-ref --verify --quiet refs/heads/swarm/proj/arch_dead'
check "11i" "live-pane seat survives despite merged+clean (would be SAFE if dead)" \
  '[[ -d "$REPO11/.herdr-swarm/worktrees/arch_live" ]]'
check "11j" "live-pid seat survives despite absent pane and unmerged branch" \
  '[[ -d "$REPO11/.herdr-swarm/worktrees/arch_livepid" ]]'
kill "$LIVE_PID" 2>/dev/null || true
wait "$LIVE_PID" 2>/dev/null || true

# ── 11B. a failed pane query keeps every seat (fail-closed) with a warning
REPO11B="$TEST_DIR/repo11b"; mkdir -p "$REPO11B"
git -C "$REPO11B" init -q -b main
git -C "$REPO11B" config user.email t@example.com; git -C "$REPO11B" config user.name T
git -C "$REPO11B" commit -q --allow-empty -m init11b
git -C "$REPO11B" worktree add -q -b "swarm/${SLUG11}/arch_q" "$REPO11B/.herdr-swarm/worktrees/arch_q"
jq -cn --arg d "$REPO11B/.herdr-swarm/worktrees/arch_q" \
  '{seats:[{name:"arch_q",worktree_dir:$d,pane:"p-x"}]}' > "$REPO11B/.herdr-swarm/seats.json"
RC=0; OUT=$(PANE_LIST_FAIL=1 PATH="$STUBBIN:$PATH" \
  "$SWEEP" "$REPO11B" --apply --force --swarm-only --slug "$SLUG11" 2>&1) || RC=$?
check "11k" "query-failure seat is kept, not swept" '[[ -d "$REPO11B/.herdr-swarm/worktrees/arch_q" ]]'
check "11l" "query failure exits 0 (warn, not fail)" '[[ "$RC" -eq 0 ]]'
check "11m" "warning names the seat and the failed probe" \
  'grep -q "arch_q" <<<"$OUT" && grep -qi "pane query failed" <<<"$OUT"'

# ── 12. clean-but-unmerged dead seat: renamed into salvage and removed (design §4.B)
REPO12="$TEST_DIR/repo12"; mkdir -p "$REPO12"
git -C "$REPO12" init -q -b main
git -C "$REPO12" config user.email t@example.com; git -C "$REPO12" config user.name T
printf 'base12\n' > "$REPO12/f.txt"; git -C "$REPO12" add f.txt; git -C "$REPO12" commit -qm init12
git -C "$REPO12" worktree add -q -b "swarm/${SLUG11}/arch_cu" "$REPO12/.herdr-swarm/worktrees/arch_cu"
printf 'cu-work\n' >> "$REPO12/.herdr-swarm/worktrees/arch_cu/f.txt"
git -C "$REPO12/.herdr-swarm/worktrees/arch_cu" commit -qam cu
jq -cn --arg d "$REPO12/.herdr-swarm/worktrees/arch_cu" \
  '{seats:[{name:"arch_cu",worktree_dir:$d,pane:"p-z"}]}' > "$REPO12/.herdr-swarm/seats.json"
PATH="$STUBBIN:$PATH" "$SWEEP" "$REPO12" --apply --force --swarm-only --slug "$SLUG11" >/dev/null 2>&1 || true
CU_BR=$(git -C "$REPO12" for-each-ref --format='%(refname:short)' \
  "refs/heads/salvage/${SLUG11}/arch_cu-*" | head -n1)
check "12a" "clean unmerged dead seat worktree is removed" \
  '[[ ! -d "$REPO12/.herdr-swarm/worktrees/arch_cu" ]]'
check "12b" "its branch is renamed into the salvage namespace" \
  '[[ -n "$CU_BR" ]] && ! git -C "$REPO12" show-ref --verify --quiet refs/heads/swarm/proj/arch_cu'
check "12c" "the unmerged commit survives on the salvage branch" \
  'git -C "$REPO12" show "$CU_BR:f.txt" | grep -q cu-work'
# a fresh dead seat, swept without --force, is preserved (no data loss path)
git -C "$REPO12" worktree add -q -b "swarm/${SLUG11}/arch_nf" "$REPO12/.herdr-swarm/worktrees/arch_nf"
printf 'nf-work\n' >> "$REPO12/.herdr-swarm/worktrees/arch_nf/f.txt"
git -C "$REPO12/.herdr-swarm/worktrees/arch_nf" commit -qam nf
jq -cn --arg d "$REPO12/.herdr-swarm/worktrees/arch_nf" \
  '{seats:[{name:"arch_nf",worktree_dir:$d,pane:"p-z2"}]}' > "$REPO12/.herdr-swarm/seats.json"
PATH="$STUBBIN:$PATH" "$SWEEP" "$REPO12" --apply --swarm-only --slug "$SLUG11" >/dev/null 2>&1 || true
check "12d" "without --force the unmerged dead seat is preserved" \
  '[[ -d "$REPO12/.herdr-swarm/worktrees/arch_nf" ]]'

# ── 13. startup wiring (design §4.A.3) and the command reference (§4.E.2)
check "13a" "supervisor invokes the sweep pre-seating with --apply --force --swarm-only" \
  'grep -n -- "--apply --force --swarm-only" "$SCRIPT_DIR/herdr-loop-swarm.sh" | grep -q "worktree-sweep.sh"'
check "13b" "CLAUDE.md documents worktree-sweep.sh" \
  'grep -q "worktree-sweep.sh" "$SCRIPT_DIR/CLAUDE.md"'

# ── 14. SWEEP-2: the dirty path needs death evidence under --swarm-only
REPO14="$TEST_DIR/repo14"; mkdir -p "$REPO14"
git -C "$REPO14" init -q -b main
git -C "$REPO14" config user.email t@example.com; git -C "$REPO14" config user.name T
printf 'base14\n' > "$REPO14/f.txt"; git -C "$REPO14" add f.txt; git -C "$REPO14" commit -qm init14
# 14a: an unledgered dirty in-scope worktree survives --apply --force --swarm-only
git -C "$REPO14" worktree add -q -b "swarm/${SLUG11}/arch_unl" "$REPO14/.herdr-swarm/worktrees/arch_unl"
printf 'uncommitted\n' >> "$REPO14/.herdr-swarm/worktrees/arch_unl/f.txt"
RC=0; OUT=$(PATH="$STUBBIN:$PATH" \
  "$SWEEP" "$REPO14" --apply --force --swarm-only --slug "$SLUG11" 2>&1) || RC=$?
check "14a" "unledgered dirty worktree survives --apply --force --swarm-only" \
  '[[ -d "$REPO14/.herdr-swarm/worktrees/arch_unl" ]]'
check "14b" "the sweep warns that liveness was not established" \
  'grep -q "liveness not established" <<<"$OUT"'
check "14c" "preserving is not a failure" '[[ "$RC" -eq 0 ]]'
# 14d: a dead seat's dirty worktree is still force-salvaged, content recoverable
git -C "$REPO14" worktree add -q -b "swarm/${SLUG11}/arch_dd" "$REPO14/.herdr-swarm/worktrees/arch_dd"
printf 'dirty-work\n' >> "$REPO14/.herdr-swarm/worktrees/arch_dd/f.txt"
jq -cn --arg d "$REPO14/.herdr-swarm/worktrees/arch_dd" \
  '{seats:[{name:"arch_dd",worktree_dir:$d,pane:"p-z9"}]}' > "$REPO14/.herdr-swarm/seats.json"
PATH="$STUBBIN:$PATH" "$SWEEP" "$REPO14" --apply --force --swarm-only --slug "$SLUG11" >/dev/null 2>&1 || true
DD_BR=$(git -C "$REPO14" for-each-ref --format='%(refname:short)' "refs/heads/salvage/${SLUG11}/arch_dd*")
check "14d" "dead seat's dirty worktree is removed" '[[ ! -d "$REPO14/.herdr-swarm/worktrees/arch_dd" ]]'
check "14e" "its uncommitted change survives on the salvage branch" \
  '[[ -n "$DD_BR" ]] && git -C "$REPO14" show "$DD_BR:f.txt" | grep -q dirty-work'
# 14f: manual force (no --swarm-only) keeps the operator's --force contract
git -C "$REPO14" worktree add -q -b "swarm/${SLUG11}/arch_man" "$REPO14/.herdr-swarm/worktrees/arch_man"
printf 'manual\n' >> "$REPO14/.herdr-swarm/worktrees/arch_man/f.txt"
rm -f "$REPO14/.herdr-swarm/seats.json"
PATH="$STUBBIN:$PATH" "$SWEEP" "$REPO14" --apply --force --slug "$SLUG11" >/dev/null 2>&1 || true
check "14f" "manual --force still salvages a ledgerless dirty worktree" \
  '[[ ! -d "$REPO14/.herdr-swarm/worktrees/arch_man" ]]'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
