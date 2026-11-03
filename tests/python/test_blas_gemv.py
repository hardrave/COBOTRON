"""GEMV property tests for the BLAS wrapper (M2, tasks 7.2-7.4).

These drive `build/blas-harness` (task 7.1), which reads one generated case
from a binary input file, CALLs `BL-GEMV`, and writes the result vector and the
Result_Code to a binary output file. The reference is numpy's own float32
`W @ x`: when COBOL disagrees with numpy, numpy is right.

Each property is a `@given` function run through `Run.property`; `main` runs
them in order and ends with a single `Run.finish`, so tasks 7.3 and 7.4 add
further properties by appending a function and a `run.property(...)` line.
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
HARNESS = REPO_ROOT / "build" / "blas-harness"

# Binary record layout, matching tests/cobol/blas-harness.cob (all fields native
# little-endian on x86-64: BINARY-LONG = i32, COMP-1 = f32).
IN_HEADER = 8  # op, flags, m, k, n, acnt, bcnt, outcnt
IN_DATA = 8192  # first-buffer floats then second-buffer floats
OUT_HEADER = 3  # rc, threads, cnt
OUT_DATA = 4096
OP_GEMV = 1
MAX_DIM = 64  # the harness matrix buffers hold up to 64 x 64 = 4096 floats


def ensure_harness() -> None:
    """Build build/blas-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/blas-harness"], cwd=REPO_ROOT, check=True)


