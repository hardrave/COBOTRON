#!/usr/bin/env bash
# M8 word-wrap-under-a-pty checkpoint (task 8.6, R17.4).
#
# Runs build/cobotron under a pseudo-terminal forced to 40 columns x 24 rows
# (via TIOCSWINSZ, so GET-TERM-SIZE reports 40 and the Streamer's Wrap_Width is
# 39), feeds a prompt whose greedy answer is far longer than one 39-column line,
# then exit. After stripping escape sequences it asserts:
#   * no rendered answer line exceeds 39 columns (R17.4, Wrap_Width = cols - 1);
#   * no word is split across two lines (except a word longer than 39 columns).
#
# "No word is split" is checked against the authoritative reference: the answer
# is also traced (--trace-ids writes the emitted ids to stderr), those ids are
# detokenized all at once by build/tok-cli, and the rendered answer lines -- the
# Streamer replaces each wrap space with a line break (R7.3) -- must rejoin on a
# single space into exactly the reference word list. A word split mid-character
# would introduce a spurious word boundary and fail that comparison. The chosen
# prompt's answer contains no word longer than 39 columns, so the "except a word
# longer than 39" clause is not exercised and every word must stay intact (the
# assertion fails loudly if the deterministic answer ever changes to include a
# longer word, rather than passing silently).
#
# Answer region: M8c (spec m8-ui-refinements) removed the post-answer tok/s
# status line, so the rendered answer is the scroll-region text between the
# COBOTRON: label and the next USER: prompt, reconstructed from the screen grid.
#
# A venv-python pty helper owns the pty and the capture; the shell wrapper does
# the tok-cli detokenization (the same id-pack-then-decode path m8-byte-parity
# uses) and the helper's "assert" mode does the geometry and word checks. This
# runs the model (one greedy decode), so it is a checkpoint cost, not a per-task
# gate. OPENBLAS_NUM_THREADS is pinned to a fixed literal, matching the M6 gate.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
TOKCLI="$ROOT/build/tok-cli"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"
PY="$ROOT/.venv/bin/python"

export OPENBLAS_NUM_THREADS=8

# The assert-mode helper reconstructs the answer with the scroll-region-aware
# screen model (tests/python/m8b_screen.py); put tests/python on the import path
# so the heredoc helper (written under $WORK) can import it.
export PYTHONPATH="$ROOT/tests/python${PYTHONPATH:+:$PYTHONPATH}"

# A prompt whose greedy answer is one long sentence (far more than 39 columns)
# with no word longer than 39 columns, so it wraps onto several lines and every
# word must stay whole.
PROMPT="Name the capital cities of Poland, France, and Germany in one sentence."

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
    echo "M8-WRAP: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M8-WRAP TESTS: FAILED"
        exit 1
    fi
    echo "M8-WRAP TESTS: all passed"
    exit 0
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m8-wrap.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---- preconditions ----
new_case "runtime binary, tok-cli, model files and venv present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi
if [ ! -x "$TOKCLI" ]; then
    fail "build/tok-cli missing or not executable (run make build/tok-cli)"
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

HELPER="$WORK/wrap_pty.py"
cat > "$HELPER" <<'PYEOF'
import os, sys, select, time, struct, fcntl, termios, subprocess

# The scroll-region-aware screen model (M8b task 5.1). Its feed() interprets the
# full M8b escape set -- CUP, DECSTBM, the alternate-screen ESC[?1049h/l, and the
# two-byte ESC7/ESC8 cursor save/restore that the M8a CSI-only regex could not
# match -- and places every printed byte on the row/column it actually lands on.
# tests/python is on PYTHONPATH (set by the wrapper).
from m8b_screen import Screen

WRAP = 39  # cols (40) - 1


def set_cooked(fd, rows=24, cols=40):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    iflag, oflag, cflag, lflag, ispeed, ospeed, cc = termios.tcgetattr(fd)
    oflag |= termios.OPOST | termios.ONLCR
    lflag |= termios.ECHO | termios.ICANON | termios.ISIG | termios.IEXTEN
    iflag |= termios.ICRNL | termios.IXON | termios.BRKINT
    termios.tcsetattr(fd, termios.TCSANOW,
                      [iflag, oflag, cflag, lflag, ispeed, ospeed, cc])


