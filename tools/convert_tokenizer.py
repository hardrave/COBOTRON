"""Tokenizer_Converter: tokenizer.json -> models/cobotron/tokenizer.bin.

Usage: python -m tools.convert_tokenizer [--source PATH] [--out PATH]

1. Loads `tokenizer.json` and validates all of it before anything is written,
   collecting every problem:
   - the configuration (normalizer, pre-tokenizer steps, decoder, BPE model
     settings), printed as `<setting> expected <v> actual <v>`;
   - the vocabulary: ids exactly 0 to 127999, every character in the GPT-2
     byte table, no empty token, no two tokens with the same bytes, a
     single-byte token for each of the 256 byte values;
   - the added tokens: ids exactly 128000 to 128255, `special` true,
     `lstrip`/`rstrip`/`single_word`/`normalized` false, non-empty text, no
     text equal to a Regular_Token string, the five named texts;
   - the merges, in `"a b"` or `[a, b]` notation: two parts, both parts and
     their concatenation Regular_Tokens, no repeated pair, each problem with
     its zero-based position and text.
   Each problem is one `TOKENIZER: error: ...` line; then exit 1.
2. Measures the eleven character tables with `classprobe.measure`; the two
   probes of `e` and of `l` must agree.
3. `tokenizer_format.build`, a read-back through `tokenizer_format.parse`, and
   `atomic_output` onto the output path.
4. Prints `TOKENIZER: regular=... special=... sorted=... max_token_bytes=...
   merges=... regex_bytes=... bytes=... sha256=...` from the parsed data.

Exit status: 0 on success, 1 on a validation failure, 2 on a usage error,
128 + signal number when interrupted. See the "Tokenizer_Converter" design
section and Requirements 10, 11 and 12.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

from tools import byte_level, classprobe
from tools import constants as C
from tools import tokenizer_format as tf
from tools.atomic import Interrupted, UsageError, atomic_output, install_signal_cleanup
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT

PREFIX = "TOKENIZER"
DEFAULT_SOURCE = REPO_ROOT / CHECKPOINT_DIR / "tokenizer.json"
DEFAULT_OUT = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"

ABSENT = object()  # a setting missing from tokenizer.json

# (setting path, expected value). An int in a path indexes a list. `None` is
# JSON null; the settings in NULL_OR_ABSENT may also be missing.
EXPECTED_CONFIG: tuple[tuple[tuple, object], ...] = (
    (("normalizer",), None),
    (("pre_tokenizer", "type"), "Sequence"),
    (("pre_tokenizer", "pretokenizers", 0, "type"), "Split"),
    (("pre_tokenizer", "pretokenizers", 0, "pattern", "Regex"), tf.EXPECTED_PATTERN),
    (("pre_tokenizer", "pretokenizers", 0, "behavior"), "Isolated"),
    (("pre_tokenizer", "pretokenizers", 0, "invert"), False),
    (("pre_tokenizer", "pretokenizers", 1, "type"), "ByteLevel"),
    (("pre_tokenizer", "pretokenizers", 1, "add_prefix_space"), False),
    (("pre_tokenizer", "pretokenizers", 1, "use_regex"), False),
    (("decoder", "type"), "ByteLevel"),
    (("model", "type"), "BPE"),
    (("model", "ignore_merges"), True),
    (("model", "byte_fallback"), False),
    (("model", "dropout"), None),
    (("model", "unk_token"), None),
    (("model", "continuing_subword_prefix"), None),
    (("model", "end_of_word_suffix"), None),
)
NULL_OR_ABSENT = frozenset(
    {
        ("model", "dropout"),
        ("model", "unk_token"),
        ("model", "continuing_subword_prefix"),
        ("model", "end_of_word_suffix"),
    }
)
PRE_TOKENIZER_STEPS = 2

# Added-token flags and the value each must have.
ADDED_FLAGS = (
    ("special", True),
    ("lstrip", False),
    ("rstrip", False),
    ("single_word", False),
    ("normalized", False),
)


class JsonObject(dict):
    """A JSON object that remembers each key written more than once.

    A plain `json.loads` keeps only the last value of a repeated key. In
    `model.vocab` a repeated key is the only way two Regular_Tokens can have
    equal bytes (the GPT-2 table is one-to-one), so `duplicates` keeps
    (key, overwritten value) for each repeat, for `check_vocab` to report.
    """

    __slots__ = ("duplicates",)

    def __init__(self, pairs) -> None:
        super().__init__()
        self.duplicates: list[tuple[str, object]] = []
        for key, value in pairs:
            if key in self:
                self.duplicates.append((key, self[key]))
            self[key] = value


class ConvertError(Exception):
    """Validation failed; `lines` are the problems, one per line."""

    def __init__(self, lines: list[str]) -> None:
        super().__init__("; ".join(lines))
        self.lines = lines


def _show(value) -> str:
    """A setting value as JSON text (`null`, `true`, quoted strings), or `absent`."""
    if value is ABSENT:
        return "absent"
    try:
        return json.dumps(value, ensure_ascii=False)
    except (TypeError, ValueError):
        return repr(value)


def _same(a, b) -> bool:
    """Equal as JSON values: `True` differs from `1`, and types must match."""
    return type(a) is type(b) and a == b


def _lookup(obj, path: tuple):
    for key in path:
        if isinstance(key, int):
            if not isinstance(obj, list) or key >= len(obj):
                return ABSENT
        elif not isinstance(obj, dict) or key not in obj:
            return ABSENT
        obj = obj[key]
    return obj


def _setting_name(path: tuple) -> str:
    return "".join(f"[{k}]" if isinstance(k, int) else f".{k}" for k in path).lstrip(".")


# --- validation --------------------------------------------------------------


def check_config(tok: dict) -> list[str]:
    """Requirement 11 criterion 7: every setting that differs from the expected one."""
    problems = []
    steps = _lookup(tok, ("pre_tokenizer", "pretokenizers"))
    if isinstance(steps, list) and len(steps) != PRE_TOKENIZER_STEPS:
        problems.append(
            f"pre_tokenizer.pretokenizers count expected {PRE_TOKENIZER_STEPS} actual {len(steps)}"
        )
    for path, want in EXPECTED_CONFIG:
        got = _lookup(tok, path)
        if got is ABSENT and path in NULL_OR_ABSENT:
            continue
        if not _same(got, want):
            problems.append(f"{_setting_name(path)} expected {_show(want)} actual {_show(got)}")
    return problems


def _id_set_problems(ids: list, lo: int, hi: int, what: str) -> list[str]:
    """Each id that is outside lo..hi-1, repeated or missing."""
    problems, seen = [], set()
    for i in ids:
        if not _is_id(i) or not lo <= i < hi:
            problems.append(f"{what} id {_show(i)}: outside {lo} to {hi - 1}")
        elif i in seen:
            problems.append(f"{what} id {i}: used more than once")
        else:
            seen.add(i)
    problems.extend(f"{what} id {i}: missing" for i in range(lo, hi) if i not in seen)
    return problems


def _is_id(i) -> bool:
    return isinstance(i, int) and not isinstance(i, bool)


def check_vocab(model: dict) -> tuple[list[str], dict[str, int] | None]:
    """Requirement 10 criterion 7. Returns the problems and the string -> id map.

    The map is None when `model.vocab` is not an object at all; the checks that
    need it are then skipped instead of reporting every merge and added token.
    """
    vocab = model.get("vocab")
    if not isinstance(vocab, dict):
        return [f"model.vocab expected an object actual {_show(type(vocab).__name__)}"], None
    # A key written twice is two tokens with equal strings, hence equal bytes.
    entries = [*vocab.items(), *getattr(vocab, "duplicates", [])]
    problems = _id_set_problems([i for _, i in entries], 0, C.REGULAR_TOKENS, "vocab")
    by_bytes: dict[bytes, int] = {}
    for i, s in sorted((i, s) for s, i in entries if _is_id(i)):
        try:
            b = byte_level.decode(s)
        except ValueError as exc:
            problems.append(f"vocab id {i}: {exc}")
            continue
        if not b:
            problems.append(f"vocab id {i}: empty token")
        elif b in by_bytes:
            problems.append(f"vocab id {i}: bytes {b.hex()} equal those of id {by_bytes[b]}")
        else:
            by_bytes[b] = i
    for v in range(tf.BYTE_VALUES):
        if bytes([v]) not in by_bytes:
            problems.append(f"byte 0x{v:02x}: no single-byte Regular_Token")
    return problems, vocab


def check_added(tok: dict, vocab: dict[str, int]) -> list[str]:
    """Requirement 11 criterion 9 (and the texts of criterion 5)."""
    added = tok.get("added_tokens")
    if not isinstance(added, list) or not all(isinstance(t, dict) for t in added):
        return [f"added_tokens expected a list of objects actual {_show(added)[:60]}"]
    problems = _id_set_problems(
        [t.get("id", ABSENT) for t in added], C.REGULAR_TOKENS, C.VOCAB_SIZE, "added token"
    )
    for t in added:
        raw_id = t.get("id", ABSENT)
        i = _show(raw_id)
        for flag, want in ADDED_FLAGS:
            got = t.get(flag, ABSENT)
            if not _same(got, want):
                problems.append(
                    f"added token {i}: {flag} expected {_show(want)} actual {_show(got)}"
                )
        text = t.get("content", ABSENT)
        if not isinstance(text, str) or not text:
            problems.append(
                f"added token {i}: content expected non-empty text actual {_show(text)}"
            )
            continue
        if text in vocab:
            problems.append(
                f"added token {i}: content {_show(text)} equals Regular_Token {vocab[text]}"
            )
        want_text = C.SPECIAL_TEXTS.get(raw_id) if _is_id(raw_id) else None
        if want_text is not None and text != want_text:
            problems.append(
                f"added token {i}: content expected {_show(want_text)} actual {_show(text)}"
            )
    return problems


def check_merges(model: dict, vocab: dict[str, int]) -> list[str]:
    """Requirement 11 criterion 8: each bad merge with its position and text."""
    merges = model.get("merges")
    if not isinstance(merges, list):
        return [f"model.merges expected a list actual {_show(type(merges).__name__)}"]
    problems, first_seen = [], {}
    for pos, m in enumerate(merges):
        text = _show(m)
        try:
            a, b = tf.merge_parts(m) if isinstance(m, str | list) else (None, None)
        except ValueError:
            a = b = None
        if a is None:
            problems.append(f"merge {pos} {text}: does not have exactly two parts")
            continue
        bad = False
        for side, part in (("left", a), ("right", b)):
            if part not in vocab:
                problems.append(f"merge {pos} {text}: {side} part is not a Regular_Token")
                bad = True
        if a + b not in vocab:
            problems.append(f"merge {pos} {text}: concatenation is not a Regular_Token")
            bad = True
        if bad:
            continue
        pair = (vocab[a], vocab[b])
        if pair in first_seen:
            problems.append(f"merge {pos} {text}: pair repeats merge {first_seen[pair]}")
        else:
            first_seen[pair] = pos
    return problems


def validate(tok) -> None:
    """Every check of step 1; raises ConvertError listing all problems."""
    if not isinstance(tok, dict):
        raise ConvertError([f"tokenizer.json expected an object actual {_show(tok)[:60]}"])
    problems = check_config(tok)
    model = tok.get("model")
    if not isinstance(model, dict):
        problems.append(f"model expected an object actual {_show(model)[:60]}")
        raise ConvertError(problems)
    vocab_problems, vocab = check_vocab(model)
    problems += vocab_problems
    problems += check_added(tok, vocab or {})
    if vocab is not None:
        problems += check_merges(model, vocab)
    if problems:
        raise ConvertError(problems)


# --- conversion ----------------------------------------------------------------


def load(source: Path):
    try:
        return json.loads(source.read_text(encoding="utf-8"), object_pairs_hook=JsonObject)
    except OSError as exc:
        raise ConvertError([f"{source}: {exc.strerror or exc}"]) from None
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError) as exc:
        raise ConvertError([f"{source}: not valid JSON: {exc}"]) from None


def convert(source: Path, out: Path) -> str:
    tok = load(source)
    validate(tok)
    try:
        class_sets = classprobe.measure(source)
    except classprobe.PositionDisagreement as exc:
        raise ConvertError([str(exc)]) from None
    blob = tf.build(tok, class_sets)
    data = tf.parse(blob)  # read back with the Tokenizer_Reader before writing
    out.parent.mkdir(parents=True, exist_ok=True)
    with atomic_output(out) as f:
        f.write(blob)
    h = data.header
    return (
        f"{PREFIX}: regular={h['regular_count']} special={len(data.specials)} "
        f"sorted={len(data.sorted_index)} max_token_bytes={h['max_token_bytes']} "
        f"merges={h['merge_count']} regex_bytes={len(data.regex)} bytes={len(blob)} "
        f"sha256={hashlib.sha256(blob).hexdigest()}"
    )


def main(argv: list[str] | None = None) -> int:
    install_signal_cleanup()
    parser = argparse.ArgumentParser(
        prog="tools.convert_tokenizer", description=__doc__.split("\n")[0]
    )
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = parser.parse_args(argv)
    try:
        print(convert(args.source, args.out), flush=True)
    except ConvertError as exc:
        for line in exc.lines:
            print(f"{PREFIX}: error: {line}")
        return 1
    except UsageError as exc:
        print(f"{PREFIX}: error: {exc}")
        return exc.status
    except Interrupted as exc:
        print(f"{PREFIX}: interrupted by signal {exc.signum}", flush=True)
        return exc.exit_status
    except Exception as exc:  # one line, never a traceback
        print(f"{PREFIX}: error: {type(exc).__name__}: {exc}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
