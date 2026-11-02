#!/usr/bin/env bash
# Cases for scripts/bootstrap.sh (Requirement 1 criteria 1 to 8).
#
# dpkg-query, sudo, apt-get, cobc and python3.12 are replaced by stubs in a
# temp dir placed first on PATH. The real sudo and apt-get are never run: the
# sudo stub only logs and hands apt-get to the apt-get stub by absolute path.
# Terminal cases run the script under `script -qec`, which gives it a pty as
# standard input; the answer is fed through the pty.

set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BOOTSTRAP="$ROOT/scripts/bootstrap.sh"
REQUIRED=(gnucobol3 libopenblas-dev python3.12 python3.12-venv gcc make)

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-cases.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
STUBS="$WORK/stubs"
mkdir -p "$STUBS"

# ---------------------------------------------------------------- stubs
# State lives in $STATE_DIR: `installed` (one package per line), `sudo.log`
# and `apt.log` (one line per invocation, arguments joined by spaces).

cat > "$STUBS/dpkg-query" <<'EOF'
#!/usr/bin/env bash
fmt="" pkg=""
for a in "$@"; do
    case "$a" in
        -W) ;;
        -f=*) fmt="${a#-f=}" ;;
        *) pkg="$a" ;;
    esac
done
if ! grep -qxF -- "$pkg" "$STATE_DIR/installed" 2>/dev/null; then
    echo "dpkg-query: no packages found matching $pkg" >&2
    exit 1
fi
case "$fmt" in
    '${Status}') printf 'install ok installed' ;;
    '${Version}') printf '0.3.26+ds-1' ;;
    *) printf 'unexpected format %s' "$fmt" ;;
esac
EOF

cat > "$STUBS/sudo" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STATE_DIR/sudo.log"
if [ "${STUB_SUDO_STATUS:-0}" -ne 0 ]; then
    exit "$STUB_SUDO_STATUS"
fi
if [ "${1:-}" != "apt-get" ]; then
    echo "sudo stub: refusing $1" >&2
    exit 99
fi
shift
exec "$STUB_DIR/apt-get" "$@"
EOF

# STUB_APT_MODE: ok (install all), fail (exit 100, install nothing),
# partial (exit 0, leave out STUB_APT_SKIP), failok (install all, exit 100).
cat > "$STUBS/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STATE_DIR/apt.log"
mode="${STUB_APT_MODE:-ok}"
[ "${1:-}" = "install" ] && shift
[ "${1:-}" = "-y" ] && shift
if [ "$mode" = "fail" ]; then
    echo "E: stub failure" >&2
    exit 100
fi
for p in "$@"; do
    if [ "$mode" = "partial" ] && [ "$p" = "${STUB_APT_SKIP:-}" ]; then
        continue
    fi
    echo "$p" >> "$STATE_DIR/installed"
done
[ "$mode" = "failok" ] && exit 100
exit 0
EOF

cat > "$STUBS/cobc" <<'EOF'
#!/usr/bin/env bash
echo "cobc (GnuCOBOL) 3.1.2.0"
echo "second line"
EOF

cat > "$STUBS/python3.12" <<'EOF'
#!/usr/bin/env bash
echo "Python 3.12.3"
EOF

