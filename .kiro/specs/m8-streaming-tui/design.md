# Design Document

## Overview

M8 turns the M6 plain-text answer stream into an interactive green-screen demo without
changing any model math. The M6 runtime (`cobol/cobotron.cob`, program-id `COBOTRON`,
prefix `CB-`) already loads the tokenizer and weights, builds the RoPE tables, prefills a
chat prompt, decodes token by token, and — in `EMIT-TOKEN` — decodes each emitted id with
`TK-DECODE` and writes its UTF-8 bytes with `DISPLAY ... WITH NO ADVANCING` followed by
`PF-FLUSH`. M8 keeps every one of those steps and inserts three new concerns between the
decoder and standard output:

- an **Output_Router** (`cobol/output-router.cob`, program-id `OUTPUT-ROUTER`, prefix
  `OR-`): the one and only program that holds ANSI escape bytes. Everything styled passes
  through it; turning colour off is one branch inside it, not a second code path.
- a **Streamer** (`cobol/streamer.cob`, program-id `STREAMER`, prefix `ST-`): buffers each
  token's raw bytes, releases only complete UTF-8 characters, word-wraps at the terminal
  width minus one, flushes after each write, and distinguishes a line break it inserted
  from a newline the model produced.
- a **TUI** (`cobol/tui.cob`, program-id `TUI`, prefix `TU-`): draws the banner, the
  loading indicator, the query prompt, the prefill indicator, the answer label, and the
  status line, all through the Output_Router.

The main program `cobol/cobotron.cob` gains the mode selection, the interactive
read-eval loop, and the terminal-mode management; it composes the three new modules and
the existing operators, sampler, tokenizer, loader, and the two M2 wrappers by ordinary
COBOL `CALL`.

A hard design constraint shapes everything below: **M8 adds no new foreign call.** Every
OS interaction uses an existing Platform_Wrapper entry (`PF-IS-TTY`, `PF-TERM-SIZE`,
`PF-RAW-MODE`, `PF-COOKED-MODE`, `PF-DISCARD-INPUT`, `PF-CLOCK`, `PF-FLUSH`) and the one
BLAS_Wrapper entry `BL-THREAD-COUNT`. No new C, glibc, or OpenBLAS symbol is introduced,
and the FFI audit (`tests/python/test_ffi_audit.py`) continues to enforce that the two
wrappers are the only bridge to the libraries.

### Research and grounding

The design is grounded in the current tree, not in assumption:

- **M6 generator** (`cobol/cobotron.cob`): `GENERATE-ANSWER` brackets `PREFILL` with two
  `PF-CLOCK` reads into `CB-T0`/`CB-T1` and the decode loop with `CB-T2`/`CB-T3`; it keeps
  `CB-PROMPT-COUNT`, `CB-EMITTED`, and the reused logit buffer `CB-LOGITS`. `EMIT-TOKEN`
  is the single place answer bytes reach stdout. M8 edits `EMIT-TOKEN` to feed the
  Streamer and wraps `GENERATE-ANSWER` in the REPL. Every throughput M8 needs is already
  measured; M8 adds no timing code (R13.2).
- **Platform_Wrapper** (`cobol/platform.cob`, `docs/wrappers.md`): all seven entries M8
  needs already exist and already follow the Result_Code contract (0 ok, -1 on failure,
  outputs untouched on failure). `PF-RAW-MODE` runs `stty raw -echo` and `PF-COOKED-MODE`
  runs `stty sane` through the COBOL `SYSTEM` built-in; `PF-TERM-SIZE` returns `-1` when
  stdout is not a terminal.
- **BLAS_Wrapper** (`cobol/blas.cob`): `BL-THREAD-COUNT` returns the active OpenBLAS
  thread count for the Facts_Line.
- **Signal spike** (`spikes/NOTES.md`, 2026-11-23): libcob catches `SIGTERM`/`SIGHUP`,
  prints `caught signal`, runs its own cleanup, and exits with the signal number, but
  never restores termios set behind its back through `stty`. Terminal restoration on a
  kill is therefore the Launcher's job, done with a shell `trap 'stty sane'`. The spike's
  pty probe (`spikes/tty-signal-probe.py`) is the model for the launcher-kill test.
- **Build system** (`Makefile`): runtime operators are compiled to object modules
  (`build/obj/%.o`) and linked into `build/cobotron`; test drivers build to
  `build/test-<name>` with a temp-name-then-rename discipline; integration gates are shell
  scripts under `tests/integration/`. M8 follows all three patterns.

## Architecture

```mermaid
flowchart TD
    subgraph main["cobol/cobotron.cob (COBOTRON, CB-)"]
        PARSE["SCAN-ARGS + validate\n(+ --theme, --no-color, --no-tui)"]
        MODE["SELECT-OUTPUT-MODE\nPF-IS-TTY, flags"]
        SIZE["GET-TERM-SIZE\nPF-TERM-SIZE / fallback 80x24"]
        LOAD["load: TK-LOAD, WL-LOAD, RP-INIT\n(loading indicator in TUI)"]
        BANNER["TU-BANNER (TUI only)"]
        REPL["read-eval loop"]
        GEN["GENERATE-ANSWER\nPREFILL + DECODE + EMIT-TOKEN"]
    end

    subgraph ui["M8 modules"]
        OR["OUTPUT-ROUTER (OR-)\nthe only ESC-byte holder"]
        ST["STREAMER (ST-)\nUTF-8 holdover + word wrap"]
        TU["TUI (TU-)\nbanner, labels, status"]
    end

    subgraph wrap["existing wrappers (unchanged)"]
        PF["PLATFORM (PF-)\nis-tty, term-size, raw/cooked,\ndiscard-input, clock, flush"]
        BL["BLAS (BL-)\nthread-count"]
    end

    PARSE --> MODE --> SIZE --> LOAD --> BANNER --> REPL --> GEN
    GEN -->|per token bytes| ST
    ST -->|open/close style| OR
    TU --> OR
    MODE --> PF
    SIZE --> PF
    LOAD --> PF
    GEN --> PF
    ST --> PF
    BANNER --> BL
    REPL --> PF
```

