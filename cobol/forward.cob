*> cobol/forward.cob (program-id FORWARD, data prefix FW-)
*> Composes the operators for a single token at a single position: embedding
*> lookup, 16 decoder layers, final norm, and the tied-embedding logits
*> (Requirements 7, 8). The seven weight-matrix products go through the M2
*> BLAS wrapper (BL-GEMV); every other operation (embedding copy, RMSNorm,
*> RoPE, attention softmax and weighted sums, SiLU, residual adds) is COBOL
*> and is never delegated (R7.1-R7.5).
*>
*>   CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
*>
*> Preconditions (checked before any work, R8.6/R8.8/R8.9): a weight load must
*> be active (WL-HEADER-SCALARS returns 0) and the RoPE tables ready (RP-READY
*> = "Y"); FW-POS in 0..2047; FW-TOKEN-ID in 0..128255. A failed precondition
*> returns -1, writes no logits, and makes no KV-STORE, so the KV_Cache is
*> left unchanged. On success RETURN-CODE is 0 (R8.10).
*>
*> When FW-CAPTURE = "Y" each layer-0 stage vector and the whole-model
*> final_norm are recorded into the EXTERNAL Stage_Capture record for the
*> Stage_Dumper; ATTENTION records the layer-0 causal scores/probs itself. The
*> capture flag is zero on the runtime path (an EXTERNAL item starts as binary
*> zeros, only a test sets it), so the runtime pays one flag test per stage and
*> writes nothing (R9 support).
*>
*> COBOL notes (the maintainer does not read COBOL; one sentence each):
*>  - The embedding-row byte offset FW-TOKEN-ID * 2048 * 4 (~1.05e9) is a
*>    BINARY-DOUBLE UNSIGNED (u64) because it exceeds a 32-bit range; SET
*>    FW-ROW-PTR UP BY FW-OFFSET advances the loader pointer by that byte count
*>    and SET ADDRESS OF FW-EMB lays a window over the row, read with no copy.
*>  - A weight pointer from WL-TENSOR-PTR passes straight into BL-GEMV as a
*>    USAGE POINTER, so no 2048x2048 / 128256x2048 matrix ever enters
*>    WORKING-STORAGE (R7.4); only the row vectors are COBOL groups.
*>  - A norm weight row is read in place by SET ADDRESS OF FW-WVEC TO the
*>    loader pointer and passing FW-WVEC straight to RN-NORM, no copy.
*>  - One head is rotated by passing the base element of its 64-wide slice
*>    (FW-Q-EL(base)) BY REFERENCE to RP-ROTATE, which lays its 64-element
*>    window over that address; one entry rotates any of the 40 heads in place.
*>  - A residual add is an elementwise COMP-1 loop (float32 + float32 rounded
*>    to float32), matching the Oracle's numpy float32 add, not a BLAS call.
*>  - A layer-0 stage is captured by pointing the PIC X window FW-CAP-WIN at
*>    the stage field's first element (SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF
*>    FW-ST-xxx (1)) and copying the source group into exactly its byte length
*>    with a reference-modified MOVE; the Stage_Capture fields are bare OCCURS
*>    tables that a whole-table MOVE cannot name without a subscript.
*>  - The layer tensor name is built with STRING from "layer.", the trimmed
*>    layer number (a PIC Z9 edited field trimmed of its leading space), and
*>    the suffix, e.g. "layer.0.wq".
*>  - This program is not INITIAL, so GnuCOBOL keeps its WORKING-STORAGE across
*>    CALLs. Every ENTRY ends in GOBACK; the helper paragraphs follow all
*>    entries, the ordering whose violation crashed PF-MAP-FILE in M2.
IDENTIFICATION DIVISION.
PROGRAM-ID. FORWARD.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- Loop / index / control scratch --------------------------------
01 FW-L                 BINARY-LONG.   *> decoder layer index, 0..15
01 FW-LAYER             BINARY-LONG.   *> FW-L copied for the KV/AT calls
01 FW-H                 BINARY-LONG.   *> head index within the RoPE loops
01 FW-I                 BINARY-LONG.   *> element index for the residual adds
01 FW-BASE              BINARY-LONG.   *> base element of a head's 64-wide slice
01 FW-ERR               BINARY-LONG.   *> 1 once any operation failed
01 FW-DO-CAP            PIC X.         *> "Y" while recording layer-0 stages
01 FW-LEN-HID           BINARY-LONG VALUE 2048.   *> RN-NORM length argument
01 FW-LEN-INT           BINARY-LONG VALUE 8192.   *> FN-SWIGLU length argument
01 FW-EPS               COMP-2.        *> RMSNorm epsilon from the header
01 FW-LNUM-ED           PIC Z9.        *> edited layer number, e.g. " 0".."15"
01 FW-LNUM-X            PIC X(2).      *> the edited layer number as text
01 FW-SUFFIX            PIC X(16).     *> the tensor suffix for FW-BUILD-NAME

