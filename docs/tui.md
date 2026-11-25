# M8 output pipeline: Output_Router, Streamer, and TUI

M8 turns the M6 plain-text answer stream into an interactive green-screen demo
without changing any model math. The M6 runtime still loads the tokenizer and
weights, builds the RoPE tables, prefills the chat prompt, and decodes token by
token; M8 inserts three new COBOL programs between the decoder and standard
output. Each is a separately compiled object module linked into
`build/cobotron`, free-format, with an UPPER-KEBAB program-id and a
module-prefixed data name. Every entry ends with `GOBACK` and all helper
paragraphs sit after the last `ENTRY` (the ordering whose violation crashed
`PF-MAP-FILE` in M2).

The three programs share one `EXTERNAL` record, `UI-STATE`
(`cobol/copy/ui-state.cpy`): the main program sets the mode, colour switch,
theme, terminal size, and wrap width once, and the router, streamer, and TUI
read it. This is the same shared-global idiom the tokenizer uses with
`TK-SHARED`, so the mode and theme are not threaded through every call.

## Output_Router (`cobol/output-router.cob`, prefix `OR-`)

The one and only program in the whole tree that holds ANSI escape bytes — the
escape byte `X"1B"`, the `"["` and `"m"`, and the SGR parameter numbers live
here and nowhere else (the router invariant, R2.5). Themes and intensities are
a data table (`OR-SGR`, indexed by theme and intensity), not branching logic.
Callers pass text and an intensity code only; they never see an escape
sequence.

| Entry | USING | Purpose |
| --- | --- | --- |
| `OR-OPEN` | `OR-INTENSITY` | Open a styled run: write the SGR sequence for the active Theme and this Intensity, or nothing when colour is off. |
| `OR-CLOSE` | (none) | Close the run with the reset `ESC[0m`, or nothing when colour is off, so no styling persists. |
| `OR-WRITE` | `OR-TEXT OR-LEN OR-INTENSITY OR-NL` | One discrete styled element: open, write the text, close, then a newline when `OR-NL = "Y"`. |

Turning colour off is a single branch inside `OR-OPEN`/`OR-CLOSE` (when
`UI-COLOR-SWITCH` is not `"Y"`, nothing is written and the text passes through
unchanged), not a second code path. Plain_Mode is therefore one switch.

## Streamer (`cobol/streamer.cob`, prefix `ST-`)

Sits between the Generator's per-token UTF-8 bytes and standard output. It does
UTF-8 **holdover** (a token's bytes may stop mid-character, or one character may
span two tokens, so only complete characters are released and the incomplete
tail is kept as state across `ST-FEED` calls) and, in TUI_Mode, **word wrap** at
`Wrap_Width` (= terminal columns − 1). It distinguishes three kinds of line
break so the byte-parity reconstruction is well defined: a word-boundary break
(reconstructs to one space), a mid-word break (deleted on reconstruction), and a
model newline (kept as answer content). In Plain_Mode it inserts no break and no
escape, so standard output equals the all-at-once detokenization byte for byte.

| Entry | USING | Purpose |
| --- | --- | --- |
| `ST-BEGIN` | (none) | Reset the state for a fresh answer. |
| `ST-FEED` | `ST-IN ST-IN-LEN` | Consume one token's raw bytes; release complete characters with wrap applied; flush. |
| `ST-END` | (none) | Commit the pending word and trailing characters, then flush. |
| `ST-ABORT` | (none) | Flush on an aborted/early exit so styling never bleeds. |

## TUI (`cobol/tui.cob`, prefix `TU-`)

Pure presentation: it draws the pinned header, the query prompt, the answer
label, and the live stats panel. **Every byte it writes goes out through the
Output_Router's `OR-WRITE`, so the TUI holds no escape byte of its own.** It
passes text and an intensity code only (1 Dim, 2 Normal, 3 Bright).

M8c (task 3.2) cleaned the screen so a session shows only the pinned header, the
question, and the answer. The main program no longer calls the per-step load
line (`TU-LOADING-STEP`), the prefill indicator (`TU-PREFILL`), the after-answer
status line (`TU-STATUS`), or the between-turn rule (`TU-RULE`); those four
entries are left defined in `tui.cob` but are now unused. M8d (task 2.2) then
adds one blank line after each prompt and each answer so the conversation
breathes: the main program emits one `DISPLAY CB-NL` (a bare `0x0A`, content not
an escape) after the echoed query and before the `COBOTRON:` label, and a second
`DISPLAY CB-NL` after the answer and before the next `USER:` prompt. Both sit
inside the scroll region, so they scroll with the conversation, and both are
guarded by `IF UI-MODE = "T"`, so Plain_Mode standard output stays byte-for-byte
the decoded answer. The `cobotron:` diagnostic block (prompt/emitted counts and phase
seconds) was removed entirely, so on a normal run the runtime writes nothing to
standard error. The only stderr output is the bare token ids under `--trace-ids`
(one base-ten id per line, unchanged).

