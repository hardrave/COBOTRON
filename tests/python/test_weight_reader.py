"""Tests for the Weight_Reader, `tools.weight_format.open_weights` (Requirement 9).

Sections, run in this order by `main`:

- Property 4: the header and directory codec round-trips generated values
  (u64, i32, any f64 bit pattern including NaN payloads and -0.0, any 32-byte
  digests; directory entries with 1 to 63 printable ASCII names and any u64
  dims and offsets), and the Weight_Reader returns, for the real
  `models/cobotron/weights.bin` opened with `verify_payload=False`, exactly the
  values the converter writes for the real checkpoint.
- Property 5: the Weight_Reader names the earliest failing check, over the
  whole corruption catalogue of the design (17 single cases), all 105 ordered
  pairs of checks, with `verify_payload=True` and `False`, on sparse full-size
  synthetic Weight_Files from `synthetic_weights.py`.
- Property 27: the Payload_Checksum functions over generated buffers of 0 to
  4 MiB: `hash_payload` and the converter's `PayloadHasher` (fed the range
  split at arbitrary boundaries) equal `hashlib.sha256`, single-byte changes
  inside the range change the digest and outside it do not. No Weight_File is
  opened here: the real-file legs are the layout test (independent hashlib
  loop) and the content test (`open_weights` with `verify_payload=True`).

The real `models/cobotron/weights.bin` is opened only read-only, by the
Property 4 round trip; its inode, size and modification time are compared
before and after each section.
"""

from __future__ import annotations

import hashlib
import itertools
import os
import random
import struct
import time

import numpy as np
import synthetic_weights as sw
from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.binfmt import TYPES
from tools.checkpoint import REPO_ROOT
from tools.convert_weights import (
    DEFAULT_CONFIG,
    DEFAULT_SOURCE,
    PayloadHasher,
    config_floats,
    header_values,
)
from tools.weight_format import (
    CHECK_ORDER,
    DIR_ENTRY_FIELDS,
    DIR_ENTRY_SIZE,
    HEADER_FIELDS,
    HEADER_SIZE,
    M1_LAYOUT,
    MAX_NDIM,
    NAME_SIZE,
    DirEntry,
    Layout,
    WeightFormatError,
    hash_payload,
    header_checksum,
    open_weights,
    pack_dir_entry,
    pack_directory,
    pack_header,
    unpack_dir_entry,
    unpack_header,
)

REAL_WEIGHTS = REPO_ROOT / "models" / "cobotron" / "weights.bin"

OK = "ok"


def _real_stat() -> tuple[int, int, int] | None:
    try:
        st = os.stat(REAL_WEIGHTS)
    except FileNotFoundError:
        return None
    return (st.st_ino, st.st_size, st.st_mtime_ns)


_MAX_ALLOCATED = [0]  # largest st_blocks * 512 of any synthetic file, for the report


def _outcome(path, verify_payload: bool, image: sw.Image | None = None) -> str:
    """`ok`, the failed check name, or a description of an unexpected exception.

    On success the opened file is checked against `image` (header bytes and
    directory), then closed.
    """
    _MAX_ALLOCATED[0] = max(_MAX_ALLOCATED[0], os.stat(path).st_blocks * 512)
    try:
        w = open_weights(path, verify_payload=verify_payload)
    except WeightFormatError as exc:
        return exc.check
    except Exception as exc:  # anything but WeightFormatError is a reader bug
        return f"unexpected {type(exc).__name__}: {exc}"
    try:
        if image is not None:
            if w.header != unpack_header(image.prefix):
                return "opened, but header values differ from the synthetic file"
            if w.entries != sw.LAYOUT.entries:
                return "opened, but directory entries differ from the layout"
        return OK
    finally:
        w.close()


# --- Property 4 ---------------------------------------------------------------

U64 = st.integers(0, 2**64 - 1)
I32 = st.integers(0, 2**31 - 1)  # the value range of Requirement 7 criterion 3

