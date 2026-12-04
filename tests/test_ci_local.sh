#!/usr/bin/env bash
# tests/test_ci_local.sh — scripts/ci-local.sh suite (DOG-18)
# Hermetic: fixture tree + stubbed make/shellcheck (args logged, rc scripted)
# and a stubbed container runtime; the real repo's ci.yml is exercised
# read-only for pin parsing. Zero network, and real `make check` never runs —
# except in section 6, which is opt-in (STAMPEDE_TEST_GNU_SIM=1).
#
# shellcheck disable=SC2016  # assertion bodies are single-quoted eval strings
# shellcheck disable=SC2034  # harness vars (OUT/RC/ERR) are consumed inside those eval strings
set -euo pipefail

TEST_DIR=$(mktemp -d /tmp/test-cilocal-$$-XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
SCRIPT="$SCRIPT_DIR/scripts/ci-local.sh"
PASS=0
FAIL=0

cleanup() { rm -rf "$TEST_DIR"; }
trap cleanup EXIT

ok()  { printf '  ✓ [%s] %s\n' "$1" "$2"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ [%s] %s\n' "$1" "$2"; FAIL=$((FAIL + 1)); }
# check LABEL DESCRIPTION 'ASSERTION (eval)'
check() {
  local label="$1" desc="$2" body="$3"
  if eval "$body" >/dev/null 2>&1; then ok "$label" "$desc"; else bad "$label" "$desc"; fi
}

STATE="$TEST_DIR/state"; mkdir -p "$STATE"

# Stub make: logs its args, exits with $STATE/MAKE_RC (default 0).
BIN="$TEST_DIR/bin"; mkdir -p "$BIN"
printf '#!/bin/sh\nprintf '"'"'%%s\\n'"'"' "$*" >> "%s/MAKE_ARGS"\nrc=0\n[ -f "%s/MAKE_RC" ] && rc=$(cat "%s/MAKE_RC")\nexit "$rc"\n' \
  "$STATE" "$STATE" "$STATE" > "$BIN/make"
# Stub shellcheck: answers --version from $STATE/SC_VER (default 0.0.0).
printf '#!/bin/sh\n[ "$1" = --version ] || exit 9\nprintf '"'"'ShellCheck - shell script analysis tool\\nversion: %%s\\n'"'"' "$(cat "%s/SC_VER" 2>/dev/null || echo 0.0.0)"\nexit 0\n' \
  "$STATE" > "$BIN/shellcheck"
chmod +x "$BIN/make" "$BIN/shellcheck"

# Fixture tree: the script resolves ROOT from its own location, so a copied
# script + a fixture ci.yml exercise the real logic against a controlled pin.
FR="$TEST_DIR/fix"; mkdir -p "$FR/scripts" "$FR/.github/workflows"
cp "$SCRIPT" "$FR/scripts/ci-local.sh" && chmod +x "$FR/scripts/ci-local.sh"
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: "v9.9.9"\n' \
  > "$FR/.github/workflows/ci.yml"

FX="$FR/scripts/ci-local.sh"

# Run harness: OUT/ERR/RC reflect one invocation under the stub PATH.
run() { # SCRIPT_PATH [args...]
  OUT=$(PATH="$BIN:/usr/bin:/bin" "$1" "${@:2}" 2>"$STATE/err") && RC=0 || RC=$?
  ERR=$(cat "$STATE/err")
}

echo "── ci-local suite (scratch: $TEST_DIR)"

# ── 1. Parity reporting and gate delegation ────────────────────────────────
printf '9.9.9\n' > "$STATE/SC_VER"
run "$FX"
check 1a  "match: exits 0 with parity line" \
  '[[ $RC -eq 0 ]] && grep -q "shellcheck parity: local 9.9.9 == CI pin v9.9.9" <<<"$OUT"'
check 1b  "delegates to make -C <root> check, nothing else" \
  '[[ $(tail -n1 "$STATE/MAKE_ARGS") == "-C '"$FR"' check" ]]'
printf '0.8.0\n' > "$STATE/SC_VER"
run "$FX"
check 1c  "mismatch: default warns, still exits with make rc 0" \
  '[[ $RC -eq 0 ]] && grep -q "local shellcheck 0.8.0 != CI pin v9.9.9" <<<"$ERR"'
check 1d  "mismatch warning names the authoritative gate" \
  'grep -q "authoritative" <<<"$ERR"'
run "$FX" --strict
check 1e  "mismatch: --strict fails after a green gate" \
  '[[ $RC -eq 1 ]] && grep -q -- "--strict" <<<"$ERR"'
printf '7\n' > "$STATE/MAKE_RC"
run "$FX"
check 1f  "gate failure propagates make rc verbatim (default)" '[[ $RC -eq 7 ]]'
run "$FX" --strict
check 1g  "gate failure propagates make rc verbatim (--strict, beats parity)" \
  '[[ $RC -eq 7 ]]'
rm -f "$STATE/MAKE_RC"

# ── 2. Degrade cases ───────────────────────────────────────────────────────
# Hermetic absence (CI-FIX-1): PATH is ONLY a scratch bin dir — the stub make
# plus symlinks to the externals ci-local.sh resolves. No system dir is
# whitelisted, so the real shellcheck is unreachable wherever the host
# installed it (/usr/bin on ubuntu runners, Homebrew on macOS).
BIN_NOSC="$TEST_DIR/bin-nosc"; mkdir -p "$BIN_NOSC"
cp "$BIN/make" "$BIN_NOSC/make"
for tool in bash git sed awk head cat dirname; do
  ln -s "$(command -v "$tool")" "$BIN_NOSC/$tool"
done
OUT=$(PATH="$BIN_NOSC" "$FX" 2>"$STATE/err") && RC=0 || RC=$?
ERR=$(cat "$STATE/err")
check 2a  "shellcheck absent: warns, exits 0 after green gate" \
  '[[ $RC -eq 0 ]] && grep -q "shellcheck not on PATH" <<<"$ERR"'
OUT=$(PATH="$BIN_NOSC" "$FX" --strict 2>"$STATE/err") && RC=0 || RC=$?
check 2b  "shellcheck absent: --strict fails" '[[ $RC -eq 1 ]]'
printf 'name: CI\njobs:\n  check:\n    steps:\n      - run: make check\n' \
  > "$FR/.github/workflows/ci.yml"
run "$FX"
check 2c  "no SC_VERSION pin: warns, exits 0" \
  '[[ $RC -eq 0 ]] && grep -q "no SC_VERSION pin" <<<"$ERR"'
run "$FX" --strict
check 2d  "no SC_VERSION pin: --strict fails (parity unverifiable)" \
  '[[ $RC -eq 1 ]]'
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: 9.9.9\n' \
  > "$FR/.github/workflows/ci.yml"
printf '9.9.9\n' > "$STATE/SC_VER"
run "$FX"
check 2e  "pin without leading v still normalizes to a match" \
  '[[ $RC -eq 0 ]] && grep -q "local 9.9.9 == CI pin 9.9.9" <<<"$OUT"'

# ── 3. Argument handling ───────────────────────────────────────────────────
run "$FX" --help
check 3a  "--help exits 0, mentions make check and --strict" \
  '[[ $RC -eq 0 ]] && grep -q "make check" <<<"$OUT" && grep -q -- "--strict" <<<"$OUT"'
run "$FX" --bogus
check 3b  "unknown flag rejected non-zero" '[[ $RC -ne 0 ]]'
run "$FX" --strict --extra
check 3c  "too many args rejected" '[[ $RC -ne 0 ]]'

# ── 5. --gnu-sim ladder (CI-PARITY-1) ───────────────────────────────────────
# Runtime stubs, one per runtime. `info` rc is scripted per runtime (default
# 1 = daemon absent, so absence is hermetic even on hosts with a live docker
# in /usr/bin); `image inspect` rc is $STATE/IMAGE_INSPECT_RC (default 1 = no
# such image yet); `build` logs its argv to GNU_BUILD_ARGS and the Dockerfile
# on its stdin to GNU_BUILD_STDIN, rc $STATE/GNU_BUILD_RC; `run` logs its argv
# to GNU_ARGS (one space-joined line) and GNU_ARGV (NUL-separated), rc
# $STATE/GNU_RC. The local make/shellcheck stubs are reused from $BIN.
# When $STATE/GNU_RUN_WRAPPER names a directory, `run` answers from no script:
# it executes the `sh -c SCRIPT IMAGE ARGS...` tail of its argv with PATH set
# to that directory, so the toolchain check the script passes really runs,
# against a real sh, with whatever tools that directory holds.
BIN_RT="$TEST_DIR/bin-rt"; mkdir -p "$BIN_RT"
cp "$BIN/make" "$BIN_RT/make"
cp "$BIN/shellcheck" "$BIN_RT/shellcheck"
for rt in docker podman; do
  # The stub answers `info` from $STATE/<RUNTIME>_INFO_RC, the name the
  # sections below write. Case matters: a name differing only in case is
  # still found on macOS, whose filesystem ignores case, and never on Linux.
  up=$(printf '%s' "$rt" | tr '[:lower:]' '[:upper:]')
  sed "s/@RT@/$up/g; s|@STATE@|$STATE|g" > "$BIN_RT/$rt" <<'STUB'
#!/bin/sh
if [ "$1" = info ]; then
  [ -f "@STATE@/@RT@_INFO_RC" ] && exit "$(cat "@STATE@/@RT@_INFO_RC")"
  exit 1
fi
case "$1" in
  run)
    printf '%s\n' "$*" >> "@STATE@/GNU_ARGS"
    printf '%s\0' "$@" >> "@STATE@/GNU_ARGV"
    if [ -f "@STATE@/GNU_RUN_WRAPPER" ]; then
      shift 7
      shift
      PATH="$(cat "@STATE@/GNU_RUN_WRAPPER")" exec /bin/sh "$@"
    fi
    [ -f "@STATE@/GNU_RC" ] && exit "$(cat "@STATE@/GNU_RC")"
    exit 0 ;;
  build)
    printf '%s\n' "$*" >> "@STATE@/GNU_BUILD_ARGS"
    cat > "@STATE@/GNU_BUILD_STDIN"
    [ -f "@STATE@/GNU_BUILD_RC" ] && exit "$(cat "@STATE@/GNU_BUILD_RC")"
    exit 0 ;;
  image)
    printf '%s\n' "$*" >> "@STATE@/GNU_IMAGE_ARGS"
    [ -f "@STATE@/IMAGE_INSPECT_RC" ] && exit "$(cat "@STATE@/IMAGE_INSPECT_RC")"
    exit 1 ;;
