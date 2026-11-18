#!/usr/bin/env bash
# End-to-end M6 gate (Requirement 14 criteria 1 to 7).
#
# Runs the real build/cobotron with a fixed OPENBLAS_NUM_THREADS and checks the
# four behaviours the M6 milestone promises:
#   R14.1/R14.2  the greedy acceptance run reproduces the fixture answer;
#   R14.3        seeded temperature sampling is byte-for-byte reproducible;
#   R14.4        --max-tokens N emits exactly N ids and exits 0;
#   R14.5        five bad-argument runs each exit 2 (the usage code);
#   R14.6/R14.7  a success line and exit 0 on all pass, else name the failed
#                check and exit non-zero.
#
# OPENBLAS_NUM_THREADS is pinned to a fixed literal (8 here) and exported, so
# every run uses the same thread setting. That is what makes the two
# temperature runs of R14.3 reproducible: OpenBLAS's reduction order is fixed
# for a given thread count and problem size, and the whole forward pass is
# otherwise integer-deterministic, so two separate processes with the same
# seed, prompt and thread count stream identical bytes (M5 proved the single
# forward pass is bit-identical under a fixed thread setting).
#
# Cost. The model runs are slow on this pre-M7 host (a stock-compiler float32
# forward pass is on the order of seconds per sequence position, which the
# roadmap calls out for M7). The gate is therefore a checkpoint-level target,
# not a per-task test, and runs the model the fewest times that still proves
# every criterion: exactly three model runs -- one greedy (R14.1, R14.2) and
# two temperature (R14.3, with the first doubling as R14.4). The greedy run is
# the one unbounded decode (to the stop id); the temperature runs are bounded
# by --max-tokens. The five bad-argument runs (R14.5) exit during validation,
# before any model load, so they are instant and are checked first: a broken
# argument path fails the gate in a second rather than after the slow runs.
#
# stdout/stderr split the runtime uses (docs/cli.md): stdout is exactly the
# decoded answer bytes (no separators, no trailing newline); the traced token
# ids (--trace-ids) are bare base-ten lines on stderr, and the four count and
# timing lines on stderr all carry a "cobotron:" prefix, so a line of pure
# digits on stderr is always a traced id and never a stat line.
#
# The acceptance ids and text are read as fixed literals here, matching
# tests/fixtures/acceptance.json; the fixture is never altered to make the gate
# pass (correctness is numeric: if COBOL disagreed with the fixture the code
# would be fixed, not the fixture).
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1

COBOTRON="$ROOT/build/cobotron"
WEIGHTS="$ROOT/models/cobotron/weights.bin"
TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"

# Fixed thread setting for every run (R14.3 needs both temperature runs to share
# it; a literal keeps the gate reproducible across machines).
export OPENBLAS_NUM_THREADS=8

PROMPT="What is the capital of Poland?"
ANSWER_IDS="791 6864 315 28702 374 73276 13"   # acceptance.json answer_ids, in order
ANSWER_TEXT="The capital of Poland is Warsaw."  # acceptance.json answer_text
TEMP="0.8"
SEED="42"
NTOK=4                                          # < 7 (the greedy answer length), R14.4

WORK="$(mktemp -d "${TMPDIR:-/tmp}/m6-gate.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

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
    echo "M6-GATE: $CASES cases, $FAILURES failures"
    if [ "$FAILURES" -ne 0 ]; then
        echo "M6-GATE TESTS: FAILED"
        exit 1
    fi
    echo "M6-GATE TESTS: all passed"
    exit 0
}
# bare base-ten id lines from a stderr file (the traced token ids): the count
# and timing lines all carry text, so only --trace-ids lines match.
traced_ids() { grep -E '^[0-9]+$' "$1"; }
traced_ids_count() { traced_ids "$1" | wc -l | tr -d ' '; }

# run_usage <label> -- cobotron args...: run a bad-argument case, discard its
# output, and require exit 2 (the Usage_Exit_Code, R14.5).
run_usage() {
    local label="$1"
    shift
    new_case "$label"
    "$COBOTRON" "$@" >/dev/null 2>&1
    ST=$?
    [ "$ST" -eq 2 ] || fail "expected exit 2, got $ST"
}

