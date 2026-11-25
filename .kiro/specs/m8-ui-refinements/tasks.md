# Implementation Plan: M8c UI refinements

## Overview

Convert the feature design into a series of prompts for a code-generation LLM that
will implement each step with incremental progress. Make sure that each prompt
builds on the previous prompts, and ends with wiring things together. There
should be no hanging or orphaned code that isn't integrated into a previous step.
Focus ONLY on tasks that involve writing, modifying, or testing code.

M8c is a polish pass layered on the real M8a code (spec `m8-streaming-tui`) and
M8b code (spec `m8-full-screen`); it rewrites no module and adds no component.
The plan follows the design's "fix the earliest stage first" order so each stage
is solid before the next inherits it: first the banner storage and the
display-column centering it forces (`banner.cpy` + `cobol/tui.cob`
`TU-COMPUTE-LEFTPAD`), then the header geometry (the restored Title_Line and
Model_Line, the panel/separator row moves in `cobol/tui.cob`, and the matching
constants and scroll-region top in `cobol/cobotron.cob`), then the `USER:` label
on its own line, then the clean-screen removals in `cobol/cobotron.cob`, then the
green cursor (the new `OR-CURSOR-COLOR` Output_Router entry and its wiring), then
the Ctrl-C `stty` change in `cobol/platform.cob`, then the launcher fix, then the
screen-model and pty test updates, then the checkpoint and the milestone gate.
The implementation language is **GnuCOBOL** for every runtime module, copybook,
and COBOL unit driver; **shell** for the Launcher and the integration wrappers;
**Python 3.12 + hypothesis** for the property tests and the pty drivers only. No
C is written or added — M8c introduces **no new foreign call**: the Ctrl-C change
is two extra tokens on the existing `PF-RAW-MODE` `stty` string, the cursor colour
is a `DISPLAY` inside the Output_Router, and the launcher change is shell only.
The FFI audit (`tests/python/test_ffi_audit.py`) enforces this at the gate.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`, exit 0". The task is done only after the gate has run and its last
  lines and exit code are shown. A clean compile is never a gate; each gate runs
  real behaviour (a COBOL driver, a fast property test, an argument/launcher
  check that exercises exit codes and bytes, or a pty check).
- Every gate is a `make` command. Per-task property profiles are **fast**
  (~50 examples, `COBOTRON_PBT=fast`, the default through `make t`). The **full**
  property profiles and the model/pty integration checks run only at the
  checkpoint (task 7) and the final gate (task 8), never per task (the "keeping
  it fast" rule). Earlier milestones' suites run only at the final gate.
- COBOL is built **one program at a time**: two concurrent `make` runs corrupt
  each other (seen in M3), so every COBOL-building task is its own wave in the
  dependency graph. Make targets carry real dependencies (the M3-M8b idiom): a
  changed `.cob` recompiles only its object and relinks only the binaries that
  include it; a changed copybook recompiles only its dependents. Recompile only
  the COBOL program that changed.
- Every M8c escape byte lives only inside `cobol/output-router.cob` (the router
  invariant); the Launcher trap is the one permitted exception and the
  router-invariant scan (`tests/python/test_m8b_router_scan.py`) does not scan it.
  Every M8c escape is under the `UI-COLOR-SWITCH = "Y"` gate, so Plain_Mode and
  `--no-color` keep the M8a byte-parity, zero-escape contract exactly.
- Documentation is updated in the same task that changes behaviour: `docs/tui.md`
  for the banner/labels/clean screen/cursor/Ctrl-C, `docs/cli.md` and
  `docs/wrappers.md` where the launcher flags and the `stty` string change.
- COBOL feature notes are written for a maintainer who does not read COBOL
  (steering): the one non-obvious feature M8c adds — the UTF-8
  non-continuation-byte display-width scan (a byte is a continuation byte when
  `(byte AND 0xC0) = 0x80`), the OSC sequence form (`ESC ]` terminated by BEL,
  not a CSI `ESC [`), and the two extra `stty` tokens — is flagged inline in one
  line where it first appears.

## Tasks

- [x] 1. New banner storage and display-column centering

  - [x] 1.1 Grow `banner.cpy` to three wide rows and center by display column
    - In `cobol/copy/banner.cpy`: replace the six `PIC X(64)` `BN-LOGO` `FILLER`
      rows with **three** `PIC X(192)` `FILLER` rows holding the new
      block-character art (a mix of 3-byte UTF-8 block glyphs, lead byte `0xE2`,
      and 1-byte ASCII spaces, `0x20`, between letters; ~58 display columns ≈
      ~170+ bytes per row), change `BN-LOGO-ROWS REDEFINES BN-LOGO` to
      `PIC X(192) OCCURS 3 TIMES`, and change `BN-TITLE` to
      `VALUE "COBOTRON  -  COBOL inference engine"` (R5.2, `core`→`engine`).
      `BN-MODEL` and `BN-RULE` are unchanged. Update the copybook comment for
      three rows and state the storage rule: `FUNCTION TRIM (BN-LOGO-ROWS(i)
      TRAILING)` drops the `PIC X(192)` space padding and leaves the art bytes
      exactly; the trimmed length mixes 3-byte and 1-byte cells, so the width
      computation never divides by 3.
    - In `cobol/tui.cob` change `TU-COMPUTE-LEFTPAD` to scan **three** rows and
      measure the longest trimmed row in **display columns** (COBOL note: count
      the bytes of the trimmed row whose value is NOT a UTF-8 continuation byte,
      i.e. `FUNCTION ORD(byte) - 1` not in `0x80..0xBF`, via a `PERFORM VARYING`
      byte scan — each 3-byte glyph and each ASCII space counts as exactly one
      cell, no divide by 3), storing the result in `TU-LOGO-WIDTH` (its meaning
      changes from bytes to columns; the name is kept) with the per-row count in
      `TU-ROW-WIDTH`. Keep the clamped floor-division left pad unchanged in form:
      `TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2`, clamped to 0 when
      `TU-LOGO-WIDTH >= UI-COLS`. In `TU-HEADER` loop `TU-IDX` 1..3 (was 1..6),
      position each row at `OR-CURSOR-POS (TU-IDX, TU-LEFTPAD + 1)` and hand
      `OR-WRITE` the **byte** length of the trimmed row (`FUNCTION LENGTH` of the
      trim, generally larger than the display width) — the one R4 trap: centering
      uses columns, the write length uses bytes.
    - Extend `tests/cobol/test-tui.cob`: with `UI-COLOR-SWITCH = "N"` and a known
      `UI-COLS` (e.g. 80) assert the rendered header contains the new title text
      `COBOL inference engine`, that `TU-HEADER` writes exactly three logo rows,
      that each row's left pad equals `int((80 - display_width) / 2)` with
      `display_width` the non-continuation-byte count of the longest trimmed row,
      and that nothing contains a `0x1B` byte. Keep the final line
      `TUI TESTS: all passed`, exit 0.
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7, 5.2_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0
    - Commit: `feat(m8c): three-row block banner and display-column centering`

  - [x] 1.2 Update the layout property harness to three rows and re-prove Property 1
    - Update `tests/cobol/tui-layout-harness.cob` (the harness driving
      `build/tui-layout-harness`) to parse the CUP columns of the **three** logo
      rows `TU-HEADER` now writes (was six), and update the Python reference's
      banner reader in `tests/python/test_m8b_layout_props.py` to read the three
      new `BN-LOGO-ROWS` from `cobol/copy/banner.cpy`; its `logo_width()` already
      counts code points (display columns), so it is correct for the 3-byte glyphs
      once it reads three rows. Move the row assertions from `1..6`/`len==6` to
      `1..3`/`len==3`.
    - **Property 1 (Logo centering is a clamped floor-division of the display
      width)** — assert the left pad `TU-HEADER` applies to every row equals
      `max(0, (cols - Logo_Display_Width) / 2)` under COBOL integer truncation,
      with the left/right blank columns differing by at most one when
      `Logo_Display_Width < cols` and zero pad when `Logo_Display_Width >= cols`,
      where `Logo_Display_Width` is the non-continuation-byte (code-point) count of
      the longest trimmed row. Tag `Feature: m8-ui-refinements, Property 1`.
      Prove-it-bites: show the property FAILS against a runtime that measures the
      width in bytes (so each 3-byte glyph counts as three, over-padding the
      centering), then PASSES on the display-column implementation from 1.1 — so
      the property demonstrably catches the byte-vs-column defect. On success
      print `M8B-LAYOUT-PROPS TESTS: all passed`, exit 0.
    - _Requirements: 4.3, 4.4, 4.5 (Property 1)_
    - Gate: `make t T=tests/python/test_m8b_layout_props.py` -> last line `M8B-LAYOUT-PROPS TESTS: all passed`, exit 0
    - Commit: `test(m8c): layout property over the three-row display-width banner`

- [x] 2. Header layout and geometry

  - [x] 2.1 Restore the Title_Line and Model_Line and move the panel/separator rows
    - In `cobol/tui.cob` add `TU-TITLE-ROW VALUE 4` and `TU-MODEL-ROW VALUE 5`,
      change `TU-PANEL-ROW VALUE 7` to `VALUE 6` and `TU-SEP-ROW VALUE 8` to
      `VALUE 7`. In `TU-HEADER`, after the three centered logo rows and before the
      existing `TU-EMIT-PANEL`/`TU-EMIT-SEPARATOR` calls, add two left-aligned
      lines at column 1: `OR-CURSOR-POS (TU-TITLE-ROW, 1)` then `OR-WRITE` the
      trimmed `BN-TITLE` at Bright (Intensity 3, `OR-NL = "N"`), and
      `OR-CURSOR-POS (TU-MODEL-ROW, 1)` then `OR-WRITE` the trimmed `BN-MODEL` at
      Normal (Intensity 2, `OR-NL = "N"`). `TU-EMIT-PANEL`/`TU-EMIT-SEPARATOR`
      move to rows 6/7 purely by the constant change. `TU-BANNER` is left defined
      but is no longer the header renderer.
    - Extend `tests/cobol/test-tui.cob`: with colour off assert `TU-HEADER` renders
      the Title_Line text `COBOTRON  -  COBOL inference engine` and the Model_Line
      text `Llama 3.2 1B Instruct`, both left-aligned (first column), on the rows
      between the logo and the panel, and that the panel and separator still
      render. Keep `TUI TESTS: all passed`, exit 0.
    - _Requirements: 5.1, 5.3, 5.4_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0
    - Commit: `feat(m8c): restore title and model lines under the banner`

  - [x] 2.2 Recompute the main-program geometry and the scroll-region top
    - In `cobol/cobotron.cob` change the full-screen geometry constants to match
      the three-row logo plus the two restored lines: `CB-LOGO-LINES VALUE 6` ->
      `VALUE 3`, `CB-HEADER-HEIGHT VALUE 8` -> `VALUE 7`, `CB-PANEL-ROW VALUE 7`
      -> `VALUE 6`, `CB-SCROLL-TOP VALUE 9` -> `VALUE 8`, updating each one-line
      comment to cite `banner.cpy`'s three-row logo. The startup, `/new`, and
      resize paths already set the DECSTBM region from `CB-HEADER-HEIGHT`
      (`OR-TOP = CB-HEADER-HEIGHT + 1`, now 8; skip when
      `UI-ROWS <= CB-HEADER-HEIGHT`) and home into `CB-SCROLL-TOP` (now 8), so the
      conversation never writes rows 1-7 and the per-token panel rewrite still
      targets `CB-PANEL-ROW` (now 6) above the region — the pinned-header
      invariant holds with the boundary moved from 9 to 8. No new field is added
      (the geometry is compile-time constants, the M8b decision).
    - _Requirements: 5.4, 5.5, 5.6_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (the fast arg surface rebuilds and relinks the binary with no model load;
      the pinned-header / scroll-region geometry is proven under a pty at the
      checkpoint, the same deferral the M8a/M8b wiring tasks use).
    - Commit: `feat(m8c): header geometry for the three-row logo and restored lines`

- [x] 3. Labels and the clean screen

  - [x] 3.1 Put the `USER:` label on its own line
    - In `cobol/tui.cob` change `TU-PROMPT` from `"USER: "` to `"USER:"` (drop the
      trailing space) and change `TU-QUERY-PROMPT` to open the Bright run,
      `DISPLAY` `USER:`, then `DISPLAY` a single `X"0A"` newline byte (content, not
      an escape — the router invariant is untouched), leaving the run open and the
      Block_Cursor selected so the cooked-mode echo of the typed line appears at
      column 0 of the next row in the Theme colour. `cobol/cobotron.cob`
      `READ-QUERY` is unchanged in structure (still `PF-FLUSH`, `ACCEPT`,
      `OR-CLOSE`). `COBOTRON:` (`TU-ANSWER-LABEL`) already sits on its own line, so
      both labels now start at column 0 with their text below, and the Streamer
      (`cobol/streamer.cob`) is **not** edited (R3.4: the answer already begins on
      a fresh line, so no first-line wrap-width special case).
    - Extend `tests/cobol/test-tui.cob`: assert `TU-QUERY-PROMPT` writes `USER:`
      followed by a `0x0A` byte (the label on its own line) and that `USER:` and
      `COBOTRON:` begin at the same start column; with colour off assert no `0x1B`.
      Keep `TUI TESTS: all passed`, exit 0.
    - _Requirements: 3.1, 3.2, 3.3, 3.4_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0
    - Commit: `feat(m8c): USER label on its own line with the echo below`

  - [x] 3.2 Strip the load/prefill/status/rule/diagnostic renders, keep `--trace-ids`
    - In `cobol/cobotron.cob` delete the five clutter renders named in the design:
      the `CALL "TU-LOADING-STEP"` in `FINISH-LOAD-STEP` (and the now-inert
      `START-LOAD-STEP`/`FINISH-LOAD-STEP` `PF-CLOCK` reads, R1.1); the
      `CALL "TU-PREFILL"` in `GENERATE-ANSWER` (R1.5); the `PERFORM SHOW-STATUS`
      call and the `SHOW-STATUS` paragraph (R1.2); the `CALL "TU-RULE"` in
      `RUN-REPL` (R1.3); and the `PERFORM REPORT-STATS` call and the
      `REPORT-STATS` paragraph (the four `UPON SYSERR` lines, R1.4). After an
      answer, `GENERATE-ANSWER`'s TUI tail keeps only `OR-CLOSE` and the
      `DISPLAY CB-NL` line break (R1.6). Leave `EMIT-TOKEN`'s `--trace-ids` write
      (`IF CB-HAS-TRACE = "Y" ... DISPLAY ... UPON SYSERR`) untouched so bare ids
      remain the only stderr output (R2.1, R2.2, R2.3). The `TU-LOADING-STEP`,
      `TU-PREFILL`, `TU-STATUS`, `TU-RULE` entries in `cobol/tui.cob` are left
      defined but uncalled. Update `docs/tui.md`: the screen now shows only the
      header, the question, and the answer; the only stderr output is the
      `--trace-ids` bare ids.
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 2.1, 2.2, 2.3_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (fast arg surface, no model; the cleaned after-answer screen is proven under
      a pty at the checkpoint via the migrated `m8-tui.sh`).
    - Commit: `feat(m8c): remove load/prefill/status/rule/diagnostic renders`

- [x] 4. Green cursor colour

  - [x] 4.1 Add the `OR-CURSOR-COLOR` Output_Router entry
    - In `cobol/output-router.cob` add `01 OR-BEL PIC X VALUE X"07"` to
      WORKING-STORAGE (the OSC terminator), declare `OR-CC-MODE` in the
      `LINKAGE SECTION`, and add the entry `ENTRY "OR-CURSOR-COLOR" USING
      OR-CC-MODE` that performs a new helper `OR-EMIT-CURSOR-COLOR` (placed after
      the last `ENTRY`, the helpers-last rule) and ends with
      `MOVE 0 TO RETURN-CODE` / `GOBACK`. The helper, gated by
      `IF UI-COLOR-SWITCH = "Y"`: for `OR-CC-MODE = 1` write the OSC-12 set
      `OR-ESC "]12;#00ff00" OR-BEL` with no advancing; else the OSC-112 reset
      `OR-ESC "]112" OR-BEL`. COBOL/ANSI note: this is an **OSC** sequence
      (`ESC ]`, terminated by BEL `0x07`), not a CSI `ESC [`; `#00ff00` matches the
      green theme's SGR 32 foreground. Add `01 OR-CC-MODE BINARY-LONG` to the
      Output_Router block of `cobol/copy/ui-args.cpy` (the caller mirror: 1 = set
      green, 0 = reset).
    - Extend `tests/cobol/test-output-router.cob`: with `UI-COLOR-SWITCH = "N"`
      assert `OR-CURSOR-COLOR` (mode 1 and mode 0) writes no `0x1B` byte; with
      `"Y"` assert mode 1 emits exactly `ESC]12;#00ff00` then BEL and mode 0 emits
      exactly `ESC]112` then BEL. Keep the final line
      `OUTPUT-ROUTER TESTS: all passed`, exit 0.
    - _Requirements: 7.1, 7.3_
    - Gate: `make test-output-router` -> last line `OUTPUT-ROUTER TESTS: all passed`, exit 0
    - Commit: `feat(m8c): OR-CURSOR-COLOR OSC-12/OSC-112 router entry`

  - [x] 4.2 Router cursor-colour property (Property 2)
    - Extend `tests/cobol/output-router-harness.cob` with the `OR-CURSOR-COLOR`
      verb (set the `EXTERNAL` UI-STATE Color_Switch, invoke with the given mode,
      emit the exact bytes), keeping its `build/output-router-harness` rule
      (linking only `output-router.cob` + `platform.cob` — no BLAS, no model).
    - **Property 2 (The cursor-colour escape is Color_Switch-gated)** — in
      `tests/python/test_m8b_router_props.py`: for any `OR-CURSOR-COLOR` request a
      colour-off run contains no `0x1B` byte; a colour-on run equals exactly the
      one sequence for that mode — `ESC]12;#00ff00`+BEL for mode 1, `ESC]112`+BEL
      for mode 0 — and nothing else. Tag `Feature: m8-ui-refinements, Property 2`.
      On success print `M8B-ROUTER-PROPS TESTS: all passed`, exit 0.
    - _Requirements: 7.2, 7.3 (Property 2)_
    - Gate: `make t T=tests/python/test_m8b_router_props.py` -> last line `M8B-ROUTER-PROPS TESTS: all passed`, exit 0
    - Commit: `test(m8c): cursor-colour Color_Switch-gating property`

  - [x] 4.3 Wire the cursor-colour set and reset into the TUI and teardown
    - In `cobol/tui.cob` `TU-QUERY-PROMPT`, immediately after the existing
      Block_Cursor select, add `MOVE 1 TO OR-CC-MODE` /
      `CALL "OR-CURSOR-COLOR" USING OR-CC-MODE` (idempotent per prompt; writes
      nothing with the Color_Switch off, R7.2, R7.3). In `cobol/cobotron.cob`
      `TEARDOWN-FULLSCREEN` add the reset into the ordered sequence after the
      Default_Cursor shape restore and before the final flush: `OR-SCROLL-RESET`
      -> `OR-ALT-LEAVE` -> `OR-CURSOR` (shape 0) -> `MOVE 0 TO OR-CC-MODE` /
      `CALL "OR-CURSOR-COLOR"` -> `OR-CLOSE` -> `PF-FLUSH` (R7.4). With the
      Color_Switch off every one of these writes nothing, so Plain_Mode parity is
      untouched. Note the accepted limitation in `docs/tui.md`: a terminal that
      ignores OSC 12 keeps its default cursor colour with no error (R7.6). This
      task edits two COBOL programs (`tui.cob`, `cobotron.cob`); build them one at
      a time (serial COBOL).
    - _Requirements: 7.2, 7.4, 7.6_
    - Gate: `make test-m8-args` -> last line `M8-ARGS TESTS: all passed`, exit 0
      (fast arg surface, no model; the on-screen set/reset is proven under a pty at
      the checkpoint by the new cursor-colour check, task 6.4).
    - Commit: `feat(m8c): set the green cursor at the prompt, reset it on teardown`

- [x] 5. Ctrl-C and the launcher

  - [x] 5.1 Make Ctrl-C quit via the `PF-RAW-MODE` `stty` string
    - In `cobol/platform.cob` change `PF-RAW-MODE`'s command from
      `CALL "SYSTEM" USING "stty raw -echo opost onlcr"` to
      `CALL "SYSTEM" USING "stty raw -echo opost onlcr isig quit undef susp undef"`.
      COBOL/terminal note (one line): `isig` re-enables the signal-generating
      characters `raw` cleared, so keyboard `^C` now delivers SIGINT (R6.1);
      `quit undef` disables `^\` so it cannot core-dump (R6.3); `susp undef`
      disables `^Z` so it cannot suspend onto a stranded alternate screen (R6.3);
      `raw -echo opost onlcr` still keep no-canonical no-echo input and the
      anti-staircase output post-processing (R6.5). This changes only
      terminal-driver flags on the one existing `stty` call: no new foreign call
      and no new `PF-` entry (R6.4). Update the `PF-RAW-MODE` line in
      `docs/wrappers.md` to the new command and its reason.
    - _Requirements: 6.1, 6.3, 6.4, 6.5_
    - Gate: `make test-platform` -> last line `PLATFORM TESTS: all passed`, exit 0
      (rebuilds `platform.o` and reruns the platform driver — real behaviour; the
      end-to-end Ctrl-C teardown needs the launcher and a pty and is proven at the
      checkpoint, task 6.5).
    - Commit: `feat(m8c): Ctrl-C quits — isig on, quit/susp undefined in raw mode`

  - [x] 5.2 Fix the launcher to pass the model paths and run from any directory
    - In `scripts/cobotron-tui.sh` replace the invocation
      `"$BIN" "$@" 2>"$COBOTRON_LOG"` (and drop the `COBOTRON_LOG` `/dev/null`
      default) with
      `"$BIN" --weights "$WEIGHTS" --tokenizer "$TOKENIZER" --theme green "$@"`,
      using the absolute `WEIGHTS`/`TOKENIZER` the script already resolves from
      `ROOT`, so the binary loads its model from any working directory (R8.1,
      R8.2, R8.5); keep `"$@"` so a user flag (e.g. a later `--theme amber`)
      overrides the injected one (R8.3); drop the `2>/dev/null` redirect so a
      startup failure surfaces (R8.4); keep the binary as a waited-on child (not
      `exec`) and the existing missing-model refusal (R8.6). Add the OSC-112 reset
      to the trap: `trap 'stty sane; printf "\033[r\033[?1049l\033[0 q\033]112\007"'
      EXIT INT TERM HUP` (scroll-reset, alt-leave, Default_Cursor, cursor-colour
      reset, R7.5) — the one permitted non-router escape holder, not scanned.
      Update `docs/cli.md` (the launcher now injects `--weights`/`--tokenizer`/
      `--theme green` and no longer swallows stderr) and `docs/tui.md` (Ctrl-C
      quits with the terminal restored through the trap). Extend
      `tests/integration/m8-launch-checks.sh` to assert the launcher passes
      `--weights`, `--tokenizer`, and `--theme green`, that the trap string
      contains `\033]112`, that the `/dev/null` redirect is gone, and that
      `bash -n scripts/cobotron-tui.sh` passes. Keep
      `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0.
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.5, 8.6, 7.5_
    - Gate: `make test-m8-launch-checks` -> last line `M8-LAUNCH-CHECKS TESTS: all passed`, exit 0
    - Commit: `fix(m8c): launcher passes model paths, forwards args, resets cursor`

