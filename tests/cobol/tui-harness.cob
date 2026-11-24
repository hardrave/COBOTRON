*> tests/cobol/tui-harness.cob -> build/tui-harness  (M8 task 3.3)
*> The thin probe the TU-STATUS throughput property test
*> (tests/python/test_status_props.py, Property 8) drives. It reads one case
*> from standard input (two token counts, two phase durations, the context
*> limit), sets the EXTERNAL UI-STATE with the Color_Switch OFF so no escape
*> byte is written, calls the real TUI entry TU-STATUS, and lets the one
*> compact status line TU-STATUS renders through OR-WRITE land on standard
*> output unchanged. Since task 8.3 (R13.1) that line is a single
*> "<tps> tok/s" carrying only the Generation_Throughput; the Python test
*> parses that one figure and checks it against emitted / decode with the
*> zero-duration guard, so the throughput TU-STATUS actually computes and
*> renders (not a re-implementation) is what the property measures.
*>
*> It CALLs only the TUI entry TU-STATUS (which reaches OR-WRITE inside the
*> Output_Router) and the M2 PF-FLUSH wrapper, never an OpenBLAS/libc symbol
*> directly, so the FFI_Audit classifies every CALL target as a COBOL
*> program-id. TU-STATUS itself touches no library, but the TUI object it
*> lives in (build/obj/tui.o) also carries TU-BANNER, whose CALL
*> "BL-THREAD-COUNT" leaves an unresolved reference to the BLAS wrapper entry
*> in the object; a static link (-fstatic-call) of the whole object must
*> therefore resolve that symbol, so the make rule links cobol/blas.cob with
*> -lopenblas exactly as build/test-tui does. No weights or tokenizer are
*> loaded (no model); the BLAS wrapper is linked only to satisfy the symbol,
*> and this harness never calls it.
*>
*> Input protocol (one fixed 28-byte record on standard input, raw native
*> little-endian bytes, no newline or length prefix; the Python driver packs
*> it with struct "<"):
*>   prompt   i32  the prompt token count        (TU-STATUS arg 1)
*>   emitted  i32  the emitted token count        (TU-STATUS arg 2)
*>   context  i32  the context limit, e.g. 2048   (TU-STATUS arg 5)
*>   prefill  f64  the prefill duration in seconds (TU-STATUS arg 3)
*>   decode   f64  the decode duration in seconds  (TU-STATUS arg 4)
*> Python: struct.pack("<iiidd", prompt, emitted, context, prefill, decode)
*> The two i32 counts come before the two f64 durations so the record is a
*> contiguous 12 + 16 bytes with no alignment padding (GnuCOBOL does not
*> align COMP-2 without SYNCHRONIZED), matching struct "<" packing.
*>
*> Output: the one compact status line TU-STATUS renders, on standard output
*> and nothing else -- "<tps> tok/s", the Generation_Throughput only (R13.1).
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) over
*>    "/dev/stdin" reads the exact record bytes with no length prefix or
*>    newline, so Python and COBOL exchange the record byte-for-byte (the
*>    output-router-harness / streamer-harness idiom).
*>  - BINARY-LONG is a native-endian 32-bit integer (COMP-5) and COMP-2 a
*>    native IEEE-754 double, so they match the Python struct "<i"/"<d"
*>    little-endian packing on x86-64; a PIC 9 COMP field would be big-endian.
*>  - COPYing ui-state.cpy declares the EXTERNAL UI-STATE the router reads;
*>    this harness is the writer (UI-COLOR-SWITCH off, UI-MODE/UI-THEME set)
*>    so OR-WRITE emits the bare status text with no escape byte.
*>  - TU-STATUS takes its five arguments BY REFERENCE by position (COBOL
*>    binds by position, not name), so these TH- working-storage items are
*>    passed in the arg order prompt/emitted/prefill/decode/context.
*>  - PF-FLUSH (no arguments; fflush(NULL) internally) pushes the buffered
*>    stdout bytes out before STOP RUN, since output to a pipe is buffered.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. TUI-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT TH-IN-FILE ASSIGN TO TH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS TH-IN-FS.

DATA DIVISION.
FILE SECTION.
FD TH-IN-FILE
   RECORDING MODE IS F.
01 TH-IN-REC.
   05 TH-IN-PROMPT   BINARY-LONG.
   05 TH-IN-EMITTED  BINARY-LONG.
   05 TH-IN-CONTEXT  BINARY-LONG.
   05 TH-IN-PREFILL  COMP-2.
   05 TH-IN-DECODE   COMP-2.

WORKING-STORAGE SECTION.
01 TH-IN-PATH        PIC X(32) VALUE "/dev/stdin".
01 TH-IN-FS          PIC XX.

*> The caller-side TU-STATUS argument mirror, filled from the input record
*> and passed BY REFERENCE in TU-STATUS's argument order.
01 TH-PROMPT         BINARY-LONG.
01 TH-EMITTED        BINARY-LONG.
01 TH-PREFILL        COMP-2.
01 TH-DECODE         COMP-2.
01 TH-CONTEXT        BINARY-LONG.

*> The shared UI state this harness sets before calling the TUI.
   COPY "ui-state.cpy".

PROCEDURE DIVISION.
MAIN.
    OPEN INPUT TH-IN-FILE
    IF TH-IN-FS NOT = "00"
        DISPLAY "tui-harness: cannot open stdin"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ TH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE TH-IN-FILE

*> Colour OFF so OR-WRITE emits the bare status text (no escape byte); the
*> Theme and Mode are set for completeness but do not affect TU-STATUS,
*> which renders unconditionally.
    MOVE "N" TO UI-COLOR-SWITCH
    MOVE 1 TO UI-THEME
    MOVE "T" TO UI-MODE

    MOVE TH-IN-PROMPT  TO TH-PROMPT
    MOVE TH-IN-EMITTED TO TH-EMITTED
    MOVE TH-IN-PREFILL TO TH-PREFILL
    MOVE TH-IN-DECODE  TO TH-DECODE
    MOVE TH-IN-CONTEXT TO TH-CONTEXT

    CALL "TU-STATUS" USING TH-PROMPT TH-EMITTED
                           TH-PREFILL TH-DECODE TH-CONTEXT
    END-CALL

    CALL "PF-FLUSH"
    END-CALL
    MOVE 0 TO RETURN-CODE
    STOP RUN.
