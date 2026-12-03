#!/usr/bin/env bash
# make test: run the M1_Test_Suite (Requirement 18 criteria 2 to 6; see
# "Test runner" in the M1 design).
#
# 1. Preconditions: Checkpoint, .venv (and make venv-check), Weight_File,
#    Tokenizer_File and Acceptance_Fixture. Anything missing is listed with the
#    make target that fixes it, and the runner exits 1 before running any test.
# 2. The 16 tests run one after another, in the order of criterion 2. Each
#    test's stdout and stderr go to build/test-logs/<name>.log and to the
#    terminal. A test passes only with exit status 0, the exact expected last
#    non-empty line, and no line starting with SKIP. The runner always goes on.
# 3. tests/fixtures/ must be unchanged at the end (fixtures-unchanged).
#
# Exit status: 0 when every test passed, 1 otherwise.
set -u
cd "$(dirname "$0")/.." || exit 1
export PYTHONPATH="$PWD"
export PYTHONPYCACHEPREFIX="$PWD/build/pycache"
export PY=.venv/bin/python
MAKE_CMD="${MAKE:-make}"
export MAKE_CMD
CHECKPOINT_DIR=models/Llama-3.2-1B-Instruct
# Same list and order as tools/checkpoint.py CHECKPOINT_FILES.
CHECKPOINT_FILES=(
    config.json
    generation_config.json
    model.safetensors
    tokenizer.json
    tokenizer_config.json
    special_tokens_map.json
)
LOG_DIR=build/test-logs
FIXTURE_DIR=tests/fixtures

# 1. Preconditions.
missing=0
need() {
    echo "TEST: missing $1: run 'make $2'"
    missing=1
}
for f in "${CHECKPOINT_FILES[@]}"; do
    [ -f "$CHECKPOINT_DIR/$f" ] || need "$CHECKPOINT_DIR/$f" download
done
if [ ! -x "$PY" ]; then
    need .venv/ venv
elif ! out=$("$MAKE_CMD" -s --no-print-directory venv-check 2>&1); then
    printf '%s\n' "$out"
    need "passing make venv-check" venv
fi
[ -f models/cobotron/weights.bin ] || need models/cobotron/weights.bin convert
[ -f models/cobotron/tokenizer.bin ] || need models/cobotron/tokenizer.bin convert
[ -f "$FIXTURE_DIR/acceptance.json" ] || need "$FIXTURE_DIR/acceptance.json" fixtures
if [ "$missing" -ne 0 ]; then
    exit 1
fi

mkdir -p "$LOG_DIR" || { echo "TEST: cannot create $LOG_DIR"; exit 1; }

# Fixture state before the run, compared at the end.
fixture_hashes() {
    find "$FIXTURE_DIR" -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
}
fixtures_before=$(fixture_hashes)

# 2. The test table: name|command|expected final line.
TESTS=$(cat <<'EOF'
toolchain|"$MAKE_CMD" -s --no-print-directory toolchain-check|TOOLCHAIN TESTS: all passed
lint|"$MAKE_CMD" -s --no-print-directory lint|LINT: ok
repo-hygiene|tests/integration/repo-hygiene.sh|REPO-HYGIENE TESTS: all passed
install-smoke|tests/integration/install-cases.sh|INSTALL-SMOKE TESTS: all passed
config-check|$PY tests/python/test_config_check.py|CONFIG-CHECK TESTS: all passed
weight-layout|$PY tests/python/test_weight_layout.py|WEIGHT-LAYOUT TESTS: all passed
weight-content|$PY tests/python/test_weight_content.py|WEIGHT-CONTENT TESTS: all passed
weight-reader|$PY tests/python/test_weight_reader.py|WEIGHT-READER TESTS: all passed
tokenizer-vocab|$PY tests/python/test_tokenizer_vocab.py|TOKENIZER-VOCAB TESTS: all passed
tokenizer-merges|$PY tests/python/test_tokenizer_merges.py|TOKENIZER-MERGES TESTS: all passed
class-tables|$PY tests/python/test_class_tables.py|CLASS-TABLES TESTS: all passed
tokenizer-reader|$PY tests/python/test_tokenizer_reader.py|TOKENIZER-READER TESTS: all passed
format-docs|$PY tests/python/test_format_docs.py|FORMAT-DOCS TESTS: all passed
tokenizer-fixture|$PY tests/python/test_tokenizer_fixture.py|TOKENIZER-FIXTURE TESTS: all passed
acceptance-fixture|$PY tests/python/test_acceptance_fixture.py|ACCEPTANCE-FIXTURE TESTS: all passed
check-docs-props|$PY tests/python/test_check_docs.py|CHECK-DOCS TESTS: all passed
bench-m10|$PY tests/python/test_bench_m10.py|BENCH-M10 TESTS: all passed
check-docs|"$MAKE_CMD" -s --no-print-directory check-docs|check-docs: ok
convert-determinism|tests/integration/convert-determinism.sh|CONVERT-DETERMINISM TESTS: all passed
convert-interrupt|tests/integration/convert-interrupt.sh|CONVERT-INTERRUPT TESTS: all passed
EOF
)

failed=()
while IFS='|' read -r name cmd expect; do
    [ -n "$name" ] || continue
    log="$LOG_DIR/$name.log"
    echo "== $name: $cmd"
    # stdin from /dev/null so no test can read the table being iterated.
    bash -c "$cmd" </dev/null 2>&1 | tee "$log"
    st=${PIPESTATUS[0]}
    last=$(awk 'NF { l = $0 } END { print l }' "$log")
    reason=
    if [ "$st" -ne 0 ]; then
        reason="exit status $st"
    elif [ "$last" != "$expect" ]; then
        reason="last line is '$last', expected '$expect'"
    elif grep -q '^SKIP' "$log"; then
        reason="a check was skipped"
    fi
    if [ -z "$reason" ]; then
        echo "$name: passed"
    else
        echo "$name: FAILED ($reason; log: $log)"
        failed+=("$name")
    fi
done <<<"$TESTS"

# 3. tests/fixtures/ unchanged: same bytes as before the run, and no
# working-tree change against the index (modified, deleted or untracked).
# Entries that are only staged (index column set, work-tree column blank,
# e.g. "A " before the first commit) have work tree == index and are allowed.
reason=
if [ "$(fixture_hashes)" != "$fixtures_before" ]; then
    reason="fixture bytes changed during the run"
fi
dirty=$(git status --porcelain -- "$FIXTURE_DIR/" | awk 'substr($0, 2, 1) != " "')
if [ -n "$dirty" ]; then
    printf '%s\n' "$dirty"
    reason="${reason:+$reason; }git status shows work-tree changes"
fi
if [ -z "$reason" ]; then
    echo "fixtures-unchanged: passed"
else
    echo "fixtures-unchanged: FAILED ($reason)"
    failed+=(fixtures-unchanged)
fi

if [ "${#failed[@]}" -eq 0 ]; then
    echo "M1 TESTS: all passed"
    exit 0
fi
echo "M1 TESTS: FAILED: ${failed[*]}"
exit 1
