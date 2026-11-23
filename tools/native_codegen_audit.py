"""Codegen_Audit harness for the M7b ``-fnative-float`` cobc patch.

This is the shared harness behind ``make test-native-codegen``. It has three
jobs, built up across tasks 7.2, 7.3 and 7.4:

  * **task 7.2 (this file's gate):** the flag-OFF byte-for-byte identity sweep
    (Property 4). For every program in the corpus, translate it to C with the
    flag-OFF Patched_Compiler and with the pristine Reference_Compiler, mask the
    three non-code provenance comment lines, and require the two generated C
    files to be byte-for-byte identical (R10.1, R10.5).
  * **task 7.3 (extends this harness):** with the flag ON, confirm the corpus
    Covered_Statement compiles to the Native_Path (R10.7).
  * **task 7.4 (extends this harness):** with the flag ON, confirm each excluded
    corpus program stays on the Decimal_Path (R10.2, R10.3, R10.8, R10.9).

Everything 7.3 and 7.4 need is already here: the ``classify_statements`` scanner
(Native_Path vs Decimal_Path, keyed off the per-statement ``/* Line: N : STMT :
file */`` comment), the ``CORPUS`` tagged by statement kind with its expected
flag-ON path, and ``CodegenAudit.classify_flag_on``. Task 7.2 wires in only the
flag-off identity sweep; 7.3/7.4 add the flag-on path assertions on top.

How a path is recognised in the generated C (confirmed against the built
compiler, same markers the task 2.x shell probes use):

  * Decimal arithmetic : a ``cob_decimal_*`` GMP runtime call.
  * Decimal intrinsic  : a ``cob_intr_*`` runtime call (``FUNCTION LOG`` lowers to
                         ``cob_intr_log`` feeding ``cob_decimal_*``).
  * Decimal comparison : a ``cob_cmp`` runtime call.
  * Native arithmetic  : an inline ``*(double *)(...) = ...`` / ``*(float *)(...)
                         = ...`` store with no ``cob_decimal_*`` / ``cob_intr_*``
                         call.
  * Native intrinsic   : the same inline store whose value is a bare C-library
                         call, e.g. ``*(double *)(...) = (double)(exp((...)))``
                         for a Covered_Intrinsic ``FUNCTION EXP``, with no
                         ``cob_intr_*`` / ``cob_decimal_*`` call. The bare
                         ``exp``/``sqrt``/``sin``/``cos`` call is matched only
                         when it is not the tail of an identifier, so a decimal
                         ``cob_intr_exp(`` never false-matches as native (the
                         ``_``-prefix guard the task 2.x shell probe used).
  * Native comparison  : the ``? -1 :`` sign-of-(left-right) ternary the ``$k``
                         funcall emits, with no ``cob_cmp``.

This module is driven by ``tests/python/test_native_codegen.py`` and invoked
through ``make test-native-codegen``; nothing here is run by calling python
directly.
"""

from __future__ import annotations

import argparse
import difflib
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

# The Patched_Compiler (`make toolchain-dev` / `make toolchain`, build/toolchain)
# and the pristine Reference_Compiler (`make toolchain-ref`, build/toolchain-ref).
# Both are git-ignored under build/. A patched 3.2 cobc and the pristine 3.2 cobc
# are built from the same source and configuration, differing only in the patch,
# which is exactly why their flag-off output must match byte-for-byte (R6.2).
PATCHED_COBC = REPO_ROOT / "build" / "toolchain" / "bin" / "cobc"
REFERENCE_COBC = REPO_ROOT / "build" / "toolchain-ref" / "bin" / "cobc"

# Fixed generation epoch so the "Generated at" comment and the derived
# COB_MODULE_FORMATTED_DATE / _DATE / _TIME #defines are identical for both
# compilers; only each compiler's own build-date and compile-command comment
# lines then still vary, and those three comment lines are masked below.
SOURCE_DATE_EPOCH = "1700000000"

# The covered arithmetic verbs whose per-statement region the classifier labels
# (a numeric comparison shows up as an IF region). A MOVE or DISPLAY region is
# not classified, so a seeding `MOVE lit TO x` produces no record and each probe
# yields exactly its statement(s) of interest.
COVERED_VERBS = ("COMPUTE", "ADD", "SUBTRACT", "MULTIPLY", "DIVIDE")

