"""Broken_File_Generator: 15 sparse defect Weight_Files under build/broken/.

Each file is derived from one valid Weight_File (default
`models/cobotron/weights.bin`) and differs from it by exactly one defect. The
defect violates its target Validation_Check's precondition while leaving every
earlier check satisfiable, so the Weight_Reader (`tools.weight_format.open_weights`)
stops at exactly the intended check. There are 14 files, one per header-and-
directory check `magic`...`bounds`, plus one `truncated` file cut below the
19,200-byte header-and-directory region.

Every output is a sparse file: only the real header-and-directory bytes (plus any
byte a defect must set) are written, the 4.9 GB payload is a file hole, so the 15
files together occupy kilobytes. The committed `models/` file is never modified.

Because the `header_checksum` check sits before the directory checks, any in-range
defect that is not itself the `header_checksum` target recomputes and rewrites the
Header_Checksum so the file reaches and fails exactly its intended check.

After writing each file the generator reopens it with
`open_weights(..., verify_payload=False)` and asserts the raised
`WeightFormatError.check` equals the intended target, erroring out otherwise.

Usage: python -m tools.break_weights [INPUT] [OUT_DIR]
"""

from __future__ import annotations

import os
import struct
import sys

from tools import weight_format as wf

DEFAULT_INPUT = "models/cobotron/weights.bin"
DEFAULT_OUT = "build/broken"

# 512 header bytes + 146 x 128 directory bytes = 19,200.
PREFIX_LEN = wf.HEADER_SIZE + len(wf.M1_LAYOUT.entries) * wf.DIR_ENTRY_SIZE
LAST_INDEX = len(wf.M1_LAYOUT.entries) - 1  # 145

# A truncation to 256 bytes keeps a correct magic (8 bytes) and format_version
# (12 bytes) but is shorter than the 512-byte header, so `header_size` is the
# first check whose required bytes fall past the file length.
TRUNCATE_LEN = 256
TRUNCATED_CHECK = "header_size"


def _entry_off(i: int) -> int:
    """File offset of directory entry i (relative to the start of the file)."""
    return wf.HEADER_SIZE + i * wf.DIR_ENTRY_SIZE


# --- one function per defect; each mutates the 19,200-byte prefix in place and
# --- returns the output file size (the field defect lies about its own size).


def _d_magic(p: bytearray, F: int) -> int:
    p[0] ^= 0xFF  # 'C' -> a non-magic byte; bytes 0..7 no longer match COBOTWGT
    return F


def _d_format_version(p: bytearray, F: int) -> int:
    struct.pack_into("<i", p, 8, 2)  # expected 1
    return F


def _d_header_size(p: bytearray, F: int) -> int:
    struct.pack_into("<Q", p, 16, 511)  # expected 512
    return F


def _d_dtype(p: bytearray, F: int) -> int:
    struct.pack_into("<i", p, 12, 2)  # dtype_code expected 1 (float32)
    return F


def _d_tensor_count(p: bytearray, F: int) -> int:
    struct.pack_into("<Q", p, 40, 145)  # expected 146
    return F


def _d_directory_layout(p: bytearray, F: int) -> int:
    struct.pack_into("<Q", p, 32, 127)  # dir_entry_size expected 128
    return F


def _d_file_size(p: bytearray, F: int) -> int:
    struct.pack_into("<Q", p, 56, F + 64)  # field no longer equals the actual size
    return F  # actual sparse size stays F


def _d_header_checksum(p: bytearray, F: int) -> int:
    # Flip a byte of source_sha256 (bytes 176..207): it is inside the checksummed
    # region but is read by no earlier check, so only the checksum changes. The
    # stored checksum is deliberately left unrepaired (see the no-repair set).
    p[176] ^= 0xFF
    return F


def _d_architecture(p: bytearray, F: int) -> int:
    struct.pack_into("<i", p, 84, 31)  # num_heads expected 32
    return F


def _d_canonical_order(p: bytearray, F: int) -> int:
    # Corrupt the first name byte of entry 7 (layer.0.w1) so its name no longer
    # matches the Canonical_Order entry; dims and ndim stay valid.
    p[_entry_off(7)] = ord("X")
    return F


def _d_alignment(p: bytearray, F: int) -> int:
    off = _entry_off(0) + 104  # tok_embeddings data_offset
    cur = struct.unpack_from("<Q", p, off)[0]
    struct.pack_into("<Q", p, off, cur + 1)  # no longer a multiple of 64
    return F


def _d_byte_length(p: bytearray, F: int) -> int:
    off = _entry_off(0) + 112  # tok_embeddings byte_length
    cur = struct.unpack_from("<Q", p, off)[0]
    struct.pack_into("<Q", p, off, cur + 4)  # not 4 x product of dims
    return F


