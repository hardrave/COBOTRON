# FFN SwiGLU EXP-overflow Bugfix Design

## Overview

The temperature decode path aborts inside `FFN` because `cobol/ffn.cob`'s
SwiGLU activation calls GnuCOBOL's intrinsic `FUNCTION EXP` on
`FN-NEG = 0 - gate`, and GnuCOBOL 3.1.2 cannot evaluate `FUNCTION EXP` safely
for a large-magnitude argument. The fix bounds the argument: for gate values
whose `-gate` falls outside the float32 `exp`-safe range, the correct float32
result is a *saturated* SiLU (`0` on the overflow side, `gate` on the underflow
side), which the fix produces directly without calling `FUNCTION EXP`. For every
gate value inside the safe range, the existing arithmetic is kept verbatim, so
output is bit-identical there and the greedy acceptance run is unaffected.

The change is confined to the per-channel loop of the `FN-SWIGLU` entry in
`cobol/ffn.cob` and one named constant; no other program, copybook, or interface
changes. The model work stays in COBOL (no new library calls, no C source), so
the FFI audit is unaffected.

The bug was reproduced and the fix validated with throwaway probes that drive
the real `FN-SWIGLU` on constructed gate/up vectors (no model run). The same
cheap path, the `ffn` mode of `tests/cobol/forward-harness.cob` (which fills
`FN-GATE`/`FN-UP` from a binary record and calls `FN-SWIGLU` with no weight
load), is what the exploration and preservation tests drive.

## Glossary

- **Bug_Condition (C)**: a SwiGLU input where at least one gate channel pushes `FUNCTION EXP(-gate)` outside the range GnuCOBOL 3.1.2 evaluates safely and correctly, i.e. `-gate > LN_FLT_MAX` (overflow side) or `-gate < -LN_FLT_MAX` far enough to crash (underflow side, large positive gate).
- **Property (P)**: the fixed `FN-SWIGLU` produces, for every channel, the numpy/transformers float32 value `SiLU(gate) * up`, and the process does not abort.
- **Preservation**: for every gate channel inside the `exp`-safe range (`|-gate| <= LN_FLT_MAX`), the fixed code computes the identical float32 statements as the original, so those channels are bit-identical, the greedy acceptance ids are unchanged, and the M5 SwiGLU tests still match the Oracle within tolerance.
- **FN-SWIGLU**: the `ENTRY "FN-SWIGLU"` in `cobol/ffn.cob` (program-id `FFN`, prefix `FN-`). For each of the 8192 channels it computes `out[i] = SiLU(gate[i]) * up[i]` with `SiLU(z) = z * (1 / (1 + exp(-z)))`, each sub-step rounded through a COMP-1 (float32). It is the only computational entry in the program.
- **LN_FLT_MAX**: `ln(FLT_MAX) = ln(3.4028235e38) ≈ 88.72284`, the largest argument for which float32 `expf` is finite. For `x > LN_FLT_MAX`, `expf(x) = +inf`; for `x < -LN_FLT_MAX`, `expf(x)` rounds to `0` in float32.
- **SiLU / sigmoid saturation**: the numpy reference `SiLU(gate) = gate * (1/(1+expf(-gate)))`. For `gate <= -LN_FLT_MAX`, `expf(-gate) = +inf`, sigmoid `= 0`, so `SiLU = 0`. For `gate >= +LN_FLT_MAX`, `expf(-gate) = 0`, sigmoid `= 1`, so `SiLU = gate`.
- **Oracle**: the numpy float32 reference (`tools/oracle.py`), authoritative for correctness; the SwiGLU reference is `silu(w1 row) * w3 row`, compared under `rtol=1e-3, atol=0.002048` (`docs/testing.md`), never widened.
- **forward-harness `ffn` mode**: `build/forward-harness` reading a binary record, filling `FN-GATE(1..2048)` / `FN-UP(1..2048)`, zeroing the rest, calling `FN-SWIGLU(8192)`, and writing the Result_Code and the first 2048 outputs. The cheap, model-free vehicle the SwiGLU property tests already use.

## Bug Details

### Bug Condition

