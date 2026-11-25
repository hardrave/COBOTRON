#!/usr/bin/env bash
# M8 TUI-under-a-pty checkpoint (task 8.6).
#
# Runs build/cobotron under a real pseudo-terminal (so SELECT-OUTPUT-MODE picks
# TUI_Mode and the Color_Switch is on), with the binary's STANDARD ERROR sent to
# a SEPARATE file (the Diagnostic_Stats must stay off the green screen, R18.8),
# and drives the interactive loop the way a user would: it feeds the acceptance
# prompt, then a blank line, then /new, then exit, waiting for the USER: prompt
# to reappear between each step.
#
# A venv-python pty helper (the shell-wrapper-drives-a-python-helper pattern the
# other M8 integration checks use) owns the pty, feeds the input reactively, and
# makes every assertion against the pty capture and the separate stderr file:
#   R18.1  the capture has the Pinned_Header (the Title_Line "COBOL inference
#          engine", the live prefill/decode panel, the separator rule) and the
#          answer (Warsaw), and ends with an SGR style-reset (ESC[0m);
#   R18.6  every \n in the capture is preceded by \r -- no raw-mode staircase;
#   R18.7  the USER: prompt and the COBOTRON: answer label start at the same
#          column (both at column 0);
#   R3.1   the USER: label is on its own line with the echoed query on the
#          following line, both at column 0 (M8c dropped the M8a inline echo);
#   R18.8  no "cobotron:" diagnostic text appears on the green screen (M8c
#          removed the status line, the rule, and the Diagnostic_Stats block);
#   R18.9  the blank line did NOT end the loop (the prompt came back) and the
#          Exit_Command did (the process exited with code 0);
#   R18.10 /new clears the conversation region while the Pinned_Header stays
#          pinned (M8b), leaving exactly one answer label for the one real
#          query (the old scrolling-clear / reprinted-logo heuristics are gone);
#   R18.11 the Default_Cursor reset (ESC[0 q) appears before the final reset.
#
# This runs the model (one greedy acceptance decode), so it is a checkpoint
# cost, not a per-task gate. OPENBLAS_NUM_THREADS is pinned to a fixed literal,
# matching the M6 gate and the other M8 model checks.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"

export OPENBLAS_NUM_THREADS=8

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
    echo "M8-TUI: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-TUI TESTS: FAILED"
        exit 1
    fi
    echo "M8-TUI TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-tui.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- preconditions ----
new_case "runtime binary, model files and venv present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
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

# The pty helper. It runs the binary under a pty with stderr captured to a
# separate file, drives the four-step interaction reactively, writes the pty
# capture to $1 and the stderr to $2, and performs every R18 assertion itself,
# printing one line per assertion and exiting non-zero if any fails. The shell
# wrapper owns the final pass line.
HELPER="$WORK/tui_pty.py"
cat > "$HELPER" <<'PYEOF'
import os, sys, re, select, time, struct, fcntl, termios, subprocess

BIN, WEIGHTS, TOKENIZER, CAPTURE_OUT, ERR_OUT = sys.argv[1:6]
PROMPT = b"What is the capital of Poland?"

# A CSI escape sequence: ESC [ <params 0x30-0x3f> <intermediates 0x20-0x2f>
# <final 0x40-0x7e>. This matches every sequence the Output_Router emits:
# ESC[1;32m, ESC[0m, ESC[2 q, ESC[0 q, ESC[2J, ESC[H.
CSI = re.compile(rb'\x1b\[[\x30-\x3f]*[\x20-\x2f]*[\x40-\x7e]')
# An OSC escape sequence: ESC ] <text> terminated by BEL (0x07) or ST (ESC \).
# M8c's green-cursor colour is OSC 12 (ESC]12;#00ff00 BEL) and its reset is
# OSC 112 (ESC]112 BEL); the OSC is emitted right after the "USER:" newline,
# so it must be stripped out of the content lines or it pollutes the echoed
# query line that the new-line USER: assertion inspects.
OSC = re.compile(rb'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)')

buf = bytearray()
problems = []


def check(name, ok, detail=""):
    if ok:
        print("OK   " + name)
    else:
        print("FAIL " + name + (": " + detail if detail else ""))
        problems.append(name)


def set_cooked(fd, rows=24, cols=80):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    iflag, oflag, cflag, lflag, ispeed, ospeed, cc = termios.tcgetattr(fd)
    oflag |= termios.OPOST | termios.ONLCR
    lflag |= termios.ECHO | termios.ICANON | termios.ISIG | termios.IEXTEN
    iflag |= termios.ICRNL | termios.IXON | termios.BRKINT
    termios.tcsetattr(fd, termios.TCSANOW,
                      [iflag, oflag, cflag, lflag, ispeed, ospeed, cc])


