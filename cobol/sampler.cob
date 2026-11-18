*> cobol/sampler.cob (program-id SAMPLER, data prefix SM-)
*> The Sampler (M6 Requirement 7, 8, 9, 10): it turns one Logit_Vector into one
*> token id. Two selection modes:
*>   - Greedy_Sampling (SM-MODE = 0): the token id with the largest logit, the
*>     smallest id on a tie (R7). Implemented here (M6 task 1.1).
*>   - Temperature_Sampling (SM-MODE = 1): a seeded draw from a pruned,
*>     renormalised distribution (R8, R9). Implemented here (M6 task 1.2): the
*>     seven-step pipeline (scale, max, window, softmax, top-k, top-p, draw) and
*>     the seeded PRNG (SM-SEED sets SM-PRNG-STATE; each draw advances it once).
*>
*> Entries:
*>   CALL "SM-SEED"   USING SM-SEED-VALUE         *> initialise the PRNG (R9)
*>   CALL "SM-SAMPLE" USING SM-LOGITS SM-PARAMS SM-RESULT
*>
*> Result_Code (RETURN-CODE), the project 0-success / -1-failure convention:
*>   0  : a token was selected; its id is in SM-RESULT-ID.
*>   -1 : no selectable token (R10.1, R10.3); SM-RESULT-ID is left untouched.
*>
*> Greedy (R7.1, R7.2, R7.3, R10.1): one argmax pass over all 128256 logits.
*> A NaN logit is skipped. Among the non-NaN logits it keeps the largest, and
*> because the update is a strict `>` the earliest (smallest) id wins any tie,
*> giving the smallest-id argmax for free. If no logit is eligible (every logit
*> is NaN) or every eligible logit is -inf, it refuses with -1 and leaves
*> SM-RESULT-ID untouched. Greedy never reads SM-PRNG-STATE and never calls
*> SM-SEED, so it does not depend on the seed (R7.3).
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - This program is NOT declared INITIAL, so GnuCOBOL keeps its
*>    WORKING-STORAGE between CALLs: SM-PRNG-STATE (the PRNG state the
*>    temperature path will advance once per draw) survives from the single
*>    SM-SEED call across the SM-SAMPLE calls (the KV-CACHE / PLATFORM
*>    persistence idiom). Greedy does not need the persistence.
*>  - Every ENTRY ends with GOBACK and the helper paragraphs (SM-DO-GREEDY)
*>    follow all entries, so control never runs off the end of one entry into
*>    the next (the ordering whose violation crashed PF-MAP-FILE in M2).
*>  - ENTRY ... USING lays the LINKAGE records over the caller's BY REFERENCE
*>    arguments, matched by position; the caller-side copybook sampler.cpy
*>    declares the matching WORKING-STORAGE layout.
*>  - A NaN logit is detected by self-inequality: for a COMP-2 X, `IF X = X`
*>    is false only when X is NaN. (GnuCOBOL's numeric comparison preserves the
*>    IEEE result; verified by probe.)
*>  - A -inf max is detected by a comparison against a large negative COMP-2
*>    constant SM-HUGE-NEG (-1.0E300): any finite float32 is well inside
*>    +/-3.4E38, so `IF SM-MAX < SM-HUGE-NEG` is true only when the max is -inf.
*>    The design's "d = x - x then IF d NOT = d" infinity trick does NOT work in
*>    GnuCOBOL 3.1.2 (COMPUTE routes COMP-2 through decimal and inf comes back
*>    finite, confirmed by probe); comparison, by contrast, keeps IEEE ordering.
*>  - SM-PRNG-STATE is BINARY-DOUBLE UNSIGNED, the C uint64_t the MMIX LCG uses.
*>  - COBOL has no 128-bit integer, so the 64x64 PRNG multiply is split into
*>    two 32-bit halves (SM-ADVANCE-PRNG): every partial product stays < 2^64
*>    and fits a BINARY-DOUBLE UNSIGNED. The mod-2^64 uses a 21-digit decimal
*>    accumulator (SM-ACC) and repeated subtraction of 2^64 (SM-TWO-64), since
*>    the pre-reduction sum (< 4E19) exceeds the 64-bit range.
*>  - A 78-level item (SM-WINDOW) is a compile-time constant, not storage: the
*>    literal 30.0 is substituted at every use.
*>  - FUNCTION EXP is the IEEE exponential; FUNCTION MOD gives the integer
*>    remainder used to split the 64-bit state into 32-bit halves.
*>  - The window is tested on raw logits (x >= maxraw - 30*T) rather than scaled
*>    ones, so only the handful of candidates pay a division; this is valid
*>    because dividing by a positive Temperature is monotonic.
IDENTIFICATION DIVISION.
PROGRAM-ID. SAMPLER.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> Argmax scratch (greedy). SM-X holds the current logit widened to COMP-2 so
*> the NaN test and the comparison run in double; SM-MAX is the running max,
*> SM-BEST its 1-based subscript, SM-FOUND whether any non-NaN logit was seen.
01 SM-I                 BINARY-LONG.
01 SM-X                 COMP-2.
01 SM-MAX               COMP-2.
01 SM-BEST              BINARY-LONG.
01 SM-FOUND             PIC X VALUE "N".
*> Larger in magnitude than any finite float32 (+/-3.4E38) and smaller than the
*> COMP-2 range, so a logit below it can only be -inf.
01 SM-HUGE-NEG          COMP-2 VALUE -1.0E300.
*> The 64-bit PRNG state (C uint64_t). SM-SEED sets it; the temperature draw
*> (M6 task 1.2) advances it once per token. Persists between CALLs because the
*> program is not INITIAL.
01 SM-PRNG-STATE        BINARY-DOUBLE UNSIGNED VALUE 0.

