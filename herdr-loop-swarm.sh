#!/usr/bin/env bash
#
# herdr-loop-swarm: Next-Generation Multi-Agent Swarm Orchestrator
# Coordinates AGY (Gemini), Claude Code, OpenCode (GLM-5.3), and Kultivait Local Proxy
# Location: ~/Fun/stampede/herdr-loop-swarm.sh

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB_DIR="$SCRIPT_DIR/lib"
CONFIG_FILE="$SCRIPT_DIR/swarm.config.toml"

# Governance dependency (DOG-13): the supervisor this launcher seats loads
# the arbiter from the orchestrator, never from the target tree. A launcher
# install without its arbiter is broken — fail loudly before any workspace
# mutation, with no cwd-relative fallback.
if [[ ! -f "$LIB_DIR/arbiter.sh" ]]; then
  printf 'herdr-loop-swarm: FATAL — arbiter missing from orchestrator: %s\n' "$LIB_DIR/arbiter.sh" >&2
  printf 'herdr-loop-swarm: refusing to run; the target tree is never a fallback arbiter source\n' >&2
  exit 1
fi

# ──────────────────────────────────────────────────────────────────────────
# Shared swarm libraries (loaded before dispatch so subcommands inherit them)
# ──────────────────────────────────────────────────────────────────────────
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/common.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/profile.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/lifecycle.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/config.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/briefs.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/worktree.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$LIB_DIR/preflight.sh"
# shellcheck disable=SC1091  # provider registry (PUB-6 fallback chains)
source "$LIB_DIR/providers.sh"

# ──────────────────────────────────────────────────────────────────────────
# Lifecycle subcommands (delegating to lib/lifecycle.sh)
# ──────────────────────────────────────────────────────────────────────────
case "${1:-}" in
  status)
    swarm_status "${2:-$PWD}"
    exit $?
    ;;
  down)
    shift
    down_dir="$PWD"; down_yes=0; down_keep=0
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -y|--yes)               down_yes=1 ;;
        --keep-ws|--keep-workspace) down_keep=1 ;;
        -h|--help)
          printf 'Usage: %s down [dir] [-y|--yes] [--keep-ws|--keep-workspace]\n' "$(basename "$0")"
          exit 0 ;;
        -*) printf 'unknown flag: %s\n' "$1" >&2; exit 2 ;;
        *)  down_dir="$1" ;;
      esac
      shift
    done
    swarm_down "$down_dir" "$down_yes" "$down_keep"
    exit $?
    ;;
  up)
    # explicit launch; consume the subcommand token
    shift
    ;;
  verify)
    # post-seating readiness gate (lib/lifecycle.sh)
    swarm_verify_seats "${2:-$PWD}" "${3:-30000}"
    exit $?
    ;;
  -*|"")
    # flags or bare invocation: default to launch
    ;;
esac

# Command-Line Flags
CLI_MODE=""
CLI_MAP=""
CLI_TOPIC=""
CLI_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -m|--mode)
      CLI_MODE="${2:-}"; shift 2 ;;
    -n|--map)
      CLI_MAP="${2:-}"; shift 2 ;;
    -t|--topic|--milestone)
      CLI_TOPIC="${2:-}"; shift 2 ;;
    -s|--seat-only)
      CLI_MODE="s"; shift ;;
    --no-review-loop)
      CLI_NO_REVIEW_LOOP=1; shift ;;
    -h|--help)
      cat <<EOF
Usage: $(basename "$0") [up [dir]] [OPTIONS] | [dir] [OPTIONS] | status [dir] | verify [dir] [ms] | down [dir] [FLAGS]

Autonomous Multi-Agent Orchestration Swarm (Herdr + AGY + Claude Code + OpenCode + Kultivait)

Subcommands:
  up (default)            Launch or re-attach the swarm for the current repo
                          (optionally: up <dir> — operate on that repo instead)
  status [dir]            Show workspace, seats, profile, and recent activity
  verify [dir] [ms]       Check every seat is alive and brief-ready (default 30000ms)
  down [dir] [FLAGS]      Tear down the swarm tied to a directory
                            -y, --yes                      skip confirmation
                            --keep-ws, --keep-workspace    close seat panes only

Options (launch):
  -m, --mode <w|b|r|a|s>  Swarm mode:
                            w = Wayfinder Map (interactive chartering)
                            b = Brainstorm (PRD & ticket breakdown)
                            r = Resume Map (drain active Wayfinder map)
                            a = Auto-Queue (drain backlog / loop:ready)
                            s = Seat Only (initialize topology & briefs only)
  -n, --map <NUM>         Map issue number to resume (for mode 'r')
  -t, --topic <DESC>      Milestone description / topic (for modes 'w' or 'b')
  -s, --seat-only         Shorthand for --mode s
  --no-review-loop        Disable the reviewer loop for this session
                          (overrides [reviewer] loop = true; the flag's
                          effect persists until the next up without it)
  -h, --help              Show this help message
EOF
      exit 0 ;;
    *)
      # First bare token is the target repo directory (up [dir] / [dir])
      CLI_DIR="${CLI_DIR:-$1}"; shift ;;
  esac
done

# Target directory: swarm operates on the repo named by [dir] (default: cwd)
if [[ -n "$CLI_DIR" ]]; then
  if ! cd "$CLI_DIR" 2>/dev/null; then
    printf '✖ FATAL: cannot enter target directory: %s\n' "$CLI_DIR" >&2
    exit 1
  fi
fi
if [[ -f "${PWD}/swarm.config.toml" ]]; then
  CONFIG_FILE="${PWD}/swarm.config.toml"
fi
export STAMPEDE_CONFIG_FILE="$CONFIG_FILE"
mkdir -p "${PWD}/.herdr-swarm"
printf '%s\n' "$CONFIG_FILE" > "${PWD}/.herdr-swarm/config.path"
ENV_FILE="${PWD}/.env"

# Terminal Formatting
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
  BOLD=$(tput bold); DIM=$(tput dim); RESET=$(tput sgr0)
  BLUE=$(tput setaf 4); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3); RED=$(tput setaf 1); CYAN=$(tput setaf 6)
else
  BOLD=""; DIM=""; RESET=""; BLUE=""; GREEN=""; YELLOW=""; RED=""; CYAN=""
fi

_clear() {
  [[ -t 1 ]] || return 0
  if command -v tput >/dev/null 2>&1; then tput clear 2>/dev/null || true; else printf '\033[2J\033[3J\033[H'; fi
}

say()   { printf '  %s\n' "$1"; }
step()  { printf '  %s•%s %s\n' "$BLUE" "$RESET" "$1"; }
note()  { printf '  %s%s%s\n' "$DIM" "$1" "$RESET"; }
warn()  { printf '  %s⚠ %s%s\n' "$YELLOW" "$1" "$RESET"; }
good()  { printf '  %s✓ %s%s\n' "$GREEN" "$1" "$RESET"; }
bad()   { printf '  %s✖ %s%s\n' "$RED" "$1" "$RESET" >&2; }
pause() { printf '  %s%s%s ' "$DIM" "${1:-Press Enter to continue}" "$RESET"; read -r _ || true; }

confirm() {
  local reply=""
  printf '  %s? %s [y/N] ' "$YELLOW" "$1"
  read -r reply || true
  [[ "$reply" =~ ^[Yy] ]]
}

ask() {
  local key="$1" prompt="$2" default_val="${3:-}" input
  if [[ -n "$default_val" ]]; then
    printf '  %s%s%s %s[Enter = %s]%s ' "$BOLD" "$prompt" "$RESET" "$DIM" "$default_val" "$RESET"
  else
    printf '  %s%s%s ' "$BOLD" "$prompt" "$RESET"
  fi
  read -r input || true
  [[ -z "$input" && -n "$default_val" ]] && input="$default_val"
  printf -v "$key" '%s' "$input"
}

