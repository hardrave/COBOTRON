"""Tests for the vocabulary of models/cobotron/tokenizer.bin (Requirements 10, 11, 13).

Sections, run in this order by `main`:

- Property 8 (vocab part): all 128,256 ids read back through the
  Tokenizer_Reader (`open_tokenizer`). Id table bounds and lengths, the
  Regular_Token bytes mapped through the GPT-2 byte-to-unicode table against
  the `tokenizer.json` strings, and the Special_Token entries against the
  `added_tokens` content. The expected values come from `tokenizer.json` and
  from the Hugging Face `tokenizers` library (`id_to_token`, and its ByteLevel
  pre-tokenizer as an independent check of the GPT-2 table in
  `tools.byte_level`), never from the converter.
- Property 9: the Sorted_Index is a permutation of the 128,000 Regular_Token
  ids with strictly increasing Token_Bytes, equal to Python `sorted()` over the
  `tokenizer.json` bytes, and a binary search for every Regular_Token returns
  its id. Byte table entry b, for all 256 byte values, is the one-byte token b,
  with the expected id from the `tokenizers` vocabulary.
- Property 14: the Tokenizer_Converter rejects malformed input without
  writing. Each case of the design's mutation catalogue is one mutated copy
  of `tokenizer.json` in a temp dir, with positions drawn from
  `random.Random(20241102)`, run as `python -m tools.convert_tokenizer
  --source <copy> --out <tmp>/out/tokenizer.bin`. The run must exit 1, print
  only `TOKENIZER: error:` lines, include the line naming the affected id,
  byte value, setting or merge position, and leave the `out/` listing and a
  pre-placed `tokenizer.bin` (present in every other case) unchanged.

Each failing check prints its name, the number of offending ids and the first
offending id with the expected and actual values (Requirement 10 criterion 9).
The Tokenizer_File and `tokenizer.json` are only read; the mutated copies live
in a temp dir.
"""

from __future__ import annotations

import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from harness import Run, driver_name
from tokenizers import Tokenizer
from tokenizers.pre_tokenizers import ByteLevel

from tools import byte_level
from tools import constants as C
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT
from tools.convert_tokenizer import ConvertError, validate
from tools.tokenizer_format import EXPECTED_PATTERN, TokenizerData, open_tokenizer

TOKENIZER_BIN = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"
TOKENIZER_JSON = REPO_ROOT / CHECKPOINT_DIR / "tokenizer.json"

# Written from the requirements: 10.3 and 11.5.
VOCAB_SIZE = 128256
REGULAR = 128000
SPECIAL = 256
BYTE_VALUES = 256  # 10.6
NAMED_SPECIALS = {
    128000: "<|begin_of_text|>",
    128001: "<|end_of_text|>",
    128006: "<|start_header_id|>",
    128007: "<|end_header_id|>",
    128009: "<|eot_id|>",
}


def _stat(path) -> tuple[int, int, int]:
    st = os.stat(path)
    return st.st_ino, st.st_size, st.st_mtime_ns


def _report(
    run: Run, check: str, bad: list[tuple[int, str]], total: int, what: str, first: str = "id"
) -> None:
    """One check over many ids (or byte values): the count of offenders and the first one."""
    if bad:
        first_item, detail = bad[0]
        run.check(
            False,
            f"{check}: {len(bad)} of {total} {what} fail; first {first} {first_item}: {detail}",
        )
    else:
        print(f"ok {check} ({total} {what})", flush=True)


