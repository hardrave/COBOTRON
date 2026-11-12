"""M5_Gate: the full 42-position Forward_Pass parity gate (Requirement 11).

The gate proves the COBOL Forward_Pass reproduces the Oracle, stage by stage,
over the 42 acceptance-prompt ids, and that the model's final-position argmax is
the acceptance answer's first token (791). It is the binding M5 check, invoked
by the Makefile as `$(PY) -m tools.m5_gate` from the `test-m5` target.

Steps (design M5_Gate section, R11.1-R11.7):

1. Produce the Oracle `.npy` dumps for the 42 prompt ids (`tools.oracle` dump
   mode -> `build/oracle-dump/<stage>.npy`) and run `build/forward-dump 42
   build/cobol-dump` to produce the COBOL `.bin` dumps (R11.1).
2. For each Stage in the Oracle order (`tools.oracle.STAGE_NAMES`), load the
   Oracle dump and the COBOL dump and compare under that Stage's recorded
   per-Stage tolerance. `embeddings` is a bit-for-bit exact-equality match, not
   `allclose` (R11.3). `attn_scores`/`attn_probs` are compared on the causal
   triangle only: the Oracle holds the full `[32, P, P]` matrix with the masked
   upper triangle set to -inf/0, while the COBOL dump holds only `oracle[h, p,
   0:p+1]` flattened over heads then query positions, so the masked entries
   never enter the comparison (R11.2).
3. Compute the argmax over all 128256 logits at the last prompt position (row
   P-1 = 41), lowest index on ties, and require it to equal `answer_ids[0]` =
   791, using the Oracle's lowest-index rule (R11.4).
4. On any failure, report the earliest failing Stage first (Oracle order) with
   its largest absolute difference, largest relative difference, and the flat
   index of the largest absolute difference; a missing dump or an element-count
   mismatch reports that Stage without an element-wise compare. Never modify a
   dump; exit non-zero (R11.5, R11.6).
5. When every Stage is within tolerance and the argmax is 791, print the pass
   line and exit 0 (R11.7).

The per-Stage tolerances (`STAGE_TOLERANCES`) are transcribed exactly from the
`docs/testing.md` table and are never loosened to make a comparison pass
(R12.3, R12.5). A Stage passes only if every element satisfies
`|cobol - oracle| <= atol + rtol * |oracle|`, i.e. `np.allclose` semantics as
`tools.compare_dump` applies them (R12.6).

The element-wise comparison and the diff report reuse `tools.compare_dump`
(`compare` for the on-disk Stages, its `read_dump`/`read_reference` readers and
`ComparisonError`); the pure logic (tolerance dispatch, causal-triangle
extraction, lowest-index argmax, diff report, earliest-failure selection) lives
in importable side-effect-free functions the unit test drives on small
synthetic arrays. The dump-producing subprocess and weight loading live in
`main`/helpers that the unit test never triggers.
"""

from __future__ import annotations

import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from tools import compare_dump, oracle
from tools import constants as C
from tools.checkpoint import REPO_ROOT

PREFIX = "M5-GATE"

ORACLE_DUMP_DIR = REPO_ROOT / "build" / "oracle-dump"
COBOL_DUMP_DIR = REPO_ROOT / "build" / "cobol-dump"
FORWARD_DUMP = REPO_ROOT / "build" / "forward-dump"

# The Stages that are not an `np.allclose` comparison.
EXACT_STAGES: frozenset[str] = frozenset({"embeddings"})
# The Stages whose Oracle dump is the full `[32, P, P]` score/probability matrix
# and whose COBOL dump is the causal triangle only (R11.2).
TRIANGLE_STAGES: frozenset[str] = frozenset({"attn_scores", "attn_probs"})

