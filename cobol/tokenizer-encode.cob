*> cobol/tokenizer-encode.cob (program-id TOKENIZER-ENCODE, prefix TK-)
*> The full encoder (Requirements 4, 5, 6, 7): TK-ENCODE guards its
*> arguments, decodes UTF-8 strictly (UTF8_Decode), splits the input with
*> the hand-written seven-alternative pretokenizer (PRETOKENIZE), runs
*> byte-level BPE on each pretoken (TK-BPE-PIECE, with the ignore_merges
*> whole-piece shortcut), and appends the resulting Regular_Token ids. The
*> probe entries TK-UTF8-DECODE / TK-PRETOKENS and the table searches
*> TK-FIND-MERGE / TK-FIND-PIECE expose individual stages for the harness.
*>
*> UTF8_Decode (Requirement 4), the strict rules:
*>  - 0x00-0x7F               one byte, code point = the byte.
*>  - 0xC2-0xDF + 1 cont      two bytes;   reject < U+0080 (overlong).
*>  - 0xE0-0xEF + 2 cont      three bytes; reject < U+0800 (overlong),
*>                            reject U+D800..U+DFFF (surrogate).
*>  - 0xF0-0xF7 + 3 cont      four bytes;  reject < U+10000 (overlong),
*>                            reject > U+10FFFF (out of range).
*>  - 0x80-0xBF as a lead, 0xC0/0xC1, 0xF8-0xFF        invalid lead.
*>  - a missing/out-of-range continuation, or input ending mid-sequence,
*>    is rejected (truncated / ill-formed).
*> On any failure: RETURN-CODE = TK-ERR-BAD-UTF8, no code points, and the
*> reported offset is the 0-based byte offset of the offending sequence's
*> lead byte.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - A byte value 0..255 is read as FUNCTION ORD(ch) - 1, because ORD of a
*>    one-character item is its 1-based collating position (byte value + 1).
*>  - GnuCOBOL has no portable bitwise operators, so a continuation byte is
*>    recognised arithmetically: DIVIDE byte BY 64 GIVING q and q = 2 means
*>    the top two bits are 10 (values 128..191).
*>  - A continuation byte is folded in with COMPUTE cp = cp * 64 + (b - 128)
*>    (a left shift by six bits plus the low six bits, done as arithmetic).
*>  - EVALUATE TRUE ... WHEN <condition> is COBOL's if/else-if ladder;
*>    EXIT PERFORM leaves the nearest inline PERFORM loop early.
*>  - Program-private scratch is declared in WORKING-STORAGE *before* the
*>    COPY, which contributes the shared items and then opens the LINKAGE
*>    SECTION, so nothing may follow the COPY in this program's data.
*>  - Every ENTRY ends with GOBACK and all helper paragraphs follow the
*>    entries (running past a GOBACK-less entry into the next crashed
*>    PF-MAP-FILE in M2).
IDENTIFICATION DIVISION.
PROGRAM-ID. TOKENIZER-ENCODE.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- program-private scratch for UTF8_Decode (prefix TK-UD-) --------
*> The decoded code points of the current input, filled by UTF8-DECODE and
*> read by both entries. Sized to one code point per input byte (all-ASCII
*> worst case), the same bound as TK-MAX-INPUT-BYTES.
01  TK-UD-POINTS.
    05  TK-UD-CP      BINARY-LONG OCCURS 1048576.
01  TK-UD-CP-COUNT    BINARY-LONG.
*> Parallel to TK-UD-CP: TK-UD-CPSTART(j) is the 1-based input byte index
*> at which code point j's lead byte sits, filled by UTF8-DECODE. The
*> pretokenizer maps a code-point slice back to 0-based byte offsets with
*> it (byte start of cp j is TK-UD-CPSTART(j) - 1).
01  TK-UD-STARTS.
    05  TK-UD-CPSTART BINARY-LONG OCCURS 1048576.
01  TK-UD-STATUS      BINARY-LONG.   *> TK-OK or TK-ERR-BAD-UTF8
01  TK-UD-OFFSET      BINARY-LONG.   *> 0-based offending offset, else -1
01  TK-UD-I           BINARY-LONG.   *> current byte index (1-based)
01  TK-UD-LEN         BINARY-LONG.   *> input byte count
01  TK-UD-LEAD        BINARY-LONG.   *> 1-based index of the sequence lead
01  TK-UD-B0          BINARY-LONG.   *> lead byte value 0..255
01  TK-UD-BC          BINARY-LONG.   *> continuation byte value 0..255
01  TK-UD-NCONT       BINARY-LONG.   *> continuation bytes this sequence
01  TK-UD-K           BINARY-LONG.   *> continuation loop counter
01  TK-UD-CPV         BINARY-LONG.   *> assembled code point value
01  TK-UD-MIN         BINARY-LONG.   *> smallest non-overlong value
01  TK-UD-Q           BINARY-LONG.   *> quotient for the continuation test
01  TK-UD-J           BINARY-LONG.   *> copy-out loop counter

*> ---- program-private scratch for class/contraction membership -------
*> (prefix TK-MB-). The binary search over one mapped class section.
01  TK-MB-PTR         USAGE POINTER. *> advanced to the section start
01  TK-MB-CP          BINARY-LONG.   *> the queried code point (WS-backed)
01  TK-MB-SI          BINARY-LONG.   *> class index 1..11 to search
01  TK-MB-COUNT       BINARY-LONG.   *> range_count of the section
01  TK-MB-LO          BINARY-LONG.   *> binary-search low bound (1-based)
01  TK-MB-HI          BINARY-LONG.   *> binary-search high bound
01  TK-MB-MID         BINARY-LONG.   *> midpoint, truncated (no ROUNDED)
01  TK-MB-CAND        BINARY-LONG.   *> last range with start <= cp, else 0
01  TK-MB-RESULT      BINARY-LONG.   *> 1 if member, else 0

*> ---- program-private scratch for the Merge_Table search (TK-MG-) ----
01  TK-MG-PTR         USAGE POINTER. *> advanced to the Merge_Table start
01  TK-MG-LO          BINARY-LONG.   *> binary-search low bound (1-based)
01  TK-MG-HI          BINARY-LONG.   *> binary-search high bound
01  TK-MG-MID         BINARY-LONG.   *> midpoint, truncated (no ROUNDED)

*> ---- program-private scratch for the Sorted_Index search (TK-PS-) ---
01  TK-PS-PTR         USAGE POINTER. *> advanced to a section start
01  TK-PS-LO          BINARY-LONG.   *> binary-search low bound (1-based)
01  TK-PS-HI          BINARY-LONG.   *> binary-search high bound
01  TK-PS-MID         BINARY-LONG.   *> midpoint, truncated (no ROUNDED)
01  TK-PS-IDV         BINARY-LONG.   *> Regular_Token id at the midpoint
01  TK-PS-OFF         BINARY-DOUBLE UNSIGNED. *> its Token_Bytes offset
01  TK-PS-TLEN        BINARY-LONG.   *> its Token_Bytes length
01  TK-PS-MIN         BINARY-LONG.   *> min(token len, piece len)
01  TK-PS-CMP         BINARY-LONG.   *> -1 token<piece, 0 equal, 1 token>piece

