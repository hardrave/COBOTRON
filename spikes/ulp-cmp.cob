*> spikes/ulp-cmp.cob  (throwaway probe, ITEM 5)
*> Measures the stock GnuCOBOL 3.1.2 cob_cmp equality threshold for COMP-2.
*> Question: starting from the double 30.0 (magnitude of the failing
*> counterexample), how many ULPs away must a neighbouring double be before
*> stock `IF A = B` first reports the two unequal, and likewise `IF A < B`?
*>
*> Non-obvious COBOL used here (one line each, for the maintainer):
*>  - BINARY-DOUBLE is a native signed 64-bit INTEGER (int64_t), COMP-2 is the
*>    IEEE-754 double; WS-BITS and WS-DBL REDEFINES the same 8 bytes, so reading
*>    one reinterprets the other's bytes -- no conversion.
*>  - Incrementing the integer bit pattern of a positive double by 1 yields the
*>    very next representable double (1 ULP up): the classic ULP walk, done here
*>    with ADD k TO WS-BITS, so each probe point is EXACTLY k ULPs above 30.0.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN so the probe exits 0.
IDENTIFICATION DIVISION.
PROGRAM-ID. ULPPROBE.

DATA DIVISION.
WORKING-STORAGE SECTION.
01 BASE-A            COMP-2.
01 WS-OVL.
   05 WS-BITS        BINARY-DOUBLE.
   05 WS-DBL         REDEFINES WS-BITS COMP-2.
01 WS-K              BINARY-DOUBLE.
01 WS-LO             BINARY-DOUBLE.
01 WS-HI             BINARY-DOUBLE.
01 WS-MID            BINARY-DOUBLE.
01 WS-ULP            COMP-2.
01 WS-GAP            COMP-2.
01 EQFLAG            PIC X.
01 LTFLAG            PIC X.

PROCEDURE DIVISION.
    MOVE 30.0E0 TO BASE-A
    *> size of one ULP at magnitude 30 (for the report)
    MOVE 30.0E0 TO WS-DBL
    ADD 1 TO WS-BITS
    COMPUTE WS-ULP = WS-DBL - BASE-A
    DISPLAY "base=30.0  1-ULP=" WS-ULP

    *> ---- power-of-two scan: show eq/lt verdict at 1,2,4,... ULPs ----
    DISPLAY "---- power-of-two ULP scan (eq = stock '=' ; lt = stock '<') ----"
    MOVE 1 TO WS-K
    PERFORM UNTIL WS-K > 1125899906842624
        PERFORM TEST-PAIR
        DISPLAY "k=" WS-K "  gap=" WS-GAP "  eq=" EQFLAG "  lt=" LTFLAG
        COMPUTE WS-K = WS-K * 2
    END-PERFORM

    *> ---- bracket: first power-of-two k that '=' calls UNEQUAL ----
    MOVE 1 TO WS-HI
    MOVE WS-HI TO WS-K
    PERFORM TEST-PAIR
    PERFORM UNTIL EQFLAG = "N"
        COMPUTE WS-HI = WS-HI * 2
        MOVE WS-HI TO WS-K
        PERFORM TEST-PAIR
    END-PERFORM
    COMPUTE WS-LO = WS-HI / 2

    *> ---- binary search smallest k with eq=N; LO stays equal, HI unequal ----
    PERFORM UNTIL WS-LO + 1 >= WS-HI
        COMPUTE WS-MID = (WS-LO + WS-HI) / 2
        MOVE WS-MID TO WS-K
        PERFORM TEST-PAIR
        IF EQFLAG = "N"
            MOVE WS-MID TO WS-HI
        ELSE
            MOVE WS-MID TO WS-LO
        END-IF
    END-PERFORM

    MOVE WS-HI TO WS-K
    PERFORM TEST-PAIR
    DISPLAY "---- threshold ----"
    DISPLAY "smallest ULP gap '=' calls UNEQUAL : k=" WS-HI
    DISPLAY "  absolute gap at that k           : " WS-GAP
    DISPLAY "  (largest k still called EQUAL    : k=" WS-LO ")"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> set WS-DBL = 30.0 + WS-K ULPs, then record stock = and < verdicts
TEST-PAIR.
    MOVE 30.0E0 TO WS-DBL
    ADD WS-K TO WS-BITS
    COMPUTE WS-GAP = WS-DBL - BASE-A
    IF BASE-A = WS-DBL
        MOVE "Y" TO EQFLAG
    ELSE
        MOVE "N" TO EQFLAG
    END-IF
    IF BASE-A < WS-DBL
        MOVE "Y" TO LTFLAG
    ELSE
        MOVE "N" TO LTFLAG
    END-IF.
