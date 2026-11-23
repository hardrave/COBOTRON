"""Microbenchmark for the M7b ``-fnative-float`` cobc patch (task 7.5).

Times the Float_Hot_Path -- a small COBOL program representative of the runtime's
per-token scalar float math -- built two ways:

  * with the Patched_Compiler and ``-fnative-float`` (the Native_Path), and
  * with the Stock_Compiler (the Decimal_Path),

and reports the Speedup (R11). It runs at least 5 TIMED runs of each build after
one DISCARDED warm-up run of each (R11.1), on the same machine with the same
workload and the same environment (R11.2), takes each build's MEDIAN wall-clock
duration, and computes ``Speedup = stock median / patched median`` (R11.3). It
passes and exits 0 when ``Speedup >= 20`` (R11.4); otherwise it reports the
measured Speedup and exits non-zero (R11.5).

Why this workload. The runtime's per-token cost is scalar float math over
hidden-size vectors: RMSNorm's sum-of-squares and rescale, RoPE's pair
rotations, the SwiGLU element-wise products -- long chains of ``COMPUTE`` over
``COMP-1``/``COMP-2`` fields -- plus the per-token transcendental math that
dominates attention softmax and the SwiGLU SiLU gate, every element of which is
an ``exp``. Those are exactly the Covered_Statements and the Covered_Intrinsic
``FUNCTION EXP`` the patch routes onto the Native_Path. M7a established that the
stock compiler lowers the arithmetic to ``cob_decimal_*`` GMP decimal calls
(~0.7 us/op) and ``FUNCTION EXP`` to the even costlier ``cob_intr_exp`` decimal
intrinsic (~75 us/call on the target host). The Float_Hot_Path reproduces that
shape in miniature: a per-"token" sweep that seeds a hidden vector, sums its
squares, forms a rescale factor, applies a scaled residual, and then gates each
element through a SiLU ``x / (1 + exp(-x))`` -- a pure-arithmetic component plus
a Covered_Intrinsic component (R11.7), so the Speedup reflects the runtime's real
per-token transcendental math as well as its arithmetic. The ``exp`` argument is
``- FH-EL`` of an O(1) positive quantity, so it stays bounded and never overflows
to infinity across the sweep.

Why it is small. Because the stock ``cob_intr_exp`` is ~100x a decimal op, the
exp-call count sets the stock wall-clock; the workload is kept to a few tens of
thousands of exp calls (``FLOAT_HOT_PATH_TOKENS`` sweeps of the hidden vector) so
the whole benchmark -- two compiles plus twelve runs -- finishes in well under a
minute while the stock build still runs for a few seconds, long enough that
process-startup time is a negligible fraction of each timed run and the Speedup
reflects only the compiler's lowering.

This module is run through ``make bench-native`` (``$(PY) -m tools.native_bench``),
a CHECKPOINT-only cost kept out of ``make test`` and every per-task gate; nothing
here is run by calling python directly.
"""

from __future__ import annotations

import argparse
import os
import statistics
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

# The Patched_Compiler `make toolchain` / `make toolchain-dev` builds, and its
# libcob. A patched 3.2 cobc links libcob.so.4, which differs from the system
# 3.1.2 libcob, so a binary it produces is linked with an rpath to this dir.
PATCHED_COBC = REPO_ROOT / "build" / "toolchain" / "bin" / "cobc"
TOOLCHAIN_LIB = REPO_ROOT / "build" / "toolchain" / "lib"
# The Stock_Compiler: the system GnuCOBOL (3.1.2); override with STOCK_COBC.
STOCK_COBC = os.environ.get("STOCK_COBC", "cobc")

# Speedup_Threshold (R11.4): the minimum stock/patched median ratio to pass.
SPEEDUP_THRESHOLD = 20.0

# Run counts (R11.1): one warm-up run discarded, then at least five timed runs.
WARMUP_RUNS = 1
TIMED_RUNS = 5