*> ---- program-private scratch for byte-level BPE (prefix TK-BP-) -----
*> One pretoken's bytes and the live token sequence that BPE merges down.
*> TK-BP-PIECE / TK-BP-LEN are the shared whole-piece buffer the
*> Sorted_Index search (TK-PIECE-SEARCH) and the ignore_merges shortcut
*> read; TK-ENCODE and the TK-FIND-PIECE entry both fill them (a WS buffer,
*> not the LINKAGE TK-PC-BYTES, so the search works whether reached through
*> an ENTRY or PERFORMed internally -- the TK-MEMBER-TEST pattern). The
*> token array is sized to TK-PIECE-MAX (one single-byte token per byte,
*> the worst case) and shrinks in place as pairs merge, so no storage is
*> allocated per pretoken.
01  TK-BP-PIECE       PIC X(65536).  *> current pretoken's bytes (TK-PIECE-MAX)
01  TK-BP-LEN         BINARY-LONG.   *> its byte length
01  TK-BP-FOUND-ID    BINARY-LONG.   *> Sorted_Index whole-piece hit, else -1
01  TK-BP-N           BINARY-LONG.   *> live token count in TK-BP-TOK
01  TK-BP-TOKENS.
    05  TK-BP-TOK     BINARY-LONG OCCURS 65536.
01  TK-BP-K           BINARY-LONG.   *> scan / fill / shift cursor
01  TK-BP-BYTEVAL     BINARY-LONG.   *> a piece byte value 0..255
01  TK-BP-PTR         USAGE POINTER. *> advanced to the Byte_Table start
01  TK-BP-BESTRANK    BINARY-LONG.   *> lowest Merge_Table rank this pass
01  TK-BP-BESTPOS     BINARY-LONG.   *> leftmost position of that rank, else 0
01  TK-BP-BESTRESULT  BINARY-LONG.   *> result id of the chosen merge
01  TK-BP-MLEFT       BINARY-LONG.   *> Merge_Table search inputs/outputs,
01  TK-BP-MRIGHT      BINARY-LONG.   *>  the WS backing TK-MERGE-SEARCH so it
01  TK-BP-MPRESENT    BINARY-LONG.   *>  serves both the TK-FIND-MERGE entry
01  TK-BP-MRANK       BINARY-LONG.   *>  and the internal BPE pair scan.
01  TK-BP-MRESULT     BINARY-LONG.
01  TK-BP-FIRSTCP     BINARY-LONG.   *> first code point of a pretoken
01  TK-BP-LASTCP      BINARY-LONG.   *> last code point of a pretoken
01  TK-BP-BSTART      BINARY-LONG.   *> its 1-based input byte start
01  TK-BP-BEND        BINARY-LONG.   *> its 1-based input byte end (inclusive)

*> ---- program-private scratch for the pretokenizer (prefix TK-NP-/TK-PK-) ----
*> The seven-alternative scanner (R5.1, R5.4-5.10) walks the decoded code
*> points TK-UD-CP(1..TK-UD-CP-COUNT). NEXT-PRETOKEN takes a start index
*> TK-NP-P and sets TK-NP-END to the 1-based index of the last code point
*> of the next pretoken (inclusive); TK-NP-MATCH is 1 once an alternative
*> claims >= 1 code point. PRETOKENIZE records each pretoken's last
*> code-point index in TK-PK-CPENDS and the count in TK-PK-NEND.
01  TK-NP-P           BINARY-LONG.   *> start code-point index (1-based)
01  TK-NP-END         BINARY-LONG.   *> last code-point index of the pretoken
01  TK-NP-MATCH       BINARY-LONG.   *> 1 when an alternative matched
01  TK-NP-I           BINARY-LONG.   *> scan cursor
01  TK-NP-Q           BINARY-LONG.   *> last index of a whitespace run
01  TK-NP-L           BINARY-LONG.   *> last CR/LF index in a run, else 0
01  TK-NP-LS          BINARY-LONG.   *> letter-start index (alt 2)
01  TK-NP-NS          BINARY-LONG.   *> symbol-start index (alt 4)
01  TK-NP-LEAD        BINARY-LONG.   *> 1 when alt 2's optional lead taken
01  TK-NP-SLEAD       BINARY-LONG.   *> 1 when alt 4's optional space taken
01  TK-NP-CNT         BINARY-LONG.   *> number-run length cap (alt 3)
01  TK-NP-J           BINARY-LONG.   *> copy-out loop counter
01  TK-NP-E           BINARY-LONG.   *> a pretoken's last code-point index
*> PK- scratch: a single code point classified against the class and
*> contraction sections through the shared TK-MEMBER-TEST paragraph.
01  TK-PK-CPV         BINARY-LONG.   *> the code point being classified
01  TK-PK-SEC         BINARY-LONG.   *> contraction section index 4..11
01  TK-PK-LET         BINARY-LONG.   *> 1 if class_letter member
01  TK-PK-NUM         BINARY-LONG.   *> 1 if class_number member
01  TK-PK-SPC         BINARY-LONG.   *> 1 if class_whitespace member
01  TK-PK-CRES        BINARY-LONG.   *> 1 if contraction-section member
01  TK-PK-NEND        BINARY-LONG.   *> number of pretokens found
01  TK-PK-ENDS.
    05  TK-PK-CPENDS  BINARY-LONG OCCURS 1048576.

   COPY "tokenizer.cpy".

