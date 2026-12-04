#!/usr/bin/env bash
# lib/common.sh — Shared helpers for the swarm libraries
# Sourced by: lib/profile.sh, lib/config.sh, lib/briefs.sh, lib/lifecycle.sh,
#             lib/quota.sh, lib/seating.sh
#
# Provides:
#   slugify: Herdr-legal agent-name slug emitter (grammar ^[a-z][a-z0-9_-]*$,
#            empirically established in docs/findings/herdr-semantics.md §C)
#   say/step/note/warn/good/bad: the console output vocabulary every entry
#            point and lib/seating.sh speak (SEATMOD-1)
#   lock_reap_stale: the one reaper for pid-stamped mkdir locks — re-validates
#            the holder under an flock guard before removing (HYG-1)
#   herdr_has_wait_output: once-per-process `pane wait-output` capability
#            probe (HERDR-2 / ADR 0017 D5)
#   gate_exec, resolve_gate_timeout: the hermetic, bounded suite gate
#            (ARB-HERM-1, GATE-HERM-2); resolve_timeout: binary-only bound
#            for the callers that run "$TIMEOUT_BIN" themselves (DOG-15)
#
# Executed: bash lib/common.sh gate DIR TMPDIR SECONDS CMD [PROFILE]

set -euo pipefail

_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# A gate describes this commit only while HEAD and visible files match it.
gate_tree_matches() { # DIR SHA
  local dir="$1" want_sha="$2" head_full sha_full dirt
  head_full=$(git -C "$dir" rev-parse HEAD 2>/dev/null) || return 1
  sha_full=$(git -C "$dir" rev-parse "${want_sha}^{commit}" 2>/dev/null) || return 1
  [[ -n "$head_full" && "$head_full" == "$sha_full" ]] || return 1
  dirt=$(git -C "$dir" status --porcelain 2>/dev/null) || return 1
  [[ -z "$dirt" ]]
}

