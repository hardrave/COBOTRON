#!/usr/bin/env bash
# M8b teardown pty checkpoint (task 5.2, R12.5).
#
# Runs build/cobotron under a pseudo-terminal to a normal exit and asserts the
# capture leaves the alternate screen (ESC[?1049l, exactly once), resets the
# scroll region (ESC[r) before the alt-leave, and restores the Default_Cursor
# (ESC[0 q). The venv-python driver owns the pty, the 180-second watchdog, and
# the assertions (including the prove-it-bites pre-feature transcripts); this
# wrapper checks preconditions and owns the final pass line. Runs the model: a
# checkpoint cost. OPENBLAS_NUM_THREADS is pinned to a fixed literal.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8B-TEARDOWN"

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8b-teardown.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8b_check_teardown.py "$COBOTRON" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
