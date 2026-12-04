#!/usr/bin/env bash
#
# scripts/ci-local.sh — local CI-parity wrapper (DOG-18)
#
# `make check` is the repo's one aggregate gate and stays authoritative: this
# script runs it verbatim (same target, exit code propagated unmodified) and
# adds the one parity signal make check cannot see on its own: does the
# local linter match the shellcheck version CI pins (SC_VERSION in
# .github/workflows/ci.yml). That pin exists because the 0-warning lint bar is
# version-dependent (DOG-14: apt's build flagged warnings 0.11.0 does not), so
# a version skew is exactly the way local and CI can silently disagree while
# `make check` keeps passing.
#
# Modes:
#   default    mismatch is a WARNING; exit code is make check's own.
#   --strict   after a GREEN gate, exit 1 if parity could not be established
#              (mismatch, shellcheck missing, no pin, or --gnu-sim unproven).
#              A failing gate always propagates its own exit code first —
#              strict never masks or alters the gate's verdict.
#   --gnu-sim  run the gate under a GNU userland instead of this machine's
#              (CI-PARITY-1): with a container runtime present (docker, then
#              podman — probed daemon-alive) `make check` runs inside an image
#              and that exit code is the gate's. The image is built on first
#              use and reused after that: ubuntu:24.04 with what CI's ubuntu
#              leg gives the gate, the pinned shellcheck among it, so only the
#              first build needs the network. CI_GNU_SIM_IMAGE names a ready
#              image instead; it is used as it is, and the host's parity line
#              stands for it. A toolchain check runs ahead of `make check` in
#              either image. Without a runtime the LOCAL gate runs with an
#              explicit "GNU parity unproven" warning (exit = local gate rc;
#              --strict fails after a green local gate). If the image cannot
#              be built, exit 1: the gate did not run, and no local run stands
#              in for it. Composable with --strict.
#
# This is deliberately NOT a second gate: it cannot disagree with
# `make check` about pass/fail; it only annotates the pin-parity signal —
# and in --gnu-sim mode it runs the SAME gate under the other flavor, which
# is exactly where macOS-green/ubuntu-red divergences (BSD sed, PATH
# allowlists) surface before a promote.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CI_YML="$ROOT/.github/workflows/ci.yml"

usage() {
  cat <<EOF
Usage: scripts/ci-local.sh [--strict] [--gnu-sim]

Runs \`make check\` (exit code authoritative, unmodified) and reports whether the
local shellcheck matches the CI pin (SC_VERSION in .github/workflows/ci.yml).

  default    pin mismatch is a warning; exit code is make check's own
  --strict   additionally exit 1 after a green gate when parity could not be
             established (mismatch, shellcheck missing, no pin, gnu-sim unproven)
  --gnu-sim  run make check under GNU userland via a container runtime
             (docker, then podman). The image is built on first use from
             ubuntu:24.04, with the gate's toolchain and the pinned shellcheck;
             CI_GNU_SIM_IMAGE=<ready image> uses that one as it is instead.
             With no runtime, warn "GNU parity unproven" and gate locally.
EOF
}

STRICT=0
GNUSIM=0
for arg in "$@"; do
  case "$arg" in
    --strict)      STRICT=1 ;;
    --gnu-sim)     GNUSIM=1 ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage >&2
                   printf 'ci-local: unknown argument: %s\n' "$arg" >&2
                   exit 1 ;;
  esac
done
[[ $# -le 2 ]] || { usage >&2; exit 1; }

# CI pin: first SC_VERSION: assignment in the workflow, quotes optional.
PIN=$(sed -nE 's/^[[:space:]]*SC_VERSION:[[:space:]]*"?([^"[:space:]]+)"?/\1/p' \
       "$CI_YML" 2>/dev/null | head -n1)
# The same version as a shellcheck release tag, which carries the leading v.
sc_release="v${PIN#[vV]}"

# The host's shellcheck against the pin. It is reported below, once it is
# known which shellcheck lints: the host's, or the pin built into the
# GNU-sim image.
parity=unknown   # ok | mismatch | no-shellcheck | no-pin
LOCAL_VER=""
if [[ -z "$PIN" ]]; then
  printf 'ci-local: warning: no SC_VERSION pin found in .github/workflows/ci.yml — skipping parity check\n' >&2
  parity=no-pin
elif ! command -v shellcheck >/dev/null 2>&1; then
  printf 'ci-local: warning: shellcheck not on PATH — cannot check CI pin parity (make check lint will fail on its own if this matters)\n' >&2
  parity=no-shellcheck
else
  LOCAL_VER=$(shellcheck --version | awk '/^version:/{print $2; exit}')
  if [[ -n "$LOCAL_VER" && "$LOCAL_VER" == "${PIN#[vV]}" ]]; then
    parity=ok
  else
    parity=mismatch
  fi
fi

# The host's parity, for a gate that lints on this machine.
host_parity_says() {
  case "$parity" in
    ok)
      printf 'ci-local: shellcheck parity: local %s == CI pin %s\n' "$LOCAL_VER" "$PIN"
      ;;
    mismatch)
      printf 'ci-local: warning: local shellcheck %s != CI pin %s — the 0-warning lint bar is version-dependent (DOG-14); install the pinned version for parity. The gate verdict below is make check own and stays authoritative.\n' \
        "${LOCAL_VER:-unknown}" "$PIN" >&2
      ;;
  esac
}

# ── --gnu-sim: the image, and the gate as the container runs it ────────────

# The gate as the container runs it. `sh -c SCRIPT IMAGE make check` gives the
# script the image as $0 and the gate as "$@": it checks the toolchain first,
# then execs the gate. A stock ubuntu:24.04 has none of the five, and the
# runtime's own report of that — `exec: "make": executable file not found in
# $PATH` — names one tool and no way out.
# shellcheck disable=SC2016  # the container's sh expands this, not this shell
GNU_SIM_GATE='
for tool in make shellcheck git python3 jq; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf "ci-local: GNU-sim: image %s has no %s — the gate did not run\n" "$0" "$tool" >&2
    printf "ci-local: GNU-sim: remedy: unset CI_GNU_SIM_IMAGE to use the image this script builds, or name one that carries make, shellcheck, git, python3 and jq\n" >&2
    exit 127
  }
