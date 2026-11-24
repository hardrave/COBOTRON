#!/usr/bin/env bash
# M8 argument-surface checks for --theme and --no-color (task 4.1).
#
# Fast, no model load. Every case here exits during argument validation, or
# (for the one accepted case) fails the instant file open of a bogus tokenizer
# path, so the whole script runs in well under a second. It asserts the three
# behaviours the task promises (Requirement 3 and R16.4):
#
#   1. --theme bogus          -> usage exit 2, and the stderr message names
#                                the --theme flag (R3.6).
#   2. --theme green --no-color is accepted at the argument layer: validation
#                                passes, so the run does NOT exit with the
#                                Usage_Exit_Code 2 (it reaches the model load,
#                                which fails fast with code 1 on a bogus
#                                tokenizer path -- proving the flags parsed).
#   3. an unknown flag        -> usage exit 2 (the existing RECORD-UNKNOWN
#                                path still fires alongside the new flags).
#
# The accepted case points --tokenizer at a path that does not exist, so
# LOAD-TOKENIZER (the first load step) fails immediately with exit 1 without
# running any forward pass. Asserting the exit code is not 2 is exactly the
# "accepted at the arg layer" claim: a usage error would have exited 2 before
# any load.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
# A tokenizer path guaranteed not to exist, so the accepted case fails at the
# file open (exit 1), never running the model.
NOPATH="$ROOT/build/m8-args-nonexistent-tokenizer.bin"

FAILURES=0
CASES=0
CASE=""
ST=0

fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
}
finish() {
    echo "M8-ARGS: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-ARGS TESTS: FAILED"
        exit 1
    fi
    echo "M8-ARGS TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-args.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- precondition: the runtime binary must be present ----
new_case "runtime binary present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi

# Make sure the bogus tokenizer path really does not exist.
rm -f "$NOPATH"

# ============================================================ R3.6 invalid theme
new_case "--theme bogus exits 2 and names --theme"
ERR="$WORK/bogus.err"
"$COBOTRON" --prompt "x" --theme bogus >/dev/null 2>"$ERR"
ST=$?
[ "$ST" -eq 2 ] || fail "expected exit 2, got $ST"
if ! grep -qF -- "--theme" "$ERR"; then
    fail "stderr does not name --theme (stderr: $(head -c 200 "$ERR"))"
fi

# ======================================= R3.1/R3.3/R1.5 valid theme + --no-color
# Accepted at the arg layer: validation passes, so the exit code is not the
# usage code 2. The bogus --tokenizer path makes the first load step fail fast
# with code 1, so no forward pass runs.
new_case "--theme green --no-color is accepted at the arg layer"
"$COBOTRON" --prompt "x" --theme green --no-color --tokenizer "$NOPATH" \
    >/dev/null 2>&1
ST=$?
[ "$ST" -ne 2 ] || fail "flags rejected at the arg layer (exit 2)"

# ============================================================ unknown flag exits 2
new_case "unknown flag still exits 2"
"$COBOTRON" --prompt "x" --nonsense >/dev/null 2>&1
ST=$?
[ "$ST" -eq 2 ] || fail "expected exit 2, got $ST"

# ========================================= R1.2/R7.1 Plain_Mode requires a prompt
# Every invocation here redirects stdout to a file, so stdout is not a
# terminal: PF-IS-TTY reports 0 and SELECT-OUTPUT-MODE chooses Plain_Mode.
# Plain_Mode keeps the M6 one-shot contract, so a missing --prompt is a usage
# error (exit 2). The bogus --weights/--tokenizer paths make the point that
# this fires BEFORE any model load: had the prompt check not run first, the
# load would fail with exit 1, not the usage exit 2 asserted here.
new_case "plain mode (piped stdout), no --prompt, exits 2 before any load"
ERR="$WORK/noprompt.err"
"$COBOTRON" --weights "$NOPATH" --tokenizer "$NOPATH" >/dev/null 2>"$ERR"
ST=$?
[ "$ST" -eq 2 ] || fail "expected usage exit 2 (before load), got $ST"
if ! grep -qF -- "--prompt" "$ERR"; then
    fail "stderr does not name the required --prompt (stderr: $(head -c 200 "$ERR"))"
fi

finish
