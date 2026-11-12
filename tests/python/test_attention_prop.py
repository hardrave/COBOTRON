"""Attention property tests for the M5 forward pass (task 5.2).

These drive `build/forward-harness` in the `attention` mode (task 5.1). That
mode seeds the KV_Cache directly (no weights, no RoPE: AT-ATTEND only reads the
cache and the query) and runs AT-ATTEND for layer 0 with the Stage_Capture flag
on, so one scenario is a cheap subprocess and every property runs a full
hypothesis loop (fast ~50 / full ~200 examples via COBOTRON_PBT, harness.py).
Two sub-scenarios, chosen by the i32 that redefines the fill field (FH-IN-POS):

- softmax sub-mode (FH-IN-POS = 0): FH-IN-LEN = P cached positions (1..32) and
  FH-IN-VEC1(1..P) = P target scores s_0..s_{P-1}. The harness sets query head 0
  to the unit vector along dim 0 and builds each cached key so kv head 0's dim-0
  element is 8*s_k; AT-ATTEND's score for query head 0 against key k is then
  0.125 * (1 * 8*s_k) = s_k, and -- because 8 = 2^3 and 0.125 = 2^-3 are exact
  float32 scalings -- the internal score equals the s_k we feed, bit for bit.
  Value rows are zero. AT-ATTEND records query head 0's P causal probabilities
  into FW-ST-PROBS(1..P), which the harness returns as FH-OUT-VEC(1..P). Used by
  Property 6 (valid distribution) and Property 7 (shift invariance).

- GQA sub-mode (FH-IN-POS = 1): one cached position, query and key rows zero,
  FH-IN-VEC2(1..512) = the single value row (8 kv heads x 64, distinguishable
  per head). With one cached position the softmax gives probability exactly 1
  (sum of one term, prob = e/e = 1.0), so the context of query head Q is exactly
  the value of kv head (Q-1)//4+1. The harness returns the whole 2048-wide
  context as FH-OUT-VEC(1..2048). Used by Property 8 (GQA head mapping).

**Property 6: The attention softmax is a valid probability distribution**
**Validates: Requirements 5.4, 5.8**
**Property 7: The attention softmax is shift invariant**
**Validates: Requirements 5.3, 5.7**
**Property 8: Grouped-query attention uses the correct key/value head**
**Validates: Requirements 5.1**

Tolerances (from the recorded `attn_probs` row in docs/testing.md, never
widened). Property 6: every probability is >= 0 by construction (`FUNCTION EXP`
is non-negative and the stored float32 of a non-negative stays non-negative),
so that part is checked exactly; the sum of the (up to 32) float32 probabilities
departs from 1 only by the float32 rounding of each term and of the running sum,
a few x 1e-6, far inside `atol = 1e-4`; the single-key case gives prob = e/e =
1.0 exactly. Property 7: the two runs feed scores s_k and float32(s_k + c), so
the internal scores differ by c plus one float32 rounding (~1e-6, since the 8x /
0.125x scalings are exact powers of two), which the stable subtract-max softmax
turns into a matching ~1e-6 probability difference, inside `atol = 1e-4`,
`rtol = 1e-3`. Property 8 is bit-exact: a single-key context is 1.0 x value,
accumulated in double and rounded to float32, which returns the stored value
unchanged, so no tolerance is needed.

All three invariants are self-contained (a softmax over COBOL's own scores is a
distribution, is shift invariant, and a single-key context equals the selected
kv head's value), so each compares the COBOL output against itself or its own
input, not the Oracle. The Oracle stays authoritative for the attn_scores /
attn_probs / attn_context values the forward pass feeds through this operator,
checked by the `test-attention` gate and the M5_Gate checkpoint.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "forward-harness"

HIDDEN = 2048  # each harness input/output vector is a COMP-1 OCCURS 2048 group
KV_ROW = 512  # KV_Head_Count (8) x Head_Dim (64): one position's key/value row
HEAD = 64  # Head_Dim: one head occupies 64 contiguous elements
QUERY_HEADS = 32  # Query_Head_Count
KV_HEADS = 8  # KV_Head_Count
GROUP = 4  # Head_Group_Size: query heads per kv head
MAX_P = 32  # cached positions exercised by the softmax sub-mode (1..32)

# attn_probs tolerance recorded in docs/testing.md; never widened.
PROB_RTOL = 1e-3
PROB_ATOL = 1e-4

# The forward-harness input record is a fixed 16416-byte record. The
# `attention` mode reads the cached-position count P from the i32 `len` field,
# the sub-mode flag (0 softmax / 1 GQA) from the i32 that redefines `fill`, the
# scores (softmax) from the first floats of VEC1, and the value row (GQA) from
# the first 512 of VEC2 (see forward-harness.cob, DO-ATTENTION).
MODE = b"attention".ljust(16)  # COBOL compares PIC X(16) space-padded, not NUL
IN_HEADER = struct.Struct("<16sdii")  # mode, eps(unused), len(P), pos(flag)  (32 bytes)

# Fixed seed so a run is reproducible (the hypothesis profiles derandomize too).
SEED = 0x41545450  # "ATTP"


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def run_attention(
    length: int, flag: int, vec1: np.ndarray, vec2: np.ndarray, tmpdir: Path
) -> tuple[int, np.ndarray]:
    """Drive the harness `attention` mode once; return (Result_Code, 2048 floats).

    `length` is FH-IN-LEN (P for the softmax sub-mode), `flag` is FH-IN-POS (0
    softmax / 1 GQA), `vec1`/`vec2` are the two 2048-float records. The
    subprocess exits 0 for this mode; the AT-ATTEND Result_Code is carried in
    the returned status, and the returned vector holds the captured probs
    (softmax) or the context (GQA) at the indices the caller reads.
    """
    v1 = np.asarray(vec1, dtype="<f4")
    v2 = np.asarray(vec2, dtype="<f4")
    assert v1.size == HIDDEN and v2.size == HIDDEN
    record = IN_HEADER.pack(MODE, 0.0, int(length), int(flag)) + v1.tobytes() + v2.tobytes()
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run(
        [str(HARNESS)], env=env, cwd=REPO_ROOT, capture_output=True, text=True, timeout=60
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    out = np.frombuffer(raw, dtype="<f4", count=HIDDEN, offset=4).copy()
    return status, out


def run_softmax(scores: np.ndarray, tmpdir: Path) -> tuple[int, np.ndarray]:
    """Softmax sub-mode: feed P target scores, return (status, P probabilities)."""
    p = int(np.asarray(scores).size)
    vec1 = np.zeros(HIDDEN, dtype="<f4")
    vec1[:p] = np.asarray(scores, dtype="<f4")
    vec2 = np.zeros(HIDDEN, dtype="<f4")
    status, out = run_attention(p, 0, vec1, vec2, tmpdir)
    return status, out[:p]


def run_gqa(value_row: np.ndarray, tmpdir: Path) -> tuple[int, np.ndarray]:
    """GQA sub-mode: feed one 512-float value row, return (status, 2048 context)."""
    vec1 = np.zeros(HIDDEN, dtype="<f4")
    vec2 = np.zeros(HIDDEN, dtype="<f4")
    vec2[:KV_ROW] = np.asarray(value_row, dtype="<f4")
    return run_attention(1, 1, vec1, vec2, tmpdir)


# --- Property 6: The attention softmax is a valid probability distribution ----


def property_6_valid_distribution(run: Run, tmpdir: Path) -> bool:
    """Probabilities are each >= 0 and sum to 1 (and = 1 for a single cached key)."""
    title = "Property 6: The attention softmax is a valid probability distribution"

    # Feature: m5-forward-pass,
    # Property 6: The attention softmax is a valid probability distribution
    # **Validates: Requirements 5.4, 5.8**
    @PBT
    @given(st.integers(1, MAX_P), st.integers(0, 2**32 - 1))
    def prop(p: int, seed: int) -> None:
        rng = np.random.default_rng(seed)
        scores = rng.uniform(-8.0, 8.0, size=p).astype(np.float32)
        status, probs = run_softmax(scores, tmpdir)
        where = f"P={p}, seed={seed}"
        assert status == 0, f"{where}: Result_Code {status}, expected 0"
        assert probs.size == p, f"{where}: got {probs.size} probabilities, expected {p}"

        # R5.4: every probability is >= 0 (exact; exp and its float32 storage
        # are non-negative).
        if not (probs >= 0.0).all():
            bad = int(np.argmin(probs))
            raise AssertionError(
                f"{where}: probability {bad} is negative ({float(probs[bad])!r}); "
                f"a softmax must produce non-negative probabilities"
            )

        # R5.4: the probabilities sum to 1 within tolerance.
        total = float(probs.astype(np.float64).sum())
        if not np.isclose(total, 1.0, rtol=PROB_RTOL, atol=PROB_ATOL):
            raise AssertionError(
                f"{where}: probabilities sum to {total:.8e}, expected 1 "
                f"(absdiff {abs(total - 1.0):.3e}, rtol={PROB_RTOL}, atol={PROB_ATOL})"
            )

        # R5.8: a single cached key carries all the probability mass.
        if p == 1 and not np.isclose(float(probs[0]), 1.0, rtol=PROB_RTOL, atol=PROB_ATOL):
            raise AssertionError(
                f"{where}: single-key probability is {float(probs[0])!r}, expected 1"
            )

    return run.property(prop, title)


# --- Property 7: The attention softmax is shift invariant ---------------------


def property_7_shift_invariant(run: Run, tmpdir: Path) -> bool:
    """Adding one common constant to every score leaves the probabilities unchanged."""
    title = "Property 7: The attention softmax is shift invariant"

    # Feature: m5-forward-pass, Property 7: The attention softmax is shift invariant
    # **Validates: Requirements 5.3, 5.7**
    @PBT
    @given(
        st.integers(1, MAX_P),
        st.integers(0, 2**32 - 1),
        st.floats(min_value=-8.0, max_value=8.0, allow_nan=False, allow_infinity=False),
    )
    def prop(p: int, seed: int, shift: float) -> None:
        rng = np.random.default_rng(seed)
        scores = rng.uniform(-8.0, 8.0, size=p).astype(np.float32)
        shifted = (scores + np.float32(shift)).astype(np.float32)
        where = f"P={p}, seed={seed}, shift={shift:.6g}"

        status1, probs1 = run_softmax(scores, tmpdir)
        status2, probs2 = run_softmax(shifted, tmpdir)
        assert status1 == 0, f"{where}: base Result_Code {status1}, expected 0"
        assert status2 == 0, f"{where}: shifted Result_Code {status2}, expected 0"

        # R5.3/R5.7: the subtract-max softmax makes a common additive shift a
        # no-op, so the two probability vectors agree within tolerance.
        if not np.allclose(probs1, probs2, rtol=PROB_RTOL, atol=PROB_ATOL):
            bad = int(np.argmax(np.abs(probs1.astype(np.float64) - probs2.astype(np.float64))))
            raise AssertionError(
                f"{where}: probability {bad} changed under a common shift: "
                f"base {float(probs1[bad]):.8e} vs shifted {float(probs2[bad]):.8e} "
                f"(absdiff {abs(float(probs1[bad]) - float(probs2[bad])):.3e}, "
                f"rtol={PROB_RTOL}, atol={PROB_ATOL})"
            )

    return run.property(prop, title)


# --- Property 8: Grouped-query attention uses the correct key/value head -------


def property_8_gqa_head_mapping(run: Run, tmpdir: Path) -> bool:
    """Query head Q draws its single-key context from kv head (Q-1)//4 + 1."""
    title = "Property 8: Grouped-query attention uses the correct key/value head"

    # Feature: m5-forward-pass,
    # Property 8: Grouped-query attention uses the correct key/value head
    # **Validates: Requirements 5.1**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        rng = np.random.default_rng(seed)
        # Distinguishable per-kv-head value blocks: a per-head offset guarantees
        # the blocks differ, so a wrong head selection would be caught.
        value = np.zeros(KV_ROW, dtype="<f4")
        for m in range(KV_HEADS):  # m = 0..7 -> kv head m+1
            block = rng.uniform(-4.0, 4.0, size=HEAD).astype(np.float32) + np.float32(
                10.0 * (m + 1)
            )
            value[m * HEAD : (m + 1) * HEAD] = block

        status, context = run_gqa(value, tmpdir)
        assert status == 0, f"seed={seed}: Result_Code {status}, expected 0"

        # With one cached position prob = 1 exactly, so context = 1.0 x value,
        # bit-for-bit. Query head Q must pull kv head (Q-1)//4 + 1 (R5.1).
        for q in range(1, QUERY_HEADS + 1):  # 1-based query head
            m = (q - 1) // GROUP + 1  # 1-based kv head
            ctx = context[(q - 1) * HEAD : q * HEAD]
            expected = value[(m - 1) * HEAD : m * HEAD]
            if not np.array_equal(ctx, expected):
                bad = int(np.argmax(ctx != expected))
                raise AssertionError(
                    f"seed={seed}: query head {q} (expected kv head {m}) context "
                    f"differs at element {bad}: got {float(ctx[bad])!r}, "
                    f"expected kv head {m}'s value {float(expected[bad])!r}"
                )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="attention-prop-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_6_valid_distribution(run, tmpdir)
        property_7_shift_invariant(run, tmpdir)
        property_8_gqa_head_mapping(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