Shared UI state lives in one `EXTERNAL` record (`cobol/copy/ui-state.cpy`), set once by
the main program and read by the router, streamer, and TUI — the same shared-global idiom
the tokenizer already uses with `TK-SHARED`. This avoids threading the mode, theme,
colour switch, and wrap width through every call.

### Main-loop control flow

```mermaid
flowchart TD
    A[parse + validate args] --> B{valid?}
    B -- no --> X[usage msg, exit 2]
    B -- yes --> C[PF-IS-TTY]
    C --> D{tty & not --no-tui?}
    D -- no --> P[Plain_Mode, color off]
    D -- yes --> T{--no-color?}
    T -- yes --> TUc[TUI_Mode, color off]
    T -- no --> TUon[TUI_Mode, color on]
    P --> L0[load model, one-shot --prompt path]
    TUc --> L1[loading indicator + banner]
    TUon --> L1
    L0 --> G0[GENERATE-ANSWER via Streamer plain] --> END0[exit 0]
    L1 --> RP[cooked mode; render Query_Prompt; read line]
    RP --> E{Exit_Command?}
    E -- yes --> R[cooked mode; OR reset; flush; exit 0]
    E -- no --> Q[build prompt ids; raw mode]
    Q --> PI[Prefill_Indicator; PREFILL]
    PI --> AL[Answer_Label; ST-BEGIN]
    AL --> DEC[DECODE loop: EMIT-TOKEN -> ST-FEED]
    DEC --> SE[ST-END; Status_Line]
    SE --> DI[PF-DISCARD-INPUT] --> RP
```

Plain_Mode keeps the M6 one-shot contract: it requires `--prompt`, answers once, and its
standard output is exactly the decoded answer bytes (now passed through the Streamer in
its plain configuration, which inserts no breaks and no escapes). TUI_Mode is the
interactive loop; `--prompt`, if given, is used as the first query, after which the loop
reads from stdin.

## Components and Interfaces

All three new modules are compiled to object modules (`build/obj/output-router.o`,
`build/obj/streamer.o`, `build/obj/tui.o`) with `OBJ_COBFLAGS` and linked into
`build/cobotron`, exactly as the forward-pass operators are. Each is free-format,
lowercase-kebab-named, with an UPPER-KEBAB program-id and a module-prefixed data name.
Every entry ends with `GOBACK` and all helper paragraphs sit after the last `ENTRY` (the
rule the M2 segfault taught, `spikes/NOTES.md`).

### Output_Router (`cobol/output-router.cob`, prefix `OR-`)

The only program in the tree that contains an ESC byte (`X"1B"`), the `"["`, the `"m"`,
and the SGR parameter numbers. Themes and intensities are a **data table**, not branching
logic. Callers pass text and an intensity code only; they never see an escape.

Entries:

| Entry | USING | Purpose |
| --- | --- | --- |
| `OR-OPEN` | `OR-INTENSITY` | If Color_Switch on: write the SGR sequence for the active Theme and this Intensity. If off: write nothing. Opens a styled run (used by the Streamer around the answer). |
| `OR-CLOSE` | (none) | If Color_Switch on: write the reset sequence `ESC[0m`. If off: write nothing. Closes the run so no styling persists (R2.4, R8.1). |
| `OR-WRITE` | `OR-TEXT OR-LEN OR-INTENSITY OR-NL` | Discrete styled element: `OR-OPEN`, write `OR-TEXT(1:OR-LEN)`, `OR-CLOSE`, then a newline when `OR-NL = "Y"`. Used by the TUI for banner lines, labels, rules, prompt. |

`OR-WRITE` is the single styled-write routine (R2.1); `OR-OPEN`/`OR-CLOSE` are the
open/close form for the one run the Streamer fills with content in between. Both forms
funnel every escape byte through this program.

The branch that honours no-colour is inside `OR-OPEN`/`OR-CLOSE`:

```
ENTRY "OR-OPEN" USING OR-INTENSITY.
    IF UI-COLOR-SWITCH NOT = "Y"
        MOVE 0 TO RETURN-CODE
        GOBACK           *> no escape byte written
    END-IF
    *> color on: ESC [ <params> m  where params = OR-SGR(theme, intensity)
    DISPLAY OR-ESC "[" FUNCTION TRIM(OR-SGR(UI-THEME, OR-INTENSITY)) "m"
            WITH NO ADVANCING
    MOVE 0 TO RETURN-CODE
    GOBACK.
```

SGR parameter table (the escape payload; `OR-ESC` is `PIC X VALUE X"1B"`):

| | Dim (1) | Normal (2) | Bright (3) | reset |
| --- | --- | --- | --- | --- |
| Green_Theme (1) | `2;32` | `22;32` | `1;32` | `0` |
| Amber_Theme (2) | `2;38;5;214` | `22;38;5;214` | `1;38;5;214` | `0` |
| White_Theme (3) | `2;37` | `22;37` | `1;37` | `0` |

