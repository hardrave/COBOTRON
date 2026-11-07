"""Property 5 of M4: class and contraction membership equals the file tables.

Drives `build/tokenizer-harness` (task 5.3) in its `membership` mode, which
loads the Tokenizer_File, then for one probed code point CALLs `TK-IS-LETTER`,
`TK-IS-NUMBER`, `TK-IS-SPACE` and `TK-IN-CONTR` for each of the eight
`contraction_*` sections and writes the eleven 0/1 results. See the task 5.3
header in tests/cobol/tokenizer-harness.cob for the record layout.

The COBOL side binary-searches each class/contraction section of the mapped
file. This test checks that result against a direct linear scan of the same
section's inclusive (start, end) ranges, read from the file through
`open_tokenizer` -> `TokenizerData.classes`. When the two disagree the file is
the authority: the COBOL search is what must match it.

One property:
  - For random code points and for the start-1/start/end/end+1 boundaries of
    every range, the eleven COBOL memberships (class_letter, class_number,
    class_whitespace and contraction_d/e/l/m/r/s/t/v, in that order) equal a
    linear scan of that section's ranges (Requirements 5.2, 5.3).

The harness runs one code point per invocation, so the per-task (fast) profile
samples the code points; the checkpoint (full) profile draws more. Boundary
points are offered through `st.sampled_from`, so range edges are always in the
pool a draw can pick from.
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

from tools.convert_tokenizer import DEFAULT_OUT
from tools.tokenizer_format import CLASS_SECTIONS, open_tokenizer

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "tokenizer-harness"
TOKENIZER = DEFAULT_OUT

# Record layout, matching tests/cobol/tokenizer-harness.cob (native
# little-endian on x86-64: BINARY-LONG = i32, PIC X = raw bytes).
MODE = b"membership".ljust(16, b" ")  # EVALUATE compares the space-padded literal
FILL_BYTES = 4096
IN_FORMAT = f"<16si{FILL_BYTES}s"  # mode, code point, unused padding
OUT_FORMAT = "<11i"  # letter, number, space, then the eight contraction results

MAX_CP = 0x10FFFF

# The eleven sections the harness reports, in the harness output order, which is
# exactly CLASS_SECTIONS (class_letter, class_number, class_whitespace,
# contraction_d/e/l/m/r/s/t/v).
assert len(CLASS_SECTIONS) == 11


def ensure_harness() -> None:
    """Build build/tokenizer-harness if it is missing (make's rule has real deps)."""
    if not HARNESS.exists():
        subprocess.run(["make", "build/tokenizer-harness"], cwd=REPO_ROOT, check=True)


def run_membership(cp: int, tmpdir: Path) -> list[int]:
    """Drive the harness `membership` probe on `cp`; return the eleven 0/1 flags."""
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(struct.pack(IN_FORMAT, MODE, cp, b""))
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
    return list(struct.unpack_from(OUT_FORMAT, out_path.read_bytes(), 0))


def linear_scan(cp: int, ranges: tuple[tuple[int, int], ...]) -> int:
    """1 if cp falls inside any inclusive (start, end) range, else 0 (the reference)."""
    return 1 if any(start <= cp <= end for start, end in ranges) else 0


def boundary_points(classes: dict[str, tuple[tuple[int, int], ...]]) -> list[int]:
    """start-1, start, end, end+1 for every range of every section, clamped and deduped."""
    points: set[int] = set()
    for ranges in classes.values():
        for start, end in ranges:
            for cp in (start - 1, start, end, end + 1):
                if 0 <= cp <= MAX_CP:
                    points.add(cp)
    return sorted(points)


def property_5_membership_equals_tables(
    run: Run, tmpdir: Path, classes: dict[str, tuple[tuple[int, int], ...]]
) -> bool:
    """COBOL class/contraction membership equals a linear scan of the file ranges."""
    title = "Property 5: class and contraction membership equals the file tables"
    boundaries = boundary_points(classes)

    # Feature: m4-tokenizer-chat-template, Property 5: class and contraction
    # membership equals the file tables
    # **Validates: Requirements 5.2, 5.3**
    @PBT
    @given(
        st.one_of(
            st.integers(0, MAX_CP),  # random code points across the whole space
            st.sampled_from(boundaries),  # every range edge is in the pool
        )
    )
    def prop(cp: int) -> None:
        got = run_membership(cp, tmpdir)
        want = [linear_scan(cp, classes[name]) for name in CLASS_SECTIONS]
        assert got == want, (
            f"U+{cp:04X}: COBOL {dict(zip(CLASS_SECTIONS, got, strict=False))} != "
            f"linear scan {dict(zip(CLASS_SECTIONS, want, strict=False))}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    tok = open_tokenizer(TOKENIZER)
    with tempfile.TemporaryDirectory(prefix="tok-classes-", dir=REPO_ROOT / "build") as tmp:
        property_5_membership_equals_tables(run, Path(tmp), tok.classes)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
