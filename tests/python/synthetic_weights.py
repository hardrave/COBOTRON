"""Sparse full-size synthetic Weight_Files for the Weight_Reader tests.

The Weight_Reader checks the real architecture and shapes, so every Weight_File
it accepts is 4,943,276,800 bytes. A synthetic file here is the 19,200 header
and directory bytes, built with the converter's own code (`header_values`,
`M1_LAYOUT`, `pack_header`, `pack_dir_entry`, `header_checksum`), followed by a
hole up to the full size: the payload reads as zeros and allocates no disk.
`payload_sha256` is the SHA-256 of that many zero bytes, computed once and
cached under `build/test-cache/`.

API, used by `test_weight_reader.py`:

- `zero_payload_digest()`: the cached digest of the all-zero payload.
- `build_image(corruptions)`: the bytes of a synthetic file with the given
  catalogue corruptions applied (the baseline when the list is empty).
- `sparse_file(image, name)`: context manager that writes the image as a sparse
  file under `build/test-tmp/`, checks that it stayed sparse, yields its path
  and deletes it afterwards.
- `CATALOGUE`, `cases_for(check)`: the corruption catalogue of the design, one
  or two cases per check of `CHECK_ORDER`, each leaving every earlier check
  passing.

See "Synthetic sparse Weight_Files for the Weight_Reader test" in the design.
"""

from __future__ import annotations

import contextlib
import dataclasses
import hashlib
import os
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path

from tools.checkpoint import REPO_ROOT
from tools.convert_weights import header_values
from tools.weight_format import (
    CHECK_ORDER,
    DIR_ENTRY_SIZE,
    HEADER_SIZE,
    M1_LAYOUT,
    MAGIC,
    DirEntry,
    header_checksum,
    pack_dir_entry,
    pack_header,
)

CACHE_DIR = REPO_ROOT / "build" / "test-cache"
TMP_DIR = REPO_ROOT / "build" / "test-tmp"

LAYOUT = M1_LAYOUT
PREFIX_SIZE = LAYOUT.data_offset  # header + directory: 19,200 bytes
FILE_SIZE = LAYOUT.file_size  # 4,943,276,800 bytes
PAYLOAD_LENGTH = FILE_SIZE - PREFIX_SIZE  # 4,943,257,600 bytes
SOURCE_SHA256 = hashlib.sha256(b"cobotron synthetic").digest()

# A synthetic file allocates about 24 KB (one more 4 KB block per payload byte
# written); more than this means the file system filled the hole.
MAX_ALLOCATED = 1 << 20
ZERO_CHUNK = 64 << 20

_CHECKSUM_OFFSET = 64


class SparseFilesUnsupported(RuntimeError):
    """The file system allocated the holes of a synthetic file."""


# --- zero-payload digest ----------------------------------------------------


def compute_zero_digest(length: int) -> bytes:
    """SHA-256 of `length` zero bytes, from one reused zero buffer (no disk I/O)."""
    zeros = memoryview(bytes(min(ZERO_CHUNK, length)))
    h = hashlib.sha256()
    left = length
    while left:
        n = min(left, len(zeros))
        h.update(zeros[:n])
        left -= n
    return h.digest()


def zero_payload_digest(length: int = PAYLOAD_LENGTH, cache_dir: Path = CACHE_DIR) -> bytes:
    """Digest of the all-zero payload, cached in `zero-payload-<length>.sha256`.

    The file name carries the length, so a layout change cannot reuse a stale
    digest. A cache file that is not 64 hex digits is recomputed.
    """
    path = Path(cache_dir) / f"zero-payload-{length}.sha256"
    try:
        text = path.read_text(encoding="ascii").strip()
        if len(text) == 64:
            return bytes.fromhex(text)
    except (OSError, ValueError):
        pass
    digest = compute_zero_digest(length)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    tmp.write_text(digest.hex() + "\n", encoding="ascii")
    os.replace(tmp, path)
    return digest


# --- corruption catalogue ---------------------------------------------------

ValuesEdit = Callable[[dict, list[DirEntry]], None]
BytesEdit = Callable[[bytearray], None]


