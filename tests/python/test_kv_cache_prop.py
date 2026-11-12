"""KV_Cache property tests for the M5 forward pass (task 4.2).

These drive `build/forward-harness` in the `kv` mode (task 4.1). That mode runs
a whole KV_Cache scenario in one process -- the cache lives in KV-CACHE's
WORKING-STORAGE and does not persist between harness runs, so the reset, the
store, the out-of-range probes and the reads must all happen in a single
invocation. For a generated (layer, position, 512-float key, 512-float value)
the harness, in order: resets; stores the valid row; runs four out-of-range
store probes (layer 16 / -1, position 2048 / -1) and two out-of-range read
probes (layer 16, position 2048) that must all be rejected without disturbing
the stored row; reads the slot back (which, coming after the probes, proves
both the round-trip and that the row survived them); then resets again and
reads the same slot, which must now return nothing. The DO-KV layout in
forward-harness.cob documents every output slot used below.

**Property 10: The KV cache round-trips and resets**
**Validates: Requirements 4.2, 4.3, 4.4**
**Property 11: The KV cache rejects out-of-range indices**
**Validates: Requirements 4.6**

Both properties run a full hypothesis loop (fast ~50 / full ~200 examples via
COBOTRON_PBT, harness.py): the `kv` mode loads no weights, so one scenario is a
sub-0.1 s subprocess and a 50-example loop stays well under the one-minute
per-task gate. Each example generates a random valid (layer, position) slot and
a random distinct 512-float key and value.

The read-back is compared bit-for-bit: KV-STORE copies float32 rows verbatim,
so there is no tolerance here -- a stored float equals its read-back float
exactly, or the store/read is wrong. Result_Code flags come back as COMP-1
holding exactly 0.0 or -1.0 and the NULL-pointer flag as 1.0, all exact in
float32. The invariants are self-contained (a cache round-trips its own stored
bytes; an out-of-range index is rejected), so the comparison is COBOL against
its own input, not against the Oracle; the Oracle stays authoritative for the
tensor values the forward pass later feeds through this cache.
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

KV_ROW = 512  # KV_Head_Count (8) x Head_Dim (64): one position's key/value row
HIDDEN = 2048  # each harness input vector is a fixed COMP-1 OCCURS 2048 group
MAX_LAYER = 15  # valid layer indices 0..15 (Layer_Count = 16)
MAX_POS = 2047  # valid position indices 0..2047 (the fixed 2048-token context)

# The forward-harness input record is a fixed 16416-byte record. The `kv` mode
# reads the layer from the i32 `len` field, the position from the i32 that
# redefines the `fill` field, the key from the first 512 floats of VEC1, and
# the value from the first 512 of VEC2 (see forward-harness.cob).
MODE = b"kv".ljust(16)  # COBOL compares PIC X(16) space-padded, not NUL
IN_HEADER = struct.Struct("<16sdii")  # mode, eps(unused), layer, pos  (32 bytes)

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

# The four out-of-range store probes and the two out-of-range read probes, as a
# (output index, human label) list for Property 11's per-probe assertions.
OOB_PROBES = (
    (I_OOB_STORE_LAYER_HI, "store layer 16"),
    (I_OOB_STORE_LAYER_LO, "store layer -1"),
    (I_OOB_STORE_POS_HI, "store position 2048"),
    (I_OOB_STORE_POS_LO, "store position -1"),
    (I_OOB_READ_LAYER_HI, "read layer 16"),
    (I_OOB_READ_POS_HI, "read position 2048"),
)

# Fixed seed so a run is reproducible (the hypothesis profiles derandomize too).
SEED = 0x4B560001  # "KV\0\1"


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def make_row(rng: np.random.Generator) -> np.ndarray:
    """A random 512-float row (zero-padded to the 2048-float record)."""
    vec = np.zeros(HIDDEN, dtype="<f4")
    vec[:KV_ROW] = rng.uniform(-3.0, 3.0, size=KV_ROW).astype("<f4")
    return vec


def run_kv(
    layer: int, pos: int, key: np.ndarray, value: np.ndarray, tmpdir: Path
) -> tuple[int, np.ndarray]:
    """Drive the harness `kv` mode for one slot; return (valid-store status, 2048 floats).

    `key`/`value` are 2048-float records (only the first 512 are the row); the
    harness runs the full reset / store / out-of-range-probe / read / reset /
    read-after-reset scenario and reports every Result_Code and the read-back
    rows in the returned output vector at the I_* indices above.
    """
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


# --- Property 10: The KV cache round-trips and resets -------------------------


def property_10_round_trip_and_reset(run: Run, tmpdir: Path) -> bool:
    """Store then read returns the same key/value; after a reset the slot reads nothing."""
    title = "Property 10: The KV cache round-trips and resets"

    # Feature: m5-forward-pass, Property 10: The KV cache round-trips and resets
    # **Validates: Requirements 4.2, 4.3, 4.4**
    @PBT
    @given(
        st.integers(0, MAX_LAYER),
        st.integers(0, MAX_POS),
        st.integers(0, 2**32 - 1),
    )
    def prop(layer: int, pos: int, seed: int) -> None:
        rng = np.random.default_rng(seed)
        key = make_row(rng)
        value = make_row(rng)
        status, out = run_kv(layer, pos, key, value, tmpdir)
        where = f"layer {layer}, pos {pos}, seed {seed}"

        # The store (R4.2) and the read (R4.3) both succeed.
        assert status == 0, f"{where}: valid-store status {status}, expected 0"
        assert out[I_RESET1] == 0.0, f"{where}: reset rc {out[I_RESET1]}, expected 0"
        assert out[I_STORE] == 0.0, f"{where}: store rc {out[I_STORE]}, expected 0"
        assert out[I_READ] == 0.0, f"{where}: read rc {out[I_READ]}, expected 0"

        # The read-back row is the exact float32 bytes that were stored (R4.2,
        # R4.3): KV-STORE copies verbatim, so this is bit-exact, no tolerance.
        rb_key = out[I_READBACK_KEY : I_READBACK_KEY + KV_ROW]
        rb_val = out[I_READBACK_VAL : I_READBACK_VAL + KV_ROW]
        if not np.array_equal(rb_key, key[:KV_ROW]):
            bad = int(np.argmax(rb_key != key[:KV_ROW]))
            raise AssertionError(
                f"{where}: read-back key differs at element {bad}: "
                f"got {float(rb_key[bad])!r}, stored {float(key[bad])!r}"
            )
        if not np.array_equal(rb_val, value[:KV_ROW]):
            bad = int(np.argmax(rb_val != value[:KV_ROW]))
            raise AssertionError(
                f"{where}: read-back value differs at element {bad}: "
                f"got {float(rb_val[bad])!r}, stored {float(value[bad])!r}"
            )

        # After a reset, a read of the previously stored position returns
        # nothing (R4.4): the second reset succeeds and the follow-up read is
        # rejected with -1.
        assert out[I_RESET2] == 0.0, f"{where}: second reset rc {out[I_RESET2]}, expected 0"
        assert out[I_READ_AFTER_RESET] == -1.0, (
            f"{where}: read after reset rc {out[I_READ_AFTER_RESET]}, expected -1 "
            f"(a reset must make a previously stored position read nothing)"
        )

    return run.property(prop, title)


# --- Property 11: The KV cache rejects out-of-range indices -------------------


def property_11_rejects_out_of_range(run: Run, tmpdir: Path) -> bool:
    """Out-of-range store/read return -1, change nothing, and leave stored data intact."""
    title = "Property 11: The KV cache rejects out-of-range indices"

    # Feature: m5-forward-pass, Property 11: The KV cache rejects out-of-range indices
    # **Validates: Requirements 4.6**
    @PBT
    @given(
        st.integers(0, MAX_LAYER),
        st.integers(0, MAX_POS),
        st.integers(0, 2**32 - 1),
    )
    def prop(layer: int, pos: int, seed: int) -> None:
        rng = np.random.default_rng(seed)
        key = make_row(rng)
        value = make_row(rng)
        status, out = run_kv(layer, pos, key, value, tmpdir)
        where = f"layer {layer}, pos {pos}, seed {seed}"

        # The valid store set up the row the probes must not disturb.
        assert status == 0, f"{where}: valid-store status {status}, expected 0"

        # Every out-of-range store and read is rejected with -1 (R4.6).
        for idx, label in OOB_PROBES:
            assert out[idx] == -1.0, (
                f"{where}: out-of-range {label} rc {out[idx]}, expected -1 "
                f"(an out-of-range index must be rejected)"
            )

        # The out-of-range reads hand back NULL pointers (store/return nothing).
        assert out[I_OOB_READ_PTR_NULL] == 1.0, (
            f"{where}: an out-of-range read left non-NULL pointers "
            f"(flag {out[I_OOB_READ_PTR_NULL]}, expected 1)"
        )

        # Previously stored data is left intact: the valid read runs after all
        # six probes, so an exact read-back proves the probes changed nothing
        # (R4.6). KV-STORE copies verbatim, so this is bit-exact.
        assert out[I_READ] == 0.0, (
            f"{where}: valid read after the probes rc {out[I_READ]}, expected 0 "
            f"(the stored row must survive the out-of-range probes)"
        )
        rb_key = out[I_READBACK_KEY : I_READBACK_KEY + KV_ROW]
        rb_val = out[I_READBACK_VAL : I_READBACK_VAL + KV_ROW]
        if not np.array_equal(rb_key, key[:KV_ROW]):
            bad = int(np.argmax(rb_key != key[:KV_ROW]))
            raise AssertionError(
                f"{where}: an out-of-range probe altered the stored key at element {bad}: "
                f"got {float(rb_key[bad])!r}, stored {float(key[bad])!r}"
            )
        if not np.array_equal(rb_val, value[:KV_ROW]):
            bad = int(np.argmax(rb_val != value[:KV_ROW]))
            raise AssertionError(
                f"{where}: an out-of-range probe altered the stored value at element {bad}: "
                f"got {float(rb_val[bad])!r}, stored {float(value[bad])!r}"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="kv-cache-prop-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_10_round_trip_and_reset(run, tmpdir)
        property_11_rejects_out_of_range(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