# f64 bit patterns that a plain integer draw rarely hits: both zeros, both
# infinities, quiet and signalling NaNs with and without payload and sign,
# the smallest subnormal and the largest finite value.
SPECIAL_F64_BITS = (
    0x0000000000000000,
    0x8000000000000000,  # -0.0
    0x7FF0000000000000,  # +inf
    0xFFF0000000000000,  # -inf
    0x7FF8000000000000,  # quiet NaN
    0xFFF8000000000000,  # negative quiet NaN
    0x7FF8000000000001,  # quiet NaN with payload
    0x7FF0000000000001,  # signalling NaN, smallest payload
    0x7FF4000000000000,  # signalling NaN
    0xFFF7FFFFFFFFFFFF,  # negative signalling NaN, largest payload
    0xFFFFFFFFFFFFFFFF,  # all bits set
    0x0000000000000001,  # smallest subnormal
    0x7FEFFFFFFFFFFFFF,  # largest finite
)
F64_BITS = st.one_of(st.sampled_from(SPECIAL_F64_BITS), U64)


def _float_from_bits(bits: int) -> float:
    (value,) = struct.unpack("<d", bits.to_bytes(8, "little"))
    return value


def _value_bytes(field, value) -> bytes:
    """`value` written as `field` with int.to_bytes (f64: its IEEE bit pattern)."""
    if field.type == "u64":
        return value.to_bytes(8, "little")
    if field.type == "i32":
        return value.to_bytes(4, "little", signed=True)
    if field.type == "f64":
        if not isinstance(value, float):
            raise TypeError(f"{field.name}: {value!r} is not a float")
        return struct.pack("<d", value)
    if field.type not in TYPES:
        return bytes(value)
    raise ValueError(f"field {field.name}: type {field.type} is not in the Weight_File legend")


def _field_strategy(field):
    """(value to pack, expected little-endian bytes) for one header field.

    A `reserved` field draws either None (left out, so packed as zeros) or any
    bytes of its size.
    """
    if field.type == "u64":
        return U64.map(lambda v: (v, v.to_bytes(8, "little")))
    if field.type == "i32":
        return I32.map(lambda v: (v, v.to_bytes(4, "little", signed=True)))
    if field.type == "f64":
        return F64_BITS.map(lambda b: (_float_from_bits(b), b.to_bytes(8, "little")))
    if field.type in TYPES:
        raise ValueError(f"field {field.name}: type {field.type} is not in the Weight_File legend")
    raw = st.binary(min_size=field.size, max_size=field.size).map(lambda b: (b, b))
    if field.name.startswith("reserved"):
        return st.one_of(st.just((None, bytes(field.size))), raw)
    return raw


HEADER_VALUE_SETS = st.fixed_dictionaries({f.name: _field_strategy(f) for f in HEADER_FIELDS})

NAMES = st.integers(1, NAME_SIZE - 1).flatmap(
    lambda n: st.text(
        alphabet=st.characters(min_codepoint=0x21, max_codepoint=0x7E), min_size=n, max_size=n
    )
)
DIR_ENTRIES = st.builds(
    DirEntry,
    name=NAMES,
    ndim=st.sampled_from((1, 2)),
    dims=st.tuples(*([U64] * MAX_NDIM)),
    data_offset=U64,
    byte_length=U64,
)


def _entry_bytes(e: DirEntry) -> bytes:
    """The 128-byte entry for `e`, placed by DIR_ENTRY_FIELDS offsets with int.to_bytes."""
    values = {
        "name": e.name.encode("ascii").ljust(NAME_SIZE, b"\0"),
        "ndim": e.ndim,
        "data_offset": e.data_offset,
        "byte_length": e.byte_length,
        **{f"dim{k}": d for k, d in enumerate(e.dims)},
    }
    out = bytearray(DIR_ENTRY_SIZE)
    for f in DIR_ENTRY_FIELDS:
        if f.name in values:
            out[f.offset : f.offset + f.size] = _value_bytes(f, values[f.name])
    return bytes(out)


