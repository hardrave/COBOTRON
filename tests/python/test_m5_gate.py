"""Fast logic test for the M5_Gate (task 9.1, Requirements 11.1-11.7, 12.3, 12.5, 12.6).

This exercises the gate's pure logic on small synthetic arrays and tiny
throwaway dumps. It never produces the Oracle dumps, loads the weights, or runs
`build/forward-dump` -- the full 42-position gate (`tools.m5_gate.main`) is the
~6-9 minute checkpoint run, not a per-task test. Here we check:

  * the per-Stage allclose dispatch agrees with `np.allclose` for the recorded
    tolerances, and `embeddings` is exact equality, not `allclose` (R11.3,
    R12.6);
  * the causal-triangle extraction matches a hand-built `[H, P, P]` reference in
    the COBOL head-then-query order (R11.2);
  * the lowest-index argmax rule selects the lowest index on ties, including the
    answer's first token 791 (R11.4);
  * the earliest-failure / largest-diff report names the earliest failing Stage
    first and surfaces its largest abs diff, largest rel diff and element
    location (R11.5);
  * a missing dump and an element-count mismatch each fail a Stage without an
    element-wise compare (R11.6);
  * the gate's `STAGE_TOLERANCES` table matches the values documented in
    `docs/testing.md` exactly, and covers all 20 Oracle Stage_Names (R12.5).

On success the last line is `M5-GATE TESTS: all passed` (exit 0).
"""

from __future__ import annotations

import re
import tempfile
from pathlib import Path

import numpy as np
from harness import Run, driver_name

from tools import m5_gate, oracle

REPO_ROOT = Path(__file__).resolve().parents[2]
TESTING_MD = REPO_ROOT / "docs" / "testing.md"


def write_bin(path: Path, values: np.ndarray) -> None:
    """Write a headerless little-endian float32 Raw_Float32_Dump (the COBOL format)."""
    np.asarray(values, dtype="<f4").tofile(path)


def write_npy(path: Path, values: np.ndarray) -> None:
    np.save(path, np.asarray(values, dtype=np.float32))


# --- per-Stage allclose dispatch (R11.3, R12.6) -----------------------------


def check_allclose_dispatch(run: Run) -> None:
    """stage_allclose agrees with np.allclose on either side of the recorded bound."""
    # A reduction-dominated numeric stage: rtol 1e-4, atol 0.002048.
    stage = "wq"
    rtol, atol = m5_gate.STAGE_TOLERANCES[stage]
    base = np.array([1.0, -3.0, 100.0, 0.0], dtype=np.float32)
    bound = atol + rtol * np.abs(base)  # the per-element pass ceiling

    just_inside = (base + 0.9 * bound).astype(np.float32)
    just_outside = (base + 1.1 * bound + np.float32(1e-6)).astype(np.float32)

    run.check(
        m5_gate.stage_allclose(stage, just_inside, base)
        == bool(np.allclose(just_inside, base, rtol=rtol, atol=atol)),
        f"{stage}: dispatch disagrees with np.allclose just inside the bound",
    )
    run.check(
        m5_gate.stage_allclose(stage, just_inside, base),
        f"{stage}: a just-inside perturbation should pass",
    )
    run.check(
        m5_gate.stage_allclose(stage, just_outside, base)
        == bool(np.allclose(just_outside, base, rtol=rtol, atol=atol)),
        f"{stage}: dispatch disagrees with np.allclose just outside the bound",
    )
    run.check(
        not m5_gate.stage_allclose(stage, just_outside, base),
        f"{stage}: a just-outside perturbation should fail",
    )

    # embeddings is exact equality, not allclose: a 1-ulp change must fail even
    # though allclose with a tiny tolerance would pass (R11.3).
    emb = np.array([0.5, -0.25, 1234.5], dtype=np.float32)
    nudged = emb.copy()
    nudged[1] = np.nextafter(nudged[1], np.float32(1.0), dtype=np.float32)
    run.check(
        m5_gate.stage_allclose("embeddings", emb, emb),
        "embeddings: identical arrays must match exactly",
    )
    run.check(
        not m5_gate.stage_allclose("embeddings", nudged, emb),
        "embeddings: a 1-ulp difference must fail exact equality",
    )


# --- causal-triangle extraction (R11.2) -------------------------------------