| Entry | USING | Purpose |
| --- | --- | --- |
| `TU-BANNER` | (none) | Title_Bar, Logo, Facts_Line (`16 layers · 32 heads · context 2048 · N BLAS threads`), Ready_Line. Defined but no longer called (the pinned `TU-HEADER` is the header renderer). |
| `TU-RULE` | (none) | One Dim double-rule line. M8c: defined but no longer called (no between-turn rule, R1.3). |
| `TU-QUERY-PROMPT` | (none) | The Bright `USER:` label on its own line, then an open Normal run the caller's query echo lands in (M8d). |
| `TU-ANSWER-LABEL` | (none) | The Bright answer label. |
| `TU-LOADING-STEP` | `TU-STEP-NAME TU-SECONDS` | Name one load step and report its elapsed seconds. M8c: defined but no longer called (no per-step load line, R1.1). |
| `TU-PREFILL` | `TU-PROMPT-COUNT` | Report the prompt token count. M8c: defined but no longer called (no prefill indicator, R1.5). |
| `TU-STATUS` | `TU-PROMPT-COUNT TU-EMITTED-COUNT TU-PREFILL-SECS TU-DECODE-SECS TU-CONTEXT-LIMIT` | The per-answer status line (see below). M8c: defined but no longer called (no after-answer status line, R1.2). |
| `TU-HEADER` | (none) | M8b/M8c/M8d: render the pinned full-screen header — the centered eight-row Logo (rows 1–8), a blank Logo_Gap_Line (row 9), the left-aligned Title_Line (row 10) and Model_Line (row 11), the initial zeroed Live_Stats_Panel (row 12), a Dim separator rule (row 13), and a blank Panel_Gap_Line (row 14). |
| `TU-STATS-PANEL` | `TU-PREFILL-TPS TU-DECODE-TPS` | M8b: rewrite the Live_Stats_Panel in place with the two throughput figures. |

### The M8d pinned header

`TU-HEADER` draws the full-screen header the M8b layout pins above the scroll
region, with the M8d eight-row block banner and the restored title and model
lines. It centers the Logo as a block: the Logo width is the **display-column**
width of the longest Logo row after trimming trailing spaces — the count of
bytes that are not a UTF-8 continuation byte, so each 3-byte block glyph and
each 1-byte space counts as one cell (there is no divide by 3), **not** the
`PIC X(320)` field width — and every row gets the same left pad
`max(0, (UI-COLS − logo_width) / 2)` under COBOL integer truncation (the floor
for non-negative operands), clamped to 0 when the Logo is at least as wide as
the terminal. Each of the eight Logo rows is placed with an absolute cursor
move (`OR-CURSOR-POS`) and written at Bright. Below the Logo, the Title_Line
(`COBOTRON  -  COBOL inference engine`, Bright) and the Model_Line
(`Llama 3.2 1B Instruct`, Normal) are each placed at column 1 of rows 10 and 11.

The M8d header, top to bottom, is: the eight-row Logo (rows 1–8), a blank line
(the Logo_Gap_Line, row 9), the Title_Line (row 10), the Model_Line (row 11),
the live prefill/decode stats panel (row 12), the Dim separator rule (row 13),
and a blank line (the Panel_Gap_Line, row 14), above a scroll region that starts
at row 15 (Header_Height 14 = 8 logo + 1 logo-gap + title + model + 1 panel + 1
separator + 1 panel-gap). The two gap lines are blank purely by the row
numbering — `TU-HEADER` positions by absolute cursor move and writes nothing on
rows 9 and 14 — so they add no escape byte and never scroll.

The eight-row logo is about 109 display columns wide, wider than an 80-column
terminal; on a narrower terminal the rows wrap. That is an accepted limitation
(it needs roughly a 110-column window), not a bug.

### Label and echo intensity (M8d)

