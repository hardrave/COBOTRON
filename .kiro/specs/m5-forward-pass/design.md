# Design Document: M5 Forward Pass

## Overview

M5 builds the Llama 3.2 1B Instruct forward pass in pure COBOL, one operator at a time, each proven against the M3 Oracle before the next is written. By the end, the 16-layer forward pass runs in COBOL over the 42-token acceptance prompt and the argmax of its final-position logits is the fixture's first answer id, 791 (`The`).

Seven new runtime programs, one test-only dumper, four per-operator test drivers, a property harness, two new copybooks (plus one additive extension of the M3 loader copybook), a Python gate orchestrator, and the make rules that prove them:

**COBOL half (the runtime):**

1. **`cobol/rmsnorm.cob`** (program-id `RMSNORM`, prefix `RN-`) normalizes a 2048-wide hidden state by its root-mean-square, accumulating the sum of squares in double precision and rounding to float32 at the Oracle's rounding points.
2. **`cobol/rope-init.cob`** (program-id `ROPE-INIT`, prefix `RP-`) precomputes the cosine/sine RoPE_Tables for all 2048 positions once, using the RoPE parameters read from the weight-file header through the Weight_Loader, with the Llama 3 frequency scaling.
3. **`cobol/rope.cob`** (program-id `ROPE`, prefix `RP-`) rotates one 64-wide head at a position with the rotate-half pairing, reading the shared tables.
4. **`cobol/kv-cache.cob`** (program-id `KV-CACHE`, prefix `KV-`) is a stateful sub-program owning the 16 × 2048 × 512 key and value stores, exposed by `KV-RESET` / `KV-STORE` / `KV-READ`.
5. **`cobol/attention.cob`** (program-id `ATTENTION`, prefix `AT-`) computes grouped-query scaled-dot-product attention for one query position against the KV_Cache, with a stable (subtract-max) softmax.
6. **`cobol/ffn.cob`** (program-id `FFN`, prefix `FN-`) computes the SwiGLU activation SiLU(gate) × up over the 8192 intermediate channels.
7. **`cobol/forward.cob`** (program-id `FORWARD`, prefix `FW-`) composes the operators for a single token at a single position: embedding lookup, 16 decoder layers, final norm, and the tied-embedding logits. The seven weight-matrix products go through the M2 BLAS_Wrapper (`BL-GEMV`); everything else is COBOL.

Two new copybooks, plus an additive extension of the M3 loader copybook:

- **`cobol/copy/forward.cpy`** — the caller-side argument records every operator entry expects (`RN-`, `RP-`, `KV-`, `AT-`, `FN-`, `FW-`), like the M2/M3 `blas.cpy` / `platform.cpy` / `weight-loader.cpy`. Record descriptions only, no `CALL`.
- **`cobol/copy/rope.cpy`** — the RoPE_Tables and a ready flag, declared `EXTERNAL` so `ROPE-INIT` (writer) and `ROPE` (reader) share one storage.
- **`cobol/copy/forward-stages.cpy`** — the `EXTERNAL` Stage_Capture record that `FORWARD` and `ATTENTION` fill for layer 0 when the test-only capture flag is set, and the Stage_Dumper reads. Compiled into the runtime but written only when capture is on.
- **`cobol/copy/weight-loader.cpy`** gains one additive record for the new `WL-HEADER-SCALARS` accessor. The three M3 entries and their records are untouched.

**Python half (references, gate, tolerances):**

8. **`tools/oracle.py`** gains additive per-operator reference writers (like the existing `write_query_projection_reference`), used by the per-operator test drivers.
9. **`tools/m5_gate.py`** — the M5_Gate orchestrator: produce the Oracle dumps, run the COBOL Stage_Dumper, compare every layer-0 Stage plus `final_norm` and `logits` under the recorded per-Stage tolerances, and check the final argmax. Reuses `tools/compare_dump.py` for the element-wise comparison.

**Tests and gate:**

10. **`tests/cobol/forward-dump.cob`** → `build/forward-dump` (test-only), the Stage_Dumper that runs the Forward_Pass over the 42 prompt ids with a growing cache and writes the 20 Raw_Float32_Dumps.
11. **`tests/cobol/test-rmsnorm.cob`**, **`-rope.cob`**, **`-attention.cob`**, **`-ffn.cob`** → `build/test-rmsnorm`, `build/test-rope`, `build/test-attention`, `build/test-ffn`, each printing `<NAME> TESTS: all passed`.
12. **`tests/cobol/forward-harness.cob`** → `build/forward-harness`, the probe driver the `hypothesis` property tests feed generated inputs to.
13. Make rules: object modules for the seven runtime programs, the per-operator test and harness binaries, the Stage_Dumper, a minimal `build/cobotron` that links all seven, the fast per-task targets, the `test-m5` checkpoint, and the extended gate `test` (M1+M2+M3+M4+M5).
14. **`docs/testing.md`** — the Testing_Doc, recording each Stage's rtol/atol and the numerical reason for it.

The milestone gate (`roadmap.md`): every layer-0 Stage matches the Oracle within its documented tolerance, and the argmax of the final logits is the fixture's first token.

### Research findings that shape the design

Settled in the cited artifacts; load-bearing for the interfaces below.

- **The Oracle is the exact numeric contract, and its operation order is fixed.** `tools/oracle.py` computes `transformer_layer` and `forward_pass` in numpy float32 with no RNG. M5 reproduces that order operator for operator: RMSNorm `h / sqrt(mean(h²) + eps) · weight`; row-major `[out, in]` linear weights applied as `y = W x`; 32 query heads and 8 kv heads of 64 (GQA, each kv head serving 4 query heads); RoPE with the `rotate_half` pairing (element j with j+32) and Llama 3 scaling; `q·kᵀ·0.125` with a causal mask, subtract-max softmax, `probs·v`; SwiGLU `silu(w1)·w3`; two residual adds; then `final_norm` and tied-embedding `logits`. The Stage_Names and their element order come straight from `tools/oracle.py` (`LAYER_STAGE_NAMES`, `MODEL_STAGE_NAMES`).

- **A single-token causal forward reproduces the Oracle's batched row p.** The Oracle runs all 42 positions at once, but RMSNorm, the projections, RoPE and the FFN are per-position independent, and attention is causal (position p attends only to 0…p). So the COBOL forward at position p, reading a KV_Cache that already holds positions 0…p, produces exactly the Oracle's row p for every Stage. This equivalence is why stacking the 42 single-token calls row by row matches the Oracle's `[P, width]` dumps, and why the COBOL side naturally computes only the causal triangle of `attn_scores`/`attn_probs`.

- **Weights are reached as pointers, never copied.** `WL-TENSOR-PTR` hands out a `USAGE POINTER` to the first byte of each tensor inside the mapped file (M3). `FORWARD` lays a `COMP-1 OCCURS` record over the embedding row (`mapping + 4·(t·2048)`, a 64-bit offset because `t·2048·4` reaches ~1.05 × 10⁹) and passes each weight pointer straight into `BL-GEMV`. No weight matrix enters `WORKING-STORAGE` (R7.4).

- **BLAS is reached only through `BL-GEMV`, column-major by the transpose trick.** For a weight of shape `[dim0, dim1]`, `y = W x` is `CALL "BL-GEMV" USING W-PTR x y dim0 dim1`, which the wrapper issues as `sgemv_('T', dim1, dim0, 1, W, dim1, x, 1, 0, y, 1)` (`cobol/blas.cob`, `docs/wrappers.md`). `BL-GEMV` validates both dimensions against `BL-MAX-DIM` = 128256; the logits projection `N = 128256` sits exactly at that ceiling and passes.

- **The header scalars already exist in the loader overlay; M5 only adds an accessor.** `cobol/weight-loader.cob` already overlays `WL-H-RMS-NORM-EPS`, `WL-H-ROPE-THETA`, `WL-H-ROPE-FACTOR`, `WL-H-ROPE-LOW-FREQ`, `WL-H-ROPE-HIGH-FREQ` (all `COMP-2`) and `WL-H-ROPE-ORIG-MAX` (`BINARY-LONG`). M5 adds one new `ENTRY "WL-HEADER-SCALARS"` that copies those six into a caller record after a successful load, leaving the three M3 entries and their contract unchanged (R2.2).

- **Shared state is held two ways, each matching an established pattern.** The RoPE_Tables are passive data two same-prefix (`RP-`) programs index directly on every head rotation, so they live in an `EXTERNAL` copybook both programs `COPY` — the M4 pattern for the tokenizer's shared loaded-state record. The KV_Cache is an operation surface with bounds checks and a Result_Code, so it is a stateful sub-program that keeps its arrays in its own non-`INITIAL` `WORKING-STORAGE` and hands out pointers — the M3 Weight_Loader / M2 Platform pattern. Both are explained in the Data Models section.

