# Implementation Plan: M5 Forward Pass

## Overview

The plan follows the operator order of the design, one operator at a time, each proven against the M3 Oracle before the next is written so later operators inherit working code: the Makefile wiring and object-module rules, the additive `WL-HEADER-SCALARS` loader accessor and the Oracle per-operator reference writers, then RMSNorm (built alongside the seven runtime skeletons, the three copybooks, the `cobotron` main stub and the probe harness so the run unit links from the start), then the RoPE tables and the rotate-half RoPE application, the KV cache, grouped-query attention with its stable softmax, the SwiGLU feed-forward, then the `FORWARD` program that composes all operators and wires the seven `BL-GEMV` projections and the tied-embedding logits for one token at one position, the test-only Stage_Dumper, the `M5_Gate` orchestrator, the build/FFI integration, the M5 checkpoint, and the milestone gate with its commit. Languages are those of the design: GnuCOBOL free format for `cobol/` and `tests/cobol/`, Python 3.12 for `tools/` and `tests/python/`, and GNU make. No C source is written anywhere; the M2 FFI_Audit still enforces that, and OpenBLAS is reached only through `cobol/blas.cob` (`BL-GEMV`) and glibc only through `cobol/platform.cob`.

Conventions for every task:

- Every leaf task ends with a gate: "Gate: `<command>` → last line `<line>`", run from the repository root, exit status 0. The task is done only after the gate has been run and its last lines and exit code shown to the user. A clean compile is never a gate; the gate runs the actual test, which asserts numeric parity against the Oracle or a dedicated reference derived from the same weights.
- Commands run from the repository root. All tests run through `make`, never by calling `python`/`env`/`.venv/bin/python` directly. Per-task Python tests run via `make t T=<path>`, which supplies the venv env the Makefile exports and defaults `COBOTRON_PBT` to fast; COBOL tests build to `build/test-<name>` and print `<NAME> TESTS: all passed` on success. A COBOL per-operator driver computes its output, writes a Raw_Float32_Dump, then `CALL "SYSTEM"`s the Oracle reference writer and `tools/compare_dump.py` under its documented tolerance (the M3 `test-query-projection` pattern), so the whole gate stays a single `make` command.
- Per the workflow steering: after a task, run only that task's own test. The full runs — the full 42-position M5_Gate (the Oracle dumps, the COBOL Stage_Dumper over all 42 positions, the per-stage compare and the final argmax), the full property profiles, and the re-run of the M1–M4 suites — run only at the checkpoint task and the final gate, never per task. The full gate is ~6 to 9 minutes because `FUNCTION EXP`/`COS`/`SIN` cost ~50 µs each in GnuCOBOL 3.1.2 (design, Transcendental-function decision).
- Per-task tests use the smallest input that proves the point: RMSNorm one 2048 vector (sub-second), one RoPE head at one position (sub-second), single-head attention over a two-position cache (sub-second), FFN one 8192 row (~0.4 s), a single-position forward (~17 s, including the ~10 s RoPE table build). A per-task test stays under a minute; the full 42-position run is never in a per-task test.
- Property tests have two profiles via `COBOTRON_PBT` (fast ≈ 50 examples, full ≈ 200), from the shared `tests/python/harness.py`. The per-task gate runs `COBOTRON_PBT=fast`; the checkpoint and the final gate run `COBOTRON_PBT=full`. The property drivers feed generated inputs to `build/forward-harness`, which `CALL`s only the `RN-`/`RP-`/`KV-`/`AT-`/`FN-`/`FW-` program-ids and `BL-GEMV`, so the FFI_Audit stays green; each harness-driving test builds `build/forward-harness` through make if it is missing.
- COBOL builds are sequential: never two `make`/`cobc` runs at once (that broke M3), and never run `build/forward-harness` while a `cobc` task is relinking it. The waves below place each COBOL-building task in its own wave; only Python-only tasks that neither compile COBOL nor execute the harness share a wave. Make rules depend only on their real inputs, so a changed `.cob` (or a copybook it `COPY`s) recompiles only that object and relinks only the binaries that include it; a second run with nothing changed does zero work.
- The Oracle (`tools/oracle.py`, numpy float32) and the Hugging Face reference are authoritative. When a COBOL stage disagrees beyond its documented tolerance it is a COBOL defect: fix the earliest failing stage first (later stages inherit its error), and never loosen a tolerance or edit `tests/fixtures/acceptance.json` to make a comparison pass. Each stage's rtol/atol and the numerical reason for it are recorded in `docs/testing.md` in the same task that establishes that stage's comparison.
- Any task that writes COBOL lists, in its result notes, each non-obvious COBOL feature it used, one sentence each, because the maintainer does not read COBOL.

## Tasks

