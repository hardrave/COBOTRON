*> tests/cobol/test-sampler.cob -> build/test-sampler
*> The Sampler COBOL unit test (M6 Requirement 13). It drives SAMPLER's two
*> entries (SM-SEED, SM-SAMPLE) on Logit_Vectors constructed in WORKING-STORAGE,
*> with no model and no file I/O, so each selection rule is checked in
*> milliseconds. It CALLs only SAMPLER's entries, never a libc / OpenBLAS
*> symbol, so it links with no BLAS and no platform wrapper (the Sampler is pure
*> COBOL). Same pass/fail discipline as the M3/M5 COBOL drivers: nothing is
*> printed on a passing assertion, a "MISMATCH R13.x ..." line that names the
*> failed assertion on a failing one (R13.8); it prints "SAMPLER TESTS: all
*> passed" and MOVEs 0 to RETURN-CODE only when no assertion failed (R13.7),
*> otherwise it STOP RUNs with a non-zero RETURN-CODE and omits the success line.
*>
*> ---- What it proves (R13.1-R13.6) ---------------------------------
*>  R13.1 strictly-largest logit  -> that token id (greedy).
*>  R13.2 shared largest logit    -> the smallest of the tied ids (greedy).
*>  R13.3 temperature twice, same seed and parameters -> equal ids.
*>  R13.4 --top-k 1 with one strict max -> that id for every seed tested.
*>  R13.5 --top-p admitting only the top token -> that id for every seed tested.
*>  R13.6 every element NaN or -inf -> no selectable token (RETURN-CODE -1), in
*>        both greedy and temperature mode, for all-NaN, all-(-inf) and a mixed
*>        NaN/-inf vector.
*> For R13.4 and R13.5 "for every seed tested" loops over a small fixed seed set
*> {1, 42, 7, 2147483647 = 2^31-1}, calling SM-SEED before each SM-SAMPLE.
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - The constructed Logit_Vector is a COMP-1 OCCURS 128256 group (TS-LOGITS,
*>    513024 bytes) in WORKING-STORAGE, passed BY REFERENCE as SM-SAMPLE's first
*>    argument; SAMPLER lays its own COMP-1 OCCURS 128256 LINKAGE record over
*>    those bytes (COBOL matches CALL arguments by position, not name), so no
*>    logit vector is copied.
*>  - NaN and -inf COMP-1 constants cannot be made by arithmetic: the design's
*>    "d = x - x" trick gives a finite 0 in GnuCOBOL 3.1.2 (COMPUTE routes a
*>    float through decimal, verified by the task-1.1 probe). They are forced by
*>    writing the exact IEEE-754 binary32 bit pattern into the element's bytes:
*>    a PIC X(4) OCCURS group (TS-LOGITS-B) REDEFINES the COMP-1 table, and
*>    MOVE X"0000C07F" (little-endian 0x7FC00000, quiet NaN) or MOVE X"000080FF"
*>    (little-endian 0xFF800000, -inf) sets the four bytes directly. An
*>    alphanumeric MOVE of a hex literal is a pure byte copy, so the non-finite
*>    pattern is preserved (a COMP-1 numeric MOVE could round-trip through
*>    decimal and lose it); finite logits are set with ordinary numeric MOVEs.
*>  - X"...." is a hexadecimal alphanumeric literal: two hex digits per byte,
*>    four bytes here, in memory (address) order, which on x86-64 is the
*>    little-endian byte order of the float.
*>  - The seed set is a BINARY-LONG OCCURS 4 table built by REDEFINES over four
*>    FILLER initializers, so the "for every seed" loops index it directly;
*>    BINARY-LONG is a native-endian 4-byte int, matching sampler.cpy.
*>  - MOVE RETURN-CODE TO TS-RC captures SM-SAMPLE's Result_Code immediately,
*>    before any later statement overwrites RETURN-CODE.
*>  - MOVE 0 TO RETURN-CODE before a passing STOP RUN keeps the process exit
*>    status 0 (STOP RUN uses RETURN-CODE as the exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-SAMPLER.

DATA DIVISION.
WORKING-STORAGE SECTION.
01 TS-FAILS             BINARY-LONG VALUE 0.
01 TS-RC                BINARY-LONG.
01 TS-RC-A              BINARY-LONG.
01 TS-I                 BINARY-LONG.
01 TS-S                 BINARY-LONG.
01 TS-ID-A              BINARY-LONG.
01 TS-ID-B              BINARY-LONG.
*> Parameterises the finite-value fill helper (TS-FILL-CONST).
01 TS-FILL-VAL          COMP-1.

*> The fixed seed set for R13.4 / R13.5: 1, 42, 7, and 2^31-1. Built as four
*> FILLER initializers and read through a BINARY-LONG OCCURS redefinition.
01 TS-SEEDS-DEF.
   05 FILLER            BINARY-LONG VALUE 1.
   05 FILLER            BINARY-LONG VALUE 42.
   05 FILLER            BINARY-LONG VALUE 7.
   05 FILLER            BINARY-LONG VALUE 2147483647.
01 TS-SEEDS REDEFINES TS-SEEDS-DEF.
   05 TS-SEED-VAL       BINARY-LONG OCCURS 4 TIMES.

*> The constructed Logit_Vector, passed BY REFERENCE as SM-LOGITS. The PIC X(4)
*> OCCURS redefinition (TS-LOGITS-B) addresses the same bytes element-for-
*> element so a NaN / -inf bit pattern can be written with a byte-copy MOVE.
01 TS-LOGITS.
   05 TS-LOGITS-EL      COMP-1 OCCURS 128256 TIMES.
01 TS-LOGITS-BYTES REDEFINES TS-LOGITS.
   05 TS-LOGITS-B       PIC X(4) OCCURS 128256 TIMES.

*> SM-SEED-VALUE, SM-PARAMS and SM-RESULT, the caller-side sampler records.
*> SM-LOGITS is not declared here: TS-LOGITS above is the caller's buffer.
   COPY "sampler.cpy".

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TS-FAILS
    PERFORM TS-R13-1
    PERFORM TS-R13-2
    PERFORM TS-R13-3
    PERFORM TS-R13-4
    PERFORM TS-R13-5
    PERFORM TS-R13-6
    IF TS-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "SAMPLER TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- R13.1: greedy, one strictly largest logit --------------------
*> Base 1.0 everywhere, a unique 5.0 at token id 12345. Greedy returns 12345.
TS-R13-1.
    MOVE 1.0 TO TS-FILL-VAL
    PERFORM TS-FILL-CONST
    MOVE 5.0 TO TS-LOGITS-EL (12346)
    MOVE 0 TO SM-MODE
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = 0
        DISPLAY "MISMATCH R13.1: greedy refused a valid vector, rc " TS-RC
        ADD 1 TO TS-FAILS
    ELSE
        IF SM-RESULT-ID NOT = 12345
            DISPLAY "MISMATCH R13.1: greedy returned " SM-RESULT-ID
                    " not the strict-max id 12345"
            ADD 1 TO TS-FAILS
        END-IF
    END-IF.

*> ---- R13.2: greedy, the largest logit shared by a tie -------------
*> Base 1.0 everywhere, 7.0 shared by token 100 and token 5000. Greedy's strict
*> `>` keeps the earliest, so it returns the smaller id, 100.
TS-R13-2.
    MOVE 1.0 TO TS-FILL-VAL
    PERFORM TS-FILL-CONST
    MOVE 7.0 TO TS-LOGITS-EL (101)
    MOVE 7.0 TO TS-LOGITS-EL (5001)
    MOVE 0 TO SM-MODE
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = 0
        DISPLAY "MISMATCH R13.2: greedy refused a valid vector, rc " TS-RC
        ADD 1 TO TS-FAILS
    ELSE
        IF SM-RESULT-ID NOT = 100
            DISPLAY "MISMATCH R13.2: greedy returned " SM-RESULT-ID
                    " not the smallest tied id 100"
            ADD 1 TO TS-FAILS
        END-IF
    END-IF.

*> ---- R13.3: temperature twice, same seed and parameters -----------
*> Peaked vector (token 100 = 20.0 dominant, tokens 200 and 300 = 0.0). Two
*> temperature draws seeded identically with 42 must return the same id.
TS-R13-3.
    PERFORM TS-SETUP-PEAK
    MOVE 1 TO SM-MODE
    MOVE 1.0 TO SM-TEMP
    MOVE 0 TO SM-TOP-K
    MOVE 1.0 TO SM-TOP-P
    MOVE 42 TO SM-SEED-VALUE
    CALL "SM-SEED" USING SM-SEED-VALUE
    END-CALL
    PERFORM TS-CALL-SAMPLE
    MOVE TS-RC TO TS-RC-A
    MOVE SM-RESULT-ID TO TS-ID-A
    MOVE 42 TO SM-SEED-VALUE
    CALL "SM-SEED" USING SM-SEED-VALUE
    END-CALL
    PERFORM TS-CALL-SAMPLE
    MOVE SM-RESULT-ID TO TS-ID-B
    IF TS-RC-A NOT = 0 OR TS-RC NOT = 0
        DISPLAY "MISMATCH R13.3: temperature refused a valid vector, rc "
                TS-RC-A " and " TS-RC
        ADD 1 TO TS-FAILS
    ELSE
        IF TS-ID-A NOT = TS-ID-B
            DISPLAY "MISMATCH R13.3: same-seed draws differ, " TS-ID-A
                    " vs " TS-ID-B
            ADD 1 TO TS-FAILS
        END-IF
    END-IF.

*> ---- R13.4: temperature, --top-k 1, one strict max ----------------
*> The peaked vector collapses under top-k 1 to the single most probable token
*> (id 100), so every seed returns 100.
TS-R13-4.
    PERFORM TS-SETUP-PEAK
    MOVE 1 TO SM-MODE
    MOVE 1.0 TO SM-TEMP
    MOVE 1 TO SM-TOP-K
    MOVE 1.0 TO SM-TOP-P
    PERFORM VARYING TS-S FROM 1 BY 1 UNTIL TS-S > 4
        MOVE TS-SEED-VAL (TS-S) TO SM-SEED-VALUE
        CALL "SM-SEED" USING SM-SEED-VALUE
        END-CALL
        PERFORM TS-CALL-SAMPLE
        IF TS-RC NOT = 0
            DISPLAY "MISMATCH R13.4: top-k 1 refused, seed "
                    SM-SEED-VALUE " rc " TS-RC
            ADD 1 TO TS-FAILS
        ELSE
            IF SM-RESULT-ID NOT = 100
                DISPLAY "MISMATCH R13.4: top-k 1 returned " SM-RESULT-ID
                        " not 100, seed " SM-SEED-VALUE
                ADD 1 TO TS-FAILS
            END-IF
        END-IF
    END-PERFORM.

*> ---- R13.5: temperature, --top-p admitting only the top token -----
*> The dominant token has probability ~1.0, so --top-p 0.5 keeps only it (id
*> 100). Every seed returns 100.
TS-R13-5.
    PERFORM TS-SETUP-PEAK
    MOVE 1 TO SM-MODE
    MOVE 1.0 TO SM-TEMP
    MOVE 0 TO SM-TOP-K
    MOVE 0.5 TO SM-TOP-P
    PERFORM VARYING TS-S FROM 1 BY 1 UNTIL TS-S > 4
        MOVE TS-SEED-VAL (TS-S) TO SM-SEED-VALUE
        CALL "SM-SEED" USING SM-SEED-VALUE
        END-CALL
        PERFORM TS-CALL-SAMPLE
        IF TS-RC NOT = 0
            DISPLAY "MISMATCH R13.5: top-p 0.5 refused, seed "
                    SM-SEED-VALUE " rc " TS-RC
            ADD 1 TO TS-FAILS
        ELSE
            IF SM-RESULT-ID NOT = 100
                DISPLAY "MISMATCH R13.5: top-p 0.5 returned " SM-RESULT-ID
                        " not 100, seed " SM-SEED-VALUE
                ADD 1 TO TS-FAILS
            END-IF
        END-IF
    END-PERFORM.

*> ---- R13.6: a degenerate logit vector is refused ------------------
*> all-NaN greedy, all-NaN temperature, all-(-inf) greedy, all-(-inf)
*> temperature, and a mixed NaN/-inf vector greedy, each must return -1.
TS-R13-6.
    PERFORM TS-FILL-NAN
    MOVE 0 TO SM-MODE
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = -1
        DISPLAY "MISMATCH R13.6: greedy all-NaN not refused, rc " TS-RC
        ADD 1 TO TS-FAILS
    END-IF
    MOVE 1 TO SM-MODE
    MOVE 1.0 TO SM-TEMP
    MOVE 0 TO SM-TOP-K
    MOVE 1.0 TO SM-TOP-P
    MOVE 42 TO SM-SEED-VALUE
    CALL "SM-SEED" USING SM-SEED-VALUE
    END-CALL
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = -1
        DISPLAY "MISMATCH R13.6: temperature all-NaN not refused, rc " TS-RC
        ADD 1 TO TS-FAILS
    END-IF
    PERFORM TS-FILL-NINF
    MOVE 0 TO SM-MODE
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = -1
        DISPLAY "MISMATCH R13.6: greedy all-(-inf) not refused, rc " TS-RC
        ADD 1 TO TS-FAILS
    END-IF
    MOVE 1 TO SM-MODE
    MOVE 42 TO SM-SEED-VALUE
    CALL "SM-SEED" USING SM-SEED-VALUE
    END-CALL
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = -1
        DISPLAY "MISMATCH R13.6: temperature all-(-inf) not refused, rc "
                TS-RC
        ADD 1 TO TS-FAILS
    END-IF
    PERFORM TS-FILL-MIXED
    MOVE 0 TO SM-MODE
    PERFORM TS-CALL-SAMPLE
    IF TS-RC NOT = -1
        DISPLAY "MISMATCH R13.6: greedy mixed NaN/-inf not refused, rc "
                TS-RC
        ADD 1 TO TS-FAILS
    END-IF.

*> ---- helpers ------------------------------------------------------
*> CALL SM-SAMPLE on the constructed TS-LOGITS and capture the Result_Code into
*> TS-RC at once (greedy callers set SM-MODE = 0; temperature callers set the
*> parameters and SM-SEED before PERFORMing this).
TS-CALL-SAMPLE.
    CALL "SM-SAMPLE" USING TS-LOGITS SM-PARAMS SM-RESULT
    END-CALL
    MOVE RETURN-CODE TO TS-RC.

*> Fill the whole Logit_Vector with the finite COMP-1 value TS-FILL-VAL.
TS-FILL-CONST.
    PERFORM VARYING TS-I FROM 1 BY 1 UNTIL TS-I > 128256
        MOVE TS-FILL-VAL TO TS-LOGITS-EL (TS-I)
    END-PERFORM.

*> Build the peaked vector reused by R13.3/4/5: a very negative floor well
*> outside the Candidate_Window (-100.0), a dominant token 100 (20.0, the strict
*> max), and two low tokens 200 and 300 (0.0) that stay inside the window.
TS-SETUP-PEAK.
    MOVE -100.0 TO TS-FILL-VAL
    PERFORM TS-FILL-CONST
    MOVE 20.0 TO TS-LOGITS-EL (101)
    MOVE 0.0 TO TS-LOGITS-EL (201)
    MOVE 0.0 TO TS-LOGITS-EL (301).

*> Fill every element with a quiet-NaN bit pattern (0x7FC00000, written
*> little-endian) via a byte-copy MOVE into the PIC X(4) element view.
TS-FILL-NAN.
    PERFORM VARYING TS-I FROM 1 BY 1 UNTIL TS-I > 128256
        MOVE X"0000C07F" TO TS-LOGITS-B (TS-I)
    END-PERFORM.

*> Fill every element with -inf (0xFF800000, written little-endian).
TS-FILL-NINF.
    PERFORM VARYING TS-I FROM 1 BY 1 UNTIL TS-I > 128256
        MOVE X"000080FF" TO TS-LOGITS-B (TS-I)
    END-PERFORM.

*> First half NaN, second half -inf: a vector with no finite element either way.
TS-FILL-MIXED.
    PERFORM VARYING TS-I FROM 1 BY 1 UNTIL TS-I > 128256
        IF TS-I <= 64128
            MOVE X"0000C07F" TO TS-LOGITS-B (TS-I)
        ELSE
            MOVE X"000080FF" TO TS-LOGITS-B (TS-I)
        END-IF
    END-PERFORM.
