# Design Document

## Overview

M8b turns the M8a green-screen log into a full-screen application. The one headline change
is a **Pinned_Header**: the COBOTRON logo stays fixed and centered at the top for the whole
session, with a live tokens-per-second panel beneath it, while the conversation scrolls in a
region below. When the runtime stops — normal exit, error exit, or a kill — the full-screen
state is torn down and the terminal is returned to normal.

M8b is a layout change layered on the real M8a code. It does **not** rewrite the M8a modules;
it adds escape-sequence entries to the one program allowed to hold escape bytes, adds two
render entries to the TUI, and adds the full-screen wiring (startup, per-token panel rewrite,
teardown, resize) to the main program. The grounding facts, confirmed by reading the sources:

- **Output_Router** (`cobol/output-router.cob`, program-id `OUTPUT-ROUTER`, prefix `OR-`) is
  the only program that holds an escape byte: `01 OR-ESC PIC X VALUE X"1B"`. Its real entries
  today are `OR-OPEN(OR-INTENSITY)`, `OR-CLOSE`, `OR-WRITE(OR-TEXT OR-LEN OR-INTENSITY OR-NL)`,
  `OR-CURSOR(OR-CURSOR-SHAPE)` (shape 1 = steady block `ESC[2 q`, shape 0 = default `ESC[0 q`),
  and `OR-CLEAR` (`ESC[2J` then `ESC[H`). Each real entry ends with `GOBACK`; the helper
  paragraphs `OR-EMIT-OPEN/CLOSE/CURSOR/CLEAR` sit **after** the last `ENTRY` and are each
  gated by `IF UI-COLOR-SWITCH = "Y"`. `MAIN-ENTRY` returns cleanly.
- **Streamer** (`cobol/streamer.cob`, `STREAMER`, prefix `ST-`): releases only complete UTF-8
  characters, word-wraps at `UI-WRAP-WIDTH` (`UI-COLS - 1`) on word boundaries, chunks an
  over-long word, and flushes via `PF-FLUSH` after each feed. It holds no escape byte. M8b
  reuses it unchanged.
- **TUI** (`cobol/tui.cob`, `TUI`, prefix `TU-`): every byte it writes leaves through
  `OR-WRITE`/`OR-OPEN`; it holds no escape byte. It `COPY`s `banner.cpy` (the logo) and
  `ui-args.cpy` (the `OR-` argument mirrors), and reads `BL-THREAD-COUNT` for the Facts_Line.
  Existing entries: `TU-BANNER`, `TU-RULE`, `TU-QUERY-PROMPT`, `TU-ANSWER-LABEL`,
  `TU-LOADING-STEP`, `TU-PREFILL`, `TU-STATUS` (computes tok/s with a `> 0` zero-duration
  guard). Intensity codes: 1 Dim, 2 Normal, 3 Bright.
- **Main program** (`cobol/cobotron.cob`, `COBOTRON`, prefix `CB-`): `MAIN` runs `SCAN-ARGS`,
  validation, `SELECT-OUTPUT-MODE` (sets `UI-MODE`/`UI-COLOR-SWITCH`/`UI-THEME` from
  `PF-IS-TTY`), `GET-TERM-SIZE` (`PF-TERM-SIZE`; Fallback 24×80; `UI-WRAP-WIDTH = cols-1`),
  then `VALID-PARSE`. `VALID-PARSE` in TUI_Mode does `OR-CLEAR` + `TU-BANNER`, three bracketed
  load steps, then `RUN-REPL`; in Plain_Mode it does `BUILD-PROMPT` + `GENERATE-ANSWER` +
  `FINISH-OUTPUT`. `GENERATE-ANSWER` re-reads the size, reads `PF-CLOCK` into `CB-T0..CB-T3`
  (`CB-T2` is the decode-start timestamp), opens the answer run, runs `DECODE-STEP` until an
  ending condition, and on a normal end calls `SHOW-STATUS`. `EMIT-TOKEN` decodes one id and
  `CALL "ST-FEED"`s its bytes. `FINISH-OUTPUT` restores the Default_Cursor, `OR-CLOSE`s, and
  `PF-FLUSH`es. Error exits (`LOAD-*`, `FAIL-FORWARD`, degenerate logits, decode failure)
  `CALL "ST-ABORT"` then `STOP RUN` code 1 **without** `FINISH-OUTPUT`.
- **Launcher** (`scripts/cobotron-tui.sh`): `trap 'stty sane; printf "\033[0 q"' EXIT INT TERM HUP`,
  runs the binary as a waited-on child (not `exec`), directs its stderr off-screen.

### Hard constraints that shape everything below

- **No new foreign call.** Every OS touch stays on an existing `PF-`/`BL-` wrapper entry
  (`PF-CLOCK`, `PF-FLUSH`, `PF-TERM-SIZE`, `PF-IS-TTY`, `PF-RAW-MODE`, `PF-COOKED-MODE`,
  `PF-DISCARD-INPUT`, `BL-THREAD-COUNT`), and input stays a cooked `ACCEPT`. The only OS
  change in the launcher is two extra tokens inside its existing `printf` and `stty` — no new
  C symbol. The FFI audit (`tests/python/test_ffi_audit.py`) continues to enforce that
  `cobol/blas.cob` and `cobol/platform.cob` are the only bridge to the libraries.
- **No ncurses.** The full screen is drawn purely with ANSI escape sequences written through
  the Output_Router.
- **The router stays the only escape-byte holder in `cobol/`.** Every new escape sequence is
  added inside `cobol/output-router.cob`; the launcher trap is the one permitted exception
  (requirement 6.6), and the router-invariant scan excludes the launcher (requirement 6.7).
