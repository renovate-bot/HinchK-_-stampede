#!/usr/bin/env python3
"""lib/tickets.py — the one Ticket Eligibility module (ELIG-1, ADR 0020).

Answers exactly three bash-facing questions (CONTEXT.md §16):

  record ID_OR_FILE --repo DIR   parsed frontmatter as one JSON object
  eligible ID_OR_FILE --mode M --seat S --repo DIR
                                 "eligible" or "ineligible: REASON"
  claims --repo DIR              every ticket holding its `owns:` paths

Frontmatter only, `id:` canonical (ADR 0020 decision 5). Partition and
headless ask this module; they never parse ticket files themselves.
Exit codes: record 0/1 (found / no such ticket); eligible 0/1/2 (eligible /
ineligible / no such ticket); claims always 0.
"""

import argparse
import json
import re
import sys
from pathlib import Path

# ── status vocabulary: four categories, one home (ADR 0020) ────────────────
INTAKE = ("backlog", "queued", "ready")
CLAIMED = ("in_progress", "review")          # in-flight statuses found in code
PARKED = ("blocked", "paused")
TERMINAL = ("resolved", "closed", "done", "superseded", "integrated", "promoted")

# Per dispatch mode, inside the module and never in config: the intake set is
# safety policy, not operator preference. Headless keeps ADR 0015's
# backlog|queued; the interactive paths may also take staged `ready` work.
MODE_INTAKE = {
    "headless": {"backlog", "queued"},
    "interactive": {"backlog", "ready", "queued"},
    "bounded-looper": {"backlog", "ready", "queued"},
}

# `arch` is the canonical ticket spelling of the architect role; the agy-*
# seat names carry their role (lib/roles.py vocabulary).
ROLE_ALIASES = {"arch": "architect", "agy-docs": "docs", "agy-gh": "gh"}

# Ledger statuses that mean a terminal ticket's work has fully landed; any
# other ledger entry (queued, conflict, integration_red, …) holds the claim.
LEDGER_RELEASED = {"integrated", "promoted"}

_TICKET_DIRS = ("maps/tickets", ".herdr-swarm/tickets")


def _category(status):
    if status is None:
        return "missing"
    if status in INTAKE:
        return "intake"
    if status in CLAIMED:
        return "claimed"
    if status in PARKED:
        return "parked"
    if status in TERMINAL:
        return "terminal"
    return "unknown"


def _parse_frontmatter(path):
    """Frontmatter only: keys read between the leading --- fences, never
    from the body. `owns:` followed by a YAML block list is malformed."""
    rec = {
        "id": None, "file": str(path), "status": None, "category": "missing",
        "assignee": None, "blocked_by": [], "owns_raw": None,
        "owns_malformed": False,
    }
    lines = path.read_text(errors="replace").splitlines()
    if not lines or lines[0].strip() != "---":
        rec["id"] = path.stem
        return rec
    fields, saw_owns = {}, False
    for line in lines[1:]:
        if line.strip() == "---":
            break
        if saw_owns and line.lstrip().startswith("-"):
            rec["owns_malformed"] = True
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_-]*):\s*(.*)$", line)
        if not m:
            continue
        key, val = m.group(1), m.group(2).strip().strip("\"'")
        fields.setdefault(key, val)
        saw_owns = key == "owns"
    rec["status"] = fields.get("status") or None
    rec["category"] = _category(rec["status"])
    rec["assignee"] = fields.get("assignee") or None
    if "owns" in fields:
        rec["owns_raw"] = fields["owns"]
    for key in ("blocked_by", "depends_on"):
        raw = fields.get(key)
        if raw:
            ids = [i.strip().strip("\"'[]") for i in raw.split(",")]
            rec["blocked_by"] += [i for i in ids if i]
    if rec["id"] is None:
        rec["id"] = fields.get("id") or path.stem
    return rec


def _ticket_files(repo):
    for d in _TICKET_DIRS:
        p = repo / d
        if p.is_dir():
            for f in sorted(p.glob("*.md")):
                yield f


def _load_index(repo):
    """id → record. The frontmatter id: wins; the filename is a fallback for
    files that declare none (ADR 0020 decision 5 tolerates legacy files)."""
    by_id, by_file = {}, {}
    for f in _ticket_files(repo):
        rec = _parse_frontmatter(f)
        by_file[str(f)] = rec
        by_id.setdefault(rec["id"], rec)
    return by_id, by_file


def _find(repo, id_or_file):
    by_id, by_file = _load_index(repo)
    p = Path(id_or_file)
    if p.is_file() and str(p) in by_file:
        return by_file[str(p)]
    if p.is_file():                        # a file outside the ticket dirs
        return _parse_frontmatter(p)
    return by_id.get(id_or_file)


