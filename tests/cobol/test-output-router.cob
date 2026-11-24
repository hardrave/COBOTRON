*> tests/cobol/test-output-router.cob -> build/test-output-router  (M8, task 1.1)
*> Unit driver for the Output_Router (cobol/output-router.cob). It verifies,
*> byte for byte, what OR-OPEN / OR-CLOSE / OR-WRITE actually write to
*> standard output:
*>   - with the Color_Switch off ("N"): the output has no escape byte and
*>     equals the input text (R2.2);
*>   - with the Color_Switch on ("Y"): each of the three Themes at each of
*>     Dim/Normal/Bright opens with the right OR-SGR payload and the run
*>     ends with the reset ESC[0m (R2.3, R2.4).
*>
*> A COBOL program cannot read back its own DISPLAY output, so the driver
*> works in two roles in one binary:
*>   - EMIT role: when run with arguments beginning "EMIT", it sets the
*>     EXTERNAL UI-STATE from those arguments and calls the router, writing
*>     the raw styled bytes to standard output and nothing else.
*>   - CHECK role (no arguments, the default the make target runs): for each
*>     case it re-invokes itself in the EMIT role with standard output
*>     redirected to a temp file (CALL "SYSTEM"), maps that file with the M2
*>     PF-MAP-FILE wrapper, and compares the captured bytes against the
*>     expected sequence it builds independently. Using PF-MAP-FILE reuses
*>     an existing wrapper, so no new foreign call is introduced.
*>
*> Non-obvious COBOL features used here (one line each):
*>  - ACCEPT ... FROM COMMAND-LINE reads the argument string (no FFI); an
*>    empty string is the CHECK role, an "EMIT" prefix the EMIT role
*>    ("EMIT"/"EMITW" for the styled run, "EMITC"/"EMITX" for the task-8.2
*>    cursor-shape and screen-clear entries).
*>  - FUNCTION CHAR(28) yields the escape byte (ordinal 28 = value 27 = ESC)
*>    without writing an X"1B" literal, so the escape byte stays in the
*>    router alone (the router invariant R2.5); FUNCTION ORD is its inverse,
*>    used to test a captured byte's value with no literal either.
*>  - SET ADDRESS OF a LINKAGE PIC X window onto the PF-MAP-FILE pointer
*>    reads the captured file's bytes in place, the test-platform idiom.
*>  - STRING ... WITH POINTER appends pieces and leaves the running write
*>    position, so the assembled length is the pointer minus one.
*>  - Z"..." is a NUL-terminated path literal passed to PF-MAP-FILE.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-OUTPUT-ROUTER.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 TR-FAILS            BINARY-LONG VALUE 0.

*> ---- EMIT-role argument parsing -------------------------------------
01 TR-ARGS             PIC X(256).
01 TR-A1               PIC X(32).
01 TR-A2               PIC X(32).
01 TR-A3               PIC X(32).
01 TR-A4               PIC X(32).
01 TR-A5               PIC X(32).
01 TR-A6               PIC X(32).
01 TR-EMIT-LEN         BINARY-LONG.

*> ---- CHECK-role case inputs (a paragraph reads these) ---------------
01 TR-CASE-VERB        PIC X(5).        *> "EMIT" or "EMITW"
01 TR-CASE-COLOR       PIC X.           *> "Y" or "N"
01 TR-CASE-THEME       BINARY-LONG.     *> 1..3
01 TR-CASE-INT         BINARY-LONG.     *> 1..3
01 TR-CASE-NL          PIC X.           *> "Y" or "N" (EMITW only)
01 TR-CASE-TEXT        PIC X(32).
01 TR-CASE-NAME        PIC X(24).
01 TR-CASE-SHAPE       BINARY-LONG.     *> cursor shape 0/1 (EMITC only)

*> digits for building the command line ("1".."3")
01 TR-DIG-THEME        PIC 9.
01 TR-DIG-INT          PIC 9.
01 TR-DIG-SHAPE        PIC 9.

*> the command line passed to CALL "SYSTEM"
01 TR-CMD              PIC X(256).
01 TR-CMD-PTR          BINARY-LONG.
01 TR-SYS-RC           BINARY-LONG.

*> ---- expected-bytes builder ----------------------------------------
*> The escape byte and newline byte built without literals (CHAR), plus the
*> independently encoded expected SGR payloads (the test's own oracle; the
*> test fails if the router disagrees with these).
01 TR-ESC              PIC X.
01 TR-LF               PIC X.
01 TR-EXP              PIC X(256).
01 TR-EXP-PTR          BINARY-LONG.
01 TR-EXP-LEN          BINARY-LONG.
01 TR-EXP-SGR-TABLE.
   05 FILLER PIC X(12) VALUE "2;32".
   05 FILLER PIC X(12) VALUE "22;32".
   05 FILLER PIC X(12) VALUE "1;32".
   05 FILLER PIC X(12) VALUE "2;38;5;214".
   05 FILLER PIC X(12) VALUE "22;38;5;214".
   05 FILLER PIC X(12) VALUE "1;38;5;214".
   05 FILLER PIC X(12) VALUE "2;37".
   05 FILLER PIC X(12) VALUE "22;37".
   05 FILLER PIC X(12) VALUE "1;37".
01 TR-EXP-SGR-GRID REDEFINES TR-EXP-SGR-TABLE.
   05 TR-EXP-THEME OCCURS 3 TIMES.
      10 TR-EXP-PAYLOAD PIC X(12) OCCURS 3 TIMES.

*> ---- captured-file mapping (PF-MAP-FILE caller side) ---------------
01 TR-OUT-PATH         PIC X(32) VALUE Z"build/to-out.bin".
01 TR-PATH-PTR         USAGE POINTER.
01 TR-MAP-PTR          USAGE POINTER.
01 TR-MAP-LEN          BINARY-DOUBLE UNSIGNED.
01 TR-CAP-LEN          BINARY-LONG.     *> captured length as a plain int
01 TR-IDX              BINARY-LONG.
01 TR-BYTE-VAL         BINARY-LONG.

*> the router argument mirrors (OR-INTENSITY, OR-TEXT, OR-LEN, OR-NL)
   COPY "ui-args.cpy".
*> the shared UI state the EMIT role sets before calling the router
   COPY "ui-state.cpy".

LINKAGE SECTION.
*> A window over the captured file's mapped bytes (read in place).
01 TR-MAPPED           PIC X(256).

PROCEDURE DIVISION.
MAIN.
*> EMIT role first: if invoked with an EMIT/EMITW argument, produce the raw
*> router bytes on standard output and stop before any test output.
    MOVE SPACES TO TR-ARGS
    ACCEPT TR-ARGS FROM COMMAND-LINE
    IF TR-ARGS (1:4) = "EMIT"
        PERFORM EMIT-ROLE
        MOVE 0 TO RETURN-CODE
        STOP RUN
    END-IF

*> CHECK role: build the escape/newline bytes, run the cases, report.
    MOVE FUNCTION CHAR (28) TO TR-ESC
    MOVE FUNCTION CHAR (11) TO TR-LF
    MOVE 0 TO TR-FAILS

    PERFORM CASE-COLOR-OFF-OPEN
    PERFORM CASE-COLOR-ON-ALL
    PERFORM CASE-WRITE-ON-NL
    PERFORM CASE-WRITE-OFF-NL
    PERFORM CASE-CURSOR-ON-BLOCK
    PERFORM CASE-CURSOR-ON-DEFAULT
    PERFORM CASE-CURSOR-OFF
    PERFORM CASE-CLEAR-ON
    PERFORM CASE-CLEAR-OFF
    PERFORM CLEANUP

    IF TR-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "OUTPUT-ROUTER TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ==== EMIT role ======================================================
*> Arguments: EMIT  <color> <theme> <int> <text>
*>            EMITW <color> <theme> <int> <nl> <text>
*> Sets the EXTERNAL UI-STATE and calls the router, writing raw bytes out.
EMIT-ROLE.
    UNSTRING TR-ARGS DELIMITED BY ALL SPACES
        INTO TR-A1 TR-A2 TR-A3 TR-A4 TR-A5 TR-A6
    END-UNSTRING
    MOVE TR-A2 (1:1) TO UI-COLOR-SWITCH
    COMPUTE UI-THEME = FUNCTION NUMVAL (TR-A3)
    COMPUTE OR-INTENSITY = FUNCTION NUMVAL (TR-A4)
    EVALUATE TR-A1
        WHEN "EMIT"
            CALL "OR-OPEN" USING OR-INTENSITY
            END-CALL
            COMPUTE TR-EMIT-LEN =
                FUNCTION LENGTH (FUNCTION TRIM (TR-A5))
            IF TR-EMIT-LEN > 0
                DISPLAY TR-A5 (1:TR-EMIT-LEN) WITH NO ADVANCING
            END-IF
            CALL "OR-CLOSE"
            END-CALL
        WHEN "EMITW"
            MOVE SPACES TO OR-TEXT
            MOVE TR-A6 TO OR-TEXT
            COMPUTE OR-LEN = FUNCTION LENGTH (FUNCTION TRIM (TR-A6))
            MOVE TR-A5 (1:1) TO OR-NL
            CALL "OR-WRITE" USING OR-TEXT OR-LEN OR-INTENSITY OR-NL
            END-CALL
        WHEN "EMITC"
    *> Cursor-shape case: TR-A3 is the shape (0/1). A trailing "." sentinel
    *> is written by the driver (never through the router) so the capture is
    *> never a zero-byte file, which PF-MAP-FILE rejects.
            COMPUTE OR-CURSOR-SHAPE = FUNCTION NUMVAL (TR-A3)
            CALL "OR-CURSOR" USING OR-CURSOR-SHAPE
            END-CALL
            DISPLAY "." WITH NO ADVANCING
        WHEN "EMITX"
    *> Screen-clear case: no router argument. Same trailing "." sentinel.
            CALL "OR-CLEAR"
            END-CALL
            DISPLAY "." WITH NO ADVANCING
    END-EVALUATE.

*> ==== CHECK-role cases ===============================================

*> Colour off, OR-OPEN + text + OR-CLOSE: output must equal the text and
*> hold no escape byte (R2.2).
CASE-COLOR-OFF-OPEN.
    MOVE "off-open" TO TR-CASE-NAME
    MOVE "EMIT" TO TR-CASE-VERB
    MOVE "N" TO TR-CASE-COLOR
    MOVE 1 TO TR-CASE-THEME
    MOVE 2 TO TR-CASE-INT
    MOVE "N" TO TR-CASE-NL
    MOVE "Warsaw" TO TR-CASE-TEXT
    PERFORM RUN-CASE.

*> Colour on, every Theme at every Intensity: open with the right OR-SGR
*> payload and close with ESC[0m (R2.3, R2.4).
CASE-COLOR-ON-ALL.
    MOVE "EMIT" TO TR-CASE-VERB
    MOVE "Y" TO TR-CASE-COLOR
    MOVE "N" TO TR-CASE-NL
    MOVE "Hi" TO TR-CASE-TEXT
    PERFORM VARYING TR-CASE-THEME FROM 1 BY 1 UNTIL TR-CASE-THEME > 3
        PERFORM VARYING TR-CASE-INT FROM 1 BY 1 UNTIL TR-CASE-INT > 3
            MOVE "on-open" TO TR-CASE-NAME
            PERFORM RUN-CASE
        END-PERFORM
    END-PERFORM.

*> OR-WRITE with colour on and a trailing newline: framed element plus LF.
CASE-WRITE-ON-NL.
    MOVE "write-on-nl" TO TR-CASE-NAME
    MOVE "EMITW" TO TR-CASE-VERB
    MOVE "Y" TO TR-CASE-COLOR
    MOVE 2 TO TR-CASE-THEME
    MOVE 3 TO TR-CASE-INT
    MOVE "Y" TO TR-CASE-NL
    MOVE "Ready" TO TR-CASE-TEXT
    PERFORM RUN-CASE.

*> OR-WRITE with colour off and a trailing newline: text plus LF, no escape.
CASE-WRITE-OFF-NL.
    MOVE "write-off-nl" TO TR-CASE-NAME
    MOVE "EMITW" TO TR-CASE-VERB
    MOVE "N" TO TR-CASE-COLOR
    MOVE 1 TO TR-CASE-THEME
    MOVE 2 TO TR-CASE-INT
    MOVE "Y" TO TR-CASE-NL
    MOVE "plain" TO TR-CASE-TEXT
    PERFORM RUN-CASE.

*> ---- Shared case runner --------------------------------------------
*> Re-invokes this binary in the EMIT role with stdout redirected to the
*> temp file, maps the file, builds the expected bytes, and compares.
RUN-CASE.
    PERFORM BUILD-COMMAND
    PERFORM BUILD-EXPECTED
    PERFORM COMPARE-CAPTURE.

*> ---- Shared capture-and-compare ------------------------------------
*> Runs the pre-built TR-CMD (an EMIT sub-process redirected to the temp
*> file), maps the capture with PF-MAP-FILE, and compares it byte for byte
*> against the pre-built expected sequence (TR-EXP, TR-EXP-LEN). Callers
*> set TR-CMD, TR-EXP/TR-EXP-LEN, TR-CASE-COLOR, and TR-CASE-NAME first.
COMPARE-CAPTURE.
    CALL "SYSTEM" USING TR-CMD RETURNING TR-SYS-RC
    END-CALL
    IF TR-SYS-RC NOT = 0
        ADD 1 TO TR-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TR-CASE-NAME)
                ": emit sub-process returned " TR-SYS-RC
        EXIT PARAGRAPH
    END-IF
    SET TR-PATH-PTR TO ADDRESS OF TR-OUT-PATH
    SET TR-MAP-PTR TO NULL
    MOVE 0 TO TR-MAP-LEN
    CALL "PF-MAP-FILE" USING TR-PATH-PTR TR-MAP-PTR TR-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TR-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TR-CASE-NAME)
                ": PF-MAP-FILE on the capture returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    MOVE TR-MAP-LEN TO TR-CAP-LEN
    SET ADDRESS OF TR-MAPPED TO TR-MAP-PTR
    *> Compare captured bytes against the expected sequence.
    IF TR-CAP-LEN NOT = TR-EXP-LEN
        ADD 1 TO TR-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TR-CASE-NAME)
                ": captured " TR-CAP-LEN " bytes, expected " TR-EXP-LEN
    ELSE
        IF TR-MAPPED (1:TR-CAP-LEN) NOT = TR-EXP (1:TR-EXP-LEN)
            ADD 1 TO TR-FAILS
            DISPLAY "MISMATCH " FUNCTION TRIM (TR-CASE-NAME)
                    ": captured bytes differ from expected"
        END-IF
    END-IF
    *> Colour-off cases additionally assert no escape byte (R2.2).
    IF TR-CASE-COLOR NOT = "Y"
        PERFORM VARYING TR-IDX FROM 1 BY 1 UNTIL TR-IDX > TR-CAP-LEN
            COMPUTE TR-BYTE-VAL =
                FUNCTION ORD (TR-MAPPED (TR-IDX:1)) - 1
            IF TR-BYTE-VAL = 27
                ADD 1 TO TR-FAILS
                DISPLAY "MISMATCH " FUNCTION TRIM (TR-CASE-NAME)
                        ": colour-off output holds an escape byte"
                EXIT PERFORM
            END-IF
        END-PERFORM
    END-IF
    CALL "PF-UNMAP-FILE" USING TR-MAP-PTR TR-MAP-LEN
    END-CALL.

