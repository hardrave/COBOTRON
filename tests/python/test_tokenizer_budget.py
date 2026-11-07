"""Task 8.1 of M4, Requirement 10: the Chat_Template refuses an over-budget prompt.

Drives `build/tok-cli chat <tokenizer.bin> <in-question> <out-ids>` with a
question long enough that the assembled Llama 3.2 Instruct prompt exceeds the
2048-token Context_Budget, and requires that TK-CHAT reports TK-ERR-BUDGET (9)
with a required count above the 2048 budget, reports the budget as 2048, and
returns no ids (R10.1, R10.2).

tok-cli writes `ERR <code> <required> <budget>` to stderr and exits non-zero on
a chat error (see the tok-cli header and DO-CHAT), writing no id file. The three
numbers are parsed from that line; TK-ERR-BUDGET is Result_Code 9 and the budget
is the fixed Context_Budget of 2048.

**Validates: Requirements 9.1, 9.2, 9.4, 9.5, 10.1, 10.2, 10.3**
"""

from __future__ import annotations

import re
import subprocess
import tempfile
from pathlib import Path

from harness import Run, driver_name

from tools.convert_tokenizer import DEFAULT_OUT

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI = REPO_ROOT / "build" / "tok-cli"
TOKENIZER = DEFAULT_OUT

TK_ERR_BUDGET = 9
CONTEXT_BUDGET = 2048


def ensure_cli() -> None:
    """Build build/tok-cli if missing (make's rule has real deps, so this is cheap)."""
    if not CLI.exists():
        subprocess.run(["make", "build/tok-cli"], cwd=REPO_ROOT, check=True)


def run_chat(question: bytes, tmpdir: Path) -> subprocess.CompletedProcess[str]:
    """Drive `tok-cli chat`; leave the out path non-existent so we can see no ids."""
    in_path = tmpdir / "q.bin"
    out_path = tmpdir / "pids.bin"
    in_path.write_bytes(question)
    if out_path.exists():
        out_path.unlink()
    proc = subprocess.run(
        [str(CLI), "chat", str(TOKENIZER), str(in_path), str(out_path)],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        timeout=120,
    )
    proc_out_path = out_path  # attach for the caller
    proc.out_path = proc_out_path  # type: ignore[attr-defined]
    return proc


def check_over_budget(run: Run, tmpdir: Path) -> None:
    """A long question must drive TK-CHAT to TK-ERR-BUDGET with a count over 2048."""
    # ~1000 repetitions of the acceptance question: thousands of tokens, far past
    # the 2048 budget, yet a small input the encoder handles in well under a second.
    question = b"What is the capital of Poland? " * 1000
    proc = run_chat(question, tmpdir)

    run.check(
        proc.returncode != 0,
        f"tok-cli chat should exit non-zero on an over-budget prompt, "
        f"got {proc.returncode} (stderr {proc.stderr!r})",
    )

    numbers = [int(n) for n in re.findall(r"\d+", proc.stderr)]
    if not run.check(
        len(numbers) >= 3,
        f"expected 'ERR <code> <required> <budget>' on stderr, got {proc.stderr!r}",
    ):
        return
    code, required, budget = numbers[0], numbers[1], numbers[2]

    run.check(
        code == TK_ERR_BUDGET,
        f"expected Result_Code {TK_ERR_BUDGET} (TK-ERR-BUDGET), got {code} "
        f"(stderr {proc.stderr!r})",
    )
    run.check(
        budget == CONTEXT_BUDGET,
        f"expected reported budget {CONTEXT_BUDGET}, got {budget}",
    )
    run.check(
        required > CONTEXT_BUDGET,
        f"expected required count above the budget {CONTEXT_BUDGET}, got {required}",
    )

    out_path = proc.out_path  # type: ignore[attr-defined]
    run.check(
        not out_path.exists(),
        f"an over-budget prompt must return no ids, but {out_path.name} was written",
    )


def main() -> None:
    ensure_cli()
    run = Run()
    with tempfile.TemporaryDirectory(prefix="tok-budget-", dir=REPO_ROOT / "build") as tmp:
        check_over_budget(run, Path(tmp))
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
