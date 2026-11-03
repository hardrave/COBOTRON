*> tests/cobol/test-platform.cob -> build/test-platform  (M2, Req 4-7,9,10)
*> Gate driver for the platform wrapper (cobol/platform.cob). It runs a
*> fixed list of cases through the PF- entry points. Each case prints
*> nothing on success and one "MISMATCH ..." line on failure. At the end it
*> prints "PLATFORM TESTS: all passed" and MOVEs 0 to RETURN-CODE only when
*> no case failed, else it STOP RUNs with a non-zero RETURN-CODE and omits
*> the success line.
*>
*> The make target runs this binary twice: once with its stdout on a pipe
*> (the primary run) and once under a pseudo-terminal (script -qec). This
*> first-half driver (task 4.1) must pass under BOTH. The cases here are the
*> ones whose outcome does not depend on having a controlling terminal: file
*> mapping, the mapping-table round trip, the map error paths, the monotonic
*> clock, stdout flushing, and the shape of PF-IS-TTY's answer. The
*> terminal-only cases (window size, raw/cooked round trip, the >4 GiB
*> sparse map) are appended by task 4.2; this file is laid out so they slot
*> in as new PERFORMed paragraphs with their own failure counter line.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - A LINKAGE SECTION PIC X item (TP-MAPPED) is pointed at the mapped
*>    memory with SET ADDRESS OF TP-MAPPED TO <pointer>; it is a window over
*>    bytes this program never allocated, so reading it reads the file.
*>  - SET TP-READ-PTR TO PF-MAP-PTR then SET TP-READ-PTR UP BY n walks the
*>    pointer n bytes forward to read the byte at a known file offset without
*>    disturbing PF-MAP-PTR (which is still needed to unmap).
*>  - Z"..." is a NUL-terminated string literal, so its address can be passed
*>    straight to the wrapper as a C char* path.
*>  - CALL "SYSTEM" is the COBOL built-in that runs a shell command; it makes
*>    the empty temp file for the zero-byte case and deletes it in cleanup.
*>  - DISPLAY ... WITH NO ADVANCING leaves the line open so PF-FLUSH is the
*>    thing that pushes the text to the pipe, mirroring the spike probe.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's process
*>    exit status 0 (STOP RUN uses RETURN-CODE as the exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-PLATFORM.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 TP-FAILS            BINARY-LONG VALUE 0.

*> ---- NUL-terminated paths passed to PF-MAP-FILE ---------------------
*> A committed file that certainly exists and is non-empty: this very
*> source. Its first line is the comment below, so byte offset 3 is 't'.
01 TP-GOOD-PATH        PIC X(64) VALUE Z"tests/cobol/test-platform.cob".
01 TP-MISSING-PATH     PIC X(64)
                       VALUE Z"tests/cobol/does-not-exist-cobotron.bin".
01 TP-EMPTY-PATH       PIC X(64) VALUE Z"build/test-platform-empty.bin".
01 TP-DIR-PATH         PIC X(64) VALUE Z"build".

*> ---- wrapper argument items (the caller side of cobol/platform.cpy) --
01 TP-PATH-PTR         USAGE POINTER.
01 TP-MAP-PTR          USAGE POINTER.
01 TP-MAP-LEN          BINARY-DOUBLE UNSIGNED.
01 TP-SAVE-LEN         BINARY-DOUBLE UNSIGNED.
01 TP-READ-PTR         USAGE POINTER.

*> ---- clock items ----------------------------------------------------
01 TP-SEC1             COMP-2.
01 TP-SEC2             COMP-2.

*> ---- isatty item ----------------------------------------------------
01 TP-TTY              BINARY-LONG.

*> ---- scratch --------------------------------------------------------
01 TP-SYS-RC           BINARY-LONG.
01 TP-EXPECTED-BYTE    PIC X VALUE "t".

*> ---- shared inputs for the map error-case helper -------------------
*> COBOL paragraphs take no parameters, so a case sets these and PERFORMs
*> the helper, which reads them.
01 TP-ERR-PATH-PTR     USAGE POINTER.
01 TP-CASE-NAME        PIC X(16).

*> ---- >4 GiB sparse-map case (task 4.2, R4.2/R4.3/R10.2) ------------
*> A sparse file of exactly 4,294,967,297 bytes: one byte past the 32-bit
*> size limit (4,294,967,295). truncate makes the hole cost no blocks; a
*> single sentinel byte is written at the last offset with dd.
01 TP-HUGE-PATH        PIC X(64) VALUE Z"build/test-platform-huge.bin".
01 TP-HUGE-PTR         USAGE POINTER.
01 TP-HUGE-LEN         BINARY-DOUBLE UNSIGNED.
*> Expected length and the last-byte offset. The offset 4,294,967,296 is
*> 4 * 1,073,741,824; it is reached by advancing the read pointer four
*> times by the 1 GiB chunk, because SET ... UP BY is reliable with a
*> 31-bit chunk but a single >2^31 step is not portable.
01 TP-HUGE-EXP-LEN     BINARY-DOUBLE UNSIGNED VALUE 4294967297.
01 TP-GIB-CHUNK        BINARY-LONG VALUE 1073741824.
01 TP-STEP             BINARY-LONG.
01 TP-SENTINEL         PIC X VALUE "Z".

*> ---- terminal-case items (task 4.2, R7.1/R7.4/R7.5/R7.6/R10.6) -----
01 TP-ROWS             BINARY-LONG.
01 TP-COLS             BINARY-LONG.

LINKAGE SECTION.
*> A one-byte window placed over mapped memory to read a file byte.
01 TP-MAPPED           PIC X.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TP-FAILS
    PERFORM CASE-MAP-KNOWN-FILE
    PERFORM CASE-MISSING-FILE
    PERFORM CASE-ZERO-BYTE
    PERFORM CASE-DIRECTORY
    PERFORM CASE-CLOCK-MONOTONIC
    PERFORM CASE-IS-TTY
    PERFORM CASE-SPARSE-MAP
    PERFORM CASE-TERMINAL
    PERFORM CASE-FLUSH
    PERFORM CLEANUP
    IF TP-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "PLATFORM TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- Case: map a known file, read a byte, unmap, double-unmap -------
*> Maps this source file, reads the byte at offset 3 (the 't' of "tests"
*> on the first comment line) through a LINKAGE PIC X window, and checks
*> it. Then unmaps once (must succeed) and a second time with the same
*> pointer/length (must fail -1, releasing nothing: R4.9).
CASE-MAP-KNOWN-FILE.
    SET TP-PATH-PTR TO ADDRESS OF TP-GOOD-PATH
    SET TP-MAP-PTR TO NULL
    MOVE 0 TO TP-MAP-LEN
    CALL "PF-MAP-FILE" USING TP-PATH-PTR TP-MAP-PTR TP-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH map-known: PF-MAP-FILE returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    IF TP-MAP-PTR = NULL
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH map-known: pointer left null after success"
        EXIT PARAGRAPH
    END-IF
    IF TP-MAP-LEN = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH map-known: length left zero after success"
    END-IF
    *> Read the byte at offset 3 without disturbing TP-MAP-PTR.
    SET TP-READ-PTR TO TP-MAP-PTR
    SET TP-READ-PTR UP BY 3
    SET ADDRESS OF TP-MAPPED TO TP-READ-PTR
    IF TP-MAPPED NOT = TP-EXPECTED-BYTE
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH map-known: byte at offset 3 was '" TP-MAPPED
                "' expected '" TP-EXPECTED-BYTE "'"
    END-IF
    *> Keep the pointer/length for the second (failing) unmap below.
    MOVE TP-MAP-LEN TO TP-SAVE-LEN
    CALL "PF-UNMAP-FILE" USING TP-MAP-PTR TP-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH map-known: first PF-UNMAP-FILE returned "
                RETURN-CODE
    END-IF
    *> Second unmap of the now-released mapping must report -1 (R4.9).
    CALL "PF-UNMAP-FILE" USING TP-MAP-PTR TP-SAVE-LEN
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH map-known: second PF-UNMAP-FILE expected -1 got "
                RETURN-CODE
    END-IF.

*> ---- Case: missing file --------------------------------------------
*> A path that names no file must return -1 with the caller's pointer and
*> length left exactly as they were on entry (R4.5, R10.3).
CASE-MISSING-FILE.
    SET TP-ERR-PATH-PTR TO ADDRESS OF TP-MISSING-PATH
    MOVE "missing-file" TO TP-CASE-NAME
    PERFORM MAP-ERROR-EXPECTED-MINUS-ONE.

*> ---- Case: zero-byte file ------------------------------------------
*> An empty regular file must be refused (R4.5). Create it first.
CASE-ZERO-BYTE.
    CALL "SYSTEM" USING ": > build/test-platform-empty.bin"
         RETURNING TP-SYS-RC
    END-CALL
    SET TP-ERR-PATH-PTR TO ADDRESS OF TP-EMPTY-PATH
    MOVE "zero-byte" TO TP-CASE-NAME
    PERFORM MAP-ERROR-EXPECTED-MINUS-ONE.

*> ---- Case: directory -----------------------------------------------
*> A directory is not a regular file and must be refused (R4.7).
CASE-DIRECTORY.
    SET TP-ERR-PATH-PTR TO ADDRESS OF TP-DIR-PATH
    MOVE "directory" TO TP-CASE-NAME
    PERFORM MAP-ERROR-EXPECTED-MINUS-ONE.

*> ---- Shared helper for the three map error cases -------------------
*> Sets the caller's outputs to sentinels, calls PF-MAP-FILE on the path in
*> TP-ERR-PATH-PTR, and confirms RETURN-CODE -1 with both outputs untouched
*> (R4.5, R4.7, R10.3, R9.6). The pointer is never dereferenced: a failed
*> map leaves the sentinel NULL in place, which this helper verifies.
MAP-ERROR-EXPECTED-MINUS-ONE.
    SET TP-MAP-PTR TO NULL
    MOVE 777777 TO TP-MAP-LEN
    CALL "PF-MAP-FILE" USING TP-ERR-PATH-PTR TP-MAP-PTR TP-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM(TP-CASE-NAME)
                ": expected rc -1 got " RETURN-CODE
    END-IF
    IF TP-MAP-PTR NOT = NULL
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM(TP-CASE-NAME)
                ": pointer output was modified on failure"
    END-IF
    IF TP-MAP-LEN NOT = 777777
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM(TP-CASE-NAME)
                ": length output was modified on failure"
    END-IF.

*> ---- Case: monotonic clock -----------------------------------------
*> Two PF-CLOCK reads with no deliberate delay; the second must be >= the
*> first (R5.2, R10.4).
CASE-CLOCK-MONOTONIC.
    CALL "PF-CLOCK" USING TP-SEC1
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH clock: first PF-CLOCK returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    CALL "PF-CLOCK" USING TP-SEC2
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH clock: second PF-CLOCK returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    IF TP-SEC2 < TP-SEC1
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH clock: second reading is before the first"
    END-IF.

*> ---- Case: isatty --------------------------------------------------
*> PF-IS-TTY always leaves RETURN-CODE 0; its answer is 0 on a pipe (the
*> primary run, R10.5) and 1 under a pseudo-terminal (R10.6, asserted
*> strictly by task 4.2). This half stays tolerant: both 0 and 1 are
*> valid, so the single binary passes on the pipe and the pty run; only an
*> error return or an out-of-range answer is a failure.
CASE-IS-TTY.
    MOVE -9 TO TP-TTY
    CALL "PF-IS-TTY" USING TP-TTY
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH is-tty: PF-IS-TTY returned rc " RETURN-CODE
    END-IF
    IF TP-TTY NOT = 0 AND TP-TTY NOT = 1
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH is-tty: answer " TP-TTY " is not 0 or 1"
    END-IF.

*> ---- Case: map a >4 GiB sparse file --------------------------------
*> Build a sparse file one byte past the 32-bit size limit, write a known
*> sentinel at the very last byte, map the whole thing, and read that last
*> byte through the returned pointer without faulting (R4.2, R4.3, R10.2).
*> This proves the BY VALUE SIZE 8 length on mmap maps the file in full: a
*> 32-bit-truncated length would map far too little and fault here. The
*> file is sparse (truncate makes a hole), so it costs a few blocks, and
*> the one page fault on the last byte keeps the case sub-second. The file
*> is removed in CLEANUP, which runs on pass or fail, so nothing multi-GiB
*> is left on disk.
CASE-SPARSE-MAP.
    *> truncate makes the sparse 4,294,967,297-byte file; dd writes one
    *> sentinel byte at offset 4,294,967,296 (the last byte) in place.
    CALL "SYSTEM" USING
         "truncate -s 4294967297 build/test-platform-huge.bin && "
       & "printf 'Z' | dd of=build/test-platform-huge.bin "
       & "bs=1 seek=4294967296 conv=notrunc 2>/dev/null"
         RETURNING TP-SYS-RC
    END-CALL
    IF TP-SYS-RC NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH sparse-map: could not build the sparse file, rc "
                TP-SYS-RC
        EXIT PARAGRAPH
    END-IF
    SET TP-PATH-PTR TO ADDRESS OF TP-HUGE-PATH
    SET TP-HUGE-PTR TO NULL
    MOVE 0 TO TP-HUGE-LEN
    CALL "PF-MAP-FILE" USING TP-PATH-PTR TP-HUGE-PTR TP-HUGE-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH sparse-map: PF-MAP-FILE returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    IF TP-HUGE-LEN NOT = TP-HUGE-EXP-LEN
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH sparse-map: length " TP-HUGE-LEN
                " expected " TP-HUGE-EXP-LEN
    END-IF
    *> Walk a scratch pointer to the last byte in four 1 GiB steps, then
    *> lay the one-byte window over it and compare. 4 * 1073741824 =
    *> 4294967296, the offset of the final byte.
    SET TP-READ-PTR TO TP-HUGE-PTR
    PERFORM 4 TIMES
        SET TP-READ-PTR UP BY TP-GIB-CHUNK
    END-PERFORM
    SET ADDRESS OF TP-MAPPED TO TP-READ-PTR
    IF TP-MAPPED NOT = TP-SENTINEL
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH sparse-map: last byte '" TP-MAPPED
                "' expected '" TP-SENTINEL "'"
    END-IF
    CALL "PF-UNMAP-FILE" USING TP-HUGE-PTR TP-HUGE-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY "MISMATCH sparse-map: PF-UNMAP-FILE returned " RETURN-CODE
    END-IF.

*> ---- Case: terminal operations, branched on PF-IS-TTY --------------
*> The make target runs this binary twice: on a pipe and under a pseudo-
*> terminal. The terminal operations have different correct outcomes in
*> each, so the case asks PF-IS-TTY which it is and asserts the matching
*> contract. On a pipe PF-TERM-SIZE must report -1 and leave its outputs
*> untouched (R7.2), and the mode/discard operations are skipped because
*> there is no controlling terminal. Under the pty a controlling terminal
*> exists (R10.6), so PF-TERM-SIZE returns positive rows/cols (R7.1),
*> PF-RAW-MODE and PF-COOKED-MODE round-trip (R7.4, R7.5), and
*> PF-DISCARD-INPUT succeeds (R7.6).
CASE-TERMINAL.
    MOVE -9 TO TP-TTY
    CALL "PF-IS-TTY" USING TP-TTY
    END-CALL
    IF TP-TTY = 0
        *> Pipe run: -1 from PF-TERM-SIZE is correct, not a failure. The
        *> row/col sentinels must be left exactly as set.
        MOVE 111 TO TP-ROWS
        MOVE 222 TO TP-COLS
        CALL "PF-TERM-SIZE" USING TP-ROWS TP-COLS
        END-CALL
        IF RETURN-CODE NOT = -1
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pipe): PF-TERM-SIZE expected -1 got "
                    RETURN-CODE
        END-IF
        IF TP-ROWS NOT = 111 OR TP-COLS NOT = 222
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pipe): row/col outputs were modified"
        END-IF
    ELSE
        *> Pty run: a controlling terminal exists, so assert strictly.
        MOVE 0 TO TP-ROWS
        MOVE 0 TO TP-COLS
        CALL "PF-TERM-SIZE" USING TP-ROWS TP-COLS
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pty): PF-TERM-SIZE returned " RETURN-CODE
        END-IF
        IF TP-ROWS <= 0 OR TP-COLS <= 0
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pty): non-positive size "
                    TP-ROWS "x" TP-COLS
        END-IF
        CALL "PF-RAW-MODE"
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pty): PF-RAW-MODE returned " RETURN-CODE
        END-IF
        CALL "PF-COOKED-MODE"
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pty): PF-COOKED-MODE returned "
                    RETURN-CODE
        END-IF
        CALL "PF-DISCARD-INPUT"
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TP-FAILS
            DISPLAY "MISMATCH term(pty): PF-DISCARD-INPUT returned "
                    RETURN-CODE
        END-IF
    END-IF.

*> ---- Case: flush ----------------------------------------------------
*> DISPLAY text with no trailing newline, then PF-FLUSH, so the text is
*> pushed to the pipe before any later output (R6.1, R6.3). PF-FLUSH must
*> return 0. The line is then closed so the success line stays on its own.
CASE-FLUSH.
    DISPLAY "platform: flush probe" WITH NO ADVANCING
    CALL "PF-FLUSH"
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TP-FAILS
        DISPLAY " "
        DISPLAY "MISMATCH flush: PF-FLUSH returned " RETURN-CODE
    ELSE
        DISPLAY " "
    END-IF.

*> ---- Cleanup: remove the temp files, on pass or fail --------------
*> Runs from MAIN before the pass/fail decision, so the empty temp file
*> and the multi-GiB sparse file are always deleted, whatever happened.
CLEANUP.
    CALL "SYSTEM" USING
         "rm -f build/test-platform-empty.bin build/test-platform-huge.bin"
         RETURNING TP-SYS-RC
    END-CALL.
