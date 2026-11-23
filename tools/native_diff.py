"""Differential_Test harness for the M7b ``-fnative-float`` cobc patch (task 7.1).

Compiles ONE float-exercising COBOL program -- the ``DIFFERENTIAL_PROGRAM``
corpus below, which contains Covered_Statements the flag routes onto the
Native_Path, including a Covered_Intrinsic (``FUNCTION EXP``/``SQRT``/``SIN``/
``COS``) lowered to the C library ``exp``/``sqrt``/``sin``/``cos`` -- two ways
and compares what they print:

  * with the Patched_Compiler and ``-fnative-float`` (the Native_Path), and
  * with the Stock_Compiler (the Decimal_Path).

It runs both builds and compares their emitted numeric values IN ORDER (R9.1,
R9.4). The two agree -- a pass, exit 0 -- only when they print the same number
of values and every corresponding pair passes the tolerance for ITS KIND, which
is applied per value by the fixed order of the corpus DISPLAYs (``VALUE_KINDS``):

  * a pure-arithmetic Covered_Statement value keeps the committed absolute
    Arithmetic_Tolerance ``1e-12`` -- not loosened (R9.5); and
  * a value that flows through a Covered_Intrinsic uses the combined
    Intrinsic_Tolerance ``|native - decimal| <= max(1e-12, 1e-9 * max(|native|,
    |decimal|))`` (R9.5). The relative term is numeric, not a workaround: a libm
    double ``exp`` and the GMP-decimal ``exp`` of the same double agree only to
    about 1 ULP of the result, and 1 ULP grows with magnitude (``exp(30) ~
    1e13``, 1 ULP ~ ``1e-3``), so a flat ``1e-12`` absolute bound would be wrong
    for transcendentals while ``1e-9`` relative is far tighter than any model
    tolerance and still proves no change beyond rounding.

Each failure path reports and exits non-zero, and skips the value comparison
when the fault is upstream of it:

  * either compilation fails                 -> reason ``"compile"`` (R9.2)
  * either build exits non-zero when run      -> reason ``"run"``     (R9.3)
  * the builds print different value counts   -> reason ``"count"``   (R9.6)
  * any pair exceeds its per-kind tolerance   -> reason ``"value"``   (R9.6)

The ``count`` and ``value`` reports name the offending value and its kind (R9.6).

Why raw bytes, not a decimal string: the program reads its five operand values
as native-endian IEEE-754 float64 from a fixed-length ``ORGANIZATION
SEQUENTIAL`` file (the env-var-path, raw-bytes idiom ``build/forward-harness``
uses), so BOTH builds receive bit-identical inputs and the only difference
between them is how cobc lowered the arithmetic. Passing raw doubles avoids any
decimal-to-double parsing difference between the 3.1.2 and 3.2 ``libcob``
runtimes, which a decimal operand string could otherwise introduce.

This module is driven by ``tests/python/test_native_diff.py`` and invoked
through ``make test-native-diff``; nothing here is run by calling python
directly.
"""

from __future__ import annotations

import argparse
import os
import struct
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

# The Patched_Compiler `make toolchain-dev` / `make toolchain` builds, and its
# libcob. A patched 3.2 cobc links libcob.so.4, which differs from the system
# 3.1.2 libcob, so a binary it produces is linked with an rpath to this dir.
PATCHED_COBC = REPO_ROOT / "build" / "toolchain" / "bin" / "cobc"
TOOLCHAIN_LIB = REPO_ROOT / "build" / "toolchain" / "lib"
# The Stock_Compiler: the system GnuCOBOL (3.1.2); override with STOCK_COBC.
STOCK_COBC = os.environ.get("STOCK_COBC", "cobc")

# Arithmetic_Tolerance (R9.5): the maximum permitted ABSOLUTE difference between
# a Native_Path and Decimal_Path value produced by a pure-arithmetic
# Covered_Statement. This is the committed 1e-12 and is NOT loosened.
ARITHMETIC_TOLERANCE = 1e-12

