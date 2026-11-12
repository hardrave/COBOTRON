"""Fast format check for the M5 Stage_Dumper (task 8.1, Requirements 9.2-9.6).

`build/forward-dump` runs the COBOL Forward_Pass over the acceptance-prompt ids
with one growing KV_Cache and writes each Stage as a headerless little-endian
float32 Raw_Float32_Dump named by its Stage_Name. This test runs it over a
2-position subset (its optional position-count argument keeps the check fast,
R9.2) into a throwaway directory and asserts:

  * exactly 20 dumps are present, named by the 20 Oracle Stage_Names (R9.3), and
    no extra files;
  * each full-tensor Stage's byte length is 4x (width x positions) -- the Stage
    stacked as a [positions, width] array (R9.4, R9.6);
  * each of attn_scores / attn_probs is 4x the causal-triangle entry count,
    32 heads x sum_{p=0}^{positions-1}(p+1) (R9.5, R9.6);
  * no dump carries any extra, padding, or trailing bytes (byte length is
    exactly 4x the element count, R9.6).

This is a byte-layout check only: numeric parity against the Oracle is the
M5_Gate's job (task 8.2). On success the last line is
`FORWARD-DUMP-FORMAT TESTS: all passed` (exit 0).
"""

from __future__ import annotations

import subprocess
import tempfile
from pathlib import Path

from harness import Run, driver_name

REPO_ROOT = Path(__file__).resolve().parents[2]
DUMPER = REPO_ROOT / "build" / "forward-dump"

POSITIONS = 2

# The full-tensor Stages and their per-position element width. Each dump stacks
# POSITIONS rows, so its element count is width x POSITIONS (R9.4).
FULL_TENSOR_WIDTH: dict[str, int] = {
    "embeddings": 2048,
    "attn_norm": 2048,
    "wq": 2048,
    "wk": 512,
    "wv": 512,
    "q_rope": 2048,
    "k_rope": 512,
    "attn_context": 2048,
    "wo": 2048,
    "attn_residual": 2048,
    "ffn_norm": 2048,
    "w1": 8192,
    "w3": 8192,
    "swiglu": 8192,
    "w2": 2048,
    "ffn_residual": 2048,
    "final_norm": 2048,
    "logits": 128256,
}
# The causal-triangle Stages: 32 query heads, each with sum_{p}(p+1) entries.
TRIANGLE_STAGES = ("attn_scores", "attn_probs")
QUERY_HEADS = 32


def triangle_count(positions: int) -> int:
    """32 heads x (1 + 2 + ... + positions) causal entries (R9.5)."""
    return QUERY_HEADS * (positions * (positions + 1)) // 2


def expected_element_counts(positions: int) -> dict[str, int]:
    counts = {name: width * positions for name, width in FULL_TENSOR_WIDTH.items()}
    for name in TRIANGLE_STAGES:
        counts[name] = triangle_count(positions)
    return counts


def ensure_dumper() -> None:
    """Build build/forward-dump if missing (make's rule has real deps)."""
    if DUMPER.exists():
        return
    subprocess.run(["make", "build/forward-dump"], cwd=REPO_ROOT, check=True)


def run_dumper(positions: int, out_dir: Path) -> None:
    proc = subprocess.run(
        [str(DUMPER), str(positions), str(out_dir)],
        capture_output=True,
        text=True,
        timeout=180,
        cwd=REPO_ROOT,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"forward-dump exited {proc.returncode}: {proc.stdout}{proc.stderr}")


def main() -> None:
    ensure_dumper()
    run = Run()
    expected = expected_element_counts(POSITIONS)

    with tempfile.TemporaryDirectory(prefix="fwd-dump-", dir=REPO_ROOT / "build") as tmp:
        out_dir = Path(tmp)
        run_dumper(POSITIONS, out_dir)

        produced = {p.name for p in out_dir.iterdir() if p.is_file()}
        wanted = {f"{name}.bin" for name in expected}

        # Exactly the 20 Stage dumps, no extras (R9.3).
        run.check(
            produced == wanted,
            f"dump set mismatch: missing {sorted(wanted - produced)}, "
            f"extra {sorted(produced - wanted)}",
        )

        for name, count in expected.items():
            path = out_dir / f"{name}.bin"
            if not run.check(path.exists(), f"{name}: dump {path.name} is missing"):
                continue
            size = path.stat().st_size
            # Byte length is exactly 4x the element count: contiguous float32,
            # no header, padding, separator, or trailing bytes (R9.6).
            run.check(
                size == 4 * count,
                f"{name}: {size} bytes, expected {4 * count} (4 x {count} elements)",
            )

    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