def check_causal_triangle(run: Run) -> None:
    """causal_triangle matches a hand-built head-then-query flatten of a [2, 3, 3] matrix."""
    heads, positions = 2, 3
    sentinel = np.float32(-1e9)  # stands in for the masked -inf upper triangle
    matrix = np.full((heads, positions, positions), sentinel, dtype=np.float32)
    counter = 1.0
    for h in range(heads):
        for p in range(positions):
            for k in range(p + 1):  # causal keys 0..p only
                matrix[h, p, k] = counter
                counter += 1.0

    hand = np.concatenate(
        [matrix[h, p, : p + 1] for h in range(heads) for p in range(positions)]
    ).astype(np.float32)
    got = m5_gate.causal_triangle(matrix)

    run.check(
        got.shape == hand.shape,
        f"causal_triangle shape {got.shape}, expected {hand.shape}",
    )
    run.check(
        np.array_equal(got, hand),
        f"causal_triangle values {got.tolist()} != hand-built {hand.tolist()}",
    )
    # 2 heads x (1 + 2 + 3) = 12 entries, no masked sentinel present.
    run.check(got.size == heads * positions * (positions + 1) // 2, "triangle entry count wrong")
    run.check(not np.any(got == sentinel), "triangle must not contain any masked entry")


# --- lowest-index argmax (R11.4) --------------------------------------------


def check_argmax_lowest(run: Run) -> None:
    """argmax_lowest returns the lowest index on a tie, including the 791 selection."""
    tie = np.array([0.0, 5.0, 2.0, 5.0, 1.0], dtype=np.float32)
    run.check(m5_gate.argmax_lowest(tie) == 1, "argmax_lowest must take the lowest tied index")

    # A synthetic 128256-wide logits row whose (tied) maximum is at 791: the gate
    # must select 791, the acceptance answer's first token.
    row = np.zeros(oracle.C.VOCAB_SIZE, dtype=np.float32)
    row[791] = np.float32(9.0)
    row[1024] = np.float32(9.0)  # a higher-index tie that must not win
    run.check(m5_gate.argmax_lowest(row) == 791, "argmax_lowest must select 791 on the tie")


# --- earliest-failure / largest-diff report (R11.5) -------------------------


def check_earliest_failure(run: Run) -> None:
    """The reporter names the earliest failing Stage and surfaces its diffs."""
    # Build outcomes in Oracle order where an early numeric stage fails. The
    # detail is a real diff_report over synthetic arrays so the abs/rel/location
    # are genuinely computed.
    actual = np.array([1.0, 2.0, 3.0, 4.0], dtype=np.float32)
    expected = np.array([1.0, 2.0, 3.5, 4.0], dtype=np.float32)  # max abs diff 0.5 at index 2
    rtol, atol = m5_gate.STAGE_TOLERANCES["wq"]
    report = m5_gate.diff_report(actual, expected, rtol, atol)

    outcomes = [
        m5_gate.StageOutcome("embeddings", True, "exact", "ok"),
        m5_gate.StageOutcome("attn_norm", True, "numeric", "ok"),
        m5_gate.StageOutcome("wq", False, "numeric", report),  # earliest failure
        m5_gate.StageOutcome("wk", False, "numeric", "a later failure that must not win"),
    ]

    earliest = m5_gate.earliest_failure(outcomes)
    run.check(earliest is not None, "earliest_failure must find the failing stage")
    if earliest is not None:
        run.check(
            earliest.stage == "wq",
            f"earliest failing stage {earliest.stage!r}, expected 'wq'",
        )
        message = m5_gate.format_failure(earliest)
        run.check("'wq'" in message, f"failure report must name the stage: {message!r}")
        # Largest abs diff 0.5 at index 2, largest rel diff 0.5/3.5.
        run.check("max_abs_diff=0.5" in message, f"report lacks the largest abs diff: {message!r}")
        run.check("at index 2" in message, f"report lacks the element location: {message!r}")
        run.check(repr(0.5 / 3.5) in message, f"report lacks the largest rel diff: {message!r}")

    run.check(
        m5_gate.earliest_failure([m5_gate.StageOutcome("logits", True, "numeric", "ok")]) is None,
        "earliest_failure must return None when every stage passes",
    )


# --- missing dump and count mismatch (R11.6) --------------------------------


def check_missing_and_count(run: Run) -> None:
    """A missing dump and a count mismatch each fail without an element-wise compare."""
    with tempfile.TemporaryDirectory(prefix="m5gate-", dir=REPO_ROOT / "build") as tmp:
        oracle_dir = Path(tmp) / "oracle"
        cobol_dir = Path(tmp) / "cobol"
        oracle_dir.mkdir()
        cobol_dir.mkdir()

        # Missing dumps: nothing written yet (R11.6).
        missing = m5_gate.compare_stage("wq", oracle_dir, cobol_dir)
        run.check(not missing.ok, "a missing COBOL dump must fail the stage")
        run.check(
            missing.kind == "missing",
            f"missing-dump kind {missing.kind!r}, expected 'missing'",
        )
        run.check(
            "max_abs_diff" not in missing.detail,
            "missing dump must not element-wise compare",
        )

        # Oracle present, COBOL absent: still 'missing'.
        write_npy(oracle_dir / "wq.npy", np.arange(8, dtype=np.float32))
        only_oracle = m5_gate.compare_stage("wq", oracle_dir, cobol_dir)
        run.check(only_oracle.kind == "missing", "a missing COBOL dump alone must be 'missing'")

        # Count mismatch on a normal stage: 8 vs 6 (R11.6).
        write_bin(cobol_dir / "wq.bin", np.arange(6, dtype=np.float32))
        mismatch = m5_gate.compare_stage("wq", oracle_dir, cobol_dir)
        run.check(not mismatch.ok, "a count mismatch must fail the stage")
        run.check(
            mismatch.kind == "count",
            f"count-mismatch kind {mismatch.kind!r}, expected 'count'",
        )
        run.check(
            "max_abs_diff" not in mismatch.detail,
            "a count mismatch must not reach the element-wise compare",
        )
        run.check(
            "count mismatch" in mismatch.detail,
            f"count detail unexpected: {mismatch.detail!r}",
        )

        # A within-tolerance numeric stage passes through compare_dump.compare.
        base = np.array([1.0, 2.0, -3.0, 0.5, 10.0, 0.0, -0.25, 4.0], dtype=np.float32)
        write_npy(oracle_dir / "wq.npy", base)
        write_bin(cobol_dir / "wq.bin", base)
        ok = m5_gate.compare_stage("wq", oracle_dir, cobol_dir)
        run.check(ok.ok and ok.kind == "numeric", f"an equal dump must pass: {ok}")

        # embeddings mismatch is exact-equality, reported with a diff.
        write_npy(oracle_dir / "embeddings.npy", base)
        nudged = base.copy()
        nudged[3] = np.float32(0.6)
        write_bin(cobol_dir / "embeddings.bin", nudged)
        emb = m5_gate.compare_stage("embeddings", oracle_dir, cobol_dir)
        run.check(not emb.ok and emb.kind == "exact", f"embeddings must use exact equality: {emb}")
        run.check("at index 3" in emb.detail, f"embeddings diff lacks the location: {emb.detail!r}")

        # A causal-triangle stage: Oracle 3-D, COBOL triangle only.
        matrix = np.zeros((2, 2, 2), dtype=np.float32)
        for h in range(2):
            for p in range(2):
                for k in range(p + 1):
                    matrix[h, p, k] = h + p + k + 1.0
        tri = m5_gate.causal_triangle(matrix)
        write_npy(oracle_dir / "attn_scores.npy", matrix)
        write_bin(cobol_dir / "attn_scores.bin", tri)
        tri_ok = m5_gate.compare_stage("attn_scores", oracle_dir, cobol_dir)
        run.check(tri_ok.ok, f"a matching causal-triangle stage must pass: {tri_ok}")


# --- STAGE_TOLERANCES matches docs/testing.md (R12.5) -----------------------


def parse_testing_md_tolerances() -> dict[str, tuple[float, float]]:
    """Parse the docs/testing.md tolerance table into {stage: (rtol, atol)}.

    Each markdown row is `| stage(s) | established by | rtol | atol | reason |`.
    A cell may list several stage names (comma- or slash-separated) with
    qualifiers like `(causal part only)`; we match any Oracle Stage_Name that
    appears in the first cell and read rtol/atol from the fixed columns 2 and 3.
    Rows whose first cell names no Stage (e.g. the RoPE cos/sin table row) and
    the header/separator rows are skipped.
    """
    text = TESTING_MD.read_text(encoding="utf-8")
    parsed: dict[str, tuple[float, float]] = {}
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped.startswith("|"):
            continue
        cells = [c.strip() for c in stripped.strip("|").split("|")]
        if len(cells) < 4:
            continue
        name_cell, rtol_s, atol_s = cells[0], cells[2], cells[3]
        stages = [s for s in oracle.STAGE_NAMES if re.search(rf"\b{re.escape(s)}\b", name_cell)]
        if not stages:
            continue
        try:
            rtol, atol = float(rtol_s), float(atol_s)
        except ValueError:
            continue  # header row ("rtol"/"atol") or separator
        for stage in stages:
            parsed[stage] = (rtol, atol)
    return parsed


def check_tolerances_match_docs(run: Run) -> None:
    """The gate's STAGE_TOLERANCES equals docs/testing.md and covers all 20 stages (R12.5)."""
    # The gate's table covers exactly the 20 Oracle Stage_Names.
    run.check(
        set(m5_gate.STAGE_TOLERANCES) == set(oracle.STAGE_NAMES),
        f"STAGE_TOLERANCES keys {sorted(m5_gate.STAGE_TOLERANCES)} != "
        f"Oracle stages {sorted(oracle.STAGE_NAMES)}",
    )
    run.check(
        len(oracle.STAGE_NAMES) == 20,
        f"expected 20 Oracle stages, got {len(oracle.STAGE_NAMES)}",
    )

    documented = parse_testing_md_tolerances()
    for stage in oracle.STAGE_NAMES:
        if not run.check(
            stage in documented, f"{stage}: no tolerance row found in docs/testing.md"
        ):
            continue
        run.check(
            m5_gate.STAGE_TOLERANCES[stage] == documented[stage],
            f"{stage}: gate tolerance {m5_gate.STAGE_TOLERANCES[stage]} != "
            f"docs/testing.md {documented[stage]}",
        )


def main() -> None:
    run = Run()
    check_allclose_dispatch(run)
    check_causal_triangle(run)
    check_argmax_lowest(run)
    check_earliest_failure(run)
    check_missing_and_count(run)
    check_tolerances_match_docs(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
