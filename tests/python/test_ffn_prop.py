"""SwiGLU property test for the M5 forward pass (task 6.2).

This drives `build/forward-harness` in `ffn` mode (task 6.1), which reads one
generated case from a binary input file, fills FN-GATE(1..2048) from the first
supplied vector and FN-UP(1..2048) from the second, zeros channels 2049..8192,
CALLs `FN-SWIGLU` over the full 8192-channel Intermediate_Size, and writes the
Result_Code and the first 2048 output floats to a binary output file. The
harness never loads weights in this mode, so each run is a cheap subprocess.

One property, run through `Run.property`; `main` runs it and ends with a single
`Run.finish`, printing `FFN-PROP TESTS: all passed` on success (exit 0).

Property 9 proves the SwiGLU activation is elementwise: channel i depends only
on gate(i) and up(i), out(i) = SiLU(gate(i)) * up(i) with SiLU(z) =
z * (1 / (1 + exp(-z))). Because it is elementwise, the first 2048 channels the
harness returns prove the property for all 8192. The generated gate includes
exact zeros so the SiLU(0) = 0 case is exercised: SiLU(0) = 0, so SiLU(0)*up is
exactly 0 for any up, which the test asserts bit-exact (not merely within
tolerance). The recorded `swiglu` tolerance (rtol=1e-3, atol=0.002048,
docs/testing.md) bounds the non-zero channels; it is never widened. The
Oracle/reference is authoritative: a disagreement beyond tolerance is a COBOL
defect, not a tolerance to loosen.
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

# The harness `ffn` mode exposes the first 2048 of the 8192 SwiGLU channels;
# because SwiGLU is elementwise, those 2048 prove the property for all 8192.
CHANNELS = 2048
# `swiglu` tolerance recorded in docs/testing.md; never widened.
RTOL = 1e-3
ATOL = 0.002048

# `ffn` input record (16416 bytes), matching tests/cobol/forward-harness.cob:
#   mode   16s  "ffn" space-padded   eps d (unused)   len i (unused)
#   fill   f (unused)                gate f32[2048]    up   f32[2048]
# `ffn` output record (8196 bytes): status i32, out f32[2048].
MODE = b"ffn".ljust(16)  # COBOL compares PIC X(16) space-padded, not NUL
IN_HEADER = struct.Struct("<16sdif")  # 32 bytes; eps/len/fill unused by DO-FFN


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def run_ffn(
    gate_vec: np.ndarray,
    up_vec: np.ndarray,
    tmpdir: Path,
) -> tuple[int, np.ndarray]:
    """Drive the harness `ffn` mode; return (Result_Code, 2048 output floats).

    `gate_vec`/`up_vec` are packed as 2048 float32 each (the first 2048 of the
    8192 SwiGLU channels; the harness zeros the rest), landing in FN-GATE and
    FN-UP; the returned vector is FN-OUT(1..2048) after FN-SWIGLU.
    """
    g32 = np.asarray(gate_vec, dtype="<f4")
    u32 = np.asarray(up_vec, dtype="<f4")
    assert g32.size == CHANNELS and u32.size == CHANNELS
    record = IN_HEADER.pack(MODE, 0.0, 0, 0.0) + g32.tobytes() + u32.tobytes()
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    out = np.frombuffer(raw, dtype="<f4", count=CHANNELS, offset=4).copy()
    return status, out


def silu_mul(gate: np.ndarray, up: np.ndarray) -> np.ndarray:
    """SiLU(gate) * up in float32: SiLU(z) = z * (1 / (1 + exp(-z)))."""
    g = np.asarray(gate, dtype=np.float32)
    u = np.asarray(up, dtype=np.float32)
    one = np.float32(1.0)
    sig = (one / (one + np.exp(-g))).astype(np.float32)
    return (g * sig * u).astype(np.float32)


# --- Property 9 ---------------------------------------------------------------


def property_9_elementwise_swiglu(run: Run, tmpdir: Path) -> bool:
    """SwiGLU is elementwise: out(i) == SiLU(gate(i)) * up(i), SiLU(0)*up == 0."""
    title = "Property 9: SwiGLU is elementwise SiLU(gate) x up"

    # Feature: m5-forward-pass, Property 9: SwiGLU is elementwise SiLU(gate) x up
    # **Validates: Requirements 6.1, 6.2, 6.3**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        rng = np.random.default_rng(seed)
        # Modest magnitudes exercise negatives and positives without pushing
        # exp(-gate) past the float32 range; the property is about the shape of
        # the activation, not float32 overflow behaviour.
        gate = rng.uniform(-10.0, 10.0, size=CHANNELS).astype(np.float32)
        up = rng.uniform(-10.0, 10.0, size=CHANNELS).astype(np.float32)
        # Sprinkle exact zeros into gate so SiLU(0) = 0 is always exercised.
        n_zero = int(rng.integers(1, 17))
        zero_idx = rng.choice(CHANNELS, size=n_zero, replace=False)
        gate[zero_idx] = np.float32(0.0)

        status, out = run_ffn(gate, up, tmpdir)
        assert status == 0, f"seed={seed}: Result_Code {status}, expected 0"
        assert out.size == CHANNELS, f"seed={seed}: got {out.size} outputs, expected {CHANNELS}"

        ref = silu_mul(gate, up)
        if not np.allclose(out, ref, rtol=RTOL, atol=ATOL):
            diff = np.abs(out.astype(np.float64) - ref.astype(np.float64))
            bad = int(np.argmax(diff))
            raise AssertionError(
                f"seed={seed}: channel {bad} gate={gate[bad]:.6e} up={up[bad]:.6e} "
                f"cobol={out[bad]:.6e} ref=SiLU(gate)*up={ref[bad]:.6e} "
                f"absdiff={diff[bad]:.3e} (rtol={RTOL}, atol={ATOL})"
            )

        # SiLU(0) = 0 exactly, so every zero-gate channel must be exactly 0.0
        # regardless of its up value (0 * up == 0).
        zero_out = out[zero_idx]
        if not np.all(zero_out == 0.0):
            k = int(np.argmax(zero_out != 0.0))
            bad = int(zero_idx[k])
            raise AssertionError(
                f"seed={seed}: SiLU(0)*up not exactly 0 at channel {bad}: "
                f"gate=0 up={up[bad]:.6e} cobol={out[bad]!r}, expected 0.0"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="ffn-prop-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_9_elementwise_swiglu(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
