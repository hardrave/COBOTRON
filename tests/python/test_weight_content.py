"""Tests for the content of models/cobotron/weights.bin (Requirement 8).

Sections, run in this order by `main`:

- open: `open_weights` with the default `verify_payload=True`, so every
  `make test` verifies the Payload_Checksum through the Weight_Reader
  (Requirement 9 criterion 11);
- examples: names and Canonical_Order, the source names in
  `model.safetensors`, shapes against the table of Requirement 8 criterion 2,
  the total element count and the tied-embeddings flag;
- Property 1: every element of every tensor, bit for bit, against
  `torch.Tensor.float()` of the bfloat16 source, streamed in 8,192-row blocks;
- Property 6: mutated copies of the real safetensors header, header only (the
  8-byte length plus JSON, no tensor data), each run through
  `tools.convert_weights --source <copy> --out-dir <tmp>` as a subprocess; the
  converter must name every mutated tensor, exit non-zero and leave the
  destination directory and a pre-placed dummy `weights.bin` unchanged.

The reference is torch and safetensors, independent of the converter, which
widens bfloat16 with a numpy bit shift. Both real files are only read.
"""

from __future__ import annotations

import copy
import hashlib
import json
import os
import resource
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np
import torch
from harness import PBT, Run, driver_name
from hypothesis import example, given
from hypothesis import strategies as st
from safetensors import safe_open

from tools import constants as C
from tools.checkpoint import REPO_ROOT
from tools.convert_weights import DEFAULT_OUT_DIR, DEFAULT_SOURCE, OUT_NAME
from tools.weight_format import WeightFile, WeightFormatError, canonical_tensors, open_weights

WEIGHTS = DEFAULT_OUT_DIR / OUT_NAME
SOURCE = DEFAULT_SOURCE
BLOCK_ROWS = 8192
TOTAL_ELEMENTS = 1_235_814_400  # Requirement 8 criterion 5


def expected_names_and_shapes() -> list[tuple[str, str, tuple[int, ...]]]:
    """Requirement 8 criteria 1 and 2 written out from the requirement text."""
    h, kv, ffn, vocab = 2048, 512, 8192, 128256
    rows = [("tok_embeddings", "model.embed_tokens.weight", (vocab, h))]
    for i in range(16):
        p = f"model.layers.{i}."
        rows += [
            (f"layer.{i}.attn_norm", p + "input_layernorm.weight", (h,)),
            (f"layer.{i}.wq", p + "self_attn.q_proj.weight", (h, h)),
            (f"layer.{i}.wk", p + "self_attn.k_proj.weight", (kv, h)),
            (f"layer.{i}.wv", p + "self_attn.v_proj.weight", (kv, h)),
            (f"layer.{i}.wo", p + "self_attn.o_proj.weight", (h, h)),
            (f"layer.{i}.ffn_norm", p + "post_attention_layernorm.weight", (h,)),
            (f"layer.{i}.w1", p + "mlp.gate_proj.weight", (ffn, h)),
            (f"layer.{i}.w3", p + "mlp.up_proj.weight", (ffn, h)),
            (f"layer.{i}.w2", p + "mlp.down_proj.weight", (h, ffn)),
        ]
    rows.append(("norm", "model.norm.weight", (h,)))
    return rows


def peak_rss_mib() -> float:
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024


# --- examples: names, order, shapes, tied flag ------------------------------


