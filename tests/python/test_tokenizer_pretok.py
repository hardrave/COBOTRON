"""Task 6.1 of M4: the hand-written pretokenizer's byte boundaries.

Drives `build/tokenizer-harness` in its `pretokens` mode, which loads the
Tokenizer_File and splits an input byte string into pretokens with the
seven-alternative scanner of `TK-NEXT-PRETOKEN` (no regex engine), then writes
each pretoken's 0-based exclusive byte end. See the task 6.1 header in
tests/cobol/tokenizer-harness.cob for the record layout.

Two authorities, which must agree with the COBOL boundaries:
- the Tokenizer_Cases_Fixture's `pretokens_hex` (the committed expectation);
- the Reference_Tokenizer's pre-tokenization (`tokenizers` 0.21.0 loaded from
  the checkpoint `tokenizer.json`), mapped back from byte level to raw bytes
  with the GPT-2 byte table, the same path `tools.classprobe` uses.

Checks:
- the 24 fixture cases: COBOL ends == the reference pre-tokenization, and, for
  the non-`special-tokens` cases, == the committed `pretokens_hex` ends
  (Requirements 5.7, 5.8, 5.10). The two `special-tokens` cases are compared
  only to the reference pre-tokenization: their `pretokens_hex` is built with
  Special_Token literals kept whole (`tools.make_fixtures.pretokens`), which the
  pure regex pretokenizer — COBOL and the reference alike — splits further
  (Requirement 7: encoding text never yields a Special_Token);
- eight pinned whitespace / contraction / letter strings that exercise the
  CR/LF-before-giveback rule (alt 5 before 6/7) and the `\\s+(?!\\S)` give-back
  (Requirements 5.7, 5.8): COBOL ends == reference ends;
- a random sweep of valid-UTF-8 strings: COBOL ends == reference ends, so the
  alternative ordering and give-back hold beyond the fixed cases.

When COBOL disagrees with the reference the reference is the authority; the
COBOL scanner is what must match it. The Tokenizer_File is only read.
"""

from __future__ import annotations

import json
import os
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import assume, given
from hypothesis import strategies as st

from tools import byte_level
from tools.convert_tokenizer import DEFAULT_OUT, DEFAULT_SOURCE

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "tokenizer-harness"
TOKENIZER = DEFAULT_OUT
TOKENIZER_JSON = DEFAULT_SOURCE  # the checkpoint tokenizer.json
FIXTURE = REPO_ROOT / "tests" / "fixtures" / "tokenizer-cases.json"

MAX_BYTES = 4096  # the harness input/output record bound

# Record layout, matching tests/cobol/tokenizer-harness.cob (native
# little-endian on x86-64: BINARY-LONG = i32, PIC X = raw bytes).
MODE = b"pretokens".ljust(16, b" ")  # EVALUATE compares the space-padded literal
IN_FORMAT = f"<16si{MAX_BYTES}s"  # mode, byte count, the input bytes
OUT_HEAD = "<iii"  # status, offset, pretoken count

# Eight pinned strings (raw bytes): the six whitespace cases of the design's
# alt-5-before-6/7 and give-back examples, then a contraction and a letter probe.
PINNED: tuple[bytes, ...] = (
    b"a  \n  b",
    b"hello\r\nworld",
    b"   a",
    b"a   b",
    b"a   ",
    b"word    ",
    b"it's what they'd've said",  # alt 1 contractions amid alt 2 letters
    b"They'Ll (hello) wor1d",  # mixed-case 'Ll, punctuation lead, digit split
)


def ensure_harness() -> None:
    """Build build/tokenizer-harness if it is missing (make's rule has real deps)."""
    if not HARNESS.exists():
        subprocess.run(["make", "build/tokenizer-harness"], cwd=REPO_ROOT, check=True)


def cobol_ends(raw: bytes, tmpdir: Path) -> tuple[int, int, list[int]]:
    """Drive the `pretokens` probe; return (status, offset, 0-based exclusive ends)."""
    if len(raw) > MAX_BYTES:
        raise ValueError(f"input of {len(raw)} bytes exceeds the harness bound {MAX_BYTES}")
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(struct.pack(IN_FORMAT, MODE, len(raw), raw))
    env = dict(
        os.environ,
        COBOTRON_HARNESS_IN=str(in_path),
        COBOTRON_HARNESS_OUT=str(out_path),
        COBOTRON_HARNESS_TOK=str(TOKENIZER),
    )
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"tokenizer-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}"
        )
    data = out_path.read_bytes()
    status, offset, count = struct.unpack_from(OUT_HEAD, data, 0)
    ends = list(struct.unpack_from(f"<{count}i", data, 12)) if count else []
    return status, offset, ends


