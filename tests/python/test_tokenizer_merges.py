"""Tests for the Merge_Table of models/cobotron/tokenizer.bin (Requirement 11).

Sections, run in this order by `main`:

- Property 10: Merge_Table invariants, checked exhaustively on the real
  Tokenizer_File through the Tokenizer_Reader against the merge list of the
  Checkpoint `tokenizer.json`: the rank, sort-order and concatenation
  invariants over every entry, and the entry count against the header and the
  merge list. Then, on small synthetic byte-level vocabularies, `build` gives
  the same Merge_Table for any mix of `"a b"` and `[a, b]` merge notation as
  for the all-string notation, and that table is the one the merge list
  defines.
- Property 11: each of the three checks catches its own defect (Requirement 11
  criterion 14). In-memory copies of the real Merge_Table get one defect each,
  at the first, a middle and the last position: two entries' ranks swapped,
  two adjacent entries swapped, one result id replaced by another
  Regular_Token id. Only the matching check may report it, at the defective
  entry. Hypothesis then draws the same defects at any position of synthetic
  Merge_Tables. The Tokenizer_File's SHA-256 is the same before and after.

A broken invariant is reported by name with the first entry that breaks it:
its Merge_Table position, its rank, and its left, right and result ids, each
with its Token_Bytes in lowercase hex (Requirement 11 criterion 13). The
Tokenizer_File and the Checkpoint are only read.
"""

from __future__ import annotations

import hashlib
import json
from typing import NamedTuple

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import byte_level
from tools import constants as C
from tools import tokenizer_format as tf
from tools.binfmt import unpack_fields
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT
from tools.tokenizer_format import MergeEntry

TOKENIZER = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"
TOKENIZER_JSON = REPO_ROOT / CHECKPOINT_DIR / "tokenizer.json"

# The three invariants of Requirement 11 criterion 12, by the names printed on failure.
RANK, SORT_ORDER, CONCATENATION = "rank", "sort-order", "concatenation"


class Violation(NamedTuple):
    invariant: str
    position: int  # Merge_Table position of the first entry that breaks it
    reason: str


# --- the three checks, on any sequence of MergeEntry ---------------------------


def check_rank(entries, expected_rank: dict[tuple[int, int], int]) -> Violation | None:
    """Ranks are exactly 0 to n - 1, each used once, and each entry's rank is the
    zero-based position of its (left, right) pair in the merge list."""
    n = len(entries)
    seen = bytearray(n)
    for pos, e in enumerate(entries):
        if not 0 <= e.rank < n:
            return Violation(RANK, pos, f"rank outside 0 to {n - 1}")
        if seen[e.rank]:
            return Violation(RANK, pos, f"rank {e.rank} used twice")
        seen[e.rank] = 1
        want = expected_rank.get((e.left, e.right))
        if want is None:
            return Violation(RANK, pos, "pair is not in the tokenizer.json merge list")
        if e.rank != want:
            return Violation(RANK, pos, f"pair is merge {want} in tokenizer.json")
    return None


def check_sort_order(entries) -> Violation | None:
    """Entries are strictly increasing by (left, right) as unsigned integers."""
    for pos in range(1, len(entries)):
        a, b = entries[pos - 1], entries[pos]
        if (a.left, a.right) >= (b.left, b.right):
            return Violation(
                SORT_ORDER, pos, f"(left, right) not above entry {pos - 1} ({a.left}, {a.right})"
            )
    return None


def check_concatenation(entries, tokens) -> Violation | None:
    """bytes(left) + bytes(right) == bytes(result); all three are Regular_Token ids."""
    for pos, e in enumerate(entries):
        for what, i in (("left", e.left), ("right", e.right), ("result", e.result)):
            if not 0 <= i < C.REGULAR_TOKENS:
                return Violation(CONCATENATION, pos, f"{what} id {i} is not a Regular_Token")
        if tokens[e.left] + tokens[e.right] != tokens[e.result]:
            return Violation(CONCATENATION, pos, "bytes(left) + bytes(right) != bytes(result)")
    return None


def describe(v: Violation, entries, tokens) -> str:
    """Criterion 13: invariant, position, rank, and each id with its Token_Bytes in hex."""
    e = entries[v.position]

    def show(i: int) -> str:
        hexed = tokens[i].hex() if 0 <= i < len(tokens) else "no token"
        return f"{i} ({hexed})"

    return (
        f"{v.invariant} invariant: entry {v.position} rank {e.rank} left {show(e.left)}"
        f" right {show(e.right)} result {show(e.result)}: {v.reason}"
    )


