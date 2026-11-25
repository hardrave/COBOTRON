*> cobol/tui.cob (program-id TUI, data prefix TU-)
*> The TUI is pure presentation: it draws the banner, the rule lines, the
*> query prompt, and the answer label, and EVERY byte it writes goes out
*> through the Output_Router's OR-WRITE. The TUI therefore holds no ANSI
*> escape byte of its own (the router invariant R2.5): it passes text and
*> an Intensity code only. With the Color_Switch off, OR-WRITE writes the
*> bare text, so the same entries serve Plain_Mode with no second path.
*>
*> Entries (reached by CALLing the ENTRY name):
*>   CALL "TU-BANNER"        render the startup banner (R9)
*>   CALL "TU-RULE"          render one Dim double-rule line (R9.6)
*>   CALL "TU-QUERY-PROMPT"  render the Bright query prompt (R11.1)
*>   CALL "TU-ANSWER-LABEL"  render the Bright answer label (R12.2)
*>   CALL "TU-LOADING-STEP" USING TU-STEP-NAME TU-SECONDS
*>                           name one load step and its elapsed seconds (R10)
*>   CALL "TU-PREFILL" USING TU-PROMPT-COUNT
*>                           report the prompt token count (R12.1)
*>   CALL "TU-STATUS" USING TU-PROMPT-COUNT TU-EMITTED-COUNT
*>                          TU-PREFILL-SECS TU-DECODE-SECS TU-CONTEXT-LIMIT
*>                           the per-answer status line (R13)
*>   CALL "TU-HEADER"        render the pinned, centered Logo, the initial
*>                           zeroed Live_Stats_Panel, and the separator
*>                           rule of the M8b full-screen header (R2, R4.1)
*>   CALL "TU-STATS-PANEL" USING TU-PREFILL-TPS TU-DECODE-TPS
*>                           rewrite the live tok/s panel in place (M8b, R4)
*>
*> TU-STATUS renders ONE compact line, the Generation_Throughput in tok/s
*> only (R13.1): it computes TU-EMITTED-COUNT / decode seconds from the M6
*> counters (no new timing code, R13.2) with the zero-duration guard
*> (R13.4) -- the duration is tested > 0 before the divide, and the guard
*> value 0 is rendered when it is not, so no run divides by zero. The line
*> carries no id count, no duration in seconds, and no "cobotron:" text;
*> the detailed Diagnostic_Stats (counts, durations, context) stay on
*> standard error (the main program, R13.5). The main program still passes
*> its five CB- items (CB-PROMPT-COUNT, CB-EMITTED, CB-T1-CB-T0,
*> CB-T3-CB-T2, CB-CONTEXT) so the USING signature is unchanged; only
*> TU-EMITTED-COUNT and the decode duration are now read.
*> TU-LOADING-STEP renders only the name and
*> the seconds it is handed -- the main program reads PF-CLOCK (R10.3), this
*> entry reads no clock of its own.
*>
*> The banner is the Title_Bar (COBOTRON, the "COBOL inference core"
*> phrase, and the model name "Llama 3.2 1B Instruct") between two Dim rule
*> lines, the ASCII-art Logo at Bright, a Facts_Line reporting 16 layers /
*> 32 heads / context 2048 / the live OpenBLAS thread count, and a
*> Ready_Line. The Facts_Line's thread count is read through the M2
*> BLAS_Wrapper entry BL-THREAD-COUNT, not computed here, so the TUI adds
*> no new foreign call (R9.4, design "no new foreign call" mapping).
*>
*> Intensity codes (the OR-WRITE argument): 1 Dim, 2 Normal, 3 Bright.
*> Rule lines go Dim (R9.6); headings and the prompt go Bright (R9.7); the
*> Facts_Line and Ready_Line go Normal.
*>
*> COBOL notes (the maintainer does not read COBOL; one line each):
*>  - COPYing banner.cpy brings in the static Logo/title data; COPYing
*>    ui-args.cpy brings in the OR-WRITE argument record (OR-TEXT/OR-LEN/
*>    OR-INTENSITY/OR-NL) this program fills before each CALL "OR-WRITE".
*>  - CALL "BL-THREAD-COUNT" USING a BINARY-LONG is a COBOL CALL to the
*>    BLAS wrapper entry, not a foreign call; it returns the active thread
*>    count (0 in RETURN-CODE on success, -1 on failure).
*>  - FUNCTION TRIM (x TRAILING) drops a field's trailing spaces so OR-LEN
*>    is the real text length, not the padded PIC width. The query prompt
*>    keeps its trailing space, so it uses a fixed length rather than TRIM.
*>  - The "·" bytes in the Facts_Line literal are a UTF-8 middle dot (two
*>    bytes each); COBOL writes them verbatim and OR-WRITE passes them
*>    through unchanged.
*>  - Every ENTRY ends with GOBACK and the helper paragraphs sit after the
*>    last ENTRY, so control never falls out of one entry into the next
*>    (the ordering whose violation crashed PF-MAP-FILE in M2).
IDENTIFICATION DIVISION.
PROGRAM-ID. TUI.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- fixed presentation text ---------------------------------------
*> TU-PROMPT is now exactly "USER:" with no trailing space (R3.1): the
*> label sits on its own line and the echoed input lands on the next line.
01  TU-PROMPT       PIC X(5)  VALUE "USER:".
01  TU-LABEL        PIC X(16) VALUE "COBOTRON:".
*> A single line-feed byte (0x0A). This is content, not an ANSI escape,
*> so writing it here does not breach the router invariant (R2.5): it
*> moves the terminal to column 0 of the next row so the cooked-mode echo
*> of the typed line appears below "USER:" at the same start column.
01  TU-LF           PIC X     VALUE X"0A".
*> The Intensity the echoed-prompt run opens at (M8d R3): 2 = Normal (the
*> OR- second subscript; Dim 1, Normal 2, Bright 3), so the user's echoed
*> query renders at the SAME intensity as the streamed answer and only the
*> labels are Bright. This MUST stay equal to CB-ANSWER-INTENSITY in
*> cobol/cobotron.cob (the answer's OR-OPEN run): the two programs have
*> separate WORKING-STORAGE, so the value is duplicated here and the two are
*> documented to move together -- if one changes, change the other.
01  TU-ECHO-INTENSITY  BINARY-LONG VALUE 2.
01  TU-READY        PIC X(80) VALUE
    "Core online. Type a question; /new starts fresh; exit or /exit leaves.".

*> ---- work items ----------------------------------------------------
01  TU-IDX          BINARY-LONG.
01  TU-THREADS      BINARY-LONG VALUE 1.
01  TU-THREADS-ED   PIC ZZZZ9.
01  TU-PTR          BINARY-LONG.

*> ---- status-line work items (TU-STATUS, R13) -----------------------
*> TU-TPS is a computed throughput (tokens per second, a COMP-2 so a value
*> below 1 keeps its fraction). The edited pictures render a count, a
*> duration in seconds (3 decimals), and a throughput (2 decimals) with the
*> leading zeros suppressed to spaces; each is MOVEd to a plain PIC X field
*> so FUNCTION TRIM can drop the padding before the line is assembled (the
*> M6 CB-SEC-ED idiom). TU-USED is Context_Used = prompt + emitted ids.
01  TU-TPS          COMP-2.
01  TU-TPS-ED       PIC -(5)9.9(2).
01  TU-SEC-ED       PIC -(5)9.9(3).
01  TU-INT-ED       PIC Z(6)9.
01  TU-USED         BINARY-LONG.
01  TU-CNT-TXT      PIC X(16).
01  TU-SEC-TXT      PIC X(16).
01  TU-TPS-TXT      PIC X(16).
01  TU-LIM-TXT      PIC X(16).

*> ---- M8b/M8d full-screen header / live-panel work items ------------
*> TU-HEADER centers the eight-row Logo as a block (M8d, R1): TU-LOGO-WIDTH
*> is the DISPLAY-COLUMN width of the LONGEST Logo row after trimming
*> trailing spaces (its meaning is columns, not bytes; the name is kept). A
*> column is one rendered terminal cell: the art mixes 3-byte UTF-8 glyphs
*> and 1-byte ASCII spaces, and each counts as exactly one cell, so the
*> width is the count of bytes that are NOT a UTF-8 continuation byte (a
*> byte whose value lies in 128..191, i.e. (byte AND 0xC0) = 0x80) -- there
*> is NO divide by 3. TU-ROW-WIDTH holds one row's column count during the
*> max scan; TU-TRIM/TU-TRIM-LEN (PIC X(320), wide enough for the widest
*> ~298-byte row) hold the trimmed row and its byte length for the per-byte
*> scan; TU-BYTE-IDX/TU-BYTE-VAL are the scan cursor and the value (FUNCTION
*> ORD - 1) of the byte at it. TU-LEFTPAD is the clamped floor-division left
*> pad (UI-COLS - TU-LOGO-WIDTH) / 2 applied to every row (COBOL integer
*> divide truncates toward zero = floor here), 0 when the Logo is at least
*> as wide as the terminal. Fixed layout rows mirror banner.cpy's eight-row
*> Logo plus the two restored lines and the two M8d blank gap rows: Logo
*> rows 1..8, Logo_Gap_Line row 9 (blank, never written), Title_Line row
*> 10, Model_Line row 11, panel row 12, separator row 13, Panel_Gap_Line
*> row 14 (blank, never written). The scroll region starts on row 15.
01  TU-LEFTPAD      BINARY-LONG.
01  TU-LOGO-WIDTH   BINARY-LONG.
01  TU-ROW-WIDTH    BINARY-LONG.
01  TU-TRIM         PIC X(320).
01  TU-TRIM-LEN     BINARY-LONG.
01  TU-BYTE-IDX     BINARY-LONG.
01  TU-BYTE-VAL     BINARY-LONG.
01  TU-TITLE-ROW    BINARY-LONG VALUE 10.
01  TU-MODEL-ROW    BINARY-LONG VALUE 11.
01  TU-PANEL-ROW    BINARY-LONG VALUE 12.
01  TU-SEP-ROW      BINARY-LONG VALUE 13.

*> The Live_Stats_Panel figures to render (set from TU-STATS-PANEL's
*> LINKAGE parameters, or to 0 for TU-HEADER's initial panel) and their
*> FIXED-WIDTH numeric-edited pictures. PIC ZZZZ9.99 is ALWAYS 8 bytes
*> (leading zeros become spaces but the width never changes), so a later
*> in-place rewrite overwrites the previous figures byte-for-byte and needs
*> no erase-to-end-of-line escape -- keeping the M8b new-escape set to the
*> seven Output_Router entries only. Each edited field is MOVEd to a plain
*> PIC X(8) before the STRING (the TU-TPS-ED idiom; a numeric-edited field
*> is not a STRING source), and the full 8 bytes are kept (no TRIM) so the
*> layout stays fixed. TU-PANEL-LINE is the assembled 48-byte line.
01  TU-PANEL-PRE    COMP-2.
01  TU-PANEL-DEC    COMP-2.
01  TU-PANEL-PRE-ED PIC ZZZZ9.99.
01  TU-PANEL-DEC-ED PIC ZZZZ9.99.
01  TU-PANEL-PRE-TX PIC X(8).
01  TU-PANEL-DEC-TX PIC X(8).
01  TU-PANEL-LINE   PIC X(48).

*> The static banner data (Logo, Title_Bar text, model name, rule).
   COPY "banner.cpy".
*> The OR-WRITE argument record this program fills and passes BY REFERENCE.
   COPY "ui-args.cpy".
*> The shared EXTERNAL UI-STATE: TU-HEADER reads UI-COLS to center the Logo
*> (the same record the Output_Router reads for the Color_Switch/Theme).
   COPY "ui-state.cpy".

LINKAGE SECTION.
*> The arguments of the three render entries that take parameters. An ENTRY
*> parameter must be a LINKAGE item (it is bound to the caller's storage for
*> the duration of the call), so the TUI owns these here, exactly as
*> OUTPUT-ROUTER owns the OR- arguments and STREAMER owns ST-IN/ST-IN-LEN in
*> their own LINKAGE. A caller (the main program and the test driver)
*> declares matching WORKING-STORAGE and passes BY REFERENCE; COBOL binds by
*> position, not by name, so the caller's field names need not match these.
*> These TU- names are kept distinct from the OR-/ST- names COPYd from
*> ui-args.cpy above, so nothing is declared twice in this program.
01  TU-STEP-NAME      PIC X(32).      *> a load step's name (TU-LOADING-STEP)
01  TU-SECONDS        COMP-2.         *> that step's elapsed seconds
01  TU-PROMPT-COUNT   BINARY-LONG.    *> prompt token count
01  TU-EMITTED-COUNT  BINARY-LONG.    *> emitted token count
01  TU-PREFILL-SECS   COMP-2.         *> Prefill_Phase duration (CB-T1-CB-T0)
01  TU-DECODE-SECS    COMP-2.         *> Decode_Phase duration (CB-T3-CB-T2)
01  TU-CONTEXT-LIMIT  BINARY-LONG.    *> Context_Limit (2048)
*> TU-STATS-PANEL's two throughput figures (tok/s), COMP-2 = C double so a
*> value below 1 keeps its fraction. Bound BY REFERENCE from the caller's
*> CB-LIVE-PREFILL-TPS / CB-LIVE-TPS at each per-token rewrite.
01  TU-PREFILL-TPS    COMP-2.         *> Prefill_Throughput (tok/s)
01  TU-DECODE-TPS     COMP-2.         *> Generation_Throughput (tok/s)

PROCEDURE DIVISION.
*> Primary entry: a CALL by the program-id just returns cleanly. Real
*> callers reach the ENTRY points below.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-BANNER: the full startup banner (R9.1-R9.5) ----------------
ENTRY "TU-BANNER".
    PERFORM TU-GET-THREADS
    PERFORM TU-EMIT-RULE
    MOVE BN-TITLE TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (BN-TITLE TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE BN-MODEL TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (BN-MODEL TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    PERFORM TU-EMIT-RULE
    PERFORM VARYING TU-IDX FROM 1 BY 1 UNTIL TU-IDX > 8
        MOVE BN-LOGO-ROWS (TU-IDX) TO OR-TEXT
        COMPUTE OR-LEN =
            FUNCTION LENGTH (FUNCTION TRIM (BN-LOGO-ROWS (TU-IDX) TRAILING))
        MOVE 3 TO OR-INTENSITY
        MOVE "Y" TO OR-NL
        PERFORM TU-WRITE
    END-PERFORM
    PERFORM TU-BUILD-FACTS
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE TU-READY TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (TU-READY TRAILING))
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-RULE: one Dim double-rule line (R9.6) ----------------------
ENTRY "TU-RULE".
    PERFORM TU-EMIT-RULE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-QUERY-PROMPT: the Bright "USER:" label, then an open Normal run
*> Opens a Bright styled run through the router (OR-OPEN), writes the label
*> text "USER:" inside it, then CLOSES that Bright run (OR-CLOSE) so the
*> label alone is Bright (M8d R3.2). It then writes a single 0x0A newline
*> byte so the cursor drops to column 0 of the next row, selects the steady
*> Block_Cursor (OR-CURSOR shape 1), tints the cursor green (OSC 12), and
*> opens a SECOND run at TU-ECHO-INTENSITY = Normal (2), left OPEN on
*> purpose: the caller does the ACCEPT and then OR-CLOSE, so the user's
*> echoed input appears on the line below the label, at the same start
*> column (column 0), at the SAME Normal intensity as the streamed answer
*> (M8d R3.1) -- only the two labels (USER:, COBOTRON:) stay Bright. This is
*> the same open-run-closed-by-caller shape the answer uses. COBOL note: the
*> label text and the newline are written with a bare DISPLAY (not OR-WRITE,
*> which would close the run); that is allowed because neither holds an
*> escape byte, so every escape byte still originates inside the router (the
*> router invariant R2.5) -- 0x0A is content, not an escape. With the
*> Color_Switch off the OR-OPEN/OR-CLOSE pair writes nothing, so the echo
*> carries no escape and the split is invisible in Plain_Mode (R3.5).
ENTRY "TU-QUERY-PROMPT".
    MOVE 3 TO OR-INTENSITY
    CALL "OR-OPEN" USING OR-INTENSITY
    END-CALL
    DISPLAY TU-PROMPT WITH NO ADVANCING
    CALL "OR-CLOSE"
    END-CALL
    DISPLAY TU-LF WITH NO ADVANCING
    MOVE 1 TO OR-CURSOR-SHAPE
    CALL "OR-CURSOR" USING OR-CURSOR-SHAPE
    END-CALL
*> Tint the Block_Cursor the theme green (OSC 12) so it matches the
*> phosphor palette while the user types (R7.2). Idempotent per prompt;
*> with the Color_Switch off OR-CURSOR-COLOR writes nothing (R7.3).
    MOVE 1 TO OR-CC-MODE
    CALL "OR-CURSOR-COLOR" USING OR-CC-MODE
    END-CALL
*> Open the Normal echo run (Intensity 2 = CB-ANSWER-INTENSITY's value) and
*> leave it open; the caller's ACCEPT echoes the typed line inside it, and
*> READ-QUERY closes it with OR-CLOSE after the read (M8d R3.1, R3.4).
    MOVE TU-ECHO-INTENSITY TO OR-INTENSITY
    CALL "OR-OPEN" USING OR-INTENSITY
    END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-ANSWER-LABEL: the Bright answer label (R12.2) --------------
ENTRY "TU-ANSWER-LABEL".
    MOVE TU-LABEL TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (TU-LABEL TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-LOADING-STEP: name one load step + its elapsed seconds -----
*> Called by the main program as each startup step finishes, with the
*> seconds it took from PF-CLOCK (R10.3). This entry renders the name and
*> the number it is handed -- a per-step figure, not a live counter -- so
*> the startup never looks hung (R10.1, R10.2). Normal Intensity.
ENTRY "TU-LOADING-STEP" USING TU-STEP-NAME TU-SECONDS.
    MOVE TU-SECONDS TO TU-SEC-ED
    MOVE TU-SEC-ED TO TU-SEC-TXT
    MOVE SPACES TO OR-TEXT
    MOVE 1 TO TU-PTR
    STRING "  loaded " DELIMITED BY SIZE
           FUNCTION TRIM (TU-STEP-NAME TRAILING) DELIMITED BY SIZE
           " in " DELIMITED BY SIZE
           FUNCTION TRIM (TU-SEC-TXT) DELIMITED BY SIZE
           " s" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-PREFILL: report the prompt token count (R12.1) -------------
ENTRY "TU-PREFILL" USING TU-PROMPT-COUNT.
    MOVE TU-PROMPT-COUNT TO TU-INT-ED
    MOVE TU-INT-ED TO TU-CNT-TXT
    MOVE SPACES TO OR-TEXT
    MOVE 1 TO TU-PTR
    STRING "prefill:  " DELIMITED BY SIZE
           FUNCTION TRIM (TU-CNT-TXT) DELIMITED BY SIZE
           " prompt tokens" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-STATUS: the compact per-answer status line (R13.1) ---------
*> Renders ONE compact line reporting only the Generation_Throughput in
*> tok/s, in the Theme colour (Normal Intensity). It carries no id count,
*> no duration in seconds, and no "cobotron:" text (R13.1): the detailed
*> Diagnostic_Stats stay on standard error (the main program, R13.5). The
*> throughput is computed from the passed-in M6 counters (no new timing
*> code, R13.2) with the zero-duration guard (R13.4), so no run divides by
*> zero. The four other USING items are kept for the stable signature the
*> main program already passes, but only TU-EMITTED-COUNT and
*> TU-DECODE-SECS are now used.
ENTRY "TU-STATUS" USING TU-PROMPT-COUNT TU-EMITTED-COUNT
                        TU-PREFILL-SECS TU-DECODE-SECS TU-CONTEXT-LIMIT.
    PERFORM TU-EMIT-DECODE-STAT
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-HEADER: the pinned, centered Logo + initial panel + rule ---
*> Renders the whole M8b/M8d Pinned_Header (R2, R4.1, R1, R6). It computes
*> the Logo block DISPLAY width (the longest trimmed row in terminal cells),
*> derives the clamped centering left pad once, and for each of the EIGHT
*> Logo rows positions the cursor absolutely with OR-CURSOR-POS (row i, left
*> pad + 1) and writes the trimmed row at Bright. The R4 trap: the column
*> argument uses TU-LEFTPAD (a display-COLUMN count), but OR-LEN is the
*> trimmed row's BYTE length (FUNCTION LENGTH of the trim, generally larger
*> than the display width because each 3-byte glyph spans three bytes),
*> because OR-WRITE emits OR-TEXT (1:OR-LEN) raw bytes. It then draws the
*> restored Title_Line (BN-TITLE at Bright) on row 10 and Model_Line
*> (BN-MODEL at Normal) on row 11, both left-aligned at column 1 (R5.1,
*> R5.3), then the initial Live_Stats_Panel (both figures 0, since no
*> counter data exists yet, R4.7) on the panel row 12 and a Dim separator
*> rule on the separator row 13. Rows 9 (Logo_Gap_Line) and 14
*> (Panel_Gap_Line) are left blank purely by row numbering: the alternate
*> screen was cleared once and TU-HEADER positions by absolute CUP and
*> writes nothing on those two rows (M8d R2, R4), so they stay blank with
*> no DISPLAY and no escape.
*> Every byte still leaves through OR-WRITE / OR-CURSOR-POS, so the TUI
*> holds no escape byte (R6.5); with the Color_Switch off those router
*> calls write nothing.
ENTRY "TU-HEADER".
    PERFORM TU-COMPUTE-LEFTPAD
    PERFORM VARYING TU-IDX FROM 1 BY 1 UNTIL TU-IDX > 8
        MOVE TU-IDX TO OR-ROW
        COMPUTE OR-COL = TU-LEFTPAD + 1
        CALL "OR-CURSOR-POS" USING OR-ROW OR-COL
        END-CALL
        MOVE BN-LOGO-ROWS (TU-IDX) TO OR-TEXT
        COMPUTE OR-LEN =
            FUNCTION LENGTH (FUNCTION TRIM (BN-LOGO-ROWS (TU-IDX) TRAILING))
        MOVE 3 TO OR-INTENSITY
        MOVE "N" TO OR-NL
        PERFORM TU-WRITE
    END-PERFORM
    PERFORM TU-EMIT-TITLE
    PERFORM TU-EMIT-MODEL
    MOVE 0 TO TU-PANEL-PRE
    MOVE 0 TO TU-PANEL-DEC
    PERFORM TU-EMIT-PANEL
    PERFORM TU-EMIT-SEPARATOR
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TU-STATS-PANEL: rewrite the live tok/s panel in place (R4.2) --
*> Positions the cursor on the panel row and writes both throughputs in a
*> FIXED-WIDTH layout at the Theme colour (Normal Intensity 2, nothing when
*> the Color_Switch is off, R4.4/R4.5). Because the layout is fixed width,
*> an in-place rewrite overwrites the previous figures byte-for-byte with
*> no erase escape. The caller does OR-CURSOR-SAVE before and
*> OR-CURSOR-RESTORE after, so the streamed answer's cursor is undisturbed.
ENTRY "TU-STATS-PANEL" USING TU-PREFILL-TPS TU-DECODE-TPS.
    MOVE TU-PREFILL-TPS TO TU-PANEL-PRE
    MOVE TU-DECODE-TPS TO TU-PANEL-DEC
    PERFORM TU-EMIT-PANEL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== Helper paragraphs (after the last ENTRY) ======================

*> Read the active OpenBLAS thread count through the BLAS wrapper for the
*> Facts_Line; leave the default (1) if the wrapper reports a failure.
TU-GET-THREADS.
    MOVE 1 TO TU-THREADS
    CALL "BL-THREAD-COUNT" USING TU-THREADS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO TU-THREADS
    END-IF.

*> Write the 64-column rule line at Dim Intensity with a trailing newline.
TU-EMIT-RULE.
    MOVE BN-RULE TO OR-TEXT
    MOVE 64 TO OR-LEN
    MOVE 1 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE.

*> Build the Facts_Line "16 layers · 32 heads · context 2048 · N BLAS
*> threads" into OR-TEXT, with N the live thread count.
TU-BUILD-FACTS.
    MOVE SPACES TO OR-TEXT
    MOVE TU-THREADS TO TU-THREADS-ED
    MOVE 1 TO TU-PTR
    STRING "16 layers · 32 heads · context 2048 · " DELIMITED BY SIZE
           FUNCTION TRIM (TU-THREADS-ED) DELIMITED BY SIZE
           " BLAS threads" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1.

*> The single styled-write funnel: every TUI byte leaves through OR-WRITE.
TU-WRITE.
    CALL "OR-WRITE" USING OR-TEXT OR-LEN OR-INTENSITY OR-NL
    END-CALL.

*> The compact status line: "<tps> tok/s", the Generation_Throughput
*> only (R13.1). Generation_Throughput = TU-EMITTED-COUNT / decode
*> seconds, with the zero-duration guard (R13.4): divide only when the
*> duration is > 0, else render the guard value 0, so no run divides by
*> zero. Written at Normal Intensity (the Theme colour) with a trailing
*> newline. This helper reads the TU- LINKAGE items, so it is only ever
*> reached from TU-STATUS, which binds them; every ENTRY above ends with
*> GOBACK, so control never falls into it from elsewhere.
TU-EMIT-DECODE-STAT.
    IF TU-DECODE-SECS > 0
        COMPUTE TU-TPS = TU-EMITTED-COUNT / TU-DECODE-SECS
    ELSE
        MOVE 0 TO TU-TPS
    END-IF
    MOVE TU-TPS TO TU-TPS-ED
    MOVE TU-TPS-ED TO TU-TPS-TXT
    MOVE SPACES TO OR-TEXT
    MOVE 1 TO TU-PTR
    STRING FUNCTION TRIM (TU-TPS-TXT) DELIMITED BY SIZE
           " tok/s" DELIMITED BY SIZE
      INTO OR-TEXT WITH POINTER TU-PTR
    END-STRING
    COMPUTE OR-LEN = TU-PTR - 1
    MOVE 2 TO OR-INTENSITY
    MOVE "Y" TO OR-NL
    PERFORM TU-WRITE.

*> Compute the clamped, centered left pad for the Logo block (R4.3-R4.5).
*> TU-LOGO-WIDTH is the longest Logo row measured in DISPLAY COLUMNS after
*> trimming trailing spaces, found by scanning all eight rows. The art
*> mixes 3-byte UTF-8 glyphs and 1-byte ASCII spaces, so the display width
*> is the count of bytes that start a cell -- every byte that is NOT a
*> UTF-8 continuation byte (a continuation byte has value 128..191, i.e.
*> (byte AND 0xC0) = 0x80). Each 3-byte glyph contributes 1 (its lead byte
*> 0xE2; the two continuation bytes are skipped) and each space contributes
*> 1, so the total equals the terminal-cell count with NO divide by 3. The
*> pad is the floor of (UI-COLS - width) / 2 (COBOL integer divide
*> truncates toward zero, the floor for the non-negative numerator here),
*> or 0 when the Logo is at least as wide as the terminal.
TU-COMPUTE-LEFTPAD.
    MOVE 0 TO TU-LOGO-WIDTH
    PERFORM VARYING TU-IDX FROM 1 BY 1 UNTIL TU-IDX > 8
        MOVE FUNCTION TRIM (BN-LOGO-ROWS (TU-IDX) TRAILING) TO TU-TRIM
        COMPUTE TU-TRIM-LEN =
            FUNCTION LENGTH (FUNCTION TRIM (BN-LOGO-ROWS (TU-IDX) TRAILING))
        MOVE 0 TO TU-ROW-WIDTH
        PERFORM VARYING TU-BYTE-IDX FROM 1 BY 1
                UNTIL TU-BYTE-IDX > TU-TRIM-LEN
            COMPUTE TU-BYTE-VAL =
                FUNCTION ORD (TU-TRIM (TU-BYTE-IDX:1)) - 1
            IF TU-BYTE-VAL < 128 OR TU-BYTE-VAL > 191
                ADD 1 TO TU-ROW-WIDTH
            END-IF
        END-PERFORM
        IF TU-ROW-WIDTH > TU-LOGO-WIDTH
            MOVE TU-ROW-WIDTH TO TU-LOGO-WIDTH
        END-IF
    END-PERFORM
    IF TU-LOGO-WIDTH >= UI-COLS
        MOVE 0 TO TU-LEFTPAD
    ELSE
        COMPUTE TU-LEFTPAD = (UI-COLS - TU-LOGO-WIDTH) / 2
    END-IF.

*> Draw the Title_Line on row 10, left-aligned at column 1 (R5.1, R5.3).
*> Positions the cursor absolutely then writes the trimmed BN-TITLE at
*> Bright Intensity, no trailing newline (the pinned header is placed by
*> absolute CUP, not by line flow); with the Color_Switch off OR-CURSOR-POS
*> writes nothing and OR-WRITE writes the bare text.
TU-EMIT-TITLE.
    MOVE TU-TITLE-ROW TO OR-ROW
    MOVE 1 TO OR-COL
    CALL "OR-CURSOR-POS" USING OR-ROW OR-COL
    END-CALL
    MOVE BN-TITLE TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (BN-TITLE TRAILING))
    MOVE 3 TO OR-INTENSITY
    MOVE "N" TO OR-NL
    PERFORM TU-WRITE.

*> Draw the Model_Line on row 11, left-aligned at column 1 (R5.1, R5.3).
*> Same absolute placement as the Title_Line but at Normal Intensity.
TU-EMIT-MODEL.
    MOVE TU-MODEL-ROW TO OR-ROW
    MOVE 1 TO OR-COL
    CALL "OR-CURSOR-POS" USING OR-ROW OR-COL
    END-CALL
    MOVE BN-MODEL TO OR-TEXT
    COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (BN-MODEL TRAILING))
    MOVE 2 TO OR-INTENSITY
    MOVE "N" TO OR-NL
    PERFORM TU-WRITE.

*> Build and write the fixed-width Live_Stats_Panel line from TU-PANEL-PRE
*> / TU-PANEL-DEC on the panel row (R4.1-R4.5). Each COMP-2 is edited into
*> an 8-byte PIC ZZZZ9.99, MOVEd to a plain PIC X(8) (a numeric-edited item
*> is not a valid STRING source), then STRINGed WITH the full 8 bytes kept
*> (no TRIM) so the column layout is constant. OR-CURSOR-POS to (panel row,
*> 1) then OR-WRITE at Normal Intensity; both write nothing with colour off.
TU-EMIT-PANEL.
    MOVE TU-PANEL-PRE TO TU-PANEL-PRE-ED
    MOVE TU-PANEL-PRE-ED TO TU-PANEL-PRE-TX
    MOVE TU-PANEL-DEC TO TU-PANEL-DEC-ED
    MOVE TU-PANEL-DEC-ED TO TU-PANEL-DEC-TX
    MOVE SPACES TO TU-PANEL-LINE
    STRING "prefill: " DELIMITED BY SIZE
           TU-PANEL-PRE-TX DELIMITED BY SIZE
           " tok/s   decode: " DELIMITED BY SIZE
           TU-PANEL-DEC-TX DELIMITED BY SIZE
           " tok/s" DELIMITED BY SIZE
      INTO TU-PANEL-LINE
    END-STRING
    MOVE TU-PANEL-ROW TO OR-ROW
    MOVE 1 TO OR-COL
    CALL "OR-CURSOR-POS" USING OR-ROW OR-COL
    END-CALL
    MOVE TU-PANEL-LINE TO OR-TEXT
    MOVE 48 TO OR-LEN
    MOVE 2 TO OR-INTENSITY
    MOVE "N" TO OR-NL
    PERFORM TU-WRITE.

*> Draw the Dim separator rule on the separator row (R2 header block).
*> Positions the cursor absolutely then writes the existing 64-'=' rule at
*> Dim Intensity, so the header reads as a block above the scroll region.
TU-EMIT-SEPARATOR.
    MOVE TU-SEP-ROW TO OR-ROW
    MOVE 1 TO OR-COL
    CALL "OR-CURSOR-POS" USING OR-ROW OR-COL
    END-CALL
    MOVE BN-RULE TO OR-TEXT
    MOVE 64 TO OR-LEN
    MOVE 1 TO OR-INTENSITY
    MOVE "N" TO OR-NL
    PERFORM TU-WRITE.