write_env() {
  local key="$1" value="$2" tmp
  touch "$ENV_FILE"
  tmp=$(mktemp)
  grep -vE "^${key}=" "$ENV_FILE" > "$tmp" || true
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  mv "$tmp" "$ENV_FILE"
}

# ──────────────────────────────────────────────────────────────────────────
# Preflight & Environment Detection
# ──────────────────────────────────────────────────────────────────────────

_clear
printf '\n%s%s  ⚡ Herdr Loop Swarm — Autonomous Multi-Agent Orchestrator%s\n' "$BOLD" "$CYAN" "$RESET"
printf '%s  AGY (Gemini) · Claude Code · OpenCode (GLM-5.3) · Kultivait Local Proxy%s\n\n' "$DIM" "$RESET"

# ──────────────────────────────────────────────────────────────────────────
# Preflight: 9-point dependency & daemon verification (lib/preflight.sh)
# ──────────────────────────────────────────────────────────────────────────

# Runs before ANY workspace creation, pane split, or profile prompt. Silent on
# success; on failure the full matrix + remediation goes to stderr and we
# abort fail-closed.
preflight_run
if ! preflight_exit_code; then
  preflight_report_text >&2
  printf '  %s✖ FATAL: preflight verification failed — resolve the errors above before launching.%s\n' "$RED" "$RESET" >&2
  exit 1
fi

# ──────────────────────────────────────────────────────────────────────────
# Project Profile (fail-closed; see lib/profile.sh)
# ──────────────────────────────────────────────────────────────────────────

# Resolves REPO / TEST_CMD / ECOSYSTEM / DOCS_DIR before any workspace or pane
# is created. Prompts interactively when possible; aborts fail-closed when a
# required fact cannot be established (never defaults to a fake repo or a
# fake-green test command).
ensure_profile "$PWD" 1
good "Profile — repo: ${REPO:-local-only} · test: ${TEST_CMD} · ecosystem: ${ECOSYSTEM} · docs: ${DOCS_DIR}"

# Project slug: namespaces every agent name (Herdr's registry is server-global;
# grammar ^[a-z][a-z0-9_-]*$ per docs/findings/herdr-semantics.md). Falls back
# to the directory name for local-only projects so parallel swarms never
# collide on agent names. [swarm] name wins when set (ADR 0019).
slug_source="${REPO:-}"
if [[ -z "$slug_source" || "$slug_source" == "none" ]]; then
  slug_source=$(basename "$PWD")
fi
PROJECT_SLUG=$(config_project_slug "$CONFIG_FILE" "$slug_source")
good "Project slug: ${PROJECT_SLUG}"

# Config binding: seats, kinds, models, tabs — single source of truth
# (fail-closed: an invalid config aborts before any workspace, pane, or
# worktree is created)
if ! config_env=$(config_dump_env "$PROJECT_SLUG" "$CONFIG_FILE"); then
  printf '  %s✖ FATAL: invalid swarm configuration (%s).%s\n' "$RED" "$CONFIG_FILE" "$RESET" >&2
  exit 1
fi
eval "$config_env"
good "Config bound: ${SWARM_CONFIG_NAME} — seats: ${SEAT_KEYS}"

# Model preflight (D2): opencode silently serves a different model when the
# configured id is not in its catalog — the mismatch never surfaces at
# launch. Fail closed here, before any workspace, pane, or worktree exists.
if ! providers_check_opencode_models "$CONFIG_FILE"; then
  printf '  %s✖ FATAL: opencode model preflight failed — fix the model ids in %s.%s\n' "$RED" "$CONFIG_FILE" "$RESET" >&2
  exit 1
fi

# SWEEP-1 (design §4.A.3): reconcile the worktree pool before any seating. A
# crashed or interrupted boot leaves abandoned seat worktrees that collide
# inside worktree_provision; the sweep clears them itself — scoped to this
# swarm's namespace, fail-closed liveness so a concurrently running sibling
# swarm is never touched, and every abandoned seat's complete final state
# auto-committed into the salvage namespace. A nonzero sweep exit fails the
# boot closed: no silent skip.
step "Reconciling worktree pool and sweeping abandoned worktrees..."
if ! "$SCRIPT_DIR/scripts/worktree-sweep.sh" "$PWD" --apply --force --swarm-only --slug "$PROJECT_SLUG"; then
  printf '  %s✖ FATAL: worktree reconciliation failed — resolve the sweep errors above, then re-run startup.%s\n' "$RED" "$RESET" >&2
  exit 1
fi

# Review loop session override (REV-3): --no-review-loop writes a durable
# runtime marker that outranks the config binding, so the supervisor daemon
# (which reads config on its own) sees the same override. An up WITHOUT the
# flag restores the config as the standing source of truth.
mkdir -p "${PWD}/.herdr-swarm"
if [[ "${CLI_NO_REVIEW_LOOP:-0}" -eq 1 ]]; then
  printf '0\n' > "${PWD}/.herdr-swarm/review-loop.override"
  note "Review loop disabled for this session (--no-review-loop; config said: ${CONFIG_REVIEW_LOOP:-0})"
else
  rm -f "${PWD}/.herdr-swarm/review-loop.override"
fi

# Namespaced agent handles for kickoff dispatches (first implementation seat
# carries the architect role; roster is config-driven, seats may be many)
ARCH_AGENT="${SEAT_NAME_arch_1:-${SEAT_NAME_arch:-arch}}"
LOOPER_AGENT="${SEAT_NAME_looper:-looper}"
# LOOPER-1 D1: the old "persistent looper still live" FATAL is gone — the
# seat loop's already-seated branch reuses a live looper instead of starting
# a second one, so re-attach (`stampede up` on a running swarm) is safe and a
# duplicate orchestrator cannot be created.

# Stable telemetry session (shared with loop-bot so the Ops stream sees all)
SESSION_ID=$(telemetry_session_id "${PWD}/.herdr-swarm")
# Trace dir bound early: seating-time events (seat.fallback, PUB-6) fire
# long before the Ops pane starts streaming. SWARM_TRACE_DIR is config
# data (relative to the target repo).
TRACE_DIR_PATH="${PWD}/${SWARM_TRACE_DIR}"
mkdir -p "$TRACE_DIR_PATH"

# Workspace discovery (nested-session-safe): the swarm ALWAYS binds to the
# workspace whose pane cwd is this directory — never to the caller's ambient
# $HERDR_WORKSPACE_ID, which may belong to an outer/nested session targeting
# a different repo. Empty resolution → create a dedicated workspace.
WS_LABEL=$(basename "$PWD")
WS_ID=$(find_workspace_by_cwd "$PWD")
if [[ -z "$WS_ID" ]]; then
  note "Creating dedicated workspace: ${WS_LABEL} (none bound to this directory)"
  WS_ID=$(herdr workspace create --cwd "$PWD" --label "$WS_LABEL" --no-focus 2>/dev/null \
    | jq -r '.result.workspace.workspace_id // .result.workspace_id // empty')
else
  note "Reusing existing workspace ${WS_ID} (cwd-bound to this directory)"
fi
[[ -n "$WS_ID" ]] || { warn "Failed to initialize workspace"; exit 1; }

# "External" means the target workspace is not the one hosting this shell:
# either a true external terminal, or a nested Herdr session launched against
# another repo. Both must drive the swarm through explicit workspace-prefixed
# pane IDs (T-001 findings) rather than ambient context.
EXTERNAL=0
if [[ "${HERDR_ENV:-}" != 1 ]]; then
  EXTERNAL=1
  note "Running in external terminal mode"
elif [[ "$WS_ID" != "${HERDR_WORKSPACE_ID:-}" ]]; then
  EXTERNAL=1
  note "Nested Herdr session: target workspace ${WS_ID} differs from host workspace ${HERDR_WORKSPACE_ID:-none}"
else
  good "Inside the target Herdr workspace: ${WS_LABEL} (${WS_ID})"
fi
good "Workspace active: ${WS_LABEL} (${WS_ID})"

# Test validation command comes from the project profile (lib/profile.sh);
# there is deliberately no ad-hoc ecosystem sniffing or "true" fake-green here.