- **Plain_Mode is untouched.** All new behaviour is under `IF UI-MODE = "T"` and the
  Color_Switch gate, so a piped or `--no-color` run keeps the M8a one-shot byte-parity
  contract and writes zero escape bytes.

## Architecture

```mermaid
flowchart TD
    subgraph main["cobol/cobotron.cob (COBOTRON, CB-)"]
        VP["VALID-PARSE (TUI)\nOR-ALT-ENTER, OR-CLEAR,\nTU-HEADER, OR-SCROLL-REGION,\nOR-CURSOR-POS to scroll top"]
        REPL["RUN-REPL\nexit / blank / /new / query"]
        GEN["GENERATE-ANSWER\nresize check + redraw"]
        DEC["DECODE-STEP / EMIT-TOKEN\nper-token panel rewrite"]
        TD["TEARDOWN-FULLSCREEN\n(run-once)"]
    end

    subgraph ui["M8 modules"]
        OR["OUTPUT-ROUTER (OR-)\n+ OR-ALT-ENTER/LEAVE,\nOR-SCROLL-REGION/RESET,\nOR-CURSOR-POS, OR-CURSOR-SAVE/RESTORE\n(the only ESC-byte holder)"]
        TU["TUI (TU-)\n+ TU-HEADER, TU-STATS-PANEL"]
        ST["STREAMER (ST-)\nunchanged"]
    end

    subgraph wrap["existing wrappers (unchanged)"]
        PF["PLATFORM (PF-)\nclock, flush, term-size,\nis-tty, raw/cooked, discard"]
        BL["BLAS (BL-)\nthread-count"]
    end

    L["scripts/cobotron-tui.sh\ntrap: stty sane; ESC[r ESC[?1049l ESC[0 q"]

    VP --> REPL --> GEN --> DEC
    REPL --> TD
    GEN --> TD
    VP -->|alt/clear/header/region| OR
    TU --> OR
    DEC -->|save/pos/write/restore| OR
    DEC -->|bytes| ST
    TD --> OR
    VP --> PF
    GEN --> PF
    DEC --> PF
    TU --> BL
    L -. backstop on kill .-> OR
```

Shared UI state stays in the one `EXTERNAL` record `cobol/copy/ui-state.cpy`
(`UI-MODE`, `UI-COLOR-SWITCH`, `UI-THEME`, `UI-ROWS`, `UI-COLS`, `UI-WRAP-WIDTH`), written once
by the main program and read by the router, streamer, and TUI. **M8b adds no field to
UI-STATE** — see Data Models for why the layout numbers are constants, not shared state.

### Full-screen lifecycle

```mermaid
flowchart TD
    A[VALID-PARSE TUI_Mode] --> B[OR-ALT-ENTER; set CB-FS-ACTIVE = Y]
    B --> C[OR-CLEAR]
    C --> D[TU-HEADER: centered logo + initial panel + separator rule]
    D --> E{UI-ROWS > Header_Height?}
    E -- yes --> F[OR-SCROLL-REGION (Header_Height+1, UI-ROWS)]
    E -- no --> G[skip region; default full-screen scroll]
    F --> H[OR-CURSOR-POS to scroll-top row]
    G --> H
    H --> I[intro lines + load steps land in scroll region]
    I --> J[RUN-REPL]
    J -->|query| K[GENERATE-ANSWER: resize check, stream, per-token panel]
    J -->|/new| L[reset; OR-CLEAR; TU-HEADER; OR-SCROLL-REGION; cursor to scroll top]
    J -->|exit| M[TEARDOWN-FULLSCREEN then exit 0]
    K --> J
    L --> J
```

## Components and Interfaces

### Output_Router — new entries (requirement 6)

All six new sequences live inside `cobol/output-router.cob` and nowhere else in `cobol/`.
Each new `ENTRY` ends with `GOBACK`; its helper paragraph sits after the last `ENTRY` (joining
the existing `OR-EMIT-*` helpers) and is gated by the same `IF UI-COLOR-SWITCH = "Y"` branch,
so with colour off the entry writes no byte. This reuses the one escape byte `OR-ESC` already
declared; the `?`, `[`, `r`, `H`, `h`, `l`, and `7`/`8` characters are the only new escape
payload added to the tree.

| Entry | Arguments | Bytes emitted (colour on) | Requirement |
| --- | --- | --- | --- |
| `OR-ALT-ENTER` | none | `ESC[?1049h` (enter Alternate_Screen) | 6.1, 6.4, 1.1 |
| `OR-ALT-LEAVE` | none | `ESC[?1049l` (leave Alternate_Screen) | 6.1, 6.4, 8.1 |
| `OR-SCROLL-REGION` | `OR-TOP OR-BOTTOM` | `ESC[{top};{bottom}r` (DECSTBM) | 6.1, 6.4, 1.3 |
| `OR-SCROLL-RESET` | none | `ESC[r` (reset region to full screen) | 6.1, 6.4, 8.1 |
| `OR-CURSOR-POS` | `OR-ROW OR-COL` | `ESC[{row};{col}H` (CUP) | 6.1, 6.4, 3.1 |
| `OR-CURSOR-SAVE` | none | `ESC7` (DECSC) | 6.1, 6.4, 4.3 |
| `OR-CURSOR-RESTORE` | none | `ESC8` (DECRC) | 6.1, 6.4, 4.3 |

COBOL / ANSI notes (one line each, in the house style, because the maintainer does not read
COBOL):

- `OR-SCROLL-REGION` and `OR-CURSOR-POS` build their digit parameters the way `tui.cob`
  already builds the Facts_Line and the status line: move each `BINARY-LONG` into a
  numeric-edited `PIC Z(4)9` field, `MOVE` that to a plain `PIC X` field so `FUNCTION TRIM`
  drops the leading-zero padding to a bare decimal, then `STRING` the pieces (`OR-ESC`, `"["`,
  the trimmed top, `";"`, the trimmed bottom, `"r"`) `WITH NO ADVANCING` into one unbroken
  run. The CB-SEC-ED / TU-TPS-ED idiom; no new technique.
