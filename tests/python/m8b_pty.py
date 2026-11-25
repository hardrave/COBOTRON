"""Shared pseudo-terminal harness for the six M8b full-screen pty checks (task 5.2).

The M8a integration checks each embed a bespoke pty helper in a shell heredoc.
M8b has six checks that all need the same machinery -- a real pty with a known
geometry, a reactive drive loop that waits on `USER:` prompts, a global 180 s
watchdog that kills the launched process on expiry, and the scroll-region-aware
`Screen` model (task 5.1) to read the reconstructed grid -- so that machinery
lives here once and the six drivers import it.

Everything OS-facing is Python stdlib (`os.openpty`, `termios`, `select`,
`subprocess`); the runtime under test is the real `build/cobotron` (or the
launcher) and the model is loaded for real, exactly as the M8a pty checks do.
No COBOL or model code is touched -- this is test harness only.
"""

from __future__ import annotations

import fcntl
import os
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]

# The per-check watchdog (requirement 12.8): each check runs the model once and
# must terminate the launched process and report a non-zero exit WITHOUT the
# pass line if the whole interaction has not finished within this many seconds.
WATCHDOG = 180.0

ESC = b"\x1b"


# --------------------------------------------------------------------------
# termios helpers
# --------------------------------------------------------------------------


def set_cooked(fd: int, rows: int = 24, cols: int = 80) -> None:
    """Put the pty slave into a known cooked geometry (the M8a set_cooked)."""
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    iflag, oflag, cflag, lflag, ispeed, ospeed, cc = termios.tcgetattr(fd)
    oflag |= termios.OPOST | termios.ONLCR
    lflag |= termios.ECHO | termios.ICANON | termios.ISIG | termios.IEXTEN
    iflag |= termios.ICRNL | termios.IXON | termios.BRKINT
    termios.tcsetattr(fd, termios.TCSANOW, [iflag, oflag, cflag, lflag, ispeed, ospeed, cc])


def lflags(fd: int) -> tuple[bool, bool]:
    """(ECHO on?, ICANON on?) for the pty fd -- i.e. cooked vs raw."""
    lflag = termios.tcgetattr(fd)[3]
    return bool(lflag & termios.ECHO), bool(lflag & termios.ICANON)


def is_cooked(echo: bool, icanon: bool) -> bool:
    """Cooked means both ECHO and ICANON are on (the interactive terminal state)."""
    return echo and icanon


# --------------------------------------------------------------------------
# the logo, read from banner.cpy (the authority for the centering check)
# --------------------------------------------------------------------------


def read_logo_rows() -> list[str]:
    """The three Logo rows exactly as banner.cpy stores them (the M8c block art).

    The pinned-header check centers against the REAL logo, not a copy baked into
    the test, so a future logo edit updates the expected centering automatically.
    Each row mixes 3-byte UTF-8 block glyphs and 1-byte ASCII spaces; read as
    text, len() counts code points == display columns (never a divide by 3).
    """
    text = (REPO / "cobol" / "copy" / "banner.cpy").read_text(encoding="utf-8")
    m0 = re.search(r"01\s+BN-LOGO\.", text)
    # Match the REDEFINES *data* line (01 ... BN-LOGO-ROWS), not the earlier
    # comment that also mentions BN-LOGO-ROWS; search from after the 01 BN-LOGO.
    m1 = re.search(r"01\s+BN-LOGO-ROWS", text[m0.end() :]) if m0 else None
    if not m0 or not m1:
        raise RuntimeError("could not locate the BN-LOGO block in banner.cpy")
    block = text[m0.end() : m0.end() + m1.start()]
    lits = re.findall(r'"([^"]*)"', block)
    rows = list(lits)
    if len(rows) != 3:
        raise RuntimeError(f"expected three BN-LOGO rows in banner.cpy, found {len(rows)}")
    return rows


def logo_width(rows: list[str]) -> int:
    """The Logo display width = the longest row (in code points) after trimming
    trailing spaces (R2.2). len() over a decoded str counts code points, so each
    3-byte glyph and each ASCII space is one column -- never a divide by 3."""
    return max((len(r.rstrip()) for r in rows), default=0)


def expected_left_pad(cols: int, width: int) -> int:
    """The clamped floor-division centering TU-HEADER computes (R2.2, R2.3)."""
    if width >= cols:
        return 0
    return (cols - width) // 2


# --------------------------------------------------------------------------
# the pty session
# --------------------------------------------------------------------------


