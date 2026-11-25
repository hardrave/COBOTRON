"""Self-test for the M8b scroll-region-aware terminal screen model (task 5.1).

The six M8b pty checks (task 5.2) assert the pinned header stays fixed, the logo
is centered, and the conversation stays inside the Scroll_Region. All of that is
read off the `m8b_screen.Screen` grid, so the model itself must be proven first:
if the model mis-places a byte, every pty check built on it is worthless.

This driver feeds the model a hand-written transcript that exercises exactly the
sequences the Output_Router emits for the full-screen layout -- enter the
alternate screen, clear, draw a six-row pinned header with absolute cursor moves
(CUP) and a left pad, draw a panel row and a separator row, set a DECSTBM scroll
region below the header, then stream more conversation lines than the region has
rows so the region scrolls -- and asserts the reconstructed grid is exactly what
a real terminal would show:

  * the six logo rows sit on rows 1..6, byte-identical to what was written, each
    indented by its CUP left pad (CUP positioning works);
  * the panel row and separator row sit on rows 7 and 8 (header is 8 rows);
  * no conversation text appears on any header row 1..8 (scroll containment);
  * the conversation rows 9..24 hold exactly the last 16 lines streamed, with the
    earlier lines scrolled off the top of the region (DECSTBM + scroll work).

It also checks `strip_escapes` removes the M8a CSI forms, the ESC7/ESC8 two-byte
cursor save/restore, and the M8c OSC sequences (the cursor-colour bytes), and
that an OSC moves no cursor and changes no grid cell.
"""

from __future__ import annotations

from harness import Run, driver_name
from m8b_screen import Screen, strip_escapes

ESC = b"\x1b"

# A known pty geometry, the one the pinned-header pty check (task 5.2) pins.
ROWS = 24
COLS = 80

# A six-row stand-in Logo and the header rows beneath it. The content is
# arbitrary ASCII; what matters is that each row lands on its own grid row at the
# column the CUP sets. LEFT_PAD is the number of blank columns the transcript
# puts before each logo row (CUP column = LEFT_PAD + 1), i.e. the centering the
# real TU-HEADER would compute -- here fixed so the self-test can assert it.
LOGO = [
    "  ____ ___  ____   ___ _____ ____  ___  _   _",
    " / ___/ _ \\| __ ) / _ \\_   _|  _ \\/ _ \\| \\ | |",
    "| |  | | | |  _ \\| | | || | | |_) | | | |  \\| |",
    "| |__| |_| | |_) | |_| || | |  _ <| |_| | |\\  |",
    " \\____\\___/|____/ \\___/ |_| |_| \\_\\___/|_| \\_|",
    "",
]
LEFT_PAD = 17
PANEL_ROW = 7
SEPARATOR_ROW = 8
SCROLL_TOP = 9  # first row below the 8-row header
PANEL_TEXT = "prefill: 0.00 tok/s   decode: 0.00 tok/s"
SEPARATOR_TEXT = "=" * 40

# More lines than the region (rows 9..24 == 16 rows) can hold, so it scrolls.
N_LINES = 20
REGION_HEIGHT = ROWS - SCROLL_TOP + 1  # 16


def cup(row: int, col: int) -> bytes:
    return ESC + b"[" + str(row).encode() + b";" + str(col).encode() + b"H"


def build_transcript() -> bytes:
    """A hand-written full-screen transcript: alt-screen, pinned header, region,
    then N_LINES conversation lines streamed into the region (with CR/LF)."""
    out = bytearray()
    out += ESC + b"[?1049h"  # enter the alternate screen
    out += ESC + b"[2J" + ESC + b"[H"  # clear + home
    # Pinned header: each logo row placed by an absolute CUP at the left pad.
    for i, text in enumerate(LOGO, start=1):
        out += cup(i, LEFT_PAD + 1)
        out += text.encode()
    out += cup(PANEL_ROW, 1) + PANEL_TEXT.encode()
    out += cup(SEPARATOR_ROW, 1) + SEPARATOR_TEXT.encode()
    # Scroll region below the header, then stream lines into it.
    out += ESC + b"[" + str(SCROLL_TOP).encode() + b";" + str(ROWS).encode() + b"r"
    out += cup(SCROLL_TOP, 1)
    for k in range(1, N_LINES + 1):
        out += f"line {k:02d}".encode()
        if k != N_LINES:
            out += b"\r\n"  # no trailing newline after the last line
    return bytes(out)


