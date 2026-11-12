*> tests/cobol/test-attention.cob -> build/test-attention
*> M5 attention per-operator gate (Requirement 5.9, 10.1-10.3). Same pass/fail
*> discipline as the M3 test-query-projection and the M5 test-rmsnorm /
*> test-rope drivers: nothing is printed on a passing step, a "MISMATCH ..."
*> line on a failing one; the driver prints "ATTENTION TESTS: all passed" and
*> MOVEs 0 to RETURN-CODE only when no step failed, otherwise it STOP RUNs with
*> a non-zero RETURN-CODE and omits the success line.
*>
*> ---- What it proves -------------------------------------------------
*> It reconstructs, in COBOL, exactly the two-position layer-0 attention the
*> Oracle --attention-ref computes, then runs AT-ATTEND for query head 0 at
*> the second position and compares its context to the Oracle. For each of the
*> first two acceptance-prompt ids (128000 then 128006, prompt_ids[0:2]), at
*> positions 0 and 1 respectively, it: reads the embedding row through the
*> tok_embeddings pointer, RN-NORMs it by layer.0.attn_norm, projects
*> layer.0.wq (-> 2048 query), layer.0.wk (-> 512 key) and layer.0.wv (-> 512
*> value) with BL-GEMV, RoPE-rotates all 32 query heads and all 8 key heads at
*> that position (values are not rotated), and KV-STOREs the rotated key row
*> and the value row into layer 0. It saves the rotated query of position 1,
*> releases the mapping, and CALLs AT-ATTEND(layer 0, position 1, that query)
*> so query head 0 attends over the two causal positions through kv head 0.
*>
*> The dump is query head 0 of the resulting context (the first 64 context
*> elements). A Python step writes the dedicated reference (tools/oracle.py
*> --attention-ref = the Oracle attn_context row for position 1 restricted to
*> query head 0, 64 elements) and tools/compare_dump.py checks the dump against
*> it under the attn_context Comparison_Tolerance allclose(rtol=1e-4,
*> atol=0.002048), recorded in docs/testing.md and never widened. The Oracle is
*> authoritative: a disagreement beyond tolerance is a COBOL defect to fix.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - TA-OFFSET (the embedding row's byte offset t*2048*4 ~= 1.05e9) is a
*>    BINARY-DOUBLE UNSIGNED; SET ADDRESS OF TA-EMB UP BY TA-OFFSET advances a
*>    linkage window by that byte count to read the row from the mapping.
*>  - A head subgroup is handed to RP-ROTATE by passing the base element of
*>    its 64-element slice (AT-Q-EL(base) / KV-KVEC-EL(base)) BY REFERENCE, so
*>    one entry rotates any of the 40 heads in place with no copy.
*>  - The wk and wv projections write into KV-KVEC and KV-VVEC (512-float
*>    groups from forward.cpy); after rotating the key row, KV-STORE takes
*>    those same groups directly (COBOL matches CALL args by position).
*>  - The mapping is released (WL-UNMAP) before AT-ATTEND, because KV-STORE
*>    copied the rows into KV-CACHE's own storage and AT-ATTEND reads only the
*>    cache and the saved query, never the weight file.
*>  - TA-CTX (COMP-1 OCCURS 64) is REDEFINEd as TA-CTX-BYTES PIC X(256) and
*>    written in one WRITE, a headerless little-endian float32 dump that
*>    np.fromfile(dtype="<f4") reads.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit status
*>    0 (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-ATTENTION.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT TA-CTX-FILE ASSIGN TO TA-CTX-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS TA-CTX-FS.

DATA DIVISION.
FILE SECTION.
*> The Raw_Float32_Dump: 64 float32 values = 256 raw bytes, no prefix.
FD TA-CTX-FILE
   RECORDING MODE IS F.
01 TA-CTX-REC           PIC X(256).

WORKING-STORAGE SECTION.
01 TA-FAILS             BINARY-LONG VALUE 0.
01 TA-SYS-RC            BINARY-LONG.
01 TA-PATHBUF           PIC X(256).

*> The first two acceptance-prompt ids (prompt_ids[0:2]); hardcoded the way
*> test-rmsnorm / test-rope hardcode the first id, and matching the two ids
*> the Oracle --attention-ref uses (acceptance_prompt_ids()[:2]).
01 TA-TOKEN-0           BINARY-LONG VALUE 128000.
01 TA-TOKEN-1           BINARY-LONG VALUE 128006.

*> Byte offset of an embedding row = t * 2048 * 4; u64 because it ~= 1.05e9.
01 TA-OFFSET            BINARY-DOUBLE UNSIGNED.
01 TA-EMB-BASE          USAGE POINTER.   *> tok_embeddings base pointer
01 TA-ROW-PTR           USAGE POINTER.   *> base + this token's row offset
01 TA-WEIGHT-PTR        USAGE POINTER.   *> layer.0.attn_norm row pointer

*> Saved projection pointers and dims (resolved once, reused per position).
01 TA-WQ-PTR            USAGE POINTER.
01 TA-WQ-N              BINARY-LONG.
01 TA-WQ-K              BINARY-LONG.
01 TA-WK-PTR            USAGE POINTER.
01 TA-WK-N              BINARY-LONG.
01 TA-WK-K              BINARY-LONG.
01 TA-WV-PTR            USAGE POINTER.
01 TA-WV-N              BINARY-LONG.
01 TA-WV-K              BINARY-LONG.

01 TA-H                 BINARY-LONG.   *> head index
01 TA-I                 BINARY-LONG.   *> element index
01 TA-BASE              BINARY-LONG.   *> base of a head's 64-element slice
01 TA-CUR-POS           BINARY-LONG.   *> current position (0 or 1)
01 TA-CUR-TOKEN         BINARY-LONG.   *> current token id

*> The rotated query of position 1 (the query position for attention).
01 TA-SAVED-Q.
   05 TA-SAVED-Q-EL     COMP-1 OCCURS 2048 TIMES.

*> Query head 0 of the context, dumped as a Raw_Float32_Dump.
01 TA-CTX.
   05 TA-CTX-EL         COMP-1 OCCURS 64 TIMES.
01 TA-CTX-BYTES REDEFINES TA-CTX PIC X(256).

01 TA-CTX-PATH          PIC X(64) VALUE "build/attention/context.bin".
01 TA-CTX-FS            PIC XX.

*> caller-side argument records for WEIGHT-LOADER, the operators, and BLAS.
   COPY "weight-loader.cpy".
   COPY "forward.cpy".
   COPY "blas.cpy".

LINKAGE SECTION.
*> COMP-1 OCCURS 2048 windows laid over the mapped embedding row and the
*> mapped attn_norm weight row, read directly from the weight file.
01 TA-EMB.
   05 TA-EMB-EL         COMP-1 OCCURS 2048 TIMES.
01 TA-WVEC.
   05 TA-WVEC-EL        COMP-1 OCCURS 2048 TIMES.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TA-FAILS
    PERFORM SETUP
    IF TA-FAILS = 0
        MOVE 0 TO TA-CUR-POS
        MOVE TA-TOKEN-0 TO TA-CUR-TOKEN
        PERFORM DO-POSITION
    END-IF
    IF TA-FAILS = 0
        MOVE 1 TO TA-CUR-POS
        MOVE TA-TOKEN-1 TO TA-CUR-TOKEN
        PERFORM DO-POSITION
    END-IF
    *> The mapping is no longer needed: the cache holds copies and AT-ATTEND
    *> reads only the cache and the saved query.
    PERFORM TA-UNLOAD
    IF TA-FAILS = 0
        PERFORM DO-ATTEND
    END-IF
    IF TA-FAILS = 0
        PERFORM COMPARE-REF
    END-IF
    IF TA-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "ATTENTION TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- SETUP: load weights, build tables, resolve the shared pointers -
SETUP.
    CALL "SYSTEM" USING "mkdir -p build/attention" RETURNING TA-SYS-RC
    END-CALL
    *> WL-LOAD the committed file (full structural validation).
    MOVE LOW-VALUES TO TA-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO TA-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF TA-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: WL-LOAD of committed file failed, "
                "check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> Build the RoPE tables (reads the header scalars from the mapping).
    CALL "RP-INIT"
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: RP-INIT returned " RETURN-CODE
        PERFORM TA-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> tok_embeddings [128256, 2048]: save its base pointer for per-row reads.
    MOVE "tok_embeddings" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TA-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TA-EMB-BASE TO WL-TENSOR-POINTER
    *> layer.0.attn_norm [2048]: read the weight row into RN-WEIGHT.
    MOVE "layer.0.attn_norm" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TA-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TA-WEIGHT-PTR TO WL-TENSOR-POINTER
    SET ADDRESS OF TA-WVEC TO TA-WEIGHT-PTR
    MOVE TA-WVEC TO RN-WEIGHT
    *> RMSNorm epsilon from the validated header.
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: WL-HEADER-SCALARS returned " RETURN-CODE
        PERFORM TA-UNLOAD
        EXIT PARAGRAPH
    END-IF
    MOVE WL-S-RMS-NORM-EPS TO RN-EPS
    MOVE 2048 TO RN-LEN
    *> Resolve the three projection pointers and their dims once.
    MOVE "layer.0.wq" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TA-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TA-WQ-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TA-WQ-N
    MOVE WL-TENSOR-DIM1 TO TA-WQ-K
    MOVE "layer.0.wk" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TA-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TA-WK-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TA-WK-N
    MOVE WL-TENSOR-DIM1 TO TA-WK-K
    MOVE "layer.0.wv" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TA-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TA-WV-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TA-WV-N
    MOVE WL-TENSOR-DIM1 TO TA-WV-K
    *> Start a fresh sequence before storing positions 0 and 1.
    CALL "KV-RESET"
    END-CALL.

*> ---- RESOLVE-TENSOR: look up WL-TENSOR-NAME, report on failure -----
RESOLVE-TENSOR.
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: lookup of '"
                FUNCTION TRIM (WL-TENSOR-NAME) "' failed, rc " RETURN-CODE
        PERFORM TA-UNLOAD
    END-IF.

*> ---- DO-POSITION: embed, norm, project, RoPE and store one position -
DO-POSITION.
    *> Embedding row for this token into RN-IN.
    SET TA-ROW-PTR TO TA-EMB-BASE
    COMPUTE TA-OFFSET = TA-CUR-TOKEN * 2048 * 4
    SET TA-ROW-PTR UP BY TA-OFFSET
    SET ADDRESS OF TA-EMB TO TA-ROW-PTR
    MOVE TA-EMB TO RN-IN
    *> attn_norm = RMSNorm(embedding) by layer.0.attn_norm.
    CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: RN-NORM returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> q = WQ x attn_norm (2048), into AT-Q.
    SET BL-W-PTR TO TA-WQ-PTR
    MOVE TA-WQ-N TO BL-N
    MOVE TA-WQ-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT AT-Q BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: BL-GEMV (wq) returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> k = WK x attn_norm (512), into KV-KVEC (becomes k_rope after RoPE).
    SET BL-W-PTR TO TA-WK-PTR
    MOVE TA-WK-N TO BL-N
    MOVE TA-WK-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT KV-KVEC BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: BL-GEMV (wk) returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> v = WV x attn_norm (512), into KV-VVEC (values are not RoPE'd).
    SET BL-W-PTR TO TA-WV-PTR
    MOVE TA-WV-N TO BL-N
    MOVE TA-WV-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT KV-VVEC BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: BL-GEMV (wv) returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> RoPE all 32 query heads and all 8 key heads at this position.
    MOVE TA-CUR-POS TO RP-POS
    PERFORM VARYING TA-H FROM 1 BY 1 UNTIL TA-H > 32
        COMPUTE TA-BASE = (TA-H - 1) * 64 + 1
        CALL "RP-ROTATE" USING AT-Q-EL (TA-BASE) RP-POS
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TA-FAILS
            DISPLAY "MISMATCH attention: RP-ROTATE query head " TA-H
                    " returned " RETURN-CODE
            EXIT PARAGRAPH
        END-IF
    END-PERFORM
    PERFORM VARYING TA-H FROM 1 BY 1 UNTIL TA-H > 8
        COMPUTE TA-BASE = (TA-H - 1) * 64 + 1
        CALL "RP-ROTATE" USING KV-KVEC-EL (TA-BASE) RP-POS
        END-CALL
        IF RETURN-CODE NOT = 0
            ADD 1 TO TA-FAILS
            DISPLAY "MISMATCH attention: RP-ROTATE key head " TA-H
                    " returned " RETURN-CODE
            EXIT PARAGRAPH
        END-IF
    END-PERFORM
    *> Store the rotated key row and the value row into layer 0 at this pos.
    MOVE 0 TO KV-LAYER
    MOVE TA-CUR-POS TO KV-POS
    CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: KV-STORE returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> Save the rotated query of position 1 for the attention call.
    IF TA-CUR-POS = 1
        MOVE AT-Q TO TA-SAVED-Q
    END-IF.

*> ---- DO-ATTEND: run AT-ATTEND at position 1 and dump head 0 --------
DO-ATTEND.
    MOVE 0 TO AT-LAYER
    MOVE 1 TO AT-POS
    CALL "AT-ATTEND" USING AT-LAYER AT-POS TA-SAVED-Q AT-CONTEXT
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: AT-ATTEND returned " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> Query head 0 is the first 64 context elements.
    PERFORM VARYING TA-I FROM 1 BY 1 UNTIL TA-I > 64
        MOVE AT-CONTEXT-EL (TA-I) TO TA-CTX-EL (TA-I)
    END-PERFORM
    OPEN OUTPUT TA-CTX-FILE
    IF TA-CTX-FS NOT = "00"
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: cannot open " TA-CTX-PATH
        EXIT PARAGRAPH
    END-IF
    WRITE TA-CTX-REC FROM TA-CTX-BYTES
    END-WRITE
    CLOSE TA-CTX-FILE.

*> ---- COMPARE-REF: write the Oracle reference and compare -----------
*> One --attention-ref call writes ref.npy (attn_context query head 0 at
*> position 1 over the two-position cache); compare_dump checks the COBOL dump
*> under the attn_context tolerance (docs/testing.md), never widened.
COMPARE-REF.
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.oracle "
      &  "--attention-ref build/attention/ref.npy >/dev/null "
      &  "&& .venv/bin/python -m tools.compare_dump "
      &  "build/attention/context.bin build/attention/ref.npy "
      &  "--rtol 1e-4 --atol 0.002048"
         RETURNING TA-SYS-RC
    END-CALL
    IF TA-SYS-RC NOT = 0
        ADD 1 TO TA-FAILS
        DISPLAY "MISMATCH attention: context head 0 differs from the "
                "Oracle attn_context reference (compare_dump exit "
                TA-SYS-RC ")"
    END-IF.

*> ---- Release the mapping (idempotent, safe after any failure) ------
TA-UNLOAD.
    CALL "WL-UNMAP" END-CALL.
