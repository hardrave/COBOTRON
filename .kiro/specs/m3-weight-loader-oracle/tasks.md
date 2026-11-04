# Implementation Plan: M3 Weight_Loader and Oracle

## Overview

The plan follows the pipeline order of the design, earliest stage first so later stages inherit working code: Makefile wiring and the two copybooks the loader needs, the Comparison_Tool and the Broken_File_Generator that the COBOL tests consume, then the Weight_Loader built up in the Weight_Reader check order (mapping and checksum, the 14 structural checks and the broken-file refusals, the tensor-pointer handout and its read fidelity, the bit-exact spot-check gate), then the numpy Oracle (one layer, the full Forward_Pass with dumps, its determinism, and the dedicated query-projection reference), the query-projection numeric gate, the Hugging Face verification checkpoint, a full-profile checkpoint, and the milestone gate. Languages are those of the design: GnuCOBOL free format for `cobol/` and `tests/cobol/`, Python 3.12 for `tools/` and `tests/python/`, and GNU make. No C source is written anywhere; the FFI_Audit from M2 still enforces that.

Conventions for every task:

- Every leaf task ends with a gate: "Gate: `<command>` → last line `<line>`", run from the repository root, exit status 0. The task is done only after the gate has been run and its last lines and exit code shown to the user. A clean compile is never a gate; the gate runs the actual test.
- Commands run from the repository root. Python gates use `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python …`, which is what the Makefile exports; property drivers add `COBOTRON_PBT=fast`. COBOL tests build to `build/test-<name>` and print `<NAME> TESTS: all passed` on success.
- Per the workflow steering: after a task, run only that task's own test. The full/slow runs (the full Forward_Pass, the full Oracle verification against Hugging Face, the sha256 of the weight file, and the full property profile) run only at the checkpoint tasks and the final gate, never per task.
- Per-task tests use the smallest input that proves the point: the checksum/read/name harnesses need no payload, the refusal test uses the kilobyte sparse files, and the per-task Oracle checks use one token and one layer. A per-task test stays well under a minute; where one would not, it is flagged and a smaller test proposed.
- Property tests have two profiles via `COBOTRON_PBT` (fast ≈ 50 examples, full ≈ 100+), from the shared `tests/python/harness.py`. The per-task gate runs `COBOTRON_PBT=fast`; the checkpoints and the final gate run `COBOTRON_PBT=full`.
- Make file rules depend only on the inputs they build, so make recompiles only the `.cob` whose own source (or a copybook it `COPY`s) changed and relinks a test binary only when its loader, a wrapper, or its own source changed; a second run with nothing changed does zero work.
- The numpy float32 reference is authoritative. When COBOL output disagrees with the Weight_Reader or the Oracle, the reference is right until proven otherwise; no fixture, literal, or tolerance is ever widened to make a test pass. The two project gates are bit-exact (the spot-check) and `allclose(rtol=1e-4, atol=2048·1e-6)` (the query projection), stated in the test source and never loosened.
- Any task that writes COBOL lists, in its result notes, each non-obvious COBOL feature used, one sentence each.

## Tasks

