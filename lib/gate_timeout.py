#!/usr/bin/env python3
"""lib/gate_timeout.py — timeout(1) for a suite gate on a host without coreutils (GATE-HERM-2).

  gate_timeout.py SECONDS COMMAND [ARG...]

lib/common.sh gate_exec runs `timeout SECONDS env -i ... sh -c CMD`, and runs
this instead when neither timeout(1) nor gtimeout(1) exists. It behaves like
GNU timeout where the gate call sites observe it:

  expiry          COMMAND ran past SECONDS: TERM to its whole process group,
                  then KILL 5 s later. Exit 124. Stricter than bare
                  `timeout N`, which waits forever on a TERM-trapping suite.
  otherwise       COMMAND's own exit status; killed by signal N, 128 + N.
  forwarding      TERM, INT or HUP received here go to that group first, then
                  this process dies by the same signal, so a shell waiting on
                  it sees 128 + N.
  runner failure  a status of this runner's own: 125. Never 0, never the
                  suite's.

COMMAND starts in a session of its own, so it is in a process group of its
own: a signal aimed at the gate (Ctrl-C on the inline path) reaches this
runner, not the suite. This runner runs in the caller's environment; only
COMMAND sees the allowlist.

Exit codes: 124 expired · 125 this runner failed (bad arguments, could not
start) · 126/127 COMMAND could not be executed / was not found · 128+N
COMMAND died by signal N.
"""

import os
import re
import signal
import subprocess
import sys
import time
import traceback

GRACE = 5.0            # seconds between TERM and KILL: the headless spawn's grace
POLL = 0.05            # seconds between checks while the command runs
EXPIRED = 124
RUNNER_FAILED = 125
FORWARDED = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
UNIT = {"s": 1, "m": 60, "h": 3600, "d": 86400}
_INTERVAL = re.compile("[0-9]+(?:[.][0-9]+)?[smhd]?")

_group = None          # the command's process group id, once it has started
_received = None       # first signal received, if any
_forwarded = False     # whether the command's group has had that signal


def _forward(signum, _frame):
    # A signal handler: record and pass the signal on, nothing slower. The
    # waiting loop escalates to KILL if the command outlives the grace, and
    # passes the signal on itself when one lands before there is a group.
    global _received, _forwarded
    if _received is None:
        _received = signum
    if _group is not None:
        _forwarded = _signal_group(_group, signum) or _forwarded


def _signal_group(pgid, sig):
    # False only when no process is left in the group. Never signal with no
    # group: os.killpg(None, sig) would hit this runner's own group.
    if pgid is None:
        return False
    try:
        os.killpg(pgid, sig)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _settle(pgid, until):
    # Leave nothing running in the group. The command itself has been reaped;
    # a grandchild it spawned may still be there, so give it what remains of
    # the grace, then make sure.
    while until is not None and time.monotonic() < until:
        if not _signal_group(pgid, 0):
            return
        time.sleep(POLL)
    _signal_group(pgid, signal.SIGKILL)


def _die(sig):
    # End as GNU timeout does after forwarding: by the signal itself.
    sys.stdout.flush()
    sys.stderr.flush()
    try:
        signal.signal(sig, signal.SIG_DFL)
    except (OSError, RuntimeError, ValueError):
        pass
    os.kill(os.getpid(), sig)
    sys.exit(128 + sig)


def _seconds(text):
    # SECONDS as timeout(1) reads DURATION: a number with an optional s, m, h
    # or d suffix. 0 disables the bound. None when invalid.
    if not _INTERVAL.fullmatch(text):
        return None
    unit = text[-1]
    number = float(text[:-1] if unit in UNIT else text)
    return number * UNIT.get(unit, 1)


def _run(seconds, command):
    global _group, _forwarded
    try:
        proc = subprocess.Popen(command, start_new_session=True)
    except FileNotFoundError:
        print("gate_timeout: failed to run command '%s': No such file or directory" % command[0],
              file=sys.stderr)
        return 127
    except PermissionError:
        print("gate_timeout: failed to run command '%s': Permission denied" % command[0],
              file=sys.stderr)
        return 126
    except OSError as exc:
        print("gate_timeout: failed to run command '%s': %s" % (command[0], exc.strerror or exc),
              file=sys.stderr)
        return RUNNER_FAILED

    _group = proc.pid          # session leader: its pid is the group id
    deadline = None if seconds == 0 else time.monotonic() + seconds
    stop_at = None             # when the group gets KILL
    expired = False
    rc = None
    try:
        while rc is None:
            rc = proc.poll()
            now = time.monotonic()
            if not expired and _received is None:
                if deadline is None or now < deadline:
                    if rc is None:
                        time.sleep(POLL)
                    continue
                expired = True
                _signal_group(_group, signal.SIGTERM)
            if _received is not None and not _forwarded:
                # It landed before the group existed. Pass it on now.
                _forwarded = True
                _signal_group(_group, _received)
            # Expired, or a signal is being forwarded: the group has had TERM.
            if stop_at is None:
                stop_at = now + GRACE
            if rc is None and now >= stop_at:
                stop_at = None
                _signal_group(_group, signal.SIGKILL)
            if rc is None:
                time.sleep(POLL)
    except BaseException:
        _signal_group(_group, signal.SIGKILL)
        raise

    if expired or _received is not None:
        _settle(_group, stop_at)
    if _received is not None:
        _die(_received)
    if expired:
        return EXPIRED
    return proc.returncode if proc.returncode >= 0 else 128 - proc.returncode


def main(argv):
    if len(argv) < 2:
        print("usage: gate_timeout.py SECONDS COMMAND [ARG...]", file=sys.stderr)
        return RUNNER_FAILED
    seconds = _seconds(argv[0])
    if seconds is None:
        print("gate_timeout: invalid time interval '%s'" % argv[0], file=sys.stderr)
        return RUNNER_FAILED

    # A background job inherits SIGINT ignored; it stays ignored, as the
    # parent asked. Anything else is forwarded.
    for sig in FORWARDED:
        if signal.getsignal(sig) != signal.SIG_IGN:
            signal.signal(sig, _forward)
    if _received is not None:
        _die(_received)
    return _run(seconds, argv[1:])


def _guard(argv):
    # Nothing in this runner may pass for the suite's status. main() and
    # _run() already turn what they can see into exit codes; anything else
    # is a defect here, and a defect here is 125 (the arbiter reads that as
    # "runner failed", never as a failing suite).
    try:
        return main(argv)
    except SystemExit:
        raise
    except BaseException:
        traceback.print_exc()
        print("gate_timeout: the runner itself failed; this is not the suite's status",
              file=sys.stderr)
        return RUNNER_FAILED


if __name__ == "__main__":
    sys.exit(_guard(sys.argv[1:]))