# ---- preconditions: the binary and the default model files must be present ----
new_case "runtime binary and model files present"
if [ ! -x "$COBOTRON" ]; then
    fail "build/cobotron missing or not executable (run make build/cobotron)"
    finish
fi
if [ ! -f "$WEIGHTS" ] || [ ! -f "$TOKENIZER" ]; then
    fail "default model files missing under models/cobotron (run make convert)"
    finish
fi

# ============================================================ R14.5 bad arguments
# All five exit during validation, before any model load, so they are instant.
run_usage "unknown flag exits 2"            --prompt "x" --nonsense
run_usage "--temperature 0 exits 2"         --prompt "x" --temperature 0
run_usage "--top-p 2 exits 2"               --prompt "x" --temperature 1 --top-p 2
run_usage "--context 4096 exits 2"          --prompt "x" --context 4096
run_usage "missing --prompt exits 2"        --max-tokens 5

# ============================================== R14.1 / R14.2 greedy acceptance
# One unbounded greedy decode (to the stop id). --trace-ids writes the emitted
# ids to stderr; stdout is the decoded answer text.
new_case "greedy acceptance run"
GOUT="$WORK/greedy.out"
GERR="$WORK/greedy.err"
"$COBOTRON" --prompt "$PROMPT" --trace-ids >"$GOUT" 2>"$GERR"
GST=$?
[ "$GST" -eq 0 ] || fail "greedy run expected exit 0, got $GST (stderr: $(tail -n 3 "$GERR" | tr '\n' '|'))"

new_case "greedy traced ids equal the acceptance answer_ids (R14.1)"
GOT_IDS="$(traced_ids "$GERR" | tr '\n' ' ' | sed 's/ *$//')"
if [ "$GOT_IDS" != "$ANSWER_IDS" ]; then
    fail "traced ids '$GOT_IDS', expected '$ANSWER_IDS'"
fi

new_case "greedy stdout contains the acceptance answer_text (R14.2)"
if ! grep -qF -- "$ANSWER_TEXT" "$GOUT"; then
    fail "stdout does not contain '$ANSWER_TEXT' (stdout: $(head -c 200 "$GOUT"))"
fi

# ================================== R14.3 / R14.4 temperature determinism + budget
# Two runs with identical --temperature, --seed, --prompt, --max-tokens and the
# fixed thread setting must stream identical stdout bytes (R14.3). The first run
# also proves the budget: exactly N emitted ids and exit 0 (R14.4).
new_case "temperature run A (seeded, bounded)"
A_OUT="$WORK/tempA.out"
A_ERR="$WORK/tempA.err"
"$COBOTRON" --prompt "$PROMPT" --temperature "$TEMP" --seed "$SEED" \
    --max-tokens "$NTOK" --trace-ids >"$A_OUT" 2>"$A_ERR"
A_ST=$?
[ "$A_ST" -eq 0 ] || fail "temperature run A expected exit 0, got $A_ST (stderr: $(tail -n 3 "$A_ERR" | tr '\n' '|'))"

new_case "temperature run B (same seed, prompt, temperature, threads)"
B_OUT="$WORK/tempB.out"
B_ERR="$WORK/tempB.err"
"$COBOTRON" --prompt "$PROMPT" --temperature "$TEMP" --seed "$SEED" \
    --max-tokens "$NTOK" --trace-ids >"$B_OUT" 2>"$B_ERR"
B_ST=$?
[ "$B_ST" -eq 0 ] || fail "temperature run B expected exit 0, got $B_ST (stderr: $(tail -n 3 "$B_ERR" | tr '\n' '|'))"

new_case "--max-tokens N emits exactly N ids (R14.4)"
A_COUNT="$(traced_ids_count "$A_ERR")"
[ "$A_COUNT" -eq "$NTOK" ] || fail "emitted $A_COUNT ids, expected exactly $NTOK"

new_case "seeded temperature runs stream identical stdout (R14.3)"
if [ ! -s "$A_OUT" ]; then
    fail "temperature run A produced empty stdout (nothing to compare)"
elif ! cmp -s "$A_OUT" "$B_OUT"; then
    fail "the two seeded runs' stdout byte streams differ"
fi

finish
