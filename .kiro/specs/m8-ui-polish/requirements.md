# Requirements Document

## Introduction

M8d of the COBOTRON roadmap: a small follow-up polish round on the full-screen green-screen TUI delivered by M8a (spec `m8-streaming-tui`), M8b (spec `m8-full-screen`), and M8c (spec `m8-ui-refinements`). M8a added streaming output, the green-on-black phosphor TUI, and the launcher that owns terminal restoration. M8b pinned and centered the logo, added the live tokens-per-second panel, streamed the conversation in a scroll region below the header, and added the full-screen teardown. M8c cleaned the screen, put both speaker labels on their own line, replaced the figlet logo with a three-row block-character banner (centered by display column), restored the title and model lines, made Ctrl-C quit, coloured the cursor green, and fixed the launcher.

M8d is five small changes the maintainer wanted only after living with the M8c app. It is follow-up polish, not a split of earlier scope. The five changes are: (1) a new, bigger eight-row block-character logo in place of the M8c three-row logo; (2) one blank line between the logo and the title line, inside the pinned header; (3) the user's echoed prompt text rendered at the same intensity as the answer (Normal) to match it, leaving only the `USER:` and `COBOTRON:` labels bright; (4) one blank line after the live stats panel and the separator rule, also inside the pinned header, before the conversation; and (5) one blank line after each user prompt and each answer so the conversation breathes, inside the scroll region so it scrolls with the content. Changes 1, 2, and 4 together push the header taller, so the header geometry (header height, the title/model/panel/separator row numbers, and the scroll-region top) recomputes while the M8b/M8c pinned-header invariant still holds.

Where a change reverses or relaxes an earlier decision, the requirement says so and cites the specific earlier requirement and the reason:

- Change 1 **supersedes** M8c Requirement 4 acceptance criterion 1 (the three-row banner shape), because the maintainer provides a new, larger eight-row block-character logo.
- Change 3 **supersedes** the bright styling of the echoed prompt. That bright styling is produced by the M8c design leaving the Bright run open across the query read, which realizes M8c Requirement 3 acceptance criterion 1 together with M8a Requirement 19 acceptance criterion 3; M8c Requirement 3 has no acceptance criterion that names an intensity, so this requirement supersedes the derived behaviour and cites both source criteria. The reason: the maintainer wants only the labels bright and the typed input at the same intensity as the answer (Normal).
- Change 5 **relaxes** M8c Requirement 1 acceptance criterion 6 ("render only the line breaks needed to separate the two, and render no other visible text"), because the maintainer now wants one deliberate blank line after each prompt and each answer so the conversation breathes.

Several hard constraints from the project steering and from M8a/M8b/M8c carry straight into these requirements and are non-negotiable, stated here as non-regression requirements (Requirements 7):

- **No new foreign call and no new wrapper entry.** Every behaviour reuses an existing CALL; no new glibc or OpenBLAS symbol, no C source, no new Output_Router entry, no new Platform_Wrapper entry.
- **Router-only escapes.** Every ANSI escape byte is emitted only inside `cobol/output-router.cob` (prefix `OR-`). The sole permitted exception stays the Launcher exit trap in `scripts/cobotron-tui.sh`.
- **Plain_Mode / `--no-color` keeps its byte-parity and zero-escape contract.** When the Color_Switch is off, zero escape bytes are written and standard output is byte-identical to the documented plain baseline.
- **The FFI audit and the router-invariant scan stay green.**

Milestone gate (follow-up polish, measured against observable terminal and byte behaviour): the new eight-row logo renders centered by display column, one blank line sits between the logo and the title and one blank line sits after the panel and rule (both inside the pinned header), the echoed prompt matches the answer intensity while the labels stay bright, one blank line follows each prompt and each answer inside the scroll region, the pinned-header invariant holds with the taller header, and the Plain_Mode byte-parity, router-only, and FFI audits stay green.

