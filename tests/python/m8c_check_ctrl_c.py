"""M8c Ctrl-C clean-teardown pty check (task 6.5, requirements 10.3, 10.4, 6.2).

Starts the launcher scripts/cobotron-tui.sh under a pseudo-terminal whose slave
is the child's controlling terminal (ModelPty(..., ctty=True)), waits until
generation has put the terminal into raw mode and at least one COBOTRON: answer
token has streamed, then writes the INTR byte 0x03 on the pty master -- the real
keyboard Ctrl-C.

With the M8c `isig` change (cobol/platform.cob PF-RAW-MODE, task 5.1) the
raw-mode terminal still delivers the INTR character as SIGINT to the foreground
process group, so the Ctrl-C path fires: the runtime binary exits (libcob
catches SIGINT, prints its graceful `caught signal (signal SIGINT)` line to
stderr, and exits -- it swallows the signal and calls exit itself, which is not
an abort) and the launcher's INT exit trap restores the terminal.

The check asserts the clean launcher teardown (R10.3, R6.2):

  * the terminal is back on its main screen (ESC[?1049l), with the screen model
    no longer on the alternate screen;
  * the Scroll_Region is reset (ESC[r);
  * the Default_Cursor is restored (ESC[0 q);
  * the cursor colour is reset (ESC]112, the OSC-112 the launcher trap emits);
  * termios is cooked, with echo on (ECHO and ICANON set on the pty slave);

and the clean-path proof (R10.4): neither the capture nor the binary's stderr
holds a GnuCOBOL *abort* message (`libcob:` / `abort` / `Aborted`). A GnuCOBOL
abort (SIGSEGV/SIGABRT etc.) prints a `libcob:` diagnostic and the shell reports
`Aborted`; the graceful SIGINT termination prints only `caught signal ...`,
which carries none of those needles -- so their absence distinguishes the clean
launcher-trap exit from a runtime abort.

Prove-it-bites: the clean-teardown assertions are first run on a synthetic
capture that mimics a build with the task-5.1 `isig` change reverted -- raw mode
without ISIG swallows the 0x03 byte as a literal input byte, no SIGINT is
delivered, the launcher never exits, and the pty is left on the alternate screen
in raw mode with no teardown escapes -- and MUST fail there.
"""

from __future__ import annotations

import sys
import time

from m8b_pty import ModelPty, is_cooked, lflags, report_and_exit
from m8b_screen import Screen

BIN, LAUNCHER, WEIGHTS, TOKENIZER, ERRPATH = sys.argv[1:6]
ROWS, COLS = 24, 80
# A long answer, so generation is still streaming when the INTR byte is sent.
PROMPT = "Tell me a short story about a robot."

ALT_LEAVE = b"\x1b[?1049l"
SCROLL_RESET = b"\x1b[r"
DEFAULT_CURSOR = b"\x1b[0 q"
CURSOR_COLOR_RESET = b"\x1b]112"
INTR = b"\x03"

# Lowercased needles; `abort` is a substring of `Aborted`, so the two cover all
# three forms named in the task once the haystack is lowercased.
ABORT_NEEDLES = (b"libcob:", b"abort")


def abort_hits(blob: bytes, where: str) -> list[str]:
    """Report any GnuCOBOL abort text found in `blob` (case-insensitively)."""
    low = blob.lower()
    hits: list[str] = []
    for needle in ABORT_NEEDLES:
        idx = low.find(needle)
        if idx != -1:
            hits.append(
                f"GnuCOBOL abort text {needle!r} present in the {where} "
                f"(context {blob[max(0, idx - 12) : idx + 24]!r}) -- not a clean teardown"
            )
    return hits


