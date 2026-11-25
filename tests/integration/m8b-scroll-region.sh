#!/usr/bin/env bash
# M8b scroll-region pty checkpoint (task 5.2, R12.4).
#
# Runs build/cobotron under a 24x80 pseudo-terminal and asserts a DECSTBM
# scroll-region set (ESC[9;24r) appears before the first answer and that all
# conversation text lands on rows inside the region (via the screen model). The
# venv-python driver owns the pty, the 180-second watchdog, and the assertions
# (including the prove-it-bites no-region pre-feature transcript); this wrapper
# checks preconditions and owns the final pass line. Runs the model: a
# checkpoint cost. OPENBLAS_NUM_THREADS is pinned to a fixed literal.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8B-SCROLL-REGION"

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8b-scroll.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8b_check_scroll_region.py "$COBOTRON" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