def examples(run: Run, w: WeightFile) -> None:
    want = expected_names_and_shapes()
    run.check(len(want) == 146, f"expected table has {len(want)} rows, not 146")
    names = [e.name for e in w.entries]
    run.check(
        len(names) == len(want),
        f"criterion 8.1 tensor count: expected {len(want)} actual {len(names)}",
    )
    for i, (name, _, shape) in enumerate(want):
        if i >= len(names):
            break
        e = w.entries[i]
        run.check(
            e.name == name,
            f"criterion 8.1 order: entry {i} expected {name} actual {e.name}",
        )
        actual = tuple(w.tensor(e.name).shape)
        run.check(
            actual == shape and tuple(e.dims[: e.ndim]) == shape,
            f"criterion 8.2 shape: tensor {e.name} expected {list(shape)} "
            f"actual view {list(actual)} directory {list(e.dims[: e.ndim])}",
        )
    specs = [(s.name, s.source_name, tuple(s.shape)) for s in canonical_tensors()]
    run.check(specs == want, "canonical_tensors() differs from Requirement 8 criteria 1 and 2")

    with safe_open(SOURCE, framework="pt") as src:
        keys = set(src.keys())
        sources = {source for _, source, _ in want}
        for extra in sorted(keys - sources):
            run.check(False, f"criterion 8.1 source: {extra} in model.safetensors is not converted")
        for missing in sorted(sources - keys):
            run.check(False, f"criterion 8.1 source: {missing} missing from model.safetensors")
        for name, source, shape in want:
            if source not in keys:
                continue
            sl = src.get_slice(source)
            run.check(
                sl.get_dtype() == "BF16" and tuple(sl.get_shape()) == shape,
                f"criterion 8.2 source: tensor {name} ({source}) expected BF16 {list(shape)} "
                f"actual {sl.get_dtype()} {list(sl.get_shape())}",
            )

    total = sum(int(np.prod(e.dims[: e.ndim], dtype=np.int64)) for e in w.entries)
    run.check(
        total == TOTAL_ELEMENTS,
        f"criterion 8.5 element count: expected {TOTAL_ELEMENTS} actual {total}",
    )
    run.check(
        C.TIE_WORD_EMBEDDINGS and w.header["tied_embeddings"] == 1,
        f"criterion 8.4 tied flag: header field tied_embeddings expected 1 "
        f"actual {w.header['tied_embeddings']}",
    )
    run.check(
        not any("lm_head" in n or "output" in n for n in names),
        "criterion 8.4 tied: a tensor for the output projection is stored",
    )
    print("ok examples: names, order, shapes, element count, tied flag", flush=True)


# --- Property 1 ---------------------------------------------------------------


# Feature: m1-toolchain-conversion, Property 1: bfloat16 to float32 conversion is bit-exact
# **Validates: Requirements 8.2, 8.3, 8.7, 8.8, 9.11**
def property_1_bf16_to_f32_is_bit_exact(run: Run, w: WeightFile) -> None:
    """Every element of all 146 tensors against `torch.Tensor.float()` of the source."""
    title = "Property 1: bfloat16 to float32 conversion is bit-exact"
    start = time.monotonic()
    failed = 0
    elements = 0
    with safe_open(SOURCE, framework="pt") as src:
        for spec in canonical_tensors():
            view = w.tensor(spec.name)
            sl = src.get_slice(spec.source_name)
            if tuple(sl.get_shape()) != tuple(view.shape):
                failed += 1
                run.check(
                    False,
                    f"{title}: tensor {spec.name} shape: expected {list(sl.get_shape())} "
                    f"actual {list(view.shape)}",
                )
                continue
            rows = view.shape[0]
            row_elems = int(np.prod(view.shape[1:], dtype=np.int64))
            for r0 in range(0, rows, BLOCK_ROWS):
                r1 = min(r0 + BLOCK_ROWS, rows)
                ref = sl[r0:r1].float().view(torch.int32).numpy().view(np.uint32).ravel()
                got = np.asarray(view[r0:r1]).view("<u4").ravel()
                diff = np.flatnonzero(ref != got)
                if diff.size:
                    j = int(diff[0])
                    failed += 1
                    run.check(
                        False,
                        f"{title}: tensor {spec.name} element check: first differing "
                        f"row-major index {r0 * row_elems + j} expected 0x{int(ref[j]):08x} "
                        f"actual 0x{int(got[j]):08x} "
                        f"({diff.size} differing in rows {r0}..{r1 - 1})",
                    )
                    del ref, got, diff
                    break
                elements += ref.size
                del ref, got, diff
    run.check(
        failed or elements == TOTAL_ELEMENTS,
        f"{title}: compared {elements} elements, expected {TOTAL_ELEMENTS}",
    )
    if not failed:
        print(
            f"ok {title} ({elements} elements, {time.monotonic() - start:.1f} s, "
            f"peak RSS {peak_rss_mib():.0f} MiB)",
            flush=True,
        )


# --- Property 6 ---------------------------------------------------------------

ERROR_PREFIX = "WEIGHTS: error: "
SHAPES = {s.source_name: tuple(s.shape) for s in canonical_tensors()}
SOURCE_NAMES = list(SHAPES)
OTHER_DTYPES = ("F16", "F32", "F64", "I8", "U8", "I32", "I64", "BOOL", "F8_E4M3")
EXTRA_LEAVES = (
    "self_attn.q_proj.weight",
    "self_attn.q_proj.bias",
    "self_attn.rotary_emb.inv_freq",
    "mlp.extra.weight",
)
DUMMY_WEIGHTS = b"cobotron dummy weights.bin, not a Weight_File\n" * 64
CONVERT_TIMEOUT_S = 60


def fmt_shape(shape) -> str:
    return "[" + ", ".join(str(d) for d in shape) + "]"


