*> tests/cobol/forward-dump.cob -> build/forward-dump
*> The test-only Stage_Dumper (Requirement 9). It runs the COBOL Forward_Pass
*> over the acceptance-prompt ids with one growing KV_Cache and writes each
*> COBOL-computed Stage as a headerless little-endian float32 Raw_Float32_Dump
*> the Comparison_Tool / M5_Gate reads back (R9.1-R9.8). It is NEVER part of
*> the runtime build/cobotron source list (R9.7): the Makefile builds it as its
*> own -x main linked with the operator objects and the M3 loader.
*>
*>   build/forward-dump [positions [out-dir]]
*>
*> positions  how many prompt ids to run, 1..42, default 42 (test-only: the
*>            format check runs 2 positions so it stays fast, R9.2). An out of
*>            range value falls back to 42.
*> out-dir    where the 20 <stage>.bin files are written, default
*>            build/forward-dump-out. Named by Stage_Name so a given run does
*>            not collide with another's output.
*>
*> The 42 prompt ids come from the committed, generated copybook
*> cobol/copy/acceptance-ids.cpy as a VALUE table (TK-ACC-ID), so the dumper
*> parses no JSON. It WL-LOADs the committed Weight_File, RP-INITs the RoPE
*> tables, KV-RESETs once, sets the EXTERNAL FW-CAPTURE flag on, then CALLs
*> FW-TOKEN once per position p = 0..positions-1 in fixture order, reusing the
*> one accumulating KV_Cache (R9.1). After each call FORWARD/ATTENTION have
*> filled the EXTERNAL Stage_Capture record for layer 0 and the whole-model
*> final_norm; FW-TOKEN's output parameter holds that position's logits.
*>
*> Exactly 20 dumps are written (R9.3): the 16 full-tensor layer-0 stages, plus
*> final_norm and logits, each stacked as a [positions, width] array with
*> position p as row p (R9.4); and attn_scores / attn_probs as the causal
*> triangle (for each of the 32 query heads in order, p+1 key entries for query
*> position p, no masked entry, R9.5). Each dump is contiguous float32 with no
*> header / padding / separator, so its byte length is 4x the Oracle element
*> count for that Stage (R9.6). On any create/write failure the dumper reports
*> which Stage failed and exits non-zero before any further dump (R9.8).
*>
*> Memory: the 17 full-tensor stages and the two triangles are accumulated in
*> WORKING-STORAGE across the positions and written at the end; logits (the
*> largest stage, 128256 floats/row) is written row by row to its open file
*> during the loop, so no 128256 x positions buffer is held.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - ACCEPT ... FROM ARGUMENT-NUMBER returns the command-line argument count;
*>    DISPLAY n UPON ARGUMENT-NUMBER then ACCEPT ... FROM ARGUMENT-VALUE reads
*>    the n-th argument, so the position count and out-dir are optional args.
*>  - FW-CAPTURE lives in the EXTERNAL Stage_Capture record (forward-stages.cpy)
*>    shared with FORWARD and ATTENTION; MOVE "Y" TO FW-CAPTURE turns capture
*>    on for this run only (an EXTERNAL item starts as binary zeros, no VALUE).
*>  - Each FW-ST-... capture field is a bare-OCCURS table; it is copied out
*>    through a PIC X window SET to its first element's ADDRESS, with a
*>    reference-modified MOVE of exactly its byte length (the forward.cob idiom)
*>    -- a group MOVE cannot name a bare-OCCURS table without a subscript.
*>  - FW-TOKEN writes its logits straight into DF-LOGITS-ROW (passed as the
*>    output arg), which is then WRITEn row by row, so the logits stage never
*>    needs a positions-wide buffer.
*>  - A COMP-1 value is written to the raw dump as 4 bytes by copying through a
*>    PIC X window (reference modification), never by MOVE to a PIC X item,
*>    which would convert the number to text and corrupt the bytes.
*>  - The dumps share one dynamic file name (DF-PATH): only one file is open at
*>    a time, so five SELECTs (one per record width) assign to the same item.
*>  - MOVE 0 TO RETURN-CODE before the final STOP RUN keeps the exit status 0
*>    (STOP RUN uses RETURN-CODE as the process exit status); a failure path
*>    sets it to 1 first.
IDENTIFICATION DIVISION.
PROGRAM-ID. FORWARD-DUMP.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    *> One dynamic path (DF-PATH); the five files are opened one at a time, so
    *> they share the assignment name and the FILE STATUS item.
    SELECT DF-LOG-FILE ASSIGN TO DF-PATH
        ORGANIZATION IS SEQUENTIAL ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS DF-FS.
    SELECT DF-W2048-FILE ASSIGN TO DF-PATH
        ORGANIZATION IS SEQUENTIAL ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS DF-FS.
    SELECT DF-W512-FILE ASSIGN TO DF-PATH
        ORGANIZATION IS SEQUENTIAL ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS DF-FS.
    SELECT DF-W8192-FILE ASSIGN TO DF-PATH
        ORGANIZATION IS SEQUENTIAL ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS DF-FS.
    SELECT DF-ONE-FILE ASSIGN TO DF-PATH
        ORGANIZATION IS SEQUENTIAL ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS DF-FS.