def _gpt2_table_matches_tokenizers(run: Run) -> None:
    """`tools.byte_level` against the `tokenizers` ByteLevel pre-tokenizer.

    The pre-tokenizer maps the UTF-8 bytes of its input through the same GPT-2
    table, so one character per possible UTF-8 lead byte (plus the
    continuation bytes inside them) covers every byte that valid UTF-8 can
    contain. The remaining bytes (C0, C1, F5 to FF) are covered by the
    alphabet being the same set of 256 characters.
    """
    pre = ByteLevel(add_prefix_space=False, use_regex=False)
    chars = [chr(c) for c in range(0x800)]  # 00-7F, C2-DF leads, 80-BF continuations
    # E0-EF leads; for ED, U+D123 stays below the surrogates.
    chars += [chr(max(0x1000 * k, 0x800) + 0x123) for k in range(16)]
    chars += [chr(0x10000 + 0x40000 * k + 0x1234) for k in range(4)]  # F0-F3
    chars += [chr(0x100000 + 0x1234)]  # F4
    bad = []
    for ch in chars:
        got = "".join(piece for piece, _ in pre.pre_tokenize_str(ch))
        want = byte_level.encode(ch.encode("utf-8"))
        if got != want:
            bad.append((ord(ch), f"U+{ord(ch):04X} tokenizers {got!r} byte_level {want!r}"))
    covered = {b for ch in chars for b in ch.encode("utf-8")}
    _report(run, "gpt2 table equals tokenizers ByteLevel", bad, len(chars), "characters")
    run.check(
        covered == set(range(256)) - {0xC0, 0xC1, *range(0xF5, 0x100)},
        f"gpt2 table probe covers {len(covered)} byte values, expected 243",
    )
    run.check(
        set(ByteLevel.alphabet()) == set(byte_level.BYTE_TO_UNICODE)
        and len(set(byte_level.BYTE_TO_UNICODE)) == 256,
        "gpt2 table: byte_level alphabet differs from tokenizers ByteLevel.alphabet()",
    )


# Feature: m1-toolchain-conversion, Property 8: Tokenizer vocabulary round trip
def property_8_vocabulary_round_trip(run: Run, data: TokenizerData, tok: dict) -> None:
    """**Validates: Requirements 10.3, 10.4, 11.5, 13.1** (vocab part)."""
    _gpt2_table_matches_tokenizers(run)

    vocab_by_id = {i: s for s, i in tok["model"]["vocab"].items()}
    added_by_id = {t["id"]: t["content"] for t in tok["added_tokens"]}
    hf = Tokenizer.from_file(str(TOKENIZER_JSON))
    run.check(
        sorted(vocab_by_id) == list(range(REGULAR)),
        "tokenizer.json model.vocab ids are not exactly 0 to 127999",
    )
    run.check(
        sorted(added_by_id) == list(range(REGULAR, VOCAB_SIZE)),
        "tokenizer.json added_tokens ids are not exactly 128000 to 128255",
    )
    bad = [
        (i, f"id_to_token {hf.id_to_token(i)!r}, tokenizer.json {want!r}")
        for i, want in sorted({**vocab_by_id, **added_by_id}.items())
        if hf.id_to_token(i) != want
    ]
    _report(run, "tokenizers id_to_token equals tokenizer.json", bad, VOCAB_SIZE, "ids")

    # Criterion 10.3: id table count, lengths and bounds inside token_bytes.
    tb_off, tb_len = data.sections["token_bytes"]
    run.check(
        len(data.id_entries) == VOCAB_SIZE and len(data.tokens) == VOCAB_SIZE,
        f"id table has {len(data.id_entries)} entries and {len(data.tokens)} tokens, "
        f"expected {VOCAB_SIZE}",
    )
    bad = [
        (i, f"offset {o} length {n}, token_bytes is [{tb_off}, {tb_off + tb_len})")
        for i, (o, n) in enumerate(data.id_entries)
        if n < 1 or o < tb_off or o + n > tb_off + tb_len
    ]
    _report(run, "id table entry non-empty and inside token_bytes", bad, VOCAB_SIZE, "ids")
    bad = [
        (i, f"length {n}, read {len(data.tokens[i])} bytes")
        for i, (_, n) in enumerate(data.id_entries)
        if len(data.tokens[i]) != n
    ]
    _report(run, "Token_Bytes length equals id table length", bad, VOCAB_SIZE, "ids")

    # Criterion 10.4: Regular_Token bytes through the GPT-2 table equal tokenizer.json.
    bad = []
    for i in range(REGULAR):
        got = byte_level.encode(data.tokens[i])
        if got != vocab_by_id.get(i):
            bad.append(
                (
                    i,
                    f"file bytes {data.tokens[i].hex()} -> {got!r}, "
                    f"tokenizer.json {vocab_by_id.get(i)!r}",
                )
            )
    _report(run, "Regular_Token bytes round trip to tokenizer.json", bad, REGULAR, "ids")

    # Criteria 10.3 and 11.5: special entries, in id order, equal added_tokens content.
    run.check(
        len(data.specials) == SPECIAL,
        f"special table has {len(data.specials)} entries, expected {SPECIAL}",
    )
    bad = []
    for k, entry in enumerate(data.specials):
        i = REGULAR + k
        want = added_by_id.get(i, "").encode("utf-8")
        if entry.id != i:
            bad.append((i, f"special entry {k} has id {entry.id}"))
        elif (entry.offset, entry.length) != data.id_entries[i]:
            bad.append(
                (
                    i,
                    f"special entry (offset {entry.offset}, length {entry.length}), "
                    f"id table {data.id_entries[i]}",
                )
            )
        elif entry.text != want or data.tokens[i] != want:
            bad.append(
                (
                    i,
                    f"special text {entry.text!r}, id table bytes {data.tokens[i]!r}, "
                    f"added_tokens {want!r}",
                )
            )
    _report(run, "special entries equal added_tokens content", bad, SPECIAL, "ids")
    for i, text in NAMED_SPECIALS.items():
        run.check(
            data.tokens[i] == text.encode("utf-8") and C.SPECIAL_TEXTS.get(i) == text,
            f"named special {i}: file {data.tokens[i]!r}, expected {text!r}",
        )


