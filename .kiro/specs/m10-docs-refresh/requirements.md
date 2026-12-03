# Requirements Document

## Introduction

M10 is the last milestone of the COBOTRON roadmap. The runtime is finished and frozen: M1 through M9 built the toolchain, the weight and tokenizer conversion, the COBOL forward pass, the generation loop, the native-float compiler patch (M7b, spec `m7-native-float-compiler`), the full-screen green terminal UI, and the installer. The code no longer changes. The documentation, however, is behind it in two concrete places.

First, `docs/benchmarks.md` still carries only the stock-compiler throughput numbers measured for M7a, taken before the M7b `-fnative-float` patch made the per-token scalar float math fast. The binary a reader builds today is the patched build, which is much faster than those recorded numbers, so the committed benchmark report understates the runtime and offers no patched-vs-stock comparison on one machine.

Second, `README.md` is weak for someone meeting the project for the first time: it does not lead with a one-line description, the headline performance, a fresh-clone quick start, how the thing works, the no-C rule, why the compiler patch exists, how it is tested, how the author used Kiro, honest limitations, or the licensing split between the MIT project and the GPL compiler patch.

M10 fixes both, and nothing else. It is a **documentation-only** milestone: it changes files under `docs/`, `README.md`, the `Makefile`, and the offline tooling under `tools/` and `tests/`, and it leaves `cobol/`, `toolchain/`, and `tests/fixtures/` byte-for-byte unchanged. It generates no GIF, screenshot, or other media; the deliverables are text and tables.

M10 ships three deliverables:

1. A **re-measured benchmark**. The Benchmark_Harness runs the built `build/cobotron` on the Acceptance_Prompt at the same thread setting as the preserved stock row, over at least three timed runs, and reports the median together with the minimum and the maximum. The harness prints whether the binary it measured was the Patched_Build or the Stock_Build so the two rows can never be confused. If the preserved stock row was taken on a different machine or with different settings than the current Benchmark_Host, a stock measurement is taken again on this machine (a single run is acceptable because the stock build is very slow).

2. A **rewritten `docs/benchmarks.md`**. It presents a Results_Table with both rows (stock and patched), each labelled with its Build_Variant; the Speedup written as the explicit division of the patched throughput by the stock throughput; the measurement environment; the exact commands that produced the numbers; and the existing dated M7a / M7b reports kept as history.

3. A **rewritten `README.md`** for a reader who gives the project two minutes, and a new **`make check-docs`** target that guards the documentation: it fails on a broken repository-relative README link and on a tok/s number in the README that does not appear in `docs/benchmarks.md`.

The milestone gate (from `roadmap.md`): `docs/benchmarks.md` carries both the stock and patched rows measured on this machine, the README is rewritten, `make check-docs` passes, and `make test` is still green.

Facts that shape the requirements (from the real repository files):

