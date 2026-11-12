"""Tests for the Oracle per-operator reference writers (Requirement 10.4, task 1.3).

The M5 per-operator COBOL drivers each compare their output against a dedicated
`.npy` reference derived from the same weights by `tools.oracle`. This test
checks the five additive writers that produce those references:

- `write_rmsnorm_reference`   -> `rms_norm(E[128000], layer.0.attn_norm)` [2048]
- `write_rope_table_reference`-> the `[2, 2048, 32]` RoPE cos/sin tables
- `write_rope_reference`      -> `rope_head` [64], `q_rope` [2048], `k_rope` [512]
- `write_attention_reference` -> layer-0 `attn_context`, query head 0 [64]
- `write_ffn_reference`       -> layer-0 `swiglu` row 0 [8192]

For each writer the test asserts the file is written with the expected shape
and element count, and that its values match a direct numpy recomputation from
the same weights (assembled independently of the writer's internal path). It
also confirms the pre-existing `write_query_projection_reference` still behaves
as before, so the additive writers left it untouched. The Weight_File is only
read; every reference goes to a temporary directory.
"""

from __future__ import annotations

import tempfile
from pathlib import Path

import numpy as np
from harness import Run, driver_name

from tools import constants as C
from tools.convert_weights import DEFAULT_OUT_DIR, OUT_NAME
from tools.oracle import (
    REF_TOKEN,
    ROPE_REF_POSITION,
    OracleError,
    acceptance_prompt_ids,
    apply_rope,
    linear,
    llama3_inv_freq,
    load_weights,
    rms_norm,
    rope_cos_sin,
    softmax_lastaxis,
    write_attention_reference,
    write_ffn_reference,
    write_query_projection_reference,
    write_rmsnorm_reference,
    write_rope_reference,
    write_rope_table_reference,
)

WEIGHTS = DEFAULT_OUT_DIR / OUT_NAME

# Tolerances for a Python-to-Python check: both sides are float32 built from the
# same weights, differing only in op assembly (e.g. a 2048-wide projection as a
# matvec vs the batched matmul, or a 2-key softmax by hand vs the batched one).
# These are far tighter than the real COBOL gates (~1e-3) and catch any wiring
# error (wrong tensor, slice, head or position), which shifts a value by orders
# of magnitude rather than a few ulp.
RTOL = 1e-4
ATOL = 1e-5


def _verify(run: Run, title: str, path: Path, expect: np.ndarray, shape: tuple[int, ...]) -> None:
    """Assert `path` holds a float32 `.npy` of shape `shape` matching `expect`."""
    count = int(np.prod(shape))
    if not run.check(path.is_file(), f"{title}: {path} was not written"):
        return
    actual = np.load(path)
    expect = np.ascontiguousarray(expect, dtype=np.float32)
    ok = run.check(actual.dtype == np.float32, f"{title}: dtype {actual.dtype}, expected float32")
    ok = run.check(actual.shape == shape, f"{title}: shape {actual.shape}, expected {shape}") and ok
    ok = (
        run.check(actual.size == count, f"{title}: {actual.size} elements, expected {count}") and ok
    )
    if actual.shape != expect.shape:
        run.check(False, f"{title}: shape {actual.shape} != recomputation {expect.shape}")
        return
    if not np.allclose(actual, expect, rtol=RTOL, atol=ATOL):
        diff = np.abs(actual.astype(np.float64) - expect.astype(np.float64))
        j = int(np.argmax(diff))
        run.check(
            False,
            f"{title}: values differ from the numpy recomputation, max abs "
            f"{float(diff.flat[j]):.3e} at flat index {j} "
            f"(got {float(actual.flat[j])}, expected {float(expect.flat[j])})",
        )
        return
    if ok:
        print(f"ok {title}", flush=True)


def check_rmsnorm(run: Run, weights, tmp: Path) -> None:
    """rmsnorm-ref: rms_norm of the 128000 embedding row by layer.0.attn_norm."""
    title = "rmsnorm-ref: rms_norm(E[128000], layer.0.attn_norm)"
    emb = np.asarray(weights.tensor("tok_embeddings")[REF_TOKEN], dtype=np.float32)  # [2048]
    weight = np.asarray(weights.tensor("layer.0.attn_norm"), dtype=np.float32)  # [2048]
    # Independent inline RMSNorm: variance, reciprocal rms, scale by the weight.
    variance = np.mean(emb * emb, dtype=np.float32)
    inv_rms = np.float32(1.0) / np.sqrt(variance + np.float32(C.RMS_NORM_EPS))
    expect = (emb * inv_rms * weight).astype(np.float32)

    path = tmp / "rmsnorm.npy"
    written = write_rmsnorm_reference(weights, path)
    run.check(written == C.HIDDEN_SIZE, f"{title}: returned count {written}, expected 2048")
    _verify(run, title, path, expect, (C.HIDDEN_SIZE,))


