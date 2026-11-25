"""M8b teardown pty check (task 5.2, requirement 12.5).

Runs build/cobotron under a pty to a normal `exit` and asserts the capture:

  * leaves the Alternate_Screen (ESC[?1049l), exactly once (run-once, R8.5);
  * resets the Scroll_Region (ESC[r); and
  * restores the Default_Cursor (ESC[0 q),

with the scroll-reset byte index BEFORE the alt-leave byte index (R8.2), all
present in the capture before the process exits (exit 0).

Prove-it-bites: the same assertions are first run on pre-feature transcripts
(one missing ESC[r, one with alt-leave before scroll-reset, one with two
alt-leaves) and MUST fail.
"""

from __future__ import annotations

import sys

from m8b_pty import ModelPty, report_and_exit

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 80
PROMPT = b"Hi"

ALT_LEAVE = b"\x1b[?1049l"
SCROLL_RESET = b"\x1b[r"
DEFAULT_CURSOR = b"\x1b[0 q"


def check_teardown(cap: bytes) -> list[str]:
    failures: list[str] = []
    n_leave = cap.count(ALT_LEAVE)
    scroll_idx = cap.find(SCROLL_RESET)
    leave_idx = cap.find(ALT_LEAVE)

    if n_leave != 1:
        failures.append(f"expected exactly one ESC[?1049l (alt-leave), found {n_leave}")
    if scroll_idx == -1:
        failures.append("no ESC[r (scroll-region reset) found in the capture")
    if leave_idx == -1:
        failures.append("no ESC[?1049l (alternate-screen leave) found in the capture")
    if DEFAULT_CURSOR not in cap:
        failures.append("no ESC[0 q (Default_Cursor restore) found in the capture")
    if scroll_idx != -1 and leave_idx != -1 and not (scroll_idx < leave_idx):
        failures.append(
            f"scroll-reset byte index {scroll_idx} is not before the alt-leave index {leave_idx}"
        )
    return failures


def pre_feature_captures() -> list[tuple[str, bytes]]:
    body = b"\x1b[?1049h some screen content \x1b[0 q"
    return [
        # M8a-style: alt-leave but no scroll reset and no scroll-before-leave.
        ("missing-scroll-reset", body + b"\x1b[?1049l\x1b[0 q"),
        # Wrong order: alt-leave before the scroll reset.
        ("wrong-order", body + b"\x1b[?1049l\x1b[r\x1b[0 q"),
        # Run-twice: two alt-leaves.
        ("double-leave", body + b"\x1b[r\x1b[?1049l\x1b[0 q\x1b[?1049l"),
    ]


def run_model() -> tuple[bytes, int | None]:
    m = ModelPty(
        [
            BIN,
            "--weights",
            WEIGHTS,
            "--tokenizer",
            TOKENIZER,
            "--theme",
            "green",
            "--max-tokens",
            "6",
        ],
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

    for label, neg in pre_feature_captures():
        if not check_teardown(neg):
            failures.append(
                f"prove-it-bites: the teardown assertions did NOT fail on the "
                f"'{label}' pre-feature transcript"
            )
    if not any(f.startswith("prove-it-bites") for f in failures):
        infos.append("prove-it-bites: all three pre-feature transcripts correctly failed")

    cap, rc = run_model()
    infos.append(
        f"exit={rc}, alt-leave count={cap.count(ALT_LEAVE)}, "
        f"scroll-reset idx={cap.find(SCROLL_RESET)}, alt-leave idx={cap.find(ALT_LEAVE)}"
    )
    if rc != 0:
        failures.append(f"runtime did not exit cleanly on `exit` (exit={rc})")
    failures.extend(check_teardown(cap))

    report_and_exit("M8B-TEARDOWN", failures, infos)


if __name__ == "__main__":
    main()
