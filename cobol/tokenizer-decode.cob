*> cobol/tokenizer-decode.cob (program-id TOKENIZER-DECODE, prefix TK-)
*> Turns a single id or a list of ids into the exact bytes the file stores
*> (Requirement 8). One entry TK-DECODE serves both cases: a single id is
*> just a list of count 1.
*>
*> Logic (design "TOKENIZER-DECODE"):
*>  - guard not-loaded (TK-ERR-NOT-INIT), read no mapping (R1.6).
*>  - for each id in order: an id outside 0..128255 is rejected with
*>    TK-ERR-BAD-ID, the offending id in TK-DEC-BAD-ID, and no output
*>    (R8.3); otherwise its Token_Bytes are appended with no separator,
*>    read through the Id table as TK-TOKEN(1:TK-ID-LENGTH) over the
*>    mapping, never copied (R8.1, R8.2). The Id table entry describes
*>    every id 0..128255, Special_Tokens included, so a Special_Token id
*>    (128000..128255) yields its literal UTF-8 text exactly as stored by
*>    the same read (R8.5).
*>  - if the running byte length exceeds TK-DEC-CAP, finish counting and
*>    return TK-ERR-OUTPUT-SMALL with TK-DEC-LEN = the required length;
*>    otherwise set TK-DEC-LEN and TK-OK.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - One ENTRY serves the single-id and list cases because a single id is
*>    a list of count 1; the USING items are LINKAGE records from the
*>    shared copybook and every ENTRY ends with GOBACK.
*>  - A token's bytes are read as TK-TOKEN(1:TK-ID-LENGTH) over the
*>    mapping (the overlay pointed at TK-MAP-PTR + offset with SET ADDRESS
*>    OF, after SET ... UP BY the u64 offset); no byte is copied out.
*>  - The Id table entry for id i is TK-ID-ENTRY(i + 1): COBOL subscripts
*>    are 1-based while the file ids are 0-based.
*>  - The output is appended with reference modification
*>    TK-DEC-OUT(start:len); the start index is computed into a scalar
*>    first because a running position is a 1-based character offset.
*>  - Program-private scratch is declared in WORKING-STORAGE before the
*>    COPY, which contributes the shared items and then opens the LINKAGE
*>    SECTION, so nothing may follow the COPY in this program's data.
IDENTIFICATION DIVISION.
PROGRAM-ID. TOKENIZER-DECODE.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- program-private scratch for decode (prefix TK-DC-) -------------
01  TK-DC-PTR         USAGE POINTER.           *> advanced into the mapping
01  TK-DC-I           BINARY-LONG.             *> id loop cursor (1-based)
01  TK-DC-ID          BINARY-LONG.             *> current id value
01  TK-DC-OFF         BINARY-DOUBLE UNSIGNED.  *> current token byte offset
01  TK-DC-LEN         BINARY-LONG.             *> current token byte length
01  TK-DC-TOTAL       BINARY-LONG.             *> running decoded byte count
01  TK-DC-START       BINARY-LONG.             *> 1-based write position

   COPY "tokenizer.cpy".

PROCEDURE DIVISION.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

ENTRY "TK-DECODE" USING TK-DEC-IDS TK-DEC-COUNT TK-DEC-OUT
                        TK-DEC-CAP TK-DEC-LEN TK-DEC-DIAG.
    MOVE 0 TO TK-DEC-LEN
    MOVE -1 TO TK-DEC-BAD-ID
    *> R1.6: decode before a successful load returns TK-ERR-NOT-INIT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO TK-DC-TOTAL
    *> Lay the Id table overlay over the mapping once; every id reads its
    *> (offset, length) pair from it (R8.2).
    SET TK-DC-PTR TO TK-MAP-PTR
    SET TK-DC-PTR UP BY TK-OFF-ID-TABLE
    SET ADDRESS OF TK-ID-TABLE TO TK-DC-PTR
    PERFORM VARYING TK-DC-I FROM 1 BY 1 UNTIL TK-DC-I > TK-DEC-COUNT
        MOVE TK-DEC-ID (TK-DC-I) TO TK-DC-ID
        *> R8.3: an out-of-range id is rejected with no output.
        IF TK-DC-ID < 0 OR TK-DC-ID > 128255
            MOVE TK-DC-ID TO TK-DEC-BAD-ID
            MOVE 0 TO TK-DEC-LEN
            MOVE TK-ERR-BAD-ID TO RETURN-CODE
            GOBACK
        END-IF
        *> R8.1/R8.5: the Id table entry describes every id (Special_Tokens
        *> included); its Token_Bytes are the id's literal bytes.
        MOVE TK-ID-OFFSET (TK-DC-ID + 1) TO TK-DC-OFF
        MOVE TK-ID-LENGTH (TK-DC-ID + 1) TO TK-DC-LEN
        SET TK-DC-PTR TO TK-MAP-PTR
        SET TK-DC-PTR UP BY TK-DC-OFF
        SET ADDRESS OF TK-TOKEN TO TK-DC-PTR
        *> R8.2: append with no separator, but only while the whole token
        *> still fits the caller capacity; the running total keeps counting
        *> so an over-capacity run reports the required length.
        IF TK-DC-TOTAL + TK-DC-LEN <= TK-DEC-CAP
            COMPUTE TK-DC-START = TK-DC-TOTAL + 1
            MOVE TK-TOKEN (1:TK-DC-LEN)
                TO TK-DEC-OUT (TK-DC-START:TK-DC-LEN)
        END-IF
        ADD TK-DC-LEN TO TK-DC-TOTAL
    END-PERFORM
    *> Caller buffer too small -- TK-DEC-LEN carries the required length.
    IF TK-DC-TOTAL > TK-DEC-CAP
        MOVE TK-DC-TOTAL TO TK-DEC-LEN
        MOVE TK-ERR-OUTPUT-SMALL TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-DC-TOTAL TO TK-DEC-LEN
    MOVE TK-OK TO RETURN-CODE
    GOBACK.