DATA DIVISION.
FILE SECTION.
*> Fixed-length raw records, one per Stage row width. RECORDING MODE F writes
*> the record's bytes with no length prefix or newline, so np.fromfile("<f4")
*> reads the dump directly.
FD DF-LOG-FILE   RECORDING MODE IS F.
01 DF-LOG-REC    PIC X(513024).   *> one logits row: 128256 float32
FD DF-W2048-FILE RECORDING MODE IS F.
01 DF-W2048-REC  PIC X(8192).     *> one 2048-wide row
FD DF-W512-FILE  RECORDING MODE IS F.
01 DF-W512-REC   PIC X(2048).     *> one 512-wide row
FD DF-W8192-FILE RECORDING MODE IS F.
01 DF-W8192-REC  PIC X(32768).    *> one 8192-wide row
FD DF-ONE-FILE   RECORDING MODE IS F.
01 DF-ONE-REC    PIC X(4).        *> one float32 (the scores/probs triangle)

WORKING-STORAGE SECTION.
*> ---- Argument parsing and run control ------------------------------
01 DF-ARGC              BINARY-LONG.
01 DF-ARGTEXT           PIC X(16).
01 DF-NPOS              BINARY-LONG VALUE 42.   *> positions to run (1..42)
01 DF-OUTDIR            PIC X(200) VALUE "build/forward-dump-out".
01 DF-CMD               PIC X(256).
01 DF-SYS-RC            BINARY-LONG.
01 DF-WPATH             PIC X(256).             *> NUL-padded Weight_File path

*> ---- Loop / index / offset scratch ---------------------------------
01 DF-P                 BINARY-LONG.   *> position, 0..NPOS-1
01 DF-IDX               BINARY-LONG.   *> p+1, 1-based TK-ACC-ID subscript
01 DF-H                 BINARY-LONG.   *> query head, 0..31
01 DF-J                 BINARY-LONG.   *> key index within a head, 1..p+1
01 DF-I                 BINARY-LONG.   *> general element index
01 DF-NKEYS             BINARY-LONG.   *> p+1 causal keys at this position
01 DF-TRI-HEAD          BINARY-LONG.   *> N*(N+1)/2, a head's triangle block
01 DF-TRI-OFF           BINARY-LONG.   *> p*(p+1)/2, entries before position p
01 DF-TRI-TOTAL         BINARY-LONG.   *> 32 * DF-TRI-HEAD
01 DF-CAPBASE           BINARY-LONG.   *> head h source base in FW-ST-SCORES
01 DF-DSTBASE           BINARY-LONG.   *> head h dest base in the triangle buf
01 DF-ROWOFF-BYTES      BINARY-LONG.   *> p * row-byte-width, a dump row offset
01 DF-COPY-BYTES        BINARY-LONG.   *> bytes copied for one capture stage
01 DF-OFF               BINARY-LONG.   *> byte offset into a triangle window

01 DF-TOKEN-ID          BINARY-LONG.
01 DF-POS               BINARY-LONG.
01 DF-FS                PIC XX.
01 DF-PATH              PIC X(256).
01 DF-STAGE-NAME        PIC X(16).

*> ---- Pointers into the capture fields and the stage buffers --------
01 DF-SRC-ADDR          USAGE POINTER.
01 DF-DST-ADDR          USAGE POINTER.
01 DF-STAGE-ADDR        USAGE POINTER.
01 DF-ROW-PTR           USAGE POINTER.

*> ---- This position's logits (FW-TOKEN's output), written row by row -
01 DF-LOGITS-ROW.
   05 DF-LOGITS-EL      COMP-1 OCCURS 128256 TIMES.

