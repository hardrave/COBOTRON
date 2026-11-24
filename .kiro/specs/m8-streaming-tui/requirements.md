# Requirements Document

## Introduction

M8 of the COBOTRON roadmap. M6 made the runtime answer a chat-formatted prompt on the terminal: the Generator prefills the prompt, decodes token by token, streams each emitted token's UTF-8 bytes to standard output through a `DISPLAY ... WITH NO ADVANCING` plus `PF-FLUSH`, and reports the prompt count, emitted count, and the prefill and decode durations to standard error. M6 shipped only the `--no-tui` plain-text path and left the terminal UI as a deferred hook.

M8 turns that plain stream into a demo. It adds a green-on-black phosphor-terminal UI driven by ANSI escape sequences (a COBOL `SCREEN SECTION` renders forms, not scrolling text, so the escape sequences are written by hand), it makes the runtime an interactive read-eval loop that answers one question after another, and it makes the streaming robust: each token's raw bytes are buffered so that only complete UTF-8 characters are ever written, and the answer is word-wrapped so no word is split and the terminal never wraps a line on its own. The milestone also adds a launcher script that owns terminal restoration, because the signal spike (`spikes/NOTES.md`, 2026-11-23) proved that libcob catches `SIGTERM`/`SIGHUP`, runs its own cleanup, and exits with the signal number, but never restores termios, so after a kill the terminal is left raw.

M8 holds the look to the user's own eye: no requirement here checks a colour or a layout by appearance. The requirements fix the behaviour the tests can prove — incremental delivery, UTF-8 integrity, word wrap, mode selection, terminal restoration, and the parity of the streamed bytes with an all-at-once detokenization — and leave the visual polish to the user.

The milestone adds:

1. An **Output_Router**, the single routine every escape sequence passes through, that applies a text Intensity and the active Theme and honours a no-colour switch, so Plain_Mode is one flag and not a second code path.
2. A **Streamer** that buffers each emitted token's raw bytes, writes only complete UTF-8 characters, word-wraps the answer at the terminal width minus one column, flushes after each write, drains any held bytes when the answer ends, and resets the terminal styling on an aborted run.
3. A **TUI** that, in TUI_Mode, draws the startup banner (a double-ruled title bar, an ASCII-art logo, a one-line model-facts line, and a ready line), a loading progress indicator with elapsed seconds, a query prompt, a prefill indicator carrying the prompt token count, an answer label, and a one-line instrument-panel status line after each answer, then loops.
4. A **Launcher** shell script that checks the binary and model files, requires a terminal, sets the OpenBLAS thread count from the processor count, and restores the terminal on every exit path, plus a **Demo_Recorder** script that records one session as an animated GIF for the README.
5. The **Tests**: a streaming-in-pieces check, a TUI-under-`script` check, a word-wrap check at a narrow width, a launcher-kill terminal-restoration check, a no-colour no-escape check, and a streamed-versus-all-at-once byte-parity check, wired into an **M8_Gate** make target.

A later refinement, gathered as task 8, fixes a terminal defect and tightens the look. In raw mode the terminal's output post-processing was off, so the streamed newlines carried no carriage return and every answer line stepped one column further right down the screen (a "staircase"); the raw mode is changed to keep output post-processing on, with input flags unchanged so the query read still works and the signal-generating characters still off (R14.5). The same pass makes the interface a single green palette with no un-styled byte written to the screen, labels the prompt `USER:` and the answer `COBOTRON:` at the same start column with the answer and its wrap sitting under the `COBOTRON:` label, places a steady block cursor beside the prompt and restores the default cursor shape when the runtime exits, reduces the post-answer status to one compact green tokens-per-second line (the detailed counts and durations stay on standard error for the gate and for `--trace-ids`), adds a `/new` command that starts a fresh discussion by resetting the conversation to the system prompt, clearing the screen, and reprinting the logo, and makes the only way to leave the loop typing `exit` (or `/exit`) — a blank line no longer exits, it is ignored and the prompt is shown again. The pinned-logo behaviour (a logo that stays fixed at the top while the answer scrolls beneath it) is deliberately out of this pass and deferred to a separate follow-up; for now the logo is printed at the top of the screen on startup and reprinted on `/new`.

Milestone gate (from `roadmap.md`): tokens arrive incrementally; the TUI restores the terminal.

Facts that shape the requirements (from the M6 runtime `cobol/cobotron.cob`, the M2 platform wrapper `cobol/platform.cob` and `docs/wrappers.md`, the M2 BLAS wrapper `cobol/blas.cob`, the `docs/cli.md` flag list, and the `tech.md` / `product.md` steering):

