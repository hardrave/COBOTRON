#!/usr/bin/env bash
# Failure cases for the toolchain smoke test (Requirement 2 criteria 4 and 5).
#
# Each case builds a modified copy of tests/cobol/test-toolchain.cob through
# the real Makefile: `make -f $ROOT/Makefile -C <case dir> toolchain-check`.
# Make then runs in the case dir, so the rule's relative paths
# (tests/cobol/test-toolchain.cob, build/test-toolchain) point at the copy.
# The real source and the real build/test-toolchain are never written; the
# script checks their SHA-256 before and after.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/tests/cobol/test-toolchain.cob"
REAL_BIN="$ROOT/build/test-toolchain"
PASS_LINE="TOOLCHAIN TESTS: all passed"
mkdir -p "$ROOT/build"
WORK="$(mktemp -d "$ROOT/build/toolchain-mismatch.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAILURES=0
CASES=0
CASE=""
OUT=""
STATUS=0
fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
    BEFORE=$FAILURES
}
expect_nonzero() {
    [ "$STATUS" -ne 0 ] || fail "exit status 0, expected non-zero"
}
expect_line() {
    grep -qxF -- "$1" <<< "$OUT" || fail "missing line: $1"
}
expect_no_text() {
    ! grep -qF -- "$1" <<< "$OUT" || fail "unexpected text: $1"
}
# expect_count <ERE> <n>: exactly n output lines match.
expect_count() {
    local n
    n="$(grep -cE -- "$1" <<< "$OUT")"
    [ "$n" -eq "$2" ] || fail "$n lines match '$1', expected $2"
}
show_on_failure() {
    if [ "$FAILURES" -gt "$BEFORE" ]; then
        printf '%s\n' "--- output of [$CASE] (status $STATUS) ---" "$OUT" "---"
    fi
}
# make_copy <name> <sed expression>: case dir with the edited source.
# Fails the case if the edit did not change the file.
make_copy() {
    local dir="$WORK/$1"
    mkdir -p "$dir/tests/cobol"
    sed "$2" "$SRC" > "$dir/tests/cobol/test-toolchain.cob"
    if cmp -s "$SRC" "$dir/tests/cobol/test-toolchain.cob"; then
        fail "sed edit '$2' changed nothing"
    fi
    CASE_DIR="$dir"
}
run_make() {
    OUT="$(make --no-print-directory -f "$ROOT/Makefile" -C "$CASE_DIR" \
        toolchain-check 2>&1)"
    STATUS=$?
}
fingerprint() {
    sha256sum "$SRC"
    if [ -e "$REAL_BIN" ]; then sha256sum "$REAL_BIN"; else echo "no $REAL_BIN"; fi
}
FP_BEFORE="$(fingerprint)"
# ------------------------------------------------- one expected literal off
# y(2) is 15.25; the copy expects 15.5, so exactly element 2 differs.
new_case "expected literal changed"
make_copy literal 's/MOVE 15\.25 TO TT-EXP-EL(2)/MOVE 15.5 TO TT-EXP-EL(2)/'
run_make
expect_nonzero
expect_count '^MISMATCH y\(' 1
expect_line "MISMATCH y(2) expected 15.500000 actual 15.250000"
expect_no_text "$PASS_LINE"
[ -x "$CASE_DIR/build/test-toolchain" ] || fail "copy binary was not built"
show_on_failure
# The binary on its own, stdout a pipe: same single line, status 1.
new_case "expected literal changed, binary run directly"
if [ -x "$CASE_DIR/build/test-toolchain" ]; then
    OUT="$(OPENBLAS_NUM_THREADS=1 "$CASE_DIR/build/test-toolchain" 2>&1)"
    STATUS=$?
    expect_nonzero
    expect_count '^MISMATCH y\(' 1
    expect_count '.' 1
    expect_line "MISMATCH y(2) expected 15.500000 actual 15.250000"
    expect_no_text "$PASS_LINE"
else
    fail "no binary to run"
fi
show_on_failure
# ------------------------------------------------------------- syntax error
new_case "syntax error"
make_copy syntax 's/MOVE 0 TO RETURN-CODE/MOVE 0 TO TO RETURN-CODE/'
run_make
expect_nonzero
expect_count '^tests/cobol/test-toolchain\.cob:[0-9]+: error: syntax error' 1
# The binary is not run: no run banner, no result lines, no binary at all.
expect_no_text "toolchain-check: OPENBLAS_NUM_THREADS"
expect_no_text "MISMATCH"
expect_no_text "$PASS_LINE"
[ ! -e "$CASE_DIR/build/test-toolchain" ] || fail "a binary was produced"
show_on_failure
# ------------------------------------------------- real files untouched
new_case "real source and binary unchanged"
FP_AFTER="$(fingerprint)"
[ "$FP_BEFORE" = "$FP_AFTER" ] || fail "real source or binary changed"
show_on_failure
# ---------------------------------------------------------------- result
echo "TOOLCHAIN-MISMATCH: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "TOOLCHAIN-MISMATCH TESTS: FAILED"
    exit 1
fi
echo "TOOLCHAIN-MISMATCH TESTS: all passed"
exit 0
