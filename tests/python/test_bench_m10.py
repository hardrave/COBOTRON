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

Task 2.2 adds Properties 4 and 5 and the stats/provenance/history/report-assembly
unit examples:

  * reduce_stats returns min/median/max as the order statistics of the computed
    runs, all not-measured when nothing is computable (R1.3, R1.4);
  * ids_match accepts a run only on exact ordered equality with the fixture ids,
    rejecting any reorder, truncation, extension, or alteration (R1.5, R1.6);
  * extract_history returns the M7a heading onward unchanged (R4.10);
  * stock_provenance_matches requires host, threads, and a commit (R3.2-R3.4);
  * build_m10_report appends the preserved history verbatim (R4.10).

Property 9 covers the external-timing decode helper:

  * decode_tps_from_stream equals (n-1)/(last-first) for a computable span, and
    is not-measured when fewer than two tokens were emitted or the span is
    non-positive (R1.4, R1.8).

Properties 1-5 and 9 are driven through `Run.property`; the fixed unit examples
through `Run.check`. On success the last line is `BENCH-M10 TESTS: all passed`
(exit 0); any failure names the case and exits non-zero.
"""

from __future__ import annotations

from dataclasses import dataclass
from decimal import Decimal
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.bench import ACCEPTANCE_ANSWER_IDS, ids_match
from tools.bench_m10 import (
    INDETERMINATE,
    NOT_MEASURED,
    PATCHED_BUILD,
    STOCK_BUILD,
    STOCK_ROUND_UPPER,
    TOOLCHAIN_LIB,
    M10Front,
    Stats,
    StockProvenance,
    VariantRow,
    build_m10_report,
    classify_build_variant,
    decode_tps_from_stream,
    extract_history,
    format_lower_bound_speedup,
    format_sig3,
    format_speedup,
    reduce_stats,
    speedup_unrounded,
    stock_provenance_matches,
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


def _order_median(values: list[float]) -> float:
    """The median of a non-empty list by the same rule as `tools.bench.median`.

    Computed independently of the implementation under test: the central value
    of an odd count, the average of the two central values of an even count.
    """
    ordered = sorted(values)
    count = len(ordered)
    middle = count // 2
    if count % 2 == 1:
        return ordered[middle]
    return (ordered[middle - 1] + ordered[middle]) / 2


# A per-run throughput list: each entry is a computed value or a not-measured
# run (`None`), so an all-`None` list exercises the not-computable path.
_RUN_VALUES = st.lists(st.one_of(st.none(), _THROUGHPUT), max_size=8)


# Feature: m10-docs-refresh, Property 4: Min/median/max are the order statistics of the computed runs  # noqa: E501
# **Validates: Requirements 1.3, 1.4**
def property_4_stats_are_order_statistics(run: Run) -> None:
    @PBT
    @given(_RUN_VALUES)
    def prop(values: list[float | None]) -> None:
        stats = reduce_stats(values)
        computed = [value for value in values if value is not None]
        if not computed:
            assert stats.minimum is None and stats.median is None and stats.maximum is None, (
                f"reduce_stats({values!r}) must be all-None when nothing is computable"
            )
            return
        assert stats.minimum == min(computed), (
            f"reduce_stats({values!r}).minimum = {stats.minimum!r}, expected {min(computed)!r}"
        )
        assert stats.maximum == max(computed), (
            f"reduce_stats({values!r}).maximum = {stats.maximum!r}, expected {max(computed)!r}"
        )
        expected_median = _order_median(computed)
        assert stats.median == expected_median, (
            f"reduce_stats({values!r}).median = {stats.median!r}, expected {expected_median!r}"
        )
        assert stats.minimum <= stats.median <= stats.maximum, (
            f"reduce_stats({values!r}) violates minimum <= median <= maximum: {stats!r}"
        )

    run.property(prop, "Property 4: min/median/max are the order statistics of the computed runs")


@st.composite
def id_mutations(draw: st.DrawFn) -> tuple[list[int], list[int], bool]:
    """An (observed, expected, should_accept) triple over the fixture answer ids.

    The expected sequence is always the committed Acceptance_Prompt answer ids.
    The observed sequence is the identity or one of the four rejectable
    mutations -- reorder, truncate, extend, alter -- so acceptance holds exactly
    when the mutation left the sequence unchanged.
    """
    expected = list(ACCEPTANCE_ANSWER_IDS)
    kind = draw(st.sampled_from(["identity", "reorder", "truncate", "extend", "alter"]))
    if kind == "identity":
        return list(expected), expected, True
    if kind == "reorder":
        i = draw(st.integers(min_value=0, max_value=len(expected) - 1))
        j = draw(st.integers(min_value=0, max_value=len(expected) - 1))
        observed = list(expected)
        observed[i], observed[j] = observed[j], observed[i]
        return observed, expected, observed == expected
    if kind == "truncate":
        # Drop at least the final id, so the sequence always shortens.
        keep = draw(st.integers(min_value=0, max_value=len(expected) - 1))
        return expected[:keep], expected, False
    if kind == "extend":
        extra = draw(st.integers(min_value=0, max_value=200000))
        return [*expected, extra], expected, False
    # alter: change one id to a different value, so the sequence always differs.
    i = draw(st.integers(min_value=0, max_value=len(expected) - 1))
    delta = draw(st.integers(min_value=1, max_value=1000))
    observed = list(expected)
    observed[i] = observed[i] + delta
    return observed, expected, False


# Feature: m10-docs-refresh, Property 5: Acceptance ids are confirmed by exact ordered equality
# **Validates: Requirements 1.5, 1.6**
def property_5_ids_confirmed_by_exact_equality(run: Run) -> None:
    @PBT
    @given(id_mutations())
    def prop(case: tuple[list[int], list[int], bool]) -> None:
        observed, expected, accept = case
        result = ids_match(observed, expected)
        # Acceptance is exactly ordered equality: any reorder, truncation,
        # extension, or alteration that changed the sequence is rejected.
        assert result == accept, (
            f"ids_match({observed!r}, {expected!r}) = {result}, expected {accept}"
        )
        assert result == (observed == expected), (
            f"ids_match must equal exact list equality for {observed!r} vs {expected!r}"
        )

    run.property(prop, "Property 5: acceptance ids are confirmed by exact ordered equality")


@st.composite
def stream_spans(draw: st.DrawFn) -> tuple[int, float, float]:
    """An (n_tokens, first_t, last_t) triple over the decode-span input space.

    `n_tokens` ranges over 0..50, so the `n < 2` not-computed path is drawn as
    well as the computable one; the span `last_t - first_t` ranges over negative,
    zero, and positive values, so the `last <= first` not-computed path is drawn
    alongside the positive-span computable path.
    """
    n = draw(st.integers(min_value=0, max_value=50))
    first = draw(st.floats(min_value=0.0, max_value=1e6, allow_nan=False, allow_infinity=False))
    span = draw(st.floats(min_value=-10.0, max_value=1e4, allow_nan=False, allow_infinity=False))
    return n, first, first + span


# Feature: m10-docs-refresh, Property 9: Decode throughput from a stream span uses (n-1)/(last-first)  # noqa: E501
# **Validates: Requirements 1.4, 1.8**
def property_9_decode_tps_from_stream(run: Run) -> None:
    @PBT
    @given(stream_spans())
    def prop(case: tuple[int, float, float]) -> None:
        n, first, last = case
        result = decode_tps_from_stream(n, first, last)
        if n >= 2 and last > first:
            expected = (n - 1) / (last - first)
            assert result == expected, (
                f"decode_tps_from_stream({n}, {first!r}, {last!r}) = {result!r}, "
                f"expected {expected!r}"
            )
        else:
            # Fewer than two tokens, or a non-positive span, is not computable.
            assert result is None, (
                f"decode_tps_from_stream({n}, {first!r}, {last!r}) = {result!r}, expected None"
            )

    run.property(prop, "Property 9: decode throughput from a stream span uses (n-1)/(last-first)")


# Feature: m10-docs-refresh, Property 10: Long-prompt decode speedup is a lower bound against 0.015  # noqa: E501
# **Validates: Requirements 9.4, 9.5**
def property_10_long_prompt_lower_bound(run: Run) -> None:
    @PBT
    @given(_THROUGHPUT)
    def prop(patched_median: float) -> None:
        # For any positive patched median, the lower-bound speedup divides it by
        # the upper end of the 0.01 two-decimal rounding interval (0.015) and
        # formats the quotient to three significant figures, so it never
        # overstates the real speedup.
        result = format_lower_bound_speedup(patched_median)
        expected = "at least " + format_sig3(patched_median / STOCK_ROUND_UPPER) + "x"
        assert result == expected, (
            f"format_lower_bound_speedup({patched_median!r}) = {result!r}, expected {expected!r}"
        )

    run.property(prop, "Property 10: long-prompt decode speedup is a lower bound against 0.015")


def examples(run: Run) -> None:
    """Fixed unit examples for the pure helpers."""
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

    # extract_history returns the M7a heading onward, unchanged character-for-character.
    history_body = (
        "# COBOTRON benchmark report (M7a)\n\n"
        "## Environment\n\n- CPU: example\n\n"
        "# COBOTRON benchmark report (M7b native-float speedup)\n\nmore history\n"
    )
    synthetic_doc = (
        "# COBOTRON benchmark report (M10 re-measurement)\n\n"
        "## Results\n\nfront matter that must be dropped\n\n" + history_body
    )
    run.check(
        extract_history(synthetic_doc) == history_body,
        "extract_history must return the M7a heading onward unchanged",
    )
    run.check(
        extract_history("no history heading here") == "",
        "extract_history must return the empty string when no dated history is present",
    )

    # stock_provenance_matches: true only when host, threads, and a commit all match.
    host = "13th Gen Intel(R) Core(TM) i5-1335U"
    settings_pair = {8, 1}
    complete = StockProvenance(host=host, thread_settings={8, 1}, commit="abc1234")
    run.check(
        stock_provenance_matches(complete, host, settings_pair) is True,
        "a fully matching provenance (host, threads, commit) must match",
    )
    run.check(
        stock_provenance_matches(
            StockProvenance(host=host, thread_settings={8, 1}, commit=None),
            host,
            settings_pair,
        )
        is False,
        "a provenance with no recorded commit must not match",
    )
    run.check(
        stock_provenance_matches(None, host, settings_pair) is False,
        "an absent provenance must not match",
    )
    run.check(
        stock_provenance_matches(
            StockProvenance(host="other cpu", thread_settings={8, 1}, commit="abc1234"),
            host,
            settings_pair,
        )
        is False,
        "a provenance taken on a different host must not match",
    )
    run.check(
        stock_provenance_matches(
            StockProvenance(host=host, thread_settings={1}, commit="abc1234"),
            host,
            settings_pair,
        )
        is False,
        "a provenance timed at a different set of thread settings must not match",
    )

    # decode_tps_from_stream turns one stream span into a tok/s number.
    run.check(
        decode_tps_from_stream(7, 10.0, 13.0) == 2.0,
        f"decode_tps_from_stream(7, 10.0, 13.0) should be 2.0, got "
        f"{decode_tps_from_stream(7, 10.0, 13.0)!r}",
    )
    run.check(
        decode_tps_from_stream(1, 10.0, 13.0) is None,
        "fewer than two tokens must make the decode throughput not-computed",
    )
    run.check(
        decode_tps_from_stream(7, 13.0, 13.0) is None,
        "a non-positive span must make the decode throughput not-computed",
    )

    # build_m10_report appends the preserved history verbatim after the new front,
    # and renders the Decode and Time-to-first-token columns (no prefill column).
    decode_stats = Stats(minimum=0.90, median=1.00, maximum=1.10)
    ttft_stats = Stats(minimum=30.0, median=33.0, maximum=36.0)
    front = M10Front(
        cpu_model="example cpu",
        rows=[
            VariantRow(
                variant=STOCK_BUILD,
                threads=1,
                decode=decode_stats,
                ttft=ttft_stats,
                date="2026-12-03",
                commit="abc1234",
                cobc_version="cobc (GnuCOBOL) 3.1.2.0",
            ),
            VariantRow(
                variant=PATCHED_BUILD,
                threads=1,
                decode=decode_stats,
                ttft=ttft_stats,
                date="2026-12-03",
                commit="abc1234",
                cobc_version="cobc (GnuCOBOL) 3.2-patched",
            ),
        ],
        headline_threads=1,
        decode_speedup=format_speedup(2.0, 1.0),
        build_commands={
            PATCHED_BUILD: "make build/cobotron",
            STOCK_BUILD: "make build/cobotron-stock",
        },
        bench_command="make bench-m10",
    )
    report = build_m10_report(front, history_body)
    run.check(
        report.endswith(history_body),
        "build_m10_report must append the preserved history verbatim at the end",
    )
    run.check(
        report.startswith("# COBOTRON benchmark report (M10 re-measurement)"),
        "build_m10_report must lead with the M10 title",
    )
    run.check(
        "OPENBLAS_NUM_THREADS=$(nproc)" in report,
        "build_m10_report must state the launcher's nproc thread setting",
    )
    run.check(
        "| Build | Threads | Decode (tok/s) | Time to first token (s) | Date | Commit |" in report,
        "build_m10_report must render the Decode and Time-to-first-token columns and no prefill",
    )
    run.check(
        "Prefill (tok/s)" not in report,
        "build_m10_report must not render a prefill tok/s column",
    )

    # format_lower_bound_speedup: "at least Nx" where N truncates the patched
    # median over 0.015; 3.10 / 0.015 = 206.6..., truncated to 207 (three sig
    # figs); None is the not-measured text.
    run.check(
        format_lower_bound_speedup(3.10) == "at least 206x",
        f"format_lower_bound_speedup(3.10) = {format_lower_bound_speedup(3.10)!r}, "
        "expected 'at least 206x'",
    )
    run.check(
        format_lower_bound_speedup(None) == NOT_MEASURED,
        "format_lower_bound_speedup(None) must be the not-measured text",
    )


def main() -> None:
    run = Run()
    examples(run)
    property_1_variant_classification(run)
    property_2_sig3_never_overstates(run)
    property_3_speedup_from_unrounded(run)
    property_4_stats_are_order_statistics(run)
    property_5_ids_confirmed_by_exact_equality(run)
    property_9_decode_tps_from_stream(run)
    property_10_long_prompt_lower_bound(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
