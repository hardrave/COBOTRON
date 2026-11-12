"""RMSNorm property tests for the M5 forward pass (task 2.2).

These drive `build/forward-harness` in `rmsnorm` mode (task 2.1), which reads
one generated case from a binary input file, prefills RN-OUT with a sentinel,
CALLs `RN-NORM`, and writes the Result_Code and the 2048 output floats to a
binary output file. The harness never loads weights in this mode, so each run
is a cheap subprocess.

Two properties, each a `@given` function run through `Run.property`; `main`
runs them in order and ends with a single `Run.finish`, printing
`RMSNORM-PROP TESTS: all passed` on success (exit 0).

Property 1 proves RMSNorm applies ONE common gain to every element: since
out(i) = in(i) * gain * weight(i) with a single scalar gain, the cross product
out(i)*in(j)*weight(j) equals out(j)*in(i)*weight(i) for every index pair.
Property 2 proves a wrong length is rejected (-1) with the output untouched
(every element stays the prefilled sentinel). The recorded `attn_norm`
tolerance (rtol=1e-4, atol=1e-5, docs/testing.md) bounds Property 1; it is
never widened. The Oracle/reference is authoritative: a disagreement beyond
tolerance is a COBOL defect, not a tolerance to loosen.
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

HIDDEN = 2048  # Hidden_Size: the one length RN-NORM accepts
EPS = 1e-5  # RMSNorm_Epsilon from the model header
# attn_norm / ffn_norm / final_norm tolerance recorded in docs/testing.md.
RTOL = 1e-4
ATOL = 1e-5

# `rmsnorm` input record (16416 bytes), matching tests/cobol/forward-harness.cob:
#   mode   16s  "rmsnorm" space-padded   eps d   len i   fill f
#   in     f32[2048]                     weight  f32[2048]
# `rmsnorm` output record (8196 bytes): status i32, out f32[2048].
MODE = b"rmsnorm".ljust(16)  # COBOL compares PIC X(16) space-padded, not NUL
IN_HEADER = struct.Struct("<16sdif")  # 32 bytes


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def run_rmsnorm(
    in_vec: np.ndarray,
    weight_vec: np.ndarray,
    length: int,
    fill: float,
    tmpdir: Path,
    eps: float = EPS,
) -> tuple[int, np.ndarray]:
    """Drive the harness `rmsnorm` mode; return (Result_Code, 2048 output floats).

    `in_vec`/`weight_vec` are packed as 2048 float32 each regardless of `length`
    (the fixed-size COMP-1 OCCURS 2048 records hold them); `length` is the RN-LEN
    the operator validates, and `fill` is the sentinel prefilled into RN-OUT so
    the reject path's "output unchanged" is observable.
    """
    in32 = np.asarray(in_vec, dtype="<f4")
    w32 = np.asarray(weight_vec, dtype="<f4")
    assert in32.size == HIDDEN and w32.size == HIDDEN
    record = (
        IN_HEADER.pack(MODE, float(eps), int(length), float(fill)) + in32.tobytes() + w32.tobytes()
    )
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    out = np.frombuffer(raw, dtype="<f4", count=HIDDEN, offset=4).copy()
    return status, out


# --- Property 1 ---------------------------------------------------------------


def property_1_common_gain(run: Run, tmpdir: Path) -> bool:
    """RMSNorm applies one common gain: out(i)*in(j)*w(j) == out(j)*in(i)*w(i)."""
    title = "Property 1: RMSNorm applies one common gain to every element"

    # Feature: m5-forward-pass, Property 1: RMSNorm applies one common gain to every element
    # **Validates: Requirements 1.4**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        rng = np.random.default_rng(seed)
        in_vec = rng.uniform(-1.0, 1.0, size=HIDDEN).astype(np.float32)
        weight = rng.uniform(-1.0, 1.0, size=HIDDEN).astype(np.float32)
        status, out = run_rmsnorm(in_vec, weight, HIDDEN, 0.0, tmpdir)
        assert status == 0, f"seed={seed}: Result_Code {status}, expected 0"
        assert out.size == HIDDEN, f"seed={seed}: got {out.size} outputs, expected {HIDDEN}"

        # Many random index pairs probe the single-gain invariant per run.
        i = rng.integers(0, HIDDEN, size=256)
        j = rng.integers(0, HIDDEN, size=256)
        out64 = out.astype(np.float64)
        in64 = in_vec.astype(np.float64)
        w64 = weight.astype(np.float64)
        lhs = out64[i] * in64[j] * w64[j]
        rhs = out64[j] * in64[i] * w64[i]
        if not np.allclose(lhs, rhs, rtol=RTOL, atol=ATOL):
            bad = int(np.argmax(np.abs(lhs - rhs)))
            raise AssertionError(
                f"seed={seed}: i={int(i[bad])} j={int(j[bad])} "
                f"out(i)*in(j)*w(j)={lhs[bad]:.6e} out(j)*in(i)*w(i)={rhs[bad]:.6e} "
                f"absdiff={abs(lhs[bad] - rhs[bad]):.3e} (rtol={RTOL}, atol={ATOL})"
            )

    return run.property(prop, title)


# --- Property 2 ---------------------------------------------------------------


def property_2_rejects_wrong_length(run: Run, tmpdir: Path) -> bool:
    """RMSNorm rejects a length != 2048 with -1 and leaves the output unchanged."""
    title = "Property 2: RMSNorm rejects a wrong-length vector without writing output"

    sentinel = np.float32(-98765.5)  # distinctive value prefilled into RN-OUT

    # Feature: m5-forward-pass,
    # Property 2: RMSNorm rejects a wrong-length vector without writing output
    # **Validates: Requirements 1.7**
    @PBT
    @given(
        st.integers(0, 4096).filter(lambda n: n != HIDDEN),
        st.integers(0, 2**32 - 1),
    )
    def prop(length: int, seed: int) -> None:
        rng = np.random.default_rng(seed)
        in_vec = rng.uniform(-1.0, 1.0, size=HIDDEN).astype(np.float32)
        weight = rng.uniform(-1.0, 1.0, size=HIDDEN).astype(np.float32)
        status, out = run_rmsnorm(in_vec, weight, length, float(sentinel), tmpdir)
        assert status == -1, f"length={length}: Result_Code {status}, expected -1"
        # The reject path writes nothing, so every output stays the sentinel.
        if not np.array_equal(out, np.full(HIDDEN, sentinel, dtype=np.float32)):
            bad = int(np.argmax(out != sentinel))
            raise AssertionError(
                f"length={length}: output changed at index {bad}: "
                f"got {out[bad]!r}, expected sentinel {sentinel!r}"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="rmsnorm-prop-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_1_common_gain(run, tmpdir)
        property_2_rejects_wrong_length(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
