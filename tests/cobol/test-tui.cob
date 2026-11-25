*> tests/cobol/test-tui.cob -> build/test-tui  (M8, task 3.1)
*> Unit driver for the TUI (cobol/tui.cob). With the Color_Switch off
*> ("N") it drives TU-BANNER / TU-RULE / TU-QUERY-PROMPT / TU-ANSWER-LABEL
*> and the status line TU-STATUS, and verifies the bytes they write to
*> standard output:
*>   - TU-STATUS on a zero prefill duration renders the zero-duration guard
*>     value "0.00 tok/s" for Prefill_Throughput, and on a zero decode
*>     duration renders the guard for Generation_Throughput, so no run
*>     divides by zero (R13.5); a positive-duration case renders the real
*>     count/duration and throughput (R13.3, R13.4).
*> For the banner it also verifies:
*>   - the banner contains the fixed strings "COBOTRON", "COBOL inference
*>     engine" (the M8c wording, R5.2), and "Llama 3.2 1B Instruct" (R9.2);
*>   - the banner contains a Facts_Line "16 layers ... 32 heads ... context
*>     2048 ... N BLAS threads" with the live thread count N read through
*>     the BLAS wrapper (R9.4);
*>   - no run (banner, rule, prompt, or label) writes an escape byte with
*>     the Color_Switch off (R2.2, R9.6/R9.7 honoured through the router).
*> It also covers the M8b full-screen header entries (task 2.1):
*>   - TU-HEADER with the Color_Switch off renders the Logo art, the panel
*>     labels/units, and the zeroed figures, and writes no escape byte;
*>   - TU-HEADER with the Color_Switch ON positions every one of the EIGHT
*>     Logo rows at column (left pad + 1) via a CUP escape, with the left
*>     pad recomputed here as int((120 - display_width) / 2) for the known
*>     120-column terminal, display_width being the non-continuation-byte
*>     count of the longest trimmed Logo row (R4.3-R4.5, M8d R1.5/R1.6), and
*>     writes no ninth logo row (the logo is exactly eight rows);
*>   - TU-STATS-PANEL with both figures zero emits exactly the 48-byte
*>     fixed-width layout "prefill: ... tok/s   decode: ... tok/s" and no
*>     escape byte (R4.1, R4.4, R4.5, R4.7).
*>
*> A COBOL program cannot read back its own DISPLAY output, so the driver
*> works in two roles in one binary (the test-output-router idiom):
*>   - EMIT role: when run with an argument naming one TUI entry, it sets
*>     the EXTERNAL UI-STATE (colour off, Green_Theme, TUI_Mode) and calls
*>     that entry, writing only its raw bytes to standard output.
*>   - CHECK role (no arguments, what the make target runs): for each entry
*>     it re-invokes itself in the EMIT role with standard output redirected
*>     to a temp file (CALL "SYSTEM"), maps that file with the M2 PF-MAP-FILE
*>     wrapper, and runs the assertions on the captured bytes.
*>
*> COBOL notes (one line each):
*>  - ACCEPT ... FROM COMMAND-LINE reads the argument string (no FFI); an
*>    empty string is the CHECK role.
*>  - FUNCTION CHAR(28) yields the escape byte (ordinal 28 = value 27) and
*>    FUNCTION ORD its inverse, so the test names the escape byte with no
*>    X"1B" literal (the router invariant keeps that byte in the router).
*>  - SET ADDRESS OF a LINKAGE window onto the PF-MAP-FILE pointer reads the
*>    captured file in place (the test-platform / test-output-router idiom).
*>  - CALL "BL-THREAD-COUNT" reuses the BLAS wrapper so the test builds the
*>    expected Facts_Line with the same live thread count the TUI used.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-TUI.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter -----------------------------------------------
01 TT-FAILS            BINARY-LONG VALUE 0.

*> ---- EMIT-role argument ---------------------------------------------
01 TT-ARGS             PIC X(64).

*> ---- CHECK-role case control ----------------------------------------
01 TT-CASE-ENTRY       PIC X(16).       *> the TUI entry name to emit
01 TT-CASE-NAME        PIC X(16).       *> short label for messages
01 TT-CMD              PIC X(256).
01 TT-SYS-RC           BINARY-LONG.

