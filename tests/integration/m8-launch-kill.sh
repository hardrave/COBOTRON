#!/usr/bin/env bash
# M8 launcher-kill terminal-restoration checkpoint (task 8.6, R18.2).
#
# The signal spike (spikes/NOTES.md, 2026-11-23, and spikes/tty-signal-probe.py)
# proved libcob catches a kill and exits WITHOUT restoring the termios the
# binary set behind its back through stty, so after a mid-answer kill the
# terminal is left raw. The Launcher (scripts/cobotron-tui.sh) is the backstop:
# it runs the binary as a waited-on child (not exec) and an EXIT trap runs
# `stty sane` on every way out, so the terminal is restored even when the binary
# is killed (R15.1, R15.7).
#
# This check reproduces the spike's pty setup against the LAUNCHER: it starts
# scripts/cobotron-tui.sh under a pseudo-terminal, waits until generation has
# begun (the binary has put the pty into raw mode -- ICANON off), kills the
# launched binary, waits for the launcher to exit, and reads the pty's termios
# back. Because the termios lives in the pty (not the dead process), it tells us
# exactly what the terminal was left in. The assertion: after the process dies
# the pty is COOKED again -- ECHO on and ICANON on (R18.2).
#
# A venv-python pty helper owns the pty and the kill, the same approach the
# spike probe uses. This starts the model (load + prefill, until raw mode is
# set) but kills it before the full answer, so it is a bounded checkpoint cost.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
LAUNCHER="$ROOT/scripts/cobotron-tui.sh"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"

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
    echo "M8-LAUNCH-KILL: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-LAUNCH-KILL TESTS: FAILED"
        exit 1
    fi
    echo "M8-LAUNCH-KILL TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-launch-kill.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- preconditions ----
new_case "runtime binary, launcher, model files and venv present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi
if [ ! -f "$LAUNCHER" ]; then
    fail "scripts/cobotron-tui.sh missing"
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

HELPER="$WORK/launch_kill_pty.py"
cat > "$HELPER" <<'PYEOF'
import os, sys, select, time, struct, fcntl, termios, subprocess, signal

ECHO = termios.ECHO
ICANON = termios.ICANON
PROMPT = "What is the capital of Poland?"


def lflags(fd):
    lflag = termios.tcgetattr(fd)[3]
    return bool(lflag & ECHO), bool(lflag & ICANON)


def describe(echo, icanon):
    return ("ECHO " + ("on" if echo else "OFF") + ", ICANON "
            + ("on" if icanon else "OFF")
            + "  (" + ("cooked" if (echo and icanon) else "RAW") + ")")


def set_cooked(fd, rows=24, cols=80):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    iflag, oflag, cflag, lflag, ispeed, ospeed, cc = termios.tcgetattr(fd)
    oflag |= termios.OPOST | termios.ONLCR
    lflag |= termios.ECHO | termios.ICANON | termios.ISIG | termios.IEXTEN
    iflag |= termios.ICRNL | termios.IXON | termios.BRKINT
    termios.tcsetattr(fd, termios.TCSANOW,
                      [iflag, oflag, cflag, lflag, ispeed, ospeed, cc])


def drain(master, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            r, _, _ = select.select([master], [], [], 0.1)
        except OSError:
            return
        if not r:
            return
        try:
            if not os.read(master, 65536):
                return
        except OSError:
            return


def wait_raw(master, slave, proc, deadline):
    """Wait until the pty goes into raw mode (ICANON off) == generation began."""
    while time.monotonic() < deadline:
        drain(master, 0.2)
        try:
            echo, icanon = lflags(slave)
        except OSError:
            break
        if not icanon:
            return True
        if proc.poll() is not None:
            return False
    return False


def binary_child(launcher_pid):
    """The pid of the binary the launcher launched (its only child)."""
    try:
        out = subprocess.check_output(["pgrep", "-P", str(launcher_pid)])
    except subprocess.CalledProcessError:
        return None
    pids = [int(x) for x in out.split()]
    return pids[0] if pids else None


def main():
    mode = sys.argv[1]            # "launcher" or "raw-binary"
    bin_ = sys.argv[2]
    launcher = sys.argv[3]
    weights = sys.argv[4]
    tokenizer = sys.argv[5]

    master, slave = os.openpty()
    set_cooked(slave)
    before = lflags(slave)

    env = dict(os.environ)
    env["COBOTRON_LOG"] = "/dev/null"
    if mode == "launcher":
        cmd = ["bash", launcher, "--weights", weights, "--tokenizer", tokenizer,
               "--prompt", PROMPT, "--theme", "green"]
    else:  # raw-binary: the binary directly, with no launcher restoration
        cmd = [bin_, "--weights", weights, "--tokenizer", tokenizer,
               "--prompt", PROMPT, "--theme", "green"]
        env["OPENBLAS_NUM_THREADS"] = "8"

    errf = open("/dev/null", "wb")
    proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=errf,
                            close_fds=True, env=env)

    rc = None
    try:
        got_raw = wait_raw(master, slave, proc, time.monotonic() + 120)
        during = lflags(slave)
        print("  before kill   : " + describe(*before))
        print("  generation    : " + describe(*during)
              + "  (raw mode seen: %s)" % got_raw)
        if not got_raw:
            print("FAIL generation never reached raw mode (nothing to restore)")
            return 1

        # Kill the launched binary. In launcher mode that is the launcher's
        # child; in raw-binary mode it is the process itself. SIGKILL cannot be
        # caught, so any restoration we see afterwards is the Launcher's trap,
        # never libcob.
        if mode == "launcher":
            child = binary_child(proc.pid)
            if child is None:
                print("FAIL could not find the launched binary child")
                return 1
            os.kill(child, signal.SIGKILL)
        else:
            proc.send_signal(signal.SIGKILL)

        # Let the launcher's EXIT trap (stty sane) run, then settle.
        try:
            rc = proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            proc.kill()
            rc = proc.wait()
        drain(master, 0.3)
        time.sleep(0.2)
        after = lflags(slave)
    finally:
        os.close(master)
        os.close(slave)
        errf.close()

    print("  after kill    : " + describe(*after) + "  (launcher exit: %r)" % rc)
    cooked = after[0] and after[1]
    if mode == "launcher":
        if cooked:
            print("OK   R18.2 terminal left COOKED (ECHO on, ICANON on) after the kill")
            return 0
        print("FAIL R18.2 terminal left RAW after the kill "
              "(launcher did not restore it)")
        return 1
    else:
        # Demonstration mode: without the launcher libcob leaves it raw.
        if not cooked:
            print("OK   (demo) terminal left RAW without the launcher, as the spike found")
            return 0
        print("FAIL (demo) expected RAW without the launcher, got cooked")
        return 1


sys.exit(main())
PYEOF

new_case "launcher restores the terminal after the launched binary is killed (R18.2)"
REPORT="$WORK/report.txt"
"$PY" "$HELPER" launcher "$COBOTRON" "$LAUNCHER" "$WEIGHTS" "$TOKENIZER" \
    >"$REPORT" 2>&1
HELPER_ST=$?
sed 's/^/  /' "$REPORT"
if [ "$HELPER_ST" -ne 0 ]; then
    fail "the launcher-kill assertion failed (helper exit $HELPER_ST)"
fi

finish
