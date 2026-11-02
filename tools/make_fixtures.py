"""Fixture_Generator: reference fixtures from Hugging Face (Requirements 16, 17).

`python -m tools.make_fixtures [--out-dir DIR] [--only acceptance|tokenizer] [--cases PATH]`

The acceptance part checks `model.safetensors`, `tokenizer.json` and
`tokenizer_config.json` against `checkpoint-lock.json` before torch is imported,
renders the Acceptance_Prompt with the Checkpoint chat template and the pinned
date, loads the model in float32 with eager attention on CPU, and generates the
answer greedily (lowest id on ties) until an id from `generation_config.json`
`eos_token_id`, at most 128 new tokens. `model.generate` must give the same ids.
It writes `acceptance.json` and prints
`FIXTURES: acceptance.json (<n> prompt ids, <m> answer ids)`.

The tokenizer part reads the hand-written case list `tools/tokenizer_cases.json`,
validates it, and records for each case the input hex, the pretokens, the ids
and the decoded text from the pinned `tokenizers` package loaded from the
Checkpoint `tokenizer.json`. It writes `tokenizer-cases.json` in the output
directory and prints `FIXTURES: tokenizer-cases.json (<k> cases)`.

Both fixtures go through `write_fixture`: an existing fixture whose content
differs is never overwritten (delete it first to regenerate on purpose).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

from tools import byte_level
from tools.atomic import Interrupted, UsageError, atomic_output, install_signal_cleanup
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT, LockError, load_lock, sha256_file
from tools.constants import BOS_ID, EOS_ID, GENERATION_EOS_IDS

PREFIX = "FIXTURES"
DEFAULT_OUT_DIR = REPO_ROOT / "tests" / "fixtures"
DEFAULT_CASES = REPO_ROOT / "tools" / "tokenizer_cases.json"
DEFAULT_CHECKPOINT = REPO_ROOT / CHECKPOINT_DIR
ACCEPTANCE_NAME = "acceptance.json"
TOKENIZER_NAME = "tokenizer-cases.json"

# Acceptance fixture settings (Requirement 16), used by `acceptance`.
PROMPT = "What is the capital of Poland?"
DATE_STRING = "26 Jul 2024"
TORCH_THREADS = 4
MAX_NEW_TOKENS = 128
ATTN = "eager"
# The Checkpoint files the Acceptance_Fixture depends on, checked against the lock.
ACCEPTANCE_FILES = ("model.safetensors", "tokenizer.json", "tokenizer_config.json")
GENERATION_PROMPT_TAIL = "<|start_header_id|>assistant<|end_header_id|>\n\n"

# Tokenizer case source rules (Requirement 17 criteria 1 and 8).
MIN_CASES = 20
MAX_CASES = 40
MAX_TEXT_BYTES = 1024
MIN_PER_CATEGORY = 2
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
POLISH_LETTERS = "ąćęłńóśźżĄĆĘŁŃÓŚŹŻ"
ZWJ = "\u200d"
TAB = "\t"
CRLF = "\r\n"
_FOUR_DIGITS = re.compile(r"[0-9]{4}")
# Apostrophe then a contraction suffix. Case-insensitive like the pre-tokenizer's
# contraction alternative, so `DON'T` counts.
_CONTRACTION = re.compile(r"'(?:s|t|re|ve|m|ll|d)", re.IGNORECASE | re.ASCII)


class FixtureError(Exception):
    """A refusal: every line is printed as `FIXTURES: error: <line>`, exit 1."""

    def __init__(self, lines: list[str] | str) -> None:
        self.lines = [lines] if isinstance(lines, str) else list(lines)
        super().__init__("; ".join(self.lines))


# --- serialization and writing -------------------------------------------------


def serialize(obj) -> bytes:
    """Canonical fixture bytes: sorted keys, two-space indent, UTF-8, one final newline."""
    return json.dumps(obj, sort_keys=True, indent=2, ensure_ascii=False).encode("utf-8") + b"\n"


def _same(a, b) -> bool:
    """Equal as JSON. Python's `==` is not enough: `False == 0` and `True == 1`."""
    return serialize(a) == serialize(b)


