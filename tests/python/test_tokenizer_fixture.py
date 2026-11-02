"""Tests for the Tokenizer_Fixture `tests/fixtures/tokenizer-cases.json` (Requirement 17).

Sections, run in this order by `main`:

- Regeneration (criterion 4): `tools.make_fixtures --only tokenizer --out-dir <tmp>`
  runs as a subprocess into an empty temp dir under `build/test-tmp/`, and its
  output must equal the committed fixture byte for byte.
- Property 25: every case of the committed fixture is checked against criteria
  1, 2, 6 and 7, and the decode rule of criterion 3. Expected values come from
  the pinned `tokenizers` package loaded from the Checkpoint `tokenizer.json`,
  from `tokenizer.json` read with `json`, from `tools.constants` and from this
  file's own Special_Token split and GPT-2 byte table, never from
  `tools.make_fixtures`. A failure prints the check and the case index.
- Property 26 (criteria 1 and 8): seeded (`20241102`) single-rule violations
  of the case list are written to temp case files, and the generator runs on
  each with `--out-dir` holding a copy of the committed fixture. It must exit
  non-zero, print exactly one error line naming the rule with the case index
  or category, and leave the copy as the only file, with the same bytes and inode.
  The expected rule of each violation is written here from the requirement.

The fixture, the case list and the Checkpoint are only read.
"""

from __future__ import annotations

import hashlib
import json
import os
import random
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import tokenizers
from harness import Run, driver_name

from tools import constants as C
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT

FIXTURE = REPO_ROOT / "tests" / "fixtures" / "tokenizer-cases.json"
CASES_SOURCE = REPO_ROOT / "tools" / "tokenizer_cases.json"
TOKENIZER_JSON = REPO_ROOT / CHECKPOINT_DIR / "tokenizer.json"
REQUIREMENTS_LOCK = REPO_ROOT / "requirements.lock"
TMP_ROOT = REPO_ROOT / "build" / "test-tmp"

# Written from Requirement 17 criterion 1 and the Tokenizer_Fixture schema.
CASE_KEYS = {"index", "category", "text", "text_hex", "pretokens_hex", "ids", "decoded"}
TOP_KEYS = {"tokenizer_sha256", "tokenizers_version", "cases"}
CATEGORIES = (
    "ascii-prose",
    "polish",
    "emoji",
    "whitespace",
    "numbers",
    "code",
    "contractions",
    "special-tokens",
)
POLISH = set("ąćęłńóśźżĄĆĘŁŃÓŚŹŻ")
CONTRACTION = re.compile(r"'(s|t|re|ve|m|ll|d)", re.IGNORECASE)
MAX_ID = 128255


def _gpt2_unicode_to_byte() -> dict[str, int]:
    """Inverse GPT-2 byte-to-unicode table, written here from its definition."""
    keep = [b for b in range(256) if 0x21 <= b <= 0x7E or 0xA1 <= b <= 0xAC or 0xAE <= b <= 0xFF]
    table = {chr(b): b for b in keep}
    for n, b in enumerate(b for b in range(256) if b not in keep):
        table[chr(0x100 + n)] = b
    return table


def _token_bytes(vocab: dict[str, int], special: dict[int, str]) -> dict[int, bytes]:
    """Token_Bytes per id: Regular_Tokens through the byte table, Special_Tokens as text."""
    u2b = _gpt2_unicode_to_byte()
    out = {i: bytes(u2b[c] for c in s) for s, i in vocab.items()}
    out.update({i: s.encode("utf-8") for i, s in special.items()})
    return out


def _special_split(text: str, special_texts: list[str]) -> list[tuple[bool, str]]:
    """Split at Special_Token texts with one regex alternation, longest alternative first."""
    alternation = "|".join(re.escape(s) for s in sorted(special_texts, key=len, reverse=True))
    parts = re.split(f"({alternation})", text)
    # re.split with one group alternates segment, match, segment, ...
    return [(n % 2 == 1, p) for n, p in enumerate(parts) if p]


def _expected_pretokens(tok, text: str, special_texts: list[str]) -> list[bytes]:
    u2b = _gpt2_unicode_to_byte()
    out = []
    for is_special, piece in _special_split(text, special_texts):
        if is_special:
            out.append(piece.encode("utf-8"))
        else:
            for p, _ in tok.pre_tokenizer.pre_tokenize_str(piece):
                out.append(bytes(u2b[c] for c in p))
    return out


