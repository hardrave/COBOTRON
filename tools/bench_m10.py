"""The M10 Benchmark_Harness (module `tools.bench_m10`).

M10 re-measures the built runtime on the Acceptance_Prompt and rewrites
`docs/benchmarks.md` with a stock row and a patched row at each measured thread
setting, a headline speedup, the environment and exact commands, and the M7a /
M7b reports kept verbatim as history. Rather than rewrite the proven M7a runner
(`tools.bench`, which `make bench` still uses), this sibling module *imports and
reuses* `tools.bench`'s pure helpers (parsing, throughput, id-compare, the
environment readers, the atomic writer) and adds only M10's new logic:
Build_Variant detection, min/median/max reduction, the stock-provenance
decision, the two-row Results_Table, and preservation of the dated history.

This file is built across three subtasks:

  * Task 2.1 (this task) adds the pure, side-effect-free core: the data models
    (`Stats`, `VariantRow`, `StockProvenance`, `M10Front`), the constants, and
    the Build_Variant classifier, three-significant-figure formatter, and the
    speedup helpers. It imports only `REPO_ROOT` from `tools.bench` -- the one
    reused symbol the core actually needs (for `TOOLCHAIN_LIB`).
  * Task 2.2 adds `reduce_stats` (reusing `tools.bench.median`),
    `stock_provenance_matches`, `extract_history`, and `build_m10_report`,
    importing the further `tools.bench` helpers those use.
  * Task 3.1 adds the slow I/O layer and the CLI (`resolve_libcob`,
    `measure_binary`, `main`, ...), importing `execute_run`, `run_args`,
    `run_env`, `trace_ids`, `ids_match`, `atomic_output`, and the acceptance
    constants.

Every helper here is deterministic over small inputs (paths, numbers), so the
property driver `tests/python/test_bench_m10.py` drives them directly.
"""

from __future__ import annotations

from dataclasses import dataclass
from decimal import ROUND_DOWN, Decimal
from pathlib import Path

from tools.bench import REPO_ROOT

# The patched toolchain's libcob directory. A Runtime_Binary whose resolved
# `libcob` lies under this directory was linked by the Patched_Compiler (the
# baked-in rpath points here); any other resolved path is the system libcob of
# the Stock_Build (R2.2, R2.3).
TOOLCHAIN_LIB = REPO_ROOT / "build" / "toolchain" / "lib"

# The single-thread baseline R4.1 requires alongside the headline nproc setting.
# The full set of measured thread settings is the deduplicated union
# {host nproc} u REQUIRED_THREAD_SETTINGS, read at run time; there is
# deliberately no hardcoded HEADLINE_THREADS -- the headline is the host nproc.
REQUIRED_THREAD_SETTINGS = (1,)

# At least three timed repetitions of the patched build (R1.3).
DEFAULT_REPS = 3

# How a not-measured throughput renders in a table cell or a speedup operand.
NOT_MEASURED = "not measured"

# The three Build_Variant classifications (R2.1). These exact strings are the
# labels the Results_Table carries in its Build column.
PATCHED_BUILD = "patched"
STOCK_BUILD = "stock"
INDETERMINATE = "indeterminate"


@dataclass(frozen=True)
class Stats:
    """The minimum, median, and maximum of one phase's computed throughputs.

    Each is a float in tokens/s, or `None` when nothing was computable (every
    repetition not-measured). `reduce_stats` (task 2.2) builds these from the
    per-run values; the report renders each through `format_sig3`.
    """

    minimum: float | None
    median: float | None
    maximum: float | None


@dataclass(frozen=True)
class VariantRow:
    """One Results_Table row: a Build_Variant at one thread setting (R4.1-R4.3)."""

    variant: str  # PATCHED_BUILD | STOCK_BUILD
    threads: int  # host nproc or 1
    prefill: Stats  # tok/s
    decode: Stats  # tok/s
    date: str  # ISO date the row was measured
    commit: str  # clean git short hash (never -dirty)
    cobc_version: str  # per-variant GnuCOBOL version


