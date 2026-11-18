# Implementation Plan

- [x] 1. Write bug condition exploration test (BEFORE implementing the fix)
  - **Property 1: Bug Condition** - SwiGLU aborts on a large-magnitude gate channel
  - **CRITICAL**: This test MUST FAIL on the unfixed code - the failure (a `FN-SWIGLU` process abort) confirms the bug exists. **DO NOT fix the test or the code when it fails.**
  - **NOTE**: The test encodes the expected correct behavior; it will validate the fix when it passes after implementation.
  - **GOAL**: Surface the abort cheaply, with no model run.
  - **Scoped PBT Approach**: the bug is deterministic in the gate value, so scope the property to concrete confirmed-failing cases: `gate[0] = -1e12` (reproduces the exact `fatal arithmetic error (signal SIGFPE)` / `Last statement of FFN unknown` signature) plus a few large magnitudes of both signs (e.g. `±1e12`, `±1e20`, a value near `FLT_MAX`), each with representative `up`.
  - Add `tests/python/test_ffn_exp_overflow.py`, a Hypothesis driver using the project `harness` (PBT/Run), tagged `# Feature: ffn-swiglu-exp-overflow, Property 1`. Drive `build/forward-harness` `ffn` mode (the same `run_ffn` idiom as `tests/python/test_ffn_prop.py`): fill `FN-GATE`/`FN-UP`, call `FN-SWIGLU`, and assert Result_Code 0 and output equal to the numpy `silu_mul(gate, up)` reference within `rtol=1e-3, atol=0.002048` (0 exactly on the overflow side).
  - Build the UNFIXED harness and run the test: `make build/forward-harness && make t T=tests/python/test_ffn_exp_overflow.py`
  - **EXPECTED OUTCOME**: the test FAILS - `forward-harness` aborts (exit via SIGFPE/SIGABRT) and the driver reports the failed run instead of printing `FFN-EXP-OVERFLOW TESTS: all passed`.
  - Document the counterexample found (e.g. "gate[0]=-1e12: forward-harness killed by SIGFPE, FN-SWIGLU never returned").
  - Mark complete when the test is written, run on the unfixed code, and the failure is documented.
  - _Requirements: 1.1, 1.2, 1.3_

- [x] 2. Write preservation property test (BEFORE implementing the fix)
  - **Property 2: Preservation** - safe-range SwiGLU channels are reference-correct and unchanged
  - **IMPORTANT**: Follow the observation-first methodology - observe behavior on the UNFIXED binary first, then assert it.
  - Observe: on the unfixed `build/forward-harness` `ffn` mode, safe-range gate/up (`[-80, 80]`, including exact zeros and negatives) already match the numpy `silu_mul` reference (this is what `test_ffn_prop` proves in `[-10, 10]`).
  - Add `tests/python/test_ffn_preserve.py`, a Hypothesis driver tagged `# Feature: ffn-swiglu-exp-overflow, Property 2`, that generates safe-range gate/up (`[-80, 80]` plus sprinkled exact zeros), drives `ffn` mode, and asserts each channel equals the numpy `silu_mul(gate, up)` reference within `rtol=1e-3, atol=0.002048`, and that zero-gate channels are exactly `0.0`.
  - Run on the UNFIXED code: `make build/forward-harness && make t T=tests/python/test_ffn_preserve.py`
  - **EXPECTED OUTCOME**: the test PASSES (prints `FFN-PRESERVE TESTS: all passed`, exit 0) - this establishes the baseline the fix must preserve.
  - Mark complete when the test is written, run on the unfixed code, and passing.
  - _Requirements: 3.1, 3.2, 3.3, 3.4_

