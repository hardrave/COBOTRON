*> cobol/copy/tokenizer.cpy
*> Shared declarations for the four M4 tokenizer programs (TOKENIZER-INIT,
*> TOKENIZER-ENCODE, TOKENIZER-DECODE, TOKENIZER-CHAT). Those four programs
*> COPY this once, placing the COPY at the end of their own
*> WORKING-STORAGE SECTION (after any program-private scratch): the
*> copybook first contributes the shared WORKING-STORAGE items (the result
*> codes, the buffer bounds and the EXTERNAL loaded-state record), then
*> opens the LINKAGE SECTION and contributes the entry-argument records and
*> the read-only overlays laid over the mapped file. Because it supplies
*> the LINKAGE SECTION header, nothing may follow the COPY in the including
*> program's DATA DIVISION.
*>
*> The entry-argument records below sit in the LINKAGE SECTION because an
*> ENTRY ... USING parameter must be a LINKAGE item. A *caller* of these
*> entries (the tok-cli / test-tokenizer / tokenizer-harness drivers) needs
*> the same record layouts in its own WORKING-STORAGE so it can pass them
*> BY REFERENCE; a caller therefore declares matching WORKING-STORAGE
*> records itself (the same split the M3 Weight_Loader uses between its
*> inline LINKAGE records and the WORKING-STORAGE copybook its callers use).
*> A single COPY cannot place one record in two sections at once, so this
*> copybook is the runtime programs' copybook; the drivers mirror the
*> layouts they need.
*>
*> Type legend (tech.md / docs/tokenizer-format.md): every multi-byte file
*> field is little-endian, read directly by a native usage. BINARY-LONG is
*> a native-endian 4-byte signed int (every u32 in this file is below 2^31);
*> BINARY-DOUBLE UNSIGNED is a native-endian 8-byte unsigned int (u64
*> offsets and lengths, the mapped length); USAGE POINTER is a C void *;
*> PIC X(n) is a raw byte array. A PIC 9(n) COMP / BINARY field is stored
*> big-endian in GnuCOBOL and is never laid over a file field. The TK-
*> prefix keeps the data names clear of reserved words.

*> ==== Result_Code constants (78 = compile-time literal, no storage) ====
*> 0 is success; each error is a distinct small positive integer.
78  TK-OK                  VALUE 0.
78  TK-ERR-IO              VALUE 1.
78  TK-ERR-FORMAT          VALUE 2.
78  TK-ERR-NOT-INIT        VALUE 3.
78  TK-ERR-OUTPUT-SMALL    VALUE 4.
78  TK-ERR-BAD-UTF8        VALUE 5.
78  TK-ERR-BAD-ID          VALUE 6.
78  TK-ERR-PIECE-TOO-LONG  VALUE 7.
78  TK-ERR-BAD-ARG         VALUE 8.
78  TK-ERR-BUDGET          VALUE 9.

*> ==== Buffer bounds ====
78  TK-MAX-INPUT-BYTES     VALUE 1048576.   *> 1 MiB input byte cap
78  TK-MAX-CP              VALUE 1048576.    *> code points per input
78  TK-PIECE-MAX           VALUE 65536.      *> bytes in one pretoken
78  TK-TOKEN-CAP           VALUE 128.        *> max_token_bytes; TK-TOKEN size

