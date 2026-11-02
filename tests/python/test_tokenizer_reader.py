"""Tests for the Tokenizer_Reader on models/cobotron/tokenizer.bin (Requirement 13).

Sections, run in this order by `main`:

- Property 8 (reader part): the real Tokenizer_File read through the
  Tokenizer_Reader (`open_tokenizer`) gives back everything criterion 13.1
  lists, and matches the Checkpoint `tokenizer.json` in every item of
  criterion 13.3: the Regular_Token strings through the GPT-2 byte-to-unicode
  table, the Special_Token texts, the merge list pair for pair in rank order,
  the `ignore_merges` flag and the Pretokenizer_Regex byte for byte. The
  file's SHA-256 before opening equals its SHA-256 after closing.
- Property 15: corrupted copies of the real Tokenizer_File, written one at a
  time to a temp dir under `build/test-tmp/` and opened with `open_tokenizer`,
  are rejected with the expected check and section and return no data. There
  is one copy per check of `READER_CHECKS` and per section it can affect
  (variants and values from `random.Random(20241102)`), plus truncated and
  extended copies, plus seeded pairs of corruptions for two different checks,
  for which the earlier check of `READER_CHECKS` must be reported. The real
  file's SHA-256 is the same before and after.
- Property 21 (in-process part): the class sets are measured once with
  `classprobe.measure`; repeated `tokenizer_format.build` calls on the same
  input (same objects, reordered copies with TZ and locale changed, and child
  interpreters with other PYTHONHASHSEED, TZ and LC_ALL) return bytes equal to
  the Tokenizer_File on disk, and leave their inputs unchanged.

Expected values come from `tokenizer.json` itself, read here with `json`, not
from the converter. A mismatch prints the id or field with the expected and
actual values (Requirement 13 criterion 7). The Tokenizer_File and the
Checkpoint are only read.
"""

from __future__ import annotations

import hashlib
import json
import locale
import os
import random
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

from harness import Run, driver_name

from tools import byte_level, classprobe
from tools import constants as C
from tools import tokenizer_format as tf
from tools.binfmt import unpack_fields
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT

TOKENIZER = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"
TOKENIZER_JSON = REPO_ROOT / CHECKPOINT_DIR / "tokenizer.json"

# Written from Requirement 13 criterion 1 and Requirements 10.3, 10.5, 10.6, 11.5.
VOCAB_SIZE = 128256
REGULAR = 128000
SPECIAL = 256
BYTE_TABLE = 256


