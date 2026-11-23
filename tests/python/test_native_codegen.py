"""Codegen_Audit property driver for the M7b -fnative-float patch (tasks 7.2-7.4).

Drives the shared harness in tools/native_codegen_audit.py.

Task 7.2 implements Property 4, the flag-OFF byte-for-byte identity sweep: for
every program in the audit corpus, the C the patched compiler emits with
-fnative-float ABSENT must be byte-for-byte what the pristine reference compiler
emits, once the three non-code provenance comment lines are masked (R6.1, R6.2,
R6.3, R10.1, R10.5).

Task 7.3 adds Property 2, the flag-ON covered-statement native-path check: for
every program whose statement must go native — the Covered_Statement and the
Covered_Intrinsic FUNCTION EXP — translating with -fnative-float must put every
classified statement region on the Native_Path (inline double/float, no
cob_decimal_*; for FUNCTION EXP a bare libm exp() call with no cob_intr_*), and a
covered statement that went decimal fails the gate naming the offending statement
(R10.4, R10.7, R10.10).

Task 7.4 adds Property 3, the flag-ON excluded-statement decimal-path check: for
every excluded program in the corpus (ROUNDED R10.2, ON SIZE ERROR R10.3, operand
reference modification and a non-Eligible_Operand R10.8, ** and the non-covered
intrinsic FUNCTION LOG R10.9), translating with -fnative-float must keep every
classified statement region on the Decimal_Path (a cob_decimal_* / cob_intr_ /
cob_cmp runtime call), and an excluded statement that went native fails the gate
naming the offending statement (R10.4). Together, 7.2's flag-off sweep, 7.3's
covered->native check, and 7.4's excluded->decimal check complete the
Codegen_Audit; all three run and must pass together.

Two layers cover each claim. ``sweep_corpus`` / ``sweep_covered_native`` /
``sweep_excluded_decimal`` iterate the relevant corpus programs explicitly, so
the gate passes only when every one holds (R10.5). The Hypothesis properties then
frame the "for all" statement with sampled corpus programs; the translations are
cached in the harness, so the sampled properties are fast dict lookups after the
sweeps translated each program once. ``check_corpus_coverage`` asserts the corpus
has at least one program of every required kind (R10.6).

Run through `make test-native-codegen` (COBOTRON_PBT defaults to fast); never by
calling python directly.
"""

from __future__ import annotations

import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import native_codegen_audit as audit

REPO_ROOT = Path(__file__).resolve().parents[2]


def check_corpus_coverage(run: Run) -> None:
    """R10.6: the corpus has at least one program of every required kind."""
    missing = audit.missing_required_kinds()
    run.check(
        not missing,
        f"corpus is missing required statement kinds (R10.6): {sorted(missing)}",
    )


def sweep_corpus(run: Run, auditor: audit.CodegenAudit) -> None:
    """R10.1/R10.5: every corpus program's flag-off C is byte-identical to the reference's."""
    for program in audit.CORPUS:
        outcome = auditor.flag_off_identity(program)
        message = f"flag-off identity [{program.name}] ({program.kind}): {outcome.message}"
        if outcome.diff:
            message += "\n" + outcome.diff
        run.check(outcome.ok, message)


def property_4_flag_off_identity(run: Run, auditor: audit.CodegenAudit) -> bool:
    """With the flag off, generated C is byte-for-byte the reference's (Property 4)."""
    title = "Property 4: with the flag off, generated C is byte-for-byte the reference's"
    names = sorted(audit.corpus_by_name())

    # Feature: m7-native-float-compiler, Property 4:
    # with the flag off, the patched compiler's generated C is byte-for-byte the
    # reference compiler's for every source both accept (3 provenance lines masked)
    # **Validates: Requirements 6.1, 6.2, 6.3, 7.3, 10.1**
    @PBT
    @given(name=st.sampled_from(names))
    def prop(name: str) -> None:
        outcome = auditor.flag_off_identity(audit.corpus_by_name()[name])
        message = f"{name}: {outcome.message}"
        if outcome.diff:
            message += "\n" + outcome.diff
        assert outcome.ok, message

    return run.property(prop, title)


