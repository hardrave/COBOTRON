"""M6 task 4.1: CLI argument parsing, validation, --help and --version.

These drive the real `build/cobotron` as a subprocess. They exercise only the
parse / validate / help / version front end, which short-circuits before any
model load (R3.1, R3.2 say --help/--version load nothing; a usage error is
decided before loading), so every case returns in well under a second and never
touches the weight or tokenizer files.

Covered requirements: R3.1-R3.4 (help/version) and R2.1-R2.14 (every
bad-argument class returns the Usage_Exit_Code 2 with a usage message on stderr
naming the offending flag or the missing requirement).

The driver uses the shared `Run` harness: each case is a `Run.check`, and
`Run.finish(driver_name(__file__))` prints `CLI-ARGS TESTS: all passed` and
exits 0 when every check passed, or the failure count and exit 1 otherwise.

To prove --help/--version open no files (R3.1, R3.2), they are run with
nonexistent `--weights`/`--tokenizer` paths and still expected to exit 0: if the
front end tried to load, it would fail with the Runtime_Error_Exit_Code 1
instead.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

from harness import Run, driver_name

REPO_ROOT = Path(__file__).resolve().parents[2]
COBOTRON = REPO_ROOT / "build" / "cobotron"

# Nonexistent model paths: a --help/--version run must still exit 0, proving it
# short-circuits before any load.
BOGUS = ["--weights", "/nonexistent/weights.bin", "--tokenizer", "/nonexistent/tokenizer.bin"]


def ensure_cobotron() -> None:
    """Build build/cobotron if missing (make's rule has real deps, so this is cheap)."""
    if not COBOTRON.exists():
        subprocess.run(["make", "build/cobotron"], cwd=REPO_ROOT, check=True)


def run_cli(args: list[str]) -> subprocess.CompletedProcess[str]:
    """Run build/cobotron with args; return the completed process (text streams)."""
    return subprocess.run(
        [str(COBOTRON), *args],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        timeout=30,
    )


def check_help(run: Run) -> None:
    """--help: exit 0, program name + every flag on stdout, nothing loaded (R3.1)."""
    proc = run_cli(["--help", *BOGUS])
    out = proc.stdout
    run.check(
        proc.returncode == 0,
        f"--help should exit 0, got {proc.returncode} (stderr {proc.stderr!r})",
    )
    run.check("COBOTRON" in out, f"--help stdout should name the program; got {out!r}")
    # Every accepted flag must appear in the help listing (R3.1).
    flags = [
        "--prompt",
        "--system",
        "--weights",
        "--tokenizer",
        "--max-tokens",
        "--context",
        "--greedy",
        "--temperature",
        "--top-k",
        "--top-p",
        "--seed",
        "--trace-ids",
        "--no-tui",
        "--version",
        "--help",
    ]
    missing = [f for f in flags if f not in out]
    run.check(not missing, f"--help stdout missing flags {missing}")
    # A default value for a representative flag must be shown.
    run.check("1800" in out, f"--help should show the --max-tokens default 1800; got {out!r}")


def check_version(run: Run) -> None:
    """--version: exit 0, a single program+version line on stdout, nothing loaded (R3.2)."""
    proc = run_cli(["--version", *BOGUS])
    out = proc.stdout
    run.check(
        proc.returncode == 0,
        f"--version should exit 0, got {proc.returncode} (stderr {proc.stderr!r})",
    )
    run.check("COBOTRON" in out, f"--version stdout should name the program; got {out!r}")
    run.check("version" in out.lower(), f"--version stdout should name the version; got {out!r}")
    # The version path lists no flags (that distinguishes it from help below).
    run.check("--prompt" not in out, f"--version should not print the flag list; got {out!r}")


def check_help_wins(run: Run) -> None:
    """--help --version: help wins, exit 0 (R3.3)."""
    proc = run_cli(["--help", "--version"])
    out = proc.stdout
    run.check(proc.returncode == 0, f"--help --version should exit 0, got {proc.returncode}")
    # Only the help output lists the flags, so its presence proves help won.
    run.check("--prompt" in out, f"--help --version should print help (the flag list); got {out!r}")


def check_usage(run: Run, args: list[str], needle: str, label: str) -> None:
    """A bad-argument case: exit 2 and a stderr usage message naming the fault (R2)."""
    proc = run_cli(args)
    run.check(
        proc.returncode == 2,
        f"{label}: expected Usage_Exit_Code 2, got {proc.returncode} "
        f"(stdout {proc.stdout!r}, stderr {proc.stderr!r})",
    )
    run.check(
        needle in proc.stderr,
        f"{label}: stderr should name {needle!r}; got {proc.stderr!r}",
    )
    run.check(
        proc.stdout == "",
        f"{label}: a usage error must write nothing to stdout; got {proc.stdout!r}",
    )


def check_bad_arguments(run: Run) -> None:
    """Every bad-argument class of R2 returns exit 2 with a naming usage message."""
    # R2.1 unknown flag.
    check_usage(run, ["--bogus"], "--bogus", "R2.1 unknown flag")
    # R2.2 value flag last / followed by a --prefixed token.
    check_usage(run, ["--prompt"], "--prompt", "R2.2 value flag is last")
    check_usage(run, ["--weights", "--prompt", "hi"], "--weights", "R2.2 value followed by --token")
    # R2.3 non-integer integer flags.
    check_usage(
        run,
        ["--prompt", "hi", "--max-tokens", "abc"],
        "--max-tokens",
        "R2.3 non-integer max-tokens",
    )
    check_usage(
        run,
        ["--prompt", "hi", "--temperature", "1.0", "--top-k", "x"],
        "--top-k",
        "R2.3 non-integer top-k",
    )
    check_usage(run, ["--prompt", "hi", "--seed", "1.5"], "--seed", "R2.3 non-integer seed")
    check_usage(run, ["--prompt", "hi", "--context", "2k"], "--context", "R2.3 non-integer context")
    # R2.4 non-decimal decimal flags.
    check_usage(
        run,
        ["--prompt", "hi", "--temperature", "xyz"],
        "--temperature",
        "R2.4 non-decimal temperature",
    )
    check_usage(
        run,
        ["--prompt", "hi", "--temperature", "1.0", "--top-p", "hi"],
        "--top-p",
        "R2.4 non-decimal top-p",
    )
    # R2.5 temperature <= 0.
    check_usage(
        run, ["--prompt", "hi", "--temperature", "0"], "--temperature", "R2.5 temperature 0"
    )
    # R2.6 top-p <= 0 or > 1.
    check_usage(
        run, ["--prompt", "hi", "--temperature", "0.8", "--top-p", "2"], "--top-p", "R2.6 top-p > 1"
    )
    check_usage(
        run, ["--prompt", "hi", "--temperature", "0.8", "--top-p", "0"], "--top-p", "R2.6 top-p 0"
    )
    # R2.7 top-k < 0.
    check_usage(
        run,
        ["--prompt", "hi", "--temperature", "0.8", "--top-k", "-1"],
        "--top-k",
        "R2.7 top-k < 0",
    )
    # R2.8 max-tokens < 1.
    check_usage(run, ["--prompt", "hi", "--max-tokens", "0"], "--max-tokens", "R2.8 max-tokens 0")
    # R2.9 context < 1 or > 2048.
    check_usage(run, ["--prompt", "hi", "--context", "0"], "--context", "R2.9 context 0")
    check_usage(run, ["--prompt", "hi", "--context", "4096"], "--context", "R2.9 context > 2048")
    # R2.10 seed < 0.
    check_usage(run, ["--prompt", "hi", "--seed", "-5"], "--seed", "R2.10 seed < 0")
    # R2.11 --greedy with a sampling flag.
    check_usage(
        run,
        ["--prompt", "hi", "--greedy", "--temperature", "0.8"],
        "--greedy",
        "R2.11 greedy + temperature",
    )
    # R2.12 --top-k / --top-p without --temperature.
    check_usage(
        run, ["--prompt", "hi", "--top-k", "5"], "--top-k", "R2.12 top-k without temperature"
    )
    check_usage(
        run, ["--prompt", "hi", "--top-p", "0.9"], "--top-p", "R2.12 top-p without temperature"
    )
    # R2.13 none of --prompt / --help / --version.
    check_usage(run, ["--seed", "7"], "--prompt", "R2.13 no prompt/help/version")


def main() -> None:
    ensure_cobotron()
    run = Run()
    check_help(run)
    check_version(run)
    check_help_wins(run)
    check_bad_arguments(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