- The M6 Generator already keeps every counter and clock M8 needs: the prompt id count, the emitted id count, and the prefill and decode durations in seconds read through `PF-CLOCK`. M8 computes throughput from those existing values and adds no new timing code.
- The M2 Platform_Wrapper exposes `PF-IS-TTY` (is stdout a terminal), `PF-TERM-SIZE` (terminal rows and columns, or a failure when stdout is not a terminal), `PF-RAW-MODE` and `PF-COOKED-MODE` (terminal mode via `stty`), `PF-DISCARD-INPUT` (drop pending unread input), `PF-CLOCK` (monotonic seconds via `clock_gettime(CLOCK_MONOTONIC)`, present since M6), and `PF-FLUSH` (`fflush(NULL)`). The M2 BLAS_Wrapper exposes `BL-THREAD-COUNT` (the active OpenBLAS thread count). Reaching glibc is only through the Platform_Wrapper and OpenBLAS only through the BLAS_Wrapper; the FFI audit enforces this, and M8 adds no new foreign calls of its own.
- libcob catches `SIGTERM` and `SIGHUP`, prints `caught signal`, runs its own cleanup, and exits with the signal number, but does not restore termios set behind its back through `stty`. Terminal restoration on a kill is therefore the Launcher's responsibility, done with a shell `trap` that runs `stty sane` on every exit path.
- The model is Llama 3.2 1B Instruct float32 with 16 layers, 32 attention heads, head dimension 64, 8 key/value heads, and a fixed context length of 2048. These are the model facts the banner reports, with the active OpenBLAS thread count.
- The acceptance prompt is "What is the capital of Poland?", answered greedily; its answer text is "The capital of Poland is Warsaw." A dropped-space defect ("sawit" for "saw it") was seen in a real run, which is why the streamed bytes must match an all-at-once detokenization exactly.

Out of scope for M8: the installer, lint, and full clean-clone suite (M9); performance measurement and optimization (M7, already measured); any model other than Llama 3.2 1B Instruct float32 and any context length other than 2048 (fixed project scope). Mid-answer stopping (interrupting a single running answer from the keyboard) is out of scope for M8 by deliberate choice, not omission: raw mode during generation clears the terminal's signal-generating characters (ISIG), so a keyboard Ctrl-C does not reach the process as a signal, and M8 adds no new foreign call to re-enable it. The supported ways to stop are between answers through an Exit_Command (the word "exit" or the word "/exit"; a blank line is ignored and does not stop), or by killing the process through the Launcher, which restores the terminal through its trap. A single answer is bounded by the fixed 2048-token context, so no answer runs unbounded. M8 preserves the M6 standard-output contract (standard output carries only the decoded answer bytes) in Plain_Mode and composes the existing Generator, Sampler, Forward_Pass, Tokenizer, Weight_Loader, and the M2 wrappers without changing their behaviour.

## Glossary