class ModelPty:
    """Runs a command under a pty, captures its output, and drives it reactively.

    `argv` is the full command (the runtime binary or the launcher). The child's
    stdout and stdin are the pty slave; its stderr goes to `errpath` (a separate
    file, so Diagnostic_Stats never land on the captured screen). The slave fd is
    kept open so its termios can be read back after the child dies (the
    launcher-kill check needs this).
    """

    def __init__(
        self,
        argv: list[str],
        rows: int = 24,
        cols: int = 80,
        env: dict[str, str] | None = None,
        errpath: str | None = None,
        ctty: bool = False,
    ) -> None:
        self.rows = rows
        self.cols = cols
        self.master, self.slave = os.openpty()
        set_cooked(self.slave, rows, cols)
        child_env = dict(os.environ)
        if env:
            child_env.update(env)
        self.errpath = errpath or os.devnull
        self.errf = open(self.errpath, "wb")
        # When ctty is set, the child becomes a session leader whose controlling
        # terminal is the pty slave (setsid + TIOCSCTTY in the preexec), so a
        # keyboard INTR byte (0x03) written to the master is turned by the tty
        # line discipline into a SIGINT delivered to the child's foreground
        # process group -- i.e. the real Ctrl-C path. Default off: the other pty
        # checks drive the child or kill it by pid, and must keep their current
        # (shared-session) behaviour.
        preexec = None
        if ctty:
            slave_fd = self.slave

            def preexec() -> None:  # runs in the child between fork and exec
                os.setsid()
                fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)

        self.proc = subprocess.Popen(
            argv,
            stdin=self.slave,
            stdout=self.slave,
            stderr=self.errf,
            close_fds=True,
            env=child_env,
            preexec_fn=preexec,
        )
        self.buf = bytearray()
        self.start = time.monotonic()

    # -- watchdog --------------------------------------------------------

    def remaining(self) -> float:
        return WATCHDOG - (time.monotonic() - self.start)

    def expired(self) -> bool:
        return self.remaining() <= 0

    # -- reading ---------------------------------------------------------

    def pump(self, seconds: float) -> bool:
        """Read whatever is available for up to `seconds`; False once at EOF."""
        try:
            r, _, _ = select.select([self.master], [], [], max(0.0, seconds))
        except OSError:
            return False
        if not r:
            return self.proc.poll() is None
        try:
            data = os.read(self.master, 65536)
        except OSError:
            return False
        if not data:
            return False
        self.buf.extend(data)
        return True

    def wait_count(self, needle: bytes, n: int) -> bool:
        """Pump until `needle` has appeared at least `n` times, or the watchdog fires."""
        while self.buf.count(needle) < n and not self.expired():
            alive = self.pump(min(0.3, max(0.05, self.remaining())))
            if not alive and self.proc.poll() is not None:
                break
        return self.buf.count(needle) >= n

    def wait_substr(self, needle: bytes) -> bool:
        return self.wait_count(needle, 1)

    def wait_bytes_grow(self, floor: int, by: int) -> bool:
        """Pump until the capture has grown `by` bytes beyond `floor`."""
        target = floor + by
        while len(self.buf) < target and not self.expired():
            alive = self.pump(min(0.3, max(0.05, self.remaining())))
            if not alive and self.proc.poll() is not None:
                break
        return len(self.buf) >= target

    def wait_raw(self) -> bool:
        """Wait until the slave goes raw (ICANON off) == generation began."""
        while not self.expired():
            self.pump(min(0.2, max(0.05, self.remaining())))
            try:
                _, icanon = lflags(self.slave)
            except OSError:
                return False
            if not icanon:
                return True
            if self.proc.poll() is not None:
                return False
        return False

    def send(self, data: bytes) -> None:
        os.write(self.master, data)

    def drain(self, seconds: float) -> None:
        end = time.monotonic() + seconds
        while time.monotonic() < end and not self.expired():
            if not self.pump(0.2) and self.proc.poll() is not None:
                return

    def wait_exit(self, extra: float = 30.0) -> int | None:
        """Wait for the child to exit (bounded by both `extra` and the watchdog)."""
        deadline = time.monotonic() + extra
        while self.proc.poll() is None and time.monotonic() < deadline and not self.expired():
            self.pump(0.3)
        for _ in range(20):
            if not self.pump(0.2):
                break
        if self.proc.poll() is None:
            # Either the watchdog fired or the child hung: terminate it.
            self.kill_proc()
        try:
            return self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.kill_proc()
            try:
                return self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                return None

    # -- termination -----------------------------------------------------

    def kill_proc(self) -> None:
        try:
            if self.proc.poll() is None:
                self.proc.kill()
        except OSError:
            pass

    def launched_child(self) -> int | None:
        """The pid of the process this one launched (the launcher's one child)."""
        try:
            out = subprocess.check_output(["pgrep", "-P", str(self.proc.pid)])
        except subprocess.CalledProcessError:
            return None
        pids = [int(x) for x in out.split()]
        return pids[0] if pids else None

    def close(self) -> None:
        self.kill_proc()
        try:
            self.proc.wait(timeout=5)
        except Exception:
            pass
        for fd in (self.master, self.slave):
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            self.errf.close()
        except Exception:
            pass

    @property
    def capture(self) -> bytes:
        return bytes(self.buf)


# --------------------------------------------------------------------------
# reporting (the shell wrapper owns the authoritative `<NAME> TESTS: all passed`)
# --------------------------------------------------------------------------


def report_and_exit(label: str, failures: list[str], infos: list[str] | None = None):
    """Print per-check lines and exit 0 (all passed) or 1 (any failure).

    The shell wrapper prints the final `<NAME> TESTS: all passed` line on a zero
    exit, matching the M8a pattern, so this prints a plain summary only.
    """
    for info in infos or []:
        print("INFO " + info, flush=True)
    for f in failures:
        print("FAIL " + f, flush=True)
    if failures:
        print(f"{label}: {len(failures)} failure(s)", flush=True)
        sys.exit(1)
    print(f"{label}: all checks passed", flush=True)
    sys.exit(0)


__all__ = [
    "ESC",
    "REPO",
    "WATCHDOG",
    "ModelPty",
    "expected_left_pad",
    "is_cooked",
    "lflags",
    "logo_width",
    "read_logo_rows",
    "report_and_exit",
    "set_cooked",
    "signal",
]
