---
id: DOC-1
title: "User guide: Startup Self-Healing & Worktree Management"
type: wayfinder:task
status: in_progress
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

## As written (2026-12-04)

One new section in `docs/user-guide.md`, placed after *Launch*: **Startup self-healing and worktree management** — the guide's sentence-case form of the title in done-criterion 1, as every other heading there is sentence case. Seven subsections: What every launch does; The worktree sweep; Where saved work goes; Seat recovery; When startup stops; Startup hygiene; Recover saved work. Two existing passages were brought into line and point at it: the *Stop deliberately* and *Audit and sweep worktrees* bullets.

**Sequence.** HYG-1's commit (`c653df9`) precedes this ticket's on the branch, so the section documents HYG-1 as landed code. `lib/tickets.py eligible` still answers `blocked by: HYG-1` at this point, which is correct: HYG-1 is not resolved on `main` until its PR merges.

**Design §4.E.2** (`CLAUDE.md` documents `scripts/worktree-sweep.sh`) shipped with SWEEP-1 — `CLAUDE.md:41-43`, pinned by `tests/test_worktree_sweep.sh` cell 13b. Unchanged here.

**The other two docs.** The `CHANGELOG.md` `[Unreleased]` entry for startup hygiene names this section; it rides under HYG-1, because HYG-1 is the change and this ticket documents it. `docs/lib-guide.md` is a contributor document, not an operator one, and is HYG-1's as well.

**Every claim was checked against the code and against a real run**, not against the design or the ticket text. A salvage was produced with the real sweep and the real teardown in scratch repositories, and each runbook command was run against what they left. That corrected five statements the first draft had wrong or loose:

1. "A worktree holding git-ignored files is never removed" is false. When the seat is dead and the worktree is merged and clean, the sweep removes it and the ignored files go unsaved. It is kept only when there is work to save as well.
2. The salvage branch is complete by itself (the save commit is `git add -A`), so the runbook needs no "copy the untracked files across" step. The salvage directory is a browsable second copy.
3. The salvage branch and the salvage directory take separate `date` calls and can differ by a second. `AUDIT.txt` names the *original* branch; it is written before the rename.
4. The manual sweep (`--apply --force` without `--swarm-only`) never removes a locked seat worktree, and keeps everything the seat ledger records.
5. The opening sentence's "nothing is deleted unsaved" became the narrower claim that is true, with the ignored-file exception named.

A claim check maps 81 paths, commands, knobs, branch patterns, quoted messages and code sites from the section to evidence in the tree: 81 passed, 0 failed.