*> Build the "EMIT ..." / "EMITW ..." command line redirected to the temp
*> file. Single-space separators; the text has no embedded spaces.
BUILD-COMMAND.
    MOVE TR-CASE-THEME TO TR-DIG-THEME
    MOVE TR-CASE-INT TO TR-DIG-INT
    MOVE SPACES TO TR-CMD
    MOVE 1 TO TR-CMD-PTR
    STRING "build/test-output-router " DELIMITED BY SIZE
           FUNCTION TRIM (TR-CASE-VERB) DELIMITED BY SIZE
           " " DELIMITED BY SIZE
           TR-CASE-COLOR DELIMITED BY SIZE
           " " DELIMITED BY SIZE
           TR-DIG-THEME DELIMITED BY SIZE
           " " DELIMITED BY SIZE
           TR-DIG-INT DELIMITED BY SIZE
           " " DELIMITED BY SIZE
      INTO TR-CMD WITH POINTER TR-CMD-PTR
    END-STRING
    IF TR-CASE-VERB = "EMITW"
        STRING TR-CASE-NL DELIMITED BY SIZE
               " " DELIMITED BY SIZE
          INTO TR-CMD WITH POINTER TR-CMD-PTR
        END-STRING
    END-IF
    STRING FUNCTION TRIM (TR-CASE-TEXT) DELIMITED BY SIZE
           " > build/to-out.bin" DELIMITED BY SIZE
      INTO TR-CMD WITH POINTER TR-CMD-PTR
    END-STRING.

