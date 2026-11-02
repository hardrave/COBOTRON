*> Toolchain smoke test (M1, Requirement 2).
*> Proves that cobc compiles free-format COBOL and links OpenBLAS with
*> -fstatic-call by computing y = alpha * A * x + beta * y with sgemv_.
*> Build and run: make toolchain-check.
*>
*> This file calls OpenBLAS directly. It is the one exception to "all
*> OpenBLAS calls live in cobol/blas.cob": that wrapper arrives in M2, and
*> this test checks the toolchain itself.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-TOOLCHAIN.
DATA DIVISION.
WORKING-STORAGE SECTION.
*> COMP-1 is a native 4-byte IEEE float (C float).
*> A is row-major with M = 3 rows and K = 4 columns:
*>   [ 1  2  3  4 ]
*>   [ 5  6  7  8 ]
*>   [ 9 10 11 12 ]
*> x = [1, -1, 0.5, 2], y0 = [1, -3, 0.25], alpha = 0.5, beta = -2.
*> Every value is a small dyadic rational, so all products and partial
*> sums are exact in float32 whatever order OpenBLAS uses.
*> Expected y = [2.25, 15.25, 13.75].
01 TT-A.
   05 TT-A-EL           COMP-1 OCCURS 12 TIMES.
01 TT-X.
   05 TT-X-EL           COMP-1 OCCURS 4 TIMES.
01 TT-Y.
   05 TT-Y-EL           COMP-1 OCCURS 3 TIMES.
01 TT-EXP.
   05 TT-EXP-EL         COMP-1 OCCURS 3 TIMES.
01 TT-ALPHA             COMP-1.
01 TT-BETA              COMP-1.
*> BINARY-LONG is a native-endian 4-byte signed int (C int). A plain
*> PIC 9 COMP field is big-endian in GnuCOBOL and must not go to C.
*> Fortran is column-major: the row-major 3x4 A is a column-major 4x3
*> matrix with leading dimension 4, and y = A x is sgemv_('T', 4, 3).
01 TT-TRANS-T           PIC X VALUE "T".
01 TT-ROWS-CM           BINARY-LONG VALUE 4.
01 TT-COLS-CM           BINARY-LONG VALUE 3.
01 TT-LDA               BINARY-LONG VALUE 4.
01 TT-INCX              BINARY-LONG VALUE 1.
01 TT-INCY              BINARY-LONG VALUE 1.
01 TT-I                 BINARY-LONG.
01 TT-FAILS             BINARY-LONG VALUE 0.
*> Edited pictures: moving a number in formats it for DISPLAY.
01 TT-IDX-ED            PIC Z9.
01 TT-EXP-ED            PIC -(6)9.9(6).
01 TT-ACT-ED            PIC -(6)9.9(6).
PROCEDURE DIVISION.
MAIN.
    PERFORM SET-INPUTS
    *> Fortran interface: every argument BY REFERENCE, scalars included.
    *> RETURNING OMITTED discards the (void) return value so it does not
    *> land in RETURN-CODE, which STOP RUN uses as the exit status.
    CALL "sgemv_" USING BY REFERENCE TT-TRANS-T TT-ROWS-CM TT-COLS-CM
                        TT-ALPHA TT-A TT-LDA TT-X TT-INCX
                        TT-BETA TT-Y TT-INCY
                  RETURNING OMITTED
    END-CALL
    PERFORM VARYING TT-I FROM 1 BY 1 UNTIL TT-I > 3
        IF TT-Y-EL(TT-I) NOT = TT-EXP-EL(TT-I)
            ADD 1 TO TT-FAILS
            MOVE TT-I TO TT-IDX-ED
            MOVE TT-EXP-EL(TT-I) TO TT-EXP-ED
            MOVE TT-Y-EL(TT-I) TO TT-ACT-ED
            DISPLAY "MISMATCH y(" FUNCTION TRIM(TT-IDX-ED) ") expected "
                    FUNCTION TRIM(TT-EXP-ED) " actual "
                    FUNCTION TRIM(TT-ACT-ED)
        END-IF
    END-PERFORM
    IF TT-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "TOOLCHAIN TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.
SET-INPUTS.
    *> Values are moved at run time rather than set with VALUE clauses
    *> on COMP-1 items, as the spike did.
    MOVE 1  TO TT-A-EL(1)   MOVE 2  TO TT-A-EL(2)
    MOVE 3  TO TT-A-EL(3)   MOVE 4  TO TT-A-EL(4)
    MOVE 5  TO TT-A-EL(5)   MOVE 6  TO TT-A-EL(6)
    MOVE 7  TO TT-A-EL(7)   MOVE 8  TO TT-A-EL(8)
    MOVE 9  TO TT-A-EL(9)   MOVE 10 TO TT-A-EL(10)
    MOVE 11 TO TT-A-EL(11)  MOVE 12 TO TT-A-EL(12)
    MOVE 1   TO TT-X-EL(1)  MOVE -1 TO TT-X-EL(2)
    MOVE 0.5 TO TT-X-EL(3)  MOVE 2  TO TT-X-EL(4)
    MOVE 1    TO TT-Y-EL(1)
    MOVE -3   TO TT-Y-EL(2)
    MOVE 0.25 TO TT-Y-EL(3)
    MOVE 0.5  TO TT-ALPHA
    MOVE -2   TO TT-BETA
    MOVE 2.25  TO TT-EXP-EL(1)
    MOVE 15.25 TO TT-EXP-EL(2)
    MOVE 13.75 TO TT-EXP-EL(3).