def _sha256(path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def _stat(path) -> tuple[int, int, int]:
    st = os.stat(path)
    return st.st_ino, st.st_size, st.st_mtime_ns


def _first_mismatch(run: Run, check: str, bad: list[tuple[str, str, str]], total: int) -> None:
    """One check over many items: count of mismatches and the first, with both values."""
    if bad:
        where, want, got = bad[0]
        run.check(
            False,
            f"{check}: {len(bad)} of {total} differ; first {where}: expected {want}, actual {got}",
        )
    else:
        print(f"ok {check} ({total})", flush=True)


def _json_pattern(tok: dict) -> str | None:
    """The Regex of the `Split` step of `tokenizer.json`, read independently of tools."""
    pre = tok.get("pre_tokenizer") or {}
    steps = pre.get("pretokenizers", []) if pre.get("type") == "Sequence" else [pre]
    for step in steps:
        if step.get("type") == "Split":
            return step.get("pattern", {}).get("Regex")
    return None


def _json_merge(m) -> tuple[str, str]:
    if isinstance(m, str):
        a, b = m.split(" ")
        return a, b
    a, b = m
    return a, b


def _returns_everything(run: Run, data: tf.TokenizerData) -> None:
    """Criterion 13.1: every listed item is present with its full count."""
    before = run.failures
    missing = [f.name for f in tf.HEADER_FIELDS if f.name not in data.header]
    run.check(not missing, f"criterion 13.1: header fields missing from the reader: {missing}")
    for what, got, want in (
        ("Token_Bytes", len(data.tokens), VOCAB_SIZE),
        ("id table entries", len(data.id_entries), VOCAB_SIZE),
        ("Sorted_Index entries", len(data.sorted_index), REGULAR),
        ("byte table entries", len(data.byte_table), BYTE_TABLE),
        ("Merge_Table entries", len(data.merges), data.header.get("merge_count")),
        ("Special_Tokens", len(data.specials), SPECIAL),
    ):
        run.check(got == want, f"criterion 13.1: {what}: expected {want}, actual {got}")
    run.check(len(data.regex) > 0, "criterion 13.1: Pretokenizer_Regex is empty")
    run.check(
        set(data.classes) == set(tf.CLASS_SECTIONS),
        f"criterion 13.1: class tables: expected {sorted(tf.CLASS_SECTIONS)},"
        f" actual {sorted(data.classes)}",
    )
    if run.failures == before:
        print("ok criterion 13.1: reader returns every item", flush=True)


# Feature: m1-toolchain-conversion, Property 8: Tokenizer vocabulary round trip
def property_8_reader_round_trip(run: Run) -> None:
    """**Validates: Requirements 10.4, 11.6, 13.1, 13.3, 13.6, 13.7** (reader part)."""
    title = "Property 8: Tokenizer vocabulary round trip (reader part)"
    if not run.check(TOKENIZER.is_file(), f"{title}: Tokenizer_File {TOKENIZER} is missing"):
        return
    before = run.failures
    tok = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))

    sha_before, stat_before = _sha256(TOKENIZER), _stat(TOKENIZER)
    data = tf.open_tokenizer(TOKENIZER)  # reads, closes, then checks
    sha_after, stat_after = _sha256(TOKENIZER), _stat(TOKENIZER)
    same_sha = run.check(
        sha_before == sha_after,
        f"file unchanged: SHA-256 before open {sha_before}, after close {sha_after}",
    )
    same_stat = run.check(
        stat_before == stat_after,
        f"file unchanged: (inode, size, mtime_ns) before {stat_before}, after {stat_after}",
    )
    if same_sha and same_stat:
        print(f"ok SHA-256 before open equals after close ({sha_before})", flush=True)

    _returns_everything(run, data)

    # Regular_Tokens: Token_Bytes through the GPT-2 table equal the tokenizer.json string.
    vocab_by_id = {i: s for s, i in tok["model"]["vocab"].items()}
    bad = []
    for i in range(REGULAR):
        want = vocab_by_id.get(i)
        got = byte_level.encode(data.tokens[i]) if i < len(data.tokens) else None
        if got != want:
            bad.append((f"id {i}", repr(want), repr(got)))
    _first_mismatch(run, "Regular_Token strings", bad, REGULAR)

    # Special_Tokens: literal text equals the added_tokens content, via both tables.
    added_by_id = {t["id"]: t["content"] for t in tok["added_tokens"]}
    bad = []
    for k in range(SPECIAL):
        i = REGULAR + k
        want = added_by_id.get(i)
        entry = data.specials[k] if k < len(data.specials) else None
        if entry is None or entry.id != i:
            bad.append((f"special table entry {k}", f"id {i}", f"{entry}"))
            continue
        text = entry.text.decode("utf-8", errors="replace")
        token = data.tokens[i].decode("utf-8", errors="replace")
        if text != want or token != want:
            bad.append((f"id {i}", repr(want), f"special table {text!r}, id table {token!r}"))
    _first_mismatch(run, "Special_Token texts", bad, SPECIAL)

    # Merge_Table ordered by rank gives the tokenizer.json merge list pair for pair.
    json_merges = [_json_merge(m) for m in tok["model"]["merges"]]
    by_rank = sorted(data.merges, key=lambda e: e.rank)
    run.check(
        len(by_rank) == len(json_merges) == data.header["merge_count"],
        f"merge count: tokenizer.json {len(json_merges)}, Merge_Table {len(by_rank)},"
        f" header {data.header['merge_count']}",
    )
    bad = []
    for pos, want in enumerate(json_merges):
        if pos >= len(by_rank):
            bad.append((f"rank {pos}", repr(want), "no entry"))
            continue
        e = by_rank[pos]
        got = (byte_level.encode(data.tokens[e.left]), byte_level.encode(data.tokens[e.right]))
        if e.rank != pos or got != want:
            bad.append((f"rank {pos}", repr(want), f"rank {e.rank} pair {got!r}"))
    _first_mismatch(run, "merges by rank", bad, len(json_merges))

    # ignore_merges flag and Pretokenizer_Regex.
    want_flag = 1 if tok["model"].get("ignore_merges") is True else 0
    run.check(
        data.header["ignore_merges"] == want_flag,
        f"field ignore_merges: expected {want_flag}, actual {data.header['ignore_merges']}",
    )
    pattern = _json_pattern(tok)
    want_regex = pattern.encode("utf-8") if pattern is not None else None
    run.check(
        data.regex == want_regex,
        f"field regex: expected {want_regex!r}, actual {data.regex!r}",
    )

    # Header special ids against the Architecture_Constants.
    for field, want in (
        ("bos_id", C.BOS_ID),
        ("eos_id", C.EOS_ID),
        ("start_header_id", C.START_HEADER_ID),
        ("end_header_id", C.END_HEADER_ID),
        ("eot_id", C.EOT_ID),
    ):
        run.check(
            data.header[field] == want,
            f"field {field}: expected {want}, actual {data.header[field]}",
        )

    if run.failures == before:
        print(f"ok {title}", flush=True)


