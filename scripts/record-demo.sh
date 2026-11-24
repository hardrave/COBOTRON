#!/usr/bin/env bash
# record-demo.sh (M8 task 6.2): record one interactive COBOTRON session for the
# README as an animated GIF. DEVELOPMENT-ONLY.
#
# This script is never invoked by the runtime and is not a runtime dependency;
# the recording tool it drives (vhs, or asciinema + agg) is a development-only
# dependency. It contains no C source and is not part of `make test-m8`.
#
# It always records the session THROUGH THE LAUNCHER (scripts/cobotron-tui.sh),
# never the bare binary, because the launcher is the supported way to run the
# TUI: it owns terminal restoration through its `trap 'stty sane'` (see
# docs/tui.md and R16.1). Recording the launcher keeps the GIF faithful to how
# a user is meant to run COBOTRON.
#
# Tool detection is a preflight: if neither vhs nor (asciinema + agg) is on the
# PATH, the script prints one clear line naming what to install and exits
# cleanly (exit 0), so a plain machine without a recorder is not an error.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

LAUNCHER="$ROOT/scripts/cobotron-tui.sh"
OUT_GIF="${OUT_GIF:-$ROOT/docs/demo.gif}"
# The prompt the recorded session asks, then an Exit_Command to end the loop.
DEMO_PROMPT="${DEMO_PROMPT:-What is the capital of Poland?}"

have() { command -v "$1" >/dev/null 2>&1; }

# ---- preflight: the launcher must be present and executable ----
if [ ! -x "$LAUNCHER" ]; then
    echo "record-demo: $LAUNCHER is missing or not executable" >&2
    exit 1
fi

# ---- tool-detection preflight ----
# Prefer vhs (one tool, scripted .tape). Fall back to asciinema + agg
# (record a cast, then render it to a GIF). If neither is available, say so
# and exit cleanly: a recorder is a dev-only convenience, not a requirement.
if have vhs; then
    RECORDER=vhs
elif have asciinema && have agg; then
    RECORDER=asciinema
else
    echo "record-demo: no recording tool found."
    echo "record-demo: install 'vhs' (https://github.com/charmbracelet/vhs)"
    echo "record-demo: or 'asciinema' + 'agg' to record the demo GIF."
    echo "record-demo: nothing recorded (recorder is a dev-only dependency)."
    exit 0
fi

mkdir -p "$(dirname "$OUT_GIF")" || {
    echo "record-demo: cannot create $(dirname "$OUT_GIF")" >&2
    exit 1
}

echo "record-demo: recording with $RECORDER -> $OUT_GIF"

if [ "$RECORDER" = vhs ]; then
    # vhs drives a real pty from a .tape script. We generate the tape so the
    # launcher path and prompt stay in one place. `Type`/`Enter` feed the REPL;
    # the final `exit` is the Exit_Command that ends the loop (there is no
    # mid-answer interrupt, see docs/tui.md).
    TAPE="$(mktemp "${TMPDIR:-/tmp}/cobotron-demo.XXXXXX.tape")"
    trap 'rm -f "$TAPE"' EXIT
    cat >"$TAPE" <<TAPE
Output "$OUT_GIF"
Set FontSize 16
Set Width 1200
Set Height 700
Set Padding 20
Hide
Type "$LAUNCHER"
Enter
Show
Sleep 2s
Type "$DEMO_PROMPT"
Enter
Sleep 8s
Type "exit"
Enter
Sleep 1s
TAPE
    vhs "$TAPE"
    st=$?
else
    # asciinema records a terminal cast; agg renders it to a GIF. We feed the
    # session non-interactively: the prompt line then the `exit` Exit_Command.
    CAST="$(mktemp "${TMPDIR:-/tmp}/cobotron-demo.XXXXXX.cast")"
    trap 'rm -f "$CAST"' EXIT
    rm -f "$CAST"
    printf '%s\nexit\n' "$DEMO_PROMPT" |
        asciinema rec --overwrite --command "$LAUNCHER" "$CAST"
    st=$?
    if [ "$st" -eq 0 ]; then
        agg "$CAST" "$OUT_GIF"
        st=$?
    fi
fi

if [ "$st" -ne 0 ]; then
    echo "record-demo: recording failed (status $st)" >&2
    exit "$st"
fi

echo "record-demo: wrote $OUT_GIF"
