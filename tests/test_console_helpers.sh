#!/usr/bin/env bash
# tests/test_console_helpers.sh — SEATMOD-2: the console vocabulary in
# lib/common.sh (say/step/note/warn/good/bad) is defined ONLY for a caller
# that does not already have the name.
#
# A sourced file replaces same-named functions in the caller. When SEATMOD-1
# moved the vocabulary into lib/common.sh, an unconditional definition there
# replaced the bad() of twelve test suites — each suite defines its own,
# the one that counts failures, before sourcing a lib that pulls common.sh
# in. From then on a failed assertion printed ✖ and the suite exited 0:
# green forever, whatever the code did. Found by a mutation run whose
# "killed" mutants were reported as survivors.
#
# Nothing in THIS file sources lib/common.sh in this shell: each cell runs
# in a fresh platform-floor bash (/bin/bash) so the definitions under test
# never reach this suite's own counters.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
PASS=0; FAIL=0
ok()  { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
# in_bash SCRIPT — SCRIPT in a fresh /bin/bash with -euo pipefail; $1 inside
# SCRIPT is the repo root. Output (stdout+stderr) is captured, rc in $RC.
in_bash() {
  local rc=0
  OUT=$(/bin/bash -euo pipefail -c "$1" _ "$SCRIPT_DIR" 2>&1) || rc=$?
  RC=$rc
}

echo '==> 1: a caller that already has bad() keeps it (the twelve suites'"'"' shape)'
in_bash '
  FAIL=0
  bad() { printf "SUITE-BAD %s\n" "$1"; FAIL=$((FAIL + 1)); }
  source "$1/lib/config.sh"            # pulls lib/common.sh in, as test_config.sh does
  bad "a failed assertion"
  printf "FAIL=%s\n" "$FAIL"
  [[ "$FAIL" -eq 1 ]]'
[[ "$RC" == 0 && "$OUT" == *'SUITE-BAD a failed assertion'* && "$OUT" == *'FAIL=1'* ]] \
  && ok '1a: own bad() survives a lib that reaches lib/common.sh, and still counts' \
  || bad "1a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"
[[ "$OUT" != *'✖'* ]] \
  && ok '1b: the library'"'"'s bad() did not answer in its place' || bad '1b: the library bad() ran'

echo '==> 2: the same, sourcing lib/common.sh directly (test_gate_hermetic.sh'"'"'s shape)'
in_bash '
  FAIL=0
  bad() { printf "SUITE-BAD %s\n" "$1"; FAIL=$((FAIL + 1)); }
  source "$1/lib/common.sh"
  bad "again"
  [[ "$FAIL" -eq 1 ]]'
[[ "$RC" == 0 && "$OUT" == 'SUITE-BAD again' ]] \
  && ok '2a: a direct source keeps the caller'"'"'s bad() too' || bad "2a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"

echo '==> 3: every name is kept, not only bad()'
in_bash '
  note()  { printf "N:%s\n" "$1"; }
  warn()  { printf "W:%s\n" "$1"; }
  step()  { printf "S:%s\n" "$1"; }
  good()  { printf "G:%s\n" "$1"; }
  say()   { printf "Y:%s\n" "$1"; }
  source "$1/lib/common.sh"
  note n; warn w; step s; good g; say y'
[[ "$RC" == 0 && "$OUT" == $'N:n\nW:w\nS:s\nG:g\nY:y' ]] \
  && ok '3a: note/warn/step/good/say all survive the source' || bad "3a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"

echo '==> 4: a caller with nothing gets the shared vocabulary (lib/seating.sh'"'"'s dependency)'
in_bash '
  source "$1/lib/common.sh"
  for f in say step note warn good bad; do
    declare -F "$f" >/dev/null 2>&1 || { printf "MISSING %s\n" "$f"; exit 1; }
  done
  note "plain"
  warn "careful"
  printf "bad-fd: "; bad "stderr"'
[[ "$RC" == 0 && "$OUT" == *'plain'* && "$OUT" == *'⚠ careful'* ]] \
  && ok '4a: all six defined; note and warn speak' || bad "4a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"
[[ "$OUT" == *$'bad-fd:   ✖ stderr'* ]] \
  && ok '4b: bad() still writes to stderr' || bad "4b: bad() output moved — got $(printf '%s' "$OUT" | tr '\n' '|')"

echo '==> 5: colors are the caller'"'"'s — set, they are used; unset, set -u does not trip'
in_bash '
  BLUE="<b>"; RESET="</>"; DIM="<d>"; YELLOW="<y>"; GREEN="<g>"; RED="<r>"
  source "$1/lib/common.sh"
  step "s"; note "n"; warn "w"; good "g"; say "y"'
[[ "$RC" == 0 && "$OUT" == $'  <b>•</> s\n  <d>n</>\n  <y>⚠ w</>\n  <g>✓ g</>\n  y' ]] \
  && ok '5a: bound colors are used' || bad "5a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"

echo '==> 6: a caller that defines its own AFTER sourcing still overrides (loop-bot-herd.sh)'
in_bash '
  source "$1/lib/common.sh"
  warn() { printf "SUPERVISOR %s\n" "$1"; }
  bad()  { printf "SUPERVISOR-BAD %s\n" "$1"; }
  warn w; bad b'
[[ "$RC" == 0 && "$OUT" == $'SUPERVISOR w\nSUPERVISOR-BAD b' ]] \
  && ok '6a: a later definition wins, as it always did' || bad "6a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"

echo '==> 7: the module still gets the vocabulary through the boot'"'"'s load order'
# herdr-loop-swarm.sh sources common.sh first and lib/seating.sh later;
# seating's warn() must be the shared one or its warnings vanish.
in_bash '
  source "$1/lib/common.sh"
  source "$1/lib/seating.sh"
  warn "from the module"'
[[ "$RC" == 0 && "$OUT" == *'⚠ from the module'* ]] \
  && ok '7a: lib/seating.sh'"'"'s warn() resolves to the shared vocabulary' || bad "7a: rc=$RC out=$(printf '%s' "$OUT" | tr '\n' '|')"

printf '\ntest_console_helpers: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