PROCEDURE DIVISION.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TK-ENCODE: guard, UTF8_Decode, then (for now) no ids -----------
ENTRY "TK-ENCODE" USING TK-ENC-IN TK-ENC-IN-LEN TK-ENC-IDS
                        TK-ENC-CAP TK-ENC-COUNT TK-ENC-DIAG.
    MOVE 0 TO TK-ENC-COUNT
    MOVE -1 TO TK-ENC-OFFSET
    *> R1.6: encode before a successful load returns TK-ERR-NOT-INIT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    *> R1.6 argument guard: a negative or over-cap length is TK-ERR-BAD-ARG.
    IF TK-ENC-IN-LEN < 0 OR TK-ENC-IN-LEN > TK-MAX-INPUT-BYTES
        MOVE TK-ERR-BAD-ARG TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-ENC-IN-LEN TO TK-UD-LEN
    PERFORM UTF8-DECODE
    IF TK-UD-STATUS NOT = TK-OK
        *> R4.2-4.4: malformed input, report the offset, produce no ids.
        MOVE TK-UD-OFFSET TO TK-ENC-OFFSET
        MOVE 0 TO TK-ENC-COUNT
        MOVE TK-ERR-BAD-UTF8 TO RETURN-CODE
        GOBACK
    END-IF
    *> R4.5/R5.1: well-formed input decoded; split into pretokens.
    PERFORM PRETOKENIZE
    *> R6: BPE each pretoken in order, appending its ids. TK-ENC-COUNT is
    *> the running total; an id is stored only while the total is within
    *> the caller capacity, so an over-capacity run still ends with the
    *> required count for TK-ERR-OUTPUT-SMALL.
    MOVE 0 TO TK-ENC-COUNT
    PERFORM VARYING TK-NP-J FROM 1 BY 1 UNTIL TK-NP-J > TK-PK-NEND
        IF TK-NP-J = 1
            MOVE 1 TO TK-BP-FIRSTCP
        ELSE
            COMPUTE TK-BP-FIRSTCP = TK-PK-CPENDS (TK-NP-J - 1) + 1
        END-IF
        MOVE TK-PK-CPENDS (TK-NP-J) TO TK-BP-LASTCP
        MOVE TK-UD-CPSTART (TK-BP-FIRSTCP) TO TK-BP-BSTART
        IF TK-BP-LASTCP < TK-UD-CP-COUNT
            COMPUTE TK-BP-BEND = TK-UD-CPSTART (TK-BP-LASTCP + 1) - 1
        ELSE
            MOVE TK-UD-LEN TO TK-BP-BEND
        END-IF
        COMPUTE TK-BP-LEN = TK-BP-BEND - TK-BP-BSTART + 1
        *> R6: a pretoken over the piece buffer bound is rejected.
        IF TK-BP-LEN > TK-PIECE-MAX
            MOVE 0 TO TK-ENC-COUNT
            MOVE TK-ERR-PIECE-TOO-LONG TO RETURN-CODE
            GOBACK
        END-IF
        MOVE TK-ENC-IN (TK-BP-BSTART:TK-BP-LEN)
            TO TK-BP-PIECE (1:TK-BP-LEN)
        PERFORM TK-BPE-PIECE
        PERFORM VARYING TK-BP-K FROM 1 BY 1 UNTIL TK-BP-K > TK-BP-N
            ADD 1 TO TK-ENC-COUNT
            IF TK-ENC-COUNT <= TK-ENC-CAP
                MOVE TK-BP-TOK (TK-BP-K) TO TK-ENC-ID (TK-ENC-COUNT)
            END-IF
        END-PERFORM
    END-PERFORM
    *> R: caller buffer too small -- TK-ENC-COUNT already holds the count
    *> that would be produced (R7.1: every stored id is 0..127999).
    IF TK-ENC-COUNT > TK-ENC-CAP
        MOVE TK-ERR-OUTPUT-SMALL TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- TK-UTF8-DECODE: expose the decode for the harness `utf8` probe --
*> Decodes TK-ENC-IN(1:TK-ENC-IN-LEN) and copies the code points into the
*> caller's TK-U8-OUT. Needs no loaded tokenizer (it never reads the
*> mapping). RETURN-CODE is TK-OK or TK-ERR-BAD-UTF8; TK-ENC-OFFSET is the
*> 0-based offending offset on failure, else -1.
ENTRY "TK-UTF8-DECODE" USING TK-ENC-IN TK-ENC-IN-LEN
                             TK-U8-OUT TK-U8-COUNT TK-ENC-DIAG.
    MOVE 0 TO TK-U8-COUNT
    MOVE -1 TO TK-ENC-OFFSET
    IF TK-ENC-IN-LEN < 0
        MOVE 0 TO TK-UD-LEN
    ELSE
        MOVE TK-ENC-IN-LEN TO TK-UD-LEN
    END-IF
    PERFORM UTF8-DECODE
    IF TK-UD-STATUS NOT = TK-OK
        MOVE TK-UD-OFFSET TO TK-ENC-OFFSET
        MOVE 0 TO TK-U8-COUNT
        MOVE TK-ERR-BAD-UTF8 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-UD-CP-COUNT TO TK-U8-COUNT
    PERFORM VARYING TK-UD-J FROM 1 BY 1 UNTIL TK-UD-J > TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-UD-J) TO TK-U8-CP (TK-UD-J)
    END-PERFORM
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- TK-PRETOKENS: expose the pretokenizer for the harness `pretokens`
*> probe. Decode TK-ENC-IN(1:TK-ENC-IN-LEN), run the seven-alternative
*> scanner, and report each pretoken's 0-based exclusive byte end in the
*> caller's TK-PT-OUT with the count in TK-PT-COUNT. Needs a loaded
*> tokenizer because the scanner reads the class/contraction tables from
*> the mapped file (R5.2, R5.3). RETURN-CODE is TK-OK, TK-ERR-NOT-INIT,
*> TK-ERR-BAD-ARG or TK-ERR-BAD-UTF8 (offset in TK-ENC-OFFSET).
ENTRY "TK-PRETOKENS" USING TK-ENC-IN TK-ENC-IN-LEN
                           TK-PT-OUT TK-PT-COUNT TK-ENC-DIAG.
    MOVE 0 TO TK-PT-COUNT
    MOVE -1 TO TK-ENC-OFFSET
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    IF TK-ENC-IN-LEN < 0 OR TK-ENC-IN-LEN > TK-MAX-INPUT-BYTES
        MOVE TK-ERR-BAD-ARG TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-ENC-IN-LEN TO TK-UD-LEN
    PERFORM UTF8-DECODE
    IF TK-UD-STATUS NOT = TK-OK
        MOVE TK-UD-OFFSET TO TK-ENC-OFFSET
        MOVE 0 TO TK-PT-COUNT
        MOVE TK-ERR-BAD-UTF8 TO RETURN-CODE
        GOBACK
    END-IF
    PERFORM PRETOKENIZE
    MOVE TK-PK-NEND TO TK-PT-COUNT
    PERFORM VARYING TK-NP-J FROM 1 BY 1 UNTIL TK-NP-J > TK-PK-NEND
        MOVE TK-PK-CPENDS (TK-NP-J) TO TK-NP-E
        IF TK-NP-E < TK-UD-CP-COUNT
            *> 0-based byte offset of the next code point's lead byte.
            COMPUTE TK-PT-END (TK-NP-J)
                = TK-UD-CPSTART (TK-NP-E + 1) - 1
        ELSE
            MOVE TK-UD-LEN TO TK-PT-END (TK-NP-J)
        END-IF
    END-PERFORM
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- class membership: TK-IS-LETTER / -NUMBER / -SPACE --------------
*> Each queries one of the three class sections (1=class_letter,
*> 2=class_number, 3=class_whitespace) for code point TK-MEM-CP and sets
*> TK-MEM-RESULT to 1 when it is a member, else 0 (R5.2). `\S` and the
*> negated bracket classes are the complements of these, taken by the
*> caller. These read the mapping, so a tokenizer must be loaded;
*> otherwise they return 0 with TK-ERR-NOT-INIT.
ENTRY "TK-IS-LETTER" USING TK-MEM-CP TK-MEM-RESULT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE 0 TO TK-MEM-RESULT
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-MEM-CP TO TK-MB-CP
    MOVE 1 TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-MEM-RESULT
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

ENTRY "TK-IS-NUMBER" USING TK-MEM-CP TK-MEM-RESULT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE 0 TO TK-MEM-RESULT
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-MEM-CP TO TK-MB-CP
    MOVE 2 TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-MEM-RESULT
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

