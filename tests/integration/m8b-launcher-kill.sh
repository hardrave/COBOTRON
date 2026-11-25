#!/usr/bin/env bash
# M8b launcher-kill pty checkpoint (task 5.2, R12.6).
#
# Starts scripts/cobotron-tui.sh under a pseudo-terminal, waits until an answer
# token appears, SIGKILLs the launched binary, and asserts the launcher's exit
# trap left the terminal on its main screen (ESC[?1049l), with the scroll region
# reset (ESC[r), the Default_Cursor restored (ESC[0 q), and termios cooked
# (echo on). The venv-python driver owns the pty, the 180-second watchdog, the
# kill, and the assertions (including the prove-it-bites M8a-trap capture); this
# wrapper checks preconditions and owns the final pass line. Runs the model
# (load + prefill until the first token, then a kill): a bounded checkpoint cost.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
LAUNCHER="$ROOT/scripts/cobotron-tui.sh"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"
NAME="M8B-LAUNCHER-KILL"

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8b-launch-kill.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORT="$WORK/report.txt"

"$PY" tests/python/m8b_check_launcher_kill.py "$COBOTRON" "$LAUNCHER" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ST" -ne 0 ]; then
    echo "$NAME TESTS: FAILED"
    exit 1
fi
echo "$NAME TESTS: all passed"
