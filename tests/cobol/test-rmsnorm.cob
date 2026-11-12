*> tests/cobol/test-rmsnorm.cob -> build/test-rmsnorm
*> M5 RMSNorm per-operator gate (Requirement 1.5, 10.1-10.3). Same pass/fail
*> discipline as the M3 test-query-projection driver: nothing is printed on a
*> passing step, a "MISMATCH ..." line on a failing one; the driver prints
*> "RMSNORM TESTS: all passed" and MOVEs 0 to RETURN-CODE only when no step
*> failed, otherwise it STOP RUNs with a non-zero RETURN-CODE and omits the
*> success line.
*>
*> ---- What it proves -------------------------------------------------
*> It WL-LOADs the committed Weight_File, reads the raw 2048-element
*> embedding row of the first acceptance-prompt token (t = 128000 =
*> <|begin_of_text|>) straight through the loader's tok_embeddings pointer at
*> byte offset t*2048*4, reads the layer.0.attn_norm weight row through its
*> loader pointer, obtains the RMSNorm epsilon from WL-HEADER-SCALARS, calls
*> RN-NORM to normalize the embedding by the weight, and writes the 2048-
*> element result as a Raw_Float32_Dump. A Python step writes the dedicated
*> reference (tools/oracle.py --rmsnorm-ref = rms_norm(E[128000],
*> layer.0.attn_norm), which is exactly the Oracle's attn_norm Stage row 0
*> for a one-token prompt of that id) and tools/compare_dump.py checks the
*> dump against it under the attn_norm Comparison_Tolerance
*> allclose(rtol=1e-4, atol=1e-5), recorded in docs/testing.md and never
*> widened. On a tolerance failure compare_dump reports the largest abs/rel
*> diff and the index and exits non-zero (R10.3). On any load or lookup
*> failure the driver reports it and exits non-zero before normalizing.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - RM-OFFSET (the embedding row's byte offset t*2048*4 ~= 1.05e9) is a
*>    BINARY-DOUBLE UNSIGNED (u64) because the product exceeds a 32-bit range;
*>    SET ADDRESS OF RM-EMB UP BY RM-OFFSET advances a linkage window by that
*>    byte count to read the row directly from the mapping, no file re-read.
*>  - layer.0.attn_norm is a 1-D tensor of 2048 contiguous float32; a COMP-1
*>    OCCURS 2048 window (RM-WVEC) laid over its loader pointer reads it with
*>    no copy, then a group MOVE copies it into RN-WEIGHT.
*>  - WL-HEADER-SCALARS hands back the six validated header scalars the loader
*>    already parsed; RN-EPS is its WL-S-RMS-NORM-EPS (COMP-2) field.
*>  - RN-OUT (COMP-1 OCCURS 2048) is copied into RM-DUMP-BYTES (PIC X(8192))
*>    and written in one WRITE, giving a headerless little-endian float32 file
*>    that np.fromfile(dtype="<f4") reads.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's process exit
*>    status 0 (STOP RUN uses RETURN-CODE as the exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-RMSNORM.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT RM-DUMP-FILE ASSIGN TO RM-DUMP-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS RM-DUMP-FS.

DATA DIVISION.
FILE SECTION.
*> The Raw_Float32_Dump: 2048 float32 values = 8192 raw bytes, no prefix.
FD RM-DUMP-FILE
   RECORDING MODE IS F.
01 RM-DUMP-REC          PIC X(8192).

WORKING-STORAGE SECTION.
01 RM-FAILS             BINARY-LONG VALUE 0.
01 RM-SYS-RC            BINARY-LONG.
01 RM-PATHBUF           PIC X(256).
*> The first acceptance-prompt token (<|begin_of_text|>).
01 RM-TOKEN             BINARY-LONG VALUE 128000.
*> Byte offset of the embedding row = t * 2048 * 4; u64 because it ~= 1.05e9.
01 RM-OFFSET            BINARY-DOUBLE UNSIGNED.
01 RM-ROW-PTR           USAGE POINTER.
01 RM-WEIGHT-PTR        USAGE POINTER.
01 RM-DUMP-BYTES        PIC X(8192).
01 RM-DUMP-PATH         PIC X(64) VALUE "build/rmsnorm/dump.bin".
01 RM-DUMP-FS           PIC XX.

*> ---- caller-side argument records for WEIGHT-LOADER and the operators
   COPY "weight-loader.cpy".
   COPY "forward.cpy".

LINKAGE SECTION.
*> A COMP-1 OCCURS 2048 window laid over the mapped embedding row.
01 RM-EMB.
   05 RM-EMB-EL         COMP-1 OCCURS 2048 TIMES.
*> A COMP-1 OCCURS 2048 window laid over the mapped attn_norm weight row.
01 RM-WVEC.
   05 RM-WVEC-EL        COMP-1 OCCURS 2048 TIMES.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO RM-FAILS
    PERFORM RMSNORM-CASE
    IF RM-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "RMSNORM TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

RMSNORM-CASE.
    CALL "SYSTEM" USING "mkdir -p build/rmsnorm" RETURNING RM-SYS-RC
    END-CALL
    *> WL-LOAD the committed file (full structural validation).
    MOVE LOW-VALUES TO RM-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO RM-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF RM-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: WL-LOAD of committed file failed, "
                "check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> tok_embeddings [128256, 2048]: read token t's row into RN-IN.
    MOVE "tok_embeddings" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: lookup of 'tok_embeddings' failed, rc "
                RETURN-CODE
        PERFORM RM-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET RM-ROW-PTR TO WL-TENSOR-POINTER
    COMPUTE RM-OFFSET = RM-TOKEN * 2048 * 4
    SET RM-ROW-PTR UP BY RM-OFFSET
    SET ADDRESS OF RM-EMB TO RM-ROW-PTR
    MOVE RM-EMB TO RN-IN
    *> layer.0.attn_norm [2048]: read the weight row into RN-WEIGHT.
    MOVE "layer.0.attn_norm" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: lookup of 'layer.0.attn_norm' failed, "
                "rc " RETURN-CODE
        PERFORM RM-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET RM-WEIGHT-PTR TO WL-TENSOR-POINTER
    SET ADDRESS OF RM-WVEC TO RM-WEIGHT-PTR
    MOVE RM-WVEC TO RN-WEIGHT
    *> RMSNorm epsilon from the validated header.
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: WL-HEADER-SCALARS returned " RETURN-CODE
        PERFORM RM-UNLOAD
        EXIT PARAGRAPH
    END-IF
    MOVE WL-S-RMS-NORM-EPS TO RN-EPS
    MOVE 2048 TO RN-LEN
    *> Normalize: out = (in / rms(in)) * weight.
    CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: RN-NORM returned " RETURN-CODE
        PERFORM RM-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> Write the result as a Raw_Float32_Dump, one WRITE.
    MOVE RN-OUT TO RM-DUMP-BYTES
    OPEN OUTPUT RM-DUMP-FILE
    IF RM-DUMP-FS NOT = "00"
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: cannot open " RM-DUMP-PATH
        PERFORM RM-UNLOAD
        EXIT PARAGRAPH
    END-IF
    WRITE RM-DUMP-REC FROM RM-DUMP-BYTES
    END-WRITE
    CLOSE RM-DUMP-FILE
    PERFORM RM-UNLOAD
    *> Write the dedicated reference (rms_norm(E[128000], layer.0.attn_norm),
    *> the Oracle attn_norm row 0) and compare the dump against it under the
    *> attn_norm Comparison_Tolerance allclose(rtol=1e-4, atol=1e-5), stated
    *> here and in docs/testing.md and never widened. compare_dump reports the
    *> max abs/rel diff and the index and exits non-zero on a tolerance fail.
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.oracle "
      &  "--rmsnorm-ref build/rmsnorm/ref.npy >/dev/null "
      &  "&& .venv/bin/python -m tools.compare_dump "
      &  "build/rmsnorm/dump.bin build/rmsnorm/ref.npy "
      &  "--rtol 1e-4 --atol 0.00001"
         RETURNING RM-SYS-RC
    END-CALL
    IF RM-SYS-RC NOT = 0
        ADD 1 TO RM-FAILS
        DISPLAY "MISMATCH rmsnorm: dump differs from the "
                "rms_norm(E[128000], attn_norm) reference "
                "(compare_dump exit " RM-SYS-RC ")"
    END-IF.

*> ---- Release the mapping (idempotent, safe after any failure) ------
RM-UNLOAD.
    CALL "WL-UNMAP" END-CALL.