*> ---- Temperature path scratch (M6 task 1.2) -----------------------
*> Candidate_Window in natural-log units (R8.2): a token is a candidate only
*> when its scaled logit is within SM-WINDOW of the maximum finite scaled
*> logit. A 78-level is a compile-time constant (the literal 30.0 substituted
*> at every use), not a data item, so it is never a parameter.
78 SM-WINDOW            VALUE 30.0.
*> Mirror of SM-HUGE-NEG for the +inf test: larger than any finite float32
*> (+/-3.4E38), so a logit above it can only be +inf.
01 SM-HUGE-POS          COMP-2 VALUE 1.0E300.
*> Max finite RAW logit, its scaled value, and the raw window threshold. The
*> window is tested on raw logits (x >= maxraw - 30*T, equivalent to
*> maxs - s <= 30 because T > 0), so only the few candidates need a division.
01 SM-MAXRAW            COMP-2.
01 SM-MAXS              COMP-2.
01 SM-THRESH            COMP-2.
01 SM-PROB-SUM          COMP-2.
01 SM-U                 COMP-2.
01 SM-CUM               COMP-2.
01 SM-J                 BINARY-LONG.
01 SM-K                 BINARY-LONG.
01 SM-BESTPOS           BINARY-LONG.
01 SM-RUNLEN            BINARY-LONG.
01 SM-SWAP-I            BINARY-LONG.
01 SM-SWAP-J            BINARY-LONG.
01 SM-TRUNC             PIC X VALUE "N".
01 SM-PICKED            PIC X VALUE "N".
01 SM-TMP-ID            BINARY-LONG.
01 SM-TMP-S             COMP-2.
01 SM-TMP-P             COMP-2.
01 SM-CAND-COUNT        BINARY-LONG.
*> Parallel candidate arrays (id, scaled logit, probability), sized to the full
*> Vocab_Size so a near-flat degenerate distribution (many tokens inside the
*> window) never overflows; the common peaked case fills only a few.
01 SM-CAND.
   05 SM-CAND-ID        BINARY-LONG OCCURS 128256 TIMES.
   05 SM-CAND-S         COMP-2 OCCURS 128256 TIMES.
   05 SM-CAND-P         COMP-2 OCCURS 128256 TIMES.
*> PRNG state arithmetic (Knuth MMIX 64-bit LCG). A, C and the 32-bit halves
*> are C uint64_t (BINARY-DOUBLE UNSIGNED); every partial product is < 2^64 and
*> fits. SM-ACC is a 21-digit decimal wide enough to hold the pre-reduction sum
*> (< 4E19) so the mod-2^64 is done by subtracting 2^64 (SM-TWO-64) from it.
01 SM-A                 BINARY-DOUBLE UNSIGNED VALUE 6364136223846793005.
01 SM-C                 BINARY-DOUBLE UNSIGNED VALUE 1442695040888963407.
01 SM-A-LO              BINARY-DOUBLE UNSIGNED.
01 SM-A-HI              BINARY-DOUBLE UNSIGNED.
01 SM-S-LO              BINARY-DOUBLE UNSIGNED.
01 SM-S-HI              BINARY-DOUBLE UNSIGNED.
01 SM-CROSS             BINARY-DOUBLE UNSIGNED.
01 SM-LO-PROD           BINARY-DOUBLE UNSIGNED.
01 SM-S-REM             BINARY-DOUBLE UNSIGNED.
01 SM-TOP53             BINARY-DOUBLE UNSIGNED.
01 SM-ACC               PIC 9(21).
01 SM-TWO-64            PIC 9(21) VALUE 18446744073709551616.

