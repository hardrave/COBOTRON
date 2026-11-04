# Requirements Document

## Introduction

M3 of the COBOTRON roadmap. M3 delivers the first half of the real model work and the reference it will be judged against:

1. A COBOL **Weight_Loader** that memory-maps `models/cobotron/weights.bin` (the file M1 converts, documented in `docs/weight-format.md`) through the M2 Platform_Wrapper, validates every structural fact in the file before trusting it, and then hands out one memory pointer per tensor. Tensors are large (the file is 4,943,276,800 bytes), so a tensor is never copied into a COBOL table: each is reached as a mapped pointer laid under a `LINKAGE SECTION` item.
2. A numpy **Oracle** that reads the same `weights.bin` and computes one transformer layer plus the final logits, dumps every intermediate step of layer 0 as `.npy` files, and in a verification mode checks itself against Hugging Face `transformers` in float32 (logits close, identical argmax at every position, and the same greedy ids as `tests/fixtures/acceptance.json`).
3. A **Comparison_Tool** that compares a raw float32 dump written by COBOL against a `.npy` reference under configurable relative and absolute tolerances.
4. The first real numeric tests of the project: a layer-0 query projection computed in COBOL through the M2 `BL-GEMV` wrapper and compared to the Oracle; a spot-check that reads a few hundred values through the Weight_Loader and matches Python's reading of the same file bit-for-bit; and a Broken_File_Generator that produces weight files with exactly one defect each, every one of which the Weight_Loader must refuse. The generated broken files are sparse (the header and directory are real bytes, the multi-gigabyte payload is a file hole, so each occupies kilobytes on disk) and are deleted after the refusal test runs, so disk use stays small.

Milestone gate (from `roadmap.md`): a spot-check is bit-exact, and the `layer.0.wq` projection matches the Oracle within a written tolerance.

Facts that shape the requirements (from `docs/weight-format.md`, `tools/weight_format.py`, `tools/constants.py`, and the M1/M2 artifacts):

- The file has three parts: a 512-byte Weight_Header at offset 0, a Tensor_Directory of 146 entries of 128 bytes each at offset 512, and float32 tensor data from offset 19,200 to the end, each tensor aligned to a multiple of 64 bytes. All numbers are little-endian, the native order of x86-64.
- The Python Weight_Reader (`tools.weight_format.open_weights`) runs 15 named checks in a fixed order: `magic`, `format_version`, `header_size`, `dtype`, `tensor_count`, `directory_layout`, `file_size`, `header_checksum`, `architecture`, `canonical_order`, `alignment`, `byte_length`, `overlap`, `bounds`, `payload_checksum`. The Weight_Loader performs checks 1 through 14 and deliberately skips `payload_checksum`, because hashing the 4.9 GB payload in COBOL would take over an hour.
- The Header_Checksum (offset 64) is an Adler-style checksum over the 19,200 header-plus-directory bytes with its own 8 bytes and the 32 Payload_Checksum bytes read as zero, using a 31-bit prime modulus and only additions, comparisons and subtractions. `docs/weight-format.md` gives worked examples.
- Reaching OpenBLAS is only through `cobol/blas.cob` and reaching glibc is only through `cobol/platform.cob`; the FFI audit enforces this. The Weight_Loader maps the file through `PF-MAP-FILE`/`PF-UNMAP-FILE` and runs the query projection through `BL-GEMV`; it calls no library symbol directly.
- A COBOL data item cannot describe 4.9 GB, so the loader maps the file and lays record descriptions over the mapped bytes with `SET ADDRESS OF`, advancing a pointer with `SET ptr UP BY n`.
- The 2-D tensors are `nn.Linear` weights stored [out_features, in_features]; a row-major projection `y = W x` for a `W` of shape [dim0, dim1] is `sgemv_('T', dim1, dim0, 1, W, dim1, x, 1, 0, y, 1)`, which is exactly what the M2 `BL-GEMV` wrapper performs.
- Architecture constants are fixed by `tools/constants.py` and mirrored in the Weight_Header; the `architecture` check compares each, with the f64 fields compared bit for bit.

Out of scope for M3: the tokenizer (M4); the COBOL implementation of the transformer layer and the stacking of all 16 layers (M5), for which the Oracle is the reference built now; the generation loop and sampler (M6); and performance work (M7). M3 proves one matrix product and the loader's validation; the full COBOL forward pass is a later milestone.

## Glossary

