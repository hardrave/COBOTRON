*> tests/cobol/output-router-harness.cob -> build/output-router-harness
*> The thin probe the Output_Router Hypothesis property tests drive
*> (tests/python/test_router_props.py, Properties 6 and 7; and
*> tests/python/test_m8b_router_props.py, Properties 4 and 5). It reads one
*> case from standard input, sets the EXTERNAL UI-STATE (Color_Switch and
*> Theme), and reproduces exactly the bytes the router writes for a styled
*> run or a full-screen escape, so the Python test can inspect the raw
*> output byte-for-byte.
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
*>   verb   X     which router entry to exercise (see below)
*>   nl     X     "Y"/"N" trailing newline (OR-WRITE only)
*>   theme  i32   styled runs: 1 Green, 2 Amber, 3 White  (UI-THEME);
*>                full-screen verbs: the first numeric argument (top / row)
*>   inten  i32   styled runs: 1 Dim, 2 Normal, 3 Bright  (OR-INTENSITY);
*>                full-screen verbs: the second numeric argument (bottom /
*>                col)
*>   len    i32   number of text bytes to emit (0..256)
*>   text   X(256) the run text; only text(1:len) is written
*> Python: struct.pack("<ccciii", color, verb, nl, theme, inten, len)
*>   + text.ljust(256, b"\x00")
*>
*> Verbs:
*>   "O"  OR-OPEN + text + OR-CLOSE (the styled Streamer path)
*>   "W"  OR-WRITE (the discrete styled TUI element)
*>   "A"  OR-ALT-ENTER          (ESC[?1049h)
*>   "L"  OR-ALT-LEAVE          (ESC[?1049l)
*>   "G"  OR-SCROLL-REGION top=theme bottom=inten (ESC[{top};{bottom}r)
*>   "E"  OR-SCROLL-RESET       (ESC[r)
*>   "P"  OR-CURSOR-POS row=theme col=inten        (ESC[{row};{col}H)
*>   "V"  OR-CURSOR-SAVE        (ESC7, two bytes)
*>   "T"  OR-CURSOR-RESTORE     (ESC8, two bytes)
*>   "C"  OR-CURSOR-COLOR mode=theme   (OSC 12 set / OSC 112 reset)
*> The seven full-screen verbs (A/L/G/E/P/V/T) reuse the theme and inten
*> int32 fields as the two 1-based numeric arguments, so the record stays
*> the same 271 bytes the styled-run verbs use and both property tests share
*> one harness and one make rule. The M8c cursor-colour verb "C" reuses the
*> theme int32 field as the OR-CC-MODE argument (1 = set green OSC 12,
*> anything else = reset OSC 112).
*>
*> Output: the raw router bytes on standard output and nothing else. For
*> verb "O" the harness writes the text between OR-OPEN and OR-CLOSE itself
*> (exactly what the Streamer does around the answer); for verb "W" the
*> router's OR-WRITE writes the whole element; the full-screen verbs CALL one
*> router entry and emit exactly the bytes it writes.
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
        WHEN "A"
            *> OR-ALT-ENTER: enter the alternate screen (ESC[?1049h).
            CALL "OR-ALT-ENTER"
            END-CALL
        WHEN "L"
            *> OR-ALT-LEAVE: leave the alternate screen (ESC[?1049l).
            CALL "OR-ALT-LEAVE"
            END-CALL
        WHEN "G"
            *> OR-SCROLL-REGION: DECSTBM with top=theme, bottom=inten.
            MOVE OH-IN-THEME TO OR-TOP
            MOVE OH-IN-INT   TO OR-BOTTOM
            CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM
            END-CALL
        WHEN "E"
            *> OR-SCROLL-RESET: clear the DECSTBM region (ESC[r).
            CALL "OR-SCROLL-RESET"
            END-CALL
        WHEN "P"
            *> OR-CURSOR-POS: CUP with row=theme, col=inten.
            MOVE OH-IN-THEME TO OR-ROW
            MOVE OH-IN-INT   TO OR-COL
            CALL "OR-CURSOR-POS" USING OR-ROW OR-COL
            END-CALL
        WHEN "V"
            *> OR-CURSOR-SAVE: DECSC (ESC7, two bytes).
            CALL "OR-CURSOR-SAVE"
            END-CALL
        WHEN "T"
            *> OR-CURSOR-RESTORE: DECRC (ESC8, two bytes).
            CALL "OR-CURSOR-RESTORE"
            END-CALL
        WHEN "C"
            *> OR-CURSOR-COLOR: cursor-colour set (mode 1, OSC 12) or
            *> reset (any other mode, OSC 112). The mode arrives in the
            *> theme/arg-a int32 field.
            MOVE OH-IN-THEME TO OR-CC-MODE
            CALL "OR-CURSOR-COLOR" USING OR-CC-MODE
            END-CALL
    END-EVALUATE

    CALL "PF-FLUSH"
    END-CALL
    MOVE 0 TO RETURN-CODE
    STOP RUN.