def _boundaries(pieces: list[bytes]) -> set[int]:
    ends, pos = set(), 0
    for p in pieces:
        pos += len(p)
        ends.add(pos)
    return ends


def _pinned_tokenizers() -> str | None:
    for line in REQUIREMENTS_LOCK.read_text(encoding="utf-8").splitlines():
        if line.startswith("tokenizers=="):
            return line.split("==", 1)[1].split()[0]
    return None


def regeneration_matches_committed(run: Run) -> None:
    """Criterion 4: a fresh run of the generator gives the committed bytes."""
    TMP_ROOT.mkdir(parents=True, exist_ok=True)
    committed = FIXTURE.read_bytes()
    with tempfile.TemporaryDirectory(prefix="tokenizer-fixture-", dir=TMP_ROOT) as tmp:
        proc = subprocess.run(
            [sys.executable, "-m", "tools.make_fixtures", "--only", "tokenizer", "--out-dir", tmp],
            cwd=REPO_ROOT,
            env=os.environ.copy(),
            capture_output=True,
            text=True,
            check=False,
        )
        lines = proc.stdout.splitlines()
        last = lines[-1] if lines else ""
        ok = run.check(
            proc.returncode == 0,
            f"regenerate: exit {proc.returncode}, output: "
            f"{proc.stdout.strip()} {proc.stderr.strip()}",
        )
        if not ok:
            return
        run.check(
            last == f"FIXTURES: tokenizer-cases.json ({len(json.loads(committed)['cases'])} cases)",
            f"regenerate: last line {last!r}",
        )
        fresh = (Path(tmp) / FIXTURE.name).read_bytes()
    first = next(
        (i for i, (a, b) in enumerate(zip(fresh, committed, strict=False)) if a != b),
        min(len(fresh), len(committed)),
    )
    if run.check(
        fresh == committed,
        f"regenerate: bytes differ from committed fixture (fresh {len(fresh)} bytes, "
        f"committed {len(committed)} bytes, first difference at byte {first})",
    ):
        print("ok regeneration matches committed fixture", flush=True)


def _criterion_1(run: Run, cases: list, source: list, special_texts: list[str]) -> None:
    run.check(20 <= len(cases) <= 40, f"criterion 1 case count: {len(cases)} not in 20 to 40")
    seen: dict[str, int] = {}
    by_category: dict[str, list[str]] = {c: [] for c in CATEGORIES}
    for i, case in enumerate(cases):
        text, category = case.get("text"), case.get("category")
        if not run.check(isinstance(text, str) and text != "", f"criterion 1 non-empty: case {i}"):
            continue
        try:
            size = len(text.encode("utf-8"))
        except UnicodeEncodeError:
            run.check(False, f"criterion 1 valid UTF-8: case {i}")
            continue
        run.check(size <= 1024, f"criterion 1 length: case {i} is {size} bytes")
        run.check(text not in seen, f"criterion 1 unique: case {i} repeats case {seen.get(text)}")
        seen.setdefault(text, i)
        if run.check(category in by_category, f"criterion 1 category: case {i} {category!r}"):
            by_category[category].append(text)
        rule = {
            "polish": lambda t: bool(POLISH & set(t)),
            "numbers": lambda t: re.search(r"[0-9]{4}", t) is not None,
            "contractions": lambda t: CONTRACTION.search(t) is not None,
            "special-tokens": lambda t: any(s in t for s in special_texts),
        }.get(category)
        if rule is not None:
            run.check(rule(text), f"criterion 1 {category} content rule: case {i}")
    for category, texts in by_category.items():
        run.check(len(texts) >= 2, f"criterion 1 category {category}: {len(texts)} cases")
    run.check(any("\u200d" in t for t in by_category["emoji"]), "criterion 1 emoji: no U+200D")
    run.check(
        any("\t" in t for t in by_category["whitespace"]), "criterion 1 whitespace: no U+0009"
    )
    run.check(
        any("\r\n" in t for t in by_category["whitespace"]),
        "criterion 1 whitespace: no U+000D U+000A",
    )
    # Criterion 5: texts and categories come from the case source, in its order.
    want = [(c["category"], c["text"]) for c in source]
    got = [(c.get("category"), c.get("text")) for c in cases]
    run.check(
        got == want, "criterion 5 order: fixture cases differ from tools/tokenizer_cases.json"
    )


