"""KV_Cache example/integration test for the M5 forward pass (task 4.1).

This drives `build/forward-harness` in the `kv` mode (task 4.1), which runs a
whole KV_Cache scenario in one process (the cache lives in KV-CACHE's
WORKING-STORAGE and does not persist between harness runs, so the reset, the
store, the out-of-range probes and the reads must all happen in a single
invocation). For a given (layer, position, 512-float key, 512-float value) the
harness: resets, stores the valid row, runs four out-of-range store probes and
two out-of-range read probes (all must be rejected without disturbing the
stored row), reads the slot back (proving both the round-trip and that the row
survived the probes), then resets again and reads the same slot (which must now
return nothing).

The test asserts, on a small deterministic set of (layer, position) slots:
- store then read returns the exact key and value bytes (R4.2, R4.3);
- every out-of-range layer/position store and read returns -1, with the
  out-of-range reads handing back NULL pointers and the stored row left intact
  (R4.1, R4.6);
- after a reset, a read of a previously stored position returns nothing (R4.4).

The read-back is compared bit-for-bit: KV-STORE copies float32 rows verbatim,
so there is no tolerance here. Result_Code flags come back as COMP-1 holding
exactly 0.0 or -1.0 (both exact in float32).
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import Run, driver_name

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "forward-harness"

KV_ROW = 512  # KV_Head_Count (8) x Head_Dim (64): one position's key/value row

# The forward-harness input record is a fixed 16416-byte record (see
# forward-harness.cob). The `kv` mode reads the layer from the i32 `len` field
# and the position from the i32 that redefines the `fill` field, the key from
# the first 512 floats of VEC1, and the value from the first 512 of VEC2.
MODE = b"kv".ljust(16)  # COBOL compares PIC X(16) space-padded, not NUL
IN_HEADER = struct.Struct("<16sdii")  # mode, eps(unused), layer, pos  (32 bytes)
HIDDEN = 2048  # each input vector is a fixed COMP-1 OCCURS 2048 group

# Output float indices (0-based within the 2048-float FH-OUT-VEC, after the
# i32 status), mirroring the DO-KV layout in forward-harness.cob.
I_READBACK_KEY = 0  # [0..511]    read-back key row (valid read)
I_READBACK_VAL = 512  # [512..1023] read-back value row (valid read)
I_RESET1 = 1024  # reset Result_Code              expect 0
I_STORE = 1025  # valid-store Result_Code        expect 0
I_OOB_STORE_LAYER_HI = 1026  # layer 16           expect -1
I_OOB_STORE_LAYER_LO = 1027  # layer -1           expect -1
I_OOB_STORE_POS_HI = 1028  # position 2048        expect -1
I_OOB_STORE_POS_LO = 1029  # position -1          expect -1
I_OOB_READ_LAYER_HI = 1030  # layer 16            expect -1
I_OOB_READ_POS_HI = 1031  # position 2048         expect -1
I_READ = 1032  # valid-read Result_Code          expect 0
I_RESET2 = 1033  # second-reset Result_Code       expect 0
I_READ_AFTER_RESET = 1034  # read-after-reset     expect -1
I_OOB_READ_PTR_NULL = 1035  # 1 if both NULL      expect 1


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def make_row(seed: int) -> np.ndarray:
    """A deterministic distinct 512-float row (zero-padded to the 2048 record)."""
    rng = np.random.default_rng(seed)
    vec = np.zeros(HIDDEN, dtype="<f4")
    vec[:KV_ROW] = rng.uniform(-3.0, 3.0, size=KV_ROW).astype("<f4")
    return vec


def run_kv(
    layer: int, pos: int, key: np.ndarray, value: np.ndarray, tmpdir: Path
) -> tuple[int, np.ndarray]:
    """Drive the harness `kv` mode; return (status, 2048 output floats)."""
    key32 = np.asarray(key, dtype="<f4")
    val32 = np.asarray(value, dtype="<f4")
    assert key32.size == HIDDEN and val32.size == HIDDEN
    record = IN_HEADER.pack(MODE, 0.0, int(layer), int(pos)) + key32.tobytes() + val32.tobytes()
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run(
        [str(HARNESS)], env=env, capture_output=True, text=True, timeout=60, cwd=REPO_ROOT
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    out = np.frombuffer(raw, dtype="<f4", count=HIDDEN, offset=4).copy()
    return status, out


def check_slot(run: Run, layer: int, pos: int, tmpdir: Path) -> None:
    """Run the full scenario for one (layer, pos) and assert every expectation."""
    title = f"KV round-trip / reset / out-of-range at layer {layer}, pos {pos}"
    key = make_row(1000 + layer * 4096 + pos)
    value = make_row(9_000_000 + layer * 4096 + pos)
    status, out = run_kv(layer, pos, key, value, tmpdir)

    ok = run.check(status == 0, f"{title}: valid-store status {status}, expected 0")
    ok = run.check(out[I_RESET1] == 0.0, f"{title}: reset rc {out[I_RESET1]}, expected 0") and ok
    ok = run.check(out[I_STORE] == 0.0, f"{title}: store rc {out[I_STORE]}, expected 0") and ok
    ok = run.check(out[I_READ] == 0.0, f"{title}: read rc {out[I_READ]}, expected 0") and ok

    # The read-back key and value must be the exact bytes that were stored.
    rb_key = out[I_READBACK_KEY : I_READBACK_KEY + KV_ROW]
    rb_val = out[I_READBACK_VAL : I_READBACK_VAL + KV_ROW]
    ok = (
        run.check(
            np.array_equal(rb_key, key[:KV_ROW]),
            f"{title}: read-back key differs from the stored key",
        )
        and ok
    )
    ok = (
        run.check(
            np.array_equal(rb_val, value[:KV_ROW]),
            f"{title}: read-back value differs from the stored value",
        )
        and ok
    )

    # Every out-of-range store and read is rejected with -1.
    for idx, label in (
        (I_OOB_STORE_LAYER_HI, "store layer 16"),
        (I_OOB_STORE_LAYER_LO, "store layer -1"),
        (I_OOB_STORE_POS_HI, "store pos 2048"),
        (I_OOB_STORE_POS_LO, "store pos -1"),
        (I_OOB_READ_LAYER_HI, "read layer 16"),
        (I_OOB_READ_POS_HI, "read pos 2048"),
    ):
        ok = (
            run.check(out[idx] == -1.0, f"{title}: out-of-range {label} rc {out[idx]}, expected -1")
            and ok
        )
    ok = (
        run.check(
            out[I_OOB_READ_PTR_NULL] == 1.0,
            f"{title}: out-of-range read left non-NULL pointers "
            f"(flag {out[I_OOB_READ_PTR_NULL]}, expected 1)",
        )
        and ok
    )

    # After a reset, the previously stored position reads nothing.
    ok = (
        run.check(out[I_RESET2] == 0.0, f"{title}: second reset rc {out[I_RESET2]}, expected 0")
        and ok
    )
    ok = (
        run.check(
            out[I_READ_AFTER_RESET] == -1.0,
            f"{title}: read after reset rc {out[I_READ_AFTER_RESET]}, expected -1",
        )
        and ok
    )

    if ok:
        print(f"ok {title}", flush=True)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="kv-cache-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        # A few deterministic slots: the corners of the layer/position ranges
        # and a couple of interior slots, each a distinct (layer, pos).
        for layer, pos in ((0, 0), (0, 5), (7, 42), (15, 2047), (3, 1), (15, 0)):
            check_slot(run, layer, pos, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
