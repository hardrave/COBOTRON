"""Fixed-layout binary records shared by the Weight_File and the Tokenizer_File.

A record is described by a tuple of `Field`s. Every multi-byte number is
little-endian. The type names are the ones of the type legend in the Format_Docs:

- `bytes[n]`: n raw bytes, no endianness
- `i32`: signed 32-bit two's complement, LE
- `u32`: unsigned 32-bit, LE
- `u64`: unsigned 64-bit, LE
- `f64`: IEEE 754 binary64, LE (packed and unpacked bit for bit, NaN payloads included)
"""

from __future__ import annotations

import re
import struct
from dataclasses import dataclass

# Scalar type name -> struct format (always little-endian, no padding).
TYPES = {
    "i32": "<i",
    "u32": "<I",
    "u64": "<Q",
    "f64": "<d",
}

_BYTES_TYPE = re.compile(r"bytes\[([1-9][0-9]*)\]")


@dataclass(frozen=True)
class Field:
    name: str
    offset: int
    size: int
    type: str  # a key of TYPES, or "bytes[<size>]"
    meaning: str

    def __post_init__(self) -> None:
        if type_size(self.type) != self.size:
            raise ValueError(f"field {self.name}: type {self.type} does not have size {self.size}")


def type_size(type_name: str) -> int:
    """Size in bytes of a type name from the legend."""
    if type_name in TYPES:
        return struct.calcsize(TYPES[type_name])
    m = _BYTES_TYPE.fullmatch(type_name)
    if m is None:
        raise ValueError(f"unknown field type {type_name!r}")
    return int(m.group(1))


def endianness(type_name: str) -> str:
    """`LE` for numbers, `n/a` for byte arrays, as in the Format_Docs tables."""
    return "LE" if type_name in TYPES else "n/a"


def pack_fields(fields: tuple[Field, ...], values: dict, size: int) -> bytes:
    """Pack `values` (field name -> value) into a record of `size` bytes.

    Numbers are given as Python ints or floats, byte arrays as bytes of exactly
    the field size. A field whose name starts with `reserved` may be left out and
    is then written as zero bytes. Bytes covered by no field are zero.
    """
    unknown = set(values) - {f.name for f in fields}
    if unknown:
        raise ValueError(f"unknown fields: {', '.join(sorted(unknown))}")
    out = bytearray(size)
    for f in fields:
        if f.offset < 0 or f.offset + f.size > size:
            raise ValueError(f"field {f.name} lies outside a {size}-byte record")
        if f.name not in values:
            if f.name.startswith("reserved"):
                continue
            raise ValueError(f"missing field {f.name}")
        v = values[f.name]
        if f.type in TYPES:
            try:
                struct.pack_into(TYPES[f.type], out, f.offset, v)
            except struct.error as e:
                raise ValueError(f"field {f.name}: {v!r} is not a valid {f.type}: {e}") from None
        else:
            if not isinstance(v, bytes | bytearray) or len(v) != f.size:
                raise ValueError(f"field {f.name}: expected {f.size} bytes, got {v!r:.80}")
            out[f.offset : f.offset + f.size] = v
    return bytes(out)


def unpack_fields(fields: tuple[Field, ...], data: bytes) -> dict:
    """Unpack every field of the record in `data` into a dict, in field order."""
    mv = memoryview(data)
    values = {}
    for f in fields:
        if f.offset + f.size > len(mv):
            raise ValueError(f"field {f.name} lies outside a {len(mv)}-byte record")
        if f.type in TYPES:
            (values[f.name],) = struct.unpack_from(TYPES[f.type], mv, f.offset)
        else:
            values[f.name] = bytes(mv[f.offset : f.offset + f.size])
    return values
