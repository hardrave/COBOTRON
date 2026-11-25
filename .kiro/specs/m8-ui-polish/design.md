# Design Document

## Overview

M8d is a small polish pass over the full-screen green-screen TUI shipped by M8a
(`m8-streaming-tui`), M8b (`m8-full-screen`), and M8c (`m8-ui-refinements`). It changes no
model math and adds no OS interaction. Every change lands in the M8a/M8b/M8c components
already in the tree: the main program `cobol/cobotron.cob` (program-id `COBOTRON`, prefix
`CB-`), the TUI `cobol/tui.cob` (`TUI`, `TU-`), the banner copybook `cobol/copy/banner.cpy`
(prefix `BN-`), the caller-mirror copybook `cobol/copy/ui-args.cpy` (`OR-`/`ST-`), and the
Output_Router `cobol/output-router.cob` (`OUTPUT-ROUTER`, `OR-`). The Streamer
`cobol/streamer.cob` (`STREAMER`, `ST-`) and the Platform_Wrapper `cobol/platform.cob`
(`PLATFORM`, `PF-`) are **not** touched.

The work is five visible changes plus the geometry recompute they force and the test
update:

- **R1** — a new, bigger **eight-row** block-character logo in place of the M8c three-row
  logo. This needs wider banner storage, a wider Output_Router write buffer, and the same
  M8c display-column centering extended from three rows to eight.
- **R2** — one blank **Logo_Gap_Line** between the logo and the Title_Line, inside the
  pinned header.
- **R3** — the user's echoed prompt text rendered at **Normal** intensity (the same
  intensity as the answer), leaving only the `USER:` and `COBOTRON:` labels Bright.
- **R4** — one blank **Panel_Gap_Line** after the separator rule and before the
  conversation, inside the pinned header.
- **R5** — one blank **Conversation_Gap_Line** after each echoed prompt and after each
  answer, inside the scroll region so it scrolls with the content.
- **R6** — recompute the header geometry (Header_Height, the title/model/panel/separator
  row numbers, the scroll-region top) from the eight-row logo and the two added blank rows,
  with the M8b/M8c pinned-header invariant still holding.
- **R7** — preserve the router-only-escapes, no-new-foreign-call, and Plain_Mode byte-parity
  invariants.
- **R8** — update the pty and property checks to the new geometry and the echoed-prompt
  intensity, and add a prompt-intensity pty check and an M8d gate.

### Hard invariants carried from M8a/M8b/M8c (re-stated, non-negotiable)

- **Router-only escapes.** Every ANSI escape byte is written only inside
  `cobol/output-router.cob`. M8d adds **no** new escape — the gaps are blank rows produced
  by row numbering, the echo reuses the existing `OR-OPEN` at Normal (Intensity 2), and the
  logo reuses the existing `OR-WRITE`/`OR-CURSOR-POS`. The one permitted non-router escape holder
  stays the Launcher exit trap in `scripts/cobotron-tui.sh`, which the router-invariant scan
  (`tests/python/test_m8b_router_scan.py`) does not scan. (R7.1, R7.6)
- **No new foreign call, no new wrapper entry.** M8d adds no `PF-`/`BL-` entry, no glibc or
  OpenBLAS symbol, and no C source. The FFI audit (`tests/python/test_ffi_audit.py`) stays
  green. (R7.3, R7.7)
- **Plain_Mode / `--no-color` byte parity and zero escape.** Every styled byte still passes
  through the `UI-COLOR-SWITCH = "Y"` branch in the Output_Router, so a piped or `--no-color`
  run writes zero escape bytes and standard output stays byte-identical to the decoded
  answer. (R7.4, R7.5)

### Grounding (read from the real sources, M8c state)

- **`cobol/copy/banner.cpy`** today stores the logo as **three** `PIC X(192)` `FILLER` rows
  under `01 BN-LOGO`, re-exposed as `01 BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(192) OCCURS 3
  TIMES`, with `01 BN-TITLE PIC X(64) VALUE "COBOTRON  -  COBOL inference engine"`,
  `01 BN-MODEL PIC X(64) VALUE "Llama 3.2 1B Instruct"`, and `01 BN-RULE PIC X(64) VALUE
  ALL "="`. The copybook comment already documents the mixed 3-byte-glyph / 1-byte-space
  rows and the "no divide by 3" trimmed-length rule.
- **`cobol/copy/ui-args.cpy`** declares the caller mirrors `01 OR-TEXT PIC X(256)`,
  `01 OR-LEN BINARY-LONG`, plus `OR-INTENSITY`, `OR-NL`, `OR-CURSOR-SHAPE`, `OR-TOP`,
  `OR-BOTTOM`, `OR-ROW`, `OR-COL`, `OR-CC-MODE`, and the Streamer's `ST-IN`/`ST-IN-LEN`.
- **`cobol/output-router.cob`** declares `01 OR-TEXT PIC X(256)` in its `LINKAGE SECTION`
  and `OR-WRITE` emits `DISPLAY OR-TEXT(1:OR-LEN) WITH NO ADVANCING` inside `IF OR-LEN > 0`.
  The one escape byte `01 OR-ESC PIC X VALUE X"1B"` lives only here. Intensity codes are
  1 = Dim (SGR 2), 2 = Normal (SGR 22), 3 = Bright (SGR 1), selected via
  `OR-SGR (UI-THEME, OR-INTENSITY)`.
- **`cobol/tui.cob`** centers the logo in `TU-COMPUTE-LEFTPAD`: it scans the three rows,
  counting the **non-continuation** bytes of each trimmed row (a byte with value < 128 or
  > 191) into `TU-ROW-WIDTH`, keeps the max in `TU-LOGO-WIDTH`, and sets
  `TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2`, clamped to 0 when `TU-LOGO-WIDTH >= UI-COLS`.
  `TU-HEADER` loops `TU-IDX` 1..3 writing each row at `OR-CURSOR-POS (TU-IDX, TU-LEFTPAD + 1)`
  with `OR-LEN = LENGTH(TRIM(BN-LOGO-ROWS(i) TRAILING))` (a **byte** length), then renders
  the Title_Line (`TU-EMIT-TITLE`, row `TU-TITLE-ROW VALUE 4`), Model_Line (`TU-EMIT-MODEL`,
  `TU-MODEL-ROW VALUE 5`), initial panel (`TU-EMIT-PANEL`, `TU-PANEL-ROW VALUE 6`), and
  separator (`TU-EMIT-SEPARATOR`, `TU-SEP-ROW VALUE 7`). `TU-QUERY-PROMPT` opens **one**
  Bright run (`MOVE 3 TO OR-INTENSITY` / `CALL "OR-OPEN"`), `DISPLAY`s `TU-PROMPT PIC X(5)
  VALUE "USER:"`, `DISPLAY`s `TU-LF` (one `X"0A"`), selects the Block_Cursor
  (`OR-CURSOR` shape 1), tints the cursor green (`OR-CURSOR-COLOR` mode 1), and **leaves the
  Bright run open**. `TU-ANSWER-LABEL` writes `TU-LABEL VALUE "COBOTRON:"` at Bright with a
  trailing newline.