# --- reference data ------------------------------------------------------------


def reference_ranks(tok: dict) -> tuple[int, dict[tuple[int, int], int]]:
    """Length of the tokenizer.json merge list and (left id, right id) -> position."""
    vocab = tok["model"]["vocab"]
    merges = tok["model"]["merges"]
    ranks: dict[tuple[int, int], int] = {}
    for pos, m in enumerate(merges):
        a, b = tf.merge_parts(m)
        ranks.setdefault((vocab[a], vocab[b]), pos)
    return len(merges), ranks


# --- Property 10 ---------------------------------------------------------------


def real_file_invariants(run: Run, title: str) -> None:
    if not run.check(TOKENIZER.is_file(), f"{title}: Tokenizer_File {TOKENIZER} is missing"):
        return
    data = tf.open_tokenizer(TOKENIZER)
    tok = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))
    n_json, expected_rank = reference_ranks(tok)
    entries, tokens = data.merges, data.tokens
    n, header_n = len(entries), data.header["merge_count"]

    run.check(
        n == header_n == n_json,
        f"{title}: entry count {n}, header merge_count {header_n},"
        f" tokenizer.json merges {n_json} must be equal",
    )
    run.check(
        len(expected_rank) == n_json,
        f"{title}: tokenizer.json has {n_json - len(expected_rank)} repeated pairs",
    )
    for v in (
        check_rank(entries, expected_rank),
        check_sort_order(entries),
        check_concatenation(entries, tokens),
    ):
        if v is not None:
            run.check(False, f"{title}: {describe(v, entries, tokens)}")
    print(f"checked {n} Merge_Table entries", flush=True)


# Small fixed class sets: build needs all eleven, their content does not matter here.
SYNTHETIC_CLASSES = {
    "class_letter": list(range(0x41, 0x5B)) + list(range(0x61, 0x7B)),
    "class_number": list(range(0x30, 0x3A)),
    "class_whitespace": [0x09, 0x0A, 0x0D, 0x20],
    **{f"contraction_{c}": [ord(c.upper()), ord(c)] for c in "delmrstv"},
}


@st.composite
def synthetic_vocabularies(draw):
    """A byte-level vocabulary: 256 single-byte tokens with permuted ids, plus
    merges of existing tokens whose concatenations become new tokens. Returns
    (tokenizer.json dict with string merges, the merges as (a, b) strings,
    a notation choice per merge)."""
    byte_ids = draw(st.permutations(range(tf.BYTE_VALUES)))
    tokens: list[bytes] = [b""] * tf.BYTE_VALUES
    for b, i in enumerate(byte_ids):
        tokens[i] = bytes([b])
    known = {t: i for i, t in enumerate(tokens)}
    pairs: list[tuple[bytes, bytes]] = []
    used: set[tuple[bytes, bytes]] = set()
    for _ in range(draw(st.integers(0, 40))):
        a = tokens[draw(st.integers(0, len(tokens) - 1))]
        b = tokens[draw(st.integers(0, len(tokens) - 1))]
        if (a, b) in used:
            continue
        used.add((a, b))
        pairs.append((a, b))
        if a + b not in known:
            known[a + b] = len(tokens)
            tokens.append(a + b)
    vocab = {byte_level.encode(t): i for i, t in enumerate(tokens)}
    merges = [(byte_level.encode(a), byte_level.encode(b)) for a, b in pairs]
    tok = {
        "added_tokens": [{"id": len(tokens), "content": "<|end|>"}],
        "pre_tokenizer": {
            "type": "Sequence",
            "pretokenizers": [{"type": "Split", "pattern": {"Regex": tf.EXPECTED_PATTERN}}],
        },
        "model": {
            "type": "BPE",
            "ignore_merges": True,
            "vocab": vocab,
            "merges": [f"{a} {b}" for a, b in merges],
        },
    }
    as_list = draw(st.lists(st.booleans(), min_size=len(merges), max_size=len(merges)))
    return tok, merges, as_list


def merge_table_of(data: bytes) -> list[MergeEntry]:
    """The Merge_Table section of built bytes, decoded from the header's offset
    and length (`parse` would reject a vocabulary that is not 128,256 ids)."""
    h = unpack_fields(tf.HEADER_FIELDS, data[: tf.HEADER_SIZE])
    off, length = h["merge_table_offset"], h["merge_table_length"]
    assert length == tf.MERGE_ENTRY_SIZE * h["merge_count"], f"merge_table length {length}"
    rows = np.frombuffer(
        data,
        dtype=tf.record_dtype(tf.MERGE_ENTRY_FIELDS, tf.MERGE_ENTRY_SIZE),
        count=h["merge_count"],
        offset=off,
    )
    return [MergeEntry(*r) for r in rows.tolist()]