# Feature: m1-toolchain-conversion, Property 25: Tokenizer_Fixture invariants
def property_25_fixture_invariants(run: Run) -> None:
    """**Validates: Requirements 17.2, 17.3, 17.4, 17.6, 17.7**"""
    failures_before = run.failures
    fixture = json.loads(FIXTURE.read_bytes())
    source = json.loads(CASES_SOURCE.read_text(encoding="utf-8"))["cases"]
    raw = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))
    special = {t["id"]: t["content"] for t in raw["added_tokens"]}
    special_texts = list(special.values())
    by_text = {s: i for i, s in special.items()}
    token_bytes = _token_bytes(raw["model"]["vocab"], special)
    tok = tokenizers.Tokenizer.from_file(str(TOKENIZER_JSON))

    # The named Special_Tokens of tech.md have their ids in tokenizer.json.
    for tid, text in C.SPECIAL_TEXTS.items():
        run.check(
            by_text.get(text) == tid, f"special token {text}: id {by_text.get(text)}, want {tid}"
        )

    run.check(set(fixture) == TOP_KEYS, f"criterion 2 top-level keys: {sorted(fixture)}")
    digest = hashlib.sha256(TOKENIZER_JSON.read_bytes()).hexdigest()
    run.check(fixture.get("tokenizer_sha256") == digest, "criterion 2 tokenizer_sha256 differs")
    run.check(
        fixture.get("tokenizers_version") == tokenizers.__version__ == _pinned_tokenizers(),
        f"criterion 2 tokenizers_version {fixture.get('tokenizers_version')!r}, installed "
        f"{tokenizers.__version__}, pinned {_pinned_tokenizers()}",
    )
    cases = fixture.get("cases", [])
    _criterion_1(run, cases, source, special_texts)

    for i, case in enumerate(cases):
        if not run.check(set(case) == CASE_KEYS, f"criterion 2 keys: case {i}: {sorted(case)}"):
            continue
        text, ids = case["text"], case["ids"]
        data = text.encode("utf-8")
        run.check(case["index"] == i, f"criterion 2 index: case {i} has {case['index']}")
        run.check(case["text_hex"] == data.hex(), f"criterion 2 text_hex: case {i}")
        want_ids = tok.encode(text, add_special_tokens=False).ids
        run.check(ids == want_ids, f"criterion 2 ids: case {i}: got {ids} want {want_ids}")
        want_decoded = tok.decode(ids, skip_special_tokens=False)
        run.check(case["decoded"] == want_decoded, f"criterion 2 decoded: case {i}")
        pieces = [bytes.fromhex(h) for h in case["pretokens_hex"]]
        want_pieces = _expected_pretokens(tok, text, special_texts)
        run.check(
            pieces == want_pieces,
            f"criterion 2 pretokens: case {i}: got {case['pretokens_hex']} "
            f"want {[p.hex() for p in want_pieces]}",
        )
        # Criterion 6.
        run.check(b"".join(pieces) == data, f"criterion 6 pretokens concatenate to input: case {i}")
        bad = [t for t in ids if not (isinstance(t, int) and 0 <= t <= MAX_ID)]
        if run.check(not bad, f"criterion 6 id range: case {i}: {bad}"):
            # BPE never crosses a pretoken boundary, so the ids' Token_Bytes
            # concatenate to the input and end at every pretoken end.
            id_pieces = [token_bytes[t] for t in ids]
            run.check(
                b"".join(id_pieces) == data, f"ids Token_Bytes concatenate to input: case {i}"
            )
            run.check(
                _boundaries(pieces) <= _boundaries(id_pieces),
                f"ids respect pretoken boundaries: case {i}",
            )
        # Criterion 7, over every Special_Token (k = 0 included).
        has_special = False
        for tid, s in special.items():
            k = text.count(s)
            has_special = has_special or k > 0
            run.check(
                ids.count(tid) == k,
                f"criterion 7 special {s}: case {i}: {k} in text, {ids.count(tid)} in ids",
            )
        # Criterion 3.
        if not has_special:
            run.check(
                case["decoded"].encode("utf-8") == data,
                f"criterion 3 decode is byte-exact: case {i}: input {data.hex()} "
                f"decoded {case['decoded'].encode('utf-8').hex()}",
            )
    if run.failures == failures_before:
        print(f"ok Property 25: Tokenizer_Fixture invariants ({len(cases)} cases)", flush=True)


# --- Property 26: case source validation ----------------------------------------