- **The FFI boundary is untouched.** Every new program reaches OpenBLAS only by `CALL "BL-GEMV"` and glibc not at all (the loader already owns mapping). All new `CALL`s target uppercase program-ids, which the FFI_Audit classifies as COBOL program-ids, never library symbols, so the audit stays green with no new exceptions (`tests/python/test_ffi_audit.py`, `foreign-calls.md`).

## Architecture

```mermaid
flowchart TB
  subgraph runtime[COBOL runtime - M5]
    FW[forward.cob<br/>FORWARD, FW-<br/>FW-TOKEN]
    RN[rmsnorm.cob<br/>RMSNORM, RN-]
    RPI[rope-init.cob<br/>ROPE-INIT, RP-]
    RP[rope.cob<br/>ROPE, RP-]
    KV[kv-cache.cob<br/>KV-CACHE, KV-<br/>RESET/STORE/READ]
    AT[attention.cob<br/>ATTENTION, AT-]
    FN[ffn.cob<br/>FFN, FN-]
    RCPY[copy/rope.cpy<br/>EXTERNAL cos/sin + ready]
    FW --> RN
    FW --> RP
    FW --> KV
    FW --> AT
    FW --> FN
    AT --> KV
    RPI -. writes .-> RCPY
    RP -. reads .-> RCPY
  end
  subgraph wrappers[M2/M3 - the only FFI bridge + weight access]
    WL[weight-loader.cob<br/>WL-TENSOR-PTR / WL-HEADER-SCALARS]
    BL[blas.cob<br/>BL-GEMV]
  end
  FW -->|7 projections + logits: y = W x| BL
  FW -->|tensor pointers, header scalars| WL
  RPI -->|header scalars| WL
  subgraph tests[M5 tests and drivers]
    DUMP[forward-dump.cob<br/>Stage_Dumper -> build/forward-dump]
    TRN[test-rmsnorm] & TRP[test-rope] & TAT[test-attention] & TFN[test-ffn]
    HAR[forward-harness.cob<br/>PBT probes]
  end
  DUMP --> FW
  subgraph py[Python references and gate - M5]
    OR[(tools/oracle.py<br/>dump + per-operator refs)]
    GATE[tools/m5_gate.py<br/>dump, compare, argmax]
    CMP[tools/compare_dump.py]
  end
  DUMP -->|20 raw f32 dumps| GATE
  OR -->|.npy stages + refs| GATE
  GATE --> CMP
  TRN & TRP & TAT & TFN --> OR
```

### Files added in M5

```text
cobol/rmsnorm.cob                 RMSNorm_Operator  (RMSNORM, prefix RN-)
cobol/rope-init.cob               RoPE_Init         (ROPE-INIT, prefix RP-)
cobol/rope.cob                    RoPE_Operator     (ROPE, prefix RP-)
cobol/kv-cache.cob                KV_Cache          (KV-CACHE, prefix KV-)
cobol/attention.cob               Attention_Operator(ATTENTION, prefix AT-)
cobol/ffn.cob                     FFN_Operator      (FFN, prefix FN-)
cobol/forward.cob                 Forward_Pass      (FORWARD, prefix FW-)
cobol/cobotron.cob                minimal M5 run-unit main for build/cobotron (COBOTRON); M6 replaces its body
cobol/copy/forward.cpy            caller-side argument records (RN-/RP-/KV-/AT-/FN-/FW-)
cobol/copy/rope.cpy               EXTERNAL RoPE_Tables + ready flag (RP-)
cobol/copy/forward-stages.cpy     EXTERNAL Stage_Capture record for the Stage_Dumper (FW-)
tools/m5_gate.py                  M5_Gate orchestrator (dump + per-stage compare + argmax)
tests/cobol/forward-dump.cob      Stage_Dumper -> build/forward-dump (test-only)
tests/cobol/test-rmsnorm.cob      RMSNorm_Test  -> build/test-rmsnorm
tests/cobol/test-rope.cob         RoPE_Test     -> build/test-rope
tests/cobol/test-attention.cob    Attention_Test-> build/test-attention
tests/cobol/test-ffn.cob          FFN_Test      -> build/test-ffn
tests/cobol/forward-harness.cob   PBT probe driver -> build/forward-harness
tests/python/test_rmsnorm_prop.py       RMSNorm common-gain property
tests/python/test_rope_prop.py          RoPE norm-preservation / identity properties
tests/python/test_attention_prop.py     softmax + GQA properties
tests/python/test_ffn_prop.py           SwiGLU property
tests/python/test_kv_cache_prop.py      KV round-trip / reset / bounds properties
tests/python/test_forward_determinism.py logits determinism property
docs/testing.md                   Testing_Doc: per-Stage rtol/atol + reasons
```

Edited additively: `cobol/weight-loader.cob` (one new `WL-HEADER-SCALARS` entry), `cobol/copy/weight-loader.cpy` (the scalar record), `tools/oracle.py` (per-operator reference writers), and the `Makefile`. The M3 loader behaviour and its tests are unchanged; the M4 task that touches a shared file must re-run the earlier suite it affects.

### Build and process conventions (reused and extended)

- Compile flags stay the project's: `-x -free -fstatic-call -I cobol/copy`, link `-lopenblas`, no C source among the inputs (R13.1).
- Each test binary prints its success line only when every case passed and exits 0; on any failure it prints one line per failing case and exits non-zero, omitting the success line. A driver does `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN` so no stray value leaks into the exit status (`foreign-calls.md`).
- Each operator reports through `RETURN-CODE`: 0 on success, −1 on an invalid argument or a failed operation, and leaves the caller's output untouched on failure (the M2/M3 wrapper contract).
- `KV-CACHE`, `FORWARD`, `ROPE-INIT`, `ROPE` are **not** declared `INITIAL`, so GnuCOBOL keeps their `WORKING-STORAGE` between calls — the same persistence the M2 Platform wrapper and the M3 Weight_Loader rely on. (A COBOL program that is not `INITIAL` keeps its data between `CALL`s; an `INITIAL` one resets it every entry.)
- Every `ENTRY` ends with `GOBACK`, and all helper paragraphs sit after the last `ENTRY`. An `ENTRY` statement does not end the paragraph it sits in, so a helper placed before an `ENTRY` would run on into that entry's body after its `PERFORM`; keeping helpers last is what fixed `PF-MAP-FILE` in M2 (`foreign-calls.md`).

## Components and Interfaces

Two calling layers appear, exactly as in M2/M3. The **caller layer** is COBOL-to-COBOL: a program `CALL`s an entry name with all arguments `BY REFERENCE` and reads the Result_Code from `RETURN-CODE`. The **FFI layer** is the M2 BLAS wrapper calling Fortran. Every M5 program lives entirely in the caller layer; only `BL-GEMV` crosses into C/Fortran.

COBOL type legend (from `tech.md` / `docs/wrappers.md`):

| COBOL USAGE | C type | Bytes | Used for |
| --- | --- | --- | --- |
| `BINARY-LONG` | `int` | 4, native-endian | token id, position, layer, head, length, Result_Code mirrors |
| `BINARY-DOUBLE UNSIGNED` | `uint64_t`/`size_t` | 8, native-endian | the embedding-row byte offset `t·2048·4` |
| `COMP-1` | `float` | 4 | every tensor element, table value, vector |
| `COMP-2` | `double` | 8 | sum-of-squares, gain, inverse frequencies, angles, score/softmax accumulators, header f64 scalars |
| `USAGE POINTER` | `void *` | 8 | tensor pointers, KV row pointers |
| `PIC X(n)` | `char[n]` | n | the `"Y"` ready/flag bytes, tensor-name lookups |

Fixed sizes, from `tools/constants.py` and `docs/weight-format.md`: Hidden_Size 2048, Head_Dim 64, Query_Head_Count 32, KV_Head_Count 8, Head_Group_Size 4, Layer_Count 16, Intermediate_Size 8192, Vocab_Size 128256, Max_Positions 2048, RMSNorm_Epsilon 1e-5, RoPE theta 500000, factor 32.0, low 1.0, high 4.0, original max 8192. The KV row width is KV_Head_Count × Head_Dim = 512.

### Weight_Loader additive accessor (`cobol/weight-loader.cob`, `WL-HEADER-SCALARS`, Requirement 2.2)

A new secondary `ENTRY`, added before the helper paragraphs, that copies the six header scalars into a caller record after a successful load. It changes no existing entry.

```cobol
*> added to cobol/copy/weight-loader.cpy (caller side)
01 WL-SCALARS.
   05 WL-S-RMS-NORM-EPS   COMP-2.
   05 WL-S-ROPE-THETA     COMP-2.
   05 WL-S-ROPE-FACTOR    COMP-2.
   05 WL-S-ROPE-LOW-FREQ  COMP-2.
   05 WL-S-ROPE-HIGH-FREQ COMP-2.
   05 WL-S-ROPE-ORIG-MAX  BINARY-LONG.
```

