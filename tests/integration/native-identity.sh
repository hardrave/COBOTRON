#!/usr/bin/env bash
# Flag-off byte-identity gate for the -fnative-float cobc patch (M7b task 3.1,
# Requirements 6.1, 6.2, 6.3, 10.1; design "The flag-off invariance is
# structural", Property 4).
#
# Every edit the native-float patch makes to typeck.c and codegen.c sits behind
# a guard `if (cb_flag_native_float && ...) { native } else { stock }`. With the
# flag absent the else branch runs the stock code verbatim, so the patched
# compiler's generated C must be byte-for-byte what a pristine 3.2 compiler
# emits. This gate proves that: for each corpus program it translates the source
# to C (no assemble, no link) with
#   - the flag-OFF Patched_Compiler  build/toolchain/bin/cobc      (make toolchain-dev)
#   - the pristine Reference_Compiler build/toolchain-ref/bin/cobc (make toolchain-ref)
# and requires the two generated .c files to be identical, zero differing bytes,
# once exactly three non-code provenance comment lines are masked.
#
# The corpus (design: "a covered-statement program, an excluded-statement
# program, and the runtime hot files"):
#   covered.cob    a Covered_Statement program (COMP-2 COMPUTE + numeric IF)
#   excluded.cob   an excluded-statement program (ROUNDED, FUNCTION EXP)
#   cobol/rmsnorm.cob  cobol/rope.cob  cobol/ffn.cob   the real float hot files
#
# Why exactly three lines are masked, and nothing else:
#   cobc stamps the generated C with a provenance header. Three of those comment
#   lines legitimately differ between two separately built compilers and have
#   nothing to do with the translated code:
#     /* Generated at ...        */  the generation wall-clock
#     /* GnuCOBOL build date ...  */  each compiler's own build time
#     /* Compile command ...      */  the cobc path and -o path in argv
#   The generation timestamp also feeds three non-comment #defines
#   (COB_MODULE_FORMATTED_DATE / _DATE / _TIME). Exporting a fixed
#   SOURCE_DATE_EPOCH pins all of those to the same values for both compilers, so
#   only the two comment lines that encode each compiler's own identity (build
#   date, compile command) still vary; we mask all three comment lines and leave
#   every other byte of translated code to match exactly.
#
# Compiler note (the maintainer does not read COBOL/compiler internals):
#   `cobc -C` writes auxiliary header files named after the -o output basename
#   (e.g. `-o x.c` emits `x.c.h` / `x.c.l.h`) and `#include`s them in the .c, so
#   the output basename leaks into the compared code. Both compilers are
#   therefore given the SAME output basename in separate directories (work/p vs
#   work/r); the differing directory shows up only inside the masked "Compile
#   command" line.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

PATCHED="$ROOT/build/toolchain/bin/cobc"
REF="$ROOT/build/toolchain-ref/bin/cobc"

# Fixed generation epoch so "Generated at" and the derived COB_MODULE_* defines
# are identical for both compilers (2023-11-14T22:13:20Z, an arbitrary pin).
export SOURCE_DATE_EPOCH=1700000000

FAILURES=0
CASES=0
CASE=""

fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
}

# Both compilers must be present (git-ignored under build/). Fail clearly rather
# than silently skip the comparison.
if [ ! -x "$PATCHED" ]; then
    echo "FAIL: patched compiler not found at build/toolchain/bin/cobc"
    echo "      build it first with: make toolchain-dev"
    echo "NATIVE-IDENTITY TESTS: FAILED"
    exit 1
fi
if [ ! -x "$REF" ]; then
    echo "FAIL: reference compiler not found at build/toolchain-ref/bin/cobc"
    echo "      build it first with: make toolchain-ref"
    echo "NATIVE-IDENTITY TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/p" "$WORK/r"

# Mask exactly the three provenance comment lines, anchored at line start so no
# line of translated code can match by accident.
mask() {
    sed -E \
        -e 's#^/\* Generated at .*#/* Generated at MASKED */#' \
        -e 's#^/\* GnuCOBOL build date .*#/* GnuCOBOL build date MASKED */#' \
        -e 's#^/\* Compile command .*#/* Compile command MASKED */#' \
        "$1"
}

# compare_identity LABEL INPUT [extra cobc flags...]
# Translate INPUT with the flag-off patched compiler and the reference compiler
# (same options, same output basename in separate dirs), mask the three
# provenance lines, and require zero differing bytes.
compare_identity() {
    local label="$1" input="$2"
    shift 2
    local base po ro pmask rmask
    base="$(basename "$input" .cob).c"
    po="$WORK/p/$base"
    ro="$WORK/r/$base"

    if ! "$PATCHED" -C -free "$@" -o "$po" "$input" > "$WORK/p.log" 2>&1; then
        fail "flag-off patched cobc -C failed to translate $label"
        sed 's/^/    /' "$WORK/p.log"
        return
    fi
    if ! "$REF" -C -free "$@" -o "$ro" "$input" > "$WORK/r.log" 2>&1; then
        fail "reference cobc -C failed to translate $label"
        sed 's/^/    /' "$WORK/r.log"
        return
    fi

    pmask="$WORK/p.masked"
    rmask="$WORK/r.masked"
    mask "$po" > "$pmask"
    mask "$ro" > "$rmask"

    if cmp -s "$pmask" "$rmask"; then
        echo "ok [$label]: generated C byte-identical (0 differing bytes after masking 3 provenance lines)"
    else
        fail "generated C differs beyond the 3 provenance lines for $label"
        # Show the first differing lines to diagnose (never to loosen the check).
        diff -u "$rmask" "$pmask" | sed 's/^/    /' | head -40
    fi
}

# =============================================================== the corpus

# 1. A covered-statement program: a COMP-2 COMPUTE and a numeric IF that the
#    flag WOULD route onto the native path when it is on. With the flag off both
#    compilers must emit identical decimal-path C.
printf '%s\n' '       IDENTIFICATION DIVISION.
       PROGRAM-ID. COVERED.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 B COMP-2.
       01 R COMP-2.
       01 S COMP-1.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R = A * B + 1
           ADD A TO B
           MOVE R TO S
           IF A < B
               DISPLAY "LT"
           END-IF
           DISPLAY R
           STOP RUN.' > "$WORK/covered.cob"

# 2. An excluded-statement program: ROUNDED and an intrinsic, which stay on the
#    decimal path even with the flag on. Flag off, both compilers must match.
printf '%s\n' '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXCLUDED.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 B COMP-2.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R ROUNDED = A * B
           COMPUTE R = FUNCTION EXP (A)
           COMPUTE R = A ** 2
           DISPLAY R
           STOP RUN.' > "$WORK/excluded.cob"

# =============================================================== the checks

new_case "covered-statement program"
compare_identity "covered.cob" "$WORK/covered.cob"

new_case "excluded-statement program"
compare_identity "excluded.cob" "$WORK/excluded.cob"

# The three runtime hot files, translated exactly as production does
# (free-format, static calls, copybook include path).
for hot in rmsnorm rope ffn; do
    new_case "runtime hot file cobol/$hot.cob"
    compare_identity "cobol/$hot.cob" "cobol/$hot.cob" -fstatic-call -I cobol/copy
done

# ----------------------------------------------------------------- result
echo "NATIVE-IDENTITY: $CASES programs, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "NATIVE-IDENTITY TESTS: FAILED"
    exit 1
fi
echo "NATIVE-IDENTITY: all programs byte-identical"
exit 0
