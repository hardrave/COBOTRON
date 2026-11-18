"""M6 task 4.2: model load and prompt build error paths.

These drive the real `build/cobotron` as a subprocess for the two load/prompt
failure paths. Both map the weight file and build the RoPE tables but never run
the forward pass, so each returns in well under a minute:

- R4.5: a non-existent `--weights` path fails the weight load. The tokenizer
  (the default path) loads first, then the weight load fails, so the run exits
  with the Runtime_Error_Exit_Code 1 and names the weight-load step on stderr,
  emitting no token.
- R4.7: the 42-id acceptance prompt with `--context 10` is built successfully
  (tokenizer + weights + RoPE all load first, since the prompt is built after
  loading) but its id count (42) reaches the Context_Limit (10). The run exits
  1 and reports both the prompt count and the Context_Limit on stderr, with no
  token on stdout.

The driver uses the shared `Run` harness: each case is a `Run.check`, and
`Run.finish(driver_name(__file__))` prints `CLI-LOAD TESTS: all passed` and
exits 0 when every check passed, or the failure count and exit 1 otherwise.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

from harness import Run, driver_name

REPO_ROOT = Path(__file__).resolve().parents[2]
COBOTRON = REPO_ROOT / "build" / "cobotron"
TOKENIZER = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"
WEIGHTS = REPO_ROOT / "models" / "cobotron" / "weights.bin"

# The acceptance question: TK-CHAT turns it into the 42 fixture prompt ids.
ACCEPT_PROMPT = "What is the capital of Poland?"


def ensure_cobotron() -> None:
    """Build build/cobotron if missing (make's rule has real deps, so this is cheap)."""
    if not COBOTRON.exists():
        subprocess.run(["make", "build/cobotron"], cwd=REPO_ROOT, check=True)


def run_cli(args: list[str], timeout: int = 120) -> subprocess.CompletedProcess[str]:
    """Run build/cobotron with args; return the completed process (text streams)."""
    return subprocess.run(
        [str(COBOTRON), *args],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def check_missing_weights(run: Run) -> None:
    """R4.5: a non-existent --weights path fails the weight load, exit 1, named."""
    proc = run_cli(["--prompt", "hi", "--weights", "/nonexistent/weights.bin"])
    run.check(
        proc.returncode == 1,
        f"missing weights: expected Runtime_Error_Exit_Code 1, got {proc.returncode} "
        f"(stdout {proc.stdout!r}, stderr {proc.stderr!r})",
    )
    run.check(
        "weight" in proc.stderr.lower(),
        f"missing weights: stderr should name the weight-load step; got {proc.stderr!r}",
    )
    run.check(
        proc.stdout == "",
        f"missing weights: a load failure must emit no token on stdout; got {proc.stdout!r}",
    )


def check_context_overflow(run: Run) -> None:
    """R4.7: the 42-id acceptance prompt with --context 10 overflows, exit 1."""
    proc = run_cli(["--prompt", ACCEPT_PROMPT, "--context", "10"])
    run.check(
        proc.returncode == 1,
        f"context overflow: expected Runtime_Error_Exit_Code 1, got {proc.returncode} "
        f"(stdout {proc.stdout!r}, stderr {proc.stderr!r})",
    )
    run.check(
        "42" in proc.stderr,
        f"context overflow: stderr should report the 42-id prompt count; got {proc.stderr!r}",
    )
    run.check(
        "10" in proc.stderr,
        f"context overflow: stderr should report the Context_Limit 10; got {proc.stderr!r}",
    )
    run.check(
        proc.stdout == "",
        f"context overflow: no token may reach stdout; got {proc.stdout!r}",
    )


def main() -> None:
    ensure_cobotron()
    run = Run()
    # The context-overflow case needs the default model files to load first.
    if run.check(
        TOKENIZER.exists() and WEIGHTS.exists(),
        "default model files missing under models/cobotron (run make convert)",
    ):
        check_missing_weights(run)
        check_context_overflow(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
