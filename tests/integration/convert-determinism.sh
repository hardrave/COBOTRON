#!/usr/bin/env bash
# Convert determinism test (Requirement 14 criteria 1 to 5, Property 21,
# cross-process part; the in-process part is in test_tokenizer_reader.py).
#
# Runs `make convert` twice in place, in different environments:
#   run 1: TZ=UTC LC_ALL=C, the real host name;
#   run 2: TZ=Pacific/Auckland LC_ALL=C.UTF-8, inside an unprivileged user+UTS
#          namespace (`unshare --user --map-root-user --uts`) whose host name
#          is set to a distinctive random value.
# Run 2 uses a fake host name because a real one can be too short to search
# for (this machine's is one letter, which occurs in any tensor name). A leak
# of the fake name would be unmistakable, and equal hashes across the two
# runs also show that the bytes do not depend on the host name.
#
# Checks: both runs exit 0 with `CONVERT: done`; both inodes changed (the
# converters rename a fresh temp file over the old one, so each run creates
# new files); both hashes equal; the fake host name, the real host name (when
# it is at least 6 bytes) and the absolute repository path occur neither in
# the first 19,200 bytes of the Weight_File (Weight_Header plus
# Tensor_Directory) nor anywhere in the Tokenizer_File.
#
# Needs about 5 GB free in models/ for the temp file of each run. Takes about
# 2 minutes. Leaves the regenerated files in models/cobotron/.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1
unset COBOTRON_FAKE_FREE_BYTES
WEIGHTS=models/cobotron/weights.bin
TOKENIZER=models/cobotron/tokenizer.bin
HEADER_BYTES=19200
MIN_HOST_LEN=6
FAKE_HOST="cobotron-det-host-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
FAILURES=0
fail() {
    echo "FAIL: $*"
    FAILURES=$((FAILURES + 1))
}
finish() {
    if [ "$FAILURES" -eq 0 ]; then
        echo "CONVERT-DETERMINISM TESTS: all passed"
        exit 0
    fi
    echo "CONVERT-DETERMINISM TESTS: $FAILURES failed"
    exit 1
}
hash_of() { local s; s=$(sha256sum -- "$1") && echo "${s%% *}"; }
inode_of() { stat -c %i -- "$1"; }
# occurs <file> <limit|all> <needle>: 0 if needle occurs in the region.
occurs() {
    local n
    if [ "$2" = all ]; then
        n=$(grep -a -F -c -- "$3" "$1")
    else
        n=$(head -c "$2" -- "$1" | grep -a -F -c -- "$3")
    fi
    [ "${n:-0}" -gt 0 ]
}
# run_convert <label> <command...>: run make convert, require exit 0 and a
# last line `CONVERT: done`; output goes to the terminal as it arrives.
run_convert() {
    local label=$1 log st last
    shift
    log=$(mktemp "${TMPDIR:-/tmp}/convert-determinism.XXXXXX")
    "$@" 2>&1 | tee "$log"
    st=${PIPESTATUS[0]}
    last=$(grep -v '^[[:space:]]*$' "$log" | tail -n 1)
    rm -f "$log"
    if [ "$st" -ne 0 ] || [ "$last" != "CONVERT: done" ]; then
        fail "$label: make convert exit status $st, last line '$last'"
        finish
    fi
}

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

echo "convert-determinism: run 1 (TZ=UTC LC_ALL=C, host $(hostname))"
run_convert "run 1" env TZ=UTC LC_ALL=C make -s --no-print-directory convert
h1_w=$(hash_of "$WEIGHTS"); h1_t=$(hash_of "$TOKENIZER")
i1_w=$(inode_of "$WEIGHTS"); i1_t=$(inode_of "$TOKENIZER")
echo "run 1: $WEIGHTS sha256 $h1_w inode $i1_w"
echo "run 1: $TOKENIZER sha256 $h1_t inode $i1_t"

echo "convert-determinism: run 2 (TZ=Pacific/Auckland LC_ALL=C.UTF-8, host $FAKE_HOST)"
run_convert "run 2" unshare --user --map-root-user --uts \
    sh -c 'hostname "$1" && exec env TZ=Pacific/Auckland LC_ALL=C.UTF-8 make -s --no-print-directory convert' _ "$FAKE_HOST"
h2_w=$(hash_of "$WEIGHTS"); h2_t=$(hash_of "$TOKENIZER")
i2_w=$(inode_of "$WEIGHTS"); i2_t=$(inode_of "$TOKENIZER")
echo "run 2: $WEIGHTS sha256 $h2_w inode $i2_w"
echo "run 2: $TOKENIZER sha256 $h2_t inode $i2_t"

[ "$i1_w" != "$i2_w" ] || fail "$WEIGHTS: inode-changed: inode $i1_w unchanged after run 2"
[ "$i1_t" != "$i2_t" ] || fail "$TOKENIZER: inode-changed: inode $i1_t unchanged after run 2"
[ "$h1_w" = "$h2_w" ] || fail "$WEIGHTS: hashes-equal: run 1 $h1_w, run 2 $h2_w"
[ "$h1_t" = "$h2_t" ] || fail "$TOKENIZER: hashes-equal: run 1 $h1_t, run 2 $h2_t"

NEEDLES=("fake-host-name|$FAKE_HOST" "repository-path|$ROOT")
real_host=$(hostname)
if [ "${#real_host}" -ge "$MIN_HOST_LEN" ]; then
    NEEDLES+=("host-name|$real_host")
else
    echo "NOTE: real host name '$real_host' is shorter than $MIN_HOST_LEN bytes; covered by the fake host name of run 2"
fi
for entry in "${NEEDLES[@]}"; do
    what=${entry%%|*}
    needle=${entry#*|}
    if occurs "$WEIGHTS" "$HEADER_BYTES" "$needle"; then
        fail "$WEIGHTS: no-$what: '$needle' occurs in the first $HEADER_BYTES bytes"
    fi
    if occurs "$TOKENIZER" all "$needle"; then
        fail "$TOKENIZER: no-$what: '$needle' occurs in the file"
    fi
done
finish
