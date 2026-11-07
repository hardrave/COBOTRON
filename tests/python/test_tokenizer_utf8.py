"""Property 4 of M4: UTF-8 decoding is strict and reports the offending offset.

Drives `build/tokenizer-harness` (task 5.1) in its `utf8` mode, which reads one
byte string from a binary input file, CALLs `TK-UTF8-DECODE`, and writes the
Result_Code, the 0-based offset of any offending sequence, the decoded
code-point count and the code points to a binary output file. See the task
5.1/5.2 header in tests/cobol/tokenizer-harness.cob for the record layout.

Two properties:
  - Well-formed input (the minimal UTF-8 encoding of a random Unicode scalar
    sequence) is accepted, decoding to exactly those code points, in order,
    with Result_Code TK-OK and offset -1 (Requirements 4.1, 4.5).
  - Overlong, surrogate, over-range, truncated and bad-continuation byte
    strings are rejected with Result_Code TK-ERR-BAD-UTF8, no code points, and
    the byte offset of the offending sequence's lead byte
    (Requirements 4.2, 4.3, 4.4).

The authority for "what are these code points" is Python's own strict UTF-8
codec: when COBOL disagrees, the codec is right.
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
HARNESS = REPO_ROOT / "build" / "tokenizer-harness"

# Record layout, matching tests/cobol/tokenizer-harness.cob (native
# little-endian on x86-64: BINARY-LONG = i32, PIC X = raw bytes).
MODE = b"utf8".ljust(16, b" ")  # EVALUATE compares against the space-padded literal
MAX_BYTES = 4096
IN_FORMAT = f"<16si{MAX_BYTES}s"  # mode, len, bytes
OUT_HEADER = "<iii"  # status, offset, count
OUT_CP_OFFSET = struct.calcsize(OUT_HEADER)

TK_OK = 0
TK_ERR_BAD_UTF8 = 5


def ensure_harness() -> None:
    """Build build/tokenizer-harness if it is missing (make's rule has real deps)."""
    if not HARNESS.exists():
        subprocess.run(["make", "build/tokenizer-harness"], cwd=REPO_ROOT, check=True)


def run_utf8(payload: bytes, tmpdir: Path) -> tuple[int, int, list[int]]:
    """Drive the harness `utf8` probe on `payload`; return (status, offset, cps)."""
    assert len(payload) <= MAX_BYTES, f"payload {len(payload)} exceeds {MAX_BYTES}"
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(struct.pack(IN_FORMAT, MODE, len(payload), payload))
    env = dict(
        os.environ,
        COBOTRON_HARNESS_IN=str(in_path),
        COBOTRON_HARNESS_OUT=str(out_path),
    )
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"tokenizer-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}"
        )
    raw = out_path.read_bytes()
    status, offset, count = struct.unpack_from(OUT_HEADER, raw, 0)
    cps = list(struct.unpack_from(f"<{count}i", raw, OUT_CP_OFFSET)) if count else []
    return status, offset, cps


# --- Property 4a: well-formed UTF-8 is accepted -------------------------------

# Unicode scalar values: every code point except the surrogate range, which is
# not encodable as UTF-8. A short sequence keeps the minimal encoding under the
# 4096-byte buffer (each scalar is at most 4 bytes).
_SCALARS = st.one_of(
    st.integers(0x0, 0xD7FF),
    st.integers(0xE000, 0x10FFFF),
)


def property_4a_wellformed_accepted(run: Run, tmpdir: Path) -> bool:
    """Minimal UTF-8 of a scalar sequence decodes to exactly those code points."""
    title = "Property 4a: well-formed UTF-8 decodes to exactly its code points"

    # Feature: m4-tokenizer-chat-template, Property 4: UTF-8 decoding is strict
    # **Validates: Requirements 4.1, 4.5**
    @PBT
    @given(st.lists(_SCALARS, min_size=0, max_size=64))
    def prop(scalars: list[int]) -> None:
        text = "".join(chr(c) for c in scalars)
        payload = text.encode("utf-8")  # the minimal encoding
        status, offset, cps = run_utf8(payload, tmpdir)
        assert status == TK_OK, f"scalars={scalars!r}: status {status}, expected {TK_OK}"
        assert offset == -1, f"scalars={scalars!r}: offset {offset}, expected -1"
        assert cps == scalars, f"scalars={scalars!r}: decoded {cps!r}"

    return run.property(prop, title)


