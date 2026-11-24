#!/usr/bin/env bash
# M8 --no-color checkpoint (task 5, R17.3).
#
# Proves that --no-color output carries no ANSI escape sequence: run
# `build/cobotron --no-color --prompt ...` and assert its standard output
# contains no ESC (0x1B) byte. With --no-color the Output_Router's colour-off
# branch must write no escape byte anywhere, so a styled sequence leaking into
# the stream is a defect.
#
# The ESC-byte count is taken with `tr -cd '\033'` (delete every byte except
# ESC, then count what is left), which is binary-safe and does not depend on
# grep's handling of control bytes. This runs the model (one short bounded
# decode, --max-tokens 2), so it is a checkpoint cost, not a per-task gate.
# OPENBLAS_NUM_THREADS is pinned to a fixed literal, matching the M6 gate.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"

export OPENBLAS_NUM_THREADS=8

PROMPT="What is the capital of Poland?"   # acceptance.json prompt
NTOK=2                                    # a short bounded decode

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
finish() {
    echo "M8-NO-COLOR: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-NO-COLOR TESTS: FAILED"
        exit 1
    fi
    echo "M8-NO-COLOR TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-no-color.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- preconditions ----
new_case "runtime binary and model files present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    fail "default model files missing under models/cobotron (run make convert)"
    finish
fi

# ---- run and inspect stdout ----
new_case "--no-color run exits 0 with a non-empty answer"
OUT="$WORK/out.bin"
ERR="$WORK/run.err"
"$COBOTRON" --no-color --prompt "$PROMPT" --max-tokens "$NTOK" >"$OUT" 2>"$ERR"
RUN_ST=$?
if [ "$RUN_ST" -ne 0 ]; then
    fail "cobotron exited $RUN_ST (err: $(tail -n 3 "$ERR" | tr '\n' '|'))"
    finish
fi
if [ ! -s "$OUT" ]; then
    fail "--no-color stdout was empty (nothing to check)"
    finish
fi

new_case "--no-color stdout contains no ESC (0x1B) byte (R17.3)"
NESC="$(LC_ALL=C tr -cd '\033' <"$OUT" | wc -c | tr -d ' ')"
if [ "${NESC:-0}" -ne 0 ]; then
    fail "found $NESC ESC byte(s) in --no-color stdout"
else
    echo "M8-NO-COLOR: no ESC byte in $(wc -c <"$OUT" | tr -d ' ') bytes of --no-color stdout"
fi

finish
