#!/usr/bin/env bash
# Repo hygiene test (Requirement 19).
#
# Checks, all against git itself (the working tree is never modified):
#   ignored:   `git check-ignore` succeeds for the model files, build output,
#              the Venv and .hf_token (criterion 1);
#   tracked:   `git ls-files --error-unmatch` succeeds for both fixtures, the
#              checkpoint lock, requirements.lock, both format docs and
#              ruff.toml (criterion 2); "tracked" includes staged files;
#   index:     no index path under models/, build/ or .venv/, no .hf_token,
#              and no blob larger than 1,048,576 bytes (criterion 3);
#   token:     when an HF token is available (non-blank HF_TOKEN, else a
#              non-blank .hf_token, both stripped), no indexed file contains
#              it; only paths are printed, never the token (criterion 4).
# Prints `REPO-HYGIENE TESTS: all passed` and exits 0 when every check passes
# (criterion 5), otherwise one FAIL line per problem and exits 1.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 1
MAX_BYTES=1048576
FAILURES=0
fail() {
    echo "FAIL: $*"
    FAILURES=$((FAILURES + 1))
}

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "FAIL: $ROOT is not a git work tree"
    echo "REPO-HYGIENE TESTS: 1 failed"
    exit 1
fi

# Criterion 1: these paths must be ignored. --no-index tests the ignore rules
# even for a path that is (wrongly) in the index, so criterion 3 reports that
# case separately instead of hiding it here.
IGNORED=(
    models/
    models/Llama-3.2-1B-Instruct/model.safetensors
    models/cobotron/weights.bin
    models/cobotron/tokenizer.bin
    build/
    build/test-toolchain
    .venv/
    .hf_token
)
for p in "${IGNORED[@]}"; do
    git check-ignore -q --no-index -- "$p" || fail "not ignored: $p"
done

# Criterion 2: these files must be tracked (in the index).
TRACKED=(
    tests/fixtures/acceptance.json
    tests/fixtures/tokenizer-cases.json
    checkpoint-lock.json
    requirements.lock
    docs/weight-format.md
    docs/tokenizer-format.md
    ruff.toml
)
for p in "${TRACKED[@]}"; do
    git ls-files --error-unmatch -- "$p" >/dev/null 2>&1 || fail "not tracked: $p"
done

# Criterion 3: forbidden paths and oversized blobs in the index.
# `git ls-files -s -z` gives "<mode> <object> <stage>\t<path>" per entry.
while IFS= read -r -d '' entry; do
    meta=${entry%%$'\t'*}
    path=${entry#*$'\t'}
    case "$path" in
        models/* | build/* | .venv/* | .hf_token)
            fail "forbidden path in index: $path"
            ;;
    esac
    mode=${meta%% *}
    [ "$mode" = 160000 ] && continue # submodule commit, no blob
    obj=${meta#* }
    obj=${obj%% *}
    size=$(git cat-file -s "$obj") || {
        fail "cannot read index blob for $path"
        continue
    }
    if [ "$size" -gt "$MAX_BYTES" ]; then
        fail "file over $MAX_BYTES bytes in index: $path ($size bytes)"
    fi
done < <(git ls-files -s -z)

# Criterion 4: the HF token must not occur in any indexed file. -l prints
# paths only, so the token never reaches the output.
strip() {
    local s=$1
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}
token=$(strip "${HF_TOKEN:-}")
if [ -z "$token" ] && [ -f .hf_token ]; then
    token=$(strip "$(cat .hf_token)")
fi
if [ -n "$token" ]; then
    hits=$(git grep --cached -l -F -e "$token" 2>/dev/null)
    st=$?
    if [ "$st" -eq 0 ]; then
        while IFS= read -r p; do
            fail "HF token value found in indexed file: $p"
        done <<<"$hits"
    elif [ "$st" -ne 1 ]; then
        fail "git grep for the HF token failed with status $st"
    fi
else
    echo "NOTE: no HF token available (HF_TOKEN unset or blank, no .hf_token); token search not needed"
fi
unset token

if [ "$FAILURES" -eq 0 ]; then
    echo "REPO-HYGIENE TESTS: all passed"
    exit 0
fi
echo "REPO-HYGIENE TESTS: $FAILURES failed"
exit 1