- **Runtime_Binary**: `build/cobotron`, the single executable linked from the main program and the operator, sampler, tokenizer, loader, and wrapper modules; M8 extends its main program `cobol/cobotron.cob` and adds the Output_Router, Streamer, and TUI components.
- **Generator**: the M6 generation loop inside `cobol/cobotron.cob` that runs the prefill and decode phases over the Forward_Pass, Sampler, Tokenizer_Decoder, and key/value cache, keeping the prompt id count, the emitted id count, and the prefill and decode durations.
- **Output_Router**: the single COBOL routine through which every styled write passes; it takes a text Intensity, applies the active Theme, and honours the Color_Switch so that no escape byte is written in Plain_Mode.
- **Streamer**: the COBOL component that receives each emitted token's raw UTF-8 bytes, buffers them, writes only complete UTF-8 characters, applies word wrap, flushes after each write, drains held bytes at the end of an answer, and resets terminal styling on an aborted run.
- **TUI**: the terminal-user-interface component that, in TUI_Mode, renders the Banner, the Loading_Indicator, the Query_Prompt, the Prefill_Indicator, the Answer_Label, and the Status_Line using ANSI escape sequences through the Output_Router.
- **Output_Mode**: the runtime's output style for one run, either TUI_Mode or Plain_Mode.
- **TUI_Mode**: the Output_Mode in which the TUI renders the phosphor-terminal interface with ANSI escape sequences and colour.
- **Plain_Mode**: the Output_Mode in which the runtime writes plain text with no ANSI escape sequence and no colour, matching the M6 `--no-tui` behaviour.
- **Color_Switch**: the internal on/off state that enables styled output; it is off (no colour) when the `--no-color` flag is present, when stdout is not a terminal, or when the Output_Mode is Plain_Mode.
- **Theme**: the colour palette for TUI_Mode, one of Green_Theme, Amber_Theme, or White_Theme, selected by `--theme` with Green_Theme as the default.
- **Green_Theme**: the default phosphor-green-on-black palette.
- **Amber_Theme**: the amber-on-black palette selected by `--theme amber`.
- **White_Theme**: the white-on-black palette selected by `--theme white`.
- **Intensity**: the brightness level of a styled write, one of Dim, Normal, or Bright.
- **Dim**: the Intensity used for the rule lines.
- **Normal**: the Intensity used for the streamed answer text.
- **Bright**: the Intensity used for headings and the Query_Prompt.
- **Terminal_Size**: the current terminal width in columns and height in rows, obtained through the Platform_Wrapper `PF-TERM-SIZE`.
- **Fallback_Size**: the width 80 columns and height 24 rows used when the Terminal_Size cannot be read.
- **Wrap_Width**: the column count at which the Streamer wraps a line, equal to the current terminal width minus one column.
- **Banner**: the TUI startup display, composed of the Title_Bar, the Logo, the Facts_Line, and the Ready_Line.
- **Title_Bar**: the heading block between two double-rule lines carrying the project name "COBOTRON", the phrase "COBOL inference core", and the model name "Llama 3.2 1B Instruct".
- **Logo**: the large ASCII-art rendering of the project name in a figlet-style block.
- **Facts_Line**: the one line of model facts reporting the layer count (16), the attention-head count (32), the context length (2048), and the active OpenBLAS thread count read through `BL-THREAD-COUNT`.
- **Ready_Line**: the line that states the core is online and tells the user how to enter a query, that `/new` starts a fresh discussion, and that `exit` (or `/exit`) leaves; it does not tell the user that a blank line leaves, because a blank line no longer leaves.
- **Loading_Indicator**: the TUI display shown while the weights are mapped and the rotary tables are built, naming each loading step as it is reached and reporting the elapsed seconds that step took when it completes, so the runtime never appears hung.
- **Query_Prompt**: the prompt the TUI renders to request the next user question, the Bright label `USER:` at the start of the line, with a Block_Cursor beside it and the user's typed input echoed in the active Theme colour.
- **Block_Cursor**: the steady block cursor shape the TUI selects beside the Query_Prompt while the user types, set through the Output_Router.
- **Default_Cursor**: the terminal's default cursor shape, restored through the Output_Router when the runtime exits.
- **Prefill_Indicator**: the TUI display shown during the prefill phase that reports the prompt token count so the runtime never appears frozen.
- **Answer_Label**: the heading the TUI renders immediately before the streamed answer, the Bright label `COBOTRON:` at the same start column as the Query_Prompt's `USER:` label; the answer text and every wrapped continuation line sit under the label, starting at the same start column.
- **Status_Line**: the one compact line the TUI renders after an answer, reporting only the Generation_Throughput in tokens per second, in the active Theme colour; it carries no id count, no duration in seconds, and no `cobotron:` diagnostic text.
- **Generation_Throughput**: the emitted token count divided by the generation duration in seconds, in tokens per second.
- **Diagnostic_Stats**: the detailed per-answer figures the runtime writes to standard error (the prompt id count, the emitted id count, the prefill duration in seconds, and the decode duration in seconds), kept off the TUI screen but available to the gate and to a `--trace-ids` run.
- **New_Command**: a user input line equal to `/new` that starts a fresh discussion: it resets the conversation to the system prompt, clears the screen, and reprints the logo.
- **Screen_Clear**: the screen-clearing-and-home escape the Output_Router writes when the TUI renders the logo at the top of the screen on startup and on a New_Command.
- **Exit_Command**: a user input line that ends the read-eval loop, being the word `exit` or the word `/exit`; a blank line is not an Exit_Command.
- **Launcher**: the shell script `scripts/cobotron-tui.sh` that validates the environment, sets the OpenBLAS thread count, installs a trap that restores both the terminal mode and the Default_Cursor on every exit path, runs the Runtime_Binary as a child process so that trap still fires when the binary is killed, and keeps the Diagnostic_Stats off the screen by directing the binary's standard error away from the terminal.
- **Demo_Recorder**: the shell script `scripts/record-demo.sh` that records one interactive session as an animated GIF for the README, using `vhs` (or `asciinema` plus `agg`) as a development-only dependency, never at runtime and never as C source.
- **Platform_Wrapper**: the M2 COBOL program `cobol/platform.cob` (program-id `PLATFORM`, prefix `PF-`), the only program allowed to call glibc, exposing `PF-IS-TTY`, `PF-TERM-SIZE`, `PF-RAW-MODE`, `PF-COOKED-MODE`, `PF-DISCARD-INPUT`, and `PF-FLUSH`.
- **BLAS_Wrapper**: the M2 COBOL program `cobol/blas.cob` (program-id `BLAS`, prefix `BL-`), the only program allowed to call OpenBLAS, exposing `BL-THREAD-COUNT`.
- **Tokenizer_Decoder**: the M4 program entry `TK-DECODE` that converts a list of token ids back to UTF-8 bytes.
- **Build_System**: the top-level `Makefile`, the entry point for every step; M8 adds the new module links, the M8 test-driver targets, and the `test-m8` gate target.
- **M8_Gate**: the end-to-end integration gate (make target `test-m8` with its supporting scripts under `tests/`) that runs the streaming, TUI, word-wrap, launcher-kill, no-colour, and byte-parity checks.
- **Success_Exit_Code**: the process exit code 0, meaning the run completed normally.
- **Usage_Exit_Code**: the process exit code 2, meaning an argument was missing, unknown, out of range, or conflicting.

## Requirements

### Requirement 1: Select the output mode

**User Story:** As a user, I want the runtime to use the phosphor UI only when it makes sense, so that a pipe or a `--no-color` run receives clean plain text.

#### Acceptance Criteria

