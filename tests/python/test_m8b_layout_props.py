"""M8b layout/throughput property tests (full-screen TUI, task 2.2).

These drive `build/tui-layout-harness` (tests/cobol/tui-layout-harness.cob),
the thin COBOL probe that performs, for each property, exactly the computation
the runtime uses and emits the REAL router bytes (or the raw computed value):

Property 1 (logo centering): the harness drives the real TUI entry TU-HEADER at
a given terminal width with the Color_Switch ON, so TU-HEADER's own
TU-COMPUTE-LEFTPAD computes the Logo block width from the longest *trimmed* Logo
row (banner.cpy) in DISPLAY COLUMNS -- the count of non-continuation UTF-8 bytes,
so each 3-byte block glyph counts as one cell -- and positions each Logo row with
a real OR-CURSOR-POS (CUP) escape. This test parses the CUP column of the eight
Logo rows (M8d); the left pad is column - 1, which must equal max(0, (cols - w) // 2)
under COBOL integer truncation, with w the display-column width of the longest
trimmed Logo row. A byte-width (x3) measurement would over-pad and fail here.

Property 2 (scroll-region bounds): the harness reproduces the main program's
scroll decision -- a DECSTBM ESC[{h+1};{r}r through the real OR-SCROLL-REGION
when r >= h+1, and nothing when r <= h.

Property 3 (throughput): the harness reproduces the live panel's guarded
tokens-per-second -- n / d when d > 0 and n > 0, else exactly 0, never dividing
otherwise -- and writes the resulting COMP-2 as its eight raw IEEE-754 bytes.

The Python references below encode the DESIGN formulae straight from the
requirements -- the clamped centering max(0, (cols - w) // 2), the r >= h+1
scroll-region decision, and the guarded n / d -- computed independently in
Python. The logo width w is derived independently from the committed logo art
in cobol/copy/banner.cpy (the longest row after trimming trailing spaces,
measured in display columns = code points, not bytes), not from the COBOL
runtime. The COBOL harness emits the REAL runtime bytes/values;
when they disagree the bug is in the COBOL runtime and the COBOL is fixed, never
the Python reference. The Python is the authority for correctness; the COBOL is
the thing under test.

Three properties, each a `@given` function run through `Run.property`; `main`
runs them in order and ends with a single `Run.finish`, printing
`M8B-LAYOUT-PROPS TESTS: all passed` on success (exit 0).
"""

from __future__ import annotations

import math
import re
import struct
import subprocess
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import example, given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "tui-layout-harness"
BANNER_CPY = REPO_ROOT / "cobol" / "copy" / "banner.cpy"

ESC = b"\x1b"

# The fixed 17-byte case record read by tui-layout-harness.cob: a verb byte then
# two int32 LE (cols/h/n and r) and one f64 LE (duration).
RECORD = struct.Struct("<ciid")

# A CUP escape: ESC[{row};{col}H. The TUI positions every Logo row with one.
CUP_RE = re.compile(rb"\x1b\[(\d+);(\d+)H")


def logo_width() -> int:
    """The DESIGN logo width: the longest banner.cpy Logo row in DISPLAY COLUMNS.

    Parsed independently from the committed art (the three quoted literals of the
    01 BN-LOGO block), so this reference does not depend on the COBOL runtime
    under test. `read_text` decodes UTF-8, so `len(s)` counts Unicode code points
    -- one per rendered terminal cell, both the 3-byte block glyphs and the 1-byte
    ASCII spaces -- which is the display-column width, NOT the byte length.
    """
    text = BANNER_CPY.read_text(encoding="utf-8")
    start = text.index("01  BN-LOGO.")
    end = text.index("BN-LOGO-ROWS", start)
    literals = re.findall(r'"([^"]*)"', text[start:end])
    assert literals, "no Logo literals found in banner.cpy"
    return max(len(s.rstrip()) for s in literals)


LOGO_WIDTH = logo_width()


def expected_pad(cols: int, w: int) -> int:
    """The clamped floor-division left pad the runtime must apply (R2.2, R2.3)."""
    if w >= cols:
        return 0
    return (cols - w) // 2


