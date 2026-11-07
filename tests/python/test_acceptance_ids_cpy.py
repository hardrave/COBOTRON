"""Drift test: the committed acceptance-ids.cpy equals a fresh generation.

The acceptance question text and its 42 reference prompt_ids have one source of
truth, `tests/fixtures/acceptance.json`. `tools/gen_acceptance_ids_cpy.py`
renders them into `cobol/copy/acceptance-ids.cpy`; this test asserts the
committed copybook is byte-identical to what the generator produces now, so the
COBOL table can never silently diverge from the fixture (Requirements 9.3,
13.1, 13.3). Regenerate with `make cobol/copy/acceptance-ids.cpy` if this fails.

Prints `ACCEPTANCE-IDS TESTS: all passed` and exits 0 on success.
"""

from __future__ import annotations

from pathlib import Path

from harness import Run

from tools.gen_acceptance_ids_cpy import N_IDS, generate

CPY = Path(__file__).resolve().parents[2] / "cobol" / "copy" / "acceptance-ids.cpy"


def main() -> None:
    run = Run()
    fresh = generate().encode("ascii")
    if run.check(CPY.is_file(), f"copybook {CPY}: expected an existing file, is missing"):
        committed = CPY.read_bytes()
        run.check(
            committed == fresh,
            f"{CPY} is not byte-identical to a fresh generation "
            f"(committed {len(committed)} bytes, generated {len(fresh)} bytes); "
            "run `make cobol/copy/acceptance-ids.cpy` to regenerate",
        )
    # The generator and the file must carry the full 42-id table.
    run.check(
        fresh.count(b"05 FILLER BINARY-LONG VALUE") == N_IDS,
        f"fresh generation has {fresh.count(b'05 FILLER BINARY-LONG VALUE')} id "
        f"entries, expected {N_IDS}",
    )
    run.check(
        f"OCCURS {N_IDS} TIMES".encode("ascii") in fresh,
        f"fresh generation is missing the `OCCURS {N_IDS} TIMES` redefinition",
    )
    run.finish("ACCEPTANCE-IDS")


if __name__ == "__main__":
    main()
