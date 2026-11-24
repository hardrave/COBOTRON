# Implementation Plan: M8 streaming output and green-screen TUI

## Overview

Convert the feature design into a series of prompts for a code-generation LLM that
will implement each step with incremental progress. Make sure that each prompt
builds on the previous prompts, and ends with wiring things together. There
should be no hanging or orphaned code that isn't integrated into a previous step.
Focus ONLY on tasks that involve writing, modifying, or testing code.

The plan builds M8 bottom-up exactly as the design lays it out, so the earliest
stage is solid before the next inherits it: first the Output_Router (the only
ESC-byte holder) with the two shared copybooks, then the Streamer (UTF-8 holdover,
then word wrap, then the mid-line over-long-word fix), then the TUI module
(banner/logo, loading/prefill/label/status), then the main-program wiring in
`cobol/cobotron.cob` (Plain_Mode and the arg surface first, then the TUI_Mode
REPL and terminal modes), then the Launcher, then the Plain_Mode checkpoint,
then task 8 (the raw-mode staircase fix and the TUI cleanup — all-green,
`USER:`/`COBOTRON:` labels, a block cursor, a compact tokens-per-second status,
`/new`, and exit-only — one program at a time, ending with the pty checkpoint),
then the `make test-m8` final gate and the milestone commit. The implementation
language is **GnuCOBOL** for every runtime module, copybook, and COBOL unit
driver; **shell** for the Launcher, the demo recorder, and the integration
scripts; **Python 3.12 + hypothesis** for the property tests only. No C is
written or added — M8 introduces **no new foreign call**; every OS and BLAS
interaction reuses an existing `PF-`/`BL-` wrapper entry, and the FFI audit
enforces this at the gate.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`, exit 0". The task is done only after the gate has run and its last
  lines and exit code are shown. A clean compile is never a gate; each gate runs
  real behaviour (a COBOL driver, a property test, or an argument/launcher
  check that exercises exit codes and messages).
- Every gate is a `make` command. Per-task property profiles are **fast**
  (~50 examples, `COBOTRON_PBT=fast`, the default through `make t`). The **full**
  property profiles and all six model/pty integration checks run only at the two
  checkpoints and the final gate, never per task (the "keeping it fast" rule).
- COBOL is built **one program at a time**: two concurrent `make` runs corrupt
  each other, so every COBOL task is its own wave in the dependency graph. Make
  targets carry real dependencies (the M3-M6 idiom): a changed `.cob` recompiles
  only its object and relinks only the binaries that include it; a changed
  copybook recompiles only its dependents.
- The three new runtime programs `cobol/output-router.cob`, `cobol/streamer.cob`,
  and `cobol/tui.cob` are compiled to object modules (`build/obj/*.o`, the
  `OBJ_COBFLAGS` no-`-x` rule the M5 operators use) and added to a new
  `M8_OBJECTS` that links into `build/cobotron`. Each test driver builds to
  `build/test-<name>` with the temp-name-then-rename discipline and prints a
  final `<NAME> TESTS: all passed` line. Copybooks live under `cobol/copy/`,
  integration scripts under `tests/integration/`, property tests under
  `tests/python/`. Documentation is updated in the same task that changes
  behaviour.
- COBOL feature notes are written for a maintainer who does not read COBOL
  (steering): the non-obvious features M8 uses are flagged inline in one line
  where they first appear (`EXTERNAL` shared storage, a two-dimensional
  `OCCURS ... OCCURS` table, `REDEFINES`, reference modification `X(1:n)`, the
  `ENTRY`/`GOBACK` + helpers-last rule, and `ACCEPT` for reading a line without
  an FFI call).

## Tasks

- [x] 1. Output_Router and the shared UI copybooks

  - [x] 1.1 Implement `cobol/output-router.cob`, the shared copybooks, and the COBOL unit driver
    - Create `cobol/copy/ui-state.cpy`: the `01 UI-STATE EXTERNAL` record
      (`UI-MODE`, `UI-COLOR-SWITCH`, `UI-THEME`, `UI-ROWS`, `UI-COLS`,
      `UI-WRAP-WIDTH`) from the Data Models section. COBOL note: `EXTERNAL` gives
      every separately compiled program in the run unit the **same single**
      storage instance (the `TK-SHARED` idiom), so the main program sets it once
      and the router/streamer/TUI read it; `EXTERNAL` forbids a `VALUE` clause,
      the runtime zero-fills it. Create `cobol/copy/ui-args.cpy`: the caller-side
      `OR-`/`ST-`/`TU-` argument mirror records the main program and drivers own
      to pass `BY REFERENCE`.
    - Create `cobol/output-router.cob` (program-id `OUTPUT-ROUTER`, prefix `OR-`):
      entries `OR-OPEN` (USING `OR-INTENSITY`), `OR-CLOSE`, `OR-WRITE` (USING
      `OR-TEXT OR-LEN OR-INTENSITY OR-NL`). The ESC byte (`OR-ESC PIC X VALUE
      X"1B"`), the `"["`/`"m"`, and the `OR-SGR` parameter table are the **only**
      copies of escape data in the whole tree. The no-colour branch lives inside
      `OR-OPEN`/`OR-CLOSE`: when `UI-COLOR-SWITCH NOT = "Y"` write nothing and
      `GOBACK`. COBOL notes: `OR-SGR` is a two-dimensional `OCCURS 3 OCCURS 3`
      table `REDEFINES`-ing a VALUE'd layout, indexed `OR-SGR(theme, intensity)`;
      every `ENTRY` ends with `GOBACK` and all helper paragraphs sit after the
      last `ENTRY` (the rule the M2 segfault taught).
    - Add to the `Makefile`: `M8_OBJECTS := build/obj/output-router.o ...`
      (streamer/tui added in their tasks), an explicit
      `build/obj/output-router.o: cobol/output-router.cob cobol/copy/ui-state.cpy
      cobol/copy/ui-args.cpy` rule compiled with `OBJ_COBFLAGS`, a
      `build/test-output-router` target (temp-name-then-rename), a
      `test-output-router` `.PHONY` with a `## ...` help line, and register the
      three new `.cob` files toward the `build/cobotron` source list.
    - Write `tests/cobol/test-output-router.cob`: with `UI-COLOR-SWITCH = "N"`
      assert the output has no `0x1B` byte and equals the input text; with
      `"Y"` assert each of the three Themes at Dim/Normal/Bright opens with the
      right `OR-SGR` payload and `OR-CLOSE` emits `ESC[0m`. Print
      `OUTPUT-ROUTER TESTS: all passed`, exit 0.
    - _Requirements: 2.1, 2.2, 2.3, 2.4, 2.5, 3.2, 3.3, 3.4, 3.5, 9.6, 9.7_
    - Gate: `make test-output-router` -> last line `OUTPUT-ROUTER TESTS: all passed`, exit 0

  - [x] 1.2 Output_Router property harness and property test (Properties 6, 7)
    - Write `tests/cobol/output-router-harness.cob`: a thin driver that reads a
      Color_Switch flag, Theme, Intensity, and text on its stdin protocol and
      writes exactly what `OR-OPEN`+text+`OR-CLOSE` (or `OR-WRITE`) produces, so
      a Python test can inspect the raw bytes. Add its `build/output-router-harness`
      Makefile rule, linking **only** `output-router.cob` plus `platform.cob`
      (for `PF-FLUSH`) — no BLAS, no model.
    - Write `tests/python/test_router_props.py` (hypothesis, fast profile):
      **Property 6** — for any text and Intensity, colour-off output has no
      `0x1B` and equals the text; **Property 7** — colour-on output frames the
      text with the active Theme/Intensity payload and ends the run with
      `ESC[0m`. Tag `Feature: m8-streaming-tui, Property 6/7`. On success print
      `ROUTER-PROPS TESTS: all passed`, exit 0.
    - _Requirements: 2.2, 2.3, 2.4, 8.1 (Properties 6, 7)_
    - Gate: `make t T=tests/python/test_router_props.py` -> last line `ROUTER-PROPS TESTS: all passed`, exit 0

- [x] 2. Streamer

  - [x] 2.1 UTF-8 holdover state machine and the COBOL unit driver
    - Create `cobol/streamer.cob` (program-id `STREAMER`, prefix `ST-`): entries
      `ST-BEGIN`, `ST-FEED` (USING `ST-IN ST-IN-LEN`), `ST-END`, `ST-ABORT`, and
      the per-byte state machine of the design (lead-byte decode sets
      `ST-CHAR-NEED` 1..4; continuations accumulate into `ST-CHAR-BYTES(1:...)`;
      a complete character is released only when `ST-CHAR-HAVE = ST-CHAR-NEED`;
      the incomplete tail stays as holdover **across** `ST-FEED` calls; a stray
      continuation byte passes through defensively). In **Plain_Mode** write each
      complete character straight out with no wrap and no escape, then `PF-FLUSH`;
      `ST-BEGIN`/`ST-END` call no router entry in Plain_Mode. COBOL note:
      reference modification `ST-CHAR-BYTES(1:ST-CHAR-HAVE)` is the holdover
      slice; answer bytes are written with `DISPLAY ... WITH NO ADVANCING`
      (never an escape), so the router invariant holds.
    - Add the `Makefile` `build/obj/streamer.o` explicit rule (deps
      `cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy`), add `streamer.o` to
      `M8_OBJECTS`, add the `build/test-streamer` target and `test-streamer`
      `.PHONY` with a help line.
    - Write `tests/cobol/test-streamer.cob` holdover cases: a two-byte and a
      four-byte character split across two `ST-FEED` calls emerge whole and only
      after the completing byte (R5.5); pure ASCII passes through; nothing
      partial is ever released (R5.2); each write is flushed (R5.3); Plain_Mode
      output equals the concatenated input bytes (R7.1, R7.2). Print
      `STREAMER TESTS: all passed`, exit 0.
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 7.1, 7.2_
    - Gate: `make test-streamer` -> last line `STREAMER TESTS: all passed`, exit 0

  - [x] 2.2 Word wrap at a space boundary and the break-replaces-a-space rule
    - Extend `cobol/streamer.cob` with the classify step and `COMMIT-WORD`: a
      word character appends to `ST-WORD`; a U+0020 space commits the pending
      word and sets a single pending separator `ST-SEP`; `COMMIT-WORD` writes the
      word honouring `ST-SEP`, and when `ST-COL + 1 + ST-WORD-COLS > Wrap_Width`
      it emits a **Streamer-inserted word-boundary break** (a newline) **in place
      of** the one inter-word space and resets `ST-COL` (R6.1, R6.3, R6.4, R7.3).
      A word that fits is never split (R6.2). Count one display column per
      Unicode character (a multi-byte glyph is one column, never split mid-byte).
    - Extend `tests/cobol/test-streamer.cob`: at a narrow Wrap_Width, a word that
      would overflow moves whole to the next line, the break replaces exactly one
      space (no extra and no kept space), and no rendered line exceeds
      Wrap_Width. Keep the final line `STREAMER TESTS: all passed`, exit 0.
    - _Requirements: 6.1, 6.2, 6.3, 6.4, 7.3_
    - Gate: `make test-streamer` -> last line `STREAMER TESTS: all passed`, exit 0

  - [x] 2.3 Mid-line over-long word fix and model-newline-as-content
    - Extend `cobol/streamer.cob`: a word longer than Wrap_Width **always starts
      on a fresh line first** (if `ST-COL > 0`, emit a word-boundary break
      consuming the pending separator), then is written in Wrap_Width-column
      chunks, each chunk followed by a **Streamer-inserted mid-word break** that
      reconstruction deletes with no space, until the remainder fits — so no
      rendered line exceeds Wrap_Width even for an over-long word that began
      mid-line (R6.5, the FIX-1 rule). A model-produced U+000A is committed as
      **answer content**, resets `ST-COL`, and is flagged distinct from a wrap
      break so reconstruction leaves it alone (R7.5). `ST-END` commits the
      pending word and any trailing complete characters and flushes (R5.4); the
      three break dispositions make the R7.4 reconstruction well defined.
    - Extend `tests/cobol/test-streamer.cob`: an over-long word beginning at a
      non-zero column lands on a fresh line and is chunked at Wrap_Width; a model
      `0x0A` is written and is not treated as a wrap break; `ST-END` flushes the
      last held characters. Keep `STREAMER TESTS: all passed`, exit 0.
    - _Requirements: 6.5, 7.4, 7.5, 5.4_
    - Gate: `make test-streamer` -> last line `STREAMER TESTS: all passed`, exit 0

  - [x] 2.4 Streamer property harness and property test (Properties 1-5)
    - Write `tests/cobol/streamer-harness.cob`: a driver that reads a mode
      (Plain/TUI), a Wrap_Width, and a sequence of byte-slices (the token
      splitting), feeds them through `ST-BEGIN`/`ST-FEED`/`ST-END`, and emits the
      exact output bytes. Add the `build/streamer-harness` Makefile rule linking
      `streamer.cob` + `output-router.cob` + `platform.cob` only (no BLAS, no
      model).
    - Write `tests/python/test_streamer_props.py` (hypothesis, fast profile):
      **Property 1** holdover never splits a character and released bytes
      concatenate to the input for any token splitting of valid UTF-8;
      **Property 2** Plain_Mode output equals the concatenated input bytes with
      nothing added/dropped and no `0x1B` (the harness-level byte conservation;
      the tokenizer-backed R17.2 check at the Plain_Mode checkpoint is the
      authoritative guard); **Property 3** TUI reconstruction round-trip (strip
      escapes, word-boundary break -> one space, delete mid-word break, keep
      model newlines) equals the input — generator MUST include multiple
      consecutive spaces, a leading space, a trailing space, and a model `0x0A`;
      **Property 4** no rendered line exceeds Wrap_Width — generator MUST include
      words longer than Wrap_Width that start at a non-zero column and assert the
      bound holds; **Property 5** a word ≤ Wrap_Width is unbroken and a longer
      word breaks only at Wrap_Width. Tag each `Property N`. Print
      `STREAMER-PROPS TESTS: all passed`, exit 0.
    - _Requirements: 5.2, 5.5, 6.1, 6.2, 6.3, 6.4, 6.5, 7.1, 7.2, 7.3, 7.4, 7.5, 4.4 (Properties 1, 2, 3, 4, 5)_
    - Gate: `make t T=tests/python/test_streamer_props.py` -> last line `STREAMER-PROPS TESTS: all passed`, exit 0

- [x] 3. TUI module

  - [x] 3.1 Banner, logo, and the TUI render entries
    - Create `cobol/copy/banner.cpy`: the static ASCII-art `BN-LOGO` (one
      `FILLER` per row, `REDEFINES` as `BN-LOGO-ROWS ... OCCURS`), `BN-TITLE`,
      `BN-MODEL`, `BN-RULE` — pure VALUE data, no runtime art generator. Create
      `cobol/tui.cob` (program-id `TUI`, prefix `TU-`) with `TU-BANNER`: the
      Title_Bar between two Dim double-rule lines carrying `COBOTRON`, `COBOL
      inference core`, `Llama 3.2 1B Instruct` at Bright; the Logo at Bright; the
      Facts_Line `16 layers · 32 heads · context 2048 · N BLAS threads` reading
      the count from `BL-THREAD-COUNT`; the Ready_Line. Add `TU-RULE` (Dim) and
      `TU-QUERY-PROMPT` / `TU-ANSWER-LABEL` (Bright). Every write goes through
      `OR-WRITE` — the module holds no escape byte.
    - Add the `Makefile` `build/obj/tui.o` explicit rule (deps
      `cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/copy/banner.cpy`),
      add `tui.o` to `M8_OBJECTS`, add `build/test-tui` + `test-tui` `.PHONY`
      with a help line. Write `tests/cobol/test-tui.cob` driving `TU-BANNER`/
      `TU-RULE`/`TU-QUERY-PROMPT`/`TU-ANSWER-LABEL` with `UI-COLOR-SWITCH = "N"`
      and asserting the rendered text contains the fixed strings
      (`COBOTRON`, `COBOL inference core`, `Llama 3.2 1B Instruct`) and a
      `16`/`32`/`2048` Facts_Line with the live thread count, and no `0x1B`.
      Print `TUI TESTS: all passed`, exit 0.
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0

  - [x] 3.2 Loading indicator, prefill indicator, and the status line
    - Extend `cobol/tui.cob` with `TU-LOADING-STEP` (USING `TU-STEP-NAME
      TU-SECONDS`: name each step and report its elapsed seconds as it finishes,
      a per-step figure not a live counter), `TU-PREFILL` (USING
      `TU-PROMPT-COUNT`: report the prompt token count), and `TU-STATUS` (USING
      the five counter/duration items): render the prefill duration and
      Prefill_Throughput, the generation duration and Generation_Throughput, and
      Context_Used against 2048, computing throughput from the existing M6
      counters with the **zero-duration guard** (`duration > 0` before dividing,
      else render the guard value) — no new timing code. Extend
      `tests/cobol/test-tui.cob` to drive `TU-STATUS` on constructed counters
      including a zero prefill duration and a zero decode duration, asserting the
      guard value is rendered and a positive-duration case renders
      count/duration. Create `docs/tui.md` describing the Output_Router, the
      Streamer, and the TUI, and the no-new-foreign-call constraint. Keep
      `TUI TESTS: all passed`, exit 0.
    - _Requirements: 10.1, 10.2, 10.3, 12.1, 12.2, 12.3, 13.1, 13.2, 13.3, 13.4, 13.5, 8.1, 16.4_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0

  - [x] 3.3 Throughput property harness and property test (Property 8)
    - Write `tests/cobol/tui-harness.cob` exposing the `TU-STATUS` throughput
      computation on its input protocol (counts and durations in, the computed
      finite throughput values out). Add the `build/tui-harness` Makefile rule
      linking `tui.cob` + `output-router.cob` + `platform.cob` (no BLAS, no
      model — `TU-STATUS` touches no library). Write
      `tests/python/test_status_props.py` (hypothesis, fast profile):
      **Property 8** — for any non-negative counts and any non-negative
      prefill/decode durations including zero, the throughput is finite, equals
      count ÷ duration when the duration is positive, and the guard value when
      zero. Tag `Property 8`. Print `STATUS-PROPS TESTS: all passed`, exit 0.
      (Design note: Property 8 is a `TU-STATUS` concern, so it is driven by a
      harness that links `tui.o`, consistent with the design's harness-isolation
      rule; the router harness of 1.2 drives only the router Properties 6 and 7.)
    - _Requirements: 13.3, 13.4, 13.5 (Property 8)_
    - Gate: `make t T=tests/python/test_status_props.py` -> last line `STATUS-PROPS TESTS: all passed`, exit 0

- [x] 4. Main program: argument surface, mode selection, and the Plain_Mode path

  - [x] 4.1 Parse and validate `--theme` and `--no-color`; add the fast arg gate
    - Extend `SCAN-ARGS` and the `CB-CONFIG` record in `cobol/cobotron.cob`:
      `--theme green|amber|white` as a value flag (the existing `GET-VALUE` path)
      into `CB-THEME`/`CB-HAS-THEME`, validated with an `EVALUATE`; any other
      value takes the existing `FAIL-WITH-MSG` path (a usage message naming
      `--theme`, exit code 2). `--no-color` sets `CB-HAS-NO-COLOR`; absent
      `--theme` defaults to Green. Update `docs/cli.md` with `--theme` and
      `--no-color`. Create `tests/integration/m8-args.sh` + a `test-m8-args`
      `.PHONY` (fast, **no model load**): assert `--theme bogus` exits 2 with a
      message naming `--theme`; `--theme green --no-color` is accepted at the arg
      layer; an unknown flag still exits 2. Print `M8-ARGS TESTS: all passed`.
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 16.4_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0

  - [x] 4.2 Output-mode selection, Color_Switch, terminal size, and UI-STATE
    - In `cobol/cobotron.cob` add `SELECT-OUTPUT-MODE` (via `PF-IS-TTY`): TUI_Mode
      when stdout is a tty and neither `--no-tui` nor forced Plain; else
      Plain_Mode. Set Color_Switch off for Plain_Mode, for `--no-color`, and when
      stdout is not a tty. Add `GET-TERM-SIZE` (via `PF-TERM-SIZE`, Fallback_Size
      80×24 on failure, `Wrap_Width = cols - 1`) and re-read before each answer.
      Populate the `UI-STATE EXTERNAL` record (mode, colour, theme, rows, cols,
      wrap width) once after mode selection. Extend `tests/integration/m8-args.sh`
      to assert that with stdout piped (not a tty) and no `--prompt`, Plain_Mode
      requires a prompt and exits 2 before any model load. Keep
      `M8-ARGS TESTS: all passed`.
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 4.1, 4.2, 4.3, 4.4_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0

  - [x] 4.3 Compose the Streamer into the Plain_Mode one-shot path; link M8_OBJECTS
    - In `cobol/cobotron.cob` route `EMIT-TOKEN` through the Streamer
      (`ST-BEGIN` before the decode loop, `ST-FEED` per emitted token, `ST-END`
      when the answer ends), keeping the M6 one-shot `--prompt` contract so
      Plain_Mode stdout is exactly the decoded answer bytes through the Streamer's
      plain configuration (no break, no escape). Call `OR-CLOSE`/reset and
      `PF-FLUSH` at the normal exit, and `ST-ABORT` on every error-exit path so an
      in-progress styled run is reset and flushed. Add `M8_OBJECTS` to the
      `build/cobotron` link line (the three objects linked once each; no duplicate
      symbol with the existing `WL_SOURCES`/`COBOTRON_TOK`). The per-task gate
      stays the fast arg surface (`make test-m8-args`); the Plain_Mode streaming,
      byte-parity, and no-colour behaviour is proven at the task 5 checkpoint.
    - _Requirements: 2.5, 5.1, 5.2, 5.3, 5.4, 7.1, 7.2, 8.1, 8.2, 12.3_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0

- [x] 5. Checkpoint - Plain_Mode integration checks (model run)
  - Write `tests/integration/m8-stream.sh` (R17.1: run `build/cobotron --no-tui
    --prompt "<acceptance>"` reading stdout incrementally; assert the answer
    arrives in more than one separately flushed chunk), `tests/integration/m8-byte-parity.sh`
    (R17.2: capture Plain_Mode stdout and the emitted ids, decode the full id
    list all at once via `build/tok-cli`; assert byte-for-byte equality — the
    authoritative guard against the "sawit"-for-"saw it" defect, R7.6), and
    `tests/integration/m8-no-color.sh` (R17.3: `--no-color` stdout contains no
    `0x1B`). Each script prints its own pass line. Add `test-m8-stream`,
    `test-m8-byte-parity`, `test-m8-no-color` targets and an aggregate
    `test-m8-plain` that runs all three and prints `M8-PLAIN TESTS: all passed`.
    These run the model (one short bounded acceptance decode), so they are a
    checkpoint cost, not a per-task gate. Ensure all tests pass, ask the user if
    questions arise.
  - _Requirements: 17.1, 17.2, 17.3, 7.6_
  - Gate: `make test-m8-plain` -> last line `M8-PLAIN TESTS: all passed`, exit 0

- [x] 6. Launcher and demo recorder

  - [x] 6.1 Launcher script and its fast environment-check gate
    - Write `scripts/cobotron-tui.sh`: install `trap 'stty sane' EXIT INT TERM
      HUP` **before** starting the binary (R15.1, the restoration backstop the
      signal spike showed the binary cannot provide); check `build/cobotron` is
      executable (R15.2), the weight and tokenizer files exist (R15.3), and
      stdout is a terminal (R15.4), each failing with a stderr diagnostic and a
      non-zero exit **without** starting the binary; export
      `OPENBLAS_NUM_THREADS="$(nproc)"` (R15.5); `exec` the binary forwarding all
      arguments (R15.6). Write `tests/integration/m8-launch-checks.sh` + a
      `test-m8-launch-checks` `.PHONY` (fast, **no model**): piped stdout (not a
      tty) exits non-zero with a diagnostic; a bogus binary path exits non-zero;
      a missing model file exits non-zero; `bash -n` passes on the launcher.
      Print `M8-LAUNCH-CHECKS TESTS: all passed`.
    - _Requirements: 15.1, 15.2, 15.3, 15.4, 15.5, 15.6_
    - Gate: `make test-m8-launch-checks` -> last line `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0

  - [x] 6.2 Demo recorder (dev-only) and the TUI usage documentation
    - Write `scripts/record-demo.sh`: record one interactive session **through
      the Launcher** with `vhs` (or `asciinema` + `agg`) into an animated GIF for
      the README, using the recording tool as a development-only dependency —
      never invoked by the runtime, never a runtime dependency, no C source; a
      tool-detection preflight prints a clear line and exits cleanly when the
      tool is absent. It is **not** part of `make test-m8`. Extend `docs/tui.md`:
      running the TUI without the Launcher is unsupported (terminal restoration
      depends on the Launcher), and the supported stop methods are an
      Exit_Command between answers or killing the process through the Launcher —
      there is no mid-answer keyboard interrupt because raw mode clears ISIG.
      Extend `tests/integration/m8-launch-checks.sh` to `bash -n
      scripts/record-demo.sh`. Keep `M8-LAUNCH-CHECKS TESTS: all passed`.
    - _Requirements: 16.1, 16.2, 16.3, 16.4_
    - Gate: `make test-m8-launch-checks` -> last line `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0

- [x] 7. Main program: TUI_Mode REPL and terminal-mode management

  - [x] 7.1 TUI startup: banner and the per-step loading indicator
    - In `cobol/cobotron.cob` (TUI_Mode path) call `TU-BANNER` before the first
      query, and bracket each load step (`TK-LOAD`, `WL-LOAD`, `RP-INIT`) with
      `PF-CLOCK` reads and `TU-LOADING-STEP` so each step is named and reports its
      elapsed seconds as it finishes and the startup never looks hung. The
      per-task gate stays the fast arg surface; the rendered banner and loading
      output are proven under a pty at the task 8 checkpoint (`m8-tui.sh`).
    - _Requirements: 9.1, 10.1, 10.2, 10.3_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0

  - [x] 7.2 Interactive read-eval loop
    - In `cobol/cobotron.cob` add the REPL: render `TU-QUERY-PROMPT` at Bright and
      read one line with COBOL `ACCEPT` (COBOL note: `ACCEPT` reads a console line
      with no FFI, so no wrapper is needed); treat the word `exit`, the word
      `quit`, or an empty line as the Exit_Command that ends the loop and exits 0;
      otherwise treat the line as one query, resetting the key/value cache before
      its prefill so each query is independent; between answers render a Dim rule
      and a fresh prompt. A `--prompt` given on the command line is used as the
      first query, then the loop reads from stdin. The per-task gate stays the
      fast arg surface; the loop and Exit_Command are proven under a pty at the
      task 8 checkpoint.
    - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5, 12.1, 12.2_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0

  - [x] 7.3 Terminal-mode sequencing, prefill/answer/status wiring
    - In `cobol/cobotron.cob` wire the terminal modes and the per-answer TUI
      output: `PF-COOKED-MODE` before reading a query (so the user sees and edits
      the line); `PF-RAW-MODE` (no-echo) during generation (keystrokes stay out of
      the answer) **without** re-enabling ISIG (no mid-answer interrupt in M8);
      `TU-PREFILL` during the prefill phase; `TU-ANSWER-LABEL` before the first
      answer character; stream the answer at Normal Intensity via the Streamer
      (`ST-FEED`/`ST-END`); `TU-STATUS` after the answer; `PF-DISCARD-INPUT` then
      `PF-COOKED-MODE` before the next prompt; at loop end restore cooked mode,
      `OR-CLOSE`/reset, and `PF-FLUSH` before terminating. Treat a `PF-RAW-MODE`
      failure as non-fatal and always attempt `PF-COOKED-MODE` before exit. The
      per-task gate stays the fast arg surface; terminal-mode behaviour is proven
      under a pty at the task 8 checkpoint (`m8-wrap.sh`, `m8-tui.sh`,
      `m8-launch-kill.sh`).
    - _Requirements: 14.1, 14.2, 14.3, 14.4, 14.5, 12.3, 13.1, 8.1, 8.2_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0

- [x] 8. Staircase fix and TUI cleanup (one program at a time, then the pty checkpoint)

  This task fixes the raw-mode staircase and the TUI look. It changes one program
  per sub-task — `platform.cob`, then `output-router.cob`, then `tui.cob`, then
  `cobotron.cob`, then `cobotron-tui.sh` — each with its own gate and its own
  commit, and ends with the pty checkpoint (`test-m8-tui-checks`) and the task-8
  commit. It adds no new foreign call (the only OS change is two extra tokens on
  the `stty` string the Platform_Wrapper already runs through `SYSTEM`, and every
  new escape byte stays inside the Output_Router). The pinned logo is out of this
  pass: startup and `/new` clear the screen and reprint the logo.

  - [x] 8.1 Fix the raw-mode staircase in the Platform_Wrapper
    - In `cobol/platform.cob` change `PF-RAW-MODE`'s command from
      `CALL "SYSTEM" USING "stty raw -echo"` to
      `CALL "SYSTEM" USING "stty raw -echo opost onlcr"`. COBOL/terminal note:
      `stty raw` turns off OPOST (output post-processing), so a bare `\n` the
      Streamer writes does not return the cursor to column 0 and each answer line
      steps one column right (the staircase); `opost onlcr` turns output
      post-processing back on and maps each `\n` to carriage-return-plus-`\n`.
      The two extra tokens change only output flags: the input flags `raw` set are
      untouched (so the query `ACCEPT` still reads a line) and ISIG stays off (so
      there is still no mid-answer interrupt, R14.5/R14.6). Update the
      `PF-RAW-MODE` line in `docs/wrappers.md` to the new command and note the
      `opost onlcr` reason.
    - Gate: `make test-platform` -> last line `PLATFORM TESTS: all passed`, exit 0
      (rebuilds `platform.o` and reruns the platform driver — real behaviour, not a
      bare compile; the staircase itself needs the model under a pty and is proven
      at 8.6).
    - _Requirements: 14.1, 14.6_
    - Commit: `fix(m8): keep output post-processing on in raw mode (staircase fix)`

  - [x] 8.2 Output_Router: block-cursor, default-cursor, and screen-clear escapes
    - In `cobol/output-router.cob` add `OR-CURSOR` (USING `OR-CURSOR-SHAPE`:
      shape 1 writes `ESC[2 q` the steady Block_Cursor, shape 0 writes `ESC[0 q`
      the Default_Cursor — note the literal space before `q` in the DECSCUSR
      sequence) and `OR-CLEAR` (writes `ESC[2J` then `ESC[H` to erase the screen
      and home the cursor). Both are gated by the same `UI-COLOR-SWITCH = "Y"`
      branch the SGR entries use, so Plain_Mode, `--no-color`, and a non-tty write
      no escape (R2.7). Add `OR-CURSOR-SHAPE BINARY-LONG` to `cobol/copy/ui-args.cpy`.
      The new escape bytes live only in `output-router.cob` (the router invariant).
    - Extend `tests/cobol/test-output-router.cob`: with colour off, `OR-CURSOR` and
      `OR-CLEAR` write no `0x1B`; with colour on, `OR-CURSOR` shape 1 is `ESC[2 q`,
      shape 0 is `ESC[0 q`, and `OR-CLEAR` is `ESC[2J`+`ESC[H`. Keep the final line
      `OUTPUT-ROUTER TESTS: all passed`, exit 0.
    - _Requirements: 2.6, 2.7, 2.8, 8.3_
    - Gate: `make test-output-router` -> last line `OUTPUT-ROUTER TESTS: all passed`, exit 0
    - Commit: `feat(m8): add cursor-shape and screen-clear escapes to the router`

  - [x] 8.3 TUI: USER:/COBOTRON: labels, block cursor, compact tok/s status, ready line
    - In `cobol/tui.cob`: `TU-QUERY-PROMPT` renders the label `USER: ` by opening a
      Bright run (`OR-OPEN`), writing the label text inside the open run, and
      selecting the Block_Cursor (`OR-CURSOR` shape 1), **leaving the run open** so
      the caller's `OR-CLOSE` after the read lets the echoed input stay in the
      Theme colour (the same open-run-closed-by-caller shape the answer uses, so no
      escape byte leaves the router). `TU-ANSWER-LABEL` renders `COBOTRON:` at
      Bright at column 0 with a trailing newline, so it starts at the same column
      as `USER:` and the answer streams under it. `TU-STATUS` is reduced to one
      compact Theme-colour line reporting only the Generation_Throughput in
      `tok/s` (keep the zero-duration guard); drop the prefill-throughput and
      context lines. The Ready_Line text drops "blank line to leave" and mentions
      `/new` and `exit`/`/exit`.
    - Extend `tests/cobol/test-tui.cob`: assert the rendered text contains `USER:`
      and `COBOTRON:`; `TU-STATUS` output contains `tok/s` and none of `prompt
      ids`, `context`, or `cobotron:`; the Ready_Line contains no `blank`; and with
      colour off nothing contains `0x1B`. Keep `TUI TESTS: all passed`, exit 0.
    - _Requirements: 9.5, 11.1, 12.2, 13.1, 13.3, 13.4, 19.1, 19.2_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0
    - Commit: `feat(m8): USER/COBOTRON labels, block cursor, compact tok/s status`

  - [x] 8.4 Main program: logo-at-top, exit//new/blank REPL, green echo, cursor reset
    - In `cobol/cobotron.cob`: in TUI_Mode render `OR-CLEAR` + `TU-BANNER` **before**
      the load steps so the logo is at the top and the "loaded …" lines appear under
      it (R9.1). In `READ-QUERY` classify the trimmed line three ways: `exit` or
      `/exit` ends the loop (R11.3; the word `quit` and the empty line are **no
      longer** Exit_Commands); a blank line is ignored (set a skip flag, loop back,
      show the prompt again, R11.4); `/new` performs `RESET-CONVERSATION` (reset to
      the system prompt), `OR-CLEAR` + `TU-BANNER`, and skips the turn without
      answering (R11.6). `RUN-REPL` skips a turn on the skip flag. Make the echo
      green: the prompt leaves the Bright run open, the REPL `OR-CLOSE`s after
      `ACCEPT` (R19.3). `FINISH-OUTPUT` restores the Default_Cursor (`OR-CURSOR`
      shape 0) before `OR-CLOSE`/`PF-FLUSH` (R8.3); abort paths leave the cursor to
      the Launcher trap. Keep `REPORT-STATS` writing the Diagnostic_Stats to stderr
      and `TU-STATUS` (now compact) to stdout (R13.5, R19.4).
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (the fast arg surface rebuilds and relinks the binary with no model load; the
      REPL/exit//new/echo/cursor behaviour is interactive and is proven under a pty
      at 8.6, the same deferral the 7.x wiring tasks use).
    - _Requirements: 8.3, 9.1, 11.2, 11.3, 11.4, 11.5, 11.6, 11.7, 12.3, 13.5, 19.3, 19.4_
    - Commit: `feat(m8): logo-at-top, /new and exit-only REPL, green echo, cursor reset`

  - [x] 8.5 Launcher: restore the cursor, run as a child, keep stats off the screen
    - In `scripts/cobotron-tui.sh`: change the trap to
      `trap 'stty sane; printf "\033[0 q"' EXIT INT TERM HUP` so an abnormal exit
      restores the terminal mode **and** the Default_Cursor (R8.4, R15.1). Run the
      binary as a waited-on child (drop `exec`) and exit with its status, so the
      trap still fires when the binary is killed (R15.7; `exec` would discard the
      trap and libcob does not restore termios, per `spikes/NOTES.md`). Direct the
      binary's standard error to `${COBOTRON_LOG:-/dev/null}` so the Diagnostic_Stats
      stay off the green screen while a `COBOTRON_LOG` run still captures them
      (R15.8). Update `docs/cli.md` and `docs/tui.md` (the `COBOTRON_LOG` variable,
      the supported stop methods, and that there is no mid-answer interrupt because
      raw mode clears ISIG). Extend `tests/integration/m8-launch-checks.sh` to
      assert the trap includes the cursor reset, the launcher no longer `exec`s the
      binary, and `bash -n` passes.
    - _Requirements: 8.4, 15.1, 15.7, 15.8_
    - Gate: `make test-m8-launch-checks` -> last line `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0
    - Commit: `feat(m8): launcher restores cursor, runs binary as a child, hides stats`

  - [x] 8.6 Pty checkpoint (`test-m8-tui-checks`) and the task-8 commit
    - Write `tests/integration/m8-wrap.sh` (R17.4: run `build/cobotron` under a pty
      forced to 40×24 via `TIOCSWINSZ`, feed the prompt then `exit`; after stripping
      escapes assert no answer line exceeds 39 columns and no word is split except
      one longer than 39 — a venv python pty helper from the shell wrapper),
      `tests/integration/m8-tui.sh` (a venv python pty helper that runs the binary
      under a pty **with the binary's stderr captured to a separate file**, feeding
      the acceptance prompt, then a blank line, then `/new`, then `exit`; assert the
      pty capture has the Banner, `Warsaw`, and the Status_Line and ends with an SGR
      reset (R18.1); every `\n` is preceded by `\r` — no staircase (R18.6); `USER:`
      and `COBOTRON:` start at the same column (R18.7); the Status_Line shows
      `tok/s` and no id count / no `cobotron:` text while the stderr file holds the
      Diagnostic_Stats (R18.8); the blank line did not exit and `exit` did with code
      0 (R18.9); `/new` emitted a screen-clear and reprinted the Logo with no answer
      for that line (R18.10); the Default_Cursor reset `ESC[0 q` appears before exit
      (R18.11)), and `tests/integration/m8-launch-kill.sh` (R18.2: start
      `scripts/cobotron-tui.sh` under a pty, let generation begin, kill the launched
      process; assert the pty is left cooked with ECHO and ICANON on — the
      `spikes/tty-signal-probe.py` approach). Add `test-m8-wrap`, `test-m8-tui`,
      `test-m8-launch-kill` targets and an aggregate `test-m8-tui-checks` that runs
      all three and prints `M8-TUI-CHECKS TESTS: all passed` (R18.12). First show
      each new assertion catches the defect (run it against a build with the one
      relevant fix reverted, or a captured pre-fix transcript) so the checks are
      demonstrably real, then show them passing on the fixed build. These need the
      model and a pty, so they are a checkpoint cost. Ensure all tests pass; ask the
      user if questions arise.
    - _Requirements: 17.4, 18.1, 18.2, 18.6, 18.7, 18.8, 18.9, 18.10, 18.11, 18.12, 14.1, 14.2, 14.3, 14.4, 15.1_
    - Gate: `make test-m8-tui-checks` -> last line `M8-TUI-CHECKS TESTS: all passed`, exit 0
    - Commit: `feat(m8): fix raw-mode staircase and clean up the TUI`

- [x] 9. Final gate - M8 milestone (`make test-m8`, full profiles, and the commit)
  - Add the `test-m8` `.PHONY` gate target: build `build/cobotron` and the M8
    drivers/harnesses (each `build/test-<name>` via temp-name-then-rename, R18.5),
    run `test-output-router`, `test-streamer`, and `test-tui`; run the four
    property tests at `COBOTRON_PBT=full` (the **full** profile at the gate);
    run the FFI audit (`tests/python/test_ffi_audit.py`) to prove M8 added no new
    foreign call; run all six integration checks via `test-m8-plain` and
    `test-m8-tui-checks` (the latter now covering the task-8 staircase fix and the
    TUI cleanup); fail if any one fails (R18.4); on success print
    `M8 TESTS: all passed`. Run `make test-m8` and show the last lines and exit
    code. Because `cobol/cobotron.cob` (an M6 runtime file) and `cobol/platform.cob`
    (an M2 wrapper) changed, also run `make test-m6` and `make test-platform` to
    confirm M6 and the platform wrapper are intact; the M1, M3-M5 suites touched no
    files M8 changed, so `make test` is optional here.
  - Commit the milestone with a conventional-commit message (for example
    `feat(m8): streaming output, green-screen TUI, and launcher`). Commit the new
    `cobol/*.cob`, `cobol/copy/*.cpy`, `tests/cobol/*`, `tests/python/*`,
    `tests/integration/*`, `scripts/*`, `docs/cli.md`, `docs/tui.md`, the
    `Makefile` edits, and the spec documents. Do **not** commit `models/`,
    `build/`, or `.venv/`.
  - Ensure the gate passes; ask the user if questions arise.
  - _Requirements: 18.3, 18.4, 18.5 (and verification of all earlier M8 requirements end to end)_
  - Gate: `make test-m8` -> last line `M8 TESTS: all passed`, exit 0

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional, so no sub-task is marked optional (`*`) — this matches the
  committed M1-M7 `tasks.md`. Every leaf task's gate is a real `make` command
  whose printed line proves behaviour, never a clean compile.
- Fast per task, slow at the checkpoints and gate. The hard pure logic (the
  Output_Router, the Streamer's holdover and wrap, the `TU-STATUS` throughput) is
  gated per task by sub-second COBOL drivers and fast-profile property tests
  (`COBOTRON_PBT=fast`, ~50 examples). The six model/pty integration checks run
  only at the two checkpoints (tasks 5 and 8) and the final gate (task 9), where
  the property tests also run at the **full** profile — per the "model runs only
  at the gate" rule.
- Some `cobol/cobotron.cob` wiring tasks (4.3, 7.1, 7.2, 7.3, 8.4) are interactive
  TUI/terminal behaviour whose only true proof needs a pty or a model run. Per
  the steering, those checks belong at checkpoints, so these tasks take the fast
  arg-surface gate (`make test-m8-args`, which rebuilds the binary, links the M8
  objects, and exercises the CLI exit codes and messages with no model load) and
  their behavioural proof is the clearly named adjacent checkpoint. This is the
  deliberate consequence of the pty/model constraint, stated here so it is not
  mistaken for a weak gate.
- Task 8 (the staircase fix and TUI cleanup) keeps the same discipline: one
  program per sub-task, a fast per-task gate, and a commit per sub-task. 8.1
  (`platform.cob`) gates on `make test-platform`; 8.2 (`output-router.cob`) and
  8.3 (`tui.cob`) gate on their own fast COBOL drivers; 8.4 (`cobotron.cob`) takes
  the fast arg gate with the pty deferral above; 8.5 (`cobotron-tui.sh`) gates on
  the fast launcher-check surface; 8.6 is the pty checkpoint that proves the
  staircase fix and every on-screen cleanup end to end. The COBOL-one-at-a-time
  rule makes 8.1-8.4 a strict chain; 8.5 is shell but shares the `Makefile`, and
  8.6 depends on all of them, so task 8 has no parallel wave.
- COBOL builds one at a time: two concurrent `make` runs corrupt each other
  (seen in M3), so every COBOL-building task is its own wave. The three property
  tests each build a COBOL harness, so they are **not** Python-only and cannot be
  parallelised; there is therefore no safe parallel wave in M8, and the graph is
  linear. The only non-COBOL tasks (6.1, 6.2) still share the `Makefile`, so they
  are serialised too.
- Make dependencies do the fast rebuild: each operator object
  (`build/obj/output-router.o`, `streamer.o`, `tui.o`) lists its copybooks as
  prerequisites, so a copybook edit recompiles only its dependents and a single
  `.cob` edit relinks only `build/cobotron` and the drivers that include it.
- Property 8 (throughput finite for any duration) is a `TU-STATUS` concern and is
  driven by a harness linking `tui.o` (task 3.3), not by the router harness; the
  router property test (task 1.2) drives only Properties 6 and 7. This keeps each
  harness linking only the module it tests, consistent with the design's
  harness-isolation rule, and is the one small refinement to the design's
  property-to-harness grouping.
- `docs/wrappers.md` needs no change: M8 adds no wrapper entry and no new foreign
  call. `docs/cli.md` (task 4.1) and `docs/tui.md` (tasks 3.2 and 6.2) are the
  documentation updated in the same tasks that change behaviour.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["2.3"] },
    { "id": 5, "tasks": ["2.4"] },
    { "id": 6, "tasks": ["3.1"] },
    { "id": 7, "tasks": ["3.2"] },
    { "id": 8, "tasks": ["3.3"] },
    { "id": 9, "tasks": ["4.1"] },
    { "id": 10, "tasks": ["4.2"] },
    { "id": 11, "tasks": ["4.3"] },
    { "id": 12, "tasks": ["6.1"] },
    { "id": 13, "tasks": ["6.2"] },
    { "id": 14, "tasks": ["7.1"] },
    { "id": 15, "tasks": ["7.2"] },
    { "id": 16, "tasks": ["7.3"] },
    { "id": 17, "tasks": ["8.1"] },
    { "id": 18, "tasks": ["8.2"] },
    { "id": 19, "tasks": ["8.3"] },
    { "id": 20, "tasks": ["8.4"] },
    { "id": 21, "tasks": ["8.5"] }
  ]
}
```
