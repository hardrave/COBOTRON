*> cobol/tokenizer-chat.cob (program-id TOKENIZER-CHAT, prefix TK-)
*> The Llama 3.2 Instruct Chat_Template (Requirements 9, 10). Two entries
*> assemble the prompt id list for one user question: TK-CHAT with the
*> pinned default Llama system message, and TK-CHAT-SYS (added in M6) with
*> a caller-supplied --system message. Both assemble the <|begin_of_text|>
*> id, then the system / user / assistant header blocks, each a
*> <|start_header_id|> id, the role word, a <|end_header_id|> id, the block
*> body and (for system and user) a <|eot_id|> id. Every special id comes
*> from the loaded file's Special_Token table (the TK-SHARED TK-BOS-ID /
*> TK-START-HEADER-ID / TK-END-HEADER-ID / TK-EOT-ID, read at the template's
*> own positions), and every text run -- the role words, the system body,
*> "\n\n" + the question, the assistant opening "\n\n" -- is routed through
*> TOKENIZER-ENCODE's TK-ENCODE entry, so a special-token literal a user
*> types in the question (or in a --system message) becomes Regular_Token
*> ids, never a special id (R9.1, R9.4, R9.5).
*>
*> The two entries differ ONLY in the system message body S: the system
*> block body is "\n\n" + S + "\n\n", with S the pinned default
*> "Cutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024" for
*> TK-CHAT and the caller's --system text for TK-CHAT-SYS. S is held in the
*> shared buffer TK-CH-SYS-TEXT(1:TK-CH-SYS-LEN); each entry fills that
*> buffer then PERFORMs the single shared assembly paragraph CH-ASSEMBLE,
*> so the framing is byte-identical. The dates stay pinned literals; the
*> host clock is never read (R9.2). Feeding the default S through
*> TK-CHAT-SYS therefore reproduces TK-CHAT's ids exactly.
*>
*> After assembly the budget and output-size checks run (R10): the total id
*> count over the 2048 Context_Budget is TK-ERR-BUDGET with the required
*> count and the budget and no ids; within budget but over the caller's
*> capacity is TK-ERR-OUTPUT-SMALL with the required count; otherwise the
*> ids are copied out with TK-CHAT-COUNT set and TK-OK.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - The entry-argument records (TK-CHAT-*, TK-SYS ..., TK-BOS-ID ...) are
*>    LINKAGE items the copybook supplies; the encode call needs its own
*>    real WORKING-STORAGE records (TK-CE-*) to pass BY REFERENCE, so those
*>    are declared here before the COPY, which then opens the LINKAGE
*>    SECTION.
*>  - TK-CHAT-SYS is an additive ENTRY sharing the body: its USING list
*>    lays the two extra LINKAGE records (TK-SYS, TK-SYS-LEN) over the
*>    caller's third and fourth arguments and reuses the same TK-CHAT-*
*>    LINKAGE records for the rest, because COBOL binds CALL arguments to
*>    USING parameters by position, not by name; both entries then PERFORM
*>    the one shared paragraph CH-ASSEMBLE.
*>  - CALL "TK-ENCODE" USING ... reaches the separately compiled
*>    TOKENIZER-ENCODE program by its secondary ENTRY name (linkable only
*>    under -fstatic-call); RETURN-CODE carries back the Result_Code.
*>  - X"0A0A" / X"0A" are hexadecimal literals for the LF bytes the system
*>    and body strings embed, which cannot sit inside a quoted literal.
*>  - STRING ... WITH POINTER tk-sp concatenates the body segments into one
*>    buffer and leaves tk-sp one past the last byte written, so the byte
*>    length is tk-sp - 1 (the pointer starts at 1).
*>  - TK-CE-IN (1:n) is reference modification: the first n bytes of the
*>    1 MiB buffer, so a short role word is encoded without its space fill.
*>  - Every ENTRY ends with GOBACK and the helper paragraphs follow all
*>    entries (running past a GOBACK-less entry into the next crashed a
*>    wrapper in M2).
IDENTIFICATION DIVISION.
PROGRAM-ID. TOKENIZER-CHAT.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- private scratch (prefix TK-CH-) --------------------------------
*> The assembled id buffer and the running total. The buffer is sized to
*> the 2048 Context_Budget: when the total stays within budget every id
*> fits, and when it overflows only the count is needed, so ids past 2048
*> are counted but not stored.
01  TK-CH-BUF.
    05  TK-CH-BID    BINARY-LONG OCCURS 2048.
