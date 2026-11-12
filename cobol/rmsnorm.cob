*> cobol/rmsnorm.cob (program-id RMSNORM, data prefix RN-)
*> The RMSNorm operator (Requirement 1). Normalizes a Hidden_Size (2048)
*> hidden state by its root-mean-square and scales it by a weight vector,
*> matching the Oracle's rms_norm and its float32 rounding points so the
*> attn_norm, ffn_norm and final_norm stages agree numerically.
*>
*>   CALL "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS
*>
*> Result_Code (RETURN-CODE): 0 on success, -1 on an invalid length, leaving
*> the caller's RN-OUT untouched on failure (the M2/M3 wrapper contract).
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - ENTRY "RN-NORM" USING ... is a second linkable symbol in this program;
*>    its USING items are the LINKAGE records the caller's BY REFERENCE
*>    arguments are laid over (matched by position, not name).
*>  - This program is NOT declared INITIAL, so GnuCOBOL keeps its
*>    WORKING-STORAGE between CALLs (not that RN-NORM needs it; every result
*>    is recomputed), the same persistence the M2/M3 wrappers rely on.
*>  - The sum of squares accumulates in RN-SS (COMP-2, C double), at least as
*>    accurate as the Oracle's float32 np.mean, so the two agree within the
*>    attn_norm/ffn_norm/final_norm tolerance.
*>  - The one gain is RN-GAIN (COMP-2) = 1 / sqrt((ss / 2048) + eps), epsilon
*>    INSIDE the root, applied to every element (one common gain).
*>  - Each output is f32( f32(in . gain) . weight ): the in.gain intermediate
*>    is rounded to float32 by storing it through RN-TMP (a COMP-1) BEFORE the
*>    weight multiply, reproducing the Oracle's two float32 roundings.
*>  - Every ENTRY ends with GOBACK and the (none here) helper paragraphs would
*>    follow all entries: an ENTRY does not end the paragraph it precedes, the
*>    ordering whose violation crashed PF-MAP-FILE in M2.
IDENTIFICATION DIVISION.
PROGRAM-ID. RMSNORM.

DATA DIVISION.
WORKING-STORAGE SECTION.
01 RN-I                 BINARY-LONG.
01 RN-SS                COMP-2.
01 RN-GAIN              COMP-2.
01 RN-TMP               COMP-1.

LINKAGE SECTION.
01 RN-IN.
   05 RN-IN-EL          COMP-1 OCCURS 2048 TIMES.
01 RN-WEIGHT.
   05 RN-WEIGHT-EL      COMP-1 OCCURS 2048 TIMES.
01 RN-OUT.
   05 RN-OUT-EL         COMP-1 OCCURS 2048 TIMES.
01 RN-LEN               BINARY-LONG.
01 RN-EPS               COMP-2.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. CALLs arrive at RN-NORM below; if the
*> program is ever CALLed by its program-id it simply returns.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- RN-NORM: out = (in / rms(in)) * weight ------------------------
ENTRY "RN-NORM" USING RN-IN RN-WEIGHT RN-OUT RN-LEN RN-EPS.
    *> Reject any length other than Hidden_Size, leaving RN-OUT untouched
    *> (R1.7). The weight length is the same fixed 2048, structurally
    *> guaranteed by the fixed-size COMP-1 OCCURS 2048 records.
    IF RN-LEN NOT = 2048
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Sum of squares of all 2048 inputs in double precision (R1.1).
    MOVE 0 TO RN-SS
    PERFORM VARYING RN-I FROM 1 BY 1 UNTIL RN-I > 2048
        COMPUTE RN-SS = RN-SS + (RN-IN-EL (RN-I) * RN-IN-EL (RN-I))
    END-PERFORM
    *> One common gain, epsilon inside the square root (R1.2).
    COMPUTE RN-GAIN = 1 / FUNCTION SQRT ((RN-SS / 2048) + RN-EPS)
    *> Each output: round in.gain to float32 (through RN-TMP) BEFORE the
    *> weight multiply, then round the product to float32 (R1.3, R1.4).
    PERFORM VARYING RN-I FROM 1 BY 1 UNTIL RN-I > 2048
        COMPUTE RN-TMP = RN-IN-EL (RN-I) * RN-GAIN
        COMPUTE RN-OUT-EL (RN-I) = RN-TMP * RN-WEIGHT-EL (RN-I)
    END-PERFORM
    MOVE 0 TO RETURN-CODE
    GOBACK.