def _search(data: TokenizerData, key: bytes) -> int | None:
    """Binary search of the Sorted_Index for `key`, comparing against the Token_Bytes
    read through the id table, the way the COBOL tokenizer will (design, "How M4 will
    use these sections"). Returns the id, or None when no entry has those bytes."""
    index, tokens = data.sorted_index, data.tokens
    lo, hi = 0, len(index)
    while lo < hi:
        mid = (lo + hi) // 2
        got = tokens[index[mid]]
        if got == key:
            return index[mid]
        if got < key:
            lo = mid + 1
        else:
            hi = mid
    return None


# Feature: m1-toolchain-conversion, Property 9: Sorted_Index and byte table lookups
def property_9_sorted_index_and_byte_table(run: Run, data: TokenizerData, tok: dict) -> None:
    """**Validates: Requirements 10.5, 10.6**"""
    # Expected Token_Bytes from tokenizer.json through the GPT-2 table, which the
    # Property 8 section has already checked against the `tokenizers` ByteLevel.
    want = {i: byte_level.decode(s) for s, i in tok["model"]["vocab"].items()}
    run.check(
        sorted(want) == list(range(REGULAR)),
        "tokenizer.json model.vocab ids are not exactly 0 to 127999",
    )

    # Criterion 10.5: exactly 128,000 entries, each Regular_Token id once.
    index = data.sorted_index
    run.check(
        len(index) == REGULAR,
        f"sorted index has {len(index)} entries, expected {REGULAR}",
    )
    seen: set[int] = set()
    bad = []
    for pos, i in enumerate(index):
        if not 0 <= i < REGULAR:
            bad.append((i, f"at position {pos}: not a Regular_Token id"))
        elif i in seen:
            bad.append((i, f"at position {pos}: listed twice"))
        seen.add(i)
    missing = sorted(set(range(REGULAR)) - seen)
    bad += [(i, "missing from the sorted index") for i in missing]
    _report(run, "sorted index is a permutation of the Regular_Token ids", bad, REGULAR, "ids")

    # Criterion 10.5: strictly increasing under unsigned byte-wise comparison
    # (Python bytes order: unsigned, a proper prefix first), on the file's bytes.
    bad = [
        (
            index[p + 1],
            f"at position {p + 1}: bytes {data.tokens[index[p + 1]].hex()} not above "
            f"id {index[p]} bytes {data.tokens[index[p]].hex()}",
        )
        for p in range(len(index) - 1)
        if not data.tokens[index[p]] < data.tokens[index[p + 1]]
    ]
    _report(run, "sorted index Token_Bytes strictly increasing", bad, len(index) - 1, "pairs")

    # The same order, computed independently with sorted() on the tokenizer.json bytes.
    expected = sorted(range(REGULAR), key=want.__getitem__)
    bad = [
        (got, f"at position {p}: file id {got}, sorted() gives id {exp}")
        for p, (got, exp) in enumerate(zip(index, expected, strict=False))
        if got != exp
    ]
    _report(run, "sorted index equals sorted() of tokenizer.json bytes", bad, REGULAR, "ids")

    # Criterion 10.5: a binary search for every Regular_Token's bytes returns its id.
    bad = []
    for i in range(REGULAR):
        found = _search(data, want[i])
        if found != i:
            bad.append((i, f"search for {want[i].hex()} returned {found}"))
    _report(run, "binary search of sorted index returns the id", bad, REGULAR, "ids")

    # Criterion 10.6: 256 entries; entry b is the id of the one-byte token b. The
    # expected id comes from the `tokenizers` vocabulary, looked up by the GPT-2
    # character of b.
    hf = Tokenizer.from_file(str(TOKENIZER_JSON))
    table = data.byte_table
    run.check(
        len(table) == BYTE_VALUES,
        f"byte table has {len(table)} entries, expected {BYTE_VALUES}",
    )
    bad = []
    for b, got in enumerate(table):
        exp = hf.token_to_id(byte_level.encode(bytes([b])))
        actual = data.tokens[got] if 0 <= got < len(data.tokens) else None
        if got != exp or not 0 <= got < REGULAR or actual != bytes([b]):
            bad.append((b, f"entry id {got} with bytes {actual!r}, tokenizers id {exp}"))
    _report(
        run, "byte table entry b is the one-byte token b", bad, BYTE_VALUES, "byte values", "byte"
    )


