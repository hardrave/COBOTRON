*> tests/cobol/test-streamer.cob -> build/test-streamer  (M8, task 2.1)
*> Unit driver for the Streamer (cobol/streamer.cob) holdover and Plain_Mode
*> path. It verifies, byte for byte, what the Streamer writes to standard
*> output for crafted token splittings:
*>   - pure ASCII passes straight through (R5.1);
*>   - a 2-byte and a 4-byte character split across two ST-FEED calls emerge
*>     whole and ONLY after the completing byte has arrived (R5.5): after the
*>     first feed nothing is written (holdover), after the completing feed
*>     the whole character appears;
*>   - nothing partial is ever released: feeding only the lead byte of a
*>     multi-byte character writes zero bytes (R5.2);
*>   - Plain_Mode output equals the concatenated input bytes with nothing
*>     added or dropped and no escape byte (R7.1, R7.2).
*>
*> A COBOL program cannot read back its own DISPLAY output, so the driver
*> works in two roles in one binary (the test-output-router idiom):
*>   - EMIT role: when run with an argument beginning "EMIT", it reads a
*>     scenario name, sets the EXTERNAL UI-STATE to Plain_Mode, and drives
*>     ST-BEGIN / ST-FEED / (ST-END) for that scenario, writing only the raw
*>     streamer bytes to standard output.
*>   - CHECK role (no arguments, the default the make target runs): for each
*>     case it re-invokes itself in the EMIT role with standard output
*>     redirected to a temp file, then either asserts the file is empty (the
*>     holdover cases) or maps it with the M2 PF-MAP-FILE wrapper and
*>     compares the captured bytes against an independently built expected
*>     sequence. Using PF-MAP-FILE reuses an existing wrapper, so no new
*>     foreign call is introduced.
*>
*> About flush (R5.3): the Streamer calls PF-FLUSH after each feed so the
*> bytes appear before the next forward pass. A pure byte-capture unit test
*> cannot observe fflush directly; the authoritative incremental-arrival
*> check is the integration test m8-stream.sh (task 5). This driver proves
*> the byte-level behaviour the holdover depends on.
*>
*> Non-obvious COBOL features used here (one line each):
*>  - ACCEPT ... FROM COMMAND-LINE reads the argument string (no FFI); an
*>    empty string is the CHECK role, an "EMIT" prefix the EMIT role.
*>  - FUNCTION CHAR(v+1) yields the byte whose value is v (CHAR is the
*>    inverse of ORD, which is 1-based), so multi-byte UTF-8 test bytes are
*>    built with no non-ASCII source literals; FUNCTION ORD is used to test
*>    a captured byte's value.
*>  - SET ADDRESS OF a LINKAGE PIC X window onto the PF-MAP-FILE pointer
*>    reads the captured file's bytes in place, the test-platform idiom.
*>  - STRING ... WITH POINTER appends pieces and leaves the running write
*>    position, so the assembled length is the pointer minus one.
*>  - `test ! -s <file>` via CALL "SYSTEM" checks a capture is empty without
*>    mapping it, because mmap of a zero-length file fails.
*>  - Z"..." is a NUL-terminated path literal passed to PF-MAP-FILE.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-STREAMER.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 TS-FAILS            BINARY-LONG VALUE 0.

*> ---- argument parsing -----------------------------------------------
01 TS-ARGS             PIC X(64).
01 TS-A1               PIC X(16).     *> "EMIT"
01 TS-A2               PIC X(16).     *> scenario name

*> ---- the raw UTF-8 test bytes (built with FUNCTION CHAR) -------------
*> Two-byte char U+00E9 "e-acute" = C3 A9; three-byte U+2014 em-dash =
*> E2 80 94; four-byte U+1F600 = F0 9F 98 80. 0x80 appears in two chars.
01 TS-B-C3             PIC X.
01 TS-B-A9             PIC X.
01 TS-B-E2             PIC X.
01 TS-B-80             PIC X.
01 TS-B-94             PIC X.
01 TS-B-F0             PIC X.
01 TS-B-9F             PIC X.
01 TS-B-98             PIC X.
01 TS-B-NL             PIC X.         *> newline 0x0A (the wrap break byte)

