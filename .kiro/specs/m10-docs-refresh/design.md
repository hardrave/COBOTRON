# Design Document

## Overview

M10 is the documentation-only closing milestone. The runtime, the toolchain, and the fixtures are frozen; M10 changes only prose, tables, and the offline tooling that produces and guards them. It delivers three things:

1. A re-measured benchmark of the built `build/cobotron` on the Acceptance_Prompt, at the OpenBLAS thread settings `{host nproc, 1}` (the launcher's nproc setting as the headline, plus the single-thread setting), reporting the median, minimum, and maximum prefill and decode throughput over at least three timed runs, confirming the acceptance ids on every run, and labelling every measurement with the Build_Variant it was taken from.
2. A rewritten `docs/benchmarks.md` carrying a Results_Table with a stock row and a patched row at each thread setting, a headline per-phase speedup computed from unrounded values, the environment and exact commands, and the M7a / M7b reports kept verbatim as history.
3. A rewritten `README.md` for a first-time reader, plus a new fast `make check-docs` target that fails on a broken repository-relative README link or a `tok/s` number in the README that the benchmark report does not back.

Nothing under `cobol/`, `toolchain/`, or `tests/fixtures/` is touched, no new foreign call is added, and no media file is produced. The milestone gate: `docs/benchmarks.md` carries both rows measured on this machine, the README is rewritten, `make check-docs` passes, and `make test` stays green.

### Research and grounding (read from the real repository)

- **The existing harness is `tools/bench.py` (`tools.bench`).** It spawns `build/cobotron`, parses four `cobotron:`-prefixed stderr timing lines (`prompt ids`, `emitted ids`, `prefill seconds`, `decode seconds`), computes prefill/decode throughput, confirms the acceptance answer ids under `--trace-ids`, and writes the M7a-format `docs/benchmarks.md`. Its pure helpers — `parse_timing`, `trace_ids`, `prefill_tps`, `decode_tps`, `median`, `ids_match`, `run_args`, `run_env`, `execute_run`, `environment_record`, `read_cpu_model`, `read_cobc_version`, `ACCEPTANCE_ANSWER_IDS` — are already unit-tested in `tests/python/test_bench.py` and are reused by M10 rather than reimplemented. `make bench` runs it and is a ~2 h checkpoint-only target (kept out of `make test`).
- **The acceptance answer is 7 ids** (`ACCEPTANCE_ANSWER_IDS = (791, 6864, 315, 28702, 374, 73276, 13)`, mirroring `tests/fixtures/acceptance.json`), for the prompt `"What is the capital of Poland?"`. A full greedy decode of the Acceptance_Prompt therefore both measures throughput and yields the ids to confirm in one run — M10 uses a single unbounded greedy `--trace-ids` run per repetition, so every timed run is id-confirmed (R1.5).
- **The Makefile selects the compiler.** When `build/toolchain/bin/cobc` exists it is the Patched_Compiler and the build links the patched `libcob` under `build/toolchain/lib` through a baked-in rpath (`NATIVE_FLAGS` adds `-fnative-float`, the rpath, and `-lm`); otherwise the system stock `cobc` (3.1.2) links the system `libcob`. `make COBC=cobc ...` forces the stock compiler with no native flag and no rpath. The difference is observable in the built binary's resolved `libcob` path (what `ldd` reports), which is how M10 classifies the Build_Variant (R2).
- **The preserved M7a stock numbers** in `docs/benchmarks.md` were taken on a 13th Gen Intel Core i5-1335U with GnuCOBOL 3.1.2 at `OPENBLAS_NUM_THREADS` of 8 and of 1 (decode ~0.03–0.04 tok/s). The current `docs/benchmarks.md` also holds an M7b native-float report. Both must survive verbatim as history (R4.10).
- **`make lint`** already runs `ruff check` and `ruff format --check` over `tools/` and `tests/python/` with `ruff` pinned in `requirements.lock`; the new Python modules live there and inherit that lint (R8.5).
- **The test driver shape** is `tests/python/harness.py`: a driver builds a `Run`, records `Run.check(...)`, runs `@PBT @given(...)` properties through `Run.property(...)`, and ends with `Run.finish(driver_name(__file__))`, printing `<NAME> TESTS: all passed` on success (exit 0). `COBOTRON_PBT=fast` selects ~50 examples, `full` ~200. M10 follows this shape for both new drivers.
- **Real `.kiro/` artefacts** the README can link: per-milestone specs under `.kiro/specs/` (each with `requirements.md`, `design.md`, `tasks.md`), steering files under `.kiro/steering/` (`product.md`, `tech.md`, `structure.md`, `roadmap.md`, `workflow.md`, `foreign-calls.md`), and hooks under `.kiro/hooks/` (`no-c-source.json`, `cobc-syntax-on-save.json`, `ffi-audit-on-save.json`). All verified present.

### Key design decisions

- **A sibling harness, not an edit to `tools/bench.py`.** M10's measurement adds min/max (M7a reported median only), Build_Variant detection, the stock-provenance decision, a two-row Results_Table, git-commit capture, and preservation of the dated history. Rather than rewrite the M7a runner (which risks the verbatim history and the frozen M7a/M7b report format), M10 adds `tools/bench_m10.py` that *imports and reuses* `tools.bench`'s pure helpers. This keeps the proven parsing/throughput/id-compare logic in one place, leaves `make bench` reproducible, and confines M10's new logic to one new module. Editing `tools/bench.py` would also be in scope (it is under `tools/`), but a sibling is lower-risk.
- **Every timed run is a full greedy `--trace-ids` acceptance decode.** The answer is 7 ids, so an unbounded greedy decode is short on the patched build and still reproduces the exact ids (R1.5); on the stock build it is slow, which is why R3.3 permits a single run per setting. This folds the M7a "separate bounded throughput run + one unbounded check" into one run kind, so no measured run goes id-unconfirmed.
- **Re-measure the stock build on this host.** The preserved M7a stock row records host and thread settings but carries no per-row git commit, which the Results_Table requires (R4.3). The harness therefore measures a fresh Stock_Build on the Benchmark_Host (R3.3: one timed run per thread setting is acceptable), giving both rows identical provenance (same host, prompt, threads — R4.7). The M7a report is retained verbatim as a Dated_History_Entry (R4.10). The reuse path (R3.2) is implemented for completeness but is not exercised here because the preserved row lacks the commit the table needs (treated as incomplete provenance, R3.4).
- **The stock binary is built to a separate output and object directory, never clobbering the patched build.** The `build/cobotron` recipe links precompiled objects (`FW_OBJECTS`, `build/obj/sampler.o`, and `M8_OBJECTS`, all under `build/obj/`). Running `make COBC=cobc build/cobotron` would recompile those objects with the system cobc and overwrite both the patched objects under `build/obj/` and the patched `build/cobotron` — destroying the very binary M10 must measure as the Patched_Build. So the Stock_Build is produced by a dedicated target `build/cobotron-stock` that mirrors the `build/cobotron` link line but forces the stock compiler (`COBC=cobc`, empty `NATIVE_FLAGS`, no rpath) and writes to a separate output path (`build/cobotron-stock`) and a separate object directory (`build/obj-stock/`), leaving `build/obj/` and `build/cobotron` byte-untouched. After the stock binary is built, the flow re-runs the Build_Variant check on `build/cobotron` and asserts it still classifies as `PATCHED_BUILD`, proving the stock build did not disturb it.
- **Three significant figures by truncation toward zero.** Displaying throughput truncated (not rounded) to three significant figures is exactly three sig figs and can never overstate performance (R4.1, R7.2). Speedup quotients are computed from the unrounded throughputs and then likewise truncated for display (R4.6, R7.2).
- **Headline thread setting = the launcher's real setting (the host nproc).** The launcher `scripts/cobotron-tui.sh` runs the model with `OPENBLAS_NUM_THREADS="$(nproc)"` (one OpenBLAS thread per processor; its comment is `R15.5 -- one OpenBLAS thread per processor`), and the installer `install.sh` sets no thread count. The headline setting a reader actually gets is therefore the host's nproc, not a hardcoded 8, so the harness reads the host nproc and reports the headline speedup at that setting. Requirement 4.1 now requires the headline (nproc) and single-thread (1) rows only, so the measured thread settings are `{host nproc, 1}`; the 8-thread numbers are not re-measured and stay in the M7a history. `docs/benchmarks.md` states the reason in one line: the launcher runs the model with `OPENBLAS_NUM_THREADS=$(nproc)`, so the headline speedup is reported at that setting (R4.4).
- **The harness and its tests are committed before the benchmark is run.** The recorded commit must describe exactly the measured binary and harness, and the harness refuses to write a report from a dirty tree (Change 2 below), so the tasks are ordered to commit `tools/bench_m10.py` and its tests first; the benchmark run then records a clean commit. The README work and the spec are exempt from the dirty check, so they can change while the run proceeds.
- **`make check-docs` is a new, fast, pure-Python checker.** It is the one new make target M10 adds (R6.1); the README quick-start adds none (R5.4). It never loads the model, runs the runtime, or touches the network (R6.6) and completes in well under 10 s (R6.7).

## Architecture

M10 adds two offline Python modules and one make target, edits two documents and the Makefile, and adds two test drivers. No component of the frozen runtime is touched.

```mermaid
flowchart TD
    subgraph measure["Benchmark (checkpoint, slow)"]
        BM["tools.bench_m10<br/>(reuses tools.bench helpers)"]
        PB["build/cobotron<br/>(patched)"]
        SB["build/cobotron-stock<br/>(stock, COBC=cobc)"]
        BM -->|ldd + run x>=3, threads nproc/1| PB
        BM -->|ldd + run x1, threads nproc/1| SB
        BM -->|write + preserve history| DOC["docs/benchmarks.md"]
    end
    subgraph guard["make check-docs (fast, pure)"]
        CD["tools.check_docs"]
        RD["README.md"]
        CD -->|repo-relative links resolve?| RD
        CD -->|every tok/s in README present?| DOC
    end
    DOC -.->|Results_Table values copied| RD
```

Two independent flows:

- **Measurement flow** (`tools.bench_m10`, run by a new checkpoint target): classify each binary's Build_Variant by its resolved `libcob`, run the Acceptance_Prompt the required number of times at each measured thread setting (`{host nproc, 1}`), confirm ids, reduce to min/median/max, compute the headline speedup (at the nproc setting) from unrounded values, and write `docs/benchmarks.md` with both rows plus the preserved M7a/M7b history. Slow (runs the real model, especially the stock build), so a checkpoint cost, never in `make test`.
- **Guard flow** (`tools.check_docs`, run by `make check-docs`): a pure text check of `README.md` against `docs/benchmarks.md`. Fast, offline, in the M1 suite so `make test` covers it.

### Files and the change set (R8.5)

| File | New / edit | What | Requirements |
| --- | --- | --- | --- |
| `tools/bench_m10.py` | new | M10 Benchmark_Harness: variant detection, run loop, min/median/max, speedup, two-row report, history preservation | R1, R2, R3, R4, R7 |
| `tools/check_docs.py` | new | README↔benchmarks guard: repo-relative link resolution, tok/s cross-check | R6 |
| `tests/python/test_bench_m10.py` | new | property + unit tests for the `bench_m10` pure helpers | R1, R2, R4, R7 |
| `tests/python/test_check_docs.py` | new | property + unit tests for the `check_docs` pure helpers | R6 |
| `Makefile` | edit | add `check-docs` (fast) and `bench-m10` (checkpoint); add the two drivers to the M1 suite | R6.1, R8.5 |
| `docs/benchmarks.md` | edit | prepend the M10 report (Results_Table, speedup, environment, commands); keep M7a/M7b verbatim | R4, R7 |
| `README.md` | edit | first-time-reader rewrite | R5 |
| `.kiro/specs/m10-docs-refresh/*` | new | this spec | R8.5 |

Untouched: everything under `cobol/`, `toolchain/`, `tests/fixtures/` (R8.1–R8.3); no foreign call added, so the FFI audit is unaffected (R8.4); no file outside `docs/`, `README.md`, `Makefile`, `tools/`, `tests/`, `.kiro/` is modified (R8.7).

## Components and Interfaces

### `tools.bench_m10` — the M10 Benchmark_Harness

Reuses from `tools.bench`: `execute_run`, `run_args`, `run_env`, `parse_timing`, `trace_ids`, `prefill_tps`, `decode_tps`, `median`, `ids_match`, `ACCEPTANCE_ANSWER_IDS`, `ACCEPTANCE_PROMPT`, `read_cpu_model`, `read_cobc_version`, `REPO_ROOT`, `atomic_output`.

Pure helpers (unit- and property-tested; no I/O):

- `classify_build_variant(libcob_path: str | None, duplicates: bool, toolchain_lib: Path) -> str` — returns `PATCHED_BUILD`, `STOCK_BUILD`, or `INDETERMINATE`. `INDETERMINATE` when `libcob_path is None` or `duplicates` is true; `PATCHED_BUILD` when the resolved path is under `toolchain_lib`; `STOCK_BUILD` otherwise (R2.1, R2.2, R2.3, R2.5).
- `format_sig3(value: float | None) -> str` — three significant figures by truncation toward zero; `None` → the `not measured` text. Never increases magnitude (R4.1, R7.2).
- `reduce_stats(values: list[float | None]) -> Stats` — returns `(minimum, median, maximum)` over the computed (non-`None`) values, with `median` delegated to `tools.bench.median`; all `None` when nothing is computable (R1.4).
- `speedup_unrounded(patched: float | None, stock: float | None) -> float | None` — `patched / stock` from the raw inputs, `None` on a missing or zero operand (R4.5, R4.6, R7.2).
- `format_speedup(patched, stock) -> str` — the explicit-division string `"<patched 3sf> tok/s / <stock 3sf> tok/s = <quotient 3sf>x"`, where the quotient is `format_sig3(speedup_unrounded(patched, stock))` computed from the unrounded operands (R4.5, R4.6).
- `build_m10_report(front: M10Front, history: str) -> str` — assembles the new report (title, environment, Results_Table, headline speedup, provenance note, exact commands) and appends `history` verbatim (R4.1–R4.10).
- `extract_history(existing_doc: str) -> str` — returns the substring of the current `docs/benchmarks.md` from the first dated history heading onward (the M7a `# COBOTRON benchmark report (M7a)` heading), unchanged character-for-character, so it can be re-appended (R4.10).
- `stock_provenance_matches(preserved: StockProvenance | None, host: str, thread_settings: set[int]) -> bool` — true only when `preserved` records a host equal to `host` and a thread-setting set equal to `thread_settings` *and* carries a git commit; otherwise false (R3.2, R3.3, R3.4).

I/O (not property-tested; the slow path):

- `resolve_libcob(binary: Path) -> tuple[str | None, bool]` — runs `ldd <binary>`, finds the `libcob` mapping, returns its resolved absolute path and whether more than one distinct `libcob` resolved. `(None, False)` when `ldd` fails, the binary is not dynamic, or no `libcob` line is present (feeds `INDETERMINATE`, R2.5). `ldd` is a standard glibc tool; this adds no COBOL foreign call.
- `assert_patched_undisturbed(patched: Path, toolchain_lib: Path) -> None` — the post-stock-build check: re-runs `resolve_libcob(patched)` + `classify_build_variant` on `build/cobotron` after the stock binary is produced and raises with a diagnostic if it no longer classifies as `PATCHED_BUILD`, proving the separate-output stock build left `build/cobotron` and its objects untouched. The flow runs this between building `build/cobotron-stock` and measuring either binary.
- `git_commit() -> str` — `git rev-parse --short HEAD`, recording only a clean short hash with no `-dirty` suffix; the public Results_Table never carries a dirty marker (R4.3). The commit is captured once, at the start of the run.
- `tree_is_clean_for_measurement() -> tuple[bool, list[str]]` — returns whether the tree is clean with respect to the measured code and tooling, plus the offending paths. It is clean only when no tracked file under `cobol/`, `toolchain/`, `tools/`, or `tests/` has uncommitted changes (via `git status --porcelain` over those paths). The check deliberately **excludes** `docs/`, `README.md`, and `.kiro/`, so the README rewrite and the spec may change in parallel without blocking the benchmark write — the recorded commit still describes the measured binary and harness, both of which live in the checked paths.
- `measure_binary(binary, variant, threads, reps) -> list[RunResult]` — runs `execute_run` on an unbounded greedy `--trace-ids` Acceptance_Prompt `reps` times at `OPENBLAS_NUM_THREADS=threads`; each result's ids are confirmed with `ids_match` (R1.5). A non-zero exit, an unparsable timing block, empty ids, or an id mismatch aborts with a diagnostic, a non-zero exit, and no overwrite of a prior report (R1.6, R1.7).
- `main(argv)` — flags: `--patched <path>` (default `build/cobotron`), `--stock <path>` (default `build/cobotron-stock`, measured only when present), `--reps N` (default 3, R1.3), `--threads` (default the host nproc and 1, R1.2). At the start of the run it captures the clean commit via `git_commit` and calls `tree_is_clean_for_measurement`; if the tree is dirty with respect to the measured code and tooling it aborts with a diagnostic listing the offending paths and a non-zero exit, writing nothing. It then classifies each binary (refusing to record an `INDETERMINATE` one, R2.5), measures, assembles, and writes `docs/benchmarks.md` atomically. Returns 0 on success, non-zero on any failure.

### `tools.check_docs` — the documentation guard

Pure helpers (property-tested):

- `extract_repo_links(markdown: str, placeholder_marker: str) -> list[Link]` — Markdown inline links `[text](target)`, keeping only repository-relative targets: drops external schemes (`http:`, `https:`, `mailto:`), pure anchors (`#...`), and any link whose target is the Video_Placeholder marker (R6.5). The URL fragment (`#anchor`) is stripped before resolution.
- `unresolved_links(links, repo_root: Path) -> list[Link]` — the links whose target path does not exist under `repo_root` (R6.3).
- `extract_tok_s_numbers(markdown: str) -> list[str]` — every numeric token immediately preceding `tok/s` in the README, as the verbatim string that appeared (R6.4).
- `unmatched_numbers(numbers, benchmarks_text: str) -> list[str]` — the tok/s numbers whose exact string is not a substring of `benchmarks_text` (R6.4).

I/O:

- `main(argv)` — reads `README.md` and `docs/benchmarks.md` (a read failure is reported with the file named and a non-zero exit, R6.8); runs the two checks; on success prints one line (`check-docs: ok`) and exits 0 (R6.2); on failure prints each unresolved link with its referenced path and each unmatched number, then exits non-zero (R6.3, R6.4). No model, runtime, or network (R6.6); pure text work, well under 10 s (R6.7).

### README structure

The rewritten `README.md` is a short document — under about 200 lines — whose detail lives in `docs/` and the spec, not in the README itself. Rather than repeat the toolchain, testing, or benchmark detail, the README links out to `docs/benchmarks.md`, `docs/toolchain.md`, `docs/testing.md`, and the other `docs/` pages (and the `.kiro/` artefacts), so it stays a two-minute overview. Its sections appear in this exact order:

1. **What it is** — one sentence: COBOTRON is a local inference runtime for Llama 3.2 1B Instruct written in GnuCOBOL (R5.1).
2. **Demo video placeholder** — the single Video_Placeholder marker, no live URL (R5.2).
3. **Results table** — the Results_Table copied value-for-value from `docs/benchmarks.md`, with a link to that doc for the full report (R5.3).
4. **Quick start** — prerequisites then the existing M9 commands (`./install.sh`, its make targets, `scripts/cobotron-tui.sh`), introducing no new make target; links to `docs/toolchain.md` for the slow one-time detail (R5.4).
5. **How it works** — the ordered stages from input prompt to streamed output tokens (R5.5).
6. **The no-C rule** — the only C called is OpenBLAS and glibc, from `cobol/blas.cob` and `cobol/platform.cob` (R5.6).
7. **Why `-fnative-float` exists** — the per-operation decimal-math cost it replaces, citing the number in `docs/benchmarks.md` (R5.7).
8. **Testing** — `make test` as the suite entry point, linking `docs/testing.md` (R5.8).
9. **How I used Kiro** — the Kiro_Usage_Section linking real `.kiro/` artefacts (R5.9).
10. **Limitations** — the honest limits, including the wide-terminal note (R5.10).
11. **License** — MIT for the project, GPL for the M7b compiler patch (R5.11).

### Makefile targets

- `check-docs` — `@$(PY) -m tools.check_docs`; phony; fast; added to the M1 suite so `make test` runs it (R6.1).
- `bench-m10` — `@$(PY) -m tools.bench_m10`; phony; depends on `build/cobotron`; documented as a slow checkpoint-only target (runs the model; the stock build especially so), kept out of `make test` and every per-task gate, exactly like `make bench`.
- `build/cobotron-stock` — a dedicated target that mirrors the `build/cobotron` link line (same main, `FW_OBJECTS`-equivalent objects, `M8_OBJECTS`-equivalent objects, loader, FFI wrappers, tokenizer, `-lopenblas`) but forces the system compiler (`COBC := cobc`, `NATIVE_FLAGS :=` empty, no rpath) and writes its output to `build/cobotron-stock` and its object modules to a separate `build/obj-stock/` directory. It never names `build/cobotron` or `build/obj/` as its output, so building it leaves the patched binary and the patched objects byte-for-byte untouched. It is built once, serially, before the background stock measurement starts (COBOL builds are never run in parallel, per the steering rule).

## Data Models

```python
@dataclass(frozen=True)
class Stats:
    minimum: float | None
    median: float | None
    maximum: float | None

@dataclass(frozen=True)
class VariantRow:
    variant: str          # PATCHED_BUILD | STOCK_BUILD
    threads: int          # host nproc or 1
    prefill: Stats        # tok/s
    decode: Stats         # tok/s
    date: str             # ISO date the row was measured
    commit: str           # clean git short hash (never -dirty)
    cobc_version: str     # per-variant GnuCOBOL version

@dataclass(frozen=True)
class StockProvenance:
    host: str | None
    thread_settings: set[int]
    commit: str | None

@dataclass(frozen=True)
class M10Front:
    cpu_model: str
    rows: list[VariantRow]          # stock and patched at each of {host nproc, 1} (deduped)
    headline_threads: int           # the measured host nproc
    prefill_speedup: str             # format_speedup at the headline setting
    decode_speedup: str
    build_commands: dict[str, str]   # how each Build_Variant was produced
    bench_command: str               # how the rows were measured
```

Constants: `TOOLCHAIN_LIB = REPO_ROOT / "build" / "toolchain" / "lib"`, `REQUIRED_THREAD_SETTINGS = (1,)` (the single-thread baseline R4.1 requires alongside the headline nproc), `DEFAULT_REPS = 3`, `NOT_MEASURED = "not measured"`, `PATCHED_BUILD`/`STOCK_BUILD`/`INDETERMINATE` labels, and the Video_Placeholder marker for `check_docs` (a comment-style marker such as `<!-- DEMO_VIDEO_URL -->` carrying no live URL, R5.2). `HEADLINE_THREADS` is **not** a hardcoded constant: it is the host nproc read at run time (`os.cpu_count()` / `nproc`), and the full set of thread settings measured is the deduplicated union `{host nproc} ∪ REQUIRED_THREAD_SETTINGS`, i.e. `{host nproc, 1}` collapsing to a single pair of rows when nproc is 1.

The Results_Table (R4.1–R4.3) rendered from `rows` — one stock and one patched row at each measured thread setting `{host nproc, 1}` (deduplicated, so when nproc is 1 that setting contributes a single pair of rows, not two):

| Build | Threads | Prefill (tok/s) | Decode (tok/s) | Date | Commit |
| --- | --- | --- | --- | --- | --- |
| stock | nproc | … | … | YYYY-MM-DD | abc1234 |
| stock | 1 | … | … | … | … |
| patched | nproc | … | … | … | … |
| patched | 1 | … | … | … | … |

All throughput cells are `format_sig3` (three sig figs, never rounded up). The headline speedup lines state the explicit division from unrounded values at the headline (nproc) setting (R4.5, R4.6), with one line stating that the launcher runs the model with `OPENBLAS_NUM_THREADS=$(nproc)`, which is why the headline is reported there (R4.4). The environment block names the CPU, each variant's GnuCOBOL version, and the exact `OPENBLAS_NUM_THREADS` values measured (R4.8); it also records the token counts of the Acceptance_Prompt run — **42 prompt tokens and 7 emitted tokens** — so a reader knows the size of the measured workload. It carries one sentence noting that decode throughput on a long answer is lower than on this short answer, because the KV context grows with each emitted token, so the per-token work increases as the answer lengthens. The commands block gives the exact build and measurement commands (R4.9); a one-line note records that both rows were measured on the same host, prompt, and thread settings (R4.7). The M7a and M7b reports follow verbatim (R4.10).

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

The pure helpers of both new modules are deterministic functions over small, well-defined inputs (paths, numbers, Markdown text), so property-based testing fits them well. The slow measurement I/O (subprocess runs of the model, `ldd`, `git`) is covered by example-based unit tests, not properties.

### Property 1: Build-variant classification follows the libcob path

For any resolved `libcob` path and duplicate flag, `classify_build_variant` returns `INDETERMINATE` when the path is absent or more than one distinct `libcob` resolved; otherwise `PATCHED_BUILD` exactly when the path lies under `build/toolchain/lib` and `STOCK_BUILD` otherwise.

**Validates: Requirements 2.1, 2.2, 2.3, 2.5**

### Property 2: Three-significant-figure display never overstates

For any finite throughput value `v >= 0`, `format_sig3(v)` carries three significant figures and parses back to a number no greater than `v` (truncation toward zero never increases magnitude).

**Validates: Requirements 4.1, 7.2**

### Property 3: Speedup is computed from the unrounded throughputs

For any pair of positive throughputs, the speedup the harness reports equals the quotient of the raw patched throughput over the raw stock throughput (not the quotient of their three-significant-figure displayed forms), and is reported as not-computed when either operand is missing or zero.

**Validates: Requirements 4.5, 4.6, 7.2**

### Property 4: Min/median/max are the order statistics of the computed runs

For any list of per-run throughputs, `reduce_stats` returns a minimum, median, and maximum satisfying `minimum <= median <= maximum`, each equal to the corresponding order statistic of the computed (non-missing) values, and all not-computed when no value is computable.

**Validates: Requirements 1.3, 1.4**

### Property 5: Acceptance ids are confirmed by exact ordered equality

For any observed and expected id sequences, the harness accepts a run only when the observed ids equal the expected fixture ids exactly and in order; any reordering, truncation, extension, or alteration is rejected.

**Validates: Requirements 1.5, 1.6**

### Property 6: check-docs passes exactly when every repository-relative link resolves

For any README containing repository-relative links (and the Video_Placeholder), `check_docs` reports no link failure exactly when every such link, with its fragment stripped, resolves to an existing file; otherwise it reports each unresolved link with its referenced path, and the Video_Placeholder is never reported.

**Validates: Requirements 6.3, 6.5**

### Property 7: check-docs passes exactly when every README tok/s number is backed

For any README and benchmarks text, `check_docs` reports no number failure exactly when every tok/s number extracted from the README appears verbatim as a substring of the benchmarks text; otherwise it reports each unmatched number.

**Validates: Requirements 6.4**

### Property 8: check-docs exit code mirrors the findings

For any README and benchmarks pair, `check_docs.main` returns zero and prints a single success line exactly when there is no unresolved link and no unmatched number, and returns non-zero otherwise.

**Validates: Requirements 6.2, 6.3, 6.4**

## Error Handling

- **A failed or id-mismatched benchmark run** aborts `tools.bench_m10` with a diagnostic naming the Build_Variant, thread setting, and repetition, a non-zero exit, and no write over a prior `docs/benchmarks.md` (R1.6, R1.7). An id mismatch names observed vs expected ids.
- **A dirty working tree** with respect to the measured code and tooling — any uncommitted change to a tracked file under `cobol/`, `toolchain/`, `tools/`, or `tests/` — aborts the harness before any measurement, with a diagnostic listing the offending paths and a non-zero exit, so the recorded commit always describes exactly the measured binary and harness and the public table never shows a `-dirty` hash. Changes under `docs/`, `README.md`, and `.kiro/` are excluded from this check so the README rewrite and the spec can proceed in parallel with the run.
- **An indeterminate Build_Variant** (no `libcob`, `ldd` failure, or multiple distinct `libcob`) causes the harness to emit an error that the variant could not be determined and to record and print no measurement for that binary (R2.5).
- **A missing stock binary** is not an error: the stock row is simply measured only when `--stock` resolves to an existing binary; its absence is reported so the reader knows the stock row was not refreshed (R3.3 path still needs the stock binary built with `COBC=cobc`).
- **A disturbed patched build after the stock build** is a hard failure: `assert_patched_undisturbed` re-classifies `build/cobotron` once the stock binary is produced, and if it no longer resolves to the patched `libcob` under `build/toolchain/lib` the harness aborts with a diagnostic and writes nothing, because the separate-output stock build should have left `build/cobotron` and `build/obj/` byte-untouched (a failure here means the stock build clobbered the patched one and no measurement is trustworthy).
- **An unreadable `README.md` or `docs/benchmarks.md`** makes `check_docs` report the file that could not be read and exit non-zero (R6.8).
- **No upward rounding anywhere**: both display formatting and ratio computation go through the truncating `format_sig3` and the unrounded `speedup_unrounded`, so no documented number can overstate performance (R7.2). A number that cannot be traced to a run on the Benchmark_Host is a gate failure, surfaced by the acceptance-id confirmation and the single-source-of-truth harness rather than hand-entry (R7.1, R7.3).
- **Scope violations** (a change under `cobol/`, `toolchain/`, or `tests/fixtures/`, or outside the allowed directories) are caught at review/gate time by `git diff` against the M9 baseline; the design confines all edits to the allowed set and adds no COBOL, so the FFI audit and the frozen suites are untouched (R8.1–R8.7).

## Testing Strategy

### Property tests

Two new drivers under `tests/python/`, run via `make` (added to the M1 suite and runnable standalone), each following the `harness.py` shape and ending with `<NAME> TESTS: all passed`:

- `tests/python/test_bench_m10.py` — Properties 1–5, using Hypothesis to generate paths (for variant classification), non-negative floats (for sig-fig and speedup), lists of floats with embedded `None`s (for `reduce_stats`), and id sequences (for `ids_match` reuse). Plus unit examples: a `build/toolchain/lib/libcob.so.4` path → `PATCHED_BUILD`, a `/usr/lib/.../libcob.so` path → `STOCK_BUILD`, `None` and duplicate-flag → `INDETERMINATE`; `format_sig3(0.036045)` → `"0.0360"`; the explicit-division speedup string shape; `extract_history` returning the M7a heading onward unchanged.
- `tests/python/test_check_docs.py` — Properties 6–8, generating Markdown with a mix of existing/non-existing repository-relative links, external links, anchors, the Video_Placeholder, and `tok/s` numbers present/absent in a generated benchmarks text, asserting the reported failures and the exit code. Plus unit examples: a known-good README/benchmarks pair passes with one success line and exit 0; a broken link and an unbacked number each fail with the specific diagnostic; the placeholder is never flagged; an unreadable file path exits non-zero.

Each property test runs a minimum of 100 iterations; the shared `PBT` settings give ~200 at the `full` profile and ~50 at `fast` (above the 100 floor at `full`, which the gate uses). Each property is tagged in a comment referencing this design, e.g. `# Feature: m10-docs-refresh, Property 1: Build-variant classification follows the libcob path`.

### Unit and integration tests

- The pure-helper unit examples above anchor concrete behaviour the properties generalize.
- `make check-docs` itself is the integration test for the guard: it runs in the M1 suite over the real `README.md` and `docs/benchmarks.md`, so a drift between them (a broken link or an unbacked tok/s number) fails `make test` (R6.1, R6.2).
- The benchmark measurement (`tools.bench_m10`) is **not** a property test and **not** in `make test`: it runs the real model and the slow stock build, so it is exercised once at the checkpoint via `make bench-m10`, and its output (both rows measured on this host, ids confirmed) is the evidence for R1, R3, R4, and R7. Its pure helpers carry the correctness load; the run itself is a one-shot measurement.

### Sequencing: background stock measurement, README in parallel

The Stock_Build runs the real model with the slow stock compiler, so a full measurement takes roughly an hour. This drives the task ordering:

1. Commit `tools/bench_m10.py` and its tests first, so the benchmark records a clean commit and the dirty check passes (Change 2).
2. Build `build/cobotron-stock` as a serial step — COBOL builds are never run in parallel (steering rule), and a parallel `make` would race the patched build's objects.
3. Start the stock-plus-patched measurement first and let it run in the **background**.
4. Rewrite the README **in parallel** while the measurement runs. This is safe because the dirty check excludes `docs/` and `README.md`, so README edits do not block the harness's write of `docs/benchmarks.md`, and the stock-vs-patched measurement reads nothing from the README. The README's Results_Table values are filled in from `docs/benchmarks.md` once the background measurement completes.

### Lint

Both new modules sit under `tools/` and `tests/python/`, already covered by `make lint` (`ruff check` + `ruff format --check`), so they are held to the same standard as the rest of the offline tooling (R8.5).