The bug manifests when the SwiGLU activation evaluates a gate channel whose
`FUNCTION EXP(-gate)` argument is outside the float32-safe range. GnuCOBOL
3.1.2's intrinsic `FUNCTION EXP` routes through arbitrary-precision decimal and,
for a large-magnitude argument, attempts an unbounded allocation; it then either
aborts with `signal SIGFPE` or exhausts memory and corrupts the heap, rather than
returning a finite float or a clean error. A moderately out-of-range argument
does not crash but returns a value (`INF`, `0`, or `-1`) that, pushed through the
subsequent `COMPUTE`, yields a wrong SiLU.

**Formal Specification:**
```
FUNCTION isBugCondition(gate, up)
  INPUT:  gate, up : float32[8192]   (the FN-SWIGLU inputs)
  OUTPUT: boolean
  CONST   LN_FLT_MAX = 88.72284      (ln of the float32 maximum)

  FOR i IN 0 .. 8191 DO
    arg := 0 - gate[i]               // the FUNCTION EXP argument FN-NEG
    IF arg > LN_FLT_MAX  OR  arg < -LN_FLT_MAX THEN
      RETURN true                    // EXP called outside its safe/correct range
    END IF
  END FOR
  RETURN false
END FUNCTION
```

### Examples

Observed on GnuCOBOL 3.1.2 driving the real `FN-SWIGLU` (up = 1, so out =
SiLU(gate)):

- `gate = -1e12`  -> **process abort**, `fatal arithmetic error (signal SIGFPE)`, traceback `Last statement of FFN unknown`. Expected: `out = 0` (reference SiLU saturates to 0).
- large-magnitude finite gate of either sign (full float32 exponent sweep) -> **process abort**, `libcob: error: unable to allocate memory` + `double free or corruption`. Expected: finite reference SiLU, no abort.
- `gate = -100`  -> no abort but `out = -100` (silent). Expected: `out ≈ 0` (reference SiLU saturates to 0 once `expf(100) = inf`). Current error ≈ 100, far beyond `atol = 0.002048`.
- `gate = -1.0`  -> `out = -0.26894143` (correct, within the safe range; unchanged by the fix).
- `gate = 2.0`   -> `out = 1.7615941` (correct, within the safe range; unchanged by the fix).
- `gate = -88.0` -> `out ≈ 0` via the EXP path (`-gate = 88 < LN_FLT_MAX`, safe; unchanged by the fix).

## Expected Behavior

### Preservation Requirements

**Unchanged Behaviors:**
- Every gate channel with `|-gate| <= LN_FLT_MAX` is computed by the identical float32 `COMPUTE` statements as today, so those channels are bit-identical before and after the fix.
- The greedy acceptance run emits the exact fixture ids `[791, 6864, 315, 28702, 374, 73276, 13]` and streams "The capital of Poland is Warsaw." (greedy gate channels all fall in the safe range, so the greedy forward pass is byte-for-byte unchanged).
- The M5 SwiGLU per-operator gate (`test-ffn`) and the SwiGLU property test (`test_ffn_prop`) continue to match the Oracle `swiglu` reference within `rtol=1e-3, atol=0.002048`.
- `FN-SWIGLU` with a length other than 8192 still returns `-1` and leaves the output untouched.

**Scope:**
All gate channels inside the `exp`-safe range are completely unaffected by this
fix. The fix only adds behavior for channels whose `FUNCTION EXP` argument is out
of the safe range, where the current code either crashes or returns a wrong
value; for those channels the fix produces the reference's saturated float32
value. The fix touches only the per-channel loop in `FN-SWIGLU`; the length
check, the Result_Code contract, the entry signature, and all callers are
unchanged.

**Note:** the exact correct behavior for the buggy channels is defined in the
Correctness Properties (Property 1); this section records what must not change.

## Hypothesized Root Cause

The hypothesis in the task framing was that `FUNCTION EXP` of a large *positive*
argument raises a fatal arithmetic error. Investigation **refined** it: the
problem is broader and the mechanism is different from a clean error. The
confirmed root cause (reproduced with throwaway probes, no model run) is:

