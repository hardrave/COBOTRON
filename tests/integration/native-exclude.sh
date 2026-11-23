#!/usr/bin/env bash
# Exclusion gate for the -fnative-float cobc patch (M7b task 2.5,
# Requirements 5.1-5.6; design "2. Eligibility predicate", Property 3).
#
# With -fnative-float on, a statement that carries ANY exclusion must keep the
# stock Decimal_Path, never the Native_Path. This gate puts one probe per
# exclusion kind through `cobc -C -fnative-float` and asserts the statement of
# interest lowered to the decimal runtime, keyed off the per-statement
# `/* Line: N : STMT : file */` comment cobc emits:
#
#   R5.1 ROUNDED          COMPUTE R ROUNDED = A * B        (COMP-2)
#   R5.2 ON SIZE ERROR    COMPUTE R = A * B ON SIZE ERROR  (COMP-2)
#   R5.3 reference mod    IF D-A (1:8) = D-B               (COMP-2 operand refmod)
#   R5.4 non-eligible     COMPUTE R = A * B                (COMP-3 operands)
#                         COMPUTE R = A * B                (DISPLAY numeric operands)
#   R5.5 exponentiation   COMPUTE R = A ** 2               (COMP-2)
#   R5.6 intrinsic        COMPUTE R = FUNCTION LOG (A)      (COMP-2, non-covered)
#
# R5.6 uses FUNCTION LOG, a genuinely non-covered intrinsic. FUNCTION EXP,
# SQRT, SIN and COS are the four Covered_Intrinsics; task 2.6 lowers them onto
# the Native_Path, so they must NOT appear in this exclusion corpus. LOG is not
# a Covered_Intrinsic and keeps the Decimal_Path (cob_intr_log feeding a
# cob_decimal_set_field). (At this task the eligibility predicate still excludes
# every intrinsic, so LOG stays decimal; task 2.6 makes only EXP/SQRT/SIN/COS
# native, never LOG.)
#
# How each path is recognised in the generated C:
#   Decimal arithmetic : a cob_decimal_* GMP call (cob_decimal_set_field /
#                        _mul / _pow / _get_field, including the cob_intr_*
#                        intrinsic feeding a cob_decimal_set_field).
#   Decimal comparison : a cob_cmp runtime call (the stock numeric-compare
#                        lowering; the native comparison path never emits it).
#   Native arithmetic  : an inline `*(double *)(...) = ...` / `*(float *)(...) =
#                        ...` store with no cob_decimal_* call.
#   Native comparison  : the `? -1 :` sign-of-(left-right) ternary the "$k"
#                        funcall emits, with no cob_cmp.
# An excluded statement must show the decimal marker and none of the native
# markers.
#
# Reference modification is testable only in a comparison: `cobc` rejects a
# reference-modified item in arithmetic ("not numeric"), so R5.3 is exercised
# with `IF D-A (1:8) = D-B` over COMP-2 fields -- D-A is otherwise an
# Eligible_Operand, so the refmod is the sole reason the comparison stays on
# cob_cmp, isolating R5.3 from the non-eligible-operand case R5.4.
#
# Meaningfulness control: one covered COMPUTE on COMP-2 must go native with the
# flag on. If the flag were inert, every probe would "stay decimal" vacuously;
# the control's native lowering proves -fnative-float is active and does route
# covered statements onto the Native_Path, so the decimal assertions carry
# weight.
#
# Compiler note: `cobc` lowers a COMPUTE over COMP-2 to a chain of GMP
# arbitrary-precision cob_decimal_* calls; a numeric IF lowers to cob_cmp. The
# -fnative-float patch replaces only those for a Covered_Statement, so the
# presence of cob_decimal_* / cob_cmp for a statement is exactly the signature
# that it stayed on the stock decimal path.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
COBC="$ROOT/build/toolchain/bin/cobc"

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