def read_raw_header(path: Path) -> dict:
    """The real safetensors header JSON, `__metadata__` included; reads only the header."""
    with open(path, "rb") as f:
        (n,) = struct.unpack("<Q", f.read(8))
        return json.loads(f.read(n).decode("utf-8"))


def write_header_only(path: Path, header: dict) -> None:
    """8-byte length plus JSON and no tensor data: validation fails before data is read."""
    raw = json.dumps(header, separators=(",", ":")).encode("utf-8")
    path.write_bytes(struct.pack("<Q", len(raw)) + raw)


def dir_state(path: Path) -> tuple[list[str], str]:
    """Every name in the directory (dot files included) and the SHA-256 of the dummy."""
    return sorted(os.listdir(path)), hashlib.sha256((path / OUT_NAME).read_bytes()).hexdigest()


EXTRA_NAMES = st.one_of(
    st.just("lm_head.weight"),
    st.builds(
        lambda i, leaf: f"model.layers.{i}.{leaf}",
        st.integers(0, 31),
        st.sampled_from(EXTRA_LEAVES),
    ),
    st.sampled_from(["model.embed_tokens.bias", "model.norm.bias", "output.weight"]),
).filter(lambda n: n not in SHAPES)


@st.composite
def changed_dim(draw):
    name = draw(st.sampled_from(SOURCE_NAMES))
    shape = SHAPES[name]
    axis = draw(st.integers(0, len(shape) - 1))
    value = draw(st.integers(0, 1 << 17).filter(lambda v: v != shape[axis]))
    return ("dim", name, axis, value)


MUTATION = st.one_of(
    st.tuples(
        st.just("extra"),
        EXTRA_NAMES,
        st.sampled_from(["BF16", "F32"]),
        st.lists(st.integers(1, 4096), min_size=1, max_size=2),
    ),
    st.tuples(st.just("drop"), st.sampled_from(SOURCE_NAMES)),
    changed_dim(),
    st.tuples(st.just("dtype"), st.sampled_from(SOURCE_NAMES), st.sampled_from(OTHER_DTYPES)),
)
MUTATIONS = st.lists(MUTATION, min_size=1, max_size=3)


def apply_mutations(header: dict, mutations: list[tuple]) -> tuple[dict, list[str]]:
    """A mutated deep copy and the mutated tensor names, in first-mutation order."""
    out = copy.deepcopy(header)
    names: list[str] = []
    for m in mutations:
        kind, name = m[0], m[1]
        if name not in names:
            names.append(name)
        if kind == "extra":
            _, _, dtype, shape = m
            nbytes = 2 * int(np.prod(shape, dtype=np.int64))
            out[name] = {"dtype": dtype, "shape": list(shape), "data_offsets": [0, nbytes]}
        elif kind == "drop":
            out.pop(name, None)
        elif name in out:  # a dim or dtype change of a tensor dropped earlier stays dropped
            if kind == "dim":
                _, _, axis, value = m
                out[name]["shape"][axis] = value
            else:
                out[name]["dtype"] = m[2]
    return out, names


def required_details(name: str, mutated: dict) -> list[str]:
    """Substrings that the error lines naming `name` must contain (Requirement 8.5)."""
    if name not in SHAPES:
        e = mutated[name]
        return [e["dtype"], fmt_shape(e["shape"])]  # actual dtype and shape of the extra
    want = fmt_shape(SHAPES[name])
    if name not in mutated:
        return [want, "absent"]
    e, need = mutated[name], []
    if tuple(e["shape"]) != SHAPES[name]:
        need += [want, fmt_shape(e["shape"])]
    if e["dtype"] != "BF16":
        need += ["BF16", e["dtype"]]
    return need