*> ---- CHECK-role case inputs -----------------------------------------
01 TS-CASE-NAME        PIC X(24).
01 TS-CASE-SCEN        PIC X(12).     *> the EMIT scenario name
01 TS-EXPECT-EMPTY     PIC X.         *> "Y" when the capture must be empty
01 TS-WRAP-W           BINARY-LONG.   *> >0: also assert no line exceeds it
01 TS-LINE-LEN         BINARY-LONG.   *> running column count in CHECK-LINES

*> the command line passed to CALL "SYSTEM"
01 TS-CMD              PIC X(128).
01 TS-SYS-RC           BINARY-LONG.

*> ---- expected-bytes builder ----------------------------------------
01 TS-EXP              PIC X(64).
01 TS-EXP-PTR          BINARY-LONG.
01 TS-EXP-LEN          BINARY-LONG.

*> ---- captured-file mapping (PF-MAP-FILE caller side) ---------------
01 TS-OUT-PATH         PIC X(32) VALUE Z"build/ts-out.bin".
01 TS-PATH-PTR         USAGE POINTER.
01 TS-MAP-PTR          USAGE POINTER.
01 TS-MAP-LEN          BINARY-DOUBLE UNSIGNED.
01 TS-CAP-LEN          BINARY-LONG.   *> captured length as a plain int
01 TS-IDX              BINARY-LONG.
01 TS-BYTE-VAL         BINARY-LONG.

*> the streamer argument mirrors (ST-IN, ST-IN-LEN) and the OR- mirrors
   COPY "ui-args.cpy".
*> the shared UI state the EMIT role sets before calling the streamer
   COPY "ui-state.cpy".

LINKAGE SECTION.
*> A window over the captured file's mapped bytes (read in place).
01 TS-MAPPED           PIC X(64).

PROCEDURE DIVISION.
MAIN.
*> EMIT role first: if invoked with an EMIT argument, produce the raw
*> streamer bytes on standard output and stop before any test output.
    MOVE SPACES TO TS-ARGS
    ACCEPT TS-ARGS FROM COMMAND-LINE
    IF TS-ARGS (1:4) = "EMIT"
        PERFORM EMIT-ROLE
        MOVE 0 TO RETURN-CODE
        STOP RUN
    END-IF

*> CHECK role: build the test bytes, run the cases, report.
    PERFORM INIT-BYTES
    MOVE 0 TO TS-FAILS

    PERFORM CASE-ASCII
    PERFORM CASE-SPLIT2-PARTIAL
    PERFORM CASE-SPLIT2-FULL
    PERFORM CASE-SPLIT4-PARTIAL
    PERFORM CASE-SPLIT4-FULL
    PERFORM CASE-PARITY
    PERFORM CASE-WRAP
    PERFORM CASE-OVERLONG
    PERFORM CASE-MNEWLINE
    PERFORM CASE-ENDFLUSH
    PERFORM CASE-MIDSPACE
    PERFORM CASE-LEADSPACE
    PERFORM CASE-DROPLEAD
    PERFORM CASE-TRAILNL
    PERFORM CASE-TRAILEND
    PERFORM CLEANUP

    IF TS-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "STREAMER TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> Build the raw UTF-8 test bytes. FUNCTION CHAR(v+1) is the byte of value
*> v (CHAR is the 1-based inverse of ORD), so no non-ASCII source literal
*> is needed.
INIT-BYTES.
    MOVE FUNCTION CHAR (196) TO TS-B-C3   *> 0xC3 = 195
    MOVE FUNCTION CHAR (170) TO TS-B-A9   *> 0xA9 = 169
    MOVE FUNCTION CHAR (227) TO TS-B-E2   *> 0xE2 = 226
    MOVE FUNCTION CHAR (129) TO TS-B-80   *> 0x80 = 128
    MOVE FUNCTION CHAR (149) TO TS-B-94   *> 0x94 = 148
    MOVE FUNCTION CHAR (241) TO TS-B-F0   *> 0xF0 = 240
    MOVE FUNCTION CHAR (160) TO TS-B-9F   *> 0x9F = 159
    MOVE FUNCTION CHAR (153) TO TS-B-98   *> 0x98 = 152
    MOVE FUNCTION CHAR (11) TO TS-B-NL.   *> 0x0A = 10 (newline)