*> Build the expected byte sequence for the current case: when colour is on,
*> ESC [ payload m ... ESC [ 0 m; the text in the middle; a trailing LF when
*> the case carries a newline (EMITW nl = "Y").
BUILD-EXPECTED.
    MOVE SPACES TO TR-EXP
    MOVE 1 TO TR-EXP-PTR
    IF TR-CASE-COLOR = "Y"
        STRING TR-ESC DELIMITED BY SIZE
               "[" DELIMITED BY SIZE
               FUNCTION TRIM
                   (TR-EXP-PAYLOAD (TR-CASE-THEME, TR-CASE-INT))
                   DELIMITED BY SIZE
               "m" DELIMITED BY SIZE
          INTO TR-EXP WITH POINTER TR-EXP-PTR
        END-STRING
    END-IF
    STRING FUNCTION TRIM (TR-CASE-TEXT) DELIMITED BY SIZE
      INTO TR-EXP WITH POINTER TR-EXP-PTR
    END-STRING
    IF TR-CASE-COLOR = "Y"
        STRING TR-ESC DELIMITED BY SIZE
               "[0m" DELIMITED BY SIZE
          INTO TR-EXP WITH POINTER TR-EXP-PTR
        END-STRING
    END-IF
    IF TR-CASE-NL = "Y"
        STRING TR-LF DELIMITED BY SIZE
          INTO TR-EXP WITH POINTER TR-EXP-PTR
        END-STRING
    END-IF
    COMPUTE TR-EXP-LEN = TR-EXP-PTR - 1.

*> ==== Cursor-shape and screen-clear cases (task 8.2) ================
*> Each capture ends in a non-escape "." sentinel the EMIT role writes
*> directly (so the file is never zero-length); the expected bytes carry
*> the same sentinel after any escape sequence.

*> Colour on, OR-CURSOR shape 1: the steady Block_Cursor ESC[2 q (R2.6, R2.8).
CASE-CURSOR-ON-BLOCK.
    MOVE "cursor-on-block" TO TR-CASE-NAME
    MOVE "Y" TO TR-CASE-COLOR
    MOVE 1 TO TR-CASE-SHAPE
    PERFORM BUILD-CURSOR-COMMAND
    PERFORM BUILD-CURSOR-EXPECTED
    PERFORM COMPARE-CAPTURE.

*> Colour on, OR-CURSOR shape 0: the Default_Cursor ESC[0 q (R2.6, R2.8).
CASE-CURSOR-ON-DEFAULT.
    MOVE "cursor-on-default" TO TR-CASE-NAME
    MOVE "Y" TO TR-CASE-COLOR
    MOVE 0 TO TR-CASE-SHAPE
    PERFORM BUILD-CURSOR-COMMAND
    PERFORM BUILD-CURSOR-EXPECTED
    PERFORM COMPARE-CAPTURE.

*> Colour off, OR-CURSOR: no escape byte, only the sentinel (R2.7).
CASE-CURSOR-OFF.
    MOVE "cursor-off" TO TR-CASE-NAME
    MOVE "N" TO TR-CASE-COLOR
    MOVE 1 TO TR-CASE-SHAPE
    PERFORM BUILD-CURSOR-COMMAND
    PERFORM BUILD-CURSOR-EXPECTED
    PERFORM COMPARE-CAPTURE.

*> Colour on, OR-CLEAR: ESC[2J then ESC[H (R2.6, R2.8).
CASE-CLEAR-ON.
    MOVE "clear-on" TO TR-CASE-NAME
    MOVE "Y" TO TR-CASE-COLOR
    PERFORM BUILD-CLEAR-COMMAND
    PERFORM BUILD-CLEAR-EXPECTED
    PERFORM COMPARE-CAPTURE.

*> Colour off, OR-CLEAR: no escape byte, only the sentinel (R2.7).
CASE-CLEAR-OFF.
    MOVE "clear-off" TO TR-CASE-NAME
    MOVE "N" TO TR-CASE-COLOR
    PERFORM BUILD-CLEAR-COMMAND
    PERFORM BUILD-CLEAR-EXPECTED
    PERFORM COMPARE-CAPTURE.

*> Build "EMITC <color> <shape> > build/to-out.bin" for a cursor case.
BUILD-CURSOR-COMMAND.
    MOVE TR-CASE-SHAPE TO TR-DIG-SHAPE
    MOVE SPACES TO TR-CMD
    MOVE 1 TO TR-CMD-PTR
    STRING "build/test-output-router EMITC " DELIMITED BY SIZE
           TR-CASE-COLOR DELIMITED BY SIZE
           " " DELIMITED BY SIZE
           TR-DIG-SHAPE DELIMITED BY SIZE
           " > build/to-out.bin" DELIMITED BY SIZE
      INTO TR-CMD WITH POINTER TR-CMD-PTR
    END-STRING.

*> Expected cursor bytes: when colour is on, ESC[2 q for shape 1 or ESC[0 q
*> for shape 0 (note the literal space before q); then the "." sentinel.
BUILD-CURSOR-EXPECTED.
    MOVE SPACES TO TR-EXP
    MOVE 1 TO TR-EXP-PTR
    IF TR-CASE-COLOR = "Y"
        IF TR-CASE-SHAPE = 1
            STRING TR-ESC DELIMITED BY SIZE
                   "[2 q" DELIMITED BY SIZE
              INTO TR-EXP WITH POINTER TR-EXP-PTR
            END-STRING
        ELSE
            STRING TR-ESC DELIMITED BY SIZE
                   "[0 q" DELIMITED BY SIZE
              INTO TR-EXP WITH POINTER TR-EXP-PTR
            END-STRING
        END-IF
    END-IF
    STRING "." DELIMITED BY SIZE
      INTO TR-EXP WITH POINTER TR-EXP-PTR
    END-STRING
    COMPUTE TR-EXP-LEN = TR-EXP-PTR - 1.

*> Build "EMITX <color> > build/to-out.bin" for a screen-clear case.
BUILD-CLEAR-COMMAND.
    MOVE SPACES TO TR-CMD
    MOVE 1 TO TR-CMD-PTR
    STRING "build/test-output-router EMITX " DELIMITED BY SIZE
           TR-CASE-COLOR DELIMITED BY SIZE
           " > build/to-out.bin" DELIMITED BY SIZE
      INTO TR-CMD WITH POINTER TR-CMD-PTR
    END-STRING.

*> Expected clear bytes: when colour is on, ESC[2J then ESC[H; then the
*> "." sentinel.
BUILD-CLEAR-EXPECTED.
    MOVE SPACES TO TR-EXP
    MOVE 1 TO TR-EXP-PTR
    IF TR-CASE-COLOR = "Y"
        STRING TR-ESC DELIMITED BY SIZE
               "[2J" DELIMITED BY SIZE
               TR-ESC DELIMITED BY SIZE
               "[H" DELIMITED BY SIZE
          INTO TR-EXP WITH POINTER TR-EXP-PTR
        END-STRING
    END-IF
    STRING "." DELIMITED BY SIZE
      INTO TR-EXP WITH POINTER TR-EXP-PTR
    END-STRING
    COMPUTE TR-EXP-LEN = TR-EXP-PTR - 1.

*> Remove the capture temp file, on pass or fail.
CLEANUP.
    CALL "SYSTEM" USING "rm -f build/to-out.bin" RETURNING TR-SYS-RC
    END-CALL.
