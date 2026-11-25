"""Output_Router full-screen escape property tests (M8b task 1.2).

These drive `build/output-router-harness` (tests/cobol/output-router-harness.cob),
the same thin COBOL probe the M8a Properties 6/7 use. It reads one case on
standard input, sets the EXTERNAL UI-STATE Color_Switch, CALLs one router entry
with the given arguments (top/bottom for OR-SCROLL-REGION, row/col for
OR-CURSOR-POS, none for the rest), and emits exactly the bytes the router wrote
on standard output so this test can inspect them raw. The harness links only the
router object and the M2 platform wrapper (PF-FLUSH), no BLAS and no model, so
each run is a cheap subprocess.

Two properties, each a `@given` function run through `Run.property`; `main`
runs them in order and ends with a single `Run.finish`, printing
`M8B-ROUTER-PROPS TESTS: all passed` on success (exit 0).

Property 4 (colour off): for any of the seven new full-screen verbs, including
OR-SCROLL-REGION / OR-CURSOR-POS with any generated top/bottom/row/col, the
router output contains no `0x1B` escape byte.
Property 5 (colour on): for any of the seven verbs, the router output equals
exactly the one defined escape sequence for that verb, byte-for-byte, with the
DECSTBM / CUP parameters formatted from the generated integers.

This module also carries the M8c cursor-colour property (the "C" harness verb
drives OR-CURSOR-COLOR):

Property 2 (m8-ui-refinements): the cursor-colour escape is Color_Switch-gated.
For any OR-CURSOR-COLOR mode, a colour-off run writes no `0x1B` byte; a colour-on
run equals exactly the one OSC sequence for that mode (`ESC]12;#00ff00`+BEL for
mode 1, `ESC]112`+BEL otherwise) and nothing else.

The expected sequences below are the DESIGN authority for the M8b full-screen
escapes (the requirements); the COBOL router under test emits the real bytes, so
a disagreement is a router defect, never a sequence to "fix" here.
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
BEL = b"\x07"

# The two OSC cursor-colour sequences OR-CURSOR-COLOR writes (M8c, Property 2).
# These are the DESIGN authority (Requirement 7): mode 1 sets the theme green
# (OSC 12), any other mode resets the cursor colour to the default (OSC 112).
# Both are terminated by BEL (0x07), as the router emits them.
CURSOR_COLOR_SET = ESC + b"]12;#00ff00" + BEL
CURSOR_COLOR_RESET = ESC + b"]112" + BEL

# The harness verb that drives OR-CURSOR-COLOR; the mode travels in the theme
# (arg-a) int32 field. See the EVALUATE in output-router-harness.cob.
CC_VERB = b"C"

# Input record header: color, verb, nl (one byte each) then three int32 LE
# (theme/arg-a, intensity/arg-b, text length); a 256-byte text field follows.
# Matches the fixed 271-byte record read by output-router-harness.cob. For the
# full-screen verbs the theme/intensity fields carry the two numeric arguments
# (top/row and bottom/col); the text field is unused (length 0).
HEADER = struct.Struct("<ccciii")

# The seven full-screen verbs. ARG_VERBS take two numeric parameters (top/bottom
# or row/col); NOARG_VERBS take none. The verb bytes mirror the EVALUATE in
# tests/cobol/output-router-harness.cob.
NOARG_VERBS = [b"A", b"L", b"E", b"V", b"T"]
ARG_VERBS = [b"G", b"P"]
ALL_VERBS = NOARG_VERBS + ARG_VERBS

# The parameters are 1-based rows/columns rendered through the router's
# PIC Z(4)9 numeric-edited idiom, which holds up to five digits (0..99999);
# 0 is included to exercise the leading-zero-suppression edge.
params = st.integers(min_value=0, max_value=99999)
noarg_verbs = st.sampled_from(NOARG_VERBS)
arg_verbs = st.sampled_from(ARG_VERBS)
all_verbs = st.sampled_from(ALL_VERBS)

# OR-CURSOR-COLOR modes: 1 sets the green cursor, anything else resets it. The
# range covers mode 1, mode 0, and a couple of other values so the reset branch
# (OR-CC-MODE <> 1) is exercised too.
cc_modes = st.integers(min_value=0, max_value=3)


def expected_sequence(verb: bytes, a: int, b: int) -> bytes:
    """The one defined escape sequence a colour-on router write must equal."""
    if verb == b"A":
        return ESC + b"[?1049h"
    if verb == b"L":
        return ESC + b"[?1049l"
    if verb == b"E":
        return ESC + b"[r"
    if verb == b"V":
        return ESC + b"7"
    if verb == b"T":
        return ESC + b"8"
    if verb == b"G":
        return ESC + b"[" + str(a).encode() + b";" + str(b).encode() + b"r"
    if verb == b"P":
        return ESC + b"[" + str(a).encode() + b";" + str(b).encode() + b"H"
    raise AssertionError(f"unknown verb {verb!r}")


def expected_cursor_color(mode: int) -> bytes:
    """The one OSC sequence a colour-on OR-CURSOR-COLOR write must equal."""
    return CURSOR_COLOR_SET if mode == 1 else CURSOR_COLOR_RESET


def ensure_harness() -> None:
    """Build build/output-router-harness if missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/output-router-harness"], cwd=REPO_ROOT, check=True)


