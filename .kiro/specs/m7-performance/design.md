# Design Document: M7a Performance Measurement

## Overview

M7a builds a repeatable benchmark that measures the existing M6 runtime and
writes the milestone's numbers to `docs/benchmarks.md`. It adds **no runtime
program and changes no model code**: every `cobol/` source, the converted
`weights.bin`/`tokenizer.bin`, and `build/cobotron` stay byte-for-byte
unchanged. The benchmark only runs the committed binary, reads the four
`cobotron:` timing lines it already prints, computes throughput, attributes the
runtime between OpenBLAS and the COBOL float math, and captures what a COMP-2
arithmetic statement becomes in GnuCOBOL's generated C.

Scope of new and changed artifacts:

- **New** `tools/bench.py` (module `tools.bench`): the Benchmark_Harness. A
  Python 3.12 offline-tooling script, the same kind as `tools/m5_gate.py`,
  invoked only through `make`. It spawns `build/cobotron` as a subprocess,
  parses its standard error, computes the throughput and Speedup_Ratio numbers,
  confirms the Acceptance_Check, extracts the Generated_C_Excerpt, and writes
  the Benchmark_Report atomically.
- **New** `docs/benchmarks.md` (the Benchmark_Report): written by the harness,
  the M7 gate artifact.
- **Makefile**: two new `.PHONY` targets, `bench` (runs the harness) and
  `bench-genc` (emits the generated C for the Hot_Program and the excerpt the
  report embeds), both listed in `make help`, both kept out of `test` and every
  per-task target.

Nothing about the harness touches the FFI boundary: it is Python, it calls no C
library, and it does no model arithmetic. All floating-point math still runs in
COBOL through `build/cobotron`; the harness is a stopwatch and a report writer.

The milestone gate (`roadmap.md`): "a benchmark script and numbers in
`docs/benchmarks.md`." This design delivers exactly that for **M7a, the
measure-and-investigate phase**. The M7 optimization increment (any change that
makes a `cobol/` program run faster) is deferred and out of scope here; it is
added to this same `m7-performance` spec once these measurements exist.

### Research findings that shape the design

Settled in the cited artifacts; load-bearing for the interfaces below.

- **The runtime already measures and reports everything M7a consumes.** On a
  normal finish `build/cobotron` writes exactly four lines to standard error,
  each prefixed `cobotron:` (`docs/cli.md`, M6 Requirement 12, and the M6 gate
  `tests/integration/m6-gate.sh`): `cobotron: prompt ids: N`, `cobotron:
  emitted ids: N`, `cobotron: prefill seconds: S`, `cobotron: decode seconds:
  S`. The two durations are the monotonic-clock wall time of the prefill phase
  and the decode loop. The harness parses these four lines and needs nothing
  else to compute throughput — it adds no timing of its own, so it measures the
  COBOL phase boundaries, not Python process start-up.
- **The two streams are cleanly separable.** Standard output is exactly the
  decoded answer bytes, with no separator and no trailing newline; diagnostics,
  the four timing lines, and the `--trace-ids` ids all go to standard error. A
  line of pure digits on standard error is therefore always a traced token id,
  never a count or timing line (the `cobotron:` prefix disambiguates). The M6
  gate's `traced_ids()` helper greps `^[0-9]+$` on stderr for exactly this
  reason; the harness reuses that rule.
- **Greedy decoding is deterministic under a fixed thread setting.** M5 proved
  the forward pass is bit-identical for a fixed `OPENBLAS_NUM_THREADS`, and the
  M6 gate relies on it. So a greedy run of a fixed prompt at a fixed thread
  count decodes an identical token sequence on every repetition, which makes the
  repetitions' throughput numbers comparable rather than a moving target. The
  benchmark runs every throughput Benchmark_Run greedily (the runtime default,
  `docs/cli.md`).
- **`OPENBLAS_NUM_THREADS` is the one knob that separates BLAS from COBOL.** The
  weight-matrix products (`sgemv_` through `cobol/blas.cob`) scale with the
  thread count; the scalar float math in `cobol/rmsnorm.cob`, `cobol/rope.cob`,
  `cobol/attention.cob`, and `cobol/ffn.cob` is single-threaded regardless. So
  the Acceptance_Prompt run at one thread versus at eight threads isolates the
  BLAS-parallel fraction from the COBOL-serial fraction. This is a non-invasive
  attribution — no profiler, no `perf`, no sudo, no extra tooling — which is
  exactly why it is the method chosen (see Design Decisions).