Facts that shape the requirements (from the M8c spec `m8-ui-refinements` and its design, the M8b spec `m8-full-screen`, the M8a spec `m8-streaming-tui`, the banner copybook `cobol/copy/banner.cpy`, and the Output_Router `cobol/output-router.cob`):

- M8c stores the logo as three `PIC X(192)` rows (`BN-LOGO` / `BN-LOGO-ROWS ... OCCURS 3`). Both the row count (3) and the per-row width (192 bytes) are too small for the new logo.
- The M8c Output_Router write buffer `OR-TEXT` is `PIC X(256)`, which is smaller than the new logo's widest row of approximately 298 bytes.
- M8c computes the Logo_Display_Width as the number of display columns of the longest trimmed row, counted as the number of non-continuation UTF-8 bytes (a byte whose top two bits are not `10`). M8d reuses that method unchanged.
- M8c's header geometry places the three logo rows on rows 1–3, the Title_Line on row 4, the Model_Line on row 5, the Live_Stats_Panel on row 6, the separator rule on row 7, and the first scroll-region row on row 8 (Header_Height 7).

Out of scope for M8d (accepted limitations, stated so they are not mistaken for omissions):

- **The new logo is wider than an 80-column terminal.** It is approximately 109 display columns wide and needs roughly a 110-column window; on a narrower terminal the terminal wraps the logo rows. This is an accepted limitation and is not fixed by M8d.
- Everything M8a, M8b, and M8c placed out of scope stays out of scope: the installer and clean-clone suite (M9), performance work (M7), any model other than Llama 3.2 1B Instruct float32, and any context length other than 2048. Plain_Mode behaviour is unchanged.

## Glossary