def property_10_merge_table_invariants(run: Run) -> None:
    # Feature: m1-toolchain-conversion, Property 10: Merge_Table invariants and independence from the merge notation  # noqa: E501
    # **Validates: Requirements 11.1, 11.2, 11.3, 11.4, 11.12, 11.13, 13.3**
    title = "Property 10: Merge_Table invariants"
    before = run.failures
    real_file_invariants(run, title)
    if run.failures == before:
        print(f"ok {title}", flush=True)

    @PBT
    @given(synthetic_vocabularies())
    def notation_independent(case) -> None:
        tok, merges, as_list = case
        mixed = json.loads(json.dumps(tok))
        mixed["model"]["merges"] = [
            [a, b] if lst else f"{a} {b}" for (a, b), lst in zip(merges, as_list, strict=True)
        ]
        want_bytes = tf.build(tok, SYNTHETIC_CLASSES)
        got_bytes = tf.build(mixed, SYNTHETIC_CLASSES)
        want, got = merge_table_of(want_bytes), merge_table_of(got_bytes)
        assert got == want, f"mixed notation {mixed['model']['merges']}: {got} != {want}"
        assert got_bytes == want_bytes, "files differ outside the Merge_Table"
        vocab = tok["model"]["vocab"]
        defined = sorted(
            MergeEntry(vocab[a], vocab[b], rank, vocab[a + b]) for rank, (a, b) in enumerate(merges)
        )
        assert want == defined, f"Merge_Table {want} != merge list {defined}"

    run.property(notation_independent, "Property 10: independence from the merge notation")


# --- Property 11 ---------------------------------------------------------------

CHECK_NAMES = (RANK, SORT_ORDER, CONCATENATION)


def run_checks(entries, expected_rank, tokens) -> dict[str, Violation | None]:
    """All three checks of criterion 12 on one Merge_Table, by invariant name."""
    return {
        RANK: check_rank(entries, expected_rank),
        SORT_ORDER: check_sort_order(entries),
        CONCATENATION: check_concatenation(entries, tokens),
    }


def swap_ranks(entries, i: int, j: int) -> list[MergeEntry]:
    out = list(entries)
    out[i] = entries[i]._replace(rank=entries[j].rank)
    out[j] = entries[j]._replace(rank=entries[i].rank)
    return out


def swap_adjacent(entries, k: int) -> list[MergeEntry]:
    out = list(entries)
    out[k], out[k + 1] = entries[k + 1], entries[k]
    return out


def replace_result(entries, pos: int, result: int) -> list[MergeEntry]:
    out = list(entries)
    out[pos] = entries[pos]._replace(result=result)
    return out


def defect_problem(found: dict[str, Violation | None], invariant: str, position: int) -> str | None:
    """None when exactly the matching check reports the defect, at `position`;
    otherwise what went wrong."""
    v = found[invariant]
    if v is None:
        return f"{invariant} check did not report the defect"
    if v.invariant != invariant or v.position != position:
        return f"{invariant} check reported {v} instead of entry {position}"
    others = [f"{name}: {found[name]}" for name in CHECK_NAMES if name != invariant and found[name]]
    if others:
        return f"other checks also failed: {'; '.join(others)}"
    return None


