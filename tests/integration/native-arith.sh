#!/usr/bin/env bash
# Native-arithmetic gate for the -fnative-float cobc patch (M7b tasks 2.2 and
# 2.3, Requirements 4.2-4.7; design "3. Native arithmetic emission").
#
# Two probes, each put through a codegen check and a differential check:
#
#   Probe A (task 2.2): the covered arithmetic verbs (COMPUTE, ADD, SUBTRACT,
#   MULTIPLY, DIVIDE) on COMP-2 fields.
#
#   Probe B (task 2.3): COMP-1 targets and COMP-1 operands, statements mixing
#   COMP-1 and COMP-2, and numeric-literal / ZERO operands. This probe also
#   asserts the single-narrow contract: a COMP-1 store narrows the computed
#   double to float exactly once, at the store (one `(float)` cast on the store
#   line, R4.6), while a COMP-2 store keeps the double and narrows not at all
#   (zero `(float)` casts, R4.7). A COMP-1 operand read widens to double (R4.5).
#
# Codegen check (per probe): translate with the patched compiler and
# -fnative-float (cobc -C) and confirm every covered statement went onto the
# Native_Path -- its generated C performs the arithmetic with an inline C
# `double`/`float` store (`*(double *)(...) = ...` / `*(float *)(...) = ...`)
# and contains no `cob_decimal_*` call (the decimal runtime). Keyed off the
# per-statement `/* Line: N : STMT : file */` comment cobc emits, so each
# statement is classified by its own source line.
#
# Differential check (per probe): build the probe with the patched compiler +
# -fnative-float (Native_Path) and separately with the stock system cobc
# (Decimal_Path), run both, and require the printed numeric values to match in
# count and to agree within the Agreement_Tolerance of 1e-12 (R4.5/4.6/4.7,
# Property 1 partial). Probe B seeds values whose every intermediate and result
# is exactly representable in IEEE-754 float32, so the two paths agree exactly.
#
# A `cobc` funcall whose name starts with `$` (here "$n") is lowered by
# output_funcall_typed() to inline C via output_data(), the same mechanism as
# the stock `$F` "move one character"; that is why the native path emits plain C
# with no runtime call. The `(float)` narrow cast is textually distinct from the
# `(float *)` store pointer cast, so counting the literal `(float)` on a store
# line counts narrows only.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
COBC="$ROOT/build/toolchain/bin/cobc"
LIB="$ROOT/build/toolchain/lib"
STOCK_COBC="${STOCK_COBC:-cobc}"      # Stock_Compiler: system GnuCOBOL (R9.1)
TOL="1e-12"                            # Agreement_Tolerance (R4.7)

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
    echo "NATIVE-ARITH TESTS: FAILED"
    exit 1
fi
if ! command -v "$STOCK_COBC" >/dev/null 2>&1; then
    echo "FAIL: stock compiler '$STOCK_COBC' not found on PATH"
    echo "NATIVE-ARITH TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ----------------------------------------------------------- codegen_native