- **GnuCOBOL can translate to C without assembling it.** `cobc -C
  cobol/rmsnorm.cob` emits the generated C, interleaved with `/* Line: N ... */`
  comments that carry the originating source line, so a specific COMP-2 `COMPUTE`
  can be located and its generated C copied verbatim. `cobol/rmsnorm.cob`
  carries representative COMP-2 `COMPUTE` statements — the sum-of-squares
  accumulation `COMPUTE RN-SS = RN-SS + (RN-IN-EL(RN-I) * RN-IN-EL(RN-I))` and
  the gain `COMPUTE RN-GAIN = 1 / FUNCTION SQRT((RN-SS / 2048) + RN-EPS)` — so it
  is the Hot_Program M7a inspects.
- **Atomic report writing already has a helper.** `tools/atomic.py`'s
  `atomic_output(path)` writes through a `.<name>.tmp-<pid>` file in the
  destination directory and renames onto the final name only after a clean
  flush/fsync, unlinking the temp and leaving the final name untouched on any
  exception. The harness writes `docs/benchmarks.md` through it, so a benchmark
  that cannot finish never clobbers a prior report (R6.5).

## Architecture

`make bench` is the single entry point. It brings `build/cobotron` up to date
(a real prerequisite, so only changed COBOL recompiles and nothing rebuilds when
sources are unchanged), then runs `.venv/bin/python -m tools.bench`. The harness
orchestrates a fixed set of subprocess runs of the unchanged runtime, parses
their standard error, and writes the report. No step runs `python` directly: the
developer types `make bench`, the target invokes `$(PY)`, exactly as every M1–M6
Python tool is invoked (`make convert`, `make inspect-weights`, the `test-m*`
gates). This satisfies the steering rule that every approved command is a `make`
command while keeping the orchestration in Python, where spawning a process and
parsing text belongs — and it is not inference, since the harness performs no
model arithmetic.

```mermaid
flowchart TD
    MK["make bench"] --> DEP["prereq: build/cobotron up to date"]
    DEP --> H["$(PY) -m tools.bench  (Benchmark_Harness)"]
    MKG["make bench-genc"] --> GC["cobc -C cobol/rmsnorm.cob\n-> build/genc/rmsnorm.c"]
    GC --> EX["harness: select COMP-2 COMPUTE fragment\n-> build/genc/excerpt.txt"]
    H --> ENV["Environment_Record\n(/proc/cpuinfo, cobc --version)"]
    H --> RUNS["drive build/cobotron per Benchmark_Run"]
    subgraph perrun [one Benchmark_Run]
        SETENV["set OPENBLAS_NUM_THREADS=t in child env"] --> SPAWN
        SPAWN["subprocess.run(build/cobotron ... )"] --> SPLIT
        SPLIT["stdout = answer bytes\nstderr = timing + trace ids"] --> PARSE
        PARSE["parse 4 cobotron: Timing_Lines\n+ bare-digit trace ids"]
    end
    RUNS --> perrun
    perrun --> TPUT["Prefill/Decode throughput\nmedian across reps"]
    RUNS --> SWEEP["Thread_Sweep (acceptance: 1 vs 8)\nSpeedup_Ratio + Attribution"]
    RUNS --> AC["Acceptance_Check\ntrace ids == [791,6864,315,28702,374,73276,13]"]
    H --> EXREAD["read build/genc/excerpt.txt"]
    TPUT & SWEEP & AC & ENV & EXREAD --> WR["atomic_output(docs/benchmarks.md)"]
    WR --> REP["Benchmark_Report"]
```

### Files added in M7a

```text
tools/bench.py              Benchmark_Harness (module tools.bench), invoked by make bench / make bench-genc
docs/benchmarks.md          Benchmark_Report, written by the harness (the M7 gate artifact)
tests/python/test_bench.py  unit tests for the pure harness logic (parsing, median, throughput, id compare, excerpt select)
build/genc/rmsnorm.c        generated C from `cobc -C` (git-ignored; never committed)
build/genc/excerpt.txt      the selected COMP-2 COMPUTE fragment + classification (git-ignored)
```

Edited additively: the `Makefile` only (two new `.PHONY` targets and their help
lines). No `cobol/` source, no copybook, no converted model file, and no
existing test is touched.

### Why Python under `tools/`, invoked through `make` (language decision)

The harness is orchestration and reporting: spawn a subprocess, set an
environment variable, read two text streams, compute a median, compare an id
list, extract a C fragment, write Markdown. None of that is model arithmetic, so
it stays outside COBOL by the same boundary M1–M6 drew: COBOL does the model
work, Python does the offline tooling (download, convert, oracle, gates,
fixtures). A shell script could spawn the runs, but the parsing (four prefixed
lines, bare-digit ids), the median-across-repetitions, the zero-duration
handling, the id-list comparison, and the atomic Markdown write are far cleaner
and better-tested in Python, and `tools/atomic.py` already provides the
safe-write primitive. The steering rule "never run `python` directly, always via
`make`" is honored because `bench`/`bench-genc` are the only entry points and
they invoke `$(PY)`; the harness never requires the developer to call the
interpreter. This mirrors `tools/m5_gate.py` exactly (a Python gate that runs a
COBOL binary and compares its output), so it fits the established convention
rather than introducing a new one.