- `ESC7`/`ESC8` (DECSC/DECRC) are **two-byte** sequences — `OR-ESC` followed by the literal
  `'7'`/`'8'` — **not** CSI sequences (there is no `[`). Per the DEC spec DECSC/DECRC save and
  restore the cursor position **and** the current SGR (colour/attributes) together. That
  second fact is load-bearing twice: (a) the pty test's CSI-stripping regex only matches
  `ESC[...`, so it must be extended to also strip `ESC7`/`ESC8` and the new CSI forms (see
  Testing Strategy); and (b) an `ESC8` restore re-establishes the answer run's SGR after the
  panel rewrite, so the streamed answer keeps its Theme colour even before the explicit
  re-`OR-OPEN`.
- Every helper tests `IF UI-COLOR-SWITCH = "Y"` and writes nothing otherwise, exactly like
  `OR-EMIT-OPEN`; this is the single switch that satisfies requirement 6.3 / 10.2.

#### Caller-side mirrors — `cobol/copy/ui-args.cpy`

The argument-bearing entries need caller-side `WORKING-STORAGE` mirrors (an `ENTRY` parameter
must be a `LINKAGE` item, so each caller owns matching storage to pass `BY REFERENCE`). Add to
the Output_Router block of `ui-args.cpy`:

```cobol
01  OR-TOP        BINARY-LONG.
01  OR-BOTTOM     BINARY-LONG.
01  OR-ROW        BINARY-LONG.
01  OR-COL        BINARY-LONG.
```

`OR-ALT-ENTER`, `OR-ALT-LEAVE`, `OR-SCROLL-RESET`, `OR-CURSOR-SAVE`, and `OR-CURSOR-RESTORE`
take no argument, so they get no mirror (as `OR-CLOSE`/`OR-CLEAR` have none today). The router
declares the same four names in its own `LINKAGE SECTION`.

### TUI — new entries (requirements 2, 4)

Both new entries keep the TUI's invariant: every byte leaves through `OR-WRITE`/`OR-CURSOR-POS`
and the TUI holds no escape byte of its own.

**`TU-HEADER`** renders the whole Pinned_Header and the initial panel:

1. Compute the Logo width = the maximum over the six `BN-LOGO-ROWS` of
   `FUNCTION LENGTH (FUNCTION TRIM (BN-LOGO-ROWS (i) TRAILING))` — the longest trimmed row,
   about 51 columns, **not** the 64-character field width.
2. Compute the left pad `TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2` (COBOL integer divide
   truncates toward zero, giving the floor for non-negative operands), clamped to 0 when the
   logo is at least as wide as the terminal (requirement 2.2, 2.3).
3. For each logo row `i` in 1..6: `OR-CURSOR-POS (i, TU-LEFTPAD + 1)` then `OR-WRITE` the
   trimmed row at Bright (Intensity 3). Row 6 of the art is blank, so it renders as an empty
   spacer row — a natural gap between the logo and the panel.
4. Render the initial Live_Stats_Panel at the panel row by delegating to `TU-STATS-PANEL`
   with both throughputs 0 (no counter data yet, requirement 4.7).
5. Draw one Dim separator rule on the separator row via `OR-CURSOR-POS` + the existing rule
   text, so the header reads as a block distinct from the scroll region.

The former Title_Bar, model name, Facts_Line, and Ready_Line are **not** part of the pinned
header; they are written once as ordinary intro text into the scroll region at startup (after
the cursor is positioned into the region), reusing `TU-RULE` and an intro helper built from
the existing `BN-TITLE`/`BN-MODEL` data. Decision, stated so it is not mistaken for an
omission: folding the title/facts/ready into the pinned header would inflate `Header_Height`
and shrink the scroll region for no functional gain, so the pinned header is kept minimal (the
logo, the live panel, and a rule) and the descriptive lines scroll away with the first answers,
exactly as they do in M8a.

**`TU-STATS-PANEL USING TU-PREFILL-TPS TU-DECODE-TPS`** (both `COMP-2`) rewrites the panel in
place:

1. `OR-CURSOR-POS (panel-row, 1)`.
2. Format each throughput into a **fixed-width** field with a fixed number of decimals
   (`PIC Z(5)9.99` trimmed into a fixed layout such as `"prefill: NNN.NN tok/s   decode: NNN.NN tok/s"`
   padded to a known column count). The fixed width is deliberate: rewriting a fixed-width line
   overwrites the previous figures byte-for-byte, so a shorter number never leaves a stale
   digit behind and **no erase-to-end-of-line escape is needed** (keeping the new-escape set to
   exactly the seven entries above).
3. `OR-WRITE` the line at the Theme colour (Normal Intensity 2, or no styling when the
   Color_Switch is off, requirement 4.4 / 4.5).

COBOL note: `TU-HEADER`/`TU-STATS-PANEL` read `UI-COLS`/`UI-ROWS` from the `EXTERNAL` UI-STATE
and the logo from `banner.cpy` (already `COPY`d), so they need no new input; the row numbers
are the fixed layout constants defined in Data Models.

### Main program — full-screen wiring

The five concrete wiring changes, each mapped to its requirements, are worked out below. The
`CB-` data items they use are in Data Models.

#### 1. Startup (requirements 1, 2, 4.1, 11.1)

In `VALID-PARSE`, TUI_Mode branch, replace today's `OR-CLEAR` + `TU-BANNER` with the ordered
sequence:

1. `CALL "OR-ALT-ENTER"`; immediately `MOVE "Y" TO CB-FS-ACTIVE` (the flag that marks the
   alternate screen as entered, so teardown knows there is something to undo).
2. `CALL "OR-CLEAR"`.
3. `CALL "TU-HEADER"` (centered pinned logo + initial zeroed panel + separator rule) — this is
   the first thing on screen, at row 1 (requirement 1.2, 2.1).
4. If `UI-ROWS > CB-HEADER-HEIGHT`: `MOVE CB-HEADER-HEIGHT + 1 TO OR-TOP`,
   `MOVE UI-ROWS TO OR-BOTTOM`, `CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM`
   (requirement 1.3). Otherwise skip it entirely and leave the default full-screen region
   (requirement 1.4).
5. `OR-CURSOR-POS (CB-SCROLL-TOP, 1)` so the intro text and the three `TU-LOADING-STEP`
   "loaded …" lines land inside the scroll region, under the pinned header.

`UI-STATE` is already populated (`SELECT-OUTPUT-MODE` / `GET-TERM-SIZE` ran in `MAIN`), and
`TU-HEADER` only reads it plus `BL-THREAD-COUNT`, available pre-load, so the sequence is safe
before the load steps. Plain_Mode skips all of this (the branch is `IF UI-MODE = "T"`), so its
stdout stays byte-for-byte the answer.

#### 2. Per-token live-panel rewrite (requirements 4.2, 4.3, 5.4) — the tricky part

The panel must refresh during decode without disturbing the already-streamed answer bytes or
the Streamer's internal word-wrap column counter. The sequence runs in `DECODE-STEP`, in
TUI_Mode only, **after** `PERFORM EMIT-TOKEN` and `ADD 1 TO CB-EMITTED` (so it reflects the
token just streamed):

1. `CALL "PF-CLOCK" USING CB-LIVE-NOW` — reuse the existing clock wrapper; no new primitive.
2. `COMPUTE CB-LIVE-DECODE-SECS = CB-LIVE-NOW - CB-T2` — `CB-T2` is the decode-start timestamp
   already read at the top of `GENERATE-ANSWER`.
3. Guard and compute both figures:
   - decode: `IF CB-LIVE-DECODE-SECS > 0 AND CB-EMITTED > 0 THEN COMPUTE CB-LIVE-TPS = CB-EMITTED / CB-LIVE-DECODE-SECS ELSE MOVE 0 TO CB-LIVE-TPS`.
   - prefill: `COMPUTE CB-LIVE-PREFILL-SECS = CB-T1 - CB-T0` then
     `IF CB-LIVE-PREFILL-SECS > 0 AND CB-PROMPT-COUNT > 0 THEN COMPUTE CB-LIVE-PREFILL-TPS = CB-PROMPT-COUNT / CB-LIVE-PREFILL-SECS ELSE MOVE 0 TO CB-LIVE-PREFILL-TPS`.
4. `CALL "OR-CURSOR-SAVE"` — save the exact answer cursor position (and, per DECSC, the answer
   run's SGR).
5. `CALL "TU-STATS-PANEL" USING CB-LIVE-PREFILL-TPS CB-LIVE-TPS` — this `OR-CURSOR-POS`es to
   the panel row (row `CB-PANEL-ROW`, which lies in the pinned header, outside the scroll
   region) and `OR-WRITE`s the figures. Because the panel row is outside the scroll region and
   addressed with absolute CUP, writing it neither scrolls the conversation nor moves the
   logo.
6. `CALL "OR-CURSOR-RESTORE"` — return the cursor to the saved answer position (and SGR).
7. `CALL "OR-OPEN" USING CB-ANSWER-INTENSITY` — re-assert the answer's Normal Theme run. The
   panel's `OR-WRITE` emitted its own `ESC[0m` close, so this re-opens the run; `ESC8` already
   restored the SGR, so this is belt-and-suspenders and robust across terminals that treat
   DECRC's attribute restore differently.
8. `CALL "PF-FLUSH"` so the refreshed panel appears immediately.

Why the answer bytes and the Streamer are not disturbed, explicitly:

- The panel text **never goes through `ST-FEED`**. The Streamer's internal `ST-COL` word-wrap
  counter, its pending word, and its UTF-8 holdover are all untouched, so the answer continues
  to wrap at exactly the same columns as if the panel were never rewritten.
- The terminal cursor is returned to the exact answer position by `OR-CURSOR-SAVE` /
  `OR-CURSOR-RESTORE` (`ESC7`/`ESC8`), so the next `ST-FEED` resumes where it left off.
- The answer run's SGR is re-established twice over (the `ESC8` restore and the explicit
  re-`OR-OPEN`), so no colour from the panel bleeds into the answer and the answer loses no
  colour.

The panel is rewritten **once per emitted token**, which satisfies requirement 4.2's "at least
once per emitted token". When the Color_Switch is off, every `OR-` call in the sequence writes
nothing, so Plain_Mode and `--no-color` runs do the arithmetic but emit zero bytes
(requirement 4.5, 10.2).

#### 3. Full_Screen_Teardown (requirement 8)

Add a paragraph `TEARDOWN-FULLSCREEN`, guarded by `CB-FS-ACTIVE = "Y"` (something to undo) and
`CB-FS-TORNDOWN = "N"` (not already done), performing **in order**:

1. `CALL "OR-SCROLL-RESET"` (`ESC[r`) — reset the region **before** leaving the alternate
   screen (requirement 8.2).
2. `CALL "OR-ALT-LEAVE"` (`ESC[?1049l`).
3. `CALL "OR-CURSOR" USING CB-CURSOR-DEFAULT` — restore the Default_Cursor (shape 0), reusing
   the existing entry.