# Per-Stage (rtol, atol), transcribed exactly from the docs/testing.md table.
# Every one of the 20 `oracle.STAGE_NAMES` has an entry; these are the recorded
# tolerances and are never widened to make a comparison pass (R12.3, R12.5).
# `embeddings` is (0, 0): it is compared by exact equality, not `allclose`.
STAGE_TOLERANCES: dict[str, tuple[float, float]] = {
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
    # final_norm's atol is 1e-4, not the single-token 1e-5 of attn_norm/ffn_norm:
    # the gate applies it to the hidden state after 16 layers of the 42-position
    # prefill, where batched (M=42) and incremental (M=1) float32 reductions are
    # not associative and diverge independently of COBOL. See the whole-model
    # final_norm note in docs/testing.md for the measured A/B/C evidence.
    "final_norm": (1e-4, 1e-4),
    "logits": (1e-4, 0.002048),
}


# --- pure logic (unit-tested on synthetic arrays) ---------------------------


def stage_tolerance(stage: str) -> tuple[float, float]:
    """The recorded (rtol, atol) for `stage`, or raise KeyError for an unknown one."""
    return STAGE_TOLERANCES[stage]


def stage_allclose(stage: str, actual: np.ndarray, expected: np.ndarray) -> bool:
    """Does `actual` match `expected` under `stage`'s recorded tolerance?

    `embeddings` is an exact bit-for-bit match via `np.array_equal` (R11.3); every
    other Stage is `np.allclose(actual, expected, rtol, atol)`, so a Stage passes
    only when every element satisfies `|actual - expected| <= atol + rtol *
    |expected|` (R12.6), the same semantics `tools.compare_dump` applies.
    """
    rtol, atol = STAGE_TOLERANCES[stage]
    if stage in EXACT_STAGES:
        return bool(np.array_equal(actual, expected))
    return bool(np.allclose(actual, expected, rtol=rtol, atol=atol))


def causal_triangle(oracle_3d: np.ndarray) -> np.ndarray:
    """Flatten the causal triangle of an `[H, P, P]` score/probability matrix.

    For each head `h` in ascending order and each query position `p`, takes
    `oracle_3d[h, p, 0:p+1]` (the `p+1` causal keys `0..p`) and concatenates them
    in that order -- exactly the order the COBOL Stage_Dumper writes the triangle
    (R11.2). The masked upper-triangle entries (`-inf`/`0`) are never included.
    """
    arr = np.asarray(oracle_3d)
    if arr.ndim != 3:
        raise ValueError(f"causal_triangle expects a 3-D [H, P, P] array, got shape {arr.shape}")
    heads, p_rows, p_cols = arr.shape
    if p_rows != p_cols:
        raise ValueError(f"causal_triangle expects square [H, P, P], got {arr.shape}")
    parts = [arr[h, p, : p + 1] for h in range(heads) for p in range(p_rows)]
    if not parts:
        return np.empty(0, dtype=np.float32)
    return np.ascontiguousarray(np.concatenate(parts), dtype=np.float32)


def argmax_lowest(row: np.ndarray) -> int:
    """Index of the maximum of a 1-D row, the lowest index on ties (R11.4).

    Delegates to the Oracle's `_argmax_lowest` so the gate's rule stays identical
    to the one that built the acceptance fixture (-0.0 and 0.0 tie; NaN refused).
    """
    return oracle._argmax_lowest(np.asarray(row))


def diff_report(actual: np.ndarray, expected: np.ndarray, rtol: float, atol: float) -> str:
    """The out-of-tolerance report line, in `tools.compare_dump`'s float64 format.

    Reports the largest absolute difference and its flat index, and the largest
    relative difference (measured against the Oracle value), computed in float64
    so the measurement never loses a bit of the float32 gap (R11.5).
    """
    a = np.asarray(actual, dtype=np.float64).ravel()
    e = np.asarray(expected, dtype=np.float64).ravel()
    diff = np.abs(a - e)
    idx = int(diff.argmax())
    max_abs = float(diff[idx])
    denom = np.abs(e)
    rel = np.zeros_like(diff)
    nonzero = denom != 0.0
    rel[nonzero] = diff[nonzero] / denom[nonzero]
    rel[(~nonzero) & (diff != 0.0)] = np.inf
    max_rel = float(rel.max()) if rel.size else 0.0
    return (
        f"outside tolerance: max_abs_diff={max_abs!r} at index {idx}, "
        f"max_rel_diff={max_rel!r} (rtol={rtol}, atol={atol})"
    )