# Intrinsic_Tolerance relative term (R9.5): a value that flows through a
# Covered_Intrinsic (FUNCTION EXP/SQRT/SIN/COS) agrees when
#   |native - decimal| <= max(ARITHMETIC_TOLERANCE,
#                             INTRINSIC_REL_TOLERANCE * max(|native|, |decimal|)).
# See the module docstring for why the relative term is required for
# transcendentals and is not a loosening of the arithmetic tolerance.
INTRINSIC_REL_TOLERANCE = 1e-9

# Backwards-compatible alias: the base absolute tolerance the CLI and the
# failure-path controls use (they compare plain arithmetic programs).
AGREEMENT_TOLERANCE = ARITHMETIC_TOLERANCE

# The two value kinds VALUE_KINDS classifies each corpus DISPLAY into.
ARITHMETIC = "arithmetic"
INTRINSIC = "intrinsic"

# The env var holding the path of the raw-float64 operand record the program
# reads, and the number of float64 operands in that record.
INPUT_ENV = "COBOTRON_NDIFF_IN"
N_OPERANDS = 5

# The float-exercising corpus program (R9.1). It reads five raw float64 operands
# (D-A, D-B, D-C into COMP-2; S-A, S-B into COMP-1) and prints one value per
# Covered_Statement, exercising:
#   - COMP-2 COMPUTE add / multiply+literal / divide            (R4.2, R4.7)
#   - the COMP-2 verbs ADD / SUBTRACT / MULTIPLY / DIVIDE        (R4.2)
#   - a COMP-1 target (narrow-once at the store)                (R4.6)
#   - COMP-1 operands widened to double on read                 (R4.5)
#   - a mixed COMP-2-operand + literal statement, and ZERO      (R4.4, R4.5)
#   - all four Covered_Intrinsics via libm: FUNCTION EXP/SQRT/   (R4.9, R4.10)
#     SIN/COS, EXP(D-A) reaching ~1e13 so the Intrinsic_Tolerance
#     relative term is actually exercised; SQRT takes D-A*D-A so
#     its argument is never negative
#   - two covered numeric comparisons yielding a branch         (R4.8)
# A failed open or read exits non-zero so a bad input surfaces as a run failure
# (R9.3) rather than a silent comparison of garbage.
#
# COBOL note: FUNCTION EXP/SQRT/SIN/COS are COBOL intrinsic functions; under
# -fnative-float each lowers to the matching C library call on an IEEE-754
# double (the four the patch covers), so this corpus is what actually drives the
# native libm path the Differential_Test must prove agrees.
#
# The DISPLAY ORDER below is fixed and must stay in lockstep with VALUE_KINDS,
# which tells the harness whether each emitted value is pure-arithmetic (1e-12
# absolute) or flows through a Covered_Intrinsic (the combined tolerance).
DIFFERENTIAL_PROGRAM = """\
       IDENTIFICATION DIVISION.
       PROGRAM-ID. NDIFF.
       ENVIRONMENT DIVISION.
       INPUT-OUTPUT SECTION.
       FILE-CONTROL.
           SELECT ND-IN-FILE ASSIGN TO ND-IN-PATH
               ORGANIZATION IS SEQUENTIAL
               ACCESS MODE IS SEQUENTIAL
               FILE STATUS IS ND-IN-FS.
       DATA DIVISION.
       FILE SECTION.
       FD ND-IN-FILE RECORDING MODE IS F.
       01 ND-IN-REC.
          05 ND-V-A   COMP-2.
          05 ND-V-B   COMP-2.
          05 ND-V-C   COMP-2.
          05 ND-V-SA  COMP-2.
          05 ND-V-SB  COMP-2.
       WORKING-STORAGE SECTION.
       01 ND-IN-PATH  PIC X(256).
       01 ND-IN-FS    PIC XX.
       01 D-A COMP-2.
       01 D-B COMP-2.
       01 D-C COMP-2.
       01 S-A COMP-1.
       01 S-B COMP-1.
       01 R-D COMP-2.
       01 R-S COMP-1.
       PROCEDURE DIVISION.
           ACCEPT ND-IN-PATH FROM ENVIRONMENT "COBOTRON_NDIFF_IN"
           OPEN INPUT ND-IN-FILE
           IF ND-IN-FS NOT = "00"
               DISPLAY "ndiff: cannot open input file"
               MOVE 2 TO RETURN-CODE
               STOP RUN
           END-IF
           READ ND-IN-FILE
           IF ND-IN-FS NOT = "00"
               DISPLAY "ndiff: cannot read input record"
               MOVE 3 TO RETURN-CODE
               STOP RUN
           END-IF
           CLOSE ND-IN-FILE
           MOVE ND-V-A  TO D-A
           MOVE ND-V-B  TO D-B
           MOVE ND-V-C  TO D-C
           MOVE ND-V-SA TO S-A
           MOVE ND-V-SB TO S-B
           COMPUTE R-D = D-A + D-B
           DISPLAY R-D
           COMPUTE R-D = D-A * D-B + 2
           DISPLAY R-D
           COMPUTE R-D = D-A / D-B
           DISPLAY R-D
           MOVE D-A TO R-D
           ADD D-B TO R-D
           DISPLAY R-D
           MOVE D-A TO R-D
           SUBTRACT D-B FROM R-D
           DISPLAY R-D
           MOVE D-A TO R-D
           MULTIPLY D-B BY R-D
           DISPLAY R-D
           MOVE D-A TO R-D
           DIVIDE D-B INTO R-D
           DISPLAY R-D
           COMPUTE R-S = S-A * S-B
           DISPLAY R-S
           COMPUTE R-D = S-A + S-B
           DISPLAY R-D
           COMPUTE R-S = D-A - 0.5
           DISPLAY R-S
           COMPUTE R-S = ZERO
           DISPLAY R-S
           COMPUTE R-D = FUNCTION EXP (D-A)
           DISPLAY R-D
           COMPUTE R-D = FUNCTION SQRT (D-A * D-A)
           DISPLAY R-D
           COMPUTE R-D = FUNCTION SIN (D-B)
           DISPLAY R-D
           COMPUTE R-D = FUNCTION COS (D-C)
           DISPLAY R-D
           IF D-A < D-B
               DISPLAY 1
           ELSE
               DISPLAY 0
           END-IF
           IF D-C >= D-A
               DISPLAY 1
           ELSE
               DISPLAY 0
           END-IF
           MOVE 0 TO RETURN-CODE
           STOP RUN.
"""