@dataclass(frozen=True)
class Corruption:
    """One catalogue case. Edits run in three stages, see `build_image`."""

    check: str  # the CHECK_ORDER name this case makes fail first
    label: str  # e.g. "header_checksum (a)"
    description: str
    edit_values: ValuesEdit | None = None  # header values and entries, before packing
    edit_bytes: BytesEdit | None = None  # the 19,200 bytes, after the Header_Checksum
    payload: tuple[tuple[int, int], ...] = ()  # (file offset, byte value) in the payload


def _set(field: str, value) -> ValuesEdit:
    def edit(values: dict, _entries: list[DirEntry]) -> None:
        values[field] = value

    return edit


def _add(field: str, delta: int) -> ValuesEdit:
    def edit(values: dict, _entries: list[DirEntry]) -> None:
        values[field] += delta

    return edit


def _entry(index: int, **change) -> ValuesEdit:
    """Replace fields of entry `index`; a callable value maps (entries) -> value."""

    def edit(_values: dict, entries: list[DirEntry]) -> None:
        resolved = {k: v(entries) if callable(v) else v for k, v in change.items()}
        entries[index] = dataclasses.replace(entries[index], **resolved)

    return edit


def _swap_names(i: int, j: int) -> ValuesEdit:
    def edit(_values: dict, entries: list[DirEntry]) -> None:
        a, b = entries[i], entries[j]
        entries[i] = dataclasses.replace(a, name=b.name)
        entries[j] = dataclasses.replace(b, name=a.name)

    return edit


def _flip_checksum_low_bit(raw: bytearray) -> None:
    raw[_CHECKSUM_OFFSET] ^= 0x01


def _change_entry7_name_byte(raw: bytearray) -> None:
    off = HEADER_SIZE + 7 * DIR_ENTRY_SIZE  # first name byte of entry 7
    raw[off] = ord("L") if raw[off] != ord("L") else ord("M")


_LAST = len(LAYOUT.entries) - 1

CATALOGUE: tuple[Corruption, ...] = (
    Corruption("magic", "magic", "byte 0 set to X", _set("magic", b"X" + MAGIC[1:])),
    Corruption("format_version", "format_version", "format_version 2", _set("format_version", 2)),
    Corruption("header_size", "header_size", "header_size 1024", _set("header_size", 1024)),
    Corruption("dtype", "dtype", "dtype_code 2", _set("dtype_code", 2)),
    Corruption("tensor_count", "tensor_count", "tensor_count 145", _set("tensor_count", 145)),
    Corruption(
        "directory_layout", "directory_layout", "dir_entry_size 120", _set("dir_entry_size", 120)
    ),
    Corruption("file_size", "file_size", "file_size field + 64", _add("file_size", 64)),
    Corruption(
        "header_checksum",
        "header_checksum (a)",
        "low bit of the stored header_checksum flipped",
        edit_bytes=_flip_checksum_low_bit,
    ),
    Corruption(
        "header_checksum",
        "header_checksum (b)",
        "one byte of entry 7's name changed, checksum not recomputed",
        edit_bytes=_change_entry7_name_byte,
    ),
    Corruption("architecture", "architecture", "hidden_size 2047", _set("hidden_size", 2047)),
    Corruption(
        "canonical_order", "canonical_order", "names of entries 1 and 2 swapped", _swap_names(1, 2)
    ),
    Corruption(
        "alignment",
        "alignment",
        "entry 5 data_offset + 4",
        _entry(5, data_offset=lambda es: es[5].data_offset + 4),
    ),
    Corruption(
        "byte_length",
        "byte_length",
        "entry 3 byte_length - 64",
        _entry(3, byte_length=lambda es: es[3].byte_length - 64),
    ),
    Corruption(
        "overlap",
        "overlap",
        "entry 10 data_offset set to entry 9's",
        _entry(10, data_offset=lambda es: es[9].data_offset),
    ),
    Corruption(
        "bounds",
        "bounds",
        "last entry data_offset set to file_size",
        _entry(_LAST, data_offset=FILE_SIZE),
    ),
    Corruption(
        "payload_checksum",
        "payload_checksum (a)",
        "byte at data_offset set to 01",
        payload=((PREFIX_SIZE, 0x01),),
    ),
    Corruption(
        "payload_checksum",
        "payload_checksum (b)",
        "last byte of the file set to 80",
        payload=((FILE_SIZE - 1, 0x80),),
    ),
)