esac
exit 0
STUB
  chmod +x "$BIN_RT/$rt"
done
gnu_reset() {
  : > "$STATE/GNU_ARGS"; : > "$STATE/GNU_ARGV"; : > "$STATE/GNU_BUILD_ARGS"; : > "$STATE/GNU_IMAGE_ARGS"
  : > "$STATE/MAKE_ARGS"
  rm -f "$STATE/GNU_BUILD_STDIN" "$STATE/GNU_RC" "$STATE/GNU_BUILD_RC" "$STATE/MAKE_RC" \
    "$STATE/DOCKER_INFO_RC" "$STATE/PODMAN_INFO_RC" "$STATE/IMAGE_INSPECT_RC" "$STATE/GNU_RUN_WRAPPER"
}
# One run under the stub runtime: OUT/RC/ERR as `run` gives them.
gnu() { # [arguments to the script]
  OUT=$(PATH="$BIN_RT:/usr/bin:/bin" "$FX" "$@" 2>"$STATE/err") && RC=0 || RC=$?
  ERR=$(cat "$STATE/err")
}
# Argument N of the recorded `run`, or nothing.
gnu_arg() { # N
  local n="$1" i=0 x
  while IFS= read -r -d '' x; do
    i=$((i + 1))
    if (( i == n )); then printf '%s\n' "$x"; return 0; fi
  done < "$STATE/GNU_ARGV"
  return 1
}
# The recorded `run` argv on one line, without argument 10: the toolchain
# check, which has newlines and is read by gnu_wrapper.
gnu_run_argv() {
  local i=0 x
  while IFS= read -r -d '' x; do
    i=$((i + 1))
    if (( i != 10 )); then printf '%s ' "$x"; fi
  done < "$STATE/GNU_ARGV"
}
gnu_wrapper() { gnu_arg 10; }