LINKAGE SECTION.
01 SM-LOGITS.
   05 SM-LOGITS-EL      COMP-1 OCCURS 128256 TIMES.
01 SM-PARAMS.
   05 SM-MODE           BINARY-LONG.
   05 SM-TEMP           COMP-2.
   05 SM-TOP-K          BINARY-LONG.
   05 SM-TOP-P          COMP-2.
01 SM-RESULT.
   05 SM-RESULT-ID      BINARY-LONG.
   05 SM-RESULT-COUNT   BINARY-LONG.
   05 SM-RESULT-SUM     COMP-2.
01 SM-SEED-VALUE        BINARY-LONG.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. CALLs arrive at SM-SEED / SM-SAMPLE below;
*> if SAMPLER is ever CALLed by its program-id it simply returns 0.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- SM-SEED: initialise the PRNG from the seed (R9.1) -------------
ENTRY "SM-SEED" USING SM-SEED-VALUE.
    MOVE SM-SEED-VALUE TO SM-PRNG-STATE
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- SM-SAMPLE: select one token id from SM-LOGITS -----------------
ENTRY "SM-SAMPLE" USING SM-LOGITS SM-PARAMS SM-RESULT.
    *> The candidate count and probability sum are a temperature-only report;
    *> greedy and a refusal leave them 0/0 (the harness then reports 0/0).
    MOVE 0 TO SM-RESULT-COUNT
    MOVE 0 TO SM-RESULT-SUM
    EVALUATE SM-MODE
        WHEN 0
            PERFORM SM-DO-GREEDY
        WHEN OTHER
            PERFORM SM-DO-TEMP
    END-EVALUATE
    GOBACK.

*> ---- helper paragraphs (after all entries) -------------------------
*> Greedy argmax over all 128256 logits: skip NaN, keep the largest with a
*> strict `>` (smallest id wins a tie), then refuse if nothing eligible was
*> found or the max is -inf.
SM-DO-GREEDY.
    MOVE "N" TO SM-FOUND
    PERFORM VARYING SM-I FROM 1 BY 1 UNTIL SM-I > 128256
        MOVE SM-LOGITS-EL (SM-I) TO SM-X
        *> `SM-X = SM-X` is false only for NaN, so a NaN logit is skipped.
        IF SM-X = SM-X
            IF SM-FOUND = "N"
                MOVE SM-X TO SM-MAX
                MOVE SM-I TO SM-BEST
                MOVE "Y" TO SM-FOUND
            ELSE
                *> strict `>`: an equal logit does not displace the earlier
                *> (smaller) id, so ties resolve to the smallest id.
                IF SM-X > SM-MAX
                    MOVE SM-X TO SM-MAX
                    MOVE SM-I TO SM-BEST
                END-IF
            END-IF
        END-IF
    END-PERFORM
    IF SM-FOUND = "N"
        *> every logit was NaN: no selectable token (R10.1).
        MOVE -1 TO RETURN-CODE
    ELSE
        IF SM-MAX < SM-HUGE-NEG
            *> every eligible logit was -inf: no selectable token (R10.1).
            MOVE -1 TO RETURN-CODE
        ELSE
            *> SM-BEST is a 1-based subscript; the token id is 0-based.
            COMPUTE SM-RESULT-ID = SM-BEST - 1
            MOVE 0 TO RETURN-CODE
        END-IF
    END-IF.
