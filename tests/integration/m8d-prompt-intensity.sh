#!/usr/bin/env bash
# M8d prompt-intensity pty check (task 2.1, R3.1-R3.4, R8.5).
#
# Runs build/cobotron under a pseudo-terminal with colour on (--theme green) and
# asserts the M8d echoed-prompt split: the USER: and COBOTRON: labels are in the
# Bright SGR (Intensity 3, green "1;32") and the echoed query text is in the same
# Normal SGR (Intensity 2, "22;32") the streamed answer opens at. The venv-python
# driver owns the pty, the 180-second watchdog, and the assertions (including the
# prove-it-bites M8c-style Bright-echo capture); this wrapper checks preconditions
# and owns the final pass line. Runs the model: a checkpoint cost.
# OPENBLAS_NUM_THREADS is pinned to a fixed literal.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8D-PROMPT-INTENSITY"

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8d-prompt-intensity.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8d_check_prompt_intensity.py "$COBOTRON" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