# Statement-kind tags for the corpus (R10.6). COVERED and COVERED_INTRINSIC are
# the two kinds that go Native with the flag on; the rest are the exclusion kinds
# the audit must keep on the Decimal_Path. Note the two intrinsic kinds are the
# revised-spec split: COVERED_INTRINSIC is FUNCTION EXP, which the patch lowers
# to a native libm call (R10.10); INTRINSIC is a NON-covered intrinsic,
# FUNCTION LOG, which stays decimal (R10.9).
COVERED = "covered"
ROUNDED = "rounded"
SIZE_ERROR = "size_error"
REFMOD = "refmod"
NON_ELIGIBLE = "non_eligible"
EXPONENT = "exponent"
COVERED_INTRINSIC = "covered_intrinsic"
INTRINSIC = "intrinsic"

# Every exclusion kind the corpus must exercise (R10.6), plus the two covered
# kinds (a Covered_Statement and a Covered_Intrinsic). check_corpus_coverage
# asserts the corpus contains at least one of each.
REQUIRED_KINDS = frozenset(
    {
        COVERED,
        ROUNDED,
        SIZE_ERROR,
        REFMOD,
        NON_ELIGIBLE,
        EXPONENT,
        COVERED_INTRINSIC,
        INTRINSIC,
    }
)

# The expected flag-ON path for each kind: a Covered_Statement and a
# Covered_Intrinsic (FUNCTION EXP) go Native, every exclusion — including the
# non-covered intrinsic FUNCTION LOG — stays Decimal. Task 7.3 asserts the native
# kinds land on native; task 7.4 asserts every decimal kind lands on decimal.
EXPECTED_ON_PATH = {
    COVERED: "native",
    ROUNDED: "decimal",
    SIZE_ERROR: "decimal",
    REFMOD: "decimal",
    NON_ELIGIBLE: "decimal",
    EXPONENT: "decimal",
    COVERED_INTRINSIC: "native",
    INTRINSIC: "decimal",
}


# --- generated-C classification ----------------------------------------------

# A per-statement provenance comment, e.g.
#   /* Line: 11        : COMPUTE            : probe.cob */
# Capture the source line number and the verb (everything up to the next " :").
_LINE_RE = re.compile(r"/\* Line: (\d+)\s+: (.*)")
# An inline native float store: `  *(double *)(...` or `  *(float *)(...`.
_NATIVE_STORE_RE = re.compile(r"^\s*\*\((?:double|float) \*\)\(")
# A bare C-library transcendental call for a Covered_Intrinsic
# (FUNCTION EXP/SQRT/SIN/COS -> exp/sqrt/sin/cos). The leading guard
# `(?<![A-Za-z0-9_])` requires the name not be the tail of a longer identifier,
# so `cob_intr_exp(` (the decimal intrinsic runtime) does NOT match as a native
# libm call — the "_"/identifier-prefix issue the task 2.x shell probe handled.
_NATIVE_CALL_RE = re.compile(r"(?<![A-Za-z0-9_])(?:exp|sqrt|sin|cos)\s*\(")


@dataclass
class StatementClass:
    """One classified statement region of the generated C.

    ``verb`` is the COBOL verb from the Line comment (a comparison is ``IF``);
    ``path`` is ``"native"``, ``"decimal"``, or ``"ambiguous(...)"`` when the
    markers disagree (which never happens for a correctly lowered statement and
    is reported as a failure by the callers).
    """

    line: int
    verb: str
    path: str