# Feature: m1-toolchain-conversion, Property 6: Invalid safetensors headers are rejected with nothing written  # noqa: E501
# **Validates: Requirements 8.5**
def property_6_invalid_headers_rejected(run: Run) -> None:
    """Mutated header-only sources: every mutated tensor named, exit 1, nothing written."""
    title = "Property 6: Invalid safetensors headers are rejected with nothing written"
    start = time.monotonic()
    real = read_raw_header(SOURCE)
    tensors = {k: v for k, v in real.items() if k != "__metadata__"}
    if not run.check(
        set(tensors) == set(SHAPES),
        f"{title}: real header names differ from canonical_tensors()",
    ):
        return
    (REPO_ROOT / "build").mkdir(exist_ok=True)
    env = dict(os.environ, PYTHONPATH=str(REPO_ROOT), OPENBLAS_NUM_THREADS="1")
    env.setdefault("PYTHONPYCACHEPREFIX", str(REPO_ROOT / "build" / "pycache"))
    count = 0

    with tempfile.TemporaryDirectory(prefix="weight-content-", dir=REPO_ROOT / "build") as tmp:
        src_dir, out_dir = Path(tmp) / "src", Path(tmp) / "out"
        src_dir.mkdir()
        out_dir.mkdir()
        (out_dir / OUT_NAME).write_bytes(DUMMY_WEIGHTS)
        baseline = dir_state(out_dir)
        source = src_dir / "model.safetensors"

        # The unmutated header passes validation and only then reaches the data
        # check, so the header-only copy is refused for its size alone: this
        # confirms the mutations, not the missing data, cause the errors below.
        write_header_only(source, real)
        proc = subprocess.run(
            [sys.executable, "-m", "tools.convert_weights", "--source", str(source),
             "--out-dir", str(out_dir)],
            cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=CONVERT_TIMEOUT_S,
        )  # fmt: skip
        lines = proc.stdout.splitlines()
        run.check(
            proc.returncode == 1
            and len(lines) == 1
            and lines[0].startswith(ERROR_PREFIX + "source data expected "),
            f"{title}: unmutated header-only source: expected exit 1 and one "
            f"'source data' line, actual exit {proc.returncode} output {proc.stdout!r:.300}",
        )
        run.check(dir_state(out_dir) == baseline, f"{title}: unmutated run changed {out_dir}")

        @PBT
        @given(MUTATIONS)
        @example([("extra", "lm_head.weight", "BF16", [128256, 2048])])
        @example([("drop", "model.embed_tokens.weight")])
        @example([("dim", "model.norm.weight", 0, 2047)])
        @example([("dtype", "model.layers.15.mlp.down_proj.weight", "F32")])
        @example(
            [
                ("extra", "lm_head.weight", "BF16", [128256, 2048]),
                ("drop", "model.layers.0.self_attn.k_proj.weight"),
                ("dtype", "model.layers.7.mlp.up_proj.weight", "F16"),
            ]
        )
        def prop(mutations: list[tuple]) -> None:
            nonlocal count
            count += 1
            mutated, names = apply_mutations(real, mutations)
            write_header_only(source, mutated)
            proc = subprocess.run(
                [sys.executable, "-m", "tools.convert_weights", "--source", str(source),
                 "--out-dir", str(out_dir)],
                cwd=REPO_ROOT, env=env, capture_output=True, text=True,
                timeout=CONVERT_TIMEOUT_S,
            )  # fmt: skip
            where = f"mutations {mutations}"
            assert proc.returncode != 0, f"{where}: exit 0, output {proc.stdout!r:.300}"
            assert proc.stderr == "", f"{where}: stderr {proc.stderr!r:.300}"
            lines = proc.stdout.splitlines()
            assert lines, f"{where}: exit {proc.returncode} with no output"
            for line in lines:
                assert line.startswith(ERROR_PREFIX), f"{where}: not an error line: {line!r}"
                body = line[len(ERROR_PREFIX) :]
                named = body.split(" ", 1)[0]
                assert named in names or body.startswith("total elements expected "), (
                    f"{where}: error line names no mutated tensor: {line!r}"
                )
                assert " expected " in body and " actual " in body, (
                    f"{where}: error line lacks expected/actual: {line!r}"
                )
            for name in names:
                about = [ln for ln in lines if ln.startswith(f"{ERROR_PREFIX}{name} expected ")]
                assert about, f"{where}: {name} not named; output:\n{proc.stdout}"
                text = "\n".join(about)
                for part in required_details(name, mutated):
                    assert part in text, f"{where}: {name}: {part!r} missing from {about}"
            state = dir_state(out_dir)
            assert state == baseline, f"{where}: {out_dir} changed: {baseline} -> {state}"

        ok = run.property(prop, title)
    if ok:
        print(
            f"   {count} mutated headers through the converter, {time.monotonic() - start:.1f} s",
            flush=True,
        )


def main() -> None:
    run = Run()
    start = time.monotonic()
    try:
        w = open_weights(WEIGHTS)  # verify_payload=True: Requirement 9 criterion 11
    except (OSError, WeightFormatError) as exc:
        run.check(False, f"open {WEIGHTS} with verify_payload=True: {exc}")
        run.finish(driver_name(__file__))
    print(f"ok open with Payload_Checksum verified ({time.monotonic() - start:.1f} s)", flush=True)
    with w:
        examples(run, w)
        property_1_bf16_to_f32_is_bit_exact(run, w)
    property_6_invalid_headers_rejected(run)
    print(
        f"runtime {time.monotonic() - start:.1f} s, peak RSS {peak_rss_mib():.0f} MiB", flush=True
    )
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
