#!/usr/bin/env bash
#
# scripts/worktree-sweep.sh — single-command git worktree audit & safe prune
#
# Rapidly audits registered git worktrees, categorizes them against a base
# ref (origin/main or main), preserves unmerged work and dirty changes,
# and safely prunes clean merged worktrees with zero interactive token drag.
#
# Contract:
#   - Root checkout is inviolable and never pruned.
#   - Default mode is dry-run audit (read-only); no changes made without --apply.
#   - Unmerged worktrees are always preserved unless explicitly overridden.
#   - Dirty worktrees are preserved unless --force is passed; --force
#     checkpoints tracked modifications and salvages untracked files to
#     .herdr-swarm/salvage/ before removal.
#   - --swarm-only restricts the sweep to this swarm's own namespace: paths
#     under <root>/.herdr-swarm/worktrees/ on branches swarm/<slug>/*. Nothing
#     else is touched — foreign worktrees, personal branches and detached
#     trees (the arbiter's integration worktree) survive even under
#     --apply --force (SWEEP-1, design §4.A.1).
#   - Liveness under --swarm-only is fail-closed (SWEEP-1 amendment 1): a
#     seats.json entry is abandoned only on positive death evidence (holder
#     pid dead, pane absent per `herdr pane list`, or branch merged into the
#     base). A failed or inconclusive pane query keeps the worktree with a
#     warning naming the seat and the probe — a booting swarm must never
#     prune its live sibling on a transient query failure.
#   - Salvage under --swarm-only --force is complete (SWEEP-1 amendment 2):
#     an abandoned seat worktree is auto-committed with `git add -A` and its
#     branch renamed to salvage/<slug>/<seat>-<timestamp>, so the salvage
#     branch is the worktree's full final state. Untracked files are also
#     copied to .herdr-swarm/salvage/, with an audit note recording seat,
#     branch and timestamp.
#   - Usage: scripts/worktree-sweep.sh [dir] [--apply] [--force]
#            [--swarm-only] [--slug <slug>] [--base <ref>]

set -euo pipefail

