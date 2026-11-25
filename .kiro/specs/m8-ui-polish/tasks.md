# Implementation Plan: M8d UI polish

## Overview

Convert the feature design into a series of prompts for a code-generation LLM that
will implement each step with incremental progress. Make sure that each prompt
builds on the previous prompts, and ends with wiring things together. There
should be no hanging or orphaned code that isn't integrated into a previous step.
Focus ONLY on tasks that involve writing, modifying, or testing code.

M8d is a small polish pass layered on the real M8a code (spec `m8-streaming-tui`),
M8b code (spec `m8-full-screen`), and M8c code (spec `m8-ui-refinements`); it
rewrites no module and adds no component. The plan follows the design's
"fix the earliest stage first" order so `make` stays green after every task (the
maintainer commits per task, so there are no red commits and there is no
"run every task" step):

1. widen the Output_Router write buffer first, because an ~298-byte logo row
   cannot be written through today's 256-byte `OR-TEXT` (task 1.1);
2. then land the eight-row logo and the whole recomputed header geometry in one
   task, because the pinned-header / layout / scroll-region pty checks assert the
   **whole** header and would go red if the rows and constants moved piecemeal
   (task 1.2);
3. then the echoed-prompt intensity change on its own (task 2.1);
4. then the two conversation gap lines on their own (task 2.2);
5. then wire the M8d make targets and require the whole gate green (task 3.1).

