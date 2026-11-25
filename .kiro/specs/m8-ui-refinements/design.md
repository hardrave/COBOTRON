# Design Document

## Overview

M8c is a polish pass over the full-screen green-screen TUI shipped by M8a (spec
`m8-streaming-tui`) and M8b (spec `m8-full-screen`). It changes no model math and adds no
new OS interaction. Every change lands in the real M8a/M8b components already in the tree:
the main program `cobol/cobotron.cob` (program-id `COBOTRON`, prefix `CB-`), the TUI
`cobol/tui.cob` (`TUI`, `TU-`), the Output_Router `cobol/output-router.cob`
(`OUTPUT-ROUTER`, `OR-`), the Platform_Wrapper `cobol/platform.cob` (`PLATFORM`, `PF-`),
the banner copybook `cobol/copy/banner.cpy`, the launcher `scripts/cobotron-tui.sh`, and
the M8a/M8b pty test drivers.

The work is nine themes, one per requirement:

- **R1** strip the screen clutter: the per-step load lines, the after-answer tok/s status
  line, the between-turn `====` rule, and the `cobotron:` diagnostic block all go, from
  both stdout and stderr. Only `--trace-ids` bare ids stay on stderr.
- **R2** keep `--trace-ids` exactly as it is.
- **R3** both speaker labels on their own line, content below at the same start column.
- **R4** a new three-row block-character banner stored with wider fields, centered by
  **display columns** not bytes.
- **R5** restore the Title_Line and Model_Line under the logo and recompute the header
  geometry from the new three-row logo.
- **R6** make Ctrl-C quit: leave `ISIG` on in `PF-RAW-MODE`, neutralise `^\` and `^Z`.
- **R7** colour the cursor green with a new OSC-12/OSC-112 Output_Router entry.
- **R8** fix the launcher so it passes the model paths and runs from any directory.
- **R9/R10** finish the M8a `/new` pty-test migration and update the test suite to the new
  screen and behaviour.

### Hard invariants carried from M8a/M8b (re-stated, non-negotiable)

- **Router-only escapes.** Every ANSI escape byte is written only inside
  `cobol/output-router.cob`. The new cursor-colour sequence is a new entry *inside that
  program*. The one permitted non-router holder stays the Launcher exit trap in
  `scripts/cobotron-tui.sh`, which the router-invariant scan
  (`tests/python/test_m8b_router_scan.py`) does not scan.
- **No new foreign call, no new wrapper entry.** The Ctrl-C change is two extra tokens on
  the existing `stty` string the `PF-RAW-MODE` entry already runs through the COBOL
  `SYSTEM` built-in; the cursor-colour escape is a `DISPLAY` inside the router; the launcher
  change is shell only. The FFI audit (`tests/python/test_ffi_audit.py`) stays green and no
  `PF-`/`BL-` entry is added.
- **Plain_Mode / `--no-color` byte parity and zero-escape.** Every M8c escape (the banner
  SGR, the cursor colour) is gated by the same `UI-COLOR-SWITCH = "Y"` branch the other
  `OR-` emitters use, so a piped or `--no-color` run writes zero escape bytes and standard
  output stays byte-identical to the documented plain baseline (M8a Property 2).

### Grounding (read from the real sources)

- `cobol/copy/banner.cpy` today stores the logo as six `PIC X(64)` `FILLER` rows under
  `01 BN-LOGO`, re-exposed as `01 BN-LOGO-ROWS ... PIC X(64) OCCURS 6`, with
  `BN-TITLE VALUE "COBOTRON  -  COBOL inference core"`, `BN-MODEL VALUE "Llama 3.2 1B
  Instruct"`, and `BN-RULE VALUE ALL "="`.
- `cobol/tui.cob` centers the logo in `TU-COMPUTE-LEFTPAD`: it scans the six rows for the
  longest **trimmed byte length** into `TU-LOGO-WIDTH` and sets
  `TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2`, clamped to 0. `TU-HEADER` loops
  `TU-IDX` 1..6 writing each row at `OR-CURSOR-POS (TU-IDX, TU-LEFTPAD + 1)`, then renders
  the panel on `TU-PANEL-ROW VALUE 7` (`TU-EMIT-PANEL`) and the separator on
  `TU-SEP-ROW VALUE 8` (`TU-EMIT-SEPARATOR`). `TU-QUERY-PROMPT` writes `TU-PROMPT PIC X(6)
  VALUE "USER: "` with the Bright run left open and selects the Block_Cursor;
  `TU-ANSWER-LABEL` writes `TU-LABEL VALUE "COBOTRON:"` with a trailing newline;
  `TU-STATUS`/`TU-EMIT-DECODE-STAT` renders the compact `tok/s` line;
  `TU-LOADING-STEP` and `TU-PREFILL` render the load and prefill lines.
- `cobol/cobotron.cob` holds the full-screen geometry constants
  `CB-LOGO-LINES VALUE 6`, `CB-HEADER-HEIGHT VALUE 8`, `CB-PANEL-ROW VALUE 7`,
  `CB-SCROLL-TOP VALUE 9`; the startup sequence in `VALID-PARSE` (`OR-ALT-ENTER` →
  `OR-CLEAR` → `TU-HEADER` → `OR-SCROLL-REGION` → `OR-CURSOR-POS`); the load-step timing
  helpers `START-LOAD-STEP`/`FINISH-LOAD-STEP` (the latter calls `TU-LOADING-STEP`);
  `RUN-REPL` (calls `TU-RULE` after each answer); `READ-QUERY` (the `/new` branch);
  `GENERATE-ANSWER` (calls `TU-PREFILL`, then after the answer `OR-CLOSE` + `DISPLAY CB-NL`
  + `SHOW-STATUS` + `REPORT-STATS`); `SHOW-STATUS` (calls `TU-STATUS`); `REPORT-STATS`
  (four `cobotron:` stderr lines); `EMIT-TOKEN` (the `--trace-ids` write via `CB-HAS-TRACE`);
  `FINISH-OUTPUT`/`TEARDOWN-FULLSCREEN` (the exit paths); and `CB-CURSOR-DEFAULT VALUE 0`.
