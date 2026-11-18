"""Degenerate top-k / top-p property test for the M6 sampler (task 1.4).

This drives `build/sampler-harness` in temperature mode (`SM-MODE = 1`) over
logit vectors that have a single strictly largest logit, and checks that the
two degenerate truncations each collapse the candidate set to that one token:

  - `--top-k 1` (with `--top-p 1.0`, so only the count cut fires) keeps the one
    most probable token;
  - a `--top-p` small enough that the single most probable token's cumulative
    probability already meets it (a tiny 1e-6 here) keeps only that one token.

In both cases the kept set is the token with the largest logit, which is the
numpy lowest-index argmax; the renormalised draw then returns that id for every
seed, so the result is the greedy argmax independent of the PRNG draw. Each run
reports the final candidate count, which must be 1 (the set collapsed), and the
renormalised probability sum, which must be ~1.

The harness reads one binary record (mode, temperature, top-k, top-p, seed,
then 128256 float32 logits), CALLs `SM-SEED` then `SM-SAMPLE`, and writes the
selected id, the Result_Code, and the final candidate count and probability
sum. It never runs the model, so each run is a cheap subprocess over
constructed logits.

Property 6 (R8.4, R8.5, R8.7): degenerate truncation collapses to the greedy
argmax. Two Hypothesis tests run through `Run.property` (the top-k facet and
the top-p facet), both tagged Property 6; `main` runs both and ends with a
single `Run.finish`, printing `SAMPLER-TOPKP TESTS: all passed` on success
(exit 0). The pass name is spelled `SAMPLER-TOPKP` to match the task gate; the
file-stem rule would otherwise derive `SAMPLER-TOPK-TOPP`, so the name is
passed to `Run.finish` explicitly.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, Run
from hypothesis import assume, given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "sampler-harness"

# The pass line the task gate expects (not the file-stem default SAMPLER-TOPK-TOPP).
PASS_NAME = "SAMPLER-TOPKP"

VOCAB = 128256
WINDOW = 30.0  # Candidate_Window (natural-log units), the SM-WINDOW 78 literal.
# A top-p so small that any dominant token's probability already meets it, so
# the kept leading run is just that one token (the task's "very small top_p").
DEGENERATE_TOP_P = 1e-6

# Input header: mode i32, temperature f64, top-k i32, top-p f64, seed i32, then
# 128256 float32 logits (packed separately). Matches tests/cobol/sampler-harness.cob.
IN_HEADER = struct.Struct("<i d i d i")
# Output record: id i32, Result_Code i32, candidate count i32, prob sum f64.
OUT_REC = struct.Struct("<i i i d")

# The collapse must hold for every seed (seed-independence of the degenerate
# case): the extremes of the validated 0..2^31-1 range plus a few in between.
SEEDS = (0, 1, 7, 42, 2**31 - 1)


def ensure_harness() -> None:
    """Build build/sampler-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/sampler-harness"], cwd=REPO_ROOT, check=True)