- [ ] 1. Makefile wiring and the loader's copybooks
  - [ ] 1.1 Add the M3 variables, file rules and phony targets to the Makefile
    - File rule `cobol/copy/canonical-order.cpy: tools/weight_format.py tools/constants.py tools/gen_canonical_cpy.py` running `$(PY) -m tools.gen_canonical_cpy > $@`, so the generated copybook rebuilds only when the Python layout changes
    - File rules `build/test-weight-loader`, `build/test-query-projection`, and `build/weight-loader-harness`, each listing `cobol/weight-loader.cob cobol/platform.cob cobol/blas.cob` and the three copybooks (`cobol/copy/weight-loader.cpy cobol/copy/architecture.cpy cobol/copy/canonical-order.cpy`) and its own driver as prerequisites, compiling with `$(COBC) $(COBFLAGS)` and `$(BLAS_LIB)` to a temp name renamed only on success so a cobc failure leaves no stale binary (R15.1, R15.2, R15.4)
    - Phony `test-weight-loader` runs `build/test-weight-loader`; phony `test-query-projection` runs `build/test-query-projection`; both exit with the run's status (R15.6, R15.7)
    - Phony `test-m3` (the M3 aggregate and checkpoint target) runs `test-weight-loader`, `test-query-projection`, the Oracle verification mode, the broken-file refusal, and the M3 property/drift drivers at `COBOTRON_PBT=full`, names any failing suite, and prints `M3 TESTS: all passed` only when every M3 suite exited 0 (R15.5, R15.10)
    - Redefine phony `test` to run `test-m1`, then `test-m2`, then `test-m3`, exiting 0 only if all three did, so the final printed line of `make test` is `M3 TESTS: all passed` and the earlier milestones are preserved in the gate (R15.8)
    - `## description` help lines (≤ 80 chars) for `test-m3`, `test-weight-loader`, `test-query-projection`
    - _Requirements: 15.1, 15.2, 15.3, 15.4, 15.5, 15.6, 15.7, 15.8, 15.10_
    - Gate: `make help` → the listing includes `test-weight-loader`, `test-query-projection`, `test-m3` and `test`; exit 0

  - [ ] 1.2 Write `tools/gen_canonical_cpy.py`, generate `cobol/copy/canonical-order.cpy`, and the drift test
    - `gen_canonical_cpy.py` imports `canonical_tensors()` and `layout()` from `tools.weight_format` and writes the 146-entry table: each entry as its own `05 FILLER` group holding the 64-byte name as an exact hex literal (text plus NUL padding), `ndim`, and the four dims, followed by a `REDEFINES` of the whole block as `WL-CANON-ENTRY OCCURS 146`, so the table is both initialised and subscriptable
    - `make cobol/copy/canonical-order.cpy` produces the committed copybook; `tests/python/test_weight_loader_canonical.py` asserts the committed file is byte-identical to a fresh generation, so the COBOL table can never silently diverge from the Python layout
    - _Requirements: 5.1, 5.4_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_loader_canonical.py` → last line `CANONICAL-ORDER TESTS: all passed`, exit 0

  - [ ] 1.3 Write `cobol/copy/architecture.cpy` and its drift test
    - The expected Architecture_Constants in header-field order: the 16 integer fields as `BINARY-LONG VALUE`, the five f64 fields (`rms_norm_eps`, `rope_theta`, `rope_factor`, `rope_low_freq_factor`, `rope_high_freq_factor`) as `PIC X(8) VALUE X"…"` little-endian IEEE-754 patterns so the comparison is bit for bit
    - `tests/python/test_weight_loader_arch.py` asserts each `X"…"` literal equals `struct.pack("<d", value)` for the matching `tools.constants` value and each integer `VALUE` equals its constant, so the copybook cannot drift from the single source of truth
    - _Requirements: 4.1, 4.3_
    - COBOL notes to record: a `PIC X(8) VALUE X"…"` holds a raw 8-byte pattern compared alphanumerically (bit for bit), which is the COBOL equivalent of the Weight_Reader's `_f64_bits(got) == _f64_bits(want)` and avoids `COMP-2` numeric-equality edge cases
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_loader_arch.py` → last line `ARCHITECTURE TESTS: all passed`, exit 0