- [x] 6. Screen model and pty checks (model + pty)

  - [x] 6.1 Extend the screen model to strip OSC and self-test it
    - In `tests/python/m8b_screen.py` extend `strip_escapes` to also remove an OSC
      sequence (`ESC ]` up to the terminating BEL `0x07` or `ST` `ESC \`) so the
      new cursor-colour bytes do not pollute content assertions, and make the grid
      feeder (`_handle_escape`) treat `ESC ]` as a consume-to-terminator no-op
      (OSC moves no cursor and changes no grid). Extend the screen-model self-test
      `tests/python/test_m8b_screenmodel.py` with a transcript containing an OSC-12
      and an OSC-112 sequence, asserting they are stripped and leave the grid and
      cursor unchanged. This task is pure Python (no COBOL build). Keep the final
      line `M8B-SCREENMODEL TESTS: all passed`, exit 0.
    - _Requirements: 10.5, 10.6 (the screen-model capability the cursor-colour and
      Ctrl-C checks depend on)_
    - Gate: `make test-m8b-screenmodel` -> last line `M8B-SCREENMODEL TESTS: all passed`, exit 0
    - Commit: `test(m8c): screen model strips OSC sequences`

  - [x] 6.2 Migrate the M8b pinned/scroll/panel pty drivers to the new geometry
    - In `tests/python/m8b_check_pinned_header.py` and `tests/python/m8b_pty.py`:
      change `read_logo_rows` to return **three** rows (drop the six-row
      padding/slice), loop the pinned-header assertions over rows `1..3`, and
      rebuild the pre-feature transcript with three rows;
      `logo_width`/`expected_left_pad` already compute from code-point (display)
      width, so the centering check keeps proving
      `pad == int((cols - display_width) / 2)` (R10.2). In
      `tests/python/m8b_check_scroll_region.py` change the expected DECSTBM top
      from 9 to 8 (`CB-HEADER-HEIGHT` 7 + 1), and in
      `tests/python/m8b_check_live_panel.py` change the expected panel row from 7
      to 6 (R5.5, R5.6, R10.1). These are model-loading pty checks, run at
      checkpoint cost. Prove-it-bites: show each updated assertion FAILS against a
      captured six-row / row-7-panel transcript and PASSES on the real M8c build.
      Keep the aggregate's pass line `M8B TESTS: all passed`, exit 0.
    - _Requirements: 10.1, 10.2, 5.5, 5.6_
    - Gate: `make test-m8b` -> last line `M8B TESTS: all passed`, exit 0
    - Commit: `test(m8c): M8b pty drivers for the three-row header geometry`

  - [x] 6.3 Finish the `/new` migration and strip the diagnostic asserts in `m8-tui.sh`
    - In `tests/integration/m8-tui.sh` (the M8a pty checkpoint, embedded Python):
      keep the `COBOTRON: count == 1` assertion but **delete** the
      `R18.10 /new cleared the screen (>=2 clears)` and
      `R18.10 /new reprinted the Logo (>=2 logos)` scrolling heuristics and update
      the stale `/new` comment to the pinned behaviour (R9.1, R9.2, R9.3); remove
      the `R18.1 status line present` (`b"tok/s"`), `R18.8 status line is compact
      tok/s only`, and `R18.8 stderr holds the Diagnostic_Stats` asserts (their
      targets are gone), keeping `R18.8/R19.4 no 'cobotron:' diagnostic text on the
      screen`; replace the hard-coded ASCII-logo needle `b"____   ___   ____"` for
      header presence with the Title_Line needle `b"COBOL inference engine"` plus
      the panel needles `b"prefill:"`/`b"decode:"`; and assert the new-line `USER:`
      label — `USER:` and the echoed input on the following line, both at column 0
      (R3.1, R10.1). Model-loading pty check, checkpoint cost. Prove-it-bites: show
      the new `USER:`-on-its-own-line assertion FAILS against a captured inline-echo
      transcript and PASSES on the M8c build. Keep the final line
      `M8-TUI TESTS: all passed`, exit 0.
    - _Requirements: 9.1, 9.2, 9.3, 10.1, 3.1_
    - Gate: `make test-m8-tui` -> last line `M8-TUI TESTS: all passed`, exit 0
    - Commit: `test(m8c): finish /new migration and drop the diagnostic asserts`

  - [x] 6.4 New cursor-colour pty check
    - Write `tests/python/m8c_check_cursor_colour.py` (reusing `ModelPty`) and its
      wrapper `tests/integration/m8c-cursor-colour.sh`: a colour-on run asserts the
      OSC-12 set `ESC]12;#00ff00` appears while running and the OSC-112 reset
      `ESC]112` appears on teardown before exit (R10.5); a `--no-color` run asserts
      the capture contains neither OSC-12 nor OSC-112 (and no `0x1B` at all, R10.6).
      Add a `test-m8c-cursor-colour` `.PHONY` (a `build/cobotron` prerequisite, a
      180 s watchdog, `M8C-CURSOR-COLOUR TESTS: all passed` on success).
      Model-loading pty check, checkpoint cost. Prove-it-bites: show the set/reset
      assertions FAIL against a build with the task-4.3 wiring reverted and PASS on
      the real build.
    - _Requirements: 10.5, 10.6_
    - Gate: `make test-m8c-cursor-colour` -> last line `M8C-CURSOR-COLOUR TESTS: all passed`, exit 0
    - Commit: `test(m8c): pty check for the green cursor set and reset`

  - [x] 6.5 New Ctrl-C pty check
    - Write `tests/python/m8c_check_ctrl_c.py` (reusing `ModelPty` and the `Screen`
      model, run **under the launcher**) and its wrapper
      `tests/integration/m8c-ctrl-c.sh`: wait for raw mode and at least one
      `COBOTRON:` answer token, send the INTR byte `0x03` on the pty master, wait
      for the launcher to exit, and assert the clean teardown — `ESC[?1049l` (main
      screen), `ESC[r` (scroll reset), `ESC[0 q` (Default_Cursor), `ESC]112`
      (cursor-colour reset), and cooked mode with echo on — and the **absence** of
      any GnuCOBOL abort text (`libcob:`/`abort`/`Aborted`) in the capture or the
      stderr file, proving the launcher-trap clean exit rather than a runtime abort
      (R10.3, R10.4, R6.2). Add a `test-m8c-ctrl-c` `.PHONY` (a `build/cobotron`
      prerequisite, a 180 s watchdog, `M8C-CTRL-C TESTS: all passed` on success).
      Model-loading pty check, checkpoint cost. Prove-it-bites: show the clean-exit
      assertions FAIL against a build with the task-5.1 `isig` change reverted (no
      SIGINT delivered / no clean teardown) and PASS on the real build.
    - _Requirements: 10.3, 10.4, 6.2_
    - Gate: `make test-m8c-ctrl-c` -> last line `M8C-CTRL-C TESTS: all passed`, exit 0
    - Commit: `test(m8c): pty check for the Ctrl-C clean launcher teardown`

