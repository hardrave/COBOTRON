"""Degenerate-refusal property test for the M6 sampler (task 1.5).

This drives `build/sampler-harness` on Logit_Vectors that carry no information,
checking the sampler's refusal contract (R10.1, R10.3): a Logit_Vector with no
finite value has no selectable token, so the Sampler sets Result_Code -1 and
leaves the id untouched. The harness writes id 0 whenever Result_Code is not 0
(see tests/cobol/sampler-harness.cob), so a refusal is observed as rc == -1 and
id == 0, and the harness still exits 0.

The harness reads one binary record (mode, temperature, top-k, top-p, seed,
then 128256 float32 logits), CALLs the Sampler, and writes the selected id, the
Result_Code, and the candidate count and probability sum. It never runs the
model, so each run is a cheap subprocess over constructed logits.

One property run through `Run.property`, plus two deterministic example checks
for the two canonical degenerate vectors of R10.1; `main` runs them and ends
with a single `Run.finish`, printing `SAMPLER-REFUSE TESTS: all passed` on
success (exit 0).

Property 7 (R10.1, R10.3): a degenerate Logit_Vector is refused. A vector whose
every element is NaN, every element is -inf, or a NaN/-inf mix with no finite
value, is refused (Result_Code -1, no id) in both greedy (mode 0) and
temperature (mode 1) modes.

Faithfulness to the implemented sampler (cobol/sampler.cob, docs/sampler.md):
the temperature path refuses (R10.3) only when NO logit is finite, because a
finite maximum is always its own in-window candidate. The task's "empty-window"
wording (a finite max whose other finite values sit more than 30.0 below it)
does NOT refuse under the implementation -- it selects the max -- so the
degenerate vectors here are built from NaN/-inf only, with no finite value.
Greedy (R10.1) refuses when every logit is NaN or every eligible logit is -inf;
both reduce to the same no-finite-value condition tested here.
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

# Input header: mode i32, temperature f64, top-k i32, top-p f64, seed i32, then
# 128256 float32 logits (packed separately). Matches tests/cobol/sampler-harness.cob.
IN_HEADER = struct.Struct("<i d i d i")
# Output record: id i32, Result_Code i32, candidate count i32, prob sum f64.
OUT_REC = struct.Struct("<i i i d")

# A float32 NaN and -inf, the only two values a degenerate (no-finite) vector
# is built from; numpy packs them into the float32 record exactly.
NAN = np.float32("nan")
NEG_INF = np.float32("-inf")

# Both Sampling_Modes a degenerate vector must be refused in: greedy (0) and
# temperature (1). R10.1 covers greedy; R10.3 the empty temperature window.
MODES = (0, 1)

# A fixed draw seed; irrelevant to refusal (the PRNG is never reached when
# there is no candidate), but the harness still seeds in temperature mode.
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
    proc = subprocess.run([str(HARNESS)], env=env, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(f"sampler-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    sid, rc, count, csum = OUT_REC.unpack(out_path.read_bytes())
    return sid, rc, count, csum


def degenerate_logits(seed: int, flavor: int) -> np.ndarray:
    """A float32 Logit_Vector with no finite value, of one of three flavors.

    flavor 0: every element NaN (greedy R10.1 "all NaN"; temperature R10.3).
    flavor 1: every element -inf (greedy R10.1 "every eligible -inf"; R10.3).
    flavor 2: a NaN/-inf mix, each position chosen by the seeded RNG, with at
              least one of each forced so both infinities and NaNs appear and
              no finite value exists.
    """
    if flavor == 0:
        return np.full(VOCAB, NAN, dtype=np.float32)
    if flavor == 1:
        return np.full(VOCAB, NEG_INF, dtype=np.float32)
    rng = np.random.default_rng(seed)
    pick_neg_inf = rng.integers(0, 2, size=VOCAB).astype(bool)
    logits = np.where(pick_neg_inf, NEG_INF, NAN).astype(np.float32)
    # Force at least one of each so the mix is genuine; both are non-finite.
    logits[0] = NAN
    logits[1] = NEG_INF
    return logits


def assert_refused(logits: np.ndarray, label: str, tmpdir: Path) -> None:
    """Assert both modes refuse the vector: Result_Code -1 and no id (id 0)."""
    # No finite value may be present, or the vector is not degenerate.
    assert not np.any(np.isfinite(logits)), f"{label}: vector has a finite value"
    for mode in MODES:
        mname = "greedy" if mode == 0 else "temperature"
        sid, rc, count, csum = run_sample(mode, 1.0, 0, 1.0, DRAW_SEED, logits, tmpdir)
        assert rc == -1, f"{label} ({mname}): Result_Code {rc}, expected -1 (refusal)"
        assert sid == 0, f"{label} ({mname}): refusal must leave no id, got {sid}"
        # A refusal reports no candidate set (count/sum 0, like greedy).
        assert count == 0 and csum == 0.0, (
            f"{label} ({mname}): refusal candidate count/sum should be 0/0, got {count}/{csum}"
        )


# --- Canonical example checks (R10.1) -----------------------------------------


def example_canonical_refusals(run: Run, tmpdir: Path) -> bool:
    """The two R10.1 canonical degenerate vectors are refused in both modes."""
    try:
        assert_refused(degenerate_logits(0, 0), "all-NaN", tmpdir)
        assert_refused(degenerate_logits(0, 1), "all-(-inf)", tmpdir)
    except AssertionError as exc:
        return run.check(False, f"canonical degenerate refusals: {exc}")
    return run.check(True, "canonical degenerate refusals (all-NaN, all-(-inf))")


# --- Property 7 ---------------------------------------------------------------


def property_7_degenerate_refused(run: Run, tmpdir: Path) -> bool:
    """A degenerate (no-finite) Logit_Vector is refused in both modes."""
    title = "Property 7: a degenerate logit vector is refused"

    # Feature: m6-generation-cli, Property 7: A degenerate logit vector is refused
    # **Validates: Requirements 10.1, 10.3**
    @PBT
    @given(st.integers(0, 2**32 - 1), st.integers(0, 2))
    def prop(seed: int, flavor: int) -> None:
        logits = degenerate_logits(seed, flavor)
        assert_refused(logits, f"flavor={flavor}, seed={seed}", tmpdir)

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="sampler-refuse-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        example_canonical_refusals(run, tmpdir)
        property_7_degenerate_refused(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
