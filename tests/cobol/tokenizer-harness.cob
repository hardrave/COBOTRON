*> tests/cobol/tokenizer-harness.cob -> build/tokenizer-harness
*> A thin driver that exposes TOKENIZER-ENCODE's internal lookups to the
*> Python property tests. One probe per invocation, the same one-case-per-
*> run idiom as weight-loader-harness. It CALLs only uppercase TOKENIZER-*
*> entry names (TK-UTF8-DECODE here), never a library symbol, so the
*> FFI_Audit classifies every CALL target as a program-id and passes.
*>
*> Task 5.1 implements the `utf8` mode (Property 4 in task 5.2), task 5.3
*> the `membership` mode (Property 5 in task 5.4) and task 5.5 the `merge`
*> mode (Property 6 in task 5.6); task 6.1 adds the `pretokens` mode (the
*> pretokenizer boundary test). An unknown mode is reported and fails.
*>
*> `pretokens` input record (reuses the 4116-byte `utf8` input record):
*>   mode   bytes[16]   "pretokens" space-padded
*>   len    i32         number of input bytes (0..4096)
*>   bytes  bytes[4096] the input byte string (only the first len used)
*>
*> `pretokens` output record (reuses the 16396-byte output record):
*>   status i32         Result_Code: 0 (TK-OK) or 5 (TK-ERR-BAD-UTF8)
*>   offset i32         0-based byte offset of a bad sequence, else -1
*>   count  i32         number of pretokens
*>   ends   i32[4096]   the 0-based *exclusive* byte end of each pretoken;
*>                      pretoken k spans input bytes [ends[k-1] .. ends[k])
*>                      with ends[-1] taken as 0, and ends[count-1] equals
*>                      the input byte length (no byte is dropped)
*>
*> The `pretokens` mode loads COBOTRON_HARNESS_TOK, as `membership` does.
*>
*> `merge` input record (reuses the 4116-byte input length):
*>   mode   bytes[16]   "merge" space-padded
*>   left   i32         the left Regular_Token id of the pair
*>   right  i32         the right Regular_Token id of the pair
*>   (the remaining 4092 bytes are unused padding)
*>
*> `merge` output record (reuses the 16396-byte output length):
*>   present i32        1 when (left, right) is in the Merge_Table, else 0
*>   rank    i32        the entry's rank when present, else -1
*>   result  i32        the entry's result id when present, else -1
*>   (the remaining 16384 bytes are unused padding)
*>
*> The `merge` mode loads COBOTRON_HARNESS_TOK, as `membership` does.
*>
*> The file paths come from the environment, as in the M2/M3 harnesses:
*>   COBOTRON_HARNESS_IN   binary input record  (read)
*>   COBOTRON_HARNESS_OUT  binary output record (written)
*>   COBOTRON_HARNESS_TOK  tokenizer.bin to load for `membership`
*>                         (default models/cobotron/tokenizer.bin)
*>
*> `membership` input record (reuses the 4116-byte input length):
*>   mode   bytes[16]   "membership" space-padded
*>   cp     i32         the probed code point 0..0x10FFFF
*>   (the remaining 4096 bytes are unused padding)
*>
*> `membership` output record (reuses the 16396-byte output length):
*>   letter i32         1 if cp is in class_letter, else 0
*>   number i32         1 if cp is in class_number, else 0
*>   space  i32         1 if cp is in class_whitespace, else 0
*>   contr  i32[8]      membership in contraction_d/e/l/m/r/s/t/v, in order
*>   (the remaining 16352 bytes are unused padding)
*>
*> Binary records are native little-endian, fixed length (RECORDING MODE F,
*> so raw bytes with no record prefix or newline); the Python driver
*> packs/unpacks with struct "<". Code points and counts are int32.
*>
*> `utf8` input record (4116 bytes):
*>   mode   bytes[16]   the probe mode, "utf8" space-padded
*>   len    i32         number of input bytes (0..4096)
*>   bytes  bytes[4096] the input byte string (only the first len used)
*>
*> `utf8` output record (16396 bytes):
*>   status i32         Result_Code: 0 (TK-OK) or 5 (TK-ERR-BAD-UTF8)
*>   offset i32         0-based byte offset of the bad sequence, else -1
*>   count  i32         number of decoded code points (0 on error)
*>   cps    i32[4096]   the decoded code points (first `count` are valid)
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - A fixed-length ORGANIZATION SEQUENTIAL file (RECORDING MODE F) is raw
*>    bytes with no length prefix or newline, so Python and COBOL exchange
*>    the record byte-for-byte via struct "<".
*>  - The caller-side argument records live in WORKING-STORAGE here (not
*>    COPYd, whose matching names sit in the runtime program's LINKAGE):
*>    a caller must own real storage to pass BY REFERENCE. The shorter
*>    HC-OUT (OCCURS 4096) is safe because this driver never feeds the
*>    entry more than 4096 input bytes, so it never asks for more points.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit
*>    status 0 (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TOKENIZER-HARNESS.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT TH-IN-FILE ASSIGN TO TH-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS TH-IN-FS.
    SELECT TH-OUT-FILE ASSIGN TO TH-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS TH-OUT-FS.

DATA DIVISION.
FILE SECTION.
FD TH-IN-FILE
   RECORDING MODE IS F.
01 TH-IN-REC.
   05 TH-IN-MODE       PIC X(16).
   05 TH-IN-LEN        BINARY-LONG.
   05 TH-IN-BYTES      PIC X(4096).
*> `membership` input: mode, then the probed code point. Same 4116-byte
*> record as TH-IN-REC (the two implicitly share the FD's record area),
*> so the fixed-length file holds every mode's record at one length.
01 TH-IN-REC-MEM.
   05 TH-INM-MODE      PIC X(16).
   05 TH-INM-CP        BINARY-LONG.
   05 TH-INM-FILL      PIC X(4096).
*> `merge` input: mode, then the two Regular_Token ids of the pair. Same
*> 4116-byte record; the trailing FILLER keeps the fixed length.
01 TH-IN-REC-MRG.
   05 TH-INR-MODE      PIC X(16).
   05 TH-INR-LEFT      BINARY-LONG.
   05 TH-INR-RIGHT     BINARY-LONG.
   05 TH-INR-FILL      PIC X(4092).

FD TH-OUT-FILE
   RECORDING MODE IS F.
01 TH-OUT-REC.
   05 TH-OUT-STATUS    BINARY-LONG.
   05 TH-OUT-OFFSET    BINARY-LONG.
   05 TH-OUT-COUNT     BINARY-LONG.
   05 TH-OUT-CP        BINARY-LONG OCCURS 4096.
*> `membership` output: the three class results then the eight
*> contraction results (contraction_d/e/l/m/r/s/t/v in fixed order).
*> Same 16396-byte record as TH-OUT-REC; the trailing FILLER pads to
*> that length so the output file stays fixed-length across modes.
01 TH-OUT-REC-MEM.
   05 TH-OUTM-LETTER   BINARY-LONG.
   05 TH-OUTM-NUMBER   BINARY-LONG.
   05 TH-OUTM-SPACE    BINARY-LONG.
   05 TH-OUTM-CONTR    BINARY-LONG OCCURS 8.
   05 TH-OUTM-FILL     PIC X(16352).
*> `merge` output: present (1 found / 0 absent), then the entry's rank and
*> result id (both -1 on an absent pair). Same 16396-byte record; the
*> trailing FILLER pads to the fixed length shared across modes.
01 TH-OUT-REC-MRG.
   05 TH-OUTR-PRESENT  BINARY-LONG.
   05 TH-OUTR-RANK     BINARY-LONG.
   05 TH-OUTR-RESULT   BINARY-LONG.
   05 TH-OUTR-FILL     PIC X(16384).

WORKING-STORAGE SECTION.
01 TH-IN-PATH          PIC X(256).
01 TH-OUT-PATH         PIC X(256).
01 TH-TOK-PATH         PIC X(4096).
01 TH-IN-FS            PIC XX.
01 TH-OUT-FS           PIC XX.
01 TH-J                BINARY-LONG.

*> Caller-side argument records for TK-UTF8-DECODE (mirror the copybook).
01 HC-IN               PIC X(4096).
01 HC-IN-LEN           BINARY-LONG.
01 HC-OUT.
   05 HC-CP            BINARY-LONG OCCURS 4096.
01 HC-COUNT            BINARY-LONG.
01 HC-DIAG.
   05 HC-OFFSET        BINARY-LONG.

*> Caller-side records for TK-LOAD and the membership entries. The
*> `membership` mode must load the tokenizer (the class/contraction
*> tables live in the mapped file); TK-LOAD needs a NUL-terminated path,
*> so the path is copied into a buffer pre-filled with LOW-VALUES and its
*> ADDRESS handed over, the same idiom as tok-cli.
01 HC-PATHBUF          PIC X(4097).
01 HC-PATH-PTR         USAGE POINTER.
01 HC-LOAD-DIAG.
   05 HC-LD-CHECK      PIC X(20).
   05 HC-LD-SECTION    PIC X(20).
   05 HC-LD-INDEX      BINARY-LONG.
01 HC-MEM-CP           BINARY-LONG.
01 HC-MEM-SEC          BINARY-LONG.
01 HC-MEM-RESULT       BINARY-LONG.

*> Caller-side records for TK-FIND-MERGE (the `merge` mode). Like
*> `membership`, the Merge_Table lives in the mapped file, so this mode
*> loads the tokenizer first with the same NUL-terminated-path idiom.
01 HC-MRG-LEFT         BINARY-LONG.
01 HC-MRG-RIGHT        BINARY-LONG.
01 HC-MRG-PRESENT      BINARY-LONG.
01 HC-MRG-RANK         BINARY-LONG.
01 HC-MRG-RESULT       BINARY-LONG.

*> Caller-side records for TK-PRETOKENS (the `pretokens` mode). Like
*> `membership`, the class/contraction tables live in the mapped file, so
*> this mode loads the tokenizer first with the NUL-terminated-path idiom.
*> HC-PT-END (OCCURS 4096) is safe because this driver never feeds the
*> entry more than 4096 input bytes, so it can produce at most 4096
*> pretokens (one per byte in the worst case).
01 HC-PT-OUT.
   05 HC-PT-END        BINARY-LONG OCCURS 4096.
01 HC-PT-COUNT         BINARY-LONG.

PROCEDURE DIVISION.
MAIN.
    ACCEPT TH-IN-PATH  FROM ENVIRONMENT "COBOTRON_HARNESS_IN"
    ACCEPT TH-OUT-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_OUT"
    MOVE SPACES TO TH-TOK-PATH
    ACCEPT TH-TOK-PATH FROM ENVIRONMENT "COBOTRON_HARNESS_TOK"
    IF TH-TOK-PATH = SPACES
        MOVE "models/cobotron/tokenizer.bin" TO TH-TOK-PATH
    END-IF
    OPEN INPUT TH-IN-FILE
    IF TH-IN-FS NOT = "00"
        DISPLAY "tokenizer-harness: cannot open input " TH-IN-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    READ TH-IN-FILE
        AT END CONTINUE
    END-READ
    CLOSE TH-IN-FILE

    INITIALIZE TH-OUT-REC

    EVALUATE TH-IN-MODE
        WHEN "utf8"       PERFORM DO-UTF8
        WHEN "membership" PERFORM DO-MEMBERSHIP
        WHEN "merge"      PERFORM DO-MERGE
        WHEN "pretokens"  PERFORM DO-PRETOKENS
        WHEN OTHER
            DISPLAY "tokenizer-harness: unknown mode '"
                    FUNCTION TRIM (TH-IN-MODE) "'"
            MOVE 1 TO RETURN-CODE
            STOP RUN
    END-EVALUATE

    OPEN OUTPUT TH-OUT-FILE
    IF TH-OUT-FS NOT = "00"
        DISPLAY "tokenizer-harness: cannot open output " TH-OUT-PATH
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    WRITE TH-OUT-REC
    END-WRITE
    CLOSE TH-OUT-FILE
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- utf8: decode the input bytes, report status/offset/code points -
DO-UTF8.
    MOVE TH-IN-LEN TO HC-IN-LEN
    IF HC-IN-LEN < 0
        MOVE 0 TO HC-IN-LEN
    END-IF
    IF HC-IN-LEN > 4096
        MOVE 4096 TO HC-IN-LEN
    END-IF
    MOVE TH-IN-BYTES TO HC-IN
    CALL "TK-UTF8-DECODE" USING HC-IN HC-IN-LEN HC-OUT HC-COUNT HC-DIAG
    END-CALL
    MOVE RETURN-CODE TO TH-OUT-STATUS
    MOVE HC-OFFSET   TO TH-OUT-OFFSET
    MOVE HC-COUNT    TO TH-OUT-COUNT
    PERFORM VARYING TH-J FROM 1 BY 1 UNTIL TH-J > HC-COUNT
        MOVE HC-CP (TH-J) TO TH-OUT-CP (TH-J)
    END-PERFORM.

*> ---- membership: load the tokenizer, query the three class tables ---
*> and the eight contraction tables for TH-INM-CP. TK-OUTM-* share the
*> output record area with TH-OUT-REC, so MAIN's WRITE TH-OUT-REC emits
*> the bytes populated here. On a load failure the run fails loudly.
DO-MEMBERSHIP.
    MOVE LOW-VALUES TO HC-PATHBUF
    STRING FUNCTION TRIM (TH-TOK-PATH) DELIMITED BY SIZE
           INTO HC-PATHBUF
    END-STRING
    SET HC-PATH-PTR TO ADDRESS OF HC-PATHBUF
    CALL "TK-LOAD" USING HC-PATH-PTR HC-LOAD-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "tokenizer-harness: TK-LOAD failed rc=" RETURN-CODE
                " " FUNCTION TRIM (HC-LD-CHECK)
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    MOVE TH-INM-CP TO HC-MEM-CP
    CALL "TK-IS-LETTER" USING HC-MEM-CP HC-MEM-RESULT
    END-CALL
    MOVE HC-MEM-RESULT TO TH-OUTM-LETTER
    CALL "TK-IS-NUMBER" USING HC-MEM-CP HC-MEM-RESULT
    END-CALL
    MOVE HC-MEM-RESULT TO TH-OUTM-NUMBER
    CALL "TK-IS-SPACE" USING HC-MEM-CP HC-MEM-RESULT
    END-CALL
    MOVE HC-MEM-RESULT TO TH-OUTM-SPACE
    *> The eight contraction sections are class indices 4..11.
    PERFORM VARYING TH-J FROM 1 BY 1 UNTIL TH-J > 8
        COMPUTE HC-MEM-SEC = TH-J + 3
        CALL "TK-IN-CONTR" USING HC-MEM-SEC HC-MEM-CP HC-MEM-RESULT
        END-CALL
        MOVE HC-MEM-RESULT TO TH-OUTM-CONTR (TH-J)
    END-PERFORM
    CALL "TK-UNLOAD" END-CALL.

*> ---- merge: load the tokenizer, look up the (left, right) pair in the
*> Merge_Table, write present/rank/result. TH-OUTR-* share the output
*> record area with TH-OUT-REC, so MAIN's WRITE emits the bytes set here.
*> On a load failure the run fails loudly, as `membership` does.
DO-MERGE.
    MOVE LOW-VALUES TO HC-PATHBUF
    STRING FUNCTION TRIM (TH-TOK-PATH) DELIMITED BY SIZE
           INTO HC-PATHBUF
    END-STRING
    SET HC-PATH-PTR TO ADDRESS OF HC-PATHBUF
    CALL "TK-LOAD" USING HC-PATH-PTR HC-LOAD-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "tokenizer-harness: TK-LOAD failed rc=" RETURN-CODE
                " " FUNCTION TRIM (HC-LD-CHECK)
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    MOVE TH-INR-LEFT  TO HC-MRG-LEFT
    MOVE TH-INR-RIGHT TO HC-MRG-RIGHT
    CALL "TK-FIND-MERGE" USING HC-MRG-LEFT HC-MRG-RIGHT
                               HC-MRG-PRESENT HC-MRG-RANK HC-MRG-RESULT
    END-CALL
    MOVE HC-MRG-PRESENT TO TH-OUTR-PRESENT
    MOVE HC-MRG-RANK    TO TH-OUTR-RANK
    MOVE HC-MRG-RESULT  TO TH-OUTR-RESULT
    CALL "TK-UNLOAD" END-CALL.

*> ---- pretokens: load the tokenizer, split the input bytes into
*> pretokens, write the pretoken count in TH-OUT-COUNT and each pretoken's
*> 0-based exclusive byte end in TH-OUT-CP(1..count). TH-OUT-STATUS is the
*> Result_Code (TK-OK or TK-ERR-BAD-UTF8) and TH-OUT-OFFSET the bad-UTF-8
*> offset, else -1. On a load failure the run fails loudly, as the other
*> table-reading modes do.
DO-PRETOKENS.
    MOVE LOW-VALUES TO HC-PATHBUF
    STRING FUNCTION TRIM (TH-TOK-PATH) DELIMITED BY SIZE
           INTO HC-PATHBUF
    END-STRING
    SET HC-PATH-PTR TO ADDRESS OF HC-PATHBUF
    CALL "TK-LOAD" USING HC-PATH-PTR HC-LOAD-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        DISPLAY "tokenizer-harness: TK-LOAD failed rc=" RETURN-CODE
                " " FUNCTION TRIM (HC-LD-CHECK)
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    MOVE TH-IN-LEN TO HC-IN-LEN
    IF HC-IN-LEN < 0
        MOVE 0 TO HC-IN-LEN
    END-IF
    IF HC-IN-LEN > 4096
        MOVE 4096 TO HC-IN-LEN
    END-IF
    MOVE TH-IN-BYTES TO HC-IN
    CALL "TK-PRETOKENS" USING HC-IN HC-IN-LEN HC-PT-OUT HC-PT-COUNT HC-DIAG
    END-CALL
    MOVE RETURN-CODE TO TH-OUT-STATUS
    MOVE HC-OFFSET   TO TH-OUT-OFFSET
    MOVE HC-PT-COUNT TO TH-OUT-COUNT
    PERFORM VARYING TH-J FROM 1 BY 1 UNTIL TH-J > HC-PT-COUNT
        MOVE HC-PT-END (TH-J) TO TH-OUT-CP (TH-J)
    END-PERFORM
    CALL "TK-UNLOAD" END-CALL.
