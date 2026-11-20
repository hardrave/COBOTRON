"""Benchmark_Harness for M7a performance measurement (module `tools.bench`).

`tools.bench` is the M7a measurement harness, the same kind of offline Python
tool as `tools.m5_gate`: a thin `main()` that spawns the committed
`build/cobotron`, parses its standard error, computes throughput and the
thread-sweep attribution, confirms the acceptance answer, and writes
`docs/benchmarks.md`, all over a set of side-effect-free helpers the unit test
(`tests/python/test_bench.py`) drives directly. It writes no COBOL, compiles
nothing, and performs no model arithmetic; every floating-point computation
still runs in COBOL through the unchanged runtime.

Task 1.1 adds the module scaffold, the `TimingLines` model, and the two stderr
parsers. Task 1.2 adds the throughput / median / speedup math (`prefill_tps`,
`decode_tps`, `median`, `speedup`). Task 1.3 adds the acceptance-id compare
(`ids_match`) and the generated-C COMP-2 fragment selection
(`select_comp2_fragment`). The report assembler and the subprocess runner land
in the following tasks of this same module.

The runtime writes exactly four `cobotron:`-prefixed lines to standard error on
a normal finish (`docs/cli.md`, M6 Requirement 12)::

    cobotron: prompt ids: N
    cobotron: emitted ids: N
    cobotron: prefill seconds: S
    cobotron: decode seconds: S

and, under `--trace-ids`, each emitted token id as a bare base-ten line. The two
streams are cleanly separable: a line of pure digits on standard error is always
a traced id, never a count or timing line, because every timing line carries the
`cobotron:` prefix -- so a timing line that ends in a digit is never mistaken
for an id. `parse_timing` reads the four timing fields; `trace_ids` reads the
bare-digit lines. Both are pure functions over the captured stderr bytes.

`parse_timing`'s result contract. The design table gives its result as
`TimingLines | None`; to also *name* the missing field when the block is
incomplete (so an incomplete timing block is reported, not silently miscounted
-- R3.6), the function returns a `(TimingLines | None, missing_field)` pair:
`(timing, None)` on success and `(None, "<field name>")` naming the first absent
`cobotron:` line (in the canonical order below) on failure. This keeps the parse
side-effect-free -- it never prints -- while giving the caller the field name
for its diagnostic.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path

from tools.atomic import atomic_output
from tools.checkpoint import REPO_ROOT

# Value sub-patterns for the timing lines. Counts render through COBOL PIC
# `-(9)9` (a trimmed non-negative integer); seconds render through PIC
# `-(7)9.9(6)` (a trimmed fixed-point decimal, e.g. `0.001234` or `12.345678`).
# The sub-patterns are deliberately a touch more permissive than the exact PIC
# so a harmless formatting change (an extra fractional digit) still parses.
_COUNT = r"[0-9]+"
_SECONDS = r"[-+]?[0-9]+(?:\.[0-9]+)?"

# The four cobotron: timing lines, in canonical order. Each entry is
# (diagnostic field name, TimingLines attribute, compiled line pattern). The
# order is the one parse_timing scans when it names the first missing field.
_TIMING_FIELDS: tuple[tuple[str, str, re.Pattern[str]], ...] = (
    ("prompt ids", "prompt_ids", re.compile(rf"cobotron: prompt ids: ({_COUNT})")),
    ("emitted ids", "emitted_ids", re.compile(rf"cobotron: emitted ids: ({_COUNT})")),
    ("prefill seconds", "prefill_s", re.compile(rf"cobotron: prefill seconds: ({_SECONDS})")),
    ("decode seconds", "decode_s", re.compile(rf"cobotron: decode seconds: ({_SECONDS})")),
)

# A traced token id is a line of pure digits, nothing else (the M6 gate's rule).
_TRACE_ID = re.compile(r"[0-9]+")

# The TimingLines attributes parsed as integer counts rather than float seconds.
_COUNT_ATTRS = frozenset({"prompt_ids", "emitted_ids"})


@dataclass
class TimingLines:
    """The four parsed fields of one Benchmark_Run's standard-error timing block."""

    prompt_ids: int  # cobotron: prompt ids: N
    emitted_ids: int  # cobotron: emitted ids: N
    prefill_s: float  # cobotron: prefill seconds: S
    decode_s: float  # cobotron: decode seconds: S


def _lines(stderr_bytes: bytes | bytearray | str) -> list[str]:
    """Split captured standard error into lines, tolerant of odd bytes.

    `subprocess.run(..., text=False)` yields `bytes`; a `str` is accepted too so
    the unit test can pass text directly. Decoding uses `errors="replace"` so a
    stray non-UTF-8 byte in a diagnostic line never raises -- the replacement
    character matches none of the id/timing patterns, so it cannot be mistaken
    for a value.
    """
    if isinstance(stderr_bytes, bytes | bytearray):
        text = stderr_bytes.decode("utf-8", errors="replace")
    else:
        text = stderr_bytes
    return text.splitlines()


def parse_timing(stderr_bytes: bytes | bytearray | str) -> tuple[TimingLines | None, str | None]:
    """Parse the four cobotron: timing lines from one run's standard error.

    Returns `(TimingLines, None)` when all four lines are present and parse, or
    `(None, field)` naming the first missing field in the canonical order
    (prompt ids, emitted ids, prefill seconds, decode seconds) when any is absent
    (R3.1, R3.6). Lines that match none of the four patterns -- diagnostics,
    blank lines, `--trace-ids` id lines -- are ignored; if a timing line somehow
    appears twice, its last occurrence wins.
    """
    values: dict[str, int | float] = {}
    for line in _lines(stderr_bytes):
        for _field_name, attr, pattern in _TIMING_FIELDS:
            match = pattern.fullmatch(line)
            if match is not None:
                raw = match.group(1)
                values[attr] = int(raw) if attr in _COUNT_ATTRS else float(raw)
                break
    for field_name, attr, _pattern in _TIMING_FIELDS:
        if attr not in values:
            return None, field_name
    return (
        TimingLines(
            prompt_ids=int(values["prompt_ids"]),
            emitted_ids=int(values["emitted_ids"]),
            prefill_s=float(values["prefill_s"]),
            decode_s=float(values["decode_s"]),
        ),
        None,
    )