*> ---- Accumulated full-tensor stages: [NPOS rows x width], max NPOS 42 ----
01 DF-EMBED.      05 DF-EMBED-EL      COMP-1 OCCURS 86016 TIMES.
01 DF-ATTNNORM.   05 DF-ATTNNORM-EL   COMP-1 OCCURS 86016 TIMES.
01 DF-WQ.         05 DF-WQ-EL         COMP-1 OCCURS 86016 TIMES.
01 DF-WK.         05 DF-WK-EL         COMP-1 OCCURS 21504 TIMES.
01 DF-WV.         05 DF-WV-EL         COMP-1 OCCURS 21504 TIMES.
01 DF-QROPE.      05 DF-QROPE-EL      COMP-1 OCCURS 86016 TIMES.
01 DF-KROPE.      05 DF-KROPE-EL      COMP-1 OCCURS 21504 TIMES.
01 DF-CONTEXT.    05 DF-CONTEXT-EL    COMP-1 OCCURS 86016 TIMES.
01 DF-WO.         05 DF-WO-EL         COMP-1 OCCURS 86016 TIMES.
01 DF-ATTNRESID.  05 DF-ATTNRESID-EL  COMP-1 OCCURS 86016 TIMES.
01 DF-FFNNORM.    05 DF-FFNNORM-EL    COMP-1 OCCURS 86016 TIMES.
01 DF-W1.         05 DF-W1-EL         COMP-1 OCCURS 344064 TIMES.
01 DF-W3.         05 DF-W3-EL         COMP-1 OCCURS 344064 TIMES.
01 DF-SWIGLU.     05 DF-SWIGLU-EL     COMP-1 OCCURS 344064 TIMES.
01 DF-W2.         05 DF-W2-EL         COMP-1 OCCURS 86016 TIMES.
01 DF-FFNRESID.   05 DF-FFNRESID-EL   COMP-1 OCCURS 86016 TIMES.
01 DF-FINALNORM.  05 DF-FINALNORM-EL  COMP-1 OCCURS 86016 TIMES.

*> ---- Accumulated causal triangles: 32 heads x NPOS*(NPOS+1)/2, max 28896 --
01 DF-SCORES.     05 DF-SCORES-EL     COMP-1 OCCURS 28896 TIMES.
01 DF-PROBS.      05 DF-PROBS-EL      COMP-1 OCCURS 28896 TIMES.

*> Caller-side records for the Weight_Loader entries (WL-LOAD / WL-HEADER-
*> SCALARS are reached inside FORWARD; here only WL-LOAD / WL-UNMAP are called).
   COPY "weight-loader.cpy".
*> The EXTERNAL Stage_Capture record FORWARD and ATTENTION fill for layer 0.
   COPY "forward-stages.cpy".
*> The committed, generated acceptance prompt ids (TK-ACC-ID OCCURS 42).
   COPY "acceptance-ids.cpy".

LINKAGE SECTION.
*> PIC X windows SET over capture fields (source) and stage-buffer rows (dest)
*> for the reference-modified raw byte copies; 32768 bytes = the widest row.
01 DF-SRC-XWIN          PIC X(32768).
01 DF-DST-XWIN          PIC X(32768).
*> A window SET over one stage buffer's current row for WRITE FROM.
01 DF-ROWWIN            PIC X(32768).
*> A window SET over a whole triangle buffer for the per-float WRITEs
*> (115584 bytes = 28896 float32, the full 42-position triangle).
01 DF-TRIWIN            PIC X(115584).

