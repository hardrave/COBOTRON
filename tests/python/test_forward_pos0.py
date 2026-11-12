"""Single-position forward-pass parity test for the M5 forward pass (task 7.1).

This drives `build/forward-harness` in the `forward` mode (task 7.1): WL-LOAD
the committed Weight_File, RP-INIT the RoPE tables, KV-RESET, set FW-CAPTURE on,
and run one `FW-TOKEN` at position 0 for the first acceptance-prompt id. The
harness writes a 707,840-byte Raw_Float32_Dump of every captured layer-0 stage
(in the Oracle's stage order), the whole-model `final_norm`, and the 128256
logits.

The test runs the Oracle for the same one-token prompt in process (the same
computation `tools.oracle --dump --prompt-len 1` performs) and compares every
stage against it under the per-stage Comparison_Tolerance recorded in
docs/testing.md, with `embeddings` required bit-for-bit (R8.1, R11.3). At a
single position the causal part of `attn_scores`/`attn_probs` is one entry per
head (32 values); the softmax over that single key is exactly 1.

Tolerances are the ones in docs/testing.md and design.md's bounds table and are
never widened. The Oracle is authoritative: a disagreement beyond tolerance is a
COBOL defect to fix (the earliest failing stage first), not a tolerance to
loosen and never a reason to edit the fixture.

On success the last line is `FORWARD-POS0 TESTS: all passed` (exit 0).
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import Run, driver_name

from tools.convert_weights import DEFAULT_OUT_DIR, OUT_NAME
from tools.oracle import acceptance_prompt_ids, forward_pass
from tools.weight_format import open_weights

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "forward-harness"
WEIGHTS = DEFAULT_OUT_DIR / OUT_NAME

# `forward` input record header: mode (16s), eps (d, unused), the token id in
# the i32 `len` field (FH-IN-LEN), and the position in the i32 that redefines
# the fill field (FH-IN-POS). The two trailing 2048-float vectors are unused.
IN_HEADER = struct.Struct("<16sdii")
IN_PAD = b"\x00" * (2048 * 4 * 2)

# The stages the harness writes, in order, with their float counts. The sum
# (176,960 floats = 707,840 bytes) is the whole dump record.
STAGE_LAYOUT: list[tuple[str, int]] = [
    ("embeddings", 2048),
    ("attn_norm", 2048),
    ("wq", 2048),
    ("wk", 512),
    ("wv", 512),
    ("q_rope", 2048),
    ("k_rope", 512),
    ("attn_scores", 32),
    ("attn_probs", 32),
    ("attn_context", 2048),
    ("wo", 2048),
    ("attn_residual", 2048),
    ("ffn_norm", 2048),
    ("w1", 8192),
    ("w3", 8192),
    ("swiglu", 8192),
    ("w2", 2048),
    ("ffn_residual", 2048),
    ("final_norm", 2048),
    ("logits", 128256),
]
TOTAL = sum(n for _, n in STAGE_LAYOUT)

# Per-stage (rtol, atol) from docs/testing.md; embeddings is bit-exact (0, 0).
TOL: dict[str, tuple[float, float]] = {
    "embeddings": (0.0, 0.0),
    "attn_norm": (1e-4, 1e-5),
    "wq": (1e-4, 0.002048),
    "wk": (1e-4, 0.002048),
    "wv": (1e-4, 0.002048),
    "q_rope": (1e-4, 0.002048),
    "k_rope": (1e-4, 0.002048),
    "attn_scores": (1e-3, 0.002048),
    "attn_probs": (1e-3, 1e-4),
    "attn_context": (1e-4, 0.002048),
    "wo": (1e-4, 0.002048),
    "attn_residual": (1e-4, 0.002048),
    "ffn_norm": (1e-4, 1e-5),
    "w1": (1e-4, 0.002048),
    "w3": (1e-4, 0.002048),
    "swiglu": (1e-3, 0.002048),
    "w2": (1e-4, 0.008192),
    "ffn_residual": (1e-4, 0.002048),
    "final_norm": (1e-4, 1e-5),
    "logits": (1e-4, 0.002048),
}


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def run_forward(token_id: int, position: int, tmpdir: Path) -> dict[str, np.ndarray]:
    """Drive the harness `forward` mode; return {stage: float32 vector}."""
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    record = IN_HEADER.pack(b"forward".ljust(16), 0.0, token_id, position) + IN_PAD
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run(
        [str(HARNESS)], env=env, capture_output=True, text=True, timeout=180, cwd=REPO_ROOT
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    data = np.fromfile(out_path, dtype="<f4")
    if data.size != TOTAL:
        raise RuntimeError(f"forward dump has {data.size} floats, expected {TOTAL}")

    out: dict[str, np.ndarray] = {}
    offset = 0
    for name, count in STAGE_LAYOUT:
        out[name] = data[offset : offset + count].copy()
        offset += count
    return out


def oracle_stages(token_id: int) -> dict[str, np.ndarray]:
    """The Oracle's one-position stages for `token_id`, each as a float32 vector.

    Runs `forward_pass` on the one-token prompt in process (the computation the
    `--dump --prompt-len 1` CLI performs). `attn_scores`/`attn_probs` reduce to
    the 32 per-head causal entries for position 0 (the single key).
    """
    with open_weights(WEIGHTS, verify_payload=False) as weights:
        stages: dict[str, np.ndarray] = {}
        logits = forward_pass(weights, [token_id], stages)

    ref: dict[str, np.ndarray] = {}
    for name, _ in STAGE_LAYOUT:
        if name == "logits":
            ref[name] = np.ascontiguousarray(logits[0], dtype=np.float32)
        elif name in ("attn_scores", "attn_probs"):
            ref[name] = np.ascontiguousarray(stages[name][:, 0, 0], dtype=np.float32)
        else:
            ref[name] = np.ascontiguousarray(stages[name][0], dtype=np.float32)
    return ref


def compare_stage(run: Run, name: str, cobol: np.ndarray, oracle: np.ndarray) -> None:
    """Compare one stage under its recorded tolerance (embeddings bit-for-bit)."""
    rtol, atol = TOL[name]
    if not run.check(
        cobol.size == oracle.size,
        f"{name}: COBOL has {cobol.size} elements, Oracle has {oracle.size}",
    ):
        return

    if name == "embeddings":
        # The embedding row is copied bit-for-bit from the float32 weights;
        # no arithmetic, so exact equality is required (R8.1, R11.3).
        if run.check(
            np.array_equal(cobol, oracle),
            f"{name}: not bit-for-bit equal to the float32 weight row",
        ):
            print(f"ok {name} (bit-for-bit, {cobol.size} values)", flush=True)
        return

    diff = np.abs(cobol.astype(np.float64) - oracle.astype(np.float64))
    if np.allclose(cobol, oracle, rtol=rtol, atol=atol):
        print(f"ok {name} (max abs {float(diff.max()):.3e}, rtol={rtol}, atol={atol})", flush=True)
        return
    j = int(diff.argmax())
    run.check(
        False,
        f"{name}: differs, max abs {float(diff[j]):.3e} at index {j} "
        f"(cobol {float(cobol[j])}, oracle {float(oracle[j])}, rtol={rtol}, atol={atol})",
    )


def main() -> None:
    ensure_harness()
    run = Run()
    token = acceptance_prompt_ids()[0]
    ref = oracle_stages(token)
    with tempfile.TemporaryDirectory(prefix="fwd-pos0-", dir=REPO_ROOT / "build") as tmp:
        cobol = run_forward(token, 0, Path(tmp))
    for name, _ in STAGE_LAYOUT:
        compare_stage(run, name, cobol[name], ref[name])
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