1. **`FUNCTION EXP` is unsafe for large-magnitude arguments in GnuCOBOL 3.1.2.**
   The intrinsic routes through arbitrary-precision decimal. For a
   large-magnitude argument it attempts an unbounded allocation, then aborts:
   `FUNCTION EXP(1e12)` raises `signal SIGFPE`; large finite magnitudes of either
   sign raise `libcob: error: unable to allocate memory` with `double free`
   (SIGABRT). It is *not* a graceful overflow: for smaller-but-still-out-of-range
   arguments it silently returns garbage (`EXP(1e5) = -1`) or `0`/`INF`.

2. **`FN-SWIGLU` feeds `FUNCTION EXP` the value `FN-NEG = 0 - gate`.** A gate
   channel of large magnitude (either sign) therefore hands `FUNCTION EXP` a
   large-magnitude argument and triggers the abort. The crash is inside `FFN`,
   called from `FORWARD`, called from `COBOTRON`, exactly as observed.

3. **Why temperature and not greedy.** Greedy's tokens keep every gate channel
   in the normal range, so `FUNCTION EXP` always gets a safe argument (confirmed:
   the greedy acceptance run and `test-ffn` pass). A temperature-sampled
   low-probability token produces, through the 16-layer residual stream and the
   `w1` projection, at least one gate channel of large magnitude, which reaches
   the unsafe argument. The Sampler is correct; it only exposes the latent FFN
   defect.

4. **Secondary silent defect, same origin.** For `-gate` in roughly
   `88.72 .. 709`, `FUNCTION EXP` returns IEEE `INF`, but
   `COMPUTE FN-DEN = 1 + FN-EXP` routes the COMP-1 `INF` through decimal, which
   collapses it to `0`, giving `FN-DEN = 1`, `FN-SIG = 1`, `SiLU = gate`. The
   reference gives `SiLU ≈ 0` there. This is a wrong result (not a crash) and the
   same fix removes it, because those channels are now handled by the saturation
   branch.

Refuted sub-hypotheses, with evidence: `FUNCTION EXP` overflow by itself does not
abort (`EXP(100) = INF`, `EXP(710) = 0`, no crash); non-finite gate values do not
abort the current `FN-SWIGLU` (true IEEE `+INF`/`-INF`/`NaN` gate channels all
return `0`, rc 0); and OpenBLAS does not unmask FP traps (a `BL-GEMV` call
followed by an overflowing `FN-SWIGLU` does not abort). The crash is specifically
large-magnitude *finite* gate reaching `FUNCTION EXP`.

## Correctness Properties

Property 1: Bug Condition - SwiGLU is finite and reference-correct for large gate

_For any_ SwiGLU input where the bug condition holds (some gate channel has
`|-gate| > LN_FLT_MAX`, `isBugCondition` returns true), the fixed `FN-SWIGLU`
SHALL return Result_Code 0 without aborting and SHALL produce, for every channel,
the numpy/transformers float32 value `SiLU(gate) * up` (which saturates to `0`
for `gate <= -LN_FLT_MAX` and to `gate * up` for `gate >= +LN_FLT_MAX`).

**Validates: Requirements 2.1, 2.2, 2.3, 2.4**

Property 2: Preservation - safe-range channels are bit-identical

_For any_ SwiGLU input where the bug condition does NOT hold (every gate channel
has `|-gate| <= LN_FLT_MAX`, `isBugCondition` returns false), the fixed
`FN-SWIGLU` SHALL produce the same float32 result as the original function for
every channel, preserving the greedy acceptance ids and the Oracle `swiglu`
agreement within the recorded tolerance.

**Validates: Requirements 3.1, 3.2, 3.3, 3.4**

## Fix Implementation

### Changes Required

**File**: `cobol/ffn.cob`

**Function**: the `ENTRY "FN-SWIGLU"` per-channel loop.

**Specific Changes**:

1. **Add a saturation constant.** Add one `78`-level compile-time constant in
   WORKING-STORAGE (a `78` level is a named literal, substituted at every use,
   not a data item):
   ```cobol
   78  FN-EXP-MAX  VALUE 88.72284.   *> ln(FLT_MAX); expf is finite only for |x| <= this
   ```

