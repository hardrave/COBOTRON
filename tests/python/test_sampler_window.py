"""Temperature-pipeline property tests for the M6 sampler (task 1.2).

These drive `build/sampler-harness` in temperature mode (`SM-MODE = 1`) with no
top-k or top-p truncation (`--top-k 0`, `--top-p 1.0`), so the candidate set is
exactly the Candidate_Window prune and its probabilities are the full softmax.
The harness reads one binary record (mode, temperature, top-k, top-p, seed,
then 128256 float32 logits), CALLs `SM-SEED` then `SM-SAMPLE`, and writes the
selected id, the Result_Code, and the final candidate count and probability
sum. It never runs the model, so each run is a cheap subprocess over
constructed logits.

Two properties, each one Hypothesis test run through `Run.property`; `main`
runs both and ends with a single `Run.finish`, printing
`SAMPLER-WINDOW TESTS: all passed` on success (exit 0).

Property 4 (R8.1, R8.2, R8.6): the selection stays inside the candidate window.
The returned id is one of the retained candidates and its temperature-scaled
logit is within the Candidate_Window (30.0) of the maximum finite scaled logit;
a token more than the window below the maximum is never returned.

Property 5 (R8.3, R8.4, R8.5): the candidate probabilities form a distribution.
The harness's reported candidate probability sum is in [1 - 1e-5, 1 + 1e-5],
and the reconstructed candidate probabilities are each >= 0 (softmax output is
nonnegative by construction) and sum to 1.

The reference mirrors the COBOL window test exactly: the sampler keeps a raw
logit x when x >= maxraw - 30*T (equivalent to maxs - s <= 30 because T > 0),
so the numpy reference uses the same raw threshold. A `hypothesis.assume` skips
any example with a logit within 1e-6 of that threshold, where the decimal/float
rounding difference between COBOL and numpy could flip a single candidate; such
examples are astronomically rare for random floats.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import assume, given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "sampler-harness"

VOCAB = 128256
WINDOW = 30.0  # Candidate_Window (natural-log units), the SM-WINDOW 78 literal.

# Input header: mode i32, temperature f64, top-k i32, top-p f64, seed i32, then
# 128256 float32 logits (packed separately). Matches tests/cobol/sampler-harness.cob.
IN_HEADER = struct.Struct("<i d i d i")
# Output record: id i32, Result_Code i32, candidate count i32, prob sum f64.
OUT_REC = struct.Struct("<i i i d")

# The draw seed is irrelevant to the window and distribution properties (they
# hold for every PRNG value), so a single fixed seed is used throughout.
DRAW_SEED = 42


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


def window_inputs(seed: int) -> tuple[np.ndarray, float]:
    """A random float32 logit vector and a positive temperature.

    The scale (std ~20) and temperature band keep the window candidate count in
    the tens-to-hundreds, large enough to be a real distribution and small
    enough that each harness run finishes in well under a second.
    """
    rng = np.random.default_rng(seed)
    logits = (rng.standard_normal(VOCAB) * 20.0).astype(np.float32)
    temp = float(rng.uniform(0.7, 1.3))
    return logits, temp


def window_reference(logits: np.ndarray, temp: float):
    """Reconstruct the sampler's candidate set and softmax in float64.

    Returns (maxraw, thresh, mask, cand_ids, probs), mirroring the COBOL raw
    window test x >= maxraw - 30*T and the softmax p = exp(s - maxs) / sum.
    """
    logits64 = logits.astype(np.float64)
    maxraw = float(logits64.max())
    thresh = maxraw - WINDOW * temp
    mask = logits64 >= thresh
    cand_ids = np.nonzero(mask)[0]
    scaled = logits64[mask] / temp
    maxs = maxraw / temp
    probs = np.exp(scaled - maxs)
    probs = probs / probs.sum()
    return logits64, maxraw, thresh, mask, cand_ids, probs


# --- Property 4 ---------------------------------------------------------------


def property_4_selection_in_window(run: Run, tmpdir: Path) -> bool:
    """The returned id is a retained candidate within the Candidate_Window."""
    title = "Property 4: the selection stays inside the candidate window"

    # Feature: m6-generation-cli, Property 4: The selection stays inside the candidate window
    # **Validates: Requirements 8.1, 8.2, 8.6**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        logits, temp = window_inputs(seed)
        logits64, maxraw, thresh, mask, cand_ids, _ = window_reference(logits, temp)
        # Skip the rare example whose candidacy sits on the rounding boundary.
        assume(not np.any(np.abs(logits64 - thresh) < 1e-6))

        sid, rc, count, _ = run_sample(1, temp, 0, 1.0, DRAW_SEED, logits, tmpdir)
        assert rc == 0, f"seed={seed}, temp={temp}: Result_Code {rc}, expected 0"
        # The returned id is one of the retained candidates (R8.6).
        assert mask[sid], f"seed={seed}, temp={temp}: returned id {sid} is not a window candidate"
        # Its scaled logit is within the window of the maximum (R8.2): a token
        # more than 30.0 (scaled) below the max is never returned.
        margin = (maxraw - float(logits64[sid])) / temp
        assert margin <= WINDOW + 1e-4, (
            f"seed={seed}, temp={temp}: returned id {sid} is {margin} below the max, "
            f"past the {WINDOW} window"
        )
        # The id is drawn from the window prune, so the count is positive.
        assert count >= 1, f"seed={seed}, temp={temp}: candidate count {count} < 1"

    return run.property(prop, title)


# --- Property 5 ---------------------------------------------------------------


def property_5_probability_distribution(run: Run, tmpdir: Path) -> bool:
    """The candidate probabilities are nonnegative and sum to 1 (within 1e-5)."""
    title = "Property 5: the candidate probabilities form a distribution"

    # Feature: m6-generation-cli, Property 5: The candidate probabilities form a distribution
    # **Validates: Requirements 8.3, 8.4, 8.5**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        logits, temp = window_inputs(seed)
        logits64, _maxraw, thresh, _mask, cand_ids, probs = window_reference(logits, temp)
        assume(not np.any(np.abs(logits64 - thresh) < 1e-6))

        sid, rc, count, csum = run_sample(1, temp, 0, 1.0, DRAW_SEED, logits, tmpdir)
        assert rc == 0, f"seed={seed}, temp={temp}: Result_Code {rc}, expected 0"
        # The harness's candidate count is the window prune (no truncation).
        assert count == cand_ids.size, (
            f"seed={seed}, temp={temp}: harness count {count} != numpy window count {cand_ids.size}"
        )
        # The reported probability sum is 1 within the 1e-5 tolerance (R8.3).
        assert 1.0 - 1e-5 <= csum <= 1.0 + 1e-5, (
            f"seed={seed}, temp={temp}: candidate probability sum {csum} outside [1-1e-5, 1+1e-5]"
        )
        # Each candidate probability is >= 0 (softmax output is nonnegative) and
        # the reconstructed distribution sums to 1, matching what the sampler built.
        assert np.all(probs >= 0.0), f"seed={seed}, temp={temp}: a probability is negative"
        assert abs(float(probs.sum()) - 1.0) <= 1e-9, (
            f"seed={seed}, temp={temp}: reference probabilities sum to {probs.sum()}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="sampler-window-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_4_selection_in_window(run, tmpdir)
        property_5_probability_distribution(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
