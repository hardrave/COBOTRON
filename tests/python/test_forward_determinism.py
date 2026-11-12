"""Forward-pass determinism and rejection property tests (M5 task 7.2).

These drive `build/forward-harness`. Two properties of the Forward_Pass
(`cobol/forward.cob`, `FW-TOKEN`):

- Property 12 (determinism, R8.7): FW-TOKEN called twice with the same token
  id, position, KV-cache contents and OpenBLAS thread setting produces
  bit-identical logits. The `forward-reject` harness mode, while it still holds
  the one load + RoPE build it needs for the rejection checks, KV-RESETs, runs
  FW-TOKEN for a valid id at position 0, saves the 128,256 logits, KV-RESETs
  again (so the second call sees the same empty KV contents), runs the same
  FW-TOKEN again, and reports how many logits differ. The two runs share the
  process (so the same pinned OPENBLAS_NUM_THREADS), directly realising R8.7's
  "called twice ... produce bit-identical logits"; the test asserts zero
  differences (exact, no tolerance -- determinism is bit-exact,
  docs/testing.md). Folding the two runs into that one process reuses the
  single ~10 s RoPE-table build rather than rebuilding it in two more
  subprocesses, which keeps the per-task gate well under its one-minute budget.

- Property 13 (rejection, R8.6 / R8.8 / R8.9): FW-TOKEN rejects invalid inputs
  and missing preconditions -- each with Result_Code -1, no logits written, and
  the KV cache left unchanged. Two harness modes task 7.2 added observe this:
    * `forward-noload` (R8.6): no WL-LOAD and no RP-INIT, so FW-TOKEN must
      reject at its first precondition for any in-range (token, position). The
      mode is cheap (it builds no RoPE table), so a full hypothesis loop drives
      it with random valid ids and positions, each a fresh subprocess.
    * `forward-reject` (R8.8, R8.9): WL-LOADs and RP-INITs once so the load and
      RoPE preconditions PASS and the sole rejection reason is the out-of-range
      argument -- exercising the position check (R8.8) and the token check
      (R8.9) themselves, not the missing-load short circuit. The one RoPE build
      is paid once and a whole batch of out-of-range positions and token ids
      loops in that single process (which also runs the determinism pair
      above), so these properties cost one subprocess.

  Each rejection scenario is observed through three harness-reported signals:
  the FW-TOKEN Result_Code (expected -1), a "logits untouched" flag (the mode
  prefills every logit with a distinctive sentinel and checks none changed),
  and a "KV cache unchanged" flag (a known row pre-stored at slot (0,0) still
  reads back identical and position 1 is still unstored, so the sequence length
  is unchanged).

Both properties are self-contained -- determinism compares COBOL output against
itself across two runs, and the rejection contract is observable without the
Oracle -- so neither needs an Oracle comparison and no tolerance is introduced.
The Oracle stays authoritative for the forward-pass *values*, checked by the
`test_forward_pos0` gate and the M5_Gate checkpoint.

On success the last line is `FORWARD-DETERMINISM TESTS: all passed` (exit 0).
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
HARNESS = REPO_ROOT / "build" / "forward-harness"

HIDDEN = 2048  # each harness input/output vector is a COMP-1 OCCURS 2048 group
VOCAB = 128256  # Vocab_Size: the number of logits FW-TOKEN produces
MAX_POS = 2047  # the fixed 2048-token context: valid positions are 0..2047

# `forward-noload` / `forward-reject` input record header (16416-byte record):
# mode (16s), eps (d, unused), an i32 `len` field, and the i32 that redefines
# the fill field, then two trailing 2048-float vectors. `forward-noload` reads
# the token id from `len` (FH-IN-LEN) and the position from the redefining i32
# (FH-IN-POS); `forward-reject` reads the batch size N from `len` and the two
# vectors as the out-of-range positions and token ids.
IN_HEADER = struct.Struct("<16sdii")  # mode, eps, int1, int2  (32 bytes)
IN_PAD = b"\x00" * (HIDDEN * 4 * 2)  # the two unused 2048-float vectors

# fast profile (per-task gate) keeps the rejection batch small; full (checkpoint
# / gate) widens it. COBOTRON_PBT selects the profile (harness.py); the before-
# load hypothesis loop scales with it automatically via PBT.
FAST = os.environ.get("COBOTRON_PBT", "full").strip().lower() == "fast"
BATCH_N = 8 if FAST else 24  # out-of-range positions / token ids in one process

# The thread setting the `forward-reject` subprocess (and so both in-process
# determinism runs) use, so R8.7's "same OpenBLAS thread setting" holds; default
# 1 when the env does not pin it.
THREADS = os.environ.get("OPENBLAS_NUM_THREADS", "1")

# Fixed seed so the out-of-range batch is reproducible (hypothesis derandomizes
# the before-load loop separately).
SEED = 0x46574452  # "FWDR"


def ensure_harness() -> None:
    """Build build/forward-harness if it is missing (make's rule has real deps)."""
    if HARNESS.exists():
        return
    subprocess.run(["make", "build/forward-harness"], cwd=REPO_ROOT, check=True)


def run_noload(token_id: int, position: int, tmpdir: Path) -> tuple[int, int, int]:
    """Drive `forward-noload` once; return (Result_Code, logits_untouched, kv_unchanged).

    No WL-LOAD / RP-INIT happens, so FW-TOKEN must reject at the load
    precondition whatever the (in-range) token and position. The two flags are
    1 when the harness observed no logits written and the pre-stored KV row
    intact (with the sequence length unchanged).
    """
    in_path = tmpdir / "noload-in.bin"
    out_path = tmpdir / "noload-out.bin"
    record = IN_HEADER.pack(b"forward-noload".ljust(16), 0.0, token_id, position) + IN_PAD
    in_path.write_bytes(record)

    env = dict(os.environ, COBOTRON_HARNESS_IN=str(in_path), COBOTRON_HARNESS_OUT=str(out_path))
    proc = subprocess.run(
        [str(HARNESS)], env=env, cwd=REPO_ROOT, capture_output=True, text=True, timeout=60
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    flags = np.frombuffer(raw, dtype="<f4", count=2, offset=4)
    return status, int(round(float(flags[0]))), int(round(float(flags[1])))


def run_reject_batch(positions: list[int], tokens: list[int], tmpdir: Path) -> dict[str, int]:
    """Drive `forward-reject` once over a batch; return the harness result fields.

    `positions` are out-of-range positions (checked with the valid token id
    791); `tokens` are out-of-range token ids (checked with the valid position
    0). The harness WL-LOADs + RP-INITs once, reports for each entry whether
    FW-TOKEN returned -1, left the logits untouched, and left the KV cache
    unchanged (as running counts), and then runs the determinism pair (R8.7)
    in the same process, reporting both Result_Codes and the logit-difference
    count. See forward-harness.cob, DO-FORWARD-REJECT.
    """
    n = len(positions)
    assert len(tokens) == n and 1 <= n <= HIDDEN
    vec1 = np.zeros(HIDDEN, dtype="<f4")
    vec1[:n] = np.asarray(positions, dtype="<f4")
    vec2 = np.zeros(HIDDEN, dtype="<f4")
    vec2[:n] = np.asarray(tokens, dtype="<f4")
    header = IN_HEADER.pack(b"forward-reject".ljust(16), 0.0, n, 0)
    record = header + vec1.tobytes() + vec2.tobytes()

    in_path = tmpdir / "reject-in.bin"
    out_path = tmpdir / "reject-out.bin"
    in_path.write_bytes(record)

    env = dict(
        os.environ,
        COBOTRON_HARNESS_IN=str(in_path),
        COBOTRON_HARNESS_OUT=str(out_path),
        OPENBLAS_NUM_THREADS=THREADS,
    )
    proc = subprocess.run(
        [str(HARNESS)], env=env, cwd=REPO_ROOT, capture_output=True, text=True, timeout=180
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-harness exited {proc.returncode}: {proc.stdout}{proc.stderr}")

    raw = out_path.read_bytes()
    (status,) = struct.unpack_from("<i", raw, 0)
    c = np.frombuffer(raw, dtype="<f4", count=10, offset=4)
    return {
        "status": status,
        "pos_rej": int(round(float(c[0]))),
        "pos_log": int(round(float(c[1]))),
        "pos_kv": int(round(float(c[2]))),
        "tok_rej": int(round(float(c[3]))),
        "tok_log": int(round(float(c[4]))),
        "tok_kv": int(round(float(c[5]))),
        "n": int(round(float(c[6]))),
        "det_rc1": int(round(float(c[7]))),
        "det_rc2": int(round(float(c[8]))),
        "det_diff": int(round(float(c[9]))),
    }


def _out_of_range(rng: np.random.Generator, n: int, hi: int) -> list[int]:
    """n whole numbers outside 0..hi: half below 0, half above hi, all exact in f4."""
    out: list[int] = []
    for k in range(n):
        if k % 2 == 0:
            out.append(int(rng.integers(-1_000_000, 0)))  # < 0  (includes negatives)
        else:
            out.append(int(rng.integers(hi + 1, 1_000_001)))  # > hi
    return out


# --- Property 12: The forward pass is deterministic ---------------------------


def property_12_determinism(run: Run, result: dict[str, int]) -> None:
    """Two in-process runs with the same inputs and thread setting give equal logits."""
    title = "Property 12: The forward pass is deterministic"
    before = run.failures

    # Feature: m5-forward-pass, Property 12: The forward pass is deterministic
    # **Validates: Requirements 8.7**
    run.check(
        result["det_rc1"] == 0,
        f"{title}: determinism run 1 returned Result_Code {result['det_rc1']}, expected 0",
    )
    run.check(
        result["det_rc2"] == 0,
        f"{title}: determinism run 2 returned Result_Code {result['det_rc2']}, expected 0",
    )
    # Determinism is exact: same token, position, KV contents and thread setting
    # must give the identical float32 logits, so the difference count must be 0.
    run.check(
        result["det_diff"] == 0,
        f"{title}: {result['det_diff']} of {VOCAB} logits differ between two runs with the same "
        f"token, position, KV contents and OPENBLAS_NUM_THREADS={THREADS}; expected bit-identical",
    )

    if run.failures == before:
        print(f"ok {title} ({VOCAB} logits bit-identical across two in-process runs)", flush=True)


# --- Property 13: rejects invalid inputs / missing preconditions --------------


def property_13_before_load(run: Run, tmpdir: Path) -> None:
    """R8.6: before a successful load and RoPE init, any call is rejected cleanly."""
    title = "Property 13: Forward pass rejects calls before a successful load/init (R8.6)"

    # Feature: m5-forward-pass,
    # Property 13: The forward pass rejects invalid inputs and missing preconditions
    # **Validates: Requirements 8.6**
    @PBT
    @given(st.integers(0, VOCAB - 1), st.integers(0, MAX_POS))
    def prop(token: int, pos: int) -> None:
        status, untouched, kv_unchanged = run_noload(token, pos, tmpdir)
        where = f"token={token}, pos={pos} (both in range)"
        assert status == -1, (
            f"{where}: before any load/RoPE-init FW-TOKEN returned {status}, expected -1 (R8.6)"
        )
        assert untouched == 1, f"{where}: a rejected FW-TOKEN wrote logits, but R8.6 requires none"
        assert kv_unchanged == 1, (
            f"{where}: a rejected FW-TOKEN changed the KV cache, but R8.6 requires it unchanged"
        )

    run.property(prop, title)


def property_13_out_of_range(
    run: Run, result: dict[str, int], positions: list[int], tokens: list[int]
) -> None:
    """R8.8 / R8.9: out-of-range positions and token ids are rejected cleanly."""
    title = "Property 13: Forward pass rejects out-of-range positions and token ids (R8.8, R8.9)"
    before = run.failures

    # Feature: m5-forward-pass,
    # Property 13: The forward pass rejects invalid inputs and missing preconditions
    # **Validates: Requirements 8.8, 8.9**
    c = result
    run.check(
        c["status"] == 0,
        f"{title}: harness setup (WL-LOAD/RP-INIT) status {c['status']}, expected 0",
    )
    run.check(c["n"] == BATCH_N, f"{title}: harness saw batch size {c['n']}, expected {BATCH_N}")

    # R8.8: every out-of-range position returns -1, writes no logits, leaves KV.
    run.check(
        c["pos_rej"] == BATCH_N,
        f"{title}: only {c['pos_rej']}/{BATCH_N} out-of-range positions returned -1 (R8.8); "
        f"positions={positions}",
    )
    run.check(
        c["pos_log"] == BATCH_N,
        f"{title}: only {c['pos_log']}/{BATCH_N} out-of-range positions left the logits "
        f"untouched (R8.8 requires no logits on a rejected call)",
    )
    run.check(
        c["pos_kv"] == BATCH_N,
        f"{title}: only {c['pos_kv']}/{BATCH_N} out-of-range positions left the KV cache "
        f"unchanged (R8.8)",
    )

    # R8.9: every out-of-range token id returns -1, writes no logits, leaves KV.
    run.check(
        c["tok_rej"] == BATCH_N,
        f"{title}: only {c['tok_rej']}/{BATCH_N} out-of-range token ids returned -1 (R8.9); "
        f"tokens={tokens}",
    )
    run.check(
        c["tok_log"] == BATCH_N,
        f"{title}: only {c['tok_log']}/{BATCH_N} out-of-range token ids left the logits "
        f"untouched (R8.9 requires no logits on a rejected call)",
    )
    run.check(
        c["tok_kv"] == BATCH_N,
        f"{title}: only {c['tok_kv']}/{BATCH_N} out-of-range token ids left the KV cache "
        f"unchanged (R8.9)",
    )

    if run.failures == before:
        print(
            f"ok {title} ({BATCH_N} positions, {BATCH_N} token ids, each -1 with no logits "
            f"and KV intact)",
            flush=True,
        )


def main() -> None:
    ensure_harness()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="fwd-det-", dir=REPO_ROOT / "build") as tmp:
        tmpdir = Path(tmp)
        rng = np.random.default_rng(SEED)
        positions = _out_of_range(rng, BATCH_N, MAX_POS)  # outside 0..2047
        tokens = _out_of_range(rng, BATCH_N, VOCAB - 1)  # outside 0..128255
        # One `forward-reject` subprocess serves both the out-of-range rejection
        # checks (R8.8/R8.9) and the determinism pair (R8.7), sharing its single
        # load + RoPE build.
        result = run_reject_batch(positions, tokens, tmpdir)
        property_12_determinism(run, result)
        property_13_before_load(run, tmpdir)
        property_13_out_of_range(run, result, positions, tokens)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
