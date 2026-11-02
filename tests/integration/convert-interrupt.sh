#!/usr/bin/env bash
# Convert interruption test (Requirement 14 criteria 6, 7, 10 and 11).
#
# Feature: m1-toolchain-conversion, Property 7: Atomic output never leaves a partial file
# (real converter part; the small-file part is tests/python/check_atomic.py,
# which this test also runs).
#
# Needs an existing models/cobotron/weights.bin (run `make convert` first).
#
# 1. Hash the existing Weight_File and record its inode.
# 2. Start `tools.convert_weights` in the background and poll until its
#    temporary file `models/cobotron/.weights.bin.tmp-<pid>` exceeds 256 MiB,
#    so the signal arrives in the middle of the tensor write.
# 3. `kill -TERM` the converter, `wait`. Assert: exit status 143, the
#    `WEIGHTS: interrupted by signal 15` line, no `.tmp-*` file left, the
#    Weight_File has the same hash and inode.
# 4. Run the converter with COBOTRON_FAKE_FREE_BYTES=<size - 1>. Assert:
#    non-zero exit, `need <size> bytes, available <size - 1> bytes` printed,
#    no temporary file seen while it runs (listed every 20 ms) or after, same
#    hash and inode.
# 5. Run tests/python/check_atomic.py and require `CHECK-ATOMIC: ok`.
#
# The Tokenizer_File is hashed too and must also be unchanged at the end.
# Needs about 300 MB free in models/ and takes about 30 seconds.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1
export PYTHONPATH="$ROOT"
export PYTHONPYCACHEPREFIX="$ROOT/build/pycache"
unset COBOTRON_FAKE_FREE_BYTES
PY=.venv/bin/python
OUT_DIR=models/cobotron
WEIGHTS=$OUT_DIR/weights.bin
TOKENIZER=$OUT_DIR/tokenizer.bin
THRESHOLD=$((256 * 1024 * 1024))
POLL=0.02
POLL_LIMIT=6000 # 6000 polls of 20 ms = 120 s
FAILURES=0
CONVERTER_PID=
LOG=$(mktemp "${TMPDIR:-/tmp}/convert-interrupt.XXXXXX")

cleanup() {
    # If this script is stopped, do not leave a converter writing 4.9 GB.
    if [ -n "$CONVERTER_PID" ] && kill -0 "$CONVERTER_PID" 2>/dev/null; then
        kill -TERM "$CONVERTER_PID" 2>/dev/null
        wait "$CONVERTER_PID" 2>/dev/null
    fi
    rm -f "$LOG"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
    echo "FAIL: $*"
    FAILURES=$((FAILURES + 1))
}
finish() {
    if [ "$FAILURES" -eq 0 ]; then
        echo "CONVERT-INTERRUPT TESTS: all passed"
        exit 0
    fi
    echo "CONVERT-INTERRUPT TESTS: $FAILURES failed"
    exit 1
}
hash_of() { local s; s=$(sha256sum -- "$1") && echo "${s%% *}"; }
inode_of() { stat -c %i -- "$1"; }
# Temp files of either converter left in the output directory, one per line.
temp_files() { find "$OUT_DIR" -maxdepth 1 -name '.*.tmp-*' -printf '%f\n'; }

# check_unchanged <label>: the Weight_File still has the hash and inode of step 1.
check_unchanged() {
    local label=$1 h i
    if [ ! -f "$WEIGHTS" ]; then
        fail "$label: $WEIGHTS is missing"
        return
    fi
    h=$(hash_of "$WEIGHTS")
    i=$(inode_of "$WEIGHTS")
    [ "$h" = "$H0" ] || fail "$label: $WEIGHTS hash changed: before $H0, after $h"
    [ "$i" = "$I0" ] || fail "$label: $WEIGHTS inode changed: before $I0, after $i"
}
check_no_temp() {
    local label=$1 left
    left=$(temp_files)
    [ -z "$left" ] || fail "$label: temporary file left in $OUT_DIR: $left"
}

# Pre-checks.
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    echo "FAIL: $WEIGHTS and $TOKENIZER must exist; run 'make convert' first"
    FAILURES=1
    finish
fi
stale=$(temp_files)
if [ -n "$stale" ]; then
    echo "FAIL: stale temporary files in $OUT_DIR before the test: $stale"
    FAILURES=1
    finish