- **Runtime_Binary**: `build/cobotron`, the single executable M8a, M8b, and M8c extended; M8d extends its main program `cobol/cobotron.cob`, the Output_Router, the TUI, and the banner copybook.
- **Output_Router**: the COBOL program `cobol/output-router.cob` (program-id `OUTPUT-ROUTER`, prefix `OR-`), the only COBOL runtime program under `cobol/` allowed to write an ANSI escape byte; M8d adds no new entry to it.
- **TUI**: the terminal-user-interface component `cobol/tui.cob` (prefix `TU-`) that renders the Pinned_Header, the labels, and the conversation chrome through the Output_Router and holds no escape byte of its own.
- **Streamer**: the COBOL component `cobol/streamer.cob` (prefix `ST-`) that releases only complete UTF-8 characters and word-wraps the answer at the terminal width minus one column; its wrap logic is unchanged by M8d.
- **Platform_Wrapper**: the COBOL program `cobol/platform.cob` (prefix `PF-`), the only program allowed to call glibc; M8d adds no entry to it.
- **Launcher**: the shell script `scripts/cobotron-tui.sh` that validates the environment, sets the OpenBLAS thread count, runs the Runtime_Binary as a waited-on child, and restores the terminal on every exit path through its exit trap.
- **Color_Switch**: the internal on/off state that enables styled output; it is off in Plain_Mode, when `--no-color` is present, and when stdout is not a terminal. Every M8d escape sequence is written only when the Color_Switch is on.
- **TUI_Mode**: the output mode in which the TUI renders the phosphor interface with ANSI escape sequences and colour.
- **Plain_Mode**: the output mode in which the runtime writes plain text with no ANSI escape sequence and no colour, keeping the byte-parity contract.
- **New_Logo**: the replacement Logo introduced by M8d: a block-character rendering of eight rows built from the full-block glyph `█` (U+2588) and the light-shade glyph `░` (U+2591), both three bytes in UTF-8, mixed with one-byte ASCII spaces; the widest row is approximately 109 display columns and approximately 298 bytes. The exact glyph bytes are supplied by the maintainer at implementation and are not fixed by these requirements.
- **Display column**: one rendered character cell. The display-column width of a row is the count of its non-continuation UTF-8 bytes (bytes whose top two bits are not `10`) after trailing blanks are removed, as defined by M8c.
- **Logo_Display_Width**: the display-column width of the longest New_Logo row after trailing blanks are removed.
- **Logo_Region**: the rows of the Pinned_Header that display the New_Logo, horizontally centered within the current terminal width.
- **Title_Line**: the banner line carrying the text "COBOTRON  -  COBOL inference engine", from M8c.
- **Model_Line**: the banner line carrying the text "Llama 3.2 1B Instruct", from M8c.
- **Live_Stats_Panel**: the pinned-header row that displays the prefill and decode tokens-per-second figures and is rewritten in place during generation, from M8b/M8c.
- **Separator_Rule**: the pinned-header row carrying the rule of `=` characters, below the Live_Stats_Panel, from M8b/M8c.
- **Logo_Gap_Line**: the one blank pinned-header row M8d places between the Logo_Region and the Title_Line (change 2).
- **Panel_Gap_Line**: the one blank pinned-header row M8d places after the Separator_Rule and before the first conversation row (change 4).
- **Pinned_Header**: the fixed block of rows at the top of the screen, above the Scroll_Region, that does not scroll; in M8d it is composed of the Logo_Region, the Logo_Gap_Line, the Title_Line, the Model_Line, the Live_Stats_Panel, the Separator_Rule, and the Panel_Gap_Line.
- **Header_Height**: the number of terminal rows the Pinned_Header occupies, counting every row listed under Pinned_Header.
- **Scroll_Region**: the band of terminal rows below the Pinned_Header within which the conversation scrolls, set with the DECSTBM sequence and reset to the full screen on teardown, from M8b.
- **User_Label**: the `USER:` heading the TUI renders before the user's query.
- **Answer_Label**: the `COBOTRON:` heading the TUI renders before the streamed answer.
- **Bright**: the SGR 1 (bold/bright) intensity used for the two labels (`USER:`, `COBOTRON:`), from M8a.
- **Normal**: the SGR 22 (normal intensity) used for the streamed answer text, and now also for the echoed prompt text, so the prompt and the answer match; this is the intensity the real answer run opens at (`CB-ANSWER-INTENSITY = 2`), from M8a.
- **Dim**: the SGR 2 (faint) intensity; unused by the TUI, listed only to distinguish SGR 2 from the Normal SGR 22 the answer and echoed prompt actually use.
- **Conversation_Gap_Line**: the one blank row M8d places after each echoed prompt and after each answer, inside the Scroll_Region so that it scrolls with the conversation (change 5).
- **Build_System**: the top-level `Makefile`, the entry point for every build and test step.
- **M8d_Gate**: the aggregate make target that runs the M8d-updated pseudo-terminal and byte checks.

## Requirements

### Requirement 1: Render the new eight-row block-character logo

**User Story:** As a user, I want a bigger block-character logo, so that the header shows a larger, more finished banner.

#### Acceptance Criteria

