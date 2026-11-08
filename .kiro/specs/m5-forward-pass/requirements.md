# Requirements Document

## Introduction

M5 of the COBOTRON roadmap. M5 builds the Llama 3.2 1B Instruct forward pass in pure COBOL, one operator at a time, so that each operator is proven against the M3 Oracle before the next one is written. By the end of M5 the full 16-layer forward pass runs in COBOL over the 42-token acceptance prompt and its final-position logits pick the same first token the reference picks.

The milestone is a small set of COBOL operator programs, a program that composes them into a forward pass for one token at a time, a test-only program that dumps intermediate tensors, a test driver per operator, and a checkpoint gate that compares every layer-0 stage against the Oracle and checks the final argmax:

1. An **RMSNorm_Operator** that normalizes a hidden-state vector by its root-mean-square, accumulating the sum of squares in double precision and producing a float32 result that matches the Oracle's `attn_norm`, `ffn_norm`, and `final_norm` stages.
2. A **RoPE_Init** program that precomputes the rotary cosine and sine tables for all 2048 positions once, applying the Llama 3 frequency scaling recorded in the weight-file header, plus any other tables the forward pass needs.
3. A **RoPE_Operator** that rotates query and key heads with the rotate-half pairing (element i paired with element i+32 inside each 64-wide head) using those tables.
4. A **KV_Cache** held as shared COBOL storage, sized for 16 layers × 2048 positions × 512 key/value elements, that accumulates each position's keys and values so attention is causal by construction.
5. An **Attention_Operator** with grouped-query attention (32 query heads over 8 key/value heads, 4 query heads per key/value head), a numerically stable softmax, and attention limited to the positions already present in the cache.
6. An **FFN_Operator** that applies the SwiGLU feed-forward activation, SiLU(gate) × up, before the down projection.
7. A **Forward_Pass** program that composes all operators for a single token at a single position, computing the seven weight-matrix projections (q, k, v, o, gate, up, down) and the tied-embedding logits through the M2 BLAS_Wrapper, with every other operation done in COBOL.
8. A **Stage_Dumper** built only for tests that writes the COBOL-computed intermediate tensors so they can be compared against the Oracle's dumps.
9. A test driver per operator and an **M5_Gate** that runs the Oracle and the COBOL forward pass over the 42 acceptance-prompt ids, compares every layer-0 stage, and asserts that the argmax of the final logits equals the first greedy answer id.

Milestone gate (from `roadmap.md`): every stage of layer 0 matches the Oracle, and the argmax of the final logits is the fixture's first token.

Facts that shape the requirements (from the M3 Oracle `tools/oracle.py`, `docs/weight-format.md`, `tools/constants.py`, the M2 wrappers, and the M1 fixtures):

- The architecture is fixed: hidden size 2048, 16 layers, 32 query heads, 8 key/value heads, head dim 64, intermediate size 8192, vocabulary 128256, RMSNorm epsilon 1e-5, tied input/output embeddings. RoPE uses `rope_type` `llama3` with theta 500000, factor 32.0, low-frequency factor 1.0, high-frequency factor 4.0, and original max position 8192. The activation is SiLU. These values live in `tools/constants.py`, are stored in and validated against the weight-file header, and are mirrored in `cobol/copy/architecture.cpy`.
- The Oracle is the reference. It computes one Llama decoder layer and the whole forward pass in numpy float32 with a fixed operation order and no RNG, and it dumps 20 tensors as `.npy` files: 18 layer-0 stages in computation order (`embeddings`, `attn_norm`, `wq`, `wk`, `wv`, `q_rope`, `k_rope`, `attn_scores`, `attn_probs`, `attn_context`, `wo`, `attn_residual`, `ffn_norm`, `w1`, `w3`, `swiglu`, `w2`, `ffn_residual`) plus the whole-model `final_norm` and `logits`. M5 compares COBOL output against these exact names.
- RMSNorm is `h / sqrt(mean(h²) + eps) × weight` in float32. RoPE uses the rotate-half convention (element j paired with j+32 inside each 64-wide head), not adjacent pairs. Attention is `q·kᵀ / sqrt(head_dim)` with a causal mask, a softmax over keys, then `probs·v`, with each key/value head shared by 4 query heads. The feed-forward block is `w2(silu(w1 x) × w3 x)`. The final logits are the tied-embedding projection, `final_norm · tok_embeddingsᵀ`, width 128256.
- The Oracle dumps `attn_scores` and `attn_probs` as full `[32, P, P]` matrices with the masked upper triangle set to −∞/0; the comparison masks those entries out, so only the causal part (key position ≤ query position) is compared. A single-token COBOL forward pass naturally computes only the causal part.
- The 2-D tensors are `nn.Linear` weights stored row-major `[out, in]`; `y = W x` for a weight of shape `[dim0, dim1]` is `BL-GEMV` with rows n = dim0 and cols k = dim1, which the M2 wrapper issues as `sgemv_('T', dim1, dim0, 1, W, dim1, x, 1, 0, y, 1)`.
- Reaching OpenBLAS is only through `cobol/blas.cob` (`BL-GEMV`) and reaching glibc is only through `cobol/platform.cob`; the FFI audit enforces this. Weights are reached as pointers from the M3 Weight_Loader and never copied into COBOL storage.
- The Acceptance_Fixture `tests/fixtures/acceptance.json` pins the 42 `prompt_ids` of the chat-formatted "What is the capital of Poland?" prompt and the greedy `answer_ids`, whose first element is 791 (the token "The"). M4 fixed the prompt ids.

