"""Weight_File format: layout, header and directory codec, checksums.

The file is little-endian: a 512-byte Weight_Header at offset 0, the
Tensor_Directory (146 entries of 128 bytes) at offset 512, then float32 tensor
data from offset 19,200, each tensor at a multiple of 64. `docs/weight-format.md`
documents every byte; the tables below are the source of truth for the code.

The Weight_Reader (`open_weights`) maps a Weight_File read-only, runs the 15
checks of `CHECK_ORDER` in order and only then hands out zero-copy float32 views.
"""

from __future__ import annotations

import hashlib
import math
import mmap
import os
import struct
from dataclasses import dataclass
from typing import NamedTuple

import numpy as np

from tools import constants as C
from tools.binfmt import Field, pack_fields, unpack_fields

MAGIC = b"COBOTWGT"
FORMAT_VERSION = 1
HEADER_SIZE = 512
DIR_ENTRY_SIZE = 128
ALIGNMENT = 64
NAME_SIZE = 64
MAX_NDIM = 4
ELEMENT_SIZE = 4  # float32

# Integer codes. Code 0 is invalid for every code field, so a zeroed header fails.
DTYPE_F32 = 1
HIDDEN_ACT_CODES = {"silu": 1}
ROPE_TYPE_CODES = {"llama3": 1}


class TensorSpec(NamedTuple):
    name: str  # name in the Weight_File
    source_name: str  # name in model.safetensors
    shape: tuple[int, ...]  # Hugging Face shape, row-major


@dataclass(frozen=True)
class DirEntry:
    name: str
    ndim: int
    dims: tuple[int, int, int, int]
    data_offset: int
    byte_length: int


@dataclass(frozen=True)
class Layout:
    specs: tuple[TensorSpec, ...]
    entries: tuple[DirEntry, ...]
    dir_offset: int
    data_offset: int
    file_size: int


def canonical_tensors() -> list[TensorSpec]:
    """The 146 tensors in Canonical_Order, with source names and shapes."""
    h = C.HIDDEN_SIZE
    q = C.NUM_HEADS * C.HEAD_DIM
    kv = C.NUM_KV_HEADS * C.HEAD_DIM
    ffn = C.INTERMEDIATE_SIZE
    specs = [TensorSpec("tok_embeddings", "model.embed_tokens.weight", (C.VOCAB_SIZE, h))]
    for i in range(C.NUM_LAYERS):
        src = f"model.layers.{i}."
        specs += [
            TensorSpec(f"layer.{i}.attn_norm", src + "input_layernorm.weight", (h,)),
            TensorSpec(f"layer.{i}.wq", src + "self_attn.q_proj.weight", (q, h)),
            TensorSpec(f"layer.{i}.wk", src + "self_attn.k_proj.weight", (kv, h)),
            TensorSpec(f"layer.{i}.wv", src + "self_attn.v_proj.weight", (kv, h)),
            TensorSpec(f"layer.{i}.wo", src + "self_attn.o_proj.weight", (h, q)),
            TensorSpec(f"layer.{i}.ffn_norm", src + "post_attention_layernorm.weight", (h,)),
            TensorSpec(f"layer.{i}.w1", src + "mlp.gate_proj.weight", (ffn, h)),
            TensorSpec(f"layer.{i}.w3", src + "mlp.up_proj.weight", (ffn, h)),
            TensorSpec(f"layer.{i}.w2", src + "mlp.down_proj.weight", (h, ffn)),
        ]
    specs.append(TensorSpec("norm", "model.norm.weight", (h,)))
    return specs


