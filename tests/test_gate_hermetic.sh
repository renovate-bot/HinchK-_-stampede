#!/usr/bin/env bash
# tests/test_gate_hermetic.sh — ARB-HERM-1 / GATE-HERM-2: a suite gate runs
# under an explicit allowlist, keeps the temp directory its caller passes,
# passes only the toolchain variables the profile approves, and stays bounded
# on a host with no timeout(1). Never skips for a missing binary: the
# hidden-binary sections are the Python fallback's coverage.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
PASS=0; FAIL=0
ok()  { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
# shellcheck disable=SC1091  # sibling lib under test
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck disable=SC1091  # shared test helper
source "$(dirname "${BASH_SOURCE[0]}")/helpers/timeout-fixture.sh"
# Every real caller loads the Python resolver before a gate (DOG-1). So does
# this suite; the dispatcher section covers the lazy load in the resolver.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/pyenv.sh"

# A gate inherits whatever the shell already resolved; start from a clean one.
unset TIMEOUT_BIN GATE_TIMEOUT_KIND GATE_TIMEOUT_BIN GATE_TIMEOUT_PY

D=$(mktemp -d /tmp/test-herm-XXXX)
D=$(cd "$D" && pwd -P)
T1="$D/tmp-one"
T2="$D/tmp-two"
mkdir -p "$T1" "$T2"
trap 'rm -rf "$D"' EXIT

# gate_in ENV_ASSIGNMENTS... -- SUITE_CMD [PROFILE] → the gate's output, from a
# fresh bash whose environment is exactly the assignments given. A failing
# gate yields empty output: the assertion fails, the suite goes on.
gate_in() {
  local envs=()
  while [[ "${1:-}" != -- ]]; do envs+=("$1"); shift; done
  shift
  env ${envs[@]+"${envs[@]}"} "$BASH" -c \
    'source "$1"; gate_exec "$2" "$3" "$4" "$5" "${6:-}" || true' _ \
    "$SCRIPT_DIR/lib/common.sh" "$D" "$T1" 10 "$@"
}
# gone PID — 0 once no process has that pid (a killed one lingers only until reaped).
gone() { local i; for ((i = 0; i < 40; i++)); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; return 1; }
# await_file FILE — 0 once FILE exists and is non-empty.
await_file() { local i; for ((i = 0; i < 100; i++)); do [[ -s "$1" ]] && return 0; sleep 0.1; done; return 1; }

echo "── gate_exec: the allowlist"

# Everything a pane carries that a suite must never see.
ambient=(REPO_DIR=/leak STATE_DIR=/leak PROJECT_SLUG=leak SWARM_CONFIG_NAME=leak STAMPEDE_CONFIG_X=leak
         HERDR_PANE_ID=w1:p1 KEEP_ME=yes LANG=zz_CN.UTF-8 TERM=xterm GIT_DIR=/leak EDITOR=leak)
# `_`, PWD and SHLVL are the suite's own /bin/sh at work (bash exports PWD and
# SHLVL and sets `_` for each command it runs; dash adds none). So is bash's
# unexported `TERM=dumb` default. They are not inherited, so TERM is not read
# from the shell below and the others are left out of the inherited set.
names=$(gate_in "${ambient[@]}" -- 'env | cut -d= -f1 | grep -v -x -e _ -e PWD -e SHLVL | sort | tr "\n" " "')
[[ "$names" == "CI HOME PATH TMPDIR " ]] \
  && ok "the suite inherits exactly PATH, HOME, CI and TMPDIR (saw: $names)" \
  || bad "allowlist: saw [$names]"
out=$(gate_in "${ambient[@]}" -- 'printf "[%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s]\n" "${REPO_DIR:-}" "${STATE_DIR:-}" "${PROJECT_SLUG:-}" "${SWARM_CONFIG_NAME:-}" "${STAMPEDE_CONFIG_X:-}" "${HERDR_PANE_ID:-}" "${KEEP_ME:-}" "${LANG:-}" "${EDITOR:-}" "${GIT_DIR:-}" "${CI:-}" "${TMPDIR:-}"')
[[ "$out" == "[||||||||||true|${T1}]" ]] \
  && ok "no ambient variable reaches the suite; CI=true and TMPDIR as passed" \
  || bad "allowlist values: $out"
out=$(gate_in -- 'printf "[%s]" "${PATH:+set}${HOME:+set}"')
[[ "$out" == "[setset]" ]] && ok "PATH and HOME are set" || bad "PATH/HOME: $out"

out=$(gate_exec "$D" "$T1" 10 'pwd -P' 2>/dev/null || true)
[[ "$out" == "$D" ]] && ok "runs in the requested dir" || bad "cwd: $out"
rc=0; gate_exec "$D/missing" "$T1" 10 true 2>/dev/null || rc=$?
[[ "$rc" == 127 ]] && ok "missing dir exits 127" || bad "missing dir rc=$rc"
rc=0; gate_exec "$D" "$T1" 10 'exit 3' 2>/dev/null || rc=$?
[[ "$rc" == 3 ]] && ok "suite exit code propagates" || bad "rc=$rc"

echo "── gate_exec: the temp directory"

out=$(gate_exec "$D" "$T1" 10 'printf "%s" "$TMPDIR"; echo only-one > "$TMPDIR/only-one"' 2>/dev/null || true)
[[ "$out" == "$T1" ]] && ok "the suite sees exactly the TMPDIR passed" || bad "TMPDIR: $out"
out=$(gate_exec "$D" "$T2" 10 'printf "%s" "$TMPDIR"; test -e "$TMPDIR/only-one" && echo shared || echo own' 2>/dev/null || true)
[[ "$out" == "${T2}own" ]] && ok "two calls with different directories do not share one" || bad "second TMPDIR: $out"
[[ ! -e "$D/gate-tmp" && ! -e "$T1/gate-tmp" && ! -e "$T2/gate-tmp" ]] \
  && ok "no directory gains a gate-tmp entry" || bad "a gate-tmp entry appeared under $D"

echo "── gate_exec: the profile's toolchain variables"

P="$D/profile.env"
cat > "$P" <<'EOF'
PROFILE_ASSIGNED="from-profile"
SHARED="profile-wins"
TOOLCHAIN_VARS="PROFILE_ASSIGNED SHARED LITERAL=lit-value UNDEFINED_BARE CALLER_ONLY PATH=/evil HOME=/evil TMPDIR=/evil CI=false REPO_DIR=/evil STATE_DIR=/evil PROJECT_SLUG=evil PROJECT_SLUG_X=1 SWARM_CONFIG_NAME=evil SWARM_CONFIG_NAME_X=1 STAMPEDE_CONFIG_X=evil HERDR_X=evil BAD-NAME=x =y 9BAD=z"
EOF
SHOW='printf "%s\n" "${PROFILE_ASSIGNED:-}" "${SHARED:-}" "${LITERAL:-}" "${CALLER_ONLY:-}" "${UNDEFINED_BARE:-}" "${CI:-}" "${TMPDIR:-}" "${HOME:-}"
      env | cut -d= -f1 | grep -E "^(REPO_DIR|STATE_DIR|PROJECT_SLUG|PROJECT_SLUG_X|SWARM_CONFIG_NAME|SWARM_CONFIG_NAME_X|STAMPEDE_CONFIG_X|HERDR_X)$" || true'
want="from-profile
profile-wins
lit-value
caller-value

true
$T1
$HOME"
out=$( export SHARED=caller-loses CALLER_ONLY=caller-value; gate_exec "$D" "$T1" 10 "$SHOW" "$P" 2>"$D/err" || true )
[[ "$out" == "$want" ]] \
  && ok "bare token from the profile, else the caller; NAME=value literal; undefined bare absent; denied and malformed dropped" \
  || bad "profile: got [$out]"
want_line="gate: profile $P passed: PROFILE_ASSIGNED SHARED LITERAL CALLER_ONLY"
[[ "$(cat "$D/err")" == "$want_line" ]] \
  && ok "the gate log names the profile and the variables it passed" \
  || bad "gate log line: $(cat "$D/err")"

out=$(FOO=bar gate_exec "$D" "$T1" 10 'printf "[%s]" "${FOO:-}"' 2>"$D/err" || true)
[[ "$out" == "[]" && ! -s "$D/err" ]] \
  && ok "without PROFILE nothing passes, and nothing is logged" \
  || bad "no profile: out=[$out] err=[$(cat "$D/err")]"

rc=0; gate_exec "$D" "$T1" 10 true "$D/no-such.env" 2>"$D/err" || rc=$?
[[ "$rc" == 0 && "$(cat "$D/err")" == "gate: profile $D/no-such.env not found — no toolchain variables passed" ]] \
  && ok "a profile path that does not exist is no profile, with one line in the gate log" \
  || bad "absent profile: rc=$rc err=[$(cat "$D/err")]"

out=$( export CALLER_ONLY=caller-value; gate_exec "$D" "$T1" 10 'echo suite-first-line' "$P" 2>&1 || true )
[[ "$(head -n 1 <<<"$out")" == "suite-first-line" && "$(tail -n 1 <<<"$out")" == "$want_line" ]] \
  && ok "the gate line follows the suite's output: the log's first line stays the suite's" \
  || bad "log order: $(printf '%s' "$out" | tr '\n' '~')"

echo "── the Python runner, with timeout(1) and gtimeout(1) hidden"

FIX="$D/nopath"
hide_timeout_binaries "$FIX"
( export PATH="$FIX"
  ! command -v timeout && ! command -v gtimeout && command -v jq >/dev/null && command -v git >/dev/null ) \
  && ok "the fixture really hides both binaries; other tools still resolve" \
  || bad "fixture does not hide timeout(1)/gtimeout(1)"
( export PATH="$FIX"; resolve_gate_timeout && [[ "$GATE_TIMEOUT_KIND" == python && -n "$GATE_TIMEOUT_PY" && -n "${PYTHON_BIN:-}" ]] ) \
  && ok "resolve_gate_timeout falls back to lib/gate_timeout.py" \
  || bad "resolver did not pick the Python fallback"
( export PATH="$FIX"; resolve_timeout 2>/dev/null ) \
  && bad "resolve_timeout learned the fallback" || ok "resolve_timeout stays binary-only"
( export PATH="$FIX"; resolve_gate_timeout; [[ "$GATE_TIMEOUT_KIND" == python && -z "${TIMEOUT_BIN:-}" ]] ) \
  && ok "the Python answer is not faked into TIMEOUT_BIN" || bad "TIMEOUT_BIN was set by the fallback"

rm -f "$T1/started"
rc=0; ( export PATH="$FIX"; gate_exec "$D" "$T1" 5 'echo started > "$TMPDIR/started"; exit 3' ) || rc=$?
[[ "$rc" == 3 && -f "$T1/started" ]] \
  && ok "the suite starts through the fallback and its status propagates (3)" \
  || bad "fallback start: rc=$rc started=$([[ -e "$T1/started" ]] && echo yes || echo no)"

rm -f "$T1/leader" "$T1/grandchild"
rc=0; ( export PATH="$FIX"; gate_exec "$D" "$T1" 1 'echo $$ > "$TMPDIR/leader"; sleep 300 & echo $! > "$TMPDIR/grandchild"; wait' ) || rc=$?
leader=$(cat "$T1/leader" 2>/dev/null || true)
grand=$(cat "$T1/grandchild" 2>/dev/null || true)
[[ "$rc" == 124 && -n "$leader" && -n "$grand" ]] && gone "$leader" && gone "$grand" \
  && ok "an over-deadline suite exits 124 and leaves nothing running, grandchild included" \
  || bad "expiry: rc=$rc leader=${leader:-?} grandchild=${grand:-?}"

rc=0; ( export PATH="$FIX"; gate_exec "$D" "$T1" 1 'trap "" TERM; echo $$ > "$TMPDIR/trapper"; sleep 300 & wait' ) || rc=$?
trapper=$(cat "$T1/trapper" 2>/dev/null || true)
[[ "$rc" == 124 && -n "$trapper" ]] && gone "$trapper" \
  && ok "a TERM-trapping suite still ends (KILL after the grace)" \
  || bad "TERM-trapper: rc=$rc pid=${trapper:-?}"

rc=0; ( export PATH="$FIX"; gate_exec "$D" "$T1" 5 'kill -9 "$$"' ) || rc=$?
[[ "$rc" == 137 ]] && ok "a suite that kills itself with KILL exits 137" || bad "kill -9: rc=$rc"

rm -f "$T1/runner.pid" "$T1/leader"
( export PATH="$FIX"; gate_exec "$D" "$T1" 60 'echo $PPID > "$TMPDIR/runner.pid"; echo $$ > "$TMPDIR/leader"; sleep 300' ) & GE=$!
if await_file "$T1/runner.pid" && await_file "$T1/leader"; then
  runner_pid=$(cat "$T1/runner.pid"); leader=$(cat "$T1/leader")
  kill -TERM "$runner_pid" 2>/dev/null || true
  rc=0; wait "$GE" || rc=$?
  [[ "$rc" == 143 ]] && gone "$runner_pid" && gone "$leader" \
    && ok "a TERM to the runner ends the suite (runner exits 143, like timeout(1))" \
    || bad "TERM to runner: rc=$rc runner=$runner_pid leader=$leader"
else
  kill "$GE" 2>/dev/null || true
  bad "the fallback runner never started the suite"
fi

echo "── the bound: strict and empty"

rm -f "$T1/started"
rc=0; ( export TIMEOUT_BIN=/nonexistent; gate_exec "$D" "$T1" 5 'echo started > "$TMPDIR/started"' ) 2>"$D/err" || rc=$?
[[ "$rc" == 125 && ! -e "$T1/started" ]] && grep -q 'TIMEOUT_BIN=/nonexistent is not a runnable timeout(1)' "$D/err" \
  && ok "TIMEOUT_BIN=/nonexistent fails without starting the suite" \
  || bad "strict TIMEOUT_BIN: rc=$rc err=[$(head -n 2 "$D/err")]"
( export PATH="$FIX" TIMEOUT_BIN=/nonexistent; resolve_gate_timeout 2>/dev/null ) \
  && bad "an explicit TIMEOUT_BIN was overridden by the fallback" \
  || ok "an explicit TIMEOUT_BIN is strict even when the fallback is available"

rm -f "$T1/started"
rc=0; ( export PATH="$FIX" PYTHON_BIN=/nonexistent; gate_exec "$D" "$T1" 5 'echo started > "$TMPDIR/started"' ) 2>"$D/err" || rc=$?
[[ "$rc" == 125 && ! -e "$T1/started" ]] && grep -q 'TIMEOUT_BIN=' "$D/err" && grep -q 'coreutils' "$D/err" && grep -q 'PYTHON_BIN=' "$D/err" \
  && ok "binaries hidden and PYTHON_BIN=/nonexistent fails with a remedy naming all three, without starting the suite" \
  || bad "nothing usable: rc=$rc err=[$(head -n 3 "$D/err")]"
# A runner that is not there would exit 2, which the arbiter reads as a
# failing suite. It has to be "cannot run".
rc=0; ( export PATH="$FIX" _COMMON_DIR="$D/no-runner"; resolve_gate_timeout 2>"$D/err" ) || rc=$?
[[ "$rc" == 1 ]] && grep -q 'gate_timeout.py is missing' "$D/err" && grep -q 'TIMEOUT_BIN=' "$D/err" && grep -q 'coreutils' "$D/err" \
  && ok "a missing lib/gate_timeout.py is 'cannot run', never the suite's exit 2" \
  || bad "missing runner: rc=$rc err=[$(head -n 3 "$D/err")]"
# Inject a fault into the runner itself: its status must be its own.
rc=0; ( export PATH="$FIX"; resolve_gate_timeout && "$PYTHON_BIN" - "$GATE_TIMEOUT_PY" <<'PY'
import subprocess
import sys

sys.path.insert(0, sys.argv[1].rsplit("/", 1)[0])
import gate_timeout


def broken(*args, **kwargs):
    raise RuntimeError("injected runner failure")


subprocess.Popen = broken
sys.exit(gate_timeout._guard(["1", "true"]))
PY
) 2>/dev/null || rc=$?
[[ "$rc" == 125 ]] \
  && ok "a runner that fails on its own exits 125, never 0 and never the suite's" \
  || bad "runner failure: rc=$rc"
# A TERM that lands after the suite has started but before the runner holds
# the suite's group must still reach the suite at once, not after the grace.
# The runner dies by the signal, so the clock has to be this shell's.
t0=$SECONDS
rc=0; ( export PATH="$FIX"; resolve_gate_timeout && "$PYTHON_BIN" - "$GATE_TIMEOUT_PY" <<'PY'
import os
import signal
import subprocess
import sys

sys.path.insert(0, sys.argv[1].rsplit("/", 1)[0])
import gate_timeout

start = subprocess.Popen


def signal_before_the_group(*args, **kwargs):
    proc = start(*args, **kwargs)
    os.kill(os.getpid(), signal.SIGTERM)    # lands before the runner has a group to signal
    return proc


subprocess.Popen = signal_before_the_group
sys.exit(gate_timeout._guard(["30", "sleep", "30"]))
PY
) 2>/dev/null || rc=$?
took=$((SECONDS - t0))
[[ "$rc" == 143 && "$took" -lt 3 ]] \
  && ok "a TERM that lands before the runner holds the suite's group still ends the suite at once (${took} s)" \
  || bad "early TERM: rc=$rc took=${took} s"

( unset TIMEOUT_BIN; resolve_gate_timeout; [[ "$GATE_TIMEOUT_KIND" == bin && -x "$GATE_TIMEOUT_BIN" ]] ) \
  && ok "with the binaries visible the bound is timeout(1) or gtimeout(1)" || bad "bin kind not chosen"
( export TIMEOUT_BIN; TIMEOUT_BIN="$(command -v gtimeout || command -v timeout)"; resolve_gate_timeout
  [[ "$GATE_TIMEOUT_KIND" == bin && "$GATE_TIMEOUT_BIN" == "$TIMEOUT_BIN" ]] ) \
  && ok "a runnable TIMEOUT_BIN is used as is" || bad "TIMEOUT_BIN not honoured"

echo "── the dispatcher: bash lib/common.sh gate DIR TMPDIR SECONDS CMD [PROFILE]"

CLI=("$BASH" "$SCRIPT_DIR/lib/common.sh" gate)
out=$("${CLI[@]}" "$D" "$T1" 10 'pwd -P' 2>/dev/null || true)
[[ "$out" == "$D" ]] && ok "runs in the requested dir" || bad "cwd: $out"
rc=0; "${CLI[@]}" "$D" "$T1" 10 'exit 3' 2>/dev/null || rc=$?
[[ "$rc" == 3 ]] && ok "suite exit code propagates" || bad "rc=$rc"
rc=0; "${CLI[@]}" "$D/missing" "$T1" 10 true 2>/dev/null || rc=$?
[[ "$rc" == 127 ]] && ok "missing dir exits 127" || bad "missing dir rc=$rc"
out=$(env "${ambient[@]}" "${CLI[@]}" "$D" "$T1" 10 'printf "[%s|%s|%s]" "${REPO_DIR:-}" "${KEEP_ME:-}" "${TMPDIR:-}"' || true)
[[ "$out" == "[||${T1}]" ]] && ok "same allowlist" || bad "allowlist: $out"
out=$("${CLI[@]}" "$D" "$T1" 10 'printf "[%s|%s]" "${PROFILE_ASSIGNED:-}" "${LITERAL:-}"' "$P" 2>/dev/null || true)
[[ "$out" == "[from-profile|lit-value]" ]] && ok "same profile handling" || bad "profile: $out"
# A relative PROFILE belongs to the caller's directory, not to the suite's.
out=$( cd "$D" && "${CLI[@]}" "$T2" "$T1" 10 'printf "[%s|%s]" "${PROFILE_ASSIGNED:-}" "${LITERAL:-}"' profile.env 2>"$D/err" || true )
[[ "$out" == "[from-profile|lit-value]" && "$(cat "$D/err")" == "gate: profile $D/profile.env passed: PROFILE_ASSIGNED SHARED LITERAL" ]] \
  && ok "a relative PROFILE resolves against the caller's directory" \
  || bad "relative profile: out=[$out] err=[$(cat "$D/err")]"
rc=0; "${CLI[@]}" "$D" "$T1" 10 true "$D/no-such.env" 2>"$D/err" || rc=$?
[[ "$rc" == 0 && "$(cat "$D/err")" == "gate: profile $D/no-such.env not found — no toolchain variables passed" ]] \
  && ok "same one-line log entry for an absent profile" || bad "absent profile: rc=$rc err=[$(cat "$D/err")]"
rc=0; ( export PATH="$FIX"; "${CLI[@]}" "$D" "$T1" 1 'sleep 300' ) || rc=$?
[[ "$rc" == 124 ]] && ok "bounded through the fallback: an over-deadline suite exits 124" || bad "fallback expiry: rc=$rc"
rc=0; "$BASH" "$SCRIPT_DIR/lib/common.sh" >/dev/null 2>&1 || rc=$?
[[ "$rc" == 1 ]] && ok "any other invocation is a usage error" || bad "usage rc=$rc"

grep -q 'worktrees/arbiter-' "$SCRIPT_DIR/lib/arbiter.sh" \
  && bad "gate worktree path still contains 'arbiter'" || ok "gate worktree path has no 'arbiter' substring"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
