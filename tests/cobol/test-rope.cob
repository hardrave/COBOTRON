*> tests/cobol/test-rope.cob -> build/test-rope
*> M5 RoPE per-operator gate (Requirement 3.1-3.5, 10.1-10.3). Same pass/fail
*> discipline as the M3 test-query-projection and the M5 test-rmsnorm drivers:
*> nothing is printed on a passing step, a "MISMATCH ..." line on a failing
*> one; the driver prints "ROPE TESTS: all passed" and MOVEs 0 to RETURN-CODE
*> only when no step failed, otherwise it STOP RUNs with a non-zero
*> RETURN-CODE and omits the success line.
*>
*> ---- What it proves -------------------------------------------------
*> It WL-LOADs the committed Weight_File, CALLs RP-INIT to build the RoPE
*> tables, then reconstructs the layer-0 query/key heads of the first
*> acceptance-prompt token (t = 128000) the way the forward pass will: read
*> the embedding row, RN-NORM it by layer.0.attn_norm, and project through
*> layer.0.wq (-> 2048 query elements) and layer.0.wk (-> 512 key elements)
*> with BL-GEMV. On those it runs four checks:
*>
*>   HEAD  : rotate query head 0 at position 7 (a genuine, non-identity
*>           rotation) and compare the 64 rotated elements to the Oracle
*>           --rope-ref rope_head.npy (apply_rope of the same head at 7).
*>   IDENT : rotate query head 0 at position 0 and assert every element is
*>           bit-for-bit unchanged (cos 0 = 1, sin 0 = 0, so RoPE is the
*>           identity at position 0, R3.4).
*>   NORM  : rotate query head 0 at position 7 and assert each rotate-half
*>           pair's squared Euclidean norm is preserved (R3.3), a planar
*>           rotation keeps a + b magnitude.
*>   QKROPE: rotate all 32 query heads and all 8 key heads at position 0 (one
*>           RP-ROTATE per head, passing each head's 64-element slice by
*>           reference) and compare the full 2048 query and 512 key vectors to
*>           the Oracle q_rope / k_rope row 0 (R3.5, R3.6).
*>
*> A Python step writes the three references once (tools/oracle.py --rope-ref
*> build/rope -> rope_head.npy at position 7, q_rope.npy and k_rope.npy at
*> position 0) and tools/compare_dump.py checks each COBOL dump against its
*> reference under the q_rope/k_rope Comparison_Tolerance rtol=1e-4,
*> atol=0.002048, recorded in docs/testing.md and never widened. The Oracle is
*> authoritative: a disagreement beyond tolerance is a COBOL defect to fix.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - A head subgroup is handed to RP-ROTATE by passing the base element of
*>    its 64-element slice (e.g. RT-Q-EL(RT-BASE)) BY REFERENCE; ROPE lays its
*>    64-element window over that address, so one entry rotates any of the 40
*>    heads in place with no copy (the mechanism FORWARD will use).
*>  - RT-OFFSET (the embedding row's byte offset t*2048*4 ~= 1.05e9) is a
*>    BINARY-DOUBLE UNSIGNED; SET ADDRESS OF RT-EMB UP BY RT-OFFSET advances a
*>    linkage window by that byte count to read the row from the mapping.
*>  - RT-Q (COMP-1 OCCURS 2048) is REDEFINEd as RT-Q-BYTES PIC X(8192) and
*>    written in one WRITE, a headerless little-endian float32 dump that
*>    np.fromfile(dtype="<f4") reads; RT-K and the head dump likewise.
*>  - The pair norm check accumulates in COMP-2 (C double) for an accurate
*>    squared-norm comparison, independent of the float32 rotation.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit status
*>    0 (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-ROPE.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT RT-HEAD-FILE ASSIGN TO RT-HEAD-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS RT-HEAD-FS.
    SELECT RT-QROPE-FILE ASSIGN TO RT-QROPE-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS RT-QROPE-FS.
    SELECT RT-KROPE-FILE ASSIGN TO RT-KROPE-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS RT-KROPE-FS.

DATA DIVISION.
FILE SECTION.
*> Three Raw_Float32_Dumps: head (64 floats = 256 bytes), q_rope (2048 floats
*> = 8192 bytes), k_rope (512 floats = 2048 bytes), each headerless.
FD RT-HEAD-FILE
   RECORDING MODE IS F.
01 RT-HEAD-REC          PIC X(256).
FD RT-QROPE-FILE
   RECORDING MODE IS F.
01 RT-QROPE-REC         PIC X(8192).
FD RT-KROPE-FILE
   RECORDING MODE IS F.
01 RT-KROPE-REC         PIC X(2048).

WORKING-STORAGE SECTION.
01 RT-FAILS             BINARY-LONG VALUE 0.
01 RT-SYS-RC            BINARY-LONG.
01 RT-PATHBUF           PIC X(256).
*> The first acceptance-prompt token (<|begin_of_text|>).
01 RT-TOKEN             BINARY-LONG VALUE 128000.
*> Byte offset of the embedding row = t * 2048 * 4; u64 because it ~= 1.05e9.
01 RT-OFFSET            BINARY-DOUBLE UNSIGNED.
01 RT-ROW-PTR           USAGE POINTER.
01 RT-WEIGHT-PTR        USAGE POINTER.

01 RT-H                 BINARY-LONG.
01 RT-I                 BINARY-LONG.
01 RT-BASE              BINARY-LONG.

*> attn_norm input to the projections, and the two projection outputs.
01 RT-X.
   05 RT-X-EL           COMP-1 OCCURS 2048 TIMES.
01 RT-Q.
   05 RT-Q-EL           COMP-1 OCCURS 2048 TIMES.
01 RT-Q-BYTES REDEFINES RT-Q PIC X(8192).
01 RT-K.
   05 RT-K-EL           COMP-1 OCCURS 512 TIMES.
01 RT-K-BYTES REDEFINES RT-K PIC X(2048).

*> Saved originals of one head for the identity and pair-norm checks.
01 RT-SAVE.
   05 RT-SAVE-EL        COMP-1 OCCURS 64 TIMES.
*> The head dump bytes, copied from the rotated RP-HEAD group.
01 RT-HEAD-BYTES        PIC X(256).

*> Squared-norm accumulators for the pair-norm check (double precision).
01 RT-ON                COMP-2.
01 RT-NN                COMP-2.
01 RT-DIFF              COMP-2.

01 RT-HEAD-PATH         PIC X(64) VALUE "build/rope/head.bin".
01 RT-QROPE-PATH        PIC X(64) VALUE "build/rope/qrope.bin".
01 RT-KROPE-PATH        PIC X(64) VALUE "build/rope/krope.bin".
01 RT-HEAD-FS           PIC XX.
01 RT-QROPE-FS          PIC XX.
01 RT-KROPE-FS          PIC XX.

*> caller-side argument records for WEIGHT-LOADER, the operators, and BLAS.
   COPY "weight-loader.cpy".
   COPY "forward.cpy".
   COPY "blas.cpy".

LINKAGE SECTION.
*> COMP-1 OCCURS 2048 windows laid over the mapped embedding row and the
*> mapped attn_norm weight row, read directly from the weight file.
01 RT-EMB.
   05 RT-EMB-EL         COMP-1 OCCURS 2048 TIMES.
01 RT-WVEC.
   05 RT-WVEC-EL        COMP-1 OCCURS 2048 TIMES.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO RT-FAILS
    PERFORM SETUP
    IF RT-FAILS = 0
        PERFORM CASE-HEAD
    END-IF
    IF RT-FAILS = 0
        PERFORM CASE-IDENTITY
    END-IF
    IF RT-FAILS = 0
        PERFORM CASE-NORM
    END-IF
    IF RT-FAILS = 0
        PERFORM CASE-QKROPE
    END-IF
    IF RT-FAILS = 0
        PERFORM COMPARE-REFS
    END-IF
    IF RT-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "ROPE TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- SETUP: load weights, build tables, project q and k ------------
SETUP.
    CALL "SYSTEM" USING "mkdir -p build/rope" RETURNING RT-SYS-RC
    END-CALL
    *> WL-LOAD the committed file (full structural validation).
    MOVE LOW-VALUES TO RT-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO RT-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF RT-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: WL-LOAD of committed file failed, "
                "check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> Build the RoPE tables (reads the header scalars from the mapping).
    CALL "RP-INIT"
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: RP-INIT returned " RETURN-CODE
        PERFORM RT-UNLOAD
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
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: lookup of 'tok_embeddings' failed, rc "
                RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET RT-ROW-PTR TO WL-TENSOR-POINTER
    COMPUTE RT-OFFSET = RT-TOKEN * 2048 * 4
    SET RT-ROW-PTR UP BY RT-OFFSET
    SET ADDRESS OF RT-EMB TO RT-ROW-PTR
    MOVE RT-EMB TO RN-IN
    *> layer.0.attn_norm [2048]: read the weight row into RN-WEIGHT.
    MOVE "layer.0.attn_norm" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: lookup of 'layer.0.attn_norm' failed, rc "
                RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET RT-WEIGHT-PTR TO WL-TENSOR-POINTER
    SET ADDRESS OF RT-WVEC TO RT-WEIGHT-PTR
    MOVE RT-WVEC TO RN-WEIGHT
    *> RMSNorm epsilon from the validated header, then attn_norm -> RT-X.
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: WL-HEADER-SCALARS returned " RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    MOVE WL-S-RMS-NORM-EPS TO RN-EPS
    MOVE 2048 TO RN-LEN
    CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: RN-NORM returned " RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    MOVE RN-OUT TO RT-X
    *> q = WQ * attn_norm ; layer.0.wq [2048, 2048] -> N=2048, K=2048.
    MOVE "layer.0.wq" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: lookup of 'layer.0.wq' failed, rc "
                RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RT-X RT-Q BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: BL-GEMV (wq) returned " RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> k = WK * attn_norm ; layer.0.wk [512, 2048] -> N=512, K=2048.
    MOVE "layer.0.wk" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: lookup of 'layer.0.wk' failed, rc "
                RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RT-X RT-K BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: BL-GEMV (wk) returned " RETURN-CODE
        PERFORM RT-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> The mapping is no longer needed; the tables and projections persist.
    PERFORM RT-UNLOAD.

*> ---- HEAD: rotate query head 0 at position 7, dump for the Oracle --
CASE-HEAD.
    PERFORM VARYING RT-I FROM 1 BY 1 UNTIL RT-I > 64
        MOVE RT-Q-EL (RT-I) TO RP-HEAD-EL (RT-I)
    END-PERFORM
    MOVE 7 TO RP-POS
    CALL "RP-ROTATE" USING RP-HEAD RP-POS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: RP-ROTATE (head, pos 7) returned "
                RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    MOVE RP-HEAD TO RT-HEAD-BYTES
    OPEN OUTPUT RT-HEAD-FILE
    IF RT-HEAD-FS NOT = "00"
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: cannot open " RT-HEAD-PATH
        EXIT PARAGRAPH
    END-IF
    WRITE RT-HEAD-REC FROM RT-HEAD-BYTES
    END-WRITE
    CLOSE RT-HEAD-FILE.

*> ---- IDENT: rotate query head 0 at position 0 (must be identity) ---
CASE-IDENTITY.
    PERFORM VARYING RT-I FROM 1 BY 1 UNTIL RT-I > 64
        MOVE RT-Q-EL (RT-I) TO RP-HEAD-EL (RT-I)
        MOVE RT-Q-EL (RT-I) TO RT-SAVE-EL (RT-I)
    END-PERFORM
    MOVE 0 TO RP-POS
    CALL "RP-ROTATE" USING RP-HEAD RP-POS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: RP-ROTATE (head, pos 0) returned "
                RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING RT-I FROM 1 BY 1 UNTIL RT-I > 64
        IF RP-HEAD-EL (RT-I) NOT = RT-SAVE-EL (RT-I)
            ADD 1 TO RT-FAILS
            DISPLAY "MISMATCH rope: position-0 rotation changed element "
                    RT-I
            EXIT PERFORM
        END-IF
    END-PERFORM.

*> ---- NORM: each rotate-half pair keeps its Euclidean norm ----------
CASE-NORM.
    PERFORM VARYING RT-I FROM 1 BY 1 UNTIL RT-I > 64
        MOVE RT-Q-EL (RT-I) TO RP-HEAD-EL (RT-I)
        MOVE RT-Q-EL (RT-I) TO RT-SAVE-EL (RT-I)
    END-PERFORM
    MOVE 7 TO RP-POS
    CALL "RP-ROTATE" USING RP-HEAD RP-POS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: RP-ROTATE (norm check, pos 7) returned "
                RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING RT-I FROM 0 BY 1 UNTIL RT-I > 31
        COMPUTE RT-ON =
            RT-SAVE-EL (RT-I + 1)  * RT-SAVE-EL (RT-I + 1)
          + RT-SAVE-EL (RT-I + 33) * RT-SAVE-EL (RT-I + 33)
        COMPUTE RT-NN =
            RP-HEAD-EL (RT-I + 1)  * RP-HEAD-EL (RT-I + 1)
          + RP-HEAD-EL (RT-I + 33) * RP-HEAD-EL (RT-I + 33)
        COMPUTE RT-DIFF = FUNCTION ABS (RT-NN - RT-ON)
        IF RT-DIFF > (0.0001 * RT-ON + 0.00001)
            ADD 1 TO RT-FAILS
            DISPLAY "MISMATCH rope: pair " RT-I
                    " Euclidean norm not preserved by the rotation"
            EXIT PERFORM
        END-IF
    END-PERFORM.

*> ---- QKROPE: rotate all 32 query + 8 key heads at position 0 -------
CASE-QKROPE.
    MOVE 0 TO RP-POS
    PERFORM VARYING RT-H FROM 1 BY 1 UNTIL RT-H > 32
        COMPUTE RT-BASE = (RT-H - 1) * 64 + 1
        CALL "RP-ROTATE" USING RT-Q-EL (RT-BASE) RP-POS
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO RT-FAILS
            DISPLAY "MISMATCH rope: RP-ROTATE query head " RT-H
                    " returned " RETURN-CODE
            EXIT PARAGRAPH
        END-IF
    END-PERFORM
    PERFORM VARYING RT-H FROM 1 BY 1 UNTIL RT-H > 8
        COMPUTE RT-BASE = (RT-H - 1) * 64 + 1
        CALL "RP-ROTATE" USING RT-K-EL (RT-BASE) RP-POS
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO RT-FAILS
            DISPLAY "MISMATCH rope: RP-ROTATE key head " RT-H
                    " returned " RETURN-CODE
            EXIT PARAGRAPH
        END-IF
    END-PERFORM
    OPEN OUTPUT RT-QROPE-FILE
    IF RT-QROPE-FS NOT = "00"
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: cannot open " RT-QROPE-PATH
        EXIT PARAGRAPH
    END-IF
    WRITE RT-QROPE-REC FROM RT-Q-BYTES
    END-WRITE
    CLOSE RT-QROPE-FILE
    OPEN OUTPUT RT-KROPE-FILE
    IF RT-KROPE-FS NOT = "00"
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: cannot open " RT-KROPE-PATH
        EXIT PARAGRAPH
    END-IF
    WRITE RT-KROPE-REC FROM RT-K-BYTES
    END-WRITE
    CLOSE RT-KROPE-FILE.

*> ---- COMPARE-REFS: write the Oracle references and compare ---------
*> One --rope-ref call writes rope_head.npy (pos 7), q_rope.npy and
*> k_rope.npy (pos 0) under build/rope; three compare_dump calls check each
*> COBOL dump under the q_rope/k_rope tolerance (docs/testing.md).
COMPARE-REFS.
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.oracle "
      &  "--rope-ref build/rope >/dev/null "
      &  "&& .venv/bin/python -m tools.compare_dump "
      &  "build/rope/head.bin build/rope/rope_head.npy "
      &  "--rtol 1e-4 --atol 0.002048"
         RETURNING RT-SYS-RC
    END-CALL
    IF RT-SYS-RC NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: rotated head differs from the Oracle "
                "rope_head reference (compare_dump exit " RT-SYS-RC ")"
    END-IF
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.compare_dump "
      &  "build/rope/qrope.bin build/rope/q_rope.npy "
      &  "--rtol 1e-4 --atol 0.002048"
         RETURNING RT-SYS-RC
    END-CALL
    IF RT-SYS-RC NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: q_rope row 0 differs from the Oracle "
                "(compare_dump exit " RT-SYS-RC ")"
    END-IF
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.compare_dump "
      &  "build/rope/krope.bin build/rope/k_rope.npy "
      &  "--rtol 1e-4 --atol 0.002048"
         RETURNING RT-SYS-RC
    END-CALL
    IF RT-SYS-RC NOT = 0
        ADD 1 TO RT-FAILS
        DISPLAY "MISMATCH rope: k_rope row 0 differs from the Oracle "
                "(compare_dump exit " RT-SYS-RC ")"
    END-IF.

*> ---- Release the mapping (idempotent, safe after any failure) ------
RT-UNLOAD.
    CALL "WL-UNMAP" END-CALL.
