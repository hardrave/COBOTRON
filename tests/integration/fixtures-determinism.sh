#!/usr/bin/env bash
# Fixtures determinism test (Requirement 16 criterion 7, idempotence).
#
# Runs `make fixtures` twice in place on the same Checkpoint and Venv, in
# different environments, the same way convert-determinism.sh does:
#   run 1: TZ=UTC LC_ALL=C, the real host name;
#   run 2: TZ=Pacific/Auckland LC_ALL=C.UTF-8, inside an unprivileged user+UTS
#          namespace (`unshare --user --map-root-user --uts`) whose host name
#          is set to a distinctive random value.
# Run 2 uses a fake host name because a real one can be too short to search
# for (this machine's is one letter, which occurs in any English text).
#
# The second run generates content identical to the existing file, so
# write_fixture rewrites the same bytes through a temp file and a rename
# (Requirement 16 criterion 10, "every other case"); a fixture that differs
# makes `make fixtures` exit 1, which this test reports with the run's output.
#
# Checks: both runs exit 0 with the acceptance line followed by the
# tokenizer line; the SHA-256 of tests/fixtures/acceptance.json is equal
# after both runs; its inode changed in run 2 (rewritten by rename); the file
# is valid UTF-8 and equals its canonical serialization (sorted keys,
# two-space indent, exactly one final newline); it contains no ISO-style
# timestamp, neither the fake nor (when at least 6 bytes) the real host name,
# and neither the repository path, $HOME nor /tmp/.
#
# Each run loads the float32 model (about 30 s, peak RSS about 7.4 GB), so
# this test runs only under `make test-fixtures-determinism`, not `make test`.
# Leaves the fixtures in place; they end byte-identical when the test passes.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1
FIXTURE=tests/fixtures/acceptance.json
PY=.venv/bin/python
MIN_HOST_LEN=6
FAKE_HOST="cobotron-det-host-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
FAILURES=0
fail() {
    echo "FAIL: $*"
    FAILURES=$((FAILURES + 1))
}
finish() {
    if [ "$FAILURES" -eq 0 ]; then
        echo "FIXTURES-DETERMINISM TESTS: all passed"
        exit 0
    fi
    echo "FIXTURES-DETERMINISM TESTS: $FAILURES failed"
    exit 1
}
hash_of() { local s; s=$(sha256sum -- "$1") && echo "${s%% *}"; }
inode_of() { stat -c %i -- "$1"; }
# run_fixtures <label> <command...>: run make fixtures and require exit 0,
# last line `FIXTURES: tokenizer-cases.json (...)` and the line before it
# `FIXTURES: acceptance.json (...)`. The output streams to the terminal as it
# arrives, so a failing run's output is already shown above the FAIL line.
run_fixtures() {
    local label=$1 log st last prev
    shift
    log=$(mktemp "${TMPDIR:-/tmp}/fixtures-determinism.XXXXXX")
    "$@" 2>&1 | tee "$log"
    st=${PIPESTATUS[0]}
    last=$(grep -v '^[[:space:]]*$' "$log" | tail -n 1)
    prev=$(grep -v '^[[:space:]]*$' "$log" | tail -n 2 | head -n 1)
    rm -f "$log"
    if [ "$st" -ne 0 ] || [[ "$last" != "FIXTURES: tokenizer-cases.json ("* ]] ||
        [[ "$prev" != "FIXTURES: acceptance.json ("* ]]; then
        fail "$label: make fixtures exit status $st, last line '$last' (output above)"
        finish
    fi
}
if [ ! -f "$FIXTURE" ]; then
    fail "$FIXTURE missing; run make fixtures first (this test never creates it)"
    finish
fi
# Pre-checks: the namespace and the time zone must really differ, or run 2
# would silently repeat run 1.
got=$(unshare --user --map-root-user --uts sh -c 'hostname "$1" && hostname' _ "$FAKE_HOST" 2>&1)
if [ "$got" != "$FAKE_HOST" ]; then
    fail "unshare --user --uts cannot set a host name (got '$got'); unprivileged user namespaces are needed"
    finish
fi
if [ "$(TZ=Pacific/Auckland date +%z)" = "$(TZ=UTC date +%z)" ]; then
    fail "TZ=Pacific/Auckland has the UTC offset; install tzdata"
    finish
fi
h0=$(hash_of "$FIXTURE")
echo "before:  $FIXTURE sha256 $h0"
echo "fixtures-determinism: run 1 (TZ=UTC LC_ALL=C, host $(hostname))"
run_fixtures "run 1" env TZ=UTC LC_ALL=C make -s --no-print-directory fixtures
h1=$(hash_of "$FIXTURE"); i1=$(inode_of "$FIXTURE")
echo "run 1: $FIXTURE sha256 $h1 inode $i1"
echo "fixtures-determinism: run 2 (TZ=Pacific/Auckland LC_ALL=C.UTF-8, host $FAKE_HOST)"
run_fixtures "run 2" unshare --user --map-root-user --uts \
    sh -c 'hostname "$1" && exec env TZ=Pacific/Auckland LC_ALL=C.UTF-8 make -s --no-print-directory fixtures' _ "$FAKE_HOST"
h2=$(hash_of "$FIXTURE"); i2=$(inode_of "$FIXTURE")
echo "run 2: $FIXTURE sha256 $h2 inode $i2"
[ "$h1" = "$h2" ] || fail "$FIXTURE: hashes-equal: run 1 $h1, run 2 $h2"
[ "$i1" != "$i2" ] || fail "$FIXTURE: inode-changed: inode $i1 unchanged after run 2 (not rewritten by rename)"
# Canonical form: valid UTF-8 JSON that equals serialize() of itself.
canon=$(env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache "$PY" -c '
import json, sys
from tools.make_fixtures import serialize
raw = open(sys.argv[1], "rb").read()
try:
    obj = json.loads(raw.decode("utf-8"))
except (UnicodeDecodeError, ValueError) as e:
    print(f"not UTF-8 JSON: {e}")
    sys.exit(0)
if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
    print("does not end with exactly one newline")
elif raw != serialize(obj):
    print("bytes differ from sorted-keys two-space-indent serialization")
else:
    print("ok")
' "$FIXTURE" 2>&1)
[ "$canon" = ok ] || fail "$FIXTURE: canonical: $canon"
# No timestamps: ISO-like date-time or time-of-day values. The Pinned_Date
# ("26 Jul 2024") is a fixed input, not a timestamp, and does not match.
if grep -E -q '[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}|[0-9]{2}:[0-9]{2}:[0-9]{2}' -- "$FIXTURE"; then
    fail "$FIXTURE: no-timestamp: $(grep -E -o '[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}|[0-9]{2}:[0-9]{2}:[0-9]{2}' -- "$FIXTURE" | head -n 1)"
fi
NEEDLES=("fake-host-name|$FAKE_HOST" "repository-path|$ROOT" "home-path|$HOME" "tmp-path|/tmp/")
real_host=$(hostname)
if [ "${#real_host}" -ge "$MIN_HOST_LEN" ]; then
    NEEDLES+=("host-name|$real_host")
else
    echo "NOTE: real host name '$real_host' is shorter than $MIN_HOST_LEN bytes; covered by the fake host name of run 2"
fi
for entry in "${NEEDLES[@]}"; do
    what=${entry%%|*}
    needle=${entry#*|}
    if grep -a -F -q -- "$needle" "$FIXTURE"; then
        fail "$FIXTURE: no-$what: '$needle' occurs in the file"
    fi
done
finish
