*> cobol/blas.cob (program-id BLAS, data prefix BL-)
*> The only program allowed to call OpenBLAS. It wraps the two matrix
*> products the model needs (sgemv_, sgemm_) and reports the OpenBLAS
*> thread count, so no other COBOL program ever touches the BLAS calling
*> convention. Callers reach each operation by CALLing its ENTRY name:
*>   CALL "BL-GEMV"         USING BL-W-PTR BL-X BL-Y BL-N BL-K
*>   CALL "BL-GEMM"         USING BL-A-PTR BL-B-PTR BL-C-PTR BL-M BL-K BL-N
*>   CALL "BL-THREAD-COUNT" USING BL-THREADS
*> Every operation leaves 0 in RETURN-CODE on success and -1 on invalid
*> arguments, and leaves the caller's output untouched on failure.
*>
*> COBOL features used here that are not obvious:
*>  - ENTRY "name" USING ... declares an extra linkable symbol in this one
*>    program; it only becomes a real linker symbol because we build with
*>    -fstatic-call. Each ENTRY's USING items are LINKAGE records the
*>    caller's BY REFERENCE arguments are laid over.
*>  - SET ADDRESS OF <linkage item> TO <pointer> lays a COBOL record over a
*>    raw C address (here, over the W/A/B/C matrix pointers), giving no
*>    storage of its own, just a window onto the caller's bytes.
*>  - Fortran BLAS has no C prototype that cobc can see, so every argument
*>    is passed BY REFERENCE (a COMP-1 BY VALUE would be promoted to double
*>    and corrupt alpha/beta).
*>  - RETURNING OMITTED throws the Fortran routines' void return away, so it
*>    never lands in RETURN-CODE (which the caller reads as the result).
*>  - BL-ALPHA / BL-BETA are COMP-1 set with MOVE, not a VALUE clause, which
*>    GnuCOBOL does not allow on COMP-1.
*>  - BL-TRANS-T "T" and BL-TRANS-N "N" are the Fortran transpose flags that
*>    make a row-major matrix read correctly as its column-major transpose.
*>  - The BL- prefix keeps data names clear of reserved words (SIZE, OFF,
*>    VALUE, ADDRESS).
IDENTIFICATION DIVISION.
PROGRAM-ID. BLAS.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> Fortran-side scalar arguments, all BY REFERENCE at the CALL.
01 BL-TRANS-T          PIC X VALUE "T".
01 BL-TRANS-N          PIC X VALUE "N".
01 BL-ALPHA            COMP-1.
01 BL-BETA             COMP-1.
01 BL-INC1             BINARY-LONG VALUE 1.
*> Largest accepted dimension (the model's vocab size); every dimension
*> must be in 1 .. BL-MAX-DIM.
01 BL-MAX-DIM          BINARY-LONG VALUE 128256.
*> Thread count received from OpenBLAS; copied to the caller only after the
*> >= 1 check passes, so a bad count leaves the caller's item untouched.
01 BL-WS-THREADS       BINARY-LONG.
*> Scratch pointer for null-checking a BY REFERENCE group or pointer
*> argument. BL-ADDR-BITS overlays its full 64 bits as an integer so the
*> null test compares the whole width; GnuCOBOL 3.1.2's `= NULL` narrows
*> to the low 32 bits, which can misjudge a 4 GiB-aligned address.
01 BL-ADDR-CHK         USAGE POINTER.
01 BL-ADDR-BITS        REDEFINES BL-ADDR-CHK BINARY-DOUBLE UNSIGNED.

LINKAGE SECTION.
*> ---- GEMV_Operation parameters -------------------------------------
01 BL-W-PTR            USAGE POINTER.
01 BL-X.
   05 BL-X-EL          COMP-1 OCCURS 1 TIMES.
01 BL-Y.
   05 BL-Y-EL          COMP-1 OCCURS 1 TIMES.
01 BL-N                BINARY-LONG.
01 BL-K                BINARY-LONG.
*> Record laid over the W pointer so OpenBLAS receives the matrix address.
01 BL-W-MAT.
   05 BL-W-EL          COMP-1 OCCURS 1 TIMES.
*> ---- GEMM_Operation parameters -------------------------------------
01 BL-A-PTR            USAGE POINTER.
01 BL-B-PTR            USAGE POINTER.
01 BL-C-PTR            USAGE POINTER.
01 BL-M                BINARY-LONG.
*> Records laid over the A/B/C pointers.
01 BL-A-MAT.
   05 BL-A-EL          COMP-1 OCCURS 1 TIMES.
01 BL-B-MAT.
   05 BL-B-EL          COMP-1 OCCURS 1 TIMES.
01 BL-C-MAT.
   05 BL-C-EL          COMP-1 OCCURS 1 TIMES.
*> ---- Thread_Count_Operation parameter ------------------------------
01 BL-THREADS          BINARY-LONG.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. CALLs arrive at the ENTRY points
*> below, so if the program itself is ever CALLed by its program-id it
*> simply returns.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- BL-GEMV: y = W x, W row-major n x k ---------------------------
ENTRY "BL-GEMV" USING BL-W-PTR BL-X BL-Y BL-N BL-K.
    *> Validate the dimensions and the three operand addresses first; on
    *> any failure return -1 with y untouched and make no BLAS call.
    IF BL-N < 1 OR BL-N > BL-MAX-DIM
       OR BL-K < 1 OR BL-K > BL-MAX-DIM
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Full-width null tests; the 32-bit `= NULL` compare could misfire.
    SET BL-ADDR-CHK TO BL-W-PTR
    IF BL-ADDR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET BL-ADDR-CHK TO ADDRESS OF BL-X
    IF BL-ADDR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET BL-ADDR-CHK TO ADDRESS OF BL-Y
    IF BL-ADDR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Lay the matrix record over the W address so BLAS gets the data.
    SET ADDRESS OF BL-W-MAT TO BL-W-PTR
    MOVE 1 TO BL-ALPHA
    MOVE 0 TO BL-BETA
    *> Row-major n x k matrix W is bit-for-bit a column-major k x n matrix,
    *> so y = W x is sgemv_('T', M=k, N=n, lda=k). Every argument BY
    *> REFERENCE; RETURNING OMITTED discards the void return.
    CALL "sgemv_" USING BY REFERENCE BL-TRANS-T
                        BL-K BL-N
                        BL-ALPHA
                        BL-W-MAT BL-K
                        BL-X BL-INC1
                        BL-BETA
                        BL-Y BL-INC1
                  RETURNING OMITTED
    END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- BL-GEMM: C = A B, all row-major -------------------------------
ENTRY "BL-GEMM" USING BL-A-PTR BL-B-PTR BL-C-PTR BL-M BL-K BL-N.
    IF BL-M < 1 OR BL-M > BL-MAX-DIM
       OR BL-K < 1 OR BL-K > BL-MAX-DIM
       OR BL-N < 1 OR BL-N > BL-MAX-DIM
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Full-width null tests; the 32-bit `= NULL` compare could misfire.
    SET BL-ADDR-CHK TO BL-A-PTR
    IF BL-ADDR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET BL-ADDR-CHK TO BL-B-PTR
    IF BL-ADDR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET BL-ADDR-CHK TO BL-C-PTR
    IF BL-ADDR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET ADDRESS OF BL-A-MAT TO BL-A-PTR
    SET ADDRESS OF BL-B-MAT TO BL-B-PTR
    SET ADDRESS OF BL-C-MAT TO BL-C-PTR
    MOVE 1 TO BL-ALPHA
    MOVE 0 TO BL-BETA
    *> Row-major C = A B is the same memory as column-major Ct = Bt At, so
    *> ask Fortran for 'N','N' with M=n, N=m, K=k, B first (ldb=n), A second
    *> (lda=k), C (ldc=n). Every argument BY REFERENCE; RETURNING OMITTED.
    CALL "sgemm_" USING BY REFERENCE BL-TRANS-N BL-TRANS-N
                        BL-N BL-M BL-K
                        BL-ALPHA
                        BL-B-MAT BL-N
                        BL-A-MAT BL-K
                        BL-BETA
                        BL-C-MAT BL-N
                  RETURNING OMITTED
    END-CALL
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- BL-THREAD-COUNT: OpenBLAS thread count ------------------------
ENTRY "BL-THREAD-COUNT" USING BL-THREADS.
    *> openblas_get_num_threads returns a C int, which is safe to read
    *> (a float return would land in the wrong register). Receive it into
    *> a working-storage item so the caller's item is only written once the
    *> >= 1 check passes.
    CALL "openblas_get_num_threads" RETURNING BL-WS-THREADS
    END-CALL
    IF BL-WS-THREADS < 1
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE BL-WS-THREADS TO BL-THREADS
    MOVE 0 TO RETURN-CODE
    GOBACK.
