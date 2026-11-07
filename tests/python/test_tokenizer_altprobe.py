r"""Task 6.5 of M4: the Alternative_Probe_Test.

Encodes at least one dedicated probe per Pretokenizer_Regex alternative with
`build/tok-cli encode <tokenizer.bin> <in-bytes> <out-ids>` (which reads the
raw input bytes and writes the ids as little-endian int32) and with the
Reference_Tokenizer, and requires the id lists to be equal id for id and in
order. Each probe is labelled with the pretokenizer alternative it exercises,
so when a probe's id lists differ the failure message names the diverging
alternative. That localises a random Sweep_Test divergence to one of the seven
alternatives instead of leaving it as an opaque whole-string mismatch.

The seven alternatives of the Pretokenizer_Regex, with the probes that target
each (see the M4 design and task 6.1):

- alt 1 `(?i:'s|'t|'re|'ve|'m|'ll|'d)`  contraction (case-insensitive): "it's", "They'Ll"
- alt 2 `[^\r\n\p{L}\p{N}]?\p{L}+`       optional lead then letters:      "(hello"
- alt 3 `\p{N}{1,3}`                     one to three digits:             "12", "2024"
- alt 4 ` ?[^\s\p{L}\p{N}]+[\r\n]*`      optional space then punctuation:  "!!!", " ..."
- alt 5 `\s*[\r\n]+`             whitespace run ending in CR/LF:  "a  \n  b", "hello\r\nworld"
- alt 6 `\s+(?!\S)` (give-back)          trailing whitespace before text:  "   a", "a   b"
- alt 7 `\s+`                            a remaining whitespace run:       "a   ", "word    "

The Reference_Tokenizer (`tokenizers` 0.21.0 from the checkpoint
`tokenizer.json`, special-token splitting disabled) is authoritative. When the
COBOL ids disagree, the mismatch is reported (probe, alternative, expected
reference ids, COBOL ids) and the test fails; the expected ids are never
adjusted to make it pass.

**Validates: Requirements 11.5, 11.6**
"""

from __future__ import annotations

import json
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import Run, driver_name

from tools.convert_tokenizer import DEFAULT_OUT, DEFAULT_SOURCE

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI = REPO_ROOT / "build" / "tok-cli"
TOKENIZER = DEFAULT_OUT
TOKENIZER_JSON = DEFAULT_SOURCE  # the checkpoint tokenizer.json

# One or more dedicated probes per Pretokenizer_Regex alternative, in order 1..7.
# Each entry is (alternative-number, description, probe-string).
PROBES: list[tuple[int, str, str]] = [
    (1, "(?i:'s|'t|'re|'ve|'m|'ll|'d) contraction", "it's"),
    (1, "(?i:'s|'t|'re|'ve|'m|'ll|'d) contraction, mixed case", "They'Ll"),
    (2, "[^\\r\\n\\p{L}\\p{N}]?\\p{L}+ optional lead then letters", "(hello"),
    (3, "\\p{N}{1,3} one to three digits", "12"),
    (3, "\\p{N}{1,3} splits a four-digit run", "2024"),
    (4, "' ?[^\\s\\p{L}\\p{N}]+[\\r\\n]* punctuation run", "!!!"),
    (4, "' ?[^\\s\\p{L}\\p{N}]+[\\r\\n]* leading-space punctuation", " ..."),
    (5, "\\s*[\\r\\n]+ whitespace run ending in LF", "a  \n  b"),
    (5, "\\s*[\\r\\n]+ CR-LF between words", "hello\r\nworld"),
    (6, "\\s+(?!\\S) give-back before text", "   a"),
    (6, "\\s+(?!\\S) give-back between words", "a   b"),
    (7, "\\s+ trailing whitespace run", "a   "),
    (7, "\\s+ trailing whitespace after a word", "word    "),
]


def ensure_cli() -> None:
    """Build build/tok-cli if missing (make's rule has real deps, so this is cheap)."""
    if not CLI.exists():
        subprocess.run(["make", "build/tok-cli"], cwd=REPO_ROOT, check=True)


class Reference:
    """The checkpoint tokenizer with special-token splitting disabled.

    Dropping `added_tokens` and `post_processor` means the Special_Token
    literals flow through the pre-tokenizer and byte-level BPE like ordinary
    text, exactly as the COBOL encoder does; the result never contains a
    Special_Token id.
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


def check_probes(run: Run, ref: Reference, tmpdir: Path) -> None:
    """Every alternative has at least one probe; each probe's COBOL ids must
    equal the reference ids, and a mismatch names the diverging alternative."""
    covered = {alt for alt, _, _ in PROBES}
    run.check(
        covered == set(range(1, 8)),
        f"probes miss alternatives {sorted(set(range(1, 8)) - covered)}",
    )
    for alt, desc, text in PROBES:
        raw = text.encode("utf-8")
        label = f"alt {alt} [{desc}]"
        try:
            got = cobol_ids(raw, tmpdir)
        except RuntimeError as exc:
            run.check(False, f"{label}: {exc} (input {text!r})")
            continue
        want = ref.ids(text)
        run.check(
            got == want,
            f"{label}: COBOL ids != Reference_Tokenizer ids -- alternative {alt} diverged\n"
            f"  input    {text!r}\n"
            f"  expected {want}\n"
            f"  cobol    {got}",
        )


def main() -> None:
    ensure_cli()
    run = Run()
    ref = Reference()
    with tempfile.TemporaryDirectory(prefix="tok-altprobe-", dir=REPO_ROOT / "build") as tmp:
        check_probes(run, ref, Path(tmp))
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
