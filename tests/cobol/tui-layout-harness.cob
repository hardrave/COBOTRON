*> tests/cobol/tui-layout-harness.cob -> build/tui-layout-harness
*> The thin probe the M8b layout/throughput Hypothesis property tests drive
*> (tests/python/test_m8b_layout_props.py, Properties 1, 2 and 3). It reads
*> one case from standard input, performs exactly the computation the
*> runtime uses for that property, and emits the REAL router bytes (or the
*> raw computed value) on standard output so the Python test can inspect
*> them byte-for-byte.
*>
*>   Property 1 (centering): it drives the REAL TUI entry TU-HEADER with a
*>   given terminal width (UI-COLS) and the Color_Switch ON, so TU-HEADER's
*>   own TU-COMPUTE-LEFTPAD computes the Logo block width from the trimmed
*>   longest Logo row (banner.cpy) in DISPLAY COLUMNS (the count of bytes
*>   that start a terminal cell, i.e. non-continuation UTF-8 bytes) and
*>   positions each Logo row with the real OR-CURSOR-POS CUP escape. The
*>   Python test parses the CUP column of the three Logo rows; the left pad
*>   is column - 1. Because the width is computed inside TU-HEADER, a defect
*>   that measured the width in BYTES (each 3-byte block glyph counting as
*>   three, over-padding the centering) instead of display columns, that used
*>   the 192-char PIC field width, or that dropped the clamp, shows up here.
*>
*>   Property 2 (scroll region): it reproduces the main program's scroll
*>   decision -- set the DECSTBM region to rows (h+1 .. r) through the real
*>   OR-SCROLL-REGION when r >= h+1 (equivalently r > h for integers), and
*>   emit nothing when r <= h -- then lets those bytes reach standard output.
*>
*>   Property 3 (throughput): it reproduces the guarded tokens-per-second the
*>   live panel uses -- n / d when d > 0 AND n > 0, else exactly 0, never
*>   dividing otherwise -- with the same BINARY-LONG count / COMP-2 duration
*>   types the Generator uses, and writes the resulting COMP-2 as its eight
*>   raw IEEE-754 bytes so the Python test can compare the value exactly.
*>
*> It CALLs only the TUI entry TU-HEADER (which reaches OR-WRITE /
*> OR-CURSOR-POS inside the Output_Router), the Output_Router entry
*> OR-SCROLL-REGION, and the M2 PF-FLUSH wrapper, never an OpenBLAS/libc
*> symbol directly, so the FFI_Audit classifies every CALL target as a COBOL
*> program-id. The make rule links the TUI object, the Output_Router object,
*> cobol/platform.cob (PF-FLUSH) and cobol/blas.cob with -lopenblas -- the
*> last only to resolve the BL-THREAD-COUNT symbol that TU-BANNER leaves in
*> build/obj/tui.o (this harness never calls it), exactly as build/test-tui
*> and build/tui-harness do. No weights or tokenizer are loaded (no model).
*>
*> Input protocol (one fixed 17-byte record on standard input, raw native
*> little-endian bytes, no newline or length prefix; the Python driver packs
*> it with struct "<ciid"):
*>   verb   X     "C" centering, "S" scroll region, "T" throughput
*>   a      i32   cols (C) / Header_Height h (S) / token count n (T)
*>   b      i32   row count r (S); unused for C and T
*>   d      f64   duration in seconds (T); unused for C and S
*> Python: struct.pack("<ciid", verb, a, b, d)  (1 + 4 + 4 + 8 = 17 bytes)
*>
*> Output:
*>   "C"  the raw TU-HEADER bytes (CUP + styled Logo rows + panel + rule)
*>   "S"  the raw OR-SCROLL-REGION bytes, or nothing when r <= h
*>   "T"  the eight raw bytes of the computed COMP-2 throughput
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) over
*>    "/dev/stdin" reads the exact record bytes with no length prefix or
*>    newline, so Python and COBOL exchange the record byte-for-byte (the
*>    output-router-harness / tui-harness idiom).
*>  - BINARY-LONG is a native-endian 32-bit integer (COMP-5) and COMP-2 a
*>    native IEEE-754 double, so they match the Python struct "<i"/"<d"
*>    little-endian packing on x86-64; a PIC 9 COMP field would be big-endian.
*>  - LH-TPS-BYTES REDEFINES LH-TPS PIC X(8) is "a second name for the same
*>    eight bytes": DISPLAYing it WITH NO ADVANCING writes the double's raw
*>    bytes out, so Python unpacks the exact value with struct "<d".
*>  - COPYing ui-state.cpy declares the EXTERNAL UI-STATE the router/TUI read;
*>    this harness is the writer (UI-COLS, UI-COLOR-SWITCH, UI-THEME).
*>  - COPYing ui-args.cpy brings in OR-TOP/OR-BOTTOM, the caller-side mirror
*>    OR-SCROLL-REGION is passed BY REFERENCE.
*>  - PF-FLUSH (no arguments; fflush(NULL) internally) pushes the buffered
*>    stdout bytes out before STOP RUN, since output to a pipe is buffered.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. TUI-LAYOUT-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT LH-IN-FILE ASSIGN TO LH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS LH-IN-FS.