# Optional routing proxy ([proxy] in swarm.config.toml) — off by default so a
# universal target repo never inherits this machine's local LLM setup. The
# endpoint/health URLs come from the config; there is no localhost fallback
# (DOG-7).
if [[ "${PROXY_ENABLED:-false}" == "true" ]]; then
  if [[ -n "${PROXY_HEALTH_URL:-}" ]] && curl -sf --max-time 2 "$PROXY_HEALTH_URL" >/dev/null 2>&1; then
    good "Routing proxy: active (${PROXY_ENDPOINT:-unconfigured})"
  else
    note "Routing proxy not healthy (will try to launch in Ops tab)"
  fi
fi

# Canonical GitHub repository comes from the project profile (lib/profile.sh,
# resolved fail-closed above — prefer upstream over origin, never a hardcoded
# default). "none" means local-only operation; gh-dependent features degrade.
good "Target GitHub repository: ${REPO:-none}"

# ──────────────────────────────────────────────────────────────────────────
# Swarm Mode Selection
# ──────────────────────────────────────────────────────────────────────────

MODE="${CLI_MODE:-}"
if [[ -z "$MODE" ]]; then
  printf '\n%s▸ Select Swarm Mode%s\n' "$BOLD" "$RESET"
  say "  [w] Wayfinder Map — Interactive milestone charting with architect"
  say "  [b] Brainstorming — PRD & issue decomposition loop"
  say "  [r] Resume Map    — Drain an active Wayfinder Map issue"
  say "  [a] Auto-Queue    — Autonomous loop draining ready backlog issues"
  say "  [s] Seat Only     — Initialize swarm panes & briefs without dispatch"

  until [[ "${MODE:-}" =~ ^[wbras]$ ]]; do
    ask MODE "Mode (w/b/r/a/s):" "w"
    MODE=$(printf '%s' "${MODE:-}" | tr '[:upper:]' '[:lower:]')
  done
else
  MODE=$(printf '%s' "$MODE" | tr '[:upper:]' '[:lower:]')
  good "Swarm mode selected via CLI: ${MODE}"
fi

MAP_NUM="${CLI_MAP:-}"
MILESTONE="${CLI_TOPIC:-}"

case "$MODE" in
  w|b)
    if [[ -z "$MILESTONE" ]]; then
      ask MILESTONE "Milestone description / topic:"
    fi
    ;;
  r)
    # Suite gate (mirrors mode a): resume drains a whole map through suite
    # verification — an unrunnable TEST_CMD would fake-green every ticket.
    if ! test_cmd_is_runnable "${TEST_CMD:-}"; then
      printf '  %s✖ FATAL: resume-map requires a runnable test validation command (found: "%s").%s\n' \
        "$RED" "${TEST_CMD:-<empty>}" "$RESET" >&2
      printf '    Fix: set TEST_CMD in %s/.herdr-swarm/profile.env (e.g. TEST_CMD="make test")\n' "$PWD" >&2
      exit 1
    fi
    if [[ -z "$MAP_NUM" ]]; then
      note "Querying open Wayfinder maps on ${REPO}..."
      MAPS_JSON=$(gh issue list -R "$REPO" --label "wayfinder:map" --state open --json number,title 2>/dev/null || echo "[]")
      MAP_COUNT=$(jq 'length' <<<"$MAPS_JSON" 2>/dev/null || echo "0")
      if (( MAP_COUNT > 0 )); then
        say "Open Wayfinder maps:"
        jq -r '.[] | "    #\(.number) — \(.title)"' <<<"$MAPS_JSON" 2>/dev/null || true
        NEWEST_MAP=$(jq -r '.[0].number // empty' <<<"$MAPS_JSON" 2>/dev/null || true)
        ask MAP_NUM "Map Issue # to resume:" "$NEWEST_MAP"
      else
        ask MAP_NUM "Map Issue # to resume:" ""
      fi
    fi
    MAP_NUM="${MAP_NUM#\#}"
    ;;
  a)
    # Suite gate: auto-queue loops verify every ticket with TEST_CMD; a
    # non-runnable command would fake-green the loop — abort fail-closed.
    if ! test_cmd_is_runnable "${TEST_CMD:-}"; then
      printf '  %s✖ FATAL: auto-queue requires a runnable test validation command (found: "%s").%s\n' \
        "$RED" "${TEST_CMD:-<empty>}" "$RESET" >&2
      printf '    Fix: set TEST_CMD in %s/.herdr-swarm/profile.env (e.g. TEST_CMD="make test")\n' "$PWD" >&2
      exit 1
    fi
    note "Autonomous queue mode: will poll issues labeled 'loop:ready' or backlog"
    ;;
  s)
    note "Seat only mode: will initialize panes and deliver briefs without auto-dispatch"
    ;;
esac

if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
  mkdir -p "${PWD}/.herdr-swarm"
  if [[ "$MODE" == s ]]; then
    touch "${PWD}/.herdr-swarm/seat-only"
    rm -f "${PWD}/.herdr-swarm/intake-hold"
  else
    rm -f "${PWD}/.herdr-swarm/seat-only"
    # Bind the requested mode before any watcher can run, and keep intake
    # stopped until seat verification succeeds.
    case "$MODE" in
      r) printf '%s\n' "$MAP_NUM" > "${PWD}/.herdr-swarm/active-map" ;;
      a) rm -f "${PWD}/.herdr-swarm/active-map" ;;
    esac
    touch "${PWD}/.herdr-swarm/intake-hold"
  fi
fi

# ──────────────────────────────────────────────────────────────────────────
# Layout Engine: 2-Tab Balanced Topology + Dynamic Seating
# ──────────────────────────────────────────────────────────────────────────

printf '\n%s▸ Building Swarm Topology (Herd, Ops & Logs Tabs)%s\n' "$BOLD" "$RESET"

# shellcheck disable=SC1091  # dynamically resolved sibling lib
source "$LIB_DIR/layout_engine.sh"

read -r HerdTab HerdAnchor <<< "$(tab_by_label "$WS_ID" "herd")"
read -r OpsTab OpsAnchor   <<< "$(tab_by_label "$WS_ID" "ops")"
# T-LAYOUT-4PANE: the dedicated model-free views tab. Bounded mode only —
# legacy installs keep their historical ops-tab layout and must not sprout
# an empty logs tab (tab_by_label creates the tab when it is missing).
LogTab=""; LogAnchor=""
if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
  read -r LogTab LogAnchor <<< "$(tab_by_label "$WS_ID" "logs")"
fi

