"""Property 1 of M3: the COBOL Header_Checksum matches the Python reference.

Drives `build/weight-loader-harness` (task 4.1) with its CHECKSUM op (op 1),
which lays the 19,200-byte covered-range window over a caller buffer and runs
`WL-COMPUTE-CHECKSUM`, reading bytes 64 to 71 and 208 to 239 as zero exactly as
`tools.weight_format.header_checksum` does. For any 19,200-byte buffer the COBOL
A (low half) and B (high half) and the packed 64-bit value must equal the
reference `header_checksum(buf[:512], buf[512:])`. See the M3 design,
"Header_Checksum in COBOL", and `docs/weight-format.md` for the worked examples.

The harness exchanges fixed-length binary records with no padding, matching the
COBOL `RECORDING MODE F` records; Python packs/unpacks them with struct "<".
"""

from __future__ import annotations

import os
import random
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.weight_format import checksum, header_checksum

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "weight-loader-harness"

COVERED = 19200  # 512-byte header + 146 * 128-byte directory

# Input record: op (i32), pathlen (i32), elem (u64), name (64 bytes),
# path (4096 bytes), buf (19200 bytes). CHECKSUM is op 1.
IN_FORMAT = "<iiQ64s4096s19200s"
IN_SIZE = struct.calcsize(IN_FORMAT)
OP_CHECKSUM = 1

# Output record: rc (i32), ptrnull (i32), dim0 (i32), dim1 (i32),
# cklow (u64), ckhigh (u64), value (f32). No padding.
OUT_FORMAT = "<iiiiQQf"
OUT_SIZE = struct.calcsize(OUT_FORMAT)

MASK32 = (1 << 32) - 1


@st.composite
def covered_buffers(draw: st.DrawFn) -> bytes:
    """A 19,200-byte buffer built from a small Hypothesis-drawn seed.

    Drawing 19,200 independent bytes exceeds Hypothesis's per-example budget, so
    we draw a tiny seed plus a shape selector and expand them in Python. The
    shapes mirror the task's sweep: pseudo-random bytes, buffers with runs of
    0xff, byte ramps at varied offsets, and single-fill buffers. Every shape is
    just as valid an input to the checksum as any other.
    """
    shape = draw(st.sampled_from(("random", "ff_runs", "ramp", "fill")))
    seed = draw(st.integers(min_value=0, max_value=2**63 - 1))
    rng = random.Random(seed)

    if shape == "random":
        return rng.randbytes(COVERED)
    if shape == "ff_runs":
        buf = bytearray(rng.randbytes(COVERED))
        for _ in range(draw(st.integers(min_value=1, max_value=8))):
            start = rng.randrange(COVERED)
            length = rng.randrange(1, 4096)
            buf[start : start + length] = b"\xff" * len(buf[start : start + length])
        return bytes(buf)
    if shape == "ramp":
        offset = draw(st.integers(min_value=0, max_value=255))
        return bytes((i + offset) % 256 for i in range(COVERED))
    # fill
    return bytes([draw(st.integers(min_value=0, max_value=255))]) * COVERED


class ChecksumResult:
    """The unpacked CHECKSUM output record the driver asserts against."""

    def __init__(self, raw: bytes) -> None:
        fields = struct.unpack(OUT_FORMAT, raw)
        self.rc = fields[0]
        self.cklow = fields[4]
        self.ckhigh = fields[5]

    @property
    def packed(self) -> int:
        return (self.ckhigh << 32) | self.cklow


def run_checksum(tmp: Path, buf: bytes) -> ChecksumResult:
    """Drive the harness CHECKSUM op over a 19,200-byte buffer, unpack the result."""
    assert len(buf) == COVERED, f"buffer is {len(buf)} bytes, expected {COVERED}"
    record = struct.pack(IN_FORMAT, OP_CHECKSUM, 0, 0, b"", b"", buf)
    assert len(record) == IN_SIZE, f"input record is {len(record)} bytes, expected {IN_SIZE}"

    in_path = tmp / "in.bin"
    out_path = tmp / "out.bin"
    in_path.write_bytes(record)
    env = {**os.environ, "COBOTRON_HARNESS_IN": str(in_path), "COBOTRON_HARNESS_OUT": str(out_path)}
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, check=False)
    assert proc.returncode == 0, f"harness exited {proc.returncode}: {proc.stderr.decode()!r}"
    raw = out_path.read_bytes()
    assert len(raw) == OUT_SIZE, f"output record is {len(raw)} bytes, expected {OUT_SIZE}"
    return ChecksumResult(raw)


