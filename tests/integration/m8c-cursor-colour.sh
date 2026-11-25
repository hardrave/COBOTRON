#!/usr/bin/env bash
# M8c cursor-colour pty check (task 6.4, R10.5, R10.6).
#
# Runs build/cobotron under a pseudo-terminal twice: once with --theme green
# (Color_Switch on) to assert the OSC-12 cursor-colour set is written while
# running and the OSC-112 reset is written on teardown before exit, and once
# with --no-color to assert the capture holds neither OSC sequence and no ESC
# byte at all. The venv-python driver owns the pty, the 180-second watchdog, and
# the assertions (including the prove-it-bites task-4.3-reverted capture); this
# wrapper checks preconditions and owns the final pass line. Runs the model: a
# checkpoint cost. OPENBLAS_NUM_THREADS is pinned to a fixed literal.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8C-CURSOR-COLOUR"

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8c-cursor-colour.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8c_check_cursor_colour.py "$COBOTRON" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