# Float_Hot_Path workload size. HIDDEN is the model's hidden width (a vector the
# per-token math sweeps); TOKENS is how many per-token sweeps to run. Each token
# does one ``FUNCTION EXP`` per hidden element (the SiLU gate), so TOKENS x HIDDEN
# is the exp-call count -- here ~33k, whose stock ``cob_intr_exp`` cost (~75 us
# each on the target host) dominates and puts the stock run at a few seconds,
# while the native build's libm ``exp`` runs it in a few milliseconds.
FLOAT_HOT_PATH_HIDDEN = 2048
FLOAT_HOT_PATH_TOKENS = 16

# Per-run timeout (seconds). Generous: the stock build is the slow one and runs
# in a few seconds; anything far beyond that is a hang, not a slow run.
RUN_TIMEOUT = 120


def build_float_hot_path(
    tokens: int = FLOAT_HOT_PATH_TOKENS, hidden: int = FLOAT_HOT_PATH_HIDDEN
) -> str:
    """Return the Float_Hot_Path COBOL source for ``tokens`` sweeps of a ``hidden`` vector.

    Every statement in the timed loops is a Covered_Statement: ``COMPUTE`` over
    ``COMP-1``/``COMP-2`` fields and numeric literals, plus a ``FUNCTION EXP``
    whose single argument (``0 - FH-EL``) is built only from an Eligible_Operand
    -- a Covered_Intrinsic reference (R11.7). None carries ``**``, ``ROUNDED``,
    ``ON SIZE ERROR``, or reference modification, so ``-fnative-float`` routes the
    arithmetic onto inline C ``double``/``float`` and the ``FUNCTION EXP`` onto a
    direct libm ``exp`` call, while the stock compiler keeps the arithmetic on the
    ``cob_decimal_*`` path and the exp on the ``cob_intr_exp`` decimal intrinsic.

    The weight vector seeds to a bounded recurrence (converging to 1.0) and each
    token re-seeds the working vector, so ``FH-EL`` stays an O(1) positive
    quantity. The SiLU gate's exp argument is therefore ``-FH-EL`` of an O(1)
    value, bounded well away from overflow across the whole sweep, keeping both
    builds' arithmetic well-defined and finite.
    """
    return f"""\
       IDENTIFICATION DIVISION.
       PROGRAM-ID. FLOATHOT.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 FH-HID    BINARY-LONG VALUE {hidden}.
       01 FH-TOK    BINARY-LONG VALUE {tokens}.
       01 FH-T      BINARY-LONG.
       01 FH-I      BINARY-LONG.
       01 FH-VEC.
          05 FH-EL  COMP-1 OCCURS {hidden} TIMES.
       01 FH-WGT.
          05 FH-W   COMP-1 OCCURS {hidden} TIMES.
       01 FH-PREV   COMP-1.
       01 FH-SS     COMP-2.
       01 FH-SCALE  COMP-2.
       01 FH-GATE   COMP-2.
       01 FH-ACC    COMP-2.
       PROCEDURE DIVISION.
      *> Seed the weight vector with a bounded recurrence (converges to 1.0).
           MOVE 0.5 TO FH-PREV
           PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > FH-HID
               COMPUTE FH-W (FH-I) = FH-PREV * 0.5 + 0.5
               MOVE FH-W (FH-I) TO FH-PREV
           END-PERFORM
           MOVE 0 TO FH-ACC
      *> The per-token hot loop: re-seed, sum of squares, rescale, residual,
      *> then a SiLU gate x / (1 + exp(-x)) -- the Covered_Intrinsic component.
           PERFORM VARYING FH-T FROM 1 BY 1 UNTIL FH-T > FH-TOK
               PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > FH-HID
                   COMPUTE FH-EL (FH-I) = FH-W (FH-I) * 0.5 + 0.25
               END-PERFORM
               MOVE 0 TO FH-SS
               PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > FH-HID
                   COMPUTE FH-SS = FH-SS + FH-EL (FH-I) * FH-EL (FH-I)
               END-PERFORM
               COMPUTE FH-SCALE = 1 / (FH-SS * 0.00048828125 + 0.00001)
               PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > FH-HID
                   COMPUTE FH-EL (FH-I) =
                       FH-EL (FH-I) * FH-SCALE * FH-W (FH-I) + FH-EL (FH-I)
                   COMPUTE FH-ACC = FH-ACC + FH-EL (FH-I)
               END-PERFORM
      *> Per-element SiLU gate: one FUNCTION EXP per hidden element, the
      *> transcendental math that dominates attention softmax / SwiGLU SiLU.
               PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > FH-HID
                   COMPUTE FH-GATE =
                       1 / (1 + FUNCTION EXP (0 - FH-EL (FH-I)))
                   COMPUTE FH-ACC = FH-ACC + FH-EL (FH-I) * FH-GATE
               END-PERFORM
           END-PERFORM
           DISPLAY "floathot: acc=" FH-ACC
           MOVE 0 TO RETURN-CODE
           STOP RUN.
"""