PROCEDURE DIVISION.
MAIN.
    PERFORM DF-SETUP
    PERFORM DF-RUN-POSITIONS
    *> The mapping is only needed while FW-TOKEN runs; the dumps below read the
    *> WORKING-STORAGE buffers and the captured triangles, not the weight file.
    CALL "WL-UNMAP" END-CALL
    PERFORM DF-WRITE-DUMPS
    DISPLAY "FORWARD-DUMP: wrote 20 stage dumps for " DF-NPOS
            " positions to " FUNCTION TRIM (DF-OUTDIR)
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ==== setup: args, output dir, load, RoPE tables, cache, capture ====
DF-SETUP.
    *> Optional arg 1: position count (default 42, clamp out-of-range to 42).
    ACCEPT DF-ARGC FROM ARGUMENT-NUMBER
    IF DF-ARGC >= 1
        DISPLAY 1 UPON ARGUMENT-NUMBER
        ACCEPT DF-ARGTEXT FROM ARGUMENT-VALUE
        COMPUTE DF-NPOS = FUNCTION NUMVAL (DF-ARGTEXT)
    END-IF
    IF DF-NPOS < 1 OR DF-NPOS > 42
        MOVE 42 TO DF-NPOS
    END-IF
    *> Optional arg 2: output directory (default build/forward-dump-out).
    IF DF-ARGC >= 2
        DISPLAY 2 UPON ARGUMENT-NUMBER
        ACCEPT DF-OUTDIR FROM ARGUMENT-VALUE
    END-IF
    *> A head's triangle block is N*(N+1)/2 entries (sum of p+1 over p=0..N-1).
    COMPUTE DF-TRI-HEAD = DF-NPOS * (DF-NPOS + 1) / 2

    MOVE SPACES TO DF-CMD
    STRING "mkdir -p " DELIMITED BY SIZE
           FUNCTION TRIM (DF-OUTDIR) DELIMITED BY SIZE
      INTO DF-CMD
    END-STRING
    CALL "SYSTEM" USING DF-CMD RETURNING DF-SYS-RC
    END-CALL

    *> WL-LOAD the committed Weight_File (full structural validation).
    MOVE LOW-VALUES TO DF-WPATH
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
      INTO DF-WPATH
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF DF-WPATH
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "FORWARD-DUMP: WL-LOAD failed, check '"
                FUNCTION TRIM (WL-DIAG-CHECK) "'"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    *> Build the RoPE tables (reads the header scalars through the loader).
    CALL "RP-INIT" END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "FORWARD-DUMP: RP-INIT returned " RETURN-CODE
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    *> Start one fresh sequence; the cache then grows across all positions.
    CALL "KV-RESET" END-CALL
    *> Turn on layer-0 stage capture for this test run only.
    MOVE "Y" TO FW-CAPTURE.

*> ==== run FW-TOKEN per position; write logits rows as we go =========
DF-RUN-POSITIONS.
    MOVE "logits" TO DF-STAGE-NAME
    PERFORM DF-SET-PATH
    OPEN OUTPUT DF-LOG-FILE
    IF DF-FS NOT = "00"
        PERFORM DF-WRITE-FAIL
    END-IF
    PERFORM VARYING DF-P FROM 0 BY 1 UNTIL DF-P > DF-NPOS - 1
        COMPUTE DF-IDX = DF-P + 1
        MOVE TK-ACC-ID (DF-IDX) TO DF-TOKEN-ID
        MOVE DF-P TO DF-POS
        CALL "FW-TOKEN" USING DF-TOKEN-ID DF-POS DF-LOGITS-ROW
        END-CALL
        IF RETURN-CODE NOT = 0
            DISPLAY "FORWARD-DUMP: FW-TOKEN failed at position " DF-P
                    " rc " RETURN-CODE
            MOVE 1 TO RETURN-CODE
            STOP RUN
        END-IF
        WRITE DF-LOG-REC FROM DF-LOGITS-ROW
        IF DF-FS NOT = "00"
            PERFORM DF-WRITE-FAIL
        END-IF
        PERFORM DF-CAPTURE-POSITION
    END-PERFORM
    CLOSE DF-LOG-FILE.

