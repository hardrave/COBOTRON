"""Character class probes: measure the Class_Tables and Contraction_Letter_Sets.

The COBOL pretokenizer must classify code points exactly as the pinned Hugging
Face `tokenizers` regex engine does, so the tables are measured from that
engine, never from Python's `unicodedata`. For every Unicode_Scalar_Value c
this module builds short probe strings around c and runs them either through
the full pre-tokenizer loaded from `tokenizer.json` ("full") or through a
`Split` pre-tokenizer whose pattern is one contraction alternative of the
Pretokenizer_Regex with its `(?i:...)` flag ("single alternative").
`PROBES` lists the probes per table; `CROSS_CHECKS` lists the full
pre-tokenizer rows that the class agreement test compares with the tables.
Both are documented in `docs/tokenizer-format.md`.

`measure` and `cross_check` split `SCALARS` into chunks of 65,536 code points
and map them over a process pool; results are joined in chunk order, so the
output does not depend on scheduling.
"""

from __future__ import annotations

import json
import os
from collections.abc import Iterable, Mapping
from concurrent.futures import ProcessPoolExecutor
from itertools import chain
from typing import NamedTuple

from tools import byte_level
from tools.tokenizer_format import CLASS_SECTIONS, EXPECTED_PATTERN, split_pattern, to_ranges

__all__ = [
    "CROSS_CHECKS",
    "CHUNK",
    "PROBES",
    "SCALARS",
    "CrossCheckSpec",
    "Disagreement",
    "PositionDisagreement",
    "Probe",
    "ProbeSpec",
    "contraction_alternatives",
    "cross_check",
    "measure",
    "to_ranges",
]

# Every Unicode_Scalar_Value: 0 to 0x10FFFF without the surrogates (1,112,064).
SCALARS: tuple[int, ...] = tuple(chain(range(0, 0xD800), range(0xE000, 0x110000)))
CHUNK = 65_536

PLACEHOLDER = "{c}"  # replaced by the probed code point in every template
FULL = "full"  # engine name of the full loaded pre-tokenizer


class Probe(NamedTuple):
    """One probe string and the engine that splits it.

    `engine` is `FULL` or a contraction alternative such as `'s`; the latter
    runs as `Split(Regex("(?i:" + engine + ")"), behavior="removed")`.
    """

    template: str
    engine: str


class ProbeSpec(NamedTuple):
    """How one table is measured.

    `accept` is the membership rule: `first` (the first piece equals the probe
    string), `only` (the probe string is the only piece) or `removed` (nothing
    is left). With more than one probe, c is a member only if every probe
    accepts; the probes must agree, otherwise `measure` raises
    PositionDisagreement.
    """

    probes: tuple[Probe, ...]
    accept: str


PROBES: dict[str, ProbeSpec] = {
    "class_letter": ProbeSpec((Probe("a{c}", FULL),), "first"),
    "class_number": ProbeSpec((Probe("1{c}", FULL),), "first"),
    "class_whitespace": ProbeSpec((Probe("\t\t{c}", FULL),), "only"),
    "contraction_d": ProbeSpec((Probe("'{c}", "'d"),), "removed"),
    "contraction_e": ProbeSpec((Probe("'r{c}", "'re"), Probe("'v{c}", "'ve")), "removed"),
    "contraction_l": ProbeSpec((Probe("'{c}l", "'ll"), Probe("'l{c}", "'ll")), "removed"),
    "contraction_m": ProbeSpec((Probe("'{c}", "'m"),), "removed"),
    "contraction_r": ProbeSpec((Probe("'{c}e", "'re"),), "removed"),
    "contraction_s": ProbeSpec((Probe("'{c}", "'s"),), "removed"),
    "contraction_t": ProbeSpec((Probe("'{c}", "'t"),), "removed"),
    "contraction_v": ProbeSpec((Probe("'{c}e", "'ve"),), "removed"),
}