DATA DIVISION.
FILE SECTION.
FD LH-IN-FILE
   RECORDING MODE IS F.
01 LH-IN-REC.
   05 LH-IN-VERB    PIC X.
   05 LH-IN-A       BINARY-LONG.
   05 LH-IN-B       BINARY-LONG.
   05 LH-IN-D       COMP-2.

WORKING-STORAGE SECTION.
01 LH-IN-PATH        PIC X(32) VALUE "/dev/stdin".
01 LH-IN-FS          PIC XX.

*> Property 3 scratch: the same BINARY-LONG count / COMP-2 duration the
*> Generator keeps, and the COMP-2 throughput re-named as eight raw bytes.
01 LH-N              BINARY-LONG.
01 LH-D              COMP-2.
01 LH-TPS            COMP-2.
01 LH-TPS-BYTES      REDEFINES LH-TPS PIC X(8).

*> OR-TOP / OR-BOTTOM (the OR-SCROLL-REGION argument mirrors), OR-ROW/OR-COL
*> and the rest of the router/TUI argument records.
   COPY "ui-args.cpy".
*> The shared UI state this harness sets before calling the TUI / router.
   COPY "ui-state.cpy".

PROCEDURE DIVISION.
MAIN.
    OPEN INPUT LH-IN-FILE
    IF LH-IN-FS NOT = "00"
        DISPLAY "tui-layout-harness: cannot open stdin"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ LH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE LH-IN-FILE

*> A fixed, known UI-STATE: Green theme, TUI_Mode. The Color_Switch is set
*> per verb below (ON for C/S so the escape bytes are emitted and parseable;
*> it does not affect the pure throughput arithmetic of T).
    MOVE 1 TO UI-THEME
    MOVE "T" TO UI-MODE

    EVALUATE LH-IN-VERB
        WHEN "C"
            *> Centering: drive the real TU-HEADER at the given width with
            *> colour ON, so each Logo row is positioned with a real CUP
            *> escape the Python test parses for the left pad.
            MOVE "Y" TO UI-COLOR-SWITCH
            MOVE LH-IN-A TO UI-COLS
            CALL "TU-HEADER"
            END-CALL
        WHEN "S"
            *> Scroll region: the main program's decision. a = Header_Height
            *> h, b = row count r. Set DECSTBM (h+1 .. r) when r >= h+1
            *> (r > h for integers), else emit nothing (r <= h).
            MOVE "Y" TO UI-COLOR-SWITCH
            IF LH-IN-B > LH-IN-A
                COMPUTE OR-TOP = LH-IN-A + 1
                MOVE LH-IN-B TO OR-BOTTOM
                CALL "OR-SCROLL-REGION" USING OR-TOP OR-BOTTOM
                END-CALL
            END-IF
        WHEN "T"
            *> Throughput: the guarded count-over-duration. a = count n,
            *> d = duration. Divide only when d > 0 AND n > 0, else 0.
            MOVE LH-IN-A TO LH-N
            MOVE LH-IN-D TO LH-D
            IF LH-D > 0 AND LH-N > 0
                COMPUTE LH-TPS = LH-N / LH-D
            ELSE
                MOVE 0 TO LH-TPS
            END-IF
            DISPLAY LH-TPS-BYTES WITH NO ADVANCING
    END-EVALUATE

    CALL "PF-FLUSH"
    END-CALL
    MOVE 0 TO RETURN-CODE
    STOP RUN.
