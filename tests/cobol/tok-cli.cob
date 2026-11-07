*> tests/cobol/tok-cli.cob -> build/tok-cli
*> The file-based tokenizer CLI the Python parity / refusal tests drive.
*> Subcommands (paths in argv, so arbitrary bytes survive argv limits):
*>   tok-cli check  <tokenizer.bin>
*>       TK-LOAD only; print "OK" on a passing load, or "FORMAT <check>"
*>       (the first failing Validation_Check) / "IO" on failure, and exit
*>       non-zero. Fully working here.
*>   tok-cli encode <tokenizer.bin> <in-bytes> <out-ids>
*>       read raw input bytes, TK-ENCODE, write the ids as little-endian
*>       int32 (one BINARY-LONG per id; np.fromfile(dtype="<i4") reads them).
*>   tok-cli decode <tokenizer.bin> <in-ids> <out-bytes>
*>       read int32 ids, TK-DECODE, write the raw decoded bytes.
*>   tok-cli chat   <tokenizer.bin> <in-question> <out-ids>
*>       read the question bytes, TK-CHAT, write the prompt ids as int32.
*> encode/decode/chat are wired to the entries; their output follows the
*> TOKENIZER-ENCODE/-DECODE/-CHAT stubs until those bodies land in later
*> tasks. The CLI TK-UNLOADs before exit and MOVEs 0 TO RETURN-CODE before
*> a successful STOP RUN. It CALLs only TOKENIZER-* entry names (uppercase
*> program-ids the FFI_Audit permits), never a library symbol.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - Argv is read with ACCEPT ... FROM ARGUMENT-NUMBER (the count) and,
*>    after DISPLAY n UPON ARGUMENT-NUMBER, ACCEPT ... FROM ARGUMENT-VALUE
*>    (the n-th argument); this is GnuCOBOL's command-line access.
*>  - A NUL-terminated path for TK-LOAD is built by MOVE LOW-VALUES then
*>    STRING ... INTO, leaving the bytes after the path as NUL, and its
*>    ADDRESS is handed to TK-LOAD (which forwards it to PF-MAP-FILE/open).
*>  - The id files are binary record-sequential with a 4-byte BINARY-LONG
*>    record, so each WRITE emits one native little-endian int32 with no
*>    separator; the byte files use a 1-byte record read/written one byte
*>    at a time, giving exact raw bytes with no newline translation.
*>  - These caller-side argument records are declared here in
*>    WORKING-STORAGE (not COPYd from tokenizer.cpy, whose matching records
*>    sit in the LINKAGE SECTION as the runtime entries' parameters): a
*>    caller must own real storage to pass BY REFERENCE, the same split the
*>    M3 Weight_Loader uses between its callers and its inline LINKAGE.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's exit
*>    status 0 (STOP RUN uses RETURN-CODE as the process exit status).
IDENTIFICATION DIVISION.
PROGRAM-ID. TOK-CLI.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
*> Byte input (encode / chat), one byte per record.
    SELECT RAWIN-FILE ASSIGN TO CLI-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS CLI-FS.
*> Id input (decode), one int32 per record.
    SELECT IDIN-FILE ASSIGN TO CLI-IN-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS CLI-FS.
*> Byte output (decode), one byte per record.
    SELECT RAWOUT-FILE ASSIGN TO CLI-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS CLI-FS.
*> Id output (encode / chat), one int32 per record.
    SELECT IDOUT-FILE ASSIGN TO CLI-OUT-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS CLI-FS.

DATA DIVISION.
FILE SECTION.
FD RAWIN-FILE
   RECORD CONTAINS 1 CHARACTERS.
01 RAWIN-REC            PIC X.
FD IDIN-FILE
   RECORD CONTAINS 4 CHARACTERS.
01 IDIN-REC             BINARY-LONG.
FD RAWOUT-FILE
   RECORD CONTAINS 1 CHARACTERS.
01 RAWOUT-REC           PIC X.
FD IDOUT-FILE
   RECORD CONTAINS 4 CHARACTERS.
01 IDOUT-REC            BINARY-LONG.

WORKING-STORAGE SECTION.
*> ---- command line and control -------------------------------------
01 CLI-ARGC             BINARY-LONG.
01 CLI-CMD              PIC X(16).
01 CLI-TOK-PATH         PIC X(4096).
01 CLI-IN-PATH          PIC X(4096).
01 CLI-OUT-PATH         PIC X(4096).
01 CLI-PATHBUF          PIC X(4097).   *> NUL-terminated tokenizer path
01 CLI-PATH-PTR         USAGE POINTER.
01 CLI-RC               BINARY-LONG.
01 CLI-EXIT             BINARY-LONG VALUE 0.
01 CLI-EOF              PIC X VALUE "N".
01 CLI-I                BINARY-LONG.
01 CLI-FS               PIC XX.

*> ---- caller-side argument records (mirror the copybook layouts) ----
01 CLI-DIAG.
   05 CLI-DIAG-CHECK    PIC X(20).
   05 CLI-DIAG-SECTION  PIC X(20).
   05 CLI-DIAG-INDEX    BINARY-LONG.

01 CLI-ENC-IN           PIC X(1048576).
01 CLI-ENC-IN-LEN       BINARY-LONG.
01 CLI-ENC-IDS.
   05 CLI-ENC-ID        BINARY-LONG OCCURS 2048.
01 CLI-ENC-CAP          BINARY-LONG.
01 CLI-ENC-COUNT        BINARY-LONG.
01 CLI-ENC-DIAG.
   05 CLI-ENC-OFFSET    BINARY-LONG.

01 CLI-DEC-IDS.
   05 CLI-DEC-ID        BINARY-LONG OCCURS 2048.
01 CLI-DEC-COUNT        BINARY-LONG.
01 CLI-DEC-OUT          PIC X(65536).
01 CLI-DEC-CAP          BINARY-LONG.
01 CLI-DEC-LEN          BINARY-LONG.
01 CLI-DEC-DIAG.
   05 CLI-DEC-BAD-ID    BINARY-LONG.

01 CLI-CHAT-Q           PIC X(1048576).
01 CLI-CHAT-Q-LEN       BINARY-LONG.
01 CLI-CHAT-IDS.
   05 CLI-CHAT-ID       BINARY-LONG OCCURS 2048.
01 CLI-CHAT-CAP         BINARY-LONG.
01 CLI-CHAT-COUNT       BINARY-LONG.
01 CLI-CHAT-DIAG.
   05 CLI-CHAT-REQUIRED BINARY-LONG.
   05 CLI-CHAT-BUDGET   BINARY-LONG.

PROCEDURE DIVISION.
MAIN.
    ACCEPT CLI-ARGC FROM ARGUMENT-NUMBER
    IF CLI-ARGC < 1
        DISPLAY
          "usage: tok-cli <check|encode|decode|chat> ..." UPON SYSERR
        MOVE 2 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY 1 UPON ARGUMENT-NUMBER
    ACCEPT CLI-CMD FROM ARGUMENT-VALUE
    EVALUATE CLI-CMD
        WHEN "check"  PERFORM DO-CHECK
        WHEN "encode" PERFORM DO-ENCODE
        WHEN "decode" PERFORM DO-DECODE
        WHEN "chat"   PERFORM DO-CHAT
        WHEN OTHER
            DISPLAY "tok-cli: unknown subcommand '"
                    FUNCTION TRIM (CLI-CMD) "'" UPON SYSERR
            MOVE 2 TO CLI-EXIT
    END-EVALUATE
    MOVE CLI-EXIT TO RETURN-CODE
    STOP RUN.

*> ---- check: TK-LOAD only, report OK / FORMAT <check> / IO ----------
DO-CHECK.
    IF CLI-ARGC < 2
        DISPLAY "usage: tok-cli check <tokenizer.bin>" UPON SYSERR
        MOVE 2 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    DISPLAY 2 UPON ARGUMENT-NUMBER
    ACCEPT CLI-TOK-PATH FROM ARGUMENT-VALUE
    PERFORM LOAD-TOKENIZER
    IF CLI-RC = 0
        DISPLAY "OK"
        MOVE 0 TO CLI-EXIT
    ELSE
        IF CLI-RC = 2
            DISPLAY "FORMAT " FUNCTION TRIM (CLI-DIAG-CHECK)
        ELSE
            DISPLAY "IO"
        END-IF
        MOVE 1 TO CLI-EXIT
    END-IF
    PERFORM UNLOAD-TOKENIZER.

*> ---- encode: bytes in, int32 ids out -------------------------------
DO-ENCODE.
    IF CLI-ARGC < 4
        DISPLAY "usage: tok-cli encode <tokenizer.bin> <in> <out>"
                UPON SYSERR
        MOVE 2 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM ACCEPT-THREE-PATHS
    PERFORM LOAD-TOKENIZER
    IF CLI-RC NOT = 0
        PERFORM REPORT-LOAD-ERR
        MOVE 1 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM READ-BYTES-INTO-ENC
    MOVE 2048 TO CLI-ENC-CAP
    CALL "TK-ENCODE" USING CLI-ENC-IN CLI-ENC-IN-LEN CLI-ENC-IDS
                           CLI-ENC-CAP CLI-ENC-COUNT CLI-ENC-DIAG
    END-CALL
    MOVE RETURN-CODE TO CLI-RC
    IF CLI-RC NOT = 0
        DISPLAY "ERR " CLI-RC " " CLI-ENC-OFFSET UPON SYSERR
        PERFORM UNLOAD-TOKENIZER
        MOVE 1 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM WRITE-ENC-IDS
    PERFORM UNLOAD-TOKENIZER
    MOVE 0 TO CLI-EXIT.

*> ---- decode: int32 ids in, bytes out -------------------------------
DO-DECODE.
    IF CLI-ARGC < 4
        DISPLAY "usage: tok-cli decode <tokenizer.bin> <in> <out>"
                UPON SYSERR
        MOVE 2 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM ACCEPT-THREE-PATHS
    PERFORM LOAD-TOKENIZER
    IF CLI-RC NOT = 0
        PERFORM REPORT-LOAD-ERR
        MOVE 1 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM READ-IDS-INTO-DEC
    MOVE 65536 TO CLI-DEC-CAP
    CALL "TK-DECODE" USING CLI-DEC-IDS CLI-DEC-COUNT CLI-DEC-OUT
                           CLI-DEC-CAP CLI-DEC-LEN CLI-DEC-DIAG
    END-CALL
    MOVE RETURN-CODE TO CLI-RC
    IF CLI-RC NOT = 0
        DISPLAY "ERR " CLI-RC " " CLI-DEC-BAD-ID UPON SYSERR
        PERFORM UNLOAD-TOKENIZER
        MOVE 1 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM WRITE-DEC-BYTES
    PERFORM UNLOAD-TOKENIZER
    MOVE 0 TO CLI-EXIT.

*> ---- chat: question bytes in, int32 prompt ids out -----------------
DO-CHAT.
    IF CLI-ARGC < 4
        DISPLAY "usage: tok-cli chat <tokenizer.bin> <in> <out>"
                UPON SYSERR
        MOVE 2 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM ACCEPT-THREE-PATHS
    PERFORM LOAD-TOKENIZER
    IF CLI-RC NOT = 0
        PERFORM REPORT-LOAD-ERR
        MOVE 1 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM READ-BYTES-INTO-CHAT
    MOVE 2048 TO CLI-CHAT-CAP
    CALL "TK-CHAT" USING CLI-CHAT-Q CLI-CHAT-Q-LEN CLI-CHAT-IDS
                         CLI-CHAT-CAP CLI-CHAT-COUNT CLI-CHAT-DIAG
    END-CALL
    MOVE RETURN-CODE TO CLI-RC
    IF CLI-RC NOT = 0
        DISPLAY "ERR " CLI-RC " " CLI-CHAT-REQUIRED
                " " CLI-CHAT-BUDGET UPON SYSERR
        PERFORM UNLOAD-TOKENIZER
        MOVE 1 TO CLI-EXIT
        EXIT PARAGRAPH
    END-IF
    PERFORM WRITE-CHAT-IDS
    PERFORM UNLOAD-TOKENIZER
    MOVE 0 TO CLI-EXIT.

*> ---- shared helpers ------------------------------------------------
ACCEPT-THREE-PATHS.
    DISPLAY 2 UPON ARGUMENT-NUMBER
    ACCEPT CLI-TOK-PATH FROM ARGUMENT-VALUE
    DISPLAY 3 UPON ARGUMENT-NUMBER
    ACCEPT CLI-IN-PATH FROM ARGUMENT-VALUE
    DISPLAY 4 UPON ARGUMENT-NUMBER
    ACCEPT CLI-OUT-PATH FROM ARGUMENT-VALUE.

LOAD-TOKENIZER.
    MOVE LOW-VALUES TO CLI-PATHBUF
    STRING FUNCTION TRIM (CLI-TOK-PATH) DELIMITED BY SIZE
           INTO CLI-PATHBUF
    END-STRING
    SET CLI-PATH-PTR TO ADDRESS OF CLI-PATHBUF
    CALL "TK-LOAD" USING CLI-PATH-PTR CLI-DIAG
    END-CALL
    MOVE RETURN-CODE TO CLI-RC.

UNLOAD-TOKENIZER.
    CALL "TK-UNLOAD" END-CALL.

REPORT-LOAD-ERR.
    IF CLI-RC = 2
        DISPLAY "ERR FORMAT " FUNCTION TRIM (CLI-DIAG-CHECK) UPON SYSERR
    ELSE
        DISPLAY "ERR IO" UPON SYSERR
    END-IF.

READ-BYTES-INTO-ENC.
    MOVE 0 TO CLI-ENC-IN-LEN
    OPEN INPUT RAWIN-FILE
    MOVE "N" TO CLI-EOF
    PERFORM UNTIL CLI-EOF = "Y"
        READ RAWIN-FILE
            AT END MOVE "Y" TO CLI-EOF
            NOT AT END
                IF CLI-ENC-IN-LEN < 1048576
                    ADD 1 TO CLI-ENC-IN-LEN
                    MOVE RAWIN-REC TO CLI-ENC-IN (CLI-ENC-IN-LEN:1)
                END-IF
        END-READ
    END-PERFORM
    CLOSE RAWIN-FILE.

READ-BYTES-INTO-CHAT.
    MOVE 0 TO CLI-CHAT-Q-LEN
    OPEN INPUT RAWIN-FILE
    MOVE "N" TO CLI-EOF
    PERFORM UNTIL CLI-EOF = "Y"
        READ RAWIN-FILE
            AT END MOVE "Y" TO CLI-EOF
            NOT AT END
                IF CLI-CHAT-Q-LEN < 1048576
                    ADD 1 TO CLI-CHAT-Q-LEN
                    MOVE RAWIN-REC TO CLI-CHAT-Q (CLI-CHAT-Q-LEN:1)
                END-IF
        END-READ
    END-PERFORM
    CLOSE RAWIN-FILE.

READ-IDS-INTO-DEC.
    MOVE 0 TO CLI-DEC-COUNT
    OPEN INPUT IDIN-FILE
    MOVE "N" TO CLI-EOF
    PERFORM UNTIL CLI-EOF = "Y"
        READ IDIN-FILE
            AT END MOVE "Y" TO CLI-EOF
            NOT AT END
                IF CLI-DEC-COUNT < 2048
                    ADD 1 TO CLI-DEC-COUNT
                    MOVE IDIN-REC TO CLI-DEC-ID (CLI-DEC-COUNT)
                END-IF
        END-READ
    END-PERFORM
    CLOSE IDIN-FILE.

WRITE-ENC-IDS.
    OPEN OUTPUT IDOUT-FILE
    PERFORM VARYING CLI-I FROM 1 BY 1 UNTIL CLI-I > CLI-ENC-COUNT
        MOVE CLI-ENC-ID (CLI-I) TO IDOUT-REC
        WRITE IDOUT-REC
    END-PERFORM
    CLOSE IDOUT-FILE.

WRITE-CHAT-IDS.
    OPEN OUTPUT IDOUT-FILE
    PERFORM VARYING CLI-I FROM 1 BY 1 UNTIL CLI-I > CLI-CHAT-COUNT
        MOVE CLI-CHAT-ID (CLI-I) TO IDOUT-REC
        WRITE IDOUT-REC
    END-PERFORM
    CLOSE IDOUT-FILE.

WRITE-DEC-BYTES.
    OPEN OUTPUT RAWOUT-FILE
    PERFORM VARYING CLI-I FROM 1 BY 1 UNTIL CLI-I > CLI-DEC-LEN
        MOVE CLI-DEC-OUT (CLI-I:1) TO RAWOUT-REC
        WRITE RAWOUT-REC
    END-PERFORM
    CLOSE RAWOUT-FILE.