- The M7a harness `tools.bench` used to read four `cobotron:`-prefixed stderr timing lines (`prompt ids`, `emitted ids`, `prefill seconds`, `decode seconds`) the runtime wrote on a normal finish. Milestone M8c (spec `m8-ui-refinements`) **removed those lines from the frozen runtime**: per `docs/cli.md` the only stderr output now is the bare emitted ids under `--trace-ids`, so there is no internal timing block left to parse. Re-adding runtime timers is forbidden (`cobol/` is frozen, R8.1). M10 therefore measures from **outside** the process: it spawns the built binary on the Acceptance_Prompt with `--no-tui --trace-ids`, reads the streamed answer bytes off the stdout pipe token by token with a wall clock, and takes the emitted ids from stderr. It writes no COBOL and performs no model arithmetic.
- The Acceptance_Prompt for the whole project is "What is the capital of Poland?" answered greedily; the fixture ids live in `tests/fixtures/acceptance.json` and must not change.
- The preserved M7a stock numbers in `docs/benchmarks.md` were taken on a 13th Gen Intel Core i5-1335U with GnuCOBOL 3.1.2, at `OPENBLAS_NUM_THREADS` of 8 and of 1, with a decode throughput around 0.03-0.04 tok/s.
- The Makefile selects the Patched_Compiler (`build/toolchain/bin/cobc`) when it is present, else the system stock `cobc` (3.1.2). A binary built by the Patched_Compiler is dynamically linked against the patched `libcob` under `build/toolchain/lib` through a baked-in rpath; a binary built by the stock compiler links the system `libcob`. This difference is observable in the built binary.
- `make lint` already runs `ruff check` and `ruff format --check` over `tools/` and `tests/python/`, with `ruff` pinned in `requirements.lock`; a new Python checker under `tools/` is held to the same lint.
- The real Kiro artefacts a usage section can link are the per-milestone specs under `.kiro/specs/` (each with `requirements.md`, `design.md`, `tasks.md`) and the steering files under `.kiro/steering/` (`product.md`, `tech.md`, `structure.md`, `roadmap.md`, `workflow.md`, `foreign-calls.md`).
- The real Kiro hooks under `.kiro/hooks/` are `no-c-source.json`, `cobc-syntax-on-save.json`, and `ffi-audit-on-save.json`; a Kiro usage section can link them alongside the specs and steering files.
- A running session is launched with `scripts/cobotron-tui.sh`; a fresh machine is set up with `./install.sh`, which orchestrates `make bootstrap`, `make download`, `make convert`, and `make build/cobotron` in order. A Hugging Face token is **optional**: `checkpoint-lock.json` always lists the ungated mirror `unsloth/Llama-3.2-1B-Instruct`, and the gated primary `meta-llama/Llama-3.2-1B-Instruct` entry is present only if the lock was created with a token. With no token (`HF_TOKEN` and a `.hf_token` file both empty) `tools/download.py` skips the primary ("no HF token") and fetches from the mirror; with a token it tries `meta-llama` first and falls back to the mirror on failure. Either way the weights are governed by Meta's Llama 3.2 Community License. The toolchain build and the weight/tokenizer conversion are slow one-time costs.
- The project license is MIT (the `LICENSE` file). The M7b compiler patch is a change to GnuCOBOL, which is GPL, so the patch is distributed under GPL terms.

Out of scope for M10: any change to `cobol/`, `toolchain/`, or `tests/fixtures/`; any new runtime behaviour or COBOL change; any new foreign call; generating or embedding any GIF, screenshot, or other media; and estimating, projecting, or rounding up any performance number.

## Glossary

