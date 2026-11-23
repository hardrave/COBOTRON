#!/usr/bin/env bash
#
# build-toolchain.sh MODE
#
# Reproducibly build the COBOTRON toolchain compiler (GnuCOBOL 3.2 `cobc`) from
# a verified pristine release source. `cobc` is GnuCOBOL's COBOL-to-C compiler
# driver; M7b patches it so it can emit native C `double`/`float` arithmetic
# instead of the arbitrary-precision decimal runtime for the float hot path.
#
# MODE is one of:
#   ref      reference build: pristine source, NO patch, installed into
#            build/toolchain-ref. The byte-for-byte baseline for the flag-off
#            codegen comparison (R6.2).
#   patched  reproducible build: download -> verify -> wipe -> unpack -> apply
#            toolchain/native-float.patch -> configure -> make -> install into
#            build/toolchain, then verify `cobc` accepts -fnative-float (R8.6,
#            R8.7). The patch is created in task 8.1; until it exists this mode
#            aborts with a "patch not yet generated" diagnostic.
#   dev      development build: incremental `make && make install` from the
#            already-configured work tree into build/toolchain. Skips download,
#            verify, wipe, and the patch so a compiler-source edit relinks `cobc`
#            in seconds. The native-float flag is verified as a WARNING here, not
#            a hard failure: until the patch adds the flag (task 2.1) a dev build
#            of pristine source does not accept it, and the dev gate must still
#            complete.
#
# A patched 3.2 `cobc` links libcob.so.4, which differs from the system 3.1.2
# libcob, so binaries it produces need a runtime search path (rpath) to
# build/toolchain/lib. That rpath is wired into the Makefile in task 6.1; this
# script only builds and installs the compiler and its libcob.
#
# License of the produced compiler: GPL-3.0 (GnuCOBOL's own license).

set -euo pipefail

MODE="${1:-}"
case "$MODE" in
  ref|patched|dev) ;;
  *)
    echo "build-toolchain.sh: usage: build-toolchain.sh {ref|patched|dev}" >&2
    exit 2
    ;;
esac

# Resolve the repository root (the parent of toolchain/, where this script
# lives) so every path below is relative to it regardless of the caller's cwd.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
cd "$ROOT"

# Work tree, source checksum file, and download URL. Each carries a
# COBOTRON_TC_* override used ONLY by tests/integration/toolchain-verify.sh to
# drive the download/verify/unpack failure paths against an isolated work dir,
# a deliberately wrong checksum, or an unreachable URL, without touching the
# real cached tarball or building the compiler. The overrides are unset in
# normal use, so the three real modes below behave exactly as before.
WORK="${COBOTRON_TC_WORK:-toolchain/work}"
SRC="$WORK/gnucobol-3.2"
TARBALL="$WORK/gnucobol-3.2.tar.xz"
SHA_FILE="${COBOTRON_TC_SHA_FILE:-toolchain/gnucobol-3.2.sha256}"
PATCH="toolchain/native-float.patch"
TARBALL_URL="${COBOTRON_TC_URL:-https://downloads.sourceforge.net/project/gnucobol/gnucobol/3.2/gnucobol-3.2.tar.xz}"

case "$MODE" in
  ref) PREFIX="build/toolchain-ref" ;;
  *)   PREFIX="build/toolchain" ;;
esac
ABS_PREFIX="$ROOT/$PREFIX"
COBC="$ABS_PREFIX/bin/cobc"

JOBS=$(nproc 2>/dev/null || echo 1)

# The pinned SHA-256 of the pristine tarball (first field of the checksum file).
PINNED=$(awk 'NF {print $1; exit}' "$SHA_FILE")

# --- helpers --------------------------------------------------------------