- [x] 7. Checkpoint - the M8c aggregate gate at the full property profile
  - Add the aggregate `test-m8c` `.PHONY` (the M8c_Gate) that runs, collecting
    failures and failing if any one fails: the updated M8b pty checks
    (`test-m8b-pinned-header`, `-live-panel`, `-scroll-region`, `-teardown`,
    `-launcher-kill`, `-no-colour`), the new `test-m8c-cursor-colour` and
    `test-m8c-ctrl-c`, the updated `test-m8-tui`, the router-invariant scan
    (`test-m8b-router-scan`, proving every escape byte is still only in
    `cobol/output-router.cob` — the new OSC bytes included — and the launcher is
    not scanned, R10.7), the FFI audit (`test-ffi-audit`, proving the `stty`-string
    edit added no foreign call and no `PF-` entry, R10.7), the layout and router
    property tests at `COBOTRON_PBT=full` (Properties 1 and 2), and the Plain_Mode
    byte-parity check (`test-m8-byte-parity`, Property 3 / R10.8). On success it
    prints `M8C TESTS: all passed`. Run `make test-m8c` at the full profile and
    show the last lines and exit code. Ensure all checks pass; ask the user if
    questions arise.
  - _Requirements: 10.7, 10.8 (Properties 1, 2, 3)_
  - Gate: `make test-m8c` -> last line `M8C TESTS: all passed`, exit 0

