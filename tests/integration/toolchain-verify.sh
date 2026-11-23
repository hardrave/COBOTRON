#!/usr/bin/env bash
# Failure-path smoke test for toolchain/build-toolchain.sh (M7b task 1.2,
# Requirements 1.3, 1.4, 2.6).
#
# This drives the script's download/verify/unpack helpers in isolation through
# the COBOTRON_TC_* testing overrides it exposes (an isolated work dir, a wrong
# checksum file, an unreachable URL) and the COBOTRON_TC_SELFTEST hook, which
# runs only the named helper steps and exits. It therefore NEVER re-downloads
# the real GnuCOBOL tarball and NEVER configures or builds the compiler, so the
# gate stays fast (small dummy tarballs, no network, no build).
#
# Cases:
#   1. Checksum mismatch (R1.3): a cached dummy tarball plus a deliberately
#      wrong pinned value; verify must name BOTH the computed and the pinned
#      SHA-256, exit non-zero, and unpack nothing.
#   2. Download failure (R1.4): an unreachable source with an empty work dir;
#      download must write a download-failure diagnostic, exit non-zero, and
#      leave no tarball, no computed hash, and no unpacked tree.
#   3. Re-unpack wipe (R2.6): a populated work tree plus a fresh dummy tarball;
#      unpack must remove the old files first, so a stale sentinel is gone and
#      the fresh contents are present.
#
# M7b task 8.1 (Requirements 3.4, 3.5, 3.6, 3.7, 3.8) adds three fast checks of
# the committed patch artifact and its README; none re-downloads the tarball or
# rebuilds the compiler:
#   4. Patch scope (R3.6, R3.3): the patch modifies exactly cobc/flag.def,
#      cobc/typeck.c and cobc/codegen.c and adds no new file (no /dev/null
#      source hunk).
#   5. Patch applies clean (R3.4): extract only those three files from the
#      cached pristine tarball and `patch -p1` them with zero rejected or failed
#      hunks. Skipped (not failed) when the cached tarball is absent, so a fresh
#      clone that has not run `make toolchain` yet still passes the other cases.
#   6. README content (R3.5, R3.7, R3.8): the Patch_Readme names the
#      -fnative-float flag, lists exactly the three modified files, names the
#      four Covered_Intrinsics (FUNCTION EXP/SQRT/SIN/COS) lowered to the C
#      library exp/sqrt/sin/cos, documents the IEEE-754-vs-decimal semantics
#      (including that a Covered_Intrinsic is evaluated by the C library function
#      in place of the decimal intrinsic runtime), and states the GPL-3.0
#      license.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/toolchain/build-toolchain.sh"
PATCH="$ROOT/toolchain/native-float.patch"
README="$ROOT/toolchain/native-float.README.md"
TARBALL="$ROOT/toolchain/work/gnucobol-3.2.tar.xz"
mkdir -p "$ROOT/build"
TMP="$(mktemp -d "$ROOT/build/toolchain-verify.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

FAILURES=0
CASES=0
CASE=""
OUT=""
STATUS=0

fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
    BEFORE=$FAILURES
}
expect_nonzero() {
    [ "$STATUS" -ne 0 ] || fail "exit status 0, expected non-zero"
}
expect_zero() {
    [ "$STATUS" -eq 0 ] || fail "exit status $STATUS, expected 0"
}
expect_text() {
    grep -qF -- "$1" <<< "$OUT" || fail "missing text: $1"
}
expect_no_text() {
    ! grep -qF -- "$1" <<< "$OUT" || fail "unexpected text: $1"
}
show_on_failure() {
    if [ "$FAILURES" -gt "$BEFORE" ]; then
        printf '%s\n' "--- output of [$CASE] (status $STATUS) ---" "$OUT" "---"
    fi
}