- [ ] 2. Comparison_Tool
  - [ ] 2.1 Write `tools/compare_dump.py`
    - CLI: dump path, `.npy` reference path, optional `--rtol` (default `1e-5`), optional `--atol` (default `1e-8`); parse tolerances first and reject a negative or unparseable value before reading arrays (R14.5, R14.7); open both paths and reject any open/read error or invalid `.npy` before comparing (R14.6)
    - Read the dump with `np.fromfile(dtype="<f4")` and the reference with `np.load`; on an element-count mismatch report both counts and exit non-zero without comparing (R14.1, R14.2); otherwise compare with `np.allclose(actual, expected, rtol, atol)`, exit 0 iff within tolerance, else report the largest absolute diff, the largest relative diff, and the flat index of the largest absolute diff (R14.3, R14.4)
    - An example test `tests/python/test_compare_dump.py` exercises a within-tolerance pass, an out-of-tolerance fail with the reported diffs, and each malformed-input rejection
    - _Requirements: 14.1, 14.2, 14.3, 14.4, 14.5, 14.6, 14.7_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_compare_dump.py` → last line `COMPARE-DUMP TESTS: all passed`, exit 0

  - [ ] 2.2 Add the allclose-agreement property test to `tests/python/test_compare_dump.py`
    - Generate equal-length float32 array pairs and non-negative `rtol`/`atol` straddling the pass/fail band; assert the tool exits 0 iff `numpy.allclose(actual, expected, rtol, atol)` is true, and on a false result reports the true largest absolute diff, the true largest relative diff, and the flat index of the largest absolute diff
    - **Property 5: The Comparison_Tool agrees with numpy allclose**
    - **Validates: Requirements 14.3, 14.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_compare_dump.py` → last line `COMPARE-DUMP TESTS: all passed`, exit 0

  - [ ] 2.3 Add the malformed-input-rejection property test to `tests/python/test_compare_dump.py`
    - Generate count mismatches, unreadable/invalid paths, and negative or unparseable tolerance strings; assert the tool exits non-zero and emits no allclose verdict for every such input
    - **Property 6: The Comparison_Tool refuses malformed inputs without comparing**
    - **Validates: Requirements 14.2, 14.6, 14.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_compare_dump.py` → last line `COMPARE-DUMP TESTS: all passed`, exit 0

- [ ] 3. Broken_File_Generator
  - [ ] 3.1 Write `tools/break_weights.py`
    - Derive 15 defect files under `build/broken/` from a valid Weight_File input (default `models/cobotron/weights.bin`): one per check `magic`…`bounds` plus one `truncated` file cut below 19,200 bytes, each differing by exactly one defect that violates its target's precondition while leaving every earlier check satisfiable (R8.1, R8.2)
    - Write each as a sparse file (real header-and-directory bytes plus any byte a defect must set, the payload a file hole) so the 15 occupy kilobytes, never modifying the committed `models/` file (R8.5); recompute and rewrite the Header_Checksum for any in-range defect that is not itself the `header_checksum` target so the file reaches exactly its intended check (R8.4)
    - Refuse a missing/unreadable/invalid input (checked with `open_weights(path, verify_payload=False)`): write no files, leave existing `build/` outputs unchanged, exit non-zero naming the unmet precondition (R8.7); after writing each file, self-confirm by opening it with `open_weights(..., verify_payload=False)` and asserting the raised `WeightFormatError.check` equals the intended target (for `truncated`, the first check whose bytes fall past the file length), erroring out if any file fails to fail as intended (R8.3)
    - _Requirements: 8.1, 8.2, 8.4, 8.5, 8.7_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.break_weights` → last line `BREAK-WEIGHTS: 15 self-confirmed defect files in build/broken`, exit 0

  - [ ] 3.2 Write the generator property test in `tests/python/test_break_weights.py`
    - Over the 15 defect targets and two consecutive runs from the same valid input: each written file is rejected by the Weight_Reader naming exactly its target check, and the two runs produce byte-identical output files with identical names
    - **Property 7: The Broken_File_Generator is deterministic and self-confirming**
    - **Validates: Requirements 8.2, 8.3, 8.6**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_break_weights.py` → last line `BREAK-WEIGHTS TESTS: all passed`, exit 0

- [ ] 4. Weight_Loader
  - [ ] 4.1 Write the loader skeleton, overlays, Header_Checksum, and the harness
    - `cobol/weight-loader.cob` (program-id `WEIGHT-LOADER`, prefix `WL-`, **not** `INITIAL`) and `cobol/copy/weight-loader.cpy` (the caller-side `WL-PATH-PTR`, `WL-DIAG`, `WL-TENSOR-NAME`, `WL-TENSOR-POINTER`, `WL-TENSOR-DIM0/DIM1` records, no CALL statements)
    - The `LINKAGE SECTION` header and directory overlays at the exact byte offsets of `docs/weight-format.md` using native usages (`BINARY-LONG`, `BINARY-DOUBLE UNSIGNED`, `COMP-2`, `PIC X(n)`, never `PIC 9 COMP`), the `WL-H-CHECKSUM` `REDEFINES` split into `WL-H-CK-LOW`/`WL-H-CK-HIGH`, and the `WL-PARSED` working-state table
    - The Header_Checksum paragraph over the 19,200-byte `WL-COVERED PIC X(19200)` region: `WL-CK-A`/`WL-CK-B` in `BINARY-DOUBLE`, bytes 64–71 and 208–239 read as zero, each other byte `FUNCTION ORD(…) − 1`, modulus 2,147,483,647 with add/compare/subtract only
    - `tests/cobol/weight-loader-harness.cob` → `build/weight-loader-harness`, a thin driver that reads one generated case from a binary input file and writes raw output, exposing a checksum-over-buffer entry now and the read/name entries used by 4.5/4.6, CALLing only `WEIGHT-LOADER`/`PF-`/`BL-` entries so the FFI_Audit still passes
    - _Requirements: 3.1, 3.2_
    - COBOL notes to record: a program not declared `INITIAL` keeps its `WORKING-STORAGE` between calls, which is how the mapping pointer, length, and parsed directory survive from `WL-LOAD` to a later `WL-TENSOR-PTR`/`WL-UNMAP`; native usages (`BINARY-LONG`/`BINARY-DOUBLE UNSIGNED`/`COMP-2`) read the little-endian file fields directly on x86-64 whereas `PIC 9 COMP` would byte-swap them; `FUNCTION ORD(ch)` returns the 1-based collating position so `ORD − 1` is the 0…255 byte value; `REDEFINES` gives a second description of the same 8 checksum bytes so the low half (A) and high half (B) read as two `BINARY-LONG` without forming the packed 64-bit number
    - Gate (shared with 4.2)

  - [ ] 4.2 Write the Header_Checksum property test in `tests/python/test_weight_loader_checksum.py`
    - Drive `build/weight-loader-harness` with random 19,200-byte buffers, 0xff runs, ramps, and the `docs/weight-format.md` worked examples; assert the COBOL checksum equals `tools.weight_format.header_checksum` for the same bytes as a 64-bit value and in its split low half (A) and high half (B)
    - **Property 1: Header_Checksum matches the Python reference**
    - **Validates: Requirements 3.1, 3.2**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_weight_loader_checksum.py` → last line `WEIGHT-LOADER-CHECKSUM TESTS: all passed`, exit 0

  - [ ] 4.3 Implement `WL-LOAD` validation, map/unmap, and the broken-file refusals
    - `WL-LOAD`: release any prior mapping (idempotent reload), `CALL "PF-MAP-FILE"` passing the full byte length, and on its failure set `RETURN-CODE` −1 with no check run and `WORKING-STORAGE` unchanged (R1.1, R1.3); read everything through `SET ADDRESS OF` a LINKAGE item, never copying tensor data (R1.2)
    - Run the 14 checks in Weight_Reader order — `magic`, `format_version`, `header_size`, `dtype`, `tensor_count`, `directory_layout`, `file_size`, `header_checksum`, `architecture`, `canonical_order`, `alignment`, `byte_length`, `overlap`, `bounds` — each bounding its byte range against `WL-MAP-LEN` first so a truncated file is refused at the first check whose bytes fall past the mapping with no byte at or beyond `WL-MAP-LEN` read; stop at the first failure, set `RETURN-CODE` −1, record `WL-DIAG-CHECK` (plus `WL-DIAG-STORED`/`WL-DIAG-COMPUTED` for `header_checksum`, `WL-DIAG-CONST` for `architecture`, `WL-DIAG-INDEX` for the directory checks), and hand out no pointer (R2, R3.3, R3.4, R3.5, R4, R5, R7); skip `payload_checksum` entirely
    - On all 14 passing, populate `WL-PARSED` and set the loaded flag; `WL-UNMAP` releases the recorded pointer/length via `PF-UNMAP-FILE` (−1 and no call when nothing is mapped, R1.4, R1.5); `WL-TENSOR-PTR` returns NULL/0/−1 before a successful load (R6.6)
    - Write the broken-file refusal portion of `tests/cobol/test-weight-loader.cob`: run the generator, `WL-LOAD` each of the 15 files, assert `RETURN-CODE` −1 with `WL-DIAG-CHECK` equal to the intended check name and a following `WL-TENSOR-PTR` returning NULL/non-success, then delete the 15 files (R7.1–7.5, R8.8)
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 3.3, 3.4, 3.5, 4.1, 4.2, 4.4, 4.5, 5.1, 5.2, 5.4, 5.5, 5.6, 5.7, 5.8, 6.6, 7.1, 7.2, 7.3, 7.4, 7.5_
    - COBOL notes to record: every `ENTRY` ends with `GOBACK` and the helper paragraphs go after all entries, the ordering whose violation crashed `PF-MAP-FILE` in M2; the byte length passed to `PF-MAP-FILE`/`PF-UNMAP-FILE` is a `BINARY-DOUBLE UNSIGNED` because it reaches 4.9 billion; a name/region compare uses `LOW-VALUES` (the COBOL name for the NUL byte) for the directory's NUL padding, and the generated copybook's 64-byte hex literal lets the whole name region compare in one statement
    - Gate: `make test-weight-loader` → last line `WEIGHT-LOADER TESTS: all passed`, exit 0

  - [ ] 4.4 Implement the `WL-TENSOR-PTR` positive path
    - On a byte-for-byte case-sensitive match of the trimmed `WL-TENSOR-NAME` against the parsed directory, `SET WL-TENSOR-POINTER TO WL-MAP-PTR` then `SET … UP BY <entry data_offset>` so the pointer is mapping start + `data_offset`, report `dim0`/`dim1` for a 2-D tensor and `dim0`/0 for a 1-D tensor, and set `RETURN-CODE` 0; the pointer stays valid for direct reads while the mapping lives (R6.1, R6.2, R6.3, R6.4)
    - On no match, including an empty name, set the pointer NULL, both dims 0, `RETURN-CODE` −1 (R6.5); wire the harness read and name-lookup entries to this path
    - _Requirements: 6.1, 6.2, 6.3, 6.4, 6.5_
    - COBOL notes to record: `SET ptr UP BY n` advances a `USAGE POINTER` by a byte count held in a 64-bit `BINARY-DOUBLE UNSIGNED`, since a tensor's `data_offset` exceeds a 32-bit range
    - Gate (shared with 4.5)

  - [ ] 4.5 Write the tensor-read fidelity property test in `tests/python/test_weight_loader_read.py`
    - Drive the harness over random (tensor, element index) pairs including index 0, the last element, and the first and last row of a 2-D tensor; assert the float32 value read through the loader's pointer at `mapping start + data_offset + 4·index` is bit-for-bit identical to the Weight_Reader's value, and the reported dims equal the canonical dims (2-D → `dim0` rows, `dim1` cols; 1-D → `dim0`, 0)
    - **Property 3: Valid tensor reads are bit-exact and dimensions are correct**
    - **Validates: Requirements 6.1, 6.3, 6.4, 9.1, 9.2, 9.3, 9.6**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_weight_loader_read.py` → last line `WEIGHT-LOADER-READ TESTS: all passed`, exit 0

  - [ ] 4.6 Write the name-lookup property test in `tests/python/test_weight_loader_name.py`
    - Drive the harness with random non-canonical names, the empty name, wrong-case names, and one-byte-off names, plus a lookup requested before a successful load; assert `WL-TENSOR-PTR` sets the pointer NULL, both dims 0, and `RETURN-CODE` −1 for every such case
    - **Property 4: Unknown or pre-load names are rejected**
    - **Validates: Requirements 6.5, 6.6**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_weight_loader_name.py` → last line `WEIGHT-LOADER-NAME TESTS: all passed`, exit 0

  - [ ] 4.7 Add the bit-exact spot-check to `tests/cobol/test-weight-loader.cob` — milestone gate (bit-exact)
    - `WL-LOAD` the committed file and obtain pointers for a fixed set of four tensors spanning 2-D and 1-D — `tok_embeddings` (2-D), `layer.0.attn_norm` (1-D), `layer.0.wq` (2-D), `norm` (1-D); on any load or lookup failure report the failing tensor/step and exit non-zero (R9.5)
    - Read at least 200 float32 values from predetermined positions through the loader's pointers, including at least one value from the first row and one from the last row of a 2-D tensor and at least one from a 1-D tensor so cross-boundary offset arithmetic is exercised, and write them in read order as a Raw_Float32_Dump (R9.1, R9.6)
    - A Python step reads the same positions with the Weight_Reader and `compare_dump.py` checks them as raw 32-bit values byte-for-byte with zero tolerance; on any differing bit report the position, loader value, and reference value and exit non-zero (R9.2, R9.3, R9.4). This is the project gate's bit-exact spot-check from `roadmap.md`
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 15.6_
    - COBOL notes to record: a Raw_Float32_Dump is written as one `WRITE` of a `COMP-1 OCCURS n` block redefined as `PIC X(n·4)`, a headerless little-endian float32 file the Comparison_Tool reads with `np.fromfile(dtype="<f4")`; `MOVE 0 TO RETURN-CODE` before a passing `STOP RUN` keeps the exit status 0
    - Gate: `make test-weight-loader` → last line `WEIGHT-LOADER TESTS: all passed`, exit 0