- `cobol/output-router.cob` holds the one escape byte `OR-ESC PIC X VALUE X"1B"` and the
  `OR-EMIT-*` helpers, each gated by `IF UI-COLOR-SWITCH = "Y"`. Entries today:
  `OR-OPEN`, `OR-CLOSE`, `OR-WRITE`, `OR-CURSOR`, `OR-CLEAR`, `OR-ALT-ENTER`,
  `OR-ALT-LEAVE`, `OR-SCROLL-REGION`, `OR-SCROLL-RESET`, `OR-CURSOR-POS`,
  `OR-CURSOR-SAVE`, `OR-CURSOR-RESTORE`.
- `cobol/platform.cob` `PF-RAW-MODE` runs `CALL "SYSTEM" USING "stty raw -echo opost
  onlcr" RETURNING PF-SYS-RC`; `PF-COOKED-MODE` runs `stty sane`.
- `scripts/cobotron-tui.sh` resolves `ROOT`, computes `WEIGHTS` and `TOKENIZER` as
  absolute paths, traps `stty sane; printf "\033[r\033[?1049l\033[0 q"` on
  `EXIT INT TERM HUP`, and today starts the binary with `"$BIN" "$@" 2>"$COBOTRON_LOG"`
  (model paths **not** passed; stderr swallowed to `/dev/null` by default).
- `cobol/streamer.cob` (`STREAMER`, `ST-`) is **not touched** by M8c.

## Architecture

M8c adds no component and changes no layering. It edits the existing M8a/M8b stack: the
main program `COBOTRON` drives the `TUI`, the `TUI` renders only through the
`OUTPUT-ROUTER`, the `OUTPUT-ROUTER` is the one escape-byte holder, and the
`PLATFORM` wrapper is the one bridge to glibc (reached by the main program for the
terminal-mode `stty` and the clock/flush). The launcher wraps the binary as a waited-on
child and owns terminal restoration on a kill. The data flow is unchanged from M8b
(startup → `TU-HEADER` → scroll region → `RUN-REPL` → `GENERATE-ANSWER` → per-token
panel rewrite → teardown); M8c only relocates header rows, strips renders, flips one
terminal flag, and adds one router escape.

### Files and entry points touched