agent_registration_state() { # NAME -> present | absent | query-failed
  local out=""
  if ! out=$(herdr agent list 2>/dev/null); then
    printf 'query-failed\n'
    return 0
  fi
  if jq -e --arg n "$1" '.result.agents[]? | select(.name == $n)' >/dev/null 2>&1 <<<"$out"; then
    printf 'present\n'
  else
    printf 'absent\n'
  fi
}
pane_of_agent() { herdr agent get "$1" 2>/dev/null | jq -r '.result.agent.pane_id // empty'; }
# A previous `agent start` can exit non-zero and still leave the agent
# registered, blocked on a prompt, with launch_pending set. That is not seated.
agent_launch_pending() { # NAME
  local pending=""
  pending=$(herdr agent get "$1" 2>/dev/null | jq -r '.result.agent.launch_pending // false' 2>/dev/null) || return 1
  [[ "$pending" == "true" ]]
}
# A skipped seat used to warn and keep going. The completion banner then said
# the swarm was ready. Stop on the first seat that does not start, and show
# the pane — that is where a blocked launch is actually waiting.
abort_skipped_seat() { # SEAT REASON [PANE] [LOGFILE]
  local seat="$1" reason="$2" pane="${3:-}" logf="${4:-}"
  local excerpt="" line=""
  printf '  %s✖ FATAL: %s was not seated (%s). Startup stopped.%s\n' \
    "$RED" "$seat" "$reason" "$RESET" >&2
  if [[ -n "$pane" ]]; then
    excerpt=$(herdr pane read "$pane" --source recent --lines 24 --format text 2>/dev/null | head -n 24 || true)
  fi
  if [[ "$excerpt" == '{"result":'* ]]; then
    excerpt=""
  fi
  if [[ -z "${excerpt//[[:space:]]/}" && -n "$logf" && -s "$logf" ]]; then
    excerpt=$(head -n 24 "$logf" 2>/dev/null || true)
  fi
  if [[ -n "${excerpt//[[:space:]]/}" ]]; then
    printf '  %sWhat the pane is showing:%s\n' "$BOLD" "$RESET" >&2
    while IFS= read -r line; do
      printf '    %s\n' "$line" >&2
    done <<<"$excerpt"
  fi
  if printf '%s\n' "$excerpt" | grep -q 'Do you trust the contents'; then
    printf '  %sFix: in pane %s choose "Yes, I trust this folder", then re-run startup.%s\n' \
      "$YELLOW" "${pane:-the seat pane}" "$RESET" >&2
  else
    printf '  %sFix: resolve this seat (stampede doctor lists provider remedies), then re-run startup.%s\n' \
      "$YELLOW" "$RESET" >&2
  fi
  if [[ -n "${SEAT_PANES_THIS_BOOT:-}" ]]; then
    # SEAT-1 (design §1, §4.C): panes and agents THIS boot created are torn
    # down — a half-born swarm with no ledger and no supervisor is limbo.
    # Pre-existing agents stay up: they carry state and the next boot
    # resumes them. Snapshot first (SNAP-1): every path that closes panes
    # captures ledgers and transcript tails.
    local abort_seats_file="" abort_seat abort_pane abort_snap=""
    abort_seats_file=$(mktemp)
    printf '%s' "$SEAT_PANES_THIS_BOOT" \
      | jq -R -s 'split("\n") | map(select(length > 0)) | map(split("\t"))
                  | map({name: .[0], pane: .[1]}) | {version: 2, seats: .}' \
        > "$abort_seats_file" 2>/dev/null || true
    abort_snap=$(_swarm_snapshot "$PWD" "seats.json ledger" "$abort_seats_file" "${WS_ID:-}" 2>/dev/null) || abort_snap=""
    while IFS=$'\t' read -r abort_seat abort_pane; do
      [[ -n "$abort_seat" ]] || continue
      herdr pane close "$abort_pane" >/dev/null 2>&1 || true
      printf '  %s• torn down (created this boot): %s%s\n' "$DIM" "$abort_seat" "$RESET" >&2
    done <<<"$SEAT_PANES_THIS_BOOT"
    rm -f "$abort_seats_file"
    printf '  %sSnapshot: %s%s\n' "$DIM" "${abort_snap:-not captured}" "$RESET" >&2
    printf '  %sPre-existing agents stay up and are resumed by the next boot.%s\n' "$DIM" "$RESET" >&2
  else
    printf '  %sNo panes were created this boot; nothing to tear down.%s\n' "$DIM" "$RESET" >&2
  fi
  [[ -n "$logf" ]] && rm -f "$logf"
  exit 1
}
recorded_pane() { # NAME — reuse only this workspace's previously managed pane
  local ledger="${PWD}/.herdr-swarm/seats.json"
  [[ -f "$ledger" ]] || return 0
  jq -r --arg ws "$WS_ID" --arg n "$1" \
    'select(.workspace_id == $ws) | .seats[]? | select(.name == $n and .agentless == true) | .pane // empty' \
    "$ledger" 2>/dev/null | head -n1
}
pane_present() { # PANE
  [[ -n "$1" ]] && herdr pane list 2>/dev/null \
    | jq -e --arg p "$1" '.result.panes[]? | select(.pane_id == $p)' >/dev/null 2>&1
}
# T-LAYOUT-4PANE: an anchor pane hosting a live agent must never be closed
# as an "idle shell" (the split-failure fallback seats agents into anchors).
anchor_has_agent() { # PANE
  [[ -n "$1" ]] && herdr agent list 2>/dev/null \
    | jq -e --arg p "$1" '.result.agents[]? | select(.pane_id == $p)' >/dev/null 2>&1
}

# SEAT-1 (design §4.C, spec §6 amendments 3–4): self-healing seating. A
# launch_pending registration gets this long to become ready before the seat
# is treated as hung — deadline-based, not activity-sniffing (amendment 3).
# A seat's provider launch is retried this many times, recycling the pane
# between attempts, before startup fails closed (amendment 4).
SEAT_LAUNCH_PENDING_GRACE_MS="${SEAT_LAUNCH_PENDING_GRACE_MS:-30000}"
SEAT_START_RETRIES="${SEAT_START_RETRIES:-2}"

# SEAT-1 (design §4.C.2): recycle a seat's pane. Non-anchor panes are closed
# and re-split at the seat's exact cwd, so the relaunch starts in the target
# directory with a fresh environment. The tab anchor is never closed — it is
# the tab floor — it is reset in place with a keyed `cd` + clear; herdr has
# no verb to release an anchor-bound registration, so a rejected re-start
# there surfaces through the retry budget and, failing that, the operator.
# Prints the pane the relaunch must use.
recycle_seat_pane() { # NAME PANE CWD ANCHOR SEAT_IDX [PREV_PANE]
  local name="$1" pane="$2" cwd="$3" anchor="$4" idx="$5" prev="${6:-}"
  local new_pane=""
  if [[ "$pane" == "$anchor" ]]; then
    herdr pane run "$pane" "cd $(printf '%q' "$cwd") && clear" >/dev/null 2>&1 || true
    printf '%s\n' "$pane"
    return 0
  fi
  [[ -z "$pane" ]] || herdr pane close "$pane" >/dev/null 2>&1 || true
  case "$idx" in
    0) new_pane=$(split_pane "$anchor" right 0.5 "$cwd") ;;
    1) new_pane=$(split_pane "${prev:-$anchor}" down 0.5 "$cwd") ;;
    *) new_pane=$(split_pane "$anchor" down 0.5 "$cwd") ;;
  esac
  if [[ -z "$new_pane" ]]; then
    warn "No pane available for '${name}' after recycling — seating into tab anchor"
    new_pane="$anchor"
  fi
  printf '%s\n' "$new_pane"
}

# Render project briefs from briefs/*.in.md templates (profile- & slug-aware)
printf '\n%s▸ Rendering Standing Briefs%s\n' "$BOLD" "$RESET"
render_all_briefs "$PWD" "$PROJECT_SLUG"

printf '\n%s▸ Seating Agents & Delivering Standing Briefs%s\n' "$BOLD" "$RESET"

# Seat ledger lines ("name|kind|pane")
SEAT_LEDGER=""
# SEAT-1: every pane this boot splits or recycles, "seat\tpane" per line.
# The fatal path tears exactly these down; anchors never enter this list.
SEAT_PANES_THIS_BOOT=""

