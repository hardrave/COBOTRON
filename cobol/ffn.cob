*> cobol/ffn.cob (program-id FFN, data prefix FN-)
*> The SwiGLU feed-forward activation SiLU(gate) x up over the 8192
*> intermediate channels (Requirement 6).
*>
*>   CALL "FN-SWIGLU" USING FN-GATE FN-UP FN-OUT FN-LEN
*>
*> For each channel i = 0..8191 it produces FN-OUT(i) = f32( SiLU(gate(i)) x
*> up(i) ) with SiLU(z) = z x (1 / (1 + exp(-z))) (R6.1, R6.2). SiLU(0) falls
*> out as exactly 0 (exp(0) = 1, 1/(1+1) = 0.5, 0 x 0.5 = 0, R6.3). The 8192
*> activations FN-OUT are what FORWARD then reduces to 2048 with the w2 (down)
*> projection through BL-GEMV; this program does no matrix product (R6.5).
*>
*> Saturation guard (ffn-swiglu-exp-overflow bugfix). FUNCTION EXP is only
*> evaluated for an in-range argument |-gate| <= FN-EXP-MAX = ln(FLT_MAX);
*> GnuCOBOL 3.1.2 evaluates FUNCTION EXP of a large-magnitude argument unsafely
*> (SIGFPE, or an unbounded allocation that aborts with OOM / double free), and
*> a moderately out-of-range argument returns garbage. Outside the safe range
*> the fix produces the numpy/transformers float32 SiLU directly, which there
*> saturates: for -gate >  FN-EXP-MAX, expf(-gate) = +inf so sigmoid = 0 and
*> SiLU = 0; for -gate < -FN-EXP-MAX (gate large positive), expf(-gate) rounds
*> to 0 so sigmoid = 1 and SiLU = gate (out = gate x up). Every channel inside
*> the safe range runs the identical five COMPUTE statements as before, so the
*> safe range is bit-identical and the greedy acceptance ids are unchanged. No
*> new CALL, library, or C source is added, so the FFI audit still holds.
*>
*> Result_Code (RETURN-CODE): 0 on success (R6.5); -1 on a length other than
*> Intermediate_Size (8192), leaving the caller's FN-OUT untouched (the M2/M3
*> wrapper contract).
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - ENTRY "FN-SWIGLU" USING ... is a second linkable symbol in this program;
*>    its USING items are the LINKAGE records the caller's BY REFERENCE
*>    arguments are laid over (matched by position, not name).
*>  - This program is NOT declared INITIAL, so GnuCOBOL keeps its
*>    WORKING-STORAGE between CALLs (not that FN-SWIGLU needs it; every result
*>    is recomputed from the arguments).
*>  - FUNCTION EXP is the natural exponential; one call per channel makes this
*>    the forward pass's heaviest transcendental cost (16 layers x 8192
*>    channels per position), the reason the full gate is a checkpoint cost.
*>  - Each sub-result is rounded to float32 by storing it through a COMP-1
*>    (FN-NEG, FN-EXP, FN-DEN, FN-SIG, FN-SILU) before the next multiply, so
*>    the float32 rounding points match the Oracle's silu/swiglu sequence
*>    (negate -> exp -> 1+exp -> reciprocal -> gate x sigmoid -> x up).
*>  - Every ENTRY ends with GOBACK and the (none here) helper paragraphs would
*>    follow all entries: an ENTRY does not end the paragraph it precedes, the
*>    ordering whose violation crashed PF-MAP-FILE in M2.
IDENTIFICATION DIVISION.
PROGRAM-ID. FFN.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ln(FLT_MAX): expf is finite only for |x| <= this. A 78 level is a named
*> compile-time literal (substituted wherever used), not a storage item.
78  FN-EXP-MAX          VALUE 88.72284.
01 FN-I                 BINARY-LONG.
*> Per-channel float32 intermediates (one SiLU, step by step).
01 FN-NEG               COMP-1.   *> -gate (float32, exact negation)
01 FN-EXP               COMP-1.   *> exp(-gate), rounded to float32
01 FN-DEN               COMP-1.   *> 1 + exp(-gate)
01 FN-SIG               COMP-1.   *> sigmoid(gate) = 1 / (1 + exp(-gate))
01 FN-SILU              COMP-1.   *> SiLU(gate) = gate x sigmoid(gate)

LINKAGE SECTION.
01 FN-GATE.
   05 FN-GATE-EL        COMP-1 OCCURS 8192 TIMES.
01 FN-UP.
   05 FN-UP-EL          COMP-1 OCCURS 8192 TIMES.
01 FN-OUT.
   05 FN-OUT-EL         COMP-1 OCCURS 8192 TIMES.
01 FN-LEN               BINARY-LONG.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. CALLs arrive at FN-SWIGLU below; if the
*> program is ever CALLed by its program-id it simply returns.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- FN-SWIGLU: out = f32( SiLU(gate) x up ) over 8192 channels ----
ENTRY "FN-SWIGLU" USING FN-GATE FN-UP FN-OUT FN-LEN.
    *> Reject any length other than Intermediate_Size, leaving FN-OUT
    *> untouched (the -1 wrapper contract). The gate/up/out lengths are the
    *> same fixed 8192, structurally guaranteed by the COMP-1 OCCURS records.
    IF FN-LEN NOT = 8192
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Elementwise SiLU(gate) x up (R6.1, R6.2, R6.3), each sub-step rounded
    *> to float32 to match the Oracle's silu/swiglu rounding points. The
    *> three-way guard keeps FUNCTION EXP's argument inside +/-FN-EXP-MAX and
    *> produces the saturated reference value directly outside it (see header).
    PERFORM VARYING FN-I FROM 1 BY 1 UNTIL FN-I > 8192
        COMPUTE FN-NEG = 0 - FN-GATE-EL (FN-I)
        IF FN-NEG > FN-EXP-MAX
            *> exp(-gate) overflows float32 -> sigmoid = 0 -> SiLU = 0,
            *> matching numpy; also avoids FUNCTION EXP of a large argument,
            *> which GnuCOBOL 3.1.2 evaluates unsafely (SIGFPE / OOM).
            MOVE 0 TO FN-OUT-EL (FN-I)
        ELSE
            IF FN-NEG < -FN-EXP-MAX
                *> exp(-gate) underflows to 0 -> sigmoid = 1 -> SiLU = gate.
                COMPUTE FN-OUT-EL (FN-I) =
                    FN-GATE-EL (FN-I) * FN-UP-EL (FN-I)
            ELSE
                *> in-range: unchanged from the original, bit-identical.
                COMPUTE FN-EXP = FUNCTION EXP (FN-NEG)
                COMPUTE FN-DEN = 1 + FN-EXP
                COMPUTE FN-SIG = 1 / FN-DEN
                COMPUTE FN-SILU = FN-GATE-EL (FN-I) * FN-SIG
                COMPUTE FN-OUT-EL (FN-I) = FN-SILU * FN-UP-EL (FN-I)
            END-IF
        END-IF
    END-PERFORM
    MOVE 0 TO RETURN-CODE
    GOBACK.