Intensity numbers are the SGR attributes dim `2`, normal `22`, bold/bright `1`; the
foreground is green `32`, amber via the 256-colour code `38;5;214` (a truer amber than
plain yellow), white `37`. The router emits `ESC[` + payload + `m` and closes with
`ESC[0m`. The table is laid out as a VALUE'd `OR-SGR` indexed `(theme, intensity)` in the
router's `WORKING-STORAGE`:

```
01 OR-SGR-TABLE.
   05 FILLER PIC X(12) VALUE "2;32".        *> green dim
   05 FILLER PIC X(12) VALUE "22;32".       *> green normal
   05 FILLER PIC X(12) VALUE "1;32".        *> green bright
   05 FILLER PIC X(12) VALUE "2;38;5;214".  *> amber dim
   ... (9 entries) ...
01 OR-SGR REDEFINES OR-SGR-TABLE
         PIC X(12) OCCURS 3 OCCURS 3.       *> OR-SGR(theme, intensity)
```

**Router invariant (R2.5):** no other program or paragraph writes an escape byte. The
design keeps this true by putting the ESC literal and the `OR-SGR` table only in
`output-router.cob`; callers pass text + intensity and never a sequence. A repo grep for
`X"1B"` / `X'1B'` (and the `ESC`/`\033` forms) across `cobol/` that fails on any match
outside `output-router.cob` guards it mechanically, alongside the no-colour property.

### Streamer (`cobol/streamer.cob`, prefix `ST-`)

The hard part. It does **UTF-8 holdover** and **word wrap** at once, over a single pass of
the decoded bytes, and keeps enough state that the byte-parity reconstruction (R7.4) is
well defined.

Entries:

| Entry | USING | Purpose |
| --- | --- | --- |
| `ST-BEGIN` | (none) | Reset the state machine for a fresh answer; in TUI_Mode call `OR-OPEN` with Normal intensity (R12.3). |
| `ST-FEED` | `ST-IN ST-IN-LEN` | Consume one token's raw UTF-8 bytes; release complete characters with wrap applied; `PF-FLUSH` (R5.1, R5.2, R5.3, R5.5). |
| `ST-END` | (none) | Commit the pending word, write any trailing complete characters, in TUI_Mode `OR-CLOSE` + newline, then `PF-FLUSH` (R5.4). |
| `ST-ABORT` | (none) | In TUI_Mode `OR-CLOSE`; `PF-FLUSH` — used on an early/aborted exit so styling never bleeds (R8.1, R8.2). |

#### State (WORKING-STORAGE, persists across `ST-FEED` calls)

```
01 ST-CHAR.                          *> the character under assembly
   05 ST-CHAR-BYTES  PIC X(4).       *> up to a 4-byte UTF-8 char
01 ST-CHAR-HAVE      BINARY-LONG.    *> bytes accumulated into ST-CHAR, 0..4
01 ST-CHAR-NEED      BINARY-LONG.    *> bytes this char needs (from the lead byte), 0..4
                                     *> holdover across tokens = ST-CHAR-BYTES(1:ST-CHAR-HAVE)
                                     *> when ST-CHAR-HAVE < ST-CHAR-NEED (<= 3 bytes held)

01 ST-COL            BINARY-LONG.    *> characters already written on the current line
01 ST-WORD.                          *> the word being accumulated (no spaces/newlines)
   05 ST-WORD-BYTES  PIC X(65536).
01 ST-WORD-LEN       BINARY-LONG.    *> bytes in ST-WORD
01 ST-WORD-COLS      BINARY-LONG.    *> display columns in ST-WORD (characters)
01 ST-SEP            PIC X.          *> "Y" when one inter-word space is pending before ST-WORD
01 ST-BYTE           BINARY-LONG.    *> current byte value 0..255 (unsigned)
```

The holdover buffer is `ST-CHAR-BYTES(1:ST-CHAR-HAVE)` when a character is only partly
seen; it is at most 3 bytes (a 4-byte character with its lead byte and up to two
continuations seen, waiting for the last). It survives between `ST-FEED` calls, so a
character split across two tokens (R5.5) is assembled correctly.

#### Per-byte state machine

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> MidChar: lead byte, need>1\n(store, set NEED)
    Idle --> CharReady: ASCII byte (need=1)\nor last continuation
    MidChar --> MidChar: continuation, HAVE<NEED
    MidChar --> CharReady: continuation, HAVE=NEED
    CharReady --> Classify: complete char ready
    Classify --> Idle