# --- Property 4b: malformed UTF-8 is rejected at the offending offset ---------

# One or more malformed byte sequences per category. Each is placed after a
# valid-ASCII prefix of known length, so the expected offending offset is the
# prefix length: the 0-based position of the sequence's lead byte. Truncated
# sequences must sit at the very end of the input, so they carry no trailing
# bytes (the prefix is placed before, nothing after).
_OVERLONG = [
    b"\xc0\x80",  # overlong U+0000 as two bytes
    b"\xc1\xbf",  # overlong U+007F as two bytes
    b"\xe0\x80\x80",  # overlong: E0 second byte below 0xA0
    b"\xe0\x9f\xbf",  # overlong U+07FF as three bytes
    b"\xf0\x80\x80\x80",  # overlong: F0 second byte below 0x90
    b"\xf0\x8f\xbf\xbf",  # overlong U+FFFF as four bytes
]
_SURROGATE = [
    b"\xed\xa0\x80",  # U+D800
    b"\xed\xad\xbf",  # U+DB7F
    b"\xed\xbf\xbf",  # U+DFFF
]
_OVER_RANGE = [
    b"\xf4\x90\x80\x80",  # U+110000, just above U+10FFFF
    b"\xf7\xbf\xbf\xbf",  # F7 lead always decodes above U+10FFFF
]
_TRUNCATED = [
    b"\xc3",  # 2-byte lead, no continuation
    b"\xe2\x82",  # 3-byte sequence missing its last byte
    b"\xf0\x9f\x98",  # 4-byte sequence missing its last byte
]
_BAD_CONTINUATION = [
    b"\xc3\x28",  # 2-byte lead then a non-continuation byte
    b"\xe2\x28\xac",  # first continuation wrong
    b"\xe2\x82\x28",  # second continuation wrong
    b"\xf0\x28\x9f\x98",  # first continuation wrong
    b"\x80",  # a lone continuation byte where a lead is expected
    b"\xbf",  # a lone continuation byte
    b"\xff",  # 0xF8..0xFF are never valid lead bytes
]

# (category label, sequences, must_be_at_end)
_BAD_CATEGORIES = [
    ("overlong", _OVERLONG, False),
    ("surrogate", _SURROGATE, False),
    ("over-range", _OVER_RANGE, False),
    ("truncated", _TRUNCATED, True),
    ("bad-continuation", _BAD_CONTINUATION, False),
]

# Printable ASCII only: each byte is its own valid single-byte code point, so a
# prefix never introduces an earlier error than the injected bad sequence.
_ASCII = st.integers(0x20, 0x7E)


def property_4b_malformed_rejected(run: Run, tmpdir: Path) -> bool:
    """Malformed UTF-8 is rejected with TK-ERR-BAD-UTF8 at the lead-byte offset."""
    title = "Property 4b: malformed UTF-8 is rejected at the offending offset"

    # Feature: m4-tokenizer-chat-template, Property 4: UTF-8 decoding is strict
    # **Validates: Requirements 4.2, 4.3, 4.4**
    @PBT
    @given(
        st.sampled_from(_BAD_CATEGORIES),
        st.data(),
        st.lists(_ASCII, min_size=0, max_size=8),
        st.lists(_ASCII, min_size=0, max_size=8),
    )
    def prop(category, data: st.DataObject, prefix: list[int], suffix: list[int]) -> None:
        label, sequences, at_end = category
        bad = data.draw(st.sampled_from(sequences))
        head = bytes(prefix)
        tail = b"" if at_end else bytes(suffix)
        payload = head + bad + tail
        status, offset, cps = run_utf8(payload, tmpdir)
        assert status == TK_ERR_BAD_UTF8, (
            f"{label} {bad.hex()} prefix={len(head)}: status {status}, expected {TK_ERR_BAD_UTF8}"
        )
        assert offset == len(head), (
            f"{label} {bad.hex()} prefix={len(head)}: offset {offset}, expected {len(head)}"
        )
        assert cps == [], f"{label} {bad.hex()}: produced ids {cps!r}, expected none"

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="tok-utf8-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_4a_wellformed_accepted(run, tmpdir)
        property_4b_malformed_rejected(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