*> ==== EMIT role ======================================================
*> Argument: EMIT <scenario>. Sets Plain_Mode UI-STATE and drives the
*> streamer for the named scenario, writing raw bytes to standard output.
EMIT-ROLE.
    PERFORM INIT-BYTES
    UNSTRING TS-ARGS DELIMITED BY ALL SPACES INTO TS-A1 TS-A2
    END-UNSTRING
    MOVE "P" TO UI-MODE
    MOVE "N" TO UI-COLOR-SWITCH
    MOVE 1 TO UI-THEME
    CALL "ST-BEGIN" END-CALL
    EVALUATE TS-A2
        WHEN "ASCII"
            MOVE "Hello" TO ST-IN
            MOVE 5 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "SPLIT2A"
            *> feed only the lead byte of the 2-byte char; no ST-END
            MOVE TS-B-C3 TO ST-IN (1:1)
            MOVE 1 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
        WHEN "SPLIT2B"
            *> lead byte then the completing byte, in two feeds; no ST-END
            MOVE TS-B-C3 TO ST-IN (1:1)
            MOVE 1 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            MOVE TS-B-A9 TO ST-IN (1:1)
            MOVE 1 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
        WHEN "SPLIT4A"
            *> first two bytes of the 4-byte char only; no ST-END
            MOVE TS-B-F0 TO ST-IN (1:1)
            MOVE TS-B-9F TO ST-IN (2:1)
            MOVE 2 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
        WHEN "SPLIT4B"
            *> all four bytes across two feeds; the char appears only on
            *> the second feed, which completes it; no ST-END
            MOVE TS-B-F0 TO ST-IN (1:1)
            MOVE TS-B-9F TO ST-IN (2:1)
            MOVE 2 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            MOVE TS-B-98 TO ST-IN (1:1)
            MOVE TS-B-80 TO ST-IN (2:1)
            MOVE 2 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
        WHEN "PARITY"
            *> a mix of ASCII and 2/3/4-byte chars, sliced at arbitrary
            *> byte boundaries (chars split across feeds), then ST-END:
            *>   "ab" C3 | A9 " c" E2 | 80 94 F0 9F | 98 80 "z"
            MOVE "ab" TO ST-IN (1:2)
            MOVE TS-B-C3 TO ST-IN (3:1)
            MOVE 3 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            MOVE TS-B-A9 TO ST-IN (1:1)
            MOVE " c" TO ST-IN (2:2)
            MOVE TS-B-E2 TO ST-IN (4:1)
            MOVE 4 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            MOVE TS-B-80 TO ST-IN (1:1)
            MOVE TS-B-94 TO ST-IN (2:1)
            MOVE TS-B-F0 TO ST-IN (3:1)
            MOVE TS-B-9F TO ST-IN (4:1)
            MOVE 4 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            MOVE TS-B-98 TO ST-IN (1:1)
            MOVE TS-B-80 TO ST-IN (2:1)
            MOVE "z" TO ST-IN (3:1)
            MOVE 3 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "WRAP"
            *> TUI_Mode word wrap at Wrap_Width 10. The input is three words
            *> "hello world foo" (ASCII): "hello" (5 cols) opens the line;
            *> "world" would need 5 + 1 + 5 = 11 > 10, so it moves whole to a
            *> new line and the break *replaces* the inter-word space; "foo"
            *> then needs 5 + 1 + 3 = 9 <= 10, so it stays on that line after
            *> one space. Expected output: "hello" NL "world" " " "foo".
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "hello world foo" TO ST-IN
            MOVE 15 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "OVERLONG"
            *> TUI_Mode, Wrap_Width 5. The over-long word begins mid-line:
            *> "ab" (2 cols) opens the line, then an 11-character word
            *> "xxxxxxxxxxx" arrives. Per the FIX-1 rule (R6.5) that word
            *> moves to a fresh line first (a word-boundary break replaces
            *> the inter-word space), then is chunked at 5 columns with a
            *> Streamer-inserted mid-word break after each full chunk until
            *> the remainder (1 col) fits. Expected:
            *>   "ab" NL "xxxxx" NL "xxxxx" NL "x"
            *> so no rendered line exceeds 5 columns (R6.5).
            MOVE "T" TO UI-MODE
            MOVE 5 TO UI-WRAP-WIDTH
            MOVE "ab xxxxxxxxxxx" TO ST-IN
            MOVE 14 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "MNEWLINE"
            *> TUI_Mode, Wrap_Width 10. A model-produced 0x0A between two
            *> short words is written as answer content, not swallowed and
            *> not turned into a wrap break: "ab" then the model newline
            *> then "cd". Expected "ab" NL "cd" -- the 0x0A survives as a
            *> content byte and resets the column (R7.5).
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "ab" TO ST-IN (1:2)
            MOVE TS-B-NL TO ST-IN (3:1)
            MOVE "cd" TO ST-IN (4:2)
            MOVE 5 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "ENDFLUSH"
            *> TUI_Mode, Wrap_Width 10. A word with no trailing space is
            *> held in the word buffer during the feed and is only written
            *> when ST-END commits the pending word and flushes (R5.4).
            *> Expected "hi": if ST-END did not commit, the capture would be
            *> empty.
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "hi" TO ST-IN
            MOVE 2 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "MIDSPACE"
            *> TUI_Mode, Wrap_Width 10. Three spaces between two words that
            *> both fit on one line are preserved byte for byte (R7.4):
            *> "a   b" needs 1 + 3 + 1 = 5 <= 10, so the whole separator run
            *> is written. Expected "a   b" (the old Streamer collapsed this
            *> to a single space).
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "a   b" TO ST-IN
            MOVE 5 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "LEADSPACE"
            *> TUI_Mode, Wrap_Width 10. A leading-space run before a word
            *> that fits is preserved as indentation: "  ab" at column 0
            *> needs 2 + 2 = 4 <= 10, so the two spaces are written then
            *> "ab". Expected "  ab".
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "  ab" TO ST-IN
            MOVE 4 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "DROPLEAD"
            *> TUI_Mode, Wrap_Width 1. A leading-space run at column 0 that
            *> does NOT fit is dropped with no break (a break would open with
            *> a blank line): "   a" needs 3 + 1 = 4 > 1, so the run is
            *> dropped and "a" is written at column 0. Expected "a".
            MOVE "T" TO UI-MODE
            MOVE 1 TO UI-WRAP-WIDTH
            MOVE "   a" TO ST-IN
            MOVE 4 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "TRAILNL"
            *> TUI_Mode, Wrap_Width 10. A space run immediately before a
            *> model-produced newline is trailing whitespace and is dropped:
            *> "ab " + 0x0A + "cd" renders "ab" 0x0A "cd" (the space before
            *> the newline is not written). Expected "ab" NL "cd".
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "ab " TO ST-IN (1:3)
            MOVE TS-B-NL TO ST-IN (4:1)
            MOVE "cd" TO ST-IN (5:2)
            MOVE 7 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
        WHEN "TRAILEND"
            *> TUI_Mode, Wrap_Width 10. A space run at the very end of the
            *> answer is trailing whitespace and is dropped: "ab " renders
            *> "ab" (the trailing space is never written). Expected "ab".
            MOVE "T" TO UI-MODE
            MOVE 10 TO UI-WRAP-WIDTH
            MOVE "ab " TO ST-IN (1:3)
            MOVE 3 TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            CALL "ST-END" END-CALL
    END-EVALUATE.

