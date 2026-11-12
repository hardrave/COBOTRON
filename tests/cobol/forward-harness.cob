*> tests/cobol/forward-harness.cob -> build/forward-harness
*> The PBT probe driver the hypothesis property tests feed generated inputs
*> to, the same env-var-path, one-case-per-run idiom as the M2/M3/M4
*> harnesses. It CALLs only the forward-pass operator program-ids (RN-/RP-/
*> KV-/AT-/FN-/FW-) and BL-GEMV, never a libc/OpenBLAS symbol directly, so
*> the FFI_Audit classifies every CALL target as a COBOL program-id.
*>
*> M5 task 2.1 implements the `rmsnorm` mode; task 3.1 adds the `rope-tables`
*> and `rope-noload` modes; task 3.2 adds the `rope` and `rope-noinit` modes;
*> task 4.1 adds the `kv` mode (a full KV_Cache round-trip / reset /
*> out-of-range scenario, documented at DO-KV below); task 5.1 adds the
*> `attention` mode (two synthetic AT-ATTEND sub-scenarios, documented at
*> DO-ATTENTION below); task 6.1 adds the `ffn` mode (one FN-SWIGLU call over
*> an 8192-channel gate/up pair, documented at DO-FFN below); task 7.1 adds the
*> `forward` mode (one FW-TOKEN at a position, the full stage dump, documented
*> at DO-FORWARD below); task 7.2 adds the `forward-noload` and `forward-reject`
*> modes (the Forward_Pass rejection scenarios, documented at DO-FORWARD-NOLOAD
*> and DO-FORWARD-REJECT below). Any mode not in the dispatch falls through to
*> the unimplemented-mode path (DISPLAY + non-zero exit), so an attempt to drive
*> an unfinished mode fails loudly.
*>
*> The `rope` and `rope-noinit` modes reuse the standard record, reading the
*> position from FH-IN-LEN and the 64-wide head from the first 64 elements of
*> FH-IN-VEC1, and reporting the RP-ROTATE Result_Code in FH-OUT-STATUS with
*> the rotated head (or the unchanged head on a -1 reject) in the first 64
*> elements of FH-OUT-VEC. `rope` WL-LOADs and RP-INITs first so the genuine
*> RoPE_Tables back the rotation; `rope-noinit` does neither, so RP-READY is
*> still zero and RP-ROTATE must reject (R3.8). Python packs the head into
*> FH-IN-VEC1 and the position into the i32 `len` field of the record below.
*>
*> File paths come from the environment:
*>   COBOTRON_HARNESS_IN   binary input record  (read)
*>   COBOTRON_HARNESS_OUT  binary output record (written)
*>
*> The `rope-tables` mode does not write the standard output record; it writes
*> the full RoPE cos/sin tables (2 x 2048 x 32 float32 = 524,288 bytes) to
*> COBOTRON_HARNESS_OUT as a Raw_Float32_Dump: the whole cosine table (2048 x
*> 32, position-major) followed by the whole sine table. It WL-LOADs the
*> committed Weight_File, CALLs RP-INIT, then writes RP-COS then RP-SIN. The
*> `rope-noload` mode calls RP-INIT with no load active and reports the pre-init
*> guard in the standard output record (status = RP-INIT Result_Code, element 1
*> = 1 if RP-READY became "Y" else 0).
*>
*> The input and output files are single fixed-length records of raw native
*> little-endian bytes (ORGANIZATION SEQUENTIAL, RECORDING MODE F), no record
*> prefix or newline; the Python driver packs/unpacks with struct "<".
*>
*> `rmsnorm` input record (16416 bytes):
*>   mode    bytes[16]        "rmsnorm" space-padded
*>   eps     f64 (COMP-2)     RMSNorm epsilon passed as RN-EPS
*>   len     i32 (BINARY-LONG) RN-LEN passed to RN-NORM (2048, or != 2048 to
*>                            exercise the length-reject path)
*>   fill    f32 (COMP-1)     sentinel prefilled into RN-OUT before the call,
*>                            so the reject path's "output unchanged" is
*>                            observable (every output stays `fill`)
*>   in      f32[2048]        the RN-IN input vector
*>   weight  f32[2048]        the RN-WEIGHT weight vector
*> Python: struct.pack("<16s d i f" + "f"*2048 + "f"*2048, mode, eps, len,
*>   fill, *in_vec, *weight_vec)
*>
*> `rmsnorm` output record (8196 bytes):
*>   status  i32 (BINARY-LONG) the RN-NORM Result_Code (0 or -1)
*>   out     f32[2048]        RN-OUT after the call (all `fill` on reject)
*> Python: struct.unpack("<i" + "f"*2048, data)
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) is raw
*>    bytes with no length prefix or newline, so Python and COBOL exchange the
*>    record byte-for-byte via struct "<".
*>  - A group MOVE of FH-IN-VEC1 (a COMP-1 OCCURS 2048 group, 8192 bytes) into
*>    RN-IN copies the float row bit-for-bit, matched by shape and size.
*>  - RN-OUT is prefilled with the sentinel before the CALL so a -1 return
*>    (no write) leaves an observable, unchanged output for the reject test.
*>  - MOVE RETURN-CODE TO FH-OUT-STATUS captures the operator's Result_Code
*>    before any later statement overwrites RETURN-CODE.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit status
*>    0 (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. FORWARD-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT FH-IN-FILE ASSIGN TO FH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS FH-IN-FS.
    SELECT FH-OUT-FILE ASSIGN TO FH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS FH-OUT-FS.
    *> The `rope-tables` dump target: the same COBOTRON_HARNESS_OUT path, a
    *> separate FD with a 262,144-byte fixed record (one table half per WRITE).
    *> Only one of FH-OUT-FILE / FH-TAB-FILE is ever opened in a given run.
    SELECT FH-TAB-FILE ASSIGN TO FH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS FH-OUT-FS.
    *> The `forward` dump target: the same COBOTRON_HARNESS_OUT path, a
    *> separate FD with one 707,840-byte fixed record holding every captured
    *> layer-0 stage, final_norm and the 128256 logits (one WRITE).
    SELECT FH-FWD-FILE ASSIGN TO FH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS FH-OUT-FS.

DATA DIVISION.
FILE SECTION.
FD FH-IN-FILE
   RECORDING MODE IS F.
01 FH-IN-REC.
   05 FH-IN-MODE        PIC X(16).
   05 FH-IN-EPS         COMP-2.
   05 FH-IN-LEN         BINARY-LONG.
   05 FH-IN-FILL        COMP-1.
*> The `kv` mode reuses the same fixed record: FH-IN-LEN is the layer and this
*> redefine of the 4-byte fill reads a second integer, the position, so no FD
*> change is needed. Other modes pack a float there and never touch FH-IN-POS.
   05 FH-IN-POS REDEFINES FH-IN-FILL BINARY-LONG.
   05 FH-IN-VEC1.
      10 FH-IN-VEC1-EL  COMP-1 OCCURS 2048 TIMES.
   05 FH-IN-VEC2.
      10 FH-IN-VEC2-EL  COMP-1 OCCURS 2048 TIMES.

FD FH-OUT-FILE
   RECORDING MODE IS F.
01 FH-OUT-REC.
   05 FH-OUT-STATUS     BINARY-LONG.
   05 FH-OUT-VEC.
      10 FH-OUT-VEC-EL  COMP-1 OCCURS 2048 TIMES.

*> One half (cosine or sine) of the RoPE tables: 2048 x 32 float32 bytes,
*> written as one fixed-length record. Two WRITEs (cos then sin) make the
*> 524,288-byte dump the `rope-tables` mode produces.
FD FH-TAB-FILE
   RECORDING MODE IS F.
01 FH-TAB-REC           PIC X(262144).

*> The `forward` dump record: the captured layer-0 stages (in Oracle order),
*> the whole-model final_norm, and the 128256 logits, contiguous little-endian
*> float32, 176,960 floats = 707,840 bytes, no header. The `forward` mode
*> assembles the matching FH-FWD-BUF group below and WRITEs it once; the
*> test_forward_pos0 Python driver reads it with np.fromfile and slices it by
*> the documented stage offsets. scores/probs carry only the 32 causal entries
*> (32 heads x 1 key) a single-position (pos 0) forward produces.
FD FH-FWD-FILE
   RECORDING MODE IS F.
01 FH-FWD-REC           PIC X(707840).

WORKING-STORAGE SECTION.
01 FH-IN-PATH           PIC X(256).
01 FH-OUT-PATH          PIC X(256).
01 FH-IN-FS             PIC XX.
01 FH-OUT-FS            PIC XX.
01 FH-I                 BINARY-LONG.
*> "Y" until a self-managed-output mode (rope-tables) clears it, so MAIN skips
*> the standard FH-OUT-REC write for that mode.
01 FH-STD-OUT           PIC X VALUE "Y".
*> NUL-terminated path to the committed Weight_File for the rope-tables load.
01 FH-WPATH             PIC X(256).
*> Deliberately out-of-range layer/position holders for the `kv` mode probes,
*> passed BY REFERENCE to KV-STORE / KV-READ (COBOL matches args by position).
01 FH-OOBL              BINARY-LONG.
01 FH-OOBP              BINARY-LONG.
*> `attention` mode scratch: P cached positions, the GQA sub-mode flag, the
*> per-position key index, and the derived query position (P-1).
01 FH-P                 BINARY-LONG.
01 FH-GQA               BINARY-LONG.
01 FH-K                 BINARY-LONG.
01 FH-QPOS              BINARY-LONG.

*> `forward-noload` / `forward-reject` scratch (task 7.2). FH-SENT is the
*> distinctive float32 sentinel prefilled into every logit before a FW-TOKEN
*> call, so "no logits were written" is observable as "every logit still
*> equals FH-SENT" after a rejection. FH-UNTOUCHED / FH-UNCHG are the per-call
*> result flags (1 = logits untouched / KV unchanged). FH-N is the reject
*> batch size, FH-J its index, FH-EXP a comparison temp for the known KV row.
*> FH-C-* count, over the batch, the position cases and the token cases that
*> rejected (-1), left the logits untouched, and left the KV cache unchanged.
01 FH-SENT              COMP-1 VALUE -987654.0.
01 FH-UNTOUCHED         BINARY-LONG.
01 FH-UNCHG             BINARY-LONG.
01 FH-N                 BINARY-LONG.
01 FH-J                 BINARY-LONG.
01 FH-EXP               BINARY-LONG.
01 FH-C-POS-REJ         BINARY-LONG.
01 FH-C-POS-LOG         BINARY-LONG.
01 FH-C-POS-KV          BINARY-LONG.
01 FH-C-TOK-REJ         BINARY-LONG.
01 FH-C-TOK-LOG         BINARY-LONG.
01 FH-C-TOK-KV          BINARY-LONG.

*> Determinism scratch (task 7.2, R8.7): FH-DET-RC1/RC2 are the two FW-TOKEN
*> Result_Codes (expect 0), FH-DET-DIFF the count of logits that differed
*> between the two runs (expect 0). FH-DET-SAVE holds the first run's logits
*> while the second run overwrites FW-LOGITS, so the two can be compared.
01 FH-DET-RC1           BINARY-LONG.
01 FH-DET-RC2           BINARY-LONG.
01 FH-DET-DIFF          BINARY-LONG.
01 FH-DET-SAVE.
   05 FH-DET-SAVE-EL    COMP-1 OCCURS 128256 TIMES.

*> `forward` mode: the assembled dump, each stage a group so a group MOVE
*> fills it. The order and widths are the format test_forward_pos0 reads.
01 FH-FWD-BUF.
   05 FO-EMBED.
      10 FO-EMBED-EL        COMP-1 OCCURS 2048 TIMES.
   05 FO-ATTN-NORM.
      10 FO-ATTN-NORM-EL    COMP-1 OCCURS 2048 TIMES.
   05 FO-WQ.
      10 FO-WQ-EL           COMP-1 OCCURS 2048 TIMES.
   05 FO-WK.
      10 FO-WK-EL           COMP-1 OCCURS 512 TIMES.
   05 FO-WV.
      10 FO-WV-EL           COMP-1 OCCURS 512 TIMES.
   05 FO-QROPE.
      10 FO-QROPE-EL        COMP-1 OCCURS 2048 TIMES.
   05 FO-KROPE.
      10 FO-KROPE-EL        COMP-1 OCCURS 512 TIMES.
   05 FO-SCORES.
      10 FO-SCORES-EL       COMP-1 OCCURS 32 TIMES.
   05 FO-PROBS.
      10 FO-PROBS-EL        COMP-1 OCCURS 32 TIMES.
   05 FO-CONTEXT.
      10 FO-CONTEXT-EL      COMP-1 OCCURS 2048 TIMES.
   05 FO-WO.
      10 FO-WO-EL           COMP-1 OCCURS 2048 TIMES.
   05 FO-ATTN-RESID.
      10 FO-ATTN-RESID-EL   COMP-1 OCCURS 2048 TIMES.
   05 FO-FFN-NORM.
      10 FO-FFN-NORM-EL     COMP-1 OCCURS 2048 TIMES.
   05 FO-W1.
      10 FO-W1-EL           COMP-1 OCCURS 8192 TIMES.
   05 FO-W3.
      10 FO-W3-EL           COMP-1 OCCURS 8192 TIMES.
   05 FO-SWIGLU.
      10 FO-SWIGLU-EL       COMP-1 OCCURS 8192 TIMES.
   05 FO-W2.
      10 FO-W2-EL           COMP-1 OCCURS 2048 TIMES.
   05 FO-FFN-RESID.
      10 FO-FFN-RESID-EL    COMP-1 OCCURS 2048 TIMES.
   05 FO-FINAL-NORM.
      10 FO-FINAL-NORM-EL   COMP-1 OCCURS 2048 TIMES.
   05 FO-LOGITS.
      10 FO-LOGITS-EL       COMP-1 OCCURS 128256 TIMES.

*> Caller-side argument records for the operator entries and the loader.
   COPY "forward.cpy".
   COPY "weight-loader.cpy".
*> The EXTERNAL RoPE_Tables RP-INIT fills and this harness reads out.
   COPY "rope.cpy".
*> The EXTERNAL Stage_Capture record: the `attention` mode sets FW-CAPTURE and
*> reads the captured FW-ST-PROBS back out after AT-ATTEND.
   COPY "forward-stages.cpy".

LINKAGE SECTION.
*> A PIC X window the harness points at one table half (RP-COS or RP-SIN) so a
*> single WRITE FROM copies the 262,144 contiguous bytes to the dump file.
01 FH-TAB-WIN           PIC X(262144).
*> A COMP-1 OCCURS 512 window the `kv` mode lays over a KV-READ key/value
*> pointer to read the stored 512-float row with no copy.
01 FH-KV-WIN.
   05 FH-KV-WIN-EL      COMP-1 OCCURS 512 TIMES.
*> A COMP-1 window the `forward` mode points at each bare-OCCURS Stage_Capture
*> field (FW-ST-...) so a group MOVE copies the stage into the dump buffer. It
*> is 8192 floats, the widest stage; a MOVE into a narrower FO-... group copies
*> only that group's bytes, so the extra window extent is never read.
01 FH-SRC-WIN.
   05 FH-SRC-WIN-EL     COMP-1 OCCURS 8192 TIMES.

PROCEDURE DIVISION.
MAIN.
    ACCEPT FH-IN-PATH  FROM ENVIRONMENT "COBOTRON_HARNESS_IN"
    ACCEPT FH-OUT-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_OUT"
    OPEN INPUT FH-IN-FILE
    IF FH-IN-FS NOT = "00"
        DISPLAY "forward-harness: cannot open input " FH-IN-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ FH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE FH-IN-FILE

    INITIALIZE FH-OUT-REC

    EVALUATE FH-IN-MODE
        WHEN "rmsnorm"      PERFORM DO-RMSNORM
        WHEN "rope-tables"  PERFORM DO-ROPE-TABLES
        WHEN "rope-noload"  PERFORM DO-ROPE-NOLOAD
        WHEN "rope"         PERFORM DO-ROPE
        WHEN "rope-noinit"  PERFORM DO-ROPE-NOINIT
        WHEN "kv"           PERFORM DO-KV
        WHEN "attention"    PERFORM DO-ATTENTION
        WHEN "ffn"          PERFORM DO-FFN
        WHEN "forward"      PERFORM DO-FORWARD
        WHEN "forward-noload" PERFORM DO-FORWARD-NOLOAD
        WHEN "forward-reject" PERFORM DO-FORWARD-REJECT
        WHEN OTHER
            DISPLAY "forward-harness: unimplemented mode '"
                    FUNCTION TRIM (FH-IN-MODE) "'"
            MOVE 1 TO RETURN-CODE
            STOP RUN
    END-EVALUATE

    *> Modes that manage their own output (rope-tables) clear FH-STD-OUT, so
    *> the standard FH-OUT-REC write below runs only for the record modes.
    IF FH-STD-OUT = "Y"
        OPEN OUTPUT FH-OUT-FILE
        IF FH-OUT-FS NOT = "00"
            DISPLAY "forward-harness: cannot open output " FH-OUT-PATH
            MOVE 1 TO RETURN-CODE
            STOP RUN
        END-IF
        WRITE FH-OUT-REC
        END-WRITE
        CLOSE FH-OUT-FILE
    END-IF
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- rmsnorm: normalize FH-IN-VEC1 by FH-IN-VEC2 via RN-NORM -------
DO-RMSNORM.
    MOVE FH-IN-EPS TO RN-EPS
    MOVE FH-IN-LEN TO RN-LEN
    MOVE FH-IN-VEC1 TO RN-IN
    MOVE FH-IN-VEC2 TO RN-WEIGHT
    *> Prefill the output with the sentinel so the length-reject path's
    *> "output unchanged" is observable in the written record.
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 2048
        MOVE FH-IN-FILL TO RN-OUT-EL (FH-I)
    END-PERFORM
    CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-STATUS
    MOVE RN-OUT TO FH-OUT-VEC.

*> ---- rope-tables: WL-LOAD, RP-INIT, dump the full cos/sin tables ----
*> Writes RP-COS (2048 x 32 float32) then RP-SIN to COBOTRON_HARNESS_OUT, so
*> the file is the Oracle --rope-table-ref [2, 2048, 32] array's bytes.
DO-ROPE-TABLES.
    MOVE LOW-VALUES TO FH-WPATH
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO FH-WPATH
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF FH-WPATH
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: rope-tables WL-LOAD failed, check '"
                FUNCTION TRIM (WL-DIAG-CHECK) "'"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    CALL "RP-INIT"
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: rope-tables RP-INIT returned " RETURN-CODE
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    OPEN OUTPUT FH-TAB-FILE
    IF FH-OUT-FS NOT = "00"
        DISPLAY "forward-harness: cannot open table output " FH-OUT-PATH
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    *> Point the window at the first cosine element and write all 262,144
    *> contiguous bytes, then the same for the sine table.
    SET ADDRESS OF FH-TAB-WIN TO ADDRESS OF RP-COS-EL (1, 1)
    WRITE FH-TAB-REC FROM FH-TAB-WIN
    END-WRITE
    SET ADDRESS OF FH-TAB-WIN TO ADDRESS OF RP-SIN-EL (1, 1)
    WRITE FH-TAB-REC FROM FH-TAB-WIN
    END-WRITE
    CLOSE FH-TAB-FILE
    CALL "WL-UNMAP" END-CALL
    *> This mode wrote its own output; MAIN must not write FH-OUT-REC.
    MOVE "N" TO FH-STD-OUT.

*> ---- rope-noload: the pre-init guard (RP-INIT with no load) ---------
*> No WL-LOAD, so WL-HEADER-SCALARS reports "no load" and RP-INIT must return
*> -1 and leave RP-READY not-ready. Report both in the standard record.
DO-ROPE-NOLOAD.
    CALL "RP-INIT"
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-STATUS
    IF RP-READY = "Y"
        MOVE 1 TO FH-OUT-VEC-EL (1)
    ELSE
        MOVE 0 TO FH-OUT-VEC-EL (1)
    END-IF.

*> ---- rope: rotate one head at a position through the real tables ----
*> WL-LOAD + RP-INIT so RP-ROTATE reads the genuine RoPE_Tables, then rotate
*> the head in FH-IN-VEC1(1..64) at position FH-IN-LEN. The standard record
*> carries the RP-ROTATE Result_Code in FH-OUT-STATUS and the rotated head in
*> FH-OUT-VEC(1..64); a reject (-1) leaves the head as input, so the property
*> test sees "head unchanged". Used by Property 3 (per-pair norm) and 4
*> (position-0 identity), and the out-of-range half of Property 5.
DO-ROPE.
    MOVE LOW-VALUES TO FH-WPATH
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO FH-WPATH
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF FH-WPATH
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: rope WL-LOAD failed, check '"
                FUNCTION TRIM (WL-DIAG-CHECK) "'"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    CALL "RP-INIT"
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: rope RP-INIT returned " RETURN-CODE
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    PERFORM DO-ROPE-APPLY
    CALL "WL-UNMAP" END-CALL.

*> ---- rope-noinit: RP-ROTATE with the tables never initialized -------
*> No WL-LOAD and no RP-INIT, so the EXTERNAL RP-READY is still binary zeros
*> (an EXTERNAL item carries no VALUE and starts zero). RP-ROTATE must reject
*> with -1 and leave the head unchanged (R3.8). Used by the uninitialized-
*> tables half of Property 5.
DO-ROPE-NOINIT.
    PERFORM DO-ROPE-APPLY.

*> ---- shared: copy the head in, rotate at FH-IN-LEN, copy it back ----
DO-ROPE-APPLY.
    MOVE FH-IN-LEN TO RP-POS
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 64
        MOVE FH-IN-VEC1-EL (FH-I) TO RP-HEAD-EL (FH-I)
    END-PERFORM
    CALL "RP-ROTATE" USING RP-HEAD RP-POS
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-STATUS
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 64
        MOVE RP-HEAD-EL (FH-I) TO FH-OUT-VEC-EL (FH-I)
    END-PERFORM.

*> ---- kv: a full KV_Cache round-trip / reset / out-of-range scenario -
*> The whole scenario runs in this one process because the cache lives in
*> KV-CACHE's WORKING-STORAGE and does not survive between harness runs. The
*> layer comes from FH-IN-LEN, the position from FH-IN-POS (the redefine of the
*> fill field), the 512-float key from FH-IN-VEC1(1..512) and the value from
*> FH-IN-VEC2(1..512). The scenario, in order: reset; store the valid row;
*> four out-of-range store probes (layer 16 / -1, position 2048 / -1) that must
*> all be rejected without touching the stored row; two out-of-range read
*> probes that must be rejected with NULL pointers; the valid read (which,
*> coming after the out-of-range probes, proves both the round-trip and that
*> the stored row is intact); then a second reset and a read of the same slot,
*> which must now return nothing.
*>
*> Output record (standard FH-OUT-REC): FH-OUT-STATUS is the valid-store
*> Result_Code; FH-OUT-VEC holds, as COMP-1 (-1 and 0 are exact in float32):
*>   (1..512)    the read-back key row (valid read)
*>   (513..1024) the read-back value row (valid read)
*>   (1025) reset Result_Code              expect 0
*>   (1026) valid-store Result_Code        expect 0
*>   (1027) oob-store layer 16             expect -1
*>   (1028) oob-store layer -1             expect -1
*>   (1029) oob-store position 2048        expect -1
*>   (1030) oob-store position -1          expect -1
*>   (1031) oob-read  layer 16             expect -1
*>   (1032) oob-read  position 2048        expect -1
*>   (1033) valid-read Result_Code         expect 0
*>   (1034) second-reset Result_Code       expect 0
*>   (1035) read-after-reset Result_Code   expect -1
*>   (1036) 1 if both oob-read pointers were NULL, else 0
DO-KV.
    MOVE FH-IN-LEN TO KV-LAYER
    MOVE FH-IN-POS TO KV-POS
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
        MOVE FH-IN-VEC1-EL (FH-I) TO KV-KVEC-EL (FH-I)
        MOVE FH-IN-VEC2-EL (FH-I) TO KV-VVEC-EL (FH-I)
    END-PERFORM

    *> reset, then store the one valid row
    CALL "KV-RESET" END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1025)
    CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1026)
    MOVE RETURN-CODE TO FH-OUT-STATUS

    *> out-of-range store probes: each must store nothing and return -1
    MOVE 16 TO FH-OOBL
    MOVE KV-POS TO FH-OOBP
    CALL "KV-STORE" USING FH-OOBL FH-OOBP KV-KVEC KV-VVEC
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1027)
    MOVE -1 TO FH-OOBL
    CALL "KV-STORE" USING FH-OOBL FH-OOBP KV-KVEC KV-VVEC
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1028)
    MOVE KV-LAYER TO FH-OOBL
    MOVE 2048 TO FH-OOBP
    CALL "KV-STORE" USING FH-OOBL FH-OOBP KV-KVEC KV-VVEC
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1029)
    MOVE -1 TO FH-OOBP
    CALL "KV-STORE" USING FH-OOBL FH-OOBP KV-KVEC KV-VVEC
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1030)

    *> out-of-range read probes: each must return -1 with NULL pointers
    MOVE 16 TO FH-OOBL
    MOVE KV-POS TO FH-OOBP
    CALL "KV-READ" USING FH-OOBL FH-OOBP KV-KEY-PTR KV-VAL-PTR
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1031)
    IF KV-KEY-PTR = NULL AND KV-VAL-PTR = NULL
        MOVE 1 TO FH-OUT-VEC-EL (1036)
    ELSE
        MOVE 0 TO FH-OUT-VEC-EL (1036)
    END-IF
    MOVE KV-LAYER TO FH-OOBL
    MOVE 2048 TO FH-OOBP
    CALL "KV-READ" USING FH-OOBL FH-OOBP KV-KEY-PTR KV-VAL-PTR
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1032)

    *> valid read: proves the round-trip and that the row survived the probes
    CALL "KV-READ" USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1033)
    IF RETURN-CODE = 0
        SET ADDRESS OF FH-KV-WIN TO KV-KEY-PTR
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
            MOVE FH-KV-WIN-EL (FH-I) TO FH-OUT-VEC-EL (FH-I)
        END-PERFORM
        SET ADDRESS OF FH-KV-WIN TO KV-VAL-PTR
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
            MOVE FH-KV-WIN-EL (FH-I) TO FH-OUT-VEC-EL (FH-I + 512)
        END-PERFORM
    END-IF

    *> reset again, then read the same slot: must now return nothing
    CALL "KV-RESET" END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1034)
    CALL "KV-READ" USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-VEC-EL (1035).