1. WHEN stdout is a terminal, the `--no-tui` flag is absent, and the `--no-color` flag is absent, THE Runtime_Binary SHALL set the Output_Mode to TUI_Mode.
2. WHEN stdout is not a terminal, THE Runtime_Binary SHALL set the Output_Mode to Plain_Mode.
3. WHEN the `--no-tui` flag is present, THE Runtime_Binary SHALL set the Output_Mode to Plain_Mode.
4. WHEN the Output_Mode is Plain_Mode, THE Runtime_Binary SHALL set the Color_Switch off.
5. WHEN the `--no-color` flag is present, THE Runtime_Binary SHALL set the Color_Switch off.
6. WHEN stdout is not a terminal, THE Runtime_Binary SHALL set the Color_Switch off.
7. THE Runtime_Binary SHALL determine whether stdout is a terminal through the Platform_Wrapper `PF-IS-TTY`.

### Requirement 2: Route every styled write through one routine

**User Story:** As a developer, I want all escape sequences to pass through a single routine, so that turning colour off is one switch rather than a second code path.

#### Acceptance Criteria

1. THE Output_Router SHALL accept, for each styled write, the text to write and one Intensity value of Dim, Normal, or Bright.
2. WHEN the Color_Switch is off, THE Output_Router SHALL write the given text with no ANSI escape byte.
3. WHEN the Color_Switch is on, THE Output_Router SHALL write the given text framed by the ANSI escape sequences that apply the active Theme and the given Intensity.
4. WHEN the Color_Switch is on and the Output_Router writes a styled run, THE Output_Router SHALL emit a style-reset escape sequence at the end of that run so that no styling persists past the written text.
5. THE Runtime_Binary SHALL write every colour or Intensity escape sequence through the Output_Router and SHALL NOT write a colour or Intensity escape sequence by any other path.
6. THE Output_Router SHALL be the sole writer of the cursor-shape escape sequences that select the Block_Cursor and restore the Default_Cursor, and of the Screen_Clear escape sequence, and THE Runtime_Binary SHALL NOT write any of those escape sequences by any other path.
7. WHEN the Color_Switch is off, THE Output_Router SHALL write no cursor-shape escape sequence and no Screen_Clear escape sequence, so that a Plain_Mode or no-colour run emits no such escape byte.
8. WHEN the Color_Switch is on and the Output_Router is asked to select the Block_Cursor, to restore the Default_Cursor, or to clear the screen, THE Output_Router SHALL write the corresponding escape sequence.

### Requirement 3: Theme selection

**User Story:** As a user, I want to choose the phosphor colour, so that I can run the demo in green, amber, or white.

#### Acceptance Criteria

1. THE Runtime_Binary SHALL accept the flag `--theme` with a value of `green`, `amber`, or `white`.
2. WHEN the `--theme` flag is absent, THE Runtime_Binary SHALL set the Theme to Green_Theme.
3. WHEN the `--theme` value is `green`, THE Runtime_Binary SHALL set the Theme to Green_Theme.
4. WHEN the `--theme` value is `amber`, THE Runtime_Binary SHALL set the Theme to Amber_Theme.
5. WHEN the `--theme` value is `white`, THE Runtime_Binary SHALL set the Theme to White_Theme.
6. IF the `--theme` value is not one of `green`, `amber`, or `white`, THEN THE Runtime_Binary SHALL write a usage message naming the `--theme` flag to standard error and SHALL terminate with the Usage_Exit_Code.

### Requirement 4: Determine the terminal size

**User Story:** As a user, I want the layout and word wrap to match my terminal, so that resizing the window between questions is honoured.

#### Acceptance Criteria

1. WHEN the Output_Mode is TUI_Mode, THE Runtime_Binary SHALL obtain the Terminal_Size through the Platform_Wrapper `PF-TERM-SIZE`.
2. IF the Platform_Wrapper reports that the Terminal_Size cannot be read, THEN THE Runtime_Binary SHALL use the Fallback_Size of 80 columns and 24 rows.
3. WHEN the Runtime_Binary is about to render an answer, THE Runtime_Binary SHALL obtain the Terminal_Size again so that a terminal resized since the previous answer is honoured.
4. WHEN the Runtime_Binary computes the Wrap_Width, THE Runtime_Binary SHALL set the Wrap_Width to the current terminal width minus one column.

### Requirement 5: Stream complete UTF-8 characters incrementally

**User Story:** As a user, I want each token to appear as it is produced without a broken character, so that a multi-byte glyph is never split across two writes.

#### Acceptance Criteria

1. WHEN the Generator emits a token id that is not a stop id, THE Streamer SHALL receive the UTF-8 bytes the Tokenizer_Decoder produces for that token id.
2. WHILE buffered bytes form a prefix that ends in the middle of a multi-byte UTF-8 character, THE Streamer SHALL retain the trailing incomplete-character bytes and SHALL write only the leading bytes that form complete UTF-8 characters.
3. WHEN the Streamer writes any run of bytes to standard output, THE Streamer SHALL flush buffered output through the Platform_Wrapper `PF-FLUSH` so that the bytes appear before the next forward pass runs.
4. WHEN the Generator signals that the current answer has ended, THE Streamer SHALL write any complete characters still held in its buffer and SHALL flush the output so that no emitted character is withheld after the answer completes.
5. WHEN two or more emitted tokens together form one multi-byte UTF-8 character, THE Streamer SHALL write that character only after the byte that completes it has been received.

