"""The Oracle: a numpy float32 reference for Llama 3.2 1B Instruct.

The Oracle reads a Weight_File through the Weight_Reader
(`tools.weight_format.open_weights`, full validation) and recomputes the model
in numpy float32 with no inference library at compute time. M3 builds it up in
stages: task 5.1 implemented the embedding lookup and one Llama decoder layer
(`transformer_layer`); task 5.2 adds the full `forward_pass` (all 16 layers,
then `final_norm` and the `logits = final_norm · tok_embeddingsᵀ`) and the
`.npy` dump mode (`--dump DIR`, the 18 layer-0 stages plus `final_norm` and
`logits`, written atomically). Later tasks add the determinism property, the
query-projection reference, and the Hugging Face verification mode.

Everything is float32 with a fixed operation order and no RNG, so two runs on
the same weights and the same prompt ids give bit-identical results. The layer
math follows `docs/weight-format.md` and the M3 design exactly:

- `attn_norm` / `ffn_norm`: RMSNorm, `h / sqrt(mean(h^2) + eps) * weight`.
- `wq`/`wk`/`wv`/`wo`/`w1`/`w3`/`w2`: row-major `[out, in]` linear weights, so a
  projection of a `[P, in]` input X is `X @ W.T`.
- heads: 32 query heads, 8 kv heads, head_dim 64 (grouped-query attention, each
  kv head shared by 4 query heads).
- `q_rope`/`k_rope`: RoPE with the `rotate_half` convention (element j paired
  with j+32 inside each 64-wide head) and Llama 3 frequency scaling (theta
  500000, factor 32.0, low_freq_factor 1.0, high_freq_factor 4.0,
  original_max_position_embeddings 8192).
- attention: `q.k^T / sqrt(head_dim)` with a causal mask, softmax over keys,
  `probs.v`, heads concatenated, then `wo` and the residual add.
- feed-forward: SwiGLU `silu(w1) * w3`, then `w2` and the second residual add.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np

from tools import constants as C
from tools.atomic import Interrupted, UsageError, atomic_output, install_signal_cleanup
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT
from tools.convert_weights import DEFAULT_OUT_DIR, OUT_NAME
from tools.weight_format import WeightFormatError, open_weights

DEFAULT_WEIGHTS = DEFAULT_OUT_DIR / OUT_NAME
ACCEPTANCE_FIXTURE = REPO_ROOT / "tests" / "fixtures" / "acceptance.json"
DEFAULT_DUMP_DIR = REPO_ROOT / "build" / "oracle-dump"
DEFAULT_CHECKPOINT = REPO_ROOT / CHECKPOINT_DIR
MAX_POSITIONS = 2048

# Verification mode (R13). The discrete gate (argmax at every position, greedy
# ids) is binding; the float bounds are a secondary regression guard. Each bound
# is a measured max abs diff times VERIFY_MARGIN, rounded up to a round number,
# recorded only when the first run cleared the hard VERIFY_CEILING sanity gate.
VERIFY_CEILING = 1e-3
VERIFY_MARGIN = 4
# Filled by task 7.1's first run (measured × 4, rounded up to one significant
# figure); keys are the comparison-point labels. The first run cleared the
# VERIFY_CEILING, so these bounds are recorded here and in design.md's bounds
# table. A later run that exceeds any of them fails the regression guard. The
# input embeddings are read from the same float32 weights on both sides and so
# agree exactly (measured 0.0, bound 0.0). Empty would mean a fresh measuring
# run that passes on the ceiling alone.
VERIFY_BOUNDS: dict[str, float] = {
    "input embeddings": 0.0,
    "hidden state after layer 0": 3e-5,
    "hidden state after layer 1": 3e-4,
    "hidden state after layer 2": 3e-4,
    "hidden state after layer 3": 3e-4,
    "hidden state after layer 4": 3e-4,
    "hidden state after layer 5": 3e-4,
    "hidden state after layer 6": 3e-4,
    "hidden state after layer 7": 3e-4,
    "hidden state after layer 8": 3e-4,
    "hidden state after layer 9": 3e-4,
    "hidden state after layer 10": 3e-4,
    "hidden state after layer 11": 3e-4,
    "hidden state after layer 12": 3e-4,
    "hidden state after layer 13": 3e-4,
    "hidden state after layer 14": 3e-4,
    "final norm (after layer 15)": 2e-4,
    "final logits": 4e-4,
}

# Dump mode must never write under these trees (R12.2).
FORBIDDEN_DUMP_ROOTS = (REPO_ROOT / "models", REPO_ROOT / "tests" / "fixtures")

PREFIX = "ORACLE"

# The 18 layer-0 Stage names in computation order, plus the two whole-model
# stages the Forward_Pass adds in task 5.2. Kept here so the dump mode and the
# comparison tooling share one source of truth.
LAYER_STAGE_NAMES: tuple[str, ...] = (
    "embeddings",
    "attn_norm",
    "wq",
    "wk",
    "wv",
    "q_rope",
    "k_rope",
    "attn_scores",
    "attn_probs",
    "attn_context",
    "wo",
    "attn_residual",
    "ffn_norm",
    "w1",
    "w3",
    "swiglu",
    "w2",
    "ffn_residual",
)
MODEL_STAGE_NAMES: tuple[str, ...] = ("final_norm", "logits")
STAGE_NAMES: tuple[str, ...] = LAYER_STAGE_NAMES + MODEL_STAGE_NAMES


class OracleError(Exception):
    """The Oracle cannot run: a rejected Weight_File or a bad prompt."""


# --- weight access ----------------------------------------------------------


def load_weights(path):
    """Open and fully validate the Weight_File, or raise OracleError.

    `open_weights` runs all 15 checks (payload checksum included) and raises
    WeightFormatError naming the first failing check; the Oracle reports that
    rejection and computes no stage (R11.6).
    """
    try:
        return open_weights(path)
    except WeightFormatError as exc:
        raise OracleError(f"Weight_File rejected ({exc.check}): {exc.detail}") from exc


def embeddings(weights, prompt_ids: np.ndarray) -> np.ndarray:
    """The `[P, hidden]` float32 embedding rows for the given token ids."""
    ids = np.asarray(prompt_ids, dtype=np.int64)
    if ids.ndim != 1 or ids.size < 1:
        raise OracleError("prompt_ids must be a non-empty 1-D sequence")
    vocab = C.VOCAB_SIZE
    if ids.min() < 0 or ids.max() >= vocab:
        raise OracleError(f"prompt_ids out of range [0, {vocab})")
    table = weights.tensor("tok_embeddings")  # [vocab, hidden], read-only <f4
    return np.ascontiguousarray(table[ids], dtype=np.float32)


# --- layer math -------------------------------------------------------------


def rms_norm(x: np.ndarray, weight: np.ndarray, eps: float = C.RMS_NORM_EPS) -> np.ndarray:
    """RMSNorm over the last axis, in float32: x / sqrt(mean(x^2) + eps) * weight."""
    x = x.astype(np.float32, copy=False)
    variance = np.mean(x * x, axis=-1, keepdims=True, dtype=np.float32)
    normed = x * np.float32(1.0) / np.sqrt(variance + np.float32(eps))
    return (normed * weight.astype(np.float32, copy=False)).astype(np.float32)


def linear(x: np.ndarray, weight: np.ndarray) -> np.ndarray:
    """A row-major `[out, in]` linear weight applied to `[P, in]` input: X @ W.T."""
    return (x.astype(np.float32, copy=False) @ weight.T.astype(np.float32, copy=False)).astype(
        np.float32
    )


def llama3_inv_freq() -> np.ndarray:
    """The `head_dim/2` inverse frequencies with Llama 3 scaling, as HF computes them.

    Base frequencies `1 / theta^(2i/head_dim)`, then the llama3 rule: leave high
    frequencies (short wavelength) alone, divide low frequencies (long
    wavelength) by `factor`, and smoothly interpolate the medium band.
    """
    head_dim = C.HEAD_DIM
    theta = np.float32(C.ROPE_THETA)
    idx = np.arange(0, head_dim, 2, dtype=np.float32)
    inv_freq = (np.float32(1.0) / (theta ** (idx / np.float32(head_dim)))).astype(np.float32)

    factor = np.float32(C.ROPE_FACTOR)
    low = np.float32(C.ROPE_LOW_FREQ_FACTOR)
    high = np.float32(C.ROPE_HIGH_FREQ_FACTOR)
    old_ctx = np.float32(C.ROPE_ORIGINAL_MAX_POS)

    low_freq_wavelen = old_ctx / low
    high_freq_wavelen = old_ctx / high
    wavelen = np.float32(2.0 * math.pi) / inv_freq

    inv_freq_llama = np.where(wavelen > low_freq_wavelen, inv_freq / factor, inv_freq)
    smooth = (old_ctx / wavelen - low) / (high - low)
    smoothed = (np.float32(1.0) - smooth) / factor * inv_freq_llama + smooth * inv_freq_llama
    is_medium = (~(wavelen < high_freq_wavelen)) & (~(wavelen > low_freq_wavelen))
    inv_freq_llama = np.where(is_medium, smoothed, inv_freq_llama)
    return inv_freq_llama.astype(np.float32)


def rope_cos_sin(position_ids: np.ndarray, inv_freq: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """cos/sin tables of shape `[P, head_dim]` for the given positions (rotate_half)."""
    pos = np.asarray(position_ids, dtype=np.float32)
    freqs = pos[:, None] * inv_freq[None, :]  # [P, head_dim/2]
    emb = np.concatenate([freqs, freqs], axis=-1)  # [P, head_dim]
    return np.cos(emb).astype(np.float32), np.sin(emb).astype(np.float32)


def rotate_half(x: np.ndarray) -> np.ndarray:
    """(-x2, x1) where x1, x2 are the two 32-wide halves of each 64-wide head."""
    half = x.shape[-1] // 2
    x1 = x[..., :half]
    x2 = x[..., half:]
    return np.concatenate([-x2, x1], axis=-1)


def apply_rope(x: np.ndarray, cos: np.ndarray, sin: np.ndarray) -> np.ndarray:
    """Apply RoPE to `[n_heads, P, head_dim]`; cos/sin are `[P, head_dim]`."""
    cos = cos[None, :, :]
    sin = sin[None, :, :]
    return (x * cos + rotate_half(x) * sin).astype(np.float32)


def softmax_lastaxis(x: np.ndarray) -> np.ndarray:
    """Numerically stable softmax over the last axis, in float32."""
    m = np.max(x, axis=-1, keepdims=True)
    e = np.exp((x - m).astype(np.float32))
    return (e / np.sum(e, axis=-1, keepdims=True)).astype(np.float32)


def transformer_layer(
    hidden: np.ndarray,
    layer: dict[str, np.ndarray],
    cos: np.ndarray,
    sin: np.ndarray,
    stages: dict[str, np.ndarray] | None = None,
) -> np.ndarray:
    """One Llama decoder layer in float32. Returns the `[P, hidden]` output.

    `layer` maps the tensor suffixes (`attn_norm`, `wq`, ... `w2`) to their
    float32 weight arrays. `cos`/`sin` are the `[P, head_dim]` RoPE tables for
    the input positions. If `stages` is given, each intermediate is recorded
    under its Stage name for the dump mode (task 5.2).
    """
    p = hidden.shape[0]
    n_heads = C.NUM_HEADS
    n_kv = C.NUM_KV_HEADS
    head_dim = C.HEAD_DIM
    n_rep = n_heads // n_kv

    def record(name: str, value: np.ndarray) -> np.ndarray:
        if stages is not None:
            stages[name] = np.ascontiguousarray(value, dtype=np.float32)
        return value

    residual = hidden
    attn_norm = record("attn_norm", rms_norm(hidden, layer["attn_norm"]))

    q = record("wq", linear(attn_norm, layer["wq"]))  # [P, n_heads*head_dim]
    k = record("wk", linear(attn_norm, layer["wk"]))  # [P, n_kv*head_dim]
    v = record("wv", linear(attn_norm, layer["wv"]))  # [P, n_kv*head_dim]

    # [P, heads, head_dim] -> [heads, P, head_dim]
    qh = q.reshape(p, n_heads, head_dim).transpose(1, 0, 2)
    kh = k.reshape(p, n_kv, head_dim).transpose(1, 0, 2)
    vh = v.reshape(p, n_kv, head_dim).transpose(1, 0, 2)

    qh = apply_rope(qh, cos, sin)
    kh = apply_rope(kh, cos, sin)
    # record the rotated vectors back in [P, width] layout
    record("q_rope", qh.transpose(1, 0, 2).reshape(p, n_heads * head_dim))
    record("k_rope", kh.transpose(1, 0, 2).reshape(p, n_kv * head_dim))

    # grouped-query attention: kv head i serves query heads [i*n_rep, (i+1)*n_rep)
    kh_full = np.repeat(kh, n_rep, axis=0)  # [n_heads, P, head_dim]
    vh_full = np.repeat(vh, n_rep, axis=0)

    scale = np.float32(1.0 / math.sqrt(head_dim))
    scores = (qh @ kh_full.transpose(0, 2, 1)).astype(np.float32) * scale  # [n_heads, P, P]
    causal = np.triu(np.ones((p, p), dtype=bool), k=1)  # key position > query position
    scores = np.where(causal[None, :, :], np.float32(-np.inf), scores)
    record("attn_scores", scores)

    probs = softmax_lastaxis(scores)
    record("attn_probs", probs)

    context = (probs @ vh_full).astype(np.float32)  # [n_heads, P, head_dim]
    context = context.transpose(1, 0, 2).reshape(p, n_heads * head_dim)
    record("attn_context", context)

    attn_out = record("wo", linear(context, layer["wo"]))
    attn_residual = record("attn_residual", (residual + attn_out).astype(np.float32))

    ffn_norm = record("ffn_norm", rms_norm(attn_residual, layer["ffn_norm"]))
    gate = record("w1", linear(ffn_norm, layer["w1"]))
    up = record("w3", linear(ffn_norm, layer["w3"]))
    silu = gate * (np.float32(1.0) / (np.float32(1.0) + np.exp((-gate).astype(np.float32))))
    swiglu = record("swiglu", (silu * up).astype(np.float32))
    down = record("w2", linear(swiglu, layer["w2"]))
    ffn_residual = record("ffn_residual", (attn_residual + down).astype(np.float32))
    return ffn_residual


def layer_weights(weights, index: int) -> dict[str, np.ndarray]:
    """The nine float32 weight arrays of decoder layer `index`."""
    prefix = f"layer.{index}."
    suffixes = ("attn_norm", "wq", "wk", "wv", "wo", "ffn_norm", "w1", "w3", "w2")
    return {s: np.asarray(weights.tensor(prefix + s), dtype=np.float32) for s in suffixes}


def run_layer(
    weights,
    prompt_ids,
    index: int = 0,
    stages: dict[str, np.ndarray] | None = None,
) -> np.ndarray:
    """Embed `prompt_ids` and run decoder layer `index` once (task 5.1 path)."""
    emb = embeddings(weights, prompt_ids)
    if stages is not None:
        stages["embeddings"] = np.ascontiguousarray(emb, dtype=np.float32)
    position_ids = np.arange(emb.shape[0], dtype=np.int64)
    cos, sin = rope_cos_sin(position_ids, llama3_inv_freq())
    return transformer_layer(emb, layer_weights(weights, index), cos, sin, stages)


# --- Forward_Pass (task 5.2) ------------------------------------------------


def forward_pass(
    weights,
    prompt_ids,
    stages: dict[str, np.ndarray] | None = None,
    hidden_out: list[np.ndarray] | None = None,
) -> np.ndarray:
    """The full Forward_Pass: embed, stack all 16 layers, `final_norm`, `logits`.

    Returns the `[P, vocab]` float32 logits. Layer `i` uses the `layer.<i>.*`
    weights (R11.1, R11.3). When `stages` is given, only layer 0 records its 18
    layer-0 stages (so the dump set is the 18 layer-0 stages plus the
    whole-model `final_norm` and `logits`); layers 1…15 run with no recording.
    When `hidden_out` is given, it collects the 17 residual-stream states the
    verification mode compares against Hugging Face `output_hidden_states`: the
    input embeddings, then the `[P, hidden]` output of each of the 16 decoder
    layers, in order (R13.1). Accepts 1…2048 positions and runs whatever
    `prompt_ids` are passed, so the 42 acceptance ids run when the caller asks
    for them (R11.4).
    """
    emb = embeddings(weights, prompt_ids)
    p = emb.shape[0]
    if p > MAX_POSITIONS:
        raise OracleError(f"prompt has {p} positions, maximum is {MAX_POSITIONS}")
    if stages is not None:
        stages["embeddings"] = np.ascontiguousarray(emb, dtype=np.float32)
    if hidden_out is not None:
        hidden_out.append(np.ascontiguousarray(emb, dtype=np.float32))

    position_ids = np.arange(p, dtype=np.int64)
    cos, sin = rope_cos_sin(position_ids, llama3_inv_freq())

    hidden = emb
    for index in range(C.NUM_LAYERS):
        layer_stages = stages if index == 0 else None
        hidden = transformer_layer(hidden, layer_weights(weights, index), cos, sin, layer_stages)
        if hidden_out is not None:
            hidden_out.append(np.ascontiguousarray(hidden, dtype=np.float32))

    final_norm = rms_norm(hidden, np.asarray(weights.tensor("norm"), dtype=np.float32))
    if stages is not None:
        stages["final_norm"] = np.ascontiguousarray(final_norm, dtype=np.float32)

    # logits = final_norm · tok_embeddingsᵀ, width 128256 (tied embeddings).
    table = np.asarray(weights.tensor("tok_embeddings"), dtype=np.float32)  # [vocab, hidden]
    logits = (final_norm @ table.T).astype(np.float32)  # [P, vocab]
    if stages is not None:
        stages["logits"] = np.ascontiguousarray(logits, dtype=np.float32)
    return logits


# --- dump mode (task 5.2, Requirement 12) -----------------------------------


def _check_dump_dir(out_dir: Path) -> Path:
    """Resolve `out_dir` and refuse any path under `models/` or `tests/fixtures/` (R12.2)."""
    resolved = out_dir.resolve()
    for forbidden in FORBIDDEN_DUMP_ROOTS:
        root = forbidden.resolve()
        if resolved == root or root in resolved.parents:
            raise OracleError(f"dump directory {resolved} is under the forbidden tree {root}")
    return resolved


def dump_stages(weights, prompt_ids, out_dir: Path) -> int:
    """Compute the Forward_Pass and write every Stage as a `.npy`; return the count.

    Emits exactly the 20 Stage_Names files (the 18 layer-0 stages plus
    `final_norm` and `logits`), float32 and C-contiguous, one file per stage
    named `<stage>.npy` under `out_dir`, each written atomically so a failure
    leaves no partial file (R12.1, R12.3, R12.5).
    """
    out_dir = _check_dump_dir(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    stages: dict[str, np.ndarray] = {}
    forward_pass(weights, prompt_ids, stages)

    missing = [name for name in STAGE_NAMES if name not in stages]
    if missing:
        raise OracleError(f"Forward_Pass did not record stages: {', '.join(missing)}")

    count = 0
    for name in STAGE_NAMES:
        array = np.ascontiguousarray(stages[name], dtype=np.float32)
        with atomic_output(out_dir / f"{name}.npy") as handle:
            np.save(handle, array, allow_pickle=False)
        count += 1
    return count


# --- query-projection reference (task 5.4, Requirement 10.2) ----------------

# The first acceptance-prompt id: <|begin_of_text|> = 128000.
QUERY_REF_TOKEN = 128000


def write_query_projection_reference(weights, out_path: Path) -> int:
    """Write `WQ · E[128000]` (no RMSNorm) as a 2048-element `.npy`; return the count.

    The dedicated reference for the M3 query-projection gate. It reads the raw
    `tok_embeddings` row for the first acceptance-prompt id and the `layer.0.wq`
    weight through the fully validated Weight_Reader, and projects the raw
    embedding with no normalisation on either side: `q = WQ @ E[128000]`. This
    is deliberately different from the `wq` Stage dump, whose input is
    `attn_norm(embedding)`; the COBOL query-projection test (which also skips
    RMSNorm) compares against this, not the Stage. Written atomically so a
    failure leaves no partial file (R10.2).
    """
    table = weights.tensor("tok_embeddings")  # [vocab, hidden], read-only <f4
    emb = np.asarray(table[QUERY_REF_TOKEN], dtype=np.float32)  # [hidden]
    wq = np.asarray(weights.tensor("layer.0.wq"), dtype=np.float32)  # [out, in] row-major
    q = (wq @ emb).astype(np.float32)  # [out] = [2048]
    q = np.ascontiguousarray(q, dtype=np.float32)
    with atomic_output(out_path) as handle:
        np.save(handle, q, allow_pickle=False)
    return int(q.shape[0])


# --- per-operator references (task 1.3, Requirement 10.4) -------------------

# The token whose embedding row seeds the single-vector operator references
# (RMSNorm, RoPE, SwiGLU): the first acceptance-prompt id, <|begin_of_text|> =
# 128000, matching the query-projection reference and the per-operator drivers.
REF_TOKEN = QUERY_REF_TOKEN

# The RoPE operator reference rotates a head at this position by default: a
# non-zero position, so the rotation is a genuine change and not the identity.
ROPE_REF_POSITION = 7


def _save_npy(array: np.ndarray, out_path: Path) -> int:
    """Write `array` as a C-contiguous float32 `.npy` atomically; return its size."""
    array = np.ascontiguousarray(array, dtype=np.float32)
    with atomic_output(out_path) as handle:
        np.save(handle, array, allow_pickle=False)
    return int(array.size)


def write_rmsnorm_reference(weights, out_path: Path) -> int:
    """Write `rms_norm(E[128000], layer.0.attn_norm)` as a 2048-element `.npy`.

    The dedicated reference for the RMSNorm per-operator gate: the raw
    `tok_embeddings` row for the first acceptance-prompt id, normalised by the
    Oracle's `rms_norm` with the `layer.0.attn_norm` weight. This is exactly the
    Oracle's `attn_norm` Stage for a one-token prompt of that id, and the COBOL
    `test-rmsnorm` driver compares its RMSNorm output against it. Written
    atomically so a failure leaves no partial file (R10.4).
    """
    emb = embeddings(weights, [REF_TOKEN])[0]  # [hidden]
    weight = np.asarray(weights.tensor("layer.0.attn_norm"), dtype=np.float32)  # [hidden]
    return _save_npy(rms_norm(emb, weight), out_path)  # [2048]


def write_rope_table_reference(weights, out_path: Path) -> int:
    """Write the RoPE cos/sin tables as a `[2, 2048, 32]` float32 `.npy`.

    Index 0 is the cosine table and index 1 the sine table; entry `[.., p, i]`
    holds cos/sin(p * inv_freqᵢ) for position p in 0..2047 and pair i in 0..31,
    with the Llama 3-scaled inverse frequencies the Oracle uses
    (`llama3_inv_freq`). The COBOL RoPE_Init fills `RP-COS`/`RP-SIN` of the same
    2048x32 shape, so its dump is this array's bytes (the whole cosine table
    then the whole sine table). `weights` is accepted for a uniform writer
    signature; the tables come from the Architecture_Constants, which the
    weight-file header is validated to match. Written atomically (R10.4).
    """
    inv_freq = llama3_inv_freq()  # [32]
    positions = np.arange(MAX_POSITIONS, dtype=np.float32)  # [2048]
    freqs = positions[:, None] * inv_freq[None, :]  # [2048, 32]
    table = np.stack([np.cos(freqs), np.sin(freqs)], axis=0)  # [2, 2048, 32]
    return _save_npy(table, out_path)


def write_rope_reference(
    weights, out_dir: Path, position: int = ROPE_REF_POSITION
) -> dict[str, int]:
    """Write the RoPE per-operator references under `out_dir`; return {name: count}.

    Three `.npy` files, all derived from the same weights and all for layer 0,
    that the COBOL `test-rope` driver consumes with one `compare_dump.py` each:

    - `rope_head.npy` [64]: the Oracle `apply_rope` of query head 0 (the first
      64 elements of the `wq` projection of `attn_norm(E[128000])`) rotated at
      `position`. A non-zero position, so the result is a real rotation; the
      COBOL driver rotates the same head with `RP-ROTATE` and compares.
    - `q_rope.npy` [2048] and `k_rope.npy` [512]: the Oracle layer-0 `q_rope`
      and `k_rope` Stage rows for a one-token (position 0) prompt of 128000, the
      RoPE-in-context rows the COBOL forward path reproduces at position 0.

    Each file is written atomically, one at a time (R10.4).
    """
    stages: dict[str, np.ndarray] = {}
    run_layer(weights, [REF_TOKEN], index=0, stages=stages)
    head0 = stages["wq"][0][: C.HEAD_DIM]  # [64], the pre-RoPE query head 0
    cos, sin = rope_cos_sin(np.asarray([position], dtype=np.int64), llama3_inv_freq())
    rotated = apply_rope(head0[None, None, :], cos, sin)[0, 0]  # [64]

    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    arrays = (
        ("rope_head", rotated),
        ("q_rope", stages["q_rope"][0]),  # [2048]
        ("k_rope", stages["k_rope"][0]),  # [512]
    )
    return {name: _save_npy(array, out_dir / f"{name}.npy") for name, array in arrays}


def write_attention_reference(weights, out_path: Path) -> int:
    """Write the layer-0 `attn_context` for query head 0 over a two-position cache.

    The dedicated reference for the attention per-operator gate. The first two
    acceptance-prompt ids are run through Oracle layer 0; the reference is the
    `attn_context` Stage row for the second (query) position restricted to query
    head 0. Grouped-query head 0 attends to key/value head 0 over the two causal
    positions, keys from the Oracle `k_rope` and values from `wv`. 64 elements.
    Written atomically (R10.4).
    """
    prompt = acceptance_prompt_ids()[:2]
    stages: dict[str, np.ndarray] = {}
    run_layer(weights, prompt, index=0, stages=stages)
    context = stages["attn_context"]  # [2, 2048]
    return _save_npy(context[1][: C.HEAD_DIM], out_path)  # head 0 at position 1, [64]


def write_ffn_reference(weights, out_path: Path) -> int:
    """Write the layer-0 `swiglu` row 0 as an 8192-element `.npy`.

    The dedicated reference for the SwiGLU per-operator gate: the Oracle layer-0
    `swiglu` Stage for a one-token (position 0) prompt of 128000, i.e.
    `silu(w1 row 0) * w3 row 0` elementwise over the 8192 intermediate channels.
    The COBOL `test-ffn` driver feeds the Oracle `w1`/`w3` row 0 to `FN-SWIGLU`
    and compares against this. Written atomically (R10.4).
    """
    stages: dict[str, np.ndarray] = {}
    run_layer(weights, [REF_TOKEN], index=0, stages=stages)
    return _save_npy(stages["swiglu"][0], out_path)  # [8192]


# --- verification mode (task 7.1, Requirement 13) ---------------------------


def _argmax_lowest(row: np.ndarray) -> int:
    """Index of the maximum of a 1-D logits row, the lowest index on ties.

    Matches `tools.make_fixtures.argmax_lowest` (which built the fixture): -0.0
    and 0.0 tie, and NaN is refused because it has no place in the order.
    """
    row = np.asarray(row)
    nan = np.flatnonzero(np.isnan(row))
    if nan.size:
        raise OracleError(f"logits contain NaN at index {int(nan[0])}")
    return int(np.flatnonzero(row == row.max())[0])


def _max_abs_diff(actual: np.ndarray, expected: np.ndarray) -> tuple[float, tuple[int, ...]]:
    """Largest absolute element-wise difference and its index, computed in float64.

    float64 so the measurement itself never loses a bit of the float32 gap.
    """
    a = np.asarray(actual, dtype=np.float64)
    e = np.asarray(expected, dtype=np.float64)
    if a.shape != e.shape:
        raise OracleError(f"shape mismatch comparing arrays: {a.shape} vs {e.shape}")
    diff = np.abs(a - e)
    flat = int(np.argmax(diff))
    return float(diff.flat[flat]), tuple(int(x) for x in np.unravel_index(flat, diff.shape))


def _round_up_1sig(x: float) -> float:
    """Round `x` up to one significant figure, giving a round number (e.g. 3.7e-5 → 4e-5)."""
    if x <= 0.0:
        return 0.0
    exp = math.floor(math.log10(x))
    frac = x / (10.0**exp)
    return math.ceil(frac - 1e-12) * (10.0**exp)


def load_acceptance_fixture() -> dict:
    """The parsed Acceptance_Fixture dict, or raise OracleError naming the missing input."""
    try:
        fixture = json.loads(ACCEPTANCE_FIXTURE.read_text(encoding="utf-8"))
    except OSError as exc:
        raise OracleError(
            f"acceptance fixture unavailable: cannot read {ACCEPTANCE_FIXTURE}: {exc}"
        ) from exc
    except ValueError as exc:
        raise OracleError(f"acceptance fixture is not valid JSON: {exc}") from exc
    return fixture


def acceptance_prompt_ids() -> list[int]:
    """The 42 `prompt_ids` of the Acceptance_Fixture, or raise OracleError."""
    fixture = load_acceptance_fixture()
    ids = fixture.get("prompt_ids")
    if not isinstance(ids, list) or not ids:
        raise OracleError("acceptance fixture has no non-empty prompt_ids")
    return [int(x) for x in ids]


def oracle_greedy(weights, prompt_ids, max_new: int, stop_ids=C.GENERATION_EOS_IDS) -> list[int]:
    """Greedy ids the Oracle decodes from `prompt_ids`, stopping at a stop id (R13.4).

    No KV cache: each step recomputes the Forward_Pass over the growing
    sequence and takes the lowest-id argmax of the last position. Returns the
    generated ids including the final stop id. Stops early at `max_new` tokens.
    """
    ids = list(prompt_ids)
    generated: list[int] = []
    stop = set(int(s) for s in stop_ids)
    while True:
        logits = forward_pass(weights, ids)
        nxt = _argmax_lowest(logits[-1])
        generated.append(nxt)
        if nxt in stop:
            break
        if len(generated) >= max_new:
            break
        ids.append(nxt)
    return generated


def reference_outputs(checkpoint: Path, prompt_ids) -> tuple[np.ndarray, list[np.ndarray]]:
    """Reference_Transformer float32 eager logits and the 17 hidden states (R13.1, R13.6).

    Loads Llama 3.2 1B Instruct from the Checkpoint in float32 with eager
    attention and runs one forward pass over the prompt with
    `output_hidden_states=True`. Returns the `[P, vocab]` logits and the 17
    `[P, hidden]` states (input embeddings, then each decoder layer's output).
    Raises OracleError naming the unavailable input on any failure.
    """
    checkpoint = Path(checkpoint)
    if not checkpoint.is_dir():
        raise OracleError(
            f"Reference_Transformer unavailable: checkpoint directory {checkpoint} is missing"
        )
    try:
        import torch
        import transformers
    except ImportError as exc:
        raise OracleError(f"Reference_Transformer unavailable: cannot import {exc.name}") from exc

    torch.set_num_threads(4)
    try:
        torch.set_num_interop_threads(1)
    except RuntimeError:
        pass  # already fixed earlier in the process; harmless
    torch.use_deterministic_algorithms(True)

    try:
        model = transformers.AutoModelForCausalLM.from_pretrained(
            str(checkpoint), torch_dtype=torch.float32, attn_implementation="eager"
        ).eval()
    except Exception as exc:  # noqa: BLE001 - report any load failure as an unavailable input
        raise OracleError(f"Reference_Transformer unavailable: {exc}") from exc

    with torch.inference_mode():
        out = model(
            input_ids=torch.tensor([list(prompt_ids)], dtype=torch.long),
            output_hidden_states=True,
            use_cache=False,
        )
    logits = out.logits[0].to(torch.float32).numpy()
    hidden = [h[0].to(torch.float32).numpy() for h in out.hidden_states]
    expected_states = C.NUM_LAYERS + 1
    if len(hidden) != expected_states:
        raise OracleError(
            f"Reference_Transformer returned {len(hidden)} hidden states, "
            f"expected {expected_states}"
        )
    return logits, hidden


def _comparison_points(
    oracle_hidden: list[np.ndarray],
    oracle_final_norm: np.ndarray,
    oracle_logits: np.ndarray,
    ref_hidden: list[np.ndarray],
    ref_logits: np.ndarray,
) -> list[tuple[str, np.ndarray, np.ndarray]]:
    """The 18 ordered (label, oracle, reference) comparison points: 17 states + logits.

    Hugging Face's `output_hidden_states` returns 17 residual-stream states, but
    its last one (`hidden_states[16]`) is taken *after* the model's final
    RMSNorm, not the raw layer-15 output. So the 17 points are: the input
    embeddings, the raw output of decoder layers 0…14, and then the Oracle's
    `final_norm` against HF's post-norm final state — a like-for-like compare
    that still catches a layer-15 error (it would perturb `final_norm`). The
    final logits follow as the 18th point.
    """
    points: list[tuple[str, np.ndarray, np.ndarray]] = [
        ("input embeddings", oracle_hidden[0], ref_hidden[0])
    ]
    for i in range(C.NUM_LAYERS - 1):  # layers 0…14 (HF states 1…15)
        points.append((f"hidden state after layer {i}", oracle_hidden[i + 1], ref_hidden[i + 1]))
    # HF state 16 is final_norm(layer-15 output), not the raw layer-15 output.
    points.append(("final norm (after layer 15)", oracle_final_norm, ref_hidden[C.NUM_LAYERS]))
    points.append(("final logits", oracle_logits, ref_logits))
    return points


def verify(weights, checkpoint: Path = DEFAULT_CHECKPOINT) -> bool:
    """Run the Oracle verification against Hugging Face; return True iff it passed.

    Binding discrete gate (R13.3, R13.4): argmax equal at every input position
    and greedy ids equal the fixture `answer_ids` in order, stopping at the
    fixture stop ids. Secondary float check (R13.2): each of the 17 hidden-state
    points and the final logits against its measured-and-margin bound, gated by
    the hard VERIFY_CEILING sanity ceiling, earliest failing layer reported
    first. On any disagreement reports it and returns False without altering the
    fixture or widening a bound (R13.5). Raises OracleError if the fixture or the
    Reference is unavailable (R13.6).
    """
    fixture = load_acceptance_fixture()
    prompt_ids = fixture.get("prompt_ids")
    if not isinstance(prompt_ids, list) or not prompt_ids:
        raise OracleError("acceptance fixture has no non-empty prompt_ids")
    prompt_ids = [int(x) for x in prompt_ids]
    answer_ids = fixture.get("answer_ids")
    if not isinstance(answer_ids, list):
        raise OracleError("acceptance fixture has no answer_ids")
    answer_ids = [int(x) for x in answer_ids]
    stop_id = int(fixture.get("stop_id"))
    max_new = int(fixture.get("max_new_tokens", 128))

    print(
        f"{PREFIX} VERIFY: computing the Oracle Forward_Pass for {len(prompt_ids)} tokens",
        flush=True,
    )
    oracle_hidden: list[np.ndarray] = []
    oracle_stages: dict[str, np.ndarray] = {}
    oracle_logits = forward_pass(
        weights, prompt_ids, stages=oracle_stages, hidden_out=oracle_hidden
    )
    oracle_final_norm = oracle_stages["final_norm"]

    print(f"{PREFIX} VERIFY: greedy-decoding with the Oracle", flush=True)
    oracle_greedy_ids = oracle_greedy(weights, prompt_ids, max_new=max_new)

    print(f"{PREFIX} VERIFY: loading the Reference_Transformer (float32 eager)", flush=True)
    ref_logits, ref_hidden = reference_outputs(checkpoint, prompt_ids)

    passed = True

    # Discrete gate (binding): argmax at every input position (R13.3).
    positions = oracle_logits.shape[0]
    argmax_mismatch: list[tuple[int, int, int]] = []
    for pos in range(positions):
        o = _argmax_lowest(oracle_logits[pos])
        r = _argmax_lowest(ref_logits[pos])
        if o != r:
            argmax_mismatch.append((pos, o, r))
    if argmax_mismatch:
        passed = False
        print(
            f"{PREFIX} VERIFY: FAIL argmax differs at {len(argmax_mismatch)} positions",
            flush=True,
        )
        for pos, o, r in argmax_mismatch:
            print(f"  position {pos}: oracle {o} vs reference {r}", flush=True)
    else:
        print(f"{PREFIX} VERIFY: argmax equal at every one of {positions} positions", flush=True)

    # Discrete gate (binding): greedy ids equal the fixture answer_ids (R13.4).
    expected_greedy = answer_ids + [stop_id]
    if oracle_greedy_ids != expected_greedy:
        passed = False
        print(f"{PREFIX} VERIFY: FAIL greedy ids differ from the fixture", flush=True)
        print(f"  oracle:   {oracle_greedy_ids}", flush=True)
        print(f"  fixture:  {expected_greedy} (answer_ids + stop_id)", flush=True)
    elif oracle_greedy_ids[-1] not in C.GENERATION_EOS_IDS:
        passed = False
        print(
            f"{PREFIX} VERIFY: FAIL greedy stopped at {oracle_greedy_ids[-1]}, "
            f"not a stop id {list(C.GENERATION_EOS_IDS)}",
            flush=True,
        )
    else:
        print(
            f"{PREFIX} VERIFY: greedy ids match answer_ids, stopped at {stop_id}",
            flush=True,
        )

    # Secondary float check: measured max abs diff at each comparison point.
    points = _comparison_points(
        oracle_hidden, oracle_final_norm, oracle_logits, ref_hidden, ref_logits
    )
    measured: list[tuple[str, float, tuple[int, ...]]] = []
    for label, actual, expected in points:
        diff, loc = _max_abs_diff(actual, expected)
        measured.append((label, diff, loc))

    over_ceiling = [(label, diff, loc) for label, diff, loc in measured if diff > VERIFY_CEILING]
    if over_ceiling:
        # A breach of the hard 1e-3 ceiling means an Oracle bug, not a bound to
        # commit. Record no bound, mark not passed, and print every measured
        # diff (all 16 decoder layers and the final logits) for inspection.
        passed = False
        print(
            f"{PREFIX} VERIFY: FAIL measured max abs diff exceeds the {VERIFY_CEILING:g} "
            f"sanity ceiling at {len(over_ceiling)} point(s); recording no bound",
            flush=True,
        )
        for label, diff, loc in measured:
            flag = "  <-- over ceiling" if diff > VERIFY_CEILING else ""
            print(f"  {label}: max abs diff {diff:.6e} at index {loc}{flag}", flush=True)
    elif VERIFY_BOUNDS:
        # Regression guard: every measured diff must stay within its recorded
        # bound. Report the earliest failing layer first.
        over_bound = [
            (label, diff, loc)
            for label, diff, loc in measured
            if label in VERIFY_BOUNDS and diff > VERIFY_BOUNDS[label]
        ]
        if over_bound:
            passed = False
            print(f"{PREFIX} VERIFY: FAIL measured diff exceeds a recorded bound", flush=True)
            for label, diff, loc in over_bound:
                print(
                    f"  {label}: max abs diff {diff:.6e} at index {loc} "
                    f"exceeds bound {VERIFY_BOUNDS[label]:g}",
                    flush=True,
                )
        else:
            print(
                f"{PREFIX} VERIFY: all {len(measured)} float bounds held "
                f"(max abs diff within the recorded measured-and-margin bounds)",
                flush=True,
            )
    else:
        # Measuring run: the ceiling is cleared and no bound is recorded yet.
        # Print the measured numbers and the proposed measured-and-margin bounds
        # to record in VERIFY_BOUNDS and design.md's bounds table.
        print(
            f"{PREFIX} VERIFY: measuring run (no bounds recorded); "
            f"all measured diffs are within the {VERIFY_CEILING:g} ceiling",
            flush=True,
        )
        for label, diff, loc in measured:
            bound = _round_up_1sig(diff * VERIFY_MARGIN)
            print(
                f"  {label}: measured {diff:.6e} at index {loc} -> bound {bound:g}",
                flush=True,
            )

    return passed


# --- prompt source ----------------------------------------------------------


def prompt_for_length(prompt_len: int | None) -> list[int]:
    """The prompt ids to run: the acceptance ids, truncated to `prompt_len` positions.

    `prompt_len` of None means the whole 42-id acceptance prompt (reserved for
    the checkpoint). A value selects the first `prompt_len` acceptance ids, so
    the per-task gate runs a one-token prompt.
    """
    ids = acceptance_prompt_ids()
    if prompt_len is None:
        return ids
    if prompt_len < 1 or prompt_len > MAX_POSITIONS:
        raise OracleError(f"--prompt-len must be between 1 and {MAX_POSITIONS}, got {prompt_len}")
    if prompt_len > len(ids):
        raise OracleError(f"--prompt-len {prompt_len} exceeds the {len(ids)} acceptance prompt ids")
    return ids[:prompt_len]


# --- command line -----------------------------------------------------------


def _run_dump(args) -> int:
    out_dir = Path(args.dump)
    prompt_ids = prompt_for_length(args.prompt_len)
    with load_weights(args.weights) as weights:
        count = dump_stages(weights, prompt_ids, out_dir)
    print(f"{PREFIX} DUMP: {count} .npy files in {args.dump}", flush=True)
    return 0


def _run_query_ref(args) -> int:
    out_path = Path(args.query_ref)
    with load_weights(args.weights) as weights:
        count = write_query_projection_reference(weights, out_path)
    print(f"{PREFIX} QUERY-REF: wrote {count} values to {args.query_ref}", flush=True)
    return 0


def _run_rmsnorm_ref(args) -> int:
    out_path = Path(args.rmsnorm_ref)
    with load_weights(args.weights) as weights:
        count = write_rmsnorm_reference(weights, out_path)
    print(f"{PREFIX} RMSNORM-REF: wrote {count} values to {args.rmsnorm_ref}", flush=True)
    return 0


def _run_rope_table_ref(args) -> int:
    out_path = Path(args.rope_table_ref)
    with load_weights(args.weights) as weights:
        count = write_rope_table_reference(weights, out_path)
    print(f"{PREFIX} ROPE-TABLE-REF: wrote {count} values to {args.rope_table_ref}", flush=True)
    return 0


def _run_rope_ref(args) -> int:
    out_dir = Path(args.rope_ref)
    with load_weights(args.weights) as weights:
        counts = write_rope_reference(weights, out_dir, position=args.rope_pos)
    summary = ", ".join(f"{name} ({count})" for name, count in counts.items())
    print(
        f"{PREFIX} ROPE-REF: wrote {summary} under {args.rope_ref} at position {args.rope_pos}",
        flush=True,
    )
    return 0


def _run_attention_ref(args) -> int:
    out_path = Path(args.attention_ref)
    with load_weights(args.weights) as weights:
        count = write_attention_reference(weights, out_path)
    print(f"{PREFIX} ATTENTION-REF: wrote {count} values to {args.attention_ref}", flush=True)
    return 0


def _run_ffn_ref(args) -> int:
    out_path = Path(args.ffn_ref)
    with load_weights(args.weights) as weights:
        count = write_ffn_reference(weights, out_path)
    print(f"{PREFIX} FFN-REF: wrote {count} values to {args.ffn_ref}", flush=True)
    return 0


def _run_verify(args) -> int:
    with load_weights(args.weights) as weights:
        passed = verify(weights, Path(args.checkpoint))
    if passed:
        print(f"{PREFIX} VERIFY: all passed", flush=True)
        return 0
    print(f"{PREFIX} VERIFY: not passed", flush=True)
    return 1


def main(argv: list[str] | None = None) -> int:
    install_signal_cleanup()
    if argv is None:
        argv = sys.argv[1:]
    parser = argparse.ArgumentParser(prog="tools.oracle", description=__doc__.split("\n")[0])
    parser.add_argument(
        "--weights",
        default=str(DEFAULT_WEIGHTS),
        help="Weight_File to read (default: the committed models/cobotron/weights.bin)",
    )
    parser.add_argument(
        "--dump",
        metavar="DIR",
        help="dump every Stage as a .npy under DIR (default build/oracle-dump)",
    )
    parser.add_argument(
        "--prompt-len",
        type=int,
        default=None,
        help="run the first N acceptance prompt ids (default: all 42)",
    )
    parser.add_argument(
        "--query-ref",
        metavar="PATH",
        help="write the raw-embedding WQ·E[128000] query-projection reference to PATH",
    )
    parser.add_argument(
        "--rmsnorm-ref",
        metavar="PATH",
        help="write the rms_norm(E[128000], layer.0.attn_norm) reference to PATH",
    )
    parser.add_argument(
        "--rope-table-ref",
        metavar="PATH",
        help="write the [2, 2048, 32] RoPE cos/sin tables reference to PATH",
    )
    parser.add_argument(
        "--rope-ref",
        metavar="DIR",
        help="write the RoPE rope_head/q_rope/k_rope references as .npy files under DIR",
    )
    parser.add_argument(
        "--rope-pos",
        type=int,
        default=ROPE_REF_POSITION,
        help=f"position for the --rope-ref rotated head (default {ROPE_REF_POSITION})",
    )
    parser.add_argument(
        "--attention-ref",
        metavar="PATH",
        help="write the layer-0 attn_context (query head 0, two-position cache) to PATH",
    )
    parser.add_argument(
        "--ffn-ref",
        metavar="PATH",
        help="write the layer-0 swiglu row 0 reference to PATH",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="verify the Forward_Pass against Hugging Face transformers (checkpoint run)",
    )
    parser.add_argument(
        "--checkpoint",
        default=str(DEFAULT_CHECKPOINT),
        help="Hugging Face checkpoint directory for verification (default under models/)",
    )
    args = parser.parse_args(argv)

    try:
        if args.verify:
            return _run_verify(args)
        if args.query_ref is not None:
            return _run_query_ref(args)
        if args.rmsnorm_ref is not None:
            return _run_rmsnorm_ref(args)
        if args.rope_table_ref is not None:
            return _run_rope_table_ref(args)
        if args.rope_ref is not None:
            return _run_rope_ref(args)
        if args.attention_ref is not None:
            return _run_attention_ref(args)
        if args.ffn_ref is not None:
            return _run_ffn_ref(args)
        if args.dump is None:
            args.dump = str(DEFAULT_DUMP_DIR)
        return _run_dump(args)
    except (OSError, OracleError, UsageError) as exc:
        print(f"{PREFIX}: error: {exc}", flush=True)
        return 1
    except Interrupted as exc:
        return exc.exit_status


if __name__ == "__main__":
    sys.exit(main())