class CrossCheckSpec(NamedTuple):
    """One cross-check row against the full pre-tokenizer.

    `probes` pairs each probe template with the exact pieces expected for a
    member; c is observed as a member only if every probe gives its pieces.
    The row predicts membership in the union of `letters`' tables.
    """

    probes: tuple[tuple[str, tuple[str, ...]], ...]
    letters: tuple[str, ...]


CROSS_CHECKS: dict[str, CrossCheckSpec] = {
    "cross_s|t|m|d": CrossCheckSpec(
        (("'{c}a", ("'{c}", "a")), ("'{c}\n", ("'{c}", "\n"))), ("s", "t", "m", "d")
    ),
    "cross_r|v": CrossCheckSpec((("'{c}ea", ("'{c}e", "a")),), ("r", "v")),
    "cross_e_after_r": CrossCheckSpec((("'r{c}a", ("'r{c}", "a")),), ("e",)),
    "cross_e_after_v": CrossCheckSpec((("'v{c}a", ("'v{c}", "a")),), ("e",)),
    "cross_l_first": CrossCheckSpec((("'{c}la", ("'{c}l", "a")),), ("l",)),
    "cross_l_second": CrossCheckSpec((("'l{c}a", ("'l{c}", "a")),), ("l",)),
}


class Disagreement(NamedTuple):
    """A code point whose table membership differs from what `tokenizers` shows."""

    code_point: int
    table: str
    file: int  # membership predicted from the tables (0 or 1)
    tokenizers: int  # membership observed through the pre-tokenizer (0 or 1)

    def __str__(self) -> str:
        return f"U+{self.code_point:04X} {self.table} file={self.file} tokenizers={self.tokenizers}"


class PositionDisagreement(ValueError):
    """The two probes of a two-position letter (e or l) disagree at a code point."""

    def __init__(self, letter: str, code_point: int) -> None:
        super().__init__(
            f"contraction letter {letter} differs between positions at U+{code_point:04X}"
        )
        self.letter = letter
        self.code_point = code_point


def _json_text(tokenizer_json) -> str:
    """`tokenizer.json` as text, from a parsed dict or a path."""
    if isinstance(tokenizer_json, Mapping):
        return json.dumps(tokenizer_json, ensure_ascii=False)
    with open(os.fspath(tokenizer_json), encoding="utf-8") as f:
        return f.read()


def contraction_alternatives(tokenizer_json: dict) -> tuple[str, ...]:
    """The alternatives of the `(?i:...)` group of the verified Pretokenizer_Regex."""
    pattern = split_pattern(tokenizer_json)
    if pattern != EXPECTED_PATTERN:
        raise ValueError(f"Split pattern {pattern!r} is not the expected Pretokenizer_Regex")
    head = "(?i:"
    return tuple(pattern[len(head) : pattern.index(")")].split("|"))


# --- worker side -------------------------------------------------------------

_engines: dict = {}


def _init_worker(text: str) -> None:
    from tokenizers import Regex, Tokenizer, pre_tokenizers

    alternatives = contraction_alternatives(json.loads(text))
    _engines.clear()
    _engines[FULL] = Tokenizer.from_str(text).pre_tokenizer
    for alt in alternatives:
        _engines[alt] = pre_tokenizers.Split(
            Regex("(?i:" + alt + ")"), behavior="removed", invert=False
        )


def _pieces(engine: str, s: str) -> list[str]:
    """The pieces of s; full pre-tokenizer pieces are mapped back from byte level."""
    out = [p for p, _ in _engines[engine].pre_tokenize_str(s)]
    if engine == FULL:
        out = [byte_level.decode(p).decode("utf-8", "surrogateescape") for p in out]
    return out


def _accepts(rule: str, probe: str, pieces: list[str]) -> bool:
    if rule == "first":
        return bool(pieces) and pieces[0] == probe
    if rule == "only":
        return pieces == [probe]
    if rule == "removed":
        return pieces == []
    raise ValueError(f"unknown rule {rule!r}")


