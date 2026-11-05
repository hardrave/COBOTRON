"""Drift test: the committed canonical-order.cpy equals a fresh generation.

The Canonical_Order table has one source of truth, `tools.weight_format`.
`tools/gen_canonical_cpy.py` renders it into `cobol/copy/canonical-order.cpy`;
this test asserts the committed copybook is byte-identical to what the
generator produces now, so the COBOL table can never silently diverge from the
Python layout (Requirements 5.1, 5.4). Regenerate with
`make cobol/copy/canonical-order.cpy` if this fails.

Prints `CANONICAL-ORDER TESTS: all passed` and exits 0 on success.
"""

from __future__ import annotations

from pathlib import Path

from harness import Run

from tools.gen_canonical_cpy import N_TENSORS, generate

CPY = Path(__file__).resolve().parents[2] / "cobol" / "copy" / "canonical-order.cpy"


def main() -> None:
    run = Run()
    fresh = generate().encode("ascii")
    if run.check(CPY.is_file(), f"copybook {CPY}: expected an existing file, is missing"):
        committed = CPY.read_bytes()
        run.check(
            committed == fresh,
            f"{CPY} is not byte-identical to a fresh generation "
            f"(committed {len(committed)} bytes, generated {len(fresh)} bytes); "
            "run `make cobol/copy/canonical-order.cpy` to regenerate",
        )
    # The generator and the file must carry the full 146-entry table.
    run.check(
        fresh.count(b"05 FILLER.") == N_TENSORS,
        f"fresh generation has {fresh.count(b'05 FILLER.')} entry groups, expected {N_TENSORS}",
    )
    run.check(
        f"OCCURS {N_TENSORS} TIMES".encode("ascii") in fresh,
        f"fresh generation is missing the `OCCURS {N_TENSORS} TIMES` redefinition",
    )
    run.finish("CANONICAL-ORDER")


if __name__ == "__main__":
    main()