# VALUE_KINDS classifies each DISPLAY of DIFFERENTIAL_PROGRAM, in emission order,
# by the kind of Covered_Statement that produced it, so the harness applies the
# right tolerance to each emitted value (R9.5/R9.6). It MUST stay in lockstep
# with the DISPLAY order above. The two comparison results (the trailing 1/0
# branches) are exact integers that agree bit-for-bit, so they take the
# arithmetic tolerance.
VALUE_KINDS = [
    ARITHMETIC,  # 0  COMPUTE R-D = D-A + D-B
    ARITHMETIC,  # 1  COMPUTE R-D = D-A * D-B + 2
    ARITHMETIC,  # 2  COMPUTE R-D = D-A / D-B
    ARITHMETIC,  # 3  ADD D-B TO R-D
    ARITHMETIC,  # 4  SUBTRACT D-B FROM R-D
    ARITHMETIC,  # 5  MULTIPLY D-B BY R-D
    ARITHMETIC,  # 6  DIVIDE D-B INTO R-D
    ARITHMETIC,  # 7  COMPUTE R-S = S-A * S-B   (COMP-1 target)
    ARITHMETIC,  # 8  COMPUTE R-D = S-A + S-B
    ARITHMETIC,  # 9  COMPUTE R-S = D-A - 0.5   (COMP-1 target)
    ARITHMETIC,  # 10 COMPUTE R-S = ZERO
    INTRINSIC,  # 11 COMPUTE R-D = FUNCTION EXP (D-A)
    INTRINSIC,  # 12 COMPUTE R-D = FUNCTION SQRT (D-A * D-A)
    INTRINSIC,  # 13 COMPUTE R-D = FUNCTION SIN (D-B)
    INTRINSIC,  # 14 COMPUTE R-D = FUNCTION COS (D-C)
    ARITHMETIC,  # 15 IF D-A < D-B   -> 1 / 0  (exact comparison result)
    ARITHMETIC,  # 16 IF D-C >= D-A  -> 1 / 0  (exact comparison result)
]


