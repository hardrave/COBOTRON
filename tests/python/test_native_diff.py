"""Differential_Test property driver for the M7b -fnative-float patch (task 7.1).

Drives the harness in tools/native_diff.py. The corpus program
(``native_diff.DIFFERENTIAL_PROGRAM``) is compiled ONCE with the patched cobc +
-fnative-float and once with the stock cobc; each Hypothesis example then feeds
the two built binaries a fresh set of COMP-1/COMP-2 operand values and requires
their printed values to match in count and agree within 1e-12. That is the
``build/forward-harness`` idiom -- compile once, run many -- so the fast profile
stays well under a minute.

The corpus prints pure-arithmetic values AND values that flow through the four
Covered_Intrinsics (FUNCTION EXP/SQRT/SIN/COS); each value is compared against
the tolerance for its kind (``native_diff.VALUE_KINDS``): 1e-12 absolute for
arithmetic, the combined abs/rel bound for intrinsics (R9.5/R9.6).

Property 1 is the agreement property. Four failure-path controls exercise the
harness's reporting and non-zero exit: the two the task mandates (a program that
fails to compile, R9.2; a value-count mismatch, R9.6) plus a non-zero run (R9.3)
and an over-tolerance value pair (R9.6), so every reason the harness can report
is covered.

Run through `make test-native-diff` (COBOTRON_PBT defaults to fast); never by
calling python directly.
"""

from __future__ import annotations

import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import native_diff as nd

REPO_ROOT = Path(__file__).resolve().parents[2]


# --- operand strategy ---------------------------------------------------------
# Five operand doubles, each an integer multiple of GRID_STEP in [0.5, 30] with
# a random sign. The nonzero, bounded magnitude is deliberate: add/subtract/
# multiply of two doubles agree exactly on both paths, a division's last-bit
# rounding stays far below 1e-12 at these magnitudes (a divisor magnitude >= 0.5
# keeps every quotient finite and bounded), and EXP(D-A) reaches ~1e13 so the
# intrinsic combined tolerance's relative term is genuinely exercised.
#
# COMPARISON-OPERAND SCOPE (R9.8): the corpus compares D-A<D-B and D-C>=D-A, so
# the operands feeding those pairs must be constrained. Quantizing every operand
# to the GRID_STEP = 1e-4 grid guarantees any two operands are EITHER exactly
# equal (same sign and step count) OR separated by at least GRID_STEP in
# magnitude -- at the largest magnitude (30) a relative separation of ~3.3e-6,
# comfortably more than the stock decimal comparison's ~1e-7 (seven-significant-
# digit) resolution. So the generated comparison pairs are never sub-resolution
# adjacent doubles: the case a real full-profile run surfaced,
# [-30.0, -29.999999999999996], where native's true IEEE `<` called them unequal
# while stock's decimal-rounded compare called them equal. The native IEEE
# comparison is intentionally FINER than stock's decimal comparison, and this
# test deliberately does not assert agreement at sub-resolution operand pairs.
# This is a generator-scope + documentation choice (R9.8), NOT a loosening of the
# committed 1e-12 arithmetic tolerance; the acceptance ids remain the final
# arbiter of model correctness.
_GRID_STEP = 1e-4
_MIN_STEPS = 5_000  # 0.5  / 1e-4
_MAX_STEPS = 300_000  # 30.0 / 1e-4


@st.composite
def operand_sets(draw: st.DrawFn) -> list[float]:
    def one() -> float:
        magnitude = draw(st.integers(min_value=_MIN_STEPS, max_value=_MAX_STEPS)) * _GRID_STEP
        return -magnitude if draw(st.booleans()) else magnitude

    return [one() for _ in range(nd.N_OPERANDS)]


# --- Property 1 ---------------------------------------------------------------


def property_1_agreement(run: Run, differ: nd.Differential) -> bool:
    """The native path agrees with the decimal path within the per-kind tolerance."""
    title = (
        "Property 1: the native path agrees with the decimal path within the per-value tolerance"
    )

    # Feature: m7-native-float-compiler, Property 1:
    # the native path agrees with the decimal path within the per-value tolerance
    # (1e-12 absolute for arithmetic; the combined abs/rel bound for intrinsics)
    # **Validates: Requirements 4.2, 4.5, 4.6, 4.7, 4.8, 4.9, 9.4, 9.5, 9.6, 9.8**
    @PBT
    @given(operands=operand_sets())
    def prop(operands: list[float]) -> None:
        outcome = differ.diff(operands, kinds=nd.VALUE_KINDS)
        assert outcome.ok, f"operands={operands}: [{outcome.reason}] {outcome.message}"

    return run.property(prop, title)


# --- failure-path controls ----------------------------------------------------

# A program that cannot compile under either compiler: D-A / D-B are undefined.
BAD_SOURCE = """\
       IDENTIFICATION DIVISION.
       PROGRAM-ID. BADCOMP.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 R COMP-2.
       PROCEDURE DIVISION.
           COMPUTE R = D-A + D-B
           STOP RUN.
"""

# A program that runs but exits non-zero (RETURN-CODE 3 is the exit status).
RUN_FAIL_SOURCE = """\
       IDENTIFICATION DIVISION.
       PROGRAM-ID. RUNFAIL.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 R COMP-2.
       PROCEDURE DIVISION.
           COMPUTE R = 2 + 2
           DISPLAY R
           MOVE 3 TO RETURN-CODE
           STOP RUN.
"""


