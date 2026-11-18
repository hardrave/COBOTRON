*> tests/cobol/test-chat-sys.cob -> build/test-chat-sys
*> The M6 TK-CHAT-SYS parity test (Property 8, Requirements 4.3, 4.4). It
*> TK-LOADs the committed models/cobotron/tokenizer.bin once, then on the
*> acceptance question "What is the capital of Poland?":
*>
*>   1. TK-CHAT (the pinned default Llama system message) -> id list A.
*>   2. TK-CHAT-SYS fed the SAME default system message text S
*>      ("Cutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024")
*>      -> id list B.
*>
*> and asserts:
*>   - A and B are equal id for id (Property 8: TK-CHAT-SYS with the default
*>     system text reproduces the TK-CHAT framing exactly), and
*>   - A is still the 42 committed Acceptance_Fixture prompt_ids
*>     (acceptance-ids.cpy), so the additive entry left TK-CHAT unchanged.
*>
*> On every check passing it prints "CHAT-SYS TESTS: all passed" and exits
*> 0; any mismatch names the fault and exits non-zero. Loading the real
*> file plus two short chat assemblies runs in a couple of seconds, under
*> the per-task minute.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - MOVE 0 TO RETURN-CODE before the passing STOP RUN keeps the process
*>    exit status 0 (STOP RUN uses RETURN-CODE as the exit status); a
*>    failing run STOP RUNs with RETURN-CODE 1 and omits the success line.
*>  - The 42 acceptance ids and the question come from acceptance-ids.cpy,
*>    COPYd into WORKING-STORAGE as a VALUE table (an 05 FILLER init block
*>    REDEFINEd as a subscriptable OCCURS table), so no JSON reader is
*>    needed in COBOL.
*>  - These caller-side argument records are declared here in
*>    WORKING-STORAGE (not COPYd from tokenizer.cpy, whose matching records
*>    sit in its LINKAGE SECTION as the runtime entries' parameters): a
*>    caller must own real storage to pass BY REFERENCE.
*>  - TK-CHAT-SYS takes two extra arguments (the system text and its
*>    length) ahead of the id buffer, bound by position, so the driver
*>    passes CS-SYS CS-SYS-LEN between the question and the id records.
*>  - A NUL-terminated path for TK-LOAD is built by MOVE LOW-VALUES then
*>    STRING ... INTO, leaving the bytes after the path as NUL, and its
*>    ADDRESS is handed to TK-LOAD.
*>  - X"0A" is a hexadecimal literal for the LF byte inside the default
*>    system text, which cannot sit inside a quoted literal.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-CHAT-SYS.

ENVIRONMENT DIVISION.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter and scratch ------------------------------------
01 CS-FAILS            BINARY-LONG VALUE 0.
01 CS-J                BINARY-LONG.   *> id index
01 CS-RC               BINARY-LONG.   *> captured Result_Code
01 CS-SP               BINARY-LONG.   *> STRING WITH POINTER cursor (1-based)
01 CS-PATHBUF          PIC X(256).    *> NUL-terminated tokenizer path
01 CS-PATH-PTR         USAGE POINTER.

*> ---- the committed acceptance question and 42 prompt ids ------------
   COPY "acceptance-ids.cpy".

*> ---- caller-side argument records (mirror the tokenizer.cpy layouts) -
01 CS-DIAG.
   05 CS-DIAG-CHECK    PIC X(20).
   05 CS-DIAG-SECTION  PIC X(20).
   05 CS-DIAG-INDEX    BINARY-LONG.

*> The shared question buffer, passed to both entries.
01 CS-Q                PIC X(1048576).
01 CS-Q-LEN            BINARY-LONG.

*> TK-CHAT output (id list A).
01 CS-CHAT-IDS.
   05 CS-CHAT-ID       BINARY-LONG OCCURS 2048.
01 CS-CHAT-CAP         BINARY-LONG.
01 CS-CHAT-COUNT       BINARY-LONG.
01 CS-CHAT-DIAG.
   05 CS-CHAT-REQUIRED BINARY-LONG.
   05 CS-CHAT-BUDGET   BINARY-LONG.

*> TK-CHAT-SYS extra inputs (the system text S) and output (id list B).
01 CS-SYS              PIC X(1048576).
01 CS-SYS-LEN          BINARY-LONG.
01 CS-SYS-IDS.
   05 CS-SYS-ID        BINARY-LONG OCCURS 2048.
01 CS-SYS-CAP          BINARY-LONG.
01 CS-SYS-COUNT        BINARY-LONG.
01 CS-SYS-DIAG.
   05 CS-SYS-REQUIRED  BINARY-LONG.
   05 CS-SYS-BUDGET    BINARY-LONG.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO CS-FAILS
    PERFORM LOAD-TOKENIZER
    IF CS-RC NOT = 0
        ADD 1 TO CS-FAILS
        IF CS-RC = 2
            DISPLAY "MISMATCH load: TK-LOAD refused tokenizer.bin, check '"
                    FUNCTION TRIM (CS-DIAG-CHECK) "'"
        ELSE
            DISPLAY "MISMATCH load: TK-LOAD failed with rc " CS-RC
        END-IF
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF

    *> Build the default system text S into CS-SYS (the exact S TK-CHAT
    *> uses internally), then run both entries on the acceptance question.
    PERFORM BUILD-DEFAULT-SYSTEM
    MOVE TK-ACC-TEXT TO CS-Q
    MOVE TK-ACC-TEXT-LEN TO CS-Q-LEN
    PERFORM RUN-TK-CHAT
    PERFORM RUN-TK-CHAT-SYS

    *> Checks: parity between A and B, then A == the 42 acceptance ids.
    IF CS-FAILS = 0
        PERFORM CHECK-PARITY
        PERFORM CHECK-ACCEPTANCE
    END-IF

    CALL "TK-UNLOAD" END-CALL
    IF CS-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "CHAT-SYS TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- load the committed tokenizer.bin ------------------------------
LOAD-TOKENIZER.
    MOVE LOW-VALUES TO CS-PATHBUF
    STRING "models/cobotron/tokenizer.bin" DELIMITED BY SIZE
           INTO CS-PATHBUF
    END-STRING
    SET CS-PATH-PTR TO ADDRESS OF CS-PATHBUF
    CALL "TK-LOAD" USING CS-PATH-PTR CS-DIAG
    END-CALL
    MOVE RETURN-CODE TO CS-RC.

*> ---- the default Llama system message text S (no "\n\n" wrapping) ---
BUILD-DEFAULT-SYSTEM.
    MOVE 1 TO CS-SP
    STRING
        "Cutting Knowledge Date: December 2023" DELIMITED BY SIZE
        X"0A" DELIMITED BY SIZE
        "Today Date: 26 Jul 2024" DELIMITED BY SIZE
      INTO CS-SYS WITH POINTER CS-SP
    END-STRING
    COMPUTE CS-SYS-LEN = CS-SP - 1.

*> ---- TK-CHAT on the acceptance question (id list A) ----------------
RUN-TK-CHAT.
    MOVE 2048 TO CS-CHAT-CAP
    MOVE 0 TO CS-CHAT-COUNT
    CALL "TK-CHAT" USING CS-Q CS-Q-LEN CS-CHAT-IDS
                         CS-CHAT-CAP CS-CHAT-COUNT CS-CHAT-DIAG
    END-CALL
    MOVE RETURN-CODE TO CS-RC
    IF CS-RC NOT = 0
        ADD 1 TO CS-FAILS
        DISPLAY "MISMATCH TK-CHAT: rc " CS-RC
                " required " CS-CHAT-REQUIRED " budget " CS-CHAT-BUDGET
    END-IF.

*> ---- TK-CHAT-SYS with the default S (id list B) --------------------
RUN-TK-CHAT-SYS.
    MOVE 2048 TO CS-SYS-CAP
    MOVE 0 TO CS-SYS-COUNT
    CALL "TK-CHAT-SYS" USING CS-Q CS-Q-LEN CS-SYS CS-SYS-LEN
                             CS-SYS-IDS CS-SYS-CAP CS-SYS-COUNT
                             CS-SYS-DIAG
    END-CALL
    MOVE RETURN-CODE TO CS-RC
    IF CS-RC NOT = 0
        ADD 1 TO CS-FAILS
        DISPLAY "MISMATCH TK-CHAT-SYS: rc " CS-RC
                " required " CS-SYS-REQUIRED " budget " CS-SYS-BUDGET
    END-IF.

*> ---- Check 1: A and B are equal id for id (Property 8) -------------
CHECK-PARITY.
    IF CS-CHAT-COUNT NOT = CS-SYS-COUNT
        ADD 1 TO CS-FAILS
        DISPLAY "MISMATCH parity count: TK-CHAT " CS-CHAT-COUNT
                " TK-CHAT-SYS " CS-SYS-COUNT
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING CS-J FROM 1 BY 1 UNTIL CS-J > CS-CHAT-COUNT
        IF CS-CHAT-ID (CS-J) NOT = CS-SYS-ID (CS-J)
            ADD 1 TO CS-FAILS
            DISPLAY "MISMATCH parity pos " CS-J
                    ": TK-CHAT " CS-CHAT-ID (CS-J)
                    " TK-CHAT-SYS " CS-SYS-ID (CS-J)
            EXIT PERFORM
        END-IF
    END-PERFORM.

*> ---- Check 2: TK-CHAT still yields the 42 acceptance ids -----------
CHECK-ACCEPTANCE.
    IF CS-CHAT-COUNT NOT = 42
        ADD 1 TO CS-FAILS
        DISPLAY "MISMATCH acceptance: TK-CHAT produced " CS-CHAT-COUNT
                " ids, expected 42"
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING CS-J FROM 1 BY 1 UNTIL CS-J > 42
        IF CS-CHAT-ID (CS-J) NOT = TK-ACC-ID (CS-J)
            ADD 1 TO CS-FAILS
            DISPLAY "MISMATCH acceptance pos " CS-J
                    ": produced " CS-CHAT-ID (CS-J)
                    " expected " TK-ACC-ID (CS-J)
            EXIT PERFORM
        END-IF
    END-PERFORM.
