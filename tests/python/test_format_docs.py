"""Documentation consistency test for the Format_Docs (Requirement 15).

`docs/weight-format.md` and `docs/tokenizer-format.md` are parsed as Markdown
text and compared with the code layout in `tools/weight_format.py` and
`tools/tokenizer_format.py`, the source of truth:

- every six-column field table (`| Offset | Size | Type | Endianness | Name |
  Meaning |`) under its structure heading, row for row in name, offset, size,
  type and endianness, in both directions; the rows cover bytes 0 to size - 1
  exactly once and the heading states the code's structure size; every type
  is in the document's type legend, whose sizes and endianness match
  `tools.binfmt`. Meanings are prose and are not compared;
- the Canonical_Order table of `docs/weight-format.md` against
  `canonical_tensors()` (index, name pattern, shape, source name);
- the Weight_Reader check order (the fenced list and the "What each check
  rejects" table) against `CHECK_ORDER`, position for position, and the
  worked Header_Checksum examples recomputed with `checksum` and
  `header_checksum`;
- in `docs/tokenizer-format.md`, the `SECTIONS` list, the Tokenizer_Reader
  check order (`READER_CHECKS`) and `EXPECTED_PATTERN`.

Each mismatch is one line `FAIL <document>: <structure>: ... doc=<x> code=<y>`
(for a check order: the position and both names); every mismatch is reported
before the driver exits non-zero. Hypothesis then mutates in-memory copies of
the documents (a changed offset, size, type or name, a dropped or added row, a
broken column; a dropped, added or swapped check name) and requires that each
mutation is reported.

The test reads only the two documents and imports no checkpoint code. An audit
hook records every file opened under `models/`; there must be none, so the
result does not depend on what exists there (Requirement 15 criterion 8).
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path
from typing import NamedTuple

REPO = Path(__file__).resolve().parents[2]
MODELS_PREFIX = str(REPO / "models") + os.sep
MODELS_OPENED: list[str] = []


def _audit(event: str, args: tuple) -> None:
    if event == "open" and args and isinstance(args[0], str | bytes | os.PathLike):
        path = os.path.abspath(os.fsdecode(args[0]))
        if (path + os.sep).startswith(MODELS_PREFIX):
            MODELS_OPENED.append(path)


# Installed before the project imports, so that an import-time read is caught too.
sys.addaudithook(_audit)

from harness import PBT, Run, driver_name  # noqa: E402
from hypothesis import given  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

from tools import binfmt  # noqa: E402
from tools import tokenizer_format as tf  # noqa: E402
from tools import weight_format as wf  # noqa: E402

WEIGHT_DOC = "docs/weight-format.md"
TOKENIZER_DOC = "docs/tokenizer-format.md"

FIELD_COLUMNS = ["Offset", "Size", "Type", "Endianness", "Name", "Meaning"]
LEGEND_COLUMNS = ["Type", "Bytes", "Signedness", "Endianness", "GnuCOBOL USAGE (tech.md mapping)"]
TENSOR_COLUMNS = ["Index", "Name", "Shape", "Source"]
CHECK_TABLE_COLUMNS = ["#", "Check", "Fails when"]
EXAMPLE_COLUMNS = [
    "Input",
    "A",
    "B",
    "Header_Checksum (decimal)",
    "Header_Checksum (hex)",
    "stored bytes (LE)",
]


class Structure(NamedTuple):
    doc: str
    name: str
    heading: str
    fields: tuple[binfmt.Field, ...]
    size: int


def _structure(doc: str, level: str, name: str, fields, size: int) -> Structure:
    return Structure(doc, name, f"{level} {name} ({size} bytes)", fields, size)


STRUCTURES: tuple[Structure, ...] = (
    _structure(WEIGHT_DOC, "##", "Weight_Header", wf.HEADER_FIELDS, wf.HEADER_SIZE),
    _structure(WEIGHT_DOC, "##", "Tensor_Directory entry", wf.DIR_ENTRY_FIELDS, wf.DIR_ENTRY_SIZE),
    _structure(TOKENIZER_DOC, "##", "Tokenizer_File header", tf.HEADER_FIELDS, tf.HEADER_SIZE),
    _structure(TOKENIZER_DOC, "###", "Id table entry", tf.ID_ENTRY_FIELDS, tf.ID_ENTRY_SIZE),
    _structure(
        TOKENIZER_DOC,
        "###",
        "Sorted index entry",
        tf.SORTED_ENTRY_FIELDS,
        tf.SORTED_ENTRY_SIZE,
    ),
    _structure(TOKENIZER_DOC, "###", "Byte table entry", tf.BYTE_ENTRY_FIELDS, tf.BYTE_ENTRY_SIZE),
    _structure(
        TOKENIZER_DOC, "###", "Merge table entry", tf.MERGE_ENTRY_FIELDS, tf.MERGE_ENTRY_SIZE
    ),
    _structure(
        TOKENIZER_DOC,
        "###",
        "Special token entry",
        tf.SPECIAL_ENTRY_FIELDS,
        tf.SPECIAL_ENTRY_SIZE,
    ),
    _structure(TOKENIZER_DOC, "###", "Class table head", tf.CLASS_HEAD_FIELDS, tf.CLASS_HEAD_SIZE),
    _structure(TOKENIZER_DOC, "###", "Class range", tf.CLASS_RANGE_FIELDS, tf.CLASS_RANGE_SIZE),
)

WEIGHT_ORDER_HEADING = "## Weight_Reader check order"
TOKENIZER_ORDER_HEADING = "## Tokenizer_Reader check order"


# --- Markdown parsing --------------------------------------------------------


def _headings(lines: list[str]) -> list[int]:
    """Indexes of the heading lines, ignoring `#` lines inside fenced blocks."""
    out, fenced = [], False
    for i, line in enumerate(lines):
        if line.startswith("```"):
            fenced = not fenced
        elif not fenced and line.startswith("#"):
            out.append(i)
    return out


def section(lines: list[str], heading: str) -> tuple[int, int] | None:
    """(first, end) line indexes of the body under the exact heading `heading`."""
    heads = _headings(lines)
    for k, i in enumerate(heads):
        if lines[i].rstrip() == heading:
            return i + 1, heads[k + 1] if k + 1 < len(heads) else len(lines)
    return None


def cells(line: str) -> list[str] | None:
    s = line.strip()
    if len(s) < 2 or not (s.startswith("|") and s.endswith("|")):
        return None
    return [c.strip() for c in s[1:-1].split("|")]


class Table(NamedTuple):
    header: list[str]
    rows: list[tuple[int, str]]  # (line index, raw line)


def first_table(lines: list[str], span: tuple[int, int]) -> Table | None:
    """The first Markdown table in `span`: its header cells and its body rows."""
    i, end = span
    while i < end and not lines[i].lstrip().startswith("|"):
        i += 1
    if i + 1 >= end:
        return None
    header = cells(lines[i]) or []
    rows = []
    j = i + 2  # skip the `| --- |` separator
    while j < end and lines[j].lstrip().startswith("|"):
        rows.append((j, lines[j]))
        j += 1
    return Table(header, rows)


def fenced_block(lines: list[str], span: tuple[int, int]) -> list[str] | None:
    """The non-empty lines of the first fenced block in `span`."""
    i, end = span
    while i < end and not lines[i].startswith("```"):
        i += 1
    if i >= end:
        return None
    out = []
    for j in range(i + 1, end):
        if lines[j].startswith("```"):
            return out
        if lines[j].strip():
            out.append(lines[j].strip())
    return None


def _table_under(lines, doc, heading, columns, errors) -> list[tuple[int, list[str]]] | None:
    """Rows (line number, cells) of the table under `heading` with `columns`."""
    span = section(lines, heading)
    if span is None:
        errors.append(f"{doc}: heading {heading!r} not found")
        return None
    table = first_table(lines, span)
    if table is None:
        errors.append(f"{doc}: {heading}: no table under the heading")
        return None
    if table.header != columns:
        errors.append(f"{doc}: {heading}: table columns {table.header} are not {columns}")
        return None
    rows = []
    for i, raw in table.rows:
        c = cells(raw)
        if c is None or len(c) != len(columns):
            n = "?" if c is None else len(c)
            errors.append(
                f"{doc}: {heading}: line {i + 1}: cannot be parsed into "
                f"{len(columns)} columns ({n} found): {raw.strip()}"
            )
            continue
        rows.append((i + 1, c))
    return rows


def _code(text: str) -> str:
    return text.strip().strip("`")


# --- comparisons ---------------------------------------------------------------


class DocRow(NamedTuple):
    line: int
    offset: int
    size: int
    type: str
    endianness: str
    name: str


def parse_legend(lines: list[str], doc: str, errors: list[str]) -> dict[str, list[str]]:
    rows = _table_under(lines, doc, "## Type legend", LEGEND_COLUMNS, errors) or []
    legend = {_code(c[0]): c for _, c in rows}
    for t in (*binfmt.TYPES, "bytes[n]"):
        if t not in legend:
            errors.append(f"{doc}: type legend: type {t} missing")
            continue
        sample = "bytes[1]" if t == "bytes[n]" else t
        want_bytes = "n" if t == "bytes[n]" else str(binfmt.type_size(t))
        got = legend[t]
        if got[1] != want_bytes:
            errors.append(f"{doc}: type legend: type {t}: bytes doc={got[1]} code={want_bytes}")
        if got[3] != binfmt.endianness(sample):
            errors.append(
                f"{doc}: type legend: type {t}: endianness doc={got[3]} "
                f"code={binfmt.endianness(sample)}"
            )
        if not got[4]:
            errors.append(f"{doc}: type legend: type {t}: no GnuCOBOL USAGE")
    return legend


def check_structure(lines: list[str], s: Structure, legend, errors: list[str]) -> list[DocRow]:
    where = f"{s.doc}: {s.name}"
    raw = _table_under(lines, s.doc, s.heading, FIELD_COLUMNS, errors)
    if raw is None:
        return []
    rows: list[DocRow] = []
    for line, c in raw:
        offset, size, typ, endian, name, _meaning = c
        if not (offset.isdecimal() and size.isdecimal()):
            errors.append(
                f"{where}: line {line}: offset {offset!r} or size {size!r} is not a decimal number"
            )
            continue
        rows.append(DocRow(line, int(offset), int(size), typ, endian, name))

    # Both directions, by name.
    by_name: dict[str, DocRow] = {}
    for r in rows:
        if r.name in by_name:
            errors.append(
                f"{where}: field {r.name}: listed twice (lines {by_name[r.name].line} and {r.line})"
            )
        else:
            by_name[r.name] = r
    code_names = {f.name for f in s.fields}
    for f in s.fields:
        r = by_name.get(f.name)
        code_endian = binfmt.endianness(f.type)
        if r is None:
            errors.append(
                f"{where}: field {f.name}: missing from the document (code: offset={f.offset} "
                f"size={f.size} type={f.type} endianness={code_endian})"
            )
            continue
        for attr, doc_value, code_value in (
            ("offset", r.offset, f.offset),
            ("size", r.size, f.size),
            ("type", r.type, f.type),
            ("endianness", r.endianness, code_endian),
        ):
            if doc_value != code_value:
                errors.append(f"{where}: field {f.name}: {attr} doc={doc_value} code={code_value}")
    for r in rows:
        if r.name not in code_names:
            errors.append(
                f"{where}: field {r.name}: not in the code layout (doc: offset={r.offset} "
                f"size={r.size} type={r.type} endianness={r.endianness}, line {r.line})"
            )

    # Byte coverage: 0 .. size - 1 exactly once, sizes summing to the size in the heading.
    pos = 0
    for r in sorted(rows, key=lambda r: (r.offset, r.size)):
        if r.offset > pos:
            errors.append(f"{where}: bytes {pos} to {r.offset - 1} are covered by no field")
        elif r.offset < pos:
            errors.append(f"{where}: field {r.name}: overlaps the previous field at {r.offset}")
        pos = max(pos, r.offset + r.size)
    if rows and pos != s.size:
        errors.append(f"{where}: fields end at {pos}, structure size is {s.size}")
    total = sum(r.size for r in rows)
    if rows and total != s.size:
        errors.append(f"{where}: field sizes sum to {total}, structure size is {s.size}")

    # Types: defined in the legend, and of the stated size.
    for r in rows:
        legend_name = "bytes[n]" if re.fullmatch(r"bytes\[[0-9]+\]", r.type) else r.type
        if legend_name not in legend:
            errors.append(f"{where}: field {r.name}: type {r.type} is not in the type legend")
            continue
        try:
            n = binfmt.type_size(r.type)
        except ValueError:
            errors.append(f"{where}: field {r.name}: type {r.type} has no size in tools.binfmt")
            continue
        if n != r.size:
            errors.append(f"{where}: field {r.name}: type {r.type} is {n} bytes, size is {r.size}")
    return rows


def compare_order(doc: str, what: str, doc_names: list[str], code_names, errors) -> None:
    """One line per position where the document and the code differ."""
    code_names = list(code_names)
    for i in range(max(len(doc_names), len(code_names))):
        a = doc_names[i] if i < len(doc_names) else "<missing>"
        b = code_names[i] if i < len(code_names) else "<missing>"
        if a != b:
            errors.append(f"{doc}: {what}: position {i + 1}: doc={a} code={b}")


def check_order_block(lines, doc, heading, what, code_names, errors) -> None:
    span = section(lines, heading)
    block = None if span is None else fenced_block(lines, span)
    if block is None:
        errors.append(f"{doc}: {what}: no fenced list under {heading!r}")
        return
    compare_order(doc, what, block, code_names, errors)


def check_tensors(lines: list[str], errors: list[str]) -> None:
    where = f"{WEIGHT_DOC}: Canonical_Order"
    rows = _table_under(lines, WEIGHT_DOC, "### Canonical_Order", TENSOR_COLUMNS, errors) or []
    parsed = []
    for line, (index, name, shape, source) in rows:
        m = re.fullmatch(r"([0-9]+)(?: \+ ([0-9]+)i)?", index)
        dims = re.fullmatch(r"\[([0-9]+(?:, [0-9]+)*)\]", shape)
        if m is None or dims is None:
            errors.append(f"{where}: line {line}: cannot parse index {index!r} or shape {shape!r}")
            continue
        pattern = re.escape(_code(name)).replace(re.escape("<i>"), "(0|[1-9][0-9]*)")
        parsed.append(
            (
                line,
                re.compile(pattern),
                int(m.group(1)),
                int(m.group(2) or 0),
                tuple(int(d) for d in dims.group(1).split(", ")),
                _code(source),
            )
        )
    used = set()
    for k, spec in enumerate(wf.canonical_tensors()):
        hits = [p for p in parsed if p[1].fullmatch(spec.name)]
        if len(hits) != 1:
            errors.append(f"{where}: tensor {spec.name}: matches {len(hits)} rows, expected 1")
            continue
        line, pattern, base, step, shape, source = hits[0]
        used.add(line)
        group = pattern.fullmatch(spec.name).groups()
        i = int(group[0]) if group else 0
        if base + step * i != k:
            errors.append(f"{where}: tensor {spec.name}: index doc={base + step * i} code={k}")
        if shape != spec.shape:
            errors.append(
                f"{where}: tensor {spec.name}: shape doc={list(shape)} code={list(spec.shape)}"
            )
        if source.replace("<i>", str(i)) != spec.source_name:
            errors.append(
                f"{where}: tensor {spec.name}: source doc={source.replace('<i>', str(i))} "
                f"code={spec.source_name}"
            )
    for p in parsed:
        if p[0] not in used:
            errors.append(f"{where}: line {p[0]}: row matches no tensor of canonical_tensors()")


def _example_value(text: str) -> int | None:
    """Recompute the Header_Checksum of a worked example's input description."""
    m = re.fullmatch(r"`([0-9a-f]{2}(?: [0-9a-f]{2})*)`(?: \(.*\))?", text)
    if m:
        return wf.checksum(bytes.fromhex(m.group(1)))
    m = re.fullmatch(r"([0-9,]+) × `([0-9a-f]{2})`", text)
    if m:
        return wf.checksum(bytes.fromhex(m.group(2)) * int(m.group(1).replace(",", "")))
    m = re.fullmatch(
        r"([0-9,]+) bytes, byte i = i mod 256, with bytes 64 to 71 and 208 to 239 read as zero",
        text,
    )
    if m:
        data = bytes(i % 256 for i in range(int(m.group(1).replace(",", ""))))
        return wf.header_checksum(data[: wf.HEADER_SIZE], data[wf.HEADER_SIZE :])
    return None