*> ==== CHECK-role cases ===============================================

*> Pure ASCII passes straight through (R5.1).
CASE-ASCII.
    MOVE "ascii" TO TS-CASE-NAME
    MOVE "ASCII" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> Only the lead byte of the 2-byte char fed: nothing is released (R5.2).
CASE-SPLIT2-PARTIAL.
    MOVE "split2-partial" TO TS-CASE-NAME
    MOVE "SPLIT2A" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> Both bytes of the 2-byte char fed over two feeds: the whole char appears
*> only after the completing byte (R5.5).
CASE-SPLIT2-FULL.
    MOVE "split2-full" TO TS-CASE-NAME
    MOVE "SPLIT2B" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> First two bytes of the 4-byte char fed: nothing is released (R5.2).
CASE-SPLIT4-PARTIAL.
    MOVE "split4-partial" TO TS-CASE-NAME
    MOVE "SPLIT4A" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> All four bytes of the 4-byte char over two feeds: the whole char appears
*> only after the completing feed (R5.5).
CASE-SPLIT4-FULL.
    MOVE "split4-full" TO TS-CASE-NAME
    MOVE "SPLIT4B" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> A mixed stream split at arbitrary byte boundaries: Plain_Mode output
*> equals the concatenated input bytes with nothing added/dropped and no
*> escape byte (R7.1, R7.2).
CASE-PARITY.
    MOVE "parity" TO TS-CASE-NAME
    MOVE "PARITY" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode word wrap at Wrap_Width 10: an overflowing word moves whole to