# --- Property 15: corrupted copies ------------------------------------------

SEED = 20241102
TMP_DIR = REPO_ROOT / "build" / "test-tmp"
COMPOSITES = 16
# Sections whose length the entry_counts check ties to a count (design table).
COUNTED = tuple(s for s in tf.SECTIONS if s not in ("regex", "token_bytes"))
# Header count field checked against each section, besides its length.
COUNT_FIELD = {
    "id_table": "token_count",
    "sorted_index": "regular_count",
    "merge_table": "merge_count",
    "special_table": "special_count",
}
_FIELD = {f.name: f for f in tf.HEADER_FIELDS}


@dataclass(frozen=True)
class Corruption:
    """One corrupted copy: byte edits on the real file, then an optional new size."""

    name: str
    check: str  # the check of READER_CHECKS that must reject it
    section: str | None  # the section that error must name
    edits: tuple[tuple[int, bytes], ...] = ()
    size: int | None = None  # truncate or extend (with seeded bytes) to this size
    shortens: bool = False  # an entry_counts case that reduces a section length

    def image(self, real: bytes, rng: random.Random) -> bytes:
        buf = bytearray(real)
        for off, b in self.edits:
            buf[off : off + len(b)] = b
        if self.size is not None:
            if self.size <= len(buf):
                del buf[self.size :]
            else:
                buf += rng.randbytes(self.size - len(buf))
        return bytes(buf)

    def written(self) -> set[int]:
        return {i for off, b in self.edits for i in range(off, off + len(b))}


def _set(field: str, value: int) -> tuple[int, bytes]:
    f = _FIELD[field]
    return f.offset, value.to_bytes(f.size, "little")


def _other(rng: random.Random, old: int, bits: int) -> int:
    """A seeded value of `bits` bits that differs from `old`."""
    while (v := rng.choice((0, old + 1, old - 1, rng.getrandbits(bits)))) == old or not (
        0 <= v < 1 << bits
    ):
        pass
    return v


