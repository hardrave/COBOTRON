"""Weight_Converter: model.safetensors (bfloat16) -> models/cobotron/weights.bin (float32).

Usage: python -m tools.convert_weights [--source PATH] [--out-dir DIR]

1. Parses the safetensors header with the stdlib (a u64 length, then JSON) and
   validates it against `canonical_tensors()`: names (extras such as
   `lm_head.weight` included), missing names, shapes, dtype `BF16`, the data
   span of each tensor and the total element count. Every problem is printed as
   `WEIGHTS: error: <name> expected <...> actual <...>`; then exit 1 before
   anything is created.
2. Computes the source SHA-256, the layout, the header values (constants plus
   the floats of `config.json`, which must equal them) and the Header_Checksum.
3. Checks free space (`need <n> bytes, available <m> bytes`).
4. Inside `atomic_output`: header with zero `payload_sha256`, directory,
   padding; each tensor widened exactly (`u16 << 16`) in 16 Mi-element chunks
   and fed with all padding to a `PayloadHasher`; the digest is written at
   offset 208; the whole file's SHA-256 is read back for the summary line.

No torch or transformers import. See the "Weight_Converter" design section and
Requirements 7, 8 and 14.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import mmap
import struct
import sys
from pathlib import Path

import numpy as np

from tools.atomic import (
    Interrupted,
    UsageError,
    atomic_output,
    free_bytes,
    install_signal_cleanup,
    temp_path,
)
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT, sha256_file
from tools.weight_format import (
    ARCHITECTURE_VALUES,
    CHECKSUM_FIELDS,
    DIR_ENTRY_SIZE,
    DTYPE_F32,
    FORMAT_VERSION,
    HEADER_SIZE,
    MAGIC,
    Layout,
    TensorSpec,
    canonical_tensors,
    hash_payload,
    header_checksum,
    layout,
    pack_directory,
    pack_header,
)

DEFAULT_SOURCE = REPO_ROOT / CHECKPOINT_DIR / "model.safetensors"
DEFAULT_CONFIG = REPO_ROOT / CHECKPOINT_DIR / "config.json"
DEFAULT_OUT_DIR = REPO_ROOT / "models" / "cobotron"
OUT_NAME = "weights.bin"

SOURCE_DTYPE = "BF16"
SOURCE_ITEMSIZE = 2
CHUNK_ELEMENTS = 16 << 20  # 16 Mi elements: 32 MB in, 64 MB out
MAX_HEADER_BYTES = 100 << 20  # the safetensors format's own limit
METADATA_KEY = "__metadata__"

# Header f64 fields taken from config.json (path), checked against the constants.
CONFIG_FLOATS = (
    ("rms_norm_eps", ("rms_norm_eps",)),
    ("rope_theta", ("rope_theta",)),
    ("rope_factor", ("rope_scaling", "factor")),
    ("rope_low_freq_factor", ("rope_scaling", "low_freq_factor")),
    ("rope_high_freq_factor", ("rope_scaling", "high_freq_factor")),
)

_PAYLOAD_SHA_OFFSET = {n: o for n, o, _ in CHECKSUM_FIELDS}["payload_sha256"]


class ConvertError(Exception):
    """Validation failed; `lines` are the problems, one per line."""

    def __init__(self, lines: list[str]) -> None:
        super().__init__("; ".join(lines))
        self.lines = lines


class PayloadHasher:
    """Running Payload_Checksum: SHA-256 of every data and padding byte, in file order."""

    def __init__(self) -> None:
        self._h = hashlib.sha256()
        self.count = 0

    def update(self, data) -> None:
        mv = memoryview(data).cast("B")
        self._h.update(mv)
        self.count += len(mv)

    def digest(self) -> bytes:
        return self._h.digest()


# --- safetensors header -----------------------------------------------------


def _fmt_shape(shape) -> str:
    return "[" + ", ".join(str(d) for d in shape) + "]"


def read_safetensors_header(path: Path) -> tuple[dict, int, int]:
    """(tensor entries, data region start, file size). Raises ConvertError if malformed."""
    try:
        size = path.stat().st_size
        with open(path, "rb") as f:
            raw_len = f.read(8)
            if len(raw_len) != 8:
                raise ConvertError([f"{path}: file too short for a safetensors header"])
            (n,) = struct.unpack("<Q", raw_len)
            if n == 0 or n > MAX_HEADER_BYTES or 8 + n > size:
                raise ConvertError([f"{path}: header length {n} invalid for a {size}-byte file"])
            raw = f.read(n)
    except OSError as exc:
        raise ConvertError([f"{path}: {exc.strerror or exc}"]) from None
    try:
        header = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError) as exc:
        raise ConvertError([f"{path}: header is not valid JSON: {exc}"]) from None
    if not isinstance(header, dict):
        raise ConvertError([f"{path}: header is not a JSON object"])
    header.pop(METADATA_KEY, None)
    return header, 8 + n, size


def _entry_problem(name: str, entry) -> str | None:
    """A structural problem of one header entry, or None."""
    if not isinstance(entry, dict):
        return f"{name} expected an object actual {type(entry).__name__}"
    shape, offsets = entry.get("shape"), entry.get("data_offsets")
    if not isinstance(entry.get("dtype"), str):
        return f"{name} expected dtype string actual {entry.get('dtype')!r:.40}"
    if not isinstance(shape, list) or not all(
        isinstance(d, int) and not isinstance(d, bool) and d >= 0 for d in shape
    ):
        return f"{name} expected shape list of non-negative ints actual {shape!r:.60}"
    if (
        not isinstance(offsets, list)
        or len(offsets) != 2
        or not all(isinstance(o, int) and not isinstance(o, bool) and o >= 0 for o in offsets)
        or offsets[0] > offsets[1]
    ):
        return f"{name} expected data_offsets [begin, end] actual {offsets!r:.60}"
    return None


def validate_header(
    header: dict, data_start: int, file_size: int, specs: list[TensorSpec]
) -> list[tuple[TensorSpec, int]]:
    """Check the header against `specs`; return (spec, absolute byte offset) in order.

    Collects every problem and raises one ConvertError listing them all.
    """
    problems: list[str] = []
    by_source = {s.source_name: s for s in specs}
    for name in sorted(set(header) - set(by_source)):
        e = header[name]
        desc = (
            f"{e.get('dtype')} {_fmt_shape(e.get('shape') or [])}"
            if isinstance(e, dict)
            else repr(e)[:40]
        )
        problems.append(f"{name} expected absent actual {desc}")
    placed: list[tuple[TensorSpec, int]] = []
    total = 0
    data_end = 0
    for s in specs:
        want = f"{SOURCE_DTYPE} {_fmt_shape(s.shape)}"
        if s.source_name not in header:
            problems.append(f"{s.source_name} expected {want} actual absent")
            continue
        e = header[s.source_name]
        bad = _entry_problem(s.source_name, e)
        if bad:
            problems.append(bad)
            continue
        ok = True
        if tuple(e["shape"]) != s.shape:
            problems.append(
                f"{s.source_name} expected shape {_fmt_shape(s.shape)} "
                f"actual {_fmt_shape(e['shape'])}"
            )
            ok = False
        if e["dtype"] != SOURCE_DTYPE:
            problems.append(f"{s.source_name} expected dtype {SOURCE_DTYPE} actual {e['dtype']}")
            ok = False
        numel = math.prod(e["shape"])
        total += numel
        begin, end = e["data_offsets"]
        if ok and end - begin != SOURCE_ITEMSIZE * numel:
            problems.append(
                f"{s.source_name} expected data span {SOURCE_ITEMSIZE * numel} bytes "
                f"actual {end - begin}"
            )
            ok = False
        data_end = max(data_end, end)
        if ok:
            placed.append((s, data_start + begin))
    expected_total = sum(math.prod(s.shape) for s in specs)
    if total != expected_total:
        problems.append(f"total elements expected {expected_total} actual {total}")
    if not problems and data_start + data_end > file_size:
        problems.append(
            f"source data expected {data_start + data_end} bytes actual {file_size} bytes"
        )
    if problems:
        raise ConvertError(problems)
    return placed


# --- header values ----------------------------------------------------------


def config_floats(path: Path) -> dict:
    """The f64 header fields from config.json; each must equal its constant bit for bit."""
    try:
        cfg = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ConvertError([f"{path}: {exc}"]) from None
    values, problems = {}, []
    for field, keys in CONFIG_FLOATS:
        v = cfg
        for k in keys:
            v = v.get(k) if isinstance(v, dict) else None
        want = ARCHITECTURE_VALUES[field]
        if isinstance(v, bool) or not isinstance(v, int | float) or float(v) != want:
            problems.append(f"config {'.'.join(keys)} expected {want!r} actual {v!r}")
            continue
        values[field] = float(v)
    if problems:
        raise ConvertError(problems)
    return values


def header_values(lay: Layout, floats: dict, source_sha: bytes, checksum: int = 0) -> dict:
    values = dict(ARCHITECTURE_VALUES)
    values.update(floats)
    values.update(
        magic=MAGIC,
        format_version=FORMAT_VERSION,
        dtype_code=DTYPE_F32,
        header_size=HEADER_SIZE,
        dir_offset=lay.dir_offset,
        dir_entry_size=DIR_ENTRY_SIZE,
        tensor_count=len(lay.entries),
        data_offset=lay.data_offset,
        file_size=lay.file_size,
        header_checksum=checksum,
        source_sha256=source_sha,
        payload_sha256=bytes(32),
    )
    return values


# --- writing ----------------------------------------------------------------


def _existing_ancestor(path: Path) -> Path:
    while not path.exists() and path != path.parent:
        path = path.parent
    return path


def write_tensors(out, source: Path, placed, lay: Layout, hasher: PayloadHasher) -> None:
    """Widen every tensor to float32 in canonical order; feed data and padding to `hasher`."""
    pos = lay.data_offset
    for (spec, src_off), entry in zip(placed, lay.entries, strict=True):
        pad = bytes(entry.data_offset - pos)
        if pad:
            out.write(pad)
            hasher.update(pad)
        numel = math.prod(spec.shape)
        src = np.memmap(source, dtype="<u2", mode="r", offset=src_off, shape=(numel,))
        try:
            for i in range(0, numel, CHUNK_ELEMENTS):
                wide = src[i : i + CHUNK_ELEMENTS].astype("<u4") << 16
                mv = memoryview(wide).cast("B")
                out.write(mv)
                hasher.update(mv)
        finally:
            del src
        pos = entry.data_offset + entry.byte_length
    if pos != lay.file_size:
        raise ConvertError([f"layout ends at {lay.file_size}, tensors end at {pos}"])


def _sha256_of(path: Path, size: int) -> str:
    with open(path, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
        if len(mm) != size:
            raise ConvertError([f"{path}: expected {size} bytes actual {len(mm)}"])
        return hash_payload(mm, 0, size).hex()


def convert(source: Path, out_dir: Path, config: Path) -> str:
    specs = canonical_tensors()
    header, data_start, src_size = read_safetensors_header(source)
    placed = validate_header(header, data_start, src_size, specs)
    floats = config_floats(config)

    source_sha = bytes.fromhex(sha256_file(source))
    lay = layout(specs)
    directory = pack_directory(lay)
    hc = header_checksum(pack_header(header_values(lay, floats, source_sha)), directory)
    head = pack_header(header_values(lay, floats, source_sha, hc))

    available = free_bytes(_existing_ancestor(out_dir))
    if available < lay.file_size:
        raise ConvertError([f"need {lay.file_size} bytes, available {available} bytes"])
    out_dir.mkdir(parents=True, exist_ok=True)
    final = out_dir / OUT_NAME

    hasher = PayloadHasher()
    with atomic_output(final) as out:
        out.write(head)
        out.write(directory)
        out.write(bytes(lay.data_offset - HEADER_SIZE - len(directory)))
        write_tensors(out, source, placed, lay, hasher)
        if out.tell() != lay.file_size or hasher.count != lay.file_size - lay.data_offset:
            raise ConvertError([f"wrote {out.tell()} bytes, layout says {lay.file_size}"])
        payload = hasher.digest()
        out.seek(_PAYLOAD_SHA_OFFSET)
        out.write(payload)
        out.flush()
        file_sha = _sha256_of(temp_path(final), lay.file_size)

    elements = sum(math.prod(s.shape) for s in specs)
    return (
        f"WEIGHTS: tensors={len(lay.entries)} elements={elements} bytes={lay.file_size} "
        f"payload_sha256={payload.hex()} sha256={file_sha}"
    )


def main(argv: list[str] | None = None) -> int:
    install_signal_cleanup()
    parser = argparse.ArgumentParser(
        prog="tools.convert_weights", description=__doc__.split("\n")[0]
    )
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE)
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT_DIR)
    args = parser.parse_args(argv)
    try:
        print(convert(args.source, args.out_dir, DEFAULT_CONFIG), flush=True)
    except ConvertError as exc:
        for line in exc.lines:
            print(f"WEIGHTS: error: {line}")
        return 1
    except UsageError as exc:
        print(f"WEIGHTS: error: {exc}")
        return exc.status
    except Interrupted as exc:
        print(f"WEIGHTS: interrupted by signal {exc.signum}", flush=True)
        return exc.exit_status
    except Exception as exc:  # one line, never a traceback
        print(f"WEIGHTS: error: {type(exc).__name__}: {exc}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