`CALL "WL-HEADER-SCALARS" USING WL-SCALARS`. If no successful `WL-LOAD` is active (`WL-LOADED-FLAG` ≠ `"Y"`), set `RETURN-CODE` to −1 and leave `WL-SCALARS` untouched. Otherwise copy `WL-H-RMS-NORM-EPS`, `WL-H-ROPE-THETA`, `WL-H-ROPE-FACTOR`, `WL-H-ROPE-LOW-FREQ`, `WL-H-ROPE-HIGH-FREQ`, `WL-H-ROPE-ORIG-MAX` into the record and set `RETURN-CODE` to 0. This is the one way `ROPE-INIT` and `FORWARD` obtain the RoPE parameters and RMSNorm epsilon (R2.1, R2.2), and it is also how a program tests "is a weight load active" for a precondition check.

### RMSNorm_Operator (`cobol/rmsnorm.cob`, `RN-`, Requirement 1)

`CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `RN-IN` | `COMP-1 OCCURS 2048` group | in | input hidden state |
| 2 | `RN-WEIGHT` | `COMP-1 OCCURS 2048` group | in | RMSNorm weight |
| 3 | `RN-OUT` | `COMP-1 OCCURS 2048` group | out | normalized output |
| 4 | `RN-LEN` | `BINARY-LONG` | in | element count; must equal Hidden_Size (2048) |
| 5 | `RN-EPS` | `COMP-2` | in | RMSNorm_Epsilon from the header (`WL-S-RMS-NORM-EPS`) |

Algorithm, mirroring `tools/oracle.py` `rms_norm` and its rounding points (R1.1–R1.3):

1. If `RN-LEN` ≠ 2048, set `RETURN-CODE` to −1 and leave `RN-OUT` unchanged (R1.7). (The weight length is the same fixed 2048; a caller passing a short weight is a programming error the fixed-size `COMP-1 OCCURS 2048` records guard structurally, and `RN-LEN` validates the one length the operator varies on.)
2. Accumulate `RN-SS` (`COMP-2`, double) = Σᵢ `RN-IN(i)`² over all 2048 elements (R1.1). Double accumulation is at least as accurate as the Oracle's float32 `np.mean`, so the two agree within the attn_norm/ffn_norm/final_norm tolerance.
3. `RN-GAIN` (`COMP-2`) = 1 / √((`RN-SS` / 2048) + `RN-EPS`), with epsilon added **inside** the square root (R1.2).
4. For each i: `RN-OUT(i)` = f32( f32(`RN-IN(i)` × `RN-GAIN`) × `RN-WEIGHT(i)` ) — the intermediate `in·gain` is rounded to float32 (stored through a `COMP-1`) before the weight multiply, matching the Oracle's two float32 roundings (`normed = x·gain`, then `·weight`) (R1.3). One common gain multiplies every element (R1.4).
5. Set `RETURN-CODE` to 0 (R1.6).

### RoPE_Init (`cobol/rope-init.cob`, `RP-`, Requirement 2)

`CALL "RP-INIT"` (no caller arguments; it reads header scalars and writes the shared tables).

1. `CALL "WL-HEADER-SCALARS" USING WL-SCALARS`. If it returns −1 (no successful load), set `RP-READY` to a non-ready value, build no table, and set `RETURN-CODE` to −1 (R2.7). (Guarded before any inverse frequency is computed, R2.1.)
2. Compute the 32 base inverse frequencies and the Llama 3 scaling in `COMP-2`, exactly as `tools/oracle.py` `llama3_inv_freq` (R2.3). For pair i = 0…31, with theta = `WL-S-ROPE-THETA`, factor = `WL-S-ROPE-FACTOR`, low = `WL-S-ROPE-LOW-FREQ`, high = `WL-S-ROPE-HIGH-FREQ`, orig = `WL-S-ROPE-ORIG-MAX`:

   ```text
   inv       = 1 / theta ** (i / 32)          *> exponent 2i/HEAD_DIM = i/32
   wavelen   = 2 * PI / inv
   low_wl    = orig / low                      *> 8192
   high_wl   = orig / high                     *> 2048
   if   wavelen > low_wl:          invs = inv / factor           *> long wavelength, divide
   elif wavelen < high_wl:         invs = inv                    *> short wavelength, keep
   else (high_wl <= wavelen <= low_wl):                          *> medium band, interpolate
        smooth = (orig / wavelen - low) / (high - low)
        invs   = (1 - smooth) / factor * inv + smooth * inv
   ```

   This is the Oracle's `np.where` cascade written as the equivalent per-i branch; `FUNCTION PI` supplies π and `**` the fractional power.
3. For each position p = 0…2047 and pair i = 0…31, store `RP-COS(p+1, i+1)` = f32(cos(p · invsᵢ)) and `RP-SIN(p+1, i+1)` = f32(sin(p · invsᵢ)), angle and trig in `COMP-2` then rounded to `COMP-1` (R2.4). Only 32 values per position are stored; within a 64-wide head element i and element i+32 both read pair i (R2.4). This loop is 2048 × 32 × 2 = 131,072 `FUNCTION COS`/`FUNCTION SIN` evaluations, the whole cost of the table build (~10 s, once per run); see the transcendental-function decision in Design Decisions.
4. Set `RP-READY` to `"Y"` only after both tables are fully written, so no partial table is ever visible (R2.5, R2.7), and set `RETURN-CODE` to 0.

A re-invocation after a fresh load rebuilds the tables idempotently.

### RoPE_Operator (`cobol/rope.cob`, `RP-`, Requirement 3)

`CALL "RP-ROTATE" USING RP-HEAD RP-POS`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `RP-HEAD` | `COMP-1 OCCURS 64` group | in/out | one head vector, rotated in place |
| 2 | `RP-POS` | `BINARY-LONG` | in | position p, 0…2047 |

1. If `RP-READY` ≠ `"Y"`, set `RETURN-CODE` to −1 and write no output (R3.8).
2. If `RP-POS` < 0 or > 2047, set `RETURN-CODE` to −1 and leave `RP-HEAD` unchanged, with the out-of-range position reportable (R3.7).
3. For i = 0…31, with c = `RP-COS(RP-POS+1, i+1)`, s = `RP-SIN(RP-POS+1, i+1)`, and the original values a = `RP-HEAD(i+1)`, b = `RP-HEAD(i+33)` (element i and element i+32, the rotate-half pairing, R3.1):
   - new element i = a·c − b·s
   - new element i+32 = b·c + a·s

   computed from the saved originals so the pair updates atomically (R3.2). The update is a planar rotation, so each pair's Euclidean norm is preserved (R3.3), and at p = 0 (c = 1, s = 0) the head is returned unchanged (R3.4).
4. Set `RETURN-CODE` to 0.

`FORWARD` rotates all 32 query heads and all 8 key heads by calling `RP-ROTATE` once per head, passing that head's 64-element subgroup (R3.5, R3.6).

### KV_Cache (`cobol/kv-cache.cob`, `KV-`, Requirement 4)

A stateful sub-program (not `INITIAL`) that owns the key and value stores in its own `WORKING-STORAGE` (Data Models). Three entries; all bounds-check layer 0…15 and position 0…2047 first (R4.6).

`CALL "KV-RESET"` — set the stored sequence length `KV-SEQ-LEN` to 0, so a later read returns nothing for a previous sequence (R4.4); `RETURN-CODE` 0.

`CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `KV-LAYER` | `BINARY-LONG` | in | layer index 0…15 |
| 2 | `KV-POS` | `BINARY-LONG` | in | position index 0…2047 |
| 3 | `KV-KVEC` | `COMP-1 OCCURS 512` group | in | the position's key row (8 kv heads × 64, post-RoPE) |
| 4 | `KV-VVEC` | `COMP-1 OCCURS 512` group | in | the position's value row (8 kv heads × 64) |

Copies both rows into slot `[KV-LAYER+1, KV-POS+1]` and sets `KV-SEQ-LEN` to max(`KV-SEQ-LEN`, `KV-POS`+1); `RETURN-CODE` 0 (R4.2). An out-of-range index stores nothing, leaves prior contents and `KV-SEQ-LEN` unchanged, and returns −1 (R4.6).

`CALL "KV-READ" USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `KV-LAYER` | `BINARY-LONG` | in | layer index 0…15 |
| 2 | `KV-POS` | `BINARY-LONG` | in | position index 0…(p) |
| 3 | `KV-KEY-PTR` | `USAGE POINTER` | out | address of the 512-float key row at `[layer, pos]` |
| 4 | `KV-VAL-PTR` | `USAGE POINTER` | out | address of the 512-float value row |

On a valid index with `KV-POS` < `KV-SEQ-LEN`, set the two pointers to the addresses of the stored rows and `RETURN-CODE` 0 (R4.3). The 512 elements of one position are contiguous, so `ATTENTION` lays a `COMP-1 OCCURS 512` record over each pointer and reads the row with no copy. The addresses are stable across calls because the program is not `INITIAL` — the same mechanism that keeps the Weight_Loader's tensor pointers valid. An out-of-range or not-yet-stored index sets both pointers to `NULL`, both unusable, and returns −1 (R4.6).

### Attention_Operator (`cobol/attention.cob`, `AT-`, Requirement 5)

`CALL "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `AT-LAYER` | `BINARY-LONG` | in | layer index 0…15 |
| 2 | `AT-POS` | `BINARY-LONG` | in | query position p |
| 3 | `AT-Q` | `COMP-1 OCCURS 2048` group | in | the rotated query (32 heads × 64) |
| 4 | `AT-CONTEXT` | `COMP-1 OCCURS 2048` group | out | the attention context (32 heads × 64) |