- **Build_System**: the top-level `Makefile`, the entry point for every step, already carrying the M1 and M2 targets.
- **Weight_File**: `models/cobotron/weights.bin`, the converted float32 checkpoint whose byte layout is `docs/weight-format.md`.
- **Platform_Wrapper**: the M2 COBOL program `cobol/platform.cob` (program-id `PLATFORM`), the only program allowed to call glibc, exposing `PF-MAP-FILE` and `PF-UNMAP-FILE` among others.
- **BLAS_Wrapper**: the M2 COBOL program `cobol/blas.cob` (program-id `BLAS`), the only program allowed to call OpenBLAS, exposing `BL-GEMV`.
- **Weight_Loader**: the new COBOL program `cobol/weight-loader.cob` (program-id `WEIGHT-LOADER`, data names prefixed `WL-`) that maps the Weight_File through the Platform_Wrapper, validates it, and hands out one pointer per tensor. It calls no library symbol directly.
- **Load_Operation**: the Weight_Loader operation that maps and fully validates a Weight_File given its path, leaving the file mapped and its tensor pointers available on success.
- **Tensor_Pointer_Operation**: the Weight_Loader operation that, given a tensor name, returns a `USAGE POINTER` to that tensor's first byte within the mapping and the tensor's dimensions.
- **Validation_Check**: one of the 14 named checks the Load_Operation performs, named as in the Weight_Reader's `CHECK_ORDER` list: `magic`, `format_version`, `header_size`, `dtype`, `tensor_count`, `directory_layout`, `file_size`, `header_checksum`, `architecture`, `canonical_order`, `alignment`, `byte_length`, `overlap`, `bounds`.
- **Architecture_Constants**: the fixed model constants defined in `tools/constants.py` and stored in the Weight_Header (hidden size, layer count, head counts, head dim, intermediate size, vocab size, RoPE and RMSNorm parameters, special-token ids, tied-embeddings flag, and the activation/RoPE type codes).
- **Header_Checksum**: the Adler-style checksum stored at header offset 64, computed over the 19,200 header-and-directory bytes with the checksum fields read as zero, as defined in `docs/weight-format.md`.
- **Result_Code**: the value a COBOL operation leaves in RETURN-CODE: 0 on success, a non-zero value on failure; the Weight_Loader uses -1 for a failed Load_Operation or an unknown tensor name.
- **Oracle**: the Python program `tools/oracle.py` that reads the Weight_File with the Weight_Reader and computes, in numpy float32, one Transformer_Layer and the final logits, with an intermediate-dump mode and a verification mode.
- **Weight_Reader**: the existing Python reader `tools.weight_format.open_weights`, which maps and fully validates the Weight_File and returns read-only float32 views.
- **Transformer_Layer**: one Llama decoder layer as defined by `docs/weight-format.md`: RMSNorm with `attn_norm`, the `wq`/`wk`/`wv` projections, RoPE with the `rotate_half` convention and Llama 3 scaling, scaled-dot-product attention with grouped key/value heads, the `wo` projection, a residual add, RMSNorm with `ffn_norm`, the SwiGLU block `w2(silu(w1 x) * w3 x)`, and a second residual add.
- **Forward_Pass**: the Oracle's composition of the Transformer_Layer over all 16 layers followed by the final `norm` RMSNorm and the tied-embedding logits projection, producing per-position logits over the 128256-token vocabulary.
- **Intermediate_Dump**: the set of `.npy` files the Oracle writes in dump mode, one per Stage in the Stage_Names list, holding the float32 value of each layer-0 intermediate of the Forward_Pass plus the whole-model `final_norm` and `logits`. These files are the M5 reference.
- **Stage_Names**: the fixed, ordered list of stage identifiers the Oracle emits and dumps, and the exact names M5 will compare COBOL output against. Layer-0 stages, in compute order: `embeddings` (input hidden states for the prompt), `attn_norm` (RMSNorm before attention), `wq`, `wk`, `wv` (the three projections), `q_rope`, `k_rope` (query and key after RoPE), `attn_scores` (scaled QKᵀ with the causal mask, before softmax), `attn_probs` (softmax probabilities), `attn_context` (probs·V with heads concatenated, before the output projection), `wo` (attention output projection), `attn_residual` (`embeddings` + `wo`), `ffn_norm` (RMSNorm before the SwiGLU block), `w1` (gate projection), `w3` (up projection), `swiglu` (`silu(w1) * w3`), `w2` (down projection), and `ffn_residual` (`attn_residual` + `w2`, the layer-0 output hidden states). Whole-model final stages, computed after all 16 layers: `final_norm` (RMSNorm after the last layer) and `logits` (the tied-embedding projection, width 128256). This is 18 layer-0 stages plus 2 final stages, 20 in total.
- **Reference_Transformer**: Hugging Face `transformers` running Llama 3.2 1B Instruct in float32 with the eager attention implementation, the reference the Oracle's verification mode checks itself against.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`, holding the chat-formatted prompt, its 42 `prompt_ids`, the greedy `answer_ids`, and the tool versions used to produce them.
- **Comparison_Tool**: the Python program `tools/compare_dump.py` that compares a raw little-endian float32 dump file against a `.npy` reference under a caller-supplied relative tolerance and absolute tolerance.
- **Raw_Float32_Dump**: a file of contiguous little-endian float32 values with no header, the format COBOL writes for the Comparison_Tool to read.
- **Broken_File_Generator**: the Python program `tools/break_weights.py` that writes a set of sparse Weight_File copies under `build/`, each differing from a valid file by exactly one defect targeting one Validation_Check. The copies are sparse: only the 19,200 header-and-directory bytes (and any bytes a defect must move) are real; the multi-gigabyte tensor payload is a file hole, so each copy occupies kilobytes on disk, not 4.9 GB. The copies are deleted after the refusal test runs.
- **Weight_Loader_Test**: the COBOL test driver `tests/cobol/test-weight-loader.cob`, built to `build/test-weight-loader`, that exercises the Weight_Loader including the spot-check and the broken-file refusals. On success it prints `WEIGHT-LOADER TESTS: all passed` and exits with status 0.
- **Query_Projection_Test**: the test that computes the layer-0 query projection in COBOL through `BL-GEMV` and compares it to the Oracle within the written tolerance. On success it prints `QUERY-PROJECTION TESTS: all passed` and exits with status 0.
- **Comparison_Tolerance**: the pass condition used for every float comparison against a numpy float32 reference in M3: numpy `allclose(actual, expected, rtol=1e-4, atol=k * 1e-6)`, where `k` is the accumulation length of the computation that produced each element (2048 for the query projection), so that near-zero elements are compared by absolute tolerance rather than by relative error.

