      *> spikes/cmp-resolution.cob  -- THROWAWAY investigation probe (M7b task 9).
      *> NOT runtime code, NOT wired into make. Compiled by hand with the STOCK
      *> system cobc (GnuCOBOL 3.1.2) to MEASURE the resolution of the stock
      *> decimal (cob_cmp / cob_decimal) comparison of two COMP-2 (C double)
      *> values: how many ULPs apart must two doubles be before the stock path
      *> stops calling them equal and reports "less than".
      *>
      *> Method: hold A at a known base magnitude (exactly representable). Take
      *> B = A shifted upward by N representable steps (ULPs) by reinterpreting
      *> the 8 storage bytes as a native int64 (BINARY-DOUBLE REDEFINES the same
      *> bytes as the COMP-2) and adding N -- the classic "next double = next
      *> integer bit pattern" trick, exact and with no float arithmetic. For
      *> each base, binary-search the smallest N at which `IF A < B` becomes
      *> true under the stock decimal comparison. abssep = N * ulp(base);
      *> relsep = abssep / base. Three bases (1, 30, 1024) show whether the
      *> resolution is absolute or relative (i.e. a fixed number of significant
      *> digits).
       IDENTIFICATION DIVISION.
       PROGRAM-ID. CMPRES.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
      *> A and B each: an int64 view (for the ULP stepping) and a COMP-2 view
      *> (for the comparison) over the SAME 8 bytes. On x86-64 both views are
      *> native little-endian, so int64 + 1 is exactly the next double.
       01 WS-A.
          05 A-INT   BINARY-DOUBLE.
          05 A-DBL   REDEFINES A-INT COMP-2.
       01 WS-B.
          05 B-INT   BINARY-DOUBLE.
          05 B-DBL   REDEFINES B-INT COMP-2.
       01 LO        BINARY-DOUBLE.
       01 HI        BINARY-DOUBLE.
       01 MID       BINARY-DOUBLE.
       01 THRESH    BINARY-DOUBLE.
       01 BI        BINARY-LONG.
       01 BASES.
          05 BASE-V  COMP-2 OCCURS 3 TIMES.
       01 RES       PIC X(2).
       01 OUT-BASE  PIC -(6)9.9(2).
       01 OUT-N     PIC Z(18)9.
       PROCEDURE DIVISION.
       MAIN.
           MOVE 1.0 TO BASE-V (1)
           MOVE 30.0 TO BASE-V (2)
           MOVE 1024.0 TO BASE-V (3)

      *> Endianness / bit-pattern sanity: 30.0 as native int64 must be
      *> 4629700416936869888 (0x403E000000000000) on a little-endian machine.
           MOVE 30.0 TO A-DBL
           DISPLAY "sanity: int64(30.0) = " A-INT
           DISPLAY "  (expect 4629700416936869888 = 0x403E000000000000)"
           DISPLAY " "

           PERFORM VARYING BI FROM 1 BY 1 UNTIL BI > 3
               MOVE BASE-V (BI) TO A-DBL
               PERFORM FIND-THRESHOLD
               MOVE BASE-V (BI) TO OUT-BASE
               MOVE THRESH TO OUT-N
               DISPLAY "base = " FUNCTION TRIM (OUT-BASE)
                       "  smallest-ULP-gap-reported-less-than = "
                       FUNCTION TRIM (OUT-N)
      *> Show the exact doubles at the threshold and one step below it.
               COMPUTE B-INT = A-INT + THRESH
               DISPLAY "  at N:    A=" A-DBL "  B=" B-DBL "  -> "
               PERFORM DO-COMPARE
               DISPLAY "           stock says A ? B : " RES
               COMPUTE B-INT = A-INT + THRESH - 1
               DISPLAY "  at N-1:  A=" A-DBL "  B=" B-DBL "  -> "
               PERFORM DO-COMPARE
               DISPLAY "           stock says A ? B : " RES
               DISPLAY " "
           END-PERFORM
           STOP RUN.

      *> Binary-search the smallest N (ULP count) at which the stock compare of
      *> A vs B = A+N-ULPs reports LT. A is already loaded in A-DBL/A-INT.
       FIND-THRESHOLD.
      *> Exponential bracket: grow HI until A < B is reported.
           MOVE 1 TO HI
           MOVE "N" TO RES
           PERFORM UNTIL RES = "LT" OR HI > 1152921504606846976
               COMPUTE B-INT = A-INT + HI
               PERFORM DO-COMPARE
               IF RES NOT = "LT"
                   COMPUTE HI = HI * 2
               END-IF
           END-PERFORM
           COMPUTE LO = HI / 2
      *> Binary search in (LO, HI]; LO is known not-LT, HI is known LT.
           PERFORM UNTIL LO + 1 >= HI
               COMPUTE MID = (LO + HI) / 2
               COMPUTE B-INT = A-INT + MID
               PERFORM DO-COMPARE
               IF RES = "LT"
                   MOVE MID TO HI
               ELSE
                   MOVE MID TO LO
               END-IF
           END-PERFORM
           MOVE HI TO THRESH.

      *> Three-way stock comparison of A-DBL vs B-DBL into RES.
       DO-COMPARE.
           IF A-DBL < B-DBL
               MOVE "LT" TO RES
           ELSE
               IF A-DBL = B-DBL
                   MOVE "EQ" TO RES
               ELSE
                   MOVE "GT" TO RES
               END-IF
           END-IF.