### Requirement 6: Word-wrap the streamed answer

**User Story:** As a user, I want the answer to wrap on word boundaries within my terminal, so that no word is cut and the terminal never wraps a line on its own.

#### Acceptance Criteria

1. WHILE the Output_Mode is TUI_Mode, THE Streamer SHALL break the answer text onto a new line at a space boundary so that no rendered line exceeds the Wrap_Width.
2. THE Streamer SHALL NOT split a single word across two lines when that word fits within the Wrap_Width.
3. WHEN a word would extend past the Wrap_Width on the current line, THE Streamer SHALL place that whole word on the next line.
4. WHEN the Streamer wraps to a new line, THE Streamer SHALL write its own line break so that the terminal is never left to wrap the line automatically.
5. WHERE a single word is longer than the Wrap_Width, THE Streamer SHALL break that word at the Wrap_Width so that output continues on the next line.

### Requirement 7: Streamed bytes match an all-at-once detokenization

**User Story:** As a user, I want the streamed answer to contain exactly the characters the model produced, so that streaming never drops or adds a space such as rendering "saw it" as "sawit".

#### Acceptance Criteria

1. WHEN the Output_Mode is Plain_Mode, THE Runtime_Binary SHALL write to standard output exactly the UTF-8 bytes the Tokenizer_Decoder produces for the full ordered list of emitted token ids, with no byte added and no byte dropped.
2. WHEN the Output_Mode is Plain_Mode, THE Runtime_Binary SHALL write no ANSI escape byte to standard output.
3. WHEN the Streamer inserts a line break at a word boundary to wrap in TUI_Mode, THE Streamer SHALL make that inserted break replace the single inter-word space at that boundary, adding no space and keeping no original space in addition to the break.
4. WHEN the Streamer segments the emitted bytes across writes for the same answer in TUI_Mode, THE Streamer SHALL preserve every answer character so that the following reconstruction equals the Tokenizer_Decoder output for the full ordered list of emitted token ids detokenized all at once up to a single trailing-whitespace normalization and nothing else: take the Streamer's segmented output, strip every style and escape sequence, turn each Streamer-inserted word-boundary wrap break back into exactly one space, remove each Streamer-inserted mid-word break (per Requirement 6 acceptance criterion 5) with no space added, and apply the trailing-whitespace normalization, where a run of inter-word spaces the Streamer replaced with a word-boundary break reconstructs to exactly one space, a run of spaces at a line start (column zero) that did not fit on the line reduces to zero, and a run of spaces immediately before a model-produced newline or at the end of the answer is dropped; no other byte SHALL differ.
5. WHEN an emitted token's bytes contain a newline that the model itself produced, THE Streamer SHALL write that newline as answer content in TUI_Mode and in Plain_Mode, and THE Streamer SHALL keep a model-produced newline distinct from a Streamer-inserted wrap break so that the reconstruction in acceptance criterion 4 does not treat a model newline as a wrap break; a model-produced newline is itself answer content, and any run of inter-word spaces standing immediately before it is trailing whitespace on that line and is dropped.
6. THE Plain_Mode byte-parity check in Requirement 17 acceptance criterion 2 SHALL be the primary, authoritative guard against a dropped or added space such as rendering "saw it" as "sawit", because Plain_Mode inserts no wrap break and no escape sequence and its standard output must therefore equal the all-at-once detokenization byte for byte, and the TUI reconstruction in acceptance criterion 4 SHALL be the secondary guard.

### Requirement 8: Reset styling and restore flow on an aborted run

**User Story:** As a user, I want the terminal styling cleared if a run ends early, so that an interrupted answer does not leave colour bleeding into later output.

#### Acceptance Criteria

1. WHEN the Color_Switch is on and the Runtime_Binary reaches its exit after rendering any styled output, THE Runtime_Binary SHALL write a style-reset escape sequence through the Output_Router before terminating.
2. WHEN the Runtime_Binary reaches its exit, THE Runtime_Binary SHALL flush buffered output through the Platform_Wrapper `PF-FLUSH`.
3. WHEN the Color_Switch is on and the Runtime_Binary reaches its normal exit after having selected the Block_Cursor, THE Runtime_Binary SHALL restore the Default_Cursor through the Output_Router before terminating.
4. WHEN the Runtime_Binary is killed during generation and so cannot restore the Default_Cursor itself, THE Launcher SHALL restore the Default_Cursor as part of its exit trap (Requirement 15).

### Requirement 9: Render the startup banner

**User Story:** As a user, I want a phosphor-terminal banner on start, so that the demo opens with the project identity and the model facts.

#### Acceptance Criteria

