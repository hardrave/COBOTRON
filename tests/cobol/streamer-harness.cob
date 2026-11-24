*> tests/cobol/streamer-harness.cob -> build/streamer-harness  (M8 task 2.4)
*> The thin probe the Streamer Hypothesis property tests drive
*> (tests/python/test_streamer_props.py, Properties 1-5). It reads one case
*> from standard input, sets the EXTERNAL UI-STATE (the Output_Mode and the
*> Wrap_Width), replays a token splitting through ST-BEGIN / ST-FEED / ST-END,
*> and writes exactly the bytes the Streamer produced to standard output, so
*> the Python test can inspect the raw rendered bytes byte-for-byte.
*>
*> It CALLs only the Streamer's entries (ST-BEGIN, ST-FEED, ST-END) and the
*> M2 PF-FLUSH wrapper, never an OpenBLAS/libc symbol directly, so the
*> FFI_Audit classifies every CALL target as a COBOL program-id; the make
*> rule links the Streamer object, the Output_Router object, and platform.cob
*> only, with no BLAS and no model.
*>
*> Input protocol (one fixed 5129-byte record on standard input, raw native
*> little-endian bytes, no newline or length prefix; the Python driver packs
*> it with struct "<"):
*>   mode    X        "P" Plain_Mode, "T" TUI_Mode            (UI-MODE)
*>   wrap    i32      the Wrap_Width in display columns        (UI-WRAP-WIDTH)
*>   nslices i32      number of token slices to feed (0..256)
*>   lens    i32(256) the byte length of each slice
*>   data    X(4096)  the slice bytes, concatenated; slice i is
*>                    data(sum of lens[1..i-1] + 1 : lens[i])
*> Python: struct.pack("<cii", mode, wrap, nslices)
*>   + b"".join(struct.pack("<i", n) for n in lens padded to 256)
*>   + data.ljust(4096, b"\x00")
*>
*> Output: the raw Streamer bytes on standard output and nothing else.
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) over
*>    "/dev/stdin" reads the exact record bytes with no length prefix or
*>    newline, so Python and COBOL exchange the record byte-for-byte (the
*>    output-router-harness idiom).
*>  - BINARY-LONG is a native-endian 32-bit integer (COMP-5), so it matches
*>    the Python struct "<i" little-endian packing on x86-64; a PIC 9 COMP
*>    field would be big-endian.
*>  - COPYing ui-state.cpy declares the EXTERNAL UI-STATE the Streamer reads;
*>    this harness is the writer (UI-MODE and UI-WRAP-WIDTH) for the run.
*>  - Reference modification SH-DATA(cursor:len) slices the next token's
*>    bytes out of the concatenated data buffer with a run-time length.
*>  - DISPLAY ... WITH NO ADVANCING (inside the Streamer) writes bytes with
*>    no trailing newline, so the captured stdout is the rendered run with
*>    nothing added by the harness.
*>  - PF-FLUSH (no arguments; fflush(NULL) internally) pushes the buffered
*>    stdout bytes out before STOP RUN, since output to a pipe is buffered.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. STREAMER-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT SH-IN-FILE ASSIGN TO SH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS SH-IN-FS.

DATA DIVISION.
FILE SECTION.
FD SH-IN-FILE
   RECORDING MODE IS F.
01 SH-IN-REC.
   05 SH-MODE     PIC X.
   05 SH-WRAP     BINARY-LONG.
   05 SH-NSLICES  BINARY-LONG.
   05 SH-LENS     BINARY-LONG OCCURS 256.
   05 SH-DATA     PIC X(4096).

WORKING-STORAGE SECTION.
01 SH-IN-PATH      PIC X(32) VALUE "/dev/stdin".
01 SH-IN-FS        PIC XX.
01 SH-I            BINARY-LONG.
01 SH-CURSOR       BINARY-LONG.
01 SH-LEN          BINARY-LONG.

*> ST-IN, ST-IN-LEN (the Streamer argument mirrors).
   COPY "ui-args.cpy".
*> The shared UI state this harness sets before calling the Streamer.
   COPY "ui-state.cpy".

PROCEDURE DIVISION.
MAIN.
    OPEN INPUT SH-IN-FILE
    IF SH-IN-FS NOT = "00"
        DISPLAY "streamer-harness: cannot open stdin"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ SH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE SH-IN-FILE

*> Set the EXTERNAL UI-STATE the Streamer reads. Colour is off and the
*> Theme is a placeholder: in these tasks the Streamer calls no router entry
*> (the TUI styled run is wired in task 4.3), so neither affects output.
    MOVE SH-MODE TO UI-MODE
    MOVE "N" TO UI-COLOR-SWITCH
    MOVE 1 TO UI-THEME
    MOVE SH-WRAP TO UI-WRAP-WIDTH

    CALL "ST-BEGIN" END-CALL

*> Replay the token splitting: slice i is SH-DATA(cursor:lens(i)), fed in
*> order. An empty slice (length 0) would be an invalid reference
*> modification, so it is skipped (feeding zero bytes is a no-op anyway).
    MOVE 1 TO SH-CURSOR
    PERFORM VARYING SH-I FROM 1 BY 1 UNTIL SH-I > SH-NSLICES
        MOVE SH-LENS (SH-I) TO SH-LEN
        IF SH-LEN > 0
            MOVE SH-DATA (SH-CURSOR:SH-LEN) TO ST-IN (1:SH-LEN)
            MOVE SH-LEN TO ST-IN-LEN
            CALL "ST-FEED" USING ST-IN ST-IN-LEN END-CALL
            ADD SH-LEN TO SH-CURSOR
        END-IF
    END-PERFORM

    CALL "ST-END" END-CALL
    CALL "PF-FLUSH" END-CALL
    MOVE 0 TO RETURN-CODE
    STOP RUN.
