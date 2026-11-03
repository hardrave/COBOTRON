"""Property 11 of M2: the monotonic clock never runs backward.

Drives `build/platform-harness` (task 7.1), whose CLOCK op (op code 3) calls
`PF-CLOCK` twice in one harness run, recording each call's Result_Code and
seconds value. For any two successive successful readings the later seconds
value must be greater than or equal to the earlier one, and both calls must
succeed (Result_Code 0). See the M2 design and Property 11; this validates
Requirements 5.2 and 10.4.

The harness exchanges fixed-length binary records with no padding, matching the
COBOL `RECORDING MODE F` records; Python packs/unpacks them with struct "<".
The input op/pathlen/path header and the output record share the layout used
by test_platform_map.py.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "platform-harness"

# Input record: op (i32), pathlen (i32), path (4096 bytes). CLOCK is op 3 and
# ignores the path, so pathlen is 0 and the path field is all NULs.
IN_FORMAT = "<ii4096s"
IN_SIZE = struct.calcsize(IN_FORMAT)
OP_CLOCK = 3
PATH_FIELD = 4096

# Output record: rc1 rc2 rc3 ptrnull istty rows cols nbytes (8 x i32),
# maplen (u64), sec1 sec2 (2 x f64), bytes (65536). No padding. For CLOCK,
# rc1/rc2 are the two PF-CLOCK Result_Codes and sec1/sec2 their seconds.
OUT_FORMAT = "<8iQdd65536s"
OUT_SIZE = struct.calcsize(OUT_FORMAT)


class ClockResult:
    """The unpacked CLOCK output record the driver asserts against."""

    def __init__(self, raw: bytes) -> None:
        fields = struct.unpack(OUT_FORMAT, raw)
        self.rc1 = fields[0]
        self.rc2 = fields[1]
        self.sec1 = fields[9]
        self.sec2 = fields[10]


def run_clock(tmp: Path) -> ClockResult:
    """Drive the harness CLOCK op once and unpack its two readings."""
    record = struct.pack(IN_FORMAT, OP_CLOCK, 0, b"\0" * PATH_FIELD)

    in_path = tmp / "in.bin"
    out_path = tmp / "out.bin"
    in_path.write_bytes(record)
    env = {**os.environ, "COBOTRON_HARNESS_IN": str(in_path), "COBOTRON_HARNESS_OUT": str(out_path)}
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, check=False)
    assert proc.returncode == 0, f"harness exited {proc.returncode}: {proc.stderr.decode()!r}"
    raw = out_path.read_bytes()
    assert len(raw) == OUT_SIZE, f"output record is {len(raw)} bytes, expected {OUT_SIZE}"
    return ClockResult(raw)


# Feature: m2-cobol-wrappers, Property 11: The monotonic clock never runs backward
def property_11_monotonic_clock(run: Run) -> None:
    """**Validates: Requirements 5.2, 10.4**"""
    title = "Property 11: the monotonic clock never runs backward"
    failures_before = run.failures

    missing = f"{title}: {HARNESS} is missing (make build/platform-harness)"
    if not run.check(HARNESS.is_file(), missing):
        return

    # The CLOCK op ignores its input entirely; the dummy integer only keeps
    # hypothesis driving repeated, independent harness runs.
    @PBT
    @given(st.integers(min_value=0, max_value=1_000_000))
    def clock_does_not_run_backward(_seed: int) -> None:
        with tempfile.TemporaryDirectory() as d:
            res = run_clock(Path(d))
        assert res.rc1 == 0, f"first PF-CLOCK rc {res.rc1}, expected 0"
        assert res.rc2 == 0, f"second PF-CLOCK rc {res.rc2}, expected 0"
        assert res.sec2 >= res.sec1, (
            f"clock ran backward: second reading {res.sec2} < first {res.sec1}"
        )

    run.property(clock_does_not_run_backward, f"{title} (two successive PF-CLOCK reads)")

    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_11_monotonic_clock(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
