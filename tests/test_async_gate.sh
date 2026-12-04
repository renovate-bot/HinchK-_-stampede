#!/usr/bin/env bash
# tests/test_async_gate.sh — P3-3 acceptance suite (ADR 0013 / PM spec §4)
# Scratch repo, two isolated worktrees, stubbed herdr. Exit 0 = all pass.
#
# shellcheck disable=SC2016  # assertion bodies are single-quoted eval strings
# shellcheck disable=SC2034  # vars are consumed inside those eval strings
# shellcheck disable=SC2015  # ok/bad never fail, so A && ok || bad is safe here
# shellcheck disable=SC2329  # ok/bad are invoked indirectly via assertion helpers
set -euo pipefail

TEST_DIR=$(mktemp -d /tmp/test-ag-$$-XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
RD="$TEST_DIR/repo"
STATE="$RD/.herdr-swarm"
Q="$STATE/integration.jsonl"
LOG="$STATE/session-verdicts.jsonl"
GATES="$STATE/gates"
PASS=0
FAIL=0

cleanup() {
  # kill any gate jobs still running so the scratch repo can be removed
  local j pid
  for j in "$GATES"/*.job; do
    [[ -e "$j" ]] || continue
    pid=$(jq -r '.pid // empty' "$j" 2>/dev/null || true)
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  rm -rf "$TEST_DIR"
}
trap cleanup EXIT

# Assertion helpers are named assert_ok/assert_bad deliberately: the
# supervisor ships its own one-argument ok()/bad() loggers which its guts
# call — redefining those two-arg versions broke set -u inside gate_reap.
assert_ok()  { printf '  ✓ [%s] %s\n' "$1" "${2:-}"; PASS=$((PASS + 1)); }
assert_bad() { printf '  ✗ [%s] %s\n' "$1" "${2:-}"; FAIL=$((FAIL + 1)); }
last_suite_of() { jq -r -s --arg t "$1" '[.[] | select((.ticket | tostring) == $t)] | .[-1].suite // "none"' "$LOG" 2>/dev/null || printf 'err'; }
expect() { # LABEL GOT WANT MSG
  if [[ "$3" == "$2" ]]; then assert_ok "$1" "$4"; else assert_bad "$1" "$4 (wanted $3, got $2)"; fi
}
# Eventual assertions poll instead of sleeping a fixed window: a stalled host
# once pushed a 3s gate past the old 4s window and flaked [1e]/[1f]/[6].
reap_until() { # TICKET WANT DEADLINE_S
  local end=$((SECONDS + $3))
  while [[ "$(last_suite_of "$1")" != "$2" ]] && (( SECONDS < end )); do
    sleep 0.2; gate_reap >/dev/null 2>&1
  done
}

# NOTE: helper names are redefined AFTER the sources below win — loop-bot's
# own ok/bad/log would otherwise shadow the counters. (Re-defined again post-source.)

# fixture FIRST, then bind + source the supervisor (REPO_DIR/STATE_DIR must
# exist before loop-bot-herd.sh reads the profile at source time)
mkdir -p "$RD"
git -C "$RD" init -q -b main
printf '.herdr-swarm/\n' > "$RD/.gitignore"
git -C "$RD" add -A; git -C "$RD" -c user.email=t@t -c user.name=t commit -q -m base
mkdir -p "$STATE" "$GATES" "$STATE/gate-logs"
printf 'REPO="foo/bar"\nTEST_CMD="sh ./gate.sh"\nECOSYSTEM="generic"\nDOCS_DIR="docs"\n' > "$STATE/profile.env"

export REPO_DIR="$RD" STATE_DIR="$STATE"

# shellcheck disable=SC1091  # supervisor under test (functions only via status)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/loop-bot-herd.sh" status >/dev/null 2>&1
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/worktree.sh"

# PROVE-2 flipped the shipped default (reviewer.loop = true), and the
# source-time `eval config_env` above binds CONFIG_REVIEW_LOOP from the repo's
# swarm.config.toml. Sections 1–12 assert the pre-review ambient (loop off →
# ENQUEUE) and §13 toggles the loop explicitly per scenario, so pin the ambient
# here: the suite must stay hermetic against the shipping default in either
# direction (off before PROVE-2, on after).
export CONFIG_REVIEW_LOOP=0
# Same leak, second knob (found 2026-11-06): setup.py always writes
# attention.bounded_looper = true, and looper_notice routes to worklog.log
# instead of a herdr prompt under bounded mode — §13b5 asserts the prompt.
# This suite exercises the UNBOUNDED supervisor lane; pin it like the
# sibling suites do (test_review_authorization.sh, test_manual_arbiter.sh).
export CONFIG_BOUNDED_LOOPER=0

# Every gate this suite exercises needs a bound: timeout(1), gtimeout(1), or
# the Python fallback in lib/gate_timeout.py (GATE-HERM-2). Fail once with the
# remedy rather than cascading into a dozen failures that all blame the
# supervisor for a missing binary (DOG-15).
if ! resolve_gate_timeout; then
  printf 'test_async_gate: cannot run — no runnable timeout(1) and no Python for lib/gate_timeout.py (remedy above)\n' >&2
  exit 1
fi

mk_seat() { # SEAT SLEEP_SECONDS [EXTRA_GATE_LINES]
  local prov wt
  prov=$(worktree_provision "$1" ag HEAD "$RD" 2>/dev/null)
  wt=$(sed -n 1p <<<"$prov")
  { printf '#!/bin/sh\n'; [[ -n "$2" && "$2" != 0 ]] && printf 'sleep %s\n' "$2"; printf '%s\n' "${3:-exit 0}"; } > "$wt/gate.sh"
  git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m "seat $1 gate"
  printf '%s %s\n' "$wt" "$(git -C "$wt" rev-parse HEAD)"
}

read -r WTA SHA_A <<< "$(mk_seat seat-a 3)"
read -r WTB SHA_B <<< "$(mk_seat seat-b 1)"

ledger() { # writes v2 ledger with isolated seats
  jq -cn --arg a "$WTA" --arg b "$WTB" '{version: 2, workspace_id: "wT", seats: [
    {name: "seat-a", kind: "opencode", pane: "wT:p1", worktree_dir: $a, branch: "swarm/ag/seat-a", isolated: true},
    {name: "seat-b", kind: "opencode", pane: "wT:p2", worktree_dir: $b, branch: "swarm/ag/seat-b", isolated: true}]}' > "$STATE/seats.json"
}
ledger

VERDICT_A=""; VERDICT_B=""
herdr() {
  if [[ "${1:-}" == "agent" && "${2:-}" == "read" ]]; then
    [[ "${3:-}" == "seat-a" && -n "$VERDICT_A" ]] && printf '%s\n' "$VERDICT_A"
    [[ "${3:-}" == "seat-b" && -n "$VERDICT_B" ]] && printf '%s\n' "$VERDICT_B"
  fi
  return 0
}
EXPECTED_SEATS=(seat-a seat-b)
ctl_get paused >/dev/null   # materialize control.json (suite_gate default true)

echo "── async gate suite (scratch: $RD)"

# ── 1+12: concurrent gates, non-blocking scan ──────────────────────────────
# [1b] budget is self-calibrating (the DOG-15 lesson applied to timing): the
# scan's own cost is spawn-dominated (gate jobs, jq, partition/lease checks
# since DOG-16), so a fixed 1500ms wall-clock budget fabricates a "blocked"
# verdict on any machine busy enough — like this one whenever the herd runs.
# We measure one reference spawn (sleep 0.05 under contention ≈ hundreds of
# ms; ≈50ms idle) and scale the budget. The scan chains roughly ten
# subprocess spawns (2 gate jobs, partition/lease checks, jq/ledger writes),
# so the budget carries a 10× spawn multiplier; a blocking wait is one full
# 3s gate PLUS those spawns and still exceeds it. [1a] remains the
# load-independent blocking detector: a blocked scan returns after the gates
# finish, so gate_running_count collapses.
now_ms() { perl -MTime::HiRes -e 'print int(Time::HiRes::time()*1000)'; }
command -v perl >/dev/null 2>&1 || now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
GATE_CONCURRENCY=2
VERDICT_A="ARCH DONE #301 $SHA_A"
VERDICT_B="ARCH DONE #302 $SHA_B"
r0=$(now_ms); sleep 0.05; r1=$(now_ms)
ref_spawn=$(( r1 - r0 ))
budget_ms=$(( 1500 + 10 * ref_spawn ))
t0=$(now_ms)
harvest_verdicts >/dev/null 2>&1
t1=$(now_ms)
elapsed_ms=$(( t1 - t0 ))
njobs=$(gate_running_count)
[[ "$njobs" == 2 ]] && assert_ok 1a "two gates spawned concurrently" || assert_bad 1a "two gates spawned (got $njobs)"
if (( elapsed_ms < budget_ms )); then assert_ok 1b "scan is non-blocking (${elapsed_ms}ms < ${budget_ms}ms budget, ref spawn ${ref_spawn}ms, 3s gate running)"; else assert_bad 1b "scan blocked (${elapsed_ms}ms ≥ ${budget_ms}ms budget, ref spawn ${ref_spawn}ms)"; fi
sleep 1.5
gate_reap >/dev/null 2>&1
b_state=$(last_suite_of 302); a_state=$(last_suite_of 301)
[[ "$b_state" == "green" ]] && assert_ok 1c "fast seat B recorded while slow seat A still gating" || assert_bad 1c "B reaped early (got $b_state)"
[[ "$a_state" == "none" ]] && assert_ok 1d "slow seat A not yet recorded (rc absent)" || assert_bad 1d "A premature (got $a_state)"
reap_until 301 green 15
expect 1e "$(last_suite_of 301)" green "slow seat A recorded after completion"

# ── 1f: HASH-1 — evidence hash + supervising host/pid on the reaped row ────
ROW301=$(jq -c -s '[.[] | select((.ticket | tostring) == "301")] | .[0]' "$LOG")
EXPECT_301_SHA=$(shasum -a 256 "$STATE/gate-logs/seat-a-${SHA_A:0:7}.log" | awk '{print $1}')
[[ "$(jq -r '.gate_log_sha256 // "none"' <<<"$ROW301")" == "$EXPECT_301_SHA" ]] \
  && assert_ok 1f1 "gate_log_sha256 matches an independent shasum -a 256 of the gate log" \
  || assert_bad 1f1 "hash mismatch: $(jq -r '.gate_log_sha256 // "none"' <<<"$ROW301") vs $EXPECT_301_SHA"
jq -e '(.host | type == "string" and length > 0) and (.pid | type == "number")' <<<"$ROW301" >/dev/null \
  && assert_ok 1f2 "row carries host (non-empty) and numeric pid" \
  || assert_bad 1f2 "host/pid: $ROW301"
[[ "$(jq -r '.host' <<<"$ROW301")" == "$(hostname -s 2>/dev/null || printf '%s' "${HOSTNAME:-unknown}")" ]] \
  && assert_ok 1f3 "host matches this supervising host" \
  || assert_bad 1f3 "host: $(jq -r '.host' <<<"$ROW301")"
[[ "$(jq -r '.pid' <<<"$ROW301")" == "$$" ]] \
  && assert_ok 1f4 "pid is the supervising process" \
  || assert_bad 1f4 "pid: $(jq -r '.pid' <<<"$ROW301") vs $$"
ROW302=$(jq -c -s '[.[] | select((.ticket | tostring) == "302")] | .[0]' "$LOG")
EXPECT_302_SHA=$(shasum -a 256 "$STATE/gate-logs/seat-b-${SHA_B:0:7}.log" | awk '{print $1}')
[[ "$(jq -r '.gate_log_sha256 // "none"' <<<"$ROW302")" == "$EXPECT_302_SHA" ]] \
  && assert_ok 1f5 "second seat's row independently hashed (302)" \
  || assert_bad 1f5 "302 hash mismatch"

# ── 6: one job per (ticket, sha) across passes ─────────────────────────────
n301=$(jq -r -s '[.[] | select((.ticket | tostring) == "301")] | length' "$LOG")
harvest_verdicts >/dev/null 2>&1   # verdict lines still visible in panes
harvest_verdicts >/dev/null 2>&1
sleep 0.5; gate_reap >/dev/null 2>&1
n301b=$(jq -r -s '[.[] | select((.ticket | tostring) == "301")] | length' "$LOG")
[[ "$n301" == 1 && "$n301b" == 1 ]] && assert_ok 6 "same verdict across passes: one job, one record" || assert_bad 6 "dedupe (records ${n301} to ${n301b})"

# ── 2: concurrency cap (gc=1) queues the excess verdict ────────────────────
GATE_CONCURRENCY=1
git -C "$WTA" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "a2"
SHA_A2=$(git -C "$WTA" rev-parse HEAD)
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "b2"
SHA_B2=$(git -C "$WTB" rev-parse HEAD)
VERDICT_A="ARCH DONE #303 $SHA_A2"
VERDICT_B="ARCH DONE #304 $SHA_B2"
harvest_verdicts >/dev/null 2>&1
running=$(gate_running_count)
[[ "$running" == 1 ]] && assert_ok 2a "cap=1: exactly one gate active" || assert_bad 2a "cap enforcement (running=$running)"
sleep 3.5; gate_reap >/dev/null 2>&1
harvest_verdicts >/dev/null 2>&1   # deferred verdict re-harvested
[[ "$(gate_running_count)" == 1 ]] && assert_ok 2b "deferred verdict spawns after slot frees" || assert_bad 2b "re-spawn"
sleep 2; gate_reap >/dev/null 2>&1
expect 2c "$(last_suite_of 304)" green "all capped verdicts eventually recorded"

# ── 5: post-drift invalidation survives backgrounding ─────────────────────
rm -f "$WTB/gate.sh"; printf '#!/bin/sh\ngit commit -q --allow-empty -m mid-run; exit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m selfmut
SHA_M=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #305 $SHA_M"; VERDICT_A=""
GATE_CONCURRENCY=2
harvest_verdicts >/dev/null 2>&1
sleep 1; gate_reap >/dev/null 2>&1
expect 5 "$(last_suite_of 305)" invalidated "worker commit during gate → invalidated despite rc=0"
git -C "$WTB" reset -q --hard HEAD   # ensure clean for later cases

# ── 7: timeout → RED (rc 124), slot released ──────────────────────────────
rm -f "$WTB/gate.sh"; printf '#!/bin/sh\nsleep 5\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m slowgate
SHA_T=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #306 $SHA_T"
SUITE_TIMEOUT_S=1
harvest_verdicts >/dev/null 2>&1
sleep 2.5; gate_reap >/dev/null 2>&1
rec=$(jq -r -s '[.[] | select((.ticket | tostring) == "306")] | .[-1]' "$LOG")
[[ "$(jq -r .suite <<<"$rec")" == "RED" && "$(jq -r .exit_code <<<"$rec")" == 124 ]] \
  && assert_ok 7 "timeout → RED with rc=124, slot released (running=$(gate_running_count))" \
  || assert_bad 7 "timeout handling ($rec)"
SUITE_TIMEOUT_S=300

# dash (Ubuntu /bin/sh) exits 2, "cannot open", when the base tree has no
# suite script. That must stay an ordinary worker RED. Exit 2 with any other
# log is a suite that ran and failed, which is a real base RED.
base_sha=$(_gate_base "$SHA_B")
mkdir -p "$STATE/base-gates" "$STATE/gate-logs"
printf '2' > "$STATE/base-gates/${base_sha}.rc"
printf 'dash: 0: cannot open ./gate.sh: No such file\n' > "$STATE/gate-logs/base-${base_sha:0:12}.log"
if _base_is_red "$SHA_B"; then
  assert_bad 7b "dash cannot-open classified as base RED"
else
  assert_ok 7b "dash cannot-open is not a base RED"
fi
printf 'suite failed\n' > "$STATE/gate-logs/base-${base_sha:0:12}.log"
if _base_is_red "$SHA_B"; then
  assert_ok 7c "exit 2 with a real suite failure is base RED"
else
  assert_bad 7c "real exit 2 was not base RED"
fi
printf 'running suite\nok t1\nok t2\nok t3\nt4: cannot open fixture.txt\nFAIL: t4\n' > "$STATE/gate-logs/base-${base_sha:0:12}.log"
if _base_is_red "$SHA_B"; then
  assert_ok 7d "exit 2 with a late 'cannot open' in suite output is base RED"
else
  assert_bad 7d "late 'cannot open' was misread as a missing script"
fi
# Fix 3: a base timeout (124) or kill (137) attributes nothing and is not cached.
for brc in 124 137; do
  printf '%s' "$brc" > "$STATE/base-gates/${base_sha}.rc"
  if _base_is_red "$SHA_B"; then
    assert_bad 7e "base rc=$brc classified as base RED"
  else
    assert_ok 7e "base rc=$brc is not a base RED"
  fi
  [[ ! -f "$STATE/base-gates/${base_sha}.rc" ]] \
    && assert_ok 7f "base rc=$brc not cached" || assert_bad 7f "base rc=$brc cached"
done
rm -rf "$STATE/base-gates"

# ── 4: crash safety — dead pid without rc discarded, never green ──────────
rm -f "$WTB/gate.sh"; printf '#!/bin/sh\nsleep 8\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m crashgate
SHA_K=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #307 $SHA_K"
harvest_verdicts >/dev/null 2>&1
CRASH_PID=$(jq -r '.pid' "$STATE"/gates/seat-b-"${SHA_K:0:7}".job)
kill "$CRASH_PID" 2>/dev/null || true
sleep 0.3
REC_OUT=$(gate_recover 2>&1 || true)
if [[ -e "$STATE/gates/seat-b-${SHA_K:0:7}.job" ]]; then
  assert_bad 4a "dead-pid job discarded"
else
  printf '%s' "$REC_OUT" | grep -q "never assumed green" && assert_ok 4a "dead-pid job discarded with fail-closed warning" || assert_bad 4a "warning text"
fi
n307=$(jq -r -s '[.[] | select(.ticket == 307)] | length' "$LOG")
[[ "$n307" == 0 ]] && assert_ok 4b "no record invented for the killed job (no green)" || assert_bad 4b "phantom record ($n307)"
# re-harvest re-spawns cleanly
kill %1 2>/dev/null || true
harvest_verdicts >/dev/null 2>&1
[[ -e "$STATE/gates/seat-b-${SHA_K:0:7}.job" ]] && assert_ok 4c "verdict re-harvested after crash discard" || assert_bad 4c "re-spawn"
for j in "$STATE"/gates/*.job; do [[ -e "$j" ]] && kill "$(jq -r .pid "$j")" 2>/dev/null || true; done
sleep 0.3; gate_recover >/dev/null 2>&1 || true
rm -f "$STATE"/gates/*.rc

# ── 8: green isolated verdict → arbiter_enqueue exactly once ───────────────
rm -f "$WTB/gate.sh"; printf '#!/bin/sh\nexit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m fastgreen
SHA_G=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #308 $SHA_G"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
nq=$(jq -s '[.[] | select(((.ticket|tostring) == "308") and .status == "queued")] | length' "$Q" 2>/dev/null || printf 0)   # queue stores string ids (#ARB-STR)
[[ "$nq" == 1 ]] && assert_ok 8 "green isolated verdict enqueued to arbiter exactly once" || assert_bad 8 "arbiter enqueue (n=$nq)"

# ── 3: gate_concurrency=0 = legacy inline ─────────────────────────────────
rm -f "$WTB/gate.sh"; printf '#!/bin/sh\n# inline variant\nexit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m inline
SHA_I=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #309 $SHA_I"
GATE_CONCURRENCY=0
harvest_verdicts >/dev/null 2>&1
inline_state=$(last_suite_of 309)
njobs_inline=$(find "$STATE/gates" -name '*.job' 2>/dev/null | wc -l | tr -d ' ')
[[ "$inline_state" == "green" ]] && assert_ok 3a "gc=0: verdict recorded synchronously (inline)" || assert_bad 3a "inline gate ($inline_state)"
[[ "$njobs_inline" == 0 ]] && assert_ok 3b "gc=0: no job files created" || assert_bad 3b "stray jobs ($njobs_inline)"
[[ $(jq -s '[.[] | select(.ticket == "309" and .status == "queued")] | length' "$Q") == 1 ]] \
  && assert_ok 3c "gc=0: loop off GREEN enqueues" || assert_bad 3c "inline GREEN was stranded"

export CONFIG_REVIEW_LOOP=1
SEAT_NAME_reviewer=seat-r
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m inline-review
SHA_IR=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #INLINE-REVIEW $SHA_IR"
harvest_verdicts >/dev/null 2>&1
[[ $(jq -r '.reviews["INLINE-REVIEW"].state' "$STATE/reviews.json" 2>/dev/null) == awaiting_review ]] \
  && assert_ok 3d "gc=0: loop on GREEN requests review" || assert_bad 3d "inline review not requested"
_review_scan_verdicts seat-r "REVIEW VERDICT #INLINE-REVIEW $SHA_IR PASS" >/dev/null 2>&1
harvest_verdicts >/dev/null 2>&1
[[ $(jq -s '[.[] | select(.ticket == "INLINE-REVIEW" and .status == "queued")] | length' "$Q") == 1 ]] \
  && assert_ok 3e "gc=0: assigned PASS enqueues once" || assert_bad 3e "inline PASS continuation failed"

printf 'docs\n' > "$WTB/README.md"
git -C "$WTB" add README.md
git -C "$WTB" -c user.email=t@t -c user.name=t commit -qm inline-docs
SHA_ID=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #INLINE-DOCS $SHA_ID"
harvest_verdicts >/dev/null 2>&1
[[ $(jq -s '[.[] | select(.ticket == "INLINE-DOCS" and .status == "queued")] | length' "$Q") == 1 ]] \
  && assert_ok 3f "gc=0: docs-only GREEN uses fast path" || assert_bad 3f "inline docs stranded"
printf '{broken\n' > "$STATE/reviews.json"
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m inline-corrupt
SHA_IC=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #INLINE-CORRUPT $SHA_IC"
harvest_verdicts >/dev/null 2>&1
[[ $(jq -s '[.[] | select(.ticket == "INLINE-CORRUPT")] | length' "$Q") == 0 ]] \
  && assert_ok 3g "gc=0: corrupt review state cannot bypass review" || assert_bad 3g "corrupt review enqueued"
rm -f "$STATE/reviews.json"
for concurrency in 0 2; do
  GATE_CONCURRENCY=$concurrency
  printf 'docs %s\n' "$concurrency" > "$WTB/README.md"
  git -C "$WTB" add README.md
  git -C "$WTB" -c user.email=t@t -c user.name=t commit -qm "docs corrupt $concurrency"
  SHA_DC=$(git -C "$WTB" rev-parse HEAD)
  VERDICT_B="ARCH DONE #DOC-CORRUPT-$concurrency $SHA_DC"
  printf '{broken\n' > "$STATE/reviews.json"
  harvest_verdicts >/dev/null 2>&1
  if (( concurrency > 0 )); then sleep 0.6; gate_reap >/dev/null 2>&1; fi
  [[ $(jq -s --arg t "DOC-CORRUPT-$concurrency" '[.[] | select(.ticket == $t)] | length' "$Q") == 0 ]] \
    && assert_ok "3h-$concurrency" "docs-only state failure cannot enqueue" \
    || assert_bad "3h-$concurrency" "docs-only bypassed failed persistence"
done
rm -f "$STATE/reviews.json"
if ( _review_write() { return 1; }; review_loop_on_gate_green DOC-WRITE seat-b "$SHA_DC" "$STATE" ) > "$TEST_DIR/failed-doc-write" 2>/dev/null; then
  assert_bad 3i "docs-only write failure returned success"
else
  ! grep -q ENQUEUE "$TEST_DIR/failed-doc-write" \
    && assert_ok 3i "docs-only write failure emits no enqueue" || assert_bad 3i "failed docs write emitted enqueue"
fi
rm -f "$STATE/reviews.json"
export CONFIG_REVIEW_LOOP=0
GATE_CONCURRENCY=2

# ── 13: review loop wiring (REV-5) ─────────────────────────────────────────
# The machine directives executed by the supervisor: loop off = ENQUEUE (the
# pre-REV-5 behavior, now with string ticket ids end-to-end); loop on =
# reviewer dispatch on green, verdict harvesting drives PASS→enqueue and
# BLOCK→critique. herdr stub extended to RECORD prompts (the observable side
# of DISPATCH directives) and serve the reviewer seat's pane.
PROMPTS="$TEST_DIR/prompts.log"; : > "$PROMPTS"
READS="$TEST_DIR/herdr-reads.log"; : > "$READS"
herdr() {
  if [[ "${1:-}" == "agent" && "${2:-}" == "read" ]]; then
    printf 'read %s\n' "$3" >> "$READS"
    [[ "${3:-}" == "seat-a" && -n "$VERDICT_A" ]] && printf '%s\n' "$VERDICT_A"
    [[ "${3:-}" == "seat-b" && -n "$VERDICT_B" ]] && printf '%s\n' "$VERDICT_B"
    [[ "${3:-}" == "seat-r" && -n "$VERDICT_R" ]] && printf '%s\n' "$VERDICT_R"
    [[ "${3:-}" == "seat-r" && -n "${QUOTA_OUT:-}" ]] && printf '%s\n' "$QUOTA_OUT"
  fi
  if [[ "${1:-}" == "agent" && "${2:-}" == "prompt" ]]; then
    printf '%s :: %s\n' "$3" "$4" >> "$PROMPTS"
  fi
  return 0
}
export SEAT_NAME_reviewer="seat-r"
EXPECTED_SEATS+=(seat-r)
qcount() { jq -s --arg t "$1" --arg s "$2" '[.[] | select(.ticket == $t and .sha == $s and .status == "queued")] | length' "$Q" 2>/dev/null || printf '0'; }
rstate() { jq -r --arg t "$1" '.reviews[$t].state // "none"' "$STATE/reviews.json" 2>/dev/null || printf 'none'; }

# [13a] loop OFF + string ticket: green → direct enqueue, no review state
export CONFIG_REVIEW_LOOP=0 CONFIG_REVIEW_MAX_ROUNDS=2
rm -f "$WTB/gate.sh"; printf '#!/bin/sh\n# rev5 compat\nexit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m rev5compat
SHA_RC=$(git -C "$WTB" rev-parse HEAD)
VERDICT_A=""; VERDICT_B="ARCH DONE #REV-9 $SHA_RC"; VERDICT_R=""
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
[[ "$(qcount REV-9 "$SHA_RC")" == 1 ]] \
  && assert_ok 13a "loop off: string ticket REV-9 green → enqueued (backward compat)" \
  || assert_bad 13a "loop off enqueue (n=$(qcount REV-9 "$SHA_RC"))"
[[ ! -f "$STATE/reviews.json" ]] && assert_ok 13a2 "loop off: no review state written" || assert_bad 13a2 "state leaked with loop off"

# [13b] loop ON: green → awaiting_review + reviewer dispatch, NO enqueue
export CONFIG_REVIEW_LOOP=1
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rev5b
SHA_RD=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #REV-10 $SHA_RD"
: > "$PROMPTS"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
[[ "$(rstate REV-10)" == "awaiting_review" ]] \
  && assert_ok 13b "loop on: green → awaiting_review" || assert_bad 13b "state $(rstate REV-10)"
[[ "$(qcount REV-10 "$SHA_RD")" == 0 ]] \
  && assert_ok 13b2 "loop on: gated sha NOT enqueued pending review" || assert_bad 13b2 "enqueued before review"
grep -q "seat-r :: DISPATCH: Review #REV-10 @ ${SHA_RD} (round 1/2)" "$PROMPTS" \
  && assert_ok 13b3 "reviewer seat prompted with round/max" || assert_bad 13b3 "no reviewer prompt: $(cat "$PROMPTS")"
grep -q '"event_type": "review.dispatched"' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 13b4 "review.dispatched telemetry emitted" || assert_bad 13b4 "no dispatched telemetry"
grep -q "^${SEAT_NAME_looper:?} :: LOOP-BOT: filed verdict for #REV-10" "$PROMPTS" \
  && assert_ok 13b5 "green notice reaches the namespaced looper seat" || assert_bad 13b5 "looper notice target: $(grep LOOP-BOT "$PROMPTS" | head -1)"

# [13c] reviewer PASS → review_passed + enqueue (exactly once across passes)
VERDICT_R="REVIEW VERDICT #REV-10 $SHA_RD PASS"
harvest_verdicts >/dev/null 2>&1
[[ "$(rstate REV-10)" == "review_passed" ]] \
  && assert_ok 13c "PASS → review_passed" || assert_bad 13c "state $(rstate REV-10)"
[[ "$(qcount REV-10 "$SHA_RD")" == 1 ]] \
  && assert_ok 13c2 "PASS → arbiter enqueued" || assert_bad 13c2 "enqueue on pass (n=$(qcount REV-10 "$SHA_RD"))"
grep -q '"event_type": "review.verdict"' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 13c3 "review.verdict telemetry emitted" || assert_bad 13c3 "no verdict telemetry"
harvest_verdicts >/dev/null 2>&1   # scrollback still shows the anchor...
[[ "$(qcount REV-10 "$SHA_RD")" == 1 ]] \
  && assert_ok 13c4 "seen-file dedup: re-harvest does not double-enqueue" || assert_bad 13c4 "double enqueue"

# [13d] reviewer BLOCK → critique dispatch to implementer, no enqueue
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rev5d
SHA_RE=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #REV-11 $SHA_RE"; VERDICT_R=""
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
mkdir -p "$STATE/reviews"
printf '[BLOCK] lib/x.sh:42 — unvalidated input → validate before use\n[CONCERNS] tests/x.sh:7 — weak assertion\n' \
  > "$STATE/reviews/REV-11-$SHA_RE.md"
VERDICT_R="REVIEW VERDICT #REV-11 $SHA_RE BLOCK"
: > "$PROMPTS"
harvest_verdicts >/dev/null 2>&1
[[ "$(rstate REV-11)" == "critique_dispatched" ]] \
  && assert_ok 13d "BLOCK → critique_dispatched" || assert_bad 13d "state $(rstate REV-11)"
grep -q "seat-b :: DISPATCH CRITIQUE: #REV-11 round 2/2 — see ${STATE}/reviews/REV-11-${SHA_RE}.md" "$PROMPTS" \
  && assert_ok 13d2 "implementer prompted with critique + findings path" || assert_bad 13d2 "no critique prompt: $(cat "$PROMPTS")"
[[ "$(qcount REV-11 "$SHA_RE")" == 0 ]] \
  && assert_ok 13d3 "blocked-under-budget sha NOT enqueued" || assert_bad 13d3 "enqueued on block"
grep -q '"recipient": "seat-b"' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 13d4 "review.critique telemetry names recipient" || assert_bad 13d4 "no critique telemetry"
grep -q '"findings_count": 2' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 13d5 "verdict telemetry counts findings from the evidence file" || assert_bad 13d5 "findings_count wrong"

# [13h] the fix after a BLOCK is a new sha on an already-green ticket: it must
# be gated and re-reviewed, not dropped by the green-retire rule
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rev5h
SHA_RH=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #REV-11 $SHA_RH"; VERDICT_R=""
: > "$PROMPTS"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
jq -e -s --arg s "$SHA_RH" 'any(.[]; .ticket == "REV-11" and .sha == $s and .suite == "green")' "$LOG" >/dev/null 2>&1 \
  && assert_ok 13h "re-verdict after BLOCK is gated at the new sha" || assert_bad 13h "new sha never gated"
[[ "$(rstate REV-11)" == "awaiting_review" ]] && grep -q "seat-r :: DISPATCH: Review #REV-11 @ ${SHA_RH} (round 2/2)" "$PROMPTS" \
  && assert_ok 13h2 "re-verdict goes back to the reviewer as round 2" || assert_bad 13h2 "state $(rstate REV-11): $(cat "$PROMPTS")"

# [13f] REV-JQ-1: evidence file with ZERO findings — `grep -c` prints "0"
# AND exits 1, so the old `|| printf '0'` concatenated a second 0 onto the
# count ("0\n0"), jq --argjson parse-errored, and the whole review.verdict
# payload was silently dropped. The event must now emit with findings_count 0.
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rev5f
SHA_RF=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #REV-12 $SHA_RF"; VERDICT_R=""
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
printf 'verdict: PASS\nthis evidence file has no findings-marker lines\n' \
  > "$STATE/reviews/REV-12-$SHA_RF.md"
VERDICT_R="REVIEW VERDICT #REV-12 $SHA_RF PASS"
harvest_verdicts >/dev/null 2>&1
grep -qF '"summary": "review PASS for #REV-12 (round 1, 0 findings)"' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 13f "zero-findings evidence: verdict telemetry emits with findings_count 0" \
  || assert_bad 13f "no/incorrect telemetry for REV-12"
[[ "$(rstate REV-12)" == "review_passed" ]] \
  && assert_ok 13f2 "zero-findings PASS still transitions review_passed" || assert_bad 13f2 "state $(rstate REV-12)"

# [13g] REV-JQ-1: non-numeric round in reviews.json (valid JSON, corrupt
# value) must degrade to round 0 in telemetry — without breaking the state
# machine transition. Under the old payload jq this was `tonumber` on "bad"
# → parse error → payload dropped.
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rev5g
SHA_RG=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #REV-13 $SHA_RG"; VERDICT_R=""
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
jq --arg t REV-13 '.reviews[$t].round = "bad"' "$STATE/reviews.json" > "$STATE/reviews.json.tmp" \
  && mv "$STATE/reviews.json.tmp" "$STATE/reviews.json"
printf '[CONCERNS] docs/x.md:1 — typo\n' > "$STATE/reviews/REV-13-$SHA_RG.md"
VERDICT_R="REVIEW VERDICT #REV-13 $SHA_RG PASS"
harvest_verdicts >/dev/null 2>&1
! grep -qF '"summary": "review PASS for #REV-13' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 13g "corrupt round cannot produce an accepted PASS receipt" \
  || assert_bad 13g "corrupt review produced PASS telemetry"
[[ "$(rstate REV-13)" == "awaiting_review" && "$(qcount REV-13 "$SHA_RG")" == 0 ]] \
  && assert_ok 13g2 "corrupt round keeps review pending, never enqueues" || assert_bad 13g2 "state $(rstate REV-13)"

# [13e] supervisor sources cleanly under TERM=dumb (tput hardening receipt)
RROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
dumb_rc=0
( cd "$RROOT" && TERM=dumb bash -c 'set -euo pipefail; REPO_DIR="$REPO_DIR" STATE_DIR="$STATE_DIR" source ./loop-bot-herd.sh status' ) >/dev/null 2>&1 || dumb_rc=$?
[[ "$dumb_rc" == 0 ]] && assert_ok 13e "supervisor sources cleanly under TERM=dumb" || assert_bad 13e "TERM=dumb source rc=$dumb_rc"
unset CONFIG_REVIEW_LOOP SEAT_NAME_reviewer

# ── 14: headless harvest wiring (HEADLESS-4) ────────────────────────────────
# Verdicts read from logs/<seat>.log (lib/headless.sh harness) instead of
# `herdr agent read`; gate + downstream identical; worker feedback becomes a
# headless_spawn critique turn; looper notices become durable log lines.
# Stub vendor CLI per HEADLESS-3's suite: bin-dir script recording its argv.
HB_BIN="$TEST_DIR/hb-bin"; mkdir -p "$HB_BIN"
printf '#!/bin/sh\nprintf "argv=%%s cwd=%%s\\n" "$*" "$(pwd)" >> "%s"\nsleep "${HB_STUB_SLEEP:-0.3}"\nexit "${HB_STUB_RC:-0}"\n' \
  "$TEST_DIR/hb-argv.log" > "$HB_BIN/opencode"
chmod +x "$HB_BIN/opencode"
export PATH="$HB_BIN:$PATH"
mkdir -p "$STATE/logs"

# [14a] headless green: log-scraped verdict, gate identical, enqueued
: > "$READS"
SHA_H1=$(git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m headless1 && git -C "$WTB" rev-parse HEAD)
printf 'worker chatter\nARCH DONE #H-1 %s\n' "$SHA_H1" > "$STATE/logs/seat-b.log"
VERDICT_B=""   # pane read must not be the source here
export HEADLESS_MODE=1
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
[[ "$(last_suite_of H-1)" == "green" ]] \
  && assert_ok 14a "headless: log verdict gated green" || assert_bad 14a "headless green ($(last_suite_of H-1))"
[[ ! -s "$READS" ]] \
  && assert_ok 14a2 "headless: no herdr agent read issued" || assert_bad 14a2 "pane read leaked: $(cat "$READS")"
[[ "$(qcount H-1 "$SHA_H1")" == 1 ]] \
  && assert_ok 14a3 "headless green enqueues exactly like pane mode" || assert_bad 14a3 "enqueue ($(qcount H-1 "$SHA_H1"))"

# [14b] headless RED: critique turn via headless_spawn, not PTY injection
: > "$PROMPTS"; : > "$TEST_DIR/hb-argv.log"
printf '#!/bin/sh\nexit 3\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -qm headlessred
SHA_H2=$(git -C "$WTB" rev-parse HEAD)
printf 'ARCH DONE #H-2 %s\n' "$SHA_H2" > "$STATE/logs/seat-b.log"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
[[ "$(last_suite_of H-2)" == "RED" ]] \
  && assert_ok 14b "headless RED recorded by the same gate" || assert_bad 14b "headless RED ($(last_suite_of H-2))"
CRIT_BRIEF="$STATE/briefs/seat-b-H-2-${SHA_H2}-red.md"
# the critique turn is a BACKGROUND spawn — give the vendor stub a beat to
# exec and record its argv before asserting on it (race observed 2026-09-24:
# identical code flaked here purely on scheduling)
sleep 0.5
[[ -f "$CRIT_BRIEF" ]] \
  && assert_ok 14b2 "RED feedback written as a critique brief" || assert_bad 14b2 "no critique brief at $CRIT_BRIEF"
grep -q "ARCH DONE #H-2" "$CRIT_BRIEF" && grep -q "suite is RED" "$CRIT_BRIEF" \
  && assert_ok 14b3 "critique brief carries re-verdict protocol + reason" || assert_bad 14b3 "critique brief content"
grep -q "BRIEF (file): $CRIT_BRIEF" "$TEST_DIR/hb-argv.log" \
  && assert_ok 14b4 "critique delivered via headless_spawn (vendor argv)" || assert_bad 14b4 "vendor argv: $(cat "$TEST_DIR/hb-argv.log")"
! grep -q "seat-b :: LOOP-BOT.*RED" "$PROMPTS" \
  && assert_ok 14b5 "no PTY prompt injected for RED in headless mode" || assert_bad 14b5 "herdr prompt leaked: $(cat "$PROMPTS")"
sleep 0.5   # let the stub vendor exit before the next spawn guard

# [14c] headless skipped-verdict: looper notice durable, no pane prompt
: > "$PROMPTS"
printf 'ARCH DONE #H-3 deadbeefdeadbeef\n' > "$STATE/logs/seat-b.log"
harvest_verdicts >/dev/null 2>&1
[[ "$(last_suite_of H-3)" == "skipped" ]] \
  && assert_ok 14c "fabricated sha still skipped (fail-closed unchanged)" || assert_bad 14c "H-3 $(last_suite_of H-3)"
ROWH3=$(jq -c -s '[.[] | select((.ticket | tostring) == "H-3")] | .[0]' "$LOG")
jq -e '(.host | type == "string" and length > 0) and (.pid | type == "number") and (.gate_log_sha256 == null)' <<<"$ROWH3" >/dev/null \
  && assert_ok 14c2 "HASH-1: skipped row carries host/pid but no gate_log_sha256 (no gate ran)" \
  || assert_bad 14c2 "H-3 evidence fields: $ROWH3"
# legacy rows (pre-HASH-1 shape) still parse under the same readers
printf '{"ts": 1, "ticket": "LEG-1", "sha": "aa", "seat": "s-old", "suite": "green", "exit_code": 0}\n' >> "$LOG"
jq -e -s --arg t LEG-1 'any(.[]; .ticket == $t and .suite == "green" and (.gate_log_sha256 == null))' "$LOG" >/dev/null \
  && assert_ok 14c4 "HASH-1: legacy row without evidence fields reads clean (absent → null)" \
  || assert_bad 14c4 "legacy row broke a reader"
[[ -f "$STATE/headless-notices.log" ]] && grep -q "absent from the repo" "$STATE/headless-notices.log" \
  && assert_ok 14c2 "looper notice durably logged (no swallowed alert)" || assert_bad 14c2 "no durable notice"
! grep -q "^looper[^ ]* ::" "$PROMPTS" \
  && assert_ok 14c3 "no herdr prompt to looper in headless mode" || assert_bad 14c3 "looper prompt leaked"

# [14e] headless re-verdict ceiling (HEADLESS-5): second conclusive RED for
# the same ticket → DEAD_LETTER, lease released, NO third critique spawn.
export CONFIG_HEADLESS_MAX_ATTEMPTS=2
printf '#!/bin/sh\nexit 3\n' > "$WTB/gate.sh"   # still the failing gate
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m dl1
SHA_H4=$(git -C "$WTB" rev-parse HEAD)
printf 'ARCH DONE #H-4 %s\n' "$SHA_H4" > "$STATE/logs/seat-b.log"
printf '{"version":1,"leases":[{"ticket":"H-4","seat":"seat-b","paths":[]}]}\n' > "$STATE/leases.json"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
[[ "$(last_suite_of H-4)" == "RED" ]] \
  && assert_ok 14e1 "attempt 1: RED critiques as usual" || assert_bad 14e1 "attempt 1 ($(last_suite_of H-4))"
grep -q '"ticket":"H-4"' "$STATE/leases.json" 2>/dev/null \
  && assert_ok 14e2 "lease held while attempts remain" || assert_bad 14e2 "lease missing mid-retries"
sleep 0.5
: > "$TEST_DIR/hb-argv.log"
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m dl2
SHA_H5=$(git -C "$WTB" rev-parse HEAD)
printf 'ARCH DONE #H-4 %s\n' "$SHA_H5" > "$STATE/logs/seat-b.log"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
[[ "$(last_suite_of H-4)" == "dead_letter" ]] \
  && assert_ok 14e3 "attempt 2 at ceiling: DEAD_LETTER recorded" || assert_bad 14e3 "attempt 2 ($(last_suite_of H-4))"
jq -e -s 'any(.[]; .ticket == "H-4" and .reason != "")' "$STATE/dead-letter.jsonl" >/dev/null 2>&1 \
  && assert_ok 14e4 "dead-letter.jsonl carries the structured record" || assert_bad 14e4 "no dead-letter record"
! grep -q '"ticket":"H-4"' "$STATE/leases.json" 2>/dev/null \
  && assert_ok 14e5 "DEAD_LETTER released the lease" || assert_bad 14e5 "lease still held"
[[ ! -s "$TEST_DIR/hb-argv.log" ]] \
  && assert_ok 14e6 "no critique spawn past the ceiling" || assert_bad 14e6 "spawned anyway: $(cat "$TEST_DIR/hb-argv.log")"
unset CONFIG_HEADLESS_MAX_ATTEMPTS

# [14f] in-batch drain + lease release (HL-RED-1, receipt F5): greens must
# not sit queued and leases must not outlive integration — the step the
# headless batch now runs after every concluded ticket (and the CLI e2e in
# tests/test_cli.sh exercises through the full batch).
printf '#!/bin/sh\nexit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m gate0
# clean queue first: earlier sections left stale queued records whose
# fixture trees conflict head-of-line (drain stops there, by design — that
# is the parked arbiter-batch-integration ticket's concern, not this step's)
if [[ -f "$Q" ]]; then
  jq -s -c 'map(select(.status != "queued")) | .[]' "$Q" > "$Q.tmp" && mv "$Q.tmp" "$Q"
fi
# ARB-SLUG-1 (arrived via integration): drain no longer silently creates the
# integration ref from the base — it refuses. One-time explicit init, the
# same function a real repo's setup would run, in-process so the slug
# binding matches the enqueue and the drain below.
arbiter_init_ref >/dev/null 2>&1 || true
SHA_H9=$(git -C "$WTB" rev-parse HEAD)
arbiter_enqueue H-9 seat-b "$SHA_H9" >/dev/null 2>&1
printf '{"version":1,"leases":[{"ticket":"H-9","seat":"seat-b","paths":[]}]}\n' > "$STATE/leases.json"
out14f=$(headless_drain_and_release 2>&1 || true)
h9st=$(jq -r -s --arg t H-9 '[.[] | select((.ticket|tostring) == $t)] | .[-1].status // "none"' "$Q" 2>/dev/null)
[[ "$h9st" == "integrated" ]] \
  && assert_ok 14f "in-batch step drains queued records to integrated" || assert_bad 14f "H-9 status: $h9st"
! grep -q '"ticket":"H-9"' "$STATE/leases.json" 2>/dev/null \
  && assert_ok 14f2 "integrated lease released in the same step" || assert_bad 14f2 "lease still held"
grep -q "arbiter: #H-9 integrated" <<<"$out14f" \
  && assert_ok 14f3 "drain outcome surfaced in the step output" || assert_bad 14f3 "no drain line: $out14f"

# [14d] pane mode untouched by all of the above
unset HEADLESS_MODE
VERDICT_A=""
harvest_verdicts >/dev/null 2>&1
[[ -s "$READS" ]] \
  && assert_ok 14d "pane mode still reads via herdr agent read" || assert_bad 14d "pane read missing"

# ── 15: integer-isolated ledger values (SUPER-1) ───────────────────────────
# The launcher wrote `"isolated": 1` (integer) while every reader compared
# against "true" — green suites on isolated seats then never reached the
# review seam / arbiter enqueue. Prove the integer shape flows through
# resolve → spawn → reap → ENQUEUE with the launcher's own ledger shape.
ledger_int() { # same v2 ledger, isolated as INTEGER 1 — the launcher's shape
  jq -cn --arg a "$WTA" --arg b "$WTB" '{version: 2, workspace_id: "wT", seats: [
    {name: "seat-a", kind: "opencode", pane: "wT:p1", worktree_dir: $a, branch: "swarm/ag/seat-a", isolated: 1},
    {name: "seat-b", kind: "opencode", pane: "wT:p2", worktree_dir: $b, branch: "swarm/ag/seat-b", isolated: 1}]}' > "$STATE/seats.json"
}
ledger_int
export HEADLESS_MODE=1
printf '#!/bin/sh\nprintf "%%s\\n" "$PWD" > "%s/gate-cwd.txt"\nexit 0\n' "$STATE" > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -qm intgate
SHA_I1=$(git -C "$WTB" rev-parse HEAD)
printf 'ARCH DONE #I-1 %s\n' "$SHA_I1" > "$STATE/logs/seat-b.log"
harvest_verdicts >/dev/null 2>&1
sleep 0.6; gate_reap >/dev/null 2>&1
sleep 0.5   # settle: ENQUEUE directives run inside the reap pass
[[ "$(last_suite_of I-1)" == "green" ]] \
  && assert_ok 15a "integer-isolated seat gates green" || assert_bad 15a "green ($(last_suite_of I-1))"
[[ "$(qcount I-1 "$SHA_I1")" == 1 ]] \
  && assert_ok 15b "integer-isolated green reaches the arbiter queue (review seam ran)" \
  || assert_bad 15b "enqueue n=$(qcount I-1 "$SHA_I1")"
[[ "$(cat "$STATE/gate-cwd.txt" 2>/dev/null)" == "$WTB" ]] \
  && assert_ok 15c "integer-isolated seat gated in its worktree, not root" \
  || assert_bad 15c "gate ran in: $(cat "$STATE/gate-cwd.txt" 2>/dev/null)"
unset HEADLESS_MODE

# ── 16: quota-deferred reviewer dispatch, retried on clear (QUOTA-2) ───────
# The reviewer's own pane reports the agy account wall (QUOTA-1's probe):
# DISPATCH_REVIEWER defers with a durable marker instead of dispatching;
# fresh greens during the pause defer too; the retry pass fires all of them
# the moment the probe clears; a fresh dispatch after clear goes straight
# through. Review loop ON, reviewer seat = seat-r (stub serves QUOTA_OUT).
# Sourcing the supervisor evals the shipped swarm.config.toml, which now
# binds reviewer.failover_seat by default (REV-FAILOVER-1) — §16 pins the
# NO-FAILOVER contract, so the binding is unset here; §17 exercises it.
export CONFIG_REVIEW_LOOP=1 CONFIG_REVIEW_MAX_ROUNDS=2 SEAT_NAME_reviewer=seat-r
unset CONFIG_REVIEW_FAILOVER_SEAT
VERDICT_A=""; VERDICT_B=""; VERDICT_R=""
export QUOTA_OUT='⚠ Individual quota reached. Please upgrade your subscription. Resets in 10m.'
DEFER="$STATE/quota-deferred.jsonl"
rm -f "$DEFER"

printf '#!/bin/sh\nexit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -qm quota1
SHA_Q1=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #Q-1 $SHA_Q1"
: > "$PROMPTS"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
! grep -q "seat-r :: DISPATCH" "$PROMPTS" \
  && assert_ok 16a "exhausted account: reviewer dispatch DEFERRED, not attempted" \
  || assert_bad 16a "dispatch fired despite quota wall"
[[ "$(rstate Q-1)" == "awaiting_review" ]] \
  && assert_ok 16a2 "review state machine still advanced (awaiting_review)" \
  || assert_bad 16a2 "state $(rstate Q-1)"
[[ -f "$DEFER" ]] && jq -e -s 'length == 1 and .[0].ticket == "Q-1" and .[0].round != null' "$DEFER" >/dev/null 2>&1 \
  && assert_ok 16b "durable pending-dispatch marker recorded (ticket/sha/round)" \
  || assert_bad 16b "marker: $(cat "$DEFER" 2>/dev/null)"

# second ticket green DURING the pause window → also defers
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m quota2
SHA_Q2=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #Q-2 $SHA_Q2"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
! grep -q "seat-r :: DISPATCH" "$PROMPTS" \
  && assert_ok 16c "pause window: second ticket's dispatch also deferred" \
  || assert_bad 16c "second dispatch fired during pause"
jq -e -s 'length == 2' "$DEFER" >/dev/null 2>&1 \
  && assert_ok 16c2 "marker accumulates both pending dispatches" \
  || assert_bad 16c2 "marker count: $(jq -s length "$DEFER" 2>/dev/null)"

# still exhausted → the retry pass is a no-op, marker survives
_quota_retry_deferred >/dev/null 2>&1
! grep -q "seat-r :: DISPATCH" "$PROMPTS" && [[ -f "$DEFER" ]] \
  && assert_ok 16d "retry pass no-ops while the account is still exhausted" \
  || assert_bad 16d "retry fired or marker lost while exhausted"

# clear the wall → one retry pass fires ALL pending dispatches
unset QUOTA_OUT
: > "$PROMPTS"
_quota_retry_deferred >/dev/null 2>&1
grep -q "seat-r :: DISPATCH: Review #Q-1 @ ${SHA_Q1} (round 1/2)" "$PROMPTS" \
  && grep -q "seat-r :: DISPATCH: Review #Q-2 @ ${SHA_Q2} (round 1/2)" "$PROMPTS" \
  && assert_ok 16e "quota cleared: ALL deferred dispatches retried with directive text" \
  || assert_bad 16e "retried prompts: $(cat "$PROMPTS")"
[[ ! -f "$DEFER" ]] \
  && assert_ok 16f "marker drained after successful retry" || assert_bad 16f "marker left behind"

# fresh dispatch after clear goes straight through (no defer residue)
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m quota3
SHA_Q3=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #Q-3 $SHA_Q3"
: > "$PROMPTS"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
grep -q "seat-r :: DISPATCH: Review #Q-3 @ ${SHA_Q3} (round 1/2)" "$PROMPTS" \
  && assert_ok 16g "post-clear fresh dispatch is immediate (defer machinery inert)" \
  || assert_bad 16g "fresh dispatch deferred wrongly: $(cat "$PROMPTS")"
unset CONFIG_REVIEW_LOOP SEAT_NAME_reviewer QUOTA_OUT

# ── 16n-p: HERDR-5 native notifications at the alert seams ────────────────
# The herdr stub grows a notification recorder + a probe-failure knob; the
# quota-defer seam is driven directly (it is the [16a] alert path, exercised
# end-to-end above). Every case re-probes via _HERDR_NOTIFY_MODE unset.
NOTIF="$TEST_DIR/notif.log"; : > "$NOTIF"
NOTIF_PROBE_RC=0
herdr() {
  if [[ "${1:-}" == "notification" ]]; then
    [[ "${2:-}" == "--help" ]] && return "$NOTIF_PROBE_RC"
    if [[ "${2:-}" == "show" ]]; then printf '%s || %s\n' "$3" "$5" >> "$NOTIF"; return 0; fi
    return 0
  fi
  if [[ "${1:-}" == "agent" && "${2:-}" == "read" ]]; then
    printf 'read %s\n' "$3" >> "$READS"
    [[ "${3:-}" == "seat-a" && -n "$VERDICT_A" ]] && printf '%s\n' "$VERDICT_A"
    [[ "${3:-}" == "seat-b" && -n "$VERDICT_B" ]] && printf '%s\n' "$VERDICT_B"
    [[ "${3:-}" == "seat-r" && -n "$VERDICT_R" ]] && printf '%s\n' "$VERDICT_R"
    [[ "${3:-}" == "seat-r" && -n "${QUOTA_OUT:-}" ]] && printf '%s\n' "$QUOTA_OUT"
  fi
  if [[ "${1:-}" == "agent" && "${2:-}" == "prompt" ]]; then
    printf '%s :: %s\n' "$3" "$4" >> "$PROMPTS"
  fi
  return 0
}

# [16n] inside HERDR_ENV=1 with probe support: defer seam emits a native
# notification carrying the [stampede:<slug>] prefix and ticket detail
unset _HERDR_NOTIFY_MODE
export HERDR_ENV=1 NOTIF_PROBE_RC=0
: > "$NOTIF"
_quota_defer_reviewer "NTF-1" "deadbeef" 1 2 >/dev/null 2>&1
grep -q "^\[stampede:.*\] agy quota exhausted || .*NTF-1" "$NOTIF" \
  && assert_ok 16n "quota-defer alert emits native notification inside HERDR_ENV=1" \
  || assert_bad 16n "notification missing: $(cat "$NOTIF")"

# [16o] probe failure (older herdr): no emission, alert path exit unchanged
unset _HERDR_NOTIFY_MODE
export NOTIF_PROBE_RC=2
: > "$NOTIF"
_quota_defer_reviewer "NTF-2" "deadbeef" 1 2 >/dev/null 2>&1
rc=$?
[[ ! -s "$NOTIF" && "$rc" == 0 ]] \
  && assert_ok 16o "probe-absent herdr: no notification, defer seam rc unchanged (0)" \
  || assert_bad 16o "notif='$(cat "$NOTIF")' rc=$rc"

# [16p] outside Herdr (HERDR_ENV unset): no emission, one degrade note
unset _HERDR_NOTIFY_MODE HERDR_ENV
export NOTIF_PROBE_RC=0
: > "$NOTIF"
_quota_defer_reviewer "NTF-3" "deadbeef" 1 2 >/dev/null 2>&1
rc=$?
[[ ! -s "$NOTIF" && "$rc" == 0 ]] \
  && assert_ok 16p "HERDR_ENV unset: no notification, defer seam rc unchanged (0)" \
  || assert_bad 16p "notif='$(cat "$NOTIF")' rc=$rc"
export HERDR_ENV=1   # restore for any trailing assertions in this pane

# ── 17: non-AGY reviewer failover on quota exhaustion (REV-FAILOVER-1) ────
# ADR 0018: with a failover seat configured (CONFIG_REVIEW_FAILOVER_SEAT
# naming a bound non-AGY seat), an exhausted agy account routes reviewer
# dispatch to the failover seat instead of deferring — one reviewer per
# verdict, no dual-active; the failover seat's verdict drives the same
# REV-1..5 state machine and is attributed in reviews.json + telemetry; the
# account clearing returns dispatch to the primary; deferred markers fail
# over (never both); an agy-kind or unset failover keeps QUOTA-2's defer.
export CONFIG_REVIEW_LOOP=1 CONFIG_REVIEW_MAX_ROUNDS=2 SEAT_NAME_reviewer=seat-r
export QUOTA_OUT='⚠ Individual quota reached. Please upgrade your subscription. Resets in 10m.'
CONFIG_REVIEW_FAILOVER_SEAT=arch_1 SEAT_NAME_arch_1=seat-f1 SEAT_KINDS_arch_1="opencode claude"
export CONFIG_REVIEW_FAILOVER_SEAT SEAT_NAME_arch_1 SEAT_KINDS_arch_1
VERDICT_A=""; VERDICT_B=""; VERDICT_R=""; VERDICT_F=""
EXPECTED_SEATS+=(seat-f1)
herdr() {
  if [[ "${1:-}" == "notification" ]]; then
    [[ "${2:-}" == "--help" ]] && return "${NOTIF_PROBE_RC:-0}"
    if [[ "${2:-}" == "show" ]]; then printf '%s || %s\n' "$3" "$5" >> "$NOTIF" 2>/dev/null; return 0; fi
    return 0
  fi
  if [[ "${1:-}" == "agent" && "${2:-}" == "read" ]]; then
    printf 'read %s\n' "$3" >> "$READS"
    [[ "${3:-}" == "seat-a" && -n "$VERDICT_A" ]] && printf '%s\n' "$VERDICT_A"
    [[ "${3:-}" == "seat-b" && -n "$VERDICT_B" ]] && printf '%s\n' "$VERDICT_B"
    [[ "${3:-}" == "seat-r" && -n "$VERDICT_R" ]] && printf '%s\n' "$VERDICT_R"
    [[ "${3:-}" == "seat-r" && -n "${QUOTA_OUT:-}" ]] && printf '%s\n' "$QUOTA_OUT"
    [[ "${3:-}" == "seat-f1" && -n "${VERDICT_F:-}" ]] && printf '%s\n' "$VERDICT_F"
  fi
  if [[ "${1:-}" == "agent" && "${2:-}" == "prompt" ]]; then
    printf '%s :: %s\n' "$3" "$4" >> "$PROMPTS"
  fi
  return 0
}

# [17a] fresh green during exhaustion + failover → dispatched to the
# failover seat (contract pointer in message), primary untouched, no marker
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rf1
SHA_RF1=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #RF-1 $SHA_RF1"
: > "$PROMPTS"; rm -f "$DEFER"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
grep -q "seat-f1 :: REVIEW FAILOVER: Review #RF-1 @ ${SHA_RF1} (round 1/2)" "$PROMPTS" \
  && grep -q "briefs/reviewer.md" "$PROMPTS" \
  && assert_ok 17a "exhausted + failover configured: dispatch routes to failover seat with brief pointer" \
  || assert_bad 17a "failover dispatch missing: $(cat "$PROMPTS")"
! grep -q "seat-r :: " "$PROMPTS" \
  && assert_ok 17a2 "primary reviewer NOT prompted during failover" || assert_bad 17a2 "primary prompted too"
[[ ! -f "$DEFER" ]] \
  && assert_ok 17a3 "no defer marker when failover serves the dispatch" || assert_bad 17a3 "marker written despite failover"
[[ "$(grep -cE '(seat-r|seat-f1) :: (DISPATCH: Review|REVIEW FAILOVER)' "$PROMPTS")" -eq 1 ]] \
  && assert_ok 17b "no dual-active: exactly one reviewer dispatch for the verdict" \
  || assert_bad 17b "reviewer dispatch count: $(grep -cE '(seat-r|seat-f1) :: (DISPATCH: Review|REVIEW FAILOVER)' "$PROMPTS")"

# [17c] the failover seat's verdict drives the same REV-1..5 machine and is
# attributed (reviews.json .reviewer + telemetry agent)
VERDICT_F="REVIEW VERDICT #RF-1 $SHA_RF1 PASS"
harvest_verdicts >/dev/null 2>&1
[[ "$(rstate RF-1)" == "review_passed" ]] \
  && assert_ok 17c "failover verdict transitions review_passed" || assert_bad 17c "state $(rstate RF-1)"
[[ "$(qcount RF-1 "$SHA_RF1")" -eq 1 ]] \
  && assert_ok 17c2 "failover PASS enqueues to arbiter (same machine)" || assert_bad 17c2 "enqueue n=$(qcount RF-1 "$SHA_RF1")"
[[ "$(jq -r --arg t RF-1 '.reviews[$t].reviewer // "none"' "$STATE/reviews.json" 2>/dev/null)" == "seat-f1" ]] \
  && assert_ok 17c3 "reviews.json attributes the verdict to the failover seat" \
  || assert_bad 17c3 "reviewer attribution missing"
grep -q '"agent": "seat-f1"' "$STATE"/traces/*.jsonl 2>/dev/null \
  && grep -q '"failover": true' "$STATE"/traces/*.jsonl 2>/dev/null \
  && assert_ok 17c4 "telemetry names the failover seat and failover flag" \
  || assert_bad 17c4 "failover telemetry missing"

# [17d] account clears → dispatch returns to the primary
unset QUOTA_OUT
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rf2
SHA_RF2=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #RF-2 $SHA_RF2"; VERDICT_F=""
: > "$PROMPTS"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
grep -q "seat-r :: DISPATCH: Review #RF-2 @ ${SHA_RF2} (round 1/2)" "$PROMPTS" \
  && assert_ok 17d "quota cleared: dispatch returns to the primary reviewer" \
  || assert_bad 17d "primary dispatch missing: $(cat "$PROMPTS")"
! grep -q "seat-f1 :: " "$PROMPTS" \
  && assert_ok 17d2 "failover seat idle after account clears" || assert_bad 17d2 "failover still serving"

# [17e] markers created WITHOUT failover fail over when one appears —
# exactly one resolution per deferred verdict (ADR 0018: never both)
unset CONFIG_REVIEW_FAILOVER_SEAT
export QUOTA_OUT='⚠ Individual quota reached. Please upgrade your subscription. Resets in 10m.'
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rf3
SHA_RF3=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #RF-3 $SHA_RF3"
: > "$PROMPTS"; rm -f "$DEFER"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
[[ -f "$DEFER" ]] && ! grep -q "seat-f1 :: " "$PROMPTS" \
  && assert_ok 17e "no failover configured: QUOTA-2 defer stands (marker written)" \
  || assert_bad 17e "defer-without-failover broken: $(cat "$DEFER" 2>/dev/null)"
export CONFIG_REVIEW_FAILOVER_SEAT=arch_1
: > "$PROMPTS"
_quota_retry_deferred >/dev/null 2>&1
grep -q "seat-f1 :: REVIEW FAILOVER: Review #RF-3 @ ${SHA_RF3}" "$PROMPTS" \
  && [[ ! -f "$DEFER" ]] && ! grep -q "seat-r :: " "$PROMPTS" \
  && assert_ok 17e2 "retry pass fails deferred markers over and drains them (primary untouched)" \
  || assert_bad 17e2 "marker failover: $(cat "$PROMPTS") / marker=$(cat "$DEFER" 2>/dev/null)"

# [17f] an agy-kind failover target is refused at resolution time (config
# has a parse-time guard; this is the runtime backstop) → defer stands
SEAT_KINDS_arch_1="agy"; export SEAT_KINDS_arch_1
git -C "$WTB" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rf4
SHA_RF4=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #RF-4 $SHA_RF4"
: > "$PROMPTS"; rm -f "$DEFER"
harvest_verdicts >/dev/null 2>&1; sleep 0.6; gate_reap >/dev/null 2>&1; sleep 0.5
[[ -f "$DEFER" ]] && ! grep -q "seat-f1 :: " "$PROMPTS" && ! grep -q "seat-r :: " "$PROMPTS" \
  && assert_ok 17f "agy-kind failover target refused — defer stands" \
  || assert_bad 17f "agy failover not refused: $(cat "$PROMPTS")"

# §17 cleanup: restore the failover-free default for anything trailing.
# VERDICT_F is emptied, never unset — the stub above reads it with ${:-}
# but keep the set-"" convention of VERDICT_A/VERDICT_B/VERDICT_R so a
# later stub revision can never abort a $( ) subshell on an unbound var.
SEAT_KINDS_arch_1="opencode claude"; export SEAT_KINDS_arch_1
VERDICT_F=""
unset CONFIG_REVIEW_FAILOVER_SEAT QUOTA_OUT
rm -f "$DEFER"

# ── 18: seeded-regression pair — verdict dedupe drops the sha (SEEDED-1) ───
# The pair discipline (tests/helpers/seed.sh): the harvest lane's
# (ticket, sha) dedupe must go RED when seeded into a ticket-only match —
# a RED verdict would then silently swallow every re-verdict at a new sha,
# exactly the false-skip the exact-sha protocol (ADR 0002) exists to
# prevent. Healthy half: RED@S1 then re-verdict@S2 IS re-gated (green row
# recorded). Seeded half: the same shape fails — no row for the new sha.
# Inline gating (gc=0) keeps verdict rows synchronous for determinism.
# shellcheck disable=SC1091  # shared seeded-pair helper (SEEDED-1)
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/seed.sh"
GATE_CONCURRENCY=0
export CONFIG_REVIEW_LOOP=0   # dedupe pair exercises the harvest lane only

# healthy half (ticket SD-A): RED@S1 → re-verdict@S2 gates green
printf '#!/bin/sh\nexit 1\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m sd-red
SHA_S1=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #SD-A $SHA_S1"; VERDICT_R=""
harvest_verdicts >/dev/null 2>&1
[[ "$(last_suite_of SD-A)" == "RED" ]] \
  && assert_ok 18a "healthy half: RED recorded at S1" || assert_bad 18a "RED@S1 (got $(last_suite_of SD-A))"
printf '#!/bin/sh\nexit 0\n' > "$WTB/gate.sh"
git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m sd-green
SHA_S2=$(git -C "$WTB" rev-parse HEAD)
VERDICT_B="ARCH DONE #SD-A $SHA_S2"
harvest_verdicts >/dev/null 2>&1
jq -e -s --arg t SD-A --arg s "$SHA_S2" 'any(.[]; (.ticket|tostring) == $t and .sha == $s and .suite == "green")' "$LOG" >/dev/null 2>&1 \
  && assert_ok 18b "healthy half: re-verdict at NEW sha is re-gated (green row)" \
  || assert_bad 18b "no green row for SD-A @ S2"

# seeded half (ticket SD-B): dedupe matches any sha for the ticket → the
# re-verdict after a conclusive RED is silently skipped, no row lands
sd_body='
  printf "#!/bin/sh\nexit 1\n" > "$WTB/gate.sh"
  git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m sd-seed-red
  S3=$(git -C "$WTB" rev-parse HEAD)
  VERDICT_B="ARCH DONE #SD-B $S3"
  harvest_verdicts >/dev/null 2>&1
  printf "#!/bin/sh\nexit 0\n" > "$WTB/gate.sh"
  git -C "$WTB" add -A; git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m sd-seed-green
  S4=$(git -C "$WTB" rev-parse HEAD)
  VERDICT_B="ARCH DONE #SD-B $S4"
  harvest_verdicts >/dev/null 2>&1
  jq -e -s --arg t SD-B --arg s "$S4" "any(.[]; (.ticket|tostring) == \$t and .sha == \$s)" "$LOG"
'
if with_seeded_defect harvest_verdicts 's/and \.sha == \$s and (\.suite/and (.suite/' "$sd_body"; then
  assert_ok 18c "seeded half: re-verdict row FAILS to land when dedupe drops the sha (teeth proven)"
else
  assert_bad 18c "seeded half: row landed despite sha-less dedupe — no teeth"
fi
VERDICT_B=""
GATE_CONCURRENCY=2
unset CONFIG_REVIEW_LOOP

# ── 19: arbiter hand-backs reach the worker (audit #9) ─────────────────────
# The drain records conflict/integration_red in its own process; the seat was
# never told. Capture worker_feedback instead of typing into a PTY.
HB_OUT="$TEST_DIR/handback.txt"
worker_feedback() { printf '%s|%s|%s|%s\n' "$1" "$2" "$4" "$5" >> "$HB_OUT"; }
: > "$HB_OUT"; : > "$STATE/handback-notified"
cat > "$Q" <<'HBQ'
{"ts":1,"ticket":"HB-1","seat":"arch-1","sha":"aaaaaaa1111111111111111111111111111111aa","status":"conflict","files":["lib/a.sh","lib/b.sh"]}
{"ts":2,"ticket":"HB-2","seat":"arch-2","sha":"bbbbbbb2222222222222222222222222222222bb","status":"integration_red","gate":{"log":"/tmp/arb-HB-2.log","failed_suite":"tests/test_hb.sh"}}
{"ts":3,"ticket":"HB-3","seat":"arch-1","sha":"ccccccc3333333333333333333333333333333cc","status":"integrated"}
HBQ
arbiter_handback_feedback

grep -q '^arch-1|HB-1|conflict|' "$HB_OUT" \
  && assert_ok 19a "conflict handed back to the owning seat" \
  || assert_bad 19a "conflict never reached the seat"
grep -q 'lib/a.sh, lib/b.sh' "$HB_OUT" \
  && assert_ok 19b "conflict message names the conflicting files" \
  || assert_bad 19b "conflict message carries no file evidence"
grep -q '^arch-2|HB-2|integration_red|' "$HB_OUT" \
  && assert_ok 19c "integration_red handed back to the owning seat" \
  || assert_bad 19c "integration_red never reached the seat"
grep -q '/tmp/arb-HB-2.log' "$HB_OUT" \
  && assert_ok 19d "RED message carries the gate log path" \
  || assert_bad 19d "RED message carries no gate log"
grep -q 'failed suite: tests/test_hb.sh' "$HB_OUT" \
  && assert_ok 19d2 "RED message names the failing suite (#168)" \
  || assert_bad 19d2 "RED message omits the failing suite"
expect 19e "$(grep -c 'HB-3' "$HB_OUT" || true)" 0 "integrated record is not handed back"

# Idempotent: a 30s poll must not re-prompt the same hand-back forever.
arbiter_handback_feedback
expect 19f "$(wc -l < "$HB_OUT" | tr -d ' ')" 2 "second pass re-prompts nothing"
unset -f worker_feedback

# ── 20: skipped and base_red stay judged on the next poll ──────────────────
GATE_CONCURRENCY=0
SHA_DJ=$(git -C "$WTB" rev-parse HEAD)
printf '{"ts":1,"ticket":"DJ-1","sha":"%s","seat":"seat-b","suite":"skipped"}\n' "$SHA_DJ" >> "$LOG"
printf '{"ts":2,"ticket":"DJ-2","sha":"%s","seat":"seat-b","suite":"base_red"}\n' "$SHA_DJ" >> "$LOG"
VERDICT_A=""
VERDICT_B=$(printf 'ARCH DONE #DJ-1 %s\nARCH DONE #DJ-2 %s' "$SHA_DJ" "$SHA_DJ")
harvest_verdicts >/dev/null 2>&1
dj=$(jq -s '[.[] | select(.ticket == "DJ-1" or .ticket == "DJ-2")] | length' "$LOG")
[[ "$dj" == 2 ]] \
  && assert_ok 20a "second pass does not re-judge skipped or base_red" \
  || assert_bad 20a "re-judged rows=$dj"

# ── 21: the bound and the profile, through the real entry points (GATE-HERM-2)
# With timeout(1) and gtimeout(1) hidden, lib/gate_timeout.py is the only
# bound left, so every gate in this section runs through the fallback.
# shellcheck disable=SC1091  # shared test helper
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/timeout-fixture.sh"
G21_REAL_PATH="$PATH"
G21_REAL_PY="${PYTHON_BIN:-}"
G21_REAL_LOOP="${CONFIG_REVIEW_LOOP:-}"
export CONFIG_REVIEW_LOOP=0
G21_FIX="$TEST_DIR/nopath"
hide_timeout_binaries "$G21_FIX"
unset TIMEOUT_BIN GATE_TIMEOUT_KIND GATE_TIMEOUT_BIN GATE_TIMEOUT_PY   # nothing earlier may have pinned a binary
# The suite the gates run: it records, in its own TMPDIR, that directory and
# what it was allowed to see.
G21_BODY=$(cat <<'G21CHK'
printf '%s\n' "$TMPDIR" > "$TMPDIR/tmpdir"
printf '%s|%s|%s|%s|%s\n' "${PROFILE_VAR:-}" "${LIT:-}" "${REPO_DIR:-}" "${PROJECT_SLUG:-}" "${CI:-}" > "$TMPDIR/env"
G21CHK
)
g21_gate() { # [PRELUDE] — a new seat-b commit whose gate records first, then runs PRELUDE; prints the sha
  # The parent sha makes every commit distinct: this runs in a command
  # substitution, so a counter would never advance.
  { printf '#!/bin/sh\n# g21 %s\n%s\n' "$(git -C "$WTB" rev-parse HEAD)" "$G21_BODY"; [[ -n "${1:-}" ]] && printf '%s\n' "$1"; printf 'exit 0\n'; } > "$WTB/gate.sh"
  git -C "$WTB" add -A
  git -C "$WTB" -c user.email=t@t -c user.name=t commit -q -m "g21 gate" >/dev/null
  git -C "$WTB" rev-parse HEAD
}
g21_clear() { rm -f "$STATE/gate-tmp/seat-b/tmpdir" "$STATE/gate-tmp/seat-b/env" "$STATE/gate-tmp/integration/tmpdir" "$STATE/gate-tmp/integration/env"; }
g21_rows() { jq -s --arg t "$1" '[.[] | select((.ticket|tostring) == $t)] | length' "$LOG" 2>/dev/null || printf 'err'; }

export PATH="$G21_FIX"
( ! command -v timeout && ! command -v gtimeout ) \
  && assert_ok 21a1 "the fixture hides timeout(1) and gtimeout(1)" \
  || assert_bad 21a1 "the fixture does not hide the binaries"
( resolve_gate_timeout && [[ "$GATE_TIMEOUT_KIND" == python ]] ) \
  && assert_ok 21a2 "the supervisor's only bound here is lib/gate_timeout.py" \
  || assert_bad 21a2 "the resolver did not pick the fallback"

# a. async: gate_spawn, then gate_reap.
SHA_21A=$(g21_gate); g21_clear
GATE_CONCURRENCY=2
VERDICT_B="ARCH DONE #G21A $SHA_21A"
harvest_verdicts >/dev/null 2>&1
reap_until G21A green 20
expect 21a3 "$(last_suite_of G21A)" green "gate_spawn then gate_reap record green through the fallback"
[[ -f "$STATE/gate-tmp/seat-b/tmpdir" ]] \
  && assert_ok 21a4 "the suite really started: its marker sits in its TMPDIR" \
  || assert_bad 21a4 "no marker from the suite"
expect 21a5 "$(cat "$STATE/gate-tmp/seat-b/tmpdir" 2>/dev/null)" "$STATE/gate-tmp/seat-b" "the worker gate gets the seat's own TMPDIR"

# b. the inline path in harvest_verdicts.
SHA_21I=$(g21_gate); g21_clear
GATE_CONCURRENCY=0
VERDICT_B="ARCH DONE #G21I $SHA_21I"
harvest_verdicts >/dev/null 2>&1
expect 21b1 "$(last_suite_of G21I)" green "the inline path records green through the fallback"
expect 21b2 "$(cat "$STATE/gate-tmp/seat-b/tmpdir" 2>/dev/null)" "$STATE/gate-tmp/seat-b" "inline: the suite ran in the seat's own TMPDIR"

# c. Nothing usable: nothing is spawned, nothing is RED, and the verdict waits.
SHA_21N=$(g21_gate); g21_clear
export PYTHON_BIN=/nonexistent
GATE_CONCURRENCY=2
VERDICT_B="ARCH DONE #G21N $SHA_21N"
harvest_verdicts >/dev/null 2>&1
n21=$(g21_rows G21N)
[[ "$n21" == 0 && "$(gate_running_count)" == 0 && ! -e "$STATE/gate-tmp/seat-b/tmpdir" ]] \
  && assert_ok 21c1 "async: with nothing to bound the gate, nothing is spawned and no verdict is recorded" \
  || assert_bad 21c1 "rows=$n21 running=$(gate_running_count)"
GATE_CONCURRENCY=0
harvest_verdicts >/dev/null 2>&1
expect 21c2 "$(g21_rows G21N)" 0 "inline: the verdict is deferred, never recorded as RED"
if [[ -n "$G21_REAL_PY" ]]; then export PYTHON_BIN="$G21_REAL_PY"; else unset PYTHON_BIN; fi
harvest_verdicts >/dev/null 2>&1
expect 21c3 "$(last_suite_of G21N)" green "once a bound is back, the deferred verdict is judged"

# d. A worker gate and the integration gate at the same time, each in the
#    TMPDIR its caller passed.
SHA_21C=$(g21_gate 'sleep 5'); g21_clear
GATE_CONCURRENCY=2
VERDICT_B="ARCH DONE #G21C $SHA_21C"
harvest_verdicts >/dev/null 2>&1                    # the worker gate is now running (5s)
git -C "$RD" worktree add -q --detach "$TEST_DIR/w21int" "refs/heads/swarm/${PROJECT_SLUG}/integration"
{ printf '#!/bin/sh\n%s\nexit 0\n' "$G21_BODY"; } > "$TEST_DIR/w21int/gate.sh"
git -C "$TEST_DIR/w21int" add -A
git -C "$TEST_DIR/w21int" -c user.email=t@t -c user.name=t commit -q -m "g21 integration gate"
SHA_21Z=$(git -C "$TEST_DIR/w21int" rev-parse HEAD)
jq -s -c 'map(select(.status != "queued")) | .[]' "$Q" > "$Q.tmp" && mv "$Q.tmp" "$Q"   # earlier sections leave queued records ahead of ours
arbiter_enqueue G21Z seat-z "$SHA_21Z" >/dev/null 2>&1
arbiter_drain >/dev/null 2>&1 || true                # returns inside the worker gate's 5s
gate_job_running G21C "$SHA_21C" \
  && assert_ok 21d1 "the integration gate ran while the worker gate was still running" \
  || assert_bad 21d1 "no overlap: the worker gate had already finished"
expect 21d2 "$(cat "$STATE/gate-tmp/seat-b/tmpdir" 2>/dev/null)" "$STATE/gate-tmp/seat-b" "worker gate: the seat's TMPDIR"
expect 21d3 "$(cat "$STATE/gate-tmp/integration/tmpdir" 2>/dev/null)" "$STATE/gate-tmp/integration" "integration gate: its own TMPDIR"
[[ "$(cat "$STATE/gate-tmp/seat-b/tmpdir" 2>/dev/null)" != "$(cat "$STATE/gate-tmp/integration/tmpdir" 2>/dev/null)" ]] \
  && assert_ok 21d4 "the two gates running at once did not share a TMPDIR" \
  || assert_bad 21d4 "the gates shared a TMPDIR"
reap_until G21C green 20
expect 21d5 "$(last_suite_of G21C)" green "the worker gate records green once it finishes"

# e. The profile's TOOLCHAIN_VARS reach the worker gate and the integration
#    gate alike; a denied token reaches neither.
cat >> "$STATE/profile.env" <<'G21PRF'
PROFILE_VAR="from-profile"
TOOLCHAIN_VARS="PROFILE_VAR LIT=lit-value REPO_DIR=/leak PROJECT_SLUG=leak HERDR_X=1"
G21PRF
SHA_21P=$(g21_gate); g21_clear
GATE_CONCURRENCY=0
VERDICT_B="ARCH DONE #G21P $SHA_21P"
harvest_verdicts >/dev/null 2>&1
expect 21e1 "$(last_suite_of G21P)" green "worker gate is green with a profile that names toolchain variables"
expect 21e2 "$(cat "$STATE/gate-tmp/seat-b/env" 2>/dev/null)" "from-profile|lit-value|||true" "worker gate: approved variables pass, denied ones do not, REPO_DIR is absent"
expect 21e3 "$(tail -n 1 "$STATE/gate-logs/seat-b-${SHA_21P}.log" 2>/dev/null)" "gate: profile $STATE/profile.env passed: PROFILE_VAR LIT" "worker gate log names what the profile passed"
printf 'y\n' > "$TEST_DIR/w21int/y.txt"
git -C "$TEST_DIR/w21int" add -A
git -C "$TEST_DIR/w21int" -c user.email=t@t -c user.name=t commit -q -m "g21 integration gate, with a profile"
SHA_21Y=$(git -C "$TEST_DIR/w21int" rev-parse HEAD)
jq -s -c 'map(select(.status != "queued")) | .[]' "$Q" > "$Q.tmp" && mv "$Q.tmp" "$Q"
arbiter_enqueue G21Y seat-z "$SHA_21Y" >/dev/null 2>&1
arbiter_drain >/dev/null 2>&1 || true
expect 21e4 "$(cat "$STATE/gate-tmp/integration/env" 2>/dev/null)" "from-profile|lit-value|||true" "integration gate: the same variables pass, and the same ones are denied"
# The supervisor's auto-drain is a separate process: it inherits none of the
# supervisor's bindings, so the profile has to be handed to it by name.
grep -q 'PROFILE_ENV="\$PROFILE_ENV"' "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/loop-bot-herd.sh" \
  && assert_ok 21f "the supervisor hands PROFILE_ENV to the arbiter drain" \
  || assert_bad 21f "the drain invocation does not pass PROFILE_ENV"

export PATH="$G21_REAL_PATH"
export CONFIG_REVIEW_LOOP="$G21_REAL_LOOP"

# ── summary ────────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
