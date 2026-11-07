*> tests/cobol/test-tokenizer.cob -> build/test-tokenizer
*> The M4 Tokenizer_Test gate driver. It TK-LOADs the committed
*> models/cobotron/tokenizer.bin once, then runs four checks over the
*> generated fixture copybooks (no JSON parsing in COBOL):
*>
*>   1. Encode parity + round trip (R12.1): for every fixture case whose
*>      text holds no Special_Token literal (TK-FX-HAS-SPECIAL = "N"),
*>      TK-ENCODE the text and check the ids equal the case's expected ids,
*>      then TK-DECODE those produced ids and check the bytes equal the
*>      input text byte for byte. The two special-tokens cases are skipped
*>      here: their committed ids were built with special splitting ON (so
*>      they hold special ids), while TK-ENCODE never emits a special id
*>      (R7), so the committed ids are not the encoder's output for them --
*>      the Python Parity_Test compares those two against the reference
*>      with special splitting disabled instead.
*>   2. Decode of expected ids (R12.2): for all 24 cases, TK-DECODE the
*>      case's expected ids directly and check the bytes equal the case
*>      text. This works for the special-tokens cases too, because decoding
*>      a special id yields its literal, and the committed ids were built
*>      to reproduce the text.
*>   3. Special-id decode (R8.5): TK-DECODE each of <|begin_of_text|>
*>      (128000), <|end_of_text|> (128001), <|start_header_id|> (128006),
*>      <|end_header_id|> (128007) and <|eot_id|> (128009) and check its
*>      literal UTF-8 text.
*>   4. Acceptance prompt (R13.1-R13.3): TK-CHAT on the question
*>      "What is the capital of Poland?" and compare to the 42 prompt_ids
*>      of the Acceptance_Fixture, reporting the first differing position
*>      with the expected and produced id on a mismatch. The COBOL driver
*>      does no hashing (the tokenizer.json SHA-256 tie is the Python
*>      acceptance test's job, task 8.3).
*>
*> Each failing case prints one diagnostic line; the success line
*> "TOKENIZER TESTS: all passed" and a zero exit status appear only when
*> every case passed (R15.6). Loading the real file plus 24 short encodes
*> and one chat assembly runs in a few seconds, under the per-task minute.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - MOVE 0 TO RETURN-CODE before the passing STOP RUN keeps the process
*>    exit status 0 (STOP RUN uses RETURN-CODE as the exit status); a
*>    failing run STOP RUNs with RETURN-CODE 1 and omits the success line.
*>  - The two fixture copybooks are COPYd into WORKING-STORAGE and give the
*>    case text/ids and the 42 acceptance ids as VALUE tables, so no JSON
*>    reader is needed in COBOL; each is an 05 FILLER init block REDEFINEd
*>    as a subscriptable OCCURS table (the M3 canonical-order.cpy idiom).
*>  - These caller-side argument records are declared here in
*>    WORKING-STORAGE (not COPYd from tokenizer.cpy, whose matching records
*>    sit in its LINKAGE SECTION as the runtime entries' parameters): a
*>    caller must own real storage to pass BY REFERENCE, the same split the
*>    M3 Weight_Loader uses between its callers and its inline LINKAGE.
*>  - A NUL-terminated path for TK-LOAD is built by MOVE LOW-VALUES then
*>    STRING ... INTO, leaving the bytes after the path as NUL, and its
*>    ADDRESS is handed to TK-LOAD (which forwards it to PF-MAP-FILE/open).
*>  - Byte strings are compared with reference modification over a single
*>    agreed length, ITEM-A(1:N) = ITEM-B(1:N), after checking the two
*>    lengths match; two different-length PIC X items are never compared
*>    directly (COBOL space-pads the shorter, which would mask a defect).
*>  - MOVE RETURN-CODE TO a scratch item immediately after each CALL
*>    captures the Result_Code before any later statement overwrites it.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-TOKENIZER.

ENVIRONMENT DIVISION.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 TT-FAILS            BINARY-LONG VALUE 0.

*> ---- scratch --------------------------------------------------------
01 TT-C                BINARY-LONG.   *> case index 1..24
01 TT-J                BINARY-LONG.   *> id index within a case
01 TT-RC               BINARY-LONG.   *> captured Result_Code
01 TT-PATHBUF          PIC X(256).    *> NUL-terminated tokenizer path
01 TT-PATH-PTR         USAGE POINTER.

*> ---- the committed fixture tables (generated copybooks) -------------
   COPY "tokenizer-fixture.cpy".
   COPY "acceptance-ids.cpy".

*> ---- the five Special_Token literal-decode cases (R8.5) -------------
*> Each entry pairs a Special_Token id with its literal UTF-8 text and
*> the text's byte length; the group is REDEFINEd as a subscriptable
*> OCCURS table. No SYNC, so the 20 + 4 + 4 = 28-byte entry layout packs
*> exactly and the REDEFINES lines up.
01 TT-SP-INIT.
   05 FILLER.
      10 FILLER PIC X(20) VALUE "<|begin_of_text|>".
      10 FILLER BINARY-LONG VALUE 128000.
      10 FILLER BINARY-LONG VALUE 17.
   05 FILLER.
      10 FILLER PIC X(20) VALUE "<|end_of_text|>".
      10 FILLER BINARY-LONG VALUE 128001.
      10 FILLER BINARY-LONG VALUE 15.
   05 FILLER.
      10 FILLER PIC X(20) VALUE "<|start_header_id|>".
      10 FILLER BINARY-LONG VALUE 128006.
      10 FILLER BINARY-LONG VALUE 19.
   05 FILLER.
      10 FILLER PIC X(20) VALUE "<|end_header_id|>".
      10 FILLER BINARY-LONG VALUE 128007.
      10 FILLER BINARY-LONG VALUE 17.
   05 FILLER.
      10 FILLER PIC X(20) VALUE "<|eot_id|>".
      10 FILLER BINARY-LONG VALUE 128009.
      10 FILLER BINARY-LONG VALUE 10.
01 TT-SP REDEFINES TT-SP-INIT.
   05 TT-SP-ENTRY OCCURS 5 TIMES.
      10 TT-SP-LIT   PIC X(20).
      10 TT-SP-ID    BINARY-LONG.
      10 TT-SP-LEN   BINARY-LONG.
01 TT-SP-I             BINARY-LONG.

*> ---- caller-side argument records (mirror the tokenizer.cpy layouts) -
01 TT-DIAG.
   05 TT-DIAG-CHECK    PIC X(20).
   05 TT-DIAG-SECTION  PIC X(20).
   05 TT-DIAG-INDEX    BINARY-LONG.

01 TT-ENC-IN           PIC X(1048576).
01 TT-ENC-IN-LEN       BINARY-LONG.
01 TT-ENC-IDS.
   05 TT-ENC-ID        BINARY-LONG OCCURS 2048.
01 TT-ENC-CAP          BINARY-LONG.
01 TT-ENC-COUNT        BINARY-LONG.
01 TT-ENC-DIAG.
   05 TT-ENC-OFFSET    BINARY-LONG.

01 TT-DEC-IDS.
   05 TT-DEC-ID        BINARY-LONG OCCURS 2048.
01 TT-DEC-COUNT        BINARY-LONG.
01 TT-DEC-OUT          PIC X(65536).
01 TT-DEC-CAP          BINARY-LONG.
01 TT-DEC-LEN          BINARY-LONG.
01 TT-DEC-DIAG.
   05 TT-DEC-BAD-ID    BINARY-LONG.

01 TT-CHAT-Q           PIC X(1048576).
01 TT-CHAT-Q-LEN       BINARY-LONG.
01 TT-CHAT-IDS.
   05 TT-CHAT-ID       BINARY-LONG OCCURS 2048.
01 TT-CHAT-CAP         BINARY-LONG.
01 TT-CHAT-COUNT       BINARY-LONG.
01 TT-CHAT-DIAG.
   05 TT-CHAT-REQUIRED BINARY-LONG.
   05 TT-CHAT-BUDGET   BINARY-LONG.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TT-FAILS
    PERFORM LOAD-TOKENIZER
    IF TT-RC NOT = 0
        ADD 1 TO TT-FAILS
        IF TT-RC = 2
            DISPLAY "MISMATCH load: TK-LOAD refused tokenizer.bin, check '"
                    FUNCTION TRIM (TT-DIAG-CHECK) "'"
        ELSE
            DISPLAY "MISMATCH load: TK-LOAD failed with rc " TT-RC
        END-IF
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    PERFORM ENCODE-AND-ROUNDTRIP-CASES
    PERFORM DECODE-EXPECTED-CASES
    PERFORM SPECIAL-ID-DECODE-CASES
    PERFORM ACCEPTANCE-PROMPT
    CALL "TK-UNLOAD" END-CALL
    IF TT-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "TOKENIZER TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- load the committed tokenizer.bin ------------------------------
LOAD-TOKENIZER.
    MOVE LOW-VALUES TO TT-PATHBUF
    STRING "models/cobotron/tokenizer.bin" DELIMITED BY SIZE
           INTO TT-PATHBUF
    END-STRING
    SET TT-PATH-PTR TO ADDRESS OF TT-PATHBUF
    CALL "TK-LOAD" USING TT-PATH-PTR TT-DIAG
    END-CALL
    MOVE RETURN-CODE TO TT-RC.

*> ---- Check 1: encode parity + decode round trip (R12.1) ------------
*> Non-special cases only: encode the text, check ids equal the fixture
*> ids, then decode those ids and check the bytes equal the text.
ENCODE-AND-ROUNDTRIP-CASES.
    PERFORM VARYING TT-C FROM 1 BY 1 UNTIL TT-C > TK-FX-COUNT
        IF TK-FX-HAS-SPECIAL (TT-C) = "N"
            PERFORM ONE-ENCODE-ROUNDTRIP
        END-IF
    END-PERFORM.

ONE-ENCODE-ROUNDTRIP.
    *> Encode the case text.
    MOVE TK-FX-TEXT (TT-C) TO TT-ENC-IN
    MOVE TK-FX-TEXT-LEN (TT-C) TO TT-ENC-IN-LEN
    MOVE 2048 TO TT-ENC-CAP
    CALL "TK-ENCODE" USING TT-ENC-IN TT-ENC-IN-LEN TT-ENC-IDS
                           TT-ENC-CAP TT-ENC-COUNT TT-ENC-DIAG
    END-CALL
    MOVE RETURN-CODE TO TT-RC
    IF TT-RC NOT = 0
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH encode case " TT-C
                ": TK-ENCODE rc " TT-RC " offset " TT-ENC-OFFSET
        EXIT PARAGRAPH
    END-IF
    IF TT-ENC-COUNT NOT = TK-FX-ID-COUNT (TT-C)
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH encode case " TT-C
                ": id count " TT-ENC-COUNT
                " expected " TK-FX-ID-COUNT (TT-C)
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING TT-J FROM 1 BY 1 UNTIL TT-J > TT-ENC-COUNT
        IF TT-ENC-ID (TT-J) NOT = TK-FX-ID (TT-C, TT-J)
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH encode case " TT-C
                    " pos " TT-J ": id " TT-ENC-ID (TT-J)
                    " expected " TK-FX-ID (TT-C, TT-J)
            EXIT PARAGRAPH
        END-IF
    END-PERFORM
    *> Round trip: decode the just-produced ids, bytes must equal the text.
    MOVE TT-ENC-COUNT TO TT-DEC-COUNT
    PERFORM VARYING TT-J FROM 1 BY 1 UNTIL TT-J > TT-ENC-COUNT
        MOVE TT-ENC-ID (TT-J) TO TT-DEC-ID (TT-J)
    END-PERFORM
    PERFORM RUN-DECODE
    IF TT-RC NOT = 0
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH roundtrip case " TT-C
                ": TK-DECODE rc " TT-RC " bad-id " TT-DEC-BAD-ID
        EXIT PARAGRAPH
    END-IF
    PERFORM CHECK-DECODE-EQUALS-TEXT.

*> ---- Check 2: decode the expected ids directly (R12.2) -------------
*> All 24 cases: decode the committed expected ids and check the decoded
*> bytes equal the case text. Works for special-tokens cases too, because
*> a special id decodes to its literal and the ids were built to rebuild
*> the text.
DECODE-EXPECTED-CASES.
    PERFORM VARYING TT-C FROM 1 BY 1 UNTIL TT-C > TK-FX-COUNT
        MOVE TK-FX-ID-COUNT (TT-C) TO TT-DEC-COUNT
        PERFORM VARYING TT-J FROM 1 BY 1 UNTIL TT-J > TT-DEC-COUNT
            MOVE TK-FX-ID (TT-C, TT-J) TO TT-DEC-ID (TT-J)
        END-PERFORM
        PERFORM RUN-DECODE
        IF TT-RC NOT = 0
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH decode-expected case " TT-C
                    ": TK-DECODE rc " TT-RC " bad-id " TT-DEC-BAD-ID
        ELSE
            PERFORM CHECK-DECODE-EQUALS-TEXT
        END-IF
    END-PERFORM.

*> ---- Check 3: special-id literal decode (R8.5) ---------------------
SPECIAL-ID-DECODE-CASES.
    PERFORM VARYING TT-SP-I FROM 1 BY 1 UNTIL TT-SP-I > 5
        MOVE 1 TO TT-DEC-COUNT
        MOVE TT-SP-ID (TT-SP-I) TO TT-DEC-ID (1)
        PERFORM RUN-DECODE
        IF TT-RC NOT = 0
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH special id " TT-SP-ID (TT-SP-I)
                    ": TK-DECODE rc " TT-RC " bad-id " TT-DEC-BAD-ID
        ELSE
            IF TT-DEC-LEN NOT = TT-SP-LEN (TT-SP-I)
                ADD 1 TO TT-FAILS
                DISPLAY "MISMATCH special id " TT-SP-ID (TT-SP-I)
                        ": decoded " TT-DEC-LEN " bytes, expected "
                        TT-SP-LEN (TT-SP-I) " ('"
                        FUNCTION TRIM (TT-SP-LIT (TT-SP-I)) "')"
            ELSE
                IF TT-DEC-OUT (1:TT-DEC-LEN)
                   NOT = TT-SP-LIT (TT-SP-I) (1:TT-DEC-LEN)
                    ADD 1 TO TT-FAILS
                    DISPLAY "MISMATCH special id " TT-SP-ID (TT-SP-I)
                            ": decoded text != '"
                            FUNCTION TRIM (TT-SP-LIT (TT-SP-I)) "'"
                END-IF
            END-IF
        END-IF
    END-PERFORM.

*> ---- Check 4: the acceptance prompt (R13.1-R13.3) ------------------
ACCEPTANCE-PROMPT.
    MOVE TK-ACC-TEXT TO TT-CHAT-Q
    MOVE TK-ACC-TEXT-LEN TO TT-CHAT-Q-LEN
    MOVE 2048 TO TT-CHAT-CAP
    CALL "TK-CHAT" USING TT-CHAT-Q TT-CHAT-Q-LEN TT-CHAT-IDS
                         TT-CHAT-CAP TT-CHAT-COUNT TT-CHAT-DIAG
    END-CALL
    MOVE RETURN-CODE TO TT-RC
    IF TT-RC NOT = 0
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH acceptance: TK-CHAT rc " TT-RC
                " required " TT-CHAT-REQUIRED " budget " TT-CHAT-BUDGET
        EXIT PARAGRAPH
    END-IF
    IF TT-CHAT-COUNT NOT = 42
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH acceptance: produced " TT-CHAT-COUNT
                " ids, expected 42"
    END-IF
    *> Report the first differing position over the ids both lists share.
    PERFORM VARYING TT-J FROM 1 BY 1
            UNTIL TT-J > TT-CHAT-COUNT OR TT-J > 42
        IF TT-CHAT-ID (TT-J) NOT = TK-ACC-ID (TT-J)
            ADD 1 TO TT-FAILS
            DISPLAY "MISMATCH acceptance pos " TT-J
                    ": produced " TT-CHAT-ID (TT-J)
                    " expected " TK-ACC-ID (TT-J)
            EXIT PERFORM
        END-IF
    END-PERFORM.

*> ---- helpers (after all paragraphs the entries are PERFORMed from) --
*> Run TK-DECODE over TT-DEC-IDS(1:TT-DEC-COUNT) into TT-DEC-OUT, capturing
*> the Result_Code in TT-RC and the decoded length in TT-DEC-LEN.
RUN-DECODE.
    MOVE 65536 TO TT-DEC-CAP
    CALL "TK-DECODE" USING TT-DEC-IDS TT-DEC-COUNT TT-DEC-OUT
                           TT-DEC-CAP TT-DEC-LEN TT-DEC-DIAG
    END-CALL
    MOVE RETURN-CODE TO TT-RC.

*> Compare the decoded bytes (TT-DEC-OUT, TT-DEC-LEN) to the current
*> case's text bytes (TK-FX-TEXT(TT-C), TK-FX-TEXT-LEN(TT-C)): lengths
*> first, then a byte-for-byte reference-modification compare at the
*> agreed length. A failure adds one and prints the case and both lengths.
CHECK-DECODE-EQUALS-TEXT.
    IF TT-DEC-LEN NOT = TK-FX-TEXT-LEN (TT-C)
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH decode case " TT-C ": decoded " TT-DEC-LEN
                " bytes, expected " TK-FX-TEXT-LEN (TT-C)
        EXIT PARAGRAPH
    END-IF
    IF TT-DEC-OUT (1:TT-DEC-LEN)
       NOT = TK-FX-TEXT (TT-C) (1:TT-DEC-LEN)
        ADD 1 TO TT-FAILS
        DISPLAY "MISMATCH decode case " TT-C
                ": decoded bytes differ from the case text"
    END-IF.
