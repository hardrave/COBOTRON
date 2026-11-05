"""Property 3 of M3: valid tensor reads are bit-exact and the dims are correct.

Drives `build/weight-loader-harness` (tasks 4.1/4.3/4.4) with its READ op
(op 2): the harness `WL-LOAD`s the committed Weight_File, `WL-TENSOR-PTR`s a
tensor by name, then reads the float32 at `mapping start + data_offset +
4 * element_index` directly through the loader's pointer (no copy). For any
valid (tensor, element index) the value the loader reads must be bit-for-bit
identical to the Weight_Reader's value for the same element, and the reported
dims must be the canonical dims (2-D -> dim0 rows, dim1 cols; 1-D -> dim0, 0).

The reference comes from `tools.weight_format.open_weights`, opened once with
`verify_payload=False` (the committed file's payload checksum is covered by the
Weight_Reader suite and the M3 bit-exact spot-check; skipping it here avoids
hashing the 4.9 GB payload on every driver run). Each example is one harness
spawn; a `WL-LOAD` maps the file (zero-copy) and runs only the 14 structural
checks (no payload hash), so the fast profile's ~50 spawns stay well under a
minute and no batching is needed.

The harness exchanges fixed-length binary records with no padding, matching the
COBOL `RECORDING MODE F` records; Python packs/unpacks them with struct "<".
The tensor name is passed space-padded to 64 bytes because `WL-TENSOR-PTR`
matches the trimmed (trailing-space-stripped) caller name.
"""

from __future__ import annotations

import math
import os
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.weight_format import TensorSpec, canonical_tensors, open_weights

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "weight-loader-harness"
WEIGHTS = REPO_ROOT / "models" / "cobotron" / "weights.bin"

# Input record: op (i32), pathlen (i32), elem (u64), name (64 bytes),
# path (4096 bytes), buf (19200 bytes). READ is op 2.
IN_FORMAT = "<iiQ64s4096s19200s"
IN_SIZE = struct.calcsize(IN_FORMAT)
OP_READ = 2

# Output record: rc (i32), ptrnull (i32), dim0 (i32), dim1 (i32),
# cklow (u64), ckhigh (u64), value (f32). No padding; value is the last 4 bytes.
OUT_FORMAT = "<iiiiQQf"
OUT_SIZE = struct.calcsize(OUT_FORMAT)
VALUE_OFFSET = struct.calcsize("<iiiiQQ")  # 32

# A representative subset of the 146 canonical tensors spanning 1-D and 2-D,
# the embeddings and both attention and MLP projections, early and late layers.
SAMPLED_NAMES = (
    "tok_embeddings",  # 2-D [128256, 2048]
    "layer.0.attn_norm",  # 1-D [2048]
    "layer.0.wq",  # 2-D [2048, 2048]
    "layer.0.wk",  # 2-D [512, 2048]
    "layer.3.w2",  # 2-D [2048, 8192]
    "layer.7.w1",  # 2-D [8192, 2048]
    "layer.15.ffn_norm",  # 1-D [2048]
    "norm",  # 1-D [2048]
)

_SPECS: dict[str, TensorSpec] = {s.name: s for s in canonical_tensors()}
SAMPLED_SPECS = tuple(_SPECS[n] for n in SAMPLED_NAMES)


def expected_dims(spec: TensorSpec) -> tuple[int, int]:
    """Canonical reported dims: 2-D -> (rows, cols); 1-D -> (len, 0)."""
    if len(spec.shape) == 2:
        return spec.shape[0], spec.shape[1]
    return spec.shape[0], 0


def numel(spec: TensorSpec) -> int:
    return math.prod(spec.shape)


class ReadResult:
    """The unpacked READ output record the driver asserts against."""

    def __init__(self, raw: bytes) -> None:
        fields = struct.unpack(OUT_FORMAT, raw)
        self.rc = fields[0]
        self.ptrnull = fields[1]
        self.dim0 = fields[2]
        self.dim1 = fields[3]
        self.value_bytes = raw[VALUE_OFFSET:OUT_SIZE]  # raw 4-byte float32, bit-for-bit


