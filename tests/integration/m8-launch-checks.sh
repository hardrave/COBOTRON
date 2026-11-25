#!/usr/bin/env bash
# M8 launcher environment-check gate (task 6.1).
#
# Fast, no model. It exercises the four environment checks the Launcher
# (scripts/cobotron-tui.sh) performs BEFORE it starts the binary -- the
# refusals that must each write a stderr diagnostic and exit non-zero without
# starting the binary (Requirement 15) -- plus a bash -n syntax check.
#
# The Launcher resolves its own paths relative to its location
# ("$(dirname "$0")/.."), so each case copies the real launcher into a
# throwaway sandbox ROOT with a controlled build/ and models/ layout and runs
# it there. That way the checks are exercised deterministically regardless of
# whether the real build/cobotron or the git-ignored models/ are present on
# this machine. Every case captures stdout to a file, so stdout is never a tty
# here: the binary and model checks come first (and fire in cases A and B),
# while case C arranges a present binary and model so the tty check is the one
# that fires.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

LAUNCHER="$ROOT/scripts/cobotron-tui.sh"

FAILURES=0
CASES=0
CASE=""
ST=0

fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
}
finish() {
    echo "M8-LAUNCH-CHECKS: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-LAUNCH-CHECKS TESTS: FAILED"
        exit 1
    fi
    echo "M8-LAUNCH-CHECKS TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-launch-checks.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- precondition: the launcher script must be present ----
new_case "launcher script present"
if [ ! -f "$LAUNCHER" ]; then
    fail "scripts/cobotron-tui.sh missing"
    finish
fi

# Build a sandbox ROOT that mirrors the layout the launcher expects. $kind
# selects which pieces exist: "none" = no binary, "nomodel" = binary only,
# "full" = binary + both model files. The launcher is copied to
# $sandbox/scripts/cobotron-tui.sh so its ROOT resolves to $sandbox.
make_sandbox() {
    local kind="$1"
    local sb
    sb="$(mktemp -d "$WORK/sandbox.XXXXXX")"
    mkdir -p "$sb/scripts" "$sb/build" "$sb/models/cobotron"
    cp "$LAUNCHER" "$sb/scripts/cobotron-tui.sh"
    chmod +x "$sb/scripts/cobotron-tui.sh"
    if [ "$kind" = "nomodel" ] || [ "$kind" = "full" ]; then
        # A stub executable binary. It is never actually run in these cases
        # (case B stops at the model check, case C at the tty check), so its
        # body only needs to be a valid, executable no-op.
        printf '#!/bin/sh\nexit 0\n' >"$sb/build/cobotron"
        chmod +x "$sb/build/cobotron"
    fi
    if [ "$kind" = "full" ]; then
        printf 'w' >"$sb/models/cobotron/weights.bin"
        printf 't' >"$sb/models/cobotron/tokenizer.bin"
    fi
    printf '%s\n' "$sb"
}

# ============================================= R15.2 binary missing / bogus path
new_case "missing/bogus binary exits non-zero with a diagnostic"
SB="$(make_sandbox none)"
ERR="$WORK/none.err"
"$SB/scripts/cobotron-tui.sh" >/dev/null 2>"$ERR"
ST=$?
[ "$ST" -ne 0 ] || fail "expected non-zero exit, got 0"
if [ ! -s "$ERR" ]; then
    fail "expected a stderr diagnostic, got none"
fi

# ================================================= R15.3 model file(s) missing
new_case "missing model file exits non-zero with a diagnostic"
SB="$(make_sandbox nomodel)"
ERR="$WORK/nomodel.err"
"$SB/scripts/cobotron-tui.sh" >/dev/null 2>"$ERR"
ST=$?
[ "$ST" -ne 0 ] || fail "expected non-zero exit, got 0"
if ! grep -qiF "model" "$ERR"; then
    fail "stderr does not mention the model files (stderr: $(head -c 200 "$ERR"))"
fi

# ================================= R15.4 stdout not a terminal (piped stdout)
# Binary and both model files exist, so the binary and model checks pass; with
# stdout captured to a file the tty check is the one that refuses.
new_case "piped stdout (not a tty) exits non-zero with a diagnostic"
SB="$(make_sandbox full)"
ERR="$WORK/notty.err"
"$SB/scripts/cobotron-tui.sh" >/dev/null 2>"$ERR"
ST=$?
[ "$ST" -ne 0 ] || fail "expected non-zero exit, got 0"
if ! grep -qiF "terminal" "$ERR"; then
    fail "stderr does not mention the terminal (stderr: $(head -c 200 "$ERR"))"
fi

# ============================ R8.4/R15.1/R9.1 trap leaves the full-screen state
# The exit trap must restore the terminal mode (stty sane), reset the
# Scroll_Region to the full screen (ESC[r, the printf escape \033[r), leave the
# Alternate_Screen (ESC[?1049l, the printf escape \033[?1049l), and restore the
# Default_Cursor (the DECSCUSR reset ESC[0 q, the printf escape \033[0 q), so a
# kill mid-answer leaves no raw mode, no alternate-screen residue, no custom
# scroll region, and no block cursor.
new_case "exit trap leaves the alternate screen and resets the scroll region"
TRAP_LINE="$(grep -E '^[[:space:]]*trap ' "$LAUNCHER" | head -n 1)"
if [ -z "$TRAP_LINE" ]; then
    fail "no trap line found in the launcher"
else
    case "$TRAP_LINE" in
        *'stty sane'*) ;;
        *) fail "trap does not restore terminal mode with stty sane (trap: $TRAP_LINE)" ;;
    esac
    case "$TRAP_LINE" in
        *'\033[r'*) ;;
        *) fail "trap does not reset the Scroll_Region (missing \\033[r) (trap: $TRAP_LINE)" ;;
    esac
    case "$TRAP_LINE" in
        *'\033[?1049l'*) ;;
        *) fail "trap does not leave the Alternate_Screen (missing \\033[?1049l) (trap: $TRAP_LINE)" ;;
    esac
    case "$TRAP_LINE" in
        *'\033[0 q'*) ;;
        *) fail "trap does not restore the Default_Cursor (missing \\033[0 q) (trap: $TRAP_LINE)" ;;
    esac
    # R7.5 -- the trap resets the cursor colour to the terminal default with the
    # OSC-112 reset (\033]112, an OSC sequence ESC] not a CSI ESC[), so a kill
    # mid-answer never leaves the green cursor colour behind.
    case "$TRAP_LINE" in
        *'\033]112'*) ;;
        *) fail "trap does not reset the cursor colour (missing \\033]112) (trap: $TRAP_LINE)" ;;
    esac
