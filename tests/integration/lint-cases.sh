#!/usr/bin/env bash
# Cases for `make lint` (Requirement 4 criteria 2, 4, 5 and 6).
#
# Offender cases run the real Makefile against the real .venv/bin/ruff, with
# LINT_DIRS pointed at temp dirs, so nothing in the repository is linted or
# touched. Version-mismatch and venv-missing cases run `make -C` in a temp
# copy of the repository skeleton (Makefile, ruff.toml, requirements.lock)
# with its own fake .venv; the real .venv is never modified.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lint-cases.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
WANT="$(sed -n 's/^ruff==//p' "$ROOT/requirements.lock")"
# ---------------------------------------------------------------- harness
FAILURES=0
CASES=0
CASE=""
OUT=""
STATUS=0
fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
    BEFORE=$FAILURES
}
# run_make <dir> [make args...]: make lint in <dir>, output and status kept.
run_make() {
    local dir="$1"
    shift
    OUT="$(make -s --no-print-directory -C "$dir" lint "$@" 2>&1)"
    STATUS=$?
}
expect_status() {
    [ "$STATUS" -eq "$1" ] || fail "exit status $STATUS, expected $1"
}
expect_nonzero() {
    [ "$STATUS" -ne 0 ] || fail "exit status 0, expected non-zero"
}
expect_line() {
    grep -qxF -- "$1" <<< "$OUT" || fail "missing line: $1"
}
expect_no_line() {
    ! grep -qxF -- "$1" <<< "$OUT" || fail "unexpected line: $1"
}
expect_text() {
    grep -qF -- "$1" <<< "$OUT" || fail "missing text: $1"
}
expect_no_text() {
    ! grep -qF -- "$1" <<< "$OUT" || fail "unexpected text: $1"
}
expect_last_line() {
    local last
    last="$(printf '%s\n' "$OUT" | sed '/^$/d' | tail -n 1)"
    [ "$last" = "$1" ] || fail "last line '$last', expected '$1'"
}
# hashes <dir...>: sorted SHA-256 list of every file under the dirs.
hashes() {
    find "$@" -type f -print0 | sort -z | xargs -0 sha256sum
}
show_on_failure() {
    if [ "$FAILURES" -gt "$BEFORE" ]; then
        printf '%s\n' "--- output of [$CASE] (status $STATUS) ---" "$OUT" "---"
    fi
}
# Markers of each mode having run: ruff check prints its findings or
# "All checks passed!"; ruff format --check prints "Would reformat:" lines or
# "N file(s) already formatted".
CHECK_RAN='^(All checks passed!|.*: [A-Z]+[0-9]+ |Found [0-9]+ error)'
FORMAT_RAN='^(Would reformat: |[0-9]+ files? already formatted|[0-9]+ files? would be reformatted)'
expect_check_ran() {
    grep -qE -- "$CHECK_RAN" <<< "$OUT" || fail "ruff check did not run"
}
expect_format_ran() {
    grep -qE -- "$FORMAT_RAN" <<< "$OUT" || fail "ruff format --check did not run"
}
expect_no_mode_ran() {
    ! grep -qE -- "$CHECK_RAN" <<< "$OUT" || fail "ruff check ran"
    ! grep -qE -- "$FORMAT_RAN" <<< "$OUT" || fail "ruff format --check ran"
}
[ -n "$WANT" ] || { echo "LINT-CASES: no ruff pin in requirements.lock"; exit 1; }
[ -x "$ROOT/.venv/bin/ruff" ] || { echo "LINT-CASES: $ROOT/.venv/bin/ruff missing (run make venv)"; exit 1; }
# ---------------------------------------------------------------- offender dirs
# check-only: unused import (F401), already in ruff format style.
# format-only: single quotes, which ruff format rewrites; no selected lint
# rule fires. It sits in a subdirectory, so subdirectories are covered too.
# clean: passes both modes.
CHECK_DIR="$WORK/check-only"
FORMAT_DIR="$WORK/format-only"
CLEAN_DIR="$WORK/clean"
mkdir -p "$CHECK_DIR" "$FORMAT_DIR/nested" "$CLEAN_DIR"
printf 'import os\n' > "$CHECK_DIR/unused_import.py"
printf 'X = "a"\n' > "$CHECK_DIR/fine.py"
printf "X = 'a'\n" > "$FORMAT_DIR/nested/single_quotes.py"
printf 'X = "a"\n' > "$CLEAN_DIR/fine.py"
REPO_HASHES_BEFORE="$(cd "$ROOT" && hashes tools tests/python)"
TEMP_HASHES_BEFORE="$(hashes "$CHECK_DIR" "$FORMAT_DIR" "$CLEAN_DIR")"
# Criteria 2 and 4: every file has the same SHA-256 after the run.
expect_unchanged() {
    [ "$(hashes "$CHECK_DIR" "$FORMAT_DIR" "$CLEAN_DIR")" = "$TEMP_HASHES_BEFORE" ] \
        || fail "a temp file changed (SHA-256)"
    [ "$(cd "$ROOT" && hashes tools tests/python)" = "$REPO_HASHES_BEFORE" ] \
        || fail "a file under tools/ or tests/python/ changed (SHA-256)"
}
# ---------------------------------------------------------------- criterion 4
new_case "check-only offender"
run_make "$ROOT" LINT_DIRS="$CHECK_DIR"
expect_nonzero
expect_check_ran
expect_format_ran
expect_text "$CHECK_DIR/unused_import.py"
expect_text "F401"
expect_line "LINT: check failed"
expect_no_line "LINT: format-check failed"
expect_no_line "LINT: ok"
expect_unchanged
show_on_failure
new_case "format-only offender"
run_make "$ROOT" LINT_DIRS="$FORMAT_DIR"
expect_nonzero
expect_check_ran
expect_line "All checks passed!"
expect_format_ran
expect_text "$FORMAT_DIR/nested/single_quotes.py"
expect_no_line "LINT: check failed"
expect_line "LINT: format-check failed"
expect_no_line "LINT: ok"
expect_unchanged
show_on_failure
new_case "both offenders"
run_make "$ROOT" LINT_DIRS="$CHECK_DIR $FORMAT_DIR"
expect_nonzero
expect_check_ran
expect_format_ran
expect_text "$CHECK_DIR/unused_import.py"
expect_text "$FORMAT_DIR/nested/single_quotes.py"
expect_line "LINT: check failed"
expect_line "LINT: format-check failed"
expect_no_line "LINT: ok"
expect_unchanged
show_on_failure
# Control: the same Makefile and LINT_DIRS mechanism accepts a clean dir.
new_case "clean dir"
run_make "$ROOT" LINT_DIRS="$CLEAN_DIR"
expect_status 0
expect_check_ran
expect_format_ran
expect_no_line "LINT: check failed"
expect_no_line "LINT: format-check failed"
expect_last_line "LINT: ok"
expect_unchanged
show_on_failure
# ---------------------------------------------------------------- criterion 5
# Skeleton copy with its own .venv. The fake ruff logs every invocation, so a
# mode that ran shows up in the log even if its output were lost.
SKEL="$WORK/skeleton"
mkdir -p "$SKEL/tools" "$SKEL/tests/python"
cp "$ROOT/Makefile" "$ROOT/ruff.toml" "$ROOT/requirements.lock" "$SKEL/"
printf 'import os\n' > "$SKEL/tools/offender.py"
fake_ruff() {
    mkdir -p "$SKEL/.venv/bin"
    cat > "$SKEL/.venv/bin/ruff" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$SKEL/ruff.log"
if [ "\${1:-}" = "--version" ]; then echo "ruff $1"; exit 0; fi
echo "fake ruff: mode \$1 ran" >&2
exit 0
EOF
    chmod +x "$SKEL/.venv/bin/ruff"
}
expect_ruff_log() {
    local got
    got="$(cat "$SKEL/ruff.log" 2>/dev/null)"
    [ "$got" = "$1" ] || fail "ruff invocations '$got', expected '$1'"
}
new_case "ruff version mismatch"
rm -rf "$SKEL/.venv" "$SKEL/ruff.log"
fake_ruff "0.0.1"
run_make "$SKEL"
expect_nonzero
expect_line "LINT: expected ruff $WANT"
expect_line "LINT: installed ruff 0.0.1"
expect_no_text "fake ruff: mode"
expect_ruff_log "--version"
expect_no_mode_ran
expect_no_line "LINT: ok"
show_on_failure
# Control for the fake: with the pinned version reported, the modes do run,
# so the mismatch case above proves the version check stopped them.
new_case "fake ruff at pinned version runs both modes"
rm -rf "$SKEL/.venv" "$SKEL/ruff.log"
fake_ruff "$WANT"
run_make "$SKEL"
expect_status 0
expect_text "fake ruff: mode check ran"
expect_text "fake ruff: mode format ran"
expect_ruff_log "$(printf '%s\n' --version \
    "check --no-fix --config ruff.toml tools tests/python" \
    "format --check --config ruff.toml tools tests/python")"
show_on_failure
new_case "venv missing"
rm -rf "$SKEL/.venv" "$SKEL/ruff.log"
run_make "$SKEL"
expect_nonzero
expect_line "LINT: expected ruff $WANT"
expect_line "LINT: venv missing"
expect_no_text "LINT: installed ruff"
expect_no_mode_ran
expect_no_line "LINT: ok"
[ ! -e "$SKEL/.venv" ] || fail "make lint created .venv"
show_on_failure
# ---------------------------------------------------------------- criterion 6
for f in tools/__init__.py tests/python/harness.py; do
    new_case "show-settings target version for $f"
    OUT="$(cd "$ROOT" && .venv/bin/ruff check --show-settings "$f" 2>&1)"
    STATUS=$?
    expect_status 0
    expect_line "linter.target_version = Py312"
    expect_line "formatter.target_version = Py312"
    show_on_failure
done
# ---------------------------------------------------------------- result
echo "LINT-CASES: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "LINT-CASES TESTS: FAILED"
    exit 1
fi
echo "LINT-CASES TESTS: all passed"
exit 0