def trace_ids(stderr_bytes: bytes | bytearray | str) -> list[int]:
    """Return the bare base-ten id lines from one run's standard error, in order.

    A traced id is a line of pure digits; every cobotron: timing line carries a
    prefix, so a timing line that ends in a digit is never mistaken for an id
    (R4.1). Only `--trace-ids` runs emit these lines.
    """
    return [int(line) for line in _lines(stderr_bytes) if _TRACE_ID.fullmatch(line)]


def prefill_tps(prompt_ids: int, prefill_s: float) -> float | None:
    """Prefill_Throughput of one Benchmark_Run: Prompt_Ids / prefill seconds (tokens/s).

    Returns `prompt_ids / prefill_s` in tokens per second (R3.2). When
    `prefill_s == 0` the throughput is reported as not-computed (`None`) rather
    than dividing by zero, so a run with a zero prefill duration is recorded and
    the remaining runs still proceed (R3.5).
    """
    if prefill_s == 0:
        return None
    return prompt_ids / prefill_s


def decode_tps(emitted_ids: int, decode_s: float) -> float | None:
    """Decode_Throughput of one Benchmark_Run: emitted-ids / decode seconds (tokens/s).

    Returns `emitted_ids / decode_s` in tokens per second (R3.3). When
    `decode_s == 0` the throughput is reported as not-computed (`None`) rather
    than dividing by zero, so a run with a zero decode duration is recorded and
    the remaining runs still proceed (R3.5).
    """
    if decode_s == 0:
        return None
    return emitted_ids / decode_s


def median(values: list[float | None]) -> float | None:
    """Median of the computed throughputs for one (prompt, thread) pair.

    Not-computed repetitions (`None`, from a zero-duration run) are excluded; the
    median of an odd count is the central value and of an even count is the
    average of the two central values. When no repetition is computable the
    result is `None`, so a pair with every repetition not-computed reports
    not-computed rather than raising (R3.4, R3.5).
    """
    computed = sorted(value for value in values if value is not None)
    count = len(computed)
    if count == 0:
        return None
    middle = count // 2
    if count % 2 == 1:
        return computed[middle]
    return (computed[middle - 1] + computed[middle]) / 2


def speedup(tps_head: float | None, tps_one: float | None) -> float | None:
    """Speedup_Ratio for a phase: Headline_Threads throughput / one-thread throughput.

    Returns `tps_head / tps_one` (R7.3). The ratio is reported as `None` when
    either operand is missing (`None`, a not-computed throughput) or zero, so a
    ratio is only formed from two real positive throughputs. A ratio near 1 means
    the phase does not scale with threads (COBOL-serial-bound); a ratio
    approaching the Headline_Threads value means it scales with the OpenBLAS
    matrix products.
    """
    if tps_head is None or tps_one is None:
        return None
    if tps_head == 0 or tps_one == 0:
        return None
    return tps_head / tps_one


# --- Task 1.3: acceptance-id compare and generated-C COMP-2 fragment select ---
#
# `ids_match` confirms a measured run still reproduces the committed answer ids
# (R4.2). `select_comp2_fragment` pulls the generated C for the Hot_Program's
# sum-of-squares COMP-2 COMPUTE out of a `cobc -C` dump and says whether that
# arithmetic lowered to inline C `double` operations or to GnuCOBOL's decimal
# runtime, the evidence M7a wants for whether the COBOL float math is slow
# (R8.3, R8.4). Both are pure functions over their arguments; neither reads a
# file (the runner in a later task passes the captured dump text in).

# The fixture answer ids for the Acceptance_Prompt greedily decoded
# (tests/fixtures/acceptance.json `answer_ids`), held as the fixed literal the
# Acceptance_Check compares against -- ground truth, never edited to pass.
ACCEPTANCE_ANSWER_IDS: tuple[int, ...] = (791, 6864, 315, 28702, 374, 73276, 13)

# The two classifications select_comp2_fragment reports next to the excerpt,
# plus the fallback when neither signal appears.
COMP2_INLINE_DOUBLE = "inline C double arithmetic"
COMP2_DECIMAL_RUNTIME = "GnuCOBOL cob_decimal_* runtime-library calls"
COMP2_UNCLASSIFIED = "unclassified"

# One interleaved source marker that `cobc -C` emits before the C for each COBOL
# statement. GnuCOBOL 3.1.2 writes the statement *verb* (COMPUTE, MOVE, CALL,
# ...) with the originating source line and file, padded to fixed columns --
# confirmed against the committed `cobc -C` spike dumps, e.g.
# `/* Line: 69        : COMPUTE            : cobol/rmsnorm.cob */`. The captured
# groups are the source line number, the (padded) statement verb, and the file.
_SOURCE_MARKER = re.compile(r"/\* Line:\s*(\d+)\s*:\s*(.*?)\s*:\s*(.*?)\s*\*/")

# A COMP-2 arithmetic lowering shows up one of two ways in the generated C: a
# call into GnuCOBOL's arbitrary-precision decimal runtime (`cob_decimal_mul`,
# `cob_decimal_add`, `cob_decimal_set_field`, ...), or inline C arithmetic on
# the storage dereferenced as a native `double`/`float`. GnuCOBOL 3.1.2 defines
# no `cob_fp_*_ptr` cast macro (only integer `cob_s64_ptr` and friends exist in
# libcob/common.h), so a COMP-1/COMP-2 field is cast straight to `(float *)` /
# `(double *)` for the inline path -- that bare floating cast is the signal.
_DECIMAL_CALL = re.compile(r"\bcob_decimal_\w+")
_INLINE_FP_CAST = re.compile(r"\(\s*(?:double|float)\b")


@dataclass
class _StatementBlock:
    """One `cobc -C` source marker and the generated C that follows it."""

    line_no: int
    verb: str
    source_file: str
    text: str  # the marker comment line plus its generated C, verbatim