# --- Property 14: malformed input is rejected and nothing is written --------

SEED = 20241102  # design, "Testing Strategy"
WORKERS = 4  # concurrent converter runs; each holds one parsed tokenizer.json
ERROR = "TOKENIZER: error: "
DUMMY = b"pre-placed tokenizer.bin; a rejected run must leave it byte-identical\n"
# Characters outside the GPT-2 table: space and soft hyphen are mapped to
# U+0120 and U+0143, U+0144 is one past the table's last character, and a CJK
# character stands for everything far outside it.
NOT_GPT2 = (" ", "\u00ad", "\u0144", "\u4e2d")
# Requirement 11 criterion 7, one changed value per setting:
# (setting as printed, path, expected value, changed value).
CONFIG_CHANGES: tuple[tuple[str, tuple, object, object], ...] = (
    ("normalizer", ("normalizer",), None, {"type": "NFC"}),
    ("pre_tokenizer.type", ("pre_tokenizer", "type"), "Sequence", "Whitespace"),
    (
        "pre_tokenizer.pretokenizers[0].type",
        ("pre_tokenizer", "pretokenizers", 0, "type"),
        "Split",
        "Punctuation",
    ),
    (
        "pre_tokenizer.pretokenizers[0].pattern.Regex",
        ("pre_tokenizer", "pretokenizers", 0, "pattern", "Regex"),
        EXPECTED_PATTERN,
        None,  # EXPECTED_PATTERN with one character removed at a seeded position
    ),
    (
        "pre_tokenizer.pretokenizers[0].behavior",
        ("pre_tokenizer", "pretokenizers", 0, "behavior"),
        "Isolated",
        "Removed",
    ),
    (
        "pre_tokenizer.pretokenizers[0].invert",
        ("pre_tokenizer", "pretokenizers", 0, "invert"),
        False,
        True,
    ),
    (
        "pre_tokenizer.pretokenizers[1].type",
        ("pre_tokenizer", "pretokenizers", 1, "type"),
        "ByteLevel",
        "Metaspace",
    ),
    (
        "pre_tokenizer.pretokenizers[1].add_prefix_space",
        ("pre_tokenizer", "pretokenizers", 1, "add_prefix_space"),
        False,
        True,
    ),
    (
        "pre_tokenizer.pretokenizers[1].use_regex",
        ("pre_tokenizer", "pretokenizers", 1, "use_regex"),
        False,
        True,
    ),
    ("decoder.type", ("decoder", "type"), "ByteLevel", "Metaspace"),
    ("model.type", ("model", "type"), "BPE", "WordPiece"),
    ("model.ignore_merges", ("model", "ignore_merges"), True, False),
    ("model.byte_fallback", ("model", "byte_fallback"), False, True),
    ("model.dropout", ("model", "dropout"), None, 0.1),
    ("model.unk_token", ("model", "unk_token"), None, "<unk>"),
    (
        "model.continuing_subword_prefix",
        ("model", "continuing_subword_prefix"),
        None,
        "##",
    ),
    ("model.end_of_word_suffix", ("model", "end_of_word_suffix"), None, "</w>"),
)
# Requirement 11 criterion 9: each added-token flag set to the wrong value.
ADDED_FLAG_CHANGES = (
    ("special", False),
    ("lstrip", True),
    ("rstrip", True),
    ("single_word", True),
    ("normalized", True),
)