## Requirements

### Requirement 1: Map the Weight_File through the Platform_Wrapper

**User Story:** As the model runtime, I want the Weight_Loader to map the weight file through the existing platform wrapper, so that a 4.9 GB file is available through a pointer without being copied into COBOL storage and without the loader touching glibc directly.

#### Acceptance Criteria

1. WHEN the Load_Operation is called with the path of a valid Weight_File, THE Weight_Loader SHALL obtain the mapping by calling the `PF-MAP-FILE` entry of the Platform_Wrapper, passing the file's full byte length (up to at least 8 GiB, so files larger than 4 GiB map in full), and SHALL NOT call any operating-system or library symbol directly.
2. WHEN the Load_Operation maps the Weight_File, THE Weight_Loader SHALL read the header, the directory, and every tensor through the returned pointer using `SET ADDRESS OF` a LINKAGE SECTION item, and SHALL NOT copy any tensor's data into WORKING-STORAGE.
3. IF the `PF-MAP-FILE` call reports failure for the given path, THEN THE Weight_Loader SHALL set the Result_Code to -1, perform no Validation_Check, make no tensor pointer available, and leave WORKING-STORAGE unchanged from its pre-call state.
4. WHEN a caller invokes the Unmap step of the Weight_Loader after a successful Load_Operation, THE Weight_Loader SHALL release the mapping by calling the `PF-UNMAP-FILE` entry of the Platform_Wrapper with the exact pointer and byte length recorded by the matching Load_Operation.
5. IF the Unmap step is invoked when no matching successful Load_Operation is currently mapped, THEN THE Weight_Loader SHALL set the Result_Code to -1 and SHALL NOT call `PF-UNMAP-FILE`.

### Requirement 2: Validate the header fields

**User Story:** As the model runtime, I want the loader to validate the header before trusting any tensor, so that a truncated or mislabeled file is refused rather than read as garbage.

#### Acceptance Criteria

1. WHEN the Load_Operation reads the header, THE Weight_Loader SHALL run the Validation_Checks `magic`, `format_version`, `header_size`, `dtype`, `tensor_count`, `directory_layout`, and `file_size` in that order, each assuming every earlier check passed, and SHALL stop at the first check that fails, running no later check.
2. IF the file is shorter than 8 bytes, OR the first 8 bytes of the file are not the ASCII bytes `COBOTWGT`, THEN THE Weight_Loader SHALL fail the `magic` check, set the Result_Code to -1, and name `magic` as the failing check.
3. IF the `format_version` field is not 1, THEN THE Weight_Loader SHALL fail the `format_version` check, set the Result_Code to -1, and name `format_version` as the failing check.
4. IF the file is shorter than 512 bytes, OR the `header_size` field is not 512, THEN THE Weight_Loader SHALL fail the `header_size` check, set the Result_Code to -1, and name `header_size` as the failing check.
5. IF the `dtype_code` field is not 1, THEN THE Weight_Loader SHALL fail the `dtype` check, set the Result_Code to -1, and name `dtype` as the failing check.
6. IF the `tensor_count` field is not 146, THEN THE Weight_Loader SHALL fail the `tensor_count` check, set the Result_Code to -1, and name `tensor_count` as the failing check.
7. IF the `dir_offset` field is not equal to the `header_size` field, OR the `dir_entry_size` field is not 128, OR the `data_offset` field is not a multiple of 64, OR the `data_offset` field is below the end of the directory (`header_size` + `tensor_count` × `dir_entry_size`), THEN THE Weight_Loader SHALL fail the `directory_layout` check, set the Result_Code to -1, and name `directory_layout` as the failing check.
8. IF the `file_size` field is not equal to the mapped length of the file, OR the mapped length is below the end of the directory (`header_size` + `tensor_count` × `dir_entry_size`), THEN THE Weight_Loader SHALL fail the `file_size` check, set the Result_Code to -1, and name `file_size` as the failing check.
9. WHEN all seven Validation_Checks pass, THE Weight_Loader SHALL set the Result_Code to 0, report no failing check, and continue the Load_Operation with the remaining checks.