def _region_path(
    verb: str,
    *,
    dec: bool,
    intr: bool,
    cmp: bool,
    natstore: bool,
    natcall: bool,
    nattern: bool,
) -> str | None:
    """Classify one region's markers, or return None if the verb is not classified.

    A region is **decimal** when it carries any GMP runtime call — ``cob_decimal_*``
    (``dec``) or the decimal intrinsic ``cob_intr_*`` (``intr``) for an arithmetic
    verb, ``cob_cmp`` (``cmp``) for a comparison. It is **native** when it carries
    the inline ``double``/``float`` store (``natstore``) — or, for a
    Covered_Intrinsic, the bare libm call (``natcall``) — and none of those
    runtime calls. Markers that disagree (both a runtime call and a native marker,
    or neither) yield an ``ambiguous(...)`` label the callers treat as a failure.
    """
    if verb in COVERED_VERBS:
        runtime = dec or intr
        native = natstore or natcall
        if native and not runtime:
            return "native"
        if runtime and not native:
            return "decimal"
        return (
            f"ambiguous(dec={int(dec)},intr={int(intr)},"
            f"natstore={int(natstore)},natcall={int(natcall)})"
        )
    if verb == "IF":
        if nattern and not cmp:
            return "native"
        if cmp and not nattern:
            return "decimal"
        return f"ambiguous(cmp={int(cmp)},nattern={int(nattern)})"
    return None


def classify_statements(c_text: str) -> list[StatementClass]:
    """Label each covered-verb / IF region of generated C as native or decimal.

    Walks the generated C from each ``/* Line: N : VERB : file */`` comment to
    the next, recording whether that region contains the decimal markers
    (``cob_decimal_*`` / ``cob_intr_*`` / ``cob_cmp``) or the native markers (an
    inline ``double``/``float`` store, a bare ``exp``/``sqrt``/``sin``/``cos``
    libm call, or the ``? -1 :`` comparison ternary). Only COVERED_VERBS and
    ``IF`` regions yield a record; this is the single scanner tasks 7.3 and 7.4
    use to confirm covered/excluded statements took the right path with the flag
    on.
    """
    results: list[StatementClass] = []
    line_no = 0
    verb = ""
    in_region = False
    dec = intr = cmp = natstore = natcall = nattern = False

    def flush() -> None:
        if not in_region:
            return
        path = _region_path(
            verb,
            dec=dec,
            intr=intr,
            cmp=cmp,
            natstore=natstore,
            natcall=natcall,
            nattern=nattern,
        )
        if path is not None:
            results.append(StatementClass(line=line_no, verb=verb, path=path))

    for raw in c_text.splitlines():
        m = _LINE_RE.search(raw)
        if m:
            flush()
            line_no = int(m.group(1))
            verb = re.split(r"\s+:", m.group(2), maxsplit=1)[0].strip()
            in_region = True
            dec = intr = cmp = natstore = natcall = nattern = False
            continue
        if not in_region:
            continue
        if "cob_decimal_" in raw:
            dec = True
        if "cob_intr_" in raw:
            intr = True
        if "cob_cmp" in raw:
            cmp = True
        if _NATIVE_STORE_RE.match(raw):
            natstore = True
        if _NATIVE_CALL_RE.search(raw):
            natcall = True
        if "? -1 :" in raw:
            nattern = True
    flush()
    return results


# --- provenance masking -------------------------------------------------------

# Exactly the three non-code comment lines that legitimately differ between two
# separately built compilers (design "Generated-C provenance lines"): the
# generation timestamp (pinned by SOURCE_DATE_EPOCH but masked belt-and-braces),
# each compiler's own build date, and the compile-command path in argv. Anchored
# at line start so no line of translated code can match by accident.
_MASK_RULES = (
    (re.compile(r"^/\* Generated at .*"), "/* Generated at MASKED */"),
    (re.compile(r"^/\* GnuCOBOL build date .*"), "/* GnuCOBOL build date MASKED */"),
    (re.compile(r"^/\* Compile command .*"), "/* Compile command MASKED */"),
)


def mask_provenance(text: str) -> str:
    """Replace exactly the three provenance comment lines; leave all else intact."""
    out: list[str] = []
    for line in text.splitlines():
        for rule, repl in _MASK_RULES:
            if rule.match(line):
                line = repl
                break
        out.append(line)
    return "\n".join(out)


# --- the corpus ---------------------------------------------------------------


@dataclass(frozen=True)
class CorpusProgram:
    """One Codegen_Audit corpus program and its statement kind.

    ``kind`` is one of the module's kind tags; ``expected_on_path`` is the path
    the statement of interest must take with the flag ON (native for COVERED,
    decimal for every exclusion), which tasks 7.3/7.4 assert.
    """

    name: str
    kind: str
    source: str

    @property
    def expected_on_path(self) -> str:
        return EXPECTED_ON_PATH[self.kind]


