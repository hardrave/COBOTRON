"""Tokenizer_File format: layout, builder and Tokenizer_Reader.

The file is little-endian: a 512-byte header at offset 0, then 18 sections in
`SECTIONS` order, each starting at the next multiple of 64 with zero bytes in
between. Every integer is an unsigned 32-bit (`u32`) or 64-bit (`u64`) value;
every offset and length is a `u64` counted in bytes from the start of the file.
`docs/tokenizer-format.md` documents every byte; the Field tables below are the
source of truth for the code.

`build` turns a parsed `tokenizer.json` plus the measured character classes into
the file's bytes (pure and deterministic). `open_tokenizer` reads a file back,
runs the seven `READER_CHECKS` in order and returns every table.
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from typing import NamedTuple

import numpy as np

from tools import byte_level
from tools import constants as C
from tools.binfmt import Field, pack_fields, type_size, unpack_fields

MAGIC = b"COBOTTOK"
FORMAT_VERSION = 1
HEADER_SIZE = 512
ALIGNMENT = 64
BYTE_VALUES = 256
SPECIAL_TOKENS = C.VOCAB_SIZE - C.REGULAR_TOKENS

SECTIONS: tuple[str, ...] = (
    "id_table",
    "sorted_index",
    "byte_table",
    "merge_table",
    "special_table",
    "regex",
    "token_bytes",
    "class_letter",
    "class_number",
    "class_whitespace",
    "contraction_d",
    "contraction_e",
    "contraction_l",
    "contraction_m",
    "contraction_r",
    "contraction_s",
    "contraction_t",
    "contraction_v",
)
# Sections stored as a Class table head followed by Class ranges. `build` takes
# its class sets keyed by these names.
CLASS_SECTIONS: tuple[str, ...] = SECTIONS[7:]

# The Llama 3 Pretokenizer_Regex, as `tokenizer.json` holds it after JSON decoding.
EXPECTED_PATTERN = (
    r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}"
    r"| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"
)

_SECTION_BASE = 80  # offset of the first section field pair in the header
_SECTION_PAIR = 16  # one u64 offset plus one u64 length

HEADER_FIELDS: tuple[Field, ...] = (
    Field("magic", 0, 8, "bytes[8]", "ASCII `COBOTTOK`"),
    Field("format_version", 8, 4, "u32", "1"),
    Field("section_count", 12, 4, "u32", str(len(SECTIONS))),
    Field("header_size", 16, 8, "u64", str(HEADER_SIZE)),
    Field("file_size", 24, 8, "u64", "total bytes"),
    Field("max_token_bytes", 32, 8, "u64", f"longest Token_Bytes over all {C.VOCAB_SIZE:,} ids"),
    Field("token_count", 40, 4, "u32", str(C.VOCAB_SIZE)),
    Field("regular_count", 44, 4, "u32", str(C.REGULAR_TOKENS)),
    Field("special_count", 48, 4, "u32", str(SPECIAL_TOKENS)),
    Field("merge_count", 52, 4, "u32", "number of merges"),
    Field("ignore_merges", 56, 4, "u32", "1 if `model.ignore_merges` is true, else 0"),
    Field("bos_id", 60, 4, "u32", str(C.BOS_ID)),
    Field("eos_id", 64, 4, "u32", str(C.EOS_ID)),
    Field("start_header_id", 68, 4, "u32", str(C.START_HEADER_ID)),
    Field("end_header_id", 72, 4, "u32", str(C.END_HEADER_ID)),
    Field("eot_id", 76, 4, "u32", str(C.EOT_ID)),
    *(
        f
        for k, s in enumerate(SECTIONS)
        for f in (
            Field(
                f"{s}_offset",
                _SECTION_BASE + _SECTION_PAIR * k,
                8,
                "u64",
                "from the start of the file, a multiple of 64",
            ),
            Field(f"{s}_length", _SECTION_BASE + _SECTION_PAIR * k + 8, 8, "u64", "bytes"),
        )
    ),
    Field("reserved", 368, 144, "bytes[144]", "zero"),
)

ID_ENTRY_SIZE = 16
ID_ENTRY_FIELDS: tuple[Field, ...] = (
    Field("offset", 0, 8, "u64", "start of the id's Token_Bytes, from the start of the file"),
    Field("length", 8, 8, "u64", "length of the Token_Bytes, at least 1"),
)

SORTED_ENTRY_SIZE = 4
SORTED_ENTRY_FIELDS: tuple[Field, ...] = (
    Field("id", 0, 4, "u32", "Regular_Token id, in unsigned byte-wise order of Token_Bytes"),
)

BYTE_ENTRY_SIZE = 4
BYTE_ENTRY_FIELDS: tuple[Field, ...] = (
    Field("id", 0, 4, "u32", "id of the Regular_Token whose bytes are the single byte b"),
)

MERGE_ENTRY_SIZE = 16
MERGE_ENTRY_FIELDS: tuple[Field, ...] = (
    Field("left", 0, 4, "u32", "id of the left part"),
    Field("right", 4, 4, "u32", "id of the right part"),
    Field("rank", 8, 4, "u32", "zero-based position in the `tokenizer.json` merge list"),
    Field("result", 12, 4, "u32", "id of the concatenation"),
)

SPECIAL_ENTRY_SIZE = 24
SPECIAL_ENTRY_FIELDS: tuple[Field, ...] = (
    Field("id", 0, 4, "u32", "Special_Token id"),
    Field("reserved", 4, 4, "u32", "zero"),
    Field(
        "offset", 8, 8, "u64", "start of the text inside `token_bytes`, from the start of the file"
    ),
    Field("length", 16, 8, "u64", "length of the UTF-8 text"),
)

CLASS_HEAD_SIZE = 8
CLASS_HEAD_FIELDS: tuple[Field, ...] = (
    Field("range_count", 0, 4, "u32", "number of ranges that follow"),
    Field("reserved", 4, 4, "u32", "zero"),
)

CLASS_RANGE_SIZE = 8
CLASS_RANGE_FIELDS: tuple[Field, ...] = (
    Field("start", 0, 4, "u32", "first code point of the range"),
    Field("end", 4, 4, "u32", "last code point of the range (inclusive)"),
)

# The checks of `open_tokenizer`, in the order they run.
READER_CHECKS: tuple[str, ...] = (
    "magic",
    "format_version",
    "header_size",
    "file_size",
    "section_bounds",
    "section_overlap",
    "entry_counts",
)

# The two further checks the COBOL reader (M4) runs after the seven READER_CHECKS
# on an already-parsed, already-valid file. `verify_cobol_checks` runs them from
# Python so the Broken_File_Generator and its tests can target them by name.
COBOL_EXTRA_CHECKS: tuple[str, ...] = ("sorted_index_order", "class_tables")

_NUMPY_TYPES = {"i32": "<i4", "u32": "<u4", "u64": "<u8", "f64": "<f8"}


def record_dtype(fields: tuple[Field, ...], size: int) -> np.dtype:
    """A numpy structured dtype with exactly the layout of a Field table."""
    return np.dtype(
        {
            "names": [f.name for f in fields],
            "formats": [_NUMPY_TYPES.get(f.type, f"V{type_size(f.type)}") for f in fields],
            "offsets": [f.offset for f in fields],
            "itemsize": size,
        }
    )


def align(n: int, to: int = ALIGNMENT) -> int:
    return -(-n // to) * to


def to_ranges(cps) -> list[tuple[int, int]]:
    """Strictly increasing code points to maximal inclusive (start, end) ranges."""
    ranges: list[tuple[int, int]] = []
    prev = None
    for c in cps:
        if prev is not None and c <= prev:
            raise ValueError(f"code points not strictly increasing at {c:#x}")
        if ranges and c == ranges[-1][1] + 1:
            ranges[-1] = (ranges[-1][0], c)
        else:
            ranges.append((c, c))
        prev = c
    return ranges


def is_scalar(c: int) -> bool:
    """True for a Unicode_Scalar_Value (0 to 0x10FFFF, surrogates excluded)."""
    return 0 <= c <= 0x10FFFF and not 0xD800 <= c <= 0xDFFF


# --- builder -----------------------------------------------------------------


def split_pattern(tokenizer_json: dict) -> str:
    """The pattern string of the `Split` pre-tokenizer step."""
    pre = tokenizer_json.get("pre_tokenizer") or {}
    steps = pre.get("pretokenizers", []) if pre.get("type") == "Sequence" else [pre]
    for step in steps:
        if isinstance(step, dict) and step.get("type") == "Split":
            pattern = step.get("pattern") or {}
            if isinstance(pattern.get("Regex"), str):
                return pattern["Regex"]
    raise ValueError("tokenizer.json has no Split pre-tokenizer step with a Regex pattern")


def merge_parts(merge) -> tuple[str, str]:
    """A merge as (left, right), from `"a b"` or `[a, b]` notation."""
    parts = merge.split(" ") if isinstance(merge, str) else list(merge)
    if len(parts) != 2 or not all(isinstance(p, str) for p in parts):
        raise ValueError(f"merge {merge!r} does not have exactly two parts")
    return parts[0], parts[1]


def _pack_records(fields, size, n, columns: dict) -> bytes:
    arr = np.zeros(n, dtype=record_dtype(fields, size))
    for name, values in columns.items():
        arr[name] = values
    return arr.tobytes()


def build(tokenizer_json: dict, class_sets: dict[str, list[int]]) -> bytes:
    """The bytes of the Tokenizer_File for a parsed `tokenizer.json`.

    `class_sets` maps each name of `CLASS_SECTIONS` to its strictly increasing
    code points. The counts in the header come from the data, so small synthetic
    vocabularies build too; they still need a single-byte token for every byte
    value. Raises ValueError on input that cannot form a well-formed file; the
    Tokenizer_Converter validates and reports problems before calling this.
    """
    model = tokenizer_json["model"]
    vocab: dict[str, int] = model["vocab"]

    # Regular_Tokens, by id 0 .. n_regular - 1.
    n_regular = len(vocab)
    strings: list[str | None] = [None] * n_regular
    for s, i in vocab.items():
        if not (isinstance(i, int) and 0 <= i < n_regular) or strings[i] is not None:
            raise ValueError(f"vocabulary ids are not exactly 0 to {n_regular - 1} (id {i!r})")
        strings[i] = s
    regular = [byte_level.decode(s) for s in strings]
    for i, b in enumerate(regular):
        if not b:
            raise ValueError(f"id {i}: empty token")
    index = {b: i for i, b in enumerate(regular)}
    if len(index) != n_regular:
        raise ValueError("two Regular_Tokens have the same bytes")

    # Special_Tokens, by id n_regular .. n_regular + n_special - 1.
    added = sorted(tokenizer_json["added_tokens"], key=lambda t: t["id"])
    if [t["id"] for t in added] != list(range(n_regular, n_regular + len(added))):
        raise ValueError(f"added token ids are not consecutive from {n_regular}")
    specials = [t["content"].encode("utf-8") for t in added]
    if not all(specials):
        raise ValueError("a Special_Token has empty text")
    tokens = regular + specials
    n_tokens = len(tokens)

    try:
        byte_ids = [index[bytes([b])] for b in range(BYTE_VALUES)]
    except KeyError as e:
        raise ValueError(f"byte 0x{e.args[0][0]:02x} has no single-byte token") from None
    sorted_ids = sorted(range(n_regular), key=regular.__getitem__)

    merges = []
    seen = set()
    for rank, m in enumerate(model["merges"]):
        a, b = merge_parts(m)
        try:
            pair = (vocab[a], vocab[b])
            result = vocab[a + b]
        except KeyError:
            raise ValueError(
                f"merge {rank} {m!r}: a part or the concatenation is unknown"
            ) from None
        if pair in seen:
            raise ValueError(f"merge {rank} {m!r}: pair repeated")
        seen.add(pair)
        merges.append((pair[0], pair[1], rank, result))
    merges.sort()

    regex = split_pattern(tokenizer_json).encode("utf-8")
    ignore_merges = 1 if model.get("ignore_merges") is True else 0

    if set(class_sets) != set(CLASS_SECTIONS):
        raise ValueError(f"class sets must be exactly {', '.join(CLASS_SECTIONS)}")
    class_ranges = {}
    for name in CLASS_SECTIONS:
        cps = list(class_sets[name])
        bad = [c for c in cps if not (isinstance(c, int) and is_scalar(c))]
        if bad:
            raise ValueError(f"{name}: {bad[0]!r} is not a Unicode scalar value")
        class_ranges[name] = to_ranges(cps)

    # Section lengths, then offsets: every length is known before any content.
    lengths = {
        "id_table": ID_ENTRY_SIZE * n_tokens,
        "sorted_index": SORTED_ENTRY_SIZE * n_regular,
        "byte_table": BYTE_ENTRY_SIZE * BYTE_VALUES,
        "merge_table": MERGE_ENTRY_SIZE * len(merges),
        "special_table": SPECIAL_ENTRY_SIZE * len(specials),
        "regex": len(regex),
        "token_bytes": sum(len(t) for t in tokens),
    }
    for name in CLASS_SECTIONS:
        lengths[name] = CLASS_HEAD_SIZE + CLASS_RANGE_SIZE * len(class_ranges[name])
    offsets = {}
    pos = HEADER_SIZE
    for name in SECTIONS:
        pos = align(pos)
        offsets[name] = pos
        pos += lengths[name]
    file_size = pos

    tb = offsets["token_bytes"]
    token_offsets = (
        np.concatenate(([0], np.cumsum([len(t) for t in tokens], dtype=np.int64)[:-1])) + tb
    )
    token_lengths = [len(t) for t in tokens]
    content = {
        "id_table": _pack_records(
            ID_ENTRY_FIELDS,
            ID_ENTRY_SIZE,
            n_tokens,
            {"offset": token_offsets, "length": token_lengths},
        ),
        "sorted_index": _pack_records(
            SORTED_ENTRY_FIELDS, SORTED_ENTRY_SIZE, n_regular, {"id": sorted_ids}
        ),
        "byte_table": _pack_records(
            BYTE_ENTRY_FIELDS, BYTE_ENTRY_SIZE, BYTE_VALUES, {"id": byte_ids}
        ),
        "merge_table": _pack_records(
            MERGE_ENTRY_FIELDS,
            MERGE_ENTRY_SIZE,
            len(merges),
            dict(zip(("left", "right", "rank", "result"), zip(*merges, strict=True), strict=True))
            if merges
            else {},
        ),
        "special_table": _pack_records(
            SPECIAL_ENTRY_FIELDS,
            SPECIAL_ENTRY_SIZE,
            len(specials),
            {
                "id": [t["id"] for t in added],
                "offset": token_offsets[n_regular:],
                "length": token_lengths[n_regular:],
            },
        ),
        "regex": regex,
        "token_bytes": b"".join(tokens),
    }
    for name in CLASS_SECTIONS:
        r = class_ranges[name]
        head = pack_fields(CLASS_HEAD_FIELDS, {"range_count": len(r)}, CLASS_HEAD_SIZE)
        body = _pack_records(
            CLASS_RANGE_FIELDS,
            CLASS_RANGE_SIZE,
            len(r),
            {"start": [s for s, _ in r], "end": [e for _, e in r]},
        )
        content[name] = head + body

    header = {
        "magic": MAGIC,
        "format_version": FORMAT_VERSION,
        "section_count": len(SECTIONS),
        "header_size": HEADER_SIZE,
        "file_size": file_size,
        "max_token_bytes": max(token_lengths),
        "token_count": n_tokens,
        "regular_count": n_regular,
        "special_count": len(specials),
        "merge_count": len(merges),
        "ignore_merges": ignore_merges,
        "bos_id": C.BOS_ID,
        "eos_id": C.EOS_ID,
        "start_header_id": C.START_HEADER_ID,
        "end_header_id": C.END_HEADER_ID,
        "eot_id": C.EOT_ID,
    }
    for name in SECTIONS:
        header[f"{name}_offset"] = offsets[name]
        header[f"{name}_length"] = lengths[name]

    out = bytearray(file_size)
    out[:HEADER_SIZE] = pack_fields(HEADER_FIELDS, header, HEADER_SIZE)
    for name in SECTIONS:
        data = content[name]
        if len(data) != lengths[name]:  # a bug in this function, never bad input
            raise AssertionError(f"section {name}: {len(data)} bytes, expected {lengths[name]}")
        out[offsets[name] : offsets[name] + len(data)] = data
    return bytes(out)


# --- Tokenizer_Reader ------------------------------------------------------


class TokenizerFormatError(Exception):
    """A Tokenizer_File failed check `check` (a READER_CHECKS or COBOL_EXTRA_CHECKS name)."""

    def __init__(self, check: str, section: str | None, detail: str = "") -> None:
        if check not in READER_CHECKS and check not in COBOL_EXTRA_CHECKS:
            raise ValueError(f"unknown check {check!r}")
        if section is not None and section not in SECTIONS:
            raise ValueError(f"unknown section {section!r}")
        where = f" ({section})" if section else ""
        super().__init__(f"{check}{where}: {detail}" if detail else f"{check}{where}")
        self.check = check
        self.section = section
        self.detail = detail


class MergeEntry(NamedTuple):
    left: int
    right: int
    rank: int
    result: int


class SpecialEntry(NamedTuple):
    id: int
    offset: int
    length: int
    text: bytes


@dataclass(frozen=True)
class TokenizerData:
    """Everything in a checked Tokenizer_File. Built only by `parse`."""

    header: dict  # every HEADER_FIELDS value, by name
    sections: dict[str, tuple[int, int]]  # name -> (offset, length)
    id_entries: tuple[tuple[int, int], ...]  # per id: (offset, length) as stored
    tokens: tuple[bytes, ...]  # Token_Bytes of every id
    sorted_index: tuple[int, ...]
    byte_table: tuple[int, ...]
    merges: tuple[MergeEntry, ...]  # in file order, sorted by (left, right)
    specials: tuple[SpecialEntry, ...]
    regex: bytes
    classes: dict[str, tuple[tuple[int, int], ...]]  # CLASS_SECTIONS name -> ranges


def _records(data: bytes, fields, size: int, offset: int, count: int) -> np.ndarray:
    return np.frombuffer(data, dtype=record_dtype(fields, size), count=count, offset=offset)


def _check(data: bytes, actual_size: int) -> dict:
    """The seven READER_CHECKS, in order. Returns the header values."""
    if actual_size < len(MAGIC) or data[: len(MAGIC)] != MAGIC:
        raise TokenizerFormatError("magic", None, f"bytes 0 to 7 are {data[:8]!r}")
    if actual_size < 12:
        raise TokenizerFormatError("format_version", None, f"file is {actual_size} bytes")
    version = int.from_bytes(data[8:12], "little")
    if version != FORMAT_VERSION:
        raise TokenizerFormatError("format_version", None, f"{version}, expected {FORMAT_VERSION}")
    if actual_size < 24:
        raise TokenizerFormatError("header_size", None, f"file is {actual_size} bytes")
    header_size = int.from_bytes(data[16:24], "little")
    if header_size != HEADER_SIZE:
        raise TokenizerFormatError("header_size", None, f"{header_size}, expected {HEADER_SIZE}")
    if actual_size < HEADER_SIZE:
        raise TokenizerFormatError(
            "header_size", None, f"file is {actual_size} bytes, shorter than the header"
        )
    h = unpack_fields(HEADER_FIELDS, data[:HEADER_SIZE])
    if h["file_size"] != actual_size:
        raise TokenizerFormatError(
            "file_size", None, f"field {h['file_size']}, actual size {actual_size}"
        )

    for name in SECTIONS:
        off, length = h[f"{name}_offset"], h[f"{name}_length"]
        if off < HEADER_SIZE or off + length > h["file_size"]:
            raise TokenizerFormatError(
                "section_bounds",
                name,
                f"[{off}, {off + length}) is outside [{HEADER_SIZE}, {h['file_size']})",
            )

    spans = sorted(
        (h[f"{n}_offset"], k, n, h[f"{n}_length"])
        for k, n in enumerate(SECTIONS)
        if h[f"{n}_length"] > 0
    )
    end, prev = 0, None
    for off, _, name, length in spans:
        if off < end:
            raise TokenizerFormatError(
                "section_overlap", name, f"starts at {off}, {prev} ends at {end}"
            )
        if off + length > end:
            end, prev = off + length, name

    def count(section: str, want: int, what: str) -> None:
        got = h[f"{section}_length"]
        if got != want:
            raise TokenizerFormatError(
                "entry_counts", section, f"length {got}, expected {want} ({what})"
            )

    def header_count(section: str, field: str, want: int) -> None:
        if h[field] != want:
            raise TokenizerFormatError(
                "entry_counts", section, f"{field} {h[field]}, expected {want}"
            )

    header_count("id_table", "token_count", C.VOCAB_SIZE)
    count("id_table", ID_ENTRY_SIZE * C.VOCAB_SIZE, f"{C.VOCAB_SIZE} entries")
    header_count("sorted_index", "regular_count", C.REGULAR_TOKENS)
    count("sorted_index", SORTED_ENTRY_SIZE * C.REGULAR_TOKENS, f"{C.REGULAR_TOKENS} entries")
    count("byte_table", BYTE_ENTRY_SIZE * BYTE_VALUES, f"{BYTE_VALUES} entries")
    count("merge_table", MERGE_ENTRY_SIZE * h["merge_count"], f"{h['merge_count']} entries")
    header_count("special_table", "special_count", SPECIAL_TOKENS)
    count("special_table", SPECIAL_ENTRY_SIZE * SPECIAL_TOKENS, f"{SPECIAL_TOKENS} entries")
    for name in CLASS_SECTIONS:
        off, length = h[f"{name}_offset"], h[f"{name}_length"]
        if length < CLASS_HEAD_SIZE:
            raise TokenizerFormatError(
                "entry_counts", name, f"length {length}, shorter than the class table head"
            )
        n = unpack_fields(CLASS_HEAD_FIELDS, data[off : off + CLASS_HEAD_SIZE])["range_count"]
        count(name, CLASS_HEAD_SIZE + CLASS_RANGE_SIZE * n, f"{n} ranges")
    return h


def parse(data: bytes, actual_size: int | None = None) -> TokenizerData:
    """Check and decode a whole Tokenizer_File held in memory.

    `actual_size` is the size of the file on disk (from fstat); it defaults to
    `len(data)`. Raises TokenizerFormatError naming the first failing check and
    the affected section; nothing is returned in that case.
    """
    data = bytes(data)
    h = _check(data, len(data) if actual_size is None else actual_size)
    sections = {n: (h[f"{n}_offset"], h[f"{n}_length"]) for n in SECTIONS}

    ids = _records(data, ID_ENTRY_FIELDS, ID_ENTRY_SIZE, sections["id_table"][0], C.VOCAB_SIZE)
    id_entries = tuple(zip(ids["offset"].tolist(), ids["length"].tolist(), strict=True))
    tokens = tuple(data[o : o + n] for o, n in id_entries)
    sorted_index = tuple(
        _records(
            data,
            SORTED_ENTRY_FIELDS,
            SORTED_ENTRY_SIZE,
            sections["sorted_index"][0],
            C.REGULAR_TOKENS,
        )["id"].tolist()
    )
    byte_table = tuple(
        _records(data, BYTE_ENTRY_FIELDS, BYTE_ENTRY_SIZE, sections["byte_table"][0], BYTE_VALUES)[
            "id"
        ].tolist()
    )
    m = _records(
        data, MERGE_ENTRY_FIELDS, MERGE_ENTRY_SIZE, sections["merge_table"][0], h["merge_count"]
    )
    merges = tuple(
        MergeEntry(*row)
        for row in zip(
            m["left"].tolist(),
            m["right"].tolist(),
            m["rank"].tolist(),
            m["result"].tolist(),
            strict=True,
        )
    )
    s = _records(
        data,
        SPECIAL_ENTRY_FIELDS,
        SPECIAL_ENTRY_SIZE,
        sections["special_table"][0],
        SPECIAL_TOKENS,
    )
    specials = tuple(
        SpecialEntry(i, o, n, data[o : o + n])
        for i, o, n in zip(
            s["id"].tolist(), s["offset"].tolist(), s["length"].tolist(), strict=True
        )
    )
    off, length = sections["regex"]
    regex = data[off : off + length]
    classes = {}
    for name in CLASS_SECTIONS:
        off, _ = sections[name]
        n = unpack_fields(CLASS_HEAD_FIELDS, data[off : off + CLASS_HEAD_SIZE])["range_count"]
        r = _records(data, CLASS_RANGE_FIELDS, CLASS_RANGE_SIZE, off + CLASS_HEAD_SIZE, n)
        classes[name] = tuple(zip(r["start"].tolist(), r["end"].tolist(), strict=True))
    return TokenizerData(
        h, sections, id_entries, tokens, sorted_index, byte_table, merges, specials, regex, classes
    )


def open_tokenizer(path) -> TokenizerData:
    """Read the Tokenizer_File at `path` (read-only) and `parse` it.

    The file is read into memory and closed before any check runs, so it is
    never modified. OSError (for example a missing file) propagates unchanged.
    """
    with open(os.fspath(path), "rb") as f:
        size = os.fstat(f.fileno()).st_size
        data = f.read()
    return parse(data, size)


def verify_cobol_checks(data: TokenizerData) -> None:
    """Run the two COBOL_EXTRA_CHECKS on an already-parsed, already-valid file.

    `data` is a TokenizerData from `parse`/`open_tokenizer`, so the seven
    READER_CHECKS have already passed. These two checks are the extra ordering
    and class-table invariants the COBOL reader verifies before it uses a table;
    running them here lets the Broken_File_Generator and its tests target them
    by name. Raises TokenizerFormatError naming the failing check (one of
    COBOL_EXTRA_CHECKS) and the affected section on the first violation; returns
    None when both checks pass.

    - `sorted_index_order`: every adjacent Sorted_Index pair is strictly
      increasing by Token_Bytes under the unsigned, shorter-first byte-wise rule
      (exactly Python's `bytes` comparison).
    - `class_tables`: each of the eleven class/contraction sections is present,
      and within each the ranges satisfy `start` <= `end` and
      `start` > previous `end` + 1 (sorted, non-overlapping, non-touching).
    """
    tokens = data.tokens
    index = data.sorted_index
    for pos in range(1, len(index)):
        prev_id, cur_id = index[pos - 1], index[pos]
        if not tokens[prev_id] < tokens[cur_id]:
            raise TokenizerFormatError(
                "sorted_index_order",
                "sorted_index",
                f"entries {pos - 1} (id {prev_id}) and {pos} (id {cur_id}) "
                f"are not strictly increasing",
            )

    for name in CLASS_SECTIONS:
        if name not in data.classes:
            raise TokenizerFormatError("class_tables", name, "section missing")
        prev_end: int | None = None
        for i, (start, end) in enumerate(data.classes[name]):
            if start > end:
                raise TokenizerFormatError(
                    "class_tables", name, f"range {i}: start {start} greater than end {end}"
                )
            if prev_end is not None and start <= prev_end + 1:
                raise TokenizerFormatError(
                    "class_tables",
                    name,
                    f"range {i}: start {start} not greater than previous end {prev_end} + 1",
                )
            prev_end = end