1. WHEN the Output_Mode is TUI_Mode and the Runtime_Binary starts, THE TUI SHALL clear the screen through the Output_Router and render the Banner at the top of the screen before accepting the first query, so that the Logo appears at the top.
2. THE TUI SHALL render the Title_Bar between two double-rule lines, carrying the project name "COBOTRON", the phrase "COBOL inference core", and the model name "Llama 3.2 1B Instruct".
3. THE TUI SHALL render the Logo as a large ASCII-art rendering of the project name.
4. THE TUI SHALL render the Facts_Line reporting the layer count 16, the attention-head count 32, the context length 2048, and the active OpenBLAS thread count obtained through the BLAS_Wrapper `BL-THREAD-COUNT`.
5. THE TUI SHALL render the Ready_Line stating that the core is online, that `/new` starts a fresh discussion, and that typing `exit` or `/exit` leaves, and THE Ready_Line SHALL NOT state that a blank line leaves.
6. WHEN the TUI renders a rule line, THE TUI SHALL write it at Dim Intensity through the Output_Router.
7. WHEN the TUI renders a heading, THE TUI SHALL write it at Bright Intensity through the Output_Router.

### Requirement 10: Show loading progress

**User Story:** As a user, I want to see progress while the weights load, so that the startup never looks hung.

#### Acceptance Criteria

1. WHILE the Runtime_Binary maps the weights and builds the rotary tables in TUI_Mode, THE TUI SHALL render the Loading_Indicator naming each loading step as that step is reached, the mapping of the weights and the building of the rotary tables.
2. WHEN a loading step completes in TUI_Mode, THE TUI SHALL report the elapsed seconds that step took, printing a per-step elapsed figure as the step finishes rather than a live-updating counter, so that the runtime shows forward progress across the loading steps and never appears hung.
3. THE TUI SHALL obtain the elapsed seconds from the Platform_Wrapper `PF-CLOCK`.

### Requirement 11: Run the interactive query loop

**User Story:** As a user, I want to ask one question after another, so that I can run several queries in one session and leave when I am done.

#### Acceptance Criteria

1. WHEN the Output_Mode is TUI_Mode and the Banner has been rendered, THE TUI SHALL render the Query_Prompt `USER:` at Bright Intensity, select the Block_Cursor through the Output_Router, and read one line of user input, with the user's typed input echoed in the active Theme colour.
2. WHEN the TUI has answered a query, THE TUI SHALL render a fresh Query_Prompt and read the next line of user input.
3. WHEN the user input line is an Exit_Command, THE Runtime_Binary SHALL end the read-eval loop and terminate with the Success_Exit_Code.
4. WHEN the user input line is a blank line, THE TUI SHALL ignore it, SHALL NOT end the read-eval loop, and SHALL render the Query_Prompt again and read the next line of user input.
5. WHEN the user input line is neither an Exit_Command nor a New_Command nor a blank line, THE TUI SHALL treat that line as the query for one answer.
6. WHEN the user input line is a New_Command, THE Runtime_Binary SHALL reset the conversation to the system prompt, THE TUI SHALL clear the screen through the Output_Router and reprint the Logo, and THE TUI SHALL render a fresh Query_Prompt without generating an answer for that line.
7. WHILE answering one query, THE Runtime_Binary SHALL process that query independently of every earlier query, resetting the key/value cache before the prefill of that query.

### Requirement 12: Show the prefill indicator and answer label

**User Story:** As a user, I want to see that the prompt is being processed and where the answer begins, so that the wait never looks frozen.

#### Acceptance Criteria

1. WHILE the Runtime_Binary runs the prefill phase for a query in TUI_Mode, THE TUI SHALL render the Prefill_Indicator reporting the prompt token count so the runtime never appears frozen.
2. WHEN the prefill phase completes and before the first answer character is streamed, THE TUI SHALL render the Answer_Label `COBOTRON:` at Bright Intensity at the same start column as the Query_Prompt's `USER:` label.
3. WHEN the TUI streams the answer text, THE TUI SHALL write it at Normal Intensity through the Output_Router, with the first answer character and every wrapped continuation line beginning at the same start column as the Answer_Label so that the answer and its wrap sit under `COBOTRON:`.

### Requirement 13: Render the status line after an answer

**User Story:** As a user, I want an instrument-panel summary after each answer, so that I can read the throughput and context use at a glance.

#### Acceptance Criteria

1. WHEN an answer completes in TUI_Mode, THE TUI SHALL render the Status_Line reporting only the Generation_Throughput in tokens per second as one compact line in the active Theme colour, and THE Status_Line SHALL carry no id count, no duration in seconds, and no `cobotron:` diagnostic text.
2. THE TUI SHALL compute the Generation_Throughput from the emitted id count and the decode duration the Generator already keeps, adding no new timing measurement.
3. THE TUI SHALL compute the Generation_Throughput as the emitted id count divided by the generation duration in seconds.
4. IF the generation duration used for the Generation_Throughput is zero, THEN THE TUI SHALL render the Status_Line without dividing by zero.
5. WHEN an answer completes, THE Runtime_Binary SHALL write the Diagnostic_Stats to standard error so that the gate and a `--trace-ids` run can read them, and SHALL NOT write the Diagnostic_Stats to standard output.

### Requirement 14: Manage the terminal mode during a session

**User Story:** As a user, I want my keystrokes kept out of the answer while the model runs, so that typing ahead does not corrupt the displayed text.

