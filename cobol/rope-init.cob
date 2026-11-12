*> cobol/rope-init.cob (program-id ROPE-INIT, data prefix RP-)
*> Precomputes the RoPE cosine/sine tables for all 2048 positions once, with
*> the Llama 3 frequency scaling, into the EXTERNAL RP-TABLES that ROPE reads
*> (Requirement 2).
*>
*>   CALL "RP-INIT"   (no caller arguments; reads header scalars, writes tables)
*>
*> It first CALLs "WL-HEADER-SCALARS" to obtain theta / factor / low / high /
*> original-max from the validated weight-file header (R2.1). If no load is
*> active that accessor returns -1; RP-INIT then marks RP-READY not-ready,
*> builds no table, and returns -1 (R2.7). Otherwise it computes the 32 base
*> inverse frequencies and the Llama 3 scaling in COMP-2, fills RP-COS/RP-SIN
*> for all 2048 positions x 32 pairs, and only then sets RP-READY to "Y" and
*> returns 0, so no partial table is ever visible (R2.3-R2.5).
*>
*> COBOL notes (the maintainer does not read COBOL; one sentence each):
*>  - COPYing rope.cpy declares the EXTERNAL RP-TABLES so this program (the
*>    writer) and ROPE (the reader) share one table storage for the run unit;
*>    COPYing weight-loader.cpy brings in the WL-SCALARS record the accessor
*>    fills (those WL- items just occupy this program's WORKING-STORAGE).
*>  - An EXTERNAL item carries no VALUE, so RP-READY is binary zeros until
*>    this program explicitly sets it; it is set to "Y" only after both tables
*>    are fully written, which is what makes a ROPE call before init fail.
*>  - FUNCTION PI supplies the constant pi and the "**" operator raises theta
*>    to the fractional power (i / 32) for each base inverse frequency.
*>  - The Oracle's np.where frequency-scaling cascade (keep short wavelengths,
*>    divide long ones by the factor, interpolate the medium band) is written
*>    here as the equivalent per-i IF/ELSE (an EVALUATE TRUE) branch.
*>  - The table build is 2048 x 32 x 2 = 131,072 FUNCTION COS / FUNCTION SIN
*>    evaluations (~10 s, once per run), the reason the full gate is a
*>    checkpoint cost rather than a per-task one.
*>  - This program is not INITIAL, so it keeps its WORKING-STORAGE across
*>    CALLs; every ENTRY ends in GOBACK and the helper paragraphs (none here)
*>    would follow all entries, the ordering whose violation crashed
*>    PF-MAP-FILE in M2.
IDENTIFICATION DIVISION.
PROGRAM-ID. ROPE-INIT.

DATA DIVISION.
WORKING-STORAGE SECTION.
   COPY "rope.cpy".
   COPY "weight-loader.cpy".

*> ---- Scratch for the frequency and table computation (all COMP-2) ----
01 RP-I                 BINARY-LONG.
01 RP-P                 BINARY-LONG.
01 RP-PI                COMP-2.
01 RP-THETA             COMP-2.
01 RP-FACTOR            COMP-2.
01 RP-LOW               COMP-2.
01 RP-HIGH              COMP-2.
01 RP-ORIG              COMP-2.
01 RP-EXP-DEN           COMP-2 VALUE 32.
01 RP-EXP               COMP-2.
01 RP-INV               COMP-2.
01 RP-INVS              COMP-2.
01 RP-WAVELEN           COMP-2.
01 RP-LOW-WL            COMP-2.
01 RP-HIGH-WL           COMP-2.
01 RP-SMOOTH            COMP-2.
01 RP-ANGLE             COMP-2.
*> The 32 Llama 3-scaled inverse frequencies, one per pair index.
01 RP-FREQ-TBL.
   05 RP-INVFREQ        COMP-2 OCCURS 32 TIMES.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. CALLs arrive at RP-INIT below; if the
*> program is ever CALLed by its program-id it simply returns.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- RP-INIT: build the RoPE cos/sin tables -------------------------
ENTRY "RP-INIT".
    *> Header scalars first (R2.1). A -1 means no successful load is active:
    *> mark the tables not-ready, build nothing, return -1 (R2.7).
    CALL "WL-HEADER-SCALARS" USING WL-SCALARS
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE "N" TO RP-READY
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> A rebuild must never leave stale readiness while the tables are being
    *> rewritten, so drop readiness up front; it is restored only at the end.
    MOVE "N" TO RP-READY

    MOVE WL-S-ROPE-THETA     TO RP-THETA
    MOVE WL-S-ROPE-FACTOR    TO RP-FACTOR
    MOVE WL-S-ROPE-LOW-FREQ  TO RP-LOW
    MOVE WL-S-ROPE-HIGH-FREQ TO RP-HIGH
    MOVE WL-S-ROPE-ORIG-MAX  TO RP-ORIG
    COMPUTE RP-PI = FUNCTION PI
    *> low-wavelength / high-wavelength thresholds: 8192 and 2048.
    COMPUTE RP-LOW-WL  = RP-ORIG / RP-LOW
    COMPUTE RP-HIGH-WL = RP-ORIG / RP-HIGH

    *> The 32 base inverse frequencies with the Llama 3 scaling (R2.3),
    *> exactly the Oracle's llama3_inv_freq cascade.
    PERFORM VARYING RP-I FROM 0 BY 1 UNTIL RP-I > 31
        COMPUTE RP-EXP = RP-I / RP-EXP-DEN
        COMPUTE RP-INV = 1 / (RP-THETA ** RP-EXP)
        COMPUTE RP-WAVELEN = (2 * RP-PI) / RP-INV
        EVALUATE TRUE
            WHEN RP-WAVELEN > RP-LOW-WL
                *> long wavelength: divide by the factor
                COMPUTE RP-INVS = RP-INV / RP-FACTOR
            WHEN RP-WAVELEN < RP-HIGH-WL
                *> short wavelength: keep unscaled
                MOVE RP-INV TO RP-INVS
            WHEN OTHER
                *> medium band: smooth interpolation
                COMPUTE RP-SMOOTH =
                    (RP-ORIG / RP-WAVELEN - RP-LOW) / (RP-HIGH - RP-LOW)
                COMPUTE RP-INVS =
                    (1 - RP-SMOOTH) / RP-FACTOR * RP-INV
                    + RP-SMOOTH * RP-INV
        END-EVALUATE
        MOVE RP-INVS TO RP-INVFREQ (RP-I + 1)
    END-PERFORM

    *> Fill the tables for every position p and pair i (R2.4). The angle and
    *> the trig run in COMP-2; storing into the COMP-1 table rounds each value
    *> to float32. Only 32 values per position are stored; a 64-wide head
    *> reads pair i for both element i and element i+32.
    PERFORM VARYING RP-P FROM 0 BY 1 UNTIL RP-P > 2047
        PERFORM VARYING RP-I FROM 0 BY 1 UNTIL RP-I > 31
            COMPUTE RP-ANGLE = RP-P * RP-INVFREQ (RP-I + 1)
            COMPUTE RP-COS-EL (RP-P + 1, RP-I + 1) = FUNCTION COS (RP-ANGLE)
            COMPUTE RP-SIN-EL (RP-P + 1, RP-I + 1) = FUNCTION SIN (RP-ANGLE)
        END-PERFORM
    END-PERFORM

    *> Both tables fully written: mark ready, then succeed (R2.5).
    MOVE "Y" TO RP-READY
    MOVE 0 TO RETURN-CODE
    GOBACK.
