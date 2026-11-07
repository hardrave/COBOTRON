"""Property 3 of M4: encoding text never emits a Special_Token id.

Drives `build/tok-cli encode <tokenizer.bin> <in-bytes> <out-ids>`, which reads
the raw input bytes and writes the ids as little-endian int32 (see the tok-cli
header and task 6.2 for the I/O contract), over random UTF-8 strings that
interleave ordinary text with Special_Token literals such as `<|eot_id|>` and
`<|begin_of_text|>`.

Two properties, both from Requirement 7 (encoding user text must never let a
special id into the prompt):

  - Every id the COBOL encoder emits for any such string lies in the
    Regular_Token range 0…127999 and none lies in the Special_Token range
    128000…128255 (Requirements 7.1, 7.2).
  - A Special_Token literal on its own encodes to exactly the ids the
    Reference_Tokenizer produces with special-token splitting disabled, i.e.
    the literal flows through the pre-tokenizer and byte-level BPE as ordinary
    text rather than being extracted as a single special id (Requirements 7.2,
    7.3).

Special-token splitting is disabled on the reference by loading the checkpoint
`tokenizer.json` with its `added_tokens` and `post_processor` removed and
encoding with `add_special_tokens=False`, exactly as the Parity_Test does; that
is what the COBOL encoder does by construction. The Reference_Tokenizer is
authoritative: when the COBOL ids disagree, the reference is right and the test
fails; the reference ids are never adjusted. The Tokenizer_File is only read.

**Property 3: Encoding text never emits a Special_Token id**
**Validates: Requirements 7.1, 7.2, 7.3**
"""

from __future__ import annotations

import json
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.convert_tokenizer import DEFAULT_OUT, DEFAULT_SOURCE

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI = REPO_ROOT / "build" / "tok-cli"
TOKENIZER = DEFAULT_OUT
TOKENIZER_JSON = DEFAULT_SOURCE  # the checkpoint tokenizer.json

# The Regular_Token / Special_Token split from the tokenizer format: ids
# 0…127999 are Regular_Tokens, 128000…128255 are Special_Tokens.
REGULAR_MAX = 127999
SPECIAL_MIN = 128000
SPECIAL_MAX = 128255

# Special_Token literals the user might type; encoding them must never yield a
# Special_Token id. These are the Llama 3 control-token texts.
SPECIAL_LITERALS = [
    "<|begin_of_text|>",
    "<|end_of_text|>",
    "<|start_header_id|>",
    "<|end_header_id|>",
    "<|eot_id|>",
    "<|eom_id|>",
    "<|python_tag|>",
    "<|finetune_right_pad_id|>",
]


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


# --- Property 3a: no id is ever a Special_Token id ---------------------------

# Ordinary text segments: valid UTF-8 (hypothesis `st.text()` excludes
# surrogates), kept short so interleaved strings stay well under the encoder's
# input bound. The segment strategy is either a random text run or one of the
# Special_Token literals, so a generated string interleaves literals with text.
_TEXT_RUN = st.text(max_size=12)
_SEGMENT = st.one_of(_TEXT_RUN, st.sampled_from(SPECIAL_LITERALS))


def property_3a_no_special_id(run: Run, ref: Reference, tmpdir: Path) -> bool:
    """Every emitted id is a Regular_Token id; none is a Special_Token id."""
    title = "Property 3a: encoding text emits only Regular_Token ids"

    # Feature: m4-tokenizer-chat-template, Property 3: no Special_Token id from text
    # **Validates: Requirements 7.1, 7.2**
    @PBT
    @given(st.lists(_SEGMENT, min_size=1, max_size=8))
    def prop(segments: list[str]) -> None:
        text = "".join(segments)
        raw = text.encode("utf-8")
        got = cobol_ids(raw, tmpdir)
        offenders = [i for i in got if not (0 <= i <= REGULAR_MAX)]
        assert not offenders, (
            f"text={text!r}: ids outside 0…{REGULAR_MAX}: {offenders} "
            f"(special range {SPECIAL_MIN}…{SPECIAL_MAX})"
        )
        # And it must still match the reference with special splitting disabled.
        want = ref.ids(text)
        assert got == want, f"text={text!r}: COBOL ids {got} != reference ids {want}"

    return run.property(prop, title)


# --- Property 3b: a Special_Token literal encodes as its byte ids -------------


def property_3b_literal_as_regular(run: Run, ref: Reference, tmpdir: Path) -> bool:
    """Property 3b: a Special_Token literal encodes to its Regular_Token ids."""
    for literal in SPECIAL_LITERALS:
        raw = literal.encode("utf-8")
        try:
            got = cobol_ids(raw, tmpdir)
        except RuntimeError as exc:
            run.check(False, f"literal {literal!r}: {exc}")
            continue
        want = ref.ids(literal)
        in_regular = all(0 <= i <= REGULAR_MAX for i in got)
        run.check(
            got == want and in_regular,
            f"literal {literal!r}: COBOL ids {got} != reference ids {want} "
            f"(or an id is outside 0…{REGULAR_MAX})",
        )
    return run.failures == 0


def main() -> None:
    ensure_cli()
    run = Run()
    ref = Reference()
    with tempfile.TemporaryDirectory(prefix="tok-nospecial-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_3a_no_special_id(run, ref, tmpdir)
        property_3b_literal_as_regular(run, ref, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