@dataclass(frozen=True)
class StockProvenance:
    """The host/threads/commit a preserved Stock_Row was taken under (R3.1-R3.4).

    Any field absent (`host`/`commit` `None`, or an empty `thread_settings`)
    marks the provenance incomplete, so the preserved numbers are not reused and
    a fresh Stock_Build is measured instead.
    """

    host: str | None
    thread_settings: set[int]
    commit: str | None


@dataclass(frozen=True)
class M10Front:
    """Everything the M10 report prepends ahead of the preserved history (R4)."""

    cpu_model: str
    rows: list[VariantRow]  # stock and patched at each of {host nproc, 1} (deduped)
    headline_threads: int  # the measured host nproc
    prefill_speedup: str  # format_speedup at the headline setting
    decode_speedup: str
    build_commands: dict[str, str]  # how each Build_Variant was produced
    bench_command: str  # how the rows were measured


def classify_build_variant(libcob_path: str | None, duplicates: bool, toolchain_lib: Path) -> str:
    """Classify a Runtime_Binary by the resolved `libcob` it links (R2.1-R2.3, R2.5).

    `INDETERMINATE` when no single `libcob` resolved (`libcob_path is None`) or
    more than one distinct `libcob` resolved (`duplicates`), so no measurement is
    recorded for it (R2.5). Otherwise `PATCHED_BUILD` when the resolved path lies
    under `toolchain_lib` (the baked-in rpath of the Patched_Compiler points
    there), and `STOCK_BUILD` for the system libcob anywhere else.
    """
    if libcob_path is None or duplicates:
        return INDETERMINATE
    candidate = Path(libcob_path)
    try:
        candidate.relative_to(toolchain_lib)
    except ValueError:
        return STOCK_BUILD
    return PATCHED_BUILD


def format_sig3(value: float | None) -> str:
    """Three significant figures by truncation toward zero (R4.1, R7.2).

    `None` renders as the `not measured` text. For a finite number the result
    carries exactly three significant figures, truncated (never rounded) toward
    zero, so the displayed figure can never overstate the measured value. The
    decimal is formed from the float's shortest round-tripping representation,
    so binary noise never leaks a spurious fourth figure.
    """
    if value is None:
        return NOT_MEASURED
    if value == 0:
        return "0.00"
    negative = value < 0
    magnitude = Decimal(repr(abs(value)))
    # `adjusted()` is the base-ten exponent of the most significant digit; the
    # third significant figure sits `decimals` places after the decimal point.
    decimals = 2 - magnitude.adjusted()
    quantum = Decimal(1).scaleb(-decimals)
    truncated = magnitude.quantize(quantum, rounding=ROUND_DOWN)
    if negative:
        truncated = -truncated
    if decimals > 0:
        return f"{truncated:.{decimals}f}"
    return f"{truncated:.0f}"


def speedup_unrounded(patched: float | None, stock: float | None) -> float | None:
    """The raw Speedup quotient `patched / stock`, or `None` (R4.5, R4.6, R7.2).

    Computed from the unrounded throughputs, so the reported speedup is the
    quotient of the real measurements, not of their three-significant-figure
    displayed forms. `None` when either operand is missing or zero, so a speedup
    is only formed from two real positive throughputs.
    """
    if patched is None or stock is None:
        return None
    if patched == 0 or stock == 0:
        return None
    return patched / stock


def format_speedup(patched: float | None, stock: float | None) -> str:
    """The explicit-division Speedup string for the Benchmarks_Doc (R4.5, R4.6).

    Renders `"<patched 3sf> tok/s / <stock 3sf> tok/s = <quotient 3sf>x"`, where
    the quotient is `format_sig3(speedup_unrounded(patched, stock))` -- computed
    from the unrounded operands, not from their displayed three-figure forms, so
    the shown division reads from measured numerator and denominator to a
    quotient derived from the raw values.
    """
    quotient = speedup_unrounded(patched, stock)
    return f"{format_sig3(patched)} tok/s / {format_sig3(stock)} tok/s = {format_sig3(quotient)}x"