Only the two speaker labels are Bright. `TU-QUERY-PROMPT` opens a Bright run,
writes `USER:`, then closes that run, so the label alone is Bright; it then
reopens a **Normal** run (Intensity 2, the same `TU-ECHO-INTENSITY` value the
answer run uses) and leaves it open, so the user's echoed query renders at the
same Normal intensity as the streamed answer. `READ-QUERY` closes that Normal
run after the read. `TU-ANSWER-LABEL` renders `COBOTRON:` at Bright, and the
answer streams at Normal. The result: the `USER:` and `COBOTRON:` labels stand
out as Bright (SGR 1), the typed prompt and the answer share one Normal
intensity (SGR 22). `TU-ECHO-INTENSITY` in `tui.cob` must stay equal to
`CB-ANSWER-INTENSITY` in `cobotron.cob` (separate programs, duplicated value).
With colour off, `OR-OPEN`/`OR-CLOSE` write nothing, so the split adds no escape
byte and is invisible in Plain_Mode.

`TU-STATS-PANEL` writes both throughputs on the panel row in a **fixed-width**
layout — `prefill: NNNNN.NN tok/s   decode: NNNNN.NN tok/s`, each figure an
8-byte `PIC ZZZZ9.99` (leading zeros shown as spaces, the width constant). The
fixed width means an in-place rewrite overwrites the previous figures
byte-for-byte, so the per-token refresh needs no erase-to-end-of-line escape.
`TU-HEADER` renders the initial panel with both figures 0 (no counter data
yet). Both entries route every byte through `OR-WRITE`/`OR-CURSOR-POS`, so the
TUI still holds no escape byte; with the Color_Switch off those router calls
write nothing.

### The green cursor colour

While the user types, `TU-QUERY-PROMPT` tints the Block_Cursor the theme green
through `OR-CURSOR-COLOR` (OSC 12, `ESC]12;#00ff00`), and the full-screen
teardown resets it to the terminal default (OSC 112, `ESC]112`) alongside the
scroll-region, alternate-screen, and Default_Cursor restoration. Both bytes come
only from the Output_Router and are gated by the Color_Switch, so a `--no-color`
or piped run emits neither. Accepted limitation: OSC 12 is widely but not
universally supported, so a terminal that ignores it keeps its default cursor
colour and the runtime continues without error (R7.6).

### The status line

M8c no longer renders the status line (R1.2): the main program dropped the
`TU-STATUS` call, so the description below documents the entry as it remains
defined, not output shown on screen.

`TU-STATUS` renders three lines from the existing M6 phase counters only — it
adds **no new timing code** (R13.2). The main program passes its M6 values
(`CB-PROMPT-COUNT`, `CB-EMITTED`, the prefill duration `CB-T1 − CB-T0`, the
decode duration `CB-T3 − CB-T2`, and the Context_Limit `CB-CONTEXT`); the TUI
computes:

```
Prefill_Throughput    = (prefill_secs > 0) ? prompt_count  / prefill_secs : 0
Generation_Throughput = (decode_secs  > 0) ? emitted_count / decode_secs  : 0
Context_Used          = prompt_count + emitted_count          (against the limit)
```

The **zero-duration guard** (R13.5) tests the duration `> 0` before dividing and
renders the guard value `0` otherwise, so no run divides by zero. Throughput is
a `COMP-2` rendered with a fixed-decimal edited picture; the guard therefore
renders as a finite `0.00 tok/s`, never infinity or a crash. `TU-STATUS` takes
five arguments: the four M6 counters/durations plus the Context_Limit, so
`Context_Used` is reported against a passed value rather than a literal `2048`
buried in the renderer.

`TU-LOADING-STEP` renders only the name and the seconds it is handed; the main
program reads `PF-CLOCK` around each load step (R10.3) and passes the elapsed
figure, so the TUI itself reads no clock.

### Caller-side argument mirror

The router, streamer, and TUI each declare their `ENTRY ... USING` items in
their own `LINKAGE SECTION` (an ENTRY parameter must be a LINKAGE item). A
caller declares matching `WORKING-STORAGE` and passes `BY REFERENCE`; COBOL
binds by position, not by name. The `OR-`/`ST-` caller mirrors live in
`cobol/copy/ui-args.cpy`. The TUI's own `TU-` entry parameters are owned by its
LINKAGE, named distinctly from the `OR-`/`ST-` records it COPYs from
`ui-args.cpy`, so nothing is declared twice.

## No new foreign call

M8 introduces **no new foreign call**. No C is written or added; every OS and
BLAS interaction reuses an existing `PF-` (glibc) or `BL-` (OpenBLAS) wrapper
entry, which remain the only bridge to the libraries (see `docs/wrappers.md`).
The FFI audit (`tests/python/test_ffi_audit.py`) enforces this at the M8 gate.

