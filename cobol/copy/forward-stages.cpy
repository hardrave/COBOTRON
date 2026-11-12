*> cobol/copy/forward-stages.cpy
*> The test-only Stage_Capture record (Requirement 9). FORWARD and ATTENTION
*> record the current position's layer-0 intermediate tensors (and the
*> whole-model final_norm) here so the Stage_Dumper can read them out of the
*> forward pass without duplicating any forward logic. The record is
*> EXTERNAL: one storage shared by every program in the run unit that COPYs
*> it (FORWARD, ATTENTION, and the Stage_Dumper), described identically by
*> COPYing this one copybook.
*>
*> FW-CAPTURE is the enable flag the Stage_Dumper sets. An EXTERNAL item may
*> NOT carry a VALUE clause, so FW-CAPTURE starts as binary zeros (not "Y"):
*> the runtime default is "off", and recording happens only when a test sets
*> FW-CAPTURE to "Y". Off, the forward path pays one flag test per stage and
*> writes nothing, so the runtime path is unaffected.
*>
*> The scores/probs stages hold the causal triangle for the current query
*> position: ATTENTION writes 32 heads x (p+1) causal entries in head-major,
*> query-fixed, key-ascending order. OCCURS 65536 = 32 heads x up to 2048
*> keys bounds the worst case; the Stage_Dumper serializes only the p+1
*> per-head entries that were written at position p. The logits are not
*> captured here: they are FW-TOKEN's output parameter (FW-LOGITS).
01 FW-STAGES EXTERNAL.
   05 FW-CAPTURE        PIC X.
   05 FW-ST-EMBED       COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-ATTN-NORM   COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-WQ          COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-WK          COMP-1 OCCURS 512   TIMES.
   05 FW-ST-WV          COMP-1 OCCURS 512   TIMES.
   05 FW-ST-QROPE       COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-KROPE       COMP-1 OCCURS 512   TIMES.
   05 FW-ST-SCORES      COMP-1 OCCURS 65536 TIMES.
   05 FW-ST-PROBS       COMP-1 OCCURS 65536 TIMES.
   05 FW-ST-CONTEXT     COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-WO          COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-ATTN-RESID  COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-FFN-NORM    COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-W1          COMP-1 OCCURS 8192  TIMES.
   05 FW-ST-W3          COMP-1 OCCURS 8192  TIMES.
   05 FW-ST-SWIGLU      COMP-1 OCCURS 8192  TIMES.
   05 FW-ST-W2          COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-FFN-RESID   COMP-1 OCCURS 2048  TIMES.
   05 FW-ST-FINAL-NORM  COMP-1 OCCURS 2048  TIMES.
