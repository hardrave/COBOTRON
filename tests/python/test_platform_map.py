"""Property 10 of M2: the Platform_Wrapper maps a file and reads it back.

Drives `build/platform-harness` (task 7.1), whose MAP op (op code 1) calls
`PF-MAP-FILE`, reads up to 65536 mapped bytes back through the returned
pointer, then calls `PF-UNMAP-FILE` twice. For a readable regular file of one
or more bytes this must: map (rc1 = 0) with the reported length equal to the
file's byte length, echo the file's bytes unchanged through the mapping, unmap
once (rc2 = 0, entry removed) and fail the second unmap of the same pointer and
length (rc3 = -1, nothing released). See the M2 design, "How the COBOL wrappers
are reached from a property test" and Property 10.

The harness exchanges fixed-length binary records with no padding, matching the
COBOL `RECORDING MODE F` records; Python packs/unpacks them with struct "<".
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

# Input record: op (i32), pathlen (i32), path (4096 bytes). MAP is op 1.
IN_FORMAT = "<ii4096s"
IN_SIZE = struct.calcsize(IN_FORMAT)
OP_MAP = 1
PATH_FIELD = 4096

# Output record: rc1 rc2 rc3 ptrnull istty rows cols nbytes (8 x i32),
# maplen (u64), sec1 sec2 (2 x f64), bytes (65536). No padding.
OUT_FORMAT = "<8iQdd65536s"
OUT_SIZE = struct.calcsize(OUT_FORMAT)
ECHO_MAX = 65536

# Keep generated files to a few KiB: well under the harness's 64 KiB echo
# window, so every byte of the file is echoed and can be compared, and each
# harness run stays sub-millisecond.
MAX_FILE_BYTES = 4096


class MapResult:
    """The unpacked MAP output record the driver asserts against."""

    def __init__(self, raw: bytes) -> None:
        fields = struct.unpack(OUT_FORMAT, raw)
        (self.rc1, self.rc2, self.rc3, self.ptrnull, _istty, _rows, _cols, self.nbytes) = fields[:8]
        self.maplen = fields[8]
        self.echoed = fields[11][: self.nbytes]


def run_map(tmp: Path, content: bytes) -> MapResult:
    """Write `content` to a regular file, drive the harness MAP op, unpack it."""
    data_path = tmp / "mapped.bin"
    data_path.write_bytes(content)
    path_bytes = str(data_path).encode()
    assert len(path_bytes) <= PATH_FIELD, f"path too long for the harness: {len(path_bytes)}"
    record = struct.pack(IN_FORMAT, OP_MAP, len(path_bytes), path_bytes.ljust(PATH_FIELD, b"\0"))

    in_path = tmp / "in.bin"
    out_path = tmp / "out.bin"
    in_path.write_bytes(record)
    env = {**os.environ, "COBOTRON_HARNESS_IN": str(in_path), "COBOTRON_HARNESS_OUT": str(out_path)}
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, check=False)
    assert proc.returncode == 0, f"harness exited {proc.returncode}: {proc.stderr.decode()!r}"
    raw = out_path.read_bytes()
    assert len(raw) == OUT_SIZE, f"output record is {len(raw)} bytes, expected {OUT_SIZE}"
    return MapResult(raw)


# Feature: m2-cobol-wrappers, Property 10: Map then read reproduces the file; the mapping table round-trips  # noqa: E501
def property_10_map_read_round_trip(run: Run) -> None:
    """**Validates: Requirements 4.1, 4.4, 4.8, 4.9**"""
    title = "Property 10: map then read reproduces the file; the mapping table round-trips"
    failures_before = run.failures

    missing = f"{title}: {HARNESS} is missing (make build/platform-harness)"
    if not run.check(HARNESS.is_file(), missing):
        return

    @PBT
    @given(st.binary(min_size=1, max_size=MAX_FILE_BYTES))
    def map_reproduces_file(content: bytes) -> None:
        with tempfile.TemporaryDirectory() as d:
            res = run_map(Path(d), content)
        n = len(content)
        assert res.rc1 == 0, f"map rc {res.rc1} for a {n}-byte regular file"
        assert res.maplen == n, f"reported length {res.maplen}, file is {n} bytes"
        expected = min(n, ECHO_MAX)
        assert res.nbytes == expected, f"echoed {res.nbytes} bytes, expected {expected}"
        assert res.echoed == content[:expected], (
            f"mapped bytes differ from the file at index "
            f"{next(i for i in range(expected) if res.echoed[i] != content[i])}"
        )
        assert res.rc2 == 0, f"first unmap rc {res.rc2}, expected 0"
        assert res.rc3 == -1, f"second unmap rc {res.rc3}, expected -1 (table round-trip)"

    run.property(map_reproduces_file, f"{title} (map, read back, unmap twice)")

    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_10_map_read_round_trip(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