### Requirement 3: Validate the Header_Checksum

**User Story:** As the model runtime, I want the loader to verify the header checksum at every start, so that a stray-edited or partially written header is caught without reading the whole payload.

#### Acceptance Criteria

1. WHEN the Load_Operation reaches the `header_checksum` check, after the `header_size`, `directory_layout` and `file_size` checks that fix the covered byte range have passed, THE Weight_Loader SHALL compute the Header_Checksum over the 19,200 header-and-directory bytes (file bytes 0 to 19,199) with the 8 Header_Checksum bytes (64 to 71) and the 32 Payload_Checksum bytes (208 to 239) read as zero, using the modulus 2,147,483,647 and only additions, comparisons and subtractions as `docs/weight-format.md` specifies.
2. WHEN the Weight_Loader computes the Header_Checksum for the committed Weight_File, THE Weight_Loader SHALL produce a value bit-identical to the `header_checksum` field stored in that file and to the value `tools.weight_format.header_checksum` computes for the same bytes.
3. WHEN the computed Header_Checksum equals the stored `header_checksum` field, THE Weight_Loader SHALL mark the `header_checksum` check passed and continue the Load_Operation to the next check.
4. IF the computed Header_Checksum is not equal to the stored `header_checksum` field, THEN THE Weight_Loader SHALL fail the `header_checksum` check, set the Result_Code to -1, name `header_checksum` as the failing check together with the stored and the computed values, abort the Load_Operation, and hand out no Tensor_Pointer.
5. THE Weight_Loader SHALL NOT read any byte of the tensor payload (file bytes from `data_offset` to `file_size`) to verify the Payload_Checksum during the Load_Operation.

### Requirement 4: Validate the architecture constants

**User Story:** As the model runtime, I want the loader to confirm every architecture constant in the header, so that a file built for a different model shape is refused before any math runs.

#### Acceptance Criteria

1. WHEN the Load_Operation reaches the `architecture` check, THE Weight_Loader SHALL compare each Architecture_Constant stored in the header against its expected value, comparing the integer fields for exact equality and comparing the f64 fields (`rms_norm_eps`, `rope_theta`, `rope_factor`, `rope_low_freq_factor`, `rope_high_freq_factor`) bit for bit across all 8 bytes of each field.
2. WHEN the `architecture` check compares the header, THE Weight_Loader SHALL evaluate the Architecture_Constant fields in the fixed order in which they appear in the header, so that the "first differing constant" is deterministic and identical across repeated runs on the same file.
3. THE Weight_Loader SHALL hold the expected Architecture_Constant values in a single COBOL copybook whose values equal `tools/constants.py` and the header encoding in `tools/weight_format.py`.
4. IF any Architecture_Constant in the header differs from its expected value, THEN THE Weight_Loader SHALL fail the `architecture` check, set the Result_Code to -1, and report both the `architecture` check name and the name of the first differing constant in header-field order.
5. IF the `architecture` check fails, THEN THE Weight_Loader SHALL stop the Load_Operation before any subsequent check runs and SHALL NOT hand out any tensor pointer, so that no math runs against a mismatched file.

### Requirement 5: Validate the tensor directory

**User Story:** As the model runtime, I want the loader to validate every directory entry against the canonical layout, so that each tensor pointer it hands out is known to address the right bytes.

#### Acceptance Criteria

1. WHEN the Load_Operation reaches the directory checks, THE Weight_Loader SHALL run `canonical_order`, `alignment`, `byte_length`, `overlap`, and `bounds` in that order over the 146 directory entries, evaluating entries within each check in ascending index order from 0 to 145.
2. IF a check finds one or more failing entries, THEN THE Weight_Loader SHALL stop at that check, SHALL NOT run any later check in the order, and SHALL report the lowest index among that check's failing entries as the offending entry index.
3. WHEN all five checks pass over all 146 entries with no failing entry, THE Weight_Loader SHALL set the Result_Code to 0 and allow the Load_Operation to proceed to handing out tensor pointers.
4. IF any entry's name bytes (padding included), `ndim`, or dimensions differ from the Canonical_Order entry for that index, THEN THE Weight_Loader SHALL fail the `canonical_order` check, set the Result_Code to -1, and name `canonical_order` and the offending entry index.
5. IF any entry's `data_offset` is not a multiple of 64, THEN THE Weight_Loader SHALL fail the `alignment` check, set the Result_Code to -1, and name `alignment` and the offending entry index.
6. IF any entry's `byte_length` is not 4 times the product of that entry's used dimensions, THEN THE Weight_Loader SHALL fail the `byte_length` check, set the Result_Code to -1, and name `byte_length` and the offending entry index.
7. IF the entries' `data_offset` values do not strictly increase, OR any entry begins before the previous entry's end, OR the first entry begins before the header `data_offset`, THEN THE Weight_Loader SHALL fail the `overlap` check, set the Result_Code to -1, and name `overlap` and the offending entry index.
8. IF any entry ends past the `file_size`, OR the last entry's end is not equal to the `file_size`, THEN THE Weight_Loader SHALL fail the `bounds` check, set the Result_Code to -1, and name `bounds` and the offending entry index.