def _statement_blocks(generated_c: str) -> list[_StatementBlock]:
    """Split `cobc -C` output into per-statement blocks at the source markers.

    Each block spans from one `/* Line: N : VERB : file */` marker up to the
    next marker (the final block runs to the end of the text). The block `text`
    keeps the marker comment line itself, so a selected fragment is
    self-identifying -- it shows the originating source line and verb above its
    generated C.
    """
    markers = list(_SOURCE_MARKER.finditer(generated_c))
    blocks: list[_StatementBlock] = []
    for index, marker in enumerate(markers):
        start = marker.start()
        end = markers[index + 1].start() if index + 1 < len(markers) else len(generated_c)
        blocks.append(
            _StatementBlock(
                line_no=int(marker.group(1)),
                verb=marker.group(2).strip(),
                source_file=marker.group(3).strip(),
                text=generated_c[start:end].strip("\n"),
            )
        )
    return blocks


def _classify_comp2(fragment: str) -> str:
    """Say whether a COMP-2 COMPUTE fragment is decimal-runtime or inline double.

    A `cob_decimal_*` call means GnuCOBOL routed the arithmetic through its
    arbitrary-precision decimal runtime (the slow path); a bare `(double *)` /
    `(float *)` cast with no such call means it stayed as inline C floating
    arithmetic (the fast path). The decimal signal is checked first, so a
    fragment that both calls the runtime and casts a field still reads as
    decimal. Neither signal present -> unclassified (R8.4).
    """
    if _DECIMAL_CALL.search(fragment):
        return COMP2_DECIMAL_RUNTIME
    if _INLINE_FP_CAST.search(fragment):
        return COMP2_INLINE_DOUBLE
    return COMP2_UNCLASSIFIED


def ids_match(observed: list[int], expected: list[int]) -> bool:
    """Exact, ordered equality of two token-id sequences (R4.2).

    The Acceptance_Check passes only when the runtime's traced ids are exactly
    the fixture `answer_ids`, in the same order: a reordered, truncated, or
    altered sequence is a mismatch, so a measurement that changed the model
    output is caught rather than papered over.
    """
    return list(observed) == list(expected)


def select_comp2_fragment(generated_c: str) -> tuple[str | None, str | None]:
    """Select the Hot_Program's sum-of-squares COMP-2 COMPUTE from `cobc -C` output.

    `cobol/rmsnorm.cob`'s first COMPUTE is the double-precision sum-of-squares
    accumulation `RN-SS = RN-SS + (RN-IN-EL (RN-I) * RN-IN-EL (RN-I))` (source
    line 69), ahead of the one-over-sqrt gain (line 72) and the two per-element
    COMPUTEs (lines 76, 77). The `/* Line: N : COMPUTE : file */` markers carry
    only the verb and line, so the sum-of-squares is identified as the first
    COMPUTE statement in the dump. Returns that COMPUTE's generated C together
    with its classification -- inline C `double` operations vs GnuCOBOL
    `cob_decimal_*` runtime calls (R8.3, R8.4). Returns `(None, None)` when the
    dump holds no COMPUTE statement.
    """
    compute_blocks = [
        block
        for block in _statement_blocks(generated_c)
        if block.verb.upper().startswith("COMPUTE")
    ]
    if not compute_blocks:
        return None, None
    chosen = compute_blocks[0]
    return chosen.text, _classify_comp2(chosen.text)


# --- Task 1.4: Benchmark_Report assembly (build_report) -----------------------
#
# `build_report` is the pure Markdown assembler for `docs/benchmarks.md`. It
# takes the already-measured records -- the Environment_Record, the per-prompt
# throughput stats, the Thread_Sweep attribution, the Acceptance_Check outcome,
# and the Generated_C_Excerpt -- and returns the report string. It performs no
# I/O and prints nothing; the atomic write to `docs/benchmarks.md` happens in
# the runner (a later task) through `tools.atomic.atomic_output`. The report is
# emitted in the six sections the design's "Benchmark_Report structure" fixes,
# in order: Environment; Throughput; Thread sweep and attribution; Acceptance
# check; Generated C for a COMP-2 COMPUTE; Estimated vs actual. Every throughput
# row states the OPENBLAS_NUM_THREADS in effect for that measurement (R5.3,
# R6.3). The medians come from the shared `median` helper so the report never
# re-implements the reduction it was unit-tested on; a not-computed value (a
# `None` throughput from a zero-duration run) renders as the fixed
# `NOT_COMPUTED` string rather than a number.

# How a not-computed throughput (None) renders in a table cell or a ratio.
NOT_COMPUTED = "not computed"

# The default closing note for the sixth section; the runner may override it.
_ESTIMATE_NOTE = (
    "The measured numbers above supersede the design's wall-time estimate: this "
    "report records what the committed runtime actually did on this host, so the "
    "estimate was the planning figure and these numbers are the result."
)


@dataclass
class EnvironmentRecord:
    """The host facts recorded with every Benchmark_Report (R5.1, R5.2, R5.4)."""

    cpu_model: str  # /proc/cpuinfo "model name" (first match)
    cobc_version: str  # first line of `cobc --version`


@dataclass
class PromptThreadStats:
    """The Repetitions of one (prompt, thread) pair, aggregated for the report.

    Holds the per-repetition Prefill_Throughput and Decode_Throughput (each a
    float in tokens/s, or `None` for a zero-duration run recorded not-computed)
    for one Benchmark_Prompt at one OPENBLAS_NUM_THREADS setting. The medians are
    derived through the shared `median` helper, so a not-computed repetition is
    excluded and a pair with no computable repetition reports not-computed
    (R3.4, R3.5).
    """

    prompt_label: str
    threads: int
    prefill_tps: list[float | None]
    decode_tps: list[float | None]

    @property
    def prefill_median(self) -> float | None:
        """Median Prefill_Throughput across this pair's Repetitions (R3.4)."""
        return median(self.prefill_tps)

    @property
    def decode_median(self) -> float | None:
        """Median Decode_Throughput across this pair's Repetitions (R3.4)."""
        return median(self.decode_tps)


@dataclass
class AttributionRecord:
    """The Thread_Sweep's per-phase Speedup_Ratio and Attribution_Conclusion.

    `prefill_speedup`/`decode_speedup` are the Acceptance_Prompt throughput at the
    Headline_Threads value divided by the one-thread throughput (R7.3), each
    possibly `None` when an operand is not-computed; `conclusion` is the written
    statement naming whether the OpenBLAS matrix products or the COBOL scalar
    float math dominates, justified by those ratios (R7.4).
    """

    prefill_speedup: float | None
    decode_speedup: float | None
    conclusion: str