### How the harness drives `build/cobotron`

Every Benchmark_Run is one `subprocess.run` of the committed binary with
`stdout=PIPE`, `stderr=PIPE` (captured separately), `text=False` (bytes, since
stdout is raw decoded answer bytes), and a child environment that is
`os.environ` copied with `OPENBLAS_NUM_THREADS` set to the single explicit value
for that run (R2.7). The binary path is `build/cobotron`, weights/tokenizer left
at their defaults (`models/cobotron/weights.bin`, `.../tokenizer.bin`), so the
run exercises the committed model files unchanged (R1.3).

Exact flags per run group:

| Run group | argv (after `build/cobotron`) | Mode | Why |
| --- | --- | --- | --- |
| Acceptance throughput | `--prompt "<Acceptance_Prompt>" --max-tokens 8` | greedy (default) | prefill 42 ids, bounded decode; `--greedy` is the default so no sampling flag is passed (R2.5, R2.6) |
| Long throughput | `--prompt "<Long_Prompt>" --max-tokens 8` | greedy (default) | prefill ≥128 ids, bounded decode (R2.5, R2.6) |
| Acceptance_Check | `--prompt "<Acceptance_Prompt>" --trace-ids` | greedy (default) | unbounded greedy to the stop id; `--trace-ids` emits the ids to stderr for the correctness compare (R4.1) |

`--max-tokens` is omitted for the Acceptance_Check so it decodes to the stop id
(the fixture answer is 7 tokens, then a stop id that ends the run without being
emitted); it is present and small for every throughput run so decode cost is a
few tokens, not an unbounded generation (the Decode_Budget decision). The
harness passes **no** `--temperature`/`--top-k`/`--top-p`, so every run is
greedy and deterministic under its fixed thread setting (R2.4-equivalent / M5
determinism).

### Parsing one run's standard error

The four timing lines and the trace ids all arrive on standard error. The
harness splits stderr into lines and classifies each:

- A line matching `^cobotron: prompt ids: (\d+)$` → Prompt_Ids count.
- `^cobotron: emitted ids: (\d+)$` → emitted-ids count.
- `^cobotron: prefill seconds: (<number>)$` → prefill seconds (a decimal).
- `^cobotron: decode seconds: (<number>)$` → decode seconds (a decimal).
- A line matching `^[0-9]+$` (no prefix) → one traced token id, kept in order
  (only present when `--trace-ids` is given, i.e. the Acceptance_Check).
- Anything else (diagnostics, `--help` text) → ignored for parsing, but kept for
  the failure diagnostic.

A run is "normal" when its exit code is 0 **and** all four `cobotron:` lines were
found. If the exit code is non-zero or any of the four lines is missing, the
harness writes a diagnostic naming the failed run (its prompt label, thread
setting, repetition index, exit code, and the tail of its stderr) and terminates
with the Failure_Exit_Code, writing no report over a prior one (R3.6, R6.5).
Standard output (the answer bytes) is not needed for any throughput computation;
it is read and discarded for the throughput runs and is not used by the
Acceptance_Check either, which reads ids from stderr (R4.1).

## Components and Interfaces

`tools/bench.py` is one module with a thin `main()` and a set of
side-effect-free helpers the unit test drives directly. The subprocess-spawning
and file-writing live in `main()`/runner helpers the unit test never triggers;
the parsing, median, throughput, id-comparison, and excerpt-selection logic are
pure functions, matching the `tools/m5_gate.py` split (pure logic unit-tested,
I/O in `main`).

### Pure helpers (unit-tested)

| Function | Signature (conceptual) | Behavior |
| --- | --- | --- |
| `parse_timing(stderr_bytes)` | bytes → `TimingLines \| None` | returns the four counts/durations, or `None` with the missing field named when any `cobotron:` line is absent (R3.1) |
| `trace_ids(stderr_bytes)` | bytes → `list[int]` | the bare-digit lines in order (R4.1) |
| `prefill_tps(prompt_ids, prefill_s)` | → `float \| None` | `prompt_ids / prefill_s`, or `None` when `prefill_s == 0` (R3.2, R3.5) |
| `decode_tps(emitted_ids, decode_s)` | → `float \| None` | `emitted_ids / decode_s`, or `None` when `decode_s == 0` (R3.3, R3.5) |
| `median(values)` | `list[float\|None]` → `float \| None` | median of the computed (non-`None`) values; `None` when none are computable (R3.4) |
| `speedup(tps_head, tps_one)` | → `float \| None` | `tps_head / tps_one`, `None` if either is missing/zero (R7.3) |
| `select_comp2_fragment(generated_c)` | str → `(fragment, classification)` | the C emitted for the chosen COMP-2 `COMPUTE`, plus whether it is inline C `double` ops or `cob_decimal_*` runtime calls (R8.3, R8.4) |
| `ids_match(observed, expected)` | → `bool` | exact ordered equality against `[791, 6864, 315, 28702, 374, 73276, 13]` (R4.2) |