Out of scope for M5: the generation loop, the sampler, and the command line (M6); performance work (M7); streaming output and the terminal UI (M8); and the installer and full-suite clean-clone check (M9). M5 proves that COBOL reproduces the forward pass stage for stage against the Oracle and that the first generated token matches; it does not generate past the first token (that is the M6 loop) and it does not optimize (that is M7).

## Glossary

- **Build_System**: the top-level `Makefile`, the entry point for every step, already carrying the M1, M2, M3 and M4 targets.
- **Weight_File**: `models/cobotron/weights.bin`, the converted float32 checkpoint whose byte layout is `docs/weight-format.md`.
- **Weight_Loader**: the M3 COBOL program `cobol/weight-loader.cob` (program-id `WEIGHT-LOADER`, prefix `WL-`) that maps and validates the Weight_File and hands out one pointer per tensor, plus the header scalar fields. It calls no library symbol directly.
- **BLAS_Wrapper**: the M2 COBOL program `cobol/blas.cob` (program-id `BLAS`, prefix `BL-`), the only program allowed to call OpenBLAS, exposing the `BL-GEMV` matrix-vector product `y = W x`.
- **Platform_Wrapper**: the M2 COBOL program `cobol/platform.cob` (program-id `PLATFORM`, prefix `PF-`), the only program allowed to call glibc, used by the Weight_Loader to map the Weight_File.
- **Oracle**: the M3 Python program `tools/oracle.py` that reads the Weight_File and computes, in numpy float32, one Llama decoder layer and the whole forward pass, with a dump mode (the 20 `.npy` Stage files) and a verification mode against Hugging Face `transformers`. The Oracle is the numeric reference for every M5 comparison.
- **Comparison_Tool**: the M3 Python program `tools/compare_dump.py` that compares a Raw_Float32_Dump written by COBOL against a `.npy` reference under a caller-supplied relative tolerance and absolute tolerance.
- **Stage**: one named intermediate tensor of the forward pass. The **Stage_Names** are the Oracle's fixed, ordered identifiers: the 18 layer-0 stages `embeddings`, `attn_norm`, `wq`, `wk`, `wv`, `q_rope`, `k_rope`, `attn_scores`, `attn_probs`, `attn_context`, `wo`, `attn_residual`, `ffn_norm`, `w1`, `w3`, `swiglu`, `w2`, `ffn_residual`, plus the whole-model `final_norm` and `logits`.
- **RMSNorm_Operator**: the new COBOL program `cobol/rmsnorm.cob` (program-id `RMSNORM`, prefix `RN-`) that normalizes a Hidden_Size vector by its root-mean-square and scales it by a weight vector.
- **RMSNorm_Epsilon**: the RMSNorm stabilizer, 1e-5, as recorded in the weight-file header and `cobol/copy/architecture.cpy`.
- **RoPE_Init**: the new COBOL program `cobol/rope-init.cob` (program-id `ROPE-INIT`, prefix `RP-`) that precomputes the RoPE_Tables (and any other precomputed tables the forward pass needs) once, using the RoPE parameters from the weight-file header.
- **RoPE_Tables**: the precomputed cosine and sine tables for all 2048 positions and all 32 pair indices of a 64-wide head, held in shared COBOL storage.
- **RoPE_Operator**: the new COBOL program `cobol/rope.cob` (program-id `ROPE`, prefix `RP-`) that applies rotary position embedding to a query or key head using the RoPE_Tables with the rotate-half pairing.
- **KV_Cache**: the shared COBOL storage (program `cobol/kv-cache.cob`, program-id `KV-CACHE`, prefix `KV-`) holding keys and values for 16 layers, 2048 positions, and 512 elements per layer per position, accumulated across Forward_Pass calls within one sequence.
- **Attention_Operator**: the new COBOL program `cobol/attention.cob` (program-id `ATTENTION`, prefix `AT-`) that computes grouped-query scaled-dot-product attention for one query position against the KV_Cache, with a numerically stable softmax.
- **Attention_Scale**: the attention score scale, 1 divided by the square root of Head_Dim (1/sqrt(64) = 0.125).
- **FFN_Operator**: the new COBOL program `cobol/ffn.cob` (program-id `FFN`, prefix `FN-`) that computes the SwiGLU activation SiLU(gate) × up over the Intermediate_Size channels.
- **Forward_Pass**: the new COBOL program `cobol/forward.cob` (program-id `FORWARD`, prefix `FW-`) that composes the operators for a single token at a single position: embedding lookup, 16 decoder layers, final norm, and the tied-embedding logits.
- **Stage_Dumper**: the test-only COBOL driver `tests/cobol/forward-dump.cob`, built to `build/forward-dump`, that runs the Forward_Pass over a prompt and writes each COBOL-computed Stage as a Raw_Float32_Dump for the Comparison_Tool. It is never part of the runtime build.
- **Raw_Float32_Dump**: a file of contiguous little-endian float32 values with no header, in the Oracle's element order, the format COBOL writes for the Comparison_Tool to read, each Stage dump stacking all 42 prompt positions as rows except attn_scores and attn_probs, which hold the causal triangle.
- **RMSNorm_Test / RoPE_Test / Attention_Test / FFN_Test**: the per-operator COBOL test drivers, built to `build/test-rmsnorm`, `build/test-rope`, `build/test-attention`, `build/test-ffn`. Each prints `<NAME> TESTS: all passed` and exits 0 on success.
- **M5_Gate**: the checkpoint gate (make target `test-m5` with its supporting script) that runs the Oracle dumps and the COBOL Forward_Pass over the 42 acceptance-prompt ids, compares every layer-0 Stage plus `final_norm` and `logits`, and asserts the final-position argmax equals the fixture's first answer id.
- **Testing_Doc**: `docs/testing.md`, the document that records the per-Stage relative and absolute tolerances and the reason for each.
- **Comparison_Tolerance**: the pass condition for a float comparison against the Oracle, numpy `allclose(actual, expected, rtol, atol)`, with per-Stage `rtol` and `atol` recorded in the Testing_Doc; `atol` is scaled by the accumulation length of each element's computation so that near-zero elements are compared by absolute tolerance rather than relative error.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`, holding the 42 `prompt_ids`, the greedy `answer_ids` (first element 791), and the tool versions.
- **Hidden_Size**: 2048. **Head_Dim**: 64. **Query_Head_Count**: 32. **KV_Head_Count**: 8. **Head_Group_Size**: 4 (query heads per key/value head). **Layer_Count**: 16. **Intermediate_Size**: 8192. **Vocab_Size**: 128256. **Max_Positions**: the fixed context, 2048.
- **Result_Code**: the value a COBOL operation leaves in `RETURN-CODE`: 0 on success, −1 on an invalid argument or a failed operation, matching the M2/M3 wrapper contract.