- [ ] 5. Oracle
  - [ ] 5.1 Write the Transformer_Layer in `tools/oracle.py`
    - Open the Weight_File with `open_weights` (full validation), reporting the rejection reason and computing no stage if it raises `WeightFormatError` (R11.6); build the embedding rows; implement one Llama decoder layer in numpy float32 exactly as `docs/weight-format.md` specifies: `attn_norm` RMSNorm (eps 1e-5), `wq`/`wk`/`wv`, head reshape (32 query heads, 8 kv heads, head_dim 64), `q_rope`/`k_rope` with the `rotate_half` convention and Llama 3 scaling (theta 500000, factor 32.0, low 1.0, high 4.0, original max 8192), causal-masked scaled dot-product attention with GQA, `attn_context`, `wo`, the residual add, `ffn_norm`, `w1`/`w3`, `swiglu` (`silu(w1)·w3`), `w2`, and the second residual add
    - A per-task example test in `tests/python/test_oracle.py` runs the layer on a one-token input twice and asserts bit-identical float32 output (smallest input that proves the point)
    - _Requirements: 11.1, 11.2, 11.6_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_oracle.py` → last line `ORACLE TESTS: all passed`, exit 0

  - [ ] 5.2 Add the Forward_Pass and the dump mode to `tools/oracle.py`
    - Stack the Transformer_Layer over all 16 layers (layer *i* uses `layer.<i>.*`), then `final_norm` (RMSNorm with `norm`) and `logits = final_norm · tok_embeddingsᵀ` width 128256, for 1…2048 positions, running the 42 acceptance `prompt_ids` when asked (R11.1, R11.3, R11.4)
    - Dump mode emits the float32 tensor of every Stage in the Stage_Names list — the 18 layer-0 stages plus `final_norm` and `logits`, exactly 20 `.npy` files, float32 and C-contiguous, under `build/oracle-dump/`, one file per stage named `<stage>.npy`, written atomically (temp then rename) so a failure leaves no partial file and never writing under `models/` or `tests/fixtures/` (R11.5, R12.1, R12.2, R12.3, R12.5)
    - The dump command reports the count on its last line; the per-task gate runs it on a one-token prompt (full-length prompts are reserved for the checkpoint)
    - _Requirements: 11.1, 11.3, 11.4, 11.5, 12.1, 12.2, 12.3, 12.5_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.oracle --dump build/oracle-dump --prompt-len 1` → last line `ORACLE DUMP: 20 .npy files in build/oracle-dump`, exit 0

  - [ ] 5.3 Add the Oracle determinism property test to `tests/python/test_oracle.py`
    - Over random short prompt-id sequences, run the Oracle twice on the same weights and ids and assert bit-identical float32 values for every emitted stage and byte-identical Intermediate_Dump files
    - **Property 8: The Oracle is deterministic**
    - **Validates: Requirements 11.1, 12.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_oracle.py` → last line `ORACLE TESTS: all passed`, exit 0

  - [ ] 5.4 Add the dedicated raw-embedding query-projection reference helper to `tools/oracle.py`
    - `write_query_projection_reference(weights, out_path)` reads the raw `tok_embeddings` row for the first acceptance-prompt id (`<|begin_of_text|>` = 128000) and the `layer.0.wq` weight through `open_weights`, computes `WQ @ E[128000]` in float32 with **no RMSNorm** on either side, and writes the 2048-element result as a `.npy`; this is the reference the M3 query-projection gate compares against, not the `wq` Stage dump (whose input is `attn_norm(embedding)`)
    - _Requirements: 10.2_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.oracle --query-ref build/qproj-ref.npy` → last line `ORACLE QUERY-REF: wrote 2048 values to build/qproj-ref.npy`, exit 0

