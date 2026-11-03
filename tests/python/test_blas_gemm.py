"""GEMM property tests for the BLAS_Wrapper (`BL-GEMM`), Requirement 2.

Every property drives the wrapper only through `build/blas-harness`, which
CALLs the uppercase wrapper entry `BL-GEMM` and never a library symbol, so the
FFI_Audit keeps passing with the harness present. The harness exchanges one
binary case per run through two files named by the environment variables
`COBOTRON_HARNESS_IN` / `COBOTRON_HARNESS_OUT`; the record layout is documented
in `tests/cobol/blas-harness.cob` and mirrored by the struct formats below.

The numpy float32 product is the reference: when COBOL disagrees with numpy,
numpy is right until proven otherwise, and no tolerance here is ever widened to
make a case pass.

Sections (all run by the single `main` at the end):

- Property 4: GEMM matches the numpy float32 reference for arbitrary finite
  small inputs, under `allclose(C, ref, rtol=1e-4, atol=k * 1e-6)`, with
  RETURN-CODE 0.
- Property 5: GEMM is bit-exact when every product and partial sum is exactly
  representable in float32 (small integers, small k), so `C` equals the exact
  reference with no tolerance.
- Property 6: GEMM computes `A B`, not a transposed variant. With `m`, `k`, `n`
  pairwise different and >= 2, `C` matches numpy `A @ B` under the `k`-scaled
  tolerance while clearly differing from the transposed-result product
  `(A @ B)^T` (and from `A^T @ B` / `A @ B^T` where those are shape-valid).
"""

from __future__ import annotations

import atexit
import os
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "blas-harness"

# Harness record layout (see tests/cobol/blas-harness.cob). All native
# little-endian on x86-64: BINARY-LONG = i32, COMP-1 = f32.
OP_GEMM = 2
IN_HEADER_INTS = 8  # op, flags, m, k, n, acnt, bcnt, outcnt
IN_DATA_FLOATS = 8192  # first buffer (A) then second buffer (B)
OUT_HEADER_INTS = 3  # rc, threads, cnt
OUT_DATA_FLOATS = 4096  # the output matrix C

# A result record carries the sentinel the harness pre-fills C with on a failed
# call; a successful call overwrites it with the product.
HARNESS_SENTINEL = np.float32(-999.5)

# The property generators keep every dimension small so each buffer fits the
# harness's fixed 4096-float matrix buffers (64 * 64 = 4096).
MAX_DIM = 64

_TMP_DIR = Path(tempfile.mkdtemp(prefix="blas-gemm-", dir=REPO_ROOT / "build"))
atexit.register(shutil.rmtree, _TMP_DIR, ignore_errors=True)


def run_gemm(a: np.ndarray, b: np.ndarray, flags: int = 0) -> tuple[int, np.ndarray]:
    """Multiply `a` (m x k) by `b` (k x n) through `build/blas-harness`.

    Returns `(result_code, c)` where `c` is the m*n output floats the harness
    emitted (the pre-filled sentinel when the wrapper rejected the call). `a`
    and `b` are taken row-major, exactly as the wrapper and numpy read them.
    """
    a = np.ascontiguousarray(a, dtype="<f4")
    b = np.ascontiguousarray(b, dtype="<f4")
    m, k = a.shape
    k2, n = b.shape
    assert k == k2, f"inner dimensions disagree: {a.shape} @ {b.shape}"
    acnt, bcnt, outcnt = m * k, k * n, m * n
    assert acnt <= IN_DATA_FLOATS and bcnt <= IN_DATA_FLOATS, "input buffers too large"
    assert outcnt <= OUT_DATA_FLOATS, "output buffer too large"

    data = np.zeros(IN_DATA_FLOATS, dtype="<f4")
    data[:acnt] = a.reshape(-1)
    data[acnt : acnt + bcnt] = b.reshape(-1)
    header = struct.pack(f"<{IN_HEADER_INTS}i", OP_GEMM, flags, m, k, n, acnt, bcnt, outcnt)
    record = header + data.tobytes()

    in_path = _TMP_DIR / "case.in"
    out_path = _TMP_DIR / "case.out"
    in_path.write_bytes(record)
    if out_path.exists():
        out_path.unlink()

    env = {**os.environ, "COBOTRON_HARNESS_IN": str(in_path), "COBOTRON_HARNESS_OUT": str(out_path)}
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True)
    if proc.returncode != 0:
        raise AssertionError(
            f"blas-harness exited {proc.returncode}: {proc.stderr.decode(errors='replace')}"
        )

    out = out_path.read_bytes()
    rc, _threads, cnt = struct.unpack_from(f"<{OUT_HEADER_INTS}i", out, 0)
    floats = np.frombuffer(out, dtype="<f4", count=OUT_DATA_FLOATS, offset=OUT_HEADER_INTS * 4)
    assert cnt == outcnt, f"harness emitted cnt {cnt}, expected {outcnt}"
    return rc, np.array(floats[:outcnt], dtype=np.float32)