## Requirements

### Requirement 1: RMSNorm operator

**User Story:** As the forward pass, I want an RMSNorm operator that normalizes a hidden-state vector the way the Oracle does, so that the normalization stages agree numerically.

#### Acceptance Criteria

1. WHEN the RMSNorm_Operator is called with an input vector of Hidden_Size float32 elements and a weight vector of Hidden_Size float32 elements, THE RMSNorm_Operator SHALL accumulate the sum of the squares of all Hidden_Size input elements in double-precision floating point.
2. WHEN the RMSNorm_Operator has the sum of squares, THE RMSNorm_Operator SHALL compute the normalization gain as 1 divided by the square root of the quantity ((sum of squares divided by Hidden_Size) plus RMSNorm_Epsilon), with RMSNorm_Epsilon added inside the square root (gain = 1 / sqrt((sum_of_squares / Hidden_Size) + RMSNorm_Epsilon)).
3. WHEN the RMSNorm_Operator produces the output element at index i, THE RMSNorm_Operator SHALL produce the float32 value of input element i multiplied by the one common gain multiplied by weight element i, rounding to float32 at the step the Oracle rounds.
4. WHEN the RMSNorm_Operator normalizes a vector, THE RMSNorm_Operator SHALL apply one common gain to every element, so that for any two indices i and j, the product of output element i, input element j, and weight element j equals the product of output element j, input element i, and weight element i within the documented Comparison_Tolerance.
5. WHEN the RMSNorm_Operator output is compared against the Oracle's `attn_norm`, `ffn_norm`, and `final_norm` stages for the acceptance prompt, THE RMSNorm_Operator output SHALL match within the documented Comparison_Tolerance for those stages.
6. WHEN the RMSNorm_Operator is called with an input vector of Hidden_Size elements and a weight vector of Hidden_Size elements, THE RMSNorm_Operator SHALL set the Result_Code to 0 and write exactly Hidden_Size output elements.
7. IF the RMSNorm_Operator is called with an input length or a weight length that is not Hidden_Size, THEN THE RMSNorm_Operator SHALL set the Result_Code to −1, write no output elements, and leave the provided output vector unchanged.

### Requirement 2: Precompute the RoPE tables with Llama 3 scaling

**User Story:** As the forward pass, I want the rotary cosine and sine tables precomputed once for all positions using the model's RoPE parameters, so that RoPE is applied without recomputing frequencies on every call.

#### Acceptance Criteria