ENTRY "TK-IS-SPACE" USING TK-MEM-CP TK-MEM-RESULT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE 0 TO TK-MEM-RESULT
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-MEM-CP TO TK-MB-CP
    MOVE 3 TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-MEM-RESULT
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- contraction membership: TK-IN-CONTR(section, cp) ---------------
*> Queries one contraction section (TK-MEM-SEC 4..11 for
*> contraction_d/e/l/m/r/s/t/v in fixed order) for code point TK-MEM-CP.
*> Because the ranges come from the reference engine's own case folding,
*> contraction_s contains U+017F (LATIN SMALL LETTER LONG S) as well as
*> S and s, so this matches the reference engine (R5.3). A section index
*> outside 4..11 returns 0 with TK-ERR-BAD-ARG.
ENTRY "TK-IN-CONTR" USING TK-MEM-SEC TK-MEM-CP TK-MEM-RESULT.
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE 0 TO TK-MEM-RESULT
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    IF TK-MEM-SEC < 4 OR TK-MEM-SEC > 11
        MOVE 0 TO TK-MEM-RESULT
        MOVE TK-ERR-BAD-ARG TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-MEM-CP TO TK-MB-CP
    MOVE TK-MEM-SEC TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-MEM-RESULT
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- TK-FIND-MERGE: Merge_Table pair lookup ------------------------
*> Binary-search the Merge_Table (sorted strictly increasing by left id,
*> then right id, both unsigned) for the pair (TK-MRG-LEFT, TK-MRG-RIGHT).
*> On a hit TK-MRG-PRESENT = 1 with the entry's rank/result; on a miss
*> TK-MRG-PRESENT = 0 and rank/result = -1 (R6.5). The Sorted_Index is
*> never consulted here (R6.6). Reads the mapping, so a load is required.
ENTRY "TK-FIND-MERGE" USING TK-MRG-LEFT TK-MRG-RIGHT
                            TK-MRG-PRESENT TK-MRG-RANK TK-MRG-RESULT.
    MOVE 0 TO TK-MRG-PRESENT
    MOVE -1 TO TK-MRG-RANK
    MOVE -1 TO TK-MRG-RESULT
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-MRG-LEFT TO TK-BP-MLEFT
    MOVE TK-MRG-RIGHT TO TK-BP-MRIGHT
    PERFORM TK-MERGE-SEARCH
    MOVE TK-BP-MPRESENT TO TK-MRG-PRESENT
    MOVE TK-BP-MRANK TO TK-MRG-RANK
    MOVE TK-BP-MRESULT TO TK-MRG-RESULT
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- TK-FIND-PIECE: Sorted_Index whole-piece lookup ----------------
*> Binary-search the Sorted_Index (Regular_Tokens ordered by Token_Bytes
*> under the unsigned shorter-first rule) for a token whose bytes equal
*> TK-PC-BYTES(1:TK-PC-LEN) exactly. On a hit TK-PC-ID is that id, else -1
*> (the `ignore_merges` shortcut of R6.1). Reads the mapping, so a load is
*> required. This is the only use of the Sorted_Index; it never chooses a
*> merge (R6.6).
ENTRY "TK-FIND-PIECE" USING TK-PC-BYTES TK-PC-LEN TK-PC-ID.
    MOVE -1 TO TK-PC-ID
    IF TK-LOADED-FLAG NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    IF TK-PC-LEN < 1
        MOVE TK-OK TO RETURN-CODE
        GOBACK
    END-IF
    MOVE TK-PC-LEN TO TK-BP-LEN
    MOVE TK-PC-BYTES (1:TK-PC-LEN) TO TK-BP-PIECE (1:TK-PC-LEN)
    PERFORM TK-PIECE-SEARCH
    MOVE TK-BP-FOUND-ID TO TK-PC-ID
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ==== helper paragraphs (after all entries) ==========================

*> TK-MEMBER-TEST: binary-search class/contraction section TK-MB-SI
*> (1..11) for the last range whose start <= TK-MB-CP, then report
*> membership in TK-MB-RESULT (1 when that range exists and TK-MB-CP <=
*> its end, else 0). TK-MB-CP is a WORKING-STORAGE copy of the queried
*> code point so the search works both when called through a membership
*> ENTRY (which copies its LINKAGE TK-MEM-CP in) and when PERFORMed
*> internally by the pretokenizer (which sets TK-MB-CP directly); a
*> LINKAGE item like TK-MEM-CP is only bound on an ENTRY call. The
*> overlay is pointed at the section inside the
*> mapping with SET ADDRESS OF; no bytes are copied. The midpoint uses
*> COMPUTE MID = (LO + HI) / 2 into an integer, which COBOL truncates
*> (no ROUNDED), as a binary-search midpoint needs.
TK-MEMBER-TEST.
    MOVE 0 TO TK-MB-RESULT
    SET TK-MB-PTR TO TK-MAP-PTR
    SET TK-MB-PTR UP BY TK-OFF-CLASS (TK-MB-SI)
    SET ADDRESS OF TK-CLASS-SECTION TO TK-MB-PTR
    MOVE TK-CL-RANGE-COUNT TO TK-MB-COUNT
    IF TK-MB-COUNT <= 0
        EXIT PARAGRAPH
    END-IF
    MOVE 1 TO TK-MB-LO
    MOVE TK-MB-COUNT TO TK-MB-HI
    MOVE 0 TO TK-MB-CAND
    PERFORM UNTIL TK-MB-LO > TK-MB-HI
        COMPUTE TK-MB-MID = (TK-MB-LO + TK-MB-HI) / 2
        IF TK-CL-START (TK-MB-MID) <= TK-MB-CP
            MOVE TK-MB-MID TO TK-MB-CAND
            COMPUTE TK-MB-LO = TK-MB-MID + 1
        ELSE
            COMPUTE TK-MB-HI = TK-MB-MID - 1
        END-IF
    END-PERFORM
    IF TK-MB-CAND > 0
        IF TK-MB-CP <= TK-CL-END (TK-MB-CAND)
            MOVE 1 TO TK-MB-RESULT
        END-IF
    END-IF.

*> TK-MERGE-SEARCH: binary-search the Merge_Table for the pair
*> (TK-MRG-LEFT, TK-MRG-RIGHT). The overlay is laid over the mapped bytes
*> with SET ADDRESS OF; no bytes are copied. The key is (left, right) as
*> two BINARY-LONG ids: at the midpoint, lefts are compared first and
*> rights only when the lefts are equal, matching the file's sort order.
*> The midpoint is COMPUTE (LO + HI) / 2 into an integer, which COBOL
*> truncates (no ROUNDED), as a binary search needs. Sets TK-MRG-PRESENT /
*> TK-MRG-RANK / TK-MRG-RESULT.
TK-MERGE-SEARCH.
    MOVE 0 TO TK-BP-MPRESENT
    MOVE -1 TO TK-BP-MRANK
    MOVE -1 TO TK-BP-MRESULT
    IF TK-MERGE-COUNT <= 0
        EXIT PARAGRAPH
    END-IF
    SET TK-MG-PTR TO TK-MAP-PTR
    SET TK-MG-PTR UP BY TK-OFF-MERGE
    SET ADDRESS OF TK-MERGE-TABLE TO TK-MG-PTR
    MOVE 1 TO TK-MG-LO
    MOVE TK-MERGE-COUNT TO TK-MG-HI
    PERFORM UNTIL TK-MG-LO > TK-MG-HI
        COMPUTE TK-MG-MID = (TK-MG-LO + TK-MG-HI) / 2
        EVALUATE TRUE
            WHEN TK-M-LEFT (TK-MG-MID) < TK-BP-MLEFT
                COMPUTE TK-MG-LO = TK-MG-MID + 1
            WHEN TK-M-LEFT (TK-MG-MID) > TK-BP-MLEFT
                COMPUTE TK-MG-HI = TK-MG-MID - 1
            WHEN TK-M-RIGHT (TK-MG-MID) < TK-BP-MRIGHT
                COMPUTE TK-MG-LO = TK-MG-MID + 1
            WHEN TK-M-RIGHT (TK-MG-MID) > TK-BP-MRIGHT
                COMPUTE TK-MG-HI = TK-MG-MID - 1
            WHEN OTHER
                MOVE 1 TO TK-BP-MPRESENT
                MOVE TK-M-RANK (TK-MG-MID) TO TK-BP-MRANK
                MOVE TK-M-RESULT (TK-MG-MID) TO TK-BP-MRESULT
                MOVE TK-MG-HI TO TK-MG-LO
                COMPUTE TK-MG-LO = TK-MG-LO + 1
        END-EVALUATE
    END-PERFORM.