def check_clean_teardown(cap: bytes, err: bytes, echo: bool, icanon: bool) -> list[str]:
    failures: list[str] = []
    if ALT_LEAVE not in cap:
        failures.append("terminal not returned to the main screen (no ESC[?1049l)")
    if SCROLL_RESET not in cap:
        failures.append("scroll region not reset (no ESC[r)")
    if DEFAULT_CURSOR not in cap:
        failures.append("Default_Cursor not restored (no ESC[0 q)")
    if CURSOR_COLOR_RESET not in cap:
        failures.append("cursor colour not reset (no ESC]112)")
    scr = Screen(ROWS, COLS)
    scr.feed(cap)
    if scr.alt_screen:
        failures.append("screen model still on the alternate screen after Ctrl-C")
    if not is_cooked(echo, icanon):
        failures.append(
            f"termios left raw after Ctrl-C (ECHO={'on' if echo else 'OFF'}, "
            f"ICANON={'on' if icanon else 'OFF'})"
        )
    failures.extend(abort_hits(cap, "capture"))
    failures.extend(abort_hits(err, "stderr file"))
    return failures


def pre_feature() -> tuple[bytes, bytes, bool, bool]:
    """A task-5.1-reverted (ISIG off) build: the 0x03 is swallowed as a literal
    raw byte, no SIGINT fires, the launcher never exits, and the pty is left on
    the alternate screen in raw mode with none of the teardown escapes."""
    cap = (
        b"\x1b[?1049h\x1b[8;24r\x1b[1;1H"
        b"USER:\r\nTell me a short story about a robot.\r\n"
        b"COBOTRON:\r\nOnce upon a time"
    )
    return cap, b"", False, False  # raw: ECHO off, ICANON off


def wait_for_answer_token(m: ModelPty) -> str | None:
    """None on success; otherwise a note describing how far generation got."""
    if not m.wait_raw():
        return "generation never put the terminal into raw mode before the watchdog"
    if not m.wait_substr(b"COBOTRON:"):
        return "no COBOTRON: answer label appeared before the watchdog"
    floor = len(m.buf)
    if not m.wait_bytes_grow(floor, 8):
        return "no answer token streamed after COBOTRON: before the watchdog"
    return None


def run_launcher(errpath: str) -> tuple[bytes, bool, bool, int | None, str | None]:
    # The launcher injects --weights/--tokenizer/--theme green itself (task 5.2),
    # so only the prompt is forwarded. ctty=True makes the written INTR byte a
    # real SIGINT.
    m = ModelPty(
        ["bash", LAUNCHER, "--prompt", PROMPT],
        rows=ROWS,
        cols=COLS,
        errpath=errpath,
        ctty=True,
    )
    note = None
    rc: int | None = None
    echo = icanon = False
    try:
        note = wait_for_answer_token(m)
        if note is None:
            m.send(INTR)
            rc = m.wait_exit(extra=30)
            m.drain(0.4)
            time.sleep(0.2)
            try:
                echo, icanon = lflags(m.slave)
            except OSError:
                note = "could not read the pty termios after Ctrl-C"
        cap = m.capture
    finally:
        m.close()
    return cap, echo, icanon, rc, note


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    # Prove-it-bites: the clean-teardown assertions must fail on the synthetic
    # isig-reverted (no-SIGINT) capture.
    neg_cap, neg_err, neg_echo, neg_icanon = pre_feature()
    if not check_clean_teardown(neg_cap, neg_err, neg_echo, neg_icanon):
        failures.append(
            "prove-it-bites: the clean-teardown assertions did NOT fail on the "
            "isig-reverted (no-SIGINT) pre-feature capture"
        )
    else:
        infos.append(
            "prove-it-bites: the isig-reverted pre-feature capture correctly failed"
        )

    cap, echo, icanon, rc, note = run_launcher(ERRPATH)
    err = b""
    try:
        with open(ERRPATH, "rb") as f:
            err = f.read()
    except OSError:
        pass

    infos.append(
        f"launcher exit={rc}, ECHO={'on' if echo else 'OFF'}, "
        f"ICANON={'on' if icanon else 'OFF'}, alt-leave={cap.count(ALT_LEAVE)}, "
        f"scroll-reset={cap.count(SCROLL_RESET)}, "
        f"cursor-colour-reset={cap.count(CURSOR_COLOR_RESET)}, stderr={len(err)}B"
    )
    if note:
        failures.append(note)
    if rc is None:
        failures.append("launcher did not exit after Ctrl-C (watchdog fired)")
    failures.extend(check_clean_teardown(cap, err, echo, icanon))

    report_and_exit("M8C-CTRL-C", failures, infos)


if __name__ == "__main__":
    main()