1. WHEN the RoPE_Init is invoked after a successful Weight_Loader load, THE RoPE_Init SHALL obtain the RoPE theta, factor, low-frequency factor, high-frequency factor, and original max position from the weight-file header through the Weight_Loader before computing any inverse frequencies.
2. WHERE the forward pass needs header scalar fields, THE Weight_Loader SHALL make the header's RoPE theta, factor, low-frequency factor, high-frequency factor, original max position, and RMSNorm_Epsilon available to a caller after a successful load.
3. WHEN the RoPE_Init computes the inverse frequencies, THE RoPE_Init SHALL compute the Head_Dim/2 base inverse frequencies as 1 divided by (theta raised to the power 2i/Head_Dim) for i from 0 to 31, and SHALL apply the Llama 3 frequency scaling, leaving short-wavelength frequencies unscaled, dividing long-wavelength frequencies by the factor, and smoothly interpolating the medium band using the low-frequency factor, the high-frequency factor, and the original max position, exactly as the Oracle computes the inverse frequencies.
4. WHEN the RoPE_Init builds the RoPE_Tables, THE RoPE_Init SHALL compute, for each position p from 0 to 2047 (2048 positions) and each pair index i from 0 to 31 (32 pairs), the cosine and the sine of the product of p and inverse frequency i, and SHALL store them so that, within each 64-wide head, element i and element i+32 both reference the cosine and sine of pair i.
5. WHEN the RoPE_Init finishes successfully, THE RoPE_Init SHALL hold the RoPE_Tables in shared COBOL storage that the RoPE_Operator reads on later calls without recomputation.
6. WHEN the RoPE_Init tables are compared against the Oracle's cosine and sine values for all positions 0 to 2047 and all pair indices 0 to 31, THE RoPE_Init tables SHALL match the Oracle element-wise, for every cosine value and every sine value, within the documented Comparison_Tolerance.
7. IF the RoPE_Init is invoked before a successful Weight_Loader load, THEN THE RoPE_Init SHALL set the Result_Code to −1, build no RoPE_Tables, and produce no partial or inconsistent RoPE_Tables in shared COBOL storage.

### Requirement 3: Apply RoPE with rotate-half pairing

**User Story:** As the forward pass, I want rotary position embedding applied to query and key heads exactly as the Oracle applies it, so that the rotated vectors match.

#### Acceptance Criteria

1. WHEN the RoPE_Operator rotates a head vector of Head_Dim (64) elements at position p, where p is an integer from 0 to 2047 (the fixed 2048-token context), THE RoPE_Operator SHALL pair element i with element i+32 for i from 0 to 31 (the rotate-half convention) and SHALL NOT pair adjacent elements.
2. WHEN the RoPE_Operator rotates pair i of a head at position p, THE RoPE_Operator SHALL compute the new element i as (element i × cosine of pair i at p) minus (element i+32 × sine of pair i at p), and the new element i+32 as (element i+32 × cosine of pair i at p) plus (element i × sine of pair i at p), reading the cosine and sine from the RoPE_Tables.
3. WHEN the RoPE_Operator rotates a coordinate pair, THE RoPE_Operator SHALL preserve the Euclidean norm of that pair, such that the rotated pair's norm equals the input pair's norm within the documented Comparison_Tolerance.
4. WHEN the RoPE_Operator is applied at position 0, THE RoPE_Operator SHALL leave the head vector unchanged within the documented Comparison_Tolerance.
5. WHEN the RoPE_Operator rotates the query and key heads of layer 0, THE RoPE_Operator SHALL produce output in which every element of all 32 rotated query heads matches the Oracle's q_rope stage and every element of all 8 rotated key heads matches the Oracle's k_rope stage, each within the documented Comparison_Tolerance.
6. WHEN the RoPE_Operator is applied in the forward pass, THE RoPE_Operator SHALL rotate each of the 32 query heads and each of the 8 key/value heads independently.
7. IF the RoPE_Operator is requested to rotate a head at a position index outside the range 0 to 2047, THEN THE RoPE_Operator SHALL reject the request, SHALL return an error indication identifying the out-of-range position, and SHALL leave the head vector unchanged.
8. IF the RoPE_Operator is invoked before the RoPE_Tables are initialized, THEN THE RoPE_Operator SHALL reject the request, SHALL return an error indication identifying the missing RoPE_Tables, and SHALL NOT write any rotated output.

### Requirement 4: Key/value cache in shared storage

**User Story:** As the attention operator, I want a shared key/value cache that accumulates each position's keys and values, so that attention over a growing sequence is causal by construction.

#### Acceptance Criteria