def fixture_ends(pretokens_hex: list[str]) -> list[int]:
    """0-based exclusive byte ends from a case's committed per-pretoken hex."""
    ends: list[int] = []
    acc = 0
    for piece_hex in pretokens_hex:
        acc += len(bytes.fromhex(piece_hex))
        ends.append(acc)
    return ends


class Reference:
    """The checkpoint pre_tokenizer, giving raw-byte pretoken ends for a string."""

    def __init__(self) -> None:
        from tokenizers import Tokenizer

        raw = Path(TOKENIZER_JSON).read_text(encoding="utf-8")
        self._pre = Tokenizer.from_str(raw).pre_tokenizer

    def ends(self, text: str) -> list[int]:
        """0-based exclusive byte ends of the reference pre-tokenization of `text`."""
        ends: list[int] = []
        acc = 0
        for piece, _ in self._pre.pre_tokenize_str(text):
            acc += len(byte_level.decode(piece))  # byte-level string back to raw bytes
            ends.append(acc)
        return ends


def check_case(run: Run, ref: Reference, tmpdir: Path, label: str, raw: bytes) -> None:
    """COBOL ends must equal the reference ends for one input (and all bytes land)."""
    status, offset, got = cobol_ends(raw, tmpdir)
    if not run.check(status == 0, f"{label}: COBOL status {status} offset {offset}, want 0"):
        return
    want = ref.ends(raw.decode("utf-8"))
    run.check(got == want, f"{label}: COBOL ends {got} != reference ends {want} ({raw!r})")
    if got:
        run.check(got[-1] == len(raw), f"{label}: last end {got[-1]} != byte length {len(raw)}")


def check_fixture(run: Run, ref: Reference, tmpdir: Path) -> None:
    """The 24 fixture cases against the authoritative pre-tokenization.

    The COBOL pretokenizer is the pure Pretokenizer_Regex with no Special_Token
    awareness (Requirement 7: special ids come only from the chat template,
    never from encoding text; task 6.3 runs the reference with special-token
    splitting disabled). The fixture's ``pretokens_hex``, by contrast, is built
    by ``tools.make_fixtures.pretokens`` which splits out Special_Token literals
    whole *before* the pre-tokenizer, so for the two ``special-tokens`` cases it
    keeps ``<|begin_of_text|>`` etc. as single pretokens that the pure regex
    (and the COBOL scanner) instead split further.

    So the authority for every case is the Reference_Tokenizer's bare
    ``pre_tokenizer`` (which COBOL must equal id-for-id). ``pretokens_hex`` is
    additionally asserted for the non-``special-tokens`` cases, where it is
    defined to equal that pure pre-tokenization; the fixture is never altered.
    """
    cases = json.loads(FIXTURE.read_text(encoding="utf-8"))["cases"]
    run.check(len(cases) == 24, f"fixture has {len(cases)} cases, expected 24")
    for case in cases:
        raw = bytes.fromhex(case["text_hex"])
        label = f"fixture[{case['index']}] {case['category']}"
        status, offset, got = cobol_ends(raw, tmpdir)
        if not run.check(status == 0, f"{label}: COBOL status {status} offset {offset}, want 0"):
            continue
        want_ref = ref.ends(raw.decode("utf-8"))
        run.check(
            got == want_ref,
            f"{label}: COBOL ends {got} != reference pre-tokenization {want_ref} ({raw!r})",
        )
        if case["category"] != "special-tokens":
            want_fixture = fixture_ends(case["pretokens_hex"])
            run.check(
                got == want_fixture,
                f"{label}: COBOL ends {got} != fixture pretokens_hex ends {want_fixture} ({raw!r})",
            )


def check_pinned(run: Run, ref: Reference, tmpdir: Path) -> None:
    """The eight pinned whitespace / contraction / letter strings against the reference."""
    for raw in PINNED:
        check_case(run, ref, tmpdir, f"pinned {raw!r}", raw)


def property_boundaries_match_reference(run: Run, ref: Reference, tmpdir: Path) -> bool:
    """Random valid-UTF-8 strings: COBOL pretoken ends equal the reference's."""
    title = "Pretokenizer boundaries match the reference on a random sweep"

    # Feature: m4-tokenizer-chat-template, pretokenizer boundary sweep
    # **Validates: Requirements 5.1, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10**
    @PBT
    @given(st.text(max_size=400))
    def prop(text: str) -> None:
        raw = text.encode("utf-8")
        assume(len(raw) <= MAX_BYTES)
        status, offset, got = cobol_ends(raw, tmpdir)
        assert status == 0, f"COBOL status {status} offset {offset} for {raw!r}"
        want = ref.ends(text)
        assert got == want, f"COBOL ends {got} != reference ends {want} for {raw!r}"

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    ref = Reference()
    with tempfile.TemporaryDirectory(prefix="tok-pretok-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        check_fixture(run, ref, tmpdir)
        check_pinned(run, ref, tmpdir)
        property_boundaries_match_reference(run, ref, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