### Runner and report (`main()` / I/O helpers)

1. **Preflight.** Resolve `build/cobotron`; check `models/cobotron/weights.bin`
   and `.../tokenizer.bin` exist. If either is missing, write a diagnostic that
   names the missing file and exit non-zero (R1.4). Collect the
   Environment_Record: the CPU `model name` from `/proc/cpuinfo` (first match;
   `lscpu` as a fallback), and the first line of `cobc --version` (R5.1, R5.2).
2. **Thread_Sweep + Acceptance throughput.** Run the Acceptance_Prompt
   throughput group at `OPENBLAS_NUM_THREADS = 8` ×3 and at `= 1` ×3. The
   8-thread repetitions are both the Acceptance_Prompt headline throughput and
   the 8-thread point of the Thread_Sweep; the 1-thread repetitions are the
   1-thread point (R2.3, R7.1).
3. **Long throughput.** Run the Long_Prompt throughput group at
   `OPENBLAS_NUM_THREADS = 8` ×3 only; no 1-thread Long_Prompt run (R2.4).
4. **Acceptance_Check.** One greedy, unbounded, `--trace-ids` run of the
   Acceptance_Prompt at `OPENBLAS_NUM_THREADS = 8`; compare the traced ids to
   the fixture `answer_ids`. On mismatch, write a diagnostic with observed and
   expected ids and exit non-zero (R4.2, R4.3); on match, record that the
   measured runtime reproduces the fixture answer ids (R4.4).
5. **Generated-C excerpt.** Read `build/genc/excerpt.txt` (produced by the
   `bench-genc` prerequisite); embed the fragment and its classification
   (R8.3, R8.4).
6. **Report.** Assemble the Markdown and write it to `docs/benchmarks.md`
   through `atomic_output` (R6.1, R6.2, R6.4, R6.5). On a clean finish, exit 0
   (R1.6).

The first-position Prompt_Ids count the harness reads from the Acceptance_Prompt
run should be 42 and from the Long_Prompt run ≥128; the harness asserts the
Long_Prompt count is ≥128 from its Timing_Line and fails fast if the committed
Long_Prompt text ever tokenizes shorter (R2.2), so the ≥128 guarantee is
verified at run time rather than assumed.

### The Long_Prompt (fixed, committed, verified ≥128)

The Long_Prompt is a single fixed string constant in `tools/bench.py`, so it is
deterministic and committed. It is a long, multi-clause factual question chosen
to tokenize well past the 128-id floor once the chat template adds the system
block and header framing (the Acceptance_Prompt's framing alone is 35 of its 42
ids, so the question body must contribute ≥93 ids):

> "I am studying the history and geography of Central Europe for an examination,
> and I would like a thorough and carefully organized explanation. Please
> describe the capital city of Poland in detail: its name, its location on the
> Vistula river, the major historical events that shaped it during the twentieth
> century, the way the old town was reconstructed after the Second World War,
> the principal cultural institutions and museums a visitor should see, the
> character of its neighbourhoods, and the reasons it became the political and
> economic centre of the country. Please also compare it briefly with two other
> large Polish cities so that I can understand what makes the capital
> distinctive."