1. THE KV_Cache SHALL provide storage for keys and for values across Layer_Count (16) layers, Max_Positions (2048) positions, and KV_Head_Count × Head_Dim (512) elements per layer per position.
2. WHEN the Forward_Pass processes the token at position index p (0 to 2047) in layer index L (0 to 15), THE KV_Cache SHALL store that position's key vector and value vector for layer L at position p and set the Result_Code to 0.
3. WHEN the Attention_Operator computes attention for position index p in layer index L, THE KV_Cache SHALL return the stored key vector and value vector for layer L at every position index from 0 to p inclusive and set the Result_Code to 0.
4. WHEN the Forward_Pass begins a new sequence, THE KV_Cache SHALL reset its stored keys and values so that a subsequent read by the Attention_Operator returns no key or value stored for a previous sequence.
5. THE KV_Cache SHALL persist its stored keys and values across operator calls within one sequence as shared COBOL storage.
6. IF the Forward_Pass requests a store or read where the position index is outside 0 to 2047 or the layer index is outside 0 to 15, THEN THE KV_Cache SHALL set the Result_Code to −1, store or return nothing, and leave previously stored keys and values unchanged.

### Requirement 5: Grouped-query attention with a stable softmax

**User Story:** As the forward pass, I want scaled-dot-product attention with grouped query heads and a numerically stable softmax, so that the attention stages match the Oracle.

#### Acceptance Criteria

1. WHEN the Attention_Operator computes attention for query head Q, where Q is an integer from 1 to 32 and Head_Group_Size is 4, THE Attention_Operator SHALL use the keys and values of the key/value head numbered (integer division of (Q minus 1) by Head_Group_Size) plus 1, yielding an integer from 1 to 8, so that query heads 1 to 4 use key/value head 1, query heads 5 to 8 use key/value head 2, and so on through query heads 29 to 32 using key/value head 8.
2. WHEN the Attention_Operator scores query head Q at position p against a cached key at position k from 0 to p, THE Attention_Operator SHALL compute the dot product of the two Head_Dim vectors, where Head_Dim is 64, and multiply it by the Attention_Scale, where the Attention_Scale is 1 divided by the square root of 64 and equals 0.125.
3. WHEN the Attention_Operator converts the scores for a query position p to probabilities, THE Attention_Operator SHALL subtract the maximum score taken over the cached positions 0 to p from every score before exponentiating.
4. WHEN the Attention_Operator produces the probabilities for a query position, THE Attention_Operator SHALL produce values that are each greater than or equal to 0 and whose sum equals 1 within the documented Comparison_Tolerance.
5. WHEN the Attention_Operator computes the context vector for query head Q at position p, THE Attention_Operator SHALL compute the probability-weighted sum of the cached value vectors over positions 0 to p.
6. WHEN the Attention_Operator computes attention for a query at position p, THE Attention_Operator SHALL attend only to positions 0 to p, because only those positions are present in the KV_Cache.
7. WHEN the Attention_Operator computes probabilities for a set of scores, and a second time for those same scores each increased by one common constant, THE Attention_Operator SHALL produce probabilities equal between the two computations within the documented Comparison_Tolerance.
8. WHEN the Attention_Operator computes probabilities for a query at position p = 0, where the KV_Cache holds a single cached position, THE Attention_Operator SHALL produce a probability of 1 for that single position within the documented Comparison_Tolerance.
9. WHEN the Attention_Operator output for layer 0 is compared against the Oracle's attn_scores, attn_probs, and attn_context stages, THE Attention_Operator output SHALL match within the documented Comparison_Tolerance, comparing only the causal part (key position no greater than query position) of attn_scores and attn_probs.
10. IF the layer-0 Attention_Operator output differs from the Oracle for any of the attn_scores, attn_probs, or attn_context stages by more than the documented Comparison_Tolerance, considering only the causal part of attn_scores and attn_probs, THEN THE Attention_Operator SHALL be treated as failing the comparison and SHALL identify the differing stage.

### Requirement 6: SwiGLU feed-forward activation

**User Story:** As the forward pass, I want the SwiGLU activation computed the way the Oracle computes it, so that the feed-forward stage matches.

#### Acceptance Criteria

1. WHEN the FFN_Operator applies the SiLU activation to a gate value z, THE FFN_Operator SHALL compute z multiplied by (1 divided by (1 plus the exponential of negative z)) in float32.
2. WHEN the FFN_Operator computes the SwiGLU activation over the Intermediate_Size (8192) channels, THE FFN_Operator SHALL produce an Intermediate_Size (8192) activation vector whose element at each channel index i (0 through 8191) equals, in float32, the SiLU of that channel's gate value (from the w1 projection) multiplied by that same channel index i's up value (from the w3 projection).
3. WHEN the FFN_Operator applies the SiLU activation to 0, THE FFN_Operator SHALL produce 0.
4. WHEN the FFN_Operator SwiGLU output for layer 0 is compared, channel by channel, against the Oracle's recorded swiglu stage output for the same layer-0 input, THE FFN_Operator SHALL match the corresponding Oracle value for every one of the 8192 channels within the documented Comparison_Tolerance.
5. THE FFN_Operator SHALL consume an Intermediate_Size (8192) gate vector (from the w1 projection) and an Intermediate_Size (8192) up vector (from the w3 projection), and SHALL produce an Intermediate_Size (8192) activation vector that the down (w2) projection reduces to a Hidden_Size vector.

### Requirement 7: Matrix projections through the BLAS wrapper