# 5a runtime present: the image is built on first use and the gate runs in it;
#    the local make never runs
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
gnu --gnu-sim
TAG=$(sed -nE 's/^ci-local: GNU-sim: gate runs under docker \(stampede-gnu-sim:([0-9a-f]{12})\).*/\1/p' <<<"$OUT")
check 5a  "gnu-sim: docker present → gate runs in the built image, exits 0" \
  '[[ $RC -eq 0 ]] && [[ -n "$TAG" ]]'
check 5b  "gnu-sim: the gate invocation: repo root mounted at /work, workdir /work, the built image, then make check" \
  '[[ $(gnu_run_argv) == "run --rm -v '"$FR"':/work -w /work stampede-gnu-sim:$TAG sh -c stampede-gnu-sim:$TAG make check " ]]'
check 5c  "gnu-sim: local make check skipped when the runtime is present" \
  '[[ ! -s "$STATE/MAKE_ARGS" ]]'
# 5d container failure propagates verbatim
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"; printf '7\n' > "$STATE/GNU_RC"
gnu --gnu-sim
check 5d  "gnu-sim: container gate failure propagates verbatim (rc 7)" '[[ $RC -eq 7 ]]'
# 5e image override via env: used as it is
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
OUT=$(CI_GNU_SIM_IMAGE=debian:stable PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim 2>/dev/null) && RC=0 || RC=$?
check 5e  "gnu-sim: CI_GNU_SIM_IMAGE overrides the built image" \
  'grep -q "debian:stable" "$STATE/GNU_ARGS"'