@dataclass
class StageOutcome:
    """The result of comparing one Stage (or the final argmax)."""

    stage: str
    ok: bool
    kind: str  # "numeric" | "exact" | "missing" | "count" | "argmax"
    detail: str


def earliest_failure(outcomes: list[StageOutcome]) -> StageOutcome | None:
    """The first failing outcome in the given (Oracle) order, or None (R11.5)."""
    for outcome in outcomes:
        if not outcome.ok:
            return outcome
    return None


def format_failure(outcome: StageOutcome) -> str:
    """The gate's one-line failure report naming the stage and its diagnostic."""
    return f"{PREFIX}: stage {outcome.stage!r} failed ({outcome.kind}): {outcome.detail}"


# --- per-Stage comparison (reuses tools.compare_dump) -----------------------


def compare_stage(stage: str, oracle_dir: Path, cobol_dir: Path) -> StageOutcome:
    """Load and compare one Stage's Oracle dump and COBOL dump.

    A missing Oracle or COBOL dump (`kind="missing"`) or an element-count
    mismatch (`kind="count"`) fails the Stage without any element-wise compare
    (R11.6). `embeddings` is exact equality (`kind="exact"`); the causal-triangle
    Stages extract `oracle[h, p, 0:p+1]` before comparing; every other Stage runs
    `tools.compare_dump.compare` under the recorded tolerance. No dump is modified.
    """
    oracle_npy = Path(oracle_dir) / f"{stage}.npy"
    cobol_bin = Path(cobol_dir) / f"{stage}.bin"
    rtol, atol = STAGE_TOLERANCES[stage]

    if not cobol_bin.exists():
        return StageOutcome(stage, False, "missing", f"COBOL dump {cobol_bin} is missing")
    if not oracle_npy.exists():
        return StageOutcome(stage, False, "missing", f"Oracle dump {oracle_npy} is missing")

    if stage in EXACT_STAGES:
        try:
            actual = compare_dump.read_dump(cobol_bin)
            expected = compare_dump.read_reference(oracle_npy)
        except compare_dump.ComparisonError as err:
            return StageOutcome(stage, False, "missing", str(err))
        if actual.size != expected.size:
            return StageOutcome(
                stage,
                False,
                "count",
                f"count mismatch: COBOL has {actual.size} values, Oracle has {expected.size}",
            )
        if stage_allclose(stage, actual, expected):
            return StageOutcome(stage, True, "exact", f"{actual.size} values bit-for-bit equal")
        return StageOutcome(stage, False, "exact", diff_report(actual, expected, rtol, atol))

    if stage in TRIANGLE_STAGES:
        try:
            actual = compare_dump.read_dump(cobol_bin)
            oracle_3d = np.load(oracle_npy, allow_pickle=False)
        except (OSError, ValueError) as err:
            return StageOutcome(stage, False, "missing", f"cannot read {stage} dumps: {err}")
        expected = causal_triangle(oracle_3d)
        if actual.size != expected.size:
            return StageOutcome(
                stage,
                False,
                "count",
                f"count mismatch: COBOL has {actual.size} values, Oracle causal "
                f"triangle has {expected.size}",
            )
        if stage_allclose(stage, actual, expected):
            return StageOutcome(stage, True, "numeric", f"{actual.size} values within tolerance")
        return StageOutcome(stage, False, "numeric", diff_report(actual, expected, rtol, atol))

    # Every other Stage: reuse compare_dump.compare end to end. A count mismatch
    # (or unreadable dump) raises ComparisonError, reported without a compare.
    try:
        within, report = compare_dump.compare(cobol_bin, oracle_npy, rtol, atol)
    except compare_dump.ComparisonError as err:
        return StageOutcome(stage, False, "count", str(err))
    return StageOutcome(stage, within, "numeric", report)