This body is ~115 words and tokenizes to well over 93 ids, so the full prompt is
comfortably ≥128 ids. Because correctness of the Long_Prompt's **answer** is
never checked (only the Acceptance_Prompt's answer is compared to the fixture),
the text need only be a valid, long, deterministic question. The harness reads
the actual Prompt_Ids count from the run's `cobotron: prompt ids:` line and
aborts with a clear diagnostic if it is below 128 (R2.2), so the floor is
enforced by measurement, not by a hand-count that could drift if the tokenizer
changed.

### Makefile targets

```make
.PHONY: ... bench bench-genc

GENC_DIR := build/genc

bench: build/cobotron bench-genc ## Run the full benchmark; write docs/benchmarks.md (slow: ~2h, checkpoint only)
	@$(PY) -m tools.bench

bench-genc: ## Emit cobc -C for cobol/rmsnorm.cob and select the COMP-2 COMPUTE excerpt (no committed C)
	@mkdir -p $(GENC_DIR)
	$(COBC) -C -I cobol/copy -o $(GENC_DIR)/rmsnorm.c cobol/rmsnorm.cob
	@$(PY) -m tools.bench --genc-only
```

- `bench` depends on `build/cobotron` (brought up to date first, recompiling
  only changed COBOL — R1.2) and on `bench-genc` (so the generated C and the
  excerpt exist before the report is assembled). It then runs the full harness,
  which performs all Benchmark_Runs and writes the report.
- `bench-genc` runs `cobc -C` on the Hot_Program into the git-ignored
  `build/genc/` (R8.1, R8.2 — no `.c` is ever added to the repository), then
  runs the harness in `--genc-only` mode, which reads `build/genc/rmsnorm.c`,
  selects the COMP-2 `COMPUTE` fragment, writes `build/genc/excerpt.txt`, and
  prints the classification to standard output for a quick look. Run alone,
  `bench-genc` refreshes only `build/genc/*` and does **not** write
  `docs/benchmarks.md`; the report is (over)written only by a full `bench`.
- Both are `.PHONY`, both appear in `make help` with a one-line description
  (R9.3), and neither is a prerequisite of `test` or any `test-m*`/per-task
  target, so `make test` stays fast and the slow benchmark runs only when asked
  (R9.1, R9.2).

`cobc -C` here reuses the project include flag `-I cobol/copy` so the COPY lines
resolve, and `-o build/genc/rmsnorm.c` directs the generated C under `build/`.
(`cobc -C` translates COBOL to C without assembling or linking it; the `-o` path
names where the `.c` lands.)

## Data Models

### TimingLines (one parsed run)

```python
@dataclass
class TimingLines:
    prompt_ids: int      # cobotron: prompt ids: N
    emitted_ids: int     # cobotron: emitted ids: N
    prefill_s: float     # cobotron: prefill seconds: S
    decode_s: float      # cobotron: decode seconds: S
```

### RunResult / PromptThreadStats

Each Benchmark_Run yields a `RunResult` (its `TimingLines`, the per-run
`prefill_tps`/`decode_tps`, each possibly `None` for a zero duration). The
repetitions for one (prompt, thread) pair aggregate into a `PromptThreadStats`
holding the per-repetition throughputs and their medians (R3.4). A `None`
(zero-duration) repetition is recorded as "not computed" and excluded from the
median; the remaining runs still proceed (R3.5).

### The exact set of Benchmark_Runs (narrowed scope)

| # | Prompt | `OPENBLAS_NUM_THREADS` | Reps | `--max-tokens` | `--trace-ids` | Feeds report section |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Acceptance | 8 | 3 | 8 | no | Throughput table (acceptance headline) **and** Thread_Sweep 8-thread point |
| 2 | Acceptance | 1 | 3 | 8 | no | Thread_Sweep 1-thread point + Speedup_Ratio |
| 3 | Long | 8 | 3 | 8 | no | Throughput table (long-prompt headline) |
| 4 | Acceptance | 8 | 1 | — (to stop id) | yes | Acceptance_Check correctness record |

Ten runtime invocations in all (3 + 3 + 3 + 1). Group 1 does double duty: its
three 8-thread acceptance repetitions are the acceptance headline throughput and
the 8-thread end of the Thread_Sweep, so no separate 8-thread acceptance run is
needed. The Long_Prompt never runs at one thread: the acceptance-prompt sweep
already supplies the BLAS-vs-COBOL attribution, and the 128-id prefill at one
thread is the single most expensive thing M7a could do and buys nothing the
attribution needs (see Design Decisions and the wall-time estimate).

### Throughput, median, and zero-duration rules

For a run with Prompt_Ids `P`, emitted-ids `E`, prefill seconds `Tp`, decode
seconds `Td`:

- `Prefill_Throughput = P / Tp` tokens/s, recorded as "not computed" when
  `Tp == 0` (R3.2, R3.5).
- `Decode_Throughput = E / Td` tokens/s, recorded as "not computed" when
  `Td == 0` (R3.3, R3.5).
- The reported value for a (prompt, thread) pair is the **median** of its ≥3
  repetitions' throughputs, with each repetition's value also recorded (R3.4).
  Median over an even count averages the two central values; a pair with no
  computable repetition reports "not computed" for that phase.
- `Speedup_Ratio` (per phase) = median Acceptance_Prompt throughput at
  Headline_Threads ÷ median at one thread (R7.3). A ratio near 1 means the phase
  does not scale with threads (COBOL-serial-bound); a ratio approaching 8 means
  it scales with the OpenBLAS products.

### Acceptance_Check comparison

The Acceptance_Check run's traced ids (bare-digit stderr lines, in order) are
compared for exact ordered equality with the fixture `answer_ids`
`[791, 6864, 315, 28702, 374, 73276, 13]` (`tests/fixtures/acceptance.json`,
read as a fixed literal, never edited to pass — correctness is numeric, the
fixture is ground truth). Equal → record "the measured runtime reproduces the
acceptance answer ids" (R4.4). Unequal → diagnostic with both id lists, exit
non-zero, no report written over a prior one (R4.3, R6.5).

### Benchmark_Report structure (`docs/benchmarks.md`)

The harness writes these sections in order (R6.3):

1. **Environment** — the Environment_Record: CPU model string, `cobc --version`
   first line, and a note that each throughput table and the sweep state the
   `OPENBLAS_NUM_THREADS` in effect for that measurement (R5.1–R5.4).
2. **Throughput** — one table per prompt. The Acceptance_Prompt table lists, for
   each of 1 and 8 threads, the per-repetition Prefill_Throughput and
   Decode_Throughput and their medians. The Long_Prompt table lists the
   8-thread repetitions and medians. Each row states its thread setting (R3.4,
   R5.3).
3. **Thread sweep and attribution** — the Acceptance_Prompt Prefill_Throughput
   and Decode_Throughput at 1 and 8 threads, the per-phase Speedup_Ratio, and
   the Attribution_Conclusion naming whether the OpenBLAS matrix products or the
   COBOL scalar float math dominates, justified by the Speedup_Ratio values
   (R7.2, R7.4).
4. **Acceptance check** — the recorded statement that the traced ids equal the
   fixture `answer_ids` (R4.4).
5. **Generated C for a COMP-2 COMPUTE** — the Generated_C_Excerpt (the C emitted
   for the chosen `cobol/rmsnorm.cob` COMP-2 `COMPUTE`) and the one-line
   classification: whether the arithmetic is inline C `double` operations or
   GnuCOBOL decimal runtime-library calls, as evidence for whether the COBOL
   float math is slow (R8.3, R8.4).
6. **Estimated vs actual** — a short note that the measured numbers above
   supersede the design's wall-time estimate (below), closing the loop for the
   reader.

The file is written whole, through `atomic_output`, so it exists with complete
content or keeps its previous content; a partial run never leaves a half-written
report (R6.1, R6.2, R6.4, R6.5).

## Error Handling

The harness fails closed: any condition that would make a number untrustworthy
stops the run with a non-zero exit and no report written over a prior one.

| Condition | Handling | Requirement |
| --- | --- | --- |
| `weights.bin` or `tokenizer.bin` missing | diagnostic naming the missing file; exit non-zero before any run | R1.4 |
| A Benchmark_Run exits non-zero or omits any of the four `cobotron:` lines | diagnostic naming the run (prompt label, thread setting, rep index, exit code, stderr tail); exit non-zero | R3.6 |
| A run's prefill or decode seconds is zero | that phase recorded "not computed"; remaining runs continue | R3.5 |
| Long_Prompt `prompt ids` < 128 | diagnostic that the committed Long_Prompt tokenizes short; exit non-zero | R2.2 |
| Acceptance_Check traced ids ≠ fixture `answer_ids` | diagnostic with observed and expected ids; exit non-zero | R4.3 |
| Report cannot be fully assembled/written | `atomic_output` leaves any prior `docs/benchmarks.md` untouched (temp file unlinked) | R6.5 |
| `cobc -C` fails or `build/genc/rmsnorm.c` absent | `bench-genc` recipe fails (non-zero `cobc`), aborting `bench` before the report | R8.1 |

The harness never edits a `cobol/` source, the model files, a fixture, or a
tolerance to make a measurement succeed (R1.3; `workflow.md`: the reference is
ground truth). A disagreement between the Acceptance_Check ids and the fixture is
a runtime defect to investigate, not a fixture to adjust.

## Testing Strategy

**Property-based testing does not apply to this feature, so there is no
Correctness Properties section.** The harness is measurement orchestration: it
spawns an external process, reads two text streams, computes a median and a
ratio, compares an id list, and writes a Markdown file. Under the workflow's own
guidance this is the "external dependencies / side-effect-only / report
generation" category for which PBT is explicitly inappropriate — there is no
pure function over a large input space whose "for all inputs, property P holds"
claim would find bugs that 2–3 chosen examples miss. The one arguably-pure core
(throughput `= count / seconds`, the median, the id-list equality, the stderr
parse) is trivial and is covered exhaustively by example and edge-case unit
tests; running it 100 times on random floats would add iterations, not coverage.
So the strategy is example-based unit tests for the pure logic plus one
end-to-end smoke check, matching how the non-arithmetic parts of M5/M6 (the
gates, the CLI) were tested.

### Unit tests (`tests/python/test_bench.py`, run via `make t`)

Side-effect-free, no model run, well under a second — driving the pure helpers:

- **Timing parse** — a well-formed four-line stderr block parses to the right
  counts and durations; a block missing any one `cobotron:` line returns `None`
  with that field named; extra non-matching lines are ignored (R3.1, R3.6).
- **Trace ids** — bare-digit stderr lines are returned in order, and `cobotron:`
  lines (including ones ending in digits) are never mistaken for ids (R4.1).
- **Throughput + zero-duration** — `P/Tp` and `E/Td` for representative values;
  `Tp == 0` and `Td == 0` each yield "not computed" rather than raising
  (R3.2, R3.3, R3.5).
- **Median** — odd and even repetition counts, a pair with one not-computed
  repetition, a pair with all not-computed (R3.4, R3.5).
- **Speedup_Ratio** — a scaling phase (ratio ≈ 8) and a non-scaling phase
  (ratio ≈ 1); a missing/zero operand yields `None` (R7.3).
- **Acceptance id compare** — exact match passes; a reordered, truncated, or
  altered id list fails (R4.2).
- **COMP-2 fragment select** — given a captured `cobc -C` sample, the selector
  returns the fragment for the sum-of-squares `COMPUTE` and classifies it
  (inline `double` vs `cob_decimal_*`) correctly (R8.3, R8.4).
- **Report assembly** — given fabricated stats, the Markdown contains the
  required sections and the per-measurement thread settings (R5.3, R6.3).

- **Command:** `make t T=tests/python/test_bench.py` — **expected last line:**
  `BENCH TESTS: all passed` (exit 0).

### End-to-end (the `bench` run itself, checkpoint only)

`make bench` is the integration test and the gate artifact in one: it runs the
real binary ten times, and the Acceptance_Check inside it is the end-to-end
correctness assertion (the traced ids must equal the fixture answer, or the run
fails). Because the full run is a ~2-hour checkpoint cost (next section), it is
**not** wired into `make test` or any per-task target (R9.1, R9.2); it is run
once to produce `docs/benchmarks.md` at the M7a checkpoint/gate. The fast unit
tests above are the per-task feedback loop.

## Estimated wall time of `make bench`

The user decides before running whether this is a 30-minute job or a multi-hour
one, so the estimate is explicit and honest. It is built from stated per-token
cost assumptions, each grounded in the M5 measurements; the **measured** numbers
the run prints will replace these, and the report records the actual total.

**Assumptions (stated so the reader can re-scale them):**

- **A1 — prefill position at 8 threads ≈ 8 s.** The M5 full gate ran 42 positions
  in ~6–9 min (M5 design, "Transcendental functions"), i.e. ~8–13 s/position,
  dominated by the position-independent SiLU cost of 16 layers × 8192 channels ×
  one `FUNCTION EXP` ≈ 6.5 s/position. 8 s is the low, round figure.
- **A2 — prefill position at 1 thread ≈ 16 s.** The user's note that single-thread
  prefill is much slower than 8-thread; assume ≈2×. The true factor is exactly
  what the Thread_Sweep measures, so this is the estimate's largest uncertainty.
- **A3 — decode token ≈ one prefill position at the current length.** Each
  emitted token is one forward pass, so ≈8 s (8 threads) / ≈16 s (1 thread).
- **A4 — per-process fixed overhead ≈ 15 s.** The once-per-run RoPE table build
  (~10 s, M5) plus weight mmap/validate (~5 s).
- **A5 — Decode_Budget = 8 tokens.** The Acceptance_Prompt greedily stops at 7
  (the fixture answer) before reaching 8; the Long_Prompt decodes the full 8.

Per-run cost `= overhead + prefill_positions × t_prefill + decode_tokens ×
t_decode`:

| Run group | Arithmetic | Per rep | Reps | Subtotal |
| --- | --- | --- | --- | --- |
| Acceptance, 8 threads | 15 + 42×8 + 7×8 | ≈ 407 s (6.8 min) | 3 | ≈ 20.4 min |
| Acceptance, 1 thread | 15 + 42×16 + 7×16 | ≈ 799 s (13.3 min) | 3 | ≈ 40.0 min |
| Long, 8 threads | 15 + 128×8 + 8×8 | ≈ 1103 s (18.4 min) | 3 | ≈ 55.2 min |
| Acceptance_Check, 8 threads | 15 + 42×8 + 7×8 | ≈ 407 s (6.8 min) | 1 | ≈ 6.8 min |
| **Total** | | | | **≈ 122 min (~2 h)** |

**Plainly: `make bench` is about a two-hour run — call it 1.5 to 2.5 hours.** It
is not a 30-minute job. The uncertainty is mostly A2 (the 1-thread factor) and
the softmax growth at the Long_Prompt's length: the attention softmax does
`(position+1) × 32 heads × 16 layers` `FUNCTION EXP` calls, so the back half of a
128-id prefill costs more per position than the flat 8 s in A1, which can push
the Long_Prompt reps and the overall total toward the upper end.

**What dominates:** the three Long_Prompt 8-thread prefills (~55 min) and the
three single-thread Acceptance prefills (~40 min) are together ~95 min of the
~122 min — roughly 78% of the wall time. The 8-thread acceptance work (group 1
plus the Acceptance_Check, ~27 min) is the rest. This is precisely why the scope
was narrowed: dropping a 1-thread Long_Prompt run (which at A2 would add
≈ 3 × (15 + 128×16 + 8×16) ≈ 108 min, nearly doubling the total) removes the
single most expensive thing the benchmark could do, while the Acceptance_Prompt
sweep still delivers the full BLAS-vs-COBOL attribution. Because it is a
~2-hour cost, `make bench` is a checkpoint/gate target only, never a per-task or
`make test` step (R9.1, R9.2).

## Design Decisions and Rationale

- **The Thread_Sweep is a non-invasive attribution, not a profiler, and runs on
  the Acceptance_Prompt only.** Its one purpose is to split the runtime between
  the OpenBLAS matrix products (which scale with `OPENBLAS_NUM_THREADS`) and the
  COBOL scalar float math (which does not): a per-phase Speedup_Ratio near 1
  means COBOL-serial math dominates, a ratio toward 8 means the BLAS products
  do. Three alternatives were rejected. A sampling profiler (`perf`) needs sudo
  and tooling the project deliberately avoids. Source instrumentation would
  change the `cobol/` programs M7a is required to leave untouched. And the
  `cobc -C` evidence (next decision) already shows directly how COMP-2
  arithmetic is compiled — the mechanistic "why" — so the sweep only has to
  confirm the split at the whole-program level, which two thread settings on one
  prompt do. Pinning it to the Acceptance_Prompt (not the Long_Prompt) keeps the
  attribution cheap: the 42-id prefill at one thread is affordable, whereas the
  128-id prefill at one thread is the most expensive run imaginable and adds no
  attribution the short prompt does not already give. *Trade-off:* the sweep
  reports a whole-phase split, not a per-operator breakdown; the generated-C
  inspection supplies the per-statement mechanism, and a finer breakdown is left
  to the M7 optimization increment if the numbers warrant it.

- **`cobc -C` on `cobol/rmsnorm.cob` is the direct evidence for "COBOL float math
  is slow."** Translating one Hot_Program to C and reading what a COMP-2
  `COMPUTE` becomes answers the mechanistic question the thread sweep cannot:
  whether `RN-SS = RN-SS + RN-IN(i)²` compiles to a couple of inline C `double`
  operations or to GnuCOBOL decimal runtime-library calls (`cob_decimal_*`). The
  M5 milestone already found the transcendental intrinsics routing through
  GnuCOBOL's arbitrary-precision decimal engine rather than libm (~50 µs per
  `FUNCTION EXP`), and the expectation here is that even a plain COMP-2 multiply
  and add lower to the same decimal runtime — which, if the generated C confirms
  it, is the concrete reason the serial COBOL float math is slow. The report
  records whatever the generated C actually shows (R8.4), so the conclusion is
  evidence-based, not assumed. No C is committed: the generated `.c` lives only
  under the git-ignored `build/genc/` (R8.2), consistent with the project's
  no-C-source rule and checked by the existing FFI audit.

