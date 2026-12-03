# Implementation Plan: M10 docs refresh

## Overview

Convert the feature design into a series of prompts for a code-generation LLM that
will implement each step with incremental progress. Make sure that each prompt
builds on the previous prompts, and ends with wiring things together. There
should be no hanging or orphaned code that isn't integrated into a previous step.
Focus ONLY on tasks that involve writing, modifying, or testing code.

M10 is the **documentation-only** closing milestone. The runtime, the toolchain,
and the fixtures are frozen; M10 changes only prose, tables, the `Makefile`, and
the offline Python tooling that produces and guards them. It ships three things:

1. A re-measured benchmark of the built `build/cobotron` and a freshly built
   `build/cobotron-stock`, on the Acceptance_Prompt, at the thread settings
   `{host nproc, 1}`, confirming the 7 acceptance ids on every run.
2. A rewritten `docs/benchmarks.md` with a stock row and a patched row at each
   thread setting, the headline speedup at the nproc setting, the environment and
   exact commands, and the M7a / M7b reports kept verbatim as history.
3. A rewritten `README.md` and a new, fast `make check-docs` guard.

The implementation language is **Python** (the two new modules under `tools/` and
their property drivers under `tests/python/`), **Make** (three new `Makefile`
targets and the `scripts/run-tests.sh` suite rows), and **Markdown**
(`docs/benchmarks.md` and `README.md`). No COBOL is written or built as source,
and no new foreign call is added.

Ordering is driven by the design's "Sequencing" section and the steering rules:

- The two new Python modules and their property drivers are built and tested
  **first**, as pure, fast, offline code. `tools/check_docs.py` (+ its driver) and
  `tools/bench_m10.py`'s pure core (+ its driver) are independent files, so their
  first tasks run in parallel (Wave 0); only same-file follow-ups serialize.
- The harness and its tests are **committed before any benchmark is run**, because
  `tools.bench_m10` refuses to write `docs/benchmarks.md` when a tracked file under
  `cobol/`, `toolchain/`, `tools/`, or `tests/` has uncommitted changes. Per-task
  commits (the `Commit:` trailer on every task) satisfy this: by the measurement
  task, `tools/` and `tests/` are clean. The dirty check deliberately excludes
  `docs/`, `README.md`, and `.kiro/`, so the README rewrite and this spec may
  change in parallel with the run.
- COBOL is **never built in parallel** (steering): the Stock_Build is produced by
  the dedicated `build/cobotron-stock` target (system `cobc`, separate output and
  a separate `build/obj-stock/` object dir) built serially, and the measurement
  does not relink the patched binary in parallel.
- Per-task gates run property tests at the **fast** profile via `make t` (which
  sets `COBOTRON_PBT=fast`); the checkpoint and the gate run them at the **full**
  profile via `make test-m1` / `make test` (the suite leaves `COBOTRON_PBT` unset,
  which `harness.py` treats as full, ~200 examples).

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<command>` -> last line `<line>`,
  exit <code>". The task is done only after the gate has run and its last lines
  and exit code are shown. A clean compile or the mere existence of a file is
  never a gate — the printed line must prove behaviour. Every gate is a `make`
  command.
- A per-task test uses the smallest input that proves the point and stays under a
  minute; full model runs and full property sweeps happen only at the checkpoint
  and the final gate.
- Documentation that a task changes rides in the **same** task.
- Property tests follow the `tests/python/harness.py` shape (a `Run`, `Run.check`,
  `Run.property`, `Run.finish(driver_name(__file__))`) and print
  `<NAME> TESTS: all passed` on success (exit 0). `test_check_docs.py` ->
  `CHECK-DOCS`, `test_bench_m10.py` -> `BENCH-M10`. Each property function carries
  a comment `# Feature: m10-docs-refresh, Property N: <title>`.

## Tasks

