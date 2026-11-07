"""Broken_File_Generator: ten defect Tokenizer_Files under build/broken-tok/.

Each file is derived from one valid Tokenizer_File (default
`models/cobotron/tokenizer.bin`) and differs from it by exactly one defect. The
defect violates its target Validation_Check's precondition while leaving every
earlier check in the fixed order satisfiable, so the Tokenizer_Reader stops at
exactly the intended check. There are nine files, one per check
`magic`...`class_tables`, plus one `truncated` file cut below the 512-byte
header -- ten files in all.

The fixed check order is the seven frozen M1 `READER_CHECKS`
(`magic`, `format_version`, `header_size`, `file_size`, `section_bounds`,
`section_overlap`, `entry_counts`) followed by the two opt-in
`COBOL_EXTRA_CHECKS` the COBOL reader adds (`sorted_index_order`,
`class_tables`). The first seven are confirmed through `open_tokenizer`; the
last two through `verify_cobol_checks` on the parsed, otherwise-valid file.

The tokenizer file is under 8 MB, so each defect file is a full copy with one
field or table entry changed (tens of MB total); the refusal test deletes them
afterward. The committed `models/` file is never modified or overwritten.

After writing each file the generator reopens it through the additive path and
asserts the raised `TokenizerFormatError.check` equals the intended target,
erroring out otherwise. There is no randomness, so two runs from the same input
produce byte-identical files.

Usage: python -m tools.break_tokenizer [INPUT] [OUT_DIR]
"""

from __future__ import annotations

import os
import struct
import sys

from tools import tokenizer_format as tf

DEFAULT_INPUT = "models/cobotron/tokenizer.bin"
DEFAULT_OUT = "build/broken-tok"

# Byte offset of each header field, by name (read from the frozen HEADER_FIELDS
# table so the section-offset fields stay in sync with the format).
_FIELD_OFFSET = {f.name: f.offset for f in tf.HEADER_FIELDS}

# Header field offsets (from tf.HEADER_FIELDS), named for the defects below.
_OFF_MAGIC = 0
_OFF_FORMAT_VERSION = 8
_OFF_HEADER_SIZE = 16
_OFF_FILE_SIZE = 24
_OFF_REGULAR_COUNT = 44

# A truncation to 256 bytes keeps a correct magic (bytes 0..7), format_version
# (8..11) and the header_size field (512 at 16..23), but the file is shorter
# than the 512-byte header, so `header_size` is the first check whose required
# bytes fall past the file length.
TRUNCATE_LEN = 256
TRUNCATED_CHECK = "header_size"


# --- one function per defect; each mutates the whole-file bytearray in place --


def _d_magic(buf: bytearray, data: tf.TokenizerData) -> None:
    buf[_OFF_MAGIC] ^= 0xFF  # bytes 0..7 no longer match COBOTTOK


def _d_format_version(buf: bytearray, data: tf.TokenizerData) -> None:
    struct.pack_into("<I", buf, _OFF_FORMAT_VERSION, 2)  # expected 1


def _d_header_size(buf: bytearray, data: tf.TokenizerData) -> None:
    struct.pack_into("<Q", buf, _OFF_HEADER_SIZE, 256)  # expected 512


def _d_file_size(buf: bytearray, data: tf.TokenizerData) -> None:
    actual = data.header["file_size"]  # equals the real size of a valid file
    struct.pack_into("<Q", buf, _OFF_FILE_SIZE, actual + 64)  # field != actual


def _d_section_bounds(buf: bytearray, data: tf.TokenizerData) -> None:
    # Point the last section (contraction_v) at file_size: still >= header_size,
    # but its end now runs past the end of the file. Only this section's bounds
    # break; the file_size field stays correct so check 4 still passes.
    last = tf.SECTIONS[-1]
    off_field = _FIELD_OFFSET[f"{last}_offset"]
    struct.pack_into("<Q", buf, off_field, data.header["file_size"])


def _d_section_overlap(buf: bytearray, data: tf.TokenizerData) -> None:
    # Move sorted_index to start at id_table's offset: both stay within bounds
    # (sorted_index is far shorter than id_table), but the two sections now
    # share bytes, so the non-overlap rule breaks at sorted_index.
    id_off = data.sections["id_table"][0]
    off_field = _FIELD_OFFSET["sorted_index_offset"]
    struct.pack_into("<Q", buf, off_field, id_off)


def _d_entry_counts(buf: bytearray, data: tf.TokenizerData) -> None:
    struct.pack_into("<I", buf, _OFF_REGULAR_COUNT, 127999)  # expected 128000


