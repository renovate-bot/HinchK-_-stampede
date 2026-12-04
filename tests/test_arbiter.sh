#!/usr/bin/env bash
# tests/test_arbiter.sh — automated suite for lib/arbiter.sh (P2-4)
# Scratch git repo in /tmp/test-arb-$$; cleans up after itself. Exit 0 = pass.
#
# shellcheck disable=SC2016  # assertion bodies are single-quoted eval strings
# shellcheck disable=SC2034  # vars are consumed inside those eval strings
set -euo pipefail

# GATE-1 hygiene: $HERDR_PANE_ID is exported into every Herdr-managed pane
# (agent seats AND the supervisor's gate pane), and arbiter_promote now
# refuses when it finds a live agent in the calling pane. The suite is
# hermetic by design, so scrub the ambient identity here — promote tests
# then run the "unset → allow" branch deterministically no matter which
# pane launched them.
unset HERDR_PANE_ID

TEST_DIR=$(mktemp -d /tmp/test-arb-$$-XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
REPO="$TEST_DIR/repo"
Q="$REPO/.herdr-swarm/integration.jsonl"
SV="$REPO/.herdr-swarm/session-verdicts.jsonl"
IREF="refs/heads/swarm/ptest/integration"
PASS=0
FAIL=0

cleanup() { rm -rf "$TEST_DIR"; }
trap cleanup EXIT

ok()   { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
ck()   { # TICKET WANT_STATUS LABEL
  got=$(jq -r -s --arg t "$1" '[.[] | select((.ticket|tostring) == $t)] | .[-1].status // "none"' "$Q" 2>/dev/null || printf 'err')
  if [[ "$got" == "$2" ]]; then ok "$3"; else bad "$3 (wanted $2, got $got)"; fi
}
cks()  { # STRING-TICKET WANT_STATUS LABEL — repo ticket ids are strings (P3-4-spec)
  got=$(jq -r -s --arg t "$1" '[.[] | select((.ticket|tostring) == $t)] | .[-1].status // "none"' "$Q" 2>/dev/null || printf 'err')
  if [[ "$got" == "$2" ]]; then ok "$3"; else bad "$3 (wanted $2, got $got)"; fi
}

# shellcheck disable=SC1091  # sibling lib under test
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/arbiter.sh"

# The gate under test needs a bound: timeout(1), gtimeout(1), or the Python
# fallback in lib/gate_timeout.py (GATE-HERM-2). Fail once, with the remedy,
# instead of cascading into a dozen downstream assertion failures that all
# blame the arbiter for a missing binary (DOG-15).
if ! resolve_gate_timeout; then
  printf 'test_arbiter: cannot run — no runnable timeout(1) and no Python for lib/gate_timeout.py (remedy above)\n' >&2
  exit 1
fi

commit_at() { # DIR MSG — commit all in DIR, print sha
  git -C "$1" add -A >/dev/null
  git -C "$1" -c user.email=t@t -c user.name=t commit -q -m "$2"
  git -C "$1" rev-parse HEAD
}

export REPO_DIR="$REPO" STATE_DIR="$REPO/.herdr-swarm" PROJECT_SLUG="ptest" BASE_BRANCH="main"

echo "── arbiter suite (scratch: $REPO)"

# ── fixture ────────────────────────────────────────────────────────────────
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
printf '#!/bin/sh\nexit 0\n' > "$REPO/check.sh"
printf '.herdr-swarm/\n' > "$REPO/.gitignore"
sha_base=$(commit_at "$REPO" baseline)
export TEST_CMD="sh ./check.sh"

git -C "$REPO" branch "swarm/ptest/seat-a" main
git -C "$REPO" branch "swarm/ptest/seat-b" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wa" "swarm/ptest/seat-a"
printf 'alpha\n' > "$TEST_DIR/wa/alpha.txt"
SHA_A=$(commit_at "$TEST_DIR/wa" "seat-a work")
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wb" "swarm/ptest/seat-b"
printf 'bravo\n' > "$TEST_DIR/wb/bravo.txt"
SHA_B=$(commit_at "$TEST_DIR/wb" "seat-b work")
git -C "$REPO" branch "swarm/ptest/seat-c" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wc" "swarm/ptest/seat-c"

# ── 1. enqueue + supersession ──────────────────────────────────────────────
arbiter_enqueue 201 seat-a "$SHA_A"
arbiter_enqueue 202 seat-b "$SHA_B"
check "enqueue appends two queued records" \
  '[[ $(jq -s "[.[] | select(.status == \"queued\")] | length" "$Q") == 2 ]]'
check "queue stays JSONL (one object per line)" \
  '[[ $(jq -s "length" "$Q") == $(grep -c . "$Q") ]]'

arbiter_enqueue 201 seat-a "$SHA_A"          # identical re-enqueue
check "identical re-enqueue does not supersede" \
  '[[ $(jq -s "[.[] | select(.status == \"superseded\")] | length" "$Q") == 0 ]]'

git -C "$REPO" worktree add -q --detach "$TEST_DIR/wa2" "swarm/ptest/seat-a" 2>/dev/null || true
printf 'a2\n' > "$TEST_DIR/wa2/a2.txt"
SHA_A2=$(commit_at "$TEST_DIR/wa2" "seat-a v2")
arbiter_enqueue 201 seat-a "$SHA_A2"          # newer sha for same ticket
check "newer sha supersedes older queued record" \
  '[[ $(jq -s --arg s1 "$SHA_A" "[.[] | select(.sha == \$s1)] | map(select(.status == \"superseded\")) | length" "$Q") == 1 ]]'
# restore deterministic state: drop the A2 records, requeue A
jq -s --arg s2 "$SHA_A2" 'map(select(.sha != $s2)) | .[]' "$Q" > "$Q.tmp" && mv "$Q.tmp" "$Q"
arbiter_enqueue 201 seat-a "$SHA_A"
git -C "$REPO" worktree remove --force "$TEST_DIR/wa2" >/dev/null 2>&1 || true

# ── 2. drain: ff integration + diverged merge ─────────────────────────────
# ARB-SLUG-1: the integration ref is initialized EXPLICITLY — this fixture
# used to rely on drain's implicit create-if-missing, which is exactly the
# phantom-branch mechanism this suite now proves is gone.
arbiter_init_ref >/dev/null 2>&1
arbiter_drain 2>/dev/null
ck 201 integrated "drain: #201 integrated"
ck 202 integrated "drain: #202 integrated"
check "#201 gated sha is reachable from integration ref" \
  'git -C "$REPO" merge-base --is-ancestor "$SHA_A" '"$IREF"''
check "#202 gated sha is reachable from integration ref" \
  'git -C "$REPO" merge-base --is-ancestor "$SHA_B" '"$IREF"''
check "records log full-sha CAS integration_before" \
  '[[ $(jq -r -s --arg t3 201 "[.[] | select((.ticket|tostring) == \$t3 and .status == \"integrated\")] | .[0].integration_before | length" "$Q") == 40 ]]'
check "integration tree contains both seats' files (merge or ff chain)" '
  integ=$(git -C "$REPO" rev-parse '"$IREF"')
  git -C "$REPO" cat-file -p "${integ}:alpha.txt" | grep -q alpha \
    && git -C "$REPO" cat-file -p "${integ}:bravo.txt" | grep -q bravo'
check "main untouched by drain" \
  '[[ $(git -C "$REPO" rev-parse main) == "$sha_base" ]]'

# ── 2b. INTEG-REC-1: integration files a durable green verdict ─────────────
# #201 exercised the fast-forward path, #202 the off-branch --no-ff merge —
# both must land a supervisor-schema green record in session-verdicts.jsonl
# so ROUTE-5 docs sweeps find their precondition without a supervisor harvest.
check "drain created the session verdict log" \
  '[[ -f "$SV" ]]'
check "#201 (ff path) filed green verdict: full sha, exit 0, INTEGRATED line" \
  'jq -e -s --arg t 201 --arg s "$SHA_A" "any(.[]; (.ticket|tostring) == \$t and .sha == \$s and .seat == \"seat-a\" and .suite == \"green\" and .exit_code == 0 and .verdict == (\"INTEGRATED #\" + \$t + \" \" + \$s))" "$SV" >/dev/null'
check "#202 (merge path) filed green verdict: full sha, exit 0, INTEGRATED line" \
  'jq -e -s --arg t 202 --arg s "$SHA_B" "any(.[]; (.ticket|tostring) == \$t and .sha == \$s and .seat == \"seat-b\" and .suite == \"green\" and .exit_code == 0 and .verdict == (\"INTEGRATED #\" + \$t + \" \" + \$s))" "$SV" >/dev/null'

# 2c. canonicalisation: a short-sha enqueue still records the FULL 40-char sha
git -C "$REPO" branch "swarm/ptest/seat-n" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wn" "swarm/ptest/seat-n"
printf 'november\n' > "$TEST_DIR/wn/november.txt"
SHA_N=$(commit_at "$TEST_DIR/wn" "seat-n work")
arbiter_enqueue 214 seat-n "${SHA_N:0:7}"
arbiter_drain 2>/dev/null
ck 214 integrated "short-sha record still integrates"
check "verdict record carries the canonical full 40-char sha" \
  '[[ $(jq -r -s --arg t 214 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | .[0].sha | length" "$SV") == 40 ]]'
check "canonical sha equals the committed full sha" \
  '[[ $(jq -r -s --arg t 214 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | .[0].sha" "$SV") == "$SHA_N" ]]'

# ── 2d. HASH-1: evidence hash + host/pid on integration verdict rows ──────
check "#201 verdict row carries host (non-empty) and numeric pid" \
  'jq -e -s --arg t 201 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | .[0] | (.host | type == \"string\" and length > 0) and (.pid | type == \"number\")" "$SV" >/dev/null'
EXPECT_A_SHA=$(shasum -a 256 "$REPO/.herdr-swarm/gate-logs/arbiter-201-${SHA_A:0:7}.log" | awk '{print $1}')
check "#201 gate_log_sha256 matches an independent shasum -a 256 of the gate log" \
  '[[ $(jq -r -s --arg t 201 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | .[0].gate_log_sha256 // \"none\"" "$SV") == "'"$EXPECT_A_SHA"'" ]]'
# ungated integration (no TEST_CMD): host/pid still recorded, no hash fabricated
git -C "$REPO" branch "swarm/ptest/seat-p" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wp" "swarm/ptest/seat-p"
printf 'papa\n' > "$TEST_DIR/wp/papa.txt"
SHA_P=$(commit_at "$TEST_DIR/wp" "seat-p work")
TEST_CMD="" arbiter_enqueue 215 seat-p "$SHA_P" >/dev/null 2>&1
TEST_CMD="" arbiter_drain 2>/dev/null
ck 215 integrated "ungated integration completes (no TEST_CMD)"
check "#215 ungated row: host/pid present, gate_log_sha256 absent (never fabricated)" \
  'jq -e -s --arg t 215 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | .[0] | (.host | type == \"string\" and length > 0) and (.pid | type == \"number\") and (.gate_log_sha256 == null)" "$SV" >/dev/null'
# legacy rows without the fields keep parsing (HASH-1 backward compat)
printf '{"ts": 1, "ticket": "LEG-1", "sha": "deadbeef", "seat": "s-old", "suite": "green", "exit_code": 0}\n' >> "$SV"
check "legacy row without evidence fields reads clean via // empty" \
  '[[ -z $(jq -r -s --arg t LEG-1 "[.[] | select(.ticket == \$t)] | .[0].gate_log_sha256 // empty" "$SV") ]] && jq -e -s --arg t LEG-1 "any(.[]; .ticket == \$t and .suite == \"green\")" "$SV" >/dev/null'

# ── 3. conflict handling ───────────────────────────────────────────────────
printf 'ALPHA-CONFLICT\n' > "$TEST_DIR/wc/alpha.txt"
SHA_C=$(commit_at "$TEST_DIR/wc" "seat-c conflicting work")
arbiter_enqueue 203 seat-c "$SHA_C"
arbiter_drain 2>/dev/null
ck 203 conflict "conflicting branch recorded as conflict"
check "conflict files NO green verdict record (#203)" \
  '[[ $(jq -s --arg t 203 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | length" "$SV") == 0 ]]'
check "conflict record lists the file" \
  '[[ $(jq -r -s --arg t2 203 "[.[] | select((.ticket|tostring) == \$t2)] | .[-1].files[0]" "$Q") == "alpha.txt" ]]'
check "integration ref unmoved after conflict" \
  '[[ $(git -C "$REPO" rev-parse '"$IREF"') != "$SHA_C" ]]'
check "arbiter worktree clean after merge --abort" \
  '[[ -z "$(git -C "$REPO/.herdr-swarm/worktrees/integration-ptest" status --porcelain)" ]]'

# ── 4. integration_red leaves the ref unmoved ──────────────────────────────
printf 'RED\n' > "$TEST_DIR/wc/red.flag"
printf '#!/bin/sh\nif [ -f red.flag ]; then printf "\\342\\234\\226 FAILED: tests/test_fake.sh\\n" >&2; exit 1; fi\nexit 0\n' > "$TEST_DIR/wc/check.sh"
rm -f "$TEST_DIR/wc/alpha.txt"
SHA_R=$(commit_at "$TEST_DIR/wc" "breaks combined suite")
REF_BEFORE=$(git -C "$REPO" rev-parse "$IREF")
arbiter_enqueue 204 seat-c "$SHA_R"
RED_ERR=$(arbiter_drain 2>&1 >/dev/null)
ck 204 integration_red "RED combined tree recorded as integration_red"
# ARB-RED-MSG-1 (#168): the RED names the failing suite, in the message and the row.
check "RED message names the failing suite" \
  '[[ "$RED_ERR" == *"#204 integration gate RED in tests/test_fake.sh"* ]]'
check "integration_red row carries gate.failed_suite" \
  '[[ $(jq -r -s --arg t 204 "[.[] | select((.ticket|tostring) == \$t and .status == \"integration_red\")] | last | .gate.failed_suite" "$Q") == tests/test_fake.sh ]]'
check "RED integration files NO green verdict record (#204)" \
  '[[ $(jq -s --arg t 204 "[.[] | select((.ticket|tostring) == \$t and .suite == \"green\")] | length" "$SV") == 0 ]]'
check "integration ref NOT advanced on RED" \
  '[[ $(git -C "$REPO" rev-parse '"$IREF"') == "$REF_BEFORE" ]]'

# ── 4b. an ungateable gate is NOT a RED verdict (DOG-15) ───────────────────
# macOS ships no timeout(1), so `timeout N sh -c "$TEST_CMD"` exits 127 where
# coreutils is absent. That used to be recorded as integration_red —
# condemning a combined tree the gate had never actually measured, which is
# the one failure mode the gate exists to prevent. A gate that cannot run must
# leave the record queued, must not move the ref, and must still integrate
# normally once the binary is available.
git -C "$REPO" branch "swarm/ptest/seat-e" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/we" "swarm/ptest/seat-e"
printf 'echo\n' > "$TEST_DIR/we/echo.txt"
SHA_E=$(commit_at "$TEST_DIR/we" "seat-e work")
REF_PRE_UNGATED=$(git -C "$REPO" rev-parse "$IREF")
arbiter_enqueue 208 seat-e "$SHA_E"

export TIMEOUT_BIN="$TEST_DIR/no-such-timeout"   # resolver rejects it strictly
arbiter_drain 2>/dev/null
ck 208 queued "ungateable gate leaves the record queued (not integration_red)"
check "no integration_red recorded when the gate could not run" \
  '[[ $(jq -r -s --arg t 208 "[.[] | select((.ticket|tostring) == \$t and .status == \"integration_red\")] | length" "$Q") == 0 ]]'
check "missing timeout runner records an inconclusive gate without an exit code" \
  'jq -es "any(.[]; .ticket == \"208\" and .status == \"queued\" and .gate.result == \"undetermined\" and .gate.exit_code == null and .gate.log == null)" "$Q" >/dev/null'
check "integration ref unmoved when the gate could not run" \
  '[[ $(git -C "$REPO" rev-parse '"$IREF"') == "$REF_PRE_UNGATED" ]]'
unset TIMEOUT_BIN                                 # resolver re-probes PATH

# The same candidate can fail an assertion, hit a deadline, or never start
# its test executable. Only the assertion failure calls for worker repair.
TEST_CMD='test ! -f echo.txt' arbiter_drain 2>/dev/null
ck 208 integration_red "candidate assertion failure is integration_red"
check "assertion failure records exit 1" \
  'jq -es "any(.[]; .ticket == \"208\" and .status == \"integration_red\" and .gate.exit_code == 1)" "$Q" >/dev/null'
check "assertion failure leaves the integration ref unchanged" \
  '[[ $(git -C "$REPO" rev-parse "$IREF") == "$REF_PRE_UNGATED" ]]'

arbiter_enqueue 208 seat-e "$SHA_E"
TIMEOUT_ERR=$(SUITE_TIMEOUT_S=1 TEST_CMD='sleep 5' arbiter_drain 2>&1 >/dev/null)
ck 208 queued "timed-out gate stays queued for retry"
check "timed-out gate reports UNDETERMINED and records its exit code" \
  '[[ "$TIMEOUT_ERR" == *"UNDETERMINED"*"timed out"* ]] &&
   jq -es --arg sha "$SHA_E" "any(.[]; .ticket == \"208\" and .sha == \$sha and .status == \"queued\" and .gate.result == \"undetermined\" and .gate.exit_code == 124)" "$Q" >/dev/null'
check "timeout is visible in the Ops trace" \
  'jq -es "any(.[]; .event_type == \"arbiter.gate_unavailable\" and .ticket_num == \"208\" and .payload.exit_code == 124)" "$STATE_DIR"/traces/*.jsonl >/dev/null'
check "timeout leaves the integration ref unchanged" \
  '[[ $(git -C "$REPO" rev-parse "$IREF") == "$REF_PRE_UNGATED" ]]'

arbiter_enqueue 208 seat-e "$SHA_E"   # idempotent while the same candidate is queued
MISSING_ERR=$(TEST_CMD='./missing-test-executable' arbiter_drain 2>&1 >/dev/null)
ck 208 queued "missing test executable leaves the same candidate queued"
check "missing executable reports UNDETERMINED and records exit 127" \
  '[[ "$MISSING_ERR" == *"UNDETERMINED"*"not found"* ]] &&
   jq -es --arg sha "$SHA_E" "any(.[]; .ticket == \"208\" and .sha == \$sha and .status == \"queued\" and .gate.result == \"undetermined\" and .gate.exit_code == 127)" "$Q" >/dev/null'
check "missing executable leaves the integration ref unchanged" \
  '[[ $(git -C "$REPO" rev-parse "$IREF") == "$REF_PRE_UNGATED" ]]'
check "inconclusive attempts created no worker handback or green verdict" \
  '[[ $(jq -s "[.[] | select(.ticket == \"208\" and .status == \"integration_red\")] | length" "$Q") == 1 ]] &&
   jq -es "all(.[]; .ticket != \"208\" or .suite != \"green\")" "$SV" >/dev/null'

# A script invoked through sh can also be missing. dash returns 2 here, so
# check the runner diagnostic rather than treating every suite exit 2 as red.
MISSING_SCRIPT_ERR=$(TEST_CMD='sh ./missing-test-script' arbiter_drain 2>&1 >/dev/null)
check "missing shell script leaves the same candidate queued" \
  '[[ "$MISSING_SCRIPT_ERR" == *"UNDETERMINED"* ]] &&
   jq -es "any(.[]; .ticket == \"208\" and .status == \"queued\" and .gate.result == \"undetermined\" and (.gate.exit_code == 127 or .gate.exit_code == 2))" "$Q" >/dev/null &&
   [[ $(git -C "$REPO" rev-parse "$IREF") == "$REF_PRE_UNGATED" ]]'

arbiter_drain 2>/dev/null
ck 208 integrated "same candidate integrates when the test command is restored"
check "successful retry clears the queued gate failure" \
  'jq -es "any(.[]; .ticket == \"208\" and .status == \"integrated\" and .gate == null)" "$Q" >/dev/null &&
   git -C "$REPO" merge-base --is-ancestor "$SHA_E" "$IREF"'
check "a retry preserves the earlier red gate log and files new green evidence" \
  'old_log=$(jq -rs "map(select(.ticket == \"208\" and .status == \"integration_red\")) | last | .gate.log" "$Q") &&
   new_log=$(jq -rs "map(select(.ticket == \"208\" and .suite == \"green\")) | last | .log" "$SV") &&
   [[ "$new_log" != "$old_log" && -f "$new_log" && -f "$old_log" ]]'

# ── 5. CAS: tip moved during the gate → retry ──────────────────────────────
# The gate command races the CAS: it advances the integration ref to a NEW
# commit (not I0), so the compare-and-swap must reject.
printf '#!/bin/sh\nc=$(git commit-tree HEAD^{tree} -p HEAD -m racer)\ngit update-ref refs/heads/swarm/ptest/integration "$c"; exit 0\n' > "$TEST_DIR/wc/check.sh"
rm -f "$TEST_DIR/wc/red.flag"
SHA_M=$(commit_at "$TEST_DIR/wc" "gate mutates ref")
arbiter_enqueue 205 seat-c "$SHA_M"
arbiter_drain 2>/dev/null
ck 205 retry "concurrent ref move during gate → CAS retry"

# repair the integration line: the racer's check.sh is still in the tree;
# land an exit-0 gate so later scenarios gate cleanly
printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/wc/check.sh"
SHA_FIX=$(commit_at "$TEST_DIR/wc" "restore gate after racer")
arbiter_enqueue 207 seat-c "$SHA_FIX"
arbiter_drain 2>/dev/null
ck 207 integrated "post-racer repair integrated"

# ── 6. gated sha, not branch tip ───────────────────────────────────────────
git -C "$REPO" branch "swarm/ptest/seat-d" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wd" "swarm/ptest/seat-d"
printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/wd/check.sh"
printf 'v1\n' > "$TEST_DIR/wd/feature.txt"
SHA_D1=$(commit_at "$TEST_DIR/wd" "gated state")
arbiter_enqueue 206 seat-d "$SHA_D1"
printf 'v2-sneaky\n' > "$TEST_DIR/wd/feature.txt"
commit_at "$TEST_DIR/wd" "post-verdict tip commit" >/dev/null
arbiter_drain 2>/dev/null
ck 206 integrated "gated sha integrated despite newer branch tip"
check "integration contains GATED content, not tip" \
  'git -C "$REPO" cat-file -p "${SHA_D1}:feature.txt" | grep -q "v1"'

# ── 7. promotion (local mode) — human-gated (DOG-12) ───────────────────────
# 7a. unconfirmed promote refuses with the human-action message and moves nothing
MAIN_BEFORE=$(git -C "$REPO" rev-parse main)
if arbiter_promote >/dev/null 2>"$TEST_DIR/promote-refusal.txt"; then bad "unconfirmed promote refused"; else ok "unconfirmed promote refused"; fi
if grep -qi "human" "$TEST_DIR/promote-refusal.txt" \
   && grep -q -- "--confirm" "$TEST_DIR/promote-refusal.txt" \
   && grep -q "PROMOTE_CONFIRM=1" "$TEST_DIR/promote-refusal.txt"; then
  ok "refusal names the required human action"
else
  bad "refusal names the required human action"
fi
check "main unmoved after unconfirmed promote" \
  '[[ $(git -C "$REPO" rev-parse main) == "$MAIN_BEFORE" ]]'
check "refusal flips no records to promoted" \
  '[[ $(jq -s "[.[] | select(.status == \"promoted\")] | length" "$Q") == 0 ]]'

# 7b. dirty-root guard still applies WITH explicit confirmation
printf 'dirty\n' > "$REPO/stray.txt"
if arbiter_promote --confirm >/dev/null 2>&1; then bad "dirty root promote refused"; else ok "dirty root promote refused"; fi
rm "$REPO/stray.txt"

# 7c. confirmed promote (env form) behaves exactly as the pre-guardrail promote
( export PROMOTE_CONFIRM=1; arbiter_promote >/dev/null 2>&1 )
check "confirmed promote ff-advances main to integration" \
  '[[ $(git -C "$REPO" rev-parse main) == $(git -C "$REPO" rev-parse '"$IREF"') ]]'
check "root tree clean after promote" \
  '[[ -z "$(git -C "$REPO" status --porcelain)" ]]'
check "integrated records marked promoted" \
  '[[ $(jq -s "[.[] | select(.status == \"promoted\")] | length" "$Q") -ge 2 ]]'

# ── 7d. promote pane-identity gate (GATE-1) — fail-closed ──────────────────
# The gate's own logic runs against a stubbed `herdr` with HERDR_PANE_ID set
# per-command; the wiring is proven by REDEFINING _arb_promote_pane_check
# after sourcing (spec §4) — there is deliberately no env bypass to toggle.
PANE_ERR="$TEST_DIR/pane-check.txt"
MAIN_7D=$(git -C "$REPO" rev-parse main)

herdr() { # stub: one recognized agent parked in pane wT:p9
  [[ "${1:-}" == "agent" && "${2:-}" == "list" ]] \
    && printf '{"result":{"agents":[{"name":"stub-agent","pane_id":"wT:p9"}]}}\n' \
    || return 1
}

# (a) pane occupied by a recognized agent: refuse, naming the pane, move nothing
if HERDR_PANE_ID="wT:p9" arbiter_promote --confirm >/dev/null 2>"$PANE_ERR"; then
  bad "agent-occupied pane: promote refused"
else
  ok "agent-occupied pane: promote refused"
fi
grep -q "occupied by a recognized agent" "$PANE_ERR" && grep -q "wT:p9" "$PANE_ERR" \
  && ok "agent-pane refusal names pane + reason" \
  || bad "agent-pane refusal names pane + reason"
check "agent-pane refusal moved no ref" \
  '[[ $(git -C "$REPO" rev-parse main) == "$MAIN_7D" ]]'

# (b) herdr query fails: refuse (ambiguous state is not safe state)
herdr() { return 1; }
if HERDR_PANE_ID="wT:p9" arbiter_promote --confirm >/dev/null 2>"$PANE_ERR"; then
  bad "unqueryable pane: promote refused"
else
  ok "unqueryable pane: promote refused"
fi
grep -q "could not query herdr agent state" "$PANE_ERR" \
  && ok "query-failure refusal explains itself" \
  || bad "query-failure refusal explains itself"

# (c) Herdr-managed pane with no agent attached: allow (ff no-op completes)
herdr() { # stub: agent exists, but in some other pane
  [[ "${1:-}" == "agent" && "${2:-}" == "list" ]] \
    && printf '{"result":{"agents":[{"name":"stub-agent","pane_id":"wT:p1"}]}}\n' \
    || return 1
}
if HERDR_PANE_ID="wT:p9" arbiter_promote --confirm >/dev/null 2>&1; then
  ok "agentless managed pane: promote allowed"
else
  bad "agentless managed pane: promote allowed"
fi

# (d) wiring: a refusing pane check gates BOTH the local and --pr paths
saved_check=$(declare -f _arb_promote_pane_check)
_arb_promote_pane_check() { return 1; }
arbiter_promote --confirm >/dev/null 2>&1 \
  && bad "wiring: local promote gated by pane check" \
  || ok "wiring: local promote gated by pane check"
arbiter_promote --pr --confirm >/dev/null 2>&1 \
  && bad "wiring: --pr promote gated by pane check" \
  || ok "wiring: --pr promote gated by pane check"
eval "$saved_check"

# (e) unstubbed check, no Herdr context: the hermetic allow path (as 7b/7c)
unset -f herdr
arbiter_promote --confirm >/dev/null 2>&1 \
  && ok "no pane context: unstubbed check allows" \
  || bad "no pane context: unstubbed check allows"

# ── 7f. session-scoped promote grant (GRANT-1) ─────────────────────────────
# The grant is the human's one-per-session opt-in: creation is pane-gated
# exactly like promote, a valid grant waives pane check + confirm for
# promote calls, expiry/revoke/malformed files behave as no grant at all.
GRANT="$REPO/.herdr-swarm/promote-grant.json"

# (a) grant creation from a non-agent context writes the structured file
rm -f "$GRANT"
arbiter_grant_session --ttl 600 >/dev/null 2>&1 \
  && ok "grant-session succeeds from non-agent context" \
  || bad "grant-session refused from non-agent context"
jq -e --arg p "no-herdr-context" \
  '(.granted_at | type == "number") and (.expires_at | type == "number") and (.granted_from_pane == $p) and (.expires_at - .granted_at == 600)' \
  "$GRANT" >/dev/null 2>&1 \
  && ok "grant file carries granted_at/expires_at/TTL/pane origin" \
  || bad "grant file malformed: $(cat "$GRANT" 2>/dev/null)"

# (b) grant creation from an agent pane refuses, writes nothing
herdr() { # stub: agent parked in this pane
  [[ "${1:-}" == "agent" && "${2:-}" == "list" ]] \
    && printf '{"result":{"agents":[{"name":"stub-agent","pane_id":"wT:p9"}]}}\n' \
    || return 1
}
if HERDR_PANE_ID="wT:p9" arbiter_grant_session --ttl 600 >/dev/null 2>&1; then
  bad "grant-session refuses from agent pane"
else
  ok "grant-session refuses from agent pane"
fi
rm -f "$GRANT"
if HERDR_PANE_ID="wT:p9" arbiter_grant_session --ttl 600 >/dev/null 2>&1; then :; fi
[[ ! -f "$GRANT" ]] \
  && ok "refused grant writes no file" || bad "refused grant wrote a file"

# (c) valid grant: promote needs neither --confirm nor a clean pane
arbiter_grant_session --ttl 600 >/dev/null 2>&1
if HERDR_PANE_ID="wT:p9" arbiter_promote >/dev/null 2>&1; then
  ok "grant-gated promote succeeds from an agent pane, no flags"
else
  bad "grant-gated promote refused (grant not honored)"
fi
rm -f "$GRANT"

# (d) expiry: a past expires_at behaves as no grant
jq -cn --argjson now "$(date +%s)" '{granted_at: ($now - 7200), expires_at: ($now - 3600), granted_from_pane: "no-herdr-context"}' > "$GRANT"
if HERDR_PANE_ID="wT:p9" arbiter_promote >/dev/null 2>&1; then
  bad "expired grant still authorizes promote"
else
  ok "expired grant behaves as no grant"
fi
# malformed file likewise
printf 'not json at all\n' > "$GRANT"
if HERDR_PANE_ID="wT:p9" arbiter_promote >/dev/null 2>&1; then
  bad "malformed grant file still authorizes promote"
else
  ok "malformed grant file behaves as no grant"
fi
rm -f "$GRANT"

# (e) revoke: pane-gated itself, and a revoked session refuses promote again
arbiter_grant_session --ttl 600 >/dev/null 2>&1
if HERDR_PANE_ID="wT:p9" arbiter_revoke_session >/dev/null 2>&1; then
  bad "revoke-session refuses from agent pane"
else
  ok "revoke-session refuses from agent pane"
fi
[[ -f "$GRANT" ]] \
  && ok "agent-paned revoke left the grant in place" || bad "agent-paned revoke deleted the grant"
arbiter_revoke_session >/dev/null 2>&1
[[ ! -f "$GRANT" ]] \
  && ok "revoke-session removes the grant file" || bad "grant survived revoke"
if arbiter_promote >/dev/null 2>&1; then
  bad "post-revoke promote without confirm refuses"
else
  ok "post-revoke promote without confirm refuses"
fi
unset -f herdr

# ── 8. PR body generation (no network) ─────────────────────────────────────
arbiter_pr_body "$REPO/.herdr-swarm/pr-body.md"
check "PR body lists integrated tickets with Closes lines" \
  'grep -q "Closes #206" "$REPO/.herdr-swarm/pr-body.md"'

# ── 9. string ticket ids (repo vocabulary: frontmatter id like P3-4-spec) ──
# The queue must accept the ids maps/tickets actually uses — the pm branch
# reconciliation enqueues them verbatim.
git -C "$REPO" branch "swarm/ptest/seat-s" "$sha_base"
git -C "$REPO" worktree add -q --detach "$TEST_DIR/ws" "swarm/ptest/seat-s"
printf 'sigma\n' > "$TEST_DIR/ws/sigma.txt"
SHA_S=$(commit_at "$TEST_DIR/ws" "seat-s work")
if arbiter_enqueue "P3-4-spec" seat-s "$SHA_S" 2>/dev/null; then ok "string ticket enqueues"; else bad "string ticket enqueues"; fi
arbiter_drain >/dev/null 2>&1
cks "P3-4-spec" integrated "string ticket drains to integrated"
check "string ticket merge commit references the string id" \
  'git -C "$REPO" log --format=%s -1 "$(git -C "$REPO" rev-parse '"$IREF"')" | grep -q "integrate #P3-4-spec"'
if arbiter_enqueue "P3-4-spec" seat-s "$SHA_S" 2>/dev/null; then ok "string re-enqueue tolerated"; else bad "string re-enqueue tolerated"; fi

# ── 10. auto-wire: enqueue triggers drain in the same call (PROVE-4) ───────
# A green enqueue must not sit queued until an operator runs drain. The
# trigger is exercised end-to-end: ff integration with no separate drain
# call, conflict hand-back, CLI parity, and lock serialization.
arbiter_drain 2>/dev/null   # section 9's tolerated re-enqueue left a queued record
MAIN_AUTO=$(git -C "$REPO" rev-parse main)
check "queued_count predicate: 0 on a drained queue" \
  '[[ $(arbiter_queued_count) == 0 ]]'

git -C "$REPO" branch "swarm/ptest/seat-f" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wf" "swarm/ptest/seat-f"
printf 'foxtrot-alpha\n' > "$TEST_DIR/wf/alpha.txt"
printf 'foxtrot\n' > "$TEST_DIR/wf/foxtrot.txt"
SHA_F=$(commit_at "$TEST_DIR/wf" "seat-f work")
check "queued_count predicate: 1 after an enqueue" \
  'arbiter_enqueue 209 seat-f "$SHA_F" >/dev/null 2>&1; [[ $(arbiter_queued_count) == 1 ]]'
arbiter_enqueue_and_drain 209 seat-f "$SHA_F" 2>/dev/null
ck 209 integrated "auto-wire: enqueue_and_drain integrates without a separate drain"
check "auto-wire advanced the integration ref past main" \
  'git -C "$REPO" merge-base --is-ancestor "$SHA_F" '"$IREF"' && [[ $(git -C "$REPO" rev-parse '"$IREF"') != "$MAIN_AUTO" ]]'
check "auto-wire leaves the queue drained" \
  '[[ $(arbiter_queued_count) == 0 ]]'
check "auto-wire never touches main" \
  '[[ $(git -C "$REPO" rev-parse main) == "$MAIN_AUTO" ]]'

# conflict during auto-drain: aborted + recorded + ref unmoved (ADR 0009
# invariant unchanged — the arbiter never resolves conflicts itself)
git -C "$REPO" branch "swarm/ptest/seat-g" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wg" "swarm/ptest/seat-g"
printf 'ALPHA-CONFLICT\n' > "$TEST_DIR/wg/alpha.txt"
SHA_G=$(commit_at "$TEST_DIR/wg" "seat-g conflicting work")
REF_PRE_G=$(git -C "$REPO" rev-parse "$IREF")
arbiter_enqueue_and_drain 210 seat-g "$SHA_G" 2>/dev/null
ck 210 conflict "auto-wire conflict aborts and records (no automatic resolution)"
check "auto-wire conflict leaves the integration ref unmoved" \
  '[[ $(git -C "$REPO" rev-parse '"$IREF"') == "$REF_PRE_G" ]]'
check "auto-wire conflict lists the conflicting file" \
  '[[ $(jq -r -s --arg t2 210 "[.[] | select((.ticket|tostring) == \$t2)] | .[-1].files[0]" "$Q") == "alpha.txt" ]]'
check "auto-wire conflict never touches main" \
  '[[ $(git -C "$REPO" rev-parse main) == "$MAIN_AUTO" ]]'

# CLI enqueue now preserves a human drain decision. seat-g's follow-up
# restores alpha.txt to its base content so the merge is clean.
printf 'alpha\n' > "$TEST_DIR/wg/alpha.txt"
printf 'golf\n' > "$TEST_DIR/wg/golf.txt"
SHA_G2=$(commit_at "$TEST_DIR/wg" "seat-g clean work")
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/arbiter.sh" \
  enqueue 211 seat-g "$SHA_G2" >/dev/null 2>&1
ck 211 queued "CLI enqueue leaves the candidate queued"
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/arbiter.sh" drain >/dev/null 2>&1
ck 211 integrated "explicit CLI drain integrates the candidate"
check "CLI drain never touches main" \
  '[[ $(git -C "$REPO" rev-parse main) == "$MAIN_AUTO" ]]'

# serialization: while another drain holds arbiter.lock, enqueue_and_drain
# defers (record stays queued, ref unmoved) and the record integrates once
# the lock frees — auto-wiring adds no new lock, it reuses the existing one.
git -C "$REPO" branch "swarm/ptest/seat-h" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wh" "swarm/ptest/seat-h"
printf 'hotel\n' > "$TEST_DIR/wh/hotel.txt"
SHA_H=$(commit_at "$TEST_DIR/wh" "seat-h work")
mkdir -p "$REPO/.herdr-swarm/arbiter.lock"
printf '%s\n' "$$" > "$REPO/.herdr-swarm/arbiter.lock/pid"   # live holder: this shell
REF_PRE_H=$(git -C "$REPO" rev-parse "$IREF")
ARBITER_TMP_SLEEP=0.02   # bounded loser wait: 50 tries × 0.02s ≈ 1s
arbiter_enqueue_and_drain 212 seat-h "$SHA_H" 2>/dev/null
ck 212 queued "drain defers while another drain holds the lock"
check "deferred auto-wire leaves the integration ref unmoved" \
  '[[ $(git -C "$REPO" rev-parse '"$IREF"') == "$REF_PRE_H" ]]'
rm -rf "$REPO/.herdr-swarm/arbiter.lock"
arbiter_drain 2>/dev/null
ck 212 integrated "deferred record integrates once the lock frees"

# ── 11. killed drain process does not block later drains (PROVE-7) ─────────
# PROVE-4's auto-drain originally ran `arbiter_drain` inside a forked
# subshell, where bash's $$ still reports the parent — so arbiter_lock
# recorded the supervisor's pid as holder, and a drain killed mid-gate left
# a lock that never went stale. The drain must run as its own process
# (lock pid == the drain job's pid), and a dead holder must be evictable.
ARB_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/arbiter.sh"
git -C "$REPO" branch "swarm/ptest/seat-k" main
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wk" "swarm/ptest/seat-k"
printf 'kilo\n' > "$TEST_DIR/wk/kilo.txt"
SHA_K=$(commit_at "$TEST_DIR/wk" "seat-k work")
arbiter_enqueue 213 seat-k "$SHA_K" >/dev/null 2>&1
# spawn a real drain process whose gate sleeps, so it holds arbiter.lock
TEST_CMD="sleep 5" bash "$ARB_LIB" drain >>"$TEST_DIR/drain-killed.log" 2>&1 &
KILLED_PID=$!
n=0
until [[ -f "$REPO/.herdr-swarm/arbiter.lock/pid" ]] || (( n >= 50 )); do sleep 0.1; n=$((n + 1)); done
check "separate-process drain records its OWN pid in the lock" \
  '[[ "$(cat "$REPO/.herdr-swarm/arbiter.lock/pid" 2>/dev/null)" == "$KILLED_PID" ]]'
kill -9 "$KILLED_PID" 2>/dev/null || true
wait "$KILLED_PID" 2>/dev/null || true
check "killed drain leaves the lock behind (stale holder)" \
  '[[ -d "$REPO/.herdr-swarm/arbiter.lock" ]]'
arbiter_enqueue_and_drain 213 seat-k "$SHA_K" 2>/dev/null
ck 213 integrated "stale lock evicted — killed drain does not block later drains"
check "recovering drain acquires and releases the lock cleanly" \
  '[[ ! -d "$REPO/.herdr-swarm/arbiter.lock" ]]'

# ── 10. fail-closed integration ref + canonical slug (ARB-SLUG-1) ──────────
# A slug that resolves to a missing integration ref (wrong source, typo, or
# the supervisor/launcher disagreement that created a phantom fork rooted at
# main) must REFUSE — never fall back to base and never create the ref.
PHANTOM_REF="refs/heads/swarm/phantom-slug/integration"
SHA_PH=$(git -C "$REPO" rev-parse main)
printf '{"ts": 1, "ticket": "PH-1", "seat": "seat-x", "sha": "%s", "status": "queued"}\n' "$SHA_PH" >> "$Q"
PH_ERR="$TEST_DIR/phantom-refusal.txt"
if PROJECT_SLUG=phantom-slug arbiter_drain >/dev/null 2>"$PH_ERR"; then
  bad "10a missing integration ref: drain refuses"
else
  ok "10a missing integration ref: drain refuses"
fi
grep -q "REFUSED" "$PH_ERR" && grep -q "init-ref" "$PH_ERR" \
  && ok "10b refusal names the ref and the explicit init remedy" \
  || bad "10b refusal text: $(head -2 "$PH_ERR")"
check "10c no phantom branch created by the refusal" \
  '! git -C "$REPO" show-ref --verify --quiet '"$PHANTOM_REF"''
ck PH-1 queued "10d queued record untouched by the refused drain"

# explicit one-time init creates it; re-init refuses
if PROJECT_SLUG=phantom-slug arbiter_init_ref >/dev/null 2>&1; then
  ok "10e init-ref creates the missing integration ref"
else
  bad "10e init-ref failed"
fi
check "10f init rooted the ref at the base branch" \
  '[[ "$(git -C "$REPO" rev-parse '"$PHANTOM_REF"')" == "$SHA_PH" ]]'
if PROJECT_SLUG=phantom-slug arbiter_init_ref >/dev/null 2>&1; then
  bad "10g re-init of an existing ref refuses"
else
  ok "10g re-init of an existing ref refuses"
fi

# with the ref initialized, the queued record drains cleanly
PROJECT_SLUG=phantom-slug arbiter_drain >/dev/null 2>&1
ck PH-1 integrated "10h drain proceeds once the ref exists explicitly"

# slug resolution precedence: explicit env > [swarm] name > basename
slug_of() { ( eval "$1 _arb_cfg" >/dev/null 2>&1; printf '%s' "${ARB_SLUG:-}" ); }
[[ "$(slug_of 'PROJECT_SLUG=env-slug; SWARM_CONFIG_NAME=cfg-name;')" == "env-slug" ]] \
  && ok "10i explicit PROJECT_SLUG wins" || bad "10i precedence: $(slug_of 'PROJECT_SLUG=env-slug; SWARM_CONFIG_NAME=cfg-name;')"
[[ "$(slug_of 'unset PROJECT_SLUG; SWARM_CONFIG_NAME=cfg-name;')" == "cfg-name" ]] \
  && ok "10j config [swarm] name is the canonical default" || bad "10j config name not honored"
[[ "$(slug_of 'unset PROJECT_SLUG; unset SWARM_CONFIG_NAME;')" == "repo" ]] \
  && ok "10k basename is the last-resort fallback" || bad "10k fallback: $(slug_of 'unset PROJECT_SLUG; unset SWARM_CONFIG_NAME;')"

# ── 12. a stuck arbiter worktree is never gated as the candidate ───────────
# A failed checkout used to leave the old tree in place, gated green.
git -C "$REPO" branch "swarm/ptest/seat-w" "$IREF"
git -C "$REPO" worktree add -q --detach "$TEST_DIR/ww" "swarm/ptest/seat-w"
printf '#!/bin/sh\nexit 1\n' > "$TEST_DIR/ww/check.sh"
SHA_W=$(commit_at "$TEST_DIR/ww" "seat-w breaks the suite")
IREF_S0=$(git -C "$REPO" rev-parse "$IREF")
ARB_WT_LOCK="$(git -C "$REPO/.herdr-swarm/worktrees/integration-ptest" rev-parse --absolute-git-dir)/index.lock"
: > "$ARB_WT_LOCK"
arbiter_enqueue 216 seat-w "$SHA_W"
arbiter_drain 2>/dev/null
ck 216 queued "stuck arbiter worktree: record left queued, never gated"
check "stuck arbiter worktree: stall is visible in telemetry" 'grep -q "arbiter worktree unusable" "$REPO"/.herdr-swarm/traces/*.jsonl'
check "stuck arbiter worktree: integration ref unmoved" \
  '[[ "$(git -C "$REPO" rev-parse '"$IREF"')" == "$IREF_S0" ]]'
rm -f "$ARB_WT_LOCK"
arbiter_drain 2>/dev/null
ck 216 integration_red "worktree freed: the candidate's own suite is gated (RED)"

# A worktree dir without its .git link resolves to the ROOT repo.
ROOT_HEAD_S0=$(git -C "$REPO" rev-parse --abbrev-ref HEAD)
mv "$REPO/.herdr-swarm/worktrees/integration-ptest/.git" "$TEST_DIR/arb-wt-gitlink"
jq -s -c 'map(if .ticket == "216" then .status = "queued" else . end) | .[]' "$Q" > "$Q.tmp" && mv "$Q.tmp" "$Q"
arbiter_drain 2>/dev/null
ck 216 queued "unlinked arbiter worktree: record left queued"
check "unlinked arbiter worktree: root checkout stays on its branch" \
  '[[ "$(git -C "$REPO" rev-parse --abbrev-ref HEAD)" == "$ROOT_HEAD_S0" ]]'
mv "$TEST_DIR/arb-wt-gitlink" "$REPO/.herdr-swarm/worktrees/integration-ptest/.git"
arbiter_drain 2>/dev/null
ck 216 integration_red "worktree relinked: drain resumes"

# ── 11: seeded-regression pair — CAS drops expected-old (SEEDED-1) ─────────
# The pair discipline (tests/helpers/seed.sh): the §5 race scenario must go
# RED when the compare-and-swap is seeded into a plain update-ref — the
# exact silent concurrency-loser ADR 0009 exists to reject. The healthy
# half replays the race (gate advances the ref mid-run → CAS rejects,
# record retry); the seeded half plants the defect in _arb_integrate and
# asserts the SAME retry assertion fails (the racer's tip is overwritten).
# shellcheck disable=SC1091  # shared seeded-pair helper (SEEDED-1)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/seed.sh"

printf '#!/bin/sh\nc=$(git commit-tree HEAD^{tree} -p HEAD -m racer-sd1)\ngit update-ref '"$IREF"' "$c"; exit 0\n' > "$TEST_DIR/wc/check.sh"
SHA_SD1=$(commit_at "$TEST_DIR/wc" "sd racer 1")
arbiter_enqueue sd1 seat-sd "$SHA_SD1"
arbiter_drain 2>/dev/null
ck sd1 retry "healthy half: concurrent ref move during gate → CAS retry"

SHA_SD2=$(commit_at "$TEST_DIR/wc" "sd racer 2")
arbiter_enqueue sd2 seat-sd "$SHA_SD2"
sd2_last() { jq -r -s --arg t sd2 '[.[] | select((.ticket|tostring) == $t)] | .[-1].status // "none"' "$Q" 2>/dev/null; }
if with_seeded_defect _arb_queue_write \
  's/update-ref "\$ARB_REF" "\$candidate" "\$i0"/update-ref "$ARB_REF" "$candidate"/' \
  'arbiter_drain >/dev/null 2>&1; [[ "$(sd2_last)" == "retry" ]]'; then
  ok "seeded half: retry assertion FAILS when expected-old is dropped (teeth proven)"
else
  bad "seeded half: assertion passed despite dropped expected-old — no teeth"
fi
# the seed's drain overwrote the racer's tip; nothing follows that reads it

# ── ARB-NUM: legacy numeric-ticket rows must transition (found 2026-11-06) ──
# Pre-ARB-STR enqueues wrote numeric ids via --argjson (auto-queue mode uses
# GitHub issue numbers). jq's == is type-strict, so the queue's raw
# `.ticket == $t` comparisons could never match those rows: status writes
# silently no-opped and every drain re-processed the record — one empty merge
# commit per pass. Seed the exact bytes --argjson wrote and prove all three
# transitions now match across the type gap.
num_seed() { # TICKET SHA — append a raw numeric queued record
  jq -cn --argjson ts "$(date +%s)" --argjson t "$1" --arg seat seat-num --arg sha "$2" \
    '{ts:$ts, ticket:$t, seat:$seat, sha:$sha, status:"queued"}' >> "$Q"
}
num_seed 77 "$SHA_A"
ck 77 queued "legacy numeric row seeded queued"
_arb_set_status 77 "$SHA_A" conflict >/dev/null 2>&1
ck 77 conflict "status write lands on a numeric row (pre-fix: silent no-op)"
num_seed 78 "$SHA_A"
# a re-verdict needs a sha not already integrated (ARB-DUP-1 refuses those)
SHA_N=$(git -C "$REPO" -c user.email=t@t -c user.name=t commit-tree "$sha_base^{tree}" -p "$sha_base" -m reverdict-78)
arbiter_enqueue 78 seat-num "$SHA_N" >/dev/null 2>&1
check "numeric row superseded by string re-verdict" \
  '[[ $(jq -s "[.[] | select((.ticket|tostring) == \"78\" and .status == \"superseded\")] | length" "$Q") == 1 ]]'
check "exactly one queued row remains for 78" \
  '[[ $(jq -s "[.[] | select((.ticket|tostring) == \"78\" and .status == \"queued\")] | length" "$Q") == 1 ]]'
num_seed 79 "$SHA_A"
arbiter_enqueue 79 seat-num "$SHA_A" >/dev/null 2>&1
check "string enqueue at the same (ticket, sha) is a duplicate, not an append" \
  '[[ $(jq -s "[.[] | select((.ticket|tostring) == \"79\")] | length" "$Q") == 1 ]]'

# ── ARB-DRAIN-1: a conflict must not block independent work behind it ──────
# earlier sections leave queued numeric rows at the head; retire them so this pass starts at 301
jq -r -s '.[] | select(.status == "queued") | "\(.ticket) \(.sha)"' "$Q" | while read -r qt qs; do _arb_set_status "$qt" "$qs" superseded >/dev/null 2>&1; done
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wx" main
printf 'ALPHA-HEADLINE\n' > "$TEST_DIR/wx/alpha.txt"
SHA_X=$(commit_at "$TEST_DIR/wx" "head-of-line conflicting work")
# based on the integration tip with a clean gate: earlier sections left a racer check.sh in the tree
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wy" "$IREF"
printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/wy/check.sh"
printf 'independent\n' > "$TEST_DIR/wy/independent-drain1.txt"
SHA_Y=$(commit_at "$TEST_DIR/wy" "independent work behind the conflict")
arbiter_enqueue 301 seat-x "$SHA_X"
arbiter_enqueue 302 seat-y "$SHA_Y"
arbiter_drain 2>/dev/null
ck 301 conflict "head-of-line record is marked conflict"
ck 302 integrated "independent record behind it still integrates in the same pass"

# ── ARB-DUP-1: one sha, one ticket; integrated shas are not re-queued ──────
rows_for() { jq -s --arg t "$1" '[.[] | select((.ticket|tostring) == $t)] | length' "$Q"; }
check "already-integrated sha is refused at enqueue" \
  '! arbiter_enqueue 303 seat-y "$SHA_Y" 2>/dev/null'
check "refused integrated sha leaves no queue row" '[[ $(rows_for 303) == 0 ]]'
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wz" "$IREF"
printf 'dup\n' > "$TEST_DIR/wz/dup-drain1.txt"
SHA_Z=$(commit_at "$TEST_DIR/wz" "dup candidate")
arbiter_enqueue 304 seat-z "$SHA_Z"
check "sha queued under another ticket is refused" \
  '! arbiter_enqueue 305 seat-z "$SHA_Z" 2>/dev/null'
check "refused duplicate-sha ticket leaves no queue row" '[[ $(rows_for 305) == 0 ]]'
ck 304 queued "the original ticket stays queued"
check "same (ticket, sha) re-enqueue is still an idempotent no-op" \
  'arbiter_enqueue 304 seat-z "$SHA_Z" 2>/dev/null'

# (the earlier ARB-DUP-1 ticket 304 is still queued, so this pass gates two records)
# ── ARB-LOCK-1: progress line per gate; lock refusal names holder + stopped state ──
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wprog" "$IREF"
printf 'progress\n' > "$TEST_DIR/wprog/progress-lock1.txt"
SHA_P1=$(commit_at "$TEST_DIR/wprog" "progress candidate")
arbiter_enqueue 306 seat-p "$SHA_P1"
prog=$(arbiter_drain 2>&1 >/dev/null)
check "drain announces each gate before running it" \
  '[[ "$prog" == *"gating #306 (seat-p @ ${SHA_P1:0:7}) [2/2 queued"* ]]'
# bash 3.2 runs the inherited EXIT trap (rm -rf $TEST_DIR) in a killed `sleep &` child; exec sheds it
( trap - EXIT; exec sleep 300 ) & STOPPED_PID=$!
kill -STOP "$STOPPED_PID"
mkdir -p "$STATE_DIR/arbiter.lock"
printf '%s\n' "$STOPPED_PID" > "$STATE_DIR/arbiter.lock/pid"
refusal=$(ARBITER_TMP_SLEEP=0.01 arbiter_drain 2>&1 >/dev/null)
kill -CONT "$STOPPED_PID" 2>/dev/null; kill "$STOPPED_PID" 2>/dev/null; wait "$STOPPED_PID" 2>/dev/null || true
rm -rf "$STATE_DIR/arbiter.lock"
check "lock refusal names the holder pid" '[[ "$refusal" == *"holder pid $STOPPED_PID"* ]]'
check "lock refusal warns that a stopped holder is stopped" '[[ "$refusal" == *"STOPPED (Ctrl+Z)"* && "$refusal" == *"kill -CONT $STOPPED_PID"* ]]'
# ── 20. hermetic gate: the runner's swarm context never reaches the suite ──
HERM_STATE="$TEST_DIR/herm-state"
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wherm" "swarm/ptest/integration"
printf 'herm\n' > "$TEST_DIR/wherm/herm.txt"
SHA_HERM=$(commit_at "$TEST_DIR/wherm" "seat-h work")
STATE_DIR="$HERM_STATE" arbiter_enqueue 230 seat-h "$SHA_HERM" >/dev/null 2>&1
HERDR_PANE_ID=wX:p1 STAMPEDE_CONFIG_FILE=/live/swarm.config.toml STATE_DIR="$HERM_STATE" \
  TEST_CMD='test -z "${REPO_DIR-}${STATE_DIR-}${PROJECT_SLUG-}${HERDR_PANE_ID-}${STAMPEDE_CONFIG_FILE-}"' \
  arbiter_drain 2>/dev/null
check "integration gate sees no REPO_DIR/STATE_DIR/slug/HERDR_*/config from its runner" \
  '[[ $(jq -r -s "map(select((.ticket|tostring) == \"230\")) | .[-1].status" "$HERM_STATE/integration.jsonl") == integrated ]]'

# ── 21. one conflict does not halt the pass: independent work behind it lands
DL_STATE="$TEST_DIR/dl-state"
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wdl1" main
printf 'clash\n' > "$TEST_DIR/wdl1/alpha.txt"          # add/add vs integrated alpha.txt
SHA_DL1=$(commit_at "$TEST_DIR/wdl1" "conflicting work")
git -C "$REPO" worktree add -q --detach "$TEST_DIR/wdl2" "swarm/ptest/integration"
printf 'independent\n' > "$TEST_DIR/wdl2/indep.txt"
SHA_DL2=$(commit_at "$TEST_DIR/wdl2" "independent work")
STATE_DIR="$DL_STATE" arbiter_enqueue 240 seat-x "$SHA_DL1" >/dev/null 2>&1
STATE_DIR="$DL_STATE" arbiter_enqueue 241 seat-y "$SHA_DL2" >/dev/null 2>&1
TEST_CMD="exit 0" STATE_DIR="$DL_STATE" arbiter_drain 2>/dev/null   # own gate: earlier sections leave a ref-racing check.sh in the tree
dl_status() { jq -r -s --arg t "$1" 'map(select((.ticket|tostring) == $t)) | .[-1].status' "$DL_STATE/integration.jsonl"; }
check "head-of-line conflict is recorded" '[[ $(dl_status 240) == conflict ]]'
check "independent record behind the conflict integrates in the same pass" '[[ $(dl_status 241) == integrated ]]'

# ── 22. the bound and the profile, through arbiter_drain (GATE-HERM-2) ─────
# With timeout(1) and gtimeout(1) hidden, lib/gate_timeout.py is the only
# bound left, so every gate in this section runs through the fallback.
# shellcheck disable=SC1091  # shared test helper
source "$(dirname "${BASH_SOURCE[0]}")/helpers/timeout-fixture.sh"
unset TIMEOUT_BIN GATE_TIMEOUT_KIND GATE_TIMEOUT_BIN GATE_TIMEOUT_PY   # nothing earlier may have pinned a binary
G22_REAL_PATH="$PATH"
G22_FIX="$TEST_DIR/nopath"
hide_timeout_binaries "$G22_FIX"
# The suite the gate runs: it records, in its own TMPDIR, that directory and
# what it was allowed to see.
cat > "$TEST_DIR/g22-check.sh" <<'G22CHK'
#!/bin/sh
printf '%s\n' "$TMPDIR" > "$TMPDIR/tmpdir"
printf '%s|%s|%s|%s|%s\n' "${PROFILE_VAR:-}" "${LIT:-}" "${REPO_DIR:-}" "${PROJECT_SLUG:-}" "${CI:-}" > "$TMPDIR/env"
exit 0
G22CHK
git -C "$REPO" worktree add -q --detach "$TEST_DIR/w22" "swarm/ptest/integration"
cp "$TEST_DIR/g22-check.sh" "$TEST_DIR/w22/check.sh"
SHA_22=$(commit_at "$TEST_DIR/w22" "seat-i work")
g22_status() { jq -r -s --arg t "$2" 'map(select((.ticket|tostring) == $t)) | .[-1].status // "none"' "$1/integration.jsonl" 2>/dev/null || printf 'err'; }
g22_ck() { # STATE_DIR TICKET WANT_STATUS LABEL
  got=$(g22_status "$1" "$2")
  if [[ "$got" == "$3" ]]; then ok "$4"; else bad "$4 (wanted $3, got $got)"; fi
}
g22_log() { ls -t "$1"/gate-logs/arbiter-"$2"-*.log 2>/dev/null | head -n 1; }
g22_ref() { git -C "$REPO" rev-parse "$IREF"; }

export PATH="$G22_FIX"
( ! command -v timeout && ! command -v gtimeout ) \
  && ok "22a the fixture hides timeout(1) and gtimeout(1)" || bad "22a the fixture does not hide the binaries"
( resolve_gate_timeout && [[ "$GATE_TIMEOUT_KIND" == python ]] ) \
  && ok "22a the arbiter's only bound here is lib/gate_timeout.py" || bad "22a the resolver did not pick the fallback"

# a. The suite starts, and the integration gate gets a TMPDIR of its own.
G22A="$TEST_DIR/g22a"
STATE_DIR="$G22A" arbiter_enqueue 250 seat-i "$SHA_22" >/dev/null 2>&1
STATE_DIR="$G22A" arbiter_drain 2>/dev/null
g22_ck "$G22A" 250 integrated "22a the suite starts through arbiter_drain with only lib/gate_timeout.py to bound it"
check "22a the integration gate runs with its own TMPDIR" \
  '[[ "$(cat "$G22A/gate-tmp/integration/tmpdir")" == "$G22A/gate-tmp/integration" ]]'
check "22a a missing default profile is one line at the end of the gate log" \
  '[[ "$(tail -n 1 "$(g22_log "$G22A" 250)")" == "gate: profile $REPO/.herdr-swarm/profile.env not found — no toolchain variables passed" ]]'

# b. Timeout through the fallback: undetermined, exit code 124, ref unmoved.
printf '#!/bin/sh\nsleep 5\n' > "$TEST_DIR/w22/check.sh"
SHA_22T=$(commit_at "$TEST_DIR/w22" "slow suite")
G22B="$TEST_DIR/g22b"
STATE_DIR="$G22B" arbiter_enqueue 251 seat-i "$SHA_22T" >/dev/null 2>&1
REF_22B=$(g22_ref)
T22=$(SUITE_TIMEOUT_S=1 STATE_DIR="$G22B" arbiter_drain 2>&1 >/dev/null)
g22_ck "$G22B" 251 queued "22b an over-deadline suite through the fallback leaves the record queued"
check "22b the fallback's expiry is UNDETERMINED, and records exit code 124" \
  '[[ "$T22" == *"UNDETERMINED"*"timed out"* ]] &&
   jq -es "any(.[]; .ticket == \"251\" and .status == \"queued\" and .gate.result == \"undetermined\" and .gate.exit_code == 124)" "$G22B/integration.jsonl" >/dev/null'
check "22b the ref is unmoved" '[[ "$(g22_ref)" == "$REF_22B" ]]'

# c. Nothing usable at the gate: the binaries are hidden and the fallback
#    runner is absent. PYTHON_BIN=/nonexistent cannot stage this: the arbiter
#    maintains its own locks through the same interpreter (_arb_reap_lock),
#    so a host without Python never loads the arbiter at all. A missing runner
#    has to be "cannot run": as an exit 2 it would be read as a failing suite.
cp "$TEST_DIR/g22-check.sh" "$TEST_DIR/w22/check.sh"
printf 'c\n' > "$TEST_DIR/w22/c.txt"
SHA_22C=$(commit_at "$TEST_DIR/w22" "seat-i work, again")
mkdir -p "$TEST_DIR/g22-empty-lib"
G22C="$TEST_DIR/g22c"
C22_ERR=$(
  export _COMMON_DIR="$TEST_DIR/g22-empty-lib"
  STATE_DIR="$G22C" arbiter_enqueue 252 seat-i "$SHA_22C" >/dev/null 2>&1
  STATE_DIR="$G22C" arbiter_drain 2>&1 >/dev/null
)
g22_ck "$G22C" 252 queued "22c nothing usable leaves the record queued"
check "22c the inconclusive gate carries no exit code and no log" \
  'jq -es "any(.[]; .ticket == \"252\" and .status == \"queued\" and .gate.result == \"undetermined\" and .gate.exit_code == null and .gate.log == null)" "$G22C/integration.jsonl" >/dev/null'
check "22c the ref is unmoved" '[[ "$(g22_ref)" == "$REF_22B" ]]'
check "22c no RED is recorded for a tree the gate never measured" \
  '[[ $(jq -s "[.[] | select(.ticket == \"252\" and .status == \"integration_red\")] | length" "$G22C/integration.jsonl") == 0 ]]'
check "22c the remedy names all three ways to bound a gate" \
  '[[ "$C22_ERR" == *"TIMEOUT_BIN="* && "$C22_ERR" == *coreutils* && "$C22_ERR" == *"lib/gate_timeout.py"* ]]'

# d. An explicit TIMEOUT_BIN stays strict though the fallback is available.
G22D="$TEST_DIR/g22d"
(
  export TIMEOUT_BIN=/nonexistent
  STATE_DIR="$G22D" arbiter_enqueue 253 seat-i "$SHA_22C" >/dev/null 2>&1
  STATE_DIR="$G22D" arbiter_drain 2>/dev/null
)
g22_ck "$G22D" 253 queued "22d TIMEOUT_BIN=/nonexistent leaves the record queued though Python is available"
check "22d the ref is unmoved" '[[ "$(g22_ref)" == "$REF_22B" ]]'

# e. A standalone drain reads the default profile: approved variables reach
#    the suite, denied ones do not, and REPO_DIR stays absent.
mkdir -p "$REPO/.herdr-swarm"
cat > "$REPO/.herdr-swarm/profile.env" <<'G22PRF'
PROFILE_VAR="from-profile"
TOOLCHAIN_VARS="PROFILE_VAR LIT=lit-value REPO_DIR=/leak PROJECT_SLUG=leak HERDR_X=1"
G22PRF
printf 'e\n' > "$TEST_DIR/w22/e.txt"
SHA_22E=$(commit_at "$TEST_DIR/w22" "seat-i work, once more")
G22E="$TEST_DIR/g22e"
STATE_DIR="$G22E" arbiter_enqueue 254 seat-i "$SHA_22E" >/dev/null 2>&1
STATE_DIR="$G22E" arbiter_drain 2>/dev/null
g22_ck "$G22E" 254 integrated "22e a standalone drain gates through the suite with the default profile"
check "22e the profile's approved variables reach the suite, denied ones do not, and REPO_DIR is absent" \
  '[[ "$(cat "$G22E/gate-tmp/integration/env")" == "from-profile|lit-value|||true" ]]'
check "22e the gate log names what the profile passed" \
  '[[ "$(tail -n 1 "$(g22_log "$G22E" 254)")" == "gate: profile $REPO/.herdr-swarm/profile.env passed: PROFILE_VAR LIT" ]]'
rm -f "$REPO/.herdr-swarm/profile.env"

export PATH="$G22_REAL_PATH"

# ── summary ────────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