@dataclass
class AcceptanceCheckRecord:
    """The Acceptance_Check outcome recorded in the report (R4.4).

    `observed_ids` are the traced ids of the greedy, unbounded Acceptance_Prompt
    run; `expected_ids` are the fixture `answer_ids`; `matched` is their exact
    ordered equality (`ids_match`). On a mismatch the runner exits non-zero
    before writing a report, but the assembler records both id lists either way.
    """

    observed_ids: list[int]
    expected_ids: list[int]
    matched: bool


@dataclass
class GeneratedCExcerpt:
    """The selected COMP-2 COMPUTE fragment and its classification (R8.3, R8.4).

    `fragment` is the generated C for the Hot_Program's sum-of-squares COMP-2
    `COMPUTE` (or `None` when none was found); `classification` is one of the
    COMP2_* constants -- inline C `double` arithmetic vs GnuCOBOL `cob_decimal_*`
    runtime calls -- the evidence for whether the COBOL float math is slow.
    """

    fragment: str | None
    classification: str | None


def _fmt_tps(value: float | None) -> str:
    """Render a throughput as fixed 2-decimal tokens/s, or NOT_COMPUTED for None."""
    if value is None:
        return NOT_COMPUTED
    return f"{value:.2f}"


def _fmt_ratio(value: float | None) -> str:
    """Render a Speedup_Ratio as a fixed 2-decimal multiple, or NOT_COMPUTED for None."""
    if value is None:
        return NOT_COMPUTED
    return f"{value:.2f}x"


def _environment_section(env: EnvironmentRecord) -> str:
    """Section 1: the Environment_Record (R5.1, R5.2, R5.4)."""
    return "\n".join(
        [
            "## Environment",
            "",
            f"- CPU: {env.cpu_model}",
            f"- GnuCOBOL: {env.cobc_version}",
            "- Each throughput table and the thread sweep below state the "
            "`OPENBLAS_NUM_THREADS` in effect for that measurement.",
        ]
    )


def _prompt_labels(stats: list[PromptThreadStats]) -> list[str]:
    """The distinct prompt labels in `stats`, in first-seen order."""
    labels: list[str] = []
    for item in stats:
        if item.prompt_label not in labels:
            labels.append(item.prompt_label)
    return labels


def _throughput_table(stats: list[PromptThreadStats], label: str) -> str:
    """One prompt's throughput table: a row per (thread, repetition) plus a median row.

    Each row leads with its thread setting, so every measurement states the
    OPENBLAS_NUM_THREADS it ran under (R5.3), and the per-pair median row follows
    its Repetitions (R3.4).
    """
    rows = [
        f"### {label} prompt",
        "",
        "| Threads | Repetition | Prefill (tok/s) | Decode (tok/s) |",
        "| --- | --- | --- | --- |",
    ]
    for pair in [item for item in stats if item.prompt_label == label]:
        reps = max(len(pair.prefill_tps), len(pair.decode_tps))
        for index in range(reps):
            prefill = pair.prefill_tps[index] if index < len(pair.prefill_tps) else None
            decode = pair.decode_tps[index] if index < len(pair.decode_tps) else None
            rows.append(
                f"| {pair.threads} | {index + 1} | {_fmt_tps(prefill)} | {_fmt_tps(decode)} |"
            )
        rows.append(
            f"| {pair.threads} | median | "
            f"{_fmt_tps(pair.prefill_median)} | {_fmt_tps(pair.decode_median)} |"
        )
    return "\n".join(rows)


def _throughput_section(stats: list[PromptThreadStats]) -> str:
    """Section 2: one Throughput table per Benchmark_Prompt (R3.4, R5.3)."""
    tables = [_throughput_table(stats, label) for label in _prompt_labels(stats)]
    return "## Throughput\n\n" + "\n\n".join(tables)


def _thread_sweep_section(
    stats: list[PromptThreadStats],
    attribution: AttributionRecord,
    acceptance_label: str,
) -> str:
    """Section 3: the Acceptance_Prompt Thread_Sweep and its attribution (R7.2, R7.4)."""
    sweep = sorted(
        (item for item in stats if item.prompt_label == acceptance_label),
        key=lambda item: item.threads,
    )
    rows = [
        "## Thread sweep and attribution",
        "",
        f"Acceptance_Prompt ({acceptance_label}) median throughput at each swept "
        "`OPENBLAS_NUM_THREADS` setting:",
        "",
        "| Threads | Prefill median (tok/s) | Decode median (tok/s) |",
        "| --- | --- | --- |",
    ]
    for pair in sweep:
        rows.append(
            f"| {pair.threads} | {_fmt_tps(pair.prefill_median)} | {_fmt_tps(pair.decode_median)} |"
        )
    rows.extend(
        [
            "",
            f"- Prefill Speedup_Ratio (8 threads over 1 thread): "
            f"{_fmt_ratio(attribution.prefill_speedup)}",
            f"- Decode Speedup_Ratio (8 threads over 1 thread): "
            f"{_fmt_ratio(attribution.decode_speedup)}",
            "",
            attribution.conclusion,
        ]
    )
    return "\n".join(rows)


def _acceptance_section(record: AcceptanceCheckRecord) -> str:
    """Section 4: the Acceptance_Check record (R4.4)."""
    if record.matched:
        statement = (
            "The measured runtime reproduces the Acceptance_Fixture `answer_ids`: "
            "the greedily traced ids equal the committed fixture ids."
        )
    else:
        statement = (
            "The measured runtime did NOT reproduce the Acceptance_Fixture "
            "`answer_ids`; the traced ids differ from the committed fixture ids."
        )
    return "\n".join(
        [
            "## Acceptance check",
            "",
            statement,
            "",
            f"- Observed ids: {record.observed_ids}",
            f"- Expected ids: {record.expected_ids}",
        ]
    )