def _j(value) -> str:
    return json.dumps(value, ensure_ascii=False)


@dataclass
class Mutation:
    name: str
    expect: list[str]  # error lines (without the prefix) that must all be printed
    tok: dict | None = None  # the mutated copy, or
    text: str | None = None  # raw JSON text, for a key written twice


def _copy(tok: dict, path: tuple) -> tuple[dict, dict | list]:
    """A copy of `tok` that shares everything except the containers along `path`.

    Returns the copy and its innermost copied container, which the caller
    changes. The original is never modified.
    """
    root = dict(tok)
    node: dict | list = root
    for key in path:
        child = node[key]
        child = dict(child) if isinstance(child, dict) else list(child)
        node[key] = child
        node = child
    return root, node


class _Renderer:
    """JSON text of mutated copies, reusing the text of every top-level and
    `model` value that a copy shares with the original, so each case
    serialises only what it changed."""

    def __init__(self, tok: dict) -> None:
        self._cache: dict[int, tuple[object, str]] = {}
        for parent in (tok, tok["model"]):
            for value in parent.values():
                self._cache[id(value)] = (value, _j(value))

    def render(self, obj, depth: int = 0) -> str:
        hit = self._cache.get(id(obj))
        if hit is not None and hit[0] is obj:
            return hit[1]
        if isinstance(obj, dict) and depth < 2:
            items = (f"{_j(k)}: {self.render(v, depth + 1)}" for k, v in obj.items())
            return "{" + ", ".join(items) + "}"
        return _j(obj)


