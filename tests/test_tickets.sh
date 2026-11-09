#!/usr/bin/env bash
# tests/test_tickets.sh — lib/tickets.py fixture table (ELIG-1, ADR 0020).
#
# One scratch repo of ticket fixtures; each row pins an expected `eligible`
# verdict (+ reason) or a `claims` membership. The module is the single
# eligibility authority: partition and headless ask it, they never read
# ticket frontmatter themselves (CONTEXT.md §16).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# shellcheck disable=SC1091  # shared interpreter resolver (DOG-1)
source "$ROOT/lib/pyenv.sh"
resolve_python >/dev/null
TICKETS="$ROOT/lib/tickets.py"
REPO="$T/repo"
mkdir -p "$REPO/maps/tickets" "$REPO/.herdr-swarm"

PASS=0; FAIL=0
ok()  { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

# ── fixtures ────────────────────────────────────────────────────────────────
fx() { # FILE FRONTMATTER-LINES — write a ticket fixture
  { printf -- '---\n'; for l in "$@"; do printf '%s\n' "$l"; done; printf -- '---\n'; } \
    > "$REPO/maps/tickets/$1"
}
fx odd-name.md      'id: ELIG-A' 'status: backlog' 'owns: lib/a.sh'
fx nostatus.md      'id: ELIG-NOSTATUS' 'owns: lib/b.sh'
fx unknown.md       'id: ELIG-UNKNOWN' 'status: wip' 'owns: lib/c.sh'
fx queued.md        'id: ELIG-QUEUED' 'status: queued' 'owns: lib/d.sh'
fx inprog.md        'id: ELIG-INPROG' 'status: in_progress' 'owns: lib/e.sh'
fx human.md         'id: ELIG-HUMAN' 'status: backlog' 'assignee: human' 'owns: lib/f.sh'
fx arch-role.md     'id: ELIG-ARCH' 'status: backlog' 'assignee: arch' 'owns: lib/g.sh'
fx arch2.md         'id: ELIG-ARCH2' 'status: backlog' 'assignee: arch-2-stampede' 'owns: lib/h.sh'
fx research.md      'id: ELIG-RESEARCH' 'status: backlog' 'assignee: research' 'owns: lib/i.sh'
fx blocked.md       'id: ELIG-BLOCKED' 'status: backlog' 'blocked_by: [ELIG-OPEN]' 'owns: lib/j.sh'
fx blockeddone.md   'id: ELIG-BLOCKEDDONE' 'status: backlog' 'blocked_by: [ELIG-TERMDONE]' 'owns: lib/k.sh'
fx open.md          'id: ELIG-OPEN' 'status: in_progress'
fx termdone.md      'id: ELIG-TERMDONE' 'status: resolved'
fx resq.md          'id: ELIG-RES-Q' 'status: resolved' 'owns: lib/m.sh'
fx resi.md          'id: ELIG-RES-I' 'status: resolved' 'owns: lib/n.sh'
fx resn.md          'id: ELIG-RES-N' 'status: resolved' 'owns: lib/o.sh'
# terminal claims depend on the arbiter ledger (ADR 0020 decision 4)
printf '{"ts":1,"ticket":"ELIG-RES-Q","seat":"x","sha":"a","status":"queued"}\n'      > "$REPO/.herdr-swarm/integration.jsonl"
printf '{"ts":2,"ticket":"ELIG-RES-I","seat":"x","sha":"b","status":"integrated"}\n' >> "$REPO/.herdr-swarm/integration.jsonl"
# ELIG-RES-N: resolved, ledger exists, no entry for it → no claim (PART-1 regression row)

# ── helpers ─────────────────────────────────────────────────────────────────
elig() { # ID MODE SEAT → prints reason; rc 0 eligible, 1 ineligible
  local out rc=0
  out=$("$PYTHON_BIN" "$TICKETS" eligible "$1" --mode "$2" --seat "$3" --repo "$REPO" 2>&1) || rc=$?
  printf '%s' "$out"
  return "$rc"
}
expect_eligible() { # ID MODE SEAT [EXPECTED-REASON]
  local id="$1" mode="$2" seat="$3" want="${4:-}" got rc=0
  got=$(elig "$id" "$mode" "$seat") || rc=$?
  if [[ "$rc" == 0 && -z "$want" ]]; then
    ok "$id eligible ($mode, $seat)"
  elif [[ "$rc" == 1 && "$got" == "ineligible: $want" ]]; then
    ok "$id ineligible ($mode, $seat): $want"
  else
    bad "$id ($mode, $seat): rc=$rc got='[$got]' want='ineligible: $want'"
  fi
}
claims_has() { # ID EXPECTED(0|1)
  local id="$1" want="$2"
  if "$PYTHON_BIN" "$TICKETS" claims --repo "$REPO" | cut -f1 | grep -qx "$id"; then
    [[ "$want" == 1 ]] && ok "claims holds $id" || bad "claims holds $id (unexpected)"
  else
    [[ "$want" == 0 ]] && ok "claims omits $id" || bad "claims omits $id (expected)"
  fi
}

# ── record: identity is the frontmatter id, never the filename ─────────────
rec=$("$PYTHON_BIN" "$TICKETS" record ELIG-A --repo "$REPO") \
  && jq -e '.id == "ELIG-A" and (.file | endswith("odd-name.md")) and .category == "intake"' <<<"$rec" >/dev/null \
  && ok "record: id ≠ filename (ELIG-A found via id: scan)" \
  || bad "record: id ≠ filename lookup"
if "$PYTHON_BIN" "$TICKETS" record NO-SUCH-TICKET --repo "$REPO" >/dev/null 2>&1; then
  bad "record: unknown id still resolved"
else
  ok "record: unknown id fails closed"
fi

# ── eligible: the fixture table ────────────────────────────────────────────
expect_eligible ELIG-A         headless arch_1
expect_eligible ELIG-NOSTATUS  headless arch_1 'no status'
expect_eligible ELIG-UNKNOWN   headless arch_1 'unknown status: wip'
expect_eligible ELIG-QUEUED    headless arch_1
expect_eligible ELIG-INPROG    headless arch_1 'status: in_progress'
expect_eligible ELIG-HUMAN     headless arch_1 'assignee: human'
expect_eligible ELIG-ARCH      headless arch-1-stampede
expect_eligible ELIG-ARCH      headless agy-docs-stampede 'assignee: arch'
expect_eligible ELIG-ARCH2     headless arch_1 'assignee: arch-2-stampede'
expect_eligible ELIG-ARCH2     headless arch_2
expect_eligible ELIG-RESEARCH  headless arch_1 'unknown assignee'
expect_eligible ELIG-BLOCKED   headless arch_1 'blocked by: ELIG-OPEN'
expect_eligible ELIG-BLOCKEDDONE headless arch_1

# ── claims: exactly the tickets holding paths (ADR 0020 decisions 1–4) ─────
claims_has ELIG-INPROG    1   # claimed
claims_has ELIG-OPEN      1   # claimed (in-flight blocker)
claims_has ELIG-NOSTATUS  1   # missing status fails closed as a claim
claims_has ELIG-UNKNOWN   1   # unknown status fails closed as a claim
claims_has ELIG-RES-Q     1   # terminal, work queued for the arbiter
claims_has ELIG-RES-I     0   # terminal, integrated → released
claims_has ELIG-RES-N     0   # terminal, absent from the ledger → no claim (PART-1 regression)
claims_has ELIG-A         0   # intake is never a claim
claims_has ELIG-QUEUED    0   # queued is intake, not a claim (decision 1)
claims_has ELIG-HUMAN     0   # intake despite assignee

# ledger gone entirely: terminal tickets stop claiming; claimed stay claimed
rm -f "$REPO/.herdr-swarm/integration.jsonl"
claims_has ELIG-RES-Q     0
claims_has ELIG-INPROG    1

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