def check_examples(lines: list[str], errors: list[str]) -> int:
    where = f"{WEIGHT_DOC}: worked Header_Checksum examples"
    rows = _table_under(lines, WEIGHT_DOC, "### Worked examples", EXAMPLE_COLUMNS, errors) or []
    for line, (inp, a, b, dec, hexa, stored) in rows:
        value = _example_value(inp)
        if value is None:
            errors.append(f"{where}: line {line}: cannot interpret the input {inp!r}")
            continue
        for what, doc_value, code_value in (
            ("A", a, str(value & 0xFFFFFFFF)),
            ("B", b, str(value >> 32)),
            ("decimal", dec, str(value)),
            ("hex", hexa, f"0x{value:016X}"),
            ("stored bytes", _code(stored), value.to_bytes(8, "little").hex(" ")),
        ):
            if doc_value != code_value:
                errors.append(f"{where}: line {line}: {what} doc={doc_value} code={code_value}")
    if not rows:
        errors.append(f"{where}: no examples found")
    return len(rows)


# --- the two documents ---------------------------------------------------------


def check_weight_doc(text: str) -> list[str]:
    lines = text.split("\n")
    errors: list[str] = []
    legend = parse_legend(lines, WEIGHT_DOC, errors)
    for s in STRUCTURES:
        if s.doc == WEIGHT_DOC:
            rows = check_structure(lines, s, legend, errors)
            if s.fields is wf.HEADER_FIELDS and rows:
                got = [r.offset for r in rows if r.name == "payload_sha256"]
                if got != [208]:
                    errors.append(f"{WEIGHT_DOC}: Weight_Header: payload_sha256 at {got}, not 208")
    check_tensors(lines, errors)
    check_order_block(
        lines, WEIGHT_DOC, WEIGHT_ORDER_HEADING, "check order", wf.CHECK_ORDER, errors
    )
    rows = _table_under(
        lines, WEIGHT_DOC, "### What each check rejects", CHECK_TABLE_COLUMNS, errors
    )
    if rows is not None:
        compare_order(
            WEIGHT_DOC,
            "check table numbers",
            [c[0] for _, c in rows],
            [str(i + 1) for i in range(len(wf.CHECK_ORDER))],
            errors,
        )
        compare_order(
            WEIGHT_DOC,
            "check table names",
            [_code(c[1]) for _, c in rows],
            wf.CHECK_ORDER,
            errors,
        )
    if wf.CHECK_ORDER[-1] != "payload_checksum":
        errors.append(f"tools/weight_format.py: CHECK_ORDER ends with {wf.CHECK_ORDER[-1]}")
    check_examples(lines, errors)
    return errors


