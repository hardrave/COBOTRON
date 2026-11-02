"""Tests for the character class tables in models/cobotron/tokenizer.bin (Requirement 12).

Sections, run in this order by `main`:
- open: the Tokenizer_File through `open_tokenizer`, which also confirms each
  class section is a range count followed by that many ranges;
- Property 12: the eleven tables (three Class_Tables, eight
  Contraction_Letter_Sets) are well formed, checked exhaustively: every range
  of every table, every code point from 0 to 0x10FFFF for the disjointness of
  letters, numbers and whitespace, and the ASCII forms of each contraction
  letter. The same checker is then run on in-memory defective copies, each of
  which must be reported by its own check;
- Property 13: the eleven tables agree with the pinned `tokenizers` package.
  `classprobe.measure` re-measures every table over all 1,112,064
  Unicode_Scalar_Values with the documented probes, and `classprobe.cross_check`
  runs the cross-check rows through the full loaded pre-tokenizer against the
  file's contraction letter sets. The first 20 disagreements are printed as
  `U+XXXX <class> file=<0/1> tokenizers=<0/1>`, then the total. An in-memory
  whitespace table without U+0020 must be reported at U+0020.

The file is only read.
"""

from __future__ import annotations

import time

import numpy as np
from harness import Run, driver_name

from tools import classprobe
from tools.classprobe import Disagreement
from tools.convert_tokenizer import DEFAULT_OUT, DEFAULT_SOURCE
from tools.tokenizer_format import (
    CLASS_HEAD_SIZE,
    CLASS_RANGE_SIZE,
    CLASS_SECTIONS,
    TokenizerData,
    TokenizerFormatError,
    is_scalar,
    open_tokenizer,
)

TOKENIZER = DEFAULT_OUT
TOKENIZER_JSON = DEFAULT_SOURCE  # the Checkpoint tokenizer.json
SHOW_DISAGREEMENTS = 20  # Requirement 12 criterion 5
CODE_SPACE = 0x110000
CLASS_TABLES = ("class_letter", "class_number", "class_whitespace")
CONTRACTION_LETTERS = "delmrstv"  # Requirement 12 criterion 2
SURROGATES = (0xD800, 0xDFFF)

Ranges = tuple[tuple[int, int], ...]


def table_problems(name: str, ranges: Ranges) -> list[tuple[str, str]]:
    """(check, message) for each violation of Requirement 12 criterion 3 in one table."""
    problems = []
    prev_end = None
    for i, (start, end) in enumerate(ranges):
        where = f"{name} range {i} (U+{start:04X}..U+{end:04X})"
        if start > end:
            problems.append(("start<=end", f"{where}: start greater than end"))
        if not (is_scalar(start) and is_scalar(end)) or (
            start <= SURROGATES[1] and end >= SURROGATES[0]
        ):
            problems.append(("scalar", f"{where}: contains a value that is not a scalar value"))
        if prev_end is not None and start <= prev_end + 1:
            problems.append(
                ("gap", f"{where}: start not greater than previous end U+{prev_end:04X} + 1")
            )
        prev_end = end
    return problems


def membership(ranges: Ranges) -> np.ndarray:
    """Boolean array over all 0x110000 code points; out-of-space parts are clipped."""
    member = np.zeros(CODE_SPACE, dtype=bool)
    for start, end in ranges:
        member[max(start, 0) : min(end, CODE_SPACE - 1) + 1] = True
    return member


def disjoint_problems(classes: dict[str, Ranges]) -> list[tuple[str, str]]:
    """Code points in more than one of the letter, number and whitespace tables."""
    count = sum(membership(classes[n]).astype(np.uint8) for n in CLASS_TABLES)
    shared = np.flatnonzero(count > 1)
    if not len(shared):
        return []
    first = ", ".join(f"U+{c:04X}" for c in shared[:10])
    return [("disjoint", f"{len(shared)} code points in more than one class table: {first}")]


