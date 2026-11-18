"""Preservation property test for the SwiGLU EXP-overflow bugfix.

Feature: ffn-swiglu-exp-overflow, Property 2 (bugfix task 2).

This drives `build/forward-harness` `ffn` mode (the same `run_ffn` idiom as
tests/python/test_ffn_prop.py and tests/python/test_ffn_exp_overflow.py): it
fills FN-GATE(1..2048)/FN-UP(1..2048) from two 2048-float vectors, zeros the
remaining channels, CALLs FN-SWIGLU over the full 8192-channel
Intermediate_Size, and returns the Result_Code and the first 2048 outputs. The
harness never loads weights in this mode, so each run is a cheap subprocess
(well under a minute).

Property 2 (Preservation): for a SwiGLU input where the bug condition does NOT
hold (every gate channel is inside the float32 exp-safe range,
|-gate| <= ln(FLT_MAX)), FN-SWIGLU SHALL produce, for every channel, the
numpy/transformers float32 `silu_mul(gate, up)` reference, and zero-gate
channels SHALL be exactly 0.0. This is the baseline the fix must preserve: the
safe-range path stays bit-identical, so the greedy acceptance ids and the
Oracle `swiglu` agreement are unchanged.

Observation-first methodology: the safe-range outputs are observed on the
UNFIXED binary first (where they already match the numpy reference, exactly as
test_ffn_prop proves in [-10, 10]), and the test asserts those same outputs.
This test therefore PASSES on both the unfixed and the fixed binary.

The generator stays in [-80, 80], strictly inside ln(FLT_MAX) ~= 88.72284, so
no channel ever drives FUNCTION EXP out of its safe range and triggers the
EXP abort; exact zeros are sprinkled in so the SiLU(0) = 0 case is always
exercised. The recorded `swiglu` tolerance (rtol=1e-3, atol=0.002048,
docs/testing.md) bounds the non-zero channels and is never widened.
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

# Safe-range bound for the generated gate/up. 80 is strictly inside
# ln(FLT_MAX) ~= 88.72284, so FUNCTION EXP is never handed an out-of-range
# argument and the EXP abort is never triggered: this is the range the fix
# must leave bit-identical.
SAFE_RANGE = 80.0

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
    with np.errstate(over="ignore"):
        sig = (one / (one + np.exp(-g))).astype(np.float32)
    return (g * sig * u).astype(np.float32)


# --- Property 2 ---------------------------------------------------------------


def property_2_preserve_safe_range(run: Run, tmpdir: Path) -> bool:
    """Safe-range SwiGLU: out(i) == SiLU(gate(i)) * up(i), SiLU(0)*up == 0."""
    title = "Property 2: safe-range SwiGLU is reference-correct and unchanged"

    # Feature: ffn-swiglu-exp-overflow, Property 2
    # **Validates: Requirements 3.1, 3.2, 3.3, 3.4**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        rng = np.random.default_rng(seed)
        # Safe range [-80, 80], strictly inside ln(FLT_MAX): FUNCTION EXP is
        # never driven out of its safe range, so this is exactly the path the
        # fix must leave bit-identical. Negatives and positives are both
        # covered.
        gate = rng.uniform(-SAFE_RANGE, SAFE_RANGE, size=CHANNELS).astype(np.float32)
        up = rng.uniform(-SAFE_RANGE, SAFE_RANGE, size=CHANNELS).astype(np.float32)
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
    with tempfile.TemporaryDirectory(prefix="ffn-preserve-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_2_preserve_safe_range(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