*> the next line, the inserted break replaces exactly one space (no extra
*> and no kept space), a word that fits is never split, and no rendered line
*> exceeds the Wrap_Width (R6.1, R6.2, R6.3, R6.4, R7.3). The exact-byte
*> comparison in BUILD-EXPECTED proves the break-replaces-a-space rule; the
*> line scan (TS-WRAP-W > 0) proves the width bound independently.
CASE-WRAP.
    MOVE "wrap" TO TS-CASE-NAME
    MOVE "WRAP" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode, Wrap_Width 5: an over-long word that begins mid-line is moved
*> whole to a fresh line and chunked at the Wrap_Width (R6.5, FIX-1). The
*> exact-byte comparison proves the fresh-line + mid-word-break chunking;
*> the line scan (TS-WRAP-W > 0) proves no rendered line exceeds 5 columns.
CASE-OVERLONG.
    MOVE "overlong" TO TS-CASE-NAME
    MOVE "OVERLONG" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode: a model-produced 0x0A is emitted as answer content and is not
*> treated as a wrap break or swallowed as a separator (R7.5). The exact
*> bytes "ab" NL "cd" distinguish a content newline (0x0A kept) from a
*> dropped or space-substituted newline.
CASE-MNEWLINE.
    MOVE "mnewline" TO TS-CASE-NAME
    MOVE "MNEWLINE" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode: ST-END commits the pending word held in the word buffer and
*> flushes (R5.4); without that commit the capture would be empty.
CASE-ENDFLUSH.
    MOVE "endflush" TO TS-CASE-NAME
    MOVE "ENDFLUSH" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode, Wrap_Width 10: a run of spaces between two words that fit on
*> one line is preserved byte for byte, not collapsed (R7.4). The old
*> Streamer collapsed "a   b" to "a b"; this asserts "a   b".
CASE-MIDSPACE.
    MOVE "midspace" TO TS-CASE-NAME
    MOVE "MIDSPACE" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode, Wrap_Width 10: a leading-space run before a word that fits is
*> preserved as indentation (R7.4). The old Streamer dropped it; this
*> asserts "  ab".
CASE-LEADSPACE.
    MOVE "leadspace" TO TS-CASE-NAME
    MOVE "LEADSPACE" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode, Wrap_Width 1: a leading-space run at column 0 that does not fit
*> is dropped with no break, and the word is written at column 0 (R7.4, the
*> ST-COL = 0 drop case). This asserts "a".
CASE-DROPLEAD.
    MOVE "droplead" TO TS-CASE-NAME
    MOVE "DROPLEAD" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode, Wrap_Width 10: a space run immediately before a model-produced