# 5f runtime absent: explicit parity-unproven warning, local gate authoritative
gnu_reset
OUT=$(PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim 2>"$STATE/err") && RC=0 || RC=$?
ERR=$(cat "$STATE/err")
check 5f  "gnu-sim: no runtime → warn unproven, local gate green, exit 0" \
  '[[ $RC -eq 0 ]] && grep -q "GNU parity unproven — no container runtime found (tried: docker, podman)" <<<"$ERR"'
check 5g  "gnu-sim: degraded mode runs the LOCAL make check" \
  '[[ $(tail -n1 "$STATE/MAKE_ARGS") == "-C '"$FR"' check" ]]'
# 5h runtime absent + strict: parity unproven fails after a green local gate
gnu_reset
OUT=$(PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim --strict 2>"$STATE/err") && RC=0 || RC=$?
ERR=$(cat "$STATE/err")
check 5h  "gnu-sim: no runtime + --strict → exit 1, unproven named" \
  '[[ $RC -eq 1 ]] && grep -q -- "--strict: GNU parity unproven" <<<"$ERR"'
# 5i podman fallback when docker's daemon is absent
gnu_reset; printf '0\n' > "$STATE/PODMAN_INFO_RC"
OUT=$(PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim 2>/dev/null) && RC=0 || RC=$?
check 5i  "gnu-sim: podman probed after docker; runs under podman" \
  '[[ $RC -eq 0 ]] && grep -q "gate runs under podman" <<<"$OUT"'
# 5j strict + runtime present + pin parity ok → exit 0 (GNU proven by the run)
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
OUT=$(PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim --strict 2>"$STATE/err") && RC=0 || RC=$?
check 5j  "gnu-sim: runtime present + strict + pin ok → exit 0" '[[ $RC -eq 0 ]]'
# 5k flag surfaces in help
run "$FX" --help
check 5k  "--help documents --gnu-sim" 'grep -q -- "--gnu-sim" <<<"$OUT"'

