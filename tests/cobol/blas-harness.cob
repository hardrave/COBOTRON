*> tests/cobol/blas-harness.cob -> build/blas-harness  (M2, task 7.1)
*> A thin driver that lets the Python property tests (tasks 7.2-7.8, 8.1,
*> 8.2) exercise the BLAS wrapper. It reads one generated case from a binary
*> input file, CALLs the matching BLAS wrapper ENTRY, and writes the outputs
*> and the Result_Code to a binary output file. It never calls a library
*> symbol: every CALL target is one of the uppercase wrapper entry names
*> ("BL-GEMV", "BL-GEMM", "BL-THREAD-COUNT"), so the FFI_Audit classifies
*> each as a permitted COBOL program-id.
*>
*> The two file paths come from the environment so the Python driver can put
*> them in a throwaway temp directory:
*>   COBOTRON_HARNESS_IN   binary input case  (read)
*>   COBOTRON_HARNESS_OUT  binary output      (written)
*>
*> Binary record layout (all fields native little-endian on x86-64, which is
*> how GnuCOBOL stores BINARY-LONG = i32 and COMP-1 = f32; the Python driver
*> packs the same bytes with struct "<"). Both records are fixed length, so
*> the files are raw bytes with no record prefix or newline and the driver
*> reads/writes them with struct directly.
*>
*> Input record (32 800 bytes = 8 x i32 header + 8192 x f32 data):
*>   op      i32   1 = GEMV, 2 = GEMM, 3 = THREAD-COUNT
*>   flags   i32   0 none; 1/2/3 pass NULL for the 1st/2nd/3rd matrix pointer
*>   m       i32   GEMM rows of A/C (GEMV: unused)
*>   k       i32   inner dimension (GEMV cols, GEMM cols of A / rows of B)
*>   n       i32   GEMV rows of W / GEMM cols of B/C
*>   acnt    i32   floats to load into the first  buffer (W for GEMV, A for GEMM)
*>   bcnt    i32   floats to load into the second buffer (x for GEMV, B for GEMM)
*>   outcnt  i32   floats to emit back (GEMV n, GEMM m*n)
*>   data    f32 x 8192  first-buffer floats then second-buffer floats
*>
*> Output record (16 396 bytes = 3 x i32 header + 4096 x f32 data):
*>   rc      i32   the wrapper's Result_Code (0 or -1)
*>   threads i32   BL-THREAD-COUNT result (0 for the matrix ops)
*>   cnt     i32   number of valid output floats (= outcnt)
*>   data    f32 x 4096  the output vector/matrix (GEMV y, GEMM C)
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) is raw
*>    bytes with no length prefix or newline, so Python and COBOL exchange the
*>    record byte-for-byte; LINE SEQUENTIAL would corrupt binary with newline
*>    translation and a V (variable) record would add a length prefix.
*>  - ACCEPT ... FROM ENVIRONMENT reads an environment variable into a PIC X
*>    item; the item named in ASSIGN TO holds the file path, so setting it
*>    before OPEN chooses the file at run time (same pattern as test-blas).
*>  - FD record fields of USAGE BINARY-LONG / COMP-1 are native little-endian
*>    on x86-64, matching Python struct "<i"/"<f"; a PIC 9 COMP field would be
*>    big-endian and must never be used for this.
*>  - SET ADDRESS OF a LINKAGE/working pointer item lets the harness hand the
*>    wrapper the address of its own matrix buffer, or NULL to exercise the
*>    wrapper's null-pointer rejection.
IDENTIFICATION DIVISION.
PROGRAM-ID. BLAS-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT BH-IN-FILE ASSIGN TO BH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS BH-IN-FS.
    SELECT BH-OUT-FILE ASSIGN TO BH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS BH-OUT-FS.

DATA DIVISION.
FILE SECTION.
FD BH-IN-FILE
   RECORDING MODE IS F.
01 BH-IN-REC.
   05 BH-IN-OP         BINARY-LONG.
   05 BH-IN-FLAGS      BINARY-LONG.
   05 BH-IN-M          BINARY-LONG.
   05 BH-IN-K          BINARY-LONG.
   05 BH-IN-N          BINARY-LONG.
   05 BH-IN-ACNT       BINARY-LONG.
   05 BH-IN-BCNT       BINARY-LONG.
   05 BH-IN-OUTCNT     BINARY-LONG.
   05 BH-IN-DATA-EL    COMP-1 OCCURS 8192 TIMES.

FD BH-OUT-FILE
   RECORDING MODE IS F.
01 BH-OUT-REC.
   05 BH-OUT-RC        BINARY-LONG.
   05 BH-OUT-THREADS   BINARY-LONG.
   05 BH-OUT-CNT       BINARY-LONG.
   05 BH-OUT-DATA-EL   COMP-1 OCCURS 4096 TIMES.

WORKING-STORAGE SECTION.
01 BH-IN-PATH          PIC X(256).
01 BH-OUT-PATH         PIC X(256).
01 BH-IN-FS            PIC XX.
01 BH-OUT-FS           PIC XX.
01 BH-I                BINARY-LONG.
01 BH-SRC              BINARY-LONG.
01 BH-SENTINEL         COMP-1.