| File | program-id / prefix | What changes |
| --- | --- | --- |
| `cobol/copy/banner.cpy` | copybook (`BN-`) | `BN-LOGO` becomes **three** `PIC X(192)` rows; `BN-LOGO-ROWS ... OCCURS 3`; `BN-TITLE` text `core`→`engine`; `BN-MODEL`, `BN-RULE` unchanged; header comment updated for 3 rows. (R4, R5) |
| `cobol/tui.cob` | `TUI` / `TU-` | `TU-COMPUTE-LEFTPAD` scans **three** rows and computes display width = count of non-continuation bytes in the trimmed row; `TU-HEADER` loops 1..3, adds Title_Line (row 4) and Model_Line (row 5), moves panel/separator to rows 6/7; `TU-PANEL-ROW`→6, `TU-SEP-ROW`→7; `TU-QUERY-PROMPT` writes `USER:` + newline (echo moves to the next line) and adds the cursor-colour set; `TU-BANNER`/`TU-LOADING-STEP`/`TU-PREFILL`/`TU-STATUS` no longer called by the main program. (R3, R4, R5, R7) |
| `cobol/output-router.cob` | `OUTPUT-ROUTER` / `OR-` | add `OR-CURSOR-COLOR USING OR-CC-MODE` (OSC 12 set / OSC 112 reset) and its `OR-EMIT-CURSOR-COLOR` helper, Color_Switch-gated. (R7) |
| `cobol/copy/ui-args.cpy` | copybook (`OR-`) | add `01 OR-CC-MODE BINARY-LONG` mirror for the new entry. (R7) |
| `cobol/platform.cob` | `PLATFORM` / `PF-` | change the `PF-RAW-MODE` `stty` string only (ISIG on, `^\`/`^Z` undef). (R6) |
| `cobol/cobotron.cob` | `COBOTRON` / `CB-` | `CB-LOGO-LINES`→3, `CB-HEADER-HEIGHT`→7, `CB-PANEL-ROW`→6, `CB-SCROLL-TOP`→8; drop the `TU-LOADING-STEP`, `TU-PREFILL`, `TU-RULE`, `SHOW-STATUS`, `REPORT-STATS` calls; add the cursor-colour reset to `TEARDOWN-FULLSCREEN`; keep `EMIT-TOKEN` `--trace-ids`. (R1, R2, R5, R7) |
| `scripts/cobotron-tui.sh` | shell | pass `--weights`/`--tokenizer`/`--theme green` + `"$@"`, drop the `/dev/null` redirect, add OSC 112 to the trap. (R7, R8) |
| `tests/integration/m8-tui.sh` + `tests/python/m8b_*.py` + `tests/python/m8b_screen.py` | tests | finish the `/new` migration, drop the status/diagnostic asserts, update for the new banner/labels, add ctrl-c and cursor-colour checks, strip OSC in the screen model. (R9, R10) |

The following stay untouched and are relied on: `cobol/streamer.cob` (R3.4),
`cobol/blas.cob`, `cobol/copy/ui-state.cpy` (no new field — the geometry numbers are
compile-time constants, as M8b decided).

## Components and Interfaces

The concrete component changes are worked out per requirement in the sections below (R1–R8);
this is the index, naming the real entries and paragraphs each touches.

- **Output_Router (`cobol/output-router.cob`, `OR-`)** — gains one entry
  `OR-CURSOR-COLOR USING OR-CC-MODE` (OSC 12 set / OSC 112 reset) and its
  `OR-EMIT-CURSOR-COLOR` helper, Color_Switch-gated like every existing `OR-EMIT-*` (R7).
  No other entry changes.
- **TUI (`cobol/tui.cob`, `TU-`)** — `TU-COMPUTE-LEFTPAD` (display-column width),
  `TU-HEADER` (three logo rows + Title_Line + Model_Line + panel + separator),
  `TU-QUERY-PROMPT` (`USER:` on its own line + cursor-colour set); `TU-BANNER`,
  `TU-LOADING-STEP`, `TU-PREFILL`, `TU-STATUS` left defined but no longer called (R1, R3,
  R4, R5, R7).
- **Platform_Wrapper (`cobol/platform.cob`, `PF-`)** — `PF-RAW-MODE` `stty` string only (R6).
  No new entry.
- **Main program (`cobol/cobotron.cob`, `CB-`)** — geometry constants; the dropped
  `TU-LOADING-STEP`/`TU-PREFILL`/`TU-RULE`/`SHOW-STATUS`/`REPORT-STATS` calls; the
  cursor-colour reset in `TEARDOWN-FULLSCREEN`; `EMIT-TOKEN` `--trace-ids` kept (R1, R2, R5,
  R7).
- **Launcher (`scripts/cobotron-tui.sh`)** — invocation line and trap (R7, R8).

## Data Models

M8c adds no shared state: `cobol/copy/ui-state.cpy` is unchanged, because the header
geometry is compile-time constants (the M8b decision), not terminal-dependent state. The
data changes are:

- **`cobol/copy/banner.cpy`** — `BN-LOGO` is three `PIC X(192)` `FILLER` rows (was six
  `PIC X(64)`); `BN-LOGO-ROWS REDEFINES ... PIC X(192) OCCURS 3`; `BN-TITLE` text
  `core`→`engine`; `BN-MODEL`, `BN-RULE` unchanged. The `192` holds a row of mixed
  3-byte block glyphs and 1-byte ASCII spaces (~170+ bytes) with headroom (detailed in R4).
- **`cobol/copy/ui-args.cpy`** — add `01 OR-CC-MODE BINARY-LONG` (the caller mirror for
  `OR-CURSOR-COLOR`: 1 = set green, 0 = reset).
- **`cobol/output-router.cob` WORKING-STORAGE** — add `01 OR-BEL PIC X VALUE X"07"` (the OSC
  terminator) and declare `OR-CC-MODE` in the `LINKAGE SECTION`.
- **`cobol/tui.cob` constants** — `TU-PANEL-ROW` 7→6, `TU-SEP-ROW` 8→7, new
  `TU-TITLE-ROW VALUE 4` / `TU-MODEL-ROW VALUE 5`; `TU-LOGO-WIDTH`/`TU-ROW-WIDTH` now hold
  display columns.
- **`cobol/cobotron.cob` constants** — `CB-LOGO-LINES` 6→3, `CB-HEADER-HEIGHT` 8→7,
  `CB-PANEL-ROW` 7→6, `CB-SCROLL-TOP` 9→8; `CB-CURSOR-DEFAULT VALUE 0` reused by teardown.

## R4 — New banner storage and display-column centering

### Storage (`cobol/copy/banner.cpy`)

The new banner is three rows of block art. The cells are a **mix** of 3-byte UTF-8 block
glyphs (the Unicode block/box-drawing range U+2500–U+259F encodes as three bytes: a lead
byte `0xE2`, two continuation bytes `0x80`–`0xBF`) and 1-byte ASCII spaces (`0x20`) between
the letters. A row of ~58 display columns is therefore ~170+ bytes, which overflows the
current `PIC X(64)`. The field grows to `PIC X(192)` (holds the mixed row with headroom and
leaves room for the launcher/theme to evolve), and the row count drops from six to three:

```cobol
01  BN-LOGO.
    05  FILLER PIC X(192) VALUE "<row 1: 3-byte block glyphs and 1-byte spaces>".
    05  FILLER PIC X(192) VALUE "<row 2: 3-byte block glyphs and 1-byte spaces>".
    05  FILLER PIC X(192) VALUE "<row 3: 3-byte block glyphs and 1-byte spaces>".
01  BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(192) OCCURS 3 TIMES.
```

The exact glyph bytes are chosen at implementation; the requirement fixes only the shape
(three rows, ~58 columns). The art is a **mix** of 3-byte block glyphs (UTF-8 lead byte
`0xE2`) and 1-byte ASCII space bytes (`0x20`) between the letters — that is fine and
expected. One storage rule still holds and is stated in the copybook comment:

- `FUNCTION TRIM (BN-LOGO-ROWS (i) TRAILING)` safely drops the trailing `PIC X(192)` space
  padding past the art. The trimmed row is therefore the art bytes exactly.

Do **not** assume the art contains no embedded ASCII space, and do **not** assume the
trimmed byte length is a multiple of 3: interior spacing between letters is 1-byte `0x20`,
not a glyph, so the trimmed length mixes 3-byte and 1-byte cells. The display-width
computation below does not divide by 3 for this reason.

`BN-TITLE` changes to `VALUE "COBOTRON  -  COBOL inference engine"` (R5.2); `BN-MODEL` and
`BN-RULE` are unchanged.

### Centering by display columns (`TU-COMPUTE-LEFTPAD`, `TU-HEADER`)

The existing `TU-COMPUTE-LEFTPAD` measures the longest trimmed **byte** length — correct for
the old ASCII art, wrong for the mixed UTF-8 art, where a 3-byte glyph occupies three bytes
but one terminal cell. The computation changes to display columns, counted as the number of
**non-continuation bytes** in the trimmed row:

```
Logo_Display_Width = max over rows i in 1..3 of
                     ( count of bytes b in TRIM( BN-LOGO-ROWS(i) TRAILING )
                       such that (b AND 0xC0) <> 0x80 )
```

A UTF-8 continuation byte lies in the range `0x80`–`0xBF` (its top two bits are `10`); every
other byte starts a new character cell. So each 3-byte glyph contributes exactly 1 (its lead
byte `0xE2`; the two continuation bytes are skipped) and each 1-byte ASCII space contributes
exactly 1, and the total equals the display-column count because each glyph and each space is
one terminal cell. There is **no divide by 3**.

In COBOL this is a byte scan: `PERFORM VARYING` over the trimmed bytes, taking
`FUNCTION ORD` of each byte and skipping those in the `0x80`–`0xBF` continuation range,
counting the rest. The exact COBOL is left to tasks.

`TU-LOGO-WIDTH` now holds the display width (its semantic meaning changes; the name is
kept). The per-scan field `TU-ROW-WIDTH` holds the non-continuation-byte count of the
trimmed row (its display-column width).

The clamped floor-division left pad is unchanged in form, now fed the display width:

```
IF Logo_Display_Width >= UI-COLS
    MOVE 0 TO TU-LEFTPAD
ELSE
    COMPUTE TU-LEFTPAD = (UI-COLS - Logo_Display_Width) / 2
```

`TU-HEADER` loops `TU-IDX` 1..3 (was 1..6) and for each row positions the cursor at
`OR-CURSOR-POS (TU-IDX, TU-LEFTPAD + 1)`. The crucial separation of byte length from
display width: the column argument uses `TU-LEFTPAD` (a display-column count), but the
`OR-LEN` handed to `OR-WRITE` is the **byte** length of the trimmed row
(`LENGTH(TRIM(BN-LOGO-ROWS(i) TRAILING))`, generally larger than the display width because
each 3-byte glyph spans three bytes), because
`OR-WRITE` emits `OR-TEXT(1:OR-LEN)` raw bytes. `OR-TEXT` is `PIC X(256)`, which holds a
192-byte row. This is the one easy bug in R4 — centering uses columns, the write length
uses bytes — and it is called out so the implementer does not conflate them.

Reconciliation with M8b: the M8b centering path in `TU-COMPUTE-LEFTPAD`/`TU-HEADER` is
reused wholesale; only the width unit (bytes → columns via the non-continuation-byte count)
and the row count (6 → 3) change. The M8b pinned/centered invariant (logo at fixed rows, block-centered)
is preserved.

## R5 — Header layout and geometry

### Row map

The header gains the Title_Line and Model_Line back (M8b had dropped them). With the
three-row logo the absolute rows are:

| Row | Content | Alignment |
| --- | --- | --- |
| 1–3 | Logo_Region (New_Banner) | centered (R4) |
| 4 | Title_Line `COBOTRON  -  COBOL inference engine` | left, column 1 |
| 5 | Model_Line `Llama 3.2 1B Instruct` | left, column 1 |
| 6 | Live_Stats_Panel (`prefill: … tok/s   decode: … tok/s`) | left, column 1 |
| 7 | separator rule (64 `=`) | left, column 1 |
| 8 | first Scroll_Region row | — |

So `Header_Height = 7` (3 logo + title + model + panel + separator) and the Scroll_Region
top is row 8.

### Constant changes

`cobol/tui.cob`:

- `TU-PANEL-ROW VALUE 7` → `VALUE 6`
- `TU-SEP-ROW VALUE 8` → `VALUE 7`
- new `TU-TITLE-ROW VALUE 4`, `TU-MODEL-ROW VALUE 5`

`cobol/cobotron.cob`:

- `CB-LOGO-LINES VALUE 6` → `VALUE 3`
- `CB-HEADER-HEIGHT VALUE 8` → `VALUE 7`
- `CB-PANEL-ROW VALUE 7` → `VALUE 6`
- `CB-SCROLL-TOP VALUE 9` → `VALUE 8`

### `TU-HEADER` render order

After the three centered logo rows, `TU-HEADER` adds, before the existing
`TU-EMIT-PANEL`/`TU-EMIT-SEPARATOR` calls:

1. `OR-CURSOR-POS (TU-TITLE-ROW, 1)` then `OR-WRITE` `BN-TITLE` trimmed at Bright (3),
   `OR-NL = "N"`.
2. `OR-CURSOR-POS (TU-MODEL-ROW, 1)` then `OR-WRITE` `BN-MODEL` trimmed at Normal (2),
   `OR-NL = "N"`.

Both are left-aligned at column 1, matching the panel and separator rows (R5.3). The
panel (`TU-EMIT-PANEL`) and separator (`TU-EMIT-SEPARATOR`) already position with
`OR-CURSOR-POS (TU-PANEL-ROW/TU-SEP-ROW, 1)`, so they move to rows 6/7 purely by the
constant change above. `TU-BANNER`'s Facts_Line and Ready_Line are **not** restored
(R5 restores only the title and model); the `TU-BANNER` entry becomes unused and may be
left in place.

### Scroll-region recompute and the pinned-header invariant

The main program's startup, `/new`, and resize paths all set the DECSTBM region from
`CB-HEADER-HEIGHT`:

```
IF UI-ROWS > CB-HEADER-HEIGHT
    COMPUTE OR-TOP = CB-HEADER-HEIGHT + 1      *> now 8
    MOVE UI-ROWS TO OR-BOTTOM
    CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM
```

With `CB-HEADER-HEIGHT = 7` the region is rows 8..`UI-ROWS`, so the conversation never
writes rows 1–7. The per-token panel rewrite in `DECODE-STEP` already brackets its write
with `OR-CURSOR-SAVE`/`OR-CURSOR-RESTORE` and targets `CB-PANEL-ROW` (now 6) with absolute
CUP, which is above the region, so it neither scrolls the conversation nor disturbs the
answer cursor. The pinned-header invariant (R5.6: header rows stay byte-identical as the
conversation scrolls) therefore holds unchanged with the new geometry — only the numeric
boundary moved from 9 to 8. `CB-SCROLL-TOP` (now 8) is the cursor-home row the main
program positions into after drawing the header.

## R3 — Both speaker labels on their own line

Today `USER:` is written inline: `TU-QUERY-PROMPT` opens a Bright run, `DISPLAY TU-PROMPT`
(`"USER: "` with a trailing space), selects the Block_Cursor, and leaves the run open; the
user's line is then echoed by the terminal immediately after `USER: ` on the **same** row.
`COBOTRON:` is already on its own line because `TU-ANSWER-LABEL` writes `TU-LABEL` with a
trailing newline and the answer then streams from column 0 of the next row.

M8c moves the `USER:` echo to the next line so both labels match:

- `TU-PROMPT` becomes `"USER:"` (no trailing space).
- `TU-QUERY-PROMPT` opens the Bright run, `DISPLAY`s `USER:`, then `DISPLAY`s a single
  `X"0A"` newline byte (content, not an escape — the router invariant is untouched), and
  leaves the run open and the Block_Cursor selected. The cursor is now at column 0 of the
  line below `USER:`.
- `READ-QUERY` (in `cobol/cobotron.cob`) is unchanged in structure: it still `PF-FLUSH`es,
  `ACCEPT`s the line, then `OR-CLOSE`s. Because the cursor sits at column 0 of the next
  line, the cooked-mode echo of the typed line appears there, in the open Theme colour
  (R3.1), beginning at the same start column (0) as the label.

`COBOTRON:` already satisfies R3.2 and both labels start at column 0 (R3.3).

**Streamer unchanged (R3.4).** `cobol/streamer.cob` is not edited. Putting the answer on
the line below `COBOTRON:` (already the case) means the answer always begins at column 0 on
a fresh line, so there is no first-line "start partway across after the label" special case
that would otherwise force a reduced first-line wrap width. `ST-CLASSIFY-CHAR`/`COMMIT-WORD`
keep wrapping at `UI-WRAP-WIDTH` from column 0 exactly as in M8a/M8b, and the existing
streamer property suite (`tests/python/test_streamer_props.py`) keeps the wrap guarantees.

## R1 — Clean the startup and between-turn screen

Each removed render is a specific call in `cobol/cobotron.cob` (and the data it reaches in
`cobol/tui.cob`); the table names exactly what is deleted and what stays.

| Clutter (requirement) | Emitted today by | M8c change |
| --- | --- | --- |
| Per-step load line (R1.1) | `FINISH-LOAD-STEP` → `CALL "TU-LOADING-STEP"` | Delete the `CALL "TU-LOADING-STEP"`. The `START-LOAD-STEP`/`FINISH-LOAD-STEP` `PF-CLOCK` reads become inert and are removed with it; `TU-LOADING-STEP` in `tui.cob` is left defined but uncalled. |
| Prefill indicator (R1.5) | `GENERATE-ANSWER` → `IF UI-MODE = "T" CALL "TU-PREFILL"` | Delete the `TU-PREFILL` call. `TU-PREFILL` left defined but uncalled. |
| After-answer tok/s status line (R1.2) | `GENERATE-ANSWER` → `PERFORM SHOW-STATUS`; `SHOW-STATUS` → `TU-STATUS` | Delete the `PERFORM SHOW-STATUS` call and the `SHOW-STATUS` paragraph. `TU-STATUS`/`TU-EMIT-DECODE-STAT` left defined but uncalled. |
| Between-turn `====` rule (R1.3) | `RUN-REPL` → `CALL "TU-RULE"` after each answer | Delete the `CALL "TU-RULE"`. (The separator rule that remains is only the pinned header's row-7 separator in `TU-HEADER`.) |
| `cobotron:` diagnostic block (R1.4) | `GENERATE-ANSWER` → `PERFORM REPORT-STATS`; `REPORT-STATS` writes four `UPON SYSERR` lines | Delete the `PERFORM REPORT-STATS` call and the `REPORT-STATS` paragraph. |

After the answer, `GENERATE-ANSWER`'s TUI tail keeps only `OR-CLOSE` (end the answer's
styled run so no colour bleeds) and the `DISPLAY CB-NL WITH NO ADVANCING` line break that
separates the answer from the next prompt (R1.6: only the line breaks needed, nothing else).
`RUN-REPL` loses `TU-RULE` and loops straight back to the next `READ-QUERY`.

**Kept:** the `--trace-ids` write in `EMIT-TOKEN` (`IF CB-HAS-TRACE = "Y" ... DISPLAY ...
UPON SYSERR`) is untouched (R2.1). With `REPORT-STATS` gone, stderr on a normal run carries
nothing unless `--trace-ids` is set, and then only bare id lines (R2.3). These removals
apply in both modes (Plain_Mode also ran `REPORT-STATS`/`SHOW-STATUS`); Plain_Mode stdout
was never touched by them and stays byte-identical (R10.8).

## R6 — Make Ctrl-C quit in TUI_Mode

The only edit is the `stty` string inside `PF-RAW-MODE` in `cobol/platform.cob`. Current:

```cobol
CALL "SYSTEM" USING "stty raw -echo opost onlcr" RETURNING PF-SYS-RC
```

New:

```cobol
CALL "SYSTEM" USING "stty raw -echo opost onlcr isig quit undef susp undef"
     RETURNING PF-SYS-RC
```

Why each token:

- `raw` (as today) sets the no-canonical, no-echo input discipline and turns `ISIG` off as
  a side effect; `-echo` keeps echo off during generation (R6.5).
- `opost onlcr` (as today) keep output post-processing on so each `\n` returns to column 0
  — the M8a anti-staircase behaviour (R6.5).
- `isig` re-enables the signal-generating characters that `raw` cleared, so a keyboard `^C`
  now delivers SIGINT to the foreground process group (R6.1). This is the deliberate
  reversal of M8a's "signal characters off, no mid-answer interrupt".
- `quit undef` disables the SIGQUIT character (`^\`) so it cannot core-dump the process
  (R6.3); `susp undef` disables the SIGTSTP character (`^Z`) so it cannot suspend the
  process onto a stranded alternate screen (R6.3). `intr` is left at its default (`^C`).

This changes only the terminal-driver flags on the one existing `stty` call: no new foreign
call and no new `PF-` entry (R6.4), so the FFI audit stays green.

**Terminal restoration on `^C` is the Launcher's job.** The launcher trap already handles
`INT`:

```sh
trap 'stty sane; printf "\033[r\033[?1049l\033[0 q"' EXIT INT TERM HUP
```

and runs the binary as a waited-on child (not `exec`), so when `^C` sends SIGINT to the
group the binary exits (GnuCOBOL's libcob has its own default SIGINT handling) and the
launcher's `INT` trap fires, running `stty sane` and emitting scroll-reset + alt-leave +
Default_Cursor, leaving the user on the main screen in cooked mode (R6.2). M8c adds the
OSC-112 cursor-colour reset to this trap (R7.5, below).

**Accepted limitation (R6.6):** the bare binary installs no signal handler of its own, so a
`^C` on the bare binary (run without the launcher) kills libcob without running
`TEARDOWN-FULLSCREEN`, leaving alternate-screen residue. Adding a handler would need a new
foreign call, which is out of scope; a clean full-screen teardown on `^C` depends on running
through the launcher. This is stated, not fixed.

## R7 — Colour the cursor green

### New Output_Router entry

A single new entry keeps the set/reset pair in one place, mirroring the existing
`OR-CURSOR` shape selector:

```cobol
ENTRY "OR-CURSOR-COLOR" USING OR-CC-MODE.
    PERFORM OR-EMIT-CURSOR-COLOR
    MOVE 0 TO RETURN-CODE
    GOBACK.
```

with the helper after the last entry, gated like every other emitter:

```cobol
OR-EMIT-CURSOR-COLOR.
    IF UI-COLOR-SWITCH = "Y"
        IF OR-CC-MODE = 1
            DISPLAY OR-ESC "]12;#00ff00" OR-BEL WITH NO ADVANCING   *> OSC 12 set
        ELSE
            DISPLAY OR-ESC "]112" OR-BEL WITH NO ADVANCING          *> OSC 112 reset
        END-IF
    END-IF.
```

Notes:

- `OR-CC-MODE` is a new `BINARY-LONG` in `cobol/copy/ui-args.cpy` (the caller mirror) and in
  the router's `LINKAGE SECTION`; mode 1 sets the colour, mode 0 resets it.
- The sequence is **OSC** (`ESC ]`, `0x1B 0x5D`), not CSI (`ESC [`). It is terminated with
  BEL (`0x07`), declared as a new `01 OR-BEL PIC X VALUE X"07"` in the router's
  WORKING-STORAGE. Only `output-router.cob` holds the `OR-ESC` byte, so the router invariant
  holds (the OSC bytes cannot exist elsewhere without an escape byte, which lives only here).
- The green value is `#00ff00` (bright phosphor green) to match the green theme's SGR `32`
  foreground. The Amber/White themes still get `#00ff00` in M8c (the requirement ties the
  cursor to "theme green"); theming the cursor per palette is not in scope.

### Where it is emitted

- **Set (R7.2):** in `TU-QUERY-PROMPT`, immediately after the existing Block_Cursor select
  (`CALL "OR-CURSOR" USING OR-CURSOR-SHAPE` with shape 1), add
  `MOVE 1 TO OR-CC-MODE` / `CALL "OR-CURSOR-COLOR" USING OR-CC-MODE`. It is idempotent, so
  re-issuing it each prompt is harmless; with the Color_Switch off it writes nothing (R7.3).
- **Reset on teardown (R7.4):** in `TEARDOWN-FULLSCREEN` (`cobol/cobotron.cob`), add the
  reset into the ordered sequence, after the Default_Cursor shape restore and before the
  final flush:
  `OR-SCROLL-RESET` → `OR-ALT-LEAVE` → `OR-CURSOR` (shape 0) →
  `OR-CURSOR-COLOR` (mode 0) → `OR-CLOSE` → `PF-FLUSH`. With the Color_Switch off every one
  of these writes nothing, so Plain_Mode parity is untouched.
- **Launcher trap (R7.5):** the trap `printf` gains the OSC-112 reset on
  `EXIT INT TERM HUP` (see R8), so a kill never leaves the cursor colour changed.

**Accepted limitation (R7.6):** a terminal that ignores OSC 12 keeps its default cursor
colour with no error — OSC 12 is widely but not universally supported, and the runtime
emits it unconditionally (when colour is on) without probing.

## R8 — Fix the launcher

`scripts/cobotron-tui.sh` already resolves `ROOT="$(cd "$(dirname "$0")/.." && pwd)"` and
sets `WEIGHTS="$ROOT/models/cobotron/weights.bin"` and
`TOKENIZER="$ROOT/models/cobotron/tokenizer.bin"` as absolute paths, and validates the
binary, the model files, and that stdout is a terminal. The bug is the invocation line,
which never passes those paths. Current:

```sh
COBOTRON_LOG="${COBOTRON_LOG:-/dev/null}"
"$BIN" "$@" 2>"$COBOTRON_LOG"
exit $?
```

Fixed:

```sh
"$BIN" --weights "$WEIGHTS" --tokenizer "$TOKENIZER" --theme green "$@"
exit $?
```

Changes:

- Pass the absolute `--weights`/`--tokenizer` the script already computes, so the binary
  loads its model regardless of the current working directory (R8.1, R8.5). The `ROOT`
  resolution already makes the script directory-independent; passing the paths completes it.
- Add `--theme green` (R8.2).
- Keep `"$@"` so every script argument is forwarded after the injected flags (R8.3). A
  user `--theme amber` or `--prompt ...` still reaches the binary and, being later on the
  line, a user `--theme` overrides the injected green.
- Drop the `2>"$COBOTRON_LOG"` redirect and the `COBOTRON_LOG` default so a startup failure
  surfaces to the user instead of being discarded (R8.4). With the `cobotron:` diagnostic
  block removed (R1.4), a normal run writes nothing to stderr anyway, so there is nothing to
  keep off the screen; a load failure's diagnostic now reaches the terminal (after
  `TEARDOWN-FULLSCREEN` has left the alternate screen).
