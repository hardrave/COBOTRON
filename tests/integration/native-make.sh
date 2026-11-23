#!/usr/bin/env bash
# Build-system compiler-selection gate for the -fnative-float cobc patch
# (M7b task 6.1, Requirements 8.1-8.5; design "6. Makefile integration").
#
# Drives the project Makefile three ways through nested `make` invocations and,
# for each, checks the compiler and flags the Build_System selects plus a
# freshly built tiny binary:
#
#   Case 1 - patched present, no override (R8.1, R8.3, R8.4): the Makefile
#     selects build/toolchain/bin/cobc, COBFLAGS carries -fnative-float and the
#     -Wl,-rpath,<abspath build/toolchain/lib> linker directive, and a binary it
#     builds binds build/toolchain/lib/libcob.so.4 (ldd).
#   Case 2 - COBC=cobc forces stock (R8.5): the Makefile selects cobc, COBFLAGS
#     carries neither -fnative-float nor the toolchain rpath, and a binary it
#     builds does NOT bind the toolchain libcob, even though the patched
#     compiler is present.
#   Case 3 - no patched compiler (R8.2): with a bogus TOOLCHAIN_COBC path the
#     Makefile's `$(wildcard $(TOOLCHAIN_COBC))` presence test is empty, exactly
#     as on a machine that never ran `make toolchain`, so the Makefile falls
#     back to cobc with no flag and no rpath. This simulates absence without
#     deleting the real dev-built compiler.
#
# How the cases are driven: a throwaway fragment makefile (native-make.mk,
# written to a tempdir) adds two targets to the real Makefile via `-f Makefile
# -f <frag>`. `native-make-show` prints the selected $(COBC) and $(COBFLAGS);
# `native-make-probe` compiles a trivial probe with the Makefile's own
# $(COBC) $(COBFLAGS), exactly as the real COBOL rules do. The fragment lives
# only in the tempdir, so the committed Makefile gains no probe rule. cobc
# rejects a bare -Wl,...; -Q <arg> passes <arg> straight to the linker, which is
# how the libcob rpath reaches the produced binary (and ldd then proves it).
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TOOLCHAIN_COBC="$ROOT/build/toolchain/bin/cobc"
# The rpath points at the directory; ldd reports the resolved .so inside it.
TOOLCHAIN_LIBDIR="build/toolchain/lib"
TOOLCHAIN_LIBCOB="$TOOLCHAIN_LIBDIR/libcob.so.4"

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

# The patched compiler must be present for case 1; it is built by
# `make toolchain-dev` (git-ignored under build/). Fail clearly rather than
# silently skip the case that proves the patched-compiler selection.
if [ ! -x "$TOOLCHAIN_COBC" ]; then
    echo "FAIL: patched compiler not found at build/toolchain/bin/cobc"
    echo "      build it first with: make toolchain-dev"
    echo "NATIVE-MAKE TESTS: FAILED"
    exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The throwaway fragment makefile. The quoted here-doc keeps $(COBC)/$(COBFLAGS)
# literal for make; the recipe lines are TAB-indented as make requires. Single
# quotes around $(COBFLAGS) in the recipe preserve the inner "..." of the -Q
# linker arg verbatim, so the printed/compiled flags are exactly what make set.
FRAG="$WORK/native-make.mk"
cat > "$FRAG" <<'MK'
native-make-show:
	@printf '%s\n' '$(COBC)'
	@printf '%s\n' '$(COBFLAGS)'
native-make-probe:
	@$(COBC) $(COBFLAGS) -o '$(NM_BIN)' '$(NM_SRC)'
MK

# A trivial probe with a COMP-2 COMPUTE, so -fnative-float has a Covered_Statement
# to act on; it compiles under both compilers and binds libcob, so ldd can show
# which libcob the produced binary resolves.
PROBE="$WORK/nmprobe.cob"
cat > "$PROBE" <<'COB'
       IDENTIFICATION DIVISION.
       PROGRAM-ID. NMPROBE.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 X COMP-2.
       PROCEDURE DIVISION.
           COMPUTE X = 1.5 * 2.0
           DISPLAY X
           MOVE 0 TO RETURN-CODE
           STOP RUN.
COB

# Print the Makefile's selected COBC (line 1) and COBFLAGS (line 2) under the
# make overrides passed as arguments.
make_show() {
    make -C "$ROOT" --no-print-directory -f Makefile -f "$FRAG" "$@" native-make-show
}
# Build the probe through the Build_System with its selected compiler and flags.
# $1 = output binary; remaining args are make overrides (e.g. COBC=cobc).
make_probe() {
    local bin="$1"; shift
    make -C "$ROOT" --no-print-directory -f Makefile -f "$FRAG" "$@" \
        NM_BIN="$bin" NM_SRC="$PROBE" native-make-probe > "$bin.build.log" 2>&1
}