# ── 5l–5x: the image, and the toolchain check in front of make ─────────────
# A default --gnu-sim run used to start `make check` in a stock ubuntu:24.04,
# which has none of the gate's tools, and end in the runtime's own
# `exec: "make": executable file not found in $PATH` (audit D25).
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
gnu --gnu-sim
check 5l  "gnu-sim: the image is built before the gate runs, from a Dockerfile on stdin, once" \
  '[[ $(cat "$STATE/GNU_BUILD_ARGS") == "build -t stampede-gnu-sim:$TAG -" ]]'
check 5m  "gnu-sim: the Dockerfile starts from ubuntu:24.04 and installs make, git, jq and python3" \
  'grep -q "^FROM ubuntu:24.04" "$STATE/GNU_BUILD_STDIN" && [[ $(grep "apt-get install" "$STATE/GNU_BUILD_STDIN") == *make*git*jq*python3* ]]'
# the fixture pin here is 9.9.9 (no leading v): a release tag has one
check 5n  "gnu-sim: the Dockerfile installs the CI pin from the release and fails the build unless it took" \
  '[[ $(grep -c "releases/download/v9.9.9/shellcheck-v9.9.9" "$STATE/GNU_BUILD_STDIN") -eq 1 ]] && grep -q "shellcheck --version" "$STATE/GNU_BUILD_STDIN" && grep -q = "\"v9.9.9\"" "$STATE/GNU_BUILD_STDIN"'
check 5o  "gnu-sim: the toolchain check names the five tools the gate needs, then execs make check" \
  '[[ $(gnu_wrapper) == *"for tool in make shellcheck git python3 jq"* && $(gnu_wrapper) == *'"'"'exec "$@"'"'"'* ]]'
# 5p an image already built is reused: nothing is built, the same tag runs
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"; printf '0\n' > "$STATE/IMAGE_INSPECT_RC"
gnu --gnu-sim
check 5p  "gnu-sim: an image already built is reused — nothing is built, the same tag runs" \
  '[[ $RC -eq 0 && ! -s "$STATE/GNU_BUILD_ARGS" && ! -e "$STATE/GNU_BUILD_STDIN" && $(gnu_arg 7) == "stampede-gnu-sim:$TAG" ]]'
# 5q the tag is a digest of the Dockerfile: a new pin builds a new image
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: 8.8.8\n' \
  > "$FR/.github/workflows/ci.yml"
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
gnu --gnu-sim
check 5q  "gnu-sim: the tag is a digest of the Dockerfile — a new pin builds a new image" \
  '[[ $RC -eq 0 && $(gnu_arg 7) == stampede-gnu-sim:* && $(gnu_arg 7) != "stampede-gnu-sim:$TAG" && -s "$STATE/GNU_BUILD_ARGS" ]]'
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: 9.9.9\n' \
  > "$FR/.github/workflows/ci.yml"
# 5r a failed build: the gate did not run, and nothing local stands in for it
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"; printf '1\n' > "$STATE/GNU_BUILD_RC"
gnu --gnu-sim
check 5r  "gnu-sim: a failed image build exits 1, says the gate did not run, and runs nothing" \
  '[[ $RC -eq 1 ]] && grep -q "could not build stampede-gnu-sim:" <<<"$ERR" && grep -q "the gate did not run" <<<"$ERR" && [[ ! -s "$STATE/GNU_ARGS" && ! -s "$STATE/MAKE_ARGS" ]]'
# 5s no pin: there is no shellcheck version to put in the image
printf 'name: CI\njobs:\n  check:\n    steps:\n      - run: make check\n' \
  > "$FR/.github/workflows/ci.yml"
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
gnu --gnu-sim
check 5s  "gnu-sim: no SC_VERSION pin → exit 1, CI_GNU_SIM_IMAGE named as the way out, nothing runs" \
  '[[ $RC -eq 1 ]] && grep -q "no SC_VERSION pin" <<<"$ERR" && grep -q "CI_GNU_SIM_IMAGE" <<<"$ERR" && [[ ! -s "$STATE/GNU_BUILD_ARGS" && ! -s "$STATE/GNU_ARGS" && ! -s "$STATE/MAKE_ARGS" ]]'
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: 9.9.9\n' \
  > "$FR/.github/workflows/ci.yml"