def ascii_problems(classes: dict[str, Ranges]) -> list[tuple[str, str]]:
    """Contraction_Letter_Sets missing the ASCII lower or upper case form of the letter."""
    problems = []
    for letter in CONTRACTION_LETTERS:
        name = f"contraction_{letter}"
        member = membership(classes[name])
        for ch in (letter, letter.upper()):
            if not member[ord(ch)]:
                problems.append(("ascii", f"{name}: missing U+{ord(ch):04X} {ch!r}"))
    return problems


def well_formed_problems(classes: dict[str, Ranges]) -> list[tuple[str, str]]:
    problems = []
    for name in CLASS_SECTIONS:
        problems += table_problems(name, classes[name])
    return problems + disjoint_problems(classes) + ascii_problems(classes)


# Feature: m1-toolchain-conversion, Property 12: Class tables are well formed
def property_12_class_tables_well_formed(run: Run, tok: TokenizerData) -> None:
    """**Validates: Requirements 12.1, 12.2, 12.3**"""
    title = "Property 12: Class tables are well formed"
    start = time.monotonic()
    classes = tok.classes
    ok = run.check(
        tuple(classes) == CLASS_SECTIONS and len(CLASS_SECTIONS) == 11,
        f"{title}: tables {tuple(classes)}, expected the 11 names {CLASS_SECTIONS}",
    )
    expected = tuple(CLASS_TABLES) + tuple(f"contraction_{x}" for x in CONTRACTION_LETTERS)
    ok &= run.check(
        CLASS_SECTIONS == expected, f"{title}: CLASS_SECTIONS {CLASS_SECTIONS} != {expected}"
    )
    if not ok:
        return
    for name in CLASS_SECTIONS:  # criterion 1: a range count followed by that many ranges
        length = tok.sections[name][1]
        n = len(classes[name])
        ok &= run.check(
            n > 0 and length == CLASS_HEAD_SIZE + CLASS_RANGE_SIZE * n,
            f"{title}: {name}: {n} ranges in a section of {length} bytes",
        )
    for _, msg in well_formed_problems(classes):
        ok &= run.check(False, f"{title}: {msg}")

    # The checker must catch each defect on an in-memory copy, by its own check.
    def with_table(name: str, ranges: Ranges) -> dict[str, Ranges]:
        return {**classes, name: ranges}

    letter, number = classes["class_letter"], classes["class_number"]
    ws = classes["class_whitespace"]
    s = classes["contraction_s"]
    defects = {
        "start<=end": with_table("class_number", ((number[0][1], number[0][0]), *number[1:])),
        "scalar": with_table("class_whitespace", (*ws, (0x10FFFF, 0x110000))),
        "scalar surrogate": with_table("class_whitespace", (*ws, (0xDFFF, 0xDFFF))),
        "gap": with_table("class_letter", (letter[0], (letter[0][1] + 1, letter[0][1] + 1))),
        "gap order": with_table("class_letter", (letter[1], letter[0], *letter[2:])),
        "disjoint": with_table("class_number", tuple(sorted({*number, (0x20, 0x20)}))),
        "ascii": with_table("contraction_s", tuple(r for r in s if not r[0] <= 0x53 <= r[1])),
    }
    for label, copy in defects.items():
        expected_check = label.split()[0]
        found = {check for check, _ in well_formed_problems(copy)}
        ok &= run.check(
            expected_check in found,
            f"{title}: defect {label!r} not reported by check {expected_check!r}; got {found}",
        )
    if ok:
        sizes = " ".join(f"{n.removeprefix('class_')}={len(classes[n])}" for n in CLASS_SECTIONS)
        print(f"ok {title} ({time.monotonic() - start:.1f} s; ranges {sizes})", flush=True)


def scalar_mask() -> np.ndarray:
    """Boolean array over all 0x110000 code points: True at Unicode_Scalar_Values."""
    mask = np.ones(CODE_SPACE, dtype=bool)
    mask[SURROGATES[0] : SURROGATES[1] + 1] = False
    return mask


