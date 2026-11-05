*> tests/cobol/weight-loader-harness.cob -> build/weight-loader-harness
*> A thin driver that lets the Python property tests (tasks 4.2, 4.5, 4.6)
*> exercise the Weight_Loader. It reads one generated case from a binary
*> input file, CALLs the matching WEIGHT-LOADER ENTRY, and writes the
*> outputs as raw little-endian bytes to a binary output file. It never
*> calls a library symbol: every CALL target is an uppercase WEIGHT-LOADER
*> program-id ("WL-CHECKSUM-BUF", "WL-LOAD", "WL-TENSOR-PTR", "WL-UNMAP"),
*> which the FFI_Audit classifies as a permitted COBOL program-id.
*>
*> The two file paths come from the environment, as in platform-harness:
*>   COBOTRON_HARNESS_IN   binary input case  (read)
*>   COBOTRON_HARNESS_OUT  binary output      (written)
*>
*> Operations (WH-IN-OP):
*>   1 CHECKSUM : checksum WH-IN-BUF (19,200 bytes) via WL-CHECKSUM-BUF;
*>               used now by the Header_Checksum property test (task 4.2).
*>   2 READ     : WL-LOAD the path, WL-TENSOR-PTR the name, then read the
*>               float32 at element WH-IN-ELEM through the loader pointer;
*>               used by the tensor-read property test (task 4.5).
*>   3 NAME     : WL-LOAD the path, WL-TENSOR-PTR the name, report the
*>               pointer/dims/Result_Code only; used by the name-lookup
*>               property test (task 4.6) for the unknown-name cases
*>               (non-canonical, empty, wrong-case, one-byte-off).
*>   4 PRELOAD  : WL-TENSOR-PTR the name WITHOUT any WL-LOAD, in a fresh
*>               process where no successful load has happened; reports the
*>               pointer/dims/Result_Code only. This is the pre-load case
*>               of the name-lookup property test (task 4.6, R6.6): a
*>               lookup requested before a successful load must miss.
*> In task 4.1 the WL-LOAD / WL-TENSOR-PTR bodies are stubs, so ops 2 and 3
*> report a miss; only op 1 is exercised by this task's gate.
*>
*> Binary record layout (native little-endian; fixed-length RECORDING MODE
*> F, so raw bytes with no record prefix or newline; the Python driver
*> packs/unpacks with struct "<").
*>
*> Input record (23,376 bytes):
*>   op       i32    operation code (1 CHECKSUM, 2 READ, 3 NAME, 4 PRELOAD)
*>   pathlen  i32    bytes of the path used (ops 2/3)
*>   elem     u64    element index to read (op 2)
*>   name     bytes[64]   tensor name, space-padded (ops 2/3)
*>   path     bytes[4096] weight-file path, not NUL-terminated here
*>   buf      bytes[19200] the buffer to checksum (op 1)
*>
*> Output record (36 bytes):
*>   rc       i32    the primary Result_Code (0 or -1)
*>   ptrnull  i32    1 if WL-TENSOR-PTR returned NULL, else 0
*>   dim0     i32    reported tensor dim0
*>   dim1     i32    reported tensor dim1
*>   cklow    u64    Header_Checksum A half (op 1)
*>   ckhigh   u64    Header_Checksum B half (op 1)
*>   value    f32    float32 read through the loader pointer (op 2)
*>
*> Non-obvious COBOL features used here (one line each):
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) is raw
*>    bytes with no length prefix or newline, so Python and COBOL exchange
*>    the record byte-for-byte.
*>  - SET WH-BUF-PTR TO ADDRESS OF WH-IN-BUF hands the loader the address
*>    of the in-record buffer; WL-CHECKSUM-BUF lays its own window over it.
*>  - MOVE LOW-VALUES then MOVE WH-IN-PATH(1:pathlen) leaves a trailing NUL,
*>    so WH-PATHBUF is a C NUL-terminated path whose ADDRESS is handed to
*>    WL-LOAD, which forwards it to PF-MAP-FILE.
*>  - SET ADDRESS OF WH-VALUE-WIN TO WL-TENSOR-POINTER then SET ... UP BY a
*>    u64 byte offset reads a float32 at element WH-IN-ELEM directly from
*>    the mapped tensor, no copy; the 4*index offset is held in a u64
*>    because a tensor's element offset can exceed a 32-bit range.
IDENTIFICATION DIVISION.
PROGRAM-ID. WEIGHT-LOADER-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT WH-IN-FILE ASSIGN TO WH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS WH-IN-FS.
    SELECT WH-OUT-FILE ASSIGN TO WH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS WH-OUT-FS.

DATA DIVISION.
FILE SECTION.
FD WH-IN-FILE
   RECORDING MODE IS F.
01 WH-IN-REC.
   05 WH-IN-OP         BINARY-LONG.
   05 WH-IN-PATHLEN    BINARY-LONG.
   05 WH-IN-ELEM       BINARY-DOUBLE UNSIGNED.
   05 WH-IN-NAME       PIC X(64).
   05 WH-IN-PATHDATA   PIC X(4096).
   05 WH-IN-BUF        PIC X(19200).

FD WH-OUT-FILE
   RECORDING MODE IS F.
01 WH-OUT-REC.
   05 WH-OUT-RC        BINARY-LONG.
   05 WH-OUT-PTRNULL   BINARY-LONG.
   05 WH-OUT-DIM0      BINARY-LONG.
   05 WH-OUT-DIM1      BINARY-LONG.
   05 WH-OUT-CKLOW     BINARY-DOUBLE UNSIGNED.
   05 WH-OUT-CKHIGH    BINARY-DOUBLE UNSIGNED.
   05 WH-OUT-VALUE     COMP-1.