- [ ] 1. Makefile wiring, the loader header-scalar accessor, and the Oracle references
  - [ ] 1.1 Add the M5 variables, object-module rules, binary rules and phony targets to the Makefile
    - Add `FW_SOURCES := cobol/rmsnorm.cob cobol/rope-init.cob cobol/rope.cob cobol/kv-cache.cob cobol/attention.cob cobol/ffn.cob cobol/forward.cob` plus `cobol/cobotron.cob` as the run-unit main, and `FW_COPY := cobol/copy/forward.cpy cobol/copy/rope.cpy cobol/copy/forward-stages.cpy cobol/copy/weight-loader.cpy`, reusing the project `COBFLAGS := -x -free -fstatic-call -I cobol/copy` and `-lopenblas`, with no C input (R13.1)
    - Object-module rules `build/obj/<name>.o: cobol/<name>.cob $(FW_COPY)` compiling `cobc -c $(COBFLAGS)` so a change to one operator recompiles only that object; `build/cobotron` links the seven runtime objects plus the `cobotron` main object, registering all seven runtime programs in the source list from which `build/cobotron` is assembled (R13.2, R13.6, R13.7)
    - Binary rules `build/test-rmsnorm`, `build/test-rope`, `build/test-attention`, `build/test-ffn`, `build/test-header-scalars`, `build/forward-dump`, `build/forward-harness`, each listing the runtime objects/copybooks it links and its own driver as prerequisites, compiled to a temp name renamed only on success (and the stale binary dropped first) so a `cobc` failure leaves no stale binary (R13.1)
    - Phony `test-rmsnorm`, `test-rope`, `test-attention`, `test-ffn`, `test-header-scalars` (per-task gates that build and run their driver); phony `test-m5` (the M5 aggregate and checkpoint) that builds `build/cobotron` and the drivers, runs the four per-operator drivers, the full-profile property drivers, `test-ffi-audit`, and the M5_Gate (`$(PY) -m tools.m5_gate`), naming any failing suite and printing `M5 TESTS: all passed` only when every one exited 0 (R13.3, R13.5, R13.8); redefine phony `test` to run `test-m1`…`test-m5` in order so `make test`'s final line is `M5 TESTS: all passed` (R13.5)
    - `## description` help lines (≤ 80 chars) for `test-rmsnorm`, `test-rope`, `test-attention`, `test-ffn`, `test-m5`
    - _Requirements: 13.1, 13.2, 13.3, 13.5, 13.6, 13.7, 13.8_
    - Gate: `make help` → the listing includes `test-rmsnorm`, `test-rope`, `test-attention`, `test-ffn`, `test-m5` and `test`; exit 0

  - [ ] 1.2 Add the `WL-HEADER-SCALARS` accessor to the Weight_Loader and verify it against the architecture copybook
    - Add one new `ENTRY "WL-HEADER-SCALARS" USING WL-SCALARS` to `cobol/weight-loader.cob`, placed before the helper paragraphs, that returns −1 and leaves `WL-SCALARS` untouched when no successful load is active (`WL-LOADED-FLAG` ≠ `"Y"`), otherwise copies the six already-validated header fields (`WL-H-RMS-NORM-EPS`, `WL-H-ROPE-THETA`, `WL-H-ROPE-FACTOR`, `WL-H-ROPE-LOW-FREQ`, `WL-H-ROPE-HIGH-FREQ`, `WL-H-ROPE-ORIG-MAX`) into the record and sets `RETURN-CODE` 0; add the matching `01 WL-SCALARS` record (five `COMP-2` plus `WL-S-ROPE-ORIG-MAX BINARY-LONG`) to `cobol/copy/weight-loader.cpy` as a purely additive record, leaving the three M3 entries and their records unchanged (R2.1, R2.2)
    - Write `tests/cobol/test-header-scalars.cob` → `build/test-header-scalars`: `WL-LOAD` the committed Weight_File, `CALL "WL-HEADER-SCALARS"`, and compare the six returned scalars bit-for-bit (the five f64 against `PIC X(8) VALUE X"…"` patterns, the integer against its `VALUE`) to the expected values in `cobol/copy/architecture.cpy`, printing `HEADER-SCALARS TESTS: all passed` and `MOVE 0 TO RETURN-CODE` only when all six match
    - Because this edits the shared M3 `cobol/weight-loader.cob`/`.cpy`, the gate re-runs `make test-m3` and must show `M3 TESTS: all passed` (exit 0), confirming the additive entry left the M3 loader contract intact
    - _Requirements: 2.1, 2.2_
    - COBOL notes to record: an additional `ENTRY` is a second callable name in the same program sharing its `WORKING-STORAGE`, so the new accessor reads the header fields the loader already parsed with no re-read; it is placed before the helper paragraphs and ends in `GOBACK`, the ordering whose violation crashed `PF-MAP-FILE` in M2; the five f64 scalars are compared as raw `PIC X(8)` bit patterns (the M3 architecture-check idiom) rather than by `COMP-2` numeric equality
    - Gate: `make build/test-header-scalars && build/test-header-scalars && make test-m3` → last line `M3 TESTS: all passed`, exit 0

  - [ ] 1.3 Add the per-operator reference writers to `tools/oracle.py`
    - Add additive writer functions and CLI modes (like the existing `write_query_projection_reference`), each emitting a `.npy` the per-operator COBOL drivers consume: `--rmsnorm-ref` (`rms_norm(E[128000], layer.0.attn_norm_w)`), `--rope-table-ref` (the cos/sin tables for all 2048 positions × 32 pairs), `--rope-ref` (one `apply_rope` head at a given position, plus the layer-0 `q_rope`/`k_rope` rows), `--attention-ref` (layer-0 `attn_context` for one query head over a two-position cache seeded from the Oracle `wv`/`k_rope`), and `--ffn-ref` (`swiglu` over the Oracle layer-0 `w1`/`w3` row 0); none changes the existing dump/verify/query-ref behaviour (R10.4)
    - Write `tests/python/test_oracle_refs.py` asserting each writer produces a file of the expected shape and element count and that its values match a direct numpy recomputation from the same weights
    - _Requirements: 10.4_
    - Gate: `make t T=tests/python/test_oracle_refs.py` → last line `ORACLE-REFS TESTS: all passed`, exit 0