*> newline is trailing whitespace and is dropped (R7.5). This asserts the
*> space before the 0x0A is not written: "ab" NL "cd".
CASE-TRAILNL.
    MOVE "trailnl" TO TS-CASE-NAME
    MOVE "TRAILNL" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> TUI_Mode, Wrap_Width 10: a space run at the end of the answer is trailing
*> whitespace and is dropped (R7.4). This asserts "ab".
CASE-TRAILEND.
    MOVE "trailend" TO TS-CASE-NAME
    MOVE "TRAILEND" TO TS-CASE-SCEN
    PERFORM RUN-CASE.

*> ---- Shared case runner --------------------------------------------
*> Re-invoke the EMIT role with stdout redirected to the temp file, then
*> either assert the file is empty (holdover cases) or map and compare.
RUN-CASE.
    PERFORM BUILD-EXPECTED
    PERFORM BUILD-COMMAND
    CALL "SYSTEM" USING TS-CMD RETURNING TS-SYS-RC
    END-CALL
    IF TS-SYS-RC NOT = 0
        ADD 1 TO TS-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                ": emit sub-process returned " TS-SYS-RC
        EXIT PARAGRAPH
    END-IF
    IF TS-EXPECT-EMPTY = "Y"
        PERFORM CHECK-EMPTY
    ELSE
        PERFORM CHECK-BYTES
    END-IF.

*> Holdover cases: the capture must be empty (nothing partial released).
*> `test ! -s` returns 0 when the file is empty, so a non-zero result is a
*> failure (bytes were written when none should have been).
CHECK-EMPTY.
    CALL "SYSTEM" USING "test ! -s build/ts-out.bin"
        RETURNING TS-SYS-RC
    END-CALL
    IF TS-SYS-RC NOT = 0
        ADD 1 TO TS-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                ": partial bytes released before the character completed"
    END-IF.

*> Non-empty cases: map the capture, compare length and bytes against the
*> expected sequence, and assert no escape byte (Plain_Mode, R7.2).
CHECK-BYTES.
    SET TS-PATH-PTR TO ADDRESS OF TS-OUT-PATH
    SET TS-MAP-PTR TO NULL
    MOVE 0 TO TS-MAP-LEN
    CALL "PF-MAP-FILE" USING TS-PATH-PTR TS-MAP-PTR TS-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TS-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                ": PF-MAP-FILE on the capture returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    MOVE TS-MAP-LEN TO TS-CAP-LEN
    SET ADDRESS OF TS-MAPPED TO TS-MAP-PTR
    IF TS-CAP-LEN NOT = TS-EXP-LEN
        ADD 1 TO TS-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                ": captured " TS-CAP-LEN " bytes, expected " TS-EXP-LEN
    ELSE
        IF TS-MAPPED (1:TS-CAP-LEN) NOT = TS-EXP (1:TS-EXP-LEN)
            ADD 1 TO TS-FAILS
            DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                    ": captured bytes differ from expected"
        END-IF
    END-IF
    IF TS-WRAP-W = 0
        PERFORM VARYING TS-IDX FROM 1 BY 1 UNTIL TS-IDX > TS-CAP-LEN
            COMPUTE TS-BYTE-VAL = FUNCTION ORD (TS-MAPPED (TS-IDX:1)) - 1
            IF TS-BYTE-VAL = 27
                ADD 1 TO TS-FAILS
                DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                        ": Plain_Mode output holds an escape byte"
                EXIT PERFORM
            END-IF
        END-PERFORM
    END-IF
*> Wrap cases (TS-WRAP-W > 0): assert no rendered line exceeds the
*> Wrap_Width (R6.1, R6.4). The input is ASCII, so one byte is one column;
*> a 0x0A byte ends a line and resets the column count.
    IF TS-WRAP-W > 0
        MOVE 0 TO TS-LINE-LEN
        PERFORM VARYING TS-IDX FROM 1 BY 1 UNTIL TS-IDX > TS-CAP-LEN
            COMPUTE TS-BYTE-VAL = FUNCTION ORD (TS-MAPPED (TS-IDX:1)) - 1
            IF TS-BYTE-VAL = 10
                MOVE 0 TO TS-LINE-LEN
            ELSE
                ADD 1 TO TS-LINE-LEN
                IF TS-LINE-LEN > TS-WRAP-W
                    ADD 1 TO TS-FAILS
                    DISPLAY "MISMATCH " FUNCTION TRIM (TS-CASE-NAME)
                            ": a rendered line exceeds the Wrap_Width"
                    EXIT PERFORM
                END-IF
            END-IF
        END-PERFORM
    END-IF
    CALL "PF-UNMAP-FILE" USING TS-MAP-PTR TS-MAP-LEN
    END-CALL.

