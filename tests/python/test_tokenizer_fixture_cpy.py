"""Drift test: the committed tokenizer-fixture.cpy equals a fresh generation.

The Tokenizer_Cases_Fixture has one source of truth,
`tests/fixtures/tokenizer-cases.json`. `tools/gen_tokenizer_fixture_cpy.py`
renders it into `cobol/copy/tokenizer-fixture.cpy`; this test asserts the
committed copybook is byte-identical to what the generator produces now, so the
COBOL table can never silently diverge from the fixture (Requirements 11.1,
12.1, 12.2). Regenerate with `make cobol/copy/tokenizer-fixture.cpy` if this
fails.

Prints `TOKENIZER-FIXTURE TESTS: all passed` and exits 0 on success.
"""

from __future__ import annotations

from pathlib import Path

from harness import Run

from tools.gen_tokenizer_fixture_cpy import N_CASES, generate

CPY = Path(__file__).resolve().parents[2] / "cobol" / "copy" / "tokenizer-fixture.cpy"


def main() -> None:
    run = Run()
    fresh = generate().encode("ascii")
    if run.check(CPY.is_file(), f"copybook {CPY}: expected an existing file, is missing"):
        committed = CPY.read_bytes()
        run.check(
            committed == fresh,
            f"{CPY} is not byte-identical to a fresh generation "
            f"(committed {len(committed)} bytes, generated {len(fresh)} bytes); "
            "run `make cobol/copy/tokenizer-fixture.cpy` to regenerate",
        )
    # The generator and the file must carry the full 24-case table.
    run.check(
        fresh.count(b"05 FILLER.") == N_CASES,
        f"fresh generation has {fresh.count(b'05 FILLER.')} case groups, expected {N_CASES}",
    )
    run.check(
        f"OCCURS {N_CASES} TIMES".encode("ascii") in fresh,
        f"fresh generation is missing the `OCCURS {N_CASES} TIMES` redefinition",
    )
    run.finish("TOKENIZER-FIXTURE")


if __name__ == "__main__":
    main()
