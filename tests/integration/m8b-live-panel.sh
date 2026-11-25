#!/usr/bin/env bash
# M8b live-panel pty checkpoint (task 5.2, R12.3).
#
# Runs build/cobotron under a pseudo-terminal with a prompt whose answer spans
# several tokens, and asserts the Live_Stats_Panel row is rewritten at least two
# distinct times during the one answer. The venv-python driver owns the pty, the
# 180-second watchdog, and the assertions (including the prove-it-bites
# single-panel pre-feature region); this wrapper checks preconditions and owns
# the final pass line. Runs the model: a checkpoint cost. OPENBLAS_NUM_THREADS is
# pinned to a fixed literal, as the other M8 model checks do.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8B-LIVE-PANEL"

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8b-live.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8b_check_live_panel.py "$COBOTRON" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
