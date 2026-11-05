*> tests/cobol/test-query-projection.cob -> build/test-query-projection
*> M3 milestone gate (layer.0.wq projection within tolerance). Same pass/
*> fail discipline as the other drivers: nothing is printed on a passing
*> step, a "MISMATCH ..." line on a failing one; the driver prints
*> "QUERY-PROJECTION TESTS: all passed" and MOVEs 0 to RETURN-CODE only when
*> no step failed, otherwise it STOP RUNs with a non-zero RETURN-CODE and
*> omits the success line.
*>
*> ---- What it proves (Requirement 10) --------------------------------
*> It isolates the BLAS matrix-vector path (row-major W*x via the transpose
*> trick, COBOL COMP-1 <-> OpenBLAS sgemv_). It WL-LOADs the committed
*> Weight_File, obtains pointers and dims for tok_embeddings ([128256,2048])
*> and layer.0.wq ([2048,2048]), reads the raw 2048-element embedding row of
*> the first acceptance-prompt token (t = 128000 = <|begin_of_text|>)
*> straight through the loader's tok_embeddings pointer at byte offset
*> t*2048*4, computes q = WQ*x through BL-GEMV, and writes q as a
*> Raw_Float32_Dump. A Python step writes the dedicated raw-embedding
*> reference (tools/oracle.py --query-ref, numpy WQ @ E[128000] with NO
*> RMSNorm -- not the Oracle's wq Stage dump, whose input is
*> attn_norm(embedding)) and tools/compare_dump.py checks the dump against
*> it under allclose(rtol=1e-4, atol=2048*1e-6 = 0.002048). The tolerance is
*> stated here and is never widened; on a tolerance failure compare_dump
*> reports the largest absolute diff, the largest relative diff, and the
*> index, and exits non-zero (R10.2, R10.3, R10.4). On any load or lookup
*> failure the driver reports it and exits non-zero before projecting
*> (R10.1, R10.5).
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - W (layer.0.wq) is handed to BL-GEMV as the loader's USAGE POINTER
*>    straight into the wrapper's BL-W-PTR -- an address inside the mapped
*>    weight file, never a COBOL copy of the 16 MB matrix (the wrapper lays
*>    its matrix record over that address with SET ADDRESS OF).
*>  - A row-major W*x for W of shape [dim0, dim1] is passed as BL-N = dim0
*>    (rows/out), BL-K = dim1 (cols/in); the wrapper issues it as
*>    sgemv_('T', dim1, dim0, ...), the row-major = transposed column-major
*>    trick.
*>  - QP-OFFSET (the embedding row's byte offset t*2048*4 ~= 1.05e9) is a
*>    BINARY-DOUBLE UNSIGNED (u64) because the product exceeds a 32-bit range;
*>    SET ADDRESS OF QP-EMB UP BY QP-OFFSET advances a linkage window by that
*>    byte count to read the row directly from the mapping, no file re-read.
*>  - A group MOVE of QP-EMB (a COMP-1 OCCURS 2048 window over the mapping)
*>    into QP-X copies the 8192 raw bytes of the row into working storage.
*>  - QP-Y (COMP-1 OCCURS 2048) is REDEFINEd as QP-Y-BYTES PIC X(8192) and
*>    written in one WRITE, giving a headerless little-endian float32 file
*>    that np.fromfile(dtype="<f4") reads.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's process
*>    exit status 0 (STOP RUN uses RETURN-CODE as the exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-QUERY-PROJECTION.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT QP-DUMP-FILE ASSIGN TO QP-DUMP-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS QP-DUMP-FS.

DATA DIVISION.
FILE SECTION.
*> The Raw_Float32_Dump: 2048 float32 values = 8192 raw bytes, no prefix.
FD QP-DUMP-FILE
   RECORDING MODE IS F.
01 QP-DUMP-REC         PIC X(8192).

WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 QP-FAILS            BINARY-LONG VALUE 0.

*> ---- scratch --------------------------------------------------------
01 QP-SYS-RC           BINARY-LONG.
*> NUL-terminated path to the committed weight file, handed by address to
*> WL-LOAD (which forwards it to PF-MAP-FILE / open).
01 QP-PATHBUF          PIC X(256).
*> The first acceptance-prompt token (<|begin_of_text|>).
01 QP-TOKEN            BINARY-LONG VALUE 128000.
*> Byte offset of the embedding row = t * 2048 * 4; u64 because it ~= 1.05e9.
01 QP-OFFSET           BINARY-DOUBLE UNSIGNED.
01 QP-ROW-PTR          USAGE POINTER.

*> ---- the projection input and output vectors -----------------------
*> x: the raw embedding row copied out of the mapping; y: WQ*x from BL-GEMV.
01 QP-X.
   05 QP-X-EL          COMP-1 OCCURS 2048 TIMES.
01 QP-Y.
   05 QP-Y-EL          COMP-1 OCCURS 2048 TIMES.
01 QP-Y-BYTES REDEFINES QP-Y PIC X(8192).

01 QP-DUMP-PATH        PIC X(64) VALUE "build/qproj/dump.bin".
01 QP-DUMP-FS          PIC XX.

*> ---- caller-side argument records for the WEIGHT-LOADER entries -----
   COPY "weight-loader.cpy".
*> ---- caller-side argument records for the BLAS wrapper -------------
*> Provides BL-W-PTR (USAGE POINTER), BL-N and BL-K (BINARY-LONG). x and y
*> are the caller's own COMP-1 groups (QP-X/QP-Y), not described in the copy.
   COPY "blas.cpy".

LINKAGE SECTION.
*> A COMP-1 OCCURS 2048 window laid over the mapped embedding row so the row
*> is read directly from the weight file with no separate file read.
01 QP-EMB.
   05 QP-EMB-EL        COMP-1 OCCURS 2048 TIMES.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO QP-FAILS
    PERFORM QUERY-PROJECTION
    IF QP-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "QUERY-PROJECTION TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- The query projection (Requirement 10) -------------------------
QUERY-PROJECTION.
    CALL "SYSTEM" USING "mkdir -p build/qproj" RETURNING QP-SYS-RC
    END-CALL
    *> WL-LOAD the committed file (full structural validation, no payload).
    MOVE LOW-VALUES TO QP-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO QP-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF QP-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO QP-FAILS
        DISPLAY "MISMATCH query-projection: WL-LOAD of committed file "
                "failed, check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> tok_embeddings [128256, 2048]: keep its base pointer for the row read.
    MOVE "tok_embeddings" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO QP-FAILS
        DISPLAY "MISMATCH query-projection: lookup of 'tok_embeddings' "
                "failed, rc " RETURN-CODE
        PERFORM QP-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET QP-ROW-PTR TO WL-TENSOR-POINTER
    *> Read the 2048-element embedding row of token t at byte offset
    *> t*2048*4 straight through the loader's pointer, into QP-X.
    COMPUTE QP-OFFSET = QP-TOKEN * 2048 * 4
    SET QP-ROW-PTR UP BY QP-OFFSET
    SET ADDRESS OF QP-EMB TO QP-ROW-PTR
    MOVE QP-EMB TO QP-X
    *> layer.0.wq [2048, 2048]: W pointer and dims for the projection.
    MOVE "layer.0.wq" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO QP-FAILS
        DISPLAY "MISMATCH query-projection: lookup of 'layer.0.wq' "
                "failed, rc " RETURN-CODE
        PERFORM QP-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> q = WQ*x. W of shape [dim0, dim1] -> BL-N = dim0 (rows/out),
    *> BL-K = dim1 (cols/in); the wrapper issues sgemv_('T', dim1, dim0, ...).
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR QP-X QP-Y BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO QP-FAILS
        DISPLAY "MISMATCH query-projection: BL-GEMV returned " RETURN-CODE
        PERFORM QP-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> Write q (2048 COMP-1 = 8192 bytes) as a Raw_Float32_Dump, one WRITE.
    OPEN OUTPUT QP-DUMP-FILE
    IF QP-DUMP-FS NOT = "00"
        ADD 1 TO QP-FAILS
        DISPLAY "MISMATCH query-projection: cannot open " QP-DUMP-PATH
        PERFORM QP-UNLOAD
        EXIT PARAGRAPH
    END-IF
    WRITE QP-DUMP-REC FROM QP-Y-BYTES
    END-WRITE
    CLOSE QP-DUMP-FILE
    PERFORM QP-UNLOAD
    *> Write the dedicated raw-embedding reference (numpy WQ @ E[128000], no
    *> RMSNorm) and compare the dump against it under the Comparison_Tolerance
    *> allclose(rtol=1e-4, atol=2048*1e-6 = 0.002048), stated here and never
    *> widened. compare_dump reports the max abs/rel diff and the index and
    *> exits non-zero on a tolerance failure.
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.oracle "
      &  "--query-ref build/qproj/ref.npy >/dev/null "
      &  "&& .venv/bin/python -m tools.compare_dump "
      &  "build/qproj/dump.bin build/qproj/ref.npy "
      &  "--rtol 1e-4 --atol 0.002048"
         RETURNING QP-SYS-RC
    END-CALL
    IF QP-SYS-RC NOT = 0
        ADD 1 TO QP-FAILS
        DISPLAY "MISMATCH query-projection: dump differs from the "
                "WQ.E[128000] reference (compare_dump exit " QP-SYS-RC ")"
    END-IF.

*> ---- Release the mapping (idempotent, safe after any failure) ------
QP-UNLOAD.
    CALL "WL-UNMAP" END-CALL.
