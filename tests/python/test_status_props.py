"""TU-STATUS throughput property test for the M8 streaming/TUI milestone (task 3.3).

This drives `build/tui-harness` (tests/cobol/tui-harness.cob), a thin COBOL probe
that reads one case on standard input (two token counts, two phase durations, and
the context limit), sets the EXTERNAL UI-STATE with the Color_Switch off, calls
the real TUI entry TU-STATUS, and lets the one compact status line TU-STATUS
renders through OR-WRITE land on standard output. Since task 8.3 (R13.1) the
Status_Line is a single compact `<tps> tok/s` line carrying only the
Generation_Throughput, so this test parses the one throughput figure out of that
output -- the figure TU-STATUS actually computes and renders, never a
re-implementation here. The harness links only the TUI object, the Output_Router
object, and the M2 platform wrapper (PF-FLUSH); no model (weights/tokenizer) is
loaded, so each run is a cheap subprocess.

Property 8 (throughput is finite for any duration): for any non-negative emitted
count and any non-negative decode duration including zero, the rendered
Generation_Throughput is a finite number, equal to emitted / decode when the
decode duration is positive, and the zero-duration guard value 0.00 when it is
zero. The prompt count and prefill duration are still fed to TU-STATUS (it takes
all five M6 arguments) but no longer appear on the compact line, so the property
is stated over the one figure that is rendered. The TUI renders the figure to two
decimals truncated toward zero, so the equality is checked "within the rounding":
the rendered figure lies within one two-decimal step of emitted / decode.
"""

from __future__ import annotations

import math
import re
import struct
import subprocess
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "tui-harness"

# The fixed 28-byte input record read by tests/cobol/tui-harness.cob: two i32
# counts and the i32 context limit, then the two f64 durations (counts first so
# the record is contiguous with no COMP-2 alignment padding).
RECORD = struct.Struct("<iiidd")

# The one rendered throughput "<tps> tok/s" on the compact Status_Line (R13.1);
# exactly one match per run, the Generation_Throughput.
TPS_RE = re.compile(rb"([0-9]+\.[0-9]+) tok/s")

CONTEXT_LIMIT = 2048

# Counts and durations kept within the status line's fixed-decimal throughput
# field. TU-TPS-ED is PIC -(5)9.9(2): a floating-sign string of five "-" gives
# four digit positions plus the one fixed "9", so the field holds five integer
# digits (max magnitude 99999.99). Counts <= 5000 with a nonzero duration >= 0.1
# keep count/duration <= 5e4, so the rendered figure never overflows the field
# and the property stays about the computation, not a rendering artifact (an
# overflow would silently drop the high-order digit). Zero is included
# explicitly to exercise the zero-duration guard (R13.5).
counts = st.integers(min_value=0, max_value=5000)
durations = st.one_of(
    st.just(0.0),
    st.floats(min_value=0.1, max_value=1000.0, allow_nan=False, allow_infinity=False),
)


def ensure_harness() -> None:
    """Build build/tui-harness if missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/tui-harness"], cwd=REPO_ROOT, check=True)


def run_status(prompt: int, emitted: int, prefill: float, decode: float) -> float:
    """Drive the harness with one case; return the rendered Generation_Throughput."""
    record = RECORD.pack(prompt, emitted, CONTEXT_LIMIT, prefill, decode)
    proc = subprocess.run([str(HARNESS)], input=record, capture_output=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"tui-harness exited {proc.returncode}: "
            f"{proc.stdout!r} {proc.stderr.decode(errors='replace')}"
        )
    figs = TPS_RE.findall(proc.stdout)
    if len(figs) != 1:
        raise RuntimeError(f"expected one tok/s figure, got {figs!r} in {proc.stdout!r}")
    return float(figs[0])


# --- Property 8 ---------------------------------------------------------------


def property_8_throughput_finite(run: Run) -> bool:
    """Throughput is finite for any duration: count/duration when positive, else 0."""
    title = "Property 8: Throughput is finite for any duration"

    # Feature: m8-streaming-tui, Property 8: Throughput is finite for any duration
    # **Validates: Requirements 13.3, 13.4, 13.5**
    @PBT
    @given(counts, counts, durations, durations)
    def prop(prompt: int, emitted: int, prefill: float, decode: float) -> None:
        # The prompt count and prefill duration are passed to TU-STATUS but no
        # longer rendered (R13.1); the one figure on the compact line is the
        # Generation_Throughput = emitted / decode.
        gen_tps = run_status(prompt, emitted, prefill, decode)
        # Finite for every input, including a zero decode duration (R13.4): the
        # guard means no run divides by zero and no inf/nan is ever rendered.
        assert math.isfinite(gen_tps), (
            f"generation throughput is not finite: {gen_tps} (emitted={emitted} decode={decode})"
        )
        if decode > 0:
            # Equals emitted / decode (R13.3), within the two-decimal truncation:
            # gen_tps lies in (expected - 0.01, expected].
            expected = emitted / decode
            assert -1e-6 <= expected - gen_tps <= 0.01 + 1e-6, (
                f"generation throughput {gen_tps} not within rounding of "
                f"{emitted}/{decode} = {expected}"
            )
        else:
            # Zero-duration guard renders exactly 0.00 (R13.4).
            assert gen_tps == 0.0, (
                f"zero-duration guard did not render 0.00: {gen_tps} (emitted={emitted})"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    property_8_throughput_finite(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
