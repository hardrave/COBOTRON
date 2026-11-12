*> cobol/rope.cob (program-id ROPE, data prefix RP-)
*> Applies rotary position embedding to one 64-wide head with the rotate-half
*> pairing (element i paired with element i+32), reading the EXTERNAL
*> RP-TABLES that ROPE-INIT built (Requirement 3).
*>
*>   CALL "RP-ROTATE" USING RP-HEAD RP-POS
*>
*> Result_Code (RETURN-CODE): 0 on success; -1 when the RoPE_Tables are not
*> ready (RP-READY != "Y", R3.8) or the position is out of 0..2047 (R3.7),
*> leaving the head unchanged on either rejection. On the out-of-range path
*> the caller's RP-POS still holds the offending value, so the rejected
*> position is reportable (R3.7).
*>
*> COBOL notes (the maintainer does not read COBOL; one sentence each):
*>  - COPYing rope.cpy declares the same EXTERNAL RP-TABLES that ROPE-INIT
*>    writes, so ROPE reads one shared table storage with no per-call copy.
*>  - The two new elements of each pair are computed from the SAVED originals
*>    (RP-A, RP-B) before either slot is overwritten, so the pair rotates
*>    atomically (the rotate-half pairing updates element i and element i+32
*>    together, never using a half-updated value).
*>  - Each product and each sum is taken through a COMP-1 (float32) item, so
*>    the two float32 products and one float32 sum per output match the
*>    Oracle's float32 rounding of `x*cos + rotate_half(x)*sin` step for step.
*>  - RP-HEAD is a 64-element window the CALLER points at one head's slice,
*>    so one entry serves all 40 heads (32 query + 8 key); ROPE never copies
*>    the head, it rotates the 64 elements in place at the passed address.
*>  - This program is not INITIAL, so it keeps its WORKING-STORAGE across
*>    CALLs. Every ENTRY ends in GOBACK; helper paragraphs (none here) would
*>    follow all entries, the ordering whose violation crashed PF-MAP-FILE
*>    in M2.
IDENTIFICATION DIVISION.
PROGRAM-ID. ROPE.

DATA DIVISION.
WORKING-STORAGE SECTION.
   COPY "rope.cpy".

*> ---- Scratch for one pair's rotation (all float32, COMP-1) ----------
*> RP-A/RP-B are the saved originals (element i and element i+32); RP-C/RP-S
*> the cosine/sine of pair i at the position; RP-AC..RP-AS the four float32
*> products the two new elements are built from.
01 RP-I                 BINARY-LONG.
01 RP-A                 COMP-1.
01 RP-B                 COMP-1.
01 RP-C                 COMP-1.
01 RP-S                 COMP-1.
01 RP-AC                COMP-1.
01 RP-BS                COMP-1.
01 RP-BC                COMP-1.
01 RP-AS                COMP-1.

LINKAGE SECTION.
01 RP-HEAD.
   05 RP-HEAD-EL        COMP-1 OCCURS 64 TIMES.
01 RP-POS               BINARY-LONG.

PROCEDURE DIVISION.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- RP-ROTATE: rotate one head at a position ----------------------
ENTRY "RP-ROTATE" USING RP-HEAD RP-POS.
    *> Tables must be ready before anything is read or written (R3.8).
    IF RP-READY NOT = "Y"
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Position must be inside the fixed 2048-token context (R3.7). The head
    *> is left untouched and RP-POS still names the offending position.
    IF RP-POS < 0 OR RP-POS > 2047
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Rotate-half: pair element i with element i+32 (not adjacent), i=0..31
    *> (R3.1). Read both originals first, then overwrite both, so the pair
    *> updates atomically (R3.2).
    PERFORM VARYING RP-I FROM 0 BY 1 UNTIL RP-I > 31
        MOVE RP-COS-EL (RP-POS + 1, RP-I + 1) TO RP-C
        MOVE RP-SIN-EL (RP-POS + 1, RP-I + 1) TO RP-S
        MOVE RP-HEAD-EL (RP-I + 1)  TO RP-A
        MOVE RP-HEAD-EL (RP-I + 33) TO RP-B
        COMPUTE RP-AC = RP-A * RP-C
        COMPUTE RP-BS = RP-B * RP-S
        COMPUTE RP-BC = RP-B * RP-C
        COMPUTE RP-AS = RP-A * RP-S
        *> new element i    = a*c - b*s ; new element i+32 = b*c + a*s (R3.2),
        *> a planar rotation, so the pair's norm is preserved (R3.3) and at
        *> p=0 (c=1, s=0) the head is returned unchanged (R3.4).
        COMPUTE RP-HEAD-EL (RP-I + 1)  = RP-AC - RP-BS
        COMPUTE RP-HEAD-EL (RP-I + 33) = RP-BC + RP-AS
    END-PERFORM
    MOVE 0 TO RETURN-CODE
    GOBACK.
