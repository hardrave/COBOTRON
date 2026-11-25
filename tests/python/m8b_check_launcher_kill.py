"""M8b launcher-kill pty check (task 5.2, requirement 12.6).

Starts the launcher scripts/cobotron-tui.sh under a pty, waits until at least
one answer token has appeared, SIGKILLs the launched child (the runtime binary,
which cannot restore the terminal when killed), waits for the launcher to exit,
and asserts the launcher's exit trap restored the terminal:

  * the pty is back on its main screen (ESC[?1049l seen; the screen model is no
    longer on the alternate screen);
  * the Scroll_Region is reset (ESC[r);
  * the Default_Cursor is restored (ESC[0 q); and
  * termios is cooked, with echo on (ECHO and ICANON set on the pty).

Prove-it-bites: the same assertions are first run on a pre-feature capture (the
M8a trap, which printed only ESC[0 q and ran `stty sane`, with the pty left
raw and still on the alternate screen) and MUST fail.
"""

from __future__ import annotations

import os
import sys
import time

from m8b_pty import ModelPty, is_cooked, lflags, report_and_exit, signal
from m8b_screen import Screen

BIN, LAUNCHER, WEIGHTS, TOKENIZER = sys.argv[1:5]
ROWS, COLS = 24, 80
PROMPT = "Tell me a short story about a robot."

ALT_LEAVE = b"\x1b[?1049l"
SCROLL_RESET = b"\x1b[r"
DEFAULT_CURSOR = b"\x1b[0 q"


def check_restore(cap: bytes, echo: bool, icanon: bool) -> list[str]:
    failures: list[str] = []
    if ALT_LEAVE not in cap:
        failures.append("terminal not returned to the main screen (no ESC[?1049l)")
    if SCROLL_RESET not in cap:
        failures.append("scroll region not reset (no ESC[r)")
    if DEFAULT_CURSOR not in cap:
        failures.append("Default_Cursor not restored (no ESC[0 q)")
    scr = Screen(ROWS, COLS)
    scr.feed(cap)
    if scr.alt_screen:
        failures.append("screen model still on the alternate screen after the kill")
    if not is_cooked(echo, icanon):
        failures.append(
            f"termios left raw after the kill (ECHO={'on' if echo else 'OFF'}, "
            f"ICANON={'on' if icanon else 'OFF'})"
        )
    return failures


def pre_feature() -> tuple[bytes, bool, bool]:
    """The M8a trap: only `stty sane; printf '\\033[0 q'`. No alt-leave, no scroll
    reset; and libcob left the pty raw when the binary was killed."""
    cap = b"\x1b[?1049h some alternate-screen content \x1b[0 q"
    return cap, False, False  # raw: ECHO off, ICANON off


def wait_for_answer_token(m: ModelPty) -> bool:
    """Generation underway and at least one answer token streamed."""
    if not m.wait_raw():
        return False
    if not m.wait_substr(b"COBOTRON:"):
        return False
    floor = len(m.buf)
    return m.wait_bytes_grow(floor, 8)


def run_launcher() -> tuple[bytes, bool, bool, int | None, str | None]:
    m = ModelPty(
        [
            "bash",
            LAUNCHER,
            "--weights",
            WEIGHTS,
            "--tokenizer",
            TOKENIZER,
            "--prompt",
            PROMPT,
            "--theme",
            "green",
        ],
        rows=ROWS,
        cols=COLS,
        env={"COBOTRON_LOG": "/dev/null"},
    )
    note = None
    rc = None
    echo = icanon = False
    try:
        if not wait_for_answer_token(m):
            note = "generation never produced an answer token before the watchdog"
        child = m.launched_child()
        if child is None:
            note = note or "could not find the launched binary child of the launcher"
        else:
            os.kill(child, signal.SIGKILL)
        rc = m.wait_exit(extra=30)
        m.drain(0.4)
        time.sleep(0.2)
        try:
            echo, icanon = lflags(m.slave)
        except OSError:
            note = note or "could not read the pty termios after the kill"
        cap = m.capture
    finally:
        m.close()
    return cap, echo, icanon, rc, note


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    neg_cap, neg_echo, neg_icanon = pre_feature()
    if not check_restore(neg_cap, neg_echo, neg_icanon):
        failures.append(
            "prove-it-bites: the restore assertions did NOT fail on the M8a "
            "trap pre-feature capture"
        )
    else:
        infos.append("prove-it-bites: M8a-trap pre-feature capture correctly failed")

    cap, echo, icanon, rc, note = run_launcher()
    infos.append(
        f"launcher exit={rc}, ECHO={'on' if echo else 'OFF'}, "
        f"ICANON={'on' if icanon else 'OFF'}, alt-leave={cap.count(ALT_LEAVE)}, "
        f"scroll-reset={cap.count(SCROLL_RESET)}"
    )
    if note:
        failures.append(note)
    failures.extend(check_restore(cap, echo, icanon))

    report_and_exit("M8B-LAUNCHER-KILL", failures, infos)


if __name__ == "__main__":
    main()