def check_rope_table(run: Run, weights, tmp: Path) -> None:
    """rope-table-ref: the [2, 2048, 32] cos/sin tables over all positions and pairs."""
    title = "rope-table-ref: cos/sin tables [2, 2048, 32]"
    inv_freq = llama3_inv_freq()  # [32]
    positions = np.arange(2048, dtype=np.float32)
    freqs = positions[:, None] * inv_freq[None, :]  # [2048, 32]
    expect = np.stack([np.cos(freqs), np.sin(freqs)], axis=0).astype(np.float32)

    path = tmp / "rope_table.npy"
    written = write_rope_table_reference(weights, path)
    run.check(written == 2 * 2048 * 32, f"{title}: returned count {written}, expected 131072")
    _verify(run, title, path, expect, (2, 2048, 32))


def check_rope(run: Run, weights, tmp: Path) -> None:
    """rope-ref: the rotated head plus the layer-0 q_rope/k_rope rows."""
    attn_norm = rms_norm(
        np.asarray(weights.tensor("tok_embeddings")[REF_TOKEN], dtype=np.float32),
        np.asarray(weights.tensor("layer.0.attn_norm"), dtype=np.float32),
    )  # [2048]
    wq = np.asarray(weights.tensor("layer.0.wq"), dtype=np.float32)  # [2048, 2048]
    wk = np.asarray(weights.tensor("layer.0.wk"), dtype=np.float32)  # [512, 2048]
    q = (wq @ attn_norm).astype(np.float32)  # [2048] = q_rope row 0 (RoPE is identity at pos 0)
    k = (wk @ attn_norm).astype(np.float32)  # [512]  = k_rope row 0

    # Independent rotate-half of query head 0 at the reference position.
    inv_freq = llama3_inv_freq()
    head = q[: C.HEAD_DIM]  # [64]
    angle = np.float32(ROPE_REF_POSITION) * inv_freq  # [32]
    emb64 = np.concatenate([angle, angle]).astype(np.float32)  # [64]
    cos, sin = np.cos(emb64).astype(np.float32), np.sin(emb64).astype(np.float32)
    rot = np.concatenate([-head[C.HEAD_DIM // 2 :], head[: C.HEAD_DIM // 2]]).astype(np.float32)
    expect_head = (head * cos + rot * sin).astype(np.float32)  # [64]

    counts = write_rope_reference(weights, tmp, position=ROPE_REF_POSITION)
    run.check(
        counts == {"rope_head": C.HEAD_DIM, "q_rope": 2048, "k_rope": 512},
        f"rope-ref: returned counts {counts}",
    )
    _verify(run, "rope-ref: apply_rope(head 0, pos 7)", tmp / "rope_head.npy", expect_head, (64,))
    _verify(run, "rope-ref: layer-0 q_rope row 0", tmp / "q_rope.npy", q, (2048,))
    _verify(run, "rope-ref: layer-0 k_rope row 0", tmp / "k_rope.npy", k, (512,))


def check_attention(run: Run, weights, tmp: Path) -> None:
    """attention-ref: layer-0 attn_context for query head 0 over a two-position cache."""
    title = "attention-ref: layer-0 attn_context head 0 (two-position cache)"
    prompt = acceptance_prompt_ids()[:2]
    emb = np.asarray(weights.tensor("tok_embeddings")[prompt], dtype=np.float32)  # [2, 2048]
    attn_norm = rms_norm(emb, np.asarray(weights.tensor("layer.0.attn_norm"), dtype=np.float32))
    q = linear(attn_norm, np.asarray(weights.tensor("layer.0.wq"), dtype=np.float32))  # [2, 2048]
    k = linear(attn_norm, np.asarray(weights.tensor("layer.0.wk"), dtype=np.float32))  # [2, 512]
    v = linear(attn_norm, np.asarray(weights.tensor("layer.0.wv"), dtype=np.float32))  # [2, 512]

    # [P, heads, dim] -> [heads, P, dim]; RoPE q and k, leave v as the values.
    qh = q.reshape(2, C.NUM_HEADS, C.HEAD_DIM).transpose(1, 0, 2)
    kh = k.reshape(2, C.NUM_KV_HEADS, C.HEAD_DIM).transpose(1, 0, 2)
    vh = v.reshape(2, C.NUM_KV_HEADS, C.HEAD_DIM).transpose(1, 0, 2)
    cos, sin = rope_cos_sin(np.arange(2, dtype=np.int64), llama3_inv_freq())  # [2, 64]
    qh = apply_rope(qh, cos, sin)
    kh = apply_rope(kh, cos, sin)

    # Query head 0 -> kv head 0; current position 1 attends causal positions 0, 1.
    scale = np.float32(1.0 / np.sqrt(C.HEAD_DIM))
    query = qh[0, 1]  # [64]
    scores = np.array([query @ kh[0, 0], query @ kh[0, 1]], dtype=np.float32) * scale
    probs = softmax_lastaxis(scores)
    expect = (probs[0] * vh[0, 0] + probs[1] * vh[0, 1]).astype(np.float32)  # [64]

    path = tmp / "attention.npy"
    written = write_attention_reference(weights, path)
    run.check(written == C.HEAD_DIM, f"{title}: returned count {written}, expected 64")
    _verify(run, title, path, expect, (64,))


def check_ffn(run: Run, weights, tmp: Path) -> None:
    """ffn-ref: swiglu over the Oracle layer-0 w1/w3 row 0."""
    title = "ffn-ref: swiglu over layer-0 w1/w3 row 0"
    attn_norm = rms_norm(
        np.asarray(weights.tensor("tok_embeddings")[REF_TOKEN], dtype=np.float32),
        np.asarray(weights.tensor("layer.0.attn_norm"), dtype=np.float32),
    )
    # The feed-forward input is ffn_norm(attn_residual), but the swiglu row the
    # writer emits is silu(w1 x) * w3 x for whatever x layer 0 produces at
    # position 0. Recompute the same x the Oracle layer uses, then swiglu.
    wv = np.asarray(weights.tensor("layer.0.wv"), dtype=np.float32)
    wo = np.asarray(weights.tensor("layer.0.wo"), dtype=np.float32)
    ffn_norm_w = np.asarray(weights.tensor("layer.0.ffn_norm"), dtype=np.float32)
    w1 = np.asarray(weights.tensor("layer.0.w1"), dtype=np.float32)
    w3 = np.asarray(weights.tensor("layer.0.w3"), dtype=np.float32)
    emb = np.asarray(weights.tensor("tok_embeddings")[REF_TOKEN], dtype=np.float32)

    # One-token forward of layer 0 (position 0: RoPE is identity and the single
    # key equals the single query, so softmax over one key is 1 and the context
    # per head is just that head's value), giving the ffn_norm input x.
    vv = (wv @ attn_norm).reshape(C.NUM_KV_HEADS, C.HEAD_DIM)
    n_rep = C.NUM_HEADS // C.NUM_KV_HEADS
    context = np.concatenate([vv[h // n_rep] for h in range(C.NUM_HEADS)]).astype(np.float32)
    attn_out = (wo @ context).astype(np.float32)
    attn_residual = (emb + attn_out).astype(np.float32)
    x = rms_norm(attn_residual, ffn_norm_w)  # [2048]
    gate = (w1 @ x).astype(np.float32)  # [8192]
    up = (w3 @ x).astype(np.float32)  # [8192]
    silu = gate * (np.float32(1.0) / (np.float32(1.0) + np.exp((-gate).astype(np.float32))))
    expect = (silu * up).astype(np.float32)  # [8192]

    path = tmp / "ffn.npy"
    written = write_ffn_reference(weights, path)
    run.check(written == C.INTERMEDIATE_SIZE, f"{title}: returned count {written}, expected 8192")
    _verify(run, title, path, expect, (C.INTERMEDIATE_SIZE,))


def check_query_ref_untouched(run: Run, weights, tmp: Path) -> None:
    """The pre-existing query-projection writer still produces WQ·E[128000] [2048]."""
    title = "query-ref: unchanged (additive writers left it intact)"
    wq = np.asarray(weights.tensor("layer.0.wq"), dtype=np.float32)
    emb = np.asarray(weights.tensor("tok_embeddings")[128000], dtype=np.float32)
    expect = (wq @ emb).astype(np.float32)  # [2048]

    path = tmp / "query_ref.npy"
    written = write_query_projection_reference(weights, path)
    run.check(written == C.HIDDEN_SIZE, f"{title}: returned count {written}, expected 2048")
    _verify(run, title, path, expect, (C.HIDDEN_SIZE,))


def main() -> None:
    run = Run()
    try:
        weights = load_weights(WEIGHTS)
    except (OSError, OracleError) as exc:
        run.check(False, f"reference unavailable: open {WEIGHTS}: {exc}")
        run.finish(driver_name(__file__))
    with weights, tempfile.TemporaryDirectory(prefix="cobotron-oracle-refs-") as tmp_name:
        tmp = Path(tmp_name)
        check_rmsnorm(run, weights, tmp)
        check_rope_table(run, weights, tmp)
        check_rope(run, weights, tmp)
        check_attention(run, weights, tmp)
        check_ffn(run, weights, tmp)
        check_query_ref_untouched(run, weights, tmp)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