def _corruptions(real: bytes, rng: random.Random) -> list[Corruption]:
    """Every (check, affected section) pair of the design table, variants seeded."""
    h = unpack_fields(tf.HEADER_FIELDS, real[: tf.HEADER_SIZE])
    size = len(real)
    span = {s: (h[f"{s}_offset"], h[f"{s}_length"]) for s in tf.SECTIONS}
    cases: list[Corruption] = []

    # Header checks, no section: every variant once (field value, truncation, extension).
    k = rng.randrange(8)
    bad = bytes([_other(rng, real[k], 8)])
    cases.append(Corruption(f"magic byte {k} set to {bad[0]:#04x}", "magic", None, ((k, bad),)))
    n = rng.randrange(8)
    cases.append(Corruption(f"truncated to {n} bytes", "magic", None, size=n))
    v = _other(rng, tf.FORMAT_VERSION, 32)
    cases.append(
        Corruption(f"format_version {v}", "format_version", None, (_set("format_version", v),))
    )
    n = rng.randrange(8, 12)
    cases.append(Corruption(f"truncated to {n} bytes", "format_version", None, size=n))
    v = _other(rng, tf.HEADER_SIZE, 64)
    cases.append(Corruption(f"header_size {v}", "header_size", None, (_set("header_size", v),)))
    n = rng.randrange(12, 24)
    cases.append(Corruption(f"truncated to {n} bytes", "header_size", None, size=n))
    n = rng.randrange(24, tf.HEADER_SIZE)
    cases.append(Corruption(f"truncated to {n} bytes", "header_size", None, size=n))
    v = _other(rng, size, 64)
    cases.append(Corruption(f"file_size field {v}", "file_size", None, (_set("file_size", v),)))
    n = rng.randrange(tf.HEADER_SIZE, size)
    cases.append(Corruption(f"truncated to {n} bytes", "file_size", None, size=n))
    n = size + rng.randint(1, 4096)
    cases.append(Corruption(f"extended to {n} bytes", "file_size", None, size=n))

    # section_bounds: every section.
    for s in tf.SECTIONS:
        off, length = span[s]
        variant = rng.randrange(3)
        if variant == 0:
            v = rng.randrange(tf.HEADER_SIZE)
            cases.append(
                Corruption(
                    f"{s}_offset {v}, inside the header",
                    "section_bounds",
                    s,
                    (_set(f"{s}_offset", v),),
                )
            )
        elif variant == 1:
            v = size - off + rng.randint(1, 1 << 20)
            cases.append(
                Corruption(
                    f"{s}_length {v}, ends past file_size",
                    "section_bounds",
                    s,
                    (_set(f"{s}_length", v),),
                )
            )
        else:
            v = size - length + rng.randint(1, 1 << 32)
            cases.append(
                Corruption(
                    f"{s}_offset {v}, ends past file_size",
                    "section_bounds",
                    s,
                    (_set(f"{s}_offset", v),),
                )
            )

    # section_overlap: every section, as the later one of the overlapping pair.
    by_offset = sorted(tf.SECTIONS, key=lambda s: span[s][0])
    for s in tf.SECTIONS:
        off, length = span[s]
        pos = by_offset.index(s)
        if pos > 0 and rng.randrange(2):
            p = by_offset[pos - 1]
            v = off - span[p][0] + rng.randint(1, length)
            cases.append(
                Corruption(
                    f"{p}_length {v}, runs into {s}",
                    "section_overlap",
                    s,
                    (_set(f"{p}_length", v),),
                )
            )
            continue
        # Move s to start strictly inside another section t (after t's start, so
        # s sorts after t) while staying within the file.
        hosts = [
            (t, span[t][0] + 1, min(sum(span[t]) - 1, size - length))
            for t in tf.SECTIONS
            if t != s and span[t][0] + 1 <= min(sum(span[t]) - 1, size - length)
        ]
        t, lo, hi = rng.choice(hosts)
        v = rng.randint(lo, hi)
        cases.append(
            Corruption(
                f"{s}_offset {v}, inside {t}", "section_overlap", s, (_set(f"{s}_offset", v),)
            )
        )

    # entry_counts: every section with a counted length.
    for s in COUNTED:
        off, length = span[s]
        if s == "byte_table" or rng.randrange(2):
            v = length - rng.randint(1, min(length, 64))
            cases.append(
                Corruption(
                    f"{s}_length {v}, shorter by {length - v}",
                    "entry_counts",
                    s,
                    (_set(f"{s}_length", v),),
                    shortens=True,
                )
            )
        elif s in COUNT_FIELD:
            field = COUNT_FIELD[s]
            v = _other(rng, h[field], 32)
            cases.append(Corruption(f"{field} {v}", "entry_counts", s, (_set(field, v),)))
        else:
            old = int.from_bytes(real[off : off + 4], "little")
            v = _other(rng, old, 32)
            cases.append(
                Corruption(
                    f"{s} range_count {v}", "entry_counts", s, ((off, v.to_bytes(4, "little")),)
                )
            )
    return cases


def _composites(cases: list[Corruption], rng: random.Random) -> list[Corruption]:
    """Seeded pairs of corruptions for different checks: the earlier check is reported.

    The later corruption edits bytes only (no size change), touches none of the
    earlier one's bytes, and does not shorten a section an overlap depends on.
    """
    order = {c: i for i, c in enumerate(tf.READER_CHECKS)}
    pairs = [
        (a, b)
        for a in cases
        for b in cases
        if order[a.check] < order[b.check]
        and b.size is None
        and not (a.written() & b.written())
        and not (a.check == "section_overlap" and b.shortens)
    ]
    out = []
    for a, b in rng.sample(pairs, COMPOSITES):
        out.append(
            Corruption(f"{a.name} + {b.name}", a.check, a.section, a.edits + b.edits, a.size)
        )
    return out