For each query head Q = 1…32:

1. kv head m = (Q − 1) / 4 + 1 (1-based; `Head_Group_Size` 4), computed by integer division — `(Q-1)` is non-negative so COBOL's truncating `COMPUTE` gives the right head. Query heads 1–4 → kv head 1, …, 29–32 → kv head 8 (R5.1). Query head Q's 64 elements sit at `AT-Q(` (Q−1)·64 + 1 `)`; kv head m's 64 elements sit at offset (m−1)·64 inside each cached 512-float row.
2. For each key position k = 0…p: `CALL "KV-READ" USING AT-LAYER k key-ptr val-ptr`; lay `COMP-1 OCCURS 512` over `key-ptr`; score(k) = 0.125 × Σ_{d=1..64} `AT-Q`(head Q, d) × key(head m, d), the dot of the two 64-vectors times the Attention_Scale 1/√64 = 0.125, accumulated in `COMP-2` (R5.2). Attention runs only over 0…p because only those are cached (R5.6).
3. Stable softmax over k = 0…p (R5.3): `mx` = max score; e(k) = exp(score(k) − `mx`) (`FUNCTION EXP`, `COMP-2`, the dominant per-call cost — see the transcendental-function decision in Design Decisions); `sum` = Σ e(k); prob(k) = e(k) / `sum`. Every prob ≥ 0 and Σ prob = 1 (R5.4); with a single cached position prob = 1 (R5.8); adding a constant to every score leaves the probs unchanged (R5.7).
4. context(head Q, d) = Σ_{k=0..p} prob(k) × value(head m, d), accumulated in `COMP-2`, rounded to `COMP-1` into `AT-CONTEXT` (R5.5).

When the Stage_Capture flag is set and `AT-LAYER` = 0, `ATTENTION` records the per-head `score(k)` and `prob(k)` for k = 0…p into the Stage_Capture record (32 heads × (p+1) causal entries each), for the Stage_Dumper (see Data Models). Out of capture it does no extra work.

### FFN_Operator (`cobol/ffn.cob`, `FN-`, Requirement 6)

`CALL "FN-SWIGLU" USING FN-GATE FN-UP FN-OUT FN-LEN`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `FN-GATE` | `COMP-1 OCCURS 8192` group | in | the w1 (gate) projection |
| 2 | `FN-UP` | `COMP-1 OCCURS 8192` group | in | the w3 (up) projection |
| 3 | `FN-OUT` | `COMP-1 OCCURS 8192` group | out | the SwiGLU activation |
| 4 | `FN-LEN` | `BINARY-LONG` | in | channel count; must equal Intermediate_Size (8192) |

If `FN-LEN` ≠ 8192, set −1 and leave `FN-OUT` unchanged. Otherwise for each channel i = 0…8191: `FN-OUT(i)` = f32( SiLU(`FN-GATE(i)`) × `FN-UP(i)` ), with SiLU(z) = z × (1 / (1 + exp(−z))) computed with `FUNCTION EXP` and rounded to float32 (R6.1, R6.2). The one `FUNCTION EXP` per channel makes this the forward pass's heaviest transcendental cost (16 layers × 8192 channels per position); see the transcendental-function decision in Design Decisions. SiLU(0) = 0 falls out exactly (R6.3). `FN-SWIGLU` produces the 8192 activation vector that `FORWARD` then reduces to 2048 with the w2 projection through `BL-GEMV` (R6.5); the FFN program does no matrix product. `RETURN-CODE` 0.

### Forward_Pass (`cobol/forward.cob`, `FW-`, Requirement 7, 8)

`CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `FW-TOKEN-ID` | `BINARY-LONG` | in | token id, 0…128255 |
| 2 | `FW-POS` | `BINARY-LONG` | in | position index p, 0…2047 |
| 3 | `FW-LOGITS` | `COMP-1 OCCURS 128256` group | out | the Vocab_Size logits for this position |

Preconditions (checked first): `CALL "WL-HEADER-SCALARS"` must return 0 (a weight load is active) and `RP-READY` must be `"Y"`; otherwise set −1, produce no logits, and leave the KV_Cache unchanged (R8.6). If `FW-POS` ∉ [0, 2047] set −1, no logits, KV unchanged (R8.8). If `FW-TOKEN-ID` ∉ [0, 128255] set −1, no logits, KV unchanged (R8.9).

Steps for one token at position p (R8.1–R8.3), each stage matching the Oracle:

1. **Embedding.** `WL-TENSOR-PTR "tok_embeddings"` → E (dims `[128256, 2048]`); set a pointer to E and up by `FW-TOKEN-ID · 2048 · 4` (a `BINARY-DOUBLE UNSIGNED` byte offset, since it reaches ~1.05 × 10⁹); lay `COMP-1 OCCURS 2048` over it and copy the row into `FW-HIDDEN`. This is the `embeddings` Stage and is bit-for-bit the float32 weight row (R8.1, R11.3).
2. **16 decoder layers**, layer L = 0…15, each resolving its nine weight pointers through `WL-TENSOR-PTR` (`layer.<L>.attn_norm`, `.wq`, `.wk`, `.wv`, `.wo`, `.ffn_norm`, `.w1`, `.w3`, `.w2`):
   - `attn_norm` = `RN-NORM(FW-HIDDEN, attn_norm_w, …, eps)` (2048).
   - q = `BL-GEMV(wq, attn_norm, …, N=2048, K=2048)`; k = `BL-GEMV(wk, attn_norm, …, N=512, K=2048)`; v = `BL-GEMV(wv, attn_norm, …, N=512, K=2048)`.
   - For each of 32 query heads: `RP-ROTATE(q head, p)`; for each of 8 key heads: `RP-ROTATE(k head, p)` → q_rope (2048), k_rope (512).
   - `KV-STORE(L, p, k_rope, v)`.
   - `AT-ATTEND(L, p, q_rope, context)` → attn_context (2048).
   - wo = `BL-GEMV(wo, context, …, N=2048, K=2048)`.
   - attn_residual = `FW-HIDDEN` + wo (elementwise, 2048).
   - `ffn_norm` = `RN-NORM(attn_residual, ffn_norm_w, …, eps)`.
   - gate = `BL-GEMV(w1, ffn_norm, …, N=8192, K=2048)`; up = `BL-GEMV(w3, ffn_norm, …, N=8192, K=2048)`.
   - swiglu = `FN-SWIGLU(gate, up, …, 8192)`.
   - down = `BL-GEMV(w2, swiglu, …, N=2048, K=8192)`.
   - `FW-HIDDEN` ← attn_residual + down (the layer output, fed to the next layer).
3. **Final norm and logits.** `final_norm` = `RN-NORM(FW-HIDDEN, norm_w, …, eps)` with the `norm` weight; `FW-LOGITS` = `BL-GEMV(tok_embeddings, final_norm, …, N=128256, K=2048)` — the tied-embedding projection to 128256 logits (R7.3, R8.3).
4. `RETURN-CODE` 0 (R8.10).

Every weight-matrix product is a `BL-GEMV` with the shapes above; every other operation (embedding copy, RMSNorm, RoPE, attention softmax and weighted sums, SiLU, residual adds) is COBOL and is never delegated (R7.1, R7.2, R7.5). All weights are reached as pointers; no weight enters `WORKING-STORAGE` (R7.4). Called repeatedly for positions 0, 1, 2, … in one sequence, the growing KV_Cache makes each later position attend to all earlier ones (R8.4). One token at one position per call, float32 throughout, position in [0, 2047] (R8.5). Given identical token id, position, KV contents and OpenBLAS thread setting, the fixed operation order and deterministic COBOL/OpenBLAS produce bit-identical logits (R8.7).

#### The seven projections and the logits, as `BL-GEMV` calls

| Projection | Weight tensor | Shape `[dim0, dim1]` | `BL-N` (rows/out) | `BL-K` (cols/in) | input x | output y |
| --- | --- | --- | --- | --- | --- | --- |
| query `wq` | `layer.<L>.wq` | `[2048, 2048]` | 2048 | 2048 | attn_norm (2048) | q (2048) |
| key `wk` | `layer.<L>.wk` | `[512, 2048]` | 512 | 2048 | attn_norm (2048) | k (512) |
| value `wv` | `layer.<L>.wv` | `[512, 2048]` | 512 | 2048 | attn_norm (2048) | v (512) |
| attn out `wo` | `layer.<L>.wo` | `[2048, 2048]` | 2048 | 2048 | attn_context (2048) | wo (2048) |
| gate `w1` | `layer.<L>.w1` | `[8192, 2048]` | 8192 | 2048 | ffn_norm (2048) | gate (8192) |
| up `w3` | `layer.<L>.w3` | `[8192, 2048]` | 8192 | 2048 | ffn_norm (2048) | up (8192) |
| down `w2` | `layer.<L>.w2` | `[2048, 8192]` | 2048 | 8192 | swiglu (8192) | down (2048) |
| logits | `tok_embeddings` (tied) | `[128256, 2048]` | 128256 | 2048 | final_norm (2048) | logits (128256) |

Shapes confirmed against `docs/weight-format.md` Canonical_Order and the Oracle's `linear`. For every row `y = W x` is `BL-GEMV(W-ptr, x, y, dim0, dim1)` → `sgemv_('T', dim1, dim0, …)`.

### Stage_Dumper (`tests/cobol/forward-dump.cob` → `build/forward-dump`, Requirement 9)

A test-only driver, never in the runtime build or `build/cobotron` source list (R9.7). It reads the 42 `prompt_ids` from the generated `cobol/copy/acceptance-ids.cpy` (the M4 artifact).

1. `WL-LOAD` the committed Weight_File, `RP-INIT`, `KV-RESET` (once, before the first call), then set the Stage_Capture flag on (R9.1).
2. For p = 0…41, `CALL "FW-TOKEN" USING id(p+1) p logits`. One call per prompt id in fixture order, reusing the growing KV_Cache across all 42 calls — not a new sequence per call (R9.1). After each call, append position p's captured stages as row p of each dump buffer, and append the logits for p as row p of the logits dump.
3. Write exactly the 20 Raw_Float32_Dumps and no others, each named by its Stage_Name, Oracle element order (R9.2, R9.3):
   - the 16 full-tensor layer-0 stages and `final_norm` and `logits` stack the per-position vector as row p into a `[42, width]` array (R9.4);
   - `attn_scores` and `attn_probs` write the causal triangle: for each of the 32 query heads in ascending order, for each query position p = 0…41, exactly p+1 key entries (keys 0…p) from the capture at position p, no masked entry (R9.5);
   - each dump is contiguous little-endian 4-byte float32, no header, no padding, no separators, so its byte length is 4 × the Oracle element count for that Stage (R9.6).
4. If a dump cannot be created or written, stop before any further dump, report which Stage failed, and exit non-zero (R9.8).

### M5_Gate (`tools/m5_gate.py` + make `test-m5`, Requirement 11)

1. Produce the Oracle dumps for the 42 prompt ids (`tools.oracle` dump mode → `build/oracle-dump/<stage>.npy`), and run `build/forward-dump` (→ `build/cobol-dump/<stage>.bin`) (R11.1).
2. For each Stage in Oracle order, load the Oracle `.npy` and the COBOL `.bin` (`np.fromfile(dtype="<f4")`). For `attn_scores`/`attn_probs`, extract the Oracle causal triangle `oracle[h, p, 0:p+1]` for all h, p and flatten in the COBOL order before comparing, so masked entries never enter the comparison (R11.2). Compare with the Stage's recorded rtol/atol via `tools/compare_dump.py` (`np.allclose`), treating `embeddings` as a bit-for-bit zero-tolerance match (R11.3, R12.6).
3. Compute the argmax over all 128256 logits at the last prompt position (row 41), lowest index on ties, and require it to equal `answer_ids[0]` = 791 (R11.4), using the same lowest-index rule as the Oracle's `_argmax_lowest`.
4. On any failure, report the earliest failing Stage first, and for it the largest absolute difference, the largest relative difference, and the element location of the largest absolute difference, and exit non-zero without modifying any dump (R11.5). If an Oracle dump is missing or its element count/shape disagrees with the COBOL output for a Stage, report that Stage and the mismatch and exit non-zero without the element-wise compare for it (R11.6).
5. When every Stage passes and the argmax equals 791, print the pass line and exit 0 (R11.7).

### Per-operator test drivers and the property harness (Requirement 10)

Four drivers, each the smallest input that proves the point and under 60 s (R10.5), comparing COBOL output element-by-element against a dedicated reference from the same weights (R10.4):

- **`build/test-rmsnorm`** — normalize the first acceptance token's embedding row with `layer.0.attn_norm` and compare to a `tools/oracle.py` reference (`rms_norm(E[128000], attn_norm_w)`); also check against the Oracle `attn_norm` row 0.
- **`build/test-rope`** — rotate a known query head at a known position and compare to the Oracle `apply_rope` reference; include position 0 (identity) and a norm check.
- **`build/test-attention`** — one layer-0 query head over a two-position cache seeded from the Oracle `wv`/`k_rope` references, compared to the Oracle `attn_context`.
- **`build/test-ffn`** — SwiGLU over the Oracle's layer-0 `w1`/`w3` row 0, compared to the Oracle `swiglu` row 0.

Each prints `<NAME> TESTS: all passed` with its upper-case name and exits 0 (R10.2); on a failing case it prints a per-case diagnostic with observed and expected values, no pass line, non-zero exit (R10.3); if the reference cannot be loaded it reports that and exits non-zero (R10.6).

**`build/forward-harness`** (`tests/cobol/forward-harness.cob`) exposes the operators behind a mode argument (rmsnorm, rope, softmax/attention, ffn, kv, forward-determinism), reading generated inputs from a file and writing outputs, the way the M4 `tok-cli`/`tokenizer-harness` drive the tokenizer. The `hypothesis` property tests feed it generated inputs and check the Correctness Properties.

## Data Models

### RoPE_Tables (`cobol/copy/rope.cpy`, `EXTERNAL`)

Shared by `ROPE-INIT` (writer) and `ROPE` (reader). `EXTERNAL` means every program that `COPY`s this record shares one storage allocated once for the run unit — the clean idiom for module-global data two programs must both touch directly (and faster than copying a row through a `CALL` on every head rotation). `EXTERNAL` items cannot carry a `VALUE` clause, so `RP-READY` starts as binary zeros and is "ready" only when `ROPE-INIT` has explicitly set it to `"Y"`; this is what makes a `ROPE` call before init fail cleanly (R3.8).

```cobol
01 RP-TABLES EXTERNAL.
   05 RP-READY   PIC X.                       *> "Y" only after a full build
   05 RP-COS OCCURS 2048 TIMES.               *> position p -> p+1
      10 RP-COS-EL COMP-1 OCCURS 32 TIMES.    *> pair i -> i+1
   05 RP-SIN OCCURS 2048 TIMES.
      10 RP-SIN-EL COMP-1 OCCURS 32 TIMES.
```

Size: 1 + 2 × (2048 × 32 × 4) = 524,289 bytes (~512 KiB). `RP-COS-EL(p+1, i+1)` = cos(p · invfreqᵢ); a 64-wide head reads pair i for both element i and element i+32.

### KV_Cache (inside `cobol/kv-cache.cob` `WORKING-STORAGE`, not `INITIAL`)

```cobol
01 KV-SEQ-LEN  BINARY-LONG VALUE 0.           *> positions stored this sequence
01 KV-KEYS.
   05 KV-K-LAYER OCCURS 16 TIMES.             *> layer L -> L+1
      10 KV-K-POS OCCURS 2048 TIMES.          *> position p -> p+1
         15 KV-K-EL COMP-1 OCCURS 512 TIMES.  *> 8 kv heads x 64, head m at (m-1)*64
01 KV-VALS.
   05 KV-V-LAYER OCCURS 16 TIMES.
      10 KV-V-POS OCCURS 2048 TIMES.
         15 KV-V-EL COMP-1 OCCURS 512 TIMES.