*> ---- Temperature_Sampling (Requirements 8, 9, 10) -----------------
*> The seven-step pipeline of the design (scale, max, window, softmax, top-k,
*> top-p, draw). Refuses with -1 only when no logit is finite (R10.3); if a
*> finite maximum exists, that token is always in the window, so the candidate
*> set is non-empty and a token is selected.
SM-DO-TEMP.
    PERFORM SM-TEMP-MAX
    IF SM-FOUND = "N"
        *> no finite scaled logit anywhere: no selectable token (R10.3).
        MOVE -1 TO RETURN-CODE
    ELSE
        PERFORM SM-TEMP-WINDOW
        PERFORM SM-TEMP-SOFTMAX
        MOVE "N" TO SM-TRUNC
        *> Top-k (R8.4): keep the SM-TOP-K most probable, renormalise.
        IF SM-TOP-K > 0 AND SM-CAND-COUNT > SM-TOP-K
            PERFORM SM-TEMP-TOPK
            MOVE "Y" TO SM-TRUNC
        END-IF
        *> Top-p (R8.5): keep the shortest leading run reaching SM-TOP-P.
        IF SM-TOP-P < 1.0
            PERFORM SM-TEMP-TOPP
            MOVE "Y" TO SM-TRUNC
        END-IF
        *> After a truncation the kept set is in probability order; restore
        *> ascending token-id order for the cumulative draw (R8.6). When neither
        *> cut fired the window pass already left them in ascending id order.
        IF SM-TRUNC = "Y"
            PERFORM SM-SORT-BY-ID
        END-IF
        PERFORM SM-TEMP-REPORT
        PERFORM SM-TEMP-DRAW
        MOVE 0 TO RETURN-CODE
    END-IF.

*> Steps 1-2: one pass for the maximum finite RAW logit. Scaling by a positive
*> Temperature is monotonic, so the max scaled logit is (max raw logit)/T and
*> the argmax is unchanged; working on raw logits here saves a division per
*> element (only candidates are scaled, in SM-TEMP-WINDOW). A logit is finite
*> when it is not NaN (SM-X = SM-X is false only for NaN), not -inf
*> (> SM-HUGE-NEG) and not +inf (< SM-HUGE-POS); these are comparisons, never
*> `COMPUTE d = x - x`, because COMPUTE routes a COMP-2 through decimal and an
*> inf comes back finite (verified by the task-1.1 probe). SM-THRESH is the raw
*> window floor maxraw - 30*T, so the window test is a plain comparison.
SM-TEMP-MAX.
    MOVE "N" TO SM-FOUND
    PERFORM VARYING SM-I FROM 1 BY 1 UNTIL SM-I > 128256
        MOVE SM-LOGITS-EL (SM-I) TO SM-X
        IF SM-X = SM-X AND SM-X > SM-HUGE-NEG AND SM-X < SM-HUGE-POS
            IF SM-FOUND = "N"
                MOVE SM-X TO SM-MAXRAW
                MOVE "Y" TO SM-FOUND
            ELSE
                IF SM-X > SM-MAXRAW
                    MOVE SM-X TO SM-MAXRAW
                END-IF
            END-IF
        END-IF
    END-PERFORM
    IF SM-FOUND = "Y"
        COMPUTE SM-MAXS = SM-MAXRAW / SM-TEMP
        COMPUTE SM-THRESH = SM-MAXRAW - (SM-WINDOW * SM-TEMP)
    END-IF.

*> Step 3: keep token i as a candidate when its raw logit is finite and at or
*> above the raw window floor (equivalently maxs - s <= 30). Only candidates
*> get the scaled logit (one division each); the full vector is never sorted or
*> exponentiated (R8.2). Candidates are appended in ascending token-id order.
SM-TEMP-WINDOW.
    MOVE 0 TO SM-CAND-COUNT
    PERFORM VARYING SM-I FROM 1 BY 1 UNTIL SM-I > 128256
        MOVE SM-LOGITS-EL (SM-I) TO SM-X
        IF SM-X = SM-X AND SM-X > SM-HUGE-NEG AND SM-X < SM-HUGE-POS
                       AND SM-X >= SM-THRESH
            ADD 1 TO SM-CAND-COUNT
            COMPUTE SM-CAND-ID (SM-CAND-COUNT) = SM-I - 1
            COMPUTE SM-CAND-S (SM-CAND-COUNT) = SM-X / SM-TEMP
        END-IF
    END-PERFORM.

*> Step 4: softmax over the candidates. Subtract the max scaled logit before
*> EXP so the largest exponent is 0 (EXP(0) = 1, no overflow) and the rest are
*> in [e^-30, 1], then renormalise so the probabilities sum to 1 (R8.3).
SM-TEMP-SOFTMAX.
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J > SM-CAND-COUNT
        COMPUTE SM-CAND-P (SM-J) =
            FUNCTION EXP (SM-CAND-S (SM-J) - SM-MAXS)
    END-PERFORM
    PERFORM SM-RENORMALIZE.