def _matrix(draw, rows: int, cols: int, label: str) -> np.ndarray:
    """A rows x cols float32 matrix of finite values in [-1, 1].

    hypothesis cannot draw thousands of floats directly, so a seed is drawn and
    numpy fills the matrix, the same pattern the M1 drivers use for bulk data.
    """
    seed = draw(st.integers(0, 2**32 - 1), label=f"{label}-seed")
    rng = np.random.default_rng(seed)
    return rng.uniform(-1.0, 1.0, size=(rows, cols)).astype(np.float32)


@st.composite
def gemm_cases(draw):
    """(A, B) with small m, k, n in 1..64 and finite float32 values in [-1, 1]."""
    m = draw(st.integers(1, MAX_DIM), label="m")
    k = draw(st.integers(1, MAX_DIM), label="k")
    n = draw(st.integers(1, MAX_DIM), label="n")
    a = _matrix(draw, m, k, "A")
    b = _matrix(draw, k, n, "B")
    return a, b


# Feature: m2-cobol-wrappers, Property 4: GEMM matches the numpy float32 reference
def property_4_gemm_reference(run: Run) -> None:
    """**Validates: Requirements 2.1, 2.4**"""
    title = "Property 4: GEMM matches the numpy float32 reference"
    failures_before = run.failures

    @PBT
    @given(gemm_cases())
    def gemm_matches_numpy(case) -> None:
        a, b = case
        k = a.shape[1]
        rc, c = run_gemm(a, b)
        assert rc == 0, f"RETURN-CODE {rc} for {a.shape} @ {b.shape}"
        ref = (a @ b).astype(np.float32).reshape(-1)
        atol = k * 1e-6
        ok = np.allclose(c, ref, rtol=1e-4, atol=atol)
        if not ok:
            diff = np.abs(c - ref)
            i = int(np.argmax(diff))
            raise AssertionError(
                f"{a.shape} @ {b.shape}: C[{i}]={c[i]!r} ref={ref[i]!r} "
                f"max abs diff {diff[i]:.3e} (rtol 1e-4, atol {atol:.3e})"
            )

    run.property(gemm_matches_numpy, f"{title}: C == numpy A @ B within tolerance")
    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


# The exactly-representable generator keeps k small and values small integers so
# every A[i,p]*B[p,j] product and every partial sum stays a whole number far
# below float32's 2**24 exact-integer bound (|sum| <= k * EXACT_RANGE**2).
# Integer sums in that range are exact regardless of accumulation order, so the
# BLAS summation order cannot change the result and the reference is exact.
EXACT_MAX_K = 32
EXACT_RANGE = 8  # values in -8..8; k * 8**2 = 32 * 64 = 2048 << 2**24


@st.composite
def gemm_exact_cases(draw):
    """(A, B) of small integer float32 values with every product/sum exact."""
    m = draw(st.integers(1, MAX_DIM), label="m")
    k = draw(st.integers(1, EXACT_MAX_K), label="k")
    n = draw(st.integers(1, MAX_DIM), label="n")
    seed = draw(st.integers(0, 2**32 - 1), label="seed")
    rng = np.random.default_rng(seed)
    a = rng.integers(-EXACT_RANGE, EXACT_RANGE + 1, size=(m, k)).astype(np.float32)
    b = rng.integers(-EXACT_RANGE, EXACT_RANGE + 1, size=(k, n)).astype(np.float32)
    return a, b