#### Acceptance Criteria

1. WHILE the Runtime_Binary generates an answer in TUI_Mode, THE Runtime_Binary SHALL place the terminal in raw, no-echo mode through the Platform_Wrapper `PF-RAW-MODE` so that keystrokes are not echoed into the answer.
2. WHEN the Runtime_Binary is about to read a user query line in TUI_Mode, THE Runtime_Binary SHALL place the terminal in cooked, echoing mode through the Platform_Wrapper `PF-COOKED-MODE` so that the user can see and edit the typed line.
3. WHEN the Runtime_Binary returns from generating an answer to reading the next query in TUI_Mode, THE Runtime_Binary SHALL discard any input received during generation through the Platform_Wrapper `PF-DISCARD-INPUT`.
4. WHEN the Runtime_Binary ends the read-eval loop in TUI_Mode, THE Runtime_Binary SHALL place the terminal in cooked, echoing mode before terminating.
5. WHILE the Runtime_Binary generates an answer in TUI_Mode, THE Runtime_Binary SHALL NOT change the terminal mode to re-enable the terminal's signal-generating characters (ISIG), so that the raw mode of acceptance criterion 1 leaves no mid-answer keyboard interrupt in M8; the supported ways to stop are between answers through an Exit_Command or by killing the process through the Launcher, and a single answer is bounded by the fixed 2048-token context.
6. THE Platform_Wrapper `PF-RAW-MODE` SHALL leave the terminal's output post-processing on, mapping each newline to a carriage-return-plus-newline, so that a line written during generation returns to the first column and the answer does not step one column further right on each line (the "staircase" defect); it SHALL leave the input flags unchanged so the query read still works and SHALL keep the signal-generating characters off as Requirement 14 acceptance criterion 5 requires.

### Requirement 15: Launcher script owns the environment and terminal restoration

**User Story:** As a user, I want one command that sets up the environment and always restores my terminal, so that the UI is safe to run even when the binary is killed.

#### Acceptance Criteria

1. THE Launcher SHALL install a shell trap that, on the `EXIT`, `INT`, `TERM`, and `HUP` signals, restores the terminal mode with `stty sane` and restores the Default_Cursor, installed before it starts the Runtime_Binary, so that the terminal mode and the cursor shape are restored however the Runtime_Binary terminates.
2. IF the Runtime_Binary file does not exist or is not executable, THEN THE Launcher SHALL write a diagnostic message to standard error and SHALL terminate with a non-zero exit code without starting the Runtime_Binary.
3. IF the weight file or the tokenizer file the Runtime_Binary will load does not exist, THEN THE Launcher SHALL write a diagnostic message to standard error and SHALL terminate with a non-zero exit code without starting the Runtime_Binary.
4. IF standard output is not a terminal, THEN THE Launcher SHALL write a diagnostic message to standard error and SHALL terminate with a non-zero exit code without starting the Runtime_Binary.
5. WHEN the environment checks pass, THE Launcher SHALL set the `OPENBLAS_NUM_THREADS` environment variable from the processor count reported by `nproc` before starting the Runtime_Binary.
6. WHEN the environment checks pass, THE Launcher SHALL forward its own command-line arguments to the Runtime_Binary.
7. WHEN the environment checks pass, THE Launcher SHALL run the Runtime_Binary as a child process it waits on, rather than replacing itself with the binary, so that its exit trap still runs when the binary is killed, and THE Launcher SHALL exit with the Runtime_Binary's exit status.
8. WHEN the environment checks pass, THE Launcher SHALL direct the Runtime_Binary's standard error away from the terminal so that the Diagnostic_Stats do not appear on the screen, SHALL send it to the file named by the `COBOTRON_LOG` environment variable when that variable is set, and SHALL discard it otherwise.

### Requirement 16: Document unsupported direct invocation and record a demo

**User Story:** As a user, I want the supported way to run the UI documented and a recorded demo for the README, so that I run it correctly and can see it without installing it.

#### Acceptance Criteria

1. THE Runtime_Binary documentation SHALL state that running the TUI without the Launcher is unsupported because terminal restoration depends on the Launcher.
2. THE Runtime_Binary documentation SHALL state the supported ways to stop generation, being between answers through an Exit_Command and killing the process through the Launcher which restores the terminal through its trap, and SHALL state that there is no mid-answer keyboard interrupt because raw mode clears the terminal's signal-generating characters (ISIG) during generation.
3. WHEN the Demo_Recorder runs, THE Demo_Recorder SHALL record one interactive session through the Launcher with `vhs`, or alternatively with `asciinema` plus `agg`, and produce an animated GIF file for the README, using that recording tool as a development-only dependency and not a runtime dependency and not C source.
4. THE documentation that changes with this milestone SHALL be updated in the same milestone that changes the behaviour.

### Requirement 17: Streaming and mode tests

**User Story:** As a developer, I want automated checks that the output arrives incrementally and that plain and no-colour modes stay clean, so that a streaming regression is caught without judging the look by eye.

#### Acceptance Criteria

