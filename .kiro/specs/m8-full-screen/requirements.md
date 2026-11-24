# Requirements Document

## Introduction

M8b of the COBOTRON roadmap, the full-screen version of the terminal UI. M8a (spec `m8-streaming-tui`, done) delivered streaming output, a green-on-black phosphor TUI, and a launcher that owns terminal restoration. In M8a the COBOTRON logo is printed once at startup and again on `/new`, then scrolls up and off the screen as the conversation grows, so the result reads like a plain green log rather than a full-screen application.

M8b turns that scrolling log into a full-screen application. The headline change M8a deliberately deferred is a **pinned header**: the logo stays fixed and horizontally centered at the top of the screen for the whole session and never scrolls away, with a small **live tokens-per-second panel** beneath it that updates while the model generates rather than only after an answer completes. The conversation, with the same `USER:` and `COBOTRON:` labels, the same green palette, and the same word wrap as M8a, streams inside a **scroll region** below the pinned header. When the runtime exits, is killed, or is interrupted, the full-screen state is torn down and the terminal is returned to its ordinary state with the cursor and colours restored.

M8b is a layout change layered on top of M8a. It reuses the M8a components without rewriting them: the Output_Router remains the only COBOL runtime program that writes an ANSI escape byte (the sole exception being the Launcher's exit trap, which may hold the alternate-screen-leave and scroll-region-reset sequences so it can recover the terminal when the killed Runtime_Binary cannot recover it itself), the Streamer still handles UTF-8 holdover and word wrap, the TUI still renders the banner, labels, and status through the Output_Router, and the Launcher still owns terminal restoration on a kill through its `stty` trap. The scope is exactly the pinned header, the live panel, the scroll region, and the full-screen teardown. Nothing else about M8a changes.

Milestone gate (from `roadmap.md`, M8b): the logo stays pinned and centered at the top while the conversation scrolls beneath it; a live prefill/decode tokens-per-second panel sits under the logo; the terminal is fully restored on every exit path.

Facts that shape the requirements (from the M8a spec `m8-streaming-tui`, the M8a design, the M6 runtime `cobol/cobotron.cob`, the M2 wrappers `cobol/platform.cob` and `cobol/blas.cob`, and the project steering):

- The M6 Generator already keeps, for one answer, the prompt id count, the emitted id count, the prefill duration in seconds, and the decode duration in seconds, each obtained through the existing Platform_Wrapper `PF-CLOCK` entry. M8b computes every tokens-per-second figure from those existing counters and the existing `PF-CLOCK` entry; it adds no new timing primitive and no new foreign-call wrapper entry.
- The M8a Output_Router (`cobol/output-router.cob`, prefix `OR-`) is the single program that holds an ANSI escape byte. It already exposes `OR-OPEN`/`OR-CLOSE` (styled runs), `OR-WRITE` (a styled element), `OR-CURSOR` (the steady Block_Cursor and the Default_Cursor via DECSCUSR), and `OR-CLEAR` (`ESC[2J` then `ESC[H`), each gated by the Color_Switch so that a Plain_Mode or `--no-color` run writes zero escape bytes.
- The M8a Streamer (`cobol/streamer.cob`, prefix `ST-`) releases only complete UTF-8 characters, word-wraps at the terminal width minus one column, and flushes after each write; the M8a TUI (`cobol/tui.cob`, prefix `TU-`) renders the banner, logo, labels, and the compact status line through the Output_Router and holds no escape byte of its own.
- The M8a main program (`cobol/cobotron.cob`) runs the TUI_Mode read-eval loop, manages the terminal mode through `PF-RAW-MODE`/`PF-COOKED-MODE`/`PF-DISCARD-INPUT`, and classifies each input line as `exit`/`/exit` (leave the loop), `/new` (reset the conversation), a blank line (ignored), or a query.
- The M8a Launcher (`scripts/cobotron-tui.sh`) installs a shell trap that, on `EXIT`, `INT`, `TERM`, and `HUP`, runs `stty sane` and restores the Default_Cursor, runs the Runtime_Binary as a waited-on child so the trap still fires on a kill, and directs the binary's standard error away from the screen.
- The runtime is built with the patched native-float toolchain (M7b) as M8a is; M8b introduces no toolchain change.

Out of scope for M8b (accepted limitations, stated so they are not mistaken for omissions):

- **No scroll-back of the conversation history.** Once a line scrolls out of the scroll region it is gone; the full-screen application does not keep a scrollable transcript.
- **No live single-key input handling.** Input stays a cooked line read through COBOL `ACCEPT`, exactly as in M8a; there is no mid-answer keyboard interrupt (raw mode clears the signal-generating characters during generation, as M8a established).
- **No ncurses and no new foreign call.** The full screen is drawn purely with ANSI escape sequences written through the Output_Router; M8b adds no new glibc or OpenBLAS symbol and no new wrapper entry.
- **Plain_Mode is unchanged.** The full-screen behaviour is TUI_Mode only; Plain_Mode and `--no-color` keep the M8a one-shot, byte-parity, zero-escape contract exactly.
- Everything M8a placed out of scope stays out of scope: the installer and clean-clone suite (M9), performance measurement (M7), any model other than Llama 3.2 1B Instruct float32, and any context length other than 2048.

## Glossary

- **Runtime_Binary**: `build/cobotron`, the single executable M8a extended; M8b extends its main program `cobol/cobotron.cob` and adds full-screen render paths to the existing Output_Router and TUI components.
- **Generator**: the M6 generation loop inside `cobol/cobotron.cob` that runs the prefill and decode phases, keeping the prompt id count, the emitted id count, the prefill duration in seconds, and the decode duration in seconds through the existing `PF-CLOCK` entry.
- **Output_Router**: the M8a COBOL program `cobol/output-router.cob` (program-id `OUTPUT-ROUTER`, prefix `OR-`), the single COBOL runtime program allowed to write an ANSI escape byte; M8b adds its new full-screen escape sequences inside this program and nowhere else. The sole exception to this router invariant is the Launcher exit trap (see Launcher), which may hold the Alternate_Screen leave and Scroll_Region reset sequences so it can recover the terminal when the Runtime_Binary is killed and cannot recover it itself.
- **Streamer**: the M8a COBOL program `cobol/streamer.cob` (program-id `STREAMER`, prefix `ST-`) that releases complete UTF-8 characters and word-wraps the answer; reused unchanged in behaviour by M8b.
- **TUI**: the M8a terminal-user-interface component `cobol/tui.cob` (program-id `TUI`, prefix `TU-`) that renders chrome through the Output_Router; M8b extends it to render the Pinned_Header and the Live_Stats_Panel.
- **Platform_Wrapper**: the M2 COBOL program `cobol/platform.cob` (program-id `PLATFORM`, prefix `PF-`), the only program allowed to call glibc, exposing `PF-IS-TTY`, `PF-TERM-SIZE`, `PF-RAW-MODE`, `PF-COOKED-MODE`, `PF-DISCARD-INPUT`, `PF-CLOCK`, and `PF-FLUSH`; M8b adds no entry to it.
- **BLAS_Wrapper**: the M2 COBOL program `cobol/blas.cob` (program-id `BLAS`, prefix `BL-`), exposing `BL-THREAD-COUNT`; M8b adds no entry to it.
- **Launcher**: the M8a shell script `scripts/cobotron-tui.sh` that validates the environment, sets the OpenBLAS thread count, runs the Runtime_Binary as a waited-on child, and restores the terminal on every exit path through a trap; M8b extends its trap to also restore the full-screen state.
- **TUI_Mode**: the M8a output mode in which the TUI renders the phosphor interface with ANSI escape sequences and colour; M8b's full-screen behaviour applies only in TUI_Mode.
- **Plain_Mode**: the M8a output mode in which the runtime writes plain text with no ANSI escape sequence and no colour, keeping the one-shot byte-parity contract; unchanged by M8b.
- **Color_Switch**: the M8a internal on/off state that enables styled output; it is off in Plain_Mode, when `--no-color` is present, and when stdout is not a terminal. Every M8b escape sequence is written only when the Color_Switch is on.
- **Generation_Throughput**: the emitted token count divided by the decode duration in seconds, in tokens per second, from the M8a glossary.
- **Prefill_Throughput**: the prompt token count divided by the prefill duration in seconds, in tokens per second, from the M8a glossary.
- **Terminal_Size**: the current terminal width in columns and height in rows, obtained through the Platform_Wrapper `PF-TERM-SIZE`.
- **Fallback_Size**: the width 80 columns and height 24 rows the Runtime_Binary uses when the Terminal_Size cannot be read, from M8a.
- **Alternate_Screen**: the terminal's alternate screen buffer, entered with the escape sequence `ESC[?1049h` and left with `ESC[?1049l`, used so the full-screen application draws on a separate buffer and the user's previous terminal contents are restored on exit.
- **Scroll_Region**: the band of terminal rows, set with the DECSTBM escape sequence `ESC[{top};{bottom}r` and reset to the full screen with `ESC[r`, within which the conversation scrolls while the rows above it stay fixed.
- **Pinned_Header**: the fixed block of rows at the top of the screen, above the Scroll_Region, that does not scroll; it is composed of the Logo_Region and the Live_Stats_Panel.
- **Logo_Region**: the rows of the Pinned_Header that display the COBOTRON Logo, horizontally centered within the current terminal width.
- **Logo**: the large ASCII-art rendering of the project name baked into `cobol/copy/banner.cpy`, reused from M8a. Its rows are stored as fixed-width `PIC X(64)` fields with trailing spaces; the **Logo width** is the length of the longest Logo row after trimming trailing spaces, not the 64-character field width.
- **Live_Stats_Panel**: the one or more rows of the Pinned_Header, below the Logo_Region, that display the Prefill_Throughput and the Generation_Throughput in tokens per second and are rewritten in place as generation proceeds.
- **Header_Height**: the number of terminal rows the Pinned_Header occupies, counting the Logo_Region, the Live_Stats_Panel, and any separator row between the header and the Scroll_Region.
- **Cursor_Position**: a placement of the terminal cursor at an absolute row and column, written with the escape sequence `ESC[{row};{col}H`.
- **Cursor_Save** and **Cursor_Restore**: saving the current cursor position with `ESC7` and returning to it with `ESC8`, used so the runtime can rewrite the Live_Stats_Panel without losing the place where the conversation is being streamed.
- **Full_Screen_Teardown**: the ordered restoration the Runtime_Binary performs when it leaves TUI_Mode, resetting the Scroll_Region, leaving the Alternate_Screen, restoring the Default_Cursor, and resetting styling, so no full-screen residue remains.
- **New_Command**: a user input line equal to `/new` that starts a fresh discussion, from M8a.
- **Exit_Command**: a user input line equal to the word `exit` or the word `/exit` that ends the read-eval loop, from M8a; a blank line is not an Exit_Command.
- **Build_System**: the top-level `Makefile`, the entry point for every build and test step.
- **M8b_Gate**: the end-to-end integration gate (a make target with its supporting scripts under `tests/`) that runs the full-screen pseudo-terminal checks for M8b.
- **Success_Exit_Code**: the process exit code 0, meaning the run completed normally.

## Requirements

### Requirement 1: Enter the full-screen layout on startup

**User Story:** As a user, I want the UI to open as a full-screen application, so that the logo and the live panel have a fixed place and the conversation has a dedicated region.

#### Acceptance Criteria

1. WHEN the Runtime_Binary starts in TUI_Mode, THE Runtime_Binary SHALL emit the Alternate_Screen enter sequence through the Output_Router as the first escape sequence written, before any Pinned_Header, Scroll_Region, or Cursor_Position byte is written.
2. WHEN the Runtime_Binary has entered the Alternate_Screen in TUI_Mode, THE Runtime_Binary SHALL render the Pinned_Header starting at terminal row 1 and set the Scroll_Region, in that order, before reading any byte of the first query.
3. WHEN the Runtime_Binary sets the Scroll_Region in TUI_Mode, THE Runtime_Binary SHALL set the Scroll_Region top margin to the row immediately below the last row occupied by the Pinned_Header (Pinned_Header row count plus 1) and the Scroll_Region bottom margin to the last terminal row.
4. IF the terminal row count is less than the Pinned_Header row count plus one, so that no row remains below the Pinned_Header for a Scroll_Region, THEN THE Runtime_Binary SHALL NOT emit a Scroll_Region sequence, SHALL leave the terminal's default (full-screen) scroll region unchanged, and SHALL continue in TUI_Mode without error.
5. WHEN the Output_Mode is Plain_Mode, THE Runtime_Binary SHALL NOT enter the Alternate_Screen and SHALL NOT set a Scroll_Region.
6. WHEN the Color_Switch is off, THE Runtime_Binary SHALL NOT write any Alternate_Screen, Scroll_Region, or Cursor_Position escape sequence.

### Requirement 2: Pin and center the logo at the top of the screen

**User Story:** As a user, I want the logo to stay fixed and centered at the top while I ask several questions, so that the application keeps its identity on screen instead of scrolling away.

#### Acceptance Criteria

1. WHILE the Runtime_Binary is in TUI_Mode, THE Runtime_Binary SHALL keep the Logo_Region fixed at the top of the screen starting at the first row and spanning a number of rows equal to the Logo line count, positioned above the Scroll_Region, so that the Logo_Region does not move when the conversation scrolls.
2. WHEN the Runtime_Binary renders the Logo_Region, THE Runtime_Binary SHALL horizontally center the Logo as a block within the current terminal width, where the Logo width is the length of the longest Logo row after trimming trailing spaces (not the fixed `PIC X(64)` field width), applying to every Logo row a left padding equal to the integer part of the current terminal width minus the Logo width divided by two.
3. IF the Logo width is greater than or equal to the current terminal width, THEN THE Runtime_Binary SHALL place every Logo row starting at the first column with zero left padding.
4. WHILE the Color_Switch is on, WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL render every Logo byte through the Output_Router in the active Theme styling.
5. WHILE the Color_Switch is off, WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL render every Logo byte through the Output_Router without Theme styling.
6. WHEN the Runtime_Binary streams a conversation line into the Scroll_Region, THE Runtime_Binary SHALL leave every row of the Logo_Region unchanged, so that the Logo occupies the same first rows through the Logo line count after each answer as before the first answer.

### Requirement 3: Stream the conversation inside the scroll region

**User Story:** As a user, I want the conversation to scroll in a region below the header, so that new answers push old ones up while the header stays put.

#### Acceptance Criteria

1. WHEN the Runtime_Binary renders the Query_Prompt, the Answer_Label, or the streamed answer in TUI_Mode, THE Runtime_Binary SHALL position the cursor on a row that lies within the Scroll_Region (the band from the first row below the last Pinned_Header row through the last terminal row) before writing, so that the conversation text appears only on Scroll_Region rows and never on any Pinned_Header row.
2. WHEN the conversation reaches the bottom row of the Scroll_Region in TUI_Mode and another line is written, THE Runtime_Binary SHALL scroll only the Scroll_Region rows upward by one row, discarding the Scroll_Region's top row, while every Pinned_Header row remains byte-identical to its pre-scroll contents.
3. THE Runtime_Binary SHALL render the `USER:` Query_Prompt label, the `COBOTRON:` Answer_Label, the echoed input, and the streamed answer within the Scroll_Region using the identical label text, the identical active Theme colour, and the identical word-wrap behaviour the Streamer and TUI produced in M8a.
4. WHEN the Runtime_Binary word-wraps the streamed answer in TUI_Mode, THE Runtime_Binary SHALL set the Streamer Wrap_Width to the current terminal column count minus one, matching M8a.
5. IF the current terminal column count minus one is less than 1 in TUI_Mode, THEN THE Runtime_Binary SHALL clamp the Streamer Wrap_Width to a minimum of 1 column so that each streamed character still lands on a Scroll_Region row.

### Requirement 4: Show a live tokens-per-second panel under the logo

**User Story:** As a user, I want a tokens-per-second panel under the logo that moves while the model runs, so that I can watch the inference speed in real time.

#### Acceptance Criteria

1. WHEN the Runtime_Binary has rendered the Pinned_Header in TUI_Mode, THE Runtime_Binary SHALL render the Live_Stats_Panel immediately below the Logo_Region reporting both the Prefill_Throughput and the Generation_Throughput, each as a non-negative tokens-per-second figure formatted to a fixed number of decimal places.
2. WHILE the Generator runs the decode phase for a query in TUI_Mode, THE Runtime_Binary SHALL rewrite the Live_Stats_Panel in place at least once per emitted token so that the displayed Generation_Throughput figure is refreshed before the answer completes rather than only after it completes.
3. WHEN the Runtime_Binary rewrites the Live_Stats_Panel during generation, THE Runtime_Binary SHALL save the cursor with Cursor_Save, position the cursor on the Live_Stats_Panel rows with Cursor_Position, write the updated figures through the Output_Router, and return the cursor to its prior position with Cursor_Restore, so that the byte stream of the already-emitted answer is unchanged by the rewrite.
4. WHILE the Color_Switch is on in TUI_Mode, WHEN the Runtime_Binary writes the Live_Stats_Panel, THE Runtime_Binary SHALL render every panel byte through the Output_Router in the active Theme styling.
5. WHILE the Color_Switch is off in TUI_Mode, WHEN the Runtime_Binary writes the Live_Stats_Panel, THE Runtime_Binary SHALL render the panel figures through the Output_Router without emitting any Theme styling escape bytes.
6. IF the elapsed duration available for a tokens-per-second figure is zero, THEN THE Runtime_Binary SHALL render that figure as 0 tokens per second without performing a division by zero and without aborting the render.
7. WHERE the Prefill_Throughput or the Generation_Throughput has no counter data yet from the Generator, THE Runtime_Binary SHALL render that figure as 0 tokens per second.

### Requirement 5: Compute throughput only from the timing the generator already keeps

**User Story:** As a developer, I want the live panel to reuse the existing timing, so that the feature adds no new timing code and no new foreign call.

#### Acceptance Criteria

1. THE Generator SHALL keep, through the existing Platform_Wrapper `PF-CLOCK` entry, the prompt id count, the emitted id count, the prefill duration in seconds, and a decode-start timestamp captured via that existing `PF-CLOCK` entry at the start of the decode phase, and THE Runtime_Binary SHALL compute the Prefill_Throughput as the prompt id count divided by the prefill duration in seconds and the Generation_Throughput as the emitted id count divided by the decode elapsed seconds, each expressed in tokens per second, using only those existing Generator values.
2. THE Runtime_Binary SHALL obtain every elapsed-time value used by the Live_Stats_Panel through the existing Platform_Wrapper `PF-CLOCK` entry.
3. THE Runtime_Binary SHALL NOT add a new foreign-call wrapper entry, a new glibc symbol, a new OpenBLAS symbol, or a new timing primitive for the Live_Stats_Panel, reusing the existing `PF-CLOCK` entry for every timing read.
4. WHEN the Runtime_Binary computes the Generation_Throughput during the decode phase, THE Runtime_Binary SHALL use the emitted id count so far tracked by the Generator as the dividend and the decode elapsed seconds so far as the divisor, where the decode elapsed seconds so far is obtained by reading the existing `PF-CLOCK` entry once per emitted token and subtracting the Generator's stored decode-start timestamp, with the result expressed in tokens per second.
5. IF a duration used as a divisor for the Live_Stats_Panel (the prefill duration or the decode elapsed seconds so far) is less than or equal to zero, or the corresponding id count is zero, THEN THE Runtime_Binary SHALL report the corresponding throughput as zero tokens per second and SHALL NOT perform the division.

### Requirement 6: Route every escape sequence through the Output_Router

**User Story:** As a developer, I want all new full-screen escape sequences to live in the Output_Router, so that turning colour off stays a single switch and no program writes an escape by another path.

#### Acceptance Criteria

1. THE Output_Router SHALL be the only COBOL runtime program under `cobol/` that writes the Alternate_Screen enter (ESC[?1049h) and leave (ESC[?1049l) sequences, the Scroll_Region set (ESC[{top};{bottom}r) and reset (ESC[r) sequences, the Cursor_Position (ESC[{row};{col}H) sequence, and the Cursor_Save (ESC7) and Cursor_Restore (ESC8) sequences.
2. THE Runtime_Binary SHALL emit every Alternate_Screen, Scroll_Region, Cursor_Position, Cursor_Save, and Cursor_Restore escape sequence only from the Output_Router, such that no COBOL runtime source under `cobol/` other than `cobol/output-router.cob` contains any of these escape byte literals.
3. WHILE the Color_Switch is off (a Plain_Mode or `--no-color` run), THE Output_Router SHALL emit zero Alternate_Screen, Scroll_Region, Cursor_Position, Cursor_Save, and Cursor_Restore escape bytes, such that a pty capture of the complete run contains none of these sequences.
4. WHILE the Color_Switch is on, WHEN the Output_Router is asked to enter or leave the Alternate_Screen, to set or reset the Scroll_Region, to position the cursor at a given row and column, or to save or restore the cursor, THE Output_Router SHALL write exactly one escape sequence per request, byte-for-byte matching the sequence defined for that request.
5. THE Streamer and the TUI SHALL request every full-screen escape sequence through an Output_Router entry and SHALL contain no escape byte in their own source.
6. WHERE the Runtime_Binary is killed and cannot recover the terminal itself, THE Launcher shell script `scripts/cobotron-tui.sh` MAY contain the Alternate_Screen leave (ESC[?1049l) and Scroll_Region reset (ESC[r) sequences in its exit trap, alongside the `stty sane` and Default_Cursor restore the exit trap already holds from M8a, and this Launcher exit trap SHALL be the only non-Output_Router component permitted to contain any of these escape byte literals.
7. WHEN the router-invariant check runs, THE router-invariant check SHALL scan the COBOL runtime sources under `cobol/`, excluding `cobol/output-router.cob`, for these escape byte literals and SHALL NOT scan the Launcher shell script `scripts/cobotron-tui.sh`.

### Requirement 7: Preserve the M8a read-eval loop behaviour

**User Story:** As a user, I want exit, /exit, /new, and blank-line handling to work exactly as before, so that the full-screen version feels the same to drive.

#### Acceptance Criteria

1. WHEN the Runtime_Binary reads a user input line in TUI_Mode, THE Runtime_Binary SHALL read it as a cooked line through COBOL `ACCEPT`, as in M8a, SHALL NOT read single keystrokes, and SHALL classify the line as an Exit_Command, a New_Command, a blank line, or a query before taking any further action on it.
2. WHEN the user input line in TUI_Mode is an Exit_Command (the exact text `exit` or `/exit`, matched as in M8a), THE Runtime_Binary SHALL perform the Full_Screen_Teardown and SHALL terminate the process with the Success_Exit_Code (0).
3. WHEN the user input line in TUI_Mode is a blank line (a line that contains zero characters or only whitespace characters), THE Runtime_Binary SHALL ignore the line, SHALL NOT end the read-eval loop, and SHALL render a fresh Query_Prompt in the Scroll_Region.
4. WHEN the user input line in TUI_Mode is a New_Command (the exact text `/new`, matched as in M8a), THE Runtime_Binary SHALL reset the conversation to the system prompt, SHALL clear the entire Scroll_Region, SHALL leave the Pinned_Header unchanged in its fixed position so that the Logo stays pinned rather than being reprinted lower on the screen, and SHALL render a fresh Query_Prompt in the cleared Scroll_Region.
5. WHEN the user input line in TUI_Mode is neither an Exit_Command nor a New_Command nor a blank line, THE Runtime_Binary SHALL treat the line as exactly one query, SHALL reset the key/value cache before that query's prefill, and SHALL process the query independently of every earlier query so that no state from a prior query affects its output.

### Requirement 8: Tear down the full screen on every exit path

**User Story:** As a user, I want my terminal returned to normal whenever the runtime stops, so that no full-screen residue, stray colour, or hidden cursor is left behind.

#### Acceptance Criteria

1. WHEN the Runtime_Binary leaves TUI_Mode by any exit path it controls, THE Runtime_Binary SHALL perform the Full_Screen_Teardown as a single ordered sequence: reset the Scroll_Region to the full screen, leave the Alternate_Screen, restore the Default_Cursor through `OR-CURSOR`, and reset text styling to the terminal default with no residual colour or text attributes.
2. WHEN the Runtime_Binary performs the Full_Screen_Teardown, THE Runtime_Binary SHALL emit the Scroll_Region reset bytes before the Alternate_Screen-leave bytes, so that the terminal is returned to its main screen with full-screen scrolling margins and no residual Scroll_Region.
3. WHEN the Runtime_Binary has written all Full_Screen_Teardown restoration bytes, THE Runtime_Binary SHALL flush them through the Platform_Wrapper `PF-FLUSH` as the final teardown step, so that every restoration byte reaches the terminal before the process exits.
4. WHEN the Runtime_Binary reaches an error exit after entering the Alternate_Screen, THE Runtime_Binary SHALL perform the Full_Screen_Teardown before terminating, so that an aborted run leaves no full-screen residue, stray colour, or hidden cursor.
5. IF the Full_Screen_Teardown has already run for the current TUI_Mode session, THEN THE Runtime_Binary SHALL NOT emit the teardown restoration bytes a second time on a subsequent exit path, so that the session performs teardown exactly once.
6. WHEN the Runtime_Binary places the terminal in cooked, echoing mode at the end of a TUI_Mode session, THE Runtime_Binary SHALL do so through the Platform_Wrapper `PF-COOKED-MODE`, as in M8a.

### Requirement 9: Launcher restores the full-screen state on a kill

**User Story:** As a user, I want my terminal restored even when the runtime is killed mid-answer, so that a kill never leaves me stranded on the alternate screen.

#### Acceptance Criteria

1. WHEN the Runtime_Binary terminates on a kill signal (`INT`, `TERM`, or `HUP`) without completing the Full_Screen_Teardown itself, THE Launcher SHALL, within 2 seconds of that signal, restore the terminal by leaving the Alternate_Screen, resetting the Scroll_Region to the full screen, restoring the Default_Cursor, and running `stty sane`, leaving no content from the alternate screen visible on the main screen.
2. THE Launcher SHALL install the exit trap that restores the full-screen state for the `EXIT`, `INT`, `TERM`, and `HUP` signals before it starts the Runtime_Binary.
3. THE Launcher SHALL run the Runtime_Binary as a waited-on child process rather than replacing itself with the binary, so that the exit trap still runs when the binary is killed, as in M8a.
4. WHEN the Launcher's environment checks pass, THE Launcher SHALL start the Runtime_Binary with its standard error directed off the visible screen, so that no diagnostic text from the Runtime_Binary appears in the terminal's displayed output.
5. WHEN the Runtime_Binary exits after performing the Full_Screen_Teardown itself, THE Launcher's exit trap SHALL still run and SHALL leave the terminal on the main screen with the Scroll_Region reset to the full screen, the Default_Cursor restored, and termios in its `stty sane` state, without producing additional visible artifacts.

### Requirement 10: Plain_Mode and no-colour stay the authoritative byte path

**User Story:** As a user, I want a piped or no-colour run to stay clean plain text, so that the full-screen feature never leaks an escape byte into captured output.

#### Acceptance Criteria

1. WHEN the Output_Mode is Plain_Mode and generation completes, THE Runtime_Binary SHALL write to standard output exactly the UTF-8 bytes the Tokenizer decoder produces for the full ordered list of emitted token ids, with no byte added and no byte dropped, exactly as in M8a.
2. IF the `--no-color` flag is present or stdout is not a terminal, THEN THE Runtime_Binary SHALL write zero ANSI escape bytes to standard output, including zero Alternate_Screen, Scroll_Region, and Cursor_Position escape bytes.
3. WHEN the Output_Mode is Plain_Mode, THE Runtime_Binary SHALL honour the M8a one-shot `--prompt` contract by producing exactly one answer and then terminating, with no full-screen behaviour and zero full-screen escape bytes written to standard output.
4. WHEN a Plain_Mode one-shot `--prompt` run produces its single answer, THE Runtime_Binary SHALL exit with status code 0.
5. IF a Plain_Mode run fails to write its decoded output to standard output, THEN THE Runtime_Binary SHALL exit with a non-zero status code and write zero ANSI escape bytes to standard output.

### Requirement 11: Honour the terminal size and resizing

**User Story:** As a user, I want the header, centering, and scroll region to match my terminal, so that resizing the window between questions is honoured.

#### Acceptance Criteria

1. WHEN the Runtime_Binary enters TUI_Mode, THE Runtime_Binary SHALL obtain the Terminal_Size, as a column count and a row count, through the Platform_Wrapper `PF-TERM-SIZE` before it renders the Pinned_Header.
2. IF the Platform_Wrapper reports that the Terminal_Size cannot be read, THEN THE Runtime_Binary SHALL use the Fallback_Size of 80 columns and 24 rows and SHALL continue into TUI_Mode without surfacing an error to the user.
3. WHEN the Runtime_Binary is about to render an answer in TUI_Mode, THE Runtime_Binary SHALL obtain the Terminal_Size again and SHALL recompute the Logo centering, the Header_Height, and the Scroll_Region bounds so that a terminal resized since the previous answer is honoured, where the Logo width is the length of the longest Logo row after trimming trailing spaces and the Logo centering places the Logo so that the number of blank columns to its left and to its right differ by at most one, and WHERE the Logo width is greater than or equal to the Terminal_Size the left offset SHALL be zero.
4. WHEN the recomputed Terminal_Size differs in columns or rows from the Terminal_Size used for the previous answer, THE Runtime_Binary SHALL redraw the Pinned_Header and reset the Scroll_Region to match the recomputed Terminal_Size before it streams the next answer.
5. WHILE the recomputed Terminal_Size equals the Terminal_Size used for the previous answer in both columns and rows, THE Runtime_Binary SHALL leave the Pinned_Header and the Scroll_Region unchanged before it streams the next answer.
6. IF the recomputed Terminal_Size has fewer rows than the Header_Height plus one, so that no row remains below the Pinned_Header for a Scroll_Region, THEN THE Runtime_Binary SHALL NOT emit a Scroll_Region sequence, SHALL leave the terminal's default (full-screen) scroll region unchanged, and SHALL continue streaming the answer in TUI_Mode without error.

### Requirement 12: Full-screen pseudo-terminal tests

**User Story:** As a developer, I want pseudo-terminal checks that prove the pinned header, the live panel, and the teardown behave, so that the milestone gate proves the full-screen application works without judging the look by eye.

#### Acceptance Criteria

1. WHEN the pinned-header test runs the Runtime_Binary under a pseudo-terminal on the acceptance prompt followed by a second query and then an Exit_Command, THE pinned-header test SHALL assert, using a terminal screen model, that the Logo_Region occupies the same row indices (its top rows from row 1 through its full height) and that the rendered Logo_Region content is byte-for-byte identical after the second answer as after the first.
2. WHEN the pinned-header test runs the Runtime_Binary under a pseudo-terminal of a known width of 80 columns, THE pinned-header test SHALL assert that the left padding on each Logo row equals the integer part of the terminal width (80) minus the Logo width divided by two, where the Logo width is the length of the longest Logo row after trimming trailing spaces, so that the Logo is proven horizontally centered rather than merely pinned.
3. WHEN the live-panel test runs the Runtime_Binary under a pseudo-terminal on a prompt whose answer spans at least 8 tokens, THE live-panel test SHALL assert that the Live_Stats_Panel rows are rewritten at least 2 distinct times during the generation of that single answer.
4. WHEN the scroll-region test runs the Runtime_Binary under a pseudo-terminal, THE scroll-region test SHALL assert that a Scroll_Region set escape sequence is written before the first answer and that the conversation text is written only on rows within the Scroll_Region.
5. WHEN the teardown test runs the Runtime_Binary under a pseudo-terminal to a normal `exit`, THE teardown test SHALL assert that the capture leaves the Alternate_Screen, resets the Scroll_Region to the full screen, and restores the Default_Cursor before the process exits.
6. WHEN the launcher-kill test starts the Launcher under a pseudo-terminal, waits until at least one answer token appears in the capture, and kills the launched process, THE launcher-kill test SHALL assert that after the process dies the pseudo-terminal is on its main screen with the Scroll_Region reset, the Default_Cursor restored, and cooked mode with echo on.
7. WHEN the no-colour test runs the Runtime_Binary with the `--no-color` flag, THE no-colour test SHALL assert that the captured standard output contains no ESC (0x1B) byte, including no Alternate_Screen or Scroll_Region escape byte.
8. WHEN an M8b test driver passes, THE driver SHALL print a final line of the form `<NAME> TESTS: all passed` and SHALL exit 0.
9. WHEN the M8b_Gate target runs through the Build_System, THE M8b_Gate SHALL run the pinned-header check (asserting both logo pinning and logo centering), the live-panel, scroll-region, teardown, launcher-kill, and no-colour checks and SHALL fail if any one of them fails.
10. THE Build_System SHALL build each M8b test driver to `build/test-<name>` and SHALL be the entry point for every M8b test.
11. IF a running M8b pseudo-terminal check does not complete within 180 seconds, THEN THE driver SHALL terminate the launched process, report the failure through a non-zero exit code, and SHALL NOT print the `<NAME> TESTS: all passed` line.