4. `CALL "OR-CLOSE"` — reset SGR to the terminal default.
5. `CALL "PF-FLUSH"` — the **final** step, so every restoration byte reaches the terminal
   before the process exits (requirement 8.3).

Then `MOVE "Y" TO CB-FS-TORNDOWN` so a later exit path cannot emit the restoration bytes a
second time (requirement 8.5). The paragraph is called:

- from `FINISH-OUTPUT` on the normal exit (before its existing cursor/close/flush, or folded
  into it — `FINISH-OUTPUT` becomes "if full-screen active, tear down; else the M8a
  cursor/close/flush"); and
- from each error-exit path (`LOAD-TOKENIZER`, `LOAD-WEIGHTS`, `INIT-ROPE`, `BUILD-PROMPT`,
  `FAIL-FORWARD`, the degenerate-logits refusal, the decode-failure path) **alongside** the
  existing `CALL "ST-ABORT"`, before `STOP RUN` code 1 (requirement 8.4), so an aborted run
  leaves no full-screen residue.

In Plain_Mode `CB-FS-ACTIVE` is never set to `"Y"` (the startup sequence is TUI-only), so
`TEARDOWN-FULLSCREEN` is a guarded no-op and Plain_Mode byte parity is untouched
(requirement 10).

#### 4. `/new` keeps the header pinned (requirement 7.4)

In `READ-QUERY`, the `/new` branch today does `RESET-CONVERSATION` + `OR-CLEAR` + `TU-BANNER`.
Change it to: `RESET-CONVERSATION`, then `OR-CLEAR`, then `TU-HEADER` (re-render the header at
the **same** top rows), then re-set the Scroll_Region to the current bounds
(`OR-SCROLL-REGION USING OR-TOP OR-BOTTOM`, or skip when `UI-ROWS <= CB-HEADER-HEIGHT`), then
`OR-CURSOR-POS (CB-SCROLL-TOP, 1)` back into the cleared scroll region, and reset the live
panel to zeros via `TU-STATS-PANEL`. Because `TU-HEADER` draws the logo at the identical row
range (1..6) every time, the logo stays pinned rather than being reprinted lower on the screen
— which is exactly what requirement 7.4 asks for. `OR-CLEAR` (`ESC[2J` + `ESC[H`) already
erases the whole screen, so no erase-below escape is introduced.

#### 5. Resize between answers (requirements 11.3–11.6)

`GENERATE-ANSWER` already calls `GET-TERM-SIZE` to re-read the size before each answer. Add
`CB-PREV-ROWS` / `CB-PREV-COLS` (seeded at startup). At the top of `GENERATE-ANSWER`, after
`GET-TERM-SIZE`, in TUI_Mode:

- If `UI-ROWS NOT = CB-PREV-ROWS OR UI-COLS NOT = CB-PREV-COLS`: the terminal was resized, so
  `OR-CLEAR` + `TU-HEADER` (recomputes the logo centering from the new `UI-COLS` and the
  trimmed logo width) + re-set the Scroll_Region with the new bounds (or skip it when
  `UI-ROWS <= CB-HEADER-HEIGHT`, requirement 11.6) + `OR-CURSOR-POS (CB-SCROLL-TOP, 1)`
  (requirement 11.4). Then update `CB-PREV-ROWS`/`CB-PREV-COLS`.
- Else leave the header and the region unchanged (requirement 11.5).

`Header_Height` does not depend on the terminal size (the logo is a fixed six-row block and
the panel is one row), so only the logo centering and the scroll-region bottom (`= UI-ROWS`)
are recomputed; both follow from `UI-COLS`/`UI-ROWS` and the fixed layout constants.

### Launcher (requirement 9)

Change the single trap line in `scripts/cobotron-tui.sh` from

```bash
trap 'stty sane; printf "\033[0 q"' EXIT INT TERM HUP
```

to

```bash
trap 'stty sane; printf "\033[r\033[?1049l\033[0 q"' EXIT INT TERM HUP
```

The order inside the `printf` is scroll-reset (`\033[r`), then alt-leave (`\033[?1049l`), then
the Default_Cursor reset (`\033[0 q`) — the same scroll-before-alt order the runtime's own
teardown uses, so a kill mid-answer leaves the terminal on its main screen with the region
reset and the default cursor, and the existing `stty sane` restores cooked/echo mode
(requirement 9.1). Everything else in the launcher is unchanged: the trap is installed before
the binary starts (9.2), the binary runs as a waited-on child, not `exec` (9.3), and its
stderr is directed off-screen (9.4). The launcher is the one non-Output_Router component
permitted to hold these escape sequences (requirement 6.6), and the router-invariant scan
excludes it (requirement 6.7). This is the only new OS-facing content in the launcher and it
adds no C symbol — it is two tokens inside an existing `printf`, consistent with
`foreign-calls.md`.

## Data Models

### UI-STATE — unchanged

`cobol/copy/ui-state.cpy` is **not** modified. The layout row numbers the main program and the
TUI both need are compile-time constants, not terminal-dependent state:

- The logo is a fixed six-row block (`BN-LOGO ... OCCURS 6` in `banner.cpy`), so its line count
  is a constant, not a function of the terminal.
- The Live_Stats_Panel is one row; the separator is one row.

Therefore `Header_Height` is a constant (8 = 6 logo rows + 1 panel row + 1 separator row), as
are the panel row (7 = logo rows + 1) and the first scroll-region row (9 = `Header_Height` + 1).
Only the logo left-pad (needs the trimmed logo width and `UI-COLS`) and the scroll-region
bottom (`= UI-ROWS`) vary with the terminal, and both are derived at render time from the
existing `UI-COLS`/`UI-ROWS`. Adding fields to `UI-STATE` for values that never change would
be coupling without benefit, so the constants are defined once in each program that needs them,
each with a one-line comment citing `banner.cpy`'s six-row logo (if the logo's height ever
changed, these constants move with it). This is the minimal choice.