### Requirement 6: Hand out tensor pointers

**User Story:** As the layer code in later milestones, I want the loader to give me a pointer and dimensions for any named tensor after validation, so that I can read weights straight from the mapping without copying.

#### Acceptance Criteria

1. WHEN the Tensor_Pointer_Operation is called with a tensor name that matches, byte-for-byte and case-sensitively, an entry present in the Canonical_Order after a successful Load_Operation, THE Weight_Loader SHALL set the caller's `USAGE POINTER` to the first byte of that tensor within the mapping, equal to the mapping start plus that tensor's `data_offset`, set the caller's dimension items to that tensor's dimensions, and set the Result_Code to 0.
2. WHILE the mapping from a successful Load_Operation remains active, THE Weight_Loader SHALL keep every pointer returned by a Result_Code 0 Tensor_Pointer_Operation valid for direct reads of that tensor's bytes without copying.
3. WHEN the Tensor_Pointer_Operation returns a pointer for a 2-D tensor of shape [dim0, dim1], THE Weight_Loader SHALL report dim0 as the row count and dim1 as the column count so that the caller can form the `BL-GEMV` arguments for `y = W x`.
4. WHEN the Tensor_Pointer_Operation returns a pointer for a 1-D tensor of shape [dim0], THE Weight_Loader SHALL report dim0 as the element count and report the remaining dimension item as 0.
5. IF the Tensor_Pointer_Operation is called with a name that is not present in the Canonical_Order, including an empty name, THEN THE Weight_Loader SHALL set the Result_Code to -1, set the caller's `USAGE POINTER` to NULL, and set the caller's dimension items to 0.
6. IF the Tensor_Pointer_Operation is called before a successful Load_Operation, THEN THE Weight_Loader SHALL set the Result_Code to -1, set the caller's `USAGE POINTER` to NULL, and set the caller's dimension items to 0.

### Requirement 7: Refuse every broken file

**User Story:** As the developer, I want the loader to refuse any file with a structural defect and name the failing check, so that a corrupt weight file can never be mistaken for a valid one and the defect is diagnosable.

#### Acceptance Criteria

1. IF the Load_Operation is called with a file in which exactly one of the ordered Validation_Checks (checks 1 through 14, magic through bounds) has its precondition violated, THEN THE Weight_Loader SHALL set the Result_Code to -1, SHALL return control without making any of the 146 tensor pointers available, and SHALL complete within the same Load_Operation call.
2. WHEN the Load_Operation sets the Result_Code to -1, THE Weight_Loader SHALL make available, in a caller-readable diagnostic field, the name of the first Validation_Check that failed, where "first" is the earliest position in the fixed check order magic, format_version, header_size, dtype, tensor_count, directory_layout, file_size, header_checksum, architecture, canonical_order, alignment, byte_length, overlap, bounds.
3. IF the Load_Operation is called with a file whose mapped length is fewer than 19,200 bytes (the combined 512-byte header and 18,688-byte directory), THEN THE Weight_Loader SHALL set the Result_Code to -1, SHALL name the first Validation_Check whose required bytes fall beyond the mapped length, and SHALL NOT read any byte at or beyond the mapped length.
4. IF two or more Validation_Checks are violated in the same file, THEN THE Weight_Loader SHALL stop at the first failing check in the fixed check order, SHALL set the Result_Code to -1, and SHALL NOT evaluate any later check.
5. WHILE a Load_Operation has set the Result_Code to -1, THE Weight_Loader SHALL cause any subsequent Tensor_Pointer_Operation requesting a pointer from that call to return a null pointer and a non-success status, leaving no tensor pointer from that failed call available.

### Requirement 8: Broken_File_Generator

**User Story:** As the developer, I want a generator that produces weight files each with exactly one defect, so that the loader's refusal of every Validation_Check can be tested without hand-editing binaries.

#### Acceptance Criteria

