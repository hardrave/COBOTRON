#!/usr/bin/env bash
# Makefile behaviour for the M2 wrappers (Requirement 11 criteria 3,4,5,6,7).
#
# Every case runs the real Makefile against copies in a temporary build dir
# (`make -f $ROOT/Makefile -C <case dir> ...`), so make runs in the case dir
# and the wrapper rules' relative paths (cobol/blas.cob, cobol/platform.cob,
# tests/cobol/test-blas.cob, build/test-blas, ...) point at the copies. The
# real build/test-blas and build/test-platform are never written; the script
# checks their SHA-256 before and after.
#
# What each group checks:
#   R11.4  Unchanged sources rebuild neither binary; touching one wrapper
#          recompiles only that wrapper's binary. The wrapper rules echo the
#          cobc command (no leading @), so a recompile shows up as a cobc
#          line and an up-to-date target shows up as "is up to date".
#   R11.3  A cobc error (an invalid line appended to a wrapper) exits non-zero,
#          prints diagnostics, runs no test binary, and leaves no stale or
#          partial binary. The rule `rm -f $@` drops any prior binary before
#          compiling to a .tmp renamed only on success, so even a wrapper that
#          built once leaves no runnable binary after a later failed compile.
#   R11.5/6  `make test-m2` exits 0 iff every M2 suite did and names any
#          failing suite. The recipe's three sub-targets and the property
#          drivers are driven cheaply: SUBMAKE is overridden to a stub that
#          fails only for named targets, PY to true/false, and the driver list
#          is set on the command line, so the recipe's own aggregation and
#          naming logic is exercised without running the slow real suites.
#   R11.7  `make -n test` (a genuine dry run, because the recipe uses $(SUBMAKE)
#          not $(MAKE)) names both test-m1 and test-m2 without running either.
#
# A wrapper source is touched one minute into the future before a rebuild so
# its mtime is strictly newer than the just-built binary; equal mtimes would
# leave make thinking the target is up to date. Takes a few seconds (a handful
# of cobc compiles); runs no model, no venv and no real M1/M2 suite.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MK="$ROOT/Makefile"
REAL_BLAS="$ROOT/build/test-blas"
REAL_PLATFORM="$ROOT/build/test-platform"
mkdir -p "$ROOT/build"
WORK="$(mktemp -d "$ROOT/build/make-wrappers.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAILURES=0
CASES=0
CASE=""
OUT=""
STATUS=0
BEFORE=0

fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
    BEFORE=$FAILURES
}
expect_zero() {
    [ "$STATUS" -eq 0 ] || fail "exit status $STATUS, expected 0"
}
expect_nonzero() {
    [ "$STATUS" -ne 0 ] || fail "exit status 0, expected non-zero"
}
expect_text() {
    grep -qF -- "$1" <<< "$OUT" || fail "missing text: $1"
}
expect_no_text() {
    ! grep -qF -- "$1" <<< "$OUT" || fail "unexpected text: $1"
}
expect_last_line() {
    local last
    last="$(grep -v '^[[:space:]]*$' <<< "$OUT" | tail -n 1)"
    [ "$last" = "$1" ] || fail "last line '$last', expected '$1'"
}
# compiled <source-regex>: number of echoed cobc lines naming that source.
compiled() {
    grep -cE "^cobc .*$1" <<< "$OUT"
}
show_on_failure() {
    if [ "$FAILURES" -gt "$BEFORE" ]; then
        printf '%s\n' "--- output of [$CASE] (status $STATUS) ---" "$OUT" "---"
    fi
}
# seed_sources <dir>: a case dir holding copies of both wrappers, their
# copybooks and both test drivers at the paths the Makefile rules expect.
seed_sources() {
    local dir="$1"
    mkdir -p "$dir/cobol/copy" "$dir/tests/cobol"
    cp "$ROOT/cobol/blas.cob" "$ROOT/cobol/platform.cob" "$dir/cobol/"
    cp "$ROOT"/cobol/copy/*.cpy "$dir/cobol/copy/"
    cp "$ROOT/tests/cobol/test-blas.cob" "$ROOT/tests/cobol/test-platform.cob" \
        "$dir/tests/cobol/"
}
run_make() {
    local dir="$1"
    shift
    OUT="$(make --no-print-directory -f "$MK" -C "$dir" "$@" 2>&1)"
    STATUS=$?
}
fingerprint() {
    for f in "$REAL_BLAS" "$REAL_PLATFORM"; do
        if [ -e "$f" ]; then sha256sum "$f"; else echo "no $f"; fi
    done
}
FP_BEFORE="$(fingerprint)"

# =========================================================== R11.4 rebuilds
INC="$WORK/incremental"
seed_sources "$INC"

new_case "initial build of both wrappers"
run_make "$INC" build/test-blas build/test-platform
expect_zero
[ -x "$INC/build/test-blas" ] || fail "build/test-blas was not built"
[ -x "$INC/build/test-platform" ] || fail "build/test-platform was not built"
show_on_failure

new_case "unchanged sources rebuild neither binary"
run_make "$INC" build/test-blas build/test-platform
expect_zero
[ "$(compiled 'tests/cobol/test-blas\.cob')" -eq 0 ] \
    || fail "test-blas recompiled though unchanged"
[ "$(compiled 'tests/cobol/test-platform\.cob')" -eq 0 ] \
    || fail "test-platform recompiled though unchanged"
expect_text "build/test-blas' is up to date"
expect_text "build/test-platform' is up to date"
show_on_failure

new_case "touching one wrapper recompiles only that wrapper"
touch -d '+1 minute' "$INC/cobol/blas.cob"
run_make "$INC" build/test-blas build/test-platform
expect_zero
[ "$(compiled 'tests/cobol/test-blas\.cob')" -eq 1 ] \
    || fail "test-blas not recompiled after cobol/blas.cob changed"
[ "$(compiled 'tests/cobol/test-platform\.cob')" -eq 0 ] \
    || fail "test-platform recompiled though cobol/platform.cob unchanged"
expect_text "build/test-platform' is up to date"
show_on_failure

# ===================================================== R11.3 cobc failures
# A wrapper that built once: a later broken compile leaves no stale binary.
ERRB="$WORK/err-blas"
seed_sources "$ERRB"
new_case "blas cobc error removes the stale binary and runs no test"
run_make "$ERRB" build/test-blas
expect_zero
[ -x "$ERRB/build/test-blas" ] || fail "initial build/test-blas missing"
printf '\nTHIS IS NOT VALID COBOL AT ALL.\n' >> "$ERRB/cobol/blas.cob"
touch -d '+1 minute' "$ERRB/cobol/blas.cob"
run_make "$ERRB" build/test-blas
expect_nonzero
expect_text "error:"
expect_no_text "BLAS TESTS: all passed"
[ ! -e "$ERRB/build/test-blas" ] || fail "stale build/test-blas left after a failed compile"
[ ! -e "$ERRB/build/test-blas.tmp" ] || fail "partial build/test-blas.tmp left behind"
show_on_failure

# A wrapper broken from the start: the failed compile produces no binary.
ERRP="$WORK/err-platform"
seed_sources "$ERRP"
printf '\nALSO NOT VALID COBOL.\n' >> "$ERRP/cobol/platform.cob"
new_case "platform cobc error produces no runnable binary"
run_make "$ERRP" build/test-platform
expect_nonzero
expect_text "error:"
expect_no_text "PLATFORM TESTS: all passed"
[ ! -e "$ERRP/build/test-platform" ] || fail "build/test-platform left after a failed compile"
[ ! -e "$ERRP/build/test-platform.tmp" ] || fail "partial build/test-platform.tmp left behind"
show_on_failure

# ============================================= R11.5/R11.6 test-m2 outcome
# Drive the real test-m2 recipe cheaply: a stub sub-make that fails only for
# the targets named in FAKEMAKE_FAIL, PY as true/false, and the driver list
# overridden on the command line. No slow suite, model or venv runs.
M2="$WORK/m2"
mkdir -p "$M2"
FAKE="$M2/fakemake.sh"
cat > "$FAKE" <<'STUB'
#!/usr/bin/env bash
# Stub sub-make: the last argument is the phony target. Exit 1 if it is listed
# in FAKEMAKE_FAIL, else 0. Used to drive the test-m2 recipe without building.
target="${@: -1}"
case " ${FAKEMAKE_FAIL:-} " in
    *" $target "*) exit 1 ;;
esac
exit 0
STUB
chmod +x "$FAKE"

run_m2() {
    OUT="$(FAKEMAKE_FAIL="$1" make --no-print-directory -f "$MK" -C "$M2" \
        test-m2 SUBMAKE="$FAKE" PY="$2" M2_PROPERTY_DRIVERS="$3" 2>&1)"
    STATUS=$?
}

new_case "test-m2 passes when every M2 suite passes"
run_m2 "" true ""
expect_zero
expect_last_line "M2 TESTS: all passed"
show_on_failure

new_case "test-m2 fails and names a failing gate driver"
run_m2 "test-platform" true ""
expect_nonzero
expect_text "M2 TESTS: FAILED:"
expect_text "test-platform"
expect_no_text "M2 TESTS: all passed"
show_on_failure

new_case "test-m2 fails and names a failing property driver"
run_m2 "" false "test_blas_gemv"
expect_nonzero
expect_text "M2 TESTS: FAILED:"
expect_text "test_blas_gemv"
expect_no_text "M2 TESTS: all passed"
show_on_failure

# =============================================== R11.7 test runs m1 and m2
# `make -n test` is a real dry run because the recipe uses $(SUBMAKE), not
# $(MAKE): it names both sub-makes without running either suite.
new_case "make test depends on both test-m1 and test-m2"
OUT="$(make --no-print-directory -n -f "$MK" -C "$ROOT" test 2>&1)"
STATUS=$?
expect_zero
expect_text "test-m1"
expect_text "test-m2"
expect_no_text "M1 TESTS:"
expect_no_text "M2 TESTS:"
expect_no_text "all passed"
show_on_failure

# ============================================== real binaries untouched
new_case "real build/test-blas and build/test-platform unchanged"
FP_AFTER="$(fingerprint)"
[ "$FP_BEFORE" = "$FP_AFTER" ] || fail "a real wrapper binary changed"
show_on_failure

# ------------------------------------------------------------------ result
echo "MAKE-WRAPPERS: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "MAKE-WRAPPERS TESTS: FAILED"
    exit 1
fi
echo "MAKE-WRAPPERS TESTS: all passed"
exit 0