def run(bin_, weights, tokenizer, capture_out, err_out, prompt):
    buf = bytearray()
    master, slave = os.openpty()
    set_cooked(slave)
    errf = open(err_out, "wb")
    proc = subprocess.Popen(
        [bin_, "--weights", weights, "--tokenizer", tokenizer,
         "--theme", "green", "--trace-ids"],
        stdin=slave, stdout=slave, stderr=errf, close_fds=True)
    os.close(slave)

    def pump(seconds):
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

    def wait_prompts(n, deadline):
        while buf.count(b"USER:") < n and time.monotonic() < deadline:
            if not pump(0.3) and proc.poll() is not None:
                break
        return buf.count(b"USER:") >= n

    exit_code = None
    try:
        wait_prompts(1, time.monotonic() + 90)
        os.write(master, prompt.encode() + b"\n")
        wait_prompts(2, time.monotonic() + 180)
        os.write(master, b"exit\n")
        deadline = time.monotonic() + 30
        while proc.poll() is None and time.monotonic() < deadline:
            pump(0.3)
        for _ in range(20):
            if not pump(0.2):
                break
        try:
            exit_code = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            exit_code = proc.wait()
    finally:
        os.close(master)
        errf.close()
    with open(capture_out, "wb") as f:
        f.write(buf)
    print("RC %d" % (exit_code if exit_code is not None else -1))
    return 0


def answer_lines(cap):
    # M8b full-screen reconstruction. The M8a version stripped CSI escapes and
    # split the linear byte stream on newlines, taking the text between the
    # COBOTRON: label and the first "tok/s" line as the answer. That breaks
    # under the full-screen layout: the live Live_Stats_Panel is rewritten once
    # per token (at the pinned header row, wrapped in ESC7 ... absolute-CUP ...
    # "prefill: N tok/s   decode: N tok/s" ... ESC8), so its "tok/s" text is
    # injected into the linear stream right after the label and a naive
    # strip-and-split finds an empty body.
    #
    # Instead, drive the screen model: the panel lands on the pinned header row
    # (outside the scroll region), while the COBOTRON: label and the wrapped
    # answer land in the scroll region. Reading the grid rows therefore gives
    # the real wrapped answer, with the panel's tok/s excluded because it sits
    # on a header row above the label. The Streamer emits an explicit line break
    # at each 39-column wrap point, so every wrapped line is its own grid row
    # (not terminal auto-wrap).
    #
    # M8c (spec m8-ui-refinements, R1.2/R1.4) removed the TU-STATUS
    # Generation_Throughput line that used to follow the answer, so "tok/s" no
    # longer appears after the COBOTRON: label -- the only tok/s left is the
    # pinned header panel, which sits above the label and is excluded. The
    # answer region now ends at the next "USER:" prompt: the REPL draws a fresh
    # USER: prompt after each answer (the run waits for two USER: occurrences
    # before sending exit), so the first "USER:" row after the label bounds the
    # answer. If no later prompt was captured, fall back to the end of the grid.
    scr = Screen(24, 40)
    scr.feed(cap)
    rows = scr.rows_text(rstrip=True)
    cobo = next((i for i, ln in enumerate(rows)
                 if ln.lstrip().startswith("COBOTRON:")), None)
    if cobo is None:
        return None
    end = next((i for i in range(cobo + 1, len(rows))
                if rows[i].lstrip().startswith("USER:")), len(rows))
    body = [rows[i] for i in range(cobo + 1, end) if rows[i].strip() != ""]
    return [ln.encode("utf-8") for ln in body]