def expected_region_lines() -> list[str]:
    """The last REGION_HEIGHT conversation lines, which are what survives on the
    region rows after the earlier ones scroll off the top."""
    first_visible = N_LINES - REGION_HEIGHT + 1  # line 05 for 20 lines / 16 rows
    return [f"line {k:02d}" for k in range(first_visible, N_LINES + 1)]


def check_screen_model(run: Run) -> None:
    screen = Screen(rows=ROWS, cols=COLS)
    screen.feed(build_transcript())

    # The region was set to rows SCROLL_TOP..ROWS.
    run.check(
        screen.scroll_region == (SCROLL_TOP, ROWS),
        f"scroll region should be ({SCROLL_TOP}, {ROWS}), got {screen.scroll_region}",
    )

    # Logo rows 1..6: byte-identical content at the left pad; blanks before it.
    for i, text in enumerate(LOGO, start=1):
        expected = (" " * LEFT_PAD) + text
        got = screen.row_text(i, rstrip=True)
        run.check(
            got == expected.rstrip(),
            f"logo row {i} mismatch: got {got!r}, want {expected.rstrip()!r}",
        )
        if text:  # the 6th logo row is blank, so there is nothing to place
            # The CUP put the row at column LEFT_PAD+1: every column before it is
            # blank (the art's own leading spaces come after, inside `text`).
            before = screen.row_text(i)[:LEFT_PAD]
            run.check(
                before == " " * LEFT_PAD,
                f"logo row {i} should have {LEFT_PAD} blank cols before the CUP column, "
                f"got {before!r}",
            )
            run.check(
                screen.row_text(i)[LEFT_PAD : LEFT_PAD + len(text)] == text,
                f"logo row {i} art should start at column {LEFT_PAD + 1}",
            )

    # Panel and separator rows sit on 7 and 8.
    panel = screen.row_text(PANEL_ROW)
    run.check(
        "prefill:" in panel and "tok/s" in panel,
        f"panel row {PANEL_ROW} should hold the stats line, got {panel.rstrip()!r}",
    )
    run.check(
        screen.row_text(SEPARATOR_ROW, rstrip=True) == SEPARATOR_TEXT,
        f"separator row {SEPARATOR_ROW} mismatch, got {screen.row_text(SEPARATOR_ROW, True)!r}",
    )

    # No conversation text leaked onto any header row (scroll containment).
    for r in range(1, SCROLL_TOP):
        run.check(
            "line " not in screen.row_text(r),
            f"header row {r} should hold no conversation text, got {screen.row_text(r, True)!r}",
        )

    # The region rows 9..24 hold exactly the last 16 lines; earlier lines gone.
    expected_rows = expected_region_lines()
    for offset, want in enumerate(expected_rows):
        row = SCROLL_TOP + offset
        got = screen.row_text(row, rstrip=True)
        run.check(
            got == want,
            f"region row {row} should be {want!r}, got {got!r}",
        )

    # The lines that scrolled off the top must be gone from the whole grid.
    all_text = "\n".join(screen.rows_text(rstrip=True))
    for k in range(1, N_LINES - REGION_HEIGHT + 1):
        gone = f"line {k:02d}"
        run.check(
            gone not in all_text,
            f"{gone!r} should have scrolled off the region but is still on screen",
        )