*> Divide the kept candidate probabilities (positions 1..count) by their sum so
*> they sum to 1. Called after softmax and after each top-k / top-p cut.
SM-RENORMALIZE.
    MOVE 0 TO SM-PROB-SUM
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J > SM-CAND-COUNT
        ADD SM-CAND-P (SM-J) TO SM-PROB-SUM
    END-PERFORM
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J > SM-CAND-COUNT
        COMPUTE SM-CAND-P (SM-J) = SM-CAND-P (SM-J) / SM-PROB-SUM
    END-PERFORM.

*> Step 5 (R8.4): partial selection places the SM-TOP-K most probable
*> candidates (ties to the smaller token id) at the front, then count is cut to
*> SM-TOP-K and the kept probabilities renormalised. O(count * k).
SM-TEMP-TOPK.
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J > SM-TOP-K
        MOVE SM-J TO SM-BESTPOS
        PERFORM VARYING SM-K FROM SM-J BY 1 UNTIL SM-K > SM-CAND-COUNT
            PERFORM SM-BETTER-CHECK
        END-PERFORM
        MOVE SM-J TO SM-SWAP-I
        MOVE SM-BESTPOS TO SM-SWAP-J
        PERFORM SM-SWAP-CAND
    END-PERFORM
    MOVE SM-TOP-K TO SM-CAND-COUNT
    PERFORM SM-RENORMALIZE.

*> Step 6 (R8.5): walk the candidates in probability order (ties to the smaller
*> id), stopping once the cumulative reaches SM-TOP-P; the run length is the new
*> count, then renormalise. Partial selection places each next-largest at the
*> run front, so only the kept run is ordered (O(count * runlen)).
SM-TEMP-TOPP.
    MOVE 0 TO SM-CUM
    MOVE 0 TO SM-RUNLEN
    PERFORM UNTIL SM-RUNLEN >= SM-CAND-COUNT OR SM-CUM >= SM-TOP-P
        ADD 1 TO SM-RUNLEN
        MOVE SM-RUNLEN TO SM-BESTPOS
        PERFORM VARYING SM-K FROM SM-RUNLEN BY 1 UNTIL SM-K > SM-CAND-COUNT
            PERFORM SM-BETTER-CHECK
        END-PERFORM
        MOVE SM-RUNLEN TO SM-SWAP-I
        MOVE SM-BESTPOS TO SM-SWAP-J
        PERFORM SM-SWAP-CAND
        ADD SM-CAND-P (SM-RUNLEN) TO SM-CUM
    END-PERFORM
    MOVE SM-RUNLEN TO SM-CAND-COUNT
    PERFORM SM-RENORMALIZE.

*> Record the best of position SM-K vs SM-BESTPOS by probability descending,
*> ties broken by the smaller token id (shared by the two selection passes).
SM-BETTER-CHECK.
    IF SM-CAND-P (SM-K) > SM-CAND-P (SM-BESTPOS)
        MOVE SM-K TO SM-BESTPOS
    ELSE
        IF SM-CAND-P (SM-K) = SM-CAND-P (SM-BESTPOS)
           AND SM-CAND-ID (SM-K) < SM-CAND-ID (SM-BESTPOS)
            MOVE SM-K TO SM-BESTPOS
        END-IF
    END-IF.

*> Selection sort of the (small) kept candidate set into ascending token-id
*> order, so the cumulative draw walks ids in order (R8.6).
SM-SORT-BY-ID.
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J >= SM-CAND-COUNT
        MOVE SM-J TO SM-BESTPOS
        PERFORM VARYING SM-K FROM SM-J BY 1 UNTIL SM-K > SM-CAND-COUNT
            IF SM-CAND-ID (SM-K) < SM-CAND-ID (SM-BESTPOS)
                MOVE SM-K TO SM-BESTPOS
            END-IF
        END-PERFORM
        MOVE SM-J TO SM-SWAP-I
        MOVE SM-BESTPOS TO SM-SWAP-J
        PERFORM SM-SWAP-CAND
    END-PERFORM.

*> Swap the id, scaled logit and probability of candidate positions SM-SWAP-I
*> and SM-SWAP-J (the three parallel arrays move together).
SM-SWAP-CAND.
    IF SM-SWAP-I NOT = SM-SWAP-J
        MOVE SM-CAND-ID (SM-SWAP-I) TO SM-TMP-ID
        MOVE SM-CAND-S  (SM-SWAP-I) TO SM-TMP-S
        MOVE SM-CAND-P  (SM-SWAP-I) TO SM-TMP-P
        MOVE SM-CAND-ID (SM-SWAP-J) TO SM-CAND-ID (SM-SWAP-I)
        MOVE SM-CAND-S  (SM-SWAP-J) TO SM-CAND-S  (SM-SWAP-I)
        MOVE SM-CAND-P  (SM-SWAP-J) TO SM-CAND-P  (SM-SWAP-I)
        MOVE SM-TMP-ID TO SM-CAND-ID (SM-SWAP-J)
        MOVE SM-TMP-S  TO SM-CAND-S  (SM-SWAP-J)
        MOVE SM-TMP-P  TO SM-CAND-P  (SM-SWAP-J)
    END-IF.