- [x] 1. The documentation guard (`tools.check_docs`)

  - [x] 1.1 Implement the `check_docs` pure helpers and their property tests
    - Create `tools/check_docs.py` with the four pure helpers from the design's
      "`tools.check_docs`" section: `extract_repo_links(markdown, placeholder_marker)`
      (Markdown `[text](target)` links, keeping only repository-relative targets:
      drop `http:`/`https:`/`mailto:` schemes, pure `#...` anchors, and the
      Video_Placeholder marker; strip any `#fragment` before resolution),
      `unresolved_links(links, repo_root)` (links whose stripped target does not
      exist under `repo_root`), `extract_tok_s_numbers(markdown)` (every numeric
      token immediately preceding `tok/s`, as the verbatim string), and
      `unmatched_numbers(numbers, benchmarks_text)` (the tok/s numbers whose exact
      string is not a substring of the benchmarks text). Define the Video_Placeholder
      marker constant (a comment-style marker such as `<!-- DEMO_VIDEO_URL -->`
      carrying no live URL).
    - Create `tests/python/test_check_docs.py` using `harness.py`, implementing
      **Property 6** (check-docs reports no link failure exactly when every
      repository-relative link with its fragment stripped resolves; the placeholder
      is never reported — validates R6.3, R6.5) and **Property 7** (no number
      failure exactly when every README tok/s number appears verbatim in the
      benchmarks text — validates R6.4), plus unit examples: an existing vs a
      missing repository-relative link, an external link and a bare anchor both
      ignored, the placeholder never flagged, a present and an absent tok/s number.
    - _Requirements: 6.3, 6.4, 6.5, 6.6_
    - _Design: "Components and Interfaces -> `tools.check_docs`"; "Correctness Properties 6, 7"; "Testing Strategy -> Property tests"_
    - Gate: `make t T=tests/python/test_check_docs.py` -> last line `CHECK-DOCS TESTS: all passed`, exit 0
    - Commit: `test(m10): check-docs link and tok/s pure helpers with property tests`

  - [x] 1.2 Implement `check_docs.main` and its exit-code property
    - Add `main(argv)` to `tools/check_docs.py` as the design specifies: read
      `README.md` and `docs/benchmarks.md` (a read failure names the unreadable
      file and exits non-zero, R6.8); run the two checks; on success print the
      single line `check-docs: ok` and exit 0 (R6.2); on failure print each
      unresolved link with its referenced path (R6.3) and each unmatched tok/s
      number (R6.4), then exit non-zero. It loads no model, runs no runtime, and
      touches no network (R6.6), completing in well under 10 s (R6.7). Add `main`
      to `tests/python/test_check_docs.py` as **Property 8** (`main` returns zero
      and prints one success line exactly when there is no unresolved link and no
      unmatched number, and non-zero otherwise — validates R6.2, R6.3, R6.4), plus
      unit examples driving `main` over temp README/benchmarks pairs: a good pair
      passes with one line and exit 0; a broken link and an unbacked number each
      fail with the specific diagnostic; an unreadable path exits non-zero.
    - _Requirements: 6.2, 6.3, 6.4, 6.7, 6.8_
    - _Design: "Components and Interfaces -> `tools.check_docs` -> `main`"; "Correctness Properties 8"; "Error Handling"_
    - Gate: `make t T=tests/python/test_check_docs.py` -> last line `CHECK-DOCS TESTS: all passed`, exit 0
    - Commit: `feat(m10): check_docs main with exit-code property`