def _mutations(tok: dict, renderer: _Renderer) -> list[Mutation]:
    """The design's catalogue, positions drawn from random.Random(SEED)."""
    rng = random.Random(SEED)
    vocab = tok["model"]["vocab"]
    merges = tok["model"]["merges"]
    by_id = {i: s for s, i in vocab.items()}
    one_byte = {byte_level.decode(s)[0]: i for s, i in vocab.items() if len(s) == 1}
    multi = [i for i in range(REGULAR) if len(by_id[i]) > 1]
    out: list[Mutation] = []

    # Requirement 10 criterion 7. Two tokens with equal bytes can only be
    # written as the same key twice (the GPT-2 table is one-to-one), so this
    # case is raw JSON text: token j's key is replaced by token i's.
    i, j = sorted(rng.sample(multi, 2))
    m, v = _copy(tok, ("model", "vocab"))
    placeholder = "\u4e2d placeholder \u4e2d"
    del v[by_id[j]]
    v[placeholder] = j
    text = renderer.render(m)
    assert text.count(_j(placeholder)) == 1
    out.append(
        Mutation(
            f"duplicated bytes: id {j} written as id {i}'s string",
            [f"vocab id {j}: bytes {byte_level.decode(by_id[i]).hex()} equal those of id {i}"],
            text=text.replace(_j(placeholder), _j(by_id[i])),
        )
    )
    b = rng.randrange(BYTE_VALUES)
    m, v = _copy(tok, ("model", "vocab"))
    del v[by_id[one_byte[b]]]
    out.append(
        Mutation(
            f"single-byte token for 0x{b:02x} (id {one_byte[b]}) removed",
            [f"byte 0x{b:02x}: no single-byte Regular_Token", f"vocab id {one_byte[b]}: missing"],
            m,
        )
    )
    i = rng.choice(multi)
    m, v = _copy(tok, ("model", "vocab"))
    del v[by_id[i]]
    out.append(Mutation(f"gap: id {i} removed", [f"vocab id {i}: missing"], m))
    i, j = rng.sample(multi, 2)
    m, v = _copy(tok, ("model", "vocab"))
    v[by_id[j]] = i
    out.append(
        Mutation(
            f"duplicate id: id {j} renumbered {i}",
            [f"vocab id {i}: used more than once", f"vocab id {j}: missing"],
            m,
        )
    )
    i = rng.choice(multi)
    s = by_id[i]
    p = rng.randrange(len(s) + 1)
    c = rng.choice(NOT_GPT2)
    m, v = _copy(tok, ("model", "vocab"))
    del v[s]
    v[s[:p] + c + s[p:]] = i
    out.append(
        Mutation(
            f"id {i}: U+{ord(c):04X} inserted at position {p}",
            [
                f"vocab id {i}: character U+{ord(c):04X} at position {p} "
                "is not in the GPT-2 byte table"
            ],
            m,
        )
    )
    i = rng.choice(multi)
    m, v = _copy(tok, ("model", "vocab"))
    del v[by_id[i]]
    v[""] = i
    out.append(Mutation(f"empty token: id {i}", [f"vocab id {i}: empty token"], m))
    k = rng.randrange(SPECIAL)
    bad_id = rng.randrange(VOCAB_SIZE, 2**31)
    m, t = _copy(tok, ("added_tokens", k))
    t["id"] = bad_id
    out.append(
        Mutation(
            f"added token {REGULAR + k}: id {bad_id}",
            [
                f"added token id {bad_id}: outside 128000 to 128255",
                f"added token id {REGULAR + k}: missing",
            ],
            m,
        )
    )

    # Requirement 11 criterion 7: every setting changed in turn.
    for name, path, want, new in CONFIG_CHANGES:
        if new is None:
            p = rng.randrange(len(want))
            new = want[:p] + want[p + 1 :]
        m, node = _copy(tok, path[:-1])
        node[path[-1]] = new
        out.append(Mutation(f"setting {name}", [f"{name} expected {_j(want)} actual {_j(new)}"], m))
    m, steps = _copy(tok, ("pre_tokenizer", "pretokenizers"))
    steps.append(steps[-1])
    out.append(
        Mutation(
            "setting pre_tokenizer.pretokenizers count",
            ["pre_tokenizer.pretokenizers count expected 2 actual 3"],
            m,
        )
    )

    # Requirement 11 criterion 8.
    p = rng.randrange(len(merges))
    new = " ".join([*merges[p], by_id[rng.choice(multi)]])
    m, ms = _copy(tok, ("model", "merges"))
    ms[p] = new
    out.append(
        Mutation(
            f"merge {p}: three parts",
            [f"merge {p} {_j(new)}: does not have exactly two parts"],
            m,
        )
    )
    p = rng.randrange(len(merges))
    side = rng.randrange(2)
    while True:
        unknown = by_id[rng.choice(multi)] + by_id[rng.choice(multi)]
        if unknown not in vocab:
            break
    new = list(merges[p])
    new[side] = unknown
    m, ms = _copy(tok, ("model", "merges"))
    ms[p] = new
    side_name = ("left", "right")[side]
    out.append(
        Mutation(
            f"merge {p}: unknown {side_name} part",
            [f"merge {p} {_j(new)}: {side_name} part is not a Regular_Token"],
            m,
        )
    )
    p = rng.randrange(len(merges))
    while True:
        new = [by_id[rng.randrange(REGULAR)], by_id[rng.randrange(REGULAR)]]
        if new[0] + new[1] not in vocab:
            break
    m, ms = _copy(tok, ("model", "merges"))
    ms[p] = new
    out.append(
        Mutation(
            f"merge {p}: unknown concatenation",
            [f"merge {p} {_j(new)}: concatenation is not a Regular_Token"],
            m,
        )
    )
    p, q = sorted(rng.sample(range(len(merges)), 2))
    m, ms = _copy(tok, ("model", "merges"))
    ms[q] = merges[p]
    out.append(
        Mutation(
            f"merge {q}: repeats merge {p}",
            [f"merge {q} {_j(merges[p])}: pair repeats merge {p}"],
            m,
        )
    )

    # Requirement 11 criterion 9.
    for flag, bad in ADDED_FLAG_CHANGES:
        k = rng.randrange(SPECIAL)
        m, t = _copy(tok, ("added_tokens", k))
        t[flag] = bad
        out.append(
            Mutation(
                f"added token {REGULAR + k}: {flag} {_j(bad)}",
                [f"added token {REGULAR + k}: {flag} expected {_j(not bad)} actual {_j(bad)}"],
                m,
            )
        )
    k = rng.choice([k for k in range(SPECIAL) if REGULAR + k not in NAMED_SPECIALS])
    i = rng.randrange(REGULAR)
    m, t = _copy(tok, ("added_tokens", k))
    t["content"] = by_id[i]
    out.append(
        Mutation(
            f"added token {REGULAR + k}: text of Regular_Token {i}",
            [f"added token {REGULAR + k}: content {_j(by_id[i])} equals Regular_Token {i}"],
            m,
        )
    )
    return out