# The patched compiler must be present; it is built by `make toolchain-dev`
# (git-ignored under build/). Fail clearly rather than silently fall back.
if [ ! -x "$COBC" ]; then
    echo "FAIL: patched compiler not found at build/toolchain/bin/cobc"
    echo "      build it first with: make toolchain-dev"
    echo "NATIVE-EXCLUDE TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ----------------------------------------------------------- classify_regions
# Classify each covered-verb (COMPUTE/ADD/SUBTRACT/MULTIPLY/DIVIDE) and IF
# region of the generated C, from its `/* Line: N : STMT : file */` comment to
# the next such comment. Prints one `LINE:VERB:CLASS` record per region, CLASS
# one of native / decimal / ambiguous(...). Seeding MOVEs produce no record
# (MOVE is not a covered verb), so each probe yields exactly its statement(s) of
# interest.
classify_regions() {
    awk '
        /\/\* Line: [0-9]+ +: [A-Z]/ {
            if (inregion) flush()
            s = $0; sub(/.*\/\* Line: /, "", s); ln = s; sub(/[^0-9].*/, "", ln)
            v = $0; sub(/.*\/\* Line: [0-9]+ +: /, "", v); sub(/ +:.*/, "", v)
            inregion = 1; curln = ln; curverb = v
            dec = 0; natstore = 0; cmp = 0; nattern = 0
            next
        }
        {
            if (!inregion) next
            if (index($0, "cob_decimal_")) dec = 1
            if (index($0, "cob_cmp")) cmp = 1
            if ($0 ~ /^ *\*\(double \*\)\(/ || $0 ~ /^ *\*\(float \*\)\(/) natstore = 1
            if (index($0, "? -1 :")) nattern = 1
        }
        END { if (inregion) flush() }
        function flush() {
            if (curverb=="COMPUTE"||curverb=="ADD"||curverb=="SUBTRACT"||curverb=="MULTIPLY"||curverb=="DIVIDE") {
                if (natstore && !dec)    print curln ":" curverb ":native"
                else if (dec && !natstore) print curln ":" curverb ":decimal"
                else print curln ":" curverb ":ambiguous(dec=" dec ",natstore=" natstore ")"
            } else if (curverb == "IF") {
                if (nattern && !cmp)     print curln ":IF:native"
                else if (cmp && !nattern) print curln ":IF:decimal"
                else print curln ":IF:ambiguous(cmp=" cmp ",nattern=" nattern ")"
            }
        }
    ' "$1"
}

# translate PROBE with -fnative-float on; on failure, fail the case and return 1
translate() {
    local probe="$1" out="$2"
    if ! "$COBC" -C -free -fnative-float -o "$out" "$probe" > "$out.log" 2>&1; then
        fail "cobc -C -fnative-float failed to translate $(basename "$probe")"
        sed 's/^/    /' "$out.log"
        return 1
    fi
    return 0
}

# assert_all_class WANT PROBE : every covered-verb/IF region must be class WANT.
# Also require at least one such region (so a probe that emitted nothing cannot
# pass vacuously).
assert_all_class() {
    local want="$1" probe="$2"
    local gen="$WORK/$(basename "$probe" .cob).c"
    translate "$probe" "$gen" || return
    local recs; recs="$(classify_regions "$gen")"
    if [ -z "$recs" ]; then
        fail "no covered-statement region found in generated C (probe emitted nothing to classify)"
        return
    fi
    local n=0
    while IFS= read -r rec; do
        n=$((n + 1))
        local cls="${rec##*:}"
        [ "$cls" = "$want" ] || fail "statement [$rec] is on the ${cls} path, want ${want}"
    done <<< "$recs"
    # For exclusion probes (want=decimal) belt-and-braces: no native markers at
    # all anywhere in the file.
    if [ "$want" = "decimal" ]; then
        grep -qE '^ *\*\((double|float) \*\)\(' "$gen" \
            && fail "generated C contains an inline native float store (native leak)"
        grep -qF '? -1 :' "$gen" \
            && fail "generated C contains the native comparison sign ternary (native leak)"
    fi
}

# =============================================================== the probes
mk() { printf '%s\n' "$2" > "$WORK/$1"; }

# R5.1 ROUNDED
mk round.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXROUND.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 B COMP-2.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R ROUNDED = A * B
           DISPLAY R
           STOP RUN.'

# R5.2 ON SIZE ERROR
mk sizeerr.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXSIZE.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 B COMP-2.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R = A * B
               ON SIZE ERROR DISPLAY "OVER"
           END-COMPUTE
           DISPLAY R
           STOP RUN.'

# R5.3 reference modification of an operand (comparison; refmod is rejected in
# arithmetic). D-A is a COMP-2 (otherwise Eligible_Operand), so the full-width
# refmod `D-A (1:8)` is the only reason the comparison stays on cob_cmp.
mk refmod.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXREFMOD.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 D-A COMP-2.
       01 D-B COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.0 TO D-A
           MOVE 3.0 TO D-B
           IF D-A (1:8) = D-B
               DISPLAY "EQ"
           END-IF
           STOP RUN.'

# R5.4 non-eligible operand: COMP-3
mk comp3.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXCOMP3.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A PIC S9(5)V99 COMP-3.
       01 B PIC S9(5)V99 COMP-3.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R = A * B
           DISPLAY R
           STOP RUN.'

# R5.4 non-eligible operand: DISPLAY (USAGE DISPLAY zoned decimal)
mk disp.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXDISP.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A PIC 9(5)V99.
       01 B PIC 9(5)V99.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R = A * B
           DISPLAY R
           STOP RUN.'

# R5.5 exponentiation (**)
mk expon.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXPOW.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.0 TO A
           COMPUTE R = A ** 2
           DISPLAY R
           STOP RUN.'

# R5.6 intrinsic FUNCTION LOG (a non-covered intrinsic: not one of
# EXP/SQRT/SIN/COS, so it keeps the Decimal_Path even once task 2.6 lands).
mk flog.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXFLOG.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 2.0 TO A
           COMPUTE R = FUNCTION LOG (A)
           DISPLAY R
           STOP RUN.'

# Meaningfulness control: a covered COMPUTE on COMP-2 that MUST go native.
mk control.cob '       IDENTIFICATION DIVISION.
       PROGRAM-ID. EXCTL.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 B COMP-2.
       01 R COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R = A * B
           DISPLAY R
           STOP RUN.'

# =============================================================== the assertions
new_case "R5.1 ROUNDED stays decimal (cob_decimal_*)"
assert_all_class decimal "$WORK/round.cob"

new_case "R5.2 ON SIZE ERROR stays decimal (cob_decimal_*)"
assert_all_class decimal "$WORK/sizeerr.cob"

new_case "R5.3 reference-modified operand stays decimal (cob_cmp)"
assert_all_class decimal "$WORK/refmod.cob"

new_case "R5.4 COMP-3 operand stays decimal (cob_decimal_*)"
assert_all_class decimal "$WORK/comp3.cob"

new_case "R5.4 DISPLAY numeric operand stays decimal (cob_decimal_*)"
assert_all_class decimal "$WORK/disp.cob"

new_case "R5.5 ** exponentiation stays decimal (cob_decimal_pow)"
assert_all_class decimal "$WORK/expon.cob"

new_case "R5.6 non-covered FUNCTION LOG stays decimal (cob_intr_log into cob_decimal_*)"
assert_all_class decimal "$WORK/flog.cob"

new_case "control: a covered COMP-2 COMPUTE goes native with the flag on"
assert_all_class native "$WORK/control.cob"

# ----------------------------------------------------------------- result
echo "NATIVE-EXCLUDE: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "NATIVE-EXCLUDE TESTS: FAILED"
    exit 1
fi
echo "NATIVE-EXCLUDE: all excluded statements stay decimal"
exit 0