1. WHEN the piped-streaming test runs the Runtime_Binary on the acceptance prompt with standard output captured incrementally, THE piped-streaming test SHALL assert that the answer bytes arrive in more than one separately flushed piece rather than a single block.
2. WHEN the byte-parity test runs the Runtime_Binary in Plain_Mode on the acceptance prompt, THE byte-parity test SHALL assert that the captured standard-output bytes equal, byte for byte, the Tokenizer_Decoder output for the full ordered list of emitted token ids detokenized all at once.
3. WHEN the no-colour test runs the Runtime_Binary with the `--no-color` flag, THE no-colour test SHALL assert that the captured standard output contains no ESC (0x1B) byte.
4. WHEN the word-wrap test runs the Runtime_Binary in TUI_Mode at a terminal width of 40 columns on a prompt whose answer exceeds one line, THE word-wrap test SHALL assert that no rendered answer line exceeds 39 columns and that no word is split across two lines except a word longer than 39 columns.

### Requirement 18: TUI and terminal-restoration tests

**User Story:** As a developer, I want automated checks that the banner renders and that the terminal is always restored, so that the milestone gate proves the demo opens correctly and leaves the terminal usable.

#### Acceptance Criteria

1. WHEN the TUI test runs the Runtime_Binary under a pseudo-terminal on the acceptance prompt with the binary's standard error captured separately from the pseudo-terminal, THE TUI test SHALL assert that the pseudo-terminal capture contains the Banner, the streamed answer, and the Status_Line, and that the output ends with an SGR style-reset escape sequence.
2. WHEN the launcher-kill test starts the Launcher under a pseudo-terminal, lets generation begin, and kills the launched process, THE launcher-kill test SHALL assert that the pseudo-terminal is left in cooked mode with echo on after the process dies.
3. WHEN an M8 COBOL test driver passes, THE driver SHALL print a final line of the form `<NAME> TESTS: all passed` and SHALL exit 0.
4. WHEN the M8_Gate target runs through the Build_System, THE M8_Gate SHALL run the piped-streaming, byte-parity, no-colour, word-wrap, TUI, launcher-kill, and TUI-behaviour checks and SHALL fail if any one of them fails.
5. THE Build_System SHALL build each M8 test driver to `build/test-<name>` and SHALL be the entry point for every M8 test.
6. WHEN the TUI-behaviour test runs the Runtime_Binary under a pseudo-terminal on the acceptance prompt, THE TUI-behaviour test SHALL assert that no captured line steps right of the previous line's start, that is, every newline in the capture is preceded by a carriage return so each line begins at the first column (no staircase).
7. WHEN the TUI-behaviour test runs the Runtime_Binary under a pseudo-terminal, THE TUI-behaviour test SHALL assert, after stripping escape sequences, that the `USER:` Query_Prompt label and the `COBOTRON:` Answer_Label begin at the same column.
8. WHEN the TUI-behaviour test runs the Runtime_Binary under a pseudo-terminal, THE TUI-behaviour test SHALL assert that the Status_Line on the pseudo-terminal reports tokens per second and contains no id count and no `cobotron:` diagnostic text, and that the binary's separately captured standard error does contain the Diagnostic_Stats.
9. WHEN the TUI-behaviour test feeds a blank line and then an Exit_Command, THE TUI-behaviour test SHALL assert that the blank line did not end the loop and the Exit_Command did, by observing that the prompt was shown again after the blank line and the process exited with the Success_Exit_Code after the Exit_Command.
10. WHEN the TUI-behaviour test feeds a query, then `/new`, then an Exit_Command, THE TUI-behaviour test SHALL assert that `/new` cleared the screen and reprinted the Logo without producing an answer for the `/new` line.
11. WHEN the TUI-behaviour test runs the Runtime_Binary under a pseudo-terminal to a normal `exit`, THE TUI-behaviour test SHALL assert that the capture restores the Default_Cursor before the process exits.
12. WHEN the M8 TUI-behaviour, word-wrap, and launcher-kill checks are aggregated, THE Build_System SHALL expose them through one make target that prints `M8-TUI-CHECKS TESTS: all passed` on success.

### Requirement 19: An all-green TUI with no un-styled byte on screen

**User Story:** As a user, I want the whole interface in one green palette, so that nothing on screen is white or plain.

#### Acceptance Criteria

1. WHILE the Output_Mode is TUI_Mode and the Color_Switch is on, THE Runtime_Binary SHALL render every byte it writes to the screen within the active Theme's styling, so that the chrome, the Logo, the labels, the typed input, the answer, and the Status_Line all appear in the Theme colour and no un-styled byte is written to the screen.
2. WHEN the TUI renders the startup loading lines and the Facts_Line, THE TUI SHALL write them in the active Theme colour through the Output_Router like the rest of the chrome.
3. WHILE the user types a query in TUI_Mode with the Color_Switch on, THE Runtime_Binary SHALL leave the active Theme's styling open across the read so that the echoed input is shown in the Theme colour rather than the terminal's default colour.
4. WHEN the Output_Mode is TUI_Mode, THE Runtime_Binary SHALL keep the Diagnostic_Stats off the screen so that no plain `cobotron:` line is written to standard output.
