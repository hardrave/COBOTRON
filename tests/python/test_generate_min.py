"""M6 task 4.3: the Generator's minimal end-to-end path.

Drives the real `build/cobotron` on the smallest input that exercises the whole
generation path once: `--prompt "Hi" --max-tokens 1 --trace-ids` in the default
greedy mode. That is one chat-prompt prefill (one forward per prompt id) plus a
single decode step, the same order of work as the M5 gate's prefill. It never
runs unbounded, but a single float32 forward pass in the stock compiler is slow
(about 16 s per position on a 12-core box, ~10.5 min for the whole "Hi" run):
that is the pre-M7 float-arithmetic slowness the roadmap calls out for M7, not a
logic fault, so the subprocess timeout below is deliberately generous.

Assertions:

- exit 0 (a normal end: the Max_Tokens bound of 1 is reached, R6.5);
- exactly one traced id on standard error (R11.3): the single emitted token id,
  written as a base-ten line; nothing else reaches standard error on success;
- standard output equals, byte for byte, the tokenizer decode of that id
  (R11.1): the id's stored UTF-8 Token_Bytes, with no added newline.

The reference decode of the id is the id's stored Token_Bytes read straight
from the converted tokenizer file (`open_tokenizer(...).tokens[id]`), which is
exactly what the COBOL `TK-DECODE` the Generator calls returns (the M4
round-trip test pins that equivalence). The tokenizer file is only read; it is
never altered to make the test pass.

Standard output is captured as raw bytes (no `text=True`) so the comparison is
byte-exact over arbitrary UTF-8; standard error is decoded leniently only to
find the traced-id line.

The driver uses the shared `Run` harness: each case is a `Run.check`, and
`Run.finish(driver_name(__file__))` prints `GENERATE-MIN TESTS: all passed` and
exits 0 when every check passed, or the failure count and exit 1 otherwise.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

from harness import Run, driver_name

from tools.convert_tokenizer import DEFAULT_OUT
from tools.tokenizer_format import open_tokenizer

REPO_ROOT = Path(__file__).resolve().parents[2]
COBOTRON = REPO_ROOT / "build" / "cobotron"
TOKENIZER = DEFAULT_OUT  # models/cobotron/tokenizer.bin
WEIGHTS = REPO_ROOT / "models" / "cobotron" / "weights.bin"

VOCAB_SIZE = 128256
# A line of pure base-ten digits is a traced token id (--trace-ids, R11.3).
_INT_LINE = re.compile(r"\d+")


def ensure_cobotron() -> None:
    """Build build/cobotron if missing (make's rule has real deps, so this is cheap)."""
    if not COBOTRON.exists():
        subprocess.run(["make", "build/cobotron"], cwd=REPO_ROOT, check=True)


def main() -> None:
    ensure_cobotron()
    run = Run()
    if not run.check(
        TOKENIZER.exists() and WEIGHTS.exists(),
        "default model files missing under models/cobotron (run make convert)",
    ):
        run.finish(driver_name(__file__))

    # Greedy default (no --temperature); one decode step bounded by --max-tokens.
    # The timeout is generous because a stock-compiler float32 forward pass is
    # slow until the M7 performance work; the run is still fully bounded.
    proc = subprocess.run(
        [str(COBOTRON), "--prompt", "Hi", "--max-tokens", "1", "--trace-ids"],
        cwd=REPO_ROOT,
        capture_output=True,  # bytes: stdout is raw UTF-8, compared byte for byte
        timeout=1200,
    )
    stderr_text = proc.stderr.decode("utf-8", "replace")
    run.check(
        proc.returncode == 0,
        f"generate-min: expected exit 0, got {proc.returncode} "
        f"(stdout {proc.stdout!r}, stderr {stderr_text!r})",
    )

    # Exactly one traced id on stderr: the single emitted token id (R11.3).
    id_lines = [ln.strip() for ln in stderr_text.splitlines() if _INT_LINE.fullmatch(ln.strip())]
    if run.check(
        len(id_lines) == 1,
        f"generate-min: expected exactly one traced id on stderr, got {id_lines} "
        f"(full stderr {stderr_text!r})",
    ):
        traced_id = int(id_lines[0])
        if run.check(
            0 <= traced_id < VOCAB_SIZE,
            f"generate-min: traced id {traced_id} is outside 0..{VOCAB_SIZE - 1}",
        ):
            # stdout must equal the id's stored Token_Bytes exactly (R11.1).
            expected = open_tokenizer(TOKENIZER).tokens[traced_id]
            run.check(
                proc.stdout == expected,
                f"generate-min: stdout != decode(id {traced_id})\n"
                f"  expected {expected!r}\n"
                f"  stdout   {proc.stdout!r}",
            )
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