def _differing_fields(old, new) -> list[str]:
    """Field paths where `old` and `new` differ: top-level keys, `cases[<i>].<key>` in cases."""
    if not isinstance(old, dict) or not isinstance(new, dict):
        return ["(whole file)"]
    paths = []
    for key in sorted(set(old) | set(new)):
        a, b = old.get(key), new.get(key)
        if key not in old or key not in new:
            paths.append(key)
        elif key == "cases" and isinstance(a, list) and isinstance(b, list):
            for i in range(max(len(a), len(b))):
                if i >= len(a) or i >= len(b):
                    paths.append(f"cases[{i}]")
                elif not _same(a[i], b[i]):
                    if isinstance(a[i], dict) and isinstance(b[i], dict):
                        paths.extend(
                            f"cases[{i}].{k}"
                            for k in sorted(set(a[i]) | set(b[i]))
                            if k not in a[i] or k not in b[i] or not _same(a[i][k], b[i][k])
                        )
                    else:
                        paths.append(f"cases[{i}]")
        elif not _same(a, b):
            paths.append(key)
    return paths


def write_fixture(path: str | Path, content: bytes, label: str) -> None:
    """Write `content` to `path` unless an existing file there differs from it.

    If `path` exists and its parsed JSON differs from `content` (compared as
    JSON, so `false` differs from `0`), raise FixtureError naming the differing
    field paths; the file is not touched. Otherwise write through
    `atomic_output` (temporary file and rename), even when the content is
    identical. An existing file that is not valid JSON counts as different.
    """
    path = Path(path)
    if path.exists():
        new = json.loads(content)
        try:
            old = json.loads(path.read_bytes())
            differs = not _same(old, new)
        except ValueError:
            old, differs = None, True
        if differs:
            fields = ", ".join(_differing_fields(old, new))
            raise FixtureError(f"{label} differs in: {fields}")
    with atomic_output(path) as handle:
        handle.write(content)


# --- acceptance fixture (Requirement 16) ---------------------------------------


def check_lock(checkpoint: Path, lock=None) -> dict[str, str]:
    """SHA-256 of the three Acceptance_Files, each matching some Checkpoint_Lock source.

    Every mismatched file is reported with its expected and actual hashes
    (Requirement 16 criterion 9). Returns the hashes by file name.
    """
    try:
        lock = load_lock(lock)
    except LockError as exc:
        raise FixtureError(f"checkpoint-lock.json: {exc}") from None
    hashes, problems = {}, []
    for name in ACCEPTANCE_FILES:
        path = Path(checkpoint) / name
        if not path.is_file():
            problems.append(f"{name}: missing")
            continue
        actual = sha256_file(path)
        hashes[name] = actual
        expected = [source.sha256[name] for source in lock.sources]
        if actual not in expected:
            problems.append(f"{name}: expected {' or '.join(expected)}, actual {actual}")
    if problems:
        raise FixtureError(["checkpoint does not match checkpoint-lock.json", *problems])
    return hashes


def argmax_lowest(logits) -> int:
    """Index of the maximum of a 1-D tensor, the lowest index on ties.

    -0.0 and 0.0 compare equal and so tie. NaN has no place in the order (torch's
    max would return NaN and nothing would equal it), so NaN logits are refused.
    """
    if bool(logits.isnan().any()):
        raise FixtureError(f"logits contain NaN at index {int(logits.isnan().nonzero()[0])}")
    return int((logits == logits.max()).nonzero()[0])


def _generation_eos_ids(checkpoint: Path) -> list[int]:
    path = Path(checkpoint) / "generation_config.json"
    eos = json.loads(path.read_text(encoding="utf-8")).get("eos_token_id")
    if eos != list(GENERATION_EOS_IDS):
        raise FixtureError(
            f"generation_config.json eos_token_id is {eos!r}, expected {list(GENERATION_EOS_IDS)}"
        )
    return eos


