#!/usr/bin/env bash
# lib/seating.sh — the seat boot module (SEATMOD-1)
#
# The per-seat state machine the swarm's boot walks for every configured
# seat (SEAT-1, design §4.C; spec §6 amendments 3–4): one registration
# query decides the seat's state —
#
#   query-failed → fatal for operator review (inconclusive evidence never
#                  respawns; design §4.C.1)
#   present      → carried forward, unless pending past the launch grace
#                  (deadline-based hung detection, amendment 3) or
#                  registered on a pane that no longer exists — either
#                  way the pane is recycled and the seat relaunched
#   absent       → worktree provisioned (one SWEEP-1 reconciliation retry
#                  on failure, amendment 4), pane split, provider chain
#                  launched with recycle-and-retry (amendment 4)
#
# and a seat still dead after the retries fails the boot closed, tearing
# down what this boot created (snapshot first, SNAP-1).
#
# Interface:
#   seat_boot SEAT_KEY TAB_ANCHOR SEAT_IDX [PREV_PANE]
#
# Environment contract (the boot script binds these before the tab loop;
# the unit suite sets them directly):
#   SEAT_NAME_<key> SEAT_KIND_<key> SEAT_KINDS_<key> SEAT_MODEL_<key>
#   SEAT_BRIEF_<key> SEAT_WORKTREE_<key>   — config.sh emission
#   PROJECT_SLUG SESSION_ID TRACE_DIR_PATH PYTHON_BIN LIB_DIR SCRIPT_DIR
#   WS_ID                                   — boot bindings; PWD is the target
#
# Outputs (module-set):
#   SEAT_BOOT_PANE  the seat's pane ("" when the seat carries no pane)
#   SEAT_BOOT_KIND  the resolved kind (fallback-aware)
#   SEAT_BOOT_SPLIT 1 when this call split a new pane
#   SEAT_LEDGER     appended with the seat's ledger line on success
#   SEAT_PANES_THIS_BOOT  appended with every non-anchor pane this call
#                         created or recycled (the fatal path's teardown
#                         list — initialize both accumulators to "" first)
#
# rc 0 = seated or carried forward (ledger line appended);
# rc 1 = seated state carries no pane (no ledger line); fatal paths exit 1.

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
    "${RED:-}" "$seat" "$reason" "${RESET:-}" >&2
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
    printf '  %sWhat the pane is showing:%s\n' "${BOLD:-}" "${RESET:-}" >&2
    while IFS= read -r line; do
      printf '    %s\n' "$line" >&2
    done <<<"$excerpt"
  fi
  if printf '%s\n' "$excerpt" | grep -q 'Do you trust the contents'; then
    printf '  %sFix: in pane %s choose "Yes, I trust this folder", then re-run startup.%s\n' \
      "${YELLOW:-}" "${pane:-the seat pane}" "${RESET:-}" >&2
  else
    printf '  %sFix: resolve this seat (stampede doctor lists provider remedies), then re-run startup.%s\n' \
      "${YELLOW:-}" "${RESET:-}" >&2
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
      printf '  %s• torn down (created this boot): %s%s\n' "${DIM:-}" "$abort_seat" "${RESET:-}" >&2
    done <<<"$SEAT_PANES_THIS_BOOT"
    rm -f "$abort_seats_file"
    printf '  %sSnapshot: %s%s\n' "${DIM:-}" "${abort_snap:-not captured}" "${RESET:-}" >&2
    printf '  %sPre-existing agents stay up and are resumed by the next boot.%s\n' "${DIM:-}" "${RESET:-}" >&2
  else
    printf '  %sNo panes were created this boot; nothing to tear down.%s\n' "${DIM:-}" "${RESET:-}" >&2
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

