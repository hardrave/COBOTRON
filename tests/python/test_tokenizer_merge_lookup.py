"""Property 6 of M4: the Merge_Table binary search equals a linear scan.

Drives `build/tokenizer-harness` (task 5.5) in its `merge` mode, which loads
the Tokenizer_File, then for one (left, right) id pair CALLs `TK-FIND-MERGE`
and writes `present`, `rank` and `result`. See the task 5.5 header in
tests/cobol/tokenizer-harness.cob for the record layout.

The COBOL side binary-searches the Merge_Table of the mapped file by
(left, right). This test checks that result against a direct linear scan of the
same table, read from the file through `open_tokenizer` ->
`TokenizerData.merges` (tuples of MergeEntry(left, right, rank, result)). When
the two disagree the file is the authority: the COBOL search is what must match
it.

One property:
  - For present pairs sampled from the Merge_Table, for near-miss neighbours of
    those pairs (left, right +/- 1 and left +/- 1, right), and for random id
    pairs, the COBOL (present, rank, result) verdict equals a linear scan of the
    Merge_Table for the same pair (Requirements 6.3, 6.5).

The harness runs one pair per invocation, so the per-task (fast) profile
samples the pairs; the checkpoint (full) profile draws more. Present pairs and
their near-miss neighbours are offered through `st.sampled_from`, so the
interesting cases are always in the pool a draw can pick from.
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
from tools.tokenizer_format import open_tokenizer

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "tokenizer-harness"
TOKENIZER = DEFAULT_OUT

# Record layout, matching tests/cobol/tokenizer-harness.cob (native
# little-endian on x86-64: BINARY-LONG = i32, PIC X = raw bytes).
MODE = b"merge".ljust(16, b" ")  # EVALUATE compares the space-padded literal
IN_FILL = 4092
IN_FORMAT = f"<16sii{IN_FILL}s"  # mode, left, right, unused padding
OUT_FORMAT = "<3i"  # present, rank, result

# Regular_Token id range; merge pair members and random probes stay inside it.
MAX_ID = 127999


def ensure_harness() -> None:
    """Build build/tokenizer-harness if it is missing (make's rule has real deps)."""
    if not HARNESS.exists():
        subprocess.run(["make", "build/tokenizer-harness"], cwd=REPO_ROOT, check=True)


def run_merge(left: int, right: int, tmpdir: Path) -> tuple[int, int, int]:
    """Drive the harness `merge` probe on (left, right); return (present, rank, result)."""
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(struct.pack(IN_FORMAT, MODE, left, right, b""))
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
    return struct.unpack_from(OUT_FORMAT, out_path.read_bytes(), 0)


def linear_scan(
    left: int, right: int, table: dict[tuple[int, int], tuple[int, int]]
) -> tuple[int, int, int]:
    """(present, rank, result) from a linear scan of the Merge_Table (the reference)."""
    hit = table.get((left, right))
    if hit is None:
        return (0, -1, -1)
    rank, result = hit
    return (1, rank, result)


def near_miss_pairs(table: dict[tuple[int, int], tuple[int, int]]) -> list[tuple[int, int]]:
    """Present pairs plus their left/right +/- 1 neighbours, clamped to the id range."""
    probes: set[tuple[int, int]] = set()
    for left, right in table:
        probes.add((left, right))  # a present pair
        for nl, nr in (
            (left, right - 1),
            (left, right + 1),
            (left - 1, right),
            (left + 1, right),
        ):
            if 0 <= nl <= MAX_ID and 0 <= nr <= MAX_ID:
                probes.add((nl, nr))  # a near-miss neighbour
    return sorted(probes)


def property_6_merge_equals_linear_scan(
    run: Run, tmpdir: Path, table: dict[tuple[int, int], tuple[int, int]]
) -> bool:
    """COBOL Merge_Table binary search equals a linear scan of the file table."""
    title = "Property 6: the Merge_Table binary search equals a linear scan"
    probes = near_miss_pairs(table)

    # Feature: m4-tokenizer-chat-template, Property 6: the Merge_Table binary
    # search equals a linear scan
    # **Validates: Requirements 6.3, 6.5**
    @PBT
    @given(
        st.one_of(
            st.sampled_from(probes),  # present pairs and their near-miss neighbours
            st.tuples(st.integers(0, MAX_ID), st.integers(0, MAX_ID)),  # random pairs
        )
    )
    def prop(pair: tuple[int, int]) -> None:
        left, right = pair
        got = run_merge(left, right, tmpdir)
        want = linear_scan(left, right, table)
        assert got == want, (
            f"({left}, {right}): COBOL (present, rank, result)={got} != linear scan {want}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    tok = open_tokenizer(TOKENIZER)
    table = {(m.left, m.right): (m.rank, m.result) for m in tok.merges}
    with tempfile.TemporaryDirectory(prefix="tok-merge-", dir=REPO_ROOT / "build") as tmp:
        property_6_merge_equals_linear_scan(run, Path(tmp), table)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