1. WHEN the Broken_File_Generator runs, THE Broken_File_Generator SHALL write exactly one defect file for each of the 14 Validation_Checks (`magic`, `format_version`, `header_size`, `dtype`, `tensor_count`, `directory_layout`, `file_size`, `header_checksum`, `architecture`, `canonical_order`, `alignment`, `byte_length`, `overlap`, `bounds`), plus exactly one additional `truncated` file truncated below the 19,200-byte directory end, producing 15 output files in total.
2. WHEN the Broken_File_Generator writes the defect file for a given Validation_Check, THE file SHALL differ from a valid Weight_File by exactly one defect that violates that check's precondition while leaving every earlier check in the fixed order satisfiable.
3. WHEN the Broken_File_Generator writes a defect file targeting Validation_Check N (or the `truncated` case), THE Broken_File_Generator SHALL produce a file that the Weight_Reader rejects by naming that same check N (for `truncated`, the first check whose required bytes fall beyond the file length), so that the intended defect is confirmed before the COBOL loader is tested against it.
4. WHERE a defect would otherwise make the Weight_Reader fail a check earlier than the one intended, THE Broken_File_Generator SHALL repair the dependent fields (for example recomputing the Header_Checksum) so that the file reaches and fails exactly the intended check.
5. THE Broken_File_Generator SHALL write each output file as a sparse file under `build/` in which only the 19,200 header-and-directory bytes (and any byte a defect must set) are real and the tensor payload is a file hole, so that the 15 files together occupy kilobytes of disk rather than tens of gigabytes, and SHALL NOT modify or overwrite the committed Weight_File under `models/`.
6. WHEN the Broken_File_Generator is run two consecutive times from the same valid Weight_File input, THE Broken_File_Generator SHALL produce byte-identical output files across both runs.
7. IF the valid Weight_File input required to derive the defect files is absent, unreadable, or itself fails any Validation_Check, THEN THE Broken_File_Generator SHALL write no output files, leave any existing `build/` output files unchanged, and terminate with a non-zero exit status and an error message identifying the unmet input precondition.
8. WHEN the broken-file refusal test finishes exercising the Weight_Loader against the 15 files, THE refusal test SHALL delete the generated defect files from `build/`, so that no copy of the weight file is left on disk.

### Requirement 9: Spot-check bit-exact reading

**User Story:** As the developer, I want a test that reads a few hundred weight values through the COBOL loader and compares them to Python's reading of the same file, so that the gate proves the loader addresses the right bytes exactly.

#### Acceptance Criteria

1. WHEN the Weight_Loader_Test runs the spot-check, THE Weight_Loader_Test SHALL load the committed Weight_File, obtain tensor pointers for a fixed set of at least three named tensors that includes at least one 2-D tensor and at least one 1-D tensor, read at least two hundred float32 values from predetermined positions within those tensors through the loader's pointers, and write them in read order as a Raw_Float32_Dump.
2. WHEN the spot-check's Raw_Float32_Dump is compared with the same values read by the Weight_Reader from the same Weight_File at the same positions and in the same order, THE Weight_Loader_Test SHALL compare them as raw 32-bit values byte-for-byte with zero tolerance applied.
3. WHEN every spot-checked value read through the loader is byte-for-byte identical to the Weight_Reader's value at the same position, THE Weight_Loader_Test SHALL emit its pass line and exit with status code 0.
4. IF any spot-checked value read through the loader differs in any bit from the Weight_Reader's value at the same position, THEN THE Weight_Loader_Test SHALL report the position, the loader value, and the reference value, SHALL NOT emit its pass line, and SHALL exit with a non-zero status code.
5. IF the loader fails to load the committed Weight_File or to return a pointer for any of the fixed set of tensors, THEN THE Weight_Loader_Test SHALL report an error indicating the failing tensor or load step, SHALL NOT emit its pass line, and SHALL exit with a non-zero status code.
6. THE spot-check SHALL include at least one value from the first row and at least one value from the last row of a 2-D tensor and at least one value from a 1-D tensor, so that offset arithmetic across tensor boundaries is exercised.

### Requirement 10: Layer-0 query projection numeric test

**User Story:** As the developer, I want the first real matrix product checked against the numpy reference, so that the gate proves the COBOL projection path agrees with the Oracle within a stated tolerance.

#### Acceptance Criteria

1. WHEN the Query_Projection_Test runs, THE Query_Projection_Test SHALL load the committed Weight_File, obtain the pointer and dimensions for `tok_embeddings` and for `layer.0.wq`, take as its input vector the 2048-element float32 embedding row of the first `prompt_ids` token of the Acceptance_Fixture read through the loader's `tok_embeddings` pointer, compute the query projection `q = WQ x` by calling the `BL-GEMV` entry of the BLAS_Wrapper, and write the resulting 2048-element vector as a Raw_Float32_Dump.
2. WHEN the Oracle computes the same query projection using the same `layer.0.wq` weights from the Weight_Reader and the same token embedding row as input, THE Query_Projection_Test SHALL compare the COBOL result against the Oracle result over all 2048 output elements and pass only when they satisfy the Comparison_Tolerance with `k` equal to 2048.
3. THE Query_Projection_Test SHALL apply the Comparison_Tolerance exactly as the Glossary defines it — numpy `allclose(actual, expected, rtol=1e-4, atol=2048 * 1e-6)` — as the single pass condition, SHALL state this tolerance in the test source and the design, and SHALL NOT widen `rtol` or `atol` to make the comparison pass.
4. IF the COBOL query projection and the Oracle query projection do not satisfy the Comparison_Tolerance, THEN THE Query_Projection_Test SHALL report the largest absolute difference, the largest relative difference, and the index at which the largest absolute difference occurs, and SHALL terminate with a non-zero exit code.
5. IF the committed Weight_File cannot be loaded or the `tok_embeddings` or `layer.0.wq` pointer and dimensions cannot be obtained, THEN THE Query_Projection_Test SHALL report an error indicating the load or lookup failure and SHALL terminate with a non-zero exit code before attempting the projection.