def check_tokenizer_doc(text: str) -> list[str]:
    lines = text.split("\n")
    errors: list[str] = []
    legend = parse_legend(lines, TOKENIZER_DOC, errors)
    for s in STRUCTURES:
        if s.doc == TOKENIZER_DOC:
            check_structure(lines, s, legend, errors)
    check_order_block(lines, TOKENIZER_DOC, "## Layout", "SECTIONS", tf.SECTIONS, errors)
    check_order_block(
        lines, TOKENIZER_DOC, TOKENIZER_ORDER_HEADING, "check order", tf.READER_CHECKS, errors
    )
    span = section(lines, "## Pretokenizer_Regex")
    block = None if span is None else fenced_block(lines, span)
    if block != [tf.EXPECTED_PATTERN]:
        errors.append(
            f"{TOKENIZER_DOC}: Pretokenizer_Regex: doc={block} code={[tf.EXPECTED_PATTERN]}"
        )
    return errors


CHECKERS = {WEIGHT_DOC: check_weight_doc, TOKENIZER_DOC: check_tokenizer_doc}


def read_doc(doc: str) -> str:
    return (REPO / doc).read_text(encoding="utf-8")


# --- Property 22 -----------------------------------------------------------------

SCALAR_TYPES = ("i32", "u32", "u64", "f64")