def run_gemv(
    w: np.ndarray, x: np.ndarray, tmpdir: Path, threads: str = "1"
) -> tuple[int, np.ndarray]:
    """Run BL-GEMV on row-major `w` (n x k) and vector `x` (k); return (rc, y).

    Packs the one input record, runs the harness with the temp in/out paths in
    the environment, and unpacks the Result_Code and the `n` output floats.
    """
    n, k = w.shape
    wf = w.astype(np.float32).ravel()
    xf = x.astype(np.float32).ravel()
    acnt, bcnt, outcnt = n * k, k, n
    data = np.zeros(IN_DATA, dtype=np.float32)
    data[:acnt] = wf
    data[acnt : acnt + bcnt] = xf
    header = struct.pack("<8i", OP_GEMV, 0, 0, k, n, acnt, bcnt, outcnt)
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(header + data.tobytes())

    env = dict(
        os.environ,
        COBOTRON_HARNESS_IN=str(in_path),
        COBOTRON_HARNESS_OUT=str(out_path),
        OPENBLAS_NUM_THREADS=threads,
    )
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(f"blas-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    rc, _threads, cnt = struct.unpack_from("<3i", raw, 0)
    floats = np.frombuffer(raw, dtype="<f4", count=OUT_DATA, offset=OUT_HEADER * 4)
    return rc, floats[:cnt].copy()


def gemv_case(draw) -> tuple[np.ndarray, np.ndarray]:
    """A random n x k float32 `W` and length-k `x`, each element in [-1, 1]."""
    n = draw(st.integers(1, MAX_DIM))
    k = draw(st.integers(1, MAX_DIM))
    seed = draw(st.integers(0, 2**32 - 1))
    rng = np.random.default_rng(seed)
    w = rng.uniform(-1.0, 1.0, size=(n, k)).astype(np.float32)
    x = rng.uniform(-1.0, 1.0, size=k).astype(np.float32)
    return w, x


# --- Property 1 ---------------------------------------------------------------


def property_1_gemv_matches_numpy(run: Run, tmpdir: Path) -> bool:
    """BL-GEMV output matches numpy's float32 `W @ x` under the k-scaled tolerance."""
    title = "Property 1: GEMV matches the numpy float32 reference"

    # Feature: m2-cobol-wrappers, Property 1: GEMV matches the numpy float32 reference
    # **Validates: Requirements 1.1, 1.4**
    @PBT
    @given(st.data())
    def prop(data: st.DataObject) -> None:
        w, x = gemv_case(data.draw)
        n, k = w.shape
        rc, y = run_gemv(w, x, tmpdir)
        assert rc == 0, f"n={n} k={k}: Result_Code {rc}, expected 0"
        assert y.shape == (n,), f"n={n} k={k}: got {y.shape[0]} outputs, expected {n}"
        ref = (w.astype(np.float32) @ x.astype(np.float32)).astype(np.float32)
        ok = np.allclose(y, ref, rtol=1e-4, atol=k * 1e-6)
        if not ok:
            i = int(np.argmax(np.abs(y - ref)))
            raise AssertionError(
                f"n={n} k={k}: y[{i}]={y[i]!r} ref={ref[i]!r} "
                f"absdiff={abs(y[i] - ref[i]):.3e} (rtol=1e-4, atol={k * 1e-6:.3e})"
            )

    return run.property(prop, title)


# --- Property 2 ---------------------------------------------------------------


def exact_gemv_case(draw) -> tuple[np.ndarray, np.ndarray]:
    """An n x k `W` and length-k `x` whose GEMV is exact in float32.

    Every element is a small dyadic rational `int / 8` with the integer in
    [-16, 16], so each product is `int / 64` with numerator ≤ 256. With `k` kept
    small (≤ 16) each dot product sums at most 16 such terms, numerator ≤ 4096,
    far below float32's 2**24 exact-integer limit. So every product and every
    partial sum is representable with no rounding, and the result is exact.
    """
    n = draw(st.integers(1, MAX_DIM))
    k = draw(st.integers(1, 16))
    seed = draw(st.integers(0, 2**32 - 1))
    rng = np.random.default_rng(seed)
    w = (rng.integers(-16, 17, size=(n, k)).astype(np.float32)) / np.float32(8.0)
    x = (rng.integers(-16, 17, size=k).astype(np.float32)) / np.float32(8.0)
    return w, x


def property_2_gemv_bit_exact(run: Run, tmpdir: Path) -> bool:
    """BL-GEMV is bit-identical to the exact float32 reference on dyadic inputs."""
    title = "Property 2: GEMV is bit-exact on exactly-representable inputs"

    # Feature: m2-cobol-wrappers, Property 2: GEMV is bit-exact on exactly-representable inputs
    # **Validates: Requirements 1.3**
    @PBT
    @given(st.data())
    def prop(data: st.DataObject) -> None:
        w, x = exact_gemv_case(data.draw)
        n, k = w.shape
        rc, y = run_gemv(w, x, tmpdir)
        assert rc == 0, f"n={n} k={k}: Result_Code {rc}, expected 0"
        assert y.shape == (n,), f"n={n} k={k}: got {y.shape[0]} outputs, expected {n}"
        ref = (w.astype(np.float32) @ x.astype(np.float32)).astype(np.float32)
        if not np.array_equal(y, ref):
            i = int(np.argmax(np.abs(y - ref)))
            raise AssertionError(
                f"n={n} k={k}: y[{i}]={y[i]!r} ref={ref[i]!r} not bit-identical "
                f"(bits {y[i].tobytes().hex()} vs {ref[i].tobytes().hex()})"
            )

    return run.property(prop, title)


# --- Property 3 ---------------------------------------------------------------


def transpose_sensitive_case(draw) -> tuple[np.ndarray, np.ndarray]:
    """A square `n x n` `W` (n >= 2) with `Wᵀ != W` and `W @ x` clearly != `Wᵀ @ x`.

    `W` is square so both `W @ x` and `Wᵀ @ x` are length-`n` and comparable. We
    reject symmetric draws and draws whose two products are too close, so the
    metamorphic check (matches `W @ x`, fails `Wᵀ @ x`) is always meaningful.
    """
    n = draw(st.integers(2, 16))
    seed = draw(st.integers(0, 2**32 - 1))
    rng = np.random.default_rng(seed)
    for _ in range(64):
        w = rng.uniform(-1.0, 1.0, size=(n, n)).astype(np.float32)
        x = rng.uniform(-1.0, 1.0, size=n).astype(np.float32)
        if np.array_equal(w, w.T):
            continue
        fwd = (w @ x).astype(np.float32)
        bwd = (w.T @ x).astype(np.float32)
        # Require a clear margin so "matches W@x but not Wᵀ@x" is unambiguous.
        if np.max(np.abs(fwd - bwd)) > 0.1:
            return w, x
    # Deterministic fallback that is strongly transpose-sensitive.
    w = np.zeros((2, 2), dtype=np.float32)
    w[0, 1] = np.float32(1.0)
    x = np.array([1.0, -1.0], dtype=np.float32)
    return w, x


def property_3_gemv_uses_w_not_transpose(run: Run, tmpdir: Path) -> bool:
    """BL-GEMV computes `W @ x`, not `Wᵀ @ x` (correct transpose flag and lda=k)."""
    title = "Property 3: GEMV uses W, not its transpose"

    # Feature: m2-cobol-wrappers, Property 3: GEMV uses W, not its transpose
    # **Validates: Requirements 1.2, 3.1, 3.2**
    @PBT
    @given(st.data())
    def prop(data: st.DataObject) -> None:
        w, x = transpose_sensitive_case(data.draw)
        n, k = w.shape
        rc, y = run_gemv(w, x, tmpdir)
        assert rc == 0, f"n={n} k={k}: Result_Code {rc}, expected 0"
        assert y.shape == (n,), f"n={n} k={k}: got {y.shape[0]} outputs, expected {n}"
        fwd = (w.astype(np.float32) @ x.astype(np.float32)).astype(np.float32)
        bwd = (w.astype(np.float32).T @ x.astype(np.float32)).astype(np.float32)
        if not np.allclose(y, fwd, rtol=1e-4, atol=k * 1e-6):
            i = int(np.argmax(np.abs(y - fwd)))
            raise AssertionError(
                f"n={n} k={k}: y[{i}]={y[i]!r} W@x={fwd[i]!r} "
                f"absdiff={abs(y[i] - fwd[i]):.3e} (rtol=1e-4, atol={k * 1e-6:.3e})"
            )
        if np.allclose(y, bwd, rtol=1e-4, atol=k * 1e-6):
            raise AssertionError(
                f"n={n} k={k}: output matches Wᵀ@x too; cannot prove W@x was used "
                f"(max|W@x - Wᵀ@x|={np.max(np.abs(fwd - bwd)):.3e})"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="blas-gemv-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_1_gemv_matches_numpy(run, tmpdir)
        property_2_gemv_bit_exact(run, tmpdir)
        property_3_gemv_uses_w_not_transpose(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