def _prog(name: str, kind: str, body: str) -> CorpusProgram:
    """Wrap a PROCEDURE body in a minimal free-format program named NAME."""
    header = (
        "       IDENTIFICATION DIVISION.\n"
        f"       PROGRAM-ID. {name}.\n"
        "       DATA DIVISION.\n"
        "       WORKING-STORAGE SECTION.\n"
    )
    return CorpusProgram(name=name, kind=kind, source=header + body)


# At least one program per kind (R10.6). Each program's only covered-verb / IF
# region is its statement of interest; the seeding MOVEs are not classified. The
# sources mirror the proven task 2.5 exclusion probes so the classifications are
# the ones the shell gate already established.
CORPUS: list[CorpusProgram] = [
    # A Covered_Statement: a COMP-2 COMPUTE and a covered numeric comparison,
    # both of which the flag routes onto the Native_Path (R10.7).
    _prog(
        "AUDCOVER",
        COVERED,
        "       01 A COMP-2.\n"
        "       01 B COMP-2.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 3.25 TO A\n"
        "           MOVE 1.5 TO B\n"
        "           COMPUTE R = A * B + 1\n"
        "           IF A < B\n"
        '               DISPLAY "LT"\n'
        "           END-IF\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
    # ROUNDED (R10.2): a rounded COMPUTE stays decimal.
    _prog(
        "AUDROUND",
        ROUNDED,
        "       01 A COMP-2.\n"
        "       01 B COMP-2.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 3.25 TO A\n"
        "           MOVE 1.5 TO B\n"
        "           COMPUTE R ROUNDED = A * B\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
    # ON SIZE ERROR (R10.3): a size-error COMPUTE stays decimal.
    _prog(
        "AUDSIZE",
        SIZE_ERROR,
        "       01 A COMP-2.\n"
        "       01 B COMP-2.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 3.25 TO A\n"
        "           MOVE 1.5 TO B\n"
        "           COMPUTE R = A * B\n"
        '               ON SIZE ERROR DISPLAY "OVER"\n'
        "           END-COMPUTE\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
    # Reference modification of an operand (R10.8). cobc rejects a reference-
    # modified item in arithmetic, so refmod is exercised in a comparison: D-A is
    # a COMP-2 (otherwise eligible), so the full-width refmod `D-A (1:8)` is the
    # only reason the comparison stays on cob_cmp, isolating it from R10.8's
    # non-eligible-operand case.
    _prog(
        "AUDREFMOD",
        REFMOD,
        "       01 D-A COMP-2.\n"
        "       01 D-B COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 3.0 TO D-A\n"
        "           MOVE 3.0 TO D-B\n"
        "           IF D-A (1:8) = D-B\n"
        '               DISPLAY "EQ"\n'
        "           END-IF\n"
        "           STOP RUN.\n",
    ),
    # A non-Eligible_Operand (R10.8): COMP-3 (packed decimal) operands keep the
    # COMPUTE on the decimal path.
    _prog(
        "AUDNELIG",
        NON_ELIGIBLE,
        "       01 A PIC S9(5)V99 COMP-3.\n"
        "       01 B PIC S9(5)V99 COMP-3.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 3.25 TO A\n"
        "           MOVE 1.5 TO B\n"
        "           COMPUTE R = A * B\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
    # Exponentiation (R10.9): the ** operator keeps the COMPUTE on the decimal
    # path even though its operands are otherwise eligible.
    _prog(
        "AUDPOW",
        EXPONENT,
        "       01 A COMP-2.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 3.0 TO A\n"
        "           COMPUTE R = A ** 2\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
    # A Covered_Intrinsic (R10.10): FUNCTION EXP over a COMP-2 argument is lowered
    # to a native libm `exp(...)` call inside an inline double store — no
    # cob_intr_*/cob_decimal_* call — so the COMPUTE goes on the Native_Path.
    _prog(
        "AUDFEXP",
        COVERED_INTRINSIC,
        "       01 A COMP-2.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 1.0 TO A\n"
        "           COMPUTE R = FUNCTION EXP (A)\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
    # A non-covered intrinsic (R10.9): FUNCTION LOG is not a Covered_Intrinsic, so
    # even with the flag on the COMPUTE stays on the decimal path, lowering to
    # cob_intr_log feeding cob_decimal_*.
    _prog(
        "AUDFLOG",
        INTRINSIC,
        "       01 A COMP-2.\n"
        "       01 R COMP-2.\n"
        "       PROCEDURE DIVISION.\n"
        "           MOVE 1.0 TO A\n"
        "           COMPUTE R = FUNCTION LOG (A)\n"
        "           DISPLAY R\n"
        "           STOP RUN.\n",
    ),
]


def corpus_by_name() -> dict[str, CorpusProgram]:
    """The corpus indexed by program name (used by the sampled property)."""
    return {p.name: p for p in CORPUS}


def covered_programs() -> list[CorpusProgram]:
    """The corpus programs that must go on the Native_Path with the flag on.

    Both the Covered_Statement (arithmetic/comparison) and the Covered_Intrinsic
    (FUNCTION EXP) kinds, i.e. every program whose expected flag-ON path is
    native. Task 7.3 drives its flag-ON native-path check over exactly these
    (R10.7 for the Covered_Statement, R10.10 for the Covered_Intrinsic); task 7.4
    drives its decimal-path check over the complement (``excluded_programs``).
    """
    return [p for p in CORPUS if p.expected_on_path == "native"]


def excluded_programs() -> list[CorpusProgram]:
    """The corpus programs whose statement of interest stays on the Decimal_Path.

    The complement of ``covered_programs``: one program per exclusion kind
    (ROUNDED, ON SIZE ERROR, reference modification, a non-Eligible_Operand, **
    exponentiation, and the non-covered intrinsic FUNCTION LOG). Task 7.4 drives
    its flag-ON decimal-path check over exactly these, asserting each stays on the
    Decimal_Path (R10.2, R10.3, R10.8, R10.9).
    """
    return [p for p in CORPUS if p.expected_on_path == "decimal"]


def missing_required_kinds() -> set[str]:
    """Return any REQUIRED_KINDS absent from the corpus (R10.6); empty when complete."""
    return set(REQUIRED_KINDS) - {p.kind for p in CORPUS}


def compilers_present() -> tuple[bool, str]:
    """Report whether both compilers the audit needs are built, with guidance."""
    if not PATCHED_COBC.exists():
        return False, (
            f"the Patched_Compiler is missing at {PATCHED_COBC}; "
            f"build it first with `make toolchain-dev`"
        )
    if not REFERENCE_COBC.exists():
        return False, (
            f"the Reference_Compiler is missing at {REFERENCE_COBC}; "
            f"build it first with `make toolchain-ref`"
        )
    return True, ""


# --- the audit ----------------------------------------------------------------


@dataclass
class IdentityOutcome:
    """The result of one flag-off byte-identity comparison for a program."""

    ok: bool
    name: str
    message: str
    diff: str = ""


@dataclass
class ClassifyOutcome:
    """The result of translating a program with the flag ON and classifying it."""

    ok: bool
    name: str
    message: str
    statements: list[StatementClass] = field(default_factory=list)


@dataclass
class PathCheckOutcome:
    """The result of checking that a program's flag-ON statements took the expected path.

    Produced by ``CodegenAudit.path_check_flag_on``. ``ok`` is true only when the
    program translated and every classified statement region landed on the path
    the program's kind expects (native for a Covered_Statement, decimal for an
    exclusion). On a mismatch ``message`` names the offending statement (R10.4).
    """

    ok: bool
    name: str
    message: str


class CodegenAudit:
    """Translates corpus programs with the two compilers and compares / classifies.

    Each (program, compiler, flag) translation is cached, so the flag-off sweep,
    the sampled Property-4 driver, and the task 7.3/7.4 flag-on classifiers each
    translate a given program at most once per profile. Separate per-variant
    subdirectories share the fixed output basename ``audit.c`` so the auxiliary
    header names cobc emits (``audit.c.h`` / ``audit.c.l.h``, included by
    basename) are identical across compilers and never cause a spurious diff.
    """

    def __init__(
        self,
        workdir: str | Path,
        *,
        patched_cobc: Path = PATCHED_COBC,
        reference_cobc: Path = REFERENCE_COBC,
    ) -> None:
        self.workdir = Path(workdir)
        self.patched_cobc = patched_cobc
        self.reference_cobc = reference_cobc
        self._cache: dict[tuple[str, str, bool], tuple[bool, str]] = {}

    def _translate(
        self, program: CorpusProgram, *, cobc: Path, flag_on: bool, variant: str
    ) -> tuple[bool, str]:
        """Translate PROGRAM to C with COBC (flag on/off); return (ok, text_or_log).

        Cached by (program, variant, flag). ``cobc -C`` writes auxiliary headers
        named after the -o basename and #includes them by basename, so a fixed
        ``audit.c`` basename in a per-variant subdir keeps those includes
        identical across compilers; the source filename ``NAME.cob`` is also the
        same for both, so the only differences fall on the masked provenance
        lines.
        """
        key = (program.name, variant, flag_on)
        cached = self._cache.get(key)
        if cached is not None:
            return cached

        d = self.workdir / variant / program.name
        d.mkdir(parents=True, exist_ok=True)
        src = d / f"{program.name}.cob"
        src.write_text(program.source)

        cmd = [str(cobc), "-C", "-free"]
        if flag_on:
            cmd.append("-fnative-float")
        cmd += ["-o", "audit.c", f"{program.name}.cob"]

        env = dict(os.environ)
        env["SOURCE_DATE_EPOCH"] = SOURCE_DATE_EPOCH
        proc = subprocess.run(  # noqa: S603  - fixed argv, no shell
            cmd,
            cwd=d,
            env=env,
            capture_output=True,
            text=True,
        )
        out = d / "audit.c"
        if proc.returncode != 0 or not out.exists():
            result = (False, (proc.stdout + proc.stderr).strip())
        else:
            result = (True, out.read_text())
        self._cache[key] = result
        return result

    def flag_off_identity(self, program: CorpusProgram) -> IdentityOutcome:
        """Flag-OFF patched vs reference generated C, masked, byte-for-byte (R10.1).

        Translates PROGRAM with the flag-OFF Patched_Compiler and the
        Reference_Compiler, masks the three provenance comment lines, and
        requires the results to be identical. On a difference the outcome carries
        a short unified diff naming the program (R10.5 reporting).
        """
        p_ok, p_text = self._translate(
            program, cobc=self.patched_cobc, flag_on=False, variant="off-patched"
        )
        if not p_ok:
            return IdentityOutcome(
                ok=False,
                name=program.name,
                message=f"flag-off patched cobc -C failed to translate {program.name}:\n{p_text}",
            )
        r_ok, r_text = self._translate(
            program, cobc=self.reference_cobc, flag_on=False, variant="off-ref"
        )
        if not r_ok:
            return IdentityOutcome(
                ok=False,
                name=program.name,
                message=f"reference cobc -C failed to translate {program.name}:\n{r_text}",
            )

        patched_masked = mask_provenance(p_text)
        reference_masked = mask_provenance(r_text)
        if patched_masked == reference_masked:
            return IdentityOutcome(
                ok=True,
                name=program.name,
                message="generated C byte-identical (0 differing bytes after masking provenance)",
            )
        diff = "\n".join(
            difflib.unified_diff(
                reference_masked.splitlines(),
                patched_masked.splitlines(),
                fromfile="reference",
                tofile="patched",
                lineterm="",
            )
        )
        return IdentityOutcome(
            ok=False,
            name=program.name,
            message=f"generated C differs beyond the 3 provenance lines for {program.name}",
            diff=diff[:4000],
        )

    def classify_flag_on(self, program: CorpusProgram) -> ClassifyOutcome:
        """Translate PROGRAM with the flag ON and classify its statements.

        The extension point for tasks 7.3 (covered -> native, R10.7) and 7.4
        (excluded -> decimal, R10.2/10.3/10.8/10.9): it returns the per-statement
        native/decimal classification so a caller can assert every classified
        region equals ``program.expected_on_path``. Not exercised by task 7.2's
        gate, which is the flag-off identity sweep only.
        """
        ok, text = self._translate(
            program, cobc=self.patched_cobc, flag_on=True, variant="on-patched"
        )
        if not ok:
            return ClassifyOutcome(
                ok=False,
                name=program.name,
                message=f"flag-on patched cobc -C failed to translate {program.name}:\n{text}",
            )
        return ClassifyOutcome(
            ok=True,
            name=program.name,
            message="translated with -fnative-float",
            statements=classify_statements(text),
        )

    def path_check_flag_on(self, program: CorpusProgram) -> PathCheckOutcome:
        """With the flag ON, require every classified statement to take PROGRAM's expected path.

        Task 7.3 uses this over the Covered_Statement programs to confirm each
        went Native (R10.7); the same method serves task 7.4 over the exclusion
        programs (expected Decimal). On a translation failure, an empty region
        set, or any region whose path differs from ``program.expected_on_path``
        (including an ``ambiguous(...)`` label where the markers disagree), the
        outcome is a failure naming the offending statement, which the caller
        turns into a non-zero exit (R10.4).
        """
        classified = self.classify_flag_on(program)
        if not classified.ok:
            return PathCheckOutcome(ok=False, name=program.name, message=classified.message)

        expected = program.expected_on_path
        if not classified.statements:
            return PathCheckOutcome(
                ok=False,
                name=program.name,
                message=(
                    f"{program.name} ({program.kind}): no classified "
                    f"statement found; expected a {expected}-path statement (R10.4)"
                ),
            )
        offenders = [s for s in classified.statements if s.path != expected]
        if offenders:
            detail = "; ".join(f"line {s.line} {s.verb} took the {s.path} path" for s in offenders)
            return PathCheckOutcome(
                ok=False,
                name=program.name,
                message=(
                    f"{program.name} ({program.kind}): expected every statement "
                    f"on the {expected} path, but {detail} (R10.4)"
                ),
            )
        summary = ", ".join(f"line {s.line} {s.verb}" for s in classified.statements)
        return PathCheckOutcome(
            ok=True,
            name=program.name,
            message=f"every statement on the {expected} path ({summary})",
        )


# --- CLI (debugging / documentation; the gate drives the module directly) -----


def main(argv: list[str] | None = None) -> int:
    """Classify a source, or run the flag-off identity check, for one program.

    A convenience entry point for inspecting one program; the gate drives the
    ``CodegenAudit`` object from ``tests/python/test_native_codegen.py`` instead.
    """
    parser = argparse.ArgumentParser(description="Codegen_Audit for -fnative-float")
    parser.add_argument("source", help="path to a COBOL program to translate")
    parser.add_argument(
        "--mode",
        choices=("classify-on", "classify-off", "identity"),
        default="classify-on",
        help="classify the flag-on/off generated C, or run the flag-off identity check",
    )
    args = parser.parse_args(argv)

    source_path = Path(args.source)
    program = CorpusProgram(
        name=source_path.stem.upper(),
        kind=COVERED,
        source=source_path.read_text(),
    )

    import tempfile

    with tempfile.TemporaryDirectory(prefix="native-codegen-cli-") as tmp:
        auditor = CodegenAudit(Path(tmp))
        if args.mode == "identity":
            outcome = auditor.flag_off_identity(program)
            print(f"NATIVE-CODEGEN: {'PASS' if outcome.ok else 'FAIL'}: {outcome.message}")
            if outcome.diff:
                print(outcome.diff)
            return 0 if outcome.ok else 1
        flag_on = args.mode == "classify-on"
        ok, text = auditor._translate(
            program,
            cobc=auditor.patched_cobc,
            flag_on=flag_on,
            variant="cli",
        )
        if not ok:
            print(f"NATIVE-CODEGEN: FAIL: translation failed:\n{text}")
            return 1
        for stmt in classify_statements(text):
            print(f"  line {stmt.line}: {stmt.verb}: {stmt.path}")
        return 0


if __name__ == "__main__":
    sys.exit(main())