def _row_line(c: list[str]) -> str:
    return "| " + " | ".join(c) + " |"


def _field_names(s: Structure) -> set[str]:
    return {f.name for f in s.fields}


@st.composite
def table_mutations(draw, docs: dict[str, list[str]]):
    """A mutated copy of one document and the messages that must report it.

    Returns (doc, mutated lines, description, required) where `required` is a
    list of alternatives; each alternative is a list of substrings that one
    error line must all contain.
    """
    s = draw(st.sampled_from(STRUCTURES))
    lines = list(docs[s.doc])
    span = section(lines, s.heading)
    table = first_table(lines, span)
    i, raw = draw(st.sampled_from(table.rows))
    c = cells(raw)
    typ, name = c[2], c[4]
    where = f"{s.doc}: {s.name}"
    kind = draw(st.sampled_from(("offset", "size", "type", "name", "drop", "add", "break")))
    new_name = draw(
        st.from_regex(r"[a-z][a-z0-9_]{0,20}", fullmatch=True).filter(
            lambda n: n not in _field_names(s)
        )
    )
    if kind in ("offset", "size"):
        col = 0 if kind == "offset" else 1
        old = int(c[col])
        new = draw(st.integers(0, 1 << 40).filter(lambda v, old=old: v != old))
        c[col] = str(new)
        lines[i] = _row_line(c)
        required = [[f"{where}: field {name}: {kind} doc={new} code={old}"]]
    elif kind == "type":
        new = draw(
            st.one_of(
                st.sampled_from(SCALAR_TYPES),
                st.integers(1, 600).map(lambda n: f"bytes[{n}]"),
            ).filter(lambda t: t != typ)
        )
        c[2] = new
        lines[i] = _row_line(c)
        required = [[f"{where}: field {name}: type doc={new} code={typ}"]]
    elif kind == "name":
        c[4] = new_name
        lines[i] = _row_line(c)
        required = [
            [f"{where}: field {name}: missing from the document"],
            [f"{where}: field {new_name}: not in the code layout"],
        ]
    elif kind == "drop":
        del lines[i]
        required = [[f"{where}: field {name}: missing from the document"]]
    elif kind == "add":
        add_type = draw(st.sampled_from(SCALAR_TYPES))
        add_offset = draw(st.integers(0, s.size))
        added = [str(add_offset), str(binfmt.type_size(add_type)), add_type, "LE", new_name, "x"]
        lines.insert(i + draw(st.integers(0, 1)), _row_line(added))
        required = [[f"{where}: field {new_name}: not in the code layout"]]
    else:  # break a column: merge two cells, add a cell, or drop the closing bar
        how = draw(st.sampled_from(("merge", "extra", "unclosed")))
        if how == "merge":
            bars = [k for k, ch in enumerate(raw) if ch == "|"][1:-1]
            k = draw(st.sampled_from(bars))
            lines[i] = raw[:k] + raw[k + 1 :]
        elif how == "extra":
            lines[i] = raw.rstrip() + " extra |"
        else:
            lines[i] = raw.rstrip()[:-1]
        required = [[s.heading, "cannot be parsed into 6 columns"]]
        kind = f"break ({how})"
    return s.doc, lines, f"{kind} of row {name!r} in {s.name}", required