download_tarball() {
  # R1.1: fetch the pristine source into toolchain/work/. If a cached tarball is
  # already present we leave it for verify_checksum to confirm; we only reach
  # the network when it is missing. R1.4: on retrieval failure write a
  # download-failure diagnostic and exit non-zero WITHOUT hashing/unpacking.
  if [ -f "$TARBALL" ]; then
    echo "build-toolchain: using cached $TARBALL"
    return 0
  fi
  mkdir -p "$WORK"
  echo "build-toolchain: downloading $TARBALL_URL"
  local tmp="$TARBALL.part"
  rm -f "$tmp"
  local ok=1
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 2 -o "$tmp" "$TARBALL_URL" && ok=0 || ok=1
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$tmp" "$TARBALL_URL" && ok=0 || ok=1
  else
    echo "build-toolchain: DOWNLOAD FAILED: neither curl nor wget is available" >&2
    rm -f "$tmp"
    exit 1
  fi
  if [ "$ok" -ne 0 ] || [ ! -s "$tmp" ]; then
    echo "build-toolchain: DOWNLOAD FAILED: could not retrieve $TARBALL_URL" >&2
    echo "build-toolchain: no checksum computed, no unpack, no build" >&2
    rm -f "$tmp"
    exit 1
  fi
  mv "$tmp" "$TARBALL"
}

verify_checksum() {
  # R1.2: compute the SHA-256 of the downloaded tarball and compare with the
  # pinned value. R1.3: on mismatch name BOTH values and exit non-zero without
  # unpacking or building.
  if [ ! -f "$TARBALL" ]; then
    echo "build-toolchain: DOWNLOAD FAILED: $TARBALL is missing after download" >&2
    exit 1
  fi
  local computed
  computed=$(sha256sum "$TARBALL" | awk '{print $1}')
  if [ "$computed" != "$PINNED" ]; then
    echo "build-toolchain: CHECKSUM MISMATCH for $TARBALL" >&2
    echo "build-toolchain:   computed SHA-256: $computed" >&2
    echo "build-toolchain:   pinned   SHA-256: $PINNED" >&2
    echo "build-toolchain: refusing to unpack or build an unverified source" >&2
    exit 1
  fi
  echo "build-toolchain: checksum OK ($computed)"
}

unpack_source() {
  # R1.5/R2.1/R2.2/R2.6: on a verified tarball, wipe any existing unpacked tree
  # so the result matches the tarball exactly, then unpack into toolchain/work/.
  if [ -e "$SRC" ]; then
    echo "build-toolchain: removing existing $SRC before unpacking"
    rm -rf "$SRC"
  fi
  echo "build-toolchain: unpacking $TARBALL into $WORK/"
  tar -C "$WORK" -xf "$TARBALL"
  if [ ! -d "$SRC" ]; then
    echo "build-toolchain: unpack did not produce $SRC" >&2
    exit 1
  fi
}

apply_patch() {
  # R6.2: ref skips the patch; patched applies the single committed patch. Until
  # task 8.1 produces it, abort with a clear diagnostic rather than silently
  # building pristine source as if it were patched.
  if [ ! -f "$PATCH" ]; then
    echo "build-toolchain: patch not yet generated: $PATCH does not exist" >&2
    echo "build-toolchain: the native-float patch is produced in task 8.1;" >&2
    echo "build-toolchain: use 'make toolchain-dev' for the in-place dev build" >&2
    echo "build-toolchain: until the patch exists." >&2
    exit 1
  fi
  echo "build-toolchain: applying $PATCH"
  ( cd "$SRC" && patch -p1 < "$ROOT/$PATCH" )
}

# COBOTRON needs only the compiler and its runtime pieces from this tree, not
# the GnuCOBOL documentation. Every native-float edit touches a help source
# (flag.def, help.c, ...), which makes GnuCOBOL's build regenerate its
# documentation from scratch: cobc/Makefile rebuilds the cobc.1 man page with
# help2man, and doc/Makefile rebuilds cbhelp.tex / gnucobol.info with
# cobcinfo.sh, makeinfo and texi2dvi. None of those tools are COBOTRON toolchain
# dependencies, so the regeneration fails. Two overrides keep the build to the
# compiler:
#   HELP2MAN=true  turns the man-page recipe into a no-op (`true` ignores its
#                  arguments and exits 0).
#   SUBDIRS=...    drops the `doc` (and `tests`) subdirectories from the
#                  recursive build/install, leaving the full list that produces
#                  a working installed cobc + libcob + runtime config/copybooks.
# The pinned 3.2 source's full SUBDIRS is
# `. lib libcob bin cobc config copy po extras doc tests`; we build everything
# except doc and tests.
MAKE_OVERRIDES=(HELP2MAN=true 'SUBDIRS=. lib libcob bin cobc config copy po extras')