1. THE Runtime_Binary SHALL render the New_Logo as the Logo, a block-character rendering of eight rows built from the `█` and `░` glyphs, replacing the three-row M8c logo, superseding M8c Requirement 4 acceptance criterion 1 (the three-row banner shape), because the maintainer provides a new, larger eight-row logo.
2. THE banner storage in `cobol/copy/banner.cpy` SHALL hold eight New_Logo rows.
3. THE banner storage in `cobol/copy/banner.cpy` SHALL hold each full New_Logo row including its multi-byte UTF-8 glyph bytes, with a per-row capacity wide enough to hold the widest New_Logo row of approximately 298 bytes without truncating any byte, superseding the M8c three-row `PIC X(192)` storage that is too small in both row count and per-row width.
4. WHEN the Runtime_Binary writes a New_Logo row through the Output_Router in TUI_Mode, THE Runtime_Binary SHALL hold and emit the full widest New_Logo row of approximately 298 bytes without truncating any byte, because the M8c Output_Router write buffer of 256 bytes is smaller than the widest row.
5. WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL compute the Logo_Display_Width as the number of display columns of the longest New_Logo row after trailing blanks are removed, counting display columns as the count of non-continuation UTF-8 bytes, reusing the M8c display-column method and introducing no new width computation.
6. WHEN the Runtime_Binary centers the Logo_Region within the current terminal width, THE Runtime_Binary SHALL apply to every New_Logo row a left padding equal to the integer part of the current terminal width minus the Logo_Display_Width divided by two.
7. IF the Logo_Display_Width is greater than or equal to the current terminal width, THEN THE Runtime_Binary SHALL place every New_Logo row starting at the first column with zero left padding and SHALL continue in TUI_Mode without error, and the terminal is left to wrap any row that is wider than the terminal; the New_Logo being approximately 109 display columns wide and needing roughly a 110-column window is an accepted limitation that M8d does not fix.
8. WHILE the Color_Switch is on, WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL render every New_Logo byte through the Output_Router in the active Theme styling.
9. WHILE the Color_Switch is off, WHEN the Runtime_Binary renders the Logo_Region in TUI_Mode, THE Runtime_Binary SHALL render every New_Logo byte through the Output_Router without Theme styling and without any escape byte.

### Requirement 2: Place a blank line between the logo and the title line

**User Story:** As a user, I want a gap between the logo and the title, so that the header does not look cramped.

#### Acceptance Criteria

1. WHEN the Runtime_Binary renders the Pinned_Header in TUI_Mode, THE Runtime_Binary SHALL render the Logo_Gap_Line as one blank row positioned between the last Logo_Region row and the Title_Line.
2. THE Runtime_Binary SHALL count the Logo_Gap_Line as a row of the Pinned_Header, so that the Logo_Gap_Line is part of the fixed header and not part of the Scroll_Region.
3. WHEN the Runtime_Binary streams a conversation line into the Scroll_Region, THE Runtime_Binary SHALL leave the Logo_Gap_Line unchanged, so that the Logo_Gap_Line does not scroll.

### Requirement 3: Render the echoed prompt at the same intensity as the answer

**User Story:** As a user, I want my typed question to look like the answer, so that only the labels stand out and the text is uniform.

#### Acceptance Criteria

1. WHILE the Output_Mode is TUI_Mode and the Color_Switch is on, WHEN the TUI echoes the user's typed query on the line below the User_Label, THE TUI SHALL render the echoed query text at the same intensity as the streamed answer through the Output_Router, so that the echoed prompt and the answer match, superseding the bright styling of the echoed prompt that the M8c design produced by leaving the Bright run open across the query read (which realizes M8c Requirement 3 acceptance criterion 1 together with M8a Requirement 19 acceptance criterion 3), because the maintainer wants the typed input at the same intensity as the answer.
2. WHEN the TUI renders the User_Label in TUI_Mode, THE TUI SHALL render the `USER:` label at Bright intensity.
3. WHEN the TUI renders the Answer_Label in TUI_Mode, THE TUI SHALL render the `COBOTRON:` label at Bright intensity.
4. WHEN the TUI streams the answer text in TUI_Mode, THE TUI SHALL render the answer at Normal intensity (SGR 22), as in M8c, so that the echoed query text and the answer text share the same Normal intensity and only the two labels (`USER:`, `COBOTRON:`) are Bright.
5. WHILE the Color_Switch is off, WHEN the TUI echoes the user's typed query, THE TUI SHALL write the echoed query text with no escape byte, so that the intensity styling is applied only through the Output_Router and only when the Color_Switch is on.

### Requirement 4: Place a blank line after the panel and rule, before the conversation

**User Story:** As a user, I want a gap below the header, so that the conversation is visually separated from the stats and rule.

#### Acceptance Criteria

