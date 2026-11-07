"""Task 7.2 of M4, Property 2: decode is the left inverse of encode, byte for byte.

Two properties, both from Requirement 8 (decode turns ids back into the exact
stored bytes) and Requirement 12 (the committed fixtures round-trip):

  - Round trip (Requirements 8.1, 8.2, 8.4, 12.1): for a well-formed UTF-8
    string containing no Special_Token literal, drive `build/tok-cli encode`
    then feed the ids it wrote straight into `build/tok-cli decode`; the decoded
    bytes must equal the original input bytes exactly. The COBOL encoder only
    ever emits Regular_Token ids (Property 3), so decoding them must rebuild the
    input byte for byte.

  - Concatenation (Requirements 8.1, 8.2): for a single id and for a list of
    ids, the decoded output must equal the concatenation, in order and with no
    separator, of each id's stored Token_Bytes. The expected bytes come from
    the Tokenizer_File itself (`open_tokenizer(...).tokens`, indexed by id), so
    the test checks the COBOL decoder against the file's own tables; those
    tables are only read and never altered.

The I/O contract of the CLI (see the tok-cli header): `encode <tokenizer.bin>
<in-bytes> <out-ids>` reads raw bytes and writes little-endian int32 ids;
`decode <tokenizer.bin> <in-ids> <out-bytes>` reads little-endian int32 ids and
writes the raw decoded bytes. Because both sides use the same little-endian
int32 id file, the encode output file is handed to decode unchanged.

**Property 2: Decode is the left inverse of encode, byte for byte**
**Validates: Requirements 8.1, 8.2, 8.4, 12.1**
"""

from __future__ import annotations

import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import assume, given
from hypothesis import strategies as st

from tools.convert_tokenizer import DEFAULT_OUT
from tools.tokenizer_format import open_tokenizer

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI = REPO_ROOT / "build" / "tok-cli"
TOKENIZER = DEFAULT_OUT

# ids 0…127999 are Regular_Tokens, 128000…128255 are Special_Tokens; the Id
# table (and so TokenizerData.tokens) describes every id 0…128255.
VOCAB_SIZE = 128256

# Special_Token literals the generated round-trip text must not contain, so the
# property stays within "well-formed UTF-8 with no Special_Token literal".
SPECIAL_LITERALS = (
    "<|begin_of_text|>",
    "<|end_of_text|>",
    "<|start_header_id|>",
    "<|end_header_id|>",
    "<|eot_id|>",
    "<|eom_id|>",
    "<|python_tag|>",
    "<|finetune_right_pad_id|>",
)


def ensure_cli() -> None:
    """Build build/tok-cli if missing (make's rule has real deps, so this is cheap)."""
    if not CLI.exists():
        subprocess.run(["make", "build/tok-cli"], cwd=REPO_ROOT, check=True)


def _run_cli(subcmd: str, in_path: Path, out_path: Path) -> None:
    """Drive one tok-cli subcommand; raise on a non-zero exit."""
    if out_path.exists():
        out_path.unlink()
    proc = subprocess.run(
        [str(CLI), subcmd, str(TOKENIZER), str(in_path), str(out_path)],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"tok-cli {subcmd} exited {proc.returncode}: {proc.stdout}{proc.stderr}")


def encode_to_ids_file(raw: bytes, tmpdir: Path) -> Path:
    """Encode raw bytes; return the path to the little-endian int32 ids file."""
    in_path = tmpdir / "enc-in.bin"
    ids_path = tmpdir / "ids.bin"
    in_path.write_bytes(raw)
    _run_cli("encode", in_path, ids_path)
    return ids_path


def decode_ids_file(ids_path: Path, tmpdir: Path) -> bytes:
    """Decode a little-endian int32 ids file; return the raw decoded bytes."""
    out_path = tmpdir / "dec-out.bin"
    _run_cli("decode", ids_path, out_path)
    return out_path.read_bytes()


def decode_ids(ids: list[int], tmpdir: Path) -> bytes:
    """Write the ids as little-endian int32, decode them, return the raw bytes."""
    ids_path = tmpdir / "ids.bin"
    ids_path.write_bytes(struct.pack(f"<{len(ids)}i", *ids))
    return decode_ids_file(ids_path, tmpdir)


def _has_special_literal(text: str) -> bool:
    return any(lit in text for lit in SPECIAL_LITERALS)


# --- Property 2a: encode then decode rebuilds the input byte for byte --------


def property_2a_round_trip(run: Run, tmpdir: Path) -> bool:
    """For UTF-8 text with no Special_Token literal, decode(encode(text)) == text bytes."""
    title = "Property 2a: decode(encode(text)) equals the original bytes"

    # Feature: m4-tokenizer-chat-template, Property 2: decode is the left inverse of encode
    # **Validates: Requirements 8.1, 8.2, 8.4, 12.1**
    @PBT
    @given(st.text())
    def prop(text: str) -> None:
        assume(not _has_special_literal(text))
        raw = text.encode("utf-8")
        ids_path = encode_to_ids_file(raw, tmpdir)
        got = decode_ids_file(ids_path, tmpdir)
        assert got == raw, (
            f"round trip changed the bytes\n  input    {text!r} -> {raw!r}\n  decoded  {got!r}"
        )

    return run.property(prop, title)


# --- Property 2b: decode concatenates the ids' stored Token_Bytes ------------


def property_2b_concatenation(run: Run, tokens: tuple[bytes, ...], tmpdir: Path) -> bool:
    """Decoding an id list yields the ids' Token_Bytes concatenated, no separator."""
    title = "Property 2b: decode is the concatenation of each id's Token_Bytes"

    # A short list keeps the decoded bytes well under the CLI's 65536-byte
    # output capacity (any single token is far shorter than 1024 bytes).
    id_strategy = st.integers(min_value=0, max_value=VOCAB_SIZE - 1)

    # Feature: m4-tokenizer-chat-template, Property 2: decode is the left inverse of encode
    # **Validates: Requirements 8.1, 8.2**
    @PBT
    @given(st.lists(id_strategy, min_size=1, max_size=48))
    def prop(ids: list[int]) -> None:
        got = decode_ids(ids, tmpdir)
        want = b"".join(tokens[i] for i in ids)
        assert got == want, (
            f"decode is not the Token_Bytes concatenation\n"
            f"  ids      {ids}\n"
            f"  expected {want!r}\n"
            f"  decoded  {got!r}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_cli()
    run = Run()
    tokens = open_tokenizer(TOKENIZER).tokens
    run.check(len(tokens) == VOCAB_SIZE, f"file has {len(tokens)} ids, expected {VOCAB_SIZE}")
    with tempfile.TemporaryDirectory(prefix="tok-roundtrip-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_2a_round_trip(run, tmpdir)
        property_2b_concatenation(run, tokens, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
