      *> spikes/cmp-literal.cob -- THROWAWAY investigation probe (M7b task 9).
      *> Independent cross-check of cmp-resolution.cob WITHOUT the int64 ULP
      *> trick: assign plain decimal literals to COMP-2 and compare under the
      *> STOCK system cobc (GnuCOBOL 3.1.2). Confirms the stock decimal
      *> comparison equates two doubles whose relative gap is below ~1e-7 and
      *> distinguishes them above it (agreement to ~7 significant digits).
       IDENTIFICATION DIVISION.
       PROGRAM-ID. CMPLIT.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 A COMP-2.
       01 B COMP-2.
       01 RES PIC X(2).
       01 LABEL-TXT PIC X(40).
       PROCEDURE DIVISION.
       MAIN.
           MOVE 1.0            TO A
           MOVE 1.00000005     TO B
           MOVE "1.0 vs 1.00000005   (+5.0e-8 rel)" TO LABEL-TXT
           PERFORM SHOW
           MOVE 1.0            TO A
           MOVE 1.0000001      TO B
           MOVE "1.0 vs 1.0000001    (+1.0e-7 rel)" TO LABEL-TXT
           PERFORM SHOW
           MOVE 1.0            TO A
           MOVE 1.0000002      TO B
           MOVE "1.0 vs 1.0000002    (+2.0e-7 rel)" TO LABEL-TXT
           PERFORM SHOW
           MOVE 30.0           TO A
           MOVE 30.000002      TO B
           MOVE "30.0 vs 30.000002  (+6.7e-8 rel)" TO LABEL-TXT
           PERFORM SHOW
           MOVE 30.0           TO A
           MOVE 30.000004      TO B
           MOVE "30.0 vs 30.000004  (+1.3e-7 rel)" TO LABEL-TXT
           PERFORM SHOW
      *> The task's reported operand pair: 1 double-ULP apart (~1.2e-16 rel),
      *> far below the stock resolution, so stock calls them equal.
           MOVE -30.0                 TO A
           MOVE -29.999999999999996   TO B
           MOVE "-30.0 vs -29.999999999999996 (1 ULP)" TO LABEL-TXT
           PERFORM SHOW
           STOP RUN.
       SHOW.
           IF A < B
               MOVE "LT" TO RES
           ELSE
               IF A = B
                   MOVE "EQ" TO RES
               ELSE
                   MOVE "GT" TO RES
               END-IF
           END-IF
           DISPLAY RES "  " FUNCTION TRIM (LABEL-TXT).