# and a pin that is not a version tag is not an image to build either
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: "0.11.0/x"\n' \
  > "$FR/.github/workflows/ci.yml"
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
gnu --gnu-sim
check 5y  "gnu-sim: a pin that is not a version tag → exit 1, says so, nothing runs" \
  '[[ $RC -eq 1 ]] && grep -q "SC_VERSION 0.11.0/x is not a version tag" <<<"$ERR" && [[ ! -s "$STATE/GNU_BUILD_ARGS" && ! -s "$STATE/GNU_ARGS" ]]'
printf 'name: CI\njobs:\n  check:\n    steps:\n      - env:\n          SC_VERSION: 9.9.9\n' \
  > "$FR/.github/workflows/ci.yml"
# 5t a caller's image is used as it is
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
OUT=$(CI_GNU_SIM_IMAGE=debian:stable PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim 2>/dev/null) && RC=0 || RC=$?
check 5t  "gnu-sim: CI_GNU_SIM_IMAGE is used as it is — nothing inspected or built, the check in front of make check" \
  '[[ $RC -eq 0 && ! -s "$STATE/GNU_BUILD_ARGS" && ! -s "$STATE/GNU_IMAGE_ARGS" && $(gnu_run_argv) == "run --rm -v '"$FR"':/work -w /work debian:stable sh -c debian:stable make check " ]]'
# 5u/5v the toolchain check really runs, against a real sh. A bare image —
#     the stock ubuntu:24.04, which has none of the five — is refused before
#     make; with all five present it execs the gate.
TOOLS="$TEST_DIR/wrapper-tools"; mkdir -p "$TOOLS" "$STATE/no-tools"
cp "$BIN/make" "$TOOLS/make"
for tool in shellcheck git python3 jq; do
  printf '#!/bin/sh\necho stub-%s\n' "$tool" > "$TOOLS/$tool"