def _header_differences(got: dict, want: dict) -> list[str]:
    """Fields whose bytes (f64: bit patterns) differ, as `name: got <hex> expected <hex>`."""
    diffs = []
    if list(got) != [f.name for f in HEADER_FIELDS]:
        diffs.append(f"field names {list(got)}")
    for f in HEADER_FIELDS:
        try:
            g = _value_bytes(f, got.get(f.name))
        except (TypeError, AttributeError, OverflowError) as exc:
            diffs.append(f"{f.name}: {got.get(f.name)!r:.80} ({exc})")
            continue
        w = _value_bytes(f, want[f.name])
        if g != w:
            diffs.append(f"{f.name}: got {g.hex()} expected {w.hex()}")
    return diffs


def _sha256_of(path) -> bytes:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while block := f.read(8 << 20):
            h.update(block)
    return h.digest()


def _bad_views(w) -> list[str]:
    """Tensors whose view is not little-endian float32 shaped as its entry."""
    bad = []
    for e in w.entries:
        view = w.tensor(e.name)
        if view.dtype != np.dtype("<f4") or view.shape != e.dims[: e.ndim]:
            bad.append(f"{e.name}: {view.dtype} {view.shape}, expected <f4 {e.dims[: e.ndim]}")
    return bad


def _real_file_round_trip(run: Run, title: str) -> None:
    """The converter's values for the real checkpoint, read back by the Weight_Reader."""
    if not run.check(REAL_WEIGHTS.is_file(), f"{title}: {REAL_WEIGHTS} is missing (make convert)"):
        return
    real_before = _real_stat()
    with open(REAL_WEIGHTS, "rb") as f:
        raw = f.read(M1_LAYOUT.data_offset)

    # What the converter writes: header_values over the M1 layout, the config
    # floats and the source digest, then the Header_Checksum. The stored
    # Payload_Checksum is taken from the file: recomputing it reads 4.9 GB,
    # and the weight content test verifies it in the same `make test` run.
    want = header_values(M1_LAYOUT, config_floats(DEFAULT_CONFIG), _sha256_of(DEFAULT_SOURCE))
    fields = {f.name: f for f in HEADER_FIELDS}
    pay = fields["payload_sha256"]
    want["payload_sha256"] = raw[pay.offset : pay.offset + pay.size]
    want["reserved"] = bytes(fields["reserved"].size)
    directory = pack_directory(M1_LAYOUT)
    want["header_checksum"] = header_checksum(pack_header(want), directory)
    on_disk = {f.name: raw[f.offset : f.offset + f.size] for f in HEADER_FIELDS}
    diffs = [
        f"{f.name}: file {on_disk[f.name].hex()} converter {_value_bytes(f, want[f.name]).hex()}"
        for f in HEADER_FIELDS
        if on_disk[f.name] != _value_bytes(f, want[f.name])
    ]
    run.check(not diffs, f"{title}: real header bytes differ from the converter's values: {diffs}")
    dir_end = HEADER_SIZE + len(directory)
    if raw[HEADER_SIZE:dir_end] != directory:
        i = next(k for k in range(len(directory)) if raw[HEADER_SIZE + k] != directory[k])
        run.check(
            False,
            f"{title}: real directory differs from the converter's layout, first at entry "
            f"{i // DIR_ENTRY_SIZE} byte {i % DIR_ENTRY_SIZE}",
        )

    try:
        w = open_weights(REAL_WEIGHTS, verify_payload=False)
    except WeightFormatError as exc:
        run.check(False, f"{title}: open_weights(verify_payload=False) rejected the file: {exc}")
        return
    try:
        diffs = _header_differences(w.header, want)
        run.check(not diffs, f"{title}: Weight_Reader header differs from the converter's: {diffs}")
        run.check(
            w.entries == M1_LAYOUT.entries,
            f"{title}: Weight_Reader entries differ from the converter's layout",
        )
        bad = _bad_views(w)
        run.check(not bad, f"{title}: {len(bad)} tensor views wrong, first {bad[:3]}")
    finally:
        w.close()
    real_after = _real_stat()
    run.check(
        real_before == real_after,
        f"{title}: {REAL_WEIGHTS} (st_ino, st_size, st_mtime_ns) "
        f"changed from {real_before} to {real_after}",
    )