done
exec "$@"
'

# gnu_sim_dockerfile — the GNU-sim image's Dockerfile, on stdout: ubuntu:24.04
# plus what CI's ubuntu leg gives `make check` (.github/workflows/ci.yml). The
# stock image has none of it: no make, shellcheck, git, python3 or jq.
gnu_sim_dockerfile() {
  # read, not $(cat <<…): bash 3.2 parses a here-document inside a command
  # substitution as shell, and stops at the first `)` in the Dockerfile.
  local text
  read -r -d '' text <<'DOCKERFILE' || true
FROM ubuntu:24.04
ENV LANG=C.UTF-8

# jq is the one package CI's runner lacks; the rest are what this image lacks
# and `make check` needs. curl and xz are here to fetch shellcheck.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils make git jq python3 \
 && rm -rf /var/lib/apt/lists/*

# The pinned shellcheck (DOG-14), from the release as CI installs it — never
# the distro's build, which flags warnings the pin does not. The last line
# fails the build rather than ship another version under this tag.
RUN arch="$(uname -m)" \
 && case "$arch" in \
      x86_64) asset=linux.x86_64 ;; \
      aarch64 | arm64) asset=linux.aarch64 ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac \
 && url="https://github.com/koalaman/shellcheck/releases/download/@RELEASE@/shellcheck-@RELEASE@.${asset}.tar.xz" \
 && curl -fsSL "$url" -o /tmp/shellcheck.tar.xz \
 && tar -xJf /tmp/shellcheck.tar.xz -C /tmp \
 && install "/tmp/shellcheck-@RELEASE@/shellcheck" /usr/local/bin/shellcheck \
 && rm -rf /tmp/shellcheck.tar.xz "/tmp/shellcheck-@RELEASE@" \
 && [ "$(shellcheck --version | awk '/^version:/{print "v"$2}')" = "@RELEASE@" ]

# The suites commit, and a container has no git identity. /work is the bind
# mount of the caller's checkout: on a Linux host it is owned by another uid,
# which git refuses to trust unless told to.
RUN git config --system user.name stampede-gnu-sim \
 && git config --system user.email gnu-sim@stampede.invalid \
 && git config --system --add safe.directory /work
DOCKERFILE
  # One trailing newline whatever read kept, so the digest does not depend on
  # the bash that read it.
  printf '%s\n' "${text//@RELEASE@/$sc_release}"
}

# gnu_sim_digest — the first 12 hex of sha256 over stdin: shasum (macOS), or
# sha256sum where there is no shasum.
gnu_sim_digest() {
  local sum
  sum=$(shasum -a 256 2>/dev/null) || sum=$(sha256sum 2>/dev/null) || return 1
  printf '%s' "${sum%% *}" | cut -c1-12
}

# gnu_sim_image RUNTIME — the image the gate runs in when CI_GNU_SIM_IMAGE is
# unset, built here on first use (CI-PARITY-1, audit D25). The tag is a digest
# of the Dockerfile, so an edit to the tools or the pin builds a new image and
# an untouched one reuses what is there: the second run on a machine needs no
# network. Prints the tag. Returns 1, after saying why, when there is no pin
# to install or the build fails: the gate has not run, and nothing local
# stands in for it.
gnu_sim_image() { # RUNTIME
  local rt="$1" dockerfile digest tag
  if [[ -z "$PIN" ]]; then
    printf 'ci-local: GNU-sim: no SC_VERSION pin in .github/workflows/ci.yml — there is no shellcheck version to put in the image, so the gate did not run. Set CI_GNU_SIM_IMAGE to an image that has one.\n' >&2
    return 1
  fi
  # The release goes into a URL and a shellcheck version check, so it can be
  # nothing but a version tag. Anything else is a malformed pin, not an image
  # to build.
  if [[ ! "$sc_release" =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
    printf 'ci-local: GNU-sim: SC_VERSION %s is not a version tag like v0.11.0 — the gate did not run\n' "$PIN" >&2
    return 1
  fi
  dockerfile=$(gnu_sim_dockerfile)
  digest=$(printf '%s\n' "$dockerfile" | gnu_sim_digest) || {
    printf 'ci-local: GNU-sim: neither shasum nor sha256sum is on PATH, so the image cannot be named — the gate did not run\n' >&2
    return 1
  }
  tag="stampede-gnu-sim:$digest"
  if "$rt" image inspect "$tag" >/dev/null 2>&1; then
    printf '%s\n' "$tag"
    return 0
  fi
  printf 'ci-local: GNU-sim: building %s: ubuntu:24.04 with make, git, jq, python3 and shellcheck %s. This first build downloads; later runs reuse the image.\n' \
    "$tag" "$PIN" >&2
  if ! printf '%s\n' "$dockerfile" | "$rt" build -t "$tag" - >&2; then
    printf 'ci-local: GNU-sim: could not build %s — the gate did not run\n' "$tag" >&2
    return 1
  fi
  printf '%s\n' "$tag"
}

# ── the gate ───────────────────────────────────────────────────────────────
# Exit code captured and propagated verbatim. In --gnu-sim mode with a runtime
# present, the gate runs INSIDE the container (GNU userland); the local make
# check is skipped — the container run IS the gate.
GNU_UNPROVEN=0
image=""
RT=""
in_built=0
if (( GNUSIM )); then
  for cand in docker podman; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" info >/dev/null 2>&1; then
      RT="$cand"
      break
    fi
  done
  if [[ -z "$RT" ]]; then
    GNU_UNPROVEN=1
    printf 'ci-local: warning: GNU parity unproven — no container runtime found (tried: docker, podman); gating on the local (possibly BSD-flavored) make check\n' >&2
  elif [[ -n "${CI_GNU_SIM_IMAGE:-}" ]]; then
    image="$CI_GNU_SIM_IMAGE"   # ready-made: used as it is
  else
    image=$(gnu_sim_image "$RT") || exit 1
    in_built=1
  fi
fi

if (( in_built )); then
  # The image carries the pin, so the gate lints with it whatever this host has.
  printf 'ci-local: shellcheck parity: the gate runs with the CI pin %s, built into %s\n' "$PIN" "$image"
  parity=ok
else
  host_parity_says
fi

if [[ -n "$image" ]]; then
  printf 'ci-local: GNU-sim: gate runs under %s (%s) — flavor divergences surface here\n' "$RT" "$image"
  if "$RT" run --rm -v "$ROOT:/work" -w /work "$image" sh -c "$GNU_SIM_GATE" "$image" make check; then
    GATE_RC=0
  else
    GATE_RC=$?
  fi
elif make -C "$ROOT" check; then
  GATE_RC=0
else
  GATE_RC=$?
fi
if (( GATE_RC != 0 )); then
  exit "$GATE_RC"
fi

if (( STRICT )); then
  case "$parity" in
    ok)           if (( GNU_UNPROVEN )); then
                    printf 'ci-local: --strict: GNU parity unproven — no container runtime; ubuntu behaviour not verified\n' >&2
                    exit 1
                  fi
                  exit 0 ;;
    mismatch)     printf 'ci-local: --strict: shellcheck pin mismatch — install the pinned version for CI parity\n' >&2; exit 1 ;;
    no-shellcheck) printf 'ci-local: --strict: shellcheck not on PATH — parity unverified\n' >&2; exit 1 ;;
    no-pin)       printf 'ci-local: --strict: no SC_VERSION pin found — parity unverifiable\n' >&2; exit 1 ;;
  esac
fi
exit 0
