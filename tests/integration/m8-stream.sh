#!/usr/bin/env bash
# M8 Plain_Mode incremental-streaming checkpoint (task 5, R17.1).
#
# Proves the M6/M8 promise that the answer is streamed token by token, not
# buffered and dumped at the end: run `build/cobotron --no-tui --prompt ...`
# with stdout on a pipe (so SELECT-OUTPUT-MODE picks Plain_Mode, and the
# Streamer flushes each token with PF-FLUSH), read that pipe incrementally, and
# assert the bytes arrive in MORE THAN ONE separately flushed chunk.
#
# "Separately flushed chunk" is measured directly by a tiny venv-python reader
# (the same shell-wrapper-drives-a-python-helper pattern task 8 uses for the pty
# checks): it spawns the binary with an unbuffered pipe and counts how many
# os.read() calls return non-empty data. Because every decode step is a full
# forward pass (tenths of a second even on the native-float build, seconds on
# the stock compiler) and the reader drains the pipe far faster than the model
# fills it, each per-token flush is caught by its own read. One buffered dump at
# the end would be a single read; genuine streaming is two or more. The reader
# also groups reads by a time gap as a secondary signal, but the assertion is on
# the non-empty read count, which does not depend on any timing threshold.
#
# This runs the model (one short bounded decode, --max-tokens 4), so it is a
# checkpoint cost, not a per-task gate. OPENBLAS_NUM_THREADS is pinned to a
# fixed literal for a stable thread setting, matching the M6 gate.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"

export OPENBLAS_NUM_THREADS=8

PROMPT="What is the capital of Poland?"   # acceptance.json prompt
NTOK=4                                    # a short bounded decode (>= 2 tokens)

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
    echo "M8-STREAM: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-STREAM TESTS: FAILED"
        exit 1
    fi
    echo "M8-STREAM TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-stream.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- preconditions ----
new_case "runtime binary, model files and venv present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    fail "default model files missing under models/cobotron (run make convert)"
    finish
fi
if [ ! -x "$PY" ]; then
    fail ".venv/bin/python missing (run make venv)"
    finish
fi

# The incremental reader: spawn the binary on an unbuffered pipe, record every
# non-empty os.read, and report the read count, a time-gap chunk count, the
# total bytes and the child exit code.
READER="$WORK/reader.py"
cat > "$READER" <<'PYEOF'
import os
import subprocess
import sys
import time

GAP = 0.05  # seconds; a new time-grouped chunk starts after a gap this long
cmd = sys.argv[1:]
proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                        bufsize=0)
fd = proc.stdout.fileno()
reads = []
total = 0
while True:
    data = os.read(fd, 65536)
    if not data:
        break
    reads.append(time.monotonic())
    total += len(data)
proc.wait()

chunks = 0
prev = None
for t in reads:
    if prev is None or (t - prev) > GAP:
        chunks += 1
    prev = t

print("NONEMPTY %d" % len(reads))
print("CHUNKS %d" % chunks)
print("BYTES %d" % total)
print("RC %d" % (proc.returncode if proc.returncode is not None else -1))
PYEOF

new_case "Plain_Mode answer streams in more than one flushed chunk (R17.1)"
SUMMARY="$WORK/summary.txt"
"$PY" "$READER" "$COBOTRON" --no-tui --prompt "$PROMPT" --max-tokens "$NTOK" \
    >"$SUMMARY" 2>"$WORK/reader.err"
READER_ST=$?
if [ "$READER_ST" -ne 0 ]; then
    fail "reader exited $READER_ST (err: $(tail -n 3 "$WORK/reader.err" | tr '\n' '|'))"
    finish
fi

NONEMPTY="$(awk '/^NONEMPTY /{print $2}' "$SUMMARY")"
CHUNKS="$(awk '/^CHUNKS /{print $2}' "$SUMMARY")"
BYTES="$(awk '/^BYTES /{print $2}' "$SUMMARY")"
RC="$(awk '/^RC /{print $2}' "$SUMMARY")"

[ "${RC:-1}" -eq 0 ] || fail "cobotron exited $RC, not 0"
[ "${BYTES:-0}" -gt 0 ] || fail "no answer bytes were produced"
if [ "${NONEMPTY:-0}" -lt 2 ]; then
    fail "answer arrived in ${NONEMPTY:-0} read(s) (chunks=${CHUNKS:-0}, bytes=${BYTES:-0}); expected >= 2 separately flushed chunks"
else
    echo "M8-STREAM: $NONEMPTY non-empty reads, $CHUNKS time-grouped chunks, $BYTES bytes"
fi

finish