# Dynamic seating: iterate config seats grouped by tab. Topology per tab:
# seat 0 splits right of the tab anchor, seat 1 below seat 0, rest below the
# anchor (reproduces the classic herd/ops floor plan from declaration order).
for tab_name in herd ops; do
  tab_anchor="$HerdAnchor"
  [[ "$tab_name" == "ops" ]] && tab_anchor="$OpsAnchor"

  seat_idx=0
  prev_pane=""
  tab_split_new=0
  for seat_key in $SEAT_KEYS; do
    tab_var="SEAT_TAB_${seat_key}"
    [[ "${!tab_var}" == "$tab_name" ]] || continue

    name_var="SEAT_NAME_${seat_key}"
    kind_var="SEAT_KIND_${seat_key}"
    kinds_var="SEAT_KINDS_${seat_key}"
    model_var="SEAT_MODEL_${seat_key}"
    brief_var="SEAT_BRIEF_${seat_key}"
    wt_var="SEAT_WORKTREE_${seat_key}"
    seat_name="${!name_var}"
    seat_kind="${!kind_var}"
    seat_kinds="${!kinds_var:-$seat_kind}"
    seat_model="${!model_var}"
    seat_brief="${!brief_var}"
    seat_isolated="${!wt_var:-0}"
    resolved_kind="$seat_kind"

    # Rendered brief: config "briefs/foo.md" -> .herdr-swarm/briefs/foo.md
    rendered_brief="${PWD}/.herdr-swarm/briefs/$(basename "$seat_brief")"

    # SEAT-1 (design §4.C.3): every iteration starts from a clean slate —
    # a re-used seat must never inherit the previous seat's paths.
    seat_cwd="$PWD"
    wt_branch=""
    seat_pane=""
    needs_launch=0

    # Worktree isolation (ADR 0006): provision BEFORE split_pane — a pane's
    # cwd is fixed at split time, so the worktree must exist first.
    # SEAT-1 (design §4.C.1): one registration query decides the seat's
    # state; a failed query is inconclusive and fails closed for operator
    # review — never a respawn on evidence nobody has looked at.
    case "$(agent_registration_state "$seat_name")" in
      query-failed)
        abort_skipped_seat "$seat_name" "herdr agent list failed — cannot establish whether the seat is registered (operator review)"
        ;;
      present)
        seat_pane=$(pane_of_agent "$seat_name")
        if agent_launch_pending "$seat_name"; then
          # SEAT-1 (amendment 3): pending is not fatal until the launch
          # grace expires — deadline-based hung detection.
          note "Seat '${seat_name}' has a launch that never became ready — waiting out the grace (${SEAT_LAUNCH_PENDING_GRACE_MS}ms)"
          if seat_wait_ready "$seat_name" "$seat_pane" "$SEAT_LAUNCH_PENDING_GRACE_MS" "$seat_kind"; then
            note "Seat '${seat_name}' became ready during the grace — carrying it forward"
          else
            warn "Launch grace expired with '${seat_name}' still pending — recycling the seat"
            seat_pane=$(recycle_seat_pane "$seat_name" "$seat_pane" "$seat_cwd" "$tab_anchor" "$seat_idx" "${prev_pane:-}")
            needs_launch=1
          fi
        elif [[ -n "$seat_pane" ]] && ! pane_present "$seat_pane"; then
          # Registered on a pane that no longer exists: the agent is dead.
          warn "Seat '${seat_name}' is registered on pane '${seat_pane}' which no longer exists — respawning"
          seat_pane=$(recycle_seat_pane "$seat_name" "$seat_pane" "$seat_cwd" "$tab_anchor" "$seat_idx" "${prev_pane:-}")
          needs_launch=1
        fi
        if (( ! needs_launch )); then
          note "Agent '${seat_name}' is already seated"
          # Carry forward the recorded worktree for an already-live isolated seat
          if (( seat_isolated )); then
            seat_cwd=$(git -C "$PWD" worktree list --porcelain 2>/dev/null \
              | awk -v n="seated: ${seat_name}" '$0 == "locked " n {print wt} /^worktree / {wt = substr($0, 10)}')
            wt_branch=$(git -C "${seat_cwd:-$PWD}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
          fi
        fi
        ;;
      absent)
        needs_launch=1
        if (( seat_isolated )); then
          step "Provisioning worktree for '${seat_name}' (swarm/${PROJECT_SLUG}/${seat_key})..."
          # SEAT-1 (amendment 4): a provisioning failure re-runs the SWEEP-1
          # reconciliation once before its retry — the sweep exists to clear
          # exactly the abandoned state that blocks provisioning.
          seat_provisioned=0
          for prov_attempt in 1 2; do
            if prov_out=$(worktree_provision "$seat_name" "$PROJECT_SLUG" "HEAD" "$PWD" 2>/dev/null); then
              seat_cwd=$(sed -n 1p <<<"$prov_out")
              wt_branch=$(sed -n 2p <<<"$prov_out")
              good "Worktree ready: ${seat_cwd} (${wt_branch})"
              seat_provisioned=1
              break
            fi
            (( prov_attempt == 1 )) || break
            warn "Worktree provisioning failed for '${seat_name}' — re-running reconciliation once and retrying"
            "$SCRIPT_DIR/scripts/worktree-sweep.sh" "$PWD" --apply --force --swarm-only --slug "$PROJECT_SLUG" || break
          done
          if (( ! seat_provisioned )); then
            abort_skipped_seat "$seat_name" "worktree provisioning failed (reconciliation re-run did not clear it)"
          fi
        fi
        ;;
    esac

    if (( needs_launch )); then
      if [[ -z "$seat_pane" ]]; then
        case "$seat_idx" in
          0) seat_pane=$(split_pane "$tab_anchor" right 0.5 "$seat_cwd") ;;
          1) seat_pane=$(split_pane "${prev_pane:-$tab_anchor}" down 0.5 "$seat_cwd") ;;
          *) seat_pane=$(split_pane "$tab_anchor" down 0.5 "$seat_cwd") ;;
        esac
        if [[ -n "$seat_pane" ]]; then
          tab_split_new=1
        else
          warn "No pane available for '${seat_name}' — seating into tab anchor"
          seat_pane="$tab_anchor"
        fi
      fi
      # SEAT-1: track every non-anchor pane this boot created or recycled —
      # the fatal path tears exactly these down.
      [[ "$seat_pane" == "$tab_anchor" ]] || SEAT_PANES_THIS_BOOT+="${seat_name}"$'\t'"${seat_pane}"$'\n'

      # LOOPER-1 D1: bounded_looper no longer silently seats the orchestrator
      # as a log-tail shell pane — the seat launches its configured agent
      # kind like every other seat (the worklog view pane still tails the
      # log), or the launch fails closed on the critical-seat check.
      # Provider chain resolution + launch retries (PUB-6, D3): binary
      # health orders the chain, then each candidate must actually START —
      # herdr agent start blocks until interactive readiness, so a failed
      # launch (rc ≠ 0) or an agent that never registers falls through to
      # the next kind. The configured model travels only with the primary
      # kind: a fallback provider cannot honor another provider's model id.
      # SEAT-1 (amendment 4): a seat that exhausts its chain is recycled
      # (fresh pane at the seat cwd) and retried before startup stops. The
      # missing-seat roster check still runs for a ledger written by an
      # older launch (swarm_verify_seats).
      resolve_timeout >/dev/null 2>&1 || true
      chain_kinds=$(providers_healthy_chain "$seat_kinds")
      health_asks=0
      while [[ -z "$chain_kinds" ]] && (( health_asks < SEAT_START_RETRIES )); do
        (( health_asks++ ))
        warn "No healthy provider in [${seat_kinds}] — re-asking health (${health_asks}/${SEAT_START_RETRIES})"
        sleep 1
        chain_kinds=$(providers_healthy_chain "$seat_kinds")
      done
      if [[ -z "$chain_kinds" ]]; then
        abort_skipped_seat "$seat_name" "no healthy provider in [${seat_kinds}] after $((health_asks + 1)) health checks"
      fi
      primary_kind="${seat_kinds%% *}"
      launched_kind=""
      fallback_reason=""
      start_log=""
      start_attempt=1
      while :; do
        for try_kind in $chain_kinds; do
          try_model="$seat_model"
          [[ "$try_kind" != "$primary_kind" ]] && try_model=""
          step "Starting agent '${seat_name}' (${try_kind})..."
          [[ -n "$start_log" ]] && rm -f "$start_log"
          start_log=$(mktemp)
          if providers_start_agent "$seat_name" "$try_kind" "$seat_pane" "$try_model" "$seat_cwd" >"$start_log" 2>&1 \
             && herdr agent get "$seat_name" >/dev/null 2>&1; then
            rm -f "$start_log"
            start_log=""
            launched_kind="$try_kind"
            break
          fi
          warn "Agent start failed for '${seat_name}' (${try_kind})"
          if [[ "$try_kind" == "$primary_kind" ]]; then
            fallback_reason="launch_failed"
          fi
        done
        [[ -n "$launched_kind" ]] && break
        (( start_attempt <= SEAT_START_RETRIES )) || break
        warn "No provider in [${seat_kinds}] could start '${seat_name}' (attempt ${start_attempt}/$((SEAT_START_RETRIES + 1))) — recycling the pane and re-asking health"
        seat_pane=$(recycle_seat_pane "$seat_name" "$seat_pane" "$seat_cwd" "$tab_anchor" "$seat_idx" "${prev_pane:-}")
        [[ "$seat_pane" == "$tab_anchor" ]] || SEAT_PANES_THIS_BOOT+="${seat_name}"$'\t'"${seat_pane}"$'\n'
        chain_kinds=$(providers_healthy_chain "$seat_kinds")
        [[ -n "$chain_kinds" ]] || break
        (( start_attempt++ ))
      done
      if [[ -z "$launched_kind" ]]; then
        abort_skipped_seat "$seat_name" \
          "no provider in [${seat_kinds}] could start it after ${start_attempt} attempt(s) (chain tried: ${chain_kinds:-none healthy})" \
          "$seat_pane" "$start_log"
      else
        resolved_kind="$launched_kind"
        if [[ "$resolved_kind" != "$primary_kind" ]]; then
          [[ -n "$fallback_reason" ]] || fallback_reason="primary_unhealthy"
          note "Seat '${seat_name}': primary '${primary_kind}' ${fallback_reason//_/ } — seating '${resolved_kind}'"
          _fb_payload=$(jq -cn --arg seat "$seat_name" --arg wanted "$primary_kind" --arg used "$resolved_kind" \
            --arg reason "$fallback_reason" \
            '{action:"seat_fallback", seat:$seat, wanted:$wanted, used:$used, reason:$reason,
              summary:("primary " + $wanted + " " + $reason + "; seated " + $used)}')
          "$PYTHON_BIN" "$LIB_DIR/telemetry.py" log "$SESSION_ID" seat.fallback "$seat_name" - "$_fb_payload" \
            --trace-dir "$TRACE_DIR_PATH" >/dev/null 2>&1 || true
        fi
        # Nonce file-path protocol (lib/briefs.sh): never inline brief text
        deliver_brief_nonce "$seat_name" "$rendered_brief" \
          || warn "Brief delivery failed for '${seat_name}'"
      fi
    fi

    if [[ -n "$seat_pane" ]]; then
      # v2 ledger entry (jq-built; paths may contain any character).
      # SUPER-1: isolated ships as a JSON BOOLEAN — the ledger v2 contract
      # (lib/cli/stampede-headless.sh, supervisor readers) compares against
        # true; the TOML binding's 1/0 integers must not leak into the file.
      root_branch=$(git -C "$PWD" rev-parse --abbrev-ref HEAD 2>/dev/null || printf '')
      seat_isolated_bool=false
      (( seat_isolated )) && seat_isolated_bool=true
      # LOOPER-1 D1: every herded seat is an agent seat; only the durable
      # views (worklog/supervisor/proxy) below record agentless entries.
      seat_agentless_bool=false
      SEAT_LEDGER+=$(jq -cn \
        --arg name "$seat_name" --arg kind "${resolved_kind:-$seat_kind}" --arg pane "$seat_pane" \
        --arg wt_dir "${seat_cwd:-$PWD}" --arg branch "${wt_branch:-$root_branch}" \
        --argjson isolated "$seat_isolated_bool" --argjson agentless "$seat_agentless_bool" \
        '{name: $name, kind: $kind, pane: $pane, worktree_dir: $wt_dir, branch: $branch, isolated: $isolated, agentless: $agentless}')$'\n'
      prev_pane="$seat_pane"
    else
      [[ -n "$prev_pane" ]] || prev_pane="$tab_anchor"
    fi
    seat_idx=$((seat_idx + 1))
  done

  # T-LAYOUT-4PANE: a tab created fresh carries an idle anchor shell beside
  # its seats. Once this run has seated panes here, close the anchor so the
  # tab holds exactly its seats (the 2×2 cap of ADR 0011). Never on
  # reattach-only runs (no splits happened) and never while a live agent
  # occupies the anchor. Legacy (non-bounded) installs keep the ops anchor:
  # it hosts their telemetry stream.
  if (( tab_split_new )) \
     && { [[ "$tab_name" == "herd" ]] || [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; } \
     && ! anchor_has_agent "$tab_anchor"; then
    herdr pane close "$tab_anchor" >/dev/null 2>&1 || true
  fi
done

# Durable, model-free views. Their pane IDs join the managed ledger so `down`
# closes only Stampede-owned panes; a repeated `up` reuses them.
if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
  # T-LAYOUT-4PANE: the model-free views live in the 'logs' tab as a
  # balanced 2×2 — TL telemetry-stream (the logs anchor itself), TR the
  # supervisor watch (split right of the anchor), BL the worklog tail
  # (split down of the anchor), BR the handoff tail (split down of the
  # supervisor pane). With [proxy] enabled the BR cell runs the routing
  # proxy instead and the BL tail adds handoff — no tab ever exceeds the
  # 4-pane cap. Pane IDs join the managed ledger so `down` closes only
  # Stampede-owned panes; a repeated `up` reuses recorded panes.
  anchor_view="${LogAnchor:-$OpsAnchor}"
  touch "${PWD}/.herdr-swarm/worklog.log" \
        "${PWD}/.herdr-swarm/troubleshooting.log" \
        "${PWD}/.herdr-swarm/handoff.log"

  view_cell() { # NAME SPLIT_FROM DIRECTION — recorded pane, or a fresh split
    local pane
    pane=$(recorded_pane "$1")
    if pane_present "$pane"; then
      printf '%s\n' "$pane"
      return 0
    fi
    [[ -n "$2" ]] || return 0
    split_pane "$2" "$3" 0.5 "$PWD" || true
  }

  telemetry_name="telemetry-stream-${PROJECT_SLUG}"
  TELEMETRY_PANE=$(view_cell "$telemetry_name" "" "")
  [[ -n "$TELEMETRY_PANE" ]] || TELEMETRY_PANE="$anchor_view"
  herdr pane rename "$TELEMETRY_PANE" telemetry-stream >/dev/null 2>&1 || true
  herdr pane run "$TELEMETRY_PANE" "${PYTHON_BIN} -u '$LIB_DIR/telemetry.py' stream '$SESSION_ID' '${PWD}/.herdr-swarm/traces'" >/dev/null 2>&1 || true
  SEAT_LEDGER+=$(jq -cn --arg n "$telemetry_name" --arg p "$TELEMETRY_PANE" --arg d "$PWD" \
    '{name:$n,kind:"log",pane:$p,worktree_dir:$d,isolated:false,agentless:true}')$'\n'

  supervisor_name="supervisor-${PROJECT_SLUG}"
  _srv_recorded=$(recorded_pane "$supervisor_name")
  SRV_PANE=$(view_cell "$supervisor_name" "$TELEMETRY_PANE" right)
  supervisor_new=0
  if [[ -n "$SRV_PANE" && ( -z "$_srv_recorded" || "$SRV_PANE" != "$_srv_recorded" ) ]]; then
    supervisor_new=1
  fi
  if [[ -n "$SRV_PANE" ]]; then
    herdr pane rename "$SRV_PANE" supervisor >/dev/null 2>&1 || true
    SEAT_LEDGER+=$(jq -cn --arg n "$supervisor_name" --arg p "$SRV_PANE" --arg d "$PWD" \
      '{name:$n,kind:"shell",pane:$p,worktree_dir:$d,isolated:false,agentless:true}')$'\n'
  fi

  worklog_name="worklog-${PROJECT_SLUG}"
  WL_PANE=$(view_cell "$worklog_name" "$TELEMETRY_PANE" down)
  if [[ -n "$WL_PANE" ]]; then
    herdr pane rename "$WL_PANE" worklog >/dev/null 2>&1 || true
    if [[ "$WL_PANE" != "$(recorded_pane "$worklog_name")" ]]; then
      if [[ "${PROXY_ENABLED:-false}" == true ]]; then
        printf -v view_cmd 'tail -n 30 -F %q %q %q' \
          "${PWD}/.herdr-swarm/worklog.log" \
          "${PWD}/.herdr-swarm/troubleshooting.log" \
          "${PWD}/.herdr-swarm/handoff.log"
      else
        printf -v view_cmd 'tail -n 30 -F %q' "${PWD}/.herdr-swarm/worklog.log"
      fi
      herdr pane run "$WL_PANE" "$view_cmd" >/dev/null 2>&1 || warn "worklog pane could not start"
    fi
    SEAT_LEDGER+=$(jq -cn --arg n "$worklog_name" --arg p "$WL_PANE" --arg d "$PWD" \
      '{name:$n,kind:"log",pane:$p,worktree_dir:$d,isolated:false,agentless:true}')$'\n'
  fi

  if [[ "${PROXY_ENABLED:-false}" == true ]]; then
    PROXY_PANE=$(view_cell "proxy-${PROJECT_SLUG}" "$SRV_PANE" down)
    if [[ -n "$PROXY_PANE" ]]; then
      herdr pane rename "$PROXY_PANE" proxy >/dev/null 2>&1 || true
      SEAT_LEDGER+=$(jq -cn --arg n "proxy-${PROJECT_SLUG}" --arg p "$PROXY_PANE" --arg d "$PWD" \
        '{name:$n,kind:"shell",pane:$p,worktree_dir:$d,isolated:false,agentless:true}')$'\n'
    fi
  else
    handoff_name="handoff-${PROJECT_SLUG}"
    HO_PANE=$(view_cell "$handoff_name" "$SRV_PANE" down)
    if [[ -n "$HO_PANE" ]]; then
      herdr pane rename "$HO_PANE" handoff >/dev/null 2>&1 || true
      if [[ "$HO_PANE" != "$(recorded_pane "$handoff_name")" ]]; then
        printf -v view_cmd 'tail -n 30 -F %q %q' \
          "${PWD}/.herdr-swarm/handoff.log" \
          "${PWD}/.herdr-swarm/troubleshooting.log"
        herdr pane run "$HO_PANE" "$view_cmd" >/dev/null 2>&1 || warn "handoff pane could not start"
      fi
      SEAT_LEDGER+=$(jq -cn --arg n "$handoff_name" --arg p "$HO_PANE" --arg d "$PWD" \
        '{name:$n,kind:"log",pane:$p,worktree_dir:$d,isolated:false,agentless:true}')$'\n'
    fi
  fi
else
  # Legacy install config retains its historical service pane and the
  # telemetry stream in the Ops anchor.
  SRV_PANE=$(split_pane "$OpsAnchor" down 0.5 "$PWD") || true
  herdr pane rename "$OpsAnchor" "telemetry-stream" >/dev/null 2>&1 || true
  herdr pane run "$OpsAnchor" "${PYTHON_BIN} -u '$LIB_DIR/telemetry.py' stream '$SESSION_ID' '${PWD}/.herdr-swarm/traces'" >/dev/null 2>&1 || true
fi

# T-LAYOUT-4PANE invariant: no tab holds more than 4 panes (ADR 0011).
if ! enforce_tab_pane_limit "$WS_ID" 4; then
  warn "Tab layout exceeds the 4-pane cap (2×2 grid) — see the layout warnings above"
fi
good "Layout established: Herd (${HerdTab}) · Ops (${OpsTab}) · Logs (${LogTab:-n/a})"

# Durable seat ledger v2 (ADR 0006 §4.B): every seat records where it works
# (worktree_dir + branch). Consumed by swarm_down/verify; written atomically
# (tmp + mv).
mkdir -p "${PWD}/.herdr-swarm"
if [[ -n "$SEAT_LEDGER" ]]; then
  printf '%s' "$SEAT_LEDGER" | jq -s -c --arg ws "$WS_ID" \
    '{version: 2, workspace_id: $ws, seats: .}' \
    > "${PWD}/.herdr-swarm/seats.json.tmp" \
    && mv "${PWD}/.herdr-swarm/seats.json.tmp" "${PWD}/.herdr-swarm/seats.json"
  good "Seat ledger written: ${PWD}/.herdr-swarm/seats.json"
fi

# ──────────────────────────────────────────────────────────────────────────
# Post-Seating Verification (T-010): readiness + brief acknowledgment gate
# The supervisor watch starts only after this gate. intake-hold keeps a
# pre-existing watcher from dispatching while checks are still running.
# ──────────────────────────────────────────────────────────────────────────

if swarm_verify_seats "$PWD"; then
  good "All seats verified ready"
else
  warn "One or more seats failed readiness verification"
  # A configured critical seat that never seated is a launch failure in
  # every mode, including auto-queue. Mode a used to recheck only two
  # seat names and could report ready while another critical seat was absent.
  if [[ -n "${SWARM_MISSING_CRITICAL:-}" ]]; then
    printf '  %s✖ FATAL: critical seats missing from the herd: %s%s\n' "$RED" "$SWARM_MISSING_CRITICAL" "$RESET" >&2
    printf '    %sFix: check these seats provider chains (stampede doctor) and re-run up.%s\n' "$RESET" "$RESET" >&2
    exit 1
  elif [[ "$MODE" == "a" ]]; then
    # Auto-queue also fails closed when a seated critical seat is not ready.
    critical_fail=0
    # shellcheck disable=SC2086  # critical seat names are slug tokens
    for critical_seat in ${SWARM_CRITICAL_SEATS:-}; do
      cpane=$(jq -r --arg n "$critical_seat" '.seats[]? | select(.name == $n) | .pane // empty' \
        "${PWD}/.herdr-swarm/seats.json" 2>/dev/null) || cpane=""
      ckind=$(jq -r --arg n "$critical_seat" '.seats[]? | select(.name == $n) | .kind // empty' \
        "${PWD}/.herdr-swarm/seats.json" 2>/dev/null) || ckind=""
      if ! seat_wait_ready "$critical_seat" "$cpane" 2000 "$ckind"; then
        bad "Critical seat not ready: ${critical_seat}"
        critical_fail=1
      fi
    done
    if (( critical_fail )); then
      printf '  %s✖ FATAL: auto-queue requires verified critical seats. Re-run seating or investigate panes.%s\n' "$RED" "$RESET" >&2
      exit 1
    fi
    note "Critical seats ready — continuing despite non-critical seat failures"
  else
    note "Continuing (non-autonomous mode) — investigate failed seats before dispatching work"
  fi
fi
rm -f "${PWD}/.herdr-swarm/intake-hold"
supervisor_pid=""
[[ -f "${PWD}/.herdr-swarm/supervisor.pid" ]] && supervisor_pid=$(cat "${PWD}/.herdr-swarm/supervisor.pid" 2>/dev/null || true)
if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 && -n "${SRV_PANE:-}" ]] \
   && { [[ "${supervisor_new:-0}" == 1 ]] || [[ ! "$supervisor_pid" =~ ^[0-9]+$ ]] || ! kill -0 "$supervisor_pid" 2>/dev/null; }; then
  printf -v supervisor_cmd 'REPO_DIR=%q STATE_DIR=%q bash %q watch' \
    "$PWD" "${PWD}/.herdr-swarm" "$SCRIPT_DIR/loop-bot-herd.sh"
  herdr pane run "$SRV_PANE" "$supervisor_cmd" >/dev/null 2>&1 \
    || warn "Supervisor could not start; run loop-bot-herd.sh watch manually"