fi

# 1. The state every later step must leave intact.
SIZE=$(stat -c %s -- "$WEIGHTS")
H0=$(hash_of "$WEIGHTS")
I0=$(inode_of "$WEIGHTS")
HT0=$(hash_of "$TOKENIZER")
echo "before: $WEIGHTS size $SIZE sha256 $H0 inode $I0"
echo "before: $TOKENIZER sha256 $HT0"

# 2. and 3. SIGTERM in the middle of the write.
echo "convert-interrupt: SIGTERM after the temporary file exceeds $THRESHOLD bytes"
"$PY" -m tools.convert_weights >"$LOG" 2>&1 &
CONVERTER_PID=$!
TMP="$OUT_DIR/.weights.bin.tmp-$CONVERTER_PID"
polls=0
tmp_size=0
while :; do
    tmp_size=$(stat -c %s -- "$TMP" 2>/dev/null || echo 0)
    [ "$tmp_size" -gt "$THRESHOLD" ] && break
    if ! kill -0 "$CONVERTER_PID" 2>/dev/null; then
        break
    fi
    polls=$((polls + 1))
    if [ "$polls" -ge "$POLL_LIMIT" ]; then
        break
    fi
    sleep "$POLL"
done
if [ "$tmp_size" -le "$THRESHOLD" ]; then
    fail "sigterm: $TMP never exceeded $THRESHOLD bytes (last size $tmp_size, $polls polls)"
    sed 's/^/  converter: /' "$LOG"
    cleanup
    CONVERTER_PID=
    finish
fi
echo "sigterm: $TMP is $tmp_size bytes, sending SIGTERM to pid $CONVERTER_PID"
kill -TERM "$CONVERTER_PID"
wait "$CONVERTER_PID"
st=$?
CONVERTER_PID=
sed 's/^/  converter: /' "$LOG"
[ "$st" -eq 143 ] || fail "sigterm: exit status $st, expected 143"
grep -q -x -F "WEIGHTS: interrupted by signal 15" "$LOG" \
    || fail "sigterm: no 'WEIGHTS: interrupted by signal 15' line"
[ ! -e "$TMP" ] || fail "sigterm: $TMP still exists"
check_no_temp sigterm
check_unchanged sigterm
echo "sigterm: exit status $st"

# 4. Free space one byte short: refused before the temporary file is created.
FAKE=$((SIZE - 1))
echo "convert-interrupt: COBOTRON_FAKE_FREE_BYTES=$FAKE"
COBOTRON_FAKE_FREE_BYTES=$FAKE "$PY" -m tools.convert_weights >"$LOG" 2>&1 &
CONVERTER_PID=$!
seen=
while kill -0 "$CONVERTER_PID" 2>/dev/null; do
    now=$(temp_files)
    [ -n "$now" ] && seen="$seen $now"
    sleep "$POLL"
done
wait "$CONVERTER_PID"
st=$?
CONVERTER_PID=
sed 's/^/  converter: /' "$LOG"
[ "$st" -ne 0 ] || fail "free-space: exit status 0, expected non-zero"
grep -q -F "need $SIZE bytes, available $FAKE bytes" "$LOG" \
    || fail "free-space: no 'need $SIZE bytes, available $FAKE bytes' in the output"
[ -z "$seen" ] || fail "free-space: temporary file appeared during the run:$seen"
check_no_temp free-space
check_unchanged free-space
echo "free-space: exit status $st"

# 5. The small-file part of Property 7.
echo "convert-interrupt: tests/python/check_atomic.py"
"$PY" tests/python/check_atomic.py >"$LOG" 2>&1
st=$?
sed 's/^/  check_atomic: /' "$LOG"
last=$(grep -v '^[[:space:]]*$' "$LOG" | tail -n 1)
[ "$st" -eq 0 ] && [ "$last" = "CHECK-ATOMIC: ok" ] \
    || fail "check_atomic: exit status $st, last line '$last'"

# The other converted file was never touched either.
ht=$(hash_of "$TOKENIZER")
[ "$ht" = "$HT0" ] || fail "$TOKENIZER hash changed: before $HT0, after $ht"
echo "after: $WEIGHTS sha256 $(hash_of "$WEIGHTS") inode $(inode_of "$WEIGHTS")"
finish
