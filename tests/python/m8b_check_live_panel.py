"""M8b live-panel pty check (task 5.2, requirement 12.3).

Runs build/cobotron under a pty with a prompt whose answer spans at least eight
tokens and asserts the Live_Stats_Panel row is rewritten at least two DISTINCT
times during the one answer -- proving the panel refreshes mid-generation rather
than only after the answer completes.

The panel is a fixed-width line `prefill: NNNNN.NN tok/s   decode: NNNNN.NN tok/s`
written in place once per emitted token (M8d moved it to pinned-header row 12 as
the header grew; this check matches the panel text in the raw byte stream, so it
is row-independent); the decode figure changes as tokens
stream, so a correct run produces several distinct panel strings during the
answer. The count is taken over the capture region BETWEEN sending the prompt
and the next USER: prompt, so the initial zeroed panel drawn at startup does not
count.

Prove-it-bites: the same distinct-count assertion is first run on a pre-feature
region that contains only ONE panel string (the M8a behaviour: panel written
once, after the answer) and MUST fail there.
"""

from __future__ import annotations

import re
import sys

from m8b_pty import ModelPty, report_and_exit

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 80
PROMPT = b"Tell me a fun fact about cats."

# The fixed-width panel line the TUI emits (TU-EMIT-PANEL): each figure is a
# PIC ZZZZ9.99 (8 bytes: spaces, digits and one dot), so the field body is one
# or more of [space 0-9 .]. Matched in the raw byte stream (escapes interleave
# around it but not inside the ASCII panel text).
PANEL_RE = re.compile(rb"prefill: [ 0-9.]{8} tok/s {3}decode: [ 0-9.]{8} tok/s")


def distinct_panels(region: bytes) -> list[bytes]:
    seen: list[bytes] = []
    for m in PANEL_RE.finditer(region):
        if m.group(0) not in seen:
            seen.append(m.group(0))
    return seen


def check_live_panel(region: bytes) -> list[str]:
    failures: list[str] = []
    panels = distinct_panels(region)
    total = len(PANEL_RE.findall(region))
    if len(panels) < 2:
        failures.append(
            f"panel rewritten {len(panels)} distinct time(s) during the answer "
            f"({total} total writes); expected at least 2 distinct"
        )
    return failures


def pre_feature_region() -> bytes:
    """M8a behaviour: the throughput shown once, after the answer, never during."""
    out = bytearray()
    out += b"COBOTRON:\r\n"
    out += b"The answer streams here without any live panel updates.\r\n"
    out += b"prefill:     0.00 tok/s   decode:     4.20 tok/s"  # a single final line
    return bytes(out)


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
        start = len(m.buf)
        m.send(PROMPT + b"\n")
        m.wait_count(b"USER:", 2)
        end = len(m.buf)
        m.send(b"exit\n")
        rc = m.wait_exit()
        cap = m.capture
    finally:
        m.close()
    return cap, start, end, rc


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    neg_failures = check_live_panel(pre_feature_region())
    if not neg_failures:
        failures.append(
            "prove-it-bites: the distinct-panel assertion did NOT fail on a "
            "pre-feature region with a single panel write"
        )
    else:
        infos.append("prove-it-bites: single-panel pre-feature region correctly failed")

    cap, start, end, rc = run_model()
    region = cap[start:end]
    panels = distinct_panels(region)
    infos.append(
        f"exit={rc}, answer region {len(region)} bytes, "
        f"{len(PANEL_RE.findall(region))} panel writes, {len(panels)} distinct"
    )
    if rc != 0:
        failures.append(f"runtime did not exit cleanly on `exit` (exit={rc})")
    failures.extend(check_live_panel(region))

    report_and_exit("M8B-LIVE-PANEL", failures, infos)


if __name__ == "__main__":
    main()