*> ---- attention: AT-ATTEND over a synthetic layer-0 KV cache ---------
*> Two synthetic sub-scenarios, chosen by FH-IN-POS (the GQA flag), both
*> seeding the KV_Cache directly (no weights, no RoPE -- AT-ATTEND only reads
*> the cache and the query) and running AT-ATTEND for layer 0:
*>
*>   softmax sub-mode (FH-IN-POS = 0), for the softmax properties (P6, P7):
*>     FH-IN-LEN = P (1..32) cached positions; FH-IN-VEC1(1..P) = P raw target
*>     scores s_0..s_{P-1}. Query head 0 is set to the unit vector along dim 0
*>     (AT-Q element 1 = 1, rest 0) and each cached position k's key row is
*>     built so kv head 0's dim-0 element is 8*s_k (every other key element 0);
*>     then AT-ATTEND's score for query head 0 against key k is
*>     0.125 * (1 * 8*s_k) = s_k, so Python controls the exact scores. Value
*>     rows are zero. With FW-CAPTURE on and layer 0, AT-ATTEND records query
*>     head 0's P causal probabilities at FW-ST-PROBS(1..P); the harness copies
*>     them to FH-OUT-VEC(1..P). FH-OUT-STATUS = the AT-ATTEND Result_Code.
*>
*>   GQA sub-mode (FH-IN-POS = 1), for the GQA head-mapping property (P8):
*>     one cached position (P forced to 1); FH-IN-VEC2(1..512) = the single
*>     value row (8 kv heads x 64, distinguishable per head). Key row and query
*>     are zero. With one cached position softmax gives probability 1, so the
*>     context of query head Q is exactly the value of kv head (Q-1)/4+1. The
*>     harness copies the whole 2048-wide context to FH-OUT-VEC(1..2048) so
*>     Python can check query head Q drew kv head (Q-1)/4+1's value.
DO-ATTENTION.
    MOVE FH-IN-LEN TO FH-P
    MOVE FH-IN-POS TO FH-GQA
    MOVE "Y" TO FW-CAPTURE
    CALL "KV-RESET" END-CALL
    MOVE 0 TO KV-LAYER
    MOVE 0 TO AT-LAYER
    IF FH-GQA = 1
        *> GQA sub-mode: one cached position, zero query and key, the value
        *> row from VEC2. Context head Q = value of kv head (Q-1)/4+1.
        MOVE 1 TO FH-P
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 2048
            MOVE 0 TO AT-Q-EL (FH-I)
        END-PERFORM
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
            MOVE 0 TO KV-KVEC-EL (FH-I)
            MOVE FH-IN-VEC2-EL (FH-I) TO KV-VVEC-EL (FH-I)
        END-PERFORM
        MOVE 0 TO KV-POS
        CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
        END-CALL
        MOVE 0 TO AT-POS
        CALL "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT
        END-CALL
        MOVE RETURN-CODE TO FH-OUT-STATUS
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 2048
            MOVE AT-CONTEXT-EL (FH-I) TO FH-OUT-VEC-EL (FH-I)
        END-PERFORM
    ELSE
        *> softmax sub-mode: unit query head 0, P key rows carrying the target
        *> scores, zero value rows; read query head 0's probabilities back.
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 2048
            MOVE 0 TO AT-Q-EL (FH-I)
        END-PERFORM
        MOVE 1 TO AT-Q-EL (1)
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
            MOVE 0 TO KV-VVEC-EL (FH-I)
        END-PERFORM
        PERFORM VARYING FH-K FROM 0 BY 1 UNTIL FH-K > FH-P - 1
            PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
                MOVE 0 TO KV-KVEC-EL (FH-I)
            END-PERFORM
            COMPUTE KV-KVEC-EL (1) = 8.0 * FH-IN-VEC1-EL (FH-K + 1)
            MOVE FH-K TO KV-POS
            CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
            END-CALL
        END-PERFORM
        COMPUTE FH-QPOS = FH-P - 1
        MOVE FH-QPOS TO AT-POS
        CALL "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT
        END-CALL
        MOVE RETURN-CODE TO FH-OUT-STATUS
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > FH-P
            MOVE FW-ST-PROBS (FH-I) TO FH-OUT-VEC-EL (FH-I)
        END-PERFORM
    END-IF
    MOVE "N" TO FW-CAPTURE.