WORKING-STORAGE SECTION.
01 WH-IN-PATH          PIC X(256).
01 WH-OUT-PATH         PIC X(256).
01 WH-IN-FS            PIC XX.
01 WH-OUT-FS           PIC XX.

*> Address of the in-record checksum buffer, handed to WL-CHECKSUM-BUF.
01 WH-BUF-PTR          USAGE POINTER.
*> NUL-terminated weight-file path handed (by address) to WL-LOAD.
01 WH-PATHBUF          PIC X(4097).
01 WH-ELEM-OFFSET      BINARY-DOUBLE UNSIGNED.

*> Caller-side argument records for the WEIGHT-LOADER entries.
   COPY "weight-loader.cpy".

LINKAGE SECTION.
*> A 4-byte window laid at the tensor pointer to read a single float32.
01 WH-VALUE-WIN        COMP-1.

PROCEDURE DIVISION.
MAIN.
    ACCEPT WH-IN-PATH  FROM ENVIRONMENT "COBOTRON_HARNESS_IN"
    ACCEPT WH-OUT-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_OUT"
    OPEN INPUT WH-IN-FILE
    IF WH-IN-FS NOT = "00"
        DISPLAY "weight-loader-harness: cannot open input " WH-IN-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ WH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE WH-IN-FILE

    INITIALIZE WH-OUT-REC

    EVALUATE WH-IN-OP
        WHEN 1 PERFORM DO-CHECKSUM
        WHEN 2 PERFORM DO-READ
        WHEN 3 PERFORM DO-NAME
        WHEN 4 PERFORM DO-NAME-PRELOAD
        WHEN OTHER
            DISPLAY "weight-loader-harness: unknown op " WH-IN-OP
            MOVE 1 TO RETURN-CODE
            STOP RUN
    END-EVALUATE

    OPEN OUTPUT WH-OUT-FILE
    IF WH-OUT-FS NOT = "00"
        DISPLAY "weight-loader-harness: cannot open output " WH-OUT-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    WRITE WH-OUT-REC
    END-WRITE
    CLOSE WH-OUT-FILE
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- CHECKSUM: Header_Checksum over the 19,200-byte buffer ----------
DO-CHECKSUM.
    SET WH-BUF-PTR TO ADDRESS OF WH-IN-BUF
    CALL "WL-CHECKSUM-BUF" USING WH-BUF-PTR WH-OUT-CKLOW WH-OUT-CKHIGH
    END-CALL
    MOVE RETURN-CODE TO WH-OUT-RC.

*> ---- READ: load, look up a tensor, read one float32 ----------------
DO-READ.
    PERFORM DO-LOAD-AND-LOOKUP
    IF WH-OUT-PTRNULL = 0
        SET ADDRESS OF WH-VALUE-WIN TO WL-TENSOR-POINTER
        COMPUTE WH-ELEM-OFFSET = WH-IN-ELEM * 4
        SET ADDRESS OF WH-VALUE-WIN UP BY WH-ELEM-OFFSET
        MOVE WH-VALUE-WIN TO WH-OUT-VALUE
    END-IF.

*> ---- NAME: load and look up a tensor, no value read ----------------
DO-NAME.
    PERFORM DO-LOAD-AND-LOOKUP.

*> ---- PRELOAD: look up a tensor WITHOUT any WL-LOAD -----------------
*> A fresh harness process has never run a successful WL-LOAD, so the
*> loader's persisted WL-LOADED-FLAG is still "N". Calling WL-TENSOR-PTR
*> here exercises the pre-load path (R6.6): it must set the pointer NULL,
*> both dims 0, and RETURN-CODE -1 without touching any mapping.
DO-NAME-PRELOAD.
    MOVE WH-IN-NAME TO WL-TENSOR-NAME
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    MOVE RETURN-CODE TO WH-OUT-RC
    MOVE WL-TENSOR-DIM0 TO WH-OUT-DIM0
    MOVE WL-TENSOR-DIM1 TO WH-OUT-DIM1
    IF WL-TENSOR-POINTER = NULL
        MOVE 1 TO WH-OUT-PTRNULL
    ELSE
        MOVE 0 TO WH-OUT-PTRNULL
    END-IF.

*> ---- Shared: WL-LOAD then WL-TENSOR-PTR ----------------------------
DO-LOAD-AND-LOOKUP.
    MOVE LOW-VALUES TO WH-PATHBUF
    IF WH-IN-PATHLEN > 0
        MOVE WH-IN-PATHDATA (1:WH-IN-PATHLEN)
             TO WH-PATHBUF (1:WH-IN-PATHLEN)
    END-IF
    SET WL-PATH-PTR TO ADDRESS OF WH-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    MOVE RETURN-CODE TO WH-OUT-RC
    MOVE WH-IN-NAME TO WL-TENSOR-NAME
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    MOVE RETURN-CODE TO WH-OUT-RC
    MOVE WL-TENSOR-DIM0 TO WH-OUT-DIM0
    MOVE WL-TENSOR-DIM1 TO WH-OUT-DIM1
    IF WL-TENSOR-POINTER = NULL
        MOVE 1 TO WH-OUT-PTRNULL
    ELSE
        MOVE 0 TO WH-OUT-PTRNULL
    END-IF.
