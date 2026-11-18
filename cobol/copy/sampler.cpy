*> cobol/copy/sampler.cpy
*> Caller-side argument records for the SAMPLER program (program-id SAMPLER,
*> data prefix SM-). COPY this into a caller's WORKING-STORAGE to obtain the
*> records the sampler entries expect, then CALL the entries BY REFERENCE with
*> these records:
*>   CALL "SM-SEED"   USING SM-SEED-VALUE
*>   CALL "SM-SAMPLE" USING SM-LOGITS SM-PARAMS SM-RESULT
*>
*> SM-LOGITS, the 128256-float Logit_Vector, is NOT declared here: a caller
*> passes its own logit buffer (for example the forward pass's FW-LOGITS from
*> forward.cpy, a COMP-1 OCCURS 128256 group) as the first SM-SAMPLE argument,
*> so no logit vector is copied. There are no CALL statements in this copybook;
*> SAMPLER lays its own LINKAGE records over the bytes these pass BY REFERENCE
*> (COBOL matches arguments by position, not by name), so SAMPLER's LINKAGE
*> descriptions must match the matching records here.
*>
*> Type notes (tech.md legend): BINARY-LONG is a native-endian 4-byte signed
*> int (C int); COMP-2 an 8-byte native double (C double).
*>
*> ---- SM-SEED argument (Requirement 9) ------------------------------
*> SM-SEED-VALUE : in - the --seed value (0..2^31-1). Used only to initialise
*>                      the PRNG for Temperature_Sampling; Greedy_Sampling never
*>                      calls SM-SEED and never depends on the seed (R7.3).
01 SM-SEED-VALUE        BINARY-LONG.

*> ---- SM-SAMPLE parameters (Requirements 7, 8) ----------------------
*> SM-MODE  : in - 0 = Greedy_Sampling, 1 = Temperature_Sampling.
*> SM-TEMP  : in - Temperature (> 0); read only when SM-MODE = 1.
*> SM-TOP-K : in - Top_K (0 = no count limit); read only when SM-MODE = 1.
*> SM-TOP-P : in - Top_P (0 < p <= 1; 1.0 = no nucleus truncation); SM-MODE = 1.
01 SM-PARAMS.
   05 SM-MODE           BINARY-LONG.
   05 SM-TEMP           COMP-2.
   05 SM-TOP-K          BINARY-LONG.
   05 SM-TOP-P          COMP-2.

*> ---- SM-SAMPLE result (Requirement 7, 10) --------------------------
*> SM-RESULT-ID    : out - the selected token id, 0..128255. Set only when the
*>                         Result_Code (RETURN-CODE) is 0; left untouched on a
*>                         -1 refusal (no selectable token, R10.1/R10.3).
*> SM-RESULT-COUNT : out - the final candidate count the temperature path built
*>                         (after the window prune and any top-k/top-p cut); 0
*>                         for Greedy_Sampling and for a -1 refusal. For the
*>                         sampler property harness (test_sampler_window.py).
*> SM-RESULT-SUM   : out - the sum of the final candidate probabilities (~1.0
*>                         after renormalisation); 0.0 for greedy / a refusal.
*> SM-RESULT-COUNT and SM-RESULT-SUM are an additive extension (M6 task 1.2):
*> the task-1.1 SM-RESULT-ID is byte-identical at offset 0, so callers that only
*> read the id (the Generator) are unaffected.
01 SM-RESULT.
   05 SM-RESULT-ID      BINARY-LONG.
   05 SM-RESULT-COUNT   BINARY-LONG.
   05 SM-RESULT-SUM     COMP-2.