- The binary still runs as a waited-on child (not `exec`), so the trap fires on a kill, and
  the existing missing-model refusal (`[ -f "$WEIGHTS" ] || ...`) is unchanged (R8.6).

The trap line also gains the OSC-112 reset (R7.5):

```sh
trap 'stty sane; printf "\033[r\033[?1049l\033[0 q\033]112\007"' EXIT INT TERM HUP
```

i.e. scroll-reset, alt-leave, Default_Cursor, then OSC-112 cursor-colour reset. This is the
one permitted non-router escape holder, and the router-invariant scan does not scan the
launcher.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid
executions of a system — essentially, a formal statement about what the system should do.
Properties serve as the bridge between human-readable specifications and machine-verifiable
correctness guarantees.*

M8c is mostly absence-of-render, terminal placement, shell config, and test-code edits,
which are covered by the integration and example checks in the Testing Strategy. Two pieces
are pure, universally-quantified logic and are tested as properties, reusing the M8b harness
pattern (`tests/python/test_m8b_layout_props.py` driving `build/tui-layout-harness`;
`tests/python/test_m8b_router_props.py` driving `build/output-router-harness`). The existing
M8a Plain_Mode byte-parity property is also re-stated as a guard M8c must not regress. Each
property test runs a minimum of 100 iterations and is tagged
`Feature: m8-ui-refinements, Property N: <text>`.

