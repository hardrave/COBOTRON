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
#   R18.1  the capture has the Banner, the answer (Warsaw), and the Status_Line,
#          and ends with an SGR style-reset (ESC[0m);
#   R18.6  every \n in the capture is preceded by \r -- no raw-mode staircase;
#   R18.7  the USER: prompt and the COBOTRON: answer label start at the same
#          column (both at column 0);
#   R18.8  the Status_Line shows tok/s and carries no id count / no "cobotron:"
#          text, while the separate stderr file holds the Diagnostic_Stats;
#   R18.9  the blank line did NOT end the loop (the prompt came back) and the
#          Exit_Command did (the process exited with code 0);
#   R18.10 /new cleared the screen and reprinted the Logo with no answer for
#          that line (one answer label for the one real query);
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

    with open(CAPTURE_OUT, "wb") as f:
        f.write(buf)
    err = open(ERR_OUT, "rb").read()

    cap = bytes(buf)
    stripped = CSI.sub(b"", cap).replace(b"\r", b"")
    lines = stripped.split(b"\n")

    # R18.1 -- Pinned_Header, answer, status line present; capture ends ESC[0m.
    # M8b superseded the M8a Title_Bar/Facts/Ready banner: the full-screen
    # Pinned_Header is now the centered Logo, the live prefill/decode tok/s
    # panel, and the separator rule, all drawn by TU-HEADER (the descriptive
    # title/facts/ready text is no longer rendered). Assert those three pinned
    # components are present, replacing the old "COBOL inference core" title
    # check with the pinned-header expectation.
    header_ok = (b"____   ___   ____" in cap          # a Logo row (R9.3)
                 and b"prefill:" in cap and b"decode:" in cap  # live panel (R4)
                 and (b"=" * 64) in cap)              # the separator rule (R2)
    check("R18.1 pinned header present (logo + live panel + rule)", header_ok,
          "logo=%s panel=%s rule=%s"
          % (b"____   ___   ____" in cap,
             (b"prefill:" in cap and b"decode:" in cap),
             (b"=" * 64) in cap))
    check("R18.1 answer present", b"Warsaw" in cap)
    check("R18.1 status line present", b"tok/s" in cap)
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

    # R18.8 -- the Status_Line shows tok/s and carries no id count / no
    # "cobotron:" text; the separate stderr file holds the Diagnostic_Stats.
    # The diagnostic prefix is the lowercase "cobotron:" (as in
    # "cobotron: prompt ids:"); it is distinct from the uppercase "COBOTRON:"
    # answer label, so these checks are case-sensitive on purpose.
    status_lines = [ln for ln in lines if b"tok/s" in ln]
    status_clean = bool(status_lines) and all(
        (b"cobotron:" not in ln) and (b"ids" not in ln) and
        (b"seconds" not in ln) for ln in status_lines)
    check("R18.8 status line is compact tok/s only", status_clean,
          "status lines=%r" % status_lines)
    check("R18.8/R19.4 no 'cobotron:' diagnostic text on the screen",
          b"cobotron:" not in cap)
    check("R18.8 stderr holds the Diagnostic_Stats",
          b"prompt ids" in err and b"emitted ids" in err,
          "stderr head=%r" % err[:120])

    # R18.9 -- blank line did not exit (prompt came back); exit did (code 0).
    check("R18.9 blank line did not end the loop (prompt returned)", p3,
          "USER: prompts seen=%d" % cap.count(b"USER:"))
    check("R18.9 Exit_Command ended the loop with code 0", exit_code == 0,
          "exit_code=%r" % exit_code)

    # R18.10 -- /new cleared the screen and reprinted the Logo, with no answer
    # for that line: the Screen_Clear (ESC[2J) and the Logo appear at least
    # twice (startup + /new), and there is exactly one COBOTRON: answer label
    # (the one real query).
    clears = cap.count(b"\x1b[2J")
    logo = cap.count(b"____   ___   ____")  # first Logo row (R9.3)
    answers = cap.count(b"COBOTRON:")
    check("R18.10 /new cleared the screen (>=2 clears)", clears >= 2,
          "ESC[2J count=%d" % clears)
    check("R18.10 /new reprinted the Logo (>=2 logos)", logo >= 2,
          "logo count=%d" % logo)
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
