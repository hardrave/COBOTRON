# Requirements Document

## Introduction

M7 of the COBOTRON roadmap is the performance milestone: "Performance. Measure
first; expect the stock compiler to be very slow on float math and decide what
to do about it." Its gate is "a benchmark script and numbers in
docs/benchmarks.md".

This document covers **M7a, the measure-and-investigate phase only**. M7a adds
no optimization and changes no model code: it builds a repeatable benchmark that
drives the existing M6 runtime, reports prefill and decode throughput, records
the host environment, attributes the runtime between the OpenBLAS matrix
products and the COBOL scalar float math, and captures what a COMP-2 arithmetic
statement becomes in the C that GnuCOBOL generates. The numbers M7a produces are
the evidence that will later tell the optimization work where to aim.
Optimization requirements (any change that alters a cobol/ program to run
faster) are **out of scope for M7a** and will be added to this same
`m7-performance` spec as a later increment, once the measurements exist.

M7a adds no new runtime program. It adds a measurement harness driven through
the Build_System, a new documentation file, and a Build_System target that
inspects generated C. The existing runtime `build/cobotron`, the converted
model files, and every cobol/ source stay byte-for-byte unchanged; the harness
only reads them and times them.

Facts that shape the requirements (from `docs/cli.md`, the M6 generation CLI
`cobol/cobotron.cob` and the M6 gate `tests/integration/m6-gate.sh`, the M1
`tests/fixtures/acceptance.json`, the hot float-math programs under `cobol/`,
and the `roadmap.md` / `tech.md` / `workflow.md` steering):

- `build/cobotron` already measures and reports the two phase durations and the
  two token counts M7a needs. On a normal finish it writes exactly four lines to
  standard error, each prefixed `cobotron:` so a line of pure digits on standard
  error is always a `--trace-ids` token id and never a count or timing line:
  `cobotron: prompt ids: N`, `cobotron: emitted ids: N`,
  `cobotron: prefill seconds: S`, and `cobotron: decode seconds: S`. The two
  durations are the monotonic-clock wall time of the prefill phase and of the
  decode loop, in seconds (`docs/cli.md`, M6 Requirement 12). These four lines
  are the raw material the benchmark consumes.
- Standard output is exactly the decoded answer bytes; `--trace-ids` writes each
  emitted token id as a bare base-ten line to standard error. The M6 gate reads
  the emitted ids this way, so M7a can reuse the same mechanism to confirm
  correctness during measurement.
- `build/cobotron` defaults to Greedy_Sampling, so a greedy run of a fixed
  prompt with a fixed OPENBLAS_NUM_THREADS decodes an identical token sequence
  every time (M5 proved the forward pass is bit-identical under a fixed thread
  setting; the M6 gate relies on this). A bounded greedy run (`--max-tokens N`)
  therefore decodes the same N ids on every repetition, which makes throughput
  repetitions comparable.
- `tests/fixtures/acceptance.json` pins the 42 `prompt_ids` for the question
  "What is the capital of Poland?", the 7 greedy `answer_ids`
  `[791, 6864, 315, 28702, 374, 73276, 13]`, and the `answer_text` "The capital
  of Poland is Warsaw." A greedy run of that prompt emits exactly those 7 ids
  and then produces a stop id, which ends generation and is not emitted.
- OpenBLAS parallelism is controlled by the `OPENBLAS_NUM_THREADS` environment
  variable (`tech.md`). The matrix products (`sgemv_`/`sgemm_` through
  `cobol/blas.cob`) scale with the thread count; the scalar float math in the
  COBOL operators (`cobol/rmsnorm.cob`, `cobol/rope.cob`, `cobol/attention.cob`,
  `cobol/ffn.cob`) is single-threaded regardless. The gap between a
  one-thread run and a many-thread run therefore isolates the BLAS-parallel
  fraction of the runtime from the COBOL-serial fraction.
- GnuCOBOL can translate a COBOL source to C without assembling or linking it
  (`cobc -C`), emitting the generated C for inspection. Reading that C is how
  M7a gathers evidence for whether a COMP-2 (C `double`) COMPUTE compiles to
  inline C double arithmetic or to GnuCOBOL runtime-library calls. `cobol/
  rmsnorm.cob` contains representative COMP-2 COMPUTE statements (a sum of
  squares accumulated in a COMP-2, and a one-over-square-root gain), so it is
  the Hot_Program M7a inspects.

Steering constraints that bound M7a:

- Every benchmark operation is invoked through a `make` target; the harness is
  never run by calling `python`, `.venv/bin/python`, or a shell script
  directly (`workflow.md`).
- Measuring does not change model output: the benchmark runs the committed
  runtime and model files unchanged, and the greedy acceptance run it performs
  must still reproduce the fixture `answer_ids`. No fixture and no tolerance is
  altered to make a measurement succeed (`workflow.md`: correctness is numeric,
  the reference is ground truth).
- No C source is added to the repository. The generated-C inspection only reads
  the C that `cobc -C` emits into the git-ignored `build/` tree; it never
  commits a `.c` file as project source (`foreign-calls.md`, `tech.md`).
- Benchmarks are slow, full model runs, so the benchmark is a checkpoint-level
  target and is kept out of the per-task fast tests and the `make test`
  aggregate (`workflow.md`: full model runs belong at checkpoints and the gate).

Out of scope for M7a: any change to a cobol/ program, copybook, the weight or
tokenizer format, the converted model files, or the runtime's numeric output;
choosing or applying an optimization; the streaming TUI (M8); the installer and
clean-clone suite (M9). Those either belong to the later M7 optimization
increment of this spec or to a different milestone.

## Glossary

- **Build_System**: the top-level `Makefile`, the single entry point for every
  step. M7a adds the `bench` target (runs the Benchmark_Harness) and the
  `bench-genc` target (runs the generated-C inspection); it adds no target to
  the `test` aggregate.
- **Runtime_Binary**: `build/cobotron`, the M6 executable. M7a runs the
  Runtime_Binary unchanged and does not recompile or relink it except to bring
  it up to date with its own committed sources before measuring.
- **Benchmark_Harness**: the M7a measurement program that the `bench` target
  invokes. The Benchmark_Harness runs the Runtime_Binary over the
  Benchmark_Prompts at one or more thread settings, parses the Timing_Lines,
  computes throughput, captures the Environment_Record, confirms the
  Acceptance_Check, and writes the Benchmark_Report.
- **Benchmark_Prompts**: the two fixed prompts the Benchmark_Harness measures,
  the Acceptance_Prompt and the Long_Prompt.
- **Acceptance_Prompt**: the fixed user question "What is the capital of
  Poland?", the Acceptance_Fixture prompt, 42 Prompt_Ids through the
  Chat_Template with no system override.
- **Long_Prompt**: a fixed, longer user question whose Prompt_Ids count is at
  least 128, used to measure prefill throughput at a sequence length several
  times the Acceptance_Prompt length.
- **Prompt_Ids**: the token ids the Chat_Template produces for a Benchmark_Prompt
  and the default system block; their count is the `cobotron: prompt ids: N`
  line the Runtime_Binary writes.
- **Decode_Budget**: the fixed `--max-tokens` value the Benchmark_Harness passes
  for a bounded decode run, so every repetition of a bounded run decodes the
  same fixed number of token ids.
- **Benchmark_Run**: one invocation of the Runtime_Binary by the
  Benchmark_Harness on one Benchmark_Prompt at one OPENBLAS_NUM_THREADS value,
  producing one set of Timing_Lines.
- **Repetition**: one of several Benchmark_Runs the Benchmark_Harness performs
  for the same Benchmark_Prompt and thread setting to reduce measurement noise.
- **Timing_Lines**: the four standard-error lines the Runtime_Binary writes on a
  normal finish: `cobotron: prompt ids: N`, `cobotron: emitted ids: N`,
  `cobotron: prefill seconds: S`, and `cobotron: decode seconds: S`.
- **Prefill_Throughput**: the Prompt_Ids count of a Benchmark_Run divided by its
  prefill seconds, expressed in tokens per second.
- **Decode_Throughput**: the emitted-ids count of a Benchmark_Run divided by its
  decode seconds, expressed in tokens per second.
- **Thread_Sweep**: the set of Benchmark_Runs the Benchmark_Harness performs for
  the Acceptance_Prompt specifically across the fixed OPENBLAS_NUM_THREADS values
  1 and the Headline_Threads value, used to attribute runtime between the
  OpenBLAS matrix products and the COBOL scalar float math. The Thread_Sweep is a
  non-invasive attribution, not a profiler, and runs on the Acceptance_Prompt
  only; the Long_Prompt is never run at one thread.
- **Headline_Threads**: the fixed OPENBLAS_NUM_THREADS value used for the
  headline throughput numbers, 8 (the value the M6 gate pins).