fi
if [[ -n "${SWARM_MISSING_SEATS:-}" ]]; then
  warn "Non-critical seats missing (named in the swarm_ready event): ${SWARM_MISSING_SEATS}"
fi

# Telemetry: swarm-ready lifecycle event (streams live into the Ops pane).
# D4: seats missing from the ledger ride the payload — a swarm that seated
# partially must never report itself uniformly healthy.
TRACE_DIR_PATH="${PWD}/.herdr-swarm/traces"
mkdir -p "$TRACE_DIR_PATH"
_missing_json='[]'
if [[ -n "${SWARM_MISSING_SEATS:-}" ]]; then
  # shellcheck disable=SC2086  # intentional word splitting over the name list
  _missing_json=$(printf '%s\n' $SWARM_MISSING_SEATS | jq -Rsc 'split("\n") | map(select(length > 0))')
fi
_ready_payload=$(jq -cn \
  --arg mode "$MODE" --arg slug "$PROJECT_SLUG" --arg repo "${REPO:-none}" \
  --argjson seats "$(jq '.seats | length' "${PWD}/.herdr-swarm/seats.json" 2>/dev/null || echo 0)" \
  --argjson missing "$_missing_json" \
  '{action:"swarm_ready", mode:$mode, slug:$slug, repo:$repo, seats:$seats, missing_seats:$missing,
    summary:("swarm seated+verified (mode=" + $mode + ", seats=" + ($seats|tostring) + ")" +
      (if ($missing|length) > 0 then " — MISSING: " + ($missing|join(",")) else "" end))}')