# ========================================================= Case 1: patched
new_case "patched compiler selected by default, flag and rpath applied (R8.1/8.3/8.4)"
SHOW="$(make_show 2>/dev/null)"
COBC_SEL="$(sed -n '1p' <<<"$SHOW")"
FLAGS_SEL="$(sed -n '2p' <<<"$SHOW")"
[ "$COBC_SEL" = "build/toolchain/bin/cobc" ] \
    || fail "selected COBC is '$COBC_SEL', want build/toolchain/bin/cobc (R8.1)"
grep -qF -- "-fnative-float" <<<"$FLAGS_SEL" \
    || fail "COBFLAGS does not carry -fnative-float (R8.3): $FLAGS_SEL"
grep -qF -- "-Wl,-rpath,$ROOT/$TOOLCHAIN_LIBDIR" <<<"$FLAGS_SEL" \
    || fail "COBFLAGS does not carry the libcob rpath (R8.4): $FLAGS_SEL"
BIN1="$WORK/probe-patched"
if make_probe "$BIN1"; then
    LDD1="$(ldd "$BIN1" 2>&1)"
    grep -qF -- "$TOOLCHAIN_LIBCOB" <<<"$LDD1" \
        || { fail "probe does not bind $TOOLCHAIN_LIBCOB (R8.4)"; echo "$LDD1" | grep -i libcob; }
else
    fail "probe failed to build with the patched compiler"
    cat "$BIN1.build.log"
fi

# ====================================================== Case 2: COBC=cobc
new_case "COBC=cobc forces stock, no flag, no rpath, even with patched present (R8.5)"
SHOW="$(make_show COBC=cobc 2>/dev/null)"
COBC_SEL="$(sed -n '1p' <<<"$SHOW")"
FLAGS_SEL="$(sed -n '2p' <<<"$SHOW")"
[ "$COBC_SEL" = "cobc" ] || fail "selected COBC is '$COBC_SEL', want cobc (R8.5)"
grep -qF -- "-fnative-float" <<<"$FLAGS_SEL" \
    && fail "COBFLAGS carries -fnative-float under COBC=cobc (R8.5): $FLAGS_SEL"
grep -qF -- "$TOOLCHAIN_LIBDIR" <<<"$FLAGS_SEL" \
    && fail "COBFLAGS carries the toolchain rpath under COBC=cobc (R8.5): $FLAGS_SEL"
BIN2="$WORK/probe-stock"
if make_probe "$BIN2" COBC=cobc; then
    LDD2="$(ldd "$BIN2" 2>&1)"
    grep -qF -- "build/toolchain" <<<"$LDD2" \
        && { fail "stock-built probe binds the toolchain libcob (R8.5)"; echo "$LDD2" | grep -i libcob; }
else
    fail "probe failed to build with the stock compiler"
    cat "$BIN2.build.log"
fi

# ============================================= Case 3: no patched compiler
new_case "no patched compiler falls back to stock, no flag, no rpath (R8.2)"
SHOW="$(make_show TOOLCHAIN_COBC=/nonexistent/cobc 2>/dev/null)"
COBC_SEL="$(sed -n '1p' <<<"$SHOW")"
FLAGS_SEL="$(sed -n '2p' <<<"$SHOW")"
[ "$COBC_SEL" = "cobc" ] || fail "fallback COBC is '$COBC_SEL', want cobc (R8.2)"
grep -qF -- "-fnative-float" <<<"$FLAGS_SEL" \
    && fail "COBFLAGS carries -fnative-float with no patched compiler (R8.2): $FLAGS_SEL"
grep -qF -- "$TOOLCHAIN_LIBDIR" <<<"$FLAGS_SEL" \
    && fail "COBFLAGS carries the toolchain rpath with no patched compiler (R8.2): $FLAGS_SEL"
BIN3="$WORK/probe-fallback"
if make_probe "$BIN3" TOOLCHAIN_COBC=/nonexistent/cobc; then
    LDD3="$(ldd "$BIN3" 2>&1)"
    grep -qF -- "build/toolchain" <<<"$LDD3" \
        && { fail "fallback probe binds the toolchain libcob (R8.2)"; echo "$LDD3" | grep -i libcob; }
else
    fail "probe failed to build in the fallback case"
    cat "$BIN3.build.log"
fi

# ----------------------------------------------------------------- result
echo "NATIVE-MAKE: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "NATIVE-MAKE TESTS: FAILED"
    exit 1
fi
echo "NATIVE-MAKE: compiler, flag and rpath selection correct"
exit 0