def check_argmax(cobol_dir: Path, num_positions: int, expected_id: int) -> StageOutcome:
    """Compare the COBOL logits' last-position argmax to the answer's first token (R11.4)."""
    logits_bin = Path(cobol_dir) / "logits.bin"
    if not logits_bin.exists():
        return StageOutcome("argmax", False, "missing", f"COBOL dump {logits_bin} is missing")
    try:
        logits = compare_dump.read_dump(logits_bin)
    except compare_dump.ComparisonError as err:
        return StageOutcome("argmax", False, "missing", str(err))
    vocab = C.VOCAB_SIZE
    if logits.size != num_positions * vocab:
        return StageOutcome(
            "argmax",
            False,
            "count",
            f"logits has {logits.size} values, expected {num_positions} x {vocab}",
        )
    last_row = logits[(num_positions - 1) * vocab : num_positions * vocab]
    try:
        got = argmax_lowest(last_row)
    except oracle.OracleError as err:
        return StageOutcome("argmax", False, "argmax", str(err))
    if got == expected_id:
        return StageOutcome("argmax", True, "argmax", f"argmax {got}")
    return StageOutcome("argmax", False, "argmax", f"argmax {got}, expected {expected_id}")


@dataclass
class GateResult:
    """The gate's verdict: the stage outcomes, the earliest failure, the argmax."""

    passed: bool
    failure: StageOutcome | None
    argmax: StageOutcome | None


def run_gate(oracle_dir: Path, cobol_dir: Path, num_positions: int, expected_id: int) -> GateResult:
    """Compare every Stage in Oracle order, then the final argmax (R11.2-R11.5)."""
    outcomes = [compare_stage(stage, oracle_dir, cobol_dir) for stage in oracle.STAGE_NAMES]
    failure = earliest_failure(outcomes)
    if failure is not None:
        return GateResult(False, failure, None)
    argmax = check_argmax(cobol_dir, num_positions, expected_id)
    if not argmax.ok:
        return GateResult(False, argmax, argmax)
    return GateResult(True, None, argmax)


# --- dump production (I/O; not triggered by the unit test) ------------------


def ensure_dumper() -> None:
    """Build `build/forward-dump` through make if it is missing (its rule has real deps)."""
    if FORWARD_DUMP.exists():
        return
    subprocess.run(["make", "build/forward-dump"], cwd=REPO_ROOT, check=True)


def produce_oracle_dumps(prompt_ids: list[int], out_dir: Path) -> int:
    """Write the 20 Oracle Stage dumps for `prompt_ids` under `out_dir`."""
    weights = oracle.load_weights(oracle.DEFAULT_WEIGHTS)
    return oracle.dump_stages(weights, prompt_ids, out_dir)


def produce_cobol_dumps(num_positions: int, out_dir: Path) -> None:
    """Run `build/forward-dump <positions> <out_dir>` to write the 20 COBOL Stage dumps."""
    ensure_dumper()
    Path(out_dir).mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [str(FORWARD_DUMP), str(num_positions), str(out_dir)],
        cwd=REPO_ROOT,
        check=True,
    )


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    try:
        prompt_ids = oracle.acceptance_prompt_ids()
        fixture = oracle.load_acceptance_fixture()
        answer_ids = fixture.get("answer_ids")
        if not isinstance(answer_ids, list) or not answer_ids:
            raise oracle.OracleError("acceptance fixture has no non-empty answer_ids")
        expected_id = int(answer_ids[0])

        produce_oracle_dumps(prompt_ids, ORACLE_DUMP_DIR)
        produce_cobol_dumps(len(prompt_ids), COBOL_DUMP_DIR)
    except oracle.OracleError as err:
        print(f"{PREFIX}: {err}", flush=True)
        return 1
    except subprocess.CalledProcessError as err:
        print(f"{PREFIX}: producing the COBOL dumps failed: {err}", flush=True)
        return 1

    result = run_gate(ORACLE_DUMP_DIR, COBOL_DUMP_DIR, len(prompt_ids), expected_id)
    if not result.passed:
        print(format_failure(result.failure), flush=True)
        return 1
    print(
        f"{PREFIX}: all stages within tolerance, argmax {expected_id}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