```

Lead-byte decoding sets `ST-CHAR-NEED`:

| First byte pattern | Value range | `ST-CHAR-NEED` |
| --- | --- | --- |
| `0xxxxxxx` | 0x00–0x7F | 1 |
| `110xxxxx` | 0xC0–0xDF | 2 |
| `1110xxxx` | 0xE0–0xEF | 3 |
| `11110xxx` | 0xF0–0xF7 | 4 |
| `10xxxxxx` (stray continuation) | 0x80–0xBF | 1 (defensive: pass the byte through) |

A byte value is read with a 256-entry lookup or `FUNCTION ORD`; the ranges above are plain
`BINARY-LONG` comparisons. When `ST-CHAR-HAVE = ST-CHAR-NEED`, one complete character
`ST-CHAR-BYTES(1:ST-CHAR-NEED)` is handed to the classify step and `ST-CHAR-NEED`/`-HAVE`
reset to 0. At the end of `ST-FEED`, any `ST-CHAR-HAVE < ST-CHAR-NEED` leftover stays in
place as the holdover — nothing partial is ever released (R5.2).

#### Classify + wrap (per complete character)

Three classes, with explicit flags so a model newline is never mistaken for a wrap break:

- **word character** (anything that is not U+0020 space and not U+000A newline): append its
  bytes to `ST-WORD`, `ST-WORD-COLS + 1`. If a single word grows past `Wrap_Width`
  (R6.5), it must be chunked so that no rendered line exceeds `Wrap_Width` — including when
  the word began mid-line. The rule is: **a word longer than `Wrap_Width` always starts on
  a fresh line, then is chunked by `Wrap_Width` columns.** Concretely, if `ST-COL > 0` when
  the over-long word is to be laid down, first emit a **Streamer-inserted word-boundary
  break** (a newline) in place of the pending separator run, dropping that run and
  setting `ST-COL = 0` — this is exactly the R7.3 "break replaces the space" rule, so
  reconstruction turns it back into one space. Then, with the word at a fresh line start,
  write it in `Wrap_Width`-column chunks: write `Wrap_Width` columns, write a
  **Streamer-inserted mid-word break** (a newline), `ST-COL = 0`, and keep the remainder in
  `ST-WORD`, repeating until the remainder fits. Each mid-word break is the kind
  reconstruction deletes with no space. Because the word is moved to a fresh line before
  chunking and every chunk is at most `Wrap_Width` columns, **no rendered line ever exceeds
  `Wrap_Width`, even for a word longer than `Wrap_Width` that begins mid-line.**
- **space** (U+0020): a maximal run of spaces between content is held as a *pending
  separator run* of length `k` (`k >= 1`) — none of its bytes are written yet, only the
  count is kept. A space ends the pending word (commit it first if one is open), then grows
  the run. The run is resolved when the next word commits, when a model newline arrives, or
  when the stream ends:
  - **A word follows and the whole group fits** (`ST-COL + k + ST-WORD-COLS <= Wrap_Width`):
    write all `k` spaces literally (`ST-COL += k`), then the word. The run is preserved byte
    for byte.
  - **A word follows, the group does not fit, and `ST-COL > 0`**: emit one Streamer-inserted
    word-boundary break (a newline) *in place of the entire pending run*, `ST-COL = 0`, then
    write the word (an over-long word still chunks per R6.5). The `k` spaces are not written;
    reconstruction turns that one break back into exactly one space.
  - **A word follows, the group does not fit, and `ST-COL = 0`** (line start — the start of
    the stream or right after a model newline): do **not** emit a break (there is no
    preceding space to replace, and a break would open with a blank line). Drop the pending
    run and write the word at column 0 (an over-long word still chunks). Reconstruction
    reduces that leading run to zero.
  - **A model newline or the end of the stream follows** (no further word on this line): the
    pending run is trailing whitespace and is dropped; nothing is written for it.
  A run at a line start (`ST-COL = 0`) is resolved the same way against the first following
  word, so leading indentation that fits is preserved and a run that cannot fit is reduced
  rather than overflowing the line. **Documented consequence:** leading indentation before a
  word *longer* than the line is also dropped — an over-long word never fits, so its leading
  run takes the "does not fit" branch, and at `ST-COL = 0` that branch drops the run and then
  the word chunks. Net: leading and mid-line runs are preserved exactly when they lie within
  one rendered line; the only normalization is at a line end, no rendered line ever exceeds
  `Wrap_Width`, and a space run is never split across two lines.
- **model newline** (U+000A, a `0x0A` byte the model produced): commit the pending word
  (which resolves its own preceding run), drop any pending separator run that now sits before
  the newline (trailing whitespace is never written), write the `0x0A` **as answer content**,
  set `ST-COL = 0`. This is marked a model newline, **not** a wrap break, so reconstruction
  leaves it alone (R7.5).

Commit-word (resolve the pending separator run of `k` spaces together with the word) is
where the wrap decision — and the "a break replaces the run" rule (R7.3) — lives. The
single-space case is just `k = 1`:

```
COMMIT-WORD.                          *> resolve the pending run of k spaces + the word
    IF ST-WORD-LEN = 0 then clear the run (k := 0) and return (nothing to commit)
    IF ST-COL = 0
        IF k + ST-WORD-COLS <= Wrap_Width            *> leading run fits
            write k spaces; ST-COL = k; write ST-WORD (chunk if over-long)
        ELSE                                          *> does not fit at a line start
            write ST-WORD at column 0 (chunk if over-long); the k spaces are dropped
        END-IF
    ELSE   *> ST-COL > 0, a genuine mid-line word, k >= 1
        IF ST-COL + k + ST-WORD-COLS <= Wrap_Width
            write k spaces; ST-COL = ST-COL + k; write ST-WORD (chunk if over-long)
        ELSE
            write a Streamer-inserted WORD-BOUNDARY break (newline) in place of the run;
            ST-COL = 0; write ST-WORD (chunk if over-long)
        END-IF
    END-IF
    clear ST-WORD; clear the pending run (k := 0).