*> ---- ffn: run FN-SWIGLU over an 8192-channel gate/up pair -----------
*> SwiGLU is elementwise (channel i depends only on gate(i) and up(i)), so a
*> sample of channels proves Property 9. The fixed harness record carries two
*> 2048-float vectors, so this mode fills FN-GATE(1..2048) from FH-IN-VEC1 and
*> FN-UP(1..2048) from FH-IN-VEC2 (the Python-supplied gate and up values),
*> zeros the remaining channels 2049..8192 (SiLU(0) x 0 = 0, harmless), runs
*> FN-SWIGLU over the full Intermediate_Size (8192), and returns the first
*> 2048 outputs. FH-OUT-STATUS is the FN-SWIGLU Result_Code; FH-OUT-VEC(1..
*> 2048) holds FN-OUT(1..2048). The `ffn` property test (task 6.2) feeds
*> random gate/up (including zeros and negatives) and checks each returned
*> channel equals SiLU(gate) x up and that SiLU(0) = 0 exactly.
DO-FFN.
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 2048
        MOVE FH-IN-VEC1-EL (FH-I) TO FN-GATE-EL (FH-I)
        MOVE FH-IN-VEC2-EL (FH-I) TO FN-UP-EL (FH-I)
    END-PERFORM
    PERFORM VARYING FH-I FROM 2049 BY 1 UNTIL FH-I > 8192
        MOVE 0 TO FN-GATE-EL (FH-I)
        MOVE 0 TO FN-UP-EL (FH-I)
    END-PERFORM
    MOVE 8192 TO FN-LEN
    CALL "FN-SWIGLU" USING FN-GATE FN-UP FN-OUT FN-LEN
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-STATUS
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 2048
        MOVE FN-OUT-EL (FH-I) TO FH-OUT-VEC-EL (FH-I)
    END-PERFORM.