# ---------------------------------------------- 1. checksum mismatch (R1.3)
new_case "checksum mismatch names both hashes and does not unpack"
w1="$TMP/mismatch/work"
mkdir -p "$w1"
# A cached dummy tarball so download short-circuits to it (no network) and
# verify hashes it. Its real SHA-256 is the "computed" value the diagnostic
# must report.
printf 'this is not the real gnucobol source\n' > "$w1/gnucobol-3.2.tar.xz"
computed="$(sha256sum "$w1/gnucobol-3.2.tar.xz" | awk '{print $1}')"
# A deliberately wrong pinned checksum.
wrong_pin="0000000000000000000000000000000000000000000000000000000000000000"
sha1="$TMP/mismatch/wrong.sha256"
printf '%s  gnucobol-3.2.tar.xz\n' "$wrong_pin" > "$sha1"
OUT="$(COBOTRON_TC_WORK="$w1" COBOTRON_TC_SHA_FILE="$sha1" \
       COBOTRON_TC_SELFTEST="download verify unpack" \
       bash "$SCRIPT" ref 2>&1)"
STATUS=$?
expect_nonzero
expect_text "CHECKSUM MISMATCH"
expect_text "$computed"          # the computed SHA-256 is named
expect_text "$wrong_pin"         # the pinned SHA-256 is named
# No unpack, no build: the source tree was never created.
[ ! -d "$w1/gnucobol-3.2" ] || fail "an unpacked source tree exists after mismatch"
expect_no_text "unpacking"
expect_no_text "configuring"
show_on_failure

# ---------------------------------------------- 2. download failure (R1.4)
new_case "download failure diagnostic, no hashing or unpack"
w2="$TMP/download/work"
mkdir -p "$w2"
# Point the URL at a local file that does not exist: both curl and wget fail
# on it immediately (no DNS, no network wait), and the work dir has no cached
# tarball, so download must actually fail.
bad_url="file://$TMP/download/nonexistent-source.tar.xz"
OUT="$(COBOTRON_TC_WORK="$w2" COBOTRON_TC_URL="$bad_url" \
       COBOTRON_TC_SELFTEST="download verify unpack" \
       bash "$SCRIPT" ref 2>&1)"
STATUS=$?
expect_nonzero
expect_text "DOWNLOAD FAILED"
# No tarball was placed, nothing was hashed, nothing was unpacked.
[ ! -f "$w2/gnucobol-3.2.tar.xz" ] || fail "a tarball exists after a failed download"
[ ! -d "$w2/gnucobol-3.2" ] || fail "an unpacked source tree exists after a failed download"
expect_no_text "checksum OK"
expect_no_text "unpacking"
show_on_failure

# ---------------------------------------------- 3. re-unpack wipe (R2.6)
new_case "re-unpack removes the old work tree first"
w3="$TMP/wipe/work"
mkdir -p "$w3/gnucobol-3.2"
# A stale sentinel in the populated tree; it must be gone after the re-unpack.
printf 'stale\n' > "$w3/gnucobol-3.2/STALE-SENTINEL"
# A fresh dummy tarball that unpacks to a gnucobol-3.2/ dir (so the helper's
# "did the unpack produce the source dir" check passes). Uncompressed tar is
# fine: the script unpacks with `tar -xf`, which autodetects the format.
stage="$TMP/wipe/stage"
mkdir -p "$stage/gnucobol-3.2"
printf 'fresh\n' > "$stage/gnucobol-3.2/FRESH"
tar -C "$stage" -cf "$w3/gnucobol-3.2.tar.xz" gnucobol-3.2
OUT="$(COBOTRON_TC_WORK="$w3" COBOTRON_TC_SELFTEST="unpack" \
       bash "$SCRIPT" ref 2>&1)"
STATUS=$?
expect_zero
expect_text "removing existing"
[ ! -e "$w3/gnucobol-3.2/STALE-SENTINEL" ] || fail "stale sentinel survived the re-unpack"
[ -f "$w3/gnucobol-3.2/FRESH" ] || fail "fresh tarball contents missing after unpack"
show_on_failure

# ------------------------------------------- 4. patch scope (R3.6, R3.3)
new_case "patch modifies only the three pre-existing files and adds none"
if [ ! -f "$PATCH" ]; then
    fail "patch file missing: $PATCH"
