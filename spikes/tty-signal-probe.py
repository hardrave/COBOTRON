#!/usr/bin/env python3
"""Throwaway spike harness for spikes/tty-signal.cob.

Question: when a GnuCOBOL program has put the terminal into raw mode and is
then killed by SIGTERM or SIGHUP, does libcob restore the terminal, or does
the process die leaving the terminal raw?

We cannot answer this from the agent's shell because it has no real terminal.
So we allocate a pseudo-terminal (pty), run the COBOL probe attached to the
slave side, record the slave's termios before anything happens, wait for the
probe to put the pty in raw mode, kill it with the signal under test, and then
read the slave's termios again. The termios state lives in the pty, not the
process, so it survives the child's death and tells us exactly what the
terminal was left in.

The probe never restores the terminal itself, so any restoration we observe
would have to come from libcob.
"""

import os
import select
import signal
import subprocess
import sys
import termios
import time

BIN = sys.argv[1] if len(sys.argv) > 1 else "build/tty-signal"

ECHO = termios.ECHO
ICANON = termios.ICANON


def lflags(fd):
    """(ECHO on?, ICANON on?) for the terminal behind fd."""
    lflag = termios.tcgetattr(fd)[3]
    return bool(lflag & ECHO), bool(lflag & ICANON)


def describe(echo, icanon):
    bits = []
    bits.append("ECHO " + ("on" if echo else "OFF"))
    bits.append("ICANON " + ("on" if icanon else "OFF"))
    cooked = echo and icanon
    return f"{', '.join(bits)}  ({'cooked' if cooked else 'RAW'})"


def wait_for_marker(master_fd, deadline):
    buf = b""
    while time.time() < deadline:
        r, _, _ = select.select([master_fd], [], [], 0.2)
        if master_fd in r:
            try:
                data = os.read(master_fd, 4096)
            except OSError:
                break
            if not data:
                break
            buf += data
            if b"RAW-SET" in buf:
                return True, buf
    return False, buf


def drain(master_fd, seconds=0.3):
    out = b""
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([master_fd], [], [], 0.1)
        if master_fd in r:
            try:
                data = os.read(master_fd, 4096)
            except OSError:
                break
            if not data:
                break
            out += data
        else:
            break
    return out


def exit_reason(rc):
    if rc < 0:
        try:
            name = signal.Signals(-rc).name
        except ValueError:
            name = f"signal {-rc}"
        return f"killed by {name}"
    return f"exited normally (status {rc})"


def run_case(signame, sig):
    master, slave = os.openpty()
    try:
        before = lflags(slave)
        proc = subprocess.Popen(
            [BIN], stdin=slave, stdout=slave, stderr=slave, close_fds=True
        )

        got, out = wait_for_marker(master, time.time() + 5.0)
        # Let the probe settle into pause() after printing the marker.
        time.sleep(0.2)
        during = lflags(slave)

        proc.send_signal(sig)
        swallowed = False
        try:
            rc = proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            swallowed = True
            proc.send_signal(signal.SIGKILL)
            rc = proc.wait()

        out += drain(master)
        after = lflags(slave)
    finally:
        os.close(master)
        os.close(slave)

    text = out.decode("latin-1", "replace").replace("\r", "")
    libcob_lines = [
        ln for ln in text.splitlines() if ln and ln.strip() != "RAW-SET"
    ]

    print(f"=== kill with {signame} ===")
    print(f"  before raw mode : {describe(*before)}")
    print(f"  raw mode set    : {describe(*during)}  (marker seen: {got})")
    print(f"  process exit    : {exit_reason(rc)}"
          + ("  [SIGTERM swallowed; had to SIGKILL]" if swallowed else ""))
    if libcob_lines:
        print(f"  libcob/output   : {libcob_lines}")
    else:
        print("  libcob/output   : (nothing besides the RAW-SET marker)")
    print(f"  after death     : {describe(*after)}")
    restored = after == before
    print("  --> terminal "
          + ("RESTORED by libcob" if restored
             else "LEFT RAW (libcob did not restore it)"))
    print()
    return restored


def main():
    if not os.path.exists(BIN):
        sys.exit(f"probe binary not found: {BIN}")
    results = {}
    for signame, sig in (("SIGTERM", signal.SIGTERM), ("SIGHUP", signal.SIGHUP)):
        results[signame] = run_case(signame, sig)

    any_restored = any(results.values())
    print("VERDICT:", "libcob restores the terminal on at least one signal"
          if any_restored
          else "libcob does NOT restore the terminal; the program must do it")


if __name__ == "__main__":
    main()
