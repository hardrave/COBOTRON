"""Tests for tools/break_weights.py: the Broken_File_Generator (Requirement 8).

The generator derives 15 sparse defect files from the committed valid
Weight_File, one per header-and-directory check `magic`...`bounds` plus one
`truncated` file. This driver runs the generator twice from the same valid
input into two separate output directories and then checks, over the 15 defect
targets:

- Property 7 (task 3.2): the generator is deterministic and self-confirming --
  each written file is rejected by the Weight_Reader naming exactly its target
  check (R8.2, R8.3), and the two runs produce byte-identical output files with
  identical names (R8.6).

The two runs are performed once at startup (the generator reads only the
19,200-byte header-and-directory prefix of the committed file and writes sparse
output, so a run takes well under a second); the property then samples over the
15 targets under the COBOTRON_PBT profile. Output goes to a per-run temp
directory; the committed `models/` file is never modified.
"""

from __future__ import annotations

import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import break_weights  # noqa: I001

# The 15 defect targets and the check each file is intended to fail. For the
# 14 header-and-directory defects the target name is also the failing check; the
# `truncated` file fails at `break_weights.TRUNCATED_CHECK`.
_INTENDED: dict[str, str] = {name: name for name, _ in break_weights.DEFECTS}
_INTENDED["truncated"] = break_weights.TRUNCATED_CHECK
TARGETS: tuple[str, ...] = tuple(_INTENDED)
INPUT = break_weights.DEFAULT_INPUT


def _generate(run: Run, root: Path) -> tuple[Path, Path] | None:
    """Run the generator twice from the same valid input into two dirs.

    Returns (dir_a, dir_b) on success, or None if a run did not exit 0 (which
    is recorded as a check failure so the driver still reports and exits 1).
    """
    dir_a = root / "run_a"
    dir_b = root / "run_b"
    code_a = break_weights.main([INPUT, str(dir_a)])
    code_b = break_weights.main([INPUT, str(dir_b)])
    ok = run.check(code_a == 0, f"first generator run exited {code_a}, expected 0")
    ok &= run.check(code_b == 0, f"second generator run exited {code_b}, expected 0")
    return (dir_a, dir_b) if ok else None


def _out_file(d: Path, target: str) -> Path:
    return d / (target + ".bin")


# --- examples: the full set of 15 files is present in both runs -----------


def examples(run: Run, dir_a: Path, dir_b: Path) -> None:
    expected = {t + ".bin" for t in TARGETS}
    run.check(len(expected) == 15, f"expected 15 distinct targets, got {len(expected)}")
    for d, label in ((dir_a, "run_a"), (dir_b, "run_b")):
        names = {p.name for p in d.glob("*.bin")}
        run.check(
            names == expected,
            f"{label} produced {sorted(names)}, expected {sorted(expected)}",
        )


# --- Property 7: deterministic and self-confirming ------------------------
# Validates: Requirements 8.2, 8.3, 8.6


def property_deterministic_self_confirming(run: Run, dir_a: Path, dir_b: Path) -> None:
    @PBT
    @given(target=st.sampled_from(TARGETS))
    def prop(target: str) -> None:
        intended = _INTENDED[target]
        pa = _out_file(dir_a, target)
        pb = _out_file(dir_b, target)

        assert pa.is_file(), f"{target}: {pa} missing from first run"
        assert pb.is_file(), f"{target}: {pb} missing from second run"

        # R8.6: the two runs produce byte-identical files with identical names.
        # The files are sparse: only the first PREFIX_LEN bytes (and any defect
        # byte, which lies within that prefix) are real, the rest is a zero-
        # filled hole up to the logical size. Equal logical size plus equal
        # real prefix bytes therefore proves byte-identical output, without
        # reading the multi-gigabyte hole into memory.
        sa = pa.stat().st_size
        sb = pb.stat().st_size
        assert sa == sb, f"{target}: run sizes differ ({sa} vs {sb})"
        with open(pa, "rb") as fa, open(pb, "rb") as fb:
            head_a = fa.read(break_weights.PREFIX_LEN)
            head_b = fb.read(break_weights.PREFIX_LEN)
        assert head_a == head_b, f"{target}: the two runs' header-and-directory bytes differ"

        # R8.2/R8.3: the Weight_Reader rejects the file naming exactly the
        # intended target check (for `truncated`, the first check whose bytes
        # fall past the file length).
        for p, label in ((pa, "run_a"), (pb, "run_b")):
            try:
                break_weights.wf.open_weights(str(p), verify_payload=False).close()
            except break_weights.wf.WeightFormatError as e:
                assert e.check == intended, (
                    f"{target} ({label}): rejected as {e.check!r}, expected {intended!r}"
                )
            else:
                raise AssertionError(
                    f"{target} ({label}): accepted, expected rejection {intended!r}"
                )

    run.property(prop, "Property 7: Broken_File_Generator is deterministic and self-confirming")


def main() -> None:
    run = Run()
    with tempfile.TemporaryDirectory(prefix="cobotron-break-weights-") as tmp:
        root = Path(tmp)
        dirs = _generate(run, root)
        if dirs is not None:
            dir_a, dir_b = dirs
            examples(run, dir_a, dir_b)
            property_deterministic_self_confirming(run, dir_a, dir_b)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