def assert_mode(capture_file, reference_file):
    cap = open(capture_file, "rb").read()
    ref = open(reference_file, "rb").read()
    problems = []

    def check(name, ok, detail=""):
        if ok:
            print("OK   " + name)
        else:
            print("FAIL " + name + (": " + detail if detail else ""))
            problems.append(name)

    body = answer_lines(cap)
    check("answer region located (COBOTRON: .. next USER:)", body is not None)
    if body is None:
        return 1

    check("answer wrapped onto more than one line", len(body) > 1,
          "lines=%d" % len(body))

    # R17.4 part 1: no rendered answer line exceeds 39 columns (count Unicode
    # characters, not bytes).
    widths = [len(ln.decode("utf-8", "replace")) for ln in body]
    over = [(i, w) for i, w in enumerate(widths) if w > WRAP]
    check("no answer line exceeds %d columns" % WRAP, not over,
          "over-wide lines (idx,width)=%r" % over)

    # R17.4 part 2: no word split. The Streamer replaces each wrap space with a
    # break, so rejoining the lines on a single space reconstructs the words;
    # they must equal the all-at-once detokenization word for word.
    ref_words = ref.split()
    rendered_words = b" ".join(body).split()
    long_words = [w for w in ref_words if len(w.decode("utf-8", "replace")) > WRAP]
    check("reference answer has no word longer than %d columns" % WRAP,
          not long_words, "long words=%r" % long_words)
    check("no word split across lines (rejoined words equal the reference)",
          rendered_words == ref_words,
          "rendered=%r reference=%r" % (rendered_words, ref_words))

    print("INFO lines=%r" % [ln.decode("utf-8", "replace") for ln in body])
    return 1 if problems else 0


if sys.argv[1] == "run":
    sys.exit(run(*sys.argv[2:]))
elif sys.argv[1] == "assert":
    sys.exit(assert_mode(sys.argv[2], sys.argv[3]))
else:
    print("unknown mode %r" % sys.argv[1])
    sys.exit(2)
PYEOF

# ---- 1. one greedy TUI run under a 40x24 pty, answer on the pty, ids on err --
new_case "40x24 TUI run exits 0 and produces a wrapped answer"
CAP="$WORK/capture.bin"
ERRF="$WORK/binary.err"
RUNLOG="$WORK/run.log"
"$PY" "$HELPER" run "$COBOTRON" "$WEIGHTS" "$TOKENIZER" "$CAP" "$ERRF" "$PROMPT" \
    >"$RUNLOG" 2>&1
RUN_ST=$?
RC="$(awk '/^RC /{print $2}' "$RUNLOG")"
if [ "$RUN_ST" -ne 0 ]; then
    fail "pty helper exited $RUN_ST (log: $(tail -n 3 "$RUNLOG" | tr '\n' '|'))"
    finish
fi
if [ "${RC:-1}" -ne 0 ]; then
    fail "cobotron exited ${RC:-?} under the pty"
    finish
fi

# ---- 2. the traced ids (bare base-ten lines on stderr), packed as int32 ------
new_case "emitted ids were traced and detokenized all at once"
IDS="$(grep -E '^[0-9]+$' "$ERRF")"
if [ -z "$IDS" ]; then
    fail "no traced ids on stderr (err: $(tail -n 3 "$ERRF" | tr '\n' '|'))"
    finish
fi
IDFILE="$WORK/ids.bin"
if ! printf '%s\n' "$IDS" | "$PY" -c '
import struct, sys
ids = [int(x) for x in sys.stdin.read().split()]
with open(sys.argv[1], "wb") as f:
    for i in ids:
        f.write(struct.pack("<i", i))
' "$IDFILE"; then
    fail "packing the emitted ids as int32 failed"
    finish
fi
REFERENCE="$WORK/reference.bin"
"$TOKCLI" decode "$TOKENIZER" "$IDFILE" "$REFERENCE" >/dev/null 2>"$WORK/tok.err"
if [ $? -ne 0 ]; then
    fail "tok-cli decode failed (err: $(tail -n 3 "$WORK/tok.err" | tr '\n' '|'))"
    finish
fi

# ---- 3. geometry + no-word-split assertions (R17.4) --------------------------
new_case "no answer line exceeds 39 columns and no word is split (R17.4)"
REPORT="$WORK/report.txt"
"$PY" "$HELPER" assert "$CAP" "$REFERENCE" >"$REPORT" 2>&1
ASSERT_ST=$?
sed 's/^/  /' "$REPORT"
if [ "$ASSERT_ST" -ne 0 ]; then
    fail "one or more wrap assertions failed"
fi

finish