def real_file_defects(run: Run, title: str) -> None:
    """Criterion 14 on in-memory copies of the real Merge_Table: one defect per
    check, at the first, a middle and the last possible position. The checks
    stop at the first violation, so the last position scans the whole table."""
    if not run.check(TOKENIZER.is_file(), f"{title}: Tokenizer_File {TOKENIZER} is missing"):
        return
    digest_before = hashlib.sha256(TOKENIZER.read_bytes()).hexdigest()
    data = tf.open_tokenizer(TOKENIZER)
    tok = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))
    _, expected_rank = reference_ranks(tok)
    entries, tokens = data.merges, data.tokens
    original = tuple(entries)
    n = len(entries)
    if not run.check(n >= 2, f"{title}: Merge_Table has {n} entries, need at least 2"):
        return
    found = run_checks(entries, expected_rank, tokens)
    if not run.check(
        not any(found.values()), f"{title}: the unmodified Merge_Table already fails: {found}"
    ):
        return

    def other_id(result: int) -> int:
        return (result + 1) % C.REGULAR_TOKENS

    mid = n // 2
    cases = [
        (RANK, f"ranks of entries {i} and {j} swapped", swap_ranks(entries, i, j), min(i, j))
        for i, j in ((0, n - 1), (mid, mid + 1), (n - 1, n - 2))
    ]
    cases += [
        (SORT_ORDER, f"entries {k} and {k + 1} swapped", swap_adjacent(entries, k), k + 1)
        for k in (0, mid, n - 2)
    ]
    cases += [
        (
            CONCATENATION,
            f"result of entry {p} replaced by {other_id(entries[p].result)}",
            replace_result(entries, p, other_id(entries[p].result)),
            p,
        )
        for p in (0, mid, n - 1)
    ]
    for invariant, what, copy, position in cases:
        found = run_checks(copy, expected_rank, tokens)
        problem = defect_problem(found, invariant, position)
        if run.check(problem is None, f"{title}: {what}: {problem}"):
            print(f"{what}: {describe(found[invariant], copy, tokens)}", flush=True)

    run.check(tuple(data.merges) == original, f"{title}: the loaded Merge_Table was modified")
    run.check(
        hashlib.sha256(TOKENIZER.read_bytes()).hexdigest() == digest_before,
        f"{title}: Tokenizer_File {TOKENIZER} changed",
    )


@st.composite
def synthetic_merge_tables(draw):
    """(Merge_Table built from a synthetic vocabulary with at least two merges,
    expected ranks from its merge list, Token_Bytes by id)."""
    tok, _, _ = draw(synthetic_vocabularies().filter(lambda case: len(case[1]) >= 2))
    vocab = tok["model"]["vocab"]
    tokens = [b""] * len(vocab)
    for text, i in vocab.items():
        tokens[i] = byte_level.decode(text)
    entries = merge_table_of(tf.build(tok, SYNTHETIC_CLASSES))
    _, expected_rank = reference_ranks(tok)
    assert not any(run_checks(entries, expected_rank, tokens).values()), "unmodified table fails"
    return entries, expected_rank, tokens


def property_11_defects_caught(run: Run) -> None:
    # Feature: m1-toolchain-conversion, Property 11: Each Merge_Table check catches its own defect
    # **Validates: Requirements 11.13, 11.14**
    title = "Property 11: each Merge_Table check catches its own defect"
    before = run.failures
    real_file_defects(run, title)
    if run.failures == before:
        print(f"ok {title} (real Merge_Table)", flush=True)

    @PBT
    @given(synthetic_merge_tables(), st.data())
    def rank_defect(table, data) -> None:
        entries, expected_rank, tokens = table
        n = len(entries)
        i = data.draw(st.integers(0, n - 1), label="i")
        j = data.draw(st.integers(0, n - 1).filter(lambda x: x != i), label="j")
        found = run_checks(swap_ranks(entries, i, j), expected_rank, tokens)
        problem = defect_problem(found, RANK, min(i, j))
        assert problem is None, problem

    @PBT
    @given(synthetic_merge_tables(), st.data())
    def sort_order_defect(table, data) -> None:
        entries, expected_rank, tokens = table
        k = data.draw(st.integers(0, len(entries) - 2), label="k")
        found = run_checks(swap_adjacent(entries, k), expected_rank, tokens)
        problem = defect_problem(found, SORT_ORDER, k + 1)
        assert problem is None, problem

    @PBT
    @given(synthetic_merge_tables(), st.data())
    def concatenation_defect(table, data) -> None:
        entries, expected_rank, tokens = table
        pos = data.draw(st.integers(0, len(entries) - 1), label="pos")
        old = entries[pos].result
        new = data.draw(st.integers(0, len(tokens) - 1).filter(lambda x: x != old), label="id")
        found = run_checks(replace_result(entries, pos, new), expected_rank, tokens)
        problem = defect_problem(found, CONCATENATION, pos)
        assert problem is None, problem

    run.property(rank_defect, "Property 11: swapped ranks caught by the rank check")
    run.property(sort_order_defect, "Property 11: swapped entries caught by the sort-order check")
    run.property(
        concatenation_defect, "Property 11: replaced result caught by the concatenation check"
    )


def main() -> None:
    run = Run()
    property_10_merge_table_invariants(run)
    property_11_defects_caught(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