def run_router(color: bytes, verb: bytes, a: int, b: int) -> bytes:
    """Drive the harness with one full-screen case; return the raw router bytes."""
    record = HEADER.pack(color, verb, b"N", a, b, 0) + b"\x00" * 256
    proc = subprocess.run([str(HARNESS)], input=record, capture_output=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"output-router-harness exited {proc.returncode}: "
            f"{proc.stdout!r} {proc.stderr.decode(errors='replace')}"
        )
    return proc.stdout


# --- Property 4 ---------------------------------------------------------------


def property_4_colour_off(run: Run) -> bool:
    """Colour off: no full-screen verb writes an escape byte, for any argument."""
    title = "Property 4: Colour-off writes no escape byte for any full-screen verb"

    # Feature: m8-full-screen, Property 4: Colour-off writes no escape byte
    # **Validates: Requirements 6.1, 6.3, 6.4, 1.6**
    @PBT
    @given(all_verbs, params, params)
    def prop(verb: bytes, a: int, b: int) -> None:
        out = run_router(b"N", verb, a, b)
        assert ESC not in out, (
            f"colour off output holds an escape byte: verb={verb!r} a={a} b={b} out={out!r}"
        )

    return run.property(prop, title)


# --- Property 5 ---------------------------------------------------------------


def property_5_colour_on_exact(run: Run) -> bool:
    """Colour on: each verb emits exactly its one defined escape sequence."""
    title = "Property 5: Colour-on emits exactly the defined sequence for each verb"

    # Feature: m8-full-screen, Property 5: Colour-on emits the exact sequence
    # **Validates: Requirements 6.1, 6.3, 6.4, 10.2**
    @PBT
    @given(all_verbs, params, params)
    def prop(verb: bytes, a: int, b: int) -> None:
        out = run_router(b"Y", verb, a, b)
        expected = expected_sequence(verb, a, b)
        assert out == expected, (
            f"full-screen sequence mismatch: verb={verb!r} a={a} b={b} "
            f"out={out!r} expected={expected!r}"
        )

    return run.property(prop, title)


# --- Property 2 (m8-ui-refinements) -------------------------------------------


def property_2_cursor_colour_gated(run: Run) -> bool:
    """Cursor colour: Color_Switch-gated, exactly one OSC sequence per mode."""
    title = "Property 2: The cursor-colour escape is Color_Switch-gated"

    # Feature: m8-ui-refinements, Property 2: cursor-colour is Color_Switch-gated
    # **Validates: Requirements 7.2, 7.3**
    @PBT
    @given(cc_modes)
    def prop(mode: int) -> None:
        off = run_router(b"N", CC_VERB, mode, 0)
        assert ESC not in off, (
            f"colour off output holds an escape byte: mode={mode} out={off!r}"
        )
        on = run_router(b"Y", CC_VERB, mode, 0)
        expected = expected_cursor_color(mode)
        assert on == expected, (
            f"cursor-colour sequence mismatch: mode={mode} "
            f"out={on!r} expected={expected!r}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    property_4_colour_off(run)
    property_5_colour_on_exact(run)
    property_2_cursor_colour_gated(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