### Property 1: Logo centering is a clamped floor-division of the display width

*For any* terminal width `cols`, the left padding `TU-HEADER` applies to every New_Banner
row equals `max(0, (cols - Logo_Display_Width) / 2)` under COBOL integer truncation, where
`Logo_Display_Width` is the display-column width of the longest New_Banner row after
trailing blanks are removed, computed as the count of non-continuation bytes in the trimmed
row (equal to the number of Unicode code points / terminal cells); consequently when
`Logo_Display_Width < cols` the blank columns left and right of the logo differ by at
most one, and when `Logo_Display_Width >= cols` the left padding is zero.

The Python reference `logo_width()` already counts code points, so it matches this
definition unchanged.

**Validates: Requirements 4.3, 4.4, 4.5**

### Property 2: The cursor-colour escape is Color_Switch-gated

*For any* `OR-CURSOR-COLOR` request, when the Color_Switch is off the Output_Router output
contains no `0x1B` byte; and when the Color_Switch is on the output is exactly the one
sequence for that request — the OSC 12 set `ESC]12;#00ff00` BEL for mode 1 and the OSC 112
reset `ESC]112` BEL for mode 0 — and nothing else.

**Validates: Requirements 7.2, 7.3**

### Property 3: Plain_Mode byte parity is preserved (regression guard)