def _generated_c_section(excerpt: GeneratedCExcerpt) -> str:
    """Section 5: the Generated_C_Excerpt and its classification (R8.3, R8.4)."""
    classification = excerpt.classification or COMP2_UNCLASSIFIED
    rows = [
        "## Generated C for a COMP-2 COMPUTE",
        "",
        "The sum-of-squares COMP-2 `COMPUTE` of `cobol/rmsnorm.cob` lowers to: "
        f"**{classification}**.",
        "",
    ]
    if excerpt.fragment:
        rows.extend(["```c", excerpt.fragment, "```"])
    else:
        rows.append("_No COMP-2 COMPUTE fragment was selected from the generated C._")
    return "\n".join(rows)


def _estimate_section(note: str) -> str:
    """Section 6: the Estimated vs actual closing note."""
    return "## Estimated vs actual\n\n" + note


def build_report(
    env: EnvironmentRecord,
    throughput: list[PromptThreadStats],
    attribution: AttributionRecord,
    acceptance: AcceptanceCheckRecord,
    excerpt: GeneratedCExcerpt,
    *,
    acceptance_label: str = "Acceptance",
    estimate_note: str = _ESTIMATE_NOTE,
) -> str:
    """Assemble the Benchmark_Report Markdown from the measured records.

    Pure: returns the Markdown string and performs no I/O and no printing -- the
    atomic write to `docs/benchmarks.md` is the runner's job (a later task),
    through `tools.atomic.atomic_output`. The six sections are emitted in the
    fixed design order -- Environment, Throughput, Thread sweep and attribution,
    Acceptance check, Generated C for a COMP-2 COMPUTE, Estimated vs actual -- so
    the report carries the Environment_Record, the per-prompt per-thread
    throughput rows (each row stating its OPENBLAS_NUM_THREADS -- R5.3, R6.3), the
    thread-sweep attribution, the Acceptance_Check outcome, and the
    Generated_C_Excerpt with its classification. `throughput` holds a
    `PromptThreadStats` per (prompt, thread) pair; the Thread_Sweep section is
    drawn from the pairs whose `prompt_label` is `acceptance_label`.
    """
    blocks = [
        "# COBOTRON benchmark report (M7a)",
        _environment_section(env),
        _throughput_section(throughput),
        _thread_sweep_section(throughput, attribution, acceptance_label),
        _acceptance_section(acceptance),
        _generated_c_section(excerpt),
        _estimate_section(estimate_note),
    ]
    return "\n\n".join(block.rstrip() for block in blocks) + "\n"


# --- Task 2.1: the I/O layer (plan, runner, orchestration, --genc-only) -------
#
# Everything below is the `main()`/runner half of the tools.m5_gate split: the
# subprocess spawning, the file reads and writes, and the orchestration the unit
# test never triggers. The ONE pure function here that the unit test does drive
# is `build_run_plan` (the fixed ten-run plan); `run_args` and `run_env` are the
# pure per-run argv/env constructions and are unit-tested too. The runner spawns
# only the already-committed `build/cobotron`, leaves weights and tokenizer at
# their defaults, and writes only `docs/benchmarks.md` (full run) or under
# `build/genc/` (--genc-only). It performs no model arithmetic.

PREFIX = "BENCH"
GENC_PREFIX = "BENCH-GENC"

# The harness fails closed: any condition that would make a number untrustworthy
# stops the run with this non-zero exit and no report written over a prior one.
FAILURE_EXIT_CODE = 1

# Paths, all anchored at the repository root (as tools.m5_gate anchors its own).
BUILD_COBOTRON = REPO_ROOT / "build" / "cobotron"
WEIGHTS_FILE = REPO_ROOT / "models" / "cobotron" / "weights.bin"
TOKENIZER_FILE = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"
GENC_DIR = REPO_ROOT / "build" / "genc"
GENC_RMSNORM = GENC_DIR / "rmsnorm.c"
GENC_EXCERPT = GENC_DIR / "excerpt.txt"
BENCHMARKS_REPORT = REPO_ROOT / "docs" / "benchmarks.md"

# The two Benchmark_Prompts and the plan's fixed shape.
ACCEPTANCE_LABEL = "Acceptance"
LONG_LABEL = "Long"
KIND_THROUGHPUT = "throughput"
KIND_ACCEPTANCE_CHECK = "acceptance-check"

# The Acceptance_Prompt is the fixture `prompt` (tests/fixtures/acceptance.json).
ACCEPTANCE_PROMPT = "What is the capital of Poland?"

# The Long_Prompt is the fixed, committed, deterministic question from the design
# ("The Long_Prompt (fixed, committed, verified >= 128)"), copied verbatim. Its
# only requirement is that it tokenizes to >= 128 ids once the chat template adds
# the system block and header framing; its *answer* is never checked. The run's
# `cobotron: prompt ids:` line is the floor's measurement (R2.2) -- the text is
# never hand-counted.
LONG_PROMPT = (
    "I am studying the history and geography of Central Europe for an "
    "examination, and I would like a thorough and carefully organized "
    "explanation. Please describe the capital city of Poland in detail: its "
    "name, its location on the Vistula river, the major historical events that "
    "shaped it during the twentieth century, the way the old town was "
    "reconstructed after the Second World War, the principal cultural "
    "institutions and museums a visitor should see, the character of its "
    "neighbourhoods, and the reasons it became the political and economic "
    "centre of the country. Please also compare it briefly with two other "
    "large Polish cities so that I can understand what makes the capital "
    "distinctive."
)

# The one OPENBLAS_NUM_THREADS knob the sweep moves, the repetition count, the
# bounded Decode_Budget, and the Long_Prompt id floor.
HEADLINE_THREADS = 8
SINGLE_THREAD = 1
THROUGHPUT_REPS = 3
DECODE_BUDGET = 8
LONG_PROMPT_MIN_IDS = 128

# The excerpt.txt line prefix that carries the COMP-2 classification, so a full
# `bench` run can read back both the fragment and its classification.
_EXCERPT_CLASS_PREFIX = "COMP-2 COMPUTE classification: "


