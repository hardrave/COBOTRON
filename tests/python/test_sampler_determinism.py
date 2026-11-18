"""Seeded-determinism property tests for the M6 sampler (task 1.3).

These drive `build/sampler-harness` in temperature mode (`SM-MODE = 1`), the
same thin probe the greedy and window drivers use: it reads one binary record
(mode, temperature, top-k, top-p, seed, then 128256 float32 logits), CALLs
`SM-SEED` then `SM-SAMPLE` once, and writes the selected id, the Result_Code,
and the final candidate count and probability sum. It never runs the model, so
each run is a cheap subprocess over constructed logits.

The whole file validates Property 3 (Feature: m6-generation-cli): seeded
sampling is deterministic. Three facets, each a Hypothesis test run through
`Run.property`; `main` runs all three and ends with a single `Run.finish`,
printing `SAMPLER-DETERMINISM TESTS: all passed` on success (exit 0).

Facet 3a (R9.2): two temperature draws from the same seed, logits, and
parameters return the same id. The harness re-seeds on every invocation
(`SM-SEED` runs each process), so two separate processes both start the PRNG at
the same seed and the draw -> id must agree byte for byte.

Facet 3b (R9.3): several distinct seeds each produce their own deterministic
id. Over a controlled equal-probability candidate distribution, the reference
LCG predicts a selected id per seed; the harness reproduces each, and (where the
reference itself predicts more than one distinct id across the seed set) the
seeds demonstrably steer the draw to different tokens.

Facet 3c (R9.1, R9.4): the PRNG is pinned exactly. The MMIX 64-bit LCG and its
top-53-bit `[0, 1)` mapping are reimplemented here; over a constructed
candidate distribution whose ascending-id cumulative boundaries are known, the
harness's selected id must equal the token the reference `u` picks. Because the
harness re-seeds per process and draws exactly once, only the first draw from a
seed is directly observable; the reference models the draw as a deterministic
single-step advance of the state, so the sequence u1, u2, ... from one seeding
is a pure function of the seed and the draw index N (R9.4), and pinning the
first draw for arbitrary seeds pins that fixed step.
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

# Input header: mode i32, temperature f64, top-k i32, top-p f64, seed i32, then
# 128256 float32 logits (packed separately). Matches tests/cobol/sampler-harness.cob.
IN_HEADER = struct.Struct("<i d i d i")
# Output record: id i32, Result_Code i32, candidate count i32, prob sum f64.
OUT_REC = struct.Struct("<i i i d")

# The sampler's --seed is a BINARY-LONG the CLI validates to 0..2^31-1.
SEED_MAX = 2**31 - 1

# --- The PRNG reference: Knuth's MMIX 64-bit LCG (docs/sampler.md) ------------
# S <- (A*S + C) mod 2^64, then u = (S >> 11) / 2^53. SM-SEED sets S = seed.
MASK64 = (1 << 64) - 1
LCG_A = 6364136223846793005
LCG_C = 1442695040888963407
TWO53 = float(1 << 53)  # 9007199254740992.0, exactly representable as a double.


def lcg_next(state: int) -> int:
    """One state advance, the fixed per-draw step of R9.4 (mod 2^64)."""
    return (LCG_A * state + LCG_C) & MASK64


def uniform_from_state(state: int) -> float:
    """The top 53 bits of the state scaled to [0, 1): (S >> 11) / 2^53."""
    return (state >> 11) / TWO53


def lcg_uniforms(seed: int, n: int) -> list[float]:
    """The first n uniforms from `seed`: seed once, then advance n times.

    This models exactly what the Sampler does per draw. The harness draws only
    once per process (it re-seeds every invocation), so u[0] is the single
    observable draw; the full list documents that the Nth draw is a pure
    function of the seed and N (R9.4).
    """
    s = seed & MASK64
    out: list[float] = []
    for _ in range(n):
        s = lcg_next(s)
        out.append(uniform_from_state(s))
    return out


# --- The controlled candidate distribution -----------------------------------
# Candidates share one finite logit (equal probability 1/K); every other id is a
# finite value far below the window floor, so exactly K candidates survive.
# At T = 1 the raw window floor is maxraw - 30 = -30, so -1000.0 is excluded
# without relying on any infinity handling.
CAND_LOGIT = 0.0
NONCAND_LOGIT = -1000.0


def uniform_candidate_logits(cand_ids: np.ndarray) -> np.ndarray:
    """A float32 logit vector with `cand_ids` as equal-probability candidates."""
    logits = np.full(VOCAB, NONCAND_LOGIT, dtype=np.float32)
    logits[cand_ids] = CAND_LOGIT
    return logits


def predict_uniform_pick(cand_ids_sorted: np.ndarray, u: float) -> tuple[int, list[float]]:
    """Mirror SM-TEMP-DRAW over K equal probabilities in ascending-id order.

    Each probability is 1/K; the running cumulative is summed left to right in
    float64 (COBOL's COMP-2), and the first candidate whose cumulative is
    strictly greater than `u` is selected, with the last candidate as the
    rounding guard. Returns the picked id and the cumulative boundaries so the
    caller can skip an example whose `u` sits on a boundary.
    """
    k = int(cand_ids_sorted.size)
    p = 1.0 / k
    cum = 0.0
    boundaries: list[float] = []
    picked: int | None = None
    for j in range(k):
        cum += p
        boundaries.append(cum)
        if picked is None and cum > u:
            picked = int(cand_ids_sorted[j])
    if picked is None:
        picked = int(cand_ids_sorted[-1])
    return picked, boundaries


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


def random_temp_case(lseed: int) -> tuple[np.ndarray, float, int, float]:
    """Random finite logits and valid temperature-mode parameters.

    The scale keeps a real spread of candidates; the parameter choices cover no
    truncation, a top-k cut, and a top-p cut, so determinism is checked across
    the whole temperature pipeline, not just the softmax path.
    """
    rng = np.random.default_rng(lseed)
    logits = (rng.standard_normal(VOCAB) * 15.0).astype(np.float32)
    temp = float(rng.uniform(0.5, 1.5))
    top_k = int(rng.choice([0, 1, 5, 40]))
    top_p = float(rng.choice([1.0, 0.95, 0.8, 0.5]))
    return logits, temp, top_k, top_p


def uniform_case(lseed: int) -> np.ndarray:
    """A controlled K-way equal-probability candidate id set (sorted ascending)."""
    rng = np.random.default_rng(lseed)
    k = int(rng.integers(2, 9))  # 2..8 candidates
    cand_ids = np.sort(rng.choice(VOCAB, size=k, replace=False))
    return cand_ids


# --- Facet 3a: same seed, same id (R9.2) --------------------------------------


def property_3_same_seed_repeats(run: Run, tmpdir: Path) -> bool:
    """Two draws from the same seed, logits and parameters return the same id."""
    title = "Property 3a: seeded sampling repeats for the same seed (R9.2)"

    # Feature: m6-generation-cli, Property 3: Seeded sampling is deterministic
    # **Validates: Requirements 9.2**
    @PBT
    @given(st.integers(0, 2**32 - 1), st.integers(0, SEED_MAX))
    def prop(lseed: int, seed: int) -> None:
        logits, temp, top_k, top_p = random_temp_case(lseed)
        first = run_sample(1, temp, top_k, top_p, seed, logits, tmpdir)
        second = run_sample(1, temp, top_k, top_p, seed, logits, tmpdir)
        assert first[1] == 0, f"seed={seed}: Result_Code {first[1]}, expected 0"
        assert first == second, (
            f"seed={seed}, temp={temp}, top_k={top_k}, top_p={top_p}: "
            f"two runs of the same inputs disagree: {first} vs {second}"
        )

    return run.property(prop, title)


# --- Facet 3b: distinct seeds each deterministic (R9.3) -----------------------


def property_3_distinct_seeds(run: Run, tmpdir: Path) -> bool:
    """Distinct seeds each produce their own deterministic, reference-matching id."""
    title = "Property 3b: distinct seeds each produce their own id (R9.3)"

    # A spread of distinct seeds, including the extremes of the 0..2^31-1 range.
    seeds = (0, 1, 7, 42, 123456789, SEED_MAX)

    # Feature: m6-generation-cli, Property 3: Seeded sampling is deterministic
    # **Validates: Requirements 9.3**
    @PBT
    @given(st.integers(0, 2**32 - 1))
    def prop(lseed: int) -> None:
        cand_ids = uniform_case(lseed)
        logits = uniform_candidate_logits(cand_ids)

        expected: list[int] = []
        min_margin = 1.0
        for s in seeds:
            u = lcg_uniforms(s, 1)[0]
            pick, boundaries = predict_uniform_pick(cand_ids, u)
            expected.append(pick)
            min_margin = min(min_margin, min(abs(u - b) for b in boundaries))
        # Skip the astronomically rare example whose u sits on a cumulative
        # boundary for some seed, where decimal/float rounding could flip a pick.
        assume(min_margin > 1e-9)
        # Only assert seed-dependence when the reference itself splits the seeds
        # across tokens; a construction that maps every seed to one id is a valid
        # (if uninteresting) case and is skipped rather than failed.
        assume(len(set(expected)) >= 2)

        got: list[int] = []
        for s in seeds:
            sid, rc, count, _ = run_sample(1, 1.0, 0, 1.0, s, logits, tmpdir)
            assert rc == 0, f"lseed={lseed}, seed={s}: Result_Code {rc}, expected 0"
            assert count == cand_ids.size, (
                f"lseed={lseed}, seed={s}: candidate count {count} != K {cand_ids.size}"
            )
            got.append(sid)
        assert got == expected, (
            f"lseed={lseed}, K={cand_ids.size}: seeds {seeds} picked {got}, "
            f"reference LCG predicts {expected}"
        )
        # The seeds steer the draw to more than one token (seed-dependence).
        assert len(set(got)) >= 2, (
            f"lseed={lseed}: distinct seeds {seeds} all returned the same id {got[0]}"
        )

    return run.property(prop, title)


# --- Facet 3c: the PRNG is pinned exactly (R9.1, R9.4) ------------------------


def property_3_prng_exact(run: Run, tmpdir: Path) -> bool:
    """The harness's selected id equals the id the reference LCG's u picks."""
    title = "Property 3c: the selection matches the exact reference PRNG (R9.1, R9.4)"

    # Feature: m6-generation-cli, Property 3: Seeded sampling is deterministic
    # **Validates: Requirements 9.1, 9.4**
    @PBT
    @given(st.integers(0, 2**32 - 1), st.integers(0, SEED_MAX))
    def prop(lseed: int, seed: int) -> None:
        cand_ids = uniform_case(lseed)
        logits = uniform_candidate_logits(cand_ids)

        # The reference sequence of draws from one seeding; the harness observes
        # only u[0] (it re-seeds per process), so that is what we pin here. The
        # sequence is a pure function of the seed and the draw index (R9.4): a
        # recomputation from the same seed reproduces it exactly.
        seq = lcg_uniforms(seed, 5)
        assert seq == lcg_uniforms(seed, 5), "the reference draw sequence is not reproducible"
        u = seq[0]

        pick, boundaries = predict_uniform_pick(cand_ids, u)
        # Skip the rare u that lands on a cumulative boundary (rounding could flip).
        assume(min(abs(u - b) for b in boundaries) > 1e-9)

        sid, rc, count, _ = run_sample(1, 1.0, 0, 1.0, seed, logits, tmpdir)
        assert rc == 0, f"seed={seed}: Result_Code {rc}, expected 0"
        assert count == cand_ids.size, f"seed={seed}: candidate count {count} != K {cand_ids.size}"
        assert sid == pick, (
            f"seed={seed}, K={cand_ids.size}, u={u!r}: harness picked id {sid}, "
            f"reference LCG picks {pick}"
        )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="sampler-determinism-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_3_same_seed_repeats(run, tmpdir)
        property_3_distinct_seeds(run, tmpdir)
        property_3_prng_exact(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