def ensure_harness() -> None:
    """Build build/tui-layout-harness if missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/tui-layout-harness"], cwd=REPO_ROOT, check=True)


def run_harness(verb: bytes, a: int, b: int, d: float) -> bytes:
    """Drive the harness with one case; return the raw bytes it wrote."""
    record = RECORD.pack(verb, a, b, d)
    proc = subprocess.run([str(HARNESS)], input=record, capture_output=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"tui-layout-harness exited {proc.returncode}: "
            f"{proc.stdout!r} {proc.stderr.decode(errors='replace')}"
        )
    return proc.stdout


# --- Property 1 ---------------------------------------------------------------


def property_1_centering(run: Run) -> bool:
    """Logo centering is the clamped floor-division left pad, for any width."""
    title = "Property 1: Logo centering is a clamped floor-division left pad"

    # Feature: m8-ui-polish, Property 1: Logo centering is a clamped
    # floor-division max(0, (cols - w) / 2) applied to every Logo row, where w
    # is the display-column (non-continuation-byte) width of the longest row.
    # **Validates: Requirements 1.5, 1.6, 1.7**
    @PBT
    @given(st.integers(min_value=0, max_value=1000))
    @example(cols=0)
    @example(cols=1)
    @example(cols=LOGO_WIDTH)
    @example(cols=LOGO_WIDTH - 1)
    @example(cols=LOGO_WIDTH + 1)
    def prop(cols: int) -> None:
        out = run_harness(b"C", cols, 0, 0.0)
        cups = CUP_RE.findall(out)
        # Logo rows 1..8 are each positioned with a CUP; the left pad is col-1.
        pads = {int(row): int(col) - 1 for row, col in cups if 1 <= int(row) <= 8}
        assert len(pads) == 8, f"expected 8 Logo-row CUPs, got {sorted(pads)} (out={out!r})"
        want = expected_pad(cols, LOGO_WIDTH)
        for row, pad in sorted(pads.items()):
            assert pad == want, (
                f"row {row} left pad {pad} != expected {want} for cols={cols} w={LOGO_WIDTH}"
            )
        # The block-centering consequence: when w < cols the left and right
        # blank columns differ by at most one; when w >= cols the pad is zero.
        if LOGO_WIDTH < cols:
            right = cols - LOGO_WIDTH - want
            assert abs(want - right) <= 1, (
                f"left pad {want} and right blank {right} differ by more than one "
                f"for cols={cols} w={LOGO_WIDTH}"
            )
        else:
            assert want == 0, f"pad {want} not zero though w={LOGO_WIDTH} >= cols={cols}"

    return run.property(prop, title)


# --- Property 2 ---------------------------------------------------------------


def property_2_scroll_bounds(run: Run) -> bool:
    """Scroll-region DECSTBM is emitted exactly when r >= h+1."""
    title = "Property 2: Scroll-region bounds are piecewise in (Header_Height, rows)"

    # Feature: m8-ui-polish, Property 2: the runtime emits ESC[{h+1};{r}r
    # exactly when r >= h+1, and no scroll-region sequence when r <= h. The
    # M8d Header_Height is 14; the property is parameterised over h, so it
    # covers 14 along with every other height.
    # **Validates: Requirements 6.2, 6.6**
    @PBT
    @given(
        st.integers(min_value=0, max_value=60),
        st.integers(min_value=0, max_value=200),
    )
    @example(h=10, r=5)  # r < h
    @example(h=10, r=10)  # r == h (no region)
    @example(h=10, r=11)  # r == h+1 (first row that fits)
    @example(h=14, r=14)  # M8d Header_Height, r == h (no region)
    @example(h=14, r=15)  # M8d Header_Height, r == h+1 (scroll top = 15)
    @example(h=14, r=24)  # M8d header in a 24-row terminal (ESC[15;24r)
    @example(h=0, r=0)  # degenerate
    def prop(h: int, r: int) -> None:
        out = run_harness(b"S", h, r, 0.0)
        if r >= h + 1:
            expected = ESC + b"[" + str(h + 1).encode() + b";" + str(r).encode() + b"r"
            assert out == expected, (
                f"DECSTBM mismatch for h={h} r={r}: out={out!r} expected={expected!r}"
            )
        else:
            assert out == b"", f"scroll-region emitted though r={r} <= h={h}: out={out!r}"

    return run.property(prop, title)


# --- Property 3 ---------------------------------------------------------------


def property_3_throughput(run: Run) -> bool:
    """Throughput is a guarded count-over-duration: n/d, else exactly 0."""
    title = "Property 3: Throughput is a guarded count-over-duration"

    durations = st.one_of(
        st.floats(min_value=0.001, max_value=1000.0),
        st.sampled_from([0.0, -0.5, -1.0, -100.0]),
    )

    # Feature: m8-full-screen, Property 3: the reported tok/s equals n/d when
    # d > 0 and n > 0, and equals exactly 0 otherwise (never dividing when
    # d <= 0 or n = 0).
    # **Validates: Requirements 4.6, 4.7, 5.1, 5.4, 5.5**
    @PBT
    @given(st.integers(min_value=0, max_value=100000), durations)
    @example(n=0, d=1.0)  # n = 0 edge
    @example(n=5, d=0.0)  # d = 0 edge
    @example(n=5, d=-1.0)  # d < 0 edge
    @example(n=0, d=0.0)  # both edges
    def prop(n: int, d: float) -> None:
        out = run_harness(b"T", n, 0, d)
        assert len(out) == 8, f"expected 8 throughput bytes, got {out!r}"
        got = struct.unpack("<d", out)[0]
        if d > 0 and n > 0:
            want = n / d
            assert math.isclose(got, want, rel_tol=1e-9, abs_tol=1e-12), (
                f"throughput {got!r} != n/d {want!r} for n={n} d={d!r}"
            )
        else:
            assert got == 0.0, (
                f"throughput {got!r} not exactly 0 for n={n} d={d!r} "
                f"(no division must be performed when d <= 0 or n = 0)"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    property_1_centering(run)
    property_2_scroll_bounds(run)
    property_3_throughput(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