def align(n: int, to: int = ALIGNMENT) -> int:
    return -(-n // to) * to


def layout(specs: list[TensorSpec]) -> Layout:
    """Offsets and directory entries for `specs` in the given order.

    The directory follows the header; data starts at the next multiple of 64
    after the directory; each tensor starts at a multiple of 64 and the file
    ends at the end of the last tensor.
    """
    if not specs:
        raise ValueError("layout needs at least one tensor")
    dir_offset = HEADER_SIZE
    data_offset = align(dir_offset + len(specs) * DIR_ENTRY_SIZE)
    pos = data_offset
    entries = []
    for s in specs:
        if not 1 <= len(s.shape) <= 2:
            raise ValueError(f"tensor {s.name}: ndim {len(s.shape)} is not 1 or 2")
        pos = align(pos)
        byte_length = ELEMENT_SIZE * int(np.prod(s.shape, dtype=np.int64))
        dims = tuple(s.shape) + (0,) * (MAX_NDIM - len(s.shape))
        entries.append(DirEntry(s.name, len(s.shape), dims, pos, byte_length))
        pos += byte_length
    return Layout(tuple(specs), tuple(entries), dir_offset, data_offset, pos)


# Layout of the M1 Weight_File; the numbers in the field meanings come from it.
M1_LAYOUT = layout(canonical_tensors())
_N_TENSORS = len(M1_LAYOUT.entries)
_DATA_OFFSET = M1_LAYOUT.data_offset
_FILE_SIZE = M1_LAYOUT.file_size

HEADER_FIELDS: tuple[Field, ...] = (
    Field("magic", 0, 8, "bytes[8]", "ASCII `COBOTWGT`"),
    Field("format_version", 8, 4, "i32", "1"),
    Field("dtype_code", 12, 4, "i32", "1 = float32 (the only code)"),
    Field("header_size", 16, 8, "u64", "512"),
    Field("dir_offset", 24, 8, "u64", "512 (equals header_size)"),
    Field("dir_entry_size", 32, 8, "u64", "128"),
    Field("tensor_count", 40, 8, "u64", f"{_N_TENSORS}"),
    Field(
        "data_offset", 48, 8, "u64", f"{_DATA_OFFSET} = 512 + {_N_TENSORS} x 128, a multiple of 64"
    ),
    Field("file_size", 56, 8, "u64", f"{_FILE_SIZE:,} for M1"),
    Field("header_checksum", 64, 8, "u64", "Header_Checksum"),
    Field("tied_embeddings", 72, 4, "i32", "1 = output projection reuses `tok_embeddings`"),
    Field("hidden_size", 76, 4, "i32", str(C.HIDDEN_SIZE)),
    Field("num_layers", 80, 4, "i32", str(C.NUM_LAYERS)),
    Field("num_heads", 84, 4, "i32", str(C.NUM_HEADS)),
    Field("num_kv_heads", 88, 4, "i32", str(C.NUM_KV_HEADS)),
    Field("head_dim", 92, 4, "i32", str(C.HEAD_DIM)),
    Field("intermediate_size", 96, 4, "i32", str(C.INTERMEDIATE_SIZE)),
    Field("vocab_size", 100, 4, "i32", str(C.VOCAB_SIZE)),
    Field("hidden_act_code", 104, 4, "i32", "1 = silu"),
    Field("rope_type_code", 108, 4, "i32", "1 = llama3"),
    Field("rope_original_max_pos", 112, 4, "i32", str(C.ROPE_ORIGINAL_MAX_POS)),
    Field("bos_id", 116, 4, "i32", str(C.BOS_ID)),
    Field("eos_id", 120, 4, "i32", str(C.EOS_ID)),
    Field("start_header_id", 124, 4, "i32", str(C.START_HEADER_ID)),
    Field("end_header_id", 128, 4, "i32", str(C.END_HEADER_ID)),
    Field("eot_id", 132, 4, "i32", str(C.EOT_ID)),
    Field("rms_norm_eps", 136, 8, "f64", "`config.json` `rms_norm_eps`"),
    Field("rope_theta", 144, 8, "f64", "`config.json` `rope_theta`"),
    Field("rope_factor", 152, 8, "f64", "`rope_scaling.factor`"),
    Field("rope_low_freq_factor", 160, 8, "f64", "`rope_scaling.low_freq_factor`"),
    Field("rope_high_freq_factor", 168, 8, "f64", "`rope_scaling.high_freq_factor`"),
    Field("source_sha256", 176, 32, "bytes[32]", "raw SHA-256 of `model.safetensors`"),
    Field(
        "payload_sha256",
        208,
        32,
        "bytes[32]",
        "Payload_Checksum: raw SHA-256 of bytes [data_offset, file_size), padding included",
    ),
    Field("reserved", 240, 272, "bytes[272]", "zero"),
)

DIR_ENTRY_FIELDS: tuple[Field, ...] = (
    Field("name", 0, 64, "bytes[64]", "printable ASCII 0x21 to 0x7E, NUL padded, at least one NUL"),
    Field("ndim", 64, 4, "i32", "1 or 2"),
    Field("reserved0", 68, 4, "bytes[4]", "zero"),
    Field("dim0", 72, 8, "u64", "rows (Hugging Face shape[0])"),
    Field("dim1", 80, 8, "u64", "columns, or 0 when ndim is 1"),
    Field("dim2", 88, 8, "u64", "0"),
    Field("dim3", 96, 8, "u64", "0"),
    Field("data_offset", 104, 8, "u64", "from the start of the file, a multiple of 64"),
    Field("byte_length", 112, 8, "u64", "4 x product of the used dims"),
    Field("reserved1", 120, 8, "bytes[8]", "zero"),
)

# Header fields whose value is fixed by `constants.py` and the codes above
# (the Weight_Reader's `architecture` check compares these; f64 bit for bit).
ARCHITECTURE_VALUES = {
    "tied_embeddings": 1 if C.TIE_WORD_EMBEDDINGS else 0,
    "hidden_size": C.HIDDEN_SIZE,
    "num_layers": C.NUM_LAYERS,
    "num_heads": C.NUM_HEADS,
    "num_kv_heads": C.NUM_KV_HEADS,
    "head_dim": C.HEAD_DIM,
    "intermediate_size": C.INTERMEDIATE_SIZE,
    "vocab_size": C.VOCAB_SIZE,
    "hidden_act_code": HIDDEN_ACT_CODES[C.HIDDEN_ACT],
    "rope_type_code": ROPE_TYPE_CODES[C.ROPE_TYPE],
    "rope_original_max_pos": C.ROPE_ORIGINAL_MAX_POS,
    "bos_id": C.BOS_ID,
    "eos_id": C.EOS_ID,
    "start_header_id": C.START_HEADER_ID,
    "end_header_id": C.END_HEADER_ID,
    "eot_id": C.EOT_ID,
    "rms_norm_eps": C.RMS_NORM_EPS,
    "rope_theta": C.ROPE_THETA,
    "rope_factor": C.ROPE_FACTOR,
    "rope_low_freq_factor": C.ROPE_LOW_FREQ_FACTOR,
    "rope_high_freq_factor": C.ROPE_HIGH_FREQ_FACTOR,
}


# --- header and directory codec --------------------------------------------


def pack_header(values: dict) -> bytes:
    """Pack the 512-byte Weight_Header; `reserved` may be omitted (zero)."""
    return pack_fields(HEADER_FIELDS, values, HEADER_SIZE)


def unpack_header(b: bytes) -> dict:
    if len(b) < HEADER_SIZE:
        raise ValueError(f"header needs {HEADER_SIZE} bytes, got {len(b)}")
    return unpack_fields(HEADER_FIELDS, b[:HEADER_SIZE])


def _valid_name(name: str) -> bool:
    return 1 <= len(name) < NAME_SIZE and all(0x21 <= ord(c) <= 0x7E for c in name)


def pack_dir_entry(e: DirEntry) -> bytes:
    """Pack one 128-byte Tensor_Directory entry."""
    if not _valid_name(e.name):
        raise ValueError(f"tensor name {e.name!r} is not 1 to 63 printable ASCII characters")
    if len(e.dims) != MAX_NDIM:
        raise ValueError(f"tensor {e.name}: dims must have {MAX_NDIM} slots")
    values = {
        "name": e.name.encode("ascii").ljust(NAME_SIZE, b"\0"),
        "ndim": e.ndim,
        "data_offset": e.data_offset,
        "byte_length": e.byte_length,
    }
    for k, d in enumerate(e.dims):
        values[f"dim{k}"] = d
    return pack_fields(DIR_ENTRY_FIELDS, values, DIR_ENTRY_SIZE)


def unpack_dir_entry(b: bytes) -> DirEntry:
    """Unpack one entry. The name is the bytes before the first NUL (latin-1, so
    any byte decodes); the Weight_Reader checks the raw name bytes itself."""
    if len(b) < DIR_ENTRY_SIZE:
        raise ValueError(f"directory entry needs {DIR_ENTRY_SIZE} bytes, got {len(b)}")
    v = unpack_fields(DIR_ENTRY_FIELDS, b[:DIR_ENTRY_SIZE])
    return DirEntry(
        name=v["name"].split(b"\0", 1)[0].decode("latin-1"),
        ndim=v["ndim"],
        dims=(v["dim0"], v["dim1"], v["dim2"], v["dim3"]),
        data_offset=v["data_offset"],
        byte_length=v["byte_length"],
    )


def pack_directory(lay: Layout) -> bytes:
    return b"".join(pack_dir_entry(e) for e in lay.entries)


# --- Header_Checksum --------------------------------------------------------

P = 2147483647  # 2^31 - 1, prime

# (name, offset, size) of the fields that header_checksum reads as zero.
CHECKSUM_FIELDS = (("header_checksum", 64, 8), ("payload_sha256", 208, 32))


def checksum(data: bytes) -> int:
    """The documented algorithm: two sums modulo P, packed as B * 2^32 + A.

    Every intermediate value stays below 2^32, so COBOL BINARY-DOUBLE holds it.
    """
    a, b = 1, 0
    for byte in data:
        a += byte
        if a >= P:
            a -= P
        b += a
        if b >= P:
            b -= P
    return (b << 32) | a


def checksum_closed_form(data: bytes) -> int:
    """Model of `checksum` for tests: A = 1 + sum(b_j), B = n + sum((n - j) * b_j), mod P.

    j counts from 0. Exact for inputs up to 2^24 bytes (int64 sums do not overflow).
    """
    n = len(data)
    if n > 1 << 24:
        raise ValueError("checksum_closed_form is exact only up to 2^24 bytes")
    b = np.frombuffer(bytes(data), dtype=np.uint8).astype(np.int64)
    w = n - np.arange(n, dtype=np.int64)
    a = (1 + int(b.sum())) % P
    bb = (n + int((w * b).sum())) % P
    return (bb << 32) | a


def header_checksum(header: bytes, directory: bytes) -> int:
    """Header_Checksum over the 512 header bytes, with both CHECKSUM_FIELDS read
    as zero, followed by the directory bytes."""
    if len(header) != HEADER_SIZE:
        raise ValueError(f"header must be {HEADER_SIZE} bytes, got {len(header)}")
    h = bytearray(header)
    for _, off, size in CHECKSUM_FIELDS:
        h[off : off + size] = bytes(size)
    return checksum(bytes(h) + bytes(directory))


# --- Payload_Checksum -------------------------------------------------------

PAYLOAD_CHUNK = 64 << 20


def hash_payload(buf, start: int, end: int, chunk: int = PAYLOAD_CHUNK) -> bytes:
    """Raw SHA-256 of buf[start:end], fed in `chunk`-byte memoryview slices (no copies)."""
    mv = memoryview(buf).cast("B")
    if not 0 <= start <= end <= len(mv):
        raise ValueError(f"range [{start}, {end}) is outside a {len(mv)}-byte buffer")
    if chunk < 1:
        raise ValueError("chunk must be at least 1 byte")
    h = hashlib.sha256()
    for off in range(start, end, chunk):
        h.update(mv[off : min(off + chunk, end)])
    return h.digest()


# --- Weight_Reader ----------------------------------------------------------

# The checks of `open_weights`, in the order they run. Each check assumes that
# every earlier one passed; `docs/weight-format.md` lists the same order.
CHECK_ORDER: tuple[str, ...] = (
    "magic",
    "format_version",
    "header_size",
    "dtype",
    "tensor_count",
    "directory_layout",
    "file_size",
    "header_checksum",
    "architecture",
    "canonical_order",
    "alignment",
    "byte_length",
    "overlap",
    "bounds",
    "payload_checksum",
)


class WeightFormatError(Exception):
    """A Weight_File failed check `check` (a name from CHECK_ORDER)."""

    def __init__(self, check: str, detail: str) -> None:
        if check not in CHECK_ORDER:
            raise ValueError(f"unknown check {check!r}")
        super().__init__(f"{check}: {detail}")
        self.check = check
        self.detail = detail


class WeightFile:
    """An open, fully checked Weight_File. Built only by `open_weights`."""

    def __init__(self, path: str, mm: mmap.mmap, header: dict, entries: tuple[DirEntry, ...]):
        self.path = path
        self.header = header
        self.entries = entries
        self._mm = mm
        self._views = {
            e.name: np.frombuffer(
                mm, dtype="<f4", count=e.byte_length // ELEMENT_SIZE, offset=e.data_offset
            ).reshape(e.dims[: e.ndim])
            for e in entries
        }

    def tensor(self, name: str) -> np.ndarray:
        """Read-only float32 view of tensor `name`, shaped as its directory entry."""
        if self._mm is None:
            raise ValueError(f"{self.path}: Weight_File is closed")
        try:
            return self._views[name]
        except KeyError:
            raise KeyError(f"no tensor named {name!r}") from None

    def close(self) -> None:
        """Unmap the file. Raises BufferError if a caller still holds a view."""
        if self._mm is None:
            return
        self._views = {}
        self._mm.close()
        self._mm = None

    def __enter__(self) -> WeightFile:
        return self

    def __exit__(self, *exc) -> None:
        self.close()


def _f64_bits(x: float) -> bytes:
    return struct.pack("<d", x)


def _check_header(raw: bytes, actual_size: int) -> dict:
    """Checks 1 to 9 over the header (and the directory bytes for check 8)."""

    def fail(check: str, detail: str):
        raise WeightFormatError(check, detail)

    if actual_size < len(MAGIC) or raw[: len(MAGIC)] != MAGIC:
        fail("magic", f"bytes 0 to 7 are {raw[:8]!r}, expected {MAGIC!r}")
    if actual_size < 12:
        fail("format_version", f"file is {actual_size} bytes, too short for format_version")
    (version,) = struct.unpack_from("<i", raw, 8)
    if version != FORMAT_VERSION:
        fail("format_version", f"{version}, expected {FORMAT_VERSION}")
    if actual_size < 24:
        fail("header_size", f"file is {actual_size} bytes, too short for header_size")
    (header_size,) = struct.unpack_from("<Q", raw, 16)
    if header_size != HEADER_SIZE:
        fail("header_size", f"{header_size}, expected {HEADER_SIZE}")
    if actual_size < HEADER_SIZE:
        fail(
            "header_size",
            f"file is {actual_size} bytes, shorter than the {HEADER_SIZE}-byte header",
        )

    h = unpack_header(raw[:HEADER_SIZE])
    if h["dtype_code"] != DTYPE_F32:
        fail("dtype", f"dtype_code {h['dtype_code']}, expected {DTYPE_F32} (float32)")
    n = len(M1_LAYOUT.entries)
    if h["tensor_count"] != n:
        fail("tensor_count", f"{h['tensor_count']}, expected {n}")
    dir_end = h["dir_offset"] + n * DIR_ENTRY_SIZE
    if h["dir_offset"] != h["header_size"]:
        fail(
            "directory_layout",
            f"dir_offset {h['dir_offset']} is not header_size {h['header_size']}",
        )
    if h["dir_entry_size"] != DIR_ENTRY_SIZE:
        fail("directory_layout", f"dir_entry_size {h['dir_entry_size']}, expected {DIR_ENTRY_SIZE}")
    if h["data_offset"] % ALIGNMENT:
        fail("directory_layout", f"data_offset {h['data_offset']} is not a multiple of {ALIGNMENT}")
    if h["data_offset"] < dir_end:
        fail(
            "directory_layout",
            f"data_offset {h['data_offset']} is below the directory end {dir_end}",
        )
    if h["file_size"] != actual_size:
        fail("file_size", f"field {h['file_size']}, actual size {actual_size}")
    if actual_size < dir_end:
        fail("file_size", f"file is {actual_size} bytes, the directory ends at {dir_end}")

    computed = header_checksum(raw[:HEADER_SIZE], raw[HEADER_SIZE:dir_end])
    if computed != h["header_checksum"]:
        fail("header_checksum", f"stored 0x{h['header_checksum']:016X} computed 0x{computed:016X}")

    for name, want in ARCHITECTURE_VALUES.items():
        got = h[name]
        same = _f64_bits(got) == _f64_bits(want) if isinstance(want, float) else got == want
        if not same:
            fail("architecture", f"{name} is {got!r}, expected {want!r}")
    return h


def _check_directory(raw: bytes, h: dict) -> tuple[DirEntry, ...]:
    """Checks 10 to 14 over the directory entries."""
    entries = []
    for i, want in enumerate(M1_LAYOUT.entries):
        off = h["dir_offset"] + i * DIR_ENTRY_SIZE
        chunk = raw[off : off + DIR_ENTRY_SIZE]
        e = unpack_dir_entry(chunk)
        want_name = want.name.encode("ascii").ljust(NAME_SIZE, b"\0")
        if chunk[:NAME_SIZE] != want_name:
            raise WeightFormatError(
                "canonical_order",
                f"entry {i}: name bytes {chunk[:NAME_SIZE].rstrip(bytes(1))!r} "
                f"(padding included) are not {want.name!r} NUL padded",
            )
        if e.ndim != want.ndim or e.dims != want.dims:
            raise WeightFormatError(
                "canonical_order",
                f"entry {i} ({want.name}): ndim {e.ndim} dims {list(e.dims)}, "
                f"expected ndim {want.ndim} dims {list(want.dims)}",
            )
        entries.append(e)

    for i, e in enumerate(entries):
        if e.data_offset % ALIGNMENT:
            raise WeightFormatError(
                "alignment",
                f"entry {i} ({e.name}): data_offset {e.data_offset} "
                f"is not a multiple of {ALIGNMENT}",
            )
    for i, e in enumerate(entries):
        want_len = ELEMENT_SIZE * math.prod(e.dims[: e.ndim])
        if e.byte_length != want_len:
            raise WeightFormatError(
                "byte_length", f"entry {i} ({e.name}): {e.byte_length}, expected {want_len}"
            )
    prev = None
    for i, e in enumerate(entries):
        if prev is None:
            if e.data_offset < h["data_offset"]:
                raise WeightFormatError(
                    "overlap",
                    f"entry 0 ({e.name}) starts at {e.data_offset}, "
                    f"before data_offset {h['data_offset']}",
                )
        elif (
            e.data_offset <= prev.data_offset or e.data_offset < prev.data_offset + prev.byte_length
        ):
            raise WeightFormatError(
                "overlap",
                f"entry {i} ({e.name}) starts at {e.data_offset}, entry {i - 1} ({prev.name}) "
                f"covers [{prev.data_offset}, {prev.data_offset + prev.byte_length})",
            )
        prev = e
    for i, e in enumerate(entries):
        end = e.data_offset + e.byte_length
        if end > h["file_size"]:
            raise WeightFormatError(
                "bounds", f"entry {i} ({e.name}) ends at {end}, past file_size {h['file_size']}"
            )
    last_end = entries[-1].data_offset + entries[-1].byte_length
    if last_end != h["file_size"]:
        raise WeightFormatError(
            "bounds", f"last tensor ends at {last_end}, file_size is {h['file_size']}"
        )
    return tuple(entries)


def open_weights(path, verify_payload: bool = True) -> WeightFile:
    """Map the Weight_File at `path` read-only and run CHECK_ORDER in order.

    Raises WeightFormatError naming the first failing check; on failure the
    mapping is closed and no header or view is returned. `verify_payload=False`
    skips only the last check, `payload_checksum`, which reads the whole payload.
    OSError (for example a missing file) propagates unchanged.
    """
    path = os.fspath(path)
    fd = os.open(path, os.O_RDONLY)
    try:
        size = os.fstat(fd).st_size
        if size < len(MAGIC):  # mmap cannot map an empty file
            raise WeightFormatError("magic", f"file is {size} bytes, shorter than the magic")
        mm = mmap.mmap(fd, 0, access=mmap.ACCESS_READ)
    finally:
        os.close(fd)
    try:
        prefix = mm[: M1_LAYOUT.data_offset]  # a copy: no buffer export to block close()
        header = _check_header(prefix, size)
        entries = _check_directory(prefix, header)
        if verify_payload:
            computed = hash_payload(mm, header["data_offset"], header["file_size"])
            if computed != header["payload_sha256"]:
                raise WeightFormatError(
                    "payload_checksum",
                    f"stored {header['payload_sha256'].hex()} computed {computed.hex()}",
                )
        return WeightFile(path, mm, header, entries)
    except BaseException:
        try:
            mm.close()
        except BufferError:  # a traceback frame still holds a slice; the GC unmaps it
            pass
        raise
