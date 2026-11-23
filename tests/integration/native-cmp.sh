#!/usr/bin/env bash
# Native-comparison gate for the -fnative-float cobc patch (M7b task 2.4,
# Requirement 4.8; design "2. Eligibility predicate" comparison predicate and
# "3. Native arithmetic emission" case $k).
#
# A numeric comparison whose both sides are an Eligible_Operand (a COMP-1 or
# COMP-2 item, a numeric literal, or ZERO) is a Covered_Statement: with
# -fnative-float the patched compiler builds a "$k" typed funcall that codegen
# lowers to the sign of left-right via inline C double comparison operators,
#   ((L < R) ? -1 : (L > R) ? 1 : 0)
# with no cob_cmp and no cob_decimal_cmp call. The -1/0/1 sign matches cob_cmp
# exactly, so the enclosing `((int)... < 0)` / `>= 0` / `== 0` wrapper that
# output_cond already emits yields the same truth value; the branch taken is
# therefore identical to the stock (decimal) build.
#
# A `cobc` funcall whose name starts with `$` (here "$k") is lowered by
# output_funcall_typed() to inline C, the same mechanism as the stock `$F`
# "move one character"; that is why the comparison emits plain C with no runtime
# call.
#
# Two checks over one probe exercising all six relations (<, >, =, <=, >=, <>)
# across constructed value pairs that include ties, sign changes and zero:
#
#   Codegen check: translate with the patched compiler + -fnative-float
#   (cobc -C) and confirm every IF comparison went native -- its generated C
#   carries the `? -1 :` native-sign ternary and no cob_cmp/cob_decimal_* call,
#   keyed off the per-statement `/* Line: N : IF : file */` comment. A flag-off
#   control translation of the same probe must still use cob_cmp, so "native"
#   above is attributable to the flag and not to the comparisons vanishing.
#
#   Branch-match check: build the probe with the patched compiler +
#   -fnative-float (Native_Path) and with the stock system cobc (Decimal_Path),
#   run both, and require byte-for-byte identical output -- for every (value
#   pair, relation) the branch the native build takes matches the stock build
#   (Property 2 partial, R4.8). Every operand value is exactly representable in
#   IEEE-754, so the native and decimal paths agree on every branch, including
#   ties where the sign is 0.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
COBC="$ROOT/build/toolchain/bin/cobc"
LIB="$ROOT/build/toolchain/lib"
STOCK_COBC="${STOCK_COBC:-cobc}"      # Stock_Compiler: system GnuCOBOL (Decimal_Path)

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
    echo "NATIVE-COMPARE TESTS: FAILED"
    exit 1
fi
if ! command -v "$STOCK_COBC" >/dev/null 2>&1; then
    echo "FAIL: stock compiler '$STOCK_COBC' not found on PATH"
    echo "NATIVE-COMPARE TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Constructed (A B) value pairs: ties (equal), sign changes, zero, and ordinary