1. WHEN the Runtime_Binary renders the Pinned_Header in TUI_Mode, THE Runtime_Binary SHALL render the Panel_Gap_Line as one blank row positioned after the Separator_Rule and before the first Scroll_Region row.
2. THE Runtime_Binary SHALL count the Panel_Gap_Line as the last row of the Pinned_Header, so that the Scroll_Region top margin is the row immediately below the Panel_Gap_Line.
3. WHEN the Runtime_Binary streams a conversation line into the Scroll_Region, THE Runtime_Binary SHALL leave the Panel_Gap_Line unchanged, so that the Panel_Gap_Line does not scroll.

### Requirement 5: Place a blank line after each prompt and each answer in the conversation

**User Story:** As a user, I want space between turns, so that the conversation breathes instead of running together.

#### Acceptance Criteria

1. WHEN the TUI finishes echoing the user's typed query in TUI_Mode, THE TUI SHALL render one Conversation_Gap_Line after the echoed query and before the Answer_Label, relaxing M8c Requirement 1 acceptance criterion 6 ("render only the line breaks needed to separate the two, and render no other visible text"), because the maintainer now wants the conversation spaced out.
2. WHEN an answer completes in TUI_Mode, THE TUI SHALL render one Conversation_Gap_Line after the last answer row and before the next User_Label, relaxing M8c Requirement 1 acceptance criterion 6 for the same reason.
3. THE TUI SHALL render each Conversation_Gap_Line inside the Scroll_Region, so that each Conversation_Gap_Line scrolls with the conversation content and is not part of the Pinned_Header.
4. WHEN the conversation scrolls in TUI_Mode, THE Runtime_Binary SHALL treat each Conversation_Gap_Line as ordinary Scroll_Region content that scrolls upward with the surrounding conversation lines.

### Requirement 6: Recompute the header geometry and preserve the pinned-header invariant

**User Story:** As a user, I want the taller header to stay pinned, so that the conversation still scrolls below it without overwriting it.

#### Acceptance Criteria

1. WHEN the Runtime_Binary computes the Header_Height in TUI_Mode, THE Runtime_Binary SHALL count the eight Logo_Region rows, the Logo_Gap_Line, the Title_Line, the Model_Line, the Live_Stats_Panel, the Separator_Rule, and the Panel_Gap_Line consistently, so that the Title_Line row, the Model_Line row, the Live_Stats_Panel row, the Separator_Rule row, the Panel_Gap_Line row, and the Scroll_Region top margin all follow from the eight-row logo and the two added blank rows together.
2. WHEN the Runtime_Binary sets the Scroll_Region in TUI_Mode, THE Runtime_Binary SHALL set the Scroll_Region top margin to the row immediately below the last Pinned_Header row computed from the recomputed Header_Height.
3. WHILE the Runtime_Binary is in TUI_Mode, THE Runtime_Binary SHALL write every conversation line only on a Scroll_Region row and SHALL write no conversation line on any Pinned_Header row, preserving the M8b/M8c pinned-header invariant with the taller header.
4. WHEN the Runtime_Binary streams a conversation line into the Scroll_Region, THE Runtime_Binary SHALL leave every Pinned_Header row byte-identical to its contents before that line was streamed, preserving the M8b/M8c invariant that the header stays byte-identical as the conversation scrolls.
5. WHEN the Runtime_Binary rewrites the Live_Stats_Panel in place during generation in TUI_Mode, THE Runtime_Binary SHALL target the recomputed Live_Stats_Panel row and SHALL leave every other Pinned_Header row and every Scroll_Region row of the already-streamed answer unchanged, as in M8b.
6. IF the current terminal row count is less than the recomputed Header_Height plus one, so that no row remains below the Pinned_Header for a Scroll_Region, THEN THE Runtime_Binary SHALL NOT emit a Scroll_Region sequence, SHALL leave the terminal's default full-screen scroll region unchanged, and SHALL continue in TUI_Mode without error, as in M8b.

### Requirement 7: Preserve the router-only, no-new-foreign-call, and Plain_Mode invariants