- [x] 3. Fix the SwiGLU EXP-overflow abort in FN-SWIGLU

  - [x] 3.1 Implement the saturation guard in `cobol/ffn.cob`
    - Add a `78`-level constant `78  FN-EXP-MAX  VALUE 88.72284.` (`ln(FLT_MAX)`; a `78` level is a named compile-time literal, not storage).
    - Replace the per-channel loop body of `ENTRY "FN-SWIGLU"` with the three-way guard from the design: compute `FN-NEG = 0 - gate`; if `FN-NEG > FN-EXP-MAX` set `out = 0` (sigmoid saturates to 0); else if `FN-NEG < -FN-EXP-MAX` set `out = gate * up` (sigmoid saturates to 1); else run the original five `COMPUTE` statements unchanged (`EXP`, `1 + EXP`, `1/den`, `gate*sig`, `*up`). `FUNCTION EXP` is therefore only ever called with `|arg| <= FN-EXP-MAX`, the range GnuCOBOL 3.1.2 evaluates safely.
    - Keep the length check, the `-1`/`0` Result_Code contract, the entry signature, and `FORWARD`'s call site unchanged. Add no `CALL`, no library, no C source (the FFI audit still holds).
    - Update the `cobol/ffn.cob` header comment to describe the saturation guard, and add one line to `docs/testing.md` noting SwiGLU saturates at `±ln(FLT_MAX)` to match numpy's float32 `exp` saturation and to avoid GnuCOBOL's unsafe `FUNCTION EXP` on large arguments (documentation changes in the same task that changes behavior).
    - Rebuild only the changed binary (COBOL built one at a time, never two `make` runs in parallel): `make build/forward-harness`
    - _Bug_Condition: isBugCondition(gate, up) where some channel has `|-gate| > FN-EXP-MAX` (design Bug Details)_
    - _Expected_Behavior: expectedBehavior = numpy float32 `SiLU(gate)*up`, saturating to 0 / gate*up (design Correctness Properties, Property 1)_
    - _Preservation: safe-range channels computed by the identical statements (design Preservation Requirements)_
    - _Requirements: 2.1, 2.2, 2.3, 2.4, 3.1, 3.4_

  - [x] 3.2 Verify the bug condition exploration test now passes
    - **Property 1: Expected Behavior** - SwiGLU is finite and reference-correct for large gate
    - **IMPORTANT**: Re-run the SAME test from task 1 - do NOT write a new test.
    - `make t T=tests/python/test_ffn_exp_overflow.py`
    - **EXPECTED OUTCOME**: the test PASSES - prints `FFN-EXP-OVERFLOW TESTS: all passed`, exit 0 (confirms the abort is gone and the large-gate output matches the numpy reference).
    - _Requirements: 2.1, 2.2, 2.3, 2.4_

  - [x] 3.3 Verify the preservation test still passes
    - **Property 2: Preservation** - safe-range SwiGLU channels are reference-correct and unchanged
    - **IMPORTANT**: Re-run the SAME test from task 2 - do NOT write a new test.
    - `make t T=tests/python/test_ffn_preserve.py`
    - **EXPECTED OUTCOME**: the test PASSES - prints `FFN-PRESERVE TESTS: all passed`, exit 0 (confirms the safe range is unchanged, no regression).
    - _Requirements: 3.1, 3.3_

- [x] 4. Checkpoint - full-profile properties, FFN operator gate, and the M6 end-to-end gate
  - Run the two new drivers at the full profile and the existing SwiGLU gates (all model-free, each well under a minute), building COBOL one at a time:
    - `COBOTRON_PBT=full make t T=tests/python/test_ffn_exp_overflow.py` -> `FFN-EXP-OVERFLOW TESTS: all passed`
    - `COBOTRON_PBT=full make t T=tests/python/test_ffn_preserve.py` -> `FFN-PRESERVE TESTS: all passed`
    - `make test-ffn` -> `FFN TESTS: all passed` (Oracle `swiglu` row within tolerance, unchanged)
    - `COBOTRON_PBT=full make t T=tests/python/test_ffn_prop.py` -> `FFN-PROP TESTS: all passed`
  - Then run the one model gate ONCE (relinks `build/cobotron` first; ~25 min on this pre-M7 host): `make test-m6` -> `M6 TESTS: all passed`. This confirms the greedy acceptance ids `[791, 6864, 315, 28702, 374, 73276, 13]` and text are unchanged (R3.2), both seeded temperature runs now complete and are byte-identical (R2.4), `--max-tokens N` emits exactly N ids, and the bad-argument cases still exit 2.
  - Ensure all of the above pass; ask the user if any question arises (for example, if the M6 greedy ids ever differ, treat the numpy reference as authoritative and fix the COBOL, never the fixture).