- **M10_Documentation**: the set of documentation files M10 produces or rewrites, being `docs/benchmarks.md` and `README.md`.
- **M10_Change_Set**: the complete set of files M10 creates or modifies.
- **Benchmark_Harness**: the offline Python measurement tool (`tools.bench`, or an extension of it) that runs the built runtime binary, measures throughput, and reports the result; it writes no COBOL and performs no model arithmetic.
- **Benchmark_Host**: the machine on which the M10 benchmark is run, being this machine.
- **Benchmark_Run**: one execution of the built runtime binary on the Acceptance_Prompt under the Benchmark_Harness, timed externally over its streamed token output, yielding a decode throughput in tokens per second and a Time_To_First_Token in seconds.
- **Time_To_First_Token**: the wall-clock seconds from the moment the Benchmark_Harness spawns the runtime binary to the arrival of the first streamed output chunk; it deliberately includes model load and the prefill of the prompt, so it is a seconds latency figure and not a tokens-per-second throughput.
- **Runtime_Binary**: the built runtime executable `build/cobotron` (produced by `make build/cobotron`; `build/` is git-ignored, so the binary is built, not committed).
- **Patched_Compiler**: the GnuCOBOL cobc that `make toolchain` builds into `build/toolchain/bin/cobc` with the M7b `-fnative-float` patch applied.
- **Stock_Compiler**: the system GnuCOBOL cobc (version 3.1.2) found on PATH, with no M7b patch.
- **Build_Variant**: the classification of a Runtime_Binary as either the Patched_Build or the Stock_Build.
- **Patched_Build**: a Runtime_Binary compiled by the Patched_Compiler, dynamically linked against the `libcob` under `build/toolchain/lib`.
- **Stock_Build**: a Runtime_Binary compiled by the Stock_Compiler, dynamically linked against the system `libcob`.
- **Acceptance_Prompt**: the single project acceptance question "What is the capital of Poland?" answered greedily, whose expected ids live in `tests/fixtures/acceptance.json`.
- **Thread_Setting**: the `OPENBLAS_NUM_THREADS` value in effect for a Benchmark_Run.
- **Headline_Thread_Setting**: the one Thread_Setting the Benchmarks_Doc designates as the primary setting for the Speedup comparison.
- **Stock_Row**: the stock-compiler throughput row recorded in `docs/benchmarks.md`.
- **Patched_Row**: the patched-compiler throughput row recorded in `docs/benchmarks.md`.
- **Results_Table**: the table in `docs/benchmarks.md` holding one row per Build_Variant per Thread_Setting (the Stock_Build and the Patched_Build, each at the Headline_Thread_Setting — the host nproc — and at a single thread).
- **Speedup**: the quotient of the Patched_Build throughput over the Stock_Build throughput for the same phase and Thread_Setting.
- **Dated_History_Entry**: a previously committed, dated benchmark report in `docs/benchmarks.md` (the M7a and M7b reports).
- **Benchmarks_Doc**: the file `docs/benchmarks.md`.
- **Readme**: the file `README.md` at the repository root.
- **Kiro_Usage_Section**: the Readme section describing how the author used Kiro, linking real artefacts under `.kiro/`.
- **Repository_Relative_Link**: a Markdown link in the Readme whose target is a path inside the repository (not an external URL).
- **Tok_Per_Second_Number**: a numeric throughput value stated in the Readme in tokens per second (tok/s).
- **Check_Docs_Target**: the new `make check-docs` target that validates the Readme against the Benchmarks_Doc.
- **Success_Exit_Code**: the process exit code 0, meaning a run completed normally.
- **Significant_Figures**: three significant figures, the precision at which throughput numbers are displayed in the M10_Documentation.
- **Long_Prompt**: the fixed, committed long question `tools.bench.LONG_PROMPT`, which tokenizes to 161 chat-templated prompt tokens; it is the second benchmark scenario, measured on the Patched_Build with the decode bounded to 8 emitted tokens (the M7a Decode_Budget) at 8 threads, so it stresses a longer context than the Acceptance_Prompt.
- **Long_Prompt_Stock_Quote**: the stock-compiler decode figure for the Long_Prompt at 8 threads quoted verbatim from the M7a Dated_History_Entry (0.01 tok/s, measured with the runtime's own internal timers), together with the git commit and date in which the M7a numbers were committed; it is explicitly labelled as not re-measured in M10, because a single stock Long_Prompt run takes hours.
- **Lower_Bound_Speedup**: the Long_Prompt decode speedup stated as a lower bound, "at least Nx", where N is the Patched_Build Long_Prompt decode median divided by 0.015 (the upper end of the two-decimal rounding interval of the 0.01 Long_Prompt_Stock_Quote), computed to three significant figures; because the true stock value is below 0.015, the real speedup is larger than the reported figure.

## Requirements

### Requirement 1: Re-measure throughput on the built binary

**User Story:** As the maintainer, I want the benchmark measured on the build a reader actually gets, so that the recorded numbers reflect the current runtime rather than the pre-patch stock numbers.

#### Acceptance Criteria

1. WHEN the Benchmark_Harness is invoked, THE Benchmark_Harness SHALL run the built Runtime_Binary on the Acceptance_Prompt "What is the capital of Poland?".
2. THE Benchmark_Harness SHALL run Benchmark_Runs at exactly two Thread_Settings: the launcher's `OPENBLAS_NUM_THREADS=$(nproc)` setting (the Headline_Thread_Setting) and a single thread (`OPENBLAS_NUM_THREADS=1`).
3. THE Benchmark_Harness SHALL perform at least three timed Benchmark_Runs of the Runtime_Binary.
4. THE Benchmark_Harness SHALL report the median, the minimum, and the maximum of the measured decode throughput (in tokens per second) and of the measured Time_To_First_Token (in seconds) across the timed Benchmark_Runs.
5. WHEN the Benchmark_Harness completes the timed Benchmark_Runs, THE Benchmark_Harness SHALL confirm that the emitted ids of every timed Benchmark_Run equal the Acceptance_Prompt ids in `tests/fixtures/acceptance.json`.
6. IF a Benchmark_Run produces an emitted-id sequence that differs from the Acceptance_Prompt ids in `tests/fixtures/acceptance.json`, THEN THE Benchmark_Harness SHALL report the mismatch, retain any already-recorded Stock_Row unchanged, and terminate with a non-zero exit code.
7. IF a Benchmark_Run of the Runtime_Binary exits with a non-zero status or produces no emitted ids, THEN THE Benchmark_Harness SHALL report the run failure, retain any already-recorded Stock_Row unchanged, and terminate with a non-zero exit code.
8. THE Benchmark_Harness SHALL measure each Benchmark_Run externally: it SHALL spawn the Runtime_Binary on the Acceptance_Prompt with plain streaming and id tracing (`--no-tui --trace-ids`), record a monotonic wall-clock start at spawn, read the streamed output chunks off the standard-output pipe recording the arrival time of each non-empty chunk, and read the emitted ids from standard error. It SHALL derive the Time_To_First_Token as the arrival time of the first chunk minus the spawn time (a seconds value that includes model load and prefill), and the decode throughput as `(emitted tokens - 1) / (last chunk arrival time - first chunk arrival time)`, reporting the decode throughput as not-measured when fewer than two emitted tokens are confirmed or the last chunk did not arrive after the first. THE Benchmark_Harness SHALL NOT report any prefill tokens-per-second number.
9. THE Benchmark_Harness SHALL perform exactly one discarded warm-up Benchmark_Run of the Patched_Build before its timed Benchmark_Runs (to warm the weight file into the page cache), and SHALL measure the Patched_Build before the Stock_Build so the shared weight file is cached for both.

### Requirement 2: Report the build variant with every measurement

**User Story:** As the maintainer, I want the harness to state whether it measured the patched or the stock binary, so that I cannot record a patched number in the stock row or the reverse.

#### Acceptance Criteria

1. THE Benchmark_Harness SHALL determine the Build_Variant of the Runtime_Binary by inspecting the resolved path of the `libcob` shared library the Runtime_Binary is dynamically linked against, producing exactly one of these classifications: Patched_Build, Stock_Build, or Indeterminate.
2. IF the resolved `libcob` path of the Runtime_Binary is located under `build/toolchain/lib`, THEN THE Benchmark_Harness SHALL classify the Build_Variant as the Patched_Build.
3. IF the resolved `libcob` path of the Runtime_Binary is located outside `build/toolchain/lib` (the system `libcob`), THEN THE Benchmark_Harness SHALL classify the Build_Variant as the Stock_Build.
4. WHEN the Benchmark_Harness reports a measurement for a Runtime_Binary whose Build_Variant is Patched_Build or Stock_Build, THE Benchmark_Harness SHALL print that Build_Variant as a label alongside that measurement.
5. IF the Benchmark_Harness cannot resolve exactly one `libcob` path for the Runtime_Binary (no dynamically linked `libcob` is found, inspection of the Runtime_Binary fails, or more than one distinct `libcob` resolves), THEN THE Benchmark_Harness SHALL classify the Build_Variant as Indeterminate, SHALL NOT record or print a measurement for that Runtime_Binary, and SHALL emit an error indication reporting that the Build_Variant could not be determined.

### Requirement 3: Re-measure the stock numbers when their provenance differs

**User Story:** As the maintainer, I want a stock row that belongs to the same machine and settings as the patched row, so that the Speedup compares like with like.

#### Acceptance Criteria

1. THE Benchmark_Harness SHALL record, for the Stock_Row, the Benchmark_Host identity (CPU model and GnuCOBOL compiler version) and every Thread_Setting (OPENBLAS_NUM_THREADS value) at which the Stock_Row was timed.
2. WHERE the preserved Stock_Row's recorded host identity and its full set of Thread_Setting values both match the Benchmark_Host identity and the Patched_Row's set of Thread_Setting values, THE Benchmarks_Doc SHALL reuse the preserved Stock_Row numbers unchanged.
3. WHERE the preserved Stock_Row's recorded host identity differs from the Benchmark_Host identity, or its set of Thread_Setting values differs from the Patched_Row's set of Thread_Setting values, THE Benchmark_Harness SHALL measure a Stock_Build on the Benchmark_Host over exactly one timed Benchmark_Run for each of the Patched_Row's Thread_Setting values and record those results as the Stock_Row.
4. IF the preserved Stock_Row lacks a recorded host identity or a recorded Thread_Setting, THEN THE Benchmark_Harness SHALL treat its provenance as differing from the Benchmark_Host, measure a new Stock_Row on the Benchmark_Host, and leave the preserved numbers unused in the Benchmarks_Doc.

### Requirement 4: Rewrite the benchmark report with both rows

**User Story:** As a reader, I want one benchmark report that shows the stock and patched throughput side by side with the speedup, so that I understand the performance picture on one machine.

#### Acceptance Criteria

1. THE Benchmarks_Doc SHALL contain a Results_Table with one row per Build_Variant per Thread_Setting, covering the Stock_Build and the Patched_Build each at the Headline_Thread_Setting (the host nproc) and at a single thread (1), each row recording the Decode throughput in tokens per second (tok/s) and the Time_To_First_Token in seconds (s), each to three significant figures; the table carries no Prefill tokens-per-second column, and the preserved 8-thread numbers are not re-measured and remain only in the M7a Dated_History_Entry.
2. THE Benchmarks_Doc SHALL label each row of the Results_Table with its Build_Variant and its Thread_Setting.
3. THE Benchmarks_Doc SHALL record, in each row of the Results_Table, the date the row was measured and the git commit of the source from which the measured build was produced.
4. THE Benchmarks_Doc SHALL designate one Thread_Setting as the Headline_Thread_Setting.
5. THE Benchmarks_Doc SHALL state the Speedup for the Decode throughput only, at the Headline_Thread_Setting, as an explicit division showing the Patched_Build decode throughput as the numerator, the Stock_Build decode throughput as the denominator, and the resulting quotient to three significant figures with a trailing "x"; it SHALL NOT state a Prefill or Time_To_First_Token speedup, because the Time_To_First_Token includes model load and a ratio that mixes load time is not meaningful.
6. THE Benchmarks_Doc SHALL compute each Speedup quotient from the unrounded throughput values, not from the three-significant-figure values displayed in the Results_Table.
7. THE Benchmarks_Doc SHALL record that the Stock_Build and the Patched_Build rows were measured on the same host, with the same prompt, at the same Thread_Setting.
8. THE Benchmarks_Doc SHALL state the measurement environment, including the CPU model, the GnuCOBOL version of each Build_Variant, and the exact numeric Thread_Setting values (the OPENBLAS_NUM_THREADS values) measured.
9. THE Benchmarks_Doc SHALL state the exact commands that produced the Stock_Build rows and the Patched_Build rows.
10. THE Benchmarks_Doc SHALL retain each existing Dated_History_Entry unchanged, character-for-character.

### Requirement 5: Rewrite the README for a first-time reader

**User Story:** As a person seeing COBOTRON for the first time, I want a README that explains what it is, how to run it, how it works, and how it was built, so that I can judge the project in two minutes.

#### Acceptance Criteria

The Readme SHALL present fourteen sections in this fixed order: (1) the title with a one-line subtitle; (2) a short overview and the headline performance sentence; (3) a real terminal transcript; (4) a counted "by the numbers" list; (5) a "Why" section; (6) a "Built with Kiro" section; (7) "How it works"; (8) "The no-C rule"; (9) "The compiler flag"; (10) "Correctness and testing"; (11) "Quick start"; (12) "Performance"; (13) "Limitations"; (14) "License". The criteria below constrain the content of those sections.

1. THE Readme SHALL state in one sentence, within the first paragraph, that COBOTRON is a local inference runtime for Llama 3.2 1B Instruct (16 transformer layers) written in GnuCOBOL, and SHALL state that the runtime contains no C and that its output matches Hugging Face transformers token-for-token on the Acceptance_Prompt.
2. THE Readme SHALL contain no demo or video placeholder, marker, link, or section anywhere; there is no demo video.
3. THE Readme SHALL state the headline performance in one sentence (the patched-build decode throughput on a laptop CPU and the decode speedup over the stock build), with a link to the README's own Performance section.
4. THE Readme SHALL contain a real terminal transcript in a fenced code block showing the plain-mode `build/cobotron` invocation on the Acceptance_Prompt and its answer, reproduced verbatim.
5. THE Readme SHALL contain a "by the numbers" section listing only facts counted from the repository, each shown with the command that produces it: the lines of COBOL and the count of `.cob` files, the thirteen distinct foreign calls into OpenBLAS and glibc, the spec/steering/hook counts, and the test-file counts; it SHALL omit any fact that cannot be counted exactly.
6. THE Readme SHALL contain a "Built with Kiro" section that is the largest section and that contains: a table of the roadmap milestones M1 through M10, each with a plain-words description of what the milestone was, a link that resolves to its spec folder (or a file inside it) under `.kiro/specs/`, and the roadmap gate that had to pass, noting briefly where a milestone spans several spec folders; a per-file line for each of the six steering files under `.kiro/steering/`, with a link to `.kiro/steering/`; a table of the three hooks under `.kiro/hooks/` stating when each fires and what it does; and two short stories grounded in files only — the numeric-oracle per-stage comparison against `tools/oracle.py`, and the `-fnative-float` compiler patch (`toolchain/native-float.patch`) proven by the `test-native-*` targets.
7. THE Readme SHALL contain a "How it works" section that names, in order, each stage from input prompt to streamed output tokens, with a small ASCII diagram, and SHALL map the stages to real files under `cobol/`.
8. THE Readme SHALL state the no-C rule, that the only C the runtime calls is OpenBLAS and glibc, reached from `cobol/blas.cob` and `cobol/platform.cob`, enforced by `tests/python/test_ffi_audit.py`, and that the only C in the repository is the GnuCOBOL compiler patch under `toolchain/`, a build tool and not part of the runtime.
9. THE Readme SHALL explain why the `-fnative-float` compiler patch exists, stating that it replaces per-operation decimal-math calls, linking `toolchain/native-float.README.md` and `docs/benchmarks.md`.
10. THE Readme SHALL describe how the project is tested — token-for-token parity with transformers, the per-stage numpy-oracle comparison, results proven under both the stock and patched compilers — naming `make test` as the suite entry point and linking `docs/testing.md`.
11. THE Readme SHALL contain a quick-start procedure that uses the existing repository commands from M9 (the `./install.sh` installer, its underlying make targets, and the `scripts/cobotron-tui.sh` launcher) and introduces no new make target, and SHALL state the prerequisites before the steps: a Linux machine, that a Hugging Face token is **optional** (the weights come from the ungated mirror by default; a token only enables the gated `meta-llama` source), sufficient disk space for the weights, and that the toolchain build and the weight/tokenizer conversion are slow one-time steps; and SHALL state how to exit (Ctrl-C quits and the launcher restores the terminal).
12. THE Readme SHALL contain a Results_Table (in its Performance section) whose row labels and numeric values match, value for value, those in the Benchmarks_Doc, covering both the short-prompt and long-prompt scenarios, and SHALL state the measurement date and CPU model.
13. THE Readme SHALL state the project limitations, being that COBOTRON runs a 1B-parameter model that often returns wrong answers, that it is CPU-only, that it is Linux-only, that the model weights are not included (downloaded on install), and that it is usable only with the patched compiler; and SHALL note that the block logo requires a terminal at least as wide as the logo's fixed column width.
14. THE Readme SHALL state that the project is licensed under MIT and that the M7b GnuCOBOL compiler patch is distributed under GPL-3.0.

### Requirement 6: Guard the documentation with make check-docs

**User Story:** As the maintainer, I want a fast make check that catches a broken README link or a throughput number the benchmark report does not back, so that the documentation stays consistent with itself.

#### Acceptance Criteria

1. THE Check_Docs_Target SHALL be invokable as `make check-docs`.
2. WHEN every Repository_Relative_Link in the Readme resolves to an existing file and every Tok_Per_Second_Number in the Readme appears verbatim in the Benchmarks_Doc, THE Check_Docs_Target SHALL print a single success line and terminate with the Success_Exit_Code of 0.
3. IF one or more Repository_Relative_Links in the Readme resolve to a path that does not exist, THEN THE Check_Docs_Target SHALL report each such unresolved link together with its referenced path and terminate with a non-zero exit code.
4. IF one or more Tok_Per_Second_Numbers in the Readme do not appear verbatim in the Benchmarks_Doc, THEN THE Check_Docs_Target SHALL report each such unmatched number and terminate with a non-zero exit code.
5. *(Obsolete.)* This criterion previously required the Check_Docs_Target to exclude the Video_Placeholder from the Repository_Relative_Link check. The Readme no longer contains a Video_Placeholder, so there is nothing to exclude and the Check_Docs_Target SHALL apply the Repository_Relative_Link check to every Markdown link uniformly.
6. THE Check_Docs_Target SHALL complete without loading the model, running the runtime, or accessing the network.
7. WHEN invoked as `make check-docs`, THE Check_Docs_Target SHALL complete within 10 seconds on the target machine.
8. IF the Readme or the Benchmarks_Doc cannot be read, THEN THE Check_Docs_Target SHALL report the file that could not be read and terminate with a non-zero exit code.

### Requirement 7: Record only measured numbers, as text

**User Story:** As the maintainer, I want every documented number to come from a real run on this machine and no media to be generated, so that the documentation is honest and the milestone stays text-only.

#### Acceptance Criteria

1. THE M10_Documentation SHALL contain only throughput numbers that were produced by a Benchmark_Run executed on the Benchmark_Host, with each number traceable to a single such run, EXCEPT the Long_Prompt_Stock_Quote, which is a clearly-attributed historical quote from the M7a Dated_History_Entry (carrying its M7a git commit and date and labelled as not re-measured) rather than a fresh Benchmark_Run on the Benchmark_Host.
2. THE M10_Documentation SHALL present each measured throughput number to three significant figures and SHALL NOT round any throughput number upward to overstate performance, and SHALL compute every derived ratio from the unrounded measured values.
3. IF a throughput number in the M10_Documentation cannot be traced either to a Benchmark_Run on the Benchmark_Host or to a clearly-attributed historical quote (the Long_Prompt_Stock_Quote, carrying its M7a commit and date and labelled as not re-measured), THEN THE M10_Documentation SHALL be treated as failing the milestone gate and the untraceable number SHALL be identified as rejected.
4. THE M10_Documentation SHALL present all performance evidence as plain text and tables only, containing zero embedded or referenced media artifacts.
5. THE M10_Change_Set SHALL exclude every media file, including any GIF, screenshot, image, video, or animation artifact, so that the count of such files added is zero.

### Requirement 8: Keep the milestone documentation-only

**User Story:** As the maintainer, I want M10 to touch only documentation and its tooling, so that the frozen runtime, toolchain, and fixtures stay exactly as released.

#### Acceptance Criteria

1. THE M10_Change_Set SHALL leave every file under `cobol/` byte-for-byte identical to the released baseline (the committed state of that file at the completion of milestone M9).
2. THE M10_Change_Set SHALL leave every file under `toolchain/` byte-for-byte identical to the released baseline (the committed state of that file at the completion of milestone M9).
3. THE M10_Change_Set SHALL leave every file under `tests/fixtures/` byte-for-byte identical to the released baseline (the committed state of that file at the completion of milestone M9).
4. THE M10_Change_Set SHALL add no new foreign call (a CALL to a C library entry point) beyond those present in the released baseline, keeping the set of distinct C library entry points called from COBOL unchanged.
5. THE M10_Change_Set SHALL restrict its modifications to files under `docs/`, the `README.md`, the `Makefile`, the test-suite runner `scripts/run-tests.sh`, the offline tooling under `tools/` and `tests/`, and the spec and steering artefacts under `.kiro/`; it SHALL NOT modify any other file under `scripts/`, so the launcher stays frozen.
6. IF any file under `cobol/`, `toolchain/`, or `tests/fixtures/` differs from the released baseline, THEN THE M10_Change_Set verification SHALL report failure, identify the changed path, and the milestone SHALL not be accepted.
7. IF any file outside `docs/`, the `README.md`, the `Makefile`, the test-suite runner `scripts/run-tests.sh`, `tools/`, `tests/`, and `.kiro/` is modified (this permits only `scripts/run-tests.sh` under `scripts/`, so the launcher and every other script stay frozen), THEN THE M10_Change_Set verification SHALL report failure, identify the out-of-scope path, and the milestone SHALL not be accepted.

### Requirement 9: Add the Long_Prompt second benchmark scenario

**User Story:** As a reader, I want a second benchmark scenario on a longer prompt added to the benchmark report, so that I can see how the runtime performs on a longer context as well as on the short acceptance question, without the short-prompt numbers being disturbed.

#### Acceptance Criteria

1. THE Benchmark_Harness SHALL measure the Long_Prompt scenario fresh on the Patched_Build only, over one discarded warm-up Benchmark_Run then at least three timed Benchmark_Runs of the Long_Prompt (`tools.bench.LONG_PROMPT`) with the decode bounded to 8 emitted tokens (`--max-tokens 8`) at `OPENBLAS_NUM_THREADS=8`, timed by the same external stream method as the short-prompt rows (reusing `run_stream`, `reduce_stats`, and `decode_tps_from_stream`).
2. WHEN the Benchmark_Harness completes the Long_Prompt timed Benchmark_Runs, THE Benchmark_Harness SHALL confirm that every timed run emitted exactly 8 ids and that all timed runs emitted the same id sequence.
3. IF any Long_Prompt timed Benchmark_Run emits other than 8 ids, or the timed runs do not all emit the same id sequence, THEN THE Benchmark_Harness SHALL report the discrepancy, retain the existing `docs/benchmarks.md` unchanged, and terminate with a non-zero exit code.
4. THE Benchmarks_Doc SHALL carry a "## Long prompt (second scenario)" section containing a short intro stating the scenario stresses a longer context (161 prompt tokens in, 8 emitted tokens out) at 8 threads, and a table with a patched row (measured today, 8 threads, the external stream method, the decode tok/s median with its minimum and maximum to three significant figures, the date, and the git commit) and a stock row that is the Long_Prompt_Stock_Quote (the M7a commit and date, 8 threads, 0.01 tok/s, measured with the runtime's own internal timers and labelled as not re-measured).
5. THE Benchmarks_Doc SHALL state the Long_Prompt decode speedup as the Lower_Bound_Speedup ("at least Nx", where N is the patched decode median divided by 0.015 to three significant figures), SHALL state in one sentence that the M7a stock figure is shown to two decimals so its true value is below 0.015 and the real speedup is larger than patched divided by 0.015, and SHALL state in one sentence that the two sides used different timing methods (patched: external wall clock on the token stream today; stock: the runtime's own internal timers in M7a) and that the stock Long_Prompt figure was not re-measured because a single stock Long_Prompt run takes hours.
6. THE Benchmark_Harness SHALL insert the Long_Prompt section additively and idempotently: it SHALL place the section after the short-prompt M10 "## Commands" block and before the M7a Dated_History_Entry heading, and WHERE a "## Long prompt (second scenario)" section already exists it SHALL replace that section in place rather than duplicating it, leaving the short-prompt M10 section (its Results_Table and the headline speedup) and every Dated_History_Entry byte-for-byte unchanged.
