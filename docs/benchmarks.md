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