done
chmod +x "$TOOLS"/*
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"; printf '%s\n' "$STATE/no-tools" > "$STATE/GNU_RUN_WRAPPER"
OUT=$(CI_GNU_SIM_IMAGE=ubuntu:24.04 PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim 2>"$STATE/err") && RC=0 || RC=$?
ERR=$(cat "$STATE/err")
check 5u  "gnu-sim: a bare image is refused before the gate — rc 127, image and missing tool named, remedy given, make never starts" \
  '[[ $RC -eq 127 ]] && grep -q "GNU-sim: image ubuntu:24.04 has no make — the gate did not run" <<<"$ERR" && grep -q "GNU-sim: remedy: unset CI_GNU_SIM_IMAGE" <<<"$ERR" && [[ ! -s "$STATE/MAKE_ARGS" ]]'
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"; printf '%s\n' "$TOOLS" > "$STATE/GNU_RUN_WRAPPER"
OUT=$(CI_GNU_SIM_IMAGE=ubuntu:24.04 PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim 2>"$STATE/err") && RC=0 || RC=$?
check 5v  "gnu-sim: with the five tools present, the check execs make check in the image" \
  '[[ $RC -eq 0 && $(cat "$STATE/MAKE_ARGS") == "check" ]]'
# 5w/5x whose shellcheck speaks for parity: the pin built into the image, or
#     the host's
printf '0.8.0\n' > "$STATE/SC_VER"
gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
gnu --gnu-sim --strict
check 5w  "gnu-sim: built image → parity is the pin by construction; --strict passes on a host whose shellcheck differs" \
  '[[ $RC -eq 0 ]] && grep -q "shellcheck parity: the gate runs with the CI pin 9.9.9" <<<"$OUT" && ! grep -q "!= CI pin" <<<"$ERR"'
OUT=$(CI_GNU_SIM_IMAGE=debian:stable PATH="$BIN_RT:/usr/bin:/bin" "$FX" --gnu-sim --strict 2>"$STATE/err") && RC=0 || RC=$?
ERR=$(cat "$STATE/err")
check 5x  "gnu-sim: a caller's image → the host's shellcheck still speaks for parity; --strict fails on a mismatch" \
  '[[ $RC -eq 1 ]] && grep -q -- "--strict: shellcheck pin mismatch" <<<"$ERR"'
printf '9.9.9\n' > "$STATE/SC_VER"
# ── 4. Real-repo integration (read-only) ───────────────────────────────────
REAL_PIN=$(sed -nE 's/^[[:space:]]*SC_VERSION:[[:space:]]*"?([^"[:space:]]+)"?/\1/p' \
  "$SCRIPT_DIR/.github/workflows/ci.yml" | head -n1)
PIN_BARE=${REAL_PIN#[vV]}
printf '%s\n' "$PIN_BARE" > "$STATE/SC_VER"
run "$SCRIPT"
check 4a  "real ci.yml pin parses and matches a pinned local shellcheck" \
  '[[ $RC -eq 0 ]] && grep -q "shellcheck parity: local $PIN_BARE == CI pin $REAL_PIN" <<<"$OUT"'
check 4b  "real run delegates to the real repo root" \
  '[[ $(tail -n1 "$STATE/MAKE_ARGS") == "-C '"$SCRIPT_DIR"' check" ]]'

# ── 6. Real runtime (opt-in: STAMPEDE_TEST_GNU_SIM=1) ──────────────────────
# 5a–5x prove what the script hands a runtime, against a stub. They cannot
# prove that what it hands works, and that gap is how a default --gnu-sim run
# shipped unable to start (audit D25). With a live runtime and this variable
# set, the Dockerfile and the toolchain check that the stub captured from the
# real script go to the real runtime: the image builds (the first time, that
# downloads) and the check passes inside it. Off by default, so make check
# stays network-free and needs no runtime (CI-PARITY-1 criterion 3).
echo "── real runtime (opt-in)"
if [[ "${STAMPEDE_TEST_GNU_SIM:-}" != 1 ]]; then
  printf '  ─ [6] skipped: opt-in, STAMPEDE_TEST_GNU_SIM=1\n'
else
  REAL_RT=""
  for cand in docker podman; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" info >/dev/null 2>&1; then
      REAL_RT="$cand"
      break
    fi
  done
  if [[ -z "$REAL_RT" ]]; then
    bad 6a "real runtime: STAMPEDE_TEST_GNU_SIM=1 but no live docker or podman"
  else
    # What the real script hands a runtime: the real repo, the real pin.
    gnu_reset; printf '0\n' > "$STATE/DOCKER_INFO_RC"
    OUT=$(PATH="$BIN_RT:/usr/bin:/bin" "$SCRIPT" --gnu-sim 2>/dev/null) && true
    REAL_TAG=$(gnu_arg 7); REAL_WRAPPER=$(gnu_wrapper)
    if "$REAL_RT" image inspect "$REAL_TAG" >/dev/null 2>&1; then
      ok 6b "real runtime: image $REAL_TAG is there, built from this Dockerfile"
    elif "$REAL_RT" build -t "$REAL_TAG" - < "$STATE/GNU_BUILD_STDIN" >"$STATE/real-build.log" 2>&1; then
      ok 6b "real runtime: the script's Dockerfile builds under $REAL_RT (it downloaded: first use)"
    else
      bad 6b "real runtime: the script's Dockerfile did not build under $REAL_RT"
      tail -n 8 "$STATE/real-build.log" | sed 's/^/        /'
    fi
    ROUT=$("$REAL_RT" run --rm "$REAL_TAG" sh -c "$REAL_WRAPPER" "$REAL_TAG" make --version 2>&1) && RRC=0 || RRC=$?
    check 6c "real runtime: the toolchain check passes in the image and execs the gate's command" \
      '[[ $RRC -eq 0 ]] && grep -q "^GNU Make" <<<"$ROUT"'
    ROUT=$("$REAL_RT" run --rm "$REAL_TAG" shellcheck --version 2>/dev/null | sed -n 2p || true)
    check 6d "real runtime: the image's shellcheck is the CI pin ($PIN_BARE)" \
      '[[ $ROUT == "version: $PIN_BARE" ]]'
  fi
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