# Feature: m1-toolchain-conversion, Property 4: Weight header and directory codec round trip
def property_4_codec_round_trip(run: Run) -> None:
    """**Validates: Requirements 9.4, 9.1, 7.2, 7.4**"""
    title = "Property 4: weight header and directory codec round trip"
    failures_before = run.failures

    @PBT
    @given(HEADER_VALUE_SETS)
    def header_values_round_trip(drawn: dict) -> None:
        values = {k: v for k, (v, _) in drawn.items() if v is not None}
        want = {k: b for k, (_, b) in drawn.items()}
        packed = pack_header(values)
        assert len(packed) == HEADER_SIZE, f"packed header is {len(packed)} bytes"
        for f in HEADER_FIELDS:
            got = packed[f.offset : f.offset + f.size]
            assert got == want[f.name], (
                f"{f.name} at {f.offset}: packed {got.hex()} expected {want[f.name].hex()}"
            )
        got_values = unpack_header(packed)
        assert list(got_values) == [f.name for f in HEADER_FIELDS], list(got_values)
        for f in HEADER_FIELDS:
            g = _value_bytes(f, got_values[f.name])
            assert g == want[f.name], f"{f.name}: unpacked {g.hex()} expected {want[f.name].hex()}"

    run.property(header_values_round_trip, f"{title} (a): values -> header -> values")

    @PBT
    @given(st.binary(min_size=HEADER_SIZE, max_size=HEADER_SIZE))
    def header_bytes_round_trip(raw: bytes) -> None:
        again = pack_header(unpack_header(raw))
        assert again == raw, (
            f"first difference at byte {next(i for i in range(HEADER_SIZE) if again[i] != raw[i])}"
        )

    run.property(header_bytes_round_trip, f"{title} (b): any 512 bytes -> values -> same bytes")

    @PBT
    @given(st.lists(DIR_ENTRIES, min_size=1, max_size=8))
    def directory_round_trip(entries: list[DirEntry]) -> None:
        lay = Layout((), tuple(entries), HEADER_SIZE, 0, 0)
        blob = pack_directory(lay)
        assert len(blob) == len(entries) * DIR_ENTRY_SIZE, f"directory is {len(blob)} bytes"
        for i, e in enumerate(entries):
            chunk = blob[i * DIR_ENTRY_SIZE : (i + 1) * DIR_ENTRY_SIZE]
            assert chunk == pack_dir_entry(e), f"entry {i}: pack_directory != pack_dir_entry"
            assert chunk == _entry_bytes(e), f"entry {i}: {chunk.hex()} != {_entry_bytes(e).hex()}"
            got = unpack_dir_entry(chunk)
            assert got == e, f"entry {i}: unpacked {got} expected {e}"

    run.property(directory_round_trip, f"{title} (c): directory entries -> bytes -> entries")

    _real_file_round_trip(run, f"{title} (d): real Weight_File")
    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