fi

# ============================= R8.1/R8.2/R8.5 launcher passes the model paths
# The launcher must start the binary with the absolute --weights and
# --tokenizer paths it resolves from ROOT, plus --theme green, so the binary
# loads its model from any working directory.
new_case "launcher passes --weights, --tokenizer, and --theme green"
INVOKE_LINE="$(grep -nE '"\$BIN"' "$LAUNCHER" | grep -vE '^[[:space:]]*#' | grep -vE 'if \[' | head -n 1)"
if [ -z "$INVOKE_LINE" ]; then
    fail "no \$BIN invocation found in the launcher"
else
    case "$INVOKE_LINE" in
        *'--weights "$WEIGHTS"'*) ;;
        *) fail "launcher does not pass --weights \"\$WEIGHTS\" (line: $INVOKE_LINE)" ;;
    esac
    case "$INVOKE_LINE" in
        *'--tokenizer "$TOKENIZER"'*) ;;
        *) fail "launcher does not pass --tokenizer \"\$TOKENIZER\" (line: $INVOKE_LINE)" ;;
    esac
    case "$INVOKE_LINE" in
        *'--theme green'*) ;;
        *) fail "launcher does not pass --theme green (line: $INVOKE_LINE)" ;;
    esac
    # R8.3 -- the user's "$@" is forwarded after the injected flags so a repeated
    # flag overrides the injected one.
    case "$INVOKE_LINE" in
        *'"$@"'*) ;;
        *) fail "launcher does not forward \"\$@\" (line: $INVOKE_LINE)" ;;
    esac
fi

# ===================================== R8.4 the /dev/null redirect is gone
# The launcher must not send the binary's standard error to /dev/null (nor keep
# the COBOTRON_LOG /dev/null default), so a startup failure surfaces.
new_case "launcher no longer redirects stderr to /dev/null"
if grep -vE '^[[:space:]]*#' "$LAUNCHER" | grep -qF '2>'; then
    fail "launcher still redirects the binary's stderr (2> ...); a startup failure would be hidden"
fi
if grep -vE '^[[:space:]]*#' "$LAUNCHER" | grep -qE 'COBOTRON_LOG'; then
    fail "launcher still references COBOTRON_LOG (the /dev/null default must be gone)"
fi

# ============================== R15.7 the launcher runs the binary as a child
# The binary must run as a waited-on child, not via exec: exec would replace the
# shell and discard the trap, so the terminal would not be restored on a kill.
new_case "launcher does not exec the binary"
# Scan only executable statements (strip comment lines) so the word "exec" in a
# comment never trips this check; a real exec of the binary is what must be gone.
if grep -vE '^[[:space:]]*#' "$LAUNCHER" | grep -Eq '(^|[^[:alnum:]_])exec[[:space:]]+"?\$BIN"?'; then
    fail "launcher still execs the binary (exec would discard the exit trap)"
fi

# ===================================================== bash -n on the launcher
new_case "bash -n parses the launcher"
if ! bash -n "$LAUNCHER" 2>"$WORK/syntax.err"; then
    fail "bash -n failed (stderr: $(head -c 200 "$WORK/syntax.err"))"
fi

# ================================================ bash -n on the demo recorder
# scripts/record-demo.sh (task 6.2) is dev-only and not part of make test-m8,
# so this syntax check is the one gate that keeps it from rotting.
new_case "bash -n parses the demo recorder"
RECORDER_SCRIPT="$ROOT/scripts/record-demo.sh"
if [ ! -f "$RECORDER_SCRIPT" ]; then
    fail "scripts/record-demo.sh missing"
elif ! bash -n "$RECORDER_SCRIPT" 2>"$WORK/demo-syntax.err"; then
    fail "bash -n failed (stderr: $(head -c 200 "$WORK/demo-syntax.err"))"
fi

finish