def sweep_covered_native(run: Run, auditor: audit.CodegenAudit) -> None:
    """R10.7/R10.4: every Covered_Statement program compiles to the Native_Path with the flag on."""
    covered = audit.covered_programs()
    run.check(
        bool(covered),
        "corpus has no Covered_Statement program for the flag-on native-path check (R10.6)",
    )
    for program in covered:
        outcome = auditor.path_check_flag_on(program)
        run.check(
            outcome.ok,
            f"flag-on covered->native [{program.name}] ({program.kind}): {outcome.message}",
        )


def property_2_covered_native(run: Run, auditor: audit.CodegenAudit) -> bool:
    """Covered statements compile to the native path with the flag on (Property 2)."""
    title = "Property 2: covered statements compile to the native path"
    names = sorted(p.name for p in audit.covered_programs())

    # Feature: m7-native-float-compiler, Property 2:
    # for every program whose statement must go native — a Covered_Statement and
    # the Covered_Intrinsic FUNCTION EXP — the patched compiler with -fnative-float
    # puts the statement on the Native_Path (inline double/float, no cob_decimal_*;
    # for FUNCTION EXP a bare libm exp() with no cob_intr_*); a covered statement
    # that went decimal fails naming the offending statement (R10.4)
    # **Validates: Requirements 4.2, 4.3, 4.4, 4.9, 10.7, 10.10**
    @PBT
    @given(name=st.sampled_from(names))
    def prop(name: str) -> None:
        outcome = auditor.path_check_flag_on(audit.corpus_by_name()[name])
        assert outcome.ok, f"{name}: {outcome.message}"

    return run.property(prop, title)


def sweep_excluded_decimal(run: Run, auditor: audit.CodegenAudit) -> None:
    """R10.2/10.3/10.8/10.9/R10.4: every excluded program stays decimal with the flag on."""
    excluded = audit.excluded_programs()
    run.check(
        bool(excluded),
        "corpus has no excluded-statement program for the flag-on decimal-path check (R10.6)",
    )
    for program in excluded:
        outcome = auditor.path_check_flag_on(program)
        run.check(
            outcome.ok,
            f"flag-on excluded->decimal [{program.name}] ({program.kind}): {outcome.message}",
        )


def property_3_excluded_decimal(run: Run, auditor: audit.CodegenAudit) -> bool:
    """Excluded statements stay on the decimal path with the flag on (Property 3)."""
    title = "Property 3: excluded statements stay on the decimal path"
    names = sorted(p.name for p in audit.excluded_programs())

    # Feature: m7-native-float-compiler, Property 3:
    # for every excluded program (ROUNDED, ON SIZE ERROR, operand reference
    # modification, a non-Eligible_Operand, ** exponentiation, and the non-covered
    # intrinsic FUNCTION LOG), the patched compiler with -fnative-float keeps the
    # statement on the Decimal_Path (a cob_decimal_* / cob_intr_ / cob_cmp runtime
    # call); an excluded statement that went native fails naming the offending
    # statement (R10.4)
    # **Validates: Requirements 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 10.2, 10.3, 10.8, 10.9**
    @PBT
    @given(name=st.sampled_from(names))
    def prop(name: str) -> None:
        outcome = auditor.path_check_flag_on(audit.corpus_by_name()[name])
        assert outcome.ok, f"{name}: {outcome.message}"

    return run.property(prop, title)


def main() -> None:
    run = Run()
    check_corpus_coverage(run)

    present, why = audit.compilers_present()
    if not run.check(present, f"codegen audit cannot run: {why}"):
        run.finish(driver_name(__file__))

    with tempfile.TemporaryDirectory(prefix="native-codegen-", dir=REPO_ROOT / "build") as tmp:
        auditor = audit.CodegenAudit(Path(tmp))
        # Task 7.2: flag-off byte identity (Property 4).
        sweep_corpus(run, auditor)
        property_4_flag_off_identity(run, auditor)
        # Task 7.3: flag-on covered statements take the native path (Property 2).
        sweep_covered_native(run, auditor)
        property_2_covered_native(run, auditor)
        # Task 7.4: flag-on excluded statements stay on the decimal path (Property 3).
        sweep_excluded_decimal(run, auditor)
        property_3_excluded_decimal(run, auditor)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