def cases_for(check: str) -> tuple[Corruption, ...]:
    """Catalogue cases for `check`, in catalogue order ((a) before (b))."""
    if check not in CHECK_ORDER:
        raise ValueError(f"unknown check {check!r}")
    return tuple(c for c in CATALOGUE if c.check == check)


# --- building and writing ---------------------------------------------------


@dataclass(frozen=True)
class Image:
    """A synthetic Weight_File: its first bytes, its size, and payload bytes."""

    prefix: bytes  # header + directory, PREFIX_SIZE bytes
    file_size: int  # the actual size; the rest after `prefix` is a hole
    payload: tuple[tuple[int, int], ...]  # (file offset, byte value) written into the hole


def baseline_values(payload_sha256: bytes) -> dict:
    """Header values of the valid synthetic file, before the Header_Checksum."""
    values = header_values(LAYOUT, {}, SOURCE_SHA256)
    values["payload_sha256"] = payload_sha256
    return values


def build_image(corruptions=(), payload_sha256: bytes | None = None) -> Image:
    """The synthetic file with `corruptions` applied, in three stages:

    1. `edit_values` of every case on the header values and directory entries;
    2. pack, then fill in the Header_Checksum of the packed bytes;
    3. `edit_bytes` of every case on the packed bytes (the cases that target
       `header_checksum` live here, so the checksum is not recomputed for them),
       and the `payload` bytes of every case.

    `payload_sha256` defaults to the digest of the all-zero payload.
    """
    if payload_sha256 is None:
        payload_sha256 = zero_payload_digest()
    values = baseline_values(payload_sha256)
    entries = list(LAYOUT.entries)
    for c in corruptions:
        if c.edit_values is not None:
            c.edit_values(values, entries)
    header = pack_header(values)
    directory = b"".join(pack_dir_entry(e) for e in entries)
    raw = bytearray(header + directory)
    raw[_CHECKSUM_OFFSET : _CHECKSUM_OFFSET + 8] = header_checksum(header, directory).to_bytes(
        8, "little"
    )
    for c in corruptions:
        if c.edit_bytes is not None:
            c.edit_bytes(raw)
    raw += bytes(PREFIX_SIZE - len(raw))  # padding to data_offset (empty for M1)
    payload = tuple(p for c in corruptions for p in c.payload)
    return Image(bytes(raw), FILE_SIZE, payload)


def write_sparse(image: Image, path: Path) -> os.stat_result:
    """Write `image` to `path` as a sparse file and return its stat.

    Raises SparseFilesUnsupported (after deleting the file) if it allocates
    MAX_ALLOCATED bytes or more.
    """
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.write(fd, image.prefix)
        os.ftruncate(fd, image.file_size)
        for off, value in image.payload:
            os.pwrite(fd, bytes((value,)), off)
    finally:
        os.close(fd)
    st = os.stat(path)
    allocated = st.st_blocks * 512
    if allocated >= MAX_ALLOCATED or st.st_size != image.file_size:
        path.unlink()
        raise SparseFilesUnsupported(
            f"sparse files not supported: {path} allocates {allocated} bytes "
            f"for a {st.st_size}-byte file (limit {MAX_ALLOCATED})"
        )
    return st


@contextlib.contextmanager
def sparse_file(image: Image, name: str, tmp_dir: Path = TMP_DIR) -> Iterator[Path]:
    """Write `image` to `<tmp_dir>/weights-<name>.bin`, yield the path, delete it."""
    safe = "".join(ch if ch.isalnum() or ch in "-_" else "-" for ch in name)
    path = Path(tmp_dir) / f"weights-{safe}.bin"
    write_sparse(image, path)
    try:
        yield path
    finally:
        path.unlink(missing_ok=True)
