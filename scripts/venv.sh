#!/usr/bin/env bash
# Create or repair .venv so that it holds exactly the packages in
# requirements.lock, with torch from the PyTorch CPU wheel index.
# See Requirement 3 and the "Python environment" section of the M1 design.
#
#   .venv/ absent:  create it (steps 1 to 5); on any failure remove it again.
#   .venv/ passes tools.venv_check:  print "VENV: up to date", install nothing.
#   .venv/ fails the check:  reinstall the pins, uninstall extra packages,
#                            then run the check again and exit with its status.
set -u
cd "$(dirname "$0")/.." || exit 1
export PYTHONPATH="$PWD"
export PYTHONPYCACHEPREFIX="$PWD/build/pycache"

CPU_INDEX=https://download.pytorch.org/whl/cpu
LOCK=requirements.lock
NO_TORCH=build/requirements-no-torch.txt
VENV=.venv
PIP=(.venv/bin/pip --disable-pip-version-check)
MAKE_CMD="${MAKE:-make}"

fail() { echo "VENV: error: $*"; exit 1; }

command -v python3.12 >/dev/null 2>&1 || fail "python3.12 not found"
[ -f "$LOCK" ] || fail "$LOCK not found"
torch_pin=$(grep -E '^torch==' "$LOCK" | head -n 1)
[ -n "$torch_pin" ] || fail "$LOCK has no torch== line"
mkdir -p build
grep -vE '^torch==' "$LOCK" >"$NO_TORCH" || fail "writing $NO_TORCH failed"

install_torch() {
    "${PIP[@]}" install --no-deps --progress-bar off --index-url "$CPU_INDEX" "$torch_pin"
}
install_rest() {
    "${PIP[@]}" install --no-deps --progress-bar off -r "$NO_TORCH"
}
pip_check() {
    "${PIP[@]}" check
}
run_venv_check() {
    "$MAKE_CMD" --no-print-directory venv-check
}

if [ ! -d "$VENV" ]; then
    # Create path. Any failing step removes the partial venv.
    step() {
        local n="$1" description="$2"
        shift 2
        echo "VENV: step $n: $description"
        if ! "$@"; then
            rm -rf "$VENV"
            fail "step $n ($description) failed"
        fi
    }
    step 1 "create .venv with python3.12" python3.12 -m venv "$VENV"
    step 2 "install $torch_pin from the CPU index" install_torch
    step 3 "install the other pinned packages" install_rest
    step 4 "pip check" pip_check
    step 5 "make venv-check" run_venv_check
    exit 0
fi

# .venv/ exists: check first.
check_output=$(.venv/bin/python -m tools.venv_check 2>&1)
check_status=$?
if [ "$check_status" -eq 0 ]; then
    echo "VENV: up to date"
    exit 0
fi

# Repair path: show what is wrong, reinstall the pins, remove extras.
printf '%s\n' "$check_output" | grep -E '^(MISMATCH |VENV CHECK: )'
extras=$(printf '%s\n' "$check_output" \
    | sed -nE 's/^MISMATCH ([^ ]+) pinned=not pinned installed=.*$/\1/p')

echo "VENV: repair: install $torch_pin from the CPU index"
install_torch || fail "repair step (install $torch_pin from the CPU index) failed"
echo "VENV: repair: install the other pinned packages"
install_rest || fail "repair step (install the other pinned packages) failed"
for pkg in $extras; do
    echo "VENV: repair: uninstall $pkg"
    "${PIP[@]}" uninstall -y "$pkg" || fail "uninstall $pkg failed"
done
echo "VENV: repair: pip check"
pip_check || fail "repair step (pip check) failed"
run_venv_check
exit $?