def _ledger_open_ids(repo):
    """Terminal tickets whose work is queued for the arbiter but not yet
    integrated/promoted (ADR 0020 decision 4). Missing ledger: none."""
    integ = repo / ".herdr-swarm" / "integration.jsonl"
    open_ids = set()
    if not integ.is_file():
        return open_ids
    for line in integ.read_text(errors="replace").splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if str(row.get("ticket", "")) and row.get("status") not in LEDGER_RELEASED:
            open_ids.add(str(row["ticket"]))
    return open_ids


def _seat_identity(value):
    """Seat or role string → (role, seat-number-or-None), or None when the
    value names neither a role nor a seat. Accepts seat keys (arch_1), agent
    base names (arch-1) and namespaced names (arch-1-stampede, whose role
    prefix may itself be an alias: agy-docs-stampede → docs)."""
    parts = value.replace("_", "-").split("-")
    for take in (2, 1):                     # longest role/alias prefix wins
        if len(parts) < take:
            continue
        prefix = "-".join(parts[:take])
        role = ROLE_ALIASES.get(prefix)
        if role is None and prefix in {"looper", "pm", "gh", "docs", "helper", "architect"}:
            role = prefix
        if role is not None:
            rest = parts[take:]
            number = rest[0] if rest and rest[0].isdigit() else None
            return role, number
    return None


def _assignee_reason(assignee, seat):
    if assignee == "human":                 # never dispatchable (decision 3)
        return "assignee: human"
    me = _seat_identity(seat)
    if me is None:
        return "unknown seat: " + seat
    want = _seat_identity(assignee)
    if want is None:
        return "unknown assignee"
    if want[1] is None:                     # a role: any seat of that role
        return None if want[0] == me[0] else "assignee: " + assignee
    return None if want == me else "assignee: " + assignee


def _open_blockers(rec, repo):
    by_id, _ = _load_index(repo)
    open_ids = []
    for bid in rec["blocked_by"]:
        blocker = by_id.get(bid)
        if blocker is None or blocker["category"] != "terminal":
            # A blocker with no ticket file counts as open (fail-closed).
            open_ids.append(bid)
    return open_ids


def _eligible(rec, mode, seat, repo):
    """None when eligible; a one-line reason when not."""
    status = rec["status"]
    if status is None:
        return "no status"
    if rec["category"] == "unknown":
        return "unknown status: " + status
    if status not in MODE_INTAKE.get(mode, set()):
        return "status: " + status
    if rec["assignee"]:
        reason = _assignee_reason(rec["assignee"], seat)
        if reason:
            return reason
    open_ids = _open_blockers(rec, repo)
    if open_ids:
        return "blocked by: " + ", ".join(open_ids)
    return None


def _is_claim(rec, ledger_open):
    cat = rec["category"]
    if cat == "claimed":
        return True
    if cat in ("missing", "unknown"):
        return True                          # fail-closed (decision 2)
    if cat == "terminal":
        return rec["status"] != "superseded" and rec["id"] in ledger_open
    return False                             # intake and parked hold nothing


def main(argv):
    ap = argparse.ArgumentParser(prog="tickets.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p_rec = sub.add_parser("record")
    p_rec.add_argument("ticket")
    p_elig = sub.add_parser("eligible")
    p_elig.add_argument("ticket")
    p_elig.add_argument("--mode", required=True)
    p_elig.add_argument("--seat", required=True)
    p_claims = sub.add_parser("claims")
    for p in (p_rec, p_elig, p_claims):
        p.add_argument("--repo", default=".")
    args = ap.parse_args(argv)
    # The caller's path form is preserved (no symlink resolution): lease
    # records and test assertions compare ticket paths as strings.
    repo = Path(args.repo)

    if args.cmd == "record":
        rec = _find(repo, args.ticket)
        if rec is None:
            print("tickets: no ticket %s under %s" % (args.ticket, repo),
                  file=sys.stderr)
            return 1
        print(json.dumps(rec))
        return 0

    if args.cmd == "eligible":
        rec = _find(repo, args.ticket)
        if rec is None:
            print("tickets: no ticket %s under %s" % (args.ticket, repo),
                  file=sys.stderr)
            return 2
        reason = _eligible(rec, args.mode, args.seat, repo)
        if reason is None:
            print("eligible")
            return 0
        print("ineligible: " + reason)
        return 1

    # claims: TSV "id \t status \t owns_raw" for every ticket holding paths
    ledger_open = _ledger_open_ids(repo)
    for rec in _load_index(repo)[0].values():
        if _is_claim(rec, ledger_open):
            status = rec["status"] if rec["status"] is not None else ""
            owns = rec["owns_raw"] if rec["owns_raw"] is not None else ""
            print("%s\t%s\t%s" % (rec["id"], status, owns))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