*> ---- copy this position's captured stages into the row buffers -----
DF-CAPTURE-POSITION.
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-EMBED (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-EMBED-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-ATTN-NORM (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-ATTNNORM-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-WQ (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-WQ-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-WK (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-WK-EL (1)
    MOVE 2048 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-WV (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-WV-EL (1)
    MOVE 2048 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-QROPE (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-QROPE-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-KROPE (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-KROPE-EL (1)
    MOVE 2048 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-CONTEXT (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-CONTEXT-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-WO (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-WO-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-ATTN-RESID (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-ATTNRESID-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-FFN-NORM (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-FFNNORM-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-W1 (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-W1-EL (1)
    MOVE 32768 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-W3 (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-W3-EL (1)
    MOVE 32768 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-SWIGLU (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-SWIGLU-EL (1)
    MOVE 32768 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-W2 (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-W2-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-FFN-RESID (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-FFNRESID-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    SET DF-SRC-ADDR TO ADDRESS OF FW-ST-FINAL-NORM (1)
    SET DF-DST-ADDR TO ADDRESS OF DF-FINALNORM-EL (1)
    MOVE 8192 TO DF-COPY-BYTES
    PERFORM DF-CAP-ONE
    PERFORM DF-CAPTURE-TRIANGLE.

*> ---- DF-CAP-ONE: copy one width-DF-COPY-BYTES capture row into row p -
DF-CAP-ONE.
    SET ADDRESS OF DF-SRC-XWIN TO DF-SRC-ADDR
    SET DF-ROW-PTR TO DF-DST-ADDR
    COMPUTE DF-ROWOFF-BYTES = DF-P * DF-COPY-BYTES
    SET DF-ROW-PTR UP BY DF-ROWOFF-BYTES
    SET ADDRESS OF DF-DST-XWIN TO DF-ROW-PTR
    MOVE DF-SRC-XWIN (1:DF-COPY-BYTES) TO DF-DST-XWIN (1:DF-COPY-BYTES).

*> ---- DF-CAPTURE-TRIANGLE: fold this position into the causal triangle ----
*> At position p ATTENTION wrote FW-ST-SCORES/PROBS as 32 heads x (p+1) causal
*> entries, head h based at h*(p+1). The dump is head-major: head h's block is
*> N*(N+1)/2 entries, within it position p starts at p*(p+1)/2 (R9.5).
DF-CAPTURE-TRIANGLE.
    COMPUTE DF-NKEYS = DF-P + 1
    COMPUTE DF-TRI-OFF = DF-P * (DF-P + 1) / 2
    PERFORM VARYING DF-H FROM 0 BY 1 UNTIL DF-H > 31
        COMPUTE DF-CAPBASE = DF-H * DF-NKEYS
        COMPUTE DF-DSTBASE = DF-H * DF-TRI-HEAD + DF-TRI-OFF
        PERFORM VARYING DF-J FROM 1 BY 1 UNTIL DF-J > DF-NKEYS
            MOVE FW-ST-SCORES (DF-CAPBASE + DF-J)
              TO DF-SCORES-EL (DF-DSTBASE + DF-J)
            MOVE FW-ST-PROBS (DF-CAPBASE + DF-J)
              TO DF-PROBS-EL (DF-DSTBASE + DF-J)
        END-PERFORM
    END-PERFORM.

*> ==== write the remaining 19 dumps in the Oracle Stage order ========
DF-WRITE-DUMPS.
    MOVE "embeddings" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-EMBED-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "attn_norm" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-ATTNNORM-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "wq" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-WQ-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "wk" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-WK-EL (1)
    PERFORM DF-EMIT-512
    MOVE "wv" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-WV-EL (1)
    PERFORM DF-EMIT-512
    MOVE "q_rope" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-QROPE-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "k_rope" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-KROPE-EL (1)
    PERFORM DF-EMIT-512
    MOVE "attn_scores" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-SCORES-EL (1)
    PERFORM DF-EMIT-TRIANGLE
    MOVE "attn_probs" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-PROBS-EL (1)
    PERFORM DF-EMIT-TRIANGLE
    MOVE "attn_context" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-CONTEXT-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "wo" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-WO-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "attn_residual" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-ATTNRESID-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "ffn_norm" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-FFNNORM-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "w1" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-W1-EL (1)
    PERFORM DF-EMIT-8192
    MOVE "w3" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-W3-EL (1)
    PERFORM DF-EMIT-8192
    MOVE "swiglu" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-SWIGLU-EL (1)
    PERFORM DF-EMIT-8192
    MOVE "w2" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-W2-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "ffn_residual" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-FFNRESID-EL (1)
    PERFORM DF-EMIT-2048
    MOVE "final_norm" TO DF-STAGE-NAME
    SET DF-STAGE-ADDR TO ADDRESS OF DF-FINALNORM-EL (1)
    PERFORM DF-EMIT-2048.

*> ---- DF-EMIT-2048: write NPOS rows of 2048 float32 from DF-STAGE-ADDR ----
DF-EMIT-2048.
    PERFORM DF-SET-PATH
    OPEN OUTPUT DF-W2048-FILE
    IF DF-FS NOT = "00"
        PERFORM DF-WRITE-FAIL
    END-IF
    PERFORM VARYING DF-P FROM 0 BY 1 UNTIL DF-P > DF-NPOS - 1
        SET DF-ROW-PTR TO DF-STAGE-ADDR
        COMPUTE DF-ROWOFF-BYTES = DF-P * 8192
        SET DF-ROW-PTR UP BY DF-ROWOFF-BYTES
        SET ADDRESS OF DF-ROWWIN TO DF-ROW-PTR
        WRITE DF-W2048-REC FROM DF-ROWWIN (1:8192)
        IF DF-FS NOT = "00"
            PERFORM DF-WRITE-FAIL
        END-IF
    END-PERFORM
    CLOSE DF-W2048-FILE.

*> ---- DF-EMIT-512: write NPOS rows of 512 float32 -------------------
DF-EMIT-512.
    PERFORM DF-SET-PATH
    OPEN OUTPUT DF-W512-FILE
    IF DF-FS NOT = "00"
        PERFORM DF-WRITE-FAIL
    END-IF
    PERFORM VARYING DF-P FROM 0 BY 1 UNTIL DF-P > DF-NPOS - 1
        SET DF-ROW-PTR TO DF-STAGE-ADDR
        COMPUTE DF-ROWOFF-BYTES = DF-P * 2048
        SET DF-ROW-PTR UP BY DF-ROWOFF-BYTES
        SET ADDRESS OF DF-ROWWIN TO DF-ROW-PTR
        WRITE DF-W512-REC FROM DF-ROWWIN (1:2048)
        IF DF-FS NOT = "00"
            PERFORM DF-WRITE-FAIL
        END-IF
    END-PERFORM
    CLOSE DF-W512-FILE.

*> ---- DF-EMIT-8192: write NPOS rows of 8192 float32 -----------------
DF-EMIT-8192.
    PERFORM DF-SET-PATH
    OPEN OUTPUT DF-W8192-FILE
    IF DF-FS NOT = "00"
        PERFORM DF-WRITE-FAIL
    END-IF
    PERFORM VARYING DF-P FROM 0 BY 1 UNTIL DF-P > DF-NPOS - 1
        SET DF-ROW-PTR TO DF-STAGE-ADDR
        COMPUTE DF-ROWOFF-BYTES = DF-P * 32768
        SET DF-ROW-PTR UP BY DF-ROWOFF-BYTES
        SET ADDRESS OF DF-ROWWIN TO DF-ROW-PTR
        WRITE DF-W8192-REC FROM DF-ROWWIN (1:32768)
        IF DF-FS NOT = "00"
            PERFORM DF-WRITE-FAIL
        END-IF
    END-PERFORM
    CLOSE DF-W8192-FILE.

*> ---- DF-EMIT-TRIANGLE: write the 32*N*(N+1)/2 causal entries --------
*> A COMP-1 is written as its 4 raw bytes through a PIC X window; a MOVE of a
*> COMP-1 to a PIC X item would convert it to text and corrupt the dump.
DF-EMIT-TRIANGLE.
    PERFORM DF-SET-PATH
    OPEN OUTPUT DF-ONE-FILE
    IF DF-FS NOT = "00"
        PERFORM DF-WRITE-FAIL
    END-IF
    COMPUTE DF-TRI-TOTAL = 32 * DF-TRI-HEAD
    SET ADDRESS OF DF-TRIWIN TO DF-STAGE-ADDR
    PERFORM VARYING DF-I FROM 1 BY 1 UNTIL DF-I > DF-TRI-TOTAL
        COMPUTE DF-OFF = (DF-I - 1) * 4 + 1
        MOVE DF-TRIWIN (DF-OFF:4) TO DF-ONE-REC
        WRITE DF-ONE-REC
        IF DF-FS NOT = "00"
            PERFORM DF-WRITE-FAIL
        END-IF
    END-PERFORM
    CLOSE DF-ONE-FILE.

*> ---- DF-SET-PATH: DF-PATH = <out-dir>/<stage>.bin ------------------
DF-SET-PATH.
    MOVE SPACES TO DF-PATH
    STRING FUNCTION TRIM (DF-OUTDIR) DELIMITED BY SIZE
           "/" DELIMITED BY SIZE
           FUNCTION TRIM (DF-STAGE-NAME) DELIMITED BY SIZE
           ".bin" DELIMITED BY SIZE
      INTO DF-PATH
    END-STRING.

*> ---- DF-WRITE-FAIL: report the failing Stage and exit non-zero (R9.8) ----
DF-WRITE-FAIL.
    DISPLAY "FORWARD-DUMP: cannot write stage "
            FUNCTION TRIM (DF-STAGE-NAME) " to "
            FUNCTION TRIM (DF-PATH) " (file status " DF-FS ")"
    MOVE 1 TO RETURN-CODE
    STOP RUN.