def _d_overlap(p: bytearray, F: int) -> int:
    # Make entry 2 start where entry 1 does: still 64-aligned and its own
    # byte_length is untouched, so only the strictly-increasing rule breaks.
    do1 = struct.unpack_from("<Q", p, _entry_off(1) + 104)[0]
    struct.pack_into("<Q", p, _entry_off(2) + 104, do1)
    return F


def _d_bounds(p: bytearray, F: int) -> int:
    # Push the last tensor 64 bytes later: still 64-aligned and non-overlapping,
    # but now its end is file_size + 64, past the file.
    off = _entry_off(LAST_INDEX) + 104
    cur = struct.unpack_from("<Q", p, off)[0]
    struct.pack_into("<Q", p, off, cur + 64)
    return F


# Defects in Weight_Reader check order (magic...bounds). Every target here must
# be a name in wf.CHECK_ORDER.
DEFECTS: tuple[tuple[str, object], ...] = (
    ("magic", _d_magic),
    ("format_version", _d_format_version),
    ("header_size", _d_header_size),
    ("dtype", _d_dtype),
    ("tensor_count", _d_tensor_count),
    ("directory_layout", _d_directory_layout),
    ("file_size", _d_file_size),
    ("header_checksum", _d_header_checksum),
    ("architecture", _d_architecture),
    ("canonical_order", _d_canonical_order),
    ("alignment", _d_alignment),
    ("byte_length", _d_byte_length),
    ("overlap", _d_overlap),
    ("bounds", _d_bounds),
)

# Defects whose stored Header_Checksum must NOT be repaired (the checksum target
# itself relies on the stored value staying wrong).
_NO_REPAIR = {"header_checksum"}


def _write_sparse(out_path: str, head_bytes: bytes, out_size: int) -> None:
    """Write head_bytes then extend to out_size with a file hole (sparse)."""
    fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.write(fd, head_bytes)
        os.ftruncate(fd, out_size)  # payload is a hole; occupies no disk blocks
    finally:
        os.close(fd)


def _confirm(out_path: str, intended: str) -> None:
    """Reopen through the Weight_Reader; require rejection naming `intended`."""
    try:
        wf.open_weights(out_path, verify_payload=False).close()
    except wf.WeightFormatError as e:
        if e.check != intended:
            raise SystemExit(
                f"BREAK-WEIGHTS: {out_path} failed {e.check!r}, intended {intended!r}"
            ) from None
        return
    raise SystemExit(f"BREAK-WEIGHTS: {out_path} was accepted, intended it to fail {intended!r}")


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    path = argv[0] if len(argv) >= 1 else DEFAULT_INPUT
    out_dir = argv[1] if len(argv) >= 2 else DEFAULT_OUT

    # Input precondition: a readable Weight_File that passes the header-and-
    # directory checks. On failure write nothing and exit non-zero (R8.7).
    try:
        wf.open_weights(path, verify_payload=False).close()
    except wf.WeightFormatError as e:
        print(
            f"BREAK-WEIGHTS: input {path} does not satisfy the {e.check!r} "
            f"precondition: {e.detail}",
            file=sys.stderr,
        )
        return 1
    except OSError as e:
        print(f"BREAK-WEIGHTS: cannot read input {path}: {e}", file=sys.stderr)
        return 1

    with open(path, "rb") as f:
        valid = f.read(PREFIX_LEN)
    if len(valid) < PREFIX_LEN:
        print(f"BREAK-WEIGHTS: input {path} is shorter than {PREFIX_LEN} bytes", file=sys.stderr)
        return 1
    file_size = struct.unpack_from("<Q", valid, 56)[0]

    os.makedirs(out_dir, exist_ok=True)

    count = 0
    for name, fn in DEFECTS:
        p = bytearray(valid)
        out_size = fn(p, file_size)
        if name not in _NO_REPAIR:
            cs = wf.header_checksum(
                bytes(p[: wf.HEADER_SIZE]), bytes(p[wf.HEADER_SIZE : PREFIX_LEN])
            )
            struct.pack_into("<Q", p, 64, cs)
        out_path = os.path.join(out_dir, name + ".bin")
        _write_sparse(out_path, bytes(p), out_size)
        _confirm(out_path, name)
        count += 1

    # The truncated file: a short prefix of the valid bytes, cut below 19,200.
    out_path = os.path.join(out_dir, "truncated.bin")
    _write_sparse(out_path, valid[:TRUNCATE_LEN], TRUNCATE_LEN)
    _confirm(out_path, TRUNCATED_CHECK)
    count += 1

    print(f"BREAK-WEIGHTS: {count} self-confirmed defect files in {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