```

In the two fits branches the word is always within `Wrap_Width`, so it is written whole; a
word that reaches the chunking path (over-long, R6.5) only ever does so on a fresh line at
`ST-COL = 0`. A word-boundary break **replaces the pending inter-word separator run** (R7.3);
reconstruction turns that one break back into exactly one space. A mid-word break adds a byte
reconstruction removes. A model newline is content. These three are the only line breaks in
the stream, and the three dispositions make the R7.4 reconstruction well defined:

> take the Streamer output, strip escapes, turn each word-boundary break back into one
> space, delete each mid-word break, leave model newlines as-is ⇒ equals the all-at-once
> `TK-DECODE` of the full emitted id list up to a single trailing-whitespace normalization:
> a run the Streamer replaced with a word-boundary break reconstructs to one space, a run at
> a line start that did not fit reconstructs to zero, and a run before a model newline or at
> the end of the answer is dropped.

**Column width.** The model's answers are left-to-right single-width text, so the Streamer
counts one column per Unicode character (full grapheme/east-asian width is out of scope,
consistent with the fixed-model scope). A multi-byte character still counts as one column
and is never split mid-byte.

**Plain_Mode.** `ST-FEED` still runs the UTF-8 holdover so only complete characters are
written and a multi-byte glyph is never split across two flushes (R5.2), but it inserts
**no** wrap break and **no** escape: each complete character is written straight out and
`PF-FLUSH`ed. Because the net bytes are the decoded bytes in order with nothing added or
removed, Plain_Mode standard output equals the all-at-once detokenization byte for byte —
the authoritative R7.6 guard. `ST-BEGIN`/`ST-END` call no router entry in Plain_Mode.

The Streamer writes answer content with `DISPLAY ST-... WITH NO ADVANCING` — raw bytes,
never an escape — so the router invariant holds even though the Streamer writes directly.

### TUI (`cobol/tui.cob`, prefix `TU-`)

Pure presentation; every write goes through `OR-WRITE`. Entries: `TU-BANNER`,
`TU-LOADING-STEP` (`USING TU-STEP-NAME TU-SECONDS`), `TU-QUERY-PROMPT`, `TU-RULE`,
`TU-PREFILL` (`USING TU-PROMPT-COUNT`), `TU-ANSWER-LABEL`, `TU-STATUS` (`USING the five
counter/duration items`). The banner's ASCII-art logo and fixed text come from
`cobol/copy/banner.cpy` (pure data, below). `TU-BANNER` reads `BL-THREAD-COUNT` for the
Facts_Line and renders:

- Title_Bar between two Dim double-rule lines, carrying `COBOTRON`, `COBOL inference
  core`, `Llama 3.2 1B Instruct` at Bright (R9.2, R9.6, R9.7).
- Logo at Bright (R9.3).
- Facts_Line: `16 layers · 32 heads · context 2048 · N BLAS threads` (R9.4).
- Ready_Line stating the core is online, how to enter a query, and how to exit (R9.5).

`TU-STATUS` computes throughput from the existing M6 counters with the zero-duration guard
(see Data Models). `TU-LOADING-STEP` is called by the main program around each load step
with the elapsed seconds from `PF-CLOCK` (R10).

### Logo and banner data (`cobol/copy/banner.cpy`)

The Logo is a **static ASCII-art block baked in as COBOL literals**, never an external
`figlet` call at runtime. It is a copybook of `VALUE` lines the TUI renders, pure data:

```
01 BN-LOGO.
   05 FILLER PIC X(64) VALUE " ____ ___  ____   ___ _____ ____  ___  _   _".
   05 FILLER PIC X(64) VALUE "/ ___/ _ \/ __ ) / _ \_   _|  _ \/ _ \| \ | |".
   05 FILLER PIC X(64) VALUE "... (figlet-style block, one FILLER per row) ...".
01 BN-LOGO-ROWS REDEFINES BN-LOGO PIC X(64) OCCURS 6.
01 BN-TITLE     PIC X(64) VALUE "COBOTRON  -  COBOL inference core".
01 BN-MODEL     PIC X(64) VALUE "Llama 3.2 1B Instruct".
01 BN-RULE      PIC X(64) VALUE ALL "=".
```

The copybook is committed under `cobol/copy/` and COPYd only by `tui.cob`. No runtime
dependency on any art generator; `scripts/record-demo.sh` may use a tool to produce the
GIF, but nothing in the runtime shells out.

### No new foreign call — behaviour-to-entry mapping

| M8 behaviour | Existing entry used | New call? |
| --- | --- | --- |
| Is stdout a terminal? (R1.1, R1.2, R1.7) | `PF-IS-TTY` | no |
| Terminal rows/cols (R4.1, R4.3) | `PF-TERM-SIZE` | no |
| Raw/no-echo during generation (R14.1) | `PF-RAW-MODE` | no |
| Cooked/echo before reading a query / at exit (R14.2, R14.4) | `PF-COOKED-MODE` | no |
| Drop type-ahead between answers (R14.3) | `PF-DISCARD-INPUT` | no |
| Per-step loading elapsed / phase timing (R10.3, R13) | `PF-CLOCK` (already used in M6) | no |
| Flush each streamed write / at exit (R5.3, R5.4, R8.2) | `PF-FLUSH` | no |
| OpenBLAS thread count on the Facts_Line (R9.4) | `BL-THREAD-COUNT` | no |
| Read a query line | COBOL `ACCEPT` (no FFI) | no |

Reading a user line uses COBOL `ACCEPT` from the console, not a glibc call, so it needs no
wrapper. If any future behaviour appeared to require a new glibc/OpenBLAS symbol, the
design would stop and flag it rather than add a call outside the two wrappers — but none
does.

## Data Models

### Shared UI state (`cobol/copy/ui-state.cpy`, `EXTERNAL`)

One shared-global record, written once by the main program after mode selection and read
by the router, streamer, and TUI. `EXTERNAL` gives every separately compiled program in
the run unit the same single storage instance (the `TK-SHARED` idiom). No `VALUE` clause
(not allowed on `EXTERNAL`); the runtime zero-fills it, and the main program sets the
fields before any UI call.

```
01 UI-STATE EXTERNAL.
   05 UI-MODE          PIC X.         *> "T" TUI_Mode, "P" Plain_Mode
   05 UI-COLOR-SWITCH  PIC X.         *> "Y" on, "N" off
   05 UI-THEME         BINARY-LONG.   *> 1 Green, 2 Amber, 3 White
   05 UI-ROWS          BINARY-LONG.   *> terminal rows
   05 UI-COLS          BINARY-LONG.   *> terminal cols
   05 UI-WRAP-WIDTH    BINARY-LONG.   *> UI-COLS - 1 (R4.4)
