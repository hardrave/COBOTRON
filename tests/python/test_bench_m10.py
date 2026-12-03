"""Fast logic test for the M10 Benchmark_Harness pure core (task 2.1).

Exercises the side-effect-free helpers in `tools.bench_m10` -- no model run, no
subprocess, well under a second:

  * classify_build_variant maps a resolved `libcob` path (plus the duplicate
    flag) to PATCHED_BUILD / STOCK_BUILD / INDETERMINATE (R2.1, R2.2, R2.3,
    R2.5);
  * format_sig3 shows three significant figures by truncation toward zero, so
    it never overstates the measured value (R4.1, R7.2);
  * speedup_unrounded divides the raw patched throughput by the raw stock
    throughput and is None on a missing or zero operand (R4.5, R4.6, R7.2);
  * format_speedup renders the explicit division, its quotient computed from the
    unrounded operands rather than from their displayed forms (R4.5, R4.6).

Tasks 2.2 and 2.3 add Properties 4 and 5 (stats reduction and id confirmation)
to this driver. Properties 1, 2, and 3 are driven through `Run.property`; the
fixed unit examples through `Run.check`. On success the last line is
`BENCH-M10 TESTS: all passed` (exit 0); any failure names the case and exits
non-zero.
"""

from __future__ import annotations

from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.bench_m10 import (
    INDETERMINATE,
    NOT_MEASURED,
    PATCHED_BUILD,
    STOCK_BUILD,
    TOOLCHAIN_LIB,
    classify_build_variant,
    format_sig3,
    format_speedup,
    speedup_unrounded,
)

# A path component from a small alphabet, so a generated directory or leaf name
# never carries a `.` or `/` that could perturb path resolution.
_WORD = st.text(alphabet="abcdefghij", min_size=1, max_size=5)

# Throughput values a benchmark actually records: strictly positive and below
# 1000 tok/s, the range in which a three-significant-figure string is
# unambiguous (a value in [100, 1000) formats to a clean 3-digit integer, with
# no trailing-zero ambiguity).
_THROUGHPUT = st.floats(min_value=1e-4, max_value=999.0, allow_nan=False, allow_infinity=False)


def significant_digits(text: str) -> int:
    """Count the significant digits in a formatted number string.

    Drops the sign and decimal point, then the leading zeros; the remaining
    digits (including significant trailing zeros like the `00` of `0.00100`) are
    the significant figures. Valid for the formatted strings `format_sig3`
    produces over the tested throughput range, none of which carry an ambiguous
    integer trailing zero.
    """
    return len(text.lstrip("-").replace(".", "").lstrip("0"))


@dataclass(frozen=True)
class VariantCase:
    """A classifier input: a resolved libcob path (or absent) and the flags."""

    libcob: str | None
    duplicates: bool
    under: bool  # whether a present path lies under toolchain_lib
    toolchain_lib: Path


@st.composite
def variant_cases(draw: st.DrawFn) -> VariantCase:
    root = Path("/" + "/".join(draw(st.lists(_WORD, min_size=1, max_size=3))))
    toolchain_lib = root / "build" / "toolchain" / "lib"
    absent = draw(st.booleans())
    duplicates = draw(st.booleans())
    under = draw(st.booleans())
    if absent:
        libcob: str | None = None
    elif under:
        extra = draw(st.lists(_WORD, max_size=2))
        libcob = str(toolchain_lib.joinpath(*extra, "libcob.so.4"))
    else:
        # A system libcob, outside the toolchain lib. `/usr` never lies under a
        # `.../build/toolchain/lib` directory, whatever the drawn root.
        libcob = "/usr/lib/" + draw(_WORD) + "/libcob.so.4"
    return VariantCase(
        libcob=libcob, duplicates=duplicates, under=under, toolchain_lib=toolchain_lib
    )


# Feature: m10-docs-refresh, Property 1: Build-variant classification follows the libcob path
# **Validates: Requirements 2.1, 2.2, 2.3, 2.5**
def property_1_variant_classification(run: Run) -> None:
    @PBT
    @given(variant_cases())
    def prop(case: VariantCase) -> None:
        result = classify_build_variant(case.libcob, case.duplicates, case.toolchain_lib)
        if case.libcob is None or case.duplicates:
            expected = INDETERMINATE
        elif case.under:
            expected = PATCHED_BUILD
        else:
            expected = STOCK_BUILD
        assert result == expected, (
            f"classify_build_variant({case.libcob!r}, duplicates={case.duplicates}) "
            f"= {result!r}, expected {expected!r}"
        )

    run.property(prop, "Property 1: variant classification follows the libcob path")