*> Report the final candidate count and probability sum for the test harness
*> (SM-RESULT-COUNT / SM-RESULT-SUM). The sum re-adds the kept probabilities so
*> the distribution check sees the renormalised total (~1), not a trusted 1.0.
SM-TEMP-REPORT.
    MOVE 0 TO SM-PROB-SUM
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J > SM-CAND-COUNT
        ADD SM-CAND-P (SM-J) TO SM-PROB-SUM
    END-PERFORM
    MOVE SM-CAND-COUNT TO SM-RESULT-COUNT
    MOVE SM-PROB-SUM TO SM-RESULT-SUM.

*> Step 7 (R8.6): draw one PRNG uniform u in [0,1), walk the candidates in
*> ascending token-id order accumulating probability, and return the first
*> whose running cumulative is strictly greater than u. The guard returns the
*> last candidate if float rounding leaves every cumulative <= u.
SM-TEMP-DRAW.
    PERFORM SM-ADVANCE-PRNG
    MOVE 0 TO SM-CUM
    MOVE "N" TO SM-PICKED
    PERFORM VARYING SM-J FROM 1 BY 1 UNTIL SM-J > SM-CAND-COUNT
        ADD SM-CAND-P (SM-J) TO SM-CUM
        IF SM-PICKED = "N" AND SM-CUM > SM-U
            MOVE SM-CAND-ID (SM-J) TO SM-RESULT-ID
            MOVE "Y" TO SM-PICKED
        END-IF
    END-PERFORM
    IF SM-PICKED = "N"
        MOVE SM-CAND-ID (SM-CAND-COUNT) TO SM-RESULT-ID
    END-IF.

*> Advance the PRNG one step (the fixed per-draw amount, R9.4) and set SM-U.
*> State S <- (A*S + C) mod 2^64, Knuth's MMIX 64-bit LCG. COBOL has no 128-bit
*> type, so the 64x64 multiply is split into 32-bit halves: with S = Shi*2^32 +
*> Slo and A = Ahi*2^32 + Alo, the carry cross = (Alo*Shi + Ahi*Slo) mod 2^32
*> and S' = (Alo*Slo + cross*2^32 + C) mod 2^64. Each partial product stays
*> below 2^64. mod 2^32 is FUNCTION MOD; the (S - rem) / div forms are exact
*> because the numerator is an exact multiple of the divisor. mod 2^64 is done
*> by subtracting 2^64 from the 21-digit decimal SM-ACC while it is >= 2^64 (at
*> most two subtractions, since SM-ACC < 4E19 < 3*2^64). The uniform is the top
*> 53 bits scaled to [0,1): u = (S >> 11) / 2^53 (an LCG's high bits are best).
SM-ADVANCE-PRNG.
    COMPUTE SM-A-LO = FUNCTION MOD (SM-A, 4294967296)
    COMPUTE SM-A-HI = (SM-A - SM-A-LO) / 4294967296
    COMPUTE SM-S-LO = FUNCTION MOD (SM-PRNG-STATE, 4294967296)
    COMPUTE SM-S-HI = (SM-PRNG-STATE - SM-S-LO) / 4294967296
    COMPUTE SM-CROSS =
        FUNCTION MOD (SM-A-LO * SM-S-HI + SM-A-HI * SM-S-LO, 4294967296)
    COMPUTE SM-LO-PROD = SM-A-LO * SM-S-LO
    COMPUTE SM-ACC = SM-LO-PROD + SM-CROSS * 4294967296 + SM-C
    PERFORM UNTIL SM-ACC < SM-TWO-64
        SUBTRACT SM-TWO-64 FROM SM-ACC
    END-PERFORM
    MOVE SM-ACC TO SM-PRNG-STATE
    COMPUTE SM-S-REM = FUNCTION MOD (SM-PRNG-STATE, 2048)
    COMPUTE SM-TOP53 = (SM-PRNG-STATE - SM-S-REM) / 2048
    COMPUTE SM-U = SM-TOP53 / 9007199254740992.