# Feature: m2-cobol-wrappers, Property 5: GEMM is bit-exact on exactly-representable inputs
def property_5_gemm_bit_exact(run: Run) -> None:
    """**Validates: Requirements 2.3**"""
    title = "Property 5: GEMM is bit-exact on exactly-representable inputs"
    failures_before = run.failures

    @PBT
    @given(gemm_exact_cases())
    def gemm_is_bit_exact(case) -> None:
        a, b = case
        rc, c = run_gemm(a, b)
        assert rc == 0, f"RETURN-CODE {rc} for {a.shape} @ {b.shape}"
        # Reference computed the same exact way: the product is a whole number
        # within float32's exact range, so numpy's float32 matmul is bit-exact.
        ref = (a @ b).astype(np.float32).reshape(-1)
        if not np.array_equal(c, ref):
            diff = c != ref
            i = int(np.argmax(diff))
            raise AssertionError(
                f"{a.shape} @ {b.shape}: C[{i}]={c[i]!r} ref={ref[i]!r} "
                f"not bit-identical ({int(diff.sum())} of {c.size} differ)"
            )

    run.property(gemm_is_bit_exact, f"{title}: C == exact numpy A @ B")
    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


@st.composite
def gemm_distinct_cases(draw):
    """(A, B) with m, k, n pairwise different and each >= 2, float32 in [-1, 1].

    Distinct dimensions make the output shape (m, n) unique: any wrongly
    transposed reading of A or B, or a transposed result, lands at a different
    shape or a different ordering of values, so the metamorphic check below is
    never vacuous.
    """
    m, k, n = draw(
        st.lists(st.integers(2, MAX_DIM), min_size=3, max_size=3, unique=True),
        label="m,k,n",
    )
    a = _matrix(draw, m, k, "A")
    b = _matrix(draw, k, n, "B")
    return a, b


# Feature: m2-cobol-wrappers, Property 6: GEMM computes A B, not a transposed variant
def property_6_gemm_not_transposed(run: Run) -> None:
    """**Validates: Requirements 2.2, 3.3**"""
    title = "Property 6: GEMM computes A B, not a transposed variant"
    failures_before = run.failures

    @PBT
    @given(gemm_distinct_cases())
    def gemm_is_not_transposed(case) -> None:
        a, b = case
        m, k = a.shape
        n = b.shape[1]
        rc, c = run_gemm(a, b)
        assert rc == 0, f"RETURN-CODE {rc} for {a.shape} @ {b.shape}"
        ref = (a @ b).astype(np.float32).reshape(-1)
        atol = k * 1e-6
        # The output is the row-major product A @ B.
        if not np.allclose(c, ref, rtol=1e-4, atol=atol):
            diff = np.abs(c - ref)
            i = int(np.argmax(diff))
            raise AssertionError(
                f"{a.shape} @ {b.shape}: C[{i}]={c[i]!r} ref={ref[i]!r} "
                f"max abs diff {diff[i]:.3e} (rtol 1e-4, atol {atol:.3e})"
            )
        # Metamorphic: the output must NOT be any transposed variant. Each
        # candidate is the product a wrong transpose flag or leading dimension
        # would yield; it is compared only when it has the m*n element count the
        # harness emitted (the "where dimensionally valid" guard). With m, k, n
        # pairwise different, A^T @ B (needs m == k) and A @ B^T (needs k == n)
        # are shape-invalid and skipped, but the transposed result (A @ B)^T
        # always has m*n elements in a different order (m != n), so at least one
        # candidate always applies and the check is never vacuous.
        variants = {"(A @ B)^T": (a @ b).T.astype(np.float32).reshape(-1)}
        if m == k:
            variants["A^T @ B"] = (a.T @ b).astype(np.float32).reshape(-1)
        if k == n:
            variants["A @ B^T"] = (a @ b.T).astype(np.float32).reshape(-1)
        for label, variant in variants.items():
            if variant.size != c.size:
                continue
            # Skip a variant indistinguishable from the true product (a would-be
            # degenerate, e.g. a constant result): it cannot test a transpose
            # bug, so comparing against it is vacuous rather than a failure.
            if np.allclose(variant, ref, rtol=1e-4, atol=atol):
                continue
            if np.allclose(c, variant, rtol=1e-4, atol=atol):
                raise AssertionError(
                    f"{a.shape} @ {b.shape}: C matches the transposed variant "
                    f"{label}; GEMM must compute A @ B, not a transposed form"
                )

    run.property(gemm_is_not_transposed, f"{title}: C == A @ B, no transposed variant")
    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_4_gemm_reference(run)
    property_5_gemm_bit_exact(run)
    property_6_gemm_not_transposed(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