*> ---- Embedding-row addressing --------------------------------------
01 FW-OFFSET            BINARY-DOUBLE UNSIGNED.   *> token row byte offset
01 FW-EMB-BASE          USAGE POINTER. *> tok_embeddings base (kept for logits)
01 FW-EMB-N             BINARY-LONG.   *> tok_embeddings dim0 (128256)
01 FW-EMB-K             BINARY-LONG.   *> tok_embeddings dim1 (2048)
01 FW-ROW-PTR           USAGE POINTER. *> base + this token's row offset

*> ---- The residual stream and the per-stage work buffers ------------
*> FW-HIDDEN is the residual stream: the embedding, then each layer's output.
01 FW-HIDDEN.
   05 FW-HIDDEN-EL      COMP-1 OCCURS 2048 TIMES.
*> FW-NORMOUT holds the current RMSNorm output (attn_norm / ffn_norm / final).
01 FW-NORMOUT.
   05 FW-NORMOUT-EL     COMP-1 OCCURS 2048 TIMES.
*> Query (32 heads x 64) and key/value (8 heads x 64).
01 FW-Q.
   05 FW-Q-EL           COMP-1 OCCURS 2048 TIMES.
01 FW-K.
   05 FW-K-EL           COMP-1 OCCURS 512 TIMES.
01 FW-V.
   05 FW-V-EL           COMP-1 OCCURS 512 TIMES.
*> Attention context, the wo output, and the attention residual.
01 FW-CONTEXT.
   05 FW-CONTEXT-EL     COMP-1 OCCURS 2048 TIMES.
01 FW-ATTNOUT.
   05 FW-ATTNOUT-EL     COMP-1 OCCURS 2048 TIMES.
01 FW-RESID.
   05 FW-RESID-EL       COMP-1 OCCURS 2048 TIMES.
*> The feed-forward gate / up / activation (8192) and the down output (2048).
01 FW-GATE.
   05 FW-GATE-EL        COMP-1 OCCURS 8192 TIMES.
01 FW-UP.
   05 FW-UP-EL          COMP-1 OCCURS 8192 TIMES.
01 FW-SWIGLU.
   05 FW-SWIGLU-EL      COMP-1 OCCURS 8192 TIMES.
01 FW-DOWN.
   05 FW-DOWN-EL        COMP-1 OCCURS 2048 TIMES.

*> The EXTERNAL Stage_Capture record FORWARD fills for layer 0 when
*> FW-CAPTURE = "Y" (shared with ATTENTION and the Stage_Dumper).
   COPY "forward-stages.cpy".
*> The EXTERNAL RoPE tables and their RP-READY flag (precondition check).
   COPY "rope.cpy".