2. **Guard the `FUNCTION EXP` argument with a three-way branch.** Replace the
   per-channel body so `FUNCTION EXP` is only ever called with an in-range
   argument, and the two out-of-range cases produce the reference's saturated
   value directly:
   ```cobol
   PERFORM VARYING FN-I FROM 1 BY 1 UNTIL FN-I > 8192
       COMPUTE FN-NEG = 0 - FN-GATE-EL (FN-I)
       IF FN-NEG > FN-EXP-MAX
           *> exp(-gate) overflows float32 -> sigmoid = 0 -> SiLU = 0,
           *> matching numpy; also avoids FUNCTION EXP of a large argument,
           *> which GnuCOBOL 3.1.2 evaluates unsafely (SIGFPE / OOM).
           MOVE 0 TO FN-OUT-EL (FN-I)
       ELSE
           IF FN-NEG < -FN-EXP-MAX
               *> exp(-gate) underflows to 0 -> sigmoid = 1 -> SiLU = gate.
               COMPUTE FN-OUT-EL (FN-I) =
                   FN-GATE-EL (FN-I) * FN-UP-EL (FN-I)
           ELSE
               *> in-range: unchanged from the original, bit-identical.
               COMPUTE FN-EXP = FUNCTION EXP (FN-NEG)
               COMPUTE FN-DEN = 1 + FN-EXP
               COMPUTE FN-SIG = 1 / FN-DEN
               COMPUTE FN-SILU = FN-GATE-EL (FN-I) * FN-SIG
               COMPUTE FN-OUT-EL (FN-I) = FN-SILU * FN-UP-EL (FN-I)
           END-IF
       END-IF
   END-PERFORM
   ```
   The `ELSE` (in-range) branch is the original five `COMPUTE` statements
   verbatim, so every safe-range channel is bit-identical. The length check, the
   `-1`/`0` Result_Code contract, the entry signature, and `FORWARD`'s call site
   are all unchanged. No new `CALL`, no new library, no C source.

3. **Update documentation in the same task.** Update the `cobol/ffn.cob` header
   comment block (which documents the SiLU sequence) to describe the saturation
   guard and why it is required, and add one line to `docs/testing.md` noting that
   the SwiGLU activation saturates at `±ln(FLT_MAX)` to match numpy's float32
   `exp` saturation and to avoid GnuCOBOL's unsafe `FUNCTION EXP` on large
   arguments. (The project rule: documentation changes in the task that changes
   behavior.)

### Why this matches the reference exactly

The numpy reference computes `SiLU(gate) = gate * (1/(1+expf(-gate)))` in
float32. For `-gate > ln(FLT_MAX)`, `expf(-gate) = +inf`, so `1/(1+inf) = 0` and
`SiLU = 0` exactly; the fix's first branch returns `0`. For `-gate < -ln(FLT_MAX)`
(gate large positive), `expf(-gate)` rounds to `0`, so the float32 sigmoid is
exactly `1.0` and `SiLU = gate`; the fix's second branch returns `gate * up`. For
all other channels, both the reference and the fix use the same `exp(-gate)`
computation. Throwaway verification: the guarded `FN-SWIGLU` returns
`SiLU(2)=1.7615941`, `SiLU(-1)=-0.26894143`, `SiLU(-100)=0`, `SiLU(-1e6)=0`, and
survives a full 1024-pattern float32 exponent sweep (both signs, specials) with
no abort.

## Testing Strategy

### Validation Approach

Two phases: first surface the abort on the UNFIXED code with a cheap,
constructed-input exploration test, then verify the fix makes that test pass and
leaves the safe range unchanged. All per-task tests drive the model-free
`forward-harness` `ffn` mode, so each runs in well under a minute; the one model
run (`make test-m6`, ~25 min on this pre-M7 host) happens only at the final
checkpoint. Property tests use the project's existing Hypothesis harness
(`COBOTRON_PBT` fast/full), driven over the binary `ffn` record exactly as
`test_ffn_prop.py` already does. Correctness is numeric: the numpy reference is
authoritative and the recorded SwiGLU tolerance is never widened.

### Exploratory Bug Condition Checking

**Goal**: Surface the abort BEFORE implementing the fix, and confirm the root
cause (a large-magnitude gate channel aborts `FN-SWIGLU` via `FUNCTION EXP`).