- [ ] 2. RMSNorm, the operator skeletons, the shared copybooks, and the probe harness
  - [ ] 2.1 Write the three copybooks, the seven runtime skeletons, the `cobotron` main stub, the harness, and implement `RN-NORM`
    - `cobol/copy/forward.cpy`: the caller-side argument records for every operator entry (`RN-IN`/`RN-WEIGHT`/`RN-OUT` `COMP-1 OCCURS 2048`, `RN-LEN` `BINARY-LONG`, `RN-EPS` `COMP-2`; the `RP-`, `KV-`, `AT-`, `FN-`, `FW-` records of the Components and Interfaces tables), record descriptions only, no `CALL`
    - `cobol/copy/rope.cpy`: the `01 RP-TABLES EXTERNAL` record (`RP-READY PIC X`, `RP-COS`/`RP-SIN` each `OCCURS 2048` of `COMP-1 OCCURS 32`); `cobol/copy/forward-stages.cpy`: the `01 FW-STAGES EXTERNAL` Stage_Capture record (`FW-CAPTURE PIC X` plus the layer-0 stage buffers and `FW-ST-SCORES`/`FW-ST-PROBS OCCURS 65536`)
    - The seven runtime skeletons as separately compiled programs (program-ids `RMSNORM`, `ROPE-INIT`, `ROPE`, `KV-CACHE`, `ATTENTION`, `FFN`, `FORWARD`, prefixes `RN-`/`RP-`/`KV-`/`AT-`/`FN-`/`FW-`, none `INITIAL`): `RMSNORM` fully implemented this task, the other six as guarded stub entries that return a defined not-implemented `RETURN-CODE` so the run unit links; `cobol/cobotron.cob` (program-id `COBOTRON`) a placeholder main that links all seven (M6 replaces its body); `tests/cobol/forward-harness.cob` → `build/forward-harness` with a `rmsnorm` mode working and the other modes stubbed, reading generated inputs from a file and writing outputs, `CALL`ing only the operator program-ids and `BL-GEMV`
    - Implement `RN-NORM` per the design: reject `RN-LEN` ≠ 2048 (−1, output untouched, R1.7); accumulate the sum of squares in `COMP-2` (R1.1); `RN-GAIN = 1 / sqrt((ss / 2048) + RN-EPS)` with epsilon inside the root (R1.2); each output `f32( f32(in·gain) · weight )` with the intermediate rounded to float32 before the weight multiply, one common gain for every element (R1.3, R1.4); `RETURN-CODE` 0 with exactly 2048 outputs (R1.6)
    - Write `tests/cobol/test-rmsnorm.cob` → `build/test-rmsnorm`: normalize the first acceptance token's embedding row with `layer.0.attn_norm`, write the result as a Raw_Float32_Dump, and `CALL "SYSTEM"` the `--rmsnorm-ref` writer and `compare_dump.py` under the recorded `attn_norm` tolerance; also compare against the Oracle `attn_norm` row 0 (R1.5, R10.1, R10.2, R10.3); record the `attn_norm`/`ffn_norm`/`final_norm` rtol/atol and reason in `docs/testing.md` (R12.1, R12.2, R12.4)
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 10.1, 10.2, 10.3, 12.1, 12.2, 12.4, 13.2_
    - COBOL notes to record: an `EXTERNAL` record is one storage instance shared by every program in the run unit that `COPY`s it, so `ROPE-INIT` (writer) and `ROPE` (reader) share one table allocation; `EXTERNAL` items may not carry a `VALUE`, so `RP-READY`/`FW-CAPTURE` start as binary zeros and become active only when explicitly set to `"Y"`; a program not declared `INITIAL` keeps its `WORKING-STORAGE` between `CALL`s; rounding `in·gain` through a `COMP-1` before the weight multiply forces the Oracle's intermediate float32 rounding; every `ENTRY` ends with `GOBACK` and helper paragraphs follow all entries
    - Gate: `make test-rmsnorm` → last line `RMSNORM TESTS: all passed`, exit 0

  - [ ]* 2.2 Write the RMSNorm property test in `tests/python/test_rmsnorm_prop.py`
    - Drive `build/forward-harness` `rmsnorm` mode: for random 2048 input and weight vectors and random indices i, j, assert out(i)·in(j)·weight(j) = out(j)·in(i)·weight(i) within the recorded tolerance (one common gain); for random lengths ≠ 2048, assert `RETURN-CODE` −1 with the output vector unchanged
    - **Property 1: RMSNorm applies one common gain to every element**
    - **Validates: Requirements 1.4**
    - **Property 2: RMSNorm rejects a wrong-length vector without writing output**
    - **Validates: Requirements 1.7**
    - Gate: `make t T=tests/python/test_rmsnorm_prop.py` → last line `RMSNORM-PROP TESTS: all passed`, exit 0