### Main program — new `CB-` items

```cobol
*> Full-screen lifecycle flags.
01  CB-FS-ACTIVE          PIC X VALUE "N".   *> "Y" once OR-ALT-ENTER ran
01  CB-FS-TORNDOWN        PIC X VALUE "N".   *> "Y" once teardown ran (run-once)

*> Fixed layout constants (independent of terminal size; see banner.cpy, 6-row logo).
01  CB-LOGO-LINES         BINARY-LONG VALUE 6.
01  CB-HEADER-HEIGHT      BINARY-LONG VALUE 8.   *> 6 logo + 1 panel + 1 separator
01  CB-PANEL-ROW          BINARY-LONG VALUE 7.   *> logo lines + 1
01  CB-SCROLL-TOP         BINARY-LONG VALUE 9.   *> Header_Height + 1

*> Resize tracking across answers.
01  CB-PREV-ROWS          BINARY-LONG VALUE 0.
01  CB-PREV-COLS          BINARY-LONG VALUE 0.

*> Live-panel throughput scratch (COMP-2 = C double, matching TU-STATS-PANEL).
01  CB-LIVE-NOW           COMP-2.
01  CB-LIVE-DECODE-SECS   COMP-2.
01  CB-LIVE-PREFILL-SECS  COMP-2.
01  CB-LIVE-TPS           COMP-2.
01  CB-LIVE-PREFILL-TPS   COMP-2.
```

`CB-CURSOR-DEFAULT` (value 0, the Default_Cursor shape) already exists and is reused by the
teardown.

### `ui-args.cpy` — new `OR-` mirrors

`01 OR-TOP`, `01 OR-BOTTOM`, `01 OR-ROW`, `01 OR-COL`, all `BINARY-LONG`, added to the
Output_Router block (see Components and Interfaces).

### TUI — new `TU-` items

`TU-LEFTPAD`, `TU-LOGO-WIDTH`, `TU-ROW-WIDTH` (`BINARY-LONG`) for the centering arithmetic;
`TU-PREFILL-TPS`, `TU-DECODE-TPS` (`COMP-2`, the `TU-STATS-PANEL` `LINKAGE` parameters);
numeric-edited / fixed-width `PIC` fields for the panel line and the CSI digit building, in the
same style as the existing `TU-TPS-ED` / `TU-THREADS-ED`.

### The Output_Router escape set (data, for the invariant scan)

The complete set of escape byte literals that M8b introduces, all inside
`cobol/output-router.cob`, is: `ESC[?1049h`, `ESC[?1049l`, `ESC[{n};{m}r`, `ESC[r`,
`ESC[{n};{m}H`, `ESC7`, `ESC8`. The router-invariant scan (Testing Strategy) treats this set,
plus the M8a `ESC[`-prefixed SGR/cursor/clear sequences, as the literals no other `cobol/`
source may contain.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions
of a system — essentially, a formal statement about what the system should do. Properties serve
as the bridge between human-readable specifications and machine-verifiable correctness
guarantees.*

Most of M8b is terminal rendering, verified by the pseudo-terminal screen-model checks in the
Testing Strategy (requirement 12). The properties below cover the thin layer of M8b that is
pure, universally-quantified logic: the two layout computations, the throughput arithmetic, and
the Output_Router's escape-byte emission. They are tested with a small COBOL probe, the same
harness pattern M8a used for Output_Router Properties 6/7 (`tests/python/test_router_props.py`
driving `build/output-router-harness`).

### Property 1: Logo centering is a clamped floor-division

*For any* terminal width `cols` and logo width `w` (the length of the longest logo row after
trimming trailing spaces), the left padding the TUI applies to every logo row equals
`max(0, (cols - w) / 2)` under COBOL integer truncation; consequently when `w < cols` the blank
columns to the left and right of the logo differ by at most one, and when `w >= cols` the left
padding is zero.

**Validates: Requirements 2.2, 2.3, 11.3**

### Property 2: Scroll-region bounds are piecewise in (Header_Height, rows)