@st.composite
def order_mutations(draw, docs: dict[str, list[str]]):
    """A weight doc whose check-order list has one name dropped, added or swapped."""
    lines = list(docs[WEIGHT_DOC])
    first, end = section(lines, WEIGHT_ORDER_HEADING)
    idx = [j for j in range(first, end) if lines[j].strip() in wf.CHECK_ORDER]
    order = list(wf.CHECK_ORDER)
    n = len(order)
    assert [lines[j].strip() for j in idx] == order
    where = f"{WEIGHT_DOC}: check order"
    kind = draw(st.sampled_from(("drop", "add", "swap")))
    if kind == "drop":
        k = draw(st.integers(0, n - 1))
        del lines[idx[k]]
        doc_name = order[k + 1] if k + 1 < n else "<missing>"
        required = [f"{where}: position {k + 1}: doc={doc_name} code={order[k]}"]
        what = f"drop {order[k]} at {k + 1}"
    elif kind == "add":
        k = draw(st.integers(0, n))
        extra = draw(
            st.from_regex(r"[a-z][a-z_]{0,20}", fullmatch=True).filter(lambda x: x not in order)
        )
        lines.insert(idx[k] if k < n else idx[-1] + 1, extra)
        code_name = order[k] if k < n else "<missing>"
        required = [f"{where}: position {k + 1}: doc={extra} code={code_name}"]
        what = f"add {extra} at {k + 1}"
    else:
        a, b = sorted(draw(st.lists(st.integers(0, n - 1), min_size=2, max_size=2, unique=True)))
        lines[idx[a]], lines[idx[b]] = lines[idx[b]], lines[idx[a]]
        required = [
            f"{where}: position {a + 1}: doc={order[b]} code={order[a]}",
            f"{where}: position {b + 1}: doc={order[a]} code={order[b]}",
        ]
        what = f"swap {order[a]} ({a + 1}) and {order[b]} ({b + 1})"
    return lines, what, required