- [ ] 3. RoPE tables and rotate-half application
  - [ ] 3.1 Implement `RP-INIT` and compare the tables to the Oracle
    - Implement `RP-INIT` in `cobol/rope-init.cob`: `CALL "WL-HEADER-SCALARS"` first and, if it returns −1 (no load), set `RP-READY` not-ready, build no table, return −1 (R2.1, R2.7); compute the 32 base inverse frequencies `1 / theta**(i/32)` and the Llama 3 scaling (short wavelengths kept, long divided by factor, the medium band smoothly interpolated with low/high factor and original max) in `COMP-2`, exactly as the Oracle's `llama3_inv_freq` (R2.3); for p = 0…2047 and pair i = 0…31 store `RP-COS(p+1,i+1)`/`RP-SIN(p+1,i+1)` = f32(cos/sin(p·invfreqᵢ)) so a 64-wide head reads pair i for both element i and element i+32 (R2.4); set `RP-READY` `"Y"` only after both tables are fully written, then `RETURN-CODE` 0 (R2.5)
    - Enable the harness `rope-tables` mode (WL-LOAD, RP-INIT, write the full cos/sin tables as a Raw_Float32_Dump); write `tests/python/test_rope_init.py` driving it and comparing the tables element-wise to the `--rope-table-ref` under the recorded tolerance, and asserting the pre-init guard (R2.6, R2.7); record the cos/sin table rtol/atol and reason in `docs/testing.md`
    - _Requirements: 2.1, 2.3, 2.4, 2.5, 2.6, 2.7, 12.1, 12.2, 12.4_
    - COBOL notes to record: `FUNCTION PI` supplies π and `**` raises to a fractional power for the inverse frequencies; the `np.where` scaling cascade is written as the equivalent per-i `IF`/`ELSE` branch; the 2048×32 table build is 131,072 `FUNCTION COS`/`SIN` evaluations (~10 s, once per run), the reason the full gate is a checkpoint cost
    - Gate: `make t T=tests/python/test_rope_init.py` → last line `ROPE-INIT TESTS: all passed`, exit 0

  - [ ] 3.2 Implement `RP-ROTATE` and compare rotated heads to the Oracle
    - Implement `RP-ROTATE USING RP-HEAD RP-POS` in `cobol/rope.cob`: reject when `RP-READY` ≠ `"Y"` (−1, no output, R3.8) or `RP-POS` ∉ 0…2047 (−1, head unchanged, the out-of-range position reportable, R3.7); otherwise for i = 0…31, with c/s read from the tables and the originals a = head(i+1), b = head(i+33), set new element i = a·c − b·s and new element i+32 = b·c + a·s from the saved originals so the pair updates atomically (the rotate-half pairing, not adjacent, R3.1, R3.2), preserving each pair's norm (R3.3) and leaving the head unchanged at position 0 (R3.4); `RETURN-CODE` 0
    - Enable the harness `rope` mode; write `tests/cobol/test-rope.cob` → `build/test-rope`: rotate one known head at a known position and `CALL "SYSTEM"` the `--rope-ref` writer and `compare_dump.py`, include the position-0 identity case and a per-pair norm check, and compare the layer-0 `q_rope`/`k_rope` row 0 (R3.5); record the `q_rope`/`k_rope` rtol/atol and reason in `docs/testing.md`
    - `FORWARD` will rotate each of the 32 query heads and 8 key heads by one `RP-ROTATE` per head (R3.5, R3.6)
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 10.1, 10.2, 10.3, 12.1, 12.2, 12.4_
    - COBOL notes to record: the two new elements are computed from saved originals (a, b) before either is overwritten, so the pair rotates atomically; a head subgroup is passed by handing the base of its 64-element slice `BY REFERENCE`, so one entry serves all 40 heads
    - Gate: `make test-rope` → last line `ROPE TESTS: all passed`, exit 0

  - [ ]* 3.3 Write the RoPE property test in `tests/python/test_rope_prop.py`
    - Drive `build/forward-harness` `rope` mode: for random 64-vectors and positions, assert each rotated pair's Euclidean norm equals the input pair's within tolerance; at position 0 assert the head is unchanged; for out-of-range positions and for an uninitialized-table state assert `RETURN-CODE` −1 with the head unchanged and an error indication naming the out-of-range position or the missing tables
    - **Property 3: RoPE preserves each coordinate pair's norm**
    - **Validates: Requirements 3.1, 3.2, 3.3**
    - **Property 4: RoPE at position 0 is the identity**
    - **Validates: Requirements 3.4**
    - **Property 5: RoPE rejects out-of-range positions and uninitialized tables**
    - **Validates: Requirements 3.7, 3.8**
    - Gate: `make t T=tests/python/test_rope_prop.py` → last line `ROPE-PROP TESTS: all passed`, exit 0

- [ ] 4. Key/value cache in shared storage
  - [ ] 4.1 Implement `KV-RESET`/`KV-STORE`/`KV-READ` and an example round-trip test
    - Implement `cobol/kv-cache.cob` (not `INITIAL`) owning `KV-KEYS`/`KV-VALS` (16 × 2048 × 512 `COMP-1` each, 128 MiB total) and `KV-SEQ-LEN`: `KV-RESET` sets `KV-SEQ-LEN` 0 (R4.4); `KV-STORE USING KV-LAYER KV-POS KV-KVEC KV-VVEC` copies both 512-float rows into slot `[layer+1, pos+1]` and sets `KV-SEQ-LEN` to max(current, pos+1) (R4.2); `KV-READ USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR` sets the two pointers to the stored rows' addresses for pos < `KV-SEQ-LEN` (R4.3); every entry bounds-checks layer 0…15 and position 0…2047 first, returning −1 with NULL pointers / no store and prior contents and `KV-SEQ-LEN` unchanged on a violation or a not-yet-stored read (R4.1, R4.5, R4.6)
    - Enable the harness `kv` mode (reset / store / read back a row / out-of-range probe); write `tests/python/test_kv_cache.py` driving it on a small deterministic sequence: store a few (layer, pos) rows and read them back equal, reset and confirm a prior position reads nothing, and confirm one out-of-range index returns −1 leaving contents intact
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 4.6_
    - COBOL notes to record: a 128 MiB static array lives in one non-`INITIAL` program so no caller carries it and the row addresses stay valid across calls (the Weight_Loader pointer idiom); the 0-based layer/position meet COBOL's 1-based `OCCURS` subscripts through a `+1` on each dimension; `KV-READ` returns `ADDRESS OF KV-K-EL(L+1, p+1, 1)` and the 512 elements are contiguous, so the caller lays one `COMP-1 OCCURS 512` window over the pointer with no copy
    - Gate: `make t T=tests/python/test_kv_cache.py` → last line `KV-CACHE TESTS: all passed`, exit 0

  - [ ]* 4.2 Write the KV-cache property test in `tests/python/test_kv_cache_prop.py`
    - Drive `build/forward-harness` `kv` mode: for random valid (layer, position, key, value), storing then reading that slot returns the same vectors, and after a reset a read of any previously stored position returns nothing; for out-of-range layer/position, store and read set `RETURN-CODE` −1, change nothing, and leave previously stored data intact
    - **Property 10: The KV cache round-trips and resets**
    - **Validates: Requirements 4.2, 4.3, 4.4**
    - **Property 11: The KV cache rejects out-of-range indices**
    - **Validates: Requirements 4.6**
    - Gate: `make t T=tests/python/test_kv_cache_prop.py` → last line `KV-CACHE-PROP TESTS: all passed`, exit 0