*> TK-PIECE-SEARCH: binary-search the Sorted_Index for a Regular_Token
*> whose Token_Bytes equal TK-PC-BYTES(1:TK-PC-LEN). The id, sorted index
*> and token overlays are laid over the mapping with SET ADDRESS OF. At
*> each midpoint the candidate id's bytes are compared with TK-CMP-PIECE,
*> which compares min(len, len) bytes by reference modification (never two
*> different-length PIC X items directly, which COBOL would space-pad) and
*> then the lengths, giving the unsigned shorter-first order. An exact
*> match (equal prefix and equal length) sets TK-PC-ID.
TK-PIECE-SEARCH.
    MOVE -1 TO TK-BP-FOUND-ID
    IF TK-BP-LEN < 1
        EXIT PARAGRAPH
    END-IF
    SET TK-PS-PTR TO TK-MAP-PTR
    SET TK-PS-PTR UP BY TK-OFF-ID-TABLE
    SET ADDRESS OF TK-ID-TABLE TO TK-PS-PTR
    SET TK-PS-PTR TO TK-MAP-PTR
    SET TK-PS-PTR UP BY TK-OFF-SORTED
    SET ADDRESS OF TK-SORTED-INDEX TO TK-PS-PTR
    MOVE 1 TO TK-PS-LO
    MOVE 128000 TO TK-PS-HI
    PERFORM UNTIL TK-PS-LO > TK-PS-HI
        COMPUTE TK-PS-MID = (TK-PS-LO + TK-PS-HI) / 2
        MOVE TK-SORTED-ID (TK-PS-MID) TO TK-PS-IDV
        MOVE TK-ID-OFFSET (TK-PS-IDV + 1) TO TK-PS-OFF
        MOVE TK-ID-LENGTH (TK-PS-IDV + 1) TO TK-PS-TLEN
        SET TK-PS-PTR TO TK-MAP-PTR
        SET TK-PS-PTR UP BY TK-PS-OFF
        SET ADDRESS OF TK-TOKEN TO TK-PS-PTR
        PERFORM TK-CMP-PIECE
        EVALUATE TK-PS-CMP
            WHEN -1
                COMPUTE TK-PS-LO = TK-PS-MID + 1
            WHEN 1
                COMPUTE TK-PS-HI = TK-PS-MID - 1
            WHEN OTHER
                MOVE TK-PS-IDV TO TK-BP-FOUND-ID
                MOVE TK-PS-HI TO TK-PS-LO
                COMPUTE TK-PS-LO = TK-PS-LO + 1
        END-EVALUATE
    END-PERFORM.

*> TK-CMP-PIECE: order the candidate Token_Bytes TK-TOKEN(1:TK-PS-TLEN)
*> against the query TK-PC-BYTES(1:TK-PC-LEN) under the unsigned shorter-
*> first rule; set TK-PS-CMP to -1 (token sorts before the query), 1
*> (token sorts after) or 0 (byte-for-byte equal, same length).
TK-CMP-PIECE.
    IF TK-PS-TLEN < TK-BP-LEN
        MOVE TK-PS-TLEN TO TK-PS-MIN
    ELSE
        MOVE TK-BP-LEN TO TK-PS-MIN
    END-IF
    IF TK-TOKEN (1:TK-PS-MIN) < TK-BP-PIECE (1:TK-PS-MIN)
        MOVE -1 TO TK-PS-CMP
    ELSE
        IF TK-TOKEN (1:TK-PS-MIN) > TK-BP-PIECE (1:TK-PS-MIN)
            MOVE 1 TO TK-PS-CMP
        ELSE
            EVALUATE TRUE
                WHEN TK-PS-TLEN < TK-BP-LEN
                    MOVE -1 TO TK-PS-CMP
                WHEN TK-PS-TLEN > TK-BP-LEN
                    MOVE 1 TO TK-PS-CMP
                WHEN OTHER
                    MOVE 0 TO TK-PS-CMP
            END-EVALUATE
        END-IF
    END-IF.

*> ==== byte-level BPE on one pretoken (Requirement 6) ================
*> TK-BPE-PIECE turns the pretoken bytes in TK-BP-PIECE(1:TK-BP-LEN) into
*> the id sequence TK-BP-TOK(1..TK-BP-N), filled by the caller (TK-ENCODE).
*>  1. ignore_merges shortcut (R6.1): when TK-IGNORE-MERGES is 1, look the
*>     whole piece up in the Sorted_Index; a Regular_Token with exactly
*>     those bytes is emitted as its single id, no merge step.
*>  2. otherwise start one single-byte token per byte from the Byte_Table,
*>     each id TK-BYTE-ID(byte + 1) (R6.2), and merge pairs (TK-BPE-MERGE).
*> The Sorted_Index is consulted only for the shortcut, never to choose a
*> merge (R6.6, R6.8).
TK-BPE-PIECE.
    IF TK-IGNORE-MERGES = 1
        PERFORM TK-PIECE-SEARCH
        IF TK-BP-FOUND-ID >= 0
            MOVE 1 TO TK-BP-N
            MOVE TK-BP-FOUND-ID TO TK-BP-TOK (1)
            EXIT PARAGRAPH
        END-IF
    END-IF
    SET TK-BP-PTR TO TK-MAP-PTR
    SET TK-BP-PTR UP BY TK-OFF-BYTE-TABLE
    SET ADDRESS OF TK-BYTE-TABLE TO TK-BP-PTR
    MOVE TK-BP-LEN TO TK-BP-N
    PERFORM VARYING TK-BP-K FROM 1 BY 1 UNTIL TK-BP-K > TK-BP-LEN
        COMPUTE TK-BP-BYTEVAL = FUNCTION ORD (TK-BP-PIECE (TK-BP-K:1)) - 1
        MOVE TK-BYTE-ID (TK-BP-BYTEVAL + 1) TO TK-BP-TOK (TK-BP-K)
    END-PERFORM
    PERFORM TK-BPE-MERGE.

