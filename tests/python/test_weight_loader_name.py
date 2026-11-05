"""Property 4 of M3: unknown or pre-load names are rejected.

Drives `build/weight-loader-harness` (task 4.1, extended in task 4.6) with two
operations that exercise the Weight_Loader's `WL-TENSOR-PTR` lookup:

  op 3 NAME    : WL-LOAD the committed weight file, then WL-TENSOR-PTR a name
                 that is not one of the 146 canonical tensor names. Covers the
                 unknown-name cases of R6.5: random non-canonical names, the
                 empty name, wrong-case names, and one-byte-off names.
  op 4 PRELOAD : WL-TENSOR-PTR a name in a fresh process that has run no
                 successful WL-LOAD. Covers R6.6: a lookup before a successful
                 load must miss.

For every such case the loader must set the pointer NULL, both dims 0, and the
Result_Code (RETURN-CODE) -1. The committed file is valid, so op 3 always loads
successfully and the -1 comes from the lookup, not the load.

The harness exchanges fixed-length binary records with no padding, matching the
COBOL `RECORDING MODE F` records; Python packs/unpacks them with struct "<".
Tensor names are packed space-padded to 64 bytes, because `WL-TENSOR-PTR` trims
trailing spaces to find the name length (a NUL-padded name would make the loader
treat the NUL bytes as part of the name).
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import assume, given
from hypothesis import strategies as st

from tools.weight_format import NAME_SIZE, canonical_tensors

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "weight-loader-harness"
WEIGHTS = REPO_ROOT / "models" / "cobotron" / "weights.bin"

# Input record: op (i32), pathlen (i32), elem (u64), name (64 bytes),
# path (4096 bytes), buf (19200 bytes). Name lookup uses ops 3 and 4.
IN_FORMAT = "<iiQ64s4096s19200s"
IN_SIZE = struct.calcsize(IN_FORMAT)
OP_NAME = 3
OP_NAME_PRELOAD = 4

# Output record: rc (i32), ptrnull (i32), dim0 (i32), dim1 (i32),
# cklow (u64), ckhigh (u64), value (f32). No padding.
OUT_FORMAT = "<iiiiQQf"
OUT_SIZE = struct.calcsize(OUT_FORMAT)

CANONICAL_NAMES = frozenset(t.name for t in canonical_tensors())


class NameResult:
    """The unpacked lookup output record the driver asserts against."""

    def __init__(self, raw: bytes) -> None:
        fields = struct.unpack(OUT_FORMAT, raw)
        self.rc = fields[0]
        self.ptrnull = fields[1]
        self.dim0 = fields[2]
        self.dim1 = fields[3]

    def is_reject(self) -> bool:
        """A proper miss: NULL pointer, both dims 0, Result_Code -1."""
        return self.ptrnull == 1 and self.dim0 == 0 and self.dim1 == 0 and self.rc == -1


def _pack_name(name: str) -> bytes:
    """Space-pad a name to exactly 64 bytes (the loader trims trailing spaces)."""
    encoded = name.encode("ascii")
    assert len(encoded) <= NAME_SIZE, f"name {name!r} is {len(encoded)} bytes, over {NAME_SIZE}"
    return encoded.ljust(NAME_SIZE, b" ")


def run_lookup(tmp: Path, name: str, *, preload: bool) -> NameResult:
    """Drive the harness name lookup for `name`; op 4 skips the load, op 3 loads first."""
    op = OP_NAME_PRELOAD if preload else OP_NAME
    path_bytes = b"" if preload else str(WEIGHTS).encode("utf-8")
    assert len(path_bytes) <= 4096, "weight path does not fit the 4096-byte path field"
    record = struct.pack(IN_FORMAT, op, len(path_bytes), 0, _pack_name(name), path_bytes, b"")
    assert len(record) == IN_SIZE, f"input record is {len(record)} bytes, expected {IN_SIZE}"

    in_path = tmp / "in.bin"
    out_path = tmp / "out.bin"
    in_path.write_bytes(record)
    env = {**os.environ, "COBOTRON_HARNESS_IN": str(in_path), "COBOTRON_HARNESS_OUT": str(out_path)}
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, check=False)
    assert proc.returncode == 0, f"harness exited {proc.returncode}: {proc.stderr.decode()!r}"
    raw = out_path.read_bytes()
    assert len(raw) == OUT_SIZE, f"output record is {len(raw)} bytes, expected {OUT_SIZE}"
    return NameResult(raw)


# Printable ASCII excluding space (names are space-trimmed), 0 to 63 bytes so the
# packed name fits the 64-byte field and the generated string is a valid name.
_name_chars = st.characters(min_codepoint=0x21, max_codepoint=0x7E)
_names = st.text(alphabet=_name_chars, min_size=0, max_size=63)


# Feature: m3-weight-loader-oracle, Property 4: Unknown or pre-load names are rejected  # noqa: E501
def property_4_unknown_or_preload_rejected(run: Run) -> None:
    """**Validates: Requirements 6.5, 6.6**"""
    title = "Property 4: Unknown or pre-load names are rejected"
    failures_before = run.failures

    missing = f"{title}: {HARNESS} is missing (make build/weight-loader-harness)"
    if not run.check(HARNESS.is_file(), missing):
        return
    if not run.check(WEIGHTS.is_file(), f"{title}: {WEIGHTS} is missing (make convert)"):
        return

    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)

        # Fixed cases: the empty name, each canonical name swapcased, and a
        # canonical name read before any load (R6.6). All must be rejected.
        res = run_lookup(tmp, "", preload=False)
        run.check(res.is_reject(), f"{title}: empty name not rejected (got {vars(res)})")

        for cname in ("tok_embeddings", "layer.0.wq", "norm"):
            wrong = cname.swapcase()
            if wrong in CANONICAL_NAMES:
                continue
            res = run_lookup(tmp, wrong, preload=False)
            run.check(
                res.is_reject(),
                f"{title}: wrong-case name {wrong!r} not rejected (got {vars(res)})",
            )

        # Pre-load lookups miss even for a real canonical name (R6.6).
        for cname in ("tok_embeddings", "layer.0.wq", "norm"):
            res = run_lookup(tmp, cname, preload=True)
            run.check(
                res.is_reject(),
                f"{title}: pre-load lookup of {cname!r} not rejected (got {vars(res)})",
            )

    @PBT
    @given(_names)
    def non_canonical_rejected(name: str) -> None:
        assume(name not in CANONICAL_NAMES)
        with tempfile.TemporaryDirectory() as d:
            res = run_lookup(Path(d), name, preload=False)
        assert res.is_reject(), f"non-canonical name {name!r} not rejected: {vars(res)}"

    run.property(non_canonical_rejected, f"{title} (random non-canonical names)")

    @PBT
    @given(st.sampled_from(sorted(CANONICAL_NAMES)), st.integers(min_value=0), st.integers(0, 93))
    def one_byte_off_rejected(name: str, pos: int, delta: int) -> None:
        # Change one character of a canonical name to a different printable byte.
        i = pos % len(name)
        orig = ord(name[i])
        repl = 0x21 + ((orig - 0x21 + 1 + delta) % 94)
        mangled = name[:i] + chr(repl) + name[i + 1 :]
        assume(mangled not in CANONICAL_NAMES)
        with tempfile.TemporaryDirectory() as d:
            res = run_lookup(Path(d), mangled, preload=False)
        assert res.is_reject(), f"one-byte-off name {mangled!r} not rejected: {vars(res)}"

    run.property(one_byte_off_rejected, f"{title} (one-byte-off canonical names)")

    @PBT
    @given(_names)
    def preload_always_rejected(name: str) -> None:
        with tempfile.TemporaryDirectory() as d:
            res = run_lookup(Path(d), name, preload=True)
        assert res.is_reject(), f"pre-load lookup of {name!r} not rejected: {vars(res)}"

    run.property(preload_always_rejected, f"{title} (random names before any load)")

    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_4_unknown_or_preload_rejected(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