*For any* ordered list of emitted token ids, the Plain_Mode standard output equals, byte
for byte, the all-at-once Tokenizer decode of that id list, with no byte added or dropped
and no `0x1B` byte — unchanged by the M8c removals (R1) and additions (R4/R5/R7), all of
which are gated to TUI_Mode with the Color_Switch on.

**Validates: Requirements 10.8**

## Error Handling

- **Terminal size unreadable.** `GET-TERM-SIZE` already falls back to 24×80; the new
  three-row header fits a 24-row terminal (Header_Height 7, scroll region rows 8..24), and
  when `UI-ROWS <= CB-HEADER-HEIGHT` the startup/`/new`/resize paths skip `OR-SCROLL-REGION`
  and leave the default full-screen region, as in M8b.
- **`PF-RAW-MODE` failure.** Its `-1` Result_Code is already ignored by `RUN-REPL` (M8a
  R14.5); the new `stty` tokens change only which flags are set, so a failure path is
  identical — the session continues with the terminal as-is and the launcher trap is the
  backstop.
- **Ctrl-C on the bare binary.** No signal handler, so libcob exits without
  `TEARDOWN-FULLSCREEN`; the accepted limitation (R6.6) is that alternate-screen residue
  may remain. Through the launcher the trap restores the terminal.
