#!/usr/bin/env bash
# M8b pinned-header pty checkpoint (task 5.2, R12.1, R12.2).
#
# Runs build/cobotron under an 80-column pseudo-terminal, feeds the acceptance
# prompt, a second query, then exit, and (via the scroll-region-aware screen
# model) asserts the Logo stays pinned at rows 1..6 byte-identically across the
# two answers and is centered with the int((80-logo_width)/2) left pad. The
# venv-python driver owns the pty, the 180-second watchdog, and the assertions
# (including the prove-it-bites pre-feature transcript); this wrapper checks the
# preconditions and owns the final pass line. Runs the model, so it is a
# checkpoint cost. OPENBLAS_NUM_THREADS is pinned to a fixed literal, as the
# other M8 model checks do.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8B-PINNED-HEADER"

export OPENBLAS_NUM_THREADS=8

for req in "$COBOTRON" "$PY"; do
    if [ ! -x "$req" ]; then
        echo "FAIL [precondition]: $req missing or not executable"
        echo "$NAME TESTS: FAILED"
        exit 1
    fi
done
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    echo "FAIL [precondition]: model files missing under models/cobotron (run make convert)"
    echo "$NAME TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8b-pinned.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8b_check_pinned_header.py "$COBOTRON" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
