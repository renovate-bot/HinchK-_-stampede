# Map: Startup Resilience & Worktree Hygiene

Parent spec: [2026-11-13 startup resilience & worktree hygiene design](../docs/superpowers/specs/2026-11-13-startup-resilience-and-worktree-hygiene-design.md) — approved with amendments 2026-12-04; spec §6 binds where it differs from §1–§5.

Goal: `stampede up` is self-healing. Pre-flight worktree reconciliation with fail-closed liveness, salvage that never loses work, seat respawn instead of boot abortion, consolidated startup hygiene.

| Ticket | Scope | Status |
|---|---|---|
| [SWEEP-1](tickets/sweep-1-startup-worktree-reconciliation.md) | §4.A+§4.B, amendments 1–2: swarm-scoped auto-sweep, fail-closed liveness, auto-commit salvage | resolved (PR #191, 433da58) |
| [SEAT-1](tickets/seat-1-self-healing-seating.md) | §4.C, amendments 3–4: self-healing seating, all four abort sites retryable | resolved (PR #193, 32db5bf) |
| [SWEEP-2](tickets/sweep-2-dirty-path-dead-seat-gate.md) | SWEEP-1 post-merge review defect: dirty path needs the dead-seat gate under `--swarm-only` | resolved (PR #195, 42f6d95) |
| [SALV-1](tickets/salv-1-one-salvage.md) | architecture review #3 phase B: one `worktree_salvage` core shared by sweep and teardown (amendment 2 everywhere) | resolved (PR #196, e8c982c) |
| [HYG-1](tickets/hyg-1-startup-hygiene.md) | §4.D.1–2 minus flags (amendments 5, 8): startup lock/gate-tmp hygiene | in_progress |
| [DOC-1](tickets/doc-1-startup-self-healing-user-docs.md) | §4.E: user-guide self-healing section | in_progress |

Order: SWEEP-1 first; SEAT-1 is blocked by it (its provisioning retry calls the reconciliation). HYG-1 is independent of the startup tickets. DOC-1 is blocked by all three and lands last, documenting shipped behavior. SWEEP-2 is a defect follow-up on SWEEP-1's dirty path. The advancement-repo hygiene item is cross-repo follow-up recorded in spec §6.6 — no stampede ticket.

HYG-1 and DOC-1 share one branch, HYG-1's commit first. HYG-1 rides on [SEATMOD-2](tickets/seatmod-2-console-helpers-keep-caller-bad.md), a defect in the SEATMOD-1 merge that left twelve test suites unable to count a failed assertion; until it lands, a green suite is not evidence for those twelve.
