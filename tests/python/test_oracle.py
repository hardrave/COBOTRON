"""Tests for the Oracle (`tools.oracle`), the numpy float32 reference.

Run order by `main`:

- examples (task 5.1): open the committed Weight_File and run one Llama decoder
  layer on a one-token input twice, asserting bit-identical float32 output (the
  smallest input that proves the layer is deterministic).
- Property 8 (task 5.3): over random short prompt-id sequences (1-4 tokens),
  dump every Stage twice on the same weights and ids and assert the two
  Intermediate_Dump sets are byte-identical for every stage, which proves both
  bit-identical float32 stage values and byte-identical dump files.

The reference is numpy float32 with no inference library at compute time; the
Weight_File is only read.
"""

from __future__ import annotations

import tempfile
import time
from pathlib import Path

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import example, given
from hypothesis import strategies as st

from tools import constants as C
from tools.convert_weights import DEFAULT_OUT_DIR, OUT_NAME
from tools.oracle import (
    LAYER_STAGE_NAMES,
    STAGE_NAMES,
    OracleError,
    dump_stages,
    load_weights,
    run_layer,
)

WEIGHTS = DEFAULT_OUT_DIR / OUT_NAME
ONE_TOKEN = [128000]  # <|begin_of_text|>, the first acceptance-prompt id


# --- examples: one decoder layer is deterministic ---------------------------


def example_single_layer_deterministic(run: Run, weights) -> None:
    """Run layer 0 on a one-token input twice; the float32 output is bit-identical."""
    title = "example: one decoder layer on a one-token input is bit-identical across runs"
    first = run_layer(weights, ONE_TOKEN, index=0)
    second = run_layer(weights, ONE_TOKEN, index=0)

    run.check(
        first.shape == (len(ONE_TOKEN), 2048),
        f"{title}: output shape {first.shape}, expected {(len(ONE_TOKEN), 2048)}",
    )
    run.check(
        first.dtype == np.float32 and second.dtype == np.float32,
        f"{title}: output dtype {first.dtype}/{second.dtype}, expected float32",
    )
    run.check(
        np.isfinite(first).all(),
        f"{title}: output has non-finite values",
    )
    same = first.tobytes() == second.tobytes()
    if not same:
        diff = np.flatnonzero(first.ravel().view("<u4") != second.ravel().view("<u4"))
        j = int(diff[0]) if diff.size else -1
        run.check(
            False,
            f"{title}: two runs differ at {diff.size} of {first.size} values; "
            f"first at flat index {j}",
        )
    else:
        run.check(True, title)
        print(f"ok {title}", flush=True)


# --- Property 8: the Oracle is deterministic --------------------------------


# Random short prompt-id sequences (1-4 tokens). Short prompts keep each layer
# run tiny, so the random sweep stays well under the per-task minute budget.
# Ids span the full vocabulary so any embedding row can be drawn.
PROMPT_IDS = st.lists(
    st.integers(min_value=0, max_value=C.VOCAB_SIZE - 1),
    min_size=1,
    max_size=4,
)


def _stage_bytes(stages: dict[str, np.ndarray], name: str) -> bytes:
    """The float32 stage array's raw bytes, in C order, for a bit-exact compare."""
    return np.ascontiguousarray(stages[name], dtype=np.float32).tobytes()


# Property 8: The Oracle is deterministic
# **Validates: Requirements 11.1, 12.4**
def property_8_oracle_deterministic(run: Run, weights) -> None:
    """Running the Oracle twice on the same weights and ids reproduces every stage.

    The random-prompt sweep runs decoder layer 0 twice (`run_layer`), which
    emits the 18 layer-0 stages, and asserts each is bit-identical float32
    across the two runs — the determinism of the Forward_Pass math (R11.1)
    exercised over varied short prompts. A single pinned pair of full
    `dump_stages` runs then writes all 20 Stage_Names to two directories and
    asserts the Intermediate_Dump files are byte-identical, covering the
    whole-model stages (`final_norm`, `logits`) and the dump determinism
    (R12.4). The full 16-layer-plus-logits pass is the smallest-input one-token
    prompt, so no slow path runs in the per-example loop.
    """
    title = "Property 8: the Oracle is deterministic"

    @PBT
    @given(PROMPT_IDS)
    # Pin the one-token acceptance-prompt start regardless of the sampler.
    @example(ONE_TOKEN)
    def prop(prompt_ids: list[int]) -> None:
        first: dict[str, np.ndarray] = {}
        second: dict[str, np.ndarray] = {}
        run_layer(weights, prompt_ids, index=0, stages=first)
        run_layer(weights, prompt_ids, index=0, stages=second)
        where = f"ids={prompt_ids}"
        for name in LAYER_STAGE_NAMES:
            assert name in first and name in second, f"{where}: stage {name!r} not emitted"
            assert _stage_bytes(first, name) == _stage_bytes(second, name), (
                f"{where}: stage {name!r} differs between the two runs"
            )

    run.property(prop, title)

    # Byte-identical dump files, covering final_norm and logits too (R12.4). One
    # pinned one-token full Forward_Pass keeps this off the per-example loop.
    sub = "Property 8 (dump files): two full dumps on the same ids are byte-identical"
    with tempfile.TemporaryDirectory(prefix="cobotron-oracle-prop8-") as tmp:
        root = Path(tmp)
        dir_a = root / "run_a"
        dir_b = root / "run_b"
        count_a = dump_stages(weights, ONE_TOKEN, dir_a)
        count_b = dump_stages(weights, ONE_TOKEN, dir_b)
        ok = run.check(
            count_a == len(STAGE_NAMES) and count_b == len(STAGE_NAMES),
            f"{sub}: wrote {count_a} and {count_b} files, expected {len(STAGE_NAMES)} each",
        )
        for name in STAGE_NAMES:
            bytes_a = (dir_a / f"{name}.npy").read_bytes()
            bytes_b = (dir_b / f"{name}.npy").read_bytes()
            ok = (
                run.check(
                    bytes_a == bytes_b,
                    f"{sub}: stage {name!r} dump differs ({len(bytes_a)} vs {len(bytes_b)} bytes)",
                )
                and ok
            )
        if ok:
            print(f"ok {sub}", flush=True)


def main() -> None:
    run = Run()
    start = time.monotonic()
    try:
        weights = load_weights(WEIGHTS)
    except (OSError, OracleError) as exc:
        run.check(False, f"open {WEIGHTS}: {exc}")
        run.finish(driver_name(__file__))
    with weights:
        example_single_layer_deterministic(run, weights)
        property_8_oracle_deterministic(run, weights)
    print(f"runtime {time.monotonic() - start:.1f} s", flush=True)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
