---
id: DOC-1
title: "User guide: Startup Self-Healing & Worktree Management"
type: wayfinder:task
status: backlog
assignee: docs
blocked_by: SWEEP-1, SEAT-1, HYG-1
owns: docs/user-guide.md
parent: maps/startup-resilience-and-worktree-hygiene.md
---

# DOC-1: startup self-healing user documentation

Design §4.E. Lands last: it documents shipped behavior, not the spec.

## Intended Outcome

A reader of `docs/user-guide.md` knows what startup does automatically — the pre-flight sweep, the salvage policy, seat respawn, hygiene clearance — where salvaged work lives, how to recover it, and what a fatal boot failure after retries means. No operator needs to read the spec to operate the feature.

## Done-Criteria

1. A "Startup Self-Healing & Worktree Management" section covering: the automatic pre-flight sweep and its scope (swarm worktrees only); what fail-closed liveness means for the operator — inconclusive evidence preserves the worktree and warns, including when a sibling swarm is running; the salvage policy (auto-commit onto the renamed `salvage/${PROJECT_SLUG}/<seat>-<timestamp>` branch, untracked copies under `.herdr-swarm/salvage/`); seat recovery and the retry policy; and the hygiene clearances with their never-touch list.
2. A recovery runbook: finding salvage branches, inspecting them, and restoring work into a worktree or checkout — commands a reader can copy.
3. Every claim matches shipped behavior, verified against SWEEP-1, SEAT-1, and HYG-1 as landed — this ticket is blocked by all three for that reason.

## Verification Step

```bash
# every command and path the section names exists in the shipped tree:
grep -n 'salvage\|worktree-sweep' docs/user-guide.md
make check
```
