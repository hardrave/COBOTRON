*> spikes/bench-intrinsics.cob  (THROWAWAY M7 profiling probe, not a test)
*> Measures the per-call cost of the GMP-decimal intrinsics cobc keeps on the
*> slow path even under -fnative-float (FUNCTION EXP / SQRT / SIN / COS stay on
*> cob_intr_* per R5.6). Each intrinsic runs N times in a loop whose body is
*> identical to a no-intrinsic BASELINE loop except for the one FUNCTION call,
*> so (loop_seconds - baseline_seconds) / N isolates the per-call intrinsic
*> cost. Sums are DISPLAYed so cobc cannot elide the loops; the argument Y is
*> varied each iteration and kept small-positive (1e-7..0.1) so SQRT's argument
*> is valid and EXP never approaches the GnuCOBOL large-argument hazard.
*> Timed with the sanctioned PF-CLOCK wrapper (monotonic clock). Build with the
*> STOCK cobc: these intrinsics are decimal either way.
IDENTIFICATION DIVISION.
PROGRAM-ID. BENCH-INTRINSICS.

DATA DIVISION.
WORKING-STORAGE SECTION.
   COPY "platform.cpy".
01 BI-N          BINARY-DOUBLE VALUE 100000.
01 BI-I          BINARY-DOUBLE.
01 BI-C          COMP-2 VALUE 0.0000001.
01 BI-Y          COMP-2.
01 BI-X          COMP-2.
01 BI-S0         COMP-2.
01 BI-S1         COMP-2.
01 BI-S2         COMP-2.
01 BI-S3         COMP-2.
01 BI-S4         COMP-2.
01 BI-T0         COMP-2.
01 BI-T1         COMP-2.
01 BI-SEC-BASE   COMP-2.
01 BI-SEC-EXP    COMP-2.
01 BI-SEC-SQRT   COMP-2.
01 BI-SEC-SIN    COMP-2.
01 BI-SEC-COS    COMP-2.
01 BI-NS-EXP     COMP-2.
01 BI-NS-SQRT    COMP-2.
01 BI-NS-SIN     COMP-2.
01 BI-NS-COS     COMP-2.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO BI-S0 BI-S1 BI-S2 BI-S3 BI-S4

*>  --- baseline loop: everything but the FUNCTION call -----------------
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T0
    PERFORM VARYING BI-I FROM 1 BY 1 UNTIL BI-I > BI-N
        COMPUTE BI-Y = BI-C * BI-I
        COMPUTE BI-X = BI-Y
        COMPUTE BI-S0 = BI-S0 + BI-X
    END-PERFORM
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T1
    COMPUTE BI-SEC-BASE = BI-T1 - BI-T0

*>  --- EXP loop --------------------------------------------------------
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T0
    PERFORM VARYING BI-I FROM 1 BY 1 UNTIL BI-I > BI-N
        COMPUTE BI-Y = BI-C * BI-I
        COMPUTE BI-X = FUNCTION EXP (BI-Y)
        COMPUTE BI-S1 = BI-S1 + BI-X
    END-PERFORM
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T1
    COMPUTE BI-SEC-EXP = BI-T1 - BI-T0

*>  --- SQRT loop -------------------------------------------------------
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T0
    PERFORM VARYING BI-I FROM 1 BY 1 UNTIL BI-I > BI-N
        COMPUTE BI-Y = BI-C * BI-I
        COMPUTE BI-X = FUNCTION SQRT (BI-Y)
        COMPUTE BI-S2 = BI-S2 + BI-X
    END-PERFORM
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T1
    COMPUTE BI-SEC-SQRT = BI-T1 - BI-T0

*>  --- SIN loop --------------------------------------------------------
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T0
    PERFORM VARYING BI-I FROM 1 BY 1 UNTIL BI-I > BI-N
        COMPUTE BI-Y = BI-C * BI-I
        COMPUTE BI-X = FUNCTION SIN (BI-Y)
        COMPUTE BI-S3 = BI-S3 + BI-X
    END-PERFORM
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T1
    COMPUTE BI-SEC-SIN = BI-T1 - BI-T0

*>  --- COS loop --------------------------------------------------------
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T0
    PERFORM VARYING BI-I FROM 1 BY 1 UNTIL BI-I > BI-N
        COMPUTE BI-Y = BI-C * BI-I
        COMPUTE BI-X = FUNCTION COS (BI-Y)
        COMPUTE BI-S4 = BI-S4 + BI-X
    END-PERFORM
    CALL "PF-CLOCK" USING PF-SECONDS
    MOVE PF-SECONDS TO BI-T1
    COMPUTE BI-SEC-COS = BI-T1 - BI-T0

*>  --- per-call nanoseconds = (loop - baseline) / N * 1e9 --------------
    COMPUTE BI-NS-EXP  = (BI-SEC-EXP  - BI-SEC-BASE) / BI-N * 1000000000
    COMPUTE BI-NS-SQRT = (BI-SEC-SQRT - BI-SEC-BASE) / BI-N * 1000000000
    COMPUTE BI-NS-SIN  = (BI-SEC-SIN  - BI-SEC-BASE) / BI-N * 1000000000
    COMPUTE BI-NS-COS  = (BI-SEC-COS  - BI-SEC-BASE) / BI-N * 1000000000

    DISPLAY "N=" BI-N
    DISPLAY "SUMS " BI-S0 " " BI-S1 " " BI-S2 " " BI-S3 " " BI-S4
    DISPLAY "SEC-BASE=" BI-SEC-BASE
    DISPLAY "SEC-EXP="  BI-SEC-EXP
    DISPLAY "SEC-SQRT=" BI-SEC-SQRT
    DISPLAY "SEC-SIN="  BI-SEC-SIN
    DISPLAY "SEC-COS="  BI-SEC-COS
    DISPLAY "NS-PER-EXP="  BI-NS-EXP
    DISPLAY "NS-PER-SQRT=" BI-NS-SQRT
    DISPLAY "NS-PER-SIN="  BI-NS-SIN
    DISPLAY "NS-PER-COS="  BI-NS-COS
    MOVE 0 TO RETURN-CODE
    STOP RUN.