def run_read(tmp: Path, name: str, elem: int) -> ReadResult:
    """Drive the harness READ op: load WEIGHTS, look up `name`, read element `elem`."""
    path_bytes = str(WEIGHTS).encode("utf-8")
    # The loader trims trailing spaces from the caller name, so pad with spaces.
    name_field = name.encode("ascii").ljust(64, b" ")
    assert len(name_field) == 64, f"name {name!r} is longer than 64 bytes"
    record = struct.pack(IN_FORMAT, OP_READ, len(path_bytes), elem, name_field, path_bytes, b"")
    assert len(record) == IN_SIZE, f"input record is {len(record)} bytes, expected {IN_SIZE}"

    in_path = tmp / "in.bin"
    out_path = tmp / "out.bin"
    in_path.write_bytes(record)
    env = {**os.environ, "COBOTRON_HARNESS_IN": str(in_path), "COBOTRON_HARNESS_OUT": str(out_path)}
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, check=False)
    assert proc.returncode == 0, f"harness exited {proc.returncode}: {proc.stderr.decode()!r}"
    raw = out_path.read_bytes()
    assert len(raw) == OUT_SIZE, f"output record is {len(raw)} bytes, expected {OUT_SIZE}"
    return ReadResult(raw)


def assert_read_matches(wf, spec: TensorSpec, elem: int, res: ReadResult) -> None:
    """The loader's read is bit-exact and the reported dims are the canonical dims."""
    exp0, exp1 = expected_dims(spec)
    assert res.rc == 0, f"{spec.name}[{elem}]: rc {res.rc}, expected 0"
    assert res.ptrnull == 0, f"{spec.name}[{elem}]: pointer is NULL, expected a valid pointer"
    assert res.dim0 == exp0, f"{spec.name}[{elem}]: dim0 {res.dim0}, expected {exp0}"
    assert res.dim1 == exp1, f"{spec.name}[{elem}]: dim1 {res.dim1}, expected {exp1}"
    # The Weight_Reader's value for the same flat element, as raw little-endian
    # float32 bytes, must equal the bytes the loader read through its pointer.
    ref_bytes = wf.tensor(spec.name).reshape(-1)[elem].tobytes()
    assert res.value_bytes == ref_bytes, (
        f"{spec.name}[{elem}]: loader read {res.value_bytes.hex()}, reference {ref_bytes.hex()}"
    )


# Feature: m3-weight-loader-oracle, Property 3: Valid tensor reads are bit-exact and dims correct  # noqa: E501
def property_3_reads_bit_exact(run: Run) -> None:
    """**Validates: Requirements 6.1, 6.3, 6.4, 9.1, 9.2, 9.3, 9.6**"""
    title = "Property 3: Valid tensor reads are bit-exact and dims correct"
    failures_before = run.failures

    missing = f"{title}: {HARNESS} is missing (make build/weight-loader-harness)"
    if not run.check(HARNESS.is_file(), missing):
        return
    if not run.check(WEIGHTS.is_file(), f"{title}: {WEIGHTS} is missing (make convert)"):
        return

    # Open the reference once (no payload hash: the committed payload is covered
    # elsewhere, and hashing 4.9 GB per run is needless here).
    with open_weights(WEIGHTS, verify_payload=False) as wf:
        # Fixed boundary cases the task calls out: index 0, the last element, and
        # the first and last row (both ends) of a 2-D tensor, plus 1-D ends.
        wq = _SPECS["layer.0.wq"]
        rows, cols = wq.shape
        fixed: list[tuple[TensorSpec, int]] = [
            (wq, 0),  # index 0
            (wq, cols - 1),  # first row, last column
            (wq, (rows - 1) * cols),  # last row, first column
            (wq, rows * cols - 1),  # last row, last column == last element
            (_SPECS["tok_embeddings"], 0),  # 2-D, first element of a huge tensor
            (_SPECS["tok_embeddings"], numel(_SPECS["tok_embeddings"]) - 1),  # last element
            (_SPECS["norm"], 0),  # 1-D, first element
            (_SPECS["norm"], numel(_SPECS["norm"]) - 1),  # 1-D, last element
            (_SPECS["layer.0.attn_norm"], numel(_SPECS["layer.0.attn_norm"]) - 1),  # 1-D end
        ]
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            for spec, elem in fixed:
                res = run_read(tmp, spec.name, elem)
                try:
                    assert_read_matches(wf, spec, elem, res)
                except AssertionError as exc:
                    if not run.check(False, f"{title} (fixed case): {exc}"):
                        break

        @PBT
        @given(st.data())
        def reads_bit_exact(data: st.DataObject) -> None:
            spec = data.draw(st.sampled_from(SAMPLED_SPECS), label="tensor")
            elem = data.draw(st.integers(min_value=0, max_value=numel(spec) - 1), label="element")
            with tempfile.TemporaryDirectory() as d:
                res = run_read(Path(d), spec.name, elem)
            assert_read_matches(wf, spec, elem, res)

        run.property(reads_bit_exact, f"{title} (random tensor/element pairs)")

    if run.failures == failures_before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    property_3_reads_bit_exact(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
