*> cobol/attention.cob (program-id ATTENTION, data prefix AT-)
*> Grouped-query scaled-dot-product attention for one query position against
*> the KV_Cache, with a numerically stable (subtract-max) softmax
*> (Requirement 5).
*>
*>   CALL "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT
*>
*> For each query head Q = 1..32 it uses kv head m = (Q-1)/4 + 1 (grouped
*> query attention, 4 query heads per kv head, R5.1), scores the 64-wide
*> query head against every cached key position k = 0..p by the 64-element
*> dot times the Attention_Scale 0.125 = 1/sqrt(64) (R5.2), attends only to
*> the cached positions 0..p (R5.6), runs a stable softmax (subtract the max
*> over 0..p, FUNCTION EXP, normalize, R5.3/R5.4/R5.7/R5.8), and writes the
*> probability-weighted sum of the cached value vectors as the context for
*> that head (R5.5). When FW-CAPTURE = "Y" and AT-LAYER = 0 it records the
*> causal scores and probabilities into the Stage_Capture record for the
*> Stage_Dumper (R5.9 support, Requirement 9).
*>
*> Result_Code (RETURN-CODE): 0 on success; -1 on an out-of-range AT-LAYER
*> (not 0..15) or AT-POS (not 0..2047), or if any causal position 0..p is not
*> present in the KV_Cache (a KV-READ failure), leaving AT-CONTEXT untouched
*> on the top-level bounds rejection.
*>
*> COBOL notes (the maintainer does not read COBOL; one sentence each):
*>  - (Q-1) is non-negative, so a truncating integer COMPUTE
*>    `AT-M = (AT-Q-NUM - 1) / 4 + 1` (no ROUNDED) gives the kv-head index,
*>    matching the Oracle's h // 4 grouping.
*>  - The 64-element dot products and the softmax sum accumulate in COMP-2
*>    (C double) and are rounded to COMP-1 (float32) only at the stored
*>    context element, matching the Oracle's reduction accuracy.
*>  - FUNCTION EXP is the dominant per-call cost (one call per cached key per
*>    query head); it is kept exact here because M5 is the correctness
*>    milestone (a fast exp is M7's job).
*>  - AT-KEYWIN / AT-VALWIN are 512-element COMP-1 windows this program points
*>    (SET ADDRESS OF) at the KV-READ row pointers, so it reads a cached key
*>    or value row in place with no copy (the M3 Weight_Loader pointer idiom).
*>  - COPYing forward-stages.cpy declares the EXTERNAL Stage_Capture record
*>    this operator writes into when FW-CAPTURE = "Y" (one storage shared with
*>    FORWARD and the Stage_Dumper).
*>  - This program is not INITIAL, so it keeps its WORKING-STORAGE across
*>    CALLs. Every ENTRY ends in GOBACK; the DO-HEAD helper paragraph follows
*>    all entries, the ordering whose violation crashed PF-MAP-FILE in M2.
IDENTIFICATION DIVISION.
PROGRAM-ID. ATTENTION.

DATA DIVISION.
WORKING-STORAGE SECTION.
   COPY "forward-stages.cpy".

*> ---- Loop and index scratch ----------------------------------------
01 AT-Q-NUM             BINARY-LONG.   *> query head, 1..32
01 AT-M                 BINARY-LONG.   *> kv head, 1..8
01 AT-K                 BINARY-LONG.   *> key position, 0..p
01 AT-D                 BINARY-LONG.   *> element within a head, 1..64
01 AT-QBASE             BINARY-LONG.   *> (Q-1)*64, base of query head Q in AT-Q
01 AT-KOFF              BINARY-LONG.   *> (m-1)*64, base of kv head m in a 512 row
01 AT-NKEYS             BINARY-LONG.   *> p+1, number of causal keys
01 AT-CAPBASE           BINARY-LONG.   *> (Q-1)*NKEYS, head Q's capture offset
01 AT-ERR               BINARY-LONG.   *> 1 if a KV-READ for a causal key failed

*> ---- KV-READ call arguments (matched to KV-CACHE by position) ------
01 AT-KV-LAYER          BINARY-LONG.
01 AT-KV-POS            BINARY-LONG.
01 AT-KEY-PTR           USAGE POINTER.
01 AT-VAL-PTR           USAGE POINTER.

*> ---- Numeric accumulators (double precision, COMP-2) ---------------
01 AT-DOT               COMP-2.        *> running 64-element dot product
01 AT-MX                COMP-2.        *> max score over the causal keys
01 AT-SUM               COMP-2.        *> softmax denominator
01 AT-E                 COMP-2.        *> one exp(score - max)
01 AT-SCORE.
   05 AT-SCORE-EL       COMP-2 OCCURS 2048 TIMES.
01 AT-PROB.
   05 AT-PROB-EL        COMP-2 OCCURS 2048 TIMES.
01 AT-CTXACC.
   05 AT-CTXACC-EL      COMP-2 OCCURS 64 TIMES.

LINKAGE SECTION.
01 AT-LAYER             BINARY-LONG.
01 AT-POS               BINARY-LONG.
01 AT-Q.
   05 AT-Q-EL           COMP-1 OCCURS 2048 TIMES.
01 AT-CONTEXT.
   05 AT-CONTEXT-EL     COMP-1 OCCURS 2048 TIMES.
*> 512-element windows pointed at the KV-READ key/value row pointers.
01 AT-KEYWIN.
   05 AT-KEYWIN-EL      COMP-1 OCCURS 512 TIMES.
01 AT-VALWIN.
   05 AT-VALWIN-EL      COMP-1 OCCURS 512 TIMES.

PROCEDURE DIVISION.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- AT-ATTEND: attention context for one position -----------------
ENTRY "AT-ATTEND" USING AT-LAYER AT-POS AT-Q AT-CONTEXT.
    *> Bounds-check the layer and query position first; on a violation leave
    *> AT-CONTEXT untouched and return -1 (the M2/M3 wrapper contract).
    IF AT-LAYER < 0 OR AT-LAYER > 15
       OR AT-POS < 0 OR AT-POS > 2047
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO AT-ERR
    COMPUTE AT-NKEYS = AT-POS + 1
    MOVE AT-LAYER TO AT-KV-LAYER
    PERFORM VARYING AT-Q-NUM FROM 1 BY 1
            UNTIL AT-Q-NUM > 32 OR AT-ERR = 1
        PERFORM DO-HEAD
    END-PERFORM
    IF AT-ERR = 1
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- DO-HEAD: score, softmax and weighted sum for one query head ----
DO-HEAD.
    *> kv head m = (Q-1)/4 + 1 (R5.1); base offsets of head Q in the query
    *> and of kv head m in a 512-wide cached row.
    COMPUTE AT-M = (AT-Q-NUM - 1) / 4 + 1
    COMPUTE AT-QBASE = (AT-Q-NUM - 1) * 64
    COMPUTE AT-KOFF = (AT-M - 1) * 64

    *> Pass 1: score(k) = 0.125 x dot(query head Q, key head m at k), k=0..p,
    *> accumulated in COMP-2 (R5.2). Only the cached positions 0..p (R5.6).
    PERFORM VARYING AT-K FROM 0 BY 1 UNTIL AT-K > AT-POS OR AT-ERR = 1
        MOVE AT-K TO AT-KV-POS
        CALL "KV-READ" USING AT-KV-LAYER AT-KV-POS
                             AT-KEY-PTR AT-VAL-PTR
        END-CALL
        IF RETURN-CODE NOT = 0 OR AT-KEY-PTR = NULL
            MOVE 1 TO AT-ERR
        ELSE
            SET ADDRESS OF AT-KEYWIN TO AT-KEY-PTR
            MOVE 0 TO AT-DOT
            PERFORM VARYING AT-D FROM 1 BY 1 UNTIL AT-D > 64
                COMPUTE AT-DOT = AT-DOT
                    + AT-Q-EL (AT-QBASE + AT-D)
                    * AT-KEYWIN-EL (AT-KOFF + AT-D)
            END-PERFORM
            COMPUTE AT-SCORE-EL (AT-K + 1) = 0.125 * AT-DOT
        END-IF
    END-PERFORM
    IF AT-ERR = 1
        EXIT PARAGRAPH
    END-IF

    *> Stable softmax over the causal keys (R5.3): subtract the max before
    *> exponentiating, so the probs are shift invariant (R5.7) and bounded.
    MOVE AT-SCORE-EL (1) TO AT-MX
    PERFORM VARYING AT-K FROM 2 BY 1 UNTIL AT-K > AT-NKEYS
        IF AT-SCORE-EL (AT-K) > AT-MX
            MOVE AT-SCORE-EL (AT-K) TO AT-MX
        END-IF
    END-PERFORM
    MOVE 0 TO AT-SUM
    PERFORM VARYING AT-K FROM 1 BY 1 UNTIL AT-K > AT-NKEYS
        COMPUTE AT-E = FUNCTION EXP (AT-SCORE-EL (AT-K) - AT-MX)
        MOVE AT-E TO AT-PROB-EL (AT-K)
        COMPUTE AT-SUM = AT-SUM + AT-E
    END-PERFORM
    *> probs >= 0 and sum to 1 (R5.4); a single cached key gives prob 1 (R5.8).
    PERFORM VARYING AT-K FROM 1 BY 1 UNTIL AT-K > AT-NKEYS
        COMPUTE AT-PROB-EL (AT-K) = AT-PROB-EL (AT-K) / AT-SUM
    END-PERFORM

    *> Pass 2: context(Q, d) = sum_k prob(k) x value(m, d), k=0..p (R5.5),
    *> accumulated in COMP-2 and rounded to COMP-1 at the stored element.
    PERFORM VARYING AT-D FROM 1 BY 1 UNTIL AT-D > 64
        MOVE 0 TO AT-CTXACC-EL (AT-D)
    END-PERFORM
    PERFORM VARYING AT-K FROM 0 BY 1 UNTIL AT-K > AT-POS OR AT-ERR = 1
        MOVE AT-K TO AT-KV-POS
        CALL "KV-READ" USING AT-KV-LAYER AT-KV-POS
                             AT-KEY-PTR AT-VAL-PTR
        END-CALL
        IF RETURN-CODE NOT = 0 OR AT-VAL-PTR = NULL
            MOVE 1 TO AT-ERR
        ELSE
            SET ADDRESS OF AT-VALWIN TO AT-VAL-PTR
            PERFORM VARYING AT-D FROM 1 BY 1 UNTIL AT-D > 64
                COMPUTE AT-CTXACC-EL (AT-D) = AT-CTXACC-EL (AT-D)
                    + AT-PROB-EL (AT-K + 1)
                    * AT-VALWIN-EL (AT-KOFF + AT-D)
            END-PERFORM
        END-IF
    END-PERFORM
    IF AT-ERR = 1
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING AT-D FROM 1 BY 1 UNTIL AT-D > 64
        COMPUTE AT-CONTEXT-EL (AT-QBASE + AT-D) = AT-CTXACC-EL (AT-D)
    END-PERFORM

    *> Stage_Capture (test-only, layer 0): record this head's causal scores
    *> and probs head-major, query-fixed, key-ascending (R5.9, Requirement 9).
    IF FW-CAPTURE = "Y" AND AT-LAYER = 0
        COMPUTE AT-CAPBASE = (AT-Q-NUM - 1) * AT-NKEYS
        PERFORM VARYING AT-K FROM 1 BY 1 UNTIL AT-K > AT-NKEYS
            COMPUTE FW-ST-SCORES (AT-CAPBASE + AT-K) = AT-SCORE-EL (AT-K)
            COMPUTE FW-ST-PROBS  (AT-CAPBASE + AT-K) = AT-PROB-EL (AT-K)
        END-PERFORM
    END-IF.
