# Testing notes: per-stage comparison tolerances (M5)

Every M5 numeric comparison against the Oracle uses
`np.allclose(cobol, oracle, rtol, atol)`: a stage passes if, for every
element, `|cobol - oracle| <= atol + rtol * |oracle|`. The per-stage `rtol`
and `atol` live here, each derived from the numerical structure of that
stage's computation (chiefly the accumulation length `K` that drives each
element), never widened to make a comparison pass. The Oracle and the Hugging
Face reference are authoritative: a disagreement beyond tolerance is a COBOL
defect to fix (fixing the earliest failing stage first), not a tolerance to
loosen and never a reason to edit `tests/fixtures/acceptance.json`
(Requirements 12.1, 12.2, 12.3, 12.4).

The base absolute budget follows the project convention of `1e-6` per
accumulation step (the M3 query-projection gate used `atol = 2048 * 1e-6` for
a 2048-long dot product), scaled by each stage's accumulation length; `rtol`
is `1e-4` for reduction-dominated stages and `1e-3` for the exponential /
normalization stages.

## Stages established so far

| Stage | Established by | rtol | atol | Reason |
| --- | --- | --- | --- | --- |
| `attn_norm` | task 2.1 (`test-rmsnorm`) | 1e-4 | 1e-5 | RMSNorm: a 2048-element reduction feeds one shared gain, and each output is `input x gain x weight`, about one float32 rounding over an O(1) magnitude. COBOL accumulates the sum of squares in double (COMP-2), at least as accurate as the Oracle's float32 `np.mean`, so the only residual gap is the final float32 roundings; `atol = 1e-5` covers the near-zero elements where relative error is meaningless. |
| `ffn_norm` | task 2.1 (same operator) | 1e-4 | 1e-5 | Same operator (RN-NORM) and same numerical structure as `attn_norm`: a 2048-element double-precision reduction into one common gain, two float32 roundings per element. The input is the post-attention residual rather than the raw embedding, but the error structure is identical. |
| `final_norm` | task 2.1 (operator) / M5_Gate (whole-model) | 1e-4 | 1e-4 | Same RN-NORM operator as `attn_norm`/`ffn_norm` above, so the operator's own rounding error is the same few-ULP bound. The binding use, though, is the M5_Gate whole-model stage: `final_norm` runs on the hidden state after all 16 layers of the 42-position prefill, so its atol must budget the batched-vs-incremental float32 accumulation noise built up across those layers, not just the single RMSNorm rounding of a one-token input. atol is 1e-4 here (not the single-token 1e-5 of the two norm rows above); rtol is unchanged at 1e-4. See the whole-model `final_norm` note below for the measured A/B/C evidence (two independent numpy float32 references disagree by 6.1e-5 with no COBOL involved). Never widened to mask a defect. |
| RoPE tables (cos/sin) | task 3.1 (`test_rope_init`) | 1e-3 | 1e-3 | Not an accumulation stage: each entry is a single `cos`/`sin`. The gap is the Oracle reference rounding its RoPE angle `p · inv_freq` to float32 *before* the trig call, while COBOL `RP-INIT` keeps the angle in double (COMP-2) and rounds only the result to float32. At the largest angles (~2000 rad for the low pair indices, where a float32 ULP is ~1.2e-4), plus the float32-vs-double inverse-frequency difference carried over up to 2047 positions, this bounds the per-element error at a few ×1e-4 (measured max abs 1.4e-4). rtol=1e-3 follows the convention for trig/exp stages; atol=1e-3 covers the near-zero sine entries where relative error is meaningless. Comfortable margin over the measured 1.4e-4, and never widened. |
| `q_rope` / `k_rope` | task 3.2 (`test-rope`) | 1e-4 | 0.002048 | The RoPE _application_ (distinct from the cos/sin _tables_ above): each rotated element is `a·c − b·s` (or `b·c + a·s`), two float32 products and one float32 sum, so the rotation itself adds about one float32 rounding. The error is dominated not by the rotation but by the `wq`/`wk` projection that produces `a`, `b`: a K=2048 dot product, the same structure as the M3 query-projection gate, so the same accumulation-length bound `atol = 2048 × 1e-6 = 0.002048` applies, with `rtol = 1e-4` for the reduction. The gate compares query head 0 rotated at position 7 (a genuine rotation) against the Oracle `rope_head`, and all 32 query + 8 key heads at position 0 (the identity, so `q_rope`/`k_rope` equal the raw projection) against the Oracle `q_rope`/`k_rope` row 0. Measured max abs diff 2.4e-7 (OpenBLAS `sgemv` and numpy agree closely in float32), far inside the structure-derived bound; never widened. |
| `attn_scores` (causal part only) | task 5.1 (`test-attention` / M5_Gate) | 1e-3 | 0.002048 | Each score is `0.125 × dot(q_rope head, k_rope head)`, a K=64 dot of two RoPE'd vectors whose own error comes from the K=2048 `wq`/`wk` projections upstream. COBOL accumulates the 64-dot in double (COMP-2), strictly more accurate than the Oracle's float32 matmul, so the gap is dominated by the float32 projection inputs: the `q_rope`/`k_rope` accumulation-length bound `atol = 2048 × 1e-6 = 0.002048` carries over, with `rtol = 1e-3` (the convention for exp/trig/normalization-adjacent stages, applied here because the scores feed the softmax). Only the causal part (key position ≤ query position) is compared: the Oracle masks the upper triangle to −∞ and a single-token COBOL forward computes only the causal triangle. Established by the M5_Gate full-prompt comparison; the `test-attention` per-operator gate exercises the same code path on a two-position cache. |
| `attn_probs` (causal part only) | task 5.1 (`test-attention` / M5_Gate) | 1e-3 | 1e-4 | The stable softmax over the ≤ P causal scores: subtract the max, `FUNCTION EXP` (COMP-2), normalize. The exp and the division amplify relative error, so `rtol = 1e-3` matches the exp/normalization convention, but every probability is bounded to `[0, 1]` and sums to 1, so `atol = 1e-4` covers the near-zero probabilities where relative error is meaningless. Causal part only, for the same masking reason as `attn_scores`. |
| `attn_context` | task 5.1 (`test-attention`) | 1e-4 | 0.002048 | The probability-weighted sum of the ≤ P cached value vectors, each a K=2048 `wv` dot product, accumulated in double (COMP-2) and rounded to float32 at the stored element. The error is dominated by the `wv` projection inputs, so the same K=2048 accumulation-length bound `atol = 2048 × 1e-6 = 0.002048` and `rtol = 1e-4` as the other projection-derived stages apply; the convex-combination weighting (probabilities summing to 1) does not grow the magnitude. The `test-attention` gate reconstructs the two-position layer-0 attention (embedding → RMSNorm → `wq`/`wk`/`wv` → RoPE → KV-store → `AT-ATTEND`) and compares query head 0's context at position 1 against the Oracle `--attention-ref`; all 64 elements within tolerance, never widened. |
| `swiglu` | task 6.1 (`test-ffn`) | 1e-3 | 0.002048 | The SwiGLU activation `SiLU(gate) × up` over the 8192 intermediate channels, where `gate` is the `w1` projection and `up` the `w3` projection, both K=2048 dot products of `ffn_norm`. `FN-SWIGLU` itself is elementwise and adds only one float32 `SiLU` per channel (one `FUNCTION EXP`, then a sigmoid, a `gate × sigmoid` and a `× up`, each rounded to float32 as the Oracle rounds), so its own contribution is a few float32 ULPs. The error is dominated by the two projection inputs, so the K=2048 accumulation-length bound `atol = 2048 × 1e-6 = 0.002048` carries over, and `rtol = 1e-3` follows the exp/normalization convention because `SiLU` carries the exponential. The `test-ffn` gate reconstructs the layer-0 position-0 chain (embedding → `attn_norm` → `wq`/`wk`/`wv` → KV-store → `AT-ATTEND` → `wo` → attention residual → `ffn_norm` → `w1`/`w3`) and feeds the resulting `w1`/`w3` row 0 to `FN-SWIGLU`, comparing all 8192 channels against the Oracle `--ffn-ref` swiglu row 0; RoPE is the exact identity at position 0 (`cos 0 = 1`, `sin 0 = 0`) so the reconstruction reproduces the Oracle's row-0 `w1`/`w3` through the RoPE step without building the tables. Never widened. |
| `embeddings` | task 7.1 (`test_forward_pos0` / M5_Gate) | 0 | 0 | The embeddings stage is the token's `tok_embeddings` row copied bit-for-bit through the loader pointer (`SET … UP BY id·2048·4`, a window MOVE), with no arithmetic. The COBOL row and the Oracle row read the same float32 bytes of the same weight file, so they are identical and the comparison is exact equality, not `allclose` (R11.3). |
| `wq`, `wk`, `wv` | task 7.1 (`test_forward_pos0`) | 1e-4 | 0.002048 | Each element of the query/key/value projections is a K=2048 dot product of `attn_norm` with a weight row, the same structure as the M3 query-projection gate (`atol = 2048 × 1e-6 = 0.002048`, `rtol = 1e-4`). COBOL issues all three through the same `BL-GEMV` (OpenBLAS `sgemv`) the M3 gate validated against numpy, so the measured gap is a few float32 ULPs, far inside the bound. Never widened. |
| `wo` | task 7.1 (`test_forward_pos0`) | 1e-4 | 0.002048 | The attention-output projection: each element is a K=2048 dot product of the `attn_context` with a `wo` weight row, so the same accumulation-length bound as the other K=2048 projections applies. Never widened. |
| `w1`, `w3` | task 7.1 (`test_forward_pos0`) | 1e-4 | 0.002048 | The gate (`w1`) and up (`w3`) projections: each element is a K=2048 dot product of `ffn_norm`, the same K=2048 bound as the attention projections (the `test-ffn` per-operator gate exercises the same two projections in its reconstruction). Never widened. |
| `w2` | task 7.1 (`test_forward_pos0`) | 1e-4 | 0.008192 | The down projection: each element is a K=8192 dot product of the 8192-channel `swiglu` activation, so the accumulation-length bound grows to `atol = 8192 × 1e-6 = 0.008192`, with `rtol = 1e-4`. This is the only K=8192 reduction in the layer and carries the widest absolute budget. Never widened. |
| `attn_residual`, `ffn_residual` | task 7.1 (`test_forward_pos0`) | 1e-4 | 0.002048 | Each residual is an elementwise float32 add of the residual stream and a projection output (`attn_residual = embedding + wo`, `ffn_residual = attn_residual + w2(swiglu)`). The add is a single correctly-rounded float32 operation (so it matches numpy's float32 add bit-for-bit); the residual's gap is inherited from its projection addend, bounded by the K=2048 budget. Never widened. |
| `logits` | task 7.1 (`test_forward_pos0` / M5_Gate) | 1e-4 | 0.002048 | The logits are the tied-embedding projection `final_norm · tok_embeddings^T`: 128256 independent K=2048 dot products, so the same K=2048 bound `atol = 2048 × 1e-6 = 0.002048`, `rtol = 1e-4` as the other projections. At the full 42-position prompt the binding check is the argmax of the last position (the M5_Gate); the per-element `allclose` here is the single-position regression guard. Never widened. |

The RMSNorm operator (`cobol/rmsnorm.cob`, `RN-NORM`) is the single
implementation behind all three norm stages. For `attn_norm` and `ffn_norm` the
structure-derived single-token bound (atol 1e-5) holds unchanged. `final_norm`
shares the operator but carries a wider whole-model atol (1e-4): the M5_Gate
applies it to the hidden state after all 16 layers of the 42-position prefill,
where batched (M=42) and incremental (M=1) float32 reductions are not
associative and diverge independently of COBOL (see the note below). The
`test-rmsnorm` gate compares `rms_norm(E[128000], layer.0.attn_norm)` (the
Oracle's `attn_norm` stage row 0 for a one-token prompt) against the COBOL
output under the `attn_norm` row above.

### Whole-model `final_norm` atol (M5_Gate checkpoint, task 11)

The M5_Gate compares `final_norm` over all 42 prompt positions, where the stage
reads the hidden state produced by 16 transformer layers run as a 42-position
prefill. float32 addition is not associative, so a batched reduction (M=42) and
a per-token incremental reduction (M=1) accumulate their roundings differently;
compounded over 16 layers this surfaces on the small-magnitude `final_norm`
elements at the later positions. Three measurements over the 42-position stage
(86,016 elements, rtol 1e-4) isolate the cause:

- A. Oracle batched (M=42) vs Oracle incremental (M=1), no COBOL in the loop:
  max_abs 6.104e-5, 124 elements over the old 1e-5 atol, at later positions.
- B. COBOL vs Oracle incremental: max_abs 4.113e-5, 106 elements.
- C. COBOL vs Oracle batched (the gate's comparison): max_abs 6.104e-5, 116
  elements.

Two independent numpy float32 references disagree with each other by 6.104e-5
(A) with no COBOL involved, and COBOL agrees with each reference at least as
closely as the two references agree with one another (B < A ≈ C), so a COBOL
accumulation defect is ruled out: the gap is intrinsic float32 non-associativity
of the batched-vs-incremental prefill. `logits` had 0 failures in all three
comparisons and the last-position argmax is 791 in all three, so the model's
output token is correct. The old atol 1e-5 was derived for the single-token
layer-0 RMSNorm (tasks 2.1 / 7.1) and does not budget the 16-layer whole-model
accumulation feeding `final_norm` in the 42-position prefill. atol 1e-4 covers
the reference's own 6.104e-5 self-inconsistency with margin and stays far
tighter than the element magnitudes it governs; rtol stays 1e-4, and
`attn_norm`/`ffn_norm` keep atol 1e-5. Never widened to mask a defect: the
earliest and every other stage still passes under its original tolerance, and
`tests/fixtures/acceptance.json` is unchanged.

The attention stages (`attn_scores`/`attn_probs`/`attn_context`, causal part
only for the first two) are the `AT-ATTEND` operator (`cobol/attention.cob`):
the scores and probs are the per-head causal triangle captured for layer 0,
compared only where key position ≤ query position; `attn_context` is the
per-head probability-weighted value sum. The `test-attention` gate compares
`attn_context` directly; the full `attn_scores`/`attn_probs` triangle is
compared over the 42-token prompt at the M5_Gate checkpoint.

The SwiGLU operator (`cobol/ffn.cob`, `FN-SWIGLU`) is the `swiglu` stage: an
elementwise `SiLU(gate) × up` over the 8192 channels, one `FUNCTION EXP` per
channel. The `test-ffn` gate reconstructs the layer-0 position-0 `w1`/`w3`
inputs in COBOL and compares the activation against the Oracle `swiglu` row 0
under the `swiglu` row above. `FN-SWIGLU` saturates the activation at
`±ln(FLT_MAX)` (`FN-EXP-MAX = 88.72284`): outside that range it returns `0`
(overflow side) or `gate × up` (underflow side) directly, matching numpy's
float32 `exp` saturation and avoiding GnuCOBOL 3.1.2's unsafe `FUNCTION EXP` on
large-magnitude arguments; every safe-range channel is computed by the original
statements and stays bit-identical.

The Forward_Pass (`cobol/forward.cob`, `FW-TOKEN`) establishes the remaining
stage rows above. `embeddings` is the bit-exact token row (zero tolerance); the
seven projections `wq`/`wk`/`wv`/`wo`/`w1`/`w3` are K=2048 dot products and `w2`
is the single K=8192 reduction; the two residual stages are exact float32 adds
that inherit their projection addend's budget; and `logits` is the tied-embedding
projection to 128256. The `test_forward_pos0` gate runs one `FW-TOKEN` at
position 0 for the first acceptance-prompt id and compares every layer-0 stage
plus `final_norm` and `logits` against the Oracle at `--prompt-len 1`, with
`embeddings` required bit-for-bit; the full 42-position comparison and the
final-position argmax are the M5_Gate checkpoint. None of these tolerances is
widened to pass: a disagreement is a COBOL defect, fixed at the earliest failing
stage.

## The Stage_Dumper output (`build/forward-dump`, task 8.1)

`tests/cobol/forward-dump.cob` → `build/forward-dump` is the test-only
Stage_Dumper. It `WL-LOAD`s the committed Weight_File, `RP-INIT`s the RoPE
tables, `KV-RESET`s once, turns the EXTERNAL `FW-CAPTURE` flag on, and calls
`FW-TOKEN` once per prompt position in fixture order over one growing KV_Cache
(Requirement 9.1). The prompt ids come from the committed, generated
`cobol/copy/acceptance-ids.cpy` (`TK-ACC-ID`), so the dumper parses no JSON.

Invocation: `build/forward-dump [positions [out-dir]]`. `positions` (1–42,
default 42) is a test-only knob so the format check runs a fast 2-position
subset; an out-of-range value falls back to 42. `out-dir` defaults to
`build/forward-dump-out`. It is never part of the runtime `build/cobotron`
source list (R9.7): the Makefile links it as its own `-x` main with the seven
operator objects and the M3 loader.

It writes exactly 20 files named `<stage>.bin`, one per Oracle Stage_Name
(R9.3), each a headerless, contiguous little-endian float32 Raw_Float32_Dump in
the Oracle's element order, so a file's byte length is exactly 4× that Stage's
Oracle element count — no header, padding, separators, or trailing bytes (R9.6):

- The 16 full-tensor layer-0 stages (`embeddings`, `attn_norm`, `wq`, `wk`,
  `wv`, `q_rope`, `k_rope`, `attn_context`, `wo`, `attn_residual`, `ffn_norm`,
  `w1`, `w3`, `swiglu`, `w2`, `ffn_residual`) plus `final_norm` and `logits` are
  stacked `[positions, width]` with the call at position *p* as row *p* (R9.4).
- `attn_scores` and `attn_probs` are the causal triangle (R9.5): for each of the
  32 query heads in ascending order, and for each query position *p*, the *p*+1
  causal key entries (key 0…*p*) taken from the call at position *p*, with no
  masked entry — 32 × Σₚ(*p*+1) = 32 × N(N+1)/2 floats for N positions.

On any create/write failure the dumper reports which Stage failed and exits
non-zero before writing any further dump (R9.8). `logits` (the widest stage) is
written row by row to its open file during the run; the other 19 stages are
accumulated in `WORKING-STORAGE` and written after the forward loop, so no
`128256 × positions` buffer is held.

`tests/python/test_forward_dump_format.py` is the byte-layout check: it runs the
dumper over 2 positions into a throwaway directory and asserts the 20 files are
present (and no extras) with each byte length equal to 4× its element count,
including the causal-triangle count (R9.2). Numeric parity against the Oracle is
the M5_Gate's job (task 8.2); this test checks only the dump format.