- [x] 2. The benchmark harness pure core (`tools.bench_m10`)

  - [x] 2.1 Implement variant classification, number formatting, and data models
    - Create `tools/bench_m10.py` importing the reused pure helpers from
      `tools.bench` that survive the M8c timer removal (`trace_ids`, `ids_match`,
      `median`, `ACCEPTANCE_ANSWER_IDS`, `ACCEPTANCE_PROMPT`, `read_cpu_model`,
      `read_cobc_version`, `REPO_ROOT`, `atomic_output`); it does NOT reuse
      `execute_run`/`parse_timing`/`prefill_tps`/`decode_tps` (they parsed the
      `cobotron:` timing block M8c deleted) and provides its own external stream
      timing, including the pure `decode_tps_from_stream(n_tokens, first_t,
      last_t)` helper. Implement the `Stats`,
      `VariantRow`, `StockProvenance`, and `M10Front` dataclasses and the constants
      (`TOOLCHAIN_LIB`, `REQUIRED_THREAD_SETTINGS = (1,)`, `DEFAULT_REPS = 3`,
      `NOT_MEASURED`, the `PATCHED_BUILD`/`STOCK_BUILD`/`INDETERMINATE` labels; the
      headline thread count is read at run time, not hardcoded). Implement the pure
      helpers `classify_build_variant(libcob_path, duplicates, toolchain_lib)`
      (`INDETERMINATE` when the path is absent or duplicates is true; `PATCHED_BUILD`
      when under `toolchain_lib`; `STOCK_BUILD` otherwise), `format_sig3(value)`
      (three significant figures by truncation toward zero; `None` -> the
      `not measured` text; never increases magnitude), `speedup_unrounded(patched,
      stock)` (`patched / stock` from the raw inputs; `None` on a missing or zero
      operand), and `format_speedup(patched, stock)` (the explicit-division string
      `"<patched 3sf> tok/s / <stock 3sf> tok/s = <quotient 3sf>x"` with the quotient
      computed from the unrounded operands).
    - Create `tests/python/test_bench_m10.py` using `harness.py`, implementing
      **Property 1** (variant classification follows the libcob path — validates
      R2.1, R2.2, R2.3, R2.5), **Property 2** (`format_sig3` carries three sig figs
      and parses back to no greater than the input — validates R4.1, R7.2), and
      **Property 3** (the reported speedup equals the quotient of the raw
      throughputs, not of their displayed forms, and is not-computed on a missing or
      zero operand — validates R4.5, R4.6, R7.2), plus unit examples: a
      `build/toolchain/lib/libcob.so.4` path -> `PATCHED_BUILD`, a `/usr/lib/...`
      path -> `STOCK_BUILD`, `None`/duplicate -> `INDETERMINATE`;
      `format_sig3(0.036045)` -> `"0.0360"`; the explicit-division speedup string shape.
    - _Requirements: 2.1, 2.2, 2.3, 2.5, 4.1, 4.5, 4.6, 7.2_
    - _Design: "Components and Interfaces -> `tools.bench_m10`"; "Data Models"; "Correctness Properties 1, 2, 3"_
    - Gate: `make t T=tests/python/test_bench_m10.py` -> last line `BENCH-M10 TESTS: all passed`, exit 0
    - Commit: `test(m10): bench_m10 variant, sig-fig, and speedup helpers with property tests`

  - [x] 2.2 Implement stats reduction, id confirmation, and report assembly
    - Add to `tools/bench_m10.py` the remaining pure helpers: `reduce_stats(values)`
      (returns `(minimum, median, maximum)` over the computed non-`None` values,
      median delegated to `tools.bench.median`; all `None` when nothing is
      computable), `stock_provenance_matches(preserved, host, thread_settings)`
      (true only when the preserved record's host equals `host`, its thread-setting
      set equals `thread_settings`, and it carries a git commit; false otherwise),
      `extract_history(existing_doc)` (the substring of `docs/benchmarks.md` from
      the first dated history heading — the M7a `# COBOTRON benchmark report (M7a)`
      heading — onward, unchanged character-for-character), and
      `build_m10_report(front, history)` (assemble the title, environment block
      naming the CPU, each variant's GnuCOBOL version, the exact OPENBLAS_NUM_THREADS
      values, the 42-prompt / 7-emitted token counts and the one-line KV-growth note;
      the Results_Table rendered from `front.rows` with the Decode (tok/s) and
      Time to first token (s) columns; the headline decode-only speedup line via
      `format_speedup` at the nproc setting with the one line stating the launcher
      runs `OPENBLAS_NUM_THREADS=$(nproc)`; the note that the numbers are measured
      externally over the streamed tokens, that the Time_To_First_Token includes
      model load, and that the M7a numbers used the runtime's internal timers
      removed in M8c; the same-host/prompt/threads note; the exact build and
      measurement commands; then `history` appended verbatim).
    - Extend `tests/python/test_bench_m10.py` with **Property 4** (`reduce_stats`
      returns `minimum <= median <= maximum`, each the matching order statistic of
      the computed values, all not-computed when nothing is computable — validates
      R1.3, R1.4) and **Property 5** (a run is accepted only when the observed ids
      equal the expected fixture ids exactly and in order, via the reused
      `ids_match`; any reordering, truncation, extension, or alteration is rejected
      — validates R1.5, R1.6), plus unit examples: `extract_history` returns the M7a
      heading onward unchanged; `stock_provenance_matches` is false when the commit
      is absent.
    - _Requirements: 1.3, 1.4, 1.5, 3.2, 3.3, 3.4, 4.2, 4.4, 4.7, 4.8, 4.9, 4.10_
    - _Design: "Components and Interfaces -> `tools.bench_m10` (pure helpers)"; "Correctness Properties 4, 5"; "Data Models"_
    - Gate: `make t T=tests/python/test_bench_m10.py` -> last line `BENCH-M10 TESTS: all passed`, exit 0
    - Commit: `feat(m10): bench_m10 stats, id confirmation, and report assembly with property tests`

