#!/usr/bin/env bash
# M8c Ctrl-C clean-teardown pty check (task 6.5, R10.3, R10.4, R6.2).
#
# Starts scripts/cobotron-tui.sh under a pseudo-terminal whose slave is the
# child's controlling terminal, waits until generation is in raw mode and at
# least one COBOTRON: answer token has streamed, writes the INTR byte 0x03 on
# the master (the real keyboard Ctrl-C), and waits for the launcher to exit.
# With the M8c `isig` change a raw-mode Ctrl-C delivers SIGINT, the binary exits
# gracefully (libcob's `caught signal` line, not an abort), and the launcher's
# INT trap restores the terminal. The venv-python driver owns the pty, the
# 180-second watchdog, the INTR send, and the assertions (clean teardown -- main
# screen, scroll reset, Default_Cursor, cursor-colour reset, cooked+echo -- plus
# the absence of any GnuCOBOL abort text in the capture or the binary's stderr
# file, and the prove-it-bites isig-reverted capture); this wrapper checks
# preconditions and owns the final pass line. Runs the model: a checkpoint cost.
# OPENBLAS_NUM_THREADS is pinned to a fixed literal.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
LAUNCHER="$ROOT/scripts/cobotron-tui.sh"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8C-CTRL-C"

export OPENBLAS_NUM_THREADS=8

for req in "$COBOTRON" "$PY"; do
    if [ ! -x "$req" ]; then
        echo "FAIL [precondition]: $req missing or not executable"
        echo "$NAME TESTS: FAILED"
        exit 1
    fi
done
if [ ! -f "$LAUNCHER" ]; then
    echo "FAIL [precondition]: scripts/cobotron-tui.sh missing"
    echo "$NAME TESTS: FAILED"
    exit 1
fi
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    echo "FAIL [precondition]: model files missing under models/cobotron (run make convert)"
    echo "$NAME TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8c-ctrl-c.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"
ERRFILE="$WORK/stderr.txt"

"$PY" tests/python/m8c_check_ctrl_c.py "$COBOTRON" "$LAUNCHER" "$WEIGHTS" "$TOKENIZER" "$ERRFILE" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
