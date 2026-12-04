#!/usr/bin/env bash
#
# loop-bot-herd — the swarm's supervisor loop.
#
# Not another kickoff wizard (herdr-loop-swarm.sh owns seating);
# this is the long-running watcher that makes the swarm self-tending:
#
#   watch      poll loop: herd health, verdict harvest, suite gate,
#              credit/quota probes, unpushed watchdog, optional frontier drain
#   once       a single pass (cron-able)
#   status     one-shot readout, no side effects
#   dispatch   file-based brief delegation (nonce channel, no inline mangling)
#   pause/resume  toggle the loop's actions without killing it
#
# Human gates preserved by design: it never pushes, never answers worker
# dialogs, never force-closes issues, and frontier-drain is OFF by default
# (the looper stays the dispatcher unless you flip it on).
#
# Channel protocol (lesson from #215/#216): every dispatch gets a nonce
# output file; briefs travel as file paths, never inline text.

set -euo pipefail

# ── project binding ────────────────────────────────────────────────────────
# The supervisor is project-agnostic: REPO_DIR defaults to the invocation
# directory; REPO / TEST_CMD come from the project's rendered profile; seats
# come from the swarm distribution's swarm.config.toml; ALL session state
# lives inside <REPO_DIR>/.herdr-swarm/ (portable, teardown-aware).
REPO_DIR="${REPO_DIR:-$PWD}"
if [[ -f "${REPO_DIR}/swarm.config.toml" ]]; then
  export STAMPEDE_CONFIG_FILE="${REPO_DIR}/swarm.config.toml"
fi
STATE_DIR="${STATE_DIR:-${REPO_DIR}/.herdr-swarm}"
CONTROL="$STATE_DIR/control.json"
SESSION_LOG="$STATE_DIR/session-verdicts.jsonl"
CHANNEL_DIR="${STATE_DIR}/channel"
# QUOTA-2: reviewer dispatches deferred during agy account exhaustion live
# here, one JSON record each, until the retry pass drains them on clear.
QUOTA_DEFER_FILE="${STATE_DIR}/quota-deferred.jsonl"
POLL_S="${POLL_S:-30}"
UNPUSHED_NUDGE_S=$((60 * 60))       # one unpushed reminder per hour
CREDIT_WARN_USD="${CREDIT_WARN_USD:-1.00}"
SUITE_TIMEOUT_S="${SUITE_TIMEOUT_S:-300}"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$SCRIPT_DIR/lib/common.sh"

# HASH-1: tamper-evident verdict rows. Every record appended to
# $SESSION_LOG embeds the supervising host + pid; rows backed by an actual
# gate run also embed a sha256 over that run's gate-log bytes, binding the
# claim to its evidence. Legacy rows (no fields) keep parsing — readers use
# `.gate_log_sha256 // empty`-style access.
_verdict_evidence() { # [GATE_LOG] → JSON fragment for the row tail
  local frag="" d
  frag="\"host\": \"$(evidence_host)\", \"pid\": $$"
  if [[ -n "${1:-}" ]]; then
    d=$(evidence_sha256 "$1") || d=""
    [[ -n "$d" ]] && frag+=", \"gate_log_sha256\": \"$d\""
  fi
  printf '%s' "$frag"
}

# shellcheck disable=SC1091  # tomllib-capable interpreter (DOG-1)
source "$SCRIPT_DIR/lib/pyenv.sh"
resolve_python
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$SCRIPT_DIR/lib/profile.sh"
# shellcheck disable=SC1091  # dynamically resolved sibling libs
source "$SCRIPT_DIR/lib/config.sh"
# The arbiter is governance: it loads from the orchestrator (SCRIPT_DIR),
# never from the target tree under REPO_DIR. A supervisor install without
# its arbiter is broken — fail loudly before anything runs, and never fall
# back to a target-local copy (DOG-13).
if [[ ! -f "$SCRIPT_DIR/lib/arbiter.sh" ]]; then
  printf 'loop-bot-herd: FATAL — arbiter missing from orchestrator: %s/lib/arbiter.sh\n' "$SCRIPT_DIR" >&2
  printf 'loop-bot-herd: refusing to run; the target tree is never a fallback arbiter source\n' >&2
  exit 1
fi
# shellcheck disable=SC1091  # dynamically resolved sibling lib (arbiter enqueue at reap)
source "$SCRIPT_DIR/lib/arbiter.sh"
# Partition + leases are governance too (DOG-16): dispatch gates on them.
# Same rule as the arbiter — loaded from the orchestrator, never from the
# target tree; a supervisor without its partition lib is broken.
if [[ ! -f "$SCRIPT_DIR/lib/partition.sh" ]]; then
  printf 'loop-bot-herd: FATAL — partition missing from orchestrator: %s/lib/partition.sh\n' "$SCRIPT_DIR" >&2
  printf 'loop-bot-herd: refusing to run; the target tree is never a fallback partition source\n' >&2
  exit 1
fi
# shellcheck disable=SC1091  # dynamically resolved sibling lib (dispatch guard + release pass)
source "$SCRIPT_DIR/lib/partition.sh"

# Review loop state machine (REV-5): the supervisor executes the machine
# directives that lib/lifecycle.sh emits. Same orchestrator-root rule as
# the arbiter and partition libs.
if [[ ! -f "$SCRIPT_DIR/lib/lifecycle.sh" ]]; then
  printf 'loop-bot-herd: FATAL — lifecycle lib missing from orchestrator: %s/lib/lifecycle.sh\n' "$SCRIPT_DIR" >&2
  exit 1
fi
# shellcheck disable=SC1091  # dynamically resolved sibling lib (review loop)
source "$SCRIPT_DIR/lib/lifecycle.sh"
# shellcheck disable=SC1091  # headless subprocess harness (HEADLESS-3/4):
# headless_spawn/status/kill and the logs/<seat>.log convention the headless
# harvest seam reads from. Pane mode never calls into it.
source "$SCRIPT_DIR/lib/headless.sh"
# shellcheck disable=SC1091  # read-only quota probing (PUB-9/QUOTA-1): the
# supervisor consults quota_probe_kind before dispatching to agy seats (QUOTA-2).
source "$SCRIPT_DIR/lib/quota.sh"

# Project profile (rendered by the launcher's ensure_profile pass)
PROFILE_ENV="${REPO_DIR}/.herdr-swarm/profile.env"
REPO=$(read_profile_var "REPO" "$PROFILE_ENV")
TEST_CMD=$(read_profile_var "TEST_CMD" "$PROFILE_ENV")

# Namespaced seat roster from swarm.config.toml (Herdr's agent registry is
# server-global, so seat names carry the project slug)
slug_source="${REPO:-}"
if [[ -z "$slug_source" || "$slug_source" == "none" ]]; then
  slug_source=$(basename "$REPO_DIR")
fi
PROJECT_SLUG=$(config_project_slug "$DEFAULT_CONFIG" "$slug_source")
config_env=$(config_dump_env "$PROJECT_SLUG")
eval "$config_env"

EXPECTED_SEATS=()
for seat_key in $SEAT_KEYS; do
  [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 && "$seat_key" == looper ]] && continue
  name_var="SEAT_NAME_${seat_key}"
  EXPECTED_SEATS+=("${!name_var}")
done

# ── asynchronous gate engine (ADR 0013) ────────────────────────────────────
# gate_concurrency: [fanout] config > env override; default 2; clamped 1–8;
# 0 = legacy inline gating (config-level rollback path).
GATE_CONCURRENCY="${GATE_CONCURRENCY:-${FANOUT_GATE_CONCURRENCY:-2}}"
case "$GATE_CONCURRENCY" in
  ''|*[!0-9]*) GATE_CONCURRENCY=2 ;;
esac
if (( GATE_CONCURRENCY > 8 )); then GATE_CONCURRENCY=8; fi

# Telemetry session (stable per project; shared with the launcher's Ops stream)
SESSION_ID=$(telemetry_session_id "$STATE_DIR")

# Color setup (REV-5 hardening): a tty with a dumb/unknown TERM makes tput
# exit non-zero — an unguarded assignment is a set -e kill in exactly the
# interactive sessions that need the daemon most. Guard the color count,
# and every capture is failure-tolerant.
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || printf '0')" -ge 8 ]]; then
  DIM=$(tput dim 2>/dev/null || true); RESET=$(tput sgr0 2>/dev/null || true)
  GREEN=$(tput setaf 2 2>/dev/null || true); YELLOW=$(tput setaf 3 2>/dev/null || true)
  RED=$(tput setaf 1 2>/dev/null || true); BLUE=$(tput setaf 4 2>/dev/null || true)
else
  DIM=""; RESET=""; GREEN=""; YELLOW=""; RED=""; BLUE=""
fi

log()  { printf '%s[%s]%s %s\n' "$DIM" "$(date '+%H:%M:%S')" "$RESET" "$1"; }
ok()   { log "${GREEN}✓${RESET} $1"; }
warn() { log "${YELLOW}⚠${RESET} $1"; }
bad()  { log "${RED}✗${RESET} $1"; }
note() { log "${DIM}•${RESET} $1"; }
step() { log "${BLUE}▸${RESET} $1"; }

# HERDR-5 / ADR 0017: notify, don't hope. Human-visible supervisor alerts
# additionally emit a native OS notification when running inside Herdr.
# Fire-and-forget — a notification failure must never fail a supervisor
# pass. The capability is probed once per process; outside Herdr or on a
# probe-absent herdr this degrades to a single debug line and every alert
# stays on the durable channels (trace stream + logs) as before.
_sup_notify() { # TITLE DETAIL
  if [[ -z "${_HERDR_NOTIFY_MODE:-}" ]]; then
    if [[ "${HERDR_ENV:-}" != "1" ]]; then
      _HERDR_NOTIFY_MODE="outside-herdr"
    elif ! command -v herdr >/dev/null 2>&1; then
      _HERDR_NOTIFY_MODE="herdr-missing"
    elif herdr notification --help >/dev/null 2>&1; then
      _HERDR_NOTIFY_MODE="on"
    else
      _HERDR_NOTIFY_MODE="unsupported"
    fi
    if [[ "$_HERDR_NOTIFY_MODE" != "on" ]]; then
      note "notify: native notifications unavailable (${_HERDR_NOTIFY_MODE}) — alerts stay on the trace stream"
    fi
  fi
  [[ "$_HERDR_NOTIFY_MODE" == "on" ]] || return 0
  herdr notification show "[stampede:${PROJECT_SLUG}] $1" --body "$2" >/dev/null 2>&1 || true
}

mkdir -p "$STATE_DIR" "$CHANNEL_DIR"

# ---- control file --------------------------------------------------------
# {"paused": false, "frontier_drain": false, "suite_gate": true}
ctl_get() {
  [[ -f "$CONTROL" ]] || printf '{"paused": false, "frontier_drain": false, "suite_gate": true}' > "$CONTROL"
  jq -r ".$1 // false" "$CONTROL" 2>/dev/null || echo false
}
ctl_set() { # key value(json bool)
  [[ -f "$CONTROL" ]] || printf '{"paused": false, "frontier_drain": false, "suite_gate": true}' > "$CONTROL"
  tmp=$(mktemp); jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "$CONTROL" > "$tmp" && mv "$tmp" "$CONTROL"
}