*For any* `Header_Height` `h` and terminal row count `r`, the runtime emits a DECSTBM
`ESC[{h+1};{r}r` exactly when `r >= h + 1`, and emits no scroll-region sequence (leaving the
terminal's default full-screen region unchanged) whenever `r <= h`.

**Validates: Requirements 1.3, 1.4, 11.6**

### Property 3: Throughput is a guarded count-over-duration

*For any* non-negative token count `n` and duration `d` in seconds, the reported tokens-per-second
figure equals `n / d` when `d > 0` and `n > 0`, and equals exactly `0` otherwise; in no case is a
division performed when `d <= 0` or `n = 0`.

**Validates: Requirements 4.6, 4.7, 5.1, 5.4, 5.5**

### Property 4: Colour off emits no new escape byte

*For any* new Output_Router request (`OR-ALT-ENTER`, `OR-ALT-LEAVE`, `OR-SCROLL-REGION` with any
top/bottom, `OR-SCROLL-RESET`, `OR-CURSOR-POS` with any row/column, `OR-CURSOR-SAVE`,
`OR-CURSOR-RESTORE`), when the Color_Switch is off the router output contains no `0x1B` byte.

**Validates: Requirements 1.6, 6.3, 10.2**

### Property 5: Colour on emits exactly the one defined sequence

*For any* new Output_Router request, when the Color_Switch is on the router output is exactly the
single escape sequence defined for that request and nothing else:
`OR-ALT-ENTER` → `ESC[?1049h`, `OR-ALT-LEAVE` → `ESC[?1049l`,
`OR-SCROLL-REGION(top,bottom)` → `ESC[{top};{bottom}r`, `OR-SCROLL-RESET` → `ESC[r`,
`OR-CURSOR-POS(row,col)` → `ESC[{row};{col}H`, `OR-CURSOR-SAVE` → `ESC7`,
`OR-CURSOR-RESTORE` → `ESC8`.

**Validates: Requirements 6.1, 6.4**

## Error Handling

- **Terminal size unreadable.** `GET-TERM-SIZE` already falls back to 80×24 on a non-zero
  `PF-TERM-SIZE` result and surfaces no error (requirement 11.2). The full-screen layout uses
  the fallback size unchanged.
- **No room for a scroll region.** When `UI-ROWS <= CB-HEADER-HEIGHT`, the startup, `/new`, and
  resize paths all skip `OR-SCROLL-REGION` and leave the terminal's default full-screen region,
  continuing in TUI_Mode without error (requirements 1.4, 11.6). The pinned header still renders;
  the conversation simply scrolls the whole screen.
- **Error exit after entering the alternate screen.** Every error-exit path
  (`LOAD-TOKENIZER`, `LOAD-WEIGHTS`, `INIT-ROPE`, `BUILD-PROMPT`, `FAIL-FORWARD`, the
  degenerate-logits refusal, the decode-failure path) calls `TEARDOWN-FULLSCREEN` alongside the
  existing `CALL "ST-ABORT"` before `STOP RUN` code 1, so an aborted run restores the main
  screen, the scroll region, the cursor, and the SGR (requirement 8.4). The run-once flag
  (`CB-FS-TORNDOWN`) makes a second teardown on a later path a no-op (requirement 8.5).
- **Kill mid-answer.** libcob exits on a caught signal without restoring termios (the M8a signal
  spike), and a `SIGKILL` cannot be caught at all. The Launcher trap is the backstop: on any
  exit it runs `stty sane` and emits scroll-reset + alt-leave + Default_Cursor, so a kill never
  strands the user on the alternate screen (requirement 9.1).
- **Division by zero.** The live panel and the final status line both guard every divisor with a
  `> 0` test before computing tokens-per-second and report 0 otherwise (Property 3), so no run
  divides by zero regardless of how fast the clock resolves (requirements 4.6, 5.5).
- **Plain_Mode isolation.** `CB-FS-ACTIVE` is never set in Plain_Mode, so teardown is a no-op and
  no full-screen byte can reach a piped or `--no-color` stdout; the panel arithmetic still runs
  but every `OR-` call writes nothing (requirement 10).

## Testing Strategy

### Dual approach

- **Property tests** verify the five pure properties above across many generated inputs.
- **Pseudo-terminal integration checks** verify the rendered full-screen behaviour with a
  terminal screen model (requirement 12), reusing the M8a pty harness pattern.
- **A static source scan** verifies the router invariant (requirement 6.7).
- **The FFI audit** verifies no new foreign call (requirement 5.2, 5.3).

### Property-based tests

Property-based testing applies to the pure layer only. The library is Hypothesis
(`tests/python/`), matching the existing M8a property suites; property tests are **not**
implemented from scratch. Each property runs a minimum of 100 iterations and is tagged with a
comment referencing its design property, in the format
`Feature: m8-full-screen, Property {n}: {property text}`.

Properties 1–3 (centering, scroll bounds, throughput) are pure arithmetic. A small COBOL probe —
either an extension of the existing `output-router-harness` or a sibling `tui-layout-harness`
built to `build/` — reads a case on standard input (`cols`, logo width, or `h`/`r`, or
`count`/`duration`), performs the same computation the runtime uses, and writes the result; the
Hypothesis test generates inputs, including the tiny-terminal edges (`cols` of 0/1, `r <= h`,
`d = 0`, `n = 0`), and compares against the reference computed in Python. The runtime (not the
test) is authoritative: a disagreement is a runtime defect, never a reference to "fix".

Properties 4–5 (the router escape bytes) extend the M8a `output-router-harness` with the seven
new verbs. The harness sets the `EXTERNAL` UI-STATE Color_Switch, invokes one verb with the given
arguments, and emits the exact bytes the router wrote. The Hypothesis test asserts, for Property
4, that a colour-off run contains no `0x1B`; and for Property 5, that a colour-on run equals
exactly the one defined sequence (with `OR-SCROLL-REGION`/`OR-CURSOR-POS` parameters formatted
from the generated integers), byte-for-byte.

### Pseudo-terminal integration checks (requirement 12)

Each check reuses the M8a pattern (`tests/integration/m8-tui.sh`, `m8-launch-kill.sh`): a bash
wrapper writes a venv-python pty helper that `os.openpty()`, `set_cooked(slave, rows, cols)`,
`subprocess.Popen`s the binary (or the launcher) with stdin/stdout on the slave and stderr to a
**separate** file, drives input reactively by waiting on `USER:` prompts, captures the pty
bytes, and asserts. Two harness upgrades over M8a:

- The CSI-stripping regex is extended to also strip `ESC7`/`ESC8` and the new CSI forms
  (`ESC[?1049h`, `ESC[?1049l`, `ESC[{n};{m}r`, `ESC[r`, `ESC[{n};{m}H`), so stripped text is
  clean for content assertions.
- A small **terminal screen model** in the helper tracks CUP (`ESC[{r};{c}H`), the DECSTBM
  region (`ESC[{top};{bottom}r` / `ESC[r`), and newline/scroll behaviour, placing printed bytes
  on a row/column grid so the pinned-header and scroll-region assertions can be made against a
  reconstructed screen.

The six checks, each its own `build/test-<name>`-style make target that runs the model once under
a 180-second watchdog and prints `<NAME> TESTS: all passed` on success (requirements 12.7, 12.8,
12.10, 12.11):

1. **pinned-header** (requirements 12.1, 12.2): feed the acceptance prompt, a second query, then
   `exit`. Via the screen model, assert the Logo occupies the same top rows (1..logo-line-count)
   and is byte-identical after the second answer as after the first. Under a known 80-column pty,
   assert each logo row's left pad equals `int((80 - logo_width) / 2)` with `logo_width` the
   longest trimmed row — proving centering, not just pinning.
2. **live-panel** (requirement 12.3): a prompt whose answer spans at least 8 tokens; assert the
   Live_Stats_Panel row is rewritten at least 2 distinct times during the one answer (count
   distinct panel contents at the panel row, or panel-row CUP-plus-figure updates, during
   decode).
3. **scroll-region** (requirement 12.4): assert a DECSTBM `ESC[...r` set appears before the first
   answer, and that all conversation text lands on rows within the region (via the screen model).
4. **teardown** (requirement 12.5): run to a normal `exit`; assert the capture leaves the
   Alternate_Screen (`ESC[?1049l`), resets the Scroll_Region (`ESC[r`), and restores the
   Default_Cursor (`ESC[0 q`), with the scroll-reset byte index before the alt-leave byte index,
   all before the process exits, and exactly one `ESC[?1049l` (run-once, requirement 8.5).
5. **launcher-kill** (requirement 12.6): reuse the `m8-launch-kill.py` approach — start the
   launcher under a pty, wait until at least one answer token appears, `SIGKILL` the launched
   child, wait for the launcher to exit; assert the pty is back on its main screen (no residual
   alternate-screen content), the Scroll_Region is reset, the Default_Cursor is restored, and
   termios is cooked with echo on.
6. **no-colour** (requirement 12.7): run with `--no-color`; assert the captured standard output
   contains no `0x1B` byte, including no Alternate_Screen or Scroll_Region escape byte.

### Router-invariant source scan (requirements 6.1, 6.2, 6.5, 6.7)

A check (a Python test under `tests/python/`, or a shell scan) reads every `cobol/*.cob` source
**except** `cobol/output-router.cob`, and fails if any of them contains an escape byte (`X"1B"`
or a raw `0x1B`) or any of the M8b escape literals (`?1049h`, `?1049l`, a DECSTBM `r` form, a CUP
`H` form, `ESC7`, `ESC8`). It does **not** scan `scripts/cobotron-tui.sh` (the launcher is the
one permitted exception, requirement 6.6). This proves the Output_Router remains the sole
escape-byte holder in `cobol/` after the new verbs are added.

### Aggregate gate and FFI audit

- An aggregate make target `test-m8b` (the M8b_Gate) runs all six pty checks plus the
  router-invariant scan, collecting failures and failing if any one fails (requirement 12.9),
  following the M8a `test-m8-tui-checks` aggregate pattern. Each driver builds to
  `build/test-<name>` and the Build_System is the entry point for every M8b test
  (requirement 12.10).
- The existing FFI audit (`tests/python/test_ffi_audit.py`) continues to prove that only
  `cobol/blas.cob` and `cobol/platform.cob` call the libraries and that M8b added no new wrapper
  entry (requirements 5.2, 5.3). The launcher's two-token `printf` change introduces no C symbol.

### Unit / example tests

Example-based checks cover the reused M8a REPL classification (exit / `/exit`, blank line, `/new`,
query) and the launcher's non-escape behaviour (child-not-`exec`, stderr off-screen, trap
installed before start). Plain_Mode byte parity and the one-shot `--prompt` contract are covered
by the reused M8a byte-parity checkpoint, confirming M8b changed neither (requirement 10).

