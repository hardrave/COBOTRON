r"""Task 6.6 of M4, Property 1: a random sweep of COBOL vs Reference_Tokenizer.

Generates a fixed-seed set of random strings spanning ASCII, multi-byte UTF-8,
whitespace, digit runs and punctuation, and explicitly covering the cases the
pretokenizer alternatives are most likely to get wrong:

- mixed-case apostrophe contractions, including `'S`, `'Ll` and the long-s
  `'ſ` (U+017F), which the reference folds to `s` for the `(?i:'s|...)`
  alternative;
- CR / LF / CR-LF mixes with whitespace runs longer than four code points
  (alternatives 5, 6, 7 and the verified give-back);
- digit runs longer than three (`\p{N}{1,3}` must never take a fourth digit);
- Polish diacritics (`ł`, `ą`, `ż`, `ś`) and other multi-byte letters;
- multi-byte, multi-code-point emoji (ZWJ sequences, flags, skin-tone
  modifiers).

Each string is encoded two ways and the id lists must be equal id for id and in
order:

- with `build/tok-cli encode <tokenizer.bin> <in-bytes> <out-ids>`, which reads
  the raw input bytes and writes the ids as little-endian int32;
- with the Reference_Tokenizer: `tokenizers` 0.21.0 loaded from the checkpoint
  `tokenizer.json` with special-token splitting disabled (same construction as
  the fixture Parity_Test, task 6.3).

The number of random strings scales with the COBOTRON_PBT profile: the per-task
gate runs `fast` (50 strings, well under a minute); the checkpoint and the
milestone gate run `full` (>= 300 strings). The seed is fixed, so a `full` run
is reproducible.

The Reference_Tokenizer is authoritative. On a mismatch the input, the expected
reference ids and the COBOL ids are reported and the test fails; the expected
ids are never adjusted to make it pass. The Tokenizer_File is only read.

**Property 1: The COBOL encoder matches the Reference_Tokenizer**
**Validates: Requirements 11.2, 11.3, 11.4, 11.6, 11.7**
"""

from __future__ import annotations

import json
import random
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT_MAX_EXAMPLES, Run, driver_name

from tools.convert_tokenizer import DEFAULT_OUT, DEFAULT_SOURCE

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI = REPO_ROOT / "build" / "tok-cli"
TOKENIZER = DEFAULT_OUT
TOKENIZER_JSON = DEFAULT_SOURCE  # the checkpoint tokenizer.json

# Fixed seed so a run is reproducible; the string count scales with the
# COBOTRON_PBT profile (fast ~50, full >= 300). PBT_MAX_EXAMPLES is 50 only on
# the fast profile (harness.py), so it doubles as the profile marker here.
SEED = 0x53574545  # "SWEE"
FAST = PBT_MAX_EXAMPLES == 50
SWEEP_COUNT = 50 if FAST else 350

LONG_S = "\u017f"  # ſ, which the reference case-folds to 's' for contractions

# --- fragment pools the random strings are assembled from -------------------

ASCII_WORDS = (
    "the",
    "quick",
    "Brown",
    "fox",
    "JUMPS",
    "over",
    "Lazy",
    "dog",
    "Hello",
    "world",
    "capital",
    "Poland",
    "it",
    "They",
    "we",
    "She",
    "cannot",
    "wonT",
)

# Mixed-case contractions, including the explicitly required 'S, 'Ll and 'ſ.
CONTRACTIONS = (
    "'s",
    "'S",
    "'t",
    "'T",
    "'re",
    "'Re",
    "'ve",
    "'vE",
    "'m",
    "'M",
    "'ll",
    "'Ll",
    "'LL",
    "'d",
    "'D",
    "'" + LONG_S,
)

# CR / LF / CR-LF mixes, several with whitespace runs longer than four code points.
WS_RUNS = (
    " ",
    "  ",
    "   ",
    "     ",
    "       ",
    "\n",
    "\r\n",
    "\n\n",
    "\r\n\r\n",
    "  \n  ",
    "   \r\n   ",
    " \r \n \r\n ",
    "\t\t  \n\n",
    "\r\n\r\n\r\n\r\n",
    "      \n",
)

PUNCT = tuple('!?.,;:()[]{}"-_/@#$%&*+=<>|~`^\\')

# Polish diacritics plus a few other multi-byte letters.
MULTIBYTE_LETTERS = "łążśćńóęźŁĄŻŚĆŃÓĘŹßüöäéèçαβγ日本語"

# Multi-byte, multi-code-point emoji: ZWJ family, flag, skin-tone, keycap.
EMOJI = (
    "😀",
    "🙂",
    "🔥",
    "🎉",
    "🇵🇱",
    "🇩🇪",
    "👍🏽",
    "✋🏿",
    "👨\u200d👩\u200d👧\u200d👦",
    "👩\u200d💻",
    "1\ufe0f\u20e3",
)