"$PYTHON_BIN" "$LIB_DIR/telemetry.py" log "$SESSION_ID" swarm.lifecycle "$LOOPER_AGENT" - "$_ready_payload" \
  --trace-dir "$TRACE_DIR_PATH" >/dev/null 2>&1 || true
good "Telemetry session: ${SESSION_ID} → ${TRACE_DIR_PATH}"

# Optional routing proxy in the Ops pane — ONLY when [proxy] enabled = true in
# swarm.config.toml. Health URL, serve command, and endpoint come from the
# config; a universal target repo never gets a proxy launch by default (no
# hardcoded localhost fallbacks — DOG-7).
if [[ "${PROXY_ENABLED:-false}" == "true" ]]; then
  if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
    SRV_PANE="${PROXY_PANE:-}"
  fi
  if [[ -n "${PROXY_HEALTH_URL:-}" ]] && curl -sf --max-time 2 "$PROXY_HEALTH_URL" >/dev/null 2>&1; then
    good "Routing proxy already healthy"
  elif [[ -n "${PROXY_SERVE_CMD:-}" ]]; then
    step "Starting routing proxy (${PROXY_ENDPOINT:-unconfigured})..."
    herdr pane run "$SRV_PANE" "$PROXY_SERVE_CMD" >/dev/null 2>&1 || true
  else
    warn "[proxy] enabled but no serve_cmd configured — skipping proxy launch"
  fi