- [ ] 6. Query_Projection_Test — milestone gate (layer.0.wq within tolerance)
  - [ ] 6.1 Write `tests/cobol/test-query-projection.cob` and its gate
    - `WL-LOAD` the committed file and obtain the pointer and dims for `tok_embeddings` ([128256, 2048]) and `layer.0.wq` ([2048, 2048]); on either load or lookup failure report it and exit non-zero before projecting (R10.1, R10.5)
    - Read the 2048-element embedding row of the first acceptance-prompt token through the loader's `tok_embeddings` pointer at byte offset `t·2048·4` (held in a `BINARY-DOUBLE UNSIGNED`), `CALL "BL-GEMV" USING WQ x y 2048 2048` to compute `q = WQ·x`, and write the 2048-element result as a Raw_Float32_Dump (R10.1)
    - `compare_dump.py` checks the dump against the dedicated raw-embedding reference (`tools/oracle.py --query-ref`) under `allclose(rtol=1e-4, atol=2048·1e-6)`, stated in the test source and never widened; on a tolerance failure report the largest absolute diff, the largest relative diff, and the index and exit non-zero (R10.2, R10.3, R10.4). This is the project gate's `layer.0.wq` projection within tolerance from `roadmap.md`
    - _Requirements: 10.1, 10.2, 10.3, 10.4, 10.5, 15.7_
    - COBOL notes to record: `W` is passed to `BL-GEMV` as the loader's `USAGE POINTER` straight into the wrapper (an address inside the mapping, never a COBOL copy of the 16 MB matrix); a row-major `W·x` for `W` of shape `[dim0, dim1]` is `BL-N = dim0`, `BL-K = dim1`, which the wrapper issues as `sgemv_('T', dim1, dim0, …)`
    - Gate: `make test-query-projection` → last line `QUERY-PROJECTION TESTS: all passed`, exit 0

