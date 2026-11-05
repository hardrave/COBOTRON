"""Drift test for cobol/copy/architecture.cpy (Requirement 4.1, 4.3).

The copybook holds the expected Architecture_Constants the WEIGHT-LOADER's
`architecture` check compares the header against. Its values must mirror the
single source of truth, `tools.weight_format.ARCHITECTURE_VALUES` (which is
built from `tools.constants`). This driver parses the copybook's `VALUE`
clauses and asserts, for every field:

- each integer `BINARY-LONG VALUE n` equals its constant;
- each `PIC X(8) VALUE X"..."` literal equals `struct.pack("<d", value)` for
  the matching f64 constant, so the bit-for-bit comparison the loader performs
  uses exactly the reference pattern.

The copybook therefore cannot silently drift from the Python layout: a change
to a constant that is not echoed here (or a mistyped hex pattern) fails this
gate. Only the copybook and `tools/` code are read; no checkpoint under
`models/` is touched.
"""

from __future__ import annotations

import re
import struct
from pathlib import Path

from harness import Run

from tools.weight_format import ARCHITECTURE_VALUES

REPO = Path(__file__).resolve().parents[2]
COPYBOOK = REPO / "cobol" / "copy" / "architecture.cpy"

# Copybook field name -> ARCHITECTURE_VALUES key. Header-field order, matching
# the order the `architecture` check evaluates (design, Requirement 4.2).
FIELD_TO_KEY = {
    "WL-EXP-TIED-EMBEDDINGS": "tied_embeddings",
    "WL-EXP-HIDDEN-SIZE": "hidden_size",
    "WL-EXP-NUM-LAYERS": "num_layers",
    "WL-EXP-NUM-HEADS": "num_heads",
    "WL-EXP-NUM-KV-HEADS": "num_kv_heads",
    "WL-EXP-HEAD-DIM": "head_dim",
    "WL-EXP-INTERMEDIATE": "intermediate_size",
    "WL-EXP-VOCAB-SIZE": "vocab_size",
    "WL-EXP-HIDDEN-ACT-CODE": "hidden_act_code",
    "WL-EXP-ROPE-TYPE-CODE": "rope_type_code",
    "WL-EXP-ROPE-ORIG-MAX": "rope_original_max_pos",
    "WL-EXP-BOS-ID": "bos_id",
    "WL-EXP-EOS-ID": "eos_id",
    "WL-EXP-START-HEADER-ID": "start_header_id",
    "WL-EXP-END-HEADER-ID": "end_header_id",
    "WL-EXP-EOT-ID": "eot_id",
    "WL-EXP-RMS-NORM-EPS": "rms_norm_eps",
    "WL-EXP-ROPE-THETA": "rope_theta",
    "WL-EXP-ROPE-FACTOR": "rope_factor",
    "WL-EXP-ROPE-LOW-FREQ": "rope_low_freq_factor",
    "WL-EXP-ROPE-HIGH-FREQ": "rope_high_freq_factor",
}

# A `05` line ending in a period, after stripping comment (`*>`) lines.
INT_RE = re.compile(r"^05\s+(\S+)\s+BINARY-LONG\s+VALUE\s+(-?\d+)\s*\.$")
F64_RE = re.compile(r'^05\s+(\S+)\s+PIC\s+X\(8\)\s+VALUE\s+X"([0-9A-Fa-f]{16})"\s*\.$')


def parse_copybook(text: str) -> dict[str, tuple[str, object]]:
    """Return {field: (kind, value)}: ('int', n) or ('f64bits', bytes)."""
    fields: dict[str, tuple[str, object]] = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("*>"):
            continue
        m = INT_RE.match(line)
        if m:
            fields[m.group(1)] = ("int", int(m.group(2)))
            continue
        m = F64_RE.match(line)
        if m:
            fields[m.group(1)] = ("f64bits", bytes.fromhex(m.group(2)))
    return fields


def check_copybook(run: Run) -> None:
    title = "architecture.cpy mirrors ARCHITECTURE_VALUES"
    before = run.failures
    if not run.check(COPYBOOK.is_file(), f"copybook {COPYBOOK} is missing"):
        return
    fields = parse_copybook(COPYBOOK.read_text(encoding="utf-8"))

    for field, key in FIELD_TO_KEY.items():
        parsed = fields.get(field)
        if not run.check(parsed is not None, f"{field}: no VALUE clause parsed from the copybook"):
            continue
        kind, value = parsed
        want = ARCHITECTURE_VALUES[key]
        if isinstance(want, float):
            run.check(
                kind == "f64bits",
                f"{field}: expected a PIC X(8) f64 pattern for {key}, got a {kind} literal",
            )
            if kind == "f64bits":
                expected = struct.pack("<d", want)
                run.check(
                    value == expected,
                    f"{field}: X\"{value.hex().upper()}\" != struct.pack('<d', {key}={want!r}) "
                    f'= X"{expected.hex().upper()}"',
                )
        else:
            run.check(
                kind == "int",
                f"{field}: expected a BINARY-LONG integer for {key}, got a {kind} literal",
            )
            if kind == "int":
                run.check(
                    value == want,
                    f"{field}: VALUE {value} != {key} = {want}",
                )

    # No stray WL-EXP field in the copybook that the test does not map.
    for field in fields:
        if field.startswith("WL-EXP-"):
            run.check(
                field in FIELD_TO_KEY,
                f"{field}: present in the copybook but not mapped to a constant by this test",
            )

    # Every source-of-truth key is represented exactly once.
    mapped_keys = set(FIELD_TO_KEY.values())
    for key in ARCHITECTURE_VALUES:
        run.check(
            key in mapped_keys, f"ARCHITECTURE_VALUES key {key!r} is not covered by the copybook"
        )

    if run.failures == before:
        f64_count = sum(1 for v in ARCHITECTURE_VALUES.values() if isinstance(v, float))
        print(
            f"ok {title} ({len(FIELD_TO_KEY)} constants: {f64_count} f64 bit-for-bit)",
            flush=True,
        )


def main() -> None:
    run = Run()
    check_copybook(run)
    run.finish("ARCHITECTURE")


if __name__ == "__main__":
    main()
