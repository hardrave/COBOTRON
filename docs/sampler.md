# Sampler (`cobol/sampler.cob`, program-id `SAMPLER`, prefix `SM-`)

The Sampler turns one `Logit_Vector` (128256 float32 scores, one per token id)
into one token id. It is a pure-COBOL program (no OpenBLAS, no glibc) called by
the Generator, and standalone by `build/sampler-harness` and `build/test-sampler`
so its selection rules can be checked on constructed logits without running the
model.

It is **not** declared `INITIAL`, so GnuCOBOL keeps its `WORKING-STORAGE`
between `CALL`s. That persistence holds the PRNG state across the one draw per
emitted token (the same reason `KV-CACHE` and `PLATFORM` are non-`INITIAL`).

## Entries

```cobol
CALL "SM-SEED"   USING SM-SEED-VALUE          *> initialise the PRNG (R9)
CALL "SM-SAMPLE" USING SM-LOGITS SM-PARAMS SM-RESULT
```

The caller-side argument records are in `cobol/copy/sampler.cpy`. `SM-LOGITS` is
not declared there: the caller passes its own 128256-float buffer (the forward
pass's `FW-LOGITS`), so no logit vector is copied.

`SM-PARAMS` carries the mode and the sampling parameters: `SM-MODE` (0 =
greedy, 1 = temperature), `SM-TEMP` (`COMP-2`), `SM-TOP-K`, `SM-TOP-P`
(`COMP-2`). `SM-RESULT` carries `SM-RESULT-ID`, the selected token id.

### Result_Code (`RETURN-CODE`)

The project 0-success / -1-failure convention:

- `0`  — a token was selected; its id is in `SM-RESULT-ID`.
- `-1` — **no selectable token** (a degenerate `Logit_Vector`); `SM-RESULT-ID`
  is left untouched, so a numerical failure is visible to the Generator rather
  than papered over with a garbage token.

## Greedy selection (`SM-MODE = 0`)

Greedy does a single argmax pass over all 128256 logits:

- a **NaN** logit is skipped (it is not eligible);
- among the non-NaN logits it keeps the **largest**; the update is a strict `>`,
  so an equal logit never displaces the earlier one and the **smallest id**
  wins any tie (the smallest-id argmax, matching numpy `argmax`);
- it **refuses** with `-1` when no logit is eligible (every logit is NaN) or
  every eligible logit is `-inf`;
- it never reads the PRNG state and never calls `SM-SEED`, so it does not
  depend on the seed.

### How NaN and -inf are detected

- **NaN** by self-inequality: for a `COMP-2` `X`, `IF X = X` is false only when
  `X` is NaN. GnuCOBOL's numeric *comparison* preserves the IEEE result.
- **-inf** by comparison against a large negative `COMP-2` constant
  `SM-HUGE-NEG` (`-1.0E300`): any finite float32 is well inside `±3.4E38`, so
  after the argmax `IF SM-MAX < SM-HUGE-NEG` is true only when the max is
  `-inf`.

  Note for later work: the natural "is this infinite?" trick `COMPUTE d = x - x`
  then `IF d NOT = d` does **not** work in GnuCOBOL 3.1.2 — `COMPUTE` routes a
  `COMP-2` through decimal arithmetic and `inf - inf` comes back as a finite 0,
  not NaN (confirmed by probe). Comparisons keep IEEE ordering (a `+inf`
  compares greater than any finite value), so detect infinities by comparison
  against a large constant, not by subtraction.

## Temperature selection (`SM-MODE = 1`)

A seeded draw from a pruned, renormalised distribution. The pipeline never
sorts or exponentiates the whole 128256-long `Logit_Vector`: it prunes to a
small candidate window first, and only the candidates are scaled,
exponentiated, and (when `--top-k`/`--top-p` ask for it) ordered.

The candidate scratch (`SM-CAND-ID`, `SM-CAND-S`, `SM-CAND-P`, parallel arrays)
is sized to the full `Vocab_Size` so a near-flat distribution, where many
tokens fall inside the window, never overflows.

### The seven steps

1. **Scale** (R8.1): `s_i = logit_i / Temperature`. Done lazily — see step 3.
2. **Max** (R8.2): one pass finds `SM-MAXRAW`, the largest **finite** *raw*
   logit (skipping NaN, `-inf`, and `+inf`). Dividing by a positive
   `Temperature` is monotonic, so the maximum scaled logit is
   `SM-MAXS = SM-MAXRAW / Temperature` and the argmax is unchanged; working on
   raw logits here avoids a division per token. If no logit is finite, the
   sampler refuses with `RETURN-CODE -1` (R10.3). Finiteness is tested by
   comparison (`x = x` for NaN, `x > SM-HUGE-NEG` for `-inf`,
   `x < SM-HUGE-POS` for `+inf`), never by `COMPUTE d = x - x`, because
   `COMPUTE` routes a `COMP-2` through decimal and an infinity comes back
   finite.
3. **Window** (R8.2): a second pass keeps token `i` as a candidate when its raw
   logit is finite and `x_i >= SM-MAXRAW - Candidate_Window * Temperature`
   (equivalently `SM-MAXS - s_i <= Candidate_Window`). Only these candidates are
   scaled (one division each) and appended, in ascending token-id order. The
   `Candidate_Window` is 30.0 natural-log units, the `78`-level constant
   `SM-WINDOW`; a token more than the window below the maximum contributes on
   the order of `e^-30` and is discarded.
4. **Softmax** (R8.3): `p_j = EXP(s_j - SM-MAXS)` (the largest exponent is
   `EXP(0) = 1`, so no overflow), then divide each by the sum. Each `p_j >= 0`
   and they sum to 1 within 1e-5.
5. **Top-k** (R8.4): if `SM-TOP-K > 0` and the candidate count exceeds it, a
   partial selection moves the `SM-TOP-K` most probable candidates (ties broken
   by the smaller token id) to the front, the count is cut to `SM-TOP-K`, and
   the kept probabilities are renormalised.
6. **Top-p** (R8.5): if `SM-TOP-P < 1.0`, the candidates are walked in
   probability order (ties to the smaller id), accumulating until the
   cumulative reaches `SM-TOP-P`; that shortest leading run is kept and
   renormalised.
7. **Draw** (R8.6): one PRNG uniform `u` in `[0, 1)` is drawn, the kept
   candidates are arranged in **ascending token-id order** (a re-sort only when
   a truncation reordered them), and the first candidate whose running
   cumulative probability is strictly greater than `u` is returned. A guard
   returns the last candidate if float rounding leaves every cumulative `<= u`.

Greedy mode skips steps 1-7 entirely (a single argmax pass) and never touches
the PRNG.

The `SM-RESULT` record is extended additively with `SM-RESULT-COUNT` (the final
candidate count) and `SM-RESULT-SUM` (the renormalised probability sum, ~1.0),
which the property harness reads; greedy and a refusal leave them 0/0.
`SM-RESULT-ID` stays at offset 0, so a caller that reads only the id is
unaffected.

### The PRNG: Knuth's MMIX 64-bit LCG

The state `SM-PRNG-STATE` is a `BINARY-DOUBLE UNSIGNED` (C `uint64_t`).
`SM-SEED` sets it from the `--seed` value. Each draw advances it **once** (the
fixed per-draw amount of R9.4):

```
S  <-  (A * S + C)  mod 2^64      A = 6364136223846793005
                                  C = 1442695040888963407
```

COBOL has no 128-bit integer and a 38-digit decimal cannot hold a full 64x64
product, so the multiply is split into 32-bit halves. With
`S = S_hi * 2^32 + S_lo` and `A = A_hi * 2^32 + A_lo` (each half `0 .. 2^32-1`):

```
cross = (A_lo * S_hi + A_hi * S_lo)  mod 2^32      (the carry into the high word)
S     = (A_lo * S_lo + cross * 2^32 + C)  mod 2^64
```

Each of `A_lo*S_lo`, `A_lo*S_hi`, `A_hi*S_lo` is a 32x32 product `< 2^64` and
fits a `BINARY-DOUBLE UNSIGNED`. The `mod 2^32` is `FUNCTION MOD(x, 4294967296)`;
the half-extraction `S_hi = (S - S_lo) / 2^32` is exact because the numerator is
a multiple of `2^32`. The final `mod 2^64` is done by subtracting `2^64`
(`18446744073709551616`) from a 21-digit decimal accumulator `SM-ACC` while it
is `>= 2^64` (at most two subtractions, since the pre-reduction sum is
`< 4e19 < 3 * 2^64`); a 64-bit field cannot hold that intermediate.

The uniform value takes the top 53 bits (an LCG's high bits are the strong
ones) and scales to `[0, 1)`:

```
u = (S / 2048) * (1 / 9007199254740992)      = (S >> 11) * 2^-53, in COMP-2
```

The whole update is integer arithmetic a GnuCOBOL program executes
deterministically, so two runs with the same seed and inputs produce identical
draws (R9.2) and the Nth draw is a pure function of the seed and N (R9.4).