**User Story:** As a developer, I want the M8d polish to add no escape path and no foreign call, so that the audited invariants stay green.

#### Acceptance Criteria

1. THE Output_Router SHALL remain the only COBOL runtime program under `cobol/` that writes any ANSI escape byte, and the Launcher exit trap in `scripts/cobotron-tui.sh` SHALL remain the one permitted exception that is not scanned.
2. THE Runtime_Binary SHALL render the New_Logo, the Logo_Gap_Line, the Panel_Gap_Line, the echoed prompt, and the Conversation_Gap_Line without adding any new Output_Router entry, so that M8d introduces no new escape-emitting entry.
3. THE Runtime_Binary SHALL render every M8d change without adding a new foreign call, a new glibc symbol, a new OpenBLAS symbol, a new Platform_Wrapper entry, or any C source.
4. WHEN the Output_Mode is Plain_Mode and generation completes, THE Runtime_Binary SHALL write to standard output exactly the UTF-8 bytes the Tokenizer decoder produces for the full ordered list of emitted token ids, with no byte added and no byte dropped, unchanged by the M8d changes.
5. IF the `--no-color` flag is present or stdout is not a terminal, THEN THE Runtime_Binary SHALL write zero ANSI escape bytes to standard output, including zero bytes for the New_Logo styling, the Logo_Gap_Line, the Panel_Gap_Line, the echoed prompt, and the Conversation_Gap_Line.
6. WHEN the router-invariant scan runs after M8d, THE router-invariant scan SHALL find every ANSI escape byte only in `cobol/output-router.cob`, excluding the Launcher it does not scan.
7. WHEN the FFI audit runs after M8d, THE FFI audit SHALL find no new foreign call and no new wrapper entry.

### Requirement 8: Update the test suite to the new geometry and the echoed prompt intensity

**User Story:** As a developer, I want the pty and property checks updated to the M8d screen, so that the gate proves the new look rather than the old one.

#### Acceptance Criteria

1. WHEN the pinned-header check runs the Runtime_Binary under a pseudo-terminal after M8d, THE pinned-header check SHALL assert that the Logo_Region occupies the eight top rows and that those rows, the Logo_Gap_Line, the Title_Line, the Model_Line, the Live_Stats_Panel, the Separator_Rule, and the Panel_Gap_Line stay byte-identical as the conversation scrolls.
2. WHEN the logo-centering check runs after M8d, THE logo-centering check SHALL compute the expected left padding from the Logo_Display_Width of the eight-row New_Logo in display columns rather than from the byte length of a row.
3. WHEN the layout property tests run after M8d, THE layout property tests SHALL assert the logo centering and the recomputed header geometry for the eight-row logo and the two added pinned blank rows.
4. WHEN the scroll-region check runs after M8d, THE scroll-region check SHALL assert that the Scroll_Region top margin equals the row immediately below the Panel_Gap_Line and that the conversation text, including each Conversation_Gap_Line, is written only on Scroll_Region rows.
5. WHEN a TUI pseudo-terminal check inspects the echoed prompt after M8d, THE check SHALL assert that the echoed query text is rendered at the same intensity as the answer (Normal, SGR 22) and that the `USER:` and `COBOTRON:` labels are rendered at Bright intensity (SGR 1).
6. WHEN the Plain_Mode byte-parity check and the `--no-color` check run after M8d, THE checks SHALL assert that standard output equals, byte for byte, the Tokenizer decoder output for the full ordered list of emitted token ids and contains no ESC (0x1B) byte.
7. WHEN an M8d test driver passes, THE driver SHALL print a final line of the form `<NAME> TESTS: all passed` and SHALL exit 0.
8. WHEN the M8d_Gate target runs through the Build_System, THE M8d_Gate SHALL run the updated pinned-header, logo-centering, layout property, scroll-region, prompt-intensity, byte-parity, and `--no-color` checks, together with the router-invariant scan and the FFI audit, and SHALL fail if any one of them fails.