### Requirement 11: Oracle transformer layer and logits

**User Story:** As the developer building the COBOL forward pass in M5, I want a numpy oracle that computes one transformer layer and the final logits from the same weights, so that every COBOL stage has a reference value to match.

#### Acceptance Criteria

1. WHEN the Oracle runs, THE Oracle SHALL read the Weight_File with the Weight_Reader and compute the Transformer_Layer and the Forward_Pass entirely in numpy float32, using no inference library at compute time, such that two runs with identical Weight_File contents and identical input `prompt_ids` produce bit-identical float32 outputs for every value the Oracle emits.
2. THE Oracle SHALL implement the Transformer_Layer exactly as `docs/weight-format.md` specifies: RMSNorm with eps 1e-5, the `wq`/`wk`/`wv` projections, RoPE with the `rotate_half` convention and Llama 3 scaling (theta 500000, factor 32.0, low-freq factor 1.0, high-freq factor 4.0, original max position 8192), scaled-dot-product attention over 32 query heads and 8 grouped key/value heads of head dim 64, the `wo` projection, a residual add, RMSNorm with `ffn_norm`, the SwiGLU block `w2(silu(w1 x) * w3 x)`, and a second residual add.
3. WHEN the Forward_Pass finishes for an input of 1 to 2048 positions, THE Oracle SHALL apply the final `norm` RMSNorm and project with the tied `tok_embeddings` to produce logits of width 128256 for each input position.
4. THE Oracle SHALL compute the Forward_Pass for the 42 `prompt_ids` of the Acceptance_Fixture when asked to run the acceptance prompt.
5. WHEN the Oracle computes the Transformer_Layer and the Forward_Pass, THE Oracle SHALL emit the float32 tensor of every Stage in the Stage_Names list, so that each COBOL stage in M5 has a distinct reference value under a name that matches the Stage_Names list exactly.
6. IF the Weight_Reader rejects the Weight_File as invalid, THEN THE Oracle SHALL stop before computing any stage, perform no Forward_Pass, and report an error indicating the Weight_File was rejected together with the rejection reason provided by the Weight_Reader.

### Requirement 12: Oracle intermediate dumps for layer 0

**User Story:** As the developer matching COBOL to the oracle in M5, I want the oracle to dump every intermediate of layer 0 as .npy files, so that each COBOL stage can be compared against a saved reference tensor.

#### Acceptance Criteria

1. WHEN the Oracle runs in dump mode for the acceptance prompt, THE Oracle SHALL write exactly one `.npy` file for each Stage in the Stage_Names list (the 18 layer-0 stages plus `final_norm` and `logits`), 20 files in total and no fewer.
2. WHEN the Oracle writes an Intermediate_Dump, THE Oracle SHALL write the file as a `.npy` file whose array dtype is float32 and whose data is stored in C-contiguous (row-major) order, in a dump directory located under `build/`, and SHALL NOT create, modify, or delete any file under `models/` or under the committed fixtures directory.
3. WHEN the Oracle writes an Intermediate_Dump, THE Oracle SHALL name each file after its Stage identifier in the Stage_Names list, so that each file name maps to exactly one Stage and no two dump files share a name.
4. WHEN the Oracle is run twice on the same inputs with the same weights, THE Oracle SHALL write byte-identical Intermediate_Dump files on both runs, including identical file names, byte counts, and file contents.
5. IF the Oracle cannot create the dump directory under `build/` or cannot write any Intermediate_Dump file, THEN THE Oracle SHALL stop the dump operation, report an error indicating which file or directory could not be written, and SHALL NOT leave any partially written `.npy` file in the dump directory.

### Requirement 13: Oracle verification against Hugging Face

**User Story:** As the developer, I want the oracle to check itself against Hugging Face transformers in float32, so that the reference the whole project is judged against is itself proven correct.

#### Acceptance Criteria

1. WHEN the Oracle runs in verification mode, THE Oracle SHALL compute the Forward_Pass logits for the Acceptance_Fixture prompt and obtain the Reference_Transformer's float32 logits for the same prompt using the eager attention implementation, where both logit sets cover every input position of the prompt.
2. WHEN the Oracle compares its logits with the Reference_Transformer's logits, THE Oracle SHALL pass only when the maximum absolute element-wise difference across all logits at all input positions does not exceed the float32 tolerance stated in the design, and on a mismatch SHALL report the largest absolute difference together with its input position and vocabulary index.
3. WHEN the Oracle compares argmax tokens, THE Oracle SHALL confirm that its argmax equals the Reference_Transformer's argmax at every input position, and on a mismatch SHALL report each position whose argmax differs.
4. WHEN the Oracle performs greedy decoding from the Acceptance_Fixture prompt, THE Oracle SHALL produce token ids equal to the `answer_ids` of the Acceptance_Fixture in the same order, and SHALL stop decoding at the fixture's stop id.
5. IF the Oracle's logits, argmax, or greedy ids disagree with the Reference_Transformer or the Acceptance_Fixture, THEN THE Oracle SHALL report the disagreement and exit with a non-zero status, and SHALL NOT alter the Acceptance_Fixture or widen the tolerance to pass.
6. IF the Reference_Transformer's logits or the Acceptance_Fixture cannot be obtained or loaded, THEN THE Oracle SHALL report an error indicating which input was unavailable and exit with a non-zero status, and SHALL NOT report a passing verification.