def _reject(run: Run, path, case: Corruption) -> bool:
    """Open a corrupted copy; it must raise naming exactly the expected check and section."""
    label = f"corruption '{case.name}'"
    want = f"{case.check} ({case.section})" if case.section else case.check
    try:
        data = tf.open_tokenizer(path)
    except tf.TokenizerFormatError as e:
        got = f"{e.check} ({e.section})" if e.section else e.check
        return run.check(
            (e.check, e.section) == (case.check, case.section) and str(e).startswith(want),
            f"{label}: expected {want}, actual {got} ({e})",
        )
    except Exception as e:  # any other failure is a reader bug, not a rejection
        return run.check(False, f"{label}: expected {want}, actual {type(e).__name__}: {e}")
    return run.check(data is None, f"{label}: expected {want}, actual accepted (data returned)")


# Feature: m1-toolchain-conversion, Property 15: The Tokenizer_Reader rejects corrupted files by check and section  # noqa: E501
def property_15_corrupted_files(run: Run) -> None:
    """**Validates: Requirements 13.2, 13.6, 13.7**"""
    title = "Property 15: The Tokenizer_Reader rejects corrupted files by check and section"
    if not run.check(TOKENIZER.is_file(), f"{title}: Tokenizer_File {TOKENIZER} is missing"):
        return
    before = run.failures
    sha_before = _sha256(TOKENIZER)
    real = TOKENIZER.read_bytes()
    rng = random.Random(SEED)
    cases = _corruptions(real, rng)

    # Every check and every section it can affect has a case.
    want_pairs = {(c, None) for c in tf.READER_CHECKS[:4]}
    want_pairs |= {("section_bounds", s) for s in tf.SECTIONS}
    want_pairs |= {("section_overlap", s) for s in tf.SECTIONS}
    want_pairs |= {("entry_counts", s) for s in COUNTED}
    missing = want_pairs - {(c.check, c.section) for c in cases}
    run.check(not missing, f"{title}: no corrupted copy for {sorted(missing, key=str)}")
    cases += _composites(cases, rng)

    TMP_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=TMP_DIR, prefix="tokenizer-reader-") as tmp:
        tmp_dir = Path(tmp)
        baseline = tmp_dir / "baseline.bin"
        baseline.write_bytes(real)
        try:
            tf.open_tokenizer(baseline)
        except tf.TokenizerFormatError as e:
            run.check(False, f"{title}: unmodified copy rejected: {e}")
        baseline.unlink()
        rejected = 0
        for i, case in enumerate(cases):
            path = tmp_dir / f"case-{i:03d}.bin"
            path.write_bytes(case.image(real, rng))
            rejected += _reject(run, path, case)
            path.unlink()
    run.check(not tmp_dir.exists(), f"{title}: temp dir {tmp_dir} was not removed")
    sha_after = _sha256(TOKENIZER)
    run.check(
        sha_before == sha_after,
        f"{title}: real file changed: SHA-256 before {sha_before}, after {sha_after}",
    )
    if run.failures == before:
        print(
            f"ok {title} ({rejected} corrupted copies: {len(cases) - COMPOSITES} single,"
            f" {COMPOSITES} pairs reporting the earlier check; real file unchanged)",
            flush=True,
        )


# --- Property 21: in-process build determinism ------------------------------

# Run in a child interpreter with a different PYTHONHASHSEED, TZ and LC_ALL:
# argv = tokenizer.json, class sets JSON; prints the SHA-256 of the build.
_CHILD = """
import hashlib, json, sys
from pathlib import Path
from tools import tokenizer_format as tf
tok = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
sets = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
print(hashlib.sha256(tf.build(tok, sets)).hexdigest())
"""
CHILD_ENVS = (
    {"PYTHONHASHSEED": "0", "TZ": "UTC", "LC_ALL": "C"},
    {"PYTHONHASHSEED": "20241102", "TZ": "Pacific/Auckland", "LC_ALL": "C.UTF-8"},
)


def _first_diff(a: bytes, b: bytes) -> str:
    """Where two byte strings first differ, with both lengths and hashes."""
    n = next((i for i, (x, y) in enumerate(zip(a, b, strict=False)) if x != y), min(len(a), len(b)))
    return (
        f"first difference at byte {n}; lengths {len(a)} and {len(b)};"
        f" SHA-256 {hashlib.sha256(a).hexdigest()} and {hashlib.sha256(b).hexdigest()}"
    )