- **`cobol/cobotron.cob`** holds the full-screen geometry constants
  `01 CB-LOGO-LINES BINARY-LONG VALUE 3`, `01 CB-HEADER-HEIGHT BINARY-LONG VALUE 7`,
  `01 CB-PANEL-ROW BINARY-LONG VALUE 6`, `01 CB-SCROLL-TOP BINARY-LONG VALUE 8`; the
  resize-tracking `CB-PREV-ROWS`/`CB-PREV-COLS`; `01 CB-NL PIC X VALUE X"0A"`;
  `01 CB-ANSWER-INTENSITY BINARY-LONG VALUE 2`. The startup sequence in `VALID-PARSE`
  (`OR-ALT-ENTER` → `CB-FS-ACTIVE "Y"` → `OR-CLEAR` → `TU-HEADER` → the `UI-ROWS >
  CB-HEADER-HEIGHT` guard around `OR-SCROLL-REGION (CB-HEADER-HEIGHT + 1, UI-ROWS)` →
  `OR-CURSOR-POS (CB-SCROLL-TOP, 1)` → seed `CB-PREV-ROWS`/`CB-PREV-COLS`); `READ-QUERY`
  (renders `TU-QUERY-PROMPT`, `PF-FLUSH`, `ACCEPT CB-QUERY-LINE`, then `CALL "OR-CLOSE"`,
  then the `/new` branch that re-runs `OR-CLEAR`→`TU-HEADER`→scroll-region→panel-zero→
  `OR-CURSOR-POS (CB-SCROLL-TOP, 1)`); `GENERATE-ANSWER` (resize redraw using the same
  guard, `TU-ANSWER-LABEL`, `OR-OPEN USING CB-ANSWER-INTENSITY`, `ST-BEGIN`, the decode
  loop, `ST-END`, then the TUI tail `OR-CLOSE` + `DISPLAY CB-NL WITH NO ADVANCING`); the
  per-token panel rewrite in `DECODE-STEP` (`OR-CURSOR-SAVE` → `TU-STATS-PANEL` → …
  `TU-STATS-PANEL` targets `CB-PANEL-ROW` through `TU-PANEL-ROW` → `OR-CURSOR-RESTORE`);
  `TEARDOWN-FULLSCREEN` (the run-once ordered exit).
- **`scripts/cobotron-tui.sh`** is unchanged by M8d (R8 fixed the launcher in M8c).

### Echoed prompt intensity: resolved to match the answer (Normal, SGR 22)