*> TK-BPE-MERGE: repeatedly merge the live token sequence. Each pass scans
*> every adjacent pair (TK-BP-TOK(k), TK-BP-TOK(k+1)) through the
*> Merge_Table binary search and keeps the present pair with the lowest
*> rank, leftmost on a tie (the strict < keeps the first-found, so the
*> leftmost, position on equal rank -- the Merge_Table rank rule of R6.3,
*> never a lowest-id shortcut). The chosen pair is replaced in place by its
*> result id and the tail shifts down one slot, so the array shrinks
*> without allocating anything (R6.3). It stops when a pass finds no
*> present pair (R6.4).
TK-BPE-MERGE.
    PERFORM UNTIL TK-BP-N < 2
        MOVE 999999999 TO TK-BP-BESTRANK
        MOVE 0 TO TK-BP-BESTPOS
        PERFORM VARYING TK-BP-K FROM 1 BY 1 UNTIL TK-BP-K >= TK-BP-N
            MOVE TK-BP-TOK (TK-BP-K) TO TK-BP-MLEFT
            MOVE TK-BP-TOK (TK-BP-K + 1) TO TK-BP-MRIGHT
            PERFORM TK-MERGE-SEARCH
            IF TK-BP-MPRESENT = 1 AND TK-BP-MRANK < TK-BP-BESTRANK
                MOVE TK-BP-MRANK TO TK-BP-BESTRANK
                MOVE TK-BP-K TO TK-BP-BESTPOS
                MOVE TK-BP-MRESULT TO TK-BP-BESTRESULT
            END-IF
        END-PERFORM
        IF TK-BP-BESTPOS = 0
            EXIT PERFORM
        END-IF
        MOVE TK-BP-BESTRESULT TO TK-BP-TOK (TK-BP-BESTPOS)
        COMPUTE TK-BP-K = TK-BP-BESTPOS + 1
        PERFORM UNTIL TK-BP-K > TK-BP-N - 1
            MOVE TK-BP-TOK (TK-BP-K + 1) TO TK-BP-TOK (TK-BP-K)
            ADD 1 TO TK-BP-K
        END-PERFORM
        SUBTRACT 1 FROM TK-BP-N
    END-PERFORM.

*> ==== the hand-written pretokenizer (Requirement 5) =================
*> No regex engine: the seven Pretokenizer_Regex alternatives are plain
*> paragraph logic over the decoded code-point array TK-UD-CP, using the
*> class/contraction membership (TK-MEMBER-TEST, the same binary search
*> the membership entries use) and literal numeric compares for the four
*> special code points -- CR (13), LF (10), SPACE (32) and APOSTROPHE
*> (39). The alternatives are tried in the fixed order 1..7 and the first
*> that claims >= 1 code point wins (R5.1).

*> PRETOKENIZE: split TK-UD-CP(1..TK-UD-CP-COUNT) into pretokens, storing
*> each pretoken's last code-point index (1-based, inclusive) in
*> TK-PK-CPENDS(1..TK-PK-NEND). Because NEXT-PRETOKEN always claims at
*> least one code point, the loop advances and every code point lands in
*> exactly one pretoken (R5.10).
PRETOKENIZE.
    MOVE 0 TO TK-PK-NEND
    MOVE 1 TO TK-NP-P
    PERFORM UNTIL TK-NP-P > TK-UD-CP-COUNT
        PERFORM NEXT-PRETOKEN
        ADD 1 TO TK-PK-NEND
        MOVE TK-NP-END TO TK-PK-CPENDS (TK-PK-NEND)
        COMPUTE TK-NP-P = TK-NP-END + 1
    END-PERFORM.

*> NEXT-PRETOKEN: from start index TK-NP-P, try alternatives 1..7 in order
*> and set TK-NP-END to the last code-point index consumed. A safety net
*> consumes one code point if (impossibly) nothing matched, so the scanner
*> can never stall.
NEXT-PRETOKEN.
    MOVE 0 TO TK-NP-MATCH
    MOVE TK-NP-P TO TK-NP-END
    PERFORM TRY-ALT1
    IF TK-NP-MATCH = 1 EXIT PARAGRAPH END-IF
    PERFORM TRY-ALT2
    IF TK-NP-MATCH = 1 EXIT PARAGRAPH END-IF
    PERFORM TRY-ALT3
    IF TK-NP-MATCH = 1 EXIT PARAGRAPH END-IF
    PERFORM TRY-ALT4
    IF TK-NP-MATCH = 1 EXIT PARAGRAPH END-IF
    PERFORM TRY-ALT5
    IF TK-NP-MATCH = 1 EXIT PARAGRAPH END-IF
    PERFORM TRY-ALT6
    IF TK-NP-MATCH = 1 EXIT PARAGRAPH END-IF
    PERFORM TRY-ALT7.

*> TRY-ALT1: (?i:'s|'t|'re|'ve|'m|'ll|'d). Code point p is an apostrophe
*> and the following code point(s) form one contraction, classified by
*> the contraction sections (4=d 5=e 6=l 7=m 8=r 9=s 10=t 11=v). The forms
*> are tested in the regex order; 're/'ve require an `e` member after the
*> r/v, 'll an `l` member after the first l (R5.3). Case folding (and the
*> long s U+017F in contraction_s) comes from the file's own ranges.
TRY-ALT1.
    IF TK-UD-CP (TK-NP-P) NOT = 39
        EXIT PARAGRAPH
    END-IF
    IF TK-NP-P + 1 > TK-UD-CP-COUNT
        EXIT PARAGRAPH
    END-IF
    *> 's
    MOVE TK-UD-CP (TK-NP-P + 1) TO TK-PK-CPV
    MOVE 9 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1
        COMPUTE TK-NP-END = TK-NP-P + 1
        MOVE 1 TO TK-NP-MATCH
        EXIT PARAGRAPH
    END-IF
    *> 't
    MOVE 10 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1
        COMPUTE TK-NP-END = TK-NP-P + 1
        MOVE 1 TO TK-NP-MATCH
        EXIT PARAGRAPH
    END-IF
    *> 're (r then e)
    MOVE 8 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1 AND TK-NP-P + 2 <= TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-NP-P + 2) TO TK-PK-CPV
        MOVE 5 TO TK-PK-SEC
        PERFORM PK-CONTR
        IF TK-PK-CRES = 1
            COMPUTE TK-NP-END = TK-NP-P + 2
            MOVE 1 TO TK-NP-MATCH
            EXIT PARAGRAPH
        END-IF
    END-IF
    *> 've (v then e)
    MOVE TK-UD-CP (TK-NP-P + 1) TO TK-PK-CPV
    MOVE 11 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1 AND TK-NP-P + 2 <= TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-NP-P + 2) TO TK-PK-CPV
        MOVE 5 TO TK-PK-SEC
        PERFORM PK-CONTR
        IF TK-PK-CRES = 1
            COMPUTE TK-NP-END = TK-NP-P + 2
            MOVE 1 TO TK-NP-MATCH
            EXIT PARAGRAPH
        END-IF
    END-IF
    *> 'm
    MOVE TK-UD-CP (TK-NP-P + 1) TO TK-PK-CPV
    MOVE 7 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1
        COMPUTE TK-NP-END = TK-NP-P + 1
        MOVE 1 TO TK-NP-MATCH
        EXIT PARAGRAPH
    END-IF
    *> 'll (l then l)
    MOVE 6 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1 AND TK-NP-P + 2 <= TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-NP-P + 2) TO TK-PK-CPV
        MOVE 6 TO TK-PK-SEC
        PERFORM PK-CONTR
        IF TK-PK-CRES = 1
            COMPUTE TK-NP-END = TK-NP-P + 2
            MOVE 1 TO TK-NP-MATCH
            EXIT PARAGRAPH
        END-IF
    END-IF
    *> 'd
    MOVE TK-UD-CP (TK-NP-P + 1) TO TK-PK-CPV
    MOVE 4 TO TK-PK-SEC
    PERFORM PK-CONTR
    IF TK-PK-CRES = 1
        COMPUTE TK-NP-END = TK-NP-P + 1
        MOVE 1 TO TK-NP-MATCH
        EXIT PARAGRAPH
    END-IF.