@dataclass
class BuildError(Exception):
    """A compilation or a non-zero run of one build, with a naming message."""

    message: str

    def __str__(self) -> str:
        return self.message


@dataclass
class BenchResult:
    """The timed outcome of the Microbenchmark.

    ``patched_times`` / ``stock_times`` are the per-run wall-clock seconds of the
    timed (post-warm-up) runs; ``patched_median`` / ``stock_median`` their medians;
    ``speedup`` the stock/patched ratio; ``passed`` whether it met the threshold.
    """

    patched_times: list[float]
    stock_times: list[float]
    patched_median: float
    stock_median: float
    speedup: float
    threshold: float
    passed: bool


def compute_speedup(stock_median: float, patched_median: float) -> float:
    """Speedup (R11.3): the stock median wall-clock over the patched median.

    A positive patched median is guaranteed by timing a real process run; a
    zero or negative value would mean a broken measurement, so it raises rather
    than returning a meaningless ratio.
    """
    if patched_median <= 0:
        raise ValueError(f"patched median must be positive, got {patched_median!r}")
    return stock_median / patched_median


def meets_threshold(speedup: float, threshold: float = SPEEDUP_THRESHOLD) -> bool:
    """Pass decision (R11.4/R11.5): True iff ``speedup >= threshold``."""
    return speedup >= threshold


def _compile(cobc_cmd: list[str], source: str, out_path: Path, tag: str) -> Path:
    """Compile ``source`` with ``cobc_cmd`` into ``out_path``; raise BuildError on failure."""
    src = out_path.with_suffix(".cob")
    src.write_text(source)
    proc = subprocess.run(  # noqa: S603  - fixed argv, no shell
        [*cobc_cmd, "-o", str(out_path), str(src)],
        capture_output=True,
        text=True,
    )
    log = (proc.stdout + proc.stderr).strip()
    if proc.returncode != 0 or not out_path.exists():
        raise BuildError(f"the {tag} build failed to compile:\n{log}")
    return out_path


def _time_run(binary: Path, env: dict[str, str], tag: str) -> float:
    """Run ``binary`` once and return its wall-clock seconds; raise on a non-zero exit."""
    start = time.perf_counter()
    proc = subprocess.run(  # noqa: S603  - fixed argv, no shell
        [str(binary)],
        env=env,
        capture_output=True,
        text=True,
        timeout=RUN_TIMEOUT,
    )
    elapsed = time.perf_counter() - start
    if proc.returncode != 0:
        raise BuildError(
            f"the {tag} build exited {proc.returncode} when run:\n"
            f"{(proc.stderr or proc.stdout).strip()}"
        )
    return elapsed


def _benchmark_build(binary: Path, env: dict[str, str], tag: str) -> list[float]:
    """One discarded warm-up run (R11.1) then ``TIMED_RUNS`` timed runs of ``binary``."""
    for _ in range(WARMUP_RUNS):
        _time_run(binary, env, tag)
    return [_time_run(binary, env, tag) for _ in range(TIMED_RUNS)]