@dataclass
class DiffOutcome:
    """The result of a Differential_Test step.

    ``ok`` is True only on a clean pass. ``reason`` is ``""`` on a pass and one
    of ``compile`` / ``run`` / ``count`` / ``value`` on a failure. ``compared``
    records whether a value-by-value comparison was performed -- False for the
    upstream ``compile`` / ``run`` / ``count`` faults that stop before it.
    """

    ok: bool
    reason: str
    message: str
    compared: bool = False
    native_values: list[float] = field(default_factory=list)
    stock_values: list[float] = field(default_factory=list)


def parse_values(text: str) -> list[float]:
    """Parse every whitespace-separated token of a build's stdout as a float."""
    return [float(token) for token in text.split()]


def pair_tolerance(
    kind: str,
    native: float,
    stock: float,
    *,
    arith_tol: float = ARITHMETIC_TOLERANCE,
    intrinsic_rel: float = INTRINSIC_REL_TOLERANCE,
) -> float:
    """The permitted absolute difference for one value, by its kind (R9.5).

    An ARITHMETIC value uses the flat absolute ``arith_tol`` (1e-12). An
    INTRINSIC value uses the combined bound ``max(arith_tol, intrinsic_rel *
    max(|native|, |stock|))`` -- the relative term the transcendental libm/decimal
    1-ULP gap needs at large magnitude, not a loosening of the arithmetic bound.
    """
    if kind == INTRINSIC:
        return max(arith_tol, intrinsic_rel * max(abs(native), abs(stock)))
    return arith_tol


def compare_values(
    native_values: list[float],
    stock_values: list[float],
    kinds: list[str] | None = None,
    *,
    tol: float = ARITHMETIC_TOLERANCE,
    intrinsic_rel: float = INTRINSIC_REL_TOLERANCE,
) -> DiffOutcome:
    """Compare two value lists in order: equal count and every pair within its tolerance.

    ``kinds[i]`` selects value ``i``'s tolerance (R9.5): ARITHMETIC uses the
    absolute ``tol`` (1e-12), INTRINSIC uses the combined abs/rel bound. When
    ``kinds`` is absent or shorter than the lists, the remaining values default
    to ARITHMETIC -- that is what the plain-arithmetic failure-path controls and
    the CLI want. A count mismatch or any over-tolerance pair fails and names the
    offending value and its kind (R9.6); otherwise the lists agree (R9.5).
    """
    if len(native_values) != len(stock_values):
        return DiffOutcome(
            ok=False,
            reason="count",
            message=(
                f"value count mismatch: the Native_Path build printed "
                f"{len(native_values)} value(s), the Decimal_Path build printed "
                f"{len(stock_values)}"
            ),
            compared=False,
            native_values=native_values,
            stock_values=stock_values,
        )
    for i, (n, s) in enumerate(zip(native_values, stock_values, strict=True)):
        kind = kinds[i] if (kinds is not None and i < len(kinds)) else ARITHMETIC
        pair_tol = pair_tolerance(kind, n, s, arith_tol=tol, intrinsic_rel=intrinsic_rel)
        absdiff = abs(n - s)
        if absdiff > pair_tol:
            return DiffOutcome(
                ok=False,
                reason="value",
                message=(
                    f"value {i} ({kind}) disagrees beyond tolerance {pair_tol:g}: "
                    f"native={n!r} stock={s!r} absdiff={absdiff:g}"
                ),
                compared=True,
                native_values=native_values,
                stock_values=stock_values,
            )
    return DiffOutcome(
        ok=True,
        reason="",
        message=f"{len(native_values)} value(s) agree within per-kind tolerance",
        compared=True,
        native_values=native_values,
        stock_values=stock_values,
    )


