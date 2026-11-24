"""Output_Router property tests for the M8 streaming/TUI milestone (task 1.2).

These drive `build/output-router-harness` (tests/cobol/output-router-harness.cob),
a thin COBOL probe that reads one case on standard input, sets the EXTERNAL
UI-STATE, reproduces the bytes the Output_Router writes for a styled run, and
emits exactly those bytes on standard output so this test can inspect them raw.
The harness links only the router object and the M2 platform wrapper (PF-FLUSH),
no BLAS and no model, so each run is a cheap subprocess.

Two properties, each a `@given` function run through `Run.property`; `main`
runs them in order and ends with a single `Run.finish`, printing
`ROUTER-PROPS TESTS: all passed` on success (exit 0).

Property 6 (colour off): for any text and any Intensity/Theme, the router output
contains no `0x1B` byte and equals the given text exactly.
Property 7 (colour on): for any text and any Intensity/Theme, the router frames
the text with the active Theme/Intensity SGR sequence and ends the run with the
reset `ESC[0m`, so no styling persists past the text.

The expected SGR payloads below mirror the `OR-SGR` table in
cobol/output-router.cob; the router is authoritative, so a disagreement is a
router defect, never a payload to "fix" here.
"""

from __future__ import annotations

import struct
import subprocess
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "output-router-harness"

ESC = b"\x1b"
RESET = b"\x1b[0m"

# The SGR parameter table, (Theme, Intensity) -> payload, mirroring the OR-SGR
# table in cobol/output-router.cob. Theme 1 Green / 2 Amber / 3 White; Intensity
# 1 Dim (SGR 2) / 2 Normal (SGR 22) / 3 Bright (SGR 1).
SGR = {
    (1, 1): b"2;32",
    (1, 2): b"22;32",
    (1, 3): b"1;32",
    (2, 1): b"2;38;5;214",
    (2, 2): b"22;38;5;214",
    (2, 3): b"1;38;5;214",
    (3, 1): b"2;37",
    (3, 2): b"22;37",
    (3, 3): b"1;37",
}

# Input record header: color, verb, nl (one byte each) then three int32 LE
# (theme, intensity, text length); the 256-byte text field follows. Matches the
# fixed 271-byte record read by tests/cobol/output-router-harness.cob.
HEADER = struct.Struct("<ccciii")

# Text bytes exclude 0x1B: Properties 6/7 are about the router introducing (or
# not) escape bytes, so the input never carries one. Capped at 256 (the router
# OR-TEXT width); 200 keeps a margin.
text_bytes = st.binary(min_size=0, max_size=200).map(lambda b: b.replace(ESC, b""))
themes = st.integers(min_value=1, max_value=3)
intensities = st.integers(min_value=1, max_value=3)
# Both styled-run entries: "O" is OR-OPEN + text + OR-CLOSE (the Streamer path),
# "W" is OR-WRITE with no trailing newline (the TUI path); with nl="N" both
# produce the identical open/text/close framing, so one expected formula covers
# them and both router entries are exercised.
verbs = st.sampled_from([b"O", b"W"])


def ensure_harness() -> None:
    """Build build/output-router-harness if missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/output-router-harness"], cwd=REPO_ROOT, check=True)


def run_router(color: bytes, verb: bytes, theme: int, intensity: int, text: bytes) -> bytes:
    """Drive the harness with one case; return the raw router output bytes."""
    assert len(text) <= 256
    record = HEADER.pack(color, verb, b"N", theme, intensity, len(text)) + text.ljust(256, b"\x00")
    proc = subprocess.run([str(HARNESS)], input=record, capture_output=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"output-router-harness exited {proc.returncode}: "
            f"{proc.stdout!r} {proc.stderr.decode(errors='replace')}"
        )
    return proc.stdout


# --- Property 6 ---------------------------------------------------------------


def property_6_colour_off(run: Run) -> bool:
    """Colour off: output has no escape byte and equals the given text."""
    title = "Property 6: Colour-off writes no escape byte and equals the text"

    # Feature: m8-streaming-tui, Property 6: Colour-off writes no escape byte
    # **Validates: Requirements 2.2**
    @PBT
    @given(verbs, themes, intensities, text_bytes)
    def prop(verb: bytes, theme: int, intensity: int, text: bytes) -> None:
        out = run_router(b"N", verb, theme, intensity, text)
        assert ESC not in out, (
            f"colour off output holds an escape byte: verb={verb!r} "
            f"theme={theme} intensity={intensity} out={out!r}"
        )
        assert out == text, (
            f"colour off output != input text: verb={verb!r} theme={theme} "
            f"intensity={intensity} out={out!r} text={text!r}"
        )

    return run.property(prop, title)


# --- Property 7 ---------------------------------------------------------------


def property_7_styled_runs_reset(run: Run) -> bool:
    """Colour on: output is ESC[payload]m + text + ESC[0m for the active cell."""
    title = "Property 7: Styled runs frame the text and always reset with ESC[0m"

    # Feature: m8-streaming-tui, Property 7: Styled runs always reset
    # **Validates: Requirements 2.3, 2.4, 8.1**
    @PBT
    @given(verbs, themes, intensities, text_bytes)
    def prop(verb: bytes, theme: int, intensity: int, text: bytes) -> None:
        out = run_router(b"Y", verb, theme, intensity, text)
        expected = ESC + b"[" + SGR[(theme, intensity)] + b"m" + text + RESET
        assert out == expected, (
            f"styled run framing mismatch: verb={verb!r} theme={theme} "
            f"intensity={intensity} out={out!r} expected={expected!r}"
        )
        # The run ends with the reset, so no styling persists past the text.
        assert out.endswith(RESET), (
            f"styled run does not end with ESC[0m: verb={verb!r} theme={theme} "
            f"intensity={intensity} out={out!r}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    property_6_colour_off(run)
    property_7_styled_runs_reset(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
