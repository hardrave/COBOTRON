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
  * Task 2.2 (this task) adds `reduce_stats` (reusing `tools.bench.median`),
    `stock_provenance_matches`, `extract_history`, and `build_m10_report`,
    importing the further `tools.bench` helpers those use (`median`).
  * Task 3.1 adds the slow I/O layer and the CLI (`resolve_libcob`,
    `measure_binary`, `main`, ...), importing `execute_run`, `run_args`,
    `run_env`, `trace_ids`, `ids_match`, `atomic_output`, and the acceptance
    constants.

Every helper here is deterministic over small inputs (paths, numbers), so the
property driver `tests/python/test_bench_m10.py` drives them directly.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from datetime import date
from decimal import ROUND_DOWN, Decimal
from pathlib import Path

from tools.bench import (
    ACCEPTANCE_ANSWER_IDS,
    ACCEPTANCE_LABEL,
    ACCEPTANCE_PROMPT,
    REPO_ROOT,
    PlannedRun,
    RunResult,
    atomic_output,
    execute_run,
    ids_match,
    median,
    read_cobc_version,
    read_cpu_model,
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


# --- Task 2.2: stats reduction, stock provenance, history, report assembly ---
#
# These four pure helpers complete the side-effect-free core. `reduce_stats`
# reduces one phase's per-run throughputs to min/median/max (R1.3, R1.4);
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
    """Reduce one phase's per-run throughputs to min/median/max (R1.3, R1.4).

    The computed (non-`None`) values give the minimum, the median (delegated to
    `tools.bench.median`, which excludes not-computed runs and averages the two
    central values of an even count), and the maximum, so the reported figures
    are exactly the order statistics of the runs that produced a number. When no
    value is computable -- every repetition not-measured -- all three are `None`,
    so an all-missing phase reports not-measured rather than raising.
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


def _throughput_cell(stats: Stats) -> str:
    """One Results_Table throughput cell: median with its min/max range (R1.4, R4.1).

    Every number is rendered through `format_sig3` (three significant figures,
    never rounded up), so the cell surfaces the median together with the minimum
    and maximum of the timed runs the harness reduced.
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
    prompt / 7 emitted token counts, and the KV-growth note; the Results_Table
    rendered from `front.rows` (every throughput cell via `format_sig3`); the
    headline per-phase Speedup lines at the nproc setting, with the line stating
    the launcher runs the model with `OPENBLAS_NUM_THREADS=$(nproc)`; the
    same-host/prompt/threads note; and the exact build and measurement commands.
    `history` is then appended verbatim (R4.10).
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
            "- Decode throughput on a longer answer is lower than on this short one, because "
            "the KV context grows with each emitted token, so the per-token work increases as "
            "the answer lengthens.",
        ]
    )

    table_lines = [
        "## Results",
        "",
        "| Build | Threads | Prefill (tok/s) | Decode (tok/s) | Date | Commit |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for row in front.rows:
        table_lines.append(
            f"| {row.variant} | {row.threads} "
            f"| {_throughput_cell(row.prefill)} "
            f"| {_throughput_cell(row.decode)} "
            f"| {row.date} | {row.commit} |"
        )

    speedup_lines = [
        "## Headline speedup",
        "",
        "The launcher `scripts/cobotron-tui.sh` runs the model with "
        "`OPENBLAS_NUM_THREADS=$(nproc)`, so the headline speedup is reported at the "
        f"{front.headline_threads}-thread setting (R4.4).",
        "",
        f"- Prefill: {front.prefill_speedup}",
        f"- Decode: {front.decode_speedup}",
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


# --- Task 3.1: the measurement I/O layer and the CLI -------------------------
#
# Everything below performs I/O (subprocess runs of `ldd`, `git`, and the model;
# reads and writes of `docs/benchmarks.md`), so it is covered by example-based
# gates rather than the property driver. The pure core above is reused unchanged:
# `classify_build_variant` labels each binary from the `libcob` `resolve_libcob`
# finds, `reduce_stats` folds each phase's per-run throughputs, `format_speedup`
# forms the headline lines, `extract_history` preserves the dated M7a/M7b
# reports, and `build_m10_report` assembles the document.

# This harness's diagnostics and its one success line all carry this prefix, so
# `make bench-m10` output is self-identifying. The dirty-tree refusal and every
# measurement abort begin with it.
PREFIX = "bench-m10"

# Fail closed: any condition that would make a recorded number untrustworthy
# stops the run with this non-zero exit and leaves a prior report in place.
FAILURE_EXIT_CODE = 1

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
    """A Benchmark_Run failed, produced no ids, or produced the wrong ids.

    Carries the already-formatted diagnostic (naming the Build_Variant, thread
    setting, and repetition). `main` catches it, prints the message, and exits
    non-zero without overwriting a prior report (R1.6, R1.7).
    """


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


def measure_binary(binary: Path, variant: str, threads: int, reps: int) -> list[RunResult]:
    """Run the Acceptance_Prompt `reps` times, confirming ids each run (R1.5-R1.7).

    Each repetition is an unbounded greedy `--trace-ids` Acceptance_Prompt run at
    `OPENBLAS_NUM_THREADS=threads`, so every timed run is id-confirmed. A non-zero
    exit or an unparsable timing block (`execute_run` returns `None`), empty
    traced ids, or ids that are not exactly the fixture `answer_ids` all raise
    `MeasurementError` naming the variant, thread setting, and repetition, so the
    run aborts and no prior report is overwritten (R1.6, R1.7).
    """
    expected = list(ACCEPTANCE_ANSWER_IDS)
    results: list[RunResult] = []
    for rep in range(1, reps + 1):
        plan = PlannedRun(
            prompt_label=ACCEPTANCE_LABEL,
            prompt_text=ACCEPTANCE_PROMPT,
            threads=threads,
            max_tokens=None,
            trace_ids=True,
            kind=f"m10-measure-{variant}",
            rep=rep,
        )
        where = f"variant={variant}, threads={threads}, rep={rep}"
        result, diagnostic = execute_run(plan, binary)
        if result is None:
            raise MeasurementError(f"{PREFIX}: measurement failed ({where}): {diagnostic}")
        observed = result.traced_ids
        if not observed:
            raise MeasurementError(
                f"{PREFIX}: measurement failed ({where}): the run produced no emitted ids"
            )
        if not ids_match(observed, expected):
            raise MeasurementError(
                f"{PREFIX}: measurement failed ({where}): emitted ids {observed} do not match "
                f"the fixture answer_ids {expected}"
            )
        results.append(result)
    return results


def _variant_row(
    binary: Path, variant: str, threads: int, reps: int, *, commit: str, measured_on: str
) -> VariantRow:
    """Measure one (variant, threads) pair and reduce it to a Results_Table row."""
    results = measure_binary(binary, variant, threads, reps)
    prefill = reduce_stats([result.prefill_tps for result in results])
    decode = reduce_stats([result.decode_tps for result in results])
    return VariantRow(
        variant=variant,
        threads=threads,
        prefill=prefill,
        decode=decode,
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
            "Acceptance_Prompt and rewrite docs/benchmarks.md, preserving the dated history."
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
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """Measure both builds and rewrite `docs/benchmarks.md`, or refuse and abort.

    Captures the clean commit and checks the tree first: an uncommitted change
    under `cobol/`, `toolchain/`, `tools/`, or `tests/` aborts before any
    measurement with a diagnostic listing the offending paths and a non-zero
    exit, writing nothing (so the recorded commit always describes the measured
    binary and harness). It then classifies each binary, refusing an
    `INDETERMINATE` one (R2.5); asserts the stock build left the patched binary
    undisturbed; measures the patched build over `--reps` runs and the stock
    build over one run per setting at `{nproc, 1}`, confirming ids each run;
    reduces to min/median/max; forms the headline speedup from unrounded values;
    and writes the report atomically with the dated history preserved. Returns 0
    on success after printing `bench-m10: wrote docs/benchmarks.md`, non-zero on
    any failure.
    """
    if argv is None:
        argv = sys.argv[1:]
    args = _parse_args(argv)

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
        stock_rows: list[VariantRow] = []
        if stock_present:
            for threads in settings:
                stock_rows.append(
                    _variant_row(
                        stock, STOCK_BUILD, threads, 1, commit=commit, measured_on=measured_on
                    )
                )
        patched_rows: list[VariantRow] = []
        for threads in settings:
            patched_rows.append(
                _variant_row(
                    patched,
                    PATCHED_BUILD,
                    threads,
                    args.reps,
                    commit=commit,
                    measured_on=measured_on,
                )
            )
    except MeasurementError as error:
        print(str(error), file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE

    rows = stock_rows + patched_rows
    patched_headline = next(row for row in patched_rows if row.threads == headline)
    stock_headline = next((row for row in stock_rows if row.threads == headline), None)
    prefill_speedup = format_speedup(
        patched_headline.prefill.median,
        stock_headline.prefill.median if stock_headline is not None else None,
    )
    decode_speedup = format_speedup(
        patched_headline.decode.median,
        stock_headline.decode.median if stock_headline is not None else None,
    )

    front = M10Front(
        cpu_model=read_cpu_model(),
        rows=rows,
        headline_threads=headline,
        prefill_speedup=prefill_speedup,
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