fi

# ──────────────────────────────────────────────────────────────────────────
# Kickoff Execution
# ──────────────────────────────────────────────────────────────────────────

printf '\n%s▸ Dispatching Kickoff%s\n' "$BOLD" "$RESET"

case "$MODE" in
  w)
    step "Focusing arch for Wayfinder Chartering pass..."
    herdr agent focus "$ARCH_AGENT" >/dev/null 2>&1 || true
    herdr agent prompt "$ARCH_AGENT" "MILESTONE CHARTER: Chart milestone map for '${MILESTONE}' on repo ${REPO}. Follow your seat brief." >/dev/null 2>&1 || warn "herdr agent prompt to $ARCH_AGENT failed (rc=$?) — kickoff NOT delivered"
    good "Arch is ready for your input in the Herd tab"
    ;;
  b)
    step "Focusing arch for Brainstorming & PRD breakdown..."
    herdr agent focus "$ARCH_AGENT" >/dev/null 2>&1 || true
    herdr agent prompt "$ARCH_AGENT" "BRAINSTORM: Direction -> Design -> PRD -> Tickets for '${MILESTONE}'. Follow your seat brief." >/dev/null 2>&1 || warn "herdr agent prompt to $ARCH_AGENT failed (rc=$?) — kickoff NOT delivered"
    good "Arch is ready for brainstorming in the Herd tab"
    ;;
  r)
    if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]] || [[ "$(config_get attention.bounded_looper false "$CONFIG_FILE")" == true ]]; then
      step "Activating Bounded Looper on Map #${MAP_NUM}..."
      printf '%s\n' "$MAP_NUM" > "${PWD}/.herdr-swarm/active-map"
      next_t=$("$PYTHON_BIN" "$LIB_DIR/attention.py" next "$PWD" 2>/dev/null || true)
      if [[ -n "$next_t" ]]; then
        good "Map #${MAP_NUM} active in bounded mode — next unticked: #${next_t}"
      else
        good "Map #${MAP_NUM} active in bounded mode"
      fi
    else
      step "Kicking Looper on Map #${MAP_NUM}..."
      herdr agent prompt "$LOOPER_AGENT" "KICKOFF: Work Wayfinder Map #${MAP_NUM} on ${REPO} per your seat brief — drain the frontier in map order until closed, then run milestone closeout and report." >/dev/null 2>&1 || warn "herdr agent prompt to $LOOPER_AGENT failed (rc=$?) — kickoff NOT delivered"
      herdr agent focus "$LOOPER_AGENT" >/dev/null 2>&1 || true
      good "Looper is active on Map #${MAP_NUM}"
    fi
    ;;
  a)
    rm -f "${PWD}/.herdr-swarm/active-map"
    if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]] || [[ "$(config_get attention.bounded_looper false "$CONFIG_FILE")" == true ]]; then
      good "Bounded supervisor will inspect loop:ready tickets on its next pass"
    else
      step "Kicking Looper in autonomous queue mode..."
      herdr agent prompt "$LOOPER_AGENT" "KICKOFF: Autonomous queue mode on ${REPO} — pull open unblocked tickets in order, execute through arch/docs/gh, verify with '${TEST_CMD}', and report when queue is empty." >/dev/null 2>&1 || warn "herdr agent prompt to $LOOPER_AGENT failed (rc=$?) — kickoff NOT delivered"
      herdr agent focus "$LOOPER_AGENT" >/dev/null 2>&1 || true
      good "Looper is active in autonomous mode"
    fi
    ;;
  s)
    good "Swarm is seated and idle. Ready for manual prompts."
    ;;
esac

# ──────────────────────────────────────────────────────────────────────────
# Completion
# ──────────────────────────────────────────────────────────────────────────

printf '\n%s%s✓ Swarm Setup Complete%s\n' "$BOLD" "$GREEN" "$RESET"

# LOOPER-1 D3: the intake-stop notice lives in worklog.log where nobody
# looks — surface the suite-gate state in the up summary itself (mirrors
# the loop-bot-herd.sh frontier_drain gate condition).
_suite_gate_state=$(jq -r 'if has("suite_gate") then (.suite_gate | tostring) else "true" end' \
  "${PWD}/.herdr-swarm/control.json" 2>/dev/null || printf 'true')
if [[ "$_suite_gate_state" != "true" ]] || ! test_cmd_is_runnable "${TEST_CMD:-}"; then
  printf '\n%s%s⚠ SUITE GATE UNAVAILABLE — ticket intake is STOPPED.%s\n' "$BOLD" "$YELLOW" "$RESET"
  printf '  %sTest Cmd: %s · gate: %s%s\n' "$YELLOW" "${TEST_CMD:-<unset>}" "$_suite_gate_state" "$RESET"
  printf '  %sFix: set a runnable TEST_CMD in %s/.herdr-swarm/profile.env and re-run stampede gate-on.%s\n' "$YELLOW" "$PWD" "$RESET"
fi
if (( EXTERNAL )); then
  say "Attach to the swarm session via:"
  printf '  %s%sherdr%s\n\n' "$BOLD" "$CYAN" "$RESET"
else
  say "Swarm active in tabs: 'herd' (looper, pm, arch) · 'ops' (docs, gh, reviewer, helper) · 'logs' (telemetry, supervisor, worklog, handoff)"
fi
say "Live telemetry: Logs tab 'telemetry-stream' pane"
say "Telemetry traces: ${PWD}/.herdr-swarm/traces/"
