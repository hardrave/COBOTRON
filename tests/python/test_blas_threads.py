"""Thread-independence property for the BLAS wrapper (M2 task 7.8).

The OpenBLAS products the wrapper CALLs must depend only on their inputs, not
on how many threads OpenBLAS spreads the work over. This driver generates small
GEMV and GEMM cases, runs `build/blas-harness` on the *same* input bytes twice,
once under `OPENBLAS_NUM_THREADS=1` and once under `=4`, and asserts the two
runs produce byte-for-byte identical output records (so the Result_Code and
every result float agree exactly).

The cases stay small for speed; the full-size 2048x2048 thread-invariance bar
lives in the `test-blas` gate driver (task 2.2), so this per-task property run
stays well under a minute. The harness binary record layout is documented in
`tests/cobol/blas-harness.cob`.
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

from tools.checkpoint import REPO_ROOT

HARNESS = REPO_ROOT / "build" / "blas-harness"

# blas-harness binary layout (see its header comment): fixed-length records.
IN_HEADER = struct.Struct("<8i")  # op, flags, m, k, n, acnt, bcnt, outcnt
IN_DATA = 8192  # f32 slots for the two input buffers
IN_SIZE = IN_HEADER.size + IN_DATA * 4
OUT_HEADER = struct.Struct("<3i")  # rc, threads, cnt
OUT_DATA = 4096  # f32 slots for the result
OUT_SIZE = OUT_HEADER.size + OUT_DATA * 4

OP_GEMV = 1
OP_GEMM = 2


@st.composite
def blas_cases(draw):
    """One small GEMV or GEMM case, packed as the harness input record bytes.

    A seed drives a numpy RandomState so hypothesis does not have to draw up to
    a thousand floats itself; dimensions are small for a fast per-task run.
    """
    op = draw(st.sampled_from((OP_GEMV, OP_GEMM)))
    rng = np.random.RandomState(draw(st.integers(0, 2**32 - 1)))
    if op == OP_GEMV:
        n = draw(st.integers(1, 32))
        k = draw(st.integers(1, 32))
        m = 0
        a = rng.uniform(-1.0, 1.0, size=n * k)
        b = rng.uniform(-1.0, 1.0, size=k)
        acnt, bcnt, outcnt = n * k, k, n
    else:
        m = draw(st.integers(1, 16))
        k = draw(st.integers(1, 16))
        n = draw(st.integers(1, 16))
        a = rng.uniform(-1.0, 1.0, size=m * k)
        b = rng.uniform(-1.0, 1.0, size=k * n)
        acnt, bcnt, outcnt = m * k, k * n, m * n

    data = np.zeros(IN_DATA, dtype="<f4")
    data[:acnt] = a.astype("<f4")
    data[acnt : acnt + bcnt] = b.astype("<f4")
    header = IN_HEADER.pack(op, 0, m, k, n, acnt, bcnt, outcnt)
    record = header + data.tobytes()
    assert len(record) == IN_SIZE, f"packed input is {len(record)} bytes, expected {IN_SIZE}"
    return op, m, k, n, record


def _run_harness(record: bytes, threads: int) -> tuple[int, bytes]:
    """Run build/blas-harness on `record` under OPENBLAS_NUM_THREADS=threads.

    Returns (process exit status, output-file bytes). The two file paths and the
    thread count are passed through the environment, exactly as the harness and
    the Makefile's `test-blas` target do.
    """
    with tempfile.TemporaryDirectory(dir=str(REPO_ROOT / "build")) as d:
        in_path = Path(d) / "in.bin"
        out_path = Path(d) / "out.bin"
        in_path.write_bytes(record)
        env = os.environ.copy()
        env["OPENBLAS_NUM_THREADS"] = str(threads)
        env["COBOTRON_HARNESS_IN"] = str(in_path)
        env["COBOTRON_HARNESS_OUT"] = str(out_path)
        proc = subprocess.run([str(HARNESS)], env=env, capture_output=True)
        out = out_path.read_bytes() if out_path.exists() else b""
        return proc.returncode, out


def _describe(record: bytes, out: bytes) -> str:
    op, _, m, k, n, _, _, _ = IN_HEADER.unpack(record[: IN_HEADER.size])
    shape = f"op={op} m={m} k={k} n={n}"
    if len(out) >= OUT_HEADER.size:
        rc, threads, cnt = OUT_HEADER.unpack(out[: OUT_HEADER.size])
        return f"{shape} rc={rc} threads={threads} cnt={cnt}"
    return f"{shape} (short output: {len(out)} bytes)"


# Feature: m2-cobol-wrappers, Property 7: BLAS products are independent of the thread count
def property_7_thread_independence(run: Run) -> None:
    """**Validates: Requirements 1.5, 3.6**"""
    title = "Property 7: BLAS products are independent of the thread count"
    if not run.check(HARNESS.is_file(), f"{title}: {HARNESS} is missing (make build/blas-harness)"):
        return
    failures_before = run.failures

    @PBT
    @given(blas_cases())
    def thread_count_does_not_change_output(case) -> None:
        _op, _m, _k, _n, record = case
        rc1, out1 = _run_harness(record, 1)
        rc4, out4 = _run_harness(record, 4)
        assert rc1 == 0, f"harness exited {rc1} under 1 thread: {_describe(record, out1)}"
        assert rc4 == 0, f"harness exited {rc4} under 4 threads: {_describe(record, out4)}"
        assert len(out1) == OUT_SIZE, f"1-thread output is {len(out1)} bytes, expected {OUT_SIZE}"
        assert len(out4) == OUT_SIZE, f"4-thread output is {len(out4)} bytes, expected {OUT_SIZE}"
        if out1 != out4:
            first = next(i for i in range(OUT_SIZE) if out1[i] != out4[i])
            raise AssertionError(
                f"output bytes differ at byte {first}: "
                f"1-thread {_describe(record, out1)} vs 4-thread {_describe(record, out4)}"
            )

    run.property(thread_count_does_not_change_output, title)
    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_7_thread_independence(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