- [x] 8. Final gate - M8c milestone (earlier suites, docs, and the commit)
  - Run the full M8c gate `make test-m8c` (full profile) and, because
    `cobol/cobotron.cob` (an M6 runtime file) and `cobol/platform.cob` (an M2
    wrapper) changed, also run `make test-m6` and `make test-platform`, and run
    the M8a `make test-m8` and the M8b `make test-m8b` to confirm the streaming
    TUI and the full-screen app are intact; the M1, M3-M5 suites touched no files
    M8c changed, so `make test` is optional here. Show the last lines and exit code
    of each. Confirm `docs/tui.md`, `docs/cli.md`, and `docs/wrappers.md` describe
    the M8c banner/labels/clean-screen/cursor/Ctrl-C and the launcher flags (the
    documentation-in-the-same-task rule already applied in tasks 3.2, 4.3, 5.1,
    5.2). Commit the milestone with a conventional-commit message (for example
    `feat(m8c): UI refinements — new banner, clean screen, green cursor, Ctrl-C`),
    committing the changed `cobol/*.cob`, `cobol/copy/banner.cpy`,
    `cobol/copy/ui-args.cpy`, `tests/cobol/*`, `tests/python/*`,
    `tests/integration/*`, `scripts/cobotron-tui.sh`, the `docs/*` edits, the
    `Makefile` edits, and the spec documents. Do **not** commit `models/`,
    `build/`, or `.venv/`.
  - Ensure the gate passes; ask the user if questions arise.
  - _Requirements: 10.7, 10.8 (and end-to-end verification of all earlier M8c requirements)_
  - Gate: `make test-m8c` -> last line `M8C TESTS: all passed`, exit 0

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional, so no sub-task is marked optional (`*`) — this matches the
  committed M1-M8b `tasks.md`. Every leaf task's gate is a real `make` command
  whose printed line proves behaviour, never a clean compile.
