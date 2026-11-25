# Requirements Document

## Introduction

M8c of the COBOTRON roadmap: a polish round on the full-screen green-screen TUI delivered by M8a (spec `m8-streaming-tui`) and M8b (spec `m8-full-screen`). M8a added streaming output, the green-on-black phosphor TUI, and the launcher that owns terminal restoration. M8b pinned and centered the logo at the top, added a live tokens-per-second panel, streamed the conversation in a scroll region below the header, and added the full-screen teardown. M8c layers on top of both without rewriting their components.

M8c is the set of small changes the maintainer wanted only after living with the app: a cleaner screen (no per-step load lines, nothing between an answer and the next prompt), consistent speaker labels (both `USER:` and `COBOTRON:` put the label on its own line and the text below), a new block-character banner with the title and model lines brought back under it, a Ctrl-C that quits the whole app with the terminal restored, a green block cursor to match the theme, a launcher that actually passes the model paths so it works from any working directory, and the finish of the M8b `/new` migration in the M8a pty test. It deliberately reverses two earlier decisions (the "no mid-answer keyboard interrupt" stance and M8a's raw mode with the signal-generating characters off), and those reversals are stated with their reason where they occur.

Several hard constraints from the project steering carry straight into these requirements and are non-negotiable:

- **No new foreign call and no new wrapper entry.** Every behaviour reuses an existing CALL: the terminal-mode `stty` calls already in the Platform_Wrapper, the existing `PF-CLOCK`/`PF-FLUSH` entries, and the Output_Router. No new glibc or OpenBLAS symbol, no C source, no new signal handler in the binary.
- **Router-only escapes.** Every ANSI escape byte is emitted only inside `cobol/output-router.cob` (prefix `OR-`). The sole permitted exception stays the Launcher exit trap in `scripts/cobotron-tui.sh`. The new cursor-colour escape is added as a new Output_Router entry, nowhere else.
- **Plain_Mode / `--no-color` keeps its byte-parity and zero-escape contract.** When the Color_Switch is off, zero escape bytes are written and standard output is byte-identical to the documented plain baseline. The new cursor-colour escape is gated on the Color_Switch like every other escape.
- **The FFI audit and the router-invariant scan stay green.** `tests/python/test_m8b_router_scan.py` and the FFI audit must continue to pass; the router-invariant scan excludes `cobol/output-router.cob` and does not scan the Launcher.

Milestone gate (follow-up polish, measured against observable terminal and byte behaviour): the screen is clean (no load lines, nothing between an answer and the next prompt), both labels sit on their own line, the new banner with the title and model lines renders centered by display column, Ctrl-C under the Launcher quits with the terminal restored, the cursor is green while running and reset on every exit, the Launcher runs from any working directory, and the Plain_Mode byte-parity, router-only, and FFI audits stay green.

Facts that shape the requirements (from the M8a spec `m8-streaming-tui`, the M8b spec `m8-full-screen`, the Launcher `scripts/cobotron-tui.sh`, the banner copybook `cobol/copy/banner.cpy`, the M8a pty test `tests/integration/m8-tui.sh`, and the project steering):

- The Generator keeps, for one answer, the prompt id count, the emitted id count, and the prefill and decode durations in seconds through the existing `PF-CLOCK` entry. M8c adds no new counter and no new timing read.
- The Output_Router (`cobol/output-router.cob`, prefix `OR-`) is the single COBOL runtime program that holds an ANSI escape byte. M8a/M8b gave it the styled-run, cursor-shape (DECSCUSR), screen-clear, alternate-screen, scroll-region, cursor-position, and cursor-save/restore entries, each gated by the Color_Switch.
- The Platform_Wrapper (`cobol/platform.cob`, prefix `PF-`) is the only program allowed to call glibc. Its `PF-RAW-MODE` and `PF-COOKED-MODE` entries change the terminal mode through `stty`. M8a's `PF-RAW-MODE` turns the signal-generating characters (ISIG) off during generation; M8c changes that `stty` invocation and adds no new entry.
- The Launcher runs the Runtime_Binary as a waited-on child (not `exec`) so its `trap` fires on a kill, and the trap already restores termios with `stty sane`, resets the Scroll_Region (`ESC[r`), leaves the Alternate_Screen (`ESC[?1049l`), and restores the Default_Cursor (`ESC[0 q`) on `EXIT`, `INT`, `TERM`, and `HUP`. The Launcher validates the binary, the weight file, the tokenizer file, and that stdout is a terminal, and computes the absolute weight and tokenizer paths, but currently does not pass them to the binary and sends the binary's standard error to `/dev/null` unless `COBOTRON_LOG` is set.
- The banner copybook stores the logo as six `PIC X(64)` rows (`BN-LOGO` / `BN-LOGO-ROWS`), the title as `BN-TITLE`, and the model name as `BN-MODEL`. The M8a title text was "COBOTRON  -  COBOL inference core". M8b's Pinned_Header renders the centered logo, the live panel, and a separator rule, and dropped the M8a title and model lines from the header.
- The M8a `Logo width` used for centering is a trimmed byte length. That is correct for the ASCII logo but wrong for a multi-byte UTF-8 banner, where byte length overstates the display width.

Out of scope for M8c (accepted limitations, stated so they are not mistaken for omissions):

- **No new foreign call for signals.** Ctrl-C is made to quit by leaving the signal-generating characters on in the generation `stty` mode and relying on the Launcher's existing `INT` trap for teardown. The bare binary has no signal handler of its own, so a clean full-screen teardown on Ctrl-C depends on running through the Launcher; running the bare binary and pressing Ctrl-C leaving alternate-screen residue is an accepted limitation.
- **No back-to-prompt interrupt.** Ctrl-C quits the whole application; it does not cancel one answer and return to the prompt (that would need a new foreign call).
- **Cursor colour is terminal-dependent.** OSC 12 is widely but not universally supported; a terminal that ignores it keeps its default cursor colour, with no error from the runtime.
- Everything M8a and M8b placed out of scope stays out of scope: the installer and clean-clone suite (M9), performance work (M7), any model other than Llama 3.2 1B Instruct float32, and any context length other than 2048. Plain_Mode behaviour is unchanged except for the removals in Requirement 1, which apply equally to both modes where they concern diagnostics.

## Glossary

- **Runtime_Binary**: `build/cobotron`, the single executable M8a and M8b extended; M8c extends its main program `cobol/cobotron.cob`, the Output_Router, the TUI, and the banner copybook.
- **Generator**: the generation loop inside `cobol/cobotron.cob` that runs the prefill and decode phases, keeping the prompt id count, the emitted id count, and the prefill and decode durations in seconds through the existing `PF-CLOCK` entry.
- **Output_Router**: the COBOL program `cobol/output-router.cob` (program-id `OUTPUT-ROUTER`, prefix `OR-`), the only COBOL runtime program under `cobol/` allowed to write an ANSI escape byte; M8c adds the cursor-colour entry inside this program and nowhere else.
- **TUI**: the terminal-user-interface component `cobol/tui.cob` (prefix `TU-`) that renders the Pinned_Header, the labels, and the conversation chrome through the Output_Router and holds no escape byte of its own.
- **Streamer**: the COBOL component `cobol/streamer.cob` (prefix `ST-`) that releases only complete UTF-8 characters and word-wraps the answer at the terminal width minus one column; its wrap logic is unchanged by M8c.
- **Platform_Wrapper**: the COBOL program `cobol/platform.cob` (prefix `PF-`), the only program allowed to call glibc, exposing `PF-IS-TTY`, `PF-TERM-SIZE`, `PF-RAW-MODE`, `PF-COOKED-MODE`, `PF-DISCARD-INPUT`, `PF-CLOCK`, and `PF-FLUSH`; M8c adds no entry to it and changes only the `stty` invocation inside `PF-RAW-MODE`.
- **Launcher**: the shell script `scripts/cobotron-tui.sh` that validates the environment, sets the OpenBLAS thread count, runs the Runtime_Binary as a waited-on child, and restores the terminal on every exit path through its exit trap.
- **Color_Switch**: the internal on/off state that enables styled output; it is off in Plain_Mode, when `--no-color` is present, and when stdout is not a terminal. Every M8c escape sequence is written only when the Color_Switch is on.
- **TUI_Mode**: the output mode in which the TUI renders the phosphor interface with ANSI escape sequences and colour.
- **Plain_Mode**: the output mode in which the runtime writes plain text with no ANSI escape sequence and no colour, keeping the one-shot byte-parity contract.
- **Logo**: the ASCII-or-UTF-8 block-character rendering of the project name stored in `cobol/copy/banner.cpy` and rendered in the Logo_Region of the Pinned_Header.
- **New_Banner**: the replacement Logo introduced by M8c: a block-character rendering of three rows, each approximately 58 display columns wide, whose glyphs are multi-byte UTF-8 characters of three bytes each; the exact glyph bytes are supplied at implementation and are not fixed by these requirements.
- **Logo_Display_Width**: the width of the Logo measured in display columns (the count of rendered character cells of the longest Logo row after trailing blanks are removed), as distinct from the byte length of the stored row.
- **Title_Line**: the banner line carrying the text "COBOTRON  -  COBOL inference engine" (the M8c wording, which replaces the M8a "COBOL inference core"), stored as `BN-TITLE`.
- **Model_Line**: the banner line carrying the text "Llama 3.2 1B Instruct", stored as `BN-MODEL`, unchanged from M8a.
- **Pinned_Header**: the fixed block of rows at the top of the screen, above the Scroll_Region, that does not scroll; in M8c it is composed of the Logo_Region, the Title_Line, the Model_Line, the Live_Stats_Panel, and the separator row.
- **Logo_Region**: the rows of the Pinned_Header that display the New_Banner, horizontally centered within the current terminal width.
- **Live_Stats_Panel**: the row of the Pinned_Header, below the Model_Line, that displays the prefill and decode tokens-per-second figures and is rewritten in place during generation, as in M8b.
- **Header_Height**: the number of terminal rows the Pinned_Header occupies, counting the Logo_Region, the Title_Line, the Model_Line, the Live_Stats_Panel, and the separator row.
- **Scroll_Region**: the band of terminal rows below the Pinned_Header within which the conversation scrolls, set with the DECSTBM sequence and reset to the full screen on teardown, as in M8b.
- **User_Label**: the `USER:` heading the TUI renders before the user's query.
- **Answer_Label**: the `COBOTRON:` heading the TUI renders before the streamed answer.
- **Trace_Ids_Output**: the bare token id numbers written to standard error when the `--trace-ids` flag is present, relied on by the wrap and byte-parity tests.
- **Block_Cursor**: the steady block cursor shape the TUI selects through the Output_Router while running (DECSCUSR), as in M8a.
- **Default_Cursor**: the terminal's default cursor shape restored through the Output_Router on exit, as in M8a.
- **Cursor_Color_Set**: the OSC 12 escape sequence (`ESC]12;<green>`) that sets the terminal cursor colour to the theme green.
- **Cursor_Color_Reset**: the OSC 112 escape sequence (`ESC]112`) that resets the terminal cursor colour to its default.
- **Full_Screen_Teardown**: the ordered restoration the Runtime_Binary performs when it leaves TUI_Mode (reset the Scroll_Region, leave the Alternate_Screen, restore the Default_Cursor, reset styling, and flush), from M8b Requirement 8; M8c adds the Cursor_Color_Reset to it.
- **Build_System**: the top-level `Makefile`, the entry point for every build and test step.
- **M8c_Gate**: the aggregate make target that runs the M8c-updated pseudo-terminal and byte checks.
- **Success_Exit_Code**: the process exit code 0, meaning the run completed normally.

## Requirements

### Requirement 1: Clean the startup and between-turn screen

**User Story:** As a user, I want the screen to show only the conversation, so that nothing but the logo, my question, and the answer is on screen.

#### Acceptance Criteria

1. WHILE the Output_Mode is TUI_Mode and the Runtime_Binary maps the weights and builds the rotary tables, THE Runtime_Binary SHALL render no per-step load line reporting the elapsed seconds of a loading step, superseding M8a Requirement 10 acceptance criteria 1 and 2, because the maintainer wants the loading output removed from the screen.
2. WHEN an answer completes in TUI_Mode, THE Runtime_Binary SHALL render no status line reporting tokens per second, superseding M8a Requirement 13 acceptance criterion 1, because the between-turn screen is to carry no status line.
3. WHEN an answer completes in TUI_Mode, THE Runtime_Binary SHALL render no rule line between that answer and the next User_Label, superseding the M8a between-turn rule, because nothing is to appear between an answer and the next prompt.
4. WHEN an answer completes, THE Runtime_Binary SHALL write no `cobotron:` diagnostic block carrying the prompt id count, the emitted id count, or any duration in seconds to standard output or to standard error, removing that diagnostic block entirely rather than directing it off the screen, superseding M8a Requirement 13 acceptance criterion 5.
5. WHILE the Runtime_Binary runs the prefill phase for a query in TUI_Mode, THE Runtime_Binary SHALL render no prefill indicator reporting the prompt token count, superseding M8a Requirement 12 acceptance criterion 1, because that indicator is removed from the screen.
6. WHEN an answer completes in TUI_Mode, THE Runtime_Binary SHALL render, between the last answer byte and the next User_Label, only the line breaks needed to separate the two, and SHALL render no other visible text.

### Requirement 2: Keep the trace-ids output

**User Story:** As a developer, I want the bare token ids still written under `--trace-ids`, so that the wrap and byte-parity tests keep their input.

#### Acceptance Criteria

1. WHEN the `--trace-ids` flag is present, THE Runtime_Binary SHALL write the Trace_Ids_Output as bare token id numbers to standard error, as before this milestone.
2. WHEN the `--trace-ids` flag is absent, THE Runtime_Binary SHALL write no token id numbers to standard error.
3. THE Trace_Ids_Output SHALL be the only diagnostic output the Runtime_Binary writes to standard error, so that the diagnostic block removed in Requirement 1 does not reappear on standard error.

### Requirement 3: Put both speaker labels on their own line

**User Story:** As a user, I want `USER:` and `COBOTRON:` to look the same, so that each label sits on its own line with the text beneath it.

#### Acceptance Criteria

1. WHEN the TUI renders the User_Label in TUI_Mode, THE TUI SHALL write the `USER:` label on its own line and SHALL echo the user's typed query on the following line, beginning at the same start column as the label, superseding the M8a inline echo of the input beside `USER:`.
2. WHEN the TUI renders the Answer_Label in TUI_Mode, THE TUI SHALL write the `COBOTRON:` label on its own line and SHALL begin the streamed answer on the following line, beginning at the same start column as the label, as in M8a.
3. THE TUI SHALL render the `USER:` label and the `COBOTRON:` label at the same start column.
4. THE Streamer SHALL wrap the answer with the same wrap logic it used in M8a, wrapping at the terminal width minus one column, and M8c SHALL NOT change the Streamer wrap logic, because placing the answer on the line below the label removes the first-line wrap-width special case that inlining the answer beside the label would have required.

### Requirement 4: Render the new block-character banner

**User Story:** As a user, I want a new block-character logo, so that the header looks like a designed banner rather than figlet art.

#### Acceptance Criteria

1. THE Runtime_Binary SHALL render the New_Banner as the Logo, a block-character rendering of three rows, replacing the six-row M8a logo.
2. THE banner storage in `cobol/copy/banner.cpy` SHALL hold each full New_Banner row including its multi-byte UTF-8 glyph bytes, where a row of approximately 58 display columns of three-byte glyphs occupies approximately 170 bytes, so that no New_Banner byte is truncated by a storage field that is too small.
3. WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL compute the Logo_Display_Width as the number of display columns of the longest New_Banner row after trailing blanks are removed, counted in display columns rather than in bytes, superseding the M8a trimmed-byte-length width, because the multi-byte glyphs make byte length overstate the display width.
4. WHEN the Runtime_Binary centers the Logo_Region within the current terminal width, THE Runtime_Binary SHALL apply to every New_Banner row a left padding equal to the integer part of the current terminal width minus the Logo_Display_Width divided by two.
5. IF the Logo_Display_Width is greater than or equal to the current terminal width, THEN THE Runtime_Binary SHALL place every New_Banner row starting at the first column with zero left padding.
6. WHILE the Color_Switch is on, WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL render every New_Banner byte through the Output_Router in the active Theme styling.
7. WHILE the Color_Switch is off, WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL render every New_Banner byte through the Output_Router without Theme styling and without any escape byte.

### Requirement 5: Restore the title and model lines and recompute the header geometry

**User Story:** As a user, I want the title and model name back under the logo, so that the header names the project and the model again.

#### Acceptance Criteria

1. WHEN the Runtime_Binary renders the Pinned_Header in TUI_Mode, THE Runtime_Binary SHALL render the Title_Line carrying the text "COBOTRON  -  COBOL inference engine" and the Model_Line carrying the text "Llama 3.2 1B Instruct" on two rows between the Logo_Region and the Live_Stats_Panel, restoring the two lines M8b dropped from the header.
2. THE Title_Line text SHALL read "COBOTRON  -  COBOL inference engine", replacing the M8a "COBOTRON  -  COBOL inference core", because the wording changes "core" to "engine".
3. WHEN the Runtime_Binary renders the Title_Line, the Model_Line, the Live_Stats_Panel, and the separator row, THE Runtime_Binary SHALL left-align each of those lines at the first column, matching the Live_Stats_Panel and the separator alignment.
4. WHEN the Runtime_Binary computes the Header_Height in TUI_Mode, THE Runtime_Binary SHALL count the three Logo_Region rows, the Title_Line, the Model_Line, the Live_Stats_Panel, and the separator row consistently, so that the Live_Stats_Panel row, the separator row, and the Scroll_Region top margin all follow from the three-row logo and the two restored lines together.
5. WHEN the Runtime_Binary sets the Scroll_Region in TUI_Mode, THE Runtime_Binary SHALL set the Scroll_Region top margin to the row immediately below the last Pinned_Header row computed from the recomputed Header_Height, preserving the M8b pinned-header invariant that the conversation never writes on a Pinned_Header row.
6. WHEN the Runtime_Binary streams a conversation line into the Scroll_Region, THE Runtime_Binary SHALL leave every Pinned_Header row unchanged, preserving the M8b invariant that the header stays byte-identical as the conversation scrolls.

### Requirement 6: Make Ctrl-C quit in TUI_Mode

**User Story:** As a user, I want Ctrl-C to quit the application with my terminal restored, so that I can stop the app at any time without being stranded on the alternate screen.

#### Acceptance Criteria

1. WHILE the Runtime_Binary generates an answer in TUI_Mode, THE Platform_Wrapper `PF-RAW-MODE` SHALL leave the terminal's signal-generating characters (ISIG) on so that a keyboard Ctrl-C delivers SIGINT to the process, superseding the M8a Requirement 14 acceptance criterion 5 stance, the signal-off clause of M8a Requirement 14 acceptance criterion 6, and the M8b out-of-scope note "no mid-answer keyboard interrupt", while the raw, no-echo mode of M8a Requirement 14 acceptance criterion 1 is preserved by this requirement's acceptance criterion 5 and is not superseded, because the maintainer now wants Ctrl-C to quit the application.
2. WHEN the Runtime_Binary is run through the Launcher in TUI_Mode and the user presses Ctrl-C during generation, THE Launcher SHALL restore the terminal through its existing `INT` exit trap (M8a Requirement 9), leaving the main screen, the full-screen scroll margins, the Default_Cursor, and cooked mode with echo on, and the process SHALL terminate.
3. WHILE the Runtime_Binary generates an answer in TUI_Mode, THE Platform_Wrapper `PF-RAW-MODE` SHALL neutralize the SIGQUIT character (Ctrl-\) and the SIGTSTP character (Ctrl-Z) through the same `stty` invocation it already uses, so that Ctrl-\ does not produce a core dump and Ctrl-Z does not suspend the process onto a stranded alternate screen.
4. THE Platform_Wrapper SHALL make the terminal-mode changes of acceptance criteria 1 and 3 through the existing `stty` call and SHALL add no new foreign call and no new wrapper entry.
5. WHILE the Runtime_Binary generates an answer in TUI_Mode, THE Platform_Wrapper `PF-RAW-MODE` SHALL keep echo off and keep the terminal's output post-processing on (the M8a anti-staircase behaviour), changing only the signal-character handling of acceptance criteria 1 and 3.
6. WHERE the bare Runtime_Binary is run without the Launcher, THE Runtime_Binary SHALL NOT be required to leave the Alternate_Screen on a Ctrl-C, because the binary installs no signal handler of its own and adding one would require a new foreign call; this is an accepted limitation, and a clean full-screen teardown on Ctrl-C depends on running through the Launcher.

### Requirement 7: Colour the cursor green

**User Story:** As a user, I want the block cursor in the theme green, so that the cursor matches the phosphor palette instead of staying white.

#### Acceptance Criteria

1. THE Output_Router SHALL expose a new entry that writes the Cursor_Color_Set escape sequence (OSC 12, `ESC]12;<green>`) and the Cursor_Color_Reset escape sequence (OSC 112, `ESC]112`), and THE Output_Router SHALL be the only COBOL runtime program under `cobol/` that writes those two escape sequences.
2. WHEN the Runtime_Binary selects the Block_Cursor in TUI_Mode with the Color_Switch on, THE Runtime_Binary SHALL write the Cursor_Color_Set escape sequence through the Output_Router so that the cursor is shown in the theme green.
3. WHILE the Color_Switch is off, THE Output_Router SHALL write no Cursor_Color_Set and no Cursor_Color_Reset escape byte, so that a Plain_Mode or `--no-color` run emits none of those bytes.
4. WHEN the Runtime_Binary performs the Full_Screen_Teardown (M8b Requirement 8) with the Color_Switch on, THE Runtime_Binary SHALL write the Cursor_Color_Reset escape sequence through the Output_Router as part of that ordered teardown so that the cursor colour is restored before the process exits.
5. THE Launcher exit trap SHALL write the Cursor_Color_Reset escape sequence on the `EXIT`, `INT`, `TERM`, and `HUP` signals, alongside the terminal, scroll-region, alternate-screen, and Default_Cursor restoration it already performs (M8a Requirement 9), so that a kill never leaves the cursor colour changed.
6. WHERE the terminal does not support OSC 12, THE Runtime_Binary SHALL continue without error and the terminal SHALL keep its default cursor colour, because OSC 12 is widely but not universally supported.

### Requirement 8: Fix the launcher so it runs from any working directory

**User Story:** As a user, I want `scripts/cobotron-tui.sh` to start the app from any directory, so that the launcher works outside the repository root instead of failing silently.

#### Acceptance Criteria

1. WHEN the Launcher's environment checks pass, THE Launcher SHALL start the Runtime_Binary with the `--weights` flag set to the absolute weight-file path and the `--tokenizer` flag set to the absolute tokenizer-file path it already computes, so that the binary loads its model regardless of the current working directory.
2. WHEN the Launcher's environment checks pass, THE Launcher SHALL start the Runtime_Binary with the `--theme green` flag.
3. WHEN the Launcher's environment checks pass, THE Launcher SHALL forward every argument it was given to the Runtime_Binary in addition to the flags of acceptance criteria 1 and 2.
4. WHEN the Launcher starts the Runtime_Binary, THE Launcher SHALL NOT direct the Runtime_Binary's startup failure output to `/dev/null`, so that a failure to start surfaces to the user rather than being discarded.
5. WHEN the Launcher is run from a working directory other than the repository root and the environment checks pass, THE Launcher SHALL start the Runtime_Binary successfully, so that the launcher's "works from any working directory" claim is true.
6. IF the weight file or the tokenizer file does not exist, THEN THE Launcher SHALL write a diagnostic message to standard error and SHALL terminate with a non-zero exit code without starting the Runtime_Binary, as in M8a.

### Requirement 9: Finish the /new migration in the M8a pty test

**User Story:** As a developer, I want the M8a pty test to match the M8b pinned `/new`, so that the test stops asserting the old scrolling semantics.

#### Acceptance Criteria

1. WHEN the M8a pty test (`tests/integration/m8-tui.sh`) feeds a query, then `/new`, then an Exit_Command, THE M8a pty test SHALL assert that after `/new` the conversation region is cleared, the Pinned_Header stays byte-identical in its fixed position, and exactly one `COBOTRON:` Answer_Label appears for the one real query, aligning with M8b Requirement 7 acceptance criterion 4.
2. THE M8a pty test SHALL NOT assert that the Logo appears two or more times and SHALL NOT assert that the screen is cleared two or more times, dropping the M8a `/new` scrolling heuristics, because logo pinning on `/new` is covered by the M8b pinned-header check and the M8b `/new` behaviour keeps the logo pinned rather than reprinting it.
3. THE M8a pty test comment describing the `/new` assertion SHALL be updated to describe the pinned behaviour, so that the comment matches the assertion.

### Requirement 10: Update the test suite to the new screen and new behaviour

**User Story:** As a developer, I want the pty checks and the gate updated to the M8c screen, so that the gate proves the new look and behaviour rather than the old one.

#### Acceptance Criteria

1. WHEN the M8b pty checks and the M8a gate run after M8c, THE checks SHALL expect the New_Banner rows, the Title_Line and Model_Line, the cleaned-up after-answer screen (no status line, no rule, no diagnostic block), and the `USER:` label with the echoed input on the following line.
2. WHEN the logo-centering check runs, THE logo-centering check SHALL compute the expected left padding from the Logo_Display_Width in display columns rather than from the byte length of a Logo row.
3. WHEN a Ctrl-C check starts the Launcher under a pseudo-terminal, lets at least one answer token appear, and sends SIGINT during generation, THE Ctrl-C check SHALL assert that the process exits and that the pseudo-terminal is left on its main screen with the Scroll_Region reset, the Default_Cursor restored, the cursor colour reset, and cooked mode with echo on.
4. WHEN the Ctrl-C check inspects the capture, THE Ctrl-C check SHALL assert that the exit is the clean Launcher teardown path and SHALL assert the absence of a GnuCOBOL abort message, because GnuCOBOL installs its own default SIGINT handling and the check must prove the clean path rather than a runtime abort.
5. WHEN a cursor-colour check runs the Runtime_Binary under a pseudo-terminal with the Color_Switch on, THE cursor-colour check SHALL assert that the Cursor_Color_Set escape sequence is written while running and that the Cursor_Color_Reset escape sequence is written on teardown before the process exits.
6. WHEN the cursor-colour check runs the Runtime_Binary with the `--no-color` flag, THE cursor-colour check SHALL assert that the capture contains no Cursor_Color_Set and no Cursor_Color_Reset escape byte.
7. WHEN the router-invariant scan and the FFI audit run after M8c, THE router-invariant scan SHALL find every ANSI escape byte only in `cobol/output-router.cob` (excluding the Launcher it does not scan) and THE FFI audit SHALL find no new foreign call, so that both audits stay green.
8. WHEN the Plain_Mode byte-parity check runs on the acceptance prompt after M8c, THE byte-parity check SHALL assert that standard output equals, byte for byte, the Tokenizer decoder output for the full ordered list of emitted token ids, with no escape byte, so that the M8c removals and additions leave the Plain_Mode contract unchanged.