- [ ] 7. Oracle verification against Hugging Face (checkpoint)
  - [ ] 7.1 Implement and run the Oracle verification mode
    - Verification mode computes the Forward_Pass for the 42-token acceptance prompt and obtains the Reference_Transformer's float32 eager logits and the 17 `output_hidden_states` points for the same prompt (R13.1); the binding discrete gate is argmax equal at every input position (R13.3) and greedy ids equal `answer_ids` in order, stopping at `[128001, 128008, 128009]` (R13.4)
    - The secondary float check compares each of the 17 hidden-state points and the final logits against a recorded measured-and-margin bound (`measured max abs diff × 4`, rounded up), reporting the earliest failing layer first; on its first run it measures every bound, but the hard 1e-3 sanity ceiling gates it — if any measured max abs diff exceeds 1e-3 it records no bound, marks verification not passed, and prints the measured max abs diff and the index/position of the largest difference for all 16 decoder layers and the final logits for inspection (R13.2); fill the bounds table in `design.md` with the measured and ×4 values only when the ceiling is cleared
    - On any logits/argmax/greedy disagreement exit non-zero without altering the fixture or widening a bound (R13.5); on an unavailable Reference or fixture report which input was missing and exit non-zero (R13.6). This is a checkpoint run (full Forward_Pass + Hugging Face), reserved from the per-task targets
    - _Requirements: 13.1, 13.2, 13.3, 13.4, 13.5, 13.6_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.oracle --verify` → last line `ORACLE VERIFY: all passed`, exit 0

- [ ] 8. Checkpoint: full property profile and the M3 suite
  - Run the property gates of 2.2, 2.3, 3.2, 4.2, 4.5, 4.6, 5.3 again with `COBOTRON_PBT=full` (100+ examples each, plus the documented fixed cases — the two checksum worked examples, all 15 defect targets, the first/last rows of a 2-D tensor), then `make test-m3` (both COBOL gate drivers, the Oracle verification, the broken-file refusal, and the drift tests), and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [ ] 9. Milestone gate and commit
  - [ ] 9.1 Run the M3 milestone gate
    - Run `make test`, which runs `test-m1`, then `test-m2`, then `test-m3`, so all three suites are checked at the gate; confirm the bit-exact spot-check and the `layer.0.wq` query projection both pass, and show the last lines and exit codes
    - The run exits 0 only if all three suites did, and its last printed line is `M3 TESTS: all passed`
    - If any stage fails, fix the earliest failing stage first; never widen a tolerance or edit a fixture to make a test pass
    - _Requirements: 15.5, 15.8, 15.9, 15.10_
    - Gate: `make test` → last line `M3 TESTS: all passed`, exit 0

  - [ ] 9.2 Commit the milestone
    - `git add` the M3 files by name (`cobol/weight-loader.cob`, `cobol/copy/weight-loader.cpy`, `cobol/copy/architecture.cpy`, `cobol/copy/canonical-order.cpy`, `tools/gen_canonical_cpy.py`, `tools/oracle.py`, `tools/compare_dump.py`, `tools/break_weights.py`, `tests/cobol/test-weight-loader.cob`, `tests/cobol/test-query-projection.cob`, `tests/cobol/weight-loader-harness.cob`, `tests/python/test_weight_loader_*.py`, `tests/python/test_compare_dump.py`, `tests/python/test_break_weights.py`, `tests/python/test_oracle.py`, `docs/weight-format.md`, `Makefile`); confirm `git diff --cached --name-only | grep -E '^(models|build|\.venv)/'` prints nothing; commit with `feat(m3): COBOL weight loader and numpy oracle with validation, spot-check and query-projection gates`; do not push
    - _Requirements: 15.8_
    - Gate: `git log -1 --format=%s` → last line `feat(m3): COBOL weight loader and numpy oracle with validation, spot-check and query-projection gates`

## Notes

- `test-m3` is the M3 aggregate and checkpoint target (the two COBOL gate drivers, the Oracle verification, the broken-file refusal, and the full property/drift profile); `test-m1` and `test-m2` run the earlier suites unchanged; `make test` runs all three in order and is the final milestone gate, so M1 and M2 are re-checked only there, not at the M3 checkpoints.
- No sub-task is marked optional. Every test sub-task is either part of the `test-m3` aggregate or the gate of its own task, so none can be skipped — the same reasoning the M1 and M2 plans used.
- Each property sub-task carries a comment tag `# Feature: m3-weight-loader-oracle, Property <n>: <title>` in its test function and uses the shared `PBT` settings and the `COBOTRON_PBT` fast/full profile switch from `tests/python/harness.py`.
- The property tests drive the COBOL loader only through `build/weight-loader-harness`, which CALLs only the `WEIGHT-LOADER`/`PF-`/`BL-` entries, so the M2 FFI_Audit keeps passing with the harness present.
- The two project gates are bit-exact (the spot-check, task 4.7) and `allclose(rtol=1e-4, atol=2048·1e-6)` (the query projection, task 6.1). The loader runs checks 1–14 and deliberately skips `payload_checksum`; the Oracle's `open_weights` verifies the payload checksum offline.
- Per-task tests use the smallest input (one token, one layer) and the kilobyte sparse defect files; the full Forward_Pass, the full Oracle verification against Hugging Face, and the full property profile run only at the checkpoint (task 8) and the final gate (task 9).

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "1.2", "1.3", "2.1", "3.1", "5.1"] },
    { "id": 1, "tasks": ["2.2", "3.2", "4.1", "5.2"] },
    { "id": 2, "tasks": ["2.3", "4.2", "4.3", "5.3", "5.4"] },
    { "id": 3, "tasks": ["4.4", "7.1"] },
    { "id": 4, "tasks": ["4.5", "4.6", "4.7"] },
    { "id": 5, "tasks": ["6.1"] },
    { "id": 6, "tasks": ["9.1"] },
    { "id": 7, "tasks": ["9.2"] }
  ]
}
```
