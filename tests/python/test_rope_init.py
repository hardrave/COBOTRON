"""RoPE_Init example/integration test for the M5 forward pass (task 3.1).

This drives `build/forward-harness` in two modes added by task 3.1:

- `rope-tables`: WL-LOAD the committed Weight_File, CALL `RP-INIT`, and write
  the full RoPE cosine then sine tables (2 x 2048 x 32 float32 = 524,288 bytes)
  to the output path as a Raw_Float32_Dump. The test reads that dump and
  compares it element-wise to the Oracle `--rope-table-ref` (the `[2, 2048, 32]`
  cos/sin tables from `tools.oracle.write_rope_table_reference`) under the
  recorded RoPE-table Comparison_Tolerance (R2.6).
- `rope-noload`: CALL `RP-INIT` with no load active. The pre-init guard (R2.7)
  requires Result_Code -1, no table built, and `RP-READY` left not-ready; the
  harness reports the Result_Code and whether `RP-READY` became "Y".

Recorded tolerance (docs/testing.md), never widened: rtol=1e-3, atol=1e-3. The
dominant gap is not accumulation but the Oracle's reference rounding its RoPE
angle `p * inv_freq` to float32 before cos/sin, which at the largest angles
(~2000 rad for the low pair indices, where a float32 ULP is ~1.2e-4) plus the
float32-vs-double inverse-frequency difference over 2047 positions bounds the
per-element error at a few x1e-4 (measured ~1.4e-4). The Oracle is
authoritative: a disagreement beyond tolerance is a COBOL defect to fix, never
a tolerance to loosen.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import Run, driver_name

from tools.convert_weights import DEFAULT_OUT_DIR, OUT_NAME
from tools.oracle import write_rope_table_reference
from tools.weight_format import open_weights

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "forward-harness"
WEIGHTS = DEFAULT_OUT_DIR / OUT_NAME

# RoPE cos/sin table Comparison_Tolerance, recorded in docs/testing.md.
RTOL = 1e-3
ATOL = 1e-3

TABLE_SHAPE = (2, 2048, 32)
TABLE_COUNT = 2 * 2048 * 32  # 131072

# The forward-harness input record is a fixed 16416-byte record (see
# forward-harness.cob); `rope-tables` / `rope-noload` use only the 16-byte mode
# field, so the remaining header and the two 2048-float vectors are zero-filled.
IN_HEADER = struct.Struct("<16sdif")  # mode, eps, len, fill  (32 bytes)
IN_PAD = b"\x00" * (2048 * 4 * 2)  # the two unused float vectors


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def _input_record(mode: bytes) -> bytes:
    return IN_HEADER.pack(mode.ljust(16), 0.0, 0, 0.0) + IN_PAD


def run_harness(mode: bytes, tmpdir: Path) -> Path:
    """Drive one harness mode; return the path to the output file it wrote."""
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(_input_record(mode))
    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run(
        [str(HARNESS)], env=env, capture_output=True, text=True, timeout=120, cwd=REPO_ROOT
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")
    return out_path


def reference_tables(tmpdir: Path) -> np.ndarray:
    """The Oracle `--rope-table-ref` tables, `[2, 2048, 32]` float32, flattened.

    The writer derives the tables from the Architecture_Constants, not the
    weight values (its docstring), so the mapping is opened without the slow
    payload hash purely to match the real `--rope-table-ref` invocation.
    """
    ref_path = tmpdir / "rope_table_ref.npy"
    with open_weights(WEIGHTS, verify_payload=False) as weights:
        count = write_rope_table_reference(weights, ref_path)
    assert count == TABLE_COUNT, f"reference wrote {count} values, expected {TABLE_COUNT}"
    ref = np.load(ref_path)
    assert ref.shape == TABLE_SHAPE, f"reference shape {ref.shape}, expected {TABLE_SHAPE}"
    return np.ascontiguousarray(ref, dtype=np.float32).ravel()


def check_tables(run: Run, tmpdir: Path) -> None:
    """R2.6: the COBOL RP-INIT tables match the Oracle element-wise within tolerance."""
    title = "RoPE tables match the Oracle cos/sin reference (all 2048 x 32, cos and sin)"
    out_path = run_harness(b"rope-tables", tmpdir)
    cobol = np.fromfile(out_path, dtype="<f4")
    if not run.check(
        cobol.size == TABLE_COUNT,
        f"{title}: COBOL dump has {cobol.size} values, expected {TABLE_COUNT}",
    ):
        return
    ref = reference_tables(tmpdir)
    diff = np.abs(cobol.astype(np.float64) - ref.astype(np.float64))
    j = int(diff.argmax())
    max_abs = float(diff[j])
    if not np.allclose(cobol, ref, rtol=RTOL, atol=ATOL):
        run.check(
            False,
            f"{title}: tables differ, max abs {max_abs:.3e} at flat index {j} "
            f"(got {float(cobol[j])}, expected {float(ref[j])}, rtol={RTOL}, atol={ATOL})",
        )
        return
    print(f"ok {title} (max abs diff {max_abs:.3e}, within rtol={RTOL}, atol={ATOL})", flush=True)


def check_pre_init_guard(run: Run, tmpdir: Path) -> None:
    """R2.7: RP-INIT before a load returns -1 and leaves RP-READY not-ready."""
    title = "RP-INIT before a successful load is rejected (-1, no table, not ready)"
    out_path = run_harness(b"rope-noload", tmpdir)
    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    (ready_flag,) = struct.unpack_from("<f", raw, 4)
    ok = run.check(status == -1, f"{title}: Result_Code {status}, expected -1")
    ok = (
        run.check(ready_flag == 0.0, f"{title}: RP-READY flag {ready_flag}, expected 0 (not ready)")
        and ok
    )
    if ok:
        print(f"ok {title}", flush=True)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="rope-init-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        check_tables(run, tmpdir)
        check_pre_init_guard(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