@dataclass
class PlannedRun:
    """One entry of the fixed ten-run Benchmark plan.

    `prompt_label`/`prompt_text` name the Benchmark_Prompt; `threads` is the
    `OPENBLAS_NUM_THREADS` for the run; `max_tokens` is the Decode_Budget for a
    throughput run and `None` for the unbounded Acceptance_Check; `trace_ids`
    is on only for the Acceptance_Check; `kind` separates throughput runs from
    the correctness check; `rep` is the 1-based repetition index within its
    (prompt, thread) group.
    """

    prompt_label: str
    prompt_text: str
    threads: int
    max_tokens: int | None
    trace_ids: bool
    kind: str
    rep: int


@dataclass
class RunResult:
    """One normal Benchmark_Run's parsed outcome (its TimingLines + throughput)."""

    plan: PlannedRun
    timing: TimingLines
    prefill_tps: float | None
    decode_tps: float | None
    traced_ids: list[int]


def build_run_plan() -> list[PlannedRun]:
    """The fixed set of Benchmark_Runs -- exactly ten -- in execution order.

    Pure and deterministic (unit-tested): Acceptance throughput at
    Headline_Threads x3 and at one thread x3, Long throughput at Headline_Threads
    x3 only (no Long run at any other thread setting), and one unbounded greedy
    `--trace-ids` Acceptance_Check at Headline_Threads (R2.1, R2.3, R2.4, R7.1).
    Throughput runs are greedy (the default, no sampling flag) and bounded by the
    Decode_Budget; the Acceptance_Check is unbounded so it decodes to a stop id
    (R2.5, R2.6).
    """
    plan: list[PlannedRun] = []
    for threads in (HEADLINE_THREADS, SINGLE_THREAD):
        for rep in range(1, THROUGHPUT_REPS + 1):
            plan.append(
                PlannedRun(
                    prompt_label=ACCEPTANCE_LABEL,
                    prompt_text=ACCEPTANCE_PROMPT,
                    threads=threads,
                    max_tokens=DECODE_BUDGET,
                    trace_ids=False,
                    kind=KIND_THROUGHPUT,
                    rep=rep,
                )
            )
    for rep in range(1, THROUGHPUT_REPS + 1):
        plan.append(
            PlannedRun(
                prompt_label=LONG_LABEL,
                prompt_text=LONG_PROMPT,
                threads=HEADLINE_THREADS,
                max_tokens=DECODE_BUDGET,
                trace_ids=False,
                kind=KIND_THROUGHPUT,
                rep=rep,
            )
        )
    plan.append(
        PlannedRun(
            prompt_label=ACCEPTANCE_LABEL,
            prompt_text=ACCEPTANCE_PROMPT,
            threads=HEADLINE_THREADS,
            max_tokens=None,
            trace_ids=True,
            kind=KIND_ACCEPTANCE_CHECK,
            rep=1,
        )
    )
    return plan


def run_args(plan: PlannedRun) -> list[str]:
    """The argv after `build/cobotron` for one PlannedRun (pure; unit-tested).

    `--prompt <text>`, then `--max-tokens <budget>` only for a throughput run,
    then `--trace-ids` only for the Acceptance_Check. Never passes
    `--temperature`/`--top-k`/`--top-p`/`--greedy`: greedy is the runtime default,
    so every run is deterministic under its fixed thread setting. Weights and
    tokenizer are left at their defaults (the committed model files run
    unchanged).
    """
    args = ["--prompt", plan.prompt_text]
    if plan.max_tokens is not None:
        args += ["--max-tokens", str(plan.max_tokens)]
    if plan.trace_ids:
        args.append("--trace-ids")
    return args


def run_env(plan: PlannedRun, base_env: Mapping[str, str] | None = None) -> dict[str, str]:
    """The child environment for one run: `os.environ` copied with one thread knob.

    Copies `base_env` (default `os.environ`) and sets exactly
    `OPENBLAS_NUM_THREADS` to this run's thread count (R2.7), leaving everything
    else untouched. Returns a fresh dict, so the caller's environment is never
    mutated.
    """
    env = dict(os.environ if base_env is None else base_env)
    env["OPENBLAS_NUM_THREADS"] = str(plan.threads)
    return env


def _stderr_tail(stderr_bytes: bytes | bytearray | str, max_lines: int = 10) -> str:
    """The last `max_lines` lines of a run's standard error, for a failure diagnostic."""
    return "\n".join(_lines(stderr_bytes)[-max_lines:])


def format_run_failure(
    plan: PlannedRun,
    returncode: int,
    stderr_bytes: bytes | bytearray | str,
    missing_field: str | None,
) -> str:
    """The diagnostic for a run that exited non-zero or omitted a timing line (R3.6).

    Names the run (prompt label, thread setting, repetition index, kind), the
    exit code, the missing timing field if that was the cause, and the tail of
    the run's standard error.
    """
    reason = (
        f"missing the {missing_field!r} timing line"
        if missing_field is not None
        else f"non-zero exit code {returncode}"
    )
    return (
        f"{PREFIX}: Benchmark_Run failed "
        f"(prompt={plan.prompt_label}, threads={plan.threads}, rep={plan.rep}, "
        f"kind={plan.kind}): {reason}; exit code {returncode}; stderr tail:\n"
        f"{_stderr_tail(stderr_bytes)}"
    )


def execute_run(
    plan: PlannedRun,
    binary: Path,
    *,
    base_env: Mapping[str, str] | None = None,
) -> tuple[RunResult | None, str | None]:
    """Run `build/cobotron` once for `plan`; parse its standard error (I/O).

    One `subprocess.run` of the committed binary with the argv/env above, bytes
    captured separately. A run is normal iff it exits 0 AND all four `cobotron:`
    timing lines parse; otherwise returns `(None, diagnostic)` naming the run
    (R3.1, R3.6). On a normal run, computes this run's Prefill/Decode throughput
    and, for the `--trace-ids` run, collects the traced ids. Throughput runs'
    standard output is read and discarded.
    """
    argv = [str(binary), *run_args(plan)]
    proc = subprocess.run(
        argv,
        capture_output=True,
        cwd=REPO_ROOT,
        env=run_env(plan, base_env),
        check=False,
    )
    timing, missing = parse_timing(proc.stderr)
    if proc.returncode != 0 or timing is None:
        return None, format_run_failure(plan, proc.returncode, proc.stderr, missing)
    result = RunResult(
        plan=plan,
        timing=timing,
        prefill_tps=prefill_tps(timing.prompt_ids, timing.prefill_s),
        decode_tps=decode_tps(timing.emitted_ids, timing.decode_s),
        traced_ids=trace_ids(proc.stderr) if plan.trace_ids else [],
    )
    return result, None


