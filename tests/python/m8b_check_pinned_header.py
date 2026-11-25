"""M8b pinned-header pty check (task 5.2, requirements 12.1, 12.2).

Runs build/cobotron under a 120-column pty, feeds the acceptance prompt, a
second query, then `exit`. Via the scroll-region-aware screen model it asserts:

  * the Logo occupies the same top rows (1..8) and is byte-identical after the
    second answer as after the first (it stays PINNED and does not scroll); and
  * the blank Logo_Gap_Line (row 9) and Panel_Gap_Line (row 14) stay blank and
    byte-identical across the two answers (M8d R2, R4); and
  * under the known 120-column pty each Logo row's left pad equals
    int((120 - logo_width) / 2), with logo_width the longest trimmed row -- so
    the Logo is centered, read against the real banner.cpy art (not a copy).

M8d note: the eight-row block logo is about 109 display columns wide, wider than
an 80-column terminal, so this check uses a 120-column pty (requirement 1.7: the
logo needs roughly a 110-column window). The DECSTBM scroll-region bottom is the
row count, so widening the columns does not change the 15..rows geometry.

Prove-it-bites (same rule as m8a task 8.6): the same assertion function is first
run on a captured pre-feature transcript (an M8a-style flush-left logo that
scrolls up as the conversation grows) and MUST report failures there, proving
the assertions can catch the no-pinned-header / no-centering defect, before the
real capture is required to pass.
"""

from __future__ import annotations

import sys

from m8b_pty import (
    ModelPty,
    expected_left_pad,
    logo_width,
    read_logo_rows,
    report_and_exit,
)
from m8b_screen import Screen

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 120
# The two blank pinned gap rows M8d adds (R2, R4): Logo_Gap_Line below the
# eight-row logo and Panel_Gap_Line below the separator rule.
LOGO_GAP_ROW = 9
PANEL_GAP_ROW = 14
ACCEPTANCE = b"What is the capital of Poland?"
SECOND = b"Name a colour."


def check_pinned(cap: bytes, mark1: int, mark2: int) -> list[str]:
    """Failures for the pinning + centering assertions against one capture."""
    failures: list[str] = []
    logo = read_logo_rows()
    width = logo_width(logo)
    pad = expected_left_pad(COLS, width)

    scr1 = Screen(ROWS, COLS)
    scr1.feed(cap[:mark1])
    scr2 = Screen(ROWS, COLS)
    scr2.feed(cap[:mark2])

    # 1. the Logo is byte-identical on rows 1..8 after both answers (pinned).
    for i in range(1, 9):
        r1 = scr1.row_text(i)
        r2 = scr2.row_text(i)
        if r1 != r2:
            failures.append(
                f"logo row {i} changed between the two answers (not pinned): "
                f"{r1.rstrip()!r} vs {r2.rstrip()!r}"
            )

    # 1b. the two blank pinned gap rows (M8d R2, R4) stay blank and are
    #     byte-identical across the two answers (they never scroll).
    for gap, name in ((LOGO_GAP_ROW, "Logo_Gap_Line"), (PANEL_GAP_ROW, "Panel_Gap_Line")):
        g1 = scr1.row_text(gap)
        g2 = scr2.row_text(gap)
        if g2.strip() != "":
            failures.append(f"{name} (row {gap}) is not blank: {g2.rstrip()!r}")
        if g1 != g2:
            failures.append(
                f"{name} (row {gap}) changed between the two answers (not pinned): "
                f"{g1.rstrip()!r} vs {g2.rstrip()!r}"
            )

    # 2. centering: each row is `pad` blanks + the trimmed art, and the per-row
    #    CUP left pad equals int((80 - logo_width) / 2).
    for i, lit in enumerate(logo, start=1):
        want = (" " * pad + lit).rstrip()
        got = scr2.row_text(i, rstrip=True)
        if got != want:
            failures.append(f"logo row {i} not centered: got {got!r}, want {want!r}")
        if lit.strip():
            art_lead = len(lit) - len(lit.lstrip(" "))
            cup_pad = scr2.left_pad(i) - art_lead
            if cup_pad != pad:
                failures.append(
                    f"logo row {i} left pad is {cup_pad}, expected "
                    f"int(({COLS} - {width}) / 2) = {pad}"
                )
    return failures


def pre_feature_capture() -> tuple[bytes, int, int]:
    """An M8a-style transcript: the logo printed FLUSH-LEFT with newlines, so it
    scrolls up the full screen as the conversation grows and is never centered."""
    logo = read_logo_rows()
    out = bytearray()
    for lit in logo:
        out += lit.encode() + b"\r\n"  # flush-left at column 1, no CUP centering
    out += b"USER: first\r\nCOBOTRON:\r\nan answer\r\n"
    mark1 = len(out)
    for k in range(22):  # more than 24 rows total: the logo scrolls off the top
        out += f"line {k:02d}\r\n".encode()
    out += b"USER: second\r\nCOBOTRON:\r\nanother answer\r\n"
    mark2 = len(out)
    return bytes(out), mark1, mark2


def run_model() -> tuple[bytes, int, int, int | None]:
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
            "16",
        ],
        rows=ROWS,
        cols=COLS,
    )
    rc = None
    try:
        m.wait_count(b"USER:", 1)
        m.send(ACCEPTANCE + b"\n")
        m.wait_count(b"USER:", 2)
        mark1 = len(m.buf)
        m.send(SECOND + b"\n")
        m.wait_count(b"USER:", 3)
        mark2 = len(m.buf)
        m.send(b"exit\n")
        rc = m.wait_exit()
        cap = m.capture
    finally:
        m.close()
    return cap, mark1, mark2, rc


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    # Prove-it-bites first: the assertions MUST fail on the pre-feature transcript.
    neg_cap, n1, n2 = pre_feature_capture()
    neg_failures = check_pinned(neg_cap, n1, n2)
    if not neg_failures:
        failures.append(
            "prove-it-bites: the pinning/centering assertions did NOT fail on a "
            "flush-left, scrolling pre-feature transcript"
        )
    else:
        infos.append(
            f"prove-it-bites: pre-feature transcript correctly failed "
            f"{len(neg_failures)} assertion(s)"
        )

    cap, mark1, mark2, rc = run_model()
    infos.append(f"captured {len(cap)} bytes, exit={rc}, USER prompts={cap.count(b'USER:')}")
    if rc != 0:
        failures.append(f"runtime did not exit cleanly on `exit` (exit={rc})")
    if cap.count(b"USER:") < 3:
        failures.append("fewer than three USER: prompts seen (watchdog or early exit)")
    failures.extend(check_pinned(cap, mark1, mark2))

    report_and_exit("M8B-PINNED-HEADER", failures, infos)


if __name__ == "__main__":
    main()
