#!/usr/bin/env bash
# M8 Plain_Mode byte-parity checkpoint (task 5, R17.2, R7.6).
#
# The authoritative guard that the Streamer's per-token UTF-8 holdover never
# adds, drops, or reorders a byte: Plain_Mode standard output must equal, byte
# for byte, the all-at-once detokenization of the exact ordered list of emitted
# ids. This is what catches the "sawit"-for-"saw it" class of defect, where a
# space that lives on a token boundary is lost by the streaming path.
#
# Method (one greedy acceptance run):
#   1. run `build/cobotron --no-tui --prompt ... --trace-ids`, capturing the
#      answer bytes on stdout and the emitted ids on stderr (per docs/cli.md,
#      stdout is exactly the answer, and --trace-ids writes one base-ten id per
#      line to stderr; the count/timing lines carry a "cobotron:" prefix, so a
#      pure-digit stderr line is always a traced id);
#   2. pack those ids as native little-endian int32 (the record format
#      build/tok-cli reads: one BINARY-LONG per record, no separators);
#   3. `build/tok-cli decode` the whole id file in one call to get the
#      all-at-once detokenization;
#   4. require the two byte streams to be identical (`cmp`).
#
# This runs the model once (a full greedy decode to the stop id, the acceptance
# answer), so it is a checkpoint cost, not a per-task gate. OPENBLAS_NUM_THREADS
# is pinned to a fixed literal, matching the M6 gate. The fixture is never
# consulted to "fix" a mismatch: a disagreement is a streaming defect to fix.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
TOKCLI="$ROOT/build/tok-cli"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"

export OPENBLAS_NUM_THREADS=8

PROMPT="What is the capital of Poland?"   # acceptance.json prompt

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
    echo "M8-BYTE-PARITY: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-BYTE-PARITY TESTS: FAILED"
        exit 1
    fi
    echo "M8-BYTE-PARITY TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-byte-parity.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- preconditions ----
new_case "runtime binary, tok-cli, model files and venv present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi
if [ ! -x "$TOKCLI" ]; then
    fail "build/tok-cli missing or not executable (run make build/tok-cli)"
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

# ---- 1. one greedy Plain_Mode run, answer on stdout, ids on stderr ----
new_case "greedy Plain_Mode run exits 0 with a non-empty answer"
ANSWER="$WORK/answer.bin"
ERR="$WORK/run.err"
"$COBOTRON" --no-tui --prompt "$PROMPT" --trace-ids >"$ANSWER" 2>"$ERR"
RUN_ST=$?
if [ "$RUN_ST" -ne 0 ]; then
    fail "cobotron exited $RUN_ST (err: $(tail -n 3 "$ERR" | tr '\n' '|'))"
    finish
fi
if [ ! -s "$ANSWER" ]; then
    fail "Plain_Mode stdout was empty (nothing to compare)"
    finish
fi

# ---- 2. the traced ids (bare base-ten lines on stderr), packed as int32 ----
new_case "emitted ids were traced"
IDS="$(grep -E '^[0-9]+$' "$ERR")"
if [ -z "$IDS" ]; then
    fail "no traced ids on stderr (err: $(tail -n 3 "$ERR" | tr '\n' '|'))"
    finish
fi

IDFILE="$WORK/ids.bin"
if ! printf '%s\n' "$IDS" | "$PY" -c '
import struct, sys
ids = [int(x) for x in sys.stdin.read().split()]
with open(sys.argv[1], "wb") as f:
    for i in ids:
        f.write(struct.pack("<i", i))
' "$IDFILE"; then
    fail "packing the emitted ids as int32 failed"
    finish
fi

# ---- 3. all-at-once detokenization of the full id list via tok-cli ----
new_case "tok-cli decode of the full id list succeeds"
DECODED="$WORK/decoded.bin"
"$TOKCLI" decode "$TOKENIZER" "$IDFILE" "$DECODED" >/dev/null 2>"$WORK/tok.err"
TOK_ST=$?
if [ "$TOK_ST" -ne 0 ]; then
    fail "tok-cli decode exited $TOK_ST (err: $(tail -n 3 "$WORK/tok.err" | tr '\n' '|'))"
    finish
fi

# ---- 4. byte-for-byte parity (R17.2, R7.6) ----
new_case "Plain_Mode stdout equals the all-at-once detokenization, byte for byte"
if ! cmp -s "$ANSWER" "$DECODED"; then
    STREAM_LEN="$(wc -c <"$ANSWER" | tr -d ' ')"
    DECODE_LEN="$(wc -c <"$DECODED" | tr -d ' ')"
    fail "streamed answer ($STREAM_LEN bytes) differs from the all-at-once decode ($DECODE_LEN bytes): $(cmp "$ANSWER" "$DECODED" 2>&1 | head -n 1)"
else
    echo "M8-BYTE-PARITY: streamed answer matches the all-at-once decode ($(wc -c <"$ANSWER" | tr -d ' ') bytes)"
fi

finish