# less-than / greater-than, all exactly representable in IEEE-754 so native and
# decimal agree on every branch, sign 0 included.
PAIRS=(
    "1.5 2.5"       # a < b
    "2.5 1.5"       # a > b
    "3.0 3.0"       # tie
    "-1.0 1.0"      # sign change, a < b
    "1.0 -1.0"      # sign change, a > b
    "0.0 0.0"       # tie at zero
    "-2.5 -2.5"     # tie, negative
    "-3.0 -2.0"     # both negative, a < b
    "-2.0 -3.0"     # both negative, a > b
    "1.25 1.5"      # close, a < b
    "100.0 100.0"   # tie, larger magnitude
    "-0.5 0.5"      # straddles zero
)
NPAIRS=${#PAIRS[@]}

# ------------------------------------------------- build the comparison probe
# One IF per relation per pair. Each IF prints a stable prefix and the branch
# result (1 taken / 0 not), so both builds emit identical prefixes and only a
# differing branch changes a line. A and B are plain COMP-2 fields, so every
# comparison is a Covered_Statement that -fnative-float routes onto the "$k"
# native path.
PROBE="$WORK/nfcmp.cob"
{
    cat <<'HDR'
       IDENTIFICATION DIVISION.
       PROGRAM-ID. NFCMP.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A  COMP-2.
       01 B  COMP-2.
       PROCEDURE DIVISION.
HDR
    idx=0
    for pair in "${PAIRS[@]}"; do
        idx=$((idx + 1))
        set -- $pair
        a="$1"; b="$2"
        printf '           MOVE %s TO A\n' "$a"
        printf '           MOVE %s TO B\n' "$b"
        # op token : COBOL relation
        for spec in "LT:<" "GT:>" "EQ:=" "LE:<=" "GE:>=" "NE:<>"; do
            name="${spec%%:*}"
            rel="${spec#*:}"
            printf '           IF A %s B\n' "$rel"
            printf '               DISPLAY "p%02d %s 1"\n' "$idx" "$name"
            printf '           ELSE\n'
            printf '               DISPLAY "p%02d %s 0"\n' "$idx" "$name"
            printf '           END-IF\n'
        done
    done
    printf '           STOP RUN.\n'
} > "$PROBE"

NOPS=6
EXPECTED_IFS=$((NPAIRS * NOPS))

# ----------------------------------------------------------- codegen_native
# Classify each IF statement's generated-C region (from its
# `/* Line: N : IF : file */` comment to the next such comment, which is the
# condition expression). A region is native when it carries the `? -1 :`
# native-sign ternary and no cob_cmp/cob_decimal_* call. Prints one
# `bad:LINE:why` record per offending IF; silent on success.
codegen_native() {
    awk '
        /\/\* Line: [0-9]+ +: [A-Z]/ {
            if (inregion) flush()
            s = $0; sub(/.*\/\* Line: /, "", s); ln = s; sub(/[^0-9].*/, "", ln)
            v = $0; sub(/.*\/\* Line: [0-9]+ +: /, "", v); sub(/ +:.*/, "", v)
            inregion = 1; curln = ln; curverb = v
            has_decimal = 0; has_native = 0
            next
        }
        {
            if (!inregion) next
            if (index($0, "cob_cmp") || index($0, "cob_decimal")) has_decimal = 1
            if (index($0, "? -1 :")) has_native = 1
        }
        END { if (inregion) flush() }
        function flush() {
            if (curverb == "IF") {
                if (has_decimal)      print "bad:" curln ":IF:decimal-path (cob_cmp/cob_decimal_* present)"
                else if (!has_native) print "bad:" curln ":IF:no native sign ternary (? -1 :)"
            }
        }
    ' "$1"
}

# ========================================================= codegen: flag on
new_case "every IF comparison emits the native sign ternary, no cob_cmp/cob_decimal"
GEN_ON="$WORK/nfcmp_on.c"
if ! "$COBC" -C -free -fnative-float -o "$GEN_ON" "$PROBE" > "$WORK/gen_on.log" 2>&1; then
    fail "cobc -C -fnative-float failed to translate the probe"
    cat "$WORK/gen_on.log"
else
    BAD="$(codegen_native "$GEN_ON")"
    if [ -n "$BAD" ]; then
        while IFS= read -r l; do fail "statement ${l#bad:}"; done <<< "$BAD"
    fi
    # Belt and braces: no covered comparison anywhere left a runtime call, and
    # exactly one native ternary was emitted per IF comparison.
    if grep -q "cob_cmp\|cob_decimal_cmp" "$GEN_ON"; then
        fail "flag-on generated C still contains a cob_cmp / cob_decimal_cmp call"
    fi
    GOT="$(grep -c '? -1 :' "$GEN_ON")"
    [ "$GOT" -eq "$EXPECTED_IFS" ] \
        || fail "native ternary count $GOT != expected $EXPECTED_IFS (one per covered IF)"
fi

# ================================================= codegen: flag off control
# The same probe translated with the flag off must still use cob_cmp, proving
# the native path above is the flag's doing, not comparisons disappearing.
new_case "control: flag-off translation still uses the cob_cmp runtime"
GEN_OFF="$WORK/nfcmp_off.c"
if ! "$COBC" -C -free -o "$GEN_OFF" "$PROBE" > "$WORK/gen_off.log" 2>&1; then
    fail "cobc -C (flag off) failed to translate the probe"
    cat "$WORK/gen_off.log"
else
    grep -q "cob_cmp" "$GEN_OFF" \
        || fail "flag-off generated C has no cob_cmp (native acceptance would be vacuous)"
    grep -q "? -1 :" "$GEN_OFF" \
        && fail "flag-off generated C already has the native sign ternary (not attributable to the flag)"
fi

# ==================================================== branch-match: native vs stock
# Build the probe both ways, run both, and require byte-for-byte identical
# output: every (pair, relation) branch the native build takes equals the
# stock build's (R4.8, Property 2 partial).
new_case "native branch taken matches stock across ties and sign changes"
NAT="$WORK/nfcmp_native"
STK="$WORK/nfcmp_stock"
ok=1
if ! "$COBC" -x -free -fnative-float -Q "-Wl,-rpath,$LIB" -o "$NAT" "$PROBE" \
        > "$WORK/nat_build.log" 2>&1; then
    fail "patched + -fnative-float build failed to compile"
    cat "$WORK/nat_build.log"; ok=0
fi
if ! "$STOCK_COBC" -x -free -o "$STK" "$PROBE" > "$WORK/stk_build.log" 2>&1; then
    fail "stock build failed to compile"
    cat "$WORK/stk_build.log"; ok=0
fi
if [ "$ok" -eq 1 ]; then
    if ! "$NAT" > "$WORK/nat.out" 2>"$WORK/nat.err"; then
        fail "native build exited non-zero when run"; cat "$WORK/nat.err"; ok=0
    fi
    if ! "$STK" > "$WORK/stk.out" 2>"$WORK/stk.err"; then
        fail "stock build exited non-zero when run"; cat "$WORK/stk.err"; ok=0
    fi
fi
if [ "$ok" -eq 1 ]; then
    # Sanity: the probe actually produced one result line per covered IF.
    LINES="$(wc -l < "$WORK/nat.out")"
    [ "$LINES" -eq "$EXPECTED_IFS" ] \
        || fail "native run produced $LINES result lines, expected $EXPECTED_IFS"
    if ! diff -u "$WORK/stk.out" "$WORK/nat.out" > "$WORK/diff.out" 2>&1; then
        fail "native branch results differ from stock (- stock / + native):"
        sed 's/^/    /' "$WORK/diff.out"
    fi
fi

# ----------------------------------------------------------------- result
echo "NATIVE-COMPARE: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "NATIVE-COMPARE TESTS: FAILED"
    exit 1
fi
echo "NATIVE-COMPARE: covered comparisons native and match stock"
exit 0