# Rules a category must meet as a whole (criterion 1): (category, needle, rule name).
CATEGORY_NEEDLES = (
    ("emoji", "\u200d", "U+200D"),
    ("whitespace", "\t", "U+0009"),
    ("whitespace", "\r\n", "U+000D U+000A"),
)
# Categories whose every case has a content rule (criterion 1), with a rewrite
# that breaks that rule and nothing else.
_ASCII_FOR_POLISH = str.maketrans("ąćęłńóśźżĄĆĘŁŃÓŚŹŻ", "acelnoszzACELNOSZZ")
CASE_RULES = {
    "polish": (
        lambda t: bool(POLISH & set(t)),
        lambda t: t.translate(_ASCII_FOR_POLISH),
        r"polish",
    ),
    "numbers": (
        lambda t: re.search(r"[0-9]{4}", t) is not None,
        lambda t: re.sub(r"[0-9]", "#", t),
        r"digit",
    ),
    "contractions": (
        lambda t: CONTRACTION.search(t) is not None,
        lambda t: t.replace("'", " "),
        r"contraction",
    ),
    "special-tokens": (
        None,  # needs the Special_Token texts, see _mutations
        lambda t: t.replace("|", "!"),
        r"special",
    ),
}
SEED = 20241102


def _needles(category: str) -> list[str]:
    return [n for c, n, _ in CATEGORY_NEEDLES if c == category]


def _removable(cases: list[dict], i: int) -> bool:
    """Dropping case `i` leaves its category with 2 cases and every needle still present."""
    category = cases[i]["category"]
    rest = [c["text"] for j, c in enumerate(cases) if j != i and c["category"] == category]
    return len(rest) >= 2 and all(any(n in t for t in rest) for n in _needles(category))


def _mutations(source: list[dict], special_texts: list[str], rng) -> list[tuple]:
    """Single-rule violations of the case source: (label, cases, scope regex, rule regex).

    Each one breaks exactly one rule of criterion 1, so the generator must print
    exactly one error line, naming the case index or category (criterion 8).
    """
    out = []

    def copy() -> list[dict]:
        return [dict(c) for c in source]

    def removable(cases: list[dict], categories=CATEGORIES) -> list[int]:
        return [
            i
            for i in range(len(cases))
            if cases[i]["category"] in categories and _removable(cases, i)
        ]

    # Fewer than 20 cases: drop cases that no coverage rule depends on.
    cases = copy()
    while len(cases) >= 20:
        del cases[rng.choice(removable(cases))]
    out.append(("19 cases", cases, r"case count", rf"\b{len(cases)}\b"))

    # More than 40 cases: add new unique ASCII prose.
    cases = copy()
    while len(cases) <= 40:
        cases.append({"category": "ascii-prose", "text": f"Filler sentence {len(cases)}."})
    out.append(("41 cases", cases, r"case count", r"\b41\b"))

    # An empty text, in a category without a per-case content rule.
    cases = copy()
    i = rng.choice(removable(cases, ("ascii-prose", "emoji", "whitespace", "code")))
    cases[i]["text"] = ""
    out.append((f"empty text in case {i}", cases, rf"\bcase {i}\b", r"empty"))

    # A text over 1024 UTF-8 bytes; the original text stays a prefix, so content rules hold.
    cases = copy()
    i = rng.randrange(len(cases))
    target, pad = rng.randint(1025, 1100), rng.choice(["a", "\u017c", "\U0001f600"])
    while len(cases[i]["text"].encode("utf-8")) < target:
        cases[i]["text"] += pad
    size = len(cases[i]["text"].encode("utf-8"))
    out.append((f"{size}-byte text in case {i}", cases, rf"\bcase {i}\b", r"\b1024\b"))

    # A duplicate: a copy of case j appended in its own category.
    cases = copy()
    j = rng.randrange(len(cases))
    cases.append(dict(cases[j]))
    out.append(
        (f"case {len(source)} repeats case {j}", cases, rf"\bcase {len(source)}\b", r"duplicate")
    )

    # Invalid UTF-8: a lone surrogate inserted into a case no coverage rule depends on.
    cases = copy()
    i = rng.choice(removable(cases))
    pos = rng.randint(0, len(cases[i]["text"]))
    surrogate = chr(rng.randint(0xD800, 0xDFFF))
    cases[i]["text"] = cases[i]["text"][:pos] + surrogate + cases[i]["text"][pos:]
    out.append((f"U+{ord(surrogate):04X} in case {i}", cases, rf"\bcase {i}\b", r"UTF-8"))

    # A category with one case left; the kept case gets any needle it lacks.
    for category in CATEGORIES:
        cases = copy()
        members = [i for i, c in enumerate(cases) if c["category"] == category]
        keep = rng.choice(members)
        for needle in _needles(category):
            if needle not in cases[keep]["text"]:
                cases[keep]["text"] += needle
        cases = [c for i, c in enumerate(cases) if i == keep or i not in members]
        out.append((f"one {category} case", cases, rf"\bcategory {category}\b", r"\b1\b"))

    # A case missing its category's per-case content rule.
    for category, (holds, rewrite, rule) in CASE_RULES.items():
        holds = holds or (lambda t: any(s in t for s in special_texts))
        cases = copy()
        i = rng.choice([i for i, c in enumerate(cases) if c["category"] == category])
        cases[i]["text"] = rewrite(cases[i]["text"])
        assert not holds(cases[i]["text"]), (category, cases[i]["text"])
        out.append((f"{category} case {i} without its rule", cases, rf"\bcase {i}\b", rule))

    # A category missing its whole-category needle.
    for category, needle, name in CATEGORY_NEEDLES:
        cases = copy()
        swap = {"\u200d": "", "\t": " ", "\r\n": "\n"}[needle]
        for c in cases:
            if c["category"] == category:
                c["text"] = c["text"].replace(needle, swap)
        out.append(
            (f"{category} without {name}", cases, rf"\bcategory {category}\b", re.escape(name))
        )

    # Only the duplicate mutation may repeat a text.
    for label, cases, _, rule in out:
        texts = [c["text"] for c in cases]
        assert rule == "duplicate" or len(set(texts)) == len(texts), label
    return out


