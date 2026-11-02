#!/usr/bin/env bash
# Regenerate requirements.lock from requirements.in (network required).
# Builds a throwaway venv in build/freeze-venv: torch from the PyTorch CPU
# index first, then requirements.in, then records `pip freeze --all` without
# pip, with torch's +cpu label removed, sorted, one name==version per line.
set -euo pipefail

cd "$(dirname "$0")/.."

CPU_INDEX=https://download.pytorch.org/whl/cpu
FREEZE_VENV=build/freeze-venv

fail() { echo "FREEZE: error: $*" >&2; exit 1; }

command -v python3.12 >/dev/null || fail "python3.12 not found"
[ -f requirements.in ] || fail "requirements.in not found"

torch_pin=$(grep -E '^torch==' requirements.in | head -n 1)
[ -n "$torch_pin" ] || fail "requirements.in has no torch== pin"

rm -rf "$FREEZE_VENV"
mkdir -p build
python3.12 -m venv "$FREEZE_VENV" || fail "creating $FREEZE_VENV failed"
pip="$FREEZE_VENV/bin/pip"

"$pip" install --disable-pip-version-check --quiet \
    --index-url "$CPU_INDEX" "$torch_pin" || fail "installing $torch_pin from the CPU index failed"
"$pip" install --disable-pip-version-check --quiet \
    -r requirements.in || fail "installing requirements.in failed"
"$pip" check || fail "pip check failed"

tmp=build/requirements.lock.tmp
trap 'rm -f "$tmp"' EXIT
"$pip" freeze --all --disable-pip-version-check \
    | grep -v '^pip==' \
    | sed -E 's/^(torch==[^+]+)\+cpu$/\1/' \
    | LC_ALL=C sort -f >"$tmp"

# Every line must be an exact pin; anything else (editable, URL) is an error.
if grep -vqE '^[A-Za-z0-9._-]+==[^=[:space:]]+$' "$tmp"; then
    grep -vE '^[A-Za-z0-9._-]+==[^=[:space:]]+$' "$tmp" >&2
    fail "pip freeze produced lines that are not name==version"
fi
grep -q '+' "$tmp" && fail "a local version label remains in the lock"

mv "$tmp" requirements.lock
trap - EXIT
echo "FREEZE: wrote requirements.lock ($(wc -l <requirements.lock) packages)"
