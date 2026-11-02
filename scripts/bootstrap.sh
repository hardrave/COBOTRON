#!/usr/bin/env bash
# Check the Ubuntu 24.04 packages COBOTRON needs and offer to install the
# missing ones with sudo. See Requirement 1 and the Bootstrap_Script section
# of the M1 design.
#
# sudo, apt-get and dpkg-query are looked up on PATH, so tests can put stubs
# in front of them. COBOTRON_OS_RELEASE overrides /etc/os-release (tests only).

set -u

REQUIRED_PACKAGES=(gnucobol3 libopenblas-dev python3.12 python3.12-venv gcc make)
OS_RELEASE="${COBOTRON_OS_RELEASE:-/etc/os-release}"

# 1. OS check: at most one warning line, never fatal.
os_check() {
    if [ ! -r "$OS_RELEASE" ]; then
        echo "BOOTSTRAP: warning: expected ubuntu 24.04, $OS_RELEASE absent"
        return
    fi
    local id="" version_id="" key value
    while IFS='=' read -r key value; do
        value="${value%\"}"
        value="${value#\"}"
        value="${value%\'}"
        value="${value#\'}"
        case "$key" in
            ID) id="$value" ;;
            VERSION_ID) version_id="$value" ;;
        esac
    done < "$OS_RELEASE"
    if [ "$id" != "ubuntu" ] || [ "$version_id" != "24.04" ]; then
        echo "BOOTSTRAP: warning: expected ubuntu 24.04, found ID=$id VERSION_ID=$version_id"
    fi
}

# 2. Package check: fills MISSING with the absent packages, in required order.
MISSING=()
check_packages() {
    MISSING=()
    local pkg status
    for pkg in "${REQUIRED_PACKAGES[@]}"; do
        status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)"
        if [ "$status" != "install ok installed" ]; then
            MISSING+=("$pkg")
        fi
    done
}

# 3. All present: version lines, then the final line.
report_present() {
    local cobc_version openblas_version python_version
    cobc_version="$(cobc --version 2>&1 | head -n 1)"
    openblas_version="$(dpkg-query -W -f='${Version}' libopenblas-dev 2>/dev/null)"
    python_version="$(python3.12 --version 2>&1)"
    echo "cobc: $cobc_version"
    echo "libopenblas-dev: $openblas_version"
    echo "python3.12: $python_version"
    echo "BOOTSTRAP: all packages present"
    exit 0
}

os_check
check_packages
if [ "${#MISSING[@]}" -eq 0 ]; then
    report_present
fi

# 4. Missing packages: show them and the exact command.
echo "BOOTSTRAP: missing: ${MISSING[*]}"
echo "BOOTSTRAP: command: sudo apt-get install -y ${MISSING[*]}"

if [ ! -t 0 ]; then
    exit 1
fi

answer=""
printf 'Install now with sudo? [y/N] '
if ! read -r answer; then
    answer=""
    echo
fi
case "$answer" in
    y | Y) ;;
    *)
        echo "BOOTSTRAP: not installed; run the command above manually"
        exit 1
        ;;
esac

# 5. After y: install only the missing packages, then check everything again.
TO_INSTALL=("${MISSING[@]}")
sudo apt-get install -y "${TO_INSTALL[@]}"
install_status=$?
check_packages
if [ "$install_status" -ne 0 ]; then
    if [ "${#MISSING[@]}" -eq 0 ]; then
        echo "BOOTSTRAP: still missing: none (sudo apt-get install exited $install_status)"
    else
        echo "BOOTSTRAP: still missing: ${MISSING[*]}"
    fi
    exit 1
fi
if [ "${#MISSING[@]}" -ne 0 ]; then
    echo "BOOTSTRAP: still missing: ${MISSING[*]}"
    exit 1
fi
report_present