- Fast per task, slow at the checkpoint and the gate. The pure logic (the
  display-column centering, the cursor-colour gating) is gated per task by
  sub-second COBOL drivers and fast-profile property tests
  (`COBOTRON_PBT=fast`, ~50 examples). The model/pty integration checks (tasks
  6.2-6.5) and the full property profiles run only at the checkpoint (task 7) and
  the final gate (task 8) — per the "model runs only at the gate" rule.
- Several `cobol/cobotron.cob` / `cobol/tui.cob` edits (tasks 2.2, 3.2, 4.3) are
  interactive full-screen behaviour whose only true proof needs a pty or a model
  run. Per the steering, those checks belong at the checkpoint, so these tasks
  take the fast arg-surface gate (`make test-m8-args`, which rebuilds and relinks
  the binary with no model load) and their behavioural proof is the clearly named
  checkpoint pty check. This is the same deferral the M8a/M8b wiring tasks use,
  stated here so it is not mistaken for a weak gate.
- COBOL builds one at a time: two concurrent `make` runs corrupt each other (seen
  in M3), so every COBOL-building task is its own wave. Tasks 1.1, 2.1, 3.1, 4.1
  (and the harness rebuilds in 1.2 and 4.2) and the two-program task 4.3 build
  COBOL and cannot be parallelised; task 5.1 is COBOL; task 5.2 is shell; task 6.1
  is pure Python (no COBOL build); tasks 6.2-6.5 run the already-built binary under
  a pty. The dependency graph is therefore strictly linear, matching M8a/M8b — the
  only pure-Python, no-build task (6.1) is kept in its own wave so the first pty
  gate does the one-time relink of `build/cobotron` serially before the pty checks
  run.