```

### New CLI flags (extend the `CB-CONFIG` record in `cobol/cobotron.cob`)

| Flag | Field | Default | Notes |
| --- | --- | --- | --- |
| `--theme green\|amber\|white` | `CB-THEME` BINARY-LONG + `CB-HAS-THEME` | Green (1) | invalid value ⇒ usage msg naming `--theme`, exit 2 (R3.6) |
| `--no-color` | `CB-HAS-NO-COLOR` PIC X | "N" | forces Color_Switch off (R1.5) |
| `--no-tui` | `CB-HAS-NO-TUI` (already present in M6) | "N" | forces Plain_Mode (R1.3) |

`--theme` is parsed in `SCAN-ARGS` as a value flag (the same `GET-VALUE` path the other
value flags use) and validated against the three literals with an `EVALUATE`; any other
value takes the existing `FAIL-WITH-MSG` path (exit 2).

### Caller-side argument mirrors (`cobol/copy/ui-args.cpy`)

The router/streamer/TUI entries declare their `USING` items in their own `LINKAGE
SECTION`; a caller must own matching `WORKING-STORAGE` to pass them `BY REFERENCE` (the
same split `tokenizer.cpy` documents). This copybook holds the `OR-`/`ST-`/`TU-` argument
records the main program and the test drivers pass, and is COPYd by `cobotron.cob` and the
M8 test drivers.

### Status-line throughput (R13, computed in `TU-STATUS`)

From the M6 counters only, no new measurement (R13.2):

```
prefill_secs = CB-T1 - CB-T0        decode_secs = CB-T3 - CB-T2
Prefill_Throughput    = (prefill_secs > 0) ? CB-PROMPT-COUNT / prefill_secs : 0   (R13.3, R13.5)
Generation_Throughput = (decode_secs  > 0) ? CB-EMITTED      / decode_secs  : 0   (R13.4, R13.5)
Context_Used          = CB-PROMPT-COUNT + CB-EMITTED   (reported against 2048)    (R13.1)
```

The zero-duration guard tests the duration `> 0` before dividing and renders `0` (or
`n/a`) otherwise, so no run divides by zero (R13.5). Durations and counts are `COMP-2`/
`BINARY-LONG` as in M6; throughput is `COMP-2` rendered with a fixed-decimal edited
picture like M6's `CB-SEC-ED`.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid
executions of a system — a formal statement about what the system should do. Properties
bridge the human-readable spec and machine-verifiable guarantees.*

These properties apply squarely to the Streamer and the Output_Router: both are pure
transformations of a byte/character stream with universal properties over a large input
space (arbitrary token splittings, arbitrary wrap widths, arbitrary intensities).
They are exercised through thin COBOL harnesses driven by a Python `hypothesis` test, the
same pattern the tokenizer and BLAS property tests already use (`build/*-harness` driven
by `tests/python/*`). The TUI, the banner, the loading/ status rendering, the launcher,
and the terminal-mode sequencing are rendering/wiring and are covered by example and
integration tests in the Testing Strategy, not by properties.

### Property 1: UTF-8 holdover never splits a character

*For any* ordered list of token byte-slices whose concatenation is valid UTF-8, and any
way of splitting that concatenation across `ST-FEED` calls, every run of bytes the
Streamer releases ends on a UTF-8 character boundary, and the concatenation of all
released bytes equals the input concatenation.

**Validates: Requirements 5.2, 5.5**

### Property 2: Plain_Mode byte parity (authoritative)

*For any* ordered list of emitted token ids, the Plain_Mode Streamer output equals, byte
for byte, the all-at-once `TK-DECODE` of that id list, with no byte added and no byte
dropped, and contains no `0x1B` byte.

**Validates: Requirements 7.1, 7.2, 7.6**

### Property 3: TUI reconstruction round-trip

*For any* answer character stream and any Wrap_Width ≥ 1, taking the TUI-mode Streamer
output, stripping every escape sequence, turning each Streamer-inserted word-boundary
break back into exactly one space, deleting each Streamer-inserted mid-word break, and
leaving model newlines as content, yields exactly the input character stream.

**Validates: Requirements 7.3, 7.4, 7.5, 5.4**

### Property 4: Wrap width is never exceeded

*For any* answer text and any Wrap_Width ≥ 1, no rendered line of the TUI-mode Streamer
output exceeds Wrap_Width columns.

**Validates: Requirements 6.1, 6.4, 4.4**

### Property 5: Words are not split unless longer than the line

*For any* answer text and any Wrap_Width ≥ 1, every maximal word whose length is at most
Wrap_Width appears unbroken on a single line, and a word longer than Wrap_Width is broken
only at Wrap_Width.

**Validates: Requirements 6.2, 6.3, 6.5**

### Property 6: Colour-off writes no escape byte

*For any* text and any Intensity, when the Color_Switch is off the Output_Router output
contains no `0x1B` byte and equals the given text.

**Validates: Requirements 2.2**

### Property 7: Styled runs always reset

*For any* text and any Intensity, when the Color_Switch is on the Output_Router frames the
text with the active Theme/Intensity sequence and ends the run with the reset sequence
`ESC[0m`, so no styling persists past the written text.

**Validates: Requirements 2.3, 2.4, 8.1**

### Property 8: Throughput is finite for any duration

*For any* non-negative prompt/emitted counts and any non-negative prefill/decode durations
including zero, `TU-STATUS` produces a finite throughput value, equal to count ÷ duration
when the duration is positive and to the guard value when the duration is zero.

**Validates: Requirements 13.3, 13.4, 13.5**

## Error Handling

- **Terminal size unreadable.** `PF-TERM-SIZE` returns `-1` when stdout is not a terminal
  or the ioctl fails; the main program then uses the Fallback_Size 80×24 and
  `Wrap_Width = 79` (R4.2). In TUI_Mode this is unusual (TUI_Mode requires a tty) but the
  fallback keeps rendering defined.
- **Invalid `--theme`.** Caught in validation before any load, routed through the existing
  `FAIL-WITH-MSG` (message names `--theme`, exit 2) (R3.6). No model cost on a mistyped
  flag, matching M6.
- **Wrapper failure during a session.** `PF-RAW-MODE`/`PF-COOKED-MODE`/`PF-DISCARD-INPUT`
  return `-1` on a non-zero `stty`/`tcflush`; the main program treats a raw-mode failure
  as non-fatal (continues with the terminal as-is) and always attempts `PF-COOKED-MODE`
  before exit so the terminal is restored on the normal path. The Launcher's `trap` is the
  backstop for abnormal exits.
- **Load failure.** Unchanged from M6: `TK-LOAD`/`WL-LOAD`/`RP-INIT` failures write a
  step-naming diagnostic to stderr and `STOP RUN` with code 1. In TUI_Mode the loading
  indicator has already named the step, so the failure is attributable.
- **Degenerate logits / forward failure.** Unchanged from M6 (code 1 with a diagnostic);
  before exiting, `ST-ABORT` is called so an in-progress styled run is reset and flushed
  (R8.1, R8.2).
- **Signal kill (SIGTERM/SIGHUP/SIGINT).** libcob does not restore termios
  (`spikes/NOTES.md`); restoration is the Launcher's `trap 'stty sane'`, not the binary's.
- **Incomplete trailing bytes at answer end.** The full emitted-id decode is valid UTF-8,
  so the holdover is normally empty at `ST-END`; if any bytes remain they are written
  as-is rather than dropped, so Plain_Mode byte parity (Property 2) is never violated.

## Testing Strategy

Dual approach: COBOL unit drivers and a Python property test for the pure Streamer/Router
logic (fast, per task, no model), and six shell/pty integration checks that drive the
whole binary and the Launcher (the gate). Everything runs through `make`.

### Unit and property tests (fast, per task — no model)

- **`build/test-output-router`** (COBOL driver, `tests/cobol/test-output-router.cob`):
  feeds fixed text+intensity+theme cases with the Color_Switch off and on, asserts the
  off case has no `0x1B` and equals the input, and the on case opens with the right
  `OR-SGR` payload and closes with `ESC[0m`. Prints `OUTPUT-ROUTER TESTS: all passed`,
  exit 0 (R18.3).
- **`build/test-streamer`** (COBOL driver, `tests/cobol/test-streamer.cob`): feeds crafted
  token splittings (a multi-byte char split across two `ST-FEED` calls; a long word; a
  model `0x0A`) and asserts complete-char release, wrap at a narrow width, and the three
  break dispositions. Prints `STREAMER TESTS: all passed`, exit 0 (R18.3).
- **`build/streamer-harness`** + **`tests/python/test_streamer_props.py`** (hypothesis,
  ≥100 iterations per property): drives Properties 1–5 over random token splittings,
  texts, and widths. **`build/output-router-harness`** +
  **`tests/python/test_router_props.py`** drives Properties 6–8. Each test is tagged
  `Feature: m8-streaming-tui, Property N: <text>`. These harnesses link only their module
  (plus `platform.cob` for `PF-FLUSH`), no BLAS, no model.
  - **Wrap generator requirement (Properties 4 and 5).** The generator driving the wrap
    properties MUST produce, among its inputs, words longer than `Wrap_Width` that start at
    a non-zero column (i.e. preceded by one or more other words on the same line), and MUST
    assert that no rendered line exceeds `Wrap_Width` in that case. This is deliberate: the
    40-column shell wrap gate (R17.4) runs the acceptance answer, which has no word longer
    than the width, so only the property test exercises the mid-line over-long-word path
    and thereby covers the FIX-1 rule that a long word is moved to a fresh line before
    chunking.
  - **Reconstruction generator requirement (Property 3).** The generator driving the
    reconstruction round-trip MUST include, among its inputs: multiple consecutive spaces,
    a leading space, a trailing space, and a model newline (`0x0A`), so the round-trip is
    exercised on those cases and not only on plain single-spaced words.

### Integration gate checks (the six required tests, `make test-m8`)

| # | Req | Driver (type) | Runs | Assertion |
| --- | --- | --- | --- | --- |
| 1 | R17.1 | `tests/integration/m8-stream.sh` (shell + venv python reader) | `build/cobotron --no-tui --prompt "<acceptance>"` with stdout read incrementally | the answer bytes arrive in **more than one** separately flushed chunk, not a single block |
| 2 | R17.2 | `tests/integration/m8-byte-parity.sh` (shell) | `build/cobotron --no-tui --trace-ids --prompt "<acceptance>"`; capture stdout bytes and the emitted ids from stderr; decode the full id list all at once via `build/tok-cli` | captured stdout equals the all-at-once decode **byte for byte** |
| 3 | R17.3 | `tests/integration/m8-no-color.sh` (shell) | `build/cobotron --no-color --prompt "<acceptance>"` | captured stdout contains **no** `0x1B` byte |
| 4 | R17.4 | `tests/integration/m8-wrap.sh` (shell → venv python pty helper) | runs `build/cobotron` under a pty whose winsize is forced to 40×24 (`TIOCSWINSZ`), feeds the prompt then `exit` | after stripping escapes, **no** answer line exceeds 39 columns and **no** word is split across lines except a word longer than 39 |
| 5 | R18.1 | `tests/integration/m8-tui.sh` (shell, `script` pty) | `script -qec 'build/cobotron ...'` feeding the acceptance prompt then `exit` | output contains the Banner (`COBOTRON`, `COBOL inference core`, `Llama 3.2 1B Instruct`), the streamed answer (`Warsaw`), the Status_Line, and **ends with** an SGR reset `ESC[0m` |
| 6 | R18.2 | `tests/integration/m8-launch-kill.sh` (shell → venv python pty probe) | starts `scripts/cobotron-tui.sh` under a pty (the `spikes/tty-signal-probe.py` approach), lets generation begin, kills the launched process | the pty is left in **cooked** mode with **ECHO on** and **ICANON on** after the process dies |

Checks 1–6 run the model or the Launcher and need a pty for 4–6, so they are
checkpoint/gate-level, not per-task (the workflow's "model runs only at the gate" rule).
The fast COBOL drivers and the property tests are the per-task gates for the hard logic.
Checks 4 and 6 are Python pty helpers invoked from their shell wrapper because `script`
cannot set a specific winsize or read back termios; check 5 uses `script` directly. All
six are shell/python integration scripts; the two unit drivers (`test-output-router`,
`test-streamer`) and the two harnesses are COBOL.

### `make test-m8` gate target and build rules

- `test-m8` (new `.PHONY`) builds `build/cobotron` and the M8 drivers/harnesses, runs
  `test-output-router`, `test-streamer`, the two property tests, then the six integration
  scripts, and **fails if any one fails** (R18.4). On success it prints
  `M8 TESTS: all passed`.
- New object modules `build/obj/output-router.o`, `build/obj/streamer.o`,
  `build/obj/tui.o` compiled with `OBJ_COBFLAGS`; added to the `build/cobotron` link line
  (new `M8_OBJECTS`). Copybooks `cobol/copy/ui-state.cpy`, `cobol/copy/ui-args.cpy`,
  `cobol/copy/banner.cpy` listed as prerequisites so a copybook edit recompiles only the
  dependents. Each `build/test-<name>` follows the temp-name-then-rename discipline (R18.5).
- The new runtime `.cob` files are added to the Makefile source list for `build/cobotron`
  (structure steering), and the FFI audit runs in `test-m8` to prove no new foreign call
  was added (R14.5 scope, no-new-call constraint).

### Launcher script (`scripts/cobotron-tui.sh`)

```sh
#!/usr/bin/env bash
set -u
trap 'stty sane' EXIT INT TERM HUP          # R15.1 — restore however we die
BIN=build/cobotron
W=models/cobotron/weights.bin
T=models/cobotron/tokenizer.bin
[ -x "$BIN" ] || { echo "cobotron-tui: $BIN missing or not executable" >&2; exit 1; }   # R15.2
[ -f "$W" ] && [ -f "$T" ] || { echo "cobotron-tui: model files missing" >&2; exit 1; } # R15.3
[ -t 1 ] || { echo "cobotron-tui: stdout is not a terminal" >&2; exit 1; }              # R15.4
export OPENBLAS_NUM_THREADS="$(nproc)"      # R15.5
exec "$BIN" "$@"                            # R15.6 — forward args
```

The `trap` is installed before the binary starts, so a kill of the launched process still
runs `stty sane` in the launcher on the way out — the launcher-kill test's guarantee
(R15.1, R18.2). This is the restoration backstop the signal spike showed the binary cannot
provide itself.

### Demo recorder (`scripts/record-demo.sh`, dev-only)

Records one interactive session **through the Launcher** with `vhs` (preferred) or
`asciinema` + `agg`, producing an animated GIF for the README (R16.3). It is a
development-only script: it is not invoked by the runtime, not a runtime dependency, and
contains no C source. It is not part of `make test-m8` (it needs a recording tool that may
be absent on a plain machine); `make` exposes it as a convenience target only.

### Documentation (R16.1, R16.2, R16.4)

Updated in this milestone: `docs/cli.md` gains `--theme` and `--no-color` and a note that
running the TUI without the Launcher is unsupported (terminal restoration depends on the
Launcher) and the supported stop methods (Exit_Command between answers; killing through
the Launcher; no mid-answer keyboard interrupt because raw mode clears ISIG). A short
`docs/tui.md` describes the Output_Router, Streamer, and TUI and the no-new-foreign-call
constraint. `docs/wrappers.md` needs no change — M8 adds no wrapper entry.