def _listing(directory: Path) -> dict[str, tuple[int, int, bytes]]:
    return {
        p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes())
        for p in sorted(directory.iterdir())
    }


def _run_case(root: Path, renderer: _Renderer, index: int, mut: Mutation) -> list[str]:
    """Run the converter on one mutated copy; the problems, empty when it behaves."""
    case = root / f"case-{index:02d}"
    try:
        return _judge_case(case, renderer, index, mut)
    finally:
        shutil.rmtree(case, ignore_errors=True)


def _judge_case(case: Path, renderer: _Renderer, index: int, mut: Mutation) -> list[str]:
    source = case / "src" / "tokenizer.json"
    out_dir = case / "out"
    source.parent.mkdir(parents=True)
    out_dir.mkdir()
    source.write_text(
        mut.text if mut.text is not None else renderer.render(mut.tok), encoding="utf-8"
    )
    if index % 2 == 0:
        (out_dir / "tokenizer.bin").write_bytes(DUMMY)
    before = _listing(out_dir)
    env = dict(
        os.environ,
        PYTHONPATH=str(REPO_ROOT),
        PYTHONPYCACHEPREFIX=str(REPO_ROOT / "build" / "pycache"),
    )
    command = [
        sys.executable, "-m", "tools.convert_tokenizer",
        "--source", str(source), "--out", str(out_dir / "tokenizer.bin"),
    ]  # fmt: skip
    proc = subprocess.run(
        command, cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=600, check=False
    )
    problems = []
    if proc.returncode != 1:
        problems.append(f"exit status {proc.returncode}, expected 1")
    if proc.stderr:
        problems.append(f"stderr not empty: {proc.stderr.strip()[:300]!r}")
    lines = proc.stdout.splitlines()
    stray = [line for line in lines if not line.startswith(ERROR)]
    if stray:
        problems.append(f"{len(stray)} lines without {ERROR!r}, first {stray[0][:200]!r}")
    missing = [want for want in mut.expect if ERROR + want not in lines]
    if missing:
        problems.append(
            f"affected item not printed: {missing[0]!r}; got {len(lines)} lines, "
            f"first {lines[:3]!r}"
        )
    after = _listing(out_dir)
    if after != before:
        problems.append(
            f"out/ changed: before {sorted(before)} after {sorted(after)}"
            + (" (pre-placed tokenizer.bin modified)" if "tokenizer.bin" in before else "")
        )
    return problems