# Convert an arbitrary project name into a Herdr-legal slug:
#   - lowercase everything
#   - any character outside [a-z0-9_-] becomes "-"
#   - prefix "s-" when the result does not start with a lowercase letter
#   - empty input falls back to "swarm"
# Examples: MyApp -> myapp · loop.bot -> loop-bot · 123-app -> s-123-app · a'b -> a-b
slugify() {
  local s="${1:-}"
  s=$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_-]+/-/g')
  if [[ -z "$s" ]]; then
    printf 'swarm\n'
    return 0
  fi
  [[ "$s" =~ ^[a-z] ]] || s="s-${s}"
  # Herdr caps agent names at 32 chars and seats prepend up to 15 ("looper_standby-"),
  # so the slug must stay <= 17. Longer slugs truncate to 11 + "-" + 4-digit checksum
  # (distinct long repos sharing a prefix must not collide on agent names).
  if (( ${#s} > 16 )); then
    local sum
    sum=$(printf '%s' "$s" | cksum | cut -d' ' -f1)
    s=$(printf '%s-%04d' "${s:0:11}" $(( sum % 10000 )))
  fi
  printf '%s\n' "$s"
}

# Stable per-project telemetry session id: minted once, persisted in the
# swarm state dir, shared by launcher + supervisor so one Ops-pane stream
# shows every event (lifecycle, dispatches, suite verdicts).
telemetry_session_id() { # STATE_DIR
  local f="${1}/telemetry-session"
  if [[ -f "$f" && -s "$f" ]]; then
    cat "$f"
    return 0
  fi
  mkdir -p "$1"
  printf 'swarm-%s\n' "$(date +%Y%m%d-%H%M%S)" > "$f"
  cat "$f"
}

# ── console output helpers (SEATMOD-1) ──────────────────────────────────────
# The shared step/note/warn/good/bad vocabulary, moved out of
# herdr-loop-swarm.sh so lib/seating.sh can speak it too. Colors belong to
# the caller — the boot script probes tput once before any output — so the
# ${VAR:-} guards keep every definition expansion-safe under `set -u` even
# when sourced before a terminal probe has run.
#
# Each name is defined ONLY when the caller does not already have it
# (SEATMOD-2). A sourced file replaces same-named functions, and these are
# ordinary words: twelve test suites define their own bad() — the one that
# counts failures — before sourcing a lib that pulls this file in. An
# unconditional definition here replaced every one of them, and from then on
# a failed assertion printed ✖ and the suite exited 0. A caller that defines
# its own AFTER sourcing (loop-bot-herd.sh) still overrides as before.
declare -F say  >/dev/null 2>&1 || say()  { printf '  %s\n' "$1"; }
declare -F step >/dev/null 2>&1 || step() { printf '  %s•%s %s\n' "${BLUE:-}" "${RESET:-}" "$1"; }
declare -F note >/dev/null 2>&1 || note() { printf '  %s%s%s\n' "${DIM:-}" "$1" "${RESET:-}"; }
declare -F warn >/dev/null 2>&1 || warn() { printf '  %s⚠ %s%s\n' "${YELLOW:-}" "$1" "${RESET:-}"; }
declare -F good >/dev/null 2>&1 || good() { printf '  %s✓ %s%s\n' "${GREEN:-}" "$1" "${RESET:-}"; }
declare -F bad  >/dev/null 2>&1 || bad()  { printf '  %s✖ %s%s\n' "${RED:-}" "$1" "${RESET:-}" >&2; }

# ── mkdir-lock reclamation (HYG-1; body was lib/arbiter.sh _arb_reap_lock) ─
# lock_reap_stale LOCK_DIR [release] — remove a pid-stamped mkdir-lock
# directory, or leave it. The lock protocols (arbiter_lock in lib/arbiter.sh,
# _wt_lock in lib/worktree.sh) are mkdir create-or-fail with the holder's pid
# inside; the holder's death is what makes a lock stale.
#
#   reap     (default)  remove when the holder pid is dead
#   release             remove only when the caller is the holder (unlock)
#
# The caller decides a lock LOOKS stale; that decision is made again here,
# under an exclusive flock on <lock>.reap, right before the removal. A stale
# observer acting on an earlier read would otherwise delete a lock a new live
# owner has just taken — two holders and no lock. Reapers serialize on that
# guard, and the OS releases it if a reaper crashes. A pid that cannot be read
# is never a reason to remove, and neither is a holder this user cannot signal
# (PermissionError): both mean "not proven dead", and the lock stays.
#
# Needs $PYTHON_BIN (resolve_python, lib/pyenv.sh). Silent on purpose, and
# always exit 0 on a kept lock: callers capture stdout and re-inspect the lock
# path to learn what happened.
lock_reap_stale() { # LOCK_DIR [release]
  "$PYTHON_BIN" - "$1" "${2:-reap}" <<'PY'
import fcntl
import os
from pathlib import Path
import shutil
import sys

lock = Path(sys.argv[1])
with Path(str(lock) + ".reap").open("a") as guard:
    fcntl.flock(guard, fcntl.LOCK_EX)
    try:
        owner = int((lock / "pid").read_text().strip())
    except (FileNotFoundError, ValueError):
        sys.exit(0)
    if owner <= 0:
        sys.exit(0)
    if sys.argv[2] == "release":
        remove = owner == os.getppid()
    else:
        try:
            os.kill(owner, 0)
            remove = False
        except ProcessLookupError:
            remove = True
        except PermissionError:
            remove = False
    if remove:
        shutil.rmtree(lock)
PY
}

# ── herdr pane wait-output capability (HERDR-2 / ADR 0017 D5) ───────────────
# Single-target output waits should block on `herdr pane wait-output` instead
# of timeout-and-recheck polls (ADR 0017 D1), but adoption is feature-gated:
# a Herdr without the primitive degrades to today's behavior, never fails.
# The probe runs once per process and logs exactly one degradation line when
# the primitive is absent.

# Brief-delivery anchor: the standing-brief prompt deliver_brief_nonce writes
# into the seat's pane — the stable, greppable "the brief reached this pane"
# marker the seat-verify seam waits on.
# shellcheck disable=SC2034  # consumed by sourcing siblings (lifecycle.sh)
BRIEF_ACK_REGEX='STANDING BRIEF:'

_HERDR_WAIT_OUTPUT_CACHE=""
herdr_has_wait_output() {
  if [[ -z "$_HERDR_WAIT_OUTPUT_CACHE" ]]; then
    if herdr pane wait-output --help >/dev/null 2>&1; then
      _HERDR_WAIT_OUTPUT_CACHE=yes
    else
      _HERDR_WAIT_OUTPUT_CACHE=no
      printf 'stampede: herdr pane wait-output unavailable — falling back to poll waits (ADR 0017 D5)\n' >&2
    fi
  fi
  [[ "$_HERDR_WAIT_OUTPUT_CACHE" == yes ]]
}

# ── timeout(1) resolver (DOG-15) ───────────────────────────────────────────
# Every suite gate bounds its run with `timeout`, but macOS ships no
# /usr/bin/timeout: GNU coreutils is not part of the base system. A missing
# binary makes `timeout N sh -c "$TEST_CMD"` exit 127 — indistinguishable
# from "the suite failed" — so an unresolved gate silently fabricates a RED
# verdict it never measured. That is the one failure mode the gate exists to
# prevent, so resolve the binary explicitly and fail closed.
#
# Contract (mirrors resolve_python in lib/pyenv.sh):
#   - $TIMEOUT_BIN already set: honoured strictly. Runnable -> exported;
#     missing or not runnable -> hard error with a remedy. An explicit choice
#     is never silently overridden.
#   - unset: probe `timeout` then `gtimeout` (Homebrew coreutils installs the
#     g-prefixed name); the first runnable one wins and is exported.
#   - success is silent; failure prints a remedy to stderr and returns 1.
#
# Callers must treat a non-zero return as "this gate cannot run" and must not
# record a RED/failing verdict from it — the tree was never measured.

# Capability probe: behaviour, not name matching — it must actually bound a
# command right now.
_timeout_runnable() { # CANDIDATE
  "$1" 1 true >/dev/null 2>&1
}

# _gate_toolchain_pairs [PROFILE] — NUL-separated NAME=value records for the
# toolchain variables the profile approves (GATE-HERM-2). Nothing when PROFILE
# is empty or is not a file.
#
# TOOLCHAIN_VARS in the profile is a space-separated list of tokens. A bare
# NAME passes the value the profile assigns it, else the caller's; NAME=value
# passes the literal. A token is dropped when its name is PATH, HOME, TMPDIR,
# CI, REPO_DIR or STATE_DIR, or starts PROJECT_SLUG, SWARM_CONFIG_NAME,
# STAMPEDE_CONFIG or HERDR_: the gate owns those. So is a token whose name is
# not a shell identifier — that check is what keeps a stray token from
# becoming an `env` option.
#
# The profile is sourced in a child bash with -e and -u off: one that trips
# either cannot fail the gate, and nothing it sets reaches the caller.
_gate_toolchain_pairs() { # [PROFILE]
  local profile="${1:-}"
  [[ -n "$profile" && -f "$profile" ]] || return 0
  # shellcheck disable=SC2016  # the body is bash source; only "$1" is this shell's
  "$BASH" --noprofile --norc -c '
    profile="$1"
    set +e
    set +u
    set -f
    # shellcheck disable=SC1090
    source "$profile" >/dev/null 2>&1
    for token in ${TOOLCHAIN_VARS:-}; do
      name="${token%%=*}"
      [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
      case "$name" in
        PATH|HOME|TMPDIR|CI|REPO_DIR|STATE_DIR) continue ;;
        PROJECT_SLUG*|SWARM_CONFIG_NAME*|STAMPEDE_CONFIG*|HERDR_*) continue ;;
      esac
      case "$token" in
        *=*) printf "%s\0" "$token" ;;
        *) [[ -n "${!name:-}" ]] && printf "%s=%s\0" "$name" "${!name}" ;;
      esac
    done
  ' _ "$profile"
}