- [x] 3. The benchmark harness I/O, CLI, and make targets

  - [x] 3.1 Implement the measurement I/O, `main`, and the `bench-m10` / `build/cobotron-stock` targets
    - Add to `tools/bench_m10.py` the I/O layer and CLI from the design:
      `resolve_libcob(binary)` (`ldd` the binary, return the resolved `libcob` path
      and whether more than one distinct `libcob` resolved; `(None, False)` on
      failure, feeding `INDETERMINATE`, R2.5), `git_commit()` (`git rev-parse
      --short HEAD`, a clean short hash with no `-dirty` suffix, R4.3),
      `tree_is_clean_for_measurement()` (clean only when no tracked file under
      `cobol/`, `toolchain/`, `tools/`, or `tests/` has uncommitted changes;
      excludes `docs/`, `README.md`, `.kiro/`), `assert_patched_undisturbed(patched,
      toolchain_lib)` (re-classify `build/cobotron` after the stock build and raise
      if it no longer classifies `PATCHED_BUILD`), `run_stream(binary, threads)`
      (spawn `[binary, --prompt, Acceptance_Prompt, --no-tui, --trace-ids]` with
      `OPENBLAS_NUM_THREADS=threads`, record a monotonic start at spawn, read the
      stdout pipe chunk by chunk recording each chunk's arrival time, read the
      emitted ids off stderr with `trace_ids`, and return the Time_To_First_Token
      `first_chunk - start` and the decode throughput
      `decode_tps_from_stream(emitted, first_chunk, last_chunk)`),
      `measure_binary(binary, variant, threads, reps, warmup=...)` (one discarded
      warm-up `run_stream` when `warmup`, then `reps` timed `run_stream`s at
      `OPENBLAS_NUM_THREADS=threads`, confirming ids per run with `ids_match`; a
      non-zero exit, empty ids, fewer than two stdout chunks, or an id mismatch
      aborts with a diagnostic naming the variant/threads/rep, a non-zero exit, and
      no overwrite of a prior report, R1.6, R1.7), and `main(argv)` (flags
      `--patched` default `build/cobotron`, `--stock` default `build/cobotron-stock`
      measured only when present, `--reps` default 3, `--threads` default the host
      nproc and 1; capture the clean commit and call `tree_is_clean_for_measurement`
      first, aborting with a diagnostic listing the offending paths and a non-zero
      exit when dirty; classify each binary, refusing `INDETERMINATE`; measure the
      patched build first with one discarded warm-up then the stock build so the
      shared weight file is cached for both; reduce each run's decode throughput and
      Time_To_First_Token to min/median/max; write `docs/benchmarks.md` atomically
      with `extract_history` preserved; print a final
      `bench-m10: wrote docs/benchmarks.md` on success).
    - Add two `Makefile` targets: `bench-m10` (`@$(PY) -m tools.bench_m10`; phony;
      depends on `build/cobotron`; a `##` help line marking it a slow,
      checkpoint-only target kept out of `make test`), and `build/cobotron-stock`
      (mirror the `build/cobotron` link line but force `COBC := cobc`, empty
      `NATIVE_FLAGS`, no rpath, output `build/cobotron-stock`, objects under a
      separate `build/obj-stock/` so the patched binary and `build/obj/` stay
      byte-untouched). Do not add `build/cobotron-stock` as a `bench-m10` dependency
      (it is built in its own serial step). This task edits `tools/bench_m10.py`
      (a guard path), so before its commit the tree is dirty under `tools/`, which
      is exactly the condition the gate exercises.
    - _Requirements: 1.1, 1.2, 1.6, 1.7, 2.4, 2.5, 3.1, 3.3, 3.4, 4.3_
    - _Design: "Components and Interfaces -> `tools.bench_m10` (I/O)"; "Makefile targets"; "Error Handling"; "Key design decisions -> separate stock output"_
    - Gate (run before this task's commit, while `tools/bench_m10.py` is uncommitted):
      `make bench-m10` -> aborts before measuring, last line begins
      `bench-m10: refusing to measure` and names the dirty path under `tools/`,
      exit non-zero (proves the dirty-tree guard fast, with no model run).
    - Commit: `feat(m10): bench_m10 measurement I/O, CLI, and bench-m10/stock targets`

- [x] 4. Wire the guard and property drivers into the M1 suite

  - [x] 4.1 Add the `check-docs` target and the two property-driver suite rows
    - Add the `Makefile` target `check-docs` (`@$(PY) -m tools.check_docs`; phony;
      a `##` help line; fast and offline), making the guard invokable as
      `make check-docs` (R6.1). Add two rows to the `scripts/run-tests.sh` `TESTS`
      here-doc so `make test` runs the two new property drivers at the full profile:
      `check-docs-props|$PY tests/python/test_check_docs.py|CHECK-DOCS TESTS: all passed`
      and `bench-m10|$PY tests/python/test_bench_m10.py|BENCH-M10 TESTS: all passed`.
      Do **not** yet add the `make check-docs` real-run row — `README.md` and
      `docs/benchmarks.md` are not consistent until tasks 6.1 and 7.1, so that row
      is added in the final gate task (8.1). This task edits the M1-suite file, so
      its gate runs the M1 suite; `make lint` (inside that suite) now lints the new
      `tools/` and `tests/python/` modules for the first time (R8.5).
    - _Requirements: 6.1, 8.5_
    - _Design: "Makefile targets"; "Architecture -> Files and the change set"; "Testing Strategy -> Lint"_
    - Gate: `make test-m1` -> last line `M1 TESTS: all passed`, exit 0
    - Commit: `build(m10): check-docs target and property drivers in the M1 suite`

- [x] 5. Checkpoint - full property runs and the M1 suite
  - Ensure all tests pass, ask the user if questions arise. Run the two new
    property drivers at the **full** profile through the M1 suite (the suite leaves
    `COBOTRON_PBT` unset, which `harness.py` treats as full, >= 200 examples, above
    the 100-iteration floor the design requires). This is the first full sweep of
    Properties 1-8; it changed no files beyond those already committed, so the M1
    suite is the warranted scope.
  - _Requirements: 1.3, 1.4, 1.5, 2.1, 2.2, 2.3, 2.5, 4.1, 4.5, 4.6, 6.2, 6.3, 6.4, 7.2_
  - Gate: `make test-m1` -> last line `M1 TESTS: all passed`, exit 0

- [x] 6. Build the stock binary and measure both builds

  - [x] 6.1 Build `build/cobotron-stock` serially, then run `make bench-m10`
    - This is the slow checkpoint (~1 h; the Stock_Build decode is very slow).
      Preconditions: `tools/`, `tests/`, and the `Makefile` targets are committed
      (tasks 1-4), so `tree_is_clean_for_measurement` passes and the recorded commit
      describes exactly the measured binary and harness. First build the Stock_Build
      **serially** with `make build/cobotron-stock` (system `cobc`, separate output
      and `build/obj-stock/`; never run alongside another COBOL build). Then run
      `make bench-m10`, which: classifies both binaries by their resolved `libcob`,
      runs `assert_patched_undisturbed` to prove the separate-output stock build left
      `build/cobotron` and `build/obj/` untouched, measures the patched build over
      >= 3 reps and the stock build over 1 run per setting at `{nproc, 1}`, confirms
      the 7 acceptance ids on every run, reduces to min/median/max, computes the
      headline speedup at the nproc setting from unrounded values, and writes
      `docs/benchmarks.md` with the stock and patched rows at each thread setting,
      the environment (CPU, per-variant GnuCOBOL version, exact OPENBLAS_NUM_THREADS
      values, 42 prompt / 7 emitted token counts, the KV-growth note), the exact
      build and measurement commands, and the M7a / M7b reports preserved verbatim.
      The README rewrite (task 7.1) may be written in parallel with this run; it is
      excluded from the dirty check and read by neither binary.
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 2.1, 2.2, 2.3, 2.4, 2.5, 3.1, 3.3, 3.4, 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7, 4.8, 4.9, 4.10, 7.1, 7.2, 7.4_
    - _Design: "Architecture -> Measurement flow"; "Testing Strategy -> Sequencing"; "Key design decisions"_
    - Gate: `make bench-m10` -> last line `bench-m10: wrote docs/benchmarks.md`, exit 0
      (the slow measurement checkpoint; the preceding serial `make build/cobotron-stock`
      must have produced the stock binary so both rows are measured).
    - Commit: `docs(m10): re-measured stock and patched benchmark report`

  - [x] 6.2 Add the long-prompt second scenario to docs/benchmarks.md
    - The maintainer wants a second benchmark scenario on a longer prompt, added
      **additively** without re-measuring the short prompt (R9). Extend
      `tools/bench_m10.py` with a `--long` flag that measures only the
      Patched_Build fresh on the fixed `tools.bench.LONG_PROMPT` (161 chat-templated
      prompt tokens in) with the decode bounded to 8 emitted tokens
      (`--max-tokens 8`) at `OPENBLAS_NUM_THREADS=8`: one discarded warm-up then
      `>= 3` timed runs, reusing `run_stream` / `reduce_stats` /
      `decode_tps_from_stream`, confirming every rep emits exactly 8 ids and that
      all reps emit the SAME id sequence (abort with a diagnostic otherwise). Add
      the pure helpers `build_long_prompt_section(...)` (the intro, the two-row
      table with the measured patched row and the Long_Prompt_Stock_Quote stock
      row quoted from the M7a commit/date at 0.01 tok/s, the Lower_Bound_Speedup,
      the lower-bound sentence, and the two-timing-methods / not-re-measured
      sentence), `format_lower_bound_speedup(patched_median)` (`"at least " +
      format_sig3(patched/0.015) + "x"`, or the not-measured text when `None`), and
      `insert_long_prompt_section(existing_doc, section)` (idempotent insert/replace
      after the short-prompt "## Commands" block and before the M7a history, leaving
      the short-prompt section and the M7a/M7b history byte-for-byte unchanged); and
      the constants `M7A_LONG_STOCK_DISPLAY = 0.01`, `STOCK_ROUND_UPPER = 0.015`,
      `M7A_LONG_STOCK_THREADS = 8`, `LONG_PROMPT_TOKENS = 161`,
      `LONG_PROMPT_MAX_TOKENS = 8`, `LONG_PROMPT_THREADS = 8`, and the M7a
      commit/date (`0c50610` / `2026-11-20`, from `git log --follow --
      docs/benchmarks.md`). Add the phony `Makefile` target `bench-m10-long`
      (`@$(PY) -m tools.bench_m10 --long`) with a `##` help line marking it a
      checkpoint-only, patched-only, few-minute target kept out of `make test`. Add
      a property for `format_lower_bound_speedup` to
      `tests/python/test_bench_m10.py` (Property 10, tagged `# Feature:
      m10-docs-refresh, Property 10: ...`) plus a unit example, kept fast per task.
      Do not touch anything under `cobol/`, `toolchain/`, or `tests/fixtures/`, and
      add no new foreign call. Commit the spec + harness + tests + Makefile BEFORE
      measuring (the dirty-tree guard checks `tools/` and `tests/`), then run the
      measurement.
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 7.1, 7.2, 7.3, 8.1, 8.2, 8.3, 8.4_
    - _Design: "Overview (third report component)"; "Key design decisions -> The Long_Prompt second scenario"; "Components and Interfaces -> `tools.bench_m10` (new pure helpers, `measure_long_prompt`, `_run_long`)"; "Makefile targets -> `bench-m10-long`"; "Correctness Properties 10"_
    - Gate: `make bench-m10-long` -> last line `bench-m10: wrote docs/benchmarks.md`, exit 0
      (patched-only, bounded to 8 tokens, a few minutes; the short-prompt Results
      table and the 99.5x line stay unchanged and the M7a/M7b history is intact).
    - Commit: `docs(m10): add long-prompt scenario with lower-bound speedup`

- [x] 7. Rewrite the README for a first-time reader

  - [x] 7.1 Rewrite `README.md` as the project showcase and copy the results tables from the benchmark report
    - Replace `README.md` with the showcase document (up to ~250 lines; detail lives
      in `docs/` and the spec via links), with the 14 sections in the exact order
      from the design's "README structure": (1) title + the subtitle "An LLM
      inference engine. Written in COBOL." + the invisible `<!-- DEMO_VIDEO_URL -->`
      marker, no visible demo section (R5.1, R5.2); (2) a three-sentence overview
      (Llama 3.2 1B Instruct, 16 layers, GnuCOBOL; no C in the runtime; token-for-token
      parity with transformers) plus the headline-performance sentence linking the
      Performance section (R5.1, R5.3); (3) a verbatim plain-mode terminal transcript
      (R5.4 criterion); (4) a "by the numbers" list, each fact with the command that
      produces it (R5.5 criterion); (5) the verbatim "Why" paragraph; (6) the largest
      "Built with Kiro" section — the M1–M10 milestones table (plain-words
      description, a resolving `.kiro/specs/` link, the roadmap gate), a steering
      per-file line linking `.kiro/steering/`, a hooks table for the three
      `.kiro/hooks/*.json`, and the two file-grounded stories (numpy oracle
      `tools/oracle.py`; the `-fnative-float` patch `toolchain/native-float.patch`
      proven by the `test-native-*` targets) (R5.6 criterion); (7) "How it works",
      the ordered pipeline with an ASCII diagram mapped to `cobol/` files (R5.7
      criterion); (8) the no-C rule, OpenBLAS + glibc from `cobol/blas.cob` and
      `cobol/platform.cob`, enforced by `tests/python/test_ffi_audit.py`, the only C
      being the `toolchain/` patch (R5.8 criterion); (9) the compiler flag, linking
      `toolchain/native-float.README.md` and `docs/benchmarks.md` (R5.9 criterion);
      (10) correctness and testing, naming `make test` and linking `docs/testing.md`
      (R5.10 criterion); (11) quick start using only the existing M9 commands
      (`./install.sh`, its make targets, `scripts/cobotron-tui.sh`, the
      `--prompt`/`--no-tui` one-shot, Ctrl-C to quit) introducing no new make target,
      prerequisites first — a Linux machine, the Hugging Face token **optional**
      (ungated mirror default), enough disk for the weights, the slow one-time steps —
      linking `docs/toolchain.md` (R5.11 criterion); (12) Performance, the
      short-prompt and long-prompt Results_Tables copied value-for-value from
      `docs/benchmarks.md` with the date and CPU model (R5.12 criterion); (13)
      limitations — a 1B model that often returns wrong answers, CPU-only, Linux-only,
      weights not bundled (downloaded on install), usable only with the patched
      compiler, the wide-terminal note (R5.13 criterion); (14) the MIT project
      license, the GPL-3.0 compiler patch, and the Meta Llama 3.2 Community License
      for the weights (R5.14 criterion). Every repository-relative link must resolve
      and every tok/s number must appear verbatim in `docs/benchmarks.md`, which the
      gate enforces.
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 5.11, 7.4, 7.5_
    - _Design: "Components and Interfaces -> README structure"; "Components and Interfaces -> `tools.check_docs`"_
    - Gate: `make check-docs` -> last line `check-docs: ok`, exit 0
      (proves every repository-relative README link resolves and every tok/s number
      is backed by the re-measured `docs/benchmarks.md` from task 6.1).
    - Commit: `docs(m10): first-time-reader README`

- [x] 8. Final gate - wire check-docs into the suite and verify scope

  - [x] 8.1 Add the `check-docs` suite row, run `make test`, and verify scope
    - Add the real-run row to the `scripts/run-tests.sh` `TESTS` here-doc so the
      milestone suite guards the live docs:
      `check-docs|"$MAKE_CMD" -s --no-print-directory check-docs|check-docs: ok`.
      It passes now that `README.md` and `docs/benchmarks.md` are consistent (tasks
      6.1, 7.1). Then run the milestone gate `make test` (the full M1-M5 suite,
      including the two property drivers at the full profile and the `make check-docs`
      real run) and verify scope with `git diff` against the M9 baseline: every file
      under `cobol/`, `toolchain/`, and `tests/fixtures/` is byte-for-byte unchanged
      (R8.1, R8.2, R8.3, R8.6), no new foreign call was added (R8.4, confirmed by the
      unchanged `cobol/` tree and the FFI-audit hook), and nothing outside `docs/`,
      `README.md`, `Makefile`, `tools/`, `tests/`, and `.kiro/` changed (R8.5, R8.7).
      This is the M10 milestone gate.
    - _Requirements: 6.1, 6.2, 8.1, 8.2, 8.3, 8.4, 8.5, 8.6, 8.7_
    - _Design: "Makefile targets"; "Architecture -> Guard flow"; "Error Handling -> Scope violations"_
    - Gate: `make test` -> last line `M5 TESTS: all passed`, exit 0
      (the milestone gate: the whole suite, including the new `check-docs` row,
      green; the scope `git diff` shows no change under `cobol/`, `toolchain/`,
      or `tests/fixtures/` and nothing out of the allowed directories).
    - Commit: `build(m10): guard docs in the M1 suite; close milestone`

## Notes

- **Tests are gates, not optional (project convention over the generic workflow).**
  Every prior spec in this repo (M1-M9) makes property and unit tests mandatory
  per-task gates rather than marking them with `*`, because the steering requires a
  behavioural gate per task. M10 follows that convention, so no sub-task is marked
  optional.
- **Property grouping.** Each correctness property is implemented and named in the
  task that builds the code it validates (Properties 6-7 in task 1.1, 8 in 1.2,
  1-3 in 2.1, 4-5 in 2.2), tagged `# Feature: m10-docs-refresh, Property N: ...`.
  Per-task gates run them fast (~50 examples via `make t`); the checkpoint (task 5)
  and the gate (task 8) run them full (>= 200 examples via the suite).
- **Commit before measure.** The per-task `Commit:` trailers on tasks 1-4 ensure
  `tools/` and `tests/` are clean before task 6 runs the benchmark, which is what
  lets `tools.bench_m10` record a clean commit and refuse a dirty tree. The dirty
  check excludes `docs/`, `README.md`, and `.kiro/`, so task 7's README rewrite may
  proceed in parallel with task 6's run.
- **No parallel COBOL builds.** The Stock_Build (task 6.1) is built serially with
  its own output and object directory; the measurement never relinks the patched
  binary in parallel, and `assert_patched_undisturbed` proves the patched binary
  survived byte-untouched.
- **Checkpoints and the slow gate.** Task 5 is the full-property checkpoint; task
  6.1 is the slow measurement checkpoint (~1 h); task 8.1 is the milestone gate
  (`make test` green plus the scope diff). All other per-task gates are fast and
  offline.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "2.1"] },
    { "id": 1, "tasks": ["1.2", "2.2"] },
    { "id": 2, "tasks": ["3.1"] },
    { "id": 3, "tasks": ["4.1"] },
    { "id": 4, "tasks": ["6.1"] },
    { "id": 5, "tasks": ["7.1"] },
    { "id": 6, "tasks": ["8.1"] }
  ]
}
```