- **Terminal without OSC 12.** The set/reset bytes are ignored by the terminal with no
  runtime error (R7.6).
- **Launcher startup failure.** With the `/dev/null` redirect removed, the binary's
  diagnostic reaches the terminal; the launcher still exits with the binary's status.

## Invariants

These must still hold after every M8c edit, and each is mechanically guarded:

- **Router-only escapes.** Every ANSI escape byte is written only inside
  `cobol/output-router.cob`. The new `OR-CURSOR-COLOR` OSC bytes and the `OR-BEL`
  terminator live only there; the one permitted non-router holder is the Launcher exit
  trap in `scripts/cobotron-tui.sh`. Guard: `tests/python/test_m8b_router_scan.py` (scans
  every `cobol/*.cob` except the router, does not scan the launcher).
- **No new foreign call, no new wrapper entry.** The `PF-RAW-MODE` change is two extra
  tokens on the existing `stty` string through the COBOL `SYSTEM` built-in; the cursor
  colour is a `DISPLAY` in the router; the launcher change is shell. No `PF-`/`BL-` entry
  is added. Guard: `tests/python/test_ffi_audit.py`.
- **Plain_Mode / `--no-color` byte parity and zero escape.** Every M8c escape is gated by
  `UI-COLOR-SWITCH = "Y"`, so a piped or `--no-color` run writes zero escape bytes and
  standard output stays byte-identical to the decoded answer. Guards:
  `tests/integration/m8-byte-parity.sh` (Property 3), `tests/python/m8b_check_no_colour.py`.
- **Pinned-header invariant.** The conversation scrolls only within the DECSTBM region
  (rows 8..`UI-ROWS`) and never writes a header row (1–7), which stay byte-identical as the
  conversation scrolls. Guard: `tests/python/m8b_check_pinned_header.py`.

## Testing Strategy

Dual approach: fast COBOL/Python property and example tests for the pure logic and the
arg/launcher surfaces, and pseudo-terminal integration checks that drive the real binary and
the launcher (checkpoint/gate cost, model-loading). Everything runs through `make`. The M8c
checks extend the existing M8a/M8b drivers rather than inventing new harness machinery; the
shared pty helper `tests/python/m8b_pty.py` and screen model `tests/python/m8b_screen.py`
are reused.

### Property tests (fast, per task — no model)

- **Property 1** extends `tests/python/test_m8b_layout_props.py` (driving
  `build/tui-layout-harness`, which calls the real `TU-HEADER` with the Color_Switch on and
  parses the CUP columns of the logo rows). Changes: the harness drives the **three** logo
  rows (not six); the Python reference `logo_width()` already measures code-point length
  (display columns) from `banner.cpy`, so it is correct for the 3-byte glyphs once it reads
  the three new rows; the row assertions move from `1..6`/`len==6` to `1..3`/`len==3`.
- **Property 2** extends `tests/python/test_m8b_router_props.py` (driving
  `build/output-router-harness`) with the `OR-CURSOR-COLOR` verb: colour-off runs assert no
  `0x1B`; colour-on runs assert exactly `ESC]12;#00ff00`+BEL (mode 1) or `ESC]112`+BEL
  (mode 0).