*> ==== Shared loaded state (EXTERNAL = one storage instance shared by ====
*> every separately compiled program in the run unit that describes it
*> identically -- the COBOL shared global. TOKENIZER-INIT writes it on a
*> passing TK-LOAD; the encode/decode/chat programs read it. No VALUE
*> clauses: a VALUE is not allowed on an EXTERNAL item, and the runtime
*> clears the storage, so TK-LOADED-FLAG / TK-MAP-ACTIVE start as spaces
*> (not "Y"), which the guards read as "not loaded" / "not active".
*> Only small scalars and section offsets live here; no section's table
*> data is ever copied out of the mapping.
01  TK-SHARED EXTERNAL.
    05  TK-LOADED-FLAG      PIC X.                   *> "Y" after a passing load
    05  TK-MAP-ACTIVE       PIC X.                   *> "Y" while a mapping is held
    05  TK-MAP-PTR          USAGE POINTER.           *> mapping start
    05  TK-MAP-LEN          BINARY-DOUBLE UNSIGNED.  *> mapped byte length
    *> header scalars copied out once on a passing load:
    05  TK-MERGE-COUNT      BINARY-LONG.
    05  TK-IGNORE-MERGES    BINARY-LONG.
    05  TK-MAX-TOKEN-BYTES  BINARY-DOUBLE UNSIGNED.
    05  TK-BOS-ID           BINARY-LONG.
    05  TK-EOS-ID           BINARY-LONG.
    05  TK-START-HEADER-ID  BINARY-LONG.
    05  TK-END-HEADER-ID    BINARY-LONG.
    05  TK-EOT-ID           BINARY-LONG.
    *> section byte offsets from the start of the mapping (u64):
    05  TK-OFF-ID-TABLE     BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-SORTED       BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-BYTE-TABLE   BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-MERGE        BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-SPECIAL      BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-REGEX        BINARY-DOUBLE UNSIGNED.
    05  TK-OFF-TOKEN-BYTES  BINARY-DOUBLE UNSIGNED.
    *> the 11 class/contraction sections in fixed order (class_letter,
    *> class_number, class_whitespace, contraction_d/e/l/m/r/s/t/v):
    05  TK-OFF-CLASS        BINARY-DOUBLE UNSIGNED OCCURS 11.
    05  TK-LEN-CLASS        BINARY-DOUBLE UNSIGNED OCCURS 11.

LINKAGE SECTION.
*> ==== Caller/callee argument records (entry parameters) ====
*> TK-LOAD parameters.
01  TK-PATH-PTR   USAGE POINTER.        *> in: addr of a NUL-terminated path
01  TK-DIAG.                            *> out: valid when RETURN-CODE = TK-ERR-FORMAT
    05  TK-DIAG-CHECK   PIC X(20).       *>   failing check name
    05  TK-DIAG-SECTION PIC X(20).       *>   section at fault (class_tables), else spaces
    05  TK-DIAG-INDEX   BINARY-LONG.     *>   first offending entry/range index, else -1

*> TK-ENCODE parameters.
01  TK-ENC-IN       PIC X(1048576).
01  TK-ENC-IN-LEN   BINARY-LONG.
01  TK-ENC-IDS.                       *> group wraps the OCCURS so the whole
    05  TK-ENC-ID   BINARY-LONG OCCURS 2048.  *> table passes BY REFERENCE
01  TK-ENC-CAP      BINARY-LONG.
01  TK-ENC-COUNT    BINARY-LONG.
01  TK-ENC-DIAG.
    05  TK-ENC-OFFSET BINARY-LONG.

*> TK-UTF8-DECODE parameters (the harness `utf8` probe; also the shape
*> TOKENIZER-ENCODE's own UTF8_Decode step fills internally). TK-U8-OUT
*> wraps the OCCURS so the whole code-point array passes BY REFERENCE; a
*> caller may declare a shorter array and pass it, as long as it never
*> asks the entry to decode more code points than the array holds.
01  TK-U8-OUT.
    05  TK-U8-CP    BINARY-LONG OCCURS 1048576. *> decoded code points
01  TK-U8-COUNT     BINARY-LONG.                *> number of code points

*> Class / contraction membership parameters (the harness `membership`
*> probe; also the shape TOKENIZER-ENCODE's own pretokenizer uses
*> internally). TK-MEM-CP is a code point 0..0x10FFFF; TK-MEM-RESULT is
*> set 1 when the code point is a member of the queried section, else 0.
*> TK-MEM-SEC selects the section for TK-IN-CONTR by its fixed-order class
*> index: 4=contraction_d, 5=e, 6=l, 7=m, 8=r, 9=s, 10=t, 11=v (the same
*> 1..11 indexing as TK-OFF-CLASS). TK-IS-LETTER / TK-IS-NUMBER /
*> TK-IS-SPACE take only (cp, result) and query sections 1, 2, 3.
01  TK-MEM-CP       BINARY-LONG.
01  TK-MEM-SEC      BINARY-LONG.
01  TK-MEM-RESULT   BINARY-LONG.

*> TK-FIND-MERGE parameters (the harness `merge` probe; also the shape
*> TOKENIZER-ENCODE's BPE step uses to test whether an adjacent pair can
*> merge). The Merge_Table binary search orders on (TK-MRG-LEFT then
*> TK-MRG-RIGHT) as two BINARY-LONG ids. On a hit TK-MRG-PRESENT is 1 and
*> TK-MRG-RANK / TK-MRG-RESULT hold the entry's rank and result id; on a
*> miss TK-MRG-PRESENT is 0 and both are -1 (the absent verdict).
01  TK-MRG-LEFT     BINARY-LONG.
01  TK-MRG-RIGHT    BINARY-LONG.
01  TK-MRG-PRESENT  BINARY-LONG.
01  TK-MRG-RANK     BINARY-LONG.
01  TK-MRG-RESULT   BINARY-LONG.

*> TK-FIND-PIECE parameters (the `ignore_merges` whole-piece lookup the
*> BPE step runs before merging). TK-PC-BYTES(1:TK-PC-LEN) is the pretoken
*> byte string; the Sorted_Index binary search returns in TK-PC-ID the
*> Regular_Token id whose Token_Bytes equal those bytes exactly, or -1 when
*> no token matches. The comparison uses the min-length reference-
*> modification rule (never comparing two different-length PIC X items
*> directly, which would space-pad the shorter one). The buffer is sized to
*> TK-PIECE-MAX so a caller may pass any pretoken; a piece longer than
*> max_token_bytes simply never matches a token.
01  TK-PC-BYTES     PIC X(65536).
01  TK-PC-LEN       BINARY-LONG.
01  TK-PC-ID        BINARY-LONG.

*> TK-PRETOKENS parameters (the tokenizer-harness `pretokens` probe; also
*> the shape TOKENIZER-ENCODE's own pretokenize step fills internally).
*> The entry decodes TK-ENC-IN(1:TK-ENC-IN-LEN) and splits it into
*> pretokens with the seven-alternative scanner, then reports the byte
*> boundaries. TK-PT-END(k) is the 0-based *exclusive* byte offset at
*> which pretoken k ends, so pretoken k covers input bytes
*> [TK-PT-END(k-1) .. TK-PT-END(k)) with TK-PT-END(0) taken as 0; the
*> last end equals the input byte length, so every byte lands in exactly
*> one pretoken (R5.10). TK-PT-COUNT is the number of pretokens. The
*> group wraps the OCCURS so the whole table passes BY REFERENCE; a
*> caller may declare a shorter array as long as it never feeds the entry
*> more input than that many pretokens can describe. On bad UTF-8 the
*> entry sets TK-ERR-BAD-UTF8 and the offending offset in TK-ENC-DIAG.
01  TK-PT-OUT.
    05  TK-PT-END   BINARY-LONG OCCURS 4096.
01  TK-PT-COUNT     BINARY-LONG.

*> TK-DECODE parameters.
01  TK-DEC-IDS.
    05  TK-DEC-ID   BINARY-LONG OCCURS 2048.
01  TK-DEC-COUNT    BINARY-LONG.
01  TK-DEC-OUT      PIC X(65536).
01  TK-DEC-CAP      BINARY-LONG.
01  TK-DEC-LEN      BINARY-LONG.
01  TK-DEC-DIAG.
    05  TK-DEC-BAD-ID BINARY-LONG.

*> TK-CHAT parameters.
01  TK-CHAT-Q       PIC X(1048576).
01  TK-CHAT-Q-LEN   BINARY-LONG.
01  TK-CHAT-IDS.
    05  TK-CHAT-ID  BINARY-LONG OCCURS 2048.
01  TK-CHAT-CAP     BINARY-LONG.
01  TK-CHAT-COUNT   BINARY-LONG.
01  TK-CHAT-DIAG.
    05  TK-CHAT-REQUIRED BINARY-LONG.
    05  TK-CHAT-BUDGET   BINARY-LONG.

*> TK-CHAT-SYS extra parameters (additive, M6). TK-CHAT-SYS takes the two
*> records below ahead of TK-CHAT's TK-CHAT-IDS, so its USING list is
*> TK-CHAT-Q TK-CHAT-Q-LEN TK-SYS TK-SYS-LEN TK-CHAT-IDS TK-CHAT-CAP
*> TK-CHAT-COUNT TK-CHAT-DIAG. TK-SYS(1:TK-SYS-LEN) is the custom system
*> message text (the S of the "\n\n" + S + "\n\n" system block). Adding
*> these two LINKAGE records allocates no storage and leaves every existing
*> record byte-identical, so the four M4 tokenizer programs compile over
*> the same layouts and still produce byte-identical output.
01  TK-SYS       PIC X(1048576).
01  TK-SYS-LEN   BINARY-LONG.

*> ==== Read-only overlays laid over the mapped file ====
*> Each is pointed at an address in the mapping with SET ADDRESS OF ... TO
*> <pointer>; no storage is allocated for a LINKAGE item. Field offsets are
*> exactly those of docs/tokenizer-format.md.
01  TK-HEADER.
    05  TK-H-MAGIC            PIC X(8).                *> 0   bytes[8]
    05  TK-H-FORMAT-VERSION   BINARY-LONG.             *> 8   u32
    05  TK-H-SECTION-COUNT    BINARY-LONG.             *> 12  u32
    05  TK-H-HEADER-SIZE      BINARY-DOUBLE UNSIGNED.  *> 16  u64
    05  TK-H-FILE-SIZE        BINARY-DOUBLE UNSIGNED.  *> 24  u64
    05  TK-H-MAX-TOKEN-BYTES  BINARY-DOUBLE UNSIGNED.  *> 32  u64
    05  TK-H-TOKEN-COUNT      BINARY-LONG.             *> 40  u32
    05  TK-H-REGULAR-COUNT    BINARY-LONG.             *> 44  u32
    05  TK-H-SPECIAL-COUNT    BINARY-LONG.             *> 48  u32
    05  TK-H-MERGE-COUNT      BINARY-LONG.             *> 52  u32
    05  TK-H-IGNORE-MERGES    BINARY-LONG.             *> 56  u32
    05  TK-H-BOS-ID           BINARY-LONG.             *> 60  u32
    05  TK-H-EOS-ID           BINARY-LONG.             *> 64  u32
    05  TK-H-START-HEADER-ID  BINARY-LONG.             *> 68  u32
    05  TK-H-END-HEADER-ID    BINARY-LONG.             *> 72  u32
    05  TK-H-EOT-ID           BINARY-LONG.             *> 76  u32
    05  TK-H-SECTIONS.                                 *> 80: 18 (offset,length) pairs
        10  TK-H-SEC OCCURS 18.
            15  TK-H-SEC-OFFSET  BINARY-DOUBLE UNSIGNED.
            15  TK-H-SEC-LENGTH  BINARY-DOUBLE UNSIGNED.
    05  TK-H-RESERVED         PIC X(144).              *> 368

01  TK-ID-TABLE.
    05  TK-ID-ENTRY OCCURS 128256.
        10  TK-ID-OFFSET      BINARY-DOUBLE UNSIGNED.  *> u64 start of token bytes
        10  TK-ID-LENGTH      BINARY-DOUBLE UNSIGNED.  *> u64 length >= 1

01  TK-SORTED-INDEX.
    05  TK-SORTED-ID          BINARY-LONG OCCURS 128000.

01  TK-BYTE-TABLE.
    05  TK-BYTE-ID            BINARY-LONG OCCURS 256.

01  TK-MERGE-TABLE.
    05  TK-MERGE-ENTRY OCCURS 1 TO 400000 DEPENDING ON TK-MERGE-COUNT.
        10  TK-M-LEFT         BINARY-LONG.
        10  TK-M-RIGHT        BINARY-LONG.
        10  TK-M-RANK         BINARY-LONG.
        10  TK-M-RESULT       BINARY-LONG.

01  TK-SPECIAL-TABLE.
    05  TK-SP-ENTRY OCCURS 256.
        10  TK-SP-ID          BINARY-LONG.
        10  TK-SP-RESERVED    PIC X(4).
        10  TK-SP-OFFSET      BINARY-DOUBLE UNSIGNED.
        10  TK-SP-LENGTH      BINARY-DOUBLE UNSIGNED.

01  TK-TOKEN                  PIC X(128).              *> one token, use (1:TK-ID-LENGTH)

01  TK-CLASS-SECTION.                                  *> a class_* / contraction_* section
    05  TK-CL-RANGE-COUNT     BINARY-LONG.             *> u32 head
    05  TK-CL-RESERVED        PIC X(4).
    05  TK-CL-RANGE OCCURS 1 TO 1024 DEPENDING ON TK-CL-RANGE-COUNT.
        10  TK-CL-START       BINARY-LONG.             *> u32 code point
        10  TK-CL-END         BINARY-LONG.             *> u32 code point (inclusive)