**User Story:** As the forward pass, I want every weight-matrix product computed through the single BLAS wrapper, so that OpenBLAS is reached only through `cobol/blas.cob` and no weight is copied into COBOL storage.

#### Acceptance Criteria

1. WHEN the Forward_Pass computes the query (wq), key (wk), value (wv), attention output (wo), gate (w1), up (w3), or down (w2) projection, THE Forward_Pass SHALL compute the product by calling the BL-GEMV entry of the BLAS_Wrapper, passing the weight tensor pointer from the Weight_Loader, and SHALL NOT call OpenBLAS directly.
2. WHEN the Forward_Pass forms the BL-GEMV arguments for a projection whose weight has shape [dim0, dim1], THE Forward_Pass SHALL pass the row count as dim0, the column count as dim1, an input vector x of length dim1, and an output vector y of length dim0, so that the product is y = W x.
3. WHEN the Forward_Pass computes the logits, THE Forward_Pass SHALL project the final-norm hidden state through the tied tok_embeddings weight by calling BL-GEMV, producing an output vector of exactly Vocab_Size (128256) logits, one logit per token id.
4. THE Forward_Pass SHALL obtain every weight as a Weight_Loader tensor pointer and SHALL NOT copy any weight matrix into WORKING-STORAGE.
5. WHEN the Forward_Pass performs any model operation other than the weight-matrix products, including the embedding lookup, RMSNorm, RoPE, the attention softmax and weighted sums, the SiLU activation, and the residual additions, THE Forward_Pass SHALL compute it in COBOL and SHALL NOT delegate it to OpenBLAS, glibc, or any other language.

### Requirement 8: Compose the forward pass for one token at one position

**User Story:** As the runtime, I want a program that runs the whole forward pass for a single token at a single position, so that a sequence can be processed position by position with a growing cache.

#### Acceptance Criteria

1. WHEN the Forward_Pass is called with a token id and a position index p, THE Forward_Pass SHALL read that token's embedding row through the Weight_Loader as the input hidden state for position p.
2. WHEN the Forward_Pass runs, THE Forward_Pass SHALL apply, for each of the 16 layers in order, the RMSNorm before attention, the query, key, and value projections, RoPE on the query and key heads at position p, the store of this position's key and value into the KV_Cache, grouped-query attention over cached positions 0 to p, the attention output projection, the attention residual addition, the RMSNorm before the feed-forward block, the SwiGLU block, and the feed-forward residual addition.
3. WHEN the Forward_Pass finishes the 16 layers, THE Forward_Pass SHALL apply the final RMSNorm with the norm weight and project the result to Vocab_Size logits through the tied embeddings.
4. WHEN the Forward_Pass is called repeatedly with positions 0, 1, 2, and onward for one sequence, THE Forward_Pass SHALL accumulate each position's keys and values in the KV_Cache so that a later position attends to every earlier position.
5. THE Forward_Pass SHALL process exactly one token at one position per call, operate in float32, and accept position indices only within the inclusive range 0 to Max_Positions − 1 (0 to 2047).
6. IF the Forward_Pass is called before a successful Weight_Loader load and a successful RoPE_Init, THEN THE Forward_Pass SHALL set the Result_Code to −1, produce no logits, and leave the KV_Cache unchanged.
7. WHEN the Forward_Pass is called twice with the same token id, the same position index, the same KV_Cache contents, and the same OpenBLAS thread setting, THE Forward_Pass SHALL produce bit-identical logits.
8. IF the Forward_Pass is called with a position index outside the inclusive range 0 to Max_Positions − 1 (0 to 2047), THEN THE Forward_Pass SHALL set the Result_Code to −1, produce no logits, and leave the KV_Cache unchanged.
9. IF the Forward_Pass is called with a token id outside the inclusive range 0 to Vocab_Size − 1, THEN THE Forward_Pass SHALL set the Result_Code to −1, produce no logits, and leave the KV_Cache unchanged.
10. WHEN the Forward_Pass completes all 16 layers and produces the Vocab_Size logits, THE Forward_Pass SHALL set the Result_Code to 0.

### Requirement 9: Dump intermediate tensors for tests

**User Story:** As the developer, I want a test-only program that writes the COBOL-computed intermediate tensors, so that each stage can be compared against the Oracle's dumps.

#### Acceptance Criteria