| M8 behaviour | Existing entry used |
| --- | --- |
| Is stdout a terminal? | `PF-IS-TTY` |
| Terminal rows/columns | `PF-TERM-SIZE` |
| Raw/no-echo during generation | `PF-RAW-MODE` |
| Cooked/echo before a query and at exit | `PF-COOKED-MODE` |
| Drop type-ahead between answers | `PF-DISCARD-INPUT` |
| Per-step loading and phase timing | `PF-CLOCK` (already used in M6) |
| Flush each streamed write and at exit | `PF-FLUSH` |
| OpenBLAS thread count on the Facts_Line | `BL-THREAD-COUNT` |
| Read a query line | COBOL `ACCEPT` (no FFI) |

The TUI, the Output_Router, and the Streamer themselves call no library symbol
directly. The TUI calls `BL-THREAD-COUNT` (a COBOL `CALL` to the BLAS wrapper)
for the Facts_Line and the Streamer calls `PF-FLUSH` (a COBOL `CALL` to the
platform wrapper); both are ordinary COBOL calls to the two existing wrappers,
not foreign calls.

## Running the TUI: use the Launcher (R16.1, R16.2)

Run the green-screen TUI only through the Launcher, `scripts/cobotron-tui.sh`.
Running the runtime binary (`build/cobotron`) directly in a terminal is
**unsupported**: terminal restoration depends on the Launcher. During
generation the binary puts the terminal into raw, no-echo mode and selects a
Block_Cursor; the Launcher installs
`trap 'stty sane; printf "\033[r\033[?1049l\033[0 q\033]112\007"' EXIT INT TERM HUP`
**before** starting the binary, and that trap is the only thing that restores a
cooked terminal, the full screen, the Default_Cursor, **and** the default cursor
colour when the process dies abnormally. The signal spike
(`spikes/NOTES.md`, 2026-11-23) showed libcob catches `SIGTERM`/`SIGHUP`, runs
its own cleanup, and exits on the signal without restoring the termios we set,
so the binary cannot provide this backstop itself. The Launcher therefore runs
the binary as a **waited-on child** (not `exec`): `exec` would replace the shell
and discard the trap, leaving the terminal in raw mode when the binary is
killed. Run it without the Launcher and a kill mid-answer can leave your
terminal in raw mode with a block cursor.

As of M8c the `cobotron:` diagnostic block (prompt/emitted counts and phase
timings) is removed entirely, so a normal run writes nothing to standard error
and there is no diagnostic output to keep off the green screen. The only stderr
output is the bare token ids under `--trace-ids`.

### Stopping generation

There are three supported ways to stop:

- **Ctrl-C (M8c)**: press `Ctrl-C` at any time, including mid-answer, to quit the
  application. M8c leaves the signal-generating characters (ISIG) on in the
  generation raw mode, so `Ctrl-C` delivers SIGINT to the process; run through
  the Launcher, its `INT` trap fires and leaves the terminal cooked (ECHO and
  ICANON on), the main screen, the full-screen scroll margins reset, the
  Default_Cursor, and the default cursor colour restored. This quits the whole
  application — it does not cancel one answer and return to the prompt (that
  would need a new foreign call). Running the bare binary without the Launcher
  and pressing `Ctrl-C` can leave alternate-screen residue: a clean teardown on
  `Ctrl-C` depends on the Launcher's trap (accepted limitation, R6.6).
- **Between answers**: type an Exit_Command (`exit` or `/exit`) at the query
  prompt. The REPL ends the loop and exits 0, cooked mode restored. A blank line
  is **not** an Exit_Command (it is ignored and the prompt is shown again).
- **Killing the process through the Launcher**: send the launched process a
  signal (for example close the window or kill it from another terminal). The
  Launcher's
  `trap 'stty sane; printf "\033[r\033[?1049l\033[0 q\033]112\007"'` fires on the
  way out and leaves the terminal cooked (ECHO and ICANON on) with the full
  screen, the Default_Cursor, and the default cursor colour restored.

## Recording a demo (dev-only)

`scripts/record-demo.sh` records one interactive session **through the
Launcher** into an animated GIF for the README, using `vhs` (preferred) or
`asciinema` + `agg`. The recording tool is a **development-only** dependency: it
is never invoked by the runtime, is not a runtime dependency, and the script
contains no C source. It is **not** part of `make test-m8`. If no recording
tool is installed, a preflight prints a line naming what to install and exits
cleanly (exit 0), so a plain machine without a recorder is not an error. The
output path defaults to `docs/demo.gif` and the prompt to the acceptance
question; both can be overridden with `OUT_GIF` and `DEMO_PROMPT`.
