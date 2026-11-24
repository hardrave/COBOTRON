*> tests/cobol/output-router-harness.cob -> build/output-router-harness
*> The thin probe the Output_Router Hypothesis property tests drive
*> (tests/python/test_router_props.py, Properties 6 and 7). It reads one
*> case from standard input, sets the EXTERNAL UI-STATE (Color_Switch and
*> Theme), and reproduces exactly the bytes the router writes for a styled
*> run, so the Python test can inspect the raw output byte-for-byte.
*>
*> It CALLs only OUTPUT-ROUTER's entries (OR-OPEN, OR-CLOSE, OR-WRITE) and
*> the M2 PF-FLUSH wrapper, never an OpenBLAS/libc symbol directly, so the
*> FFI_Audit classifies every CALL target as a COBOL program-id; the make
*> rule links the router object and platform.cob only, with no BLAS and no
*> model.
*>
*> Input protocol (one fixed 271-byte record on standard input, raw native
*> little-endian bytes, no newline or length prefix; the Python driver packs
*> it with struct "<"):
*>   color  X     "Y" colour on, "N" colour off          (UI-COLOR-SWITCH)
*>   verb   X     "O" OR-OPEN + text + OR-CLOSE, "W" OR-WRITE
*>   nl     X     "Y"/"N" trailing newline (OR-WRITE only)
*>   theme  i32   1 Green, 2 Amber, 3 White               (UI-THEME)
*>   inten  i32   1 Dim, 2 Normal, 3 Bright               (OR-INTENSITY)
*>   len    i32   number of text bytes to emit (0..256)
*>   text   X(256) the run text; only text(1:len) is written
*> Python: struct.pack("<ccciii", color, verb, nl, theme, inten, len)
*>   + text.ljust(256, b"\x00")
*>
*> Output: the raw router bytes on standard output and nothing else. For
*> verb "O" the harness writes the text between OR-OPEN and OR-CLOSE itself
*> (exactly what the Streamer does around the answer); for verb "W" the
*> router's OR-WRITE writes the whole element.
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) over
*>    "/dev/stdin" reads the exact record bytes with no length prefix or
*>    newline, so Python and COBOL exchange the record byte-for-byte.
*>  - BINARY-LONG is a native-endian 32-bit integer (COMP-5), so it matches
*>    the Python struct "<i" little-endian packing on x86-64 (the same as
*>    the sampler/forward harnesses); a PIC 9 COMP field would be big-endian.
*>  - COPYing ui-state.cpy declares the EXTERNAL UI-STATE the router reads;
*>    this harness is the writer (UI-COLOR-SWITCH and UI-THEME) for the run.
*>  - DISPLAY ... WITH NO ADVANCING writes bytes with no trailing newline,
*>    so the captured stdout is the router's run with nothing added.
*>  - PF-FLUSH (no arguments; fflush(NULL) internally) pushes the buffered
*>    stdout bytes out before STOP RUN, since output to a pipe is buffered.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. OUTPUT-ROUTER-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT OH-IN-FILE ASSIGN TO OH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS OH-IN-FS.

DATA DIVISION.
FILE SECTION.
FD OH-IN-FILE
   RECORDING MODE IS F.
01 OH-IN-REC.
   05 OH-IN-COLOR   PIC X.
   05 OH-IN-VERB    PIC X.
   05 OH-IN-NL      PIC X.
   05 OH-IN-THEME   BINARY-LONG.
   05 OH-IN-INT     BINARY-LONG.
   05 OH-IN-LEN     BINARY-LONG.
   05 OH-IN-TEXT    PIC X(256).

WORKING-STORAGE SECTION.
01 OH-IN-PATH        PIC X(32) VALUE "/dev/stdin".
01 OH-IN-FS          PIC XX.

*> OR-INTENSITY, OR-TEXT, OR-LEN, OR-NL (the router argument mirrors).
   COPY "ui-args.cpy".
*> The shared UI state this harness sets before calling the router.
   COPY "ui-state.cpy".

PROCEDURE DIVISION.
MAIN.
    OPEN INPUT OH-IN-FILE
    IF OH-IN-FS NOT = "00"
        DISPLAY "output-router-harness: cannot open stdin"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ OH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE OH-IN-FILE

*> Set the EXTERNAL UI-STATE the router reads, and the Intensity argument.
    MOVE OH-IN-COLOR TO UI-COLOR-SWITCH
    MOVE OH-IN-THEME TO UI-THEME
    MOVE OH-IN-INT   TO OR-INTENSITY

    EVALUATE OH-IN-VERB
        WHEN "O"
            *> OR-OPEN + text + OR-CLOSE: the styled-run path the Streamer
            *> uses around the answer. The harness writes the text itself.
            CALL "OR-OPEN" USING OR-INTENSITY
            END-CALL
            IF OH-IN-LEN > 0
                DISPLAY OH-IN-TEXT (1:OH-IN-LEN) WITH NO ADVANCING
            END-IF
            CALL "OR-CLOSE"
            END-CALL
        WHEN "W"
            *> OR-WRITE: one discrete styled element (the TUI path).
            MOVE OH-IN-TEXT TO OR-TEXT
            MOVE OH-IN-LEN  TO OR-LEN
            MOVE OH-IN-NL   TO OR-NL
            CALL "OR-WRITE" USING OR-TEXT OR-LEN OR-INTENSITY OR-NL
            END-CALL
    END-EVALUATE

    CALL "PF-FLUSH"
    END-CALL
    MOVE 0 TO RETURN-CODE
    STOP RUN.
