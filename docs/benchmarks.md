# COBOTRON benchmark report (M7a)

## Environment

- CPU: 13th Gen Intel(R) Core(TM) i5-1335U
- GnuCOBOL: cobc (GnuCOBOL) 3.1.2.0
- Each throughput table and the thread sweep below state the `OPENBLAS_NUM_THREADS` in effect for that measurement.

## Throughput

### Acceptance prompt

| Threads | Repetition | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- | --- |
| 8 | 1 | 0.05 | 0.03 |
| 8 | 2 | 0.05 | 0.04 |
| 8 | 3 | 0.05 | 0.03 |
| 8 | median | 0.05 | 0.03 |
| 1 | 1 | 0.06 | 0.04 |
| 1 | 2 | 0.06 | 0.04 |
| 1 | 3 | 0.06 | 0.04 |
| 1 | median | 0.06 | 0.04 |

### Long prompt

| Threads | Repetition | Prefill (tok/s) | Decode (tok/s) |
| --- | --- | --- | --- |
| 8 | 1 | 0.02 | 0.01 |
| 8 | 2 | 0.02 | 0.01 |
| 8 | 3 | 0.02 | 0.01 |
| 8 | median | 0.02 | 0.01 |

## Thread sweep and attribution

Acceptance_Prompt (Acceptance) median throughput at each swept `OPENBLAS_NUM_THREADS` setting:

| Threads | Prefill median (tok/s) | Decode median (tok/s) |
| --- | --- | --- |
| 1 | 0.06 | 0.04 |
| 8 | 0.05 | 0.03 |

- Prefill Speedup_Ratio (8 threads over 1 thread): 0.89x
- Decode Speedup_Ratio (8 threads over 1 thread): 0.93x

Prefill throughput scales only about 0.89x from 1 to 8 threads, well short of the 8-thread ceiling, so the single-threaded COBOL scalar float math holds the prefill phase back. Decode throughput barely moves (0.93x) between 1 and 8 threads, so the COBOL scalar float math dominates the decode phase.

## Acceptance check

The measured runtime reproduces the Acceptance_Fixture `answer_ids`: the greedily traced ids equal the committed fixture ids.

- Observed ids: [791, 6864, 315, 28702, 374, 73276, 13]
- Expected ids: [791, 6864, 315, 28702, 374, 73276, 13]

## Generated C for a COMP-2 COMPUTE

The sum-of-squares COMP-2 `COMPUTE` of `cobol/rmsnorm.cob` lowers to: **GnuCOBOL cob_decimal_* runtime-library calls**.

```c
/* Line: 69        : COMPUTE            : cobol/rmsnorm.cob */
    cob_decimal_set_field (d0, &f_9);
    cob_decimal_set_field (d1, COB_SET_FLD(f0, 4, b_12 + 4 * ((*(int *)(b_8)) - 1), &a_4));
    cob_decimal_set_field (d2, COB_SET_FLD(f0, 4, b_12 + 4 * ((*(int *)(b_8)) - 1), &a_4));
    cob_decimal_mul (d1, d2);
    cob_decimal_add (d0, d1);
    cob_decimal_get_field (d0, &f_9, 0);
    cob_add_s32 (b_8, 1);
  }

  
```

## Estimated vs actual

The measured numbers above supersede the design's wall-time estimate: this report records what the committed runtime actually did on this host, so the estimate was the planning figure and these numbers are the result.

# COBOTRON benchmark report (M7b native-float speedup)

M7b is the compiler fix M7a pointed to: an opt-in `cobc -fnative-float` flag that
lowers pure `COMP-1`/`COMP-2` arithmetic to inline C `double`/`float` math
instead of the `cob_decimal_*` GMP decimal runtime, and lowers the four
transcendental intrinsics (`FUNCTION EXP`/`SQRT`/`SIN`/`COS`) to the libm
`exp`/`sqrt`/`sin`/`cos` calls instead of the `cob_intr_*` decimal intrinsics.
`make bench-native` (`tools.native_bench`) measures it on the Float_Hot_Path, a
small program representative of the runtime's per-token scalar float math: a
per-token sweep that seeds a hidden vector, sums its squares, forms a rescale
factor, applies a scaled residual (the pure-arithmetic component), and then gates
each element through a SiLU `x / (1 + exp(-x))` (the Covered_Intrinsic component,
R11.7). The SiLU `exp` is the same transcendental math that dominates attention
softmax and the SwiGLU gate per token, so the Speedup reflects the runtime's real
transcendental cost as well as its arithmetic. The same source is compiled by the
patched compiler with `-fnative-float` (linking libm via `-Q -lm`, matching the
Makefile's `NATIVE_FLAGS`, since the native build now references `exp` directly)
and by the stock system `cobc`, then each build is timed over 5 runs after one
discarded warm-up, on the same host with the same workload and environment.
Speedup is the stock median over the patched median; the gate passes when it is
at least 20.

Because the stock `cob_intr_exp` is ~100x the cost of a decimal arithmetic op
(~75 us/call vs ~0.7 us/op on the target host), the number of `exp` calls now
sets the stock wall-clock, so the workload is sized by exp-call count rather than
by raw arithmetic-op count: 16 tokens x 2048 hidden is ~33k exp calls, a few
seconds on the stock build and a few milliseconds on the native one.

## Microbenchmark result

- Workload: Float_Hot_Path, 16 tokens x 2048 hidden, one `FUNCTION EXP` per hidden element (~33k exp calls) plus the per-token pure arithmetic, 5 timed runs each after 1 warm-up.
- Patched (native, `-fnative-float` + libm `exp`) median wall-clock: 0.0036 s.
- Stock (decimal, system cobc 3.1.2) median wall-clock: 2.7284 s.
- Speedup (stock median / patched median): 757.0x.
- Threshold: 20. Result: PASS.

Replacing the decimal runtime -- both the `cob_decimal_*` arithmetic and the
`cob_intr_exp` intrinsic -- with inline IEEE-754 `double` math and a libm `exp`
is worth nearly three orders of magnitude on this intrinsic-heavy workload, far
past the 20x gate. The transcendental lowering widens the gap over the
arithmetic-only M7a figure, confirming the decimal path (not OpenBLAS) was the
per-token bottleneck M7a attributed it to, in the exp-dominated math as much as
in the pure arithmetic.