# Classify each covered statement's generated-C region (from its
# `/* Line: N : STMT : file */` comment to the next such comment). A region is
# native when it has an inline double/float store and no cob_decimal_* call.
# For every native store line, enforce the narrow contract: a `*(float *)` store
# (COMP-1 target) must carry exactly one `(float)` narrow cast; a `*(double *)`
# store (COMP-2 target) must carry none. Prints one `bad:LINE:STMT:why` record
# per offending covered statement; silent on success.
codegen_native() {
    awk '
        /\/\* Line: [0-9]+ +: [A-Z]/ {
            if (inregion) flush()
            s = $0
            sub(/.*\/\* Line: /, "", s); ln = s; sub(/[^0-9].*/, "", ln)
            v = $0; sub(/.*\/\* Line: [0-9]+ +: /, "", v); sub(/ +:.*/, "", v)
            inregion = 1; curln = ln; curverb = v
            has_decimal = 0; has_store = 0; why = ""
            next
        }
        {
            if (!inregion) next
            if (index($0, "cob_decimal_")) has_decimal = 1
            if ($0 ~ /^ *\*\(float \*\)\(/) {
                has_store = 1
                c = gsub(/\(float\)/, "x")          # count float narrows
                if (c != 1) why = why " comp1-store-narrows=" c
            } else if ($0 ~ /^ *\*\(double \*\)\(/) {
                has_store = 1
                c = gsub(/\(float\)/, "x")
                if (c != 0) why = why " comp2-store-narrows=" c
            }
        }
        END { if (inregion) flush() }
        function flush() {
            if (curverb=="COMPUTE"||curverb=="ADD"||curverb=="SUBTRACT"||curverb=="MULTIPLY"||curverb=="DIVIDE") {
                if (has_decimal)        print "bad:" curln ":" curverb ":decimal-path (cob_decimal_* present)"
                else if (!has_store)    print "bad:" curln ":" curverb ":no inline double/float store"
                else if (why != "")     print "bad:" curln ":" curverb ":wrong narrow count" why
            }
        }
    ' "$1"
}

# ------------------------------------------------------------- differential
# $1 = probe source, $2 = case label. Builds native (patched + -fnative-float)
# and stock, runs both, and compares the printed numeric values in order:
# counts must match (R9.5/9.6) and every pair must differ by <= 1e-12.
differential() {
    local probe="$1" label="$2"
    local tag; tag="$(basename "$probe" .cob)"
    local nat="$WORK/${tag}_native" dec="$WORK/${tag}_stock"
    local ok=1
    new_case "$label"
    if ! "$COBC" -x -free -fnative-float -Q "-Wl,-rpath,$LIB" -o "$nat" "$probe" \
            > "$WORK/${tag}_nat_build.log" 2>&1; then
        fail "patched + -fnative-float build failed to compile (R9.2)"
        cat "$WORK/${tag}_nat_build.log"; ok=0
    fi
    if ! "$STOCK_COBC" -x -free -o "$dec" "$probe" \
            > "$WORK/${tag}_dec_build.log" 2>&1; then
        fail "stock build failed to compile (R9.2)"
        cat "$WORK/${tag}_dec_build.log"; ok=0
    fi
    [ "$ok" -eq 1 ] || return
    if ! "$nat" > "$WORK/${tag}_nat.out" 2>"$WORK/${tag}_nat.err"; then
        fail "native build exited non-zero when run (R9.3)"
        cat "$WORK/${tag}_nat.err"; return
    fi
    if ! "$dec" > "$WORK/${tag}_dec.out" 2>"$WORK/${tag}_dec.err"; then
        fail "stock build exited non-zero when run (R9.3)"
        cat "$WORK/${tag}_dec.err"; return
    fi
    local cmp
    cmp="$(awk -v tol="$TOL" '
        NR==FNR { a[FNR]=$1; na=FNR; next }
        { b[FNR]=$1; nb=FNR }
        END {
            if (na != nb) { printf "count:%d:%d\n", na, nb; exit }
            for (i=1;i<=na;i++) {
                d = a[i]-b[i]; if (d<0) d=-d
                if (d > tol+0) printf "diff:%d:%s:%s:%g\n", i, a[i], b[i], d
            }
        }
    ' "$WORK/${tag}_nat.out" "$WORK/${tag}_dec.out")"
    if [ -n "$cmp" ]; then
        if [[ "$cmp" == count:* ]]; then
            fail "value count mismatch (native vs stock): $cmp"
        else
            while IFS= read -r l; do
                fail "value disagreement $l (native:stock:absdiff)"
            done <<< "$cmp"
        fi
        echo "--- native output ---"; cat "$WORK/${tag}_nat.out"
        echo "--- stock output ---";  cat "$WORK/${tag}_dec.out"
    fi
}

# ========================================================= Probe A: COMP-2
# Each covered statement stores into its own COMP-2 result so the DISPLAYs below
# print one value per verb. The MOVEs that seed operands are COMP-2 <- literal /
# COMP-2 <- COMP-2 conversions, not covered arithmetic; they do not use the
# decimal runtime either (cob_move / memcpy).
PROBE_A="$WORK/nfa-comp2.cob"
cat > "$PROBE_A" <<'COB'
       IDENTIFICATION DIVISION.
       PROGRAM-ID. NFACOMP2.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A  COMP-2.
       01 B  COMP-2.
       01 R-COMPUTE  COMP-2.
       01 R-ADD      COMP-2.
       01 R-SUB      COMP-2.
       01 R-MUL      COMP-2.
       01 R-DIV      COMP-2.
       PROCEDURE DIVISION.
           MOVE 3.25 TO A
           MOVE 1.5 TO B
           COMPUTE R-COMPUTE = A * B + 2
           MOVE A TO R-ADD
           ADD B TO R-ADD
           MOVE A TO R-SUB
           SUBTRACT B FROM R-SUB
           MOVE A TO R-MUL
           MULTIPLY B BY R-MUL
           MOVE A TO R-DIV
           DIVIDE B INTO R-DIV
           DISPLAY R-COMPUTE
           DISPLAY R-ADD
           DISPLAY R-SUB
           DISPLAY R-MUL
           DISPLAY R-DIV
           STOP RUN.
COB

new_case "COMP-2 covered verbs emit native double store, no cob_decimal_*"
GEN_A="$WORK/nfa-comp2.c"
if ! "$COBC" -C -free -fnative-float -o "$GEN_A" "$PROBE_A" > "$WORK/gen_a.log" 2>&1; then
    fail "cobc -C -fnative-float failed to translate probe A"
    cat "$WORK/gen_a.log"
else
    BAD="$(codegen_native "$GEN_A")"
    if [ -n "$BAD" ]; then
        while IFS= read -r l; do fail "probe A statement ${l#bad:}"; done <<< "$BAD"
    fi
    # Belt and braces: no covered statement anywhere left a decimal call.
    grep -q "cob_decimal_" "$GEN_A" && fail "probe A generated C contains a cob_decimal_* call"
fi

differential "$PROBE_A" "COMP-2 native values agree with stock within $TOL"

# ================================= Probe B: COMP-1 / mixed / literal / ZERO
# Exercises COMP-1 targets and operands, mixed COMP-1/COMP-2 statements, and
# numeric-literal and ZERO operands. Every intermediate and result is exactly
# representable in float32 (integers, halves, quarters), so the native and
# decimal paths produce bit-identical float32 and identical DISPLAY text; the
# differential check then verifies exact agreement (well within 1e-12).
#
#   R1-S (COMP-1) = S-A * S-B           pure COMP-1 operands, COMP-1 target
#   R2-S (COMP-1) = D-C + 0.75          COMP-2 + literal, COMP-1 target
#   R3-D (COMP-2) = S-A - S-B           COMP-1 operands, COMP-2 target (no narrow)
#   R4-S (COMP-1) = ZERO                figurative ZERO, COMP-1 target
#   R5-S (COMP-1) += D-C                verb form: COMP-1 target, COMP-2 operand
PROBE_B="$WORK/nfa-comp1.cob"
cat > "$PROBE_B" <<'COB'
       IDENTIFICATION DIVISION.
       PROGRAM-ID. NFACOMP1.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 S-A  COMP-1.
       01 S-B  COMP-1.
       01 D-C  COMP-2.
       01 R1-S  COMP-1.
       01 R2-S  COMP-1.
       01 R3-D  COMP-2.
       01 R4-S  COMP-1.
       01 R5-S  COMP-1.
       PROCEDURE DIVISION.
           MOVE 2.5 TO S-A
           MOVE 4.0 TO S-B
           MOVE 1.25 TO D-C
           COMPUTE R1-S = S-A * S-B
           COMPUTE R2-S = D-C + 0.75
           COMPUTE R3-D = S-A - S-B
           COMPUTE R4-S = ZERO
           MOVE S-A TO R5-S
           ADD D-C TO R5-S
           DISPLAY R1-S
           DISPLAY R2-S
           DISPLAY R3-D
           DISPLAY R4-S
           DISPLAY R5-S
           STOP RUN.
COB

new_case "COMP-1/mixed/literal/ZERO statements emit native store, no cob_decimal_*, single (float) narrow"
GEN_B="$WORK/nfa-comp1.c"
if ! "$COBC" -C -free -fnative-float -o "$GEN_B" "$PROBE_B" > "$WORK/gen_b.log" 2>&1; then
    fail "cobc -C -fnative-float failed to translate probe B"
    cat "$WORK/gen_b.log"
else
    BAD="$(codegen_native "$GEN_B")"
    if [ -n "$BAD" ]; then
        while IFS= read -r l; do fail "probe B statement ${l#bad:}"; done <<< "$BAD"
    fi
    grep -q "cob_decimal_" "$GEN_B" && fail "probe B generated C contains a cob_decimal_* call"
    # Direct check of the single-narrow contract across the whole probe: every
    # COMP-1 store line carries exactly one `(float)` narrow; no COMP-2 store
    # line carries any. (codegen_native already enforces this per statement;
    # this is a blunt second assertion keyed only on the store lines.)
    while IFS= read -r l; do
        n="$(grep -o '(float)' <<< "$l" | wc -l)"
        [ "$n" -eq 1 ] || fail "COMP-1 store has $n (float) narrows, want 1: $l"
    done < <(grep -E '^ *\*\(float \*\)\(' "$GEN_B")
    while IFS= read -r l; do
        n="$(grep -o '(float)' <<< "$l" | wc -l)"
        [ "$n" -eq 0 ] || fail "COMP-2 store has $n (float) narrows, want 0: $l"
    done < <(grep -E '^ *\*\(double \*\)\(' "$GEN_B")
    # COMP-1 operands widen to double on read (R4.5): the probe reads S-A/S-B,
    # so at least one `(double)(*(float *)` widening read must appear.
    grep -qE '\(double\)\(\*\(float \*\)' "$GEN_B" \
        || fail "probe B shows no COMP-1 operand widened to double on read (R4.5)"
fi

differential "$PROBE_B" "COMP-1/mixed/literal/ZERO native values agree with stock within $TOL"

# ----------------------------------------------------------------- result
echo "NATIVE-ARITH: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "NATIVE-ARITH TESTS: FAILED"
    exit 1
fi
echo "NATIVE-ARITH: all probes native and agree"
exit 0
