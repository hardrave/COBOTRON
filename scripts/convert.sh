#!/usr/bin/env bash
# make convert: check the Checkpoint, then run check-config, the Weight_Converter
# and the Tokenizer_Converter in that order, and print the SHA-256 of both
# outputs. See Requirement 14 and "Conversion orchestration" in the M1 design.
#
# Always regenerates both files (the converters write through atomic_output,
# so a failed or interrupted step leaves the previous files untouched).
#
# Exit status: 0 on success; 1 if a Checkpoint file is missing or a step fails;
# 130 or 143 if a step was interrupted by SIGINT or SIGTERM (the converters
# catch the signal, delete their temporary file and exit with that status).
set -u
cd "$(dirname "$0")/.." || exit 1
export PYTHONPATH="$PWD"
export PYTHONPYCACHEPREFIX="$PWD/build/pycache"

PY=.venv/bin/python
MAKE_CMD="${MAKE:-make}"
CHECKPOINT_DIR=models/Llama-3.2-1B-Instruct
OUT_DIR=models/cobotron
OUTPUTS=("$OUT_DIR/weights.bin" "$OUT_DIR/tokenizer.bin")
# Same list and order as tools/checkpoint.py CHECKPOINT_FILES.
CHECKPOINT_FILES=(
    config.json
    generation_config.json
    model.safetensors
    tokenizer.json
    tokenizer_config.json
    special_tokens_map.json
)

# 1. Every Checkpoint file must be present before anything is written.
missing=0
for f in "${CHECKPOINT_FILES[@]}"; do
    if [ ! -f "$CHECKPOINT_DIR/$f" ]; then
        echo "CONVERT: missing $CHECKPOINT_DIR/$f"
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    echo "CONVERT: run 'make download' first"
    exit 1
fi

# Run one step in the foreground. On failure print the step name and exit:
# with the step's own status if it was interrupted (130/143), else with 1.
run_step() {
    local name=$1 st
    shift
    "$@"
    st=$?
    if [ "$st" -ne 0 ]; then
        echo "CONVERT: step $name failed"
        case "$st" in
            130 | 143) exit "$st" ;;
            *) exit 1 ;;
        esac
    fi
}

# 2. check-config through make, so CONFIG=path behaves as in `make check-config`.
run_step check-config "$MAKE_CMD" -s --no-print-directory check-config

mkdir -p "$OUT_DIR" || { echo "CONVERT: cannot create $OUT_DIR"; exit 1; }

# 3. and 4. The converters, never in parallel.
run_step convert-weights "$PY" -m tools.convert_weights
run_step convert-tokenizer "$PY" -m tools.convert_tokenizer

# 5. One line per output: "<path> <sha256>".
for f in "${OUTPUTS[@]}"; do
    sum=$(sha256sum -- "$f") || { echo "CONVERT: sha256sum $f failed"; exit 1; }
    echo "$f ${sum%% *}"
done

echo "CONVERT: done"
