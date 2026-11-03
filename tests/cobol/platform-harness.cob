*> tests/cobol/platform-harness.cob -> build/platform-harness  (M2, task 7.1)
*> A thin driver that lets the Python property tests (tasks 8.1-8.4) exercise
*> the Platform wrapper. It reads one generated case from a binary input file,
*> CALLs the matching PLATFORM wrapper ENTRY, and writes the outputs and the
*> Result_Code(s) to a binary output file. It never calls a library symbol:
*> every CALL target is one of the uppercase wrapper entry names
*> ("PF-MAP-FILE", "PF-UNMAP-FILE", "PF-CLOCK", "PF-FLUSH", "PF-IS-TTY",
*> "PF-TERM-SIZE", "PF-RAW-MODE", "PF-COOKED-MODE", "PF-DISCARD-INPUT"), so
*> the FFI_Audit classifies each as a permitted COBOL program-id.
*>
*> The two file paths come from the environment, as in blas-harness:
*>   COBOTRON_HARNESS_IN   binary input case  (read)
*>   COBOTRON_HARNESS_OUT  binary output      (written)
*>
*> Binary record layout (native little-endian; fixed length, so raw bytes
*> with no record prefix or newline; the Python driver packs/unpacks with
*> struct "<").
*>
*> Input record (4 104 bytes = 2 x i32 header + 4096-byte path):
*>   op       i32    1 MAP, 2 UNMAP-BOGUS, 3 CLOCK, 4 FLUSH, 5 IS-TTY,
*>                   6 TERM-SIZE, 7 RAW-MODE, 8 COOKED-MODE, 9 DISCARD-INPUT
*>   pathlen  i32    bytes of the path (MAP only)
*>   path     bytes[4096]  the file path (not NUL-terminated here)
*>
*> Output record (65 592 bytes):
*>   rc1      i32    the (primary) Result_Code (0 or -1)
*>   rc2      i32    first PF-UNMAP-FILE rc (MAP) / second PF-CLOCK rc (CLOCK)
*>   rc3      i32    second PF-UNMAP-FILE rc (MAP)
*>   ptrnull  i32    1 if a failed MAP left the out-pointer NULL, else 0
*>   istty    i32    PF-IS-TTY result
*>   rows     i32    PF-TERM-SIZE rows
*>   cols     i32    PF-TERM-SIZE cols
*>   nbytes   i32    bytes echoed from the mapping (MAP)
*>   maplen   u64    PF-MAP-FILE length (sentinel 123456789 if MAP failed)
*>   sec1     f64    first  PF-CLOCK seconds
*>   sec2     f64    second PF-CLOCK seconds
*>   bytes    bytes[65536]  the first nbytes of the mapped file (MAP)
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) is raw
*>    bytes with no length prefix or newline, so Python and COBOL exchange the
*>    record byte-for-byte.
*>  - MOVE LOW-VALUES then MOVE PH-IN-PATH(1:pathlen) leaves a trailing NUL, so
*>    the buffer is a C NUL-terminated path; its ADDRESS is handed to the
*>    wrapper as the path pointer.
*>  - SET ADDRESS OF PH-WINDOW TO PH-MAP-PTR lays a PIC X window over the
*>    mapped file so reference modification PH-WINDOW(1:nbytes) reads the
*>    mapped bytes without any further system call.
*>  - PH-MAP-LEN is pre-set to a sentinel before PF-MAP-FILE, so a failed map
*>    (which leaves the caller's length untouched) is observable as that
*>    sentinel in the output.
IDENTIFICATION DIVISION.
PROGRAM-ID. PLATFORM-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT PH-IN-FILE ASSIGN TO PH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS PH-IN-FS.
    SELECT PH-OUT-FILE ASSIGN TO PH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS PH-OUT-FS.

DATA DIVISION.
FILE SECTION.
FD PH-IN-FILE
   RECORDING MODE IS F.
01 PH-IN-REC.
   05 PH-IN-OP         BINARY-LONG.
   05 PH-IN-PATHLEN    BINARY-LONG.
   05 PH-IN-PATHDATA   PIC X(4096).

FD PH-OUT-FILE
   RECORDING MODE IS F.
01 PH-OUT-REC.
   05 PH-OUT-RC1       BINARY-LONG.
   05 PH-OUT-RC2       BINARY-LONG.
   05 PH-OUT-RC3       BINARY-LONG.
   05 PH-OUT-PTRNULL   BINARY-LONG.
   05 PH-OUT-ISTTY     BINARY-LONG.
   05 PH-OUT-ROWS      BINARY-LONG.
   05 PH-OUT-COLS      BINARY-LONG.
   05 PH-OUT-NBYTES    BINARY-LONG.
   05 PH-OUT-MAPLEN    BINARY-DOUBLE UNSIGNED.
   05 PH-OUT-SEC1      COMP-2.
   05 PH-OUT-SEC2      COMP-2.
   05 PH-OUT-BYTES     PIC X(65536).

WORKING-STORAGE SECTION.
01 PH-IN-PATH          PIC X(256).
01 PH-OUT-PATH         PIC X(256).
01 PH-IN-FS            PIC XX.
01 PH-OUT-FS           PIC XX.
01 PH-LEN-SENTINEL     BINARY-DOUBLE UNSIGNED VALUE 123456789.
01 PH-ROW-SENTINEL     BINARY-LONG VALUE -12345.

*> NUL-terminated path handed to PF-MAP-FILE, plus its address.
01 PH-PATHBUF          PIC X(4097).
01 PH-PATH-PTR         USAGE POINTER.
*> Caller-side outputs for PF-MAP-FILE / PF-UNMAP-FILE.
01 PH-MAP-PTR          USAGE POINTER.
01 PH-MAP-LEN          BINARY-DOUBLE UNSIGNED.
*> A never-mapped pointer/length for the unknown-unmap case.
01 PH-DUMMY            PIC X(16).
01 PH-FAKE-PTR         USAGE POINTER.
01 PH-FAKE-LEN         BINARY-DOUBLE UNSIGNED VALUE 4096.
*> Scratch for the other operations.
01 PH-SEC              COMP-2.
01 PH-ISTTY            BINARY-LONG.
01 PH-ROWS             BINARY-LONG.
01 PH-COLS             BINARY-LONG.
01 PH-NBYTES           BINARY-LONG.

LINKAGE SECTION.
*> A window laid over the mapping to read its bytes back.
01 PH-WINDOW           PIC X(65536).

PROCEDURE DIVISION.
MAIN.
    ACCEPT PH-IN-PATH  FROM ENVIRONMENT "COBOTRON_HARNESS_IN"
    ACCEPT PH-OUT-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_OUT"
    OPEN INPUT PH-IN-FILE
    IF PH-IN-FS NOT = "00"
        DISPLAY "platform-harness: cannot open input " PH-IN-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ PH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE PH-IN-FILE

    INITIALIZE PH-OUT-REC
    MOVE PH-LEN-SENTINEL TO PH-OUT-MAPLEN

    EVALUATE PH-IN-OP
        WHEN 1 PERFORM DO-MAP
        WHEN 2 PERFORM DO-UNMAP-BOGUS
        WHEN 3 PERFORM DO-CLOCK
        WHEN 4 PERFORM DO-FLUSH
        WHEN 5 PERFORM DO-IS-TTY
        WHEN 6 PERFORM DO-TERM-SIZE
        WHEN 7 PERFORM DO-RAW-MODE
        WHEN 8 PERFORM DO-COOKED-MODE
        WHEN 9 PERFORM DO-DISCARD-INPUT
        WHEN OTHER
            DISPLAY "platform-harness: unknown op " PH-IN-OP
            MOVE 1 TO RETURN-CODE
            STOP RUN
    END-EVALUATE

    OPEN OUTPUT PH-OUT-FILE
    IF PH-OUT-FS NOT = "00"
        DISPLAY "platform-harness: cannot open output " PH-OUT-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    WRITE PH-OUT-REC
    END-WRITE
    CLOSE PH-OUT-FILE
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- MAP: map a file, read it back, then unmap twice ----------------
DO-MAP.
    MOVE LOW-VALUES TO PH-PATHBUF
    IF PH-IN-PATHLEN > 0
        MOVE PH-IN-PATHDATA (1:PH-IN-PATHLEN) TO PH-PATHBUF (1:PH-IN-PATHLEN)
    END-IF
    SET PH-PATH-PTR TO ADDRESS OF PH-PATHBUF
    *> Sentinel the outputs so a failed map is observable as unchanged.
    MOVE PH-LEN-SENTINEL TO PH-MAP-LEN
    SET PH-MAP-PTR TO NULL
    CALL "PF-MAP-FILE" USING PH-PATH-PTR PH-MAP-PTR PH-MAP-LEN
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1
    MOVE PH-MAP-LEN TO PH-OUT-MAPLEN
    IF PH-OUT-RC1 = 0
        *> Echo up to 65536 mapped bytes.
        IF PH-MAP-LEN > 65536
            MOVE 65536 TO PH-NBYTES
        ELSE
            MOVE PH-MAP-LEN TO PH-NBYTES
        END-IF
        SET ADDRESS OF PH-WINDOW TO PH-MAP-PTR
        IF PH-NBYTES > 0
            MOVE PH-WINDOW (1:PH-NBYTES) TO PH-OUT-BYTES (1:PH-NBYTES)
        END-IF
        MOVE PH-NBYTES TO PH-OUT-NBYTES
        *> First unmap should succeed; the second should fail (-1).
        CALL "PF-UNMAP-FILE" USING PH-MAP-PTR PH-MAP-LEN
        END-CALL
        MOVE RETURN-CODE TO PH-OUT-RC2
        CALL "PF-UNMAP-FILE" USING PH-MAP-PTR PH-MAP-LEN
        END-CALL
        MOVE RETURN-CODE TO PH-OUT-RC3
    ELSE
        IF PH-MAP-PTR = NULL
            MOVE 1 TO PH-OUT-PTRNULL
        ELSE
            MOVE 0 TO PH-OUT-PTRNULL
        END-IF
    END-IF.

*> ---- UNMAP-BOGUS: unmap a never-mapped pointer (must fail) -----------
DO-UNMAP-BOGUS.
    SET PH-FAKE-PTR TO ADDRESS OF PH-DUMMY
    CALL "PF-UNMAP-FILE" USING PH-FAKE-PTR PH-FAKE-LEN
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1.

*> ---- CLOCK: two successive monotonic readings -----------------------
DO-CLOCK.
    CALL "PF-CLOCK" USING PH-SEC
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1
    MOVE PH-SEC TO PH-OUT-SEC1
    CALL "PF-CLOCK" USING PH-SEC
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC2
    MOVE PH-SEC TO PH-OUT-SEC2.

*> ---- FLUSH ----------------------------------------------------------
DO-FLUSH.
    CALL "PF-FLUSH"
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1.

*> ---- IS-TTY ---------------------------------------------------------
DO-IS-TTY.
    CALL "PF-IS-TTY" USING PH-ISTTY
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1
    MOVE PH-ISTTY TO PH-OUT-ISTTY.

*> ---- TERM-SIZE ------------------------------------------------------
DO-TERM-SIZE.
    MOVE PH-ROW-SENTINEL TO PH-ROWS
    MOVE PH-ROW-SENTINEL TO PH-COLS
    CALL "PF-TERM-SIZE" USING PH-ROWS PH-COLS
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1
    MOVE PH-ROWS TO PH-OUT-ROWS
    MOVE PH-COLS TO PH-OUT-COLS.

*> ---- RAW-MODE -------------------------------------------------------
DO-RAW-MODE.
    CALL "PF-RAW-MODE"
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1.

*> ---- COOKED-MODE ----------------------------------------------------
DO-COOKED-MODE.
    CALL "PF-COOKED-MODE"
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1.

*> ---- DISCARD-INPUT --------------------------------------------------
DO-DISCARD-INPUT.
    CALL "PF-DISCARD-INPUT"
    END-CALL
    MOVE RETURN-CODE TO PH-OUT-RC1.