- **Speedup_Ratio**: for a phase and Benchmark_Prompt, the throughput at
  Headline_Threads divided by the throughput at one thread; a value near 1 means
  that phase does not scale with threads, a value approaching Headline_Threads
  means it scales with the OpenBLAS matrix products.
- **Environment_Record**: the host facts recorded with every report: the CPU
  model string, the OPENBLAS_NUM_THREADS value in effect for each measurement,
  and the GnuCOBOL compiler version from `cobc --version`.
- **Benchmark_Report**: the documentation file `docs/benchmarks.md` the
  Benchmark_Harness writes, holding the Environment_Record, the throughput
  tables, the Thread_Sweep and its attribution conclusion, and the Generated_C
  excerpt with its interpretation.
- **Attribution_Conclusion**: the written statement in the Benchmark_Report that
  names which of the OpenBLAS matrix products and the COBOL scalar float math
  dominates the runtime, justified by the Speedup_Ratio evidence.
- **Hot_Program**: the COBOL float-math program M7a inspects with `cobc -C`,
  `cobol/rmsnorm.cob`, chosen because it carries representative COMP-2 COMPUTE
  statements.
- **Generated_C**: the C source `cobc -C` emits for the Hot_Program, written
  only under the git-ignored `build/` tree.
- **Generated_C_Excerpt**: the portion of the Generated_C that implements a
  COMP-2 COMPUTE statement of the Hot_Program, copied into the Benchmark_Report.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`, holding the 42
  `prompt_ids`, the 7 greedy `answer_ids` `[791, 6864, 315, 28702, 374, 73276,
  13]`, and the `answer_text` "The capital of Poland is Warsaw."
- **Acceptance_Check**: the Benchmark_Harness step that runs the
  Acceptance_Prompt greedily to the stop id and compares the emitted token ids
  with the Acceptance_Fixture `answer_ids`, confirming measurement did not alter
  the model output.
- **Weight_File**: `models/cobotron/weights.bin`, the converted float32
  checkpoint the Runtime_Binary loads by default.
- **Tokenizer_File**: `models/cobotron/tokenizer.bin`, the converted tokenizer
  the Runtime_Binary loads by default.
- **Chat_Template**: the M4 tokenizer entry that turns a user question and the
  default Llama system block into Prompt_Ids.
- **Success_Exit_Code**: process exit code 0, the benchmark finished and wrote
  the Benchmark_Report.
- **Failure_Exit_Code**: a non-zero process exit code, the benchmark could not
  complete and wrote no partial Benchmark_Report over a previous one.

## Requirements

### Requirement 1: Provide a benchmark target through the Build_System

**User Story:** As a developer, I want a single `make` target that runs the
whole benchmark, so that I can produce the milestone numbers with one trusted
command.

#### Acceptance Criteria

1. THE Build_System SHALL provide a `bench` target that runs the
   Benchmark_Harness.
2. WHEN the `bench` target is invoked, THE Build_System SHALL bring the
   Runtime_Binary `build/cobotron` up to date with its committed sources before
   the Benchmark_Harness runs, recompiling only the sources that changed.
3. WHEN the Benchmark_Harness runs the Runtime_Binary, THE Benchmark_Harness
   SHALL invoke the committed `build/cobotron` without editing any cobol/
   source, the Weight_File, the Tokenizer_File, or the Acceptance_Fixture.
4. IF the Weight_File or the Tokenizer_File is absent when the `bench` target
   runs, THEN THE Benchmark_Harness SHALL write a diagnostic to standard error
   that names the missing file and SHALL terminate with the Failure_Exit_Code.
5. THE Benchmark_Harness SHALL write its outputs only to the Benchmark_Report
   path `docs/benchmarks.md` and to paths under the git-ignored `build/`
   directory.
6. WHEN the `bench` target completes without error, THE Benchmark_Harness SHALL
   terminate with the Success_Exit_Code.

### Requirement 2: Measure two prompts with repetitions

**User Story:** As a developer, I want the acceptance prompt and one longer
prompt each measured a few times, so that the throughput numbers reflect both a
short and a long sequence and are not a single noisy sample.

#### Acceptance Criteria

1. THE Benchmark_Harness SHALL measure both the Acceptance_Prompt and the
   Long_Prompt in a single `bench` invocation.
2. THE Long_Prompt SHALL be a fixed user question whose Prompt_Ids count is at
   least 128.
3. THE Benchmark_Harness SHALL measure the Acceptance_Prompt at both swept
   OPENBLAS_NUM_THREADS settings, 1 and the Headline_Threads value 8, performing
   at least 3 Repetitions at each of the two thread settings.
4. THE Benchmark_Harness SHALL measure the Long_Prompt only at the
   Headline_Threads value 8, performing at least 3 Repetitions, and SHALL run no
   Long_Prompt Benchmark_Run at any other thread setting.
5. THE Benchmark_Harness SHALL run every Benchmark_Run in Greedy_Sampling mode,
   so that repeated runs of the same prompt and thread setting decode an
   identical token sequence.
6. WHEN the Benchmark_Harness measures throughput for a Benchmark_Prompt, THE
   Benchmark_Harness SHALL bound the decode loop of every such Benchmark_Run with
   the fixed Decode_Budget through `--max-tokens`, so that every Repetition
   decodes the same fixed number of token ids.
7. WHEN the Benchmark_Harness runs a Benchmark_Run, THE Benchmark_Harness SHALL
   set and export a single explicit OPENBLAS_NUM_THREADS value for that run.

### Requirement 3: Compute and report prefill and decode throughput

**User Story:** As a developer, I want prefill tokens-per-second and decode
tokens-per-second for each prompt, so that I can judge how fast each phase runs
before deciding what to optimize.

#### Acceptance Criteria

1. WHEN a Benchmark_Run finishes normally, THE Benchmark_Harness SHALL read the
   Prompt_Ids count, the emitted-ids count, the prefill seconds, and the decode
   seconds from that run's Timing_Lines on standard error.
2. THE Benchmark_Harness SHALL compute the Prefill_Throughput of a Benchmark_Run
   as the Prompt_Ids count divided by the prefill seconds, in tokens per second.
3. THE Benchmark_Harness SHALL compute the Decode_Throughput of a Benchmark_Run
   as the emitted-ids count divided by the decode seconds, in tokens per second.
4. WHEN the Benchmark_Harness reports a Benchmark_Prompt at a thread setting, THE
   Benchmark_Harness SHALL record the Prefill_Throughput and Decode_Throughput of
   each Repetition and the median of those Repetitions in the Benchmark_Report.
5. IF a Benchmark_Run's prefill seconds or decode seconds is zero, THEN THE
   Benchmark_Harness SHALL record that run's throughput for the affected phase as
   not-computed rather than dividing by zero, and SHALL continue the remaining
   runs.
6. IF a Benchmark_Run does not finish normally or omits any of the four
   Timing_Lines, THEN THE Benchmark_Harness SHALL write a diagnostic to standard
   error that names the failed run and SHALL terminate with the
   Failure_Exit_Code.

### Requirement 4: Preserve model output while measuring

**User Story:** As a developer, I want the benchmark to confirm the model still
produces the exact acceptance answer, so that I can trust that measurement did
not change what the runtime computes.

#### Acceptance Criteria

1. WHEN the Benchmark_Harness runs the Acceptance_Check, THE Benchmark_Harness
   SHALL run the Acceptance_Prompt in Greedy_Sampling mode to the stop id and
   collect the emitted token ids through `--trace-ids`.
2. WHEN the Acceptance_Check collects the emitted token ids, THE
   Benchmark_Harness SHALL compare them with the Acceptance_Fixture `answer_ids`
   `[791, 6864, 315, 28702, 374, 73276, 13]`.
3. IF the Acceptance_Check emitted token ids differ from the Acceptance_Fixture
   `answer_ids`, THEN THE Benchmark_Harness SHALL write a diagnostic to standard
   error that reports the observed ids and the expected ids and SHALL terminate
   with the Failure_Exit_Code.
4. WHEN the Acceptance_Check emitted token ids equal the Acceptance_Fixture
   `answer_ids`, THE Benchmark_Harness SHALL record in the Benchmark_Report that
   the measured runtime reproduces the Acceptance_Fixture answer ids.

### Requirement 5: Record the host environment

**User Story:** As a reader of the numbers, I want each report to state the CPU,
the thread count, and the compiler version, so that I can tell what hardware and
toolchain produced the measurements.

#### Acceptance Criteria

1. THE Environment_Record SHALL include the CPU model string of the host.
2. THE Environment_Record SHALL include the GnuCOBOL compiler version reported
   by `cobc --version`.
3. WHEN the Benchmark_Harness reports a throughput measurement, THE
   Benchmark_Harness SHALL record the OPENBLAS_NUM_THREADS value in effect for
   that measurement alongside the number.
4. WHEN the Benchmark_Harness writes the Benchmark_Report, THE Benchmark_Harness
   SHALL include the Environment_Record in the Benchmark_Report.

### Requirement 6: Write the benchmark report to docs/benchmarks.md

**User Story:** As a developer, I want the results written to
docs/benchmarks.md, so that the milestone gate artifact exists and the numbers
are reviewable in the repository.

#### Acceptance Criteria

1. WHEN the `bench` target completes without error, THE Benchmark_Harness SHALL
   write the Benchmark_Report to `docs/benchmarks.md`.
2. WHERE `docs/benchmarks.md` does not already exist, THE Benchmark_Harness SHALL
   create it.
3. THE Benchmark_Report SHALL contain the Environment_Record, the per-prompt
   Prefill_Throughput and Decode_Throughput numbers, the Thread_Sweep results,
   the Attribution_Conclusion, and the Generated_C_Excerpt with its
   interpretation.
4. WHEN the `bench` target runs again, THE Benchmark_Harness SHALL overwrite
   `docs/benchmarks.md` with a freshly measured Benchmark_Report.
5. IF the Benchmark_Harness cannot complete every measurement, THEN THE
   Benchmark_Harness SHALL leave any previously written `docs/benchmarks.md`
   in place rather than replacing it with a partial report.

### Requirement 7: Attribute the runtime between OpenBLAS and the COBOL float math

**User Story:** As a developer, I want to know whether the time goes into the
OpenBLAS matrix products or the COBOL scalar float math, so that I aim the later
optimization work at the part that dominates.

#### Acceptance Criteria

1. THE Benchmark_Harness SHALL perform the Thread_Sweep for the Acceptance_Prompt
   across the fixed OPENBLAS_NUM_THREADS values 1 and the Headline_Threads value
   8, and SHALL draw the Attribution_Conclusion from that Acceptance_Prompt sweep.
2. WHEN the Thread_Sweep completes, THE Benchmark_Harness SHALL record the
   Acceptance_Prompt Prefill_Throughput and Decode_Throughput at each swept thread
   value in the Benchmark_Report.
3. THE Benchmark_Harness SHALL compute and record the Speedup_Ratio for the
   prefill phase and for the decode phase as the Acceptance_Prompt throughput at
   Headline_Threads divided by the Acceptance_Prompt throughput at one thread.
4. THE Benchmark_Report SHALL state the Attribution_Conclusion naming whether the
   OpenBLAS matrix products or the COBOL scalar float math dominates the runtime,
   and SHALL justify the Attribution_Conclusion with the recorded Speedup_Ratio
   values from the Acceptance_Prompt sweep.

### Requirement 8: Inspect the generated C for a COMP-2 COMPUTE

**User Story:** As a developer, I want to see what a COMP-2 arithmetic statement
turns into in GnuCOBOL's generated C, so that I have direct evidence for whether
COBOL float math is slow.

#### Acceptance Criteria

1. THE Build_System SHALL provide a `bench-genc` target that runs `cobc -C` on
   the Hot_Program `cobol/rmsnorm.cob` and writes the Generated_C under the
   git-ignored `build/` directory.
2. THE `bench-genc` target SHALL add no C source to the repository and SHALL
   leave the Generated_C only under `build/`, consistent with the project rule
   that no C source is committed.
3. WHEN the `bench-genc` target runs, THE Benchmark_Harness SHALL select from
   the Generated_C the fragment that implements a COMP-2 COMPUTE statement of the
   Hot_Program and SHALL place that fragment in the Benchmark_Report as the
   Generated_C_Excerpt.
4. THE Benchmark_Report SHALL state, next to the Generated_C_Excerpt, whether the
   COMP-2 arithmetic compiles to inline C double operations or to GnuCOBOL
   runtime-library calls, as evidence for the question of whether the COBOL float
   math is slow.

### Requirement 9: Keep the benchmark a make-only checkpoint target

**User Story:** As a developer, I want the slow benchmark invoked only through
make and kept out of the fast tests, so that `make test` stays quick and every
command I approve is a make command.

#### Acceptance Criteria

1. THE Benchmark_Harness SHALL be invoked only through a Build_System target.
2. THE Build_System SHALL keep the `bench` and `bench-genc` targets out of the
   `test` aggregate target and out of every per-task fast test target.
3. WHEN a developer runs `make help`, THE Build_System SHALL list the `bench`
   and `bench-genc` targets each with a one-line description.