usage() {
  cat <<EOF
Usage: scripts/worktree-sweep.sh [dir] [OPTIONS]

Audit and safely prune registered git worktrees.

Options:
  --apply          Execute removal of safe-to-prune worktrees (default: dry-run)
  --force          Allow pruning dirty worktrees after checkpointing and salvaging
  --swarm-only     Only touch <root>/.herdr-swarm/worktrees/ on swarm/<slug>/*
                   branches; abandoned seats need positive death evidence
  --slug <slug>    Project slug for --swarm-only (default: \$PROJECT_SLUG, else
                   slugified repository directory name)
  --base <ref>     Base reference for merge checks (default: origin/main or main)
  -h, --help       Show this help message
EOF
}

die() { printf 'worktree-sweep: %s\n' "$1" >&2; exit 1; }

TARGET="$PWD"
APPLY=0
FORCE=0
SWARM_ONLY=0
SLUG=""
BASE_REF=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --apply)
      APPLY=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --swarm-only)
      SWARM_ONLY=1
      shift
      ;;
    --slug)
      [[ $# -ge 2 ]] || die "missing argument for --slug"
      SLUG="$2"
      shift 2
      ;;
    --base)
      [[ $# -ge 2 ]] || die "missing argument for --base"
      BASE_REF="$2"
      shift 2
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [[ "$TARGET" == "$PWD" ]]; then
        TARGET="$1"
      else
        die "unexpected additional argument: $1"
      fi
      shift
      ;;
  esac
done

[[ -d "$TARGET" ]] || die "target directory does not exist: $TARGET"
TARGET=$(cd "$TARGET" && pwd -P) || die "cannot resolve target directory: $TARGET"
git -C "$TARGET" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git work tree: $TARGET"

# Determine default base reference
if [[ -z "$BASE_REF" ]]; then
  if git -C "$TARGET" rev-parse --verify -q origin/main >/dev/null 2>&1; then
    BASE_REF="origin/main"
  elif git -C "$TARGET" rev-parse --verify -q main >/dev/null 2>&1; then
    BASE_REF="main"
  elif git -C "$TARGET" rev-parse --verify -q master >/dev/null 2>&1; then
    BASE_REF="master"
  else
    BASE_REF="HEAD"
  fi
fi

# Collect worktree data via git worktree list --porcelain
declare -a WT_PATHS=()
declare -a WT_HEADS=()
declare -a WT_BRANCHES=()
declare -a WT_LOCKED=()
declare -a WT_PRUNABLE=()

cur_path=""
cur_head=""
cur_branch=""
cur_locked=0
cur_prunable=0

save_record() {
  if [[ -n "$cur_path" ]]; then
    WT_PATHS+=("$cur_path")
    WT_HEADS+=("${cur_head:-HEAD}")
    WT_BRANCHES+=("${cur_branch:-(detached)}")
    WT_LOCKED+=("$cur_locked")
    WT_PRUNABLE+=("$cur_prunable")
  fi
  cur_path=""
  cur_head=""
  cur_branch=""
  cur_locked=0
  cur_prunable=0
}

while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ -z "$line" ]]; then
    save_record
    continue
  fi
  case "$line" in
    "worktree "*)
      cur_path="${line#worktree }"
      ;;
    "HEAD "*)
      cur_head="${line#HEAD }"
      ;;
    "branch "*)
      cur_branch="${line#branch }"
      cur_branch="${cur_branch#refs/heads/}"
      ;;
    "detached")
      cur_branch="(detached)"
      ;;
    "locked"*)
      cur_locked=1
      ;;
    "prunable"*)
      cur_prunable=1
      ;;
  esac
done < <(git -C "$TARGET" worktree list --porcelain 2>/dev/null || true)
save_record

# The main checkout is always the first porcelain record. show-toplevel from a
# linked worktree is that worktree, which would let a sweep commit on the real
# checkout and miss the seat ledger.
[[ ${#WT_PATHS[@]} -gt 0 ]] || die "no worktrees registered"
ROOT_WT="${WT_PATHS[0]}"
[[ -d "$ROOT_WT" ]] && ROOT_WT=$(cd "$ROOT_WT" && pwd -P)

# ── swarm scoping (SWEEP-1 §4.A.1) ─────────────────────────────────────────
# The sweep's blast radius under --swarm-only: worktrees under the swarm's own
# worktrees directory whose branch is in this project's namespace. The slug
# comes from --slug, then $PROJECT_SLUG (the supervisor passes it), then the
# slugified repository directory name (lib/common.sh slugify).
SWARM_WT_DIR=""
if (( SWARM_ONLY )); then
  SWARM_WT_DIR="${ROOT_WT}/.herdr-swarm/worktrees"
  [[ -d "$SWARM_WT_DIR" ]] && SWARM_WT_DIR=$(cd "$SWARM_WT_DIR" && pwd -P)
  if [[ -z "$SLUG" ]]; then
    SLUG="${PROJECT_SLUG:-}"
    if [[ -z "$SLUG" ]]; then
      SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
      # shellcheck source=../lib/common.sh
      # shellcheck disable=SC1091  # sibling library (slugify)
      source "$SCRIPT_DIR/../lib/common.sh" || die "cannot load lib/common.sh for slugify"
      SLUG=$(slugify "$(basename "$ROOT_WT")")
    fi
  fi
fi

# ── seat ledger (SWEEP-1: liveness, not trust) ─────────────────────────────
# One row per seat whose worktree still exists: canonical dir, name, pane,
# pid — pipe-separated, the seat-ledger convention. NOT tab-separated: tab is
# IFS whitespace, so `read` collapses the consecutive tabs an empty pane field
# produces and slides the pid into the pane column (a seat that then looks
# pane-recorded on herdr-less hosts, like CI).
SEAT_ROWS=""
if [[ -f "$ROOT_WT/.herdr-swarm/seats.json" ]]; then
  while IFS='|' read -r s_dir s_name s_pane s_pid; do
    [[ -n "$s_dir" && -d "$s_dir" ]] || continue
    s_dir=$(cd "$s_dir" && pwd -P)
    SEAT_ROWS+="${s_dir}|${s_name}|${s_pane}|${s_pid}"$'\n'
  done < <(jq -r '.seats[]? | [(.worktree_dir // ""), (.name // ""), (.pane // ""),
                     (if .pid then (.pid | tostring) else "0" end)] | join("|")' \
               "$ROOT_WT/.herdr-swarm/seats.json" 2>/dev/null || true)
fi

# One pane snapshot for the whole run (same discipline as
# lib/cli/stampede-status.sh): a consistent view, and a single query whose
# failure is visible rather than spread across per-seat probes.
PANE_QUERY_DONE=0
PANE_QUERY_OK=0
PANE_QUERY_ERR=""
PANE_JSON=""

pane_query() {
  (( PANE_QUERY_DONE )) && return 0
  PANE_QUERY_DONE=1
  if ! command -v herdr >/dev/null 2>&1; then
    PANE_QUERY_ERR="herdr not on PATH"
  elif ! PANE_JSON=$(herdr pane list 2>/dev/null); then
    PANE_QUERY_ERR="herdr pane list exited nonzero"
  elif ! jq -e '(.result.panes | type) == "array"' >/dev/null 2>&1 <<<"$PANE_JSON"; then
    PANE_QUERY_ERR="herdr pane list output not JSON"
  else
    PANE_QUERY_OK=1
  fi
}

pane_in_list() { # PANE
  jq -e --arg p "$1" '.result.panes[]? | select(.pane_id == $p)' >/dev/null 2>&1 <<<"$PANE_JSON"
}

# seat_state DIR — classify the seat whose worktree is DIR. Sets SEAT_STATE
# (live|dead|unknown|none), SEAT_NAME, SEAT_WHY and SEAT_UNVERIFIABLE.
# Amendment 1: abandoned only on positive death evidence (pid dead, pane
# absent, or — added by the caller — branch merged); any positive life signal
# (pid alive, pane present) wins. A seat whose recorded pane could not be
# verified (SEAT_UNVERIFIABLE=1) is unknown no matter what the caller knows:
# "pane gone" cannot be established by a failed query, so not even a merged
# branch condemns it — the sibling-prune scenario the amendment exists for.
seat_state() { # DIR
  local row seat_pane seat_pid pid_dead=0
  SEAT_NAME=""; SEAT_WHY=""; SEAT_UNVERIFIABLE=0
  row=$(awk -F'|' -v d="$1" '$1 == d {print; exit}' <<<"$SEAT_ROWS")
  if [[ -z "$row" ]]; then
    SEAT_STATE=none
    return 0
  fi
  IFS='|' read -r _ SEAT_NAME seat_pane seat_pid <<<"$row"
  if [[ -n "$seat_pid" && "$seat_pid" != 0 ]] && kill -0 "$seat_pid" 2>/dev/null; then
    SEAT_STATE=live
    SEAT_WHY="holder pid ${seat_pid} alive"
    return 0
  fi
  [[ -n "$seat_pid" && "$seat_pid" != 0 ]] && pid_dead=1
  if [[ -n "$seat_pane" ]]; then
    pane_query
    if (( ! PANE_QUERY_OK )); then
      # The pane is unverifiable: only independent death evidence may condemn.
      if (( pid_dead )); then
        SEAT_STATE=dead; SEAT_WHY="holder pid ${seat_pid} dead"
      else
        SEAT_STATE=unknown; SEAT_UNVERIFIABLE=1; SEAT_WHY="pane query failed: ${PANE_QUERY_ERR}"
      fi
      return 0
    fi
    if pane_in_list "$seat_pane"; then
      SEAT_STATE=live; SEAT_WHY="pane ${seat_pane} present"
      return 0
    fi
    SEAT_STATE=dead; SEAT_WHY="pane ${seat_pane} absent"
    return 0
  fi
  if (( pid_dead )); then
    SEAT_STATE=dead; SEAT_WHY="holder pid ${seat_pid} dead"
    return 0
  fi
  SEAT_STATE=unknown; SEAT_WHY="no pid and no pane recorded"
}

TOTAL=${#WT_PATHS[@]}
COUNT_SEAT=0
COUNT_ROOT=0
COUNT_SAFE=0
COUNT_DIRTY=0
COUNT_UNMERGED=0
COUNT_LOCKED=0
COUNT_PRUNABLE=0
COUNT_EXT=0
COUNT_UNKNOWN=0
COUNT_ABANDON=0

declare -a REMOVE_PATHS=()
declare -a REMOVE_BRANCHES=()
declare -a REMOVE_FORCE_PATHS=()
declare -a REMOVE_FORCE_BRANCHES=()
declare -a REMOVE_ABANDON_PATHS=()
declare -a REMOVE_ABANDON_BRANCHES=()

printf 'repo: %s (base: %s, mode: %s%s)\n\n' "$ROOT_WT" "$BASE_REF" \
  "$([[ $APPLY -eq 1 ]] && printf 'APPLY' || printf 'DRY-RUN')" \
  "$([[ $SWARM_ONLY -eq 1 ]] && printf ' · swarm-only: slug %s' "$SLUG")"
printf '── registered worktrees (%d total)\n' "$TOTAL"

for ((i = 0; i < TOTAL; i++)); do
  wt="${WT_PATHS[i]}"
  head="${WT_HEADS[i]}"
  branch="${WT_BRANCHES[i]}"
  locked="${WT_LOCKED[i]}"
  prunable="${WT_PRUNABLE[i]}"
  short_head="${head:0:7}"

  # Check root
  wt_canon="$wt"
  [[ -d "$wt" ]] && wt_canon=$(cd "$wt" && pwd -P)
  if [[ "$wt_canon" == "$ROOT_WT" ]]; then
    COUNT_ROOT=$((COUNT_ROOT + 1))
    printf '  %-12s %s [%s @ %s] (root checkout)\n' "[ROOT]" "$wt" "$branch" "$short_head"
    continue
  fi

  # Swarm scoping: outside the namespace is not this sweep's business, even
  # under --apply --force. Foreign worktrees, personal branches and detached
  # trees (the arbiter's integration worktree) all land here and survive.
  if (( SWARM_ONLY )); then
    if [[ "$wt_canon" != "$SWARM_WT_DIR"/* || "$branch" != "swarm/${SLUG}"/* ]]; then
      COUNT_EXT=$((COUNT_EXT + 1))
      printf '  %-12s %s [%s @ %s] (outside swarm scope - preserved)\n' "[EXT]" "$wt" "$branch" "$short_head"
      continue
    fi
  fi

  # Merge status (needed by the seat decision and the classification below)
  is_merged=0
  ref_to_check="$head"
  if [[ "$branch" != "(detached)" ]]; then
    ref_to_check="refs/heads/$branch"
  fi
  if git -C "$TARGET" merge-base --is-ancestor "$ref_to_check" "$BASE_REF" 2>/dev/null; then
    is_merged=1
  fi

  # Seat decision. Without --swarm-only the ledger is trusted as today (a
  # recorded worktree_dir is preserved). With it, liveness is fail-closed:
  # live seats are preserved with their evidence, unknown seats are preserved
  # with a warning (unless the branch is merged — that is death evidence),
  # dead seats fall through to the normal classification.
  dead_seat=0
  if (( ! SWARM_ONLY )); then
    if [[ -n "$SEAT_ROWS" ]] && awk -F'|' -v d="$wt_canon" '$1 == d {found=1} END{exit !found}' <<<"$SEAT_ROWS"; then
      COUNT_SEAT=$((COUNT_SEAT + 1))
      printf '  %-12s %s [%s @ %s] (live seat in seats.json - preserved)\n' "[SEAT]" "$wt" "$branch" "$short_head"
      continue
    fi
  else
    seat_state "$wt_canon"
    case "$SEAT_STATE" in
      live)
        COUNT_SEAT=$((COUNT_SEAT + 1))
        printf '  %-12s %s [%s @ %s] (live seat: %s - preserved)\n' "[SEAT]" "$wt" "$branch" "$short_head" "$SEAT_WHY"
        continue
        ;;
      unknown)
        if [[ $is_merged -eq 1 && $SEAT_UNVERIFIABLE -eq 0 ]]; then
          dead_seat=1
          SEAT_WHY="branch merged into ${BASE_REF}"
        else
          COUNT_UNKNOWN=$((COUNT_UNKNOWN + 1))
          printf '  %-12s %s [%s @ %s] (liveness unknown - preserved)\n' "[UNKNOWN]" "$wt" "$branch" "$short_head"
          printf 'worktree-sweep: WARNING: seat %s kept — %s (fail-closed)\n' "${SEAT_NAME:-?}" "$SEAT_WHY" >&2
          continue
        fi
        ;;
      dead)
        dead_seat=1
        ;;
      none)
        # Not in the ledger: the sweep cannot know who owns it. Only provably
        # content-free work (merged and clean) is removed; dirty or unmerged
        # work is preserved — a sibling swarm's seats must never be pruned on
        # a missing ledger row.
        ;;
    esac
  fi

  # A lock is kept even when the directory is already gone. git worktree
  # prune will not remove it, and this sweep must not either. A dead seat's
  # lock is the "seated:" marker of a seat that no longer exists: it is
  # unlocked at removal time instead.
  if [[ $locked -eq 1 && $dead_seat -eq 0 ]]; then
    COUNT_LOCKED=$((COUNT_LOCKED + 1))
    printf '  %-12s %s [%s @ %s] (porcelain locked)\n' "[LOCKED]" "$wt" "$branch" "$short_head"
    continue
  fi

  # Check missing/prunable
  if [[ ! -d "$wt" || $prunable -eq 1 ]]; then
    COUNT_PRUNABLE=$((COUNT_PRUNABLE + 1))
    printf '  %-12s %s [%s] (directory missing or prunable)\n' "[MISSING]" "$wt" "$branch"
    continue
  fi

  # Check dirty state
  is_dirty=0
  dirty_desc=""
  if ! git -C "$wt" diff --quiet HEAD 2>/dev/null || ! git -C "$wt" diff --cached --quiet HEAD 2>/dev/null; then
    is_dirty=1
    dirty_desc="tracked modifications"
  fi
  untracked=$(git -C "$wt" ls-files --others --exclude-standard 2>/dev/null || true)
  if [[ -n "$untracked" ]]; then
    is_dirty=1
    if [[ -n "$dirty_desc" ]]; then
      dirty_desc="$dirty_desc + untracked files"
    else
      dirty_desc="untracked files"
    fi
  fi

  if [[ $is_merged -eq 1 && $is_dirty -eq 0 ]]; then
    COUNT_SAFE=$((COUNT_SAFE + 1))
    printf '  %-12s %s [%s @ %s]\n' "[SAFE]" "$wt" "$branch" "$short_head"
    REMOVE_PATHS+=("$wt")
    REMOVE_BRANCHES+=("$branch")
  elif [[ $is_dirty -eq 1 ]]; then
    COUNT_DIRTY=$((COUNT_DIRTY + 1))
    # SWEEP-2: dirty is not enough to condemn under --swarm-only. The `none`
    # case above promises "dirty or unmerged work is preserved" on a missing
    # ledger row, and amendment 1 requires positive death evidence — a
    # sibling swarm's live seat must never be salvaged out from under it.
    # Manual sweeps (no --swarm-only) keep the operator's explicit --force.
    if [[ $FORCE -eq 1 && ( $SWARM_ONLY -eq 0 || $dead_seat -eq 1 ) ]]; then
      printf '  %-12s %s [%s @ %s] (%s - will salvage/prune)\n' "[DIRTY!]" "$wt" "$branch" "$short_head" "$dirty_desc"
      REMOVE_FORCE_PATHS+=("$wt")
      REMOVE_FORCE_BRANCHES+=("$branch")
    else
      printf '  %-12s %s [%s @ %s] (%s - preserved)\n' "[DIRTY]" "$wt" "$branch" "$short_head" "$dirty_desc"
      if [[ $FORCE -eq 1 ]]; then
        printf 'worktree-sweep: WARNING: %s kept dirty — liveness not established (fail-closed)\n' "$wt" >&2
      fi
    fi
  else
    if [[ $dead_seat -eq 1 && $FORCE -eq 1 && $SWARM_ONLY -eq 1 ]]; then
      ahead_count=$(git -C "$TARGET" rev-list --count "${BASE_REF}..${ref_to_check}" 2>/dev/null || printf 'unknown')
      COUNT_ABANDON=$((COUNT_ABANDON + 1))
      printf '  %-12s %s [%s @ %s] (dead seat, %s commits ahead - will archive to salvage/)\n' \
        "[ABANDON]" "$wt" "$branch" "$short_head" "$ahead_count"
      REMOVE_ABANDON_PATHS+=("$wt")
      REMOVE_ABANDON_BRANCHES+=("$branch")
    else
      COUNT_UNMERGED=$((COUNT_UNMERGED + 1))
      ahead_count=$(git -C "$TARGET" rev-list --count "${BASE_REF}..${ref_to_check}" 2>/dev/null || printf 'unknown')
      printf '  %-12s %s [%s @ %s] (%s commits ahead - preserved)\n' "[UNMERGED]" "$wt" "$branch" "$short_head" "$ahead_count"
    fi
  fi
done

printf '\n── audit summary\n'
printf '  Total: %d | Root: %d | Safe to prune: %d | Missing: %d | Dirty: %d | Unmerged: %d | Locked: %d | Seated: %d | Outside scope: %d | Unknown: %d | Abandoned: %d\n' \
  "$TOTAL" "$COUNT_ROOT" "$COUNT_SAFE" "$COUNT_PRUNABLE" "$COUNT_DIRTY" "$COUNT_UNMERGED" "$COUNT_LOCKED" "$COUNT_SEAT" \
  "$COUNT_EXT" "$COUNT_UNKNOWN" "$COUNT_ABANDON"

if [[ $APPLY -eq 0 ]]; then
  if (( COUNT_SAFE > 0 || COUNT_PRUNABLE > 0 )); then
    printf '\nRun with --apply to remove %d safe worktree(s) and prune metadata.\n' "$((COUNT_SAFE + COUNT_PRUNABLE))"
  else
    printf '\nWorktree state is clean; nothing to prune.\n'
  fi
  exit 0
fi

# APPLY MODE
printf '\n── applying worktree sweep\n'

# 1. Prune missing/stale worktrees
if (( COUNT_PRUNABLE > 0 )); then
  git -C "$TARGET" worktree prune >/dev/null 2>&1 || true
  printf '  ✓ pruned stale/missing worktree metadata\n'
fi

# 2. Remove safe clean worktrees (a dead seat's lock is unlocked first — the
#    lock is the marker of a seat that no longer exists)
for ((j = 0; j < ${#REMOVE_PATHS[@]}; j++)); do
  wt_to_remove="${REMOVE_PATHS[j]}"
  br="${REMOVE_BRANCHES[j]}"
  git -C "$TARGET" worktree unlock "$wt_to_remove" >/dev/null 2>&1 || true
  if git -C "$TARGET" worktree remove "$wt_to_remove" 2>/dev/null; then
    printf '  ✓ removed worktree: %s [%s]\n' "$wt_to_remove" "$br"
  else
    printf '  ✗ failed to remove worktree: %s\n' "$wt_to_remove" >&2
  fi
done

# 3. Dead-seat salvage (amendment 2): the complete final state survives.
#    Clean-but-unmerged dead seats are auto-committed here too, so their
#    branch rename carries every commit; the worktree itself is clean already.
for ((j = 0; j < ${#REMOVE_ABANDON_PATHS[@]}; j++)); do
  wt_ab="${REMOVE_ABANDON_PATHS[j]}"
  br_ab="${REMOVE_ABANDON_BRANCHES[j]}"
  name_ab=$(basename "$wt_ab")
  ts=$(date +%s)
  salvage_branch="salvage/${SLUG}/${name_ab}-${ts}"
  git -C "$TARGET" worktree unlock "$wt_ab" >/dev/null 2>&1 || true
  if git -C "$wt_ab" branch -m "$salvage_branch" 2>/dev/null \
     && git -C "$TARGET" worktree remove "$wt_ab" 2>/dev/null; then
    printf '  ✓ archived dead seat %s: branch %s -> %s\n' "$name_ab" "$br_ab" "$salvage_branch"
  else
    printf '  ✗ failed to archive dead seat: %s\n' "$wt_ab" >&2
  fi
done

# 4. Handle force removals if any
for ((j = 0; j < ${#REMOVE_FORCE_PATHS[@]}; j++)); do
  wt_to_force="${REMOVE_FORCE_PATHS[j]}"
  br_force="${REMOVE_FORCE_BRANCHES[j]}"
  name=$(basename "$wt_to_force")
  ts=$(date +%s)
  salvage_branch=""
  salvage_dir="${TARGET}/.herdr-swarm/salvage/${name}-${ts}"

  # Every save step must succeed before anything is removed; any failure
  # keeps the worktree and says so.
  if [[ -n "$(git -C "$wt_to_force" ls-files --others --ignored --exclude-standard 2>/dev/null | head -n1)" ]]; then
    printf '  ✗ kept %s: git-ignored files present (not salvaged)\n' "$wt_to_force" >&2
    continue
  fi
  salvage_ok=1
  untracked_files=$(git -C "$wt_to_force" ls-files --others --exclude-standard 2>/dev/null || true)
  if [[ -n "$untracked_files" ]]; then
    while IFS= read -r uf; do
      [[ -n "$uf" ]] || continue
      mkdir -p "${salvage_dir}/$(dirname "$uf")" \
        && cp -R "${wt_to_force}/${uf}" "${salvage_dir}/${uf}" || salvage_ok=0
    done <<<"$untracked_files"
  fi
  if (( salvage_ok == 0 )); then
    printf '  ✗ kept %s: salvage copy failed (see %s)\n' "$wt_to_force" "$salvage_dir" >&2
    continue
  fi
  [[ -z "$untracked_files" ]] || printf '  ✓ salvaged untracked files from %s to %s\n' "$name" "$salvage_dir"

  if (( SWARM_ONLY )); then
    # Amendment 2: auto-commit the complete final state (add -A covers
    # tracked modifications and untracked files alike), then move the stale
    # branch into the salvage namespace. The salvage branch IS the final
    # state; the cp -R copy above is the human-browsable duplicate.
    salvage_branch="salvage/${SLUG}/${name}-${ts}"
    if git -C "$wt_to_force" add -A \
       && { git -C "$wt_to_force" diff --cached --quiet HEAD 2>/dev/null \
            || git -C "$wt_to_force" commit -q -m "worktree-sweep: salvage of ${br_force} at ${ts}"; } \
       && git -C "$wt_to_force" branch -m "$salvage_branch" \
       && git -C "$TARGET" show-ref --verify --quiet "refs/heads/${salvage_branch}"; then
      printf '  ✓ auto-committed and renamed %s -> %s\n' "$br_force" "$salvage_branch"
    else
      printf '  ✗ kept %s: salvage commit/rename failed\n' "$wt_to_force" >&2
      continue
    fi
  elif ! git -C "$wt_to_force" diff --quiet HEAD 2>/dev/null || ! git -C "$wt_to_force" diff --cached --quiet HEAD 2>/dev/null; then
    cp_branch="checkpoint/${br_force}-${ts}"
    if git -C "$wt_to_force" add -u \
       && git -C "$wt_to_force" commit -q -m "worktree-sweep: force checkpoint at ${ts}" \
       && git -C "$wt_to_force" branch -f "$cp_branch" HEAD \
       && git -C "$wt_to_force" diff --quiet HEAD && git -C "$wt_to_force" diff --cached --quiet HEAD; then
      printf '  ✓ checkpointed tracked changes to %s\n' "$cp_branch"
    else
      printf '  ✗ kept %s: checkpoint commit failed\n' "$wt_to_force" >&2
      continue
    fi
  fi

  # Audit note: seat, branch, timestamp — findable long after the tree is gone.
  mkdir -p "$salvage_dir"
  {
    printf 'seat: %s\n' "$name"
    printf 'branch: %s\n' "$br_force"
    printf 'salvage branch: %s\n' "${salvage_branch:-none}"
    printf 'timestamp: %s\n' "$ts"
    printf 'worktree: %s\n' "$wt_to_force"
  } > "${salvage_dir}/AUDIT.txt"

  git -C "$TARGET" worktree unlock "$wt_to_force" 2>/dev/null || true
  if git -C "$TARGET" worktree remove --force "$wt_to_force" 2>/dev/null; then
    printf '  ✓ force removed worktree: %s\n' "$wt_to_force"
  else
    printf '  ✗ failed to force remove worktree: %s\n' "$wt_to_force" >&2
  fi
done

# Final git worktree prune
git -C "$TARGET" worktree prune >/dev/null 2>&1 || true
printf '\nSweep complete.\n'
