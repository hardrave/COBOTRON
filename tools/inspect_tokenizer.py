"""Tokenizer_Inspector: print the header and section summaries of a Tokenizer_File.

Runs `open_tokenizer(path)` (all seven READER_CHECKS), then prints:

- one `name value` line per header field, in field order;
- `section <name> entries=<n> offset=<o> length=<l>` for each of the 18
  sections. `entries` is the record count for the fixed-size tables, the
  number of Token_Bytes strings (one per id) for `token_bytes`, the byte count
  for `regex`, and the range count for the class and contraction tables;
- `sorted[<k>] id=<id> bytes=<hex>` for the first five Sorted_Index entries;
- `class <name> ranges=<n>` for the three Class_Tables;
- `contraction <letter> code_points=<n>` for the eight Contraction_Letter_Sets.

On any failure prints one line, `INSPECT: error: <path>: <check> (<section>)`
(`(header)` for the header checks), and exits 1.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from tools.binfmt import TYPES
from tools.convert_tokenizer import DEFAULT_OUT
from tools.tokenizer_format import (
    BYTE_ENTRY_SIZE,
    CLASS_SECTIONS,
    HEADER_FIELDS,
    ID_ENTRY_SIZE,
    MERGE_ENTRY_SIZE,
    SECTIONS,
    SORTED_ENTRY_SIZE,
    SPECIAL_ENTRY_SIZE,
    TokenizerData,
    TokenizerFormatError,
    open_tokenizer,
)

DEFAULT_PATH = DEFAULT_OUT
SORTED_SHOWN = 5
CLASS_PREFIX = "class_"
CONTRACTION_PREFIX = "contraction_"
RECORD_SIZES = {
    "id_table": ID_ENTRY_SIZE,
    "sorted_index": SORTED_ENTRY_SIZE,
    "byte_table": BYTE_ENTRY_SIZE,
    "merge_table": MERGE_ENTRY_SIZE,
    "special_table": SPECIAL_ENTRY_SIZE,
    "regex": 1,
}


def format_value(name: str, type_name: str, value) -> str:
    """Text for one header field value."""
    if name == "magic":
        return value.decode("ascii", errors="backslashreplace")
    if name.startswith("reserved"):
        return "zero" if not any(value) else "NONZERO"
    if type_name in TYPES:
        return str(int(value))
    return value.hex()


def header_lines(header: dict) -> list[str]:
    return [f"{f.name} {format_value(f.name, f.type, header[f.name])}" for f in HEADER_FIELDS]


def entry_count(td: TokenizerData, name: str) -> int:
    if name in CLASS_SECTIONS:
        return len(td.classes[name])
    if name == "token_bytes":
        return len(td.tokens)
    return td.sections[name][1] // RECORD_SIZES[name]


def section_lines(td: TokenizerData) -> list[str]:
    return [
        f"section {name} entries={entry_count(td, name)} "
        f"offset={td.sections[name][0]} length={td.sections[name][1]}"
        for name in SECTIONS
    ]


def sorted_lines(td: TokenizerData) -> list[str]:
    return [
        f"sorted[{k}] id={i} bytes={td.tokens[i].hex()}"
        for k, i in enumerate(td.sorted_index[:SORTED_SHOWN])
    ]


def code_points(ranges) -> int:
    return sum(end - start + 1 for start, end in ranges)


def class_lines(td: TokenizerData) -> list[str]:
    lines = []
    for name in CLASS_SECTIONS:
        if name.startswith(CLASS_PREFIX):
            lines.append(f"class {name[len(CLASS_PREFIX) :]} ranges={len(td.classes[name])}")
    for name in CLASS_SECTIONS:
        if name.startswith(CONTRACTION_PREFIX):
            letter = name[len(CONTRACTION_PREFIX) :]
            lines.append(f"contraction {letter} code_points={code_points(td.classes[name])}")
    return lines


def inspect(path: Path) -> list[str]:
    td = open_tokenizer(path)
    return header_lines(td.header) + section_lines(td) + sorted_lines(td) + class_lines(td)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="tools.inspect_tokenizer", description=__doc__.split("\n")[0]
    )
    parser.add_argument("path", nargs="?", type=Path, default=DEFAULT_PATH)
    args = parser.parse_args(argv)
    try:
        lines = inspect(args.path)
    except TokenizerFormatError as exc:
        print(f"INSPECT: error: {args.path}: {exc.check} ({exc.section or 'header'})")
        return 1
    except OSError as exc:
        print(f"INSPECT: error: {args.path}: {exc.strerror or exc}")
        return 1
    except Exception as exc:  # one line, never a traceback
        print(f"INSPECT: error: {args.path}: {type(exc).__name__}: {exc}")
        return 1
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