*> TRY-ALT2: [^\r\n\p{L}\p{N}]?\p{L}+. An optional single leading code
*> point that is not CR, not LF, not a letter and not a number, then one
*> or more letters consumed maximally; at least one letter is required
*> (R5.4). If the optional lead is present but no letter follows, the
*> alternative fails, because the lead code point is itself not a letter.
TRY-ALT2.
    MOVE TK-UD-CP (TK-NP-P) TO TK-PK-CPV
    PERFORM PK-CLASS
    MOVE 0 TO TK-NP-LEAD
    IF TK-UD-CP (TK-NP-P) NOT = 13 AND TK-UD-CP (TK-NP-P) NOT = 10
       AND TK-PK-LET = 0 AND TK-PK-NUM = 0
        MOVE 1 TO TK-NP-LEAD
    END-IF
    IF TK-NP-LEAD = 1
        COMPUTE TK-NP-LS = TK-NP-P + 1
    ELSE
        MOVE TK-NP-P TO TK-NP-LS
    END-IF
    IF TK-NP-LS > TK-UD-CP-COUNT
        EXIT PARAGRAPH
    END-IF
    MOVE TK-UD-CP (TK-NP-LS) TO TK-PK-CPV
    PERFORM PK-CLASS
    IF TK-PK-LET = 0
        EXIT PARAGRAPH
    END-IF
    MOVE TK-NP-LS TO TK-NP-I
    PERFORM UNTIL TK-NP-I > TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-NP-I) TO TK-PK-CPV
        PERFORM PK-CLASS
        IF TK-PK-LET = 0
            EXIT PERFORM
        END-IF
        ADD 1 TO TK-NP-I
    END-PERFORM
    COMPUTE TK-NP-END = TK-NP-I - 1
    MOVE 1 TO TK-NP-MATCH.

*> TRY-ALT3: \p{N}{1,3}. One, two or three number code points, never a
*> fourth even if more numbers follow (R5.5).
TRY-ALT3.
    MOVE TK-UD-CP (TK-NP-P) TO TK-PK-CPV
    PERFORM PK-CLASS
    IF TK-PK-NUM = 0
        EXIT PARAGRAPH
    END-IF
    MOVE TK-NP-P TO TK-NP-I
    MOVE 0 TO TK-NP-CNT
    PERFORM UNTIL TK-NP-I > TK-UD-CP-COUNT OR TK-NP-CNT >= 3
        MOVE TK-UD-CP (TK-NP-I) TO TK-PK-CPV
        PERFORM PK-CLASS
        IF TK-PK-NUM = 0
            EXIT PERFORM
        END-IF
        ADD 1 TO TK-NP-I
        ADD 1 TO TK-NP-CNT
    END-PERFORM
    COMPUTE TK-NP-END = TK-NP-P + TK-NP-CNT - 1
    MOVE 1 TO TK-NP-MATCH.

*> TRY-ALT4: ` ?[^\s\p{L}\p{N}]+[\r\n]*`. An optional single SPACE (32),
*> then one or more code points that are not whitespace, letter or number,
*> then zero or more CR/LF (R5.6). If the optional space is present but the
*> next code point is not a valid symbol, the alternative fails (dropping
*> the space would leave the space, which is whitespace, unmatched).
TRY-ALT4.
    MOVE 0 TO TK-NP-SLEAD
    IF TK-UD-CP (TK-NP-P) = 32
        MOVE 1 TO TK-NP-SLEAD
        COMPUTE TK-NP-NS = TK-NP-P + 1
    ELSE
        MOVE TK-NP-P TO TK-NP-NS
    END-IF
    IF TK-NP-NS > TK-UD-CP-COUNT
        EXIT PARAGRAPH
    END-IF
    MOVE TK-UD-CP (TK-NP-NS) TO TK-PK-CPV
    PERFORM PK-CLASS
    IF TK-PK-SPC = 1 OR TK-PK-LET = 1 OR TK-PK-NUM = 1
        EXIT PARAGRAPH
    END-IF
    MOVE TK-NP-NS TO TK-NP-I
    PERFORM UNTIL TK-NP-I > TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-NP-I) TO TK-PK-CPV
        PERFORM PK-CLASS
        IF TK-PK-SPC = 1 OR TK-PK-LET = 1 OR TK-PK-NUM = 1
            EXIT PERFORM
        END-IF
        ADD 1 TO TK-NP-I
    END-PERFORM
    PERFORM UNTIL TK-NP-I > TK-UD-CP-COUNT
        IF TK-UD-CP (TK-NP-I) = 13 OR TK-UD-CP (TK-NP-I) = 10
            ADD 1 TO TK-NP-I
        ELSE
            EXIT PERFORM
        END-IF
    END-PERFORM
    COMPUTE TK-NP-END = TK-NP-I - 1
    MOVE 1 TO TK-NP-MATCH.

*> TRY-ALT5: \s*[\r\n]+. Zero or more whitespace ending in one or more
*> CR/LF. Tried before 6 and 7, so a whitespace run that contains a CR/LF
*> is taken here, up to and including the LAST CR/LF in the run (R5.7).
*> The whitespace run from p is scanned, then the largest index L within
*> it whose code point is CR or LF is the pretoken end.
TRY-ALT5.
    MOVE TK-UD-CP (TK-NP-P) TO TK-PK-CPV
    PERFORM PK-CLASS
    IF TK-PK-SPC = 0
        EXIT PARAGRAPH
    END-IF
    PERFORM PK-WS-RUN
    MOVE 0 TO TK-NP-L
    PERFORM VARYING TK-NP-I FROM TK-NP-P BY 1 UNTIL TK-NP-I > TK-NP-Q
        IF TK-UD-CP (TK-NP-I) = 13 OR TK-UD-CP (TK-NP-I) = 10
            MOVE TK-NP-I TO TK-NP-L
        END-IF
    END-PERFORM
    IF TK-NP-L = 0
        EXIT PARAGRAPH
    END-IF
    MOVE TK-NP-L TO TK-NP-END
    MOVE 1 TO TK-NP-MATCH.

*> TRY-ALT6: \s+(?!\S). A maximal whitespace run, except that when a
*> non-whitespace code point follows the run the last whitespace code
*> point is given back (left for the next pretoken); at end of input the
*> whole run is taken (R5.8). A single whitespace followed by non-
*> whitespace gives back its only code point, so this alternative matches
*> nothing and alternative 7 takes the run instead.
TRY-ALT6.
    MOVE TK-UD-CP (TK-NP-P) TO TK-PK-CPV
    PERFORM PK-CLASS
    IF TK-PK-SPC = 0
        EXIT PARAGRAPH
    END-IF
    PERFORM PK-WS-RUN
    IF TK-NP-Q + 1 > TK-UD-CP-COUNT
        MOVE TK-NP-Q TO TK-NP-END
        MOVE 1 TO TK-NP-MATCH
    ELSE
        IF TK-NP-Q > TK-NP-P
            COMPUTE TK-NP-END = TK-NP-Q - 1
            MOVE 1 TO TK-NP-MATCH
        END-IF
    END-IF.

