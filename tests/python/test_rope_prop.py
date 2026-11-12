"""RoPE property tests for the M5 forward pass (task 3.3).

These drive `build/forward-harness` in the two modes task 3.2 added:

- `rope`: WL-LOAD the committed Weight_File, CALL `RP-INIT` to build the real
  RoPE_Tables, then `RP-ROTATE` the 64-wide head in FH-IN-VEC1(1..64) at the
  position in FH-IN-LEN, reporting the Result_Code in FH-OUT-STATUS and the
  rotated (or, on a -1 reject, unchanged) head in FH-OUT-VEC(1..64). Used by
  Property 3 (per-pair norm), Property 4 (position-0 identity), and the
  out-of-range half of Property 5 (R3.7).
- `rope-noinit`: no load and no init, so the EXTERNAL RP-READY is still binary
  zeros and `RP-ROTATE` must reject with -1 and leave the head unchanged. Used
  by the uninitialized-tables half of Property 5 (R3.8).

**Property 3: RoPE preserves each coordinate pair's norm**
**Validates: Requirements 3.1, 3.2, 3.3**
**Property 4: RoPE at position 0 is the identity**
**Validates: Requirements 3.4**
**Property 5: RoPE rejects out-of-range positions and uninitialized tables**
**Validates: Requirements 3.7, 3.8**

The rotate-half pairing is element i with element i+32 (pairs (i, i+32) for
i = 0..31), NOT adjacent elements, so the norm-preservation check pairs the
coordinates that way (R3.1).

Cost note (why the `rope`-mode budget is small). Each `rope`-mode subprocess
rebuilds the full 2048 x 32 RoPE_Tables in `RP-INIT` -- 131,072 `FUNCTION COS`
/ `FUNCTION SIN` evaluations, ~10.6 s measured -- because the subprocess model
gives each run a fresh EXTERNAL table storage (WL-LOAD itself is cheap: its
Header_Checksum covers only the 19,200-byte header/directory, never the 4.9 GB
payload). A 50-example hypothesis loop over `rope` mode would therefore take
~9 minutes, far past the per-task gate's one-minute budget, so the table-backed
checks (Properties 3, 4 and the out-of-range half of 5) use the smallest fixed
number of `rope` calls that proves the point: one call rotates 32 pairs by 32
distinct angles, so a single random head at a single position already exercises
32 independent rotations across the whole frequency spectrum. The number of
`rope` calls scales modestly with the COBOTRON_PBT profile (fast for the
per-task gate, full for the checkpoint/milestone gate). The uninitialized-table
half of Property 5 drives the cheap `rope-noinit` mode (0.004 s/call) through a
full hypothesis loop, so that property keeps genuine random-input coverage.

Tolerance for Property 3 (norm preservation), derived from the float32
structure, not widened to pass. A planar rotation preserves each pair's norm
exactly: (a*c - b*s)^2 + (b*c + a*s)^2 = (a^2 + b^2)(c^2 + s^2) and c^2 + s^2 =
1. Two float32 effects bound the residual: (1) the stored cos/sin are float32
roundings, so c^2 + s^2 departs from 1 by a few float32 ULP (~1e-7 relative);
(2) RP-ROTATE forms a', b' with float32 products and sums, about one extra
float32 rounding (~6e-8 relative) each. The per-pair norm relative error is
thus a few x 1e-7. We reuse the recorded RoPE-application rtol = 1e-4
(docs/testing.md, the `q_rope`/`k_rope` row), a ~1000x margin over that
structural bound and still tight enough to catch a real defect -- the wrong
pairing (i, i+1) instead of (i, i+32) perturbs each pair's norm by O(1), not
1e-4. atol = 1e-5 is a small floor for near-zero pairs, where the additive
float32 rounding (~|a|+|b| times 6e-8) is far below it. The invariant is
self-contained (a rotation preserves norm for any valid cos/sin table), so it
compares the COBOL output against itself, not the Oracle; the Oracle remains
authoritative for the `q_rope`/`k_rope` values, checked by the `test-rope` gate.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, PBT_MAX_EXAMPLES, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "forward-harness"

HEAD = 64  # one head: elements 1..64, pairs (i, i+32) for i = 0..31
PAIRS = 32
HIDDEN = 2048  # FH-IN-VEC1 / FH-OUT-VEC length (only the first 64 are the head)
MAX_POS = 2047  # the fixed 2048-token context: valid positions are 0..2047

# Property 3 norm-preservation tolerance, derived in the module docstring from
# the float32 rotation structure; never widened. rtol is the recorded RoPE
# application rtol from docs/testing.md, atol a small near-zero floor.
NORM_RTOL = 1e-4
NORM_ATOL = 1e-5

# Fixed seed so a run is reproducible (the hypothesis profiles derandomize too).
SEED = 0x524F5045  # "ROPE"

# The `rope`-mode call budget scales with the COBOTRON_PBT profile. PBT_MAX_EXAMPLES
# is 50 only on the fast profile (harness.py), so it marks the profile here. Each
# `rope` call is ~10.6 s, so the fast budget (1 + 1 + 2 = 4 calls, ~44 s) stays
# under the one-minute per-task gate; the full budget runs at the checkpoint/gate.
FAST = PBT_MAX_EXAMPLES == 50
P3_POSITIONS = 1 if FAST else 3  # norm-preservation positions (32 pair checks each)
P4_HEADS = 1 if FAST else 2  # position-0 identity heads (bit-exact over all 64)

# `rope`/`rope-noinit` input record (16416 bytes), matching forward-harness.cob:
#   mode 16s, eps d, len i (= position, FH-IN-LEN), fill f, in f32[2048], weight f32[2048]
# Output record (8196 bytes): status i32 (RP-ROTATE Result_Code), out f32[2048].
IN_HEADER = struct.Struct("<16sdif")  # 32 bytes


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def run_rope(mode: bytes, pos: int, head: np.ndarray, tmpdir: Path) -> tuple[int, np.ndarray]:
    """Drive one harness `rope`/`rope-noinit` case; return (Result_Code, rotated 64 head).

    `head` is 64 float32 packed into the first 64 elements of FH-IN-VEC1 (the
    rest of the 2048-float record and the second vector are zero and unused by
    these modes); `pos` is the i32 FH-IN-LEN the operator uses as the position.
    The subprocess always exits 0 for these modes (the harness only exits
    non-zero if WL-LOAD / RP-INIT fail); the -1/0 reject/accept is carried in
    the returned status field. cwd is the repo root so the harness's relative
    WL-LOAD path (models/cobotron/weights.bin) resolves.
    """
    vec1 = np.zeros(HIDDEN, dtype="<f4")
    vec1[:HEAD] = np.asarray(head, dtype="<f4")
    vec2 = np.zeros(HIDDEN, dtype="<f4")
    record = IN_HEADER.pack(mode.ljust(16), 0.0, int(pos), 0.0) + vec1.tobytes() + vec2.tobytes()

    in_path = tmpdir / "in.bin"
    out_path = tmpdir / "out.bin"
    in_path.write_bytes(record)
    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run(
        [str(HARNESS)], env=env, cwd=REPO_ROOT, capture_output=True, text=True, timeout=60
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    out = np.frombuffer(raw, dtype="<f4", count=HEAD, offset=4).copy()
    return status, out


def random_head(rng: np.random.Generator) -> np.ndarray:
    """A random 64-wide head with O(1)-magnitude float32 coordinates."""
    return rng.uniform(-4.0, 4.0, size=HEAD).astype(np.float32)


# --- Property 3: RoPE preserves each coordinate pair's norm -------------------


def property_3_pair_norm(run: Run, rng: np.random.Generator, tmpdir: Path) -> None:
    """Each rotate-half pair (i, i+32) keeps its Euclidean norm after rotation."""
    title = "Property 3: RoPE preserves each coordinate pair's norm"
    before = run.failures

    # Feature: m5-forward-pass, Property 3: RoPE preserves each coordinate pair's norm
    # **Validates: Requirements 3.1, 3.2, 3.3**
    for _ in range(P3_POSITIONS):
        pos = int(rng.integers(1, MAX_POS + 1))  # non-zero -> a genuine rotation
        head = random_head(rng)
        status, out = run_rope(b"rope", pos, head, tmpdir)
        if not run.check(status == 0, f"{title}: pos={pos}: Result_Code {status}, expected 0"):
            continue
        # A non-zero position must actually rotate (guards a no-op/stub RP-ROTATE);
        # the low pair indices have inv_freq ~ 1, so the head changes.
        run.check(
            not np.array_equal(out, head),
            f"{title}: pos={pos}: rotation left the head unchanged at a non-zero position",
        )
        head64 = head.astype(np.float64)
        out64 = out.astype(np.float64)
        for i in range(PAIRS):
            in_norm = float(np.hypot(head64[i], head64[i + PAIRS]))
            out_norm = float(np.hypot(out64[i], out64[i + PAIRS]))
            run.check(
                np.isclose(out_norm, in_norm, rtol=NORM_RTOL, atol=NORM_ATOL),
                f"{title}: pos={pos} pair {i} (elements {i}, {i + PAIRS}): "
                f"norm {out_norm:.8e} != input norm {in_norm:.8e} "
                f"(absdiff {abs(out_norm - in_norm):.3e}, rtol={NORM_RTOL}, atol={NORM_ATOL})",
            )

    if run.failures == before:
        print(f"ok {title} ({P3_POSITIONS} position(s), {PAIRS} pairs each)", flush=True)


# --- Property 4: RoPE at position 0 is the identity ---------------------------


def property_4_identity(run: Run, rng: np.random.Generator, tmpdir: Path) -> None:
    """At position 0 (cos 0 = 1, sin 0 = 0) RoPE returns the head bit-for-bit."""
    title = "Property 4: RoPE at position 0 is the identity"
    before = run.failures

    # Feature: m5-forward-pass, Property 4: RoPE at position 0 is the identity
    # **Validates: Requirements 3.4**
    for _ in range(P4_HEADS):
        head = random_head(rng)
        status, out = run_rope(b"rope", 0, head, tmpdir)
        if not run.check(status == 0, f"{title}: Result_Code {status}, expected 0"):
            continue
        if not np.array_equal(out, head):
            bad = int(np.argmax(out != head))
            run.check(
                False,
                f"{title}: position-0 rotation changed element {bad}: "
                f"got {float(out[bad])!r}, expected {float(head[bad])!r} (must be the identity)",
            )

    if run.failures == before:
        print(f"ok {title} ({P4_HEADS} head(s), bit-exact over all {HEAD} elements)", flush=True)


# --- Property 5: RoPE rejects out-of-range positions and uninitialized tables -


def property_5_out_of_range(run: Run, rng: np.random.Generator, tmpdir: Path) -> None:
    """R3.7: a position outside 0..2047 is rejected (-1) with the head unchanged."""
    title = "Property 5: RoPE rejects out-of-range positions (tables ready)"
    before = run.failures

    # One below the range and one above it, so both out-of-range directions of
    # R3.7 are covered; the tables ARE ready (rope mode ran RP-INIT), so the
    # rejection is specifically about the position, not readiness.
    # Feature: m5-forward-pass, Property 5 (out-of-range) -- **Validates: Requirements 3.7**
    positions = [int(rng.integers(-5000, 0)), int(rng.integers(MAX_POS + 1, 2_000_000))]
    for pos in positions:
        head = random_head(rng)
        status, out = run_rope(b"rope", pos, head, tmpdir)
        run.check(
            status == -1,
            f"{title}: position {pos} (out of 0..{MAX_POS}) gave Result_Code {status}, expected -1",
        )
        run.check(
            np.array_equal(out, head),
            f"{title}: position {pos} (out of 0..{MAX_POS}) changed the head; "
            f"a rejected rotation must leave it unchanged",
        )

    if run.failures == before:
        print(f"ok {title} (positions {positions})", flush=True)


def property_5_uninitialized(run: Run, tmpdir: Path) -> None:
    """R3.8: with the tables never built, RP-ROTATE rejects (-1) and leaves the head."""
    title = "Property 5: RoPE rejects uninitialized tables"

    # The cheap `rope-noinit` mode skips WL-LOAD/RP-INIT, so RP-READY is still
    # binary zeros and RP-ROTATE must reject before touching the head, whatever
    # the position. ~0.004 s per call, so this runs a full hypothesis loop.
    # Feature: m5-forward-pass, Property 5 (uninitialized) -- **Validates: Requirements 3.8**
    @PBT
    @given(
        st.integers(-5000, 5000),
        st.integers(0, 2**32 - 1),
    )
    def prop(pos: int, seed: int) -> None:
        rng = np.random.default_rng(seed)
        head = random_head(rng)
        status, out = run_rope(b"rope-noinit", pos, head, tmpdir)
        assert status == -1, (
            f"uninitialized tables, pos={pos}: Result_Code {status}, expected -1 "
            f"(missing RoPE tables must be rejected)"
        )
        if not np.array_equal(out, head):
            bad = int(np.argmax(out != head))
            raise AssertionError(
                f"uninitialized tables, pos={pos}: rejected rotation changed element {bad}: "
                f"got {float(out[bad])!r}, expected {float(head[bad])!r}"
            )

    run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    rng = np.random.default_rng(SEED)
    with tempfile.TemporaryDirectory(prefix="rope-prop-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        property_3_pair_norm(run, rng, tmpdir)
        property_4_identity(run, rng, tmpdir)
        property_5_out_of_range(run, rng, tmpdir)
        property_5_uninitialized(run, tmpdir)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