*> ---- forward: one FW-TOKEN at a position, dump every stage ----------
*> WL-LOADs the committed Weight_File, builds the RoPE tables (RP-INIT),
*> resets the KV cache, sets FW-CAPTURE on, and runs one FW-TOKEN for the
*> token id in FH-IN-LEN at the position in FH-IN-POS (0 for task 7.1). The
*> captured layer-0 stages (FW-ST-...), the whole-model final_norm, and the
*> 128256 logits are assembled into FH-FWD-BUF in Oracle stage order and
*> written as one 707,840-byte Raw_Float32_Dump to COBOTRON_HARNESS_OUT. On
*> any failure it reports and exits non-zero. Used by test_forward_pos0 (and,
*> later, the forward-determinism property test).
*>
*> Each Stage_Capture field is a bare-OCCURS table, so it is copied through
*> FH-SRC-WIN (a window SET to the field's first element): the group MOVE into
*> the narrower FO-... group copies only that group's bytes.
DO-FORWARD.
    MOVE LOW-VALUES TO FH-WPATH
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO FH-WPATH
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF FH-WPATH
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: forward WL-LOAD failed, check '"
                FUNCTION TRIM (WL-DIAG-CHECK) "'"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    CALL "RP-INIT"
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: forward RP-INIT returned " RETURN-CODE
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    CALL "KV-RESET" END-CALL
    MOVE "Y" TO FW-CAPTURE
    MOVE FH-IN-LEN TO FW-TOKEN-ID
    MOVE FH-IN-POS TO FW-POS
    CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: forward FW-TOKEN returned " RETURN-CODE
        MOVE "N" TO FW-CAPTURE
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    MOVE "N" TO FW-CAPTURE
    CALL "WL-UNMAP" END-CALL
    *> Assemble the dump in Oracle stage order.
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-EMBED (1)
    MOVE FH-SRC-WIN TO FO-EMBED
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-ATTN-NORM (1)
    MOVE FH-SRC-WIN TO FO-ATTN-NORM
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-WQ (1)
    MOVE FH-SRC-WIN TO FO-WQ
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-WK (1)
    MOVE FH-SRC-WIN TO FO-WK
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-WV (1)
    MOVE FH-SRC-WIN TO FO-WV
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-QROPE (1)
    MOVE FH-SRC-WIN TO FO-QROPE
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-KROPE (1)
    MOVE FH-SRC-WIN TO FO-KROPE
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-SCORES (1)
    MOVE FH-SRC-WIN TO FO-SCORES
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-PROBS (1)
    MOVE FH-SRC-WIN TO FO-PROBS
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-CONTEXT (1)
    MOVE FH-SRC-WIN TO FO-CONTEXT
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-WO (1)
    MOVE FH-SRC-WIN TO FO-WO
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-ATTN-RESID (1)
    MOVE FH-SRC-WIN TO FO-ATTN-RESID
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-FFN-NORM (1)
    MOVE FH-SRC-WIN TO FO-FFN-NORM
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-W1 (1)
    MOVE FH-SRC-WIN TO FO-W1
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-W3 (1)
    MOVE FH-SRC-WIN TO FO-W3
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-SWIGLU (1)
    MOVE FH-SRC-WIN TO FO-SWIGLU
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-W2 (1)
    MOVE FH-SRC-WIN TO FO-W2
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-FFN-RESID (1)
    MOVE FH-SRC-WIN TO FO-FFN-RESID
    SET ADDRESS OF FH-SRC-WIN TO ADDRESS OF FW-ST-FINAL-NORM (1)
    MOVE FH-SRC-WIN TO FO-FINAL-NORM
    MOVE FW-LOGITS TO FO-LOGITS
    OPEN OUTPUT FH-FWD-FILE
    IF FH-OUT-FS NOT = "00"
        DISPLAY "forward-harness: cannot open forward output " FH-OUT-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    WRITE FH-FWD-REC FROM FH-FWD-BUF
    END-WRITE
    CLOSE FH-FWD-FILE
    *> This mode wrote its own output; MAIN must not write FH-OUT-REC.
    MOVE "N" TO FH-STD-OUT.

*> ---- forward-noload: FW-TOKEN before any load / RoPE init (R8.6) ----
*> No WL-LOAD and no RP-INIT, so WL-HEADER-SCALARS reports "no load" and
*> FW-TOKEN must reject at its first precondition: Result_Code -1, no logits
*> written, the KV cache unchanged (R8.6). The token id is FH-IN-LEN and the
*> position FH-IN-POS (both in range -- the rejection is the missing load, not
*> the arguments). The standard record carries the FW-TOKEN Result_Code in
*> FH-OUT-STATUS and two COMP-1 flags: FH-OUT-VEC(1) = 1 if every logit is
*> still the sentinel (none written), FH-OUT-VEC(2) = 1 if the pre-stored KV
*> row is intact and the sequence length is unchanged. Cheap (no RoPE-table
*> build), so the Python property drives this mode in a full hypothesis loop.
DO-FORWARD-NOLOAD.
    PERFORM FH-STORE-KNOWN
    PERFORM FH-PREFILL-LOGITS
    MOVE FH-IN-LEN TO FW-TOKEN-ID
    MOVE FH-IN-POS TO FW-POS
    CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
    END-CALL
    MOVE RETURN-CODE TO FH-OUT-STATUS
    PERFORM FH-CHECK-LOGITS
    PERFORM FH-CHECK-KV
    MOVE FH-UNTOUCHED TO FH-OUT-VEC-EL (1)
    MOVE FH-UNCHG TO FH-OUT-VEC-EL (2).

*> ---- forward-reject: out-of-range token/position rejects (R8.8/R8.9) -
*> WL-LOAD + RP-INIT first so the load/RoPE preconditions PASS and the only
*> reason FW-TOKEN rejects is the out-of-range argument -- exercising the
*> position check (R8.8) and the token check (R8.9) themselves, not the
*> missing-load short circuit. One RoPE-table build (~10 s) is paid once here,
*> then the whole batch loops in this one process, so the Python property
*> drives this mode with a single subprocess (not a per-example loop).
*>
*> Input: FH-IN-LEN = N (batch size); FH-IN-VEC1(1..N) = N out-of-range
*> positions; FH-IN-VEC2(1..N) = N out-of-range token ids (each a whole number
*> inside the exact float32 integer range). For each position the token is the
*> valid id 791; for each token the position is the valid index 0.
*>
*> After the rejection batch, while the one load + RoPE build is still active,
*> this mode also checks determinism (R8.7, Property 12): it KV-RESETs, runs
*> FW-TOKEN for the valid id 791 at position 0, saves the logits, KV-RESETs
*> again (so the second call sees the same empty KV contents), runs the same
*> FW-TOKEN again (same id, position, KV contents and process-wide thread
*> setting), and counts how many logits differ. Two in-process calls directly
*> realise R8.7's "called twice ... produce bit-identical logits"; folding them
*> here reuses the single ~10 s RoPE build the rejection checks already paid,
*> instead of rebuilding it in two more subprocesses (which would push the
*> per-task gate over its one-minute budget).
*>
*> Output (standard record): FH-OUT-STATUS = 0 (setup ok); FH-OUT-VEC counts,
*> as COMP-1 (small integers are exact in float32):
*>   (1) positions that returned -1               expect N
*>   (2) positions that left the logits untouched  expect N
*>   (3) positions that left the KV cache intact    expect N
*>   (4) token ids that returned -1               expect N
*>   (5) token ids that left the logits untouched  expect N
*>   (6) token ids that left the KV cache intact    expect N
*>   (7) N                                         the echoed batch size
*>   (8) determinism run 1 Result_Code            expect 0
*>   (9) determinism run 2 Result_Code            expect 0
*>  (10) logits that differed between the two runs expect 0
DO-FORWARD-REJECT.
    PERFORM DO-LOAD-INIT
    PERFORM FH-STORE-KNOWN
    MOVE FH-IN-LEN TO FH-N
    MOVE 0 TO FH-C-POS-REJ
    MOVE 0 TO FH-C-POS-LOG
    MOVE 0 TO FH-C-POS-KV
    MOVE 0 TO FH-C-TOK-REJ
    MOVE 0 TO FH-C-TOK-LOG
    MOVE 0 TO FH-C-TOK-KV
    *> R8.8: out-of-range positions, valid token id 791.
    PERFORM VARYING FH-J FROM 1 BY 1 UNTIL FH-J > FH-N
        PERFORM FH-PREFILL-LOGITS
        MOVE 791 TO FW-TOKEN-ID
        MOVE FH-IN-VEC1-EL (FH-J) TO FW-POS
        CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
        END-CALL
        IF RETURN-CODE = -1
            ADD 1 TO FH-C-POS-REJ
        END-IF
        PERFORM FH-CHECK-LOGITS
        IF FH-UNTOUCHED = 1
            ADD 1 TO FH-C-POS-LOG
        END-IF
        PERFORM FH-CHECK-KV
        IF FH-UNCHG = 1
            ADD 1 TO FH-C-POS-KV
        END-IF
    END-PERFORM
    *> R8.9: out-of-range token ids, valid position 0.
    PERFORM VARYING FH-J FROM 1 BY 1 UNTIL FH-J > FH-N
        PERFORM FH-PREFILL-LOGITS
        MOVE FH-IN-VEC2-EL (FH-J) TO FW-TOKEN-ID
        MOVE 0 TO FW-POS
        CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
        END-CALL
        IF RETURN-CODE = -1
            ADD 1 TO FH-C-TOK-REJ
        END-IF
        PERFORM FH-CHECK-LOGITS
        IF FH-UNTOUCHED = 1
            ADD 1 TO FH-C-TOK-LOG
        END-IF
        PERFORM FH-CHECK-KV
        IF FH-UNCHG = 1
            ADD 1 TO FH-C-TOK-KV
        END-IF
    END-PERFORM
    *> Determinism (R8.7): two FW-TOKEN runs with the same valid id/position and
    *> the same empty KV cache (KV-RESET before each) must give identical logits.
    CALL "KV-RESET" END-CALL
    MOVE 791 TO FW-TOKEN-ID
    MOVE 0 TO FW-POS
    CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
    END-CALL
    MOVE RETURN-CODE TO FH-DET-RC1
    MOVE FW-LOGITS TO FH-DET-SAVE
    CALL "KV-RESET" END-CALL
    CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
    END-CALL
    MOVE RETURN-CODE TO FH-DET-RC2
    MOVE 0 TO FH-DET-DIFF
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 128256
        IF FW-LOGITS-EL (FH-I) NOT = FH-DET-SAVE-EL (FH-I)
            ADD 1 TO FH-DET-DIFF
        END-IF
    END-PERFORM
    CALL "WL-UNMAP" END-CALL
    MOVE 0 TO FH-OUT-STATUS
    MOVE FH-C-POS-REJ TO FH-OUT-VEC-EL (1)
    MOVE FH-C-POS-LOG TO FH-OUT-VEC-EL (2)
    MOVE FH-C-POS-KV  TO FH-OUT-VEC-EL (3)
    MOVE FH-C-TOK-REJ TO FH-OUT-VEC-EL (4)
    MOVE FH-C-TOK-LOG TO FH-OUT-VEC-EL (5)
    MOVE FH-C-TOK-KV  TO FH-OUT-VEC-EL (6)
    MOVE FH-N TO FH-OUT-VEC-EL (7)
    MOVE FH-DET-RC1 TO FH-OUT-VEC-EL (8)
    MOVE FH-DET-RC2 TO FH-OUT-VEC-EL (9)
    MOVE FH-DET-DIFF TO FH-OUT-VEC-EL (10).

*> ---- DO-LOAD-INIT: WL-LOAD the committed file, build the RoPE tables -
DO-LOAD-INIT.
    MOVE LOW-VALUES TO FH-WPATH
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO FH-WPATH
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF FH-WPATH
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: reject WL-LOAD failed, check '"
                FUNCTION TRIM (WL-DIAG-CHECK) "'"
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    CALL "RP-INIT"
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "forward-harness: reject RP-INIT returned " RETURN-CODE
        CALL "WL-UNMAP" END-CALL
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF.

*> ---- FH-STORE-KNOWN: reset the KV cache, store one recognisable row -
*> Resets the cache (sequence length 0) then stores a known key/value row at
*> layer 0, position 0 (key element e = e, value element e = e + 1000), so the
*> sequence length becomes 1. FH-CHECK-KV reads it back to prove a rejected
*> FW-TOKEN left the cache untouched.
FH-STORE-KNOWN.
    CALL "KV-RESET" END-CALL
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
        MOVE FH-I TO KV-KVEC-EL (FH-I)
        COMPUTE KV-VVEC-EL (FH-I) = FH-I + 1000
    END-PERFORM
    MOVE 0 TO KV-LAYER
    MOVE 0 TO KV-POS
    CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
    END-CALL.

*> ---- FH-CHECK-KV: is the pre-stored row intact and seq-len unchanged? -
*> Sets FH-UNCHG to 1 only if KV-READ(0,0) still returns the known row (key
*> e = e, value e = e + 1000) AND KV-READ(0,1) still returns -1 (position 1 was
*> never stored, so the sequence length is still 1). A FW-TOKEN that wrongly
*> ran would overwrite (0,0) or grow the sequence, which either check catches.
FH-CHECK-KV.
    MOVE 1 TO FH-UNCHG
    MOVE 0 TO KV-LAYER
    MOVE 0 TO KV-POS
    CALL "KV-READ" USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE 0 TO FH-UNCHG
    ELSE
        SET ADDRESS OF FH-KV-WIN TO KV-KEY-PTR
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
            IF FH-KV-WIN-EL (FH-I) NOT = FH-I
                MOVE 0 TO FH-UNCHG
            END-IF
        END-PERFORM
        SET ADDRESS OF FH-KV-WIN TO KV-VAL-PTR
        PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 512
            COMPUTE FH-EXP = FH-I + 1000
            IF FH-KV-WIN-EL (FH-I) NOT = FH-EXP
                MOVE 0 TO FH-UNCHG
            END-IF
        END-PERFORM
    END-IF
    MOVE 0 TO KV-LAYER
    MOVE 1 TO KV-POS
    CALL "KV-READ" USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR
    END-CALL
    IF RETURN-CODE NOT = -1
        MOVE 0 TO FH-UNCHG
    END-IF.

*> ---- FH-PREFILL-LOGITS: fill every logit with the sentinel ----------
FH-PREFILL-LOGITS.
    PERFORM VARYING FH-I FROM 1 BY 1 UNTIL FH-I > 128256
        MOVE FH-SENT TO FW-LOGITS-EL (FH-I)
    END-PERFORM.

*> ---- FH-CHECK-LOGITS: did FW-TOKEN leave every logit at the sentinel? -
FH-CHECK-LOGITS.
    MOVE 1 TO FH-UNTOUCHED
    PERFORM VARYING FH-I FROM 1 BY 1
            UNTIL FH-I > 128256 OR FH-UNTOUCHED = 0
        IF FW-LOGITS-EL (FH-I) NOT = FH-SENT
            MOVE 0 TO FH-UNTOUCHED
        END-IF
    END-PERFORM.