- Make dependencies do the fast rebuild: each object
  (`build/obj/output-router.o`, `tui.o`) lists its copybooks as prerequisites, so
  the `banner.cpy` and `ui-args.cpy` edits recompile only their dependents and a
  single `.cob` edit relinks only `build/cobotron` and the drivers that include it.
- Property 1 is a `TU-HEADER` concern (driven by `tui-layout-harness`), Property 2
  an Output_Router concern (driven by `output-router-harness`), and Property 3 the
  existing M8a Plain_Mode byte-parity check (`test-m8-byte-parity`), re-run
  unchanged as the M8c regression guard — each harness links only the module it
  tests, the design's harness-isolation rule.
- `docs/tui.md` (tasks 3.2, 4.3, 5.2), `docs/cli.md` (task 5.2), and
  `docs/wrappers.md` (task 5.1) are the documentation updated in the same tasks
  that change behaviour. The steering (`structure.md`/`tech.md`) is not changed by
  M8c; the M8b edits already describe the full-screen app and the router entries.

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
    { "id": 6, "tasks": ["4.1"] },
    { "id": 7, "tasks": ["4.2"] },
    { "id": 8, "tasks": ["4.3"] },
    { "id": 9, "tasks": ["5.1"] },
    { "id": 10, "tasks": ["5.2"] },
    { "id": 11, "tasks": ["6.1"] },
    { "id": 12, "tasks": ["6.2"] },
    { "id": 13, "tasks": ["6.3"] },
    { "id": 14, "tasks": ["6.4"] },
    { "id": 15, "tasks": ["6.5"] }
  ]
}
```