def _reordered(tok: dict, sets: dict[str, list[int]]) -> tuple[dict, dict[str, list[int]]]:
    """Fresh copies whose dict insertion order (and added_tokens order) is reversed.

    Merges keep their order: it is their rank, which is data, not iteration order.
    """
    tok2 = json.loads(json.dumps(tok))
    tok2 = dict(reversed(list(tok2.items())))
    model = tok2["model"]
    model["vocab"] = dict(reversed(list(model["vocab"].items())))
    tok2["model"] = dict(reversed(list(model.items())))
    tok2["added_tokens"] = list(reversed(tok2["added_tokens"]))
    return tok2, {k: list(sets[k]) for k in reversed(list(sets))}


def _build_in_env(tok: dict, sets: dict[str, list[int]]) -> bytes:
    """`build` with TZ and the locale changed in this process, then restored."""
    old_tz = os.environ.get("TZ")
    old_locale = locale.setlocale(locale.LC_ALL)
    try:
        os.environ["TZ"] = "Pacific/Auckland"
        time.tzset()
        locale.setlocale(locale.LC_ALL, "C.UTF-8")
        return tf.build(tok, sets)
    finally:
        if old_tz is None:
            os.environ.pop("TZ", None)
        else:
            os.environ["TZ"] = old_tz
        time.tzset()
        locale.setlocale(locale.LC_ALL, old_locale)


# Feature: m1-toolchain-conversion, Property 21: Conversion is deterministic
def property_21_build_deterministic(run: Run) -> None:
    """**Validates: Requirements 14.2, 14.3** (in-process part; 12.2 is the cross-process part).

    The class sets are measured once with `classprobe.measure` (the expensive
    step). `tokenizer_format.build` is then called repeatedly: twice on the same
    objects, once on reordered copies with TZ and locale changed, and once each
    in two child interpreters with different PYTHONHASHSEED, TZ and LC_ALL.
    Every result must equal the Tokenizer_File on disk byte for byte, and
    `build` must leave its inputs unchanged.
    """
    title = "Property 21: Conversion is deterministic (in-process part)"
    if not run.check(TOKENIZER.is_file(), f"{title}: Tokenizer_File {TOKENIZER} is missing"):
        return
    before = run.failures
    disk = TOKENIZER.read_bytes()
    tok = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))
    t0 = time.monotonic()
    sets = classprobe.measure(TOKENIZER_JSON)
    print(f"ok class sets measured once ({time.monotonic() - t0:.1f} s)", flush=True)
    tok_copy, sets_copy = json.loads(json.dumps(tok)), json.loads(json.dumps(sets))

    builds = {
        "build 1": tf.build(tok, sets),
        "build 2 (same objects)": tf.build(tok, sets),
    }
    run.check(tok == tok_copy, f"{title}: build changed its tokenizer_json argument")
    run.check(sets == sets_copy, f"{title}: build changed its class_sets argument")
    builds["build 3 (reordered dicts, TZ=Pacific/Auckland, LC_ALL=C.UTF-8)"] = _build_in_env(
        *_reordered(tok, sets)
    )
    for label, blob in builds.items():
        run.check(
            blob == disk, f"{title}: {label} differs from {TOKENIZER}: {_first_diff(blob, disk)}"
        )

    disk_sha = hashlib.sha256(disk).hexdigest()
    TMP_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=TMP_DIR, prefix="tokenizer-determinism-") as tmp:
        sets_path = Path(tmp) / "class-sets.json"
        sets_path.write_text(json.dumps(sets), encoding="utf-8")
        for extra in CHILD_ENVS:
            env = {**os.environ, **extra}
            label = "child build (" + ", ".join(f"{k}={v}" for k, v in extra.items()) + ")"
            proc = subprocess.run(
                [sys.executable, "-c", _CHILD, str(TOKENIZER_JSON), str(sets_path)],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            got = proc.stdout.strip()
            if run.check(
                proc.returncode == 0, f"{title}: {label} exited {proc.returncode}: {proc.stderr}"
            ):
                run.check(
                    got == disk_sha,
                    f"{title}: {label} SHA-256 {got}, file on disk {disk_sha}",
                )
    if run.failures == before:
        print(
            f"ok {title} ({len(builds)} in-process and {len(CHILD_ENVS)} child builds"
            f" equal {TOKENIZER.name}, SHA-256 {disk_sha}; inputs unchanged)",
            flush=True,
        )


def main() -> None:
    run = Run()
    property_8_reader_round_trip(run)
    property_15_corrupted_files(run)
    property_21_build_deterministic(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