- [ ] 5. Grouped-query attention with a stable softmax
  - [ ] 5.1 Implement `AT-ATTEND` and compare the attention stages to the Oracle
    - Implement `AT-ATTEND USING AT-LAYER AT-POS AT-Q AT-CONTEXT` in `cobol/attention.cob`: for each query head Q = 1…32 use kv head ⌊(Q−1)/4⌋+1 by truncating integer `COMPUTE` (R5.1); for each key position k = 0…p `CALL "KV-READ"`, lay a `COMP-1 OCCURS 512` window over the key pointer, and score(k) = 0.125 × the 64-element dot of the two heads, accumulated in `COMP-2` (R5.2), attending only to 0…p because only those are cached (R5.6); stable softmax (subtract the max over 0…p, `FUNCTION EXP`, normalize) giving probs ≥ 0 summing to 1, = 1 for a single position, unchanged under a common added constant (R5.3, R5.4, R5.7, R5.8); context(Q, d) = Σ prob(k)·value(m, d) in `COMP-2` rounded to `COMP-1` (R5.5); when `FW-CAPTURE` = `"Y"` and `AT-LAYER` = 0, record the causal scores/probs into the Stage_Capture record
    - Enable the harness `attention` mode; write `tests/cobol/test-attention.cob` → `build/test-attention`: run one layer-0 query head over a two-position cache seeded from the Oracle `wv`/`k_rope`, write `attn_context` as a Raw_Float32_Dump, and `CALL "SYSTEM"` the `--attention-ref` writer and `compare_dump.py` under the recorded tolerance (R5.9, R10.1, R10.2, R10.3); record the `attn_scores`/`attn_probs`/`attn_context` rtol/atol and reasons (causal part only for scores/probs) in `docs/testing.md`
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 10.1, 10.2, 10.3, 12.1, 12.2, 12.4_
    - COBOL notes to record: `(Q-1)` is non-negative so a truncating `COMPUTE MID = (Q - 1) / 4` gives the kv-head index with no `ROUNDED`; the dot products and softmax sum accumulate in `COMP-2` and round to `COMP-1` only at the stored context, matching the Oracle's reduction accuracy; `FUNCTION EXP` is the dominant per-call cost
    - Gate: `make test-attention` → last line `ATTENTION TESTS: all passed`, exit 0

  - [ ]* 5.2 Write the attention property test in `tests/python/test_attention_prop.py`
    - Drive `build/forward-harness` `attention` mode: for random scores over 1…P cached keys (including P = 1), the probabilities are each ≥ 0 and sum to 1 (and = 1 for a single key); for random scores and a random common constant added to every score, the probabilities are unchanged; for caches whose kv heads hold distinguishable values, query head Q draws its context from kv head ⌊(Q−1)/4⌋+1
    - **Property 6: The attention softmax is a valid probability distribution**
    - **Validates: Requirements 5.4, 5.8**
    - **Property 7: The attention softmax is shift invariant**
    - **Validates: Requirements 5.3, 5.7**
    - **Property 8: Grouped-query attention uses the correct key/value head**
    - **Validates: Requirements 5.1**
    - Gate: `make t T=tests/python/test_attention_prop.py` → last line `ATTENTION-PROP TESTS: all passed`, exit 0

- [ ] 6. SwiGLU feed-forward activation
  - [ ] 6.1 Implement `FN-SWIGLU` and compare the swiglu stage to the Oracle
    - Implement `FN-SWIGLU USING FN-GATE FN-UP FN-OUT FN-LEN` in `cobol/ffn.cob`: reject `FN-LEN` ≠ 8192 (−1, output untouched); otherwise for each channel i = 0…8191 `FN-OUT(i) = f32( SiLU(FN-GATE(i)) · FN-UP(i) )` with SiLU(z) = z × (1 / (1 + exp(−z))) via `FUNCTION EXP`, so SiLU(0) = 0 falls out exactly (R6.1, R6.2, R6.3); `RETURN-CODE` 0 (R6.5)
    - Enable the harness `ffn` mode; write `tests/cobol/test-ffn.cob` → `build/test-ffn`: run SwiGLU over the Oracle layer-0 `w1`/`w3` row 0, write the result as a Raw_Float32_Dump, and `CALL "SYSTEM"` the `--ffn-ref` writer and `compare_dump.py` under the recorded tolerance (R6.4, R10.1, R10.2, R10.3); record the `swiglu` rtol/atol and reason in `docs/testing.md`
    - _Requirements: 6.1, 6.2, 6.3, 6.4, 6.5, 10.1, 10.2, 10.3, 12.1, 12.2, 12.4_
    - COBOL notes to record: one `FUNCTION EXP` per channel makes this the forward pass's heaviest transcendental cost (16 layers × 8192 channels per position); the activation is computed elementwise with no matrix product (the w2 reduction is `FORWARD`'s `BL-GEMV`)
    - Gate: `make test-ffn` → last line `FFN TESTS: all passed`, exit 0

  - [ ]* 6.2 Write the SwiGLU property test in `tests/python/test_ffn_prop.py`
    - Drive `build/forward-harness` `ffn` mode: for random 8192-element gate and up vectors (including zeros), each output channel equals SiLU(gate)·up within tolerance and SiLU(0) = 0 exactly
    - **Property 9: SwiGLU is elementwise SiLU(gate) × up**
    - **Validates: Requirements 6.1, 6.2, 6.3**
    - Gate: `make t T=tests/python/test_ffn_prop.py` → last line `FFN-PROP TESTS: all passed`, exit 0

