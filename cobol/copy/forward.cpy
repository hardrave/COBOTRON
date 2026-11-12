*> cobol/copy/forward.cpy
*> Caller-side argument records for the M5 forward-pass operators. COPY this
*> into a caller's WORKING-STORAGE to get the argument items the operator
*> entries expect, then CALL the entry BY REFERENCE with these records:
*>   CALL "RN-NORM"  USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
*>   CALL "RP-ROTATE" USING RP-HEAD RP-POS
*>   CALL "KV-RESET"
*>   CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
*>   CALL "KV-READ"  USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR
*>   CALL "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT
*>   CALL "FN-SWIGLU" USING FN-GATE FN-UP FN-OUT FN-LEN
*>   CALL "FW-TOKEN" USING FW-TOKEN-ID FW-POS FW-LOGITS
*> These are plain record descriptions only; there are no CALL statements
*> here. Each operator program lays its own LINKAGE records over the bytes
*> these pass BY REFERENCE (COBOL matches arguments by position, not name),
*> so a program's LINKAGE description must match the matching record here.
*>
*> Type notes (tech.md legend): COMP-1 is a 4-byte native float (C float);
*> COMP-2 an 8-byte native double; BINARY-LONG a native-endian 4-byte signed
*> int (C int); USAGE POINTER a native 8-byte address (C void *). A COBOL 01
*> item cannot carry OCCURS, so every fixed-length vector is a group whose
*> single elementary item (…-EL) OCCURS; the group name is what the caller
*> passes BY REFERENCE. The RN-/RP-/KV-/AT-/FN-/FW- prefixes keep these data
*> names clear of COBOL reserved words.
*>
*> ---- RMSNorm_Operator (RN-NORM) args (Requirement 1) ---------------
*> RN-IN/RN-WEIGHT : in  - the Hidden_Size (2048) input and weight vectors.
*> RN-OUT          : out - the normalized Hidden_Size output.
*> RN-LEN          : in  - element count; must equal 2048.
*> RN-EPS          : in  - RMSNorm epsilon (WL-S-RMS-NORM-EPS).
01 RN-IN.
   05 RN-IN-EL          COMP-1 OCCURS 2048 TIMES.
01 RN-WEIGHT.
   05 RN-WEIGHT-EL      COMP-1 OCCURS 2048 TIMES.
01 RN-OUT.
   05 RN-OUT-EL         COMP-1 OCCURS 2048 TIMES.
01 RN-LEN               BINARY-LONG.
01 RN-EPS               COMP-2.

*> ---- RoPE_Operator (RP-ROTATE) args (Requirement 3) ----------------
*> RP-HEAD : in/out - one 64-wide head, rotated in place.
*> RP-POS  : in     - position p, 0..2047.
01 RP-HEAD.
   05 RP-HEAD-EL        COMP-1 OCCURS 64 TIMES.
01 RP-POS               BINARY-LONG.

*> ---- KV_Cache (KV-STORE / KV-READ) args (Requirement 4) ------------
*> KV-LAYER/KV-POS   : in  - layer 0..15, position 0..2047.
*> KV-KVEC/KV-VVEC   : in  - the position's 512-float key and value rows
*>                          (8 kv heads x 64), passed to KV-STORE.
*> KV-KEY-PTR/KV-VAL-PTR : out - addresses of the stored key/value rows set
*>                          by KV-READ (NULL on an invalid or unstored slot).
01 KV-LAYER             BINARY-LONG.
01 KV-POS               BINARY-LONG.
01 KV-KVEC.
   05 KV-KVEC-EL        COMP-1 OCCURS 512 TIMES.
01 KV-VVEC.
   05 KV-VVEC-EL        COMP-1 OCCURS 512 TIMES.
01 KV-KEY-PTR           USAGE POINTER.
01 KV-VAL-PTR           USAGE POINTER.

*> ---- Attention_Operator (AT-ATTEND) args (Requirement 5) -----------
*> AT-LAYER/AT-POS : in  - layer 0..15, query position p.
*> AT-Q            : in  - the rotated query (32 heads x 64 = 2048).
*> AT-CONTEXT      : out - the attention context (32 heads x 64 = 2048).
01 AT-LAYER             BINARY-LONG.
01 AT-POS               BINARY-LONG.
01 AT-Q.
   05 AT-Q-EL           COMP-1 OCCURS 2048 TIMES.
01 AT-CONTEXT.
   05 AT-CONTEXT-EL     COMP-1 OCCURS 2048 TIMES.

*> ---- FFN_Operator (FN-SWIGLU) args (Requirement 6) -----------------
*> FN-GATE/FN-UP : in  - the w1 (gate) and w3 (up) projections (8192 each).
*> FN-OUT        : out - the SwiGLU activation (8192).
*> FN-LEN        : in  - channel count; must equal 8192.
01 FN-GATE.
   05 FN-GATE-EL        COMP-1 OCCURS 8192 TIMES.
01 FN-UP.
   05 FN-UP-EL          COMP-1 OCCURS 8192 TIMES.
01 FN-OUT.
   05 FN-OUT-EL         COMP-1 OCCURS 8192 TIMES.
01 FN-LEN               BINARY-LONG.

*> ---- Forward_Pass (FW-TOKEN) args (Requirement 7, 8) ---------------
*> FW-TOKEN-ID : in  - token id, 0..128255.
*> FW-POS      : in  - position index p, 0..2047.
*> FW-LOGITS   : out - the Vocab_Size (128256) logits for this position.
01 FW-TOKEN-ID          BINARY-LONG.
01 FW-POS               BINARY-LONG.
01 FW-LOGITS.
   05 FW-LOGITS-EL      COMP-1 OCCURS 128256 TIMES.