else
    # The modified files are the `+++ b/<path>` targets of the unified diff.
    targets="$(sed -n 's|^+++ b/||p' "$PATCH" | sort)"
    expected="$(printf '%s\n' cobc/codegen.c cobc/flag.def cobc/typeck.c)"
    if [ "$targets" != "$expected" ]; then
        fail "patch targets are not exactly the three files; got: $(echo $targets)"
    fi
    # A new file would show a `--- /dev/null` source hunk; there must be none.
    if grep -q '^--- /dev/null' "$PATCH"; then
        fail "patch adds a new file (--- /dev/null present)"
    fi
    # Belt and braces: exactly three source and three target file headers.
    n_src="$(grep -c '^--- ' "$PATCH")"
    n_dst="$(grep -c '^+++ ' "$PATCH")"
    [ "$n_src" = "3" ] || fail "expected 3 '--- ' headers, found $n_src"
    [ "$n_dst" = "3" ] || fail "expected 3 '+++ ' headers, found $n_dst"
fi
show_on_failure

# ------------------------------------------ 5. patch applies clean (R3.4)
new_case "patch applies to the pristine source with zero rejects"
if [ ! -f "$PATCH" ]; then
    fail "patch file missing: $PATCH"
elif [ ! -f "$TARBALL" ]; then
    # No cached pristine source (fresh clone before `make toolchain`): skip the
    # apply check rather than download. The scope check above still ran.
    echo "SKIP [$CASE]: cached tarball $TARBALL absent; run 'make toolchain' first"
else
    ap="$TMP/apply/gnucobol-3.2"
    mkdir -p "$ap"
    # Extract only the three patched files from the cached pristine tarball.
    if ! tar -C "$TMP/apply" -xf "$TARBALL" \
            gnucobol-3.2/cobc/flag.def \
            gnucobol-3.2/cobc/typeck.c \
            gnucobol-3.2/cobc/codegen.c 2>/dev/null; then
        fail "could not extract the three files from $TARBALL"
    else
        OUT="$(cd "$ap" && patch -p1 --no-backup-if-mismatch < "$PATCH" 2>&1)"
        STATUS=$?
        expect_zero
        expect_text "patching file cobc/flag.def"
        expect_text "patching file cobc/typeck.c"
        expect_text "patching file cobc/codegen.c"
        expect_no_text "FAILED"    # a rejected hunk prints "Hunk #N ... FAILED"
        if find "$ap" -name '*.rej' | grep -q .; then
            fail "patch produced a .rej file (rejected hunk)"
        fi
    fi
    show_on_failure
fi

# ------------------------ 6. README content (R3.5, R3.7, R3.8)
new_case "README names the flag, files, intrinsics, semantics and license"
if [ ! -f "$README" ]; then
    fail "README missing: $README"
else
    OUT="$(cat "$README")"
    expect_text "-fnative-float"                 # R3.5: names the flag
    expect_text "cobc/flag.def"                  # R3.6: lists the three files
    expect_text "cobc/typeck.c"
    expect_text "cobc/codegen.c"
    # R3.5: names the four Covered_Intrinsics and the C library calls they
    # lower to (so item 7 no longer says "no intrinsic FUNCTION reference").
    expect_text "Covered_Intrinsic"
    expect_text "FUNCTION EXP"
    expect_text "FUNCTION SQRT"
    expect_text "FUNCTION SIN"
    expect_text "FUNCTION COS"
    expect_text "exp(x)"                          # the C library targets
    expect_text "sqrt(x)"
    expect_text "sin(x)"
    expect_text "cos(x)"
    expect_text "IEEE-754"                        # R3.7: native semantics
    expect_text "arbitrary-precision decimal"     # R3.7: vs decimal path
    # R3.7: a Covered_Intrinsic is evaluated by the C library function in place
    # of the decimal intrinsic runtime.
    expect_text "decimal intrinsic runtime"
    expect_text "GPL-3.0"                         # R3.8: license
fi
show_on_failure

# ---------------------------------------------------------------- result
echo "TOOLCHAIN-VERIFY: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "TOOLCHAIN TESTS: FAILED"
    exit 1
fi
echo "TOOLCHAIN TESTS: all passed"
exit 0
