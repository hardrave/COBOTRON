# Implementation Plan: M7a performance measurement

## Overview

The plan builds the Benchmark_Harness bottom-up exactly as the design lays it
out: the side-effect-free pure helpers first (stderr parsing, throughput math,
id comparison, generated-C fragment selection, report assembly), each with its
example/edge unit tests in `tests/python/test_bench.py`, so every one is proven
by a fast unit gate before the runner that spawns the model is written; then the
`main()`/runner orchestration (preflight, the fixed ten-run plan, the
Acceptance_Check, the atomic report write, the `--genc-only` mode); then the two
Build_System targets (`bench-genc`, then `bench`) with their `make help` lines;
then the single slow `make bench` run that produces `docs/benchmarks.md` and the
milestone commit. The implementation language is Python 3.12 for the harness and
its tests (module `tools.bench`, the same kind as `tools/m5_gate.py`), and GNU
make for the two new targets. **No COBOL is written, compiled, or changed**: the
harness only runs the committed `build/cobotron` and reads `cobol/rmsnorm.cob`
through `cobc -C`; every `cobol/` source, the copybooks, and the converted model
files stay byte-for-byte unchanged. No C source is added — `cobc -C` emits its C
only under the git-ignored `build/genc/`.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`, exit 0". The task is done only after the gate has been run and its
  last lines and exit code shown. A clean compile is never a gate; and because
  M7a compiles no COBOL, every gate runs real behavior (the unit tests over the
  pure helpers, the `cobc -C` + fragment extraction of `bench-genc`, or the
  `make help` listing), not a build.
- Every gate is a `make` command. The per-task feedback loop is the fast
  example-based unit tests, run with `make t T=tests/python/test_bench.py`
  (these are not property tests — the approved Testing Strategy is example-based,
  so `COBOTRON_PBT` is irrelevant here), plus `make bench-genc` (fast: `cobc -C`
  then fragment extraction, no model run) and `make help`. **No per-task gate
  runs the model.**
- The one task whose gate runs the real model is the final gate (task 4), which
  runs `make bench` once (~2 h wall time, as the design's wall-time estimate
  states): all ten Benchmark_Runs, the Acceptance_Check, and the report write.
  Per the "keeping it fast" steering, this slow, unbounded run is a
  checkpoint/gate cost only — it is never wired into `make test` or any per-task
  target.
- `bench` and `bench-genc` are kept out of the `test` aggregate and out of every
  `test-m*`/per-task target, so `make test` stays fast (R9.2). Each Makefile task
  states the target it adds and its `make help` line.
- Make targets carry real dependencies (the M3-M6 idiom): `bench` depends on
  `build/cobotron` (brought up to date first, recompiling only changed COBOL —
  R1.2) and on `bench-genc`; nothing rebuilds when inputs are unchanged.
- Documentation is updated in the same task that changes behavior: the `make
  help` line for `bench-genc` lands in task 3.1 and the one for `bench` in task
  3.2, alongside the targets they describe. `docs/benchmarks.md` is **not**
  hand-written — it is produced by the final `make bench` run (it is the gate
  artifact), so no task writes it by hand.
- Model-touching work uses the smallest input that proves the point. The pure
  helpers need no model at all (sub-second unit tests); `bench-genc` reads one
  COBOL source through `cobc -C` (no model); only task 4 runs the model, and even
  there every throughput run is bounded to an 8-token Decode_Budget so decode
  costs a few tokens, not an unbounded generation.

## Tasks

- [ ] 1. Benchmark_Harness pure helpers (`tools/bench.py`, `tests/python/test_bench.py`)

  - [ ] 1.1 Module scaffold, the `TimingLines` model, and the stderr parsers `parse_timing` and `trace_ids`
    - Create `tools/bench.py` (module `tools.bench`): the module docstring, the
      `TimingLines` dataclass (`prompt_ids`/`emitted_ids` ints, `prefill_s`/
      `decode_s` floats), and the two side-effect-free stderr parsers. `parse_timing(stderr_bytes)`
      classifies each line and returns the four parsed fields, or `None` with the
      missing field named when any of the four `cobotron:` lines is absent, so a
      run with an incomplete timing block is reported, not silently miscounted
      (R3.1, R3.6). `trace_ids(stderr_bytes)` returns the bare-digit lines
      (`^[0-9]+$`) in order and never mistakes a `cobotron:` line that ends in
      digits for a traced id (R4.1).
    - Create `tests/python/test_bench.py`: the test runner that prints
      `BENCH TESTS: all passed` and exits 0 only when every assertion holds (and
      names the failed case and exits non-zero otherwise), matching the
      `<NAME> TESTS: all passed` convention of the other `tests/python` drivers.
      Add example/edge cases: a well-formed four-line block parses to the right
      counts and durations; a block missing any one `cobotron:` line returns
      `None` naming that field; extra non-matching lines are ignored; bare-digit
      lines are returned in order; a `cobotron:` line ending in a digit is not
      read as an id.
    - _Requirements: 3.1, 3.6, 4.1_
    - Gate: `make t T=tests/python/test_bench.py` -> last line `BENCH TESTS: all passed`, exit 0

  - [ ] 1.2 Throughput, median and speedup math (`prefill_tps`, `decode_tps`, `median`, `speedup`)
    - Add to `tools/bench.py` the four pure reductions. `prefill_tps(prompt_ids, prefill_s)`
      returns `prompt_ids / prefill_s` tokens/s, or `None` when `prefill_s == 0`
      (R3.2, R3.5). `decode_tps(emitted_ids, decode_s)` returns
      `emitted_ids / decode_s`, or `None` when `decode_s == 0` (R3.3, R3.5).
      `median(values)` returns the median of the computed (non-`None`) values,
      averaging the two central values for an even count and returning `None`
      when no value is computable (R3.4, R3.5). `speedup(tps_head, tps_one)`
      returns `tps_head / tps_one`, or `None` when either operand is missing or
      zero (R7.3).
    - Extend `tests/python/test_bench.py`: representative `P/Tp` and `E/Td`
      values; `Tp == 0` and `Td == 0` each yield "not computed" rather than
      raising; median over odd and even repetition counts, over a set with one
      not-computed repetition, and over an all-not-computed set; a scaling phase
      (speedup ≈ 8) and a non-scaling phase (≈ 1); a missing/zero speedup operand
      yields `None`.
    - _Requirements: 3.2, 3.3, 3.4, 3.5, 7.3_
    - Gate: `make t T=tests/python/test_bench.py` -> last line `BENCH TESTS: all passed`, exit 0

  - [ ] 1.3 Acceptance-id compare and generated-C fragment selection (`ids_match`, `select_comp2_fragment`)
    - Add to `tools/bench.py`: `ids_match(observed, expected)` does exact ordered
      equality, used against the fixture `answer_ids`
      `[791, 6864, 315, 28702, 374, 73276, 13]` (R4.2); and
      `select_comp2_fragment(generated_c)` locates in the `cobc -C` output the C
      emitted for a COMP-2 `COMPUTE` of the Hot_Program (the sum-of-squares
      accumulation `RN-SS = RN-SS + (RN-IN-EL(i) * RN-IN-EL(i))`), using the
      interleaved `/* Line: N ... */` source markers, and returns
      `(fragment, classification)` where the classification states whether the
      arithmetic is inline C `double` operations or GnuCOBOL `cob_decimal_*`
      runtime-library calls (R8.3, R8.4).
    - Extend `tests/python/test_bench.py`: an exact id match passes; a reordered,
      truncated, or altered id list fails; given a captured `cobc -C` sample
      embedded in the test, `select_comp2_fragment` returns the sum-of-squares
      `COMPUTE` fragment and classifies both a synthetic inline-`double` sample
      and a synthetic `cob_decimal_*` sample correctly.
    - _Requirements: 4.2, 8.3, 8.4_
    - Gate: `make t T=tests/python/test_bench.py` -> last line `BENCH TESTS: all passed`, exit 0

  - [ ] 1.4 Report assembly (`build_report`)
    - Add to `tools/bench.py` the pure report assembler: given the
      Environment_Record (CPU model string, `cobc --version` first line), the
      per-prompt throughput stats (per-repetition and median Prefill_Throughput
      and Decode_Throughput with the `OPENBLAS_NUM_THREADS` of each measurement),
      the Thread_Sweep results, the per-phase Speedup_Ratio and the
      Attribution_Conclusion, the Acceptance_Check record, and the
      Generated_C_Excerpt with its classification, it returns the Markdown report
      with the six sections in order (Environment; Throughput; Thread sweep and
      attribution; Acceptance check; Generated C for a COMP-2 COMPUTE; Estimated
      vs actual), each throughput row stating its thread setting (R5.3, R6.3).
    - Extend `tests/python/test_bench.py`: given fabricated stats, assert the
      Markdown contains the six required section headings, the per-measurement
      thread settings, the Attribution_Conclusion text, and the embedded excerpt.
    - _Requirements: 5.3, 6.3_
    - Gate: `make t T=tests/python/test_bench.py` -> last line `BENCH TESTS: all passed`, exit 0

- [ ] 2. Harness runner, report orchestration, and the `--genc-only` mode

  - [ ] 2.1 `main()`, the subprocess runner, the ten-run plan, the Acceptance_Check, the atomic write, and `--genc-only`
    - Add to `tools/bench.py` the I/O layer the unit tests do not trigger (the
      `tools/m5_gate.py` split: pure logic unit-tested, spawning and file I/O in
      `main()`). Preflight: resolve `build/cobotron`; check
      `models/cobotron/weights.bin` and `.../tokenizer.bin` exist, and on a
      missing file write a diagnostic naming it and exit non-zero before any run
      (R1.4); collect the Environment_Record (CPU `model name` from
      `/proc/cpuinfo`, first line of `cobc --version`) (R5.1, R5.2). A
      Benchmark_Run runner does one `subprocess.run` of the committed binary with
      `stdout`/`stderr` captured and a child env that copies `os.environ` with a
      single explicit `OPENBLAS_NUM_THREADS` for that run (R2.7), weights and
      tokenizer left at their defaults so the committed model files run unchanged
      (R1.3); throughput runs are greedy (the default, no sampling flag) and
      bounded by `--max-tokens 8` (R2.5, R2.6); a run that exits non-zero or omits
      any of the four `cobotron:` lines produces a diagnostic naming the run
      (prompt label, thread setting, repetition index, exit code, stderr tail)
      and a non-zero exit (R3.1, R3.6). Encode the fixed ten-run plan as a pure
      builder: Acceptance at 8 threads ×3 and at 1 thread ×3, Long at 8 threads
      ×3 only (no Long run at any other thread setting), and one unbounded
      greedy `--trace-ids` Acceptance_Check at 8 threads (R2.1, R2.3, R2.4, R7.1).
      Hold the Long_Prompt as the fixed committed string constant from the
      design and, from its run's `cobotron: prompt ids:` line, assert the count
      is ≥ 128, aborting with a clear diagnostic if the committed text ever
      tokenizes short (R2.2). The Acceptance_Check compares its traced ids to the
      fixture `answer_ids` with `ids_match`: on mismatch write a diagnostic with
      observed and expected ids and exit non-zero (R4.3); on match record that
      the measured runtime reproduces the fixture answer ids (R4.2, R4.4).
      Compute throughput and medians per (prompt, thread) pair and the per-phase
      Speedup_Ratio and Attribution_Conclusion from the Acceptance_Prompt sweep
      (R3.2, R3.3, R3.4, R7.2, R7.4). Assemble the report with `build_report` and
      write it to `docs/benchmarks.md` through `tools.atomic.atomic_output`, so a
      run that cannot finish leaves any prior report untouched (R1.5, R6.1, R6.2,
      R6.4, R6.5); on a clean finish print a final line `BENCH: wrote docs/benchmarks.md`
      and exit 0 (R1.6). Add the `--genc-only` mode: read `build/genc/rmsnorm.c`,
      call `select_comp2_fragment`, write `build/genc/excerpt.txt`, print the
      COMP-2 classification and then a deterministic final line
      `BENCH-GENC: wrote build/genc/excerpt.txt`; `--genc-only` writes only under
      `build/genc/` and never writes `docs/benchmarks.md` (R8.3, R1.5).
    - Extend `tests/python/test_bench.py` with a unit test over the pure ten-run
      plan builder: exactly ten runs; Acceptance at thread settings {1, 8} with
      ≥3 reps each; Long only at 8 with ≥3 reps and no other thread setting; the
      Acceptance_Check run unbounded and `--trace-ids`; throughput runs carry
      `--max-tokens 8` and no sampling flag. (This task is gated by these unit
      tests of its pure parts, **not** by a model run.)
    - _Requirements: 1.3, 1.4, 1.5, 1.6, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 3.1, 3.2, 3.3, 3.4, 3.6, 4.2, 4.3, 4.4, 5.1, 5.2, 5.4, 6.1, 6.2, 6.4, 6.5, 7.1, 7.2, 7.4, 8.3_
    - Gate: `make t T=tests/python/test_bench.py` -> last line `BENCH TESTS: all passed`, exit 0

- [ ] 3. Build_System targets

  - [ ] 3.1 Add the `bench-genc` target and its `make help` line
    - Edit the `Makefile` only: add `GENC_DIR := build/genc` and a `.PHONY`
      `bench-genc` target that runs `cobc -C` on the Hot_Program
      `cobol/rmsnorm.cob` with the project free-format and include flags
      (`-free -I cobol/copy`, so the free-format source parses and its `COPY`
      lines resolve) writing `build/genc/rmsnorm.c`, then runs
      `$(PY) -m tools.bench --genc-only` to select the COMP-2 `COMPUTE` fragment
      into `build/genc/excerpt.txt` and print its classification (R8.1, R8.3).
      Add `bench-genc` to the `.PHONY` line and a `## ...` help description
      (R9.3); keep it out of `test` and every `test-m*`/per-task target (R9.2).
      No `.c` is committed — the generated C lives only under the git-ignored
      `build/genc/` (R8.2).
    - COBOL feature note to record (the maintainer does not read COBOL): `cobc -C`
      translates a COBOL source to C without assembling or linking it, so the
      generated C shows directly how a `COMPUTE` over COMP-2 (C `double`) fields
      is emitted — the evidence for whether the COBOL float math lowers to inline
      C `double` operations or to GnuCOBOL decimal runtime calls.
    - _Requirements: 8.1, 8.2, 8.3, 9.2, 9.3_
    - Gate: `make bench-genc` -> produces `build/genc/rmsnorm.c` and `build/genc/excerpt.txt`, prints the COMP-2 classification, last line `BENCH-GENC: wrote build/genc/excerpt.txt`, exit 0

  - [ ] 3.2 Add the `bench` target and its `make help` line
    - Edit the `Makefile` only: add a `.PHONY` `bench` target that depends on
      `build/cobotron` (brought up to date first, recompiling only changed COBOL
      — R1.2) and on `bench-genc` (so `build/genc/rmsnorm.c` and
      `build/genc/excerpt.txt` exist before the report is assembled), with recipe
      `@$(PY) -m tools.bench` (R1.1, R9.1). Add `bench` to the `.PHONY` line and a
      `## ...` help description noting it is slow (~2 h) and checkpoint-only
      (R9.3); keep it out of `test` and every `test-m*`/per-task target (R9.2).
      Do **not** run `make bench` in this task — its gate is the fast `make help`
      listing only.
    - _Requirements: 1.1, 1.2, 9.1, 9.2, 9.3_
    - Gate: `make help` -> the listing includes `bench` and `bench-genc`, each with a one-line description, exit 0