def property_22_format_docs(run: Run, docs: dict[str, str]) -> None:
    # Feature: m1-toolchain-conversion, Property 22: Format_Docs tables match the code layout and cover every byte  # noqa: E501
    # **Validates: Requirements 15.1, 15.2, 15.4, 15.5, 15.6, 15.7, 15.8, 9.8**
    title = "Property 22"
    for doc, text in docs.items():
        errors = CHECKERS[doc](text)
        for e in errors:
            run.check(False, e)
        if not errors:
            print(f"ok {title}: {doc} matches the code layout", flush=True)

    examples = check_examples(docs[WEIGHT_DOC].split("\n"), [])
    print(
        f"ok {title}: compared {len(STRUCTURES)} field tables, "
        f"{len(wf.canonical_tensors())} tensors, {len(wf.CHECK_ORDER)} checks"
        f" and {examples} worked checksum examples",
        flush=True,
    )

    doc_lines = {doc: text.split("\n") for doc, text in docs.items()}

    @PBT
    @given(table_mutations(doc_lines))
    def table_mutation_reported(case) -> None:
        doc, lines, what, required = case
        errors = CHECKERS[doc]("\n".join(lines))
        for alternative in required:
            assert any(all(p in e for p in alternative) for e in errors), (
                f"{what}: no error contains {alternative}; errors: {errors}"
            )

    @PBT
    @given(order_mutations(doc_lines))
    def order_mutation_reported(case) -> None:
        lines, what, required = case
        errors = check_weight_doc("\n".join(lines))
        for line in required:
            assert line in errors, f"{what}: {line!r} not reported; errors: {errors}"

    run.property(table_mutation_reported, f"{title}: every field table mutation is reported")
    run.property(order_mutation_reported, f"{title}: every check order mutation is reported")

    run.check(
        not MODELS_OPENED, f"{title}: opened files under models/: {sorted(set(MODELS_OPENED))}"
    )


def main() -> None:
    run = Run()
    docs = {doc: read_doc(doc) for doc in (WEIGHT_DOC, TOKENIZER_DOC)}
    property_22_format_docs(run, docs)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