- [ ] 7. Compose the forward pass and wire the seven projections
  - [ ] 7.1 Implement `FW-TOKEN` and compare a single-position forward to the Oracle
    - Implement `FW-TOKEN USING FW-TOKEN-ID FW-POS FW-LOGITS` in `cobol/forward.cob`: preconditions first (`WL-HEADER-SCALARS` returns 0 and `RP-READY` = `"Y"`, else −1, no logits, KV unchanged, R8.6; `FW-POS` ∉ 0…2047 → −1, R8.8; `FW-TOKEN-ID` ∉ 0…128255 → −1, R8.9); read the token's embedding row through the `tok_embeddings` pointer at the 64-bit byte offset `id·2048·4` as the hidden state (the bit-exact `embeddings` stage, R8.1); for each of the 16 layers apply `RN-NORM` (attn_norm), the wq/wk/wv projections, `RP-ROTATE` on all 32 query and 8 key heads, `KV-STORE`, `AT-ATTEND`, the wo projection, the attention residual add, `RN-NORM` (ffn_norm), the w1/w3 projections, `FN-SWIGLU`, the w2 projection, and the feed-forward residual add (R8.2); then `RN-NORM` (final_norm) and the tied-embedding logits projection to 128256 (R8.3); `RETURN-CODE` 0 (R8.10); wire the seven projections (wq, wk, wv, wo, w1, w3, w2) and the logits as `BL-GEMV USING W-ptr x y dim0 dim1` with the design's shapes, each weight a Weight_Loader pointer never copied into `WORKING-STORAGE`, every other operation in COBOL (R7.1, R7.2, R7.3, R7.4, R7.5); when `FW-CAPTURE` = `"Y"` record each layer-0 stage and `final_norm` into the Stage_Capture record
    - Enable the harness `forward` mode (WL-LOAD, RP-INIT, KV-RESET, `FW-CAPTURE` on, one `FW-TOKEN` at position 0, write the captured layer-0 stages, `final_norm` and the logits); write `tests/python/test_forward_pos0.py` running the Oracle at `--prompt-len 1` for the same token and comparing every layer-0 stage plus `final_norm` and `logits` under the recorded tolerances, with `embeddings` required bit-for-bit (R8.1, R11.3); record the `embeddings` (zero-tolerance), `wq`/`wk`/`wv`/`wo`, `w1`/`w3`/`w2`, `attn_residual`/`ffn_residual` and `logits` rtol/atol and reasons in `docs/testing.md`
    - _Requirements: 7.1, 7.2, 7.3, 7.4, 7.5, 8.1, 8.2, 8.3, 8.5, 8.6, 8.8, 8.9, 8.10, 12.1, 12.2, 12.4_
    - COBOL notes to record: the embedding-row byte offset `id·2048·4` (~1.05e9) is a `BINARY-DOUBLE UNSIGNED` and `SET … UP BY` advances the loader pointer by that count to read the row from the mapping with no copy; a weight pointer passes straight into `BL-GEMV` so no 2048×2048/128256×2048 matrix enters `WORKING-STORAGE`; a residual add is an elementwise `COMP-1` loop, not delegated to BLAS; the stage-capture flag test costs nothing on the runtime path because `FW-CAPTURE` is zero unless a test sets it
    - Gate: `make t T=tests/python/test_forward_pos0.py` → last line `FORWARD-POS0 TESTS: all passed`, exit 0

  - [ ]* 7.2 Write the forward-pass property test in `tests/python/test_forward_determinism.py`
    - Drive `build/forward-harness` `forward` mode: two `FW-TOKEN` calls with the same token id, position, KV contents and `OPENBLAS_NUM_THREADS` produce bit-identical logits; and token ids outside 0…128255, positions outside 0…2047, and calls before a successful load / RoPE init each set `RETURN-CODE` −1, produce no logits, and leave the KV cache unchanged
    - **Property 12: The forward pass is deterministic**
    - **Validates: Requirements 8.7**
    - **Property 13: The forward pass rejects invalid inputs and missing preconditions**
    - **Validates: Requirements 8.6, 8.8, 8.9**
    - Gate: `make t T=tests/python/test_forward_determinism.py` → last line `FORWARD-DETERMINISM TESTS: all passed`, exit 0

