"""M8b no-colour pty check (task 5.2, requirement 12.7, 10.2, 6.3).

Runs build/cobotron under a pty WITH --no-color, so the output mode is still
TUI_Mode (stdout is a terminal and --no-tui is absent) and the full-screen code
path runs, but the Color_Switch is off. It drives one short answer and `exit`
and asserts the captured standard output contains no ESC (0x1B) byte at all --
no Alternate_Screen, Scroll_Region, Cursor_Position or SGR escape leaks when
colour is off.

Prove-it-bites: the same no-ESC assertion is first run on a capture that
contains one ESC byte and MUST fail.
"""

from __future__ import annotations

import sys

from m8b_pty import ModelPty, report_and_exit

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 80
PROMPT = b"Hi"


def check_no_escape(cap: bytes) -> list[str]:
    n = cap.count(b"\x1b")
    if n:
        idx = cap.find(b"\x1b")
        return [
            f"captured {n} ESC (0x1B) byte(s) in a --no-color run "
            f"(first at byte {idx}, context {cap[max(0, idx - 8) : idx + 8]!r})"
        ]
    return []


def run_model() -> tuple[bytes, int | None]:
    m = ModelPty(
        [BIN, "--weights", WEIGHTS, "--tokenizer", TOKENIZER, "--no-color", "--max-tokens", "4"],
        rows=ROWS,
        cols=COLS,
    )
    rc = None
    try:
        m.wait_count(b"USER:", 1)
        m.send(PROMPT + b"\n")
        m.wait_count(b"USER:", 2)
        m.send(b"exit\n")
        rc = m.wait_exit()
        cap = m.capture
    finally:
        m.close()
    return cap, rc


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    if not check_no_escape(b"before\x1b[2Jafter"):
        failures.append(
            "prove-it-bites: the no-ESC assertion did NOT fail on a capture "
            "containing an escape byte"
        )
    else:
        infos.append("prove-it-bites: a capture with an ESC byte correctly failed")

    cap, rc = run_model()
    infos.append(f"exit={rc}, captured {len(cap)} bytes, ESC count={cap.count(b'\x1b')}")
    if rc != 0:
        failures.append(f"runtime did not exit cleanly on `exit` (exit={rc})")
    if cap.count(b"USER:") < 2:
        failures.append("fewer than two USER: prompts seen (watchdog or early exit)")
    failures.extend(check_no_escape(cap))

    report_and_exit("M8B-NO-COLOUR", failures, infos)


if __name__ == "__main__":
    main()