def _check_prompt(text: str, ids: list[int], encoded: list[int]) -> None:
    """The prompt checks of Requirement 16 criteria 2 and 3, in design order."""
    if ids != encoded:
        raise FixtureError("check template_ids_equal_encode failed: chat template ids differ")
    if not ids or ids[0] != BOS_ID or ids.count(BOS_ID) != 1:
        raise FixtureError(f"check single_leading_bos failed: BOS {BOS_ID} must be first and once")
    if not text.endswith(GENERATION_PROMPT_TAIL) or text.endswith("\n\n\n"):
        raise FixtureError("check generation_prompt_tail failed: text does not end with header")
    if f"Today Date: {DATE_STRING}" not in text.splitlines():
        raise FixtureError(f"rendered prompt lacks the line 'Today Date: {DATE_STRING}'")


def acceptance(checkpoint: Path) -> dict:
    """The Acceptance_Fixture dict from float32 transformers greedy generation."""
    checkpoint = Path(checkpoint)
    hashes = check_lock(checkpoint)  # before torch is imported
    eos_ids = _generation_eos_ids(checkpoint)

    import tokenizers
    import torch
    import transformers

    torch.set_num_threads(TORCH_THREADS)
    torch.set_num_interop_threads(1)
    torch.use_deterministic_algorithms(True)

    tok = transformers.AutoTokenizer.from_pretrained(str(checkpoint))
    if not tok.chat_template:
        raise FixtureError("no chat template")
    messages = [{"role": "user", "content": PROMPT}]
    text = tok.apply_chat_template(
        messages, tokenize=False, add_generation_prompt=True, date_string=DATE_STRING
    )
    ids = list(
        tok.apply_chat_template(
            messages, tokenize=True, add_generation_prompt=True, date_string=DATE_STRING
        )
    )
    _check_prompt(text, ids, list(tok(text, add_special_tokens=False).input_ids))

    model = transformers.AutoModelForCausalLM.from_pretrained(
        str(checkpoint), torch_dtype=torch.float32, attn_implementation=ATTN
    ).eval()
    for name, param in model.named_parameters():
        if param.dtype != torch.float32:
            raise FixtureError(f"parameter {name} has dtype {param.dtype}, expected float32")

    plain = tokenizers.Tokenizer.from_file(str(checkpoint / "tokenizer.json"))
    generated: list[int] = []
    with torch.inference_mode():
        ids_tensor = torch.tensor([ids], dtype=torch.long)
        out = model(input_ids=ids_tensor, use_cache=True)
        while True:
            next_id = argmax_lowest(out.logits[0, -1])
            generated.append(next_id)
            if next_id in eos_ids:
                break
            if len(generated) >= MAX_NEW_TOKENS:
                answer = plain.decode(generated, skip_special_tokens=False)
                raise FixtureError(
                    f"no end-of-sequence id within {MAX_NEW_TOKENS} new tokens: {answer!r}"
                )
            out = model(
                input_ids=torch.tensor([[next_id]], dtype=torch.long),
                past_key_values=out.past_key_values,
                use_cache=True,
            )

        config = transformers.GenerationConfig(
            do_sample=False,
            max_new_tokens=MAX_NEW_TOKENS,
            eos_token_id=eos_ids,
            pad_token_id=EOS_ID,
        )
        reference = model.generate(
            ids_tensor, attention_mask=torch.ones_like(ids_tensor), generation_config=config
        )
    reference_ids = reference[0, len(ids) :].tolist()
    if reference_ids != generated:
        raise FixtureError(
            [
                "greedy loop differs from model.generate",
                f"loop:     {generated}",
                f"generate: {reference_ids}",
            ]
        )

    answer_ids = generated[:-1]
    return {
        "answer_ids": answer_ids,
        "answer_text": plain.decode(answer_ids, skip_special_tokens=False),
        "attention_implementation": ATTN,
        "checkpoint_sha256": hashes,
        "date_string": DATE_STRING,
        "max_new_tokens": MAX_NEW_TOKENS,
        "prompt": PROMPT,
        "prompt_id_count": len(ids),
        "prompt_ids": ids,
        "prompt_text": text,
        "stop_id": generated[-1],
        "torch_threads": TORCH_THREADS,
        "versions": {
            "tokenizers": tokenizers.__version__,
            "torch": torch.__version__,
            "transformers": transformers.__version__,
        },
    }