chmod +x "$STUBS"/*

# Make sure every command the script could use for installing is a stub.
for c in dpkg-query sudo apt-get; do
    resolved="$(PATH="$STUBS:/usr/bin:/bin" command -v "$c")"
    if [ "$resolved" != "$STUBS/$c" ]; then
        echo "FATAL: $c resolves to $resolved, not the stub" >&2
        exit 1
    fi
done

OS_UBUNTU="$WORK/os-ubuntu"
printf 'NAME="Ubuntu"\nID=ubuntu\nVERSION_ID="24.04"\n' > "$OS_UBUNTU"
OS_DEBIAN="$WORK/os-debian"
printf 'NAME="Debian GNU/Linux"\nID=debian\nVERSION_ID="12"\n' > "$OS_DEBIAN"
OS_JAMMY="$WORK/os-jammy"
printf 'ID=ubuntu\nVERSION_ID="22.04"\n' > "$OS_JAMMY"
OS_ABSENT="$WORK/os-absent"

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

# new_case <name> <os-release file> <installed packages...>
new_case() {
    CASE="$1"
    CASES=$((CASES + 1))
    STATE_DIR="$WORK/state-$CASES"
    mkdir -p "$STATE_DIR"
    : > "$STATE_DIR/installed"
    OS_FILE="$2"
    shift 2
    local p
    for p in "$@"; do echo "$p" >> "$STATE_DIR/installed"; done
    cp "$STATE_DIR/installed" "$STATE_DIR/installed.before"
    unset STUB_APT_MODE STUB_APT_SKIP STUB_SUDO_STATUS
}

env_run() {
    env PATH="$STUBS:/usr/bin:/bin" STATE_DIR="$STATE_DIR" STUB_DIR="$STUBS" \
        COBOTRON_OS_RELEASE="$OS_FILE" SHELL=/bin/bash \
        ${STUB_APT_MODE:+STUB_APT_MODE="$STUB_APT_MODE"} \
        ${STUB_APT_SKIP:+STUB_APT_SKIP="$STUB_APT_SKIP"} \
        ${STUB_SUDO_STATUS:+STUB_SUDO_STATUS="$STUB_SUDO_STATUS"} \
        "$@"
}

# Standard input is not a terminal (a file, here /dev/null or a pipe).
run_notty() {
    OUT="$(env_run bash "$BOOTSTRAP" < "${1:-/dev/null}" 2>&1)"
    STATUS=$?
}

# Standard input is a pty. $1 is the input file fed to the pty
# (/dev/null gives end of input with no answer).
# script feeds the whole input to the pty at once, so the pty echoes the
# answer before the prompt is printed and no newline follows the prompt.
# The output is normalised: carriage returns removed, a line break after the
# prompt, so the next line of the script starts its own line as on a terminal.
run_tty() {
    OUT="$(env_run script -qec "bash '$BOOTSTRAP'" /dev/null < "$1" 2>&1)"
    STATUS=$?
    OUT="$(printf '%s\n' "$OUT" | tr -d '\r' | sed 's/\[y\/N\] /[y\/N]\n/')"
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
expect_last_line() {
    local last
    last="$(printf '%s\n' "$OUT" | sed '/^$/d' | tail -n 1)"
    [ "$last" = "$1" ] || fail "last line '$last', expected '$1'"
}
expect_warnings() {
    local n
    n="$(grep -c '^BOOTSTRAP: warning:' <<< "$OUT")"
    [ "$n" -eq "$1" ] || fail "$n warning lines, expected $1"
}
expect_prompt() {
    grep -qF -- '[y/N]' <<< "$OUT" || fail "no [y/N] prompt"
}
expect_no_prompt() {
    ! grep -qF -- '[y/N]' <<< "$OUT" || fail "unexpected [y/N] prompt"
}
expect_sudo_uninvoked() {
    if [ -s "$STATE_DIR/sudo.log" ]; then
        fail "sudo invoked: $(cat "$STATE_DIR/sudo.log")"
    fi
    if [ -s "$STATE_DIR/apt.log" ]; then
        fail "apt-get invoked: $(cat "$STATE_DIR/apt.log")"
    fi
}
expect_sudo_log() {
    local got
    got="$(cat "$STATE_DIR/sudo.log" 2>/dev/null)"
    [ "$got" = "$1" ] || fail "sudo log '$got', expected '$1'"
}
expect_installed_unchanged() {
    cmp -s "$STATE_DIR/installed" "$STATE_DIR/installed.before" \
        || fail "installed packages changed"
}
expect_present_report() {
    expect_line "cobc: cobc (GnuCOBOL) 3.1.2.0"
    expect_line "libopenblas-dev: 0.3.26+ds-1"
    expect_line "python3.12: Python 3.12.3"
    # Version lines come before the final line, in this order.
    local order
    order="$(grep -E '^(cobc|libopenblas-dev|python3\.12): |^BOOTSTRAP: all packages present$' <<< "$OUT" \
        | cut -d: -f1 | tr '\n' ' ')"
    [ "$order" = "cobc libopenblas-dev python3.12 BOOTSTRAP " ] \
        || fail "version line order '$order'"
    expect_last_line "BOOTSTRAP: all packages present"
}
show_on_failure() {
    if [ "$FAILURES" -gt "$1" ]; then
        printf '%s\n' "--- output of [$CASE] (status $STATUS) ---" "$OUT" "---"
    fi
}

ANSWER_Y="$WORK/answer-y";       printf 'y\n' > "$ANSWER_Y"
ANSWER_UY="$WORK/answer-Y";      printf 'Y\n' > "$ANSWER_UY"
ANSWER_N="$WORK/answer-n";       printf 'n\n' > "$ANSWER_N"
ANSWER_EMPTY="$WORK/answer-empty"; printf '\n' > "$ANSWER_EMPTY"
ANSWER_YES="$WORK/answer-yes";   printf 'yes\n' > "$ANSWER_YES"

MISS2_LINE="BOOTSTRAP: missing: libopenblas-dev gcc"
MISS2_CMD="BOOTSTRAP: command: sudo apt-get install -y libopenblas-dev gcc"
SOME=(gnucobol3 python3.12 python3.12-venv make)   # libopenblas-dev, gcc missing

# ---------------------------------------------------------------- criteria 1, 6, 7
for os in ubuntu debian jammy absent; do
    case "$os" in
        ubuntu) f="$OS_UBUNTU"; w=0 ;;
        debian) f="$OS_DEBIAN"; w=1 ;;
        jammy) f="$OS_JAMMY"; w=1 ;;
        absent) f="$OS_ABSENT"; w=1 ;;
    esac
    for mode in notty tty; do
        before=$FAILURES
        new_case "all present, os=$os, $mode" "$f" "${REQUIRED[@]}"
        if [ "$mode" = notty ]; then run_notty; else run_tty /dev/null; fi
        expect_status 0
        expect_warnings "$w"
        expect_present_report
        expect_no_prompt
        expect_sudo_uninvoked
        show_on_failure "$before"
    done
done

# Warning content: names ID and VERSION_ID, or says the file is absent.
before=$FAILURES
new_case "warning names debian 12" "$OS_DEBIAN" "${REQUIRED[@]}"
run_notty
grep '^BOOTSTRAP: warning:' <<< "$OUT" | grep -qF 'ID=debian VERSION_ID=12' \
    || fail "warning does not name ID=debian VERSION_ID=12"
show_on_failure "$before"

before=$FAILURES
new_case "warning names ubuntu 22.04" "$OS_JAMMY" "${REQUIRED[@]}"
run_notty
grep '^BOOTSTRAP: warning:' <<< "$OUT" | grep -qF 'ID=ubuntu VERSION_ID=22.04' \
    || fail "warning does not name ID=ubuntu VERSION_ID=22.04"
show_on_failure "$before"

before=$FAILURES
new_case "warning says absent" "$OS_ABSENT" "${REQUIRED[@]}"
run_notty
grep '^BOOTSTRAP: warning:' <<< "$OUT" | grep -qF 'absent' \
    || fail "warning does not say the file is absent"
show_on_failure "$before"

# ---------------------------------------------------------------- criterion 5
for os in ubuntu absent; do
    [ "$os" = ubuntu ] && f="$OS_UBUNTU" w=0 || { f="$OS_ABSENT"; w=1; }
    before=$FAILURES
    new_case "missing, not a tty, os=$os" "$f" "${SOME[@]}"
    run_notty "$ANSWER_Y"   # a y on a non-terminal stdin must be ignored
    expect_status 1
    expect_warnings "$w"
    expect_line "$MISS2_LINE"
    expect_line "$MISS2_CMD"
    expect_no_prompt
    expect_no_line "BOOTSTRAP: all packages present"
    expect_sudo_uninvoked
    expect_installed_unchanged
    show_on_failure "$before"
done

before=$FAILURES
new_case "nothing installed, not a tty" "$OS_UBUNTU"
run_notty
expect_status 1
expect_line "BOOTSTRAP: missing: ${REQUIRED[*]}"
expect_line "BOOTSTRAP: command: sudo apt-get install -y ${REQUIRED[*]}"
expect_sudo_uninvoked
show_on_failure "$before"

# ---------------------------------------------------------------- criteria 2, 4
for ans in n empty EOF yes; do
    case "$ans" in
        n) inp="$ANSWER_N" ;;
        empty) inp="$ANSWER_EMPTY" ;;
        EOF) inp=/dev/null ;;
        yes) inp="$ANSWER_YES" ;;
    esac
    before=$FAILURES
    new_case "missing, tty, answer=$ans" "$OS_UBUNTU" "${SOME[@]}"
    run_tty "$inp"
    expect_status 1
    expect_warnings 0
    expect_line "$MISS2_LINE"
    expect_line "$MISS2_CMD"
    expect_prompt
    expect_line "BOOTSTRAP: not installed; run the command above manually"
    expect_no_line "BOOTSTRAP: all packages present"
    expect_sudo_uninvoked
    expect_installed_unchanged
    # Missing list and command come before the prompt.
    head_part="$(sed -n '1,/\[y\/N\]/p' <<< "$OUT")"
    grep -qxF -- "$MISS2_CMD" <<< "$head_part" || fail "command not printed before the prompt"
    show_on_failure "$before"
done

# ---------------------------------------------------------------- criteria 3, 7
for inp in "$ANSWER_Y" "$ANSWER_UY"; do
    before=$FAILURES
    new_case "missing, tty, answer=$(head -c 1 "$inp"), install ok" "$OS_UBUNTU" "${SOME[@]}"
    STUB_APT_MODE=ok
    run_tty "$inp"
    expect_status 0
    expect_warnings 0
    expect_line "$MISS2_CMD"
    expect_prompt
    expect_sudo_log "apt-get install -y libopenblas-dev gcc"
    expect_present_report
    show_on_failure "$before"
done

# Warning still exactly one line on the install path.
before=$FAILURES
new_case "missing, tty, y, install ok, os=debian" "$OS_DEBIAN" "${SOME[@]}"
STUB_APT_MODE=ok
run_tty "$ANSWER_Y"
expect_status 0
expect_warnings 1
expect_sudo_log "apt-get install -y libopenblas-dev gcc"
expect_present_report
show_on_failure "$before"

# ---------------------------------------------------------------- criterion 8
before=$FAILURES
new_case "missing, tty, y, apt-get fails" "$OS_UBUNTU" "${SOME[@]}"
STUB_APT_MODE=fail
run_tty "$ANSWER_Y"
expect_nonzero
expect_sudo_log "apt-get install -y libopenblas-dev gcc"
expect_line "BOOTSTRAP: still missing: libopenblas-dev gcc"
expect_no_line "BOOTSTRAP: all packages present"
expect_installed_unchanged
show_on_failure "$before"

before=$FAILURES
new_case "missing, tty, y, sudo fails" "$OS_UBUNTU" "${SOME[@]}"
STUB_SUDO_STATUS=1
run_tty "$ANSWER_Y"
expect_nonzero
expect_sudo_log "apt-get install -y libopenblas-dev gcc"
expect_line "BOOTSTRAP: still missing: libopenblas-dev gcc"
expect_no_line "BOOTSTRAP: all packages present"
show_on_failure "$before"

before=$FAILURES
new_case "missing, tty, y, install exits 0 but gcc still missing" "$OS_UBUNTU" "${SOME[@]}"
STUB_APT_MODE=partial
STUB_APT_SKIP=gcc
run_tty "$ANSWER_Y"
expect_nonzero
expect_sudo_log "apt-get install -y libopenblas-dev gcc"
expect_line "BOOTSTRAP: still missing: gcc"
expect_no_line "BOOTSTRAP: all packages present"
show_on_failure "$before"

before=$FAILURES
new_case "missing, tty, y, install exits non-zero after installing" "$OS_UBUNTU" "${SOME[@]}"
STUB_APT_MODE=failok
run_tty "$ANSWER_Y"
expect_nonzero
expect_sudo_log "apt-get install -y libopenblas-dev gcc"
grep -q '^BOOTSTRAP: still missing:' <<< "$OUT" || fail "no still-missing line"
expect_no_line "BOOTSTRAP: all packages present"
show_on_failure "$before"

# ---------------------------------------------------------------- result
echo "BOOTSTRAP-CASES: $CASES cases, $FAILURES failures"
if [ "$FAILURES" -ne 0 ]; then
    echo "BOOTSTRAP-CASES TESTS: FAILED"
    exit 1
fi
echo "BOOTSTRAP-CASES TESTS: all passed"
exit 0
