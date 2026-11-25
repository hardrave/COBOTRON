# Implementation Plan: M8b full-screen TUI

## Overview

Convert the feature design into a series of prompts for a code-generation LLM that
will implement each step with incremental progress. Make sure that each prompt
builds on the previous prompts, and ends with wiring things together. There
should be no hanging or orphaned code that isn't integrated into a previous step.
Focus ONLY on tasks that involve writing, modifying, or testing code.

M8b is a layout change layered on the real M8a code; it does not rewrite the M8a
modules. The plan builds it bottom-up exactly as the design lays it out, so each
stage is solid before the next inherits it: first the Output_Router (the only
ESC-byte holder) gains the seven new full-screen escape entries and their
property proof, then the TUI gains `TU-HEADER`/`TU-STATS-PANEL` and their
layout/throughput property proof, then the main program `cobol/cobotron.cob` is
wired in three leaves (startup full-screen layout, the per-token live-panel
rewrite, then teardown + pinned `/new` + resize), then the Launcher trap, then
the pty checkpoint (the scroll-region-aware screen model first, then the six pty
checks aggregated under `test-m8b`), then the final milestone gate and the
deferred steering update. The implementation language is **GnuCOBOL** for every
runtime module, copybook, and COBOL unit driver; **shell** for the Launcher and
the integration scripts; **Python 3.12 + hypothesis** for the property tests and
the pty helpers only. No C is written or added — M8b introduces **no new foreign
call**; every OS touch reuses an existing `PF-`/`BL-` wrapper entry (`PF-CLOCK`,
`PF-FLUSH`, `PF-TERM-SIZE`, `PF-IS-TTY`, `PF-RAW-MODE`, `PF-COOKED-MODE`,
`PF-DISCARD-INPUT`, `BL-THREAD-COUNT`), and the FFI audit enforces this at the
gate.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`, exit 0". The task is done only after the gate has run and its last
  lines and exit code are shown. A clean compile is never a gate; each gate runs
  real behaviour (a COBOL driver, a property test, or a launcher/pty check that
  exercises exit codes and bytes).
- Every gate is a `make` command. Per-task property profiles are **fast**
  (~50 examples, `COBOTRON_PBT=fast`, the default through `make t`). The **full**
  property profiles and the six model/pty integration checks run only at the pty
  checkpoint and the final gate, never per task (the "keeping it fast" rule).
- COBOL is built **one program at a time**: two concurrent `make` runs corrupt
  each other (seen in M3), so every COBOL task is its own wave in the dependency
  graph. Make targets carry real dependencies (the M3-M6/M8a idiom): a changed
  `.cob` recompiles only its object and relinks only the binaries that include
  it; a changed copybook recompiles only its dependents.
- All new escape bytes live only inside `cobol/output-router.cob`; the Launcher
  trap is the one permitted exception, and the router-invariant scan excludes the
  launcher. All new behaviour is under `IF UI-MODE = "T"` and the Color_Switch
  gate, so Plain_Mode and `--no-color` keep the M8a byte-parity, zero-escape
  contract exactly. Documentation is updated in the task that changes behaviour;
  the steering (`structure.md`/`tech.md`) is updated in the last task because it
  describes the finished behaviour.
- COBOL feature notes are written for a maintainer who does not read COBOL
  (steering): the non-obvious features M8b uses are flagged inline in one line
  where they first appear (the `ENTRY`/`GOBACK` + helpers-last rule, the
  numeric-edited + `FUNCTION TRIM` + `STRING` digit-building idiom, the two-byte
  `ESC7`/`ESC8` DECSC/DECRC forms versus CSI sequences, `OR-CURSOR-SAVE`/`-RESTORE`
  also restoring the SGR, and the `EXTERNAL` shared UI-STATE record).

## Tasks

- [x] 1. Output_Router full-screen escapes

  - [x] 1.1 Implement the seven new full-screen `OR-` entries and extend the unit driver
    - In `cobol/output-router.cob` add seven new entries, each ending with
      `GOBACK` and each gated by `IF UI-COLOR-SWITCH = "Y"` so colour off writes
      no byte, with its helper paragraph placed **after** the last `ENTRY`
      (joining the existing `OR-EMIT-*` helpers — the rule the M2 segfault taught):
      `OR-ALT-ENTER` (`ESC[?1049h`), `OR-ALT-LEAVE` (`ESC[?1049l`),
      `OR-SCROLL-REGION USING OR-TOP OR-BOTTOM` (DECSTBM `ESC[{top};{bottom}r`),
      `OR-SCROLL-RESET` (`ESC[r`), `OR-CURSOR-POS USING OR-ROW OR-COL` (CUP
      `ESC[{row};{col}H`), `OR-CURSOR-SAVE` (`ESC7`), `OR-CURSOR-RESTORE` (`ESC8`).
      Reuse the one escape byte `OR-ESC` already declared. COBOL/ANSI notes:
      `ESC7`/`ESC8` are **two-byte** DECSC/DECRC sequences (`OR-ESC` then the
      literal `'7'`/`'8'`), **not** CSI sequences (no `[`), and per the DEC spec
      they save/restore the cursor position **and** the current SGR together;
      build the DECSTBM/CUP digit parameters with the existing numeric-edited
      `PIC Z(4)9` + `FUNCTION TRIM` + `STRING ... WITH NO ADVANCING` idiom (the
      CB-SEC-ED / TU-TPS-ED idiom), no new technique.
    - Add `01 OR-TOP BINARY-LONG.`, `01 OR-BOTTOM BINARY-LONG.`,
      `01 OR-ROW BINARY-LONG.`, `01 OR-COL BINARY-LONG.` to the Output_Router
      block of `cobol/copy/ui-args.cpy` (an `ENTRY` parameter must be a `LINKAGE`
      item, so each caller owns matching storage to pass `BY REFERENCE`); the
      no-argument entries get no mirror, as `OR-CLOSE`/`OR-CLEAR` have none. The
      router declares the same four names in its own `LINKAGE SECTION`.
    - Extend `tests/cobol/test-output-router.cob`: with `UI-COLOR-SWITCH = "N"`
      assert none of the seven entries write a `0x1B` byte; with `"Y"` assert each
      emits exactly its defined bytes — `OR-ALT-ENTER` `ESC[?1049h`,
      `OR-ALT-LEAVE` `ESC[?1049l`, `OR-SCROLL-REGION(9,24)` `ESC[9;24r`,
      `OR-SCROLL-RESET` `ESC[r`, `OR-CURSOR-POS(9,1)` `ESC[9;1H`, `OR-CURSOR-SAVE`
      the two-byte `ESC7`, `OR-CURSOR-RESTORE` the two-byte `ESC8`. Keep the final
      line `OUTPUT-ROUTER TESTS: all passed`, exit 0.
    - _Requirements: 6.1, 6.2, 6.3, 6.4, 6.5, 1.1, 1.3, 8.1_
    - Gate: `make test-output-router` -> last line `OUTPUT-ROUTER TESTS: all passed`, exit 0
    - Commit: `feat(m8b): add full-screen escape entries to the output router`

  - [x] 1.2 Router full-screen property harness and property test (Properties 4, 5)
    - Extend `tests/cobol/output-router-harness.cob` with the seven new verbs: the
      harness sets the `EXTERNAL` UI-STATE Color_Switch, invokes one verb with the
      given arguments (top/bottom or row/col when present), and emits the exact
      bytes the router wrote. Keep its `build/output-router-harness` Makefile rule
      (linking only `output-router.cob` + `platform.cob` for `PF-FLUSH` — no BLAS,
      no model).
    - Write `tests/python/test_m8b_router_props.py` (hypothesis, fast profile):
      **Property 4** — for any new verb (including `OR-SCROLL-REGION`/
      `OR-CURSOR-POS` with any generated top/bottom/row/col), a colour-off run
      contains no `0x1B` byte; **Property 5** — a colour-on run equals exactly the
      one defined sequence for that verb, byte-for-byte, with the DECSTBM/CUP
      parameters formatted from the generated integers. Tag
      `Feature: m8-full-screen, Property 4/5`. On success print
      `M8B-ROUTER-PROPS TESTS: all passed`, exit 0.
    - _Requirements: 6.1, 6.3, 6.4, 1.6, 10.2 (Properties 4, 5)_
    - Gate: `make t T=tests/python/test_m8b_router_props.py` -> last line `M8B-ROUTER-PROPS TESTS: all passed`, exit 0
    - Commit: `test(m8b): router full-screen escape properties`

- [x] 2. TUI pinned header and live panel

  - [x] 2.1 Implement `TU-HEADER` and `TU-STATS-PANEL` and extend the unit driver
    - In `cobol/tui.cob` add `TU-HEADER`: compute the Logo width as the maximum
      over the six `BN-LOGO-ROWS` of `FUNCTION LENGTH (FUNCTION TRIM (... TRAILING))`
      (the longest trimmed row, ~51 columns, **not** the 64-character field
      width); compute `TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2` (COBOL integer
      divide truncates toward zero, the floor for non-negative operands), clamped
      to 0 when the logo is at least as wide as the terminal; for each logo row
      `i` in 1..6 call `OR-CURSOR-POS (i, TU-LEFTPAD + 1)` then `OR-WRITE` the
      trimmed row at Bright (Intensity 3); render the initial zeroed panel via
      `TU-STATS-PANEL` with both throughputs 0; draw one Dim separator rule on the
      separator row via `OR-CURSOR-POS` + the existing rule text. Add
      `TU-STATS-PANEL USING TU-PREFILL-TPS TU-DECODE-TPS` (both `COMP-2`): it
      `OR-CURSOR-POS`es to the panel row and `OR-WRITE`s both figures formatted to
      a **fixed-width** layout with a fixed number of decimals (e.g.
      `"prefill: NNN.NN tok/s   decode: NNN.NN tok/s"` padded to a known column
      count) so an in-place rewrite overwrites the previous figures byte-for-byte
      and **needs no erase-to-end-of-line escape**; render at the Theme colour
      (Normal Intensity 2, or no styling when the Color_Switch is off). Every byte
      leaves through `OR-WRITE`/`OR-CURSOR-POS`; the TUI holds no escape byte.
    - Add the `TU-` scratch items: `TU-LEFTPAD`, `TU-LOGO-WIDTH`, `TU-ROW-WIDTH`
      (`BINARY-LONG`), `TU-PREFILL-TPS`, `TU-DECODE-TPS` (`COMP-2`, the
      `LINKAGE` parameters), and the fixed-width/numeric-edited `PIC` fields for
      the panel line, in the same style as the existing `TU-TPS-ED`/`TU-THREADS-ED`.
    - Extend `tests/cobol/test-tui.cob`: drive `TU-HEADER` and `TU-STATS-PANEL`
      with `UI-COLOR-SWITCH = "N"` and a known `UI-COLS` (e.g. 80); assert the
      rendered header contains the logo text, that the per-row left pad equals
      `int((80 - logo_width) / 2)` with `logo_width` the longest trimmed row, that
      the panel line is the fixed-width layout containing `prefill`, `decode`, and
      `tok/s` with both figures zero, and that nothing contains a `0x1B` byte.
      Keep the final line `TUI TESTS: all passed`, exit 0.
    - _Requirements: 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 4.1, 4.4, 4.5, 4.7_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0
    - Commit: `feat(m8b): pinned header and live stats panel in the TUI`

  - [x] 2.2 Layout/throughput property harness and property test (Properties 1, 2, 3)
    - Write `tests/cobol/tui-layout-harness.cob` (or extend the router harness): a
      driver that reads a case on stdin and performs the **same** computation the
      runtime uses — the clamped floor-division left pad for a given `cols`/logo
      width (Property 1); the scroll-region decision for a given `Header_Height`
      `h` and row count `r`, emitting whether a DECSTBM is set and its top
      (`h+1`)/bottom (`r`) when `r >= h+1`, and nothing when `r <= h` (Property 2);
      and the guarded tokens-per-second (`n/d` when `d > 0` and `n > 0`, else 0,
      Property 3). Add its `build/tui-layout-harness` Makefile rule, linking only
      `tui.cob` + `output-router.cob` + `platform.cob` (+ `blas.cob` to resolve
      `BL-THREAD-COUNT`) — no model.
    - Write `tests/python/test_m8b_layout_props.py` (hypothesis, fast profile):
      **Property 1** left pad equals `max(0, (cols - w) / 2)` under truncation,
      with the left/right blank columns differing by at most one when `w < cols`
      and zero pad when `w >= cols`; **Property 2** the DECSTBM is emitted exactly
      when `r >= h+1` and absent when `r <= h`; **Property 3** throughput equals
      `n/d` when `d > 0` and `n > 0`, else exactly 0, never dividing when `d <= 0`
      or `n = 0`. The generator MUST include the tiny-terminal edges (`cols` of
      0/1, `r <= h`, `d = 0`, `n = 0`). The Python reference encodes the DESIGN
      formula straight from the requirements — the clamped centering
      `max(0, (cols - w) / 2)`, the `r >= h+1` scroll-region decision, and the
      guarded `n / d` — computed independently in Python; the COBOL harness emits
      the REAL runtime bytes/values. When they disagree the bug is in the COBOL
      runtime and the COBOL is fixed — never weaken the Python reference to force
      a pass. The reference is changed only if the reference itself is proven to
      differ from the requirements, and then only toward the requirements. The
      Python is the authority for correctness; the COBOL is the thing under test.
    - Prove-it-bites for Property 1 (centering): before accepting Property 1, show
      it FAILS against a runtime that computes the logo width from the
      64-character `PIC X(64)` field width instead of the trimmed longest-row
      width (or that drops the clamp), then show it PASSES on the real
      trimmed-width implementation — so the property is demonstrably able to catch
      the centering defect, the same prove-it-bites rule the pty checks (task 5.2)
      use.
    - Tag each `Feature: m8-full-screen, Property 1/2/3`. On success print
      `M8B-LAYOUT-PROPS TESTS: all passed`, exit 0.
    - _Requirements: 2.2, 2.3, 11.3, 1.3, 1.4, 11.6, 4.6, 5.1, 5.4, 5.5 (Properties 1, 2, 3)_
    - Gate: `make t T=tests/python/test_m8b_layout_props.py` -> last line `M8B-LAYOUT-PROPS TESTS: all passed`, exit 0
    - Commit: `test(m8b): logo-centering, scroll-bound and throughput properties`

- [x] 3. Main-program full-screen wiring

  - [x] 3.1 Startup full-screen layout in `VALID-PARSE` (TUI_Mode)
    - In `cobol/cobotron.cob`, TUI_Mode branch of `VALID-PARSE`, replace today's
      `OR-CLEAR` + `TU-BANNER` with the ordered sequence: `CALL "OR-ALT-ENTER"`
      then **immediately** `MOVE "Y" TO CB-FS-ACTIVE` (bake this in explicitly so
      an early load failure after this point still tears down); `CALL "OR-CLEAR"`;
      `CALL "TU-HEADER"` (centered pinned logo + initial zeroed panel + separator
      rule, at row 1); if `UI-ROWS > CB-HEADER-HEIGHT` then
      `MOVE CB-HEADER-HEIGHT + 1 TO OR-TOP`, `MOVE UI-ROWS TO OR-BOTTOM`,
      `CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM`, else skip the region
      entirely (R1.4); `CALL "OR-CURSOR-POS"` to `(CB-SCROLL-TOP, 1)` so the intro
      text and the three `TU-LOADING-STEP` lines land inside the scroll region.
      UI-STATE is already populated (`SELECT-OUTPUT-MODE`/`GET-TERM-SIZE` ran in
      `MAIN`), and `TU-HEADER` only reads it plus `BL-THREAD-COUNT`, so the
      sequence is safe before the load steps.
    - Add the `CB-` items from Data Models: `01 CB-FS-ACTIVE PIC X VALUE "N".`,
      `01 CB-FS-TORNDOWN PIC X VALUE "N".`, and the fixed layout constants
      `01 CB-LOGO-LINES BINARY-LONG VALUE 6.`,
      `01 CB-HEADER-HEIGHT BINARY-LONG VALUE 8.` (6 logo + 1 panel + 1 separator),
      `01 CB-PANEL-ROW BINARY-LONG VALUE 7.`, `01 CB-SCROLL-TOP BINARY-LONG VALUE 9.`,
      each with a one-line comment citing `banner.cpy`'s six-row logo. The whole
      sequence is under `IF UI-MODE = "T"`, so Plain_Mode skips it and its stdout
      stays byte-for-byte the answer.
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 2.1, 4.1_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (the fast arg surface rebuilds and relinks the binary with the M8b objects
      and no model load; the on-screen behaviour is proven under a pty at task
      5.2, the same deferral m8a task 8.4 uses).
    - Commit: `feat(m8b): enter alternate screen, pin header, set scroll region`

  - [x] 3.2 Per-token live-panel rewrite in `DECODE-STEP` (TUI_Mode)
    - In `cobol/cobotron.cob`, in `DECODE-STEP`, TUI_Mode only, **after**
      `PERFORM EMIT-TOKEN` and `ADD 1 TO CB-EMITTED` (so it reflects the token
      just streamed): `CALL "PF-CLOCK" USING CB-LIVE-NOW` (reuse the existing
      clock wrapper — no new timing primitive and no new foreign-call entry);
      `COMPUTE CB-LIVE-DECODE-SECS = CB-LIVE-NOW - CB-T2` (`CB-T2` is the existing
      decode-start timestamp read at the top of `GENERATE-ANSWER`); guard and
      compute decode tok/s (`IF CB-LIVE-DECODE-SECS > 0 AND CB-EMITTED > 0` then
      `CB-EMITTED / CB-LIVE-DECODE-SECS` else 0) and prefill tok/s
      (`COMPUTE CB-LIVE-PREFILL-SECS = CB-T1 - CB-T0`, then
      `IF CB-LIVE-PREFILL-SECS > 0 AND CB-PROMPT-COUNT > 0` then
      `CB-PROMPT-COUNT / CB-LIVE-PREFILL-SECS` else 0); then `CALL "OR-CURSOR-SAVE"`
      → `CALL "TU-STATS-PANEL" USING CB-LIVE-PREFILL-TPS CB-LIVE-TPS`
      → `CALL "OR-CURSOR-RESTORE"` → `CALL "OR-OPEN" USING CB-ANSWER-INTENSITY`
      (re-assert the Normal Theme answer run) → `CALL "PF-FLUSH"`. The panel text
      never goes through `ST-FEED`, so the Streamer's `ST-COL` word-wrap counter,
      pending word, and UTF-8 holdover are untouched and the answer wraps at
      exactly the same columns; the panel row is outside the scroll region and
      addressed with absolute CUP, so writing it neither scrolls the conversation
      nor moves the logo.
    - Add the `CB-LIVE-*` scratch (`COMP-2` = C double, matching `TU-STATS-PANEL`):
      `CB-LIVE-NOW`, `CB-LIVE-DECODE-SECS`, `CB-LIVE-PREFILL-SECS`, `CB-LIVE-TPS`,
      `CB-LIVE-PREFILL-TPS`. When the Color_Switch is off every `OR-` call writes
      nothing, so Plain_Mode and `--no-color` runs do the arithmetic but emit zero
      bytes.
    - _Requirements: 4.2, 4.3, 4.4, 4.5, 5.1, 5.2, 5.3, 5.4_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (fast arg surface, no model; the live rewrite is proven under a pty at 5.2).
    - Commit: `feat(m8b): live tokens-per-second panel rewrite during decode`

  - [x] 3.3 Teardown, pinned `/new`, and resize redraw in `cobol/cobotron.cob`
    - Add a paragraph `TEARDOWN-FULLSCREEN`, guarded by `CB-FS-ACTIVE = "Y"` and
      `CB-FS-TORNDOWN = "N"`, performing in order: `CALL "OR-SCROLL-RESET"`
      (`ESC[r`, **before** leaving the alternate screen), `CALL "OR-ALT-LEAVE"`
      (`ESC[?1049l`), `CALL "OR-CURSOR" USING CB-CURSOR-DEFAULT` (restore the
      Default_Cursor, reusing the existing entry), `CALL "OR-CLOSE"` (reset SGR),
      then `CALL "PF-FLUSH"` as the **final** step; then `MOVE "Y" TO CB-FS-TORNDOWN`
      so a later exit path cannot emit the restoration bytes twice. Call it from
      `FINISH-OUTPUT` on the normal exit (folding in the M8a cursor/close/flush)
      **and** from every error-exit path that can run after `OR-ALT-ENTER`
      (`LOAD-TOKENIZER`, `LOAD-WEIGHTS`, `INIT-ROPE`, `BUILD-PROMPT`,
      `FAIL-FORWARD`, the degenerate-logits refusal, the decode-failure path)
      alongside the existing `CALL "ST-ABORT"`, before `STOP RUN` code 1.
    - Change the `/new` branch in `READ-QUERY` to `RESET-CONVERSATION`, then
      `OR-CLEAR`, then `TU-HEADER` (re-render the logo at the **same** rows 1..6 so
      it stays pinned rather than being reprinted lower), then re-set the
      Scroll_Region to the current bounds (`OR-SCROLL-REGION USING OR-TOP OR-BOTTOM`,
      or skip when `UI-ROWS <= CB-HEADER-HEIGHT`), then `OR-CURSOR-POS
      (CB-SCROLL-TOP, 1)` back into the cleared scroll region, and reset the live
      panel to zeros via `TU-STATS-PANEL`.
    - Add `01 CB-PREV-ROWS BINARY-LONG VALUE 0.` and `01 CB-PREV-COLS BINARY-LONG
      VALUE 0.` (seeded at startup). At the top of `GENERATE-ANSWER`, after the
      existing `GET-TERM-SIZE`, in TUI_Mode: if `UI-ROWS NOT = CB-PREV-ROWS OR
      UI-COLS NOT = CB-PREV-COLS` then `OR-CLEAR` + `TU-HEADER` (recomputes the
      centering from the new `UI-COLS`) + re-set the Scroll_Region with the new
      bounds (or skip it when `UI-ROWS <= CB-HEADER-HEIGHT`) + `OR-CURSOR-POS
      (CB-SCROLL-TOP, 1)`, then update `CB-PREV-ROWS`/`CB-PREV-COLS`; else leave
      the header and region unchanged. In Plain_Mode `CB-FS-ACTIVE` is never set,
      so `TEARDOWN-FULLSCREEN` is a guarded no-op and Plain_Mode byte parity is
      untouched.
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.5, 8.6, 7.1, 7.3, 7.4, 11.3, 11.4, 11.5, 11.6_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (fast arg surface, no model; teardown/`/new`/resize are proven under a pty
      at 5.2).
    - Commit: `feat(m8b): full-screen teardown, pinned /new, resize redraw`

- [x] 4. Launcher trap leaves the alternate screen and resets the scroll region
  - In `scripts/cobotron-tui.sh` change the single trap line from
    `trap 'stty sane; printf "\033[0 q"' EXIT INT TERM HUP` to
    `trap 'stty sane; printf "\033[r\033[?1049l\033[0 q"' EXIT INT TERM HUP`
    (scroll-reset `\033[r`, then alt-leave `\033[?1049l`, then the Default_Cursor
    reset `\033[0 q` — the same scroll-before-alt order the runtime's own teardown
    uses). Everything else is unchanged: the trap is installed before the binary
    starts, the binary runs as a waited-on child (not `exec`), and its stderr is
    directed off-screen. This is two extra tokens inside the existing `printf` and
    adds no C symbol; the launcher is the one non-Output_Router component
    permitted to hold these escape sequences, and the router-invariant scan
    excludes it.
  - Extend `tests/integration/m8-launch-checks.sh` to assert the trap string
    contains `\033[r`, `\033[?1049l`, and the `\033[0 q` cursor reset, and that
    `bash -n scripts/cobotron-tui.sh` passes. Keep the final line
    `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0.
  - _Requirements: 9.1, 9.2, 9.3, 9.4, 6.6_
  - Gate: `make test-m8-launch-checks` -> last line `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0
  - Commit: `feat(m8b): launcher trap leaves alt screen and resets scroll region`

- [x] 5. Pty checkpoint (model + pty)

  - [x] 5.1 Scroll-region-aware terminal screen model with its own self-test
    - Build the terminal screen model as its own explicit step — do **not** assume
      the M8a helper's escape-stripping is enough; the pinned-header and
      scroll-containment checks need a real scroll-region/cursor-aware model.
      Provide, in the venv-python pty helper, either (a) a minimal purpose-built
      screen model that tracks CUP (`ESC[{r};{c}H`), the DECSTBM region
      (`ESC[{top};{bottom}r` / `ESC[r`), and newline/scroll behaviour, placing
      printed bytes on a row/column grid; or (b) `pyte`, added to `requirements.in`
      and pinned into `requirements.lock` via `scripts/freeze-requirements.sh`.
      Extend the CSI-stripping regex (reused by the content assertions) to also
      strip `ESC7`/`ESC8` and the new CSI forms (`ESC[?1049h`, `ESC[?1049l`,
      `ESC[{n};{m}r`, `ESC[r`, `ESC[{n};{m}H`).
    - Gate it with a self-test: feed the model a hand-written transcript
      containing a pinned header, a DECSTBM region, and several scroll lines, and
      assert it reconstructs the expected grid (the logo rows stay fixed, the
      conversation lands only within the region). Add a `test-m8b-screenmodel`
      make target and its driver; on success print
      `M8B-SCREENMODEL TESTS: all passed`, exit 0.
    - _Requirements: 12.1, 12.3 (the harness capability the pty checks depend on)_
    - Gate: `make test-m8b-screenmodel` -> last line `M8B-SCREENMODEL TESTS: all passed`, exit 0
    - Commit: `test(m8b): scroll-region-aware terminal screen model for pty checks`

  - [x] 5.2 The six pty checks, the router-invariant scan, and the `test-m8b` aggregate
    - Write six pty checks, each its own `test-m8b-<name>` make target that builds
      to `build/test-<name>`-style, runs the model once under a 180-second
      watchdog (terminating the launched process and reporting a non-zero exit
      without the pass line on timeout), and prints `<NAME> TESTS: all passed` on
      success: **pinned-header** (feed the acceptance prompt, a second query, then
      `exit`; via the screen model assert the logo occupies the same top rows and
      is byte-identical after the second answer as after the first, AND under a
      known 80-column pty each logo row's left pad equals `int((80 - logo_width)/2)`
      with `logo_width` the longest trimmed row); **live-panel** (a prompt whose
      answer spans at least 8 tokens; assert the panel row is rewritten at least 2
      distinct times during the one answer); **scroll-region** (assert a DECSTBM
      `ESC[...r` set appears before the first answer and all conversation text
      lands on rows within the region); **teardown** (run to a normal `exit`;
      assert the capture leaves the alternate screen `ESC[?1049l`, resets the
      region `ESC[r`, and restores the Default_Cursor `ESC[0 q`, with the
      scroll-reset byte index before the alt-leave index, exactly one `ESC[?1049l`,
      all before the process exits); **launcher-kill** (start the launcher under a
      pty, wait until at least one answer token appears, `SIGKILL` the launched
      child; assert the pty is back on its main screen, the region is reset, the
      Default_Cursor is restored, and termios is cooked with echo on); **no-colour**
      (`--no-color`; assert the captured stdout contains no `0x1B` byte).
    - Add the router-invariant source scan: a check that reads every `cobol/*.cob`
      **except** `cobol/output-router.cob` and fails if any contains an escape
      byte (`X"1B"` or raw `0x1B`) or any M8b escape literal (`?1049h`, `?1049l`, a
      DECSTBM `r` form, a CUP `H` form, `ESC7`, `ESC8`); it does **not** scan the
      launcher. Add the aggregate `test-m8b` target that runs all six pty checks
      plus the router-invariant scan plus the FFI audit (`test_ffi_audit.py`,
      proving M8b added no new foreign call), collecting failures and failing if
      any one fails, printing `M8B TESTS: all passed` on success.
    - Prove-it-bites: each new assertion MUST be shown FAILING first on a build
      with the one relevant feature reverted (or a captured pre-feature
      transcript), then passing on the real build — the same rule as m8a task 8.6.
      Ensure all checks pass; ask the user if questions arise.
    - _Requirements: 12.1, 12.2, 12.3, 12.4, 12.5, 12.6, 12.7, 12.8, 12.9, 12.11, 6.7, 5.2, 5.3, 9.1, 10.2_
    - Gate: `make test-m8b` -> last line `M8B TESTS: all passed`, exit 0
    - Commit: `test(m8b): full-screen pty checks (pinned header, live panel, teardown)`

- [x] 6. Final gate and deferred steering (the milestone gate)
  - Update `.kiro/steering/structure.md` and `.kiro/steering/tech.md` to match the
    full-screen app (the steering deferred until the files and behaviour exist):
    note the new full-screen `OR-` entries (`OR-ALT-ENTER`/`-LEAVE`,
    `OR-SCROLL-REGION`/`-RESET`, `OR-CURSOR-POS`, `OR-CURSOR-SAVE`/`-RESTORE`), the
    pinned-header / live-panel / teardown behaviour, and the new test
    targets/files (`test-m8b`, `test-m8b-screenmodel`, the `test-m8b-*` checks, the
    property tests, the pty scripts). This is the documentation-updated-in-the-same
    -task rule, done last because it describes the finished behaviour. Do **not**
    touch `roadmap.md`, `foreign-calls.md`, or `product.md`.
  - Run the full milestone gate: `make test-m8b` with the property tests at
    `COBOTRON_PBT=full` (the gate profile, not the per-task fast one). Because
    `cobol/cobotron.cob` (an M6 runtime file) and the M8 files changed, also run
    `make test-m6` and the M8a `make test-m8` to confirm M6 and the M8a streaming
    TUI are intact. Show the last lines and exit code of each.
  - Commit the milestone with a conventional-commit message. Commit the changed
    `cobol/*.cob`, `cobol/copy/ui-args.cpy`, `tests/cobol/*`, `tests/python/*`,
    `tests/integration/*`, `scripts/cobotron-tui.sh`, any `requirements.*` change,
    the `Makefile` edits, the steering edits, and the spec documents. Do **not**
    commit `models/`, `build/`, or `.venv/`.
  - Ensure the gate passes; ask the user if questions arise.
  - _Requirements: end-to-end verification of all M8b requirements_
  - Gate: `make test-m8b` -> last line `M8B TESTS: all passed`, exit 0
  - Commit: `feat(m8b): full-screen TUI — pinned header, live stats, teardown`

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional, so no sub-task is marked optional (`*`) — this matches the
  committed M1-M8a `tasks.md`. Every leaf task's gate is a real `make` command
  whose printed line proves behaviour, never a clean compile.
- Fast per task, slow at the checkpoint and the gate. The pure logic (the seven
  router escapes, the logo centering, the scroll-bound decision, the throughput
  guard) is gated per task by sub-second COBOL drivers and fast-profile property
  tests (`COBOTRON_PBT=fast`, ~50 examples). The six model/pty integration checks
  run only at the pty checkpoint (task 5.2) and the final gate (task 6), where the
  property tests also run at the **full** profile — per the "model runs only at
  the gate" rule.
- The three `cobol/cobotron.cob` wiring leaves (3.1, 3.2, 3.3) are interactive
  full-screen behaviour whose only true proof needs a pty or a model run. Per the
  steering, those checks belong at the checkpoint, so these leaves take the fast
  arg-surface gate (`make test-m8-args`, which rebuilds the binary, links the M8
  objects, and exercises the CLI with no model load) and their behavioural proof
  is task 5.2. This is the same deferral m8a leaves 7.x and 8.4 use, stated here
  so it is not mistaken for a weak gate.
- `CB-FS-ACTIVE` is set to `"Y"` **immediately after** `OR-ALT-ENTER` in task 3.1,
  before any load step, so an early load failure (a `LOAD-*` error exit) still
  sees `CB-FS-ACTIVE = "Y"` and runs `TEARDOWN-FULLSCREEN`, leaving no full-screen
  residue. The run-once flag `CB-FS-TORNDOWN` makes a second teardown on a later
  exit path a no-op.
- COBOL builds one at a time: two concurrent `make` runs corrupt each other (seen
  in M3), so every COBOL-building task is its own wave. The two property tests
  each extend a COBOL harness, so they are not Python-only and cannot be
  parallelised; the launcher task (4) and the pty checkpoint (5) share the
  `Makefile`. There is therefore no safe parallel wave in M8b, and the dependency
  graph is strictly linear.
- Make dependencies do the fast rebuild: each object
  (`build/obj/output-router.o`, `tui.o`) lists its copybooks as prerequisites, so
  a copybook edit (the `ui-args.cpy` edit of task 1.1 included) recompiles only
  its dependents and a single `.cob` edit relinks only `build/cobotron` and the
  drivers that include it. Recompile only the COBOL program that changed.
- The Output_Router stays the only `cobol/` program that holds an escape byte;
  every new full-screen escape lives inside `cobol/output-router.cob`. The
  Launcher trap is the one permitted exception, and the router-invariant scan
  (task 5.2) scans `cobol/*.cob` except `cobol/output-router.cob` and does **not**
  scan `scripts/cobotron-tui.sh`.
- No new foreign call and no ncurses: every OS touch reuses an existing
  `PF-`/`BL-` wrapper entry (`PF-CLOCK` for the live panel, `PF-FLUSH`,
  `PF-TERM-SIZE`, `BL-THREAD-COUNT`), the full screen is drawn purely with ANSI
  escapes through the Output_Router, and the FFI audit (task 5.2) enforces that
  `cobol/blas.cob` and `cobol/platform.cob` remain the only bridge to the
  libraries. The launcher's two-token `printf` change introduces no C symbol.
- Plain_Mode byte parity is untouched: all new behaviour is under `IF UI-MODE = "T"`
  and the Color_Switch gate, so a piped or `--no-color` run keeps the M8a one-shot
  byte-parity, zero-escape contract. The no-colour pty check (task 5.2) and the
  reused M8a byte-parity checkpoint confirm M8b changed neither.
- `structure.md` and `tech.md` are updated in the last task (6) because they
  describe the finished full-screen behaviour; `roadmap.md`, `foreign-calls.md`,
  and `product.md` are not touched by this spec.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["3.1"] },
    { "id": 5, "tasks": ["3.2"] },
    { "id": 6, "tasks": ["3.3"] },
    { "id": 7, "tasks": ["4"] },
    { "id": 8, "tasks": ["5.1"] },
    { "id": 9, "tasks": ["5.2"] },
    { "id": 10, "tasks": ["6"] }
  ]
}
```