*> Matrix buffers whose addresses are handed to the wrapper. Sized for the
*> property tests' largest case (dimensions up to 64, so up to 64 x 64).
01 BH-A.
   05 BH-A-EL          COMP-1 OCCURS 4096 TIMES.
01 BH-B.
   05 BH-B-EL          COMP-1 OCCURS 4096 TIMES.
01 BH-C.
   05 BH-C-EL          COMP-1 OCCURS 4096 TIMES.
01 BH-A-PTR            USAGE POINTER.
01 BH-B-PTR            USAGE POINTER.
01 BH-C-PTR            USAGE POINTER.
01 BH-THREADS          BINARY-LONG.

PROCEDURE DIVISION.
MAIN.
    ACCEPT BH-IN-PATH  FROM ENVIRONMENT "COBOTRON_HARNESS_IN"
    ACCEPT BH-OUT-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_OUT"
    *> Read the single input case.
    OPEN INPUT BH-IN-FILE
    IF BH-IN-FS NOT = "00"
        DISPLAY "blas-harness: cannot open input " BH-IN-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ BH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE BH-IN-FILE

    *> Clear the output record and load the two input buffers.
    INITIALIZE BH-OUT-REC
    MOVE -999.5 TO BH-SENTINEL
    PERFORM LOAD-BUFFERS

    EVALUATE BH-IN-OP
        WHEN 1 PERFORM DO-GEMV
        WHEN 2 PERFORM DO-GEMM
        WHEN 3 PERFORM DO-THREAD-COUNT
        WHEN OTHER
            DISPLAY "blas-harness: unknown op " BH-IN-OP
            MOVE 1 TO RETURN-CODE
            STOP RUN
    END-EVALUATE

    *> Write the single output record.
    OPEN OUTPUT BH-OUT-FILE
    IF BH-OUT-FS NOT = "00"
        DISPLAY "blas-harness: cannot open output " BH-OUT-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    WRITE BH-OUT-REC
    END-WRITE
    CLOSE BH-OUT-FILE
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- Load the first and second buffers from the flat data array -----
LOAD-BUFFERS.
    PERFORM VARYING BH-I FROM 1 BY 1 UNTIL BH-I > BH-IN-ACNT
        MOVE BH-IN-DATA-EL (BH-I) TO BH-A-EL (BH-I)
    END-PERFORM
    PERFORM VARYING BH-I FROM 1 BY 1 UNTIL BH-I > BH-IN-BCNT
        COMPUTE BH-SRC = BH-IN-ACNT + BH-I
        MOVE BH-IN-DATA-EL (BH-SRC) TO BH-B-EL (BH-I)
    END-PERFORM.

*> ---- GEMV: y = W x --------------------------------------------------
DO-GEMV.
    SET BH-A-PTR TO ADDRESS OF BH-A
    IF BH-IN-FLAGS = 1
        SET BH-A-PTR TO NULL
    END-IF
    *> Sentinel-fill y so a failed call leaves a detectable, unchanged buffer.
    PERFORM VARYING BH-I FROM 1 BY 1 UNTIL BH-I > BH-IN-OUTCNT
        MOVE BH-SENTINEL TO BH-C-EL (BH-I)
    END-PERFORM
    CALL "BL-GEMV" USING BH-A-PTR BH-B BH-C BH-IN-N BH-IN-K
    END-CALL
    MOVE RETURN-CODE TO BH-OUT-RC
    PERFORM EMIT-C.

*> ---- GEMM: C = A B --------------------------------------------------
DO-GEMM.
    SET BH-A-PTR TO ADDRESS OF BH-A
    SET BH-B-PTR TO ADDRESS OF BH-B
    SET BH-C-PTR TO ADDRESS OF BH-C
    IF BH-IN-FLAGS = 1
        SET BH-A-PTR TO NULL
    END-IF
    IF BH-IN-FLAGS = 2
        SET BH-B-PTR TO NULL
    END-IF
    IF BH-IN-FLAGS = 3
        SET BH-C-PTR TO NULL
    END-IF
    PERFORM VARYING BH-I FROM 1 BY 1 UNTIL BH-I > BH-IN-OUTCNT
        MOVE BH-SENTINEL TO BH-C-EL (BH-I)
    END-PERFORM
    CALL "BL-GEMM" USING BH-A-PTR BH-B-PTR BH-C-PTR
                         BH-IN-M BH-IN-K BH-IN-N
    END-CALL
    MOVE RETURN-CODE TO BH-OUT-RC
    PERFORM EMIT-C.

*> ---- THREAD-COUNT ---------------------------------------------------
DO-THREAD-COUNT.
    MOVE 0 TO BH-THREADS
    CALL "BL-THREAD-COUNT" USING BH-THREADS
    END-CALL
    MOVE RETURN-CODE TO BH-OUT-RC
    MOVE BH-THREADS TO BH-OUT-THREADS
    MOVE 0 TO BH-OUT-CNT.

*> ---- Copy the result buffer to the output record --------------------
EMIT-C.
    MOVE BH-IN-OUTCNT TO BH-OUT-CNT
    PERFORM VARYING BH-I FROM 1 BY 1 UNTIL BH-I > BH-IN-OUTCNT
        MOVE BH-C-EL (BH-I) TO BH-OUT-DATA-EL (BH-I)
    END-PERFORM.