# gate_exec DIR TMPDIR SECONDS CMD [PROFILE] — run a suite gate hermetically
# and bounded (ARB-HERM-1, GATE-HERM-2).
#
# The suite sees an allowlist, not "the environment minus a list": PATH, HOME,
# CI=true and the TMPDIR passed, plus the toolchain variables the profile
# approves. `env -u` could only name what to remove, and every variable it did
# not name reached the suite; the ones it did name had pointed suites at the
# live swarm (REPO_DIR, STATE_DIR, HERDR_*: five false REDs on 2026-11-07).
#
# TMPDIR is the caller's own directory exactly as passed, so a worker gate and
# the integration gate never share one. PROFILE (optional) is the project's
# profile.env; a path that does not exist is no profile, and one line in the
# gate log says so.
#
# The bound comes from resolve_gate_timeout: timeout(1), gtimeout(1), or
# lib/gate_timeout.py where coreutils is absent. Callers resolve it first, so
# a missing bound is their fail-closed decision (DOG-15); a gate_exec with no
# bound refuses with 125 rather than run unbounded.
#
# Exit: the suite's own, or 124 expired, 125 no runner or runner failed, 126
# or 127 cannot execute or not found, 128+N died by signal. 127 when DIR is
# missing. The suite runs under `sh`, not bash: the arbiter's exit-code
# reasons, dash's exit 2 for a missing script among them, are defined
# against `sh`.
gate_exec() { # DIR TMPDIR SECONDS CMD [PROFILE]
  local dir="$1" tmp="$2" secs="$3" cmd="$4" profile="${5:-}"
  # A relative PROFILE is the caller's, not DIR's: the gate runs in DIR.
  [[ -n "$profile" && "$profile" != /* ]] && profile="${PWD%/}/${profile}"
  (
    cd "$dir" || exit 127
    case "${GATE_TIMEOUT_KIND:-}" in
      bin)    [[ -x "${GATE_TIMEOUT_BIN:-}" ]] || resolve_gate_timeout || exit 125 ;;
      python) [[ -x "${PYTHON_BIN:-}" && -f "${GATE_TIMEOUT_PY:-}" ]] || resolve_gate_timeout || exit 125 ;;
      *)      resolve_gate_timeout || exit 125 ;;
    esac
    local args=("PATH=$PATH" "HOME=${HOME:-/tmp}" "CI=true" "TMPDIR=$tmp")
    local pair passed="" runner=() rc=0
    while IFS= read -r -d '' pair; do
      args+=("$pair")
      passed="${passed}${passed:+ }${pair%%=*}"
    done < <(_gate_toolchain_pairs "$profile")
    if [[ "$GATE_TIMEOUT_KIND" == bin ]]; then
      runner=("$GATE_TIMEOUT_BIN")
    else
      runner=("$PYTHON_BIN" "$GATE_TIMEOUT_PY")
    fi
    "${runner[@]}" "$secs" env -i "${args[@]}" sh -c "$cmd" || rc=$?
    # After the suite, never before it: the arbiter reads a gate log's first
    # line to recognise dash's "cannot open".
    if [[ -n "$profile" ]]; then
      if [[ -f "$profile" ]]; then
        printf 'gate: profile %s passed: %s\n' "$profile" "${passed:-nothing}" >&2
      else
        printf 'gate: profile %s not found — no toolchain variables passed\n' "$profile" >&2
      fi
    fi
    exit "$rc"
  )
}

resolve_timeout() {
  if [[ -n "${TIMEOUT_BIN:-}" ]]; then
    if _timeout_runnable "$TIMEOUT_BIN"; then
      export TIMEOUT_BIN
      return 0
    fi
    printf 'timeout: TIMEOUT_BIN=%s is not a runnable timeout(1)\n' "$TIMEOUT_BIN" >&2
    printf 'timeout: remedy: unset TIMEOUT_BIN, or point it at GNU timeout (brew install coreutils)\n' >&2
    return 1
  fi
  local cand
  for cand in timeout gtimeout; do
    if command -v "$cand" >/dev/null 2>&1 && _timeout_runnable "$cand"; then
      TIMEOUT_BIN=$(command -v "$cand")
      export TIMEOUT_BIN
      return 0
    fi
  done
  printf 'timeout: no runnable timeout(1) found (tried: timeout, gtimeout)\n' >&2
  printf 'timeout: macOS ships none, and an unbounded suite gate can wedge integration\n' >&2
  printf 'timeout: remedy: brew install coreutils, or export TIMEOUT_BIN=/path/to/timeout\n' >&2
  return 1
}

# ── gate bound resolver (GATE-HERM-2) ──────────────────────────────────────
# _gate_no_bound WHY REMEDY — the gate cannot run. Says why, names every way
# out, and returns 1. Callers record no verdict from it (DOG-15).
_gate_no_bound() { # WHY REMEDY
  printf 'timeout: no way to bound a suite gate on this host — %s\n' "$1" >&2
  printf 'timeout: remedy: brew install coreutils, or export TIMEOUT_BIN=/path/to/timeout, or %s\n' "$2" >&2
  return 1
}

# resolve_gate_timeout — the bound for a suite gate, on a host with or without
# coreutils. Only the four gate call sites use it, right before gate_exec.
#
# resolve_timeout above stays binary-only on purpose. headless_spawn,
# lib/providers.sh and preflight run "$TIMEOUT_BIN" themselves and need a real
# timeout(1), so a resolver that succeeded through Python would hand those
# three an unset or unusable TIMEOUT_BIN. This one never sets TIMEOUT_BIN.
#
# In order:
#   1. TIMEOUT_BIN is set: strict, exactly as resolve_timeout treats it. An
#      explicit choice is never overridden, not by the fallback either.
#   2. timeout, then gtimeout, through the same capability probe.
#   3. The interpreter resolve_python picks (lib/pyenv.sh, DOG-1), running
#      lib/gate_timeout.py. Both have to be there.
#   4. _gate_no_bound: a remedy naming all three, and return 1. Callers must
#      treat that as "this gate cannot run" and must not record a verdict
#      from it (DOG-15).
#
# Exports what gate_exec runs, so it holds from gate_spawn's background
# subshell: GATE_TIMEOUT_KIND (bin|python), then GATE_TIMEOUT_BIN, or
# GATE_TIMEOUT_PY with PYTHON_BIN. Success is silent; failure prints the
# remedy to stderr and returns 1.
resolve_gate_timeout() {
  GATE_TIMEOUT_KIND="" GATE_TIMEOUT_BIN="" GATE_TIMEOUT_PY=""
  local picked
  if [[ -n "${TIMEOUT_BIN:-}" ]]; then
    resolve_timeout || return 1
    GATE_TIMEOUT_KIND=bin
    GATE_TIMEOUT_BIN="$TIMEOUT_BIN"
  elif picked=$(resolve_timeout 2>/dev/null && printf '%s' "$TIMEOUT_BIN"); then
    # Probed in a subshell: a found binary is this gate's answer, not a
    # TIMEOUT_BIN for the rest of the process.
    GATE_TIMEOUT_KIND=bin
    GATE_TIMEOUT_BIN="$picked"
  else
    if ! declare -F resolve_python >/dev/null 2>&1; then
      # shellcheck source=lib/pyenv.sh
      # shellcheck disable=SC1091  # sibling resolver (DOG-1)
      source "$_COMMON_DIR/pyenv.sh" || _gate_no_bound \
        "no timeout(1) or gtimeout(1), and ${_COMMON_DIR}/pyenv.sh could not be loaded" \
        'restore lib/pyenv.sh' || return 1
    fi
    resolve_python || _gate_no_bound \
      'no timeout(1) or gtimeout(1), and no Python for lib/gate_timeout.py (remedy above)' \
      'export PYTHON_BIN=/path/to/python3.11+' || return 1
    # A runner that is not there would exit 2, and the arbiter reads a 2 as a
    # failing suite. That is a RED verdict on a tree nobody measured.
    [[ -f "$_COMMON_DIR/gate_timeout.py" ]] || _gate_no_bound \
      "no timeout(1) or gtimeout(1), and ${_COMMON_DIR}/gate_timeout.py is missing" \
      'restore lib/gate_timeout.py' || return 1
    GATE_TIMEOUT_KIND=python
    GATE_TIMEOUT_PY="$_COMMON_DIR/gate_timeout.py"
  fi
  export GATE_TIMEOUT_KIND GATE_TIMEOUT_BIN GATE_TIMEOUT_PY
  return 0
}

# ── verdict evidence (HASH-1) ───────────────────────────────────────────────
# Tamper-evident verdict rows: every new session-verdicts.jsonl record carries
# the supervising host and pid; rows produced by an actual gate run also carry
# a sha256 over that run's gate-log bytes, binding the claim to its evidence
# (OpenRig judgment-ledger format; mechanically re-executed evidence only).
evidence_host() { # short hostname, $HOSTNAME fallback
  local h=""
  h=$(hostname -s 2>/dev/null) || h=""
  [[ -n "$h" ]] || h="${HOSTNAME:-unknown}"
  printf '%s\n' "$h"
}

evidence_sha256() { # FILE → sha256 hex; rc 1 + empty when unreadable
  [[ -f "$1" && -r "$1" ]] || return 1
  shasum -a 256 "$1" 2>/dev/null | awk '{print $1}' && return 0
  sha256sum "$1" 2>/dev/null | awk '{print $1}' && return 0
  return 1
}

# Executed, not sourced: the gate from the command line, with the same
# argument positions as the function.
if [[ "${BASH_SOURCE[0]}" = "$0" ]]; then
  if [[ "${1:-}" != gate || $# -lt 5 ]]; then
    printf 'Usage: %s gate DIR TMPDIR SECONDS CMD [PROFILE]\n' "${0##*/}" >&2
    exit 1
  fi
  shift
  resolve_gate_timeout
  gate_exec "$@"
fi
