*> tests/cobol/sampler-harness.cob -> build/sampler-harness
*> The thin probe the sampler Hypothesis property tests drive on constructed
*> logit vectors, the same env-var-path, one-case-per-run idiom as the M2-M5
*> harnesses (forward-harness in particular). It CALLs only SAMPLER's entries
*> (SM-SEED, SM-SAMPLE), never a libc/OpenBLAS symbol, so the FFI_Audit
*> classifies every CALL target as a COBOL program-id and this links with no
*> BLAS and no platform wrapper.
*>
*> One fixed-length ORGANIZATION SEQUENTIAL record of raw native little-endian
*> bytes in each direction (RECORDING MODE F, no record prefix or newline); the
*> Python driver packs/unpacks with struct "<".
*>
*> Input record (COBOTRON_HARNESS_IN, 513052 bytes):
*>   mode   i32 (BINARY-LONG)  SM-MODE   (0 greedy, 1 temperature)
*>   temp   f64 (COMP-2)       SM-TEMP   (> 0; read only when mode = 1)
*>   topk   i32 (BINARY-LONG)  SM-TOP-K  (0 = no count limit)
*>   topp   f64 (COMP-2)       SM-TOP-P  (0 < p <= 1)
*>   seed   i32 (BINARY-LONG)  SM-SEED-VALUE
*>   logits f32[128256] (COMP-1)         the Logit_Vector to sample from
*> Python: struct.pack("<i d i d i" + "f"*128256, mode, temp, topk, topp, seed,
*>   *logits)
*>
*> Output record (COBOTRON_HARNESS_OUT, 20 bytes):
*>   id     i32 (BINARY-LONG)  selected token id (0 when no token selected)
*>   rc     i32 (BINARY-LONG)  the SM-SAMPLE Result_Code (0 ok, -1 refused)
*>   count  i32 (BINARY-LONG)  candidate count (0 for greedy; the temperature
*>                             path reports the final candidate count)
*>   sum    f64 (COMP-2)       candidate probability sum (0 for greedy; the
*>                             temperature path reports the renormalised sum ~1)
*> Python: struct.unpack("<i i i d", data)
*>
*> The driver CALLs SM-SEED first when mode is temperature (greedy never seeds),
*> then SM-SAMPLE, and reports the selected id, the Result_Code, and (from the
*> additive SM-RESULT-COUNT / SM-RESULT-SUM) the final candidate count and
*> probability sum. For greedy there is no candidate set, so both are 0.
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) is raw
*>    bytes with no length prefix or newline, so Python and COBOL exchange each
*>    record byte-for-byte via struct "<".
*>  - A group MOVE of SH-IN-LOGITS (a COMP-1 OCCURS 128256 group, 513024 bytes)
*>    into SM-LOGITS copies the whole Logit_Vector bit-for-bit by shape+size.
*>  - MOVE RETURN-CODE TO SH-OUT-RC captures SM-SAMPLE's Result_Code before any
*>    later statement overwrites RETURN-CODE.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit status 0
*>    (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. SAMPLER-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT SH-IN-FILE ASSIGN TO SH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS SH-IN-FS.
    SELECT SH-OUT-FILE ASSIGN TO SH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS SH-OUT-FS.

DATA DIVISION.
FILE SECTION.
FD SH-IN-FILE
   RECORDING MODE IS F.
01 SH-IN-REC.
   05 SH-IN-MODE        BINARY-LONG.
   05 SH-IN-TEMP        COMP-2.
   05 SH-IN-TOPK        BINARY-LONG.
   05 SH-IN-TOPP        COMP-2.
   05 SH-IN-SEED        BINARY-LONG.
   05 SH-IN-LOGITS.
      10 SH-IN-LOGITS-EL  COMP-1 OCCURS 128256 TIMES.

FD SH-OUT-FILE
   RECORDING MODE IS F.
01 SH-OUT-REC.
   05 SH-OUT-ID         BINARY-LONG.
   05 SH-OUT-RC         BINARY-LONG.
   05 SH-OUT-COUNT      BINARY-LONG.
   05 SH-OUT-SUM        COMP-2.

WORKING-STORAGE SECTION.
01 SH-IN-PATH           PIC X(256).
01 SH-OUT-PATH          PIC X(256).
01 SH-IN-FS             PIC XX.
01 SH-OUT-FS            PIC XX.
*> The caller-owned 128256-float buffer passed to SM-SAMPLE as SM-LOGITS.
01 SM-LOGITS.
   05 SM-LOGITS-EL      COMP-1 OCCURS 128256 TIMES.
*> SM-SEED-VALUE, SM-PARAMS and SM-RESULT, the caller-side sampler records.
   COPY "sampler.cpy".

PROCEDURE DIVISION.
MAIN.
    ACCEPT SH-IN-PATH  FROM ENVIRONMENT "COBOTRON_HARNESS_IN"
    ACCEPT SH-OUT-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_OUT"
    OPEN INPUT SH-IN-FILE
    IF SH-IN-FS NOT = "00"
        DISPLAY "sampler-harness: cannot open input " SH-IN-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ SH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE SH-IN-FILE

    MOVE SH-IN-MODE TO SM-MODE
    MOVE SH-IN-TEMP TO SM-TEMP
    MOVE SH-IN-TOPK TO SM-TOP-K
    MOVE SH-IN-TOPP TO SM-TOP-P
    MOVE SH-IN-SEED TO SM-SEED-VALUE
    MOVE SH-IN-LOGITS TO SM-LOGITS

    *> Defaults; the candidate count and sum stay 0 for greedy.
    MOVE 0 TO SH-OUT-ID
    MOVE 0 TO SH-OUT-RC
    MOVE 0 TO SH-OUT-COUNT
    MOVE 0 TO SH-OUT-SUM

    *> Greedy never seeds; temperature seeds once before sampling.
    IF SM-MODE = 1
        CALL "SM-SEED" USING SM-SEED-VALUE
        END-CALL
    END-IF
    CALL "SM-SAMPLE" USING SM-LOGITS SM-PARAMS SM-RESULT
    END-CALL
    MOVE RETURN-CODE TO SH-OUT-RC
    IF SH-OUT-RC = 0
        MOVE SM-RESULT-ID TO SH-OUT-ID
    END-IF
    *> The temperature path fills SM-RESULT-COUNT / SM-RESULT-SUM with the final
    *> candidate count and probability sum; greedy and a refusal leave them 0/0.
    MOVE SM-RESULT-COUNT TO SH-OUT-COUNT
    MOVE SM-RESULT-SUM TO SH-OUT-SUM

    OPEN OUTPUT SH-OUT-FILE
    IF SH-OUT-FS NOT = "00"
        DISPLAY "sampler-harness: cannot open output " SH-OUT-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    WRITE SH-OUT-REC
    END-WRITE
    CLOSE SH-OUT-FILE
    MOVE 0 TO RETURN-CODE
    STOP RUN.