# Feature: m1-toolchain-conversion, Property 5: The Weight_Reader names the earliest failing check
def property_5_earliest_failing_check(run: Run) -> None:
    """**Validates: Requirements 9.3, 9.5, 9.8, 9.9, 9.10**"""
    title = "Property 5: the Weight_Reader names the earliest failing check"
    failures_before = run.failures
    real_before = _real_stat()

    t0 = time.monotonic()
    digest = sw.zero_payload_digest()
    print(f"zero-payload digest {digest.hex()} ({time.monotonic() - t0:.1f} s)", flush=True)

    # The catalogue covers every check; header_checksum and payload_checksum
    # have their (a) and (b) cases (Requirement 9 criterion 5).
    labels = [c.label for c in sw.CATALOGUE]
    run.check(len(sw.CATALOGUE) == 17, f"{title}: catalogue has {len(sw.CATALOGUE)} cases, not 17")
    run.check(len(set(labels)) == len(labels), f"{title}: duplicate catalogue labels {labels}")
    for check in CHECK_ORDER:
        want = 2 if check in ("header_checksum", "payload_checksum") else 1
        got = len(sw.cases_for(check))
        run.check(got == want, f"{title}: {check} has {got} catalogue cases, expected {want}")

    try:
        # Baseline: opens with both settings; the True run also confirms the
        # cached zero-payload digest.
        base = sw.build_image((), digest)
        with sw.sparse_file(base, "baseline") as path:
            for verify in (True, False):
                got = _outcome(path, verify, base)
                run.check(got == OK, f"{title}: baseline verify_payload={verify}: {got}")

        # Single cases: rejected with exactly their check; with
        # verify_payload=False the same, except payload cases open.
        for case in sw.CATALOGUE:
            image = sw.build_image((case,), digest)
            with sw.sparse_file(image, case.label) as path:
                for verify in (True, False):
                    want = OK if (case.check == "payload_checksum" and not verify) else case.check
                    got = _outcome(path, verify, image)
                    run.check(
                        got == want,
                        f"{title}: {case.label} ({case.description}) "
                        f"verify_payload={verify}: expected {want}, got {got}",
                    )

        # All ordered pairs (c1 before c2): rejected with c1 under both settings.
        pairs = list(itertools.combinations(CHECK_ORDER, 2))
        run.check(len(pairs) == 105, f"{title}: {len(pairs)} ordered pairs, not 105")
        for c1, c2 in pairs:
            k1, k2 = sw.cases_for(c1)[0], sw.cases_for(c2)[0]
            image = sw.build_image((k1, k2), digest)
            with sw.sparse_file(image, f"{c1}+{c2}") as path:
                for verify in (True, False):
                    got = _outcome(path, verify)
                    run.check(
                        got == c1,
                        f"{title}: {k1.label} + {k2.label} verify_payload={verify}: "
                        f"expected {c1}, got {got}",
                    )
    except sw.SparseFilesUnsupported as exc:
        run.check(False, f"{title}: {exc}")

    leftovers = sorted(p.name for p in sw.TMP_DIR.glob("weights-*.bin"))
    run.check(not leftovers, f"{title}: synthetic files left in {sw.TMP_DIR}: {leftovers}")
    real_after = _real_stat()
    run.check(
        real_before == real_after,
        f"{title}: {REAL_WEIGHTS} (st_ino, st_size, st_mtime_ns) "
        f"changed from {real_before} to {real_after}",
    )
    print(f"largest synthetic file allocation: {_MAX_ALLOCATED[0]} bytes", flush=True)
    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


# --- Property 27 --------------------------------------------------------------

MAX_BUFFER = 4 << 20
MAX_CHUNK = 1 << 20
# A chunk size is drawn from [max(1, ceil(length / MAX_UPDATES)), 1 MiB], so a
# 1-byte chunk is drawn for ranges up to 64 KiB and no case makes more than
# 65,536 Python-level update calls (about 30 ms). hash_payload's loop does not
# depend on the buffer size, only on chunk versus range boundaries.
MAX_UPDATES = 1 << 16
MAX_SPLITS = 32