def _write_acceptance(checkpoint: Path, out_dir: Path) -> None:
    fixture = acceptance(checkpoint)
    write_fixture(out_dir / ACCEPTANCE_NAME, serialize(fixture), ACCEPTANCE_NAME)
    print(
        f"{PREFIX}: {ACCEPTANCE_NAME} ({fixture['prompt_id_count']} prompt ids, "
        f"{len(fixture['answer_ids'])} answer ids)",
        flush=True,
    )


# --- tokenizer fixture (Requirement 17) ----------------------------------------


def _load_cases(cases_path: Path) -> list:
    try:
        raw = json.loads(Path(cases_path).read_text(encoding="utf-8"))
    except OSError as exc:
        raise FixtureError(f"cannot read case list: {exc.strerror}") from None
    except ValueError as exc:
        raise FixtureError(f"case list is not valid JSON: {exc}") from None
    if not isinstance(raw, dict) or not isinstance(raw.get("cases"), list):
        raise FixtureError('case list must be an object with a "cases" list')
    return raw["cases"]


def validate_cases(cases: list, special_texts: list[str]) -> list[str]:
    """Every broken case-source rule, one line each with its case index or category."""
    problems = []
    if not MIN_CASES <= len(cases) <= MAX_CASES:
        problems.append(f"case count {len(cases)} is outside {MIN_CASES} to {MAX_CASES}")
    seen: dict[str, int] = {}
    by_category: dict[str, list[str]] = {c: [] for c in CATEGORIES}
    for i, case in enumerate(cases):
        if (
            not isinstance(case, dict)
            or set(case) != {"category", "text"}
            or not isinstance(case["category"], str)
            or not isinstance(case["text"], str)
        ):
            problems.append(f'case {i}: must have exactly a string "category" and "text"')
            continue
        category, text = case["category"], case["text"]
        if category not in by_category:
            problems.append(f"case {i}: unknown category {category!r}")
        if not text:
            problems.append(f"case {i}: empty text")
            continue
        try:
            size = len(text.encode("utf-8"))
        except UnicodeEncodeError:
            problems.append(f"case {i}: text is not valid UTF-8 (lone surrogate)")
            continue
        if size > MAX_TEXT_BYTES:
            problems.append(f"case {i}: text is {size} UTF-8 bytes, over {MAX_TEXT_BYTES}")
        if text in seen:
            problems.append(f"case {i}: duplicate text of case {seen[text]}")
        else:
            seen[text] = i
        if category not in by_category:
            continue
        by_category[category].append(text)
        if category == "polish" and not any(c in POLISH_LETTERS for c in text):
            problems.append(f"case {i}: polish text has none of {POLISH_LETTERS}")
        elif category == "numbers" and not _FOUR_DIGITS.search(text):
            problems.append(f"case {i}: numbers text has no run of 4 ASCII digits")
        elif category == "contractions" and not _CONTRACTION.search(text):
            problems.append(f"case {i}: contractions text has no contraction")
        elif category == "special-tokens" and not any(s in text for s in special_texts):
            problems.append(f"case {i}: special-tokens text has no Special_Token text")
    for category, texts in by_category.items():
        if len(texts) < MIN_PER_CATEGORY:
            problems.append(
                f"category {category}: {len(texts)} cases, needs at least {MIN_PER_CATEGORY}"
            )
    category_rules = (
        ("emoji", ZWJ, "U+200D"),
        ("whitespace", TAB, "U+0009"),
        ("whitespace", CRLF, "U+000D U+000A"),
    )
    for category, needle, name in category_rules:
        if by_category[category] and not any(needle in t for t in by_category[category]):
            problems.append(f"category {category}: no case contains {name}")
    return problems