- [ ] 8. Stage_Dumper for the gate
  - [ ] 8.1 Write `tests/cobol/forward-dump.cob` and a fast format check
    - `tests/cobol/forward-dump.cob` → `build/forward-dump` (test-only, never in the `build/cobotron` source list, R9.7): read the prompt ids from the generated `cobol/copy/acceptance-ids.cpy`, `WL-LOAD`, `RP-INIT`, `KV-RESET` once before the first call, set `FW-CAPTURE` on, run `FW-TOKEN` once per position in fixture order reusing the one growing KV cache (R9.1), and write exactly 20 Raw_Float32_Dumps named by Stage_Name: the 16 full-tensor layer-0 stages plus `final_norm` and `logits` stacked as `[rows, width]` with position p as row p (R9.3, R9.4), and `attn_scores`/`attn_probs` as the causal triangle (for each of 32 query heads in order, p+1 key entries per query position p, no masked entry, R9.5), each contiguous little-endian float32 with no header/padding/separator so its byte length is 4× the Oracle element count (R9.6); on a create/write failure, stop before any further dump, report the failing Stage, and exit non-zero (R9.8)
    - Accept an optional position-count argument (test-only, default 42) so the format check runs a 2-position subset fast; write `tests/python/test_forward_dump_format.py` that runs `build/forward-dump` over 2 positions and asserts exactly 20 files with the Stage_Names, each byte length = 4× the element count for its width and row count, and the causal-triangle entry count, with no extra bytes (R9.2, R9.3, R9.6)
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7, 9.8_
    - COBOL notes to record: the 42 prompt ids come from a committed generated copybook as a `VALUE` table, so the dumper parses no JSON; each full-tensor stage is appended row by row and written as a headerless `COMP-1` block (the M3 Raw_Float32_Dump), and the scores/probs triangle writes only the p+1 causal keys the single-token path actually computed
    - Gate: `make t T=tests/python/test_forward_dump_format.py` → last line `FORWARD-DUMP-FORMAT TESTS: all passed`, exit 0

- [ ] 9. The M5_Gate orchestrator
  - [ ] 9.1 Write `tools/m5_gate.py` and unit-test its comparison, triangle extraction and argmax
    - `tools/m5_gate.py`: produce the Oracle dumps for the 42 prompt ids and run `build/forward-dump` over all 42, then for each Stage in Oracle order load the Oracle `.npy` and the COBOL `.bin` and compare under the per-Stage tolerances recorded in `docs/testing.md`, extracting the Oracle causal triangle `oracle[h, p, 0:p+1]` in the COBOL order for `attn_scores`/`attn_probs` and requiring `embeddings` bit-for-bit (R11.1, R11.2, R11.3); compute the argmax over all 128256 logits at the last prompt position (row 41), lowest index on ties, and require it to equal `answer_ids[0]` = 791 (R11.4); on any failure report the earliest failing Stage first with its largest absolute diff, largest relative diff and the element location, and on a missing/shape-mismatched dump report that Stage, each without modifying any dump and exiting non-zero (R11.5, R11.6); on success print the pass line and exit 0 (R11.7); never loosen a tolerance or edit the fixture (R12.3), using exactly the recorded per-Stage tolerances (R12.5, R12.6)
    - Write `tests/python/test_m5_gate.py` exercising the gate logic on small synthetic arrays: the per-Stage allclose dispatch agrees with `np.allclose`, the causal-triangle extraction matches a hand-built reference, the lowest-index argmax rule, the earliest-failure/largest-diff reporting, the missing-dump and shape-mismatch paths, and that the tolerances the gate applies equal those documented in `docs/testing.md`
    - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5, 11.6, 11.7, 12.3, 12.5, 12.6_
    - Gate: `make t T=tests/python/test_m5_gate.py` → last line `M5-GATE TESTS: all passed`, exit 0

- [ ] 10. Build integration and the FFI audit
  - [ ] 10.1 Link `build/cobotron` and confirm the FFI audit stays green
    - Confirm `build/cobotron` links the seven runtime programs plus the `cobotron` main from their object modules with no C source and `cobc` exit 0 (R13.1, R13.2); run the existing FFI_Audit over the repository and confirm the seven new programs issue external calls only to `BL-GEMV` (a COBOL program-id) — OpenBLAS solely from `cobol/blas.cob`, glibc solely from `cobol/platform.cob`, no new C source and no new library call from any other program — so the audit stays green with no new exceptions (R13.3, R13.4)
    - _Requirements: 13.1, 13.2, 13.3, 13.4_
    - Gate: `make build/cobotron && make test-ffi-audit` → last line `FFI-AUDIT TESTS: all passed`, exit 0

- [ ] 11. Checkpoint: the full 42-position M5_Gate, full property profiles, and the M5 suite
  - Run the four per-operator drivers (`test-rmsnorm`, `test-rope`, `test-attention`, `test-ffn`), the property gates of 2.2, 3.3, 4.2, 5.2, 6.2, 7.2 again with `COBOTRON_PBT=full`, and the full `make test-m5` — which builds `build/cobotron` and the drivers, runs the per-operator drivers and the full-profile property drivers, `test-ffi-audit`, and the M5_Gate (the Oracle dumps and the COBOL Stage_Dumper over all 42 acceptance-prompt ids, every layer-0 Stage plus `final_norm` and `logits` compared under the documented tolerances with the causal part only for `attn_scores`/`attn_probs`, and the final-position argmax = 791). This is the checkpoint run (the ~6–9 minute full gate, `FUNCTION EXP`-bound) and is reserved from the per-task targets; show the last lines and exit codes.
  - Fix the earliest failing Stage first; never loosen a documented tolerance or edit the fixture to make a comparison pass.
  - Ensure all tests pass, ask the user if questions arise.

