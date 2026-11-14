# Implementation Plan: M6 generation loop, sampler and CLI

## Overview

The plan follows the design bottom-up: the pure-COBOL Sampler first (it has no
dependency on the model and is the one piece with universal correctness
properties), then the additive `TK-CHAT-SYS` tokenizer entry, then the rewrite
of `cobol/cobotron.cob` into the CLI front end and the Generator loop, then the
end-to-end gate. The implementation language is GnuCOBOL free format for all
runtime and COBOL test code and Python 3.12 for the property and example test
drivers, matching the existing M1-M5 code; no C source is written (the FFI
rule), and the Sampler is pure COBOL so no FFI rules apply to it.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`", exit 0. The task is done only after the gate has been run and its
  last lines and exit code shown. A clean compile is never a gate.
- Every gate is a `make` command: a `make test-*` target, `make t T=<python
  test>` (COBOTRON_PBT defaults to fast), or a file target such as `make
  build/cobotron` chained with the test that exercises it.
- After a task, run only that task's own gate. The full M1-M5 suites
  (`make test`), the whole-model acceptance run, and the full (>=100-example)
  property profiles run only at the two checkpoint/gate tasks (2 and the final
  gate).
- Property drivers run the fast profile (~50 examples, the `make t` default)
  per task and the full profile (>=100 examples, `COBOTRON_PBT=full`) at the
  sampler checkpoint and the final gate. Each task below marks fast or full.
- COBOL is built one program at a time: no two COBOL-compiling tasks ever share
  a dependency-graph wave (two `make` builds at once corrupt each other, M3).
  Only the Python-only driver tasks 1.3-1.5 are parallelizable.
- Makefile targets carry real dependencies (the M3-M5 idiom): only the changed
  COBOL recompiles, and an unchanged input triggers no rebuild. Each COBOL task
  states the Makefile rule it adds or edits.
- A per-task test over a minute is a design problem: each gate uses the
  smallest input that proves the point (constructed logits for the Sampler, a
  single tokenizer load for the parity test, `--max-tokens 1` for the Generator
  path). Only the gate runs the model unbounded.
- Documentation is updated in the same task that changes behavior: the sampler
  and PRNG note in the sampler tasks, the CLI-flags note in the CLI task, and
  the `TK-CHAT-SYS` entry in `docs/tokenizer-format.md` in the tokenizer task.
- Any task that writes COBOL lists each non-obvious COBOL feature it uses, one
  sentence each, in its result (I do not read COBOL).

## Tasks

- [ ] 1. Implement the Sampler (`cobol/sampler.cob`, `cobol/copy/sampler.cpy`, `tests/cobol/sampler-harness.cob`)

  - [ ] 1.1 Sampler skeleton, greedy selection, degenerate refusal, test harness and Makefile wiring
    - Create `cobol/sampler.cob` (program-id `SAMPLER`, prefix `SM-`, **not** `INITIAL` so its `WORKING-STORAGE` survives between `CALL`s): an unused primary `MAIN-ENTRY` returning 0, the `SM-SAMPLE` entry (`USING SM-LOGITS SM-PARAMS SM-RESULT`), and the greedy path only. Greedy does a single argmax pass over all 128256 logits, skips a NaN logit, selects the largest logit and the smallest id on a tie (a strict `>` update), sets `SM-RESULT-ID` and `RETURN-CODE` 0; if no eligible logit exists (all NaN, or every eligible value is -inf) it leaves `SM-RESULT-ID` untouched and returns `RETURN-CODE` -1. Greedy never touches `SM-PRNG-STATE` and never calls `SM-SEED`.
    - Create `cobol/copy/sampler.cpy`: the caller-side `WORKING-STORAGE` records `SM-SEED-VALUE` (`BINARY-LONG`), `SM-PARAMS` (`SM-MODE`, `SM-TEMP COMP-2`, `SM-TOP-K`, `SM-TOP-P COMP-2`) and `SM-RESULT` (`SM-RESULT-ID`), per the design's Components section; no `CALL`s in the copybook.
    - Create `tests/cobol/sampler-harness.cob` -> `build/sampler-harness`: read one fixed-length `ORGANIZATION SEQUENTIAL` binary record (mode, temperature, top-k, top-p, seed, then 128256 `COMP-1` logits), `CALL "SM-SEED"` when mode is temperature, `CALL "SM-SAMPLE"`, write the selected id, the Result_Code, the candidate count and the candidate probability sum (the last two 0 for greedy), mirroring the M5 `forward-harness` record idiom (Python packs/unpacks with `struct "<"`).
    - Makefile: add the explicit `build/obj/sampler.o: cobol/sampler.cob cobol/copy/sampler.cpy` rule (depends on those two only, so cobotron's later link sees sampler-only recompiles) and the `build/sampler-harness` rule linking `tests/cobol/sampler-harness.cob` + `cobol/sampler.cob` (no BLAS, no platform), with the temp-name-then-rename discipline.
    - Create `docs/sampler.md` with the sampler overview and the greedy rule (largest logit, smallest-id tie-break, NaN skip, refusal on all-NaN/-inf).
    - Create `tests/python/test_sampler_greedy.py` driving `build/sampler-harness`: random 128256-logit vectors including duplicated maxima; assert the returned id equals the numpy lowest-index argmax, and that the same vector under many seeds returns one constant id (greedy is seed-independent). Tag `Feature: m6-generation-cli, Property 1` and `Property 2`. Fast profile.
    - COBOL notes to record: the non-`INITIAL` persistence trick; every `ENTRY` ends in `GOBACK` with helper paragraphs after all entries; NaN detected by self-inequality `IF x NOT = x`.
    - _Requirements: 7.1, 7.2, 7.3, 7.4, 10.1_
    - **Property 1: Greedy selects the smallest-id maximum** / **Property 2: Greedy is independent of the seed**
    - **Validates: Requirements 7.1, 7.2, 7.3**
    - Gate: `make build/sampler-harness && make t T=tests/python/test_sampler_greedy.py` -> last line `SAMPLER-GREEDY TESTS: all passed`, exit 0

  - [ ] 1.2 Temperature sampling pipeline and the seeded PRNG
    - Add to `cobol/sampler.cob` the `SM-SEED` entry (`USING SM-SEED-VALUE`) and the full temperature path of `SM-SAMPLE`: scale (`s_i = logit_i / Temperature`); one pass for the maximum **finite** scaled logit `SM-MAXS` (skip NaN and -inf; if none finite -> `RETURN-CODE` -1, R10.3); window pass keeping token i only where `s_i` is finite and `SM-MAXS - s_i <= 30.0` (the Candidate_Window as a `78` literal `SM-WINDOW`, never sorting or exponentiating the full vector); softmax `p_j = EXP(s_j - SM-MAXS)` then divide by the sum; top-k (`SM-TOP-K > 0` and count > k: order by probability descending, smaller id breaks ties, keep k, renormalize); top-p (`SM-TOP-P < 1.0`: same order, keep the shortest leading run with cumulative >= Top_P, renormalize); draw one PRNG value `u in [0,1)`, arrange the final candidates in ascending token-id order, return the first whose running cumulative probability is strictly greater than `u`.
    - Implement the PRNG as Knuth's MMIX 64-bit LCG in `SM-PRNG-STATE` (`BINARY-DOUBLE UNSIGNED`): `SM-SEED` sets the state from the seed; each draw advances the state exactly once with `A = 6364136223846793005`, `C = 1442695040888963407`, the 64x64 multiply done in two 32-bit halves (every partial product < 2^64), `mod 2^32` via `FUNCTION MOD(x, 4294967296)` and `mod 2^64` by subtracting 2^64 while >= 2^64; the uniform value is the top 53 bits scaled to `[0,1)` (`u = (S / 2048) * (1 / 9007199254740992)` in `COMP-2`).
    - Size the `SM-CAND-ID`/`SM-CAND-S`/`SM-CAND-P` arrays to the full `Vocab_Size` so the near-flat degenerate case never overflows.
    - Extend `docs/sampler.md` with the seven-step temperature pipeline and the exact LCG state update and `[0,1)` mapping.
    - Create `tests/python/test_sampler_window.py` driving `build/sampler-harness`: random logits and temperature; assert the returned id is one of the retained candidates and its scaled logit is within 30.0 of the maximum finite scaled logit (a token more than the window below the max is never returned), and that the harness's reported candidate probability sum is in `[1-1e-5, 1+1e-5]` with every probability >= 0. Tag `Property 4` and `Property 5`. Fast profile.
    - COBOL notes to record: no 128-bit type, so the multiply is split into 32-bit halves; `-inf` detected by `COMPUTE d = x - x` then `IF d NOT = d` with `x < 0`; `BINARY-DOUBLE UNSIGNED` is C `uint64_t`.
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.5, 8.6, 8.7, 9.1, 9.4, 10.3_
    - **Property 4: The selection stays inside the candidate window** / **Property 5: The candidate probabilities form a distribution**
    - **Validates: Requirements 8.1, 8.2, 8.3, 8.6**
    - Gate: `make build/sampler-harness && make t T=tests/python/test_sampler_window.py` -> last line `SAMPLER-WINDOW TESTS: all passed`, exit 0

  - [ ] 1.3 Property driver: seeded determinism and the exact PRNG sequence
    - Create `tests/python/test_sampler_determinism.py` driving `build/sampler-harness`: random logits, parameters and seeds; assert two temperature draws from the same seed, logits and parameters return the same id, and that several distinct seeds each produce their own deterministic id. Additionally pin the PRNG exactly: reimplement the MMIX LCG and the top-53-bit `[0,1)` mapping in numpy, and over a constructed candidate distribution assert the harness's selected id matches the id the reference `u` picks by ascending-id cumulative, for a sequence of draws (seed once, sample N times), confirming the Nth draw is a pure function of seed and N.
    - No COBOL change (drives the existing `build/sampler-harness`); Python-only, parallelizable with 1.4 and 1.5.
    - _Requirements: 9.1, 9.2, 9.3, 9.4_
    - **Property 3: Seeded sampling is deterministic**
    - **Validates: Requirements 9.1, 9.2, 9.3, 9.4**
    - Gate: `make build/sampler-harness && make t T=tests/python/test_sampler_determinism.py` -> last line `SAMPLER-DETERMINISM TESTS: all passed`, exit 0

  - [ ] 1.4 Property driver: degenerate top-k and top-p collapse to the argmax
    - Create `tests/python/test_sampler_topk_topp.py` driving `build/sampler-harness`: over random vectors with a single strictly largest logit and every seed tested, assert that temperature sampling with `--top-k` 1, and temperature sampling with a `--top-p` small enough to admit only the single most probable token, each return that largest logit's token id (the smallest-id argmax).
    - No COBOL change; Python-only, parallelizable with 1.3 and 1.5.
    - _Requirements: 8.4, 8.5, 8.7_
    - **Property 6: Degenerate truncation collapses to the greedy argmax**
    - **Validates: Requirements 8.4, 8.5, 8.7**
    - Gate: `make build/sampler-harness && make t T=tests/python/test_sampler_topk_topp.py` -> last line `SAMPLER-TOPKP TESTS: all passed`, exit 0

  - [ ] 1.5 Property driver: a degenerate logit vector is refused
    - Create `tests/python/test_sampler_refuse.py` driving `build/sampler-harness`: generate all-NaN, all-(-inf) and empty-window vectors (a finite max whose only other finite values sit more than 30.0 below it, leaving no in-window candidate); assert the Sampler reports no selectable token (Result_Code -1, no id) in both greedy and temperature modes.
    - No COBOL change; Python-only, parallelizable with 1.3 and 1.4.
    - _Requirements: 10.1, 10.3_
    - **Property 7: A degenerate logit vector is refused**
    - **Validates: Requirements 10.1, 10.3**
    - Gate: `make build/sampler-harness && make t T=tests/python/test_sampler_refuse.py` -> last line `SAMPLER-REFUSE TESTS: all passed`, exit 0

  - [ ] 1.6 Sampler COBOL unit test and the `test-sampler` target
    - Create `tests/cobol/test-sampler.cob` -> `build/test-sampler`, constructed logits, no model: strictly-largest logit -> that id (R13.1); shared largest logit -> smallest id (R13.2); temperature twice with the same seed and parameters -> equal ids (R13.3); `--top-k` 1 with one strict max -> that id for every seed tested (R13.4); `--top-p` admitting only the top token -> that id for every seed tested (R13.5); every element NaN/-inf -> no selectable token (R13.6); on all pass print `SAMPLER TESTS: all passed` and `MOVE 0 TO RETURN-CODE` (R13.7), on any failure name the failed assertion and exit non-zero (R13.8).
    - Makefile: add the `build/test-sampler` rule (links `tests/cobol/test-sampler.cob` + `cobol/sampler.cob`, no BLAS, no platform) and the `.PHONY` `test-sampler` target that depends on `build/test-sampler` and runs it.
    - COBOL notes to record: constructing a `COMP-1 OCCURS 128256` logit table in `WORKING-STORAGE` and passing the group by reference; forcing NaN/-inf constants for the refusal case.
    - _Requirements: 13.1, 13.2, 13.3, 13.4, 13.5, 13.6, 13.7, 13.8_
    - Gate: `make test-sampler` -> last line `SAMPLER TESTS: all passed`, exit 0

- [ ] 2. Checkpoint - Sampler complete (full property profiles)
  - Run the five sampler property drivers at the full profile and the COBOL unit test, showing each last line and exit code: `make build/sampler-harness`, then for each driver `COBOTRON_PBT=full make t T=tests/python/test_sampler_greedy.py` (and `test_sampler_window.py`, `test_sampler_determinism.py`, `test_sampler_topk_topp.py`, `test_sampler_refuse.py`), then `make test-sampler`.
  - This is the first point where the >=100-example property profile is the right proof that the whole Sampler is correct before it is wired into the Generator.
  - Final expected line: `make test-sampler` -> `SAMPLER TESTS: all passed`. Ensure all pass; ask the user if questions arise.

- [ ] 3. Additive `TK-CHAT-SYS` tokenizer entry
  - [ ] 3.1 Refactor the shared chat framing, add `TK-CHAT-SYS`, and pin parity to `TK-CHAT`
    - In `cobol/tokenizer-chat.cob` (program `TOKENIZER-CHAT`) refactor the existing `TK-CHAT` body so the assembly of BOS + the system block + the user block + the assistant opening lives in one shared paragraph `CH-ASSEMBLE`, parameterized only by the system **message text** in a shared buffer. `TK-CHAT` fills that buffer with the pinned default date block; the new `TK-CHAT-SYS` fills it with the caller's `--system` text. Everything else (the `<|begin_of_text|>` id, the `<|start_header_id|>`/role/`<|end_header_id|>` headers, the leading and trailing `"\n\n"` of the system block, the `<|eot_id|>` placement, the user block `"\n\n"` + question + `<|eot_id|>`, the assistant opening `"\n\n"`, the Context_Budget and output-capacity checks, the id copy-out) is shared verbatim. The system body text is routed through the already-tested `TK-ENCODE`, so a special-token literal in the text becomes regular ids. The host clock is still never read: the default dates stay pinned literals.
    - Add the `TK-CHAT-SYS` entry `USING TK-CHAT-Q TK-CHAT-Q-LEN TK-SYS TK-SYS-LEN TK-CHAT-IDS TK-CHAT-CAP TK-CHAT-COUNT TK-CHAT-DIAG`, reusing `TK-CHAT`'s result-code set unchanged.
    - Add to `cobol/copy/tokenizer.cpy` the two additive LINKAGE records `TK-SYS PIC X(1048576)` and `TK-SYS-LEN BINARY-LONG`, leaving every existing record byte-identical so the four M4 programs compile over the same layouts and produce byte-identical output.
    - Create `tests/cobol/test-chat-sys.cob` -> `build/test-chat-sys`: `TK-LOAD`s `models/cobotron/tokenizer.bin`, calls `TK-CHAT` and `TK-CHAT-SYS` (with the default system text) on the acceptance question, asserts the two id lists are equal id-for-id, and asserts `TK-CHAT` still yields the 42 committed acceptance ids (`cobol/copy/acceptance-ids.cpy`); on pass print `CHAT-SYS TESTS: all passed` and `MOVE 0 TO RETURN-CODE`, on failure name the mismatch and exit non-zero.
    - Makefile: add `build/test-chat-sys` (links the four tokenizer programs + `cobol/platform.cob` + the shared and generated tokenizer copybooks + the `acceptance-ids.cpy`, no BLAS) and the `.PHONY` `test-chat-sys` target; add `cobol/copy/tokenizer.cpy` edit as a prerequisite so the tokenizer binaries recompile.
    - Update `docs/tokenizer-format.md` with the additive `TK-CHAT-SYS` entry and the exact definition of the swapped system-block body (`"\n\n"` + S + `"\n\n"`), noting the M4 framing and fixtures are unchanged.
    - COBOL notes to record: an additive `ENTRY` with extra LINKAGE records laid over caller bytes (COBOL matches arguments by position, not name); the single shared paragraph reused by two entries.
    - _Requirements: 4.3, 4.4_
    - **Property 8: TK-CHAT-SYS reproduces the TK-CHAT framing**
    - **Validates: Requirements 4.3, 4.4**
    - Gate: `make test-chat-sys` -> last line `CHAT-SYS TESTS: all passed`, exit 0

- [ ] 4. CLI and Generator (rewrite `cobol/cobotron.cob`)
  - [ ] 4.1 CLI argument parsing, defaults, validation, help and version
    - Replace the M5 placeholder `cobol/cobotron.cob` (program-id `COBOTRON`, prefix `CB-`) with the CLI front end: the `CB-CONFIG` record with every flag default set before the argv scan (weights/tokenizer paths, seed 42, max-tokens 1800, context 2048, top-k 0, top-p 1.0, temperature 1.0, mode 0) and presence flags; the single argv scan via `ACCEPT CB-ARGC FROM ARGUMENT-NUMBER` then per index `DISPLAY i UPON ARGUMENT-NUMBER` + `ACCEPT CB-ARG FROM ARGUMENT-VALUE`, classifying each token as a known value flag (consume the next index), a known switch flag (consume nothing), or an error; last occurrence of a repeated flag wins; `--temperature` present sets mode 1.
    - Validation (R2) producing a usage message to stderr naming the offending flag or the missing requirement and `STOP RUN` with code 2: unknown flag; a value flag that is last or followed by a `--`-prefixed token; non-integer `--max-tokens`/`--top-k`/`--seed`/`--context`; non-decimal `--temperature`/`--top-p`; range checks (temperature <= 0, top-p <= 0 or > 1, top-k < 0, max-tokens < 1, context < 1 or > 2048, seed < 0); `--greedy` together with any of `--temperature`/`--top-k`/`--top-p`; `--top-k`/`--top-p` without `--temperature`; none of `--prompt`/`--help`/`--version` present. Use a manual digit/sign pre-scan before `FUNCTION NUMVAL`/`NUMVAL-F` to enforce the strict base-ten-integer and decimal rules.
    - Help/version (R3) short-circuit before any load: `--help` prints the program name and every flag with purpose and default to stdout and exits 0; `--version` prints one program+version line and exits 0; `--help` wins when both are present; both are exempt from the `--prompt` requirement. Validation precedes loading.
    - Makefile: the existing `build/cobotron` rule compiles the new `cobol/cobotron.cob` (the M5 operator objects, loader and wrappers linked by that rule stay; no new program is called yet by the help/version/error paths).
    - Create `docs/cli.md` listing every flag, its default and its purpose.
    - Create `tests/python/test_cli_args.py`: subprocess `build/cobotron` for `--help` and `--version` (exit 0, expected lines on stdout, no file opened), `--help --version` (help wins), and each bad-argument case of R2 (exit 2, usage on stderr naming the fault). These paths never load the model, so the test runs in well under a second.
    - COBOL notes to record: GnuCOBOL indexed argv access (`DISPLAY i UPON ARGUMENT-NUMBER` then `ACCEPT ... FROM ARGUMENT-VALUE`); `FD`/`SIZE`/`VALUE` are reserved words, hence the `CB-` prefix; diagnostics via `DISPLAY ... UPON SYSERR`; `STOP RUN` uses `RETURN-CODE` as the exit status.
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9, 1.10, 1.11, 1.12, 1.13, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 2.10, 2.11, 2.12, 2.13, 2.14, 3.1, 3.2, 3.3, 3.4_
    - Gate: `make build/cobotron && make t T=tests/python/test_cli_args.py` -> last line `CLI-ARGS TESTS: all passed`, exit 0

  - [ ] 4.2 Model load and prompt build with the load/prompt error paths
    - After a valid non-help/version parse, load in order: `TK-LOAD` the `--tokenizer` path, then `WL-LOAD` + validate the `--weights` path, then `RP-INIT` before the first forward; build the Prompt_Ids with `TK-CHAT` when `--system` is absent and `TK-CHAT-SYS` with the `--system` text when present. Error paths write a diagnostic naming the failed step to stderr and `STOP RUN` with code 1: a `TK-LOAD`/`WL-LOAD`/`RP-INIT` failure (R4.5, including the loader's failing-check name for a format failure), a chat-template failure (R4.6), and a prompt whose id count is >= the Context_Limit (R4.7, report the count and the Context_Limit, emit no token).
    - Mirror the `tokenizer.cpy` `TK-*` layouts the Generator needs into `CB-` `WORKING-STORAGE` (the split `tok-cli` uses), and `COPY "forward.cpy"` for the loader/forward argument records.
    - Makefile: edit the `build/cobotron` link to add the four tokenizer programs (`TOK_SOURCES` minus the already-linked `cobol/platform.cob`) and their copybook as prerequisites, so `cobol/cobotron.cob` can `CALL` `TK-LOAD`/`TK-CHAT`/`TK-CHAT-SYS`/`TK-DECODE`; keep `cobol/platform.cob`, `cobol/blas.cob` and `cobol/weight-loader.cob` appearing once so there is no duplicate symbol.
    - Create `tests/python/test_cli_load.py`: subprocess `build/cobotron` with a non-existent `--weights` path (exit 1, stderr names the weight-load step) and with the acceptance `--prompt` plus `--context 10` so the 42-id prompt overflows (exit 1, stderr reports the prompt count and the Context_Limit, no stdout token). These paths mmap the weight file and build the RoPE tables but never run the forward pass, so the test stays well under a minute.
    - COBOL notes to record: mirroring a callee's LINKAGE layout as caller `WORKING-STORAGE`; `SET ADDRESS OF` is not needed here because the loader hands pointers internally.
    - _Requirements: 4.1, 4.2, 4.3, 4.5, 4.6, 4.7_
    - Gate: `make build/cobotron && make t T=tests/python/test_cli_load.py` -> last line `CLI-LOAD TESTS: all passed`, exit 0

  - [ ] 4.3 Generator: prefill, decode loop, stop conditions, streaming and refusal
    - Prefill_Phase (R5): `CALL "KV-RESET"` once; for `i = 0 .. P-1` `CALL "FW-TOKEN"` with prompt id at index i and position i, no sampling; retain the final-position `CB-LOGITS` as the first current logit vector.
    - Decode_Phase (R6, R10.2, R11): per step, `CALL "SM-SAMPLE" USING CB-LOGITS SM-PARAMS SM-RESULT` (for temperature, `SM-SEED` once before the phase); `RETURN-CODE` -1 -> stderr diagnostic and `STOP RUN` code 1 (R10.2); a sampled id in the Stop_Ids `{128001, 128008, 128009}` ends generation and is not emitted (R6.2); otherwise emit (`TK-DECODE` the single id, write the decoded UTF-8 bytes to stdout, `CALL "PF-FLUSH"` so bytes appear before the next forward, R11.1/R11.2), `ADD 1 TO CB-EMITTED`, then `CALL "FW-TOKEN"` with the sampled id at position `P + CB-EMITTED - 1` to produce the next current logit vector (R6.1, R6.6, R6.7). On a normal end `MOVE 0 TO RETURN-CODE` and `STOP RUN` (R6.5). Only decoded answer bytes go to stdout; everything else goes to stderr (R11.5-R11.8); stream plain text with no terminal control sequences whether or not `--no-tui` is present (TUI deferred to M8).
    - `CB-LOGITS` is the single reused 128256-`COMP-1` buffer passed as both `FW-LOGITS` and `SM-LOGITS`, so no logit vector is copied.
    - Makefile: edit the `build/cobotron` link to add `build/obj/sampler.o` (and `cobol/copy/sampler.cpy` as a prerequisite) so `cobol/cobotron.cob` can `CALL "SM-SEED"`/`"SM-SAMPLE"`.
    - Extend `docs/cli.md` with the streaming contract (stdout is exactly the decoded answer; diagnostics/trace/timing go to stderr; plain text, no control sequences).
    - Create `tests/python/test_generate_min.py`: subprocess `build/cobotron --prompt "Hi" --max-tokens 1 --trace-ids` (greedy default); assert exit 0, exactly one traced id on stderr, and stdout equal to the tokenizer decode of that id. This does one chat-prompt prefill (~40 forward passes) plus a single decode step, the smallest input that proves the generation path; it is the same order of work as the M5 gate's prefill. If it exceeds a minute on the target host, that is the pre-M7 float-arithmetic slowness noted in the roadmap, not a logic fault; the unbounded run then belongs to the final gate.
    - COBOL notes to record: a stop-id membership test; `PF-FLUSH` USING `BY VALUE 0` because DISPLAY output is buffered on a pipe; reusing one buffer for both the forward output and the sampler input.
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 6.1, 6.2, 6.5, 6.6, 6.7, 10.2, 11.1, 11.2, 11.5, 11.6, 11.7, 11.8_
    - Gate: `make build/cobotron && make t T=tests/python/test_generate_min.py` -> last line `GENERATE-MIN TESTS: all passed`, exit 0

  - [ ] 4.4 Token budget, context limit, trace-ids, and phase timing and counts
    - Add the remaining Decode_Phase ending conditions (R6.3, R6.4): end when `CB-EMITTED` reaches Max_Tokens, and end before sampling when emitting a further id would need a position index equal to the Context_Limit. Add `--trace-ids`: write each emitted id, in order, as a base-ten line to stderr when present and nothing to stderr when absent (R11.3, R11.4). Add timing and counts (R12): `CALL "PF-CLOCK"` into `CB-T0`/`CB-T1` around the Prefill_Phase and `CB-T2`/`CB-T3` around the Decode_Phase; on finish write to stderr the prompt id count, the emitted id count, and the two durations in seconds (`CB-T1 - CB-T0`, `CB-T3 - CB-T2`).
    - Create `tests/python/test_generate_trace.py`: subprocess `build/cobotron --prompt "Hi" --temperature 0.8 --seed 42 --max-tokens 2 --trace-ids`; assert exit 0, exactly two traced ids on stderr, the two prefill/decode duration lines and the two count lines on stderr, and that stdout carries only decoded text (no id or timing bytes). Bounded to two decode steps so it stays near the minimal-run cost of 4.3.
    - COBOL notes to record: `PF-CLOCK` returns a C `double` into a `COMP-2`; an edited picture for the base-ten id line; the position guard that stops before the Context_Limit.
    - _Requirements: 6.3, 6.4, 11.3, 11.4, 12.1, 12.2, 12.3, 12.4_
    - Gate: `make build/cobotron && make t T=tests/python/test_generate_trace.py` -> last line `GENERATE-TRACE TESTS: all passed`, exit 0

- [ ] 5. End-to-end gate
  - [ ] 5.1 Write `tests/integration/m6-gate.sh` and the `test-m6` target
    - Create `tests/integration/m6-gate.sh`, run by `make test-m6`, with a fixed `OPENBLAS_NUM_THREADS`, asserting against the real `build/cobotron`: the greedy acceptance run with `--prompt "What is the capital of Poland?"`, `--trace-ids`, no `--system` traces the ids `[791, 6864, 315, 28702, 374, 73276, 13]` in order (R14.1) and streams stdout containing "The capital of Poland is Warsaw." (R14.2); two temperature runs with the same `--temperature`, `--seed`, `--prompt` and thread setting and a small `--max-tokens` produce identical stdout byte streams (R14.3); a temperature run with a small `--max-tokens N` emits exactly N ids and exits 0 (R14.4); an unknown flag, `--temperature 0`, `--top-p 2`, `--context 4096`, and a run with no `--prompt` each exit 2 (R14.5); on all pass write a success line and exit 0 (R14.6), on any failure name the failed check and exit non-zero (R14.7).
    - Makefile: add the `.PHONY` `test-m6` target that ensures `build/cobotron` is current (real dependency) then runs `tests/integration/m6-gate.sh`, printing `M6 TESTS: all passed` on success.
    - This is the only task that runs the model unbounded (the greedy acceptance decode to the stop id), so it is a checkpoint-level target, not a per-task test.
    - _Requirements: 14.1, 14.2, 14.3, 14.4, 14.5, 14.6, 14.7_
    - Gate: `make test-m6` -> last line `M6 TESTS: all passed`, exit 0

- [ ] 6. Final gate - M6 milestone
  - Run `make test-m6` and show the greedy acceptance ids `[791, 6864, 315, 28702, 374, 73276, 13]`, the streamed "The capital of Poland is Warsaw.", and the determinism/budget/bad-argument checks passing: last line `M6 TESTS: all passed`, exit 0.
  - Run the full earlier suites and full property profiles, showing last lines and exit codes: `make test` (M1-M5, includes the FFI audit that confirms no new C or stray library call and the sampler is pure COBOL), `make test-chat-sys`, and each sampler driver at `COBOTRON_PBT=full` (greedy, window, determinism, topk/topp, refuse).
  - Commit the milestone with a conventional-commit message (for example `feat(m6): generation loop, sampler and CLI`). Do not commit `models/`, `build/`, or `.venv/`.
  - Ensure all pass; ask the user if questions arise.

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional. Every leaf task's gate is a real `make` command whose
  printed line proves behavior, so no sub-task is marked optional (`*`); this
  matches the committed M1-M5 `tasks.md`.
- The Sampler is pure COBOL (the one new runtime program with universal
  correctness properties), so Properties 1-7 are validated by Hypothesis
  drivers over `build/sampler-harness` on constructed logits, and Property 8 by
  the COBOL `build/test-chat-sys`. The CLI and Generator are orchestration and
  side-effect behavior, verified by the example-based Python drivers
  (`test_cli_args`, `test_cli_load`, `test_generate_min`, `test_generate_trace`)
  and the end-to-end gate, not by universal properties.
- Fast vs full: tasks 1.1-1.5 run the fast property profile (~50 examples); the
  sampler checkpoint (task 2) and the final gate (task 6) run the full profile
  (>=100 examples). The CLI/Generator Python drivers and the two COBOL unit
  tests are example-based and run once.
- COBOL is built one program at a time. In the dependency graph only the
  Python-only driver tasks 1.3, 1.4 and 1.5 share a wave; every
  COBOL-compiling task sits alone in its wave so two `make` builds never run at
  once.
- Model-touching tests use the smallest input that proves the point:
  constructed logits for the Sampler, one tokenizer load for the parity test,
  and `--max-tokens 1`/`2` for the Generator. Only task 5.1 (and the final
  gate) runs the model unbounded; if a bounded Generator gate exceeds a minute
  it is the pre-M7 slowness, to be addressed in M7, not an M6 logic fault.
- `docs/wrappers.md` is unchanged: M6 adds no new glibc or OpenBLAS entry point
  (the Sampler is pure COBOL and the Generator reuses the M2 `PF-*` wrappers).

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["1.3", "1.4", "1.5"] },
    { "id": 3, "tasks": ["1.6"] },
    { "id": 4, "tasks": ["3.1"] },
    { "id": 5, "tasks": ["4.1"] },
    { "id": 6, "tasks": ["4.2"] },
    { "id": 7, "tasks": ["4.3"] },
    { "id": 8, "tasks": ["4.4"] },
    { "id": 9, "tasks": ["5.1"] }
  ]
}
```
