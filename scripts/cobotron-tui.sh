#!/usr/bin/env bash
# COBOTRON launcher (M8 task 6.1).
#
# The supported way to run the green-screen TUI. It owns the one thing the
# runtime binary cannot do for itself: restoring the terminal however the
# process dies. The signal spike (spikes/NOTES.md, 2026-11-23) showed libcob
# catches SIGTERM/SIGHUP, runs its own cleanup, and exits with the signal
# number, but never restores the termios we set behind its back through stty.
# So this script installs a `trap 'stty sane'` BEFORE it starts the binary, and
# that trap is the backstop that leaves the terminal cooked on every exit path.
#
# It also validates the environment before starting the binary -- the binary is
# executable, the model files exist, and stdout is a terminal -- and sets the
# OpenBLAS thread count from nproc. Each failed check writes a diagnostic to
# stderr and exits non-zero WITHOUT starting the binary. On success it runs the
# binary as a waited-on child (not exec), passing the absolute --weights and
# --tokenizer paths (so the binary loads its model from any working directory)
# and --theme green, then forwarding every argument it was given (so a user flag
# overrides an injected one), and exits with the binary's status. It does not
# redirect the binary's standard error, so a startup failure is visible.
set -u

# R15.1, R8.4, R9.1, R7.5 -- restore the terminal however we leave, including a
# kill of the launched binary (libcob exits on the signal without restoring
# termios, so this trap in the launcher is the only restoration on an abnormal
# exit). The trap resets the Scroll_Region to the full screen (ESC[r), leaves
# the Alternate_Screen (ESC[?1049l), restores the Default_Cursor (ESC[0 q, the
# DECSCUSR reset -- note the literal space before q), resets the cursor colour
# to the terminal default (ESC]112 BEL, the OSC-112 reset -- an OSC sequence
# ESC] terminated by BEL \007, not a CSI ESC[), then runs stty sane. The
# scroll-reset-before-alt-leave order matches the runtime's own
# TEARDOWN-FULLSCREEN, so a kill mid-answer leaves no alternate-screen residue,
# no custom scroll region, no Block_Cursor, and no green cursor colour behind.
# This is the one permitted non-router escape holder; the router-invariant scan
# does not scan the launcher.
trap 'stty sane; printf "\033[r\033[?1049l\033[0 q\033]112\007"' EXIT INT TERM HUP

# Resolve paths relative to the repository root, so the launcher works from any
# working directory.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

BIN="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"

# R15.2 -- the binary must exist and be executable.
if [ ! -x "$BIN" ]; then
    echo "cobotron-tui: $BIN is missing or not executable (run make build/cobotron)" >&2
    exit 1
fi

# R15.3 -- the weight and tokenizer files the binary will load must exist.
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    echo "cobotron-tui: model files missing ($WEIGHTS and/or $TOKENIZER); run make convert" >&2
    exit 1
fi

# R15.4 -- the TUI needs a terminal on stdout.
if [ ! -t 1 ]; then
    echo "cobotron-tui: stdout is not a terminal; run this in an interactive terminal" >&2
    exit 1
fi

# R15.5 -- one OpenBLAS thread per processor.
OPENBLAS_NUM_THREADS="$(nproc)"
export OPENBLAS_NUM_THREADS

# R15.6, R15.7, R8.1, R8.2, R8.3, R8.4, R8.5 -- run the binary as a waited-on
# child (NOT exec), forwarding all arguments. exec would replace this shell and
# discard the trap, and libcob does not restore termios when it is killed
# (spikes/NOTES.md), so the terminal would be left in raw mode on an abnormal
# exit. Running it as a child keeps the trap installed; it fires on the way out
# however the binary terminates. Exit with the binary's own status.
#
# The binary is started with the absolute --weights/--tokenizer paths resolved
# from ROOT above, so it loads its model regardless of the current working
# directory (R8.1, R8.2, R8.5), and with --theme green. The user's own "$@" is
# forwarded AFTER the injected flags, so a repeated flag (e.g. --theme amber)
# takes its last occurrence and overrides the injected one (R8.3). Standard
# error is NOT redirected to /dev/null, so a startup failure surfaces to the
# user rather than being discarded (R8.4).
"$BIN" --weights "$WEIGHTS" --tokenizer "$TOKENIZER" --theme green "$@"
exit $?