def check_strip_escapes(run: Run) -> None:
    # The M8a CSI forms plus the M8b full-screen forms must all be stripped.
    sample = (
        ESC
        + b"[?1049h"
        + ESC
        + b"[2J"
        + ESC
        + b"[H"
        + ESC
        + b"[9;24r"
        + ESC
        + b"[9;1H"
        + ESC
        + b"[1;32m"
        + b"USER:"
        + ESC
        + b"[0m"
        + ESC
        + b"7"
        + b"Warsaw"
        + ESC
        + b"8"
        + ESC
        + b"[r"
        + ESC
        + b"[?1049l"
        + ESC
        + b"[0 q"
    )
    stripped = strip_escapes(sample)
    run.check(
        ESC not in stripped,
        f"strip_escapes left an escape byte behind: {stripped!r}",
    )
    run.check(
        stripped == b"USER:Warsaw",
        f"strip_escapes should leave only the text, got {stripped!r}",
    )
    # Specifically prove the two-byte ESC7/ESC8 (not matched by the M8a CSI-only
    # regex) are removed -- the extension this task adds.
    run.check(
        strip_escapes(ESC + b"7" + b"X" + ESC + b"8") == b"X",
        "strip_escapes must remove the two-byte ESC7/ESC8 cursor save/restore",
    )


def check_osc_sequences(run: Run) -> None:
    """OSC-12 (set cursor colour) and OSC-112 (reset) must be stripped from the
    content and must leave the grid and the cursor untouched (M8c task 6.1).

    OR-CURSOR-COLOR emits these as BEL-terminated OSC sequences: ESC]12;#00ff00
    BEL to set the green cursor, ESC]112 BEL to reset it. An OSC is not a CSI --
    it runs to an explicit terminator rather than a final byte -- so the screen
    model treats ESC ] as a consume-to-terminator no-op and strip_escapes removes
    the whole sequence.
    """
    osc12 = ESC + b"]12;#00ff00\x07"  # set the cursor colour (green), BEL-terminated
    osc112 = ESC + b"]112\x07"  # reset the cursor colour, BEL-terminated

    # Feeding text with the two OSC sequences interleaved must leave exactly the
    # same grid and cursor as feeding the text with the OSC sequences removed.
    with_osc = Screen(rows=ROWS, cols=COLS)
    with_osc.feed(b"AB" + osc12 + b"CD" + osc112 + b"EF")
    without_osc = Screen(rows=ROWS, cols=COLS)
    without_osc.feed(b"ABCDEF")
    run.check(
        with_osc.rows_text(rstrip=True) == without_osc.rows_text(rstrip=True),
        "OSC-12/OSC-112 must leave the grid unchanged",
    )
    run.check(
        with_osc.cursor == without_osc.cursor,
        f"OSC-12/OSC-112 must leave the cursor unchanged: "
        f"got {with_osc.cursor}, want {without_osc.cursor}",
    )

    # The ST (ESC backslash) terminator form is also a no-op on the grid.
    osc12_st = ESC + b"]12;#00ff00" + ESC + b"\\"
    with_st = Screen(rows=ROWS, cols=COLS)
    with_st.feed(b"X" + osc12_st + b"Y")
    without_st = Screen(rows=ROWS, cols=COLS)
    without_st.feed(b"XY")
    run.check(
        with_st.rows_text(rstrip=True) == without_st.rows_text(rstrip=True)
        and with_st.cursor == without_st.cursor,
        "an ST-terminated OSC must leave the grid and cursor unchanged",
    )

    # strip_escapes removes both OSC forms, leaving only the surrounding text.
    stripped = strip_escapes(b"AB" + osc12 + b"CD" + osc112 + b"EF")
    run.check(
        stripped == b"ABCDEF",
        f"strip_escapes must remove the OSC-12/OSC-112 sequences, got {stripped!r}",
    )
    run.check(
        ESC not in stripped,
        f"strip_escapes left an escape byte behind: {stripped!r}",
    )
    run.check(
        strip_escapes(b"X" + osc12_st + b"Y") == b"XY",
        "strip_escapes must remove an ST-terminated OSC sequence",
    )


def main() -> None:
    run = Run()
    check_screen_model(run)
    check_strip_escapes(run)
    check_osc_sequences(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