def run_microbenchmark(
    *,
    tokens: int = FLOAT_HOT_PATH_TOKENS,
    hidden: int = FLOAT_HOT_PATH_HIDDEN,
    threshold: float = SPEEDUP_THRESHOLD,
    patched_cobc: Path = PATCHED_COBC,
    stock_cobc: str = STOCK_COBC,
    lib: Path = TOOLCHAIN_LIB,
    workdir: str | Path | None = None,
) -> BenchResult:
    """Compile the Float_Hot_Path both ways, time both, and return the BenchResult.

    Both builds compile the identical source and run with the identical
    environment (R11.2); the only difference is which compiler and flag produced
    them. Raises BuildError if either build fails to compile or exits non-zero.
    """
    if not patched_cobc.exists():
        raise BuildError(
            f"the Patched_Compiler is missing at {patched_cobc}; "
            f"build it first with `make toolchain` (or `make toolchain-dev`)"
        )

    source = build_float_hot_path(tokens, hidden)
    # The same environment for both builds (R11.2); the rpath is baked into the
    # patched binary at link time, so no per-run library-path override is needed.
    env = dict(os.environ)

    own_tmp = workdir is None
    if own_tmp:
        workdir = tempfile.mkdtemp(prefix="native-bench-", dir=REPO_ROOT / "build")
    workdir = Path(workdir)
    try:
        patched_bin = _compile(
            # -Q -lm matches the Makefile's NATIVE_FLAGS: the native lowering of
            # FUNCTION EXP names the C library exp directly in the generated C, so
            # the object has a direct libm reference the linker's --as-needed
            # default would otherwise drop ("DSO missing from command line"); -Q
            # passes -lm after the object so it is kept.
            [
                str(patched_cobc),
                "-x",
                "-free",
                "-fnative-float",
                "-Q",
                f"-Wl,-rpath,{lib}",
                "-Q",
                "-lm",
            ],
            source,
            workdir / "floathot-native",
            "Native_Path (patched cobc -fnative-float)",
        )
        stock_bin = _compile(
            [stock_cobc, "-x", "-free"],
            source,
            workdir / "floathot-stock",
            "Decimal_Path (stock cobc)",
        )
        patched_times = _benchmark_build(patched_bin, env, "Native_Path")
        stock_times = _benchmark_build(stock_bin, env, "Decimal_Path")
    finally:
        if own_tmp:
            import shutil

            shutil.rmtree(workdir, ignore_errors=True)

    patched_median = statistics.median(patched_times)
    stock_median = statistics.median(stock_times)
    speedup = compute_speedup(stock_median, patched_median)
    return BenchResult(
        patched_times=patched_times,
        stock_times=stock_times,
        patched_median=patched_median,
        stock_median=stock_median,
        speedup=speedup,
        threshold=threshold,
        passed=meets_threshold(speedup, threshold),
    )


def _format_times(times: list[float]) -> str:
    return ", ".join(f"{t:.4f}" for t in times)


def main(argv: list[str] | None = None) -> int:
    """Run the Microbenchmark; print the result and return 0 on pass, 1 on fail."""
    parser = argparse.ArgumentParser(description="Microbenchmark for -fnative-float (R11)")
    parser.add_argument("--tokens", type=int, default=FLOAT_HOT_PATH_TOKENS)
    parser.add_argument("--hidden", type=int, default=FLOAT_HOT_PATH_HIDDEN)
    parser.add_argument("--threshold", type=float, default=SPEEDUP_THRESHOLD)
    args = parser.parse_args(argv)

    try:
        result = run_microbenchmark(
            tokens=args.tokens,
            hidden=args.hidden,
            threshold=args.threshold,
        )
    except BuildError as exc:
        print(f"NATIVE-BENCH: FAIL: {exc}")
        return 1

    threshold = int(result.threshold) if result.threshold.is_integer() else result.threshold
    print(
        f"NATIVE-BENCH: Float_Hot_Path {args.tokens} tokens x {args.hidden} hidden, "
        f"{TIMED_RUNS} timed runs each after {WARMUP_RUNS} warm-up"
    )
    print(f"NATIVE-BENCH: patched (native) timed seconds: {_format_times(result.patched_times)}")
    print(f"NATIVE-BENCH: stock (decimal)  timed seconds: {_format_times(result.stock_times)}")
    print(
        f"NATIVE-BENCH: median patched {result.patched_median:.4f}s, "
        f"stock {result.stock_median:.4f}s, speedup {result.speedup:.1f}x"
    )
    if result.passed:
        print(f"NATIVE-BENCH: speedup >= {threshold}, PASS")
        return 0
    print(f"NATIVE-BENCH: speedup {result.speedup:.1f}x < {threshold}, FAIL")
    return 1


if __name__ == "__main__":
    sys.exit(main())
