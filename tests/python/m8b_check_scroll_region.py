"""M8b scroll-region pty check (task 5.2, requirement 12.4).

Runs build/cobotron under a 24x120 pty and asserts:

  * a DECSTBM scroll-region set `ESC[15;24r` (top = Header_Height + 1 = 15,
    bottom = rows = 24) appears in the capture BEFORE the first answer; and
  * via the screen model, all conversation text (the USER: prompt and the
    COBOTRON: answer label) lands on rows inside the region (rows 15..24) and
    never on a Pinned_Header row (rows 1..14).

M8d note: the pinned header is now 14 rows (eight-row logo + Logo_Gap_Line +
title + model + panel + separator + Panel_Gap_Line), so the scroll region starts
on row 15. The ~109-column logo needs a wide terminal, so this check uses 120
columns; the DECSTBM bottom is the row count (24), unchanged by the width.

Prove-it-bites: the same assertions are first run on a pre-feature transcript
with NO DECSTBM and the conversation written onto a header row, and MUST fail.
"""

from __future__ import annotations

import re
import sys

from m8b_pty import ModelPty, report_and_exit
from m8b_screen import Screen

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 120
# CB-HEADER-HEIGHT (M8d): eight-row logo + Logo_Gap_Line + title + model
# + panel + separator + Panel_Gap_Line.
HEADER_HEIGHT = 14
SCROLL_TOP = HEADER_HEIGHT + 1  # 15
PROMPT = b"Count from one to five."

DECSTBM_RE = re.compile(rb"\x1b\[(\d+);(\d+)r")


def check_scroll_region(cap: bytes) -> list[str]:
    failures: list[str] = []

    # 1. a DECSTBM (top=9, bottom=24) set, before the first answer label.
    answer_idx = cap.find(b"COBOTRON:")
    region_idx = None
    for m in DECSTBM_RE.finditer(cap):
        top, bottom = int(m.group(1)), int(m.group(2))
        if top == SCROLL_TOP and bottom == ROWS:
            region_idx = m.start()
            break
    if region_idx is None:
        failures.append(f"no DECSTBM ESC[{SCROLL_TOP};{ROWS}r scroll-region set found")
    elif answer_idx == -1:
        failures.append("no COBOTRON: answer label found in the capture")
    elif region_idx >= answer_idx:
        failures.append(
            f"scroll region set at byte {region_idx} is not before the first "
            f"answer at byte {answer_idx}"
        )

    # 2. conversation stays inside the region: header rows 1..14 hold no USER:/
    #    COBOTRON:, and both appear somewhere on region rows 15..24.
    scr = Screen(ROWS, COLS)
    scr.feed(cap)
    for r in range(1, SCROLL_TOP):
        text = scr.row_text(r)
        if "USER:" in text or "COBOTRON:" in text:
            failures.append(f"conversation text landed on Pinned_Header row {r}: {text.rstrip()!r}")
    region_text = "\n".join(scr.row_text(r) for r in range(SCROLL_TOP, ROWS + 1))
    if "USER:" not in region_text:
        failures.append(f"no USER: prompt found on any scroll-region row ({SCROLL_TOP}..{ROWS})")
    if "COBOTRON:" not in region_text:
        failures.append(
            f"no COBOTRON: answer label found on any scroll-region row ({SCROLL_TOP}..{ROWS})"
        )
    return failures


def pre_feature_capture() -> bytes:
    """No DECSTBM, and the conversation printed onto header row 1 (a scrolling log
    that overwrites the logo rather than a pinned header with a region)."""
    out = bytearray()
    out += b"\x1b[?1049h\x1b[2J\x1b[H"
    # A centered-ish logo on rows 1..6 via CUP, but NO scroll region set.
    for i in range(1, 7):
        out += b"\x1b[" + str(i).encode() + b";15Hlogo-row\r"
    # Conversation written right onto header row 1 (no region to contain it).
    out += b"\x1b[1;1HUSER: q\r\n"
    out += b"\x1b[2;1HCOBOTRON:\r\nan answer on a header row\r\n"
    return bytes(out)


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
            "16",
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

    neg_failures = check_scroll_region(pre_feature_capture())
    if not neg_failures:
        failures.append(
            "prove-it-bites: the scroll-region assertions did NOT fail on a "
            "no-region, conversation-on-header pre-feature transcript"
        )
    else:
        infos.append(
            f"prove-it-bites: pre-feature transcript correctly failed "
            f"{len(neg_failures)} assertion(s)"
        )

    cap, rc = run_model()
    infos.append(f"exit={rc}, captured {len(cap)} bytes")
    if rc != 0:
        failures.append(f"runtime did not exit cleanly on `exit` (exit={rc})")
    failures.extend(check_scroll_region(cap))

    report_and_exit("M8B-SCROLL-REGION", failures, infos)


if __name__ == "__main__":
    main()