- [ ] 4. Final gate — M7a milestone (the single slow `make bench` run and the commit)
  - Run `make bench` once. This is the only task that runs the real model and it
    is unbounded in wall time (~2 h, per the design's estimate): it brings
    `build/cobotron` up to date, runs `bench-genc` (writes `build/genc/rmsnorm.c`
    and `build/genc/excerpt.txt`), performs all ten Benchmark_Runs (Acceptance at
    8 threads ×3 and 1 thread ×3, Long at 8 threads ×3, and one unbounded
    `--trace-ids` Acceptance_Check), confirms the Acceptance_Check emits exactly
    the fixture `answer_ids` `[791, 6864, 315, 28702, 374, 73276, 13]`, and writes
    `docs/benchmarks.md` atomically with the Environment_Record, the per-prompt
    throughput tables, the Thread_Sweep, the Speedup_Ratio, the
    Attribution_Conclusion, the Acceptance_Check record, and the
    Generated_C_Excerpt with its classification. Show the last lines and the exit
    code (R1.6, R4.4, R6.1, R6.3, R7.4, R8.4).
  - Earlier-suite note: M7a added only new files (`tools/bench.py`,
    `tests/python/test_bench.py`, the generated-C under `build/genc/`) and two
    additive Makefile targets that are not prerequisites of `test` or any
    `test-m*` target; it changed no `cobol/` source, no copybook, no model file,
    and no earlier test. By the "earlier milestones' suites run at the final gate
    only if the task changed their files" steering rule, the full M1-M6 suites
    (`make test`, ~6 min) do **not** need re-running for M7a — the one additive
    Makefile edit does not alter their behavior. Re-run `make test` only if a
    confirmation that nothing broke is wanted; it is not required by this gate.
  - Commit the milestone with a conventional-commit message (for example
    `feat(m7): benchmark harness and measurement report`). Commit
    `tools/bench.py`, `tests/python/test_bench.py`, the `Makefile` edit, the spec
    documents, and `docs/benchmarks.md` (the gate artifact). Do **not** commit
    `models/`, `build/` (including `build/genc/*`), or `.venv/`.
  - Ensure the run completes and the Acceptance_Check passes; ask the user if
    questions arise.
  - Gate: `make bench` -> last line `BENCH: wrote docs/benchmarks.md`, exit 0

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional. Every leaf task's gate is a real `make` command whose
  printed line proves behavior, so no sub-task is marked optional (`*`); this
  matches the committed M1-M6 `tasks.md`.
- No property tests in M7a. The approved Testing Strategy is example-based
  (the harness is measurement orchestration — spawn a process, parse two text
  streams, compute a median and a ratio, compare an id list, write Markdown —
  for which PBT is explicitly inappropriate), so there is no Correctness
  Properties section in the design and no property sub-task here. `COBOTRON_PBT`
  is irrelevant; the unit tests run once through `make t`.
- No COBOL is written or compiled in M7a, so the "one COBOL build per wave" rule
  does not apply. The tasks are nonetheless fully sequential in the dependency
  graph because every task edits a file another task edits: tasks 1.1-1.4 and
  2.1 all build up the single approved module `tools/bench.py` and its single
  test file `tests/python/test_bench.py`, and tasks 3.1-3.2 both edit the one
  `Makefile`. The pure-helper tasks 1.1-1.4 are **logically** independent (the
  stderr parsers, the throughput/median/speedup math, the id/fragment helpers,
  and the report assembler share no code, so they may be implemented in any
  order), but because they live in one module with one test file the graph still
  places each in its own wave so two tasks never edit the same file at once — the
  Python analogue of the COBOL one-build-per-wave discipline. The strictly
  dependency-ordered tasks are 2.1 (needs the helpers), 3.1 (runs
  `tools.bench --genc-only` from 2.1), 3.2 (its `bench` target depends on
  `bench-genc` from 3.1), and 4 (runs everything). There are therefore no
  parallel waves in M7a.
- Fast per-task loop, one slow gate. Tasks 1.1-2.1 gate on the sub-second unit
  tests; task 3.1 gates on the fast `cobc -C` + fragment extraction; task 3.2
  gates on `make help`. Only task 4 runs the model, once, at ~2 h — the
  checkpoint/gate cost the "keeping it fast" steering reserves for the gate.
- `docs/benchmarks.md` is produced by `make bench` (task 4), never hand-written;
  it is the M7a gate artifact and is committed. `build/genc/rmsnorm.c` and
  `build/genc/excerpt.txt` are generated under the git-ignored `build/` and are
  never committed, consistent with the no-C-source rule and the FFI audit.
- `docs/wrappers.md` is unchanged: M7a adds no glibc or OpenBLAS entry point.
  The harness is Python, calls no C library, and does no model arithmetic; all
  floating-point math still runs in COBOL through the unchanged `build/cobotron`.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["1.3"] },
    { "id": 3, "tasks": ["1.4"] },
    { "id": 4, "tasks": ["2.1"] },
    { "id": 5, "tasks": ["3.1"] },
    { "id": 6, "tasks": ["3.2"] }
  ]
}
```