```

Each store is 16 × 2048 × 512 `COMP-1` = 67,108,864 bytes (64 MiB); keys plus values are 128 MiB of static storage, well within GnuCOBOL's per-item limit and held in one program so no caller carries it (R4.1, R4.5). The element at layer L, position p, index e is `KV-K-EL(L+1, p+1, e+1)` — the only place 0-based math meets COBOL's 1-based `OCCURS` subscripts, resolved by the `+1` on each dimension. `KV-READ` returns `ADDRESS OF KV-K-EL(L+1, p+1, 1)` (and the value equivalent); the 512 elements of one position are contiguous, so a single `COMP-1 OCCURS 512` overlay in the caller reads the whole row.

### GQA head mapping (query head → kv head)

```text
query head Q (1..32):  1 2 3 4 | 5 6 7 8 | 9 10 11 12 | ... | 29 30 31 32
kv head   (Q-1)/4 + 1: 1 1 1 1 | 2 2 2 2 | 3  3  3  3 | ... |  8  8  8  8
```

Query head Q (1-based) uses kv head ⌊(Q − 1) / 4⌋ + 1, matching the Oracle's `np.repeat(kh, 4, axis=0)` (0-based head h → kv head h // 4). `(Q − 1)` is non-negative, so COBOL's integer-truncating `COMPUTE` divides safely (R5.1).

### Stage_Capture (`cobol/copy/forward-stages.cpy`, `EXTERNAL`)

Holds the current position's layer-0 intermediates (and `final_norm`) so the test-only Stage_Dumper can read them out of `FORWARD`/`ATTENTION` without duplicating the forward logic. `FW-CAPTURE` is a flag the Stage_Dumper sets; when it is `"Y"`, `FORWARD` records each layer-0 stage vector here and `ATTENTION` records the causal scores/probs. Off (the runtime default, since `EXTERNAL` starts zeroed) it costs one flag test per stage and nothing is written, so the runtime path is unaffected.

```cobol
01 FW-STAGES EXTERNAL.
   05 FW-CAPTURE        PIC X.                    *> "Y" enables recording
   05 FW-ST-EMBED       COMP-1 OCCURS 2048 TIMES. *> embeddings (also bit-exact weight row)
   05 FW-ST-ATTN-NORM   COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-WQ          COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-WK          COMP-1 OCCURS 512  TIMES.
   05 FW-ST-WV          COMP-1 OCCURS 512  TIMES.
   05 FW-ST-QROPE       COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-KROPE       COMP-1 OCCURS 512  TIMES.
   05 FW-ST-SCORES      COMP-1 OCCURS 65536 TIMES. *> 32 heads x up to 2048 keys, causal part used
   05 FW-ST-PROBS       COMP-1 OCCURS 65536 TIMES.
   05 FW-ST-CONTEXT     COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-WO          COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-ATTN-RESID  COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-FFN-NORM    COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-W1          COMP-1 OCCURS 8192 TIMES.
   05 FW-ST-W3          COMP-1 OCCURS 8192 TIMES.
   05 FW-ST-SWIGLU      COMP-1 OCCURS 8192 TIMES.
   05 FW-ST-W2          COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-FFN-RESID   COMP-1 OCCURS 2048 TIMES.
   05 FW-ST-FINAL-NORM  COMP-1 OCCURS 2048 TIMES.
