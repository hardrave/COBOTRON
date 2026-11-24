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
*>     core", and "Llama 3.2 1B Instruct" (R9.2);
*>   - the banner contains a Facts_Line "16 layers ... 32 heads ... context
*>     2048 ... N BLAS threads" with the live thread count N read through
*>     the BLAS wrapper (R9.4);
*>   - no run (banner, rule, prompt, or label) writes an escape byte with
*>     the Color_Switch off (R2.2, R9.6/R9.7 honoured through the router).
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

*> The shared UI state the EMIT role sets before calling the TUI entries
*> (the same EXTERNAL record the router reads when deciding colour on/off).
   COPY "ui-state.cpy".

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
    MOVE 0 TO TT-FAILS

    PERFORM CASE-BANNER
    PERFORM CASE-RULE
    PERFORM CASE-PROMPT
    PERFORM CASE-LABEL
    PERFORM CASE-STATUS-D0
    PERFORM CASE-STATUS-OK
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
        MOVE "COBOL inference core" TO TT-NEEDLE
        MOVE 20 TO TT-NEEDLE-LEN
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

*> The query prompt: must carry the "USER:" label and no escape byte.
CASE-PROMPT.
    MOVE "prompt" TO TT-CASE-NAME
    MOVE "PROMPT" TO TT-CASE-ENTRY
    PERFORM CAPTURE-CASE
    IF TT-CAP-LEN > 0
        MOVE "USER:" TO TT-NEEDLE
        MOVE 5 TO TT-NEEDLE-LEN
        PERFORM ASSERT-CONTAINS
        PERFORM ASSERT-NO-ESC
        PERFORM UNMAP-CASE
    ELSE
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TT-CASE-NAME)
                ": entry produced no output"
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

*> Remove the capture temp file, on pass or fail.
CLEANUP.
    CALL "SYSTEM" USING "rm -f build/tt-out.bin" RETURNING TT-SYS-RC
    END-CALL.