An earlier reading called the streamed answer **Dim**. That was corrected: in the real code
the answer run opens at `CB-ANSWER-INTENSITY VALUE 2`, which is **Normal** (SGR 22), and the
just-updated requirements (R3.1, R3.4) say the echoed query must render at the **same**
intensity as the answer — Normal (SGR 22) — with only the two labels Bright (SGR 1). This
design therefore opens the echoed-prompt run at **Normal (Intensity 2), the same value the
answer run uses**, not at Intensity 1 (Dim). The visible effect: the `USER:` and `COBOTRON:`
labels are Bright, and the typed input and the answer share one Normal intensity, matching
exactly. This is no longer an open discrepancy. The one constraint the implementer must keep:
the echo opens via a `TU-` constant `TU-ECHO-INTENSITY VALUE 2` in `cobol/tui.cob` (which
cannot see `cobol/cobotron.cob`'s `CB-ANSWER-INTENSITY`), and `TU-ECHO-INTENSITY` must stay
equal to `CB-ANSWER-INTENSITY` so the echo and the answer always match (see R3).

## Architecture

M8d adds no component and changes no layering. The main program `COBOTRON` drives the `TUI`;
the `TUI` renders only through the `OUTPUT-ROUTER`; the `OUTPUT-ROUTER` is the one escape-byte
holder; the `PLATFORM` wrapper is the one bridge to glibc; the `STREAMER` owns the per-token
answer bytes. The data flow is the M8b/M8c flow unchanged in shape:

```
startup: OR-ALT-ENTER -> OR-CLEAR -> TU-HEADER (8 logo rows + gap + title + model
         + panel + separator + gap) -> OR-SCROLL-REGION (top=15) -> OR-CURSOR-POS(15,1)
per turn: TU-QUERY-PROMPT (USER: Bright, then open Normal run) -> ACCEPT echo (Normal)
         -> OR-CLOSE -> DISPLAY CB-NL (conversation gap) -> TU-ANSWER-LABEL (Bright)
         -> OR-OPEN(answer) -> ST-BEGIN/decode/ST-END -> OR-CLOSE -> DISPLAY CB-NL
            (answer line break) + DISPLAY CB-NL (conversation gap)
teardown: TEARDOWN-FULLSCREEN (scroll reset -> alt leave -> cursor default -> cursor
          colour reset -> close -> flush)
```

M8d only enlarges the logo block, inserts two blank header rows by row numbering, opens the
echo run at Normal intensity to match the answer, inserts two blank scroll-region rows, and
shifts every geometry constant.

### Files and entry points touched

| File | program-id / prefix | What changes | Requirements |
| --- | --- | --- | --- |
| `cobol/copy/banner.cpy` | copybook (`BN-`) | `BN-LOGO` becomes **eight** `PIC X(320)` rows; `BN-LOGO-ROWS ... OCCURS 8`; `BN-TITLE`/`BN-MODEL`/`BN-RULE` unchanged; comment updated to 8 rows / 320. | R1.2, R1.3 |
| `cobol/copy/ui-args.cpy` | copybook (`OR-`) | `OR-TEXT` widens `PIC X(256)` → `PIC X(320)` (caller mirror). | R1.4 |
| `cobol/output-router.cob` | `OUTPUT-ROUTER` / `OR-` | `LINKAGE` `OR-TEXT` widens `PIC X(256)` → `PIC X(320)` in lockstep with the mirror. No new entry. | R1.4, R7.2 |
| `cobol/tui.cob` | `TUI` / `TU-` | `TU-COMPUTE-LEFTPAD`/`TU-HEADER` loop 1..3 → 1..8; `TU-TITLE-ROW` 4→10, `TU-MODEL-ROW` 5→11, `TU-PANEL-ROW` 6→12, `TU-SEP-ROW` 7→13; `TU-QUERY-PROMPT` splits the one Bright run into a closed Bright label run + an open Normal echo run (Intensity 2, via the new `TU-ECHO-INTENSITY` constant, matching the answer). | R1.5, R1.6, R2, R3, R4, R6 |
| `cobol/cobotron.cob` | `COBOTRON` / `CB-` | `CB-LOGO-LINES` 3→8, `CB-HEADER-HEIGHT` 7→14, `CB-PANEL-ROW` 6→12, `CB-SCROLL-TOP` 8→15; add two `DISPLAY CB-NL` conversation gaps. | R1, R4, R5, R6 |
| `tests/python/*`, `tests/integration/*`, `Makefile` | tests | geometry migration (3→8 rows, top 8→15, panel 6→12), new prompt-intensity pty check, `test-m8d` gate. | R8 |

Untouched and relied on: `cobol/streamer.cob` (R5 is a caller `DISPLAY`, not a wrap change),
`cobol/platform.cob`, `cobol/copy/ui-state.cpy` (geometry stays compile-time constants, the
M8b/M8c decision), `scripts/cobotron-tui.sh`, `cobol/blas.cob`.

## Components and Interfaces

Index of the real entries/paragraphs each requirement touches; the concrete changes are in
the per-requirement sections below.

- **banner copybook (`cobol/copy/banner.cpy`, `BN-`)** — `BN-LOGO` (eight `PIC X(320)`
  FILLER rows), `BN-LOGO-ROWS REDEFINES ... OCCURS 8`, `BN-TITLE`, `BN-MODEL`, `BN-RULE`
  (R1.2, R1.3).
- **caller mirror (`cobol/copy/ui-args.cpy`, `OR-`)** — `OR-TEXT PIC X(320)`, `OR-LEN`
  unchanged (R1.4).
- **Output_Router (`cobol/output-router.cob`, `OR-`)** — `LINKAGE` `OR-TEXT PIC X(320)`;
  `OR-WRITE` `DISPLAY OR-TEXT(1:OR-LEN)` emits the wider row; **no new entry** (R1.4, R7.2).
- **TUI (`cobol/tui.cob`, `TU-`)** — `TU-COMPUTE-LEFTPAD` (1..8), `TU-HEADER` (1..8 + title
  + model + panel + separator at the new rows), `TU-EMIT-TITLE`/`TU-EMIT-MODEL`/
  `TU-EMIT-PANEL`/`TU-EMIT-SEPARATOR` (follow the shifted row constants), `TU-QUERY-PROMPT`
  (Bright label run closed, Normal echo run opened at `TU-ECHO-INTENSITY` = 2, matching the
  answer) (R1.5, R1.6, R2, R3, R4, R6).
- **Main program (`cobol/cobotron.cob`, `CB-`)** — geometry constants; the startup/`/new`/
  resize scroll-region paths; `READ-QUERY` (conversation gap after the echo); `GENERATE-ANSWER`
  (conversation gap after the answer); `DECODE-STEP` panel rewrite (new panel row) (R1, R4,
  R5, R6).

## Data Models

M8d adds no shared state: `cobol/copy/ui-state.cpy` (`UI-STATE EXTERNAL`: `UI-MODE`,
`UI-COLOR-SWITCH`, `UI-THEME`, `UI-ROWS`, `UI-COLS`, `UI-WRAP-WIDTH`) is unchanged, because
the header geometry is compile-time constants, not terminal-dependent state (the M8b
decision). The data changes:

- **`cobol/copy/banner.cpy`** — `01 BN-LOGO` holds **eight** `FILLER PIC X(320)` rows (was
  three `PIC X(192)`); `01 BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(320) OCCURS 8 TIMES`.
  `BN-TITLE`, `BN-MODEL`, `BN-RULE` keep their current `PIC X(64)` and values.
- **`cobol/copy/ui-args.cpy`** — `01 OR-TEXT PIC X(320)` (was `PIC X(256)`).
- **`cobol/output-router.cob` LINKAGE** — `01 OR-TEXT PIC X(320)` (was `PIC X(256)`),
  in lockstep with the mirror.
- **`cobol/tui.cob` constants** — `TU-TITLE-ROW VALUE 10`, `TU-MODEL-ROW VALUE 11`,
  `TU-PANEL-ROW VALUE 12`, `TU-SEP-ROW VALUE 13`, and a new
  `01 TU-ECHO-INTENSITY BINARY-LONG VALUE 2` (the Normal intensity the echoed-prompt run
  opens at, matching the answer; see R3). `TU-TRIM` (the trimmed-row scratch) widens
  from `PIC X(192)` to `PIC X(320)` to hold a trimmed eight-row logo line.
- **`cobol/cobotron.cob` constants** — `CB-LOGO-LINES VALUE 8`, `CB-HEADER-HEIGHT VALUE 14`,
  `CB-PANEL-ROW VALUE 12`, `CB-SCROLL-TOP VALUE 15`.

## R1 — The eight-row block-character logo

### Storage (`cobol/copy/banner.cpy`)

The new logo is **eight** rows of block art built from the full-block glyph `█` (U+2588) and
the light-shade glyph `░` (U+2591) — both 3-byte UTF-8 (lead byte `0xE2`, two continuation
bytes `0x80`–`0xBF`) — mixed with 1-byte ASCII spaces (`0x20`) between the letters. The
widest row is about **109 display columns** and about **298 bytes**.

Two things grow:

1. **Row count 3 → 8.** `BN-LOGO` becomes eight `FILLER` rows; `BN-LOGO-ROWS` is
   `OCCURS 8 TIMES` (R1.2).
2. **Per-row width `PIC X(192)` → `PIC X(320)`.** 320 is chosen because the widest row is
   ~298 bytes; `320 >= 298` holds every byte of the widest row **without truncation**
   (R1.3), with a small margin, and 320 keeps the field a tidy round width. The exact glyph
   bytes of the eight rows are supplied by the maintainer at implementation; the design fixes
   only the shape (eight rows, `█`/`░` plus ASCII spaces) and the storage width.

```cobol
01  BN-LOGO.
    05  FILLER PIC X(320) VALUE "<row 1: █/░ glyphs and 1-byte spaces>".
    05  FILLER PIC X(320) VALUE "<row 2 ...>".
    ... (eight rows) ...
    05  FILLER PIC X(320) VALUE "<row 8 ...>".
01  BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(320) OCCURS 8 TIMES.
```

The existing copybook comment rules carry over and the comment is updated to say **eight**
`PIC X(320)` rows (was three `PIC X(192)`):

- `FUNCTION TRIM (BN-LOGO-ROWS (i) TRAILING)` drops the trailing `PIC X(320)` space padding
  past the art, leaving the art bytes exactly.
- The trimmed byte length mixes 3-byte glyph cells and 1-byte space cells, so it is **not**
  a multiple of 3; the display-width computation below never divides by 3.
- A backslash in a COBOL quote literal is an ordinary byte (COBOL quote literals have no
  escape sequences).

### Router write buffer must grow in lockstep (R1.4)

A logo row is ~298 bytes, but `OR-WRITE` emits `DISPLAY OR-TEXT(1:OR-LEN)` and `OR-TEXT` is
`PIC X(256)` today — too small to hold the widest row. `OR-TEXT` exists in **two** places
that are bound together at call time:

- `cobol/output-router.cob` **LINKAGE SECTION** `01 OR-TEXT PIC X(256)` — the callee's view.
- `cobol/copy/ui-args.cpy` **WORKING-STORAGE** `01 OR-TEXT PIC X(256)` — the real backing
  storage the TUI (the caller) owns and passes `BY REFERENCE`.

A COBOL `ENTRY ... USING` parameter is bound to the caller's storage, so the **callee reads
and writes the caller's bytes**. If only one of the two grows, the callee's `OR-TEXT(1:OR-LEN)`
with `OR-LEN` up to ~298 reads past the caller's shorter storage — a buffer overrun. **Both
must grow to `PIC X(320)` in the same task**, and `cobol/tui.cob` COPYs `ui-args.cpy`, so the
TUI's `OR-TEXT` the logo is MOVEd into also becomes `PIC X(320)` automatically. State this in
the task: change the mirror and the LINKAGE declaration together.

`OR-LEN` is `BINARY-LONG`, so it already holds values above 256; nothing about `OR-LEN`
changes. `OR-WRITE`'s `IF OR-LEN > 0 ... DISPLAY OR-TEXT(1:OR-LEN) WITH NO ADVANCING` works
unchanged with `OR-LEN` up to 320 once `OR-TEXT` is `PIC X(320)` on both sides — reference
modification `(1:OR-LEN)` is valid for any `OR-LEN <= 320`. `TU-HEADER` sets
`OR-LEN = LENGTH(TRIM(BN-LOGO-ROWS(i) TRAILING))`, the **byte** length of the trimmed row
(~298 for the widest), and MOVEs the row into `OR-TEXT`; the MOVE fits because `OR-TEXT` is
now 320.

### Centering by display columns (`TU-COMPUTE-LEFTPAD`, `TU-HEADER`)

The M8c display-column width method is reused **unchanged**; only the loop bound changes from
three rows to eight. `TU-COMPUTE-LEFTPAD` already measures each row's width as the count of
**non-continuation** bytes (a byte whose value is `< 128` or `> 191`, i.e. top two bits are
not `10`) of the trimmed row, so each 3-byte glyph counts as one cell, each ASCII space
counts as one cell, and there is **no divide by 3** (R1.5):

```
Logo_Display_Width = max over rows i in 1..8 of
                     ( count of bytes b in TRIM( BN-LOGO-ROWS(i) TRAILING )
                       with b < 128 OR b > 191 )
```

Concrete edits:

- `TU-COMPUTE-LEFTPAD`: the outer `PERFORM VARYING TU-IDX FROM 1 BY 1 UNTIL TU-IDX > 3`
  becomes `UNTIL TU-IDX > 8`. The inner non-continuation-byte scan (`TU-BYTE-VAL < 128 OR
  TU-BYTE-VAL > 191 → ADD 1 TO TU-ROW-WIDTH`) is unchanged. `TU-TRIM` widens to `PIC X(320)`
  so a trimmed eight-row line fits the scan buffer.
- The clamp is unchanged (R1.6, R1.7):

  ```
  IF TU-LOGO-WIDTH >= UI-COLS
      MOVE 0 TO TU-LEFTPAD
  ELSE
      COMPUTE TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2
  ```

  COBOL integer divide truncates toward zero, the floor for the non-negative numerator, so
  `TU-LEFTPAD = floor((UI-COLS - Logo_Display_Width) / 2)` when the logo fits and `0` when
  `Logo_Display_Width >= UI-COLS` (R1.7, the ~109-column logo on a narrow terminal is left to
  the terminal to wrap — the accepted limitation).

- `TU-HEADER`: the logo loop `PERFORM VARYING TU-IDX FROM 1 BY 1 UNTIL TU-IDX > 3` becomes
  `UNTIL TU-IDX > 8`, positioning each row at `OR-CURSOR-POS (TU-IDX, TU-LEFTPAD + 1)` and
  writing it at Bright (`OR-INTENSITY = 3`, `OR-NL = "N"`).

The **column-vs-byte distinction stays** (the one easy bug): the CUP column argument
`OR-COL = TU-LEFTPAD + 1` is a **display-column** count, but the `OR-LEN` handed to
`OR-WRITE` is the **byte** length of the trimmed row (generally larger, since each glyph is
three bytes). Both are correct for their job and must not be conflated.

Color on/off (R1.8, R1.9) is unchanged: every logo byte goes through `OR-WRITE`/
`OR-CURSOR-POS`, which emit the Theme SGR and CUP when `UI-COLOR-SWITCH = "Y"` and write the
bare bytes (no escape) when it is off.

## R6 / R2 / R4 — Header geometry and the two pinned gap rows

### New row map (Header_Height = 14)

| Row | Content | How produced |
| --- | --- | --- |
| 1–8 | Logo_Region (New_Logo, eight rows) | `TU-HEADER` loop 1..8, centered (R1) |
| 9 | **Logo_Gap_Line** (blank) | *no write* — see below (R2.1) |
| 10 | Title_Line `COBOTRON  -  COBOL inference engine` | `TU-EMIT-TITLE`, `TU-TITLE-ROW 10`, left col 1 |
| 11 | Model_Line `Llama 3.2 1B Instruct` | `TU-EMIT-MODEL`, `TU-MODEL-ROW 11`, left col 1 |
| 12 | Live_Stats_Panel (`prefill: … tok/s   decode: … tok/s`) | `TU-EMIT-PANEL`, `TU-PANEL-ROW 12`, left col 1 |
| 13 | Separator_Rule (64 `=`) | `TU-EMIT-SEPARATOR`, `TU-SEP-ROW 13`, left col 1 |
| 14 | **Panel_Gap_Line** (blank) | *no write* — see below (R4.1) |
| 15 | first Scroll_Region row | `CB-SCROLL-TOP 15` (R4.2, R6.2) |

So `Header_Height = 14` = 8 logo + 1 logo-gap + title + model + panel + separator + 1
panel-gap (R6.1).

### The gap rows need no explicit write (R2, R4)

The alternate screen is cleared once at startup (`OR-CLEAR` → `ESC[2J ESC[H`) and on `/new`,
so every cell begins blank. `TU-HEADER` draws rows 1–8 (logo), 10 (title), 11 (model), 12
(panel), 13 (separator) with absolute `OR-CURSOR-POS` and draws **nothing** on rows 9 and 14.
A row `TU-HEADER` never writes on a cleared screen stays blank, so the Logo_Gap_Line (row 9)
and Panel_Gap_Line (row 14) are blank purely by the row numbering — no blank-line `DISPLAY`,
no new escape. Because they sit above the scroll region (top = 15) they never scroll, and
because `TU-HEADER` positions by absolute CUP they are never overwritten (R2.2, R2.3, R4.2,
R4.3). The panel rewrite in `DECODE-STEP` targets only row 12, so the gaps stay blank through
generation.

### Constant changes (verified against the real code, M8c values)

`cobol/cobotron.cob` (current values confirmed: `CB-LOGO-LINES VALUE 3`,
`CB-HEADER-HEIGHT VALUE 7`, `CB-PANEL-ROW VALUE 6`, `CB-SCROLL-TOP VALUE 8`):

- `CB-LOGO-LINES` 3 → **8**
- `CB-HEADER-HEIGHT` 7 → **14**
- `CB-PANEL-ROW` 6 → **12**
- `CB-SCROLL-TOP` 8 → **15**

`cobol/tui.cob` (current values confirmed: `TU-TITLE-ROW VALUE 4`, `TU-MODEL-ROW VALUE 5`,
`TU-PANEL-ROW VALUE 6`, `TU-SEP-ROW VALUE 7`):

- `TU-TITLE-ROW` 4 → **10**
- `TU-MODEL-ROW` 5 → **11**
- `TU-PANEL-ROW` 6 → **12**
- `TU-SEP-ROW` 7 → **13**

Note `CB-PANEL-ROW` and `TU-PANEL-ROW` are two separate constants in two programs that must
agree (both → 12): `cobotron.cob` uses `CB-PANEL-ROW` only in comments / documentation of the
panel row, while `TU-EMIT-PANEL` in `tui.cob` is what actually positions the panel at
`TU-PANEL-ROW`; the per-token rewrite reaches that row through `TU-STATS-PANEL`. Keeping both
at 12 keeps the code and its documentation consistent.

### The three DECSTBM paths and the `UI-ROWS > CB-HEADER-HEIGHT` guard (R6.2, R6.6)

All three scroll-region sites in `cobol/cobotron.cob` already compute the top from
`CB-HEADER-HEIGHT` and guard on `UI-ROWS > CB-HEADER-HEIGHT`, so the only change is the
constant value (7 → 14). They continue to hold:

1. **Startup** (`VALID-PARSE`):
   `IF UI-ROWS > CB-HEADER-HEIGHT` → `OR-SCROLL-REGION (CB-HEADER-HEIGHT + 1, UI-ROWS)` →
   `OR-CURSOR-POS (CB-SCROLL-TOP, 1)`. With 14 this sets rows 15..`UI-ROWS`.
2. **`/new`** (`READ-QUERY`): the same guard + `OR-SCROLL-REGION (CB-HEADER-HEIGHT + 1,
   UI-ROWS)` + `OR-CURSOR-POS (CB-SCROLL-TOP, 1)` after re-drawing `TU-HEADER` (R6 pinned on
   `/new`).
3. **Resize** (`GENERATE-ANSWER`): when `UI-ROWS`/`UI-COLS` differ from `CB-PREV-ROWS`/
   `CB-PREV-COLS`, the same clear → `TU-HEADER` → guarded `OR-SCROLL-REGION` →
   `OR-CURSOR-POS (CB-SCROLL-TOP, 1)`.

`CB-SCROLL-TOP = 15` must equal `CB-HEADER-HEIGHT + 1 = 15`; keeping both constants in step is
the one invariant to check (the code computes `CB-HEADER-HEIGHT + 1` for the DECSTBM top but
uses the literal `CB-SCROLL-TOP` for the cursor home, so they must agree). R6.6: when
`UI-ROWS <= CB-HEADER-HEIGHT` (a terminal 14 rows or shorter) the guard is false, no DECSTBM
is emitted, the terminal keeps its default full-screen region, and the run continues — exactly
the M8b behaviour, now at the taller threshold.

The per-token panel rewrite in `DECODE-STEP` is unchanged in structure
(`OR-CURSOR-SAVE` → `TU-STATS-PANEL` → `OR-CURSOR-RESTORE` → `OR-OPEN` → `PF-FLUSH`); it now
targets **row 12** because `TU-EMIT-PANEL` uses `TU-PANEL-ROW = 12`, which is above the
scroll region (15..rows), so it neither scrolls the conversation nor disturbs the answer
cursor (R6.5). The pinned-header invariant (R6.3, R6.4) therefore holds unchanged with the
new geometry — only the numeric boundaries moved (header 1–14, region 15..rows).

## R3 — Render the echoed prompt at the same intensity as the answer (Normal)

Today `TU-QUERY-PROMPT` opens **one** Bright run that spans both the `USER:` label and the
user's echoed input:

```cobol
MOVE 3 TO OR-INTENSITY
CALL "OR-OPEN" USING OR-INTENSITY          *> Bright run opens
DISPLAY TU-PROMPT WITH NO ADVANCING        *> "USER:" (Bright)
DISPLAY TU-LF WITH NO ADVANCING            *> X"0A"
MOVE 1 TO OR-CURSOR-SHAPE
CALL "OR-CURSOR" USING OR-CURSOR-SHAPE      *> Block_Cursor
MOVE 1 TO OR-CC-MODE
CALL "OR-CURSOR-COLOR" USING OR-CC-MODE     *> green cursor (OSC 12)
                                           *> run left OPEN; caller's ACCEPT echoes Bright
```

`READ-QUERY` in `cobol/cobotron.cob` then `PF-FLUSH`es, `ACCEPT`s the line (the terminal
echoes it inside the still-open Bright run), and `CALL "OR-CLOSE"`s. So the echo is Bright
today.

M8d splits the one run into a **closed Bright label run** followed by an **open Normal echo
run** that opens at the **same** intensity as the answer:

```cobol
MOVE 3 TO OR-INTENSITY
CALL "OR-OPEN" USING OR-INTENSITY          *> Bright run opens
DISPLAY TU-PROMPT WITH NO ADVANCING        *> "USER:" (Bright, R3.2)
CALL "OR-CLOSE"                            *> CLOSE the Bright label run
DISPLAY TU-LF WITH NO ADVANCING            *> X"0A": cursor to column 0 of next row
MOVE 1 TO OR-CURSOR-SHAPE
CALL "OR-CURSOR" USING OR-CURSOR-SHAPE      *> Block_Cursor (unchanged)
MOVE 1 TO OR-CC-MODE
CALL "OR-CURSOR-COLOR" USING OR-CC-MODE     *> green cursor (unchanged)
MOVE TU-ECHO-INTENSITY TO OR-INTENSITY     *> Normal, value 2 = CB-ANSWER-INTENSITY's value
CALL "OR-OPEN" USING OR-INTENSITY          *> open a Normal run (Intensity 2), LEFT OPEN
                                           *> — matches the answer; caller's ACCEPT echoes
                                           *> Normal (R3.1)
```

`TU-ECHO-INTENSITY` is a new `TU-` constant in `cobol/tui.cob`, `01 TU-ECHO-INTENSITY
BINARY-LONG VALUE 2`. It exists because `TU-QUERY-PROMPT` lives in `cobol/tui.cob` and
**cannot** see `cobol/cobotron.cob`'s `CB-ANSWER-INTENSITY` — the two are separate programs
with separate WORKING-STORAGE, so the echo run cannot reference the main program's constant
directly. `TU-ECHO-INTENSITY` holds the same Normal value (2) the answer run opens at, and
its declaration carries a comment that it **must stay equal to `CB-ANSWER-INTENSITY` in
`cobol/cobotron.cob`** so the echoed prompt and the streamed answer always match. (The
alternative — defining the shared value once in a small copybook that both `tui.cob` and
`cobotron.cob` COPY — would remove the two-place duplication; this design picks the `TU-`
constant as simpler and local, with the "keep both equal" comment as the guard. Either
choice compiles; whichever is used, the two values are documented to move together.)

`READ-QUERY` is unchanged: its existing `CALL "OR-CLOSE"` after the `ACCEPT` now closes the
**Normal** echo run instead of the Bright one. The newline between the label and the echo
stays a bare `DISPLAY TU-LF` (one `X"0A"`, content not an escape), so the router invariant is
untouched. Result:

- `USER:` label is Bright (R3.2) — opened and closed as a Bright run.
- The echoed query text is Normal (R3.1) — it lands inside the open Intensity-2 run, the
  same intensity the answer uses.
- `COBOTRON:` label stays Bright (R3.3) — `TU-ANSWER-LABEL` is unchanged (`OR-INTENSITY 3`).
- The streamed answer stays at `CB-ANSWER-INTENSITY = 2` (R3.4 "as in M8c"), so the echoed
  prompt and the answer share one Normal intensity and only the two labels are Bright — the
  user-visible intent. `TU-ECHO-INTENSITY` and `CB-ANSWER-INTENSITY` must stay equal.
- Color off (R3.5): `OR-OPEN`/`OR-CLOSE` write nothing when `UI-COLOR-SWITCH` is off, so the
  echo carries no escape byte and the split run is invisible in Plain_Mode.

`TU-PROMPT PIC X(5) VALUE "USER:"` and `TU-LF PIC X VALUE X"0A"` are unchanged. The Streamer
is not touched (R3 is a `TU-QUERY-PROMPT` styling change only).

## R5 — A blank line after each prompt and each answer

Both gaps are **scroll-region content** — a single `X"0A"` `DISPLAY` emitted by the main
program, not a header row, so they scroll with the conversation (R5.3, R5.4). The existing
`CB-NL PIC X VALUE X"0A"` is reused; no new data item.

- **After the echoed query, before the Answer_Label (R5.1).** In `cobol/cobotron.cob`, after
  `READ-QUERY` returns and the turn is going to be answered (i.e. not a skipped `/new`/blank
  turn), and before `GENERATE-ANSWER` renders `TU-ANSWER-LABEL`, emit one
  `DISPLAY CB-NL WITH NO ADVANCING` in TUI_Mode. The natural home is at the very top of
  `GENERATE-ANSWER`'s TUI branch, just before the existing `CALL "TU-ANSWER-LABEL"` — guarded
  by `IF UI-MODE = "T"` so Plain_Mode is untouched. The cursor is already at column 0 of a
  fresh line after `READ-QUERY`'s `OR-CLOSE`, so one newline produces one blank row, then the
  Answer_Label lands below it.
- **After the answer completes, before the next User_Label (R5.2).** `GENERATE-ANSWER`'s TUI
  tail today is:

  ```cobol
  IF UI-MODE = "T"
      CALL "OR-CLOSE" END-CALL          *> end the answer's styled run
      DISPLAY CB-NL WITH NO ADVANCING   *> one line break off the last answer char
  END-IF.
  ```

  M8d adds a **second** `DISPLAY CB-NL WITH NO ADVANCING` here, so the tail becomes
  `OR-CLOSE` → `DISPLAY CB-NL` (end the answer's line) → `DISPLAY CB-NL` (the
  Conversation_Gap_Line). The next loop pass renders `TU-QUERY-PROMPT` below the blank row.

Both `DISPLAY CB-NL` sites are inside `IF UI-MODE = "T"`, so Plain_Mode stdout is byte-for-byte
the decoded answer with nothing added (R7.4). `CB-NL` is `X"0A"`, content not an escape, so
the router invariant is untouched. The Streamer (`cobol/streamer.cob`) is **not** changed —
the gaps are emitted by the caller around the Streamer's answer bytes, so its UTF-8 holdover
and word-wrap state are untouched and the answer wraps at exactly the same columns.

## R7 — Preserve the audited invariants

| Invariant | Why M8d holds it | Guard |
| --- | --- | --- |
| Router-only escapes (R7.1, R7.6) | The two gap rows are blank-by-numbering (no byte written); the Normal echo reuses `OR-OPEN`/`OR-CLOSE`; the logo reuses `OR-WRITE`/`OR-CURSOR-POS`; no new escape literal is added anywhere, and none outside `output-router.cob`. | `tests/python/test_m8b_router_scan.py` |
| No new Output_Router entry (R7.2) | Normal echo = existing `OR-OPEN` at Intensity 2; gaps = `DISPLAY CB-NL`; logo = existing `OR-WRITE`. No `ENTRY` added. | router scan + code review |
| No new foreign call / wrapper / C (R7.3, R7.7) | Only `DISPLAY`s, `MOVE`s, and wider `PIC` clauses change; no `CALL` to glibc/OpenBLAS, no `PF-`/`BL-` entry, no C source. | `tests/python/test_ffi_audit.py` |
| Plain_Mode byte parity (R7.4) | Every M8d addition is gated to TUI_Mode / `UI-COLOR-SWITCH = "Y"`; Plain_Mode stdout is the decoded answer bytes unchanged. | `tests/integration/m8-byte-parity.sh`, `tests/python/test_streamer_props.py` |
| `--no-color` / non-tty zero escape (R7.5) | The Normal echo run, the logo styling, and the panel all pass through the Color_Switch branch; the gaps are `X"0A"`, not escapes. | `tests/python/m8b_check_no_colour.py`, `tests/integration/m8b-no-colour.sh` |

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions
of a system — essentially, a formal statement about what the system should do. Properties
serve as the bridge between human-readable specifications and machine-verifiable correctness
guarantees.*

M8d is mostly geometry, terminal placement, and intensity edits, covered by the pty and
example checks in the Testing Strategy. Three pieces are pure, universally-quantified logic
and are tested as properties, reusing the existing M8b harnesses
(`tests/python/test_m8b_layout_props.py` driving `build/tui-layout-harness`;
`tests/python/test_m8b_router_props.py`; and the M8a byte-parity path). Each property test
runs a minimum of 100 iterations and is tagged `Feature: m8-ui-polish, Property N: <text>`.

### Property 1: Logo centering is a clamped floor-division of the display-column width

*For all* terminal widths `cols`, the left padding `TU-HEADER` applies to every New_Logo row
equals `max(0, (cols - Logo_Display_Width) / 2)` under COBOL integer truncation, where
`Logo_Display_Width` is the display-column width of the longest New_Logo row after trailing
blanks are removed, computed as the count of non-continuation UTF-8 bytes in the trimmed row
(equal to the number of terminal cells / code points); consequently when
`Logo_Display_Width < cols` the blank columns to the left and right of the logo differ by at
most one, and when `Logo_Display_Width >= cols` the left padding is zero. This holds for the
eight-row logo exactly as it held for the three-row logo.

**Validates: Requirements 1.5, 1.6, 1.7**

### Property 2: The scroll region is set exactly when a row remains below the pinned header

*For all* terminal row counts `r` and the Header_Height `h` (14), the runtime emits the
DECSTBM scroll-region sequence `ESC[{h+1};{r}r` (top = `h + 1`, bottom = `r`) when and only
when `r >= h + 1`, and emits no DECSTBM sequence when `r < h + 1`, in which case the
terminal's default full-screen region is left unchanged and the run continues without error.

**Validates: Requirements 6.2, 6.6**

### Property 3: Plain_Mode / `--no-color` byte parity and zero escape (regression guard)

*For all* ordered lists of emitted token ids, the Plain_Mode (or `--no-color`, or non-tty)
standard output equals, byte for byte, the all-at-once Tokenizer decode of that id list, with
no byte added or dropped and no `0x1B` escape byte — unchanged by the M8d logo, gap rows,
Normal echo, and geometry edits, all of which are gated to TUI_Mode with the Color_Switch on.
This subsumes the color-off clauses R1.9 (no escape around the logo) and R3.5 (no escape
around the echo).

**Validates: Requirements 7.4, 7.5, 1.9, 3.5**

## Error Handling

- **Terminal too short for the taller header.** `GET-TERM-SIZE` falls back to 24×80. With
  `CB-HEADER-HEIGHT = 14` a 24-row terminal still leaves rows 15..24 for the scroll region.
  When `UI-ROWS <= CB-HEADER-HEIGHT` (a terminal of 14 rows or fewer), the startup/`/new`/
  resize guard `UI-ROWS > CB-HEADER-HEIGHT` is false, no DECSTBM is emitted, the default
  full-screen region is left in place, and the run continues (R6.6).
- **Terminal narrower than the ~109-column logo.** `TU-LEFTPAD` clamps to 0 and the logo
  rows start at column 1; the terminal wraps any row wider than itself. This is the accepted
  limitation (R1.7); no runtime error.
- **Router write buffer.** If only one of the two `OR-TEXT` declarations were widened, the
  callee would read past the caller's storage on a ~298-byte row. The design requires both
  to be `PIC X(320)` in the same task; the pinned-header pty check (R8.1) renders the widest
  row whole and would show truncation if either was missed.
- **`PF-RAW-MODE` failure.** Unchanged from M8a/M8c: its `-1` Result_Code is ignored and the
  session continues with the terminal as-is; the launcher trap is the backstop.

## Invariants (mechanically guarded after every M8d edit)

- **Router-only escapes.** Every ANSI escape byte is written only inside
  `cobol/output-router.cob`; M8d adds none elsewhere. Guard:
  `tests/python/test_m8b_router_scan.py` (scans every `cobol/*.cob` except the router; does
  not scan the launcher).
- **No new foreign call / wrapper entry.** No `PF-`/`BL-` entry, no C. Guard:
  `tests/python/test_ffi_audit.py`.
- **Plain_Mode / `--no-color` byte parity and zero escape.** Guards:
  `tests/integration/m8-byte-parity.sh`, `tests/python/m8b_check_no_colour.py`.
- **Pinned-header invariant with the taller header.** The conversation scrolls only within
  rows 15..`UI-ROWS` and never writes a pinned-header row (1–14), which stay byte-identical
  as the conversation scrolls. Guard: `tests/python/m8b_check_pinned_header.py`.

## Testing Strategy

Dual approach: fast COBOL/Python property and example tests for the pure logic, and
pseudo-terminal integration checks that drive the real binary (checkpoint/gate cost, model
loading). Everything runs through `make`. M8d extends the existing M8b/M8c drivers rather than
inventing new harness machinery; the shared pty helper `tests/python/m8b_pty.py` and screen
model `tests/python/m8b_screen.py` are reused.

### Property tests (fast, per task — no model)

- **Property 1** extends `tests/python/test_m8b_layout_props.py` (driving
  `build/tui-layout-harness`, which calls the real `TU-HEADER` with the Color_Switch on and
  parses the CUP columns of the logo rows). Changes: the harness and the `property_1_centering`
  assertion read **eight** logo-row CUPs instead of three (`1 <= row <= 8`, `len(pads) == 8`);
  the `logo_width()` reference reads the eight `BN-LOGO` literals from `banner.cpy` and already
  counts code points (display columns), so it is correct for the `█`/`░` glyphs; `expected_pad`
  is unchanged. (R8.2, R8.3)
- **Property 2** extends the scroll-bounds property (`property_2_scroll_bounds` in
  `tests/python/test_m8b_layout_props.py`) for `Header_Height = 14`: `ESC[{h+1};{r}r`
  emitted iff `r >= h + 1`. The property is parameterised over `h`/`r`, so it already covers
  14; the M8d example rows use `h = 14`. (R8.3)
- **Property 3** is the existing M8a byte-parity check (`tests/integration/m8-byte-parity.sh`
  and `tests/python/test_streamer_props.py`), re-run unchanged to prove the M8d edits did not
  regress Plain_Mode. (R8.6)

### Integration / pty checks (checkpoint — model loading)

- **R8.1 — `tests/python/m8b_check_pinned_header.py`** (+ `tests/python/m8b_pty.py`
  `read_logo_rows`/`logo_width`/`expected_left_pad`): read **eight** logo rows (drop the
  `range(1, 4)` → `range(1, 9)`; `read_logo_rows` returns eight), assert rows 1–8 are
  byte-identical across two answers (pinned), assert the Logo_Gap_Line (row 9) and
  Panel_Gap_Line (row 14) are blank and byte-identical across answers, and keep the centering
  assertion `pad == int((80 - logo_width) / 2)` with `logo_width` the longest eight-row
  display width. Rebuild the pre-feature (prove-it-bites) transcript with eight rows.
- **R8.4 — `tests/python/m8b_check_scroll_region.py`**: `HEADER_HEIGHT` 7 → **14**,
  `SCROLL_TOP = HEADER_HEIGHT + 1` → **15**; assert the DECSTBM set is `ESC[15;24r`, the
  pinned rows 1..14 carry no conversation text, and the conversation (`USER:`/`COBOTRON:` and
  each blank Conversation_Gap_Line) lands only on rows 15..24. Also assert the live panel row
  is 12 (`tests/python/m8b_check_live_panel.py` follows the geometry from the screen model;
  its expected panel row changes 6 → 12).
- **R8.5 — new prompt-intensity pty check** `tests/python/m8d_check_prompt_intensity.py` +
  `tests/integration/m8d-prompt-intensity.sh`, reusing `ModelPty` and the `Screen` model: a
  colour-on run asserts the `USER:` label and the `COBOTRON:` label are wrapped in the Bright
  SGR (Intensity 3, `1;<fg>`), and the echoed query text is wrapped at the **same** intensity
  as the answer text — both the echo (its Normal `TU-ECHO-INTENSITY` run) and the answer (its
  `CB-ANSWER-INTENSITY` run) in the Normal SGR (Intensity 2, SGR 22) — proving the echo
  intensity equals the answer intensity and only the two labels are Bright (R3.1–R3.4). First
  proves the assertion FAILS on a pre-feature transcript where the echo is Bright
  (prove-it-bites).
- **ctrl-c / teardown checks** `tests/python/m8c_check_ctrl_c.py` and
  `tests/python/m8b_check_teardown.py` / `tests/python/m8c_check_cursor_colour.py`: these
  assert the teardown escape sequence and cooked-mode restore, which are geometry-independent;
  they follow the new geometry automatically from the screen model. The scroll-reset assertion
  (`ESC[r`) is unchanged.
- **R8.6 — `tests/python/m8b_check_no_colour.py`** and `tests/integration/m8-no-color.sh`:
  run unchanged (no `0x1B` byte anywhere), now also covering the Normal echo and the gap rows.
- **Router scan + FFI audit** (`tests/python/test_m8b_router_scan.py`,
  `tests/python/test_ffi_audit.py`): run unchanged; M8d adds no escape outside the router and
  no foreign call (R7.6, R7.7).

### Screen-model note

`tests/python/m8b_screen.py` already strips CSI, the two-byte `ESC7`/`ESC8`, and (from M8c)
OSC sequences, so the echo-run SGR, the CUP placements, and the green-cursor OSC are handled;
M8d adds no new escape shape, so the screen model needs no change for the gaps (blank rows) or
the Normal echo run (an SGR the model already strips for content and could expose for the
intensity-specific prompt-intensity assertion).

### Make targets (R8.7, R8.8)

Add `test-m8d-prompt-intensity` (a `build/cobotron` prerequisite, 180 s watchdog, prints
`M8D-PROMPT-INTENSITY TESTS: all passed` on success) wrapping `tests/integration/m8d-prompt-intensity.sh`,
and an aggregate **`test-m8d`** (the M8d_Gate) that builds `build/cobotron` once, then runs
one at a time (never a parallel COBOL build) and collects failures: the migrated M8b pty
checks (`test-m8b-pinned-header`, `test-m8b-live-panel`, `test-m8b-scroll-region`,
`test-m8b-teardown`, `test-m8b-launcher-kill`, `test-m8b-no-colour`), the M8c pty checks
(`test-m8c-cursor-colour`, `test-m8c-ctrl-c`), the migrated M8a TUI check (`test-m8-tui`), the
new `test-m8d-prompt-intensity`, the router-invariant scan (`test-m8b-router-scan`), the FFI audit
(`test-ffi-audit`), the layout and router property tests at the full profile
(`test_m8b_layout_props`, `test_m8b_router_props`), and the Plain_Mode byte-parity check
(`test-m8-byte-parity`). It prints `M8D TESTS: all passed` only when every one passes, and
`M8D TESTS: FAILED:<list>` with exit 1 otherwise. Each driver prints `<NAME> TESTS: all
passed` and exits 0 on success (R8.7).
