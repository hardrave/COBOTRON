*> tests/cobol/test-ffn.cob -> build/test-ffn
*> M5 SwiGLU per-operator gate (Requirement 6.4, 10.1-10.3). Same pass/fail
*> discipline as the M3 test-query-projection and the M5 test-rmsnorm /
*> test-rope / test-attention drivers: nothing is printed on a passing step, a
*> "MISMATCH ..." line on a failing one; the driver prints "FFN TESTS: all
*> passed" and MOVEs 0 to RETURN-CODE only when no step failed, otherwise it
*> STOP RUNs with a non-zero RETURN-CODE and omits the success line.
*>
*> ---- What it proves -------------------------------------------------
*> It reconstructs, in COBOL, the Oracle's layer-0 w1/w3 row 0 for a one-token
*> (position 0) prompt of 128000, feeds them to FN-SWIGLU, and compares the
*> 8192-channel SwiGLU activation to the Oracle swiglu row 0. The chain, for
*> token 128000 at position 0, layer 0: read the embedding row through the
*> tok_embeddings pointer; attn_norm = RN-NORM(embedding, layer.0.attn_norm);
*> q = wq x attn_norm (2048), k = wk x attn_norm (512), v = wv x attn_norm
*> (512) through BL-GEMV; KV-RESET then KV-STORE the key/value row at layer 0
*> position 0; AT-ATTEND(layer 0, position 0, q) -> context (one cached key,
*> so softmax prob = 1 and context = value per head group); attn_out = wo x
*> context (2048); attn_residual = embedding + attn_out; ffn_norm =
*> RN-NORM(attn_residual, layer.0.ffn_norm); gate = w1 x ffn_norm (8192),
*> up = w3 x ffn_norm (8192); swiglu = FN-SWIGLU(gate, up) (8192).
*>
*> RoPE is omitted on purpose. At position 0 the rotation is the exact
*> identity: cos 0 = 1 and sin 0 = 0, so each rotated element a*cos - b*sin =
*> a*1 - b*0 = a and b*cos + a*sin = b are bit-for-bit the inputs (a*1.0, b*0.0
*> and the subtraction are all exact in float32). So q/k at position 0 equal
*> the Oracle's q_rope/k_rope row 0 with no rotation, and the driver skips
*> RP-INIT and RP-ROTATE -- avoiding the ~10 s RoPE-table build -- while still
*> reproducing the Oracle's row-0 w1/w3 (the single-token causal-forward
*> equivalence of the design) through the RoPE step.
*>
*> A Python step writes the dedicated reference (tools/oracle.py --ffn-ref =
*> the Oracle layer-0 swiglu row 0 = silu(w1 row 0) * w3 row 0 over the 8192
*> channels) and tools/compare_dump.py checks the dump against it under the
*> swiglu Comparison_Tolerance allclose(rtol=1e-3, atol=0.002048), recorded in
*> docs/testing.md and never widened. The Oracle is authoritative: a
*> disagreement beyond tolerance is a COBOL defect to fix.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - TF-OFFSET (the embedding row's byte offset t*2048*4 ~= 1.05e9) is a
*>    BINARY-DOUBLE UNSIGNED; SET ADDRESS OF TF-EMB UP BY TF-OFFSET advances a
*>    linkage window by that byte count to read the row from the mapping.
*>  - The embedding row is group-MOVEd into both RN-IN (the first RMSNorm
*>    input) and TF-EMB-SAVE, so it survives for the attention residual add
*>    after RN-IN is reused.
*>  - CALL "RN-NORM" USING TF-RESID ... passes TF-RESID as the first positional
*>    argument, laid over RN-NORM's RN-IN linkage item (COBOL matches CALL args
*>    by position, not name), so the second RMSNorm normalizes the residual.
*>  - A weight pointer (wq/wk/wv/wo/w1/w3) passes straight into BL-GEMV as the
*>    loader's USAGE POINTER -- an address inside the mapped weight file, never
*>    a COBOL copy of the 16 MB / 64 MB matrix.
*>  - FN-OUT (COMP-1 OCCURS 8192 = 32768 bytes) is group-MOVEd into
*>    TF-DUMP-BYTES (PIC X(32768)) and written in one WRITE, a headerless
*>    little-endian float32 file that np.fromfile(dtype="<f4") reads.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit status
*>    0 (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-FFN.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT TF-DUMP-FILE ASSIGN TO TF-DUMP-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS TF-DUMP-FS.

DATA DIVISION.
FILE SECTION.
*> The Raw_Float32_Dump: 8192 float32 values = 32768 raw bytes, no prefix.
FD TF-DUMP-FILE
   RECORDING MODE IS F.
01 TF-DUMP-REC          PIC X(32768).

WORKING-STORAGE SECTION.
01 TF-FAILS             BINARY-LONG VALUE 0.
01 TF-SYS-RC            BINARY-LONG.
01 TF-PATHBUF           PIC X(256).

*> The one-token (position 0) prompt id, <|begin_of_text|>, matching the
*> Oracle --ffn-ref REF_TOKEN and the other per-operator drivers.
01 TF-TOKEN             BINARY-LONG VALUE 128000.

*> Byte offset of an embedding row = t * 2048 * 4; u64 because it ~= 1.05e9.
01 TF-OFFSET            BINARY-DOUBLE UNSIGNED.
01 TF-EMB-BASE          USAGE POINTER.   *> tok_embeddings base pointer
01 TF-ROW-PTR           USAGE POINTER.   *> base + this token's row offset
01 TF-WEIGHT-PTR        USAGE POINTER.   *> current norm weight row pointer

*> Saved projection pointers and dims (resolved once before the compute).
01 TF-WQ-PTR            USAGE POINTER.
01 TF-WQ-N              BINARY-LONG.
01 TF-WQ-K              BINARY-LONG.
01 TF-WK-PTR            USAGE POINTER.
01 TF-WK-N              BINARY-LONG.
01 TF-WK-K              BINARY-LONG.
01 TF-WV-PTR            USAGE POINTER.
01 TF-WV-N              BINARY-LONG.
01 TF-WV-K              BINARY-LONG.
01 TF-WO-PTR            USAGE POINTER.
01 TF-WO-N              BINARY-LONG.
01 TF-WO-K              BINARY-LONG.
01 TF-W1-PTR            USAGE POINTER.
01 TF-W1-N              BINARY-LONG.
01 TF-W1-K              BINARY-LONG.
01 TF-W3-PTR            USAGE POINTER.
01 TF-W3-N              BINARY-LONG.
01 TF-W3-K              BINARY-LONG.

01 TF-I                 BINARY-LONG.   *> element index

*> Saved embedding row (the layer input / attention residual addend).
01 TF-EMB-SAVE.
   05 TF-EMB-SAVE-EL    COMP-1 OCCURS 2048 TIMES.
*> wo output and the attention residual.
01 TF-ATTNOUT.
   05 TF-ATTNOUT-EL     COMP-1 OCCURS 2048 TIMES.
01 TF-RESID.
   05 TF-RESID-EL       COMP-1 OCCURS 2048 TIMES.

01 TF-DUMP-BYTES        PIC X(32768).
01 TF-DUMP-PATH         PIC X(64) VALUE "build/ffn/swiglu.bin".
01 TF-DUMP-FS           PIC XX.

*> caller-side argument records for WEIGHT-LOADER, the operators, and BLAS.
   COPY "weight-loader.cpy".
   COPY "forward.cpy".
   COPY "blas.cpy".

LINKAGE SECTION.
*> COMP-1 OCCURS 2048 windows laid over the mapped embedding row and the
*> mapped norm weight row, read directly from the weight file.
01 TF-EMB.
   05 TF-EMB-EL         COMP-1 OCCURS 2048 TIMES.
01 TF-WVEC.
   05 TF-WVEC-EL        COMP-1 OCCURS 2048 TIMES.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TF-FAILS
    PERFORM FFN-CASE
    IF TF-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "FFN TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- FFN-CASE: reconstruct w1/w3 row 0, run FN-SWIGLU, compare -----
FFN-CASE.
    CALL "SYSTEM" USING "mkdir -p build/ffn" RETURNING TF-SYS-RC
    END-CALL
    *> WL-LOAD the committed file (full structural validation).
    MOVE LOW-VALUES TO TF-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO TF-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF TF-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: WL-LOAD of committed file failed, "
                "check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> tok_embeddings [128256, 2048]: save its base pointer for the row read.
    MOVE "tok_embeddings" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-EMB-BASE TO WL-TENSOR-POINTER
    *> Read token 128000's embedding row at offset t*2048*4 into RN-IN, and
    *> save it for the attention residual add later.
    SET TF-ROW-PTR TO TF-EMB-BASE
    COMPUTE TF-OFFSET = TF-TOKEN * 2048 * 4
    SET TF-ROW-PTR UP BY TF-OFFSET
    SET ADDRESS OF TF-EMB TO TF-ROW-PTR
    MOVE TF-EMB TO RN-IN
    MOVE TF-EMB TO TF-EMB-SAVE
    *> layer.0.attn_norm [2048]: read the weight row into RN-WEIGHT.
    MOVE "layer.0.attn_norm" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-WEIGHT-PTR TO WL-TENSOR-POINTER
    SET ADDRESS OF TF-WVEC TO TF-WEIGHT-PTR
    MOVE TF-WVEC TO RN-WEIGHT
    *> RMSNorm epsilon from the validated header.
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: WL-HEADER-SCALARS returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    MOVE WL-S-RMS-NORM-EPS TO RN-EPS
    MOVE 2048 TO RN-LEN
    *> Resolve the six projection pointers and their dims once (mapping live).
    MOVE "layer.0.wq" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-WQ-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TF-WQ-N
    MOVE WL-TENSOR-DIM1 TO TF-WQ-K
    MOVE "layer.0.wk" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-WK-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TF-WK-N
    MOVE WL-TENSOR-DIM1 TO TF-WK-K
    MOVE "layer.0.wv" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-WV-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TF-WV-N
    MOVE WL-TENSOR-DIM1 TO TF-WV-K
    MOVE "layer.0.wo" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-WO-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TF-WO-N
    MOVE WL-TENSOR-DIM1 TO TF-WO-K
    MOVE "layer.0.w1" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-W1-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TF-W1-N
    MOVE WL-TENSOR-DIM1 TO TF-W1-K
    MOVE "layer.0.w3" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-W3-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO TF-W3-N
    MOVE WL-TENSOR-DIM1 TO TF-W3-K

    *> attn_norm = RMSNorm(embedding) by layer.0.attn_norm.
    CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: RN-NORM (attn_norm) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> q = WQ x attn_norm (2048) -> AT-Q (no RoPE: identity at position 0).
    SET BL-W-PTR TO TF-WQ-PTR
    MOVE TF-WQ-N TO BL-N
    MOVE TF-WQ-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT AT-Q BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: BL-GEMV (wq) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> k = WK x attn_norm (512) -> KV-KVEC (k_rope = k at position 0).
    SET BL-W-PTR TO TF-WK-PTR
    MOVE TF-WK-N TO BL-N
    MOVE TF-WK-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT KV-KVEC BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: BL-GEMV (wk) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> v = WV x attn_norm (512) -> KV-VVEC.
    SET BL-W-PTR TO TF-WV-PTR
    MOVE TF-WV-N TO BL-N
    MOVE TF-WV-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT KV-VVEC BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: BL-GEMV (wv) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> Store the one key/value row at layer 0, position 0, after a reset.
    CALL "KV-RESET"
    END-CALL
    MOVE 0 TO KV-LAYER
    MOVE 0 TO KV-POS
    CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: KV-STORE returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> context = attention(layer 0, position 0, q): one cached key, so the
    *> softmax gives prob 1 and the context is the value per head group.
    MOVE 0 TO AT-LAYER
    MOVE 0 TO AT-POS
    CALL "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: AT-ATTEND returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> attn_out = WO x context (2048) -> TF-ATTNOUT.
    SET BL-W-PTR TO TF-WO-PTR
    MOVE TF-WO-N TO BL-N
    MOVE TF-WO-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR AT-CONTEXT TF-ATTNOUT BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: BL-GEMV (wo) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> attn_residual = embedding + attn_out (elementwise, in COBOL).
    PERFORM VARYING TF-I FROM 1 BY 1 UNTIL TF-I > 2048
        COMPUTE TF-RESID-EL (TF-I) =
            TF-EMB-SAVE-EL (TF-I) + TF-ATTNOUT-EL (TF-I)
    END-PERFORM
    *> layer.0.ffn_norm [2048]: read the weight row into RN-WEIGHT.
    MOVE "layer.0.ffn_norm" TO WL-TENSOR-NAME
    PERFORM RESOLVE-TENSOR
    IF TF-FAILS > 0
        EXIT PARAGRAPH
    END-IF
    SET TF-WEIGHT-PTR TO WL-TENSOR-POINTER
    SET ADDRESS OF TF-WVEC TO TF-WEIGHT-PTR
    MOVE TF-WVEC TO RN-WEIGHT
    *> ffn_norm = RMSNorm(attn_residual) by layer.0.ffn_norm.
    CALL "RN-NORM" USING TF-RESID RN-WEIGHT RN-OUT RN-LEN RN-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: RN-NORM (ffn_norm) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> gate = W1 x ffn_norm (8192) -> FN-GATE.
    SET BL-W-PTR TO TF-W1-PTR
    MOVE TF-W1-N TO BL-N
    MOVE TF-W1-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT FN-GATE BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: BL-GEMV (w1) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> up = W3 x ffn_norm (8192) -> FN-UP.
    SET BL-W-PTR TO TF-W3-PTR
    MOVE TF-W3-N TO BL-N
    MOVE TF-W3-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR RN-OUT FN-UP BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: BL-GEMV (w3) returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> swiglu = SiLU(gate) x up (8192) -> FN-OUT.
    MOVE 8192 TO FN-LEN
    CALL "FN-SWIGLU" USING FN-GATE FN-UP FN-OUT FN-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: FN-SWIGLU returned " RETURN-CODE
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    *> Write the 8192-element activation as a Raw_Float32_Dump, one WRITE.
    MOVE FN-OUT TO TF-DUMP-BYTES
    OPEN OUTPUT TF-DUMP-FILE
    IF TF-DUMP-FS NOT = "00"
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: cannot open " TF-DUMP-PATH
        PERFORM TF-UNLOAD
        EXIT PARAGRAPH
    END-IF
    WRITE TF-DUMP-REC FROM TF-DUMP-BYTES
    END-WRITE
    CLOSE TF-DUMP-FILE
    PERFORM TF-UNLOAD
    PERFORM COMPARE-REF.

*> ---- RESOLVE-TENSOR: look up WL-TENSOR-NAME, report on failure -----
RESOLVE-TENSOR.
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: lookup of '"
                FUNCTION TRIM (WL-TENSOR-NAME) "' failed, rc " RETURN-CODE
        PERFORM TF-UNLOAD
    END-IF.

*> ---- COMPARE-REF: write the Oracle reference and compare -----------
*> One --ffn-ref call writes ref.npy (swiglu row 0 = silu(w1 row 0) * w3 row
*> 0, 8192 channels); compare_dump checks the COBOL dump under the swiglu
*> tolerance (docs/testing.md), never widened.
COMPARE-REF.
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.oracle "
      &  "--ffn-ref build/ffn/ref.npy >/dev/null "
      &  "&& .venv/bin/python -m tools.compare_dump "
      &  "build/ffn/swiglu.bin build/ffn/ref.npy "
      &  "--rtol 1e-3 --atol 0.002048"
         RETURNING TF-SYS-RC
    END-CALL
    IF TF-SYS-RC NOT = 0
        ADD 1 TO TF-FAILS
        DISPLAY "MISMATCH ffn: swiglu differs from the Oracle swiglu "
                "reference (compare_dump exit " TF-SYS-RC ")"
    END-IF.

*> ---- Release the mapping (idempotent, safe after any failure) ------
TF-UNLOAD.
    CALL "WL-UNMAP" END-CALL.