def pump(master, proc, seconds):
    """Read whatever is available for up to `seconds`. Return False at EOF."""
    try:
        r, _, _ = select.select([master], [], [], seconds)
    except OSError:
        return False
    if not r:
        return proc.poll() is None
    try:
        data = os.read(master, 65536)
    except OSError:
        return False
    if not data:
        return False
    buf.extend(data)
    return True


def wait_prompts(master, proc, n, deadline):
    """Wait until at least n USER: prompts have appeared in the capture."""
    while buf.count(b"USER:") < n and time.monotonic() < deadline:
        if not pump(master, proc, 0.3) and proc.poll() is not None:
            # process gone; one last drain already attempted
            break
    return buf.count(b"USER:") >= n


def main():
    master, slave = os.openpty()
    set_cooked(slave)
    errf = open(ERR_OUT, "wb")
    proc = subprocess.Popen(
        [BIN, "--weights", WEIGHTS, "--tokenizer", TOKENIZER, "--theme", "green"],
        stdin=slave, stdout=slave, stderr=errf, close_fds=True)
    os.close(slave)

    exit_code = None
    try:
        # Step 1: wait for the first prompt (after banner + model load), then
        # feed the acceptance prompt.
        p1 = wait_prompts(master, proc, 1, time.monotonic() + 90)
        os.write(master, PROMPT + b"\n")
        # Step 2: wait for the answer and the next prompt (generation is slow).
        p2 = wait_prompts(master, proc, 2, time.monotonic() + 180)
        # Step 3: feed a blank line; it must be ignored and the prompt reappear.
        os.write(master, b"\n")
        p3 = wait_prompts(master, proc, 3, time.monotonic() + 30)
        # Step 4: feed /new; it clears + reprints the logo and the prompt returns.
        os.write(master, b"/new\n")
        p4 = wait_prompts(master, proc, 4, time.monotonic() + 30)
        # Step 5: feed exit; the loop ends and the process exits 0.
        os.write(master, b"exit\n")
        deadline = time.monotonic() + 30
        while proc.poll() is None and time.monotonic() < deadline:
            pump(master, proc, 0.3)
        # Final drain of anything still buffered.
        for _ in range(20):
            if not pump(master, proc, 0.2):
                break
        try:
            exit_code = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            exit_code = proc.wait()
    finally:
        os.close(master)
        errf.close()

    # The child's stderr is still captured to its own file (so the
    # Diagnostic_Stats / --trace-ids ids never land on the green screen), but
    # M8c removed the "stderr holds the Diagnostic_Stats" assertion, so the
    # file content is no longer read back here.
    with open(CAPTURE_OUT, "wb") as f:
        f.write(buf)

    cap = bytes(buf)
    stripped = OSC.sub(b"", CSI.sub(b"", cap)).replace(b"\r", b"")
    lines = stripped.split(b"\n")

    # R18.1 -- Pinned_Header and answer present; capture ends ESC[0m.
    # M8c restored the Title_Line and Model_Line under the centered Logo, so the
    # header is now the centered Logo, the Title_Line "COBOTRON  -  COBOL
    # inference engine", the Model_Line, the live prefill/decode tok/s panel, and
    # the separator rule, all drawn by TU-HEADER. The old hard-coded ASCII-logo
    # row needle is gone (the M8c logo is UTF-8 block art); assert the header via
    # the Title_Line text and the live panel labels instead, plus the rule.
    header_ok = (b"COBOL inference engine" in cap      # the Title_Line (R5.1, R5.2)
                 and b"prefill:" in cap and b"decode:" in cap  # live panel (R4)
                 and (b"=" * 64) in cap)              # the separator rule (R2)
    check("R18.1 pinned header present (title + live panel + rule)", header_ok,
          "title=%s panel=%s rule=%s"
          % (b"COBOL inference engine" in cap,
             (b"prefill:" in cap and b"decode:" in cap),
             (b"=" * 64) in cap))
    check("R18.1 answer present", b"Warsaw" in cap)
    tail = cap.rstrip(b"\r\n \t")
    check("R18.1 ends with SGR reset ESC[0m", tail.endswith(b"\x1b[0m"),
          "tail=%r" % tail[-16:])

    # R18.6 -- no staircase: every \n is preceded by \r.
    bad_nl = -1
    for i, ch in enumerate(cap):
        if ch == 0x0A and (i == 0 or cap[i - 1] != 0x0D):
            bad_nl = i
            break
    check("R18.6 every newline preceded by CR (no staircase)", bad_nl == -1,
          "bare \\n at byte %d, context=%r" % (bad_nl, cap[max(0, bad_nl - 20):bad_nl + 1]))

    # R18.7 -- USER: and COBOTRON: start at the same column.
    def indent_of(prefix):
        for ln in lines:
            if ln.lstrip(b" ").startswith(prefix):
                return len(ln) - len(ln.lstrip(b" "))
        return None
    user_col = indent_of(b"USER:")
    cobo_col = indent_of(b"COBOTRON:")
    check("R18.7 USER: / COBOTRON: at same column",
          user_col is not None and user_col == cobo_col,
          "user_col=%r cobotron_col=%r" % (user_col, cobo_col))

    # R3.1 / R10.1 -- the USER: label is on its OWN line and the echoed query
    # appears on the FOLLOWING line, both at column 0 (M8c put the label on its
    # own line, superseding the M8a inline echo beside USER:). In cooked mode
    # the terminal echoes the typed query, so the label is immediately followed
    # by a line-feed (TU-LF, 0x0A) and then the echo. The Pinned_Header is drawn
    # with absolute cursor positioning and no line-feeds, so once the CSI/OSC
    # escapes are stripped the whole header collapses onto one stream line that
    # ENDS with the "USER:" label; the line-feed after the label then puts the
    # echoed query alone on the next stream line at column 0. So assert there is
    # a line that is exactly the acceptance prompt (the echo on its own line,
    # column 0, nothing before or after it) whose PRECEDING line ends with the
    # "USER:" label. An inline-echo build would put the prompt on the SAME line
    # as the label ("...USER: What is ..."), leaving no standalone prompt line,
    # so this pair test rejects it. The label's column-0 start is proven
    # separately by the R18.7 same-column check above.
    echo_idx = next((k for k in range(1, len(lines)) if lines[k] == PROMPT), None)
    newline_user = (echo_idx is not None
                    and lines[echo_idx - 1].rstrip(b" ").endswith(b"USER:"))
    check("R3.1/R10.1 USER: label on its own line, echoed query on the next (col 0)",
          newline_user,
          "echo_idx=%r prev_tail=%r"
          % (echo_idx, lines[echo_idx - 1][-12:] if echo_idx else None))

    # R18.8/R19.4 -- no "cobotron:" diagnostic text on the screen. M8c removed
    # the status line (tok/s), the between-turn rule, and the diagnostic block
    # entirely (R1.2-R1.4), so there is no longer a status line to inspect and no
    # Diagnostic_Stats on stderr; only the absence of the lowercase diagnostic
    # prefix is still asserted. The diagnostic prefix is the lowercase
    # "cobotron:" (as in "cobotron: prompt ids:"); it is distinct from the
    # uppercase "COBOTRON:" answer label, so this check is case-sensitive.
    check("R18.8/R19.4 no 'cobotron:' diagnostic text on the screen",
          b"cobotron:" not in cap)

    # R18.9 -- blank line did not exit (prompt came back); exit did (code 0).
    check("R18.9 blank line did not end the loop (prompt returned)", p3,
          "USER: prompts seen=%d" % cap.count(b"USER:"))
    check("R18.9 Exit_Command ended the loop with code 0", exit_code == 0,
          "exit_code=%r" % exit_code)

    # R18.10 -- /new clears the conversation region while the Pinned_Header
    # stays pinned in its fixed position (R9.1): M8b keeps the logo pinned on
    # /new rather than reprinting it, so this test no longer counts screen
    # clears or logo reprints (R9.2 -- the old scrolling heuristics are dropped;
    # logo pinning on /new is covered by the M8b pinned-header check). What
    # survives is that exactly one COBOTRON: answer label appears for the one
    # real query (none for the blank line or for /new, R9.1, R9.3).
    answers = cap.count(b"COBOTRON:")
    check("R18.10 exactly one answer label (no answer for /new or blank)",
          answers == 1, "COBOTRON: count=%d" % answers)

    # R18.11 -- the Default_Cursor reset ESC[0 q appears before the final reset.
    cur = cap.rfind(b"\x1b[0 q")
    reset = cap.rfind(b"\x1b[0m")
    check("R18.11 Default_Cursor reset (ESC[0 q) present before exit",
          cur != -1 and reset != -1 and cur < reset,
          "cur=%d reset=%d" % (cur, reset))

    print("INFO prompts_seen=%d p1=%s p2=%s p3=%s p4=%s exit=%r"
          % (cap.count(b"USER:"), p1, p2, p3, p4, exit_code))
    return 1 if problems else 0


sys.exit(main())
PYEOF

new_case "TUI under a pty: banner, answer, status, no staircase, /new, exit (R18.1-R18.11)"
CAP="$WORK/capture.bin"
ERRF="$WORK/binary.err"
REPORT="$WORK/report.txt"
"$PY" "$HELPER" "$COBOTRON" "$WEIGHTS" "$TOKENIZER" "$CAP" "$ERRF" \
    >"$REPORT" 2>&1
HELPER_ST=$?
sed 's/^/  /' "$REPORT"
if [ "$HELPER_ST" -ne 0 ]; then
    fail "one or more pty assertions failed (helper exit $HELPER_ST)"
fi

finish