The implementation language is **GnuCOBOL** for every runtime module, copybook,
and COBOL unit driver; **shell** for the integration wrappers; **Python 3.12 +
hypothesis** for the property tests and the pty drivers only. No C is written or
added — M8d introduces **no new foreign call** (the FFI audit
`tests/python/test_ffi_audit.py` enforces this) and **no new Output_Router entry**
(every escape still lives only in `cobol/output-router.cob`; the router-invariant
scan `tests/python/test_m8b_router_scan.py` enforces this). Every M8d styled byte
stays under the `UI-COLOR-SWITCH = "Y"` branch of the Output_Router, so Plain_Mode
and `--no-color` keep the M8a byte-parity, zero-escape contract exactly
(`tests/integration/m8-byte-parity.sh`, `tests/python/m8b_check_no_colour.py`).

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`, exit 0". The task is done only after the gate has run and its last
  lines and exit code are shown. A clean compile is never a gate.
- Every gate is a `make` command. COBOL is built **one program at a time**: two
  concurrent `make` runs corrupt each other (seen in M3), so every
  COBOL-building task is its own wave in the dependency graph. Make targets carry
  real dependencies: a changed `.cob` recompiles only its object and relinks only
  the binaries that include it; a changed copybook recompiles only its dependents.
- If a task changes a behaviour a test currently asserts, the matching test update
  rides in the **same** task.
- Documentation is updated in the same task that changes behaviour (`docs/tui.md`
  for the logo/labels/spacing).
- COBOL feature notes are written for a maintainer who does not read COBOL: the
  non-obvious M8d points (the two `OR-TEXT` declarations bound at call time, the
  UTF-8 non-continuation-byte display-width scan, the `X"0A"` content-vs-escape
  distinction) are flagged inline in one line where they first appear.

## Tasks

- [x] 1. Logo write buffer and the eight-row header geometry

  - [x] 1.1 Widen `OR-TEXT` to `PIC X(320)` in both the caller mirror and the router LINKAGE
    - The new logo's widest row is ~298 bytes, larger than today's
      `01 OR-TEXT PIC X(256)`. `OR-TEXT` exists in **two** declarations that COBOL
      binds together at call time: the caller mirror
      `01 OR-TEXT PIC X(256)` in `cobol/copy/ui-args.cpy` (the real backing
      storage the TUI owns and passes `BY REFERENCE`) and the callee view
      `01 OR-TEXT PIC X(256)` in the `LINKAGE SECTION` of
      `cobol/output-router.cob`. An `ENTRY ... USING` parameter is bound to the
      caller's storage, so `OR-WRITE`'s `DISPLAY OR-TEXT(1:OR-LEN)` reads the
      caller's bytes; if only **one** side were widened, a row with `OR-LEN ≈ 298`
      would read past the shorter storage — a buffer overrun. COBOL note: these
      two must always move together. Change **both** to `PIC X(320)` in this one
      task (320 ≥ 298 holds the widest row whole, with margin and a tidy width).
      `OR-LEN` is `BINARY-LONG` and already holds values above 256, so nothing
      about `OR-LEN` changes, and `(1:OR-LEN)` is valid for any `OR-LEN ≤ 320`.
      Because `cobol/tui.cob` and `cobol/cobotron.cob` both COPY `ui-args.cpy`,
      their `OR-TEXT` widens automatically; no other edit is needed. No behaviour
      changes, so every current test stays green.
    - COBOL builds: this recompiles `output-router.o` (and relinks the drivers and
      `build/cobotron` that include the copybook). Build serially.
    - _Requirements: 1.4, 7.2_
    - _Design: "R1 — The eight-row block-character logo" → "Router write buffer must grow in lockstep (R1.4)"; Data Models; Files-and-entry-points table_
    - Gate: `make test-output-router` -> last line `OUTPUT-ROUTER TESTS: all passed`, exit 0
      (rebuilds `output-router.o` and reruns the router driver — real behaviour,
      proving the wider buffer compiles and the router is unchanged; the FFI audit
      and router-invariant scan are unaffected and run at the gate in task 3.1).
    - Commit: `refactor(m8d): widen OR-TEXT to PIC X(320) for the eight-row logo`

  - [x] 1.2 Land the eight-row logo, display-column centering, and the recomputed geometry
    - This task is deliberately bigger: the logo, the geometry constants, and the
      pinned-header / layout / scroll-region checks are interdependent and must
      land **together**, because those pty checks assert the whole header; a
      partial change would be a red commit. Edit:
      - `cobol/copy/banner.cpy`: replace the three `PIC X(192)` `BN-LOGO` `FILLER`
        rows with **eight** `PIC X(320)` `FILLER` rows holding the maintainer's
        supplied eight-row block art (a mix of 3-byte UTF-8 glyphs `█` U+2588 and
        `░` U+2591, lead byte `0xE2`, and 1-byte ASCII spaces `0x20`; widest row
        ~298 bytes), and change `BN-LOGO-ROWS REDEFINES BN-LOGO` to
        `PIC X(320) OCCURS 8 TIMES`. `BN-TITLE`, `BN-MODEL`, `BN-RULE` are
        unchanged. Update the copybook comment to **eight** `PIC X(320)` rows and
        keep the storage rule: `FUNCTION TRIM (BN-LOGO-ROWS(i) TRAILING)` drops the
        padding and leaves the art bytes exactly; the trimmed length mixes 3-byte
        and 1-byte cells, so the width computation never divides by 3.
      - `cobol/tui.cob`: change the `TU-COMPUTE-LEFTPAD` outer scan from
        `UNTIL TU-IDX > 3` to `UNTIL TU-IDX > 8` (the inner non-continuation-byte
        display-column scan is unchanged), widen `TU-TRIM` from `PIC X(192)` to
        `PIC X(320)`, change the `TU-HEADER` logo loop from `UNTIL TU-IDX > 3` to
        `UNTIL TU-IDX > 8`, and move the header row constants:
        `TU-TITLE-ROW` 4→10, `TU-MODEL-ROW` 5→11, `TU-PANEL-ROW` 6→12,
        `TU-SEP-ROW` 7→13. The CUP column stays `TU-LEFTPAD + 1` (a display-column
        count) and the `OR-LEN` handed to `OR-WRITE` stays the trimmed row's
        **byte** length — the one R4 trap; do not conflate them. The clamp
        `TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2`, zero when
        `TU-LOGO-WIDTH >= UI-COLS`, is unchanged.
      - `cobol/cobotron.cob`: move the full-screen geometry constants to match the
        eight-row logo plus the Logo_Gap_Line and Panel_Gap_Line:
        `CB-LOGO-LINES` 3→8, `CB-HEADER-HEIGHT` 7→14, `CB-PANEL-ROW` 6→12,
        `CB-SCROLL-TOP` 8→15, updating each one-line comment to cite the eight-row
        logo and the two pinned blank rows. The startup, `/new`, and resize paths
        already compute the DECSTBM top from `CB-HEADER-HEIGHT` (`OR-TOP =
        CB-HEADER-HEIGHT + 1`, now 15; guard `UI-ROWS > CB-HEADER-HEIGHT`) and home
        into `CB-SCROLL-TOP` (now 15), so the conversation never writes rows 1–14
        and the per-token panel rewrite still targets `CB-PANEL-ROW`/`TU-PANEL-ROW`
        (now 12), above the region — the pinned-header invariant holds with the
        boundary moved to 15. No new field is added (the geometry stays
        compile-time constants, the M8b/M8c decision). `CB-SCROLL-TOP` (15) must
        equal `CB-HEADER-HEIGHT + 1` (15).
    - The two pinned gap rows are **blank by row numbering**, not by any write:
      the alternate screen is cleared once (`OR-CLEAR`), `TU-HEADER` positions by
      absolute `OR-CURSOR-POS` and draws nothing on row 9 (Logo_Gap_Line, between
      the logo and the Title_Line) or row 14 (Panel_Gap_Line, after the separator),
      so they stay blank with no new `DISPLAY` and no new escape (R2, R4).
    - Test updates that ride in this task (the geometry they assert changes here):
      - `tests/cobol/test-tui.cob`: with `UI-COLOR-SWITCH = "N"` and a known
        `UI-COLS`, assert `TU-HEADER` writes exactly **eight** logo rows, each with
        left pad `int((UI-COLS - display_width) / 2)` (display_width = the
        non-continuation-byte count of the longest trimmed row), that the
        Title_Line `COBOTRON  -  COBOL inference engine` and Model_Line
        `Llama 3.2 1B Instruct` render left-aligned between the logo and the panel,
        and that nothing contains a `0x1B` byte.
      - `tests/cobol/tui-layout-harness.cob` + `tests/python/test_m8b_layout_props.py`
        (Property 1): parse **eight** logo-row CUP columns (`1 <= row <= 8`,
        `len(pads) == 8`), read the eight `BN-LOGO` rows from `banner.cpy` in the
        Python reference (its `logo_width()` already counts code points), and keep
        Property 2 (scroll bounds) parameterised at `Header_Height = 14`
        (`ESC[{h+1};{r}r` iff `r >= h + 1`). Tag
        `Feature: m8-ui-polish, Property 1` / `Property 2`. Prove-it-bites: show
        the centering assertion FAILS against a byte-width (×3) measurement and
        PASSES on the display-column build.
      - `tests/python/m8b_check_pinned_header.py` + `tests/python/m8b_pty.py`:
        `read_logo_rows` returns eight rows; loop the pinned assertions over rows
        `1..8`; assert the Logo_Gap_Line (row 9) and Panel_Gap_Line (row 14) are
        blank and byte-identical across two answers; keep
        `pad == int((cols - logo_width) / 2)` with the eight-row display width.
      - `tests/python/m8b_check_scroll_region.py`: `HEADER_HEIGHT` 7→14,
        `SCROLL_TOP` 8→15; assert the DECSTBM set is `ESC[15;{rows}r` and the
        pinned rows 1..14 carry no conversation text.
      - `tests/python/m8b_check_live_panel.py`: expected panel row 6→12.
      Prove-it-bites for the pty checks: each updated assertion FAILS against a
      captured three-row / row-7-panel / top-8 transcript and PASSES on the real
      M8d build.
    - Update `docs/tui.md`: the header is now the eight-row logo, a blank line, the
      title, the model line, the live panel, the separator rule, and a blank line,
      above a scroll region starting at row 15.
    - COBOL builds: `banner.cpy` recompiles `tui.o`; the `tui.cob` and
      `cobotron.cob` edits relink `build/cobotron` and the layout harness. Build
      one program at a time (serial COBOL).
    - _Requirements: 1.1, 1.2, 1.3, 1.5, 1.6, 1.7, 1.8, 1.9, 2.1, 2.2, 2.3, 4.1, 4.2, 4.3, 6.1, 6.2, 6.3, 6.4, 6.5, 6.6, 8.1, 8.2, 8.3, 8.4 (Properties 1, 2)_
    - _Design: "R1 — The eight-row block-character logo"; "R6 / R2 / R4 — Header geometry and the two pinned gap rows"; Correctness Properties 1 and 2_
    - Gate: `make test-m8b` -> last line `M8B TESTS: all passed`, exit 0
      (the aggregate runs the migrated pinned-header, live-panel, scroll-region,
      teardown, launcher-kill, and no-colour pty checks — the whole header); then
      `make t T=tests/python/test_m8b_layout_props.py` -> last line
      `M8B-LAYOUT-PROPS TESTS: all passed`, exit 0 (Properties 1 and 2 fast).
    - Commit: `feat(m8d): eight-row logo and recomputed pinned-header geometry`

- [ ] 2. Echoed-prompt intensity and conversation spacing

  - [x] 2.1 Render the echoed prompt at the answer's Normal intensity
    - In `cobol/tui.cob` add `01 TU-ECHO-INTENSITY BINARY-LONG VALUE 2` with a
      comment that it is the Normal intensity the echoed-prompt run opens at and
      **must stay equal to `CB-ANSWER-INTENSITY` in `cobol/cobotron.cob`** so the
      echo and the streamed answer always match (the two programs have separate
      WORKING-STORAGE, so the value is duplicated and documented to move together).
      Split `TU-QUERY-PROMPT`'s single Bright run into a **closed Bright label
      run** then an **open Normal echo run**: `OR-OPEN` at Intensity 3 →
      `DISPLAY TU-PROMPT` (`USER:`, Bright) → `OR-CLOSE` (close the label run) →
      `DISPLAY TU-LF` (one `X"0A"`; COBOL note: a content byte, not an escape, so
      the router invariant is untouched) → `OR-CURSOR` shape 1 (Block_Cursor,
      unchanged) → `OR-CURSOR-COLOR` mode 1 (green OSC-12, unchanged) →
      `MOVE TU-ECHO-INTENSITY TO OR-INTENSITY` / `OR-OPEN` (open a Normal run and
      leave it open). `READ-QUERY` in `cobol/cobotron.cob` is unchanged in
      structure: its existing `CALL "OR-CLOSE"` after the `ACCEPT` now closes the
      **Normal** echo run. Result: `USER:` and `COBOTRON:` stay Bright (SGR 1), the
      echoed query text and the answer share one Normal intensity (SGR 22). The
      Streamer (`cobol/streamer.cob`) is **not** touched (R3 is a `TU-QUERY-PROMPT`
      styling change only). With `UI-COLOR-SWITCH` off, `OR-OPEN`/`OR-CLOSE` write
      nothing, so the echo carries no escape and the split is invisible in
      Plain_Mode (R3.5).
    - Test updates that ride in this task:
      - `tests/cobol/test-tui.cob`: with `UI-COLOR-SWITCH = "Y"` assert
        `TU-QUERY-PROMPT` wraps `USER:` in the Bright SGR (`1;…`), then closes it,
        then opens a Normal SGR (`22;…`) that is left open for the echo; with
        colour off assert no `0x1B` byte and that `USER:` is still followed by a
        `0x0A`.
      - Create the renamed prompt-intensity pty driver
        `tests/python/m8d_check_prompt_intensity.py` (reusing `ModelPty` and the
        `Screen` model) and its wrapper `tests/integration/m8d-prompt-intensity.sh`
        (success banner `M8D-PROMPT-INTENSITY TESTS: all passed`, exit 0): a
        colour-on run asserts the `USER:` and `COBOTRON:` labels are in the Bright
        SGR (Intensity 3, `1;<fg>`) and the echoed query text is in the **same**
        Normal SGR (Intensity 2, SGR 22) as the answer; prove-it-bites: the echo
        assertion FAILS on a pre-feature transcript where the echo is Bright. This
        driver/wrapper is created here but its `make` target is wired in task 3.1,
        so its behavioural proof runs at the gate (the established M8 deferral);
        this task's green gate is the COBOL-level `test-tui`.
    - Update `docs/tui.md`: only the two labels are bright; the typed prompt and
      the answer share one Normal intensity.
    - COBOL builds: relinks `build/cobotron` and the TUI driver. Serial COBOL.
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 3.5, 8.5, 7.2, 7.5_
    - _Design: "R3 — Render the echoed prompt at the same intensity as the answer (Normal)"; Integration/pty checks (R8.5)_
    - Gate: `make test-tui` -> last line `TUI TESTS: all passed`, exit 0
    - Commit: `feat(m8d): echoed prompt at the answer's Normal intensity`

  - [x] 2.2 Add the two conversation gap lines
    - In `cobol/cobotron.cob` add two `DISPLAY CB-NL WITH NO ADVANCING` sites, each
      guarded by `IF UI-MODE = "T"` (COBOL note: `CB-NL` is one `X"0A"`, content not
      an escape, so the router invariant is untouched):
      - one at the **top** of `GENERATE-ANSWER`'s TUI branch, before the existing
        `CALL "TU-ANSWER-LABEL"`, so one blank Conversation_Gap_Line sits after the
        echoed query and before the Answer_Label (R5.1);
      - one **appended** to the answer-complete TUI tail, so the tail becomes
        `OR-CLOSE` → `DISPLAY CB-NL` (end the answer's line, as in M8c) →
        `DISPLAY CB-NL` (the Conversation_Gap_Line before the next prompt, R5.2).
      Both gaps are ordinary scroll-region content emitted by the main program, so
      they scroll with the conversation (R5.3, R5.4). The Streamer
      (`cobol/streamer.cob`) is **not** touched — the gaps are emitted around its
      answer bytes, so its UTF-8 holdover and word-wrap state are unchanged and the
      answer wraps at exactly the same columns. Both sites are inside
      `IF UI-MODE = "T"`, so Plain_Mode stdout stays byte-for-byte the decoded
      answer with nothing added (R7.4).
    - Test update that rides in this task:
      `tests/python/m8b_check_scroll_region.py` also asserts that each blank
      Conversation_Gap_Line lands only on a scroll-region row (15..rows) and never
      on a pinned-header row; prove-it-bites against a capture with no gap lines.
    - Update `docs/tui.md`: one blank line follows each prompt and each answer.
    - COBOL builds: relinks `build/cobotron`. Serial COBOL.
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 7.4_
    - _Design: "R5 — A blank line after each prompt and each answer"_
    - Gate: `make test-m8b-scroll-region` -> last line `M8B-SCROLL-REGION TESTS: all passed`, exit 0
      (the pty check now also proves the gap rows land inside the scroll region);
      Plain_Mode parity is proven unchanged by `test-m8-byte-parity` at the gate.
    - Commit: `feat(m8d): blank line after each prompt and each answer`

- [x] 3. Wire the M8d make targets and require the whole gate green

  - [x] 3.1 Add the prompt-intensity wrapper target and the `test-m8d` aggregate gate
    - In the `Makefile`: add `test-m8d-prompt-intensity` as a `.PHONY` target with
      `build/cobotron` as a real prerequisite and a 180 s watchdog, wrapping
      `tests/integration/m8d-prompt-intensity.sh` (the driver/wrapper created in
      task 2.1), printing `M8D-PROMPT-INTENSITY TESTS: all passed` on success. Then
      add the aggregate **`test-m8d`** (the M8d_Gate): build `build/cobotron` once,
      then run one at a time (never a parallel COBOL build) and collect failures:
      the migrated M8b pty checks (`test-m8b-pinned-header`, `test-m8b-live-panel`,
      `test-m8b-scroll-region`, `test-m8b-teardown`, `test-m8b-launcher-kill`,
      `test-m8b-no-colour`), the M8c pty checks (`test-m8c-cursor-colour`,
      `test-m8c-ctrl-c`), the migrated M8a TUI check (`test-m8-tui`), the new
      `test-m8d-prompt-intensity`, the router-invariant scan
      (`test-m8b-router-scan`, proving every escape byte is still only in
      `cobol/output-router.cob` and the launcher is not scanned, R7.6), the FFI
      audit (`test-ffi-audit`, proving M8d added no foreign call and no `PF-`/`BL-`
      entry, R7.7), the layout and router property tests at `COBOTRON_PBT=full`
      (Properties 1, 2), and the Plain_Mode byte-parity check
      (`test-m8-byte-parity`, Property 3). It prints `M8D TESTS: all passed` only
      when every one passes and `M8D TESTS: FAILED:<list>` with exit 1 otherwise.
      Add both target names to the `.PHONY` list.
    - Run `make test-m8d` at the full profile and show the last lines and exit code.
      Ensure every check passes; ask the user if questions arise.
    - _Requirements: 8.7, 8.8 (and end-to-end verification of all earlier M8d requirements, Properties 1, 2, 3)_
    - _Design: "Make targets (R8.7, R8.8)"; Testing Strategy_
    - Gate: `make test-m8d` -> last line `M8D TESTS: all passed`, exit 0
    - Commit: `feat(m8d): UI polish — eight-row logo, header gaps, Normal echo, gate`

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional, so no sub-task is marked optional (`*`) — this matches the
  committed M1–M8c `tasks.md`. Every leaf task's gate is a real `make` command
  whose printed line proves behaviour, never a clean compile.
- `OR-TEXT` is widened **first** (task 1.1) and in **one** task touching both
  `cobol/copy/ui-args.cpy` and the `cobol/output-router.cob` `LINKAGE SECTION`
  together: a half-widened `OR-TEXT` is a buffer overrun when `OR-WRITE` emits a
  ~298-byte logo row, so the two declarations are never split across commits.
- The eight-row logo and the whole geometry recompute land **together** (task 1.2)
  because the pinned-header / layout / scroll-region pty checks assert the entire
  header; splitting the rows and constants across commits would be a red commit.
  The two pinned gap rows (R2/R4) are blank purely by the row numbering, so they
  need no separate task and no new escape.
- Fast per task where possible, slow only where the behaviour is inherently a pty
  render. The pure logic (display-column centering, scroll bounds) is proven by
  the fast layout property at task cost; the whole-header and gap-row placement are
  proven by pty checks, which are checkpoint/gate cost — the same deferral the
  M8a/M8b/M8c wiring tasks use, stated here so it is not mistaken for a weak gate.
- No new foreign call, no new Output_Router entry, Plain_Mode byte parity: every
  M8d change is either a wider `PIC`, a row-number move, a reused `OR-OPEN` at
  Intensity 2, or a `DISPLAY CB-NL` under `IF UI-MODE = "T"`. The router-invariant
  scan (`tests/python/test_m8b_router_scan.py`), the FFI audit
  (`tests/python/test_ffi_audit.py`), the byte-parity check
  (`tests/integration/m8-byte-parity.sh`), and the no-colour check
  (`tests/python/m8b_check_no_colour.py`) run at the gate (task 3.1) and prove
  these invariants still hold.
- COBOL builds one at a time: tasks 1.1, 1.2, 2.1, 2.2 build COBOL and cannot be
  parallelised; task 3.1 is Makefile-only. The dependency graph is therefore
  strictly linear.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["3.1"] }
  ]
}
```
