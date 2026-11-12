*> tests/cobol/test-header-scalars.cob -> build/test-header-scalars
*> M5 task 1.2 gate for the additive WL-HEADER-SCALARS loader accessor.
*> It WL-LOADs the committed Weight_File, CALLs WL-HEADER-SCALARS, and
*> compares the six returned scalars bit-for-bit to the expected
*> Architecture_Constants in architecture.cpy: the five f64 rope/eps values
*> as raw 8-byte little-endian IEEE-754 patterns (PIC X(8), the same
*> architecture-check idiom the M3 loader uses, which sidesteps COMP-2
*> numeric-equality edge cases) and original_max_position as a BINARY-LONG
*> VALUE. Same pass/fail discipline as the other drivers: nothing is printed
*> on a passing step, a "MISMATCH ..." line on a failing one. It prints
*> "HEADER-SCALARS TESTS: all passed" and MOVEs 0 to RETURN-CODE only when
*> all six match; on any mismatch it STOP RUNs with a non-zero RETURN-CODE
*> and omits the success line.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - WL-HEADER-SCALARS is a second ENTRY of the WEIGHT-LOADER program that
*>    shares its WORKING-STORAGE, so it returns the header fields the loader
*>    already validated during WL-LOAD, with no second read of the file.
*>  - The five returned COMP-2 (f64) values are group-MOVEd into a local
*>    record whose matching fields each carry a PIC X(8) REDEFINES; the
*>    group MOVE copies the 44 raw bytes unchanged, and each COMP-2's bytes
*>    are then read through its X(8) view and compared bit-for-bit to the
*>    X"..." patterns (not by COMP-2 numeric equality).
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's process
*>    exit status 0 (STOP RUN uses RETURN-CODE as the exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-HEADER-SCALARS.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 TH-FAILS            BINARY-LONG VALUE 0.

*> NUL-terminated path to the committed weight file, handed by address to
*> WL-LOAD (which forwards it to PF-MAP-FILE / open).
01 TH-PATHBUF          PIC X(256).

*> Local raw-byte view of the returned scalars. A group MOVE of WL-SCALARS
*> copies its 44 bytes here unchanged (same layout), and each COMP-2's bytes
*> are then read through its PIC X(8) REDEFINES for the bit-for-bit compare.
01 TH-VIEW.
   05 TH-RMS-NORM-EPS      COMP-2.
   05 TH-RMS-NORM-EPS-X    REDEFINES TH-RMS-NORM-EPS   PIC X(8).
   05 TH-ROPE-THETA        COMP-2.
   05 TH-ROPE-THETA-X      REDEFINES TH-ROPE-THETA     PIC X(8).
   05 TH-ROPE-FACTOR       COMP-2.
   05 TH-ROPE-FACTOR-X     REDEFINES TH-ROPE-FACTOR    PIC X(8).
   05 TH-ROPE-LOW-FREQ     COMP-2.
   05 TH-ROPE-LOW-FREQ-X   REDEFINES TH-ROPE-LOW-FREQ  PIC X(8).
   05 TH-ROPE-HIGH-FREQ    COMP-2.
   05 TH-ROPE-HIGH-FREQ-X  REDEFINES TH-ROPE-HIGH-FREQ PIC X(8).
   05 TH-ROPE-ORIG-MAX     BINARY-LONG.

*> ---- caller-side records for the WEIGHT-LOADER entries -------------
*> Provides WL-PATH-PTR / WL-DIAG (WL-LOAD) and WL-SCALARS (the accessor).
   COPY "weight-loader.cpy".
*> ---- expected Architecture_Constants -------------------------------
*> Provides the five f64 bit patterns (PIC X(8)) and WL-EXP-ROPE-ORIG-MAX.
   COPY "architecture.cpy".

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TH-FAILS
    PERFORM CHECK-HEADER-SCALARS
    IF TH-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "HEADER-SCALARS TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- The header-scalars check (Requirements 2.1, 2.2) --------------
CHECK-HEADER-SCALARS.
    *> WL-LOAD the committed file (full structural validation, no payload).
    MOVE LOW-VALUES TO TH-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO TH-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF TH-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: WL-LOAD of committed file "
                "failed, check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> Ask the loader for the six validated header scalars.
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: WL-HEADER-SCALARS returned "
                RETURN-CODE " after a successful load"
        PERFORM TH-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> Copy the 44 bytes into the local view so each COMP-2 can be read as
    *> its raw 8 bytes through the PIC X(8) REDEFINES.
    MOVE WL-SCALARS TO TH-VIEW
    *> Compare the five f64 scalars bit-for-bit to the architecture patterns.
    IF TH-RMS-NORM-EPS-X NOT = WL-EXP-RMS-NORM-EPS
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: rms_norm_eps bits differ"
    END-IF
    IF TH-ROPE-THETA-X NOT = WL-EXP-ROPE-THETA
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: rope_theta bits differ"
    END-IF
    IF TH-ROPE-FACTOR-X NOT = WL-EXP-ROPE-FACTOR
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: rope_factor bits differ"
    END-IF
    IF TH-ROPE-LOW-FREQ-X NOT = WL-EXP-ROPE-LOW-FREQ
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: rope_low_freq_factor bits differ"
    END-IF
    IF TH-ROPE-HIGH-FREQ-X NOT = WL-EXP-ROPE-HIGH-FREQ
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: rope_high_freq_factor bits differ"
    END-IF
    *> Compare original_max_position as the plain BINARY-LONG value.
    IF TH-ROPE-ORIG-MAX NOT = WL-EXP-ROPE-ORIG-MAX
        ADD 1 TO TH-FAILS
        DISPLAY "MISMATCH header-scalars: rope_original_max_pos "
                TH-ROPE-ORIG-MAX " expected " WL-EXP-ROPE-ORIG-MAX
    END-IF
    PERFORM TH-UNLOAD.

*> ---- Release the mapping (idempotent, safe after any failure) ------
TH-UNLOAD.
    CALL "WL-UNMAP" END-CALL.