seat_boot() { # SEAT_KEY TAB_ANCHOR SEAT_IDX [PREV_PANE]
  local seat_key="$1" tab_anchor="$2" seat_idx="$3" prev_pane="${4:-}"
  local name_var="SEAT_NAME_${seat_key}"
  local kind_var="SEAT_KIND_${seat_key}"
  local kinds_var="SEAT_KINDS_${seat_key}"
  local model_var="SEAT_MODEL_${seat_key}"
  local brief_var="SEAT_BRIEF_${seat_key}"
  local wt_var="SEAT_WORKTREE_${seat_key}"
  local seat_name="${!name_var}"
  local seat_kind="${!kind_var}"
  local seat_kinds="${!kinds_var:-$seat_kind}"
  local seat_model="${!model_var}"
  local seat_brief="${!brief_var}"
  local seat_isolated="${!wt_var:-0}"
  local resolved_kind="$seat_kind"
  # Rendered brief: config "briefs/foo.md" -> .herdr-swarm/briefs/foo.md
  local rendered_brief
  rendered_brief="${PWD}/.herdr-swarm/briefs/$(basename "$seat_brief")"

  SEAT_BOOT_PANE=""
  SEAT_BOOT_KIND="$seat_kind"
  SEAT_BOOT_SPLIT=0

  # SEAT-1 (design §4.C.3): every boot starts from a clean slate — a
  # re-used seat must never inherit the previous seat's paths.
  local seat_cwd="$PWD" wt_branch="" seat_pane="" needs_launch=0
  local prov_out seat_provisioned prov_attempt
  local chain_kinds primary_kind launched_kind fallback_reason start_log
  local health_asks start_attempt try_kind try_model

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
          seat_pane=$(recycle_seat_pane "$seat_name" "$seat_pane" "$seat_cwd" "$tab_anchor" "$seat_idx" "$prev_pane")
          needs_launch=1
        fi
      elif [[ -n "$seat_pane" ]] && ! pane_present "$seat_pane"; then
        # Registered on a pane that no longer exists: the agent is dead.
        warn "Seat '${seat_name}' is registered on pane '${seat_pane}' which no longer exists — respawning"
        seat_pane=$(recycle_seat_pane "$seat_name" "$seat_pane" "$seat_cwd" "$tab_anchor" "$seat_idx" "$prev_pane")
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
          "${SCRIPT_DIR}/scripts/worktree-sweep.sh" "$PWD" --apply --force --swarm-only --slug "$PROJECT_SLUG" || break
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
        # shellcheck disable=SC2034  # output consumed by the boot script's tab loop
        SEAT_BOOT_SPLIT=1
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
      seat_pane=$(recycle_seat_pane "$seat_name" "$seat_pane" "$seat_cwd" "$tab_anchor" "$seat_idx" "$prev_pane")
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
        local _fb_payload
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

  # shellcheck disable=SC2034  # outputs consumed by the boot script's tab loop
  SEAT_BOOT_PANE="$seat_pane"
  # shellcheck disable=SC2034  # outputs consumed by the boot script's tab loop
  SEAT_BOOT_KIND="$resolved_kind"
  if [[ -n "$seat_pane" ]]; then
    # v2 ledger entry (jq-built; paths may contain any character).
    # SUPER-1: isolated ships as a JSON BOOLEAN — the ledger v2 contract
    # (lib/cli/stampede-headless.sh, supervisor readers) compares against
    # true; the TOML binding's 1/0 integers must not leak into the file.
    local root_branch seat_isolated_bool=false seat_agentless_bool=false
    root_branch=$(git -C "$PWD" rev-parse --abbrev-ref HEAD 2>/dev/null || printf '')
    (( seat_isolated )) && seat_isolated_bool=true
    # LOOPER-1 D1: every herded seat is an agent seat; only the durable
    # views (worklog/supervisor/proxy) record agentless entries.
    SEAT_LEDGER+=$(jq -cn \
      --arg name "$seat_name" --arg kind "${resolved_kind:-$seat_kind}" --arg pane "$seat_pane" \
      --arg wt_dir "${seat_cwd:-$PWD}" --arg branch "${wt_branch:-$root_branch}" \
      --argjson isolated "$seat_isolated_bool" --argjson agentless "$seat_agentless_bool" \
      '{name: $name, kind: $kind, pane: $pane, worktree_dir: $wt_dir, branch: $branch, isolated: $isolated, agentless: $agentless}')$'\n'
    return 0
  fi
  return 1
}