def table_disagreements(
    file_tables: dict[str, Ranges], measured: dict[str, list[int]]
) -> list[Disagreement]:
    """Scalar values whose membership differs between the file's ranges and the
    measured code point lists, ordered by code point and then by table."""
    scalars = scalar_mask()
    out = []
    for k, name in enumerate(CLASS_SECTIONS):
        in_file = membership(file_tables[name])
        observed = np.zeros(CODE_SPACE, dtype=bool)
        observed[np.asarray(measured[name], dtype=np.int64)] = True
        for cp in np.flatnonzero((in_file != observed) & scalars):
            cp = int(cp)
            out.append((cp, k, Disagreement(cp, name, int(in_file[cp]), int(observed[cp]))))
    return [d for _, _, d in sorted(out)]


def report_disagreements(run: Run, title: str, found: list[Disagreement]) -> bool:
    """Print the first 20 disagreements and the total (criterion 5); a failure if any."""
    for d in found[:SHOW_DISAGREEMENTS]:
        print(d, flush=True)
    return run.check(not found, f"{title}: {len(found)} disagreements")


# Feature: m1-toolchain-conversion, Property 13: Class tables agree with the pinned pre-tokenizer (model-based)  # noqa: E501
def property_13_class_tables_agree(run: Run, tok: TokenizerData) -> None:
    """**Validates: Requirements 12.4, 12.5, 12.6, 12.7**"""
    title = "Property 13: Class tables agree with the pinned pre-tokenizer"
    start = time.monotonic()
    classes = tok.classes
    try:
        measured = classprobe.measure(TOKENIZER_JSON)
    except (OSError, ValueError) as exc:
        run.check(False, f"{title}: measure {TOKENIZER_JSON}: {exc}")
        return
    measure_time = time.monotonic() - start
    ok = run.check(
        tuple(measured) == CLASS_SECTIONS,
        f"{title}: measured tables {tuple(measured)}, expected {CLASS_SECTIONS}",
    )
    if not ok:
        return
    # Every scalar value, all eleven tables, against the documented probes.
    base = table_disagreements(classes, measured)
    found = list(base)
    # The cross-check rows of the full loaded pre-tokenizer against the file's sets.
    try:
        found += classprobe.cross_check(TOKENIZER_JSON, classes)
    except (OSError, ValueError) as exc:
        run.check(False, f"{title}: cross_check {TOKENIZER_JSON}: {exc}")
        return
    ok = report_disagreements(run, title, found)
    # Criterion 7: a whitespace table without U+0020 must be reported at U+0020.
    ws = classes["class_whitespace"]
    no_space = membership(ws)
    no_space[0x20] = False
    copy = {
        **classes,
        "class_whitespace": tuple(classprobe.to_ranges(np.flatnonzero(no_space).tolist())),
    }
    # Only what the removal adds is judged, so a defect elsewhere is reported once.
    expected = Disagreement(0x20, "class_whitespace", 0, 1)
    added = [d for d in table_disagreements(copy, measured) if d not in base]
    if run.check(
        added == [expected],
        f"{title}: whitespace copy without U+0020 added {[str(d) for d in added[:5]]}"
        f" ({len(added)} in total), expected only {expected}",
    ):
        print(f"ok {title} self-check: {expected}", flush=True)
    else:
        ok = False
    if ok:
        print(
            f"ok {title} ({time.monotonic() - start:.1f} s; measure {measure_time:.1f} s;"
            f" {len(classprobe.SCALARS)} scalar values, {len(CLASS_SECTIONS)} tables,"
            f" {len(classprobe.CROSS_CHECKS)} cross-check rows)",
            flush=True,
        )


def main() -> None:
    run = Run()
    start = time.monotonic()
    try:
        tok = open_tokenizer(TOKENIZER)
    except (OSError, TokenizerFormatError) as exc:
        run.check(False, f"open {TOKENIZER}: {exc}")
        run.finish(driver_name(__file__))
    print(f"ok open {TOKENIZER.name}", flush=True)
    property_12_class_tables_well_formed(run, tok)
    property_13_class_tables_agree(run, tok)
    print(f"runtime {time.monotonic() - start:.1f} s", flush=True)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