def assert_matches_reference(buf: bytes, res: ChecksumResult) -> None:
    """The COBOL A/B halves and packed value equal `header_checksum` for `buf`."""
    expected = header_checksum(buf[:512], buf[512:])
    exp_a, exp_b = expected & MASK32, expected >> 32
    assert res.rc == 0, f"checksum rc {res.rc}, expected 0"
    assert res.cklow == exp_a, f"A (low) {res.cklow}, expected {exp_a}"
    assert res.ckhigh == exp_b, f"B (high) {res.ckhigh}, expected {exp_b}"
    assert res.packed == expected, f"packed {res.packed}, expected {expected}"


# Feature: m3-weight-loader-oracle, Property 1: Header_Checksum matches the Python reference  # noqa: E501
def property_1_checksum_matches_reference(run: Run) -> None:
    """**Validates: Requirements 3.1, 3.2**"""
    title = "Property 1: Header_Checksum matches the Python reference"
    failures_before = run.failures

    missing = f"{title}: {HARNESS} is missing (make build/weight-loader-harness)"
    if not run.check(HARNESS.is_file(), missing):
        return

    # Reference sanity on the two docs/weight-format.md primitive worked examples
    # (not drivable through the 19,200-byte harness, but they pin the reference):
    # "abc" -> A 295, B 589; 4200 x 0xff -> A 1071001, B 102156053.
    abc = checksum(b"abc")
    run.check(
        abc & MASK32 == 295 and abc >> 32 == 589,
        f'{title}: reference checksum(b"abc") A/B = {abc & MASK32}/{abc >> 32}, expected 295/589',
    )
    ff = checksum(b"\xff" * 4200)
    run.check(
        ff & MASK32 == 1071001 and ff >> 32 == 102156053,
        f"{title}: reference checksum(0xff*4200) A/B = {ff & MASK32}/{ff >> 32}, "
        f"expected 1071001/102156053",
    )

    # Fixed cases driven through the COBOL harness.
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)

        # The 19,200-byte ramp worked example: byte i = i mod 256, with bytes
        # 64..71 and 208..239 read as zero -> A 2440309, B 1776302022.
        ramp = bytes(i % 256 for i in range(COVERED))
        expected_ramp = header_checksum(ramp[:512], ramp[512:])
        run.check(
            expected_ramp & MASK32 == 2440309 and expected_ramp >> 32 == 1776302022,
            f"{title}: reference ramp A/B = {expected_ramp & MASK32}/{expected_ramp >> 32}, "
            f"expected 2440309/1776302022",
        )
        res_ramp = run_checksum(tmp, ramp)
        run.check(
            res_ramp.cklow == 2440309 and res_ramp.ckhigh == 1776302022,
            f"{title}: COBOL ramp A/B = {res_ramp.cklow}/{res_ramp.ckhigh}, "
            f"expected 2440309/1776302022",
        )

        # All-0xff and all-0x00 covered buffers.
        for label, fill in (("0xff", b"\xff"), ("0x00", b"\x00")):
            buf = fill * COVERED
            res = run_checksum(tmp, buf)
            if not run.check(
                res.packed == header_checksum(buf[:512], buf[512:]) and res.rc == 0,
                f"{title}: COBOL packed for all-{label} buffer disagrees with the reference",
            ):
                break

    @PBT
    @given(covered_buffers())
    def checksum_matches(buf: bytes) -> None:
        with tempfile.TemporaryDirectory() as d:
            res = run_checksum(Path(d), buf)
        assert_matches_reference(buf, res)

    run.property(checksum_matches, f"{title} (random 19,200-byte buffers)")

    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_1_checksum_matches_reference(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
