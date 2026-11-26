#!/usr/bin/env bash
# Cases for install.sh (Requirement 10: the Install_Smoke_Test).
#
# install.sh is a pure orchestrator: it runs the four make steps (bootstrap,
# download, convert, build/cobotron) in order through MAKE_CMD="${MAKE:-make}",
# announcing each and stopping on the first failure. This smoke test replaces
# make with a stub selected via MAKE=<stub> so no real apt, download, convert or
# compile runs and no model is loaded (R10.1, R10.5). The stub logs each target
# it is called with to $STATE_DIR/targets.log and exits with a per-target
# configurable status, so the cases can assert step order (R10.2), stop-on-
# failure with a non-zero exit (R10.3), the begin/failed messages (R10.4), and
# that no Hugging Face token value leaks into the installer's output (R3.3).

set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INSTALL="$ROOT/install.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/install-cases.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- stub
# The make stub: install.sh calls `"$MAKE_CMD" "$target"`, so the stub receives
# the target name as $1. It records every target to $STATE_DIR/targets.log (one
# per line, in call order) and exits with ${STUB_FAIL_STATUS:-1} when the target
# equals ${STUB_FAIL:-} (the step a case wants to fail), 0 otherwise.
STUB="$WORK/make-stub"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
target="$1"
echo "$target" >> "$STATE_DIR/targets.log"
if [ "$target" = "${STUB_FAIL:-}" ]; then
    echo "stub: $target failing" >&2
    exit "${STUB_FAIL_STATUS:-1}"
fi
exit 0
EOF
chmod +x "$STUB"

# ---------------------------------------------------------------- harness
# State lives in $STATE_DIR: targets.log (targets the stub was called with),
# out (captured stdout), err (captured stderr).
FAILURES=0
CASES=0
CASE=""
OUT=""
ERR=""
STATUS=0

fail() {
    echo "FAIL [$CASE]: $*"
    FAILURES=$((FAILURES + 1))
}

# new_case <name>: fresh state dir, cleared overrides.
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
    STATE_DIR="$WORK/state-$CASES"
    mkdir -p "$STATE_DIR"
    : > "$STATE_DIR/targets.log"
    unset STUB_FAIL STUB_FAIL_STATUS HF_TOKEN
    HF_TOKEN_FILE=""
}

# Run install.sh with make replaced by the stub. stdout and stderr are captured
# to separate files so a case can assert the stream each line belongs to.
env_run() {
    env MAKE="$STUB" STATE_DIR="$STATE_DIR" \
        ${STUB_FAIL:+STUB_FAIL="$STUB_FAIL"} \
        ${STUB_FAIL_STATUS:+STUB_FAIL_STATUS="$STUB_FAIL_STATUS"} \
        ${HF_TOKEN:+HF_TOKEN="$HF_TOKEN"} \
        bash "$INSTALL" > "$STATE_DIR/out" 2> "$STATE_DIR/err"
    STATUS=$?
    OUT="$(cat "$STATE_DIR/out")"
    ERR="$(cat "$STATE_DIR/err")"
}

expect_status() {
    [ "$STATUS" -eq "$1" ] || fail "exit status $STATUS, expected $1"
}
expect_nonzero() {
    [ "$STATUS" -ne 0 ] || fail "exit status 0, expected non-zero"
}
# A line on stdout.
expect_out_line() {
    grep -qxF -- "$1" <<< "$OUT" || fail "missing stdout line: $1"
}
# A line on stderr.
expect_err_line() {
    grep -qxF -- "$1" <<< "$ERR" || fail "missing stderr line: $1"
}
# targets.log is exactly the given sequence, in order.
expect_targets() {
    local want got
    want="$(printf '%s\n' "$@")"
    got="$(cat "$STATE_DIR/targets.log")"
    [ "$got" = "$want" ] || fail "targets.log is [$(tr '\n' ' ' < "$STATE_DIR/targets.log")], expected [$*]"
}
# A target never appears in targets.log.
expect_no_target() {
    ! grep -qxF -- "$1" "$STATE_DIR/targets.log" || fail "unexpected target invoked: $1"
}
# Neither stdout nor stderr contains the given substring anywhere.
expect_no_leak() {
    grep -qF -- "$1" "$STATE_DIR/out" "$STATE_DIR/err" && fail "leaked sentinel: $1"
    return 0
}
show_on_failure() {
    if [ "$FAILURES" -gt "$1" ]; then
        printf '%s\n' "--- [$CASE] status $STATUS ---" \
            "-- stdout --" "$OUT" "-- stderr --" "$ERR" \
            "-- targets --" "$(cat "$STATE_DIR/targets.log")" "---"
    fi
}

STEPS=(bootstrap download convert build/cobotron)

# ---------------------------------------------------------------- all-succeed order
before=$FAILURES
new_case "all steps succeed, fixed order"
env_run
expect_status 0
expect_targets bootstrap download convert build/cobotron
for s in "${STEPS[@]}"; do
    expect_out_line "INSTALL: $s"
done
expect_out_line "INSTALL: done"
show_on_failure "$before"

# ------------------------------------------------- one failure per step, in turn
# bootstrap fails: log stops at bootstrap, failed line on stderr, non-zero exit.
before=$FAILURES
new_case "bootstrap fails"
STUB_FAIL=bootstrap
env_run
expect_nonzero
expect_targets bootstrap
expect_err_line "INSTALL: bootstrap failed"
expect_no_target download
show_on_failure "$before"

before=$FAILURES
new_case "download fails"
STUB_FAIL=download
env_run
expect_nonzero
expect_targets bootstrap download
expect_err_line "INSTALL: download failed"
expect_no_target convert
show_on_failure "$before"

# convert fails: generic stop-on-failure surfaces the convert step (R4.4); no
# build step runs. The real CONVERT: missing... stop stays owned by convert.sh.
before=$FAILURES
new_case "convert fails"
STUB_FAIL=convert
env_run
expect_nonzero
expect_targets bootstrap download convert
expect_err_line "INSTALL: convert failed"
expect_no_target build/cobotron
show_on_failure "$before"

before=$FAILURES
new_case "build/cobotron fails"
STUB_FAIL=build/cobotron
env_run
expect_nonzero
expect_targets bootstrap download convert build/cobotron
expect_err_line "INSTALL: build/cobotron failed"
show_on_failure "$before"

# ---------------------------------------------------------------- token-leak guard
# Set a sentinel HF_TOKEN and a sentinel .hf_token (written under the temp dir so
# the repo working tree stays clean -- install.sh cd's to the repo root but never
# reads either; the token logic lives entirely in tools/download.py). The
# installer's combined output must contain neither sentinel.
before=$FAILURES
new_case "token value never leaks"
HF_TOKEN="COBOTRON-SENTINEL-ENV-TOKEN"
HF_TOKEN_FILE="$STATE_DIR/.hf_token"
printf '%s\n' "COBOTRON-SENTINEL-FILE-TOKEN" > "$HF_TOKEN_FILE"
env_run
expect_status 0
expect_no_leak "COBOTRON-SENTINEL-ENV-TOKEN"
expect_no_leak "COBOTRON-SENTINEL-FILE-TOKEN"
show_on_failure "$before"

# ---------------------------------------------------------------- result
echo "INSTALL-SMOKE: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "INSTALL-SMOKE TESTS: FAILED"
    exit 1
fi
echo "INSTALL-SMOKE TESTS: all passed"
exit 0