- **Decode is bounded by a small Decode_Budget for every throughput run.** The
  throughput runs exist to measure tokens/second, not to generate full answers,
  so `--max-tokens 8` caps decode at a few tokens and keeps each run from
  spending minutes in an unbounded generation. Greedy determinism means the
  bounded decode is identical across repetitions. The one unbounded greedy run
  is the Acceptance_Check, and it stops at the fixture's stop id after only ~7
  emitted tokens, so even it is cheap in decode. This is what keeps the decode
  side of the estimate to tens of seconds per run instead of the ~4 min a
  default 1800-token budget would cost at ~8 s/token.

- **Python harness through `make`, no new runtime program.** Measuring is
  offline tooling, not inference, so it belongs in `tools/` beside the other
  Python tools and is reached only through `make bench`/`make bench-genc`, never
  by invoking the interpreter directly. Writing it in COBOL would put process
  spawning, text parsing, and Markdown generation into the language that does
  the model math, for no benefit; the firm boundary is that COBOL does the model
  work and the harness only times and reports it. `tools/atomic.py` already
  provides the safe temp-then-rename write, so the no-clobber requirement reuses
  proven code.

- **Boundary to later work.** M7a is measurement only. The **M7 optimization
  increment** — replacing `FUNCTION EXP`/`COS`/`SIN` and the COMP-2 arithmetic
  hot paths with faster COBOL (a table/polynomial, or libm reached through the
  Platform_Wrapper), then re-running the M5 gate to confirm every stage still
  holds its tolerance and the argmax is still 791 — is deferred and will be
  added to this same `m7-performance` spec once these numbers point at the part
  that dominates. **M8** (streaming output and the green-screen TUI) and **M9**
  (installer, lint, full-suite clean-clone) are separate milestones; M7a changes
  nothing they depend on, since it adds no runtime program and alters no model
  output. The one artifact M7a leaves for them is `docs/benchmarks.md`, the
  baseline any later optimization measures itself against.