1. WHEN the Stage_Dumper is invoked with the 42 prompt_ids of the Acceptance_Fixture, THE Stage_Dumper SHALL reset the KV_Cache once before the first call, run the Forward_Pass once for each prompt position p from 0 to 41 (one call per prompt id, in fixture order), and reuse the accumulated KV_Cache across all 42 calls so that the 42 calls share one growing KV_Cache rather than starting a new sequence for any call.
2. WHEN the Stage_Dumper has run the Forward_Pass over all 42 prompt positions, THE Stage_Dumper SHALL write each COBOL-computed Stage as exactly one Raw_Float32_Dump, identified by its Stage_Name, that the Comparison_Tool can read and compare against the Oracle's .npy for the same Stage.
3. THE Stage_Dumper SHALL emit exactly 20 Raw_Float32_Dumps and no others: the 18 layer-0 stages (embeddings, attn_norm, wq, wk, wv, q_rope, k_rope, attn_scores, attn_probs, attn_context, wo, attn_residual, ffn_norm, w1, w3, swiglu, w2, ffn_residual) plus final_norm and logits, each using the same Stage_Name as the Oracle.
4. WHEN the Stage_Dumper writes a full-tensor Stage (embeddings, attn_norm, wq, wk, wv, q_rope, k_rope, attn_context, wo, attn_residual, ffn_norm, w1, w3, swiglu, w2, ffn_residual, final_norm, or logits), THE Stage_Dumper SHALL stack the vector produced by the call at position p as row p of that Stage's dump, producing a 42-row array whose shape and element order match the Oracle's recorded dump for that Stage, and SHALL write all 42 rows rather than only the last position or any single position.
5. WHEN the Stage_Dumper writes the attn_scores and attn_probs stages, THE Stage_Dumper SHALL write the causal triangle over the 42 positions, writing for each of the 32 query heads in ascending query-head order, and for each query position p from 0 to 41, exactly p + 1 key entries (key positions 0 to p) taken from the call at position p, in the Oracle's element order, with no masked entry written.
6. WHEN the Stage_Dumper writes a Stage, THE Stage_Dumper SHALL write the Stage's values as contiguous little-endian 4-byte float32 values in the Oracle's element order for that Stage, with no header, no padding, no separators, and no trailing bytes, so that the dump's byte length equals 4 times the Oracle element count for that Stage.
7. THE Stage_Dumper SHALL be built only as a test driver and SHALL NOT be included in the runtime build/cobotron or its source list.
8. IF the Stage_Dumper cannot create or write a Raw_Float32_Dump, THEN THE Stage_Dumper SHALL stop before writing any further dump, SHALL report an error indicating which Stage failed, and SHALL exit with a non-zero exit status.

### Requirement 10: Per-operator test drivers

**User Story:** As the developer, I want one test driver per operator with a stable pass line, so that each operator is proven on its own before it is composed into the forward pass.

#### Acceptance Criteria

1. THE Build_System SHALL build one COBOL test driver per operator: the RMSNorm_Test to build/test-rmsnorm, the RoPE_Test to build/test-rope, the Attention_Test to build/test-attention, and the FFN_Test to build/test-ffn.
2. WHEN an operator test driver finds every numeric case passing, THE driver SHALL print to standard output exactly one line of the form <NAME> TESTS: all passed, using the operator's upper-case name (RMSNORM, ROPE, ATTENTION, FFN), and SHALL exit with status 0.
3. IF one or more cases fail, THEN the driver SHALL print one diagnostic line per failing case that identifies the failing case and reports its observed and expected values, SHALL NOT print its pass line, and SHALL exit with a non-zero status.
4. WHEN an operator test driver runs a numeric case, THE driver SHALL compare each element of the operator output against the corresponding value from the Oracle, or from a dedicated reference derived from the same weights, and SHALL treat the case as passing only when every compared element differs from its reference value by no more than that operator's documented Comparison_Tolerance.
5. THE per-operator test drivers SHALL each use the smallest input that proves the point, such as a single head, a single position, or a single layer, and each such driver SHALL complete within 60 seconds of wall-clock time.
6. IF the Oracle or the dedicated reference required by a case cannot be loaded, THEN the driver SHALL print a diagnostic line indicating that the reference is unavailable, SHALL NOT print its pass line, and SHALL exit with a non-zero status.

### Requirement 11: Layer-0 stage parity and the final-logits argmax gate

**User Story:** As the developer, I want a checkpoint gate that compares every layer-0 stage against the Oracle and checks the first predicted token, so that the milestone gate is proven.

#### Acceptance Criteria

1. WHEN the M5_Gate runs, THE M5_Gate SHALL produce the Oracle dumps for every compared Stage and SHALL run the COBOL Forward_Pass over all 42 prompt_ids of the Acceptance_Fixture in their fixture order.
2. WHEN the M5_Gate compares stages, THE M5_Gate SHALL compare every layer-0 Stage, plus final_norm and logits, produced by COBOL against the Oracle's corresponding dump, comparing only the causal part (entries where the key position is at or before the query position) of attn_scores and attn_probs, and SHALL treat a Stage as matching only when every compared element differs from its Oracle value by no more than the documented per-Stage Comparison_Tolerance.
3. WHEN the M5_Gate compares the embeddings Stage, THE M5_Gate SHALL require a bit-for-bit match with zero tolerance for every element, because the embeddings are read directly from the float32 weights.
4. WHEN the M5_Gate evaluates the final logits, THE M5_Gate SHALL compute the argmax over all Vocab_Size logits at the last prompt position (the position of the 42nd prompt id), breaking ties toward the lowest index, and SHALL require that argmax to equal the first element of the Acceptance_Fixture answer_ids, which is 791.
5. IF any layer-0 Stage comparison, the final_norm or logits comparison, or the final argmax fails, THEN THE M5_Gate SHALL report the earliest failing Stage first and, for that Stage, report the largest absolute difference, the largest relative difference measured against the Oracle value, and the element location of the largest absolute difference, and THE M5_Gate SHALL exit with a non-zero status while leaving the Oracle dumps and COBOL outputs unmodified.
6. IF a required Oracle dump is absent or its element count or shape does not match the corresponding COBOL Forward_Pass output, THEN THE M5_Gate SHALL report the affected Stage and the mismatch, and SHALL exit with a non-zero status without attempting the element-wise comparison for that Stage.
7. WHEN every Stage comparison passes and the final argmax equals 791, THE M5_Gate SHALL print its pass line and exit with status 0.

