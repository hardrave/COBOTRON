# Bugfix Requirements Document

## Introduction

Running the M6 end-to-end gate (`make test-m6`), the greedy acceptance path
passes completely, but the temperature-sampling path aborts the process. With
`build/cobotron --prompt "What is the capital of Poland?" --temperature 0.8
--seed 42 --max-tokens 4 --trace-ids`, the run streams two tokens and then dies
inside a decode-step forward pass with a fatal GnuCOBOL runtime error whose
traceback is `Last statement of FFN unknown / FORWARD / COBOTRON`.

The root cause was reproduced with throwaway COBOL probes (no model run). The
abort comes from `cobol/ffn.cob`: the SwiGLU activation calls `FUNCTION EXP`
once per channel on `FN-NEG = 0 - gate`, and GnuCOBOL 3.1.2's intrinsic
`FUNCTION EXP` is unsafe for a large-magnitude argument. It does not raise a
clean error or return infinity for such inputs; it attempts an unbounded
arbitrary-precision allocation and either aborts with `fatal arithmetic error
(signal SIGFPE)` or with `libcob: error: unable to allocate memory` followed by
heap corruption (`double free`). A single gate channel of large magnitude
(`gate = -1e12` reproduces the exact SIGFPE signature) is enough.

Greedy never crashes because its well-behaved tokens keep every gate channel
inside the normal range. A temperature-sampled low-probability token drives at
least one FFN gate channel to a large magnitude, which reaches the unsafe
`FUNCTION EXP` input and aborts. The Sampler itself is correct (it passes all
its property drivers at the full profile); it merely surfaces a rare token whose
forward pass exposes the latent FFN defect.

The same line has a second, silent defect for a moderately negative gate: when
`-gate` is in roughly `88.72 .. 709`, `FUNCTION EXP` returns IEEE infinity, but
`COMPUTE FN-DEN = 1 + EXP(-gate)` collapses that infinity back to `1` through
GnuCOBOL's decimal path, so the channel yields `SiLU(gate) = gate` instead of the
reference's `≈ 0`. Both defects have the same origin: calling `FUNCTION EXP`
with an argument outside the range GnuCOBOL evaluates safely and correctly.

Evidence (GnuCOBOL 3.1.2, the project runtime), `FUNCTION EXP(x)` of a COMP-1:
`x` up to 709 returns `INF`; `x >= 710` returns `0`; `x = 1e5, 1e6` return `-1`
(garbage); `x = 1e12` aborts with SIGFPE; large finite magnitudes of either
sign (e.g. `x = -1e5`) abort with "unable to allocate memory" + double free. The
numpy/transformers reference, by contrast, is well defined for every finite
gate: `SiLU(gate) = gate / (1 + expf(-gate))`, which saturates to `0` for
`gate <= -ln(FLT_MAX)` and to `gate` for `gate >= +ln(FLT_MAX)`.

## Bug Analysis

### Current Behavior (Defect)

1.1 WHEN the SwiGLU activation processes a gate channel whose magnitude pushes `FUNCTION EXP(-gate)` outside the float32-safe range (a large-magnitude `gate`, e.g. `gate = -1e12`) THEN the system aborts the process with a fatal GnuCOBOL runtime error inside FFN (`signal SIGFPE`, or `unable to allocate memory` with `double free`), ending generation mid-stream with a non-zero exit.

1.2 WHEN temperature sampling selects a low-probability token whose decode-step forward pass drives an FFN gate channel to such a value THEN the system crashes inside FFN (called from FORWARD, from COBOTRON), so the run emits no further tokens and `make test-m6` fails (the two temperature runs, the `--max-tokens` count check, and the determinism comparison all fail from this one abort).

1.3 WHEN a gate channel is moderately negative (roughly `-709 .. -88.72`, so `-gate` overflows float32 `exp`) THEN the system silently computes `SiLU(gate) = gate` instead of `≈ 0`, because `COMPUTE FN-DEN = 1 + EXP(-gate)` collapses the IEEE infinity from `EXP` back to `1`, diverging from the numpy/transformers reference far beyond the recorded SwiGLU tolerance.

### Expected Behavior (Correct)

2.1 WHEN the SwiGLU activation processes a gate channel of any finite magnitude THEN the system SHALL compute `SiLU(gate) * up` and SHALL NOT abort, producing the float32 value the numpy/transformers reference produces.

2.2 WHEN a gate channel is at or below the float32 `exp` overflow boundary (`-gate >= ln(FLT_MAX) ≈ 88.72284`) THEN the system SHALL produce `SiLU(gate) = 0` (the reference's saturated value), so `out = 0`.

2.3 WHEN a gate channel is at or above the positive saturation boundary (`-gate <= -ln(FLT_MAX)`, i.e. `gate` large positive) THEN the system SHALL produce `SiLU(gate) = gate` (the reference's saturated value, where the float32 sigmoid is exactly 1), so `out = gate * up`.

2.4 WHEN temperature sampling selects any token THEN the system SHALL continue the decode loop without a process abort inside FFN, so a seeded temperature run completes and is reproducible.

### Unchanged Behavior (Regression Prevention)

3.1 WHEN every gate channel is within the float32 `exp`-safe range (`|-gate| <= ln(FLT_MAX)`) THEN the system SHALL CONTINUE TO compute `SiLU(gate) * up` with the exact same float32 statements as before the fix, producing bit-identical output for those channels.

3.2 WHEN the greedy acceptance prompt is run THEN the system SHALL CONTINUE TO emit the exact fixture ids `[791, 6864, 315, 28702, 374, 73276, 13]` and stream "The capital of Poland is Warsaw."

3.3 WHEN the M5 SwiGLU per-operator gate (`test-ffn`) and the M5 SwiGLU property test (`test_ffn_prop`) run THEN the system SHALL CONTINUE TO match the Oracle `swiglu` reference within the recorded tolerance (`rtol=1e-3, atol=0.002048`), which is never widened.

3.4 WHEN `FN-SWIGLU` is called with a length other than the Intermediate_Size (8192) THEN the system SHALL CONTINUE TO reject with Result_Code `-1` and leave the caller's output untouched.