**Test Plan**: Drive `build/forward-harness` `ffn` mode (built from the UNFIXED
`cobol/ffn.cob`) with a gate vector whose channel 0 holds a large-magnitude
value and `up` arbitrary. On the unfixed binary the harness subprocess aborts
(non-zero exit / SIGFPE / SIGABRT), which the Python driver observes as a failed
run. The test asserts the expected behavior (Result_Code 0 and output equal to
the numpy `SiLU(gate)*up` reference), so it FAILS on the unfixed code, proving
the bug.

**Scoped PBT Approach**: the bug is deterministic in the gate value, so the
property is scoped to concrete confirmed-failing cases: `gate[0] = -1e12`
(reproduces the exact `signal SIGFPE` / `Last statement of FFN unknown`
signature) plus a small set of large magnitudes of both signs (e.g. `±1e12`,
`±1e20`, and a value near `FLT_MAX`), each with representative `up` values.

**Expected Counterexamples**:
- `forward-harness` aborts (exit 134 SIGABRT, or 136/SIGFPE) instead of returning a record; the Python helper raises because the subprocess exited non-zero.
- Confirms the root cause: `FN-SWIGLU` -> `FUNCTION EXP(-gate)` with a large-magnitude argument.

### Fix Checking

**Goal**: For all inputs where the bug condition holds, the fixed `FN-SWIGLU`
produces the reference value and does not abort.

**Pseudocode:**
```
FOR ALL input WHERE isBugCondition(input) DO
  (status, out) := forward_harness_ffn(input.gate, input.up)   // fixed binary
  ASSERT status == 0
  ASSERT out ~= numpy_silu_mul(input.gate, input.up)  within (rtol=1e-3, atol=0.002048)
  ASSERT out[saturated channels] is exactly 0 (gate below) or gate*up (gate above)
END FOR
```

### Preservation Checking

**Goal**: For all inputs where the bug condition does NOT hold, the fixed
`FN-SWIGLU` produces the same result as the original.

**Pseudocode:**
```
FOR ALL input WHERE NOT isBugCondition(input) DO
  ASSERT forward_harness_ffn_fixed(input) == forward_harness_ffn_original(input)
END FOR
```

**Testing Approach**: Property-based testing over the safe range (`|gate|`
bounded well inside `ln(FLT_MAX)`, e.g. `[-80, 80]`, including exact zeros and
negatives). It generates many cases automatically and catches any accidental
change to the in-range path. Observation-first: the safe-range outputs are
observed on the UNFIXED binary first (where they already match the Oracle, since
`test_ffn_prop` passes), and the test asserts those same outputs.

**Test Cases**:
1. **Safe-range equality**: random gate/up in `[-80, 80]` -> fixed output equals the numpy `SiLU(gate)*up` reference within tolerance (passes on unfixed and after fix).
2. **Exact SiLU(0)**: zero gate channels -> output exactly `0` (passes on unfixed and after fix).
3. **Greedy acceptance ids**: the M6 greedy run still emits `[791, 6864, 315, 28702, 374, 73276, 13]` (the M6 gate, final checkpoint).
4. **Length reject**: `FN-SWIGLU` with length `!= 8192` still returns `-1` with output untouched (covered by the existing `test-ffn` / `test_ffn_prop` contract).

### Unit Tests

- The existing `tests/cobol/test-ffn.cob` (`make test-ffn`) reconstructs the Oracle layer-0 `swiglu` row for token 128000 and compares within tolerance; its gate values are in the safe range, so it must stay green unchanged (regression guard for 3.3).

### Property-Based Tests

- Exploration driver (new, `tests/python/test_ffn_exp_overflow.py`): Property 1, the large-magnitude cases above. Fails on unfixed, passes after fix.
- Preservation driver (new, `tests/python/test_ffn_preserve.py`): Property 2, safe-range equality to the numpy reference. Passes on unfixed and after fix.
- Existing `tests/python/test_ffn_prop.py` (Property 9, elementwise SwiGLU): must stay green (its generator stays in `[-10, 10]`, fully inside the safe range).

### Integration Tests

- `tests/integration/m6-gate.sh` (`make test-m6`, final checkpoint, one model run): the greedy acceptance ids and text (R3.2), both seeded temperature runs complete and are byte-identical (R2.4), `--max-tokens N` emits exactly N ids, and the five bad-argument cases still exit 2. This is the end-to-end confirmation that the temperature decode no longer crashes and greedy is unchanged.