# Feature: m1-toolchain-conversion, Property 26: Tokenizer case source validation
def property_26_case_source_validation(run: Run) -> None:
    """**Validates: Requirements 17.1, 17.8**"""
    failures_before = run.failures
    committed = FIXTURE.read_bytes()
    source = json.loads(CASES_SOURCE.read_text(encoding="utf-8"))["cases"]
    raw = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))
    special_texts = [t["content"] for t in raw["added_tokens"]]
    mutations = _mutations(source, special_texts, random.Random(SEED))
    TMP_ROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="tokenizer-cases-", dir=TMP_ROOT) as tmp:
        for n, (label, cases, scope, rule) in enumerate(mutations):
            work = Path(tmp) / f"m{n:02d}"
            out_dir = work / "out"
            out_dir.mkdir(parents=True)
            cases_path = work / "cases.json"
            # ensure_ascii writes a lone surrogate as a JSON \u escape.
            cases_path.write_text(json.dumps({"cases": cases}), encoding="ascii")
            placed = out_dir / FIXTURE.name
            placed.write_bytes(committed)
            inode = placed.stat().st_ino
            proc = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "tools.make_fixtures",
                    "--only",
                    "tokenizer",
                    "--cases",
                    str(cases_path),
                    "--out-dir",
                    str(out_dir),
                ],
                cwd=REPO_ROOT,
                env=os.environ.copy(),
                capture_output=True,
                text=True,
                check=False,
            )
            where = f"Property 26 [{label}]"
            output = f"{proc.stdout.strip()!r} {proc.stderr.strip()!r}"
            run.check(proc.returncode != 0, f"{where}: exit {proc.returncode}, output {output}")
            errors = [
                line.removeprefix("FIXTURES: error: ")
                for line in proc.stdout.splitlines()
                if line.startswith("FIXTURES: error: ")
            ]
            if run.check(len(errors) == 1, f"{where}: want one error line, got {output}"):
                line = errors[0]
                run.check(
                    re.search(scope, line) is not None and re.search(rule, line) is not None,
                    f"{where}: {line!r} does not name /{scope}/ with /{rule}/",
                )
            names = sorted(p.name for p in out_dir.iterdir())
            run.check(names == [FIXTURE.name], f"{where}: out dir holds {names}")
            run.check(
                placed.read_bytes() == committed and placed.stat().st_ino == inode,
                f"{where}: existing fixture was rewritten",
            )
    if run.failures == failures_before:
        print(
            f"ok Property 26: Tokenizer case source validation ({len(mutations)} violations)",
            flush=True,
        )


def main() -> None:
    run = Run()
    regeneration_matches_committed(run)
    property_25_fixture_invariants(run)
    property_26_case_source_validation(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