class Differential:
    """Compiles the corpus once with each compiler, then diffs it per input.

    Separating ``build`` (once) from ``diff`` (per operand set) is what keeps
    the property driver fast: the two compiles happen one time and each example
    is just two subprocess runs, the ``build/forward-harness`` idiom.
    """

    def __init__(
        self,
        workdir: str | Path,
        *,
        tol: float = AGREEMENT_TOLERANCE,
        patched_cobc: Path = PATCHED_COBC,
        stock_cobc: str = STOCK_COBC,
        lib: Path = TOOLCHAIN_LIB,
    ) -> None:
        self.workdir = Path(workdir)
        self.tol = tol
        self.patched_cobc = patched_cobc
        self.stock_cobc = stock_cobc
        self.lib = lib
        self.native_bin: Path | None = None
        self.stock_bin: Path | None = None
        self._input_path = self.workdir / "operands.bin"

    def _compile(self, source: str, tag: str, cmd: list[str]) -> tuple[Path | None, str]:
        src = self.workdir / f"{tag}.cob"
        src.write_text(source)
        binpath = self.workdir / tag
        proc = subprocess.run(  # noqa: S603  - fixed argv, no shell
            [*cmd, "-o", str(binpath), str(src)],
            capture_output=True,
            text=True,
        )
        log = (proc.stdout + proc.stderr).strip()
        if proc.returncode != 0 or not binpath.exists():
            return None, log
        return binpath, log

    def build(self, native_source: str, stock_source: str | None = None) -> DiffOutcome:
        """Compile ``native_source`` native and ``stock_source`` (default: same) stock.

        Returns a passing DiffOutcome when both compile; a ``compile`` failure
        naming the failed build otherwise (R9.2). The count-mismatch control
        passes a divergent ``stock_source`` to force a genuine count mismatch.
        """
        if stock_source is None:
            stock_source = native_source
        if not self.patched_cobc.exists():
            return DiffOutcome(
                ok=False,
                reason="compile",
                message=(
                    f"the Patched_Compiler is missing at {self.patched_cobc}; "
                    f"build it first with `make toolchain-dev`"
                ),
                compared=False,
            )
        native_cmd = [
            str(self.patched_cobc),
            "-x",
            "-free",
            "-fnative-float",
            "-Q",
            f"-Wl,-rpath,{self.lib}",
            # The native lowering of FUNCTION EXP/SQRT/SIN/COS names the C
            # library exp/sqrt/sin/cos directly in the generated C, so the main
            # object has a DIRECT libm reference that libcob's transitive libm
            # does not satisfy under the linker's --as-needed default ("DSO
            # missing from command line"). -Q -lm places -lm after the object on
            # the link line, matching the Makefile's NATIVE_FLAGS; without it the
            # corpus (which now contains a Covered_Intrinsic) fails to link.
            "-Q",
            "-lm",
        ]
        self.native_bin, log = self._compile(native_source, "native", native_cmd)
        if self.native_bin is None:
            return DiffOutcome(
                ok=False,
                reason="compile",
                message=f"the Native_Path build (patched cobc -fnative-float) failed:\n{log}",
                compared=False,
            )
        self.stock_bin, log = self._compile(stock_source, "stock", [self.stock_cobc, "-x", "-free"])
        if self.stock_bin is None:
            return DiffOutcome(
                ok=False,
                reason="compile",
                message=f"the Decimal_Path build (stock cobc) failed:\n{log}",
                compared=False,
            )
        return DiffOutcome(ok=True, reason="", message="both builds compiled", compared=False)

    def _run(self, binary: Path, inputs: list[float] | None) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        if inputs is not None:
            if len(inputs) != N_OPERANDS:
                raise ValueError(f"expected {N_OPERANDS} operands, got {len(inputs)}")
            self._input_path.write_bytes(struct.pack(f"<{N_OPERANDS}d", *inputs))
            env[INPUT_ENV] = str(self._input_path)
        return subprocess.run(  # noqa: S603  - fixed argv, no shell
            [str(binary)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def diff(
        self, inputs: list[float] | None = None, kinds: list[str] | None = None
    ) -> DiffOutcome:
        """Run both built binaries over ``inputs`` and compare their outputs.

        A non-zero run of either build fails with reason ``run`` before any
        comparison (R9.3); otherwise the printed values are compared per kind
        (R9.4-R9.6). ``kinds`` classifies each emitted value (pass
        ``VALUE_KINDS`` for the corpus); when absent, every value is arithmetic.
        """
        assert self.native_bin is not None and self.stock_bin is not None, "call build() first"
        native = self._run(self.native_bin, inputs)
        if native.returncode != 0:
            return DiffOutcome(
                ok=False,
                reason="run",
                message=(
                    f"the Native_Path build exited {native.returncode} when run:\n"
                    f"{(native.stderr or native.stdout).strip()}"
                ),
                compared=False,
            )
        stock = self._run(self.stock_bin, inputs)
        if stock.returncode != 0:
            return DiffOutcome(
                ok=False,
                reason="run",
                message=(
                    f"the Decimal_Path build exited {stock.returncode} when run:\n"
                    f"{(stock.stderr or stock.stdout).strip()}"
                ),
                compared=False,
            )
        return compare_values(
            parse_values(native.stdout), parse_values(stock.stdout), kinds, tol=self.tol
        )


def run_differential(
    native_source: str,
    stock_source: str | None = None,
    inputs: list[float] | None = None,
    *,
    tol: float = AGREEMENT_TOLERANCE,
    workdir: str | Path | None = None,
    kinds: list[str] | None = None,
) -> DiffOutcome:
    """Full one-shot Differential_Test: build both, run both, compare.

    Returns the first upstream failure (compile/run) or the final comparison
    outcome. Used by the failure-path controls and by ``main``; the property
    driver instead builds once and calls ``Differential.diff`` per example. When
    ``kinds`` is omitted every value is compared as arithmetic (what the
    plain-arithmetic controls and the CLI want).
    """
    own_tmp = workdir is None
    if own_tmp:
        workdir = tempfile.mkdtemp(prefix="native-diff-")
    try:
        differ = Differential(Path(workdir), tol=tol)
        built = differ.build(native_source, stock_source)
        if not built.ok:
            return built
        return differ.diff(inputs, kinds)
    finally:
        if own_tmp:
            import shutil

            shutil.rmtree(workdir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    """Run the Differential_Test on a source file; return 0 on pass, 1 on fail."""
    parser = argparse.ArgumentParser(description="Differential_Test for -fnative-float")
    parser.add_argument("source", help="path to the float-exercising COBOL program")
    parser.add_argument(
        "--stock-source",
        default=None,
        help="alternate source compiled by the stock compiler (default: same as source)",
    )
    parser.add_argument(
        "--input",
        default=None,
        help=f"comma-separated list of {N_OPERANDS} operand doubles (default: none)",
    )
    parser.add_argument("--tol", type=float, default=AGREEMENT_TOLERANCE)
    args = parser.parse_args(argv)

    native_source = Path(args.source).read_text()
    stock_source = Path(args.stock_source).read_text() if args.stock_source else None
    inputs = [float(x) for x in args.input.split(",")] if args.input else None

    outcome = run_differential(native_source, stock_source, inputs, tol=args.tol)
    status = "PASS" if outcome.ok else f"FAIL ({outcome.reason})"
    first_line = outcome.message.splitlines()[0] if outcome.message else ""
    print(f"NATIVE-DIFF: {status}: {first_line}")
    return 0 if outcome.ok else 1


if __name__ == "__main__":
    sys.exit(main())