*> Build the "build/test-streamer EMIT <scenario> > build/ts-out.bin"
*> command line.
BUILD-COMMAND.
    MOVE SPACES TO TS-CMD
    STRING "build/test-streamer EMIT " DELIMITED BY SIZE
           FUNCTION TRIM (TS-CASE-SCEN) DELIMITED BY SIZE
           " > build/ts-out.bin" DELIMITED BY SIZE
      INTO TS-CMD
    END-STRING.

*> Build the expected byte sequence for the current scenario, independently
*> of the streamer. The holdover cases expect an empty capture.
BUILD-EXPECTED.
    MOVE SPACES TO TS-EXP
    MOVE 1 TO TS-EXP-PTR
    MOVE "N" TO TS-EXPECT-EMPTY
    MOVE 0 TO TS-WRAP-W
    EVALUATE TS-CASE-SCEN
        WHEN "ASCII"
            STRING "Hello" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
        WHEN "SPLIT2A"
            MOVE "Y" TO TS-EXPECT-EMPTY
        WHEN "SPLIT2B"
            STRING TS-B-C3 TS-B-A9 DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
        WHEN "SPLIT4A"
            MOVE "Y" TO TS-EXPECT-EMPTY
        WHEN "SPLIT4B"
            STRING TS-B-F0 TS-B-9F TS-B-98 TS-B-80 DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
        WHEN "PARITY"
            STRING "ab" TS-B-C3 TS-B-A9 " c" TS-B-E2 TS-B-80 TS-B-94
                   TS-B-F0 TS-B-9F TS-B-98 TS-B-80 "z" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
        WHEN "WRAP"
            *> "hello" + break(0x0A) + "world" + one space + "foo"
            STRING "hello" TS-B-NL "world" " " "foo" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
        WHEN "OVERLONG"
            *> "ab" + wb-break + "xxxxx" + mid-break + "xxxxx"
            *>      + mid-break + "x"  (Wrap_Width 5)
            STRING "ab" TS-B-NL "xxxxx" TS-B-NL "xxxxx" TS-B-NL "x"
                   DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 5 TO TS-WRAP-W
        WHEN "MNEWLINE"
            *> "ab" + model newline(0x0A) + "cd"
            STRING "ab" TS-B-NL "cd" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
        WHEN "ENDFLUSH"
            STRING "hi" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
        WHEN "MIDSPACE"
            *> "a" + three preserved spaces + "b"
            STRING "a   b" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
        WHEN "LEADSPACE"
            *> two preserved leading spaces + "ab"
            STRING "  ab" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
        WHEN "DROPLEAD"
            *> leading run dropped at column 0 (did not fit), just "a"
            STRING "a" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 1 TO TS-WRAP-W
        WHEN "TRAILNL"
            *> "ab" + model newline + "cd"; the space before NL is dropped
            STRING "ab" TS-B-NL "cd" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
        WHEN "TRAILEND"
            *> "ab"; the trailing space at end of stream is dropped
            STRING "ab" DELIMITED BY SIZE
              INTO TS-EXP WITH POINTER TS-EXP-PTR
            END-STRING
            MOVE 10 TO TS-WRAP-W
    END-EVALUATE
    COMPUTE TS-EXP-LEN = TS-EXP-PTR - 1.

*> Remove the capture temp file, on pass or fail.
CLEANUP.
    CALL "SYSTEM" USING "rm -f build/ts-out.bin" RETURNING TS-SYS-RC
    END-CALL.
