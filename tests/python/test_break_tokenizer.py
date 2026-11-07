"""Tests for tools/break_tokenizer.py: the Broken_File_Generator (Requirement 14).

The generator derives ten defect files from the committed valid Tokenizer_File,
one per Validation_Check `magic`...`class_tables` (nine) plus one `truncated`
file cut below the 512-byte header. This driver runs the generator twice from
the same valid input into two separate output directories and then checks, over
the ten defect targets:

- Property 8 (task 3.2): the generator is deterministic and self-confirming --
  each written file is rejected by the Tokenizer_Reader naming exactly its
  target check (R14.1, R14.3), and the two runs produce byte-identical output
  files with identical names (R14.6).

The seven frozen `READER_CHECKS` are confirmed through `open_tokenizer`; the two
opt-in `COBOL_EXTRA_CHECKS` (`sorted_index_order`, `class_tables`) pass
`open_tokenizer` and are confirmed through `verify_cobol_checks`; the
`truncated` file fails at `break_tokenizer.TRUNCATED_CHECK` (a frozen check).

The two runs are performed once at startup; the property then samples over the
ten targets under the COBOTRON_PBT profile. Output goes to a per-run temp
directory; the committed `models/` file is never modified.
"""

from __future__ import annotations

import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import break_tokenizer  # noqa: I001
from tools import tokenizer_format as tf

# The ten defect targets and the check each file is intended to fail. For the
# nine header/table defects the target name is also the failing check; the
# `truncated` file fails at `break_tokenizer.TRUNCATED_CHECK`.
_INTENDED: dict[str, str] = {name: name for name, _ in break_tokenizer.DEFECTS}
_INTENDED["truncated"] = break_tokenizer.TRUNCATED_CHECK
TARGETS: tuple[str, ...] = tuple(_INTENDED)
INPUT = break_tokenizer.DEFAULT_INPUT


def _generate(run: Run, root: Path) -> tuple[Path, Path] | None:
    """Run the generator twice from the same valid input into two dirs.

    Returns (dir_a, dir_b) on success, or None if a run did not exit 0 (which
    is recorded as a check failure so the driver still reports and exits 1).
    """
    dir_a = root / "run_a"
    dir_b = root / "run_b"
    code_a = break_tokenizer.main([INPUT, str(dir_a)])
    code_b = break_tokenizer.main([INPUT, str(dir_b)])
    ok = run.check(code_a == 0, f"first generator run exited {code_a}, expected 0")
    ok &= run.check(code_b == 0, f"second generator run exited {code_b}, expected 0")
    return (dir_a, dir_b) if ok else None


def _out_file(d: Path, target: str) -> Path:
    return d / (target + ".bin")


def _rejected_check(path: Path) -> str:
    """Reopen `path` through the reader and return the failing check's name.

    Mirrors the generator's two-tier confirmation: a defect targeting one of the
    seven frozen checks is caught by `open_tokenizer`; a `sorted_index_order`/
    `class_tables` defect passes `open_tokenizer` and is caught by
    `verify_cobol_checks`. Raises AssertionError if the file is accepted.
    """
    try:
        data = tf.open_tokenizer(str(path))
    except tf.TokenizerFormatError as e:
        return e.check
    # Passed the seven frozen checks: the defect must be one of the two opt-in
    # checks, caught on the parsed data.
    try:
        tf.verify_cobol_checks(data)
    except tf.TokenizerFormatError as e:
        return e.check
    raise AssertionError(f"{path.name}: accepted, expected rejection")


# --- examples: the full set of ten files is present in both runs ----------


def examples(run: Run, dir_a: Path, dir_b: Path) -> None:
    expected = {t + ".bin" for t in TARGETS}
    run.check(len(expected) == 10, f"expected 10 distinct targets, got {len(expected)}")
    for d, label in ((dir_a, "run_a"), (dir_b, "run_b")):
        names = {p.name for p in d.glob("*.bin")}
        run.check(
            names == expected,
            f"{label} produced {sorted(names)}, expected {sorted(expected)}",
        )


# --- Property 8: deterministic and self-confirming ------------------------
# Validates: Requirements 14.1, 14.3, 14.6


def property_deterministic_self_confirming(run: Run, dir_a: Path, dir_b: Path) -> None:
    @PBT
    @given(target=st.sampled_from(TARGETS))
    def prop(target: str) -> None:
        intended = _INTENDED[target]
        pa = _out_file(dir_a, target)
        pb = _out_file(dir_b, target)

        assert pa.is_file(), f"{target}: {pa} missing from first run"
        assert pb.is_file(), f"{target}: {pb} missing from second run"

        # R14.6: the two runs produce byte-identical files with identical names.
        # Each defect file is a full copy of the under-8 MB tokenizer (or a short
        # prefix for `truncated`), so a direct byte compare is cheap and exact.
        assert pa.read_bytes() == pb.read_bytes(), f"{target}: the two runs' output files differ"

        # R14.1/R14.3: the Tokenizer_Reader rejects the file naming exactly the
        # intended target check (for `truncated`, the first check whose bytes
        # fall past the file length).
        for p, label in ((pa, "run_a"), (pb, "run_b")):
            got = _rejected_check(p)
            assert got == intended, (
                f"{target} ({label}): rejected as {got!r}, expected {intended!r}"
            )

    run.property(prop, "Property 8: Broken_File_Generator is deterministic and self-confirming")


def main() -> None:
    run = Run()
    with tempfile.TemporaryDirectory(prefix="cobotron-break-tokenizer-") as tmp:
        root = Path(tmp)
        dirs = _generate(run, root)
        if dirs is not None:
            dir_a, dir_b = dirs
            examples(run, dir_a, dir_b)
            property_deterministic_self_confirming(run, dir_a, dir_b)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