## Requirements Mapping

| Requirement | Design element |
| --- | --- |
| 1 Enter full-screen on startup | Startup sequence in `VALID-PARSE` (OR-ALT-ENTER → OR-CLEAR → TU-HEADER → OR-SCROLL-REGION → OR-CURSOR-POS); Property 2 (bounds); Property 4 (colour-off gate) |
| 2 Pin and center the logo | `TU-HEADER` centering; fixed logo rows 1..6; Property 1 (centering); pinned-header pty check |
| 3 Stream in the scroll region | Cursor positioned into the region; reused Streamer (`UI-WRAP-WIDTH = cols-1`); scroll-region pty check |
| 4 Live tokens-per-second panel | `TU-STATS-PANEL`; per-token rewrite sequence; Property 3 (throughput); live-panel pty check |
| 5 Reuse existing timing only | `CB-T0..CB-T2` + `PF-CLOCK` reads; no new wrapper; Property 3; FFI audit |
| 6 Route every escape through the router | Seven new `OR-` entries + `ui-args.cpy` mirrors; Properties 4, 5; router-invariant scan |
| 7 Preserve the M8a read-eval loop | `RUN-REPL`/`READ-QUERY` reused; `/new` keeps the pinned header; example + pinned-header checks |
| 8 Tear down on every exit path | `TEARDOWN-FULLSCREEN` (ordered, run-once) from `FINISH-OUTPUT` and every error path; teardown pty check |
| 9 Launcher restores on a kill | Launcher trap extended to scroll-reset + alt-leave + cursor + `stty sane`; launcher-kill pty check |
| 10 Plain_Mode byte parity | `CB-FS-ACTIVE` never set in Plain_Mode; Color_Switch gate; Property 4; no-colour + byte-parity checks |
| 11 Honour terminal size and resizing | `GET-TERM-SIZE` reused; `CB-PREV-ROWS/COLS` resize check; Properties 1, 2 |
| 12 Full-screen pseudo-terminal tests | Six pty checks + `test-m8b` aggregate + 180s watchdog + `<NAME> TESTS: all passed` |
