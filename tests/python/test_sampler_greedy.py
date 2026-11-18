"""Greedy sampling property tests for the M6 sampler (task 1.1).

These drive `build/sampler-harness`, which reads one binary record (mode,
temperature, top-k, top-p, seed, then 128256 float32 logits), CALLs the
Sampler, and writes the selected id, the Result_Code, and the candidate count
and probability sum (0 for greedy). The harness never runs the model, so each
run is a cheap subprocess over constructed logits.

Two properties, each one Hypothesis test run through `Run.property`; `main`
runs both and ends with a single `Run.finish`, printing
`SAMPLER-GREEDY TESTS: all passed` on success (exit 0).

Property 1 (R7.1, R7.2): greedy selection returns the token id whose logit is
the largest, and the smallest such id when several share the maximum. The
reference is numpy's lowest-index `argmax`; the COBOL argmax uses a strict `>`
update, so both pick the lowest index of the maximum. Generated vectors include
duplicated maxima so the tie-break is exercised.

Property 2 (R7.3): greedy is independent of the seed. The same vector sampled
under several seeds returns one constant id, equal to the numpy argmax, because
greedy never draws from the PRNG.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "sampler-harness"

VOCAB = 128256

# Input header: mode i32, temperature f64, top-k i32, top-p f64, seed i32,
# then 128256 float32 logits (packed separately). struct "<" ignores the
# spaces; the header is 28 bytes, matching tests/cobol/sampler-harness.cob.
IN_HEADER = struct.Struct("<i d i d i")
# Output record: id i32, Result_Code i32, candidate count i32, prob sum f64.
OUT_REC = struct.Struct("<i i i d")

# A spread of seeds, including the extremes of the validated 0..2^31-1 range,
# to show greedy ignores the seed (Property 2).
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
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(f"sampler-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    sid, rc, count, csum = OUT_REC.unpack(out_path.read_bytes())
    return sid, rc, count, csum


def greedy_logits(seed: int) -> tuple[np.ndarray, int]:
    """A random float32 logit vector with a duplicated maximum; return it and
    the numpy lowest-index argmax.

    A handful of positions are forced to a common value strictly above every
    other logit, so the maximum is shared and the smallest-id tie-break is
    exercised; numpy argmax returns the lowest of those indices.
    """
    rng = np.random.default_rng(seed)
    logits = (rng.standard_normal(VOCAB) * 10.0).astype(np.float32)
    k = int(rng.integers(1, 6))
    idx = rng.choice(VOCAB, size=k, replace=False)
    peak = np.float32(float(logits.max()) + float(rng.uniform(1.0, 5.0)))
    logits[idx] = peak
    expected = int(np.argmax(logits))
    return logits, expected


# --- Property 1 ---------------------------------------------------------------


def property_1_smallest_id_argmax(run: Run, tmpdir: Path) -> bool:
    """Greedy returns the smallest-id maximum (== numpy lowest-index argmax)."""
    title = "Property 1: greedy selects the smallest-id maximum"

    # Feature: m6-generation-cli, Property 1: Greedy selects the smallest-id maximum
    # **Validates: Requirements 7.1, 7.2**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        logits, expected = greedy_logits(seed)
        sid, rc, count, csum = run_sample(0, 1.0, 0, 1.0, 42, logits, tmpdir)
        assert rc == 0, f"seed={seed}: Result_Code {rc}, expected 0"
        assert sid == expected, (
            f"seed={seed}: greedy returned id {sid}, expected numpy argmax {expected} "
            f"(logit {logits[expected]!r})"
        )
        # Greedy builds no candidate set, so the harness reports 0 / 0.
        assert count == 0 and csum == 0.0, (
            f"seed={seed}: greedy candidate count/sum should be 0/0, got {count}/{csum}"
        )

    return run.property(prop, title)


# --- Property 2 ---------------------------------------------------------------


def property_2_seed_independent(run: Run, tmpdir: Path) -> bool:
    """Greedy returns one constant id across many seeds (seed-independent)."""
    title = "Property 2: greedy is independent of the seed"

    # Feature: m6-generation-cli, Property 2: Greedy is independent of the seed
    # **Validates: Requirements 7.3**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(seed: int) -> None:
        logits, expected = greedy_logits(seed)
        ids = set()
        for s in SEEDS:
            sid, rc, _, _ = run_sample(0, 1.0, 0, 1.0, s, logits, tmpdir)
            assert rc == 0, f"seed={seed}, prng seed={s}: Result_Code {rc}, expected 0"
            ids.add(sid)
        assert len(ids) == 1, (
            f"seed={seed}: greedy returned different ids across seeds {SEEDS}: {sorted(ids)}"
        )
        got = ids.pop()
        assert got == expected, (
            f"seed={seed}: greedy returned id {got}, expected numpy argmax {expected}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="sampler-greedy-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_1_smallest_id_argmax(run, tmpdir)
        property_2_seed_independent(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