### Requirement 14: Comparison_Tool

**User Story:** As the developer, I want a tool that compares a COBOL float32 dump against a numpy reference with configurable tolerances, so that any COBOL stage can be checked against an oracle dump from the command line.

#### Acceptance Criteria

1. WHEN the Comparison_Tool is given the path of a Raw_Float32_Dump, the path of a `.npy` reference, a relative tolerance, and an absolute tolerance, THE Comparison_Tool SHALL read the dump as contiguous little-endian float32 values and the reference as a numpy array.
2. IF the number of float32 values in the dump does not equal the number of elements in the reference, THEN THE Comparison_Tool SHALL report the two counts and exit with a non-zero status without comparing values.
3. WHEN the counts match, THE Comparison_Tool SHALL compare the values under numpy `allclose` with the supplied relative and absolute tolerances and exit with status 0 if and only if every value is within tolerance.
4. IF any value is outside tolerance, THEN THE Comparison_Tool SHALL report the largest absolute difference, the largest relative difference, and the index at which the largest absolute difference occurs, and exit with a non-zero status.
5. WHERE the caller does not supply a relative tolerance, THE Comparison_Tool SHALL apply a default relative tolerance of 1e-05, and WHERE the caller does not supply an absolute tolerance, THE Comparison_Tool SHALL apply a default absolute tolerance of 1e-08.
6. IF the dump path or the reference path cannot be opened or read, or the reference file is not a valid `.npy` array, THEN THE Comparison_Tool SHALL report which path failed and the reason, and exit with a non-zero status without comparing values.
7. IF a supplied relative tolerance or absolute tolerance is negative or is not a parseable non-negative real number, THEN THE Comparison_Tool SHALL report the offending value and exit with a non-zero status without comparing values.

### Requirement 15: Building and running the M3 tests

**User Story:** As the developer, I want make targets that build and run the M3 loader and oracle tests with the project's flags, so that the milestone gate is a small set of commands and nothing recompiles when its inputs are unchanged.

#### Acceptance Criteria

1. WHEN the Build_System builds the Weight_Loader_Test or the Query_Projection_Test, THE Build_System SHALL compile the Weight_Loader, the Platform_Wrapper, the BLAS_Wrapper, and the test driver with `cobc -x -free -fstatic-call` and `-lopenblas`, with no C source file among the compiler inputs.
2. WHEN a source file among the Weight_Loader, the wrappers, and a test driver is unchanged since the last build, THE Build_System SHALL recompile only the source files whose contents or timestamps changed since the last build and SHALL NOT relink that test's binary.
3. WHEN the M3 test target is invoked a second time with no source file changed since the previous successful build, THE Build_System SHALL perform zero compile and zero link steps and SHALL report that the targets are up to date.
4. IF compiling or linking the Weight_Loader or a test driver fails, THEN THE Build_System SHALL print the cobc diagnostics to the error stream, SHALL NOT run the affected binary, SHALL leave no stale or partial binary a later run could execute, and SHALL exit with a non-zero status.
5. WHEN the M3 test target runs, THE Build_System SHALL run the Weight_Loader_Test, the Query_Projection_Test, the Oracle's verification mode, and the broken-file refusal test, and SHALL exit with status 0 if and only if every one of these exited with status 0, exiting non-zero otherwise.
6. WHEN the Weight_Loader_Test passes, THE Weight_Loader_Test driver SHALL print `WEIGHT-LOADER TESTS: all passed` as its final line and exit with status 0.
7. WHEN the Query_Projection_Test passes, THE Query_Projection_Test driver SHALL print `QUERY-PROJECTION TESTS: all passed` as its final line and exit with status 0.
8. WHEN the full milestone gate runs, THE Build_System SHALL run the M1, M2, and M3 suites, preserving the earlier milestones' suites in the final gate, and SHALL exit with status 0 if and only if all three suites exited with status 0.
9. WHILE running a per-task test that loads the model, THE Build_System SHALL use the smallest model input that exercises the behavior under test, bounded to at most one token and one transformer layer, and SHALL complete that test within 60 seconds.
10. THE Build_System SHALL reserve full Forward_Pass runs and full Oracle verification runs for the M3 checkpoint target and the final gate, and SHALL NOT invoke them from a per-task test target.