def read_cpu_model() -> str:
    """The CPU `model name` from `/proc/cpuinfo` (first match), `lscpu` as fallback (R5.1)."""
    try:
        with open("/proc/cpuinfo", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("model name"):
                    value = line.partition(":")[2].strip()
                    if value:
                        return value
    except OSError:
        pass
    try:
        out = subprocess.run(
            ["lscpu"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False, text=True
        )
        for line in out.stdout.splitlines():
            if line.strip().startswith("Model name"):
                value = line.partition(":")[2].strip()
                if value:
                    return value
    except OSError:
        pass
    return "unknown CPU"


def read_cobc_version() -> str:
    """The first line of `cobc --version` (R5.2)."""
    try:
        out = subprocess.run(
            ["cobc", "--version"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
            text=True,
        )
    except OSError:
        return "unknown cobc version"
    lines = out.stdout.splitlines()
    return lines[0].strip() if lines else "unknown cobc version"


def environment_record() -> EnvironmentRecord:
    """The Environment_Record recorded with the Benchmark_Report (R5.1, R5.2)."""
    return EnvironmentRecord(cpu_model=read_cpu_model(), cobc_version=read_cobc_version())


def aggregate_stats(results: list[RunResult]) -> list[PromptThreadStats]:
    """Group throughput runs into one PromptThreadStats per (prompt, thread) pair.

    First-seen order is preserved, so the report lists the pairs in the order the
    plan ran them. Each run's (possibly `None`) Prefill/Decode throughput is
    appended to its pair; the medians are derived later by PromptThreadStats.
    """
    order: list[tuple[str, int]] = []
    buckets: dict[tuple[str, int], PromptThreadStats] = {}
    for result in results:
        key = (result.plan.prompt_label, result.plan.threads)
        if key not in buckets:
            buckets[key] = PromptThreadStats(
                prompt_label=result.plan.prompt_label,
                threads=result.plan.threads,
                prefill_tps=[],
                decode_tps=[],
            )
            order.append(key)
        buckets[key].prefill_tps.append(result.prefill_tps)
        buckets[key].decode_tps.append(result.decode_tps)
    return [buckets[key] for key in order]


def _find_stats(
    throughput: list[PromptThreadStats], label: str, threads: int
) -> PromptThreadStats | None:
    """The PromptThreadStats for one (prompt, thread) pair, or `None` if absent."""
    for stats in throughput:
        if stats.prompt_label == label and stats.threads == threads:
            return stats
    return None


def attribution_conclusion(
    prefill_speedup: float | None,
    decode_speedup: float | None,
    headline_threads: int = HEADLINE_THREADS,
) -> str:
    """The Attribution_Conclusion text justified by the per-phase Speedup_Ratio (R7.2, R7.4).

    A prefill ratio near Headline_Threads means the OpenBLAS matrix products
    dominate that phase (it scales with threads); a decode ratio near 1 means the
    single-threaded COBOL scalar float math dominates decode (it does not scale).
    Pure: derives the sentence from the two ratios, so the report's conclusion is
    evidence-based rather than asserted.
    """
    half = headline_threads / 2
    if prefill_speedup is None:
        prefill = "Prefill throughput could not be computed, so its attribution is undetermined."
    elif prefill_speedup >= half:
        prefill = (
            f"Prefill throughput scales about {prefill_speedup:.2f}x from 1 to "
            f"{headline_threads} threads, toward the {headline_threads}-thread ceiling, so the "
            "OpenBLAS matrix products dominate the prefill phase."
        )
    else:
        prefill = (
            f"Prefill throughput scales only about {prefill_speedup:.2f}x from 1 to "
            f"{headline_threads} threads, well short of the {headline_threads}-thread ceiling, so "
            "the single-threaded COBOL scalar float math holds the prefill phase back."
        )
    if decode_speedup is None:
        decode = "Decode throughput could not be computed, so its attribution is undetermined."
    elif decode_speedup <= 1.5:
        decode = (
            f"Decode throughput barely moves ({decode_speedup:.2f}x) between 1 and "
            f"{headline_threads} threads, so the COBOL scalar float math dominates the decode "
            "phase."
        )
    else:
        decode = (
            f"Decode throughput scales about {decode_speedup:.2f}x between 1 and "
            f"{headline_threads} threads, so the OpenBLAS matrix products contribute materially "
            "to decode."
        )
    return f"{prefill} {decode}"


def build_attribution(throughput: list[PromptThreadStats]) -> AttributionRecord:
    """The Thread_Sweep attribution from the Acceptance_Prompt 8-vs-1-thread medians (R7.3)."""
    acc_head = _find_stats(throughput, ACCEPTANCE_LABEL, HEADLINE_THREADS)
    acc_one = _find_stats(throughput, ACCEPTANCE_LABEL, SINGLE_THREAD)
    if acc_head is None or acc_one is None:
        return AttributionRecord(
            prefill_speedup=None,
            decode_speedup=None,
            conclusion=(
                "The Acceptance_Prompt thread sweep is incomplete, so no attribution can be drawn."
            ),
        )
    prefill_sp = speedup(acc_head.prefill_median, acc_one.prefill_median)
    decode_sp = speedup(acc_head.decode_median, acc_one.decode_median)
    return AttributionRecord(
        prefill_speedup=prefill_sp,
        decode_speedup=decode_sp,
        conclusion=attribution_conclusion(prefill_sp, decode_sp),
    )


def write_excerpt(
    fragment: str | None, classification: str | None, path: Path = GENC_EXCERPT
) -> None:
    """Write the selected COMP-2 fragment and its classification under `build/genc/`.

    The classification goes on a marked first line so a full `bench` run can read
    both back; the fragment follows. Creates `build/genc/` if needed and writes
    atomically, so `--genc-only` touches only `build/genc/` (R8.3, R1.5).
    """
    classification_text = classification or COMP2_UNCLASSIFIED
    body = fragment if fragment is not None else ""
    text = f"{_EXCERPT_CLASS_PREFIX}{classification_text}\n\n{body}\n"
    path.parent.mkdir(parents=True, exist_ok=True)
    with atomic_output(path) as handle:
        handle.write(text.encode("utf-8"))


def read_generated_c_excerpt(path: Path = GENC_EXCERPT) -> GeneratedCExcerpt:
    """Read `build/genc/excerpt.txt` back into a GeneratedCExcerpt, degrading gracefully.

    When the file is absent (the `bench-genc` prerequisite has not run) the
    excerpt is empty/unclassified rather than an error. Otherwise the classified
    first line and the fragment that follows are returned (R8.3, R8.4).
    """
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return GeneratedCExcerpt(fragment=None, classification=None)
    lines = text.splitlines()
    classification: str | None = None
    fragment_lines = lines
    if lines and lines[0].startswith(_EXCERPT_CLASS_PREFIX):
        classification = lines[0][len(_EXCERPT_CLASS_PREFIX) :].strip() or None
        fragment_lines = lines[1:]
    fragment = "\n".join(fragment_lines).strip("\n")
    return GeneratedCExcerpt(fragment=fragment or None, classification=classification)


def run_benchmark(
    binary: Path = BUILD_COBOTRON, *, base_env: Mapping[str, str] | None = None
) -> int:
    """Run the full benchmark: the ten runs, the Acceptance_Check, the atomic report.

    Preflight (R1.4), ten Benchmark_Runs with the Long_Prompt >= 128-id floor
    enforced by measurement (R2.2), the Acceptance_Check id compare (R4.2, R4.3,
    R4.4), the throughput medians and the Thread_Sweep attribution (R3.2-R3.4,
    R7.2-R7.4), then the atomic `docs/benchmarks.md` write (R6.1-R6.5). Returns 0
    on a clean finish after printing the final line (R1.6), or the
    Failure_Exit_Code on any failure, leaving a prior report untouched.
    """
    for path in (WEIGHTS_FILE, TOKENIZER_FILE):
        if not path.exists():
            print(f"{PREFIX}: required model file is missing: {path}", file=sys.stderr, flush=True)
            return FAILURE_EXIT_CODE
    if not binary.exists():
        print(f"{PREFIX}: runtime binary is missing: {binary}", file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE

    env_record = environment_record()
    throughput_results: list[RunResult] = []
    acceptance_check: RunResult | None = None

    for planned in build_run_plan():
        result, diagnostic = execute_run(planned, binary, base_env=base_env)
        if result is None:
            print(diagnostic, file=sys.stderr, flush=True)
            return FAILURE_EXIT_CODE
        if planned.prompt_label == LONG_LABEL and result.timing.prompt_ids < LONG_PROMPT_MIN_IDS:
            print(
                f"{PREFIX}: the committed Long_Prompt tokenized to "
                f"{result.timing.prompt_ids} ids, below the {LONG_PROMPT_MIN_IDS}-id floor",
                file=sys.stderr,
                flush=True,
            )
            return FAILURE_EXIT_CODE
        if planned.kind == KIND_ACCEPTANCE_CHECK:
            acceptance_check = result
        else:
            throughput_results.append(result)

    if acceptance_check is None:
        print(f"{PREFIX}: no Acceptance_Check run was executed", file=sys.stderr, flush=True)
        return FAILURE_EXIT_CODE
    observed = acceptance_check.traced_ids
    expected = list(ACCEPTANCE_ANSWER_IDS)
    if not ids_match(observed, expected):
        print(
            f"{PREFIX}: Acceptance_Check ids do not match the fixture answer_ids: "
            f"observed {observed}, expected {expected}",
            file=sys.stderr,
            flush=True,
        )
        return FAILURE_EXIT_CODE
    acceptance = AcceptanceCheckRecord(observed_ids=observed, expected_ids=expected, matched=True)

    throughput = aggregate_stats(throughput_results)
    attribution = build_attribution(throughput)
    excerpt = read_generated_c_excerpt()

    report = build_report(env_record, throughput, attribution, acceptance, excerpt)
    with atomic_output(BENCHMARKS_REPORT) as handle:
        handle.write(report.encode("utf-8"))
    print(f"{PREFIX}: wrote docs/benchmarks.md", flush=True)
    return 0


def run_genc_only() -> int:
    """`--genc-only`: select the COMP-2 fragment from `build/genc/rmsnorm.c` (R8.3).

    Reads the `cobc -C` output the `bench-genc` recipe produced, selects the
    Hot_Program's sum-of-squares COMP-2 `COMPUTE`, writes
    `build/genc/excerpt.txt`, prints the classification, then the deterministic
    final line. Writes only under `build/genc/` and never `docs/benchmarks.md`
    (R8.3, R1.5). A missing `build/genc/rmsnorm.c` is a non-zero exit.
    """
    if not GENC_RMSNORM.exists():
        print(
            f"{GENC_PREFIX}: generated C is missing: {GENC_RMSNORM} (run cobc -C first)",
            file=sys.stderr,
            flush=True,
        )
        return FAILURE_EXIT_CODE
    generated_c = GENC_RMSNORM.read_text(encoding="utf-8", errors="replace")
    fragment, classification = select_comp2_fragment(generated_c)
    write_excerpt(fragment, classification)
    print(
        f"{GENC_PREFIX}: COMP-2 COMPUTE classification: {classification or COMP2_UNCLASSIFIED}",
        flush=True,
    )
    print(f"{GENC_PREFIX}: wrote build/genc/excerpt.txt", flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    """Entry point, the tools.m5_gate shape: parse args, dispatch, return an exit code."""
    if argv is None:
        argv = sys.argv[1:]
    parser = argparse.ArgumentParser(
        prog="tools.bench",
        description="M7a Benchmark_Harness: measure the committed runtime and write the report.",
    )
    parser.add_argument(
        "--genc-only",
        action="store_true",
        help="select the COMP-2 COMPUTE fragment from build/genc/rmsnorm.c only",
    )
    args = parser.parse_args(argv)
    if args.genc_only:
        return run_genc_only()
    return run_benchmark()


if __name__ == "__main__":
    sys.exit(main())
