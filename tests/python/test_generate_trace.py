"""M6 task 4.4: the Generator's trace, counts, and phase timing.

Drives the real `build/cobotron` on a bounded temperature run that emits two
tokens: `--prompt "Hi" --temperature 0.8 --seed 42 --max-tokens 2 --trace-ids`.
That is one chat-prompt prefill (one forward per prompt id) plus exactly two
decode steps, the same order of work as the task 4.3 minimal run with one more
decode step, so it stays near that run's cost. A single float32 forward pass is
slow in the stock compiler (about 16 s per position): that is the pre-M7
float-arithmetic slowness the roadmap calls out for M7, not a logic fault, so
the subprocess timeout below is deliberately generous.

Assertions:

- exit 0 (a normal end: the Max_Tokens bound of 2 is reached, R6.5);
- exactly two traced ids on standard error (R11.3): each emitted token id,
  written as its own base-ten line. The count/duration lines carry text, so
  they never look like a bare id line;
- the two count lines on standard error (R12.1): one naming the prompt id
  count, one the emitted id count;
- the two duration lines on standard error (R12.4): one for the prefill phase
  and one for the decode phase, each a seconds value;
- standard output carries only decoded answer text (R11.5): it equals, byte for
  byte, the tokenizer decode of the two traced ids, so no id, count, or timing
  byte leaked onto standard output.

The reference decode of each id is the id's stored Token_Bytes read straight
from the converted tokenizer file (`open_tokenizer(...).tokens[id]`), which is
exactly what the COBOL `TK-DECODE` the Generator calls returns (the M4
round-trip test pins that equivalence). The tokenizer file is only read; it is
never altered to make the test pass.

Standard output is captured as raw bytes (no `text=True`) so the comparison is
byte-exact over arbitrary UTF-8; standard error is decoded leniently to find
the traced-id lines and the count/timing lines.

The driver uses the shared `Run` harness: each case is a `Run.check`, and
`Run.finish(driver_name(__file__))` prints `GENERATE-TRACE TESTS: all passed`
and exits 0 when every check passed, or the failure count and exit 1 otherwise.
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
MAX_TOKENS = 2
# A line of pure base-ten digits is a traced token id (--trace-ids, R11.3); the
# count/duration lines all carry text, so they never match this.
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

    # Temperature sampling, seeded and bounded to two decode steps. The timeout
    # is generous because a stock-compiler float32 forward pass is slow until
    # the M7 performance work; the run is still fully bounded by --max-tokens.
    proc = subprocess.run(
        [
            str(COBOTRON),
            "--prompt",
            "Hi",
            "--temperature",
            "0.8",
            "--seed",
            "42",
            "--max-tokens",
            str(MAX_TOKENS),
            "--trace-ids",
        ],
        cwd=REPO_ROOT,
        capture_output=True,  # bytes: stdout is raw UTF-8, compared byte for byte
        timeout=1500,
    )
    stderr_text = proc.stderr.decode("utf-8", "replace")
    run.check(
        proc.returncode == 0,
        f"generate-trace: expected exit 0, got {proc.returncode} "
        f"(stdout {proc.stdout!r}, stderr {stderr_text!r})",
    )

    stderr_lines = [ln.strip() for ln in stderr_text.splitlines()]

    # Exactly two traced ids on stderr: the two emitted token ids (R11.3). The
    # count/duration lines carry text, so only the bare id lines match here.
    id_lines = [ln for ln in stderr_lines if _INT_LINE.fullmatch(ln)]
    ids_ok = run.check(
        len(id_lines) == MAX_TOKENS,
        f"generate-trace: expected exactly {MAX_TOKENS} traced ids on stderr, "
        f"got {id_lines} (full stderr {stderr_text!r})",
    )

    # The two count lines (R12.1) and the two duration lines (R12.4), each found
    # by its distinguishing text so a bare id line can never satisfy them.
    for needle, what in (
        ("prompt ids", "prompt id count (R12.1)"),
        ("emitted ids", "emitted id count (R12.1)"),
        ("prefill seconds", "prefill duration (R12.4)"),
        ("decode seconds", "decode duration (R12.4)"),
    ):
        run.check(
            any(needle in ln for ln in stderr_lines),
            f"generate-trace: missing the {what} line on stderr "
            f"(looked for {needle!r}; full stderr {stderr_text!r})",
        )

    if ids_ok:
        traced_ids = [int(ln) for ln in id_lines]
        if run.check(
            all(0 <= i < VOCAB_SIZE for i in traced_ids),
            f"generate-trace: a traced id is outside 0..{VOCAB_SIZE - 1}: {traced_ids}",
        ):
            # stdout must equal the decode of exactly the traced ids (R11.5): no
            # id, count, or timing byte leaked onto stdout.
            tokens = open_tokenizer(TOKENIZER).tokens
            expected = b"".join(tokens[i] for i in traced_ids)
            run.check(
                proc.stdout == expected,
                "generate-trace: stdout != decode(traced ids)\n"
                f"  ids      {traced_ids}\n"
                f"  expected {expected!r}\n"
                f"  stdout   {proc.stdout!r}",
            )

    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
