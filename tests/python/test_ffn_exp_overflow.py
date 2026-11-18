"""Bug condition exploration test for the SwiGLU EXP-overflow abort.

Feature: ffn-swiglu-exp-overflow, Property 1 (bugfix task 1).

This drives `build/forward-harness` `ffn` mode (the same `run_ffn` idiom as
tests/python/test_ffn_prop.py): it fills FN-GATE(1..2048)/FN-UP(1..2048) from
two 2048-float vectors, zeros the remaining channels, CALLs FN-SWIGLU over the
full 8192-channel Intermediate_Size, and returns the Result_Code and the first
2048 outputs. The harness never loads weights in this mode, so each run is a
cheap subprocess (well under a minute).

Property 1 (Bug Condition / Expected Behavior): for a SwiGLU input where some
gate channel has a large magnitude (|-gate| > ln(FLT_MAX)), FN-SWIGLU SHALL
return Result_Code 0 without aborting and produce, for every channel, the numpy
float32 `silu_mul(gate, up)` reference, which saturates to 0 on the overflow
side (gate <= -ln(FLT_MAX)) and to gate*up on the positive side.

On the UNFIXED cobol/ffn.cob this test MUST FAIL. FN-SWIGLU calls GnuCOBOL's
intrinsic FUNCTION EXP on FN-NEG = 0 - gate, and GnuCOBOL 3.1.2 cannot evaluate
FUNCTION EXP safely for a large-magnitude argument: gate = -1e12 aborts with
`fatal arithmetic error (signal SIGFPE)` (traceback `Last statement of FFN
unknown`), and other large finite magnitudes abort with an allocation failure /
double free. The harness subprocess exits on a signal, `run_ffn` raises, and
the driver reports the failed run instead of printing
`FFN-EXP-OVERFLOW TESTS: all passed`. That failure confirms the bug exists; the
same test validates the fix (bugfix task 3.2) once FN-SWIGLU saturates instead
of calling FUNCTION EXP out of range.

The bug is deterministic in the gate value, so the property is scoped to the
concrete confirmed-failing magnitudes (design: Exploratory Bug Condition
Checking): gate[0] = -1e12 (the exact SIGFPE reproducer) plus +/-1e12, +/-1e20,
and values near +/-FLT_MAX, each with a representative up over a safe
background. The recorded `swiglu` tolerance (rtol=1e-3, atol=0.002048,
docs/testing.md) bounds the non-overflow channels and is never widened;
overflow-side channels must be exactly 0.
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
# because SwiGLU is elementwise, those 2048 carry the large-gate channel.
CHANNELS = 2048
# `swiglu` tolerance recorded in docs/testing.md; never widened.
RTOL = 1e-3
ATOL = 0.002048

# ln(FLT_MAX) = ln(3.4028235e38) ~= 88.72284: float32 expf is finite only for
# |x| <= this. For gate <= -LN_FLT_MAX, exp(-gate) overflows and SiLU(gate)=0.
LN_FLT_MAX = 88.72284
FLT_MAX = float(np.finfo(np.float32).max)  # 3.4028235e38

# Concrete confirmed-failing magnitudes (design Bug Details / Exploratory Bug
# Condition Checking): -1e12 reproduces the exact SIGFPE signature; the others
# cover both signs and a value near +/-FLT_MAX. Every one hands FUNCTION EXP a
# large-magnitude argument (FN-NEG = -gate) on the unfixed binary.
LARGE_GATES = [
    -1e12,  # the exact SIGFPE reproducer (overflow side, out = 0)
    1e12,  # positive side, out = gate * up
    -1e20,  # overflow side
    1e20,  # positive side
    -FLT_MAX,  # near the float32 limit, overflow side
    FLT_MAX,  # near the float32 limit, positive side
    -0.5 * FLT_MAX,  # near FLT_MAX, overflow side
    0.5 * FLT_MAX,  # near FLT_MAX, positive side
]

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
    FN-UP; the returned vector is FN-OUT(1..2048) after FN-SWIGLU. A subprocess
    that exits non-zero (e.g. aborts via SIGFPE/SIGABRT) raises RuntimeError,
    which the exploration property observes as the bug.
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


# --- Property 1 ---------------------------------------------------------------


def property_1_large_gate_swiglu(run: Run, tmpdir: Path) -> bool:
    """SwiGLU on a large-magnitude gate channel: finite, rc 0, reference-correct."""
    title = "Property 1: SwiGLU is finite and reference-correct for large gate"

    # Feature: ffn-swiglu-exp-overflow, Property 1
    # **Validates: Requirements 1.1, 1.2, 1.3**
    @PBT
    @given(st.sampled_from(LARGE_GATES), st.integers(0, 2**32 - 1))
    def prop(large_gate: float, seed: int) -> None:
        rng = np.random.default_rng(seed)
        # Safe background so the vector is realistic; the large-magnitude
        # channel is the one that drives FUNCTION EXP out of its safe range.
        gate = rng.uniform(-5.0, 5.0, size=CHANNELS).astype(np.float32)
        up = rng.uniform(-2.0, 2.0, size=CHANNELS).astype(np.float32)
        # Channel 0 carries the confirmed-failing large-magnitude gate with a
        # representative non-zero up, so "out = 0 on the overflow side" is
        # proven to hold independent of the up value. |up| <= 1 keeps the
        # positive-side reference (gate*up) finite near FLT_MAX.
        gate[0] = np.float32(large_gate)
        up[0] = np.float32(1.0 if rng.random() < 0.5 else -1.0)

        status, out = run_ffn(gate, up, tmpdir)
        assert status == 0, (
            f"large_gate={large_gate:.3e} seed={seed}: Result_Code {status}, expected 0"
        )
        assert out.size == CHANNELS, f"seed={seed}: got {out.size} outputs, expected {CHANNELS}"

        ref = silu_mul(gate, up)
        if not np.allclose(out, ref, rtol=RTOL, atol=ATOL):
            diff = np.abs(out.astype(np.float64) - ref.astype(np.float64))
            bad = int(np.argmax(diff))
            raise AssertionError(
                f"large_gate={large_gate:.3e} seed={seed}: channel {bad} "
                f"gate={gate[bad]:.6e} up={up[bad]:.6e} cobol={out[bad]:.6e} "
                f"ref=SiLU(gate)*up={ref[bad]:.6e} absdiff={diff[bad]:.3e} "
                f"(rtol={RTOL}, atol={ATOL})"
            )

        # Overflow side: gate <= -ln(FLT_MAX) -> exp(-gate) overflows ->
        # sigmoid = 0 -> SiLU(gate) = 0, so out must be exactly 0.0.
        overflow = gate <= np.float32(-LN_FLT_MAX)
        if np.any(overflow):
            over_out = out[overflow]
            if not np.all(over_out == 0.0):
                k = int(np.argmax(over_out != 0.0))
                bad = int(np.flatnonzero(overflow)[k])
                raise AssertionError(
                    f"large_gate={large_gate:.3e} seed={seed}: overflow-side channel "
                    f"{bad} gate={gate[bad]:.6e} up={up[bad]:.6e} cobol={out[bad]!r}, "
                    f"expected exactly 0.0"
                )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="ffn-exp-overflow-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_1_large_gate_swiglu(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
