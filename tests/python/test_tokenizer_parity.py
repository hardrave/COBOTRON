"""Task 6.3 of M4, Property 1: the COBOL encoder matches the Reference_Tokenizer.

Encodes every case of the Tokenizer_Cases_Fixture
(`tests/fixtures/tokenizer-cases.json`) two ways and requires the id lists to
be equal id for id and in order:

- with `build/tok-cli encode <tokenizer.bin> <in-bytes> <out-ids>`, which reads
  the raw input bytes and writes the ids as little-endian int32 (see the
  tok-cli header for its I/O contract);
- with the Reference_Tokenizer: `tokenizers` 0.21.0 loaded from the checkpoint
  `tokenizer.json` with special-token splitting disabled.

Special-token splitting is disabled by loading the checkpoint tokenizer with its
`added_tokens` and `post_processor` removed, so a Special_Token literal such as
`<|eot_id|>` is pre-tokenized and byte-level-BPE encoded as ordinary text rather
than extracted as a single special id. That is exactly what the COBOL encoder
does (Requirement 7: encoding text never emits a Special_Token id), so the two
`special-tokens` fixture cases are compared against this reference, not against
the committed `ids` field (which was built with special splitting on and so
holds special ids). For the 22 non-`special-tokens` cases the reference equals
the committed `ids`; the fixture is never altered either way.

The Reference_Tokenizer is authoritative. When the COBOL ids disagree, the
mismatch is reported (input, expected reference ids, COBOL ids) and the test
fails; the expected ids are never adjusted to make it pass. The Tokenizer_File
and the fixture are only read.

**Property 1: The COBOL encoder matches the Reference_Tokenizer**
**Validates: Requirements 5.1, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 6.1, 6.2,
6.3, 6.4, 6.6, 6.7, 6.8, 7.2, 7.3, 11.1, 11.6, 11.7**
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
FIXTURE = REPO_ROOT / "tests" / "fixtures" / "tokenizer-cases.json"


def ensure_cli() -> None:
    """Build build/tok-cli if missing (make's rule has real deps, so this is cheap)."""
    if not CLI.exists():
        subprocess.run(["make", "build/tok-cli"], cwd=REPO_ROOT, check=True)


class Reference:
    """The checkpoint tokenizer with special-token splitting disabled.

    Dropping `added_tokens` and `post_processor` means the AddedVocabulary no
    longer extracts the Special_Token literals during `encode`, so they flow
    through the pre-tokenizer and byte-level BPE like any other text, and
    `add_special_tokens=False` keeps the (removed) post-processor from adding
    any id. The result never contains a Special_Token id.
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


def check_cases(run: Run, ref: Reference, tmpdir: Path) -> None:
    """Each fixture case: COBOL ids must equal the reference ids, id for id, in order."""
    cases = json.loads(FIXTURE.read_text(encoding="utf-8"))["cases"]
    run.check(len(cases) == 24, f"fixture has {len(cases)} cases, expected 24")
    for case in cases:
        raw = bytes.fromhex(case["text_hex"])
        text = raw.decode("utf-8")
        label = f"case[{case['index']}] {case['category']}"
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
    with tempfile.TemporaryDirectory(prefix="tok-parity-", dir=REPO_ROOT / "build") as tmp:
        check_cases(run, ref, Path(tmp))
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