# Feature: m10-docs-refresh, Property 2: Three-significant-figure display never overstates
# **Validates: Requirements 4.1, 7.2**
def property_2_sig3_never_overstates(run: Run) -> None:
    @PBT
    @given(_THROUGHPUT)
    def prop(value: float) -> None:
        text = format_sig3(value)
        shown = Decimal(text)
        exact = Decimal(repr(value))
        # Truncation toward zero never increases magnitude (R4.1, R7.2).
        assert shown <= exact, f"format_sig3({value!r}) = {text} overstates {value!r}"
        # Three significant figures are carried: the dropped tail is less than one
        # unit in the third significant place, so no figure was truncated early.
        unit = Decimal(10) ** (exact.adjusted() - 2)
        assert exact - shown < unit, (
            f"format_sig3({value!r}) = {text} dropped more than the third figure"
        )
        assert significant_digits(text) == 3, (
            f"format_sig3({value!r}) = {text} does not carry three significant figures"
        )

    run.property(prop, "Property 2: three-significant-figure display never overstates")


@dataclass(frozen=True)
class SpeedupCase:
    patched: float
    stock: float


@st.composite
def speedup_cases(draw: st.DrawFn) -> SpeedupCase:
    return SpeedupCase(patched=draw(_THROUGHPUT), stock=draw(_THROUGHPUT))


# Feature: m10-docs-refresh, Property 3: Speedup is computed from the unrounded throughputs
# **Validates: Requirements 4.5, 4.6, 7.2**
def property_3_speedup_from_unrounded(run: Run) -> None:
    @PBT
    @given(speedup_cases())
    def prop(case: SpeedupCase) -> None:
        patched, stock = case.patched, case.stock
        raw = speedup_unrounded(patched, stock)
        # The quotient is the raw division of the measured throughputs.
        assert raw == patched / stock, (
            f"speedup_unrounded({patched!r}, {stock!r}) = {raw!r}, expected {patched / stock!r}"
        )
        # The reported string divides the two displayed throughputs but shows a
        # quotient derived from the unrounded values, not from the displayed ones.
        reported = format_speedup(patched, stock)
        assert reported == (
            f"{format_sig3(patched)} tok/s / {format_sig3(stock)} tok/s = {format_sig3(raw)}x"
        ), f"format_speedup({patched!r}, {stock!r}) = {reported!r}"
        # A missing or zero operand is reported as not-computed.
        assert speedup_unrounded(None, stock) is None
        assert speedup_unrounded(patched, None) is None
        assert speedup_unrounded(0.0, stock) is None
        assert speedup_unrounded(patched, 0.0) is None

    run.property(prop, "Property 3: speedup is computed from the unrounded throughputs")


def examples(run: Run) -> None:
    """Fixed unit examples for the four pure helpers."""
    # A libcob under the toolchain lib is the Patched_Build; the system one is
    # the Stock_Build; an absent path or a duplicate is Indeterminate.
    patched_libcob = str(TOOLCHAIN_LIB / "libcob.so.4")
    run.check(
        classify_build_variant(patched_libcob, False, TOOLCHAIN_LIB) == PATCHED_BUILD,
        f"a libcob under {TOOLCHAIN_LIB} must classify as PATCHED_BUILD",
    )
    run.check(
        classify_build_variant("/usr/lib/x86_64-linux-gnu/libcob.so.4", False, TOOLCHAIN_LIB)
        == STOCK_BUILD,
        "the system libcob must classify as STOCK_BUILD",
    )
    run.check(
        classify_build_variant(None, False, TOOLCHAIN_LIB) == INDETERMINATE,
        "an absent libcob must classify as INDETERMINATE",
    )
    run.check(
        classify_build_variant(patched_libcob, True, TOOLCHAIN_LIB) == INDETERMINATE,
        "a duplicate libcob must classify as INDETERMINATE even when one path is patched",
    )

    # format_sig3 truncates toward zero to three significant figures.
    run.check(
        format_sig3(0.036045) == "0.0360",
        f"format_sig3(0.036045) should be '0.0360', got {format_sig3(0.036045)!r}",
    )
    run.check(
        format_sig3(None) == NOT_MEASURED,
        f"format_sig3(None) should be the not-measured text, got {format_sig3(None)!r}",
    )

    # The explicit-division speedup string, with the quotient from the unrounded
    # operands: 9.999 / 1.001 = 9.989..., truncated to 9.98 -- NOT the 9.99 a
    # reader would get from dividing the displayed 9.99 by 1.00.
    reported = format_speedup(9.999, 1.001)
    run.check(
        reported == "9.99 tok/s / 1.00 tok/s = 9.98x",
        f"format_speedup(9.999, 1.001) = {reported!r}",
    )
    displayed_ratio = format_sig3(float(format_sig3(9.999)) / float(format_sig3(1.001)))
    run.check(
        displayed_ratio == "9.99" and "9.98x" in reported,
        "the speedup must come from the unrounded operands (9.98x), not the displayed ones (9.99)",
    )

    # A missing or zero operand yields a not-computed quotient.
    run.check(
        speedup_unrounded(0.0360, 0.0) is None,
        "a zero denominator must make the speedup not-computed",
    )
    run.check(
        speedup_unrounded(None, 0.0360) is None,
        "a missing numerator must make the speedup not-computed",
    )


def main() -> None:
    run = Run()
    examples(run)
    property_1_variant_classification(run)
    property_2_sig3_never_overstates(run)
    property_3_speedup_from_unrounded(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