def _d_sorted_index_order(buf: bytearray, data: tf.TokenizerData) -> None:
    # Swap the first two Sorted_Index entries. A valid index is strictly
    # increasing, so after the swap the pair at position 1 is out of order.
    off = data.sections["sorted_index"][0]
    a = buf[off : off + tf.SORTED_ENTRY_SIZE]
    b = buf[off + tf.SORTED_ENTRY_SIZE : off + 2 * tf.SORTED_ENTRY_SIZE]
    buf[off : off + tf.SORTED_ENTRY_SIZE] = b
    buf[off + tf.SORTED_ENTRY_SIZE : off + 2 * tf.SORTED_ENTRY_SIZE] = a


def _d_class_tables(buf: bytearray, data: tf.TokenizerData) -> None:
    # Make class_letter's first range have start > end. The range_count and the
    # section length are untouched, so entry_counts still passes; only the
    # class_tables start<=end rule breaks.
    off = data.sections["class_letter"][0] + tf.CLASS_HEAD_SIZE
    end = struct.unpack_from("<I", buf, off + 4)[0]
    struct.pack_into("<I", buf, off, end + 1)  # start now exceeds end


# Defects in the fixed check order. Each target is a name in tf.READER_CHECKS or
# tf.COBOL_EXTRA_CHECKS; the `truncated` file is appended separately.
DEFECTS: tuple[tuple[str, object], ...] = (
    ("magic", _d_magic),
    ("format_version", _d_format_version),
    ("header_size", _d_header_size),
    ("file_size", _d_file_size),
    ("section_bounds", _d_section_bounds),
    ("section_overlap", _d_section_overlap),
    ("entry_counts", _d_entry_counts),
    ("sorted_index_order", _d_sorted_index_order),
    ("class_tables", _d_class_tables),
)


def _confirm(out_path: str, intended: str) -> None:
    """Reopen through the additive path; require rejection naming `intended`.

    A defect targeting one of the seven frozen checks is caught by
    `open_tokenizer`; a `sorted_index_order`/`class_tables` defect passes
    `open_tokenizer` and is caught by `verify_cobol_checks` on the parsed data.
    """
    if intended in tf.COBOL_EXTRA_CHECKS:
        try:
            data = tf.open_tokenizer(out_path)
        except tf.TokenizerFormatError as e:
            raise SystemExit(
                f"BREAK-TOKENIZER: {out_path} failed the frozen check {e.check!r} "
                f"before reaching the intended {intended!r}"
            ) from None
        try:
            tf.verify_cobol_checks(data)
        except tf.TokenizerFormatError as e:
            if e.check != intended:
                raise SystemExit(
                    f"BREAK-TOKENIZER: {out_path} failed {e.check!r}, intended {intended!r}"
                ) from None
            return
        raise SystemExit(
            f"BREAK-TOKENIZER: {out_path} was accepted, intended it to fail {intended!r}"
        )

    try:
        tf.open_tokenizer(out_path)
    except tf.TokenizerFormatError as e:
        if e.check != intended:
            raise SystemExit(
                f"BREAK-TOKENIZER: {out_path} failed {e.check!r}, intended {intended!r}"
            ) from None
        return
    raise SystemExit(f"BREAK-TOKENIZER: {out_path} was accepted, intended it to fail {intended!r}")


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    path = argv[0] if len(argv) >= 1 else DEFAULT_INPUT
    out_dir = argv[1] if len(argv) >= 2 else DEFAULT_OUT

    # Input precondition: a readable Tokenizer_File that passes the seven frozen
    # checks (open_tokenizer) and then the two opt-in checks (verify_cobol_checks).
    # On failure write nothing and exit non-zero naming the unmet precondition
    # (R14.5); the committed models/ file is never touched.
    try:
        data = tf.open_tokenizer(path)
        tf.verify_cobol_checks(data)
    except tf.TokenizerFormatError as e:
        print(
            f"BREAK-TOKENIZER: input {path} does not satisfy the {e.check!r} "
            f"precondition: {e.detail}",
            file=sys.stderr,
        )
        return 1
    except OSError as e:
        print(f"BREAK-TOKENIZER: cannot read input {path}: {e}", file=sys.stderr)
        return 1

    with open(path, "rb") as f:
        valid = f.read()

    os.makedirs(out_dir, exist_ok=True)

    count = 0
    for name, fn in DEFECTS:
        buf = bytearray(valid)
        fn(buf, data)
        out_path = os.path.join(out_dir, name + ".bin")
        with open(out_path, "wb") as f:
            f.write(buf)
        _confirm(out_path, name)
        count += 1

    # The truncated file: a short prefix of the valid bytes, cut below 512.
    out_path = os.path.join(out_dir, "truncated.bin")
    with open(out_path, "wb") as f:
        f.write(valid[:TRUNCATE_LEN])
    _confirm(out_path, TRUNCATED_CHECK)
    count += 1

    print(f"BREAK-TOKENIZER: {count} self-confirmed defect files in {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