@st.composite
def payload_cases(draw):
    """(buf, start, end, chunk): random bytes from a drawn seed, since hypothesis
    cannot draw 4 MiB of bytes itself; sizes are biased to small and boundary values.
    """
    n = draw(
        st.one_of(
            st.integers(0, 4096),
            st.sampled_from((MAX_CHUNK - 1, MAX_CHUNK, MAX_CHUNK + 1, MAX_BUFFER)),
            st.integers(0, MAX_BUFFER),
        )
    )
    seed = draw(st.integers(0, 2**32 - 1))
    buf = random.Random(seed).randbytes(n)
    start = draw(st.integers(0, n))
    end = draw(st.integers(start, n))
    lo = max(1, -(-(end - start) // MAX_UPDATES))
    chunk = draw(st.one_of(st.integers(lo, MAX_CHUNK), st.sampled_from((lo, MAX_CHUNK))))
    return buf, start, end, chunk


def _piece(buf: bytes, a: int, b: int, kind: int):
    """buf[a:b] as bytes (padding), a memoryview, or a little-endian uint32 array
    (a widened tensor block, when the length allows), as write_tensors passes them.
    """
    if kind == 0:
        return buf[a:b]
    if kind == 1 or (b - a) % 4:
        return memoryview(buf)[a:b]
    return np.frombuffer(buf, dtype="<u4", count=(b - a) // 4, offset=a)


# Feature: m1-toolchain-conversion, Property 27: Payload_Checksum round trip and single-byte detection  # noqa: E501
def property_27_payload_checksum(run: Run) -> None:
    """**Validates: Requirements 7.12, 9.3, 9.4, 9.11**"""
    title = "Property 27: Payload_Checksum round trip and single-byte detection"
    failures_before = run.failures

    @PBT
    @given(payload_cases())
    def hash_payload_equals_sha256(case) -> None:
        buf, start, end, chunk = case
        want = hashlib.sha256(buf[start:end]).digest()
        got = hash_payload(buf, start, end, chunk)
        assert got == want, f"len {len(buf)} [{start}, {end}) chunk {chunk}: {got.hex()}"
        got_ba = hash_payload(bytearray(buf), start, end, chunk)
        assert got_ba == want, f"bytearray input: {got_ba.hex()} != {want.hex()}"

    run.property(hash_payload_equals_sha256, f"{title} (a): hash_payload == hashlib.sha256")

    @PBT
    @given(payload_cases(), st.data())
    def streaming_hasher_equals_sha256(case, data) -> None:
        buf, start, end, _ = case
        cuts = data.draw(st.lists(st.integers(start, end), max_size=MAX_SPLITS), label="cuts")
        bounds = [start, *sorted(cuts), end]
        kinds = data.draw(
            st.lists(st.integers(0, 2), min_size=len(bounds) - 1, max_size=len(bounds) - 1),
            label="kinds",
        )
        h = PayloadHasher()
        for (a, b), kind in zip(itertools.pairwise(bounds), kinds, strict=True):
            h.update(_piece(buf, a, b, kind))
        want = hashlib.sha256(buf[start:end]).digest()
        assert h.count == end - start, f"count {h.count}, fed {end - start} bytes"
        assert h.digest() == want, f"split at {bounds}: {h.digest().hex()} != {want.hex()}"

    run.property(
        streaming_hasher_equals_sha256,
        f"{title} (b): PayloadHasher over arbitrary splits == hashlib.sha256",
    )

    @PBT
    @given(payload_cases(), st.data())
    def single_byte_changes(case, data) -> None:
        buf, start, end, chunk = case
        base = hash_payload(buf, start, end, chunk)
        changed = bytearray(buf)
        if end > start:
            p = data.draw(st.integers(start, end - 1), label="inside")
            changed[p] ^= data.draw(st.integers(1, 255), label="xor")
            got = hash_payload(changed, start, end, chunk)
            assert got != base, f"byte {p} inside [{start}, {end}) changed, digest did not"
            changed[p] = buf[p]
        outside = [r for r in (range(0, start), range(end, len(buf))) if len(r)]
        if outside:
            r = data.draw(st.sampled_from(outside), label="side")
            p = data.draw(st.integers(r.start, r.stop - 1), label="outside")
            changed[p] ^= data.draw(st.integers(1, 255), label="xor")
            got = hash_payload(changed, start, end, chunk)
            assert got == base, f"byte {p} outside [{start}, {end}) changed the digest"

    run.property(single_byte_changes, f"{title} (c): single-byte changes inside and outside")

    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_4_codec_round_trip(run)
    property_5_earliest_failing_check(run)
    property_27_payload_checksum(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