def run_sample(
    mode: int,
    temp: float,
    top_k: int,
    top_p: float,
    seed: int,
    logits: np.ndarray,
    tmpdir: Path,
) -> tuple[int, int, int, float]:
    """Drive the harness once; return (id, Result_Code, cand_count, cand_sum)."""
    l32 = np.asarray(logits, dtype="<f4")
    assert l32.size == VOCAB
    record = IN_HEADER.pack(mode, temp, top_k, top_p, seed) + l32.tobytes()
    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        raise RuntimeError(f"sampler-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    sid, rc, count, csum = OUT_REC.unpack(out_path.read_bytes())
    return sid, rc, count, csum


def dominant_logits(seed: int) -> tuple[np.ndarray, float, int]:
    """A float32 logit vector with a single strictly largest logit.

    A wide spread (std ~20) keeps a window cluster of a few hundred candidates
    so both truncations genuinely cut a many-token set down to one, and a
    margin of at least 3 natural-log units above the next logit makes the peak
    the unambiguous, strictly dominant maximum. Returns the vector, a positive
    temperature, and the numpy lowest-index argmax (the peak index).
    """
    rng = np.random.default_rng(seed)
    logits = (rng.standard_normal(VOCAB) * 20.0).astype(np.float32)
    temp = float(rng.uniform(0.7, 1.3))
    peak_idx = int(rng.integers(0, VOCAB))
    margin = float(rng.uniform(3.0, 8.0))
    logits[peak_idx] = np.float32(float(logits.max()) + margin)
    expected = int(np.argmax(logits))
    assert expected == peak_idx, "constructed peak is not the unique argmax"
    return logits, temp, expected


def peak_probability(logits: np.ndarray, temp: float) -> float:
    """The largest candidate softmax probability, mirroring the sampler.

    Reconstructs the window prune (raw logit >= maxraw - 30*T) and the softmax
    over it in float64, exactly as cobol/sampler.cob does, and returns the
    maximum probability (the dominant token's). Used only to confirm the chosen
    degenerate top_p sits well below it, so the kept leading run is one token.
    """
    l64 = logits.astype(np.float64)
    maxraw = float(l64.max())
    thresh = maxraw - WINDOW * temp
    mask = l64 >= thresh
    scaled = l64[mask] / temp
    probs = np.exp(scaled - maxraw / temp)
    probs = probs / probs.sum()
    return float(probs.max())


# --- Property 6 (top-k facet) -------------------------------------------------


def property_6_topk_collapses(run: Run, tmpdir: Path) -> bool:
    """`--top-k 1` returns the greedy argmax for every seed."""
    title = "Property 6: top-k=1 collapses to the greedy argmax"

    # Feature: m6-generation-cli, Property 6: Degenerate truncation collapses to the greedy argmax
    # **Validates: Requirements 8.4, 8.7**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        logits, temp, expected = dominant_logits(seed)
        for s in SEEDS:
            # top_k=1, top_p=1.0 so only the count cut fires.
            sid, rc, count, csum = run_sample(1, temp, 1, 1.0, s, logits, tmpdir)
            assert rc == 0, f"seed={seed}, draw={s}: Result_Code {rc}, expected 0"
            assert sid == expected, (
                f"seed={seed}, draw={s}: top-k=1 returned id {sid}, expected argmax {expected}"
            )
            # The kept set collapsed to the single most probable token.
            assert count == 1, f"seed={seed}, draw={s}: candidate count {count}, expected 1"
            assert 1.0 - 1e-5 <= csum <= 1.0 + 1e-5, (
                f"seed={seed}, draw={s}: renormalised sum {csum} outside [1-1e-5, 1+1e-5]"
            )

    return run.property(prop, title)


# --- Property 6 (top-p facet) -------------------------------------------------


def property_6_topp_collapses(run: Run, tmpdir: Path) -> bool:
    """A tiny `--top-p` returns the greedy argmax for every seed."""
    title = "Property 6: degenerate top-p collapses to the greedy argmax"

    # Feature: m6-generation-cli, Property 6: Degenerate truncation collapses to the greedy argmax
    # **Validates: Requirements 8.5, 8.7**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        logits, temp, expected = dominant_logits(seed)
        # The dominant token's probability must exceed the degenerate top_p so
        # the shortest leading run reaching top_p is that one token; the
        # construction guarantees this with a wide margin, so the assume never
        # discards a real example, only a rounding-boundary one.
        assume(peak_probability(logits, temp) > DEGENERATE_TOP_P * 10.0)
        for s in SEEDS:
            # top_k=0 so only the probability-mass cut fires.
            sid, rc, count, csum = run_sample(1, temp, 0, DEGENERATE_TOP_P, s, logits, tmpdir)
            assert rc == 0, f"seed={seed}, draw={s}: Result_Code {rc}, expected 0"
            assert sid == expected, (
                f"seed={seed}, draw={s}: top-p={DEGENERATE_TOP_P} returned id {sid}, "
                f"expected argmax {expected}"
            )
            # The kept leading run collapsed to the single dominant token.
            assert count == 1, f"seed={seed}, draw={s}: candidate count {count}, expected 1"
            assert 1.0 - 1e-5 <= csum <= 1.0 + 1e-5, (
                f"seed={seed}, draw={s}: renormalised sum {csum} outside [1-1e-5, 1+1e-5]"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="sampler-topkp-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_6_topk_collapses(run, tmpdir)
        property_6_topp_collapses(run, tmpdir)
    run.finish(PASS_NAME)


if __name__ == "__main__":
    main()