def count_program(n: int) -> str:
    """A program that prints exactly ``n`` numeric values."""
    lines = [
        "       IDENTIFICATION DIVISION.",
        "       PROGRAM-ID. CNT.",
        "       DATA DIVISION.",
        "       WORKING-STORAGE SECTION.",
        "       01 R COMP-2.",
        "       PROCEDURE DIVISION.",
    ]
    for i in range(n):
        lines.append(f"           COMPUTE R = {i + 1} + 1")
        lines.append("           DISPLAY R")
    lines += ["           MOVE 0 TO RETURN-CODE", "           STOP RUN."]
    return "\n".join(lines) + "\n"


def value_program(literal: str) -> str:
    """A program that prints one COMP-2 value seeded from ``literal``."""
    return (
        "       IDENTIFICATION DIVISION.\n"
        "       PROGRAM-ID. VALP.\n"
        "       DATA DIVISION.\n"
        "       WORKING-STORAGE SECTION.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        f"           MOVE {literal} TO R\n"
        "           DISPLAY R\n"
        "           MOVE 0 TO RETURN-CODE\n"
        "           STOP RUN.\n"
    )


def cli_exit(
    tmpdir: Path,
    native_source: str,
    stock_source: str | None = None,
    inputs: list[float] | None = None,
    *,
    tag: str,
) -> int:
    """Invoke the harness CLI (native_diff.main) on temp sources; return its exit code."""
    nsrc = tmpdir / f"{tag}_native.cob"
    nsrc.write_text(native_source)
    argv = [str(nsrc)]
    if stock_source is not None:
        ssrc = tmpdir / f"{tag}_stock.cob"
        ssrc.write_text(stock_source)
        argv += ["--stock-source", str(ssrc)]
    if inputs is not None:
        argv += ["--input", ",".join(repr(x) for x in inputs)]
    return nd.main(argv)


def control_compile_failure(run: Run, tmpdir: Path) -> None:
    """R9.2: a program that fails to compile is reported, non-zero, without comparing."""
    title = "control: compile failure reported without comparing (R9.2)"
    outcome = nd.run_differential(BAD_SOURCE)
    run.check(
        (not outcome.ok) and outcome.reason == "compile" and not outcome.compared,
        f"{title}: ok={outcome.ok} reason={outcome.reason!r} compared={outcome.compared}",
    )
    rc = cli_exit(tmpdir, BAD_SOURCE, tag="compile")
    run.check(rc != 0, f"{title}: CLI exit was {rc}, expected non-zero")


def control_count_mismatch(run: Run, tmpdir: Path) -> None:
    """R9.6: a value-count mismatch is detected and named, non-zero exit."""
    title = "control: value-count mismatch detected and named (R9.6)"
    native, stock = count_program(2), count_program(3)
    outcome = nd.run_differential(native, stock)
    run.check(
        (not outcome.ok) and outcome.reason == "count" and not outcome.compared,
        f"{title}: ok={outcome.ok} reason={outcome.reason!r} compared={outcome.compared}",
    )
    run.check(
        "2" in outcome.message and "3" in outcome.message,
        f"{title}: message does not name both counts: {outcome.message!r}",
    )
    rc = cli_exit(tmpdir, native, stock, tag="count")
    run.check(rc != 0, f"{title}: CLI exit was {rc}, expected non-zero")


def control_run_nonzero(run: Run, tmpdir: Path) -> None:
    """R9.3: a build that exits non-zero when run is reported without comparing."""
    title = "control: non-zero run reported without comparing (R9.3)"
    outcome = nd.run_differential(RUN_FAIL_SOURCE)
    run.check(
        (not outcome.ok) and outcome.reason == "run" and not outcome.compared,
        f"{title}: ok={outcome.ok} reason={outcome.reason!r} compared={outcome.compared}",
    )
    rc = cli_exit(tmpdir, RUN_FAIL_SOURCE, tag="run")
    run.check(rc != 0, f"{title}: CLI exit was {rc}, expected non-zero")


def control_value_over_tolerance(run: Run, tmpdir: Path) -> None:
    """R9.6: an over-tolerance value pair is detected and named, non-zero exit."""
    title = "control: over-tolerance value pair detected and named (R9.6)"
    native, stock = value_program("1.0"), value_program("1.0001")
    outcome = nd.run_differential(native, stock)
    run.check(
        (not outcome.ok) and outcome.reason == "value" and outcome.compared,
        f"{title}: ok={outcome.ok} reason={outcome.reason!r} compared={outcome.compared}",
    )
    run.check(
        "absdiff" in outcome.message,
        f"{title}: message does not name the offending value: {outcome.message!r}",
    )
    rc = cli_exit(tmpdir, native, stock, tag="value")
    run.check(rc != 0, f"{title}: CLI exit was {rc}, expected non-zero")


def main() -> None:
    run = Run()
    with tempfile.TemporaryDirectory(prefix="native-diff-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        differ = nd.Differential(tmpdir)
        built = differ.build(nd.DIFFERENTIAL_PROGRAM)
        if not run.check(built.ok, f"corpus build: {built.message}"):
            run.finish(driver_name(__file__))
        property_1_agreement(run, differ)
        control_compile_failure(run, tmpdir)
        control_count_mismatch(run, tmpdir)
        control_run_nonzero(run, tmpdir)
        control_value_over_tolerance(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