- [ ] 12. Milestone gate and commit
  - [ ] 12.1 Run the M5 milestone gate
    - Run `make test`, which runs `test-m1`, then `test-m2`, then `test-m3`, then `test-m4`, then `test-m5`, so all five suites are checked at the gate; confirm every layer-0 Stage matches the Oracle within its documented tolerance and the argmax of the final logits is the fixture's first token (791), and show the last lines and exit codes
    - The run exits 0 only if all five suites did, and its last printed line is `M5 TESTS: all passed`; if any stage fails, fix the earliest failing stage first and never widen a tolerance or edit the fixture to make a test pass
    - _Requirements: 13.5, 13.8_
    - Gate: `make test` → last line `M5 TESTS: all passed`, exit 0

  - [ ] 12.2 Commit the milestone
    - `git add` the M5 files by name (`cobol/rmsnorm.cob`, `cobol/rope-init.cob`, `cobol/rope.cob`, `cobol/kv-cache.cob`, `cobol/attention.cob`, `cobol/ffn.cob`, `cobol/forward.cob`, `cobol/cobotron.cob`, `cobol/copy/forward.cpy`, `cobol/copy/rope.cpy`, `cobol/copy/forward-stages.cpy`, `cobol/weight-loader.cob`, `cobol/copy/weight-loader.cpy`, `tools/oracle.py`, `tools/m5_gate.py`, `tests/cobol/test-header-scalars.cob`, `tests/cobol/test-rmsnorm.cob`, `tests/cobol/test-rope.cob`, `tests/cobol/test-attention.cob`, `tests/cobol/test-ffn.cob`, `tests/cobol/forward-dump.cob`, `tests/cobol/forward-harness.cob`, `tests/python/test_oracle_refs.py`, `tests/python/test_rmsnorm_prop.py`, `tests/python/test_rope_init.py`, `tests/python/test_rope_prop.py`, `tests/python/test_kv_cache.py`, `tests/python/test_kv_cache_prop.py`, `tests/python/test_attention_prop.py`, `tests/python/test_ffn_prop.py`, `tests/python/test_forward_pos0.py`, `tests/python/test_forward_determinism.py`, `tests/python/test_forward_dump_format.py`, `tests/python/test_m5_gate.py`, `docs/testing.md`, `Makefile`); confirm `git diff --cached --name-only | grep -E '^(models|build|\.venv)/'` prints nothing; commit with `feat(m5): COBOL Llama 3.2 forward pass with layer-0 Oracle parity`; do not push
    - _Requirements: 13.5_
    - Gate: `git log -1 --format=%s` → last line `feat(m5): COBOL Llama 3.2 forward pass with layer-0 Oracle parity`

## Notes

- `test-m5` is the M5 aggregate and checkpoint target (the four per-operator drivers, the full-profile property drivers, `test-ffi-audit`, and the full 42-position M5_Gate); `test-m1`…`test-m4` run the earlier suites unchanged; `make test` runs all five in order and is the final milestone gate, so M1–M4 are re-checked only there, not at the M5 checkpoint — except task 1.2, which touches the shared M3 loader and so re-runs `make test-m3` in its own gate.
- Sub-tasks marked with `*` are the property-based tests; each is either part of the `test-m5` aggregate (full profile) or the gate of its own task (fast profile), so none is skipped for the milestone. Core operator implementation sub-tasks are never marked optional.
- Each property sub-task carries a comment tag `# Feature: m5-forward-pass, Property <n>: <title>` in its test function and uses the shared `PBT` settings and the `COBOTRON_PBT` fast/full switch from `tests/python/harness.py`. Every property maps to exactly one property-based test; the per-task gate runs the fast profile (~50 examples), the checkpoint and final gate the full profile (~200).
- The property drivers and the per-operator comparisons reach the COBOL operators only through `build/forward-harness` and the four per-operator drivers, all of which `CALL` only the `RN-`/`RP-`/`KV-`/`AT-`/`FN-`/`FW-` program-ids and `BL-GEMV`, and reach the model weights only as Weight_Loader pointers; the FFI boundary (OpenBLAS via `cobol/blas.cob`, glibc via `cobol/platform.cob`) is unchanged and the audit keeps passing with no new exceptions.
- Per-task tests use the smallest input that proves the point (one 2048 vector, one 64-head, one position, one 8192 row, a two-position cache, a single-position forward), each under a minute. The full 42-position dump-and-compare and the full property profiles are ~6–9 minutes because `FUNCTION EXP`/`COS`/`SIN` are slow in GnuCOBOL 3.1.2, and run only at the checkpoint (task 11) and the final gate (task 12.1).
- Each stage's rtol/atol and its numerical reason are recorded in `docs/testing.md` in the task that first establishes that comparison (the norms in 2.1, the RoPE tables in 3.1, `q_rope`/`k_rope` in 3.2, the attention stages in 5.1, `swiglu` in 6.1, and `embeddings`/the projections/the residuals/`logits` in 7.1). The Oracle and the Hugging Face reference are authoritative; a disagreement is a COBOL defect to fix at its earliest failing stage, never a tolerance to loosen or a fixture to edit.
- COBOL builds run one at a time and a property driver never executes `build/forward-harness` while a `cobc` task is relinking it, so the waves below place every COBOL-building task in its own wave. The two parallel-safe pairs are both Python-only tasks that neither compile COBOL nor run the harness: `{1.1, 1.3}` (the Makefile edit and the Oracle reference writers) and `{8.1, 9.1}` (the dumper's `cobc` build runs no harness while the synthetic `m5_gate` unit test runs no COBOL).

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "1.3"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["3.1"] },
    { "id": 5, "tasks": ["3.2"] },
    { "id": 6, "tasks": ["3.3"] },
    { "id": 7, "tasks": ["4.1"] },
    { "id": 8, "tasks": ["4.2"] },
    { "id": 9, "tasks": ["5.1"] },
    { "id": 10, "tasks": ["5.2"] },
    { "id": 11, "tasks": ["6.1"] },
    { "id": 12, "tasks": ["6.2"] },
    { "id": 13, "tasks": ["7.1"] },
    { "id": 14, "tasks": ["7.2"] },
    { "id": 15, "tasks": ["8.1", "9.1"] },
    { "id": 16, "tasks": ["10.1"] },
    { "id": 17, "tasks": ["12.1"] },
    { "id": 18, "tasks": ["12.2"] }
  ]
}
```
