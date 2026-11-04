*> M2 BLAS gate driver.
*> tests/cobol/test-blas.cob -> build/test-blas  (M2, Requirements 1,2,3,8,9)
*> Gate driver for the BLAS wrapper (cobol/blas.cob). It runs a fixed list
*> of cases through the BL-GEMV, BL-GEMM and BL-THREAD-COUNT entries. Each
*> case prints nothing on success and one "MISMATCH ..." line on failure.
*> At the end it prints "BLAS TESTS: all passed" and MOVEs 0 to RETURN-CODE
*> only when no case failed, else it STOP RUNs with a non-zero RETURN-CODE
*> and omits the success line.
*>
*> The make target runs this binary twice: once with OPENBLAS_NUM_THREADS=1
*> and once with =4. The thread-invariance case uses that: the =1 run writes
*> its 2048-element y vector to a temp file, the =4 run reads it back and
*> fails if any byte differs. A tiny matrix would not make OpenBLAS spawn
*> threads, so that case uses a real 2048 x 2048 matrix; one such GEMV is
*> sub-second.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - MOVE of a numeric literal into a COMP-1 item at run time: GnuCOBOL does
*>    not allow a VALUE clause on COMP-1, so every float input/expected value
*>    is set with MOVE in a setup paragraph, as the M1 toolchain test did.
*>  - ACCEPT ... FROM ENVIRONMENT "NAME" reads an environment variable into a
*>    PIC X item (here OPENBLAS_NUM_THREADS); FUNCTION NUMVAL turns it into a
*>    number, and an unset variable leaves spaces -> NUMVAL 0.
*>  - A flat sequential file written by one process run and read by the next
*>    carries the 2048 raw COMP-1 bytes between the =1 and =4 runs so they can
*>    be compared across separate processes (ORGANIZATION SEQUENTIAL, one
*>    fixed 8192-byte record).
*>  - Comparing two COBOL group items (TB-... NOT = TB-...-SAVE) is a byte-for
*>    -byte alphanumeric comparison, which is how "every output byte is
*>    unchanged" is checked on the invalid-argument cases.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's process exit
*>    status 0 (STOP RUN uses RETURN-CODE as the exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-BLAS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT TB-TFILE ASSIGN TO TB-TPATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS TB-FS.

DATA DIVISION.
FILE SECTION.
*> One fixed record of 2048 COMP-1 = 8192 raw bytes; the thread-invariance
*> baseline. Written whole by the =1 run, read whole by the =4 run.
FD TB-TFILE.
01 TB-TREC.
   05 TB-TREC-EL       COMP-1 OCCURS 2048 TIMES.

WORKING-STORAGE SECTION.
*> ---- thread-invariance temp file -----------------------------------
01 TB-TPATH            PIC X(40) VALUE "build/test-blas-thread-y.bin".
01 TB-FS               PIC XX.

*> ---- failure counter and display scratch ---------------------------
01 TB-FAILS            BINARY-LONG VALUE 0.
01 TB-DIFF             COMP-2.
01 TB-I                BINARY-LONG.
01 TB-IDX-ED           PIC Z9.
01 TB-EXP-ED           PIC -(6)9.9(6).
01 TB-ACT-ED           PIC -(6)9.9(6).
01 TB-N-ED             PIC -(9)9.

*> ---- Case 1: GEMV exact. W row-major 3 x 4, x length 4, y length 3.
*>   W = [1 2 3 4; 5 6 7 8; 9 10 11 12], x = [1,-1,0.5,2]
*>   y = [8.5, 18.5, 28.5], all exact dyadic rationals in float32.
01 TB-W1.
   05 TB-W1-EL         COMP-1 OCCURS 12 TIMES.
01 TB-X1.
   05 TB-X1-EL         COMP-1 OCCURS 4 TIMES.
01 TB-Y1.
   05 TB-Y1-EL         COMP-1 OCCURS 3 TIMES.
01 TB-EXP1.
   05 TB-EXP1-EL       COMP-1 OCCURS 3 TIMES.
01 TB-W1PTR            USAGE POINTER.
01 TB-N1               BINARY-LONG.
01 TB-K1               BINARY-LONG.

*> ---- Case 2: GEMV transpose-sensitive. W = [1 5; 3 4], x = [1,1].
*>   y = W x = [6, 7]; reading W as its transpose gives [4, 9], so a wrong
*>   transpose flag moves each y[i] by >= 1.0, far outside the 1e-5 band.
01 TB-W2.
   05 TB-W2-EL         COMP-1 OCCURS 4 TIMES.
01 TB-X2.
   05 TB-X2-EL         COMP-1 OCCURS 2 TIMES.
01 TB-Y2.
   05 TB-Y2-EL         COMP-1 OCCURS 2 TIMES.
01 TB-EXP2.
   05 TB-EXP2-EL       COMP-1 OCCURS 2 TIMES.
01 TB-W2PTR            USAGE POINTER.
01 TB-N2               BINARY-LONG.
01 TB-K2               BINARY-LONG.

*> ---- Case 3: GEMM shape-sensitive. m=2, k=3, n=4 (pairwise different).
*>   A = [1 2 3; 4 5 6], B = [1 0 2 1; 0 1 1 2; 1 1 0 1]
*>   C = A B = [4 5 4 8; 10 11 13 20]; transposing A or B moves some C[i,j]
*>   by >= 1.0, so a wrong flag or dimension fails loudly.
01 TB-A3.
   05 TB-A3-EL         COMP-1 OCCURS 6 TIMES.
01 TB-B3.
   05 TB-B3-EL         COMP-1 OCCURS 12 TIMES.
01 TB-C3.
   05 TB-C3-EL         COMP-1 OCCURS 8 TIMES.
01 TB-EXP3.
   05 TB-EXP3-EL       COMP-1 OCCURS 8 TIMES.
01 TB-A3PTR            USAGE POINTER.
01 TB-B3PTR            USAGE POINTER.
01 TB-C3PTR            USAGE POINTER.
01 TB-GM               BINARY-LONG.
01 TB-GK               BINARY-LONG.
01 TB-GN               BINARY-LONG.

*> ---- Invalid-argument cases. Sentinel-filled outputs that must not move.
01 TB-YINV.
   05 TB-YINV-EL       COMP-1 OCCURS 3 TIMES.
01 TB-YINV-SAVE        PIC X(12).
01 TB-CINV.
   05 TB-CINV-EL       COMP-1 OCCURS 8 TIMES.
01 TB-CINV-SAVE        PIC X(32).
01 TB-CINVPTR          USAGE POINTER.
01 TB-NULLP            USAGE POINTER.

*> ---- Thread-count case. ---------------------------------------------
01 TB-ENV-STR          PIC X(16).
01 TB-ENV-NUM          BINARY-LONG.
01 TB-THREADS-OUT      BINARY-LONG.

*> ---- Thread-invariance case. 2048 x 2048 matrix, length-2048 vectors.
01 TB-WBIG.
   05 TB-WBIG-EL       COMP-1 OCCURS 4194304 TIMES.
01 TB-XBIG.
   05 TB-XBIG-EL       COMP-1 OCCURS 2048 TIMES.
01 TB-YBIG.
   05 TB-YBIG-EL       COMP-1 OCCURS 2048 TIMES.
01 TB-WBIGPTR          USAGE POINTER.
01 TB-BN               BINARY-LONG.
01 TB-BK               BINARY-LONG.
01 TB-P                BINARY-LONG.
01 TB-CYC              BINARY-LONG.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TB-FAILS
    PERFORM CASE-GEMV-EXACT
    PERFORM CASE-GEMV-TRANSPOSE
    PERFORM CASE-GEMM-SHAPE
    PERFORM CASE-GEMV-INVALID
    PERFORM CASE-GEMM-INVALID
    PERFORM CASE-THREAD-COUNT
    PERFORM CASE-THREAD-INVARIANCE
    IF TB-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "BLAS TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- Case 1: GEMV exact --------------------------------------------
CASE-GEMV-EXACT.
    MOVE 1  TO TB-W1-EL(1)   MOVE 2  TO TB-W1-EL(2)
    MOVE 3  TO TB-W1-EL(3)   MOVE 4  TO TB-W1-EL(4)
    MOVE 5  TO TB-W1-EL(5)   MOVE 6  TO TB-W1-EL(6)
    MOVE 7  TO TB-W1-EL(7)   MOVE 8  TO TB-W1-EL(8)
    MOVE 9  TO TB-W1-EL(9)   MOVE 10 TO TB-W1-EL(10)
    MOVE 11 TO TB-W1-EL(11)  MOVE 12 TO TB-W1-EL(12)
    MOVE 1   TO TB-X1-EL(1)  MOVE -1 TO TB-X1-EL(2)
    MOVE 0.5 TO TB-X1-EL(3)  MOVE 2  TO TB-X1-EL(4)
    MOVE 8.5  TO TB-EXP1-EL(1)
    MOVE 18.5 TO TB-EXP1-EL(2)
    MOVE 28.5 TO TB-EXP1-EL(3)
    SET TB-W1PTR TO ADDRESS OF TB-W1
    MOVE 3 TO TB-N1
    MOVE 4 TO TB-K1
    CALL "BL-GEMV" USING TB-W1PTR TB-X1 TB-Y1 TB-N1 TB-K1
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemv-exact: BL-GEMV returned " RETURN-CODE
    ELSE
        PERFORM VARYING TB-I FROM 1 BY 1 UNTIL TB-I > 3
            COMPUTE TB-DIFF =
                FUNCTION ABS(TB-Y1-EL(TB-I) - TB-EXP1-EL(TB-I))
            IF TB-DIFF > 0.00001
                ADD 1 TO TB-FAILS
                MOVE TB-I TO TB-IDX-ED
                MOVE TB-EXP1-EL(TB-I) TO TB-EXP-ED
                MOVE TB-Y1-EL(TB-I) TO TB-ACT-ED
                DISPLAY "MISMATCH gemv-exact y(" FUNCTION TRIM(TB-IDX-ED)
                        ") expected " FUNCTION TRIM(TB-EXP-ED)
                        " actual " FUNCTION TRIM(TB-ACT-ED)
            END-IF
        END-PERFORM
    END-IF.

*> ---- Case 2: GEMV transpose-sensitive ------------------------------
CASE-GEMV-TRANSPOSE.
    MOVE 1 TO TB-W2-EL(1)  MOVE 5 TO TB-W2-EL(2)
    MOVE 3 TO TB-W2-EL(3)  MOVE 4 TO TB-W2-EL(4)
    MOVE 1 TO TB-X2-EL(1)  MOVE 1 TO TB-X2-EL(2)
    MOVE 6 TO TB-EXP2-EL(1)
    MOVE 7 TO TB-EXP2-EL(2)
    SET TB-W2PTR TO ADDRESS OF TB-W2
    MOVE 2 TO TB-N2
    MOVE 2 TO TB-K2
    CALL "BL-GEMV" USING TB-W2PTR TB-X2 TB-Y2 TB-N2 TB-K2
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemv-transpose: BL-GEMV returned " RETURN-CODE
    ELSE
        PERFORM VARYING TB-I FROM 1 BY 1 UNTIL TB-I > 2
            COMPUTE TB-DIFF =
                FUNCTION ABS(TB-Y2-EL(TB-I) - TB-EXP2-EL(TB-I))
            IF TB-DIFF > 0.00001
                ADD 1 TO TB-FAILS
                MOVE TB-I TO TB-IDX-ED
                MOVE TB-EXP2-EL(TB-I) TO TB-EXP-ED
                MOVE TB-Y2-EL(TB-I) TO TB-ACT-ED
                DISPLAY "MISMATCH gemv-transpose y(" FUNCTION TRIM(TB-IDX-ED)
                        ") expected " FUNCTION TRIM(TB-EXP-ED)
                        " actual " FUNCTION TRIM(TB-ACT-ED)
            END-IF
        END-PERFORM
    END-IF.

*> ---- Case 3: GEMM shape-sensitive ----------------------------------
CASE-GEMM-SHAPE.
    MOVE 1 TO TB-A3-EL(1)  MOVE 2 TO TB-A3-EL(2)  MOVE 3 TO TB-A3-EL(3)
    MOVE 4 TO TB-A3-EL(4)  MOVE 5 TO TB-A3-EL(5)  MOVE 6 TO TB-A3-EL(6)
    MOVE 1 TO TB-B3-EL(1)  MOVE 0 TO TB-B3-EL(2)
    MOVE 2 TO TB-B3-EL(3)  MOVE 1 TO TB-B3-EL(4)
    MOVE 0 TO TB-B3-EL(5)  MOVE 1 TO TB-B3-EL(6)
    MOVE 1 TO TB-B3-EL(7)  MOVE 2 TO TB-B3-EL(8)
    MOVE 1 TO TB-B3-EL(9)  MOVE 1 TO TB-B3-EL(10)
    MOVE 0 TO TB-B3-EL(11) MOVE 1 TO TB-B3-EL(12)
    MOVE 4  TO TB-EXP3-EL(1)  MOVE 5  TO TB-EXP3-EL(2)
    MOVE 4  TO TB-EXP3-EL(3)  MOVE 8  TO TB-EXP3-EL(4)
    MOVE 10 TO TB-EXP3-EL(5)  MOVE 11 TO TB-EXP3-EL(6)
    MOVE 13 TO TB-EXP3-EL(7)  MOVE 20 TO TB-EXP3-EL(8)
    SET TB-A3PTR TO ADDRESS OF TB-A3
    SET TB-B3PTR TO ADDRESS OF TB-B3
    SET TB-C3PTR TO ADDRESS OF TB-C3
    MOVE 2 TO TB-GM
    MOVE 3 TO TB-GK
    MOVE 4 TO TB-GN
    CALL "BL-GEMM" USING TB-A3PTR TB-B3PTR TB-C3PTR TB-GM TB-GK TB-GN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemm-shape: BL-GEMM returned " RETURN-CODE
    ELSE
        PERFORM VARYING TB-I FROM 1 BY 1 UNTIL TB-I > 8
            COMPUTE TB-DIFF =
                FUNCTION ABS(TB-C3-EL(TB-I) - TB-EXP3-EL(TB-I))
            IF TB-DIFF > 0.00001
                ADD 1 TO TB-FAILS
                MOVE TB-I TO TB-IDX-ED
                MOVE TB-EXP3-EL(TB-I) TO TB-EXP-ED
                MOVE TB-C3-EL(TB-I) TO TB-ACT-ED
                DISPLAY "MISMATCH gemm-shape c(" FUNCTION TRIM(TB-IDX-ED)
                        ") expected " FUNCTION TRIM(TB-EXP-ED)
                        " actual " FUNCTION TRIM(TB-ACT-ED)
            END-IF
        END-PERFORM
    END-IF.

*> ---- Invalid-argument cases for BL-GEMV ----------------------------
CASE-GEMV-INVALID.
    *> Fill y with a sentinel and keep a byte copy to compare against.
    PERFORM VARYING TB-I FROM 1 BY 1 UNTIL TB-I > 3
        MOVE -999.5 TO TB-YINV-EL(TB-I)
    END-PERFORM
    MOVE TB-YINV TO TB-YINV-SAVE
    *> (a) out-of-range n (0): valid pointer and k, invalid size.
    SET TB-W1PTR TO ADDRESS OF TB-W1
    MOVE 0 TO TB-N1
    MOVE 4 TO TB-K1
    CALL "BL-GEMV" USING TB-W1PTR TB-X1 TB-YINV TB-N1 TB-K1
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemv-invalid(n=0): expected rc -1 got "
                RETURN-CODE
    END-IF
    IF TB-YINV NOT = TB-YINV-SAVE
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemv-invalid(n=0): output buffer was modified"
    END-IF
    *> (b) null W pointer with valid sizes.
    SET TB-NULLP TO NULL
    MOVE 3 TO TB-N1
    MOVE 4 TO TB-K1
    CALL "BL-GEMV" USING TB-NULLP TB-X1 TB-YINV TB-N1 TB-K1
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemv-invalid(null): expected rc -1 got "
                RETURN-CODE
    END-IF
    IF TB-YINV NOT = TB-YINV-SAVE
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemv-invalid(null): output buffer was modified"
    END-IF.

*> ---- Invalid-argument cases for BL-GEMM ----------------------------
CASE-GEMM-INVALID.
    PERFORM VARYING TB-I FROM 1 BY 1 UNTIL TB-I > 8
        MOVE -999.5 TO TB-CINV-EL(TB-I)
    END-PERFORM
    MOVE TB-CINV TO TB-CINV-SAVE
    SET TB-A3PTR   TO ADDRESS OF TB-A3
    SET TB-B3PTR   TO ADDRESS OF TB-B3
    SET TB-CINVPTR TO ADDRESS OF TB-CINV
    *> (a) out-of-range m (0): valid pointers, invalid size.
    MOVE 0 TO TB-GM
    MOVE 3 TO TB-GK
    MOVE 4 TO TB-GN
    CALL "BL-GEMM" USING TB-A3PTR TB-B3PTR TB-CINVPTR TB-GM TB-GK TB-GN
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemm-invalid(m=0): expected rc -1 got "
                RETURN-CODE
    END-IF
    IF TB-CINV NOT = TB-CINV-SAVE
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemm-invalid(m=0): output buffer was modified"
    END-IF
    *> (b) null A pointer with valid sizes.
    SET TB-NULLP TO NULL
    MOVE 2 TO TB-GM
    CALL "BL-GEMM" USING TB-NULLP TB-B3PTR TB-CINVPTR TB-GM TB-GK TB-GN
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemm-invalid(null): expected rc -1 got "
                RETURN-CODE
    END-IF
    IF TB-CINV NOT = TB-CINV-SAVE
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH gemm-invalid(null): output buffer was modified"
    END-IF.

*> ---- Thread-count case ---------------------------------------------
CASE-THREAD-COUNT.
    MOVE SPACES TO TB-ENV-STR
    ACCEPT TB-ENV-STR FROM ENVIRONMENT "OPENBLAS_NUM_THREADS"
    COMPUTE TB-ENV-NUM = FUNCTION NUMVAL(TB-ENV-STR)
    IF TB-ENV-NUM > 0
        MOVE 0 TO TB-THREADS-OUT
        CALL "BL-THREAD-COUNT" USING TB-THREADS-OUT
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TB-FAILS
            DISPLAY "MISMATCH thread-count: BL-THREAD-COUNT returned rc "
                    RETURN-CODE
        ELSE
            IF TB-THREADS-OUT NOT = TB-ENV-NUM
                ADD 1 TO TB-FAILS
                MOVE TB-ENV-NUM TO TB-N-ED
                DISPLAY "MISMATCH thread-count: OPENBLAS_NUM_THREADS="
                        FUNCTION TRIM(TB-N-ED) " but reported "
                        TB-THREADS-OUT
            END-IF
        END-IF
    END-IF.

*> ---- Thread-invariance case ----------------------------------------
*> Only the =1 and =4 runs participate: =1 computes and stores the baseline,
*> =4 recomputes and compares byte-for-byte. Any other value of the variable
*> (or an unset one) skips the case, since there is no cross-run partner.
CASE-THREAD-INVARIANCE.
    EVALUATE TB-ENV-NUM
        WHEN 1
            PERFORM COMPUTE-BIG-GEMV
            PERFORM WRITE-BASELINE
        WHEN 4
            PERFORM COMPUTE-BIG-GEMV
            PERFORM READ-COMPARE-BASELINE
        WHEN OTHER
            CONTINUE
    END-EVALUATE.

COMPUTE-BIG-GEMV.
    *> Deterministic, bounded, dyadic fill so the GEMV is well defined and
    *> cannot overflow float32; the exact values do not matter, only that the
    *> =1 and =4 runs feed BL-GEMV identical inputs.
    MOVE 0 TO TB-CYC
    PERFORM VARYING TB-P FROM 1 BY 1 UNTIL TB-P > 4194304
        COMPUTE TB-WBIG-EL(TB-P) = (TB-CYC - 3) * 0.25
        ADD 1 TO TB-CYC
        IF TB-CYC > 6
            MOVE 0 TO TB-CYC
        END-IF
    END-PERFORM
    MOVE 0 TO TB-CYC
    PERFORM VARYING TB-P FROM 1 BY 1 UNTIL TB-P > 2048
        COMPUTE TB-XBIG-EL(TB-P) = (TB-CYC - 2) * 0.5
        ADD 1 TO TB-CYC
        IF TB-CYC > 4
            MOVE 0 TO TB-CYC
        END-IF
    END-PERFORM
    SET TB-WBIGPTR TO ADDRESS OF TB-WBIG
    MOVE 2048 TO TB-BN
    MOVE 2048 TO TB-BK
    CALL "BL-GEMV" USING TB-WBIGPTR TB-XBIG TB-YBIG TB-BN TB-BK
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TB-FAILS
        DISPLAY "MISMATCH thread-invariance: BL-GEMV returned " RETURN-CODE
    END-IF.

WRITE-BASELINE.
    OPEN OUTPUT TB-TFILE
    IF TB-FS = "00"
        MOVE TB-YBIG TO TB-TREC
        WRITE TB-TREC
        END-WRITE
        CLOSE TB-TFILE
    END-IF.

READ-COMPARE-BASELINE.
    OPEN INPUT TB-TFILE
    IF TB-FS = "00"
        READ TB-TFILE
            AT END CONTINUE
        END-READ
        IF TB-TREC NOT = TB-YBIG
            ADD 1 TO TB-FAILS
            DISPLAY "MISMATCH thread-invariance: y bytes differ between "
                    "OPENBLAS_NUM_THREADS=1 and OPENBLAS_NUM_THREADS=4"
        END-IF
        CLOSE TB-TFILE
    END-IF.