```

`logits` are not captured here — they are `FW-TOKEN`'s output parameter. For `attn_scores`/`attn_probs`, `ATTENTION` writes 32 × (p+1) causal entries in head-major, query-fixed, key-ascending order; the Stage_Dumper serializes exactly those p+1-per-head entries at position p.

### Raw_Float32_Dump

A headerless file of contiguous little-endian float32, the format COBOL writes (one `WRITE` of a `COMP-1 OCCURS n` block per Stage, or per-row appends) and `tools/compare_dump.py` reads with `np.fromfile(dtype="<f4")`. Full-tensor stages are `[42, width]` row-major (position p = row p); `attn_scores`/`attn_probs` are the causal triangle Σ_{p=0}^{41}(p+1) = 903 entries per head × 32 heads = 28,896 values, in the Oracle's `[head, query, key]` order restricted to key ≤ query.

### Oracle dump shapes (the comparison targets)

For the 42-position prompt (from `tools/oracle.py`): the 2048-wide stages (`embeddings`, `attn_norm`, `wq`, `q_rope`, `attn_context`, `wo`, `attn_residual`, `ffn_norm`, `w2`, `ffn_residual`, `final_norm`) are `[42, 2048]`; `wk`/`wv`/`k_rope` are `[42, 512]`; `w1`/`w3`/`swiglu` are `[42, 8192]`; `attn_scores`/`attn_probs` are `[32, 42, 42]` (gate compares the causal triangle only); `logits` is `[42, 128256]`.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

The prework classified each acceptance criterion. The per-Stage Oracle comparisons (1.5, 2.6, 3.5, 5.9, 6.4, 8.x, 11.x) and the RoPE table build (2.3, 2.4) are single fixed-input checks over the acceptance prompt and are covered as examples in the Testing Strategy, not as properties (one input, no meaningful variation). The build, FFI, and documentation criteria (7.1, 7.5, 12.x, 13.x) are integration/smoke concerns. The properties below are the universally quantified, input-varying claims each operator must satisfy.

### Property 1: RMSNorm applies one common gain to every element

*For all* input vectors and weight vectors of Hidden_Size float32 elements, and any two indices i and j, the product of output element i, input element j, and weight element j equals the product of output element j, input element i, and weight element i within the documented Comparison_Tolerance (one scalar gain scales every element).

**Validates: Requirements 1.4**

### Property 2: RMSNorm rejects a wrong-length vector without writing output

*For all* lengths that are not Hidden_Size, the RMSNorm_Operator sets the Result_Code to −1, writes no output element, and leaves the provided output vector unchanged.

**Validates: Requirements 1.7**

### Property 3: RoPE preserves each coordinate pair's norm

*For all* head vectors of Head_Dim float32 elements and all positions p in 0…2047, after rotation each pair (element i, element i+32) has the same Euclidean norm as the input pair within the documented Comparison_Tolerance.

**Validates: Requirements 3.1, 3.2, 3.3**

### Property 4: RoPE at position 0 is the identity

*For all* head vectors of Head_Dim float32 elements, rotating at position 0 leaves every element unchanged within the documented Comparison_Tolerance.

**Validates: Requirements 3.4**

### Property 5: RoPE rejects out-of-range positions and uninitialized tables

*For all* positions outside 0…2047, and whenever the RoPE_Tables have not been initialized, the RoPE_Operator sets the Result_Code to −1, writes no rotated output, and leaves the head vector unchanged, returning an error indication that identifies the out-of-range position or the missing tables.

**Validates: Requirements 3.7, 3.8**

### Property 6: The attention softmax is a valid probability distribution

*For all* score sets over 1…P cached keys, the probabilities the Attention_Operator produces are each greater than or equal to 0 and sum to 1 within the documented Comparison_Tolerance; in particular, for a single cached key the probability is 1.

**Validates: Requirements 5.4, 5.8**

### Property 7: The attention softmax is shift invariant

*For all* score sets and any single constant added to every score, the Attention_Operator produces probabilities equal to those of the unshifted scores within the documented Comparison_Tolerance (the consequence of subtracting the maximum before exponentiating).

**Validates: Requirements 5.3, 5.7**

### Property 8: Grouped-query attention uses the correct key/value head

*For all* query heads Q in 1…32, the Attention_Operator computes head Q against the keys and values of key/value head ⌊(Q − 1) / 4⌋ + 1, so query heads 1–4 use kv head 1, 5–8 use kv head 2, and so on through 29–32 using kv head 8.

**Validates: Requirements 5.1**

### Property 9: SwiGLU is elementwise SiLU(gate) × up

*For all* gate vectors and up vectors of Intermediate_Size float32 elements, each output channel i equals SiLU(gate_i) × up_i within the documented Comparison_Tolerance, where SiLU(z) = z × (1 / (1 + exp(−z))); in particular SiLU(0) = 0.

**Validates: Requirements 6.1, 6.2, 6.3**

### Property 10: The KV cache round-trips and resets

*For all* valid layer indices, position indices, and key/value vectors, storing a key and value at (layer, position) and then reading that (layer, position) returns the same vectors; and after a reset, a subsequent read of any previously stored position returns no stored key or value.

**Validates: Requirements 4.2, 4.3, 4.4**

### Property 11: The KV cache rejects out-of-range indices

*For all* store or read requests whose position index is outside 0…2047 or whose layer index is outside 0…15, the KV_Cache sets the Result_Code to −1, stores or returns nothing, and leaves previously stored keys and values unchanged.

**Validates: Requirements 4.6**

### Property 12: The forward pass is deterministic

*For all* token ids, position indices, and KV_Cache contents, two Forward_Pass calls with the same token id, position, cache contents, and OpenBLAS thread setting produce bit-identical logits.

**Validates: Requirements 8.7**

### Property 13: The forward pass rejects invalid inputs and missing preconditions

*For all* token ids outside 0…Vocab_Size − 1, all position indices outside 0…2047, and all calls made before a successful Weight_Loader load and a successful RoPE_Init, the Forward_Pass sets the Result_Code to −1, produces no logits, and leaves the KV_Cache unchanged.

**Validates: Requirements 8.6, 8.8, 8.9**

## Error Handling

Every operator fails closed: it validates first, signals failure through `RETURN-CODE` = −1, and leaves its outputs and any shared state in a defined, unchanged condition (the M2/M3 contract).

- **RMSNorm** (R1.7): a length other than Hidden_Size returns −1 with the output vector untouched; no partial write.
- **RoPE_Init** (R2.7): invoked before a successful load, it returns −1, writes no table, and leaves `RP-READY` not-ready, so the tables are never half-built. It calls `WL-HEADER-SCALARS` first and treats that entry's −1 as "no load".
- **RoPE_Operator** (R3.7, R3.8): a position outside 0…2047 or an uninitialized table (`RP-READY` ≠ `"Y"`) returns −1 with the head vector unchanged and an error indication naming the out-of-range position or the missing tables.
- **KV_Cache** (R4.6): an out-of-range layer or position returns −1, stores or returns nothing, and leaves prior contents and `KV-SEQ-LEN` unchanged. A read of a position not yet stored (≥ `KV-SEQ-LEN`) returns −1 with NULL pointers, so a stale read after a reset cannot surface a previous sequence's data (R4.4).
- **Forward_Pass** (R8.6, R8.8, R8.9): a missing load or RoPE init, a position outside 0…2047, or a token id outside 0…128255 returns −1 before any state change — no logits, KV_Cache untouched. Each precondition and bound is checked before the embedding lookup, so a rejected call performs no `KV-STORE`.
- **Stage_Dumper** (R9.8): a dump that cannot be created or written stops the dumper before any further dump, reports the failing Stage, and exits non-zero.
- **Per-operator drivers** (R10.3, R10.6): a failing numeric case prints a per-case diagnostic with observed and expected values and exits non-zero without the pass line; an unavailable reference reports that and exits non-zero.
- **M5_Gate** (R11.5, R11.6): any Stage mismatch or final-argmax failure reports the earliest failing Stage first with the largest absolute difference, the largest relative difference, and the location, and exits non-zero while leaving the Oracle and COBOL dumps unmodified; a missing dump or a shape/element-count mismatch reports that Stage and exits non-zero without attempting its element-wise compare. No tolerance is loosened and the fixture is never edited to pass (R12.3).
- **Build** (R13.1, R13.4): a `cobc` failure or an FFI_Audit finding prints diagnostics, produces no stale binary and no `build/cobotron`, and exits non-zero.

A discrepancy with the Oracle is always treated as a COBOL defect to fix, with the Oracle and the Hugging Face reference correct until proven otherwise with recorded evidence; the earliest failing Stage is fixed first, since later stages inherit its error (R12.3, `workflow.md`).

## Testing Strategy

**Dual approach.** Property-based tests cover the universal operator properties; example and integration tests cover the fixed-input gate, the per-operator reference comparisons, and the build. PBT fits here because RMSNorm, RoPE, the softmax, GQA, SwiGLU and the KV cache are pure or near-pure functions over large structured input spaces (float32 vectors, positions, head indices); the layer-0 Stage parity and the final-argmax gate are single fixed inputs (the 42-token acceptance prompt) and are examples.

**Library and configuration.** Property tests use `hypothesis` (pinned in `requirements.lock`), driving the COBOL operators through `build/forward-harness` the way the M2/M3 harnesses and the M4 `tok-cli` are driven: the Python test writes generated inputs to a file, runs the harness, and checks its output. Each property test runs a minimum of 100 iterations in the full profile and is tagged with a comment referencing its design property, format **Feature: m5-forward-pass, Property {number}: {property_text}**. Each property maps to exactly one property-based test.

**Two profiles** (`workflow.md`, R13.8): a fast profile (~50 examples) runs per task via `COBOTRON_PBT=fast`; the full profile (≥100 examples) runs at the `test-m5` checkpoint and the final gate. The references the property tests compare against (RMSNorm, RoPE, softmax, SwiGLU) are computed in Python with the Oracle's float32 math or in the property itself (norms, sums, shift invariance need no external reference).

**Transcendental-function cost (gate vs per task).** The `FUNCTION EXP`/`COS`/`SIN` intrinsics are slow in GnuCOBOL 3.1.2 (see the transcendental-function decision in Design Decisions), so the full 42-position M5_Gate takes ~6–9 minutes and is run only at the `test-m5` checkpoint and the final gate, matching the workflow's checkpoint-only rule for full runs. Every per-operator driver and single-position per-task test uses one row or one position and finishes well under the one-minute budget: RMSNorm and single-head attention sub-second, FFN (one 8192-channel row) ~0.4 s, a one-token forward ~17 s (the ~10 s RoPE table build plus ~6.5 s of SiLU exp). Only the full gate costs minutes.

**Property tests** (one per property):

| Property | Driver | Generates | Oracle / check |
| --- | --- | --- | --- |
| P1 RMSNorm common gain | `test_rmsnorm_prop.py` + harness | random 2048 input and weight vectors, random i, j | cross-index identity |
| P2 RMSNorm length reject | `test_rmsnorm_prop.py` | random lengths ≠ 2048 | RC −1, output unchanged |
| P3 RoPE pair norm | `test_rope_prop.py` + harness | random 64-vectors, random positions | per-pair norm equality |
| P4 RoPE pos-0 identity | `test_rope_prop.py` | random 64-vectors at position 0 | output == input |
| P5 RoPE reject | `test_rope_prop.py` | out-of-range positions; uninitialized tables | RC −1, head unchanged |
| P6 softmax distribution | `test_attention_prop.py` + harness | random scores over 1…P keys (incl. P=1) | ≥ 0, Σ = 1 |
| P7 softmax shift | `test_attention_prop.py` | random scores + a random constant | probs equal |
| P8 GQA mapping | `test_attention_prop.py` | caches with distinguishable kv-head values | context from kv head (Q−1)/4+1 |
| P9 SwiGLU | `test_ffn_prop.py` + harness | random 8192 gate/up vectors (incl. zeros) | SiLU(gate)·up, SiLU(0)=0 |
| P10 KV round-trip/reset | `test_kv_cache_prop.py` + harness | random (L, p, key, val); reset | read returns stored; reset clears |
| P11 KV reject | `test_kv_cache_prop.py` | out-of-range L/p | RC −1, contents intact |
| P12 forward determinism | `test_forward_determinism.py` | random token/position/cache states | bit-identical logits |
| P13 forward reject | `test_forward_determinism.py` | out-of-range token/position; missing preconditions | RC −1, no logits, KV unchanged |

**Example and integration tests:**

- **Per-operator drivers** (R10): `build/test-rmsnorm`, `build/test-rope`, `build/test-attention`, `build/test-ffn` each compare the operator's output on the smallest input (one head/position/layer) against a dedicated `tools/oracle.py` reference and the matching Oracle stage, print `<NAME> TESTS: all passed`, and finish under 60 s.
- **M5_Gate** (R11): `tools/m5_gate.py` produces the Oracle dumps, runs `build/forward-dump` over the 42 ids, compares every layer-0 Stage plus `final_norm` and `logits` under the recorded per-Stage tolerances (embeddings zero-tolerance, causal-only for scores/probs), and asserts the final-position argmax equals 791 — the binding gate.
- **Stage-set and format checks** (R9): assert exactly 20 dumps with the Stage_Names, each a contiguous little-endian float32 file whose byte length is 4 × the Oracle element count, and the attn_scores/attn_probs triangle in the Oracle element order.
- **Comparison agreement** (R12.6): reuse the M3 `compare_dump.py` allclose-agreement property, so the gate's pass/fail matches `np.allclose(cobol, oracle, rtol, atol)` exactly.
- **FFI_Audit** (R13.3, R13.4): the existing `test-ffi-audit` confirms no C source and that every library call lives in `blas.cob`/`platform.cob`; the seven new programs add only uppercase-program-id `CALL`s, so the audit stays green.
- **Build no-op / incremental** (R13.6, R13.7): touching one operator source rebuilds only the binaries that link it; a second `make test-m5` with nothing changed does zero compile/link steps.

**Property-based test configuration.** Each correctness property is implemented by a single property-based test, minimum 100 iterations in the full profile, tagged as above. Unit and example tests cover the fixed acceptance-prompt stages, the argmax gate, the driver protocols, and the error paths; property tests cover the universal operator behaviors over randomized inputs. Neither set widens a tolerance or edits a fixture to pass (R12.3).

**Per-Stage tolerances (Testing_Doc, `docs/testing.md`).** The gate and the per-operator drivers use `np.allclose(cobol, oracle, rtol, atol)`: a Stage passes iff, for every element, |cobol − oracle| ≤ atol + rtol·|oracle| (R12.6). Each atol follows the project's established per-accumulation-step budget of 1e-6 (the M3 query-projection gate used atol = 2048·1e-6 for a 2048-long dot product), scaled by the accumulation length K that drives each element; rtol is 1e-4 for reduction-dominated stages and 1e-3 for the exponential/normalization stages. The values below are the starting bounds derived from numerical structure; the task that establishes each comparison records the measured max abs/rel diff and sets the recorded tolerance to that measurement with a small margin, never looser than the structure requires and never widened to make a comparison pass (R12.1, R12.2, R12.4).

| Stage | accum. length K | rtol | atol | reason |
| --- | --- | --- | --- | --- |
| embeddings | 0 | 0 | 0 | copied bit-for-bit from the float32 weights; no arithmetic (R11.3) |
| attn_norm, ffn_norm, final_norm | 2048 (→ 1 gain) | 1e-4 | 1e-5 | the 2048-element reduction feeds one shared gain; each output is input×gain×weight, ~1 float32 rounding over an O(1) magnitude; COBOL's double sum-of-squares is at least as accurate as the Oracle's float32 mean |
| wq, wk, wv, wo | 2048 | 1e-4 | 2.0e-3 | each element is a 2048-long dot product; atol = K·1e-6 |
| q_rope, k_rope | 2048 (+rotation) | 1e-4 | 2.0e-3 | a 2-term rotation of the wq/wk outputs; inherits their 2048-dot error plus one cos/sin multiply |
| attn_scores | 64 (over 2048-dot inputs) | 1e-3 | 2.0e-3 | 64-long dot of RoPE'd q,k × 0.125; inherits the input error; compared on the causal part only |
| attn_probs | ≤ P | 1e-3 | 1e-4 | softmax over ≤ P keys; exp and normalization amplify relative error but bound outputs to [0,1]; causal part only |
| attn_context | ≤ P (over 2048-dot values) | 1e-4 | 2.0e-3 | probability-weighted sum of ≤ P value vectors (each a 2048-dot wv output) |
| w1, w3 | 2048 | 1e-4 | 2.0e-3 | 2048-long dot products from ffn_norm |
| swiglu | 2048 (+sigmoid) | 1e-4 | 2.0e-3 | elementwise SiLU(w1)·w3; inherits the 2048-dot error of w1/w3 plus the sigmoid |
| w2 | 8192 | 1e-4 | 8.2e-3 | 8192-long dot product (the down projection) |
| attn_residual, ffn_residual | 2048 | 1e-4 | 2.0e-3 | a residual plus a 2048-dot projection output |
| logits | 2048 | 1e-4 | 2.0e-3 | 128256 independent 2048-long dot products; the argmax is the binding check |

## Design Decisions and Rationale

- **One stateful KV_Cache sub-program, pointers handed out for reads.** The cache is 128 MiB (keys + values for 16 layers × 2048 positions × 512 elements). Holding it in one non-`INITIAL` program keeps it out of every caller's storage, gives bounds-checked store/read/reset operations a natural home, and lets `KV-READ` return a pointer into the program's stable static storage so `ATTENTION` reads a 512-float row with no copy — the same pointer-into-stable-storage idiom the Weight_Loader uses for tensors. *Trade-off:* the returned pointers are valid only while the run unit lives and the sequence is not reset, which M5's single-process gate satisfies; this is simpler than a copy-out interface and avoids copying hundreds of 512-float rows per attention call.

- **RoPE_Tables in `EXTERNAL` copybook storage, not passed per call.** `ROPE-INIT` and `ROPE` share the `RP-` prefix and both index the tables directly on every head rotation. `EXTERNAL` storage (the M4 shared-state idiom) gives one allocation both programs read without a per-element `CALL`, and the `RP-READY` flag — which `EXTERNAL` items can only gain by explicit assignment, never a `VALUE` clause — makes a pre-init call fail cleanly. *Trade-off:* module-global data rather than an argument, accepted because the tables are read-only after init and the flag guards premature use.

- **The header scalars come from the validated header, through one additive loader entry.** `WL-HEADER-SCALARS` reads the RoPE parameters and RMSNorm epsilon from the fields the M3 loader already validated (the architecture check compares them bit-for-bit against `tools/constants.py`), so the forward pass has a single source of truth and `RN-NORM`/`ROPE-INIT` never hard-code a constant. The entry is purely additive — the three M3 entries and their records are unchanged, so the M3 suite stays green.

- **Single-token causal forward, dumped position by position.** Processing one token at one position with a growing KV_Cache is the shape M6's generation loop needs, and it reproduces the Oracle's batched row p exactly because the only cross-position computation (attention) is causal. The Stage_Dumper therefore stacks 42 single-token calls into the Oracle's `[42, width]` dumps and writes only the causal triangle for scores/probs, which is precisely what the single-token path computes. *Trade-off:* a test-only Stage_Capture buffer in `FORWARD`/`ATTENTION`, gated by a flag that is off in the runtime, so the production path pays only one flag test per stage.

- **Matrix products only through `BL-GEMV`; everything else in COBOL.** The seven projections and the tied-embedding logits are the only operations delegated, each a row-major `y = W x` via the transpose trick, with the weight passed as a loader pointer (no copy). RMSNorm, RoPE, the softmax and weighted sums, SiLU and the residual adds are all COBOL, keeping the model math in COBOL (the roadmap rule) and the FFI_Audit green with no new exceptions.

- **Double-precision accumulation where it matters, float32 at the Oracle's rounding points.** Sum-of-squares, inverse frequencies, angles, dot products, and softmax sums accumulate in `COMP-2`; results round to `COMP-1` where the Oracle rounds to float32. Double accumulation is at least as accurate as the Oracle's float32 reductions, so COBOL agrees with the Oracle within tolerances derived from the accumulation length — not from fitting the measured gap.

- **Structure-derived tolerances, recorded and never widened.** Each per-Stage bound follows the accumulation length driving its elements (atol = K·1e-6, the M3 convention) with rtol by stage type; the establishing task records the measured max diff with a small margin in `docs/testing.md`. A later disagreement is a COBOL defect to fix with the Oracle taken as correct, fixing the earliest failing stage first — never a tolerance to loosen or a fixture to edit.

- **Transcendental functions: cost and decision.** The softmax and SiLU use `FUNCTION EXP`, and the RoPE table build uses `FUNCTION COS`/`FUNCTION SIN`; these intrinsics are slow in GnuCOBOL 3.1.2.

  *Measured* on the target box (GnuCOBOL 3.1.2, Ubuntu 24.04, 12 cores) by a ~1e5–1e6-iteration loop over `COMP-2` arguments, with the empty baseline loop subtracted, compiled `cobc -x -free -fstatic-call` and wall-timed: one `FUNCTION EXP` costs about 40 to 55 µs per call (~50 µs steady state), `FUNCTION COS` and `FUNCTION SIN` about 75 µs each, against about 1 µs for a plain `COMP-2` add or multiply. A libm double `exp` would be tens of nanoseconds, so ~50 µs is ~1000× slower: GnuCOBOL 3.1.2 evaluates these intrinsics in its arbitrary-precision decimal engine, not through libm, and passing a `COMP-2` argument does not route the call to libm.

  *Full-gate cost* (the 42-position acceptance run): SiLU is Layer_Count 16 × Intermediate_Size 8192 × 42 positions = 5,505,024 `FUNCTION EXP` ≈ 4.6 to 5 min at ~50 µs; the softmax is Σ_{p=0..41}(p+1) = 903 keys × 32 query heads × 16 layers = 462,336 `FUNCTION EXP` ≈ 23 s; the RoPE table build is 2048 positions × 32 pairs × 2 (cos and sin) = 131,072 trig calls ≈ 10 s, computed once per run. The seven projections and the tied-embedding logits run in OpenBLAS (fast), and the remaining COBOL elementwise math is small next to exp. Total full-gate wall time is in the high single-digit minutes (~6 to 9 min), a checkpoint/gate cost the workflow confines to the M5 checkpoint and the final gate; the per-task budget is covered in the Testing Strategy.

  *Decision:* M5 keeps `FUNCTION EXP`, `FUNCTION COS`, and `FUNCTION SIN` exactly, despite the cost, because M5 is the correctness milestone and its goal is stage-for-stage numeric parity with the Oracle. A polynomial or table approximation of exp is itself an approximation that could shift values outside the documented per-Stage tolerances, and that risk must not be mixed into the correctness milestone. *Accepted consequence:* the full M5_Gate takes ~6 to 9 minutes, acceptable as a checkpoint-only cost under the workflow rule that full runs happen only at checkpoints and the final gate.

  *Deferred to M7:* performance work (M7) will replace `FUNCTION EXP` with a fast implementation (for example a libm `exp` called through the Platform_Wrapper, or a vetted polynomial/table) and may likewise precompute or speed up the RoPE table build, then re-run the M5_Gate to confirm every Stage still holds its documented tolerance and the final argmax is still 791. The fast exp is introduced only after M5 has established this exact-intrinsic baseline, so M7 can prove the fast version against it.

- **A minimal `build/cobotron` main now, the generation CLI in M6.** R13.2 requires `build/cobotron` to link all seven runtime programs, but the command line is M6. M5 adds a thin `cobol/cobotron.cob` (program-id `COBOTRON`) whose body is a placeholder (a run unit needs exactly one primary program with a main entry; the operators are sub-programs reached by `CALL`), so the seven programs link and are proven to combine cleanly; M6 replaces the placeholder with the generation loop. *Trade-off:* one small runtime file ahead of its full use, accepted to satisfy the link contract without pre-building the CLI.

- **Object-module compilation for incremental builds.** The seven operators are shared across the per-operator drivers, the Stage_Dumper, and `build/cobotron`. Compiling each runtime program once to `build/obj/<name>.o` (`cobc -c -free -fstatic-call -I cobol/copy`) and linking binaries from the objects means a change to one operator recompiles only that object and relinks only the binaries that use it (R13.6, R13.7, and the workflow's "recompile only the changed program" rule), rather than recompiling every source of every affected binary. The final link keeps the temp-name-then-rename discipline so a failed link leaves no stale binary.