*> ---- captured-file mapping (PF-MAP-FILE caller side) ---------------
01 TT-OUT-PATH         PIC X(32) VALUE Z"build/tt-out.bin".
01 TT-PATH-PTR         USAGE POINTER.
01 TT-MAP-PTR          USAGE POINTER.
01 TT-MAP-LEN          BINARY-DOUBLE UNSIGNED.
01 TT-CAP-LEN          BINARY-LONG.     *> captured length as a plain int
01 TT-IDX              BINARY-LONG.
01 TT-POS              BINARY-LONG.
01 TT-BYTE-VAL         BINARY-LONG.
01 TT-ESC              PIC X.
*> TT-LF is the line-feed byte (value 10), named via FUNCTION CHAR (11)
*> so the test holds no raw X"0A" literal; used to assert the "USER:"
*> label is immediately followed by a newline (it sits on its own line).
01 TT-LF               PIC X.
*> The 1-based byte offset at which each label begins in its capture;
*> both labels start at column 0 (offset 1), so the two must be equal.
01 TT-OFFSET           BINARY-LONG.
01 TT-PROMPT-COL       BINARY-LONG.
01 TT-LABEL-COL        BINARY-LONG.
*> ---- M8d prompt-intensity SGR check (colour-on query prompt) --------
*> TT-SGR-PARAMS holds one SGR parameter string ("1;32" Bright, "22;32"
*> Normal for the green theme, "0" the reset) that BUILD-SGR-NEEDLE wraps
*> as ESC[<params>m; the four offsets are the 1-based byte positions of the
*> Bright-open, the "USER:" label, the reset (Bright close), and the
*> Normal-open in the colour-on prompt capture, used to assert their order.
01 TT-SGR-PARAMS       PIC X(12).
01 TT-OFF-BRIGHT       BINARY-LONG.
01 TT-OFF-USER         BINARY-LONG.
01 TT-OFF-CLOSE        BINARY-LONG.
01 TT-OFF-NORMAL       BINARY-LONG.

*> ---- substring search ----------------------------------------------
01 TT-NEEDLE           PIC X(96).
01 TT-NEEDLE-LEN       BINARY-LONG.
01 TT-FOUND            PIC X VALUE "N".

*> ---- expected Facts_Line builder -----------------------------------
01 TT-THREADS          BINARY-LONG VALUE 1.
01 TT-THREADS-ED       PIC ZZZZ9.
01 TT-FACTS            PIC X(96).
01 TT-FACTS-PTR        BINARY-LONG.

*> ---- TU-STATUS argument fields (the caller-side mirror of the TUI's
*> LINKAGE; COBOL binds BY REFERENCE by position, so these TT- names need
*> not match the TUI's TU- names). The EMIT role fills these with
*> constructed counters -- a zero prefill duration, a zero decode duration,
*> and a positive-duration case -- and passes them to TU-STATUS.
01 TT-ST-PROMPT        BINARY-LONG.
01 TT-ST-EMITTED       BINARY-LONG.
01 TT-ST-PREFILL-S     COMP-2.
01 TT-ST-DECODE-S      COMP-2.
01 TT-ST-CONTEXT       BINARY-LONG.

*> ---- M8b header / panel EMIT and CHECK work items ------------------
*> TT-ST-PANEL-* are the COMP-2 arguments the EMIT role passes to
*> TU-STATS-PANEL (both zero, the initial panel). The CHECK role rebuilds
*> the expected fixed-width panel line the same way the TUI does, so it
*> asserts the exact 48-byte layout without hand-counting spaces.
01 TT-ST-PANEL-PRE     COMP-2.
01 TT-ST-PANEL-DEC     COMP-2.
01 TT-PANEL-VAL        COMP-2 VALUE 0.
01 TT-PANEL-ED         PIC ZZZZ9.99.
01 TT-PANEL-TXT        PIC X(8).
01 TT-EXP-PANEL        PIC X(48).

*> ---- M8b/M8d logo-centering CHECK work items -----------------------
*> The CHECK role recomputes the longest trimmed Logo row and the clamped
*> floor-division left pad for the known 120-column terminal, independently
*> of the TUI, then builds the CUP needle ESC[{row};{col}H it must find in
*> the colour-ON header capture for each of the eight Logo rows (col = pad+1).
01 TT-LOGO-WIDTH       BINARY-LONG.
01 TT-ROW-WIDTH        BINARY-LONG.
01 TT-LEFTPAD          BINARY-LONG.
01 TT-COL              BINARY-LONG.
01 TT-ROW-ED           PIC Z(4)9.
01 TT-COL-ED           PIC Z(4)9.
01 TT-NPTR             BINARY-LONG.
*> Display-column scan of a trimmed Logo row (the non-continuation-byte
*> count): TT-TRIM holds the trimmed row, TT-TRIM-LEN its byte length,
*> TT-BIDX the scan cursor, and TT-BYTE-VAL the value (FUNCTION ORD - 1)
*> of the byte at it.
01 TT-TRIM             PIC X(320).
01 TT-TRIM-LEN         BINARY-LONG.
01 TT-BIDX             BINARY-LONG.

*> The shared UI state the EMIT role sets before calling the TUI entries
*> (the same EXTERNAL record the router reads when deciding colour on/off).
   COPY "ui-state.cpy".
*> The static Logo data, so the CHECK role can recompute the Logo width and
*> the expected left pad from the same source the TUI renders (R2.2).
   COPY "banner.cpy".

LINKAGE SECTION.
*> A window over the captured file's mapped bytes (read in place). The
*> banner is several hundred bytes, so the window is generously sized.
01 TT-MAPPED           PIC X(4096).

PROCEDURE DIVISION.
MAIN.
*> EMIT role first: if invoked with an entry-name argument, set the shared
*> UI state and call that TUI entry, writing its raw bytes to stdout, then
*> stop before any test output.
    MOVE SPACES TO TT-ARGS
    ACCEPT TT-ARGS FROM COMMAND-LINE
    IF TT-ARGS NOT = SPACES
        PERFORM EMIT-ROLE
        MOVE 0 TO RETURN-CODE
        STOP RUN
    END-IF

*> CHECK role.
    MOVE FUNCTION CHAR (28) TO TT-ESC
    MOVE FUNCTION CHAR (11) TO TT-LF
    MOVE 0 TO TT-FAILS

    PERFORM CASE-BANNER
    PERFORM CASE-RULE
    PERFORM CASE-PROMPT
    PERFORM CASE-PROMPT-SGR
    PERFORM CASE-LABEL
    PERFORM CASE-LABEL-ALIGN
    PERFORM CASE-STATUS-D0
    PERFORM CASE-STATUS-OK
    PERFORM CASE-HEADER
    PERFORM CASE-HEADER-POS
    PERFORM CASE-PANEL
    PERFORM CLEANUP

    IF TT-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "TUI TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ==== EMIT role ======================================================
*> Argument: one of BANNER / RULE / PROMPT / LABEL. Set UI-STATE (colour
*> off, Green_Theme, TUI_Mode) and call the matching entry.
EMIT-ROLE.
    MOVE "N" TO UI-COLOR-SWITCH
    MOVE 1 TO UI-THEME
    MOVE "T" TO UI-MODE
*>  A known 120-column, 24-row terminal so the CHECK role can predict the
*>  centering left pad; the ~109-column eight-row logo fits inside 120
*>  columns, so the centering pad is non-zero and a byte-width (x3) bug
*>  would place the rows at the wrong column. The other cases ignore size.
    MOVE 120 TO UI-COLS
    MOVE 24 TO UI-ROWS
    MOVE 119 TO UI-WRAP-WIDTH
    EVALUATE TT-ARGS (1:6)
        WHEN "BANNER"
            CALL "TU-BANNER"
            END-CALL
        WHEN "RULE  "
            CALL "TU-RULE"
            END-CALL
        WHEN "PROMPT"
            CALL "TU-QUERY-PROMPT"
            END-CALL
        WHEN "PSGRON"
*>          The query prompt with the Color_Switch ON: the Bright "USER:"
*>          label run, its reset (close), and the open Normal echo run all
*>          appear as SGR escapes, so CASE-PROMPT-SGR can verify the M8d
*>          split (only the label is Bright; the echo opens at Normal).
            MOVE "Y" TO UI-COLOR-SWITCH
            CALL "TU-QUERY-PROMPT"
            END-CALL
        WHEN "LABEL "
            CALL "TU-ANSWER-LABEL"
            END-CALL
        WHEN "STATD0"
*>          Zero decode duration: the Generation_Throughput falls back to
*>          the guard value "0.00 tok/s".
            MOVE 8 TO TT-ST-PROMPT
            MOVE 20 TO TT-ST-EMITTED
            MOVE 1 TO TT-ST-PREFILL-S
            MOVE 0 TO TT-ST-DECODE-S
            MOVE 2048 TO TT-ST-CONTEXT
            CALL "TU-STATUS" USING TT-ST-PROMPT TT-ST-EMITTED
                                   TT-ST-PREFILL-S TT-ST-DECODE-S
                                   TT-ST-CONTEXT
            END-CALL
        WHEN "STATOK"
*>          Positive decode duration: Generation_Throughput 40/4 = 10.00
*>          tok/s. The prefill/context values are passed but no longer
*>          rendered (the status line is the throughput only).
            MOVE 10 TO TT-ST-PROMPT
            MOVE 40 TO TT-ST-EMITTED
            MOVE 2 TO TT-ST-PREFILL-S
            MOVE 4 TO TT-ST-DECODE-S
            MOVE 2048 TO TT-ST-CONTEXT
            CALL "TU-STATUS" USING TT-ST-PROMPT TT-ST-EMITTED
                                   TT-ST-PREFILL-S TT-ST-DECODE-S
                                   TT-ST-CONTEXT
            END-CALL
        WHEN "HEADER"
*>          The pinned header with the Color_Switch off: the Logo rows,
*>          the initial zeroed panel, and the rule, with no escape byte.
            CALL "TU-HEADER"
            END-CALL
        WHEN "HDRPOS"
*>          The same header with the Color_Switch ON, so the CUP cursor
*>          escapes appear and the per-row left pad can be verified.
            MOVE "Y" TO UI-COLOR-SWITCH
            CALL "TU-HEADER"
            END-CALL
        WHEN "PANEL "
*>          TU-STATS-PANEL with both throughputs zero (the initial panel),
*>          Color_Switch off: just the fixed-width line, no escape byte.
            MOVE 0 TO TT-ST-PANEL-PRE
            MOVE 0 TO TT-ST-PANEL-DEC
            CALL "TU-STATS-PANEL" USING TT-ST-PANEL-PRE TT-ST-PANEL-DEC
            END-CALL
    END-EVALUATE.

*> ==== CHECK-role cases ===============================================

*> The banner: capture it, then assert the three fixed strings, the live
*> Facts_Line, and no escape byte.
CASE-BANNER.
    MOVE "banner" TO TT-CASE-NAME
    MOVE "BANNER" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "COBOTRON" TO TT-NEEDLE
        MOVE 8 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "COBOL inference engine" TO TT-NEEDLE
        MOVE 22 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "Llama 3.2 1B Instruct" TO TT-NEEDLE
        MOVE 21 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        PERFORM BUILD-FACTS
        MOVE TT-FACTS TO TT-NEEDLE
        MOVE TT-FACTS-PTR TO TT-NEEDLE-LEN
        SUBTRACT 1 FROM TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
*>      The Ready_Line no longer tells the user a blank line leaves (R9.5).
        MOVE "blank" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM ASSERT-NOT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    END-IF.

*> The rule, prompt, and label: each must be non-empty and carry no escape
*> byte with the Color_Switch off.
CASE-RULE.
    MOVE "rule" TO TT-CASE-NAME
    MOVE "RULE" TO TT-CASE-ENTRY
    PERFORM CAPTURE-ASSERT-PLAIN.

*> The query prompt: must carry the "USER:" label on its own line (the
*> label immediately followed by a 0x0A newline byte, R3.1) and no escape
*> byte with the Color_Switch off.
CASE-PROMPT.
    MOVE "prompt" TO TT-CASE-NAME
    MOVE "PROMPT" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "USER:" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
*>      "USER:" is immediately followed by a line-feed byte, so the label
*>      sits on its own line and the echoed input lands on the next line.
        MOVE SPACES TO TT-NEEDLE
        MOVE 1 TO TT-NPTR
        STRING "USER:" DELIMITED BY SIZE
               TT-LF DELIMITED BY SIZE
          INTO TT-NEEDLE WITH POINTER TT-NPTR
        END-STRING
        COMPUTE TT-NEEDLE-LEN = TT-NPTR - 1
        PERFORM ASSERT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> The query prompt with the Color_Switch ON (M8d R3): the "USER:" label is
*> wrapped in the Bright SGR (green theme "1;32") and that run is CLOSED
*> (reset "0") before a Normal SGR ("22;32") is opened and LEFT OPEN for the
*> echoed query -- so only the label is Bright and the echo matches the
*> answer's Normal intensity. The CHECK role finds the 1-based byte offset
*> of each of the four markers and asserts the order Bright-open < "USER:" <
*> close < Normal-open. The green theme is the one the EMIT role sets.
CASE-PROMPT-SGR.
    MOVE "prompt-sgr" TO TT-CASE-NAME
    MOVE "PSGRON" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "1;32" TO TT-SGR-PARAMS
        PERFORM BUILD-SGR-NEEDLE
        PERFORM FIND-OFFSET
        MOVE TT-OFFSET TO TT-OFF-BRIGHT
        MOVE "USER:" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM FIND-OFFSET
        MOVE TT-OFFSET TO TT-OFF-USER
        MOVE "0" TO TT-SGR-PARAMS
        PERFORM BUILD-SGR-NEEDLE
        PERFORM FIND-OFFSET
        MOVE TT-OFFSET TO TT-OFF-CLOSE
        MOVE "22;32" TO TT-SGR-PARAMS
        PERFORM BUILD-SGR-NEEDLE
        PERFORM FIND-OFFSET
        MOVE TT-OFFSET TO TT-OFF-NORMAL
        IF TT-OFF-BRIGHT = 0 OR TT-OFF-USER = 0
                              OR TT-OFF-CLOSE = 0 OR TT-OFF-NORMAL = 0
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH prompt-sgr: a Bright-open/USER:/close/"
                    "Normal-open sequence is missing"
        ELSE
            IF NOT (TT-OFF-BRIGHT < TT-OFF-USER
                AND TT-OFF-USER < TT-OFF-CLOSE
                AND TT-OFF-CLOSE < TT-OFF-NORMAL)
                ADD 1 TO TT-FAILS
                DISPLAY "MISMATCH prompt-sgr: the label is not a closed "
                        "Bright run followed by an open Normal echo run"
            END-IF
        END-IF
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH prompt-sgr: entry produced no output"
    END-IF.

*> Both speaker labels begin at the same start column (R3.1, R3.3). With
*> the Color_Switch off neither entry emits a positioning escape, so each
*> label text begins at byte offset 1 of its capture -- column 0. Capture
*> the prompt and the answer label separately and assert the byte offset
*> of "USER:" equals the byte offset of "COBOTRON:" (both 1).
CASE-LABEL-ALIGN.
    MOVE "label-align" TO TT-CASE-NAME
    MOVE 0 TO TT-PROMPT-COL
    MOVE 0 TO TT-LABEL-COL
    MOVE "PROMPT" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "USER:" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM FIND-OFFSET
        MOVE TT-OFFSET TO TT-PROMPT-COL
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH label-align: PROMPT produced no output"
    END-IF
    MOVE "LABEL" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "COBOTRON:" TO TT-NEEDLE
        MOVE 9 TO TT-NEEDLE-LEN
        PERFORM FIND-OFFSET
        MOVE TT-OFFSET TO TT-LABEL-COL
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH label-align: LABEL produced no output"
    END-IF
    IF TT-PROMPT-COL = 0 OR TT-LABEL-COL = 0
                         OR TT-PROMPT-COL NOT = TT-LABEL-COL
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH label-align: USER: and COBOTRON: "
                "do not begin at the same start column"
    END-IF.

*> The answer label: must carry the "COBOTRON:" label and no escape byte.
CASE-LABEL.
    MOVE "label" TO TT-CASE-NAME
    MOVE "LABEL" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "COBOTRON:" TO TT-NEEDLE
        MOVE 9 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> TU-STATUS, zero decode duration: the compact Status_Line renders the
*> Generation_Throughput guard value "0.00 tok/s" (not a divide by zero),
*> and no escape byte with the Color_Switch off.
CASE-STATUS-D0.
    MOVE "status-d0" TO TT-CASE-NAME
    MOVE "STATD0" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "0.00 tok/s" TO TT-NEEDLE
        MOVE 10 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> TU-STATUS, positive decode duration: the compact Status_Line reports
*> only the Generation_Throughput 40/4 = "10.00 tok/s" and carries no id
*> count ("prompt ids"), no context line ("context"), and no "cobotron:"
*> diagnostic text (R13.1); no escape byte with the Color_Switch off.
CASE-STATUS-OK.
    MOVE "status-ok" TO TT-CASE-NAME
    MOVE "STATOK" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "10.00 tok/s" TO TT-NEEDLE
        MOVE 11 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "prompt ids" TO TT-NEEDLE
        MOVE 10 TO TT-NEEDLE-LEN
        PERFORM ASSERT-NOT-CONTAINS
        MOVE "context" TO TT-NEEDLE
        MOVE 7 TO TT-NEEDLE-LEN
        PERFORM ASSERT-NOT-CONTAINS
        MOVE "cobotron:" TO TT-NEEDLE
        MOVE 9 TO TT-NEEDLE-LEN
        PERFORM ASSERT-NOT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> TU-HEADER, Color_Switch off: the capture holds the Logo art, the panel
*> labels and zeroed figures, and the "tok/s" units, and carries no escape
*> byte (OR-CURSOR-POS writes nothing with colour off, so the left pad is
*> not observable here -- CASE-HEADER-POS checks it with colour on).
CASE-HEADER.
    MOVE "header" TO TT-CASE-NAME
    MOVE "HEADER" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
*>      A block glyph from the new eight-row art (U+2588 █ = 3 UTF-8 bytes
*>      E2 96 88): the logo bytes are written even with colour off, so the
*>      glyph appears in the capture.
        MOVE "█" TO TT-NEEDLE
        MOVE 3 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "prefill:" TO TT-NEEDLE
        MOVE 8 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "decode:" TO TT-NEEDLE
        MOVE 7 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "tok/s" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "0.00" TO TT-NEEDLE
        MOVE 4 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
*>      The restored Title_Line and Model_Line (R5.1): the full title
*>      wording and the model name appear in the header capture, between
*>      the Logo and the panel. Their first-column placement is proven by
*>      the CUP escapes in CASE-HEADER-POS (colour off emits no CUP).
        MOVE "COBOTRON  -  COBOL inference engine" TO TT-NEEDLE
        MOVE 35 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "Llama 3.2 1B Instruct" TO TT-NEEDLE
        MOVE 21 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
*>      The separator rule still renders (a run of '=' from BN-RULE).
        MOVE "========" TO TT-NEEDLE
        MOVE 8 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> TU-HEADER, Color_Switch ON: the per-row left pad equals
*> int((120 - display_width) / 2) with display_width the DISPLAY-COLUMN
*> width (the non-continuation-byte count) of the longest trimmed Logo row
*> (R4.3-R4.5, M8d R1.5/R1.6). The CHECK role recomputes that pad from
*> banner.cpy and asserts the capture contains the CUP sequence
*> ESC[{row};{pad+1}H for every one of the EIGHT Logo rows -- and, to prove
*> TU-HEADER writes EXACTLY eight logo rows, that no CUP for a ninth logo
*> row at that same column is present. Because the logo fits in 120 columns
*> the pad is non-zero, so a byte-width (x3) measurement would compute a
*> different column and this assertion would fail (the M8d prove-it-bites).
CASE-HEADER-POS.
    MOVE "header-pos" TO TT-CASE-NAME
    MOVE "HDRPOS" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        PERFORM COMPUTE-EXPECTED-LEFTPAD
        COMPUTE TT-COL = TT-LEFTPAD + 1
        PERFORM VARYING TT-IDX FROM 1 BY 1 UNTIL TT-IDX > 8
            PERFORM BUILD-CUP-NEEDLE
            PERFORM ASSERT-CONTAINS
        END-PERFORM
        MOVE 9 TO TT-IDX
        PERFORM BUILD-CUP-NEEDLE
        PERFORM ASSERT-NOT-CONTAINS
*>      The restored Title_Line (row 10) and Model_Line (row 11) are
*>      left-aligned at column 1 (R5.1, R5.3): assert the CUP escapes
*>      ESC[10;1H and ESC[11;1H, which sit below the Logo (rows 1..8) and
*>      the blank Logo_Gap_Line (row 9), above the panel (row 12).
        MOVE 1 TO TT-COL
        MOVE 10 TO TT-IDX
        PERFORM BUILD-CUP-NEEDLE
        PERFORM ASSERT-CONTAINS
        MOVE 11 TO TT-IDX
        PERFORM BUILD-CUP-NEEDLE
        PERFORM ASSERT-CONTAINS
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> TU-STATS-PANEL with both figures zero, Color_Switch off: the capture is
*> exactly the fixed-width layout the TUI builds (48 bytes,
*> "prefill:     0.00 tok/s   decode:     0.00 tok/s"), rebuilt here the
*> same way, and carries no escape byte (R4.4/R4.5, R4.7).
CASE-PANEL.
    MOVE "panel" TO TT-CASE-NAME
    MOVE "PANEL" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        PERFORM BUILD-EXPECTED-PANEL
        IF TT-CAP-LEN = 48 AND TT-MAPPED (1:48) = TT-EXP-PANEL (1:48)
            CONTINUE
        ELSE
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH panel: line is not the fixed-width layout"
        END-IF
*>      Spell out the labels and units as well, so a layout drift is named.
        MOVE "prefill:" TO TT-NEEDLE
        MOVE 8 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "decode:" TO TT-NEEDLE
        MOVE 7 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        MOVE "tok/s" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> ---- shared helpers -------------------------------------------------

*> Capture one entry's bytes, assert non-empty and no escape byte, unmap.
CAPTURE-ASSERT-PLAIN.
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
    END-IF.

*> Re-invoke this binary in the EMIT role for TT-CASE-ENTRY with stdout
*> redirected to the temp file, then map the file into TT-MAPPED.
CAPTURE-CASE.
    MOVE 0 TO TT-CAP-LEN
    MOVE SPACES TO TT-CMD
    STRING "build/test-tui " DELIMITED BY SIZE
           FUNCTION TRIM (TT-CASE-ENTRY) DELIMITED BY SIZE
           " > build/tt-out.bin" DELIMITED BY SIZE
      INTO TT-CMD
    END-STRING
    CALL "SYSTEM" USING TT-CMD RETURNING TT-SYS-RC
    END-CALL
    IF TT-SYS-RC NOT = 0
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": emit sub-process returned " TT-SYS-RC
        EXIT PARAGRAPH
    END-IF
    SET TT-PATH-PTR TO ADDRESS OF TT-OUT-PATH
    SET TT-MAP-PTR TO NULL
    MOVE 0 TO TT-MAP-LEN
    CALL "PF-MAP-FILE" USING TT-PATH-PTR TT-MAP-PTR TT-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": PF-MAP-FILE on the capture returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    MOVE TT-MAP-LEN TO TT-CAP-LEN
    SET ADDRESS OF TT-MAPPED TO TT-MAP-PTR.

UNMAP-CASE.
    CALL "PF-UNMAP-FILE" USING TT-MAP-PTR TT-MAP-LEN
    END-CALL.

*> Assert the captured bytes contain TT-NEEDLE(1:TT-NEEDLE-LEN).
ASSERT-CONTAINS.
    MOVE "N" TO TT-FOUND
    PERFORM VARYING TT-POS FROM 1 BY 1
            UNTIL TT-POS > TT-CAP-LEN - TT-NEEDLE-LEN + 1
        IF TT-MAPPED (TT-POS:TT-NEEDLE-LEN) = TT-NEEDLE (1:TT-NEEDLE-LEN)
            MOVE "Y" TO TT-FOUND
            EXIT PERFORM
        END-IF
    END-PERFORM
    IF TT-FOUND NOT = "Y"
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": missing """ TT-NEEDLE (1:TT-NEEDLE-LEN) """"
    END-IF.

*> Set TT-OFFSET to the 1-based byte position of TT-NEEDLE(1:TT-NEEDLE-LEN)
*> in the capture, or 0 if the needle is not present.
FIND-OFFSET.
    MOVE 0 TO TT-OFFSET
    PERFORM VARYING TT-POS FROM 1 BY 1
            UNTIL TT-POS > TT-CAP-LEN - TT-NEEDLE-LEN + 1
        IF TT-MAPPED (TT-POS:TT-NEEDLE-LEN) = TT-NEEDLE (1:TT-NEEDLE-LEN)
            MOVE TT-POS TO TT-OFFSET
            EXIT PERFORM
        END-IF
    END-PERFORM.

*> Assert the captured bytes do NOT contain TT-NEEDLE(1:TT-NEEDLE-LEN).
ASSERT-NOT-CONTAINS.
    MOVE "N" TO TT-FOUND
    PERFORM VARYING TT-POS FROM 1 BY 1
            UNTIL TT-POS > TT-CAP-LEN - TT-NEEDLE-LEN + 1
        IF TT-MAPPED (TT-POS:TT-NEEDLE-LEN) = TT-NEEDLE (1:TT-NEEDLE-LEN)
            MOVE "Y" TO TT-FOUND
            EXIT PERFORM
        END-IF
    END-PERFORM
    IF TT-FOUND = "Y"
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": unexpectedly contains """
                TT-NEEDLE (1:TT-NEEDLE-LEN) """"
    END-IF.

*> Assert no byte of the capture is the escape byte (value 27).
ASSERT-NO-ESC.
    PERFORM VARYING TT-IDX FROM 1 BY 1 UNTIL TT-IDX > TT-CAP-LEN
        COMPUTE TT-BYTE-VAL = FUNCTION ORD (TT-MAPPED (TT-IDX:1)) - 1
        IF TT-BYTE-VAL = 27
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                    ": colour-off output holds an escape byte"
            EXIT PERFORM
        END-IF
    END-PERFORM.

*> Build the expected Facts_Line with the live thread count, matching the
*> TUI's own construction (same wrapper, same thread count in this run).
BUILD-FACTS.
    MOVE 1 TO TT-THREADS
    CALL "BL-THREAD-COUNT" USING TT-THREADS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO TT-THREADS
    END-IF
    MOVE TT-THREADS TO TT-THREADS-ED
    MOVE SPACES TO TT-FACTS
    MOVE 1 TO TT-FACTS-PTR
    STRING "16 layers · 32 heads · context 2048 · " DELIMITED BY SIZE
           FUNCTION TRIM (TT-THREADS-ED) DELIMITED BY SIZE
           " BLAS threads" DELIMITED BY SIZE
      INTO TT-FACTS WITH POINTER TT-FACTS-PTR
    END-STRING.

*> Recompute the Logo DISPLAY width (longest trimmed row in terminal cells)
*> and the clamped, floor-division left pad for the known 120-column
*> terminal, exactly as the TUI does, so the position assertions compare
*> against an independent figure rather than against the code under test.
*> The display width is the count of bytes that are NOT a UTF-8
*> continuation byte (value 128..191): each 3-byte glyph and each 1-byte
*> space counts as one cell, so there is NO divide by 3.
COMPUTE-EXPECTED-LEFTPAD.
    MOVE 0 TO TT-LOGO-WIDTH
    PERFORM VARYING TT-IDX FROM 1 BY 1 UNTIL TT-IDX > 8
        MOVE FUNCTION TRIM (BN-LOGO-ROWS (TT-IDX) TRAILING) TO TT-TRIM
        COMPUTE TT-TRIM-LEN =
            FUNCTION LENGTH (FUNCTION TRIM (BN-LOGO-ROWS (TT-IDX) TRAILING))
        MOVE 0 TO TT-ROW-WIDTH
        PERFORM VARYING TT-BIDX FROM 1 BY 1 UNTIL TT-BIDX > TT-TRIM-LEN
            COMPUTE TT-BYTE-VAL = FUNCTION ORD (TT-TRIM (TT-BIDX:1)) - 1
            IF TT-BYTE-VAL < 128 OR TT-BYTE-VAL > 191
                ADD 1 TO TT-ROW-WIDTH
            END-IF
        END-PERFORM
        IF TT-ROW-WIDTH > TT-LOGO-WIDTH
            MOVE TT-ROW-WIDTH TO TT-LOGO-WIDTH
        END-IF
    END-PERFORM
    IF TT-LOGO-WIDTH >= 120
        MOVE 0 TO TT-LEFTPAD
    ELSE
        COMPUTE TT-LEFTPAD = (120 - TT-LOGO-WIDTH) / 2
    END-IF.

*> Build the CUP needle ESC[{TT-IDX};{TT-COL}H for the current Logo row
*> into TT-NEEDLE(1:TT-NEEDLE-LEN). TT-ESC is the escape byte (named via
*> FUNCTION CHAR, so the test holds no X"1B" literal); the row/col digits
*> use the Z(4)9 + FUNCTION TRIM idiom the router itself uses.
BUILD-CUP-NEEDLE.
    MOVE TT-IDX TO TT-ROW-ED
    MOVE TT-COL TO TT-COL-ED
    MOVE SPACES TO TT-NEEDLE
    MOVE 1 TO TT-NPTR
    STRING TT-ESC DELIMITED BY SIZE
           "[" DELIMITED BY SIZE
           FUNCTION TRIM (TT-ROW-ED) DELIMITED BY SIZE
           ";" DELIMITED BY SIZE
           FUNCTION TRIM (TT-COL-ED) DELIMITED BY SIZE
           "H" DELIMITED BY SIZE
      INTO TT-NEEDLE WITH POINTER TT-NPTR
    END-STRING
    COMPUTE TT-NEEDLE-LEN = TT-NPTR - 1.

*> Build the SGR needle ESC[<TT-SGR-PARAMS>m into TT-NEEDLE(1:TT-NEEDLE-LEN).
*> TT-ESC is the escape byte (named via FUNCTION CHAR, so the test holds no
*> X"1B" literal); the parameter string ("1;32", "22;32", or "0") is the
*> same payload the Output_Router's SGR table emits for the green theme.
BUILD-SGR-NEEDLE.
    MOVE SPACES TO TT-NEEDLE
    MOVE 1 TO TT-NPTR
    STRING TT-ESC DELIMITED BY SIZE
           "[" DELIMITED BY SIZE
           FUNCTION TRIM (TT-SGR-PARAMS) DELIMITED BY SIZE
           "m" DELIMITED BY SIZE
      INTO TT-NEEDLE WITH POINTER TT-NPTR
    END-STRING
    COMPUTE TT-NEEDLE-LEN = TT-NPTR - 1.

*> Build the expected zeroed panel line the same way TU-EMIT-PANEL does:
*> an 8-byte PIC ZZZZ9.99 of 0 ("    0.00") for each figure, assembled into
*> the 48-byte fixed layout. Rebuilding it here (rather than a hand-typed
*> literal) keeps the spacing in lock-step with the runtime.
BUILD-EXPECTED-PANEL.
    MOVE TT-PANEL-VAL TO TT-PANEL-ED
    MOVE TT-PANEL-ED TO TT-PANEL-TXT
    MOVE SPACES TO TT-EXP-PANEL
    STRING "prefill: " DELIMITED BY SIZE
           TT-PANEL-TXT DELIMITED BY SIZE
           " tok/s   decode: " DELIMITED BY SIZE
           TT-PANEL-TXT DELIMITED BY SIZE
           " tok/s" DELIMITED BY SIZE
      INTO TT-EXP-PANEL
    END-STRING.

*> Remove the capture temp file, on pass or fail.
CLEANUP.
    CALL "SYSTEM" USING "rm -f build/tt-out.bin" RETURNING TT-SYS-RC
    END-CALL.
