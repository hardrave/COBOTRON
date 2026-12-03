"""The M10 Benchmark_Harness (module `tools.bench_m10`).

M10 re-measures the built runtime on the Acceptance_Prompt and rewrites
`docs/benchmarks.md` with a stock row and a patched row at each measured thread
setting, a headline decode speedup, the environment and exact commands, and the
M7a / M7b reports kept verbatim as history.

**External stream timing (M8c removed the runtime's internal timers).** The M7a
harness `tools.bench` read four `cobotron:`-prefixed stderr timing lines the
runtime wrote on a normal finish. Milestone M8c (spec `m8-ui-refinements`)
deleted that stderr block from the frozen runtime -- per `docs/cli.md` the only
stderr output now is the bare emitted ids under `--trace-ids` -- and re-adding
runtime timers is forbidden (`cobol/` is frozen). So M10 measures from *outside*
the process: it spawns the binary with `--no-tui --trace-ids`, reads the
streamed answer off the stdout pipe token by token with a monotonic wall clock,
and takes the emitted ids off stderr. Two numbers come out of each run:

  * the Time_To_First_Token = first-chunk-arrival - spawn (seconds, and it
    deliberately includes model load and prefill, so it is a latency, not a
    throughput); and
  * the decode throughput = (emitted tokens - 1) / (last chunk - first chunk)
    tok/s, the decode cadence of this one run's streamed span.

There is deliberately no prefill tok/s number. The headline speedup is decode
only, because a ratio that folded the Time_To_First_Token's model-load time in
would not be meaningful.

This sibling module *imports and reuses* the parts of `tools.bench` unaffected by
the M8c removal -- `trace_ids` (the bare-id reader), `ids_match`, `median`, the
acceptance constants, the environment readers, `REPO_ROOT`, and `atomic_output`
-- and adds only M10's new logic: Build_Variant detection, external stream
timing, min/median/max reduction, the stock-provenance decision, the two-row
Results_Table, and preservation of the dated history.

Every pure helper here is deterministic over small inputs (paths, numbers), so
the property driver `tests/python/test_bench_m10.py` drives them directly; the
subprocess I/O (the model run, `ldd`, `git`) is covered by the `make bench-m10`
checkpoint run.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from datetime import date
from decimal import ROUND_DOWN, Decimal
from pathlib import Path

from tools.bench import (
    ACCEPTANCE_ANSWER_IDS,
    ACCEPTANCE_PROMPT,
    LONG_PROMPT,
    REPO_ROOT,
    atomic_output,
    ids_match,
    median,
    read_cobc_version,
    read_cpu_model,
    trace_ids,
)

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

# How a not-measured value renders in a table cell or a speedup operand.
NOT_MEASURED = "not measured"

# The three Build_Variant classifications (R2.1). These exact strings are the
# labels the Results_Table carries in its Build column.
PATCHED_BUILD = "patched"
STOCK_BUILD = "stock"
INDETERMINATE = "indeterminate"


@dataclass(frozen=True)
class Stats:
    """The minimum, median, and maximum of one column's computed per-run values.

    For the decode column each is a float in tokens/s; for the
    Time_To_First_Token column each is a float in seconds. `None` when nothing
    was computable (every repetition not-measured). `reduce_stats` builds these
    from the per-run values; the report renders each through `format_sig3`.
    """

    minimum: float | None
    median: float | None
    maximum: float | None


@dataclass(frozen=True)
class VariantRow:
    """One Results_Table row: a Build_Variant at one thread setting (R4.1-R4.3)."""

    variant: str  # PATCHED_BUILD | STOCK_BUILD
    threads: int  # host nproc or 1
    decode: Stats  # tok/s
    ttft: Stats  # seconds (Time_To_First_Token; includes model load)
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
    decode_speedup: str  # format_speedup (decode only) at the headline setting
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


def decode_tps_from_stream(n_tokens: int, first_t: float, last_t: float) -> float | None:
    """The per-run decode throughput from one external stream span (R1.4, R1.8).

    `(n_tokens - 1) / (last_t - first_t)` -- the decode cadence over the span
    from the first streamed chunk to the last -- when at least two tokens were
    emitted and the last chunk arrived strictly after the first. `None` (the
    not-measured value) when `n_tokens < 2` or `last_t <= first_t`, so a span
    that cannot carry a cadence is reported not-measured rather than dividing by
    zero or a non-positive span. Pure over its three numbers.
    """
    if n_tokens >= 2 and last_t > first_t:
        return (n_tokens - 1) / (last_t - first_t)
    return None


def format_sig3(value: float | None) -> str:
    """Three significant figures by truncation toward zero (R4.1, R7.2).

    `None` renders as the `not measured` text. For a finite number the result
    carries exactly three significant figures, truncated (never rounded) toward
    zero, so the displayed figure can never overstate the measured value. The
    decimal is formed from the float's shortest round-tripping representation,
    so binary noise never leaks a spurious fourth figure. Used for both the
    decode tok/s cells and the seconds Time_To_First_Token cells.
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
    quotient derived from the raw values. Used for the decode speedup only.
    """
    quotient = speedup_unrounded(patched, stock)
    return f"{format_sig3(patched)} tok/s / {format_sig3(stock)} tok/s = {format_sig3(quotient)}x"


# --- Stats reduction, stock provenance, history, report assembly -------------
#
# These pure helpers complete the side-effect-free core. `reduce_stats` reduces
# one column's per-run values to min/median/max (R1.3, R1.4);
# `stock_provenance_matches` decides whether a preserved Stock_Row may be reused
# as-is or must be re-measured (R3.2-R3.4); `extract_history` slices the dated
# history out of the current `docs/benchmarks.md` so it survives verbatim
# (R4.10); and `build_m10_report` assembles the new report front and appends
# that history unchanged (R4.1-R4.10). None of them performs I/O.

# The dated history begins at the M7a report heading. `extract_history` slices
# the current `docs/benchmarks.md` from this heading onward, so the M7a and M7b
# reports are re-appended character-for-character and a re-run of the harness
# drops only its own previously written M10 front (R4.10).
M7A_HISTORY_HEADING = "# COBOTRON benchmark report (M7a)"

# The M10 report's own title, prepended ahead of the preserved history.
M10_REPORT_TITLE = "# COBOTRON benchmark report (M10 re-measurement)"

# The Acceptance_Prompt workload size, stated in the environment block so a
# reader knows what was timed: 42 prompt tokens in, 7 emitted tokens out.
ACCEPTANCE_PROMPT_TOKENS = 42
ACCEPTANCE_EMITTED_TOKENS = 7


def reduce_stats(values: list[float | None]) -> Stats:
    """Reduce one column's per-run values to min/median/max (R1.3, R1.4).

    The computed (non-`None`) values give the minimum, the median (delegated to
    `tools.bench.median`, which excludes not-computed runs and averages the two
    central values of an even count), and the maximum, so the reported figures
    are exactly the order statistics of the runs that produced a number. When no
    value is computable -- every repetition not-measured -- all three are `None`,
    so an all-missing column reports not-measured rather than raising.
    """
    computed = [value for value in values if value is not None]
    if not computed:
        return Stats(minimum=None, median=None, maximum=None)
    return Stats(minimum=min(computed), median=median(values), maximum=max(computed))


def stock_provenance_matches(
    preserved: StockProvenance | None, host: str, thread_settings: set[int]
) -> bool:
    """Whether a preserved Stock_Row may be reused unchanged (R3.2, R3.3, R3.4).

    True only when `preserved` records a host equal to `host`, a thread-setting
    set equal to `thread_settings`, AND a git commit (the Results_Table requires
    a per-row commit, R4.3). Any of those absent -- `preserved` is `None`, the
    commit is missing, the host differs, or the thread settings differ -- means
    the provenance does not match, so a fresh Stock_Build is measured instead.
    """
    if preserved is None:
        return False
    if preserved.commit is None:
        return False
    if preserved.host != host:
        return False
    return preserved.thread_settings == set(thread_settings)


def extract_history(existing_doc: str) -> str:
    """Return `docs/benchmarks.md` from the first dated history heading onward (R4.10).

    The dated history begins at the M7a heading `# COBOTRON benchmark report
    (M7a)`; this returns the substring from that heading to the end of the
    document, unchanged character-for-character, so the M7a and M7b reports can
    be re-appended verbatim. Returns the empty string when the heading is absent
    (there is no dated history to preserve).
    """
    index = existing_doc.find(M7A_HISTORY_HEADING)
    if index == -1:
        return ""
    return existing_doc[index:]


def _variant_versions(rows: list[VariantRow]) -> dict[str, str]:
    """The GnuCOBOL version recorded per Build_Variant, in first-seen order."""
    versions: dict[str, str] = {}
    for row in rows:
        versions.setdefault(row.variant, row.cobc_version)
    return versions


def _stat_cell(stats: Stats) -> str:
    """One Results_Table cell: median with its min/max range (R1.4, R4.1).

    Every number is rendered through `format_sig3` (three significant figures,
    never rounded up), so the cell surfaces the median together with the minimum
    and maximum of the timed runs the harness reduced. Used for both the decode
    (tok/s) column and the Time_To_First_Token (seconds) column.
    """
    return (
        f"{format_sig3(stats.median)} "
        f"(min {format_sig3(stats.minimum)}, max {format_sig3(stats.maximum)})"
    )


def build_m10_report(front: M10Front, history: str) -> str:
    """Assemble the M10 report front and append the preserved history (R4.1-R4.10).

    Pure: returns the Markdown string and performs no I/O. The front carries, in
    order, the title; an environment block naming the CPU, each Build_Variant's
    GnuCOBOL version, the exact OPENBLAS_NUM_THREADS values measured, the 42
    prompt / 7 emitted token counts, the external-measurement method note (wall
    clock over the streamed tokens; the Time_To_First_Token includes model load;
    the M7a numbers used the runtime's internal timers removed in M8c and so are
    not directly comparable), and the KV-growth note; the Results_Table rendered
    from `front.rows` with the Decode (tok/s) and Time to first token (s) columns
    (every cell via `format_sig3`); the decode-only headline Speedup line at the
    nproc setting, with the line stating the launcher runs the model with
    `OPENBLAS_NUM_THREADS=$(nproc)`; the same-host/prompt/threads note; and the
    exact build and measurement commands. `history` is then appended verbatim
    (R4.10).
    """
    thread_values = sorted({row.threads for row in front.rows})
    versions = _variant_versions(front.rows)

    env_lines = [
        "## Environment",
        "",
        f"- CPU: {front.cpu_model}",
    ]
    for variant in (PATCHED_BUILD, STOCK_BUILD):
        if variant in versions:
            env_lines.append(f"- GnuCOBOL ({variant} build): {versions[variant]}")
    env_lines.extend(
        [
            "- OPENBLAS_NUM_THREADS values measured: "
            + ", ".join(str(value) for value in thread_values),
            f"- Workload: the Acceptance_Prompt, {ACCEPTANCE_PROMPT_TOKENS} prompt tokens in "
            f"and {ACCEPTANCE_EMITTED_TOKENS} emitted tokens out.",
            "- Measurement: timed externally with a wall clock over the streamed token output on "
            "the standard-output pipe (the runtime's own `cobotron:` timing lines were removed in "
            "M8c). Decode throughput is `(emitted tokens - 1)` divided by the span from the first "
            "to the last streamed chunk; the time to first token is the wall-clock seconds from "
            "spawning the binary to the first streamed chunk, so it includes model load and "
            "prefill and is a latency, not a throughput.",
            "- The M7a / M7b numbers in the history below came from the runtime's own internal "
            "timers (removed in M8c), so they are not directly comparable to the externally "
            "measured rows above.",
            "- Decode throughput on a longer answer is lower than on this short one, because the "
            "KV context grows with each emitted token, so the per-token work increases as the "
            "answer lengthens.",
        ]
    )

    table_lines = [
        "## Results",
        "",
        "| Build | Threads | Decode (tok/s) | Time to first token (s) | Date | Commit |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for row in front.rows:
        table_lines.append(
            f"| {row.variant} | {row.threads} "
            f"| {_stat_cell(row.decode)} "
            f"| {_stat_cell(row.ttft)} "
            f"| {row.date} | {row.commit} |"
        )

    speedup_lines = [
        "## Headline speedup",
        "",
        "The launcher `scripts/cobotron-tui.sh` runs the model with "
        "`OPENBLAS_NUM_THREADS=$(nproc)`, so the headline speedup is reported at the "
        f"{front.headline_threads}-thread setting (R4.4).",
        "",
        f"- Decode: {front.decode_speedup}",
        "",
        "No time-to-first-token speedup is reported: the time to first token includes model "
        "load, so a ratio that folds load time in would not be meaningful.",
        "",
        "The stock and patched rows were measured on the same host, with the same "
        "Acceptance_Prompt, at the same thread settings.",
    ]

    command_lines = ["## Commands", "", "Builds:", ""]
    for variant in (PATCHED_BUILD, STOCK_BUILD):
        if variant in front.build_commands:
            command_lines.append(f"- {variant}: `{front.build_commands[variant]}`")
    command_lines.extend(["", f"Measurement: `{front.bench_command}`"])

    blocks = [
        M10_REPORT_TITLE,
        "\n".join(env_lines),
        "\n".join(table_lines),
        "\n".join(speedup_lines),
        "\n".join(command_lines),
    ]
    front_text = "\n\n".join(block.rstrip() for block in blocks) + "\n"
    if history:
        return front_text + "\n" + history
    return front_text


# --- The Long_Prompt second scenario (additive, idempotent) ------------------
#
# M10's second benchmark scenario stresses a longer context (the fixed
# `tools.bench.LONG_PROMPT`, 161 chat-templated prompt tokens in) while bounding
# the decode to 8 emitted tokens (the M7a Decode_Budget). Only the Patched_Build
# is measured fresh here (bounded to 8 tokens, so a few minutes); the stock
# long-prompt figure is *quoted* from the M7a history, because a single stock
# long-prompt run takes hours. The quoted stock decode is shown to two decimal
# places in M7a (0.01 tok/s), so its true value lies below the upper end of that
# rounding interval (0.015 tok/s); the reported decode speedup is therefore a
# lower bound (`patched median / 0.015`).

# The heading of the Long_Prompt section in `docs/benchmarks.md`. The section is
# inserted after the short-prompt "## Commands" block and before the M7a history
# heading, and is replaced in place on a re-run (idempotent, R-new).
LONG_PROMPT_SECTION_HEADING = "## Long prompt (second scenario)"

# The Long_Prompt workload: 161 chat-templated prompt tokens in, decode bounded
# to 8 emitted tokens out (the M7a Decode_Budget), measured at 8 threads to match
# the quoted M7a stock row.
LONG_PROMPT_TOKENS = 161
LONG_PROMPT_MAX_TOKENS = 8
LONG_PROMPT_THREADS = 8

# The M7a stock long-prompt decode quote. M7a shows 0.01 tok/s at 8 threads
# (two decimals), so the true value is below STOCK_ROUND_UPPER; the lower-bound
# speedup divides the patched median by that upper end, never overstating it.
M7A_LONG_STOCK_DISPLAY = 0.01
STOCK_ROUND_UPPER = 0.015
M7A_LONG_STOCK_THREADS = 8

# The git commit (short hash) and date in which the M7a benchmark numbers were
# committed, quoted as the provenance of the stock long-prompt row.
M7A_LONG_STOCK_COMMIT = "0c50610"
M7A_LONG_STOCK_DATE = "2026-11-20"


def format_lower_bound_speedup(patched_median: float | None) -> str:
    """The Long_Prompt decode speedup stated as a lower bound (R-new).

    `"at least " + format_sig3(patched_median / STOCK_ROUND_UPPER) + "x"`, where
    `STOCK_ROUND_UPPER` (0.015) is the upper end of the 0.01 two-decimal rounding
    interval of the quoted M7a stock value. Dividing by that upper end never
    overstates the speedup, so the real speedup is at least the reported figure.
    `None` (no patched median) renders as the not-measured text.
    """
    if patched_median is None:
        return NOT_MEASURED
    return "at least " + format_sig3(patched_median / STOCK_ROUND_UPPER) + "x"


def build_long_prompt_section(decode: Stats, *, date: str, commit: str, threads: int) -> str:
    """Assemble the "## Long prompt (second scenario)" section (pure, R-new).

    Renders the heading, a one-line intro (161 prompt tokens in, 8 emitted tokens
    out, at `threads` threads), a two-row table with the freshly measured patched
    row (median with min/max via `format_sig3`, the stream method, the date and
    commit) and the stock row quoted from the M7a report (its commit and date, 8
    threads, 0.01 tok/s, measured with the runtime's own internal timers), the
    lower-bound decode speedup via `format_lower_bound_speedup`, the sentence
    explaining why it is a lower bound, and the sentence noting the two different
    timing methods and that the stock figure was not re-measured. Performs no
    I/O; the caller inserts the returned string idempotently into the document.
    """
    lower_bound = format_lower_bound_speedup(decode.median)
    lines = [
        LONG_PROMPT_SECTION_HEADING,
        "",
        f"This scenario stresses a longer context ({LONG_PROMPT_TOKENS} prompt tokens in, "
        f"{LONG_PROMPT_MAX_TOKENS} emitted tokens out) at {threads} threads.",
        "",
        "| Build | Threads | Decode (tok/s) | Method | Date | Commit |",
        "| --- | --- | --- | --- | --- | --- |",
        f"| patched | {threads} | {_stat_cell(decode)} | external stream (wall clock) "
        f"| {date} | {commit} |",
        f"| stock | {M7A_LONG_STOCK_THREADS} | {M7A_LONG_STOCK_DISPLAY:.2f} "
        f"| internal timers (M7a, not re-measured) "
        f"| {M7A_LONG_STOCK_DATE} | {M7A_LONG_STOCK_COMMIT} |",
        "",
        f"- Decode speedup (lower bound): {lower_bound}",
        "",
        f"The M7a stock decode figure is shown to two decimal places ({M7A_LONG_STOCK_DISPLAY:.2f} "
        f"tok/s), so its true value is below {STOCK_ROUND_UPPER} tok/s and the real speedup is "
        "larger than the patched median divided by that upper bound.",
        "",
        "The two sides used different timing methods: the patched row is wall-clock measured from "
        "outside over the streamed tokens today, while the stock row comes from the runtime's own "
        "internal timers recorded in M7a. The stock long-prompt figure was not re-measured here "
        "because a single stock long-prompt run takes hours.",
    ]
    return "\n".join(lines).rstrip() + "\n"


def insert_long_prompt_section(existing_doc: str, section: str) -> str:
    """Insert or replace the Long_Prompt section idempotently (pure, R-new).

    Splits `existing_doc` at the M7a history heading (the dated history is kept
    verbatim). Any previously inserted Long_Prompt section in the short-prompt
    front is dropped first, so a re-run replaces it in place rather than
    duplicating it; the short-prompt M10 report ahead of it is preserved
    byte-for-byte. The `section` is then placed after the short-prompt front and
    before the preserved history.
    """
    history = extract_history(existing_doc)
    if history:
        before = existing_doc[: existing_doc.find(M7A_HISTORY_HEADING)]
    else:
        before = existing_doc
    pos = before.find(LONG_PROMPT_SECTION_HEADING)
    if pos != -1:
        before = before[:pos]
    short_only = before.rstrip() + "\n"
    body = short_only + "\n" + section.rstrip() + "\n"
    if history:
        return body.rstrip() + "\n\n" + history
    return body


# --- The measurement I/O layer and the CLI -----------------------------------
#
# Everything below performs I/O (subprocess runs of `ldd`, `git`, and the model;
# reads and writes of `docs/benchmarks.md`), so it is covered by the
# `make bench-m10` checkpoint run rather than the property driver. The pure core
# above is reused unchanged: `classify_build_variant` labels each binary from the
# `libcob` `resolve_libcob` finds, `decode_tps_from_stream` turns each stream
# span into a tok/s number, `reduce_stats` folds each column's per-run values,
# `format_speedup` forms the headline line, `extract_history` preserves the dated
# M7a/M7b reports, and `build_m10_report` assembles the document.

# This harness's diagnostics and its one success line all carry this prefix, so
# `make bench-m10` output is self-identifying. The dirty-tree refusal and every
# measurement abort begin with it.
PREFIX = "bench-m10"

# Fail closed: any condition that would make a recorded number untrustworthy
# stops the run with this non-zero exit and leaves a prior report in place.
FAILURE_EXIT_CODE = 1

# How many bytes `os.read` asks for per streamed chunk. One flushed token is a
# few bytes, far under this, so a non-empty read is one token's worth of output.
STREAM_CHUNK_BYTES = 65536

# The runtime binaries and the report the harness reads and writes, anchored at
# the repository root (as `tools.bench` anchors its own paths).
DEFAULT_PATCHED = REPO_ROOT / "build" / "cobotron"
DEFAULT_STOCK = REPO_ROOT / "build" / "cobotron-stock"
BENCHMARKS_REPORT = REPO_ROOT / "docs" / "benchmarks.md"

# The patched toolchain cobc, used to read the Patched_Build's GnuCOBOL version
# (the binary under build/toolchain was produced by this compiler); the stock
# row's version comes from the system `cobc` via `read_cobc_version`.
TOOLCHAIN_COBC = REPO_ROOT / "build" / "toolchain" / "bin" / "cobc"

# The tracked directories whose uncommitted state would make the recorded commit
# fail to describe the measured binary and harness. `docs/`, `README.md`, and
# `.kiro/` are deliberately excluded, so the README rewrite and the spec may
# change in parallel with a run.
MEASURED_PATHS = ("cobol", "toolchain", "tools", "tests")

# The exact commands the report records as having produced each row (R4.9).
BUILD_COMMAND_PATCHED = "make build/cobotron"
BUILD_COMMAND_STOCK = "make build/cobotron-stock"
BENCH_COMMAND = "make bench-m10"

# A line of `ldd` output: a soname, `=>`, then the resolved path. The soname is
# matched loosely (libcob.so, libcob.so.4, ...) so any libcob version is caught.
_LDD_LIBCOB = re.compile(r"\blibcob\S*\s*=>\s*(\S+)")


class MeasurementError(Exception):
    """A Benchmark_Run failed, produced no ids, streamed too little, or produced
    the wrong ids.

    Carries the already-formatted diagnostic (naming the Build_Variant, thread
    setting, and repetition). `main` catches it, prints the message, and exits
    non-zero without overwriting a prior report (R1.6, R1.7).
    """


@dataclass(frozen=True)
class StreamRun:
    """One externally timed Benchmark_Run's outcome.

    `ttft` is the Time_To_First_Token in seconds (first streamed chunk minus the
    spawn moment; includes model load and prefill); `decode_tps` is the per-run
    decode throughput in tok/s (or `None` when the span could not carry one);
    `emitted` is the count of confirmed emitted ids; `ids` are those ids in
    order, so the caller can confirm them against the fixture.
    """

    ttft: float
    decode_tps: float | None
    emitted: int
    ids: list[int]


def resolve_libcob(binary: Path) -> tuple[str | None, bool]:
    """The resolved `libcob` path a Runtime_Binary links, and a duplicate flag (R2.5).

    Runs `ldd <binary>` and reads the `libcob ... => <path>` mapping. Returns
    `(resolved path, more-than-one-distinct-libcob)`. `(None, False)` when `ldd`
    is unavailable or fails, the binary is not dynamically linked, or no `libcob`
    mapping is present -- each feeding `INDETERMINATE` through
    `classify_build_variant`. `ldd` is a standard glibc tool invoked as a
    subprocess; this adds no COBOL foreign call.
    """
    try:
        proc = subprocess.run(
            ["ldd", str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            cwd=REPO_ROOT,
            check=False,
            text=True,
        )
    except OSError:
        return None, False
    if proc.returncode != 0:
        return None, False
    paths: list[str] = []
    for line in proc.stdout.splitlines():
        match = _LDD_LIBCOB.search(line)
        if match:
            paths.append(match.group(1))
    if not paths:
        return None, False
    distinct = set(paths)
    return paths[0], len(distinct) > 1


def git_commit() -> str:
    """The clean short commit hash of HEAD (`git rev-parse --short HEAD`, R4.3).

    `git rev-parse --short HEAD` never appends a `-dirty` marker (unlike
    `git describe --dirty`), so the recorded hash is always clean; the
    dirty-tree guard below is what keeps that hash honest. Returns `unknown`
    when git is unavailable, which the caller never records because a missing
    git would already have failed the clean check.
    """
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            cwd=REPO_ROOT,
            check=False,
            text=True,
        )
    except OSError:
        return "unknown"
    out = proc.stdout.strip()
    return out if proc.returncode == 0 and out else "unknown"


def tree_is_clean_for_measurement() -> tuple[bool, list[str]]:
    """Whether the measured code and tooling are committed, and the dirty paths.

    Clean only when no tracked file under `cobol/`, `toolchain/`, `tools/`, or
    `tests/` has an uncommitted change (via `git status --porcelain` over those
    paths). `docs/`, `README.md`, and `.kiro/` are excluded, so the README
    rewrite and the spec may change in parallel. Returns `(clean, offending)`
    where `offending` is the paths git reports dirty, in git's order. A git
    failure is treated as not clean, so the harness never measures from a tree
    it cannot vouch for.
    """
    existing = [p for p in MEASURED_PATHS if (REPO_ROOT / p).exists()]
    try:
        proc = subprocess.run(
            ["git", "status", "--porcelain", "--", *existing],
            capture_output=True,
            cwd=REPO_ROOT,
            check=False,
            text=True,
        )
    except OSError as error:
        return False, [f"git status failed: {error}"]
    if proc.returncode != 0:
        return False, [f"git status failed: {proc.stderr.strip()}"]
    offending = [line[3:].strip() for line in proc.stdout.splitlines() if line.strip()]
    return (not offending, offending)


def _cobc_version_for(variant: str) -> str:
    """The GnuCOBOL version string recorded for a Build_Variant's row (R4.8).

    The Patched_Build was produced by the toolchain cobc under
    `build/toolchain/bin`, so its version is read from that compiler when it is
    present; the Stock_Build's version is the system `cobc` via the reused
    `read_cobc_version`.
    """
    if variant == PATCHED_BUILD and TOOLCHAIN_COBC.exists():
        try:
            proc = subprocess.run(
                [str(TOOLCHAIN_COBC), "--version"],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                cwd=REPO_ROOT,
                check=False,
                text=True,
            )
        except OSError:
            return "unknown cobc version"
        lines = proc.stdout.splitlines()
        return lines[0].strip() if lines else "unknown cobc version"
    return read_cobc_version()


def assert_patched_undisturbed(patched: Path, toolchain_lib: Path) -> None:
    """Re-check that `build/cobotron` is still the Patched_Build (post-stock-build).

    After the separate-output `build/cobotron-stock` is built, re-runs
    `resolve_libcob` + `classify_build_variant` on `build/cobotron` and raises
    `MeasurementError` if it no longer classifies as `PATCHED_BUILD` -- proving
    the stock build, which writes only to `build/cobotron-stock` and
    `build/obj-stock/`, left the patched binary and its objects byte-untouched.
    """
    libcob, duplicates = resolve_libcob(patched)
    variant = classify_build_variant(libcob, duplicates, toolchain_lib)
    if variant != PATCHED_BUILD:
        raise MeasurementError(
            f"{PREFIX}: {patched} no longer classifies as {PATCHED_BUILD} after the stock "
            f"build (resolved libcob {libcob!r}, variant {variant}); the stock build must "
            f"write only to {DEFAULT_STOCK.name} and build/obj-stock/"
        )


def run_stream(
    binary: Path,
    threads: int,
    *,
    where: str | None = None,
    prompt: str = ACCEPTANCE_PROMPT,
    max_tokens: int | None = None,
) -> StreamRun:
    """Time one Benchmark_Run externally over its streamed token output (R1.8).

    Spawns `[binary, --prompt, prompt, --no-tui, --trace-ids]` (plus
    `--max-tokens <max_tokens>` when `max_tokens` is given, for the bounded
    Long_Prompt scenario) with `OPENBLAS_NUM_THREADS=threads`, `stdout`/`stderr`
    on pipes and an unbuffered stdout (`bufsize=0`). Records a monotonic start at
    spawn, then reads the stdout file descriptor with `os.read`, recording
    `time.monotonic()` for each non-empty chunk; on EOF it drains stderr, waits,
    and parses the emitted ids with the reused `trace_ids`. Derives the
    Time_To_First_Token (`first_chunk - start`, seconds -- includes model load
    and prefill) and the decode throughput
    (`decode_tps_from_stream(emitted, first_chunk, last_chunk)`, tok/s). Raises
    `MeasurementError` (naming `where`) on a non-zero exit, empty ids, or fewer
    than two stdout chunks (the stream must arrive spread in time to carry a
    decode cadence). With the default arguments (the Acceptance_Prompt and no
    `--max-tokens`), the spawned command is identical to the short-prompt code
    path. `os.read` and `subprocess` are standard Python I/O; this adds no COBOL
    foreign call.
    """
    label = where or f"threads={threads}"
    argv = [str(binary), "--prompt", prompt, "--no-tui", "--trace-ids"]
    if max_tokens is not None:
        argv += ["--max-tokens", str(max_tokens)]
    env = dict(os.environ)
    env["OPENBLAS_NUM_THREADS"] = str(threads)

    start = time.monotonic()
    proc = subprocess.Popen(
        argv,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
        cwd=REPO_ROOT,
        env=env,
    )
    chunk_times: list[float] = []
    try:
        assert proc.stdout is not None
        fd = proc.stdout.fileno()
        while True:
            chunk = os.read(fd, STREAM_CHUNK_BYTES)
            if not chunk:
                break
            chunk_times.append(time.monotonic())
        stderr_bytes = proc.stderr.read() if proc.stderr is not None else b""
        returncode = proc.wait()
    finally:
        if proc.stdout is not None:
            proc.stdout.close()
        if proc.stderr is not None:
            proc.stderr.close()

    ids = trace_ids(stderr_bytes)
    emitted = len(ids)
    if returncode != 0:
        tail = "\n".join(stderr_bytes.decode("utf-8", errors="replace").splitlines()[-10:])
        raise MeasurementError(
            f"{PREFIX}: measurement failed ({label}): non-zero exit code {returncode}; "
            f"stderr tail:\n{tail}"
        )
    if emitted == 0:
        raise MeasurementError(
            f"{PREFIX}: measurement failed ({label}): the run produced no emitted ids"
        )
    if len(chunk_times) < 2:
        raise MeasurementError(
            f"{PREFIX}: measurement failed ({label}): the stream produced only "
            f"{len(chunk_times)} stdout chunk(s); the tokens must arrive spread in time to carry "
            f"a decode cadence"
        )
    ttft = chunk_times[0] - start
    decode = decode_tps_from_stream(emitted, chunk_times[0], chunk_times[-1])
    return StreamRun(ttft=ttft, decode_tps=decode, emitted=emitted, ids=ids)


def measure_binary(
    binary: Path, variant: str, threads: int, reps: int, *, warmup: bool = False
) -> list[StreamRun]:
    """Time `reps` Benchmark_Runs externally, confirming ids each run (R1.5-R1.9).

    When `warmup` is true, performs one discarded `run_stream` first, warming the
    weight file into the page cache so no timed run pays the cold-cache disk cost
    (R1.9). Then runs `run_stream` `reps` times at `OPENBLAS_NUM_THREADS=threads`,
    confirming each run's emitted ids are exactly the fixture `answer_ids` with
    `ids_match` (R1.5). A non-zero exit, empty ids, fewer than two stdout chunks
    (all raised by `run_stream`), or an id mismatch raises `MeasurementError`
    naming the variant, thread setting, and repetition, so the run aborts and no
    prior report is overwritten (R1.6, R1.7).
    """
    expected = list(ACCEPTANCE_ANSWER_IDS)
    if warmup:
        run_stream(binary, threads, where=f"variant={variant}, threads={threads}, rep=warmup")
    results: list[StreamRun] = []
    for rep in range(1, reps + 1):
        where = f"variant={variant}, threads={threads}, rep={rep}"
        run = run_stream(binary, threads, where=where)
        if not ids_match(run.ids, expected):
            raise MeasurementError(
                f"{PREFIX}: measurement failed ({where}): emitted ids {run.ids} do not match "
                f"the fixture answer_ids {expected}"
            )
        results.append(run)
    return results


def measure_long_prompt(binary: Path, threads: int, reps: int) -> list[StreamRun]:
    """Time the Long_Prompt patched runs, bounded to 8 emitted tokens (R-new).

    Performs one discarded warm-up `run_stream` (warming the weight file into the
    page cache), then `reps` timed `run_stream`s on the fixed `LONG_PROMPT` with
    `--max-tokens LONG_PROMPT_MAX_TOKENS` at `OPENBLAS_NUM_THREADS=threads`. Each
    timed run must emit exactly `LONG_PROMPT_MAX_TOKENS` ids, and every timed run
    must emit the same id sequence as the first; a non-zero exit, empty ids,
    fewer than two stdout chunks (all raised by `run_stream`), the wrong emitted
    count, or a disagreement between reps raises `MeasurementError` and aborts the
    run without overwriting a prior report.
    """
    run_stream(
        binary,
        threads,
        where=f"long-prompt, threads={threads}, rep=warmup",
        prompt=LONG_PROMPT,
        max_tokens=LONG_PROMPT_MAX_TOKENS,
    )
    results: list[StreamRun] = []
    for rep in range(1, reps + 1):
        where = f"long-prompt, threads={threads}, rep={rep}"
        run = run_stream(
            binary, threads, where=where, prompt=LONG_PROMPT, max_tokens=LONG_PROMPT_MAX_TOKENS
        )
        if run.emitted != LONG_PROMPT_MAX_TOKENS:
            raise MeasurementError(
                f"{PREFIX}: measurement failed ({where}): emitted {run.emitted} ids, expected "
                f"exactly {LONG_PROMPT_MAX_TOKENS}"
            )
        results.append(run)
    first_ids = results[0].ids
    for rep, run in enumerate(results[1:], start=2):
        if run.ids != first_ids:
            raise MeasurementError(
                f"{PREFIX}: measurement failed (long-prompt, threads={threads}, rep={rep}): "
                f"emitted ids {run.ids} differ from rep 1 {first_ids}; the reps must agree"
            )
    return results


def _variant_row(
    binary: Path,
    variant: str,
    threads: int,
    reps: int,
    *,
    commit: str,
    measured_on: str,
    warmup: bool = False,
) -> VariantRow:
    """Measure one (variant, threads) pair and reduce it to a Results_Table row."""
    results = measure_binary(binary, variant, threads, reps, warmup=warmup)
    decode = reduce_stats([result.decode_tps for result in results])
    ttft = reduce_stats([result.ttft for result in results])
    return VariantRow(
        variant=variant,
        threads=threads,
        decode=decode,
        ttft=ttft,
        date=measured_on,
        commit=commit,
        cobc_version=_cobc_version_for(variant),
    )


def _thread_settings(requested: list[int] | None) -> list[int]:
    """The thread settings to measure: the host nproc then 1, deduped in order.

    Defaults to `[host nproc, 1]` (R1.2); an explicit `--threads` list overrides
    it. The first entry is the Headline_Thread_Setting, matching the launcher's
    `OPENBLAS_NUM_THREADS=$(nproc)` (R4.4). Duplicates collapse (nproc == 1 gives
    a single setting), preserving first-seen order.
    """
    if requested:
        candidate = list(requested)
    else:
        candidate = [os.cpu_count() or 1, *REQUIRED_THREAD_SETTINGS]
    settings: list[int] = []
    for value in candidate:
        if value not in settings:
            settings.append(value)
    return settings


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="tools.bench_m10",
        description=(
            "M10 Benchmark_Harness: re-measure the patched and stock builds on the "
            "Acceptance_Prompt (timed externally over the streamed tokens) and rewrite "
            "docs/benchmarks.md, preserving the dated history."
        ),
    )
    parser.add_argument(
        "--patched",
        type=Path,
        default=DEFAULT_PATCHED,
        help="the Patched_Build runtime binary (default build/cobotron)",
    )
    parser.add_argument(
        "--stock",
        type=Path,
        default=DEFAULT_STOCK,
        help="the Stock_Build runtime binary, measured only when it exists "
        "(default build/cobotron-stock)",
    )
    parser.add_argument(
        "--reps",
        type=int,
        default=DEFAULT_REPS,
        help=f"timed repetitions of the Patched_Build per setting (default {DEFAULT_REPS})",
    )
    parser.add_argument(
        "--threads",
        type=int,
        nargs="+",
        default=None,
        help="OPENBLAS_NUM_THREADS settings to measure (default: the host nproc and 1)",
    )
    parser.add_argument(
        "--long",
        action="store_true",
        help="measure only the Long_Prompt patched scenario (bounded to 8 tokens, 8 threads) and "
        "additively insert/replace the '## Long prompt (second scenario)' section in "
        "docs/benchmarks.md, leaving the short-prompt section and the history unchanged",
    )
    return parser.parse_args(argv)


def _run_long(args: argparse.Namespace) -> int:
    """Measure the Long_Prompt patched scenario and additively update the doc (R-new).

    Honors the dirty-tree guard and captures the clean commit as the normal run
    does; then measures only the Patched_Build on the fixed `LONG_PROMPT`
    (bounded to 8 emitted tokens) at `LONG_PROMPT_THREADS`, confirming every rep
    emits exactly 8 ids and the same id sequence; reduces the per-run decode
    throughput to min/median/max; builds the Long_Prompt section; inserts or
    replaces it idempotently between the short-prompt M10 front and the preserved
    history; and writes `docs/benchmarks.md` atomically. The short-prompt section
    and the M7a/M7b history are left byte-for-byte unchanged. Returns 0 after
    printing the success line, non-zero on any failure.
    """
    commit = git_commit()
    clean, offending = tree_is_clean_for_measurement()
    if not clean:
        print(
            f"{PREFIX}: refusing to measure from a tree with uncommitted changes under the "
            "measured code and tooling (cobol/, toolchain/, tools/, tests/):",
            file=sys.stderr,
            flush=True,
        )
        for path in offending:
            print(f"{PREFIX}: refusing to measure: uncommitted {path}", file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE

    patched = args.patched
    if not patched.exists():
        print(f"{PREFIX}: the patched binary is missing: {patched}", file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE
    patched_libcob, patched_dup = resolve_libcob(patched)
    patched_variant = classify_build_variant(patched_libcob, patched_dup, TOOLCHAIN_LIB)
    if patched_variant == INDETERMINATE:
        print(
            f"{PREFIX}: could not determine the Build_Variant of {patched} "
            f"(resolved libcob {patched_libcob!r}, duplicates={patched_dup})",
            file=sys.stderr,
            flush=True,
        )
        return FAILURE_EXIT_CODE

    measured_on = date.today().isoformat()
    try:
        runs = measure_long_prompt(patched, LONG_PROMPT_THREADS, args.reps)
    except MeasurementError as error:
        print(str(error), file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE

    decode = reduce_stats([run.decode_tps for run in runs])
    section = build_long_prompt_section(
        decode, date=measured_on, commit=commit, threads=LONG_PROMPT_THREADS
    )

    existing_doc = ""
    if BENCHMARKS_REPORT.exists():
        existing_doc = BENCHMARKS_REPORT.read_text(encoding="utf-8", errors="replace")
    report = insert_long_prompt_section(existing_doc, section)
    with atomic_output(BENCHMARKS_REPORT) as handle:
        handle.write(report.encode("utf-8"))

    print(f"{PREFIX}: wrote docs/benchmarks.md", flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    """Measure both builds externally and rewrite `docs/benchmarks.md`, or refuse.

    Captures the clean commit and checks the tree first: an uncommitted change
    under `cobol/`, `toolchain/`, `tools/`, or `tests/` aborts before any
    measurement with a diagnostic listing the offending paths and a non-zero
    exit, writing nothing (so the recorded commit always describes the measured
    binary and harness). It then classifies each binary, refusing an
    `INDETERMINATE` one (R2.5); asserts the stock build left the patched binary
    undisturbed; measures the **patched** build first (one discarded warm-up then
    `--reps` timed runs per setting) and **then** the stock build (one run per
    setting) at `{nproc, 1}` so the shared weight file is cached for both,
    confirming ids each run; reduces each run's decode throughput and
    Time_To_First_Token to min/median/max; forms the decode speedup from
    unrounded values; and writes the report atomically with the dated history
    preserved. Returns 0 on success after printing
    `bench-m10: wrote docs/benchmarks.md`, non-zero on any failure.
    """
    if argv is None:
        argv = sys.argv[1:]
    args = _parse_args(argv)

    if args.long:
        return _run_long(args)

    commit = git_commit()
    clean, offending = tree_is_clean_for_measurement()
    if not clean:
        print(
            f"{PREFIX}: refusing to measure from a tree with uncommitted changes under the "
            "measured code and tooling (cobol/, toolchain/, tools/, tests/):",
            file=sys.stderr,
            flush=True,
        )
        for path in offending:
            print(f"{PREFIX}: refusing to measure: uncommitted {path}", file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE

    patched = args.patched
    if not patched.exists():
        print(f"{PREFIX}: the patched binary is missing: {patched}", file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE
    patched_libcob, patched_dup = resolve_libcob(patched)
    patched_variant = classify_build_variant(patched_libcob, patched_dup, TOOLCHAIN_LIB)
    if patched_variant == INDETERMINATE:
        print(
            f"{PREFIX}: could not determine the Build_Variant of {patched} "
            f"(resolved libcob {patched_libcob!r}, duplicates={patched_dup})",
            file=sys.stderr,
            flush=True,
        )
        return FAILURE_EXIT_CODE

    stock = args.stock
    stock_present = stock.exists()
    stock_variant: str | None = None
    if stock_present:
        stock_libcob, stock_dup = resolve_libcob(stock)
        stock_variant = classify_build_variant(stock_libcob, stock_dup, TOOLCHAIN_LIB)
        if stock_variant == INDETERMINATE:
            print(
                f"{PREFIX}: could not determine the Build_Variant of {stock} "
                f"(resolved libcob {stock_libcob!r}, duplicates={stock_dup})",
                file=sys.stderr,
                flush=True,
            )
            return FAILURE_EXIT_CODE
    else:
        print(
            f"{PREFIX}: the stock binary {stock} is absent; the stock row will not be refreshed "
            f"(build it with `{BUILD_COMMAND_STOCK}`)",
            file=sys.stderr,
            flush=True,
        )

    settings = _thread_settings(args.threads)
    headline = settings[0]
    measured_on = date.today().isoformat()

    try:
        # Confirm the separate-output stock build left the patched binary untouched
        # before timing either (R2 / the separate-output invariant).
        assert_patched_undisturbed(patched, TOOLCHAIN_LIB)
        # Measure the patched build first, with one discarded warm-up on the first
        # setting, so the shared weight file is cached when the slow stock run
        # starts (R1.9).
        patched_rows: list[VariantRow] = []
        for index, threads in enumerate(settings):
            patched_rows.append(
                _variant_row(
                    patched,
                    PATCHED_BUILD,
                    threads,
                    args.reps,
                    commit=commit,
                    measured_on=measured_on,
                    warmup=(index == 0),
                )
            )
        stock_rows: list[VariantRow] = []
        if stock_present:
            for threads in settings:
                stock_rows.append(
                    _variant_row(
                        stock, STOCK_BUILD, threads, 1, commit=commit, measured_on=measured_on
                    )
                )
    except MeasurementError as error:
        print(str(error), file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE

    rows = stock_rows + patched_rows
    patched_headline = next(row for row in patched_rows if row.threads == headline)
    stock_headline = next((row for row in stock_rows if row.threads == headline), None)
    decode_speedup = format_speedup(
        patched_headline.decode.median,
        stock_headline.decode.median if stock_headline is not None else None,
    )

    front = M10Front(
        cpu_model=read_cpu_model(),
        rows=rows,
        headline_threads=headline,
        decode_speedup=decode_speedup,
        build_commands={
            PATCHED_BUILD: BUILD_COMMAND_PATCHED,
            STOCK_BUILD: BUILD_COMMAND_STOCK,
        },
        bench_command=BENCH_COMMAND,
    )

    existing_doc = ""
    if BENCHMARKS_REPORT.exists():
        existing_doc = BENCHMARKS_REPORT.read_text(encoding="utf-8", errors="replace")
    report = build_m10_report(front, extract_history(existing_doc))
    with atomic_output(BENCHMARKS_REPORT) as handle:
        handle.write(report.encode("utf-8"))

    print(f"{PREFIX}: wrote docs/benchmarks.md", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