01  TK-CH-TOTAL      BINARY-LONG.   *> running assembled id count
01  TK-CH-ONEID      BINARY-LONG.   *> one special id to append
01  TK-CH-RC         BINARY-LONG.   *> RETURN-CODE from a TK-ENCODE call
01  TK-CH-ERR        BINARY-LONG.   *> first fatal encode Result_Code, else 0
01  TK-CH-K          BINARY-LONG.   *> copy / append loop cursor
01  TK-CH-SP         BINARY-LONG.   *> STRING WITH POINTER cursor (1-based)

*> The shared system message body S, the only thing that differs between
*> TK-CHAT and TK-CHAT-SYS. Each entry fills this before PERFORM CH-ASSEMBLE;
*> CH-BUILD-SYSTEM-BODY wraps it as "\n\n" + S + "\n\n".
01  TK-CH-SYS-TEXT   PIC X(1048576).
01  TK-CH-SYS-LEN    BINARY-LONG.   *> byte length of S in TK-CH-SYS-TEXT

*> ---- caller-side records for the TK-ENCODE call (prefix TK-CE-) -----
*> Mirror the copybook's LINKAGE TK-ENC-* layout; a caller must own real
*> storage to pass BY REFERENCE (the same split tok-cli and the M3 loader
*> use between their callers and the runtime entries' LINKAGE).
01  TK-CE-IN         PIC X(1048576).
01  TK-CE-IN-LEN     BINARY-LONG.
01  TK-CE-IDS.
    05  TK-CE-ID     BINARY-LONG OCCURS 2048.
01  TK-CE-CAP        BINARY-LONG.
01  TK-CE-COUNT      BINARY-LONG.
01  TK-CE-DIAG.
    05  TK-CE-OFFSET BINARY-LONG.

   COPY "tokenizer.cpy".

PROCEDURE DIVISION.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> TK-CHAT: the pinned default Llama system message. Fill the shared S
*> buffer with the default date block, then run the shared assembly.
ENTRY "TK-CHAT" USING TK-CHAT-Q TK-CHAT-Q-LEN TK-CHAT-IDS
                      TK-CHAT-CAP TK-CHAT-COUNT TK-CHAT-DIAG.
    PERFORM CH-DEFAULT-SYSTEM-TEXT
    PERFORM CH-ASSEMBLE
    GOBACK.

*> TK-CHAT-SYS (additive, M6): the caller's --system message. Copy the
*> caller's TK-SYS(1:TK-SYS-LEN) into the shared S buffer, then run the
*> same shared assembly, so the framing is byte-identical to TK-CHAT.
ENTRY "TK-CHAT-SYS" USING TK-CHAT-Q TK-CHAT-Q-LEN TK-SYS TK-SYS-LEN
                          TK-CHAT-IDS TK-CHAT-CAP TK-CHAT-COUNT
                          TK-CHAT-DIAG.
    MOVE TK-SYS TO TK-CH-SYS-TEXT
    MOVE TK-SYS-LEN TO TK-CH-SYS-LEN
    PERFORM CH-ASSEMBLE
    GOBACK.

*> ==== helper paragraphs (after all entries) ==========================

*> CH-ASSEMBLE: the single shared chat-framing body used by both entries.
*> It reads the user question (TK-CHAT-Q) and the system body S (the shared
*> TK-CH-SYS-TEXT, filled by the caller's entry) and writes the result
*> records (TK-CHAT-IDS/COUNT/DIAG) and RETURN-CODE. Both entries bind the
*> same TK-CHAT-* LINKAGE records by argument position, so this paragraph
*> is byte-for-byte the same work for either entry; only S differs.
CH-ASSEMBLE.
    MOVE 0 TO TK-CHAT-COUNT
    MOVE 0 TO TK-CHAT-REQUIRED
    MOVE 2048 TO TK-CHAT-BUDGET
    *> R1.6: chat before a successful load returns TK-ERR-NOT-INIT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    MOVE 0 TO TK-CH-ERR
    MOVE 0 TO TK-CH-TOTAL

    *> 1. <|begin_of_text|>
    MOVE TK-BOS-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL

    *> 2. system block
    MOVE TK-START-HEADER-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL
    MOVE "system" TO TK-CE-IN
    MOVE 6 TO TK-CE-IN-LEN
    PERFORM CH-APPEND-TEXT
    MOVE TK-END-HEADER-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL
    PERFORM CH-BUILD-SYSTEM-BODY
    PERFORM CH-APPEND-TEXT
    MOVE TK-EOT-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL

    *> 3. user block
    MOVE TK-START-HEADER-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL
    MOVE "user" TO TK-CE-IN
    MOVE 4 TO TK-CE-IN-LEN
    PERFORM CH-APPEND-TEXT
    MOVE TK-END-HEADER-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL
    PERFORM CH-BUILD-USER-BODY
    PERFORM CH-APPEND-TEXT
    MOVE TK-EOT-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL

    *> 4. assistant block (opens with "\n\n", no eot: the model continues)
    MOVE TK-START-HEADER-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL
    MOVE "assistant" TO TK-CE-IN
    MOVE 9 TO TK-CE-IN-LEN
    PERFORM CH-APPEND-TEXT
    MOVE TK-END-HEADER-ID TO TK-CH-ONEID
    PERFORM CH-APPEND-SPECIAL
    MOVE X"0A0A" TO TK-CE-IN (1:2)
    MOVE 2 TO TK-CE-IN-LEN
    PERFORM CH-APPEND-TEXT

    *> A real encode failure (bad UTF-8 in the question, not-init, ...)
    *> propagates with no ids; TK-ERR-OUTPUT-SMALL from a segment is not
    *> fatal (its required count still fed the total).
    IF TK-CH-ERR NOT = 0
        MOVE 0 TO TK-CHAT-COUNT
        MOVE TK-CH-ERR TO RETURN-CODE
        EXIT PARAGRAPH
    END-IF

    *> R10.1, R10.2: over the Context_Budget -> TK-ERR-BUDGET, no ids.
    IF TK-CH-TOTAL > 2048
        MOVE TK-CH-TOTAL TO TK-CHAT-REQUIRED
        MOVE 2048 TO TK-CHAT-BUDGET
        MOVE 0 TO TK-CHAT-COUNT
        MOVE TK-ERR-BUDGET TO RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> R10.3: within budget but over the caller capacity -> OUTPUT-SMALL.
    IF TK-CH-TOTAL > TK-CHAT-CAP
        MOVE TK-CH-TOTAL TO TK-CHAT-REQUIRED
        MOVE 0 TO TK-CHAT-COUNT
        MOVE TK-ERR-OUTPUT-SMALL TO RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    *> R10.3: within budget and capacity -> copy the ids out.
    PERFORM VARYING TK-CH-K FROM 1 BY 1 UNTIL TK-CH-K > TK-CH-TOTAL
        MOVE TK-CH-BID (TK-CH-K) TO TK-CHAT-ID (TK-CH-K)
    END-PERFORM
    MOVE TK-CH-TOTAL TO TK-CHAT-COUNT
    MOVE TK-OK TO RETURN-CODE.

*> CH-DEFAULT-SYSTEM-TEXT: fill the shared S buffer with the pinned default
*> Llama system message (the dates as literals, no host clock, R9.2). This
*> is S only -- the "\n\n" wrapping is added by CH-BUILD-SYSTEM-BODY.
CH-DEFAULT-SYSTEM-TEXT.
    MOVE 1 TO TK-CH-SP
    STRING
        "Cutting Knowledge Date: December 2023" DELIMITED BY SIZE
        X"0A" DELIMITED BY SIZE
        "Today Date: 26 Jul 2024" DELIMITED BY SIZE
      INTO TK-CH-SYS-TEXT WITH POINTER TK-CH-SP
    END-STRING
    COMPUTE TK-CH-SYS-LEN = TK-CH-SP - 1.

*> CH-APPEND-SPECIAL: append the one special id in TK-CH-ONEID, counting
*> it in the running total and storing it only while the total is within
*> the 2048 budget (an over-budget run needs only the count).
CH-APPEND-SPECIAL.
    IF TK-CH-ERR NOT = 0
        EXIT PARAGRAPH
    END-IF
    ADD 1 TO TK-CH-TOTAL
    IF TK-CH-TOTAL <= 2048
        MOVE TK-CH-ONEID TO TK-CH-BID (TK-CH-TOTAL)
    END-IF.

*> CH-APPEND-TEXT: encode TK-CE-IN(1:TK-CE-IN-LEN) through TK-ENCODE and
*> append its ids. TK-ENCODE reports the full required id count in
*> TK-CE-COUNT even when it overflows its own capacity (TK-ERR-OUTPUT-
*> SMALL), so the running total is exact whether or not any one segment
*> overflows; only a different, fatal Result_Code stops assembly.
CH-APPEND-TEXT.
    IF TK-CH-ERR NOT = 0
        EXIT PARAGRAPH
    END-IF
    MOVE 2048 TO TK-CE-CAP
    MOVE 0 TO TK-CE-COUNT
    CALL "TK-ENCODE" USING TK-CE-IN TK-CE-IN-LEN TK-CE-IDS
                           TK-CE-CAP TK-CE-COUNT TK-CE-DIAG
    END-CALL
    MOVE RETURN-CODE TO TK-CH-RC
    IF TK-CH-RC NOT = TK-OK AND TK-CH-RC NOT = TK-ERR-OUTPUT-SMALL
        MOVE TK-CH-RC TO TK-CH-ERR
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING TK-CH-K FROM 1 BY 1 UNTIL TK-CH-K > TK-CE-COUNT
        ADD 1 TO TK-CH-TOTAL
        IF TK-CH-TOTAL <= 2048 AND TK-CH-K <= TK-CE-CAP
            MOVE TK-CE-ID (TK-CH-K) TO TK-CH-BID (TK-CH-TOTAL)
        END-IF
    END-PERFORM.

*> CH-BUILD-SYSTEM-BODY: the system body "\n\n" + S + "\n\n" into TK-CE-IN,
*> where S is the shared TK-CH-SYS-TEXT(1:TK-CH-SYS-LEN) the caller's entry
*> filled (the pinned default for TK-CHAT, the --system text for
*> TK-CHAT-SYS). A zero-length S leaves just the two "\n\n" (reference
*> modification of a zero-length slice is not valid, so S is appended only
*> when its length is positive), the same guard CH-BUILD-USER-BODY uses.
CH-BUILD-SYSTEM-BODY.
    MOVE 1 TO TK-CH-SP
    IF TK-CH-SYS-LEN > 0
        STRING
            X"0A0A" DELIMITED BY SIZE
            TK-CH-SYS-TEXT (1:TK-CH-SYS-LEN) DELIMITED BY SIZE
            X"0A0A" DELIMITED BY SIZE
          INTO TK-CE-IN WITH POINTER TK-CH-SP
        END-STRING
    ELSE
        STRING
            X"0A0A" DELIMITED BY SIZE
            X"0A0A" DELIMITED BY SIZE
          INTO TK-CE-IN WITH POINTER TK-CH-SP
        END-STRING
    END-IF
    COMPUTE TK-CE-IN-LEN = TK-CH-SP - 1.

*> CH-BUILD-USER-BODY: "\n\n" + the question bytes into TK-CE-IN. A
*> zero-length question leaves just the "\n\n" (reference modification of
*> a zero-length slice is not valid, so the question is only appended
*> when its length is positive).
CH-BUILD-USER-BODY.
    MOVE 1 TO TK-CH-SP
    IF TK-CHAT-Q-LEN > 0
        STRING
            X"0A0A" DELIMITED BY SIZE
            TK-CHAT-Q (1:TK-CHAT-Q-LEN) DELIMITED BY SIZE
          INTO TK-CE-IN WITH POINTER TK-CH-SP
        END-STRING
    ELSE
        STRING
            X"0A0A" DELIMITED BY SIZE
          INTO TK-CE-IN WITH POINTER TK-CH-SP
        END-STRING
    END-IF
    COMPUTE TK-CE-IN-LEN = TK-CH-SP - 1.