def _measure_chunk(bounds: tuple[int, int]) -> dict[str, list]:
    """Members of every table in SCALARS[lo:hi], plus position disagreements."""
    lo, hi = bounds
    found: dict[str, list] = {name: [] for name in PROBES}
    found["position_disagreements"] = []
    for cp in SCALARS[lo:hi]:
        c = chr(cp)
        for name, spec in PROBES.items():
            results = []
            for probe in spec.probes:
                s = probe.template.replace(PLACEHOLDER, c)
                results.append(_accepts(spec.accept, s, _pieces(probe.engine, s)))
            if all(results):
                found[name].append(cp)
            elif any(results):
                found["position_disagreements"].append((name, cp))
    return found


def _cross_chunk(bounds: tuple[int, int]) -> dict[str, list[int]]:
    """Code points in SCALARS[lo:hi] observed as members of each cross-check row."""
    lo, hi = bounds
    found: dict[str, list[int]] = {name: [] for name in CROSS_CHECKS}
    for cp in SCALARS[lo:hi]:
        c = chr(cp)
        for name, spec in CROSS_CHECKS.items():
            if all(
                _pieces(FULL, t.replace(PLACEHOLDER, c))
                == [p.replace(PLACEHOLDER, c) for p in expect]
                for t, expect in spec.probes
            ):
                found[name].append(cp)
    return found


# --- driver ------------------------------------------------------------------


def _chunks() -> list[tuple[int, int]]:
    return [(lo, min(lo + CHUNK, len(SCALARS))) for lo in range(0, len(SCALARS), CHUNK)]


def _map(func, tokenizer_json, workers) -> list:
    text = _json_text(tokenizer_json)
    contraction_alternatives(json.loads(text))  # fail early, before any worker starts
    n = workers or min(os.cpu_count() or 1, 16)
    with ProcessPoolExecutor(max_workers=n, initializer=_init_worker, initargs=(text,)) as pool:
        return list(pool.map(func, _chunks()))  # map keeps chunk order


def measure(tokenizer_json, workers: int | None = None) -> dict[str, list[int]]:
    """The eleven tables as sorted code point lists, keyed by CLASS_SECTIONS names.

    `tokenizer_json` is the parsed `tokenizer.json` or its path. Raises
    PositionDisagreement (a ValueError) at the lowest code point where the two
    probes of `e` or of `l` disagree, and ValueError if the Split pattern is not
    EXPECTED_PATTERN.
    """
    results = _map(_measure_chunk, tokenizer_json, workers)
    for part in results:
        if part["position_disagreements"]:
            name, cp = part["position_disagreements"][0]
            raise PositionDisagreement(name.removeprefix("contraction_"), cp)
    return {name: list(chain.from_iterable(r[name] for r in results)) for name in CLASS_SECTIONS}


def _members(table: Iterable) -> set[int]:
    """A table given as (start, end) ranges or as code points, as a set."""
    out: set[int] = set()
    for item in table:
        if isinstance(item, int):
            out.add(item)
        else:
            start, end = item
            out.update(range(start, end + 1))
    return out


def cross_check(
    tokenizer_json, tables: Mapping[str, Iterable], workers: int | None = None
) -> list[Disagreement]:
    """Compare the CROSS_CHECKS rows of the full pre-tokenizer with `tables`.

    `tables` maps the eight `contraction_<letter>` names to ranges (as the
    Tokenizer_Reader returns them) or to code points. Returns every
    disagreement, ordered by code point and then by row.
    """
    letter_sets = {
        letter: _members(tables[f"contraction_{letter}"])
        for letter in {x for spec in CROSS_CHECKS.values() for x in spec.letters}
    }
    results = _map(_cross_chunk, tokenizer_json, workers)
    out = []
    for k, name in enumerate(CROSS_CHECKS):
        predicted = set().union(*(letter_sets[x] for x in CROSS_CHECKS[name].letters))
        observed = set(chain.from_iterable(r[name] for r in results))
        for cp in predicted ^ observed:
            out.append((cp, k, Disagreement(cp, name, int(cp in predicted), int(cp in observed))))
    return [d for _, _, d in sorted(out)]