*> TRY-ALT7: \s+. The remaining whitespace run, taken when 1..6 did not
*> match at a whitespace position (R5.9). Always matches >= 1 code point
*> when p is whitespace, so the scanner never stalls.
TRY-ALT7.
    MOVE TK-UD-CP (TK-NP-P) TO TK-PK-CPV
    PERFORM PK-CLASS
    IF TK-PK-SPC = 0
        EXIT PARAGRAPH
    END-IF
    PERFORM PK-WS-RUN
    MOVE TK-NP-Q TO TK-NP-END
    MOVE 1 TO TK-NP-MATCH.

*> PK-WS-RUN: from TK-NP-P, set TK-NP-Q to the last index of the maximal
*> run of whitespace (class_whitespace, which includes space, tab, CR and
*> LF) starting at p. Assumes cp(p) is already whitespace.
PK-WS-RUN.
    MOVE TK-NP-P TO TK-NP-Q
    PERFORM UNTIL TK-NP-Q + 1 > TK-UD-CP-COUNT
        MOVE TK-UD-CP (TK-NP-Q + 1) TO TK-PK-CPV
        PERFORM PK-CLASS
        IF TK-PK-SPC = 0
            EXIT PERFORM
        END-IF
        ADD 1 TO TK-NP-Q
    END-PERFORM.

*> PK-CLASS: classify code point TK-PK-CPV against the three class
*> sections, setting TK-PK-LET / TK-PK-NUM / TK-PK-SPC. Reuses the shared
*> TK-MEMBER-TEST binary search (section index 1=letter, 2=number,
*> 3=whitespace) over the mapped file.
PK-CLASS.
    MOVE TK-PK-CPV TO TK-MB-CP
    MOVE 1 TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-PK-LET
    MOVE 2 TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-PK-NUM
    MOVE 3 TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-PK-SPC.

*> PK-CONTR: test whether code point TK-PK-CPV is in contraction section
*> TK-PK-SEC (4..11), setting TK-PK-CRES. Reuses TK-MEMBER-TEST.
PK-CONTR.
    MOVE TK-PK-CPV TO TK-MB-CP
    MOVE TK-PK-SEC TO TK-MB-SI
    PERFORM TK-MEMBER-TEST
    MOVE TK-MB-RESULT TO TK-PK-CRES.

*> UTF8-DECODE: walk TK-ENC-IN(1:TK-UD-LEN) once, left to right, decoding
*> each code point by the strict rules into TK-UD-CP / TK-UD-CP-COUNT.
*> Sets TK-UD-STATUS = TK-OK with TK-UD-OFFSET -1 on success, or
*> TK-ERR-BAD-UTF8 with the 0-based lead-byte offset of the first bad
*> sequence (and TK-UD-CP-COUNT 0) on failure.
UTF8-DECODE.
    MOVE 0 TO TK-UD-CP-COUNT
    MOVE TK-OK TO TK-UD-STATUS
    MOVE -1 TO TK-UD-OFFSET
    MOVE 1 TO TK-UD-I
    PERFORM UNTIL TK-UD-I > TK-UD-LEN
        MOVE TK-UD-I TO TK-UD-LEAD
        COMPUTE TK-UD-B0 = FUNCTION ORD (TK-ENC-IN (TK-UD-I:1)) - 1
        EVALUATE TRUE
            WHEN TK-UD-B0 <= 127
                MOVE TK-UD-B0 TO TK-UD-CPV
                MOVE 0 TO TK-UD-NCONT
                MOVE 0 TO TK-UD-MIN
            WHEN TK-UD-B0 <= 191
                PERFORM SET-BAD
            WHEN TK-UD-B0 <= 193
                *> 0xC0 / 0xC1 are always overlong lead bytes.
                PERFORM SET-BAD
            WHEN TK-UD-B0 <= 223
                COMPUTE TK-UD-CPV = TK-UD-B0 - 192
                MOVE 1 TO TK-UD-NCONT
                MOVE 128 TO TK-UD-MIN
            WHEN TK-UD-B0 <= 239
                COMPUTE TK-UD-CPV = TK-UD-B0 - 224
                MOVE 2 TO TK-UD-NCONT
                MOVE 2048 TO TK-UD-MIN
            WHEN TK-UD-B0 <= 247
                COMPUTE TK-UD-CPV = TK-UD-B0 - 240
                MOVE 3 TO TK-UD-NCONT
                MOVE 65536 TO TK-UD-MIN
            WHEN OTHER
                *> 0xF8..0xFF are never valid lead bytes.
                PERFORM SET-BAD
        END-EVALUATE
        IF TK-UD-STATUS NOT = TK-OK
            EXIT PERFORM
        END-IF
        ADD 1 TO TK-UD-I
        IF TK-UD-NCONT > 0
            MOVE 0 TO TK-UD-K
            PERFORM UNTIL TK-UD-K >= TK-UD-NCONT
                IF TK-UD-I > TK-UD-LEN
                    PERFORM SET-BAD
                    EXIT PERFORM
                END-IF
                COMPUTE TK-UD-BC = FUNCTION ORD (TK-ENC-IN (TK-UD-I:1)) - 1
                DIVIDE TK-UD-BC BY 64 GIVING TK-UD-Q
                IF TK-UD-Q NOT = 2
                    PERFORM SET-BAD
                    EXIT PERFORM
                END-IF
                COMPUTE TK-UD-CPV = TK-UD-CPV * 64 + (TK-UD-BC - 128)
                ADD 1 TO TK-UD-I
                ADD 1 TO TK-UD-K
            END-PERFORM
            IF TK-UD-STATUS NOT = TK-OK
                EXIT PERFORM
            END-IF
            IF TK-UD-CPV < TK-UD-MIN
                PERFORM SET-BAD
                EXIT PERFORM
            END-IF
            IF TK-UD-CPV >= 55296 AND TK-UD-CPV <= 57343
                PERFORM SET-BAD
                EXIT PERFORM
            END-IF
            IF TK-UD-CPV > 1114111
                PERFORM SET-BAD
                EXIT PERFORM
            END-IF
        END-IF
        ADD 1 TO TK-UD-CP-COUNT
        MOVE TK-UD-CPV TO TK-UD-CP (TK-UD-CP-COUNT)
        MOVE TK-UD-LEAD TO TK-UD-CPSTART (TK-UD-CP-COUNT)
    END-PERFORM.

*> SET-BAD: flag the current sequence as malformed, report its lead-byte
*> 0-based offset, and discard any code points decoded so far (a rejected
*> input produces none).
SET-BAD.
    MOVE TK-ERR-BAD-UTF8 TO TK-UD-STATUS
    COMPUTE TK-UD-OFFSET = TK-UD-LEAD - 1
    MOVE 0 TO TK-UD-CP-COUNT.