configure_and_build() {
  # R2.3: configure with the mode's prefix, then build and install.
  echo "build-toolchain: configuring (prefix=$ABS_PREFIX)"
  ( cd "$SRC" && ./configure --prefix="$ABS_PREFIX" )
  echo "build-toolchain: building (make -j$JOBS)"
  make -C "$SRC" -j"$JOBS" "${MAKE_OVERRIDES[@]}"
  echo "build-toolchain: installing into $PREFIX"
  make -C "$SRC" install "${MAKE_OVERRIDES[@]}"
}

incremental_build() {
  # dev mode: reuse the already-configured tree. If it was never configured
  # (e.g. a developer wiped the tree) configure it once; otherwise GnuCOBOL's
  # own make rebuilds only the cobc object that changed and relinks cobc in
  # seconds.
  if [ ! -f "$SRC/Makefile" ]; then
    echo "build-toolchain: work tree not configured yet; configuring once"
    ( cd "$SRC" && ./configure --prefix="$ABS_PREFIX" )
  fi
  echo "build-toolchain: incremental build (make -j$JOBS)"
  make -C "$SRC" -j"$JOBS" "${MAKE_OVERRIDES[@]}"
  echo "build-toolchain: installing into $PREFIX"
  make -C "$SRC" install "${MAKE_OVERRIDES[@]}"
}

# Returns 0 if the just-built cobc accepts -fnative-float, 1 otherwise.
accepts_native_float() {
  local probe
  probe=$(mktemp --suffix=.cob)
  printf 'IDENTIFICATION DIVISION.\nPROGRAM-ID. PROBE.\nPROCEDURE DIVISION.\n    STOP RUN.\n' > "$probe"
  local rc=1
  if "$COBC" -free -fsyntax-only -fnative-float "$probe" >/dev/null 2>&1; then
    rc=0
  fi
  rm -f "$probe"
  return $rc
}

# Testing hook (see tests/integration/toolchain-verify.sh). When
# COBOTRON_TC_SELFTEST names a space-separated list of helper steps, run only
# those helpers against the COBOTRON_TC_* overrides and exit, so the
# download/verify/unpack failure paths can be checked without downloading the
# real source or configuring and building the compiler. A helper's own `exit`
# on failure propagates as the script's exit status; the hook is unset in
# normal use, so the three real modes below are unaffected.
if [ -n "${COBOTRON_TC_SELFTEST:-}" ]; then
  for step in $COBOTRON_TC_SELFTEST; do
    case "$step" in
      download) download_tarball ;;
      verify)   verify_checksum ;;
      unpack)   unpack_source ;;
      *)
        echo "build-toolchain: unknown selftest step: $step" >&2
        exit 2
        ;;
    esac
  done
  exit 0
fi

# --- drive the selected mode ---------------------------------------------

case "$MODE" in
  ref)
    download_tarball
    verify_checksum
    unpack_source
    configure_and_build
    "$COBC" --version | head -1
    echo "TOOLCHAIN-REF: $COBC ready"
    ;;

  patched)
    download_tarball
    verify_checksum
    unpack_source
    apply_patch
    configure_and_build
    if accepts_native_float; then
      "$COBC" --version | head -1
      echo "TOOLCHAIN: patched cobc built, -fnative-float verified"
    else
      # R8.7: a patched build that does not accept the flag is a hard failure.
      echo "build-toolchain: FAILED: patched cobc does not accept -fnative-float" >&2
      exit 1
    fi
    ;;

  dev)
    incremental_build
    "$COBC" --version | head -1
    if accepts_native_float; then
      echo "build-toolchain: -fnative-float accepted"
    else
      # The flag is added by the patch (task 2.1). Before that, a dev build of
      # pristine source will not accept it; warn and let the dev gate pass.
      echo "build-toolchain: WARNING: -fnative-float not accepted yet" \
           "(expected until the native-float patch is applied)" >&2
    fi
    echo "TOOLCHAIN-DEV: $PREFIX/bin/cobc ready"
    ;;
esac