*> Caller-side records for WL-TENSOR-PTR and WL-HEADER-SCALARS (the loader
*> entries FORWARD calls; the records just occupy this program's storage).
   COPY "weight-loader.cpy".
*> Caller-side records for BL-GEMV (BL-W-PTR, BL-N, BL-K used here).
   COPY "blas.cpy".

LINKAGE SECTION.
01 FW-TOKEN-ID          BINARY-LONG.
01 FW-POS               BINARY-LONG.
01 FW-LOGITS.
   05 FW-LOGITS-EL      COMP-1 OCCURS 128256 TIMES.
*> COMP-1 windows laid over the mapped embedding row (FW-EMB) and a mapped
*> norm weight row (FW-WVEC), read directly from the weight file with no copy.
01 FW-EMB.
   05 FW-EMB-EL         COMP-1 OCCURS 2048 TIMES.
01 FW-WVEC.
   05 FW-WVEC-EL        COMP-1 OCCURS 2048 TIMES.
*> A byte window pointed at a Stage_Capture field (32768 bytes = the widest
*> stage, 8192 floats) for the reference-modified capture copies.
01 FW-CAP-WIN           PIC X(32768).

PROCEDURE DIVISION.
*> Primary entry: unused by callers. CALLs arrive at FW-TOKEN below; if the
*> program is ever CALLed by its program-id it simply returns.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- FW-TOKEN: one token at one position ---------------------------
ENTRY "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS.
    *> Precondition: a weight load must be active. WL-HEADER-SCALARS returns
    *> -1 when no load is active and also gives us the RMSNorm epsilon (R8.6).
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Precondition: the RoPE tables must be built (R8.6).
    IF RP-READY NOT = "Y"
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Precondition: position in the fixed 2048-token context (R8.8).
    IF FW-POS < 0 OR FW-POS > 2047
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Precondition: token id in the vocabulary (R8.9).
    IF FW-TOKEN-ID < 0 OR FW-TOKEN-ID > 128255
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE WL-S-RMS-NORM-EPS TO FW-EPS
    MOVE 0 TO FW-ERR

    *> Embedding lookup: read token FW-TOKEN-ID's row through the
    *> tok_embeddings pointer at byte offset id*2048*4 (R8.1). The row is the
    *> bit-exact float32 weight row (no arithmetic), the embeddings stage.
    MOVE "tok_embeddings" TO WL-TENSOR-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET FW-EMB-BASE TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO FW-EMB-N
    MOVE WL-TENSOR-DIM1 TO FW-EMB-K
    SET FW-ROW-PTR TO FW-EMB-BASE
    COMPUTE FW-OFFSET = FW-TOKEN-ID * 2048 * 4
    SET FW-ROW-PTR UP BY FW-OFFSET
    SET ADDRESS OF FW-EMB TO FW-ROW-PTR
    MOVE FW-EMB TO FW-HIDDEN
    IF FW-CAPTURE = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-EMBED (1)
        MOVE FW-HIDDEN TO FW-CAP-WIN (1:8192)
    END-IF

    *> 16 decoder layers, each over the growing KV_Cache (R8.2).
    PERFORM VARYING FW-L FROM 0 BY 1 UNTIL FW-L > 15 OR FW-ERR = 1
        PERFORM FW-DO-LAYER
    END-PERFORM
    IF FW-ERR = 1
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF

    *> Final RMSNorm with the "norm" weight (R8.3).
    MOVE "norm" TO WL-TENSOR-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    SET ADDRESS OF FW-WVEC TO WL-TENSOR-POINTER
    CALL "RN-NORM" USING FW-HIDDEN FW-WVEC FW-NORMOUT FW-LEN-HID FW-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    IF FW-CAPTURE = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-FINAL-NORM (1)
        MOVE FW-NORMOUT TO FW-CAP-WIN (1:8192)
    END-IF

    *> Logits: the tied-embedding projection final_norm . tok_embeddings^T,
    *> width 128256 (R7.3, R8.3). Reuse the tok_embeddings base pointer.
    SET BL-W-PTR TO FW-EMB-BASE
    MOVE FW-EMB-N TO BL-N
    MOVE FW-EMB-K TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-NORMOUT FW-LOGITS BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF

    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== helper paragraphs (after all entries, PERFORMed only) =========

*> ---- FW-DO-LAYER: one decoder layer at FW-L over FW-HIDDEN ----------
*> Reads the layer's nine weight pointers through WL-TENSOR-PTR, runs the
*> attention and feed-forward blocks with two residual adds, and leaves the
*> layer output in FW-HIDDEN for the next layer. Any failed operation sets
*> FW-ERR and returns early; the caller turns FW-ERR into a -1 Result_Code.
FW-DO-LAYER.
    MOVE FW-L TO FW-LAYER
    *> Record layer-0 stages only, and test one flag per stage below.
    IF FW-CAPTURE = "Y" AND FW-L = 0
        MOVE "Y" TO FW-DO-CAP
    ELSE
        MOVE "N" TO FW-DO-CAP
    END-IF

    *> attn_norm = RMSNorm(FW-HIDDEN) by layer.<L>.attn_norm.
    MOVE "attn_norm" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET ADDRESS OF FW-WVEC TO WL-TENSOR-POINTER
    CALL "RN-NORM" USING FW-HIDDEN FW-WVEC FW-NORMOUT FW-LEN-HID FW-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-ATTN-NORM (1)
        MOVE FW-NORMOUT TO FW-CAP-WIN (1:8192)
    END-IF

    *> q = WQ x attn_norm (2048).
    MOVE "wq" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-NORMOUT FW-Q BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-WQ (1)
        MOVE FW-Q TO FW-CAP-WIN (1:8192)
    END-IF

    *> k = WK x attn_norm (512).
    MOVE "wk" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-NORMOUT FW-K BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-WK (1)
        MOVE FW-K TO FW-CAP-WIN (1:2048)
    END-IF

    *> v = WV x attn_norm (512).
    MOVE "wv" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-NORMOUT FW-V BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-WV (1)
        MOVE FW-V TO FW-CAP-WIN (1:2048)
    END-IF

    *> RoPE on all 32 query heads at FW-POS (one RP-ROTATE per head slice).
    PERFORM VARYING FW-H FROM 1 BY 1 UNTIL FW-H > 32 OR FW-ERR = 1
        COMPUTE FW-BASE = (FW-H - 1) * 64 + 1
        CALL "RP-ROTATE" USING FW-Q-EL (FW-BASE) FW-POS
        END-CALL
        IF RETURN-CODE NOT = 0
            MOVE 1 TO FW-ERR
        END-IF
    END-PERFORM
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    *> RoPE on all 8 key heads at FW-POS.
    PERFORM VARYING FW-H FROM 1 BY 1 UNTIL FW-H > 8 OR FW-ERR = 1
        COMPUTE FW-BASE = (FW-H - 1) * 64 + 1
        CALL "RP-ROTATE" USING FW-K-EL (FW-BASE) FW-POS
        END-CALL
        IF RETURN-CODE NOT = 0
            MOVE 1 TO FW-ERR
        END-IF
    END-PERFORM
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-QROPE (1)
        MOVE FW-Q TO FW-CAP-WIN (1:8192)
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-KROPE (1)
        MOVE FW-K TO FW-CAP-WIN (1:2048)
    END-IF

    *> Store this position's post-RoPE key (FW-K) and value (FW-V) at layer L.
    CALL "KV-STORE" USING FW-LAYER FW-POS FW-K FW-V
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF

    *> Grouped-query attention over cached positions 0..p -> context (2048).
    *> ATTENTION records the layer-0 causal scores/probs itself when capturing.
    CALL "AT-ATTEND" USING FW-LAYER FW-POS FW-Q FW-CONTEXT
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-CONTEXT (1)
        MOVE FW-CONTEXT TO FW-CAP-WIN (1:8192)
    END-IF

    *> attn_out = WO x context (2048).
    MOVE "wo" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-CONTEXT FW-ATTNOUT BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-WO (1)
        MOVE FW-ATTNOUT TO FW-CAP-WIN (1:8192)
    END-IF

    *> attn_residual = FW-HIDDEN + attn_out (elementwise, in COBOL).
    PERFORM VARYING FW-I FROM 1 BY 1 UNTIL FW-I > 2048
        COMPUTE FW-RESID-EL (FW-I) =
            FW-HIDDEN-EL (FW-I) + FW-ATTNOUT-EL (FW-I)
    END-PERFORM
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-ATTN-RESID (1)
        MOVE FW-RESID TO FW-CAP-WIN (1:8192)
    END-IF

    *> ffn_norm = RMSNorm(attn_residual) by layer.<L>.ffn_norm.
    MOVE "ffn_norm" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET ADDRESS OF FW-WVEC TO WL-TENSOR-POINTER
    CALL "RN-NORM" USING FW-RESID FW-WVEC FW-NORMOUT FW-LEN-HID FW-EPS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-FFN-NORM (1)
        MOVE FW-NORMOUT TO FW-CAP-WIN (1:8192)
    END-IF

    *> gate = W1 x ffn_norm (8192).
    MOVE "w1" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-NORMOUT FW-GATE BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-W1 (1)
        MOVE FW-GATE TO FW-CAP-WIN (1:32768)
    END-IF

    *> up = W3 x ffn_norm (8192).
    MOVE "w3" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-NORMOUT FW-UP BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-W3 (1)
        MOVE FW-UP TO FW-CAP-WIN (1:32768)
    END-IF

    *> swiglu = SiLU(gate) x up (8192), elementwise in COBOL.
    CALL "FN-SWIGLU" USING FW-GATE FW-UP FW-SWIGLU FW-LEN-INT
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-SWIGLU (1)
        MOVE FW-SWIGLU TO FW-CAP-WIN (1:32768)
    END-IF

    *> down = W2 x swiglu (2048).
    MOVE "w2" TO FW-SUFFIX
    PERFORM FW-BUILD-NAME
    PERFORM FW-RESOLVE
    IF FW-ERR = 1
        EXIT PARAGRAPH
    END-IF
    SET BL-W-PTR TO WL-TENSOR-POINTER
    MOVE WL-TENSOR-DIM0 TO BL-N
    MOVE WL-TENSOR-DIM1 TO BL-K
    CALL "BL-GEMV" USING BL-W-PTR FW-SWIGLU FW-DOWN BL-N BL-K
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 1 TO FW-ERR
        EXIT PARAGRAPH
    END-IF
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-W2 (1)
        MOVE FW-DOWN TO FW-CAP-WIN (1:8192)
    END-IF

    *> ffn_residual = attn_residual + down -> FW-HIDDEN (the layer output).
    PERFORM VARYING FW-I FROM 1 BY 1 UNTIL FW-I > 2048
        COMPUTE FW-HIDDEN-EL (FW-I) =
            FW-RESID-EL (FW-I) + FW-DOWN-EL (FW-I)
    END-PERFORM
    IF FW-DO-CAP = "Y"
        SET ADDRESS OF FW-CAP-WIN TO ADDRESS OF FW-ST-FFN-RESID (1)
        MOVE FW-HIDDEN TO FW-CAP-WIN (1:8192)
    END-IF.

*> ---- FW-BUILD-NAME: WL-TENSOR-NAME = "layer.<FW-L>.<FW-SUFFIX>" -----
FW-BUILD-NAME.
    MOVE SPACES TO WL-TENSOR-NAME
    MOVE FW-L TO FW-LNUM-ED
    MOVE FW-LNUM-ED TO FW-LNUM-X
    STRING "layer." DELIMITED BY SIZE
           FUNCTION TRIM (FW-LNUM-X) DELIMITED BY SIZE
           "." DELIMITED BY SIZE
           FUNCTION TRIM (FW-SUFFIX) DELIMITED BY SIZE
      INTO WL-TENSOR-NAME
    END-STRING.

*> ---- FW-RESOLVE: look up WL-TENSOR-NAME, set FW-ERR on a miss -------
FW-RESOLVE.
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        MOVE 1 TO FW-ERR
    END-IF.