### Requirement 12: Document the per-stage tolerances with reasons

**User Story:** As the developer, I want every comparison tolerance written down with a reason, so that correctness stays numeric and no tolerance is quietly widened to pass.

#### Acceptance Criteria

1. THE Testing_Doc SHALL record, for each Stage compared against the Oracle, a numeric relative-tolerance (rtol) value, a numeric absolute-tolerance (atol) value, and a written reason that identifies the numerical structure of that Stage's computation justifying the bound.
2. WHEN a Comparison_Tolerance is chosen for a Stage, THE Testing_Doc SHALL record it as derived from the numerical structure of that Stage's computation, such as the accumulation length of the dot products that produced each element, rather than widened to make a comparison pass.
3. IF a COBOL Stage disagrees with the Oracle beyond its documented Comparison_Tolerance, THEN THE M5_Gate SHALL report the comparison as failed, the discrepancy SHALL be treated as a COBOL defect to fix with the Oracle and the Hugging Face reference taken as correct until proven otherwise with recorded evidence, and the Comparison_Tolerance SHALL NOT be loosened and the Acceptance_Fixture SHALL NOT be edited to make the comparison pass.
4. WHEN a Stage's comparison is first established, THE Testing_Doc entry for that Stage, including its rtol value, atol value, and reason, SHALL be written in the same task that establishes the comparison.
5. THE M5_Gate and the per-operator test drivers SHALL use, for each Stage, the exact relative-tolerance and absolute-tolerance values recorded in the Testing_Doc for that Stage, applying no other tolerance.
6. WHEN a Stage's COBOL output is compared against the Oracle, THE M5_Gate SHALL mark the Stage as passing only if, for every element, the absolute difference between the COBOL value and the Oracle value is at most the recorded absolute tolerance plus the recorded relative tolerance multiplied by the magnitude of the Oracle value, and SHALL mark the Stage as failing otherwise.

### Requirement 13: Build, FFI, and test integration

**User Story:** As the developer, I want the new programs built and tested through make under the project's conventions, so that the FFI boundary stays enforced and the milestone runs with a single command.

#### Acceptance Criteria

1. THE Build_System SHALL compile every new COBOL program with the project flags (cobc -x -free -fstatic-call with -I cobol/copy) and link OpenBLAS with -lopenblas, accept no C source among the compilation inputs, and report success for a program only when that program compiles and links with a compiler exit status of 0.
2. THE Build_System SHALL register each new runtime program (rmsnorm, rope-init, rope, attention, kv-cache, ffn, forward) in the Makefile source list from which build/cobotron is assembled, and the linked build/cobotron SHALL include all seven of those programs.
3. THE Build_System SHALL run an FFI audit that passes (exits 0) only when every new forward-pass program issues external calls to OpenBLAS solely from cobol/blas.cob and to glibc solely from cobol/platform.cob, with no C source among the inputs and no external library call issued from any program other than those two wrappers.
4. IF the FFI audit finds a C source among the inputs, or finds a new forward-pass program issuing an external library call outside cobol/blas.cob or cobol/platform.cob, THEN THE Build_System SHALL exit with a non-zero status, SHALL not produce build/cobotron, and SHALL report an error identifying the offending input or call site.
5. THE Build_System SHALL provide a checkpoint target test-m5 that builds the COBOL forward pass, runs each per-operator test driver (each printing its final pass line and exiting 0 on success), and runs the M5_Gate; test-m5 SHALL exit 0 only when all of them pass and SHALL exit with a non-zero status when any one of them fails.
6. WHEN a COBOL source or copybook changes, THE Build_System SHALL recompile only the binaries that depend on that changed file and SHALL not recompile any binary that does not depend on it.
7. WHEN a build is requested and no COBOL source, copybook, or other build input has changed since the last successful build, THE Build_System SHALL perform no compile and no link.
8. WHERE a property-based test exists for an operator, THE Build_System SHALL run it in a fast profile of about 50 examples per task and in a full profile at the test-m5 checkpoint and the final gate, and SHALL exit with a non-zero status for that test when any generated example fails.
9. THE data names defined in each new program SHALL begin with that module's prefix (RN-, RP-, AT-, KV-, FN-, FW-), keeping data names clear of COBOL reserved words.
