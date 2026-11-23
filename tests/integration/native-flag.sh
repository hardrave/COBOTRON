#!/usr/bin/env bash
# Flag-registration gate for the native-float cobc patch (M7b task 2.1,
# Requirements 4.1, 8.6, 8.7).
#
# Asserts that the patched compiler built into build/toolchain by
# `make toolchain-dev` registers the opt-in -fnative-float flag:
#   1. It accepts `-fnative-float` on a -fsyntax-only compile of a trivial
#      program (R8.6: the just-built cobc accepts the flag).
#   2. It accepts `-fno-native-float` too, so the getopt on/off switch pair the
#      flag.def X-macro expands is present (R4.1: the flag is opt-in, so both
#      the enabling and the disabling spellings exist).
#   3. `cobc --help` lists -fnative-float (the flag is documented, R4.1).
#   4. Control: the same compiler rejects a bogus -f flag, so "accepts" above is
#      a meaningful result and not a compiler that swallows every option.
#
# "default off": the flag is opt-in. The X-macro in flag.def expands to
# `int cb_flag_native_float = 0;`, so nothing changes unless -fnative-float is
# passed; a plain -fsyntax-only compile with no flag (checked below) must still
# succeed. The on/off codegen behaviour is proven in later tasks (2.2+ probes,
# 3.1 byte-identity); this gate only proves the switch is registered.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
COBC="$ROOT/build/toolchain/bin/cobc"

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
show_on_failure() {
    if [ "$FAILURES" -gt "$BEFORE" ]; then
        printf '%s\n' "--- output of [$CASE] (status $STATUS) ---" "$OUT" "---"
    fi
}

# The patched compiler must be present; it is built by `make toolchain-dev`
# (git-ignored under build/). Fail clearly rather than fall back to stock cobc,
# which does not have the flag.
if [ ! -x "$COBC" ]; then
    echo "FAIL: patched compiler not found at build/toolchain/bin/cobc"
    echo "      build it first with: make toolchain-dev"
    echo "NATIVE-FLAG TESTS: FAILED"
    exit 1
fi

# A trivial, flag-independent program for the -fsyntax-only checks.
PROBE="$(mktemp --suffix=.cob)"
trap 'rm -f "$PROBE"' EXIT
printf 'IDENTIFICATION DIVISION.\nPROGRAM-ID. PROBE.\nPROCEDURE DIVISION.\n    STOP RUN.\n' > "$PROBE"

# ------------------------------------------------- 0. no flag compiles (off)
new_case "trivial program syntax-checks with no flag (default off is harmless)"
OUT="$("$COBC" -free -fsyntax-only "$PROBE" 2>&1)"
STATUS=$?
[ "$STATUS" -eq 0 ] || fail "plain -fsyntax-only failed (status $STATUS)"
show_on_failure

# ------------------------------------------------- 1. -fnative-float accepted
new_case "-fnative-float accepted on a -fsyntax-only compile (R8.6)"
OUT="$("$COBC" -free -fsyntax-only -fnative-float "$PROBE" 2>&1)"
STATUS=$?
[ "$STATUS" -eq 0 ] || fail "-fnative-float was rejected (status $STATUS)"
show_on_failure

# ------------------------------------------------- 2. -fno-native-float accepted
new_case "-fno-native-float accepted (opt-in on/off switch pair, R4.1)"
OUT="$("$COBC" -free -fsyntax-only -fno-native-float "$PROBE" 2>&1)"
STATUS=$?
[ "$STATUS" -eq 0 ] || fail "-fno-native-float was rejected (status $STATUS)"
show_on_failure

# ------------------------------------------------- 3. --help lists the flag
new_case "cobc --help lists -fnative-float (R4.1)"
OUT="$("$COBC" --help 2>&1)"
STATUS=$?
grep -qF -- "-fnative-float" <<< "$OUT" || fail "--help does not list -fnative-float"
show_on_failure

# ------------------------------------------------- 4. control: bogus -f rejected
new_case "a bogus -f flag is still rejected (so 'accepted' is meaningful)"
OUT="$("$COBC" -free -fsyntax-only -fnative-float-not-a-real-flag "$PROBE" 2>&1)"
STATUS=$?
[ "$STATUS" -ne 0 ] || fail "compiler accepted a bogus flag (acceptance is vacuous)"
show_on_failure

# ----------------------------------------------------------------- result
echo "NATIVE-FLAG: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "NATIVE-FLAG TESTS: FAILED"
    exit 1
fi
echo "NATIVE-FLAG: -fnative-float accepted (default off)"
exit 0