# Feature: m1-toolchain-conversion, Property 14: Tokenizer_Converter rejects malformed input without writing  # noqa: E501
def property_14_malformed_input_rejected(run: Run, tok: dict) -> None:
    """**Validates: Requirements 10.7, 10.9, 11.7, 11.8, 11.9, 11.10**"""
    title = "Property 14: Tokenizer_Converter rejects malformed input without writing"
    start = time.monotonic()
    renderer = _Renderer(tok)
    # Baseline: the unmutated input, as rendered here, is accepted, so every
    # rejection below comes from its mutation.
    run.check(
        json.loads(renderer.render(tok)) == tok,
        f"{title}: rendered tokenizer.json differs from the original",
    )
    try:
        validate(tok)
    except ConvertError as exc:
        run.check(False, f"{title}: the real tokenizer.json is rejected: {exc.lines[:3]}")
    run.check(
        all(t["id"] == REGULAR + k for k, t in enumerate(tok["added_tokens"])),
        f"{title}: added_tokens are not in id order 128000 to 128255",
    )
    mutations = _mutations(tok, renderer)
    with tempfile.TemporaryDirectory(prefix="cobotron-tokenizer-vocab-") as tmp:
        root = Path(tmp)
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            results = list(pool.map(lambda c: _run_case(root, renderer, *c), enumerate(mutations)))
        leftovers = sorted(p.name for p in root.iterdir())
    run.check(not leftovers, f"{title}: case dirs left behind: {leftovers}")
    failed = 0
    for mut, problems in zip(mutations, results, strict=True):
        if problems:
            failed += 1
            run.check(False, f"{title}: {mut.name}: " + "; ".join(problems))
        else:
            print(f"ok P14 {mut.name}: {ERROR}{mut.expect[0]}", flush=True)
    if failed == 0:
        print(
            f"ok {title} ({len(mutations)} converter runs, {time.monotonic() - start:.1f} s)",
            flush=True,
        )


def main() -> None:
    run = Run()
    before = _stat(TOKENIZER_BIN)
    source_before = _stat(TOKENIZER_JSON)
    data = open_tokenizer(TOKENIZER_BIN)
    with open(TOKENIZER_JSON, encoding="utf-8") as f:
        tok = json.load(f)
    property_8_vocabulary_round_trip(run, data, tok)
    property_9_sorted_index_and_byte_table(run, data, tok)
    property_14_malformed_input_rejected(run, tok)
    run.check(_stat(TOKENIZER_BIN) == before, "tokenizer.bin changed while the test read it")
    run.check(_stat(TOKENIZER_JSON) == source_before, "tokenizer.json changed during the test")
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