def split_special(text: str, special_texts: list[str]) -> list[tuple[bool, str]]:
    """Split `text` at Special_Token occurrences, longest match first at each position.

    Returns (is_special, piece) pairs in order; empty segments are left out.
    """
    by_first: dict[str, list[str]] = {}
    for s in sorted(set(special_texts), key=len, reverse=True):
        by_first.setdefault(s[0], []).append(s)
    parts: list[tuple[bool, str]] = []
    start = pos = 0
    while pos < len(text):
        match = next((s for s in by_first.get(text[pos], ()) if text.startswith(s, pos)), None)
        if match is None:
            pos += 1
            continue
        if pos > start:
            parts.append((False, text[start:pos]))
        parts.append((True, match))
        pos = start = pos + len(match)
    if start < len(text):
        parts.append((False, text[start:]))
    return parts


def pretokens(tok, text: str, special_texts: list[str]) -> list[bytes]:
    """Token_Bytes of each pretoken: Special_Token occurrences whole, other segments
    through the full loaded pre-tokenizer, mapped back to bytes."""
    out = []
    for is_special, piece in split_special(text, special_texts):
        if is_special:
            out.append(piece.encode("utf-8"))
        else:
            out.extend(byte_level.decode(p) for p, _ in tok.pre_tokenizer.pre_tokenize_str(piece))
    return out


def tokenizer_cases(checkpoint: Path, cases_path: Path) -> dict:
    """The Tokenizer_Fixture dict for the case list at `cases_path`."""
    import tokenizers

    tokenizer_json = Path(checkpoint) / "tokenizer.json"
    cases = _load_cases(cases_path)
    tok = tokenizers.Tokenizer.from_file(str(tokenizer_json))
    special_texts = [t.content for t in tok.get_added_tokens_decoder().values()]
    problems = validate_cases(cases, special_texts)
    if problems:
        raise FixtureError(problems)
    records = []
    for i, case in enumerate(cases):
        text = case["text"]
        ids = tok.encode(text, add_special_tokens=False).ids
        decoded = tok.decode(ids, skip_special_tokens=False)
        has_special = any(s in text for s in special_texts)
        if not has_special and decoded.encode("utf-8") != text.encode("utf-8"):
            raise FixtureError(
                f"case {i}: decode differs from input: input "
                f"{text.encode('utf-8').hex()} decoded {decoded.encode('utf-8').hex()}"
            )
        records.append(
            {
                "index": i,
                "category": case["category"],
                "text": text,
                "text_hex": text.encode("utf-8").hex(),
                "pretokens_hex": [p.hex() for p in pretokens(tok, text, special_texts)],
                "ids": list(ids),
                "decoded": decoded,
            }
        )
    return {
        "tokenizer_sha256": sha256_file(tokenizer_json),
        "tokenizers_version": tokenizers.__version__,
        "cases": records,
    }


def _write_tokenizer(checkpoint: Path, cases_path: Path, out_dir: Path) -> None:
    fixture = tokenizer_cases(checkpoint, cases_path)
    write_fixture(out_dir / TOKENIZER_NAME, serialize(fixture), TOKENIZER_NAME)
    print(f"{PREFIX}: {TOKENIZER_NAME} ({len(fixture['cases'])} cases)", flush=True)


# --- entry point ---------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    install_signal_cleanup()
    parser = argparse.ArgumentParser(prog="tools.make_fixtures", description=__doc__.split("\n")[0])
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT_DIR)
    parser.add_argument("--only", choices=("acceptance", "tokenizer"))
    parser.add_argument("--cases", type=Path, default=DEFAULT_CASES)
    args = parser.parse_args(argv)
    try:
        args.out_dir.mkdir(parents=True, exist_ok=True)
        if args.only in (None, "acceptance"):
            _write_acceptance(DEFAULT_CHECKPOINT, args.out_dir)
        if args.only in (None, "tokenizer"):
            _write_tokenizer(DEFAULT_CHECKPOINT, args.cases, args.out_dir)
    except FixtureError as exc:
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