# Explicit cases that must always be present regardless of the profile. These
# nail the required coverage (R11.3, R11.4): mixed-case contractions including
# the long-s, CR/LF/CR-LF runs longer than four code points, digit runs longer
# than three, Polish diacritics and multi-code-point emoji.
REQUIRED = (
    "it's",
    "It'S",
    "They'Ll",
    "they'LL done",
    "he'" + LONG_S,  # 'ſ folds to 's
    "best'" + LONG_S + " thing",
    "can't won't shouldn'T",
    "a  \n  b",
    "hello\r\nworld",
    "line1\r\n\r\n\r\nline2",
    "x     \r\n     y",
    "     \n\n\n     end",
    "tab\t\t\t\t\tstop",
    "number 12345 and 2024999",
    "00000001 999999999",
    "Gdańsk Wrocław Łódź",
    "zażółć gęślą jaźń",
    "ŚŁĄŻ mixed ćńóę",
    "emoji 👨\u200d👩\u200d👧\u200d👦 family",
    "flag 🇵🇱 skin 👍🏽 keycap 1\ufe0f\u20e3",
    "mix łąka's 123 🔥 'Ll\r\n",
    "pure\r\rcarriage\rreturns",
)


def _fragment(rng: random.Random) -> str:
    """One random fragment drawn from a category."""
    kind = rng.randint(0, 6)
    if kind == 0:
        word = rng.choice(ASCII_WORDS)
        if rng.random() < 0.5:
            word += rng.choice(CONTRACTIONS)
        return word
    if kind == 1:
        return str(rng.randint(0, 10 ** rng.randint(1, 9) - 1))
    if kind == 2:
        return rng.choice(WS_RUNS)
    if kind == 3:
        return "".join(rng.choice(PUNCT) for _ in range(rng.randint(1, 4)))
    if kind == 4:
        return "".join(rng.choice(MULTIBYTE_LETTERS) for _ in range(rng.randint(1, 6)))
    if kind == 5:
        return rng.choice(EMOJI)
    return rng.choice(CONTRACTIONS)


def _random_string(rng: random.Random) -> str:
    """Assemble a non-empty random string from several fragments."""
    text = ""
    while not text:
        text = "".join(_fragment(rng) for _ in range(rng.randint(1, 6)))
    return text


def sweep_strings() -> list[str]:
    """The fixed REQUIRED cases followed by fixed-seed random strings up to SWEEP_COUNT."""
    rng = random.Random(SEED)
    strings = list(REQUIRED)
    while len(strings) < SWEEP_COUNT:
        strings.append(_random_string(rng))
    return strings


def ensure_cli() -> None:
    """Build build/tok-cli if missing (make's rule has real deps, so this is cheap)."""
    if not CLI.exists():
        subprocess.run(["make", "build/tok-cli"], cwd=REPO_ROOT, check=True)


class Reference:
    """The checkpoint tokenizer with special-token splitting disabled.

    Dropping `added_tokens` and `post_processor` means a Special_Token literal
    flows through the pre-tokenizer and byte-level BPE like ordinary text, which
    is what the COBOL encoder does (Requirement 7). Identical construction to
    the fixture Parity_Test (task 6.3).
    """

    def __init__(self) -> None:
        from tokenizers import Tokenizer

        raw = json.loads(TOKENIZER_JSON.read_text(encoding="utf-8"))
        raw["added_tokens"] = []
        raw["post_processor"] = None
        self._tok = Tokenizer.from_str(json.dumps(raw))

    def ids(self, text: str) -> list[int]:
        return list(self._tok.encode(text, add_special_tokens=False).ids)


def cobol_ids(raw: bytes, tmpdir: Path) -> list[int]:
    """Drive `tok-cli encode`; return the ids it wrote as little-endian int32."""
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(raw)
    if out_path.exists():
        out_path.unlink()
    proc = subprocess.run(
        [str(CLI), "encode", str(TOKENIZER), str(in_path), str(out_path)],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"tok-cli encode exited {proc.returncode}: {proc.stdout}{proc.stderr}")
    data = out_path.read_bytes()
    if len(data) % 4 != 0:
        raise RuntimeError(f"tok-cli wrote {len(data)} bytes, not a whole number of int32 ids")
    return list(struct.unpack(f"<{len(data) // 4}i", data))


def check_sweep(run: Run, ref: Reference, tmpdir: Path) -> None:
    """Each swept string: COBOL ids must equal the reference ids, id for id, in order."""
    strings = sweep_strings()
    run.check(
        len(strings) >= (300 if not FAST else 50),
        f"sweep produced {len(strings)} strings, expected >= {'300' if not FAST else '50'}",
    )
    for i, text in enumerate(strings):
        raw = text.encode("utf-8")
        label = f"sweep[{i}]"
        try:
            got = cobol_ids(raw, tmpdir)
        except RuntimeError as exc:
            run.check(False, f"{label}: {exc} (input {text!r})")
            continue
        want = ref.ids(text)
        run.check(
            got == want,
            f"{label}: COBOL ids != Reference_Tokenizer ids\n"
            f"  input    {text!r}\n"
            f"  expected {want}\n"
            f"  cobol    {got}",
        )


def main() -> None:
    ensure_cli()
    run = Run()
    ref = Reference()
    with tempfile.TemporaryDirectory(prefix="tok-sweep-", dir=REPO_ROOT / "build") as tmp:
        check_sweep(run, ref, Path(tmp))
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