- **Property 3** is the existing M8a byte-parity check `tests/integration/m8-byte-parity.sh`
  (and `tests/python/test_streamer_props.py` Property 2), re-run unchanged to prove the M8c
  edits did not regress Plain_Mode.

### Integration / pty checks (checkpoint — model-loading)

- **R9 / R10.1 — `tests/integration/m8-tui.sh`** (the M8a pty checkpoint, embedded Python):
  - Finish the `/new` migration (the R18.10 block): keep the `COBOTRON: count == 1`
    assertion (exactly one answer label for the one real query); **delete** the
    `R18.10 /new cleared the screen (>=2 clears)` and `R18.10 /new reprinted the Logo
    (>=2 logos)` assertions (the old scrolling heuristics — logo pinning on `/new` is now
    covered by the M8b pinned-header check); update the stale `/new` comment to describe the
    pinned behaviour.
  - Remove the diagnostic/status assertions that no longer have a target: the
    `R18.1 status line present` (`b"tok/s"`) check, the `R18.8 status line is compact tok/s
    only` check, and the `R18.8 stderr holds the Diagnostic_Stats` check (which looked for
    `prompt ids`/`emitted ids` on stderr — `REPORT-STATS` is gone). Keep
    `R18.8/R19.4 no 'cobotron:' diagnostic text on the screen` (now even easier to satisfy).
  - Replace the hard-coded ASCII-logo needle `b"____   ___   ____"` (used for header
    presence and in the `/new` logo count) — the banner is now UTF-8 block glyphs — with
    new-screen needles: the Title_Line text `b"COBOL inference engine"` and the panel
    `b"prefill:"`/`b"decode:"` for header presence, and the `COBOTRON:` count for the `/new`
    assertion.
  - Assert the new-line `USER:` label: `USER:` and the echoed input on the following line,
    both at column 0 (R3). The existing `R18.7 USER: / COBOTRON: at same column` check still
    applies.
- **R10.1/10.2 — `tests/python/m8b_check_pinned_header.py`** and `tests/python/m8b_pty.py`:
  change `read_logo_rows` to return three rows (drop the `< 6`/`[:6]` padding to three),
  loop the pinned-header assertions over rows `1..3`, and rebuild the pre-feature transcript
  with three rows. `logo_width`/`expected_left_pad` already compute from code-point width
  (display columns), satisfying R10.2; the centering check keeps proving
  `pad == int((cols - display_width) / 2)`.
- **R10.1 — `tests/python/m8b_check_live_panel.py` / `m8b_check_scroll_region.py`**: these
  assert the live panel and scroll band by row; they follow the new geometry automatically
  from the screen model, but the scroll-region driver's expected DECSTBM top changes from 9
  to 8 (Header_Height 7 + 1) and the panel row from 7 to 6.
- **R10.5/10.6 — new cursor-colour check** `tests/python/m8c_check_cursor_colour.py` +
  `tests/integration/m8c-cursor-colour.sh`, reusing `ModelPty`: a colour-on run asserts the
  OSC-12 set (`ESC]12;#00ff00`) appears while running and the OSC-112 reset (`ESC]112`)
  appears on teardown before exit; a `--no-color` run asserts the capture contains neither
  OSC-12 nor OSC-112 (and, as the existing `m8b_check_no_colour.py` already proves, no
  `0x1B` at all, which subsumes it).
- **R10.3/10.4 — new Ctrl-C check** `tests/python/m8c_check_ctrl_c.py` +
  `tests/integration/m8c-ctrl-c.sh`, reusing `ModelPty` and the `Screen` model under the
  **launcher**: wait for `wait_raw()` and at least one `COBOTRON:` answer token, send the
  INTR byte `0x03` on the pty master, wait for the launcher to exit, and assert the clean
  teardown path — `ESC[?1049l` (main screen), `ESC[r` (scroll reset), `ESC[0 q`
  (Default_Cursor), `ESC]112` (cursor colour reset), and cooked mode with echo on
  (`is_cooked(lflags(slave))`) — and assert the **absence** of any GnuCOBOL abort text
  (e.g. no `libcob:`/`abort`/`Aborted` in the capture or the stderr file), proving the
  launcher-trap clean exit rather than a runtime abort.
- **R10.7 — `tests/python/test_m8b_router_scan.py` and `tests/python/test_ffi_audit.py`**:
  run unchanged. The new `OR-CURSOR-COLOR` OSC bytes live only in `output-router.cob` (the
  scan's one exempt file), the launcher is not scanned, and the `stty`-string edit adds no
  foreign call and no `PF-` entry, so both audits stay green.

### Screen-model change (R7, R10)

`tests/python/m8b_screen.py` `strip_escapes` currently removes CSI sequences and the
two-byte `ESC7`/`ESC8`. The new cursor-colour bytes are **OSC** (`ESC ] … BEL`), which the
current regex leaves behind and would pollute content assertions. Extend the strip regex to
also remove an OSC sequence: `ESC ]` up to the terminating `BEL` (`0x07`) or `ST`
(`ESC \`). The grid feeder (`_handle_escape`) can treat `ESC ]` as a consume-to-terminator
no-op, since OSC does not move the cursor or change the grid.

### Make targets

Add the two new pty wrappers (`m8c-cursor-colour.sh`, `m8c-ctrl-c.sh`) as
`test-m8c-cursor-colour` and `test-m8c-ctrl-c` targets (each a `build/cobotron` prerequisite,
180 s watchdog, `<NAME> TESTS: all passed` on success), and an aggregate `test-m8c`
(the M8c_Gate) that runs: the updated M8b pty checks (`test-m8b-pinned-header`,
`-live-panel`, `-scroll-region`, `-teardown`, `-launcher-kill`, `-no-colour`), the new
`test-m8c-cursor-colour` and `test-m8c-ctrl-c`, the updated `test-m8-tui` (M8a pty
checkpoint), the router-invariant scan (`test-m8b-router-scan`), the FFI audit
(`test-ffi-audit`), the layout and router property tests at the full profile, and the
Plain_Mode byte-parity check (`test-m8-byte-parity`). It collects failures and fails if any
one fails, printing `M8C TESTS: all passed` only when every one passes.