# ---- 1. herd health ------------------------------------------------------
health_pass() {
  local listing alive=0 status ticket tickets marker
  listing=$(herdr agent list 2>/dev/null || echo '{}')
  for seat in "${EXPECTED_SEATS[@]}"; do
    status=$(jq -r --arg seat "$seat" '.result.agents[]? | select(.name == $seat) | .agent_status // .state // "unknown"' <<<"$listing" 2>/dev/null | head -n1)
    if [[ -n "$status" ]]; then
      alive=$((alive + 1))
      if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 && "$status" == blocked ]]; then
        tickets=$(jq -r --arg seat "$seat" '.leases[]? | select(.seat == $seat) | .ticket' \
          "$STATE_DIR/leases.json" 2>/dev/null || true)
        marker="$STATE_DIR/blocked-unmapped-${seat}"
        if [[ -z "$tickets" && ! -f "$marker" ]]; then
          looper_notice "Herdr reports $seat blocked without an active ticket lease; human: inspect the agent pane."
          _sup_notify "worker blocked" "$seat is blocked without a ticket lease; inspect its pane"
          touch "$marker"
        fi
        while IFS= read -r ticket; do
          [[ -n "$ticket" ]] || continue
          attention_event blocked "$ticket" "Herdr reports $seat blocked" "$seat" || true
        done <<<"$tickets"
      elif [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
        rm -f "$STATE_DIR/blocked-unmapped-${seat}"
      fi
    else
      warn "seat absent: $seat (briefs/ has its brief; ./herdr-loop-swarm.sh up <target-dir> re-seats it)"
    fi
  done
  if (( alive == ${#EXPECTED_SEATS[@]} )); then
    ok "herd healthy (${alive}/${#EXPECTED_SEATS[@]} seats)"
  else
    warn "herd partial: ${alive}/${#EXPECTED_SEATS[@]}"
  fi
  if [[ "${CONFIG_BOUNDED_LOOPER:-0}" != 1 ]]; then
    if curl -sf --max-time 3 http://localhost:11434/api/tags >/dev/null 2>&1; then
      : # ollama up — say nothing unless it's down (quiet loop)
    else
      warn "ollama not answering on :11434 — local tiers unavailable"
    fi
  fi
}

# ---- 2. verdict harvest + suite gate -------------------------------------
# ARCH DONE lines are the herd's completion protocol. Dedup is (ticket, sha):
# an identical code state is never re-gated, while a RED ticket re-verdicted
# at a NEW commit sha is re-evaluated through the suite gate. ONLY a green
# gate permanently retires a ticket; stale/invalidated/unresolvable records
# never block a later re-verdict at the same sha (P2-3).

# resolve_seat_gate SEAT → sets GATE_DIR, GATE_BRANCH, GATE_ISOLATED.
# Ledger-first (seats.json v2, read fresh every pass). Isolated seats whose
# worktree is missing or on the wrong branch return 1 — NEVER fall back to
# the root (that would gate the wrong tree and false-green it).
resolve_seat_gate() {
  local seat="$1"
  local ledger="${STATE_DIR}/seats.json"
  local rec
  GATE_DIR="$REPO_DIR"; GATE_BRANCH=""; GATE_ISOLATED=false
  [[ -f "$ledger" ]] || return 0
  rec=$(jq -c --arg s "$seat" '.seats[]? | select(.name == $s)' "$ledger" 2>/dev/null | head -n1)
  [[ -n "$rec" ]] || return 0
  # SUPER-1: the ledger has carried both shapes — boolean true (headless CLI,
  # test fixtures) and integer 1 (the launcher's argjson emission) — while
  # every consumer compared against "true". Normalize once, here: true / 1 /
  # "1" / "true" (any case) are isolated; everything else is not.
  GATE_ISOLATED=$(jq -r '
    (.isolated // false) |
    if . == true or . == 1 or (. == "1") or ((. | tostring | ascii_downcase) == "true") then "true" else "false" end
  ' <<<"$rec")
  GATE_BRANCH=$(jq -r '.branch // empty' <<<"$rec")
  if [[ "$GATE_ISOLATED" == "true" ]]; then
    GATE_DIR=$(jq -r '.worktree_dir // empty' <<<"$rec")
    [[ -n "$GATE_DIR" && -d "$GATE_DIR" ]] || return 1
    [[ "$(git -C "$GATE_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)" == "$GATE_BRANCH" ]] || return 1
  else
    GATE_DIR=$(jq -r --arg d "$REPO_DIR" '.worktree_dir // $d' <<<"$rec")
  fi
  return 0
}

# gate_tree_matches GATE_DIR SHA → 0 when HEAD == sha and tree is pristine
# (porcelain includes untracked files — an untracked *_test.py would be
# collected by the runner, so it counts as drift).

# ── async gate job engine (ADR 0013: durable jobs, bounded, non-blocking) ──
# Job records:   ${STATE_DIR}/gates/<seat>-<sha7>.job  (atomic tmp+mv, pid inside)
# Completion:    <job>.rc written atomically by the job itself — the ONLY
#                completion signal; a half-written rc is impossible.
# Logs:          ${STATE_DIR}/gate-logs/<seat>-<sha7>.log (kept after reap)
# Crash rule:    dead pid without rc = discarded, re-harvested next pass.
#                NEVER inferred green.
# bash 3.2 safe: no wait -n, no associative arrays — file polling only.

gate_spawn() { # SEAT TICKET SHA GATE_DIR VERDICT_LINE ISOLATED
  local seat="$1" ticket="$2" sha="$3" dir="$4" vline="$5" isolated="${6:-false}"
  # SUPER-1: accept any isolated shape the callers carry (boolean true,
  # integer 1, "true"/"1" strings) and record a clean JSON boolean in the
  # job metadata — reap compares against true.
  local iso_bool=false
  case "$isolated" in
    true|1|[Tt]rue|TRUE) iso_bool=true ;;
  esac
  local jid="${seat}-${sha:0:7}"
  local jdir="${STATE_DIR}/gates"
  local jlog="${STATE_DIR}/gate-logs/${jid}.log"
  local jrc="${jdir}/${jid}.rc"
  mkdir -p "$jdir" "${STATE_DIR}/gate-logs" "${STATE_DIR}/gate-tmp/${seat}"
  # With no way to bound the run the job would exit 127 and be reaped as RED,
  # condemning a tree that was never measured (DOG-15). Spawn nothing: the
  # verdict stays unharvested and is retried next pass.
  if ! resolve_gate_timeout; then
    bad "gate NOT run for #${ticket} @ ${sha} — no runnable timeout(1) and no Python for lib/gate_timeout.py; verdict deferred, not RED"
    return 0
  fi
  (
    set +e
    if ! cd "$dir" 2>/dev/null; then
      printf '127' > "${jrc}.tmp" && mv "${jrc}.tmp" "$jrc"
      exit 0
    fi
    gate_exec . "${STATE_DIR}/gate-tmp/${seat}" "$SUITE_TIMEOUT_S" "$TEST_CMD" "$PROFILE_ENV" > "$jlog" 2>&1
    local rc=$?
    printf '%s' "$rc" > "${jrc}.tmp" && mv "${jrc}.tmp" "$jrc"
  ) >/dev/null 2>&1 &
  local gpid=$!
  jq -cn --arg s "$seat" --arg t "$ticket" --arg sha "$sha" --arg d "$dir" \
    --arg st "$(date -u +%FT%TZ)" --argjson pid "$gpid" --arg v "$vline" --argjson iso "$iso_bool" \
    '{version: 1, seat: $s, ticket: ($t|tostring), sha: $sha, dir: $d, start_time: $st,
      pid: $pid, isolated: $iso, verdict_line: $v}' \
    > "${jdir}/${jid}.job.tmp" && mv "${jdir}/${jid}.job.tmp" "${jdir}/${jid}.job"
  log "gate job spawned: ${jid} (pid ${gpid}, cap ${GATE_CONCURRENCY})"
}

# running jobs = .job files whose .rc has not landed yet
gate_running_count() {
  local j n=0
  for j in "$STATE_DIR"/gates/*.job; do
    [[ -e "$j" ]] || continue
    [[ -f "${j%.job}.rc" ]] || n=$((n + 1))
  done
  printf '%s' "$n"
}

# one job per (ticket, sha): a duplicate verdict line never double-spawns
gate_job_running() { # TICKET SHA
  local j
  for j in "$STATE_DIR"/gates/*.job; do
    [[ -e "$j" ]] || continue
    jq -e --arg t "$1" --arg s "$2" '(.ticket | tostring) == $t and .sha == $s' "$j" >/dev/null 2>&1 && return 0
  done
  return 1
}

# Non-blocking reap: for every finished job, post-check drift → verdict
# record → telemetry → (green && isolated) arbiter_enqueue → cleanup.
# Both execution modes continue through exactly the same review policy.
_gate_base() { # SHA → where the worker branched: the integration line, else the base checkout
  git -C "$REPO_DIR" merge-base "$1" "refs/heads/swarm/${PROJECT_SLUG}/integration" 2>/dev/null \
    || git -C "$REPO_DIR" merge-base "$1" HEAD 2>/dev/null
}

# A RED the base also fails is not the worker's to fix; once per base sha.
_base_is_red() { # SHA → 0 when the merge-base fails the suite too
  local base rcf wt rc=0 base_log
  base=$(_gate_base "$1") || return 1
  [[ "$base" != "$(git -C "$REPO_DIR" rev-parse "$1" 2>/dev/null)" ]] || return 1
  rcf="${STATE_DIR}/base-gates/${base}.rc"
  if [[ ! -f "$rcf" ]]; then
    resolve_gate_timeout || return 1
    wt="${STATE_DIR}/base-gates/wt-${base:0:12}"
    mkdir -p "${STATE_DIR}/base-gates" "${STATE_DIR}/gate-tmp/base" "${STATE_DIR}/gate-logs"
    git -C "$REPO_DIR" worktree add -q --detach "$wt" "$base" >/dev/null 2>&1 || return 1
    gate_exec "$wt" "${STATE_DIR}/gate-tmp/base" "$SUITE_TIMEOUT_S" "$TEST_CMD" "$PROFILE_ENV" \
      >"${STATE_DIR}/gate-logs/base-${base:0:12}.log" 2>&1 || rc=$?
    git -C "$REPO_DIR" worktree remove "$wt" >/dev/null 2>&1 || warn "base gate worktree $wt left in place (not clean)"
    printf '%s' "$rc" > "$rcf"
  fi
  # 126/127: the base cannot run the suite at all, which attributes nothing.
  # Ubuntu /bin/sh is dash, and a missing script is exit 2 ("cannot open" /
  # "Can't open"), not 127. A suite that actually ran and failed can also
  # exit 2, so that code counts only when the log says the script never opened.
  base_log="${STATE_DIR}/gate-logs/base-${base:0:12}.log"
  # 124 (timeout) and 128+ (killed) are load/environment, not a verdict on the
  # base — never attribute, and drop the cached rc so the next call re-measures.
  local base_rc; base_rc=$(cat "$rcf")
  if [[ "$base_rc" =~ ^[0-9]+$ ]] && (( base_rc == 124 || base_rc >= 128 )); then
    rm -f "$rcf"; return 1
  fi
  case "$base_rc" in
    0|126|127) return 1 ;;
    2)
      # dash reports a missing script on its first line; a later match is suite output.
      if [[ -f "$base_log" ]] && head -n 3 "$base_log" | grep -q -E "cannot open|Can't open"; then
        return 1
      fi
      ;;
  esac
  return 0
}

_base_red_escalate() { # TICKET SHA → 0 when headless dead-lettered it (no human is watching a batch)
  bad "#$1 @ $2 RED, and its base RED too — worker NOT asked to repair; fix the base (log: ${STATE_DIR}/gate-logs/base-*.log)"
  _sup_notify "base RED" "#$1: the base also fails the suite; worker repair loop skipped"
  _headless_active || return 1
  _headless_deadletter "$1" "$2" "suite RED and its base fails too — fix the base"
  return 0
}

_gate_green_continue() { # TICKET SEAT SHA ISOLATED
  local ticket="$1" seat="$2" sha="$3" isolated="$4" rdirs rrc=0 tf owns base
  if tf=$(_partition_ticket_file "$ticket" "$REPO_DIR" 2>/dev/null) \
     && owns=$(sed -nE 's/^owns:[[:space:]]*//p' "$tf" | head -n1) && [[ -n "$owns" ]] \
     && base=$(_gate_base "$sha"); then
    partition_drift_check "$ticket" "$owns" "$base" "$sha" "$REPO_DIR" || true
  fi
  [[ "$isolated" == true ]] || return 0
  rdirs=$(review_loop_on_gate_green "$ticket" "$seat" "$sha" "$STATE_DIR" 2>/dev/null) || rrc=$?
  if (( rrc != 0 )); then
    warn "review loop state machine failed for #$ticket @ ${sha} — NOT enqueued; human evaluation required"
  else
    _review_directives "$rdirs" "$ticket" "$sha"
  fi
}

gate_reap() {
  local job jrc jid meta seat ticket sha dir iso rc_val suite_ok ts gate_log
  for job in "$STATE_DIR"/gates/*.job; do
    [[ -e "$job" ]] || continue
    jrc="${job%.job}.rc"
    [[ -f "$jrc" ]] || continue
    meta=$(cat "$job" 2>/dev/null || true)
    if [[ -z "$meta" ]]; then
      rm -f "$job" "$jrc"
      continue
    fi
    seat=$(jq -r '.seat // empty' <<<"$meta")
    ticket=$(jq -r '.ticket // empty' <<<"$meta")
    sha=$(jq -r '.sha // empty' <<<"$meta")
    dir=$(jq -r '.dir // empty' <<<"$meta")
    # SUPER-1: normalize the job's isolated shape the same way the ledger
    # side does — boolean true or integer 1 are isolated, anything else not.
    iso=$(jq -r '
      (.isolated // false) |
      if . == true or . == 1 or (. == "1") or ((. | tostring | ascii_downcase) == "true") then "true" else "false" end
    ' <<<"$meta")
    [[ -n "$seat" && -n "$ticket" && -n "$sha" && -n "$dir" ]] || { rm -f "$job" "$jrc"; continue; }
    rc_val=$(cat "$jrc" 2>/dev/null || printf '1')
    ts=$(date +%s)
    jid=$(basename "$job" .job)
    gate_log="${STATE_DIR}/gate-logs/${jid}.log"

    if ! gate_tree_matches "$dir" "$sha"; then
      suite_ok="invalidated"; bad "gate job ${jid}: INVALIDATED — tree drifted during the background run"
      if _headless_ceiling_breached "$ticket" 1; then
        suite_ok="dead_letter"
        _headless_deadletter "$ticket" "$sha" "tree drifted during the gate (ceiling reached)"
      else
        worker_feedback "$seat" "$ticket" "$sha" invalidated "LOOP-BOT: suite run for #$ticket @ ${sha} was INVALIDATED — the tree changed during the gate. Re-verdict 'ARCH DONE #$ticket <sha>' from a stable tree."
      fi
    elif [[ "$rc_val" == "0" ]]; then
      suite_ok="green"; ok "gate job ${jid}: GREEN (log: $gate_log)"
      _gate_green_continue "$ticket" "$seat" "$sha" "$iso"
    elif _base_is_red "$sha"; then
      suite_ok="base_red"; _base_red_escalate "$ticket" "$sha" && suite_ok="dead_letter"
    else
      suite_ok="RED"; bad "gate job ${jid}: RED (rc=${rc_val}) — NOT filed; worker must fix (log: $gate_log)"
      if _headless_ceiling_breached "$ticket" 1; then
        suite_ok="dead_letter"
        _headless_deadletter "$ticket" "$sha" "suite RED — re-verdict ceiling reached"
      else
        worker_feedback "$seat" "$ticket" "$sha" red "LOOP-BOT: verdict for #$ticket @ ${sha} harvested but the suite is RED — fix, commit, and re-verdict with the new sha (gate log: $gate_log)."
      fi
    fi

    echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"exit_code\": $rc_val, \"log\": \"$gate_log\", $(_verdict_evidence "$gate_log")}" >> "$SESSION_LOG"
    "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" suite.verdict "$seat" "$ticket" \
      "$(jq -cn --arg s "$suite_ok" --arg sha "$sha" --arg seat "$seat" --arg t "$ticket" \
        '{suite:$s, sha:$sha, summary:("suite " + $s + " @ " + $sha), details:("seat=" + $seat + " ticket=#" + $t)}')" \
      --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
    rm -f "$job" "$jrc"   # conclusive: job done, log kept
  done
}

# Crash recovery (ADR 0013 §D): adopt live pids, discard dead pids without rc.
gate_recover() {
  local job jrc pid
  for job in "$STATE_DIR"/gates/*.job; do
    [[ -e "$job" ]] || continue
    jrc="${job%.job}.rc"
    [[ -f "$jrc" ]] && continue
    pid=$(jq -r '.pid // empty' "$job" 2>/dev/null || true)
    if [[ -n "$pid" && "$pid" != "null" ]] && ! kill -0 "$pid" 2>/dev/null; then
      warn "gate job $(basename "$job" .job): pid ${pid} died without rc — DISCARDED (never assumed green); verdict re-harvests next pass"
      rm -f "$job"
    fi
    # alive → adopted as-is; its rc write still lands and the next reap takes it
  done
}

# ── review loop directive execution (REV-5) ────────────────────────────────
# lib/lifecycle.sh owns state + policy and prints machine directives; this
# is where the supervisor gives them effects: arbiter enqueues, herdr seat
# prompts, and the review telemetry stream. One directive line in, one
# side effect out — nothing here ever decides policy.
# ---- 2d. quota-gated reviewer dispatch (QUOTA-2) ───────────────────────────
# The agy seats share one account; when the reviewer's pane shows the
# account-level quota wall (QUOTA-1's probe: ok:<seconds>s = reached, resets
# in Ns), dispatching burns nothing but patience — defer with a durable
# marker and retry on a later poll cycle. No signal (unknown/error) never
# pauses anything: only a POSITIVE exhaustion signal defers.

_agy_quota_exhausted() { # REVIEWER_SEAT → rc 0 = account exhausted
  local probe
  probe=$(quota_probe_kind agy "$1" 2>/dev/null || true)
  [[ "$probe" =~ ^ok:[0-9]+s$ ]]
}

# REV-FAILOVER-1 (ADR 0018): resolve the configured non-AGY failover
# reviewer. Prints the runtime seat name and returns 0 only when the
# config names a bound seat whose provider chain contains no "agy" (an
# agy target shares the exhausted account and would be walled too — the
# kind check here is the runtime backstop behind config.sh's parse-time
# validation, because tests and operators can inject seat bindings via
# the environment). Unset, unbound, or agy-kind → rc 1: the caller keeps
# QUOTA-2's defer behavior exactly. No hardcoded seat names.
_review_failover_seat() {
  local key="${CONFIG_REVIEW_FAILOVER_SEAT:-}" namevar kindsvar name kinds
  [[ -n "$key" ]] || return 1
  namevar="SEAT_NAME_${key}"
  kindsvar="SEAT_KINDS_${key}"
  name="${!namevar:-}"
  kinds="${!kindsvar:-}"
  [[ -n "$name" ]] || return 1
  if [[ " $kinds " == *" agy "* ]]; then
    warn "review failover: seat '${key}' is agy-kind — ignoring failover config (ADR 0018)"
    return 1
  fi
  printf '%s\n' "$name"
}

# The actual reviewer dispatch, shared by the direct path, the defer path,
# and the retry pass — one voice, one telemetry shape. MODE "failover"
# (REV-FAILOVER-1 / ADR 0018) targets a non-reviewer seat, so the message
# must carry the reviewer contract as a pointer: the rendered reviewer
# brief defines the verdict anchor, evidence file, findings format, and
# round budget; the target's own seat brief does NOT.
_dispatch_reviewer() { # RSEAT TICKET SHA ROUND MAX [MODE]
  local rseat="$1" t="$2" sha="$3" r="$4" m="$5" mode="${6:-primary}"
  if ! review_loop_assign_reviewer "$t" "$sha" "$r" "$rseat" "$STATE_DIR"; then
    warn "review dispatch refused for #$t: independent current reviewer required"
    return 1
  fi
  local msg fo="false" fsuffix=""
  if [[ "$mode" == "failover" ]]; then
    fo="true"
    fsuffix=" [failover: ${rseat}]"
    msg="REVIEW FAILOVER: Review #${t} @ ${sha} (round ${r}/${m}) — primary reviewer quota-walled. Follow the reviewer brief at ${STATE_DIR}/briefs/reviewer.md and emit its REVIEW VERDICT anchor."
  else
    msg="DISPATCH: Review #${t} @ ${sha} (round ${r}/${m}). Follow your seat brief."
  fi
  note "review loop: dispatching reviewer for #$t @ ${sha} (round ${r}/${m})${fsuffix}"
  worker_feedback "$rseat" "$t" "$sha" "review-r${r}" "$msg"
  "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" review.dispatched "$rseat" "$t" \
    "$(jq -cn --arg t "$t" --arg h "$sha" --arg r "$r" --arg fo "$fo" \
      '{ticket:$t, sha:$h, round:($r|tonumber? // 0), failover:($fo == "true"), summary:((if $fo == "true" then "FAILOVER " else "" end) + "review round " + $r + " dispatched for #" + $t)}')" \
    --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
}

_quota_defer_reviewer() { # TICKET SHA ROUND MAX — record the durable marker
  jq -cn --argjson ts "$(date +%s)" --arg t "$1" --arg h "$2" --arg r "$3" --arg m "$4" \
    '{ts: $ts, ticket: $t, sha: $h, round: $r, max: $m}' >> "$QUOTA_DEFER_FILE"
  bad "quota: agy account exhausted — reviewer dispatch for #$1 deferred (marker in quota-deferred.jsonl)"
  _sup_notify "agy quota exhausted" "reviewer dispatch for #$1 @ $2 deferred — auto-retries when the account clears. Standby orchestrator available: bash lib/standby.sh up (FALLBACK-1)"
  "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" review.deferred quota "$1" \
    "$(jq -cn --arg t "$1" --arg h "$2" '{ticket:$t, sha:$h, summary:("reviewer dispatch deferred: agy quota exhausted")}')" \
    --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
}

# Replay every durable marker record through _dispatch_reviewer, then
# remove the marker. One resolution per deferred dispatch (REV-FAILOVER-1:
# retry-to-primary on clear, or failover while walled — never both).
_quota_drain_markers() { # SEAT MODE
  local seat="$1" mode="$2" rec t sha r m pending
  pending=$(mktemp "${QUOTA_DEFER_FILE}.XXXXXX") || return 1
  while IFS= read -r rec; do
    [[ -n "$rec" ]] || continue
    t=$(jq -r '.ticket // empty' <<<"$rec" 2>/dev/null) || continue
    sha=$(jq -r '.sha // empty' <<<"$rec" 2>/dev/null)
    r=$(jq -r '.round // empty' <<<"$rec" 2>/dev/null)
    m=$(jq -r '.max // empty' <<<"$rec" 2>/dev/null)
    [[ -n "$t" && -n "$sha" && -n "$r" && -n "$m" ]] || continue
    if ! _dispatch_reviewer "$seat" "$t" "$sha" "$r" "$m" "$mode"; then
      printf '%s\n' "$rec" >> "$pending"
    fi
  done < "$QUOTA_DEFER_FILE"
  mv "$pending" "$QUOTA_DEFER_FILE"
  [[ -s "$QUOTA_DEFER_FILE" ]] || rm -f "$QUOTA_DEFER_FILE"
}

# Pre-upgrade pending reviews have no sender assignment. Redispatch them;
# quota-deferred reviews already have their own retry path.
_review_recover_assignments() {
  local file="$STATE_DIR/reviews.json" t sha round max
  [[ -f "$file" ]] || return 0
  while IFS=$'\t' read -r t sha round max; do
    if [[ -f "$QUOTA_DEFER_FILE" ]] && jq -e -s --arg t "$t" \
      'any(.[]; .ticket == $t)' "$QUOTA_DEFER_FILE" >/dev/null; then continue; fi
    _review_directives "DISPATCH_REVIEWER ${SEAT_NAME_reviewer:-reviewer} $t $sha $round $max" "$t" "$sha"
  done < <(jq -r '.reviews | to_entries[] | select(.value.state == "awaiting_review" and (.value.reviewer_sha // "") == "")
    | [.key, .value.sha, .value.round, .value.max_rounds] | @tsv' "$file")
}

# Each poll cycle, before anything else dispatches to an agy seat: still
# exhausted → fail the backlog over to a configured non-AGY reviewer
# (REV-FAILOVER-1 / ADR 0018) or, with none resolvable, hold; cleared →
# retry ALL pending dispatches to the primary.
_quota_retry_deferred() {
  [[ -f "$QUOTA_DEFER_FILE" ]] || return 0
  local rseat="${SEAT_NAME_reviewer:-reviewer}" fseat
  if _agy_quota_exhausted "$rseat"; then
    if fseat=$(_review_failover_seat); then
      ok "quota: agy account still exhausted — failing over $(wc -l < "$QUOTA_DEFER_FILE" | tr -d ' ') deferred reviewer dispatch(es) to ${fseat}"
      _quota_drain_markers "$fseat" failover
    else
      note "quota: agy account still exhausted — $(wc -l < "$QUOTA_DEFER_FILE" | tr -d ' ') reviewer dispatch(es) deferred"
    fi
    return 0
  fi
  ok "quota: agy quota cleared — retrying deferred reviewer dispatch(es)"
  _quota_drain_markers "$rseat" primary
}

_review_directives() { # DIRECTIVES-LINES TICKET SHA
  local dirs="$1" ticket="$2" sha="$3" line d0 d1 d2 d3 d4 d5
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    read -r d0 d1 d2 d3 d4 d5 <<<"$line"
    case "$d0" in
      ENQUEUE)
        # d1=ticket d2=seat d3=sha
        if arbiter_enqueue "$d1" "$d2" "$d3" >/dev/null 2>&1; then
          attention_event green "$d1" "$d3" "$d2" || \
            looper_notice "LOOP-BOT: #$d1 @ ${d3} queued for manual arbiter review."
        else
          warn "arbiter enqueue failed for #$d1 @ ${d3}"
        fi
        ;;
      DISPATCH_REVIEWER)
        # d1=reviewer-seat d2=ticket d3=sha d4=round d5=max
        local rseat="${SEAT_NAME_reviewer:-reviewer}" fseat
        # QUOTA-2: a positive exhaustion signal on the shared agy account
        # fails over to the configured non-AGY reviewer (REV-FAILOVER-1 /
        # ADR 0018) — one reviewer per verdict, no dual-active; only when
        # no failover resolves does the durable-marker defer remain. The
        # gate is the probe, not the marker — it applies to every dispatch
        # during the pause window, not just the first.
        if _agy_quota_exhausted "$rseat"; then
          if fseat=$(_review_failover_seat); then
            _dispatch_reviewer "$fseat" "$d2" "$d3" "$d4" "$d5" failover || \
              _quota_defer_reviewer "$d2" "$d3" "$d4" "$d5"
          else
            _quota_defer_reviewer "$d2" "$d3" "$d4" "$d5"
          fi
        else
          _dispatch_reviewer "$rseat" "$d2" "$d3" "$d4" "$d5" || \
            _quota_defer_reviewer "$d2" "$d3" "$d4" "$d5"
        fi
        if [[ "${CONFIG_BOUNDED_LOOPER:-0}" != 1 ]]; then
          looper_notice "LOOP-BOT: filed verdict for #$d2 @ ${d3}; reviewer pending before arbiter."
        fi
        ;;
      DISPATCH_CRITIQUE)
        # d1=impl-seat d2=ticket d3=round d4=max d5=findings-path
        note "review loop: critique round ${d3}/${d4} for #$d2 —> ${d1}"
        worker_feedback "$d1" "$d2" "$sha" "critique-r${d3}" "DISPATCH CRITIQUE: #${d2} round ${d3}/${d4} — see ${d5}"
        "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" review.critique "$d1" "$d2" \
          "$(jq -cn --arg t "$d2" --arg h "$sha" --arg r "$d3" --arg rec "$d1" \
            '{ticket:$t, sha:$h, round:($r|tonumber), recipient:$rec, summary:("critique round " + $r + " for #" + $t + " -> " + $rec)}')" \
          --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
        ;;
      ALERT_BLOCKED)
        # d1=ticket d2=sha d3=round d4=max — fail closed, never enqueued
        bad "review loop: #$d1 @ ${d2} BLOCKED after ${d4} rounds — human review required"
        attention_event blocked "$d1" "review blocked after ${d4} rounds @ ${d2}" || \
          looper_notice "LOOP-BOT: review for #${d1} @ ${d2} BLOCKED after ${d4} rounds — human review required."
        _sup_notify "review BLOCKED" "#$d1 @ ${d2} blocked after ${d4} rounds — human review required"
        # HEADLESS-5 hazard 3: a blocked review is a terminal outcome —
        # dead-letter it so the unattended run's exit code reflects it.
        if _headless_active; then
          _headless_deadletter "$d1" "$d2" "review blocked after ${d4} rounds"
        fi
        ;;
      ALERT_INVALID)
        # d1=ticket d2..=reason (reason may contain spaces)
        local reason="${line#ALERT_INVALID "${d1}" }"
        bad "review loop: invalid review verdict for #${d1}: ${reason}"
        looper_notice "LOOP-BOT: invalid review verdict for #${d1}: ${reason}"
        ;;
      *)
        warn "review loop: unknown directive ignored: $line"
        ;;
    esac
  done <<<"$dirs"
}

# Scan one seat's pane output for REVIEW VERDICT anchors and drive the
# state machine. Scrollback persists across passes, so harvested anchor
# lines are recorded in a seen-file (exact-line key) — one anchor line is
# harvested exactly once; a genuinely new verdict is a new line.
_review_scan_verdicts() { # SEAT PANE-OUTPUT
  local seat="$1" out="$2" line ticket sha verdict round fc fp
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ticket=$(sed -nE 's/^[[:space:]]*REVIEW VERDICT #([A-Za-z0-9_.-]+)[[:space:]]+[0-9a-fA-F]{7,40}[[:space:]]+(PASS|BLOCK)[[:space:]]*$/\1/p' <<<"$line")
    [[ -n "$ticket" ]] || continue
    sha=$(sed -nE 's/^[[:space:]]*REVIEW VERDICT #[A-Za-z0-9_.-]+[[:space:]]+([0-9a-fA-F]{7,40})[[:space:]]+(PASS|BLOCK)[[:space:]]*$/\1/p' <<<"$line")
    verdict=$(sed -nE 's/^[[:space:]]*REVIEW VERDICT #[A-Za-z0-9_.-]+[[:space:]]+[0-9a-fA-F]{7,40}[[:space:]]+(PASS|BLOCK)[[:space:]]*$/\1/p' <<<"$line")
    local seen_key seen_file
    seen_file="${STATE_DIR}/review-verdicts.seen"
    seen_key=$(printf '%s|%s' "$seat" "$line" | cksum | tr -d ' ')
    if [[ -f "$seen_file" ]] && grep -qF "$seen_key" "$seen_file"; then
      continue
    fi

    # Round at verdict time (pre-transition) + findings count from the
    # durable evidence file — measured values, never guesses. Both are
    # defensively normalized to bare non-negative integers (REV-JQ-1): a
    # zero-match `grep -c` prints 0 but exits 1, so `|| printf '0'`
    # concatenates a SECOND 0 onto the count ("0\n0"); a corrupt
    # reviews.json can hand back a non-numeric round. Either fed jq
    # --argjson a parse error and silently dropped the whole telemetry
    # payload — now the payload degrades to 0 instead of dying.
    round=$(jq -r --arg t "$ticket" '.reviews[$t].round // 0' "${STATE_DIR}/reviews.json" 2>/dev/null || printf '0')
    round=$(printf '%s' "$round" | tr -cd '0-9')
    round=${round:-0}
    fp="${STATE_DIR}/reviews/${ticket}-${sha}.md"
    fc=0
    if [[ -f "$fp" ]]; then
      fc=$(grep -cE '^\[(BLOCK|CONCERNS)\]' "$fp" 2>/dev/null || true)
    fi
    fc=$(printf '%s' "$fc" | tr -cd '0-9')
    fc=${fc:-0}

    local dirs rc=0
    dirs=$(review_loop_on_review_verdict "$ticket" "$sha" "$verdict" "$STATE_DIR" "$seat" 2>/dev/null) || rc=$?
    # REV-ALERT-1: the anchor was HARVESTED — a rejected verdict is recorded
    # seen, because scrollback persists and re-alerting the same line every
    # pass (and re-prompting the looper in non-bounded mode) is spam; every
    # rejection is deterministic, and a genuinely new verdict is a new line.
    # The one exception: a ticket awaiting review with NO reviewer assigned
    # yet is repairable (_review_recover_assignments redispatches, and the
    # same pane line must re-harvest once the assignment lands — pinned by
    # the legacy-assignment case below).
    local repairable
    repairable=$(jq -r --arg t "$ticket" \
      '.reviews[$t] // {} | if .state == "awaiting_review" and ((.reviewer // "") == "") then "yes" else "no" end' \
      "$STATE_DIR/reviews.json" 2>/dev/null || printf 'no')
    if (( rc == 0 )) || [[ "$repairable" != "yes" ]]; then
      printf '%s\n' "$seen_key" >> "$seen_file"
    fi
    # REV-FAILOVER-1 / ADR 0018: durably attribute which reviewer seat —
    # primary or failover — delivered this verdict. The telemetry event
    # below already names the seat; this writes it into reviews.json too,
    # guarded on a successful transition so a failed state machine never
    # gains a bare record, and never creating an entry that does not
    # already exist.
    if (( rc != 0 )); then
      _review_directives "$dirs" "$ticket" "$sha"
      continue
    fi
    "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" review.verdict "$seat" "$ticket" \
      "$(jq -cn --arg t "$ticket" --arg h "$sha" --arg v "$verdict" --arg r "$round" --arg f "$fc" \
        '($r|tonumber? // 0) as $rn | ($f|tonumber? // 0) as $fn |
         {ticket:$t, sha:$h, verdict:$v, round:$rn, findings_count:$fn,
          summary:("review " + $v + " for #" + $t + " (round " + ($rn|tostring) + ", " + ($fn|tostring) + " findings)")}')" \
      --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
    _review_directives "$dirs" "$ticket" "$sha"
  done < <(grep -E '^[[:space:]]*REVIEW VERDICT #[A-Za-z0-9_.-]+[[:space:]]+[0-9a-fA-F]{7,40}[[:space:]]+(PASS|BLOCK)[[:space:]]*$' <<<"$out" | tail -n 5)
}

# ---- 2c. headless seams (HEADLESS-4) ---------------------------------------
# In headless mode (HEADLESS_MODE=1) the workers are lib/headless.sh
# subprocesses, not panes: verdicts are scraped from logs/<seat>.log with
# the SAME anchored regexes (the harness's log IS the scrollback
# equivalent), worker feedback is a fresh headless_spawn critique turn —
# there is no PTY to type into; a rejected verdict is a new dispatch
# (REV-2's critique-delivery shape) — and looper-directed notices append to
# a durable file instead of prompting a pane that does not exist (a
# swallowed alert is Hazard 3 of docs/findings/headless-mode-design.md).
# Pane mode (default) behaviour is byte-identical to before: every seam
# falls through to the same herdr call with the same message.

_headless_active() { [[ "${HEADLESS_MODE:-0}" == "1" ]]; }

# One seat's harvestable output: the vendor CLI's redirected stdout/stderr.
# headless_status (lib/headless.sh) contributes liveness context only — the
# harness's own exit-marker line matches neither verdict anchor.
_headless_seat_output() { # SEAT
  local logf="${STATE_DIR}/logs/$1.log"
  [[ -f "$logf" ]] || return 0
  local st
  st=$(headless_status "$1" 2>/dev/null || true)
  note "headless harvest: $1 status: ${st:-untracked}"
  cat "$logf"
}

# Durable looper-channel: without panes there is nothing to prompt.
_headless_notice() { # MESSAGE
  mkdir -p "$STATE_DIR"
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "${STATE_DIR}/headless-notices.log"
}

looper_notice() { # MESSAGE — pane: herdr prompt · headless: durable log
  if _headless_active; then
    _headless_notice "$1"
    return 0
  fi
  if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
    mkdir -p "$STATE_DIR"
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$STATE_DIR/worklog.log"
    return 0
  fi
  herdr agent prompt "${SEAT_NAME_looper:-looper}" "$1" >/dev/null 2>&1 || warn "herdr agent prompt to ${SEAT_NAME_looper:-looper} failed (rc=$?) — message NOT delivered"
}

attention_event() { # KIND TICKET EVIDENCE [SEAT]
  [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]] || return 1
  _headless_active && return 1
  local result
  if result=$("$PYTHON_BIN" "$SCRIPT_DIR/lib/attention.py" event "$REPO_DIR" "$1" "$2" "$3" "${4:-}" 2>&1); then
    note "attention: $result"
    case "$(jq -r '.status // empty' <<<"$result" 2>/dev/null)" in
      paused) _sup_notify "ticket paused" "#$2 needs a human decision; see .herdr-swarm/handoff.log" ;;
      manual_arbiter) _sup_notify "arbiter ready" "#$2 is gated; inspect the receipt and run stampede arbiter <repo> drain manually" ;;
    esac
    return 0
  fi
  warn "attention policy failed for #$2: $result"
  _sup_notify "attention failed" "#$2 requires human review: $result"
  return 1
}

# Ledger (seats.json v2) field for a seat: worktree_dir / kind.
_headless_seat_field() { # SEAT FIELD
  jq -r --arg s "$1" --arg f "$2" \
    '.seats[]? | select(.name == $s) | .[$f] // empty' \
    "${STATE_DIR}/seats.json" 2>/dev/null | head -n1
}

# Machine→worker traffic, one voice: pane mode types into the seat's PTY,
# headless mode spawns a critique turn carrying the same message as a brief
# file pointer (the ADR 0003 rule: pointers, never inlined documents).
worker_feedback() { # SEAT TICKET SHA TAG MESSAGE
  local seat="$1" ticket="$2" sha="$3" tag="$4" msg="$5"
  if ! _headless_active; then
    if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]]; then
      case "$tag" in
        red) attention_event red "$ticket" "$msg" "$seat" || true; return 0 ;;
        invalidated|stale|blocked) attention_event blocked "$ticket" "$msg" "$seat" || true; return 0 ;;
      esac
    fi
    herdr agent prompt "$seat" "$msg" >/dev/null 2>&1 || warn "herdr agent prompt to $seat failed (rc=$?) — message NOT delivered"
    return 0
  fi
  local wt kind brief
  wt=$(_headless_seat_field "$seat" worktree_dir)
  kind=$(_headless_seat_field "$seat" kind)
  if [[ -z "$wt" || ! -d "$wt" ]]; then
    warn "headless feedback for $seat: no worktree in ledger — notice logged only"
    _headless_notice "$msg"
    return 0
  fi
  case "$kind" in opencode|claude|agy) ;; *) kind="opencode" ;; esac
  brief="${STATE_DIR}/briefs/${seat}-${ticket}-${sha}-${tag}.md"
  mkdir -p "${STATE_DIR}/briefs"
  {
    printf 'LOOP-BOT (headless critique turn)\n\n%s\n\n' "$msg"
    printf -- '---\nYou are re-entering your seat on the same worktree and branch.\n'
    printf 'Address the above, commit, and re-verdict by printing the whole line:\n\n'
    printf 'ARCH DONE #%s <new-sha>\n' "$ticket"
  } > "$brief"
  if headless_spawn "$seat" "$brief" "$wt" "$kind" >>"${STATE_DIR}/headless-notices.log" 2>&1; then
    ok "headless: critique turn spawned for $seat — $(basename "$brief")"
  else
    warn "headless: critique spawn refused for $seat (still running?) — notice logged"
    _headless_notice "$msg"
  fi
}

# DEAD_LETTER transition (HEADLESS-5 hazard 1): the re-verdict ceiling
# exists to stop the runaway critique loop, so this NEVER spawns another
# turn — it records the outcome in the session log, drops a durable
# dead-letter entry (hazard 3), releases the ticket's lease (paths re-open),
# and escalates through the durable notice channel.
_headless_deadletter() { # TICKET SHA REASON
  local ticket="$1" sha="$2" reason="$3"
  bad "headless: #$ticket @ ${sha} → DEAD_LETTER — ${reason}"
  echo "{\"ts\": $(date +%s), \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"headless\", \"suite\": \"dead_letter\", \"reason\": \"$reason\", $(_verdict_evidence)}" >> "$SESSION_LOG"
  dead_letter_record "$ticket" "$sha" "$reason" "$SESSION_ID"
  lease_release "$ticket" >/dev/null 2>&1 || true
  looper_notice "LOOP-BOT: #$ticket @ ${sha} moved to DEAD_LETTER (${reason}) — lease released; human evaluation required."
  _sup_notify "DEAD_LETTER" "#$ticket @ ${sha} — ${reason} (lease released; human evaluation required)"
}

# Ceiling judgement for the feedback sites. The inline paths append their
# session record BEFORE branching, the async gate_reap appends it AFTER —
# PENDING=1 accounts for the in-flight outcome there. "Due" means the
# ticket's own conclusive failures (RED/invalidated/stale, recorded +
# pending) have reached [headless] max_verdict_attempts.
_headless_ceiling_breached() { # TICKET [PENDING=0]
  _headless_active || return 1
  local max="${CONFIG_HEADLESS_MAX_ATTEMPTS:-2}" pending="${2:-0}" n
  [[ "$pending" =~ ^[0-9]+$ ]] || pending=0
  n=$(headless_attempt_count "$1" "$SESSION_LOG")
  (( n + pending >= max ))
}

# Green is not final while a critique round is pending or the arbiter handed
# the ticket back: the fix arrives as a NEW sha and must still be gated.
_ticket_reopened() { # TICKET → rc 0 = a re-verdict is expected
  jq -e --arg t "$1" '.reviews[$t].state == "critique_dispatched"' \
    "${STATE_DIR}/reviews.json" >/dev/null 2>&1 && return 0
  jq -e -s --arg t "$1" '[.[] | select((.ticket | tostring) == $t)] | last
    | .status == "conflict" or .status == "integration_red"' \
    "${STATE_DIR}/integration.jsonl" >/dev/null 2>&1
}

harvest_verdicts() {
  local seat out
  # Next-pass eviction (HEADLESS-5 hazard 2): pidfiles of workers that died
  # at their wall clock (or otherwise) must not dangle into this pass.
  if _headless_active; then
    headless_reap
  fi
  for seat in "${EXPECTED_SEATS[@]}"; do
    # HEADLESS-4 read seam: where the output comes from is the ONLY mode
    # difference — same anchored regexes, same dedupe, same gate below.
    if _headless_active; then
      out=$(_headless_seat_output "$seat")
    else
      out=$(herdr agent read "$seat" 2>/dev/null || true)
    fi
    [[ -n "$out" ]] || continue
    # Review lane (REV-5): reviewer seats emit REVIEW VERDICT anchors that
    # drive the review state machine; scanned before ARCH DONE so a pane
    # carrying both shapes is fully processed.
    _review_scan_verdicts "$seat" "$out"
    while IFS= read -r line; do
      local ticket verdict_line ts sha
      verdict_line="$line"
      ticket=$(sed -nE 's/.*ARCH DONE #([A-Za-z0-9_.-]+).*/\1/p' <<<"$verdict_line" | tail -n1)
      [[ -n "$ticket" ]] || continue
      # Commit sha: carried in the verdict line (ARCH DONE #<id> <sha>), else repo HEAD
      sha=$(sed -nE 's/.*ARCH DONE #[A-Za-z0-9_.-]+[[:space:]]+([0-9a-fA-F]{7,40}).*/\1/p' <<<"$verdict_line" | tail -n1)
      [[ -n "$sha" ]] || sha=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo "unknown")
      # REVIEW-SHA-1: canonicalise to the full 40-char form at this one
      # boundary so every downstream record (session-verdicts, reviews.json
      # seed, arbiter queue, trace events) carries a single form. An anchor
      # sha that will not resolve keeps its raw value and fails closed at
      # the commit reality check below.
      if [[ "$sha" != "unknown" ]]; then
        local canon_sha
        canon_sha=$(git -C "$REPO_DIR" rev-parse --verify --quiet "${sha}^{commit}" 2>/dev/null || true)
        [[ -n "$canon_sha" ]] && sha="$canon_sha"
      fi
      ts=$(date +%s)
      if [[ -f "$SESSION_LOG" ]]; then
        # Permanent retire: this ticket already gated GREEN (only green retires).
        # tostring both sides (ARB-STR / REV-5): records mix numeric and string ids.
        if jq -e -s --arg t "$ticket" 'any(.[]; (.ticket | tostring) == $t and .suite == "green")' "$SESSION_LOG" >/dev/null 2>&1 \
           && ! _ticket_reopened "$ticket"; then
          continue
        fi
        # (ticket, sha) dedup: this exact code state was already CONCLUSIVELY
        # evaluated. Drift records (stale/invalidated/unresolvable) are excluded
        # so a cleaned-up re-verdict at the same sha is properly gated.
        if jq -e -s --arg t "$ticket" --arg s "$sha" \
          'any(.[]; (.ticket | tostring) == $t and .sha == $s and (.suite != "stale" and .suite != "invalidated" and .suite != "unresolvable"))' \
          "$SESSION_LOG" >/dev/null 2>&1; then
          continue
        fi
      fi
      # Commit reality check (V1): the verdict sha must exist in the shared
      # object store. Fabricated/stale shas are never suite-gated.
      if ! git -C "$REPO_DIR" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        warn "verdict for #$ticket @ ${sha}: commit not found in repo — skipped, human evaluation required"
        echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"skipped\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence)}" >> "$SESSION_LOG"
        looper_notice "LOOP-BOT: verdict for #$ticket @ ${sha} names a commit absent from the repo — do NOT retire the ticket; human evaluation required."
        continue
      fi
      # Gate target resolution (ledger v2): isolated seats gate in their own
      # worktree; a missing/mismatched one is unresolvable, never root-gated.
      if ! resolve_seat_gate "$seat"; then
        warn "verdict for #$ticket @ ${sha}: seat '$seat' gate unresolvable (isolated worktree missing or wrong branch) — NOT gated"
        echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"unresolvable\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence)}" >> "$SESSION_LOG"
        looper_notice "LOOP-BOT: verdict for #$ticket @ ${sha} from $seat could not be resolved to a gate directory (worktree missing or on the wrong branch). Do NOT retire the ticket — human evaluation required."
        continue
      fi
      local gate_log_dir="${STATE_DIR}/gate-logs"
      mkdir -p "$gate_log_dir" "${STATE_DIR}/gate-tmp/${seat}"
      local gate_log="${gate_log_dir}/${seat}-${sha}.log"
      # Pre-condition drift: the tree must be exactly the verdict's commit.
      if ! gate_tree_matches "$GATE_DIR" "$sha"; then
        warn "verdict for #$ticket @ ${sha}: gate tree is STALE (HEAD moved or dirty/untracked files) — not gating"
        echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"stale\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence)}" >> "$SESSION_LOG"
        if _headless_ceiling_breached "$ticket"; then
          _headless_deadletter "$ticket" "$sha" "gate tree stale (ceiling reached)"
        else
          worker_feedback "$seat" "$ticket" "$sha" stale "LOOP-BOT: verdict for #$ticket @ ${sha} rejected as STALE — the gate tree does not match that commit (uncommitted or untracked files, or HEAD moved). Commit your changes or remove stray files (no git stash), then re-verdict 'ARCH DONE #$ticket <new sha>'."
        fi
        continue
      fi
      local suite_ok="skipped"
      if [[ "$(ctl_get suite_gate)" == "true" ]] && test_cmd_is_runnable "$TEST_CMD"; then
        if (( GATE_CONCURRENCY > 0 )); then
          # ── async path (ADR 0013): spawn and keep scanning ──
          if gate_job_running "$ticket" "$sha"; then
            continue   # already gated; reap will record
          fi
          if (( $(gate_running_count) >= GATE_CONCURRENCY )); then
            note "gate slots full (cap ${GATE_CONCURRENCY}) — verdict for #$ticket @ ${sha} deferred to next pass"
            continue
          fi
          gate_spawn "$seat" "$ticket" "$sha" "$GATE_DIR" "$verdict_line" "$GATE_ISOLATED"
          continue   # verdict record lands at reap time
        fi
        # ── legacy inline path (gate_concurrency = 0): unchanged semantics ──
        log "verdict for #$ticket @ ${sha} — running suite gate in ${GATE_DIR}: ${TEST_CMD}"
        # Same fail-closed bound as the async path (DOG-15): no timeout(1) and
        # no Python for lib/gate_timeout.py is an environment defect, never a
        # RED verdict.
        if ! resolve_gate_timeout; then
          bad "gate NOT run for #$ticket @ ${sha} — no runnable timeout(1) and no Python for lib/gate_timeout.py; verdict deferred, not RED"
          continue
        fi
        local gate_rc=1
        if gate_exec "$GATE_DIR" "${STATE_DIR}/gate-tmp/${seat}" "$SUITE_TIMEOUT_S" "$TEST_CMD" "$PROFILE_ENV" >"$gate_log" 2>&1; then
          gate_rc=0
        fi
        # Post-condition drift (TOCTOU): the worker must not have touched
        # the tree while the suite ran — a moved/dirtied tree invalidates
        # the run regardless of exit code.
        if ! gate_tree_matches "$GATE_DIR" "$sha"; then
          suite_ok="invalidated"; bad "suite run for #$ticket @ ${sha} INVALIDATED — tree changed during the gate"
          echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"log\": \"$gate_log\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence "$gate_log")}" >> "$SESSION_LOG"
          if _headless_ceiling_breached "$ticket"; then
            _headless_deadletter "$ticket" "$sha" "tree drifted during the gate (ceiling reached)"
          else
            worker_feedback "$seat" "$ticket" "$sha" invalidated "LOOP-BOT: suite run for #$ticket @ ${sha} was INVALIDATED — the tree changed during the gate. Re-verdict 'ARCH DONE #$ticket <sha>' from a stable tree."
          fi
        elif [[ "$gate_rc" -eq 0 ]]; then
          suite_ok="green"; ok "suite gate GREEN for #$ticket @ ${sha} (log: $gate_log)"
          _gate_green_continue "$ticket" "$seat" "$sha" "$GATE_ISOLATED"
          echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"log\": \"$gate_log\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence "$gate_log")}" >> "$SESSION_LOG"
        elif _base_is_red "$sha"; then
          suite_ok="base_red"; _base_red_escalate "$ticket" "$sha" && suite_ok="dead_letter"
          echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"log\": \"$gate_log\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence "$gate_log")}" >> "$SESSION_LOG"
        else
          suite_ok="RED"; bad "suite gate RED for #$ticket @ ${sha} — NOT filed; arch must fix before done (log: $gate_log)"
          echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"log\": \"$gate_log\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence "$gate_log")}" >> "$SESSION_LOG"
          if _headless_ceiling_breached "$ticket"; then
            _headless_deadletter "$ticket" "$sha" "suite RED — re-verdict ceiling reached"
          else
            worker_feedback "$seat" "$ticket" "$sha" red "LOOP-BOT: verdict for #$ticket @ ${sha} harvested but the suite is RED — fix, commit, and re-verdict with the new sha (gate log: $gate_log)."
            _sup_notify "suite RED" "#$ticket @ ${sha} gated RED (gate log: $gate_log); inspect attention state"
          fi
        fi
      elif [[ "$(ctl_get suite_gate)" == "true" ]]; then
        # No runnable suite for this project — never fake-green, record as skipped
        warn "TEST_CMD not runnable (${TEST_CMD:-<empty>}) — recording verdict for #$ticket without suite gate"
        echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence "$gate_log")}" >> "$SESSION_LOG"
      else
        echo "{\"ts\": $ts, \"ticket\": \"$ticket\", \"sha\": \"$sha\", \"seat\": \"$seat\", \"suite\": \"$suite_ok\", \"verdict\": $(jq -Rn --arg v "$verdict_line" '$v' ), $(_verdict_evidence)}" >> "$SESSION_LOG"
      fi

      # Telemetry: suite verdict event (streams live into the Ops pane)
      "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" suite.verdict "$seat" "$ticket" \
        "$(jq -cn --arg s "$suite_ok" --arg sha "$sha" --arg seat "$seat" --arg t "$ticket" \
          '{suite:$s, sha:$sha, summary:("suite " + $s + " @ " + $sha), details:("seat=" + $seat + " ticket=#" + $t)}')" \
        --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
      # Acceptance semantics: only a GREEN gate retires a ticket. RED demands
      # fix-and-reverdict. SKIPPED (gate off / no runnable TEST_CMD) is never
      # reported to looper as accepted completion — it escalates to the human.
      if [[ "$suite_ok" == "green" ]]; then
        looper_notice "LOOP-BOT: #$ticket @ ${sha} suite GREEN; review and integration state still pending."
      elif [[ "$suite_ok" == "skipped" ]]; then
        bad "verdict for #$ticket @ ${sha} recorded WITHOUT suite verification — HUMAN EVALUATION REQUIRED"
        looper_notice "LOOP-BOT: verdict for #$ticket @ ${sha} from $seat's pane could NOT be suite-verified (gate off or non-runnable TEST_CMD). Do NOT retire the ticket — human evaluation required."
      fi
    done < <(grep -E '^[[:space:]]*ARCH DONE #[A-Za-z0-9_.-]+[[:space:]]+[0-9a-fA-F]{7,40}[[:space:]]*$' <<<"$out" | tail -n 5)
  done
}

# ---- 3. unpushed-commit watchdog ------------------------------------------
unpushed_watch() {
  local n now key="unpushed_last_nudge"
  n=$(cd "$REPO_DIR" && git rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
  (( n > 0 )) || return 0
  local last=0
  [[ -f "$STATE_DIR/$key" ]] && last=$(cat "$STATE_DIR/$key")
  now=$(date +%s)
  if (( now - last > UNPUSHED_NUDGE_S )); then
    warn "$n commit(s) local-only on main — human gate: git push origin main --tags"
    echo "$now" > "$STATE_DIR/$key"
  fi
}

# ---- 4. credit / quota probes ---------------------------------------------
# Only meaningful when the optional routing proxy is enabled in
# swarm.config.toml — a universal target repo has no proxy credentials. The
# credentials path comes from [proxy] credentials (bound as PROXY_CREDENTIALS
# by config_dump_env; ~/ prefixes are expanded); no path is hardcoded (DOG-7).
credits_watch() {
  local key out creds_path
  [[ "$(config_get "proxy.enabled" "false" "${SWARM_CONFIG:-$DEFAULT_CONFIG}")" == "true" ]] || return 0
  creds_path="${PROXY_CREDENTIALS:-}"
  [[ -n "$creds_path" ]] || return 0
  creds_path="${creds_path/#\~/$HOME}"
  key=$("$PYTHON_BIN" - "$creds_path" << 'EOF' 2>/dev/null || true
import sys, tomllib
from pathlib import Path
p = Path(sys.argv[1])
if p.is_file():
    d = tomllib.loads(p.read_text())
    print(d.get("openrouter", {}).get("api_key", ""))
EOF
)
  [[ -n "$key" ]] || return 0
  out=$(curl -sf --max-time 5 -H "Authorization: Bearer $key" https://openrouter.ai/api/v1/credits 2>/dev/null || true)
  [[ -n "$out" ]] || { warn "OpenRouter /credits unreachable"; return 0; }
  "$PYTHON_BIN" - "$out" "$CREDIT_WARN_USD" << 'EOF'
import json, sys
d = json.loads(sys.argv[1])
left = float(d["data"]["total_credits"]) - float(d["data"]["total_usage"])
if left < float(sys.argv[2]):
    print(f"WARN ${left:.2f} USD left on OpenRouter")
EOF
}

# ---- 5. optional frontier drain (looper remains dispatcher unless enabled) --
frontier_drain() {
  local attention_mode=""
  if [[ "${CONFIG_BOUNDED_LOOPER:-0}" == 1 ]] && ! _headless_active; then
    # seat-only never intakes. intake-hold stays until launch verification
    # succeeds, so a watcher cannot dispatch during seat checks.
    [[ ! -f "$STATE_DIR/seat-only" ]] || return 0
    [[ ! -f "$STATE_DIR/intake-hold" ]] || return 0
    attention_mode=$("$PYTHON_BIN" "$SCRIPT_DIR/lib/attention.py" mode "$REPO_DIR" 2>/dev/null || true)
  fi
  if [[ -z "$attention_mode" ]]; then
    [[ "$(ctl_get frontier_drain)" == "true" ]] || return 0
  elif ! test_cmd_is_runnable "$TEST_CMD" || [[ "$(ctl_get suite_gate)" != true ]]; then
    if [[ ! -f "$STATE_DIR/intake-gate-warning" ]]; then
      warn "ticket intake stopped: project suite gate is unavailable"
      looper_notice "Ticket intake stopped: configure a runnable TEST_CMD and enable the suite gate before dispatch."
      touch "$STATE_DIR/intake-gate-warning"
    fi
    return 0
  fi
  rm -f "$STATE_DIR/intake-gate-warning"
  local next
  if [[ -n "$attention_mode" ]]; then
    # Bounded intake reads the active map or loop:ready queue. A local-only
    # project has no GitHub remote; that requirement belongs to the gh path.
    if [[ "$attention_mode" == quiet && "$(ctl_get frontier_drain)" == true ]]; then
      next=$("$PYTHON_BIN" "$SCRIPT_DIR/lib/attention.py" next "$REPO_DIR" auto 2>/dev/null || true)
    else
      next=$("$PYTHON_BIN" "$SCRIPT_DIR/lib/attention.py" next "$REPO_DIR" 2>/dev/null || true)
    fi
  else
    [[ -n "${REPO:-}" && "$REPO" != "none" ]] || return 0
    next=$(gh issue list -R "$REPO" --state open --label loop:ready --json number,title,assignees \
      --jq '[.[] | select((.assignees | length) == 0)] | sort_by(.number) | .[0] // empty | "#\(.number) \(.title)"' 2>/dev/null || true)
  fi
  [[ -n "$next" ]] || return 0
  local rate_key="frontier_last_nudge" now last=0
  if [[ -z "$attention_mode" ]]; then
    [[ -f "$STATE_DIR/$rate_key" ]] && last=$(cat "$STATE_DIR/$rate_key")
    now=$(date +%s)
    (( now - last > 1800 )) || return 0
    echo "$now" > "$STATE_DIR/$rate_key"
  fi
  if [[ -n "$attention_mode" ]]; then
    local ticket="${next#\#}"
    ticket="${ticket%% *}"
    local rule="loop:ready"
    [[ -f "$STATE_DIR/active-map" ]] && rule="map:$(cat "$STATE_DIR/active-map")"
    [[ "$attention_mode" == quiet && "$(ctl_get frontier_drain)" == true ]] && rule="loop:ready:auto"
    attention_event new "$ticket" "$rule" || true
    return 0
  fi
  looper_notice "LOOP-BOT (frontier drain, auto): next unassigned open ticket is $next — dispatch or park it deliberately."
  ok "frontier drain nudged looper → $next"
}

# ---- dispatch: nonce channel, file-based briefs ----------------------------
# DOG-16: dispatch is partition-guarded and lease-carrying. The dispatcher
# ACQUIRES here — before any prompt is sent, with the conflict check and the
# acquire in lease_acquire's one locked section (no TOCTOU between two
# dispatchers). The supervisor RELEASES in a later pass, only when the
# arbiter records the ticket integrated/promoted — a green verdict is NOT a
# release (ADR 0012 §5: the next worker would fork from a base missing the
# first worker's merged work). Re-dispatch of a leased ticket is blocked like
# any other overlap; re-brief deliberately: release the lease first
# (bash lib/partition.sh lease release <ticket>).

_sup_telemetry() { # EVENT AGENT TICKET SUMMARY — best-effort Ops stream event
  "$PYTHON_BIN" "$SCRIPT_DIR/lib/telemetry.py" log "$SESSION_ID" "$1" "$2" "$3" \
    "$(jq -cn --arg s "$4" '{summary:$s}')" \
    --trace-dir "${STATE_DIR}/traces" >/dev/null 2>&1 || true
}

# _dispatch_resolve_ticket BRIEF_FILE [TICKET] → ticket file on stdout
# rc 0 = resolved; rc 1 = no ticket identity. An explicitly named ticket that
# resolves to no file is reported and failed (fail-closed at the caller).
_dispatch_resolve_ticket() {
  local brief="$1" ticket="${2:-}"
  if [[ -n "$ticket" ]]; then
    if _partition_ticket_file "$ticket" "$REPO_DIR"; then
      return 0
    fi
    printf 'partition: ticket %s named but no maps/tickets file resolves it\n' "$ticket" >&2
    return 1
  fi
  # A brief carrying ticket frontmatter (id:/owns:) IS the ticket file.
  if grep -q -e '^owns:' -e '^id:' "$brief" 2>/dev/null; then
    printf '%s\n' "$brief"
    return 0
  fi
  return 1
}

# dispatch_partition_guard WORKER BRIEF_FILE [TICKET] → 0 = may dispatch.
#   partition_check rc 0 (disjoint owns) → lease_acquire, dispatch proceeds
#   partition_check rc 2 (no owns)       → EXCLUSIVE lease or nothing: it
#                                          dispatches alone or not at all
#   partition_check rc 1 (collision)     → blocked fail-closed, holders named
# Either way nothing is prompted until the lease is actually held.
dispatch_partition_guard() {
  local worker="$1" brief="$2" ticket="${3:-}" tf prc=0 tname
  if ! tf=$(_dispatch_resolve_ticket "$brief" "$ticket"); then
    if [[ -n "$ticket" ]]; then
      return 1   # named ticket, unresolvable file — ambiguity never dispatches
    fi
    note "no ticket frontmatter in $(basename "$brief") — dispatched without a partition lease"
    return 0
  fi
  tname=$(sed -nE 's/^id:[[:space:]]*(.+)$/\1/p' "$tf" | head -n1 | tr -d '"')
  [[ -n "$tname" ]] || tname=$(basename "$tf" .md)
  local blockers
  if blockers=$(ticket_blockers_open "$tf" "$REPO_DIR"); then
    bad "dispatch BLOCKED (dependencies): #$tname waits on unresolved $(tr '\n' ' ' <<<"$blockers")— nothing was sent"
    return 1
  fi
  partition_check "$tf" "$REPO_DIR" || prc=$?
  if [[ "$prc" == 1 ]]; then
    bad "dispatch BLOCKED (partition): #$tname overlaps active work — nothing was sent; live leases:"
    lease_list >&2
    _sup_telemetry dispatch.blocked "$worker" "$tname" "dispatch blocked: #$tname overlaps active leases/tickets"
    return 1
  fi
  if ! lease_acquire "$tname" "$worker" "" "-"; then
    bad "dispatch BLOCKED (lease): #$tname lost the acquire race or its owns are malformed — nothing was sent"
    _sup_telemetry dispatch.blocked "$worker" "$tname" "dispatch blocked: lease acquire failed for #$tname"
    return 1
  fi
  if [[ "$prc" == 2 ]]; then
    ok "partition clear: #$tname leased EXCLUSIVE to $worker (no owns declared — runs alone)"
    _sup_telemetry lease.acquired "$worker" "$tname" "exclusive whole-repo lease acquired by $worker"
  else
    ok "partition clear: #$tname disjoint — leased to $worker"
    _sup_telemetry lease.acquired "$worker" "$tname" "path lease acquired by $worker"
  fi
  return 0
}

# lease_release_integrated — the supervisor's release pass (P3-3 spec §releaser:
# "lease release ... belongs in the same pass that observes integration").
# Only integration.jsonl evidence with status integrated|promoted frees a
# lease; queued/green records never do.
lease_release_integrated() {
  local lp="${STATE_DIR}/leases.json" ip="${STATE_DIR}/integration.jsonl" t
  [[ -f "$lp" && -f "$ip" ]] || return 0
  while IFS= read -r t; do
    [[ -n "$t" ]] || continue
    if jq -e -s --arg t "$t" \
      'any(.[]; (.ticket|tostring) == $t and (.status == "integrated" or .status == "promoted"))' \
      "$ip" >/dev/null 2>&1; then
      lease_release "$t"
      ok "lease released: #$t integrated — paths re-open for dispatch"
      _sup_telemetry lease.released looper "$t" "lease released: #$t integrated"
    fi
  done < <(jq -r '.leases[]? | .ticket // empty' "$lp" 2>/dev/null || true)
}

# cmd_dispatch — looper-driven PTY dispatch (interactive mode). HEADLESS-4
# boundary: headless QUEUE intake (deterministic iteration over queued
# tickets via headless_spawn) is a separate slice; this path is unchanged.
# A ticket starts from integrated work: fast-forward an isolated seat's own
# checkout to the integration tip from inside that worktree. A diverged branch
# or conflicting local change is git's refusal, and the dispatch stops there.
dispatch_sync_worker() { # WORKER
  local worker="$1" wt ref
  [[ "$(_headless_seat_field "$worker" isolated)" == true ]] || return 0
  wt=$(_headless_seat_field "$worker" worktree_dir)
  [[ -n "$wt" && -d "$wt" ]] || return 0
  [[ "$(cd "$wt" && pwd -P)" != "$(cd "$REPO_DIR" && pwd -P)" ]] || return 0
  # ADR 0019: the one project slug the arbiter drain uses too.
  ref="refs/heads/swarm/${PROJECT_SLUG}/integration"
  git -C "$wt" rev-parse -q --verify "$ref" >/dev/null || return 0
  git -C "$wt" merge-base --is-ancestor "$ref" HEAD && return 0
  if ! git -C "$wt" merge --ff-only -q "$ref" >/dev/null 2>&1; then
    bad "dispatch BLOCKED: $worker checkout cannot fast-forward to ${ref#refs/heads/} (diverged or local changes) — nothing was sent"
    return 1
  fi
  ok "$worker checkout fast-forwarded to ${ref#refs/heads/}"
}

cmd_dispatch() { # dispatch WORKER BRIEF_FILE [TICKET]
  local worker="$1" brief="$2" ticket="${3:-}" nonce out
  [[ -f "$brief" ]] || { bad "brief file not found: $brief"; exit 1; }
  # Before the guard: a refused sync must not leave a lease behind.
  # A ticket arrives as the argument or as the brief's own frontmatter.
  if { [[ -n "$ticket" ]] || _dispatch_resolve_ticket "$brief" >/dev/null; } \
      && ! dispatch_sync_worker "$worker"; then
    exit 1
  fi
  if ! dispatch_partition_guard "$worker" "$brief" "$ticket"; then
    exit 1   # fail-closed: blocked before anything reached the worker
  fi
  nonce=$(date +%s)-$RANDOM
  out="$CHANNEL_DIR/${worker}-${nonce}.md"
  herdr agent prompt "$worker" "BRIEF (file): $brief — read it with your file tools and execute. REPLY CHANNEL: write your complete response to $out and reply with only the path." >/dev/null
  ok "dispatched $worker ← $(basename "$brief") ; channel: $out"
  note "poll: while [ ! -s $out ]; do sleep 5; done"
}

# ---- 4b. explicit arbiter automation (never called by watch/once) ---------
# `drain-queued` deliberately opts into a background drain. The ordinary
# supervisor leaves GREEN candidates queued for the human.
#
# PROVE-7: the drain MUST be its own process, not a forked subshell. bash's
# $$ does not change inside a backgrounded block (and $BASHPID is unavailable
# at the bash 3.2 floor), so a subshell drain made arbiter_lock record the
# supervisor's pid as holder — a crashed drain then left a lock that never
# went stale while the supervisor lived, blocking every later drain. As a
# separate `bash lib/arbiter.sh drain` process, the lock's pid IS the drain
# job's, so dead holders are evictable below (and by arbiter_lock itself).
# ---- 4c. arbiter hand-back feedback ----------------------------------------
# The drain runs as its own background process, so nothing it prints ever
# reaches a seat; without this the worker is never told why it was rejected.
arbiter_handback_feedback() {
  local q="${STATE_DIR}/integration.jsonl" seen="${STATE_DIR}/handback-notified"
  [[ -f "$q" ]] || return 0
  touch "$seen" 2>/dev/null || return 0
  local ticket seat sha status detail key msg
  while IFS=$'\t' read -r ticket seat sha status detail; do
    [[ -n "$ticket" && -n "$sha" ]] || continue
    key=$(printf '%s\t%s\t%s' "$ticket" "$sha" "$status")
    grep -qxF "$key" "$seen" 2>/dev/null && continue
    case "$status" in
      conflict)
        msg="LOOP-BOT: #${ticket} @ ${sha:0:7} was HANDED BACK — it conflicts with the integration branch. The arbiter aborted the merge and never resolves conflicts or rebases your branch. Conflicting file(s): ${detail:-unknown}. Merge the integration branch into your worktree, resolve them there, commit (no git stash), then re-verdict 'ARCH DONE #${ticket} <new sha>'." ;;
      integration_red)
        msg="LOOP-BOT: #${ticket} @ ${sha:0:7} was HANDED BACK — it merged cleanly but the suite is RED on the COMBINED tree, so the integration ref was NOT advanced. Your branch passes alone and breaks once combined with other integrated work. Gate log: ${detail:-none}. Fix it on your branch, commit, then re-verdict 'ARCH DONE #${ticket} <new sha>'." ;;
      *) continue ;;
    esac
    worker_feedback "$seat" "$ticket" "$sha" "$status" "$msg"
    printf '%s\n' "$key" >> "$seen"
    warn "#${ticket} @ ${sha:0:7} handed back to ${seat:-unknown} (${status})"
  done < <(jq -r 'select(.status == "conflict" or .status == "integration_red")
    | [ (.ticket | tostring), (.seat // ""), .sha, .status,
        (if .status == "conflict" then ((.files // []) | join(", "))
         else ([.gate.reason, (.gate.failed_suite | if . then "failed suite: " + . else null end), .gate.log] | map(select(. != null)) | join("; ")) end) ] | @tsv' "$q" 2>/dev/null)
}

arbiter_auto_drain() {
  local queued lk="${STATE_DIR}/arbiter.lock" pid drain_pid
  queued=$(arbiter_queued_count 2>/dev/null || printf '0')
  [[ "$queued" =~ ^[0-9]+$ ]] || queued=0
  (( queued > 0 )) || return 0
  if [[ -d "$lk" ]]; then
    pid=""
    [[ -f "$lk/pid" ]] && pid=$(cat "$lk/pid" 2>/dev/null || true)
    if [[ -z "$pid" ]]; then
      # No pid yet: a drain may be mid-start (mkdir → pid write). Skip —
      # same conservative read as arbiter_lock's own loop.
      note "arbiter lock exists without a pid — assuming a drain is starting; ${queued} queued record(s) wait"
      return 0
    fi
    if kill -0 "$pid" 2>/dev/null; then
      note "arbiter drain already running (pid ${pid}) — ${queued} queued record(s) left to it"
      return 0
    fi
    # Stale holder: the drain process died without unlocking. Evict here so
    # this pass can spawn a replacement immediately (arbiter_lock would
    # evict it too, but only after its full bounded wait).
    warn "arbiter lock held by dead pid ${pid} — evicting stale lock and draining"
    _arb_reap_lock "$lk" || return 1
  fi
  mkdir -p "${STATE_DIR}/gate-logs"
  printf '\n[%s] auto-drain pass (supervisor pid %s)\n' "$(date '+%H:%M:%S')" "$$" \
    >> "${STATE_DIR}/gate-logs/arbiter-drain.log"
  # Explicit env: a separate process does not inherit the supervisor's
  # unexported shell bindings, and the arbiter must come from the
  # orchestrator (SCRIPT_DIR), never the target tree (DOG-13).
  # ADR 0019: one project slug ([swarm] name) names seats and the
  # integration ref alike, so the drain cannot fork a second line (#166).
  REPO_DIR="$REPO_DIR" STATE_DIR="$STATE_DIR" PROJECT_SLUG="$PROJECT_SLUG" \
  BASE_BRANCH="${BASE_BRANCH:-}" TEST_CMD="$TEST_CMD" SUITE_TIMEOUT_S="$SUITE_TIMEOUT_S" \
  PROFILE_ENV="$PROFILE_ENV" \
  bash "$SCRIPT_DIR/lib/arbiter.sh" drain \
    >> "${STATE_DIR}/gate-logs/arbiter-drain.log" 2>&1 &
  drain_pid=$!
  note "arbiter auto-drain: ${queued} queued record(s) — drain spawned (pid ${drain_pid}, log: ${STATE_DIR}/gate-logs/arbiter-drain.log)"
}

cmd_once() {
  _review_recover_assignments
  _quota_retry_deferred   # QUOTA-2: drain deferred reviewer dispatches first —
                          # nothing dispatches to an agy seat ahead of the retry
  gate_recover
  health_pass
  harvest_verdicts
  gate_reap
  # A green candidate stays queued for the human arbiter pass — unless
  # autopilot is on (AUTOPILOT-1). The drain is the same spawned separate
  # process `drain-queued` uses (PROVE-7); promote runs only under a valid
  # human-created session grant and is a silent no-op at the tip. Pushing
  # stays a human act in every mode.
  if [[ "$(ctl_get autopilot)" == "true" ]]; then
    arbiter_auto_drain
    _arb_cfg
    if _arb_grant_valid; then
      arbiter_promote \
        || warn "autopilot: promote refused — the root checkout must be on the base branch and clean"
    fi
  fi
  arbiter_handback_feedback
  lease_release_integrated   # DOG-16: freed by integration evidence, never by green
  unpushed_watch
  credits_watch
  frontier_drain
}

cmd_watch() {
  printf '%s\n' "$$" > "$STATE_DIR/supervisor.pid"
  log "loop-bot watching (poll ${POLL_S}s) — pause with: $0 pause"
  while true; do
    if [[ "$(ctl_get paused)" == "true" ]]; then
      log "paused — actions skipped (resume: $0 resume)"
    else
      cmd_once || true
    fi
    sleep "$POLL_S"
  done
}

cmd_status() {
  echo "control: $(cat "$CONTROL" 2>/dev/null || echo '(defaults)')"
  echo "verdicts filed: $(grep -c . "$SESSION_LOG" 2>/dev/null || echo 0)"
  echo "leases held: $(jq -r '(.leases // []) | length' "${STATE_DIR}/leases.json" 2>/dev/null || echo 0)"
  echo "unpushed: $(cd "$REPO_DIR" && git rev-list --count origin/main..HEAD 2>/dev/null || echo '?') commit(s)"
  echo "channel dir: $CHANNEL_DIR ($(find "$CHANNEL_DIR" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ') file(s))"
}

case "${1:-watch}" in
  watch)   cmd_watch ;;
  once)    cmd_once ;;
  drain-queued) arbiter_auto_drain ;;  # explicit automation, never startup
  status)  cmd_status ;;
  pause)   ctl_set paused true;  ok "paused — polling continues, actions skip" ;;
  resume)  ctl_set paused false; ok "resumed" ;;
  drain-on)  ctl_set frontier_drain true;  ok "frontier drain ON (looper still decides)" ;;
  drain-off) ctl_set frontier_drain false; ok "frontier drain OFF" ;;
  gate-off)  ctl_set suite_gate false; ok "suite gate disabled (not recommended)" ;;
  gate-on)   ctl_set suite_gate true;  ok "suite gate enabled" ;;
  dispatch) shift; cmd_dispatch "$@" ;;
  *) cat <<EOF
usage: loop-bot-herd.sh [command]
  watch        supervisor loop (default): health, verdicts, suite gate,
               credits, unpushed watch, optional frontier drain
  once         single pass (cron-able)
  status       readout
  dispatch W B [TICKET]   file-based delegation via the nonce channel,
                          partition-guarded + leased (DOG-16)
  pause|resume toggle actions without killing the loop
  drain-on|drain-off   frontier drain toggle (default off)
  gate-on|gate-off     suite gate toggle (default on)
EOF
  ;;
esac
